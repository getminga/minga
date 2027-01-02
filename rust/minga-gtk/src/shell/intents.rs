//! The typed sink every surface sends its intents through.
//!
//! A surface never holds the connection. It holds an [`IntentSink`], whose methods are the frontend-to-BEAM messages a surface may send, each built from `minga-wire`'s outbound types. The sink stamps what the frontend owns, the key sequence and the horizontal pan sequence, so two surfaces can never reuse a number. Frame statuses, `ready` and the quit handshake are not here: the shell sends them itself.

use std::cell::Cell;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ExtensionFocusClass {
    Card,
    Rail,
}
use std::rc::Rc;

use minga_model::window::Window;
use minga_wire::outbound::{
    EditorTextEvent, GuiAction, HorizontalPan, KeyPress, LogMessage, MouseEvent, Outbound,
    PasteEvent, PresentationLifetime, SURFACE_EXTENSION_CARD_FOCUS, ScrollBatch, ScrollDirection,
    SpaceLeaderGesture, TextCommit, TextPresentationState,
};

/// The scroll fences a pane's last committed content carries. A scroll that names no anchor still echoes them, because the BEAM drops a wheel whose content epoch or authority is older than the pane's.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct CommittedScrollFences {
    pub buffer_sequence: u64,
    pub authoritative_scroll_seq: u64,
    pub fold_generation: u32,
    pub content_epoch: u32,
}

impl CommittedScrollFences {
    /// The fences of `window` as committed: its scroll presentation's, or the window's content epoch when the BEAM sent no scroll presentation.
    pub fn of(window: &Window) -> CommittedScrollFences {
        let scroll = window.scroll_presentation();
        CommittedScrollFences {
            buffer_sequence: scroll.map_or(0, |s| s.buffer_sequence),
            authoritative_scroll_seq: scroll.map_or(0, |s| s.authoritative_scroll_seq),
            fold_generation: scroll.map_or(0, |s| s.fold_generation),
            content_epoch: scroll.map_or_else(|| window.content_epoch(), |s| s.content_epoch),
        }
    }
}

/// Where the sink's messages go: the connection's writer queue in the app, a vector in tests. It answers whether the message was queued.
pub type SendFn = dyn Fn(&Outbound) -> bool;

/// The intents a surface can send. Cloning it is cheap and every clone shares the same sequences.
#[derive(Clone)]
pub struct IntentSink {
    inner: Rc<Inner>,
}

struct Inner {
    send: Box<SendFn>,
    /// The last `key_press` sequence sent; the next key takes the one after it. 0 is never sent.
    key_seq: Cell<u32>,
    /// The last `scroll_batch` sequence sent; 0 is never sent.
    scroll_seq: Cell<u32>,
    /// The last `horizontal_pan` `input_seq` sent; the BEAM echoes it back as the pane's acknowledgement.
    pan_seq: Cell<u32>,
}

impl IntentSink {
    pub fn new(send: impl Fn(&Outbound) -> bool + 'static) -> IntentSink {
        IntentSink {
            inner: Rc::new(Inner {
                send: Box::new(send),
                key_seq: Cell::new(0),
                scroll_seq: Cell::new(0),
                pan_seq: Cell::new(0),
            }),
        }
    }

    fn send(&self, message: &Outbound) -> bool {
        (self.inner.send)(message)
    }

    /// A key, as `key_press`: a protocol codepoint (`shell::keys`) and the modifier bits.
    pub fn key(&self, codepoint: char, modifiers: u8) -> bool {
        self.sequenced_key(codepoint, modifiers).is_some()
    }

    pub fn sequenced_key(&self, codepoint: char, modifiers: u8) -> Option<u32> {
        let seq = self.inner.key_seq.get().wrapping_add(1).max(1);
        self.inner.key_seq.set(seq);
        self.send(&Outbound::KeyPress(KeyPress {
            codepoint,
            modifiers,
            seq,
            offer: None,
        }))
        .then_some(seq)
    }

