//! Panels: the home screen, sidebars other than the file tree, the edit timeline, extension overlays and panels, and settings. Extension panels render through `ExtensionPanelCardsView` (`gui_popover_card`, `0xBC`); the remaining panels show fallbacks while the BEAM says they are open.
//!
//! `gui_config_state` carries the settings panel's data but never opens it, so the settings fallback shows only once a settings surface exists to open. `gui_menu_bar` has no surface on Linux, which has no menu bar (`docs/design/linux.md`).

use std::rc::Rc;

use gtk4 as gtk;

use super::fallback::Placeholder;
use super::home::HomeSurface;
use super::popover_card::ExtensionPanelCardsView;
use super::{IntentSink, Presented, Surface, SurfaceKind};

/// The surfaces this module owns.
pub const KINDS: [SurfaceKind; 5] = [
    SurfaceKind::EmptyState,
    SurfaceKind::Sidebar,
    SurfaceKind::EditTimeline,
    SurfaceKind::Extension,
    SurfaceKind::Settings,
];

enum PanelInner {
    Home(HomeSurface),
    ExtensionCards(ExtensionPanelCardsView),
    Placeholder(Placeholder),
}

pub struct Panel {
    inner: PanelInner,
}

impl Panel {
    /// One of [`KINDS`].
    pub fn new(kind: SurfaceKind, sink: IntentSink) -> Panel {
        debug_assert!(KINDS.contains(&kind));
        let inner = match kind {
            SurfaceKind::EmptyState => PanelInner::Home(HomeSurface::new(sink)),
            SurfaceKind::Extension => {
                PanelInner::ExtensionCards(ExtensionPanelCardsView::new(sink))
            }
            _ => PanelInner::Placeholder(Placeholder::new(kind)),
        };
        Panel { inner }
    }

    /// Returns true while `*home*` is open and its composer input owns keyboard focus.
    pub fn home_composer_owns_input(&self) -> bool {
        match &self.inner {
            PanelInner::Home(home) => home.composer_owns_input(),
            _ => false,
        }
    }

    /// Returns true while `*home*` is open and the BEAM expects its composer to hold focus.
    pub fn home_composer_wants_focus(&self) -> bool {
        match &self.inner {
            PanelInner::Home(home) => home.composer_wants_focus(),
            _ => false,
        }
    }

    /// Returns true while the `*home*` composer `gtk::TextView` has active input-method preedit.
    pub fn home_composer_composing(&self) -> bool {
        match &self.inner {
            PanelInner::Home(home) => home.composer_composing(),
            _ => false,
        }
    }

    /// Restores GTK focus to the `*home*` composer when applicable.
    pub fn grab_home_composer_focus(&self) -> bool {
        match &self.inner {
            PanelInner::Home(home) => home.grab_composer_focus(),
            _ => false,
        }
    }

    /// Returns the `*home*` composer `gtk::TextView` when this panel is `SurfaceKind::EmptyState`.
    pub fn home_composer_view(&self) -> Option<&gtk::TextView> {
        match &self.inner {
            PanelInner::Home(home) => Some(home.composer_view()),
            _ => None,
        }
    }

    /// Updates available height for docked extension panel extents.
    pub fn set_available_height(&self, height: i32) {
        if let PanelInner::ExtensionCards(view) = &self.inner {
            view.set_available_height(height);
        }
    }

    /// Updates available width and height for docked extension panel extents.
    pub fn set_available_size(&self, width: i32, height: i32) {
        if let PanelInner::ExtensionCards(view) = &self.inner {
            view.set_available_size(width, height);
        }
    }

    /// Mounts each panel overlay child separately so empty editor space remains click-through.
    pub fn mount_on_overlay(&self, overlay: &gtk::Overlay) {
        match &self.inner {
            PanelInner::Home(home) => overlay.add_overlay(&home.widget()),
            PanelInner::ExtensionCards(view) => view.mount_on_overlay(overlay),
            PanelInner::Placeholder(placeholder) => overlay.add_overlay(&placeholder.widget()),
        }
    }

    /// Returns the overlay widgets owned by this panel surface.
    pub fn overlay_widgets(&self) -> Vec<gtk::Widget> {
        match &self.inner {
            PanelInner::Home(home) => vec![home.widget()],
            PanelInner::ExtensionCards(view) => view.overlay_widgets().into(),
            PanelInner::Placeholder(placeholder) => vec![placeholder.widget()],
        }
    }
}

impl Surface for Panel {
    fn kind(&self) -> SurfaceKind {
        match &self.inner {
            PanelInner::Home(home) => home.kind(),
            PanelInner::ExtensionCards(view) => view.kind(),
            PanelInner::Placeholder(placeholder) => placeholder.kind(),
        }
    }

    fn widget(&self) -> gtk::Widget {
        match &self.inner {
            PanelInner::Home(home) => home.widget(),
            PanelInner::ExtensionCards(view) => view.widget(),
            PanelInner::Placeholder(placeholder) => placeholder.widget(),
        }
    }

    fn present(&self, model: Presented<'_>) {
        match &self.inner {
            PanelInner::Home(home) => home.present(model),
            PanelInner::ExtensionCards(view) => view.present(model),
            PanelInner::Placeholder(placeholder) => placeholder.present(model),
        }
    }
}

impl Surface for Rc<Panel> {
    fn kind(&self) -> SurfaceKind {
        Panel::kind(self)
    }

    fn widget(&self) -> gtk::Widget {
        Panel::widget(self)
    }

    fn present(&self, model: Presented<'_>) {
        Panel::present(self, model);
    }
}
