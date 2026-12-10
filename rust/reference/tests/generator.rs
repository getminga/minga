//! Criterion 5: the generator produces valid frames and every kind of invalid frame the reference has a rule for.

use std::collections::BTreeMap;

use minga_reference::frame::Status;
use minga_reference::harness::{DEFAULT_FRAMES, DEFAULT_SEEDS, generated_frames};
use minga_reference::state::StoreMode;
use minga_reference::{Frame, Reference};
use minga_wire::Command;
use minga_wire::generated::enums::FrameRejectionReason as Reason;
use minga_wire::hand::gui_resident_semantics::ResidentMode;

/// What the generated sequences contained, counted by running them through the reference.
#[derive(Debug, Default)]
struct Coverage {
    frames: u64,
    applied_keyframes: u64,
    applied_deltas: u64,
    dropped_stale_generation: u64,
    ref_misses: u64,
    /// Rejections by wire reason code.
    rejected: BTreeMap<u8, u64>,
    repeated_frame_seq: u64,
    lower_frame_seq: u64,
    skipped_frame_seq: u64,
    delta_before_any_keyframe: u64,
    keyframe_applied_after_rejected_delta: u64,
    delta_applied_on_recovery_keyframe: u64,
    window_switched_store_mode: u64,
    keyframe_dropped_a_retained_window: u64,
    keyframe_missing_a_retained_window: u64,
    applied_with_windowed: u64,
    applied_with_resident: u64,
    applied_with_resident_wrapped: u64,
    applied_with_hidden_rows: u64,
    applied_newer_generation: u64,
    applied_keyframe_semantics: u64,
    applied_semantics_delta_with_splices: u64,
    applied_semantics_delta_without_splices: u64,
    applied_unwrapped_resident_with_semantics: u64,
    applied_unwrapped_resident_without_semantics: u64,
    rejected_wrapped_window_without_semantics: u64,
    rejected_frames_with_semantics: u64,
}

/// What a frame carries of the pairing between resident rows and `gui_resident_semantics`.
#[derive(Default)]
struct SemanticsInFrame {
    keyframes: u64,
    deltas_with_splices: u64,
    deltas_without_splices: u64,
    wrapped_windows: u64,
}

fn semantics_in(frame: &Frame) -> SemanticsInFrame {
    let mut found = SemanticsInFrame::default();
    for command in frame.commands() {
        match command {
            Command::GuiResidentSemantics(update) => match update.mode {
                ResidentMode::Keyframe => found.keyframes += 1,
                ResidentMode::Delta if update.row_splices.is_empty() => {
                    found.deltas_without_splices += 1;
                }
                ResidentMode::Delta => found.deltas_with_splices += 1,
            },
            Command::GuiWindowContent(content)
                if content
                    .header
                    .as_ref()
                    .is_some_and(|header| header.flags & 0x08 != 0) =>
            {
                found.wrapped_windows += 1;
            }
            _ => {}
        }
    }
    found
}

fn cover(coverage: &mut Coverage, frames: &[Frame]) {
    let mut reference = Reference::new();
    let mut last_was_rejected_delta = false;
    let mut recovered = false;
    for frame in frames {
        let before = reference.committed().clone();
        let status = reference.apply(frame);
        let after = reference.committed();
        let last_applied = before.last_applied_frame_seq();
        coverage.frames += 1;
        let semantics = semantics_in(frame);
        let any_semantics =
            semantics.keyframes + semantics.deltas_with_splices + semantics.deltas_without_splices;
        if status.as_ref().is_some_and(Status::is_applied) {
            coverage.applied_keyframe_semantics += semantics.keyframes;
            coverage.applied_semantics_delta_with_splices += semantics.deltas_with_splices;
            coverage.applied_semantics_delta_without_splices += semantics.deltas_without_splices;
        } else if status.as_ref().and_then(Status::reason) == Some(Reason::InvalidRetainedRows) {
            if semantics.wrapped_windows > 0 && any_semantics == 0 {
                coverage.rejected_wrapped_window_without_semantics += 1;
            }
            if any_semantics > 0 {
                coverage.rejected_frames_with_semantics += 1;
            }
        }

        if before.identity.is_some() && frame.frame_seq() == last_applied {
            coverage.repeated_frame_seq += 1;
        }
        if frame.frame_seq() < last_applied {
            coverage.lower_frame_seq += 1;
        }
        match &status {
            None => coverage.dropped_stale_generation += 1,
            Some(Status::RefMiss(_)) => coverage.ref_misses += 1,
            Some(Status::Rejected(rejected)) => {
                *coverage.rejected.entry(rejected.reason).or_default() += 1;
                if before.identity.is_none() && !frame.is_keyframe() {
                    coverage.delta_before_any_keyframe += 1;
                }
                if frame.is_keyframe() && rejected.reason == 7 && !before.windows.is_empty() {
                    coverage.keyframe_missing_a_retained_window += 1;
                }
            }
            Some(Status::Applied(_)) => {
                if frame.is_keyframe() {
                    coverage.applied_keyframes += 1;
                    if last_was_rejected_delta {
                        coverage.keyframe_applied_after_rejected_delta += 1;
                    }
                    if before
                        .windows
                        .iter()
                        .any(|w| after.window(w.window_id).is_none())
                    {
                        coverage.keyframe_dropped_a_retained_window += 1;
                    }
                } else {
                    coverage.applied_deltas += 1;
                    if recovered {
                        coverage.delta_applied_on_recovery_keyframe += 1;
                    }
                }
                if frame.frame_seq() > last_applied + 1 {
                    coverage.skipped_frame_seq += 1;
                }
                if before
                    .identity
                    .is_some_and(|identity| identity.generation < frame.generation())
                {
                    coverage.applied_newer_generation += 1;
                }
                for window in &after.windows {
                    if before
                        .window(window.window_id)
                        .is_some_and(|held| held.mode != window.mode)
                    {
                        coverage.window_switched_store_mode += 1;
                    }
                    match window.mode {
                        StoreMode::Windowed => coverage.applied_with_windowed += 1,
                        StoreMode::Resident if window.semantics.is_some() => {
                            coverage.applied_with_resident += 1;
                            coverage.applied_unwrapped_resident_with_semantics += 1;
                        }
                        StoreMode::Resident if frame.is_keyframe() => {
                            coverage.applied_with_resident += 1;
                            coverage.applied_unwrapped_resident_without_semantics += 1;
                        }
                        StoreMode::Resident => coverage.applied_with_resident += 1,
                        StoreMode::ResidentWrapped => coverage.applied_with_resident_wrapped += 1,
                    }
                    if !window.hidden_rows.is_empty() {
                        coverage.applied_with_hidden_rows += 1;
                    }
                }
            }
        }
        let applied = status.as_ref().is_some_and(Status::is_applied);
        recovered = applied && frame.is_keyframe() && last_was_rejected_delta;
        if !applied && !frame.is_keyframe() && status.is_some() {
            last_was_rejected_delta = true;
        } else if applied {
            last_was_rejected_delta = false;
        }
    }
}

