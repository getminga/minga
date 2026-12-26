//! How the committed model is published: a frame installs its whole model in one step or nothing at all, a published model never changes afterwards, a new one shares what did not change, and the connection's items are answered with the frame's numbers.

use minga_reference::bugs::text_window;
use minga_reference::build::{indent_guides, register_font, theme};
use minga_reference::frame::Frame as ReferenceFrameOf;
use minga_reference::generate::full_window;
use minga_reference::state::{StoreMode, Window as NeutralWindow};
use minga_wire::generated::enums::{FrameRejectionDisposition, FrameRejectionReason};
use minga_wire::generated::messages::Span;
use minga_wire::hand::begin_frame::BeginFrame;
use minga_wire::hand::commit_frame::CommitFrame;
use minga_wire::outbound::{FrameApplied, FrameRejected, Outbound};
use minga_wire::{DecodeError, ErrorKind};

use super::{applied, apply, delta, keyframe, neutral, rejected, row, splice, splice_delta};
use crate::connection::{AssemblyFailure, Delivery, FailureCause, Frame as Transaction};
use crate::frame::Status;
use crate::model::Model;
use crate::pure::rows::ROW_NORMAL;
use crate::store::Row;

/// A windowed window of `count` rows, ids 1 and up.
fn windowed(count: u32) -> NeutralWindow {
    let mut window = text_window(1, 1, StoreMode::Windowed, &[]);
    window.rows = (0..count)
        .map(|line| {
            let mut row = row(u64::from(line) + 1, ROW_NORMAL, 1, "fn main() {}");
            row.buf_line = line;
            row
        })
        .collect();
    window
}

/// `before` with row `index` replaced by a new row, and the delta that does it.
fn replace_row(
    before: &NeutralWindow,
    index: usize,
    row_id: u64,
) -> (NeutralWindow, minga_wire::Command) {
    let mut fresh = row(row_id, ROW_NORMAL, 1, "fn changed() {}");
    fresh.buf_line = before.rows[index].buf_line;
    let mut after = before.clone();
    after.rows[index] = fresh.clone();
    let command = splice_delta(before, &after, vec![splice(index as u32, 1, &[fresh])]);
    (after, command)
}

/// A frame whose last command fails changes nothing, not even what its earlier commands staged; and a frame that passes leaves the model a reader held before it exactly as it was.
#[test]
fn a_frame_publishes_whole_or_not_at_all() {
    let window = windowed(50);
    let mut model = Model::new();
    applied(apply(&mut model, &keyframe(1, vec![full_window(&window)])));
    let held = model.committed().clone();
    let before = neutral(&model);

    // A good splice, then a row that names a font nobody registered.
    let (after, good) = replace_row(&window, 10, 1001);
    let mut bad_font = row(1002, ROW_NORMAL, 1, "x");
    bad_font.buf_line = 20;
    bad_font.spans.push(Span {
        start_col: 0,
        end_col: 1,
        fg: 0,
        bg: 0,
        attrs: 0,
        font_weight: 0,
        font_id: 9,
    });
    let mut unfinished = after.clone();
    unfinished.rows[20] = bad_font.clone();
    let failing = splice_delta(&after, &unfinished, vec![splice(20, 1, &[bad_font])]);
    assert_eq!(
        rejected(apply(
            &mut model,
            &delta(2, vec![good.clone(), failing.clone()])
        )),
        FrameRejectionReason::MissingFontResource
    );
    assert_eq!(neutral(&model), before);

    // A good splice, then a command that names a window the frame does not hold: a reference miss, which changes nothing either.
    let status = apply(&mut model, &delta(2, vec![good.clone(), indent_guides(7)]));
    assert!(
        matches!(status, Some(Status::RefMiss(miss)) if miss.window_id == 7 && miss.last_applied_frame_seq == 1)
    );
    assert_eq!(neutral(&model), before);

    // The same font registered later in the frame is enough, and the reader's earlier model does not move.
    applied(apply(
        &mut model,
        &delta(2, vec![good, failing, register_font(9, "Fira Code")]),
    ));
    assert_ne!(neutral(&model), before);
    assert_eq!(super::super::neutral::to_neutral(&held), before);
}

