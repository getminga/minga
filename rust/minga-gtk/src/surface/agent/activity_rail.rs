//! Rolling single-fold turn activity rail (`AgentActivityRailView.swift`).
//!
//! Groups contiguous `Thinking` and `ToolCall` entries between narrative prose into a recessed card with a dynamic header, muted checkmarks, inline thought summaries, error/stopped persistence, and a 5-step rolling window with a `Show all` toggle.

use std::rc::Rc;
use std::sync::Arc;

use gtk::prelude::*;
use gtk::{pango, pango::WrapMode};
use gtk4 as gtk;
use minga_model::design_tokens::SpineState;
use minga_wire::hand::agent_conversation::{MessageBody, TranscriptMessage};

use super::pane_label::{MARK_SIZE_PX, build_state_mark};
use super::tool_card::{
    build_chevron, build_rail_check_mark, duration_label, extract_tool_parts,
    render_tool_card_in_rail, resolved_state, split_sentence,
};
use super::transcript::{LIVE_THINKING_LINES, build_brain_icon, last_lines};
use crate::editor::columns::checked_text;
use crate::style::metrics;
use crate::surface::IntentSink;

/// Persistent UI state for one activity rail across streaming updates.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct RailState {
    pub user_fold_override: Option<bool>,
    pub show_all_steps: bool,
    pub was_working: bool,
}

/// Action triggered by clicking a control inside an activity rail.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RailUiAction {
    ToggleFold(bool),
    ToggleShowAll,
}

/// Computed dynamic header for an activity rail (`AgentActivityRailSummary.Header`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RailHeaderSummary {
    pub title: String,
    pub trailing: String,
    pub state: SpineState,
}

/// Metadata distilled from one rail's entries so both `TranscriptView` and `render_activity_rail` agree on fold & working state.
pub struct RailAnalysis<'a> {
    pub tool_entries: Vec<&'a Arc<TranscriptMessage>>,
    pub live_thinking: Option<&'a Arc<TranscriptMessage>>,
    pub running_tool: Option<&'a Arc<TranscriptMessage>>,
    shows_working_footer: bool,
    pub is_working: bool,
    pub has_failure: bool,
    pub has_stopped: bool,
    pub has_folder_recovery: bool,
    pub has_source_offer: bool,
    pub has_expanded_output: bool,
    pub tucked_thought_count: usize,
    pub hidden_tool_count: usize,
    pub can_toggle_rolling: bool,
    pub default_folded: bool,
}

impl<'a> RailAnalysis<'a> {
    pub fn inspect(
        entries: &'a [Arc<TranscriptMessage>],
        is_active_phase: bool,
        followed_by_prose: bool,
    ) -> Self {
        let mut tool_entries = Vec::new();
        let mut has_failure = false;
        let mut has_stopped = false;
        let mut has_folder_recovery = false;
        let mut has_source_offer = false;
        let mut has_expanded_output = false;
        let mut running_tool: Option<&'a Arc<TranscriptMessage>> = None;
        let mut has_waiting_tool = false;

        for msg in entries {
            if let Some(parts) = extract_tool_parts(&msg.body) {
                let state = resolved_state(parts.header);
                match state {
                    SpineState::Failed => has_failure = true,
                    SpineState::Stopped => has_stopped = true,
                    SpineState::Working => running_tool = Some(msg),
                    SpineState::Waiting => has_waiting_tool = true,
                    _ => {}
                }
                if parts.folder_recovery.is_some() {
                    has_folder_recovery = true;
                }
                if parts.source.is_some() {
                    has_source_offer = true;
                }
                if !parts.header.collapsed {
                    has_expanded_output = true;
                }
                tool_entries.push(msg);
            }
        }

        let live_thinking = if is_active_phase {
            entries.last().filter(|msg| {
                matches!(
                    msg.body,
                    MessageBody::Thinking {
                        collapsed: false,
                        ..
                    }
                )
            })
        } else {
            None
        };

        let is_working = entries.is_empty()
            || is_active_phase
            || running_tool.is_some()
            || live_thinking.is_some();

        let live_id = live_thinking.map(|m| m.id);
        let tucked_thought_count = entries
            .iter()
            .filter(|m| matches!(m.body, MessageBody::Thinking { .. }) && Some(m.id) != live_id)
            .count();

        let hidden_tool_count = tool_entries
            .len()
            .saturating_sub(metrics::conversation::RAIL_ROLLING_STEP_LIMIT);
        let thought_only_settled = tool_entries.is_empty() && live_thinking.is_none();
        let can_toggle_rolling = !entries.is_empty()
            && !thought_only_settled
            && (hidden_tool_count > 0 || tucked_thought_count > 0);

        let default_folded = if entries.is_empty() {
            true
        } else if is_working || has_failure || has_stopped || has_folder_recovery {
            false
        } else {
            followed_by_prose || (!has_source_offer && !has_expanded_output)
        };

        RailAnalysis {
            tool_entries,
            live_thinking,
            running_tool,
            shows_working_footer: is_active_phase
                && running_tool.is_none()
                && !has_waiting_tool
                && live_thinking.is_none(),
            is_working,
            has_failure,
            has_stopped,
            has_folder_recovery,
            has_source_offer,
            has_expanded_output,
            tucked_thought_count,
            hidden_tool_count,
            can_toggle_rolling,
            default_folded,
        }
    }

