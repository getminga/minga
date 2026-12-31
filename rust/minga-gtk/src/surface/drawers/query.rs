//! The inline query entry and its Clear button share one native input lifetime.

use std::cell::{Cell, RefCell};
use std::num::NonZeroU64;
use std::rc::Rc;

use gtk::prelude::*;
use gtk::{gdk, glib};
use gtk4 as gtk;
use minga_wire::generated::enums::{StructuredListControlKind, StructuredListSurface};
use minga_wire::generated::messages::GuiStructuredList;

use super::{
    Actions, CONTROL_ACTIVE, CONTROL_DISABLED, connect_button, safe_text, toggle_class,
    widget_has_focus,
};
use crate::style::metrics::spacing;

/// Older list types bind their query to rows. A snapshot field is mounted for one
/// exact filter offer, or mounted read-only when there is no offer.
#[derive(Clone, Copy)]
enum QueryOffer {
    Rows,
    Snapshot(Option<NonZeroU64>),
}

impl QueryOffer {
    fn current(self, actions: &Actions) -> Option<NonZeroU64> {
        match self {
            Self::Rows => NonZeroU64::new(actions.offer.get()),
            Self::Snapshot(offer) => {
                offer.filter(|&offer| actions.admitted_filter_offer() == Some(offer))
            }
        }
    }

    fn is_snapshot(self) -> bool {
        matches!(self, Self::Snapshot(_))
    }
}

#[derive(Default)]
struct QueryText {
    active: Cell<bool>,
    suppress_change: Cell<bool>,
    pending: RefCell<Option<String>>,
    last_sent_row_offer: Cell<u64>,
}

impl QueryText {
    fn reset(&self) {
        self.active.set(false);
        self.forget_draft();
    }

    fn forget_draft(&self) {
        *self.pending.borrow_mut() = None;
        self.last_sent_row_offer.set(0);
    }

    fn set_text(&self, entry: &gtk::Entry, text: &str) {
        if entry.text().as_str() != text {
            self.suppress_change.set(true);
            entry.set_text(text);
            self.suppress_change.set(false);
        }
    }

    fn finish(
        &self,
        entry: &gtk::Entry,
        actions: &Actions,
        target: QueryOffer,
        only_if_active: bool,
    ) {
        if let Some(offer) = target.current(actions)
            && (self.active.replace(false) || !only_if_active)
        {
            actions.send_for_offer(offer.get(), b"finish_filter".to_vec(), 0);
            self.disable_retired_entry(entry, actions);
        }
    }

    fn clear(&self, entry: &gtk::Entry, actions: &Actions, offer: NonZeroU64) {
        self.reset();
        self.set_text(entry, "");
        actions.send_for_offer(offer.get(), b"clear_filter".to_vec(), 0);
        self.disable_retired_entry(entry, actions);
    }

    fn disable_retired_entry(&self, entry: &gtk::Entry, actions: &Actions) {
        if actions.surface == StructuredListSurface::SnapshotDrawer
            && actions.admitted_filter_offer().is_none()
            && let Some(host) = entry.parent()
        {
            host.set_sensitive(false);
        }
    }
}

struct MountedQuery {
    target: QueryOffer,
    entry: gtk::Entry,
    clear: gtk::Button,
    text: Rc<QueryText>,
}

