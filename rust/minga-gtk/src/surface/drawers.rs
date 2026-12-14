//! The remaining placeholder bottom drawers: diagnostics, quickfix, and output (`gui_diagnostics_drawer`, `gui_quickfix_drawer`, `gui_output_drawer`). Not drawn yet: each shows its fallback while the BEAM offers it, and its keys still go to the BEAM.

use gtk4 as gtk;

use super::fallback::Placeholder;
use super::{IntentSink, Presented, Surface, SurfaceKind};

/// The surfaces this module owns.
pub const KINDS: [SurfaceKind; 3] = [
    SurfaceKind::DiagnosticsDrawer,
    SurfaceKind::QuickfixDrawer,
    SurfaceKind::OutputDrawer,
];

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
