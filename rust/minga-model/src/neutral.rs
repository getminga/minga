//! The model under the reference harness: `FrameModel` for `Model`, and the committed model turned into the reference's neutral form (`rust/reference/src/state.rs`).

use minga_reference::frame::{
    Frame as ReferenceFrame, FrameEnd as ReferenceEnd, Status as ReferenceStatus,
};
use minga_reference::harness::FrameModel;
use minga_reference::state as neutral;

use crate::frame::{Frame, FrameEnd, Status};
use crate::model::{Committed, Model};
use crate::pure::rows::StoreMode;
use crate::semantics::ResidentSemantics;
use crate::store::Row;
use crate::window::Window;

/// Applies a reference frame through `Model::apply`.
pub fn apply_reference_frame(model: &mut Model, frame: &ReferenceFrame) -> Option<ReferenceStatus> {
    let end = match frame.end() {
        ReferenceEnd::Commit(commit) => FrameEnd::Commit(commit),
        ReferenceEnd::Truncated => FrameEnd::Truncated,
        ReferenceEnd::DecodeFailure => FrameEnd::DecodeFailure,
    };
    let status = Model::apply(
        model,
        &Frame {
            begin: frame.begin(),
            commands: frame.commands(),
            end,
        },
    )?;
    Some(match status {
        Status::Applied(status) => ReferenceStatus::Applied(status),
        Status::Rejected(status) => ReferenceStatus::Rejected(status),
        Status::RefMiss(status) => ReferenceStatus::RefMiss(status),
    })
}

impl FrameModel for Model {
    fn new() -> Model {
        Model::new()
    }

    fn apply(&mut self, frame: &ReferenceFrame) -> Option<ReferenceStatus> {
        apply_reference_frame(self, frame)
    }

    fn committed(&self) -> neutral::Committed {
        to_neutral(Model::committed(self))
    }
}

/// The committed model in the neutral form.
pub fn to_neutral(committed: &Committed) -> neutral::Committed {
    neutral::Committed {
        identity: committed.identity().map(|identity| neutral::Identity {
            generation: identity.generation,
            frame_seq: identity.frame_seq,
        }),
        theme: committed
            .theme()
            .colors()
            .iter()
            .map(|color| neutral::ThemeColor {
                slot: color.slot,
                rgb: color.rgb,
            })
            .collect(),
        fonts: committed
            .fonts()
            .values()
            .map(|font| neutral::Font {
                id: font.id,
                name: font.family.as_bytes().to_vec(),
            })
            .collect(),
        windows: committed.windows().values().map(window).collect(),
    }
}

fn window(window: &Window) -> neutral::Window {
    let store = window.store();
    let lines = match window.mode() {
        StoreMode::Windowed => None,
        _ => Some(store.resident_lines()),
    };
    let rows = store
        .rows()
        .iter()
        .enumerate()
        .map(|(index, row)| {
            let buf_line = match &lines {
                Some(lines) => lines[index],
                None => row.sent_buf_line(),
            };
            neutral_row(row, buf_line)
        })
        .collect();
    let cursor = window.cursor();
    neutral::Window {
        window_id: window.window_id(),
        content_epoch: window.content_epoch(),
        mode: match window.mode() {
            StoreMode::Windowed => neutral::StoreMode::Windowed,
            StoreMode::Resident => neutral::StoreMode::Resident,
            StoreMode::ResidentWrapped => neutral::StoreMode::ResidentWrapped,
        },
        cursor: neutral::Cursor {
            visible: cursor.visible,
            row: cursor.row,
            col: cursor.col,
            shape: cursor.shape,
        },
        scroll_left: window.scroll_left(),
        rows,
        hidden_rows: window
            .hidden_rows()
            .iter()
            .map(|range| neutral::HiddenRange {
                start_row: range.start_row,
                row_count: range.row_count,
            })
            .collect(),
        selection: window.selection().cloned(),
        search_matches: window.search_matches().to_vec(),
        diagnostic_ranges: window.diagnostic_ranges().to_vec(),
        document_highlights: window.document_highlights().to_vec(),
        annotations: window
            .annotations()
            .iter()
            .map(|annotation| minga_wire::generated::messages::Annotation {
                row: annotation.row,
                kind: annotation.kind,
                fg: annotation.fg,
                bg: annotation.bg,
                text: annotation.text.as_bytes().to_vec(),
            })
            .collect(),
        geometry: window.geometry().cloned(),
        cursorline: window.cursorline().map(|cursorline| neutral::Cursorline {
            row: cursorline.row,
            bg: cursorline.bg,
        }),
        scroll_presentation: window.scroll_presentation().cloned(),
        semantics: window.semantics().map(semantics),
    }
}

fn neutral_row(row: &Row, buf_line: u32) -> neutral::Row {
    neutral::Row {
        row_type: row.row_type(),
        row_id: row.row_id(),
        buf_line,
        content_hash: row.content_hash(),
        source_lines: row.source_lines(),
        text: row.text().as_bytes().to_vec(),
        spans: row.spans().to_vec(),
        inline_objects: row
            .inline_objects()
            .iter()
            .map(|object| neutral::InlineObject {
                start_col: object.start_col,
                end_col: object.end_col,
                kind: object.kind,
                object_id: object.object_id,
                label: object.label.as_bytes().to_vec(),
                accessibility_label: object.accessibility_label.as_bytes().to_vec(),
            })
            .collect(),
    }
}

fn semantics(semantics: &ResidentSemantics) -> neutral::Semantics {
    neutral::Semantics {
        content_epoch: semantics.content_epoch(),
        revision: semantics.revision(),
        row_revision: semantics.row_revision(),
        row_count: semantics.row_count(),
        first_row_id: semantics.first_row_id(),
        last_row_id: semantics.last_row_id(),
        cursor_eligible: semantics.cursor_eligible(),
        cursor_row: semantics.cursor_row(),
        cursor_col: semantics.cursor_col(),
        cursorline: semantics.cursorline(),
        selection: semantics.selection(),
        tab_width: semantics.tab_width(),
        active_guide_col: semantics.active_guide_col(),
        guide_cols: semantics.guide_cols().to_vec(),
        guide_levels: semantics.guide_levels().iter().copied().collect(),
    }
}

minga_reference::frame_model_tests!(Model);
