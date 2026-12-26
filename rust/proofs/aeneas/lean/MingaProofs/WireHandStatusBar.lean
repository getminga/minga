module
public import MingaProofs.WireHandBase
public meta import MingaProofs.Total
@[expose] public section
open Aeneas Aeneas.Std Result MingaProofs
open Lean Elab Command

set_option linter.unusedTactic false

namespace minga_wire

attribute [local simp] usize_as_u64 u32_as_u64 u16_as_u64

/-! ## The observatory, whose two lists live inside the message -/

-- Guarded so `hand/gui_observatory.rs` can be deleted in a separate PR without breaking Lean elaboration before this file drops the retired theorems.
-- Disable macro hygiene so quoted theorem names and `minga_wire.hand` keep their exact un-scoped names for `prove_total_callees` and `audit_total`.
set_option hygiene false in
elab "prove_gui_observatory_if_present" : command => do
  if (← getEnv).contains `minga_wire.hand.gui_observatory.decode then
    elabCommand (← `(command| prove_total_callees minga_wire.hand hand.gui_observatory.decode_section))
    elabCommand (← `(command|
      @[step]
      theorem hand.gui_observatory.GuiObservatory.Insts.CoreDefaultDefault.default.spec :
          hand.gui_observatory.GuiObservatory.Insts.CoreDefaultDefault.default ⦃ m =>
            m.nodes.length = 0 ∧ m.sparklines.length = 0 ⦄ := by
        unfold hand.gui_observatory.GuiObservatory.Insts.CoreDefaultDefault.default
        simp [alloc.vec.Vec.Insts.CoreDefaultDefault.default, core.option.Option.Insts.CoreDefaultDefault.default]))
    elabCommand (← `(command|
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
        total_steps))
    elabCommand (← `(command|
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
        · total_close))
    elabCommand (← `(command|
      @[step]
      theorem hand.gui_observatory.decode.total : total_of% hand.gui_observatory.decode := by
        intros
        unfold hand.gui_observatory.decode
        total_steps))

prove_gui_observatory_if_present

/-! ## Status bar, whose sections track agent_body bounds -/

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

end minga_wire
