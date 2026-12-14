//! Tool step rows, consecutive read/search grouping, retained-output/source/recovery controls,
//! and the Wave 4A-3 fallback for inline approval cards (`AgentToolCallCard.swift`).

use std::rc::Rc;
use std::sync::Arc;

use gtk::cairo;
use gtk::prelude::*;
use gtk4 as gtk;
use minga_model::design_tokens::SpineState;
use minga_wire::generated::enums::AgentApprovalDecision;
use minga_wire::hand::agent_conversation::{
    ApprovalCard, MessageBody, Offer, SourceLink, StyledLine, ToolCallFooter, ToolCallHeader,
    ToolStatus, TranscriptMessage,
};
use minga_wire::outbound::{ApprovalDecision, GuiAction};

use super::markdown;
use super::pane_label::{MARK_SIZE_PX, build_state_mark};
use crate::editor::columns::checked_text;
use crate::style::metrics::{self, TypeStep};
use crate::surface::IntentSink;

const MAX_PREVIEW_LINES: usize = 8;
const MAX_RESULT_HEIGHT_PX: i32 = 200;
/// `ConversationMetrics.stepMarkGap` (10 px).
const STEP_MARK_GAP: i32 = (metrics::spacing::MD + metrics::spacing::HAIRLINE) as i32;
/// `ConversationMetrics.toolStepMinHeight` (26 px).
const TOOL_STEP_MIN_HEIGHT_PX: i32 = 26;

/// Category for grouping consecutive finished read/search/list calls (`MingaEditor.Agent.ToolGroup`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ToolGroupKind {
    Read,
    Search,
    List,
}

/// Returns the group kind if `msg` is eligible to join a consecutive finished read/search group.
/// Calls that failed, are still running, or carry source/recovery/retained offers stay on their own row.
pub fn classify_groupable(msg: &TranscriptMessage) -> Option<ToolGroupKind> {
    let header = match &msg.body {
        MessageBody::ToolCall(call) => &call.header,
        MessageBody::StyledToolCall(call) => &call.header,
        _ => return None,
    };
    if header.status != ToolStatus::Complete || header.error {
        return None;
    }
    match header.name.as_slice() {
        b"read_file" => Some(ToolGroupKind::Read),
        b"grep" | b"find" => Some(ToolGroupKind::Search),
        b"list_directory" => Some(ToolGroupKind::List),
        _ => None,
    }
}

/// Formats the summary sentence for a run of consecutive finished read/search/list calls
/// (`"Read 3 files and searched for 2 patterns"`), matching `MingaEditor.Agent.ToolGroup.sentence/1`.
pub fn group_sentence(calls: &[Arc<TranscriptMessage>]) -> String {
    let mut reads = 0usize;
    let mut searches = 0usize;
    let mut lists = 0usize;
    for call in calls {
        match classify_groupable(call) {
            Some(ToolGroupKind::Read) => reads += 1,
            Some(ToolGroupKind::Search) => searches += 1,
            Some(ToolGroupKind::List) => lists += 1,
            None => {}
        }
    }
    sentence_from_counts(reads, searches, lists)
}

pub fn sentence_from_counts(reads: usize, searches: usize, lists: usize) -> String {
    let mut parts = Vec::with_capacity(3);
    if reads > 0 {
        parts.push(phrase("read", reads, "file"));
    }
    if searches > 0 {
        parts.push(phrase("searched for", searches, "pattern"));
    }
    if lists > 0 {
        parts.push(phrase("listed", lists, "folder"));
    }
    let joined = match parts.as_slice() {
        [] => return String::new(),
        [one] => one.clone(),
        [a, b] => format!("{a} and {b}"),
        [a, b, c] => format!("{a}, {b} and {c}"),
        _ => parts.join(", "),
    };
    capitalize_first(&joined)
}

fn phrase(verb: &str, count: usize, noun: &str) -> String {
    let suffix = if count == 1 { "" } else { "s" };
    format!("{verb} {count} {noun}{suffix}")
}

fn capitalize_first(text: &str) -> String {
    let mut chars = text.chars();
    let Some(first) = chars.next() else {
        return String::new();
    };
    let mut out: String = first.to_uppercase().collect();
    out.push_str(chars.as_str());
    out
}

/// Formats a tool call's elapsed duration (`AgentToolCallCard.durationLabel`).
pub fn duration_label(duration_ms: u32) -> Option<String> {
    if duration_ms == 0 {
        return None;
    }
    let seconds = f64::from(duration_ms) / 1000.0;
    if seconds < 10.0 {
        return Some(format!("{:.1} s", seconds.max(0.1)));
    }
    let whole = seconds.round() as u32;
    if whole < 60 {
        return Some(format!("{whole} s"));
    }
    let mins = whole / 60;
    let secs = whole % 60;
    if secs == 0 {
        Some(format!("{mins} min"))
    } else {
        Some(format!("{mins} min {secs} s"))
    }
}

/// Borrowed view over any of the 6 tool-call body variants.
pub struct ToolParts<'a> {
    pub header: &'a ToolCallHeader,
    pub result: Option<&'a [u8]>,
    pub result_lines: Option<&'a [StyledLine]>,
    pub footer: &'a ToolCallFooter,
    pub retained_output_offer: Option<Offer>,
    pub folder_recovery: Option<(Offer, &'a [u8], &'a [u8])>,
    pub source: Option<&'a SourceLink>,
}

