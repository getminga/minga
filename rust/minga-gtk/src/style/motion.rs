//! Whether motion is reduced.
//!
//! On Linux, Reduce Motion is GTK's `gtk-enable-animations` setting (`rust/AGENTS.md`, rule 5). A surface asks [`reduce_motion`] when it starts to move and does not cache the answer; [`watch_reduce_motion`] is for the few that must react while something is already moving.

use gtk::glib::SignalHandlerId;
use gtk4 as gtk;

/// Whether the user asked for less motion. True when `gtk-enable-animations` is off. Before GTK has a display, nothing is animating, so the answer is false.
pub fn reduce_motion() -> bool {
    gtk::Settings::default().is_some_and(|settings| !settings.is_gtk_enable_animations())
}

/// Calls `on_change` with the new answer of [`reduce_motion`] whenever the setting changes. Returns the handler, or `None` when GTK has no display yet. Disconnect it with `Settings::default().disconnect(handler)`.
pub fn watch_reduce_motion(on_change: impl Fn(bool) + 'static) -> Option<SignalHandlerId> {
    let settings = gtk::Settings::default()?;
    Some(settings.connect_gtk_enable_animations_notify(move |_| on_change(reduce_motion())))
}
