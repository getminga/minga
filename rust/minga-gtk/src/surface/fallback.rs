//! The fallback a surface shows while the Linux app does not draw it.
//!
//! No board draws a missing surface, so the fallback is the design's empty-state anatomy (`docs/design/surfaces.md`, "Empty states and notices with actions"; `docs/design/anatomy.md`, "Empty state"): what happened as a title in the emphasis step, semibold, then one muted line saying why, left-aligned in a raised panel with the panel inset. It has no actions: every key still goes to the BEAM, which still runs the surface, so the keyboard path keeps working. The modeline's fallback is the same two facts on one line of the modeline bar, which the window always shows.
//!
//! It is shown exactly while the BEAM says the surface is open, never blank and never left behind after it closes.

use gtk::prelude::*;
use gtk4 as gtk;

use super::{Presented, Surface, SurfaceKind};

/// The why line every fallback shows.
pub const WHY: &str = "The Linux app does not draw it yet. Its keys still work.";

/// The fallback widget for one surface.
pub struct Fallback {
    root: gtk::Box,
}

impl Fallback {
    /// The empty-state card for a surface that opens over the editor.
    pub fn card(kind: SurfaceKind) -> Fallback {
        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .css_classes(["minga-fallback"])
            .visible(false)
            .build();
        let heading = gtk::Label::builder()
            .label(title(kind))
            .xalign(0.0)
            .wrap(true)
            .css_classes(["minga-fallback-title"])
            .build();
        let why = gtk::Label::builder()
            .label(WHY)
            .xalign(0.0)
            .wrap(true)
            .css_classes(["minga-fallback-why"])
            .build();
        root.append(&heading);
        root.append(&why);
        root.update_property(&[gtk::accessible::Property::Label(&format!(
            "{} {WHY}",
            title(kind)
        ))]);
        Fallback { root }
    }

    /// The one-line fallback inside a bar the window always shows, such as the modeline.
    pub fn bar(kind: SurfaceKind) -> Fallback {
        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .css_classes(["minga-modeline", "minga-fallback-bar"])
            .build();
        let label = gtk::Label::builder()
            .label(format!(
                "{} is not drawn on Linux yet. Its keys still work.",
                kind.name()
            ))
            .xalign(0.0)
            .hexpand(true)
            .ellipsize(gtk::pango::EllipsizeMode::End)
            .css_classes(["minga-fallback-why"])
            .build();
        root.append(&label);
        Fallback { root }
    }

    pub fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    pub fn set_open(&self, open: bool) {
        if self.root.is_visible() != open {
            self.root.set_visible(open);
        }
    }

    pub fn is_open(&self) -> bool {
        self.root.is_visible()
    }
}

/// The fallback's title: the surface, and that it is open.
pub fn title(kind: SurfaceKind) -> String {
    format!("{} is open", kind.name())
}

/// A surface that is not drawn yet: its fallback card, shown while the BEAM says it is open.
pub struct Placeholder {
    kind: SurfaceKind,
    fallback: Fallback,
}

impl Placeholder {
    pub fn new(kind: SurfaceKind) -> Placeholder {
        Placeholder {
            kind,
            fallback: Fallback::card(kind),
        }
    }

    pub fn is_open(&self) -> bool {
        self.fallback.is_open()
    }
}

impl Surface for Placeholder {
    fn kind(&self) -> SurfaceKind {
        self.kind
    }

    fn widget(&self) -> gtk::Widget {
        self.fallback.widget()
    }

    fn present(&self, model: Presented<'_>) {
        self.fallback.set_open(model.chrome.is_open(self.kind));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_title_names_the_surface_in_sentence_case() {
        assert_eq!(title(SurfaceKind::Picker), "The picker is open");
        assert_eq!(title(SurfaceKind::WhichKey), "Which-key is open");
    }
}
