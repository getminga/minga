//! The agent conversation's one-row pane label (`AgentPaneLabelView`) and lifecycle notice (`AgentChatView.lifecycleNoticeView`).

use std::cell::{Cell, RefCell};
use std::f64::consts::{FRAC_PI_2, PI, TAU};
use std::rc::Rc;

use gtk::prelude::*;
use gtk::{cairo, glib};
use gtk4 as gtk;
use minga_model::design_tokens::{SpineState, StateShape};
use minga_wire::hand::gui_agent_chat::{ChatLifecycle, LifecycleKind, LifecycleRemedy};
use minga_wire::outbound::{GuiAction, StartRemedy};

use crate::editor::columns::checked_text;
use crate::style::{self, metrics};
use crate::surface::IntentSink;

/// Side of the square box a state mark sits in (`AgentToolCallCard.markSize` / `ModelineSegmentView.markSize`, 12 px).
pub const MARK_SIZE_PX: i32 = metrics::TypeStep::Body.px() as i32;
/// Side of the rendered mark inside that box (10 px).
const STATE_MARK_PX: f64 = metrics::TypeStep::Caption.px() as f64;

/// Builds a `box_px`x`box_px` `DrawingArea` for a `SpineState` mark (`docs/design/marks.md`).
/// The `Orbit` mark rotates 360 deg/s unless `style::motion::reduce_motion()` is true.
pub fn build_state_mark(state: SpineState, box_px: i32) -> gtk::DrawingArea {
    let token = state.token();
    let role_class = format!("minga-role-{}", token.role.id());
    let area = gtk::DrawingArea::builder()
        .content_width(box_px)
        .content_height(box_px)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Img)
        .css_classes([role_class.as_str()])
        .build();
    area.update_property(&[gtk::accessible::Property::Label(token.accessibility_label)]);

    let angle = Rc::new(Cell::new(0.0_f64));
    let shape = token.shape;

    if shape == StateShape::Orbit && !style::motion::reduce_motion() {
        let angle_tick = Rc::clone(&angle);
        area.add_tick_callback(move |widget, clock| {
            if style::motion::reduce_motion() {
                angle_tick.set(0.0);
                widget.queue_draw();
                return glib::ControlFlow::Break;
            }
            let us = clock.frame_time();
            let phase = (us.rem_euclid(1_000_000) as f64) / 1_000_000.0;
            angle_tick.set(phase * TAU);
            widget.queue_draw();
            glib::ControlFlow::Continue
        });
    }

    let angle_draw = Rc::clone(&angle);
    area.set_draw_func(move |widget, cr, width, height| {
        let rgba = widget.color();
        let (r, g, b, a) = (
            f64::from(rgba.red()),
            f64::from(rgba.green()),
            f64::from(rgba.blue()),
            f64::from(rgba.alpha()),
        );
        let cx = f64::from(width) / 2.0;
        let cy = f64::from(height) / 2.0;
        let half = (STATE_MARK_PX / 2.0).min(f64::from(width.min(height)) / 2.0 - 0.5);
        match shape {
            StateShape::Orbit => {
                cr.set_source_rgba(r, g, b, a);
                cr.set_line_width(1.5);
                cr.set_line_cap(cairo::LineCap::Round);
                let start = -FRAC_PI_2 + angle_draw.get();
                let end = start + 0.7 * TAU;
                cr.arc(cx, cy, (half - 0.75).max(1.0), start, end);
                let _ = cr.stroke();
            }
            StateShape::HaloDot => {
                cr.set_source_rgba(r, g, b, a * 0.45);
                cr.set_line_width(1.0);
                cr.arc(cx, cy, (half - 0.5).max(1.0), 0.0, TAU);
                let _ = cr.stroke();
                cr.set_source_rgba(r, g, b, a);
                let inner = (half - f64::from(metrics::spacing::HAIRLINE)).max(1.0);
                cr.arc(cx, cy, inner, 0.0, TAU);
                let _ = cr.fill();
            }
            StateShape::HollowDot => {
                cr.set_source_rgba(r, g, b, a);
                cr.set_line_width(1.5);
                cr.arc(cx, cy, (half - 0.75).max(1.0), 0.0, TAU);
                let _ = cr.stroke();
            }
            StateShape::Diamond => {
                let side = (STATE_MARK_PX - 2.0 * f64::from(metrics::spacing::PIXEL)).max(2.0);
                let _ = cr.save();
                cr.translate(cx, cy);
                cr.rotate(PI / 4.0);
                cr.rectangle(-side / 2.0, -side / 2.0, side, side);
                cr.set_source_rgba(r, g, b, a);
                let _ = cr.fill();
                let _ = cr.restore();
            }
            StateShape::SolidDot => {
                cr.set_source_rgba(r, g, b, a);
                cr.arc(cx, cy, half.max(1.0), 0.0, TAU);
                let _ = cr.fill();
            }
        }
    });
    area
}

