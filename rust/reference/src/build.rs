//! Builds the commands tests and the generator need, from plain data.
//!
//! A decoded window command owns a `RowBuffer` that only the wire crate's decoders can build. So each window command here is written as the bytes the BEAM would send (`docs/GUI_PROTOCOL.md`) and decoded with `minga_wire::decode_command`, which means every command the harness hands a model is one the real decoder produced.

use minga_wire::generated::encode::{
    encode_gui_window_content_annotations, encode_gui_window_content_cursorline,
    encode_gui_window_content_diagnostic_ranges, encode_gui_window_content_document_highlights,
    encode_gui_window_content_geometry, encode_gui_window_content_header,
    encode_gui_window_content_hidden_rows, encode_gui_window_content_scroll_presentation,
    encode_gui_window_content_search_matches, encode_gui_window_content_selection,
    encode_gui_window_rows_delta_header, encode_gui_window_viewport_delta_header, encode_span,
};
use minga_wire::generated::messages::{
    Annotation, DiagnosticRange, DocumentHighlight, GuiWindowContentCursorline,
    GuiWindowContentGeometry, GuiWindowContentHeader, GuiWindowContentScrollPresentation,
    GuiWindowContentSelection, GuiWindowRowsDeltaHeader, GuiWindowViewportDeltaHeader,
    HiddenRowRange, SearchMatch,
};
use minga_wire::generated::opcodes::{
    GUI_WINDOW_CONTENT, GUI_WINDOW_ROWS_DELTA, GUI_WINDOW_VIEWPORT_DELTA,
};
use minga_wire::hand::gui_indent_guides::GuiIndentGuides;
use minga_wire::hand::gui_resident_semantics::{
    ANNOTATIONS_REPLACE, AnnotationLayer, CURSOR_ELIGIBLE,
    CURSORLINE_PRESENT as SEMANTIC_CURSORLINE_PRESENT, DIAGNOSTICS_REPLACE, DiagnosticLayer,
    GuiResidentSemantics, GuideReplacement, GuideRun, ResidentMode, RowSplice as SemanticRowSplice,
    SELECTION_PRESENT,
};
use minga_wire::hand::gui_theme::{GuiTheme, ThemeSlot};
use minga_wire::hand::gui_window_overlay_delta::{
    CURSOR_VISIBLE, CURSORLINE_PRESENT, CursorShape, GuiWindowOverlayDelta, HOVER_SOURCE_PRESENT,
    OverlayCursorline,
};
use minga_wire::hand::register_font::RegisterFont;
use minga_wire::{Command, decode_command};

use crate::reference::REQUIRED_THEME_SLOTS;
use crate::state::{Cursorline, HiddenRange, Row, Semantics};

/// One entry of a row snapshot or a splice: a ref to a row the frontend holds, or a full row.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Entry {
    Ref { row_id: u64, content_hash: u32 },
    Full(Row),
}

impl Entry {
    /// A ref to `row`.
    pub fn to(row: &Row) -> Entry {
        Entry::Ref {
            row_id: row.row_id,
            content_hash: row.content_hash,
        }
    }
}

/// One splice of `gui_window_rows_delta` section 0x0B.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Splice {
    pub start_index: u32,
    pub delete_count: u32,
    pub insert: Vec<Entry>,
}

/// The sections a window command can carry after its header and rows. `None` leaves the section out of the command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Sections {
    pub selection: Option<GuiWindowContentSelection>,
    pub search_matches: Option<Vec<SearchMatch>>,
    pub diagnostic_ranges: Option<Vec<DiagnosticRange>>,
    pub document_highlights: Option<Vec<DocumentHighlight>>,
    pub annotations: Option<Vec<Annotation>>,
    pub geometry: Option<GuiWindowContentGeometry>,
    pub cursorline: Option<Cursorline>,
    pub scroll_presentation: Option<GuiWindowContentScrollPresentation>,
    pub hidden_rows: Option<Vec<HiddenRange>>,
}

