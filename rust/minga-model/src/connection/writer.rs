//! The writer queue and the writer thread.
//!
//! `Outbox::push` encodes a message, with its 4-byte length prefix, straight onto the end of the queue's byte buffer, so a message the wire cannot hold is refused to the caller at once and a message that is accepted is never dropped later. The writer thread swaps that buffer for its own empty one, writes it whole, clears it and keeps it for the next swap, so the main loop never waits on the pipe and, once the buffers have grown, sending a message allocates nothing. The queue has no bound, on purpose: accepted input is never dropped (#3340).

use std::fmt;
use std::io::Write;

use minga_wire::outbound::{Outbound, encode_outbound};
use minga_wire::{EncodeError, EncodeErrorKind};

use super::handoff::Slot;
use super::sync::{Arc, Condvar, Mutex, lock, wait};
use super::{TransportEnd, Wake};

/// Why a message was not queued.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SendError {
    /// The message does not fit its wire format, such as a paste over 65,535 bytes. Nothing was queued.
    TooLarge(EncodeError),
    /// The connection has ended or been dropped.
    Closed,
}

impl fmt::Display for SendError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            SendError::TooLarge(error) => write!(f, "message too large to send: {error}"),
            SendError::Closed => f.write_str("the connection is closed"),
        }
    }
}

impl std::error::Error for SendError {}

/// The writer queue. Clones share one queue; the `Connection`, the reader thread and the writer thread each hold one.
#[derive(Clone)]
pub(crate) struct Outbox {
    shared: Arc<Shared>,
}

struct Shared {
    queue: Mutex<Queue>,
    /// Wakes the writer when a message is queued or the queue closes. Only the writer waits on it.
    filled: Condvar,
}

struct Queue {
    /// Whole messages, each behind its length prefix, in the order they were queued.
    pending: Vec<u8>,
    closing: Option<Closing>,
}

/// How the queue closes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Closing {
    /// Refuse new messages, write the ones already queued, then stop.
    Drain,
    /// Refuse new messages and stop at once, dropping what is queued.
    Discard,
}

impl Outbox {
    pub(crate) fn new() -> Outbox {
        Outbox {
            shared: Arc::new(Shared {
                queue: Mutex::new(Queue {
                    pending: Vec::new(),
                    closing: None,
                }),
                filled: Condvar::new(),
            }),
        }
    }

    /// Queues one message behind the ones already queued, without waiting for the pipe.
    pub(crate) fn push(&self, message: &Outbound) -> Result<(), SendError> {
        let mut queue = lock(&self.shared.queue);
        if queue.closing.is_some() {
            return Err(SendError::Closed);
        }
        let start = queue.pending.len();
        queue.pending.extend_from_slice(&[0; 4]);
        if let Err(error) = encode_outbound(message, &mut queue.pending) {
            queue.pending.truncate(start);
            return Err(SendError::TooLarge(error));
        }
        let Ok(len) = u32::try_from(queue.pending.len() - start - 4) else {
            queue.pending.truncate(start);
            return Err(SendError::TooLarge(EncodeError {
                opcode: message.opcode(),
                offset: 0,
                kind: EncodeErrorKind::TooLarge,
            }));
        };
        queue.pending[start..start + 4].copy_from_slice(&len.to_be_bytes());
        drop(queue);
        self.shared.filled.notify_one();
        Ok(())
    }

    /// Closes the queue. `Discard` overrides an earlier `Drain`.
    pub(crate) fn close(&self, closing: Closing) {
        let mut queue = lock(&self.shared.queue);
        if queue.closing != Some(Closing::Discard) {
            queue.closing = Some(closing);
        }
        if closing == Closing::Discard {
            queue.pending.clear();
        }
        drop(queue);
        self.shared.filled.notify_one();
    }

    /// Waits for queued messages and swaps them into `buf`, which the writer has emptied. Returns false when the writer should stop.
    fn next_batch(&self, buf: &mut Vec<u8>) -> bool {
        let mut queue = lock(&self.shared.queue);
        loop {
            if queue.closing == Some(Closing::Discard) {
                return false;
            }
            if !queue.pending.is_empty() {
                std::mem::swap(buf, &mut queue.pending);
                return true;
            }
            if queue.closing == Some(Closing::Drain) {
                return false;
            }
            queue = wait(&self.shared.filled, queue);
        }
    }
}

/// The writer thread's loop: writes queued messages to `output` in order until the queue closes or a write fails.
///
/// A failed write, including one to a stdout the BEAM has closed, ends the connection: the slot records it for `Connection::deliver` to report once, and the queue drops what it still holds.
pub(crate) fn run<W: Write>(outbox: Outbox, mut output: W, slot: Slot, wake: Wake) {
    let mut buf = Vec::new();
    while outbox.next_batch(&mut buf) {
        let written = output.write_all(&buf).and_then(|()| output.flush());
        buf.clear();
        if let Err(error) = written {
            outbox.close(Closing::Discard);
            if slot.end(TransportEnd::WriteFailed(error.kind())) {
                wake.wake();
            }
            return;
        }
    }
}
