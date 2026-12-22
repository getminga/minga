//! The rules for the agent conversation: what `gui_agent_transcript` (0x86), `gui_subagent_peek_transcript` (0xB0), `gui_subagent_peek` (0xAF) and `gui_agent_chat` (0x78) do to `crate::state::Conversation`.
//!
//! Each function here is one rule, and `crate::reference` calls them while it stages a frame. The authority is `docs/GUI_PROTOCOL.md` first and the macOS frontend second; where the two differ the rule follows macOS and `README.md` says so. Every rule taken from macOS names the Swift file and line it came from, as of `5a2ad7c4f`, the commit this was written against; read them with `git show 5a2ad7c4f:<path>`. `ProtocolDecoder+Agent.swift` is `macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolDecoder+Agent.swift`, which #5953 deleted when the shared Rust core took over decoding the agent conversation, so it exists only at that commit and before.

use minga_wire::Command;
use minga_wire::generated::enums::AgentApprovalDecision;
use minga_wire::generated::messages::GuiSubagentPeek;
use minga_wire::hand::agent_conversation::{
    ApprovalCard, MessageBody, Offer, SourceLink, Transcript, TranscriptMessage, TranscriptUpdate,
};
use minga_wire::hand::gui_agent_chat::{
    AgentChatSection, ChatLifecycle, GuiAgentChat, LifecycleRemedy, PromptCompletion, QuestionCard,
};

use crate::state::{Chat, ChatExtensions, HeldTranscript, Peek};

/// What one transcript update leaves of `held`, or `None` when the update does not fit it. `None` rejects the whole frame with `transcript_desync` (reason 11).
///
/// A **full replace** always fits. It leaves a seeded transcript with the update's epoch, its `truncated` flag and its messages in order, whatever was held (`AgentChatState.swift:1044-1055`).
///
/// An **append** fits when all three of these hold, checked in this order (`AgentChatState.swift:1060-1066`):
///
/// 1. the transcript is seeded: an append before any full replace does not fit;
/// 2. the update's epoch is the held epoch;
/// 3. the transcript holds at least `trim_front + base_count` messages. The sum is taken without wrapping, so two large counts do not fit.
///
/// An append that fits is applied in this order (`AgentChatState.swift:407-425`, `docs/GUI_PROTOCOL.md` "0x86"): drop the first `trim_front` messages; of what remains keep the first `base_count`; drop everything after them; then add the update's messages at the end, in order. The epoch is kept and the `truncated` flag is the update's.
///
/// So the streaming patch is not a search by id. The BEAM patches the last message by sending a `base_count` that stops before it and the message again, and it sends every message after `base_count` again with it. An append with no messages and a `base_count` below the remainder cuts the transcript short. A message whose id is already among the kept ones is added all the same, and the transcript then holds that id twice: the macOS store is positional and never looks at ids, and the BEAM never sends this.
pub fn apply_transcript(held: &HeldTranscript, update: &Transcript) -> Option<HeldTranscript> {
    match update.update {
        TranscriptUpdate::FullReplace => Some(HeldTranscript {
            seeded: true,
            epoch: update.epoch,
            truncated: update.truncated,
            messages: update.messages.clone(),
        }),
        TranscriptUpdate::Append {
            trim_front,
            base_count,
        } => {
            if !held.seeded || update.epoch != held.epoch {
                return None;
            }
            let trim = u64::from(trim_front);
            let keep = u64::from(base_count);
            if (held.messages.len() as u64) < trim + keep {
                return None;
            }
            let start = trim as usize;
            let end = start + keep as usize;
            let mut messages: Vec<TranscriptMessage> = held.messages[start..end].to_vec();
            messages.extend(update.messages.iter().cloned());
            Some(HeldTranscript {
                seeded: true,
                epoch: held.epoch,
                truncated: update.truncated,
                messages,
            })
        }
    }
}

/// The token of the pane a `gui_subagent_peek` (0xAF) opens, or `None` when it opens none. The reference reads nothing else from the command.
pub fn peek_token(command: &GuiSubagentPeek) -> Option<Vec<u8>> {
    command.panes.first().map(|pane| pane.token.clone())
}

