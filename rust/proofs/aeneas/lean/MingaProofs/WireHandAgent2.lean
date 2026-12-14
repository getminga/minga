module
public import MingaProofs.WireHandAgentBase
@[expose] public section
open Aeneas Aeneas.Std Result MingaProofs

set_option linter.unusedTactic false

namespace minga_wire

prove_total_shard minga_wire.hand.agent_conversation 2 2

end minga_wire
