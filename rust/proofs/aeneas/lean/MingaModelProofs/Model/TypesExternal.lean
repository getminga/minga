module
public import Aeneas
@[expose] public section
open Aeneas Aeneas.Std Result ControlFlow Error
set_option linter.dupNamespace false
set_option linter.unusedVariables false

/-! # The types of other crates the translation of `minga-model` names

`rust/proofs/check aeneas` writes `Types.lean` beside this file on every run, and it imports this file for every type Aeneas did not translate. This file is hand-written. `rust/proofs/README.md` repeats it in plain words.

Nine types have no model: they are axioms, so no theorem can use anything about them. The committed model holds its fonts and windows in `imbl` maps and its agent conversation behind an `Arc`, and the theorems in `ModelFrame.lean` hold whatever those are. One type, `Utf8Error`, is defined. -/

namespace minga_model

/-- `imbl`'s persistent ordered map. No model. -/
@[rust_type "imbl::ord::map::GenericOrdMap"]
axiom imbl.ord.map.GenericOrdMap (K : Type _) (V : Type _) (P : Type _) : Type

/-- `imbl`'s persistent vector. No model. -/
@[rust_type "imbl::vector::GenericVector"]
axiom imbl.vector.GenericVector (A : Type _) (P : Type _) : Type

/-- `imbl`'s persistent hash map. No model. -/
@[rust_type "imbl::hash::map::GenericHashMap"]
axiom imbl.hash.map.GenericHashMap (K : Type _) (V : Type _) (S : Type _) (P : Type _) : Type

/-- The marker type that tells `imbl` to share through `Arc`. No model. -/
@[rust_type "archery::shared_pointer::kind::arc::ArcK"]
axiom archery.shared_pointer.kind.arc.ArcK : Type

/-- `std::sync::Arc`. No model. -/
@[rust_type "alloc::rcs::arc::Arc"]
axiom alloc.rcs.arc.Arc (T : Type _) : Type

/-- The hasher builder of the row-id index. No model. -/
@[rust_type "core::hash::BuildHasherDefault"]
axiom core.hash.BuildHasherDefault (H : Type _) : Type

/-- minga-wire's borrowed row bytes, which a window's wire rows carry. No model. -/
@[rust_type "minga_wire::hand::window_rows::RowBuffer"]
axiom minga_wire.hand.window_rows.RowBuffer : Type

/-- The committed agent conversation (`conversation.rs`). `aeneas/model.charon` leaves that module opaque. No model. -/
axiom conversation.Conversation : Type

/-- The agent conversation a frame is building (`conversation.rs`). No model. -/
axiom conversation.Staged : Type

/-- Why bytes are not UTF-8. The model carries nothing about the reason: the translated code only asks whether `from_utf8` returned an error, never which one. -/
@[rust_type "core::str::error::Utf8Error"]
def core.str.error.Utf8Error : Type := Unit

end minga_model
