//! Native GTK4 Task Review surface (`gui_task_review`, 0xB6; `macos/Sources/Views/EditorChrome/TaskReviewPaneView.swift`; `TaskReviewPaneState.swift`; `design/boards/V41Review.dc.html`; `docs/design/surfaces.md`, "Review").
//!
//! Renders the BEAM's committed `GuiTaskReview` document paired with its window's committed row store in the exact split cell rectangle, with pinned header & action toolbar (with overflow menu), collapsible file tree, change/hunk selection, inline diff preview, conflict/incomplete and all-decided outcome banners, empty-state actions, BEAM-backed scrolling, fit reporting, Orca accessibility, Reduce Motion, and `:backdrop` dimming.

use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet};
use std::rc::Rc;
use std::sync::Arc;

use gtk::prelude::*;
use gtk::subclass::prelude::*;
use gtk::{cairo, gdk, glib, graphene, pango};
use gtk4 as gtk;
use minga_model::design_tokens::{ColorRole, SpineState};
use minga_model::window::Window;
use minga_wire::generated::enums::{TaskReviewFieldRole, TaskReviewNodeKind};
use minga_wire::generated::messages::{GuiTaskReview, Rect, TaskReviewField, TaskReviewNode};
use minga_wire::outbound::{GuiAction, TaskReviewCommand, TaskReviewDecision};

use super::agent::pane_label::{MARK_SIZE_PX, build_state_mark};
use super::agent::tool_card::build_chevron;
use super::editor::fit as fit_editor_grid;
use super::{IntentSink, Presented, Surface, SurfaceKind};
use crate::editor::columns::{RowColumns, checked_text};
use crate::editor::source::{EditorSource, SelectionKind};
use crate::editor::{CellMetrics, FontSpec, GridSize};
use crate::shell::intents::CommittedScrollFences;
use crate::shell::source::ModelSource;
use crate::style::{self, Rgb, RoleColors, metrics};

/// Sentinel `selected_line` sent when no change is selected (`TaskReviewEncoder.ex`, `@no_selection`).
pub const NO_SELECTION: u32 = u32::MAX;

/// Logical line numbers at or above this value belong to pinned stationary chrome (`Presentation.ex`, `@chrome_first`).
pub const CHROME_FIRST: u32 = 0xFFFFFFF0;

const FLAG_EXPANDABLE: u8 = 0x01;
const FLAG_NEW_FILE: u8 = 0x02;
const ACTION_DISCLOSE: u8 = 2;
const ACTION_COMMAND: u8 = 3;
const ACTION_REQUIRES_SELECTION: u8 = 4;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SplitEdge {
    None,
    Left,
    Right,
    Both,
}

/// Pure pane pixel projection matching `AgentChatFrame::compute_layout` and macOS `ConversationPaneGeometry.frame`.
pub fn compute_pane_rect(
    placement: Option<&Rect>,
    metrics: CellMetrics,
    grid: GridSize,
    avail_w: i32,
    avail_h: i32,
) -> (i32, i32, i32, i32, SplitEdge) {
    let avail_w = avail_w.max(1);
    let avail_h = avail_h.max(1);
    let Some(r) = placement.filter(|r| r.width > 0 && r.height > 0) else {
        return (0, 0, avail_w, avail_h, SplitEdge::None);
    };
    let x = (f64::from(r.col) * metrics.cell_w).round() as i32;
    let y = (f64::from(r.row) * metrics.pitch).round() as i32;
    let end_col = u32::from(r.col) + u32::from(r.width);
    let end_row = u32::from(r.row) + u32::from(r.height);
    let right = if end_col >= u32::from(grid.cols) {
        avail_w
    } else {
        (f64::from(end_col) * metrics.cell_w).round() as i32
    };
    let bottom = if end_row >= u32::from(grid.rows) {
        avail_h
    } else {
        (f64::from(end_row) * metrics.pitch).round() as i32
    };
    let w = (right.min(avail_w) - x).max(1);
    let h = (bottom.min(avail_h) - y).max(1);
    let has_left = r.col > 0;
    let has_right = end_col < u32::from(grid.cols);
    let edge = match (has_left, has_right) {
        (true, true) => SplitEdge::Both,
        (true, false) => SplitEdge::Left,
        (false, true) => SplitEdge::Right,
        (false, false) => SplitEdge::None,
    };
    (x, y, w, h, edge)
}

/// Computes `(columns, rows)` fit from an explicit pinned top height (`TaskReviewFit` in `TaskReviewPaneState.swift`).
pub fn compute_fit_pinned(
    width: i32,
    height: i32,
    pinned_height: i32,
    column_width: f64,
) -> (u16, u16) {
    let pitch = f64::from(metrics::task_review::ROW_PITCH_PX);
    let body_height = (f64::from(height) - f64::from(pinned_height.max(0))).max(0.0);
    let rows = (body_height / pitch)
        .floor()
        .clamp(0.0, f64::from(u16::MAX)) as u16;
    let inset = 2.0 * f64::from(metrics::task_review::HEADER_PADDING_H_PX);
    let cols = ((f64::from(width) - inset).max(0.0) / column_width.max(1.0))
        .floor()
        .clamp(0.0, f64::from(u16::MAX)) as u16;
    (cols, rows)
}

/// Computes `(columns, rows)` fit reserving `header_rows * row_pitch`.
pub fn compute_fit(width: i32, height: i32, header_rows: usize, column_width: f64) -> (u16, u16) {
    let pinned_height =
        (header_rows as i32).saturating_mul(metrics::task_review::ROW_PITCH_PX as i32);
    compute_fit_pinned(width, height, pinned_height, column_width)
}

pub fn is_pinned(node: &TaskReviewNode) -> bool {
    node.line >= CHROME_FIRST
        || matches!(
            node.kind,
            TaskReviewNodeKind::Header
                | TaskReviewNodeKind::Actions
                | TaskReviewNodeKind::Task
                | TaskReviewNodeKind::Summary
        )
}

pub fn is_expandable(node: &TaskReviewNode) -> bool {
    node.flags & FLAG_EXPANDABLE != 0
}

pub fn is_new_file(node: &TaskReviewNode) -> bool {
    node.flags & FLAG_NEW_FILE != 0
}

pub fn is_key_role(role: TaskReviewFieldRole) -> bool {
    matches!(
        role,
        TaskReviewFieldRole::Key
            | TaskReviewFieldRole::PrimaryKey
            | TaskReviewFieldRole::KeepKey
            | TaskReviewFieldRole::RejectKey
    )
}

pub fn is_essential_hint(field: &TaskReviewField) -> bool {
    matches!(
        field.role,
        TaskReviewFieldRole::KeepKey | TaskReviewFieldRole::RejectKey
    ) || field.text == b"="
}

pub fn is_bulk_decision(field: &TaskReviewField) -> bool {
    field.action == ACTION_COMMAND && field.role == TaskReviewFieldRole::Key && field.text == b"Y"
}

pub fn field_available(field: &TaskReviewField, offer: u64, selection_visible: bool) -> bool {
    if field.action == ACTION_REQUIRES_SELECTION {
        offer != 0 && selection_visible
    } else if is_bulk_decision(field) {
        offer != 0
    } else {
        true
    }
}

/// Maps a keyboard character + modifier mask to a `TaskReviewDecision` (`EditorNSView+Keyboard.swift:336-343`).
pub fn review_decision_for_key(codepoint: char, modifiers: u8) -> Option<TaskReviewDecision> {
    if modifiers & !0x01 != 0 {
        return None;
    }
    match codepoint {
        'y' => Some(TaskReviewDecision::Keep),
        'n' => Some(TaskReviewDecision::Reject),
        'Y' => Some(TaskReviewDecision::KeepAll),
        _ => None,
    }
}

fn action_keys(node: &TaskReviewNode) -> Vec<usize> {
    node.fields
        .iter()
        .enumerate()
        .filter_map(|(idx, f)| is_key_role(f.role).then_some(idx))
        .collect()
}

fn action_label_index(node: &TaskReviewNode, key_index: usize) -> Option<usize> {
    node.fields
        .iter()
        .enumerate()
        .skip(key_index + 1)
        .take_while(|(_, f)| !is_key_role(f.role))
        .find_map(|(idx, f)| {
            matches!(
                f.role,
                TaskReviewFieldRole::Action | TaskReviewFieldRole::PrimaryAction
            )
            .then_some(idx)
        })
}

fn is_trailing_file_field(field: &TaskReviewField, node: &TaskReviewNode) -> bool {
    if node.kind != TaskReviewNodeKind::File {
        return false;
    }
    matches!(
        field.role,
        TaskReviewFieldRole::Meta | TaskReviewFieldRole::Addition | TaskReviewFieldRole::Removal
    )
}

fn is_mono_field(field: &TaskReviewField, node: &TaskReviewNode) -> bool {
    matches!(
        field.role,
        TaskReviewFieldRole::File
            | TaskReviewFieldRole::Hunk
            | TaskReviewFieldRole::Position
            | TaskReviewFieldRole::Added
            | TaskReviewFieldRole::Removed
            | TaskReviewFieldRole::DiffCode
            | TaskReviewFieldRole::Connector
    ) || is_key_role(field.role)
        || node.kind == TaskReviewNodeKind::Header
}

fn font_step_for(field: &TaskReviewField, node: &TaskReviewNode) -> metrics::TypeStep {
    if node.kind == TaskReviewNodeKind::Outcome && field.role == TaskReviewFieldRole::Done {
        return metrics::TypeStep::Completion;
    }
    if matches!(
        node.kind,
        TaskReviewNodeKind::Task | TaskReviewNodeKind::Outcome
    ) && field.role == TaskReviewFieldRole::Title
    {
        return metrics::TypeStep::Title;
    }
    if node.kind == TaskReviewNodeKind::Section {
        return metrics::TypeStep::Small;
    }
    if matches!(
        field.role,
        TaskReviewFieldRole::Title
            | TaskReviewFieldRole::File
            | TaskReviewFieldRole::Current
            | TaskReviewFieldRole::PrimaryAction
    ) || (node.kind == TaskReviewNodeKind::EmptyAction
        && field.role == TaskReviewFieldRole::Action)
    {
        return metrics::TypeStep::Emphasis;
    }
    metrics::TypeStep::Body
}

/// Verification verdict parsed from a pinned verification `:summary` node.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct VerificationSummary {
    pub line: u32,
    pub state: Option<SpineState>,
    pub label: String,
    pub summary: String,
    pub key_text: Option<String>,
    pub action_label: String,
    pub action_index: usize,
}

/// Structured values extracted from BEAM `:task`, `:summary`, and verification nodes (`ReviewSummaryData` in `TaskReviewPaneView.swift`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ReviewSummaryData {
    pub state: Option<SpineState>,
    pub title: String,
    pub celebration_word: Option<String>,
    pub stop_field: Option<(u32, usize, String)>,
    pub verification: Option<VerificationSummary>,
    pub has_unavailable: bool,
    pub meta_summary: String,
    pub added_text: Option<String>,
    pub removed_text: Option<String>,
    pub kept: usize,
    pub rejected: usize,
    pub total: usize,
}

impl ReviewSummaryData {
    pub fn is_verification_node(node: &TaskReviewNode) -> bool {
        node.kind == TaskReviewNodeKind::Summary
            && node
                .fields
                .iter()
                .any(|f| f.role == TaskReviewFieldRole::Action && f.action == 3)
    }

    pub fn is_unavailable_node(node: &TaskReviewNode) -> bool {
        if node.kind == TaskReviewNodeKind::Section {
            return node.fields.iter().any(|f| {
                f.role == TaskReviewFieldRole::Section
                    && checked_text(&f.text)
                        .trim()
                        .starts_with("History unavailable")
            });
        }
        if node.kind == TaskReviewNodeKind::Outcome {
            return node.fields.iter().any(|f| {
                f.role == TaskReviewFieldRole::Blocked
                    && checked_text(&f.text).trim() == "Review incomplete"
            });
        }
        false
    }

    pub fn from_nodes(
        task_node: Option<&TaskReviewNode>,
        summary_node: Option<&TaskReviewNode>,
    ) -> Option<Self> {
        Self::from_review_nodes(task_node, summary_node, None, false)
    }

    pub fn from_review_nodes(
        task_node: Option<&TaskReviewNode>,
        summary_node: Option<&TaskReviewNode>,
        verification_node: Option<&TaskReviewNode>,
        has_unavailable: bool,
    ) -> Option<Self> {
        if task_node.is_none() && summary_node.is_none() && verification_node.is_none() {
            return None;
        }
        let verification = verification_node.and_then(|node| {
            let action_index = node
                .fields
                .iter()
                .position(|f| f.role == TaskReviewFieldRole::Action && f.action == 3)?;
            let state = node
                .fields
                .iter()
                .find(|f| f.role == TaskReviewFieldRole::State)
                .and_then(|f| SpineState::from_wire(f.state));
            let label = node
                .fields
                .iter()
                .find(|f| f.role == TaskReviewFieldRole::Current)
                .map(|f| checked_text(&f.text).trim().to_string())
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| "Verification".to_string());
            let summary = node
                .fields
                .iter()
                .find(|f| f.role == TaskReviewFieldRole::Meta)
                .map(|f| {
                    checked_text(&f.text)
                        .trim()
                        .trim_matches(|c: char| c == '·' || c.is_whitespace())
                        .to_string()
                })
                .unwrap_or_default();
            let key_text = node
                .fields
                .iter()
                .find(|f| f.role == TaskReviewFieldRole::Key && f.action == 3)
                .map(|f| checked_text(&f.text).trim().to_string())
                .filter(|s| !s.is_empty());
            let action_label = checked_text(&node.fields[action_index].text)
                .trim()
                .to_string();
            Some(VerificationSummary {
                line: node.line,
                state,
                label,
                summary,
                key_text,
                action_label: if action_label.is_empty() {
                    "View output".to_string()
                } else {
                    action_label
                },
                action_index,
            })
        });
        let state = task_node.and_then(|t| {
            t.fields
                .iter()
                .find(|f| f.role == TaskReviewFieldRole::State)
                .and_then(|f| SpineState::from_wire(f.state))
        });
        let title = task_node
            .and_then(|t| {
                t.fields
                    .iter()
                    .find(|f| f.role == TaskReviewFieldRole::Title)
            })
            .map(|f| checked_text(&f.text).trim().to_string())
            .unwrap_or_default();
        let celebration_word = task_node
            .and_then(|t| {
                t.fields
                    .iter()
                    .find(|f| f.role == TaskReviewFieldRole::Done)
            })
            .map(|f| checked_text(&f.text).trim().to_string());

        let fields = summary_node.map(|s| s.fields.as_slice()).unwrap_or(&[]);
        let stop_field = summary_node.and_then(|s| {
            s.fields.iter().enumerate().find_map(|(idx, f)| {
                if f.role == TaskReviewFieldRole::Current {
                    let text = checked_text(&f.text).trim().to_string();
                    if text.starts_with("Stop ") {
                        return Some((s.line, idx, text));
                    }
                }
                None
            })
        });
        let added_text = fields
            .iter()
            .find(|f| f.role == TaskReviewFieldRole::Addition)
            .map(|f| checked_text(&f.text).trim().to_string());
        let removed_text = fields
            .iter()
            .find(|f| f.role == TaskReviewFieldRole::Removal)
            .map(|f| checked_text(&f.text).trim().to_string());

        let mut meta_head = String::new();
        let mut kept = 0usize;
        let mut total = 0usize;
        let mut rejected = 0usize;

        for field in fields {
            if field.role != TaskReviewFieldRole::Meta {
                continue;
            }
            let text = checked_text(&field.text).trim().to_string();
            if text.is_empty() || text == "·" {
                continue;
            }
            if let Some((k, t)) = Self::parse_kept_progress(&text) {
                kept = k;
                total = t;
            } else if let Some(rej) = Self::parse_rejected_count(&text) {
                rejected = rej;
            } else if meta_head.is_empty() {
                meta_head = text
                    .trim_matches(|c: char| c == '·' || c.is_whitespace())
                    .to_string();
            }
        }

        for state_case in SpineState::ALL {
            let prefix = format!("{} ", state_case.token().word);
            if meta_head
                .get(..prefix.len())
                .is_some_and(|head| head.eq_ignore_ascii_case(&prefix))
            {
                meta_head = meta_head[prefix.len()..].to_string();
                break;
            }
        }

        Some(ReviewSummaryData {
            state,
            title,
            celebration_word,
            stop_field,
            verification,
            has_unavailable,
            meta_summary: meta_head,
            added_text,
            removed_text,
            kept,
            rejected,
            total,
        })
    }

    pub fn decided(&self) -> usize {
        self.kept.saturating_add(self.rejected)
    }

    pub fn pending_count(&self) -> usize {
        self.total.saturating_sub(self.decided())
    }

    pub fn verification_failed(&self) -> bool {
        self.verification
            .as_ref()
            .is_some_and(|v| v.state == Some(SpineState::Failed))
    }

    pub fn all_settled(&self) -> bool {
        self.total > 0
            && self.pending_count() == 0
            && !self.has_unavailable
            && !self.verification_failed()
    }

    pub fn should_show_card(data: Option<&Self>, is_empty_review: bool) -> bool {
        data.is_some_and(|d| !is_empty_review || d.verification.is_some())
    }

    fn parse_kept_progress(text: &str) -> Option<(usize, usize)> {
        let stripped = text.trim_matches(|c: char| c == '·' || c.is_whitespace());
        let parts: Vec<&str> = stripped.split_whitespace().collect();
        if parts.len() >= 5
            && parts[1] == "of"
            && parts[3].starts_with("change")
            && parts[4] == "kept"
        {
            let k = parts[0].parse().ok()?;
            let t = parts[2].parse().ok()?;
            return Some((k, t));
        }
        None
    }

    fn parse_rejected_count(text: &str) -> Option<usize> {
        let stripped = text.trim_matches(|c: char| c == '·' || c.is_whitespace());
        let parts: Vec<&str> = stripped.split_whitespace().collect();
        if parts.len() == 2 && parts[1] == "rejected" {
            return parts[0].parse().ok();
        }
        None
    }
}

struct TourHunkSection<'a> {
    header: &'a BodyRow<'a>,
    diff_rows: Vec<&'a BodyRow<'a>>,
}

enum BodySegment<'a> {
    Row(&'a BodyRow<'a>),
    DiffBlock(&'a [BodyRow<'a>]),
    TourDiffBlock(Vec<TourHunkSection<'a>>),
}

fn is_tour_hunk_change(node: &TaskReviewNode) -> bool {
    node.kind == TaskReviewNodeKind::Change
        && node
            .fields
            .iter()
            .any(|f| f.role == TaskReviewFieldRole::Hunk)
}

