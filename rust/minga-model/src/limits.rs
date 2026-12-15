//! Per-frame resource limits and pre-allocation byte accounting shared across the model and chrome staging layers.

use minga_wire::Command;
use minga_wire::generated::enums::FrameRejectionReason;
use minga_wire::generated::messages::{EmptyList, GuiPicker, GutterEntry, TaskReviewNode};
use minga_wire::hand::agent_conversation::{
    MarkdownContent, MessageBody, StyledLine, StyledToolCall, ToolCall, Transcript,
};
use minga_wire::hand::gui_agent_chat::AgentChatSection;
use minga_wire::hand::gui_agent_help::GuiAgentHelp;
use minga_wire::hand::gui_extension_panel::{Block as ExtensionBlock, GuiExtensionPanel};
use minga_wire::hand::gui_minibuffer::GuiMinibuffer;
use minga_wire::hand::gui_picker_preview::GuiPickerPreview;
use minga_wire::hand::gui_resident_semantics::{AnnotationLayer, GuiResidentSemantics};
use minga_wire::hand::gui_status_bar::{AgentSection, GuiStatusBar};
use minga_wire::hand::gui_which_key::GuiWhichKey;
use minga_wire::hand::window_rows::{RowBuffer, RowEntry, RowRef, WindowSections};

/// Maximum commands per frame, matching macOS `FrameResourcePolicy.default.staging`.
pub const MAX_FRAME_COMMANDS: usize = 131_072;
/// Maximum retained or incoming rows per window, matching macOS `FrameResourcePolicy.default.decode`.
pub const MAX_WINDOW_ROWS: usize = 131_072;
/// Maximum staged UTF-8 payload bytes per frame, matching macOS `FrameResourcePolicy.default.staging` (`minga_wire::MAX_PACKET_BYTES`).
pub const MAX_STAGING_BYTES: usize = 64 * 1024 * 1024;

/// Resource ceilings enforced before staging allocates or indexes frame payloads.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct FrameLimits {
    pub commands: usize,
    pub window_rows: usize,
    pub staging_bytes: usize,
}

impl FrameLimits {
    /// Production ceilings shared across `minga-model` and `minga-frontend-core`.
    pub const DEFAULT: FrameLimits = FrameLimits {
        commands: MAX_FRAME_COMMANDS,
        window_rows: MAX_WINDOW_ROWS,
        staging_bytes: MAX_STAGING_BYTES,
    };
}

/// Adds `addend` to `total` if the result stays at or below `limit`, otherwise rejecting with `ResourcePolicy`.
pub fn checked_budget_add(
    total: usize,
    addend: usize,
    limit: usize,
) -> Result<usize, FrameRejectionReason> {
    total
        .checked_add(addend)
        .filter(|sum| *sum <= limit)
        .ok_or(FrameRejectionReason::ResourcePolicy)
}

fn sum_bytes(parts: &[usize]) -> usize {
    parts.iter().copied().fold(0usize, usize::saturating_add)
}

/// Counts UTF-8/identifier bytes owned by a `GuiTaskReview` node list.
pub fn task_review_nodes_staged_bytes(nodes: &[TaskReviewNode]) -> usize {
    nodes
        .iter()
        .map(|n| {
            let fields: usize = n
                .fields
                .iter()
                .map(|f| f.text.len())
                .fold(0usize, usize::saturating_add);
            sum_bytes(&[n.id.len(), n.parent_id.len(), fields])
        })
        .fold(0usize, usize::saturating_add)
}

fn row_ref_staged_bytes(buffer: &RowBuffer, row: &RowRef) -> usize {
    let mut total = row.text.len as usize;
    for index in 0..row.inline_object_count {
        if let Some(obj) = buffer.inline_object(row, index) {
            total = sum_bytes(&[
                total,
                obj.label.len as usize,
                obj.accessibility_label.len as usize,
            ]);
        }
    }
    total
}

fn row_entries_staged_bytes(buffer: &RowBuffer, entries: &[RowEntry]) -> usize {
    entries
        .iter()
        .filter_map(|entry| match entry {
            RowEntry::Full(row) => Some(row_ref_staged_bytes(buffer, row)),
            RowEntry::Ref { .. } => None,
        })
        .fold(0usize, usize::saturating_add)
}

