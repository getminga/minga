//! Minga's port protocol for Rust frontends: the byte primitives, packet and command framing, and one `Command` type with a variant for every `beam_to_frontend` opcode.
//!
//! Read a stream of packets with `framing::split_packets`, split each packet with `framing::split_commands` to name every command in it, and decode one with `generated::command::decode_command`. Opcodes the schema describes are decoded by generated code; the rest have a hand-written module under `hand`, which returns `ErrorKind::NotDecodedYet` until its ticket lands.
//!
//! The crate has no dependencies and stays inside the provable subset recorded on #5399: no `unsafe`, no interior mutability, no shared pointers, plain `while` loops with an index, and `match` on error paths in place of `?`.

#![forbid(unsafe_code)]
// `?` translates for the proofs too, but each one adds a case split, so the crate spells error paths out.
#![allow(clippy::question_mark)]

pub mod codec;
pub mod framing;
#[rustfmt::skip]
pub mod generated;
pub mod hand;
pub mod outbound;

pub use codec::{Cursor, DecodeError, EncodeError, EncodeErrorKind, ErrorKind};
pub use framing::{
    CommandSpan, Framing, MAX_PACKET_BYTES, PacketSpan, next_command, next_packet, split_commands,
    split_packets,
};
pub use generated::command::{Command, command_end, decode_command, encode_command};
pub use outbound::{GuiAction, Outbound, encode_outbound};

#[cfg(test)]
mod corpus_tests;
#[cfg(test)]
mod golden_tests;
#[cfg(test)]
mod gutter_tests;
#[cfg(test)]
mod roundtrip_tests;
/// The one reader of the protocol golden fixtures in `test/fixtures/protocol_golden/`: its fixture loader and helpers (`load_fixtures`, `name_of`, `opcode_of`, `payload_of`), its JSON parser and base64 decoder, and its value matcher (`matches`, `Json::matches_int`, `Json::as_bytes`) are the single interpretation of those files. The `golden` feature also makes `generated::golden::GoldenValue` available to build the values `matches` compares.
///
/// Other crates' tests read the fixtures through this module, by taking `minga-wire` as a dev-dependency with the `golden` feature, and never write a reader of their own. The module is part of the golden spec (`rust/AGENTS.md`), so the code checked against it does not change it.
#[cfg(any(test, feature = "golden"))]
pub mod test_support;
