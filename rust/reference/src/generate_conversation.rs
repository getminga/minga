//! Generates frames that carry the agent conversation: `gui_agent_chat`, `gui_agent_transcript`, `gui_subagent_peek` and `gui_subagent_peek_transcript`, valid and invalid.
//!
//! `ConversationGenerator` takes the frames `crate::generate::Generator` makes for the same seed and adds conversation commands to them, so the conversation rides frames of every kind: keyframes and deltas, frames a correct frontend applies, and frames it rejects, misses a reference for, or drops for a reason that has nothing to do with the conversation. It has its own random numbers, so the windows of a seed are the same with and without the conversation.
//!
//! Like the frame generator it plays the BEAM. It is shown the conversation a correct frontend holds and mostly sends what the BEAM would send next: a full replace when nothing is seeded, then streaming patches, new messages, front trims and truncations. Some of the time it sends what the BEAM must never send, and the reference says what a frontend answers.
//!
//! The commands are built as decoded values, because the wire crate has decoders for these messages and no encoders. Every value built here is one the decoders can produce: a run has a URL exactly when its link flag is set, and text is valid UTF-8. The real bytes of the BEAM's encoders reach a model through the corpus replay (`crate::corpus::assert_replays_conversation`).

use minga_wire::Command;
use minga_wire::generated::enums::AgentApprovalDecision;
use minga_wire::generated::messages::{
    ComposerHint, GuiAgentChatComposerHints, GuiAgentChatContextUsage, GuiAgentChatContinueTarget,
    GuiAgentChatConversationTitle, GuiAgentChatDraftAttachments, GuiAgentChatHeader,
    GuiAgentChatModelPill, GuiAgentChatPaneLabel, GuiAgentChatPendingModelChange,
    GuiAgentChatPromptPresentation, GuiAgentChatQueueTarget, GuiAgentChatThinkingOptions,
    GuiSubagentPeek, SubagentPeekPane, SubagentPeekSibling, ThinkingOption,
};
use minga_wire::hand::agent_conversation::{
    ApprovalAction, ApprovalCard, AutoApproval, MarkdownBlock, MarkdownContent, MessageBody, Offer,
    PreviewKind, RUN_FLAG_LINK, SourceLink, StyledLine, StyledRun, StyledToolCall, SystemLevel,
    ToolCall, ToolCallFooter, ToolCallHeader, ToolStatus, Transcript, TranscriptMessage,
    TranscriptUpdate, Usage,
};
use minga_wire::hand::gui_agent_chat::{
    AgentChatSection, ChatLifecycle, ChatPrompt, CompletionCandidate, CompletionList,
    CompletionTrigger, GuiAgentChat, LifecycleKind, LifecycleRemedy, PendingApproval,
    PromptCompletion, QuestionCard, QuestionOption, QuestionStep, StopTarget,
};

use crate::conversation::{apply_peek, apply_peek_transcript, apply_transcript};
use crate::frame::Frame;
use crate::generate::{Generator, Rng};
use crate::state::{Committed, Conversation, HeldTranscript};

/// The body type bytes, 0x01 to 0x10.
pub const BODY_KINDS: [u8; 16] = [
    0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x10,
];

/// The section ids a `gui_agent_chat` may carry that the wire crate decodes.
pub const SECTION_IDS: [u8; 21] = [
    0x01, 0x02, 0x03, 0x04, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x10, 0x11, 0x12,
    0x13, 0x14, 0x15, 0x16, 0x17,
];

/// The sections that may repeat in one command, where the last one counts (0x07 is the exception `crate::conversation::chat_of` describes).
pub const REPEATABLE_SECTIONS: [u8; 16] = [
    0x01, 0x02, 0x03, 0x04, 0x07, 0x08, 0x09, 0x0A, 0x0F, 0x10, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17,
];

/// The sections that may appear once in a command.
pub const ONCE_SECTIONS: [u8; 5] = [0x0B, 0x0C, 0x0D, 0x0E, 0x11];

/// Tool-call state bytes: the four the design tokens define for a step (1 working, 4 stopped, 5 failed, 6 done) and four they do not.
pub const TOOL_STATES: [u8; 8] = [1, 4, 5, 6, 0, 9, 200, 255];

/// Approval-card status bytes: 0, which is all the BEAM sends today, and three it does not send.
pub const APPROVAL_STATUSES: [u8; 6] = [0, 0, 0, 1, 7, 255];

/// How many kinds of refused message `refused_message` builds.
pub const REFUSED_MESSAGES: u64 = 10;

/// How many kinds of refused section list `refused_sections` builds.
pub const REFUSED_SECTIONS: u64 = 22;

const TEXTS: [&str; 8] = [
    "",
    "Read native.ex",
    "Running `mix test`",
    "héllo wörld",
    "日本語のテキスト",
    "a line\nand another",
    "🙂 emoji and ✓ marks",
    "Stopped while editing chrome_state.ex",
];

const PEEK_TOKENS: [&str; 3] = ["child-a", "child-b", "child-c"];

fn text(variant: u64) -> Vec<u8> {
    TEXTS[(variant % TEXTS.len() as u64) as usize]
        .as_bytes()
        .to_vec()
}

fn word(variant: u64) -> Vec<u8> {
    format!("word-{}", variant % 7).into_bytes()
}

/// An offer that is not all zero.
pub fn offer(variant: u64) -> Offer {
    let mut offer = [0u8; 16];
    offer[0] = 1;
    offer[8] = (variant >> 8) as u8;
    offer[15] = variant as u8;
    offer
}

