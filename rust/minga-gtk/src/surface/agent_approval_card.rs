//! Inline agent tool-call approval card (`MessageBody::ApprovalToolCall`, `docs/design/surfaces.md`, "Conversation and composer", `macos/Sources/Views/Agent/AgentApprovalCard.swift`).
//!
//! Renders the BEAM-authored question headline (`summary`), up to 8 wrapped preview lines (shaded across the card width in `@minga_done` / `@minga_failure` for diffs, or plain lines for commands/targets), sandbox access lines, BEAM-ordered controls (`Allow once` primary first, additional allow options, `Deny` set apart) whenever the BEAM sends actions, and an optional composer leave hint. Never maps `status` to words or hides controls based on `status`.

use std::cell::RefCell;
use std::rc::Rc;

use gtk::glib;
use gtk::prelude::*;
use gtk::subclass::prelude::*;
use gtk4 as gtk;
use minga_model::design_tokens::{SpineState, StateShape};
use minga_wire::generated::enums::AgentApprovalDecision;
use minga_wire::generated::messages::AgentTranscriptEntryDetails;
use minga_wire::hand::agent_conversation::{ApprovalAction, ApprovalCard, PreviewKind};
use minga_wire::outbound::{ActMenuTarget, ApprovalDecision, GuiAction};

use super::IntentSink;
use super::agent::tool_card::{build_line_diff_counts_label, extract_diff_counts};
use crate::editor::columns::checked_text;
use crate::style::metrics;

/// Maximum number of preview lines shown on the card (`AgentApprovalCard.swift:36`).
pub const MAX_PREVIEW_LINES: usize = 8;

/// Role of one diff preview line (`AgentApprovalCard.diffRole`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DiffLineRole {
    Added,
    Removed,
}

/// Classifies one line of a diff preview: `+` (not `+++`) is added, `-` (not `---`) is removed.
pub fn diff_role(line: &str) -> Option<DiffLineRole> {
    if line.starts_with("+++") || line.starts_with("---") {
        return None;
    }
    if line.starts_with('+') {
        Some(DiffLineRole::Added)
    } else if line.starts_with('-') {
        Some(DiffLineRole::Removed)
    } else {
        None
    }
}

/// Maps a wire `AgentApprovalDecision` to the outbound `ApprovalDecision` sent in `GuiAction::AgentToolApproval`.
pub fn outbound_decision(decision: AgentApprovalDecision) -> Option<ApprovalDecision> {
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

/// Formats one approval control's label (`docs/GUI_PROTOCOL.md`, 0x09).
pub fn control_label(action: &ApprovalAction, key_hint_empty: bool) -> String {
    let key = checked_text(&action.key);
    let label = checked_text(&action.label);
    if key_hint_empty && !key.is_empty() {
        format!("[{key}] {label}")
    } else {
        label.into_owned()
    }
}

/// Returns the CSS colour role class for a `SpineState` mark (`docs/design_tokens.toml`).
pub fn state_mark_role_class(state: SpineState) -> String {
    format!("minga-role-{}", state.token().role.id())
}

/// Whether the card should draw its action buttons (`AgentApprovalCard.swift:49`).
pub fn controls_visible(card: &ApprovalCard) -> bool {
    !card.actions.is_empty()
}

/// Whether the card should draw its composer leave key hint (`AgentApprovalCard.swift:54`).
pub fn key_hint_visible(card: &ApprovalCard) -> bool {
    !card.key_hint_keys.is_empty()
}

/// Splits a composer leave key sequence into individual keycap tokens so repeated tokens like `"esc esc"` render as separate pills.
pub fn key_hint_tokens(keys: &str) -> Vec<&str> {
    keys.split_ascii_whitespace().collect()
}

/// Draws the needs-you halo dot (`SpineState::NeedsYou`, `HaloDot`) using the widget's CSS `color`.
pub(crate) fn build_halo_dot(size_px: i32, role_class: &str) -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(size_px)
        .content_height(size_px)
        .valign(gtk::Align::Center)
        .can_focus(false)
        .css_classes([role_class])
        .build();
    area.set_accessible_role(gtk::AccessibleRole::Presentation);
    area.set_draw_func(|widget, cr, w, h| {
        let color = widget.color();
        let cx = f64::from(w) / 2.0;
        let cy = f64::from(h) / 2.0;
        let unit = f64::from(w.min(h)) / 16.0;
        let _ = cr.save();
        cr.set_source_rgba(
            f64::from(color.red()),
            f64::from(color.green()),
            f64::from(color.blue()),
            f64::from(color.alpha()) * 0.25,
        );
        cr.arc(cx, cy, 6.0 * unit, 0.0, std::f64::consts::TAU);
        let _ = cr.fill();
        cr.set_source_rgba(
            f64::from(color.red()),
            f64::from(color.green()),
            f64::from(color.blue()),
            f64::from(color.alpha()),
        );
        cr.arc(cx, cy, 3.4 * unit, 0.0, std::f64::consts::TAU);
        let _ = cr.fill();
        let _ = cr.restore();
    });
    area
}

