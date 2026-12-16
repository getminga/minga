//! Popup fallbacks. Keys still go to the BEAM, and close buttons use the same dismiss actions as the drawn popups on macOS.

use std::cell::RefCell;
use std::rc::Rc;

use gtk::prelude::*;
use gtk4 as gtk;
use minga_wire::outbound::GuiAction;

use super::fallback::{Fallback, WHY};
use super::{IntentSink, Presented, Surface, SurfaceKind};

/// The surfaces this module owns.
pub const KINDS: [SurfaceKind; 5] = [
    SurfaceKind::Notifications,
    SurfaceKind::Hover,
    SurfaceKind::SignatureHelp,
    SurfaceKind::FloatPopup,
    SurfaceKind::Completion,
];

pub struct Popup {
    kind: SurfaceKind,
    fallback: Fallback,
    notification_close: Option<NotificationClose>,
}

struct NotificationClose {
    button: gtk::Button,
    id: Rc<RefCell<Vec<u8>>>,
}

impl NotificationClose {
    fn new(sink: IntentSink) -> Self {
        let button = close_button("Dismiss notification");
        button.set_visible(false);
        let id = Rc::new(RefCell::new(Vec::<u8>::new()));
        let target = Rc::clone(&id);
        button.connect_clicked(move |_| {
            let id = target.borrow().clone();
            if !id.is_empty() {
                sink.action(GuiAction::NotificationDismiss { id });
            }
        });
        Self { button, id }
    }

    fn present(&self, chrome: &super::Chrome) {
        // The notification list is oldest first. Bit 0 is the wire's dismissable flag.
        let next = chrome
            .notifications()
            .iter()
            .rfind(|card| card.flags & 1 != 0)
            .map_or(&[][..], |card| card.id.as_slice());
        {
            let mut id = self.id.borrow_mut();
            if id.as_slice() != next {
                id.clear();
                id.extend_from_slice(next);
            }
        }
        self.button.set_visible(!next.is_empty());
    }
}

impl Popup {
    /// One of [`KINDS`].
    pub fn new(kind: SurfaceKind, sink: IntentSink) -> Popup {
        debug_assert!(KINDS.contains(&kind));
        let notification_close =
            (kind == SurfaceKind::Notifications).then(|| NotificationClose::new(sink.clone()));
        let fallback = match kind {
            SurfaceKind::Notifications => Fallback::popup_card(
                kind,
                "The Linux app does not draw notification details yet.",
                notification_close.as_ref().map(|close| &close.button),
            ),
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
        Popup {
            kind,
            fallback,
            notification_close,
        }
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
        if let Some(close) = &self.notification_close {
            close.present(model.chrome);
        }
        self.fallback.set_open(model.chrome.is_open(self.kind));
    }
}

fn close_button(label: &str) -> gtk::Button {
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
