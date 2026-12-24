//! In-app notifications, above the modeline or bottom drawer. The editor owns the list, the actions, and when each card leaves.

use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::sync::Arc;

use gtk::prelude::*;
use gtk::{gdk, glib, pango};
use gtk4 as gtk;
use minga_model::design_tokens::SpineState;
use minga_wire::generated::enums::NotificationLevel;
use minga_wire::generated::messages::NotificationCard;
use minga_wire::outbound::GuiAction;

use super::agent::pane_label::{MARK_SIZE_PX, build_state_mark};
use super::notification_layout::{
    CardClick, Footer, MESSAGES_ACTION, StackMetrics, VIEW_MESSAGES_COMMAND, card_shape,
    stack_frame, stack_width,
};
use super::popups::close_button;
use super::{IntentSink, Presented, Surface, SurfaceKind};
use crate::editor::columns::checked_text;
use crate::style::{metrics::spacing, motion};

const VISIBLE_LIMIT: usize = 3;
const STACK: StackMetrics = StackMetrics {
    card_width: 360,
    inset: spacing::XL as i32,
    gap: spacing::MD as i32,
    max_height: 440,
};
const TRANSITION_MS: u32 = 160;

/// Aligns the stack to the editor's trailing rail, above drawers.
pub fn anchor_stack(pane: &gtk::Overlay, stack: &gtk::Widget, overlaid_drawers: Vec<gtk::Widget>) {
    let stack = stack.downgrade();
    pane.connect_get_child_position(move |pane, child| {
        if !stack.upgrade().is_some_and(|stack| child == &stack) {
            return None;
        }
        // Split drawers already end the pane. Fallback drawers overlay it and are allocated before the stack.
        let drawer_top = overlaid_drawers
            .iter()
            .filter(|drawer| drawer.should_layout())
            .filter_map(|drawer| drawer.compute_bounds(pane))
            .filter(|bounds| bounds.height() > 0.0)
            .map(|bounds| bounds.y().floor() as i32)
            .min();
        let width = stack_width(pane.width(), STACK);
        let (_, natural, _, _) = child.measure(gtk::Orientation::Vertical, width);
        let frame = stack_frame(pane.width(), pane.height(), drawer_top, natural, STACK);
        Some(gdk::Rectangle::new(
            frame.x,
            frame.y,
            frame.width,
            frame.height,
        ))
    });
}

/// Presents the editor's in-app notices as a stack of native controls.
pub struct NotificationStack {
    root: gtk::Box,
    list: gtk::Box,
    more: gtk::Button,
    more_label: gtk::Label,
    presented: Rc<RefCell<Presentation>>,
    sink: IntentSink,
}

#[derive(Default)]
struct Presentation {
    snapshot: Arc<[NotificationCard]>,
    cards: Vec<CardView>,
}

struct CardView {
    reveal: gtk::Revealer,
    time: gtk::Label,
}

impl NotificationStack {
    pub fn new(sink: IntentSink) -> Self {
        let more_label = gtk::Label::new(None);
        let more = button_with_key(&more_label, "SPC b m", "minga-notification-more");
        more.set_halign(gtk::Align::End);
        more.set_tooltip_text(Some("Open Messages"));
        more.connect_clicked({
            let sink = sink.clone();
            move |_| {
                sink.action(GuiAction::ExecuteCommand {
                    name: VIEW_MESSAGES_COMMAND.to_vec(),
                });
            }
        });
        let list = gtk::Box::new(gtk::Orientation::Vertical, spacing::MD as i32);
        let scroll = gtk::ScrolledWindow::builder()
            .child(&list)
            .can_focus(false)
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::External)
            .propagate_natural_width(true)
            .propagate_natural_height(true)
            .build();
        // If the pane is short, show the newest cards first. The wheel can reach the older ones.
        scroll.vadjustment().connect_changed(|adjustment| {
            adjustment.set_value(adjustment.upper() - adjustment.page_size());
        });
        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(spacing::MD as i32)
            .visible(false)
            .accessible_role(gtk::AccessibleRole::Group)
            .build();
        root.append(&more);
        root.append(&scroll);
        root.update_property(&[gtk::accessible::Property::Label("In-app notifications")]);

