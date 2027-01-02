//! `gui_agent_chat` (0x78, framing `custom`).
//!
//! The agent chat chrome: header, composer, completion popup, question card, turn targets, lifecycle notice and the rest, as `section_count:u8` then sections of `id:u8 + len:u16 + body` (`docs/GUI_PROTOCOL.md` "0x78 — gui_agent_chat"). A hidden chat has no sections.
//!
//! The sections are kept in wire order, one `AgentChatSection` variant per section id, and a section id the protocol lacks is skipped. Folding them into a chat state, including what a repeated section means (a repeated question card or turn target grants nothing), is the model's job, so the decoder keeps every section it reads. Sections the schema describes use the generated decoders `decode_gui_agent_chat_*` and their structs; the rest are decoded here.

use super::agent_conversation::{expect_end, read_bool};
use crate::codec::{Cursor, ErrorKind};
use crate::generated::decode::{
    decode_gui_agent_chat_composer_hints, decode_gui_agent_chat_context_usage,
    decode_gui_agent_chat_continue_target, decode_gui_agent_chat_conversation_title,
    decode_gui_agent_chat_draft_attachment_items, decode_gui_agent_chat_draft_attachments,
    decode_gui_agent_chat_header, decode_gui_agent_chat_lifecycle,
    decode_gui_agent_chat_model_pill, decode_gui_agent_chat_model_routing,
    decode_gui_agent_chat_pane_label,
    decode_gui_agent_chat_pane_target, decode_gui_agent_chat_pending_model_change,
    decode_gui_agent_chat_prompt_presentation, decode_gui_agent_chat_queue_target,
    decode_gui_agent_chat_reply_chrome, decode_gui_agent_chat_send_error_recovery,
    decode_gui_agent_chat_stop_key_hint, decode_gui_agent_chat_stopping,
    decode_gui_agent_chat_thinking_options, decode_gui_agent_chat_transcript_focus,
    decode_gui_agent_chat_working_folder,
};
use crate::generated::enums::AgentSendErrorRecoveryKind;
use crate::generated::messages::{
    GuiAgentChatComposerHints, GuiAgentChatContextUsage, GuiAgentChatContinueTarget,
    GuiAgentChatConversationTitle, GuiAgentChatDraftAttachmentItems, GuiAgentChatDraftAttachments,
    GuiAgentChatHeader, GuiAgentChatModelPill, GuiAgentChatModelRouting, GuiAgentChatPaneLabel,
    GuiAgentChatPaneTarget,
    GuiAgentChatPendingModelChange, GuiAgentChatPromptPresentation, GuiAgentChatQueueTarget,
    GuiAgentChatReplyChrome, GuiAgentChatSendErrorRecovery, GuiAgentChatStopKeyHint,
    GuiAgentChatStopping, GuiAgentChatThinkingOptions, GuiAgentChatTranscriptFocus,
    GuiAgentChatWorkingFolder,
};

/// One decoded `gui_agent_chat` command: its sections in wire order. A hidden chat has none.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiAgentChat {
    pub sections: Vec<AgentChatSection>,
}

/// One section, one variant per section id the protocol defines.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AgentChatSection {
    /// 0x01. `status` is the agent status byte gui_status_bar also carries (0 idle to 9 done).
    Header(GuiAgentChatHeader),
    /// 0x02.
    Model { model: Vec<u8> },
    /// 0x03.
    Prompt(ChatPrompt),
    /// 0x04. Current BEAM frames always send no pending approval; approvals ride the transcript as body 0x09.
    Pending(PendingApproval),
    /// 0x07.
    Completion(PromptCompletion),
    /// 0x08. `off`, `low`, `medium` or `high`.
    Thinking { level: Vec<u8> },
    /// 0x09.
    InputFocused(bool),
    /// 0x0A.
    DraftAttachments(GuiAgentChatDraftAttachments),
    /// 0x0B.
    PendingQuestion(QuestionCard),
    /// 0x0C.
    StopTarget(StopTarget),
    /// 0x0D.
    PromptPresentation(GuiAgentChatPromptPresentation),
    /// 0x0E.
    QueueTarget(GuiAgentChatQueueTarget),
    /// 0x0F.
    Lifecycle(ChatLifecycle),
    /// 0x10.
    ComposerHints(GuiAgentChatComposerHints),
    /// 0x11.
    ContinueTarget(GuiAgentChatContinueTarget),
    /// 0x12.
    ConversationTitle(GuiAgentChatConversationTitle),
    /// 0x13.
    ContextUsage(GuiAgentChatContextUsage),
    /// 0x14.
    PendingModelChange(GuiAgentChatPendingModelChange),
    /// 0x15.
    ThinkingOptions(GuiAgentChatThinkingOptions),
    /// 0x16.
    PaneLabel(GuiAgentChatPaneLabel),
    /// 0x17.
    ModelPill(GuiAgentChatModelPill),
    /// 0x18.
    PaneTarget(GuiAgentChatPaneTarget),
    /// 0x19. The conversation's clock anchor (zero for none) and the active Review shortcut (empty for none).
    ReplyChrome(GuiAgentChatReplyChrome),
    /// 0x1A. The key the current keyboard scope advertises for Stop; an empty key advertises none.
    StopKeyHint(GuiAgentChatStopKeyHint),
    /// 0x1B. Keyboard focus inside the conversation transcript and one-shot activity rail toggle signal.
    TranscriptFocus(GuiAgentChatTranscriptFocus),
    /// 0x1C. Persistent working-folder and remote-host attribution for the open chat's composer badge.
    WorkingFolder(GuiAgentChatWorkingFolder),
    /// 0x1D. Optional inline recovery action attached to a `gui_agent_transcript` error row (`0x05`, `level = 1`).
    SendErrorRecovery(GuiAgentChatSendErrorRecovery),
    /// 0x1E. Whether an in-flight stop request for the displayed turn is awaiting settlement.
    Stopping(GuiAgentChatStopping),
    /// 0x1F. Secret-free active model route, credential profile, capabilities, context pressure, and session details hint.
    ModelRouting(GuiAgentChatModelRouting),
    /// 0x20. Retained draft text-snapshot items shown as chips with filename and Remove action.
    DraftAttachmentItems(GuiAgentChatDraftAttachmentItems),
}