fn styled_lines(variant: u64) -> Vec<StyledLine> {
    let mut lines = Vec::new();
    for line in 0..(variant % 3) {
        let mut runs = Vec::new();
        for run in 0..(1 + (variant + line) % 2) {
            let seed = variant + line * 3 + run;
            let mut flags = (seed % 8) as u8 & 0x07;
            if seed.is_multiple_of(5) {
                flags |= 0x10;
            }
            let url = if seed.is_multiple_of(3) {
                flags |= RUN_FLAG_LINK;
                Some(b"https://example.com/a".to_vec())
            } else {
                None
            };
            runs.push(StyledRun {
                text: text(seed),
                fg: (seed as u32 * 0x01_02_03) & 0x00FF_FFFF,
                bg: (seed as u32 * 0x03_02_01) & 0x00FF_FFFF,
                flags,
                url,
            });
        }
        lines.push(StyledLine { runs });
    }
    lines
}

fn tool_header(variant: u64) -> ToolCallHeader {
    let statuses = [
        ToolStatus::Running,
        ToolStatus::Complete,
        ToolStatus::Error,
        ToolStatus::Denied,
        ToolStatus::Cancelled,
        ToolStatus::ApprovalExpired,
    ];
    ToolCallHeader {
        status: statuses[(variant % 6) as usize],
        error: variant % 2 == 1,
        collapsed: variant % 3 == 1,
        duration_ms: (variant % 5) as u32 * 250,
        name: b"read".to_vec(),
        summary: text(variant + 1),
        state: TOOL_STATES[((variant / 2) % TOOL_STATES.len() as u64) as usize],
        step: text(variant + 2),
    }
}

fn tool_footer(variant: u64) -> ToolCallFooter {
    let approvals = [AutoApproval::No, AutoApproval::Session, AutoApproval::Turn];
    let kinds = [
        PreviewKind::Args,
        PreviewKind::Diff,
        PreviewKind::Command,
        PreviewKind::Target,
    ];
    let mut preview_lines = Vec::new();
    for line in 0..(variant % 3) {
        preview_lines.push(text(variant + line));
    }
    ToolCallFooter {
        auto_approved: approvals[(variant % 3) as usize],
        preview_kind: kinds[(variant % 4) as usize],
        preview_lines,
    }
}

fn tool_call(variant: u64) -> ToolCall {
    ToolCall {
        header: tool_header(variant),
        result: text(variant + 3),
        footer: tool_footer(variant),
    }
}

fn styled_tool_call(variant: u64) -> StyledToolCall {
    StyledToolCall {
        header: tool_header(variant),
        lines: styled_lines(variant),
        footer: tool_footer(variant),
    }
}

fn source_link(variant: u64) -> SourceLink {
    SourceLink {
        offer: offer(variant),
        label: b"chrome_state.ex".to_vec(),
        retained_output_offer: if variant.is_multiple_of(2) {
            Some(offer(variant + 1))
        } else {
            None
        },
    }
}

/// An approval card macOS accepts. Its `status` byte is taken from `APPROVAL_STATUSES`, so it is often one the BEAM never sends.
pub fn approval_card(variant: u64) -> ApprovalCard {
    ApprovalCard {
        status: APPROVAL_STATUSES[(variant % APPROVAL_STATUSES.len() as u64) as usize],
        name: b"shell".to_vec(),
        summary: b"Run `mix test`?".to_vec(),
        tool_call_id: format!("call-{variant}").into_bytes(),
        session_id: b"session-1".to_vec(),
        request_id: format!("request-{}", variant % 3).into_bytes(),
        preview_kind: PreviewKind::Command,
        preview_lines: vec![b"$ mix test".to_vec()],
        access_lines: if variant.is_multiple_of(2) {
            vec![b"Network access".to_vec()]
        } else {
            Vec::new()
        },
        rule_text: if variant.is_multiple_of(3) {
            b"`mix test` with network".to_vec()
        } else {
            Vec::new()
        },
        actions: vec![
            ApprovalAction {
                key: b"y".to_vec(),
                decision: AgentApprovalDecision::Approve,
                label: b"Approve once".to_vec(),
            },
            ApprovalAction {
                key: b"n".to_vec(),
                decision: AgentApprovalDecision::Reject,
                label: b"Deny".to_vec(),
            },
        ],
        key_hint_keys: if variant.is_multiple_of(4) {
            b"esc esc".to_vec()
        } else {
            Vec::new()
        },
        key_hint_action: if variant.is_multiple_of(4) {
            b"answer with keys".to_vec()
        } else {
            Vec::new()
        },
    }
}

fn markdown_blocks(variant: u64) -> Vec<MarkdownBlock> {
    let mut blocks = Vec::new();
    for index in 0..(1 + variant % 3) {
        let seed = variant + index;
        let content = match seed % 7 {
            0 => MarkdownContent::Paragraph {
                lines: styled_lines(seed + 1),
            },
            1 => MarkdownContent::Heading {
                level: 1 + (seed % 3) as u8,
                lines: styled_lines(seed + 1),
            },
            2 => MarkdownContent::ListItem {
                indent: (seed % 3) as u8,
                ordered: seed.is_multiple_of(2),
                ordinal: seed as u32 % 9,
                lines: styled_lines(seed + 1),
            },
            3 => MarkdownContent::Blockquote {
                lines: styled_lines(seed + 2),
            },
            4 => MarkdownContent::Rule,
            5 => MarkdownContent::Spacer {
                height: 1 + (seed % 2) as u8,
            },
            _ => MarkdownContent::CodeBlock {
                language: b"elixir".to_vec(),
                label: text(seed),
                target_path: b"lib/minga.ex".to_vec(),
                capability_flags: (seed % 8) as u8,
                lines: styled_lines(seed + 2),
            },
        };
        blocks.push(MarkdownBlock {
            block_id: index as u32,
            flags: (seed % 2) as u8,
            content,
        });
    }
    blocks
}