pub fn extract_tool_parts(body: &MessageBody) -> Option<ToolParts<'_>> {
    match body {
        MessageBody::ToolCall(call) => Some(ToolParts {
            header: &call.header,
            result: Some(&call.result),
            result_lines: None,
            footer: &call.footer,
            retained_output_offer: None,
            folder_recovery: None,
            source: None,
        }),
        MessageBody::StyledToolCall(call) => Some(ToolParts {
            header: &call.header,
            result: None,
            result_lines: Some(&call.lines),
            footer: &call.footer,
            retained_output_offer: None,
            folder_recovery: None,
            source: None,
        }),
        MessageBody::ToolCallWithRetainedOutput {
            retained_output_offer,
            call,
        } => Some(ToolParts {
            header: &call.header,
            result: Some(&call.result),
            result_lines: None,
            footer: &call.footer,
            retained_output_offer: Some(*retained_output_offer),
            folder_recovery: None,
            source: None,
        }),
        MessageBody::StyledToolCallWithRetainedOutput {
            retained_output_offer,
            call,
        } => Some(ToolParts {
            header: &call.header,
            result: None,
            result_lines: Some(&call.lines),
            footer: &call.footer,
            retained_output_offer: Some(*retained_output_offer),
            folder_recovery: None,
            source: None,
        }),
        MessageBody::ToolCallWithFolderRecovery {
            folder_recovery_offer,
            action_label,
            key_hint,
            call,
        } => Some(ToolParts {
            header: &call.header,
            result: Some(&call.result),
            result_lines: None,
            footer: &call.footer,
            retained_output_offer: None,
            folder_recovery: Some((*folder_recovery_offer, action_label, key_hint)),
            source: None,
        }),
        MessageBody::ToolCallWithSource { source, call } => Some(ToolParts {
            header: &call.header,
            result: Some(&call.result),
            result_lines: None,
            footer: &call.footer,
            retained_output_offer: source.retained_output_offer,
            folder_recovery: None,
            source: Some(source),
        }),
        MessageBody::StyledToolCallWithSource { source, call } => Some(ToolParts {
            header: &call.header,
            result: None,
            result_lines: Some(&call.lines),
            footer: &call.footer,
            retained_output_offer: source.retained_output_offer,
            folder_recovery: None,
            source: Some(source),
        }),
        _ => None,
    }
}

pub fn total_duration_ms(calls: &[Arc<TranscriptMessage>]) -> u32 {
    calls
        .iter()
        .filter_map(|m| extract_tool_parts(&m.body))
        .fold(0u32, |acc, parts| {
            acc.saturating_add(parts.header.duration_ms)
        })
}

/// Returns the tool call's resolved state (`AgentToolCallCard.resolvedState`).
/// Uses `header.state` when non-zero, falling back to `status`/`error`.
pub fn resolved_state(header: &ToolCallHeader) -> SpineState {
    if let Some(explicit) = SpineState::from_wire(header.state) {
        return explicit;
    }
    if header.error || header.status == ToolStatus::Error {
        return SpineState::Failed;
    }
    if header.status == ToolStatus::Complete {
        return SpineState::Done;
    }
    SpineState::Working
}

const KNOWN_VERB_PREFIXES: &[&str] = &[
    "Approval expired for ",
    "Stopped while ",
    "Applying a diff to ",
    "Applied a diff to ",
    "Asking you a question",
    "Asked you a question",
    "Searching for ",
    "Searched for ",
    "Managing task ",
    "Managed task ",
    "You denied ",
    "Could not ",
    "Reading ",
    "Writing ",
    "Editing ",
    "Deleting ",
    "Listing ",
    "Finding ",
    "Running ",
    "Staging ",
    "Committing ",
    "Starting ",
    "Read ",
    "Wrote ",
    "Edited ",
    "Deleted ",
    "Listed ",
    "Found ",
    "Ran ",
    "Staged ",
    "Committed ",
    "Started ",
];

const COMPOUND_CLAUSE_PREFIXES: &[&str] = &[
    "Approval expired for ",
    "Stopped while ",
    "You denied ",
    "Could not ",
];

const INNER_VERB_PREFIXES: &[&str] = &[
    "applying a diff to ",
    "apply a diff to ",
    "searching for ",
    "search for ",
    "managing task ",
    "manage task ",
    "reading ",
    "writing ",
    "editing ",
    "deleting ",
    "listing ",
    "finding ",
    "running ",
    "staging ",
    "committing ",
    "starting ",
    "read ",
    "write ",
    "edit ",
    "delete ",
    "list ",
    "find ",
    "run ",
    "stage ",
    "commit ",
    "start ",
];

/// Strips matching enclosing backticks around shell/argument targets.
pub fn strip_enclosing_backticks(text: &str) -> &str {
    let trimmed = text.trim();
    if trimmed.len() >= 2 && trimmed.starts_with('`') && trimmed.ends_with('`') {
        &trimmed[1..trimmed.len() - 1]
    } else {
        trimmed
    }
}

