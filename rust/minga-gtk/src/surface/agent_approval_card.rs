//! Inline agent tool-call approval card (`MessageBody::ApprovalToolCall`, `docs/design/surfaces.md`, "Conversation and composer", `macos/Sources/Views/Agent/AgentApprovalCard.swift`).
//!
//! Renders the BEAM-authored question headline (`summary`), up to 8 wrapped preview lines (shaded across the card width in `@minga_done` / `@minga_failure` for diffs, or plain lines for commands/targets), sandbox access lines, BEAM-ordered controls (`Allow once` primary first, additional allow options, `Deny` set apart), optional composer leave hint, and a resolved badge when already decided.

use std::cell::RefCell;
use std::rc::Rc;

use gtk::glib;
use gtk::prelude::*;
use gtk::subclass::prelude::*;
use gtk4 as gtk;
use minga_wire::generated::enums::AgentApprovalDecision;
use minga_wire::hand::agent_conversation::{ApprovalAction, ApprovalCard, PreviewKind};
use minga_wire::outbound::{ActMenuTarget, ApprovalDecision, GuiAction};

use super::IntentSink;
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

/// Badge text and CSS class for a resolved approval (`status != 0`).
pub fn resolved_badge(status: u8) -> (&'static str, &'static str) {
    match status {
        1 => ("Approved", "minga-approval-badge-approved"),
        2 => ("Denied", "minga-approval-badge-denied"),
        _ => ("Answered", "minga-approval-badge-answered"),
    }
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

mod flow_imp {
    use super::*;

    #[derive(Default)]
    pub struct WrapFlow {
        pub(super) h_gap: std::cell::Cell<i32>,
        pub(super) v_gap: std::cell::Cell<i32>,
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
            match orientation {
                gtk::Orientation::Horizontal => {
                    let mut min_w = 0i32;
                    let mut nat_w = 0i32;
                    for (idx, child) in children.iter().enumerate() {
                        let (c_min, c_nat, _, _) = child.measure(gtk::Orientation::Horizontal, -1);
                        min_w = min_w.max(c_min);
                        if idx > 0 {
                            nat_w = nat_w.saturating_add(h_gap);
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
                    let (_, total_h, _) = arrange_wrapped(&sizes, width, h_gap, v_gap);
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
            let (_, _, rects) = arrange_wrapped(&sizes, width, h_gap, v_gap);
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
    current: RefCell<Option<(ApprovalCard, bool)>>,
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

        let current: RefCell<Option<(ApprovalCard, bool)>> = RefCell::new(None);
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
        self.set_card_with_actions(approval, true);
    }

    /// Updates the rendered card and button sensitivity when `approval` or `actions_enabled` changes.
    pub fn set_card_with_actions(&self, approval: &ApprovalCard, actions_enabled: bool) {
        let next = (approval.clone(), actions_enabled);
        if self.current.borrow().as_ref() == Some(&next) {
            return;
        }
        *self.current.borrow_mut() = Some(next);
        self.rebuild(approval, actions_enabled);
    }

    fn install_secondary_click(&self) {
        let gesture = gtk::GestureClick::builder().button(3).build();
        let sink = self.sink.clone();
        let target_ids = Rc::clone(&self.target_ids);
        gesture.connect_pressed(move |_, _, _, _| {
            if let Some(ids) = target_ids.borrow().as_ref()
                && ids.pending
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

    fn rebuild(&self, card: &ApprovalCard, actions_enabled: bool) {
        clear_box(&self.root);
        let pending = card.status == 0;
        if pending {
            self.root.remove_css_class("minga-approval-resolved");
        } else {
            self.root.add_css_class("minga-approval-resolved");
        }

        *self.target_ids.borrow_mut() = Some(ApprovalTargetIds {
            pending,
            actions_enabled,
            session_id: card.session_id.clone(),
            request_id: card.request_id.clone(),
            tool_call_id: card.tool_call_id.clone(),
        });

        let summary_text = checked_text(&card.summary);
        self.root
            .update_property(&[gtk::accessible::Property::Label(summary_text.as_ref())]);

        // Header: needs-you mark + headline + resolved badge (when answered).
        let header = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .hexpand(true)
            .build();
        let dot_role = match card.status {
            0 => "minga-role-needs_you",
            1 => "minga-role-done",
            2 => "minga-role-failure",
            _ => "minga-muted",
        };
        header.append(&build_halo_dot(14, dot_role));

        let summary_label = gtk::Label::builder()
            .label(summary_text.as_ref())
            .xalign(0.0)
            .hexpand(true)
            .wrap(true)
            .wrap_mode(gtk::pango::WrapMode::WordChar)
            .css_classes(["minga-approval-summary"])
            .build();
        header.append(&summary_label);

        if !pending {
            let (badge_text, badge_class) = resolved_badge(card.status);
            let badge = gtk::Label::builder()
                .label(badge_text)
                .valign(gtk::Align::Center)
                .css_classes(["minga-approval-badge", badge_class])
                .build();
            header.append(&badge);
        }
        self.root.append(&header);

        // Preview block: up to 8 lines, diff-shaded across the card width when PreviewKind::Diff.
        if !card.preview_lines.is_empty() {
            let preview_box = gtk::Box::builder()
                .orientation(gtk::Orientation::Vertical)
                .spacing(0)
                .hexpand(true)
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

        // BEAM-ordered controls when pending: allowing buttons first, Deny set apart after.
        if pending && !card.actions.is_empty() {
            self.root
                .append(&self.build_controls(card, actions_enabled));
        }

        // Composer leave key hint when the composer owns keys.
        let hint_keys = checked_text(&card.key_hint_keys);
        let hint_action = checked_text(&card.key_hint_action);
        if pending && !hint_keys.is_empty() {
            let hint_box = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::XS as i32)
                .build();
            let keys_label = gtk::Label::builder()
                .label(hint_keys.as_ref())
                .css_classes(["minga-approval-hint-keys", "monospace"])
                .build();
            let action_label = gtk::Label::builder()
                .label(hint_action.as_ref())
                .ellipsize(gtk::pango::EllipsizeMode::End)
                .css_classes(["minga-approval-hint-action"])
                .build();
            hint_box.append(&keys_label);
            hint_box.append(&action_label);
            self.root.append(&hint_box);
        }
    }

    fn build_controls(&self, card: &ApprovalCard, actions_enabled: bool) -> gtk::Box {
        let key_hint_empty = card.key_hint_keys.is_empty();
        let row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XL as i32)
            .hexpand(true)
            .build();

        let allow_flow = WrapFlow::new(metrics::spacing::SM as i32, metrics::spacing::SM as i32);
        allow_flow.set_hexpand(true);

        let deny_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .halign(gtk::Align::End)
            .valign(gtk::Align::Start)
            .build();

        let mut has_allow = false;
        let mut has_deny = false;
        for (idx, action) in card.actions.iter().enumerate() {
            let Some(decision) = outbound_decision(action.decision) else {
                continue;
            };
            let title = control_label(action, key_hint_empty);
            let is_deny = decision == ApprovalDecision::Reject;
            let is_primary = idx == 0 && !is_deny;
            let btn = gtk::Button::builder()
                .label(&title)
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
            btn.update_property(&[gtk::accessible::Property::Label(&title)]);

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
                has_deny = true;
                deny_box.append(&btn);
            } else {
                has_allow = true;
                allow_flow.append(&btn);
            }
        }

        if has_allow {
            row.append(&allow_flow);
        }
        if has_deny {
            row.append(&deny_box);
        }
        row
    }
}

struct ApprovalTargetIds {
    pending: bool,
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
    fn resolved_badge_maps_status_values() {
        assert_eq!(
            resolved_badge(1),
            ("Approved", "minga-approval-badge-approved")
        );
        assert_eq!(resolved_badge(2), ("Denied", "minga-approval-badge-denied"));
        assert_eq!(
            resolved_badge(3),
            ("Answered", "minga-approval-badge-answered")
        );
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
}
