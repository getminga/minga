//! The agent conversation values the macOS decoder refuses although the wire crate decodes them.
//!
//! On macOS such a command fails to decode, so its frame is answered with `decode_failure` (`macos/Sources/Renderer/CommandDispatcher.swift` lines 984 and 996). `crate::frame::validate` does the same with `any_refused`, right after the generation check and before the frame's end, its `frame_seq` and its base are looked at, which is the reference model's order (`rust/reference/src/reference.rs`, `decide_with`, check 2). The checks are the reference's (`rust/reference/src/conversation.rs`, `is_refused`); each names the macOS line it comes from in `macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolDecoder+Agent.swift`.
//!
//! Conversation text that macOS requires to be UTF-8 and is not is refused here too (`crate::pure::conversation_text`). With `crate::pure::chat::chat_of`, which empties the lenient chat fields, this means every conversation string the model holds is UTF-8.
//!
//! Two bytes are never a reason to refuse, because macOS refuses neither, and the model holds both as sent: a tool call's `state` (line 791, drawn as working when unknown by `macos/Sources/Views/Agent/AgentToolCallCard.swift` line 42) and an approval card's `status` (line 985 starts reading after it).

use minga_wire::Command;
use minga_wire::generated::enums::AgentApprovalDecision;
use minga_wire::hand::agent_conversation::{
    ApprovalAction, ApprovalCard, MessageBody, Offer, SourceLink, Transcript, TranscriptMessage,
};
use minga_wire::hand::gui_agent_chat::{
    AgentChatSection, ChatLifecycle, GuiAgentChat, LifecycleRemedy, QuestionCard, QuestionOption,
    QuestionStep,
};

use super::conversation_text::{message_text_is_utf8, section_text_is_utf8};

/// Whether any of a frame's commands is one `is_refused` refuses.
pub fn any_refused(commands: &[Command]) -> bool {
    let mut index = 0;
    while index < commands.len() {
        if is_refused(&commands[index]) {
            return true;
        }
        index += 1;
    }
    false
}

/// Whether the macOS decoder refuses this command. Only `gui_agent_chat`, `gui_agent_transcript` and `gui_subagent_peek_transcript` are looked at.
pub fn is_refused(command: &Command) -> bool {
    match command {
        Command::GuiAgentChat(chat) => chat_is_refused(chat),
        Command::GuiAgentTranscript(update) => transcript_is_refused(update),
        Command::GuiSubagentPeekTranscript(update) => transcript_is_refused(update),
        _ => false,
    }
}

/// Whether a `gui_agent_chat` is refused, visible or not: a second question card (0x0B), stop target (0x0C), prompt presentation (0x0D), queue target (0x0E) or continue target (0x11) (lines 130, 198, 204, 212 and 241), or one section `section_is_refused` refuses.
pub fn chat_is_refused(command: &GuiAgentChat) -> bool {
    let sections = &command.sections;
    let mut seen: u8 = 0;
    let mut index = 0;
    while index < sections.len() {
        let once = once_bit(sections[index].id());
        if seen & once != 0 || section_is_refused(&sections[index]) {
            return true;
        }
        seen |= once;
        index += 1;
    }
    false
}

/// The bit that tracks a section that may appear once, or 0 for a section that may repeat.
fn once_bit(id: u8) -> u8 {
    match id {
        0x0B => 0x01,
        0x0C => 0x02,
        0x0D => 0x04,
        0x0E => 0x08,
        0x11 => 0x10,
        _ => 0,
    }
}

/// A section with a string macOS requires to be UTF-8 that is not (`crate::pure::conversation_text::section_text_is_utf8`); a question card `question_is_refused` refuses; a stop or continue target with an empty session id or request id (lines 198 and 241); a queue target with either empty or sequence 0 (lines 212 to 216); a lifecycle whose remedy needs an action and whose action label is empty (lines 264 and 265). A prompt presentation of 0 is accepted and means none (lines 204 and 205).
fn section_is_refused(section: &AgentChatSection) -> bool {
    !section_text_is_utf8(section) || section_value_is_refused(section)
}

fn section_value_is_refused(section: &AgentChatSection) -> bool {
    match section {
        AgentChatSection::PendingQuestion(question) => question_is_refused(question),
        AgentChatSection::StopTarget(target) => {
            target.session_id.is_empty() || target.request_id.is_empty()
        }
        AgentChatSection::ContinueTarget(target) => {
            target.session_id.is_empty() || target.request_id.is_empty()
        }
        AgentChatSection::QueueTarget(target) => {
            target.session_id.is_empty() || target.request_id.is_empty() || target.sequence == 0
        }
        AgentChatSection::Lifecycle(lifecycle) => lifecycle_is_refused(lifecycle),
        _ => false,
    }
}

fn lifecycle_is_refused(lifecycle: &ChatLifecycle) -> bool {
    lifecycle.remedy != LifecycleRemedy::None && lifecycle.action_label.is_empty()
}

