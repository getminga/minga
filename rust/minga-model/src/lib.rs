//! Frontend-neutral editor state built from committed frames: the frame transaction, the committed model it publishes, and the connection that delivers frames to it.
//!
//! `Model::apply` takes one decoded frame (`frame::Frame`), checks the whole of it against the committed model (`frame::validate`), and either publishes the model it built in one assignment or drops it and leaves the committed model as it was. Surfaces read `Model::committed` by shared reference; nothing they hold can change it. The rules are the reference model's (`rust/reference/README.md`), which the tests run this crate against.
//!
//! Like `minga-wire`, the crate stays inside the provable subset recorded on #5399, and its only dependencies are `minga-wire` and `imbl`. The rules that need no shared structure are in `pure`, written so Aeneas can translate them; the rest applies them to `imbl` stores. `connection` is the one part with threads, and loom checks it instead.

#![forbid(unsafe_code)]

pub mod connection;
pub mod conversation;
#[rustfmt::skip]
#[path = "generated/design_tokens.rs"]
pub mod design_tokens;
pub mod frame;
pub mod limits;
pub mod model;
pub mod pure;
pub mod semantics;
pub mod store;
pub mod window;

pub use conversation::Conversation;
pub use frame::{Frame, FrameEnd, Status};
pub use limits::{FrameLimits, MAX_FRAME_COMMANDS, MAX_STAGING_BYTES, MAX_WINDOW_ROWS};
pub use model::{Committed, Model};

#[cfg(test)]
mod neutral;
#[cfg(test)]
mod tests;