impl MountedQuery {
    fn new(actions: &Rc<Actions>, target: QueryOffer) -> Self {
        let text = Rc::new(QueryText::default());
        let entry = gtk::Entry::builder()
            .hexpand(true)
            .placeholder_text("Filter...")
            .css_classes(["minga-structured-list-query-entry"])
            .build();
        let clear = gtk::Button::builder()
            .label("×")
            .focus_on_click(false)
            .css_classes(["minga-structured-list-pill"])
            .build();

        {
            let actions = Rc::clone(actions);
            let draft = Rc::clone(&text);
            entry.connect_changed(move |entry| {
                let Some(offer) = target.current(&actions) else {
                    return;
                };
                if draft.suppress_change.get()
                    || (target.is_snapshot() && !widget_has_focus(entry.upcast_ref()))
                {
                    return;
                }
                let value = entry.text().to_string();
                *draft.pending.borrow_mut() = Some(value.clone());
                if !target.is_snapshot() {
                    draft.last_sent_row_offer.set(offer.get());
                }
                actions.send_payload_for_offer(
                    offer.get(),
                    b"set_query".to_vec(),
                    0,
                    0,
                    value.into_bytes(),
                );
            });
        }
        {
            let actions = Rc::clone(actions);
            let text = Rc::clone(&text);
            entry.connect_activate(move |entry| text.finish(entry, &actions, target, true));
        }
        let focus = gtk::EventControllerFocus::new();
        if target.is_snapshot() {
            let actions = Rc::clone(actions);
            let text = Rc::clone(&text);
            focus.connect_enter(move |_| {
                if target.current(&actions).is_some() {
                    text.active.set(true);
                }
            });
        }
        {
            let actions = Rc::clone(actions);
            let text = Rc::clone(&text);
            focus.connect_leave(move |controller| {
                if let Some(entry) = controller.widget().and_downcast::<gtk::Entry>() {
                    text.finish(&entry, &actions, target, true);
                }
            });
        }
        entry.add_controller(focus);

        let keys = gtk::EventControllerKey::new();
        keys.set_propagation_phase(gtk::PropagationPhase::Capture);
        {
            let actions = Rc::clone(actions);
            keys.connect_key_pressed(move |_, keyval, _, state| {
                if target.current(&actions).is_none() {
                    return glib::Propagation::Proceed;
                }
                let Some(action_id) = navigation_action(keyval, state) else {
                    return glib::Propagation::Proceed;
                };
                // Navigation uses the currently painted rows, not the mounted filter token.
                actions.send_for_offer(actions.offer.get(), action_id.to_vec(), 0);
                glib::Propagation::Stop
            });
        }
        entry.add_controller(keys);

        {
            let capture_actions = Rc::clone(actions);
            let actions = Rc::clone(actions);
            let text = Rc::clone(&text);
            let entry = entry.clone();
            connect_button(
                &clear,
                move || {
                    target
                        .current(&capture_actions)
                        .map(|offer| (offer.get(), 0))
                },
                move |pressed, _| {
                    if let Some(offer) = target
                        .current(&actions)
                        .filter(|offer| offer.get() == pressed)
                    {
                        text.clear(&entry, &actions, offer);
                    }
                },
            );
        }
        Self {
            target,
            entry,
            clear,
            text,
        }
    }

    fn append_to(&self, host: &gtk::Box) {
        host.append(&self.entry);
        host.append(&self.clear);
    }
}

pub(super) struct QueryView {
    host: gtk::Box,
    mounted: RefCell<MountedQuery>,
    actions: Rc<Actions>,
}

impl QueryView {
    pub(super) fn new(actions: &Rc<Actions>) -> Self {
        let host = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(spacing::XS as i32)
            .visible(false)
            .css_classes(["minga-structured-list-query"])
            .build();
        let target = if actions.surface == StructuredListSurface::SnapshotDrawer {
            QueryOffer::Snapshot(None)
        } else {
            QueryOffer::Rows
        };
        let mounted = MountedQuery::new(actions, target);
        mounted.append_to(&host);
        Self {
            host,
            mounted: RefCell::new(mounted),
            actions: Rc::clone(actions),
        }
    }

    pub(super) fn widget(&self) -> &gtk::Box {
        &self.host
    }

    pub(super) fn mount_filter_offer(&self, offer: Option<NonZeroU64>) {
        if self.actions.filter_offer.get() == offer {
            return;
        }
        // Revoke before focus-out and unparenting. Pending GTK clipboard reads
        // or button animations can keep the old widgets alive after removal.
        self.actions.filter_offer.set(None);
        if self.focused()
            && let Some(root) = self.host.root()
        {
            root.set_focus(None::<&gtk::Widget>);
        }
        let next = MountedQuery::new(&self.actions, QueryOffer::Snapshot(offer));
        let previous = self.mounted.replace(next);
        self.host.remove(&previous.entry);
        self.host.remove(&previous.clear);
        self.mounted.borrow().append_to(&self.host);
        self.actions.filter_offer.set(offer);
    }

