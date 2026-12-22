module
public import MingaProofs.WireRoundTripBase
@[expose] public section
open Aeneas Aeneas.Std Result

set_option linter.unusedTactic false
set_option linter.unreachableTactic false

namespace minga_wire

prove_round_trips_shard 1 2 except

end minga_wire
