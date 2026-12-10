//! What the shell shows over everything: a protocol error, and a short notice.
//!
//! **Protocol error.** The BEAM sends `protocol_error` when it refuses this frontend, such as a protocol version it does not speak. Nothing more is decoded, and the window is covered by a card that says so and gives the BEAM's reason, as the macOS app's `ProtocolErrorOverlay` does: the title in the failure colour, the reason under it. The window then closes normally.
//!
//! **Notice.** A one-line message the shell itself owes the user, such as a quit cancelled because a save failed (`ApplicationQuitCoordinator.presentFailure` on macOS). It sits at the bottom of the window and goes with the next key.

use gtk::prelude::*;
use gtk4 as gtk;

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
