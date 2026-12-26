//! Window-level `New project` modal dialog (`gui_new_project_modal`, `0xBD`; `Chrome_Home_Dialog.dc.html`; `docs/design/anatomy.md`).
//!
//! Mounted directly on the shell's root `gtk::Overlay` so it renders cleanly over `*home*` or any open editor buffer whenever `SPC p n` (`⌃⇧N` on Linux CUA) opens `:project_new`. Emits `GuiAction::SurfaceActionPayload` (`"change"`) and `GuiAction::SurfaceAction` (`"submit"`, `"cancel"`) with `SURFACE_NEW_PROJECT_MODAL = 193` and `SINGLETON_OFFER = 1`, with zero local state mutation.

use std::cell::{Cell, RefCell};
use std::rc::{Rc, Weak};

use gtk::prelude::*;
use gtk::{cairo, gdk, gio, glib, pango};
use gtk4 as gtk;
use minga_model::design_tokens::ColorRole;
use minga_wire::generated::messages::GuiNewProjectModal;
use minga_wire::outbound::{GuiAction, SINGLETON_OFFER, SURFACE_NEW_PROJECT_MODAL};

use super::agent_approval_card::WrapFlow;
use super::home::build_orbit_mark;
use super::picker::{PickerQueryReconciler, adopted_caret_position};
use super::which_key::is_light_rgb;
use crate::shell::chrome::Chrome;
use crate::shell::intents::IntentSink;
use crate::style::metrics;

const DIALOG_TOP_OFFSET_PX: i32 = 42;
const DIALOG_OPTICAL_CENTER_Y: f64 = 0.35;

/// Logical state rendered inside the `New project` dialog body.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ModalVisualState {
    Hidden,
    ValidPreview,
    ExistingGit,
    Submitting,
    Error,
}

/// Classifies the wire payload into its single visual state.
pub fn modal_visual_state(modal: Option<&GuiNewProjectModal>) -> ModalVisualState {
    let Some(modal) = modal else {
        return ModalVisualState::Hidden;
    };
    if modal.visible == 0 {
        return ModalVisualState::Hidden;
    }
    if modal.submitting != 0 {
        return ModalVisualState::Submitting;
    }
    if !modal.error.is_empty() {
        return ModalVisualState::Error;
    }
    if modal.is_existing_git != 0 {
        return ModalVisualState::ExistingGit;
    }
    ModalVisualState::ValidPreview
}

/// Outbound `GuiAction` for editing the dialog path field.
pub fn change_action(edit_seq: u32, path_text: impl Into<Vec<u8>>) -> GuiAction {
    GuiAction::SurfaceActionPayload {
        surface_id: SURFACE_NEW_PROJECT_MODAL,
        offer: SINGLETON_OFFER,
        action_id: b"change".to_vec(),
        row_id: 0,
        aux_id: u64::from(edit_seq),
        payload: path_text.into(),
    }
}

/// Outbound `GuiAction` for submitting the dialog.
pub fn submit_action() -> GuiAction {
    GuiAction::SurfaceAction {
        surface_id: SURFACE_NEW_PROJECT_MODAL,
        offer: SINGLETON_OFFER,
        action_id: b"submit".to_vec(),
        row_id: 0,
    }
}

/// Outbound `GuiAction` for cancelling/dismissing the dialog.
pub fn cancel_action() -> GuiAction {
    GuiAction::SurfaceAction {
        surface_id: SURFACE_NEW_PROJECT_MODAL,
        offer: SINGLETON_OFFER,
        action_id: b"cancel".to_vec(),
        row_id: 0,
    }
}

fn decode_utf8(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).into_owned()
}

fn clear_box(container: &gtk::Box) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
}

/// Target dialog card width inside an overlay of `overlay_width`, capped at `DIALOG_MAX_WIDTH_PX` (560 px) with 20 px side insets when room allows.
pub fn dialog_target_width(overlay_width: i32) -> i32 {
    let max_w = metrics::home::DIALOG_MAX_WIDTH_PX as i32;
    let two_insets = (2 * metrics::spacing::XXL) as i32;
    if overlay_width > two_insets {
        (overlay_width - two_insets).min(max_w)
    } else {
        overlay_width.clamp(0, max_w)
    }
}

/// Computed overlay rectangle for the `New project` dialog card.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DialogFrame {
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}

