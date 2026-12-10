//! The agent conversation the committed model holds: the chat chrome, the main transcript and the subagent peek, and what `gui_agent_chat` (0x78), `gui_agent_transcript` (0x86), `gui_subagent_peek` (0xAF) and `gui_subagent_peek_transcript` (0xB0) do to it.
//!
//! The rules are the reference model's (`rust/reference/README.md`, "The agent conversation"), which follow macOS. `crate::frame::validate` stages a frame's conversation commands on a `Staged` beside the rest of the frame, in command order, so the first fault in the frame decides it; the conversation is published with the rest of `crate::Committed` in one assignment or not at all.
//!
//! A transcript keeps its messages in an `imbl::Vector` of `Arc`s. A streaming append cuts and joins the vector (`crate::pure::transcript::append`), which copies only the few leaves at the cut and never a message, so applying a one-message patch costs the same on a short transcript and a long one, and a reader holding an older `Committed` keeps its own transcript.

use std::sync::Arc;

use imbl::Vector;
use minga_wire::Command;
use minga_wire::generated::enums::FrameRejectionReason;
use minga_wire::generated::messages::GuiSubagentPeek;
use minga_wire::hand::agent_conversation::{Transcript, TranscriptMessage, TranscriptUpdate};

pub use crate::pure::chat::Chat;
use crate::pure::chat::chat_of;
use crate::pure::transcript::{Messages, append, append_fits};
use crate::window::Fault;

/// One transcript message, as the wire crate decoded it, shared between every model that holds it.
pub type Message = Arc<TranscriptMessage>;

const DESYNC: Fault = Fault::Reject(FrameRejectionReason::TranscriptDesync);

/// The agent conversation of the committed frame. `Conversation::default()` is a new process's: a hidden chat, an unseeded transcript and no peek.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Conversation {
    chat: Arc<Chat>,
    transcript: HeldTranscript,
    peek: Option<Peek>,
}

impl Conversation {
    /// What the last applied `gui_agent_chat` said. A hidden chat is `Chat::default()`. Every string in it is valid UTF-8 (`Chat`).
    pub fn chat(&self) -> &Chat {
        &self.chat
    }

    /// The main transcript. It is unseeded and empty while the chat is hidden.
    pub fn transcript(&self) -> &HeldTranscript {
        &self.transcript
    }

    /// The open subagent peek pane and its child's transcript, or `None` while no pane is open.
    pub fn peek(&self) -> Option<&Peek> {
        self.peek.as_ref()
    }
}

/// One resident transcript: its messages in order, and what an append is checked against. `HeldTranscript::default()` is a transcript no full replace has set, and every unseeded transcript is that value.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct HeldTranscript {
    seeded: bool,
    epoch: u32,
    truncated: bool,
    messages: Vector<Message>,
}

impl HeldTranscript {
    /// Whether a full replace has set the transcript. A seeded transcript may hold no messages.
    pub fn seeded(&self) -> bool {
        self.seeded
    }

    /// The epoch of the full replace that seeded it.
    pub fn epoch(&self) -> u32 {
        self.epoch
    }

    /// The `truncated` flag of the last update: older messages sit outside the resident window.
    pub fn truncated(&self) -> bool {
        self.truncated
    }

    /// The messages in order. The store is positional, as on macOS: ids are as sent and need not be unique.
    ///
    /// **Every string in every message is valid UTF-8**, held as the bytes sent (a leading byte order mark included), so `std::str::from_utf8` on any of them cannot fail: an update with a string that is not UTF-8 is refused with its frame (`crate::pure::conversation_text`), as macOS refuses it.
    pub fn messages(&self) -> &Vector<Message> {
        &self.messages
    }

    /// What `update` leaves of this transcript, or `None` when it does not fit, which rejects the frame with `transcript_desync`.
    ///
    /// A full replace always fits and seeds the transcript with its epoch, flag and messages (`macos/Sources/Views/Agent/AgentChatState.swift` lines 1044 to 1055). An append must fit (`crate::pure::transcript::append_fits`, lines 1060 to 1066) and then keeps the epoch, takes the update's flag, and cuts and adds as `crate::pure::transcript::append` says (lines 407 to 425 and 1067 to 1082). Only the update's own messages are copied out of the frame.
    fn apply(&self, update: &Transcript) -> Option<HeldTranscript> {
        let added: Vector<Message> = update.messages.iter().cloned().map(Arc::new).collect();
        match update.update {
            TranscriptUpdate::FullReplace => Some(HeldTranscript {
                seeded: true,
                epoch: update.epoch,
                truncated: update.truncated,
                messages: added,
            }),
            TranscriptUpdate::Append {
                trim_front,
                base_count,
            } => {
                if !append_fits(
                    self.seeded,
                    self.epoch,
                    self.messages.len(),
                    update.epoch,
                    trim_front,
                    base_count,
                ) {
                    return None;
                }
                Some(HeldTranscript {
                    seeded: true,
                    epoch: self.epoch,
                    truncated: update.truncated,
                    messages: append(
                        self.messages.clone(),
                        trim_front as usize,
                        base_count as usize,
                        added,
                    ),
                })
            }
        }
    }
}

