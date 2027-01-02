//! Quiet single-fold turn activity rail (`AgentActivityRailView.swift`).
//!
//! Groups contiguous `Thinking` and `ToolCall` entries between narrative prose into a borderless
//! `12 px` disclosure line that stays collapsed while working and expands under a subtle `1.5 px`
//! left rule inside a bounded scroll region on demand or when a step fails, is stopped, or offers
//! folder recovery.

use std::cell::{Cell, RefCell};
use std::collections::{BTreeSet, HashMap};
use std::rc::Rc;
use std::sync::Arc;

use gtk::prelude::*;
use gtk::{glib, graphene, pango, pango::WrapMode};
use gtk4 as gtk;
use minga_model::design_tokens::SpineState;
use minga_wire::hand::agent_conversation::{MessageBody, TranscriptMessage};

use super::markdown;
use super::pane_label::{MARK_SIZE_PX, build_state_mark};
use super::tool_card::{
    ToolSentenceParts, ToolStepMeta, build_chevron, build_command_sentence_row,
    build_rail_check_mark, build_running_metadata, duration_label, extract_tool_parts,
    render_tool_card_in_rail_with_meta, resolved_state, split_sentence_parts,
};
use super::transcript::{LIVE_THINKING_LINES, build_brain_icon, last_lines};
use crate::editor::columns::checked_text;
use crate::style::metrics;
use crate::surface::IntentSink;

struct PreRailScrollAnchor {
    old_scroll_y: f64,
    bounds: HashMap<usize, (f64, f64)>,
}

struct PendingRailScrollAnchor {
    generation: u64,
    widget: gtk::Widget,
    old_y: f64,
    old_scroll_y: f64,
}

struct RailScrollHandle {
    scroller: glib::WeakRef<gtk::ScrolledWindow>,
    vbox: glib::WeakRef<gtk::Box>,
    shared_rail_id: Rc<Cell<u32>>,
    programmatic: Rc<Cell<bool>>,
    is_working: Rc<Cell<bool>>,
    pending_anchor: RefCell<Option<PendingRailScrollAnchor>>,
    pending_anchor_gen: Cell<u64>,
    scroll_states: Rc<RefCell<HashMap<u32, RailScrollState>>>,
}

impl RailScrollHandle {
    fn has_pending_anchor(&self) -> bool {
        self.pending_anchor.borrow().is_some()
    }

    fn clear_pending_anchor(&self) {
        self.pending_anchor_gen
            .set(self.pending_anchor_gen.get().wrapping_add(1));
        *self.pending_anchor.borrow_mut() = None;
    }

    fn try_apply_pending_anchor(&self, from_scroll_signal: bool) -> bool {
        let Some((expected_gen, widget, old_y, old_scroll_y)) = self
            .pending_anchor
            .borrow()
            .as_ref()
            .map(|a| (a.generation, a.widget.clone(), a.old_y, a.old_scroll_y))
        else {
            return false;
        };

        let rail_id = self.shared_rail_id.get();
        let following_tail = self
            .scroll_states
            .borrow()
            .get(&rail_id)
            .is_none_or(|s| s.following_tail);
        if following_tail || self.pending_anchor_gen.get() != expected_gen {
            *self.pending_anchor.borrow_mut() = None;
            return false;
        }

        let Some(vbox) = self.vbox.upgrade() else {
            *self.pending_anchor.borrow_mut() = None;
            return false;
        };
        let Some(scroller) = self.scroller.upgrade() else {
            *self.pending_anchor.borrow_mut() = None;
            return false;
        };
        let Some(new_y) = widget.compute_bounds(&vbox).map(|b| f64::from(b.y())) else {
            *self.pending_anchor.borrow_mut() = None;
            return false;
        };

        let delta = new_y - old_y;
        let vadj = scroller.vadjustment();
        if delta.abs() > 0.5 {
            *self.pending_anchor.borrow_mut() = None;
            let max_val = (vadj.upper() - vadj.page_size()).max(0.0);
            let target = (old_scroll_y + delta).clamp(0.0, max_val);
            self.programmatic.set(true);
            vadj.set_value(target);
            self.programmatic.set(false);
            let applied = vadj.value();
            let mut map = self.scroll_states.borrow_mut();
            let st = map.entry(rail_id).or_default();
            st.offset_y = applied;
            st.following_tail = false;
            return true;
        }

        if !from_scroll_signal {
            *self.pending_anchor.borrow_mut() = None;
        }
        false
    }
}

struct RailHandle {
    weak_root: glib::WeakRef<gtk::Box>,
    shared_rail_id: Rc<Cell<u32>>,
    scroll_handle: RefCell<Option<Rc<RailScrollHandle>>>,
}

thread_local! {
    static RAIL_HANDLES: RefCell<HashMap<usize, Rc<RailHandle>>> =
        RefCell::new(HashMap::new());
}

fn register_rail_handle(root: &gtk::Box, initial_id: u32) -> Rc<RailHandle> {
    let handle = Rc::new(RailHandle {
        weak_root: root.downgrade(),
        shared_rail_id: Rc::new(Cell::new(initial_id)),
        scroll_handle: RefCell::new(None),
    });
    let key = root.as_ptr() as usize;
    RAIL_HANDLES.with(|map| {
        let mut map = map.borrow_mut();
        map.retain(|_, entry| entry.weak_root.upgrade().is_some());
        map.insert(key, Rc::clone(&handle));
    });
    handle
}

fn lookup_and_update_rail_handle(root: &gtk::Box, next_id: u32) -> Option<Rc<RailHandle>> {
    let key = root.as_ptr() as usize;
    RAIL_HANDLES.with(|map| {
        let map = map.borrow();
        map.get(&key).and_then(|handle| {
            handle.weak_root.upgrade().map(|_| {
                handle.shared_rail_id.set(next_id);
                Rc::clone(handle)
            })
        })
    })
}

/// Distance from the bottom within which an expanded rail still follows the tail.
pub const RAIL_BOTTOM_SLACK: f64 = 4.0;

/// Persistent UI state for one activity rail across streaming updates.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RailState {
    pub user_fold_override: Option<bool>,
    pub acknowledged_attention_ids: BTreeSet<u32>,
    pub was_working: bool,
}

/// Persistent scroll state for one expanded activity rail across streaming rebuilds.
#[derive(Clone, Debug, PartialEq)]
pub struct RailScrollState {
    pub offset_y: f64,
    pub following_tail: bool,
    pub last_scrolled_attention_id: Option<u32>,
}