/// Optical dialog placement rectangle inside `(overlay_width, overlay_height)` for a measured card size `(card_width, card_height)`.
///
/// Centers horizontally, targets an optical vertical center at 35% of viewport height with at least 42 px top offset when room allows, and clamps within the viewport so narrow or short layouts never clip off-screen.
pub fn dialog_frame(
    overlay_width: i32,
    overlay_height: i32,
    card_width: i32,
    card_height: i32,
    min_width: i32,
    min_height: i32,
) -> DialogFrame {
    let width = card_width.clamp(min_width, overlay_width.max(min_width));
    let height = card_height.clamp(min_height, overlay_height.max(min_height));
    let x = ((overlay_width - width) / 2).max(0);
    let max_y = (overlay_height - height).max(0);
    let min_top = DIALOG_TOP_OFFSET_PX.min(max_y / 2);
    let optical_y = ((f64::from(overlay_height) * DIALOG_OPTICAL_CENTER_Y)
        - (f64::from(height) / 2.0))
        .round() as i32;
    let y = optical_y.clamp(min_top, max_y);
    DialogFrame {
        x,
        y,
        width,
        height,
    }
}

/// Window-level `New project` modal dialog overlay.
pub struct NewProjectModal {
    inner: Rc<ModalInner>,
}

struct ModalInner {
    sink: IntentSink,
    root: gtk::Overlay,
    card_scroll: gtk::ScrolledWindow,
    card: gtk::Box,
    title_label: gtk::Label,
    entry: gtk::Entry,
    body_content: gtk::Box,
    cancel_btn: gtk::Button,
    cancel_box: gtk::Box,
    submit_btn: gtk::Button,
    submit_box: gtk::Box,
    applying_text: Cell<bool>,
    path_reconciler: RefCell<PickerQueryReconciler>,
    last_adopted_path: RefCell<String>,
    composing: Cell<bool>,
    submitting: Cell<bool>,
    can_submit: Cell<bool>,
    last_modal: RefCell<Option<GuiNewProjectModal>>,
}

