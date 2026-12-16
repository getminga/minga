//! Placeholder drawers for diagnostics and quickfix. The BEAM still handles their keys.

use gtk4 as gtk;

use super::fallback::Placeholder;
use super::{IntentSink, Presented, Surface, SurfaceKind};

/// The surfaces this module owns.
pub const KINDS: [SurfaceKind; 2] = [SurfaceKind::DiagnosticsDrawer, SurfaceKind::QuickfixDrawer];

pub struct Drawer {
    placeholder: Placeholder,
}

impl Drawer {
    /// One of [`KINDS`].
    pub fn new(kind: SurfaceKind, sink: IntentSink) -> Drawer {
        debug_assert!(KINDS.contains(&kind));
        let _ = sink;
        Drawer {
            placeholder: Placeholder::new(kind),
        }
    }
}

impl Surface for Drawer {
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