/// Whether a question card is refused (lines 130 to 187). Lengths are in UTF-8 bytes: offer 0; no steps or more than four; `step` past the step count, or not 0 on a card of one step; a step header over 64 bytes, a prompt or typed answer over 4,096, a submit label or queue note over 128; more than eight options, an option label empty or over 256 bytes, or a description over 4,096; `highlight` past the option count; editing while not focused or while `highlight` is not the typed answer; or a cursor past the end of the typed answer in Unicode scalar values.
pub fn question_is_refused(question: &QuestionCard) -> bool {
    let steps = question.steps.len();
    let options = question.options.len();
    let highlight = question.highlight as usize;
    question.offer == 0
        || steps < 1
        || steps > 4
        || question.step as usize > steps
        || (steps == 1 && question.step != 0)
        || any_step_header_too_long(&question.steps)
        || question.prompt.len() > 4096
        || options > 8
        || any_option_refused(&question.options)
        || highlight > options
        || question.typed.len() > 4096
        || (question.editing && !(question.focused && highlight == options))
        || cursor_is_past_typed(question.cursor, &question.typed)
        || question.submit_label.len() > 128
        || question.queue_note.len() > 128
}

fn any_step_header_too_long(steps: &[QuestionStep]) -> bool {
    let mut index = 0;
    while index < steps.len() {
        if steps[index].header.len() > 64 {
            return true;
        }
        index += 1;
    }
    false
}

fn any_option_refused(options: &[QuestionOption]) -> bool {
    let mut index = 0;
    while index < options.len() {
        let option = &options[index];
        if option.label.is_empty() || option.label.len() > 256 || option.description.len() > 4096 {
            return true;
        }
        index += 1;
    }
    false
}

/// Whether the cursor is past the end of the typed answer, counted in Unicode scalar values. Typed text that is not UTF-8 is refused by `section_text_is_utf8` before this is asked, so the count is exact; this answers `true` for it as well.
fn cursor_is_past_typed(cursor: u16, typed: &[u8]) -> bool {
    match core::str::from_utf8(typed) {
        Ok(text) => cursor as usize > text.chars().count(),
        Err(_) => true,
    }
}

/// Whether a transcript update is refused: whether any of its messages is.
pub fn transcript_is_refused(update: &Transcript) -> bool {
    let messages = &update.messages;
    let mut index = 0;
    while index < messages.len() {
        if message_is_refused(&messages[index]) {
            return true;
        }
        index += 1;
    }
    false
}

/// Whether one transcript message is refused (lines 693 to 756 for the offers, 983 to 1060 for the approval card): a string that is not UTF-8 (`crate::pure::conversation_text::message_text_is_utf8`); message id 0 on bodies 0x0B to 0x0F (lines 704, 711 and 724); an all-zero folder recovery offer (line 714); a source link with an all-zero offer, an empty label, or an all-zero retained-output offer (lines 727, 730 and 741); an approval card `approval_is_refused` refuses. The retained-output offer of bodies 0x0B and 0x0C may be all zero (line 707).
pub fn message_is_refused(message: &TranscriptMessage) -> bool {
    !message_text_is_utf8(message) || message_value_is_refused(message)
}

fn message_value_is_refused(message: &TranscriptMessage) -> bool {
    match &message.body {
        MessageBody::User { .. }
        | MessageBody::Assistant { .. }
        | MessageBody::Thinking { .. }
        | MessageBody::ToolCall(_)
        | MessageBody::System { .. }
        | MessageBody::Usage(_)
        | MessageBody::StyledAssistant { .. }
        | MessageBody::StyledToolCall(_)
        | MessageBody::AssistantMarkdown { .. } => false,
        MessageBody::ApprovalToolCall(card) => approval_is_refused(card),
        MessageBody::ToolCallWithRetainedOutput { .. }
        | MessageBody::StyledToolCallWithRetainedOutput { .. } => message.id == 0,
        MessageBody::ToolCallWithFolderRecovery {
            folder_recovery_offer,
            ..
        } => message.id == 0 || is_zero(folder_recovery_offer),
        MessageBody::ToolCallWithSource { source, .. }
        | MessageBody::StyledToolCallWithSource { source, .. } => {
            message.id == 0 || source_is_refused(source)
        }
    }
}

fn is_zero(offer: &Offer) -> bool {
    let mut index = 0;
    while index < offer.len() {
        if offer[index] != 0 {
            return false;
        }
        index += 1;
    }
    true
}

fn source_is_refused(source: &SourceLink) -> bool {
    let retained_is_zero = match &source.retained_output_offer {
        Some(offer) => is_zero(offer),
        None => false,
    };
    is_zero(&source.offer) || source.label.is_empty() || retained_is_zero
}

/// An approval card with an empty tool call id, session id or request id (line 991), or an action `action_is_refused` refuses. Its `status` byte is never looked at.
fn approval_is_refused(card: &ApprovalCard) -> bool {
    card.tool_call_id.is_empty()
        || card.session_id.is_empty()
        || card.request_id.is_empty()
        || any_action_refused(&card.actions)
}

/// An action with an empty key (line 1037) or decision 0 (lines 1050 to 1058).
fn any_action_refused(actions: &[ApprovalAction]) -> bool {
    let mut index = 0;
    while index < actions.len() {
        if actions[index].key.is_empty()
            || actions[index].decision == AgentApprovalDecision::Unknown
        {
            return true;
        }
        index += 1;
    }
    false
}