impl NewProjectModal {
    pub fn new(sink: IntentSink) -> NewProjectModal {
        let root = gtk::Overlay::builder()
            .hexpand(true)
            .vexpand(true)
            .halign(gtk::Align::Fill)
            .valign(gtk::Align::Fill)
            .css_classes(["minga-new-project-scrim"])
            .visible(false)
            .build();

        // Clickable backdrop behind the card dismisses the dialog.
        let backdrop = gtk::Box::builder().hexpand(true).vexpand(true).build();
        root.set_child(Some(&backdrop));

        let card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .css_classes(["minga-new-project-card"])
            .accessible_role(gtk::AccessibleRole::Dialog)
            .build();
        card.update_property(&[
            gtk::accessible::Property::Label("New project"),
            gtk::accessible::Property::Modal(true),
        ]);

        // 40 px header with title + monospace path Entry
        let header = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .css_classes(["minga-new-project-header"])
            .build();
        let title_label = gtk::Label::builder()
            .label("New project ›")
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(["minga-new-project-title"])
            .build();
        let entry = gtk::Entry::builder()
            .hexpand(true)
            .width_chars(1)
            .css_classes(["minga-new-project-entry"])
            .build();
        entry.update_property(&[gtk::accessible::Property::Label("Project path")]);
        header.append(&title_label);
        header.append(&entry);

        // Plain surface body with 16 px padding
        let body = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::home::LEFT_STACK_GAP_PX as i32)
            .css_classes(["minga-new-project-body"])
            .build();
        let body_content = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::MD as i32)
            .build();

        let footer = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .halign(gtk::Align::Fill)
            .css_classes(["minga-new-project-footer"])
            .build();
        let spacer = gtk::Box::builder().hexpand(true).build();

        let cancel_btn = gtk::Button::builder()
            .css_classes(["minga-new-project-btn"])
            .build();
        let cancel_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        cancel_btn.set_child(Some(&cancel_box));

        let submit_btn = gtk::Button::builder()
            .css_classes(["minga-new-project-primary"])
            .build();
        let submit_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        submit_btn.set_child(Some(&submit_box));

        footer.append(&spacer);
        footer.append(&cancel_btn);
        footer.append(&submit_btn);

        body.append(&body_content);
        body.append(&footer);

        card.append(&header);
        card.append(&body);

        let card_scroll = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Automatic)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .propagate_natural_width(true)
            .propagate_natural_height(true)
            .min_content_width(0)
            .min_content_height(0)
            .focusable(false)
            .overflow(gtk::Overflow::Hidden)
            .halign(gtk::Align::Start)
            .valign(gtk::Align::Start)
            .child(&card)
            .build();
        root.add_overlay(&card_scroll);

        let inner = Rc::new(ModalInner {
            sink,
            root,
            card_scroll,
            card,
            title_label,
            entry,
            body_content,
            cancel_btn,
            cancel_box,
            submit_btn,
            submit_box,
            applying_text: Cell::new(false),
            path_reconciler: RefCell::new(PickerQueryReconciler::new()),
            last_adopted_path: RefCell::new(String::new()),
            composing: Cell::new(false),
            submitting: Cell::new(false),
            can_submit: Cell::new(false),
            last_modal: RefCell::new(None),
        });

        inner.connect_signals(&backdrop);
        NewProjectModal { inner }
    }

    /// Root overlay widget mounted at window level above panes, drawers, and modeline.
    pub fn widget(&self) -> gtk::Widget {
        self.inner.root.clone().upcast()
    }

    /// Path input entry widget inside the modal header.
    pub fn entry(&self) -> &gtk::Entry {
        &self.inner.entry
    }

    /// Returns true while the path entry or its internal `gtk::Text` delegate owns GTK focus.
    pub fn entry_has_focus(&self) -> bool {
        self.inner.root.is_visible() && entry_has_focus(&self.inner.entry)
    }

    /// Returns true while GTK focus sits on the modal's path entry (including its delegate) or action buttons.
    pub fn focus_inside(&self) -> bool {
        self.inner.root.is_visible()
            && (entry_has_focus(&self.inner.entry)
                || self.inner.cancel_btn.has_focus()
                || self.inner.submit_btn.has_focus())
    }

    /// Returns true while the dialog is in its submitting state.
    pub fn is_submitting(&self) -> bool {
        self.inner.submitting.get()
    }

    /// Moves GTK focus onto the dialog path entry and places the caret at the end.
    pub fn grab_entry_focus(&self) -> bool {
        if self.inner.root.is_visible()
            && !self.inner.submitting.get()
            && !entry_has_focus(&self.inner.entry)
        {
            let focused = self.inner.entry.grab_focus();
            if focused {
                let end = self.inner.entry.text_length() as i32;
                self.inner.entry.set_position(end);
            }
            focused
        } else {
            false
        }
    }

    /// Returns true while the dialog is visible (it owns all keyboard input while open).
    pub fn owns_input(&self) -> bool {
        self.inner.root.is_visible()
    }

    /// Handles a window-level key press while the modal is open so no keys leak to surfaces behind it.
    /// Returns `None` when hidden.
    pub fn route_key_press(
        &self,
        keyval: gdk::Key,
        state: gdk::ModifierType,
    ) -> Option<glib::Propagation> {
        self.inner.route_key_press(keyval, state)
    }

    /// Updates dialog visibility and content from the latest published `Chrome`.
    pub fn present(&self, chrome: &Chrome) {
        let is_light = chrome
            .theme()
            .color(ColorRole::Surface.slot())
            .is_some_and(is_light_rgb);
        if is_light {
            self.inner.root.add_css_class("minga-light-theme");
        } else {
            self.inner.root.remove_css_class("minga-light-theme");
        }

        let modal = chrome.new_project_modal();
        let state = modal_visual_state(modal);
        if state == ModalVisualState::Hidden {
            if self.inner.root.is_visible() {
                if entry_has_focus(&self.inner.entry)
                    && let Some(root) = self.inner.root.root()
                {
                    root.set_focus(None::<&gtk::Widget>);
                }
                self.inner.card.set_visible(false);
                self.inner.root.set_visible(false);
            }
            self.inner.composing.set(false);
            self.inner.submitting.set(false);
            self.inner.can_submit.set(false);
            self.inner.path_reconciler.borrow_mut().reset();
            self.inner.last_adopted_path.borrow_mut().clear();
            self.inner.last_modal.borrow_mut().take();
            return;
        }
        let Some(modal) = modal else {
            return;
        };
        let was_visible = self.inner.root.is_visible();
        let was_submitting = self.inner.submitting.get();
        if !was_visible {
            self.inner.card.set_visible(true);
            self.inner.root.set_visible(true);
        }
        let changed = self.inner.last_modal.borrow().as_ref() != Some(modal);
        if changed {
            self.inner.render(modal, state);
            *self.inner.last_modal.borrow_mut() = Some(modal.clone());
        }
        if (!was_visible || was_submitting)
            && modal.submitting == 0
            && !entry_has_focus(&self.inner.entry)
            && self.inner.entry.grab_focus()
        {
            let end = self.inner.entry.text_length() as i32;
            self.inner.entry.set_position(end);
        }
    }
}

