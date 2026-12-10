module
public import MingaProofs.Wire.Funs
public import MingaProofs.Total
@[expose] public section
open Aeneas Aeneas.Std Result

-- The linter misreports the `all_goals` finishers after `step*` as unused; removing them breaks the proofs.
set_option linter.unusedTactic false
-- The string readers finish each case with `simp_all <;> scalar_tac`, which the linter would have written with `;`; that form leaves a case open.
set_option linter.unnecessarySeqFocus false

namespace minga_wire

/-! # The byte primitives of `minga-wire/src/codec.rs`

Every reader below is proved for every cursor, including one whose `pos` is past the end of its bytes (`pos` is a public field). Each theorem says three things: the reader returns a value (it never panics, indexes past the end or overflows), it leaves `bytes` alone, and where it leaves `pos`. A reader that succeeds had the bytes it read inside the slice. -/

/-! ## The standard-library models in `Wire/FunsExternal.lean` -/

@[step]
theorem _root_.alloc.vec.Vec.Insts.CoreDefaultDefault.default.spec (T : Type) :
    alloc.vec.Vec.Insts.CoreDefaultDefault.default T ⦃ v => v.val = [] ⦄ := by
  unfold alloc.vec.Vec.Insts.CoreDefaultDefault.default
  simp

@[step]
theorem _root_.core.option.Option.Insts.CoreDefaultDefault.default.spec (T : Type) :
    core.option.Option.Insts.CoreDefaultDefault.default T ⦃ o => o = none ⦄ := by
  unfold core.option.Option.Insts.CoreDefaultDefault.default
  simp

/-- `extend_from_slice` on bytes appends the slice, when the result fits in a vector. Cloning a byte returns it. -/
@[step]
theorem _root_.Aeneas.Std.alloc.vec.Vec.extend_from_slice.spec_u8 (v : alloc.vec.Vec U8) (s : Slice U8)
    (h : v.length + s.length ≤ Usize.max) :
    alloc.vec.Vec.extend_from_slice core.clone.CloneU8 v s ⦃ v' => v'.val = v.val ++ s.val ⦄ := by
  unfold alloc.vec.Vec.extend_from_slice
  simp only [h, ↓reduceDIte]
  apply WP.spec_bind (List.clone_spec (by intro x _; rfl))
  intro l hl
  simp [hl]

/-- A vector made with a capacity is empty. -/
@[simp, scalar_tac_simps]
theorem _root_.Aeneas.Std.alloc.vec.Vec.with_capacity_length (T : Type) (n : Usize) :
    (alloc.vec.Vec.with_capacity T n).length = 0 := by
  simp [alloc.vec.Vec.with_capacity]

/-- A vector seen as a slice has the vector's length. -/
@[simp, scalar_tac_simps]
theorem _root_.Aeneas.Std.alloc.vec.Vec.deref_length {T : Type} (v : alloc.vec.Vec T) :
    (alloc.vec.Vec.deref v).length = v.length := by
  simp [alloc.vec.Vec.deref, alloc.vec.Vec.length]

/-- `Vec::reserve` returns the vector as it is: the model does not track capacity. -/
@[step]
theorem alloc.vec.Vec.reserve.spec {T : Type} (A : Type) (v : alloc.vec.Vec T) (n : Usize) :
    alloc.vec.Vec.reserve A v n ⦃ v' => v' = v ⦄ := by
  simp [alloc.vec.Vec.reserve]

/-- `Result::ok` returns on every result. -/
@[step]
theorem core.result.Result.ok.spec {T E : Type} (r : core.result.Result T E) :
    core.result.Result.ok r ⦃ _ => True ⦄ := by
  cases r <;> simp [core.result.Result.ok]

/-- `Result::is_err` returns on every result. -/
@[step]
theorem core.result.Result.is_err.spec {T E : Type} (r : core.result.Result T E) :
    core.result.Result.is_err r ⦃ _ => True ⦄ := by
  cases r <;> simp [core.result.Result.is_err]

/-! ## Readers -/

@[step]
theorem codec.Cursor.new.spec (bytes : Slice U8) :
    codec.Cursor.new bytes ⦃ c => c.bytes = bytes ∧ c.pos.val = 0 ⦄ := by
  unfold codec.Cursor.new
  simp