#[test]
fn only_a_keyframe_can_start_a_new_generation() {
    let mut model = Model::new();
    applied(apply(&mut model, &keyframe(10, Vec::new())));
    let before = neutral(&model);

    let incoming = ReferenceFrameOf::committed(2, 11, 10, vec![theme(2)]);
    let (status, kept) = model.handle_checked(&transaction(&incoming), |_, _| Ok("chrome"));
    assert_eq!(
        status,
        Some(Outbound::FrameRejected(FrameRejected {
            generation: 2,
            frame_seq: 11,
            last_applied_frame_seq: 10,
            reason: FrameRejectionReason::BaseSequenceMismatch.to_wire(),
            disposition: 1,
        }))
    );
    assert_eq!(kept, None);
    assert_eq!(neutral(&model), before);

    let malformed = incoming.with_end(minga_reference::FrameEnd::Commit(CommitFrame {
        frame_seq: 99,
        input_seq: 0,
    }));
    assert_eq!(
        rejected(apply(&mut model, &malformed)),
        FrameRejectionReason::CommitSequenceMismatch
    );
    assert_eq!(neutral(&model), before);

    let current = ReferenceFrameOf::committed(1, 12, 10, vec![theme(3)]);
    assert_eq!(
        model.handle(&transaction(&current)),
        Some(Outbound::FrameApplied(FrameApplied {
            generation: 1,
            frame_seq: 12,
        }))
    );

    let recovery = ReferenceFrameOf::committed(2, 13, 0, vec![theme(4)]);
    assert_eq!(
        model.handle(&transaction(&recovery)),
        Some(Outbound::FrameApplied(FrameApplied {
            generation: 2,
            frame_seq: 13,
        }))
    );
}

/// A one-row delta to a large window shares the row vector's structure with the model before it: every leaf of the new vector but the few the splice touched is the same memory as a leaf of the old one, and the rows in it share their content. A rebuilt vector would have no leaf in common. `tests/sharing.rs` bounds what the whole apply allocates, which also covers the row-id index, and `benches/apply.rs` times it.
#[test]
fn a_one_row_delta_shares_the_rows_it_does_not_touch() {
    let window = windowed(10_000);
    let mut model = Model::new();
    applied(apply(&mut model, &keyframe(1, vec![full_window(&window)])));
    let held = model.committed().clone();
    let (_, command) = replace_row(&window, 5_000, 20_000);
    applied(apply(&mut model, &delta(2, vec![command])));

    let old = held.window(1).unwrap().store();
    let new = model.committed().window(1).unwrap().store();
    assert_eq!(old.row(5_000).unwrap().row_id(), 5_001);
    assert_eq!(new.row(5_000).unwrap().row_id(), 20_000);
    for index in [0, 4_999, 5_001, 9_999] {
        assert!(
            new.row(index)
                .unwrap()
                .shares_content_with(old.row(index).unwrap())
        );
    }
    let old_leaves: std::collections::HashSet<*const Row> =
        old.rows().leaves().map(|leaf| leaf.as_ptr()).collect();
    let new_leaves: Vec<*const Row> = new.rows().leaves().map(|leaf| leaf.as_ptr()).collect();
    let fresh = new_leaves
        .iter()
        .filter(|leaf| !old_leaves.contains(leaf))
        .count();
    assert!(new_leaves.len() > 100, "{} leaves", new_leaves.len());
    assert!(
        fresh <= 3,
        "{fresh} of {} leaves are new after a one-row delta",
        new_leaves.len()
    );

    assert!(new.row_by_id(5_001).is_none());
    assert!(
        new.row_by_id(9_999)
            .unwrap()
            .shares_content_with(old.row(9_998).unwrap())
    );
}

fn begin(generation: u32, frame_seq: u32, base_frame_seq: u32) -> BeginFrame {
    BeginFrame {
        frame_seq,
        base_frame_seq,
        generation,
    }
}

/// `Model::handle` answers every item the connection delivers with the numbers of the frame it is about, including a transaction that did not decode, which a frame from an older generation still does not get.
#[test]
fn connection_items_are_answered_with_their_frame() {
    let window = windowed(3);
    let mut model = Model::new();
    let first = keyframe(1, vec![full_window(&window)]);
    let answer = model.handle(&Delivery::Frame(Transaction {
        begin: begin(4, 10, 0),
        commands: first.commands().to_vec(),
        commit: CommitFrame {
            frame_seq: 10,
            input_seq: 0,
        },
    }));
    assert_eq!(
        answer,
        Some(Outbound::FrameApplied(FrameApplied {
            generation: 4,
            frame_seq: 10
        }))
    );

    let failure = |generation, cause| {
        Delivery::Failed(AssemblyFailure {
            begin: Some(begin(generation, 11, 10)),
            cause,
        })
    };
    let undecoded = FailureCause::Decode(DecodeError {
        opcode: None,
        offset: 0,
        kind: ErrorKind::UnexpectedEnd,
    });
    assert_eq!(
        model.handle(&failure(4, undecoded.clone())),
        Some(Outbound::FrameRejected(FrameRejected {
            generation: 4,
            frame_seq: 11,
            last_applied_frame_seq: 10,
            reason: FrameRejectionReason::DecodeFailure.to_wire(),
            disposition: 1,
        }))
    );
    assert_eq!(
        model.handle(&failure(5, FailureCause::Truncated)),
        Some(Outbound::FrameRejected(FrameRejected {
            generation: 5,
            frame_seq: 11,
            last_applied_frame_seq: 10,
            reason: FrameRejectionReason::Truncation.to_wire(),
            disposition: 1,
        }))
    );
    assert_eq!(model.handle(&failure(3, undecoded)), None);
    assert_eq!(
        model.handle(&Delivery::Failed(AssemblyFailure {
            begin: None,
            cause: FailureCause::Truncated
        })),
        None
    );
    assert_eq!(model.handle(&Delivery::Commands(Vec::new())), None);
    assert_eq!(model.committed().last_applied_frame_seq(), 10);
}

