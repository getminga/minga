//! The editor widget's [`EditorSource`] over one window of the published model.
//!
//! [`ModelSource`] reads a `minga_model::window::Window` and the window's [`WindowChrome`] (its gutter, indent guides and presentation identity). It clones both, which shares every store with the published model, so a source handed to the widget stays valid however many frames follow.
//!
//! Rows are *presented* rows, as the trait asks: rows a closed fold hides are left out, and [`ModelSource::store_index`] turns a presented row back into the store index the BEAM counts (`editor_text_event` names it). A resident store's source lines are not on its rows; the store's line index gives the lines before any row (`RowStore::lines_before`) and the row that holds any line (`RowStore::resolve_anchor`) without walking rows, so they resolve anywhere in the window.

use std::borrow::Cow;
use std::rc::Rc;

use minga_model::pure::anchor::LineCounts;
use minga_model::pure::rows::StoreMode;
use minga_model::semantics::ResidentSemantics;
use minga_model::store::Row as StoreRow;
use minga_model::window::Window;
use minga_wire::hand::gui_resident_semantics::SelectionType;
use minga_wire::hand::set_cursor_shape::CursorShape;

use super::chrome::{Gutter, WindowChrome};
use crate::editor::authorship::AuthorMark;
use crate::editor::columns::RowColumns;
use crate::editor::source::{
    Caret, Diagnostic, EditorSource, FoldMark, GutterCell, GutterLayout, IndentGuides,
    InlineObject, LineAnnotation, Row, Selection, SelectionKind, Sign, SpanStyle,
    is_capsule_inline_object,
};
use crate::editor::theme::rgb24;
use crate::style::Rgb;

/// Row type of a wrapped row's continuation, which shows no line number.
const ROW_WRAP_CONTINUATION: u8 = 4;
/// Row types that stand for no source line.
const ROW_VIRTUAL: u8 = 2;
const ROW_BLOCK: u8 = 3;
/// Scroll presentation flag bit 1: wrapping is in effect.
const SCROLL_WRAPPED: u8 = 0x02;
/// How many presented rows on each side of the top row a resident source collects diagnostics for. The widget reads [`EditorSource::diagnostics`] as one list and the semantics keep diagnostics by row, so collecting them for the whole window would cost its row count; this is far more than any pane shows.
const DIAGNOSTIC_REACH: usize = 1024;

/// Where a pointer landed in a document's text, in the BEAM's terms.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TextHit {
    /// The row's store index, which counts rows a closed fold hides.
    pub store_index: u32,
    pub row_id: u64,
    /// The column as a UTF-16 offset into the row's text.
    pub utf16_offset: u32,
}

/// One window of the published model, as the editor widget reads it.
pub struct ModelSource {
    window: Window,
    chrome: WindowChrome,
    /// `(presented index where the hidden range would start, total hidden rows up to and including it)` per hidden range, ascending.
    folds: Vec<(usize, usize)>,
    row_count: usize,
    top: usize,
    caret: Option<Caret>,
    selection: Option<Selection>,
    cursorline: Option<(usize, Rgb)>,
    diagnostics: Vec<Diagnostic>,
    guides: Option<IndentGuides>,
}

impl ModelSource {
    pub fn new(window: &Window, chrome: Option<&WindowChrome>) -> ModelSource {
        let window = window.clone();
        let chrome = chrome.cloned().unwrap_or_default();
        let mut folds = Vec::with_capacity(window.hidden_rows().len());
        let mut hidden = 0usize;
        for range in window.hidden_rows() {
            let at = (range.start_row as usize).saturating_sub(hidden);
            hidden += range.row_count as usize;
            folds.push((at, hidden));
        }
        let row_count = window.store().len().saturating_sub(hidden);
        let mut source = ModelSource {
            window,
            chrome,
            folds,
            row_count,
            top: 0,
            caret: None,
            selection: None,
            cursorline: None,
            diagnostics: Vec::new(),
            guides: None,
        };
        source.top = source.find_top();
        match source.window.semantics().cloned() {
            Some(semantics) => source.read_semantics(&semantics),
            None => source.read_sections(),
        }
        source
    }

    pub fn window_id(&self) -> u16 {
        self.window.window_id()
    }

    /// The presentation identity pointer and input method intents name, once the BEAM sent one.
    pub fn presentation_id(&self) -> Option<u64> {
        self.chrome.presentation_id
    }