fn entry_has_focus(entry: &gtk::Entry) -> bool {
    entry.has_focus() || entry.delegate().is_some_and(|d| d.has_focus())
}

fn copy_entry_selection(entry: &gtk::Entry) {
    if let Some((start, end)) = entry.selection_bounds() {
        let s = start.min(end) as usize;
        let e = start.max(end) as usize;
        let text: String = entry
            .text()
            .chars()
            .skip(s)
            .take(e.saturating_sub(s))
            .collect();
        if !text.is_empty() {
            entry.clipboard().set_text(&text);
        }
    }
}

fn paste_into_entry(weak: Weak<ModalInner>) {
    let Some(inner) = weak.upgrade() else {
        return;
    };
    inner
        .entry
        .clipboard()
        .read_text_async(None::<&gio::Cancellable>, move |res| {
            let Some(inner) = weak.upgrade() else {
                return;
            };
            if !inner.root.is_visible() || inner.submitting.get() || !entry_has_focus(&inner.entry)
            {
                return;
            }
            if let Ok(Some(text)) = res {
                let clean: String = text.chars().filter(|&c| c != '\r' && c != '\n').collect();
                if !clean.is_empty() {
                    if let Some((start, end)) = inner.entry.selection_bounds() {
                        inner.entry.delete_text(start.min(end), start.max(end));
                    }
                    let mut pos = inner.entry.position();
                    inner.entry.insert_text(&clean, &mut pos);
                    inner.entry.set_position(pos);
                }
            }
        });
}

