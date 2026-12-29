//! What a `gui_gutter` (0x7B) command means when it repeats a section, and builders for gutters that do.
//!
//! The rule (`README.md`, "Repeated gutter sections"): a section the schema marks `repeatable` is a chunk, and every copy adds its entries after the ones before it; any other section takes its last copy, so a second copy replaces the first whole. That is what the wire crate's generated decoder does (`minga_wire::generated::decode::decode_gui_gutter`, which reads each section into its field as it goes), and [`meaning`] states it apart from that decoder: it reads every section alone and folds the results by the rule, so a test can hold the decoder, and any frontend's reading of the same bytes, to it.
//!
//! The reference's neutral form holds no gutter contents ("Not modelled" in the README), so this rule is about what a gutter command says, not about state the reference commits. A frontend checks and commits the command as this rule reads it.

use minga_wire::codec::TooLarge;
use minga_wire::generated::encode::{
    encode_gui_gutter_authorship, encode_gui_gutter_authorship_added,
    encode_gui_gutter_authorship_labels, encode_gui_gutter_authorship_removed,
    encode_gui_gutter_blame_chunks, encode_gui_gutter_blame_column, encode_gui_gutter_config,
    encode_gui_gutter_cursor_diagnostic, encode_gui_gutter_diagnostic_overview,
    encode_gui_gutter_diagnostic_overview_marks, encode_gui_gutter_entries,
    encode_gui_gutter_resident, encode_gui_gutter_resident_overrides,
    encode_gui_gutter_review_marks, encode_gui_gutter_window,
};
use minga_wire::generated::enums::{GutterBlameMode, GutterBlameRole};
use minga_wire::generated::messages::{
    GuiGutter, GuiGutterAuthorship, GuiGutterBlameColumn, GuiGutterConfig,
    GuiGutterCursorDiagnostic, GuiGutterDiagnosticOverview, GuiGutterResident, GuiGutterWindow,
    GutterAuthoredLabel, GutterAuthoredRegion, GutterBlameGroup, GutterBlameSplicePart,
    GutterDiagnosticMark, GutterEntry, GutterReviewMark,
};
use minga_wire::generated::opcodes::GUI_GUTTER;
use minga_wire::{Command, decode_command};

use crate::state::Window;

/// One section of a `gui_gutter`: its id and its body.
pub type Section = (u8, Vec<u8>);

/// The sections that are chunks: resident overrides (0x05), authored regions added (0x07) and removed (0x08), diagnostic overview marks (0x0B), review row marks (0x0C) and blame splice parts (0x0F). These are the sections `docs/protocol_schema.toml` marks `repeatable`.
pub const CHUNKS: [u8; 6] = [0x05, 0x07, 0x08, 0x0B, 0x0C, 0x0F];

/// The sections that take their last copy: window (0x01), config (0x02), dense entries (0x03), resident header (0x04), authorship revision (0x06), cursor diagnostic (0x09), diagnostic overview header (0x0A), the authorship label table (0x0D) and the blame column header (0x0E). Dense entries and the label table are lists, but not chunks: a second copy replaces the list.
pub const SINGLETONS: [u8; 9] = [0x01, 0x02, 0x03, 0x04, 0x06, 0x09, 0x0A, 0x0D, 0x0E];

/// The bytes of one `gui_gutter`: the opcode, the section count, then each section as `id(1) + size(2) + body`, in the order given. The wire crate's encoder writes each field of a `GuiGutter` once; this writes whatever it is given, so a test can repeat a section.
pub fn bytes(sections: &[Section]) -> Vec<u8> {
    let mut out = vec![
        GUI_GUTTER,
        u8::try_from(sections.len()).expect("at most 255 sections"),
    ];
    for (id, body) in sections {
        out.push(*id);
        let size = u16::try_from(body.len()).expect("a gutter section fits a u16 size");
        out.extend_from_slice(&size.to_be_bytes());
        out.extend_from_slice(body);
    }
    out
}

/// What the wire crate's decoder reads from [`bytes`]`(sections)`. Panics when it does not decode whole.
pub fn decoded(sections: &[Section]) -> GuiGutter {
    match command(sections) {
        Command::GuiGutter(gutter) => gutter,
        other => panic!("a gutter decoded as {other:?}"),
    }
}

