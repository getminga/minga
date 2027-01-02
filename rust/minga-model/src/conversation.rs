//! The agent conversation the committed model holds: the chat chrome, the main transcript and the subagent peek, and what `gui_agent_chat` (0x78), `gui_agent_transcript` (0x86), `gui_agent_transcript_details` (0xB9), `gui_subagent_peek` (0xAF) and `gui_subagent_peek_transcript` (0xB0) do to it.
//!
//! The rules are the reference model's (`rust/reference/README.md`, "The agent conversation"), which follow macOS. `crate::frame::validate` stages a frame's conversation commands on a `Staged` beside the rest of the frame, in command order, so the first fault in the frame decides it; the conversation is published with the rest of `crate::Committed` in one assignment or not at all.
//!
//! A transcript keeps its messages in an `imbl::Vector` of `Arc`s. A streaming append cuts and joins the vector (`crate::pure::transcript::append`), which copies only the few leaves at the cut and never a message, so applying a one-message patch costs the same on a short transcript and a long one, and a reader holding an older `Committed` keeps its own transcript.

use std::sync::Arc;

use imbl::Vector;
use minga_wire::Command;
use minga_wire::generated::enums::{AgentApprovalDecision, FrameRejectionReason};
use minga_wire::generated::messages::{
    AgentTranscriptEntryDetails, GuiAgentTranscriptDetails, GuiSubagentPeek,
};
use minga_wire::hand::agent_conversation::{
    ApprovalCard, MessageBody, Transcript, TranscriptMessage, TranscriptUpdate,
};
use minga_wire::hand::gui_agent_chat::{
    AgentChatSection, GuiAgentChat, LifecycleRemedy, QuestionCard,
};

pub use crate::pure::chat::Chat;
use crate::pure::chat::chat_of;
use crate::pure::conversation_text::{message_text_is_utf8, section_text_is_utf8};
use crate::pure::refusal::{
    ApprovalActionValues, ChatSection, ChatSectionPayload, ConversationCommand,
    QuestionOptionValues, QuestionValues, TranscriptEntry, TranscriptPayload,
};
use crate::pure::transcript::{Messages, append, append_fits};
use crate::window::Fault;

/// One transcript message, as the wire crate decoded it, shared between every model that holds it.
pub type Message = Arc<TranscriptMessage>;

/// The details a `gui_agent_transcript_details` (0xB9) gave one transcript message, as sent: its exact line counts, the file an edit approval names, the clock anchor of a running tool and the Stop key, shared between every model that holds it. The filename and the Stop key are held as sent and may not be UTF-8.
pub type Details = Arc<AgentTranscriptEntryDetails>;

const DESYNC: Fault = Fault::Reject(FrameRejectionReason::TranscriptDesync);
/// A details companion that names a message its update does not emit, or another epoch: the pair does not describe one transcript update, as a count that does not match its items would not.
const UNMATCHED_DETAILS: Fault = Fault::Reject(FrameRejectionReason::DecodeFailure);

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
    /// The details of each message, by position beside `messages`: `None` for a message no details companion annotated.
    details: Vector<Option<Details>>,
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

    /// The details of each message, by position: element `i` belongs to `messages()[i]`, and is `None` when the update that sent that message carried no details for it. A message an append keeps keeps its details; a message an update sends again has only the details that update's companion gives it (`docs/GUI_PROTOCOL.md`, "0xB9 — gui_agent_transcript_details").
    pub fn details(&self) -> &Vector<Option<Details>> {
        &self.details
    }

    /// What `update` leaves of this transcript, or `None` when it does not fit, which rejects the frame with `transcript_desync`.
    ///
    /// A full replace always fits and seeds the transcript with its epoch, flag and messages (`macos/Sources/Views/Agent/AgentChatState.swift` lines 1044 to 1055). An append must fit (`crate::pure::transcript::append_fits`, lines 1060 to 1066) and then keeps the epoch, takes the update's flag, and cuts and adds as `crate::pure::transcript::append` says (lines 407 to 425 and 1067 to 1082). Only the update's own messages are copied out of the frame.
    ///
    /// `details` is the companion that preceded the update in the frame, whose details attach to the messages the update emits (`details_of`).
    fn apply(
        &self,
        update: &Transcript,
        details: Option<&GuiAgentTranscriptDetails>,
    ) -> Result<HeldTranscript, Fault> {
        match update.update {
            TranscriptUpdate::FullReplace => {
                let added_details = details_of(update, details)?;
                let added: Vector<Message> =
                    update.messages.iter().cloned().map(Arc::new).collect();
                Ok(HeldTranscript {
                    seeded: true,
                    epoch: update.epoch,
                    truncated: update.truncated,
                    messages: added,
                    details: added_details,
                })
            }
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
                    return Err(DESYNC);
                }
                let added_details = details_of(update, details)?;
                let added: Vector<Message> =
                    update.messages.iter().cloned().map(Arc::new).collect();
                Ok(HeldTranscript {
                    seeded: true,
                    epoch: self.epoch,
                    truncated: update.truncated,
                    messages: append(
                        self.messages.clone(),
                        trim_front as usize,
                        base_count as usize,
                        added,
                    ),
                    details: append(
                        self.details.clone(),
                        trim_front as usize,
                        base_count as usize,
                        added_details,
                    ),
                })
            }
        }
    }
}