/// A body of type `kind` (0x01 to 0x10) that macOS accepts under a message id that is not 0. `variant` picks its contents, so the same kind and variant give the same body and another variant usually gives another.
///
/// Panics on a kind the protocol does not have, which is a mistake in the caller.
pub fn body(kind: u8, variant: u64) -> MessageBody {
    match kind {
        0x01 => MessageBody::User {
            text: text(variant),
        },
        0x02 => MessageBody::Assistant {
            text: text(variant),
        },
        0x03 => MessageBody::Thinking {
            collapsed: variant.is_multiple_of(2),
            text: text(variant),
            duration_ms: (variant % 10_000) as u32,
        },
        0x04 => MessageBody::ToolCall(tool_call(variant)),
        0x05 => MessageBody::System {
            level: if variant.is_multiple_of(2) {
                SystemLevel::Info
            } else {
                SystemLevel::Error
            },
            text: text(variant),
        },
        0x06 => MessageBody::Usage(Usage {
            input: variant as u32,
            output: variant as u32 * 2,
            cache_read: 3,
            cache_write: 4,
            cost_micros: variant as u32 * 10,
        }),
        0x07 => MessageBody::StyledAssistant {
            lines: styled_lines(variant),
        },
        0x08 => MessageBody::StyledToolCall(styled_tool_call(variant)),
        0x09 => MessageBody::ApprovalToolCall(approval_card(variant)),
        0x0A => MessageBody::AssistantMarkdown {
            blocks: markdown_blocks(variant),
        },
        0x0B => MessageBody::ToolCallWithRetainedOutput {
            retained_output_offer: offer(variant),
            call: tool_call(variant),
        },
        0x0C => MessageBody::StyledToolCallWithRetainedOutput {
            retained_output_offer: offer(variant),
            call: styled_tool_call(variant),
        },
        0x0D => MessageBody::ToolCallWithFolderRecovery {
            folder_recovery_offer: offer(variant),
            action_label: b"Choose a folder".to_vec(),
            key_hint: text(variant),
            call: tool_call(variant),
        },
        0x0E => MessageBody::ToolCallWithSource {
            source: source_link(variant),
            call: tool_call(variant),
        },
        0x0F => MessageBody::StyledToolCallWithSource {
            source: source_link(variant),
            call: styled_tool_call(variant),
        },
        0x10 => MessageBody::UserSentNow {
            text: text(variant),
        },
        other => panic!("no transcript body has type {other:#04x}"),
    }
}

/// The type byte of a body.
pub fn body_kind(body: &MessageBody) -> u8 {
    body.type_byte()
}

/// One message with a body of `kind`.
pub fn message(id: u32, kind: u8, variant: u64) -> TranscriptMessage {
    TranscriptMessage {
        id,
        body: body(kind, variant),
    }
}

/// A plain user message, for tests that only care about ids and order.
pub fn user(id: u32, text: &str) -> TranscriptMessage {
    TranscriptMessage {
        id,
        body: MessageBody::User {
            text: text.as_bytes().to_vec(),
        },
    }
}

/// A message the macOS decoder refuses, one kind per `which` below `REFUSED_MESSAGES`: a message id of 0 on a body that carries an offer (0x0B, 0x0D, 0x0E), a folder recovery offer of all zero, a source offer of all zero, an empty source label, a retained-output offer of all zero inside a source link, an approval card with an empty tool call id, one with an action that has no key, and one with an action whose decision is 0.
pub fn refused_message(id: u32, which: u64, variant: u64) -> TranscriptMessage {
    let id = id.max(1);
    let zero: Offer = [0u8; 16];
    match which % REFUSED_MESSAGES {
        0 => message(0, 0x0B, variant),
        1 => message(0, 0x0D, variant),
        2 => message(0, 0x0E, variant),
        3 => TranscriptMessage {
            id,
            body: MessageBody::ToolCallWithFolderRecovery {
                folder_recovery_offer: zero,
                action_label: b"Choose a folder".to_vec(),
                key_hint: Vec::new(),
                call: tool_call(variant),
            },
        },
        4 => TranscriptMessage {
            id,
            body: MessageBody::ToolCallWithSource {
                source: SourceLink {
                    offer: zero,
                    ..source_link(variant)
                },
                call: tool_call(variant),
            },
        },
        5 => TranscriptMessage {
            id,
            body: MessageBody::StyledToolCallWithSource {
                source: SourceLink {
                    label: Vec::new(),
                    ..source_link(variant)
                },
                call: styled_tool_call(variant),
            },
        },
        6 => TranscriptMessage {
            id,
            body: MessageBody::ToolCallWithSource {
                source: SourceLink {
                    retained_output_offer: Some(zero),
                    ..source_link(variant)
                },
                call: tool_call(variant),
            },
        },
        7 => TranscriptMessage {
            id,
            body: MessageBody::ApprovalToolCall(ApprovalCard {
                tool_call_id: Vec::new(),
                ..approval_card(variant)
            }),
        },
        8 => {
            let mut card = approval_card(variant);
            card.actions[0].key = Vec::new();
            TranscriptMessage {
                id,
                body: MessageBody::ApprovalToolCall(card),
            }
        }
        _ => {
            let mut card = approval_card(variant);
            card.actions[1].decision = AgentApprovalDecision::Unknown;
            TranscriptMessage {
                id,
                body: MessageBody::ApprovalToolCall(card),
            }
        }
    }
}

