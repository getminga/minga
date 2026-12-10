module
public import MingaProofs.Trial.Funs
public import Mathlib.Tactic.IntervalCases
@[expose] public section
open Aeneas Aeneas.Std Result

-- The linter misreports the `all_goals` finishers after `step*` as unused; removing them breaks the proofs.
set_option linter.unusedTactic false

namespace minga_proof_trial

/-- `read_u8` never fails, keeps the payload, and advances by exactly one byte when it succeeds. -/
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

/-- The big-endian `u32` made of four bytes. -/
def be32 (b0 b1 b2 b3 : U8) : BitVec 32 :=
  (b0.bv.setWidth 32 <<< 24) ||| (b1.bv.setWidth 32 <<< 16) ||| (b2.bv.setWidth 32 <<< 8) ||| b3.bv.setWidth 32

@[step]
theorem codec.Cursor.read_u32.spec (c : codec.Cursor) :
    codec.Cursor.read_u32 c ⦃ r c' =>
      c'.bytes = c.bytes ∧
      match r with
      | .Ok v => c.pos.val + 4 ≤ c.bytes.length ∧ c'.pos.val = c.pos.val + 4 ∧
          v.bv = be32 c.bytes.val[c.pos.val]! c.bytes.val[c.pos.val + 1]! c.bytes.val[c.pos.val + 2]! c.bytes.val[c.pos.val + 3]!
      | .Err e => e = .UnexpectedEnd ∧ c.bytes.length < c.pos.val + 4 ⦄ := by
  unfold codec.Cursor.read_u32
  step*
  all_goals (simp_all [be32]; try scalar_tac)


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

/-- Four bytes that read back, big-endian, as `v`. -/
def Be32Bytes (bs : List U8) (v : U32) : Prop :=
  ∃ b0 b1 b2 b3, bs = [b0, b1, b2, b3] ∧ be32 b0 b1 b2 b3 = v.bv

theorem Be32Bytes.length {bs : List U8} {v : U32} (h : Be32Bytes bs v) : bs.length = 4 := by
  obtain ⟨_, _, _, _, rfl, _⟩ := h
  rfl

/-- Splitting a `u32` into its four big-endian bytes and joining them gives it back. Proved bit by
bit rather than with `bv_decide`, so the proof does not trust Lean's native code evaluator. -/
theorem be32_split (v : BitVec 32) :
    ((v >>> 24).setWidth 8).setWidth 32 <<< 24 ||| ((v >>> 16).setWidth 8).setWidth 32 <<< 16 |||
      ((v >>> 8).setWidth 8).setWidth 32 <<< 8 ||| (v.setWidth 8).setWidth 32 = v := by
  ext i hi
  simp [BitVec.getElem_or, BitVec.getElem_shiftLeft, BitVec.getElem_setWidth,
    BitVec.getLsbD_ushiftRight]
  interval_cases i <;> simp [BitVec.getLsbD_eq_getElem]

@[step]
theorem codec.write_u32.spec (out : alloc.vec.Vec U8) (v : U32) (h : out.length + 4 ≤ Usize.max) :
    codec.write_u32 out v ⦃ out' => ∃ bs, Be32Bytes bs v ∧ out'.val = out.val ++ bs ⦄ := by
  unfold codec.write_u32
  step*
  all_goals try (simp only [*, List.length_append, List.length_singleton]; scalar_tac)
  refine ⟨[i1, i3, i5, i6], ⟨i1, i3, i5, i6, rfl, ?_⟩, by simp [*]⟩
  simp only [be32, *, UScalar.cast_bv_eq, UScalarTy.numBits]
  exact be32_split v.bv

end minga_proof_trial