    pub(super) fn focused(&self) -> bool {
        self.host.is_visible() && widget_has_focus(self.mounted.borrow().entry.upcast_ref())
    }

    pub(super) fn finish_filter(&self) {
        let query = self.mounted.borrow();
        query
            .text
            .finish(&query.entry, &self.actions, query.target, false);
    }

    pub(super) fn clear_filter(&self) {
        let query = self.mounted.borrow();
        if let Some(offer) = query.target.current(&self.actions) {
            query.text.clear(&query.entry, &self.actions, offer);
        }
    }

    pub(super) fn hide(&self) {
        self.host.set_visible(false);
        self.mounted.borrow().text.reset();
    }

    pub(super) fn present(&self, drawer: &GuiStructuredList) {
        let Some(control) = drawer
            .controls
            .iter()
            .find(|c| c.kind == StructuredListControlKind::Filter && c.action_id == b"set_query")
        else {
            self.hide();
            return;
        };

        let query = self.mounted.borrow();
        let is_snapshot = query.target.is_snapshot();
        let live_offer = query.target.current(&self.actions);
        let retired = matches!(query.target, QueryOffer::Snapshot(Some(_))) && live_offer.is_none();
        let enabled =
            control.flags & CONTROL_DISABLED == 0 && (!is_snapshot || live_offer.is_some());
        let native_focus = is_snapshot
            && enabled
            && self.host.is_visible()
            && widget_has_focus(query.entry.upcast_ref());
        let active = control.flags & CONTROL_ACTIVE != 0 && (!is_snapshot || enabled);
        let was_active = query.text.active.replace(active || native_focus);
        toggle_class(
            &self.host,
            "minga-structured-list-query-focused",
            (active || native_focus) && drawer.focused != 0,
        );
        let show = active || !control.value.is_empty() || is_snapshot;
        self.host.set_visible(show);
        if is_snapshot {
            self.host.set_sensitive(enabled);
        } else {
            query.entry.set_sensitive(enabled);
        }
        query
            .entry
            .update_property(&[gtk::accessible::Property::Label(
                safe_text(&control.accessibility_label).as_ref(),
            )]);
        if show && !retired {
            let next = safe_text(&control.value);
            let resend = {
                let mut pending = query.text.pending.borrow_mut();
                match pending.as_deref() {
                    Some(draft) if draft == next.as_ref() => {
                        *pending = None;
                        query.text.last_sent_row_offer.set(0);
                        None
                    }
                    Some(draft)
                        if !is_snapshot
                            && drawer.offer != 0
                            && drawer.offer != query.text.last_sent_row_offer.get() =>
                    {
                        query.text.last_sent_row_offer.set(drawer.offer);
                        Some(draft.as_bytes().to_vec())
                    }
                    Some(_) => None,
                    None => {
                        query.text.set_text(&query.entry, next.as_ref());
                        None
                    }
                }
            };
            if let Some(draft) = resend {
                self.actions.send_payload_for_offer(
                    drawer.offer,
                    b"set_query".to_vec(),
                    0,
                    0,
                    draft,
                );
            }
        } else if !show {
            query.text.forget_draft();
        }
        // Restore committed text before explicitly requesting native focus.
        // A row refresh leaves the same field editor and IME untouched.
        if !was_active && active && drawer.focused != 0 && !native_focus {
            query.entry.grab_focus();
        }
    }
}

fn navigation_action(key: gdk::Key, modifiers: gdk::ModifierType) -> Option<&'static [u8]> {
    use gdk::ModifierType as Mod;

    if modifiers.intersects(Mod::ALT_MASK | Mod::SUPER_MASK) {
        return None;
    }
    if modifiers.contains(Mod::CONTROL_MASK) {
        match key {
            gdk::Key::j | gdk::Key::J | gdk::Key::n | gdk::Key::N => Some(b"select_next"),
            gdk::Key::k | gdk::Key::K | gdk::Key::p | gdk::Key::P => Some(b"select_prev"),
            _ => None,
        }
    } else if !modifiers.contains(Mod::SHIFT_MASK) {
        match key {
            gdk::Key::Down => Some(b"select_next"),
            gdk::Key::Up => Some(b"select_prev"),
            _ => None,
        }
    } else {
        None
    }
}