        let presented = Rc::new(RefCell::new(Presentation::default()));
        let weak = Rc::downgrade(&presented);
        glib::timeout_add_seconds_local(30, move || {
            let Some(presented) = weak.upgrade() else {
                return glib::ControlFlow::Break;
            };
            let presented = presented.borrow();
            for (card, notice) in presented.cards.iter().zip(visible(&presented.snapshot)) {
                show_time(&card.time, notice.updated_at);
            }
            glib::ControlFlow::Continue
        });
        Self {
            root,
            list,
            more,
            more_label,
            presented,
            sink,
        }
    }
}

impl Surface for NotificationStack {
    fn kind(&self) -> SurfaceKind {
        SurfaceKind::Notifications
    }

    fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    fn present(&self, model: Presented<'_>) {
        let incoming = model.chrome.notifications();
        let mut presented = self.presented.borrow_mut();
        if Arc::ptr_eq(incoming, &presented.snapshot) {
            return;
        }
        let before = Arc::clone(&presented.snapshot);
        presented.snapshot = Arc::clone(incoming);
        self.root.set_visible(!incoming.is_empty());
        let hidden = incoming.len().saturating_sub(VISIBLE_LIMIT);
        self.more.set_visible(hidden != 0);
        if hidden != 0 && incoming.len() != before.len() {
            self.more_label.set_label(&format!("+{hidden} more"));
        }
        if visible(incoming) == visible(&before) {
            return;
        }

        let mut old_cards = std::mem::take(&mut presented.cards)
            .into_iter()
            .zip(visible(&before))
            .collect::<Vec<_>>();
        let mut previous = None;
        for notice in visible(incoming) {
            let card =
                if let Some(index) = old_cards.iter().position(|(_, old)| old.id == notice.id) {
                    let (existing, old) = old_cards.swap_remove(index);
                    if old == notice {
                        self.list
                            .reorder_child_after(&existing.reveal, previous.as_ref());
                        existing
                    } else {
                        self.list.remove(&existing.reveal);
                        let card = build_card(notice, &self.sink, false);
                        self.list
                            .insert_child_after(&card.reveal, previous.as_ref());
                        card.reveal.set_reveal_child(true);
                        card
                    }
                } else {
                    let card = build_card(notice, &self.sink, !motion::reduce_motion());
                    self.list
                        .insert_child_after(&card.reveal, previous.as_ref());
                    card.reveal.set_reveal_child(true);
                    if before.iter().all(|old| old.id != notice.id) {
                        card.reveal.announce(
                            &checked_text(&notice.title),
                            gtk::AccessibleAnnouncementPriority::Medium,
                        );
                    }
                    card
                };
            previous = Some(card.reveal.clone());
            presented.cards.push(card);
        }
        // Dismissal releases its slot on the same commit. A folded card can return on the very next frame.
        for (old, _) in old_cards {
            self.list.remove(&old.reveal);
        }
    }
}

fn visible(notices: &[NotificationCard]) -> &[NotificationCard] {
    &notices[notices.len().saturating_sub(VISIBLE_LIMIT)..]
}