impl ModalInner {
    fn connect_signals(self: &Rc<Self>, backdrop: &gtk::Box) {
        let card_scroll_w = self.card_scroll.upcast_ref::<gtk::Widget>().downgrade();
        let card_w = self.card.downgrade();
        self.root.connect_get_child_position(move |overlay, child| {
            let target = card_scroll_w.upgrade()?;
            if child != &target {
                return None;
            }
            let card = card_w.upgrade()?;
            if !card.is_visible() {
                return None;
            }
            let overlay_w = overlay.width();
            let overlay_h = overlay.height();
            if overlay_w <= 0 || overlay_h <= 0 {
                return None;
            }
            let target_w = dialog_target_width(overlay_w);
            let (card_min_w, _, _, _) = card.measure(gtk::Orientation::Horizontal, -1);
            let measure_w = target_w.max(card_min_w);
            let (card_min_h, card_nat_h, _, _) =
                card.measure(gtk::Orientation::Vertical, measure_w);
            let card_h = card_nat_h.max(card_min_h);
            let (scroll_min_w, _, _, _) = child.measure(gtk::Orientation::Horizontal, -1);
            let alloc_w = target_w.clamp(scroll_min_w, overlay_w.max(scroll_min_w));
            let (scroll_min_h, _, _, _) = child.measure(gtk::Orientation::Vertical, alloc_w);
            let frame = dialog_frame(
                overlay_w,
                overlay_h,
                alloc_w,
                card_h,
                scroll_min_w,
                scroll_min_h,
            );
            Some(gdk::Rectangle::new(
                frame.x,
                frame.y,
                frame.width,
                frame.height,
            ))
        });

        // Click outside the card cancels the dialog.
        let click = gtk::GestureClick::new();
        let weak: Weak<ModalInner> = Rc::downgrade(self);
        click.connect_released(move |_, _, _, _| {
            if let Some(inner) = weak.upgrade() {
                inner.sink.action(cancel_action());
            }
        });
        backdrop.add_controller(click);

        // Preedit tracking on entry's internal gtk::Text delegate
        if let Some(delegate) = self.entry.delegate()
            && let Ok(text_widget) = delegate.downcast::<gtk::Text>()
        {
            let weak: Weak<ModalInner> = Rc::downgrade(self);
            text_widget.connect_preedit_changed(move |_, preedit| {
                if let Some(inner) = weak.upgrade() {
                    inner.composing.set(!preedit.is_empty());
                }
            });
            let focus_ctrl = gtk::EventControllerFocus::new();
            let weak = Rc::downgrade(self);
            focus_ctrl.connect_leave(move |_| {
                if let Some(inner) = weak.upgrade() {
                    inner.composing.set(false);
                }
            });
            text_widget.add_controller(focus_ctrl);
        }

        // Path edits -> surface_action_payload "change" with edit_seq in aux_id
        let weak = Rc::downgrade(self);
        self.entry.connect_changed(move |entry| {
            let Some(inner) = weak.upgrade() else {
                return;
            };
            if inner.applying_text.get() || inner.submitting.get() {
                return;
            }
            let text = entry.text();
            let text_str = text.as_str();
            let mut next = inner.path_reconciler.borrow().clone();
            let Some(edit) = next.record_local_edit(text_str) else {
                inner.revert_entry_to_last(text_str);
                return;
            };
            if inner
                .sink
                .action(change_action(edit.sequence, text_str.as_bytes().to_vec()))
            {
                *inner.path_reconciler.borrow_mut() = next;
            } else {
                inner.revert_entry_to_last(text_str);
            }
        });

        // Modal Capture-phase key handling on root: Escape / Ctrl-G cancels from anywhere inside the modal,
        // Return submits only while the path entry has focus, and keys never leak behind the dialog.
        let key_ctrl = gtk::EventControllerKey::new();
        key_ctrl.set_propagation_phase(gtk::PropagationPhase::Capture);
        let weak = Rc::downgrade(self);
        key_ctrl.connect_key_pressed(move |_, keyval, _, state| {
            let Some(inner) = weak.upgrade() else {
                return glib::Propagation::Proceed;
            };
            inner
                .route_key_press(keyval, state)
                .unwrap_or(glib::Propagation::Proceed)
        });
        self.root.add_controller(key_ctrl);

        let weak = Rc::downgrade(self);
        self.cancel_btn.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade() {
                inner.sink.action(cancel_action());
            }
        });

        let weak = Rc::downgrade(self);
        self.submit_btn.connect_clicked(move |_| {
            if let Some(inner) = weak.upgrade()
                && !inner.submitting.get()
                && inner.can_submit.get()
            {
                inner.submit();
            }
        });
    }

    fn revert_entry_to_last(&self, current: &str) {
        let revert = self.last_adopted_path.borrow().clone();
        let prev_pos = self.entry.position();
        let caret = adopted_caret_position(prev_pos, current, &revert);
        self.applying_text.set(true);
        self.entry.set_text(&revert);
        self.entry.set_position(caret);
        self.applying_text.set(false);
    }

    fn submit(&self) {
        self.sink.action(submit_action());
    }

    fn route_key_press(
        self: &Rc<Self>,
        keyval: gdk::Key,
        state: gdk::ModifierType,
    ) -> Option<glib::Propagation> {
        if !self.root.is_visible() {
            return None;
        }
        if entry_has_focus(&self.entry) && self.composing.get() {
            return Some(glib::Propagation::Proceed);
        }
        let is_ctrl_g = matches!(keyval, gdk::Key::g | gdk::Key::G)
            && state.contains(gdk::ModifierType::CONTROL_MASK)
            && !state.intersects(gdk::ModifierType::ALT_MASK | gdk::ModifierType::SUPER_MASK);
        if keyval == gdk::Key::Escape || is_ctrl_g {
            self.sink.action(cancel_action());
            return Some(glib::Propagation::Stop);
        }
        if entry_has_focus(&self.entry) {
            if matches!(keyval, gdk::Key::Return | gdk::Key::KP_Enter) {
                if !self.submitting.get() {
                    self.submit();
                }
                return Some(glib::Propagation::Stop);
            }
            let is_ctrl_shift = state
                .contains(gdk::ModifierType::CONTROL_MASK | gdk::ModifierType::SHIFT_MASK)
                && !state.intersects(gdk::ModifierType::ALT_MASK | gdk::ModifierType::SUPER_MASK);
            if is_ctrl_shift && matches!(keyval, gdk::Key::c | gdk::Key::C) {
                copy_entry_selection(&self.entry);
                return Some(glib::Propagation::Stop);
            }
            if is_ctrl_shift && matches!(keyval, gdk::Key::v | gdk::Key::V) {
                if !self.submitting.get() {
                    paste_into_entry(Rc::downgrade(self));
                }
                return Some(glib::Propagation::Stop);
            }
            return Some(glib::Propagation::Proceed);
        }
        if self.cancel_btn.has_focus() || self.submit_btn.has_focus() {
            return Some(glib::Propagation::Proceed);
        }
        // When focus is outside modal widgets (for example while `entry` is insensitive during submitting),
        // swallow keys so nothing leaks behind the modal to the editor.
        Some(glib::Propagation::Stop)
    }

    fn render(&self, modal: &GuiNewProjectModal, state: ModalVisualState) {
        let path_text = decode_utf8(&modal.path_text);
        let Some(adopted) = self.path_reconciler.borrow_mut().reconcile(
            modal.generation,
            modal.acknowledged_edit_seq,
            &path_text,
        ) else {
            return;
        };

        self.card.remove_css_class("minga-new-project-error");
        self.card.remove_css_class("minga-new-project-submitting");
        match state {
            ModalVisualState::Error => self.card.add_css_class("minga-new-project-error"),
            ModalVisualState::Submitting => self.card.add_css_class("minga-new-project-submitting"),
            _ => {}
        }

        let title = decode_utf8(&modal.title);
        let title = if title.is_empty() {
            "New project".to_string()
        } else {
            title
        };
        self.title_label.set_label(&format!("{title} ›"));

        let is_submitting = state == ModalVisualState::Submitting;
        *self.last_adopted_path.borrow_mut() = adopted.clone();
        let current = self.entry.text();
        if current.as_str() != adopted {
            let prev_pos = self.entry.position();
            let caret = adopted_caret_position(prev_pos, current.as_str(), &adopted);
            self.applying_text.set(true);
            self.entry.set_text(&adopted);
            self.entry.set_position(caret);
            self.applying_text.set(false);
        }
        if is_submitting {
            self.composing.set(false);
        }
        self.submitting.set(is_submitting);
        self.can_submit.set(modal.can_submit != 0 && !is_submitting);
        self.entry.set_sensitive(!is_submitting);

        clear_box(&self.body_content);
        let resolved = decode_utf8(&modal.resolved_path);
        let status_text = decode_utf8(&modal.status_text);
        let create_hint = decode_utf8(&modal.create_hint);
        let error_text = decode_utf8(&modal.error);

        match state {
            ModalVisualState::Error => {
                let banner = gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .spacing(metrics::spacing::MD as i32)
                    .valign(gtk::Align::Center)
                    .css_classes(["minga-new-project-banner", "minga-new-project-banner-error"])
                    .build();
                banner.append(&build_error_icon());
                banner.append(
                    &gtk::Label::builder()
                        .label(&error_text)
                        .xalign(0.0)
                        .wrap(true)
                        .wrap_mode(pango::WrapMode::WordChar)
                        .hexpand(true)
                        .build(),
                );
                self.body_content.append(&banner);
            }
            ModalVisualState::Submitting => {
                let text = if status_text.is_empty() {
                    "Creating directory and initializing git repository…".to_string()
                } else {
                    status_text
                };
                let banner = gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .spacing(metrics::spacing::MD as i32)
                    .valign(gtk::Align::Center)
                    .css_classes([
                        "minga-new-project-banner",
                        "minga-new-project-banner-submitting",
                    ])
                    .build();
                banner.append(&build_orbit_mark(
                    metrics::home::STATE_MARK_SIZE_PX as i32,
                    "minga-role-minga",
                ));
                banner.append(
                    &gtk::Label::builder()
                        .label(&text)
                        .xalign(0.0)
                        .wrap(true)
                        .wrap_mode(pango::WrapMode::WordChar)
                        .hexpand(true)
                        .build(),
                );
                self.body_content.append(&banner);
            }
            ModalVisualState::ExistingGit => {
                let text = if status_text.is_empty() {
                    format!("Existing git repository found at {resolved}.")
                } else {
                    status_text
                };
                let banner = gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .spacing(metrics::spacing::MD as i32)
                    .valign(gtk::Align::Center)
                    .css_classes([
                        "minga-new-project-banner",
                        "minga-new-project-banner-existing",
                    ])
                    .build();
                let dot = gtk::Box::builder()
                    .valign(gtk::Align::Center)
                    .css_classes(["minga-new-project-dot-done"])
                    .build();
                banner.append(&dot);
                banner.append(
                    &gtk::Label::builder()
                        .label(&text)
                        .xalign(0.0)
                        .wrap(true)
                        .wrap_mode(pango::WrapMode::WordChar)
                        .hexpand(true)
                        .build(),
                );
                self.body_content.append(&banner);
                if !create_hint.is_empty() {
                    self.body_content.append(
                        &gtk::Label::builder()
                            .label(&create_hint)
                            .xalign(0.0)
                            .wrap(true)
                            .wrap_mode(pango::WrapMode::WordChar)
                            .css_classes(["minga-new-project-hint"])
                            .build(),
                    );
                }
            }
            ModalVisualState::ValidPreview => {
                if !resolved.is_empty() || !modal.steps.is_empty() {
                    let preview_box = gtk::Box::builder()
                        .orientation(gtk::Orientation::Vertical)
                        .spacing(metrics::spacing::MD as i32)
                        .css_classes(["minga-new-project-preview-box"])
                        .build();
                    if !resolved.is_empty() {
                        let preview_lbl = gtk::Label::builder()
                            .label(format!("Creates {resolved}"))
                            .xalign(0.0)
                            .wrap(true)
                            .wrap_mode(pango::WrapMode::WordChar)
                            .css_classes(["minga-new-project-preview"])
                            .build();
                        preview_box.append(&preview_lbl);
                    }
                    if !modal.steps.is_empty() {
                        let steps_row =
                            WrapFlow::new(metrics::spacing::SM as i32, metrics::spacing::SM as i32);
                        for step in &modal.steps {
                            let lbl = gtk::Label::builder()
                                .label(decode_utf8(&step.label))
                                .xalign(0.0)
                                .wrap(true)
                                .wrap_mode(pango::WrapMode::WordChar)
                                .css_classes(["minga-new-project-step"])
                                .build();
                            steps_row.append(&lbl);
                        }
                        preview_box.append(&steps_row);
                    }
                    self.body_content.append(&preview_box);
                }
            }
            ModalVisualState::Hidden => {}
        }

        // Cancel button (label-before-key, plain inline mono key)
        clear_box(&self.cancel_box);
        let cancel_label = {
            let l = decode_utf8(&modal.cancel_label);
            if l.is_empty() {
                "Cancel".to_string()
            } else {
                l
            }
        };
        let cancel_key = decode_utf8(&modal.cancel_key).to_lowercase();
        self.cancel_box.append(
            &gtk::Label::builder()
                .label(&cancel_label)
                .single_line_mode(true)
                .build(),
        );
        if !cancel_key.is_empty() {
            self.cancel_box.append(
                &gtk::Label::builder()
                    .label(&cancel_key)
                    .single_line_mode(true)
                    .css_classes(["minga-new-project-cancel-key"])
                    .build(),
            );
        }

        // Primary submit button (label-before-key, disabled while invalid or submitting)
        clear_box(&self.submit_box);
        let submit_label = {
            let l = decode_utf8(&modal.submit_label);
            if l.is_empty() {
                "Create project".to_string()
            } else {
                l
            }
        };
        let submit_key = decode_utf8(&modal.submit_key);
        self.submit_box.append(
            &gtk::Label::builder()
                .label(&submit_label)
                .single_line_mode(true)
                .build(),
        );
        if !submit_key.is_empty() && !is_submitting {
            self.submit_box.append(
                &gtk::Label::builder()
                    .label(&submit_key)
                    .single_line_mode(true)
                    .css_classes(["minga-new-project-key"])
                    .build(),
            );
        }
        self.submit_btn
            .set_sensitive(modal.can_submit != 0 && !is_submitting);
    }
}

