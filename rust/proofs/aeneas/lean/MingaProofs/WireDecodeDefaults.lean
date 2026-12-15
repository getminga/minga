module
public import MingaProofs.WireDecodeEnums
@[expose] public section
open Aeneas Aeneas.Std Result MingaProofs

set_option linter.unusedTactic false

namespace minga_wire

-- The derived `Default` impls the decoders start their messages from.
prove_total minga_wire.generated.messages "CoreDefaultDefault"

end minga_wire