impl Default for RailScrollState {
    fn default() -> Self {
        Self {
            offset_y: 0.0,
            following_tail: true,
            last_scrolled_attention_id: None,
        }
    }
}

/// Computes the vertical scroll offset to restore after a rail update without yanking readers away from earlier steps.
pub fn next_rail_scroll_offset(
    state: &RailScrollState,
    is_working: bool,
    upper: f64,
    page_size: f64,
) -> f64 {
    let max_val = (upper - page_size).max(0.0);
    if is_working && state.following_tail {
        max_val
    } else {
        state.offset_y.clamp(0.0, max_val)
    }
}

/// Records a reader-initiated vertical scroll offset and whether the rail remains pinned to the tail.
pub fn record_user_scroll(state: &mut RailScrollState, value: f64, upper: f64, page_size: f64) {
    if upper <= 0.0 || page_size <= 0.0 {
        return;
    }
    let max_val = (upper - page_size).max(0.0);
    let clamped = value.clamp(0.0, max_val);
    state.offset_y = clamped;
    state.following_tail = (max_val - clamped) <= RAIL_BOTTOM_SLACK;
}

/// Action triggered by clicking or activating the activity rail disclosure header.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum RailUiAction {
    ToggleFold {
        folded: bool,
        acknowledged_attention_ids: Vec<u32>,
    },
}

/// Computed dynamic header for an activity rail (`AgentActivityRailSummary.Header`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RailHeaderSummary {
    pub title: String,
    pub trailing: String,
    pub state: SpineState,
    pub command_parts: Option<ToolSentenceParts>,
}

/// Metadata distilled from one rail's entries so both `TranscriptView` and `render_activity_rail` agree on fold & working state.
pub struct RailAnalysis<'a> {
    pub tool_entries: Vec<&'a Arc<TranscriptMessage>>,
    pub attention_entry_ids: Vec<u32>,
    pub live_thinking: Option<&'a Arc<TranscriptMessage>>,
    pub running_tool: Option<&'a Arc<TranscriptMessage>>,
    pub is_working: bool,
    pub has_failure: bool,
    pub has_stopped: bool,
    pub has_folder_recovery: bool,
    pub default_folded: bool,
}