fn build_error_icon() -> gtk::DrawingArea {
    let size = metrics::home::ROW_ICON_SIZE_PX as i32;
    let area = gtk::DrawingArea::builder()
        .content_width(size)
        .content_height(size)
        .halign(gtk::Align::Center)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .css_classes(["minga-role-failure"])
        .build();
    area.set_draw_func(|widget, cr, w, h| {
        let c = widget.color();
        cr.set_source_rgba(
            f64::from(c.red()),
            f64::from(c.green()),
            f64::from(c.blue()),
            f64::from(c.alpha()),
        );
        let (cx, cy) = (f64::from(w) / 2.0, f64::from(h) / 2.0);
        let half = cx.min(cy);
        cr.set_line_width(1.4 * (half / 8.0));
        cr.set_line_cap(cairo::LineCap::Round);
        cr.arc(cx, cy, 5.5 * (half / 8.0), 0.0, std::f64::consts::TAU);
        let _ = cr.stroke();
        let arm = 2.3 * (half / 8.0);
        cr.move_to(cx - arm, cy - arm);
        cr.line_to(cx + arm, cy + arm);
        cr.move_to(cx + arm, cy - arm);
        cr.line_to(cx - arm, cy + arm);
        let _ = cr.stroke();
    });
    area
}

#[cfg(test)]
mod tests {
    use super::*;
    use minga_wire::generated::messages::NewProjectStep;

