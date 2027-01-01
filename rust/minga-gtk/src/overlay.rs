//! What the shell shows over everything: a protocol error, and a short notice.
//!
//! **Protocol error.** The BEAM sends `protocol_error` when it refuses this frontend, such as a protocol version it does not speak. Nothing more is decoded, and the window is covered by a card that says so and gives the BEAM's reason, as the macOS app's `ProtocolErrorOverlay` does: the title in the failure colour, the reason under it. The window then closes normally.
//!
//! **Notice.** A one-line message the shell itself owes the user, such as a quit cancelled because a save failed (`ApplicationQuitCoordinator.presentFailure` on macOS). It sits at the bottom of the window and goes with the next key.

use gtk::{gdk, glib, prelude::*};
use gtk4 as gtk;
use minga_wire::outbound::RequestKeyframe;

/// The blocking protocol error card.
pub struct ErrorOverlay {
    root: gtk::Box,
    message: gtk::Label,
}

impl ErrorOverlay {
    pub fn new() -> ErrorOverlay {
        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .halign(gtk::Align::Fill)
            .valign(gtk::Align::Fill)
            .css_classes(["minga-error-scrim"])
            .visible(false)
            .build();
        let card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .halign(gtk::Align::Center)
            .valign(gtk::Align::Center)
            .vexpand(true)
            .css_classes(["minga-fallback", "minga-error-card"])
            .build();
        let title = gtk::Label::builder()
            .label("Protocol error")
            .xalign(0.0)
            .css_classes(["minga-error-title"])
            .build();
        let message = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .selectable(true)
            .css_classes(["minga-fallback-why"])
            .build();
        card.append(&title);
        card.append(&message);
        root.append(&card);
        ErrorOverlay { root, message }
    }

    pub fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    pub fn show(&self, message: &str) {
        let message = if message.is_empty() {
            "The editor core refused this window."
        } else {
            message
        };
        self.message.set_label(message);
        self.root.set_visible(true);
        self.root
            .update_property(&[gtk::accessible::Property::Label(&format!(
                "Protocol error. {message}"
            ))]);
    }

    pub fn hide(&self) {
        if self.root.is_visible() {
            self.root.set_visible(false);
        }
    }
}

impl Default for ErrorOverlay {
    fn default() -> Self {
        Self::new()
    }
}

/// Resynchronization state between a retryable frame rejection and the next committed keyframe.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ResyncState {
    pending: bool,
    terminal_active: bool,
    last_good_frame_seq: u32,
    generation: u32,
    highest_seen_generation: u32,
    rejection: Option<String>,
}

impl ResyncState {
    pub fn pending(&self) -> bool {
        self.pending
    }

    pub fn terminal_active(&self) -> bool {
        self.terminal_active
    }

    pub fn generation(&self) -> u32 {
        self.generation
    }

    pub fn highest_seen_generation(&self) -> u32 {
        self.highest_seen_generation
    }

    pub fn last_good_frame_seq(&self) -> u32 {
        self.last_good_frame_seq
    }

    pub fn rejection(&self) -> Option<&str> {
        self.rejection.as_deref()
    }

    pub fn observe_generation(&mut self, generation: u32) -> bool {
        if generation > self.highest_seen_generation {
            self.highest_seen_generation = generation;
        }
        if self.pending && self.generation < self.highest_seen_generation {
            self.generation = self.highest_seen_generation;
            return true;
        }
        false
    }

    pub fn observe_committed(&mut self, generation: u32, frame_seq: u32) -> bool {
        let mut changed = self.observe_generation(generation);
        if self.last_good_frame_seq != frame_seq {
            self.last_good_frame_seq = frame_seq;
            changed = true;
        }
        changed
    }

    pub fn mark_pending(
        &mut self,
        last_good_frame_seq: u32,
        generation: u32,
        rejection: impl Into<String>,
    ) {
        self.terminal_active = false;
        if generation > self.highest_seen_generation {
            self.highest_seen_generation = generation;
        }
        self.last_good_frame_seq = last_good_frame_seq;
        self.generation = self.highest_seen_generation;
        self.rejection = Some(rejection.into());
        self.pending = true;
    }

