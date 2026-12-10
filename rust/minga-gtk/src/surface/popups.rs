//! Popups near the text: notifications, hover, signature help, floating popups, completion and the act menu. Not drawn yet: each shows its fallback while the BEAM says it is open, and its keys still go to the BEAM.
//!
//! Hover, signature help and floating popups have the decoding gap `which_key` describes: `minga-wire` reads only their visibility byte, so a frame that shows one is rejected until their hand decoders land.

use gtk4 as gtk;

use super::fallback::Placeholder;
use super::{IntentSink, Presented, Surface, SurfaceKind};

/// The surfaces this module owns.
pub const KINDS: [SurfaceKind; 6] = [
    SurfaceKind::Notifications,
    SurfaceKind::Hover,
    SurfaceKind::SignatureHelp,
    SurfaceKind::FloatPopup,
    SurfaceKind::Completion,
    SurfaceKind::ActMenu,
];

pub struct Popup {
    placeholder: Placeholder,
}

impl Popup {
    /// One of [`KINDS`].
    pub fn new(kind: SurfaceKind, sink: IntentSink) -> Popup {
        debug_assert!(KINDS.contains(&kind));
        let _ = sink;
        Popup {
            placeholder: Placeholder::new(kind),
        }
    }
}

impl Surface for Popup {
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
