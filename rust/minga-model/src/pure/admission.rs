//! The admission rule: whether a frame may be staged on the committed model at all, from its identity and how its transaction ended. `crate::frame::validate` asks this one function and nothing else decides it. The checks and their order are the reference model's (`rust/reference/src/reference.rs`, `decide`), steps 1 to 4 of the list on `crate::frame::validate`.

use minga_wire::generated::enums::FrameRejectionReason;

/// The identity of the committed frame.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Identity {
    pub generation: u32,
    pub frame_seq: u32,
}

/// How a transaction ended, as plain values: `crate::frame::FrameEnd` without the borrowed `commit_frame`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Ending {
    /// Its `commit_frame` arrived, naming `frame_seq`.
    Commit { frame_seq: u32 },
    /// The packet ended, or another `begin_frame` arrived, before its `commit_frame`.
    Truncated,
    /// A command after its `begin_frame` did not decode.
    DecodeFailure,
}

/// What the admission rule decides for a frame.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Admission {
    /// The frame is from an older generation. Nothing changes and no status is sent.
    Drop,
    /// The frame is rejected before any command stages.
    Reject(FrameRejectionReason),
    /// The frame stages from no windows (`base_frame_seq` 0).
    Keyframe,
    /// The frame stages on the committed model.
    Delta,
}

/// Admits a frame whose `begin_frame` carries `generation`, `frame_seq` and `base_frame_seq` and whose transaction ended as `end`, against the committed frame `committed` (`None` before the first). The first check that fails decides:
///
/// 1. a generation lower than the committed one is dropped;
/// 2. a truncated transaction is `truncation`, one that did not decode is `decode_failure`, and a `commit_frame` for another `frame_seq` is `commit_sequence_mismatch`;
/// 3. a `frame_seq` not greater than the committed one is `frame_sequence_not_increasing`;
/// 4. a delta (`base_frame_seq` above 0) on another base, or before any frame is committed, is `base_sequence_mismatch`.
///
/// A frame that passes is a keyframe when `base_frame_seq` is 0 and a delta otherwise.
pub fn admit(
    committed: Option<Identity>,
    generation: u32,
    frame_seq: u32,
    base_frame_seq: u32,
    end: Ending,
) -> Admission {
    if is_older(committed, generation) {
        return Admission::Drop;
    }
    match rejection(committed, frame_seq, base_frame_seq, end) {
        Some(reason) => Admission::Reject(reason),
        None => {
            if base_frame_seq == 0 {
                Admission::Keyframe
            } else {
                Admission::Delta
            }
        }
    }
}

/// Whether `generation` is lower than the committed frame's.
fn is_older(committed: Option<Identity>, generation: u32) -> bool {
    match committed {
        Some(identity) => generation < identity.generation,
        None => false,
    }
}

/// Checks 2 to 4 of `admit`, for a frame that is not dropped.
fn rejection(
    committed: Option<Identity>,
    frame_seq: u32,
    base_frame_seq: u32,
    end: Ending,
) -> Option<FrameRejectionReason> {
    match end {
        Ending::Truncated => Some(FrameRejectionReason::Truncation),
        Ending::DecodeFailure => Some(FrameRejectionReason::DecodeFailure),
        Ending::Commit {
            frame_seq: commit_frame_seq,
        } => {
            if commit_frame_seq != frame_seq {
                Some(FrameRejectionReason::CommitSequenceMismatch)
            } else {
                sequence_rejection(committed, frame_seq, base_frame_seq)
            }
        }
    }
}

/// Checks 3 and 4 of `admit`, for a whole transaction.
fn sequence_rejection(
    committed: Option<Identity>,
    frame_seq: u32,
    base_frame_seq: u32,
) -> Option<FrameRejectionReason> {
    match committed {
        None => {
            if base_frame_seq == 0 {
                None
            } else {
                Some(FrameRejectionReason::BaseSequenceMismatch)
            }
        }
        Some(identity) => {
            if frame_seq <= identity.frame_seq {
                Some(FrameRejectionReason::FrameSequenceNotIncreasing)
            } else if base_frame_seq != 0 && base_frame_seq != identity.frame_seq {
                Some(FrameRejectionReason::BaseSequenceMismatch)
            } else {
                None
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const COMMITTED: Option<Identity> = Some(Identity {
        generation: 2,
        frame_seq: 10,
    });

    fn commit(frame_seq: u32) -> Ending {
        Ending::Commit { frame_seq }
    }

    fn rejected(reason: FrameRejectionReason) -> Admission {
        Admission::Reject(reason)
    }

    #[test]
    fn an_older_generation_is_dropped_before_anything_else() {
        assert_eq!(admit(COMMITTED, 1, 11, 10, commit(11)), Admission::Drop);
        assert_eq!(
            admit(COMMITTED, 1, 5, 3, Ending::Truncated),
            Admission::Drop
        );
        assert_eq!(admit(None, 0, 1, 0, commit(1)), Admission::Keyframe);
    }

    #[test]
    fn the_transaction_must_be_whole_before_its_sequence_is_checked() {
        use FrameRejectionReason::*;
        assert_eq!(
            admit(COMMITTED, 2, 9, 3, Ending::Truncated),
            rejected(Truncation)
        );
        assert_eq!(
            admit(COMMITTED, 2, 9, 3, Ending::DecodeFailure),
            rejected(DecodeFailure)
        );
        assert_eq!(
            admit(COMMITTED, 2, 9, 3, commit(8)),
            rejected(CommitSequenceMismatch)
        );
    }

    #[test]
    fn the_frame_must_be_new_and_a_delta_must_be_on_the_committed_frame() {
        use FrameRejectionReason::*;
        assert_eq!(
            admit(COMMITTED, 2, 10, 10, commit(10)),
            rejected(FrameSequenceNotIncreasing)
        );
        assert_eq!(
            admit(COMMITTED, 3, 9, 0, commit(9)),
            rejected(FrameSequenceNotIncreasing)
        );
        assert_eq!(
            admit(COMMITTED, 2, 11, 9, commit(11)),
            rejected(BaseSequenceMismatch)
        );
        assert_eq!(
            admit(None, 0, 1, 1, commit(1)),
            rejected(BaseSequenceMismatch)
        );
        assert_eq!(admit(COMMITTED, 2, 11, 10, commit(11)), Admission::Delta);
        assert_eq!(admit(COMMITTED, 3, 11, 0, commit(11)), Admission::Keyframe);
    }
}