fn put_u16(out: &mut Vec<u8>, value: u16) {
    out.extend_from_slice(&value.to_be_bytes());
}

fn put_u32(out: &mut Vec<u8>, value: u32) {
    out.extend_from_slice(&value.to_be_bytes());
}

fn put_u64(out: &mut Vec<u8>, value: u64) {
    out.extend_from_slice(&value.to_be_bytes());
}

fn put_string16(out: &mut Vec<u8>, bytes: &[u8]) {
    put_u16(
        out,
        u16::try_from(bytes.len()).expect("a label fits a u16 length"),
    );
    out.extend_from_slice(bytes);
}

/// One section: `section_id(1) + section_len(4) + payload`.
fn put_section(out: &mut Vec<u8>, id: u8, payload: &[u8]) {
    out.push(id);
    put_u32(
        out,
        u32::try_from(payload.len()).expect("a section fits a u32 length"),
    );
    out.extend_from_slice(payload);
}

/// One full row: `row_type(1) + row_id(8) + buf_line(4) + content_hash(4) + source_lines(4) + text_len(4) + text + span_count(2) + spans + inline_object_count(2) + inline objects`.
fn put_row(out: &mut Vec<u8>, row: &Row) {
    out.push(row.row_type);
    put_u64(out, row.row_id);
    put_u32(out, row.buf_line);
    put_u32(out, row.content_hash);
    put_u32(out, row.source_lines);
    put_u32(
        out,
        u32::try_from(row.text.len()).expect("row text fits a u32 length"),
    );
    out.extend_from_slice(&row.text);
    put_u16(
        out,
        u16::try_from(row.spans.len()).expect("spans fit a u16 count"),
    );
    for span in &row.spans {
        encode_span(span, out).expect("a span colour fits 24 bits");
    }
    put_u16(
        out,
        u16::try_from(row.inline_objects.len()).expect("inline objects fit a u16 count"),
    );
    for object in &row.inline_objects {
        put_u16(out, object.start_col);
        put_u16(out, object.end_col);
        out.push(object.kind);
        put_u32(out, object.object_id);
        put_string16(out, &object.label);
        put_string16(out, &object.accessibility_label);
    }
}

/// A `u32` count and that many tagged entries: `entry_type(1)`, then a ref or a full row.
fn put_entries(out: &mut Vec<u8>, entries: &[Entry]) {
    put_u32(
        out,
        u32::try_from(entries.len()).expect("entries fit a u32 count"),
    );
    for entry in entries {
        match entry {
            Entry::Ref {
                row_id,
                content_hash,
            } => {
                out.push(0);
                put_u64(out, *row_id);
                put_u32(out, *content_hash);
            }
            Entry::Full(row) => {
                out.push(1);
                put_row(out, row);
            }
        }
    }
}

