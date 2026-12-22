//! The one-slot handoff between the reader thread and the main loop.
//!
//! The slot moves through four states in a fixed cycle: free, owned by the reader while it reads, full with an item, and in use while the main loop's handler runs. The reader acquires it before every read and the main loop releases it only after the handler has returned, so the reader never reads ahead of the main loop and never has a second item to put anywhere. Nothing is replaced and nothing is dropped while the connection is open (`SlotKeepsNewest` and `ReaderWaitsForAdmission` in `specs/frame-protocol/FrameProtocol.tla`).

use super::TransportEnd;
use super::delivery::Delivery;
use super::sync::{Arc, Condvar, Mutex, lock, wait};

/// The handoff. Clones share one slot; the reader thread, the writer thread and the `Connection` each hold one.
#[derive(Clone)]
pub(crate) struct Slot {
    shared: Arc<Shared>,
}

struct Shared {
    state: Mutex<State>,
    /// Wakes the reader when the slot is free again or closed. Only the reader waits on it.
    freed: Condvar,
}

struct State {
    held: Held,
    /// Set when the connection is dropped, finished or ended. A closed slot admits no reader and delivers no item.
    closed: bool,
    end: Option<TransportEnd>,
    end_reported: bool,
}

enum Held {
    /// The reader may acquire the slot.
    Free,
    /// The reader owns the slot and is reading or decoding its next item.
    Reading,
    /// An item waits for the main loop.
    Full(Delivery),
    /// The main loop's handler is running for the item it took.
    Handling,
}

/// What the main loop finds in the slot.
pub(crate) enum Taken {
    Item(Delivery),
    End(TransportEnd),
    Nothing,
}

impl Slot {
    pub(crate) fn new() -> Slot {
        Slot {
            shared: Arc::new(Shared {
                state: Mutex::new(State {
                    held: Held::Free,
                    closed: false,
                    end: None,
                    end_reported: false,
                }),
                freed: Condvar::new(),
            }),
        }
    }

    /// Blocks the reader until it owns the slot, before each read. Returns false once the slot is closed, and the reader then stops.
    pub(crate) fn acquire(&self) -> bool {
        let mut state = lock(&self.shared.state);
        while !state.closed && !matches!(state.held, Held::Free) {
            state = wait(&self.shared.freed, state);
        }
        if state.closed {
            return false;
        }
        state.held = Held::Reading;
        true
    }

    /// Puts the reader's item in the slot it owns. Returns false, dropping the item, when the slot was closed while the reader read; the reader then stops.
    pub(crate) fn offer(&self, item: Delivery) -> bool {
        let mut state = lock(&self.shared.state);
        if state.closed {
            return false;
        }
        debug_assert!(matches!(state.held, Held::Reading), "offer without acquire");
        state.held = Held::Full(item);
        true
    }

    /// Takes what the main loop should see next: the end of the connection, once and ahead of anything else, then the item in the slot. The slot stays in use until `release`.
    pub(crate) fn take(&self) -> Taken {
        let mut state = lock(&self.shared.state);
        if let Some(end) = state.end
            && !state.end_reported
        {
            state.end_reported = true;
            return Taken::End(end);
        }
        if state.closed {
            return Taken::Nothing;
        }
        match std::mem::replace(&mut state.held, Held::Handling) {
            Held::Full(item) => Taken::Item(item),
            other => {
                state.held = other;
                Taken::Nothing
            }
        }
    }

    /// Gives the slot back to the reader after the main loop's handler has returned.
    pub(crate) fn release(&self) {
        let mut state = lock(&self.shared.state);
        if matches!(state.held, Held::Handling) {
            state.held = Held::Free;
        }
        drop(state);
        self.shared.freed.notify_one();
    }

    /// Records why the connection ended and closes the slot. Returns true for the first end of a slot that was still open, whose caller wakes the main loop to report it. An end that comes after the connection was dropped or finished, such as a read blocked at the drop that later sees end of file, is not recorded and wakes nothing.
    pub(crate) fn end(&self, end: TransportEnd) -> bool {
        let mut state = lock(&self.shared.state);
        let first = !state.closed && state.end.is_none();
        if first {
            state.end = Some(end);
        }
        close(&mut state);
        drop(state);
        self.shared.freed.notify_one();
        first
    }

    /// Whether the connection ended because a write to the output failed. The reader may then still be blocked on an input that stays open.
    pub(crate) fn output_failed(&self) -> bool {
        matches!(
            lock(&self.shared.state).end,
            Some(TransportEnd::WriteFailed(_))
        )
    }

    /// Closes the slot: the reader stops at its next step and an item still waiting is dropped.
    pub(crate) fn close(&self) {
        let mut state = lock(&self.shared.state);
        close(&mut state);
        drop(state);
        self.shared.freed.notify_one();
    }
}

fn close(state: &mut State) {
    state.closed = true;
    if matches!(state.held, Held::Full(_)) {
        state.held = Held::Free;
    }
}
