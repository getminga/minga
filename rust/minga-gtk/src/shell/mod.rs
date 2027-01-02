//! The app shell's parts that do not need a window: what it keeps beside the committed model, and how input becomes intents.
//!
//! - [`chrome`]: the chrome a frame carries that `minga_model::Committed` does not hold, staged and published with the frame, and the effects to run after it.
//! - [`source`]: one window of the published model as the editor widget reads it.
//! - [`intents`]: the typed sink surfaces send through.
//! - [`keys`] and [`pointer`]: keys, input method text and pointer input, turned into intents as the macOS app turns them.
//! - [`quit`]: the quit handshake.
//!
//! The binary (`src/app.rs`) connects these to GTK and to the BEAM.

pub mod chrome;
pub mod composition;
pub mod file_location;
pub mod focus;
pub mod intents;
pub mod keys;
pub mod notifications;
pub mod pointer;
pub mod quit;
pub mod scroll;
pub mod source;

#[cfg(test)]
pub(crate) mod testing;
