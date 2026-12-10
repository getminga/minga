//! The parts of Minga's GTK4 frontend that more than one binary uses.
//!
//! Window and application code lives in the `minga-gtk` binary; this library holds what the binary and the style sample share, starting with the stylesheet.

pub mod editor;
pub mod style;
