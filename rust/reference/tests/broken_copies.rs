//! Tests of the harness itself (criterion 6, second half): eleven copies of the reference, each with one deliberate mistake, and the proof that the harness and the named bug test catch each of them.
//!
//! Every copy applies frames with the reference's own `decide` and then gets one thing wrong, so a copy differs from the reference in that one mistake and nothing else. Seven of the mistakes are the seven bug configurations in `specs/frame-protocol/bugs/` that are about state; the others are a rejection that moves `frame_seq`, a generation that never moves, a missing pairing of resident rows with their semantics, and a mistake in window content that only the comparison with the reference can see.

use std::cell::RefCell;

use minga_reference::bugs;
use minga_reference::frame::{Frame, Status};
use minga_reference::harness::{
    DEFAULT_FRAMES, DEFAULT_SEEDS, Divergence, FrameModel, check_generated,
};
use minga_reference::reference::{Decision, Pairing, decide, decide_with, theme_colors};
use minga_reference::state::{Committed, Conversation, Identity};
use minga_wire::Command;
use minga_wire::generated::enums::FrameRejectionReason;

/// What the reference does with a frame, written out so that each copy below can change one line of it.
///
/// These copies hold no agent conversation and are judged against an empty one, which changes nothing here: the frames `check_generated` and the bug tests make carry no conversation command. The copies that get the conversation wrong are in `tests/conversation_broken_copies.rs`.
fn apply_correctly(committed: &mut Committed, frame: &Frame) -> Option<Status> {
    let last_applied = committed.last_applied_frame_seq();
    match decide(committed, &Conversation::default(), frame) {
        Decision::Drop => None,
        Decision::Reject(reason) => Some(Status::rejected(frame, last_applied, reason)),
        Decision::RefMiss { window_id } => Some(Status::ref_miss(frame, last_applied, window_id)),
        Decision::Publish(state, _) => {
            *committed = state;
            Some(Status::applied(frame))
        }
    }
}

/// The harness must fail for `M`, with a report a person can act on.
fn harness_catches<M: FrameModel>() -> Divergence {
    let divergence = check_generated::<M>(DEFAULT_SEEDS, DEFAULT_FRAMES)
        .expect_err("the harness passed a broken copy");
    let report = divergence.to_string();
    assert!(divergence.seed.is_some(), "{report}");
    assert!(!divergence.frames.is_empty(), "{report}");
    assert!(
        divergence.frames.len() <= 12,
        "the failing sequence was not shrunk:\n{report}"
    );
    assert!(report.contains("frame_seq"), "{report}");
    divergence
}

/// The names of the bug tests the copy fails.
fn bug_tests_that_fail<M: FrameModel>() -> Vec<&'static str> {
    bugs::all::<M>()
        .into_iter()
        .filter(|(_, result)| result.is_err())
        .map(|(name, _)| name)
        .collect()
}

/// Mistake 1: `frame_applied` is sent when the frame is received, before it is known whether it can be published.
struct AcksBeforePublish(Committed);

impl FrameModel for AcksBeforePublish {
    fn new() -> Self {
        AcksBeforePublish(Committed::default())
    }

    fn apply(&mut self, frame: &Frame) -> Option<Status> {
        match apply_correctly(&mut self.0, frame) {
            Some(Status::Rejected(rejected))
                if rejected.reason == FrameRejectionReason::MissingWindowReference.to_wire() =>
            {
                Some(Status::applied(frame))
            }
            Some(Status::RefMiss(_)) => Some(Status::applied(frame)),
            other => other,
        }
    }

    fn committed(&self) -> Committed {
        self.0.clone()
    }
}

#[test]
fn a_copy_that_acknowledges_before_it_publishes_is_caught() {
    harness_catches::<AcksBeforePublish>();
    assert!(bug_tests_that_fail::<AcksBeforePublish>().contains(&"rust-ack-before-publish"));
}

/// Mistake 2: a frame that fails has already installed its theme and fonts.
struct RejectedFramePublishesPart(Committed);

impl FrameModel for RejectedFramePublishesPart {
    fn new() -> Self {
        RejectedFramePublishesPart(Committed::default())
    }