@[step]
theorem codec.Cursor.is_at_end.spec (c : codec.Cursor) :
    codec.Cursor.is_at_end c ⦃ b => b = decide (c.bytes.length ≤ c.pos.val) ⦄ := by
  unfold codec.Cursor.is_at_end
  simp

@[step]
theorem codec.Cursor.remaining.spec (c : codec.Cursor) :
    codec.Cursor.remaining c ⦃ n => n.val = c.bytes.length - c.pos.val ⦄ := by
  unfold codec.Cursor.remaining
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem codec.Cursor.read_u8.spec (c : codec.Cursor) :
    codec.Cursor.read_u8 c ⦃ r c' =>
      c'.bytes = c.bytes ∧
      match r with
      | .Ok b => c.pos.val < c.bytes.length ∧ b = c.bytes.val[c.pos.val]! ∧ c'.pos.val = c.pos.val + 1
      | .Err e => e = .UnexpectedEnd ∧ c'.pos = c.pos ∧ c.bytes.length ≤ c.pos.val ⦄ := by
  unfold codec.Cursor.read_u8
  step*
  all_goals (simp_all; try grind)

/-- What every multi-byte reader promises when it fails: the bytes ran out, and `pos` moved forward at most to the end. -/
@[simp, scalar_tac_simps]
abbrev codec.Cursor.ShortRead (c c' : codec.Cursor) (e : codec.ErrorKind) (width : Nat) : Prop :=
  e = .UnexpectedEnd ∧ c.bytes.length < c.pos.val + width ∧
    c.pos.val ≤ c'.pos.val ∧ c'.pos.val ≤ max c.pos.val c.bytes.length

@[step]
theorem codec.Cursor.read_u16.spec (c : codec.Cursor) :
    codec.Cursor.read_u16 c ⦃ r c' =>
      c'.bytes = c.bytes ∧
      match r with
      | .Ok _ => c.pos.val + 2 ≤ c.bytes.length ∧ c'.pos.val = c.pos.val + 2
      | .Err e => codec.Cursor.ShortRead c c' e 2 ⦄ := by
  unfold codec.Cursor.read_u16
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem codec.Cursor.read_u24.spec (c : codec.Cursor) :
    codec.Cursor.read_u24 c ⦃ r c' =>
      c'.bytes = c.bytes ∧
      match r with
      | .Ok _ => c.pos.val + 3 ≤ c.bytes.length ∧ c'.pos.val = c.pos.val + 3
      | .Err e => codec.Cursor.ShortRead c c' e 3 ⦄ := by
  unfold codec.Cursor.read_u24
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem codec.Cursor.read_u32.spec (c : codec.Cursor) :
    codec.Cursor.read_u32 c ⦃ r c' =>
      c'.bytes = c.bytes ∧
      match r with
      | .Ok _ => c.pos.val + 4 ≤ c.bytes.length ∧ c'.pos.val = c.pos.val + 4
      | .Err e => codec.Cursor.ShortRead c c' e 4 ⦄ := by
  unfold codec.Cursor.read_u32
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem codec.Cursor.read_u64.spec (c : codec.Cursor) :
    codec.Cursor.read_u64 c ⦃ r c' =>
      c'.bytes = c.bytes ∧
      match r with
      | .Ok _ => c.pos.val + 8 ≤ c.bytes.length ∧ c'.pos.val = c.pos.val + 8
      | .Err e => codec.Cursor.ShortRead c c' e 8 ⦄ := by
  unfold codec.Cursor.read_u64
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem codec.Cursor.skip.spec (c : codec.Cursor) (len : Usize) :
    codec.Cursor.skip c len ⦃ r c' =>
      c'.bytes = c.bytes ∧
      match r with
      | .Ok _ => c.pos.val + len.val ≤ max c.pos.val c.bytes.length ∧ c'.pos.val = c.pos.val + len.val
      | .Err e => e = .UnexpectedEnd ∧ c'.pos = c.pos ∧ c.bytes.length - c.pos.val < len.val ⦄ := by
  unfold codec.Cursor.skip
  step*
  all_goals (simp_all; try scalar_tac)

/-- A window is the same bytes cut off `len` past `pos`, at the same `pos`, so its offsets are the outer cursor's. It exists only when `pos` and the `len` bytes after it are inside the outer bytes. -/
@[step]
theorem codec.Cursor.window.spec (c : codec.Cursor) (len : Usize) :
    codec.Cursor.window c len ⦃ r =>
      match r with
      | .Ok w => c.pos.val + len.val ≤ c.bytes.length ∧ w.pos = c.pos ∧
          w.bytes.val = c.bytes.val.take (c.pos.val + len.val)
      | .Err e => e = .UnexpectedEnd ∧ c.bytes.length < c.pos.val + len.val ⦄ := by
  unfold codec.Cursor.window
  step*
  all_goals (simp_all; try scalar_tac)

/-- The copy loop of `read_bytes` fills `out` up to `len` bytes, reading only inside `s`. -/
@[step]
theorem codec.Cursor.read_bytes_loop.spec (s : Slice U8) (i len : Usize) (out : alloc.vec.Vec U8)
    (index : Usize) (hi : len.val = 0 ∨ i.val + len.val ≤ s.length) (hidx : index.val ≤ len.val)
    (hout : out.length = index.val) :
    codec.Cursor.read_bytes_loop s i len out index ⦃ out' => out'.length = len.val ⦄ := by
  unfold codec.Cursor.read_bytes_loop
  apply loop.spec_decr_nat (fun (p : alloc.vec.Vec U8 × Usize) => len.val - p.2.val)
    (fun p => p.2.val ≤ len.val ∧ p.1.length = p.2.val)
  · rintro ⟨o, j⟩ ⟨hj, ho⟩
    unfold codec.Cursor.read_bytes_loop.body
    step*
    all_goals (simp_all; try scalar_tac)
  · simp_all

@[step]
theorem codec.Cursor.read_bytes.spec (c : codec.Cursor) (len : Usize) :
    codec.Cursor.read_bytes c len ⦃ r c' =>
      c'.bytes = c.bytes ∧
      match r with
      | .Ok out => c.pos.val + len.val ≤ max c.pos.val c.bytes.length ∧ c'.pos.val = c.pos.val + len.val ∧
          out.length = len.val
      | .Err e => e = .UnexpectedEnd ∧ c'.pos = c.pos ∧ c.bytes.length - c.pos.val < len.val ⦄ := by
  unfold codec.Cursor.read_bytes
  step*
  all_goals (simp_all; try scalar_tac)

/-- What a string reader promises: it leaves the bytes alone and moves `pos` forward, never past the end unless it started there. When it returns `Ok` it has also moved past its length prefix. -/
@[simp, scalar_tac_simps]
abbrev codec.Cursor.Forward (c c' : codec.Cursor) : Prop :=
  c'.bytes = c.bytes ∧ c.pos.val ≤ c'.pos.val ∧ c'.pos.val ≤ max c.pos.val c.bytes.length

@[step]
theorem codec.Cursor.read_string8.spec (c : codec.Cursor) :
    codec.Cursor.read_string8 c ⦃ r c' =>
      codec.Cursor.Forward c c' ∧ MingaProofs.OkForward r (c.pos.val + 1) c'.pos.val ⦄ := by
  unfold codec.Cursor.read_string8
  step*
  all_goals (first | (simp_all; done) | (simp_all; scalar_tac) | (simp_all; split at * <;> simp_all <;> scalar_tac))

@[step]
theorem codec.Cursor.read_string16.spec (c : codec.Cursor) :
    codec.Cursor.read_string16 c ⦃ r c' =>
      codec.Cursor.Forward c c' ∧ MingaProofs.OkForward r (c.pos.val + 2) c'.pos.val ⦄ := by
  unfold codec.Cursor.read_string16
  step*
  all_goals (first | (simp_all; done) | (simp_all; scalar_tac) | (simp_all; split at * <;> simp_all <;> scalar_tac))

@[step]
theorem codec.Cursor.read_string32.spec (c : codec.Cursor) :
    codec.Cursor.read_string32 c ⦃ r c' =>
      codec.Cursor.Forward c c' ∧ MingaProofs.OkForward r (c.pos.val + 4) c'.pos.val ⦄ := by
  unfold codec.Cursor.read_string32
  step*
  all_goals (first | (simp_all; done) | (simp_all; scalar_tac) | (simp_all; split at * <;> simp_all <;> scalar_tac))

end minga_wire
