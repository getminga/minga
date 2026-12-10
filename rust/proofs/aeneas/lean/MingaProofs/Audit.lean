module
import MingaProofs.Frame
import MingaProofs.Splice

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
