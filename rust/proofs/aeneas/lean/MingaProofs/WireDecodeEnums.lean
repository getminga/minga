module
public import MingaProofs.WireFraming
@[expose] public section
open Aeneas Aeneas.Std Result MingaProofs

set_option linter.unusedTactic false

namespace minga_wire

-- The closed enums: `from_wire`, `to_wire` and their derived impls.
prove_total minga_wire.generated.enums

end minga_wire