    /// The local publication that last replaced this pane's scroll presentation.
    pub fn scroll_presentation_revision(&self) -> u64 {
        self.chrome.scroll_presentation_revision
    }

    pub fn window(&self) -> &Window {
        &self.window
    }

    /// The committed presented row at the top of the pane.
    pub fn committed_rank(&self) -> usize {
        self.top
    }

    /// Number of presented (non-hidden) rows in this window.
    pub fn presented_row_count(&self) -> usize {
        self.row_count
    }

    /// Last non-empty text line index in this window (excluding a trailing empty line after a final newline), or 0.
    pub fn last_text_source_line(&self) -> u32 {
        if self.window.mode() == StoreMode::Windowed {
            return self
                .window
                .geometry()
                .map_or(0, |g| g.viewport_total_lines.saturating_sub(1));
        }
        let total = self.window.store().line_total();
        if total <= 1 {
            return 0;
        }
        let last = u32::try_from(total - 1).unwrap_or(u32::MAX);
        if let Some(resolved) = self.window.store().resolve_anchor(last, 0)
            && let Some(row) = self.window.store().row(resolved.row as usize)
            && row.text().is_empty()
        {
            return last.saturating_sub(1);
        }
        last
    }

    fn last_visible_counting_row(&self, store_idx: usize) -> Option<usize> {
        let mut idx = store_idx;
        let hidden = self.window.hidden_rows();
        for range in hidden.iter().rev() {
            let start = range.start_row as usize;
            let end = start + range.row_count as usize;
            if idx >= start && idx < end {
                if start == 0 {
                    return None;
                }
                idx = start - 1;
            }
        }
        let rows = self.window.store().rows();
        while idx > 0 && rows.source_lines_at(idx as u64) == 0 {
            idx -= 1;
        }
        Some(idx)
    }

    /// Maximum top presented rank the BEAM stops at when scrolling down in a resident store.
    pub fn resident_max_top(&self) -> Option<usize> {
        if self.window.mode() == StoreMode::Windowed || self.row_count == 0 {
            return None;
        }
        let last_line = self.last_text_source_line();
        let resolved = self.window.store().resolve_anchor(last_line, 0)?;
        let first_idx = if resolved.group.lines_before == 0 {
            0
        } else {
            resolved.group.index as usize
        };
        let last_line_rank = self
            .last_visible_counting_row(first_idx)
            .and_then(|shown| self.presented_index(shown))
            .unwrap_or_else(|| self.nearest_presented(first_idx));
        let viewport_rows = self
            .window
            .geometry()
            .map_or(0, |g| usize::from(g.viewport_rows));
        let bottom_top = self.row_count.saturating_sub(viewport_rows);
        let max_top = last_line_rank
            .max(bottom_top)
            .max(self.top)
            .min(self.row_count.saturating_sub(1));
        Some(max_top)
    }

    /// Converts a visible rank in the committed store into a versioned `(anchor_line, anchor_offset)` scroll target.
    pub fn scroll_target(&self, visible_rank: isize) -> Option<(u32, u16)> {
        if self.row_count == 0 {
            return None;
        }
        if self.window.mode() == StoreMode::Windowed {
            if visible_rank < 0 || visible_rank as usize >= self.row_count {
                return None;
            }
            let store_idx = self.store_index(visible_rank as usize);
            let row = self.window.store().row(store_idx)?;
            let line = row.sent_buf_line();
            let is_wrapped = self
                .window
                .scroll_presentation()
                .is_some_and(|s| s.flags & SCROLL_WRAPPED != 0);
            if !is_wrapped {
                return Some((line, 0));
            }
            let mut first = store_idx;
            while first > 0 {
                let Some(prev) = self.window.store().row(first - 1) else {
                    break;
                };
                if prev.sent_buf_line() != line {
                    break;
                }
                first -= 1;
            }
            if self.window.store().row(first)?.row_type() == ROW_WRAP_CONTINUATION {
                return None;
            }
            return Some((line, u16::try_from(store_idx - first).unwrap_or(u16::MAX)));
        }
        let clamped_rank = visible_rank.clamp(0, (self.row_count - 1) as isize) as usize;
        let store_idx = self.store_index(clamped_rank);
        let rows = self.window.store().rows();
        let mut group_idx = store_idx;
        while group_idx > 0 && rows.source_lines_at(group_idx as u64) == 0 {
            group_idx -= 1;
        }
        if rows.source_lines_at(group_idx as u64) == 0 {
            return Some((0, u16::try_from(store_idx).unwrap_or(u16::MAX)));
        }
        let lines_before = self.window.store().lines_before(group_idx as u64);
        let (line, first_idx) = if lines_before == 0 {
            (0u32, 0usize)
        } else {
            (u32::try_from(lines_before).unwrap_or(u32::MAX), group_idx)
        };
        let offset = if self.window.mode() == StoreMode::ResidentWrapped || lines_before == 0 {
            u16::try_from(store_idx.saturating_sub(first_idx)).unwrap_or(u16::MAX)
        } else {
            0
        };
        Some((line, offset))
    }