fn group_body_rows<'a>(rows: &'a [BodyRow<'a>]) -> Vec<BodySegment<'a>> {
    let mut out = Vec::new();
    let mut idx = 0usize;
    while idx < rows.len() {
        if is_tour_hunk_change(rows[idx].node) {
            let mut sections: Vec<TourHunkSection<'a>> = Vec::new();
            while idx < rows.len() && is_tour_hunk_change(rows[idx].node) {
                let header = &rows[idx];
                idx += 1;
                let mut diff_rows = Vec::new();
                while idx < rows.len() && rows[idx].node.kind == TaskReviewNodeKind::Diff {
                    diff_rows.push(&rows[idx]);
                    idx += 1;
                }
                sections.push(TourHunkSection { header, diff_rows });
            }
            out.push(BodySegment::TourDiffBlock(sections));
        } else if rows[idx].node.kind == TaskReviewNodeKind::Diff {
            let start = idx;
            while idx < rows.len() && rows[idx].node.kind == TaskReviewNodeKind::Diff {
                idx += 1;
            }
            out.push(BodySegment::DiffBlock(&rows[start..idx]));
        } else {
            out.push(BodySegment::Row(&rows[idx]));
            idx += 1;
        }
    }
    out
}

fn is_settled_status_text(text: &str) -> bool {
    let trimmed = text.trim();
    trimmed == "kept"
        || trimmed == "rejected"
        || trimmed.ends_with(" kept")
        || trimmed.ends_with(" rejected")
}

#[derive(Clone, Debug)]
struct ActionMatch {
    line: u32,
    key_index: usize,
    key_action: u8,
    key_role: TaskReviewFieldRole,
    key_text: String,
    label_text: String,
}

struct DecisionPillItem {
    key: &'static str,
    fallback_label: &'static str,
    matched: Option<ActionMatch>,
}

fn action_match_for(node: &TaskReviewNode, key_index: usize) -> ActionMatch {
    let key_field = &node.fields[key_index];
    let key_text = checked_text(&key_field.text).into_owned();
    let label_text = action_label_index(node, key_index)
        .map(|i| checked_text(&node.fields[i].text).into_owned())
        .unwrap_or_default();
    ActionMatch {
        line: node.line,
        key_index,
        key_action: key_field.action,
        key_role: key_field.role,
        key_text,
        label_text,
    }
}

fn find_action(key: &str, action_rows: &[&TaskReviewNode]) -> Option<ActionMatch> {
    for &node in action_rows {
        for idx in action_keys(node) {
            if checked_text(&node.fields[idx].text) == key {
                return Some(action_match_for(node, idx));
            }
        }
    }
    None
}

fn resolve_decision_actions(action_rows: &[&TaskReviewNode]) -> Vec<DecisionPillItem> {
    let is_tour = find_action("] F", action_rows).is_some();
    let specs: Vec<(&'static str, &'static str)> = if is_tour {
        let mut list = vec![("y", "Keep"), ("n", "Reject")];
        if find_action("s", action_rows).is_some() {
            list.push(("s", "Skip"));
        }
        list.push(("Y", "Keep all"));
        list.push(("] F", "Files"));
        list
    } else {
        vec![
            ("y", "Keep"),
            ("n", "Reject"),
            ("=", "Diff"),
            ("Y", "Keep all"),
        ]
    };
    let items: Vec<DecisionPillItem> = specs
        .into_iter()
        .map(|(key, fallback_label)| DecisionPillItem {
            key,
            fallback_label,
            matched: find_action(key, action_rows),
        })
        .collect();
    if items.iter().any(|item| item.matched.is_some()) {
        items
    } else {
        Vec::new()
    }
}

fn action_match_available(matched: &ActionMatch, offer: u64, selection_visible: bool) -> bool {
    if matched.key_action == ACTION_REQUIRES_SELECTION {
        offer != 0 && selection_visible
    } else if matched.key_action == ACTION_COMMAND
        && matched.key_role == TaskReviewFieldRole::Key
        && matched.key_text == "Y"
    {
        offer != 0
    } else {
        true
    }
}

fn header_goal_suffix(header_node: Option<&TaskReviewNode>) -> Option<String> {
    let node = header_node?;
    for field in &node.fields {
        if field.role == TaskReviewFieldRole::Title {
            let text = checked_text(&field.text);
            if text != "*minga-review*" && !text.trim().is_empty() {
                return Some(text.trim_start().to_string());
            }
        }
    }
    None
}

fn role_class_for(field: &TaskReviewField, node: &TaskReviewNode) -> &'static str {
    if node.kind == TaskReviewNodeKind::File
        && !is_expandable(node)
        && field.role == TaskReviewFieldRole::File
    {
        return "minga-muted";
    }
    match field.role {
        TaskReviewFieldRole::Done | TaskReviewFieldRole::Added | TaskReviewFieldRole::Addition => {
            "minga-role-done"
        }
        TaskReviewFieldRole::KeepKey => "minga-review-keep-key",
        TaskReviewFieldRole::Removed | TaskReviewFieldRole::Removal => "minga-role-failure",
        TaskReviewFieldRole::RejectKey => "minga-review-reject-key",
        TaskReviewFieldRole::Blocked => "minga-review-blocked",
        TaskReviewFieldRole::Key
        | TaskReviewFieldRole::PrimaryKey
        | TaskReviewFieldRole::PrimaryAction => "minga-review-key",
        TaskReviewFieldRole::Action => {
            if node.kind == TaskReviewNodeKind::EmptyAction {
                "minga-review-fg"
            } else {
                "minga-muted"
            }
        }
        TaskReviewFieldRole::Meta
        | TaskReviewFieldRole::Connector
        | TaskReviewFieldRole::Position => "minga-muted",
        TaskReviewFieldRole::Section => "minga-review-section",
        TaskReviewFieldRole::Title => "minga-review-title",
        TaskReviewFieldRole::State => match SpineState::from_wire(field.state) {
            Some(SpineState::Working) => "minga-role-minga",
            Some(SpineState::NeedsYou) => "minga-role-needs_you",
            Some(SpineState::Waiting | SpineState::Stopped) => "minga-role-waiting",
            Some(SpineState::Failed) => "minga-role-failure",
            Some(SpineState::Done) => "minga-role-done",
            None => "minga-muted",
        },
        _ => "minga-review-fg",
    }
}

/// One resolved body row paired with its logical line text and viewport row index.
#[derive(Clone, Debug)]
struct BodyRow<'a> {
    node: &'a TaskReviewNode,
    logical_text: String,
    viewport_row: usize,
}

type AllocCallback = Box<dyn Fn(i32, i32)>;

mod frame_imp {
    use super::*;

    #[derive(Default)]
    pub struct TaskReviewFrame {
        pub(super) pane_box: RefCell<Option<gtk::Widget>>,
        pub(super) placement: RefCell<Option<Rect>>,
        pub(super) pane_metrics: RefCell<Option<(CellMetrics, Option<GridSize>)>>,
        pub(super) last_alloc: Cell<(i32, i32)>,
        pub(super) on_alloc: RefCell<Option<AllocCallback>>,
    }

    #[glib::object_subclass]
    impl ObjectSubclass for TaskReviewFrame {
        const NAME: &'static str = "MingaTaskReviewFrame";
        type Type = super::TaskReviewFrame;
        type ParentType = gtk::Widget;

        fn class_init(klass: &mut Self::Class) {
            klass.set_css_name("minga-task-review-frame");
        }
    }

    impl ObjectImpl for TaskReviewFrame {
        fn dispose(&self) {
            while let Some(child) = self.obj().first_child() {
                child.unparent();
            }
        }
    }

    impl WidgetImpl for TaskReviewFrame {
        fn request_mode(&self) -> gtk::SizeRequestMode {
            gtk::SizeRequestMode::ConstantSize
        }

        fn measure(&self, _orientation: gtk::Orientation, _for_size: i32) -> (i32, i32, i32, i32) {
            (0, 0, -1, -1)
        }

        fn contains(&self, x: f64, y: f64) -> bool {
            let Some(pane) = self.pane_box.borrow().clone() else {
                return false;
            };
            if !pane.is_visible() {
                return false;
            }
            pane.compute_bounds(&*self.obj()).is_some_and(|bounds| {
                bounds.contains_point(&graphene::Point::new(x as f32, y as f32))
            })
        }

        fn size_allocate(&self, width: i32, height: i32, _baseline: i32) {
            let obj = self.obj();
            let (metrics, grid_opt) = match *self.pane_metrics.borrow() {
                Some((m, g)) => (m, g),
                None => (
                    CellMetrics::measure(&obj.pango_context(), &FontSpec::default()),
                    None,
                ),
            };
            let grid = grid_opt
                .unwrap_or_else(|| fit_editor_grid(f64::from(width), f64::from(height), &metrics));

            let placement = self.placement.borrow().clone();
            let (bx, by, bw, bh, edge) =
                compute_pane_rect(placement.as_ref(), metrics, grid, width, height);

            if let Some(pane) = self.pane_box.borrow().as_ref() {
                match edge {
                    SplitEdge::Left => {
                        pane.add_css_class("minga-review-split-right");
                        pane.remove_css_class("minga-review-split-left");
                    }
                    SplitEdge::Right => {
                        pane.add_css_class("minga-review-split-left");
                        pane.remove_css_class("minga-review-split-right");
                    }
                    SplitEdge::Both => {
                        pane.add_css_class("minga-review-split-left");
                        pane.add_css_class("minga-review-split-right");
                    }
                    SplitEdge::None => {
                        pane.remove_css_class("minga-review-split-left");
                        pane.remove_css_class("minga-review-split-right");
                    }
                }
                let _ = pane.measure(gtk::Orientation::Horizontal, -1);
                let _ = pane.measure(gtk::Orientation::Vertical, bw);
                pane.size_allocate(&gtk::Allocation::new(bx, by, bw, bh), -1);
            }

            if self.last_alloc.get() != (bw, bh) {
                self.last_alloc.set((bw, bh));
                if let Some(cb) = self.on_alloc.borrow().as_ref() {
                    cb(bw, bh);
                }
            }
        }
    }
}

glib::wrapper! {
    pub struct TaskReviewFrame(ObjectSubclass<frame_imp::TaskReviewFrame>)
        @extends gtk::Widget,
        @implements gtk::Accessible, gtk::Buildable, gtk::ConstraintTarget;
}

impl TaskReviewFrame {
    pub fn new(pane_box: &gtk::Widget) -> TaskReviewFrame {
        let obj: TaskReviewFrame = glib::Object::new();
        pane_box.set_parent(&obj);
        *obj.imp().pane_box.borrow_mut() = Some(pane_box.clone());
        obj
    }

    pub fn set_placement(&self, placement: Option<Rect>) {
        let imp = self.imp();
        if *imp.placement.borrow() != placement {
            *imp.placement.borrow_mut() = placement;
            self.queue_allocate();
        }
    }

    pub fn set_pane_metrics(&self, metrics: CellMetrics, grid: Option<GridSize>) {
        let imp = self.imp();
        if *imp.pane_metrics.borrow() != Some((metrics, grid)) {
            *imp.pane_metrics.borrow_mut() = Some((metrics, grid));
            self.queue_allocate();
        }
    }

    pub fn allocated_size(&self) -> (i32, i32) {
        self.imp().last_alloc.get()
    }

    pub fn connect_alloc(&self, cb: impl Fn(i32, i32) + 'static) {
        *self.imp().on_alloc.borrow_mut() = Some(Box::new(cb));
    }
}

struct LastPresented {
    review: Arc<GuiTaskReview>,
    window: Option<Window>,
    focused: bool,
    roles: RoleColors,
    pane_w: i32,
    alloc: (i32, i32),
    column_width_bits: u64,
}

impl LastPresented {
    #[allow(clippy::too_many_arguments)]
    fn matches(
        &self,
        review: &Arc<GuiTaskReview>,
        window: Option<&Window>,
        focused: bool,
        roles: &RoleColors,
        pane_w: i32,
        alloc: (i32, i32),
        column_width_bits: u64,
    ) -> bool {
        Arc::ptr_eq(&self.review, review)
            && self.focused == focused
            && self.pane_w == pane_w
            && self.alloc == alloc
            && self.column_width_bits == column_width_bits
            && &self.roles == roles
            && same_window_snapshot(self.window.as_ref(), window)
    }
}