/// The open subagent peek pane: the token of its child, and the child's transcript.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Peek {
    token: Arc<[u8]>,
    transcript: HeldTranscript,
}

impl Peek {
    /// The token of the pane's child, as sent and not checked as text: it is an opaque key the model compares, never shows. A pane with another token is another child.
    pub fn token(&self) -> &[u8] {
        &self.token
    }

    /// The child's transcript, unseeded until the child's first full replace.
    pub fn transcript(&self) -> &HeldTranscript {
        &self.transcript
    }
}

/// Pushes the added messages onto the back, which copies only the last leaf of a shared vector (`crate::pure::transcript::Messages`). `the_imbl_append_equals_the_vec_append` checks this instance against the `Vec` one.
impl<T: Clone> Messages for Vector<T> {
    fn extend_back(&mut self, added: Vector<T>) {
        for item in added {
            self.push_back(item);
        }
    }
}

/// What a `gui_subagent_peek` leaves of the peek (`macos/Sources/Renderer/PreparedFrameTransaction.swift` lines 645 to 654): a pane with the open pane's token keeps the child transcript, a pane with another token is a new child with an unseeded transcript, and no pane closes the peek. Only the first pane's token is read.
fn peek_after(held: &Option<Peek>, command: &GuiSubagentPeek) -> Option<Peek> {
    let pane = command.panes.first()?;
    match held {
        Some(peek) if *peek.token == *pane.token => Some(peek.clone()),
        _ => Some(Peek {
            token: Arc::from(pane.token.as_slice()),
            transcript: HeldTranscript::default(),
        }),
    }
}

/// The conversation one frame is building, beside the rest of its model.
///
/// It starts as the committed `Arc` and copies it (one level deep: the chat, the messages and the token stay shared) only when the frame changes something, so a frame with no conversation command publishes the same `Arc` it found.
#[derive(Debug)]
pub(crate) struct Staged {
    conversation: Arc<Conversation>,
    /// Whether the last `gui_agent_chat` staged so far leaves the chat hidden.
    hides_chat: bool,
}

impl Staged {
    /// The conversation a frame starts from: the committed one, without the peek for a keyframe (`PreparedFrameTransaction.swift` lines 462 to 467). A keyframe keeps the chat and the main transcript (line 461).
    pub(crate) fn new(committed: &Arc<Conversation>, keyframe: bool) -> Staged {
        let mut conversation = Arc::clone(committed);
        if keyframe && conversation.peek.is_some() {
            Arc::make_mut(&mut conversation).peek = None;
        }
        Staged {
            conversation,
            hides_chat: false,
        }
    }

    /// Stages one command. The four conversation commands do what this module says, against what the frame has staged so far; every other command changes nothing here.
    ///
    /// - `gui_agent_transcript` applies to the main transcript, and one that does not fit is `transcript_desync` (`PreparedFrameTransaction.swift` lines 1019 to 1040).
    /// - `gui_subagent_peek` does what `peek_after` says.
    /// - `gui_subagent_peek_transcript` applies to the child transcript, and with no pane open it does not fit, a full replace included (lines 656 to 660).
    /// - `gui_agent_chat` replaces the whole chat, so the last one in a frame wins (lines 621 to 629). The main transcript is dropped only when the frame is whole (`finish`).
    pub(crate) fn stage(&mut self, command: &Command) -> Result<(), Fault> {
        match command {
            Command::GuiAgentTranscript(update) => {
                let transcript = self.conversation.transcript.apply(update).ok_or(DESYNC)?;
                Arc::make_mut(&mut self.conversation).transcript = transcript;
                Ok(())
            }
            Command::GuiSubagentPeek(command) => {
                let peek = peek_after(&self.conversation.peek, command);
                Arc::make_mut(&mut self.conversation).peek = peek;
                Ok(())
            }
            Command::GuiSubagentPeekTranscript(update) => {
                let held = self.conversation.peek.as_ref().ok_or(DESYNC)?;
                let transcript = held.transcript.apply(update).ok_or(DESYNC)?;
                if let Some(peek) = Arc::make_mut(&mut self.conversation).peek.as_mut() {
                    peek.transcript = transcript;
                }
                Ok(())
            }
            Command::GuiAgentChat(command) => {
                let chat = chat_of(command);
                self.hides_chat = !chat.visible;
                Arc::make_mut(&mut self.conversation).chat = Arc::new(chat);
                Ok(())
            }
            _ => Ok(()),
        }
    }

    /// The conversation the frame publishes. When its last `gui_agent_chat` left the chat hidden, the main transcript is unseeded, wherever the transcript commands sat: macOS publishes the transcript and then hides the chat, which empties it (`macos/Sources/Renderer/CommandDispatcher.swift` lines 766 to 777 and 1356 to 1358, `AgentChatState.swift` lines 1138 to 1142). The peek is not touched.
    pub(crate) fn finish(self) -> Arc<Conversation> {
        let mut conversation = self.conversation;
        if self.hides_chat && conversation.transcript.seeded {
            Arc::make_mut(&mut conversation).transcript = HeldTranscript::default();
        }
        conversation
    }
}