    fn apply(&mut self, frame: &Frame) -> Option<Status> {
        let status = apply_correctly(&mut self.0, frame);
        let failed_on_content = matches!(status, Some(Status::RefMiss(_)))
            || status
                .as_ref()
                .and_then(Status::reason)
                .is_some_and(|reason| {
                    matches!(
                        reason,
                        FrameRejectionReason::MissingWindowReference
                            | FrameRejectionReason::WindowEpochMismatch
                            | FrameRejectionReason::InvalidRetainedRows
                            | FrameRejectionReason::InvalidRowSplice
                    )
                });
        if failed_on_content {
            for command in frame.commands() {
                if let Command::GuiTheme(theme) = command {
                    self.0.theme = theme_colors(theme);
                }
            }
        }
        status
    }

    fn committed(&self) -> Committed {
        self.0.clone()
    }
}

#[test]
fn a_copy_that_publishes_part_of_a_rejected_frame_is_caught() {
    harness_catches::<RejectedFramePublishesPart>();
    assert!(
        bug_tests_that_fail::<RejectedFramePublishesPart>()
            .contains(&"rust-rejected-frame-publishes-part")
    );
}

/// Mistake 3: a rejected frame still moves the committed `frame_seq`, so the frontend reports a frame it never applied as its last applied one.
struct RejectedFrameAdvancesFrameSeq(Committed);

impl FrameModel for RejectedFrameAdvancesFrameSeq {
    fn new() -> Self {
        RejectedFrameAdvancesFrameSeq(Committed::default())
    }

    fn apply(&mut self, frame: &Frame) -> Option<Status> {
        let status = apply_correctly(&mut self.0, frame);
        if matches!(status, Some(Status::Rejected(_)))
            && let Some(identity) = &mut self.0.identity
            && frame.frame_seq() > identity.frame_seq
        {
            identity.frame_seq = frame.frame_seq();
        }
        status
    }

    fn committed(&self) -> Committed {
        self.0.clone()
    }
}

#[test]
fn a_copy_whose_rejected_frames_advance_frame_seq_is_caught() {
    harness_catches::<RejectedFrameAdvancesFrameSeq>();
    let failing = bug_tests_that_fail::<RejectedFrameAdvancesFrameSeq>();
    assert!(failing.contains(&"rust-rejected-frame-publishes-part"));
    assert!(failing.contains(&"3886-keyframes-rejected-forever"));
}

/// Mistake 4: a keyframe is applied on top of the retained windows instead of from empty state, so a window the keyframe did not send lives on.
struct KeyframeSeededFromRetainedState(Committed);

impl FrameModel for KeyframeSeededFromRetainedState {
    fn new() -> Self {
        KeyframeSeededFromRetainedState(Committed::default())
    }

    fn apply(&mut self, frame: &Frame) -> Option<Status> {
        let retained = self.0.windows.clone();
        let status = apply_correctly(&mut self.0, frame);
        if frame.is_keyframe() && status.as_ref().is_some_and(Status::is_applied) {
            for window in retained {
                if self.0.window(window.window_id).is_none() {
                    self.0.windows.push(window);
                }
            }
            self.0.windows.sort_by_key(|window| window.window_id);
        }
        status
    }

    fn committed(&self) -> Committed {
        self.0.clone()
    }
}

#[test]
fn a_copy_that_seeds_a_keyframe_from_retained_state_is_caught() {
    harness_catches::<KeyframeSeededFromRetainedState>();
    assert!(
        bug_tests_that_fail::<KeyframeSeededFromRetainedState>()
            .contains(&"rust-keyframe-seeded-from-retained-state")
    );
}

thread_local! {
    /// What the last `KeepsStateAcrossRestart` on this thread held: the state a restarted frontend must not inherit.
    static LEFT_BEHIND: RefCell<Committed> = RefCell::new(Committed::default());
}

/// Mistake 5: a new state is seeded from what the one before it retained.
struct KeepsStateAcrossRestart(Committed);

impl FrameModel for KeepsStateAcrossRestart {
    fn new() -> Self {
        KeepsStateAcrossRestart(LEFT_BEHIND.with(|left| left.borrow().clone()))
    }

    fn apply(&mut self, frame: &Frame) -> Option<Status> {
        let status = apply_correctly(&mut self.0, frame);
        LEFT_BEHIND.with(|left| *left.borrow_mut() = self.0.clone());
        status
    }

