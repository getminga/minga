//! The command line and prompts (`gui_minibuffer`, 0x7F; `docs/design/surfaces.md`, "Command line").
//!
//! Not drawn yet, for the reason `which_key` gives: `minga-wire` reads only the visibility byte of `gui_minibuffer`. Typed keys still go to the BEAM, so `:w` and the quit prompt's answers still work.

use gtk4 as gtk;

use super::fallback::Placeholder;
use super::{IntentSink, Presented, Surface, SurfaceKind};

pub struct Minibuffer {
    placeholder: Placeholder,
}

impl Minibuffer {
    pub fn new(sink: IntentSink) -> Minibuffer {
        let _ = sink;
        Minibuffer {
            placeholder: Placeholder::new(SurfaceKind::Minibuffer),
        }
    }
}

impl Surface for Minibuffer {
    fn kind(&self) -> SurfaceKind {
        SurfaceKind::Minibuffer
    }

    fn widget(&self) -> gtk::Widget {
        self.placeholder.widget()
    }

    fn present(&self, model: Presented<'_>) {
        self.placeholder.present(model);
    }
}