/// Section 0x03: the retained composer prompt.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ChatPrompt {
    pub prompt: Vec<u8>,
    pub line_count: u8,
    pub cursor_line: u16,
    pub cursor_col: u16,
    /// The status bar's mode byte (0 normal to 6 replace).
    pub vim_mode: u8,
    pub visible_rows: u8,
}

/// Section 0x04: the legacy pending approval banner.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PendingApproval {
    /// Byte 0.
    None,
    /// Byte 1, then the tool's name and summary.
    Pending { name: Vec<u8>, summary: Vec<u8> },
}

/// Section 0x07: the composer's completion popup.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PromptCompletion {
    /// Visible byte 0.
    Hidden,
    /// Visible byte 1, then the list.
    Visible(CompletionList),
}

/// A visible completion popup: at most 8 candidates, a moving window around the selection, and a note.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CompletionList {
    pub kind: CompletionTrigger,
    /// Indexes `candidates`.
    pub selected: u8,
    pub anchor_line: u16,
    pub anchor_col: u16,
    pub candidates: Vec<CompletionCandidate>,
    pub note: Vec<u8>,
}

/// What opened the completion popup.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CompletionTrigger {
    /// Type byte 0: an `@` file mention.
    Mention,
    /// Type byte 1: a slash command.
    Slash,
}

impl CompletionTrigger {
    pub fn from_wire(raw: u8) -> Option<CompletionTrigger> {
        match raw {
            0 => Some(CompletionTrigger::Mention),
            1 => Some(CompletionTrigger::Slash),
            _ => None,
        }
    }

    pub fn to_wire(self) -> u8 {
        match self {
            CompletionTrigger::Mention => 0,
            CompletionTrigger::Slash => 1,
        }
    }
}

/// One completion row.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CompletionCandidate {
    pub name: Vec<u8>,
    pub detail: Vec<u8>,
    pub id: Vec<u8>,
    pub tag: Vec<u8>,
    pub group: Vec<u8>,
    pub matches: Vec<u16>,
}

/// Section 0x0B: the inline question card.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct QuestionCard {
    pub offer: u64,
    pub focused: bool,
    /// Zero-based; equal to `steps.len()` names Submit.
    pub step: u8,
    pub steps: Vec<QuestionStep>,
    pub prompt: Vec<u8>,
    pub multi_select: bool,
    pub options: Vec<QuestionOption>,
    /// Zero-based; equal to `options.len()` names the typed answer.
    pub highlight: u8,
    pub typed: Vec<u8>,
    pub editing: bool,
    /// A grapheme offset in `typed`.
    pub cursor: u16,
    pub submit_label: Vec<u8>,
    pub queue_note: Vec<u8>,
}

/// One step of a question card.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct QuestionStep {
    pub header: Vec<u8>,
    pub answered: bool,
}

/// One option of a question card.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct QuestionOption {
    pub label: Vec<u8>,
    pub description: Vec<u8>,
    pub recommended: bool,
    pub checked: bool,
}

/// Section 0x0F: why the conversation is not live, and the one remedy a failed start offers. The schema describes the bytes; this keeps the generated decoder's strings and closes its two vocabulary bytes.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ChatLifecycle {
    pub kind: LifecycleKind,
    /// One plain sentence about a failed start's cause; empty otherwise.
    pub reason: Vec<u8>,
    pub remedy: LifecycleRemedy,
    pub action_label: Vec<u8>,
    pub key_hint: Vec<u8>,
    pub headline: Vec<u8>,
    pub note: Vec<u8>,
}

