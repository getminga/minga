//! The connection to the BEAM: a reader thread that turns the BEAM's output into whole frames, a one-slot handoff to the main loop, and a writer thread that sends queued messages in order.
//!
//! One `Connection` value owns all three. Its reader thread splits and decodes packets on any `Read` (stdin in the app) and hands each result to the main loop through a slot that holds one item. The reader owns the slot before it reads, and it gets the slot back only when the main loop's handler for the previous item has returned, so at most one decoded frame exists at a time and nothing in the slot is ever replaced or dropped (`specs/frame-protocol/findings/rust-slot-replace-or-wait.md`). A main loop that is behind therefore shows up to the BEAM as a pipe that is not being read, which the frontend manager treats as back-pressure, not as a frontend that is gone (#4695). Nothing here has a timeout.
//!
//! The main loop is a wake callback and a handler. The reader calls the wake callback after it puts an item in the slot, and the app answers by calling `Connection::deliver` on its main loop with a handler that applies the item and returns the status to send. In the GTK app the wake callback schedules a GLib source on the default main context; here it is a plain `Fn() + Send`.
//!
//! The connection ends when stdin reaches end of file, a read fails, a packet's length prefix is over `MAX_PACKET_BYTES`, or a write to stdout fails. `deliver` reports the end once, and the app exits. The process never keeps its pipes across a BEAM-side restart: the frontend manager starts a new process, which opens a new `Connection` with an empty slot and a new writer queue whose first message is `ready` (`specs/frame-protocol/findings/rust-connection-lifetime.md`). Nothing in this module is a `static`, so dropping a `Connection` drops everything it held.
//!
//! This is the one part of the crate that uses threads, locks and shared pointers, so it sits outside the provable subset the rest of the crate keeps. `loom` checks it instead: `RUSTFLAGS="--cfg loom" cargo test --locked -p minga-model connection` runs the tests in `loom_tests.rs` under every interleaving of the reader, the writer and the main loop.

// `cfg(loom)` is set only by the loom run, and the workspace does not declare it to `check-cfg`.
#![allow(unexpected_cfgs)]

mod assembler;
mod delivery;
mod handoff;
mod reader;
mod weight;
mod writer;

#[cfg(all(test, loom))]
mod loom_tests;
#[cfg(test)]
mod test_support;
#[cfg(all(test, not(loom)))]
mod tests;

use std::io::{self, Read, Write};

use minga_wire::outbound::{Outbound, Ready};

pub use assembler::Assembler;
pub use delivery::{AssemblyFailure, Delivery, FailureCause, Frame};
pub use weight::{StructuralWeight, TransactionLimits};
pub use writer::SendError;

use handoff::{Slot, Taken};
use sync::{JoinHandle, Mutex, lock};
use writer::{Closing, Outbox};

/// The threads, locks and shared pointers the connection uses: `std`'s normally and `loom`'s in the tests under `--cfg loom`, so the loom tests see every interleaving of the real code. Loom is a dev-dependency, so a build that is not a test uses `std` even under `--cfg loom`.
mod sync {
    #[cfg(all(test, loom))]
    pub(crate) use loom::sync::{Arc, Condvar, Mutex, MutexGuard};
    #[cfg(all(test, loom))]
    pub(crate) use loom::thread::{Builder, JoinHandle};
    #[cfg(not(all(test, loom)))]
    pub(crate) use std::sync::{Arc, Condvar, Mutex, MutexGuard};
    #[cfg(not(all(test, loom)))]
    pub(crate) use std::thread::{Builder, JoinHandle};

    use std::sync::PoisonError;

    /// Locks `mutex`. Every state behind a connection lock is whole between two statements, so a panic elsewhere cannot leave it half written and the poison flag is ignored.
    pub(crate) fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
        mutex.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Waits on `condvar`, ignoring the poison flag for the reason `lock` gives.
    pub(crate) fn wait<'a, T>(condvar: &Condvar, guard: MutexGuard<'a, T>) -> MutexGuard<'a, T> {
        condvar.wait(guard).unwrap_or_else(PoisonError::into_inner)
    }
}

/// The main loop's wake callback, shared by the reader and the writer. The lock lets the app pass a callback that is `Send` but not `Sync`.
#[derive(Clone)]
pub(crate) struct Wake(sync::Arc<Mutex<Box<dyn Fn() + Send>>>);

impl Wake {
    fn new(wake: impl Fn() + Send + 'static) -> Wake {
        Wake(sync::Arc::new(Mutex::new(Box::new(wake))))
    }

    /// Asks the main loop to call `Connection::deliver`. Callers hold no connection lock while they call it.
    pub(crate) fn wake(&self) {
        (lock(&self.0))();
    }
}

/// Why a connection ended.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TransportEnd {
    /// Stdin reached end of file, between packets or inside one.
    InputEnded,
    /// A read from stdin failed.
    ReadFailed(io::ErrorKind),
    /// A packet's length prefix was over `MAX_PACKET_BYTES`. The stream cannot be followed past it.
    PacketTooLarge(u32),
    /// A write to stdout failed, for example because the BEAM closed it (`BrokenPipe`).
    WriteFailed(io::ErrorKind),
}