/// A full replace.
pub fn full_replace(epoch: u32, truncated: bool, messages: Vec<TranscriptMessage>) -> Transcript {
    Transcript {
        epoch,
        truncated,
        update: TranscriptUpdate::FullReplace,
        messages,
    }
}

/// An append.
pub fn append(
    epoch: u32,
    truncated: bool,
    trim_front: u32,
    base_count: u32,
    messages: Vec<TranscriptMessage>,
) -> Transcript {
    Transcript {
        epoch,
        truncated,
        update: TranscriptUpdate::Append {
            trim_front,
            base_count,
        },
        messages,
    }
}

/// `gui_agent_transcript` (0x86) with this payload.
pub fn transcript_command(update: Transcript) -> Command {
    Command::GuiAgentTranscript(update)
}

/// `gui_subagent_peek_transcript` (0xB0) with this payload.
pub fn peek_transcript_command(update: Transcript) -> Command {
    Command::GuiSubagentPeekTranscript(update)
}

/// `gui_subagent_peek` (0xAF) with one pane whose child has `token`, or with no pane. The pane is one macOS accepts: its windows are not 0 and its sibling list names it.
pub fn peek_command(token: Option<&str>) -> Command {
    let panes = match token {
        Some(token) => vec![SubagentPeekPane {
            window_id: 60,
            token: token.as_bytes().to_vec(),
            parent: b"parent".to_vec(),
            title: b"Child".to_vec(),
            state: 1,
            index: 1,
            siblings: vec![SubagentPeekSibling {
                token: token.as_bytes().to_vec(),
                title: b"Child".to_vec(),
                state: 1,
            }],
            ..SubagentPeekPane::default()
        }],
        None => Vec::new(),
    };
    Command::GuiSubagentPeek(GuiSubagentPeek {
        parent_window_id: 1,
        steps: Vec::new(),
        panes,
    })
}

/// `gui_agent_chat` (0x78) with these sections in this order.
pub fn chat_command(sections: Vec<AgentChatSection>) -> Command {
    Command::GuiAgentChat(GuiAgentChat { sections })
}

/// The header section (0x01) of a visible chat.
pub fn visible_header(status: u8) -> AgentChatSection {
    AgentChatSection::Header(GuiAgentChatHeader { visible: 1, status })
}

/// A question card macOS accepts.
pub fn question(variant: u64) -> QuestionCard {
    let step_count = 1 + variant % 4;
    let step = if step_count == 1 {
        0
    } else {
        (variant / 4) % (step_count + 1)
    };
    let option_count = (variant / 16) % 9;
    let focused = variant.is_multiple_of(2);
    let editing = focused && variant.is_multiple_of(3);
    let highlight = if editing {
        option_count
    } else {
        (variant / 7) % (option_count + 1)
    };
    let typed = text(variant);
    let scalars = String::from_utf8_lossy(&typed).chars().count() as u64;
    QuestionCard {
        offer: 1 + variant,
        focused,
        step: step as u8,
        steps: (0..step_count)
            .map(|index| QuestionStep {
                header: format!("Step {index}").into_bytes(),
                answered: index < step,
            })
            .collect(),
        prompt: b"Which approach?".to_vec(),
        multi_select: variant.is_multiple_of(5),
        options: (0..option_count)
            .map(|index| QuestionOption {
                label: format!("Option {index}").into_bytes(),
                description: text(variant + index),
                recommended: index == 0,
                checked: (variant + index).is_multiple_of(3),
            })
            .collect(),
        highlight: highlight as u8,
        typed,
        editing,
        cursor: (variant % (scalars + 1)) as u16,
        submit_label: b"Submit".to_vec(),
        queue_note: text(variant + 1),
    }
}

/// A lifecycle section's value as the BEAM sends it: a starting or unavailable notice has no reason and no remedy, and a failed one may offer a remedy with a label.
pub fn lifecycle(variant: u64) -> ChatLifecycle {
    let notice = |kind| ChatLifecycle {
        kind,
        reason: Vec::new(),
        remedy: LifecycleRemedy::None,
        action_label: Vec::new(),
        key_hint: Vec::new(),
        headline: b"Starting Agent".to_vec(),
        note: text(variant),
    };
    match variant % 5 {
        0 => notice(LifecycleKind::Starting),
        1 => notice(LifecycleKind::Unavailable),
        2 => ChatLifecycle {
            reason: b"The provider refused the key.".to_vec(),
            headline: b"Agent could not start".to_vec(),
            ..notice(LifecycleKind::Failed)
        },
        3 => ChatLifecycle {
            reason: b"The provider did not answer.".to_vec(),
            remedy: LifecycleRemedy::Retry,
            action_label: b"Try again".to_vec(),
            key_hint: b"r".to_vec(),
            headline: b"Agent could not start".to_vec(),
            ..notice(LifecycleKind::Failed)
        },
        _ => ChatLifecycle {
            reason: b"No provider is set up.".to_vec(),
            remedy: LifecycleRemedy::SetUpProvider,
            action_label: b"Set up a provider".to_vec(),
            key_hint: Vec::new(),
            headline: b"Agent could not start".to_vec(),
            ..notice(LifecycleKind::Failed)
        },
    }
}