fn slice_ptr_eq<T>(a: &[T], b: &[T]) -> bool {
    (a.is_empty() && b.is_empty()) || (a.len() == b.len() && std::ptr::eq(a.as_ptr(), b.as_ptr()))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct GeometryKey {
    viewport_top: u32,
    viewport_rows: u16,
    viewport_total_lines: u32,
}

fn geometry_key(window: &Window) -> Option<GeometryKey> {
    window.geometry().map(|g| GeometryKey {
        viewport_top: g.viewport_top,
        viewport_rows: g.viewport_rows,
        viewport_total_lines: g.viewport_total_lines,
    })
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct ScrollKey {
    flags: u8,
    anchor_top: u32,
    anchor_left: u16,
    anchor_visual_row_offset: u16,
    content_epoch: u32,
    layout_generation: u32,
    fold_generation: u32,
    buffer_sequence: u64,
    authoritative_scroll_seq: u64,
}

fn scroll_key(window: &Window) -> Option<ScrollKey> {
    window.scroll_presentation().map(|s| ScrollKey {
        flags: s.flags,
        anchor_top: s.anchor_top,
        anchor_left: s.anchor_left,
        anchor_visual_row_offset: s.anchor_visual_row_offset,
        content_epoch: s.content_epoch,
        layout_generation: s.layout_generation,
        fold_generation: s.fold_generation,
        buffer_sequence: s.buffer_sequence,
        authoritative_scroll_seq: s.authoritative_scroll_seq,
    })
}

fn same_semantics_key(
    prev: Option<&minga_model::semantics::ResidentSemantics>,
    next: Option<&minga_model::semantics::ResidentSemantics>,
) -> bool {
    match (prev, next) {
        (None, None) => true,
        (Some(a), Some(b)) => {
            a.content_epoch() == b.content_epoch()
                && a.revision() == b.revision()
                && a.row_revision() == b.row_revision()
                && a.row_count() == b.row_count()
                && a.first_row_id() == b.first_row_id()
                && a.last_row_id() == b.last_row_id()
                && a.cursor_eligible() == b.cursor_eligible()
                && a.cursor_row() == b.cursor_row()
                && a.cursor_col() == b.cursor_col()
                && a.selection() == b.selection()
        }
        _ => false,
    }
}

fn same_window_snapshot(prev: Option<&Window>, next: Option<&Window>) -> bool {
    match (prev, next) {
        (None, None) => true,
        (Some(a), Some(b)) => {
            a.window_id() == b.window_id()
                && a.content_epoch() == b.content_epoch()
                && a.mode() == b.mode()
                && a.cursor() == b.cursor()
                && a.scroll_left() == b.scroll_left()
                && a.anchor() == b.anchor()
                && a.selection() == b.selection()
                && geometry_key(a) == geometry_key(b)
                && scroll_key(a) == scroll_key(b)
                && ((a.store().is_empty() && b.store().is_empty())
                    || (a.store().len() == b.store().len()
                        && a.store().rows().ptr_eq(b.store().rows())))
                && slice_ptr_eq(a.hidden_rows(), b.hidden_rows())
                && slice_ptr_eq(a.search_matches(), b.search_matches())
                && same_semantics_key(a.semantics(), b.semantics())
        }
        _ => false,
    }
}

#[derive(Default)]
struct ViewState {
    review: Option<Arc<GuiTaskReview>>,
    last_presented: Option<LastPresented>,
    focused: bool,
    selection_visible: bool,
    has_bulk_decision: bool,
    has_empty_action: bool,
    last_fit_sent: Option<(u64, u16, u16)>,
    pinned_height: i32,
    column_width: f64,
    roles: RoleColors,
    scroll_remainder: f64,
    /// The Review pane's committed scroll fences, which its wheel echoes.
    scroll_fences: CommittedScrollFences,
}

/// What one wheel step over the Review pane sends: `None` when no review is open (the event passes on), otherwise the whole rows to scroll, if any, with the pane's committed fences.
fn review_wheel(st: &mut ViewState, dy: f64) -> Option<Option<(u16, i16, CommittedScrollFences)>> {
    let window_id = st.review.as_ref().filter(|r| r.generation != 0)?.window_id;
    st.scroll_remainder += dy * 3.0;
    let whole = st.scroll_remainder.trunc() as i16;
    if whole == 0 {
        return Some(None);
    }
    st.scroll_remainder -= f64::from(whole);
    Some(Some((window_id, whole, st.scroll_fences)))
}

/// Native GTK4 Task Review surface (`SurfaceKind::TaskReview`).
pub struct TaskReviewSurface {
    frame: TaskReviewFrame,
    pane_box: gtk::Box,
    header_box: gtk::Box,
    body_box: gtk::Box,
    sink: IntentSink,
    state: Rc<RefCell<ViewState>>,
    motion_watch: Cell<Option<glib::SignalHandlerId>>,
}

impl Drop for TaskReviewSurface {
    fn drop(&mut self) {
        if let Some(id) = self.motion_watch.take()
            && let Some(settings) = gtk::Settings::default()
        {
            settings.disconnect(id);
        }
    }
}

impl TaskReviewSurface {
    pub fn new(sink: IntentSink) -> TaskReviewSurface {
        let pane_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .hexpand(true)
            .vexpand(true)
            .focusable(true)
            .accessible_role(gtk::AccessibleRole::Group)
            .css_classes(["minga-task-review"])
            .build();
        pane_box.update_property(&[gtk::accessible::Property::Label("Review")]);

        if style::motion::reduce_motion() {
            pane_box.add_css_class("minga-review-instant");
        }
        let pane_weak = pane_box.downgrade();
        let motion_watch = style::motion::watch_reduce_motion(move |reduced| {
            if let Some(pane) = pane_weak.upgrade() {
                if reduced {
                    pane.add_css_class("minga-review-instant");
                } else {
                    pane.remove_css_class("minga-review-instant");
                }
            }
        });

        let header_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .hexpand(true)
            .css_classes(["minga-review-header"])
            .build();

        let body_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .hexpand(true)
            .vexpand(true)
            .css_classes(["minga-review-body"])
            .build();
        body_box.set_overflow(gtk::Overflow::Hidden);

        pane_box.append(&header_box);
        pane_box.append(&body_box);

        let frame = TaskReviewFrame::new(&pane_box.clone().upcast());
        frame.set_visible(false);
        frame.set_can_target(false);

        let state = Rc::new(RefCell::new(ViewState {
            column_width: CellMetrics::measure(&pane_box.pango_context(), &FontSpec::default())
                .cell_w,
            roles: RoleColors::default(),
            ..ViewState::default()
        }));

        // Wheel scroll forwarding (`ReviewWheelCapture` in `TaskReviewPaneView.swift:449-475`).
        let scroll = gtk::EventControllerScroll::new(gtk::EventControllerScrollFlags::VERTICAL);
        let state_scroll = Rc::clone(&state);
        let sink_scroll = sink.clone();
        scroll.connect_scroll(move |_, _dx, dy| {
            let Some(sent) = review_wheel(&mut state_scroll.borrow_mut(), dy) else {
                return glib::Propagation::Proceed;
            };
            if let Some((window_id, rows, fences)) = sent {
                sink_scroll.scroll(window_id, rows, fences);
            }
            glib::Propagation::Stop
        });
        body_box.add_controller(scroll);

        // Standalone keyboard handler for tests or direct widget focus; in the full Shell, `app.rs` routes keys in Capture phase first.
        let key_ctrl = gtk::EventControllerKey::new();
        let state_key = Rc::clone(&state);
        let sink_key = sink.clone();
        key_ctrl.connect_key_pressed(move |_, keyval, _, modifiers| {
            let Some(ch) = keyval.to_unicode() else {
                return glib::Propagation::Proceed;
            };
            let mods = if modifiers.contains(gdk::ModifierType::SHIFT_MASK) {
                0x01
            } else {
                0
            } | if modifiers.contains(gdk::ModifierType::CONTROL_MASK) {
                0x02
            } else {
                0
            } | if modifiers.contains(gdk::ModifierType::ALT_MASK) {
                0x04
            } else {
                0
            };
            if handle_decision_key(&state_key.borrow(), &sink_key, ch, mods) {
                glib::Propagation::Stop
            } else {
                glib::Propagation::Proceed
            }
        });
        pane_box.add_controller(key_ctrl);

        // Fit emission when allocated dimensions change (`TaskReviewPaneView.swift:89-94`).
        let state_alloc = Rc::clone(&state);
        let sink_alloc = sink.clone();
        let header_alloc = header_box.clone();
        frame.connect_alloc(move |w, h| {
            let (_, nat_h, _, _) = header_alloc.measure(gtk::Orientation::Vertical, w);
            if nat_h > 0 {
                state_alloc.borrow_mut().pinned_height = nat_h;
            }
            emit_fit_if_needed(&state_alloc, &sink_alloc, w, h);
        });

        TaskReviewSurface {
            frame,
            pane_box,
            header_box,
            body_box,
            sink,
            state,
            motion_watch: Cell::new(motion_watch),
        }
    }

    pub fn set_pane_metrics(&self, metrics: CellMetrics, grid: Option<GridSize>) {
        self.state.borrow_mut().column_width = metrics.cell_w;
        self.frame.set_pane_metrics(metrics, grid);
    }

    pub fn set_font(&self, font: FontSpec) {
        let metrics = CellMetrics::measure(&self.pane_box.pango_context(), &font);
        self.state.borrow_mut().column_width = metrics.cell_w;
    }

    pub fn set_theme(&self, roles: RoleColors) {
        self.state.borrow_mut().roles = roles;
    }

    pub fn is_open(&self) -> bool {
        self.frame.is_visible()
    }

    pub fn pane_widget(&self) -> &gtk::Box {
        &self.pane_box
    }

    pub fn header_widget(&self) -> &gtk::Box {
        &self.header_box
    }

    pub fn body_widget(&self) -> &gtk::Box {
        &self.body_box
    }

    pub fn last_fit(&self) -> Option<(u16, u16)> {
        self.state
            .borrow()
            .last_fit_sent
            .map(|(_, cols, rows)| (cols, rows))
    }

    /// Handles a Review keyboard decision (`y`, `n`, `Y`) when the Review pane owns focus.
    /// Returns `true` if the key was consumed as a Review decision (with or without authority; never falls back to raw editor key).
    pub fn decide_key(&self, codepoint: char, modifiers: u8) -> bool {
        handle_decision_key(&self.state.borrow(), &self.sink, codepoint, modifiers)
    }

    /// Reports whether the Review pane currently holds an active non-empty Review document for `window_id`.
    pub fn accepts_keyboard_decision(&self, window_id: u32) -> bool {
        let st = self.state.borrow();
        st.review
            .as_ref()
            .is_some_and(|r| r.generation != 0 && u32::from(r.window_id) == window_id)
            && !st.has_empty_action
    }

    fn grab_focus_if_needed(&self, focused: bool) {
        // Grab GTK focus onto the Review pane when BEAM focus is on its window so Orca reads it (`editor.rs:436-443`).
        if focused
            && let Some(root) = self.pane_box.root()
            && root
                .focus()
                .is_none_or(|f| f.is::<crate::editor::EditorView>())
            && !self.pane_box.has_focus()
        {
            self.pane_box.grab_focus();
        }
    }
}

fn handle_decision_key(st: &ViewState, sink: &IntentSink, codepoint: char, modifiers: u8) -> bool {
    let Some(decision) = review_decision_for_key(codepoint, modifiers) else {
        return false;
    };
    let Some(review) = st.review.as_ref().filter(|r| r.generation != 0) else {
        return false;
    };
    if st.has_empty_action {
        return false;
    }
    let admitted = if review.offer == 0 {
        false
    } else {
        match decision {
            TaskReviewDecision::Keep | TaskReviewDecision::Reject => {
                review.selected_line != NO_SELECTION && st.selection_visible
            }
            TaskReviewDecision::KeepAll => st.has_bulk_decision,
            TaskReviewDecision::Diff => {
                review.selected_line != NO_SELECTION && st.selection_visible
            }
        }
    };
    if admitted {
        sink.action(GuiAction::TaskReviewAction {
            window_id: review.window_id,
            generation: review.generation,
            command: TaskReviewCommand::Decision {
                offer: review.offer,
                decision,
            },
        });
    }
    // Never fall back to a raw key for `y`/`n`/`Y` in an active Review pane (`EditorNSView+Keyboard.swift:162-171`).
    true
}

fn emit_fit_if_needed(state: &Rc<RefCell<ViewState>>, sink: &IntentSink, width: i32, height: i32) {
    let to_send = {
        let mut st = state.borrow_mut();
        let Some((window_id, generation)) = st
            .review
            .as_ref()
            .filter(|r| r.generation != 0)
            .map(|r| (r.window_id, r.generation))
        else {
            return;
        };
        if width <= 0 || height <= 0 {
            return;
        }
        let (cols, rows) = compute_fit_pinned(width, height, st.pinned_height, st.column_width);
        if cols == 0 || rows == 0 {
            return;
        }
        let key = (generation, cols, rows);
        if st.last_fit_sent == Some(key) {
            return;
        }
        st.last_fit_sent = Some(key);
        (window_id, generation, cols, rows)
    };
    sink.action(GuiAction::TaskReviewAction {
        window_id: to_send.0,
        generation: to_send.1,
        command: TaskReviewCommand::Fit {
            columns: to_send.2,
            rows: to_send.3,
        },
    });
}

impl Surface for TaskReviewSurface {
    fn kind(&self) -> SurfaceKind {
        SurfaceKind::TaskReview
    }

    fn widget(&self) -> gtk::Widget {
        self.frame.clone().upcast()
    }

    fn present(&self, model: Presented<'_>) {
        let Some(review) = model.chrome.task_review_arc().filter(|r| r.generation != 0) else {
            if self.frame.is_visible() {
                self.frame.set_visible(false);
                self.frame.set_can_target(false);
                clear_box(&self.header_box);
                clear_box(&self.body_box);
                let mut st = self.state.borrow_mut();
                st.review = None;
                st.last_presented = None;
                st.scroll_fences = CommittedScrollFences::default();
                st.scroll_remainder = 0.0;
                st.selection_visible = false;
                st.has_bulk_decision = false;
                st.has_empty_action = false;
                st.last_fit_sent = None;
            }
            return;
        };

        // Update theme roles if committed theme has colors.
        let theme = model.committed.theme();
        let roles = if !theme.colors().is_empty() {
            let fallback = RoleColors::default();
            let roles = RoleColors::from_fn(|role| {
                theme
                    .color(role.slot())
                    .map(crate::editor::theme::rgb24)
                    .unwrap_or_else(|| fallback.get(role))
            });
            self.state.borrow_mut().roles = roles.clone();
            roles
        } else {
            self.state.borrow().roles.clone()
        };

        let window = model.committed.window(review.window_id);
        let next_fences = window.map(CommittedScrollFences::of).unwrap_or_default();
        if let Some(scroll) = window.and_then(|w| w.scroll_presentation()) {
            self.sink.acknowledge_scroll(scroll.scroll_ack);
        }
        let placement = window
            .and_then(|w| w.geometry())
            .map(|g| g.total_rect.clone());
        self.frame.set_placement(placement);

        let focused = model
            .chrome
            .focus()
            .is_some_and(|f| f.surface == 0 && f.window_id == u32::from(review.window_id));
        if focused {
            self.pane_box.add_css_class("minga-review-focused");
            self.pane_box.remove_css_class("minga-review-unfocused");
        } else {
            self.pane_box.remove_css_class("minga-review-focused");
            self.pane_box.add_css_class("minga-review-unfocused");
        }

        let (alloc_w, alloc_h) = self.frame.allocated_size();
        let pane_w = if alloc_w > 0 {
            alloc_w
        } else {
            self.frame.width().max(480)
        };
        let (col_w, prior_pinned, unchanged) = {
            let mut st = self.state.borrow_mut();
            let window_changed = st.review.as_ref().map(|r| r.window_id) != Some(review.window_id);
            let auth_jumped =
                next_fences.authoritative_scroll_seq > st.scroll_fences.authoritative_scroll_seq;
            if window_changed || auth_jumped {
                st.scroll_remainder = 0.0;
            }
            st.scroll_fences = next_fences;
            let col_w = st.column_width;
            let prior_pinned = st.pinned_height;
            let unchanged = self.frame.is_visible()
                && st.last_presented.as_ref().is_some_and(|last| {
                    last.matches(
                        review,
                        window,
                        focused,
                        &roles,
                        pane_w,
                        (alloc_w, alloc_h),
                        col_w.to_bits(),
                    )
                });
            (col_w, prior_pinned, unchanged)
        };
        if unchanged {
            if alloc_w > 0 && alloc_h > 0 {
                emit_fit_if_needed(&self.state, &self.sink, alloc_w, alloc_h);
            }
            self.grab_focus_if_needed(focused);
            return;
        }

        let mut titles: Vec<&TaskReviewNode> = review
            .nodes
            .iter()
            .filter(|n| n.kind == TaskReviewNodeKind::Header)
            .collect();
        titles.sort_by_key(|n| n.line);

        let mut action_rows: Vec<&TaskReviewNode> = review
            .nodes
            .iter()
            .filter(|n| n.kind == TaskReviewNodeKind::Actions)
            .collect();
        action_rows.sort_by_key(|n| n.line);

        let header_node = titles.first().copied();
        let task_node = review
            .nodes
            .iter()
            .find(|n| n.kind == TaskReviewNodeKind::Task && is_pinned(n))
            .or_else(|| {
                review
                    .nodes
                    .iter()
                    .find(|n| n.kind == TaskReviewNodeKind::Task)
            });
        let summary_node = review
            .nodes
            .iter()
            .find(|n| {
                n.kind == TaskReviewNodeKind::Summary
                    && !ReviewSummaryData::is_verification_node(n)
                    && is_pinned(n)
            })
            .or_else(|| {
                review.nodes.iter().find(|n| {
                    n.kind == TaskReviewNodeKind::Summary
                        && !ReviewSummaryData::is_verification_node(n)
                })
            });
        let verification_node = review
            .nodes
            .iter()
            .find(|n| ReviewSummaryData::is_verification_node(n) && is_pinned(n))
            .or_else(|| {
                review
                    .nodes
                    .iter()
                    .find(|n| ReviewSummaryData::is_verification_node(n))
            });
        let has_unavailable = review
            .nodes
            .iter()
            .any(ReviewSummaryData::is_unavailable_node);
        let summary_data = ReviewSummaryData::from_review_nodes(
            task_node,
            summary_node,
            verification_node,
            has_unavailable,
        );
        let is_empty_review = review
            .nodes
            .iter()
            .any(|n| n.kind == TaskReviewNodeKind::EmptyAction);
        let decision_actions = resolve_decision_actions(&action_rows);
        let show_summary_card =
            ReviewSummaryData::should_show_card(summary_data.as_ref(), is_empty_review);
        let show_pill_bar = show_summary_card || !decision_actions.is_empty();

        let fallback_pinned = (metrics::pane_header::HEIGHT_PX
            + if show_pill_bar {
                metrics::task_review::ESTIMATED_PINNED_HEIGHT_PX
            } else {
                0
            }) as i32;
        let est_pinned = if prior_pinned > 0 {
            prior_pinned
        } else {
            fallback_pinned
        };

        let capacity_for = |pinned_h: i32| -> usize {
            if alloc_h > 0 {
                let (_, rows) = compute_fit_pinned(alloc_w, alloc_h, pinned_h, col_w);
                usize::from(rows).max(1)
            } else {
                review.nodes.len().max(1)
            }
        };

        let closed_groups: HashSet<u32> = review.closed_groups.iter().map(|g| g.line).collect();
        let section_ids: HashSet<&[u8]> = review
            .nodes
            .iter()
            .filter(|n| n.kind == TaskReviewNodeKind::Section)
            .map(|n| n.id.as_slice())
            .collect();

        let source = window.map(|w| ModelSource::new(w, model.chrome.window(review.window_id)));
        let est_capacity = capacity_for(est_pinned);
        let (mut body_rows, mut cursor_viewport_row) =
            resolve_body_rows(review, source.as_ref(), &closed_groups, est_capacity);

        let selected_line = (review.selected_line != NO_SELECTION).then_some(review.selected_line);
        let mut selection_visible =
            selected_line.is_some_and(|line| body_rows.iter().any(|row| row.node.line == line));

        self.rebuild_header(
            review,
            header_node,
            &action_rows,
            summary_data.as_ref(),
            is_empty_review,
            &decision_actions,
            show_summary_card,
            show_pill_bar,
            selection_visible,
            focused,
            &roles,
        );

        let (_, nat_h, _, _) = self.header_box.measure(gtk::Orientation::Vertical, pane_w);
        let measured_pinned = nat_h.max(metrics::pane_header::HEIGHT_PX as i32);
        let actual_capacity = capacity_for(measured_pinned);
        if actual_capacity != est_capacity {
            (body_rows, cursor_viewport_row) =
                resolve_body_rows(review, source.as_ref(), &closed_groups, actual_capacity);
            let new_selection_visible =
                selected_line.is_some_and(|line| body_rows.iter().any(|row| row.node.line == line));
            if new_selection_visible != selection_visible {
                selection_visible = new_selection_visible;
                self.rebuild_header(
                    review,
                    header_node,
                    &action_rows,
                    summary_data.as_ref(),
                    is_empty_review,
                    &decision_actions,
                    show_summary_card,
                    show_pill_bar,
                    selection_visible,
                    focused,
                    &roles,
                );
            }
        }

        let selected_file_id: Option<&[u8]> = if let Some(line) = selected_line {
            review.nodes.iter().find(|n| n.line == line).and_then(|n| {
                if n.kind == TaskReviewNodeKind::File {
                    Some(n.id.as_slice())
                } else if !n.parent_id.is_empty() {
                    Some(n.parent_id.as_slice())
                } else {
                    None
                }
            })
        } else if let Some(crow) = cursor_viewport_row {
            body_rows
                .iter()
                .find(|r| r.viewport_row == crow && r.node.kind == TaskReviewNodeKind::File)
                .map(|r| r.node.id.as_slice())
        } else {
            None
        };

        let has_bulk_decision = action_rows
            .iter()
            .any(|row| row.fields.iter().any(is_bulk_decision));

        {
            let mut st = self.state.borrow_mut();
            st.review = Some(Arc::clone(review));
            st.last_presented = Some(LastPresented {
                review: Arc::clone(review),
                window: window.cloned(),
                focused,
                roles: roles.clone(),
                pane_w,
                alloc: (alloc_w, alloc_h),
                column_width_bits: col_w.to_bits(),
            });
            st.focused = focused;
            st.selection_visible = selection_visible;
            st.has_bulk_decision = has_bulk_decision;
            st.has_empty_action = is_empty_review;
            st.pinned_height = measured_pinned;
        }

        self.rebuild_body(
            review,
            &body_rows,
            &closed_groups,
            &section_ids,
            selected_line,
            selected_file_id,
            cursor_viewport_row,
            selection_visible,
            focused,
            source.as_ref(),
            window,
            &roles,
        );

        self.frame.set_can_target(true);
        self.frame.set_visible(true);

        if alloc_w > 0 && alloc_h > 0 {
            emit_fit_if_needed(&self.state, &self.sink, alloc_w, alloc_h);
        }

        self.grab_focus_if_needed(focused);
    }
}

impl Surface for Rc<TaskReviewSurface> {
    fn kind(&self) -> SurfaceKind {
        (**self).kind()
    }

    fn widget(&self) -> gtk::Widget {
        (**self).widget()
    }

    fn present(&self, model: Presented<'_>) {
        (**self).present(model);
    }
}

fn resolve_body_rows<'a>(
    review: &'a GuiTaskReview,
    source: Option<&ModelSource>,
    closed_groups: &HashSet<u32>,
    capacity: usize,
) -> (Vec<BodyRow<'a>>, Option<usize>) {
    let nodes_by_line: HashMap<u32, &'a TaskReviewNode> = review
        .nodes
        .iter()
        .filter(|n| !is_pinned(n))
        .map(|n| (n.line, n))
        .collect();

    if let Some(src) = source
        && src.row_count() > 0
    {
        let start = src.top_row();
        let end = (start + capacity).min(src.row_count());
        let mut out = Vec::new();
        for (offset, presented) in (start..end).enumerate() {
            if let Some((buf_line, text)) = src.review_row(presented)
                && let Some(&node) = nodes_by_line.get(&buf_line)
            {
                out.push(BodyRow {
                    node,
                    logical_text: text.to_string(),
                    viewport_row: offset,
                });
            }
        }
        let cursor_viewport_row = src
            .caret()
            .and_then(|c| c.row.checked_sub(start))
            .filter(|&row| row < capacity);
        return (out, cursor_viewport_row);
    }

    // Fallback when no Window row store is attached (e.g. standalone GuiTaskReview test).
    let mut body: Vec<&'a TaskReviewNode> = review.nodes.iter().filter(|n| !is_pinned(n)).collect();
    body.sort_by_key(|n| n.line);

    let closed_section_ids: HashSet<&[u8]> = body
        .iter()
        .filter(|n| n.kind == TaskReviewNodeKind::Section && closed_groups.contains(&n.line))
        .map(|n| n.id.as_slice())
        .collect();

    let mut hidden_file_ids: HashSet<&[u8]> = body
        .iter()
        .filter(|n| n.kind == TaskReviewNodeKind::File && closed_groups.contains(&n.line))
        .map(|n| n.id.as_slice())
        .collect();
    for node in &body {
        if node.kind == TaskReviewNodeKind::File
            && closed_section_ids.contains(node.parent_id.as_slice())
        {
            hidden_file_ids.insert(node.id.as_slice());
        }
    }

    let mut hidden_change_ids: HashSet<&[u8]> = HashSet::new();
    for node in &body {
        if node.kind == TaskReviewNodeKind::Change
            && hidden_file_ids.contains(node.parent_id.as_slice())
        {
            hidden_change_ids.insert(node.id.as_slice());
        }
    }

    let mut out = Vec::new();
    let mut offset = 0usize;
    for node in body {
        if out.len() >= capacity {
            break;
        }
        if (node.kind == TaskReviewNodeKind::File
            && closed_section_ids.contains(node.parent_id.as_slice()))
            || (node.kind == TaskReviewNodeKind::Change
                && hidden_file_ids.contains(node.parent_id.as_slice()))
            || (node.kind == TaskReviewNodeKind::Diff
                && hidden_change_ids.contains(node.parent_id.as_slice()))
        {
            continue;
        }
        let logical_text: String = node
            .fields
            .iter()
            .map(|f| checked_text(&f.text))
            .collect::<Vec<_>>()
            .concat();
        out.push(BodyRow {
            node,
            logical_text,
            viewport_row: offset,
        });
        offset += 1;
    }
    let cursor_viewport_row = out
        .iter()
        .find(|r| r.node.kind == TaskReviewNodeKind::EmptyAction)
        .map(|r| r.viewport_row);
    (out, cursor_viewport_row)
}

impl TaskReviewSurface {
    #[allow(clippy::too_many_arguments)]
    fn rebuild_header(
        &self,
        review: &GuiTaskReview,
        header_node: Option<&TaskReviewNode>,
        action_rows: &[&TaskReviewNode],
        summary_data: Option<&ReviewSummaryData>,
        is_empty_review: bool,
        decision_actions: &[DecisionPillItem],
        show_summary_card: bool,
        show_pill_bar: bool,
        selection_visible: bool,
        focused: bool,
        roles: &RoleColors,
    ) {
        clear_box(&self.header_box);

        let rail = self.build_header_rail(
            review,
            header_node,
            action_rows,
            summary_data,
            is_empty_review,
            focused,
        );
        self.header_box.append(&rail);

        if show_summary_card && let Some(data) = summary_data {
            self.header_box.append(&build_summary_card(
                review,
                data,
                is_empty_review,
                roles,
                &self.sink,
            ));
        }

        if show_pill_bar {
            let pill_bar = self.build_decision_pill_bar(
                review,
                decision_actions,
                selection_visible,
                summary_data.is_some_and(ReviewSummaryData::all_settled),
            );
            self.header_box.append(&pill_bar);

            let divider = gtk::Box::builder()
                .hexpand(true)
                .css_classes(["minga-review-pinned-divider"])
                .build();
            self.header_box.append(&divider);
        }
    }

    fn build_header_rail(
        &self,
        review: &GuiTaskReview,
        header_node: Option<&TaskReviewNode>,
        action_rows: &[&TaskReviewNode],
        summary_data: Option<&ReviewSummaryData>,
        is_empty_review: bool,
        focused: bool,
    ) -> gtk::Overlay {
        let overlay = gtk::Overlay::builder()
            .hexpand(true)
            .css_classes(["minga-review-header-rail"])
            .build();
        overlay.set_overflow(gtk::Overflow::Hidden);

        let content = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::pane_header::ICON_TO_TITLE_GAP_PX as i32)
            .hexpand(true)
            .valign(gtk::Align::Center)
            .css_classes(["minga-review-header-rail-content"])
            .build();

        let icon = build_header_check_square_icon();
        content.append(&icon);

        let title = gtk::Label::builder()
            .label("Review")
            .single_line_mode(true)
            .valign(gtk::Align::Center)
            .css_classes([
                "minga-text-emphasis",
                "minga-semibold",
                "minga-review-header-title",
            ])
            .build();
        content.append(&title);

        if let Some(goal_suffix) = header_goal_suffix(header_node) {
            let suffix = gtk::Label::builder()
                .label(&goal_suffix)
                .xalign(0.0)
                .single_line_mode(true)
                .ellipsize(pango::EllipsizeMode::End)
                .valign(gtk::Align::Center)
                .css_classes(["minga-text-small", "minga-muted"])
                .build();
            content.append(&suffix);
        }

        let spacer = gtk::Box::builder().hexpand(true).build();
        content.append(&spacer);

        let trailing = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::task_review::PILL_GAP_PX as i32)
            .valign(gtk::Align::Center)
            .build();

        if !is_empty_review {
            let pending_count = summary_data.map_or(0, ReviewSummaryData::pending_count);
            trailing.append(&self.build_overflow_menu(pending_count));
        }

        let close_match = find_action("q", action_rows);
        trailing.append(&self.build_close_pill(review, close_match.as_ref()));
        content.append(&trailing);

        let underline = gtk::Box::builder()
            .hexpand(true)
            .valign(gtk::Align::End)
            .can_target(false)
            .css_classes(["minga-review-rail-underline"])
            .build();

        if !focused {
            let click = gtk::GestureClick::new();
            let sink = self.sink.clone();
            click.connect_released(move |_, _, _, _| {
                sink.action(GuiAction::ExecuteCommand {
                    name: b"task_review_focus".to_vec(),
                });
            });
            overlay.add_controller(click);
        }

        overlay.set_child(Some(&content));
        overlay.add_overlay(&underline);
        overlay
    }

    fn build_overflow_menu(&self, pending_count: usize) -> gtk::MenuButton {
        let menu_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::HAIRLINE as i32)
            .css_classes(["minga-review-overflow-menu"])
            .build();

        let popover = gtk::Popover::builder()
            .child(&menu_box)
            .has_arrow(false)
            .autohide(true)
            .build();

        let add_cmd_item = |label: &str, cmd: &str, sensitive: bool, destructive: bool| {
            let lbl = gtk::Label::builder()
                .label(label)
                .xalign(0.0)
                .hexpand(true)
                .single_line_mode(true)
                .css_classes(["minga-text-body"])
                .build();
            let mut classes = vec!["flat", "minga-review-overflow-item"];
            if destructive {
                classes.push("minga-review-overflow-destructive");
            }
            let btn = gtk::Button::builder()
                .child(&lbl)
                .sensitive(sensitive)
                .can_focus(false)
                .focus_on_click(false)
                .css_classes(classes)
                .build();
            btn.set_cursor_from_name(Some("pointer"));
            btn.update_property(&[gtk::accessible::Property::Label(label)]);

            let sink = self.sink.clone();
            let command = cmd.as_bytes().to_vec();
            let pop_weak = popover.downgrade();
            btn.connect_clicked(move |_| {
                if let Some(pop) = pop_weak.upgrade() {
                    pop.popdown();
                }
                sink.action(GuiAction::ExecuteCommand {
                    name: command.clone(),
                });
            });
            menu_box.append(&btn);
        };

        add_cmd_item(
            "All changed files (] F)",
            "timeline_browse_files",
            true,
            false,
        );
        add_cmd_item("Toggle inline diff (=)", "task_review_diff", true, false);

        let sep_tour = gtk::Separator::builder()
            .orientation(gtk::Orientation::Horizontal)
            .css_classes(["minga-review-overflow-sep"])
            .build();
        menu_box.append(&sep_tour);

        add_cmd_item("Expand all files", "task_review_expand_all", true, false);
        add_cmd_item(
            "Collapse settled",
            "task_review_collapse_settled",
            true,
            false,
        );
        add_cmd_item(
            "Open source session",
            "task_review_conversation",
            true,
            false,
        );

        let sep = gtk::Separator::builder()
            .orientation(gtk::Orientation::Horizontal)
            .css_classes(["minga-review-overflow-sep"])
            .build();
        menu_box.append(&sep);

        add_cmd_item(
            &format!("Reject remaining ({pending_count})"),
            "task_review_reject_all",
            pending_count > 0,
            true,
        );

        let dots = build_overflow_dots_icon();
        let menu_btn = gtk::MenuButton::builder()
            .child(&dots)
            .popover(&popover)
            .can_focus(false)
            .focus_on_click(false)
            .tooltip_text("More Review actions")
            .css_classes(["flat", "minga-review-overflow"])
            .build();
        menu_btn.set_cursor_from_name(Some("pointer"));
        menu_btn.update_property(&[gtk::accessible::Property::Label("More Review actions")]);
        menu_btn
    }

    fn build_close_pill(
        &self,
        review: &GuiTaskReview,
        close_match: Option<&ActionMatch>,
    ) -> gtk::Button {
        let content = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();

        let text = gtk::Label::builder()
            .label("Close")
            .single_line_mode(true)
            .valign(gtk::Align::Center)
            .css_classes(["minga-text-small", "minga-medium", "minga-muted"])
            .build();
        content.append(&text);
        content.append(&build_keycap("q"));

        let btn = gtk::Button::builder()
            .child(&content)
            .can_focus(false)
            .focus_on_click(false)
            .tooltip_text("Close (q)")
            .css_classes(["flat", "minga-review-close-pill"])
            .build();
        btn.set_cursor_from_name(Some("pointer"));
        btn.update_property(&[
            gtk::accessible::Property::Label("Close"),
            gtk::accessible::Property::Description("Shortcut: q"),
        ]);

        let sink = self.sink.clone();
        let match_info = close_match.map(|m| {
            (
                review.window_id,
                review.generation,
                review.offer,
                m.line,
                m.key_index,
            )
        });
        btn.connect_clicked(move |_| {
            if let Some((window_id, generation, offer, line, key_idx)) = match_info {
                let field_index = u16::try_from(key_idx).unwrap_or(u16::MAX);
                sink.action(GuiAction::TaskReviewAction {
                    window_id,
                    generation,
                    command: TaskReviewCommand::Press {
                        offer,
                        line,
                        field_index,
                    },
                });
            } else {
                sink.action(GuiAction::ExecuteCommand {
                    name: b"task_review_close".to_vec(),
                });
            }
        });
        btn
    }

    fn build_decision_pill_bar(
        &self,
        review: &GuiTaskReview,
        decision_actions: &[DecisionPillItem],
        selection_visible: bool,
        all_settled: bool,
    ) -> super::tasks_drawer::ActionFlow {
        let fallback_items;
        let items: &[DecisionPillItem] = if decision_actions.is_empty() {
            fallback_items = [
                DecisionPillItem {
                    key: "y",
                    fallback_label: "Keep",
                    matched: None,
                },
                DecisionPillItem {
                    key: "n",
                    fallback_label: "Reject",
                    matched: None,
                },
                DecisionPillItem {
                    key: "=",
                    fallback_label: "Diff",
                    matched: None,
                },
                DecisionPillItem {
                    key: "Y",
                    fallback_label: "Keep all",
                    matched: None,
                },
            ];
            &fallback_items
        } else {
            decision_actions
        };

        let gap = metrics::task_review::PILL_GAP_PX as i32;
        let flow = super::tasks_drawer::ActionFlow::new(gap, gap);
        flow.add_css_class("minga-review-pill-bar");
        flow.set_hexpand(true);

        for item in items {
            let pill = self.build_decision_pill(review, item, selection_visible, all_settled);
            flow.append(&pill);
        }
        flow
    }

    fn build_decision_pill(
        &self,
        review: &GuiTaskReview,
        item: &DecisionPillItem,
        selection_visible: bool,
        all_settled: bool,
    ) -> gtk::Button {
        let enabled = !all_settled
            && item
                .matched
                .as_ref()
                .is_some_and(|m| action_match_available(m, review.offer, selection_visible));
        let display_label = item
            .matched
            .as_ref()
            .map(|m| m.label_text.trim())
            .filter(|s| !s.is_empty())
            .unwrap_or(item.fallback_label);
        let is_diff_active = item.key == "=" && display_label == "Hide diff";
        let is_keep_highlight = item.key == "y" && enabled;

        let content = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();

        let text = gtk::Label::builder()
            .label(display_label)
            .single_line_mode(true)
            .valign(gtk::Align::Center)
            .css_classes(["minga-text-body", "minga-medium"])
            .build();
        content.append(&text);
        content.append(&build_keycap(item.key));

        let mut classes = vec!["flat", "minga-review-decision-pill"];
        if is_keep_highlight {
            classes.push("minga-review-pill-keep");
        } else if is_diff_active && enabled {
            classes.push("minga-review-pill-diff-active");
        }

        let btn = gtk::Button::builder()
            .child(&content)
            .sensitive(enabled)
            .can_focus(false)
            .focus_on_click(false)
            .tooltip_text(format!("{display_label} ({})", item.key))
            .css_classes(classes)
            .build();
        btn.set_cursor_from_name(Some("pointer"));
        btn.update_property(&[
            gtk::accessible::Property::Label(display_label),
            gtk::accessible::Property::Description(&format!("Shortcut: {}", item.key)),
        ]);

        if let Some(m) = item.matched.as_ref() {
            let sink = self.sink.clone();
            let window_id = review.window_id;
            let generation = review.generation;
            let offer = review.offer;
            let line = m.line;
            let field_index = u16::try_from(m.key_index).unwrap_or(u16::MAX);
            btn.connect_clicked(move |_| {
                sink.action(GuiAction::TaskReviewAction {
                    window_id,
                    generation,
                    command: TaskReviewCommand::Press {
                        offer,
                        line,
                        field_index,
                    },
                });
            });
        }
        btn
    }

    #[allow(clippy::too_many_arguments)]
    fn rebuild_body(
        &self,
        review: &GuiTaskReview,
        body_rows: &[BodyRow<'_>],
        closed_groups: &HashSet<u32>,
        section_ids: &HashSet<&[u8]>,
        selected_line: Option<u32>,
        selected_file_id: Option<&[u8]>,
        cursor_viewport_row: Option<usize>,
        selection_visible: bool,
        focused: bool,
        source: Option<&ModelSource>,
        window: Option<&Window>,
        roles: &RoleColors,
    ) {
        clear_box(&self.body_box);
        if body_rows
            .iter()
            .any(|r| r.node.kind == TaskReviewNodeKind::EmptyAction)
        {
            self.body_box.add_css_class("minga-review-body-empty");
        } else {
            self.body_box.remove_css_class("minga-review-body-empty");
        }

        let first_empty_row = body_rows
            .iter()
            .find(|r| r.node.kind == TaskReviewNodeKind::EmptyAction)
            .map(|r| r.viewport_row);

        for segment in group_body_rows(body_rows) {
            match segment {
                BodySegment::TourDiffBlock(sections) => {
                    let block = self.build_tour_diff_box(
                        review,
                        &sections,
                        focused,
                        selected_line,
                        cursor_viewport_row,
                        source,
                        window,
                        roles,
                    );
                    self.body_box.append(&block);
                }
                BodySegment::DiffBlock(diff_rows) => {
                    let block = self.build_inline_diff_box(
                        diff_rows,
                        focused,
                        selected_line,
                        cursor_viewport_row,
                        source,
                        window,
                        roles,
                    );
                    self.body_box.append(&block);
                }
                BodySegment::Row(body_row) => {
                    if body_row.node.kind == TaskReviewNodeKind::Space {
                        let divider = gtk::Box::builder()
                            .hexpand(true)
                            .css_classes(["minga-review-space-divider"])
                            .build();
                        self.body_box.append(&divider);
                    } else if body_row.node.kind == TaskReviewNodeKind::Hint {
                        let hint_text: String = body_row
                            .node
                            .fields
                            .iter()
                            .map(|f| checked_text(&f.text))
                            .collect::<Vec<_>>()
                            .concat();
                        let trimmed = hint_text.trim();
                        if !trimmed.is_empty() {
                            let lbl = gtk::Label::builder()
                                .label(trimmed)
                                .xalign(0.0)
                                .wrap(true)
                                .wrap_mode(pango::WrapMode::WordChar)
                                .lines(2)
                                .ellipsize(pango::EllipsizeMode::End)
                                .css_classes([
                                    "minga-text-small",
                                    "minga-muted",
                                    "minga-review-hint",
                                ])
                                .build();
                            self.body_box.append(&lbl);
                        }
                    } else {
                        let row_widget = self.build_body_row(
                            review,
                            body_row,
                            closed_groups,
                            section_ids,
                            selected_line,
                            selected_file_id,
                            cursor_viewport_row.or(first_empty_row),
                            selection_visible,
                            focused,
                            source,
                            window,
                            roles,
                        );
                        self.body_box.append(&row_widget);
                    }
                }
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn build_tour_diff_box(
        &self,
        review: &GuiTaskReview,
        sections: &[TourHunkSection<'_>],
        focused: bool,
        selected_line: Option<u32>,
        cursor_viewport_row: Option<usize>,
        source: Option<&ModelSource>,
        window: Option<&Window>,
        roles: &RoleColors,
    ) -> gtk::Box {
        let frame = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .hexpand(true)
            .css_classes(["minga-review-diff-box", "minga-review-tour-diff-box"])
            .build();
        frame.set_overflow(gtk::Overflow::Hidden);

        for (index, section) in sections.iter().enumerate() {
            if index > 0 {
                let sep = gtk::Box::builder()
                    .hexpand(true)
                    .css_classes(["minga-review-tour-hunk-sep"])
                    .build();
                frame.append(&sep);
            }
            frame.append(&self.build_tour_hunk_header(
                review,
                section.header,
                selected_line,
                focused,
                cursor_viewport_row,
                source,
                window,
                roles,
            ));

            if !section.diff_rows.is_empty() {
                let scroller = gtk::ScrolledWindow::builder()
                    .hscrollbar_policy(gtk::PolicyType::Automatic)
                    .vscrollbar_policy(gtk::PolicyType::Never)
                    .propagate_natural_height(true)
                    .hexpand(true)
                    .build();

                let inner = gtk::Box::builder()
                    .orientation(gtk::Orientation::Vertical)
                    .spacing(0)
                    .hexpand(true)
                    .build();

                for diff_row in &section.diff_rows {
                    inner.append(&self.build_diff_line_row(
                        diff_row,
                        focused,
                        selected_line,
                        cursor_viewport_row,
                        source,
                        window,
                        roles,
                    ));
                }

                scroller.set_child(Some(&inner));
                frame.append(&scroller);
            }
        }

        frame
    }

    #[allow(clippy::too_many_arguments)]
    fn build_tour_hunk_header(
        &self,
        review: &GuiTaskReview,
        body_row: &BodyRow<'_>,
        selected_line: Option<u32>,
        focused: bool,
        cursor_viewport_row: Option<usize>,
        source: Option<&ModelSource>,
        window: Option<&Window>,
        roles: &RoleColors,
    ) -> gtk::Button {
        let node = body_row.node;
        let selected = selected_line == Some(node.line);
        let action_idx = node.fields.iter().position(|f| f.action != 0).unwrap_or(0);

        let content = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .valign(gtk::Align::Center)
            .build();

        let dot: gtk::Widget = if selected {
            build_pending_dot().upcast()
        } else {
            gtk::Box::builder()
                .width_request(metrics::pane_header::MODIFIED_DOT_SIZE_PX as i32)
                .height_request(metrics::pane_header::MODIFIED_DOT_SIZE_PX as i32)
                .valign(gtk::Align::Center)
                .css_classes(["minga-review-hunk-dot-muted"])
                .build()
                .upcast()
        };
        content.append(&dot);

        let hl_ctx = HighlightContext {
            body_row,
            focused,
            selected_line,
            cursor_viewport_row,
            source,
            window,
            roles,
        };

        if let Some(hunk_field) = node
            .fields
            .iter()
            .find(|f| f.role == TaskReviewFieldRole::Hunk)
        {
            let text = checked_text(&hunk_field.text);
            let mut classes = vec!["minga-text-small", "monospace"];
            if selected {
                classes.push("minga-semibold");
                classes.push("minga-review-tour-hunk-title-selected");
            } else {
                classes.push("minga-medium");
                classes.push("minga-muted");
            }
            let lbl = gtk::Label::builder()
                .label(text.as_ref())
                .xalign(0.0)
                .single_line_mode(true)
                .css_classes(classes)
                .build();
            if let Some(attrs) = build_field_highlights(hunk_field, text.as_ref(), 0, &hl_ctx) {
                lbl.set_attributes(Some(&attrs));
            }
            content.append(&lbl);
        }

        if let Some(meta_field) = node.fields.iter().find(|f| {
            matches!(
                f.role,
                TaskReviewFieldRole::Meta | TaskReviewFieldRole::Current
            )
        }) {
            let text = checked_text(&meta_field.text);
            let trimmed = text.trim();
            if !trimmed.is_empty() {
                let lbl = gtk::Label::builder()
                    .label(trimmed)
                    .xalign(0.0)
                    .single_line_mode(true)
                    .ellipsize(pango::EllipsizeMode::End)
                    .css_classes(["minga-text-small", "minga-muted"])
                    .build();
                content.append(&lbl);
            }
        }

        let spacer = gtk::Box::builder().hexpand(true).build();
        content.append(&spacer);

        if selected {
            let badge = gtk::Label::builder()
                .label("current")
                .single_line_mode(true)
                .css_classes([
                    "minga-text-small",
                    "minga-medium",
                    "minga-review-current-badge",
                ])
                .build();
            content.append(&badge);
        }

        let mut classes = vec!["flat", "minga-review-tour-hunk"];
        if selected {
            classes.push("minga-review-tour-hunk-selected");
        }
        let btn = gtk::Button::builder()
            .child(&content)
            .hexpand(true)
            .can_focus(false)
            .focus_on_click(false)
            .css_classes(classes)
            .build();
        btn.set_cursor_from_name(Some("pointer"));
        if selected {
            btn.update_state(&[gtk::accessible::State::Selected(Some(true))]);
        }

        let sink = self.sink.clone();
        let window_id = review.window_id;
        let generation = review.generation;
        let offer = review.offer;
        let line = node.line;
        let field_index = u16::try_from(action_idx).unwrap_or(u16::MAX);
        btn.connect_clicked(move |_| {
            sink.action(GuiAction::TaskReviewAction {
                window_id,
                generation,
                command: TaskReviewCommand::Press {
                    offer,
                    line,
                    field_index,
                },
            });
        });
        btn
    }

    #[allow(clippy::too_many_arguments)]
    fn build_inline_diff_box(
        &self,
        diff_rows: &[BodyRow<'_>],
        focused: bool,
        selected_line: Option<u32>,
        cursor_viewport_row: Option<usize>,
        source: Option<&ModelSource>,
        window: Option<&Window>,
        roles: &RoleColors,
    ) -> gtk::Box {
        let frame = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .hexpand(true)
            .css_classes(["minga-review-diff-box"])
            .build();
        frame.set_overflow(gtk::Overflow::Hidden);

        let scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Automatic)
            .vscrollbar_policy(gtk::PolicyType::Never)
            .propagate_natural_height(true)
            .hexpand(true)
            .build();

        let inner = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .hexpand(true)
            .css_classes(["minga-review-diff-inner"])
            .build();

        for diff_row in diff_rows {
            inner.append(&self.build_diff_line_row(
                diff_row,
                focused,
                selected_line,
                cursor_viewport_row,
                source,
                window,
                roles,
            ));
        }

        scroller.set_child(Some(&inner));
        frame.append(&scroller);
        frame
    }

    #[allow(clippy::too_many_arguments)]
    fn build_diff_line_row(
        &self,
        body_row: &BodyRow<'_>,
        focused: bool,
        selected_line: Option<u32>,
        cursor_viewport_row: Option<usize>,
        source: Option<&ModelSource>,
        window: Option<&Window>,
        roles: &RoleColors,
    ) -> gtk::Box {
        let node = body_row.node;
        let has_added = node
            .fields
            .iter()
            .any(|f| f.role == TaskReviewFieldRole::Added);
        let has_removed = node
            .fields
            .iter()
            .any(|f| f.role == TaskReviewFieldRole::Removed);
        let has_hunk = node
            .fields
            .iter()
            .any(|f| f.role == TaskReviewFieldRole::Hunk);

        let mut classes = vec!["minga-review-diff-line"];
        if has_added {
            classes.push("minga-review-diff-added");
        } else if has_removed {
            classes.push("minga-review-diff-removed");
        } else if has_hunk {
            classes.push("minga-review-diff-hunk");
        }

        let row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .hexpand(true)
            .css_classes(classes)
            .build();

        let hl_ctx = HighlightContext {
            body_row,
            focused,
            selected_line,
            cursor_viewport_row,
            source,
            window,
            roles,
        };

        for field in &node.fields {
            let raw = checked_text(&field.text);
            if field.role == TaskReviewFieldRole::Plain && raw.trim().is_empty() {
                continue;
            }
            let role_class = role_class_for(field, node);
            let mut lbl_classes = vec!["minga-text-small", "monospace", role_class];
            if field.role == TaskReviewFieldRole::Hunk {
                lbl_classes.push("minga-medium");
            }
            let lbl = gtk::Label::builder()
                .label(raw.as_ref())
                .xalign(0.0)
                .valign(gtk::Align::Center)
                .single_line_mode(true)
                .css_classes(lbl_classes)
                .build();
            if let Some(attrs) = build_field_highlights(field, raw.as_ref(), 0, &hl_ctx) {
                lbl.set_attributes(Some(&attrs));
            }
            row.append(&lbl);
        }

        row
    }

    #[allow(clippy::too_many_arguments)]
    fn build_body_row(
        &self,
        review: &GuiTaskReview,
        body_row: &BodyRow<'_>,
        closed_groups: &HashSet<u32>,
        section_ids: &HashSet<&[u8]>,
        selected_line: Option<u32>,
        selected_file_id: Option<&[u8]>,
        cursor_viewport_row: Option<usize>,
        selection_visible: bool,
        focused: bool,
        source: Option<&ModelSource>,
        window: Option<&Window>,
        roles: &RoleColors,
    ) -> gtk::Box {
        let node = body_row.node;
        // Parent file headers must never share the child's selection fill when a change is selected (#6695).
        let is_selected_file = node.kind == TaskReviewNodeKind::File
            && selected_line.is_none()
            && selected_file_id == Some(node.id.as_slice());
        let is_selected_change =
            node.kind == TaskReviewNodeKind::Change && selected_line == Some(node.line);
        let is_selected_empty = node.kind == TaskReviewNodeKind::EmptyAction
            && cursor_viewport_row == Some(body_row.viewport_row);
        let is_settled_file =
            node.kind == TaskReviewNodeKind::File && is_settled_file_node(review, node);

        let mut row_classes = vec!["minga-review-row"];
        if is_selected_file || is_selected_change || is_selected_empty {
            row_classes.push("minga-review-row-selected");
        }
        if node.kind == TaskReviewNodeKind::Change {
            row_classes.push("minga-review-row-change");
        }

        let row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .css_classes(row_classes)
            .build();

        if is_selected_file || is_selected_change || is_selected_empty {
            row.update_state(&[gtk::accessible::State::Selected(Some(true))]);
        }

        let field_indices: Vec<usize> = node
            .fields
            .iter()
            .enumerate()
            .filter_map(|(idx, field)| {
                let text = checked_text(&field.text);
                if field.role == TaskReviewFieldRole::Plain && text.trim().is_empty() {
                    return None;
                }
                if node.kind == TaskReviewNodeKind::Section
                    && field.role == TaskReviewFieldRole::Meta
                {
                    return None;
                }
                if node.kind == TaskReviewNodeKind::Change
                    && field.role == TaskReviewFieldRole::Connector
                {
                    return None;
                }
                if node.kind == TaskReviewNodeKind::EmptyAction
                    && matches!(
                        field.role,
                        TaskReviewFieldRole::Action | TaskReviewFieldRole::PrimaryAction
                    )
                {
                    return None;
                }
                if is_settled_file && is_settled_status_text(&text) {
                    return None;
                }
                Some(idx)
            })
            .collect();

        if node.kind == TaskReviewNodeKind::Change {
            row.append(&build_pending_dot());
        }

        let path_pos = field_indices
            .iter()
            .position(|&idx| node.fields[idx].role == TaskReviewFieldRole::File);
        let trailing_start = field_indices
            .iter()
            .enumerate()
            .position(|(pos, &idx)| {
                node.kind == TaskReviewNodeKind::File
                    && path_pos.is_some_and(|pp| pos > pp)
                    && is_trailing_file_field(&node.fields[idx], node)
            })
            .unwrap_or(field_indices.len());

        let leading = &field_indices[..trailing_start];
        let trailing = &field_indices[trailing_start..];

        let hl_ctx = HighlightContext {
            body_row,
            focused,
            selected_line,
            cursor_viewport_row,
            source,
            window,
            roles,
        };

        for &idx in leading {
            let widget = self.build_row_field(
                review,
                node,
                idx,
                closed_groups,
                section_ids,
                selection_visible,
                is_settled_file,
                Some(&hl_ctx),
            );
            row.append(&widget);
        }

        let spacer = gtk::Box::builder().hexpand(true).build();
        row.append(&spacer);

        let section_count = if node.kind == TaskReviewNodeKind::Section {
            section_file_count_label(review, node)
        } else {
            None
        };
        let show_new_badge = node.kind == TaskReviewNodeKind::File && is_new_file(node);

        if section_count.is_some() || show_new_badge || !trailing.is_empty() || is_selected_change {
            let trail_box = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::XS as i32)
                .valign(gtk::Align::Center)
                .build();
            if let Some(count_label) = section_count {
                let count_lbl = gtk::Label::builder()
                    .label(&count_label)
                    .single_line_mode(true)
                    .valign(gtk::Align::Center)
                    .css_classes(["minga-text-small", "minga-muted"])
                    .build();
                trail_box.append(&count_lbl);
            }
            if show_new_badge {
                let new_badge = gtk::Label::builder()
                    .label("new")
                    .single_line_mode(true)
                    .valign(gtk::Align::Center)
                    .css_classes(["minga-review-file-badge"])
                    .build();
                trail_box.append(&new_badge);
            }
            for &idx in trailing {
                let widget = self.build_row_field(
                    review,
                    node,
                    idx,
                    closed_groups,
                    section_ids,
                    selection_visible,
                    is_settled_file,
                    Some(&hl_ctx),
                );
                trail_box.append(&widget);
            }
            if is_selected_change {
                let badge = gtk::Label::builder()
                    .label("current")
                    .single_line_mode(true)
                    .valign(gtk::Align::Center)
                    .css_classes([
                        "minga-text-small",
                        "minga-medium",
                        "minga-review-current-badge",
                    ])
                    .build();
                trail_box.append(&badge);
            }
            row.append(&trail_box);
        }

        row
    }

    #[allow(clippy::too_many_arguments)]
    fn build_row_field(
        &self,
        review: &GuiTaskReview,
        node: &TaskReviewNode,
        index: usize,
        closed_groups: &HashSet<u32>,
        section_ids: &HashSet<&[u8]>,
        selection_visible: bool,
        settled_file: bool,
        hl: Option<&HighlightContext<'_>>,
    ) -> gtk::Widget {
        let field = &node.fields[index];
        if node.kind == TaskReviewNodeKind::Section && is_expandable(node) {
            return self
                .build_section_toggle(review, node, index, closed_groups, hl)
                .upcast();
        }
        let disclosure_idx =
            if node.kind == TaskReviewNodeKind::File && field.role == TaskReviewFieldRole::File {
                node.fields.iter().position(|f| f.action == ACTION_DISCLOSE)
            } else {
                None
            };
        let action_idx = if field.action != 0 {
            Some(index)
        } else {
            disclosure_idx
        };

        if let Some(act_idx) = action_idx {
            let content = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::XS as i32)
                .valign(gtk::Align::Center)
                .build();
            content.append(&self.build_field_visual(
                review,
                node,
                index,
                closed_groups,
                section_ids,
                settled_file,
                hl,
            ));
            if node.kind == TaskReviewNodeKind::EmptyAction
                && is_key_role(field.role)
                && let Some(label_idx) = action_label_index(node, index)
            {
                content.append(&self.build_field_visual(
                    review,
                    node,
                    label_idx,
                    closed_groups,
                    section_ids,
                    settled_file,
                    hl,
                ));
            }
            let act_field = &node.fields[act_idx];
            let enabled = field_available(act_field, review.offer, selection_visible);
            let btn = gtk::Button::builder()
                .child(&content)
                .sensitive(enabled)
                .can_focus(false)
                .focus_on_click(false)
                .css_classes(["flat", "minga-review-row-btn"])
                .build();
            btn.set_cursor_from_name(Some("pointer"));
            if field.role == TaskReviewFieldRole::File {
                btn.set_hexpand(true);
            }

            let a11y_label = if field.action == ACTION_DISCLOSE {
                let verb = if closed_groups.contains(&node.line) {
                    "Expand"
                } else {
                    "Collapse"
                };
                let path = node
                    .fields
                    .iter()
                    .find(|f| f.role == TaskReviewFieldRole::File)
                    .map(|f| checked_text(&f.text).into_owned())
                    .unwrap_or_default();
                format!("{verb} {path}")
            } else if node.kind == TaskReviewNodeKind::EmptyAction {
                let key = checked_text(&field.text);
                let label = action_label_index(node, index)
                    .map(|i| checked_text(&node.fields[i].text).trim().to_string())
                    .unwrap_or_default();
                if label.is_empty() {
                    key.into_owned()
                } else {
                    format!("{label}, {key}")
                }
            } else {
                checked_text(&field.text).trim().to_string()
            };
            btn.update_property(&[gtk::accessible::Property::Label(&a11y_label)]);

            let sink = self.sink.clone();
            let window_id = review.window_id;
            let generation = review.generation;
            let offer = review.offer;
            let line = node.line;
            let field_index = u16::try_from(act_idx).unwrap_or(u16::MAX);
            btn.connect_clicked(move |_| {
                sink.action(GuiAction::TaskReviewAction {
                    window_id,
                    generation,
                    command: TaskReviewCommand::Press {
                        offer,
                        line,
                        field_index,
                    },
                });
            });
            btn.upcast()
        } else {
            self.build_field_visual(
                review,
                node,
                index,
                closed_groups,
                section_ids,
                settled_file,
                hl,
            )
        }
    }

    fn build_section_toggle(
        &self,
        review: &GuiTaskReview,
        node: &TaskReviewNode,
        index: usize,
        closed_groups: &HashSet<u32>,
        hl: Option<&HighlightContext<'_>>,
    ) -> gtk::Button {
        let collapsed = closed_groups.contains(&node.line);
        let content = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .valign(gtk::Align::Center)
            .build();
        content.append(&build_chevron(collapsed));
        content.append(&self.build_plain_field_label(node, &node.fields[index], false, hl));

        let btn = gtk::Button::builder()
            .child(&content)
            .can_focus(false)
            .focus_on_click(false)
            .css_classes(["flat", "minga-review-row-btn"])
            .build();
        btn.set_cursor_from_name(Some("pointer"));
        let label = checked_text(&node.fields[index].text);
        let verb = if collapsed { "Expand" } else { "Collapse" };
        btn.update_property(&[gtk::accessible::Property::Label(&format!("{verb} {label}"))]);

        let sink = self.sink.clone();
        let action_idx = node.fields.iter().position(|f| f.action != 0);
        let window_id = review.window_id;
        let generation = review.generation;
        let offer = review.offer;
        let line = node.line;
        btn.connect_clicked(move |_| {
            if let Some(idx) = action_idx {
                let field_index = u16::try_from(idx).unwrap_or(u16::MAX);
                sink.action(GuiAction::TaskReviewAction {
                    window_id,
                    generation,
                    command: TaskReviewCommand::Press {
                        offer,
                        line,
                        field_index,
                    },
                });
            } else {
                let cmd: &[u8] = if collapsed {
                    b"task_review_expand_all"
                } else {
                    b"task_review_collapse_settled"
                };
                sink.action(GuiAction::ExecuteCommand { name: cmd.to_vec() });
            }
        });
        btn
    }

    #[allow(clippy::too_many_arguments)]
    fn build_field_visual(
        &self,
        review: &GuiTaskReview,
        node: &TaskReviewNode,
        index: usize,
        closed_groups: &HashSet<u32>,
        section_ids: &HashSet<&[u8]>,
        settled_file: bool,
        hl: Option<&HighlightContext<'_>>,
    ) -> gtk::Widget {
        let field = &node.fields[index];
        if field.action == ACTION_DISCLOSE {
            let collapsed = closed_groups.contains(&node.line);
            let chevron = build_chevron(collapsed);
            chevron.set_margin_end(metrics::spacing::XS as i32);
            return chevron.upcast();
        }
        if node.kind == TaskReviewNodeKind::File && field.role == TaskReviewFieldRole::Connector {
            if section_ids.contains(node.parent_id.as_slice()) && is_expandable(node) {
                let chevron = build_chevron(true);
                chevron.set_margin_end(metrics::spacing::XS as i32);
                return chevron.upcast();
            }
            let kind = settled_mark_for_file(review, node);
            return build_settled_file_mark(kind).upcast();
        }
        if node.kind == TaskReviewNodeKind::File
            && field.role == TaskReviewFieldRole::Addition
            && checked_text(&field.text) == "✓ "
        {
            return build_settled_file_mark(SettledMark::Check).upcast();
        }
        if node.kind == TaskReviewNodeKind::EmptyAction && is_key_role(field.role) {
            let key = checked_text(&field.text);
            let cap = build_keycap(key.as_ref());
            cap.set_margin_end(metrics::spacing::XS as i32);
            return cap.upcast();
        }
        if (field.role == TaskReviewFieldRole::Done && node.kind == TaskReviewNodeKind::Task)
            || (field.role == TaskReviewFieldRole::State && node.kind == TaskReviewNodeKind::Task)
        {
            let state = if field.role == TaskReviewFieldRole::Done {
                SpineState::Done
            } else {
                SpineState::from_wire(field.state).unwrap_or(SpineState::Working)
            };
            return build_state_mark(state, MARK_SIZE_PX).upcast();
        }
        if node.kind == TaskReviewNodeKind::File && field.role == TaskReviewFieldRole::File {
            let path = checked_text(&field.text);
            return build_xcode_path_breadcrumb(path.as_ref(), !settled_file).upcast();
        }
        self.build_plain_field_label(node, field, settled_file, hl)
            .upcast()
    }

    fn build_plain_field_label(
        &self,
        node: &TaskReviewNode,
        field: &TaskReviewField,
        settled_file: bool,
        hl: Option<&HighlightContext<'_>>,
    ) -> gtk::Label {
        let raw_text = checked_text(&field.text);
        let (text, stripped_bytes) = if node.kind == TaskReviewNodeKind::Outcome {
            if let Some(stripped) = raw_text.as_ref().strip_prefix("  ") {
                (std::borrow::Cow::Borrowed(stripped), 2usize)
            } else {
                (raw_text, 0usize)
            }
        } else if node.kind == TaskReviewNodeKind::EmptyAction
            && matches!(
                field.role,
                TaskReviewFieldRole::Action | TaskReviewFieldRole::PrimaryAction
            )
        {
            let trimmed = raw_text.as_ref().trim();
            (std::borrow::Cow::Owned(trimmed.to_string()), 0usize)
        } else if settled_file && field.role == TaskReviewFieldRole::Meta {
            let trimmed = raw_text.as_ref().trim();
            let cleaned = if trimmed == "new · 1" || trimmed == "·" {
                ""
            } else if let Some(rest) = trimmed.strip_prefix("new · ") {
                rest
            } else {
                raw_text.as_ref()
            };
            (std::borrow::Cow::Owned(cleaned.to_string()), 0usize)
        } else if node.kind == TaskReviewNodeKind::File
            && is_new_file(node)
            && field.role == TaskReviewFieldRole::Addition
            && let Some(suffix) = raw_text.as_ref().strip_prefix("new · ")
        {
            (std::borrow::Cow::Owned(suffix.to_string()), 0usize)
        } else {
            (raw_text, 0usize)
        };

        let is_cleaned_new = (settled_file && field.role == TaskReviewFieldRole::Meta)
            || (node.kind == TaskReviewNodeKind::File
                && is_new_file(node)
                && field.role == TaskReviewFieldRole::Addition);
        let step = if is_cleaned_new {
            metrics::TypeStep::Small
        } else {
            font_step_for(field, node)
        };
        let size_class = format!("minga-text-{}", step.name());
        let role_class = if is_cleaned_new {
            "minga-muted"
        } else {
            role_class_for(field, node)
        };

        let mut classes: Vec<&str> = vec![size_class.as_str(), role_class];
        if node.kind == TaskReviewNodeKind::Outcome && field.role == TaskReviewFieldRole::Done {
            classes.push("minga-review-completion");
        } else {
            if is_mono_field(field, node) || is_cleaned_new {
                classes.push("monospace");
            }
            if node.kind == TaskReviewNodeKind::EmptyAction
                && matches!(
                    field.role,
                    TaskReviewFieldRole::Action | TaskReviewFieldRole::PrimaryAction
                )
            {
                classes.push("minga-medium");
            } else if matches!(
                field.role,
                TaskReviewFieldRole::Title
                    | TaskReviewFieldRole::Section
                    | TaskReviewFieldRole::File
            ) || is_key_role(field.role)
            {
                classes.push("minga-semibold");
            }
        }

        let ellipsize = if field.role == TaskReviewFieldRole::File {
            pango::EllipsizeMode::Middle
        } else {
            pango::EllipsizeMode::End
        };
        let wraps_outcome =
            node.kind == TaskReviewNodeKind::Outcome && field.role == TaskReviewFieldRole::Meta;

        let lbl = gtk::Label::builder()
            .label(text.as_ref())
            .xalign(0.0)
            .valign(gtk::Align::Center)
            .single_line_mode(!wraps_outcome)
            .wrap(wraps_outcome)
            .wrap_mode(pango::WrapMode::WordChar)
            .ellipsize(if wraps_outcome {
                pango::EllipsizeMode::None
            } else {
                ellipsize
            })
            .hexpand(field.role == TaskReviewFieldRole::File)
            .css_classes(classes)
            .build();

        if let Some(ctx) = hl
            && let Some(attrs) = build_field_highlights(field, text.as_ref(), stripped_bytes, ctx)
        {
            lbl.set_attributes(Some(&attrs));
        }

        lbl
    }
}

fn is_settled_file_node(review: &GuiTaskReview, node: &TaskReviewNode) -> bool {
    if let Some(parent) = review.nodes.iter().find(|n| n.id == node.parent_id)
        && parent.kind == TaskReviewNodeKind::Section
    {
        let section_text = parent
            .fields
            .iter()
            .find(|f| f.role == TaskReviewFieldRole::Section)
            .map(|f| checked_text(&f.text))
            .unwrap_or_default();
        if section_text.starts_with("Kept")
            || section_text.starts_with("Rejected")
            || section_text.starts_with("History unavailable")
        {
            return true;
        }
    }
    node.fields
        .iter()
        .any(|f| is_settled_status_text(&checked_text(&f.text)))
}

/// Xcode-style path-then-file breadcrumb (`seg › … › bold leaf`) so the filename always follows its path.
pub(crate) fn build_xcode_path_breadcrumb(path: &str, emphasized: bool) -> gtk::Box {
    let row = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::pane_header::BREADCRUMB_GAP_PX as i32)
        .valign(gtk::Align::Center)
        .hexpand(true)
        .css_classes(["minga-xcode-crumb"])
        .build();
    row.update_property(&[gtk::accessible::Property::Label(path)]);

    let (folders, leaf) = split_breadcrumb_path(path);
    if !folders.is_empty() {
        let dir_text = if folders.len() > 3 {
            format!(
                "{} › … › {}",
                folders.first().map(String::as_str).unwrap_or(""),
                folders.last().map(String::as_str).unwrap_or("")
            )
        } else {
            folders.join(" › ")
        };
        let dir_lbl = gtk::Label::builder()
            .label(format!("{dir_text} ›"))
            .xalign(0.0)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::Start)
            .css_classes(["minga-text-small", "minga-muted", "minga-xcode-crumb-dir"])
            .build();
        row.append(&dir_lbl);
    }

    let mut leaf_classes = vec!["minga-text-emphasis", "minga-xcode-crumb-leaf"];
    if emphasized {
        leaf_classes.push("minga-semibold");
        leaf_classes.push("minga-review-fg");
    } else {
        leaf_classes.push("minga-muted");
    }
    let leaf_lbl = gtk::Label::builder()
        .label(&leaf)
        .xalign(0.0)
        .single_line_mode(true)
        .ellipsize(pango::EllipsizeMode::Middle)
        .css_classes(leaf_classes)
        .build();
    row.append(&leaf_lbl);
    row
}

