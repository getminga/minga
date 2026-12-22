module
public import MingaProofs.WireHandBase
@[expose] public section
open Aeneas Aeneas.Std Result MingaProofs

set_option linter.unusedTactic false

namespace minga_wire

prove_total minga_wire.hand.gui_minibuffer
prove_total minga_wire.hand.gui_empty_state
prove_total minga_wire.hand.gui_signature_help
prove_total minga_wire.hand.gui_config_state
prove_total minga_wire.hand.gui_hover_popup
prove_total minga_wire.hand.gui_float_popup

end minga_wire