    pub fn summary(&self, entries: &[Arc<TranscriptMessage>]) -> RailHeaderSummary {
        if entries.is_empty() {
            return RailHeaderSummary {
                title: format!("{}\u{2026}", SpineState::Working.token().word),
                trailing: String::new(),
                state: SpineState::Working,
            };
        }

        if self.is_working {
            let count = self.tool_entries.len();
            let trailing = if count > 0 {
                let unit = if count == 1 { "step" } else { "steps" };
                format!("{count} {unit}")
            } else {
                String::new()
            };
            if self.live_thinking.is_some() {
                return RailHeaderSummary {
                    title: "Thinking\u{2026}".to_string(),
                    trailing,
                    state: SpineState::Working,
                };
            }
            if let Some(running) = self.running_tool {
                return RailHeaderSummary {
                    title: active_phrase(running),
                    trailing,
                    state: SpineState::Working,
                };
            }
            return RailHeaderSummary {
                title: format!("{}\u{2026}", SpineState::Working.token().word),
                trailing,
                state: SpineState::Working,
            };
        }

        if self.tool_entries.is_empty() {
            return RailHeaderSummary {
                title: "Thought".to_string(),
                trailing: String::new(),
                state: SpineState::Done,
            };
        }

        let mut reads = 0usize;
        let mut edits = 0usize;
        let mut searches = 0usize;
        let mut commands = 0usize;
        let mut failures = 0usize;
        let mut stopped = 0usize;
        let mut total_ms = 0u64;

        for &entry in &self.tool_entries {
            let Some(parts) = extract_tool_parts(&entry.body) else {
                continue;
            };
            let state = resolved_state(parts.header);
            total_ms = total_ms.saturating_add(u64::from(parts.header.duration_ms));
            match state {
                SpineState::Failed => failures += 1,
                SpineState::Stopped => stopped += 1,
                SpineState::Done
                | SpineState::Working
                | SpineState::NeedsYou
                | SpineState::Waiting => {
                    let name = checked_text(&parts.header.name);
                    let sentence = tool_sentence_text(entry);
                    match classify_category(&name, &sentence) {
                        ToolCategory::Read(n) => reads += n,
                        ToolCategory::Edit(n) => edits += n,
                        ToolCategory::Search(n) => searches += n,
                        ToolCategory::Command(n) => commands += n,
                    }
                }
            }
        }

        let mut parts: Vec<String> = Vec::new();
        if reads > 0 {
            parts.push(phrase(
                parts.is_empty(),
                "Read",
                "read",
                reads,
                "file",
                "files",
            ));
        }
        if edits > 0 {
            parts.push(phrase(
                parts.is_empty(),
                "Edited",
                "edited",
                edits,
                "file",
                "files",
            ));
        }
        if searches > 0 {
            parts.push(phrase(
                parts.is_empty(),
                "Searched",
                "searched",
                searches,
                "time",
                "times",
            ));
        }
        if commands > 0 {
            parts.push(phrase(
                parts.is_empty(),
                "Ran",
                "ran",
                commands,
                "command",
                "commands",
            ));
        }
        if failures > 0 {
            let word = SpineState::Failed.token().word;
            let lower = word.to_lowercase();
            let unit = if failures == 1 { "step" } else { "steps" };
            parts.push(if parts.is_empty() {
                format!("{word} {failures} {unit}")
            } else {
                format!("{failures} {lower}")
            });
        }
        if stopped > 0 {
            let word = SpineState::Stopped.token().word;
            let lower = word.to_lowercase();
            let unit = if stopped == 1 { "step" } else { "steps" };
            parts.push(if parts.is_empty() {
                format!("{word} {stopped} {unit}")
            } else {
                format!("{stopped} {lower}")
            });
        }

        let title = if parts.is_empty() {
            let n = self.tool_entries.len();
            let unit = if n == 1 { "step" } else { "steps" };
            format!("Ran {n} {unit}")
        } else {
            parts.join(", ")
        };

        let clamped_ms = u32::try_from(total_ms).unwrap_or(u32::MAX);
        let trailing = duration_label(clamped_ms).unwrap_or_default();
        let state = if self.has_failure {
            SpineState::Failed
        } else if self.has_stopped {
            SpineState::Stopped
        } else {
            SpineState::Done
        };
        RailHeaderSummary {
            title,
            trailing,
            state,
        }
    }
}