    #[test]
    fn modal_visual_state_covers_hidden_valid_existing_submitting_and_error() {
        assert_eq!(modal_visual_state(None), ModalVisualState::Hidden);
        assert_eq!(
            modal_visual_state(Some(&GuiNewProjectModal::default())),
            ModalVisualState::Hidden
        );

        let valid = GuiNewProjectModal {
            visible: 1,
            can_submit: 1,
            title: b"New project".to_vec(),
            path_text: b"~/code/pulse-cli".to_vec(),
            resolved_path: b"~/code/pulse-cli".to_vec(),
            submit_label: b"Create project".to_vec(),
            submit_key: "↩".as_bytes().to_vec(),
            cancel_label: b"Cancel".to_vec(),
            cancel_key: b"Esc".to_vec(),
            steps: vec![
                NewProjectStep {
                    label: b"1. mkdir -p".to_vec(),
                },
                NewProjectStep {
                    label: b"2. git init".to_vec(),
                },
                NewProjectStep {
                    label: b"3. Register and open Home".to_vec(),
                },
            ],
            ..GuiNewProjectModal::default()
        };
        assert_eq!(
            modal_visual_state(Some(&valid)),
            ModalVisualState::ValidPreview
        );

        let existing = GuiNewProjectModal {
            is_existing_git: 1,
            ..valid.clone()
        };
        assert_eq!(
            modal_visual_state(Some(&existing)),
            ModalVisualState::ExistingGit
        );

        let submitting = GuiNewProjectModal {
            submitting: 1,
            can_submit: 0,
            ..valid.clone()
        };
        assert_eq!(
            modal_visual_state(Some(&submitting)),
            ModalVisualState::Submitting
        );

        let error = GuiNewProjectModal {
            error: b"Pick a dedicated subfolder instead of ~.".to_vec(),
            can_submit: 0,
            ..valid
        };
        assert_eq!(modal_visual_state(Some(&error)), ModalVisualState::Error);
    }