/// One positioned child inside [`WrapFlow`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct WrapRect {
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}

/// Pure horizontal flow layout that wraps children onto new lines at `max_width`.
pub(crate) fn arrange_wrapped(
    sizes: &[(i32, i32)],
    max_width: i32,
    h_gap: i32,
    v_gap: i32,
) -> (i32, i32, Vec<WrapRect>) {
    let limit = max_width.max(1);
    let mut rects = Vec::with_capacity(sizes.len());
    let mut x = 0i32;
    let mut y = 0i32;
    let mut row_h = 0i32;
    let mut used_w = 0i32;
    for &(cw, ch) in sizes {
        let w = cw.min(limit).max(0);
        let h = ch.max(0);
        if x > 0 && x.saturating_add(h_gap).saturating_add(w) > limit {
            y = y.saturating_add(row_h).saturating_add(v_gap);
            x = 0;
            row_h = 0;
        }
        if x > 0 {
            x = x.saturating_add(h_gap);
        }
        rects.push(WrapRect {
            x,
            y,
            width: w,
            height: h,
        });
        x = x.saturating_add(w);
        used_w = used_w.max(x);
        row_h = row_h.max(h);
    }
    (used_w, y.saturating_add(row_h), rects)
}

/// Pure horizontal flow layout that places the final `trailing` item right-aligned on the last
/// row of preceding items if it fits with `trailing_gap`, or wraps it onto its own row below.
pub(crate) fn arrange_with_trailing(
    sizes: &[(i32, i32)],
    max_width: i32,
    h_gap: i32,
    v_gap: i32,
    trailing_gap: i32,
) -> (i32, i32, Vec<WrapRect>) {
    let Some((&trailing, head)) = sizes.split_last() else {
        return (0, 0, Vec::new());
    };
    if head.is_empty() {
        return arrange_wrapped(sizes, max_width, h_gap, v_gap);
    }
    let limit = max_width.max(1);
    let (head_w, head_h, mut rects) = arrange_wrapped(head, limit, h_gap, v_gap);
    let tw = trailing.0.min(limit).max(0);
    let th = trailing.1.max(0);

    let last_y = rects.last().map_or(0, |r| r.y);
    let mut last_end_x = 0i32;
    let mut last_row_h = 0i32;
    for r in &rects {
        if r.y == last_y {
            last_end_x = last_end_x.max(r.x.saturating_add(r.width));
            last_row_h = last_row_h.max(r.height);
        }
    }

    if last_end_x.saturating_add(trailing_gap).saturating_add(tw) <= limit {
        let tx = (limit - tw).max(last_end_x.saturating_add(trailing_gap));
        let row_bottom = last_y.saturating_add(last_row_h.max(th));
        rects.push(WrapRect {
            x: tx,
            y: last_y,
            width: tw,
            height: th,
        });
        (
            head_w.max(tx.saturating_add(tw)),
            head_h.max(row_bottom),
            rects,
        )
    } else {
        let ty = head_h.saturating_add(v_gap);
        rects.push(WrapRect {
            x: 0,
            y: ty,
            width: tw,
            height: th,
        });
        (head_w.max(tw), ty.saturating_add(th), rects)
    }
}

fn draw_approval_icon(is_deny: bool) -> gtk::DrawingArea {
    let box_px = if is_deny { 11 } else { 13 };
    let area = gtk::DrawingArea::builder()
        .content_width(box_px)
        .content_height(box_px)
        .valign(gtk::Align::Center)
        .can_focus(false)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .build();
    if is_deny {
        area.add_css_class("minga-role-failure");
    }
    area.set_draw_func(move |widget, cr, width, height| {
        let color = widget.color();
        cr.set_source_rgba(
            f64::from(color.red()),
            f64::from(color.green()),
            f64::from(color.blue()),
            f64::from(color.alpha()),
        );
        let _ = cr.save();
        cr.scale(f64::from(width) / 16.0, f64::from(height) / 16.0);
        cr.set_line_cap(gtk::cairo::LineCap::Round);
        cr.set_line_join(gtk::cairo::LineJoin::Round);
        if is_deny {
            cr.set_line_width(2.0);
            cr.move_to(3.8, 3.8);
            cr.line_to(12.2, 12.2);
            let _ = cr.stroke();
            cr.move_to(12.2, 3.8);
            cr.line_to(3.8, 12.2);
            let _ = cr.stroke();
        } else {
            cr.set_line_width(1.9);
            cr.move_to(2.8, 8.4);
            cr.line_to(6.2, 11.8);
            cr.line_to(13.2, 4.4);
            let _ = cr.stroke();
        }
        let _ = cr.restore();
    });
    area
}

