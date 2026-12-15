//! An [`EditorSource`] over `minga-wire`'s decoded commands, for the sample binary, the benchmark and tests.
//!
//! The app shell implements the trait over its committed model. This one reads one `gui_window_content` and, when given, the window's `gui_gutter` and `gui_indent_guides`, with no state of its own between frames. It reads rows through the command's one [`RowBuffer`] and checks each row's text as UTF-8 itself, since the model that will own that check does not exist yet.

use std::collections::HashMap;

use minga_wire::codec::{Cursor, write_string16, write_string32, write_u16, write_u32, write_u64};
use minga_wire::generated::messages::{GuiGutter, GutterEntry};
use minga_wire::hand::gui_indent_guides::GuiIndentGuides;
use minga_wire::hand::gui_window_content::GuiWindowContent;
use minga_wire::hand::set_cursor_shape::CursorShape;
use minga_wire::hand::window_rows::{RowBuffer, RowList, RowRef, decode_row_list};

use super::authorship::{AuthorMark, Authorship};
use super::columns::checked_text;
use super::source::{
    Accessibility, Caret, Diagnostic, EditorSource, FoldMark, GutterCell, GutterLayout,
    IndentGuides, InlineObject, LineNumberStyle, MingaCaret, Row, Selection, SelectionKind, Sign,
    SpanStyle,
};
use super::theme::rgb24;

/// Header flag: show the cursor.
const CURSOR_VISIBLE: u8 = 0x02;
/// Header flags: a resident row store, unwrapped or wrapped.
const RESIDENT: u8 = 0x04 | 0x08;
/// Row type of a wrapped row's continuation, which shows no line number.
const ROW_WRAP_CONTINUATION: u8 = 4;
/// Row types that stand for no source line.
const ROW_VIRTUAL: u8 = 2;
const ROW_BLOCK: u8 = 3;

/// One window's decoded content as an editor source.
#[derive(Clone, Debug, Default)]
pub struct WireSource {
    buffer: RowBuffer,
    rows: Vec<RowRef>,
    /// The source line of each presented row.
    lines: Vec<u32>,
    top: usize,
    scroll_left: u16,
    caret: Option<Caret>,
    selection: Option<Selection>,
    cursorline: Option<(usize, crate::style::Rgb)>,
    diagnostics: Vec<Diagnostic>,
    minga: Option<MingaCaret>,
    gutter_layout: GutterLayout,
    gutter_entries: HashMap<u32, GutterEntry>,
    gutter_cursor_line: Option<u32>,
    number_style: LineNumberStyle,
    guides: Option<IndentGuides>,
    levels: Vec<u8>,
    content_epoch: u32,
    authorship: Option<Authorship>,
    accessibility: Option<Accessibility>,
}