pub(crate) fn split_breadcrumb_path(path: &str) -> (Vec<String>, String) {
    let trimmed = path.trim();
    if trimmed.is_empty() {
        return (Vec::new(), String::new());
    }
    if let Some((worktree, rest)) = trimmed.split_once(':')
        && !worktree.contains('/')
    {
        let mut parts: Vec<String> = rest
            .split('/')
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .collect();
        if let Some(leaf) = parts.pop() {
            let mut folders = Vec::with_capacity(parts.len() + 1);
            folders.push(worktree.to_string());
            folders.extend(parts);
            return (folders, leaf);
        }
    }
    let mut parts: Vec<String> = trimmed
        .split('/')
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .collect();
    if let Some(leaf) = parts.pop() {
        (parts, leaf)
    } else {
        (Vec::new(), trimmed.to_string())
    }
}

fn build_summary_card(
    review: &GuiTaskReview,
    data: &ReviewSummaryData,
    verification_only: bool,
    roles: &RoleColors,
    sink: &IntentSink,
) -> gtk::Box {
    let card = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(metrics::spacing::SM as i32)
        .hexpand(true)
        .css_classes(["minga-review-summary-card"])
        .build();

    if verification_only {
        if let Some(verification) = &data.verification {
            card.append(&build_verification_row(verification, review, sink));
        }
        return card;
    }

    let kicker_row = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::XS as i32)
        .hexpand(true)
        .build();
    if let Some((line, field_idx, label)) = data.stop_field.as_ref()
        && !data.all_settled()
    {
        let stop_lbl = gtk::Label::builder()
            .label(format!("{label} ▾"))
            .single_line_mode(true)
            .css_classes(["minga-text-small", "minga-semibold", "minga-review-fg"])
            .build();
        let stop_btn = gtk::Button::builder()
            .child(&stop_lbl)
            .can_focus(false)
            .focus_on_click(false)
            .tooltip_text("Browse all changed files (] F)")
            .css_classes(["flat", "minga-review-stop-pill"])
            .build();
        stop_btn.set_cursor_from_name(Some("pointer"));
        stop_btn.update_property(&[gtk::accessible::Property::Label(&format!(
            "{label}, browse all changed files"
        ))]);
        let sink = sink.clone();
        let window_id = review.window_id;
        let generation = review.generation;
        let offer = review.offer;
        let line = *line;
        let field_index = u16::try_from(*field_idx).unwrap_or(u16::MAX);
        stop_btn.connect_clicked(move |_| {
            sink.action(GuiAction::TaskReviewAction {
                window_id,
                generation,
                command: TaskReviewCommand::Press {
                    offer,
                    line,
                    field_index,
                },
            });
        });
        kicker_row.append(&stop_btn);
    } else {
        kicker_row.append(&build_kicker(data));
    }
    let k_spacer = gtk::Box::builder().hexpand(true).build();
    kicker_row.append(&k_spacer);
    if !data.meta_summary.is_empty() {
        let meta = gtk::Label::builder()
            .label(&data.meta_summary)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(["minga-text-small", "minga-muted"])
            .build();
        kicker_row.append(&meta);
    }
    card.append(&kicker_row);

    if !data.title.is_empty() {
        let title = gtk::Label::builder()
            .label(&data.title)
            .xalign(0.0)
            .wrap(true)
            .wrap_mode(pango::WrapMode::WordChar)
            .lines(2)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes([
                "minga-text-emphasis",
                "minga-semibold",
                "minga-review-title",
            ])
            .build();
        card.append(&title);
    }

    if data.total > 0 || data.added_text.is_some() || data.removed_text.is_some() {
        let stats_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .hexpand(true)
            .build();
        if data.total > 0 {
            let decided_lbl = gtk::Label::builder()
                .label(format!("{} of {} decided", data.decided(), data.total))
                .single_line_mode(true)
                .css_classes(["minga-text-small", "minga-semibold", "minga-review-fg"])
                .build();
            let breakdown_lbl = gtk::Label::builder()
                .label(format!("({} kept · {} rejected)", data.kept, data.rejected))
                .single_line_mode(true)
                .ellipsize(pango::EllipsizeMode::End)
                .css_classes(["minga-text-small", "minga-muted"])
                .build();
            stats_row.append(&decided_lbl);
            stats_row.append(&breakdown_lbl);
        }
        let s_spacer = gtk::Box::builder().hexpand(true).build();
        stats_row.append(&s_spacer);

        let diff_counts = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .build();
        if let Some(added) = &data.added_text {
            let add_lbl = gtk::Label::builder()
                .label(added)
                .single_line_mode(true)
                .css_classes([
                    "minga-text-small",
                    "minga-medium",
                    "monospace",
                    "minga-role-done",
                ])
                .build();
            diff_counts.append(&add_lbl);
        }
        if let Some(removed) = &data.removed_text {
            let rem_lbl = gtk::Label::builder()
                .label(removed)
                .single_line_mode(true)
                .css_classes([
                    "minga-text-small",
                    "minga-medium",
                    "monospace",
                    "minga-role-failure",
                ])
                .build();
            diff_counts.append(&rem_lbl);
        }
        stats_row.append(&diff_counts);
        card.append(&stats_row);
    }

    if data.total > 0 {
        card.append(&build_segmented_progress_bar(
            data.kept,
            data.rejected,
            data.total,
            roles.clone(),
        ));
    }

    if let Some(verification) = &data.verification {
        card.append(&build_verification_row(verification, review, sink));
    }

    card
}