    /// The sequence number assigned to the most recent `key_press`.
    pub fn last_key_seq(&self) -> u32 {
        self.inner.key_seq.get()
    }

    /// Text an input method committed (`gui_action` text_commit).
    pub fn text_commit(&self, commit: TextCommit) -> bool {
        self.send(&Outbound::GuiAction(GuiAction::TextCommit(commit)))
    }

    /// Text to paste at the cursor (`paste_event`).
    pub fn paste(&self, text: &str) -> bool {
        self.send(&Outbound::PasteEvent(PasteEvent {
            text: text.as_bytes().to_vec(),
        }))
    }

    /// Forwards a frontend log line (`log_message`, 0 error, 1 warn, 2 info, 3 debug) to `*Messages*`.
    pub fn log_message(&self, level: u8, message: &str) -> bool {
        self.send(&Outbound::LogMessage(LogMessage {
            level,
            message: message.as_bytes().to_vec(),
        }))
    }

    /// A pointer event on a document's text, naming the presentation the user saw.
    pub fn editor_text(&self, event: EditorTextEvent) -> bool {
        self.send(&Outbound::EditorTextEvent(event))
    }

    /// A pointer event anywhere else, in cells.
    pub fn mouse(&self, event: MouseEvent) -> bool {
        self.send(&Outbound::MouseEvent(event))
    }

    /// Sends a versioned, optionally anchored `scroll_batch`, stamping a fresh nonzero `seq`.
    pub fn scroll_batch(&self, mut batch: ScrollBatch) -> Option<u32> {
        if batch.delta_rows == 0 {
            return None;
        }
        let seq = self.peek_scroll_seq();
        batch.seq = seq;
        self.send_scroll_batch(batch).then_some(seq)
    }

    /// Next nonzero vertical scroll sequence number to assign on send.
    pub fn peek_scroll_seq(&self) -> u32 {
        self.inner.scroll_seq.get().wrapping_add(1).max(1)
    }

    /// Sends a pre-built `ScrollBatch` whose `seq` is already stamped, recording `seq` on success.
    pub fn send_scroll_batch(&self, batch: ScrollBatch) -> bool {
        if batch.delta_rows == 0 {
            return false;
        }
        let sent = self.send(&Outbound::ScrollBatch(batch.clone()));
        if sent && batch.seq > 0 {
            self.inner.scroll_seq.set(batch.seq);
        }
        sent
    }

    /// Scrolls a pane by whole rows without an anchor; positive is down. `fences` are the pane's committed fences, so the BEAM can tell the wheel belongs to the content on screen.
    pub fn scroll(&self, window_id: u16, delta_rows: i16, fences: CommittedScrollFences) -> bool {
        self.scroll_batch(ScrollBatch {
            window_id,
            flags: 0,
            delta_rows,
            direction: if delta_rows > 0 {
                ScrollDirection::Down
            } else {
                ScrollDirection::Up
            },
            seq: 0,
            anchor_line: 0,
            anchor_offset: 0,
            buffer_sequence: fences.buffer_sequence,
            authoritative_scroll_seq: fences.authoritative_scroll_seq,
            fold_generation: fences.fold_generation,
            content_epoch: fences.content_epoch,
        })
        .is_some()
    }

    /// Pans a pane by whole display columns; positive is right. Returns the `input_seq` it was sent with, which the pane's scroll presentation acknowledges.
    pub fn pan(&self, window_id: u16, delta_columns: i16) -> Option<u32> {
        let seq = self.inner.pan_seq.get().checked_add(1)?;
        if delta_columns == 0 {
            return None;
        }
        let sent = self.send(&Outbound::HorizontalPan(HorizontalPan {
            window_id,
            delta_columns,
            input_seq: seq,
        }));
        sent.then(|| {
            self.inner.pan_seq.set(seq);
            seq
        })
    }

    /// A text presentation's lifetime (`text_presentation_state`): active once it is on screen, discarded when nothing can use it any more.
    pub fn presentation(
        &self,
        window_id: u16,
        presentation_id: u64,
        state: PresentationLifetime,
    ) -> bool {
        self.send(&Outbound::TextPresentationState(TextPresentationState {
            window_id,
            presentation_id,
            state,
        }))
    }