/// What a `gui_subagent_peek` (0xAF) leaves of the peek (`PreparedFrameTransaction.swift:645-654`).
///
/// A command with the token of the open pane keeps the pane's transcript. Any other command drops it: a pane with another token is another child and starts with a transcript that is not seeded, and a command with no pane closes the peek.
pub fn apply_peek(held: &Option<Peek>, command: &GuiSubagentPeek) -> Option<Peek> {
    let token = peek_token(command)?;
    match held {
        Some(peek) if peek.token == token => Some(peek.clone()),
        _ => Some(Peek {
            token,
            transcript: HeldTranscript::default(),
        }),
    }
}

/// What a `gui_subagent_peek_transcript` (0xB0) leaves of the peek, or `None` when it does not fit, which rejects the frame with `transcript_desync`.
///
/// With no pane open no update fits, a full replace included (`PreparedFrameTransaction.swift:656-660`). With a pane open the update is applied to the pane's transcript by `apply_transcript`, so the first update for a new child must be a full replace (`docs/GUI_PROTOCOL.md` "0xB0").
pub fn apply_peek_transcript(held: &Option<Peek>, update: &Transcript) -> Option<Peek> {
    let peek = held.as_ref()?;
    let transcript = apply_transcript(&peek.transcript, update)?;
    Some(Peek {
        token: peek.token.clone(),
        transcript,
    })
}

/// The chat one `gui_agent_chat` (0x78) describes. The command is the whole chat: nothing of the chat held before it survives.
///
/// The sections are read in wire order onto `Chat::default()` (`ProtocolDecoder+Agent.swift:12-38` at `5a2ad7c4f` for the values an absent section takes, and `:40-300` for the loop):
///
/// - **An absent section** leaves its default. A command with no header is therefore hidden.
/// - **A repeated section** takes its last value, for sections 0x01, 0x02, 0x03, 0x08, 0x09, 0x0A, 0x0F, 0x10, 0x12, 0x13, 0x14, 0x15, 0x16 and 0x17. Sections 0x0B, 0x0C, 0x0D, 0x0E and 0x11 may not repeat (`chat_is_refused`), so here they are read once.
/// - **The completion (0x07)** takes the last visible one. A hidden completion sets nothing, so it does not take back a visible one earlier in the same command (`ProtocolDecoder+Agent.swift:78-103` at `5a2ad7c4f`).
/// - **The pending approval banner (0x04)** is read and dropped (`CommandDispatcher.swift:1348`, where both of its values are bound to `_`).
/// - **The header's `visible`** is any byte that is not 0 (`ProtocolDecoder+Agent.swift:50` at `5a2ad7c4f`).
///
/// A chat that is not visible is `Chat::default()`, whatever else the command carried (`CommandDispatcher.swift:1356-1358`, `AgentChatState.swift:1121-1137`). macOS leaves the status, model, thinking level, prompt and completion of a hidden chat as they were; nothing reads them while the chat is hidden and the next visible chat sets all of them, so the neutral form holds the defaults.
pub fn chat_of(command: &GuiAgentChat) -> Chat {
    let mut chat = Chat::default();
    for section in &command.sections {
        match section {
            AgentChatSection::Header(header) => {
                chat.visible = header.visible != 0;
                chat.status = header.status;
            }
            AgentChatSection::Model { model } => chat.model = model.clone(),
            AgentChatSection::Prompt(prompt) => chat.prompt = prompt.clone(),
            AgentChatSection::Pending(_) => {}
            AgentChatSection::Completion(PromptCompletion::Visible(list)) => {
                chat.completion = Some(list.clone());
            }
            AgentChatSection::Completion(PromptCompletion::Hidden) => {}
            AgentChatSection::Thinking { level } => chat.thinking_level = level.clone(),
            AgentChatSection::InputFocused(focused) => chat.input_focused = *focused,
            AgentChatSection::DraftAttachments(draft) => chat.draft_attachments = draft.clone(),
            AgentChatSection::PendingQuestion(question) => chat.question = Some(question.clone()),
            AgentChatSection::StopTarget(target) => chat.stop_target = Some(target.clone()),
            AgentChatSection::PromptPresentation(presentation) => {
                chat.prompt_presentation = presentation.generation;
            }
            AgentChatSection::QueueTarget(target) => chat.queue_target = Some(target.clone()),
            AgentChatSection::Lifecycle(lifecycle) => chat.lifecycle = Some(lifecycle.clone()),
            AgentChatSection::ComposerHints(hints) => chat.composer_hints = hints.hints.clone(),
            AgentChatSection::ContinueTarget(target) => chat.continue_target = Some(target.clone()),
            AgentChatSection::ConversationTitle(title) => chat.title = title.title.clone(),
            AgentChatSection::ContextUsage(usage) => chat.context_usage = Some(usage.clone()),
            AgentChatSection::PendingModelChange(_)
            | AgentChatSection::ThinkingOptions(_)
            | AgentChatSection::PaneLabel(_)
            | AgentChatSection::ModelPill(_) => {}
            #[allow(unreachable_patterns)]
            _ => {}
        }
    }
    if chat.visible { chat } else { Chat::default() }
}

