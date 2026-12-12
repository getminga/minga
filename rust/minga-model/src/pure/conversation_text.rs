//! The UTF-8 rule for the agent conversation: which strings must be UTF-8 for their command to be accepted, and which become empty when they are not.
//!
//! The split is the macOS decoder's (`macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolDecoder+Agent.swift`), which reads most conversation strings with `readRequiredUTF8`, `readString16` or `readRequiredString16`, all of which throw `.malformed` on bytes that are not UTF-8 (`ProtocolDecoder+BinaryHelpers.swift` lines 34 to 38 and 61 to 68). A command that throws is a frame that did not decode, so `crate::pure::refusal` refuses it and the frame is answered with `decode_failure`.
//!
//! - **Required, in a transcript update (0x86 and 0xB0):** every string of every message body (lines 572, 598, 607, 675 to 677, 716 to 717, 729, 763 to 799, 806 to 934 and 986 to 1040).
//! - **Required, in a chat (0x78):** the question card's strings (lines 144 to 182), the stop, queue and continue targets' ids (lines 196 and 197, 210 and 211, 239 and 240), the composer hints (lines 229 and 230) and the lifecycle's strings (lines 250 to 258). They are checked whether the chat is visible or not, because macOS checks them while it decodes.
//! - **Empty when not UTF-8, in a chat:** the model (line 56), the prompt (line 61), the thinking level (line 74) and every completion field including `group` (lines 95 and 118), which macOS reads with `decodeUTF8(..) ?? ""`; and the conversation title (0x12), the context usage label and detail (0x13), the pending model change (0x14), the thinking options' levels and labels (0x15) and the model pill (0x17), which macOS reads with the generated `decodeString16Window`, which also falls back to `""` (`ProtocolSemanticDecode.generated.swift` line 70, reached from `ProtocolDecoder+Agent.swift` lines 294 to 322). `crate::pure::chat::chat_of` applies these. The pending approval banner (0x04) is read leniently too (lines 129 and 133), and the model drops it.
//!
//! Checked text is kept exactly as sent, a leading byte order mark included, so held conversation text is always valid UTF-8 and is still the bytes the BEAM wrote.

use minga_wire::generated::messages::ComposerHint;
use minga_wire::hand::agent_conversation::{
    ApprovalAction, ApprovalCard, MarkdownBlock, MarkdownContent, MessageBody, SourceLink,
    StyledLine, StyledRun, StyledToolCall, ToolCall, ToolCallFooter, ToolCallHeader,
    TranscriptMessage,
};
use minga_wire::hand::gui_agent_chat::{
    AgentChatSection, ChatLifecycle, QuestionCard, QuestionOption, QuestionStep,
};

use super::text::checked_text;

/// Whether `bytes` are UTF-8.
pub fn is_utf8(bytes: &[u8]) -> bool {
    match checked_text(bytes) {
        Some(_) => true,
        None => false,
    }
}

/// `bytes` as sent when they are UTF-8, and empty when they are not: the lenient chat fields.
pub fn utf8_or_empty(bytes: &[u8]) -> Vec<u8> {
    if is_utf8(bytes) {
        bytes.to_vec()
    } else {
        Vec::new()
    }
}

/// Whether every string of a transcript message is UTF-8.
pub fn message_text_is_utf8(message: &TranscriptMessage) -> bool {
    match &message.body {
        MessageBody::User { text }
        | MessageBody::Assistant { text }
        | MessageBody::Thinking { text, .. }
        | MessageBody::System { text, .. }
        | MessageBody::UserSentNow { text } => is_utf8(text),
        MessageBody::ToolCall(call) => tool_call_is_utf8(call),
        MessageBody::Usage(_) => true,
        MessageBody::StyledAssistant { lines } => styled_lines_are_utf8(lines),
        MessageBody::StyledToolCall(call) => styled_tool_call_is_utf8(call),
        MessageBody::ApprovalToolCall(card) => approval_is_utf8(card),
        MessageBody::AssistantMarkdown { blocks } => blocks_are_utf8(blocks),
        MessageBody::ToolCallWithRetainedOutput { call, .. } => tool_call_is_utf8(call),
        MessageBody::StyledToolCallWithRetainedOutput { call, .. } => {
            styled_tool_call_is_utf8(call)
        }
        MessageBody::ToolCallWithFolderRecovery {
            action_label,
            key_hint,
            call,
            ..
        } => is_utf8(action_label) && is_utf8(key_hint) && tool_call_is_utf8(call),
        MessageBody::ToolCallWithSource { source, call } => {
            source_is_utf8(source) && tool_call_is_utf8(call)
        }
        MessageBody::StyledToolCallWithSource { source, call } => {
            source_is_utf8(source) && styled_tool_call_is_utf8(call)
        }
    }
}

fn source_is_utf8(source: &SourceLink) -> bool {
    is_utf8(&source.label)
}

fn tool_call_is_utf8(call: &ToolCall) -> bool {
    header_is_utf8(&call.header) && is_utf8(&call.result) && footer_is_utf8(&call.footer)
}

fn styled_tool_call_is_utf8(call: &StyledToolCall) -> bool {
    header_is_utf8(&call.header)
        && styled_lines_are_utf8(&call.lines)
        && footer_is_utf8(&call.footer)
}