fn build_card(notice: &NotificationCard, sink: &IntentSink, animate: bool) -> CardView {
    let shape = card_shape(
        notice.flags,
        notice.actions.iter().map(|action| action.id.as_slice()),
    );
    let level = match notice.level {
        NotificationLevel::Error => "minga-notification-error",
        NotificationLevel::Warning => "minga-notification-warning",
        NotificationLevel::Success => "minga-notification-success",
        NotificationLevel::Progress => "minga-notification-progress",
        NotificationLevel::Info => "minga-notification-info",
    };
    let card = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(spacing::MD as i32)
        .css_classes(["minga-notification", level])
        .accessible_role(if notice.level == NotificationLevel::Error {
            gtk::AccessibleRole::Alert
        } else {
            gtk::AccessibleRole::Group
        })
        .build();
    let header = gtk::Box::new(gtk::Orientation::Horizontal, spacing::MD as i32);
    header.append(&severity_mark(notice.level));
    let text = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(spacing::HAIRLINE as i32)
        .hexpand(true)
        .css_classes(["minga-notification-content"])
        .build();
    let title_row = gtk::Box::new(gtk::Orientation::Horizontal, spacing::SM as i32);
    let title = gtk::Label::builder()
        .label(checked_text(&notice.title).as_ref())
        .xalign(0.0)
        .wrap(true)
        .wrap_mode(pango::WrapMode::WordChar)
        .accessible_role(gtk::AccessibleRole::Heading)
        .css_classes(["minga-text-emphasis", "minga-notification-title"])
        .build();
    title_row.append(&title);
    if notice.repeat_count > 1 {
        let repeated = gtk::Label::new(Some(&format!("×{}", notice.repeat_count)));
        repeated.add_css_class("monospace");
        repeated.add_css_class("minga-muted");
        repeated.add_css_class("minga-text-small");
        title_row.append(&repeated);
    }
    text.append(&title_row);
    let time = gtk::Label::new(None);
    if shape.metadata {
        let metadata = gtk::Box::new(gtk::Orientation::Horizontal, spacing::XS as i32);
        metadata.add_css_class("minga-text-caption");
        metadata.add_css_class("minga-muted");
        if !notice.source.is_empty() {
            let source = gtk::Label::new(Some(&checked_text(&notice.source)));
            source.set_ellipsize(pango::EllipsizeMode::End);
            metadata.append(&source);
            metadata.append(&gtk::Label::new(Some("·")));
        }
        show_time(&time, notice.updated_at);
        metadata.append(&time);
        text.append(&metadata);
    }
    let body = (!notice.body.is_empty()).then(|| {
        gtk::Label::builder()
            .label(checked_text(&notice.body).as_ref())
            .xalign(0.0)
            .wrap(true)
            .wrap_mode(pango::WrapMode::WordChar)
            .css_classes(["minga-notification-content"])
            .build()
    });
    if shape.body_beside_title
        && let Some(body) = &body
    {
        body.add_css_class("minga-notification-reason");
        text.append(body);
    }
    header.append(&text);
    if shape.dismissible {
        let close = close_button("Dismiss notification");
        close.add_css_class("minga-notification-close");
        close.set_valign(gtk::Align::Start);
        close.update_property(&[gtk::accessible::Property::Description(&checked_text(
            &notice.title,
        ))]);
        let id = notice.id.clone();
        let sink = sink.clone();
        close.connect_clicked(move |_| {
            sink.action(GuiAction::NotificationDismiss { id: id.clone() });
        });
        header.append(&close);
    }
    card.append(&header);
    if !shape.body_beside_title
        && let Some(body) = &body
    {
        card.append(body);
    }
    match shape.footer {
        Footer::None => {}
        Footer::Chips => card.append(&chip_footer(notice, sink)),
        Footer::Flow => card.append(&flow_actions(&card, notice, sink)),
    }
    // A card with a Messages action opens it from its footer button; `flow_actions` wires that click.
    if let CardClick::Command(name) = shape.click {
        let request = GuiAction::ExecuteCommand {
            name: name.to_vec(),
        };
        let sink = sink.clone();
        connect_open_messages(&card, b"", move || {
            sink.action(request.clone());
        });
    }
    if animate {
        card.add_css_class("minga-notification-enter");
    }
    let reveal = gtk::Revealer::builder()
        .child(&card)
        .transition_duration(if animate { TRANSITION_MS } else { 0 })
        .transition_type(gtk::RevealerTransitionType::SlideLeft)
        .build();
    CardView { reveal, time }
}