fn build_verification_row(
    verification: &VerificationSummary,
    review: &GuiTaskReview,
    sink: &IntentSink,
) -> gtk::Box {
    let row = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::XS as i32)
        .valign(gtk::Align::Center)
        .hexpand(true)
        .build();

    let role_class = match verification.state {
        Some(SpineState::Failed) => "minga-role-failure",
        Some(SpineState::Working) => "minga-role-minga",
        Some(SpineState::Done) => "minga-role-done",
        Some(SpineState::NeedsYou) => "minga-role-needs_you",
        Some(SpineState::Waiting | SpineState::Stopped) => "minga-role-waiting",
        None => "minga-muted",
    };

    if let Some(state) = verification.state {
        row.append(&build_state_mark(state, metrics::spacing::MD as i32));
    } else {
        let mark = gtk::Label::builder()
            .label("?")
            .single_line_mode(true)
            .css_classes(["minga-text-small", "minga-semibold", "minga-muted"])
            .build();
        mark.update_property(&[gtk::accessible::Property::Label("Unknown verification")]);
        row.append(&mark);
    }

    let label = gtk::Label::builder()
        .label(&verification.label)
        .single_line_mode(true)
        .css_classes(["minga-text-small", "minga-semibold", role_class])
        .build();
    row.append(&label);

    if !verification.summary.is_empty() {
        let summary = gtk::Label::builder()
            .label(format!("\u{00b7} {}", verification.summary))
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(["minga-text-small", "minga-muted"])
            .build();
        row.append(&summary);
    }

    let spacer = gtk::Box::builder().hexpand(true).build();
    row.append(&spacer);

    let btn_box = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::XS as i32)
        .valign(gtk::Align::Center)
        .build();
    if let Some(key_text) = &verification.key_text {
        btn_box.append(&build_keycap(key_text));
    }
    let btn_lbl = gtk::Label::builder()
        .label(&verification.action_label)
        .single_line_mode(true)
        .css_classes(["minga-text-small", "minga-medium", "minga-review-fg"])
        .build();
    btn_box.append(&btn_lbl);

    let btn = gtk::Button::builder()
        .child(&btn_box)
        .can_focus(false)
        .focus_on_click(false)
        .tooltip_text(format!(
            "{}, {}",
            verification.label, verification.action_label
        ))
        .css_classes(["flat", "minga-review-stop-pill"])
        .build();
    btn.set_cursor_from_name(Some("pointer"));
    btn.update_property(&[gtk::accessible::Property::Label(&format!(
        "{}, {}",
        verification.label, verification.action_label
    ))]);
    let sink = sink.clone();
    let window_id = review.window_id;
    let generation = review.generation;
    let offer = review.offer;
    let line = verification.line;
    let field_index = u16::try_from(verification.action_index).unwrap_or(u16::MAX);
    btn.connect_clicked(move |_| {
        sink.action(GuiAction::TaskReviewAction {
            window_id,
            generation,
            command: TaskReviewCommand::Press {
                offer,
                line,
                field_index,
            },
        });
    });
    row.append(&btn);
    row
}