fn header_is_utf8(header: &ToolCallHeader) -> bool {
    is_utf8(&header.name) && is_utf8(&header.summary) && is_utf8(&header.step)
}

fn footer_is_utf8(footer: &ToolCallFooter) -> bool {
    lines_are_utf8(&footer.preview_lines)
}

fn lines_are_utf8(lines: &[Vec<u8>]) -> bool {
    let mut index = 0;
    while index < lines.len() {
        if !is_utf8(&lines[index]) {
            return false;
        }
        index += 1;
    }
    true
}

fn styled_lines_are_utf8(lines: &[StyledLine]) -> bool {
    let mut index = 0;
    while index < lines.len() {
        if !runs_are_utf8(&lines[index].runs) {
            return false;
        }
        index += 1;
    }
    true
}

fn runs_are_utf8(runs: &[StyledRun]) -> bool {
    let mut index = 0;
    while index < runs.len() {
        if !run_is_utf8(&runs[index]) {
            return false;
        }
        index += 1;
    }
    true
}

fn run_is_utf8(run: &StyledRun) -> bool {
    let url = match &run.url {
        Some(url) => is_utf8(url),
        None => true,
    };
    is_utf8(&run.text) && url
}

fn blocks_are_utf8(blocks: &[MarkdownBlock]) -> bool {
    let mut index = 0;
    while index < blocks.len() {
        if !block_is_utf8(&blocks[index].content) {
            return false;
        }
        index += 1;
    }
    true
}

fn block_is_utf8(content: &MarkdownContent) -> bool {
    match content {
        MarkdownContent::Paragraph { lines }
        | MarkdownContent::Heading { lines, .. }
        | MarkdownContent::ListItem { lines, .. }
        | MarkdownContent::Blockquote { lines } => styled_lines_are_utf8(lines),
        MarkdownContent::Rule | MarkdownContent::Spacer { .. } => true,
        MarkdownContent::CodeBlock {
            language,
            label,
            target_path,
            lines,
            ..
        } => {
            is_utf8(language)
                && is_utf8(label)
                && is_utf8(target_path)
                && styled_lines_are_utf8(lines)
        }
    }
}

fn approval_is_utf8(card: &ApprovalCard) -> bool {
    is_utf8(&card.name)
        && is_utf8(&card.summary)
        && is_utf8(&card.tool_call_id)
        && is_utf8(&card.session_id)
        && is_utf8(&card.request_id)
        && lines_are_utf8(&card.preview_lines)
        && lines_are_utf8(&card.access_lines)
        && is_utf8(&card.rule_text)
        && actions_are_utf8(&card.actions)
        && is_utf8(&card.key_hint_keys)
        && is_utf8(&card.key_hint_action)
}

fn actions_are_utf8(actions: &[ApprovalAction]) -> bool {
    let mut index = 0;
    while index < actions.len() {
        if !is_utf8(&actions[index].key) || !is_utf8(&actions[index].label) {
            return false;
        }
        index += 1;
    }
    true
}

/// Whether every string of a chat section that macOS requires to be UTF-8 is. The lenient sections (the model, the prompt, the pending banner, the completion, the thinking level, the title, the context usage, the pending model change, the thinking options and the model pill) and the stringless sections always pass here.
pub fn section_text_is_utf8(section: &AgentChatSection) -> bool {
    match section {
        AgentChatSection::PendingQuestion(question) => question_is_utf8(question),
        AgentChatSection::StopTarget(target) => {
            is_utf8(&target.session_id) && is_utf8(&target.request_id)
        }
        AgentChatSection::QueueTarget(target) => {
            is_utf8(&target.session_id) && is_utf8(&target.request_id)
        }
        AgentChatSection::ContinueTarget(target) => {
            is_utf8(&target.session_id) && is_utf8(&target.request_id)
        }
        AgentChatSection::Lifecycle(lifecycle) => lifecycle_is_utf8(lifecycle),
        AgentChatSection::ComposerHints(hints) => hints_are_utf8(&hints.hints),
        _ => true,
    }
}

fn question_is_utf8(question: &QuestionCard) -> bool {
    steps_are_utf8(&question.steps)
        && is_utf8(&question.prompt)
        && options_are_utf8(&question.options)
        && is_utf8(&question.typed)
        && is_utf8(&question.submit_label)
        && is_utf8(&question.queue_note)
}

fn steps_are_utf8(steps: &[QuestionStep]) -> bool {
    let mut index = 0;
    while index < steps.len() {
        if !is_utf8(&steps[index].header) {
            return false;
        }
        index += 1;
    }
    true
}

fn options_are_utf8(options: &[QuestionOption]) -> bool {
    let mut index = 0;
    while index < options.len() {
        if !is_utf8(&options[index].label) || !is_utf8(&options[index].description) {
            return false;
        }
        index += 1;
    }
    true
}

fn lifecycle_is_utf8(lifecycle: &ChatLifecycle) -> bool {
    is_utf8(&lifecycle.reason)
        && is_utf8(&lifecycle.action_label)
        && is_utf8(&lifecycle.key_hint)
        && is_utf8(&lifecycle.headline)
        && is_utf8(&lifecycle.note)
}

fn hints_are_utf8(hints: &[ComposerHint]) -> bool {
    let mut index = 0;
    while index < hints.len() {
        if !is_utf8(&hints[index].keys) || !is_utf8(&hints[index].action) {
            return false;
        }
        index += 1;
    }
    true
}
