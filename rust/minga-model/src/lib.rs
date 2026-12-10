//! Frontend-neutral editor state built from committed frames: the row store, the frame transaction and the surface models.
//!
//! Empty until the model tickets land. Like `minga-wire`, it stays inside the provable subset recorded on #5399, and its only dependencies are `minga-wire` and `imbl`.

#![forbid(unsafe_code)]

pub mod connection;
#[rustfmt::skip]
#[path = "generated/design_tokens.rs"]
pub mod design_tokens;