#[test]
fn the_generator_covers_every_rule_the_reference_implements() {
    let mut coverage = Coverage::default();
    for seed in 0..DEFAULT_SEEDS {
        cover(&mut coverage, &generated_frames(seed, DEFAULT_FRAMES));
    }
    println!("{coverage:#?}");

    // Most frames are valid, so sequences get deep into retained state, and a real share are not.
    assert!(
        coverage.applied_keyframes * 20 > coverage.frames,
        "{coverage:#?}"
    );
    assert!(
        coverage.applied_deltas * 4 > coverage.frames,
        "{coverage:#?}"
    );
    let refused = coverage.frames - coverage.applied_keyframes - coverage.applied_deltas;
    assert!(refused * 6 > coverage.frames, "{coverage:#?}");

    // Every rejection reason the reference implements. The README lists the reasons it does not.
    for reason in [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 14] {
        let count = coverage.rejected.get(&reason).copied().unwrap_or(0);
        assert!(
            count >= 20,
            "reason {reason} was generated {count} times\n{coverage:#?}"
        );
    }
    for reason in coverage.rejected.keys() {
        assert!(
            ![11, 13, 15, 255].contains(reason),
            "reason {reason} is not modelled"
        );
    }

    let at_least_twenty = [
        ("a stale generation", coverage.dropped_stale_generation),
        (
            "a missing retained window or row on a delta",
            coverage.ref_misses,
        ),
        ("a repeated frame_seq", coverage.repeated_frame_seq),
        ("a lower frame_seq", coverage.lower_frame_seq),
        ("a skipped frame_seq", coverage.skipped_frame_seq),
        (
            "a delta before any keyframe",
            coverage.delta_before_any_keyframe,
        ),
        (
            "a keyframe after a rejected delta",
            coverage.keyframe_applied_after_rejected_delta,
        ),
        (
            "a delta on a recovery keyframe",
            coverage.delta_applied_on_recovery_keyframe,
        ),
        (
            "a window that switches kind",
            coverage.window_switched_store_mode,
        ),
        (
            "a keyframe that drops a retained window",
            coverage.keyframe_dropped_a_retained_window,
        ),
        (
            "a keyframe that names a window only the old state holds",
            coverage.keyframe_missing_a_retained_window,
        ),
        ("a windowed store", coverage.applied_with_windowed),
        ("a resident store", coverage.applied_with_resident),
        (
            "a wrapped resident store",
            coverage.applied_with_resident_wrapped,
        ),
        ("hidden rows", coverage.applied_with_hidden_rows),
        ("a newer generation", coverage.applied_newer_generation),
        ("keyframe semantics", coverage.applied_keyframe_semantics),
        (
            "a semantics delta with splices",
            coverage.applied_semantics_delta_with_splices,
        ),
        (
            "a semantics delta with no splices",
            coverage.applied_semantics_delta_without_splices,
        ),
        (
            "an unwrapped resident store with semantics",
            coverage.applied_unwrapped_resident_with_semantics,
        ),
        (
            "an unwrapped resident store without semantics",
            coverage.applied_unwrapped_resident_without_semantics,
        ),
        (
            "a wrapped window with no semantics in its frame",
            coverage.rejected_wrapped_window_without_semantics,
        ),
        (
            "a frame refused with semantics in it",
            coverage.rejected_frames_with_semantics,
        ),
    ];
    for (what, count) in at_least_twenty {
        assert!(
            count >= 20,
            "{what} was generated {count} times\n{coverage:#?}"
        );
    }
}

#[test]
fn a_seed_always_generates_the_same_frames() {
    assert_eq!(generated_frames(7, 40), generated_frames(7, 40));
    assert_ne!(generated_frames(7, 40), generated_frames(8, 40));
}
