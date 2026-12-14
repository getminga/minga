module
public import MingaModelProofs.ModelRefusal
@[expose] public section
open Aeneas Aeneas.Std Result

namespace minga_model

/-! # The frame rules of `minga-model`

These theorems are about `Model::apply`, `Model::apply_checked` and `Model::publish` (`model.rs`), `frame::validate` and `frame::status` (`frame.rs`) and `pure::admission::admit`. `apply_checked` is the path the Linux app uses, with a check of its own; `apply` is `apply_checked` with a check that accepts every frame; and `publish` is the step both take after the check, the one place the committed model changes. `Candidate::stage` and `Candidate::finish`, the agent conversation's `Staged::new`, `Staged::finish` and `refusal_commands`, and the `imbl` and `Arc` functions the committed model is cloned with, are axioms with no stated property (`Model/FunsExternal.lean`), so every theorem here holds whatever they return. Where a theorem is about a run that reaches one of them, it is about the runs that return: it starts from `Model.apply m f = ok (status, m')`, or the same for `apply_checked`. A frame from an older generation reaches none of them, and for it the theorem says outright what `apply` returns; and a frame whose conversation carries a refused value returns without reaching `Candidate`, `stage`, `finish` or `imbl`. -/

/-- What the admission rule asks of a frame against the committed frame's identity (`None` before the first frame): its transaction ended in a `commit_frame` for its own `frame_seq`; it is not from an older generation; its `frame_seq` is above the committed one; and it is a keyframe (`base_frame_seq` 0) or a delta on the committed frame. -/
def frame.Frame.Admissible (f : frame.Frame) (committed : Option pure.admission.Identity) : Prop :=
  (∃ commit, f.end = .Commit commit ∧ commit.frame_seq = f.begin.frame_seq) ∧
  match committed with
  | none => f.begin.base_frame_seq.val = 0
  | some identity =>
      identity.generation.val ≤ f.begin.generation.val ∧
      identity.frame_seq.val < f.begin.frame_seq.val ∧
      (f.begin.base_frame_seq.val = 0 ∨ f.begin.base_frame_seq = identity.frame_seq)

/-- A status that is not `frame_applied`: no status, a rejection or a reference miss. -/
def frame.NotApplied (status : Option frame.Status) : Prop :=
  ∀ applied, status ≠ some (.Applied applied)

/-- **The admission rule.** For the frame and the committed identity `validate` passes it, `admit` returns a value. It stages the frame, as a keyframe or as a delta, exactly when the frame is admissible, and a staged frame is a keyframe exactly when its `base_frame_seq` is 0. A frame from an older generation is dropped. -/
theorem pure.admission.admit.decides (f : frame.Frame) (committed : Option pure.admission.Identity) :
    ∃ e a, frame.FrameEnd.ending f.end = ok e ∧
      pure.admission.admit committed f.begin.generation f.begin.frame_seq f.begin.base_frame_seq e = ok a ∧
      (a = .Keyframe ↔ f.Admissible committed ∧ f.begin.base_frame_seq.val = 0) ∧
      (a = .Delta ↔ f.Admissible committed ∧ f.begin.base_frame_seq.val ≠ 0) ∧
      ((∃ identity, committed = some identity ∧ f.begin.generation.val < identity.generation.val) → a = .Drop) := by
  unfold frame.FrameEnd.ending pure.admission.admit pure.admission.is_older pure.admission.rejection
    pure.admission.sequence_rejection frame.Frame.Admissible
  rcases f with ⟨begin, commands, e⟩
  cases e <;> cases committed <;> simp
  all_goals (split_ifs <;> simp_all)
  all_goals scalar_tac

/-- Whether an admission is `Drop`. -/
def pure.admission.Admission.isDrop : pure.admission.Admission → Bool
  | .Drop => true
  | _ => false

/-- `admission != Admission::Drop`, as `validate` asks it. -/
theorem pure.admission.Admission.ne_drop (a : pure.admission.Admission) :
    core.cmp.PartialEq.ne.trait_default pure.admission.Admission.Insts.CoreCmpPartialEqAdmission a .Drop =
      ok (!a.isDrop) := by
  have heq : pure.admission.Admission.Insts.CoreCmpPartialEqAdmission.eq a .Drop ⦃ b => b ↔ a = .Drop ⦄ := by
    cases a <;> simp [pure.admission.Admission.Insts.CoreCmpPartialEqAdmission.eq, read_discriminant]
  obtain ⟨b, hb, hne⟩ := eq_ok_of_spec
    (core.cmp.PartialEq.ne.trait_default.spec pure.admission.Admission.Insts.CoreCmpPartialEqAdmission a .Drop heq)
  rw [hb]
  cases a <;> cases b <;> simp_all [pure.admission.Admission.isDrop]

/-- **A frame from an older generation is dropped.** `validate` returns `Drop` for it, without a call to anything outside the admission rule. -/
theorem frame.validate.older_generation (committed : model.Committed) (f : frame.Frame)
    (identity : pure.admission.Identity) (hid : committed.identity = some identity)
    (h : f.begin.generation.val < identity.generation.val) :
    frame.validate committed f = ok .Drop := by
  obtain ⟨e, a, he, ha, -, -, hold⟩ := pure.admission.admit.decides f committed.identity
  obtain rfl := hold ⟨identity, hid, h⟩
  unfold frame.validate
  rw [he, bind_ok, ha, bind_ok, pure.admission.Admission.ne_drop, bind_ok]
  simp [pure.admission.Admission.isDrop]

/-- **What `validate` decides for a frame the admission rule refuses.** Whenever it returns, it returns `Drop` or a rejection, never a model to publish. -/
theorem frame.validate.refused (committed : model.Committed) (f : frame.Frame) (d : frame.Decision)
    (h : ¬ f.Admissible committed.identity) (hv : frame.validate committed f = ok d) :
    d = .Drop ∨ ∃ reason, d = .Reject reason := by
  obtain ⟨e, a, he, ha, hk, hd, -⟩ := pure.admission.admit.decides f committed.identity
  unfold frame.validate at hv
  rw [he, bind_ok, ha, bind_ok, pure.admission.Admission.ne_drop, bind_ok] at hv
  cases a with
  | Drop =>
    simp [pure.admission.Admission.isDrop] at hv
    exact .inl hv.symm
  | Reject reason =>
    simp only [pure.admission.Admission.isDrop, Bool.not_false, ↓reduceIte] at hv
    obtain ⟨b, -, hv⟩ := bind_eq_ok hv
    cases b <;> simp at hv <;> exact .inr ⟨_, hv.symm⟩
  | Keyframe => exact absurd (hk.mp rfl).1 h
  | Delta => exact absurd (hd.mp rfl).1 h

/-- `status` returns a value for every decision, and the status is `frame_applied` exactly when the decision is to publish. A dropped frame has no status. -/
theorem frame.status.spec (f : frame.Frame) (last_applied : U32) (d : frame.Decision) :
    ∃ s, frame.status f last_applied d = ok s ∧
      ((∃ applied, s = some (.Applied applied)) ↔ ∃ next, d = .Publish next) ∧
      (d = .Drop → s = none) ∧
      (∀ applied, s = some (.Applied applied) →
        applied.generation = f.begin.generation ∧ applied.frame_seq = f.begin.frame_seq) := by
  unfold frame.status
  cases d with
  | Drop => simp
  | Reject reason =>
    unfold minga_wire.generated.enums.FrameRejectionReason.to_wire
      minga_wire.generated.enums.FrameRejectionDisposition.to_wire
    cases reason <;> simp
  | RefMiss window_id => simp
  | Publish next => simp

/-- `last_applied_frame_seq` returns a value. -/
theorem model.Committed.last_applied_frame_seq.spec (c : model.Committed) :
    ∃ n, model.Committed.last_applied_frame_seq c = ok n := by
  unfold model.Committed.last_applied_frame_seq
  cases c.identity <;> simp

/-- The model `apply` leaves for a decision: the published one, or the one it was given. -/
def model.Model.after (m : model.Model) : frame.Decision → model.Model
  | .Publish next => { committed := next }
  | _ => m

/-- **`apply` without its extra check.** `Model::apply` is `apply_checked` with a check that accepts every frame. So once `validate` has returned a decision, `apply` returns the status of that decision and publishes exactly when the decision is to publish. -/
theorem model.Model.apply.of_validate (m : model.Model) (f : frame.Frame) (n : U32) (d : frame.Decision)
    (s : Option frame.Status) (hn : model.Committed.last_applied_frame_seq m.committed = ok n)
    (hv : frame.validate m.committed f = ok d) (hs : frame.status f n d = ok s) :
    model.Model.apply m f = ok (s, m.after d) := by
  unfold model.Model.apply model.Model.apply_checked
  rw [hn, bind_ok, hv, bind_ok]
  cases d <;>
    simp [hs, model.Model.publish, model.Model.after,
      model.Model.apply.closure.Insts.CoreOpsFunctionFnOncePairShared3CommittedShared4FrameResultTupleFrameRejectionReason.call_once]

/-- When `apply` returns, `validate` returned a decision. -/
theorem model.Model.apply.validated (m : model.Model) (f : frame.Frame) (r : Option frame.Status × model.Model)
    (h : model.Model.apply m f = ok r) : ∃ d, frame.validate m.committed f = ok d := by
  obtain ⟨n, hn⟩ := model.Committed.last_applied_frame_seq.spec m.committed
  unfold model.Model.apply model.Model.apply_checked at h
  obtain ⟨x, hx, -⟩ := bind_eq_ok h
  rw [hn, bind_ok] at hx
  obtain ⟨d, hv, -⟩ := bind_eq_ok hx
  exact ⟨d, hv⟩

/-- **`apply` in terms of `validate`.** Whenever `apply` returns, `validate` returned a decision; the status is `frame_applied` exactly when that decision was to publish; and the model `apply` leaves is the published one in that case and the one it was given in every other. -/
theorem model.Model.apply.spec (m m' : model.Model) (f : frame.Frame) (s : Option frame.Status)
    (h : model.Model.apply m f = ok (s, m')) :
    ∃ d, frame.validate m.committed f = ok d ∧
      ((∃ applied, s = some (.Applied applied)) ↔ ∃ next, d = .Publish next) ∧
      (∀ next, d = .Publish next → m' = { committed := next }) ∧
      ((∀ next, d ≠ .Publish next) → m' = m) := by
  obtain ⟨n, hn⟩ := model.Committed.last_applied_frame_seq.spec m.committed
  obtain ⟨d, hv⟩ := model.Model.apply.validated m f _ h
  obtain ⟨s0, hs0, happlied, -, -⟩ := frame.status.spec f n d
  rw [model.Model.apply.of_validate m f n d s0 hn hv hs0, Result.ok.injEq, Prod.mk.injEq] at h
  obtain ⟨rfl, rfl⟩ := h
  refine ⟨d, hv, happlied, ?_⟩
  cases d <;> simp [model.Model.after]

/-- **A frame that is not applied changes nothing.** Whenever `apply` returns a status other than `frame_applied` (no status, a rejection or a reference miss), the model it returns is equal to the one it was given. This covers a frame that fails any check of `validate`, in `admit`, in staging or in `finish`. -/
theorem model.Model.apply.unchanged_unless_applied (m m' : model.Model) (f : frame.Frame)
    (s : Option frame.Status) (h : model.Model.apply m f = ok (s, m')) (hs : frame.NotApplied s) :
    m' = m := by
  obtain ⟨d, -, happlied, -, hkeep⟩ := model.Model.apply.spec m m' f s h
  apply hkeep
  intro next hd
  obtain ⟨applied, ha⟩ := happlied.mpr ⟨next, hd⟩
  exact hs applied ha

/-- **`frame_applied` is sent only for a published model.** Whenever `apply` returns `frame_applied`, `validate` decided to publish a model, that model is the one `apply` returns, the status names the frame, and the frame was admissible. -/
theorem model.Model.apply.applied_only_when_published (m m' : model.Model) (f : frame.Frame)
    (applied : minga_wire.outbound.frame.FrameApplied)
    (h : model.Model.apply m f = ok (some (.Applied applied), m')) :
    (∃ next, frame.validate m.committed f = ok (.Publish next) ∧ m' = { committed := next }) ∧
      applied.generation = f.begin.generation ∧ applied.frame_seq = f.begin.frame_seq ∧
      f.Admissible m.committed.identity := by
  obtain ⟨d, hv, happlied, hpub, -⟩ := model.Model.apply.spec m m' f _ h
  obtain ⟨next, rfl⟩ := happlied.mp ⟨applied, rfl⟩
  refine ⟨⟨next, hv, hpub next rfl⟩, ?_⟩
  have hadm : f.Admissible m.committed.identity := by
    by_contra hn
    rcases frame.validate.refused m.committed f _ hn hv with hd' | ⟨_, hd'⟩ <;> cases hd'
  obtain ⟨n, hn⟩ := model.Committed.last_applied_frame_seq.spec m.committed
  obtain ⟨s0, hs0, -, -, hnames⟩ := frame.status.spec f n (.Publish next)
  rw [model.Model.apply.of_validate m f n _ s0 hn hv hs0, Result.ok.injEq, Prod.mk.injEq] at h
  have hs : s0 = some (.Applied applied) := h.1
  exact ⟨(hnames applied hs).1, (hnames applied hs).2, hadm⟩

/-- **A frame the admission rule refuses is never applied.** Whenever `apply` returns for a frame that is not admissible, the model it returns is the one it was given and the status is not `frame_applied`. -/
theorem model.Model.apply.refused (m m' : model.Model) (f : frame.Frame) (s : Option frame.Status)
    (hn : ¬ f.Admissible m.committed.identity) (h : model.Model.apply m f = ok (s, m')) :
    m' = m ∧ frame.NotApplied s := by
  obtain ⟨d, hv, happlied, -, hkeep⟩ := model.Model.apply.spec m m' f s h
  have hnot : ∀ next, d ≠ .Publish next := by
    rintro next rfl
    rcases frame.validate.refused m.committed f _ hn hv with hd | ⟨_, hd⟩ <;> cases hd
  refine ⟨hkeep hnot, fun applied ha => ?_⟩
  obtain ⟨next, hnext⟩ := happlied.mp ⟨applied, ha⟩
  exact hnot next hnext

/-- **A frame from an older generation is never applied, and gets no status.** For every model and every such frame, `apply` returns the model it was given and no status. Nothing here depends on `stage`, `finish`, `imbl` or the conversation rules: such a frame never reaches them. -/
theorem model.Model.apply.older_generation (m : model.Model) (f : frame.Frame)
    (identity : pure.admission.Identity) (hid : m.committed.identity = some identity)
    (h : f.begin.generation.val < identity.generation.val) :
    model.Model.apply m f = ok (none, m) := by
  have hv := frame.validate.older_generation m.committed f identity hid h
  obtain ⟨n, hn⟩ := model.Committed.last_applied_frame_seq.spec m.committed
  obtain ⟨s, hs, -, hnone, -⟩ := frame.status.spec f n .Drop
  rw [model.Model.apply.of_validate m f n _ s hn hv hs, hnone rfl]
  rfl

/-- **A repeated `frame_seq` is never applied.** Whenever `apply` returns for a frame whose `frame_seq` is not above the committed one, it returns the model it was given and a status other than `frame_applied`. -/
theorem model.Model.apply.repeated_frame_seq (m m' : model.Model) (f : frame.Frame) (s : Option frame.Status)
    (identity : pure.admission.Identity) (hid : m.committed.identity = some identity)
    (hseq : f.begin.frame_seq.val ≤ identity.frame_seq.val) (h : model.Model.apply m f = ok (s, m')) :
    m' = m ∧ frame.NotApplied s := by
  refine model.Model.apply.refused m m' f s ?_ h
  simp only [frame.Frame.Admissible, hid]
  omega

/-- **A delta on the wrong base is never applied.** Whenever `apply` returns for a frame with a `base_frame_seq` other than 0 that is not the committed `frame_seq`, or that arrives before any frame is committed, it returns the model it was given and a status other than `frame_applied`. -/
theorem model.Model.apply.wrong_base (m m' : model.Model) (f : frame.Frame) (s : Option frame.Status)
    (hdelta : f.begin.base_frame_seq.val ≠ 0)
    (hbase : ∀ identity, m.committed.identity = some identity → f.begin.base_frame_seq ≠ identity.frame_seq)
    (h : model.Model.apply m f = ok (s, m')) :
    m' = m ∧ frame.NotApplied s := by
  refine model.Model.apply.refused m m' f s ?_ h
  unfold frame.Frame.Admissible
  cases hid : m.committed.identity with
  | none => simp [hdelta]
  | some identity =>
    have := hbase identity hid
    simp [hdelta, this]

/-- **A frame whose conversation carries a value `any_refused` refuses is rejected.** Whenever `any_refused` returns `true` for a frame not from an older generation, `validate` rejects it with `decode_failure` without reaching `Candidate`, `stage` or `finish`. -/
theorem frame.validate.refused_conversation (committed : model.Committed) (f : frame.Frame)
    (hnotold : ∀ identity, committed.identity = some identity → identity.generation.val ≤ f.begin.generation.val)
    (href : pure.refusal.any_refused f.commands = ok true) :
    frame.validate committed f = ok (.Reject .DecodeFailure) := by
  obtain ⟨e, a, he, ha, -, -, hold⟩ := pure.admission.admit.decides f committed.identity
  have hne_drop : a ≠ .Drop := by
    rintro rfl
    unfold pure.admission.admit pure.admission.is_older at ha
    cases hid : committed.identity with
    | none =>
      simp only [hid, bind_ok] at ha
      obtain ⟨r, -, ha⟩ := bind_eq_ok ha
      cases r <;> simp at ha
      split_ifs at ha <;> simp at ha
    | some identity =>
      have hge := hnotold identity hid
      have hnotlt : ¬ f.begin.generation < identity.generation := by scalar_tac
      simp only [hid, hnotlt, decide_false, bind_ok, Bool.false_eq_true, ↓reduceIte] at ha
      obtain ⟨r, -, ha⟩ := bind_eq_ok ha
      cases r <;> simp at ha
      split_ifs at ha <;> simp at ha
  have hnot : a.isDrop = false := by
    cases a with
    | Drop => exact absurd rfl hne_drop
    | _ => rfl
  unfold frame.validate
  rw [he, bind_ok, ha, bind_ok, pure.admission.Admission.ne_drop, bind_ok, hnot]
  simp only [Bool.not_false, ↓reduceIte, href, bind_ok]

/-- **A frame whose conversation carries a value `any_refused` refuses is never applied.** For every model and every such frame, `apply` returns a status other than `frame_applied` (no status for an older generation, `decode_failure` otherwise) and returns a model equal to the one passed in, with no condition on `apply` returning. -/
theorem model.Model.apply.refused_conversation (m : model.Model) (f : frame.Frame)
    (href : pure.refusal.any_refused f.commands = ok true) :
    ∃ s, model.Model.apply m f = ok (s, m) ∧ frame.NotApplied s ∧
      ((∀ identity, m.committed.identity = some identity → identity.generation.val ≤ f.begin.generation.val) →
        ∃ n, model.Committed.last_applied_frame_seq m.committed = ok n ∧
          frame.status f n (.Reject .DecodeFailure) = ok s) := by
  by_cases hold : ∃ identity, m.committed.identity = some identity ∧ f.begin.generation.val < identity.generation.val
  · obtain ⟨identity, hid, hlt⟩ := hold
    refine ⟨none, model.Model.apply.older_generation m f identity hid hlt, (fun _ h => nomatch h), ?_⟩
    intro hnotold
    exact absurd hlt (Nat.not_lt.mpr (hnotold identity hid))
  · have hnotold : ∀ identity, m.committed.identity = some identity →
        identity.generation.val ≤ f.begin.generation.val := by
      intro identity hid
      by_contra hlt
      exact hold ⟨identity, hid, Nat.lt_of_not_le hlt⟩
    have hv := frame.validate.refused_conversation m.committed f hnotold href
    obtain ⟨n, hn⟩ := model.Committed.last_applied_frame_seq.spec m.committed
    obtain ⟨s, hs, happlied, -, -⟩ := frame.status.spec f n (.Reject .DecodeFailure)
    refine ⟨s, ?_, (fun applied ha => ?_), (fun _ => ⟨n, hn, hs⟩)⟩
    · rw [model.Model.apply.of_validate m f n _ s hn hv hs]
      rfl
    · obtain ⟨next, hnext⟩ := happlied.mp ⟨applied, ha⟩
      cases hnext

/-- **A frame whose extracted conversation commands carry a value `is_refused` refuses is rejected and returns a model equal to the one passed in.** -/
theorem model.Model.apply.refused_conversation_command (m : model.Model) (f : frame.Frame)
    (cmds : alloc.vec.Vec pure.refusal.ConversationCommand)
    (hc : conversation.refusal_commands f.commands = ok cmds)
    (c : pure.refusal.ConversationCommand) (hmem : c ∈ cmds.val)
    (href : pure.refusal.is_refused c = ok true) :
    ∃ s, model.Model.apply m f = ok (s, m) ∧ frame.NotApplied s := by
  have hany := pure.refusal.any_refused.of_refused_command f.commands cmds hc c hmem href
  obtain ⟨s, ha, hna, -⟩ := model.Model.apply.refused_conversation m f hany
  exact ⟨s, ha, hna⟩

/-- **A frame whose conversation carries an approval action with an empty key or unknown decision is rejected and returns a model equal to the one passed in.** -/
theorem model.Model.apply.refused_approval_action (m : model.Model) (f : frame.Frame)
    (cmds : alloc.vec.Vec pure.refusal.ConversationCommand)
    (hc : conversation.refusal_commands f.commands = ok cmds)
    (entries : alloc.vec.Vec pure.refusal.TranscriptEntry)
    (hcmd : pure.refusal.ConversationCommand.Transcript entries ∈ cmds.val)
    (entry : pure.refusal.TranscriptEntry) (hentry : entry ∈ entries.val)
    (t s r : Bool) (actions : alloc.vec.Vec pure.refusal.ApprovalActionValues)
    (hpay : entry.payload = .Approval t s r actions)
    (act : pure.refusal.ApprovalActionValues) (hact : act ∈ actions.val)
    (hbad : act.key_empty = true ∨ act.decision_is_unknown = true) :
    ∃ st, model.Model.apply m f = ok (st, m) ∧ frame.NotApplied st := by
  have hmsg := pure.refusal.message_is_refused.of_approval entry t s r actions hpay act hact hbad
  have htr : pure.refusal.is_refused (.Transcript entries) = ok true := by
    unfold pure.refusal.is_refused
    exact (pure.refusal.transcript_is_refused.iff_exists (alloc.vec.Vec.deref entries)).mpr
      ⟨entry, by simpa [alloc.vec.Vec.deref] using hentry, hmsg⟩
  exact model.Model.apply.refused_conversation_command m f cmds hc (.Transcript entries) hcmd htr

/-! ## A keyframe starts from no windows -/

/-- Two committed models that differ at most in their windows clone to models that differ at most in their windows. -/
theorem model.Committed.clone_agree (c1 c2 s1 s2 : model.Committed)
    (hid : c1.identity = c2.identity) (hth : c1.theme = c2.theme) (hf : c1.fonts = c2.fonts)
    (hc : c1.conversation = c2.conversation)
    (h1 : model.Committed.Insts.CoreCloneClone.clone c1 = ok s1)
    (h2 : model.Committed.Insts.CoreCloneClone.clone c2 = ok s2) :
    s1.identity = s2.identity ∧ s1.theme = s2.theme ∧ s1.fonts = s2.fonts ∧
      s1.conversation = s2.conversation := by
  unfold model.Committed.Insts.CoreCloneClone.clone at h1 h2
  rw [hid, hth, hf, hc] at h1
  obtain ⟨o1, ho1, h1⟩ := bind_eq_ok h1
  obtain ⟨t1, ht1, h1⟩ := bind_eq_ok h1
  obtain ⟨f1, hf1, h1⟩ := bind_eq_ok h1
  obtain ⟨w1, -, h1⟩ := bind_eq_ok h1
  obtain ⟨a1, ha1, h1⟩ := bind_eq_ok h1
  rw [ho1, bind_ok, ht1, bind_ok, hf1, bind_ok] at h2
  obtain ⟨w2, -, h2⟩ := bind_eq_ok h2
  rw [ha1, bind_ok] at h2
  rw [Result.ok.injEq] at h1 h2
  subst h1 h2
  exact ⟨rfl, rfl, rfl, rfl⟩

/-- **A keyframe's candidate does not depend on the windows held before it.** `Candidate::new` for a keyframe returns the same candidate for two committed models that differ at most in their windows. -/
theorem frame.Candidate.new.keyframe_ignores_windows (c1 c2 : model.Committed) (k1 k2 : frame.Candidate)
    (hid : c1.identity = c2.identity) (hth : c1.theme = c2.theme) (hf : c1.fonts = c2.fonts)
    (hc : c1.conversation = c2.conversation)
    (h1 : frame.Candidate.new c1 true = ok k1) (h2 : frame.Candidate.new c2 true = ok k2) :
    k1 = k2 := by
  unfold frame.Candidate.new at h1 h2
  simp only [ite_true] at h1 h2
  obtain ⟨s1, hc1, h1⟩ := bind_eq_ok h1
  obtain ⟨s2, hc2, h2⟩ := bind_eq_ok h2
  obtain ⟨hi, ht, hfo, hco⟩ := model.Committed.clone_agree c1 c2 s1 s2 hid hth hf hc hc1 hc2
  obtain ⟨g, hg, h1⟩ := bind_eq_ok h1
  rw [hg, bind_ok] at h2
  have hs : ({ s1 with windows := g } : model.Committed) = { s2 with windows := g } := by
    cases s1
    cases s2
    simp_all
  rw [hs, h2, Result.ok.injEq] at h1
  exact h1.symm

/-- **Retained windows cannot affect a keyframe.** Take a keyframe (`base_frame_seq` 0) and two committed models that differ at most in the windows they hold: the same frame identity, theme, fonts and agent conversation. Whenever `validate` returns for both, it makes the same decision: the same rejection, or the same model to publish. -/
theorem frame.validate.keyframe_ignores_windows (c1 c2 : model.Committed) (f : frame.Frame)
    (d1 d2 : frame.Decision) (hkey : f.begin.base_frame_seq.val = 0)
    (hid : c1.identity = c2.identity) (hth : c1.theme = c2.theme) (hf : c1.fonts = c2.fonts)
    (hc : c1.conversation = c2.conversation)
    (h1 : frame.validate c1 f = ok d1) (h2 : frame.validate c2 f = ok d2) :
    d1 = d2 := by
  obtain ⟨e, a, he, ha, -, hd, -⟩ := pure.admission.admit.decides f c2.identity
  unfold frame.validate at h1 h2
  rw [hid] at h1
  rw [he, bind_ok, ha, bind_ok, pure.admission.Admission.ne_drop, bind_ok] at h1 h2
  cases a with
  | Delta => exact absurd hkey (hd.mp rfl).2
  | Drop =>
    simp [pure.admission.Admission.isDrop] at h1 h2
    rw [← h1, ← h2]
  | Reject reason =>
    simp only [pure.admission.Admission.isDrop, Bool.not_false, ↓reduceIte] at h1 h2
    rw [h1, Result.ok.injEq] at h2
    exact h2
  | Keyframe =>
    simp only [pure.admission.Admission.isDrop, Bool.not_false, ↓reduceIte] at h1 h2
    obtain ⟨b, hb, h1⟩ := bind_eq_ok h1
    rw [hb, bind_ok] at h2
    cases b with
    | true =>
      simp at h1 h2
      rw [← h1, ← h2]
    | false =>
      simp only [Bool.false_eq_true, ↓reduceIte] at h1 h2
      obtain ⟨k1, hk1, h1⟩ := bind_eq_ok h1
      obtain ⟨k2, hk2, h2⟩ := bind_eq_ok h2
      have hk := frame.Candidate.new.keyframe_ignores_windows c1 c2 k1 k2 hid hth hf hc hk1 hk2
      subst hk
      rw [h1, Result.ok.injEq] at h2
      exact h2

/-- **The windows retained before a keyframe cannot affect its result.** Two prior states with the same frame identity, fonts, theme and agent conversation give the same status and the same model after the same keyframe: whenever both calls return, they return the same status, and when that status is `frame_applied` they return the same model. With any other status each model is the one it was (`unchanged_unless_applied`). Fonts and the conversation are kept across a keyframe on purpose. The theme is replaced by the keyframe's own `gui_theme` inside staging, which is not translated, so it is a hypothesis here. -/
theorem model.Model.apply.keyframe_ignores_windows (m1 m2 m1' m2' : model.Model) (f : frame.Frame)
    (s1 s2 : Option frame.Status) (hkey : f.begin.base_frame_seq.val = 0)
    (hid : m1.committed.identity = m2.committed.identity) (hth : m1.committed.theme = m2.committed.theme)
    (hf : m1.committed.fonts = m2.committed.fonts)
    (hc : m1.committed.conversation = m2.committed.conversation)
    (h1 : model.Model.apply m1 f = ok (s1, m1')) (h2 : model.Model.apply m2 f = ok (s2, m2')) :
    s1 = s2 ∧ ((∃ applied, s1 = some (.Applied applied)) → m1' = m2') := by
  obtain ⟨d1, hv1, ha1, hp1, -⟩ := model.Model.apply.spec m1 m1' f s1 h1
  obtain ⟨d2, hv2, ha2, hp2, -⟩ := model.Model.apply.spec m2 m2' f s2 h2
  have hd := frame.validate.keyframe_ignores_windows m1.committed m2.committed f d1 d2 hkey hid hth hf hc hv1 hv2
  subst hd
  constructor
  · obtain ⟨n, hn⟩ := model.Committed.last_applied_frame_seq.spec m2.committed
    have hn1 : model.Committed.last_applied_frame_seq m1.committed = ok n := by
      unfold model.Committed.last_applied_frame_seq at hn ⊢
      rw [hid]
      exact hn
    obtain ⟨s0, hs0, -⟩ := frame.status.spec f n d1
    rw [model.Model.apply.of_validate m1 f n d1 s0 hn1 hv1 hs0, Result.ok.injEq, Prod.mk.injEq] at h1
    rw [model.Model.apply.of_validate m2 f n d1 s0 hn hv2 hs0, Result.ok.injEq, Prod.mk.injEq] at h2
    rw [← h1.1, ← h2.1]
  · intro happlied
    obtain ⟨next, rfl⟩ := ha1.mp happlied
    rw [hp1 next rfl, hp2 next rfl]

/-! ## The step after the caller's check

The Linux app applies every frame through `Model::apply_checked` with a check of its own (`Chrome::stage` in the GTK crate). `apply_checked` runs `validate`; when `validate` decides to publish, it runs the caller's check on the model the frame would leave; and then it calls `Model::publish` with the decision and the check's result, `checked`: `Err(reason)` when the check refused, and `Ok(())` when it passed or did not run, as for every decision but a publish. `publish` builds the status and is the one place the committed model changes: it installs the decision's model only for a publish whose check passed, and answers a publish whose check refused as a rejection for the check's reason.

`publish` takes plain values and calls nothing without a model, so it returns on every input (`model.Model.publish.total` below), and the theorems about it have no condition on a run returning. Each holds for every value of `checked`, so for every check a frontend can pass. The theorems about `apply_checked` after them hold for every check, given as any closure type with any `FnOnce` instance; like the theorems about `apply`, they are about the runs that return, except the one for a frame from an older generation. -/

/-- `status` is a rejection of the frame `f` for `reason`: it names the frame, carries `last_applied` as the last applied `frame_seq`, and carries the wire value of `reason`. -/
def frame.RejectedFor (s : Option frame.Status) (f : frame.Frame) (last_applied : U32)
    (reason : minga_wire.generated.enums.FrameRejectionReason) : Prop :=
  ∃ rejected, s = some (.Rejected rejected) ∧
    minga_wire.generated.enums.FrameRejectionReason.to_wire reason = ok rejected.reason ∧
    rejected.generation = f.begin.generation ∧ rejected.frame_seq = f.begin.frame_seq ∧
    rejected.last_applied_frame_seq = last_applied

/-- A rejection is not `frame_applied`. -/
theorem frame.RejectedFor.not_applied {s : Option frame.Status} {f : frame.Frame} {n : U32}
    {reason : minga_wire.generated.enums.FrameRejectionReason} (h : frame.RejectedFor s f n reason) :
    frame.NotApplied s := by
  obtain ⟨rejected, rfl, -⟩ := h
  intro applied ha
  cases ha

/-- `status` for a rejection is the rejection for its reason. -/
theorem frame.status.reject (f : frame.Frame) (n : U32) (reason : minga_wire.generated.enums.FrameRejectionReason) :
    ∃ s, frame.status f n (.Reject reason) = ok s ∧ frame.RejectedFor s f n reason := by
  unfold frame.status frame.RejectedFor
  unfold minga_wire.generated.enums.FrameRejectionDisposition.to_wire
  cases reason <;> simp [minga_wire.generated.enums.FrameRejectionReason.to_wire]

/-- **A refusal by the check rejects the frame for the check's reason and changes nothing.** For a frame `validate` decided to publish, which is the only frame the caller's check sees: when the check refused it with `reason`, `publish` returns the model it was given, and the status is a rejection of the frame for `reason`, never `frame_applied`. -/
theorem model.Model.publish.check_refused (m : model.Model) (f : frame.Frame) (n : U32) (next : model.Committed)
    (reason : minga_wire.generated.enums.FrameRejectionReason) :
    ∃ s, model.Model.publish m f n (.Publish next) (.Err reason) = ok (s, m) ∧
      frame.RejectedFor s f n reason ∧ frame.NotApplied s := by
  obtain ⟨s, hs, hrej⟩ := frame.status.reject f n reason
  refine ⟨s, ?_, hrej, hrej.not_applied⟩
  unfold model.Model.publish
  simp only [hs, bind_ok]

/-- Every decision is a decision to publish or not. -/
theorem frame.Decision.publish_or_not (d : frame.Decision) :
    (∃ next, d = .Publish next) ∨ ∀ next, d ≠ .Publish next := by
  cases d <;> simp

/-- **A publish whose check passed installs the decision's model.** For a decision to publish `next` and a check that passed, `publish` returns `frame_applied` for the frame and the model `{ committed := next }`. -/
theorem model.Model.publish.published (m : model.Model) (f : frame.Frame) (n : U32) (next : model.Committed) :
    model.Model.publish m f n (.Publish next) (.Ok ()) =
      ok (some (.Applied { generation := f.begin.generation, frame_seq := f.begin.frame_seq }),
        { committed := next }) := by
  unfold model.Model.publish frame.status
  simp

/-- **When the decision is not to publish, the check has no effect.** For a decision to drop, reject or report a reference miss, `publish` returns what `status` gives for that decision and the model it was given, for every value of `checked`. -/
theorem model.Model.publish.not_published (m : model.Model) (f : frame.Frame) (n : U32) (d : frame.Decision)
    (hd : ∀ next, d ≠ .Publish next)
    (checked : core.result.Result Unit minga_wire.generated.enums.FrameRejectionReason) :
    ∃ s, frame.status f n d = ok s ∧ model.Model.publish m f n d checked = ok (s, m) := by
  obtain ⟨s, hs, -⟩ := frame.status.spec f n d
  refine ⟨s, hs, ?_⟩
  unfold model.Model.publish
  cases checked <;> cases d <;> simp_all

/-- The same, as an equation: for a decision not to publish, `publish` gives the same result whatever the check returned. -/
theorem model.Model.publish.check_ignored (m : model.Model) (f : frame.Frame) (n : U32) (d : frame.Decision)
    (hd : ∀ next, d ≠ .Publish next)
    (checked checked' : core.result.Result Unit minga_wire.generated.enums.FrameRejectionReason) :
    model.Model.publish m f n d checked = model.Model.publish m f n d checked' := by
  obtain ⟨s, hs, h⟩ := model.Model.publish.not_published m f n d hd checked
  obtain ⟨s', hs', h'⟩ := model.Model.publish.not_published m f n d hd checked'
  rw [hs, Result.ok.injEq] at hs'
  rw [h, h', hs']

/-- For a decision not to publish, `publish` returns a status other than `frame_applied`, whatever the check returned. -/
theorem model.Model.publish.not_published_not_applied (m : model.Model) (f : frame.Frame) (n : U32)
    (d : frame.Decision) (hd : ∀ next, d ≠ .Publish next)
    (checked : core.result.Result Unit minga_wire.generated.enums.FrameRejectionReason) :
    ∃ s, model.Model.publish m f n d checked = ok (s, m) ∧ frame.NotApplied s := by
  obtain ⟨s, hs, hp⟩ := model.Model.publish.not_published m f n d hd checked
  obtain ⟨s0, hs0, happlied, -, -⟩ := frame.status.spec f n d
  rw [hs, Result.ok.injEq] at hs0
  subst hs0
  refine ⟨s, hp, fun applied ha => ?_⟩
  obtain ⟨next, hnext⟩ := happlied.mp ⟨applied, ha⟩
  exact hd next hnext

/-- **A refused check never publishes, whatever the decision.** For every decision, when `checked` is `Err(reason)`, `publish` returns the model it was given and a status other than `frame_applied`. -/
theorem model.Model.publish.refusal_changes_nothing (m : model.Model) (f : frame.Frame) (n : U32)
    (d : frame.Decision) (reason : minga_wire.generated.enums.FrameRejectionReason) :
    ∃ s, model.Model.publish m f n d (.Err reason) = ok (s, m) ∧ frame.NotApplied s := by
  rcases d.publish_or_not with ⟨next, rfl⟩ | hd
  · obtain ⟨s, h, -, hna⟩ := model.Model.publish.check_refused m f n next reason
    exact ⟨s, h, hna⟩
  · exact model.Model.publish.not_published_not_applied m f n d hd (.Err reason)

/-- **`frame_applied` only for a publish whose check passed.** Whenever `publish` returns `frame_applied`, the decision was to publish a model, the check passed, the model `publish` returns is exactly the decision's, and the status names the frame. -/
theorem model.Model.publish.applied_only_when_published (m m' : model.Model) (f : frame.Frame) (n : U32)
    (d : frame.Decision) (checked : core.result.Result Unit minga_wire.generated.enums.FrameRejectionReason)
    (applied : minga_wire.outbound.frame.FrameApplied)
    (h : model.Model.publish m f n d checked = ok (some (.Applied applied), m')) :
    ∃ next, d = .Publish next ∧ checked = .Ok () ∧ m' = { committed := next } ∧
      applied.generation = f.begin.generation ∧ applied.frame_seq = f.begin.frame_seq := by
  rcases d.publish_or_not with ⟨next, rfl⟩ | hd
  · cases checked with
    | Err reason =>
      obtain ⟨s, hs, hna⟩ := model.Model.publish.refusal_changes_nothing m f n (.Publish next) reason
      rw [hs, Result.ok.injEq, Prod.mk.injEq] at h
      exact absurd h.1 (hna applied)
    | Ok u =>
      rw [model.Model.publish.published, Result.ok.injEq, Prod.mk.injEq] at h
      obtain ⟨ha, rfl⟩ := h
      cases ha
      exact ⟨next, rfl, rfl, rfl, rfl, rfl⟩
  · obtain ⟨s, hp, hna⟩ := model.Model.publish.not_published_not_applied m f n d hd checked
    rw [hp, Result.ok.injEq, Prod.mk.injEq] at h
    exact absurd h.1 (hna applied)

/-- **A status other than `frame_applied` comes with the model unchanged.** Whenever `publish` returns no status, a rejection or a reference miss, the model it returns is the one it was given. -/
theorem model.Model.publish.unchanged_unless_applied (m m' : model.Model) (f : frame.Frame) (n : U32)
    (d : frame.Decision) (checked : core.result.Result Unit minga_wire.generated.enums.FrameRejectionReason)
    (s : Option frame.Status) (h : model.Model.publish m f n d checked = ok (s, m'))
    (hs : frame.NotApplied s) : m' = m := by
  rcases d.publish_or_not with ⟨next, rfl⟩ | hd
  · cases checked with
    | Err reason =>
      obtain ⟨s0, h0, -⟩ := model.Model.publish.refusal_changes_nothing m f n (.Publish next) reason
      rw [h0, Result.ok.injEq, Prod.mk.injEq] at h
      exact h.2.symm
    | Ok u =>
      rw [model.Model.publish.published, Result.ok.injEq, Prod.mk.injEq] at h
      exact absurd h.1.symm (hs _)
  · obtain ⟨s0, h0, -⟩ := model.Model.publish.not_published_not_applied m f n d hd checked
    rw [h0, Result.ok.injEq, Prod.mk.injEq] at h
    exact h.2.symm

universe u v

/-- **`apply_checked` is `validate`, then the check, then `publish`.** Whenever `apply_checked` returns, with any check: `validate` returned a decision, and `publish` produced the status and the model from that decision and a `checked` value that is the check's result. When the decision was to publish, the check ran on the decision's model and the frame, and `checked` is `Ok(())` with the check's value kept, or `Err(reason)` with nothing kept. For any other decision, `checked` is `Ok(())` and nothing is kept. -/
theorem model.Model.apply_checked.spec {T : Type u} {T1 : Type v}
    (inst : core.ops.function.FnOnce T1 (model.Committed × frame.Frame)
      (core.result.Result T minga_wire.generated.enums.FrameRejectionReason))
    (m m' : model.Model) (f : frame.Frame) (check : T1) (s : Option frame.Status) (kept : Option T)
    (h : model.Model.apply_checked inst m f check = ok ((s, kept), m')) :
    ∃ n d checked, model.Committed.last_applied_frame_seq m.committed = ok n ∧
      frame.validate m.committed f = ok d ∧
      model.Model.publish m f n d checked = ok (s, m') ∧
      ((∀ next, d ≠ .Publish next) → checked = .Ok () ∧ kept = none) ∧
      (∀ next, d = .Publish next →
        (∃ k, inst.call_once check (next, f) = ok (.Ok k) ∧ checked = .Ok () ∧ kept = some k) ∨
        (∃ reason, inst.call_once check (next, f) = ok (.Err reason) ∧ checked = .Err reason ∧
          kept = none)) := by
  obtain ⟨n, hn⟩ := model.Committed.last_applied_frame_seq.spec m.committed
  unfold model.Model.apply_checked at h
  rw [hn, bind_ok] at h
  obtain ⟨d, hv, h⟩ := bind_eq_ok h
  refine ⟨n, d, ?_⟩
  cases d
  case Publish next =>
    obtain ⟨r, hr, h⟩ := bind_eq_ok h
    cases r with
    | Ok k =>
      obtain ⟨⟨a, b⟩, hp, h⟩ := bind_eq_ok h
      change ok ((a, some k), b) = ok ((s, kept), m') at h
      simp only [Result.ok.injEq, Prod.mk.injEq] at h
      obtain ⟨⟨rfl, rfl⟩, rfl⟩ := h
      refine ⟨.Ok (), hn, hv, hp, fun hd => absurd rfl (hd next), ?_⟩
      rintro next' ⟨⟩
      exact .inl ⟨k, hr, rfl, rfl⟩
    | Err reason =>
      obtain ⟨⟨a, b⟩, hp, h⟩ := bind_eq_ok h
      change ok ((a, none), b) = ok ((s, kept), m') at h
      simp only [Result.ok.injEq, Prod.mk.injEq] at h
      obtain ⟨⟨rfl, rfl⟩, rfl⟩ := h
      refine ⟨.Err reason, hn, hv, hp, fun hd => absurd rfl (hd next), ?_⟩
      rintro next' ⟨⟩
      exact .inr ⟨reason, hr, rfl, rfl⟩
  all_goals
    obtain ⟨⟨a, b⟩, hp, h⟩ := bind_eq_ok h
    change ok ((a, none), b) = ok ((s, kept), m') at h
    simp only [Result.ok.injEq, Prod.mk.injEq] at h
    obtain ⟨⟨rfl, rfl⟩, rfl⟩ := h
    exact ⟨.Ok (), hn, hv, hp, fun _ => ⟨rfl, rfl⟩, fun _ hd => nomatch hd⟩

/-- **A refusal by the caller's check rejects the frame for the check's reason and changes nothing.** For every check: when `validate` decides to publish a model and the check, run on that model and the frame, refuses with `reason`, `apply_checked` returns the model it was given, keeps nothing, and returns a rejection of the frame for `reason`, never `frame_applied`. -/
theorem model.Model.apply_checked.check_refused {T : Type u} {T1 : Type v}
    (inst : core.ops.function.FnOnce T1 (model.Committed × frame.Frame)
      (core.result.Result T minga_wire.generated.enums.FrameRejectionReason))
    (m : model.Model) (f : frame.Frame) (check : T1) (next : model.Committed)
    (reason : minga_wire.generated.enums.FrameRejectionReason)
    (hv : frame.validate m.committed f = ok (.Publish next))
    (hc : inst.call_once check (next, f) = ok (.Err reason)) :
    ∃ n s, model.Committed.last_applied_frame_seq m.committed = ok n ∧
      model.Model.apply_checked inst m f check = ok ((s, none), m) ∧
      frame.RejectedFor s f n reason ∧ frame.NotApplied s := by
  obtain ⟨n, hn⟩ := model.Committed.last_applied_frame_seq.spec m.committed
  obtain ⟨s, hp, hrej, hna⟩ := model.Model.publish.check_refused m f n next reason
  refine ⟨n, s, hn, ?_, hrej, hna⟩
  unfold model.Model.apply_checked
  rw [hn, bind_ok, hv, bind_ok]
  simp [hc, hp]

/-- **A publish whose check passed is applied.** For every check: when `validate` decides to publish a model and the check, run on that model and the frame, passes with `k`, `apply_checked` returns `frame_applied` for the frame, keeps `k`, and returns exactly the model `validate` built. -/
theorem model.Model.apply_checked.published {T : Type u} {T1 : Type v}
    (inst : core.ops.function.FnOnce T1 (model.Committed × frame.Frame)
      (core.result.Result T minga_wire.generated.enums.FrameRejectionReason))
    (m : model.Model) (f : frame.Frame) (check : T1) (next : model.Committed) (k : T)
    (hv : frame.validate m.committed f = ok (.Publish next))
    (hc : inst.call_once check (next, f) = ok (.Ok k)) :
    model.Model.apply_checked inst m f check =
      ok ((some (.Applied { generation := f.begin.generation, frame_seq := f.begin.frame_seq }), some k),
        { committed := next }) := by
  obtain ⟨n, hn⟩ := model.Committed.last_applied_frame_seq.spec m.committed
  unfold model.Model.apply_checked
  rw [hn, bind_ok, hv, bind_ok]
  simp [hc, model.Model.publish.published]

/-- **When `validate` does not decide to publish, the check has no effect.** For every check: when `validate` returns a decision to drop, reject or report a reference miss, `apply_checked` returns what `apply` returns, with the model it was given and nothing kept. -/
theorem model.Model.apply_checked.of_apply {T : Type u} {T1 : Type v}
    (inst : core.ops.function.FnOnce T1 (model.Committed × frame.Frame)
      (core.result.Result T minga_wire.generated.enums.FrameRejectionReason))
    (m : model.Model) (f : frame.Frame) (check : T1) (d : frame.Decision)
    (hv : frame.validate m.committed f = ok d) (hd : ∀ next, d ≠ .Publish next) :
    ∃ s, model.Model.apply m f = ok (s, m) ∧
      model.Model.apply_checked inst m f check = ok ((s, none), m) := by
  obtain ⟨n, hn⟩ := model.Committed.last_applied_frame_seq.spec m.committed
  obtain ⟨s, hs, hp⟩ := model.Model.publish.not_published m f n d hd (.Ok ())
  refine ⟨s, ?_, ?_⟩
  · rw [model.Model.apply.of_validate m f n d s hn hv hs]
    cases d with
    | Publish next => exact absurd rfl (hd next)
    | _ => rfl
  · unfold model.Model.apply_checked
    rw [hn, bind_ok, hv, bind_ok]
    cases d with
    | Publish next => exact absurd rfl (hd next)
    | _ => simp [hp]

/-- **A frame that is not applied changes nothing, whatever the check.** Whenever `apply_checked` returns a status other than `frame_applied`, the model it returns is the one it was given and it keeps nothing of the check's. -/
theorem model.Model.apply_checked.unchanged_unless_applied {T : Type u} {T1 : Type v}
    (inst : core.ops.function.FnOnce T1 (model.Committed × frame.Frame)
      (core.result.Result T minga_wire.generated.enums.FrameRejectionReason))
    (m m' : model.Model) (f : frame.Frame) (check : T1) (s : Option frame.Status) (kept : Option T)
    (h : model.Model.apply_checked inst m f check = ok ((s, kept), m')) (hs : frame.NotApplied s) :
    m' = m ∧ kept = none := by
  obtain ⟨n, d, checked, -, -, hp, hnot, hpub⟩ := model.Model.apply_checked.spec inst m m' f check s kept h
  refine ⟨model.Model.publish.unchanged_unless_applied m m' f n d checked s hp hs, ?_⟩
  rcases d.publish_or_not with ⟨next, rfl⟩ | hd
  · rcases hpub next rfl with ⟨k, -, rfl, -⟩ | ⟨reason, -, -, hk⟩
    · rw [model.Model.publish.published, Result.ok.injEq, Prod.mk.injEq] at hp
      exact absurd hp.1.symm (hs _)
    · exact hk
  · exact (hnot hd).2

/-- **`frame_applied` only for a published model whose check passed.** Whenever `apply_checked` returns `frame_applied`, whatever the check: `validate` decided to publish a model, the check ran on that model and the frame and passed, the value kept is the check's, the model `apply_checked` returns is exactly the one `validate` built, the status names the frame, and the frame was admissible. -/
theorem model.Model.apply_checked.applied_only_when_published {T : Type u} {T1 : Type v}
    (inst : core.ops.function.FnOnce T1 (model.Committed × frame.Frame)
      (core.result.Result T minga_wire.generated.enums.FrameRejectionReason))
    (m m' : model.Model) (f : frame.Frame) (check : T1) (kept : Option T)
    (applied : minga_wire.outbound.frame.FrameApplied)
    (h : model.Model.apply_checked inst m f check = ok ((some (.Applied applied), kept), m')) :
    (∃ next k, frame.validate m.committed f = ok (.Publish next) ∧
      inst.call_once check (next, f) = ok (.Ok k) ∧ kept = some k ∧ m' = { committed := next }) ∧
      applied.generation = f.begin.generation ∧ applied.frame_seq = f.begin.frame_seq ∧
      f.Admissible m.committed.identity := by
  obtain ⟨n, d, checked, -, hv, hp, -, hpub⟩ := model.Model.apply_checked.spec inst m m' f check _ kept h
  obtain ⟨next, rfl, rfl, rfl, hg, hf⟩ :=
    model.Model.publish.applied_only_when_published m m' f n d checked applied hp
  have hadm : f.Admissible m.committed.identity := by
    by_contra hn
    rcases frame.validate.refused m.committed f _ hn hv with hd' | ⟨_, hd'⟩ <;> cases hd'
  rcases hpub next rfl with ⟨k, hk, -, hkept⟩ | ⟨reason, -, hc, -⟩
  · exact ⟨⟨next, k, hv, hk, hkept, rfl⟩, hg, hf, hadm⟩
  · cases hc

/-- **A frame the admission rule refuses is never applied, whatever the check.** Whenever `apply_checked` returns for a frame that is not admissible, the model it returns is the one it was given, it keeps nothing, and the status is not `frame_applied`. -/
theorem model.Model.apply_checked.refused {T : Type u} {T1 : Type v}
    (inst : core.ops.function.FnOnce T1 (model.Committed × frame.Frame)
      (core.result.Result T minga_wire.generated.enums.FrameRejectionReason))
    (m m' : model.Model) (f : frame.Frame) (check : T1) (s : Option frame.Status) (kept : Option T)
    (hn : ¬ f.Admissible m.committed.identity)
    (h : model.Model.apply_checked inst m f check = ok ((s, kept), m')) :
    m' = m ∧ kept = none ∧ frame.NotApplied s := by
  have hna : frame.NotApplied s := by
    rintro applied rfl
    exact hn (model.Model.apply_checked.applied_only_when_published inst m m' f check kept applied h).2.2.2
  obtain ⟨hm, hk⟩ := model.Model.apply_checked.unchanged_unless_applied inst m m' f check s kept h hna
  exact ⟨hm, hk, hna⟩

/-- **A frame from an older generation is never applied, and gets no status, whatever the check.** For every model, every such frame and every check, `apply_checked` returns the model it was given, no status and nothing kept. The check does not run, and nothing here depends on `stage`, `finish`, `imbl` or the conversation rules. -/
theorem model.Model.apply_checked.older_generation {T : Type u} {T1 : Type v}
    (inst : core.ops.function.FnOnce T1 (model.Committed × frame.Frame)
      (core.result.Result T minga_wire.generated.enums.FrameRejectionReason))
    (m : model.Model) (f : frame.Frame) (check : T1)
    (identity : pure.admission.Identity) (hid : m.committed.identity = some identity)
    (h : f.begin.generation.val < identity.generation.val) :
    model.Model.apply_checked inst m f check = ok ((none, none), m) := by
  have hv := frame.validate.older_generation m.committed f identity hid h
  obtain ⟨s, happly, hchecked⟩ := model.Model.apply_checked.of_apply inst m f check .Drop hv (fun _ h => nomatch h)
  rw [model.Model.apply.older_generation m f identity hid h, Result.ok.injEq, Prod.mk.injEq] at happly
  rw [hchecked, ← happly.1]

/-- **A repeated `frame_seq` is never applied, whatever the check.** Whenever `apply_checked` returns for a frame whose `frame_seq` is not above the committed one, it returns the model it was given, keeps nothing, and returns a status other than `frame_applied`. -/
theorem model.Model.apply_checked.repeated_frame_seq {T : Type u} {T1 : Type v}
    (inst : core.ops.function.FnOnce T1 (model.Committed × frame.Frame)
      (core.result.Result T minga_wire.generated.enums.FrameRejectionReason))
    (m m' : model.Model) (f : frame.Frame) (check : T1) (s : Option frame.Status) (kept : Option T)
    (identity : pure.admission.Identity) (hid : m.committed.identity = some identity)
    (hseq : f.begin.frame_seq.val ≤ identity.frame_seq.val)
    (h : model.Model.apply_checked inst m f check = ok ((s, kept), m')) :
    m' = m ∧ kept = none ∧ frame.NotApplied s := by
  refine model.Model.apply_checked.refused inst m m' f check s kept ?_ h
  simp only [frame.Frame.Admissible, hid]
  omega

/-- **A delta on the wrong base is never applied, whatever the check.** Whenever `apply_checked` returns for a frame with a `base_frame_seq` other than 0 that is not the committed `frame_seq`, or that arrives before any frame is committed, it returns the model it was given, keeps nothing, and returns a status other than `frame_applied`. -/
theorem model.Model.apply_checked.wrong_base {T : Type u} {T1 : Type v}
    (inst : core.ops.function.FnOnce T1 (model.Committed × frame.Frame)
      (core.result.Result T minga_wire.generated.enums.FrameRejectionReason))
    (m m' : model.Model) (f : frame.Frame) (check : T1) (s : Option frame.Status) (kept : Option T)
    (hdelta : f.begin.base_frame_seq.val ≠ 0)
    (hbase : ∀ identity, m.committed.identity = some identity → f.begin.base_frame_seq ≠ identity.frame_seq)
    (h : model.Model.apply_checked inst m f check = ok ((s, kept), m')) :
    m' = m ∧ kept = none ∧ frame.NotApplied s := by
  refine model.Model.apply_checked.refused inst m m' f check s kept ?_ h
  unfold frame.Frame.Admissible
  cases hid : m.committed.identity with
  | none => simp [hdelta]
  | some identity =>
    have := hbase identity hid
    simp [hdelta, this]

/-! ## The functions here that return a value on every input

`FrameEnd::ending`, `missing_reference`, `status`, `Model::publish` and the two `to_wire` functions `status` calls return a value on every input, with no precondition; `model.Committed.last_applied_frame_seq.spec` above says the same of `last_applied_frame_seq`. `Model::publish` takes the decision and the check's result, builds the status, and installs the decision's model only for a publish whose check passed; `model.Model.publish.total`, which `prove_total` writes below, says it returns for every model, frame, `last_applied_frame_seq`, decision and value of `checked`, and the section above says what it returns. `Candidate::new`, `Candidate::starting`, `Candidate::build`, `Candidate::stage_all`, `validate`, `Model::apply_checked` and `Model::apply` have no such theorem: each calls a function that has no model. -/

open MingaProofs in
prove_total minga_model.minga_wire
-- `status` returns a value on every input, stated as `total_of%` and tagged for `step`, so `prove_total` can step through a function that calls it, as it does for `Model::publish` below. `frame.status.spec` and `frame.status.reject` above say what `status` returns but are not tagged, and `prove_total` uses only tagged theorems.
open MingaProofs in
@[step] theorem frame.status.total : total_of% frame.status := by
  intros
  unfold frame.status
  total_steps
open MingaProofs in
prove_total minga_model.frame "ending"
open MingaProofs in
prove_total minga_model.frame "missing_reference"
-- `model.Model.publish.total`: `publish` returns on every input, with no precondition. `ModelAudit.lean` checks it rests on the standard axioms and the types alone.
open MingaProofs in
prove_total minga_model.model "publish"
-- The check `apply` hands to `apply_checked`, which accepts every frame.
open MingaProofs in
prove_total minga_model.model "call_once"

end minga_model
