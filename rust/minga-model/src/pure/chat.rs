//! The agent chat chrome one `gui_agent_chat` (0x78) describes, read into a `Chat`.
//!
//! The rule is the reference model's (`rust/reference/src/conversation.rs`, `chat_of`), which follows macOS: the command is the whole chat (`macos/Sources/Renderer/PreparedFrameTransaction.swift` lines 621 to 629 and 1045 to 1052), an absent section takes its default (`macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolDecoder+Agent.swift` lines 12 to 38), and the sections are read in wire order, each assigning as it goes (lines 40 to 300).

use minga_wire::generated::messages::{
    ComposerHint, GuiAgentChatContextUsage, GuiAgentChatContinueTarget,
    GuiAgentChatDraftAttachments, GuiAgentChatQueueTarget, ThinkingOption,
};
use minga_wire::hand::gui_agent_chat::{
    AgentChatSection, ChatLifecycle, ChatPrompt, CompletionCandidate, CompletionList, GuiAgentChat,
    PromptCompletion, QuestionCard, StopTarget,
};

use super::conversation_text::utf8_or_empty;

/// The agent chat chrome: what the last applied `gui_agent_chat` said, one field per section, with the value an absent section takes.
///
/// `Chat::default()` is a hidden chat, and every hidden chat is exactly that value: macOS keeps some fields of a chat it hides, but nothing reads them while it is hidden and the next visible chat sets them all (`macos/Sources/Renderer/CommandDispatcher.swift` lines 1356 to 1358, `macos/Sources/Views/Agent/AgentChatState.swift` lines 1121 to 1137). **Every string here is valid UTF-8**, held as the bytes sent (a leading byte order mark included), so `std::str::from_utf8` on any of them cannot fail. Strings macOS requires to be UTF-8 refuse their frame when they are not (`crate::pure::refusal`); the model, prompt, thinking level, completion fields, title, context usage, pending model change, thinking options and model pill become empty instead (`crate::pure::conversation_text`). The status, mode and lifecycle bytes are held as sent, and a value the vocabulary lacks is not a fault.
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

/// One section onto `chat`. A repeated section takes its last value; `crate::pure::refusal` refuses the five that may not repeat before a chat is read. A hidden completion sets nothing, so it does not take back an earlier visible one (`ProtocolDecoder+Agent.swift` lines 78 to 103), and the pending approval banner (0x04) is read and dropped (`CommandDispatcher.swift` line 1348).
fn read_section(chat: &mut Chat, section: &AgentChatSection) {
    match section {
        AgentChatSection::Header(header) => {
            chat.visible = header.visible != 0;
            chat.status = header.status;
        }
        AgentChatSection::Model { model } => chat.model = utf8_or_empty(model),
        AgentChatSection::Prompt(prompt) => chat.prompt = prompt_of(prompt),
        AgentChatSection::Pending(_) => {}
        AgentChatSection::Completion(PromptCompletion::Visible(list)) => {
            chat.completion = Some(completion_of(list));
        }
        AgentChatSection::Completion(PromptCompletion::Hidden) => {}
        AgentChatSection::Thinking { level } => chat.thinking_level = utf8_or_empty(level),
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
        AgentChatSection::ConversationTitle(title) => chat.title = utf8_or_empty(&title.title),
        AgentChatSection::ContextUsage(usage) => {
            chat.context_usage = Some(GuiAgentChatContextUsage {
                label: utf8_or_empty(&usage.label),
                detail: utf8_or_empty(&usage.detail),
            });
        }
        AgentChatSection::PendingModelChange(change) => {
            chat.pending_model_change = utf8_or_empty(&change.label);
        }
        AgentChatSection::ThinkingOptions(options) => {
            chat.thinking_options = thinking_options_of(&options.options);
        }
        AgentChatSection::PaneLabel(label) => {
            chat.pane_label = Some(label.focused != 0);
        }
        AgentChatSection::ModelPill(pill) => {
            chat.model_pill = utf8_or_empty(&pill.label);
        }
        AgentChatSection::PaneTarget(_) => {}
    }
}

/// The prompt, with its text empty when it is not UTF-8 (`ProtocolDecoder+Agent.swift` line 61).
fn prompt_of(prompt: &ChatPrompt) -> ChatPrompt {
    ChatPrompt {
        prompt: utf8_or_empty(&prompt.prompt),
        ..prompt.clone()
    }
}

/// The thinking options, with each level and label empty when it is not UTF-8 (`ProtocolDecoder+Agent.swift` line 311, `decodeString16Window`).
fn thinking_options_of(options: &[ThinkingOption]) -> Vec<ThinkingOption> {
    let mut checked = Vec::with_capacity(options.len());
    let mut index = 0;
    while index < options.len() {
        let option = &options[index];
        checked.push(ThinkingOption {
            level: utf8_or_empty(&option.level),
            label: utf8_or_empty(&option.label),
        });
        index += 1;
    }
    checked
}

/// The completion list, with each candidate field and the note empty when it is not UTF-8 (`ProtocolDecoder+Agent.swift` lines 93, 95 and 118).
fn completion_of(list: &CompletionList) -> CompletionList {
    CompletionList {
        kind: list.kind,
        selected: list.selected,
        anchor_line: list.anchor_line,
        anchor_col: list.anchor_col,
        candidates: candidates_of(&list.candidates),
        note: utf8_or_empty(&list.note),
    }
}

fn candidates_of(candidates: &[CompletionCandidate]) -> Vec<CompletionCandidate> {
    let mut checked = Vec::with_capacity(candidates.len());
    let mut index = 0;
    while index < candidates.len() {
        let candidate = &candidates[index];
        checked.push(CompletionCandidate {
            name: utf8_or_empty(&candidate.name),
            detail: utf8_or_empty(&candidate.detail),
            id: utf8_or_empty(&candidate.id),
            tag: utf8_or_empty(&candidate.tag),
            group: utf8_or_empty(&candidate.group),
            matches: candidate.matches.clone(),
        });
        index += 1;
    }
    checked
}