    pub fn mark_terminal(&mut self) {
        self.pending = false;
        self.rejection = None;
        self.terminal_active = true;
    }

    pub fn clear_pending(&mut self) {
        self.pending = false;
        self.terminal_active = false;
        self.rejection = None;
    }

    pub fn clear(&mut self) {
        self.pending = false;
        self.terminal_active = false;
        self.last_good_frame_seq = 0;
        self.generation = 0;
        self.highest_seen_generation = 0;
        self.rejection = None;
    }

    pub fn retry_request(&self) -> Option<RequestKeyframe> {
        self.pending.then_some(RequestKeyframe {
            last_good_frame_seq: self.last_good_frame_seq,
            failed_generation: self.generation.max(self.highest_seen_generation),
        })
    }
}

/// Non-blocking bottom-trailing resync badge with manual keyframe retry.
pub struct ResyncOverlay {
    root: gtk::Box,
    label: gtk::Label,
    retry: gtk::Button,
}

impl ResyncOverlay {
    pub fn new(on_retry: impl Fn() + 'static) -> ResyncOverlay {
        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(8)
            .halign(gtk::Align::End)
            .valign(gtk::Align::End)
            .css_classes(["minga-resync-badge"])
            .visible(false)
            .build();
        let label = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .css_classes(["minga-resync-label"])
            .build();
        let retry = gtk::Button::builder()
            .label("Retry")
            .can_focus(true)
            .focusable(true)
            .css_classes(["minga-resync-retry"])
            .build();
        retry.connect_clicked(move |_| on_retry());
        root.append(&label);
        root.append(&retry);
        ResyncOverlay { root, label, retry }
    }

    pub fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    pub fn is_visible(&self) -> bool {
        self.root.is_visible()
    }

    pub fn retry_has_focus(&self) -> bool {
        self.root.is_visible() && self.retry.has_focus()
    }

    pub fn grab_retry_focus(&self) -> bool {
        self.root.is_visible() && self.retry.grab_focus()
    }

    pub fn activate_retry(&self) -> bool {
        if self.root.is_visible() {
            self.retry.emit_clicked();
            true
        } else {
            false
        }
    }

    pub fn activate_focused_retry(&self) -> bool {
        self.retry_has_focus() && self.retry.activate()
    }

    pub fn sync(&self, state: &ResyncState) {
        if !state.pending() {
            self.hide();
            return;
        }
        let text = match state.rejection() {
            Some(reason) => format!("Resyncing generation {}: {reason}", state.generation()),
            None => format!("Resyncing generation {}...", state.generation()),
        };
        self.label.set_label(&text);
        self.root.set_visible(true);
    }