impl WireSource {
    /// Reads one decoded `gui_window_content`, with the window's gutter and indent guides when the caller has them.
    pub fn new(
        content: GuiWindowContent,
        gutter: Option<&GuiGutter>,
        guides: Option<&GuiIndentGuides>,
    ) -> WireSource {
        let header = content.header.clone().unwrap_or_default();
        let resident = header.flags & RESIDENT != 0;
        let RowList { buffer, rows } = content.rows.unwrap_or_default();
        let sections = content.sections;

        // Leave out rows a closed fold hides, keeping each shown row's source line.
        let mut hidden = vec![false; rows.len()];
        for range in sections.hidden_rows.iter().flatten() {
            let start = range.start_row as usize;
            let end = start
                .saturating_add(range.row_count as usize)
                .min(rows.len());
            for flag in hidden.iter_mut().take(end).skip(start) {
                *flag = true;
            }
        }
        let mut shown = Vec::with_capacity(rows.len());
        let mut lines = Vec::with_capacity(rows.len());
        let mut line = 0u32;
        for (index, row) in rows.iter().enumerate() {
            let row_line = if resident { line } else { row.buf_line };
            line = line.saturating_add(row.source_lines);
            if !hidden[index] {
                shown.push(*row);
                lines.push(row_line);
            }
        }

        // The BEAM puts the viewport's first line at the top; every other row section counts from there.
        let top = sections.geometry.as_ref().map_or(0, |g| {
            lines
                .iter()
                .zip(&shown)
                .position(|(line, row)| {
                    *line >= g.viewport_top && row.row_type != ROW_WRAP_CONTINUATION
                })
                .unwrap_or(0)
        });
        let local = |row: u16| top + usize::from(row);

        let caret = (header.flags & CURSOR_VISIBLE != 0).then(|| Caret {
            row: local(header.cursor_row),
            col: header.cursor_col,
            shape: CursorShape::from_wire(header.cursor_shape).unwrap_or(CursorShape::Block),
        });
        let selection = sections.selection.as_ref().and_then(|s| {
            let kind = match s.type_ {
                1 => SelectionKind::Char,
                2 => SelectionKind::Line,
                3 => SelectionKind::Block,
                _ => return None,
            };
            Some(Selection {
                kind,
                start_row: local(s.start_row),
                start_col: s.start_col,
                end_row: local(s.end_row),
                end_col: s.end_col,
            })
        });
        let cursorline = sections
            .cursorline
            .as_ref()
            .map(|c| (local(c.row), rgb24(c.bg)));
        let diagnostics = sections
            .diagnostic_ranges
            .iter()
            .flatten()
            .map(|d| Diagnostic {
                start_row: local(d.start_row),
                start_col: d.start_col,
                end_row: local(d.end_row),
                end_col: d.end_col,
                severity: d.severity,
            })
            .collect();
        let minga = sections.minga_cursor.as_ref().and_then(|m| {
            let c = &m.cursor;
            let row = shown.iter().position(|r| r.row_id == c.row_id)?;
            (c.row_id != 0 || !c.label.is_empty()).then(|| MingaCaret {
                row,
                col: c.column,
                label_col: c.label_column,
                label: checked_text(&c.label).into_owned(),
                title: checked_text(&c.title).into_owned(),
                target: checked_text(&c.target).into_owned(),
            })
        });
        let accessibility = sections.accessibility.as_ref().map(|a| Accessibility {
            cursor: (a.cursor_row != 0xFFFF && a.cursor_utf16 != 0xFFFF_FFFF)
                .then(|| (local(a.cursor_row), a.cursor_utf16)),
            selections: a
                .selection_ranges
                .iter()
                .map(|r| (local(r.row), r.start_utf16, r.end_utf16))
                .collect(),
            label: checked_text(&a.label).into_owned(),
        });

        let mut source = WireSource {
            buffer,
            rows: shown,
            lines,
            top,
            scroll_left: header.scroll_left,
            content_epoch: header.content_epoch,
            caret,
            selection,
            cursorline,
            diagnostics,
            minga,
            accessibility,
            number_style: LineNumberStyle::Hybrid,
            ..WireSource::default()
        };
        if let Some(gutter) = gutter {
            source.read_gutter(gutter);
        }
        if let Some(guides) = guides {
            source.guides = Some(IndentGuides {
                tab_width: guides.tab_width,
                active_col: (guides.active_guide_col != 0xFFFF).then_some(guides.active_guide_col),
                cols: guides.guide_cols.clone(),
            });
            source.levels = guides.indent_levels.clone().unwrap_or_default();
        }
        source
    }

    fn read_gutter(&mut self, gutter: &GuiGutter) {
        if let Some(config) = &gutter.config {
            self.gutter_layout = GutterLayout {
                line_number_width: u16::from(config.line_number_width),
                sign_col_width: u16::from(config.sign_col_width),
            };
            self.gutter_cursor_line = Some(config.cursor_line);
            self.number_style = LineNumberStyle::from_wire(config.line_number_style);
        }
        // With no state between frames only a snapshot resolves here, and a refused one shows no strands. Rejecting the frame on a refusal belongs to the app shell, which holds the committed set: it calls `Authorship::resolve` itself and passes the result to `set_authorship`.
        self.authorship = Authorship::resolve(None, gutter).ok().flatten();
        for entry in gutter
            .entries
            .iter()
            .flatten()
            .chain(gutter.resident_overrides.iter().flatten())
        {
            self.gutter_entries
                .entry(entry.buf_line)
                .or_insert_with(|| entry.clone());
        }
    }

    /// Replaces the authored regions with a set the caller resolved against its committed one.
    pub fn set_authorship(&mut self, authorship: Option<Authorship>) {
        self.authorship = authorship;
    }

    fn row_ref(&self, index: usize) -> Option<&RowRef> {
        self.rows.get(index)
    }
}