/// Appends the shared sections that are present, and returns how many it wrote.
fn put_shared_sections(out: &mut Vec<u8>, sections: &Sections) -> u8 {
    let mut count = 0;
    let mut payload = Vec::new();
    if let Some(selection) = &sections.selection {
        payload.clear();
        encode_gui_window_content_selection(selection, &mut payload).expect("selection encodes");
        put_section(out, 0x03, &payload);
        count += 1;
    }
    if let Some(matches) = &sections.search_matches {
        payload.clear();
        encode_gui_window_content_search_matches(matches, &mut payload).expect("matches encode");
        put_section(out, 0x04, &payload);
        count += 1;
    }
    if let Some(ranges) = &sections.diagnostic_ranges {
        payload.clear();
        encode_gui_window_content_diagnostic_ranges(ranges, &mut payload)
            .expect("diagnostics encode");
        put_section(out, 0x05, &payload);
        count += 1;
    }
    if let Some(highlights) = &sections.document_highlights {
        payload.clear();
        encode_gui_window_content_document_highlights(highlights, &mut payload)
            .expect("highlights encode");
        put_section(out, 0x06, &payload);
        count += 1;
    }
    if let Some(annotations) = &sections.annotations {
        payload.clear();
        encode_gui_window_content_annotations(annotations, &mut payload)
            .expect("annotations encode");
        put_section(out, 0x07, &payload);
        count += 1;
    }
    if let Some(geometry) = &sections.geometry {
        payload.clear();
        encode_gui_window_content_geometry(geometry, &mut payload).expect("geometry encodes");
        put_section(out, 0x08, &payload);
        count += 1;
    }
    if let Some(cursorline) = &sections.cursorline {
        payload.clear();
        let wire = GuiWindowContentCursorline {
            row: cursorline.row,
            bg: cursorline.bg,
        };
        encode_gui_window_content_cursorline(&wire, &mut payload).expect("cursorline encodes");
        put_section(out, 0x09, &payload);
        count += 1;
    }
    if let Some(scroll) = &sections.scroll_presentation {
        payload.clear();
        encode_gui_window_content_scroll_presentation(scroll, &mut payload)
            .expect("scroll presentation encodes");
        put_section(out, 0x0A, &payload);
        count += 1;
    }
    if let Some(ranges) = &sections.hidden_rows {
        payload.clear();
        let wire: Vec<HiddenRowRange> = ranges
            .iter()
            .map(|range| HiddenRowRange {
                start_row: range.start_row,
                row_count: range.row_count,
            })
            .collect();
        encode_gui_window_content_hidden_rows(&wire, &mut payload).expect("hidden rows encode");
        put_section(out, 0x0D, &payload);
        count += 1;
    }
    count
}

/// Decodes the one command `bytes` holds, with the real decoder.
fn decode_one(bytes: &[u8]) -> Command {
    match decode_command(bytes, 0) {
        Ok((command, end)) => {
            assert_eq!(end, bytes.len(), "the built command decodes whole");
            command
        }
        Err(error) => panic!("a built command does not decode: {error:?}"),
    }
}

/// `gui_window_content` (0x80). `header` and `rows` are `None` to leave that section out, which makes the command invalid.
pub fn window_content(
    header: Option<&GuiWindowContentHeader>,
    rows: Option<&[Row]>,
    sections: &Sections,
) -> Command {
    let mut body = Vec::new();
    let mut count = 0;
    let mut payload = Vec::new();
    if let Some(header) = header {
        encode_gui_window_content_header(header, &mut payload).expect("header encodes");
        put_section(&mut body, 0x01, &payload);
        count += 1;
    }
    if let Some(rows) = rows {
        payload.clear();
        put_u32(
            &mut payload,
            u32::try_from(rows.len()).expect("rows fit a u32 count"),
        );
        for row in rows {
            put_row(&mut payload, row);
        }
        put_section(&mut body, 0x02, &payload);
        count += 1;
    }
    count += put_shared_sections(&mut body, sections);

    // `opcode(1) + payload_len(4) + section_count(1) + sections`.
    let mut bytes = vec![GUI_WINDOW_CONTENT];
    put_u32(
        &mut bytes,
        u32::try_from(body.len() + 1).expect("a command fits a u32 length"),
    );
    bytes.push(count);
    bytes.extend_from_slice(&body);
    decode_one(&bytes)
}

/// `gui_window_viewport_delta` (0xA1): a complete row snapshot of refs and full rows.
pub fn viewport_delta(
    header: Option<&GuiWindowViewportDeltaHeader>,
    entries: Option<&[Entry]>,
    sections: &Sections,
) -> Command {
    let mut body = Vec::new();
    let mut count = 0;
    let mut payload = Vec::new();
    if let Some(header) = header {
        encode_gui_window_viewport_delta_header(header, &mut payload).expect("header encodes");
        put_section(&mut body, 0x01, &payload);
        count += 1;
    }
    if let Some(entries) = entries {
        payload.clear();
        put_entries(&mut payload, entries);
        put_section(&mut body, 0x02, &payload);
        count += 1;
    }
    count += put_shared_sections(&mut body, sections);

    // `opcode(1) + section_count(1) + sections`.
    let mut bytes = vec![GUI_WINDOW_VIEWPORT_DELTA, count];
    bytes.extend_from_slice(&body);
    decode_one(&bytes)
}

