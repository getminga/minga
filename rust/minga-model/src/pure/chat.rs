//! The agent chat chrome one `gui_agent_chat` (0x78) describes, read into a `Chat`.
//!
//! The rule is the reference model's (`rust/reference/src/conversation.rs`, `chat_of`), which follows what the macOS app did before it read the chat from this core: the command is the whole chat, an absent section takes its default, and the sections are read in wire order, each assigning as it goes.

use minga_wire::generated::messages::{
    ComposerHint, DraftAttachmentItem, GuiAgentChatContextUsage, GuiAgentChatContinueTarget,
    GuiAgentChatDraftAttachments, GuiAgentChatModelRouting, GuiAgentChatQueueTarget,
    GuiAgentChatSendErrorRecovery, GuiAgentChatWorkingFolder, ThinkingOption,
};
use minga_wire::hand::gui_agent_chat::{
    AgentChatSection, ChatLifecycle, ChatPrompt, CompletionList, GuiAgentChat, PromptCompletion,
    QuestionCard, StopTarget,
};

/// The agent chat chrome: what the last applied `gui_agent_chat` said, one field per section, with the value an absent section takes.
///
/// `Chat::default()` is a hidden chat, and every hidden chat is exactly that value: macOS keeps some fields of a chat it hides, but nothing reads them while it is hidden and the next visible chat sets them all (`macos/Sources/Renderer/CommandDispatcher.swift` lines 1356 to 1358, `macos/Sources/Views/Agent/AgentChatState.swift` lines 1121 to 1137). Every string is held as the bytes sent (a leading byte order mark included), as the reference holds it. Strings macOS requires to be UTF-8 refuse their frame when they are not (`crate::pure::refusal`), so those are valid UTF-8. The rest (the model, prompt, thinking level, completion fields, title, context usage, pending model change, thinking options, model pill and stop key hint) may not be: a refused frame is answered with a keyframe carrying the same bytes, so the model never refuses them, and each frontend decides how to read them (display text shows each invalid sequence as U+FFFD). The status, mode and lifecycle bytes are held as sent, and a value the vocabulary lacks is not a fault.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Chat {
    /// Section 0x01, `visible` not 0. Absent: hidden.
    pub visible: bool,
    /// Section 0x01, the agent status byte. Absent: 0.
    pub status: u8,
    /// Section 0x02. Absent: empty.
    pub model: Vec<u8>,
    /// Section 0x08. Absent: empty.
    pub thinking_level: Vec<u8>,
    /// Section 0x03. Absent: an empty prompt of one line and one visible row, the cursor at 0, 0, mode 0.
    pub prompt: ChatPrompt,
    /// Section 0x09. Absent: false.
    pub input_focused: bool,
    /// The last visible section 0x07. Absent or hidden: `None`.
    pub completion: Option<CompletionList>,
    /// Section 0x0A. Absent: no attachments and offer 0.
    pub draft_attachments: GuiAgentChatDraftAttachments,
    /// Section 0x0B. Absent: `None`.
    pub question: Option<QuestionCard>,
    /// Section 0x0C. Absent: `None`.
    pub stop_target: Option<StopTarget>,
    /// Section 0x0D, the generation as sent. Absent: 0, which a section that carries 0 also means.
    pub prompt_presentation: u64,
    /// Section 0x0E. Absent: `None`.
    pub queue_target: Option<GuiAgentChatQueueTarget>,
    /// Section 0x0F. Absent: `None`, a live conversation.
    pub lifecycle: Option<ChatLifecycle>,
    /// Section 0x10. Absent: none.
    pub composer_hints: Vec<ComposerHint>,
    /// Section 0x11. Absent: `None`.
    pub continue_target: Option<GuiAgentChatContinueTarget>,
    /// Section 0x12. Absent: empty.
    pub title: Vec<u8>,
    /// Section 0x13. Absent: `None`.
    pub context_usage: Option<GuiAgentChatContextUsage>,
    /// Section 0x14. Absent: empty.
    pub pending_model_change: Vec<u8>,
    /// Section 0x15. Absent: none.
    pub thinking_options: Vec<ThinkingOption>,
    /// Section 0x16: `None` when absent, `Some(true)` when focused (`focused != 0`), `Some(false)` when unfocused (`focused == 0`).
    pub pane_label: Option<bool>,
    /// Section 0x17. Absent: empty.
    pub model_pill: Vec<u8>,
    /// The last section 0x1A's key, held as sent: the Stop shortcut the current keyboard scope advertises. Absent or empty: none. It names a shortcut only while `stop_target` is set (`docs/GUI_PROTOCOL.md` 0xB9: draw it only when the conversation has an active Stop target and the scope advertises it).
    pub stop_key_hint: Vec<u8>,
    /// The last section 0x19's clock anchor: the Unix milliseconds the live conversation split's elapsed time counts from. Absent or zero: none.
    pub session_started_at_unix_ms: u64,
    /// The last section 0x19's Review shortcut, held as sent. Absent or empty: no shortcut reaches Review.
    pub reply_review_key: Vec<u8>,
    /// Section 0x1B: stable entry id holding transcript keyboard focus (0 for none).
    pub focused_entry_id: u32,
    /// Section 0x1B: focused fenced code block index, decoded from wire two's-complement `u32` (-1 for whole entry/rail).
    pub focused_block_index: i32,
    /// Section 0x1B: entry id of the activity rail targeted by the one-shot toggle signal (0 for none).
    pub rail_toggle_entry_id: u32,
    /// Section 0x1B: monotonically increasing generation for the one-shot rail toggle signal (0 for none).
    pub rail_toggle_gen: u32,
    /// Section 0x1B: one-shot transcript scroll command (0 none, 1 page_down, 2 page_up, 3 bottom, 4 top).
    pub scroll_cmd: u8,
    /// Section 0x1B: monotonically increasing generation for the one-shot transcript scroll command (0 for none).
    pub scroll_gen: u32,
    /// Section 0x1C: persistent working-folder and remote-host attribution for the open chat's composer badge. Absent: `None`.
    pub working_folder: Option<GuiAgentChatWorkingFolder>,
    /// Section 0x1D: optional inline recovery action attached to a `gui_agent_transcript` error row (`0x05`, `level = 1`). Absent: `None`.
    pub send_error_recovery: Option<GuiAgentChatSendErrorRecovery>,
    /// Section 0x1E: whether an in-flight stop request for the displayed active turn is awaiting settlement. Absent: `false`.
    pub stopping: bool,
    /// Section 0x1F: secret-free active model route, credential profile, capabilities, context pressure, and session details hint. Absent: `None`.
    pub model_routing: Option<GuiAgentChatModelRouting>,
    /// Section 0x20: retained draft text snapshots shown as chips with filename and Remove action. Absent: empty.
    pub draft_attachment_items: Vec<DraftAttachmentItem>,
}

