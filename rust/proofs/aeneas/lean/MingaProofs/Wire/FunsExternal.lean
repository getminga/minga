module
public import Aeneas
public import MingaProofs.Wire.Types
@[expose] public section
open Aeneas Aeneas.Std Result ControlFlow Error
set_option linter.dupNamespace false
set_option linter.unusedVariables false
open minga_wire

/-! # What the translation of `minga-wire` takes on trust

`rust/proofs/check aeneas` writes `Types.lean` and `Funs.lean` beside this file on every run. `Funs.lean` imports this file for everything Aeneas did not translate. This file is hand-written and is the complete list of assumptions the proofs rest on, apart from Aeneas's own model of Rust. `rust/proofs/README.md` repeats the list in plain words.

Every entry but two is a standard-library function Aeneas has no model of. Each of those is *defined* here, so the assumption is that the definition says what the Rust function does. The two others are functions of the crate that are axioms with no stated property: the derived `==` of `Command` and of `hand::gui_config_state::OptionValue`, at the end of this file. `aeneas/wire.charon` also leaves out `outbound`, which nothing translated calls. -/

/-! ## Models of standard-library functions -/

/-- `Option::<T>::default()` is `None`. -/
@[rust_fun "core::option::{core::default::Default<core::option::Option<@T>>}::default"]
def core.option.Option.Insts.CoreDefaultDefault.default (T : Type _) : Result (Option T) :=
  ok none

/-- `Vec::<T>::default()` is the empty vector. -/
@[rust_fun "alloc::vec::{core::default::Default<alloc::vec::Vec<@T>>}::default"]
def alloc.vec.Vec.Insts.CoreDefaultDefault.default (T : Type _) : Result (alloc.vec.Vec T) :=
  ok (alloc.vec.Vec.new T)

/-- `Option::<T>::clone` clones the value inside. Only the derived `Clone` impls call it; no decoder does. -/
@[rust_fun "core::option::{core::clone::Clone<core::option::Option<@T>>}::clone"]
def core.option.Option.Insts.CoreCloneClone.clone
    {T : Type _} (cloneCloneInst : core.clone.Clone T) (self : Option T) : Result (Option T) :=
  match self with
  | none => ok none
  | some v => do
    let v' ← cloneCloneInst.clone v
    ok (some v')

/-- `Option::<T>::eq` compares the values inside. Only the derived `PartialEq` impls call it; no decoder does. -/
@[rust_fun
  "core::option::{core::cmp::PartialEq<core::option::Option<@T>, core::option::Option<@T>>}::eq"]
def core.option.Option.Insts.CoreCmpPartialEqOption.eq
    {T : Type _} (cmpPartialEqInst : core.cmp.PartialEq T T) (a b : Option T) : Result Bool :=
  match a, b with
  | none, none => ok true
  | some x, some y => cmpPartialEqInst.eq x y
  | _, _ => ok false

/-- `Result::is_err`. -/
@[rust_fun "core::result::{core::result::Result<@T, @E>}::is_err"]
def core.result.Result.is_err {T : Type _} {E : Type _} (self : core.result.Result T E) : Result Bool :=
  match self with
  | .Ok _ => Aeneas.Std.Result.ok false
  | .Err _ => Aeneas.Std.Result.ok true

/-- `Result::ok` keeps the value and drops the error. -/
@[rust_fun "core::result::{core::result::Result<@T, @E>}::ok"]
def core.result.Result.ok {T : Type _} {E : Type _} (self : core.result.Result T E) : Result (Option T) :=
  match self with
  | .Ok v => Aeneas.Std.Result.ok (some v)
  | .Err _ => Aeneas.Std.Result.ok none

/-- `Vec::reserve` changes capacity only, which the model does not track, so it returns the vector as it is. Real `reserve` panics when the new capacity is over `isize::MAX` bytes and aborts when the allocator fails, and no theorem covers either. "Allocation capacity is not modelled" under Assumptions in `rust/proofs/README.md` says what keeps the callers away from both. -/
@[rust_fun "alloc::vec::{alloc::vec::Vec<@T>}::reserve"]
def alloc.vec.Vec.reserve {T : Type _} (A : Type _) (self : alloc.vec.Vec T) (additional : Std.Usize) :
    Result (alloc.vec.Vec T) :=
  ok self

/-! ## Two derived `==` impls that are left out of the translation

`aeneas/wire.charon` says why. Nothing is known about them, no decoder calls them, and `Audit.lean` fails if a theorem
depends on one. -/

/-- [minga_wire::generated::command::{impl core::cmp::PartialEq<minga_wire::generated::command::Command> for minga_wire::generated::command::Command}::eq] -/
axiom generated.command.Command.Insts.CoreCmpPartialEqCommand.eq
  : generated.command.Command → generated.command.Command → Result Bool

/-- [minga_wire::hand::gui_config_state::{impl core::cmp::PartialEq<minga_wire::hand::gui_config_state::OptionValue> for minga_wire::hand::gui_config_state::OptionValue}::eq] -/
axiom hand.gui_config_state.OptionValue.Insts.CoreCmpPartialEqOptionValue.eq
  : hand.gui_config_state.OptionValue → hand.gui_config_state.OptionValue → Result _root_.Bool
