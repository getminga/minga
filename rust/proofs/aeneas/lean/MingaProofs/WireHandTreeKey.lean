module
public import MingaProofs.WireHandBase
@[expose] public section
open Aeneas Aeneas.Std Result MingaProofs

set_option linter.unusedTactic false

namespace minga_wire

prove_total minga_wire.hand.gui_file_tree
prove_total minga_wire.hand.gui_which_key

end minga_wire