/// Splits a BEAM-authored tool sentence into `(verb, target)`, stripping enclosing backticks around shell commands (`AgentToolCallCard.splitSentence`).
pub fn split_sentence(sentence: &str) -> (String, String) {
    let trimmed = sentence.trim();
    if trimmed.is_empty() {
        return (String::new(), String::new());
    }

    for &prefix in COMPOUND_CLAUSE_PREFIXES {
        if let Some(after_compound) = trimmed.strip_prefix(prefix) {
            for &inner in INNER_VERB_PREFIXES {
                if let Some(raw_target) = after_compound.strip_prefix(inner) {
                    let verb = format!("{prefix}{}", inner.trim_end());
                    let target = strip_enclosing_backticks(raw_target).to_string();
                    return (verb, target);
                }
            }
            return (
                prefix.trim().to_string(),
                strip_enclosing_backticks(after_compound).to_string(),
            );
        }
    }

    for &prefix in KNOWN_VERB_PREFIXES {
        if let Some(rest) = trimmed.strip_prefix(prefix) {
            if let Some(verb) = prefix.strip_suffix(' ') {
                return (
                    verb.to_string(),
                    strip_enclosing_backticks(rest).to_string(),
                );
            }
            return (prefix.to_string(), String::new());
        }
    }

    if let Some((verb, rest)) = trimmed.split_once(' ') {
        return (
            verb.to_string(),
            strip_enclosing_backticks(rest).to_string(),
        );
    }

    (trimmed.to_string(), String::new())
}

fn tool_sentence(header: &ToolCallHeader) -> String {
    let step = checked_text(&header.step);
    if !step.is_empty() {
        return step.into_owned();
    }
    let name = checked_text(&header.name);
    let summary = checked_text(&header.summary);
    if summary.is_empty() {
        name.into_owned()
    } else {
        format!("{name} {summary}")
    }
}

fn parts_has_detail(parts: &ToolParts<'_>) -> bool {
    let has_result = parts.result.is_some_and(|r| !r.is_empty())
        || parts.result_lines.is_some_and(|l| !l.is_empty());
    let has_preview = !parts.footer.preview_lines.is_empty();
    has_result || has_preview
}

/// Renders one tool call card (`AgentToolCallCard`).
pub fn render_tool_card(
    message_id: u32,
    parts: &ToolParts<'_>,
    actions_enabled: bool,
    sink: &IntentSink,
) -> gtk::Box {
    render_tool_card_in_rail(message_id, parts, actions_enabled, false, sink)
}