fn window_sections_staged_bytes(sections: &WindowSections) -> usize {
    let mut total = sections.annotations.as_ref().map_or(0, |items| {
        items
            .iter()
            .map(|a| a.text.len())
            .fold(0, usize::saturating_add)
    });
    if let Some(identity) = &sections.file_identity {
        total = sum_bytes(&[
            total,
            identity.identity.basename.len(),
            identity.identity.directory.len(),
            identity.identity.qualifier.len(),
        ]);
    }
    if let Some(icon) = &sections.file_icon {
        total = total.saturating_add(icon.icon.icon.len());
    }
    if let Some(source) = &sections.review_source {
        total = total.saturating_add(source.source.path.len());
    }
    if let Some(frame) = &sections.review_frame {
        total = sum_bytes(&[
            total,
            frame.frame.title.len(),
            frame.frame.footer.len(),
            frame.frame.keys.len(),
        ]);
    }
    if let Some(cursors) = &sections.minga_cursors {
        for cursor in cursors {
            total = sum_bytes(&[
                total,
                cursor.title.len(),
                cursor.target.len(),
                cursor.label.len(),
            ]);
        }
    }
    total
}

fn resident_semantics_staged_bytes(semantics: &GuiResidentSemantics) -> usize {
    let ann_bytes = |items: &[minga_wire::hand::gui_resident_semantics::ResidentAnnotation]| {
        items
            .iter()
            .map(|a| a.text.len())
            .fold(0usize, usize::saturating_add)
    };
    match &semantics.annotations {
        AnnotationLayer::Retain => 0,
        AnnotationLayer::Replace(items) => ann_bytes(items),
        AnnotationLayer::ReplaceRanges(ranges) => ranges
            .iter()
            .map(|r| ann_bytes(&r.annotations))
            .fold(0usize, usize::saturating_add),
    }
}

fn styled_lines_staged_bytes(lines: &[StyledLine]) -> usize {
    lines
        .iter()
        .flat_map(|line| line.runs.iter())
        .map(|run| {
            run.text
                .len()
                .saturating_add(run.url.as_ref().map_or(0, Vec::len))
        })
        .fold(0usize, usize::saturating_add)
}

fn tool_call_staged_bytes(call: &ToolCall) -> usize {
    let preview: usize = call
        .footer
        .preview_lines
        .iter()
        .map(Vec::len)
        .fold(0usize, usize::saturating_add);
    sum_bytes(&[
        call.header.name.len(),
        call.header.summary.len(),
        call.header.step.len(),
        call.result.len(),
        preview,
    ])
}

fn styled_tool_call_staged_bytes(call: &StyledToolCall) -> usize {
    let preview: usize = call
        .footer
        .preview_lines
        .iter()
        .map(Vec::len)
        .fold(0usize, usize::saturating_add);
    sum_bytes(&[
        call.header.name.len(),
        call.header.summary.len(),
        call.header.step.len(),
        styled_lines_staged_bytes(&call.lines),
        preview,
    ])
}

fn markdown_content_staged_bytes(content: &MarkdownContent) -> usize {
    match content {
        MarkdownContent::Paragraph { lines }
        | MarkdownContent::Heading { lines, .. }
        | MarkdownContent::ListItem { lines, .. }
        | MarkdownContent::Blockquote { lines } => styled_lines_staged_bytes(lines),
        MarkdownContent::CodeBlock {
            language,
            label,
            target_path,
            lines,
            ..
        } => sum_bytes(&[
            language.len(),
            label.len(),
            target_path.len(),
            styled_lines_staged_bytes(lines),
        ]),
        MarkdownContent::Rule | MarkdownContent::Spacer { .. } => 0,
    }
}

fn message_body_staged_bytes(body: &MessageBody) -> usize {
    match body {
        MessageBody::User { text }
        | MessageBody::Assistant { text }
        | MessageBody::Thinking { text, .. }
        | MessageBody::System { text, .. }
        | MessageBody::UserSentNow { text } => text.len(),
        MessageBody::Usage(_) => 0,
        MessageBody::ToolCall(call) => tool_call_staged_bytes(call),
        MessageBody::StyledAssistant { lines } => styled_lines_staged_bytes(lines),
        MessageBody::StyledToolCall(call) => styled_tool_call_staged_bytes(call),
        MessageBody::ApprovalToolCall(card) => {
            let extra: usize = card
                .preview_lines
                .iter()
                .chain(card.access_lines.iter())
                .map(Vec::len)
                .chain(
                    card.actions
                        .iter()
                        .map(|a| a.key.len().saturating_add(a.label.len())),
                )
                .fold(0usize, usize::saturating_add);
            sum_bytes(&[
                card.name.len(),
                card.summary.len(),
                card.tool_call_id.len(),
                card.session_id.len(),
                card.request_id.len(),
                card.rule_text.len(),
                card.key_hint_keys.len(),
                card.key_hint_action.len(),
                extra,
            ])
        }
        MessageBody::AssistantMarkdown { blocks } => blocks
            .iter()
            .map(|b| markdown_content_staged_bytes(&b.content))
            .fold(0usize, usize::saturating_add),
        MessageBody::ToolCallWithRetainedOutput { call, .. } => tool_call_staged_bytes(call),
        MessageBody::StyledToolCallWithRetainedOutput { call, .. } => {
            styled_tool_call_staged_bytes(call)
        }
        MessageBody::ToolCallWithFolderRecovery {
            action_label,
            key_hint,
            call,
            ..
        } => sum_bytes(&[
            action_label.len(),
            key_hint.len(),
            tool_call_staged_bytes(call),
        ]),
        MessageBody::ToolCallWithSource { source, call } => source
            .label
            .len()
            .saturating_add(tool_call_staged_bytes(call)),
        MessageBody::StyledToolCallWithSource { source, call } => source
            .label
            .len()
            .saturating_add(styled_tool_call_staged_bytes(call)),
    }
}

