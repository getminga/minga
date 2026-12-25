//! Window-level `New project` modal dialog (`gui_new_project_modal`, `0xBD`; `Chrome_Home_Dialog.dc.html`; `docs/design/anatomy.md`).
//!
//! Mounted directly on the shell's root `gtk::Overlay` so it renders cleanly over `*home*` or any open editor buffer whenever `SPC p n` (`⌃⇧N` on Linux CUA) opens `:project_new`. Emits `GuiAction::SurfaceActionPayload` (`"change"`) and `GuiAction::SurfaceAction` (`"submit"`, `"cancel"`) with `SURFACE_NEW_PROJECT_MODAL = 193` and `SINGLETON_OFFER = 1`, with zero local state mutation.

use std::cell::{Cell, RefCell};
use std::rc::{Rc, Weak};

use gtk::prelude::*;
use gtk::{cairo, gdk, gio, glib};
use gtk4 as gtk;
use minga_model::design_tokens::ColorRole;
use minga_wire::generated::messages::GuiNewProjectModal;
use minga_wire::outbound::{GuiAction, SINGLETON_OFFER, SURFACE_NEW_PROJECT_MODAL};

use super::home::build_orbit_mark;
use super::picker::{PickerQueryReconciler, adopted_caret_position};
use super::which_key::is_light_rgb;
use crate::shell::chrome::Chrome;
use crate::shell::intents::IntentSink;
use crate::style::metrics;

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

/// Window-level `New project` modal dialog overlay.
pub struct NewProjectModal {
    inner: Rc<ModalInner>,
}

struct ModalInner {
    sink: IntentSink,
    root: gtk::Overlay,
    card_wrap: gtk::Box,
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

        let card_wrap = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .halign(gtk::Align::Center)
            .valign(gtk::Align::Start)
            .margin_top(42)
            .margin_start(metrics::spacing::XXL as i32)
            .margin_end(metrics::spacing::XXL as i32)
            .build();

        let card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .width_request(metrics::home::DIALOG_MAX_WIDTH_PX as i32)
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
            .css_classes(["minga-new-project-title"])
            .build();
        let entry = gtk::Entry::builder()
            .hexpand(true)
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
        card_wrap.append(&card);
        root.add_overlay(&card_wrap);

        // Non-targeting sizer caps dialog width to min(560px, window_width - 40px) for narrow panes.
        let sizer = gtk::DrawingArea::builder()
            .hexpand(true)
            .vexpand(true)
            .can_target(false)
            .focusable(false)
            .accessible_role(gtk::AccessibleRole::Presentation)
            .build();
        root.add_overlay(&sizer);

        let inner = Rc::new(ModalInner {
            sink,
            root,
            card_wrap,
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

        inner.connect_signals(&backdrop, &sizer);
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
    fn connect_signals(self: &Rc<Self>, backdrop: &gtk::Box, sizer: &gtk::DrawingArea) {
        let weak: Weak<ModalInner> = Rc::downgrade(self);
        sizer.connect_resize(move |_, width, height| {
            if let Some(inner) = weak.upgrade()
                && width > 0
            {
                let max_w = metrics::home::DIALOG_MAX_WIDTH_PX as i32;
                let inset = (2 * metrics::spacing::XXL) as i32;
                let target_w = (width - inset).clamp(0, max_w);
                inner.card.set_width_request(target_w);
                if height > 0 {
                    let card_h = if inner.card.height() > 0 {
                        f64::from(inner.card.height())
                    } else {
                        190.0
                    };
                    let top = ((f64::from(height) * 0.35) - (card_h / 2.0)).max(42.0) as i32;
                    inner.card_wrap.set_margin_top(top);
                }
            }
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

        let path_text = decode_utf8(&modal.path_text);
        let is_submitting = state == ModalVisualState::Submitting;
        let adopted = self.path_reconciler.borrow_mut().reconcile(
            modal.generation,
            modal.acknowledged_edit_seq,
            &path_text,
        );
        if let Some(adopted) = adopted {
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
                        .build(),
                );
                self.body_content.append(&banner);
                if !create_hint.is_empty() {
                    self.body_content.append(
                        &gtk::Label::builder()
                            .label(&create_hint)
                            .xalign(0.0)
                            .wrap(true)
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
                            .css_classes(["minga-new-project-preview"])
                            .build();
                        preview_box.append(&preview_lbl);
                    }
                    if !modal.steps.is_empty() {
                        let steps_row = gtk::Box::builder()
                            .orientation(gtk::Orientation::Horizontal)
                            .spacing(metrics::spacing::SM as i32)
                            .build();
                        for step in &modal.steps {
                            let lbl = gtk::Label::builder()
                                .label(decode_utf8(&step.label))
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
}
