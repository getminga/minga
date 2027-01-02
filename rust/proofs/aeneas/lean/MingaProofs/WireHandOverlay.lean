module
public import MingaProofs.WireHandBase
public meta import Lean
public meta import Mathlib.Tactic.CasesM
@[expose] public section
open Aeneas Aeneas.Std Result MingaProofs

set_option linter.unusedTactic false
set_option maxHeartbeats 4000000

namespace minga_wire

local macro "overlay_steps" : tactic =>
  `(tactic|
    (repeat' first
      | simp only [Aeneas.Std.lift, Aeneas.Std.bind_tc_ok]
      | step
      | split_pairs
      | split
      | simp_all [global_simps, WP.spec_ok, WP.uncurry']
      | casesm core.result.Result Never _
      | casesm! _ ∧ _
      | apply And.intro
      | scalar_tac
      | omega
      | contradiction))

/-- The proof-only revision precedes the runtime. Lean treats `quot` syntax as unevaluated. When 0xC6
    is registered, we elaborate each quoted command with its normal top-level linters. -/
local syntax (name := overlayProofs.quot) "overlay_theorems" "{" command* "}" : command

local elab_rules : command
  | `(overlay_theorems { $commands:command* }) => do
    let env ← Lean.getEnv
    let ns := `minga_wire.hand.gui_overlay_collection
    let opcode := `minga_wire.generated.opcodes.GUI_OVERLAY_COLLECTION
    let variant := `minga_wire.generated.command.Command.GuiOverlayCollection
    let wrapper := `minga_wire.generated.command.decode_gui_overlay_collection_command
    let c6 ← `(term| 198#u8)
    let (absent, len32) ← Lean.Elab.Command.liftTermElabM do
      let actual ← Lean.Elab.Term.elabTerm (← `(term| generated.opcodes.framing_of $c6)) none
      let ty ← Lean.Meta.inferType actual
      let none_ ← Lean.Elab.Term.elabTerm (← `(term| ok none)) (some ty)
      let len32 ← Lean.Elab.Term.elabTerm (← `(term| ok (some framing.Framing.Len32))) (some ty)
      Lean.Elab.Term.synthesizeSyntheticMVarsNoPostponing
      return (← Lean.Meta.isDefEq actual none_, ← Lean.Meta.isDefEq actual len32)
    if absent then
      if env.contains opcode then
        throwError "generated GUI_OVERLAY_COLLECTION constant exists without opcode 0xC6"
      if env.contains variant || env.contains wrapper then
        throwError "overlay collection command declarations exist without opcode 0xC6"
      env.constants.forM fun decl _ => do
        if ns.isPrefixOf decl then
          throwError m!"overlay collection declaration {decl} exists without opcode 0xC6"
    else
      unless len32 && env.contains variant && env.contains wrapper do
        throwError "opcode 0xC6 requires the len32 overlay collection and its command decoder"
      let some (.defnInfo decl) := env.find? opcode |
        throwError "opcode 0xC6 requires a generated GUI_OVERLAY_COLLECTION definition"
      let exactOpcode ← Lean.Elab.Command.liftTermElabM do
        let expected ← Lean.Elab.Term.elabTerm c6 none
        Lean.Elab.Term.synthesizeSyntheticMVarsNoPostponing
        -- The generated constant is irreducible; check its declared type and body directly.
        if !(← Lean.Meta.isDefEq decl.type (← Lean.Meta.inferType expected)) then
          return false
        Lean.Meta.isDefEq decl.value expected
      unless exactOpcode do
        throwError "generated GUI_OVERLAY_COLLECTION must be the u8 value 0xC6"
      let functions ← Lean.Elab.Command.liftTermElabM (translatedFunctions ns none)
      let required := #[
        `GuiOverlayCollection.is_empty, `GuiOverlayCollection.source, `GuiOverlayCollection.pane_count,
        `GuiOverlayCollection.pane_at, `GuiOverlayCollection.pane_window_id, `GuiOverlayCollection.pane_index_loop,
        `GuiOverlayCollection.pane_index, `GuiOverlayCollection.pane, `Pane.placement_count, `Pane.placement,
        `check_placements_loop, `check_placements, `read_slice, `read_pane, `read_pane_slots, `read_panes_loop,
        `read_panes, `read_source, `compare_name_bytes_loop, `compare_name_bytes, `source_key_follows,
        `read_source_key, `read_sources_loop, `read_sources, `decode]
      for shortName in required do
        unless functions.contains (ns ++ shortName) do
          throwError m!"opcode 0xC6 is missing translated function {ns ++ shortName}"
      commands.forM Lean.Elab.Command.elabCommandTopLevel

attribute [-step] core.result.Result.Insts.CoreOpsTry.branch.step_spec in
overlay_theorems {
namespace hand.gui_overlay_collection

/-- Refining the branch also refines the preceding reader's `Result` postcondition. -/
@[local step]
theorem result_branch_spec {T E : Type _} (r : core.result.Result T E) :
    core.result.Result.Insts.CoreOpsTry.branch r ⦃ cf =>
      match cf with
      | .Continue v => r = .Ok v
      | .Break (.Err e) => r = .Err e
      | .Break (.Ok n) => nomatch n ⦄ := by
  cases r <;> simp [core.result.Result.Insts.CoreOpsTry.branch]

@[local step]
theorem option_ok_or_spec {T E : Type _} (o : Option T) (error : E) :
    core.option.Option.ok_or o error ⦃ r =>
      r = match o with | some v => .Ok v | none => .Err error ⦄ := by
  cases o <;> simp [core.option.Option.ok_or]

/-- Only `skip(0)` can succeed with an out-of-range initial position. A successful scalar read
    establishes the position bound before an arbitrary-width borrow, including an empty string. -/
@[step]
theorem read_slice.spec (c : codec.Cursor) (len : Usize) (h : c.pos.val ≤ c.bytes.length) :
    read_slice c len ⦃ r after =>
      after.bytes = c.bytes ∧ c.pos.val ≤ after.pos.val ∧ after.pos.val ≤ after.bytes.length ∧
      match r with
      | .Ok s => after.pos.val = c.pos.val + len.val ∧ s.length = len.val
      | .Err _ => True ⦄ := by
  unfold read_slice
  overlay_steps

/-- A successful read locates the two source-key slices after their one-byte lengths. Both fit in
    the bytes of the original cursor, even though the source borrows its fields independently. -/
@[step]
theorem read_source.spec (c : codec.Cursor) :
    read_source c ⦃ r after =>
      after.bytes = c.bytes ∧ c.pos.val ≤ after.pos.val ∧
      after.pos.val ≤ max c.pos.val c.bytes.length ∧
      match r with
      | .Ok s => c.pos.val + 1 + s.extension.length + 1 + s.overlay_id.length ≤ after.pos.val ∧
          after.pos.val ≤ after.bytes.length
      | .Err _ => True ⦄ := by
  unfold read_source
  overlay_steps

/-- The pane's first two bytes hold the window id. The placement borrow contains only whole
    records, a property preserved by advancing one record at a time. -/
@[step]
theorem read_pane.spec (c : codec.Cursor) :
    read_pane c ⦃ r after =>
      after.bytes = c.bytes ∧ c.pos.val ≤ after.pos.val ∧
      after.pos.val ≤ max c.pos.val c.bytes.length ∧
      match r with
      | .Ok p => c.pos.val + 2 ≤ after.pos.val ∧ after.pos.val ≤ after.bytes.length ∧
          p.placements.length % 5 = 0
      | .Err _ => True ⦄ := by
  unfold read_pane
  overlay_steps

@[step]
theorem compare_name_bytes_loop.spec (left right : Slice U8) (index : Usize) (difference : I16) :
    compare_name_bytes_loop left right index difference ⦃ _ => True ⦄ := by
  unfold compare_name_bytes_loop
  apply loop.spec_decr_nat (fun p : Usize × I16 => min left.length right.length - p.1.val)
    (fun _ => True)
  · simp only [Prod.forall]
    intros
    unfold compare_name_bytes_loop.body
    overlay_steps
  · trivial

prove_total minga_wire.hand.gui_overlay_collection "compare_name_bytes"

@[simp, scalar_tac_simps]
abbrev SourceKey.Fits (last : SourceKey) (len : Nat) : Prop :=
  last.extension_start.val ≤ last.extension_end.val ∧
  last.extension_end.val < last.id_end.val ∧ last.id_end.val ≤ len

@[simp]
abbrev PreviousFits (previous : Option SourceKey) (len : Nat) : Prop :=
  match previous with
  | none => True
  | some last => last.Fits len

@[step]
theorem source_key_follows.spec (bytes : Slice U8) (previous : Option SourceKey) (source : Source)
    (h : PreviousFits previous bytes.length) :
    source_key_follows bytes previous source ⦃ _ => True ⦄ := by
  cases previous <;> simp [PreviousFits, SourceKey.Fits] at h
  all_goals (unfold source_key_follows; overlay_steps)

@[step]
theorem read_source_key.spec (c : codec.Cursor) (first : Usize) (previous : Option SourceKey)
    (hfirst : first.val ≤ c.pos.val) (hprev : PreviousFits previous c.bytes.length) :
    read_source_key c first previous ⦃ r after =>
      after.bytes = c.bytes ∧ c.pos.val ≤ after.pos.val ∧
      after.pos.val ≤ max c.pos.val c.bytes.length ∧
      match r with
      | .Ok key => c.pos.val + 2 ≤ after.pos.val ∧ after.pos.val ≤ after.bytes.length ∧
          key.Fits after.bytes.length
      | .Err _ => True ⦄ := by
  unfold read_source_key
  overlay_steps

@[step]
theorem check_placements_loop.spec (s : Slice U8) (sources : Usize) (used : U128)
    (first_slot : U8) (pos : Usize) (hsources : sources.val ≤ 128)
    (hwhole : s.length % 5 = 0) (haligned : pos.val % 5 = 0) :
    check_placements_loop s sources used first_slot pos ⦃ _ => True ⦄ := by
  unfold check_placements_loop
  apply loop.spec_decr_nat (fun p : U128 × U8 × Usize => s.length - p.2.2.val)
    (fun p => p.2.2.val % 5 = 0)
  · simp only [Prod.forall]
    intros
    unfold check_placements_loop.body
    overlay_steps
  · exact haligned

@[step]
theorem check_placements.spec (pane : Pane) (sources : Usize) (hsources : sources.val ≤ 128)
    (hwhole : pane.placements.length % 5 = 0) :
    check_placements pane sources ⦃ _ => True ⦄ := by
  unfold check_placements
  overlay_steps

@[step]
theorem read_pane_slots.spec (c : codec.Cursor) (previous : U16) (sources : Usize)
    (hsources : sources.val ≤ 128) :
    read_pane_slots c previous sources ⦃ r after =>
      after.bytes = c.bytes ∧ c.pos.val ≤ after.pos.val ∧
      after.pos.val ≤ max c.pos.val c.bytes.length ∧
      match r with
      | .Ok _ => c.pos.val + 2 ≤ after.pos.val ∧ after.pos.val ≤ after.bytes.length
      | .Err _ => True ⦄ := by
  unfold read_pane_slots
  overlay_steps

@[step]
theorem read_sources_loop.spec (c : codec.Cursor) (start count first : Usize)
    (sources : alloc.vec.Vec U32) (previous : Option SourceKey) (index : Usize)
    (hstart : start.val ≤ c.pos.val) (hfirst : first.val ≤ c.pos.val) (hpos : c.pos.val ≤ c.bytes.length)
    (hcount : count.val ≤ 128) (hindex : index.val ≤ count.val) (hlen : sources.length = index.val)
    (hprev : PreviousFits previous c.bytes.length) :
    read_sources_loop c start count first sources previous index ⦃ r after =>
      after.bytes = c.bytes ∧ c.pos.val ≤ after.pos.val ∧ after.pos.val ≤ c.bytes.length ∧
      match r with | .Ok xs => xs.length = count.val | .Err _ => True ⦄ := by
  unfold read_sources_loop
  apply loop.spec_decr_nat
    (fun p : codec.Cursor × alloc.vec.Vec U32 × Option SourceKey × Usize => count.val - p.2.2.2.val)
    (fun (cur, xs, key, i) => cur.bytes = c.bytes ∧ c.pos.val ≤ cur.pos.val ∧ cur.pos.val ≤ c.bytes.length ∧
      i.val ≤ count.val ∧ xs.length = i.val ∧ PreviousFits key cur.bytes.length)
  · simp only [Prod.forall]
    intros
    unfold read_sources_loop.body
    overlay_steps
  · simp_all

@[step]
theorem read_sources.spec (c : codec.Cursor) (start : Usize) (hstart : start.val ≤ c.pos.val) :
    read_sources c start ⦃ r after =>
      after.bytes = c.bytes ∧ after.pos.val ≤ max c.pos.val c.bytes.length ∧
      match r with
      | .Ok xs => c.pos.val + 2 ≤ after.pos.val ∧ after.pos.val ≤ after.bytes.length ∧ xs.length ≤ 128
      | .Err _ => True ⦄ := by
  unfold read_sources
  overlay_steps

/-- The lower-bound search reads only the first two bytes of each indexed pane. Its addresses are
    relative to the copied body, not to the outer cursor's byte zero. -/
@[simp]
def PaneOffsetsFit (panes : alloc.vec.Vec U32) (len : Nat) : Prop :=
  ∀ off ∈ panes.val, off.val + 2 ≤ len

@[local simp]
theorem vec_values_eq_slice_values {T : Type _} (vec : alloc.vec.Vec T) :
    vec.val = vec.slice.val := rfl

@[local simp]
theorem with_capacity_slice_values (T : Type _) (count : Usize) :
    (alloc.vec.Vec.with_capacity T count).slice.val = [] := rfl

@[step]
theorem read_panes_loop.spec (c : codec.Cursor) (start sources count : Usize)
    (panes : alloc.vec.Vec U32) (previous : U16) (used : U128) (index : Usize)
    (hstart : start.val ≤ c.pos.val) (hpos : c.pos.val ≤ c.bytes.length)
    (hsources : sources.val ≤ 128) (hsize : c.bytes.length - start.val ≤ U32.max)
    (hindex : index.val ≤ count.val) (hlen : panes.length = index.val)
    (hfit : PaneOffsetsFit panes (c.bytes.length - start.val)) :
    read_panes_loop c start sources count panes previous used index ⦃ r after =>
      after.bytes = c.bytes ∧ c.pos.val ≤ after.pos.val ∧ after.pos.val ≤ c.bytes.length ∧
      match r with
      | .Ok p => PaneOffsetsFit p.1 (c.bytes.length - start.val)
      | .Err _ => True ⦄ := by
  unfold read_panes_loop
  apply loop.spec_decr_nat
    (fun p : codec.Cursor × alloc.vec.Vec U32 × U16 × U128 × Usize => count.val - p.2.2.2.2.val)
    (fun (cur, xs, _, _, i) => cur.bytes = c.bytes ∧ c.pos.val ≤ cur.pos.val ∧ cur.pos.val ≤ c.bytes.length ∧
      i.val ≤ count.val ∧ xs.length = i.val ∧ PaneOffsetsFit xs (c.bytes.length - start.val))
  · simp only [Prod.forall]
    intros
    unfold read_panes_loop.body
    overlay_steps
    rintro off (h | rfl)
    · solve_by_elim
    · simp only [UScalar.cast_val_eq, UScalarTy.U32_numBits_eq]
      have hoff : offset.val + 2 ≤ c.bytes.val.length - start.val := by omega
      have hfits : offset.val < 2 ^ 32 := by
        simp only [U32.max_eq] at hsize
        omega
      simpa only [Nat.mod_eq_of_lt hfits] using hoff
  · simp_all

@[step]
theorem read_panes.spec (c : codec.Cursor) (start sources : Usize)
    (hstart : start.val ≤ c.pos.val) (hpos : c.pos.val ≤ c.bytes.length)
    (hsources : sources.val ≤ 128) (hsize : c.bytes.length - start.val ≤ U32.max) :
    read_panes c start sources ⦃ r after =>
      after.bytes = c.bytes ∧ c.pos.val ≤ after.pos.val ∧ after.pos.val ≤ c.bytes.length ∧
      match r with
      | .Ok p => c.pos.val + 2 ≤ after.pos.val ∧ PaneOffsetsFit p.1 (c.bytes.length - start.val)
      | .Err _ => True ⦄ := by
  unfold read_panes
  overlay_steps

@[step]
theorem decode.spec (c : codec.Cursor) :
    decode c ⦃ r after =>
      after.bytes = c.bytes ∧ after.pos.val ≤ max c.pos.val c.bytes.length ∧
      match r with
      | .Ok overlay => c.pos.val + 4 ≤ after.pos.val ∧ PaneOffsetsFit overlay.panes overlay.body.length
      | .Err _ => True ⦄ := by
  unfold decode
  overlay_steps
  intro off hmem
  exact Nat.le_trans (by solve_by_elim) (by omega)

@[step]
theorem Pane.placement_count.spec (pane : Pane) :
    Pane.placement_count pane ⦃ n => n.val = pane.placements.length / 5 ⦄ := by
  unfold Pane.placement_count
  overlay_steps

@[step]
theorem Pane.placement.spec (pane : Pane) (index : Usize) :
    Pane.placement pane index ⦃ _ => True ⦄ := by
  unfold Pane.placement
  overlay_steps

@[step]
theorem GuiOverlayCollection.pane_window_id.spec (overlay : GuiOverlayCollection) (index : Usize)
    (hindex : index.val < overlay.panes.length) (hfit : PaneOffsetsFit overlay.panes overlay.body.length) :
    GuiOverlayCollection.pane_window_id overlay index ⦃ _ => True ⦄ := by
  have hoff := hfit overlay.panes.val[index.val] (List.getElem_mem hindex)
  unfold GuiOverlayCollection.pane_window_id
  overlay_steps

@[step]
theorem GuiOverlayCollection.pane_index_loop.spec
    (body : alloc.vec.Vec U8) (sources panes : alloc.vec.Vec U32) (window : U16) (first last : Usize)
    (hfirst : first.val ≤ last.val) (hlast : last.val ≤ panes.length)
    (hfit : PaneOffsetsFit panes body.length) :
    GuiOverlayCollection.pane_index_loop body sources panes window first last ⦃ i => i.val ≤ panes.length ⦄ := by
  unfold GuiOverlayCollection.pane_index_loop
  apply loop.spec_decr_nat (fun p : Usize × Usize => p.2.val - p.1.val)
    (fun p => p.1.val ≤ p.2.val ∧ p.2.val ≤ panes.length)
  · simp only [Prod.forall]
    intros
    unfold GuiOverlayCollection.pane_index_loop.body
    overlay_steps
  · exact ⟨hfirst, hlast⟩

@[step]
theorem GuiOverlayCollection.pane_index.spec (overlay : GuiOverlayCollection) (window : U16)
    (hfit : PaneOffsetsFit overlay.panes overlay.body.length) :
    GuiOverlayCollection.pane_index overlay window ⦃ _ => True ⦄ := by
  unfold GuiOverlayCollection.pane_index
  overlay_steps

@[local step]
theorem slice_get_usize_spec (s : Slice U32) (index : Usize) :
    core.slice.Slice.get (core.slice.index.SliceIndexUsizeSlice U32) s index
      ⦃ offset => offset = s[index]? ⦄ := by
  simp [core.slice.Slice.get]

@[step]
theorem GuiOverlayCollection.pane_at.spec (overlay : GuiOverlayCollection) (index : Usize) :
    GuiOverlayCollection.pane_at overlay index ⦃ _ => True ⦄ := by
  unfold GuiOverlayCollection.pane_at
  overlay_steps

@[step]
theorem GuiOverlayCollection.source.spec (overlay : GuiOverlayCollection) (slot : U8) :
    GuiOverlayCollection.source overlay slot ⦃ _ => True ⦄ := by
  unfold GuiOverlayCollection.source
  overlay_steps

@[step]
theorem GuiOverlayCollection.pane.spec (overlay : GuiOverlayCollection) (window : U16)
    (hfit : PaneOffsetsFit overlay.panes overlay.body.length) :
    GuiOverlayCollection.pane overlay window ⦃ _ => True ⦄ := by
  unfold GuiOverlayCollection.pane
  overlay_steps

prove_total minga_wire.hand.gui_overlay_collection

end hand.gui_overlay_collection
}

end minga_wire