/// The splice section of a `gui_window_rows_delta`: the counts the command claims, and its splices.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SpliceList {
    pub base_row_count: u32,
    pub result_row_count: u32,
    pub splices: Vec<Splice>,
}

/// `gui_window_rows_delta` (0xA2). `snapshot` is the legacy section 0x02 and `splices` is section 0x0B; a valid command carries exactly one of them.
pub fn rows_delta(
    header: Option<&GuiWindowRowsDeltaHeader>,
    snapshot: Option<&[Entry]>,
    splices: Option<&SpliceList>,
    sections: &Sections,
) -> Command {
    let mut body = Vec::new();
    let mut count = 0;
    let mut payload = Vec::new();
    if let Some(header) = header {
        encode_gui_window_rows_delta_header(header, &mut payload).expect("header encodes");
        put_section(&mut body, 0x01, &payload);
        count += 1;
    }
    if let Some(entries) = snapshot {
        payload.clear();
        put_entries(&mut payload, entries);
        put_section(&mut body, 0x02, &payload);
        count += 1;
    }
    if let Some(list) = splices {
        payload.clear();
        put_u32(&mut payload, list.base_row_count);
        put_u32(&mut payload, list.result_row_count);
        put_u32(
            &mut payload,
            u32::try_from(list.splices.len()).expect("splices fit a u32 count"),
        );
        for splice in &list.splices {
            put_u32(&mut payload, splice.start_index);
            put_u32(&mut payload, splice.delete_count);
            put_entries(&mut payload, &splice.insert);
        }
        put_section(&mut body, 0x0B, &payload);
        count += 1;
    }
    count += put_shared_sections(&mut body, sections);

    let mut bytes = vec![GUI_WINDOW_ROWS_DELTA, count];
    bytes.extend_from_slice(&body);
    decode_one(&bytes)
}

/// `gui_window_overlay_delta` (0xA0). Its fields are public, so it is built directly, with the flags its optional parts require.
pub fn overlay_delta(
    window_id: u16,
    content_epoch: u32,
    cursor: crate::state::Cursor,
    cursorline: Option<Cursorline>,
    hover_source: Option<Vec<DocumentHighlight>>,
) -> Command {
    let mut flags = 0;
    if cursor.visible {
        flags |= CURSOR_VISIBLE;
    }
    if cursorline.is_some() {
        flags |= CURSORLINE_PRESENT;
    }
    if hover_source.is_some() {
        flags |= HOVER_SOURCE_PRESENT;
    }
    Command::GuiWindowOverlayDelta(GuiWindowOverlayDelta {
        window_id,
        content_epoch,
        flags,
        cursor_row: cursor.row,
        cursor_col: cursor.col,
        cursor_shape: CursorShape::from_wire(cursor.shape).expect("a cursor shape of 0, 1 or 2"),
        cursorline: cursorline.map(|cursorline| OverlayCursorline {
            row: cursorline.row,
            bg: cursorline.bg,
        }),
        accessibility_cursor_utf16: 0xFFFF_FFFF,
        hover_source,
    })
}

/// A `gui_theme` with every required slot. Slot `s` gets the colour `seed + s`, so two themes with different seeds differ in every slot.
pub fn theme(seed: u32) -> Command {
    Command::GuiTheme(GuiTheme {
        slots: theme_slots(seed),
    })
}

/// The slots of `theme(seed)`.
pub fn theme_slots(seed: u32) -> Vec<ThemeSlot> {
    REQUIRED_THEME_SLOTS
        .iter()
        .map(|slot| {
            let rgb = (seed + u32::from(*slot)) & 0x00FF_FFFF;
            ThemeSlot {
                slot_id: *slot,
                r: (rgb >> 16) as u8,
                g: (rgb >> 8) as u8,
                b: rgb as u8,
            }
        })
        .collect()
}

/// `register_font`.
pub fn register_font(font_id: u8, name: &str) -> Command {
    Command::RegisterFont(RegisterFont {
        font_id,
        name: name.as_bytes().to_vec(),
    })
}

