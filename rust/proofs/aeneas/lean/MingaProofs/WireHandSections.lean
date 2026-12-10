module
public import MingaProofs.WireHand
@[expose] public section
open Aeneas Aeneas.Std Result MingaProofs

set_option linter.unusedTactic false

/-! # The hand-written decoders that need a statement of their own -/

namespace minga_wire

/-! ## Reading a row buffer by the ranges stored beside it

`RowBuffer::get`, `span` and `inline_object` and `RowSplices::insert_entries` add a start and a length in `u64`, compare the sum with the buffer's length, and only then narrow it to `usize` to index. The proofs need that narrowing to keep the value, which it does because the sum is no more than a length, and a length fits in `usize`. -/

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

attribute [local simp] usize_as_u64 u32_as_u64 u16_as_u64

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

/-! ## The chat lifecycle reader

When the remedy byte is not one it knows, `read_lifecycle` puts the cursor back on that byte by adding the reason's length to where it started. The sum cannot overflow because the cursor already read past those bytes, which needs the string reader's exact length. -/

/-- `read_string16` moves the cursor by the two length bytes and the string's own length. -/
theorem codec.Cursor.read_string16.len (c : codec.Cursor) :
    codec.Cursor.read_string16 c ⦃ r c' =>
      codec.Cursor.Forward c c' ∧ MingaProofs.OkForward r (c.pos.val + 2) c'.pos.val ∧
      match r with
      | .Ok v => c'.pos.val = c.pos.val + 2 + v.length
      | .Err _ => True ⦄ := by
  unfold codec.Cursor.read_string16
  step*
  all_goals (first | (simp_all; done) | (simp_all; scalar_tac) | (simp_all; split at *; all_goals (simp_all; try scalar_tac)))

attribute [-step] codec.Cursor.read_string16.spec in
attribute [local step] codec.Cursor.read_string16.len in
/-- The generated lifecycle decoder leaves the cursor at least its `kind` byte, its `reason` and its `remedy` byte past where it started. -/
theorem generated.decode.decode_gui_agent_chat_lifecycle.reason (cursor : codec.Cursor) :
    generated.decode.decode_gui_agent_chat_lifecycle cursor ⦃ r after =>
      after.bytes = cursor.bytes ∧ after.pos.val ≤ max cursor.pos.val cursor.bytes.length ∧
      OkForward r (cursor.pos.val + 12) after.pos.val ∧
      match r with
      | .Ok v => cursor.pos.val + 3 + v.reason.length ≤ after.pos.val
      | .Err _ => True ⦄ := by
  unfold generated.decode.decode_gui_agent_chat_lifecycle
  total_steps

prove_total minga_wire.hand.gui_agent_chat "from_wire"

attribute [-step] generated.decode.decode_gui_agent_chat_lifecycle.total in
attribute [local step] generated.decode.decode_gui_agent_chat_lifecycle.reason in
set_option maxRecDepth 8192 in
@[step]
theorem hand.gui_agent_chat.read_lifecycle.total : total_of% hand.gui_agent_chat.read_lifecycle := by
  intros
  unfold hand.gui_agent_chat.read_lifecycle
  total_steps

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

/-! ## The observatory, whose two lists live inside the message -/

prove_total_callees minga_wire.hand hand.gui_observatory.decode_section

/-- A default observatory message has no nodes and no sparklines. -/
@[step]
theorem hand.gui_observatory.GuiObservatory.Insts.CoreDefaultDefault.default.spec :
    hand.gui_observatory.GuiObservatory.Insts.CoreDefaultDefault.default ⦃ m =>
      m.nodes.length = 0 ∧ m.sparklines.length = 0 ⦄ := by
  unfold hand.gui_observatory.GuiObservatory.Insts.CoreDefaultDefault.default
  simp [alloc.vec.Vec.Insts.CoreDefaultDefault.default, core.option.Option.Insts.CoreDefaultDefault.default]

