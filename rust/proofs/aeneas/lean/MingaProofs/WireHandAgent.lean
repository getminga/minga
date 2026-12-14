module
public import MingaProofs.WireHandAgent1
public import MingaProofs.WireHandAgent2
@[expose] public section
open Aeneas Aeneas.Std Result MingaProofs

set_option linter.unusedTactic false

namespace minga_wire

prove_total minga_wire.hand.gui_agent_transcript
prove_total minga_wire.hand.gui_subagent_peek_transcript

end minga_wire