/// A caller's check runs on the model a valid frame would leave, and a refusal rejects the frame with the caller's reason and publishes nothing; a frame `validate` already refused never reaches the check.
#[test]
fn a_caller_check_can_refuse_a_frame_before_it_is_published() {
    let window = windowed(3);
    let mut model = Model::new();
    let first = keyframe(1, vec![full_window(&window)]);
    let (status, kept) = model.handle_checked(&transaction(&first), |next, frame| {
        assert!(next.window(1).is_some(), "the check sees the staged window");
        assert_eq!(frame.begin.frame_seq, 1);
        Ok("kept")
    });
    assert_eq!(
        status,
        Some(Outbound::FrameApplied(FrameApplied {
            generation: 1,
            frame_seq: 1
        }))
    );
    assert_eq!(kept, Some("kept"));
    let held = neutral(&model);

    let (_, command) = replace_row(&window, 1, 77);
    let second = transaction(&delta(2, vec![command]));
    for (reason, disposition) in [
        (
            FrameRejectionReason::ResourcePolicy,
            FrameRejectionDisposition::TerminalFrontendFailure,
        ),
        (
            FrameRejectionReason::InvalidRetainedRows,
            FrameRejectionDisposition::RetryableRecovery,
        ),
    ] {
        let (status, kept) = model.handle_checked(&second, |_, _| Err::<(), _>(reason.into()));
        assert_eq!(
            status,
            Some(Outbound::FrameRejected(FrameRejected {
                generation: 1,
                frame_seq: 2,
                last_applied_frame_seq: 1,
                reason: reason.to_wire(),
                disposition: disposition.to_wire(),
            }))
        );
        assert_eq!(kept, None);
        assert_eq!(neutral(&model), held, "a refused frame publishes nothing");
    }

    // A frame on the wrong base is refused by `validate`, so the check never runs.
    let stale = ReferenceFrameOf::committed(1, 3, 2, Vec::new());
    let (_, kept) = model.handle_checked(&transaction(&stale), |_, _| -> Result<(), _> {
        panic!("the check ran for a frame validate refused")
    });
    assert_eq!(kept, None);
}

#[test]
fn resource_policy_rejection_uses_terminal_frontend_failure_disposition() {
    use minga_wire::generated::enums::FrameRejectionDisposition;

    let window = windowed(2);
    let mut model = Model::new();
    let frame = keyframe(1, vec![full_window(&window)]);
    let (status, kept) = model.handle_checked(&transaction(&frame), |_, _| {
        Err::<(), _>(FrameRejectionReason::ResourcePolicy.into())
    });
    assert_eq!(kept, None);
    assert_eq!(
        status,
        Some(Outbound::FrameRejected(FrameRejected {
            generation: 1,
            frame_seq: 1,
            last_applied_frame_seq: 0,
            reason: FrameRejectionReason::ResourcePolicy.to_wire(),
            disposition: FrameRejectionDisposition::TerminalFrontendFailure.to_wire(),
        }))
    );
}

/// A reference frame as the connection delivers it.
fn transaction(frame: &ReferenceFrameOf) -> Delivery {
    let minga_reference::FrameEnd::Commit(commit) = frame.end() else {
        panic!("a committed frame")
    };
    Delivery::Frame(Transaction {
        begin: frame.begin().clone(),
        commands: frame.commands().to_vec(),
        commit: commit.clone(),
    })
}

fn apply_limited(
    model: &mut Model,
    frame: &ReferenceFrameOf,
    limits: crate::limits::FrameLimits,
) -> Option<Status> {
    let end = match frame.end() {
        minga_reference::FrameEnd::Commit(commit) => crate::frame::FrameEnd::Commit(commit),
        minga_reference::FrameEnd::Truncated => crate::frame::FrameEnd::Truncated,
        minga_reference::FrameEnd::DecodeFailure => crate::frame::FrameEnd::DecodeFailure,
    };
    model.apply_with_limits(
        &crate::frame::Frame {
            begin: frame.begin(),
            commands: frame.commands(),
            end,
        },
        limits,
    )
}

