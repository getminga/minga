//! The agent conversation's one-row pane label (`AgentPaneLabelView`) and lifecycle notice (`AgentChatView.lifecycleNoticeView`).

use std::cell::{Cell, RefCell};
use std::f64::consts::{FRAC_PI_2, TAU};
use std::rc::Rc;

use gtk::prelude::*;
use gtk::{cairo, glib};
use gtk4 as gtk;
use minga_model::design_tokens::{SpineState, StateShape};
use minga_wire::generated::messages::GuiAgentChatPaneTarget;
use minga_wire::hand::gui_agent_chat::{ChatLifecycle, LifecycleKind, LifecycleRemedy};
use minga_wire::outbound::{GuiAction, StartRemedy};

use crate::editor::columns::checked_text;
use crate::style::{self, metrics};
use crate::surface::IntentSink;
use crate::surface::pane_header::{PaneHeaderKind, SplitPaneHeader};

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
            StateShape::CircledCross => {
                cr.set_source_rgba(r, g, b, a);
                style::stroke_failure_mark(cr, cx, cy, half.max(1.0));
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

/// One-row 32 px Jump Bar drawn at the top of a split conversation pane (`SplitPaneHeaderView.swift`).
pub struct PaneLabel {
    header: SplitPaneHeader,
}

impl PaneLabel {
    pub fn new(sink: IntentSink) -> PaneLabel {
        PaneLabel {
            header: SplitPaneHeader::new(sink),
        }
    }

    pub fn widget(&self) -> gtk::Widget {
        self.header.widget()
    }

    pub fn is_shown(&self) -> bool {
        self.header.is_shown()
    }

    pub fn is_clickable(&self) -> bool {
        self.header.is_clickable()
    }

    pub fn set_reference_now_unix_ms(&self, now_ms: Option<u64>) {
        self.header.set_reference_now_unix_ms(now_ms);
    }

    pub fn update(
        &self,
        status: u8,
        title: &str,
        pane_label: Option<bool>,
        pane_target: Option<GuiAgentChatPaneTarget>,
        available_width_px: i32,
        session_started_at_unix_ms: u64,
    ) {
        let Some(is_focused) = pane_label else {
            self.header.hide();
            return;
        };
        self.header.update(&PaneHeaderKind::Agent {
            status,
            title: title.to_string(),
            is_focused,
            target: pane_target,
            available_width_px,
            started_at_unix_ms: session_started_at_unix_ms,
        });
    }
}

/// Lifecycle notice banner shown above the transcript whenever `chat.lifecycle` is `Some(...)`.
pub struct LifecycleBanner {
    root: gtk::Box,
    sink: IntentSink,
    last_lifecycle: RefCell<Option<ChatLifecycle>>,
    remote_offer: Cell<u64>,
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
            remote_offer: Cell::new(0),
        }
    }

    pub fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    pub fn is_shown(&self) -> bool {
        self.root.is_visible()
    }

    pub fn update(&self, lifecycle: Option<&ChatLifecycle>, presentation: u64) {
        let remote = lifecycle.is_some_and(|lc| lc.kind == LifecycleKind::Disconnected);
        let offer = if remote { presentation } else { 0 };
        let same = self.remote_offer.replace(offer) == offer
            && self.last_lifecycle.borrow().as_ref() == lifecycle;
        if same {
            return;
        }
        *self.last_lifecycle.borrow_mut() = lifecycle.cloned();
        clear_box(&self.root);
        if remote {
            self.root.add_css_class("minga-disconnected");
        } else {
            self.root.remove_css_class("minga-disconnected");
        }

        let Some(lc) = lifecycle else {
            self.root.set_visible(false);
            return;
        };

        let glyph: gtk::Widget = match lc.kind {
            LifecycleKind::Disconnected => {
                build_state_mark(SpineState::Waiting, MARK_SIZE_PX).upcast()
            }
            LifecycleKind::Starting => build_state_mark(SpineState::Working, MARK_SIZE_PX).upcast(),
            LifecycleKind::Failed | LifecycleKind::Unavailable => {
                build_state_mark(SpineState::Failed, MARK_SIZE_PX).upcast()
            }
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
                LifecycleKind::Disconnected => "Remote conversation disconnected",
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

        let remedy = wire_remedy(lc.remedy);
        if (remote && offer != 0) || (!remote && remedy.is_some()) {
            let action_row = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::SM as i32)
                .margin_top(metrics::spacing::XS as i32)
                .build();
            let action_label = checked_text(&lc.action_label);
            let label_text = if action_label.is_empty() {
                match remedy {
                    Some(StartRemedy::Retry) => "Retry",
                    Some(StartRemedy::SetUpProvider) => "Set up provider",
                    None => "Connect",
                }
            } else {
                action_label.as_ref()
            };
            let key_hint = checked_text(&lc.key_hint);
            let pill_content = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing((metrics::spacing::MD - metrics::spacing::PIXEL) as i32)
                .valign(gtk::Align::Center)
                .build();
            let lbl = gtk::Label::builder()
                .label(label_text)
                .single_line_mode(true)
                .css_classes(["minga-agent-remedy-label"])
                .build();
            pill_content.append(&lbl);
            if !key_hint.is_empty() {
                let hint_lbl = gtk::Label::builder()
                    .label(key_hint.as_ref())
                    .single_line_mode(true)
                    .css_classes(["minga-agent-remedy-hint", "monospace"])
                    .build();
                pill_content.append(&hint_lbl);
            }
            let btn = gtk::Button::builder()
                .child(&pill_content)
                .focus_on_click(false)
                .can_focus(false)
                .css_classes(["minga-agent-remedy-btn"])
                .build();
            let accessible = if key_hint.is_empty() {
                label_text.to_string()
            } else {
                format!("[{key_hint}] {label_text}")
            };
            btn.update_property(&[gtk::accessible::Property::Label(&accessible)]);
            btn.set_cursor_from_name(Some("pointer"));
            let sink = self.sink.clone();
            btn.connect_clicked(move |_| {
                if remote {
                    sink.action(GuiAction::SurfaceAction {
                        surface_id: minga_wire::outbound::SURFACE_REMOTE_CONVERSATION,
                        offer,
                        action_id: b"activate_remote".to_vec(),
                        row_id: 0,
                    });
                } else if let Some(remedy) = remedy {
                    sink.action(GuiAction::AgentStartRemedy { remedy });
                }
            });
            action_row.append(&btn);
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