    /// The source line and logical row text for presented row `presented`, when `source_lines > 0`.
    pub fn review_row(&self, presented: usize) -> Option<(u32, &str)> {
        let row = self.store_row(presented)?;
        if row.source_lines() == 0 {
            return None;
        }
        let line = self.line_of(presented)?;
        Some((line, row.text()))
    }

    pub fn gutter(&self) -> Option<&Gutter> {
        self.chrome.gutter.as_deref()
    }

    /// The store index of a presented row.
    pub fn store_index(&self, presented: usize) -> usize {
        // The last fold that starts at or before `presented` says how many hidden rows lie before it.
        let before = self.folds.partition_point(|(at, _)| *at <= presented);
        let hidden = if before == 0 {
            0
        } else {
            self.folds[before - 1].1
        };
        presented + hidden
    }

    /// The presented row of a store index, or `None` for a row a fold hides.
    pub fn presented_index(&self, store: usize) -> Option<usize> {
        self.window.visible_rank(store)
    }

    fn store_row(&self, presented: usize) -> Option<&StoreRow> {
        if presented >= self.row_count {
            return None;
        }
        self.window.store().row(self.store_index(presented))
    }

    /// The presented row at the top of the pane: the committed anchor of a resident store, or the first row at the viewport's top line in a windowed one.
    fn find_top(&self) -> usize {
        if let Some(anchor) = self.window.anchor() {
            return self.presented_index(anchor.row as usize).unwrap_or(0);
        }
        let Some(geometry) = self.window.geometry() else {
            return 0;
        };
        if self.window.mode() != StoreMode::Windowed {
            return 0;
        }
        let rows = self.window.store().rows();
        rows.iter()
            .position(|row| {
                row.sent_buf_line() >= geometry.viewport_top
                    && row.row_type() != ROW_WRAP_CONTINUATION
            })
            .unwrap_or(0)
    }

    /// The source line of a presented row: the line it was sent with in a windowed store, and the source lines before it in a resident one.
    fn line_of(&self, presented: usize) -> Option<u32> {
        let row = self.store_row(presented)?;
        if self.window.mode() == StoreMode::Windowed {
            return Some(row.sent_buf_line());
        }
        let store = self.store_index(presented) as u64;
        u32::try_from(self.window.store().lines_before(store)).ok()
    }

    /// Source line and logical offset resolution in a windowed store.
    pub fn windowed_line_rank(&self, line: u32, offset: u16) -> Option<usize> {
        if self.window.mode() != StoreMode::Windowed {
            return None;
        }
        let rows = self.window.store().rows();
        let mut store_idx = rows.iter().position(|r| r.sent_buf_line() >= line)?;
        if self.window.store().row(store_idx)?.sent_buf_line() != line {
            return self.presented_index(store_idx);
        }
        let mut remaining = offset;
        while remaining > 0
            && store_idx + 1 < rows.len()
            && self
                .window
                .store()
                .row(store_idx + 1)
                .is_some_and(|r| r.sent_buf_line() == line)
        {
            store_idx += 1;
            remaining -= 1;
        }
        self.presented_index(store_idx)
    }

    /// Rows the BEAM counts from the top of the viewport (`gui_window_content` sections) as presented rows.
    fn local(&self, row: u16) -> usize {
        self.top + usize::from(row)
    }