/// The section with this id, with a value macOS accepts. `variant` picks the value. The header it builds is always visible; its `visible` byte is sometimes a value other than 1, which is visible all the same.
///
/// Panics on an id that is not in `SECTION_IDS`, which is a mistake in the caller.
pub fn section(id: u8, variant: u64) -> AgentChatSection {
    match id {
        0x01 => AgentChatSection::Header(GuiAgentChatHeader {
            visible: if variant.is_multiple_of(6) { 2 } else { 1 },
            // Statuses 0 to 9 are defined; 10 and 200 are not, and are held as sent.
            status: [0, 1, 2, 5, 9, 10, 200][(variant % 7) as usize],
        }),
        0x02 => AgentChatSection::Model {
            model: word(variant),
        },
        0x03 => AgentChatSection::Prompt(ChatPrompt {
            prompt: text(variant),
            line_count: 1 + (variant % 3) as u8,
            cursor_line: (variant % 2) as u16,
            cursor_col: (variant % 5) as u16,
            vim_mode: (variant % 8) as u8,
            visible_rows: (variant % 4) as u8,
        }),
        0x04 => AgentChatSection::Pending(if variant.is_multiple_of(2) {
            PendingApproval::None
        } else {
            PendingApproval::Pending {
                name: b"shell".to_vec(),
                summary: text(variant),
            }
        }),
        0x07 => AgentChatSection::Completion(if variant.is_multiple_of(3) {
            PromptCompletion::Hidden
        } else {
            PromptCompletion::Visible(CompletionList {
                kind: if variant.is_multiple_of(2) {
                    CompletionTrigger::Mention
                } else {
                    CompletionTrigger::Slash
                },
                selected: 0,
                anchor_line: 0,
                anchor_col: (variant % 9) as u16,
                candidates: (0..(variant % 4))
                    .map(|index| CompletionCandidate {
                        name: format!("file-{index}.ex").into_bytes(),
                        detail: b"lib/minga".to_vec(),
                        id: format!("id-{index}").into_bytes(),
                        tag: if index == 0 {
                            b"open".to_vec()
                        } else {
                            Vec::new()
                        },
                        group: if index < 2 {
                            b"Files".to_vec()
                        } else {
                            Vec::new()
                        },
                        matches: if index == 0 {
                            vec![0, 2, 4]
                        } else {
                            Vec::new()
                        },
                    })
                    .collect(),
                note: text(variant),
            })
        }),
        0x08 => AgentChatSection::Thinking {
            level: ["off", "low", "medium", "high"][(variant % 4) as usize]
                .as_bytes()
                .to_vec(),
        },
        0x09 => AgentChatSection::InputFocused(variant.is_multiple_of(2)),
        0x0A => AgentChatSection::DraftAttachments(GuiAgentChatDraftAttachments {
            count: (variant % 4) as u8,
            offer: variant,
        }),
        0x0B => AgentChatSection::PendingQuestion(question(variant)),
        0x0C => AgentChatSection::StopTarget(StopTarget {
            session_id: b"session-1".to_vec(),
            request_id: word(variant),
        }),
        0x0D => AgentChatSection::PromptPresentation(GuiAgentChatPromptPresentation {
            // 0 is allowed, and means none.
            generation: variant % 4,
        }),
        0x0E => AgentChatSection::QueueTarget(GuiAgentChatQueueTarget {
            session_id: b"session-1".to_vec(),
            request_id: word(variant),
            sequence: 1 + variant,
        }),
        0x0F => AgentChatSection::Lifecycle(lifecycle(variant)),
        0x10 => AgentChatSection::ComposerHints(GuiAgentChatComposerHints {
            hints: (0..(variant % 3))
                .map(|index| ComposerHint {
                    keys: format!("key-{index}").into_bytes(),
                    action: text(variant + index),
                })
                .collect(),
        }),
        0x11 => AgentChatSection::ContinueTarget(GuiAgentChatContinueTarget {
            session_id: b"session-1".to_vec(),
            request_id: word(variant),
        }),
        0x12 => AgentChatSection::ConversationTitle(GuiAgentChatConversationTitle {
            title: text(variant),
        }),
        0x13 => AgentChatSection::ContextUsage(GuiAgentChatContextUsage {
            label: b"62k / 200k context".to_vec(),
            detail: text(variant),
        }),
        0x14 => AgentChatSection::PendingModelChange(GuiAgentChatPendingModelChange {
            label: text(variant),
        }),
        0x15 => AgentChatSection::ThinkingOptions(GuiAgentChatThinkingOptions {
            options: (0..(variant % 4))
                .map(|index| ThinkingOption {
                    level: ["off", "low", "medium", "high"][(index % 4) as usize]
                        .as_bytes()
                        .to_vec(),
                    label: ["Off", "Low", "Medium", "High"][(index % 4) as usize]
                        .as_bytes()
                        .to_vec(),
                })
                .collect(),
        }),
        0x16 => AgentChatSection::PaneLabel(GuiAgentChatPaneLabel {
            focused: [0, 1, 2][(variant % 3) as usize],
        }),
        0x17 => AgentChatSection::ModelPill(GuiAgentChatModelPill {
            label: text(variant),
        }),
        other => panic!("no gui_agent_chat section has id {other:#04x}"),
    }
}