enum ToolCategory {
    Read(usize),
    Edit(usize),
    Search(usize),
    Command(usize),
}

fn phrase(first: bool, cap: &str, low: &str, count: usize, singular: &str, plural: &str) -> String {
    let verb = if first { cap } else { low };
    let unit = if count == 1 { singular } else { plural };
    format!("{verb} {count} {unit}")
}

fn tool_sentence_text(entry: &TranscriptMessage) -> String {
    let Some(parts) = extract_tool_parts(&entry.body) else {
        return String::new();
    };
    let step = checked_text(&parts.header.step);
    if !step.is_empty() {
        return step.into_owned();
    }
    let name = checked_text(&parts.header.name);
    let summary = checked_text(&parts.header.summary);
    if summary.is_empty() {
        name.into_owned()
    } else {
        format!("{name} {summary}")
    }
}

fn active_phrase(entry: &TranscriptMessage) -> String {
    let raw = tool_sentence_text(entry);
    let (verb, target) = split_sentence(&raw);
    let combined = if target.is_empty() {
        verb
    } else {
        format!("{verb} {target}")
    };
    if combined.ends_with('\u{2026}') {
        combined
    } else {
        format!("{combined}\u{2026}")
    }
}

fn classify_category(name: &str, sentence: &str) -> ToolCategory {
    match name.to_ascii_lowercase().as_str() {
        "read_file" | "read" | "list_directory" => ToolCategory::Read(1),
        "edit_file" | "edit" | "multi_edit_file" | "apply_diff" | "write_file" | "delete_file" => {
            ToolCategory::Edit(1)
        }
        "grep" | "find" => ToolCategory::Search(1),
        "minga_tool_group" | "tool_group" => {
            let count = leading_count(sentence).unwrap_or(1);
            if sentence.starts_with("Searched") || sentence.starts_with("Searching") {
                ToolCategory::Search(count)
            } else {
                ToolCategory::Read(count)
            }
        }
        _ => ToolCategory::Command(1),
    }
}

fn leading_count(sentence: &str) -> Option<usize> {
    sentence
        .split_whitespace()
        .find_map(|word| word.parse::<usize>().ok())
}

