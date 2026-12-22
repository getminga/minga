module
public import Aeneas
public import MingaParserProofs.Parser.Types
@[expose] public section
open Aeneas Aeneas.Std Result ControlFlow Error
set_option linter.dupNamespace false
set_option linter.unusedVariables false
open minga_parser_core

/-! # What the translation of `minga-parser-core` takes on trust

`rust/proofs/check aeneas` writes `Types.lean` and `Funs.lean` beside this file on every run. `Funs.lean` imports this file for everything Aeneas did not translate. Every entry below is a standard-library function Aeneas has no model of, and each is defined here (no unmodelled axioms). `aeneas/parser.charon` lists the items left out of the translation. -/

/-- `Option::<&T>::copied` returns the inner value by value (shared references are erased in Aeneas). -/
@[rust_fun "core::option::{core::option::Option<&'0 @T>}::copied"]
def core.option.OptionShared0T.copied
    {T : Type _} (markerCopyInst : core.marker.Copy T) (self : Option T) : Result (Option T) :=
  ok self

/-- `Option::<T>::eq` compares the values inside. Only the derived `PartialEq` impls call it. -/
@[rust_fun
  "core::option::{core::cmp::PartialEq<core::option::Option<@T>, core::option::Option<@T>>}::eq"]
def core.option.Option.Insts.CoreCmpPartialEqOption.eq
    {T : Type _} (cmpPartialEqInst : core.cmp.PartialEq T T) (a b : Option T) : Result Bool :=
  match a, b with
  | none, none => ok true
  | some x, some y => cmpPartialEqInst.eq x y
  | _, _ => ok false

/-- `Vec::reserve` changes capacity only, which the model does not track, so it returns the vector as it is. Real `reserve` panics when the new capacity is over `isize::MAX` bytes and aborts when the allocator fails, and no theorem covers either; callers precheck sizes against `MAX_PACKET_BYTES` (64 MiB). -/
@[rust_fun "alloc::vec::{alloc::vec::Vec<@T>}::reserve"]
def alloc.vec.Vec.reserve {T : Type _} (A : Type _) (self : alloc.vec.Vec T) (additional : Std.Usize) :
    Result (alloc.vec.Vec T) :=
  ok self

namespace minga_parser_core

/-- Opaque in `parser.charon`: PR #5677 writes 8-byte slots via `as_chunks_mut::<8>()` and `ev.ranges.iter().zip(slots.iter_mut())`, which pinned Aeneas rejects (`Could not match the contexts` / missing `Iterator::zip` builtin model). Covered by `parser_decode` fuzz tests and `golden_tests`. -/
axiom encode.encode_fold_ranges :
  alloc.vec.Vec Std.U8 → types.FoldRanges →
  Result ((core.result.Result Unit codec.TooLarge) × (alloc.vec.Vec Std.U8))

end minga_parser_core