fn transcript_staged_bytes(transcript: &Transcript) -> usize {
    transcript
        .messages
        .iter()
        .map(|msg| message_body_staged_bytes(&msg.body))
        .fold(0usize, usize::saturating_add)
}

fn empty_list_staged_bytes(empty: &EmptyList) -> usize {
    let actions: usize = empty
        .actions
        .iter()
        .map(|a| sum_bytes(&[a.id.len(), a.key.len(), a.label.len()]))
        .fold(0usize, usize::saturating_add);
    sum_bytes(&[
        empty.glyph.len(),
        empty.title.len(),
        empty.why.len(),
        actions,
    ])
}

fn picker_staged_bytes(picker: &GuiPicker) -> usize {
    let mut total = picker.header.as_ref().map_or(0, |h| h.title.len());
    if let Some(query) = &picker.query {
        total = total.saturating_add(query.text.len());
    }
    if let Some(prefix) = &picker.mode_prefix {
        total = total.saturating_add(prefix.text.len());
    }
    if let Some(status) = &picker.load_status {
        total = total.saturating_add(status.message.len());
    }
    if let Some(empty) = &picker.empty {
        total = sum_bytes(&[
            total,
            empty_list_staged_bytes(&empty.empty),
            empty
                .hints
                .iter()
                .map(|h| h.keys.len().saturating_add(h.word.len()))
                .fold(0usize, usize::saturating_add),
        ]);
    }
    if let Some(items) = &picker.items {
        for item in items {
            total = sum_bytes(&[
                total,
                item.label.len(),
                item.description.len(),
                item.annotation.len(),
                item.status.len(),
                item.group.len(),
                item.subgroup.len(),
            ]);
        }
    }
    if let Some(hints) = &picker.hints {
        for hint in hints {
            total = sum_bytes(&[total, hint.keys.len(), hint.word.len()]);
        }
    }
    total
}