    /// A `gui_action`, such as `cmd_copy`.
    pub fn action(&self, action: GuiAction) -> bool {
        self.send(&Outbound::GuiAction(action))
    }

    /// Sends a warning log line (`log_message`, `0x60`, level 1) to the BEAM so it appears in `*Messages*`.
    pub fn log_warning(&self, message: &str) -> bool {
        self.send(&Outbound::LogMessage(LogMessage {
            level: 1,
            message: message.as_bytes().to_vec(),
        }))
    }

    pub fn space_leader_gesture(&self, gesture: SpaceLeaderGesture) -> bool {
        self.action(GuiAction::SpaceLeaderGesture(gesture))
    }

    /// Reports one effective focus edge for a committed extension surface.
    pub fn extension_focus(&self, class: ExtensionFocusClass, offer: u64, entered: bool) -> bool {
        if offer == 0 {
            return false;
        }
        self.action(GuiAction::SurfaceAction {
            surface_id: SURFACE_EXTENSION_CARD_FOCUS,
            offer,
            action_id: match (class, entered) {
                (ExtensionFocusClass::Card, true) => b"enter".to_vec(),
                (ExtensionFocusClass::Card, false) => b"leave".to_vec(),
                (ExtensionFocusClass::Rail, true) => b"rail_enter".to_vec(),
                (ExtensionFocusClass::Rail, false) => b"rail_leave".to_vec(),
            },
            row_id: 0,
        })
    }

    /// Raises the pan sequence to what a pane acknowledged, so a sequence the BEAM has seen is never reused.
    pub fn acknowledge_pan(&self, ack: u32) {
        if ack > self.inner.pan_seq.get() {
            self.inner.pan_seq.set(ack);
        }
    }

    /// Raises the vertical scroll sequence to what a pane acknowledged.
    pub fn acknowledge_scroll(&self, ack: u32) {
        if ack > self.inner.scroll_seq.get() {
            self.inner.scroll_seq.set(ack);
        }
    }
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;

    use super::*;

    fn recording() -> (IntentSink, Rc<RefCell<Vec<Outbound>>>) {
        let sent = Rc::new(RefCell::new(Vec::new()));
        let log = Rc::clone(&sent);
        let sink = IntentSink::new(move |m| {
            log.borrow_mut().push(m.clone());
            true
        });
        (sink, sent)
    }

    #[test]
    fn every_clone_shares_one_key_sequence_starting_at_one() {
        let (sink, sent) = recording();
        let other = sink.clone();
        sink.key('a', 0);
        other.key('b', 0x02);
        let seqs: Vec<u32> = sent
            .borrow()
            .iter()
            .map(|m| match m {
                Outbound::KeyPress(k) => k.seq,
                other => panic!("{other:?}"),
            })
            .collect();
        assert_eq!(seqs, vec![1, 2]);
    }

    #[test]
    fn scroll_direction_follows_the_sign_and_zero_sends_nothing() {
        let (sink, sent) = recording();
        let none = CommittedScrollFences::default();
        assert!(!sink.scroll(1, 0, none));
        assert!(sink.scroll(1, -3, none));
        assert_eq!(
            sent.borrow().as_slice(),
            &[Outbound::ScrollBatch(ScrollBatch {
                window_id: 1,
                flags: 0,
                delta_rows: -3,
                direction: ScrollDirection::Up,
                seq: 1,
                anchor_line: 0,
                anchor_offset: 0,
                buffer_sequence: 0,
                authoritative_scroll_seq: 0,
                fold_generation: 0,
                content_epoch: 0,
            })]
        );
    }

    #[test]
    fn pans_never_reuse_an_acknowledged_sequence() {
        let (sink, _) = recording();
        assert_eq!(sink.pan(1, 2), Some(1));
        sink.acknowledge_pan(10);
        assert_eq!(sink.pan(1, -1), Some(11));
        assert_eq!(sink.pan(1, 0), None);
    }
}
