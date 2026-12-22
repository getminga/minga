module
public import MingaProofs.Total
public import MingaModelProofs.ModelLemmas
@[expose] public section
open Aeneas Aeneas.Std Result
open MingaProofs

set_option linter.unusedTactic false
set_option linter.unreachableTactic false

namespace minga_model

/-! # `anchor.rs` returns a value on every input

`resolve_anchor` and the three loops under it read a row store through the `LineCounts` trait, which the crate implements for `Vec<u32>` and for the `imbl` row store. A trait method can do anything, so the theorems are for the implementations that behave like a row store: `row_count` returns a number, and `source_lines_at` returns for every index below it. `Returns` says that, and `Vec<u32>` is proved to be one. The `imbl` row store is not translated, so that it behaves this way is left to the crate's tests. -/

/-- An implementation of `LineCounts` that behaves like a store of `n` rows: `row_count` returns `n`, and `source_lines_at` returns a value for every index below `n`. -/
def pure.anchor.LineCounts.Returns {L : Type} (inst : pure.anchor.LineCounts L) (rows : L) (n : U64) : Prop :=
  inst.row_count rows = ok n ∧ ∀ i : U64, i.val < n.val → ∃ count, inst.source_lines_at rows i = ok count

/-- Walking back to a line stops, because the row index goes down each time round, and it never reads a row past the end, because it starts at or before the end. It ends at or before where it started. -/
@[step]
theorem pure.anchor.back_to_line_loop.spec {L : Type} (inst : pure.anchor.LineCounts L) (rows : L) (n : U64)
    (h : inst.Returns rows n) (line : U64) (position : pure.anchor.LinePosition)
    (hp : position.index.val ≤ n.val) :
    pure.anchor.back_to_line_loop inst rows line position ⦃ index _ => index.val ≤ n.val ⦄ := by
  unfold pure.anchor.back_to_line_loop
  apply loop.spec_decr_nat (fun (p : pure.anchor.LinePosition) => p.index.val)
    (fun p => p.index.val ≤ n.val)
  · intro p hp
    unfold pure.anchor.back_to_line_loop.body
    split
    · split
      · step
        obtain ⟨count, hcount⟩ := h.2 i (by scalar_tac)
        simp only [hcount, bind_ok]
        step*
        all_goals (simp_all; try scalar_tac)
      · simp_all
    · simp_all
  · exact hp

@[step]
theorem pure.anchor.back_to_line.spec {L : Type} (inst : pure.anchor.LineCounts L) (rows : L) (n : U64)
    (h : inst.Returns rows n) («from» : pure.anchor.LinePosition) (line : U64)
    (hp : «from».index.val ≤ n.val) :
    pure.anchor.back_to_line inst rows «from» line ⦃ position => position.index.val ≤ n.val ⦄ := by
  unfold pure.anchor.back_to_line
  step with pure.anchor.back_to_line_loop.spec inst rows n h
  simp_all

/-- Walking forward to the group of a line stops at the end of the rows, and a group it finds is a row of the store. Its running total of source lines cannot overflow: it only adds a count that is no more than the distance left to the line. -/
@[step]
theorem pure.anchor.group_of_line_loop.spec {L : Type} (inst : pure.anchor.LineCounts L) (rows : L) (n : U64)
    (h : inst.Returns rows n) (line : U64) (position : pure.anchor.LinePosition) :
    pure.anchor.group_of_line_loop inst rows line position
      ⦃ r => ∀ group, r = some group → group.index.val < n.val ⦄ := by
  unfold pure.anchor.group_of_line_loop
  apply loop.spec_decr_nat (fun (p : pure.anchor.LinePosition) => n.val - p.index.val) (fun _ => True)
  · intro p _
    unfold pure.anchor.group_of_line_loop.body
    simp only [h.1, bind_ok]
    split
    · split
      · obtain ⟨count, hcount⟩ := h.2 p.index (by scalar_tac)
        simp only [hcount, bind_ok]
        step*
        all_goals (simp_all; try scalar_tac)
      · simp_all
    · simp_all
  · trivial

@[step]
theorem pure.anchor.group_of_line.spec {L : Type} (inst : pure.anchor.LineCounts L) (rows : L) (n : U64)
    (h : inst.Returns rows n) («from» : pure.anchor.LinePosition) (line : U64) :
    pure.anchor.group_of_line inst rows «from» line
      ⦃ r => ∀ group, r = some group → group.index.val < n.val ⦄ := by
  unfold pure.anchor.group_of_line
  exact pure.anchor.group_of_line_loop.spec inst rows n h line «from»

/-- Checking that a row stays in its group stops at the anchor row, which is a row of the store, so it never reads past the end. -/
@[step]
theorem pure.anchor.stays_in_group_loop.spec {L : Type} (inst : pure.anchor.LineCounts L) (rows : L) (n : U64)
    (h : inst.Returns rows n) (anchor index : U64) (ha : anchor.val < n.val) :
    pure.anchor.stays_in_group_loop inst rows anchor index ⦃ _ => True ⦄ := by
  unfold pure.anchor.stays_in_group_loop
  apply loop.spec_decr_nat (fun (i : U64) => anchor.val - i.val) (fun _ => True)
  · intro i _
    unfold pure.anchor.stays_in_group_loop.body
    split
    · step
      obtain ⟨count, hcount⟩ := h.2 index1 (by scalar_tac)
      simp only [hcount, bind_ok]
      split
      · simp_all
      · simp_all; scalar_tac
    · simp_all
  · trivial

