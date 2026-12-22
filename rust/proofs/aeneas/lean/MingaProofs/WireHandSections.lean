module
public import MingaProofs.WireHand
public import MingaProofs.WireHandWindowRows
public import MingaProofs.WireHandStatusBar
public import MingaProofs.WireHandAgentChat
@[expose] public section
open Aeneas Aeneas.Std Result MingaProofs

set_option linter.unusedTactic false

namespace minga_wire

/-! ## Everything else

Catch-all proving any newly added hand-written decoder not yet assigned to a parallel shard. -/

prove_total minga_wire.hand

end minga_wire