/// Crisp vector warning triangle for failed/unavailable lifecycle notices.
fn build_warning_triangle(box_px: i32, role_class: &str) -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(box_px)
        .content_height(box_px)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .css_classes([role_class])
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
        cr.set_line_width(1.5);
        cr.set_line_cap(cairo::LineCap::Round);
        cr.set_line_join(cairo::LineJoin::Round);
        cr.move_to(8.0, 2.2);
        cr.line_to(14.0, 13.2);
        cr.line_to(2.0, 13.2);
        cr.close_path();
        let _ = cr.stroke();
        cr.move_to(8.0, 6.2);
        cr.line_to(8.0, 9.5);
        let _ = cr.stroke();
        cr.arc(8.0, 11.4, 0.75, 0.0, TAU);
        let _ = cr.fill();
        let _ = cr.restore();
    });
    area
}

/// One-row window label drawn above the conversation when sharing the window with another pane.
pub struct PaneLabel {
    root: gtk::Box,
    mark_slot: gtk::Box,
    title_label: gtk::Label,
    last_state: Cell<Option<SpineState>>,
    last_focused: Cell<Option<bool>>,
}

impl PaneLabel {
    pub fn new() -> PaneLabel {
        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .valign(gtk::Align::Fill)
            .hexpand(true)
            .can_target(false)
            .visible(false)
            .css_classes(["minga-agent-pane-label"])
            .build();

        let mark_slot = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .valign(gtk::Align::Center)
            .visible(false)
            .build();

        let minga_label = gtk::Label::builder()
            .label("Minga")
            .valign(gtk::Align::Center)
            .single_line_mode(true)
            .css_classes(["minga-agent-pane-minga"])
            .build();

        let title_label = gtk::Label::builder()
            .xalign(0.0)
            .valign(gtk::Align::Center)
            .hexpand(true)
            .single_line_mode(true)
            .ellipsize(gtk::pango::EllipsizeMode::End)
            .visible(false)
            .css_classes(["minga-agent-pane-title"])
            .build();

        root.append(&mark_slot);
        root.append(&minga_label);
        root.append(&title_label);

        PaneLabel {
            root,
            mark_slot,
            title_label,
            last_state: Cell::new(None),
            last_focused: Cell::new(None),
        }
    }

    pub fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    pub fn is_shown(&self) -> bool {
        self.root.is_visible()
    }

    pub fn update(&self, status: u8, title: &str, pane_label: Option<bool>) {
        let Some(focused) = pane_label else {
            self.root.set_visible(false);
            return;
        };
        self.root.set_visible(true);

        if self.last_focused.get() != Some(focused) {
            self.last_focused.set(Some(focused));
            if focused {
                self.root
                    .remove_css_class("minga-agent-pane-label-unfocused");
                self.root.add_css_class("minga-agent-pane-label-focused");
            } else {
                self.root.remove_css_class("minga-agent-pane-label-focused");
                self.root.add_css_class("minga-agent-pane-label-unfocused");
            }
        }

        let state = SpineState::from_agent_status(status);
        if self.last_state.get() != state {
            self.last_state.set(state);
            clear_box(&self.mark_slot);
            if let Some(s) = state {
                self.mark_slot.append(&build_state_mark(s, MARK_SIZE_PX));
                self.mark_slot.set_visible(true);
            } else {
                self.mark_slot.set_visible(false);
            }
        }

        if title.is_empty() {
            if self.title_label.is_visible() {
                self.title_label.set_visible(false);
            }
            self.title_label.set_label("");
            self.title_label.set_tooltip_text(None);
            self.root
                .update_property(&[gtk::accessible::Property::Label("Minga")]);
        } else {
            if self.title_label.text().as_str() != title {
                self.title_label.set_label(title);
                self.title_label.set_tooltip_text(Some(title));
            }
            if !self.title_label.is_visible() {
                self.title_label.set_visible(true);
            }
            let accessible = format!("Minga, {title}");
            self.root
                .update_property(&[gtk::accessible::Property::Label(&accessible)]);
        }
    }
}

impl Default for PaneLabel {
    fn default() -> Self {
        Self::new()
    }
}

/// Lifecycle notice banner shown above the transcript whenever `chat.lifecycle` is `Some(...)`.
pub struct LifecycleBanner {
    root: gtk::Box,
    sink: IntentSink,
    last_lifecycle: RefCell<Option<ChatLifecycle>>,
}