mod flow_imp {
    use super::*;

    #[derive(Default)]
    pub struct WrapFlow {
        pub(super) h_gap: std::cell::Cell<i32>,
        pub(super) v_gap: std::cell::Cell<i32>,
        pub(super) trailing_separate: std::cell::Cell<bool>,
        pub(super) trailing_gap: std::cell::Cell<i32>,
    }

    #[glib::object_subclass]
    impl ObjectSubclass for WrapFlow {
        const NAME: &'static str = "MingaWrapFlow";
        type Type = super::WrapFlow;
        type ParentType = gtk::Widget;

        fn class_init(klass: &mut Self::Class) {
            klass.set_css_name("minga-wrap-flow");
        }
    }

    impl ObjectImpl for WrapFlow {
        fn dispose(&self) {
            while let Some(child) = self.obj().first_child() {
                child.unparent();
            }
        }
    }

    impl WidgetImpl for WrapFlow {
        fn request_mode(&self) -> gtk::SizeRequestMode {
            gtk::SizeRequestMode::HeightForWidth
        }

        fn measure(&self, orientation: gtk::Orientation, for_size: i32) -> (i32, i32, i32, i32) {
            let children = self.obj().children();
            if children.is_empty() {
                return (0, 0, -1, -1);
            }
            let h_gap = self.h_gap.get();
            let v_gap = self.v_gap.get();
            let trailing_sep = self.trailing_separate.get();
            let trailing_gap = self.trailing_gap.get();
            match orientation {
                gtk::Orientation::Horizontal => {
                    let mut min_w = 0i32;
                    let mut nat_w = 0i32;
                    let last_idx = children.len().saturating_sub(1);
                    for (idx, child) in children.iter().enumerate() {
                        let (c_min, c_nat, _, _) = child.measure(gtk::Orientation::Horizontal, -1);
                        min_w = min_w.max(c_min);
                        if idx > 0 {
                            let gap = if trailing_sep && idx == last_idx {
                                trailing_gap
                            } else {
                                h_gap
                            };
                            nat_w = nat_w.saturating_add(gap);
                        }
                        nat_w = nat_w.saturating_add(c_nat);
                    }
                    (min_w, nat_w.max(min_w), -1, -1)
                }
                gtk::Orientation::Vertical => {
                    let width = if for_size < 0 { i32::MAX } else { for_size };
                    let sizes: Vec<(i32, i32)> = children
                        .iter()
                        .map(|c| {
                            let (c_min, c_nat, _, _) = c.measure(gtk::Orientation::Horizontal, -1);
                            let cw = c_nat.min(width).max(c_min.min(width));
                            let (_, ch, _, _) = c.measure(gtk::Orientation::Vertical, cw);
                            (cw, ch)
                        })
                        .collect();
                    let (_, total_h, _) = if trailing_sep {
                        arrange_with_trailing(&sizes, width, h_gap, v_gap, trailing_gap)
                    } else {
                        arrange_wrapped(&sizes, width, h_gap, v_gap)
                    };
                    (total_h, total_h, -1, -1)
                }
                _ => (0, 0, -1, -1),
            }
        }

