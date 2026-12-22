module
public import MingaProofs.WireDecode
@[expose] public section
open Aeneas Aeneas.Std Result MingaProofs

set_option linter.unusedTactic false

namespace minga_wire

/-! # Shared helpers and foundational hand-written decoders -/

/-- The fewest bytes a file tree row takes is 37. -/
@[step]
theorem hand.gui_file_tree.MIN_ROW_BYTES.spec :
    hand.gui_file_tree.MIN_ROW_BYTES ⦃ n => n.val = 37 ⦄ := by
  unfold hand.gui_file_tree.MIN_ROW_BYTES
  step*

/-- `usize::MAX` is `2 ^ bits - 1`. -/
theorem usize_max_eq : Usize.max = 2 ^ System.Platform.numBits - 1 := by
  simp [Usize.max, Usize.numBits]

/-- `usize` is at most 64 bits wide. -/
theorem usize_max_le : Usize.max ≤ 18446744073709551615 := by
  rw [usize_max_eq]; rcases System.Platform.numBits_eq with h | h <;> simp [h]

/-- Narrowing a `u64` that fits in `usize` keeps its value. -/
theorem u64_as_usize (x : U64) (h : x.val ≤ Usize.max) : (UScalar.cast .Usize x).val = x.val := by
  simp only [UScalar.cast_val_eq, UScalarTy.numBits]
  apply Nat.mod_eq_of_lt
  have := usize_max_eq
  have : 0 < 2 ^ System.Platform.numBits := by positivity
  omega

/-- Widening a `usize` to `u64` keeps its value. -/
theorem usize_as_u64 (x : Usize) : (UScalar.cast .U64 x).val = x.val := by
  simp only [UScalar.cast_val_eq, UScalarTy.numBits]
  apply Nat.mod_eq_of_lt
  have := usize_max_le
  scalar_tac

/-- Widening a `u32` to `u64` keeps its value. -/
theorem u32_as_u64 (x : U32) : (UScalar.cast .U64 x).val = x.val := by
  simp only [UScalar.cast_val_eq, UScalarTy.numBits]
  apply Nat.mod_eq_of_lt
  scalar_tac

/-- Widening a `u16` to `u64` keeps its value. -/
theorem u16_as_u64 (x : U16) : (UScalar.cast .U64 x).val = x.val := by
  simp only [UScalar.cast_val_eq, UScalarTy.numBits]
  apply Nat.mod_eq_of_lt
  scalar_tac

prove_total minga_wire.hand.skip
prove_total minga_wire.hand.rich_lines

end minga_wire
