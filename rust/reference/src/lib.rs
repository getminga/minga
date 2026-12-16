//! The reference model and test harness the frontend state crate (`minga-model`) is checked against.
//!
//! `minga-model` applies the BEAM's frames to the state the Rust app draws from. This crate says what "applies a frame correctly" means, in a form that runs: `reference::Reference` is a deliberately simple model of the same state over plain `Vec`s, `generate` produces sequences of valid and invalid frames, and `harness` drives any `harness::FrameModel` beside the reference and compares the two after every frame. `bugs` holds one test per state-related configuration in `specs/frame-protocol/bugs/`, and `corpus` replays `test/conformance/corpus`. The agent conversation is a second, opt-in part of the same harness: `harness::ConversationModel`, `generate_conversation` and `conversation_rules`.
//!
//! This crate is a spec (`rust/AGENTS.md`, "The spec rule"): it lands before the code it checks, from a different author, and the implementer does not edit it. `README.md` lists every rule it implements and everything it does not model.

#![forbid(unsafe_code)]

pub mod bugs;
pub mod build;
pub mod conversation;
pub mod conversation_rules;
pub mod corpus;
pub mod frame;
pub mod generate;
pub mod generate_conversation;
pub mod gutter;
pub mod harness;
pub mod reference;
pub mod rows;
pub mod semantics;
pub mod state;
pub mod window;

pub use frame::{Frame, FrameEnd, Item, Status, split_transactions};
pub use harness::{ConversationModel, ConversationProto109Model, FrameModel};
pub use reference::Reference;
pub use state::{ChatExtensions, Committed, Conversation};
