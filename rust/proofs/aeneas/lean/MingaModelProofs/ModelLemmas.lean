module
public import MingaProofs.Total
public import MingaModelProofs.Model.Funs
@[expose] public section
open Aeneas Aeneas.Std Result

namespace minga_model

/-! Two facts about a function's result that the proofs of `minga-model` share. -/

/-- A sequence of two steps that returns a value: the first step returned a value, and the second returned on it. -/
theorem bind_eq_ok {α β : Type _} {x : Result α} {g : α → Result β} {b : β}
    (h : Std.bind x g = ok b) : ∃ a, x = ok a ∧ g a = ok b := by
  cases x with
  | ret a => exact ⟨a, rfl, by simpa using h⟩
  | vis i k => simp at h
  | div => simp at h

/-- A function with a spec returns a value the spec holds of. -/
theorem eq_ok_of_spec {α : Type} {x : Result α} {p : α → Prop} (h : x ⦃ r => p r ⦄) : ∃ a, x = ok a ∧ p a := by
  cases x with
  | ret a => exact ⟨a, rfl, by simpa using h⟩
  | vis i k => simp at h
  | div => simp at h

end minga_model
