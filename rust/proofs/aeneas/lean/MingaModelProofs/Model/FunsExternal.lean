module
public import Aeneas
public import MingaModelProofs.Model.Types
@[expose] public section
open Aeneas Aeneas.Std Result ControlFlow Error
set_option linter.dupNamespace false
set_option linter.unusedVariables false

/-! # What the translation of `minga-model` takes on trust

`rust/proofs/check aeneas` writes `Types.lean` and `Funs.lean` beside this file on every run. `Funs.lean` imports this file for everything Aeneas did not translate. This file and `TypesExternal.lean` are hand-written, and together with `aeneas/model.charon` they are the complete list of what the proofs of the state crate rest on, apart from Aeneas's own model of Rust. `rust/proofs/README.md` repeats the list in plain words.

There are two kinds of entry.

* **Models.** Six standard-library functions Aeneas has no model of are *defined* here. The assumption is that each definition says what the Rust function does. Every theorem about `minga_model::pure` rests on these and on nothing else.
* **Axioms with no stated property.** `Candidate::stage`, `Candidate::finish`, `Staged::new`, `Staged::finish` and `conversation::refusal_commands`, which `aeneas/model.charon` leaves opaque, and the functions of `imbl`, `archery` and `Arc` the translated code calls. Nothing is assumed about what they return, or about whether they return at all. Only the theorems in `ModelFrame.lean` and the wrapper theorems for `any_refused` mention them, and `ModelAudit.lean` fails the build if a theorem about a pure rule under `minga_model::pure` does. -/

noncomputable section

namespace minga_model

/-! ## Models of standard-library functions -/