/// The lifecycle section's `kind` byte. A live conversation sends no lifecycle section.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LifecycleKind {
    /// 1.
    Starting,
    /// 2.
    Failed,
    /// 3.
    Unavailable,
    /// 4. The presentation identifies the saved remote action.
    Disconnected,
}

impl LifecycleKind {
    pub fn from_wire(raw: u8) -> Option<LifecycleKind> {
        match raw {
            1 => Some(LifecycleKind::Starting),
            2 => Some(LifecycleKind::Failed),
            3 => Some(LifecycleKind::Unavailable),
            4 => Some(LifecycleKind::Disconnected),
            _ => None,
        }
    }

    pub fn to_wire(self) -> u8 {
        match self {
            LifecycleKind::Starting => 1,
            LifecycleKind::Failed => 2,
            LifecycleKind::Unavailable => 3,
            LifecycleKind::Disconnected => 4,
        }
    }
}

/// The lifecycle section's `remedy` byte: the one action a failed start offers, which `agent_start_remedy` sends back.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LifecycleRemedy {
    /// 0.
    None,
    /// 1.
    Retry,
    /// 2.
    SetUpProvider,
}

impl LifecycleRemedy {
    pub fn from_wire(raw: u8) -> Option<LifecycleRemedy> {
        match raw {
            0 => Some(LifecycleRemedy::None),
            1 => Some(LifecycleRemedy::Retry),
            2 => Some(LifecycleRemedy::SetUpProvider),
            _ => None,
        }
    }

    pub fn to_wire(self) -> u8 {
        match self {
            LifecycleRemedy::None => 0,
            LifecycleRemedy::Retry => 1,
            LifecycleRemedy::SetUpProvider => 2,
        }
    }
}

/// Section 0x0C: the turn the Stop control stops.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StopTarget {
    pub session_id: Vec<u8>,
    pub request_id: Vec<u8>,
}

impl AgentChatSection {
    /// The section's id byte.
    pub fn id(&self) -> u8 {
        match self {
            AgentChatSection::Header(_) => 0x01,
            AgentChatSection::Model { .. } => 0x02,
            AgentChatSection::Prompt(_) => 0x03,
            AgentChatSection::Pending(_) => 0x04,
            AgentChatSection::Completion(_) => 0x07,
            AgentChatSection::Thinking { .. } => 0x08,
            AgentChatSection::InputFocused(_) => 0x09,
            AgentChatSection::DraftAttachments(_) => 0x0A,
            AgentChatSection::PendingQuestion(_) => 0x0B,
            AgentChatSection::StopTarget(_) => 0x0C,
            AgentChatSection::PromptPresentation(_) => 0x0D,
            AgentChatSection::QueueTarget(_) => 0x0E,
            AgentChatSection::Lifecycle(_) => 0x0F,
            AgentChatSection::ComposerHints(_) => 0x10,
            AgentChatSection::ContinueTarget(_) => 0x11,
            AgentChatSection::ConversationTitle(_) => 0x12,
            AgentChatSection::ContextUsage(_) => 0x13,
            AgentChatSection::PendingModelChange(_) => 0x14,
            AgentChatSection::ThinkingOptions(_) => 0x15,
            AgentChatSection::PaneLabel(_) => 0x16,
            AgentChatSection::ModelPill(_) => 0x17,
            AgentChatSection::PaneTarget(_) => 0x18,
            AgentChatSection::ReplyChrome(_) => 0x19,
            AgentChatSection::StopKeyHint(_) => 0x1A,
            AgentChatSection::TranscriptFocus(_) => 0x1B,
            AgentChatSection::WorkingFolder(_) => 0x1C,
            AgentChatSection::SendErrorRecovery(_) => 0x1D,
            AgentChatSection::Stopping(_) => 0x1E,
            AgentChatSection::ModelRouting(_) => 0x1F,
            AgentChatSection::DraftAttachmentItems(_) => 0x20,
        }
    }
}

