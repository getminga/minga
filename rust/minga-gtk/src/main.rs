//! Minga's native GTK4 frontend for Linux (rust/AGENTS.md). The BEAM starts it as its frontend; it opens the window with the frame each desktop expects and draws what the BEAM sends (`app`).

// The crate's GTK dependency is `gtk4`; the binary's modules call it `gtk`, as gtk4-rs's own examples do.
extern crate gtk4 as gtk;

mod app;
mod frame;
mod storyboard;
mod symbols_font;
mod window;
mod wordmark;

fn main() -> gtk::glib::ExitCode {
    // Before GTK creates its font map, so the header bar's first layout already has the wordmark's face.
    wordmark::register_font();
    symbols_font::register_font();
    // Say plainly when no display opens, so the person (and the package smoke test) gets Minga's words rather than GTK's, which differ between versions.
    if let Err(reason) = gtk::init() {
        eprintln!("{}", no_display_message(&reason.to_string()));
        return gtk::glib::ExitCode::FAILURE;
    }
    if let Some(jobs) = std::env::var_os("MINGA_STORYBOARD_JOBS").filter(|v| !v.is_empty()) {
        return storyboard::run(std::path::Path::new(&jobs));
    }
    app::run()
}

/// The one line printed when GTK cannot open a display: what Minga tried, then GTK's own reason on the same line.
fn no_display_message(reason: &str) -> String {
    let tried = |name: &str| match std::env::var_os(name) {
        Some(value) if !value.is_empty() => format!("{name}={}", value.to_string_lossy()),
        _ => format!("{name} unset"),
    };
    let reason = reason.split_whitespace().collect::<Vec<_>>().join(" ");
    format!(
        "minga-gtk: could not open a display (tried {}, {}): {reason}",
        tried("WAYLAND_DISPLAY"),
        tried("DISPLAY")
    )
}