/// The details of each message `update` emits, by position, from the companion that preceded it.
///
/// Each detail names, by id and in order, a distinct message the update emits, so they are matched in one pass: a detail attaches to the first emitted message after the previous match whose id is its id. A message no detail names has none. A companion of another epoch, or a detail no emitted message matches, does not describe this update, so the frame is refused (`UNMATCHED_DETAILS`). No other detail value is refused: the counts, flag, start time, filename and Stop key are held as sent.
fn details_of(
    update: &Transcript,
    details: Option<&GuiAgentTranscriptDetails>,
) -> Result<Vector<Option<Details>>, Fault> {
    let Some(details) = details else {
        return Ok(update.messages.iter().map(|_| None).collect());
    };
    if details.epoch != update.epoch {
        return Err(UNMATCHED_DETAILS);
    }
    let mut out = Vector::new();
    let mut next = 0;
    for message in &update.messages {
        match details.entries.get(next) {
            Some(detail) if detail.id == message.id => {
                out.push_back(Some(Arc::new(detail.clone())));
                next += 1;
            }
            _ => out.push_back(None),
        }
    }
    if next != details.entries.len() {
        return Err(UNMATCHED_DETAILS);
    }
    Ok(out)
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
    /// The `gui_agent_transcript_details` waiting for the transcript update it annotates.
    details: Option<GuiAgentTranscriptDetails>,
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
            details: None,
        }
    }

    /// Stages one command. The five conversation commands do what this module says, against what the frame has staged so far; every other command changes nothing here.
    ///
    /// - `gui_agent_transcript_details` waits for the next transcript update in the frame, which it annotates (`HeldTranscript::details`). The BEAM sends it immediately before that update; a later companion replaces one still waiting, and one no update follows annotates nothing. Neither holds anything the frame could not, so neither refuses it.
    /// - `gui_agent_transcript` applies to the main transcript, and one that does not fit is `transcript_desync` (`PreparedFrameTransaction.swift` lines 1019 to 1040). A details companion that does not describe it refuses the frame (`details_of`).
    /// - `gui_subagent_peek` does what `peek_after` says.
    /// - `gui_subagent_peek_transcript` applies to the child transcript, and with no pane open it does not fit, a full replace included (lines 656 to 660).
    /// - `gui_agent_chat` replaces the whole chat, so the last one in a frame wins (lines 621 to 629). The main transcript is dropped only when the frame is whole (`finish`).
    pub(crate) fn stage(&mut self, command: &Command) -> Result<(), Fault> {
        match command {
            Command::GuiAgentTranscriptDetails(details) => {
                self.details = Some(details.clone());
                Ok(())
            }
            Command::GuiAgentTranscript(update) => {
                let details = self.details.take();
                let transcript = self
                    .conversation
                    .transcript
                    .apply(update, details.as_ref())?;
                Arc::make_mut(&mut self.conversation).transcript = transcript;
                Ok(())
            }
            Command::GuiSubagentPeek(command) => {
                let peek = peek_after(&self.conversation.peek, command);
                Arc::make_mut(&mut self.conversation).peek = peek;
                Ok(())
            }
            Command::GuiSubagentPeekTranscript(update) => {
                let details = self.details.take();
                let held = self.conversation.peek.as_ref().ok_or(DESYNC)?;
                let transcript = held.transcript.apply(update, details.as_ref())?;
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

/// Whether `commands` carries any agent conversation command the refusal rule inspects.
fn has_conversation_command(commands: &[Command]) -> bool {
    let mut index = 0;
    while index < commands.len() {
        match &commands[index] {
            Command::GuiAgentChat(_)
            | Command::GuiAgentTranscript(_)
            | Command::GuiSubagentPeekTranscript(_) => return true,
            _ => {}
        }
        index += 1;
    }
    false
}

/// Extracts the agent conversation commands as plain values for `crate::pure::refusal::any_refused_values`.
pub(crate) fn refusal_commands(commands: &[Command]) -> Vec<ConversationCommand> {
    if !has_conversation_command(commands) {
        return Vec::new();
    }
    let mut out = Vec::new();
    let mut index = 0;
    while index < commands.len() {
        match &commands[index] {
            Command::GuiAgentChat(chat) => out.push(ConversationCommand::Chat(chat_sections(chat))),
            Command::GuiAgentTranscript(update) | Command::GuiSubagentPeekTranscript(update) => {
                out.push(ConversationCommand::Transcript(transcript_entries(update)));
            }
            _ => {}
        }
        index += 1;
    }
    out
}

fn chat_sections(chat: &GuiAgentChat) -> Vec<ChatSection> {
    let mut out = Vec::with_capacity(chat.sections.len());
    let mut index = 0;
    while index < chat.sections.len() {
        let section = &chat.sections[index];
        let text_is_utf8 = section_text_is_utf8(section);
        let (id, payload) = chat_section_values(section);
        out.push(ChatSection {
            id,
            text_is_utf8,
            payload,
        });
        index += 1;
    }
    out
}

fn chat_section_values(section: &AgentChatSection) -> (u8, ChatSectionPayload) {
    match section {
        AgentChatSection::Header(_) => (0x01, ChatSectionPayload::Other),
        AgentChatSection::Model { .. } => (0x02, ChatSectionPayload::Other),
        AgentChatSection::Prompt(_) => (0x03, ChatSectionPayload::Other),
        AgentChatSection::Pending(_) => (0x04, ChatSectionPayload::Other),
        AgentChatSection::Completion(_) => (0x07, ChatSectionPayload::Other),
        AgentChatSection::Thinking { .. } => (0x08, ChatSectionPayload::Other),
        AgentChatSection::InputFocused(_) => (0x09, ChatSectionPayload::Other),
        AgentChatSection::DraftAttachments(_) => (0x0A, ChatSectionPayload::Other),
        AgentChatSection::PendingQuestion(question) => (
            0x0B,
            ChatSectionPayload::PendingQuestion(question_values(question)),
        ),
        AgentChatSection::StopTarget(target) => (
            0x0C,
            ChatSectionPayload::Target {
                session_id_empty: target.session_id.is_empty(),
                request_id_empty: target.request_id.is_empty(),
                sequence: None,
            },
        ),
        AgentChatSection::PromptPresentation(_) => (0x0D, ChatSectionPayload::Other),
        AgentChatSection::QueueTarget(target) => (
            0x0E,
            ChatSectionPayload::Target {
                session_id_empty: target.session_id.is_empty(),
                request_id_empty: target.request_id.is_empty(),
                sequence: Some(target.sequence),
            },
        ),
        AgentChatSection::Lifecycle(lifecycle) => (
            0x0F,
            ChatSectionPayload::Lifecycle {
                has_remedy: !matches!(lifecycle.remedy, LifecycleRemedy::None),
                action_label_empty: lifecycle.action_label.is_empty(),
            },
        ),
        AgentChatSection::ComposerHints(_) => (0x10, ChatSectionPayload::Other),
        AgentChatSection::ContinueTarget(target) => (
            0x11,
            ChatSectionPayload::Target {
                session_id_empty: target.session_id.is_empty(),
                request_id_empty: target.request_id.is_empty(),
                sequence: None,
            },
        ),
        AgentChatSection::ConversationTitle(_) => (0x12, ChatSectionPayload::Other),
        AgentChatSection::ContextUsage(_) => (0x13, ChatSectionPayload::Other),
        AgentChatSection::PendingModelChange(_) => (0x14, ChatSectionPayload::Other),
        AgentChatSection::ThinkingOptions(_) => (0x15, ChatSectionPayload::Other),
        AgentChatSection::PaneLabel(_) => (0x16, ChatSectionPayload::Other),
        AgentChatSection::ModelPill(_) => (0x17, ChatSectionPayload::Other),
        AgentChatSection::PaneTarget(_) => (0x18, ChatSectionPayload::Other),
        AgentChatSection::ReplyChrome(_) => (0x19, ChatSectionPayload::Other),
        AgentChatSection::StopKeyHint(_) => (0x1A, ChatSectionPayload::Other),
        AgentChatSection::TranscriptFocus(_) => (0x1B, ChatSectionPayload::Other),
        AgentChatSection::WorkingFolder(_) => (0x1C, ChatSectionPayload::Other),
        AgentChatSection::SendErrorRecovery(_) => (0x1D, ChatSectionPayload::Other),
        AgentChatSection::Stopping(_) => (0x1E, ChatSectionPayload::Other),
        AgentChatSection::ModelRouting(_) => (0x1F, ChatSectionPayload::Other),
        AgentChatSection::DraftAttachmentItems(_) => (0x20, ChatSectionPayload::Other),
    }
}

fn question_values(question: &QuestionCard) -> QuestionValues {
    let mut step_header_lens = Vec::with_capacity(question.steps.len());
    let mut step_index = 0;
    while step_index < question.steps.len() {
        step_header_lens.push(question.steps[step_index].header.len());
        step_index += 1;
    }
    let mut options = Vec::with_capacity(question.options.len());
    let mut option_index = 0;
    while option_index < question.options.len() {
        let option = &question.options[option_index];
        options.push(QuestionOptionValues {
            label_empty: option.label.is_empty(),
            label_len: option.label.len(),
            description_len: option.description.len(),
        });
        option_index += 1;
    }
    QuestionValues {
        offer: question.offer,
        focused: question.focused,
        step: question.step,
        step_header_lens,
        prompt_len: question.prompt.len(),
        options,
        highlight: question.highlight,
        typed_len: question.typed.len(),
        typed_scalar_count: utf8_scalar_count(&question.typed),
        editing: question.editing,
        cursor: question.cursor,
        submit_label_len: question.submit_label.len(),
        queue_note_len: question.queue_note.len(),
    }
}

/// Counts Unicode scalar values when `bytes` are valid UTF-8, or returns `None`.
fn utf8_scalar_count(bytes: &[u8]) -> Option<usize> {
    match core::str::from_utf8(bytes) {
        Ok(_) => {}
        Err(_) => return None,
    }
    let mut count = 0;
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index] & 0xC0 != 0x80 {
            count += 1;
        }
        index += 1;
    }
    Some(count)
}

fn transcript_entries(update: &Transcript) -> Vec<TranscriptEntry> {
    let mut out = Vec::with_capacity(update.messages.len());
    let mut index = 0;
    while index < update.messages.len() {
        out.push(transcript_entry(&update.messages[index]));
        index += 1;
    }
    out
}

fn transcript_entry(message: &TranscriptMessage) -> TranscriptEntry {
    let payload = match &message.body {
        MessageBody::User { .. }
        | MessageBody::Assistant { .. }
        | MessageBody::Thinking { .. }
        | MessageBody::ToolCall(_)
        | MessageBody::System { .. }
        | MessageBody::Usage(_)
        | MessageBody::StyledAssistant { .. }
        | MessageBody::StyledToolCall(_)
        | MessageBody::AssistantMarkdown { .. }
        | MessageBody::UserSentNow { .. } => TranscriptPayload::Other,
        MessageBody::ApprovalToolCall(card) => approval_payload(card),
        MessageBody::ToolCallWithRetainedOutput { .. }
        | MessageBody::StyledToolCallWithRetainedOutput { .. } => TranscriptPayload::NeedsNonZeroId,
        MessageBody::ToolCallWithFolderRecovery {
            folder_recovery_offer,
            ..
        } => TranscriptPayload::FolderRecovery {
            offer: *folder_recovery_offer,
        },
        MessageBody::ToolCallWithSource { source, .. }
        | MessageBody::StyledToolCallWithSource { source, .. } => TranscriptPayload::Source {
            offer: source.offer,
            label_empty: source.label.is_empty(),
            retained_output_offer: source.retained_output_offer,
        },
    };
    TranscriptEntry {
        id: message.id,
        text_is_utf8: message_text_is_utf8(message),
        payload,
    }
}

fn approval_payload(card: &ApprovalCard) -> TranscriptPayload {
    let mut actions = Vec::with_capacity(card.actions.len());
    let mut index = 0;
    while index < card.actions.len() {
        let action = &card.actions[index];
        actions.push(ApprovalActionValues {
            key_empty: action.key.is_empty(),
            decision_is_unknown: matches!(action.decision, AgentApprovalDecision::Unknown),
        });
        index += 1;
    }
    TranscriptPayload::Approval {
        tool_call_id_empty: card.tool_call_id.is_empty(),
        session_id_empty: card.session_id.is_empty(),
        request_id_empty: card.request_id.is_empty(),
        actions,
    }
}

#[cfg(test)]
mod tests {
    use super::utf8_scalar_count;

    #[test]
    fn utf8_scalar_count_matches_chars_count() {
        let cases: &[&[u8]] = &[
            b"",
            b"hello",
            b"\xEF\xBB\xBFhello",
            "café 🎉 日本語".as_bytes(),
            b"\xFF",
            b"abc\xC3",
            b"\xF0\x9F\x98\x80",
        ];
        for bytes in cases {
            let expected = core::str::from_utf8(bytes).ok().map(|s| s.chars().count());
            assert_eq!(utf8_scalar_count(bytes), expected);
        }
    }
}