/// Renders one tool call card, optionally styled for inside a grouped activity rail (`inside_rail`).
pub fn render_tool_card_in_rail(
    message_id: u32,
    parts: &ToolParts<'_>,
    actions_enabled: bool,
    inside_rail: bool,
    sink: &IntentSink,
) -> gtk::Box {
    let root = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(metrics::spacing::XS as i32)
        .hexpand(true)
        .build();

    let state = resolved_state(parts.header);
    let sentence = tool_sentence(parts.header);
    let is_failed = state == SpineState::Failed;
    let has_detail = parts_has_detail(parts);
    let can_toggle = has_detail && actions_enabled && message_id != 0;
    let min_h = if inside_rail {
        metrics::conversation::RAIL_ROW_MIN_HEIGHT_PX as i32
    } else {
        TOOL_STEP_MIN_HEIGHT_PX
    };

    let mut row_classes: Vec<&str> = Vec::new();
    if inside_rail && state == SpineState::Working {
        row_classes.push("minga-agent-rail-row-working");
    }

    let row = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::SM as i32)
        .height_request(min_h)
        .hexpand(true)
        .css_classes(row_classes)
        .build();

    if let Some(source) = parts.source {
        let lead = build_step_lead(
            state,
            &sentence,
            inside_rail,
            false,
            parts.header.collapsed,
            parts.folder_recovery.is_some(),
        );
        if can_toggle {
            let btn = gtk::Button::builder()
                .child(&lead)
                .focus_on_click(false)
                .can_focus(false)
                .css_classes(["minga-agent-tool-row-btn"])
                .build();
            btn.set_cursor_from_name(Some("pointer"));
            let sink_toggle = sink.clone();
            btn.connect_clicked(move |_| {
                sink_toggle.action(GuiAction::AgentToolToggle { message_id });
            });
            row.append(&btn);
        } else {
            row.append(&lead);
        }

        let source_label = checked_text(&source.label);
        let source_btn = gtk::Button::builder()
            .label(source_label.as_ref())
            .focus_on_click(false)
            .can_focus(false)
            .sensitive(actions_enabled && message_id != 0)
            .css_classes(["minga-agent-source-link"])
            .build();
        source_btn.set_cursor_from_name(Some("pointer"));
        source_btn.update_property(&[gtk::accessible::Property::Label(&format!(
            "Open {source_label} in editor"
        ))]);
        let sink_src = sink.clone();
        let offer = source.offer;
        source_btn.connect_clicked(move |_| {
            sink_src.action(GuiAction::AgentOpenTranscriptSource {
                message_id,
                source_offer: offer,
            });
        });
        row.append(&source_btn);

        if can_toggle {
            let chevron_btn = gtk::Button::builder()
                .child(&build_chevron(parts.header.collapsed))
                .focus_on_click(false)
                .can_focus(false)
                .css_classes(["minga-agent-tool-chevron-btn"])
                .build();
            chevron_btn.set_cursor_from_name(Some("pointer"));
            chevron_btn.update_property(&[gtk::accessible::Property::Label(
                if parts.header.collapsed {
                    "Expand result"
                } else {
                    "Collapse result"
                },
            )]);
            let sink_chev = sink.clone();
            chevron_btn.connect_clicked(move |_| {
                sink_chev.action(GuiAction::AgentToolToggle { message_id });
            });
            row.append(&chevron_btn);
        }

        let spacer = gtk::Box::builder().hexpand(true).build();
        row.append(&spacer);
    } else {
        let lead = build_step_lead(
            state,
            &sentence,
            inside_rail,
            can_toggle,
            parts.header.collapsed,
            parts.folder_recovery.is_some(),
        );
        lead.set_hexpand(true);
        if can_toggle {
            let btn = gtk::Button::builder()
                .child(&lead)
                .hexpand(true)
                .focus_on_click(false)
                .can_focus(false)
                .css_classes(["minga-agent-tool-row-btn"])
                .build();
            btn.set_cursor_from_name(Some("pointer"));
            btn.update_property(&[gtk::accessible::Property::Label(&format!(
                "{}: {sentence}",
                state.token().word
            ))]);
            let sink_toggle = sink.clone();
            btn.connect_clicked(move |_| {
                sink_toggle.action(GuiAction::AgentToolToggle { message_id });
            });
            row.append(&btn);
        } else {
            row.append(&lead);
        }
    }

    append_row_trailing(&row, message_id, parts, state, actions_enabled, sink);
    root.append(&row);

    if let Some((offer, action_label, key_hint)) = parts.folder_recovery
        && actions_enabled
        && message_id != 0
    {
        let recovery_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .margin_start(MARK_SIZE_PX + STEP_MARK_GAP)
            .build();
        let label_str = checked_text(action_label);
        let btn = gtk::Button::builder()
            .label(label_str.as_ref())
            .focus_on_click(false)
            .can_focus(false)
            .css_classes(["minga-agent-recovery-btn"])
            .build();
        btn.set_cursor_from_name(Some("pointer"));
        let hint_str = checked_text(key_hint);
        if !hint_str.is_empty() {
            btn.set_tooltip_text(Some(hint_str.as_ref()));
        }
        let sink_rec = sink.clone();
        btn.connect_clicked(move |_| {
            sink_rec.action(GuiAction::AgentFolderRecovery {
                message_id,
                folder_recovery_offer: offer,
            });
        });
        recovery_row.append(&btn);

        if !hint_str.is_empty() {
            let hint_lbl = gtk::Label::builder()
                .label(hint_str.as_ref())
                .valign(gtk::Align::Center)
                .css_classes(["minga-agent-remedy-hint"])
                .build();
            recovery_row.append(&hint_lbl);
        }
        root.append(&recovery_row);
    }

    if !parts.header.collapsed && has_detail {
        root.append(&build_expanded_detail(parts, is_failed));
    }

    root
}

/// Parameters for rendering a grouped summary row of consecutive finished read/search calls.
pub struct ToolGroupView<'a> {
    pub group_id: u32,
    pub calls: &'a [Arc<TranscriptMessage>],
    pub sentence: &'a str,
    pub total_ms: u32,
    pub expanded: bool,
    pub actions_enabled: bool,
}

/// Renders a grouped summary row for 2+ consecutive finished read/search/list calls.
pub fn render_tool_group(
    view: &ToolGroupView<'_>,
    sink: &IntentSink,
    on_toggle_group: Rc<dyn Fn(u32)>,
) -> gtk::Box {
    let group_id = view.group_id;
    let calls = view.calls;
    let sentence = view.sentence;
    let total_ms = view.total_ms;
    let expanded = view.expanded;
    let actions_enabled = view.actions_enabled;
    let root = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(metrics::spacing::XS as i32)
        .hexpand(true)
        .build();

    let row = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::SM as i32)
        .height_request(TOOL_STEP_MIN_HEIGHT_PX)
        .hexpand(true)
        .build();

    let lead = build_step_lead(SpineState::Done, sentence, false, true, !expanded, false);
    lead.set_hexpand(true);

    let btn = gtk::Button::builder()
        .child(&lead)
        .hexpand(true)
        .focus_on_click(false)
        .can_focus(false)
        .css_classes(["minga-agent-tool-row-btn"])
        .build();
    btn.set_cursor_from_name(Some("pointer"));
    btn.update_property(&[gtk::accessible::Property::Label(&format!(
        "Done: {sentence}"
    ))]);
    btn.connect_clicked(move |_| {
        on_toggle_group(group_id);
    });
    row.append(&btn);

    if let Some(duration) = duration_label(total_ms) {
        let dur_lbl = gtk::Label::builder()
            .label(&duration)
            .valign(gtk::Align::Center)
            .css_classes(["minga-agent-tool-duration"])
            .build();
        dur_lbl.update_property(&[gtk::accessible::Property::Label(&format!(
            "took {duration}"
        ))]);
        row.append(&dur_lbl);
    }

    root.append(&row);

    if expanded {
        let children_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::XS as i32)
            .css_classes(["minga-agent-tool-group-children"])
            .build();
        for call in calls {
            if let Some(parts) = extract_tool_parts(&call.body) {
                children_box.append(&render_tool_card(call.id, &parts, actions_enabled, sink));
            }
        }
        root.append(&children_box);
    }

    root
}