    fn committed(&self) -> Committed {
        self.0.clone()
    }
}

#[test]
fn a_copy_that_keeps_state_across_a_restart_is_caught() {
    let divergence = check_generated::<KeepsStateAcrossRestart>(DEFAULT_SEEDS, DEFAULT_FRAMES)
        .expect_err("the harness passed a broken copy");
    assert!(divergence.to_string().contains("a new model is not empty"));
    LEFT_BEHIND.with(|left| *left.borrow_mut() = Committed::default());
    assert!(
        bug_tests_that_fail::<KeepsStateAcrossRestart>()
            .contains(&"rust-keeps-pipes-across-manager-restart")
    );
}

/// Mistake 6: the generation is not compared, so a frame from before a restart is applied over the newer generation's state.
struct AppliesAnOlderGeneration(Committed);

impl FrameModel for AppliesAnOlderGeneration {
    fn new() -> Self {
        AppliesAnOlderGeneration(Committed::default())
    }

    fn apply(&mut self, frame: &Frame) -> Option<Status> {
        if let Some(identity) = &mut self.0.identity
            && frame.generation() < identity.generation
        {
            let committed_generation = identity.generation;
            identity.generation = frame.generation();
            let status = apply_correctly(&mut self.0, frame);
            if !status.as_ref().is_some_and(Status::is_applied)
                && let Some(identity) = &mut self.0.identity
            {
                identity.generation = committed_generation;
            }
            return status;
        }
        apply_correctly(&mut self.0, frame)
    }

    fn committed(&self) -> Committed {
        self.0.clone()
    }
}

#[test]
fn a_copy_that_applies_an_older_generation_is_caught() {
    harness_catches::<AppliesAnOlderGeneration>();
    assert_eq!(
        bug_tests_that_fail::<AppliesAnOlderGeneration>(),
        ["3274-renderer-restart-reuses-generation"]
    );
}

/// Mistake 7: a rejection reports the last frame received as the last frame applied.
struct StatusNamesTheWrongFrame {
    committed: Committed,
    last_received: u32,
}

impl FrameModel for StatusNamesTheWrongFrame {
    fn new() -> Self {
        StatusNamesTheWrongFrame {
            committed: Committed::default(),
            last_received: 0,
        }
    }

    fn apply(&mut self, frame: &Frame) -> Option<Status> {
        let mut status = apply_correctly(&mut self.committed, frame);
        if let Some(Status::Rejected(rejected)) = &mut status {
            rejected.last_applied_frame_seq = self.last_received;
        }
        self.last_received = frame.frame_seq();
        status
    }

    fn committed(&self) -> Committed {
        self.committed.clone()
    }
}

#[test]
fn a_copy_whose_status_names_the_wrong_frame_is_caught() {
    harness_catches::<StatusNamesTheWrongFrame>();
    assert!(
        bug_tests_that_fail::<StatusNamesTheWrongFrame>()
            .contains(&"3278-delayed-request-cancels-newer-work")
    );
}

/// Mistake 8: once a delta has been rejected for its base, the frontend waits for that base and rejects every keyframe that follows.
struct RejectsKeyframesForever {
    committed: Committed,
    waiting_for_base: bool,
}

impl FrameModel for RejectsKeyframesForever {
    fn new() -> Self {
        RejectsKeyframesForever {
            committed: Committed::default(),
            waiting_for_base: false,
        }
    }

    fn apply(&mut self, frame: &Frame) -> Option<Status> {
        let last_applied = self.committed.last_applied_frame_seq();
        let correct = decide(&self.committed, &Conversation::default(), frame);
        if self.waiting_for_base
            && frame.is_keyframe()
            && matches!(correct, Decision::Publish(_, _))
        {
            return Some(Status::rejected(
                frame,
                last_applied,
                FrameRejectionReason::BaseSequenceMismatch,
            ));
        }
        if correct == Decision::Reject(FrameRejectionReason::BaseSequenceMismatch)
            && self.committed.identity.is_some()
        {
            self.waiting_for_base = true;
        }
        apply_correctly(&mut self.committed, frame)
    }

    fn committed(&self) -> Committed {
        self.committed.clone()
    }
}