impl EditorSource for WireSource {
    fn row_count(&self) -> usize {
        self.rows.len()
    }

    fn row(&self, index: usize) -> Option<Row<'_>> {
        let row = self.row_ref(index)?;
        let text = checked_text(self.buffer.text(row).unwrap_or_default());
        let spans = (0..row.span_count)
            .filter_map(|k| self.buffer.span(row, k))
            .map(|s| SpanStyle {
                start_col: s.start_col,
                end_col: s.end_col,
                fg: (s.fg != 0).then(|| rgb24(s.fg)),
                bg: (s.bg != 0).then(|| rgb24(s.bg)),
                attrs: s.attrs,
                font_weight: s.font_weight,
                font_id: s.font_id,
            })
            .collect();
        let inline_objects = (0..row.inline_object_count)
            .filter_map(|k| self.buffer.inline_object(row, k))
            .map(|o| InlineObject {
                start_col: o.start_col,
                end_col: o.end_col,
                kind: o.kind,
                object_id: o.object_id,
                label: checked_text(self.buffer.get(o.label).unwrap_or_default()).into_owned(),
                accessibility_label: checked_text(
                    self.buffer.get(o.accessibility_label).unwrap_or_default(),
                )
                .into_owned(),
            })
            .collect();
        Some(Row {
            row_id: row.row_id,
            content_hash: row.content_hash,
            row_type: row.row_type,
            text,
            spans,
            inline_objects,
        })
    }

    fn row_identity(&self, index: usize) -> Option<(u64, u32)> {
        self.row_ref(index).map(|r| (r.row_id, r.content_hash))
    }

    fn top_row(&self) -> usize {
        self.top
    }

    fn scroll_left(&self) -> u16 {
        self.scroll_left
    }

    fn caret(&self) -> Option<Caret> {
        self.caret
    }

    fn selection(&self) -> Option<Selection> {
        self.selection
    }

    fn cursorline(&self) -> Option<(usize, crate::style::Rgb)> {
        self.cursorline
    }

    fn diagnostics(&self) -> &[Diagnostic] {
        &self.diagnostics
    }

    fn minga_caret(&self) -> Option<MingaCaret> {
        self.minga.clone()
    }

    fn gutter_layout(&self) -> GutterLayout {
        self.gutter_layout
    }

    fn gutter(&self, index: usize) -> GutterCell {
        let (Some(row), Some(&line), Some(cursor_line)) = (
            self.rows.get(index),
            self.lines.get(index),
            self.gutter_cursor_line,
        ) else {
            return GutterCell::default();
        };
        if matches!(
            row.row_type,
            ROW_WRAP_CONTINUATION | ROW_VIRTUAL | ROW_BLOCK
        ) {
            return GutterCell::default();
        }
        let entry = self.gutter_entries.get(&line);
        let display_type = entry.map_or(0, |e| e.display_type);
        // Wrap continuations and blank gutter rows show no number (display types 3 and 5).
        let mut cell = if matches!(display_type, 3 | 5) {
            GutterCell::default()
        } else {
            GutterCell::numbered(line, cursor_line, self.number_style)
        };
        if let Some(entry) = entry {
            cell.sign = match entry.sign_type {
                1 => Some(Sign::GitAdded),
                2 => Some(Sign::GitModified),
                3 => Some(Sign::GitDeleted),
                8 => Some(Sign::Annotation {
                    text: checked_text(&entry.sign_text).into_owned(),
                    fg: rgb24(entry.sign_fg),
                }),
                9 => Some(Sign::GitRemoved),
                _ => None,
            };
            cell.fold = match display_type {
                1 => Some(FoldMark::Closed),
                4 if line == cursor_line => Some(FoldMark::Open),
                _ => None,
            };
        }
        cell
    }

    fn indent_guides(&self) -> Option<&IndentGuides> {
        self.guides.as_ref()
    }

    fn content_epoch(&self) -> u32 {
        self.content_epoch
    }

    fn source_line(&self, index: usize) -> Option<u32> {
        self.lines.get(index).copied()
    }

    fn authorship(&self, index: usize, pin: bool) -> Option<AuthorMark> {
        let row = self.rows.get(index)?;
        // Virtual lines and block decorations show no source text, so they carry no strand.
        if matches!(row.row_type, ROW_VIRTUAL | ROW_BLOCK) {
            return None;
        }
        let line = *self.lines.get(index)?;
        self.authorship
            .as_ref()?
            .mark(line, pin, row.row_type == ROW_WRAP_CONTINUATION)
    }

    fn indent_level(&self, index: usize) -> Option<u8> {
        let local = index.checked_sub(self.top)?;
        self.levels.get(local).copied()
    }

    fn accessibility(&self) -> Option<&Accessibility> {
        self.accessibility.as_ref()
    }
}