/// The older layout: the actions wrap under the body, each with its key beside its label.
fn flow_actions(card: &gtk::Box, notice: &NotificationCard, sink: &IntentSink) -> gtk::FlowBox {
    let actions = gtk::FlowBox::builder()
        .selection_mode(gtk::SelectionMode::None)
        .column_spacing(spacing::SM)
        .row_spacing(spacing::XS)
        .can_focus(false)
        .build();
    for action in &notice.actions {
        let label = gtk::Label::new(Some(&checked_text(&action.label)));
        let button = button_with_key(
            &label,
            &checked_text(&action.key),
            "minga-notification-action",
        );
        let request = GuiAction::NotificationAction {
            id: notice.id.clone(),
            action_id: action.id.clone(),
        };
        let sink = sink.clone();
        button.connect_clicked(move |_| {
            sink.action(request.clone());
        });
        actions.insert(&button, -1);
        if action.id == MESSAGES_ACTION {
            let button = button.downgrade();
            connect_open_messages(card, &action.key, move || {
                if let Some(button) = button.upgrade() {
                    button.emit_clicked();
                }
            });
        }
    }
    actions
}

/// The error card's footer: under a rule, each action as a right-aligned button with a plain trailing shortcut (`docs/design/anatomy.md`, "Error card").
fn chip_footer(notice: &NotificationCard, sink: &IntentSink) -> gtk::Box {
    let footer = gtk::Box::new(gtk::Orientation::Vertical, spacing::MD as i32);
    let rule = gtk::Separator::new(gtk::Orientation::Horizontal);
    rule.add_css_class("minga-notification-rule");
    footer.append(&rule);
    let row = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(spacing::SM as i32)
        .halign(gtk::Align::End)
        .build();
    for action in &notice.actions {
        let inner = gtk::Box::new(gtk::Orientation::Horizontal, spacing::MD as i32);
        let label = gtk::Label::new(Some(&checked_text(&action.label)));
        label.add_css_class("minga-text-small");
        label.add_css_class("minga-notification-chip-label");
        inner.append(&label);
        let key = checked_text(&action.key);
        if !key.is_empty() {
            let key_lbl = gtk::Label::new(Some(&key));
            key_lbl.add_css_class("monospace");
            key_lbl.add_css_class("minga-text-small");
            key_lbl.add_css_class("minga-notification-key");
            inner.append(&key_lbl);
        }
        let button = gtk::Button::builder()
            .child(&inner)
            .can_focus(false)
            .focus_on_click(false)
            .css_classes(["minga-notification-chip"])
            .build();
        button.set_cursor_from_name(Some("pointer"));
        let label_text = checked_text(&action.label);
        if key.is_empty() {
            button.set_tooltip_text(Some(&label_text));
        } else {
            button.set_tooltip_text(Some(&format!("{label_text} · {key}")));
        }
        let request = GuiAction::NotificationAction {
            id: notice.id.clone(),
            action_id: action.id.clone(),
        };
        let sink = sink.clone();
        button.connect_clicked(move |_| {
            sink.action(request.clone());
        });
        row.append(&button);
    }
    footer.append(&row);
    footer
}

fn button_with_key(label: &gtk::Label, key: &str, class: &str) -> gtk::Button {
    let inner = gtk::Box::new(gtk::Orientation::Horizontal, spacing::MD as i32);
    inner.add_css_class("minga-text-small");
    label.set_wrap(true);
    label.set_wrap_mode(pango::WrapMode::WordChar);
    label.set_xalign(0.0);
    inner.append(label);
    if !key.is_empty() {
        let hint = gtk::Label::new(Some(key));
        hint.add_css_class("minga-notification-key");
        hint.add_css_class("monospace");
        hint.add_css_class("minga-text-small");
        hint.set_wrap(true);
        hint.set_wrap_mode(pango::WrapMode::WordChar);
        hint.set_xalign(0.0);
        inner.append(&hint);
    }
    let button = gtk::Button::builder()
        .child(&inner)
        .can_focus(false)
        .focus_on_click(false)
        .css_classes([class])
        .build();
    button.set_cursor_from_name(Some("pointer"));
    button
}

