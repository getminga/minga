//! The application window and its frame (docs/design/linux.md, "The window frame"; the `Linux_WindowFrame` board).
//!
//! The shell sets its content with [`MingaWindow::set_content`]. Its frame follows [`Frame`]: on a desktop that leaves the frame to the app, a header bar with the `minga` wordmark at the leading edge and the window buttons the desktop's button layout asks for; elsewhere no title bar, so KWin or the tiling window manager draws the frame and shows the window title. File and session names live in the persistent 32 px Jump Bar rather than inside the header bar.

use std::cell::{Cell, RefCell};

use gtk::prelude::*;

use crate::frame::Frame;
use crate::wordmark;

/// The macOS app's default window size (`macos/Sources/MingaApp.swift`).
const DEFAULT_WIDTH: i32 = 1200;
const DEFAULT_HEIGHT: i32 = 800;

/// What the title says before the BEAM sends one: the title the BEAM itself sends when nothing with a file name has focus (`MingaEditor.Title.format_gui/1`).
pub const INITIAL_TITLE: &str = "Minga";

/// Window title prefix shown while Minga is unfocused and at least one task needs attention (`docs/design/linux.md`, `Linux_NeedsYou`).
pub const NEEDS_YOU_PREFIX: &str = "Minga needs you \u{b7} ";

/// Computes the effective window title given the BEAM's `base_title`, window `active` state, and `needs_you_count`.
pub fn format_window_title(base_title: &str, active: bool, needs_you_count: u16) -> String {
    if !active && needs_you_count > 0 && !base_title.starts_with(NEEDS_YOU_PREFIX) {
        format!("{NEEDS_YOU_PREFIX}{base_title}")
    } else {
        base_title.to_string()
    }
}

pub struct MingaWindow {
    window: gtk::ApplicationWindow,
    base_title: RefCell<String>,
    active: Cell<bool>,
    needs_you_count: Cell<u16>,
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
        if matches!(frame, Frame::HeaderBar) {
            set_header_bar(&window);
        }
        window.set_child(Some(&placeholder()));
        let this = Self {
            window,
            base_title: RefCell::new(INITIAL_TITLE.to_string()),
            active: Cell::new(true),
            needs_you_count: Cell::new(0),
        };
        this.apply_title();
        this
    }

    /// Shows the title on every desktop. This is the one place the window's title changes: the app shell calls it with each `set_title` the BEAM sends, which already carries the focused file and its folder, and leads with "Minga needs you · " while unfocused and a task needs an answer (docs/design/linux.md).
    ///
    /// The window title is what KWin's frame, a tiling bar, the task switcher and Orca read, so it always carries the title, "Minga" included. The in-window header bar omits the file title because the persistent 32 px Jump Bar already names the active pane.
    pub fn set_title(&self, title: &str) {
        *self.base_title.borrow_mut() = title.to_string();
        self.apply_title();
    }

    /// Updates window activation state and immediately adds or clears the `"Minga needs you · "` prefix.
    pub fn set_active(&self, active: bool) {
        if self.active.replace(active) != active {
            self.apply_title();
        }
    }

    /// Updates the pending needs-you count and immediately adds or clears the `"Minga needs you · "` prefix.
    pub fn set_needs_you_count(&self, count: u16) {
        if self.needs_you_count.replace(count) != count {
            self.apply_title();
        }
    }

    /// Returns the currently displayed window title, including any needs-you prefix.
    pub fn effective_title(&self) -> String {
        format_window_title(
            &self.base_title.borrow(),
            self.active.get(),
            self.needs_you_count.get(),
        )
    }

    fn apply_title(&self) {
        let effective = self.effective_title();
        self.window.set_title(Some(&effective));
    }

    pub fn present(&self) {
        self.window.present();
    }

    /// Fixes the initial window size for deterministic Storyboard captures.
    pub fn fix_size(&self, width: i32, height: i32) {
        self.window.set_default_size(width, height);
    }

    /// Closes the underlying GTK window.
    pub fn close(&self) {
        self.window.close();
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

/// Sets the header bar on `window` with the leading wordmark and an empty title widget so GTK4 does not render its default centered window-title label.
fn set_header_bar(window: &gtk::ApplicationWindow) {
    let header_bar = gtk::HeaderBar::new();
    header_bar.add_css_class("minga-headerbar");
    // The stylesheet's frame: its rounded border, drawn by GTK because the desktop draws none here.
    window.add_css_class("minga-frame");
    header_bar.pack_start(&wordmark::label());
    // Passing `None` tells GTK4 to create a default centered label bound to `GtkWindow:title`; an empty box keeps the center blank while preserving `window.set_title`.
    let empty_title = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    header_bar.set_title_widget(Some(&empty_title));
    window.set_titlebar(Some(&header_bar));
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
    fn initial_title_is_minga() {
        assert_eq!(INITIAL_TITLE, "Minga");
    }

    #[test]
    fn unfocused_window_prefixes_needs_you_and_clears_when_focused_or_zero() {
        // Focused with needs_you_count > 0: no prefix.
        assert_eq!(
            format_window_title("retry.ex \u{2014} minga", true, 2),
            "retry.ex \u{2014} minga"
        );
        assert_eq!(format_window_title(INITIAL_TITLE, true, 1), INITIAL_TITLE);

        // Unfocused with needs_you_count == 0: no prefix.
        assert_eq!(
            format_window_title("retry.ex \u{2014} minga", false, 0),
            "retry.ex \u{2014} minga"
        );

        // Unfocused with needs_you_count > 0: prefixed on custom file title and bare INITIAL_TITLE.
        let prefixed_file = format_window_title("retry.ex \u{2014} minga", false, 1);
        assert_eq!(
            prefixed_file,
            "Minga needs you \u{b7} retry.ex \u{2014} minga"
        );

        let prefixed_base = format_window_title(INITIAL_TITLE, false, 1);
        assert_eq!(prefixed_base, "Minga needs you \u{b7} Minga");

        // Already-prefixed base title is not double-prefixed.
        assert_eq!(format_window_title(&prefixed_file, false, 1), prefixed_file);

        // Clearing back to focused or 0 immediately removes the prefix.
        assert_eq!(
            format_window_title("retry.ex \u{2014} minga", true, 1),
            "retry.ex \u{2014} minga"
        );
        assert_eq!(
            format_window_title("retry.ex \u{2014} minga", false, 0),
            "retry.ex \u{2014} minga"
        );
    }
}