/// The Protocol 100 to 109 chat sections (`0x14` to `0x17`) one `gui_agent_chat` (0x78) describes.
///
/// Follows the same rules as `chat_of`: an absent section takes its default, a repeated section takes its last value, and a hidden chat returns `ChatExtensions::default()`.
pub fn chat_extensions_of(command: &GuiAgentChat) -> ChatExtensions {
    let mut visible = false;
    let mut ext = ChatExtensions::default();
    for section in &command.sections {
        match section {
            AgentChatSection::Header(header) => visible = header.visible != 0,
            AgentChatSection::PendingModelChange(change) => {
                ext.pending_model_change = change.label.clone();
            }
            AgentChatSection::ThinkingOptions(options) => {
                ext.thinking_options = options.options.clone();
            }
            AgentChatSection::PaneLabel(label) => {
                ext.pane_label = Some(label.focused != 0);
            }
            AgentChatSection::ModelPill(pill) => {
                ext.model_pill = pill.label.clone();
            }
            _ => {}
        }
    }
    if visible {
        ext
    } else {
        ChatExtensions::default()
    }
}

/// Whether a command is an agent conversation command the macOS decoder refuses although the wire crate decodes it. A frame that carries one is treated as a frame that did not decode: it is rejected with `decode_failure` (`CommandDispatcher.swift:984` and `:996`), whatever else it holds.
///
/// Only `gui_agent_chat`, `gui_agent_transcript` and `gui_subagent_peek_transcript` are looked at.
pub fn is_refused(command: &Command) -> bool {
    match command {
        Command::GuiAgentChat(chat) => chat_is_refused(chat),
        Command::GuiAgentTranscript(update) => transcript_is_refused(update),
        Command::GuiSubagentPeekTranscript(update) => transcript_is_refused(update),
        _ => false,
    }
}

/// Whether the macOS decoder refuses a `gui_agent_chat`. A command with no sections is a hidden chat and is never refused. Otherwise every section is checked, visible chat or not:
///
/// - a second question card (0x0B), stop target (0x0C), prompt presentation (0x0D), queue target (0x0E) or continue target (0x11) in one command (`ProtocolDecoder+Agent.swift:130` at `5a2ad7c4f`, `:198`, `:204`, `:212`, `:241`). A repeated one of these could name two targets for one control, so none is granted;
/// - a question card `question_is_refused` refuses;
/// - a stop target or a continue target with an empty session id or request id (`:198`, `:241`);
/// - a queue target with an empty session id or request id, or sequence 0 (`:212-216`);
/// - a lifecycle whose remedy is retry or set up provider and whose action label is empty (`:264-265`).
///
/// A prompt presentation may carry 0, which is the same as none (`:204-205`, `:302`).
pub fn chat_is_refused(command: &GuiAgentChat) -> bool {
    let mut seen_once: Vec<u8> = Vec::new();
    for section in &command.sections {
        let id = section.id();
        if matches!(id, 0x0B | 0x0C | 0x0D | 0x0E | 0x11) {
            if seen_once.contains(&id) {
                return true;
            }
            seen_once.push(id);
        }
        let refused = match section {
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
        };
        if refused {
            return true;
        }
    }
    false
}

fn lifecycle_is_refused(lifecycle: &ChatLifecycle) -> bool {
    lifecycle.remedy != LifecycleRemedy::None && lifecycle.action_label.is_empty()
}