/// Compact non-crashing fallback for `MessageBody::ApprovalToolCall` until Wave 4A-3 lands `approval_card.rs`.
pub fn render_approval_fallback(
    _message_id: u32,
    card: &ApprovalCard,
    actions_enabled: bool,
    sink: &IntentSink,
) -> gtk::Box {
    let root = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(metrics::spacing::SM as i32)
        .hexpand(true)
        .css_classes(["minga-agent-approval-fallback"])
        .build();

    let header = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::SM as i32)
        .build();
    header.append(&build_state_mark(SpineState::NeedsYou, MARK_SIZE_PX));
    let summary = checked_text(&card.summary);
    let title = gtk::Label::builder()
        .label(summary.as_ref())
        .xalign(0.0)
        .wrap(true)
        .wrap_mode(gtk::pango::WrapMode::WordChar)
        .hexpand(true)
        .css_classes(["minga-text-emphasis", "minga-semibold"])
        .build();
    header.append(&title);
    root.append(&header);

    if !card.preview_lines.is_empty() {
        let preview_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::HAIRLINE as i32)
            .css_classes(["minga-agent-tool-detail"])
            .build();
        for line_bytes in card.preview_lines.iter().take(MAX_PREVIEW_LINES) {
            let line = checked_text(line_bytes);
            let cls = preview_line_class(line.as_ref());
            let lbl = gtk::Label::builder()
                .label(line.as_ref())
                .xalign(0.0)
                .ellipsize(gtk::pango::EllipsizeMode::End)
                .css_classes([cls])
                .build();
            preview_box.append(&lbl);
        }
        root.append(&preview_box);
    }

    for access in &card.access_lines {
        let text = checked_text(access);
        if !text.is_empty() {
            let lbl = gtk::Label::builder()
                .label(text.as_ref())
                .xalign(0.0)
                .wrap(true)
                .wrap_mode(gtk::pango::WrapMode::WordChar)
                .css_classes(["minga-text-small", "minga-muted"])
                .build();
            root.append(&lbl);
        }
    }

    if !card.actions.is_empty() {
        let btn_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .build();
        for (idx, action) in card.actions.iter().enumerate() {
            let Some(decision) = map_approval_decision(action.decision) else {
                continue;
            };
            let label = checked_text(&action.label);
            let key = checked_text(&action.key);
            let btn_text = if key.is_empty() {
                label.into_owned()
            } else {
                format!("{label} ({key})")
            };
            let class = if idx == 0 {
                "minga-agent-approval-primary"
            } else {
                "minga-agent-approval-action"
            };
            let btn = gtk::Button::builder()
                .label(&btn_text)
                .focus_on_click(false)
                .can_focus(false)
                .sensitive(actions_enabled)
                .css_classes([class])
                .build();
            btn.set_cursor_from_name(Some("pointer"));
            let sink_act = sink.clone();
            let session_id = card.session_id.clone();
            let request_id = card.request_id.clone();
            let tool_call_id = card.tool_call_id.clone();
            btn.connect_clicked(move |_| {
                sink_act.action(GuiAction::AgentToolApproval {
                    session_id: session_id.clone(),
                    request_id: request_id.clone(),
                    tool_call_id: tool_call_id.clone(),
                    decision,
                });
            });
            btn_row.append(&btn);
        }
        root.append(&btn_row);
    }

    root
}

fn map_approval_decision(decision: AgentApprovalDecision) -> Option<ApprovalDecision> {
    match decision {
        AgentApprovalDecision::Approve => Some(ApprovalDecision::Approve),
        AgentApprovalDecision::ApproveSession => Some(ApprovalDecision::ApproveSession),
        AgentApprovalDecision::ApproveTurn => Some(ApprovalDecision::ApproveTurn),
        AgentApprovalDecision::Reject => Some(ApprovalDecision::Reject),
        AgentApprovalDecision::ApproveRuleSession => Some(ApprovalDecision::ApproveRuleSession),
        AgentApprovalDecision::ApproveRuleProject => Some(ApprovalDecision::ApproveRuleProject),
        AgentApprovalDecision::Unknown => None,
    }
}