    pub fn hide(&self) -> bool {
        let had_focus = self.retry_has_focus();
        if had_focus && let Some(root) = self.root.root() {
            root.set_focus(None::<&gtk::Widget>);
        }
        if self.root.is_visible() {
            self.root.set_visible(false);
        }
        had_focus
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ResyncKeyAction {
    PropagateToRetry,
    FocusRetry,
    ReturnToEditor,
    None,
}

pub fn resync_key_action(
    resync_visible: bool,
    retry_focused: bool,
    keyval: gdk::Key,
    state: gdk::ModifierType,
) -> ResyncKeyAction {
    if !resync_visible {
        return ResyncKeyAction::None;
    }
    let has_non_shift_mod = state.intersects(
        gdk::ModifierType::CONTROL_MASK
            | gdk::ModifierType::ALT_MASK
            | gdk::ModifierType::SUPER_MASK,
    );
    if has_non_shift_mod {
        return ResyncKeyAction::None;
    }
    let is_tab = keyval == gdk::Key::Tab || keyval == gdk::Key::ISO_Left_Tab;
    let is_activate = matches!(
        keyval,
        gdk::Key::Return | gdk::Key::KP_Enter | gdk::Key::space
    ) && !state.contains(gdk::ModifierType::SHIFT_MASK);
    if retry_focused {
        if is_activate {
            ResyncKeyAction::PropagateToRetry
        } else if is_tab || keyval == gdk::Key::Escape {
            ResyncKeyAction::ReturnToEditor
        } else {
            ResyncKeyAction::None
        }
    } else if is_tab {
        ResyncKeyAction::FocusRetry
    } else {
        ResyncKeyAction::None
    }
}

/// Routes a window Capture-phase key press across shell overlays before focused picker or editor dispatch.
pub fn route_overlay_key_press(
    halted: bool,
    picker_owns_query_input: bool,
    notice: &Notice,
    resync: &ResyncOverlay,
    restore_focus: impl FnOnce(),
    keyval: gdk::Key,
    state: gdk::ModifierType,
) -> Option<glib::Propagation> {
    notice.hide();
    if halted {
        return Some(glib::Propagation::Stop);
    }
    match resync_key_action(resync.is_visible(), resync.retry_has_focus(), keyval, state) {
        ResyncKeyAction::PropagateToRetry => return Some(glib::Propagation::Proceed),
        ResyncKeyAction::FocusRetry => {
            if resync.grab_retry_focus() {
                return Some(glib::Propagation::Stop);
            }
        }
        ResyncKeyAction::ReturnToEditor => {
            restore_focus();
            return Some(glib::Propagation::Stop);
        }
        ResyncKeyAction::None => {}
    }
    if picker_owns_query_input {
        return Some(glib::Propagation::Proceed);
    }
    None
}

/// A one-line notice at the bottom of the window.
#[derive(Clone)]
pub struct Notice {
    label: gtk::Label,
}

impl Notice {
    pub fn new() -> Notice {
        let label = gtk::Label::builder()
            .halign(gtk::Align::Center)
            .valign(gtk::Align::End)
            .wrap(true)
            .css_classes(["minga-notice"])
            .visible(false)
            .build();
        Notice { label }
    }

    pub fn widget(&self) -> gtk::Widget {
        self.label.clone().upcast()
    }

    pub fn show(&self, text: &str) {
        self.label.set_label(text);
        self.label.set_visible(true);
        self.label
            .announce(text, gtk::AccessibleAnnouncementPriority::Medium);
    }

    pub fn hide(&self) {
        if self.label.is_visible() {
            self.label.set_visible(false);
        }
    }
}

impl Default for Notice {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
mod tests {
    use super::ResyncState;
    use minga_wire::outbound::RequestKeyframe;

    #[test]
    fn resync_state_tracks_pending_retry_and_clear() {
        let mut state = ResyncState::default();
        assert!(!state.pending());
        assert_eq!(state.retry_request(), None);

        state.mark_pending(12, 4, "BaseSequenceMismatch");
        assert!(state.pending());
        assert_eq!(state.generation(), 4);
        assert_eq!(state.rejection(), Some("BaseSequenceMismatch"));
        assert_eq!(
            state.retry_request(),
            Some(RequestKeyframe {
                last_good_frame_seq: 12,
                failed_generation: 4,
            })
        );

        state.clear();
        assert!(!state.pending());
        assert_eq!(state.last_good_frame_seq, 0);
        assert_eq!(state.generation(), 0);
        assert_eq!(state.highest_seen_generation(), 0);
        assert_eq!(state.rejection(), None);
        assert_eq!(state.retry_request(), None);
    }

    #[test]
    fn resync_state_advances_out_of_retired_generation() {
        let mut state = ResyncState::default();
        state.mark_pending(4, 3, "BaseSequenceMismatch");
        assert!(state.observe_generation(4));
        assert_eq!(
            state.retry_request(),
            Some(RequestKeyframe {
                last_good_frame_seq: 4,
                failed_generation: 4,
            })
        );

        // Stale rejection for retired generation 2 cannot downgrade failed_generation.
        state.mark_pending(4, 2, "BaseSequenceMismatch");
        assert_eq!(
            state.retry_request(),
            Some(RequestKeyframe {
                last_good_frame_seq: 4,
                failed_generation: 4,
            })
        );

        // Delta commit while pending advances base sequence and generation without clearing.
        assert!(state.observe_committed(5, 8));
        assert_eq!(
            state.retry_request(),
            Some(RequestKeyframe {
                last_good_frame_seq: 8,
                failed_generation: 5,
            })
        );
    }
}