/// A `gui_indent_guides` for `window_id`, which the reference models only as a reference to that window.
pub fn indent_guides(window_id: u16) -> Command {
    Command::GuiIndentGuides(GuiIndentGuides {
        window_id,
        tab_width: 2,
        active_guide_col: 0xFFFF,
        guide_cols: Vec::new(),
        indent_levels: None,
    })
}

/// One `gui_resident_semantics` (0xA9) for `window_id`, carrying the header, cursor and guide configuration of `semantics`.
///
/// `mode` and `base_revision` say whether it is a keyframe (mode 0, base 0) or a delta on the revision the window holds. `splices` are `(start, delete count, insert count)`. `whole_layers` makes it replace the diagnostics and the annotations whole, with none of either, as a keyframe must; otherwise both are retained.
pub fn resident_semantics(
    window_id: u16,
    mode: ResidentMode,
    base_revision: u32,
    semantics: &Semantics,
    splices: &[(u32, u32, u32)],
    guide_replacements: Vec<GuideReplacement>,
    whole_layers: bool,
) -> Command {
    let mut flags = 0;
    if semantics.cursor_eligible {
        flags |= CURSOR_ELIGIBLE;
    }
    if semantics.cursorline.is_some() {
        flags |= SEMANTIC_CURSORLINE_PRESENT;
    }
    if semantics.selection.is_some() {
        flags |= SELECTION_PRESENT;
    }
    if whole_layers {
        flags |= DIAGNOSTICS_REPLACE | ANNOTATIONS_REPLACE;
    }
    Command::GuiResidentSemantics(GuiResidentSemantics {
        mode,
        window_id,
        content_epoch: semantics.content_epoch,
        base_semantic_revision: base_revision,
        result_semantic_revision: semantics.revision,
        target_row_revision: semantics.row_revision,
        row_count: semantics.row_count,
        first_row_id: semantics.first_row_id,
        last_row_id: semantics.last_row_id,
        flags,
        cursor_row: semantics.cursor_row,
        cursor_col: semantics.cursor_col,
        cursorline: semantics.cursorline,
        selection: semantics.selection,
        tab_width: semantics.tab_width,
        active_guide_col: semantics.active_guide_col,
        guide_cols: semantics.guide_cols.clone(),
        row_splices: splices
            .iter()
            .map(
                |(start_row, delete_count, insert_count)| SemanticRowSplice {
                    start_row: *start_row,
                    delete_count: *delete_count,
                    insert_count: *insert_count,
                },
            )
            .collect(),
        guide_replacements,
        diagnostics: if whole_layers {
            DiagnosticLayer::Replace(Vec::new())
        } else {
            DiagnosticLayer::Retain
        },
        annotations: if whole_layers {
            AnnotationLayer::Replace(Vec::new())
        } else {
            AnnotationLayer::Retain
        },
    })
}

/// The guide replacement for rows `start..end` that gives each row its level in `levels`, with one run per stretch of equal levels.
pub fn guide_replacement(levels: &[u16], start: u32, end: u32) -> GuideReplacement {
    let mut runs: Vec<GuideRun> = Vec::new();
    for row in start..end {
        let level = levels[row as usize];
        match runs.last_mut() {
            Some(run) if run.level == level => run.end_row = row + 1,
            _ => runs.push(GuideRun {
                start_row: row,
                end_row: row + 1,
                level,
            }),
        }
    }
    GuideReplacement {
        start_row: start,
        end_row: end,
        runs,
    }
}

/// The keyframe `gui_resident_semantics` that leaves exactly `semantics` for the window: mode 0, one guide replacement that covers every row, and whole, empty diagnostics and annotations.
pub fn hydration(window_id: u16, semantics: &Semantics) -> Command {
    let guides = guide_replacement(&semantics.guide_levels, 0, semantics.row_count);
    resident_semantics(
        window_id,
        ResidentMode::Keyframe,
        0,
        semantics,
        &[],
        vec![guides],
        true,
    )
}
