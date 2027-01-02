//! Tool step rows, retained-output/source/recovery controls, and the Wave 4A-3 fallback for
//! inline approval cards (`AgentToolCallCard.swift`).

use std::cell::RefCell;
use std::rc::Rc;

use gtk::prelude::*;
use gtk::{cairo, glib};
use gtk4 as gtk;
use minga_model::design_tokens::SpineState;
use minga_wire::generated::enums::AgentApprovalDecision;
use minga_wire::generated::messages::AgentTranscriptEntryDetails;
use minga_wire::hand::agent_conversation::{
    ApprovalCard, MessageBody, Offer, SourceLink, StyledLine, ToolCallFooter, ToolCallHeader,
    ToolStatus,
};
use minga_wire::outbound::{ApprovalDecision, GuiAction};

use super::markdown;
use super::pane_label::{MARK_SIZE_PX, build_state_mark};
use crate::editor::columns::checked_text;
use crate::style::metrics::{self, TypeStep};
use crate::style::motion;
use crate::surface::IntentSink;

const MAX_PREVIEW_LINES: usize = 8;
const MAX_RESULT_HEIGHT_PX: i32 = 200;
/// `ConversationMetrics.stepMarkGap` (10 px).
const STEP_MARK_GAP: i32 = (metrics::spacing::MD + metrics::spacing::HAIRLINE) as i32;
/// `ConversationMetrics.toolStepMinHeight` (26 px).
const TOOL_STEP_MIN_HEIGHT_PX: i32 = 26;

/// Line diff counts for a completed edit tool step or edit approval card (`AgentToolCallCard.swift`, `AgentLineDiffCountLabel`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct LineDiffCounts {
    pub added: u32,
    pub removed: u32,
}

/// Companion `0xB9` metadata rendered on one tool call step.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ToolStepMeta {
    pub diff_counts: Option<LineDiffCounts>,
    pub started_at_unix_ms: u64,
    pub stop_key: String,
    pub reference_now_unix_ms: Option<u64>,
}

/// Extracts exact diff counts from companion `0xB9` entry details when `has_diff` is set.
#[must_use]
pub fn extract_diff_counts(detail: Option<&AgentTranscriptEntryDetails>) -> Option<LineDiffCounts> {
    detail.filter(|d| d.has_diff != 0).map(|d| LineDiffCounts {
        added: d.lines_added,
        removed: d.lines_removed,
    })
}

/// Formats a running tool step's elapsed duration (`AgentToolRunningMetadata.elapsedLabel`).
#[must_use]
pub fn running_elapsed_label(started_at_unix_ms: u64, now_unix_ms: u64) -> String {
    let elapsed_secs = now_unix_ms.saturating_sub(started_at_unix_ms) / 1_000;
    if elapsed_secs < 60 {
        format!("{elapsed_secs} s")
    } else if elapsed_secs.is_multiple_of(60) {
        format!("{} min", elapsed_secs / 60)
    } else {
        format!("{} min {} s", elapsed_secs / 60, elapsed_secs % 60)
    }
}

/// Returns whether a running tool step should attach a live 1-second GLib elapsed timer.
#[must_use]
pub fn should_schedule_running_timer(
    started_at_unix_ms: u64,
    storyboard_mode: bool,
    reduce_motion: bool,
    reference_now_unix_ms: Option<u64>,
) -> bool {
    started_at_unix_ms > 0 && !storyboard_mode && !reduce_motion && reference_now_unix_ms.is_none()
}

fn current_unix_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .ok()
        .and_then(|d| u64::try_from(d.as_millis()).ok())
        .unwrap_or(0)
}

/// Builds the shared green `+N` and red `−M` diff count widget (`AgentLineDiffCountLabel`).
pub fn build_line_diff_counts_label(counts: LineDiffCounts, inside_rail: bool) -> gtk::Box {
    let classes = if inside_rail {
        vec!["minga-agent-diff-counts", "minga-agent-diff-counts-rail"]
    } else {
        vec!["minga-agent-diff-counts"]
    };
    let spacing = if inside_rail {
        metrics::spacing::SM as i32
    } else {
        metrics::spacing::XS as i32
    };
    let container = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(spacing)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Group)
        .css_classes(classes)
        .build();
    container.update_property(&[gtk::accessible::Property::Label(&format!(
        "{} lines added, {} lines removed",
        counts.added, counts.removed
    ))]);

    let added_classes = if inside_rail {
        vec!["minga-agent-diff-added", "minga-agent-diff-added-pill"]
    } else {
        vec!["minga-agent-diff-added"]
    };
    let added_lbl = gtk::Label::builder()
        .label(format!("+{}", counts.added))
        .single_line_mode(true)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .css_classes(added_classes)
        .build();
    let removed_lbl = gtk::Label::builder()
        .label(format!("\u{2212}{}", counts.removed))
        .single_line_mode(true)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .css_classes(["minga-agent-diff-removed"])
        .build();

    container.append(&added_lbl);
    container.append(&removed_lbl);
    container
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
    "Couldn’t ",
    "Could not ",
    "Reading ",
    "Writing ",
    "Editing ",
    "Deleting ",
    "Listing ",
    "Finding ",
    "Fetching ",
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
    "Fetched ",
    "Ran ",
    "Staged ",
    "Committed ",
    "Started ",
];