/// Renders one grouped turn activity rail (`AgentActivityRailView`).
#[allow(clippy::too_many_arguments)]
pub fn render_activity_rail(
    rail_id: u32,
    entries: &[Arc<TranscriptMessage>],
    is_active_phase: bool,
    followed_by_prose: bool,
    folded: bool,
    show_all_steps: bool,
    actions_enabled: bool,
    sink: &IntentSink,
    on_ui_action: Rc<dyn Fn(u32, RailUiAction)>,
) -> gtk::Box {
    let analysis = RailAnalysis::inspect(entries, is_active_phase, followed_by_prose);
    let info = analysis.summary(entries);

    let root = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(0)
        .hexpand(true)
        .css_classes(["minga-agent-rail"])
        .build();
    root.set_overflow(gtk::Overflow::Hidden);

    let header = build_header_bar(
        rail_id,
        entries,
        &analysis,
        &info,
        folded,
        show_all_steps,
        &on_ui_action,
    );
    root.append(&header);

    if !folded && !entries.is_empty() {
        let divider = gtk::Box::builder()
            .hexpand(true)
            .css_classes(["minga-agent-rail-divider"])
            .build();
        root.append(&divider);

        let thought_only_settled =
            analysis.tool_entries.is_empty() && analysis.live_thinking.is_none();
        if show_all_steps || thought_only_settled {
            root.append(&build_expanded_body(
                entries,
                &analysis,
                actions_enabled,
                sink,
            ));
        } else {
            root.append(&build_rolling_body(&analysis, actions_enabled, sink));
        }
    }

    root
}

fn build_header_bar(
    rail_id: u32,
    entries: &[Arc<TranscriptMessage>],
    analysis: &RailAnalysis<'_>,
    info: &RailHeaderSummary,
    folded: bool,
    show_all_steps: bool,
    on_ui_action: &Rc<dyn Fn(u32, RailUiAction)>,
) -> gtk::Box {
    let header = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::SM as i32)
        .hexpand(true)
        .css_classes(["minga-agent-rail-header"])
        .build();

    let lead = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing((metrics::spacing::MD + metrics::spacing::HAIRLINE) as i32)
        .valign(gtk::Align::Center)
        .hexpand(true)
        .build();

    let mark: gtk::Widget = match info.state {
        SpineState::Done => build_rail_check_mark(false).upcast(),
        _ => build_state_mark(info.state, MARK_SIZE_PX).upcast(),
    };
    lead.append(&mark);

    let title_class = match info.state {
        SpineState::Working => "minga-agent-step-working",
        SpineState::Failed => "minga-agent-step-failed",
        SpineState::Done | SpineState::Stopped | SpineState::NeedsYou | SpineState::Waiting => {
            "minga-agent-rail-title-idle"
        }
    };
    let title_lbl = gtk::Label::builder()
        .label(&info.title)
        .xalign(0.0)
        .valign(gtk::Align::Center)
        .single_line_mode(true)
        .ellipsize(pango::EllipsizeMode::End)
        .css_classes(["minga-text-emphasis", "minga-medium", title_class])
        .build();
    lead.append(&title_lbl);

    if !entries.is_empty() {
        lead.append(&build_chevron(folded));
    }

    let spacer = gtk::Box::builder().hexpand(true).build();
    lead.append(&spacer);

    let can_toggle = !entries.is_empty();
    let toggle_btn = gtk::Button::builder()
        .child(&lead)
        .hexpand(true)
        .sensitive(can_toggle)
        .focus_on_click(false)
        .can_focus(false)
        .css_classes(["flat", "minga-agent-rail-toggle-btn"])
        .build();
    if can_toggle {
        toggle_btn.set_cursor_from_name(Some("pointer"));
        let cb = Rc::clone(on_ui_action);
        toggle_btn.connect_clicked(move |_| {
            cb(rail_id, RailUiAction::ToggleFold(!folded));
        });
    }
    toggle_btn.update_property(&[gtk::accessible::Property::Label(&info.title)]);
    header.append(&toggle_btn);

    let show_count_pill =
        !folded && analysis.can_toggle_rolling && !show_all_steps && analysis.hidden_tool_count > 0;
    if !info.trailing.is_empty() && !(analysis.is_working && show_count_pill) {
        let trailing_lbl = gtk::Label::builder()
            .label(&info.trailing)
            .single_line_mode(true)
            .valign(gtk::Align::Center)
            .css_classes(["minga-text-small", "minga-muted"])
            .build();
        header.append(&trailing_lbl);
    }

    if !folded && analysis.can_toggle_rolling {
        let pill_label = if show_all_steps {
            format!("Pin to {}", metrics::conversation::RAIL_ROLLING_STEP_LIMIT)
        } else if analysis.hidden_tool_count > 0 {
            format!("Show all {}", analysis.tool_entries.len())
        } else {
            "Show all".to_string()
        };
        let pill_btn = gtk::Button::builder()
            .label(&pill_label)
            .valign(gtk::Align::Center)
            .focus_on_click(false)
            .can_focus(false)
            .css_classes([
                "flat",
                "minga-text-small",
                "minga-medium",
                "minga-agent-rail-pill",
            ])
            .build();
        pill_btn.set_cursor_from_name(Some("pointer"));
        let cb = Rc::clone(on_ui_action);
        pill_btn.connect_clicked(move |_| {
            cb(rail_id, RailUiAction::ToggleShowAll);
        });
        header.append(&pill_btn);
    }

    header
}