/// What one call to `Connection::deliver` did.
#[derive(Debug, PartialEq, Eq)]
pub enum Step {
    /// The handler ran for one item and the slot went back to the reader.
    Handled,
    /// The slot held nothing to deliver: the reader has not finished its next item, or the handler for the previous item is still running further up the stack (a nested main loop).
    Idle,
    /// The connection has ended. This is returned once; the app should exit.
    Ended(TransportEnd),
}

/// What a handler returns: the status to queue for the item, and the item's effects, which run after the status is queued.
pub struct Handled<E = fn()> {
    status: Option<Outbound>,
    effects: E,
}

impl Handled {
    /// A result with no effects to run after the status.
    pub fn new(status: Option<Outbound>) -> Handled {
        Handled {
            status,
            effects: no_effects,
        }
    }
}

impl<E: FnOnce()> Handled<E> {
    /// A result whose effects run after `status` is queued and before the slot goes back to the reader.
    pub fn with_effects(status: Option<Outbound>, effects: E) -> Handled<E> {
        Handled { status, effects }
    }
}

fn no_effects() {}

/// One connection to the BEAM: the reader thread, the one-slot handoff and the writer queue.
///
/// Dropping it ends both threads without waiting for them: the writer stops at its next message and discards what is still queued, and the reader stops when its current read returns, without handing anything to the main loop. `finish` instead lets the writer send what is queued and waits for both threads.
pub struct Connection {
    slot: Slot,
    outbox: Outbox,
    reader: Option<JoinHandle<()>>,
    writer: Option<JoinHandle<()>>,
}

impl Connection {
    /// Starts a connection on `input` (the BEAM's output, stdin in the app) and `output` (the BEAM's input, stdout in the app).
    ///
    /// `ready` is the first message queued, before any other message can be. `wake` is called from the reader or the writer thread whenever `deliver` has something to report. The error is a failure to start a thread.
    pub fn open<R, W>(
        input: R,
        output: W,
        ready: Ready,
        wake: impl Fn() + Send + 'static,
    ) -> io::Result<Connection>
    where
        R: Read + Send + 'static,
        W: Write + Send + 'static,
    {
        let slot = Slot::new();
        let outbox = Outbox::new();
        let wake = Wake::new(wake);
        if let Err(error) = outbox.push(&Outbound::Ready(ready)) {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, error));
        }
        let writer = {
            let (outbox, slot, wake) = (outbox.clone(), slot.clone(), wake.clone());
            sync::Builder::new()
                .name("minga-writer".to_string())
                .spawn(move || writer::run(outbox, output, slot, wake))?
        };
        let mut connection = Connection {
            slot,
            outbox,
            reader: None,
            writer: Some(writer),
        };
        let reader = {
            let (slot, outbox) = (connection.slot.clone(), connection.outbox.clone());
            sync::Builder::new()
                .name("minga-reader".to_string())
                .spawn(move || reader::run(input, slot, outbox, wake))?
        };
        connection.reader = Some(reader);
        Ok(connection)
    }

    /// Hands the item in the slot to `handler` on the calling (main) thread, queues the status it returns, runs its effects, and only then gives the slot back to the reader.
    ///
    /// Call it once each time the wake callback fires. It delivers at most one item, and it never runs `handler` while another call's handler is still running, so a nested main loop that calls it again gets `Step::Idle`. When the connection has ended it returns `Step::Ended` once, ahead of any item still in the slot.
    pub fn deliver<H, E>(&self, handler: H) -> Step
    where
        H: FnOnce(Delivery) -> Handled<E>,
        E: FnOnce(),
    {
        let item = match self.slot.take() {
            Taken::Item(item) => item,
            Taken::End(end) => return Step::Ended(end),
            Taken::Nothing => return Step::Idle,
        };
        // Released even if the handler panics, so a caught panic does not leave the reader waiting forever.
        let _release = Release(&self.slot);
        let handled = handler(item);
        if let Some(status) = handled.status {
            // A closed queue means the connection has ended, which the next call reports. A status is a fixed-size message, so it is never too large.
            let _ = self.outbox.push(&status);
        }
        (handled.effects)();
        Step::Handled
    }

    /// Queues `message` for the writer thread without waiting for the pipe. Messages are written in the order they are queued; one that is queued is never dropped while the connection lives.
    pub fn send(&self, message: &Outbound) -> Result<(), SendError> {
        self.outbox.push(message)
    }

    /// Stops the connection and waits for its threads: the writer first sends everything already queued, and the reader stops after its current read returns.
    ///
    /// Call it after `deliver` has reported the end, or when the input is about to end. After a failed write the reader is not waited for, because the BEAM may keep stdin open and the reader may never return from its read; it stops when that read returns, and hands nothing on. Otherwise a reader blocked on a pipe that stays open keeps this call waiting.
    pub fn finish(mut self) {
        self.outbox.close(Closing::Drain);
        self.slot.close();
        if let Some(writer) = self.writer.take() {
            let _ = writer.join();
        }
        let reader = self.reader.take();
        if let Some(reader) = reader
            && !self.slot.output_failed()
        {
            let _ = reader.join();
        }
    }
}

impl Drop for Connection {
    fn drop(&mut self) {
        self.outbox.close(Closing::Discard);
        self.slot.close();
    }
}

/// Gives the slot back to the reader when the handler's call ends.
struct Release<'a>(&'a Slot);

impl Drop for Release<'_> {
    fn drop(&mut self) {
        self.0.release();
    }
}
