//! The fallback a surface shows while the Linux app does not draw it.
//!
//! No board draws a missing surface, so the fallback uses the design's empty-state anatomy (`docs/design/surfaces.md`, "Empty states and notices with actions"). Keys still go to the BEAM, and a popup can add a close button when the protocol gives it a dismiss action. The modeline's fallback is a single line.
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
        Self::popup_card(kind, WHY, None)
    }

    pub(super) fn popup_card(
        kind: SurfaceKind,
        why: &str,
        close: Option<&gtk::Button>,
    ) -> Fallback {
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
        let detail = gtk::Label::builder()
            .label(why)
            .xalign(0.0)
            .wrap(true)
            .css_classes(["minga-fallback-why"])
            .build();
        if let Some(close) = close {
            let header = gtk::Box::new(
                gtk::Orientation::Horizontal,
                crate::style::metrics::spacing::MD as i32,
            );
            heading.set_hexpand(true);
            header.append(&heading);
            header.append(close);
            root.append(&header);
        } else {
            root.append(&heading);
        }
        root.append(&detail);
        root.update_property(&[gtk::accessible::Property::Label(&format!(
            "{} {why}",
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
    match kind {
        SurfaceKind::Notifications => "Notifications are open".to_owned(),
        _ => format!("{} is open", kind.name()),
    }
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
