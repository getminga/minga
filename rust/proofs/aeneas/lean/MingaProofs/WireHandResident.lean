module
public import MingaProofs.WireDecode
@[expose] public section
open Aeneas Aeneas.Std Result MingaProofs

set_option linter.unusedTactic false

namespace minga_wire

prove_total minga_wire.hand.gui_resident_semantics

end minga_wire
