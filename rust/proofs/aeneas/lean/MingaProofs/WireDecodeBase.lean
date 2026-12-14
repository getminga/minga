module
public import MingaProofs.WireFraming
@[expose] public section
open Aeneas Aeneas.Std Result MingaProofs

set_option linter.unusedTactic false

namespace minga_wire

/-! # Base generated decoder proofs shared across shards

The closed enums, message defaults, and any generated decoder helper called by another generated decoder are proved once here so `WireDecodePart1`..`3` can run in parallel. -/

-- The closed enums: `from_wire`, `to_wire` and their derived impls.
prove_total minga_wire.generated.enums
-- The derived `Default` impls the decoders start their messages from.
prove_total minga_wire.generated.messages "CoreDefaultDefault"
-- Any generated decoder helper called by another generated decoder.
prove_total_shared minga_wire.generated.decode

end minga_wire