/// Sections that make the macOS decoder refuse the command, one kind per `which` below `REFUSED_SECTIONS`: each of the five once-only sections sent twice, and one section with a value macOS refuses (the question card's limits, an empty id in a target, a queue sequence of 0, a remedy with no label).
pub fn refused_sections(which: u64, variant: u64) -> Vec<AgentChatSection> {
    let card = question(variant);
    let bad_card = |card: QuestionCard| vec![AgentChatSection::PendingQuestion(card)];
    let step = |header: Vec<u8>| QuestionStep {
        header,
        answered: false,
    };
    let option = |label: Vec<u8>| QuestionOption {
        label,
        description: Vec::new(),
        recommended: false,
        checked: false,
    };
    match which % REFUSED_SECTIONS {
        0 => vec![section(0x0B, variant), section(0x0B, variant + 1)],
        1 => vec![section(0x0C, variant), section(0x0C, variant)],
        2 => vec![section(0x0D, variant), section(0x0D, variant + 1)],
        3 => vec![section(0x0E, variant), section(0x0E, variant + 1)],
        4 => vec![section(0x11, variant), section(0x11, variant + 1)],
        5 => bad_card(QuestionCard { offer: 0, ..card }),
        6 => bad_card(QuestionCard {
            step: 0,
            steps: Vec::new(),
            ..card
        }),
        7 => bad_card(QuestionCard {
            step: 0,
            steps: (0..5).map(|_| step(b"Step".to_vec())).collect(),
            ..card
        }),
        8 => bad_card(QuestionCard {
            step: 3,
            steps: vec![step(b"One".to_vec()), step(b"Two".to_vec())],
            ..card
        }),
        9 => bad_card(QuestionCard {
            step: 1,
            steps: vec![step(b"Only".to_vec())],
            ..card
        }),
        10 => bad_card(QuestionCard {
            step: 0,
            steps: vec![step(vec![b'h'; 65])],
            ..card
        }),
        11 => bad_card(QuestionCard {
            highlight: 0,
            editing: false,
            options: (0..9).map(|_| option(b"Option".to_vec())).collect(),
            ..card
        }),
        12 => bad_card(QuestionCard {
            highlight: 0,
            editing: false,
            options: vec![option(Vec::new())],
            ..card
        }),
        13 => bad_card(QuestionCard {
            highlight: 2,
            editing: false,
            options: vec![option(b"Option".to_vec())],
            ..card
        }),
        14 => bad_card(QuestionCard {
            focused: false,
            editing: true,
            highlight: card.options.len() as u8,
            ..card
        }),
        15 => bad_card(QuestionCard {
            typed: b"ab".to_vec(),
            cursor: 3,
            ..card
        }),
        16 => bad_card(QuestionCard {
            submit_label: vec![b's'; 129],
            ..card
        }),
        17 => vec![AgentChatSection::StopTarget(StopTarget {
            session_id: Vec::new(),
            request_id: b"request".to_vec(),
        })],
        18 => vec![AgentChatSection::ContinueTarget(
            GuiAgentChatContinueTarget {
                session_id: b"session-1".to_vec(),
                request_id: Vec::new(),
            },
        )],
        19 => vec![AgentChatSection::QueueTarget(GuiAgentChatQueueTarget {
            session_id: b"session-1".to_vec(),
            request_id: b"request".to_vec(),
            sequence: 0,
        })],
        20 => vec![AgentChatSection::QueueTarget(GuiAgentChatQueueTarget {
            session_id: Vec::new(),
            request_id: b"request".to_vec(),
            sequence: 1,
        })],
        _ => vec![AgentChatSection::Lifecycle(ChatLifecycle {
            remedy: LifecycleRemedy::Retry,
            action_label: Vec::new(),
            ..lifecycle(2)
        })],
    }
}

/// A generator of frame sequences that carry the agent conversation.
pub struct ConversationGenerator {
    frames: Generator,
    rng: Rng,
    next_id: u32,
    next_epoch: u32,
}

impl ConversationGenerator {
    pub fn new(seed: u64) -> ConversationGenerator {
        ConversationGenerator {
            frames: Generator::new(seed),
            // Another stream than the frame generator's, which starts from the seed itself.
            rng: Rng::new(seed ^ 0x5EED_C0DE_0086_0078),
            next_id: 1,
            next_epoch: 1,
        }
    }

    /// The next frame, given the state and the conversation a correct frontend holds now.
    pub fn next_frame(&mut self, committed: &Committed, held: &Conversation) -> Frame {
        let frame = self.frames.next_frame(committed);
        let mut working = held.clone();
        if frame.is_keyframe() {
            working.peek = None;
        }

        let mut extra: Vec<Command> = Vec::new();
        let first = self.rng.below(3);
        for turn in 0..3 {
            match (turn + first) % 3 {
                0 => {
                    if self.rng.chance(45) {
                        extra.push(self.chat());
                    }
                }
                1 => {
                    if self.rng.chance(60) {
                        self.transcript(&mut working.transcript, false, &mut extra);
                        if self.rng.chance(15) {
                            self.transcript(&mut working.transcript, false, &mut extra);
                        }
                    }
                }
                _ => {
                    if self.rng.chance(35) {
                        self.peek(&mut working, &mut extra);
                    }
                }
            }
        }

        // The conversation commands keep their order and land anywhere among the frame's own commands.
        let mut commands = frame.commands().to_vec();
        let mut from = 0;
        for command in extra {
            let at = from + self.rng.below((commands.len() - from + 1) as u64) as usize;
            commands.insert(at, command);
            from = at + 1;
        }
        Frame::new(frame.begin().clone(), commands, frame.end().clone())
            .expect("the generator builds no frame markers")
    }

    fn pick<T: Copy>(&mut self, items: &[T]) -> T {
        items[self.rng.below(items.len() as u64) as usize]
    }

    fn new_message(&mut self) -> TranscriptMessage {
        let id = self.next_id;
        self.next_id += 1;
        let kind = self.pick(&BODY_KINDS);
        message(id, kind, self.rng.below(1000))
    }