        fn size_allocate(&self, width: i32, _height: i32, _baseline: i32) {
            let children = self.obj().children();
            if children.is_empty() {
                return;
            }
            let h_gap = self.h_gap.get();
            let v_gap = self.v_gap.get();
            let sizes: Vec<(i32, i32)> = children
                .iter()
                .map(|c| {
                    let (c_min, c_nat, _, _) = c.measure(gtk::Orientation::Horizontal, -1);
                    let cw = c_nat.min(width).max(c_min.min(width));
                    let (_, ch, _, _) = c.measure(gtk::Orientation::Vertical, cw);
                    (cw, ch)
                })
                .collect();
            let (_, _, rects) = if self.trailing_separate.get() {
                arrange_with_trailing(&sizes, width, h_gap, v_gap, self.trailing_gap.get())
            } else {
                arrange_wrapped(&sizes, width, h_gap, v_gap)
            };
            // Align items within each visual row by baseline when available, falling back to vertical center.
            let baselines: Vec<i32> = children
                .iter()
                .zip(&sizes)
                .map(|(c, &(cw, _))| c.measure(gtk::Orientation::Vertical, cw).3)
                .collect();
            let mut row_start = 0usize;
            while row_start < rects.len() {
                let row_y = rects[row_start].y;
                let mut row_end = row_start + 1;
                let mut row_h = rects[row_start].height;
                let mut row_baseline = baselines[row_start];
                while row_end < rects.len() && rects[row_end].y == row_y {
                    row_h = row_h.max(rects[row_end].height);
                    row_baseline = row_baseline.max(baselines[row_end]);
                    row_end += 1;
                }
                for idx in row_start..row_end {
                    let rect = rects[idx];
                    let child_b = baselines[idx];
                    let (y, baseline) = if row_baseline >= 0 && child_b >= 0 {
                        (rect.y + (row_baseline - child_b).max(0), child_b)
                    } else {
                        (rect.y + (row_h - rect.height) / 2, -1)
                    };
                    children[idx].size_allocate(
                        &gtk::Allocation::new(rect.x, y, rect.width, rect.height),
                        baseline,
                    );
                }
                row_start = row_end;
            }
        }
    }
}

glib::wrapper! {
    pub struct WrapFlow(ObjectSubclass<flow_imp::WrapFlow>)
        @extends gtk::Widget,
        @implements gtk::Accessible, gtk::Buildable, gtk::ConstraintTarget;
}

impl WrapFlow {
    pub fn new(h_gap: i32, v_gap: i32) -> WrapFlow {
        let obj: WrapFlow = glib::Object::new();
        obj.imp().h_gap.set(h_gap);
        obj.imp().v_gap.set(v_gap);
        obj
    }

    pub fn new_with_trailing(h_gap: i32, v_gap: i32, trailing_gap: i32) -> WrapFlow {
        let obj = WrapFlow::new(h_gap, v_gap);
        obj.imp().trailing_separate.set(true);
        obj.imp().trailing_gap.set(trailing_gap);
        obj
    }

    pub fn append(&self, child: &impl IsA<gtk::Widget>) {
        child.set_parent(self);
    }

    fn children(&self) -> Vec<gtk::Widget> {
        let mut items = Vec::new();
        let mut cursor = self.first_child();
        while let Some(child) = cursor {
            cursor = child.next_sibling();
            if child.should_layout() {
                items.push(child);
            }
        }
        items
    }
}

/// Interactive GTK4 approval card widget for [`ApprovalCard`].
pub struct AgentApprovalCard {
    root: gtk::Box,
    sink: IntentSink,
    current: RefCell<Option<(ApprovalCard, Option<AgentTranscriptEntryDetails>, bool)>>,
    target_ids: Rc<RefCell<Option<ApprovalTargetIds>>>,
}

impl AgentApprovalCard {
    pub fn new(sink: IntentSink) -> AgentApprovalCard {
        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::MD as i32)
            .hexpand(true)
            .css_classes(["minga-approval-card"])
            .build();
        root.set_accessible_role(gtk::AccessibleRole::Group);
        root.update_property(&[gtk::accessible::Property::Label("Approval request")]);