fn build_step_lead(
    state: SpineState,
    sentence: &str,
    inside_rail: bool,
    show_chevron: bool,
    collapsed: bool,
    wrap_sentence: bool,
) -> gtk::Box {
    let lead = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(STEP_MARK_GAP)
        .build();
    let mark: gtk::Widget = if inside_rail && state == SpineState::Done {
        build_rail_check_mark(true).upcast()
    } else if inside_rail && state == SpineState::Failed {
        build_rail_xmark().upcast()
    } else {
        build_state_mark(state, MARK_SIZE_PX).upcast()
    };
    lead.append(&mark);

    let text_box = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::SM as i32)
        .build();

    let state_class = match state {
        SpineState::Working => "minga-agent-step-working",
        SpineState::Failed => "minga-agent-step-failed",
        SpineState::Done | SpineState::Stopped | SpineState::NeedsYou | SpineState::Waiting => {
            "minga-agent-step-idle"
        }
    };

    if wrap_sentence {
        let lbl = gtk::Label::builder()
            .label(sentence)
            .xalign(0.0)
            .valign(gtk::Align::Center)
            .wrap(true)
            .css_classes(["minga-agent-tool-sentence", state_class])
            .build();
        text_box.append(&lbl);
    } else {
        let (verb, target) = split_sentence(sentence);
        let pair = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .valign(gtk::Align::Center)
            .build();

        let verb_lbl = gtk::Label::builder()
            .label(&verb)
            .xalign(0.0)
            .valign(gtk::Align::Center)
            .single_line_mode(true)
            .css_classes([
                "minga-agent-tool-sentence",
                "minga-agent-tool-verb",
                state_class,
            ])
            .build();
        pair.append(&verb_lbl);

        if !target.is_empty() {
            let target_lbl = gtk::Label::builder()
                .label(&target)
                .xalign(0.0)
                .valign(gtk::Align::Center)
                .single_line_mode(true)
                .ellipsize(gtk::pango::EllipsizeMode::Middle)
                .css_classes([
                    "minga-text-body",
                    "monospace",
                    "minga-agent-tool-target",
                    state_class,
                ])
                .build();
            pair.append(&target_lbl);
        }
        text_box.append(&pair);
    }

    if show_chevron {
        text_box.append(&build_chevron(collapsed));
    }
    lead.append(&text_box);
    lead
}

fn append_row_trailing(
    row: &gtk::Box,
    message_id: u32,
    parts: &ToolParts<'_>,
    state: SpineState,
    actions_enabled: bool,
    sink: &IntentSink,
) {
    if let Some(offer) = parts.retained_output_offer
        && actions_enabled
        && message_id != 0
    {
        let btn = gtk::Button::builder()
            .child(&build_retained_output_icon())
            .focus_on_click(false)
            .can_focus(false)
            .css_classes(["minga-agent-tool-icon-btn"])
            .build();
        btn.set_cursor_from_name(Some("pointer"));
        btn.set_tooltip_text(Some("Read retained output"));
        btn.update_property(&[gtk::accessible::Property::Label("Read retained output")]);
        let sink_ret = sink.clone();
        btn.connect_clicked(move |_| {
            sink_ret.action(GuiAction::AgentReadRetainedOutput {
                message_id,
                retained_output_offer: offer,
            });
        });
        row.append(&btn);
    }

    if state != SpineState::Working
        && let Some(duration) = duration_label(parts.header.duration_ms)
    {
        let dur_lbl = gtk::Label::builder()
            .label(&duration)
            .valign(gtk::Align::Center)
            .css_classes(["minga-agent-tool-duration"])
            .build();
        dur_lbl.update_property(&[gtk::accessible::Property::Label(&format!(
            "took {duration}"
        ))]);
        row.append(&dur_lbl);
    }
}

fn build_expanded_detail(parts: &ToolParts<'_>, is_failed: bool) -> gtk::Box {
    let mut classes = vec!["minga-agent-tool-detail"];
    if is_failed {
        classes.push("minga-agent-tool-detail-failed");
    }
    let detail = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(metrics::spacing::XS as i32)
        .css_classes(classes)
        .build();

    if !parts.footer.preview_lines.is_empty() {
        let preview_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::HAIRLINE as i32)
            .build();
        for line_bytes in parts.footer.preview_lines.iter().take(MAX_PREVIEW_LINES) {
            let line = checked_text(line_bytes);
            let cls = preview_line_class(line.as_ref());
            let lbl = gtk::Label::builder()
                .label(line.as_ref())
                .xalign(0.0)
                .ellipsize(gtk::pango::EllipsizeMode::End)
                .css_classes([cls])
                .build();
            preview_box.append(&lbl);
        }
        detail.append(&preview_box);
    }

    if let Some(lines) = parts.result_lines
        && !lines.is_empty()
    {
        let lines_box = markdown::render_styled_lines(lines, TypeStep::Body, true, false);
        detail.append(&scroll_result_box(&lines_box));
    } else if let Some(bytes) = parts.result
        && !bytes.is_empty()
    {
        let text = checked_text(bytes);
        let lbl = gtk::Label::builder()
            .label(text.as_ref())
            .xalign(0.0)
            .yalign(0.0)
            .selectable(true)
            .css_classes(["minga-agent-tool-result"])
            .build();
        detail.append(&scroll_result_box(&lbl));
    }

    detail
}

fn scroll_result_box(child: &impl IsA<gtk::Widget>) -> gtk::ScrolledWindow {
    gtk::ScrolledWindow::builder()
        .hscrollbar_policy(gtk::PolicyType::Automatic)
        .vscrollbar_policy(gtk::PolicyType::Automatic)
        .propagate_natural_height(true)
        .max_content_height(MAX_RESULT_HEIGHT_PX)
        .hexpand(true)
        .child(child)
        .build()
}

fn preview_line_class(line: &str) -> &'static str {
    if line.starts_with('+') {
        "minga-agent-tool-preview-add"
    } else if line.starts_with('-') {
        "minga-agent-tool-preview-del"
    } else {
        "minga-agent-tool-preview"
    }
}