/// One row to encode, for tests, the sample and the benchmark.
#[derive(Clone, Debug, Default)]
pub struct RowSpec {
    pub row_id: u64,
    pub content_hash: u32,
    pub row_type: u8,
    pub buf_line: u32,
    pub text: String,
    /// `(start_col, end_col, fg, bg, attrs)`.
    pub spans: Vec<(u16, u16, u32, u32, u8)>,
    /// `(start_col, end_col, kind, object_id, label, accessibility_label)`.
    pub inline_objects: Vec<(u16, u16, u8, u32, String, String)>,
}

/// Encodes `rows` as a `gui_window_content` row section and decodes it with the wire crate, so a source built from it reads rows exactly as it reads the BEAM's.
pub fn row_list(rows: &[RowSpec]) -> RowList {
    let mut out = Vec::with_capacity(rows.len() * 64);
    write_u32(&mut out, rows.len() as u32);
    for row in rows {
        out.push(row.row_type);
        write_u64(&mut out, row.row_id);
        write_u32(&mut out, row.buf_line);
        write_u32(&mut out, row.content_hash);
        write_u32(&mut out, u32::from(matches!(row.row_type, 0 | 1)));
        write_string32(&mut out, row.text.as_bytes()).expect("row text fits a u32");
        write_u16(&mut out, row.spans.len() as u16);
        for &(start, end, fg, bg, attrs) in &row.spans {
            write_u16(&mut out, start);
            write_u16(&mut out, end);
            out.extend_from_slice(&fg.to_be_bytes()[1..]);
            out.extend_from_slice(&bg.to_be_bytes()[1..]);
            out.extend_from_slice(&[attrs, 0, 0]);
        }
        write_u16(&mut out, row.inline_objects.len() as u16);
        for (start, end, kind, id, label, spoken) in &row.inline_objects {
            write_u16(&mut out, *start);
            write_u16(&mut out, *end);
            out.push(*kind);
            write_u32(&mut out, *id);
            write_string16(&mut out, label.as_bytes()).expect("label fits a u16");
            write_string16(&mut out, spoken.as_bytes()).expect("label fits a u16");
        }
    }
    let mut cursor = Cursor::new(&out);
    decode_row_list(&mut cursor).expect("the encoded rows decode")
}

#[cfg(test)]
mod tests {
    use super::*;
    use minga_wire::generated::messages::{
        GuiGutterConfig, GuiWindowContentGeometry, GuiWindowContentHeader,
        GuiWindowContentSelection, HiddenRowRange,
    };

    fn spec(id: u64, line: u32, text: &str) -> RowSpec {
        RowSpec {
            row_id: id,
            content_hash: id as u32 * 7,
            buf_line: line,
            text: text.into(),
            spans: vec![(0, 3, 0xFF7AB2, 0, 1)],
            ..RowSpec::default()
        }
    }

    fn content(rows: &[RowSpec], flags: u8) -> GuiWindowContent {
        let mut content = GuiWindowContent {
            header: Some(GuiWindowContentHeader {
                flags,
                cursor_row: 1,
                cursor_col: 2,
                cursor_shape: 1,
                ..Default::default()
            }),
            rows: Some(row_list(rows)),
            ..Default::default()
        };
        content.sections.selection = Some(GuiWindowContentSelection {
            type_: 2,
            start_row: 0,
            start_col: 0,
            end_row: 1,
            end_col: 0,
        });
        content
    }