    fn new_messages(&mut self, most: u64) -> Vec<TranscriptMessage> {
        (0..self.rng.below(most + 1))
            .map(|_| self.new_message())
            .collect()
    }

    /// The same id with a body that is usually another: what a streaming patch sends.
    fn patched(&mut self, held: &TranscriptMessage) -> TranscriptMessage {
        let kind = if self.rng.chance(70) {
            body_kind(&held.body)
        } else {
            self.pick(&BODY_KINDS)
        };
        message(held.id, kind, self.rng.below(1000))
    }

    /// Adds one transcript command for `target`, and follows it on `target` when it fits, so a second command in the same frame is built on the first.
    fn transcript(&mut self, target: &mut HeldTranscript, child: bool, out: &mut Vec<Command>) {
        let update = self.transcript_update(target);
        if let Some(next) = apply_transcript(target, &update) {
            *target = next;
        }
        out.push(if child {
            peek_transcript_command(update)
        } else {
            transcript_command(update)
        });
    }

    fn full(&mut self, held: &HeldTranscript) -> Transcript {
        let epoch = if held.seeded && self.rng.chance(30) {
            held.epoch
        } else {
            self.next_epoch += 1;
            self.next_epoch
        };
        // A full replace may hold no messages: the transcript is then seeded and empty.
        let messages = self.new_messages(4);
        full_replace(epoch, self.rng.chance(20), messages)
    }

    fn transcript_update(&mut self, held: &HeldTranscript) -> Transcript {
        let roll = self.rng.below(100);
        if !held.seeded {
            // The BEAM seeds with a full replace. An append on a transcript nothing has seeded does not fit.
            if roll < 15 {
                let messages = self.new_messages(2);
                return append(held.epoch, false, 0, 0, messages);
            }
            return self.full(held);
        }

        let len = held.messages.len() as u32;
        let flag = if self.rng.chance(85) {
            held.truncated
        } else {
            !held.truncated
        };
        // A long transcript is mostly trimmed or replaced, so sequences keep reaching every length.
        if len > 8 && (18..76).contains(&roll) {
            let trim = 1 + self.rng.below(u64::from(len)) as u32;
            return append(held.epoch, true, trim, len - trim, Vec::new());
        }
        match roll {
            0..=17 => self.full(held),
            18..=37 if len > 0 => {
                // The streaming patch: everything but the last message is kept, and the last one is sent again.
                let mut messages = vec![self.patched(&held.messages[len as usize - 1])];
                messages.extend(self.new_messages(2));
                append(held.epoch, flag, 0, len - 1, messages)
            }
            18..=52 => {
                // New messages, on a transcript that may be seeded and empty.
                let mut messages = vec![self.new_message()];
                messages.extend(self.new_messages(2));
                append(held.epoch, flag, 0, len, messages)
            }
            53..=62 if len > 0 => {
                // A trim from the front, alone or with new messages.
                let trim = 1 + self.rng.below(u64::from(len)) as u32;
                let messages = self.new_messages(1);
                append(held.epoch, true, trim, len - trim, messages)
            }
            63..=69 if len > 0 => {
                // A truncation alone: fewer messages are kept and none is sent.
                let keep = self.rng.below(u64::from(len)) as u32;
                append(held.epoch, flag, 0, keep, Vec::new())
            }
            70..=75 => append(held.epoch, !held.truncated, 0, len, Vec::new()),
            76..=83 if len > 1 => {
                // A patch for a message that is not the last. Everything after `base_count` goes, so the messages after the patched one are dropped unless they are sent again.
                let at = self.rng.below(u64::from(len) - 1) as usize;
                let mut messages = vec![self.patched(&held.messages[at])];
                if self.rng.chance(40) {
                    messages.extend(held.messages[at + 1..].iter().cloned());
                }
                append(held.epoch, flag, 0, at as u32, messages)
            }
            84..=86 if len > 0 => {
                // An id the kept messages already hold. It is added at the end all the same.
                let again = self.patched(&held.messages[0]);
                append(held.epoch, flag, 0, len, vec![again])
            }
            87..=89 => {
                // A message macOS refuses to decode.
                let mut messages = self.new_messages(1);
                let which = self.rng.below(REFUSED_MESSAGES);
                messages.push(refused_message(self.next_id, which, self.rng.below(1000)));
                if self.rng.chance(50) {
                    append(held.epoch, flag, 0, len, messages)
                } else {
                    full_replace(held.epoch, flag, messages)
                }
            }
            90..=92 => {
                // An append for another epoch.
                let messages = self.new_messages(1);
                append(held.epoch.wrapping_add(1), flag, 0, len, messages)
            }
            93..=96 => {
                // A trim or a base longer than the transcript.
                let over = len + 1 + self.rng.below(3) as u32;
                let messages = self.new_messages(1);
                match self.rng.below(3) {
                    0 => append(held.epoch, flag, over, 0, messages),
                    1 => append(held.epoch, flag, 0, over, messages),
                    _ => append(held.epoch, flag, len, 1, messages),
                }
            }
            97..=99 => {
                // Counts whose sum does not fit in 32 bits. Added with wrapping they would look small.
                match self.rng.below(2) {
                    0 => append(held.epoch, flag, u32::MAX, u32::MAX, Vec::new()),
                    _ => append(held.epoch, flag, u32::MAX, 1, Vec::new()),
                }
            }
            _ => {
                let messages = vec![self.new_message()];
                append(held.epoch, flag, 0, len, messages)
            }
        }
    }