/// Crisp vector checkmark inside a 12x12 box (`muted` for settled rail steps, `done` alpha 0.65 for rail headers).
pub fn build_rail_check_mark(muted: bool) -> gtk::DrawingArea {
    let class = if muted {
        "minga-muted"
    } else {
        "minga-agent-rail-done-mark"
    };
    let area = gtk::DrawingArea::builder()
        .content_width(MARK_SIZE_PX)
        .content_height(MARK_SIZE_PX)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .css_classes([class])
        .build();
    area.set_draw_func(|widget, cr, width, height| {
        let rgba = widget.color();
        cr.set_source_rgba(
            f64::from(rgba.red()),
            f64::from(rgba.green()),
            f64::from(rgba.blue()),
            f64::from(rgba.alpha()),
        );
        let _ = cr.save();
        cr.scale(f64::from(width) / 12.0, f64::from(height) / 12.0);
        cr.set_line_width(1.5);
        cr.set_line_cap(cairo::LineCap::Round);
        cr.set_line_join(cairo::LineJoin::Round);
        cr.move_to(2.4, 6.2);
        cr.line_to(4.8, 8.6);
        cr.line_to(9.6, 3.6);
        let _ = cr.stroke();
        let _ = cr.restore();
    });
    area
}

/// Crisp vector xmark inside a 12x12 box for failed rail steps and rail headers.
pub fn build_rail_xmark() -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(MARK_SIZE_PX)
        .content_height(MARK_SIZE_PX)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .css_classes(["minga-role-failure"])
        .build();
    area.set_draw_func(|widget, cr, width, height| {
        let rgba = widget.color();
        cr.set_source_rgba(
            f64::from(rgba.red()),
            f64::from(rgba.green()),
            f64::from(rgba.blue()),
            f64::from(rgba.alpha()),
        );
        let _ = cr.save();
        cr.scale(f64::from(width) / 12.0, f64::from(height) / 12.0);
        cr.set_line_width(1.5);
        cr.set_line_cap(cairo::LineCap::Round);
        cr.set_line_join(cairo::LineJoin::Round);
        cr.move_to(3.0, 3.0);
        cr.line_to(9.0, 9.0);
        cr.move_to(9.0, 3.0);
        cr.line_to(3.0, 9.0);
        let _ = cr.stroke();
        let _ = cr.restore();
    });
    area
}

/// Crisp vector chevron (`▸` when collapsed, `▾` when expanded).
pub fn build_chevron(collapsed: bool) -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(10)
        .content_height(10)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .css_classes(["minga-muted"])
        .build();
    area.set_draw_func(move |widget, cr, width, height| {
        let rgba = widget.color();
        cr.set_source_rgba(
            f64::from(rgba.red()),
            f64::from(rgba.green()),
            f64::from(rgba.blue()),
            f64::from(rgba.alpha()),
        );
        let _ = cr.save();
        cr.scale(f64::from(width) / 10.0, f64::from(height) / 10.0);
        cr.set_line_width(1.3);
        cr.set_line_cap(cairo::LineCap::Round);
        cr.set_line_join(cairo::LineJoin::Round);
        if collapsed {
            cr.move_to(3.5, 2.0);
            cr.line_to(6.5, 5.0);
            cr.line_to(3.5, 8.0);
        } else {
            cr.move_to(2.0, 3.5);
            cr.line_to(5.0, 6.5);
            cr.line_to(8.0, 3.5);
        }
        let _ = cr.stroke();
        let _ = cr.restore();
    });
    area
}

/// Document-with-magnifier icon for retained output (`doc.text.magnifyingglass`).
fn build_retained_output_icon() -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(14)
        .content_height(14)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .build();
    area.set_draw_func(|widget, cr, width, height| {
        let rgba = widget.color();
        cr.set_source_rgba(
            f64::from(rgba.red()),
            f64::from(rgba.green()),
            f64::from(rgba.blue()),
            f64::from(rgba.alpha()),
        );
        let _ = cr.save();
        cr.scale(f64::from(width) / 16.0, f64::from(height) / 16.0);
        cr.set_line_width(1.35);
        cr.set_line_cap(cairo::LineCap::Round);
        cr.set_line_join(cairo::LineJoin::Round);
        // Document outline
        cr.move_to(3.5, 1.8);
        cr.line_to(9.5, 1.8);
        cr.line_to(12.5, 4.8);
        cr.line_to(12.5, 14.2);
        cr.line_to(3.5, 14.2);
        cr.close_path();
        let _ = cr.stroke();
        cr.move_to(9.5, 1.8);
        cr.line_to(9.5, 4.8);
        cr.line_to(12.5, 4.8);
        let _ = cr.stroke();
        // Text lines
        cr.move_to(5.5, 7.2);
        cr.line_to(10.5, 7.2);
        cr.move_to(5.5, 9.6);
        cr.line_to(8.5, 9.6);
        let _ = cr.stroke();
        let _ = cr.restore();
    });
    area
}

#[cfg(test)]
mod tests {
    use minga_wire::hand::agent_conversation::{AutoApproval, PreviewKind, ToolCall};

    use super::*;

