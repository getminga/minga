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

There are two kinds. A standard-library function Aeneas has no model of is *defined* here, so the assumption is that the definition says what the Rust function does. A function of the crate that is left out of the translation (`aeneas/wire.charon`) is an *axiom*: nothing is known about it, so nothing that calls it can be proved, and `Audit.lean` fails if a headline theorem depends on one. -/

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

/-! ## Functions of the crate that are not translated

Each is listed in `aeneas/wire.charon` with its reason. -/

/-- `generated::command::command_end`: its module is not translated yet. -/
axiom generated.command.command_end :
  Slice Std.U8 → Std.Usize → Result (core.result.Result Std.Usize codec.DecodeError)

/-- `framing::known_end`: Aeneas cannot translate it as written. -/
axiom framing.known_end :
  Slice Std.U8 → Std.Usize → Std.U8 → framing.Framing →
    Result (core.result.Result Std.Usize codec.DecodeError)

/-- `framing::skip_sections`: Aeneas cannot translate it as written. -/
axiom framing.skip_sections :
  codec.Cursor → Bool → Result ((core.result.Result Unit codec.ErrorKind) × codec.Cursor)

/-- `generated::decode::decode_gui_picker`: Aeneas cannot translate it as written. -/
axiom generated.decode.decode_gui_picker :
  codec.Cursor → Result ((core.result.Result generated.messages.GuiPicker codec.ErrorKind) × codec.Cursor)

/-- `generated::decode::decode_gui_gutter`: Aeneas cannot translate it as written. -/
axiom generated.decode.decode_gui_gutter :
  codec.Cursor → Result ((core.result.Result generated.messages.GuiGutter codec.ErrorKind) × codec.Cursor)

/-- `generated::decode::decode_gui_surface_layout`: Aeneas cannot translate it as written. -/
axiom generated.decode.decode_gui_surface_layout :
  codec.Cursor →
    Result ((core.result.Result generated.messages.GuiSurfaceLayout codec.ErrorKind) × codec.Cursor)