#[test]
fn a_copy_that_rejects_keyframes_forever_is_caught() {
    harness_catches::<RejectsKeyframesForever>();
    assert!(
        bug_tests_that_fail::<RejectsKeyframesForever>()
            .contains(&"3886-keyframes-rejected-forever")
    );
}

/// Mistake 9: a row delta that leaves out the hidden-row section keeps the hidden rows the window had, instead of showing every row.
struct DeltaKeepsHiddenRows(Committed);

impl FrameModel for DeltaKeepsHiddenRows {
    fn new() -> Self {
        DeltaKeepsHiddenRows(Committed::default())
    }

    fn apply(&mut self, frame: &Frame) -> Option<Status> {
        let before = self.0.clone();
        let status = apply_correctly(&mut self.0, frame);
        if !frame.is_keyframe() && status.as_ref().is_some_and(Status::is_applied) {
            for window in &mut self.0.windows {
                if let Some(held) = before.window(window.window_id)
                    && held.content_epoch == window.content_epoch
                    && window.hidden_rows.is_empty()
                {
                    window.hidden_rows = held.hidden_rows.clone();
                }
            }
        }
        status
    }

    fn committed(&self) -> Committed {
        self.0.clone()
    }
}

#[test]
fn a_copy_whose_deltas_keep_hidden_rows_is_caught() {
    harness_catches::<DeltaKeepsHiddenRows>();
    // No bug configuration is about hidden rows: only the comparison with the reference sees this one.
    assert!(bug_tests_that_fail::<DeltaKeepsHiddenRows>().is_empty());
}

/// Mistake 10: the committed frame keeps the generation of the first frame, so a keyframe from a newer generation is applied without the state moving to that generation.
struct IdentityWithoutGeneration(Committed);

impl FrameModel for IdentityWithoutGeneration {
    fn new() -> Self {
        IdentityWithoutGeneration(Committed::default())
    }

    fn apply(&mut self, frame: &Frame) -> Option<Status> {
        let committed_generation = self.0.identity.map(|identity| identity.generation);
        let status = apply_correctly(&mut self.0, frame);
        // The generation of the first frame is kept for ever: the identity a later status is matched against is then wrong.
        if let (Some(generation), Some(identity)) = (committed_generation, &mut self.0.identity) {
            *identity = Identity {
                generation,
                frame_seq: identity.frame_seq,
            };
        }
        status
    }

    fn committed(&self) -> Committed {
        self.0.clone()
    }
}

#[test]
fn a_copy_that_never_moves_to_a_newer_generation_is_caught() {
    harness_catches::<IdentityWithoutGeneration>();
    assert!(!bug_tests_that_fail::<IdentityWithoutGeneration>().is_empty());
}

/// Mistake 11: resident rows are not paired with `gui_resident_semantics`, so a wrapped window is committed with no semantics, or with rows its semantics were never told about, and a delta may turn a window that holds semantics into one that does not.
struct SkipsSemanticsPairing(Committed);

impl FrameModel for SkipsSemanticsPairing {
    fn new() -> Self {
        SkipsSemanticsPairing(Committed::default())
    }

    fn apply(&mut self, frame: &Frame) -> Option<Status> {
        let last_applied = self.0.last_applied_frame_seq();
        match decide_with(&self.0, &Conversation::default(), frame, Pairing::Skipped) {
            Decision::Drop => None,
            Decision::Reject(reason) => Some(Status::rejected(frame, last_applied, reason)),
            Decision::RefMiss { window_id } => {
                Some(Status::ref_miss(frame, last_applied, window_id))
            }
            Decision::Publish(state, _) => {
                self.0 = state;
                Some(Status::applied(frame))
            }
        }
    }

    fn committed(&self) -> Committed {
        self.0.clone()
    }
}

#[test]
fn a_copy_that_skips_the_semantics_pairing_is_caught() {
    harness_catches::<SkipsSemanticsPairing>();
    let failing = bug_tests_that_fail::<SkipsSemanticsPairing>();
    assert!(failing.contains(&"3886-keyframes-rejected-forever"));
    assert!(failing.contains(&"rust-keyframe-seeded-from-retained-state"));
}

#[test]
fn the_reference_fails_none_of_the_bug_tests() {
    assert!(bug_tests_that_fail::<minga_reference::Reference>().is_empty());
}