impl<'a> RailAnalysis<'a> {
    pub fn inspect(
        entries: &'a [Arc<TranscriptMessage>],
        is_active_phase: bool,
        _followed_by_prose: bool,
    ) -> Self {
        let mut tool_entries = Vec::new();
        let mut attention_entry_ids = Vec::new();
        let mut has_failure = false;
        let mut has_stopped = false;
        let mut has_folder_recovery = false;
        let mut running_tool: Option<&'a Arc<TranscriptMessage>> = None;

        for msg in entries {
            if let Some(parts) = extract_tool_parts(&msg.body) {
                let state = resolved_state(parts.header);
                let mut needs_attention = false;
                match state {
                    SpineState::Failed => {
                        has_failure = true;
                        needs_attention = true;
                    }
                    SpineState::Stopped => {
                        has_stopped = true;
                        needs_attention = true;
                    }
                    SpineState::Working => running_tool = Some(msg),
                    _ => {}
                }
                if parts.folder_recovery.is_some() {
                    has_folder_recovery = true;
                    needs_attention = true;
                }
                if needs_attention {
                    attention_entry_ids.push(msg.id);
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

        let default_folded = if entries.is_empty() {
            true
        } else {
            !(has_failure || has_stopped || has_folder_recovery)
        };

        RailAnalysis {
            tool_entries,
            attention_entry_ids,
            live_thinking,
            running_tool,
            is_working,
            has_failure,
            has_stopped,
            has_folder_recovery,
            default_folded,
        }
    }

    pub fn keeps_open_when_finished(&self) -> bool {
        self.has_failure || self.has_stopped || self.has_folder_recovery
    }

    /// Returns the newest attention entry ID that the user has not acknowledged by toggling the rail.
    pub fn unacknowledged_attention_id(&self, acknowledged: &BTreeSet<u32>) -> Option<u32> {
        self.attention_entry_ids
            .iter()
            .copied()
            .rev()
            .find(|id| !acknowledged.contains(id))
    }

    /// Resolves effective fold state and any unacknowledged attention entry that must reopen the rail.
    pub fn resolve_folded(&self, state: &RailState, has_entries: bool) -> (bool, Option<u32>) {
        if !has_entries {
            return (true, None);
        }
        if let Some(attn_id) = self.unacknowledged_attention_id(&state.acknowledged_attention_ids) {
            return (false, Some(attn_id));
        }
        (
            state.user_fold_override.unwrap_or(self.default_folded),
            None,
        )
    }

    pub fn summary(&self, entries: &[Arc<TranscriptMessage>], folded: bool) -> RailHeaderSummary {
        if entries.is_empty() {
            return RailHeaderSummary {
                title: format!("{}\u{2026}", SpineState::Working.token().word),
                trailing: String::new(),
                state: SpineState::Working,
                command_parts: None,
            };
        }

        if self.is_working {
            let count = self.tool_entries.len();
            let count_label = if count > 0 {
                let unit = if count == 1 { "step" } else { "steps" };
                format!("{count} {unit}")
            } else {
                String::new()
            };
            if !folded {
                let title = if count > 0 {
                    format!(
                        "{} \u{00b7} {count_label}",
                        SpineState::Working.token().word
                    )
                } else {
                    format!("{}\u{2026}", SpineState::Working.token().word)
                };
                return RailHeaderSummary {
                    title,
                    trailing: String::new(),
                    state: SpineState::Working,
                    command_parts: None,
                };
            }
            if self.live_thinking.is_some() {
                return RailHeaderSummary {
                    title: "Thinking\u{2026}".to_string(),
                    trailing: count_label,
                    state: SpineState::Working,
                    command_parts: None,
                };
            }
            if let Some(running) = self.running_tool {
                let (title, command_parts) = active_phrase(running);
                return RailHeaderSummary {
                    title,
                    trailing: count_label,
                    state: SpineState::Working,
                    command_parts,
                };
            }
            return RailHeaderSummary {
                title: format!("{}\u{2026}", SpineState::Working.token().word),
                trailing: count_label,
                state: SpineState::Working,
                command_parts: None,
            };
        }

        if self.tool_entries.is_empty() {
            return RailHeaderSummary {
                title: "Thought".to_string(),
                trailing: String::new(),
                state: SpineState::Done,
                command_parts: None,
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
            command_parts: None,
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

fn active_phrase(entry: &TranscriptMessage) -> (String, Option<ToolSentenceParts>) {
    let tool_name = extract_tool_parts(&entry.body)
        .map(|parts| checked_text(&parts.header.name).into_owned())
        .unwrap_or_default();
    let raw = tool_sentence_text(entry);
    let parts = split_sentence_parts(&raw, &tool_name);
    let combined = if parts.target.is_empty() {
        parts.verb.clone()
    } else {
        format!("{} {}{}", parts.verb, parts.target, parts.suffix)
    };
    let title = if combined.ends_with('\u{2026}') {
        combined
    } else {
        format!("{combined}\u{2026}")
    };
    if !parts.is_command || parts.target.is_empty() {
        return (title, None);
    }
    let suffix = if !parts.suffix.is_empty() {
        if parts.suffix.ends_with('\u{2026}') {
            parts.suffix
        } else {
            format!("{}\u{2026}", parts.suffix)
        }
    } else if parts.target.ends_with('\u{2026}') {
        String::new()
    } else {
        "\u{2026}".to_string()
    };
    let command_parts = ToolSentenceParts {
        verb: parts.verb,
        target: parts.target,
        suffix,
        is_command: true,
    };
    (title, Some(command_parts))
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
    unacknowledged_attention_id: Option<u32>,
    actions_enabled: bool,
    sink: &IntentSink,
    scroll_states: &Rc<RefCell<HashMap<u32, RailScrollState>>>,
    on_ui_action: Rc<dyn Fn(u32, RailUiAction)>,
) -> gtk::Box {
    let empty = HashMap::new();
    render_activity_rail_with_stop_keys(
        rail_id,
        entries,
        is_active_phase,
        followed_by_prose,
        folded,
        unacknowledged_attention_id,
        actions_enabled,
        &empty,
        sink,
        scroll_states,
        on_ui_action,
    )
}

/// Renders one grouped turn activity rail with active per-entry stop shortcuts.
#[allow(clippy::too_many_arguments)]
pub fn render_activity_rail_with_stop_keys(
    rail_id: u32,
    entries: &[Arc<TranscriptMessage>],
    is_active_phase: bool,
    followed_by_prose: bool,
    folded: bool,
    unacknowledged_attention_id: Option<u32>,
    actions_enabled: bool,
    stop_keys: &HashMap<u32, String>,
    sink: &IntentSink,
    scroll_states: &Rc<RefCell<HashMap<u32, RailScrollState>>>,
    on_ui_action: Rc<dyn Fn(u32, RailUiAction)>,
) -> gtk::Box {
    let step_meta: HashMap<u32, ToolStepMeta> = stop_keys
        .iter()
        .map(|(&id, key)| {
            (
                id,
                ToolStepMeta {
                    stop_key: key.clone(),
                    ..Default::default()
                },
            )
        })
        .collect();
    render_activity_rail_with_meta(
        rail_id,
        entries,
        is_active_phase,
        followed_by_prose,
        folded,
        unacknowledged_attention_id,
        actions_enabled,
        &step_meta,
        sink,
        scroll_states,
        on_ui_action,
    )
}

/// Renders one grouped turn activity rail with companion `0xB9` per-entry metadata.
#[allow(clippy::too_many_arguments)]
pub fn render_activity_rail_with_meta(
    rail_id: u32,
    entries: &[Arc<TranscriptMessage>],
    is_active_phase: bool,
    followed_by_prose: bool,
    folded: bool,
    unacknowledged_attention_id: Option<u32>,
    actions_enabled: bool,
    step_meta: &HashMap<u32, ToolStepMeta>,
    sink: &IntentSink,
    scroll_states: &Rc<RefCell<HashMap<u32, RailScrollState>>>,
    on_ui_action: Rc<dyn Fn(u32, RailUiAction)>,
) -> gtk::Box {
    let analysis = RailAnalysis::inspect(entries, is_active_phase, followed_by_prose);
    let info = analysis.summary(entries, folded);

    let root = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(0)
        .hexpand(true)
        .css_classes(["minga-agent-rail"])
        .build();
    let rail_handle = register_rail_handle(&root, rail_id);
    let shared_rail_id = Rc::clone(&rail_handle.shared_rail_id);

    let running_meta =
        if folded && info.state == SpineState::Working && analysis.live_thinking.is_none() {
            analysis.running_tool.and_then(|msg| step_meta.get(&msg.id))
        } else {
            None
        };

    let header = build_header_bar(
        &shared_rail_id,
        entries,
        &analysis,
        &info,
        folded,
        running_meta,
        &on_ui_action,
    );
    root.append(&header);

    if !folded && !entries.is_empty() {
        let pending_attention_id = unacknowledged_attention_id.filter(|id| {
            scroll_states
                .borrow()
                .get(&rail_id)
                .and_then(|s| s.last_scrolled_attention_id)
                != Some(*id)
        });
        let (scroller, scroll_handle) = build_expanded_body(
            &shared_rail_id,
            entries,
            &analysis,
            pending_attention_id,
            actions_enabled,
            step_meta,
            sink,
            scroll_states,
        );
        *rail_handle.scroll_handle.borrow_mut() = Some(scroll_handle);
        root.append(&scroller);
    }

    root
}

/// Updates an existing activity rail widget in place when leading steps are trimmed or trailing steps change, preserving the rail container and surviving entry widgets.
#[allow(clippy::too_many_arguments)]
pub fn try_update_activity_rail_in_place(
    widget: &gtk::Widget,
    old_entries: &[Arc<TranscriptMessage>],
    old_is_active_phase: bool,
    old_followed_by_prose: bool,
    old_folded: bool,
    old_step_meta: &HashMap<u32, ToolStepMeta>,
    new_rail_id: u32,
    new_entries: &[Arc<TranscriptMessage>],
    new_is_active_phase: bool,
    new_followed_by_prose: bool,
    new_folded: bool,
    new_unacknowledged_attention_id: Option<u32>,
    actions_enabled: bool,
    new_step_meta: &HashMap<u32, ToolStepMeta>,
    sink: &IntentSink,
    scroll_states: &Rc<RefCell<HashMap<u32, RailScrollState>>>,
    on_ui_action: Rc<dyn Fn(u32, RailUiAction)>,
) -> bool {
    if old_folded != new_folded || new_entries.is_empty() {
        return false;
    }
    let Some(root) = widget.downcast_ref::<gtk::Box>() else {
        return false;
    };
    let Some(rail_handle) = lookup_and_update_rail_handle(root, new_rail_id) else {
        return false;
    };
    let shared_rail_id = Rc::clone(&rail_handle.shared_rail_id);

    let new_analysis =
        RailAnalysis::inspect(new_entries, new_is_active_phase, new_followed_by_prose);
    if !new_folded {
        let pending_attention_id = new_unacknowledged_attention_id.filter(|id| {
            scroll_states
                .borrow()
                .get(&new_rail_id)
                .and_then(|s| s.last_scrolled_attention_id)
                != Some(*id)
        });
        if pending_attention_id.is_some() {
            return false;
        }
        let Some(scroller) = root
            .first_child()
            .and_then(|header| header.next_sibling())
            .and_then(|w| w.downcast::<gtk::ScrolledWindow>().ok())
        else {
            return false;
        };
        let Some(vbox) = scroller.child().and_then(|c| {
            if let Some(vp) = c.downcast_ref::<gtk::Viewport>() {
                vp.child()
                    .and_then(|inner| inner.downcast::<gtk::Box>().ok())
            } else {
                c.downcast::<gtk::Box>().ok()
            }
        }) else {
            return false;
        };

        let mut old_children = Vec::new();
        let mut cur = vbox.first_child();
        while let Some(child) = cur {
            cur = child.next_sibling();
            old_children.push(child);
        }
        if old_children.len() != old_entries.len() {
            return false;
        }

        let scroll_handle = rail_handle.scroll_handle.borrow().clone();
        if let Some(ref sh) = scroll_handle {
            sh.is_working.set(new_analysis.is_working);
        }
        let following_tail = scroll_states
            .borrow()
            .get(&new_rail_id)
            .is_none_or(|s| s.following_tail);
        let pre_anchor: Option<PreRailScrollAnchor> = if !following_tail {
            let old_scroll_y = scroller.vadjustment().value();
            let bounds = old_children
                .iter()
                .filter_map(|child| {
                    child.compute_bounds(&vbox).map(|b| {
                        (
                            child.as_ptr() as usize,
                            (f64::from(b.y()), f64::from(b.height())),
                        )
                    })
                })
                .collect();
            Some(PreRailScrollAnchor {
                old_scroll_y,
                bounds,
            })
        } else {
            if let Some(ref sh) = scroll_handle {
                sh.clear_pending_anchor();
            }
            None
        };

        if new_analysis.has_failure {
            vbox.add_css_class("minga-agent-rail-body-failed");
        } else {
            vbox.remove_css_class("minga-agent-rail-body-failed");
        }
        if new_analysis.is_working {
            vbox.add_css_class("minga-agent-rail-body-working");
        } else {
            vbox.remove_css_class("minga-agent-rail-body-working");
        }

        let old_analysis =
            RailAnalysis::inspect(old_entries, old_is_active_phase, old_followed_by_prose);
        let old_live_id = old_analysis.live_thinking.map(|m| m.id);
        let new_live_id = new_analysis.live_thinking.map(|m| m.id);

        let mut old_slots: Vec<Option<(Arc<TranscriptMessage>, gtk::Widget)>> = old_entries
            .iter()
            .cloned()
            .zip(old_children)
            .map(Some)
            .collect();
        let mut search_from = 0usize;
        let mut prev_widget: Option<gtk::Widget> = None;
        let mut surviving_rows: Vec<gtk::Widget> = Vec::new();

        for new_entry in new_entries {
            let new_is_live = Some(new_entry.id) == new_live_id;
            let new_meta = new_step_meta.get(&new_entry.id);
            let match_idx = (search_from..old_slots.len()).find(|&idx| {
                old_slots[idx]
                    .as_ref()
                    .is_some_and(|(old_entry, _)| old_entry.id == new_entry.id && new_entry.id > 0)
            });

            if let Some(idx) = match_idx {
                for slot in &mut old_slots[search_from..idx] {
                    if let Some((_, removed)) = slot.take() {
                        vbox.remove(&removed);
                    }
                }
                if let Some((old_entry, old_row)) = old_slots[idx].take() {
                    let old_is_live = Some(old_entry.id) == old_live_id;
                    let old_meta = old_step_meta.get(&old_entry.id);
                    let row = if (old_entry == *new_entry
                        && old_is_live == new_is_live
                        && old_meta == new_meta)
                        || (old_is_live == new_is_live
                            && try_update_thinking_row_in_place(
                                &old_row,
                                &old_entry,
                                new_entry,
                                new_is_live,
                            )) {
                        surviving_rows.push(old_row.clone());
                        old_row
                    } else {
                        let replacement = render_rail_entry(
                            new_entry,
                            new_is_live,
                            actions_enabled,
                            new_meta,
                            sink,
                        );
                        replacement.insert_after(&vbox, Some(&old_row));
                        vbox.remove(&old_row);
                        replacement
                    };
                    prev_widget = Some(row);
                }
                search_from = idx + 1;
            } else {
                let row =
                    render_rail_entry(new_entry, new_is_live, actions_enabled, new_meta, sink);
                if let Some(ref prev) = prev_widget {
                    row.insert_after(&vbox, Some(prev));
                } else {
                    vbox.prepend(&row);
                }
                prev_widget = Some(row);
            }
        }

        for slot in &mut old_slots[search_from..] {
            if let Some((_, removed)) = slot.take() {
                vbox.remove(&removed);
            }
        }

        if let (
            Some(PreRailScrollAnchor {
                old_scroll_y,
                bounds: pre_bounds,
            }),
            Some(sh),
        ) = (pre_anchor, scroll_handle)
        {
            let keep_existing = sh
                .pending_anchor
                .borrow()
                .as_ref()
                .is_some_and(|existing| surviving_rows.iter().any(|w| w == &existing.widget));
            if !keep_existing {
                let candidate = surviving_rows
                    .iter()
                    .filter_map(|w| {
                        pre_bounds
                            .get(&(w.as_ptr() as usize))
                            .map(|&(y, h)| (w, y, h))
                    })
                    .find(|&(_, y, h)| y + h >= old_scroll_y - 1.0)
                    .or_else(|| {
                        surviving_rows.iter().rev().find_map(|w| {
                            pre_bounds
                                .get(&(w.as_ptr() as usize))
                                .map(|&(y, h)| (w, y, h))
                        })
                    });

                if let Some((widget, old_y, _)) = candidate {
                    let next_gen = sh.pending_anchor_gen.get().wrapping_add(1);
                    sh.pending_anchor_gen.set(next_gen);
                    *sh.pending_anchor.borrow_mut() = Some(PendingRailScrollAnchor {
                        generation: next_gen,
                        widget: widget.clone(),
                        old_y,
                        old_scroll_y,
                    });
                    let sh_weak = Rc::downgrade(&sh);
                    let post_layout = Cell::new(false);
                    vbox.add_tick_callback(move |_, _| {
                        let Some(handle) = sh_weak.upgrade() else {
                            return glib::ControlFlow::Break;
                        };
                        if handle.pending_anchor_gen.get() != next_gen {
                            return glib::ControlFlow::Break;
                        }
                        if !post_layout.get() {
                            post_layout.set(true);
                            return glib::ControlFlow::Continue;
                        }
                        handle.try_apply_pending_anchor(false);
                        glib::ControlFlow::Break
                    });
                } else {
                    sh.clear_pending_anchor();
                }
            }
        }
    }

    let info = new_analysis.summary(new_entries, new_folded);
    let running_meta = if new_folded
        && info.state == SpineState::Working
        && new_analysis.live_thinking.is_none()
    {
        new_analysis
            .running_tool
            .and_then(|msg| new_step_meta.get(&msg.id))
    } else {
        None
    };

    if let Some(old_header) = root.first_child() {
        let had_focus =
            find_toggle_btn(&old_header).is_some_and(|btn| btn.has_focus() || btn.is_focus());
        let new_header = build_header_bar(
            &shared_rail_id,
            new_entries,
            &new_analysis,
            &info,
            new_folded,
            running_meta,
            &on_ui_action,
        );
        root.prepend(&new_header);
        root.remove(&old_header);
        if had_focus && let Some(btn) = find_toggle_btn(new_header.upcast_ref()) {
            btn.grab_focus();
        }
    }

    true
}

fn find_toggle_btn(root: &gtk::Widget) -> Option<gtk::Button> {
    if let Ok(btn) = root.clone().downcast::<gtk::Button>()
        && btn.has_css_class("minga-agent-rail-toggle-btn")
    {
        return Some(btn);
    }
    let mut child = root.first_child();
    while let Some(c) = child {
        if let Some(found) = find_toggle_btn(&c) {
            return Some(found);
        }
        child = c.next_sibling();
    }
    None
}

fn inline_thinking_text(text: &str, live: bool) -> String {
    if live {
        last_lines(text, LIVE_THINKING_LINES)
    } else {
        let trimmed = text.trim();
        if trimmed.is_empty() {
            "Thought".to_string()
        } else {
            format!("Thought: {trimmed}")
        }
    }
}

fn try_update_thinking_row_in_place(
    row: &gtk::Widget,
    old_entry: &TranscriptMessage,
    new_entry: &TranscriptMessage,
    live: bool,
) -> bool {
    let (
        MessageBody::Thinking { text: old_text, .. },
        MessageBody::Thinking { text: new_text, .. },
    ) = (&old_entry.body, &new_entry.body)
    else {
        return false;
    };
    let Some(vbox) = row.downcast_ref::<gtk::Box>() else {
        return false;
    };
    let mut child = vbox.first_child();
    let mut labels = Vec::new();
    while let Some(c) = child {
        if let Ok(lbl) = c.clone().downcast::<gtk::Label>() {
            labels.push(lbl);
        }
        child = c.next_sibling();
    }
    if labels.len() != 1 {
        return false;
    }
    let old_str = checked_text(old_text);
    let new_str = checked_text(new_text);
    let updated = inline_thinking_text(new_str.as_ref(), live);
    if live && updated.is_empty() {
        return false;
    }
    if !live && (old_str.trim().is_empty() != new_str.trim().is_empty()) {
        return false;
    }
    if live {
        markdown::update_label_preserving_selection_with(
            &labels[0],
            |l| l.set_label(&updated),
            markdown::translate_selection_after_line_trim,
        );
    } else {
        markdown::update_label_preserving_selection(&labels[0], |l| l.set_label(&updated));
        row.update_property(&[gtk::accessible::Property::Label(&updated)]);
    }
    true
}

fn build_header_bar(
    shared_rail_id: &Rc<Cell<u32>>,
    entries: &[Arc<TranscriptMessage>],
    analysis: &RailAnalysis<'_>,
    info: &RailHeaderSummary,
    folded: bool,
    running_meta: Option<&ToolStepMeta>,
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

    let is_quiet_folded_done = folded && info.state == SpineState::Done;
    let title_class = match info.state {
        SpineState::Working => "minga-agent-step-working",
        SpineState::Failed => "minga-agent-step-failed",
        SpineState::Done if is_quiet_folded_done => "minga-agent-rail-title-done-folded",
        SpineState::Done | SpineState::Stopped | SpineState::NeedsYou | SpineState::Waiting => {
            "minga-agent-rail-title-idle"
        }
    };
    let mut title_classes = vec!["minga-text-body"];
    if !is_quiet_folded_done {
        title_classes.push("minga-medium");
    }
    title_classes.push(title_class);
    if let Some(parts) = &info.command_parts {
        lead.append(&build_command_sentence_row(
            parts,
            &title_classes,
            title_class,
            pango::EllipsizeMode::Middle,
            false,
        ));
    } else {
        let title_lbl = gtk::Label::builder()
            .label(&info.title)
            .xalign(0.0)
            .valign(gtk::Align::Center)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(title_classes)
            .build();
        lead.append(&title_lbl);
    }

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
        .can_focus(can_toggle)
        .focusable(can_toggle)
        .css_classes(["flat", "minga-agent-rail-toggle-btn"])
        .build();
    if can_toggle {
        toggle_btn.set_cursor_from_name(Some("pointer"));
        let cb = Rc::clone(on_ui_action);
        let shared_id = Rc::clone(shared_rail_id);
        let attention_ids = analysis.attention_entry_ids.clone();
        toggle_btn.connect_clicked(move |_| {
            cb(
                shared_id.get(),
                RailUiAction::ToggleFold {
                    folded: !folded,
                    acknowledged_attention_ids: attention_ids.clone(),
                },
            );
        });
    }
    toggle_btn.update_property(&[gtk::accessible::Property::Label(&info.title)]);
    header.append(&toggle_btn);

    if can_toggle {
        let hint_lbl = gtk::Label::builder()
            .label(if folded {
                "\u{21a9} / za expand"
            } else {
                "\u{21a9} / za fold"
            })
            .single_line_mode(true)
            .valign(gtk::Align::Center)
            .visible(false)
            .accessible_role(gtk::AccessibleRole::Presentation)
            .css_classes(["minga-agent-rail-focus-hint"])
            .build();
        header.append(&hint_lbl);
    }

    if let Some(meta) = running_meta
        && let Some(badge) = build_running_metadata(
            meta.started_at_unix_ms,
            (!meta.stop_key.is_empty()).then_some(meta.stop_key.as_str()),
            meta.reference_now_unix_ms,
        )
    {
        header.append(&badge);
    } else if !info.trailing.is_empty() {
        let trailing_lbl = gtk::Label::builder()
            .label(&info.trailing)
            .single_line_mode(true)
            .valign(gtk::Align::Center)
            .css_classes(["minga-text-small", "monospace", "minga-muted"])
            .build();
        header.append(&trailing_lbl);
    }

    header
}

#[allow(clippy::too_many_arguments)]
fn try_scroll_to_attention(
    adj: &gtk::Adjustment,
    pending: &Cell<Option<u32>>,
    programmatic: &Cell<bool>,
    scroll_states: &RefCell<HashMap<u32, RailScrollState>>,
    rail_id: u32,
    vbox_weak: &glib::WeakRef<gtk::Box>,
    attn_weak: Option<&(u32, glib::WeakRef<gtk::Widget>)>,
) -> bool {
    let Some(attn_id) = pending.get() else {
        return true;
    };
    let upper = adj.upper();
    let page_size = adj.page_size();
    if upper <= 0.0 || page_size <= 0.0 {
        return false;
    }
    let Some((id, widget_weak)) = attn_weak else {
        return false;
    };
    if *id != attn_id {
        return false;
    }
    let Some(vbox) = vbox_weak.upgrade() else {
        return false;
    };
    let Some(widget) = widget_weak.upgrade() else {
        return false;
    };
    if widget.height() <= 0 {
        return false;
    }
    let Some(pt) = widget.compute_point(&vbox, &graphene::Point::new(0.0, 0.0)) else {
        return false;
    };

    let max_val = (upper - page_size).max(0.0);
    let center_pad = ((page_size - f64::from(widget.height())) * 0.5).max(0.0);
    let target = (f64::from(pt.y()) - center_pad).clamp(0.0, max_val);
    pending.set(None);
    programmatic.set(true);
    adj.set_value(target);
    programmatic.set(false);
    let mut map = scroll_states.borrow_mut();
    let st = map.entry(rail_id).or_default();
    st.offset_y = target;
    st.following_tail = false;
    st.last_scrolled_attention_id = Some(attn_id);
    true
}

#[allow(clippy::too_many_arguments)]
fn build_expanded_body(
    shared_rail_id: &Rc<Cell<u32>>,
    entries: &[Arc<TranscriptMessage>],
    analysis: &RailAnalysis<'_>,
    pending_attention_id: Option<u32>,
    actions_enabled: bool,
    step_meta: &HashMap<u32, ToolStepMeta>,
    sink: &IntentSink,
    scroll_states: &Rc<RefCell<HashMap<u32, RailScrollState>>>,
) -> (gtk::ScrolledWindow, Rc<RailScrollHandle>) {
    let mut classes = vec!["minga-agent-rail-body"];
    if analysis.has_failure {
        classes.push("minga-agent-rail-body-failed");
    } else if analysis.is_working {
        classes.push("minga-agent-rail-body-working");
    }

    let vbox = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(metrics::spacing::XS as i32)
        .hexpand(true)
        .css_classes(classes)
        .build();

    let live_id = analysis.live_thinking.map(|m| m.id);
    let mut attn_widget: Option<(u32, glib::WeakRef<gtk::Widget>)> = None;
    for entry in entries {
        let is_live = Some(entry.id) == live_id;
        let meta = step_meta.get(&entry.id);
        let row = render_rail_entry(entry, is_live, actions_enabled, meta, sink);
        if pending_attention_id == Some(entry.id) {
            attn_widget = Some((entry.id, row.downgrade()));
        }
        vbox.append(&row);
    }

    let scroller = gtk::ScrolledWindow::builder()
        .hscrollbar_policy(gtk::PolicyType::Never)
        .vscrollbar_policy(gtk::PolicyType::Automatic)
        .propagate_natural_height(true)
        .max_content_height(metrics::conversation::RAIL_MAX_HEIGHT_PX as i32)
        .hexpand(true)
        .child(&vbox)
        .build();

    let vadj = scroller.vadjustment();
    let programmatic = Rc::new(Cell::new(false));
    let is_working_cell = Rc::new(Cell::new(analysis.is_working));
    let pending_attention = Rc::new(Cell::new(pending_attention_id));
    let scroll_handle = Rc::new(RailScrollHandle {
        scroller: scroller.downgrade(),
        vbox: vbox.downgrade(),
        shared_rail_id: Rc::clone(shared_rail_id),
        programmatic: Rc::clone(&programmatic),
        is_working: Rc::clone(&is_working_cell),
        pending_anchor: RefCell::new(None),
        pending_anchor_gen: Cell::new(0),
        scroll_states: Rc::clone(scroll_states),
    });

    {
        let prog = Rc::clone(&programmatic);
        let states = Rc::clone(scroll_states);
        let shared_id = Rc::clone(shared_rail_id);
        let sh_weak = Rc::downgrade(&scroll_handle);
        vadj.connect_value_changed(move |adj| {
            if prog.get() {
                return;
            }
            if let Some(sh) = sh_weak.upgrade()
                && sh.has_pending_anchor()
            {
                let _ = sh.try_apply_pending_anchor(true);
                return;
            }
            let mut map = states.borrow_mut();
            let st = map.entry(shared_id.get()).or_default();
            record_user_scroll(st, adj.value(), adj.upper(), adj.page_size());
        });
    }

    {
        let is_working = Rc::clone(&is_working_cell);
        let prog = Rc::clone(&programmatic);
        let states = Rc::clone(scroll_states);
        let pending = Rc::clone(&pending_attention);
        let vbox_weak = vbox.downgrade();
        let shared_id = Rc::clone(shared_rail_id);
        let sh_weak = Rc::downgrade(&scroll_handle);
        vadj.connect_upper_notify(move |adj| {
            let rail_id = shared_id.get();
            let upper = adj.upper();
            let page_size = adj.page_size();
            if upper <= 0.0 || page_size <= 0.0 {
                return;
            }
            if pending.get().is_some() {
                if try_scroll_to_attention(
                    adj,
                    &pending,
                    &prog,
                    &states,
                    rail_id,
                    &vbox_weak,
                    attn_widget.as_ref(),
                ) {
                    return;
                }
                let adj_weak = adj.downgrade();
                let prog_idle = Rc::clone(&prog);
                let states_idle = Rc::clone(&states);
                let pending_idle = Rc::clone(&pending);
                let vbox_idle = vbox_weak.clone();
                let attn_idle = attn_widget.clone();
                glib::idle_add_local_once(move || {
                    if let Some(adj) = adj_weak.upgrade() {
                        let _ = try_scroll_to_attention(
                            &adj,
                            &pending_idle,
                            &prog_idle,
                            &states_idle,
                            rail_id,
                            &vbox_idle,
                            attn_idle.as_ref(),
                        );
                    }
                });
                return;
            }

            if sh_weak.upgrade().is_some_and(|sh| sh.has_pending_anchor()) {
                return;
            }

            let target = {
                let map = states.borrow();
                let default_state = RailScrollState::default();
                let current = map.get(&rail_id).unwrap_or(&default_state);
                next_rail_scroll_offset(current, is_working.get(), upper, page_size)
            };
            if (adj.value() - target).abs() > 0.5 {
                prog.set(true);
                adj.set_value(target);
                prog.set(false);
            }
            let mut map = states.borrow_mut();
            let st = map.entry(rail_id).or_default();
            st.offset_y = target;
        });
    }

    (scroller, scroll_handle)
}

fn render_rail_entry(
    entry: &TranscriptMessage,
    live_thinking: bool,
    actions_enabled: bool,
    meta: Option<&ToolStepMeta>,
    sink: &IntentSink,
) -> gtk::Widget {
    match &entry.body {
        MessageBody::Thinking { text, .. } => {
            build_inline_thinking_row(&checked_text(text), live_thinking).upcast()
        }
        other => {
            if let Some(parts) = extract_tool_parts(other) {
                let default_meta = ToolStepMeta::default();
                let meta = meta.unwrap_or(&default_meta);
                render_tool_card_in_rail_with_meta(
                    entry.id,
                    &parts,
                    actions_enabled,
                    true,
                    meta,
                    sink,
                )
                .upcast()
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
            .height_request(metrics::conversation::RAIL_ROW_MIN_HEIGHT_PX as i32)
            .build();
        row.append(&build_state_mark(SpineState::Working, MARK_SIZE_PX));
        let lbl = gtk::Label::builder()
            .label("Thinking\u{2026}")
            .xalign(0.0)
            .valign(gtk::Align::Center)
            .css_classes([
                "minga-text-body",
                "minga-medium",
                "minga-agent-step-working",
            ])
            .build();
        row.append(&lbl);
        vbox.append(&row);

        let shown = inline_thinking_text(text, true);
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

    let full = inline_thinking_text(text, false);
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
        let summary = analysis.summary(&entries, true);
        assert_eq!(summary.title, "Working\u{2026}");
        assert_eq!(summary.trailing, "");
        assert_eq!(summary.state, SpineState::Working);
        assert!(analysis.default_folded);
    }

    #[test]
    fn active_rail_starts_folded_and_uses_quiet_group_summary_when_expanded() {
        let entries = vec![
            tool(1, b"read_file", "Read lib/a.ex", 6, 120),
            thought(2, "Considering next edit", false),
        ];
        let analysis = RailAnalysis::inspect(&entries, true, false);
        assert!(analysis.default_folded);

        let folded_summary = analysis.summary(&entries, true);
        assert_eq!(folded_summary.title, "Thinking\u{2026}");
        assert_eq!(folded_summary.trailing, "1 step");
        assert_eq!(folded_summary.state, SpineState::Working);

        let expanded_summary = analysis.summary(&entries, false);
        assert_eq!(expanded_summary.title, "Working \u{00b7} 1 step");
        assert_eq!(expanded_summary.trailing, "");
        assert_eq!(expanded_summary.state, SpineState::Working);

        let running_entries = vec![
            tool(1, b"read_file", "Read lib/a.ex", 6, 120),
            tool(2, b"shell", "Running `cargo test`", 1, 0),
        ];
        let running_analysis = RailAnalysis::inspect(&running_entries, true, false);
        assert!(running_analysis.default_folded);

        let running_folded = running_analysis.summary(&running_entries, true);
        assert_eq!(running_folded.title, "Running cargo test\u{2026}");
        assert_eq!(running_folded.trailing, "2 steps");
        assert_eq!(
            running_folded.command_parts,
            Some(ToolSentenceParts {
                verb: "Running".to_string(),
                target: "cargo test".to_string(),
                suffix: "\u{2026}".to_string(),
                is_command: true,
            })
        );

        let running_expanded = running_analysis.summary(&running_entries, false);
        assert_eq!(running_expanded.title, "Working \u{00b7} 2 steps");
        assert_eq!(running_expanded.trailing, "");
        assert_eq!(running_expanded.command_parts, None);

        let clipped_entries = vec![tool(3, b"shell", "Running `cd lib && \u{2026}`", 1, 0)];
        let clipped_analysis = RailAnalysis::inspect(&clipped_entries, true, false);
        let clipped_folded = clipped_analysis.summary(&clipped_entries, true);
        assert_eq!(
            clipped_folded.command_parts,
            Some(ToolSentenceParts {
                verb: "Running".to_string(),
                target: "cd lib && \u{2026}".to_string(),
                suffix: String::new(),
                is_command: true,
            })
        );

        let read_entries = vec![tool(4, b"read_file", "Reading lib/a.ex", 1, 0)];
        let read_analysis = RailAnalysis::inspect(&read_entries, true, false);
        assert_eq!(
            read_analysis.summary(&read_entries, true).command_parts,
            None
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
        let summary = analysis.summary(&entries, true);
        assert_eq!(
            summary.title,
            "Read 3 files, edited 1 file, searched 3 times, ran 1 command"
        );
        assert_eq!(summary.trailing, "1.0 s");
        assert_eq!(summary.state, SpineState::Done);
        assert!(analysis.default_folded);
    }

    #[test]
    fn successful_edits_stay_folded_while_failed_or_stopped_steps_keep_rail_open() {
        let edit_entries = vec![tool(1, b"edit_file", "Edited lib/a.ex", 6, 120)];
        let edit_analysis = RailAnalysis::inspect(&edit_entries, false, false);
        assert!(edit_analysis.default_folded);
        assert!(!edit_analysis.keeps_open_when_finished());

        let failed_entries = vec![
            tool(1, b"read_file", "Read lib/a.ex", 6, 100),
            tool(2, b"shell", "Ran mix test", 5, 300),
        ];
        let failed_analysis = RailAnalysis::inspect(&failed_entries, false, true);
        let summary = failed_analysis.summary(&failed_entries, false);
        assert_eq!(summary.title, "Read 1 file, 1 failed");
        assert_eq!(summary.state, SpineState::Failed);
        assert!(!failed_analysis.default_folded);
        assert!(failed_analysis.keeps_open_when_finished());

        let stopped_entries = vec![tool(1, b"shell", "Stopped while running mix test", 4, 200)];
        let stopped_analysis = RailAnalysis::inspect(&stopped_entries, false, true);
        assert!(!stopped_analysis.default_folded);
        assert!(stopped_analysis.keeps_open_when_finished());
    }

    #[test]
    fn active_rail_auto_opens_immediately_on_failure_stop_or_folder_recovery() {
        let active_failed = vec![
            tool(1, b"shell", "Ran mix test", 5, 300),
            tool(2, b"read_file", "Reading lib/a.ex", 1, 0),
        ];
        let failed_analysis = RailAnalysis::inspect(&active_failed, true, false);
        assert!(failed_analysis.is_working);
        assert!(!failed_analysis.default_folded);

        let active_stopped = vec![
            tool(1, b"shell", "Stopped while running mix test", 4, 200),
            tool(2, b"read_file", "Reading lib/a.ex", 1, 0),
        ];
        let stopped_analysis = RailAnalysis::inspect(&active_stopped, true, false);
        assert!(stopped_analysis.is_working);
        assert!(!stopped_analysis.default_folded);

        let active_recovery = vec![Arc::new(TranscriptMessage {
            id: 1,
            body: MessageBody::ToolCallWithFolderRecovery {
                folder_recovery_offer: [1u8; 16],
                action_label: b"Choose folder".to_vec(),
                key_hint: b"SPC a f".to_vec(),
                call: ToolCall {
                    header: ToolCallHeader {
                        status: ToolStatus::Complete,
                        error: false,
                        collapsed: true,
                        duration_ms: 0,
                        name: b"list_directory".to_vec(),
                        summary: Vec::new(),
                        state: 6,
                        step: b"No working folder".to_vec(),
                    },
                    result: Vec::new(),
                    footer: ToolCallFooter {
                        auto_approved: AutoApproval::No,
                        preview_kind: PreviewKind::Args,
                        preview_lines: Vec::new(),
                    },
                },
            },
        })];
        let recovery_analysis = RailAnalysis::inspect(&active_recovery, true, false);
        assert!(recovery_analysis.is_working);
        assert!(!recovery_analysis.default_folded);
    }

    #[test]
    fn manual_fold_reopens_on_new_unacknowledged_attention_and_stays_folded_after_ack() {
        let healthy = vec![tool(1, b"read_file", "Read lib/a.ex", 6, 80)];
        let mut state = RailState {
            user_fold_override: Some(true),
            acknowledged_attention_ids: BTreeSet::new(),
            was_working: true,
        };
        let healthy_analysis = RailAnalysis::inspect(&healthy, true, false);
        assert_eq!(healthy_analysis.resolve_folded(&state, true), (true, None));

        // A new failure arrives after the manual fold -> overrides fold and targets entry 2.
        let with_first_failure = vec![
            tool(1, b"read_file", "Read lib/a.ex", 6, 80),
            tool(2, b"shell", "Ran mix test", 5, 300),
            tool(3, b"read_file", "Reading lib/b.ex", 1, 0),
        ];
        let first_fail_analysis = RailAnalysis::inspect(&with_first_failure, true, false);
        assert_eq!(
            first_fail_analysis.resolve_folded(&state, true),
            (false, Some(2))
        );

        // User refolds the rail, acknowledging entry 2 -> stays folded on ordinary updates.
        state.user_fold_override = Some(true);
        state
            .acknowledged_attention_ids
            .extend(first_fail_analysis.attention_entry_ids.iter().copied());
        assert_eq!(
            first_fail_analysis.resolve_folded(&state, true),
            (true, None)
        );

        // A newer attention entry arrives (entry 4) -> reopens again targeting entry 4.
        let with_second_failure = vec![
            tool(1, b"read_file", "Read lib/a.ex", 6, 80),
            tool(2, b"shell", "Ran mix test", 5, 300),
            tool(3, b"read_file", "Read lib/b.ex", 6, 40),
            tool(4, b"shell", "Stopped while running lint", 4, 200),
        ];
        let second_fail_analysis = RailAnalysis::inspect(&with_second_failure, true, false);
        assert_eq!(
            second_fail_analysis.resolve_folded(&state, true),
            (false, Some(4))
        );
    }

    #[test]
    fn rail_scroll_preserves_reader_position_when_scrolled_away_from_tail() {
        let mut scroll = RailScrollState::default();
        assert!(scroll.following_tail);

        // While pinned to the tail during an active turn, growth keeps following bottom.
        assert_eq!(next_rail_scroll_offset(&scroll, true, 500.0, 240.0), 260.0);

        // Reader scrolls up to inspect earlier steps.
        record_user_scroll(&mut scroll, 80.0, 500.0, 240.0);
        assert!(!scroll.following_tail);
        assert_eq!(scroll.offset_y, 80.0);

        // New step grows upper from 500 to 620 -> preserves 80 px offset instead of jumping to tail.
        assert_eq!(next_rail_scroll_offset(&scroll, true, 620.0, 240.0), 80.0);

        // Scrolling back near bottom re-enables tail following.
        record_user_scroll(&mut scroll, 378.0, 620.0, 240.0);
        assert!(scroll.following_tail);
        assert_eq!(next_rail_scroll_offset(&scroll, true, 700.0, 240.0), 460.0);
    }
}
