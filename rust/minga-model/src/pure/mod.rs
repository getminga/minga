//! The rules of the state crate that need no shared structure: plain functions over slices, `Vec` and small traits, written in the shape `rust/AGENTS.md` asks for (one loop per function, as its last fallible step) so that Aeneas can translate them. Nothing here depends on `imbl` or on a shared pointer; the rest of the crate applies these rules to the `imbl` stores.

// Aeneas translates plain comparisons and `match` directly, and each standard-library helper these lints suggest would be one more external function to model, so this module spells them out.
#![allow(
    clippy::implicit_saturating_sub,
    clippy::manual_range_contains,
    clippy::manual_ok_err,
    clippy::manual_unwrap_or_default,
    clippy::redundant_pattern_matching
)]

pub mod admission;
pub mod anchor;
pub mod chat;
pub mod conversation_text;
pub mod refusal;
pub mod rows;
pub mod semantics;
pub mod seq;
pub mod text;
pub mod theme;
pub mod transcript;