        let current: RefCell<Option<(ApprovalCard, Option<AgentTranscriptEntryDetails>, bool)>> =
            RefCell::new(None);
        let target_ids: Rc<RefCell<Option<ApprovalTargetIds>>> = Rc::new(RefCell::new(None));
        let card = AgentApprovalCard {
            root,
            sink,
            current,
            target_ids,
        };
        card.install_secondary_click();
        card
    }

    pub fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    /// Updates the rendered card when `approval` changes.
    pub fn set_card(&self, approval: &ApprovalCard) {
        self.set_card_with_details(approval, None, true);
    }

    /// Updates the rendered card and button sensitivity when `approval` or `actions_enabled` changes.
    pub fn set_card_with_actions(&self, approval: &ApprovalCard, actions_enabled: bool) {
        self.set_card_with_details(approval, None, actions_enabled);
    }

    /// Updates the rendered card alongside companion `0xB9` edit metadata (`edit_filename` and diff counts).
    pub fn set_card_with_details(
        &self,
        approval: &ApprovalCard,
        details: Option<&AgentTranscriptEntryDetails>,
        actions_enabled: bool,
    ) {
        let next = (approval.clone(), details.cloned(), actions_enabled);
        if self.current.borrow().as_ref() == Some(&next) {
            return;
        }
        *self.current.borrow_mut() = Some(next);
        self.rebuild(approval, details, actions_enabled);
    }

    fn install_secondary_click(&self) {
        let gesture = gtk::GestureClick::builder().button(3).build();
        let sink = self.sink.clone();
        let target_ids = Rc::clone(&self.target_ids);
        gesture.connect_pressed(move |_, _, _, _| {
            if let Some(ids) = target_ids.borrow().as_ref()
                && ids.has_actions
                && ids.actions_enabled
            {
                sink.action(GuiAction::ActMenuTarget(ActMenuTarget::Approval {
                    session_id: ids.session_id.clone(),
                    request_id: ids.request_id.clone(),
                    tool_call_id: ids.tool_call_id.clone(),
                }));
            }
        });
        self.root.add_controller(gesture);
    }

    fn rebuild(
        &self,
        card: &ApprovalCard,
        details: Option<&AgentTranscriptEntryDetails>,
        actions_enabled: bool,
    ) {
        clear_box(&self.root);
        let has_actions = controls_visible(card);

        *self.target_ids.borrow_mut() = Some(ApprovalTargetIds {
            has_actions,
            actions_enabled,
            session_id: card.session_id.clone(),
            request_id: card.request_id.clone(),
            tool_call_id: card.tool_call_id.clone(),
        });

        let summary_text = checked_text(&card.summary);
        let edit_filename = details
            .map(|d| checked_text(&d.edit_filename))
            .filter(|name| !name.is_empty());
        let diff_counts = extract_diff_counts(details);

        let a11y_label = match (&edit_filename, diff_counts) {
            (Some(name), Some(counts)) => format!(
                "{summary_text}, {name}, {} lines added, {} lines removed",
                counts.added, counts.removed
            ),
            (Some(name), None) => format!("{summary_text}, {name}"),
            (None, Some(counts)) => format!(
                "{summary_text}, {} lines added, {} lines removed",
                counts.added, counts.removed
            ),
            (None, None) => summary_text.to_string(),
        };
        self.root
            .update_property(&[gtk::accessible::Property::Label(&a11y_label)]);

        let focused = card.key_hint_keys.is_empty();
        if focused {
            self.root.remove_css_class("minga-approval-unfocused");
        } else {
            self.root.add_css_class("minga-approval-unfocused");
        }

        // Header: needs-you state mark (from `SpineState::NeedsYou`) + BEAM-authored headline + optional edit metadata (`AgentApprovalCard.swift:67-123`).
        let question = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .build();
        let state = SpineState::NeedsYou;
        debug_assert_eq!(state.token().shape, StateShape::HaloDot);
        let dot_role = if focused {
            state_mark_role_class(state)
        } else {
            "minga-muted".to_string()
        };
        question.append(&build_halo_dot(14, &dot_role));

        let summary_label = gtk::Label::builder()
            .label(summary_text.as_ref())
            .xalign(0.0)
            .wrap(true)
            .wrap_mode(gtk::pango::WrapMode::WordChar)
            .css_classes(["minga-approval-summary"])
            .build();
        question.append(&summary_label);

        if edit_filename.is_some() || diff_counts.is_some() {
            let meta = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::SM as i32)
                .valign(gtk::Align::Center)
                .css_classes(["minga-approval-edit-meta"])
                .build();
            if let Some(filename) = edit_filename {
                let name_lbl = gtk::Label::builder()
                    .label(filename.as_ref())
                    .xalign(0.0)
                    .single_line_mode(true)
                    .ellipsize(gtk::pango::EllipsizeMode::Middle)
                    .tooltip_text(filename.as_ref())
                    .css_classes(["minga-approval-edit-filename", "monospace"])
                    .build();
                meta.append(&name_lbl);
            }
            if let Some(counts) = diff_counts {
                meta.append(&build_line_diff_counts_label(counts, false));
            }
            let header_flow = WrapFlow::new_with_trailing(
                metrics::spacing::XL as i32,
                metrics::spacing::XS as i32,
                metrics::spacing::XL as i32,
            );
            header_flow.set_hexpand(true);
            header_flow.append(&question);
            header_flow.append(&meta);
            self.root.append(&header_flow);
        } else {
            question.set_hexpand(true);
            summary_label.set_hexpand(true);
            self.root.append(&question);
        }

        // Preview block: up to 8 lines, diff-shaded across the card width when PreviewKind::Diff.
        if !card.preview_lines.is_empty() {
            let preview_box = gtk::Box::builder()
                .orientation(gtk::Orientation::Vertical)
                .spacing(0)
                .hexpand(true)
                .overflow(gtk::Overflow::Hidden)
                .css_classes(["minga-approval-preview"])
                .build();
            let is_diff = card.preview_kind == PreviewKind::Diff;
            for raw_line in card.preview_lines.iter().take(MAX_PREVIEW_LINES) {
                let text = checked_text(raw_line);
                let role_class = if is_diff {
                    match diff_role(text.as_ref()) {
                        Some(DiffLineRole::Added) => "minga-diff-added",
                        Some(DiffLineRole::Removed) => "minga-diff-removed",
                        None => "minga-diff-context",
                    }
                } else {
                    "minga-diff-context"
                };
                let line_label = gtk::Label::builder()
                    .label(text.as_ref())
                    .xalign(0.0)
                    .hexpand(true)
                    .wrap(true)
                    .wrap_mode(gtk::pango::WrapMode::WordChar)
                    .css_classes(["minga-approval-diff-line", "monospace", role_class])
                    .build();
                preview_box.append(&line_label);
            }
            self.root.append(&preview_box);
        }

        // Sandbox / access lines.
        if !card.access_lines.is_empty() {
            let access_box = gtk::Box::builder()
                .orientation(gtk::Orientation::Vertical)
                .spacing(metrics::spacing::HAIRLINE as i32)
                .hexpand(true)
                .build();
            for raw_line in &card.access_lines {
                let text = checked_text(raw_line);
                let line = gtk::Label::builder()
                    .label(text.as_ref())
                    .xalign(0.0)
                    .hexpand(true)
                    .wrap(true)
                    .wrap_mode(gtk::pango::WrapMode::WordChar)
                    .css_classes(["minga-approval-access"])
                    .build();
                access_box.append(&line);
            }
            self.root.append(&access_box);
        }

        // BEAM-ordered controls whenever the BEAM sends actions (`AgentApprovalCard.swift:49-52`).
        if has_actions {
            self.root
                .append(&self.build_controls(card, actions_enabled));
        }

        // Composer leave key hint when the composer owns keys (`AgentApprovalCard.swift:54-56`).
        let hint_keys = checked_text(&card.key_hint_keys);
        let hint_action = checked_text(&card.key_hint_action);
        if key_hint_visible(card) {
            let hint_box = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::SM as i32)
                .valign(gtk::Align::Center)
                .accessible_role(gtk::AccessibleRole::Group)
                .css_classes(["minga-approval-hint"])
                .build();
            let keycaps_box = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::XS as i32)
                .valign(gtk::Align::Center)
                .accessible_role(gtk::AccessibleRole::Presentation)
                .build();
            for token in key_hint_tokens(hint_keys.as_ref()) {
                let key_lbl = gtk::Label::builder()
                    .label(token)
                    .single_line_mode(true)
                    .accessible_role(gtk::AccessibleRole::Presentation)
                    .css_classes(["minga-approval-hint-key", "monospace"])
                    .build();
                keycaps_box.append(&key_lbl);
            }
            let action_label = gtk::Label::builder()
                .label(hint_action.as_ref())
                .ellipsize(gtk::pango::EllipsizeMode::End)
                .accessible_role(gtk::AccessibleRole::Presentation)
                .css_classes(["minga-approval-hint-action"])
                .build();
            hint_box.append(&keycaps_box);
            hint_box.append(&action_label);
            let accessible_hint = format!("{hint_keys} {hint_action}");
            hint_box.update_property(&[gtk::accessible::Property::Label(&accessible_hint)]);
            self.root.append(&hint_box);
        }
    }

    fn build_controls(&self, card: &ApprovalCard, actions_enabled: bool) -> WrapFlow {
        let key_hint_empty = card.key_hint_keys.is_empty();
        let mut allow_btns: Vec<gtk::Button> = Vec::new();
        let mut deny_btns: Vec<gtk::Button> = Vec::new();

        for (idx, action) in card.actions.iter().enumerate() {
            let Some(decision) = outbound_decision(action.decision) else {
                continue;
            };
            let accessible_title = control_label(action, key_hint_empty);
            let label_text = checked_text(&action.label);
            let key_text = checked_text(&action.key);
            let is_deny = decision == ApprovalDecision::Reject;
            let is_primary = idx == 0 && !is_deny;

            let pill_box = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::MD as i32)
                .valign(gtk::Align::Center)
                .build();
            if is_primary || is_deny {
                pill_box.append(&draw_approval_icon(is_deny));
            }
            let lbl = gtk::Label::builder()
                .label(label_text.as_ref())
                .single_line_mode(true)
                .css_classes(if is_primary {
                    vec!["minga-approval-pill-label", "minga-medium"]
                } else {
                    vec!["minga-approval-pill-label"]
                })
                .build();
            pill_box.append(&lbl);
            if key_hint_empty && !key_text.is_empty() {
                let key_lbl = gtk::Label::builder()
                    .label(key_text.as_ref())
                    .single_line_mode(true)
                    .css_classes([
                        "monospace",
                        if is_primary {
                            "minga-approval-pill-key-primary"
                        } else {
                            "minga-approval-pill-key"
                        },
                    ])
                    .build();
                pill_box.append(&key_lbl);
            }

            let btn = gtk::Button::builder()
                .child(&pill_box)
                .can_focus(false)
                .focus_on_click(false)
                .sensitive(actions_enabled)
                .css_classes(if is_primary {
                    vec!["minga-approval-btn", "minga-approval-btn-primary"]
                } else if is_deny {
                    vec!["minga-approval-btn", "minga-approval-btn-deny"]
                } else {
                    vec!["minga-approval-btn"]
                })
                .build();
            btn.set_cursor_from_name(Some("pointer"));
            btn.update_property(&[gtk::accessible::Property::Label(&accessible_title)]);

            let sink = self.sink.clone();
            let session_id = card.session_id.clone();
            let request_id = card.request_id.clone();
            let tool_call_id = card.tool_call_id.clone();
            btn.connect_clicked(move |_| {
                sink.action(GuiAction::AgentToolApproval {
                    session_id: session_id.clone(),
                    request_id: request_id.clone(),
                    tool_call_id: tool_call_id.clone(),
                    decision,
                });
            });

            if is_deny {
                deny_btns.push(btn);
            } else {
                allow_btns.push(btn);
            }
        }

        let use_trailing = !allow_btns.is_empty() && deny_btns.len() == 1;
        let flow = if use_trailing {
            WrapFlow::new_with_trailing(
                metrics::spacing::MD as i32,
                metrics::spacing::SM as i32,
                metrics::spacing::XL as i32,
            )
        } else {
            WrapFlow::new(metrics::spacing::MD as i32, metrics::spacing::SM as i32)
        };
        flow.set_hexpand(true);
        for btn in allow_btns {
            flow.append(&btn);
        }
        for btn in deny_btns {
            flow.append(&btn);
        }
        flow
    }
}