set_option maxRecDepth 8192 in
@[step]
theorem hand.gui_observatory.decode_section.spec (cursor : codec.Cursor)
    (message : hand.gui_observatory.GuiObservatory) (hn : message.nodes.length ≤ cursor.pos.val)
    (hs : message.sparklines.length ≤ cursor.pos.val) :
    hand.gui_observatory.decode_section cursor message ⦃ r after message' =>
      after.bytes = cursor.bytes ∧ after.pos.val ≤ max cursor.pos.val cursor.bytes.length ∧
      OkForward r (cursor.pos.val + 3) after.pos.val ∧ OkForward r message'.nodes.length after.pos.val ∧
      OkForward r message'.sparklines.length after.pos.val ⦄ := by
  unfold hand.gui_observatory.decode_section
  total_steps

set_option maxRecDepth 8192 in
@[step]
theorem hand.gui_observatory.decode_loop.spec (cursor : codec.Cursor)
    (message : hand.gui_observatory.GuiObservatory) (hn : message.nodes.length ≤ cursor.pos.val)
    (hs : message.sparklines.length ≤ cursor.pos.val) :
    hand.gui_observatory.decode_loop cursor message ⦃ r after =>
      after.bytes = cursor.bytes ∧ after.pos.val ≤ max cursor.pos.val cursor.bytes.length ∧
      OkForward r cursor.pos.val after.pos.val ⦄ := by
  unfold hand.gui_observatory.decode_loop
  apply loop.spec_decr_nat
    (fun (p : codec.Cursor × hand.gui_observatory.GuiObservatory) => Usize.max - p.1.pos.val)
    (fun p => cursor.pos.val ≤ p.1.pos.val ∧ p.1.bytes = cursor.bytes ∧
      p.1.pos.val ≤ max cursor.pos.val cursor.bytes.length ∧ p.2.nodes.length ≤ p.1.pos.val ∧
      p.2.sparklines.length ≤ p.1.pos.val)
  · simp only [Prod.forall]
    intros
    unfold hand.gui_observatory.decode_loop.body
    total_steps
  · total_close

@[step]
theorem hand.gui_observatory.decode.total : total_of% hand.gui_observatory.decode := by
  intros
  unfold hand.gui_observatory.decode
  total_steps

/-! ## Two loops whose cursor the translation carries as its two fields

Aeneas splits the cursor these loops carry into its bytes and its position, so the loop takes no `Cursor` for the generated statement to speak about. -/

prove_total_callees minga_wire.hand hand.gui_agent_chat.decode_loop

set_option maxRecDepth 8192 in
@[step]
theorem hand.gui_agent_chat.decode_loop.spec (s : Slice U8) (i count : Usize)
    (sections : alloc.vec.Vec hand.gui_agent_chat.AgentChatSection) (index : Usize)
    (h : sections.length ≤ index.val) :
    hand.gui_agent_chat.decode_loop s i count sections index ⦃ r after =>
      after.bytes = s ∧ after.pos.val ≤ max i.val s.length ∧ OkForward r i.val after.pos.val ⦄ := by
  unfold hand.gui_agent_chat.decode_loop
  apply loop.spec_decr_nat
    (fun (p : Slice U8 × Usize × alloc.vec.Vec hand.gui_agent_chat.AgentChatSection × Usize) =>
      Usize.max - p.2.2.2.val)
    (fun p => p.1 = s ∧ i.val ≤ p.2.1.val ∧ p.2.1.val ≤ max i.val s.length ∧ p.2.2.1.length ≤ p.2.2.2.val)
  · simp only [Prod.forall]
    intros
    unfold hand.gui_agent_chat.decode_loop.body
    total_steps
  · total_close

set_option maxRecDepth 8192 in
@[step]
theorem hand.gui_agent_chat.decode.total : total_of% hand.gui_agent_chat.decode := by
  intros
  unfold hand.gui_agent_chat.decode
  total_steps

prove_total_callees minga_wire.hand hand.gui_status_bar.read_section
prove_total_callees minga_wire.hand hand.gui_status_bar.read_agent_body

