module
public import MingaParserProofs.ParserCodec
@[expose] public section
open Aeneas Aeneas.Std Result

set_option linter.unusedTactic false
set_option linter.unnecessarySeqFocus false

namespace minga_parser_core

/-! # Pure state-machine checks in `minga-parser-core/src/state.rs`

Covers `BudgetState` (`unlimited`, `set_milliseconds`, `is_exceeded_after`, `charge`) and `validate_edit_deltas` (`validate_edit_deltas_loop` and `validate_edit_deltas`). Every function returns a value on every input without integer overflow or out-of-bounds indexing. -/

@[step]
theorem state.BudgetState.unlimited.spec :
    state.BudgetState.unlimited ⦃ b => b.limit_micros = none ∧ b.spent_micros.val = 0 ⦄ := by
  unfold state.BudgetState.unlimited
  simp

@[step]
private theorem from_u64_u32_spec (x : U32) :
    lift (core.convert.num.FromU64U32.from x) ⦃ y => y.val = x.val ⦄ := by
  simp [lift, core.convert.num.FromU64U32.from_val_eq]

@[step]
theorem state.BudgetState.set_milliseconds.spec (self : state.BudgetState) (milliseconds : U32) :
    state.BudgetState.set_milliseconds self milliseconds ⦃ b =>
      b.spent_micros.val = 0 ∧
      if milliseconds.val = 0 then b.limit_micros = none
      else ∃ limit, b.limit_micros = some limit ∧ limit.val = milliseconds.val * 1000 ⦄ := by
  unfold state.BudgetState.set_milliseconds
  step*
  have hnz : ¬ milliseconds.val = 0 := by
    intro hv
    apply ‹¬ milliseconds = 0#u32›
    apply UScalar.eq_of_val_eq
    simp [hv]
  simp only [hnz, ↓reduceIte]
  refine ⟨by simp, i1, rfl, ?_⟩
  scalar_tac

@[step]
theorem state.BudgetState.is_exceeded_after.spec (self : state.BudgetState) (additional_micros : U64) :
    state.BudgetState.is_exceeded_after self additional_micros ⦃ exceeded =>
      match self.limit_micros with
      | none => exceeded = false
      | some limit => exceeded = decide (limit.val ≤ self.spent_micros.val ∨ limit.val < self.spent_micros.val + additional_micros.val) ⦄ := by
  unfold state.BudgetState.is_exceeded_after
  cases h : self.limit_micros with
  | none => simp
  | some limit =>
    step*

@[step]
theorem state.BudgetState.charge.spec (self : state.BudgetState) (additional_micros : U64) :
    state.BudgetState.charge self additional_micros ⦃ _ b =>
      b.limit_micros = self.limit_micros ∧
      b.spent_micros.val = min U64.max (self.spent_micros.val + additional_micros.val) ⦄ := by
  unfold state.BudgetState.charge
  have hrmax : U64.rMax = 18446744073709551615 := rfl
  have hmax : U64.max = 18446744073709551615 := by
    simp only [U64.max, U64.numBits, UScalarTy.numBits]; norm_num
  step*

@[step]
theorem state.validate_edit_deltas_loop.spec (edits : Slice types.EditDelta) (len index : Usize) :
    state.validate_edit_deltas_loop edits len index ⦃ _ => True ⦄ := by
  unfold state.validate_edit_deltas_loop
  apply loop.spec_decr_nat
    (fun (p : Usize × Usize) => edits.length - p.2.val)
    (fun _ => True)
  · rintro ⟨l, idx⟩ _
    unfold state.validate_edit_deltas_loop.body
    step*
  · trivial

@[step]
theorem state.validate_edit_deltas.spec (initial_len : Usize) (edits : Slice types.EditDelta) :
    state.validate_edit_deltas initial_len edits ⦃ _ => True ⦄ := by
  unfold state.validate_edit_deltas
  step*

end minga_parser_core