@[step]
theorem pure.anchor.stays_in_group.spec {L : Type} (inst : pure.anchor.LineCounts L) (rows : L) (n : U64)
    (h : inst.Returns rows n) (group_row anchor : U64) (ha : anchor.val < n.val) :
    pure.anchor.stays_in_group inst rows group_row anchor ⦃ _ => True ⦄ := by
  unfold pure.anchor.stays_in_group
  exact pure.anchor.stays_in_group_loop.spec inst rows n h anchor group_row ha

/-- **`resolve_anchor` returns a value on every input**, for a row store whose methods return: any hint, any line and any offset. A hint past the end of the rows is replaced by the start, and the row it resolves to is checked against the row count before it is read. -/
theorem pure.anchor.resolve_anchor.spec {L : Type} (inst : pure.anchor.LineCounts L) (rows : L) (n : U64)
    (h : inst.Returns rows n) (hint : pure.anchor.LinePosition) (line offset : U32) :
    pure.anchor.resolve_anchor inst rows hint line offset ⦃ _ => True ⦄ := by
  unfold pure.anchor.resolve_anchor
  simp only [h.1, bind_ok]
  have hstart : (if hint.index > n then pure.anchor.LinePosition.Insts.CoreDefaultDefault.default else ok hint)
      ⦃ start => start.index.val ≤ n.val ⦄ := by
    split
    · simp only [pure.anchor.LinePosition.Insts.CoreDefaultDefault.default, core.default.DefaultU64.default,
        WP.spec_ok]
      first | exact Nat.zero_le _ | (simp [UScalar.val]; done)
    · simp; scalar_tac
  apply WP.spec_bind hstart
  intro start hs
  step
  step with pure.anchor.back_to_line.spec inst rows n h
  step with pure.anchor.group_of_line.spec inst rows n h
  cases o with
  | none => simp [core.option.Option.Insts.CoreOpsTry_traitTry.branch, core.option.Option.Insts.CoreOpsTry_traitFromResidualOptionNever.from_residual]
  | some group =>
    have hg := o_post group rfl
    simp only [core.option.Option.Insts.CoreOpsTry_traitTry.branch, bind_ok]
    have hfirst : (if group.lines_before = 0#u64 then (ok 0#u64 : Result U64) else ok group.index) ⦃ _ => True ⦄ := by
      split <;> simp
    apply WP.spec_bind hfirst
    intro first_index _
    step
    split
    · simp
    · step
      split
      · simp
      · step
        step with pure.anchor.stays_in_group.spec inst rows n h
        split <;> simp

/-! ## The `Vec<u32>` row store -/

@[step]
theorem alloc.vec.VecU32.Insts.Minga_modelPureAnchorLineCounts.row_count.spec (self : alloc.vec.Vec U32) :
    alloc.vec.VecU32.Insts.Minga_modelPureAnchorLineCounts.row_count self ⦃ n => n.val = self.val.length ⦄ := by
  unfold alloc.vec.VecU32.Insts.Minga_modelPureAnchorLineCounts.row_count
  simp [alloc.vec.Vec.len]

@[step]
theorem alloc.vec.VecU32.Insts.Minga_modelPureAnchorLineCounts.source_lines_at.spec (self : alloc.vec.Vec U32)
    (index : U64) (h : index.val < self.val.length) :
    alloc.vec.VecU32.Insts.Minga_modelPureAnchorLineCounts.source_lines_at self index ⦃ _ => True ⦄ := by
  unfold alloc.vec.VecU32.Insts.Minga_modelPureAnchorLineCounts.source_lines_at
  step*
  simp_all
  exact Nat.lt_of_le_of_lt (Nat.mod_le _ _) h

/-- A `Vec<u32>` is a row store whose methods return. -/
theorem alloc.vec.VecU32.Insts.Minga_modelPureAnchorLineCounts.returns (self : alloc.vec.Vec U32) :
    ∃ n, alloc.vec.VecU32.Insts.Minga_modelPureAnchorLineCounts.Returns self n := by
  obtain ⟨n, hn, hlen⟩ := eq_ok_of_spec (alloc.vec.VecU32.Insts.Minga_modelPureAnchorLineCounts.row_count.spec self)
  refine ⟨n, hn, fun i hi => ?_⟩
  obtain ⟨count, hcount, -⟩ := eq_ok_of_spec
    (alloc.vec.VecU32.Insts.Minga_modelPureAnchorLineCounts.source_lines_at.spec self i (by omega))
  exact ⟨count, hcount⟩

/-- **`resolve_anchor` on a `Vec<u32>` returns a value on every input.** -/
theorem pure.anchor.resolve_anchor.vec_total (rows : alloc.vec.Vec U32) (hint : pure.anchor.LinePosition)
    (line offset : U32) :
    pure.anchor.resolve_anchor alloc.vec.VecU32.Insts.Minga_modelPureAnchorLineCounts rows hint line offset
      ⦃ _ => True ⦄ := by
  obtain ⟨n, h⟩ := alloc.vec.VecU32.Insts.Minga_modelPureAnchorLineCounts.returns rows
  exact pure.anchor.resolve_anchor.spec _ rows n h hint line offset

/-! The derived `Default` of `LinePosition`. -/

prove_total minga_model.pure.anchor

end minga_model