/-- `Option::<T>::clone` clones the value inside. -/
@[rust_fun "core::option::{core::clone::Clone<core::option::Option<@T>>}::clone"]
def core.option.Option.Insts.CoreCloneClone.clone
    {T : Type _} (cloneCloneInst : core.clone.Clone T) (self : Option T) : Result (Option T) :=
  match self with
  | none => ok none
  | some v => do
    let v' ← cloneCloneInst.clone v
    ok (some v')

/-- `?` on an `Option`, first half: `Some(v)` goes on with `v`, and `None` leaves the function. -/
@[rust_fun "core::option::{core::ops::try_trait::Try<core::option::Option<@T>>}::branch"]
def core.option.Option.Insts.CoreOpsTry_traitTry.branch
    {T : Type _} (self : Option T) : Result (core.ops.control_flow.ControlFlow (Option Never) T) :=
  match self with
  | some v => ok (.Continue v)
  | none => ok (.Break none)

/-- `?` on an `Option`, second half: the function that was left returns `None`. -/
@[rust_fun
  "core::option::{core::ops::try_trait::FromResidual<core::option::Option<@T>, core::option::Option<!>>}::from_residual"]
def core.option.Option.Insts.CoreOpsTry_traitFromResidualOptionNever.from_residual
    (T : Type _) (_residual : Option Never) : Result (Option T) :=
  ok none

/-- The bytes of a slice as Lean's own byte array. -/
def utf8Bytes (bytes : Slice Std.U8) : ByteArray :=
  ⟨(bytes.val.map fun b => UInt8.ofNat b.val).toArray⟩

/-- `core::str::from_utf8` returns the same bytes as a `str` when they are the UTF-8 encoding of some sequence of characters, which is Lean's `ByteArray.IsValidUTF8`, and an error otherwise. It never panics. -/
@[rust_fun "core::str::converts::from_utf8"]
def core.str.converts.from_utf8 (bytes : Slice Std.U8) :
    Result (core.result.Result Str core.str.error.Utf8Error) :=
  open Classical in
  if (utf8Bytes bytes).IsValidUTF8 then ok (.Ok bytes) else ok (.Err ())

/-- `Vec::append` moves every element of `other` onto the end of `self` and leaves `other` empty. In the Aeneas model a vector holds at most `usize::MAX` elements, so the call fails beyond that; real Rust panics with a capacity overflow far earlier. -/
@[rust_fun "alloc::vec::{alloc::vec::Vec<@T>}::append"]
def alloc.vec.Vec.append {T : Type _} (A : Type _) (self other : alloc.vec.Vec T) :
    Result ((alloc.vec.Vec T) × (alloc.vec.Vec T)) :=
  if h : self.val.length + other.val.length ≤ Usize.max then
    ok (alloc.vec.Vec.from (self.val ++ other.val) (by simpa using h), alloc.vec.Vec.new T)
  else fail .panic

/-- `Vec::split_off(at)` keeps the first `at` elements in `self` and returns the rest. It panics when `at` is past the end. The pair is the returned vector and then `self`. -/
@[rust_fun "alloc::vec::{alloc::vec::Vec<@T>}::split_off"]
def alloc.vec.Vec.split_off {T : Type _} {A : Type _} (corecloneCloneInst : core.clone.Clone A)
    (self : alloc.vec.Vec T) («at» : Std.Usize) : Result ((alloc.vec.Vec T) × (alloc.vec.Vec T)) :=
  if «at».val ≤ self.val.length then
    ok (alloc.vec.Vec.from (self.val.drop «at».val) (by have := self.property; rw [List.length_drop]; omega),
      alloc.vec.Vec.from (self.val.take «at».val) (by have := self.property; rw [List.length_take]; omega))
  else fail .panic

/-! ## Functions with no model

Each is an axiom of the right type and nothing else. A theorem that mentions one holds whatever it returns, including when it does not return. -/

/-- Staging one command onto the frame's model (`frame.rs`). Opaque in `aeneas/model.charon`. -/
axiom frame.Candidate.stage :
  frame.Candidate → minga_wire.generated.command.Command →
    Result ((core.result.Result Unit window.Fault) × frame.Candidate)

/-- Checking the model a frame leaves once every command has staged (`frame.rs`). Opaque in `aeneas/model.charon`. -/
axiom frame.Candidate.finish :
  frame.Candidate → Bool → Result ((core.result.Result Unit window.Fault) × frame.Candidate)

/-- The conversation a frame starts from: the committed one, without the subagent peek for a keyframe (`conversation.rs`). Opaque in `aeneas/model.charon`. -/
axiom conversation.Staged.new :
  alloc.rcs.arc.Arc conversation.Conversation → Bool → Result conversation.Staged

/-- The conversation a frame publishes (`conversation.rs`). Opaque in `aeneas/model.charon`. -/
axiom conversation.Staged.finish :
  conversation.Staged → Result (alloc.rcs.arc.Arc conversation.Conversation)

/-- Extracts the agent conversation commands as plain values for `pure::refusal::any_refused_values` (`conversation.rs`). Opaque in `aeneas/model.charon`. -/
axiom conversation.refusal_commands :
  Slice minga_wire.generated.command.Command → Result (alloc.vec.Vec pure.refusal.ConversationCommand)

/-- `Arc::clone`. -/
@[rust_fun "alloc::rcs::arc::{core::clone::Clone<alloc::rcs::arc::Arc<@T>>}::clone"]
axiom alloc.rcs.arc.Arc.Insts.CoreCloneClone.clone
  {T : Type _} {A : Type _} (coreallocAllocatorCloneInst : core.alloc.AllocatorClone A) :
  alloc.rcs.arc.Arc T → Result (alloc.rcs.arc.Arc T)

/-- `OrdMap::new`. -/
@[rust_fun "imbl::ord::map::{imbl::ord::map::GenericOrdMap<@K, @V, @P>}::new"]
axiom imbl.ord.map.GenericOrdMap.new
  (K : Type _) (V : Type _) {P : Type _}
  (archeryshared_pointerkindSharedPointerKindInst : archery.shared_pointer.kind.SharedPointerKind P) :
  Result (imbl.ord.map.GenericOrdMap K V P)

/-- `OrdMap::clone`. -/
@[rust_fun "imbl::ord::map::{core::clone::Clone<imbl::ord::map::GenericOrdMap<@K, @V, @P>>}::clone"]
axiom imbl.ord.map.GenericOrdMap.Insts.CoreCloneClone.clone
  {K : Type _} {V : Type _} {P : Type _}
  (archeryshared_pointerkindSharedPointerKindInst : archery.shared_pointer.kind.SharedPointerKind P) :
  imbl.ord.map.GenericOrdMap K V P → Result (imbl.ord.map.GenericOrdMap K V P)

/-! The methods of archery's `SharedPointerKind` for `ArcK`, and its `Debug`. The translation needs them only to name the kind of pointer the `imbl` maps share through; no translated function calls one. -/

@[rust_fun
  "archery::shared_pointer::kind::arc::{core::fmt::Debug<archery::shared_pointer::kind::arc::ArcK>}::fmt"]
axiom archery.shared_pointer.kind.arc.ArcK.Insts.CoreFmtDebug.fmt :
  archery.shared_pointer.kind.arc.ArcK → core.fmt.Formatter →
    Result ((core.result.Result Unit core.fmt.Error) × core.fmt.Formatter)

@[rust_fun
  "archery::shared_pointer::kind::arc::{archery::shared_pointer::kind::SharedPointerKind<archery::shared_pointer::kind::arc::ArcK>}::drop"]
axiom archery.shared_pointer.kind.arc.ArcK.Insts.ArcheryShared_pointerKindSharedPointerKind.drop
  (T : Type _) : archery.shared_pointer.kind.arc.ArcK → Result archery.shared_pointer.kind.arc.ArcK

@[rust_fun
  "archery::shared_pointer::kind::arc::{archery::shared_pointer::kind::SharedPointerKind<archery::shared_pointer::kind::arc::ArcK>}::clone"]
axiom archery.shared_pointer.kind.arc.ArcK.Insts.ArcheryShared_pointerKindSharedPointerKind.clone
  (T : Type _) : archery.shared_pointer.kind.arc.ArcK → Result archery.shared_pointer.kind.arc.ArcK

@[rust_fun
  "archery::shared_pointer::kind::arc::{archery::shared_pointer::kind::SharedPointerKind<archery::shared_pointer::kind::arc::ArcK>}::strong_count"]
axiom archery.shared_pointer.kind.arc.ArcK.Insts.ArcheryShared_pointerKindSharedPointerKind.strong_count
  (T : Type _) : archery.shared_pointer.kind.arc.ArcK → Result Std.Usize

@[rust_fun
  "archery::shared_pointer::kind::arc::{archery::shared_pointer::kind::SharedPointerKind<archery::shared_pointer::kind::arc::ArcK>}::make_mut"]
axiom archery.shared_pointer.kind.arc.ArcK.Insts.ArcheryShared_pointerKindSharedPointerKind.make_mut
  {T : Type _} (corecloneCloneInst : core.clone.Clone T) :
  archery.shared_pointer.kind.arc.ArcK → Result (T × (T → archery.shared_pointer.kind.arc.ArcK))

@[rust_fun
  "archery::shared_pointer::kind::arc::{archery::shared_pointer::kind::SharedPointerKind<archery::shared_pointer::kind::arc::ArcK>}::get_mut"]
axiom archery.shared_pointer.kind.arc.ArcK.Insts.ArcheryShared_pointerKindSharedPointerKind.get_mut
  (T : Type _) :
  archery.shared_pointer.kind.arc.ArcK → Result ((Option T) × (Option T → archery.shared_pointer.kind.arc.ArcK))

@[rust_fun
  "archery::shared_pointer::kind::arc::{archery::shared_pointer::kind::SharedPointerKind<archery::shared_pointer::kind::arc::ArcK>}::try_unwrap"]
axiom archery.shared_pointer.kind.arc.ArcK.Insts.ArcheryShared_pointerKindSharedPointerKind.try_unwrap
  (T : Type _) :
  archery.shared_pointer.kind.arc.ArcK → Result (core.result.Result T archery.shared_pointer.kind.arc.ArcK)

@[rust_fun
  "archery::shared_pointer::kind::arc::{archery::shared_pointer::kind::SharedPointerKind<archery::shared_pointer::kind::arc::ArcK>}::deref"]
axiom archery.shared_pointer.kind.arc.ArcK.Insts.ArcheryShared_pointerKindSharedPointerKind.deref
  (T : Type _) : archery.shared_pointer.kind.arc.ArcK → Result T

@[rust_fun
  "archery::shared_pointer::kind::arc::{archery::shared_pointer::kind::SharedPointerKind<archery::shared_pointer::kind::arc::ArcK>}::as_ptr"]
axiom archery.shared_pointer.kind.arc.ArcK.Insts.ArcheryShared_pointerKindSharedPointerKind.as_ptr
  (T : Type _) : archery.shared_pointer.kind.arc.ArcK → Result (ConstRawPtr T)

@[rust_fun
  "archery::shared_pointer::kind::arc::{archery::shared_pointer::kind::SharedPointerKind<archery::shared_pointer::kind::arc::ArcK>}::from_box"]
axiom archery.shared_pointer.kind.arc.ArcK.Insts.ArcheryShared_pointerKindSharedPointerKind.from_box
  {T : Type _} : T → Result archery.shared_pointer.kind.arc.ArcK

@[rust_fun
  "archery::shared_pointer::kind::arc::{archery::shared_pointer::kind::SharedPointerKind<archery::shared_pointer::kind::arc::ArcK>}::new"]
axiom archery.shared_pointer.kind.arc.ArcK.Insts.ArcheryShared_pointerKindSharedPointerKind.new
  {T : Type _} : T → Result archery.shared_pointer.kind.arc.ArcK

end minga_model