/// Decodes the body of one `gui_agent_chat` command. `cursor` starts after the opcode and its bytes run to the end of the packet; the decoder leaves `cursor.pos` where the command ends.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiAgentChat, ErrorKind> {
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // A section is at least id:1 + len:2.
    if count > cursor.remaining() / 3 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut sections = Vec::new();
    let mut index = 0;
    while index < count {
        match read_section(cursor) {
            Ok(Some(section)) => sections.push(section),
            Ok(None) => {}
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(GuiAgentChat { sections })
}

/// Moves `cursor` from just after the opcode to the end of one `gui_agent_chat` command, so a packet can be split without decoding it.
pub fn size(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    // GUI_PROTOCOL.md: section_count:u8, then sections of id:u8 + len:u16 + body.
    crate::framing::skip_sections(cursor, false)
}

// Reads one section inside its own window and checks it used every byte. A section id the protocol lacks is skipped.
fn read_section(cursor: &mut Cursor<'_>) -> Result<Option<AgentChatSection>, ErrorKind> {
    let (id, mut window) = match crate::framing::next_section(cursor, false) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let decoded = read_section_body(id, &mut window);
    match decoded {
        Ok(section) => match expect_end(&window) {
            Ok(()) => Ok(section),
            Err(e) => {
                // The window keeps the packet's offsets, so this points the error at the first byte left over.
                cursor.pos = window.pos;
                Err(e)
            }
        },
        Err(e) => {
            cursor.pos = window.pos;
            Err(e)
        }
    }
}

fn read_section_body(
    id: u8,
    cursor: &mut Cursor<'_>,
) -> Result<Option<AgentChatSection>, ErrorKind> {
    let section = match id {
        0x01 => match decode_gui_agent_chat_header(cursor) {
            Ok(v) => AgentChatSection::Header(v),
            Err(e) => return Err(e),
        },
        0x02 => match cursor.read_string16() {
            Ok(model) => AgentChatSection::Model { model },
            Err(e) => return Err(e),
        },
        0x03 => match read_prompt(cursor) {
            Ok(v) => AgentChatSection::Prompt(v),
            Err(e) => return Err(e),
        },
        0x04 => match read_pending(cursor) {
            Ok(v) => AgentChatSection::Pending(v),
            Err(e) => return Err(e),
        },
        0x07 => match read_completion(cursor) {
            Ok(v) => AgentChatSection::Completion(v),
            Err(e) => return Err(e),
        },
        0x08 => match cursor.read_string16() {
            Ok(level) => AgentChatSection::Thinking { level },
            Err(e) => return Err(e),
        },
        0x09 => match read_bool(cursor) {
            Ok(v) => AgentChatSection::InputFocused(v),
            Err(e) => return Err(e),
        },
        0x0A => match decode_gui_agent_chat_draft_attachments(cursor) {
            Ok(v) => AgentChatSection::DraftAttachments(v),
            Err(e) => return Err(e),
        },
        0x0B => match read_question(cursor) {
            Ok(v) => AgentChatSection::PendingQuestion(v),
            Err(e) => return Err(e),
        },
        0x0C => match read_stop_target(cursor) {
            Ok(v) => AgentChatSection::StopTarget(v),
            Err(e) => return Err(e),
        },
        0x0D => match decode_gui_agent_chat_prompt_presentation(cursor) {
            Ok(v) => AgentChatSection::PromptPresentation(v),
            Err(e) => return Err(e),
        },
        0x0E => match decode_gui_agent_chat_queue_target(cursor) {
            Ok(v) => AgentChatSection::QueueTarget(v),
            Err(e) => return Err(e),
        },
        0x0F => match read_lifecycle(cursor) {
            Ok(v) => AgentChatSection::Lifecycle(v),
            Err(e) => return Err(e),
        },
        0x10 => match decode_gui_agent_chat_composer_hints(cursor) {
            Ok(v) => AgentChatSection::ComposerHints(v),
            Err(e) => return Err(e),
        },
        0x11 => match decode_gui_agent_chat_continue_target(cursor) {
            Ok(v) => AgentChatSection::ContinueTarget(v),
            Err(e) => return Err(e),
        },
        0x12 => match decode_gui_agent_chat_conversation_title(cursor) {
            Ok(v) => AgentChatSection::ConversationTitle(v),
            Err(e) => return Err(e),
        },
        0x13 => match decode_gui_agent_chat_context_usage(cursor) {
            Ok(v) => AgentChatSection::ContextUsage(v),
            Err(e) => return Err(e),
        },
        0x14 => match decode_gui_agent_chat_pending_model_change(cursor) {
            Ok(v) => AgentChatSection::PendingModelChange(v),
            Err(e) => return Err(e),
        },
        0x15 => match decode_gui_agent_chat_thinking_options(cursor) {
            Ok(v) => AgentChatSection::ThinkingOptions(v),
            Err(e) => return Err(e),
        },
        0x16 => match decode_gui_agent_chat_pane_label(cursor) {
            Ok(v) => AgentChatSection::PaneLabel(v),
            Err(e) => return Err(e),
        },
        0x17 => match decode_gui_agent_chat_model_pill(cursor) {
            Ok(v) => AgentChatSection::ModelPill(v),
            Err(e) => return Err(e),
        },
        0x18 => match decode_gui_agent_chat_pane_target(cursor) {
            Ok(v) => AgentChatSection::PaneTarget(v),
            Err(e) => return Err(e),
        },
        0x19 => match decode_gui_agent_chat_reply_chrome(cursor) {
            Ok(v) => AgentChatSection::ReplyChrome(v),
            Err(e) => return Err(e),
        },
        0x1A => match decode_gui_agent_chat_stop_key_hint(cursor) {
            Ok(v) => AgentChatSection::StopKeyHint(v),
            Err(e) => return Err(e),
        },
        0x1B => match decode_gui_agent_chat_transcript_focus(cursor) {
            Ok(v) => AgentChatSection::TranscriptFocus(v),
            Err(e) => return Err(e),
        },
        0x1C => match read_working_folder(cursor) {
            Ok(v) => AgentChatSection::WorkingFolder(v),
            Err(e) => return Err(e),
        },
        0x1D => match read_send_error_recovery(cursor) {
            Ok(v) => AgentChatSection::SendErrorRecovery(v),
            Err(e) => return Err(e),
        },
        0x1E => match read_stopping(cursor) {
            Ok(v) => AgentChatSection::Stopping(v),
            Err(e) => return Err(e),
        },
        0x1F => match read_model_routing(cursor) {
            Ok(v) => AgentChatSection::ModelRouting(v),
            Err(e) => return Err(e),
        },
        0x20 => match decode_gui_agent_chat_draft_attachment_items(cursor) {
            Ok(v) => AgentChatSection::DraftAttachmentItems(v),
            Err(e) => return Err(e),
        },
        _ => {
            // An unknown section is skipped whole.
            cursor.pos = cursor.bytes.len();
            return Ok(None);
        }
    };
    Ok(Some(section))
}

// The generated decoder reads the bytes; `can_move` is then closed to 0 | 1, mirroring `read_bool`.
fn read_working_folder(cursor: &mut Cursor<'_>) -> Result<GuiAgentChatWorkingFolder, ErrorKind> {
    let start = cursor.pos;
    let raw = match decode_gui_agent_chat_working_folder(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    if raw.can_move > 1 {
        cursor.pos = start;
        return Err(ErrorKind::UnknownEnumValue);
    }
    Ok(raw)
}

// The generated decoder reads the bytes; v157 structural invariants are enforced here:
// message_id != 0, offer != 0, kind in 1..=4 (rejecting None), action_label non-empty, pending in 0..=1.
// UTF-8 validity of action_label is enforced in minga-model (`pure::conversation_text`) so minga-wire stays free of `core::str::from_utf8` for Aeneas.
// Match `raw.kind` explicitly and check `len() == 0` because Aeneas translates `Vec::len` as pure, whereas `Vec::is_empty` and derived `PartialEq::eq` are unproved monadic calls in `minga-wire`.
#[allow(clippy::len_zero)]
fn read_send_error_recovery(
    cursor: &mut Cursor<'_>,
) -> Result<GuiAgentChatSendErrorRecovery, ErrorKind> {
    let start = cursor.pos;
    let raw = match decode_gui_agent_chat_send_error_recovery(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match raw.kind {
        AgentSendErrorRecoveryKind::None => {
            cursor.pos = start;
            return Err(ErrorKind::UnknownEnumValue);
        }
        AgentSendErrorRecoveryKind::Retry
        | AgentSendErrorRecoveryKind::SignIn
        | AgentSendErrorRecoveryKind::ChooseModel
        | AgentSendErrorRecoveryKind::OpenMessages => {}
    }
    if raw.message_id == 0 || raw.offer == 0 || raw.action_label.len() == 0 || raw.pending > 1 {
        cursor.pos = start;
        return Err(ErrorKind::UnknownEnumValue);
    }
    Ok(raw)
}

fn read_stopping(cursor: &mut Cursor<'_>) -> Result<GuiAgentChatStopping, ErrorKind> {
    let start = cursor.pos;
    let raw = match decode_gui_agent_chat_stopping(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    if raw.pending > 1 {
        cursor.pos = start;
        return Err(ErrorKind::UnknownEnumValue);
    }
    Ok(raw)
}

fn read_model_routing(cursor: &mut Cursor<'_>) -> Result<GuiAgentChatModelRouting, ErrorKind> {
    let start = cursor.pos;
    let raw = match decode_gui_agent_chat_model_routing(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    if raw.context_pressure_percent > 100 && raw.context_pressure_percent != 255 {
        cursor.pos = start;
        return Err(ErrorKind::UnknownEnumValue);
    }
    if raw.context_pressure_high > 1 {
        cursor.pos = start;
        return Err(ErrorKind::UnknownEnumValue);
    }
    Ok(raw)
}

// The generated decoder reads the bytes; its two vocabulary bytes are then closed. An unknown one moves `cursor` back to that byte, so the error points at it.
fn read_lifecycle(cursor: &mut Cursor<'_>) -> Result<ChatLifecycle, ErrorKind> {
    let start = cursor.pos;
    let raw = match decode_gui_agent_chat_lifecycle(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let kind = match LifecycleKind::from_wire(raw.kind) {
        Some(kind) => kind,
        None => {
            cursor.pos = start;
            return Err(ErrorKind::UnknownEnumValue);
        }
    };
    let remedy = match LifecycleRemedy::from_wire(raw.remedy) {
        Some(remedy) => remedy,
        None => {
            // kind:u8, then reason:string16, then the remedy byte.
            cursor.pos = start + 3 + raw.reason.len();
            return Err(ErrorKind::UnknownEnumValue);
        }
    };
    Ok(ChatLifecycle {
        kind,
        reason: raw.reason,
        remedy,
        action_label: raw.action_label,
        key_hint: raw.key_hint,
        headline: raw.headline,
        note: raw.note,
    })
}

fn read_prompt(cursor: &mut Cursor<'_>) -> Result<ChatPrompt, ErrorKind> {
    let prompt = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let line_count = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let cursor_line = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let cursor_col = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let vim_mode = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let visible_rows = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ChatPrompt {
        prompt,
        line_count,
        cursor_line,
        cursor_col,
        vim_mode,
        visible_rows,
    })
}

fn read_pending(cursor: &mut Cursor<'_>) -> Result<PendingApproval, ErrorKind> {
    match cursor.read_u8() {
        Ok(0) => Ok(PendingApproval::None),
        Ok(1) => {
            let name = match cursor.read_string16() {
                Ok(v) => v,
                Err(e) => return Err(e),
            };
            match cursor.read_string16() {
                Ok(summary) => Ok(PendingApproval::Pending { name, summary }),
                Err(e) => Err(e),
            }
        }
        Ok(_) => Err(ErrorKind::UnknownEnumValue),
        Err(e) => Err(e),
    }
}

fn read_completion(cursor: &mut Cursor<'_>) -> Result<PromptCompletion, ErrorKind> {
    match read_bool(cursor) {
        Ok(false) => Ok(PromptCompletion::Hidden),
        Ok(true) => match read_completion_list(cursor) {
            Ok(list) => Ok(PromptCompletion::Visible(list)),
            Err(e) => Err(e),
        },
        Err(e) => Err(e),
    }
}

fn read_completion_list(cursor: &mut Cursor<'_>) -> Result<CompletionList, ErrorKind> {
    let kind = match cursor.read_u8() {
        Ok(raw) => match CompletionTrigger::from_wire(raw) {
            Some(kind) => kind,
            None => return Err(ErrorKind::UnknownEnumValue),
        },
        Err(e) => return Err(e),
    };
    let selected = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let anchor_line = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let anchor_col = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let candidates = match read_candidates(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let note = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(CompletionList {
        kind,
        selected,
        anchor_line,
        anchor_col,
        candidates,
        note,
    })
}

/// Reads the candidate count and that many candidates.
fn read_candidates(cursor: &mut Cursor<'_>) -> Result<Vec<CompletionCandidate>, ErrorKind> {
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // A candidate is five string16 lengths and a match count at least.
    if count > cursor.remaining() / 11 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut candidates = Vec::new();
    let mut index = 0;
    while index < count {
        match read_candidate(cursor) {
            Ok(v) => candidates.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(candidates)
}

fn read_candidate(cursor: &mut Cursor<'_>) -> Result<CompletionCandidate, ErrorKind> {
    let name = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let detail = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let id = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let tag = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let group = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let matches = match read_candidate_matches(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(CompletionCandidate {
        name,
        detail,
        id,
        tag,
        group,
        matches,
    })
}

fn read_candidate_matches(cursor: &mut Cursor<'_>) -> Result<Vec<u16>, ErrorKind> {
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    if count > cursor.remaining() / 2 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut matches = Vec::new();
    let mut index = 0;
    while index < count {
        match cursor.read_u16() {
            Ok(v) => matches.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(matches)
}

fn read_question(cursor: &mut Cursor<'_>) -> Result<QuestionCard, ErrorKind> {
    let offer = match cursor.read_u64() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let focused = match read_bool(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let step = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let steps = match read_question_steps(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let prompt = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let multi_select = match read_bool(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let options = match read_question_options(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let highlight = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let typed = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let editing = match read_bool(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let cursor_offset = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let submit_label = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let queue_note = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(QuestionCard {
        offer,
        focused,
        step,
        steps,
        prompt,
        multi_select,
        options,
        highlight,
        typed,
        editing,
        cursor: cursor_offset,
        submit_label,
        queue_note,
    })
}

fn read_question_steps(cursor: &mut Cursor<'_>) -> Result<Vec<QuestionStep>, ErrorKind> {
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // header:string16 + answered:u8.
    if count > cursor.remaining() / 3 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut steps = Vec::new();
    let mut index = 0;
    while index < count {
        match read_question_step(cursor) {
            Ok(v) => steps.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(steps)
}

fn read_question_step(cursor: &mut Cursor<'_>) -> Result<QuestionStep, ErrorKind> {
    let header = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match read_bool(cursor) {
        Ok(answered) => Ok(QuestionStep { header, answered }),
        Err(e) => Err(e),
    }
}

fn read_question_options(cursor: &mut Cursor<'_>) -> Result<Vec<QuestionOption>, ErrorKind> {
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // label:string16 + description:string16 + recommended:u8 + checked:u8.
    if count > cursor.remaining() / 6 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut options = Vec::new();
    let mut index = 0;
    while index < count {
        match read_question_option(cursor) {
            Ok(v) => options.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(options)
}

fn read_question_option(cursor: &mut Cursor<'_>) -> Result<QuestionOption, ErrorKind> {
    let label = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let description = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let recommended = match read_bool(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let checked = match read_bool(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(QuestionOption {
        label,
        description,
        recommended,
        checked,
    })
}

fn read_stop_target(cursor: &mut Cursor<'_>) -> Result<StopTarget, ErrorKind> {
    let session_id = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match cursor.read_string16() {
        Ok(request_id) => Ok(StopTarget {
            session_id,
            request_id,
        }),
        Err(e) => Err(e),
    }
}

/// Test-only: the command as its golden fixtures' `expected` value, an object keyed by section name.
#[cfg(test)]
pub(crate) fn golden(chat: &GuiAgentChat) -> crate::generated::golden::GoldenValue {
    use super::agent_conversation::golden::{bytes, flag, int};
    use crate::generated::golden::GoldenValue;

    let map = GoldenValue::Map;
    let list = GoldenValue::List;
    let mut fields = Vec::new();
    for section in &chat.sections {
        let entry = match section {
            AgentChatSection::Header(h) => (
                "Header",
                map(vec![("Visible", int(h.visible)), ("Status", int(h.status))]),
            ),
            AgentChatSection::Model { model } => ("Model", map(vec![("Model", bytes(model))])),
            AgentChatSection::Prompt(p) => (
                "Prompt",
                map(vec![
                    ("Prompt", bytes(&p.prompt)),
                    ("LineCount", int(p.line_count)),
                    ("CursorLine", int(p.cursor_line)),
                    ("CursorCol", int(p.cursor_col)),
                    ("VimMode", int(p.vim_mode)),
                    ("VisibleRows", int(p.visible_rows)),
                ]),
            ),
            AgentChatSection::Pending(PendingApproval::None) => {
                ("Pending", map(vec![("Pending", int(0u8))]))
            }
            AgentChatSection::Pending(PendingApproval::Pending { name, summary }) => (
                "Pending",
                map(vec![
                    ("Pending", int(1u8)),
                    ("Name", bytes(name)),
                    ("Summary", bytes(summary)),
                ]),
            ),
            AgentChatSection::Completion(PromptCompletion::Hidden) => {
                ("Completion", map(vec![("Visible", int(0u8))]))
            }
            AgentChatSection::Completion(PromptCompletion::Visible(c)) => (
                "Completion",
                map(vec![
                    ("Visible", int(1u8)),
                    ("Type", int(c.kind.to_wire())),
                    ("Selected", int(c.selected)),
                    ("AnchorLine", int(c.anchor_line)),
                    ("AnchorCol", int(c.anchor_col)),
                    (
                        "Candidates",
                        list(
                            c.candidates
                                .iter()
                                .map(|k| {
                                    map(vec![
                                        ("Name", bytes(&k.name)),
                                        ("Detail", bytes(&k.detail)),
                                        ("ID", bytes(&k.id)),
                                        ("Tag", bytes(&k.tag)),
                                        ("Group", bytes(&k.group)),
                                        (
                                            "Matches",
                                            list(k.matches.iter().copied().map(int).collect()),
                                        ),
                                    ])
                                })
                                .collect(),
                        ),
                    ),
                    ("Note", bytes(&c.note)),
                ]),
            ),
            AgentChatSection::Thinking { level } => {
                ("Thinking", map(vec![("Level", bytes(level))]))
            }
            AgentChatSection::InputFocused(focused) => {
                ("InputFocused", map(vec![("InputFocused", flag(*focused))]))
            }
            AgentChatSection::DraftAttachments(d) => (
                "DraftAttachments",
                map(vec![("Count", int(d.count)), ("Offer", int(d.offer))]),
            ),
            AgentChatSection::PendingQuestion(q) => (
                "PendingQuestion",
                map(vec![
                    ("Offer", int(q.offer)),
                    ("Focused", flag(q.focused)),
                    ("Step", int(q.step)),
                    (
                        "Steps",
                        list(
                            q.steps
                                .iter()
                                .map(|s| {
                                    map(vec![
                                        ("Header", bytes(&s.header)),
                                        ("Answered", flag(s.answered)),
                                    ])
                                })
                                .collect(),
                        ),
                    ),
                    ("Prompt", bytes(&q.prompt)),
                    ("MultiSelect", flag(q.multi_select)),
                    (
                        "Options",
                        list(
                            q.options
                                .iter()
                                .map(|o| {
                                    map(vec![
                                        ("Label", bytes(&o.label)),
                                        ("Description", bytes(&o.description)),
                                        ("Recommended", flag(o.recommended)),
                                        ("Checked", flag(o.checked)),
                                    ])
                                })
                                .collect(),
                        ),
                    ),
                    ("Highlight", int(q.highlight)),
                    ("Typed", bytes(&q.typed)),
                    ("Editing", flag(q.editing)),
                    ("Cursor", int(q.cursor)),
                    ("SubmitLabel", bytes(&q.submit_label)),
                    ("QueueNote", bytes(&q.queue_note)),
                ]),
            ),
            AgentChatSection::StopTarget(t) => (
                "StopTarget",
                map(vec![
                    ("SessionID", bytes(&t.session_id)),
                    ("RequestID", bytes(&t.request_id)),
                ]),
            ),
            AgentChatSection::PromptPresentation(p) => (
                "PromptPresentation",
                map(vec![("Generation", int(p.generation))]),
            ),
            AgentChatSection::QueueTarget(t) => (
                "QueueTarget",
                map(vec![
                    ("SessionID", bytes(&t.session_id)),
                    ("RequestID", bytes(&t.request_id)),
                    ("Sequence", int(t.sequence)),
                ]),
            ),
            AgentChatSection::Lifecycle(l) => (
                "Lifecycle",
                map(vec![
                    ("Kind", int(l.kind.to_wire())),
                    ("Reason", bytes(&l.reason)),
                    ("Remedy", int(l.remedy.to_wire())),
                    ("ActionLabel", bytes(&l.action_label)),
                    ("KeyHint", bytes(&l.key_hint)),
                    ("Headline", bytes(&l.headline)),
                    ("Note", bytes(&l.note)),
                ]),
            ),
            AgentChatSection::ComposerHints(h) => (
                "ComposerHints",
                map(vec![(
                    "Hints",
                    list(
                        h.hints
                            .iter()
                            .map(|k| {
                                map(vec![("Keys", bytes(&k.keys)), ("Action", bytes(&k.action))])
                            })
                            .collect(),
                    ),
                )]),
            ),
            AgentChatSection::ContinueTarget(t) => (
                "ContinueTarget",
                map(vec![
                    ("SessionID", bytes(&t.session_id)),
                    ("RequestID", bytes(&t.request_id)),
                ]),
            ),
            AgentChatSection::ConversationTitle(t) => {
                ("ConversationTitle", map(vec![("Title", bytes(&t.title))]))
            }
            AgentChatSection::ContextUsage(u) => (
                "ContextUsage",
                map(vec![
                    ("Label", bytes(&u.label)),
                    ("Detail", bytes(&u.detail)),
                ]),
            ),
            AgentChatSection::PendingModelChange(p) => (
                "PendingModelChange",
                crate::generated::golden::golden_gui_agent_chat_pending_model_change(p),
            ),
            AgentChatSection::ThinkingOptions(o) => (
                "ThinkingOptions",
                crate::generated::golden::golden_gui_agent_chat_thinking_options(o),
            ),
            AgentChatSection::PaneLabel(p) => (
                "PaneLabel",
                crate::generated::golden::golden_gui_agent_chat_pane_label(p),
            ),
            AgentChatSection::ModelPill(p) => (
                "ModelPill",
                crate::generated::golden::golden_gui_agent_chat_model_pill(p),
            ),
            AgentChatSection::PaneTarget(p) => (
                "PaneTarget",
                crate::generated::golden::golden_gui_agent_chat_pane_target(p),
            ),
            AgentChatSection::ReplyChrome(r) => (
                "ReplyChrome",
                crate::generated::golden::golden_gui_agent_chat_reply_chrome(r),
            ),
            AgentChatSection::StopKeyHint(h) => (
                "StopKeyHint",
                crate::generated::golden::golden_gui_agent_chat_stop_key_hint(h),
            ),
            AgentChatSection::TranscriptFocus(tf) => (
                "TranscriptFocus",
                crate::generated::golden::golden_gui_agent_chat_transcript_focus(tf),
            ),
            AgentChatSection::WorkingFolder(wf) => (
                "WorkingFolder",
                crate::generated::golden::golden_gui_agent_chat_working_folder(wf),
            ),
            AgentChatSection::SendErrorRecovery(r) => (
                "SendErrorRecovery",
                crate::generated::golden::golden_gui_agent_chat_send_error_recovery(r),
            ),
            AgentChatSection::Stopping(s) => (
                "Stopping",
                crate::generated::golden::golden_gui_agent_chat_stopping(s),
            ),
            AgentChatSection::ModelRouting(r) => (
                "ModelRouting",
                crate::generated::golden::golden_gui_agent_chat_model_routing(r),
            ),
            AgentChatSection::DraftAttachmentItems(items) => (
                "DraftAttachmentItems",
                crate::generated::golden::golden_gui_agent_chat_draft_attachment_items(items),
            ),
        };
        fields.push(entry);
    }
    map(fields)
}
