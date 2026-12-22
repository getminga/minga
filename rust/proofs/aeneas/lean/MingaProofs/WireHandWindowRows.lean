module
public import MingaProofs.WireHandBase
@[expose] public section
open Aeneas Aeneas.Std Result MingaProofs

set_option linter.unusedTactic false

namespace minga_wire

attribute [local simp] usize_as_u64 u32_as_u64 u16_as_u64

/-! ## Reading a row buffer by the ranges stored beside it

`RowBuffer::get`, `span` and `inline_object` and `RowSplices::insert_entries` add a start and a length in `u64`, compare the sum with the buffer's length, and only then narrow it to `usize` to index. The proofs need that narrowing to keep the value, which it does because the sum is no more than a length, and a length fits in `usize`. -/

/-- **`RowBuffer::get` returns a value for every buffer and every range**, so it never slices past the buffer. -/
@[step]
theorem hand.window_rows.RowBuffer.get.total (self : hand.window_rows.RowBuffer)
    (range : hand.window_rows.ByteRange) : hand.window_rows.RowBuffer.get self range ⦃ _ => True ⦄ := by
  unfold hand.window_rows.RowBuffer.get
  step*
  all_goals (
    have he : «end».val ≤ Usize.max := by simp_all; scalar_tac
    have h5 := u64_as_usize «end» he
    simp_all)

/-- **`RowSplices::insert_entries` returns a value for every splice**, so it never slices past the entries. -/
@[step]
theorem hand.window_rows.RowSplices.insert_entries.total (self : hand.window_rows.RowSplices)
    (splice : hand.window_rows.RowSplice) :
    hand.window_rows.RowSplices.insert_entries self splice ⦃ _ => True ⦄ := by
  unfold hand.window_rows.RowSplices.insert_entries
  step*
  all_goals (
    have he : «end».val ≤ Usize.max := by simp_all; scalar_tac
    have h5 := u64_as_usize «end» he
    simp_all)

/-- **`RowBuffer::inline_object` returns a value for every row and every index**, so it never indexes past the objects. -/
@[step]
theorem hand.window_rows.RowBuffer.inline_object.total (self : hand.window_rows.RowBuffer)
    (row : hand.window_rows.RowRef) (index : U16) :
    hand.window_rows.RowBuffer.inline_object self row index ⦃ _ => True ⦄ := by
  unfold hand.window_rows.RowBuffer.inline_object
  step*
  have he : «at».val ≤ Usize.max := by simp_all; scalar_tac
  have h5 := u64_as_usize «at» he
  simp_all

/-- **`RowBuffer::span` returns a value for every row and every index**, so it never slices past the buffer, and the span decoder it runs on the slice returns too. -/
@[step]
theorem hand.window_rows.RowBuffer.span.total (self : hand.window_rows.RowBuffer)
    (row : hand.window_rows.RowRef) (index : U16) :
    hand.window_rows.RowBuffer.span self row index ⦃ _ => True ⦄ := by
  unfold hand.window_rows.RowBuffer.span
  have hs : hand.window_rows.SPAN_BYTES.val = 13 := by simp [global_simps]
  step*
  have he : «end».val ≤ Usize.max := by simp_all; scalar_tac
  have h5 := u64_as_usize «end» he
  simp_all

/-! ## Row lists, which read a copy of the section's bytes -/

/-- `copy_rest` copies the bytes from the cursor to the end of its slice, when the cursor is inside it. -/
@[step]
theorem hand.window_rows.copy_rest.spec (c : codec.Cursor) :
    hand.window_rows.copy_rest c ⦃ r =>
      match r with
      | .Ok bytes => c.pos.val ≤ c.bytes.length ∧ bytes.length = c.bytes.length - c.pos.val
      | .Err _ => True ⦄ := by
  unfold hand.window_rows.copy_rest
  step*
  all_goals simp_all

prove_total minga_wire.hand.window_rows
prove_total minga_wire.hand.gui_window_content
prove_total minga_wire.hand.gui_window_rows_delta
prove_total minga_wire.hand.gui_window_viewport_delta

end minga_wire