    #[test]
    fn outbound_modal_actions_match_wire_variants() {
        assert_eq!(
            change_action(7, b"~/code/app".to_vec()),
            GuiAction::SurfaceActionPayload {
                surface_id: SURFACE_NEW_PROJECT_MODAL,
                offer: SINGLETON_OFFER,
                action_id: b"change".to_vec(),
                row_id: 0,
                aux_id: 7,
                payload: b"~/code/app".to_vec(),
            }
        );
        assert_eq!(
            submit_action(),
            GuiAction::SurfaceAction {
                surface_id: SURFACE_NEW_PROJECT_MODAL,
                offer: SINGLETON_OFFER,
                action_id: b"submit".to_vec(),
                row_id: 0,
            }
        );
        assert_eq!(
            cancel_action(),
            GuiAction::SurfaceAction {
                surface_id: SURFACE_NEW_PROJECT_MODAL,
                offer: SINGLETON_OFFER,
                action_id: b"cancel".to_vec(),
                row_id: 0,
            }
        );
    }

    #[test]
    fn dialog_target_width_respects_max_width_and_narrow_insets() {
        assert_eq!(dialog_target_width(1080), 560);
        assert_eq!(dialog_target_width(600), 560);
        assert_eq!(dialog_target_width(480), 440);
        assert_eq!(dialog_target_width(320), 280);
        assert_eq!(dialog_target_width(240), 200);
        assert_eq!(dialog_target_width(36), 36);
        assert_eq!(dialog_target_width(0), 0);
    }

    #[test]
    fn dialog_frame_recenters_by_card_height_and_clamps_to_viewport() {
        let preview = dialog_frame(1080, 720, 560, 220, 0, 0);
        let existing = dialog_frame(1080, 720, 560, 260, 0, 0);
        let submitting = dialog_frame(1080, 720, 560, 170, 0, 0);
        let error = dialog_frame(1080, 720, 560, 190, 0, 0);

        for rect in [&preview, &existing, &submitting, &error] {
            assert_eq!(rect.x, 260);
            assert_eq!(rect.width, 560);
            let center_y = rect.y + rect.height / 2;
            assert!(
                (center_y - 252).abs() <= 1,
                "expected optical center ~252, got {center_y}"
            );
        }
        assert!(existing.y < preview.y);
        assert!(preview.y < error.y);
        assert!(error.y < submitting.y);

        let medium_short = dialog_frame(400, 360, 360, 220, 0, 0);
        assert_eq!(
            medium_short,
            DialogFrame {
                x: 20,
                y: 42,
                width: 360,
                height: 220,
            }
        );

        let tight = dialog_frame(320, 250, 280, 220, 0, 0);
        assert_eq!(
            tight,
            DialogFrame {
                x: 20,
                y: 15,
                width: 280,
                height: 220,
            }
        );
        assert!(tight.y + tight.height <= 250);

        let overflow = dialog_frame(240, 160, 200, 250, 0, 0);
        assert_eq!(
            overflow,
            DialogFrame {
                x: 20,
                y: 0,
                width: 200,
                height: 160,
            }
        );
    }
}