impl LifecycleBanner {
    pub fn new(sink: IntentSink) -> LifecycleBanner {
        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Start)
            .visible(false)
            .css_classes(["minga-agent-lifecycle"])
            .build();

        LifecycleBanner {
            root,
            sink,
            last_lifecycle: RefCell::new(None),
        }
    }

    pub fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    pub fn is_shown(&self) -> bool {
        self.root.is_visible()
    }

    pub fn update(&self, lifecycle: Option<&ChatLifecycle>) {
        let same = self.last_lifecycle.borrow().as_ref() == lifecycle;
        if same {
            return;
        }
        *self.last_lifecycle.borrow_mut() = lifecycle.cloned();
        clear_box(&self.root);

        let Some(lc) = lifecycle else {
            self.root.set_visible(false);
            return;
        };

        let glyph: gtk::Widget = match lc.kind {
            LifecycleKind::Starting => {
                build_state_mark(SpineState::Working, metrics::TypeStep::Title.px() as i32).upcast()
            }
            LifecycleKind::Failed | LifecycleKind::Unavailable => build_warning_triangle(
                metrics::TypeStep::Emphasis.px() as i32,
                "minga-role-needs_you",
            )
            .upcast(),
        };
        glyph.set_valign(gtk::Align::Start);
        glyph.set_margin_top(2);
        self.root.append(&glyph);

        let col = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::XS as i32)
            .hexpand(true)
            .build();

        let headline = checked_text(&lc.headline);
        let headline_text = if headline.is_empty() {
            match lc.kind {
                LifecycleKind::Starting => "Starting Agent",
                LifecycleKind::Failed | LifecycleKind::Unavailable => "Agent unavailable",
            }
        } else {
            headline.as_ref()
        };
        let headline_lbl = gtk::Label::builder()
            .label(headline_text)
            .xalign(0.0)
            .wrap(true)
            .wrap_mode(gtk::pango::WrapMode::WordChar)
            .css_classes(["minga-agent-lifecycle-headline"])
            .build();
        col.append(&headline_lbl);

        let reason = checked_text(&lc.reason);
        if !reason.is_empty() {
            let reason_lbl = gtk::Label::builder()
                .label(reason.as_ref())
                .xalign(0.0)
                .wrap(true)
                .wrap_mode(gtk::pango::WrapMode::WordChar)
                .css_classes(["minga-agent-lifecycle-reason"])
                .build();
            col.append(&reason_lbl);
        }

        if let Some(remedy_action) = wire_remedy(lc.remedy) {
            let action_row = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::SM as i32)
                .margin_top(metrics::spacing::XS as i32)
                .build();
            let action_label = checked_text(&lc.action_label);
            let label_text = if action_label.is_empty() {
                match remedy_action {
                    StartRemedy::Retry => "Retry",
                    StartRemedy::SetUpProvider => "Set up provider",
                }
            } else {
                action_label.as_ref()
            };
            let btn = gtk::Button::builder()
                .label(label_text)
                .focus_on_click(false)
                .can_focus(false)
                .css_classes(["minga-agent-remedy-btn"])
                .build();
            btn.set_cursor_from_name(Some("pointer"));
            let sink = self.sink.clone();
            btn.connect_clicked(move |_| {
                sink.action(GuiAction::AgentStartRemedy {
                    remedy: remedy_action,
                });
            });
            action_row.append(&btn);

            let key_hint = checked_text(&lc.key_hint);
            if !key_hint.is_empty() {
                let hint_lbl = gtk::Label::builder()
                    .label(key_hint.as_ref())
                    .valign(gtk::Align::Center)
                    .css_classes(["minga-agent-remedy-hint"])
                    .build();
                action_row.append(&hint_lbl);
            }
            col.append(&action_row);
        }

        let note = checked_text(&lc.note);
        if !note.is_empty() {
            let note_lbl = gtk::Label::builder()
                .label(note.as_ref())
                .xalign(0.0)
                .wrap(true)
                .wrap_mode(gtk::pango::WrapMode::WordChar)
                .css_classes(["minga-agent-lifecycle-note"])
                .build();
            col.append(&note_lbl);
        }

        self.root.append(&col);
        self.root.set_visible(true);
    }
}

fn wire_remedy(remedy: LifecycleRemedy) -> Option<StartRemedy> {
    match remedy {
        LifecycleRemedy::None => None,
        LifecycleRemedy::Retry => Some(StartRemedy::Retry),
        LifecycleRemedy::SetUpProvider => Some(StartRemedy::SetUpProvider),
    }
}

pub fn clear_box(container: &gtk::Box) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
}