    /// Adds `gui_subagent_peek` and `gui_subagent_peek_transcript` commands, and follows them on `working`.
    fn peek(&mut self, working: &mut Conversation, out: &mut Vec<Command>) {
        let roll = self.rng.below(100);
        let open = working.peek.as_ref().map(|peek| peek.token.clone());
        match open {
            None => match roll {
                0..=59 => {
                    let token = self.pick(&PEEK_TOKENS);
                    self.peek_metadata(working, Some(token), out);
                    // A new child may be shown with no transcript while its reader attaches.
                    if self.rng.chance(85) {
                        self.peek_transcript(working, out);
                    }
                }
                60..=79 => {
                    // A child transcript with no pane open, which never fits.
                    let update = if self.rng.chance(60) {
                        self.full(&HeldTranscript::default())
                    } else {
                        append(1, false, 0, 0, Vec::new())
                    };
                    out.push(peek_transcript_command(update));
                }
                _ => self.peek_metadata(working, None, out),
            },
            Some(token) => {
                let token = String::from_utf8_lossy(&token).into_owned();
                let other = *PEEK_TOKENS
                    .iter()
                    .find(|candidate| **candidate != token)
                    .unwrap_or(&PEEK_TOKENS[0]);
                match roll {
                    0..=39 => self.peek_transcript(working, out),
                    40..=59 => {
                        // The same child again keeps its transcript.
                        let same = PEEK_TOKENS
                            .iter()
                            .copied()
                            .find(|candidate| *candidate == token);
                        self.peek_metadata(working, same, out);
                        self.peek_transcript(working, out);
                    }
                    60..=74 => {
                        // Another child starts with nothing seeded, so the generator's next update is usually a full replace.
                        self.peek_metadata(working, Some(other), out);
                        self.peek_transcript(working, out);
                    }
                    75..=82 => {
                        // Another child, and an append built on the old child's transcript.
                        let stale = working.peek.as_ref().map(|peek| peek.transcript.clone());
                        self.peek_metadata(working, Some(other), out);
                        let held = stale.unwrap_or_default();
                        let messages = vec![self.new_message()];
                        out.push(peek_transcript_command(append(
                            held.epoch,
                            held.truncated,
                            0,
                            held.messages.len() as u32,
                            messages,
                        )));
                    }
                    83..=92 => self.peek_metadata(working, None, out),
                    _ => {
                        // The pane closes, and a transcript arrives for it anyway.
                        self.peek_metadata(working, None, out);
                        let update = self.full(&HeldTranscript::default());
                        out.push(peek_transcript_command(update));
                    }
                }
            }
        }
    }

    fn peek_metadata(
        &mut self,
        working: &mut Conversation,
        token: Option<&str>,
        out: &mut Vec<Command>,
    ) {
        let command = peek_command(token);
        if let Command::GuiSubagentPeek(peek) = &command {
            working.peek = apply_peek(&working.peek, peek);
        }
        out.push(command);
    }

    fn peek_transcript(&mut self, working: &mut Conversation, out: &mut Vec<Command>) {
        let held = match &working.peek {
            Some(peek) => peek.transcript.clone(),
            None => HeldTranscript::default(),
        };
        let update = self.transcript_update(&held);
        if let Some(next) = apply_peek_transcript(&working.peek, &update) {
            working.peek = Some(next);
        }
        out.push(peek_transcript_command(update));
    }

    /// One `gui_agent_chat`: hidden in one of three ways, refused, or visible with any of its sections absent, in any order, and sometimes repeated.
    fn chat(&mut self) -> Command {
        let roll = self.rng.below(100);
        match roll {
            0..=9 => chat_command(Vec::new()),
            10..=14 => {
                // A header that says hidden, and sections that then count for nothing.
                let mut sections = self.some_sections(30);
                sections.push(AgentChatSection::Header(GuiAgentChatHeader {
                    visible: 0,
                    status: 3,
                }));
                self.shuffle(&mut sections);
                chat_command(sections)
            }
            15..=18 => {
                // No header at all, which is hidden too.
                let sections = self.some_sections(40);
                chat_command(sections)
            }
            19..=26 => {
                let mut sections = self.some_sections(40);
                sections.push(section(0x01, 1));
                let which = self.rng.below(REFUSED_SECTIONS);
                let refused = refused_sections(which, self.rng.below(1000));
                // A refused pair of once-only sections needs the command to hold no third one.
                for bad in &refused {
                    sections.retain(|held| held.id() != bad.id());
                }
                sections.extend(refused);
                self.shuffle(&mut sections);
                chat_command(sections)
            }
            _ => {
                let mut sections = self.some_sections(55);
                sections.push(section(0x01, self.rng.below(1000)));
                if self.rng.chance(30) {
                    // Repeat one or two sections that may repeat, with another value.
                    for _ in 0..(1 + self.rng.below(2)) {
                        let id = self.pick(&REPEATABLE_SECTIONS);
                        sections.push(section(id, self.rng.below(1000)));
                    }
                }
                self.shuffle(&mut sections);
                chat_command(sections)
            }
        }
    }

    /// Each section but the header, present `percent` times in a hundred.
    fn some_sections(&mut self, percent: u64) -> Vec<AgentChatSection> {
        let mut sections = Vec::new();
        for id in SECTION_IDS {
            if id != 0x01 && self.rng.chance(percent) {
                sections.push(section(id, self.rng.below(1000)));
            }
        }
        sections
    }

    fn shuffle<T>(&mut self, items: &mut [T]) {
        for index in (1..items.len()).rev() {
            let other = self.rng.below(index as u64 + 1) as usize;
            items.swap(index, other);
        }
    }
}
