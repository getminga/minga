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
-- Every hand-written decoder.
audit_total minga_wire.hand
-- The command layer: where a command ends, and the decoder that dispatches on the opcode to every other decoder. `encode_command` is not here: an encoder is proved only for the runs that return (`WireRoundTrip.lean`, which audits its own theorems).
audit_theorems minga_wire.generated.command.command_end.spec minga_wire.generated.command.decode_command.spec
-- Encode then decode, for each of the 26 messages `encode_command` writes.
audit_theorems minga_wire.generated.encode.encode_gui_gutter.wrote
  minga_wire.generated.encode.encode_gui_picker.wrote
  minga_wire.generated.encode.encode_gui_surface_layout.wrote
  minga_wire.generated.encode.encode_gui_act_menu.wrote
  minga_wire.generated.encode.encode_gui_agent_queue.wrote
  minga_wire.generated.encode.encode_gui_completion.wrote
  minga_wire.generated.encode.encode_gui_cursorline.wrote
  minga_wire.generated.encode.encode_gui_diagnostics_drawer.wrote
  minga_wire.generated.encode.encode_gui_edit_timeline.wrote
  minga_wire.generated.encode.encode_gui_extension_overlay.wrote
  minga_wire.generated.encode.encode_gui_extension_panel.wrote
  minga_wire.generated.encode.encode_gui_float_popup.wrote
  minga_wire.generated.encode.encode_gui_focus_owner.wrote
  minga_wire.generated.encode.encode_gui_git_status.wrote
  minga_wire.generated.encode.encode_gui_gutter_sep.wrote
  minga_wire.generated.encode.encode_gui_hover_popup.wrote
  minga_wire.generated.encode.encode_gui_minibuffer.wrote
  minga_wire.generated.encode.encode_gui_notifications.wrote
  minga_wire.generated.encode.encode_gui_output_drawer.wrote
  minga_wire.generated.encode.encode_gui_quickfix_drawer.wrote
  minga_wire.generated.encode.encode_gui_search_state.wrote
  minga_wire.generated.encode.encode_gui_signature_help.wrote
  minga_wire.generated.encode.encode_gui_subagent_peek.wrote
  minga_wire.generated.encode.encode_gui_task_review.wrote
  minga_wire.generated.encode.encode_gui_tasks_drawer.wrote
  minga_wire.generated.encode.encode_gui_which_key.wrote
