//! Panels: the home screen, sidebars other than the file tree, the edit timeline, extension overlays and panels, and settings. Not drawn yet: each shows its fallback while the BEAM says it is open.
//!
//! `gui_config_state` carries the settings panel's data but never opens it, so the settings fallback shows only once a settings surface exists to open. `gui_menu_bar` has no surface on Linux, which has no menu bar (`docs/design/linux.md`).

use gtk4 as gtk;

use super::fallback::Placeholder;
use super::{IntentSink, Presented, Surface, SurfaceKind};

/// The surfaces this module owns.
pub const KINDS: [SurfaceKind; 5] = [
    SurfaceKind::EmptyState,
    SurfaceKind::Sidebar,
    SurfaceKind::EditTimeline,
    SurfaceKind::Extension,
    SurfaceKind::Settings,
];

pub struct Panel {
    placeholder: Placeholder,
}

impl Panel {
    /// One of [`KINDS`].
    pub fn new(kind: SurfaceKind, sink: IntentSink) -> Panel {
        debug_assert!(KINDS.contains(&kind));
        let _ = sink;
        Panel {
            placeholder: Placeholder::new(kind),
        }
    }
}

impl Surface for Panel {
    fn kind(&self) -> SurfaceKind {
        self.placeholder.kind()
    }

    fn widget(&self) -> gtk::Widget {
        self.placeholder.widget()
    }

    fn present(&self, model: Presented<'_>) {
        self.placeholder.present(model);
    }
}