fn build_kicker(data: &ReviewSummaryData) -> gtk::Box {
    let box_row = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::XS as i32)
        .valign(gtk::Align::Center)
        .build();

    if data.has_unavailable {
        let mark = gtk::Label::builder()
            .label("!")
            .single_line_mode(true)
            .css_classes(["minga-text-small", "minga-semibold", "minga-role-needs_you"])
            .build();
        mark.update_property(&[gtk::accessible::Property::Label("Review incomplete")]);
        box_row.append(&mark);
        let lbl = gtk::Label::builder()
            .label("Review incomplete")
            .single_line_mode(true)
            .css_classes(["minga-text-small", "minga-semibold", "minga-role-needs_you"])
            .build();
        box_row.append(&lbl);
    } else if data.verification_failed() {
        box_row.append(&build_state_mark(
            SpineState::Failed,
            metrics::spacing::MD as i32,
        ));
        let lbl = gtk::Label::builder()
            .label("Verification failed")
            .single_line_mode(true)
            .css_classes(["minga-text-small", "minga-semibold", "minga-role-failure"])
            .build();
        box_row.append(&lbl);
    } else if let Some(state) = data.state
        && state != SpineState::Done
    {
        box_row.append(&build_state_mark(state, metrics::spacing::MD as i32));
        let role_class = match state {
            SpineState::Working => "minga-role-minga",
            SpineState::NeedsYou => "minga-role-needs_you",
            SpineState::Waiting | SpineState::Stopped => "minga-role-waiting",
            SpineState::Failed => "minga-role-failure",
            SpineState::Done => "minga-role-done",
        };
        let lbl = gtk::Label::builder()
            .label(state.token().word)
            .single_line_mode(true)
            .css_classes(["minga-text-small", "minga-semibold", role_class])
            .build();
        box_row.append(&lbl);
    } else if data.all_settled() && data.state == Some(SpineState::Done) {
        let label = match data.celebration_word.as_deref() {
            Some(word) if !word.is_empty() => format!("{word} · All changes reviewed"),
            _ => "All changes reviewed".to_string(),
        };
        box_row.append(&build_checkmark_circle_icon());
        let lbl = gtk::Label::builder()
            .label(&label)
            .single_line_mode(true)
            .css_classes(["minga-text-small", "minga-semibold", "minga-role-done"])
            .build();
        box_row.append(&lbl);
    } else if data.all_settled() {
        let lbl = gtk::Label::builder()
            .label("Changes reviewed · Outcome unknown")
            .single_line_mode(true)
            .css_classes(["minga-text-small", "minga-semibold", "minga-muted"])
            .build();
        box_row.append(&lbl);
    } else if data.state == Some(SpineState::Done) {
        box_row.append(&build_checkmark_circle_icon());
        let lbl = gtk::Label::builder()
            .label("Completed task")
            .single_line_mode(true)
            .css_classes(["minga-text-small", "minga-semibold", "minga-role-done"])
            .build();
        box_row.append(&lbl);
    } else {
        let lbl = gtk::Label::builder()
            .label("Outcome unknown")
            .single_line_mode(true)
            .css_classes(["minga-text-small", "minga-semibold", "minga-muted"])
            .build();
        box_row.append(&lbl);
    }
    box_row
}

fn build_keycap(text: &str) -> gtk::Label {
    gtk::Label::builder()
        .label(text)
        .valign(gtk::Align::Center)
        .single_line_mode(true)
        .css_classes(["minga-review-key-glyph", "monospace"])
        .build()
}

fn build_header_check_square_icon() -> gtk::DrawingArea {
    let size = metrics::pane_header::ICON_SIZE_PX as i32;
    let area = gtk::DrawingArea::builder()
        .content_width(size)
        .content_height(size)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .css_classes(["minga-review-header-icon"])
        .build();
    area.set_draw_func(|widget, cr, w, h| {
        let rgba = widget.color();
        cr.set_source_rgba(
            f64::from(rgba.red()),
            f64::from(rgba.green()),
            f64::from(rgba.blue()),
            f64::from(rgba.alpha()),
        );
        let _ = cr.save();
        cr.scale(f64::from(w) / 14.0, f64::from(h) / 14.0);
        cr.set_line_width(1.3);
        cr.set_line_cap(cairo::LineCap::Round);
        cr.set_line_join(cairo::LineJoin::Round);

        // Rounded 11x11 square centered in 14x14 box
        let (x, y, side, r) = (1.5, 1.5, 11.0, 2.5);
        cr.new_sub_path();
        cr.arc(x + side - r, y + r, r, -std::f64::consts::FRAC_PI_2, 0.0);
        cr.arc(
            x + side - r,
            y + side - r,
            r,
            0.0,
            std::f64::consts::FRAC_PI_2,
        );
        cr.arc(
            x + r,
            y + side - r,
            r,
            std::f64::consts::FRAC_PI_2,
            std::f64::consts::PI,
        );
        cr.arc(
            x + r,
            y + r,
            r,
            std::f64::consts::PI,
            3.0 * std::f64::consts::FRAC_PI_2,
        );
        cr.close_path();
        let _ = cr.stroke();

        // Checkmark inside
        cr.move_to(4.2, 7.2);
        cr.line_to(6.2, 9.2);
        cr.line_to(9.8, 5.0);
        let _ = cr.stroke();
        let _ = cr.restore();
    });
    area
}

fn build_overflow_dots_icon() -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(14)
        .content_height(14)
        .valign(gtk::Align::Center)
        .halign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .css_classes(["minga-muted"])
        .build();
    area.set_draw_func(|widget, cr, w, h| {
        let rgba = widget.color();
        cr.set_source_rgba(
            f64::from(rgba.red()),
            f64::from(rgba.green()),
            f64::from(rgba.blue()),
            f64::from(rgba.alpha()),
        );
        let cy = f64::from(h) / 2.0;
        let cx = f64::from(w) / 2.0;
        let r = 1.25;
        for dx in [-4.0, 0.0, 4.0] {
            cr.arc(cx + dx, cy, r, 0.0, std::f64::consts::TAU);
            let _ = cr.fill();
        }
    });
    area
}

fn build_checkmark_circle_icon() -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(12)
        .content_height(12)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .css_classes(["minga-role-done"])
        .build();
    area.set_draw_func(|widget, cr, w, h| {
        let rgba = widget.color();
        cr.set_source_rgba(
            f64::from(rgba.red()),
            f64::from(rgba.green()),
            f64::from(rgba.blue()),
            f64::from(rgba.alpha()),
        );
        let _ = cr.save();
        cr.scale(f64::from(w) / 12.0, f64::from(h) / 12.0);
        cr.arc(6.0, 6.0, 5.0, 0.0, std::f64::consts::TAU);
        let _ = cr.fill();

        // Carve checkmark using destination-out so the card background shows crisply
        cr.set_operator(cairo::Operator::DestOut);
        cr.set_source_rgba(0.0, 0.0, 0.0, 1.0);
        cr.set_line_width(1.5);
        cr.set_line_cap(cairo::LineCap::Round);
        cr.set_line_join(cairo::LineJoin::Round);
        cr.move_to(3.4, 6.2);
        cr.line_to(5.2, 8.0);
        cr.line_to(8.6, 4.2);
        let _ = cr.stroke();
        let _ = cr.restore();
    });
    area
}

#[derive(Clone, Copy)]
enum SettledMark {
    Check,
    Cross,
    Minus,
}

fn settled_mark_for_file(review: &GuiTaskReview, node: &TaskReviewNode) -> SettledMark {
    let parent_section = review.nodes.iter().find(|n| n.id == node.parent_id);
    let section_text = parent_section
        .and_then(|s| {
            s.fields
                .iter()
                .find(|f| f.role == TaskReviewFieldRole::Section)
        })
        .map(|f| checked_text(&f.text).into_owned())
        .unwrap_or_default();
    if section_text.starts_with("Kept") {
        SettledMark::Check
    } else if section_text.starts_with("Rejected") {
        SettledMark::Cross
    } else {
        SettledMark::Minus
    }
}

fn build_settled_file_mark(kind: SettledMark) -> gtk::DrawingArea {
    let role_class = match kind {
        SettledMark::Check => "minga-role-done",
        SettledMark::Cross => "minga-role-failure",
        SettledMark::Minus => "minga-muted",
    };
    let area = gtk::DrawingArea::builder()
        .content_width(12)
        .content_height(12)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .css_classes([role_class])
        .build();
    area.set_draw_func(move |widget, cr, w, h| {
        let rgba = widget.color();
        let alpha = match kind {
            SettledMark::Cross => f64::from(rgba.alpha()) * 0.8,
            _ => f64::from(rgba.alpha()),
        };
        cr.set_source_rgba(
            f64::from(rgba.red()),
            f64::from(rgba.green()),
            f64::from(rgba.blue()),
            alpha,
        );
        let _ = cr.save();
        cr.scale(f64::from(w) / 12.0, f64::from(h) / 12.0);
        cr.set_line_width(1.5);
        cr.set_line_cap(cairo::LineCap::Round);
        cr.set_line_join(cairo::LineJoin::Round);
        match kind {
            SettledMark::Check => {
                cr.move_to(2.5, 6.2);
                cr.line_to(4.8, 8.6);
                cr.line_to(9.5, 3.6);
            }
            SettledMark::Cross => {
                cr.move_to(3.2, 3.2);
                cr.line_to(8.8, 8.8);
                cr.move_to(8.8, 3.2);
                cr.line_to(3.2, 8.8);
            }
            SettledMark::Minus => {
                cr.move_to(2.8, 6.0);
                cr.line_to(9.2, 6.0);
            }
        }
        let _ = cr.stroke();
        let _ = cr.restore();
    });
    area
}

fn build_pending_dot() -> gtk::DrawingArea {
    let size = metrics::task_review::PENDING_DOT_SIZE_PX as i32;
    let area = gtk::DrawingArea::builder()
        .content_width(size)
        .content_height(size)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .css_classes(["minga-review-pending-dot"])
        .build();
    area.set_draw_func(|widget, cr, w, h| {
        let rgba = widget.color();
        cr.set_source_rgba(
            f64::from(rgba.red()),
            f64::from(rgba.green()),
            f64::from(rgba.blue()),
            f64::from(rgba.alpha()),
        );
        let r = f64::from(w.min(h)) / 2.0;
        cr.arc(
            f64::from(w) / 2.0,
            f64::from(h) / 2.0,
            r,
            0.0,
            std::f64::consts::TAU,
        );
        let _ = cr.fill();
    });
    area
}

