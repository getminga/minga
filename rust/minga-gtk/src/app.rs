//! The GTK application: Minga's identity on the desktop and the window it opens.

use std::cell::OnceCell;

use gtk::glib;
use gtk::prelude::*;
use minga_gtk::style::{Stylesheet, bundled_themes};

use crate::window::MingaWindow;

/// The app ID. KWin, GNOME Shell and the task switchers match the window to `dev.mingacode.Minga.desktop` and to the icon of the same name by it, and the remapper notes in docs/design/linux.md give it as the window class.
pub const APP_ID: &str = "dev.mingacode.Minga";

/// The theme the window is coloured with until the BEAM sends one: the editor's default theme (`:theme` in `lib/minga/config/options.ex`). The app shell replaces it with each `gui_theme` through [`Stylesheet::set_roles`].
const DEFAULT_THEME: &str = "catppuccin_frappe";

/// Runs the application until its window closes.
pub fn run() -> glib::ExitCode {
    glib::set_application_name("Minga");
    // The X11 window class is the program name, so the app ID is the window class on X11 too, as it is on Wayland.
    glib::set_prgname(Some(APP_ID));
    let app = gtk::Application::builder().application_id(APP_ID).build();
    // The stylesheet stays installed for as long as the application runs.
    let stylesheet = OnceCell::new();
    app.connect_startup(move |app| startup(app, &stylesheet));
    app.connect_activate(activate);
    app.run()
}

fn startup(_app: &gtk::Application, stylesheet: &OnceCell<Stylesheet>) {
    let Some(display) = gtk::gdk::Display::default() else {
        return;
    };
    match default_theme_roles() {
        Ok(roles) => {
            let _ = stylesheet.set(Stylesheet::install(&display, &roles));
        }
        Err(reason) => glib::g_warning!("minga", "the window keeps the desktop's theme: {reason}"),
    }
    // The icon an X11 window manager reads from the window itself; a Wayland compositor finds it through the desktop entry instead.
    gtk::Window::set_default_icon_name(APP_ID);
    // GTK capitalizes the program name for the class half of WM_CLASS; set it whole, so both halves are the app ID the remapper notes give.
    if let Some(x11) = display.downcast_ref::<gdk_x11::X11Display>() {
        x11.set_program_class(APP_ID);
    }
}

fn activate(app: &gtk::Application) {
    // A second launch activates the running instance, which raises the window it already has.
    if let Some(window) = app.active_window() {
        window.present();
        return;
    }
    MingaWindow::new(app).present();
}

fn default_theme_roles() -> Result<minga_gtk::style::RoleColors, String> {
    bundled_themes()?
        .into_iter()
        .find(|theme| theme.id == DEFAULT_THEME)
        .map(|theme| theme.roles)
        .ok_or_else(|| format!("no bundled theme {DEFAULT_THEME}"))
}
