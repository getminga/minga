//! Popup fallbacks. Keys still go to the BEAM, and close buttons use the same dismiss actions as the drawn popups on macOS.

use gtk::prelude::*;
use gtk4 as gtk;
use minga_wire::outbound::GuiAction;

use super::fallback::{Fallback, WHY};
use super::{IntentSink, Presented, Surface, SurfaceKind};

/// The surfaces this module owns.
pub const KINDS: [SurfaceKind; 4] = [
    SurfaceKind::Hover,
    SurfaceKind::SignatureHelp,
    SurfaceKind::FloatPopup,
    SurfaceKind::Completion,
];

pub struct Popup {
    kind: SurfaceKind,
    fallback: Fallback,
}

impl Popup {
    /// One of [`KINDS`].
    pub fn new(kind: SurfaceKind, sink: IntentSink) -> Popup {
        debug_assert!(KINDS.contains(&kind));
        let fallback = match kind {
            SurfaceKind::FloatPopup => {
                let close = close_button("Close popup");
                close.connect_clicked(move |_| {
                    sink.action(GuiAction::FloatPopupDismiss);
                });
                Fallback::popup_card(kind, WHY, Some(&close))
            }
            _ => Fallback::popup_card(
                kind,
                "The Linux app does not draw it yet. Press Esc to close.",
                None,
            ),
        };
        Popup { kind, fallback }
    }
}

impl Surface for Popup {
    fn kind(&self) -> SurfaceKind {
        self.kind
    }

    fn widget(&self) -> gtk::Widget {
        self.fallback.widget()
    }

    fn present(&self, model: Presented<'_>) {
        self.fallback.set_open(model.chrome.is_open(self.kind));
    }
}

pub(super) fn close_button(label: &str) -> gtk::Button {
    let button = gtk::Button::builder()
        .icon_name("window-close-symbolic")
        .tooltip_text(label)
        .valign(gtk::Align::Center)
        .focus_on_click(false)
        .can_focus(false)
        .css_classes(["flat"])
        .build();
    button.set_cursor_from_name(Some("pointer"));
    button.update_property(&[gtk::accessible::Property::Label(label)]);
    button
}
