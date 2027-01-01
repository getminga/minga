//! Editor completion and the shared hover, signature help, and floating popovers.

use std::rc::Rc;

use gtk::prelude::*;
use gtk4 as gtk;

#[path = "editor_completion.rs"]
mod editor_completion;

use self::editor_completion::EditorCompletion;
use super::popover_card::PopoverCardSurfaceView;
use super::{IntentSink, Presented, Surface, SurfaceKind};

/// The surfaces this module owns.
pub const KINDS: [SurfaceKind; 4] = [
    SurfaceKind::Hover,
    SurfaceKind::SignatureHelp,
    SurfaceKind::FloatPopup,
    SurfaceKind::Completion,
];

enum PopupInner {
    Card(Box<PopoverCardSurfaceView>),
    Completion(Box<EditorCompletion>),
}

pub struct Popup {
    kind: SurfaceKind,
    inner: PopupInner,
}

impl Popup {
    /// One of [`KINDS`].
    pub fn new(kind: SurfaceKind, sink: IntentSink) -> Popup {
        debug_assert!(KINDS.contains(&kind));
        let inner = match kind {
            SurfaceKind::Hover | SurfaceKind::SignatureHelp | SurfaceKind::FloatPopup => {
                PopupInner::Card(Box::new(PopoverCardSurfaceView::new(kind, sink)))
            }
            SurfaceKind::Completion => {
                PopupInner::Completion(Box::new(EditorCompletion::new(sink)))
            }
            _ => unreachable!("not a popup surface: {kind:?}"),
        };
        Popup { kind, inner }
    }
    /// Sets the editor geometry provider for anchored popups.
    pub fn set_anchor_provider(
        &self,
        provider: impl Fn() -> super::popover_card::AnchorMetrics + 'static,
    ) {
        match &self.inner {
            PopupInner::Card(card) => card.set_anchor_provider(provider),
            PopupInner::Completion(completion) => completion.set_anchor_provider(provider),
        }
    }

    /// Computes a clamped overlay rectangle for an anchored card inside `(width, height)`.
    pub fn position_in_overlay(&self, width: i32, height: i32) -> Option<gtk::gdk::Rectangle> {
        match &self.inner {
            PopupInner::Card(card) => card.position_in_overlay(width, height),
            PopupInner::Completion(completion) => completion.position(width, height),
        }
    }

    /// Updates available height for extent calculations.
    pub fn set_available_height(&self, height: i32) {
        if let PopupInner::Card(card) = &self.inner {
            card.set_available_height(height);
        }
    }
}

impl Surface for Popup {
    fn kind(&self) -> SurfaceKind {
        self.kind
    }

    fn widget(&self) -> gtk::Widget {
        match &self.inner {
            PopupInner::Card(card) => card.widget(),
            PopupInner::Completion(completion) => completion.widget(),
        }
    }

    fn present(&self, model: Presented<'_>) {
        match &self.inner {
            PopupInner::Card(card) => card.present(model),
            PopupInner::Completion(completion) => completion.present(model.chrome.completion_arc()),
        }
    }
}

impl Surface for Rc<Popup> {
    fn kind(&self) -> SurfaceKind {
        Popup::kind(self)
    }

    fn widget(&self) -> gtk::Widget {
        Popup::widget(self)
    }

    fn present(&self, model: Presented<'_>) {
        Popup::present(self, model);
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
