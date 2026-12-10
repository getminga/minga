//! The application window and its frame (docs/design/linux.md, "The window frame"; the `Linux_WindowFrame` board).
//!
//! The window holds a placeholder until the first surface lands. Its frame follows [`Frame`]: on a desktop that leaves the frame to the app, a header bar with the `minga` wordmark at the leading edge, the title centred on the window and the window buttons the desktop's button layout asks for; elsewhere no title bar, so KWin or the tiling window manager draws the frame and shows the window title. The header bar never holds buttons, tabs or a menu of Minga's.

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
    /// The window title is what KWin's frame, a tiling bar, the task switcher and Orca read; the header bar, where the app draws one, shows the same words centred on the window.
    pub fn set_title(&self, title: &str) {
        self.window.set_title(Some(title));
        if let Some(label) = &self.header_title {
            label.set_label(title);
        }
    }

    pub fn present(&self) {
        self.window.present();
    }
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
