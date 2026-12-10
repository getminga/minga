//! The application window and its frame (docs/design/linux.md, "The window frame"; the `Linux_WindowFrame` board).
//!
//! The shell sets its content with [`MingaWindow::set_content`]. Its frame follows [`Frame`]: on a desktop that leaves the frame to the app, a header bar with the `minga` wordmark at the leading edge, the file title centred on the window (empty while there is none) and the window buttons the desktop's button layout asks for; elsewhere no title bar, so KWin or the tiling window manager draws the frame and shows the window title. The header bar never holds buttons, tabs or a menu of Minga's.

use gtk::prelude::*;

use crate::frame::Frame;
use crate::wordmark;

/// The macOS app's default window size (`macos/Sources/MingaApp.swift`).
const DEFAULT_WIDTH: i32 = 1200;
const DEFAULT_HEIGHT: i32 = 800;

/// What the title says before the BEAM sends one: the title the BEAM itself sends when nothing with a file name has focus (`MingaEditor.Title.format_gui/1`).
pub const INITIAL_TITLE: &str = "Minga";

pub struct MingaWindow {
    window: gtk::ApplicationWindow,
    /// The header bar's centred title, present only when the app draws the frame.
    header_title: Option<gtk::Label>,
}

impl MingaWindow {
    pub fn new(app: &gtk::Application) -> Self {
        let window = gtk::ApplicationWindow::builder()
            .application(app)
            .default_width(DEFAULT_WIDTH)
            .default_height(DEFAULT_HEIGHT)
            .build();
        let frame = Frame::ask_gtk(window.upcast_ref());
        gtk::glib::g_debug!(
            "minga",
            "window frame: {frame:?} on {}",
            WidgetExt::display(&window).type_().name()
        );
        let header_title = match frame {
            Frame::HeaderBar => Some(set_header_bar(&window)),
            Frame::Desktop => None,
        };
        window.set_child(Some(&placeholder()));
        let this = Self {
            window,
            header_title,
        };
        this.set_title(INITIAL_TITLE);
        this
    }

    /// Shows the title on every desktop. This is the one place the window's title changes: the app shell calls it with each `set_title` the BEAM sends, which already carries the focused file and its folder, and leads with "Minga needs you · " while a task needs an answer (docs/design/linux.md).
    ///
    /// The window title is what KWin's frame, a tiling bar, the task switcher and Orca read, so it always carries the title, "Minga" included. The header bar, where the app draws one, centres the same words only when they name something; see [`header_title`].
    pub fn set_title(&self, title: &str) {
        self.window.set_title(Some(title));
        if let Some(label) = &self.header_title {
            label.set_label(header_title(title));
        }
    }

    pub fn present(&self) {
        self.window.present();
    }

    /// Replaces the window's content.
    pub fn set_content(&self, content: &gtk::Widget) {
        content.add_css_class("minga-content");
        self.window.set_child(Some(content));
    }

    /// The GTK window, for the shell's controllers and signals.
    pub fn widget(&self) -> &gtk::ApplicationWindow {
        &self.window
    }
}

/// What the header bar centres for a window title. The bare app name, which the BEAM sends when nothing with a file name has focus, leaves the centre empty: the wordmark beside it already says Minga, and docs/design/surfaces.md ("Title bar") leaves the centre empty when no file has focus. The label stays in place with no text, so the bar does not shift when a file title arrives.
fn header_title(title: &str) -> &str {
    if title == INITIAL_TITLE { "" } else { title }
}

/// Sets the header bar on `window` and returns its title label. GTK lays the title widget out centred on the window, not between the wordmark and the buttons, which is where the macOS title bar centres it.
fn set_header_bar(window: &gtk::ApplicationWindow) -> gtk::Label {
    let title = gtk::Label::builder()
        .css_classes(["minga-title"])
        .single_line_mode(true)
        .ellipsize(gtk::pango::EllipsizeMode::Middle)
        .build();
    let header_bar = gtk::HeaderBar::new();
    header_bar.add_css_class("minga-headerbar");
    // The stylesheet's frame: its rounded border, drawn by GTK because the desktop draws none here.
    window.add_css_class("minga-frame");
    header_bar.pack_start(&wordmark::label());
    header_bar.set_title_widget(Some(&title));
    window.set_titlebar(Some(&header_bar));
    title
}

/// Stands in for the editor until the app shell draws the first surface.
fn placeholder() -> gtk::Box {
    gtk::Box::builder()
        .css_classes(["minga-content"])
        .orientation(gtk::Orientation::Vertical)
        .hexpand(true)
        .vexpand(true)
        .build()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn with_no_file_title_the_centre_is_empty_while_the_window_title_says_minga() {
        assert_eq!(INITIAL_TITLE, "Minga");
        assert_eq!(header_title(INITIAL_TITLE), "");
    }

    #[test]
    fn a_file_title_is_centred_as_the_beam_sent_it() {
        assert_eq!(
            header_title("retry.ex \u{2014} minga"),
            "retry.ex \u{2014} minga"
        );
        assert_eq!(
            header_title("Minga needs you \u{b7} retry.ex \u{2014} minga"),
            "Minga needs you \u{b7} retry.ex \u{2014} minga"
        );
    }
}
