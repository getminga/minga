//! Throwaway code shaped like the future `minga-wire` and `minga-model` crates.
//!
//! It stays inside the subset of safe Rust that Aeneas translates: no `unsafe`, no interior
//! mutability, no closures, no iterators, no `?`, and loops written as plain `while` loops.
//! Module names never match a local variable or parameter name (`codec`, not `cursor`), because
//! Aeneas does not rename a Lean local that shadows a namespace and the generated file then fails
//! to elaborate. `rust/proofs/check aeneas` translates this crate and checks the Lean proofs in
//! `../lean` against that translation, so a change here that breaks a proved property fails CI.

// `?` translates too (through `Try::branch` and `FromResidual`), but each one adds a case split to the
// proofs, so the trial spells the error paths out.
#![allow(clippy::question_mark)]

pub mod codec;
pub mod frame;
pub mod splice;
