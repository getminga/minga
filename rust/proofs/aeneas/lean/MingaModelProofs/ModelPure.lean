module
public import MingaModelProofs.ModelLemmas
@[expose] public section
open Aeneas Aeneas.Std Result
open MingaProofs

set_option linter.unusedTactic false
set_option linter.unreachableTactic false
set_option linter.unusedSimpArgs false

namespace minga_model

/-! # The pure rules of `minga-model` return a value on every input

Every function of `minga_model::pure` is proved to return a value: in the Aeneas model an index past the end, an arithmetic overflow and a panic all make a function fail, so this rules out all three. A function that only takes numbers, slices and vectors is proved for every input, with no precondition. The functions that are generic over a trait (`anchor` over `LineCounts`, `seq::splice` over `Seq`) are proved for every implementation whose methods return, and for the `Vec` implementations the crate has. -/

/-! ## `theme.rs` -/

@[step]
theorem pure.theme.has_required_slots_loop.spec (present : Array Bool 256#usize) (index : Usize) :
    pure.theme.has_required_slots_loop present index ⦃ _ => True ⦄ := by
  unfold pure.theme.has_required_slots_loop
  apply loop.spec_decr_nat (fun (i : Usize) => 78 - i.val) (fun _ => True)
  · intro i _
    unfold pure.theme.has_required_slots_loop.body
    step*
    all_goals (simp_all; try scalar_tac)
  · trivial

prove_total minga_model.pure.theme

/-! ## `admission.rs`

`ModelFrame.lean` says what `admit` returns; this is only that it returns. -/

prove_total minga_model.pure.admission

/-! ## `rows.rs` -/

@[step]
theorem pure.rows.hidden_ranges_are_well_formed_loop.spec (ranges : Slice pure.rows.HiddenRange)
    (previous_end : U64) (index : Usize) :
    pure.rows.hidden_ranges_are_well_formed_loop ranges previous_end index ⦃ _ => True ⦄ := by
  unfold pure.rows.hidden_ranges_are_well_formed_loop
  apply loop.spec_decr_nat (fun (p : U64 × Usize) => ranges.length - p.2.val) (fun _ => True)
  · rintro ⟨e, i⟩ _
    unfold pure.rows.hidden_ranges_are_well_formed_loop.body
    step*
    all_goals (simp_all; try scalar_tac)
  · trivial

@[step]
theorem pure.rows.hidden_ranges_fit_loop.spec (ranges : Slice pure.rows.HiddenRange)
    (row_count : U64) (index : Usize) :
    pure.rows.hidden_ranges_fit_loop ranges row_count index ⦃ _ => True ⦄ := by
  unfold pure.rows.hidden_ranges_fit_loop
  apply loop.spec_decr_nat (fun (i : Usize) => ranges.length - i.val) (fun _ => True)
  · intro i _
    unfold pure.rows.hidden_ranges_fit_loop.body
    step*
    all_goals (simp_all; try scalar_tac)
  · trivial

@[step]
theorem pure.rows.is_hidden_loop.spec (ranges : Slice pure.rows.HiddenRange) (row : U64) (index : Usize) :
    pure.rows.is_hidden_loop ranges row index ⦃ _ => True ⦄ := by
  unfold pure.rows.is_hidden_loop
  apply loop.spec_decr_nat (fun (i : Usize) => ranges.length - i.val) (fun _ => True)
  · intro i _
    unfold pure.rows.is_hidden_loop.body
    step*
    all_goals (simp_all; try scalar_tac)
  · trivial

/-- The loop of `splice_totals`. The deleted ranges are inside the base and do not overlap, so the rows deleted so far are no more than the end of the last range, which is inside the base. That is what keeps `deleted` from overflowing; `added` is checked against `u64::MAX` before each addition. A total it returns deletes no more rows than the base has. -/
@[step]
theorem pure.rows.splice_totals_loop.spec (base_len : U64) (splices : Slice pure.rows.SpliceShape)
    (previous_start previous_end deleted added : U64) (index : Usize)
    (h0 : index.val = 0 → deleted.val = 0)
    (h1 : 0 < index.val → deleted.val ≤ previous_end.val ∧ previous_end.val ≤ base_len.val) :
    pure.rows.splice_totals_loop base_len splices previous_start previous_end deleted added index
      ⦃ r => ∀ d a, r = some (d, a) → d.val ≤ base_len.val ⦄ := by
  unfold pure.rows.splice_totals_loop
  apply loop.spec_decr_nat
    (fun (p : U64 × U64 × U64 × U64 × Usize) => splices.length - p.2.2.2.2.val)
    (fun p => (p.2.2.2.2.val = 0 → p.2.2.1.val = 0) ∧
      (0 < p.2.2.2.2.val → p.2.2.1.val ≤ p.2.1.val ∧ p.2.1.val ≤ base_len.val))
  · rintro ⟨ps, pe, d, a, i⟩ ⟨hi0, hi1⟩
    unfold pure.rows.splice_totals_loop.body
    simp only at hi0 hi1
    step*
    all_goals (simp_all [U64.rMax, U64.max, U64.numBits]; try scalar_tac)
  · exact ⟨h0, h1⟩

prove_total minga_model.pure.rows

/-! ## `text.rs` -/

/-- `core::str::from_utf8` returns, with the text or with an error (its model is in `Model/FunsExternal.lean`). -/
@[step]
theorem core.str.converts.from_utf8.spec (bytes : Slice U8) :
    core.str.converts.from_utf8 bytes ⦃ _ => True ⦄ := by
  unfold core.str.converts.from_utf8
  split <;> simp

prove_total minga_model.pure.text

/-! ## `seq.rs`

`splice` is written once over the `Seq` trait and run on a `Vec` and on an `imbl::Vector`. The theorem here is about the `Vec` form. -/

/-- `Vec::split_off`, for a split point inside the vector. -/
@[step]
theorem alloc.vec.Vec.split_off.spec {T A : Type} (inst : core.clone.Clone A) (self : alloc.vec.Vec T)
    («at» : Usize) (h : «at».val ≤ self.length) :
    alloc.vec.Vec.split_off inst self «at»
      ⦃ tail kept => tail.val = self.val.drop «at».val ∧ kept.val = self.val.take «at».val ⦄ := by
  have h' : «at».val ≤ self.val.length := h
  simp [alloc.vec.Vec.split_off, h']

/-- `Vec::append`, when the two vectors together fit in a `usize`. -/
@[step]
theorem alloc.vec.Vec.append.spec {T : Type} (A : Type) (self other : alloc.vec.Vec T)
    (h : self.length + other.length ≤ Usize.max) :
    alloc.vec.Vec.append A self other ⦃ joined emptied => joined.val = self.val ++ other.val ∧ emptied.val = [] ⦄ := by
  have h' : self.val.length + other.val.length ≤ Usize.max := h
  simp [alloc.vec.Vec.append, h']

@[step]
theorem alloc.vec.Vec.Insts.Minga_modelPureSeqSeq.length.spec {T : Type} (self : alloc.vec.Vec T) :
    alloc.vec.Vec.Insts.Minga_modelPureSeqSeq.length self ⦃ n => n.val = self.val.length ⦄ := by
  simp [alloc.vec.Vec.Insts.Minga_modelPureSeqSeq.length, alloc.vec.Vec.len]

@[step]
theorem alloc.vec.Vec.Insts.Minga_modelPureSeqSeq.split_tail.spec {T : Type} (self : alloc.vec.Vec T)
    («at» : Usize) (h : «at».val ≤ self.val.length) :
    alloc.vec.Vec.Insts.Minga_modelPureSeqSeq.split_tail self «at»
      ⦃ tail kept => tail.val = self.val.drop «at».val ∧ kept.val = self.val.take «at».val ⦄ := by
  unfold alloc.vec.Vec.Insts.Minga_modelPureSeqSeq.split_tail
  exact alloc.vec.Vec.split_off.spec _ self «at» h

@[step]
theorem alloc.vec.Vec.Insts.Minga_modelPureSeqSeq.join.spec {T : Type} (self other : alloc.vec.Vec T)
    (h : self.val.length + other.val.length ≤ Usize.max) :
    alloc.vec.Vec.Insts.Minga_modelPureSeqSeq.join self other ⦃ joined => joined.val = self.val ++ other.val ⦄ := by
  unfold alloc.vec.Vec.Insts.Minga_modelPureSeqSeq.join
  step*

/-- `overwrite` puts `from` over the items of `self` that start at `at`, and returns the items it replaced. -/
@[step]
theorem alloc.vec.Vec.Insts.Minga_modelPureSeqSeq.overwrite.spec {T : Type} (self «from» : alloc.vec.Vec T)
    («at» : Usize) (h : «at».val + «from».val.length ≤ self.val.length) :
    alloc.vec.Vec.Insts.Minga_modelPureSeqSeq.overwrite self «at» «from»
      ⦃ replaced result =>
        replaced.val = (self.val.drop «at».val).take «from».val.length ∧
        result.val = self.val.take «at».val ++ «from».val ++ self.val.drop («at».val + «from».val.length) ⦄ := by
  unfold alloc.vec.Vec.Insts.Minga_modelPureSeqSeq.overwrite
  step*
  all_goals (simp_all [alloc.vec.Vec.len]; try scalar_tac)

/-- Closes an equation between lists built from `take`, `drop` and `++`, by comparing the two sides item by item and leaving the index arithmetic to `omega`. -/
macro "list_pieces" : tactic =>
  `(tactic| (
    apply List.ext_getElem?
    intro n
    simp only [List.getElem?_append, List.getElem?_take, List.getElem?_drop, List.length_append,
      List.length_take, List.length_drop]
    split_ifs <;> first | rfl | omega | (congr 1; omega)))

/-- Closes what is left of the `splice` theorem once the program has been stepped through: bounds, and equations between lists. -/
macro "splice_close" : tactic =>
  `(tactic| ((repeat' (first | (refine ⟨?_, ?_⟩) | intro _)) <;> first | omega | list_pieces))

set_option maxHeartbeats 2000000 in
/-- **A splice on a `Vec` is the splice on a plain list.** `splice(seq, start, delete, inserted)` returns `None` when `start + delete` is past the end of `seq`. Otherwise it returns the sequence with the `delete` items from `start` replaced by `inserted`, which is `take start seq ++ inserted ++ drop (start + delete) seq`, and the items it removed, `take delete (drop start seq)`. It returns a value on every input whose result fits in a `usize`; a longer `Vec` cannot exist. -/
theorem pure.seq.splice.spec {T : Type} (seq inserted : alloc.vec.Vec T) (start delete : Usize)
    (hfits : start.val + delete.val ≤ seq.val.length →
      seq.val.length - delete.val + inserted.val.length ≤ Usize.max) :
    pure.seq.splice (alloc.vec.Vec.Insts.Minga_modelPureSeqSeq T) seq start delete inserted
      ⦃ r =>
        (start.val + delete.val ≤ seq.val.length →
          ∃ result removed, r = some (result, removed) ∧
            result.val = seq.val.take start.val ++ inserted.val ++ seq.val.drop (start.val + delete.val) ∧
            removed.val = (seq.val.drop start.val).take delete.val) ∧
        (seq.val.length < start.val + delete.val → r = none) ⦄ := by
  unfold pure.seq.splice
  step*
  by_cases hlt : delete < i2
  · simp only [hlt, ↓reduceIte, bind_ok]
    step*
    all_goals (simp_all <;> first | scalar_tac | splice_close)
  · simp only [hlt, ↓reduceIte, bind_ok]
    step*
    all_goals (simp_all <;> first | scalar_tac | splice_close)

end minga_model