const COMPOUND_CLAUSE_PREFIXES: &[&str] = &[
    "Approval expired for ",
    "Stopped before ",
    "Stopped while ",
    "Waiting to ",
    "You denied ",
    "Couldn’t ",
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
    "fetching ",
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
    "fetch ",
    "run ",
    "stage ",
    "commit ",
    "start ",
];

/// Parsed verb, literal target, trailing status suffix, and whether the target is a shell command (`AgentToolCallCard.ToolSentenceParts`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ToolSentenceParts {
    pub verb: String,
    pub target: String,
    pub suffix: String,
    pub is_command: bool,
}

/// Returns whether a tool name represents a shell/command invocation.
pub fn is_command_tool(name: &str) -> bool {
    matches!(
        name.trim().to_ascii_lowercase().as_str(),
        "shell" | "bash" | "run_command"
    )
}

/// Strips matching enclosing backticks around shell/argument targets when there is no trailing suffix.
pub fn strip_enclosing_backticks(text: &str) -> &str {
    let trimmed = text.trim();
    if let Some(after_open) = trimmed.strip_prefix('`')
        && let Some(closing) = after_open.rfind('`')
    {
        let suffix = &after_open[closing + 1..];
        if suffix.is_empty() {
            return &after_open[..closing];
        }
    }
    trimmed
}

fn extract_backticked_target(text: &str) -> (String, String, bool) {
    let trimmed = text.trim();
    if let Some(after_open) = trimmed.strip_prefix('`')
        && let Some(closing) = after_open.rfind('`')
    {
        let suffix = &after_open[closing + 1..];
        if suffix.is_empty() || suffix.starts_with(" · ") {
            return (after_open[..closing].to_string(), suffix.to_string(), true);
        }
    }
    (trimmed.to_string(), String::new(), false)
}

fn make_sentence_parts(verb: String, raw_target: &str, command_tool: bool) -> ToolSentenceParts {
    if !command_tool {
        return ToolSentenceParts {
            verb,
            target: raw_target.trim().to_string(),
            suffix: String::new(),
            is_command: false,
        };
    }
    let (target, suffix, _was_backticked) = extract_backticked_target(raw_target);
    if target.trim().is_empty() {
        return ToolSentenceParts {
            verb,
            target: String::new(),
            suffix,
            is_command: false,
        };
    }
    ToolSentenceParts {
        verb,
        target,
        suffix,
        is_command: true,
    }
}

/// Splits a BEAM-authored tool sentence into verb, literal target, status suffix, and command flag (`AgentToolCallCard.splitSentenceParts`).
pub fn split_sentence_parts(sentence: &str, tool_name: &str) -> ToolSentenceParts {
    let trimmed = sentence.trim();
    if trimmed.is_empty() {
        return ToolSentenceParts {
            verb: String::new(),
            target: String::new(),
            suffix: String::new(),
            is_command: false,
        };
    }
    let command_tool = is_command_tool(tool_name);

    for &prefix in COMPOUND_CLAUSE_PREFIXES {
        if let Some(after_compound) = trimmed.strip_prefix(prefix) {
            for &inner in INNER_VERB_PREFIXES {
                let bare_inner = inner.trim_end();
                if after_compound == bare_inner {
                    return ToolSentenceParts {
                        verb: trimmed.to_string(),
                        target: String::new(),
                        suffix: String::new(),
                        is_command: false,
                    };
                }
                if let Some(raw_target) = after_compound.strip_prefix(inner) {
                    let verb = format!("{prefix}{bare_inner}");
                    return make_sentence_parts(verb, raw_target, command_tool);
                }
            }
            return make_sentence_parts(prefix.trim().to_string(), after_compound, command_tool);
        }
    }

    for &prefix in KNOWN_VERB_PREFIXES {
        if let Some(rest) = trimmed.strip_prefix(prefix) {
            if let Some(verb) = prefix.strip_suffix(' ') {
                return make_sentence_parts(verb.to_string(), rest, command_tool);
            }
            return ToolSentenceParts {
                verb: prefix.to_string(),
                target: String::new(),
                suffix: String::new(),
                is_command: false,
            };
        }
    }

    if let Some((verb, rest)) = trimmed.split_once(' ') {
        return make_sentence_parts(verb.to_string(), rest, command_tool);
    }

    ToolSentenceParts {
        verb: trimmed.to_string(),
        target: String::new(),
        suffix: String::new(),
        is_command: false,
    }
}

