module
prelude
public import Trusted.MirSemantics

@[expose] public section

namespace Spec

open Trusted.MirAst Trusted.MirSemantics

/-- A `u32` argument or result. -/
def u32 (bits : BitVec 128) : Val := .scalar ⟨.i32, false, bits⟩

/-- `status_is_current(generation, awaiting_frame_seq, status_generation, status_frame_seq)`
returns `true` exactly when the status carries the current generation and the awaited frame
sequence, for every valid argument list. It always returns (no panic, no undefined behavior, no
divergence), and that is its only outcome. -/
def statusIsCurrentSpec (program : Program) : Prop :=
  ∃ body, program.bodies = [body] ∧
    ∀ gen seq sgen sseq : BitVec 128,
      truncateBits .i32 gen = gen → truncateBits .i32 seq = seq →
      truncateBits .i32 sgen = sgen → truncateBits .i32 sseq = sseq →
      let call : Query := { args := [u32 gen, u32 seq, u32 sgen, u32 sseq] }
      let expected : TerminalOut :=
        .returned ⟨.bool (decodeScalar ⟨.i32, false, sgen⟩ == decodeScalar ⟨.i32, false, gen⟩ &&
          decodeScalar ⟨.i32, false, sseq⟩ == decodeScalar ⟨.i32, false, seq⟩), ⟨[]⟩⟩
      SatisfiesPost (entryProgForBody program 0) call (fun out => out = expected) ∧
        ¬ Diverges (entryProgForBody program 0) call ∧
        Behavior (entryProgForBody program 0) call expected

noncomputable def specs : Specs :=
  { safety := fun _ _ => True
    property := statusIsCurrentSpec }

end Spec

end
