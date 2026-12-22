module
import MingaModelProofs.ModelFrame
import MingaModelProofs.ModelAnchor
import MingaModelProofs.ModelRefusal
import MingaModelProofs.ModelSemantics
import MingaModelProofs.ModelAuditTools
open MingaProofs

/-! # What the proofs of `minga-model` rest on

A proof that used `sorry` would rest on `sorryAx`, and one that used `bv_decide` or `native_decide` on a native-evaluation axiom. The commands here fail the build for either. -/

/-! ## The pure rules

`audit_total` fails if a translated function under the namespace has no theorem that it returns, or if that theorem rests on anything but Lean's three standard axioms. So none of these theorems uses an axiom of `Model/FunsExternal.lean` or `Model/TypesExternal.lean`. -/

audit_total minga_model.pure.admission
audit_total minga_model.pure.anchor
audit_total_except minga_model.pure.refusal except any_refused
audit_total minga_model.pure.rows
audit_total minga_model.pure.semantics
audit_total minga_model.pure.seq
audit_total minga_model.pure.text
audit_total minga_model.pure.theme
-- The `Vec` implementations of `Seq` and `LineCounts`.
audit_total minga_model.alloc
-- The two `to_wire` functions `status` calls.
audit_total minga_model.minga_wire
-- What a splice returns, the `Vec<u32>` row store, and the pure refusal specs.
audit_theorems minga_model.pure.seq.splice.spec minga_model.pure.anchor.resolve_anchor.vec_total
  minga_model.alloc.vec.VecU32.Insts.Minga_modelPureAnchorLineCounts.returns
  minga_model.pure.refusal.any_action_refused.iff_exists
  minga_model.pure.refusal.approval_is_refused.of_action
  minga_model.pure.refusal.message_is_refused.of_approval
  minga_model.pure.refusal.transcript_is_refused.iff_exists
  minga_model.pure.refusal.chat_is_refused.of_section
  minga_model.pure.refusal.any_refused_values.iff_exists

/-! ## The functions of `frame.rs` and `model.rs` that return on every input

Their statements mention a frame or a model, which hold `imbl` maps, an `Arc` and a row buffer: types declared in `Model/TypesExternal.lean` with no model. A theorem about a value of such a type holds whatever the type is. No function without a model is involved, and `audit_over_types` fails if one is. -/

audit_over_types minga_model.pure.admission.admit.decides

/-! `Model::publish`, the step `apply_checked` takes after the caller's check, returns on every input (`model.Model.publish.total`, which `audit_total_over_types minga_model.model` below also requires), and the theorems about it hold for every decision and every result of the check. They are about a function that calls nothing without a model, so they rest on the standard axioms and the types alone. -/

audit_over_types minga_model.model.Model.publish.total minga_model.frame.status.reject
  minga_model.frame.RejectedFor.not_applied minga_model.frame.Decision.publish_or_not
  minga_model.model.Model.publish.check_refused minga_model.model.Model.publish.refusal_changes_nothing
  minga_model.model.Model.publish.published minga_model.model.Model.publish.not_published
  minga_model.model.Model.publish.check_ignored minga_model.model.Model.publish.not_published_not_applied
  minga_model.model.Model.publish.applied_only_when_published
  minga_model.model.Model.publish.unchanged_unless_applied

/-! Every translated function of `frame.rs` and `model.rs` needs such a theorem, so a helper added to either without one fails the build. The functions named here are the exceptions: each calls staging, finishing, the conversation or `imbl`, which have no model, so it cannot be shown to return (`stage_all_loop` is the loop of `stage_all`, which Aeneas writes as a function of its own). `model.Model.apply.spec` exists, but it is about the runs that return, so `apply` is named too, and so is `apply_checked`, which `apply` is a call of. The command checks the reason: it fails for a named function whose definition rests on no function without a model. -/

audit_total_over_types minga_model.frame except Candidate.stage_all_loop Candidate.stage_all Candidate.build
  Candidate.starting Candidate.new validate
audit_total_over_types minga_model.model except Model.apply_checked Model.apply

/-! ## The frame rules

The theorems about `validate`, `Model::apply` and `Model::apply_checked` are about functions that call `Candidate::stage`, `Candidate::finish`, the agent conversation and `imbl`, which are declared in `Model/FunsExternal.lean` and `Model/TypesExternal.lean` with no stated property. A statement that mentions such a function rests on its declaration, so these theorems are allowed those declarations, and nothing else beyond the three standard axioms. `audit_over_externals` prints the ones they rest on. -/

audit_over_externals minga_model.frame.validate.older_generation minga_model.frame.validate.refused
  minga_model.frame.validate.refused_conversation
  minga_model.pure.refusal.any_refused.of_commands
  minga_model.pure.refusal.any_refused.of_refused_command
  minga_model.model.Model.apply.spec minga_model.model.Model.apply.unchanged_unless_applied
  minga_model.model.Model.apply.applied_only_when_published minga_model.model.Model.apply.refused
  minga_model.model.Model.apply.refused_conversation
  minga_model.model.Model.apply.refused_conversation_command
  minga_model.model.Model.apply.refused_approval_action
  minga_model.model.Model.apply.older_generation minga_model.model.Model.apply.repeated_frame_seq
  minga_model.model.Model.apply.wrong_base minga_model.frame.Candidate.new.keyframe_ignores_windows
  minga_model.frame.validate.keyframe_ignores_windows minga_model.model.Model.apply.keyframe_ignores_windows
  minga_model.model.Model.apply_checked.spec minga_model.model.Model.apply_checked.check_refused
  minga_model.model.Model.apply_checked.published
  minga_model.model.Model.apply_checked.of_apply minga_model.model.Model.apply_checked.unchanged_unless_applied
  minga_model.model.Model.apply_checked.applied_only_when_published
  minga_model.model.Model.apply_checked.refused minga_model.model.Model.apply_checked.older_generation
  minga_model.model.Model.apply_checked.repeated_frame_seq minga_model.model.Model.apply_checked.wrong_base