    fn read_sections(&mut self) {
        let window = &self.window;
        let cursor = window.cursor();
        let top = self.top;
        let local = |row: u16| top + usize::from(row);
        self.caret = cursor.visible.then(|| Caret {
            row: local(cursor.row),
            col: cursor.col,
            shape: CursorShape::from_wire(cursor.shape).unwrap_or(CursorShape::Block),
        });
        self.selection = window.selection().and_then(|s| {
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
        self.cursorline = window
            .cursorline()
            .filter(|c| c.row != 0xFFFF)
            .map(|c| (local(c.row), rgb24(c.bg)));
        self.diagnostics = window
            .diagnostic_ranges()
            .iter()
            .map(|d| Diagnostic {
                start_row: local(d.start_row),
                start_col: d.start_col,
                end_row: local(d.end_row),
                end_col: d.end_col,
                severity: d.severity,
            })
            .collect();
        self.guides = self.chrome.guides.as_ref().map(|g| IndentGuides {
            tab_width: g.tab_width,
            active_col: (g.active_guide_col != 0xFFFF).then_some(g.active_guide_col),
            cols: g.guide_cols.clone(),
        });
    }

    fn read_semantics(&mut self, semantics: &ResidentSemantics) {
        let viewport = self
            .window
            .geometry()
            .map_or(usize::MAX, |g| usize::from(g.viewport_rows));
        let shown = self.top..self.top.saturating_add(viewport);
        let cursor_shape =
            CursorShape::from_wire(self.window.cursor().shape).unwrap_or(CursorShape::Block);
        // The cursor shows only while it is eligible and inside the committed viewport (`docs/GUI_PROTOCOL.md`, 0xA9).
        self.caret = if semantics.cursor_eligible() {
            self.presented_index(semantics.cursor_row() as usize)
                .filter(|row| shown.contains(row))
                .map(|row| Caret {
                    row,
                    col: semantics.cursor_col(),
                    shape: cursor_shape,
                })
        } else {
            None
        };
        self.cursorline = semantics.cursorline().and_then(|c| {
            self.presented_index(c.row as usize)
                .filter(|row| shown.contains(row))
                .map(|row| (row, rgb24(c.bg)))
        });
        self.selection = semantics.selection().map(|s| Selection {
            kind: match s.selection_type {
                SelectionType::Character => SelectionKind::Char,
                SelectionType::Line => SelectionKind::Line,
            },
            start_row: self.nearest_presented(s.start_row as usize),
            start_col: s.start_col,
            end_row: self.nearest_presented(s.end_row as usize),
            end_col: s.end_col,
        });
        let start = self.top.saturating_sub(DIAGNOSTIC_REACH);
        let end = (self.top + DIAGNOSTIC_REACH).min(self.row_count);
        let first = self.store_index(start) as u32;
        let last = self.store_index(end.max(start + 1) - 1) as u32;
        let mut diagnostics = Vec::new();
        for diagnostic in semantics.diagnostics_covering(first) {
            if diagnostic.start_row < first {
                diagnostics.push(diagnostic);
            }
        }
        for row in first..=last.max(first) {
            diagnostics.extend(semantics.diagnostics_starting_at(row));
        }
        self.diagnostics = diagnostics
            .into_iter()
            .map(|d| Diagnostic {
                start_row: self.nearest_presented(d.start_row as usize),
                start_col: d.start_col,
                end_row: self.nearest_presented(d.end_row as usize),
                end_col: d.end_col,
                severity: d.severity.to_wire(),
            })
            .collect();
        self.guides = Some(IndentGuides {
            tab_width: semantics.tab_width(),
            active_col: (semantics.active_guide_col() != 0xFFFF)
                .then_some(semantics.active_guide_col()),
            cols: semantics.guide_cols().to_vec(),
        });
    }

    /// The presented row of a store index, or of the first shown row after it when a fold hides it.
    fn nearest_presented(&self, store: usize) -> usize {
        let mut hidden = 0usize;
        for range in self.window.hidden_rows() {
            let start = range.start_row as usize;
            let end = start + range.row_count as usize;
            if store < start {
                break;
            }
            if store < end {
                return start - hidden;
            }
            hidden += range.row_count as usize;
        }
        store.saturating_sub(hidden)
    }

    /// The text position under a presented row and display column.
    pub fn hit(&self, presented: usize, col: u32) -> Option<TextHit> {
        let row = self.store_row(presented)?;
        let text = row.text();
        let columns = RowColumns::new(text);
        let byte = columns.byte_at_col(col, text.len()).min(text.len());
        let utf16 = text
            .get(..byte)
            .map_or(0, |prefix| prefix.encode_utf16().count());
        Some(TextHit {
            store_index: self.store_index(presented) as u32,
            row_id: row.row_id(),
            utf16_offset: utf16 as u32,
        })
    }

    /// The text position at the committed cursor when it lies inside the committed rows, without substituting another visible row when scrolled off-screen.
    pub fn cursor_hit(&self) -> Option<TextHit> {
        if self.row_count == 0 {
            return None;
        }
        if let Some((acc_row, utf16)) = self.chrome.accessibility_cursor {
            let presented = self.top.saturating_add(usize::from(acc_row));
            let row = self.store_row(presented)?;
            let max_utf16 = row.text().encode_utf16().count() as u32;
            return Some(TextHit {
                store_index: self.store_index(presented) as u32,
                row_id: row.row_id(),
                utf16_offset: utf16.min(max_utf16),
            });
        }
        if let Some(caret) = self.caret {
            return self.hit(caret.row, u32::from(caret.col));
        }
        if let Some(semantics) = self.window.semantics() {
            let presented = self.presented_index(semantics.cursor_row() as usize)?;
            return self.hit(presented, u32::from(semantics.cursor_col()));
        }
        let cursor = self.window.cursor();
        let presented = self.top.saturating_add(usize::from(cursor.row));
        self.hit(presented, u32::from(cursor.col))
    }

    /// The exact cursor text position for the agent prompt window, returning `None` whenever the draft is scrolled away from its cursor so a transcript drop can never substitute another visible row.
    pub fn prompt_cursor_hit(
        &self,
        input_focused: bool,
        prompt_cursor_line: u16,
    ) -> Option<TextHit> {
        if self.chrome.accessibility_cursor.is_some() || self.caret.is_some() {
            return self.cursor_hit();
        }
        // When the composer has input focus, the BEAM sets `cursor_visible` iff the cursor row lies inside the visible viewport; an invisible cursor means the draft is scrolled off-screen.
        if input_focused {
            return None;
        }
        let cursor = self.window.cursor();
        let presented = self.top.saturating_add(usize::from(cursor.row));
        let row = self.store_row(presented)?;
        // When scrolled below the cursor, the BEAM clamps `cursor_row` to 0 on a later logical line; reject any row that does not belong to `prompt_cursor_line`.
        if row.sent_buf_line() != u32::from(prompt_cursor_line) {
            return None;
        }
        // A top wrap continuation with an invisible cursor at row 0 may be a scrolled-past continuation of the same logical line.
        if presented == self.top && row.row_type() == ROW_WRAP_CONTINUATION {
            return None;
        }
        self.hit(presented, u32::from(cursor.col))
    }

    /// The selected text, for the primary selection: whole rows of a line selection, the columns of a character or block selection, rows joined by newlines except where a wrapped line continues.
    pub fn selected_text(&self) -> Option<String> {
        let selection = self.selection?;
        let mut text = String::new();
        for index in selection.start_row..=selection.end_row.min(self.row_count.saturating_sub(1)) {
            let row = self.store_row(index)?;
            let row_text = row.text();
            let columns = RowColumns::new(row_text);
            let len = row_text.len();
            let (from, to) = match selection.kind {
                SelectionKind::Line => (0, len),
                SelectionKind::Block => (
                    columns.byte_at_col(u32::from(selection.start_col), len),
                    columns.byte_at_col(u32::from(selection.end_col), len),
                ),
                SelectionKind::Char => (
                    if index == selection.start_row {
                        columns.byte_at_col(u32::from(selection.start_col), len)
                    } else {
                        0
                    },
                    if index == selection.end_row {
                        columns.byte_at_col(u32::from(selection.end_col), len)
                    } else {
                        len
                    },
                ),
            };
            if index > selection.start_row
                && (row.row_type() != ROW_WRAP_CONTINUATION
                    || selection.kind == SelectionKind::Block)
            {
                text.push('\n');
            }
            if let Some(part) = row_text.get(from.min(to)..to.max(from).min(len)) {
                text.push_str(part);
            }
        }
        (!text.is_empty()).then_some(text)
    }
}

impl EditorSource for ModelSource {
    fn row_count(&self) -> usize {
        self.row_count
    }

    fn row(&self, index: usize) -> Option<Row<'_>> {
        let row = self.store_row(index)?;
        let spans = row
            .spans()
            .iter()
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
        // An object of a kind the widget does not draw, or with no columns, is skipped and its label stays as row text, as on macOS (`minga_model::store::InlineObject`).
        let inline_objects = row
            .inline_objects()
            .iter()
            .filter(|o| is_capsule_inline_object(o.kind) && o.start_col < o.end_col)
            .map(|o| InlineObject {
                start_col: o.start_col,
                end_col: o.end_col,
                kind: o.kind,
                object_id: o.object_id,
                label: o.label.to_string(),
                accessibility_label: o.accessibility_label.to_string(),
            })
            .collect();
        Some(Row {
            row_id: row.row_id(),
            content_hash: row.content_hash(),
            row_type: row.row_type(),
            text: Cow::Borrowed(row.text()),
            spans,
            inline_objects,
        })
    }

    fn row_identity(&self, index: usize) -> Option<(u64, u32)> {
        self.store_row(index)
            .map(|r| (r.row_id(), r.content_hash()))
    }

    fn top_row(&self) -> usize {
        self.top
    }

    fn scroll_left(&self) -> u16 {
        self.window.scroll_left()
    }

    fn caret(&self) -> Option<Caret> {
        self.caret
    }

    fn selection(&self) -> Option<Selection> {
        self.selection
    }

    fn cursorline(&self) -> Option<(usize, Rgb)> {
        self.cursorline
    }

    fn diagnostics(&self) -> &[Diagnostic] {
        &self.diagnostics
    }

    fn gutter_layout(&self) -> GutterLayout {
        self.gutter().map(|g| g.layout).unwrap_or_default()
    }

    fn gutter(&self, index: usize) -> GutterCell {
        let (Some(gutter), Some(row), Some(line)) =
            (self.gutter(), self.store_row(index), self.line_of(index))
        else {
            return GutterCell::default();
        };
        let Some(cursor_line) = gutter.cursor_line else {
            return GutterCell::default();
        };
        if matches!(
            row.row_type(),
            ROW_WRAP_CONTINUATION | ROW_VIRTUAL | ROW_BLOCK
        ) {
            return GutterCell::default();
        }
        let entry = gutter.entries.get(&line);
        let display_type = entry.map_or(0, |e| e.display_type);
        // Wrap continuations and blank gutter rows show no number (display types 3 and 5).
        let mut cell = if matches!(display_type, 3 | 5) {
            GutterCell::default()
        } else {
            GutterCell::numbered(line, cursor_line, gutter.number_style)
        };
        if let Some(entry) = entry {
            cell.sign = match entry.sign_type {
                1 => Some(Sign::GitAdded),
                2 => Some(Sign::GitModified),
                3 => Some(Sign::GitDeleted),
                8 => Some(Sign::Annotation {
                    text: String::from_utf8_lossy(&entry.sign_text).into_owned(),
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

    fn indent_level(&self, index: usize) -> Option<u8> {
        match self.window.semantics() {
            Some(semantics) => semantics
                .guide_levels()
                .get(self.store_index(index))
                .map(|level| u8::try_from(*level).unwrap_or(u8::MAX)),
            None => {
                let local = index.checked_sub(self.top)?;
                self.chrome
                    .guides
                    .as_ref()?
                    .indent_levels
                    .as_ref()?
                    .get(local)
                    .copied()
            }
        }
    }

    fn content_epoch(&self) -> u32 {
        self.window.content_epoch()
    }

    fn source_line(&self, index: usize) -> Option<u32> {
        let row = self.store_row(index)?;
        if matches!(row.row_type(), ROW_VIRTUAL | ROW_BLOCK) {
            return None;
        }
        self.line_of(index)
    }

    fn authorship(&self, index: usize, pin: bool) -> Option<AuthorMark> {
        let row = self.store_row(index)?;
        // Virtual lines and block decorations show no source text, so they carry no strand.
        if matches!(row.row_type(), ROW_VIRTUAL | ROW_BLOCK) {
            return None;
        }
        let line = self.line_of(index)?;
        self.gutter()?
            .authorship
            .as_ref()?
            .mark(line, pin, row.row_type() == ROW_WRAP_CONTINUATION)
    }

    fn annotations(&self, index: usize) -> Vec<LineAnnotation> {
        let convert = |kind: u8, fg: u32, bg: u32, text: &str| LineAnnotation {
            kind,
            fg: rgb24(fg),
            bg: rgb24(bg),
            text: text.to_string(),
        };
        match self.window.semantics() {
            Some(semantics) => semantics
                .annotations_at(self.store_index(index) as u32)
                .iter()
                .map(|a| convert(a.kind, a.fg, a.bg, &a.text))
                .collect(),
            None => self
                .window
                .annotations()
                .iter()
                .filter(|a| self.local(a.row) == index)
                .map(|a| convert(a.kind, a.fg, a.bg, &a.text))
                .collect(),
        }
    }
}

/// A shared source: the widget holds one, and the shell keeps the same one to answer hit tests against what is on screen.
pub type SharedSource = Rc<ModelSource>;

#[cfg(test)]
mod tests;
