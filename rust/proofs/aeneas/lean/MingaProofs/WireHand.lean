module
public import MingaProofs.WireDecode
@[expose] public section
open Aeneas Aeneas.Std Result MingaProofs

set_option linter.unusedTactic false

namespace minga_wire

/-- The fewest bytes a file tree row takes is 37. -/
@[step]
theorem hand.gui_file_tree.MIN_ROW_BYTES.spec :
    hand.gui_file_tree.MIN_ROW_BYTES ⦃ n => n.val = 37 ⦄ := by
  unfold hand.gui_file_tree.MIN_ROW_BYTES
  step*

/-! ## The hand-written decoders that need no statement of their own

The modules left out here are proved in `WireHandSections.lean`: each has a function whose proof needs a fact the general statement does not carry. -/

prove_total minga_wire.hand except gui_agent_chat gui_observatory gui_status_bar window_rows gui_window_content gui_window_rows_delta gui_window_viewport_delta

end minga_wire
