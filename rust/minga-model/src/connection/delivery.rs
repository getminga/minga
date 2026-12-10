//! What crosses the slot from the reader thread to the main loop.

use minga_wire::generated::enums::{FrameRejectionDisposition, FrameRejectionReason};
use minga_wire::hand::begin_frame::BeginFrame;
use minga_wire::hand::commit_frame::CommitFrame;
use minga_wire::outbound::FrameRejected;
use minga_wire::{Command, DecodeError};

/// One item the reader hands to the main loop, in wire order. Each is immutable once it is in the slot.
#[derive(Debug, PartialEq)]
pub enum Delivery {
    /// A whole frame transaction.
    Frame(Frame),
    /// Commands the BEAM sent outside any transaction, such as the window title after a frame. One packet's run of them is one item.
    Commands(Vec<Command>),
    /// A packet or transaction that could not be decoded. Nothing from it is delivered.
    Failed(DecodeFailure),
}

/// One frame transaction: the commands from a `begin_frame` to the next `commit_frame`, decoded whole.
///
/// The reader checks only the framing. Whether the commit's `frame_seq` matches the begin's, and whether the frame applies to the committed model, are the main loop's checks.
#[derive(Debug, PartialEq)]
pub struct Frame {
    pub begin: BeginFrame,
    /// The commands between `begin_frame` and `commit_frame`, neither included.
    pub commands: Vec<Command>,
    pub commit: CommitFrame,
}

/// A transaction, or a run of commands outside one, that the reader could not decode.
#[derive(Clone, Debug, PartialEq)]
pub struct DecodeFailure {
    /// The `begin_frame` of the transaction that failed, or `None` when the failure was outside a transaction.
    pub begin: Option<BeginFrame>,
    pub cause: FailureCause,
}

/// Why the reader could not deliver a transaction or a run of commands.
#[derive(Clone, Debug, PartialEq)]
pub enum FailureCause {
    /// A command could not be sized or decoded. The rest of its packet is dropped, because its byte boundaries can no longer be trusted.
    Decode(DecodeError),
    /// A `begin_frame` arrived while a transaction was still open, so the open one never received its `commit_frame` (`docs/PROTOCOL.md`, "Invalidation rules").
    Truncated,
}

impl DecodeFailure {
    /// The `frame_rejected` this failure answers with, given the last frame the model has applied: reason 12 (decode failure) or 1 (truncation), with a retryable disposition, for the failed transaction's generation and frame.
    ///
    /// A failure outside a transaction names no frame, so it has no status and this returns `None`.
    pub fn rejection(&self, last_applied_frame_seq: u32) -> Option<FrameRejected> {
        let begin = self.begin.as_ref()?;
        let reason = match self.cause {
            FailureCause::Decode(_) => FrameRejectionReason::DecodeFailure,
            FailureCause::Truncated => FrameRejectionReason::Truncation,
        };
        Some(FrameRejected {
            generation: begin.generation,
            frame_seq: begin.frame_seq,
            last_applied_frame_seq,
            reason: reason.to_wire(),
            disposition: FrameRejectionDisposition::RetryableRecovery.to_wire(),
        })
    }
}
