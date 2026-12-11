module
public import MingaModelProofs.ModelPure
@[expose] public section
open Aeneas Aeneas.Std Result
open MingaProofs

set_option linter.unusedTactic false
set_option linter.unreachableTactic false
set_option linter.unusedSimpArgs false

namespace minga_model

/-! # `semantics.rs` returns a value on every input

The checks a `gui_resident_semantics` update has to pass before it is staged. Each is a loop over a slice with a counter, so each stops at the end of its slice; the theorems below say that, and that no index is past the end and no sum overflows. None has a precondition. -/

/-- Closes the body of a loop whose state ends in a counter that goes up to the length of a slice: every path either leaves the loop or moves the counter on. -/
macro "counter_body" : tactic => `(tactic| (step* <;> (simp_all; try scalar_tac)))

@[step]
theorem pure.semantics.guide_cols_ascend_loop.spec (cols : Slice U16) (index : Usize) (h : 0 < index.val) :
    pure.semantics.guide_cols_ascend_loop cols index ⦃ _ => True ⦄ := by
  unfold pure.semantics.guide_cols_ascend_loop
  apply loop.spec_decr_nat (fun (i : Usize) => cols.length - i.val) (fun i => 0 < i.val)
  · intro i hi
    unfold pure.semantics.guide_cols_ascend_loop.body
    counter_body
  · exact h

@[step]
theorem pure.semantics.guide_cols_ascend.spec (cols : Slice U16) :
    pure.semantics.guide_cols_ascend cols ⦃ _ => True ⦄ := by
  unfold pure.semantics.guide_cols_ascend
  exact pure.semantics.guide_cols_ascend_loop.spec cols 1#usize (by scalar_tac)

/-- The walk over an update's row splices. The rows counted so far (`result`) stay at or under `MAX_SEMANTIC_ROWS`, which is checked before each addition, so no sum overflows; the rows copied so far stay inside the base. -/
@[step]
theorem pure.semantics.semantic_splice_walk_loop.spec (base_count : U64)
    (splices : Slice minga_wire.hand.gui_resident_semantics.RowSplice)
    (previous_start copied result : U64) (index : Usize) (hr : result.val ≤ 65536) :
    pure.semantics.semantic_splice_walk_loop base_count splices previous_start copied result index ⦃ _ => True ⦄ := by
  unfold pure.semantics.semantic_splice_walk_loop
  apply loop.spec_decr_nat (fun (p : U64 × U64 × U64 × Usize) => splices.length - p.2.2.2.val)
    (fun p => p.2.2.1.val ≤ 65536)
  · rintro ⟨ps, c, r, i⟩ hr
    unfold pure.semantics.semantic_splice_walk_loop.body
    simp only at hr
    step* <;> (simp_all [pure.semantics.MAX_SEMANTIC_ROWS]; try scalar_tac)
  · exact hr

@[step]
theorem pure.semantics.semantic_splice_walk.spec (base_count : U64)
    (splices : Slice minga_wire.hand.gui_resident_semantics.RowSplice) :
    pure.semantics.semantic_splice_walk base_count splices ⦃ _ => True ⦄ := by
  unfold pure.semantics.semantic_splice_walk
  exact pure.semantics.semantic_splice_walk_loop.spec base_count splices _ _ _ _ (by scalar_tac)

@[step]
theorem pure.semantics.runs_cover_loop.spec (i : U32)
    (runs : alloc.vec.Vec minga_wire.hand.gui_resident_semantics.GuideRun) (next : U32) (index : Usize) :
    pure.semantics.runs_cover_loop i runs next index ⦃ _ => True ⦄ := by
  unfold pure.semantics.runs_cover_loop
  apply loop.spec_decr_nat (fun (p : U32 × Usize) => runs.length - p.2.val) (fun _ => True)
  · rintro ⟨n, k⟩ _
    unfold pure.semantics.runs_cover_loop.body
    counter_body
  · trivial

prove_total minga_model.pure.semantics "runs_cover"
prove_total minga_model.pure.semantics "replacement_fits"

prove_total minga_model.pure.semantics "diagnostic_fits"

@[step]
theorem pure.semantics.guide_replacements_fit_loop0.spec
    (replacements : Slice minga_wire.hand.gui_resident_semantics.GuideReplacement)
    (row_count previous_end : U32) (index : Usize) :
    pure.semantics.guide_replacements_fit_loop0 replacements row_count previous_end index ⦃ _ => True ⦄ := by
  unfold pure.semantics.guide_replacements_fit_loop0
  apply loop.spec_decr_nat (fun (p : U32 × Usize) => replacements.length - p.2.val) (fun _ => True)
  · rintro ⟨e, k⟩ _
    unfold pure.semantics.guide_replacements_fit_loop0.body
    counter_body
  · trivial

@[step]
theorem pure.semantics.guide_replacements_fit_loop1.spec
    (replacements : Slice minga_wire.hand.gui_resident_semantics.GuideReplacement)
    (row_count previous_end : U32) (index : Usize) :
    pure.semantics.guide_replacements_fit_loop1 replacements row_count previous_end index ⦃ _ => True ⦄ := by
  unfold pure.semantics.guide_replacements_fit_loop1
  apply loop.spec_decr_nat (fun (p : U32 × Usize) => replacements.length - p.2.val) (fun _ => True)
  · rintro ⟨e, k⟩ _
    unfold pure.semantics.guide_replacements_fit_loop1.body
    counter_body
  · trivial

/-- The check that every inserted row is covered by a guide replacement walks two slices at once. Each time round it moves on in the gaps, moves on in the replacements, or raises `covered_to` to the end of a replacement that reaches further, and a replacement ends below 2^32. So the three together cannot go on for ever. -/
@[step]
theorem pure.semantics.inserted_rows_covered_loop.spec (inserted : Slice (U64 × U64))
    (replacements : Slice minga_wire.hand.gui_resident_semantics.GuideReplacement)
    (gap replacement : Usize) (covered_to : U64) :
    pure.semantics.inserted_rows_covered_loop inserted replacements gap replacement covered_to ⦃ _ => True ⦄ := by
  unfold pure.semantics.inserted_rows_covered_loop
  apply loop.spec_decr_nat
    (fun (p : Usize × Usize × U64) =>
      (inserted.length - p.1.val) + (replacements.length - p.2.1.val) + (4294967296 - p.2.2.val))
    (fun _ => True)
  · rintro ⟨g, r, c⟩ _
    unfold pure.semantics.inserted_rows_covered_loop.body
    simp only
    split
    · step
      obtain ⟨start, last⟩ := p
      simp only [uncurry_apply_pair]
      by_cases hc : c > start
      · simp only [hc, ↓reduceIte, bind_ok]
        counter_body
      · simp only [hc, ↓reduceIte, bind_ok]
        counter_body
    · simp
  · trivial

@[step]
theorem pure.semantics.diagnostics_fit_loop.spec
    (diagnostics : Slice minga_wire.hand.gui_resident_semantics.ResidentDiagnostic) (row_count : U32)
    (index : Usize) :
    pure.semantics.diagnostics_fit_loop diagnostics row_count index ⦃ _ => True ⦄ := by
  unfold pure.semantics.diagnostics_fit_loop
  apply loop.spec_decr_nat (fun (i : Usize) => diagnostics.length - i.val) (fun _ => True)
  · intro i _
    unfold pure.semantics.diagnostics_fit_loop.body
    counter_body
  · trivial

@[step]
theorem pure.semantics.diagnostics_start_inside_loop.spec (i i1 row_count : U32)
    (diagnostics : alloc.vec.Vec minga_wire.hand.gui_resident_semantics.ResidentDiagnostic) (index : Usize) :
    pure.semantics.diagnostics_start_inside_loop i i1 row_count diagnostics index ⦃ _ => True ⦄ := by
  unfold pure.semantics.diagnostics_start_inside_loop
  apply loop.spec_decr_nat (fun (k : Usize) => diagnostics.length - k.val) (fun _ => True)
  · intro k _
    unfold pure.semantics.diagnostics_start_inside_loop.body
    counter_body
  · trivial

prove_total minga_model.pure.semantics "diagnostics_start_inside"

@[step]
theorem pure.semantics.diagnostic_replacements_fit_loop.spec
    (replacements : Slice minga_wire.hand.gui_resident_semantics.DiagnosticReplacement)
    (row_count previous_end : U32) (index : Usize) :
    pure.semantics.diagnostic_replacements_fit_loop replacements row_count previous_end index ⦃ _ => True ⦄ := by
  unfold pure.semantics.diagnostic_replacements_fit_loop
  apply loop.spec_decr_nat (fun (p : U32 × Usize) => replacements.length - p.2.val) (fun _ => True)
  · rintro ⟨e, k⟩ _
    unfold pure.semantics.diagnostic_replacements_fit_loop.body
    counter_body
  · trivial

prove_total minga_model.pure.semantics "annotation_fits"

@[step]
theorem pure.semantics.annotations_fit_loop.spec
    (annotations : Slice minga_wire.hand.gui_resident_semantics.ResidentAnnotation) (start last : U32)
    (index : Usize) :
    pure.semantics.annotations_fit_loop annotations start last index ⦃ _ => True ⦄ := by
  unfold pure.semantics.annotations_fit_loop
  apply loop.spec_decr_nat (fun (k : Usize) => annotations.length - k.val) (fun _ => True)
  · intro k _
    unfold pure.semantics.annotations_fit_loop.body
    counter_body
  · trivial

prove_total minga_model.pure.semantics "annotations_fit"

@[step]
theorem pure.semantics.annotation_replacements_fit_loop.spec
    (replacements : Slice minga_wire.hand.gui_resident_semantics.AnnotationReplacement)
    (row_count previous_end : U32) (index : Usize) :
    pure.semantics.annotation_replacements_fit_loop replacements row_count previous_end index ⦃ _ => True ⦄ := by
  unfold pure.semantics.annotation_replacements_fit_loop
  apply loop.spec_decr_nat (fun (p : U32 × Usize) => replacements.length - p.2.val) (fun _ => True)
  · rintro ⟨e, k⟩ _
    unfold pure.semantics.annotation_replacements_fit_loop.body
    counter_body
  · trivial

/-- Where a diagnostic's end lands after a splice. Every subtraction is guarded by the comparison before it, and the one addition is checked against `u64::MAX` first. -/
@[step]
theorem pure.semantics.spliced_diagnostic_end.spec (last start deleted inserted : U64) :
    pure.semantics.spliced_diagnostic_end last start deleted inserted ⦃ _ => True ⦄ := by
  unfold pure.semantics.spliced_diagnostic_end
  step* <;> (simp_all [U64.rMax, U64.max, U64.numBits]; try scalar_tac)

/-! Everything else in `semantics.rs` has no loop of its own. -/

prove_total minga_model.pure.semantics

end minga_model