    #[test]
    fn rows_spans_and_overlays_read_back_in_presented_rows() {
        let rows: Vec<_> = (0..6).map(|i| spec(i + 1, i as u32, "def x")).collect();
        let mut content = content(&rows, CURSOR_VISIBLE);
        content.sections.geometry = Some(GuiWindowContentGeometry {
            viewport_top: 2,
            ..Default::default()
        });
        let source = WireSource::new(content, None, None);
        assert_eq!(source.row_count(), 6);
        assert_eq!(source.top_row(), 2);
        let row = source.row(0).unwrap();
        assert_eq!((row.row_id, row.text.as_ref()), (1, "def x"));
        assert_eq!(row.spans[0].fg, Some(crate::style::Rgb(0xFF, 0x7A, 0xB2)));
        assert!(row.spans[0].bold() && row.spans[0].bg.is_none());
        // Header rows count from the viewport top.
        let caret = source.caret().unwrap();
        assert_eq!(
            (caret.row, caret.col, caret.shape),
            (3, 2, CursorShape::Beam)
        );
        let selection = source.selection().unwrap();
        assert_eq!(
            (selection.kind, selection.start_row, selection.end_row),
            (SelectionKind::Line, 2, 3)
        );
    }

    #[test]
    fn a_hidden_cursor_and_folded_rows_are_left_out() {
        let rows: Vec<_> = (0..5).map(|i| spec(i + 1, 0, "a")).collect();
        let mut content = content(&rows, 0x04);
        content.sections.hidden_rows = Some(vec![HiddenRowRange {
            start_row: 1,
            row_count: 2,
        }]);
        let source = WireSource::new(content, None, None);
        assert_eq!(source.caret(), None);
        let ids: Vec<_> = (0..source.row_count())
            .map(|i| source.row_identity(i).unwrap().0)
            .collect();
        assert_eq!(ids, [1, 4, 5]);
        // A resident store counts source lines, so the shown rows keep the lines they stand for.
        assert_eq!(source.lines, [0, 3, 4]);
    }

    #[test]
    fn the_gutter_numbers_rows_from_its_config() {
        let rows: Vec<_> = (0..3).map(|i| spec(i + 1, 10 + i as u32, "x")).collect();
        let gutter = GuiGutter {
            config: Some(GuiGutterConfig {
                cursor_line: 11,
                line_number_style: 0,
                line_number_width: 4,
                sign_col_width: 2,
            }),
            entries: Some(vec![GutterEntry {
                buf_line: 12,
                sign_type: 1,
                ..Default::default()
            }]),
            ..Default::default()
        };
        let source = WireSource::new(content(&rows, 0), Some(&gutter), None);
        assert_eq!(source.gutter_layout().cells(), 6);
        assert_eq!(source.gutter(1).number, Some(12));
        assert!(source.gutter(1).bold);
        assert_eq!(source.gutter(0).number, Some(1));
        assert_eq!(source.gutter(2).sign, Some(Sign::GitAdded));
    }

    #[test]
    fn invalid_text_is_checked_not_trusted() {
        // A row section written by hand, because `row_list` only writes valid text: one row whose text is "a" then the invalid byte 0xFF.
        let bytes = {
            let mut out = Vec::new();
            write_u32(&mut out, 1);
            out.push(0);
            write_u64(&mut out, 1);
            write_u32(&mut out, 0);
            write_u32(&mut out, 0);
            write_u32(&mut out, 1);
            write_string32(&mut out, &[b'a', 0xFF]).unwrap();
            write_u16(&mut out, 0);
            write_u16(&mut out, 0);
            out
        };
        let decoded = decode_row_list(&mut Cursor::new(&bytes)).unwrap();
        let source = WireSource::new(
            GuiWindowContent {
                rows: Some(decoded),
                ..Default::default()
            },
            None,
            None,
        );
        assert_eq!(source.row(0).unwrap().text, "a\u{FFFD}");
    }

    #[test]
    fn authored_regions_reach_their_rows() {
        use crate::editor::authorship::AuthorRole;
        let source = crate::editor::scenes::v41_edit();
        // Row 5 is source line 233, where Minga's region begins; row 10 is line 238, the user's.
        let head = source.authorship(5, false).unwrap();
        assert_eq!(head.region.role, AuthorRole::Pending);
        assert!(head.head);
        assert!(!source.authorship(6, false).unwrap().head);
        assert_eq!(
            source.authorship(10, false).unwrap().region.role,
            AuthorRole::You
        );
        assert_eq!(source.authorship(14, false), None);
        // A pane whose first row is inside Minga's region pins its head there.
        assert!(source.authorship(6, true).unwrap().head);
    }
}
