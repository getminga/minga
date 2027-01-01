module
public import Aeneas
public import MingaProofs.Wire.Types
public import MingaProofs.Wire.TypesExternal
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

/-- `?` on an `Option` continues with its value or returns `None`. -/
@[rust_fun "core::option::{core::ops::try_trait::Try<core::option::Option<@T>>}::branch"]
def core.option.Option.Insts.CoreOpsTry_traitTry.branch
    {T : Type _} (self : Option T) : Result (core.ops.control_flow.ControlFlow (Option Never) T) :=
  match self with
  | some v => ok (.Continue v)
  | none => ok (.Break none)

@[step]
theorem core.option.Option.Insts.CoreOpsTry_traitTry.branch.spec {T : Type _} (self : Option T) :
    core.option.Option.Insts.CoreOpsTry_traitTry.branch self ⦃ r =>
      r = match self with | some v => .Continue v | none => .Break none ⦄ := by
  cases self <;> simp [core.option.Option.Insts.CoreOpsTry_traitTry.branch]

@[rust_fun
  "core::option::{core::ops::try_trait::FromResidual<core::option::Option<@T>, core::option::Option<!>>}::from_residual"]
def core.option.Option.Insts.CoreOpsTry_traitFromResidualOptionNever.from_residual
    (T : Type _) (_residual : Option Never) : Result (Option T) :=
  ok none

@[step]
theorem core.option.Option.Insts.CoreOpsTry_traitFromResidualOptionNever.from_residual.spec
    (T : Type _) (residual : Option Never) :
    core.option.Option.Insts.CoreOpsTry_traitFromResidualOptionNever.from_residual T residual
      ⦃ r => r = none ⦄ := by
  simp [core.option.Option.Insts.CoreOpsTry_traitFromResidualOptionNever.from_residual]

/-- `from_utf8` keeps the original bytes when validation succeeds. Lean proves that `validateUTF8` decides `ByteArray.IsValidUTF8`. -/
@[rust_fun "core::str::converts::from_utf8"]
def core.str.converts.from_utf8 (bytes : Slice Std.U8) :
    Result (core.result.Result Str core.str.error.Utf8Error) :=
  let source : ByteArray := ⟨(bytes.val.map fun b => UInt8.ofNat b.val).toArray⟩
  if source.validateUTF8 then ok (.Ok bytes) else ok (.Err ())

@[step]
theorem core.str.converts.from_utf8.spec (bytes : Slice Std.U8) :
    core.str.converts.from_utf8 bytes ⦃ r =>
      let source : ByteArray := ⟨(bytes.val.map fun b => UInt8.ofNat b.val).toArray⟩
      match r with
      | .Ok s => source.IsValidUTF8 ∧ s = bytes
      | .Err _ => ¬source.IsValidUTF8 ⦄ := by
  simp only [core.str.converts.from_utf8]
  split
  · simp_all [ByteArray.validateUTF8_eq_true_iff]
    rfl
  · simp_all [ByteArray.validateUTF8_eq_true_iff]

/-- A byte widens to `i16` by zero extension, so its signed value is unchanged. -/
@[rust_fun "core::convert::num::{core::convert::From<i16, u8>}::from"]
def I16.Insts.CoreConvertFromU8.from (x : Std.U8) : Result Std.I16 :=
  ok ⟨x.bv.setWidth 16⟩

@[step]
theorem I16.Insts.CoreConvertFromU8.from.spec (x : Std.U8) :
    I16.Insts.CoreConvertFromU8.from x ⦃ y => y.val = (x.val : Int) ⦄ := by
  simp only [I16.Insts.CoreConvertFromU8.from, WP.spec_ok, IScalar.val, UScalar.val]
  have hw : (x.bv.setWidth 16).toNat = x.bv.toNat :=
    BitVec.toNat_setWidth_of_le (by decide : 8 ≤ 16)
  rw [BitVec.toInt_eq_toNat_of_lt, hw]
  rw [hw]
  have := x.bv.isLt
  change x.bv.toNat < 256 at this
  change 2 * x.bv.toNat < 65536
  omega

/-- Count set bits in the source width. The count is at most 128 and fits in `u32`. -/
@[rust_fun "core::num::{u128}::count_ones"]
def core.num.U128.count_ones (x : Std.U128) : Result Std.U32 :=
  ok ⟨x.bv.cpop.setWidth 32⟩

@[step]
theorem core.num.U128.count_ones.spec (x : Std.U128) :
    core.num.U128.count_ones x ⦃ y => y.val = x.bv.cpop.toNat ⦄ := by
  simp only [core.num.U128.count_ones, WP.spec_ok, UScalar.val]
  calc
    _ = x.bv.cpop.toNat % 4294967296 := BitVec.toNat_setWidth 32 x.bv.cpop
    _ = _ := Nat.mod_eq_of_lt (Nat.lt_of_le_of_lt (BitVec.toNat_cpop_le x.bv) (by decide))

/-- `Result::is_err`. -/
@[rust_fun "core::result::{core::result::Result<@T, @E>}::is_err"]
def core.result.Result.is_err {T : Type _} {E : Type _} (self : core.result.Result T E) : Result Bool :=
  match self with
  | .Ok _ => Aeneas.Std.Result.ok false
  | .Err _ => Aeneas.Std.Result.ok true

@[step]
theorem core.result.Result.is_err.spec {T E : Type _} (self : core.result.Result T E) :
    core.result.Result.is_err self ⦃ b =>
      b = match self with | .Ok _ => false | .Err _ => true ⦄ := by
  cases self <;> simp [core.result.Result.is_err]

/-- `Result::ok` keeps the value and drops the error. -/
@[rust_fun "core::result::{core::result::Result<@T, @E>}::ok"]
def core.result.Result.ok {T : Type _} {E : Type _} (self : core.result.Result T E) : Result (Option T) :=
  match self with
  | .Ok v => Aeneas.Std.Result.ok (some v)
  | .Err _ => Aeneas.Std.Result.ok none

@[step]
theorem core.result.Result.ok.spec {T E : Type _} (self : core.result.Result T E) :
    core.result.Result.ok self ⦃ value =>
      value = match self with | .Ok v => some v | .Err _ => none ⦄ := by
  cases self <;> simp [core.result.Result.ok]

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