/// Whether the macOS decoder refuses a question card (`ProtocolDecoder+Agent.swift:130-187` at `5a2ad7c4f`, and `docs/GUI_PROTOCOL.md`, "Question card section 0x0B"). Lengths are in UTF-8 bytes.
///
/// - The offer is 0.
/// - There are no steps or more than four, `step` is past the step count, or a card of one step names a step other than 0.
/// - A step header is longer than 64 bytes, the prompt longer than 4,096, the typed answer longer than 4,096, the submit label or the queue note longer than 128.
/// - There are more than eight options, an option has an empty label or one longer than 256 bytes, or a description longer than 4,096.
/// - `highlight` is past the option count.
/// - The card is editing while it is not focused, or while `highlight` is not the typed answer (the option count).
/// - The cursor is past the end of the typed answer, counted in Unicode scalar values.
pub fn question_is_refused(question: &QuestionCard) -> bool {
    let steps = question.steps.len();
    let options = question.options.len();
    let highlight = usize::from(question.highlight);
    let typed_scalars = String::from_utf8_lossy(&question.typed).chars().count();
    question.offer == 0
        || !(1..=4).contains(&steps)
        || usize::from(question.step) > steps
        || (steps == 1 && question.step != 0)
        || question.steps.iter().any(|step| step.header.len() > 64)
        || question.prompt.len() > 4096
        || options > 8
        || question.options.iter().any(|option| {
            option.label.is_empty() || option.label.len() > 256 || option.description.len() > 4096
        })
        || highlight > options
        || question.typed.len() > 4096
        || (question.editing && !(question.focused && highlight == options))
        || usize::from(question.cursor) > typed_scalars
        || question.submit_label.len() > 128
        || question.queue_note.len() > 128
}

/// Whether the macOS decoder refuses a transcript update: whether any of its messages is one `message_is_refused` refuses.
pub fn transcript_is_refused(update: &Transcript) -> bool {
    update.messages.iter().any(message_is_refused)
}

/// Whether the macOS decoder refuses one transcript message (`ProtocolDecoder+Agent.swift:693-756` at `5a2ad7c4f` for the offers and `:983-1060` for the approval card).
///
/// - Bodies 0x0B to 0x0F carry an offer the frontend echoes with the message id, so their message id must not be 0 (`:704`, `:711`, `:724`).
/// - The folder recovery offer of body 0x0D must not be all zero (`:714`).
/// - The source link of bodies 0x0E and 0x0F must have an offer that is not all zero, a label that is not empty, and, when it carries a retained-output offer, one that is not all zero (`:727`, `:730`, `:741`).
/// - An approval card (0x09) must have a tool call id, a session id and a request id that are not empty (`:991`), and every action must have a key that is not empty (`:1037`) and a decision other than 0 (`:1050-1058`).
///
/// Two bytes are never a reason to refuse, because macOS refuses neither. A tool call's `state` may be any byte: macOS keeps it and draws a state it does not know as working (`ProtocolDecoder+Agent.swift:791` at `5a2ad7c4f`, `AgentToolCallCard.swift:42`). An approval card's `status` may be any byte: macOS skips it (`ProtocolDecoder+Agent.swift:985` at `5a2ad7c4f`, which starts reading after it). Both are held as sent.
///
/// The retained-output offer of bodies 0x0B and 0x0C may be all zero: macOS does not check it (`:707`).
pub fn message_is_refused(message: &TranscriptMessage) -> bool {
    match &message.body {
        MessageBody::User { .. }
        | MessageBody::Assistant { .. }
        | MessageBody::Thinking { .. }
        | MessageBody::ToolCall(_)
        | MessageBody::System { .. }
        | MessageBody::Usage(_)
        | MessageBody::StyledAssistant { .. }
        | MessageBody::StyledToolCall(_)
        | MessageBody::AssistantMarkdown { .. }
        | MessageBody::UserSentNow { .. } => false,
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
    offer.iter().all(|byte| *byte == 0)
}

fn source_is_refused(source: &SourceLink) -> bool {
    is_zero(&source.offer)
        || source.label.is_empty()
        || source.retained_output_offer.as_ref().is_some_and(is_zero)
}

fn approval_is_refused(card: &ApprovalCard) -> bool {
    card.tool_call_id.is_empty()
        || card.session_id.is_empty()
        || card.request_id.is_empty()
        || card.actions.iter().any(|action| {
            action.key.is_empty() || action.decision == AgentApprovalDecision::Unknown
        })
}
