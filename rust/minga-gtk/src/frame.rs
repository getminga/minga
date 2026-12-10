//! Which frame the window gets: the rule in `docs/design/linux.md`, "The window frame".
//!
//! The desktop decides the frame. GTK draws a window's frame itself only when the display gives it no other way: on Wayland it asks for a server-drawn frame through KDE's server-decoration global, and gets one where that global's default mode is server (KWin, Sway) but not where the global is missing (Mutter) or defaults to client mode (Wayfire); an X11 window manager always draws the frame. Minga sets its header bar exactly where GTK would otherwise draw its own stock title bar, and it learns that from GTK, so the two can never disagree and no desktop is named.

use gtk::prelude::*;

/// Who draws the window's frame.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Frame {
    /// The app sets its header bar: the wordmark, the centred title and the window buttons the desktop's button layout asks for. GNOME and other client-side desktops.
    HeaderBar,
    /// The app sets no title bar and the desktop draws the frame: KWin's decoration theme, or a tiling window manager's border.
    Desktop,
}

impl Frame {
    /// Asks GTK whether it would draw `window`'s frame itself. Call it on a window that has no title bar yet and has not been shown.
    ///
    /// GTK settles the question when a window is realized and marks a window it decorates itself with the `csd` style class, so this realizes the window, reads the class and unrealizes it again before anything reaches the screen. `GTK_CSD=1` therefore gives the header bar on X11 as well, as GTK's own frame would be there.
    pub fn ask_gtk(window: &gtk::Window) -> Self {
        WidgetExt::realize(window);
        let gtk_draws_the_frame = window.has_css_class("csd");
        WidgetExt::unrealize(window);
        if gtk_draws_the_frame {
            Self::HeaderBar
        } else {
            Self::Desktop
        }
    }
}
