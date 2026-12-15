module
public import MingaProofs.WireDecode
@[expose] public section
open Aeneas Aeneas.Std Result MingaProofs

set_option linter.unusedTactic false

namespace minga_wire

prove_total_shared minga_wire.hand.agent_conversation

end minga_wire
