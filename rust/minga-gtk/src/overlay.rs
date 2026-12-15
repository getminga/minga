//! What the shell shows over everything: a protocol error, and a short notice.
//!
//! **Protocol error.** The BEAM sends `protocol_error` when it refuses this frontend, such as a protocol version it does not speak. Nothing more is decoded, and the window is covered by a card that says so and gives the BEAM's reason, as the macOS app's `ProtocolErrorOverlay` does: the title in the failure colour, the reason under it. The window then closes normally.
//!
//! **Notice.** A one-line message the shell itself owes the user, such as a quit cancelled because a save failed (`ApplicationQuitCoordinator.presentFailure` on macOS). It sits at the bottom of the window and goes with the next key.

use gtk::prelude::*;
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

/// Resynchronization state between a retryable frame rejection and the next committed keyframe.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ResyncState {
    pending: bool,
    last_good_frame_seq: u32,
    generation: u32,
    rejection: Option<String>,
}

impl ResyncState {
    pub fn pending(&self) -> bool {
        self.pending
    }

    pub fn generation(&self) -> u32 {
        self.generation
    }

    pub fn rejection(&self) -> Option<&str> {
        self.rejection.as_deref()
    }

    pub fn mark_pending(
        &mut self,
        last_good_frame_seq: u32,
        generation: u32,
        rejection: impl Into<String>,
    ) {
        self.last_good_frame_seq = last_good_frame_seq;
        self.generation = generation;
        self.rejection = Some(rejection.into());
        self.pending = true;
    }

    pub fn clear(&mut self) {
        self.pending = false;
        self.last_good_frame_seq = 0;
        self.generation = 0;
        self.rejection = None;
    }

    pub fn retry_request(&self) -> Option<RequestKeyframe> {
        self.pending.then_some(RequestKeyframe {
            last_good_frame_seq: self.last_good_frame_seq,
            failed_generation: self.generation,
        })
    }
}

/// Non-blocking bottom-trailing resync badge with manual keyframe retry.
pub struct ResyncOverlay {
    root: gtk::Box,
    label: gtk::Label,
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
            .css_classes(["minga-resync-retry"])
            .build();
        retry.connect_clicked(move |_| on_retry());
        root.append(&label);
        root.append(&retry);
        ResyncOverlay { root, label }
    }

    pub fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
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

    pub fn hide(&self) {
        if self.root.is_visible() {
            self.root.set_visible(false);
        }
    }
}

/// A one-line notice at the bottom of the window.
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
        assert_eq!(state.rejection(), None);
        assert_eq!(state.retry_request(), None);
    }
}