/// The `gui_gutter` command [`bytes`]`(sections)` decodes to, for a frame.
pub fn command(sections: &[Section]) -> Command {
    let bytes = bytes(sections);
    match decode_command(&bytes, 0) {
        Ok((command, end)) => {
            assert_eq!(end, bytes.len(), "the built gutter decodes whole");
            command
        }
        Err(error) => panic!("a built gutter does not decode: {error:?}"),
    }
}

/// What `sections` mean by the rule: each section read alone, then folded in order, a chunk adding its entries to the ones before it and any other section replacing what an earlier copy said. A section id the schema lacks reads as nothing, as the decoder skips it.
pub fn meaning(sections: &[Section]) -> GuiGutter {
    let mut held = GuiGutter::default();
    for section in sections {
        let alone = decoded(std::slice::from_ref(section));
        last(&mut held.window, alone.window);
        last(&mut held.config, alone.config);
        last(&mut held.entries, alone.entries);
        last(&mut held.resident, alone.resident);
        chunk(&mut held.resident_overrides, alone.resident_overrides);
        last(&mut held.authorship, alone.authorship);
        chunk(&mut held.authorship_added, alone.authorship_added);
        chunk(&mut held.authorship_removed, alone.authorship_removed);
        last(&mut held.cursor_diagnostic, alone.cursor_diagnostic);
        last(&mut held.diagnostic_overview, alone.diagnostic_overview);
        chunk(
            &mut held.diagnostic_overview_marks,
            alone.diagnostic_overview_marks,
        );
        chunk(&mut held.review_marks, alone.review_marks);
        last(&mut held.authorship_labels, alone.authorship_labels);
        last(&mut held.blame_column, alone.blame_column);
        chunk(&mut held.blame_chunks, alone.blame_chunks);
    }
    held
}

fn last<T>(held: &mut Option<T>, copy: Option<T>) {
    if copy.is_some() {
        *held = copy;
    }
}

fn chunk<T>(held: &mut Option<Vec<T>>, copy: Option<Vec<T>>) {
    if let Some(entries) = copy {
        held.get_or_insert_with(Vec::new).extend(entries);
    }
}

fn section<T: ?Sized>(
    id: u8,
    value: &T,
    encode: fn(&T, &mut Vec<u8>) -> Result<(), TooLarge>,
) -> Section {
    let mut body = Vec::new();
    encode(value, &mut body).expect("a gutter section encodes");
    (id, body)
}

/// Section 0x01 for `window_id`, at row `row`.
pub fn window_section(window_id: u16, row: u16) -> Section {
    let window = GuiGutterWindow {
        window_id,
        content_row: row,
        content_col: 0,
        content_height: 10,
        is_active: 1,
        content_width: 40,
    };
    section(0x01, &window, encode_gui_gutter_window)
}

/// Section 0x02 with the cursor on `cursor_line`.
pub fn config_section(cursor_line: u32) -> Section {
    let config = GuiGutterConfig {
        cursor_line,
        line_number_style: 1,
        line_number_width: 3,
        sign_col_width: 2,
    };
    section(0x02, &config, encode_gui_gutter_config)
}

/// Section 0x04: a resident gutter of `line_count` source lines in `content_epoch`, replacing its overrides.
pub fn resident_section(content_epoch: u32, line_count: u32) -> Section {
    let resident = GuiGutterResident {
        content_epoch,
        line_count,
        retain_overrides: 0,
    };
    section(0x04, &resident, encode_gui_gutter_resident)
}

/// Section 0x06.
pub fn authorship_section(kind: u8, base_revision: u64, revision: u64) -> Section {
    let authorship = GuiGutterAuthorship {
        kind,
        base_revision,
        revision,
    };
    section(0x06, &authorship, encode_gui_gutter_authorship)
}

/// Section 0x07, one chunk of added regions.
pub fn added_section(regions: &[GutterAuthoredRegion]) -> Section {
    section(0x07, regions, encode_gui_gutter_authorship_added)
}

/// Section 0x0D, the whole label table.
pub fn labels_section(labels: &[GutterAuthoredLabel]) -> Section {
    section(0x0D, labels, encode_gui_gutter_authorship_labels)
}

/// A pending-text region (role 0) of `unit` on source line `line`.
pub fn pending(unit: u64, line: u32) -> GutterAuthoredRegion {
    GutterAuthoredRegion {
        role: 0,
        unit,
        first_line: line,
        first_column: 0,
        last_line: line,
    }
}

