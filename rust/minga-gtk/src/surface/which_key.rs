//! Which-key (`gui_which_key`, 0x72; the `V41WhichKey` board; `docs/design/surfaces.md`, "Which-key").
//!
//! Not drawn yet. `minga-wire` decodes only the visibility byte of `gui_which_key` because `docs/protocol_schema.toml` describes no more of it, so a frame that carries a visible panel does not decode and is rejected; until a hand decoder and its golden fixtures land, the panel shows its fallback while it is open and its keys still go to the BEAM.

use gtk4 as gtk;

use super::fallback::Placeholder;
use super::{IntentSink, Presented, Surface, SurfaceKind};

pub struct WhichKey {
    placeholder: Placeholder,
}

impl WhichKey {
    pub fn new(sink: IntentSink) -> WhichKey {
        let _ = sink;
        WhichKey {
            placeholder: Placeholder::new(SurfaceKind::WhichKey),
        }
    }
}

impl Surface for WhichKey {
    fn kind(&self) -> SurfaceKind {
        SurfaceKind::WhichKey
    }

    fn widget(&self) -> gtk::Widget {
        self.placeholder.widget()
    }

    fn present(&self, model: Presented<'_>) {
        self.placeholder.present(model);
    }
}
