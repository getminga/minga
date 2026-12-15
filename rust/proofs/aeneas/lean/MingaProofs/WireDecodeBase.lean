module
public import MingaProofs.WireDecodeEnums
public import MingaProofs.WireDecodeDefaults
@[expose] public section
open Aeneas Aeneas.Std Result MingaProofs

set_option linter.unusedTactic false

namespace minga_wire

/-! # Base generated decoder proofs shared across shards

The closed enums, message defaults, and any generated decoder helper called by another generated decoder are proved once here so `WireDecodePart1`..`3` can run in parallel. -/

-- Any generated decoder helper called by another generated decoder.
prove_total_shared minga_wire.generated.decode

end minga_wire
