//! Minga's native GTK4 frontend for Linux (rust/AGENTS.md). The BEAM starts it as its frontend; it opens the window with the frame each desktop expects and draws what the BEAM sends (`app`).

// The crate's GTK dependency is `gtk4`; the binary's modules call it `gtk`, as gtk4-rs's own examples do.
extern crate gtk4 as gtk;

mod app;
mod frame;
mod overlay;
mod window;
mod wordmark;

fn main() -> gtk::glib::ExitCode {
    // Before GTK creates its font map, so the header bar's first layout already has the wordmark's face.
    wordmark::register_font();
    app::run()
}