/// A label for `unit`.
pub fn label(unit: u64, text: &str) -> GutterAuthoredLabel {
    GutterAuthoredLabel {
        unit,
        label: text.as_bytes().to_vec(),
    }
}

/// A valid resident gutter for `window` that sends its authorship revision (0x06) and its label table (0x0D) twice.
///
/// The first copies would not stand alone: a retain (kind 1) of revision 5, which a keyframe has no base for, and a label `stale`. The last copies are a snapshot of revision 2 with one pending region of unit 7 on line 0 and the label `agent` for unit 7, which is a valid snapshot for any resident window with at least one source line. By the rule the command means the last copies and the region, so a frontend checks and commits exactly that snapshot, and the first copies are never checked or held.
///
/// Panics when `window` holds no source line.
pub fn repeated_authorship(window: &Window) -> Vec<Section> {
    let line_count: u32 = window.rows.iter().map(|row| row.source_lines).sum();
    assert!(line_count > 0, "the window holds at least one source line");
    vec![
        window_section(window.window_id, 0),
        config_section(0),
        resident_section(window.content_epoch, line_count),
        section(0x05, &[][..], encode_gui_gutter_resident_overrides),
        authorship_section(1, 5, 5),
        labels_section(&[label(7, "stale")]),
        added_section(&[pending(7, 0)]),
        authorship_section(0, 0, 2),
        labels_section(&[label(7, "agent")]),
    ]
}

/// Every section of `gui_gutter`, each sent twice with different values, the copies of a section not next to each other. It is not a valid gutter (it carries dense and resident entries, and an overview that both retains and sends marks); it is only for the reading rule.
pub fn every_section_twice(window_id: u16) -> Vec<Section> {
    let entry = |buf_line: u32| GutterEntry {
        buf_line,
        display_type: 0,
        sign_type: 1,
        fold_end_line: 0xFFFF_FFFF,
        sign_fg: 0,
        sign_text: Vec::new(),
    };
    let overview = |revision: u64, retain: u8| GuiGutterDiagnosticOverview { revision, retain };
    let message = |text: &str| GuiGutterCursorDiagnostic {
        message: text.as_bytes().to_vec(),
    };
    let mark = |line: u32| GutterDiagnosticMark { line, severity: 0 };
    let review = |row_id: u64| GutterReviewMark { row_id, kind: 2 };
    let copy = |n: u32| -> Vec<Section> {
        let wide = u64::from(n);
        let blame = GuiGutterBlameColumn {
            mode: GutterBlameMode::Snapshot,
            content_epoch: 2,
            buffer_sequence: 7,
            source_line_count: n,
            width_cells: 12,
            base_revision: 0,
            revision: wide,
            offer: wide + 10,
            part_count: n,
        };
        let part = GutterBlameSplicePart {
            start_line: 0,
            delete_line_count: 0,
            part: (n - 1) as u16,
            groups: vec![GutterBlameGroup {
                group_id: wide + 20,
                line_count: 1,
                role: GutterBlameRole::Commit,
                flags: 3,
                label: format!("author {n} · 2d").into_bytes(),
            }],
        };
        vec![
            window_section(window_id, n as u16),
            config_section(n),
            section(0x03, &[entry(n)][..], encode_gui_gutter_entries),
            resident_section(n, n + 10),
            section(
                0x05,
                &[entry(n + 20)][..],
                encode_gui_gutter_resident_overrides,
            ),
            authorship_section(2, wide, wide + 1),
            added_section(&[pending(wide, n)]),
            section(
                0x08,
                &[pending(wide + 30, n)][..],
                encode_gui_gutter_authorship_removed,
            ),
            section(
                0x09,
                &message(&format!("message {n}")),
                encode_gui_gutter_cursor_diagnostic,
            ),
            section(
                0x0A,
                &overview(wide + 40, (n % 2) as u8),
                encode_gui_gutter_diagnostic_overview,
            ),
            section(
                0x0B,
                &[mark(n + 50)][..],
                encode_gui_gutter_diagnostic_overview_marks,
            ),
            section(
                0x0C,
                &[review(wide + 60)][..],
                encode_gui_gutter_review_marks,
            ),
            labels_section(&[label(wide, &format!("label {n}"))]),
            section(0x0E, &blame, encode_gui_gutter_blame_column),
            section(0x0F, &[part][..], encode_gui_gutter_blame_chunks),
        ]
    };
    let mut sections = copy(1);
    sections.extend(copy(2));
    sections
}
