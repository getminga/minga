//! The crate's own tests: what the reference harness does not reach (`rust/reference/README.md`, "Not modelled"), and the properties of the committed model that are about how it is stored rather than what it holds.

mod conversation;
mod layers;
mod publish;
mod rows;
mod text;

use minga_reference::build::{Entry, Splice, SpliceList, rows_delta, theme};
use minga_reference::frame::Frame as ReferenceFrame;
use minga_reference::generate::{content_hash, rows_delta_header, sections_of};
use minga_reference::harness::check_frames;
use minga_reference::state::Row as NeutralRow;
use minga_reference::state::Window as NeutralWindow;
use minga_wire::Command;
use minga_wire::generated::enums::FrameRejectionReason;

use crate::frame::{Frame, FrameEnd, Status};
use crate::model::Model;
use crate::neutral::to_neutral;

/// Applies a reference frame through `Model::apply` and returns this crate's status.
fn apply(model: &mut Model, frame: &ReferenceFrame) -> Option<Status> {
    let end = match frame.end() {
        minga_reference::FrameEnd::Commit(commit) => FrameEnd::Commit(commit),
        minga_reference::FrameEnd::Truncated => FrameEnd::Truncated,
        minga_reference::FrameEnd::DecodeFailure => FrameEnd::DecodeFailure,
    };
    model.apply(&Frame {
        begin: frame.begin(),
        commands: frame.commands(),
        end,
    })
}

/// A keyframe carrying a theme and `commands`.
fn keyframe(frame_seq: u32, mut commands: Vec<Command>) -> ReferenceFrame {
    commands.insert(0, theme(1));
    ReferenceFrame::committed(1, frame_seq, 0, commands)
}

/// A delta on the frame before it.
fn delta(frame_seq: u32, commands: Vec<Command>) -> ReferenceFrame {
    ReferenceFrame::committed(1, frame_seq, frame_seq - 1, commands)
}

/// Applies `frames` to the model and to the reference and panics where they part.
fn same_as_reference(frames: &[ReferenceFrame]) {
    if let Err(divergence) = check_frames::<Model>(frames) {
        panic!("{divergence}");
    }
}

/// The reason of a rejection, or a panic naming what came instead.
fn rejected(status: Option<Status>) -> FrameRejectionReason {
    match status {
        Some(Status::Rejected(rejected)) => {
            FrameRejectionReason::from_wire(rejected.reason).expect("a reason in the vocabulary")
        }
        other => panic!("expected a rejection, got {other:?}"),
    }
}

fn applied(status: Option<Status>) {
    assert!(
        matches!(status, Some(Status::Applied(_))),
        "expected frame_applied, got {status:?}"
    );
}

/// A row of `row_type` standing for `source_lines` lines, with its own id and the content hash the reference computes.
fn row(row_id: u64, row_type: u8, source_lines: u32, text: &str) -> NeutralRow {
    let mut row = NeutralRow {
        row_type,
        row_id,
        buf_line: 0,
        content_hash: 0,
        source_lines,
        text: text.as_bytes().to_vec(),
        spans: Vec::new(),
        inline_objects: Vec::new(),
    };
    row.content_hash = content_hash(&row);
    row
}

/// A `gui_window_rows_delta` that turns `before` into `after` with `splices`, carrying everything else `after` holds.
fn splice_delta(before: &NeutralWindow, after: &NeutralWindow, splices: Vec<Splice>) -> Command {
    rows_delta(
        Some(&rows_delta_header(after)),
        None,
        Some(&SpliceList {
            base_row_count: before.rows.len() as u32,
            result_row_count: after.rows.len() as u32,
            splices,
        }),
        &sections_of(after),
    )
}

/// One splice that deletes `delete_count` rows at `start_index` and inserts `rows` whole.
fn splice(start_index: u32, delete_count: u32, rows: &[NeutralRow]) -> Splice {
    Splice {
        start_index,
        delete_count,
        insert: rows.iter().cloned().map(Entry::Full).collect(),
    }
}

/// The committed model in the neutral form, for comparing before and after.
fn neutral(model: &Model) -> minga_reference::state::Committed {
    to_neutral(model.committed())
}