fn build_rolling_body(
    analysis: &RailAnalysis<'_>,
    actions_enabled: bool,
    sink: &IntentSink,
) -> gtk::ScrolledWindow {
    let limit = metrics::conversation::RAIL_ROLLING_STEP_LIMIT;
    let start = analysis.tool_entries.len().saturating_sub(limit);
    let visible_tools = &analysis.tool_entries[start..];

    let vbox = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(metrics::spacing::XS as i32)
        .hexpand(true)
        .css_classes(["minga-agent-rail-body"])
        .build();

    for &entry in visible_tools {
        vbox.append(&render_rail_entry(entry, false, actions_enabled, sink));
    }
    if let Some(live) = analysis.live_thinking {
        vbox.append(&render_rail_entry(live, true, actions_enabled, sink));
    }
    if analysis.shows_working_footer {
        vbox.append(&build_working_footer_row());
    }

    let scroller = gtk::ScrolledWindow::builder()
        .hscrollbar_policy(gtk::PolicyType::Never)
        .vscrollbar_policy(gtk::PolicyType::Automatic)
        .propagate_natural_height(true)
        .max_content_height(metrics::conversation::RAIL_ROLLING_MAX_HEIGHT_PX as i32)
        .hexpand(true)
        .child(&vbox)
        .build();

    let vadj = scroller.vadjustment();
    vadj.connect_upper_notify(|adj| {
        let bottom = (adj.upper() - adj.page_size()).max(0.0);
        if (adj.value() - bottom).abs() > 0.5 {
            adj.set_value(bottom);
        }
    });
    scroller
}

fn build_expanded_body(
    entries: &[Arc<TranscriptMessage>],
    analysis: &RailAnalysis<'_>,
    actions_enabled: bool,
    sink: &IntentSink,
) -> gtk::Box {
    let vbox = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(metrics::spacing::XS as i32)
        .hexpand(true)
        .css_classes(["minga-agent-rail-body"])
        .build();

    let live_id = analysis.live_thinking.map(|m| m.id);
    for entry in entries {
        let is_live = Some(entry.id) == live_id;
        vbox.append(&render_rail_entry(entry, is_live, actions_enabled, sink));
    }
    if analysis.shows_working_footer {
        vbox.append(&build_working_footer_row());
    }
    vbox
}

fn render_rail_entry(
    entry: &TranscriptMessage,
    live_thinking: bool,
    actions_enabled: bool,
    sink: &IntentSink,
) -> gtk::Widget {
    match &entry.body {
        MessageBody::Thinking { text, .. } => {
            build_inline_thinking_row(&checked_text(text), live_thinking).upcast()
        }
        other => {
            if let Some(parts) = extract_tool_parts(other) {
                render_tool_card_in_rail(entry.id, &parts, actions_enabled, true, sink).upcast()
            } else {
                gtk::Box::new(gtk::Orientation::Vertical, 0).upcast()
            }
        }
    }
}

