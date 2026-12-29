//! The parts of Minga's GTK4 frontend that more than one binary uses.
//!
//! Window and application code lives in the `minga-gtk` binary; this library holds what the binary, the samples and the tests share: the stylesheet, the editor widget, the surfaces and the shell's state and input rules.

pub mod assets;
pub mod editor;
pub mod overlay;
#[cfg(feature = "visible-response")]
pub mod response;
pub mod shell;
pub mod style;
pub mod surface;