/// Splits a BEAM-authored tool sentence into `(verb, target)`, stripping enclosing backticks around shell commands (`AgentToolCallCard.splitSentence`).
pub fn split_sentence(sentence: &str) -> (String, String) {
    let parts = split_sentence_parts(sentence, "");
    let (inner, inner_suffix, _) = extract_backticked_target(&parts.target);
    let target = format!("{inner}{inner_suffix}{}", parts.suffix);
    (parts.verb, target)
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

fn full_command_detail(parts: &ToolParts<'_>) -> Option<String> {
    let tool_name = checked_text(&parts.header.name);
    if !is_command_tool(tool_name.as_ref()) {
        return None;
    }
    let summary = checked_text(&parts.header.summary);
    let trimmed = summary.trim();
    if trimmed.is_empty() {
        return None;
    }
    let expected_line = format!("$ {trimmed}");
    if parts.footer.preview_lines.is_empty() {
        let sentence = tool_sentence(parts.header);
        let sentence_parts = split_sentence_parts(&sentence, tool_name.as_ref());
        if trimmed.contains('\n') || trimmed != sentence_parts.target {
            return Some(expected_line);
        }
        return None;
    }
    // Only replace a preview line clipped at ToolApproval's 300-char cap; keep complete literal previews intact.
    if let Some(first_bytes) = parts.footer.preview_lines.first() {
        let first = checked_text(first_bytes);
        if first.starts_with("$ ") && first.ends_with("...") && first.chars().count() == 300 {
            return Some(expected_line);
        }
    }
    None
}

fn expanded_preview_lines(parts: &ToolParts<'_>) -> (Vec<String>, bool) {
    if let Some(full_line) = full_command_detail(parts) {
        let mut lines = vec![full_line];
        let skip = parts
            .footer
            .preview_lines
            .first()
            .is_some_and(|b| checked_text(b).starts_with("$ "));
        let start = usize::from(skip);
        for bytes in parts.footer.preview_lines.iter().skip(start) {
            lines.push(checked_text(bytes).into_owned());
        }
        return (lines, true);
    }
    let lines = parts
        .footer
        .preview_lines
        .iter()
        .take(MAX_PREVIEW_LINES)
        .map(|b| checked_text(b).into_owned())
        .collect();
    (lines, false)
}

fn parts_has_detail(parts: &ToolParts<'_>) -> bool {
    let has_result = parts.result.is_some_and(|r| !r.is_empty())
        || parts.result_lines.is_some_and(|l| !l.is_empty());
    let has_preview =
        !parts.footer.preview_lines.is_empty() || full_command_detail(parts).is_some();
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

/// Renders one tool call card with an optional active stop shortcut badge.
pub fn render_tool_card_with_stop_key(
    message_id: u32,
    parts: &ToolParts<'_>,
    actions_enabled: bool,
    stop_key: Option<&str>,
    sink: &IntentSink,
) -> gtk::Box {
    render_tool_card_in_rail_with_stop_key(
        message_id,
        parts,
        actions_enabled,
        false,
        stop_key,
        sink,
    )
}

/// Renders one tool call card, optionally styled for inside a grouped activity rail (`inside_rail`).
pub fn render_tool_card_in_rail(
    message_id: u32,
    parts: &ToolParts<'_>,
    actions_enabled: bool,
    inside_rail: bool,
    sink: &IntentSink,
) -> gtk::Box {
    render_tool_card_in_rail_with_stop_key(
        message_id,
        parts,
        actions_enabled,
        inside_rail,
        None,
        sink,
    )
}

/// Renders one tool call card with optional rail styling and active stop shortcut badge.
pub fn render_tool_card_in_rail_with_stop_key(
    message_id: u32,
    parts: &ToolParts<'_>,
    actions_enabled: bool,
    inside_rail: bool,
    stop_key: Option<&str>,
    sink: &IntentSink,
) -> gtk::Box {
    let meta = ToolStepMeta {
        diff_counts: None,
        started_at_unix_ms: 0,
        stop_key: stop_key.unwrap_or_default().to_string(),
        reference_now_unix_ms: None,
    };
    render_tool_card_in_rail_with_meta(message_id, parts, actions_enabled, inside_rail, &meta, sink)
}

/// Renders one tool call card with optional rail styling and companion `0xB9` metadata.
pub fn render_tool_card_in_rail_with_meta(
    message_id: u32,
    parts: &ToolParts<'_>,
    actions_enabled: bool,
    inside_rail: bool,
    meta: &ToolStepMeta,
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

    let tool_name = checked_text(&parts.header.name);
    let rail_diff = meta
        .diff_counts
        .filter(|_| inside_rail && state == SpineState::Done);
    if let Some(source) = parts.source {
        let lead = build_step_lead(
            state,
            &sentence,
            tool_name.as_ref(),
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

        if let Some(counts) = rail_diff {
            let pill = build_line_diff_counts_label(counts, true);
            pill.set_margin_start(metrics::spacing::XS as i32);
            row.append(&pill);
        }

        let spacer = gtk::Box::builder().hexpand(true).build();
        row.append(&spacer);
    } else {
        let lead = build_step_lead(
            state,
            &sentence,
            tool_name.as_ref(),
            inside_rail,
            can_toggle,
            parts.header.collapsed,
            parts.folder_recovery.is_some(),
        );
        if let Some(counts) = rail_diff {
            let pill = build_line_diff_counts_label(counts, true);
            pill.set_margin_start(metrics::spacing::XS as i32);
            lead.append(&pill);
        }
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

    append_row_trailing(
        &row,
        message_id,
        parts,
        state,
        actions_enabled,
        inside_rail,
        meta,
        sink,
    );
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

/// Renders a tool verb, its literal command inside the inline-code pill, and any trailing status suffix (`AgentInlineCodeCommandText`).
pub fn build_command_sentence_row(
    parts: &ToolSentenceParts,
    verb_classes: &[&str],
    state_class: &str,
    ellipsize: gtk::pango::EllipsizeMode,
    wrap_target: bool,
) -> gtk::Box {
    let pair = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::XS as i32)
        .valign(gtk::Align::Center)
        .build();

    let verb_lbl = gtk::Label::builder()
        .label(&parts.verb)
        .xalign(0.0)
        .valign(gtk::Align::Center)
        .single_line_mode(true)
        .css_classes(verb_classes)
        .build();
    pair.append(&verb_lbl);

    let target_lbl = gtk::Label::builder()
        .label(&parts.target)
        .xalign(0.0)
        .valign(gtk::Align::Center)
        .single_line_mode(!wrap_target)
        .wrap(wrap_target)
        .ellipsize(if wrap_target {
            gtk::pango::EllipsizeMode::None
        } else {
            ellipsize
        })
        .css_classes([
            "minga-text-body",
            "monospace",
            "minga-agent-tool-target",
            "minga-agent-command-pill",
            state_class,
        ])
        .build();
    pair.append(&target_lbl);

    let trimmed_suffix = parts.suffix.trim();
    if !trimmed_suffix.is_empty() {
        let suffix_lbl = gtk::Label::builder()
            .label(trimmed_suffix)
            .xalign(0.0)
            .valign(gtk::Align::Center)
            .single_line_mode(true)
            .ellipsize(if trimmed_suffix == "…" {
                gtk::pango::EllipsizeMode::None
            } else {
                gtk::pango::EllipsizeMode::End
            })
            .css_classes(verb_classes)
            .build();
        pair.append(&suffix_lbl);
    }

    pair
}

fn build_step_lead(
    state: SpineState,
    sentence: &str,
    tool_name: &str,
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

    let parts = split_sentence_parts(sentence, tool_name);
    if parts.is_command && !parts.target.is_empty() {
        let verb_classes = [
            "minga-agent-tool-sentence",
            "minga-agent-tool-verb",
            state_class,
        ];
        text_box.append(&build_command_sentence_row(
            &parts,
            &verb_classes,
            state_class,
            gtk::pango::EllipsizeMode::Middle,
            wrap_sentence,
        ));
    } else if wrap_sentence {
        let lbl = gtk::Label::builder()
            .label(sentence)
            .xalign(0.0)
            .valign(gtk::Align::Center)
            .wrap(true)
            .css_classes(["minga-agent-tool-sentence", state_class])
            .build();
        text_box.append(&lbl);
    } else {
        let pair = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .valign(gtk::Align::Center)
            .build();

        let verb_lbl = gtk::Label::builder()
            .label(&parts.verb)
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

        if !parts.target.is_empty() {
            let target_lbl = gtk::Label::builder()
                .label(&parts.target)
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

        let trimmed_suffix = parts.suffix.trim();
        if !trimmed_suffix.is_empty() {
            let suffix_lbl = gtk::Label::builder()
                .label(trimmed_suffix)
                .xalign(0.0)
                .valign(gtk::Align::Center)
                .single_line_mode(true)
                .ellipsize(gtk::pango::EllipsizeMode::End)
                .css_classes([
                    "minga-agent-tool-sentence",
                    "minga-agent-tool-verb",
                    state_class,
                ])
                .build();
            pair.append(&suffix_lbl);
        }
        text_box.append(&pair);
    }

    if show_chevron {
        text_box.append(&build_chevron(collapsed));
    }
    lead.append(&text_box);
    lead
}

/// Builds the `<stop_key> stop` hint badge shown on running tool rows and folded working rails.
pub(super) fn build_stop_hint_badge(stop_key: &str) -> gtk::Box {
    let badge = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::XS as i32)
        .valign(gtk::Align::Center)
        .css_classes(["minga-agent-stop-hint"])
        .build();
    let key_lbl = gtk::Label::builder()
        .label(stop_key)
        .single_line_mode(true)
        .valign(gtk::Align::Center)
        .css_classes([
            "minga-text-small",
            "monospace",
            "minga-semibold",
            "minga-agent-step-working",
        ])
        .build();
    let stop_lbl = gtk::Label::builder()
        .label("stop")
        .single_line_mode(true)
        .valign(gtk::Align::Center)
        .css_classes(["minga-text-small", "minga-muted"])
        .build();
    badge.append(&key_lbl);
    badge.append(&stop_lbl);
    badge
}

/// Builds the live elapsed timer and optional stop hint shown on running tool rows and folded working rails (`AgentToolRunningMetadata`).
pub(super) fn build_running_metadata(
    started_at_unix_ms: u64,
    stop_key: Option<&str>,
    reference_now_unix_ms: Option<u64>,
) -> Option<gtk::Box> {
    let stop_key = stop_key.filter(|k| !k.is_empty());
    if started_at_unix_ms == 0 && stop_key.is_none() {
        return None;
    }

    let container = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::XS as i32)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Group)
        .css_classes(["minga-agent-tool-running-meta"])
        .build();

    if started_at_unix_ms > 0 {
        let now_ms = reference_now_unix_ms.unwrap_or_else(current_unix_ms);
        let initial = running_elapsed_label(started_at_unix_ms, now_ms);
        let elapsed_lbl = gtk::Label::builder()
            .label(&initial)
            .single_line_mode(true)
            .valign(gtk::Align::Center)
            .css_classes(["minga-agent-tool-duration", "minga-agent-tool-elapsed"])
            .build();
        elapsed_lbl.update_property(&[gtk::accessible::Property::Label(&format!(
            "Elapsed {initial}"
        ))]);
        attach_running_elapsed_timer(&elapsed_lbl, started_at_unix_ms, reference_now_unix_ms);
        container.append(&elapsed_lbl);
    }

    if let Some(key) = stop_key {
        if started_at_unix_ms > 0 {
            let dot = gtk::Label::builder()
                .label("\u{00b7}")
                .single_line_mode(true)
                .valign(gtk::Align::Center)
                .accessible_role(gtk::AccessibleRole::Presentation)
                .css_classes(["minga-agent-tool-duration"])
                .build();
            container.append(&dot);
        }
        container.append(&build_stop_hint_badge(key));
    }

    Some(container)
}

fn attach_running_elapsed_timer(
    label: &gtk::Label,
    started_at_unix_ms: u64,
    reference_now_unix_ms: Option<u64>,
) {
    if started_at_unix_ms == 0 || reference_now_unix_ms.is_some() {
        return;
    }
    let timer_id: Rc<RefCell<Option<glib::SourceId>>> = Rc::new(RefCell::new(None));
    let start_timer = {
        let timer_id = Rc::clone(&timer_id);
        move |lbl: &gtk::Label| {
            if timer_id.borrow().is_some()
                || !should_schedule_running_timer(
                    started_at_unix_ms,
                    super::transcript::is_storyboard_mode(),
                    motion::reduce_motion(),
                    None,
                )
            {
                return;
            }
            let weak_lbl = lbl.downgrade();
            let cb_timer = Rc::clone(&timer_id);
            let source = glib::timeout_add_seconds_local(1, move || {
                let Some(lbl) = weak_lbl.upgrade() else {
                    *cb_timer.borrow_mut() = None;
                    return glib::ControlFlow::Break;
                };
                if !lbl.is_mapped()
                    || super::transcript::is_storyboard_mode()
                    || motion::reduce_motion()
                {
                    *cb_timer.borrow_mut() = None;
                    return glib::ControlFlow::Break;
                }
                let age = running_elapsed_label(started_at_unix_ms, current_unix_ms());
                lbl.set_label(&age);
                lbl.update_property(&[gtk::accessible::Property::Label(&format!("Elapsed {age}"))]);
                glib::ControlFlow::Continue
            });
            *timer_id.borrow_mut() = Some(source);
        }
    };

    let map_start = start_timer.clone();
    label.connect_map(move |lbl| {
        map_start(lbl);
    });
    let unmap_timer = Rc::clone(&timer_id);
    label.connect_unmap(move |_| {
        if let Some(id) = unmap_timer.borrow_mut().take() {
            id.remove();
        }
    });
    if label.is_mapped() {
        start_timer(label);
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct TrailingOutputActionSpec {
    label: &'static str,
    show_text: bool,
}

fn trailing_output_action_spec(parts: &ToolParts<'_>) -> Option<TrailingOutputActionSpec> {
    parts.retained_output_offer?;
    if parts.header.name == b"background_job" {
        Some(TrailingOutputActionSpec {
            label: "View output",
            show_text: true,
        })
    } else {
        Some(TrailingOutputActionSpec {
            label: "Read retained output",
            show_text: false,
        })
    }
}

#[allow(clippy::too_many_arguments)]
fn append_row_trailing(
    row: &gtk::Box,
    message_id: u32,
    parts: &ToolParts<'_>,
    state: SpineState,
    actions_enabled: bool,
    inside_rail: bool,
    meta: &ToolStepMeta,
    sink: &IntentSink,
) {
    if let Some(offer) = parts.retained_output_offer
        && let Some(spec) = trailing_output_action_spec(parts)
        && actions_enabled
        && message_id != 0
    {
        let btn = if spec.show_text {
            let content = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::XS as i32)
                .valign(gtk::Align::Center)
                .build();
            content.append(&build_retained_output_icon());
            let label = gtk::Label::builder()
                .label(spec.label)
                .valign(gtk::Align::Center)
                .css_classes(["minga-text-small"])
                .build();
            content.append(&label);
            gtk::Button::builder()
                .child(&content)
                .focus_on_click(false)
                .can_focus(false)
                .css_classes([
                    "minga-agent-tool-icon-btn",
                    "minga-agent-job-view-output-btn",
                ])
                .build()
        } else {
            gtk::Button::builder()
                .child(&build_retained_output_icon())
                .focus_on_click(false)
                .can_focus(false)
                .css_classes(["minga-agent-tool-icon-btn"])
                .build()
        };
        btn.set_tooltip_text(Some(spec.label));
        btn.update_property(&[gtk::accessible::Property::Label(spec.label)]);
        btn.set_cursor_from_name(Some("pointer"));
        let sink_ret = sink.clone();
        btn.connect_clicked(move |_| {
            sink_ret.action(GuiAction::AgentReadRetainedOutput {
                message_id,
                retained_output_offer: offer,
            });
        });
        row.append(&btn);
    }

    if state == SpineState::Working {
        if let Some(running_meta) = build_running_metadata(
            meta.started_at_unix_ms,
            (!meta.stop_key.is_empty()).then_some(meta.stop_key.as_str()),
            meta.reference_now_unix_ms,
        ) {
            row.append(&running_meta);
        }
    } else if let Some(duration) = duration_label(parts.header.duration_ms) {
        let dur_lbl = gtk::Label::builder()
            .label(&duration)
            .single_line_mode(true)
            .valign(gtk::Align::Center)
            .css_classes(["minga-agent-tool-duration"])
            .build();
        dur_lbl.update_property(&[gtk::accessible::Property::Label(&format!(
            "took {duration}"
        ))]);
        row.append(&dur_lbl);
    }

    if !inside_rail
        && state == SpineState::Done
        && let Some(counts) = meta.diff_counts
    {
        row.append(&build_line_diff_counts_label(counts, false));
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

    let (preview_lines, _has_full_command) = expanded_preview_lines(parts);
    if !preview_lines.is_empty() {
        let preview_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::HAIRLINE as i32)
            .build();
        for line in &preview_lines {
            let cls = preview_line_class(line);
            let lbl = gtk::Label::builder()
                .label(line)
                .xalign(0.0)
                .selectable(true)
                .css_classes([cls])
                .build();
            preview_box.append(&lbl);
        }
        let scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Automatic)
            .vscrollbar_policy(gtk::PolicyType::Never)
            .hexpand(true)
            .child(&preview_box)
            .build();
        detail.append(&scroller);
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
    use super::*;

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
    fn split_sentence_splits_verbs_compound_clauses_and_strips_backticks() {
        assert_eq!(
            split_sentence("Reading lib/foo.ex"),
            ("Reading".to_string(), "lib/foo.ex".to_string())
        );
        assert_eq!(
            split_sentence("Read 3 files and searched for 2 patterns"),
            (
                "Read".to_string(),
                "3 files and searched for 2 patterns".to_string()
            )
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
            split_sentence("Fetching github.com/doomemacs/doomemacs"),
            (
                "Fetching".to_string(),
                "github.com/doomemacs/doomemacs".to_string()
            )
        );
        assert_eq!(
            split_sentence("Fetched docs.example.com/guide · Truncated at 1,000 bytes"),
            (
                "Fetched".to_string(),
                "docs.example.com/guide · Truncated at 1,000 bytes".to_string()
            )
        );
        assert_eq!(
            split_sentence("Couldn’t fetch docs.example.com/missing · 404 Not Found"),
            (
                "Couldn’t fetch".to_string(),
                "docs.example.com/missing · 404 Not Found".to_string()
            )
        );
        assert_eq!(
            split_sentence("Stopped while fetching docs.example.com/guide"),
            (
                "Stopped while fetching".to_string(),
                "docs.example.com/guide".to_string()
            )
        );
        assert_eq!(
            split_sentence("Asked you a question"),
            ("Asked you a question".to_string(), String::new())
        );
    }

    #[test]
    fn split_sentence_parts_handles_commands_and_empty_pills() {
        assert_eq!(
            split_sentence_parts("Running `git status --short`", "shell"),
            ToolSentenceParts {
                verb: "Running".to_string(),
                target: "git status --short".to_string(),
                suffix: String::new(),
                is_command: true,
            }
        );
        assert_eq!(
            split_sentence_parts(
                "Running `echo `date` | grep \"*a* _b_\" && ls`",
                "run_command"
            ),
            ToolSentenceParts {
                verb: "Running".to_string(),
                target: "echo `date` | grep \"*a* _b_\" && ls".to_string(),
                suffix: String::new(),
                is_command: true,
            }
        );
        assert_eq!(
            split_sentence_parts("Ran `mix test` · 1 failure", "shell"),
            ToolSentenceParts {
                verb: "Ran".to_string(),
                target: "mix test".to_string(),
                suffix: " · 1 failure".to_string(),
                is_command: true,
            }
        );
        assert_eq!(
            split_sentence_parts("Waiting to run `mix test`", "shell"),
            ToolSentenceParts {
                verb: "Waiting to run".to_string(),
                target: "mix test".to_string(),
                suffix: String::new(),
                is_command: true,
            }
        );
        assert_eq!(
            split_sentence_parts("Stopped before running `cargo check`", "shell"),
            ToolSentenceParts {
                verb: "Stopped before running".to_string(),
                target: "cargo check".to_string(),
                suffix: String::new(),
                is_command: true,
            }
        );
        let fallback_cmd = split_sentence_parts("Running git status --short", "shell");
        assert!(fallback_cmd.is_command);
        assert_eq!(fallback_cmd.target, "git status --short");

        for empty in ["Working…", "Running", "Running ``", "Running `   `"] {
            let parts = split_sentence_parts(empty, "shell");
            assert!(!parts.is_command, "must not mark {empty:?} as command");
            assert!(
                parts.target.is_empty(),
                "must have empty target for {empty:?}"
            );
        }

        let read_parts = split_sentence_parts("Reading lib/foo.ex", "read_file");
        assert!(!read_parts.is_command);
        assert_eq!(read_parts.target, "lib/foo.ex");

        for bare_compound in [
            "Waiting to run",
            "Stopped before running",
            "Stopped while running",
            "Could not run",
            "You denied running",
            "Approval expired for running",
        ] {
            let parts = split_sentence_parts(bare_compound, "shell");
            assert_eq!(parts.verb, bare_compound);
            assert!(
                parts.target.is_empty(),
                "target must be empty for {bare_compound:?}"
            );
            assert!(!parts.is_command, "must not pill {bare_compound:?}");
        }

        let grep_backticks = split_sentence_parts("Searching for `mix test`", "grep");
        assert_eq!(grep_backticks.verb, "Searching for");
        assert_eq!(grep_backticks.target, "`mix test`");
        assert!(!grep_backticks.is_command);

        let grep_in_dir = split_sentence_parts("Searched for `mix test` in lib/", "grep");
        assert_eq!(grep_in_dir.verb, "Searched for");
        assert_eq!(grep_in_dir.target, "`mix test` in lib/");
        assert!(!grep_in_dir.is_command);
    }

    #[test]
    fn expanded_preview_uses_full_command_when_beam_preview_is_truncated() {
        // Complete literal preview must stay intact even if summary has home path compacted to ~.
        let quoted_cmd = "cd \"/Users/example/minga\" && mix test";
        let complete_header = ToolCallHeader {
            status: ToolStatus::Complete,
            error: false,
            collapsed: false,
            duration_ms: 100,
            name: b"shell".to_vec(),
            summary: b"cd \"~/minga\" && mix test".to_vec(),
            state: 6,
            step: b"Ran `cd \"~/minga\" && mix test`".to_vec(),
        };
        let complete_footer = ToolCallFooter {
            auto_approved: minga_wire::hand::agent_conversation::AutoApproval::No,
            preview_kind: minga_wire::hand::agent_conversation::PreviewKind::Command,
            preview_lines: vec![format!("$ {quoted_cmd}").into_bytes()],
        };
        let complete_parts = ToolParts {
            header: &complete_header,
            result: None,
            result_lines: None,
            footer: &complete_footer,
            retained_output_offer: None,
            folder_recovery: None,
            source: None,
        };
        let (complete_lines, complete_full) = expanded_preview_lines(&complete_parts);
        assert!(!complete_full);
        assert_eq!(complete_lines, vec![format!("$ {quoted_cmd}")]);

        // Clipped 300-char preview must expand to the full uncompacted literal command.
        let long_cmd = "cd \"/Users/example/minga\" && mix test test/minga_agent/session/turn_execution_test.exs test/minga_agent/session/provider_retry_test.exs test/minga_agent/session/tool_approval_test.exs test/minga_agent/session/working_folder_test.exs test/minga_agent/session/queued_input_test.exs test/minga_agent/session/model_switch_test.exs test/minga_agent/session/context_usage_test.exs test/minga_agent/session/transcript_nav_test.exs";
        let truncated_preview: String = format!("$ {long_cmd}")
            .chars()
            .take(297)
            .collect::<String>()
            + "...";
        assert_eq!(truncated_preview.chars().count(), 300);
        let header = ToolCallHeader {
            status: ToolStatus::Complete,
            error: false,
            collapsed: false,
            duration_ms: 400,
            name: b"shell".to_vec(),
            summary: long_cmd.as_bytes().to_vec(),
            state: 6,
            step: b"Ran `cd \"~/minga\" && mix test ...`".to_vec(),
        };
        let footer = ToolCallFooter {
            auto_approved: minga_wire::hand::agent_conversation::AutoApproval::No,
            preview_kind: minga_wire::hand::agent_conversation::PreviewKind::Command,
            preview_lines: vec![truncated_preview.into_bytes()],
        };
        let parts = ToolParts {
            header: &header,
            result: None,
            result_lines: None,
            footer: &footer,
            retained_output_offer: None,
            folder_recovery: None,
            source: None,
        };
        let (lines, full) = expanded_preview_lines(&parts);
        assert!(full);
        assert_eq!(lines, vec![format!("$ {long_cmd}")]);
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

    #[test]
    fn background_job_uses_view_output_label_only_when_offer_is_present() {
        let footer = ToolCallFooter {
            auto_approved: minga_wire::hand::agent_conversation::AutoApproval::No,
            preview_kind: minga_wire::hand::agent_conversation::PreviewKind::Command,
            preview_lines: vec![b"$ mix test".to_vec()],
        };
        let offer = [0x11u8; 16];

        let job_header = ToolCallHeader {
            status: ToolStatus::Error,
            error: true,
            collapsed: false,
            duration_ms: 42,
            name: b"background_job".to_vec(),
            summary: Vec::new(),
            state: 5,
            step: "Tests failed · exit 1".as_bytes().to_vec(),
        };
        let job_parts = ToolParts {
            header: &job_header,
            result: None,
            result_lines: None,
            footer: &footer,
            retained_output_offer: Some(offer),
            folder_recovery: None,
            source: None,
        };
        assert_eq!(
            trailing_output_action_spec(&job_parts),
            Some(TrailingOutputActionSpec {
                label: "View output",
                show_text: true,
            })
        );

        let no_offer_parts = ToolParts {
            retained_output_offer: None,
            ..job_parts
        };
        assert_eq!(trailing_output_action_spec(&no_offer_parts), None);

        let shell_header = ToolCallHeader {
            name: b"shell".to_vec(),
            ..job_header
        };
        let shell_parts = ToolParts {
            header: &shell_header,
            result: None,
            result_lines: None,
            footer: &footer,
            retained_output_offer: Some(offer),
            folder_recovery: None,
            source: None,
        };
        assert_eq!(
            trailing_output_action_spec(&shell_parts),
            Some(TrailingOutputActionSpec {
                label: "Read retained output",
                show_text: false,
            })
        );
    }

    #[test]
    fn extract_diff_counts_gates_on_has_diff() {
        let absent = AgentTranscriptEntryDetails {
            has_diff: 0,
            lines_added: 12,
            lines_removed: 3,
            ..Default::default()
        };
        assert_eq!(extract_diff_counts(None), None);
        assert_eq!(extract_diff_counts(Some(&absent)), None);

        let present = AgentTranscriptEntryDetails {
            has_diff: 1,
            lines_added: 12,
            lines_removed: 3,
            ..Default::default()
        };
        assert_eq!(
            extract_diff_counts(Some(&present)),
            Some(LineDiffCounts {
                added: 12,
                removed: 3
            })
        );
    }

    #[test]
    fn running_elapsed_label_and_timer_gate_match_macos() {
        assert_eq!(running_elapsed_label(10_000, 9_500), "0 s");
        assert_eq!(running_elapsed_label(10_000, 14_200), "4 s");
        assert_eq!(running_elapsed_label(0, 60_000), "1 min");
        assert_eq!(running_elapsed_label(0, 125_000), "2 min 5 s");

        assert!(should_schedule_running_timer(1_000, false, false, None));
        assert!(!should_schedule_running_timer(0, false, false, None));
        assert!(!should_schedule_running_timer(1_000, true, false, None));
        assert!(!should_schedule_running_timer(1_000, false, true, None));
        assert!(!should_schedule_running_timer(
            1_000,
            false,
            false,
            Some(2_000)
        ));
    }
}
