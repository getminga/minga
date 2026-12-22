module
public import MingaProofs.WireHandBase
public import MingaProofs.WireHandAgent
@[expose] public section
open Aeneas Aeneas.Std Result MingaProofs

set_option linter.unusedTactic false

namespace minga_wire

attribute [local simp] usize_as_u64 u32_as_u64 u16_as_u64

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

/-! ## Agent chat loop whose cursor the translation carries as its two fields -/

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

end minga_wire