impl Default for Chat {
    fn default() -> Chat {
        Chat {
            visible: false,
            status: 0,
            model: Vec::new(),
            thinking_level: Vec::new(),
            prompt: ChatPrompt {
                prompt: Vec::new(),
                line_count: 1,
                cursor_line: 0,
                cursor_col: 0,
                vim_mode: 0,
                visible_rows: 1,
            },
            input_focused: false,
            completion: None,
            draft_attachments: GuiAgentChatDraftAttachments::default(),
            question: None,
            stop_target: None,
            prompt_presentation: 0,
            queue_target: None,
            lifecycle: None,
            composer_hints: Vec::new(),
            continue_target: None,
            title: Vec::new(),
            context_usage: None,
            pending_model_change: Vec::new(),
            thinking_options: Vec::new(),
            pane_label: None,
            model_pill: Vec::new(),
            stop_key_hint: Vec::new(),
            session_started_at_unix_ms: 0,
            reply_review_key: Vec::new(),
            focused_entry_id: 0,
            focused_block_index: -1,
            rail_toggle_entry_id: 0,
            rail_toggle_gen: 0,
            scroll_cmd: 0,
            scroll_gen: 0,
            working_folder: None,
            send_error_recovery: None,
            stopping: false,
            model_routing: None,
            draft_attachment_items: Vec::new(),
        }
    }
}

/// The chat `command` describes. Nothing of an earlier chat survives it. A chat whose last header says hidden, or that has no header, is `Chat::default()` whatever else it carried.
pub fn chat_of(command: &GuiAgentChat) -> Chat {
    let chat = read_sections(&command.sections);
    if chat.visible { chat } else { Chat::default() }
}

/// The sections read in order onto `Chat::default()`.
fn read_sections(sections: &[AgentChatSection]) -> Chat {
    let mut chat = Chat::default();
    let mut index = 0;
    while index < sections.len() {
        read_section(&mut chat, &sections[index]);
        index += 1;
    }
    chat
}

/// One section onto `chat`. A repeated section takes its last value; `crate::pure::refusal` refuses the five that may not repeat before a chat is read. A hidden completion sets nothing, so it does not take back an earlier visible one, and the pending approval banner (0x04) is read and dropped (`CommandDispatcher.swift` line 1348).
fn read_section(chat: &mut Chat, section: &AgentChatSection) {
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
        AgentChatSection::ContextUsage(usage) => {
            chat.context_usage = Some(usage.clone());
        }
        AgentChatSection::PendingModelChange(change) => {
            chat.pending_model_change = change.label.clone();
        }
        AgentChatSection::ThinkingOptions(options) => {
            chat.thinking_options = options.options.clone();
        }
        AgentChatSection::PaneLabel(label) => {
            chat.pane_label = Some(label.focused != 0);
        }
        AgentChatSection::ModelPill(pill) => {
            chat.model_pill = pill.label.clone();
        }
        AgentChatSection::PaneTarget(_) => {}
        AgentChatSection::ReplyChrome(reply) => {
            chat.session_started_at_unix_ms = reply.session_started_at_unix_ms;
            chat.reply_review_key = reply.review_key.clone();
        }
        AgentChatSection::StopKeyHint(hint) => chat.stop_key_hint = hint.key.clone(),
        AgentChatSection::TranscriptFocus(focus) => {
            chat.focused_entry_id = focus.focused_entry_id;
            chat.focused_block_index = focus.focused_block_index as i32;
            chat.rail_toggle_entry_id = focus.rail_toggle_entry_id;
            chat.rail_toggle_gen = focus.rail_toggle_gen;
            chat.scroll_cmd = focus.scroll_cmd;
            chat.scroll_gen = focus.scroll_gen;
        }
        AgentChatSection::WorkingFolder(folder) => {
            chat.working_folder = Some(folder.clone());
        }
        AgentChatSection::SendErrorRecovery(recovery) => {
            chat.send_error_recovery = Some(recovery.clone());
        }
        AgentChatSection::Stopping(stopping) => {
            chat.stopping = stopping.pending != 0;
        }
        AgentChatSection::ModelRouting(routing) => {
            chat.model_routing = Some(routing.clone());
        }
        AgentChatSection::DraftAttachmentItems(items) => {
            chat.draft_attachment_items = items.items.clone();
        }
    }
}