fn build_segmented_progress_bar(
    kept: usize,
    rejected: usize,
    total: usize,
    roles: RoleColors,
) -> gtk::DrawingArea {
    let h = metrics::task_review::PROGRESS_BAR_HEIGHT_PX as i32;
    let area = gtk::DrawingArea::builder()
        .content_height(h)
        .hexpand(true)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .build();
    area.set_draw_func(move |_widget, cr, width, height| {
        let w = f64::from(width);
        let h = f64::from(height);
        if w <= 0.0 || h <= 0.0 {
            return;
        }
        let r = h / 2.0;
        let _ = cr.save();

        // Clip to capsule
        cr.new_sub_path();
        cr.arc(
            w - r,
            r,
            r,
            -std::f64::consts::FRAC_PI_2,
            std::f64::consts::FRAC_PI_2,
        );
        cr.arc(
            r,
            r,
            r,
            std::f64::consts::FRAC_PI_2,
            3.0 * std::f64::consts::FRAC_PI_2,
        );
        cr.close_path();
        cr.clip();

        // Track fill
        let border = roles.get(ColorRole::Border);
        cr.set_source_rgba(
            f64::from(border.0) / 255.0,
            f64::from(border.1) / 255.0,
            f64::from(border.2) / 255.0,
            0.35,
        );
        cr.paint().ok();

        let safe_total = total.max(1) as f64;
        let min_seg = f64::from(metrics::spacing::HAIRLINE);
        let mut x = 0.0;
        if kept > 0 {
            let seg_w = (w * (kept as f64) / safe_total).max(min_seg);
            let done = roles.get(ColorRole::Done);
            cr.set_source_rgba(
                f64::from(done.0) / 255.0,
                f64::from(done.1) / 255.0,
                f64::from(done.2) / 255.0,
                1.0,
            );
            cr.rectangle(x, 0.0, seg_w, h);
            let _ = cr.fill();
            x += seg_w + f64::from(metrics::spacing::PIXEL);
        }
        if rejected > 0 && x < w {
            let seg_w = (w * (rejected as f64) / safe_total).max(min_seg).min(w - x);
            let fail = roles.get(ColorRole::Failure);
            cr.set_source_rgba(
                f64::from(fail.0) / 255.0,
                f64::from(fail.1) / 255.0,
                f64::from(fail.2) / 255.0,
                0.75,
            );
            cr.rectangle(x, 0.0, seg_w, h);
            let _ = cr.fill();
        }
        let _ = cr.restore();
    });
    area
}

fn section_file_count_label(review: &GuiTaskReview, node: &TaskReviewNode) -> Option<String> {
    let count = review
        .nodes
        .iter()
        .filter(|n| n.parent_id == node.id && n.kind == TaskReviewNodeKind::File)
        .count();
    if count > 0 {
        return Some(if count == 1 {
            "1 file".to_string()
        } else {
            format!("{count} files")
        });
    }
    node.fields
        .iter()
        .find(|f| f.role == TaskReviewFieldRole::Meta)
        .and_then(|f| {
            let trimmed = checked_text(&f.text).replace(" / ", "");
            let trimmed = trimmed.trim();
            (!trimmed.is_empty()).then(|| trimmed.to_string())
        })
}

struct HighlightContext<'a> {
    body_row: &'a BodyRow<'a>,
    focused: bool,
    selected_line: Option<u32>,
    cursor_viewport_row: Option<usize>,
    source: Option<&'a ModelSource>,
    window: Option<&'a Window>,
    roles: &'a RoleColors,
}

fn build_field_highlights(
    field: &TaskReviewField,
    field_text: &str,
    stripped_bytes: usize,
    ctx: &HighlightContext<'_>,
) -> Option<pango::AttrList> {
    let f_start = (field.first_byte as usize).saturating_add(stripped_bytes);
    let f_end = field.last_byte as usize;
    if f_end <= f_start {
        return None;
    }

    let cols = RowColumns::new(&ctx.body_row.logical_text);
    let len = ctx.body_row.logical_text.len();
    let vrow = ctx.body_row.viewport_row;
    let attrs = pango::AttrList::new();
    let mut any = false;

    let mut add_col_range = |start_col: u32, end_col: u32, color: Rgb| {
        if end_col <= start_col {
            return;
        }
        let b_start = cols.byte_at_col(start_col, len).max(f_start);
        let b_end = cols.byte_at_col(end_col, len).min(f_end);
        if b_end <= b_start {
            return;
        }
        let local_start = b_start - f_start;
        let local_end = b_end - f_start;
        if local_end > field_text.len()
            || !field_text.is_char_boundary(local_start)
            || !field_text.is_char_boundary(local_end)
        {
            return;
        }
        let mut attr = pango::AttrColor::new_background(
            u16::from(color.0) * 257,
            u16::from(color.1) * 257,
            u16::from(color.2) * 257,
        );
        attr.set_start_index(local_start as u32);
        attr.set_end_index(local_end as u32);
        attrs.insert(attr);
        any = true;
    };

    let surface_bg = ctx.roles.get(ColorRole::Surface);
    if let Some(win) = ctx.window {
        for m in win.search_matches() {
            if usize::from(m.row) == vrow {
                let amount = if m.is_current != 0 { 0.45 } else { 0.25 };
                add_col_range(
                    u32::from(m.start_col),
                    u32::from(m.end_col),
                    crate::editor::theme::mix(
                        surface_bg,
                        ctx.roles.get(ColorRole::NeedsYou),
                        amount,
                    ),
                );
            }
        }
    }

    if let Some(src) = ctx.source
        && let Some(sel) = src.selection()
    {
        let presented_row = src.top_row() + vrow;
        let min_r = sel.start_row.min(sel.end_row);
        let max_r = sel.start_row.max(sel.end_row);
        if (min_r..=max_r).contains(&presented_row) {
            let all_cols = cols.width();
            let (s_col, e_col) = match sel.kind {
                SelectionKind::Line => (0, all_cols),
                SelectionKind::Block => (
                    u32::from(sel.start_col.min(sel.end_col)),
                    u32::from(sel.start_col.max(sel.end_col)) + 1,
                ),
                SelectionKind::Char => {
                    let s = if presented_row > sel.start_row {
                        0
                    } else {
                        u32::from(sel.start_col)
                    };
                    let e = if presented_row < sel.end_row {
                        all_cols
                    } else {
                        u32::from(sel.end_col) + 1
                    };
                    (s, e)
                }
            };
            add_col_range(s_col, e_col, ctx.roles.get(ColorRole::MingaShade));
        }
    }

    if ctx.focused
        && ctx.cursor_viewport_row == Some(vrow)
        && let Some(src) = ctx.source
        && let Some(caret) = src.caret()
        && (ctx.selected_line != Some(ctx.body_row.node.line) || caret.col > 0)
    {
        let col = u32::from(caret.col);
        add_col_range(
            col,
            col + 1,
            crate::editor::theme::mix(surface_bg, ctx.roles.get(ColorRole::Focus), 0.35),
        );
    }

    any.then_some(attrs)
}

