//! The modeline (`gui_status_bar`, `gui_search_state`; `docs/design/surfaces.md`, "Modeline").
//!
//! Not drawn yet. The window always shows the modeline bar, so its fallback is one line in that bar, and the bar keeps its place under the panes. The crash board's "Reconnecting to the editor core" is modeline content, so it arrives with the modeline's own ticket.

use gtk4 as gtk;

use super::fallback::Fallback;
use super::{IntentSink, Presented, Surface, SurfaceKind};

pub struct Modeline {
    fallback: Fallback,
}

impl Modeline {
    pub fn new(sink: IntentSink) -> Modeline {
        let _ = sink;
        Modeline {
            fallback: Fallback::bar(SurfaceKind::Modeline),
        }
    }
}

impl Surface for Modeline {
    fn kind(&self) -> SurfaceKind {
        SurfaceKind::Modeline
    }

    fn widget(&self) -> gtk::Widget {
        self.fallback.widget()
    }

    fn present(&self, model: Presented<'_>) {
        let _ = model;
    }
}
