module
import MingaProofs.Frame
import MingaProofs.Splice
import MingaProofs.WireCommand
import MingaProofs.WireWriters
import MingaProofs.WireRoundTrip

/-! The headline theorems and the axioms they rest on. A proof that used `sorry` would list
`sorryAx`, and one that used `bv_decide` or `native_decide` would list a native-evaluation axiom;
either changes the message and fails the build. -/

/--
info: 'minga_proof_trial.frame.decode_begin_frame.never_panics' depends on axioms: [propext, Classical.choice, Quot.sound]
-/
#guard_msgs in
#print axioms minga_proof_trial.frame.decode_begin_frame.never_panics

/--
info: 'minga_proof_trial.frame.begin_frame_roundtrip' depends on axioms: [propext, Classical.choice, Quot.sound]
-/
#guard_msgs in
#print axioms minga_proof_trial.frame.begin_frame_roundtrip

/--
info: 'minga_proof_trial.splice.splice_rows.spec' depends on axioms: [propext, Classical.choice, Quot.sound]
-/
#guard_msgs in
#print axioms minga_proof_trial.splice.splice_rows.spec

/-! The wire crate. `audit_total` fails if a translated function under the namespace has no theorem, or if its theorem rests on anything but the three standard axioms: a `sorry`, a native-code decision procedure, or an untranslated function of the crate (the axioms in `Wire/FunsExternal.lean`). -/

open MingaProofs

-- The byte readers and writers of `codec.rs`.
audit_total minga_wire.codec
-- Packet and command framing.
audit_total minga_wire.framing
-- The closed enums, the opcode tables and every generated decoder.
audit_total minga_wire.generated.enums
audit_total minga_wire.generated.opcodes
audit_total minga_wire.generated.decode
-- Every translated hand-written decoder, whether or not command dispatch still calls it.
audit_total minga_wire.hand
-- The command layer: where a command ends, and the decoder that dispatches on the opcode to every other decoder.
audit_theorems minga_wire.generated.command.command_end.spec minga_wire.generated.command.decode_command.spec
-- The imported `WireRoundTrip` discovers the generated encoders to audit from the translation.
-- A live command encoder cannot escape by losing its `wrote` theorem or its decoder.