fn clear_box(container: &gtk::Box) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use minga_wire::generated::messages::{GuiWindowContentScrollPresentation, TaskReviewFold};
    use minga_wire::outbound::{Outbound, ScrollBatch, ScrollDirection};

    /// The Review wheel echoes the committed content epoch and authority, so the BEAM accepts it once the Review buffer has a committed epoch.
    #[test]
    fn review_wheel_stamps_the_committed_epoch_and_authority() {
        let mut neutral = minga_reference::bugs::text_window(
            4,
            17,
            minga_reference::state::StoreMode::Resident,
            &["a", "b", "c"],
        );
        neutral.scroll_presentation = Some(GuiWindowContentScrollPresentation {
            window_id: 4,
            visible_end_line: 3,
            overscan_end_line: 3,
            layout_generation: 1,
            content_epoch: 17,
            authoritative_scroll_seq: 5,
            fold_generation: 3,
            buffer_sequence: 9,
            ..GuiWindowContentScrollPresentation::default()
        });
        let model = crate::shell::testing::committed(&neutral);
        let window = model.committed().window(4).unwrap();

        let mut st = ViewState {
            review: Some(Arc::new(GuiTaskReview {
                window_id: 4,
                generation: 1,
                ..GuiTaskReview::default()
            })),
            scroll_fences: CommittedScrollFences::of(window),
            ..ViewState::default()
        };
        let (window_id, rows, fences) = review_wheel(&mut st, 1.0).unwrap().unwrap();

        let sent = Rc::new(RefCell::new(Vec::new()));
        let log = Rc::clone(&sent);
        let sink = IntentSink::new(move |m| {
            log.borrow_mut().push(m.clone());
            true
        });
        assert!(sink.scroll(window_id, rows, fences));
        assert_eq!(
            sent.borrow().as_slice(),
            &[Outbound::ScrollBatch(ScrollBatch {
                window_id: 4,
                flags: 0,
                delta_rows: 3,
                direction: ScrollDirection::Down,
                seq: 1,
                anchor_line: 0,
                anchor_offset: 0,
                buffer_sequence: 9,
                authoritative_scroll_seq: 5,
                fold_generation: 3,
                content_epoch: 17,
            })]
        );
    }

    /// Without a scroll presentation the wheel still names the window's committed content epoch, and with no review open it passes the event on.
    #[test]
    fn review_wheel_falls_back_to_the_window_epoch_and_ignores_a_closed_review() {
        let neutral = minga_reference::bugs::text_window(
            4,
            23,
            minga_reference::state::StoreMode::Resident,
            &["a"],
        );
        let model = crate::shell::testing::committed(&neutral);
        let fences = CommittedScrollFences::of(model.committed().window(4).unwrap());
        assert_eq!(fences.content_epoch, 23);

        let mut closed = ViewState::default();
        assert_eq!(review_wheel(&mut closed, 1.0), None);
    }

    #[test]
    fn compute_fit_reserves_header_and_horizontal_insets() {
        assert_eq!(compute_fit(272, 140, 2, 8.0), (30, 3));
        assert_eq!(compute_fit(272, 139, 2, 8.0), (30, 2));
        assert_eq!(compute_fit_pinned(272, 260, 176, 8.0), (30, 3));
        assert_eq!(compute_fit_pinned(20, 20, 176, 8.0), (0, 0));
    }

    #[test]
    fn review_summary_data_parses_active_settled_and_state_prefix() {
        let task_node = TaskReviewNode {
            id: b"task".to_vec(),
            parent_id: vec![],
            kind: TaskReviewNodeKind::Task,
            line: CHROME_FIRST + 3,
            flags: 0,
            fields: vec![
                TaskReviewField {
                    role: TaskReviewFieldRole::State,
                    state: 6, // Done
                    action: 0,
                    first_byte: 0,
                    last_byte: 2,
                    text: b"\xE2\x97\x8F ".to_vec(),
                },
                TaskReviewField {
                    role: TaskReviewFieldRole::Title,
                    state: 0,
                    action: 0,
                    first_byte: 2,
                    last_byte: 15,
                    text: b"Fix rate limit".to_vec(),
                },
                TaskReviewField {
                    role: TaskReviewFieldRole::Done,
                    state: 0,
                    action: 0,
                    first_byte: 15,
                    last_byte: 21,
                    text: b"Passt.".to_vec(),
                },
            ],
        };
        let summary_node = TaskReviewNode {
            id: b"summary".to_vec(),
            parent_id: b"task".to_vec(),
            kind: TaskReviewNodeKind::Summary,
            line: CHROME_FIRST + 4,
            flags: 0,
            fields: vec![
                TaskReviewField {
                    role: TaskReviewFieldRole::Meta,
                    state: 0,
                    action: 0,
                    first_byte: 0,
                    last_byte: 0,
                    text: b"  Done 3 min ago \xC2\xB7 2 files".to_vec(),
                },
                TaskReviewField {
                    role: TaskReviewFieldRole::Addition,
                    state: 0,
                    action: 0,
                    first_byte: 0,
                    last_byte: 0,
                    text: b"+40".to_vec(),
                },
                TaskReviewField {
                    role: TaskReviewFieldRole::Removal,
                    state: 0,
                    action: 0,
                    first_byte: 0,
                    last_byte: 0,
                    text: b" \xE2\x88\x9212".to_vec(),
                },
                TaskReviewField {
                    role: TaskReviewFieldRole::Meta,
                    state: 0,
                    action: 0,
                    first_byte: 0,
                    last_byte: 0,
                    text: b" \xC2\xB7 3 of 4 changes kept".to_vec(),
                },
                TaskReviewField {
                    role: TaskReviewFieldRole::Meta,
                    state: 0,
                    action: 0,
                    first_byte: 0,
                    last_byte: 0,
                    text: b" \xC2\xB7 1 rejected".to_vec(),
                },
            ],
        };
        let data =
            ReviewSummaryData::from_nodes(Some(&task_node), Some(&summary_node)).expect("summary");
        assert_eq!(data.state, Some(SpineState::Done));
        assert_eq!(data.title, "Fix rate limit");
        assert_eq!(data.celebration_word.as_deref(), Some("Passt."));
        assert_eq!(data.meta_summary, "3 min ago \u{00B7} 2 files");
        assert_eq!(data.added_text.as_deref(), Some("+40"));
        assert_eq!(data.removed_text.as_deref(), Some("\u{2212}12"));
        assert_eq!((data.kept, data.rejected, data.total), (3, 1, 4));
        assert_eq!(data.decided(), 4);
        assert_eq!(data.pending_count(), 0);
        assert!(data.all_settled());
        assert!(ReviewSummaryData::from_nodes(None, None).is_none());
    }

    #[test]
    fn group_body_rows_groups_contiguous_diff_rows_only() {
        let file_node = TaskReviewNode {
            id: b"f".to_vec(),
            parent_id: vec![],
            kind: TaskReviewNodeKind::File,
            line: 0,
            flags: FLAG_EXPANDABLE | FLAG_NEW_FILE,
            fields: vec![],
        };
        let diff_a = TaskReviewNode {
            id: b"da".to_vec(),
            parent_id: vec![],
            kind: TaskReviewNodeKind::Diff,
            line: 1,
            flags: 0,
            fields: vec![],
        };
        let diff_b = TaskReviewNode {
            id: b"db".to_vec(),
            parent_id: vec![],
            kind: TaskReviewNodeKind::Diff,
            line: 2,
            flags: 0,
            fields: vec![],
        };
        let change_node = TaskReviewNode {
            id: b"c".to_vec(),
            parent_id: vec![],
            kind: TaskReviewNodeKind::Change,
            line: 3,
            flags: 0,
            fields: vec![],
        };
        assert!(is_new_file(&file_node));
        assert!(is_expandable(&file_node));
        let rows = vec![
            BodyRow {
                node: &file_node,
                logical_text: String::new(),
                viewport_row: 0,
            },
            BodyRow {
                node: &diff_a,
                logical_text: String::new(),
                viewport_row: 1,
            },
            BodyRow {
                node: &diff_b,
                logical_text: String::new(),
                viewport_row: 2,
            },
            BodyRow {
                node: &change_node,
                logical_text: String::new(),
                viewport_row: 3,
            },
        ];
        let segments = group_body_rows(&rows);
        assert_eq!(segments.len(), 3);
        assert!(matches!(segments[0], BodySegment::Row(_)));
        assert!(matches!(segments[1], BodySegment::DiffBlock(slice) if slice.len() == 2));
        assert!(matches!(segments[2], BodySegment::Row(_)));
    }

    #[test]
    fn compute_pane_rect_projects_split_and_reaches_surface_edge() {
        let metrics = CellMetrics {
            cell_w: 8.0,
            cell_h: 18.0,
            pitch: 19.2,
            baseline: 14.0,
            underline_y: 16.0,
            underline_thickness: 1.0,
            strike_y: 10.0,
            strike_thickness: 1.0,
        };
        let grid = GridSize {
            rows: 33,
            cols: 150,
        };
        let sidebar = Rect {
            row: 0,
            col: 0,
            width: 60,
            height: 33,
        };
        let (x, y, w, h, edge) = compute_pane_rect(Some(&sidebar), metrics, grid, 1200, 640);
        assert_eq!((x, y, w, h, edge), (0, 0, 480, 640, SplitEdge::Right));

        let bottom = Rect {
            row: 23,
            col: 0,
            width: 150,
            height: 10,
        };
        let (bx, by, bw, bh, bedge) = compute_pane_rect(Some(&bottom), metrics, grid, 1200, 640);
        assert_eq!(
            (bx, by, bw, bh, bedge),
            (0, 442, 1200, 198, SplitEdge::None)
        );
    }

    #[test]
    fn field_availability_honors_offer_and_selection_visibility() {
        let requires_sel = TaskReviewField {
            role: TaskReviewFieldRole::KeepKey,
            state: 0,
            action: ACTION_REQUIRES_SELECTION,
            first_byte: 0,
            last_byte: 1,
            text: b"y".to_vec(),
        };
        assert!(!field_available(&requires_sel, 0, true));
        assert!(!field_available(&requires_sel, 10, false));
        assert!(field_available(&requires_sel, 10, true));

        let keep_all = TaskReviewField {
            role: TaskReviewFieldRole::Key,
            state: 0,
            action: ACTION_COMMAND,
            first_byte: 0,
            last_byte: 1,
            text: b"Y".to_vec(),
        };
        assert!(!field_available(&keep_all, 0, false));
        assert!(field_available(&keep_all, 10, false));

        let close = TaskReviewField {
            role: TaskReviewFieldRole::Key,
            state: 0,
            action: ACTION_COMMAND,
            first_byte: 0,
            last_byte: 1,
            text: b"q".to_vec(),
        };
        assert!(field_available(&close, 0, false));
    }

    #[test]
    fn review_decision_for_key_maps_y_n_and_shift_y_only() {
        assert_eq!(
            review_decision_for_key('y', 0),
            Some(TaskReviewDecision::Keep)
        );
        assert_eq!(
            review_decision_for_key('n', 0),
            Some(TaskReviewDecision::Reject)
        );
        assert_eq!(
            review_decision_for_key('Y', 0x01),
            Some(TaskReviewDecision::KeepAll)
        );
        assert_eq!(review_decision_for_key('y', 0x02), None);
        assert_eq!(review_decision_for_key('q', 0), None);
    }

    #[test]
    fn fallback_body_rows_hides_closed_file_children() {
        let review = GuiTaskReview {
            window_id: 7,
            generation: 1,
            offer: 101,
            selected_line: 3,
            closed_groups: vec![TaskReviewFold { line: 0 }],
            replace_nodes: 1,
            nodes: vec![
                TaskReviewNode {
                    id: b"file:a".to_vec(),
                    parent_id: b"sec".to_vec(),
                    kind: TaskReviewNodeKind::File,
                    line: 0,
                    flags: FLAG_EXPANDABLE,
                    fields: vec![],
                },
                TaskReviewNode {
                    id: b"change:1".to_vec(),
                    parent_id: b"file:a".to_vec(),
                    kind: TaskReviewNodeKind::Change,
                    line: 1,
                    flags: 0,
                    fields: vec![],
                },
                TaskReviewNode {
                    id: b"diff:1".to_vec(),
                    parent_id: b"change:1".to_vec(),
                    kind: TaskReviewNodeKind::Diff,
                    line: 2,
                    flags: 0,
                    fields: vec![],
                },
                TaskReviewNode {
                    id: b"file:b".to_vec(),
                    parent_id: b"sec".to_vec(),
                    kind: TaskReviewNodeKind::File,
                    line: 3,
                    flags: FLAG_EXPANDABLE,
                    fields: vec![],
                },
            ],
        };
        let (rows, _) = resolve_body_rows(&review, None, &HashSet::from([0]), 10);
        let lines: Vec<u32> = rows.iter().map(|r| r.node.line).collect();
        assert_eq!(lines, vec![0, 3]);
    }

    #[test]
    fn outcome_stripped_prefix_keeps_search_highlight_aligned() {
        let mut neutral = minga_reference::bugs::text_window(
            1,
            1,
            minga_reference::state::StoreMode::Windowed,
            &["  Kept 3 · Rejected 1"],
        );
        neutral.search_matches = vec![minga_wire::generated::messages::SearchMatch {
            row: 0,
            start_col: 2,
            end_col: 6,
            is_current: 0,
        }];
        let frame = minga_reference::frame::Frame::committed(
            1,
            1,
            0,
            vec![
                minga_reference::build::theme(1),
                minga_reference::generate::full_window(&neutral),
            ],
        );
        let minga_reference::FrameEnd::Commit(commit) = frame.end() else {
            panic!("not committed: {:?}", frame.end());
        };
        let mut model = minga_model::Model::new();
        let _ = model.apply(&minga_model::Frame {
            begin: frame.begin(),
            commands: frame.commands(),
            end: minga_model::FrameEnd::Commit(commit),
        });
        let win = model.committed().window(1).expect("committed window");

        let field = TaskReviewField {
            role: TaskReviewFieldRole::Addition,
            action: 0,
            state: 0,
            first_byte: 0,
            last_byte: 8,
            text: b"  Kept 3".to_vec(),
        };
        let outcome_node = TaskReviewNode {
            id: b"outcome:tally".to_vec(),
            parent_id: vec![],
            kind: TaskReviewNodeKind::Outcome,
            line: 0,
            flags: 0,
            fields: vec![field.clone()],
        };
        let body_row = BodyRow {
            node: &outcome_node,
            viewport_row: 0,
            logical_text: "  Kept 3 · Rejected 1".to_string(),
        };
        let roles = RoleColors::default();
        let ctx = HighlightContext {
            body_row: &body_row,
            focused: true,
            selected_line: None,
            cursor_viewport_row: None,
            source: None,
            window: Some(win),
            roles: &roles,
        };

        let attrs = build_field_highlights(&field, "Kept 3", 2, &ctx)
            .expect("search highlight attributes should exist");
        let mut ranges = Vec::new();
        for slice in attrs.iterator() {
            for attr in slice {
                if attr.type_() == pango::AttrType::Background {
                    ranges.push((attr.start_index(), attr.end_index()));
                }
            }
        }
        assert_eq!(ranges, vec![(0, 4)]);
    }

    fn window_from_neutral(neutral: &minga_reference::state::Window) -> Window {
        let model = crate::shell::testing::committed(neutral);
        model.committed().window(neutral.window_id).unwrap().clone()
    }

    #[test]
    fn last_presented_matches_unchanged_inputs_and_ignores_scroll_ack_only() {
        let mut neutral = minga_reference::bugs::text_window(
            7,
            1,
            minga_reference::state::StoreMode::Resident,
            &["alpha", "beta"],
        );
        neutral.scroll_presentation = Some(GuiWindowContentScrollPresentation {
            window_id: 7,
            visible_end_line: 2,
            overscan_end_line: 2,
            content_epoch: 1,
            layout_generation: 1,
            scroll_ack: 10,
            authoritative_scroll_seq: 2,
            fold_generation: 1,
            buffer_sequence: 5,
            ..GuiWindowContentScrollPresentation::default()
        });
        let mut model = crate::shell::testing::committed(&neutral);
        let win = model.committed().window(7).unwrap().clone();
        let review = Arc::new(GuiTaskReview {
            window_id: 7,
            generation: 1,
            offer: 42,
            selected_line: 0,
            closed_groups: vec![],
            replace_nodes: 1,
            nodes: vec![],
        });
        let roles = RoleColors::default();
        let last = LastPresented {
            review: Arc::clone(&review),
            window: Some(win.clone()),
            focused: true,
            roles: roles.clone(),
            pane_w: 480,
            alloc: (480, 640),
            column_width_bits: 8.0_f64.to_bits(),
        };

        assert!(last.matches(
            &review,
            Some(&win),
            true,
            &roles,
            480,
            (480, 640),
            8.0_f64.to_bits()
        ));

        // Same Arc with scroll_ack-only advance via rows_delta keeps cached presentation valid.
        let mut ack_only_scroll = neutral.scroll_presentation.clone().unwrap();
        ack_only_scroll.scroll_ack = 99;
        let delta_header = minga_wire::generated::messages::GuiWindowRowsDeltaHeader {
            window_id: 7,
            content_epoch: 1,
            flags: 0,
            cursor_row: 0,
            cursor_col: 0,
            cursor_shape: 0,
            scroll_left: 0,
        };
        let empty_splices = minga_reference::build::SpliceList {
            base_row_count: 2,
            result_row_count: 2,
            splices: vec![],
        };
        let sections = minga_reference::build::Sections {
            scroll_presentation: Some(ack_only_scroll),
            ..minga_reference::build::Sections::default()
        };
        let frame_ack = minga_reference::frame::Frame::committed(
            1,
            2,
            1,
            vec![minga_reference::build::rows_delta(
                Some(&delta_header),
                None,
                Some(&empty_splices),
                &sections,
            )],
        );
        let minga_reference::FrameEnd::Commit(c2) = frame_ack.end() else {
            panic!("not committed");
        };
        let status = model.apply(&minga_model::Frame {
            begin: frame_ack.begin(),
            commands: frame_ack.commands(),
            end: minga_model::FrameEnd::Commit(c2),
        });
        assert!(
            matches!(status, Some(minga_model::Status::Applied(_))),
            "{status:?}"
        );
        let ack_win = model.committed().window(7).unwrap();
        assert!(last.matches(
            &review,
            Some(ack_win),
            true,
            &roles,
            480,
            (480, 640),
            8.0_f64.to_bits()
        ));
    }

    #[test]
    fn last_presented_invalidates_on_each_tracked_input_change() {
        let mut neutral = minga_reference::bugs::text_window(
            7,
            1,
            minga_reference::state::StoreMode::Resident,
            &["alpha", "beta"],
        );
        neutral.scroll_presentation = Some(GuiWindowContentScrollPresentation {
            window_id: 7,
            visible_end_line: 2,
            overscan_end_line: 2,
            content_epoch: 1,
            layout_generation: 1,
            authoritative_scroll_seq: 2,
            fold_generation: 1,
            buffer_sequence: 5,
            ..GuiWindowContentScrollPresentation::default()
        });
        let win = window_from_neutral(&neutral);
        let review = Arc::new(GuiTaskReview {
            window_id: 7,
            generation: 1,
            offer: 42,
            selected_line: 0,
            closed_groups: vec![],
            replace_nodes: 1,
            nodes: vec![],
        });
        let roles = RoleColors::default();
        let last = LastPresented {
            review: Arc::clone(&review),
            window: Some(win.clone()),
            focused: true,
            roles: roles.clone(),
            pane_w: 480,
            alloc: (480, 640),
            column_width_bits: 8.0_f64.to_bits(),
        };

        // Different Arc pointer (even identical contents, or new selection/closed_groups/nodes).
        let cloned_review = Arc::new((*review).clone());
        assert!(!last.matches(
            &cloned_review,
            Some(&win),
            true,
            &roles,
            480,
            (480, 640),
            8.0_f64.to_bits()
        ));
        let folded_review = Arc::new(GuiTaskReview {
            closed_groups: vec![TaskReviewFold { line: 0 }],
            ..(*review).clone()
        });
        assert!(!last.matches(
            &folded_review,
            Some(&win),
            true,
            &roles,
            480,
            (480, 640),
            8.0_f64.to_bits()
        ));

        // Focus, roles, pane_w, alloc, column_width.
        assert!(!last.matches(
            &review,
            Some(&win),
            false,
            &roles,
            480,
            (480, 640),
            8.0_f64.to_bits()
        ));
        let other_roles = RoleColors::from_fn(|role| {
            let c = roles.get(role);
            if role == ColorRole::Surface {
                Rgb(c.0.wrapping_add(1), c.1, c.2)
            } else {
                c
            }
        });
        assert!(!last.matches(
            &review,
            Some(&win),
            true,
            &other_roles,
            480,
            (480, 640),
            8.0_f64.to_bits()
        ));
        assert!(!last.matches(
            &review,
            Some(&win),
            true,
            &roles,
            520,
            (480, 640),
            8.0_f64.to_bits()
        ));
        assert!(!last.matches(
            &review,
            Some(&win),
            true,
            &roles,
            480,
            (480, 700),
            8.0_f64.to_bits()
        ));
        assert!(!last.matches(
            &review,
            Some(&win),
            true,
            &roles,
            480,
            (480, 640),
            9.0_f64.to_bits()
        ));

        // Missing window.
        assert!(!last.matches(
            &review,
            None,
            true,
            &roles,
            480,
            (480, 640),
            8.0_f64.to_bits()
        ));

        // Changed window content/rows (new store).
        let mut changed_rows = neutral.clone();
        changed_rows.rows[0].text = b"alpha-edited".to_vec();
        let changed_win = window_from_neutral(&changed_rows);
        assert!(!last.matches(
            &review,
            Some(&changed_win),
            true,
            &roles,
            480,
            (480, 640),
            8.0_f64.to_bits()
        ));

        // Changed caret / scroll / content epoch.
        let mut moved_cursor = neutral.clone();
        moved_cursor.cursor.row = 1;
        assert!(!same_window_snapshot(
            Some(&win),
            Some(&window_from_neutral(&moved_cursor))
        ));

        let mut scrolled = neutral.clone();
        scrolled.scroll_presentation.as_mut().unwrap().anchor_top = 1;
        assert!(!same_window_snapshot(
            Some(&win),
            Some(&window_from_neutral(&scrolled))
        ));

        let mut next_epoch = neutral.clone();
        next_epoch.content_epoch = 2;
        next_epoch
            .scroll_presentation
            .as_mut()
            .unwrap()
            .content_epoch = 2;
        assert!(!same_window_snapshot(
            Some(&win),
            Some(&window_from_neutral(&next_epoch))
        ));
    }

    #[test]
    fn guided_review_tour_groups_hunks_parses_stop_and_splits_xcode_breadcrumbs() {
        assert_eq!(
            split_breadcrumb_path("lib/minga_editor/agent/task_review.ex"),
            (
                vec![
                    "lib".to_string(),
                    "minga_editor".to_string(),
                    "agent".to_string()
                ],
                "task_review.ex".to_string()
            )
        );
        assert_eq!(
            split_breadcrumb_path("feat-tour:lib/foo.ex"),
            (
                vec!["feat-tour".to_string(), "lib".to_string()],
                "foo.ex".to_string()
            )
        );

        let summary_node = TaskReviewNode {
            id: b"summary".to_vec(),
            parent_id: b"task".to_vec(),
            kind: TaskReviewNodeKind::Summary,
            line: CHROME_FIRST + 3,
            flags: 0,
            fields: vec![
                TaskReviewField {
                    role: TaskReviewFieldRole::Current,
                    state: 0,
                    action: ACTION_COMMAND,
                    first_byte: 0,
                    last_byte: 11,
                    text: b"Stop 1 of 3".to_vec(),
                },
                TaskReviewField {
                    role: TaskReviewFieldRole::Meta,
                    state: 0,
                    action: 0,
                    first_byte: 11,
                    last_byte: 22,
                    text: " · 3 files".as_bytes().to_vec(),
                },
                TaskReviewField {
                    role: TaskReviewFieldRole::Meta,
                    state: 0,
                    action: 0,
                    first_byte: 22,
                    last_byte: 44,
                    text: " · 1 of 4 changes kept".as_bytes().to_vec(),
                },
            ],
        };
        let summary = ReviewSummaryData::from_nodes(None, Some(&summary_node)).unwrap();
        assert_eq!(
            summary.stop_field,
            Some((CHROME_FIRST + 3, 0, "Stop 1 of 3".to_string()))
        );
        assert_eq!(summary.meta_summary, "3 files");
        assert_eq!((summary.kept, summary.total), (1, 4));

        let actions_node = TaskReviewNode {
            id: b"actions".to_vec(),
            parent_id: b"header".to_vec(),
            kind: TaskReviewNodeKind::Actions,
            line: CHROME_FIRST + 1,
            flags: 0,
            fields: vec![
                TaskReviewField {
                    role: TaskReviewFieldRole::KeepKey,
                    state: 0,
                    action: ACTION_REQUIRES_SELECTION,
                    first_byte: 0,
                    last_byte: 1,
                    text: b"y".to_vec(),
                },
                TaskReviewField {
                    role: TaskReviewFieldRole::PrimaryAction,
                    state: 0,
                    action: ACTION_REQUIRES_SELECTION,
                    first_byte: 1,
                    last_byte: 6,
                    text: b" Keep".to_vec(),
                },
                TaskReviewField {
                    role: TaskReviewFieldRole::RejectKey,
                    state: 0,
                    action: ACTION_REQUIRES_SELECTION,
                    first_byte: 6,
                    last_byte: 7,
                    text: b"n".to_vec(),
                },
                TaskReviewField {
                    role: TaskReviewFieldRole::PrimaryAction,
                    state: 0,
                    action: ACTION_REQUIRES_SELECTION,
                    first_byte: 7,
                    last_byte: 14,
                    text: b" Reject".to_vec(),
                },
                TaskReviewField {
                    role: TaskReviewFieldRole::Key,
                    state: 0,
                    action: ACTION_COMMAND,
                    first_byte: 14,
                    last_byte: 15,
                    text: b"s".to_vec(),
                },
                TaskReviewField {
                    role: TaskReviewFieldRole::Action,
                    state: 0,
                    action: ACTION_COMMAND,
                    first_byte: 15,
                    last_byte: 20,
                    text: b" Skip".to_vec(),
                },
                TaskReviewField {
                    role: TaskReviewFieldRole::Key,
                    state: 0,
                    action: ACTION_COMMAND,
                    first_byte: 20,
                    last_byte: 21,
                    text: b"Y".to_vec(),
                },
                TaskReviewField {
                    role: TaskReviewFieldRole::Action,
                    state: 0,
                    action: ACTION_COMMAND,
                    first_byte: 21,
                    last_byte: 30,
                    text: b" Keep all".to_vec(),
                },
                TaskReviewField {
                    role: TaskReviewFieldRole::Key,
                    state: 0,
                    action: ACTION_COMMAND,
                    first_byte: 30,
                    last_byte: 33,
                    text: b"] F".to_vec(),
                },
                TaskReviewField {
                    role: TaskReviewFieldRole::Action,
                    state: 0,
                    action: ACTION_COMMAND,
                    first_byte: 33,
                    last_byte: 39,
                    text: b" Files".to_vec(),
                },
            ],
        };
        let pills = resolve_decision_actions(&[&actions_node]);
        let keys: Vec<&str> = pills.iter().map(|p| p.key).collect();
        assert_eq!(keys, vec!["y", "n", "s", "Y", "] F"]);

        let file_node = TaskReviewNode {
            id: b"file:a".to_vec(),
            parent_id: b"unreviewed".to_vec(),
            kind: TaskReviewNodeKind::File,
            line: 0,
            flags: 0,
            fields: vec![],
        };
        let hunk1 = TaskReviewNode {
            id: b"change:1".to_vec(),
            parent_id: b"file:a".to_vec(),
            kind: TaskReviewNodeKind::Change,
            line: 1,
            flags: 0,
            fields: vec![TaskReviewField {
                role: TaskReviewFieldRole::Hunk,
                state: 0,
                action: 1,
                first_byte: 0,
                last_byte: 16,
                text: b"@@ -1,1 +1,1 @@".to_vec(),
            }],
        };
        let diff1 = TaskReviewNode {
            id: b"diff:1".to_vec(),
            parent_id: b"change:1".to_vec(),
            kind: TaskReviewNodeKind::Diff,
            line: 2,
            flags: 0,
            fields: vec![],
        };
        let hunk2 = TaskReviewNode {
            id: b"change:2".to_vec(),
            parent_id: b"file:a".to_vec(),
            kind: TaskReviewNodeKind::Change,
            line: 3,
            flags: 0,
            fields: vec![TaskReviewField {
                role: TaskReviewFieldRole::Hunk,
                state: 0,
                action: 1,
                first_byte: 0,
                last_byte: 18,
                text: b"@@ -20,1 +20,1 @@".to_vec(),
            }],
        };
        let rows = vec![
            BodyRow {
                node: &file_node,
                logical_text: String::new(),
                viewport_row: 0,
            },
            BodyRow {
                node: &hunk1,
                logical_text: String::new(),
                viewport_row: 1,
            },
            BodyRow {
                node: &diff1,
                logical_text: String::new(),
                viewport_row: 2,
            },
            BodyRow {
                node: &hunk2,
                logical_text: String::new(),
                viewport_row: 3,
            },
        ];
        let segments = group_body_rows(&rows);
        assert_eq!(segments.len(), 2);
        assert!(matches!(segments[0], BodySegment::Row(_)));
        match &segments[1] {
            BodySegment::TourDiffBlock(sections) => {
                assert_eq!(sections.len(), 2);
                assert_eq!(sections[0].diff_rows.len(), 1);
                assert_eq!(sections[1].diff_rows.len(), 0);
            }
            _ => panic!("expected TourDiffBlock grouping consecutive hunks"),
        }
    }

    #[test]
    fn summary_data_tracks_verification_and_unavailable_truth() {
        let task_unknown = TaskReviewNode {
            id: b"t".to_vec(),
            parent_id: vec![],
            kind: TaskReviewNodeKind::Task,
            line: CHROME_FIRST + 2,
            flags: 0,
            fields: vec![TaskReviewField {
                role: TaskReviewFieldRole::Title,
                state: 0,
                action: 0,
                first_byte: 0,
                last_byte: 7,
                text: b"Fix bug".to_vec(),
            }],
        };
        let summary_node = TaskReviewNode {
            id: b"s".to_vec(),
            parent_id: b"t".to_vec(),
            kind: TaskReviewNodeKind::Summary,
            line: CHROME_FIRST + 3,
            flags: 0,
            fields: vec![TaskReviewField {
                role: TaskReviewFieldRole::Meta,
                state: 0,
                action: 0,
                first_byte: 0,
                last_byte: 22,
                text: " · 2 of 2 changes kept".as_bytes().to_vec(),
            }],
        };
        let verification_failed = TaskReviewNode {
            id: b"v".to_vec(),
            parent_id: b"t".to_vec(),
            kind: TaskReviewNodeKind::Summary,
            line: CHROME_FIRST + 4,
            flags: 0,
            fields: vec![
                TaskReviewField {
                    role: TaskReviewFieldRole::State,
                    state: 5,
                    action: 0,
                    first_byte: 0,
                    last_byte: 2,
                    text: b"! ".to_vec(),
                },
                TaskReviewField {
                    role: TaskReviewFieldRole::Current,
                    state: 0,
                    action: 0,
                    first_byte: 2,
                    last_byte: 31,
                    text: "Verification failed · exit 1".as_bytes().to_vec(),
                },
                TaskReviewField {
                    role: TaskReviewFieldRole::Meta,
                    state: 0,
                    action: 0,
                    first_byte: 31,
                    last_byte: 42,
                    text: " · mix test".as_bytes().to_vec(),
                },
                TaskReviewField {
                    role: TaskReviewFieldRole::Key,
                    state: 0,
                    action: 3,
                    first_byte: 44,
                    last_byte: 45,
                    text: b"v".to_vec(),
                },
                TaskReviewField {
                    role: TaskReviewFieldRole::Action,
                    state: 0,
                    action: 3,
                    first_byte: 45,
                    last_byte: 57,
                    text: b" View output".to_vec(),
                },
            ],
        };
        let unavailable_section = TaskReviewNode {
            id: b"u".to_vec(),
            parent_id: b"t".to_vec(),
            kind: TaskReviewNodeKind::Section,
            line: 0,
            flags: 0,
            fields: vec![TaskReviewField {
                role: TaskReviewFieldRole::Section,
                state: 0,
                action: 0,
                first_byte: 0,
                last_byte: 29,
                text: "History unavailable · 1 file".as_bytes().to_vec(),
            }],
        };

        assert!(ReviewSummaryData::is_verification_node(
            &verification_failed
        ));
        assert!(!ReviewSummaryData::is_verification_node(&summary_node));
        assert!(ReviewSummaryData::is_unavailable_node(&unavailable_section));

        let unknown = ReviewSummaryData::from_review_nodes(
            Some(&task_unknown),
            Some(&summary_node),
            None,
            false,
        )
        .unwrap();
        assert_eq!(unknown.state, None);
        assert!(unknown.all_settled());

        let unavailable = ReviewSummaryData::from_review_nodes(
            Some(&task_unknown),
            Some(&summary_node),
            None,
            true,
        )
        .unwrap();
        assert!(!unavailable.all_settled());

        let failed = ReviewSummaryData::from_review_nodes(
            Some(&task_unknown),
            Some(&summary_node),
            Some(&verification_failed),
            false,
        )
        .unwrap();
        assert!(failed.verification_failed());
        assert!(!failed.all_settled());
        let ver = failed.verification.as_ref().expect("verification parsed");
        assert_eq!(ver.label, "Verification failed \u{00b7} exit 1");
        assert_eq!(ver.summary, "mix test");
        assert_eq!(ver.key_text.as_deref(), Some("v"));
        assert_eq!(ver.action_index, 4);
        assert!(!ReviewSummaryData::should_show_card(Some(&unknown), true));
        assert!(ReviewSummaryData::should_show_card(Some(&failed), true));
        assert!(ReviewSummaryData::should_show_card(Some(&unknown), false));
        assert!(!ReviewSummaryData::should_show_card(None, false));
    }
}
