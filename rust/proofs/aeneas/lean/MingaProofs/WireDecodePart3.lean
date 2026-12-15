module
public import MingaProofs.WireDecodeBase
@[expose] public section
open Aeneas Aeneas.Std Result MingaProofs

set_option linter.unusedTactic false

namespace minga_wire

prove_total_shard minga_wire.generated.decode 3 3

end minga_wire
