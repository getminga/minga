//! What crosses the slot from the reader thread to the main loop.

use minga_wire::hand::begin_frame::BeginFrame;
use minga_wire::hand::commit_frame::CommitFrame;
use minga_wire::{Command, DecodeError};

/// One item the reader hands to the main loop, in wire order. Each is immutable once it is in the slot.
#[derive(Debug, PartialEq)]
pub enum Delivery {
    /// A whole frame transaction.
    Frame(Frame),
    /// Commands the BEAM sent outside any transaction, such as the window title after a frame. One packet's run of them is one item.
    Commands(Vec<Command>),
    /// A packet or transaction the reader could not assemble. Nothing from it is delivered.
    Failed(AssemblyFailure),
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

/// A transaction, or a run of commands outside one, that the reader could not assemble.
///
/// `minga_model::Model::handle` answers it. Whether it gets a `frame_rejected` depends on the committed model: a failure from an older generation than the model's is dropped unanswered (`Outcome` in `specs/frame-protocol/FrameProtocol.tla`), so the status cannot be built from the failure alone.
#[derive(Clone, Debug, PartialEq)]
pub struct AssemblyFailure {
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
    /// The open transaction exceeded the reader's retention budget and was abandoned.
    ResourcePolicy,
}
