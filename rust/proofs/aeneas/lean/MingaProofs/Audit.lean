module
import MingaProofs.Frame
import MingaProofs.Splice
import MingaProofs.WireDecode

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

-- The byte readers of `codec.rs`.
audit_total minga_wire.codec.Cursor
-- Packet framing.
audit_theorems minga_wire.framing.next_packet.spec minga_wire.framing.split_packets.spec
  minga_wire.framing.next_section.spec
-- The closed enums and every generated decoder.
audit_total minga_wire.generated.enums
audit_total minga_wire.generated.decode
