module
public import MingaProofs.WireFraming
@[expose] public section
open Aeneas Aeneas.Std Result MingaProofs

set_option linter.unusedTactic false

namespace minga_wire

/-! # Every generated decoder returns a value on every input

`prove_total` (in `Total.lean`) states `f.total` for each translated function and proves it from the theorems of the functions it calls, down to the byte primitives in `WireCodec.lean`. Nothing is listed by hand, so a decoder a schema change adds is proved on the next run, or the run fails naming it. `Audit.lean` checks that no function was skipped.

A decoder's theorem has no precondition: it covers every cursor, including one whose `pos` is past the end of its bytes. -/

-- The closed enums: `from_wire`, `to_wire` and their derived impls.
prove_total minga_wire.generated.enums
-- The derived `Default` impls the decoders start their messages from.
prove_total minga_wire.generated.messages "CoreDefaultDefault"
-- The structure, section and opcode-body decoders, and the counted array loops under them.
prove_total minga_wire.generated.decode

end minga_wire