fn connect_open_messages(card: &gtk::Box, key: &[u8], open: impl Fn() + 'static) {
    card.add_css_class("minga-notification-opens-messages");
    card.set_cursor_from_name(Some("pointer"));
    let key = checked_text(key);
    if key.is_empty() {
        card.set_tooltip_text(Some("Open in Messages"));
    } else {
        card.set_tooltip_text(Some(&format!("Open in Messages · {key}")));
    }
    let gesture = gtk::GestureClick::builder().button(1).build();
    let press = Rc::new(Cell::new(None));
    gesture.connect_pressed({
        let press = Rc::clone(&press);
        move |gesture, count, x, y| {
            let started_on_card = count == 1
                && gesture
                    .widget()
                    .is_some_and(|card| is_card_body(&card, x, y));
            press.set(started_on_card.then_some((x as i32, y as i32)));
        }
    });
    gesture.connect_cancel({
        let press = Rc::clone(&press);
        move |_, _| press.set(None)
    });
    let motion = gtk::EventControllerMotion::new();
    motion.connect_motion({
        let press = Rc::clone(&press);
        move |motion, x, y| {
            if let Some((start_x, start_y)) = press.get()
                && let Some(card) = motion.widget()
                && card.drag_check_threshold(start_x, start_y, x as i32, y as i32)
            {
                press.set(None);
            }
        }
    });
    motion.connect_leave({
        let press = Rc::clone(&press);
        move |_| press.set(None)
    });
    card.add_controller(motion);
    gesture.connect_released(move |gesture, _, x, y| {
        let Some((start_x, start_y)) = press.take() else {
            return;
        };
        if let Some(card) = gesture.widget()
            && !card.drag_check_threshold(start_x, start_y, x as i32, y as i32)
            && is_card_body(&card, x, y)
        {
            open();
        }
    });
    card.add_controller(gesture);
}

fn is_card_body(card: &gtk::Widget, x: f64, y: f64) -> bool {
    card.pick(x, y, gtk::PickFlags::DEFAULT)
        .is_some_and(|target| {
            !target.is::<gtk::Button>() && target.ancestor(gtk::Button::static_type()).is_none()
        })
}

fn severity_mark(level: NotificationLevel) -> gtk::Widget {
    let state = match level {
        NotificationLevel::Error => Some(SpineState::Failed),
        NotificationLevel::Progress => Some(SpineState::Working),
        _ => None,
    };
    if let Some(state) = state {
        let mark = build_state_mark(state, MARK_SIZE_PX);
        mark.set_valign(gtk::Align::Start);
        return mark.upcast();
    }
    let symbol = match level {
        NotificationLevel::Warning => "dialog-warning-symbolic",
        NotificationLevel::Success => "emblem-ok-symbolic",
        _ => "dialog-information-symbolic",
    };
    gtk::Image::builder()
        .icon_name(symbol)
        .valign(gtk::Align::Start)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .build()
        .upcast()
}

fn show_time(label: &gtk::Label, updated_at: u64) {
    let now = glib::real_time().max(0) as u64 / 1_000_000;
    let age = now.saturating_sub(updated_at);
    if age < 60 {
        label.set_label("now");
    } else {
        let text = if age < 3_600 {
            format!("{}m ago", age / 60)
        } else if age < 86_400 {
            format!("{}h ago", age / 3_600)
        } else {
            format!("{}d ago", age / 86_400)
        };
        label.set_label(&text);
    }
}