fn chat_section_staged_bytes(section: &AgentChatSection) -> usize {
    match section {
        AgentChatSection::Model { model } => model.len(),
        AgentChatSection::Prompt(prompt) => prompt.prompt.len(),
        AgentChatSection::Pending(pending) => match pending {
            minga_wire::hand::gui_agent_chat::PendingApproval::None => 0,
            minga_wire::hand::gui_agent_chat::PendingApproval::Pending { name, summary } => {
                name.len().saturating_add(summary.len())
            }
        },
        AgentChatSection::Completion(completion) => match completion {
            minga_wire::hand::gui_agent_chat::PromptCompletion::Hidden => 0,
            minga_wire::hand::gui_agent_chat::PromptCompletion::Visible(list) => {
                list.note.len().saturating_add(
                    list.candidates
                        .iter()
                        .map(|c| {
                            sum_bytes(&[
                                c.name.len(),
                                c.detail.len(),
                                c.id.len(),
                                c.tag.len(),
                                c.group.len(),
                            ])
                        })
                        .fold(0usize, usize::saturating_add),
                )
            }
        },
        AgentChatSection::Thinking { level } => level.len(),
        AgentChatSection::PendingQuestion(card) => {
            let steps: usize = card
                .steps
                .iter()
                .map(|s| s.header.len())
                .fold(0usize, usize::saturating_add);
            let options: usize = card
                .options
                .iter()
                .map(|o| o.label.len().saturating_add(o.description.len()))
                .fold(0usize, usize::saturating_add);
            sum_bytes(&[
                card.prompt.len(),
                card.typed.len(),
                card.submit_label.len(),
                card.queue_note.len(),
                steps,
                options,
            ])
        }
        AgentChatSection::StopTarget(t) => t.session_id.len().saturating_add(t.request_id.len()),
        AgentChatSection::QueueTarget(t) => t.session_id.len().saturating_add(t.request_id.len()),
        AgentChatSection::Lifecycle(lc) => sum_bytes(&[
            lc.reason.len(),
            lc.action_label.len(),
            lc.key_hint.len(),
            lc.headline.len(),
            lc.note.len(),
        ]),
        AgentChatSection::ComposerHints(ch) => ch
            .hints
            .iter()
            .map(|h| h.keys.len().saturating_add(h.action.len()))
            .fold(0usize, usize::saturating_add),
        AgentChatSection::ContinueTarget(t) => {
            t.session_id.len().saturating_add(t.request_id.len())
        }
        AgentChatSection::ConversationTitle(t) => t.title.len(),
        AgentChatSection::ContextUsage(u) => u.label.len().saturating_add(u.detail.len()),
        AgentChatSection::PendingModelChange(m) => m.label.len(),
        AgentChatSection::ThinkingOptions(opts) => opts
            .options
            .iter()
            .map(|o| o.level.len().saturating_add(o.label.len()))
            .fold(0usize, usize::saturating_add),
        AgentChatSection::ModelPill(p) => p.label.len(),
        AgentChatSection::Header(_)
        | AgentChatSection::InputFocused(_)
        | AgentChatSection::DraftAttachments(_)
        | AgentChatSection::PromptPresentation(_)
        | AgentChatSection::PaneLabel(_)
        | AgentChatSection::PaneTarget(_) => 0,
    }
}

fn extension_panel_staged_bytes(panel: &GuiExtensionPanel) -> usize {
    panel
        .panels
        .iter()
        .map(|p| {
            let blocks: usize = p
                .blocks
                .iter()
                .map(|b| match b {
                    ExtensionBlock::Text(t) => t.len(),
                    ExtensionBlock::StyledText(runs) => runs
                        .iter()
                        .map(|r| r.text.len())
                        .fold(0usize, usize::saturating_add),
                    ExtensionBlock::Table(table) => table
                        .columns
                        .iter()
                        .chain(table.cells.iter())
                        .map(Vec::len)
                        .fold(0usize, usize::saturating_add),
                    ExtensionBlock::KeyValue(pairs) => pairs
                        .iter()
                        .map(|kv| kv.key.len().saturating_add(kv.value.len()))
                        .fold(0usize, usize::saturating_add),
                    ExtensionBlock::Progress { label, .. } => label.len(),
                    ExtensionBlock::Tree(nodes) => nodes
                        .iter()
                        .map(|n| n.label.len())
                        .fold(0usize, usize::saturating_add),
                    ExtensionBlock::Separator | ExtensionBlock::Unknown => 0,
                })
                .fold(0usize, usize::saturating_add);
            sum_bytes(&[p.extension.len(), p.panel_id.len(), p.title.len(), blocks])
        })
        .fold(0usize, usize::saturating_add)
}

fn status_bar_staged_bytes(bar: &GuiStatusBar) -> usize {
    let mut total = bar.file.as_ref().map_or(0, |f| {
        sum_bytes(&[f.icon.len(), f.filename.len(), f.filetype.len()])
    });
    if let Some(git) = &bar.git {
        total = total.saturating_add(git.branch.len());
    }
    if let Some(msg) = &bar.message {
        total = total.saturating_add(msg.text.len());
    }
    if let Some(pk) = &bar.pending_keys {
        total = total.saturating_add(pk.keys.len());
    }
    if let Some(op) = &bar.operation {
        total = total.saturating_add(op.message.len());
    }
    if let Some(agent) = &bar.agent {
        let activity = match agent {
            AgentSection::Buffer(a) => a,
            AgentSection::Agent(s) => {
                total = total.saturating_add(s.model_name.len());
                &s.activity
            }
        };
        total = sum_bytes(&[
            total,
            activity.background_label.len(),
            activity.active_tool_name.len(),
        ]);
    }
    if let Some(modeline) = &bar.modeline {
        for seg in modeline
            .left_segments
            .iter()
            .chain(modeline.right_segments.iter())
        {
            total = sum_bytes(&[
                total,
                seg.name.len(),
                seg.text.len(),
                seg.target.len(),
                seg.compact.len(),
                seg.key.len(),
                seg.label.len(),
                seg.icon.len(),
                seg.detail.len(),
            ]);
        }
    }
    if let Some(keys) = &bar.review_conflict_keys {
        total = sum_bytes(&[total, keys.keep_mine_key.len(), keys.use_agent_key.len()]);
    }
    if let Some(actions) = &bar.message_actions {
        for action in actions {
            total = sum_bytes(&[total, action.id.len(), action.key.len(), action.label.len()]);
        }
    }
    total
}