/-- The body of a status bar's agent section, as `read_section` hands it back unread: both ends are inside the bytes. -/
@[simp]
abbrev hand.gui_status_bar.BodyInside (r : core.result.Result (Option (Usize × Usize)) codec.ErrorKind)
    (len : Nat) : Prop :=
  match r with
  | .Ok (some (a, b)) => a.val ≤ len ∧ b.val ≤ len
  | _ => True

set_option maxRecDepth 8192 in
@[step]
theorem hand.gui_status_bar.read_section.spec (cursor : codec.Cursor)
    (message : hand.gui_status_bar.GuiStatusBar) :
    hand.gui_status_bar.read_section cursor message ⦃ r after _ =>
      after.bytes = cursor.bytes ∧ after.pos.val ≤ max cursor.pos.val cursor.bytes.length ∧
      OkForward r (cursor.pos.val + 3) after.pos.val ∧
      hand.gui_status_bar.BodyInside r cursor.bytes.length ⦄ := by
  unfold hand.gui_status_bar.read_section
  total_steps

set_option maxRecDepth 8192 in
@[step]
theorem hand.gui_status_bar.read_sections_loop.spec (s : Slice U8) (i : Usize) (section_count : U8)
    (message : hand.gui_status_bar.GuiStatusBar) (agent_body : Option (Usize × Usize)) (index : U8)
    (h : hand.gui_status_bar.BodyInside (.Ok agent_body) s.length) :
    hand.gui_status_bar.read_sections_loop s i section_count message agent_body index ⦃ r after _ =>
      after.bytes = s ∧ after.pos.val ≤ max i.val s.length ∧ OkForward r i.val after.pos.val ∧
      hand.gui_status_bar.BodyInside r s.length ⦄ := by
  unfold hand.gui_status_bar.read_sections_loop
  apply loop.spec_decr_nat
    (fun (p : Slice U8 × Usize × hand.gui_status_bar.GuiStatusBar × Option (Usize × Usize) × U8) =>
      U8.max - p.2.2.2.2.val)
    (fun p => p.1 = s ∧ i.val ≤ p.2.1.val ∧ p.2.1.val ≤ max i.val s.length ∧
      hand.gui_status_bar.BodyInside (.Ok p.2.2.2.1) s.length)
  · simp only [Prod.forall]
    intros
    unfold hand.gui_status_bar.read_sections_loop.body
    total_steps
  · total_close

@[step]
theorem hand.gui_status_bar.read_sections.spec (cursor : codec.Cursor) (section_count : U8)
    (message : hand.gui_status_bar.GuiStatusBar) :
    hand.gui_status_bar.read_sections cursor section_count message ⦃ r after _ =>
      after.bytes = cursor.bytes ∧ after.pos.val ≤ max cursor.pos.val cursor.bytes.length ∧
      OkForward r cursor.pos.val after.pos.val ∧ hand.gui_status_bar.BodyInside r cursor.bytes.length ⦄ := by
  unfold hand.gui_status_bar.read_sections
  total_steps

set_option maxRecDepth 8192 in
@[step]
theorem hand.gui_status_bar.read_agent_body.spec (cursor : codec.Cursor) (start «end» : Usize)
    (message : hand.gui_status_bar.GuiStatusBar) (hs : start.val ≤ cursor.bytes.length)
    (he : «end».val ≤ cursor.bytes.length) :
    hand.gui_status_bar.read_agent_body cursor start «end» message ⦃ r after =>
      after.bytes = cursor.bytes ∧ after.pos.val ≤ max cursor.pos.val cursor.bytes.length ∧
      OkForward r cursor.pos.val after.pos.val ⦄ := by
  unfold hand.gui_status_bar.read_agent_body
  total_steps

prove_total minga_wire.hand.gui_status_bar "CoreDefaultDefault"

set_option maxRecDepth 8192 in
@[step]
theorem hand.gui_status_bar.decode.total : total_of% hand.gui_status_bar.decode := by
  intros
  unfold hand.gui_status_bar.decode
  total_steps
/-! ## Everything else -/

prove_total minga_wire.hand

end minga_wire