    fn tool_msg(
        id: u32,
        name: &[u8],
        status: ToolStatus,
        duration_ms: u32,
    ) -> Arc<TranscriptMessage> {
        Arc::new(TranscriptMessage {
            id,
            body: MessageBody::ToolCall(ToolCall {
                header: ToolCallHeader {
                    status,
                    error: status == ToolStatus::Error,
                    collapsed: true,
                    duration_ms,
                    name: name.to_vec(),
                    summary: Vec::new(),
                    state: 6,
                    step: format!("Step {id}").into_bytes(),
                },
                result: Vec::new(),
                footer: ToolCallFooter {
                    auto_approved: AutoApproval::No,
                    preview_kind: PreviewKind::Args,
                    preview_lines: Vec::new(),
                },
            }),
        })
    }

    #[test]
    fn duration_label_matches_macos_formatting() {
        assert_eq!(duration_label(0), None);
        assert_eq!(duration_label(40), Some("0.1 s".to_string()));
        assert_eq!(duration_label(3400), Some("3.4 s".to_string()));
        assert_eq!(duration_label(12000), Some("12 s".to_string()));
        assert_eq!(duration_label(120_000), Some("2 min".to_string()));
        assert_eq!(duration_label(125_000), Some("2 min 5 s".to_string()));
    }

    #[test]
    fn group_sentence_formats_reads_searches_and_lists() {
        let calls = vec![
            tool_msg(1, b"read_file", ToolStatus::Complete, 50),
            tool_msg(2, b"read_file", ToolStatus::Complete, 70),
            tool_msg(3, b"read_file", ToolStatus::Complete, 80),
            tool_msg(4, b"grep", ToolStatus::Complete, 100),
            tool_msg(5, b"find", ToolStatus::Complete, 100),
        ];
        assert_eq!(
            group_sentence(&calls),
            "Read 3 files and searched for 2 patterns"
        );
        assert_eq!(total_duration_ms(&calls), 400);

        assert_eq!(
            sentence_from_counts(1, 0, 1),
            "Read 1 file and listed 1 folder"
        );
        assert_eq!(sentence_from_counts(0, 1, 0), "Searched for 1 pattern");
        assert_eq!(
            sentence_from_counts(2, 1, 2),
            "Read 2 files, searched for 1 pattern and listed 2 folders"
        );
    }

    #[test]
    fn classify_groupable_excludes_running_failed_and_source_calls() {
        assert_eq!(
            classify_groupable(&tool_msg(1, b"read_file", ToolStatus::Complete, 10)),
            Some(ToolGroupKind::Read)
        );
        assert_eq!(
            classify_groupable(&tool_msg(2, b"read_file", ToolStatus::Running, 0)),
            None
        );
        assert_eq!(
            classify_groupable(&tool_msg(3, b"read_file", ToolStatus::Error, 10)),
            None
        );
        assert_eq!(
            classify_groupable(&tool_msg(4, b"bash", ToolStatus::Complete, 10)),
            None
        );
    }

    #[test]
    fn split_sentence_splits_verbs_compound_clauses_and_strips_backticks() {
        assert_eq!(
            split_sentence("Reading lib/foo.ex"),
            ("Reading".to_string(), "lib/foo.ex".to_string())
        );
        assert_eq!(
            split_sentence("Running `cargo test --lib`"),
            ("Running".to_string(), "cargo test --lib".to_string())
        );
        assert_eq!(
            split_sentence("Stopped while editing lib/bar.ex"),
            (
                "Stopped while editing".to_string(),
                "lib/bar.ex".to_string()
            )
        );
        assert_eq!(
            split_sentence("Could not run `git status`"),
            ("Could not run".to_string(), "git status".to_string())
        );
        assert_eq!(
            split_sentence("Asked you a question"),
            ("Asked you a question".to_string(), String::new())
        );
    }

    #[test]
    fn resolved_state_prefers_explicit_wire_state_and_falls_back() {
        let mut h = ToolCallHeader {
            status: ToolStatus::Running,
            error: false,
            collapsed: true,
            duration_ms: 0,
            name: b"read_file".to_vec(),
            summary: Vec::new(),
            state: 6, // Done
            step: Vec::new(),
        };
        assert_eq!(resolved_state(&h), SpineState::Done);

        h.state = 0;
        assert_eq!(resolved_state(&h), SpineState::Working);
        h.status = ToolStatus::Complete;
        assert_eq!(resolved_state(&h), SpineState::Done);
        h.error = true;
        assert_eq!(resolved_state(&h), SpineState::Failed);
    }

    #[test]
    fn resolved_state_honors_beam_state_across_all_protocol_tool_statuses() {
        let cases = [
            (ToolStatus::Running, 1u8, SpineState::Working),
            (ToolStatus::Complete, 6u8, SpineState::Done),
            (ToolStatus::Error, 5u8, SpineState::Failed),
            (ToolStatus::Denied, 5u8, SpineState::Failed),
            (ToolStatus::Cancelled, 4u8, SpineState::Stopped),
            (ToolStatus::ApprovalExpired, 5u8, SpineState::Failed),
        ];
        for (status, state_wire, expected) in cases {
            let h = ToolCallHeader {
                status,
                error: false,
                collapsed: true,
                duration_ms: 0,
                name: b"shell".to_vec(),
                summary: Vec::new(),
                state: state_wire,
                step: b"BEAM-authored step".to_vec(),
            };
            assert_eq!(resolved_state(&h), expected);
            assert_eq!(tool_sentence(&h), "BEAM-authored step");
        }
    }
}
