//! Minga's look for GTK widgets, whatever the desktop's theme is.
//!
//! [`Stylesheet`] loads the stylesheet in [`css`] for a display and recolours it from a [`RoleColors`] map without a restart. [`metrics`] holds the spacing, radius and type steps carried from the macOS app, [`roles`] the colour of each design role, and [`motion`] answers whether the user asked for less motion.

pub mod css;
pub mod metrics;
pub mod motion;
pub mod roles;

use gtk::{cairo, gdk};
use gtk4 as gtk;

pub use motion::{reduce_motion, watch_reduce_motion};
pub use roles::{BundledTheme, Rgb, RoleColors, bundled_themes};

/// Stroke the circled X from `docs/design/marks/state-failed.svg` in the caller's failure colour.
pub(crate) fn stroke_failure_mark(cr: &cairo::Context, x: f64, y: f64, half: f64) {
    let unit = half / 8.0;
    let arm = 2.1 * unit;
    cr.set_line_width(1.7 * unit);
    cr.set_line_cap(cairo::LineCap::Round);
    cr.arc(x, y, 6.4 * unit, 0.0, std::f64::consts::TAU);
    cr.move_to(x - arm, y - arm);
    cr.line_to(x + arm, y + arm);
    cr.move_to(x + arm, y - arm);
    cr.line_to(x - arm, y + arm);
    let _ = cr.stroke();
}

/// The sheet, installed for one display at application priority, which is above the desktop theme's.
pub struct Stylesheet {
    provider: gtk::CssProvider,
    display: gdk::Display,
}

impl Stylesheet {
    /// Installs the sheet for `display`, coloured from `roles`.
    pub fn install(display: &gdk::Display, roles: &RoleColors) -> Stylesheet {
        let provider = gtk::CssProvider::new();
        provider.load_from_string(&css::stylesheet(roles));
        gtk::style_context_add_provider_for_display(
            display,
            &provider,
            gtk::STYLE_PROVIDER_PRIORITY_APPLICATION,
        );
        Stylesheet {
            provider,
            display: display.clone(),
        }
    }

    /// Recolours every widget from a new role map. One provider update: the sheet is reloaded and GTK restyles what is on screen.
    pub fn set_roles(&self, roles: &RoleColors) {
        self.provider.load_from_string(&css::stylesheet(roles));
    }
}

impl Drop for Stylesheet {
    fn drop(&mut self) {
        gtk::style_context_remove_provider_for_display(&self.display, &self.provider);
    }
}
