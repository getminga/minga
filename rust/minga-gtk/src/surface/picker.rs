//! The picker (`gui_picker`, `gui_picker_preview`, `gui_picker_selection`). Not drawn yet: it shows its fallback while the BEAM says it is open, and its keys still go to the BEAM.

use gtk4 as gtk;

use super::fallback::Placeholder;
use super::{IntentSink, Presented, Surface, SurfaceKind};

pub struct Picker {
    placeholder: Placeholder,
}

impl Picker {
    pub fn new(sink: IntentSink) -> Picker {
        let _ = sink;
        Picker {
            placeholder: Placeholder::new(SurfaceKind::Picker),
        }
    }
}

impl Surface for Picker {
    fn kind(&self) -> SurfaceKind {
        SurfaceKind::Picker
    }

    fn widget(&self) -> gtk::Widget {
        self.placeholder.widget()
    }

    fn present(&self, model: Presented<'_>) {
        self.placeholder.present(model);
    }
}