#[test]
fn pre_allocation_resource_limits_reject_before_staging() {
    use crate::limits::FrameLimits;
    use minga_reference::state::InlineObject;
    use minga_wire::Command;
    use minga_wire::hand::agent_conversation::{
        MessageBody, Transcript, TranscriptMessage, TranscriptUpdate,
    };

    let mut unbuilt = windowed(3);
    unbuilt.rows[0].spans.push(Span {
        start_col: 0,
        end_col: 1,
        font_id: 99,
        ..Span::default()
    });
    // 1. Command count rejects before staging an invalid window command.
    let mut model = Model::new();
    let over_cmds = keyframe(
        1,
        vec![
            full_window(&unbuilt),
            Command::SetTitle(minga_wire::hand::set_title::SetTitle {
                title: b"x".to_vec(),
            }),
        ],
    );
    assert_eq!(
        rejected(apply_limited(
            &mut model,
            &over_cmds,
            FrameLimits {
                commands: 2,
                window_rows: 16,
                staging_bytes: 1024,
            },
        )),
        FrameRejectionReason::ResourcePolicy
    );
    assert!(model.committed().windows().is_empty());

    // 2. Window row count rejects before allocating or indexing incoming rows (even if a row has a bad font id).
    let over_rows = keyframe(1, vec![full_window(&unbuilt)]);
    assert_eq!(
        rejected(apply_limited(
            &mut model,
            &over_rows,
            FrameLimits {
                commands: 8,
                window_rows: 2,
                staging_bytes: 4096,
            },
        )),
        FrameRejectionReason::ResourcePolicy
    );

    // 3. Inline object labels count against staging_bytes in minga-model before window staging.
    let mut labeled = text_window(1, 2, StoreMode::Resident, &["hi"]);
    labeled.rows[0].inline_objects.push(InlineObject {
        start_col: 0,
        end_col: 1,
        kind: 1,
        object_id: 1,
        label: vec![b'L'; 40],
        accessibility_label: vec![b'A'; 40],
    });
    assert_eq!(
        rejected(apply_limited(
            &mut model,
            &keyframe(1, vec![full_window(&labeled)]),
            FrameLimits {
                commands: 8,
                window_rows: 16,
                staging_bytes: 64,
            },
        )),
        FrameRejectionReason::ResourcePolicy
    );

    // 4. Transcript messages exceed staging_bytes before cloning into HeldTranscript, and splice limits reject before resolve.
    let base_win = windowed(2);
    applied(apply_limited(
        &mut model,
        &keyframe(1, vec![full_window(&base_win)]),
        FrameLimits {
            commands: 8,
            window_rows: 4,
            staging_bytes: 4096,
        },
    ));
    let mut grown = base_win.clone();
    grown.rows.push(row(10, ROW_NORMAL, 1, "extra 1"));
    grown.rows.push(row(11, ROW_NORMAL, 1, "extra 2"));
    grown.rows.push(row(12, ROW_NORMAL, 1, "extra 3"));
    let over_splice = delta(
        2,
        vec![splice_delta(
            &base_win,
            &grown,
            vec![splice(2, 0, &grown.rows[2..])],
        )],
    );
    assert_eq!(
        rejected(apply_limited(
            &mut model,
            &over_splice,
            FrameLimits {
                commands: 8,
                window_rows: 4,
                staging_bytes: 4096,
            },
        )),
        FrameRejectionReason::ResourcePolicy
    );

    let big_transcript = Command::GuiAgentTranscript(Transcript {
        epoch: 1,
        truncated: false,
        update: TranscriptUpdate::FullReplace,
        messages: vec![TranscriptMessage {
            id: 1,
            body: MessageBody::User {
                text: vec![b'x'; 200],
            },
        }],
    });
    assert_eq!(
        rejected(apply_limited(
            &mut model,
            &delta(2, vec![big_transcript]),
            FrameLimits {
                commands: 8,
                window_rows: 4,
                staging_bytes: 100,
            },
        )),
        FrameRejectionReason::ResourcePolicy
    );

    // Mismatched transcript append fails cleanly without panicking or applying.
    let bad_append = Command::GuiAgentTranscript(Transcript {
        epoch: 9,
        truncated: false,
        update: TranscriptUpdate::Append {
            trim_front: 0,
            base_count: 5,
        },
        messages: vec![TranscriptMessage {
            id: 2,
            body: MessageBody::User {
                text: b"late".to_vec(),
            },
        }],
    });
    assert_eq!(
        rejected(apply_limited(
            &mut model,
            &delta(2, vec![bad_append]),
            FrameLimits {
                commands: 8,
                window_rows: 4,
                staging_bytes: 4096,
            },
        )),
        FrameRejectionReason::TranscriptDesync
    );
}
