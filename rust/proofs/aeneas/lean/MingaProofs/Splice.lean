module
public import MingaProofs.Trial.Funs
@[expose] public section
open Aeneas Aeneas.Std Result

namespace minga_proof_trial

/-- Copying one more element of a window `drop a l` extends the copied prefix by `l[j]`. -/
theorem take_drop_succ {α} (l : List α) (a j : Nat) (haj : a ≤ j) (hj : j < l.length) :
    (l.drop a).take (j + 1 - a) = (l.drop a).take (j - a) ++ [l[j]] := by
  have : j + 1 - a = (j - a) + 1 := by omega
  rw [this, List.take_add_one]
  simp [List.getElem?_drop, show a + (j - a) = j by omega, List.getElem?_eq_getElem hj]

/-- The first loop copies `rows[i..start]` onto `out`. -/
@[step]
theorem splice.splice_rows_loop0.spec (rows : Slice splice.Row) (start : Usize)
    (out : alloc.vec.Vec splice.Row) (i : Usize)
    (hi : i.val ≤ start.val) (hs : start.val ≤ rows.length)
    (hlen : out.length + (start.val - i.val) ≤ Usize.max) :
    splice.splice_rows_loop0 rows start out i ⦃ out' =>
      out'.val = out.val ++ (rows.val.drop i.val).take (start.val - i.val) ⦄ := by
  unfold splice.splice_rows_loop0
  apply loop.spec_decr_nat (fun (p : alloc.vec.Vec splice.Row × Usize) => start.val - p.2.val)
    (fun p => i.val ≤ p.2.val ∧ p.2.val ≤ start.val ∧
      p.1.val = out.val ++ (rows.val.drop i.val).take (p.2.val - i.val) ∧
      p.1.length + (start.val - p.2.val) ≤ Usize.max)
  · rintro ⟨o, j⟩ ⟨hij, hjs, ho, hol⟩
    unfold splice.splice_rows_loop0.body
    step*
    · dsimp only at *
      refine ⟨by scalar_tac, by scalar_tac, ?_, ?_, by scalar_tac⟩
      · rw [out1_post, ho, i1_post, take_drop_succ _ _ _ hij (by scalar_tac), r_post]
        simp
      · simp [out1_post]; scalar_tac
  · simp; scalar_tac

/-- The second loop copies `inserted[j0..]` onto `out`. -/
@[step]
theorem splice.splice_rows_loop1.spec (inserted : Slice splice.Row)
    (out : alloc.vec.Vec splice.Row) (j0 : Usize) (hj0 : j0.val ≤ inserted.length)
    (hlen : out.length + (inserted.length - j0.val) ≤ Usize.max) :
    splice.splice_rows_loop1 inserted out j0 ⦃ out' => out'.val = out.val ++ inserted.val.drop j0.val ⦄ := by
  unfold splice.splice_rows_loop1
  apply loop.spec_decr_nat (fun (p : alloc.vec.Vec splice.Row × Usize) => inserted.length - p.2.val)
    (fun p => j0.val ≤ p.2.val ∧ p.2.val ≤ inserted.length ∧
      p.1.val = out.val ++ (inserted.val.drop j0.val).take (p.2.val - j0.val) ∧
      p.1.length + (inserted.length - p.2.val) ≤ Usize.max)
  · rintro ⟨o, j⟩ ⟨hij, hjs, ho, hol⟩
    unfold splice.splice_rows_loop1.body
    step*
    · dsimp only at *
      refine ⟨by scalar_tac, by scalar_tac, ?_, ?_, by scalar_tac⟩
      · rw [out1_post, ho, j1_post, take_drop_succ _ _ _ hij (by scalar_tac), r_post]
        simp
      · simp [out1_post]; scalar_tac
    · dsimp only at *
      have hj : j.val = inserted.length := by scalar_tac
      rw [ho, hj]
      simp
  · simp; scalar_tac

/-- The third loop copies `rows[k0..]` onto `out`. -/
@[step]
theorem splice.splice_rows_loop2.spec (rows : Slice splice.Row)
    (out : alloc.vec.Vec splice.Row) (k0 : Usize) (hk0 : k0.val ≤ rows.length)
    (hlen : out.length + (rows.length - k0.val) ≤ Usize.max) :
    splice.splice_rows_loop2 rows out k0 ⦃ out' => out'.val = out.val ++ rows.val.drop k0.val ⦄ := by
  unfold splice.splice_rows_loop2
  apply loop.spec_decr_nat (fun (p : alloc.vec.Vec splice.Row × Usize) => rows.length - p.2.val)
    (fun p => k0.val ≤ p.2.val ∧ p.2.val ≤ rows.length ∧
      p.1.val = out.val ++ (rows.val.drop k0.val).take (p.2.val - k0.val) ∧
      p.1.length + (rows.length - p.2.val) ≤ Usize.max)
  · rintro ⟨o, j⟩ ⟨hij, hjs, ho, hol⟩
    unfold splice.splice_rows_loop2.body
    step*
    · dsimp only at *
      refine ⟨by scalar_tac, by scalar_tac, ?_, ?_, by scalar_tac⟩
      · rw [out1_post, ho, k1_post, take_drop_succ _ _ _ hij (by scalar_tac), r_post]
        simp
      · simp [out1_post]; scalar_tac
    · dsimp only at *
      have hj : j.val = rows.length := by scalar_tac
      rw [ho, hj]
      simp
  · simp; scalar_tac

/-- **Applying a row splice equals the same splice on a plain list.** When `start + delete` lies
inside the rows, `splice_rows` returns the rows before `start`, then `inserted`, then the rows after
the deleted ones; otherwise it returns `OutOfRange`. It never panics. The precondition only says
the result fits in memory, which every real slice of rows satisfies. -/
theorem splice.splice_rows.spec (rows : Slice splice.Row) (start delete : Usize)
    (inserted : Slice splice.Row) (h : rows.length + inserted.length ≤ Usize.max) :
    splice.splice_rows rows start delete inserted ⦃ r =>
      match r with
      | .Ok out =>
          start.val + delete.val ≤ rows.length ∧
          out.val = rows.val.take start.val ++ inserted.val ++ rows.val.drop (start.val + delete.val)
      | .Err _ => rows.length < start.val + delete.val ⦄ := by
  have hnew : (alloc.vec.Vec.new splice.Row).val = [] := by simp
  unfold splice.splice_rows
  step*
  · simp only [alloc.vec.Vec.length, out1_post, out_post, hnew, List.length_append,
      List.length_take, List.length_drop] at *
    scalar_tac
  · refine ⟨by scalar_tac, ?_⟩
    simp [out2_post, out1_post, out_post, hnew, k_post]

end minga_proof_trial