struct ApprovalTargetIds {
    has_actions: bool,
    actions_enabled: bool,
    session_id: Vec<u8>,
    request_id: Vec<u8>,
    tool_call_id: Vec<u8>,
}

fn clear_box(container: &gtk::Box) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn diff_role_classifies_added_removed_and_headers() {
        assert_eq!(diff_role("+added line"), Some(DiffLineRole::Added));
        assert_eq!(diff_role("-removed line"), Some(DiffLineRole::Removed));
        assert_eq!(diff_role(" context line"), None);
        assert_eq!(diff_role("+++ b/file.ex"), None);
        assert_eq!(diff_role("--- a/file.ex"), None);
        assert_eq!(diff_role("@@ -1,3 +1,4 @@"), None);
    }

    #[test]
    fn outbound_decision_maps_all_known_variants_and_rejects_unknown() {
        assert_eq!(
            outbound_decision(AgentApprovalDecision::Approve),
            Some(ApprovalDecision::Approve)
        );
        assert_eq!(
            outbound_decision(AgentApprovalDecision::ApproveSession),
            Some(ApprovalDecision::ApproveSession)
        );
        assert_eq!(
            outbound_decision(AgentApprovalDecision::ApproveTurn),
            Some(ApprovalDecision::ApproveTurn)
        );
        assert_eq!(
            outbound_decision(AgentApprovalDecision::Reject),
            Some(ApprovalDecision::Reject)
        );
        assert_eq!(
            outbound_decision(AgentApprovalDecision::ApproveRuleSession),
            Some(ApprovalDecision::ApproveRuleSession)
        );
        assert_eq!(
            outbound_decision(AgentApprovalDecision::ApproveRuleProject),
            Some(ApprovalDecision::ApproveRuleProject)
        );
        assert_eq!(outbound_decision(AgentApprovalDecision::Unknown), None);
    }

    #[test]
    fn key_hint_tokens_splits_ascii_whitespace_sequences() {
        assert_eq!(key_hint_tokens("esc esc"), vec!["esc", "esc"]);
        assert_eq!(key_hint_tokens("  SPC  a\tr "), vec!["SPC", "a", "r"]);
        assert!(key_hint_tokens("").is_empty());
    }

    #[test]
    fn control_label_includes_key_only_when_composer_hint_is_absent() {
        let action = ApprovalAction {
            key: b"y".to_vec(),
            decision: AgentApprovalDecision::Approve,
            label: b"Allow once".to_vec(),
        };
        assert_eq!(control_label(&action, true), "[y] Allow once");
        assert_eq!(control_label(&action, false), "Allow once");
    }

    #[test]
    fn approval_state_mark_uses_needs_you_spine_state_and_role() {
        let token = SpineState::NeedsYou.token();
        assert_eq!(token.shape, StateShape::HaloDot);
        assert_eq!(token.role, minga_model::design_tokens::ColorRole::NeedsYou);
        assert_eq!(
            state_mark_role_class(SpineState::NeedsYou),
            "minga-role-needs_you"
        );
    }

    #[test]
    fn controls_and_key_hint_depend_only_on_beam_fields_across_all_statuses() {
        let mut card = ApprovalCard {
            status: 0,
            name: b"shell".to_vec(),
            summary: b"Run `mix test`?".to_vec(),
            tool_call_id: b"tc-1".to_vec(),
            session_id: b"sess-1".to_vec(),
            request_id: b"req-1".to_vec(),
            preview_kind: PreviewKind::Command,
            preview_lines: vec![b"$ mix test".to_vec()],
            access_lines: Vec::new(),
            rule_text: Vec::new(),
            actions: vec![ApprovalAction {
                key: b"y".to_vec(),
                decision: AgentApprovalDecision::Approve,
                label: b"Allow once".to_vec(),
            }],
            key_hint_keys: b"esc esc".to_vec(),
            key_hint_action: b"answer with keys".to_vec(),
        };

        for status in [0u8, 1, 2, 3, 4, 5, 255] {
            card.status = status;
            assert!(
                controls_visible(&card),
                "controls must show when actions are non-empty for status {status}"
            );
            assert!(
                key_hint_visible(&card),
                "key hint must show when key_hint_keys is non-empty for status {status}"
            );
        }

        card.actions.clear();
        card.key_hint_keys.clear();
        card.key_hint_action.clear();
        for status in [0u8, 1, 2, 3, 4, 5, 255] {
            card.status = status;
            assert!(
                !controls_visible(&card),
                "controls must stay hidden when actions are empty for status {status}"
            );
            assert!(
                !key_hint_visible(&card),
                "key hint must stay hidden when key_hint_keys is empty for status {status}"
            );
        }
    }

    #[test]
    fn wrap_flow_breaks_lines_without_exceeding_width() {
        let sizes = vec![(80, 24), (90, 24), (100, 24)];
        let (w, h, rects) = arrange_wrapped(&sizes, 200, 8, 6);
        assert_eq!(w, 178);
        assert_eq!(h, 54);
        assert_eq!(
            rects[0],
            WrapRect {
                x: 0,
                y: 0,
                width: 80,
                height: 24
            }
        );
        assert_eq!(
            rects[1],
            WrapRect {
                x: 88,
                y: 0,
                width: 90,
                height: 24
            }
        );
        assert_eq!(
            rects[2],
            WrapRect {
                x: 0,
                y: 30,
                width: 100,
                height: 24
            }
        );
    }

    #[test]
    fn wrap_flow_trailing_places_deny_on_last_row_when_allowing_wraps() {
        // Three allowing pills + Deny at max_width=240: pills 0..2 wrap across 2 rows,
        // so Deny sits trailing on row 2 (or its own row 3 if row 2 lacks room).
        let sizes = vec![(110, 28), (110, 28), (110, 28), (70, 28)];
        let (_, h, rects) = arrange_with_trailing(&sizes, 240, 8, 6, 16);
        assert_eq!(rects[0].y, 0);
        assert_eq!(rects[1].y, 0);
        assert_eq!(
            rects[2],
            WrapRect {
                x: 0,
                y: 34,
                width: 110,
                height: 28
            }
        );
        assert_eq!(
            rects[3],
            WrapRect {
                x: 170,
                y: 34,
                width: 70,
                height: 28
            }
        );
        assert_eq!(h, 62);

        // When row 2 is too wide for Deny + trailing_gap, Deny wraps onto row 3.
        let sizes_tight = vec![(110, 28), (110, 28), (170, 28), (70, 28)];
        let (_, h_tight, rects_tight) = arrange_with_trailing(&sizes_tight, 240, 8, 6, 16);
        assert_eq!(
            rects_tight[3],
            WrapRect {
                x: 0,
                y: 68,
                width: 70,
                height: 28
            }
        );
        assert_eq!(h_tight, 96);
    }
}