fn build_inline_thinking_row(text: &str, live: bool) -> gtk::Box {
    if live {
        let vbox = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::XS as i32)
            .hexpand(true)
            .build();
        let row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing((metrics::spacing::MD + metrics::spacing::HAIRLINE) as i32)
            .height_request(24)
            .build();
        row.append(&build_state_mark(SpineState::Working, MARK_SIZE_PX));
        let lbl = gtk::Label::builder()
            .label("Thinking\u{2026}")
            .xalign(0.0)
            .valign(gtk::Align::Center)
            .css_classes([
                "minga-text-emphasis",
                "minga-medium",
                "minga-agent-step-working",
            ])
            .build();
        row.append(&lbl);
        vbox.append(&row);

        let shown = last_lines(text, LIVE_THINKING_LINES);
        if !shown.is_empty() {
            let body = gtk::Label::builder()
                .label(&shown)
                .xalign(0.0)
                .wrap(true)
                .wrap_mode(WrapMode::WordChar)
                .selectable(true)
                .css_classes(["minga-agent-thinking-body", "minga-agent-thinking-live"])
                .build();
            vbox.append(&body);
        }
        return vbox;
    }

    let trimmed = text.trim();
    let row = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing((metrics::spacing::MD + metrics::spacing::HAIRLINE) as i32)
        .hexpand(true)
        .css_classes(["minga-agent-rail-thought-inline"])
        .build();
    let brain = build_brain_icon();
    brain.set_valign(gtk::Align::Start);
    brain.set_margin_top(2);
    brain.add_css_class("minga-muted");
    row.append(&brain);

    let full = if trimmed.is_empty() {
        "Thought".to_string()
    } else {
        format!("Thought: {trimmed}")
    };
    let lbl = gtk::Label::builder()
        .label(&full)
        .xalign(0.0)
        .wrap(true)
        .wrap_mode(WrapMode::WordChar)
        .hexpand(true)
        .selectable(true)
        .css_classes(["minga-text-body", "minga-muted"])
        .build();
    if trimmed.is_empty() {
        lbl.add_css_class("minga-medium");
    } else {
        let prefix_len = "Thought: ".len() as u32;
        let attrs = pango::AttrList::new();
        let mut weight = pango::AttrInt::new_weight(pango::Weight::Medium);
        weight.set_start_index(0);
        weight.set_end_index(prefix_len);
        attrs.insert(weight);
        lbl.set_attributes(Some(&attrs));
    }
    row.append(&lbl);
    row.update_property(&[gtk::accessible::Property::Label(&full)]);
    row
}

fn build_working_footer_row() -> gtk::Box {
    let row = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing((metrics::spacing::MD + metrics::spacing::HAIRLINE) as i32)
        .height_request(metrics::conversation::RAIL_ROW_MIN_HEIGHT_PX as i32)
        .hexpand(true)
        .build();
    row.append(&build_state_mark(SpineState::Working, MARK_SIZE_PX));
    let lbl = gtk::Label::builder()
        .label(format!("{}\u{2026}", SpineState::Working.token().word))
        .xalign(0.0)
        .valign(gtk::Align::Center)
        .css_classes([
            "minga-text-emphasis",
            "minga-medium",
            "minga-agent-step-working",
        ])
        .build();
    row.append(&lbl);
    row
}

#[cfg(test)]
mod tests {
    use minga_wire::hand::agent_conversation::{
        AutoApproval, PreviewKind, ToolCall, ToolCallFooter, ToolCallHeader, ToolStatus,
    };

    use super::*;