/// Counts incoming staged bytes owned or retained by `command` (excluding untouched already-committed rows).
pub fn command_staged_bytes(command: &Command) -> usize {
    match command {
        Command::RegisterFont(font) => font.name.len(),
        Command::GuiResidentSemantics(semantics) => resident_semantics_staged_bytes(semantics),
        Command::GuiWindowContent(c) => {
            let rows = c.rows.as_ref().map_or(0, |r| {
                r.rows
                    .iter()
                    .map(|row| row_ref_staged_bytes(&r.buffer, row))
                    .fold(0usize, usize::saturating_add)
            });
            rows.saturating_add(window_sections_staged_bytes(&c.sections))
        }
        Command::GuiWindowViewportDelta(d) => {
            let rows = d
                .rows
                .as_ref()
                .map_or(0, |r| row_entries_staged_bytes(&r.buffer, &r.entries));
            rows.saturating_add(window_sections_staged_bytes(&d.sections))
        }
        Command::GuiWindowRowsDelta(d) => {
            let rows = d
                .rows
                .as_ref()
                .map_or(0, |r| row_entries_staged_bytes(&r.buffer, &r.entries));
            let splices = d
                .row_splices
                .as_ref()
                .map_or(0, |s| row_entries_staged_bytes(&s.buffer, &s.entries));
            sum_bytes(&[rows, splices, window_sections_staged_bytes(&d.sections)])
        }
        Command::GuiAgentTranscript(t) | Command::GuiSubagentPeekTranscript(t) => {
            transcript_staged_bytes(t)
        }
        Command::GuiAgentChat(chat) => chat
            .sections
            .iter()
            .map(chat_section_staged_bytes)
            .fold(0usize, usize::saturating_add),
        Command::GuiTaskReview(review) => task_review_nodes_staged_bytes(&review.nodes),
        Command::GuiPicker(picker) => picker_staged_bytes(picker),
        Command::GuiPickerPreview(GuiPickerPreview::Visible(lines)) => lines
            .iter()
            .flat_map(|line| line.segments.iter())
            .map(|seg| seg.text.len())
            .fold(0usize, usize::saturating_add),
        Command::GuiCompletion(comp) => comp.selected_item_id.len().saturating_add(
            comp.items
                .iter()
                .map(|i| sum_bytes(&[i.label.len(), i.detail.len(), i.id.len(), i.source.len()]))
                .fold(0usize, usize::saturating_add),
        ),
        Command::GuiCompletionSelection(sel) => sel
            .selected_item_id
            .len()
            .saturating_add(sel.documentation.len()),
        Command::GuiWhichKey(GuiWhichKey::Visible(panel)) => {
            let crumbs: usize = panel
                .crumbs
                .iter()
                .map(|c| sum_bytes(&[c.key.len(), c.label.len(), c.path.len()]))
                .fold(0usize, usize::saturating_add);
            let hints: usize = panel
                .hints
                .iter()
                .map(|h| h.key.len().saturating_add(h.label.len()))
                .fold(0usize, usize::saturating_add);
            let entries: usize = panel
                .entries
                .iter()
                .map(|e| {
                    sum_bytes(&[
                        e.key.len(),
                        e.label.len(),
                        e.section.len(),
                        e.count.len(),
                        e.platform_key.len(),
                    ])
                })
                .fold(0usize, usize::saturating_add);
            sum_bytes(&[panel.path.len(), panel.count.len(), crumbs, hints, entries])
        }
        Command::GuiWhichKeyPanel(panel) => {
            let crumbs: usize = panel
                .crumbs
                .iter()
                .map(|c| sum_bytes(&[c.key.len(), c.label.len(), c.path.len()]))
                .fold(0usize, usize::saturating_add);
            let hints: usize = panel
                .hints
                .iter()
                .map(|h| h.key.len().saturating_add(h.label.len()))
                .fold(0usize, usize::saturating_add);
            let entries: usize = panel
                .entries
                .iter()
                .map(|e| {
                    sum_bytes(&[
                        e.key.len(),
                        e.label.len(),
                        e.section.len(),
                        e.count.len(),
                        e.platform_key.len(),
                        e.icon.len(),
                    ])
                })
                .fold(0usize, usize::saturating_add);
            sum_bytes(&[panel.path.len(), panel.count.len(), crumbs, hints, entries])
        }
        Command::GuiMinibuffer(GuiMinibuffer::Visible(mb)) => {
            let candidates: usize = mb
                .candidates
                .iter()
                .map(|c| sum_bytes(&[c.label.len(), c.description.len(), c.annotation.len()]))
                .fold(0usize, usize::saturating_add);
            let ids: usize = mb
                .candidate_ids
                .iter()
                .map(Vec::len)
                .fold(0usize, usize::saturating_add);
            sum_bytes(&[
                mb.prompt.len(),
                mb.input.len(),
                mb.context.len(),
                candidates,
                ids,
            ])
        }
        Command::GuiHoverPopup(minga_wire::hand::gui_hover_popup::GuiHoverPopup::Visible(
            popup,
        )) => popup
            .lines
            .iter()
            .flat_map(|line| line.segments.iter())
            .map(|seg| seg.text.len())
            .fold(0usize, usize::saturating_add),
        Command::GuiHoverAction(minga_wire::hand::gui_hover_action::GuiHoverAction::Offer(
            offer,
        )) => sum_bytes(&[
            offer.open_label.len(),
            offer.open_key.len(),
            offer.actions_key.len(),
        ]),
        Command::GuiSignatureHelp(
            minga_wire::hand::gui_signature_help::GuiSignatureHelp::Visible(sig),
        ) => sig
            .signatures
            .iter()
            .map(|s| {
                let params: usize = s
                    .parameters
                    .iter()
                    .map(|p| p.label.len().saturating_add(p.documentation.len()))
                    .fold(0usize, usize::saturating_add);
                sum_bytes(&[s.label.len(), s.documentation.len(), params])
            })
            .fold(0usize, usize::saturating_add),
        Command::GuiFloatPopup(minga_wire::hand::gui_float_popup::GuiFloatPopup::Visible(
            float,
        )) => float.title.len().saturating_add(
            float
                .lines
                .iter()
                .map(Vec::len)
                .fold(0usize, usize::saturating_add),
        ),
        Command::GuiFileTree(tree) => {
            let rows: usize = tree
                .rows
                .iter()
                .map(|r| {
                    sum_bytes(&[
                        r.guides.len(),
                        r.id.len(),
                        r.path.len(),
                        r.rel_path.len(),
                        r.name.len(),
                        r.icon.len(),
                        r.editing_text.len(),
                    ])
                })
                .fold(0usize, usize::saturating_add);
            let empty = tree.empty_list.as_ref().map_or(0, empty_list_staged_bytes);
            let close = tree
                .close_hint
                .as_ref()
                .map_or(0, |c| sum_bytes(&[c.id.len(), c.key.len(), c.label.len()]));
            sum_bytes(&[
                tree.selected_id.len(),
                tree.root.len(),
                tree.error_reason.len(),
                rows,
                empty,
                close,
            ])
        }
        Command::GuiStatusBar(bar) => status_bar_staged_bytes(bar),
        Command::GuiExtensionPanel(panel) => extension_panel_staged_bytes(panel),
        Command::GuiExtensionOverlay(overlay) => overlay
            .entries
            .iter()
            .map(|e| sum_bytes(&[e.extension.len(), e.overlay_id.len(), e.content.len()]))
            .fold(0usize, usize::saturating_add),
        Command::GuiNotifications(notifs) => notifs
            .notifications
            .iter()
            .map(|n| {
                let actions: usize = n
                    .actions
                    .iter()
                    .map(|a| sum_bytes(&[a.id.len(), a.label.len(), a.key.len()]))
                    .fold(0usize, usize::saturating_add);
                sum_bytes(&[
                    n.id.len(),
                    n.title.len(),
                    n.body.len(),
                    n.source.len(),
                    actions,
                ])
            })
            .fold(0usize, usize::saturating_add),
        Command::GuiObservatory(obs) => {
            let nodes: usize = obs
                .nodes
                .iter()
                .map(|n| sum_bytes(&[n.pid.len(), n.parent_pid.len(), n.name.len()]))
                .fold(0usize, usize::saturating_add);
            let sparks: usize = obs
                .sparklines
                .iter()
                .map(|s| s.pid.len())
                .fold(0usize, usize::saturating_add);
            nodes.saturating_add(sparks)
        }
        Command::GuiEditTimeline(tl) => {
            let entries: usize = tl
                .entries
                .iter()
                .map(|e| e.tool_name.len())
                .fold(0usize, usize::saturating_add);
            let files: usize = tl
                .files
                .iter()
                .map(|f| f.path.len())
                .fold(0usize, usize::saturating_add);
            let ids = match &tl.visibility {
                minga_wire::hand::gui_edit_timeline::TimelineVisibility::Hidden => 0,
                minga_wire::hand::gui_edit_timeline::TimelineVisibility::Visible {
                    entry_ids,
                    ..
                } => entry_ids
                    .iter()
                    .map(Vec::len)
                    .fold(0usize, usize::saturating_add),
            };
            sum_bytes(&[entries, files, ids])
        }
        Command::GuiTasksDrawer(td) => {
            let hints: usize = td
                .hints
                .iter()
                .map(|h| h.key.len().saturating_add(h.label.len()))
                .fold(0usize, usize::saturating_add);
            let rows: usize = td
                .rows
                .iter()
                .map(|r| {
                    let detail: usize = r
                        .detail
                        .iter()
                        .map(|d| d.text.len())
                        .fold(0usize, usize::saturating_add);
                    let actions: usize = r
                        .actions
                        .iter()
                        .map(|a| a.key.len().saturating_add(a.label.len()))
                        .fold(0usize, usize::saturating_add);
                    sum_bytes(&[
                        r.id.len(),
                        r.title.len(),
                        r.words.len(),
                        r.age.len(),
                        detail,
                        actions,
                    ])
                })
                .fold(0usize, usize::saturating_add);
            let view_lines: usize = td
                .view_lines
                .iter()
                .map(|l| l.text.len())
                .fold(0usize, usize::saturating_add);
            sum_bytes(&[
                td.name.len(),
                td.title.len(),
                td.note.len(),
                td.view_title.len(),
                td.prompt.len(),
                hints,
                rows,
                view_lines,
                empty_list_staged_bytes(&td.empty),
            ])
        }
        Command::GuiDiagnosticsDrawer(dd) => {
            let hints: usize = dd
                .hints
                .iter()
                .map(|h| h.key.len().saturating_add(h.label.len()))
                .fold(0usize, usize::saturating_add);
            let rows: usize = dd
                .rows
                .iter()
                .map(|r| sum_bytes(&[r.message.len(), r.location.len(), r.producer.len()]))
                .fold(0usize, usize::saturating_add);
            sum_bytes(&[
                dd.title.len(),
                hints,
                rows,
                empty_list_staged_bytes(&dd.empty),
            ])
        }
        Command::GuiOutputDrawer(od) => {
            let rows: usize = od
                .rows
                .iter()
                .map(|r| r.text.len())
                .fold(0usize, usize::saturating_add);
            sum_bytes(&[
                od.title.len(),
                od.query.len(),
                od.level_label.len(),
                od.subsystem_label.len(),
                rows,
            ])
        }
        Command::GuiQuickfixDrawer(qd) => {
            let hints: usize = qd
                .hints
                .iter()
                .map(|h| h.key.len().saturating_add(h.label.len()))
                .fold(0usize, usize::saturating_add);
            let rows: usize = qd
                .rows
                .iter()
                .map(|r| r.location.len().saturating_add(r.text.len()))
                .fold(0usize, usize::saturating_add);
            sum_bytes(&[qd.title.len(), hints, rows])
        }
        Command::GuiAgentQueue(q) => {
            let hints: usize = q
                .hints
                .iter()
                .map(|h| h.key.len().saturating_add(h.label.len()))
                .fold(0usize, usize::saturating_add);
            let rows = |list: &[minga_wire::generated::messages::AgentQueueRow]| -> usize {
                list.iter()
                    .map(|r| {
                        let attachments: usize = r
                            .attachments
                            .iter()
                            .map(|a| a.label.len())
                            .fold(0usize, usize::saturating_add);
                        sum_bytes(&[r.label.len(), r.preview.len(), attachments])
                    })
                    .fold(0usize, usize::saturating_add)
            };
            sum_bytes(&[
                q.record_id.len(),
                q.title.len(),
                q.summary.len(),
                q.removed_note.len(),
                hints,
                rows(&q.pending),
                rows(&q.removed),
                empty_list_staged_bytes(&q.empty),
            ])
        }
        Command::GuiSubagentPeek(peek) => {
            let steps: usize = peek
                .steps
                .iter()
                .map(|s| sum_bytes(&[s.token.len(), s.label.len(), s.report.len()]))
                .fold(0usize, usize::saturating_add);
            let panes: usize = peek
                .panes
                .iter()
                .map(|p| {
                    let siblings: usize = p
                        .siblings
                        .iter()
                        .map(|s| s.token.len().saturating_add(s.title.len()))
                        .fold(0usize, usize::saturating_add);
                    sum_bytes(&[
                        p.token.len(),
                        p.parent.len(),
                        p.title.len(),
                        p.elapsed.len(),
                        p.brief.len(),
                        p.result.len(),
                        p.prompt.len(),
                        siblings,
                    ])
                })
                .fold(0usize, usize::saturating_add);
            steps.saturating_add(panes)
        }
        Command::GuiActMenu(menu) => {
            let rows = |list: &[minga_wire::generated::messages::ActMenuRow]| -> usize {
                list.iter()
                    .map(|r| {
                        sum_bytes(&[
                            r.key.len(),
                            r.label.len(),
                            r.hint.len(),
                            r.detail.len(),
                            r.section.len(),
                        ])
                    })
                    .fold(0usize, usize::saturating_add)
            };
            sum_bytes(&[
                menu.title.len(),
                menu.query.len(),
                rows(&menu.lead),
                rows(&menu.rows),
            ])
        }
        Command::GuiAgentHelp(GuiAgentHelp::Visible(groups)) => groups
            .iter()
            .map(|g| {
                let bindings: usize = g
                    .bindings
                    .iter()
                    .map(|b| b.key.len().saturating_add(b.description.len()))
                    .fold(0usize, usize::saturating_add);
                g.title.len().saturating_add(bindings)
            })
            .fold(0usize, usize::saturating_add),
        Command::GuiGitStatus(git) => {
            let entries: usize = git
                .entries
                .iter()
                .map(|e| e.path.len())
                .fold(0usize, usize::saturating_add);
            sum_bytes(&[
                git.branch.len(),
                git.toast.message.len(),
                git.entry_base_path.len(),
                git.last_commit_message.len(),
                entries,
                empty_list_staged_bytes(&git.empty),
            ])
        }
        Command::GuiGutter(gutter) => {
            let entry_bytes = |list: Option<&Vec<GutterEntry>>| -> usize {
                list.map_or(0, |entries| {
                    entries
                        .iter()
                        .map(|e| e.sign_text.len())
                        .fold(0usize, usize::saturating_add)
                })
            };
            let labels = gutter.authorship_labels.as_ref().map_or(0, |items| {
                items
                    .iter()
                    .map(|l| l.label.len())
                    .fold(0usize, usize::saturating_add)
            });
            sum_bytes(&[
                entry_bytes(gutter.entries.as_ref()),
                entry_bytes(gutter.resident_overrides.as_ref()),
                labels,
            ])
        }
        Command::GuiEmptyState(minga_wire::hand::gui_empty_state::GuiEmptyState::Visible(home)) => {
            let sections: usize = home
                .sections
                .iter()
                .map(|s| {
                    let items: usize = s
                        .items
                        .iter()
                        .map(|i| {
                            sum_bytes(&[
                                i.id.len(),
                                i.label.len(),
                                i.detail.len(),
                                i.meta.len(),
                                i.jump_key.len(),
                                i.chord.len(),
                                i.icon.len(),
                                i.state.len(),
                            ])
                        })
                        .fold(0usize, usize::saturating_add);
                    sum_bytes(&[s.title.len(), s.empty.len(), items])
                })
                .fold(0usize, usize::saturating_add);
            sum_bytes(&[
                home.title.len(),
                home.path.len(),
                home.status.len(),
                home.note.len(),
                home.focused_id.len(),
                sections,
            ])
        }
        Command::GuiMenuBar(menu) => menu
            .items
            .iter()
            .map(|i| {
                sum_bytes(&[
                    i.path.len(),
                    i.label.len(),
                    i.section.len(),
                    i.command.len(),
                    i.platform_key.len(),
                ])
            })
            .fold(0usize, usize::saturating_add),
        Command::GuiSidebars(sidebars) => sidebars.active_id.len().saturating_add(
            sidebars
                .sidebars
                .iter()
                .map(|s| {
                    sum_bytes(&[
                        s.id.len(),
                        s.display_name.len(),
                        s.semantic_kind.len(),
                        s.icon.len(),
                    ])
                })
                .fold(0usize, usize::saturating_add),
        ),
        Command::GuiSearchState(search) => search.query.len(),
        Command::ClipboardWrite(write) => write.text.len(),
        Command::SetTitle(title) => title.title.len(),
        Command::ProtocolError(error) => error.message.len(),
        _ => 0,
    }
}