    fn tool(
        id: u32,
        name: &[u8],
        sentence: &str,
        state: u8,
        duration_ms: u32,
    ) -> Arc<TranscriptMessage> {
        let status = match state {
            5 => ToolStatus::Error,
            6 | 4 => ToolStatus::Complete,
            _ => ToolStatus::Running,
        };
        Arc::new(TranscriptMessage {
            id,
            body: MessageBody::ToolCall(ToolCall {
                header: ToolCallHeader {
                    status,
                    error: state == 5,
                    collapsed: true,
                    duration_ms,
                    name: name.to_vec(),
                    summary: Vec::new(),
                    state,
                    step: sentence.as_bytes().to_vec(),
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

    fn thought(id: u32, text: &str, collapsed: bool) -> Arc<TranscriptMessage> {
        Arc::new(TranscriptMessage {
            id,
            body: MessageBody::Thinking {
                collapsed,
                text: text.as_bytes().to_vec(),
                duration_ms: 0,
            },
        })
    }

    #[test]
    fn empty_entries_report_working_placeholder() {
        let entries = Vec::new();
        let analysis = RailAnalysis::inspect(&entries, true, false);
        let summary = analysis.summary(&entries);
        assert_eq!(summary.title, "Working\u{2026}");
        assert_eq!(summary.trailing, "");
        assert_eq!(summary.state, SpineState::Working);
        assert!(analysis.default_folded);
    }

    #[test]
    fn active_rail_reports_live_thinking_or_running_tool_and_step_count() {
        let entries = vec![
            tool(1, b"read_file", "Read lib/a.ex", 6, 120),
            thought(2, "Considering next edit", false),
        ];
        let analysis = RailAnalysis::inspect(&entries, true, false);
        let summary = analysis.summary(&entries);
        assert_eq!(summary.title, "Thinking\u{2026}");
        assert_eq!(summary.trailing, "1 step");
        assert_eq!(summary.state, SpineState::Working);
        assert!(!analysis.default_folded);

        let running_entries = vec![
            tool(1, b"read_file", "Read lib/a.ex", 6, 120),
            tool(2, b"shell", "Running `cargo test`", 1, 0),
        ];
        let running_analysis = RailAnalysis::inspect(&running_entries, true, false);
        let running_summary = running_analysis.summary(&running_entries);
        assert_eq!(running_summary.title, "Running cargo test\u{2026}");
        assert_eq!(running_summary.trailing, "2 steps");
        assert_eq!(running_summary.state, SpineState::Working);
    }

    #[test]
    fn a_waiting_step_takes_the_place_of_the_working_footer() {
        let mut entries = vec![tool(1, b"read_file", "Read a.ex", 6, 120)];
        assert!(RailAnalysis::inspect(&entries, true, false).shows_working_footer);

        entries.push(tool(2, b"read_file", "Waiting to read b.ex", 3, 0));
        let analysis = RailAnalysis::inspect(&entries, true, false);
        assert!(!analysis.shows_working_footer);
        assert_eq!(
            analysis
                .tool_entries
                .iter()
                .map(|message| message.id)
                .collect::<Vec<_>>(),
            vec![1, 2]
        );
    }

    #[test]
    fn completed_rail_aggregates_reads_edits_searches_commands_and_tool_groups() {
        let entries = vec![
            tool(1, b"read_file", "Read lib/a.ex", 6, 100),
            tool(2, b"tool_group", "Searched 3 patterns", 6, 200),
            tool(3, b"minga_tool_group", "Read 2 files", 6, 100),
            tool(4, b"edit_file", "Edited lib/a.ex", 6, 150),
            tool(5, b"shell", "Ran mix test", 6, 450),
        ];
        let analysis = RailAnalysis::inspect(&entries, false, true);
        let summary = analysis.summary(&entries);
        assert_eq!(
            summary.title,
            "Read 3 files, edited 1 file, searched 3 times, ran 1 command"
        );
        assert_eq!(summary.trailing, "1.0 s");
        assert_eq!(summary.state, SpineState::Done);
        assert!(analysis.default_folded);
    }

    #[test]
    fn failed_or_stopped_steps_keep_rail_unfolded_after_turn_finishes() {
        let entries = vec![
            tool(1, b"read_file", "Read lib/a.ex", 6, 100),
            tool(2, b"shell", "Ran mix test", 5, 300),
        ];
        let analysis = RailAnalysis::inspect(&entries, false, true);
        let summary = analysis.summary(&entries);
        assert_eq!(summary.title, "Read 1 file, 1 failed");
        assert_eq!(summary.state, SpineState::Failed);
        assert!(!analysis.default_folded);
    }
}
