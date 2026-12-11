module
public import MingaModelProofs.ModelLemmas
@[expose] public section
open Aeneas Aeneas.Std Result
open MingaProofs

set_option linter.unusedTactic false
set_option linter.unreachableTactic false
set_option linter.unusedSimpArgs false

namespace minga_model

/-! # `refusal.rs` returns a value on every input

The rules that decide whether an agent conversation command carries a value the macOS decoder refuses (`pure::refusal::any_refused_values` and every function it calls). Each pure check returns a value on every input with no precondition. `any_refused` wraps `any_refused_values` around `conversation::refusal_commands`, which is left opaque in `aeneas/model.charon`. -/

private theorem WP.spec_ite_true {α : Type} (c : Prop) [Decidable c] (a b : Result α)
    (ha : a ⦃ _ => True ⦄) (hb : b ⦃ _ => True ⦄) :
    (if c then a else b) ⦃ _ => True ⦄ := by
  split <;> assumption

syntax "ite_true" : tactic
macro_rules
  | `(tactic| ite_true) =>
    `(tactic| first | (simp; done) | (apply WP.spec_ite_true <;> ite_true))

@[step]
theorem pure.refusal.any_action_refused_loop.spec
    (actions : Slice pure.refusal.ApprovalActionValues) (index : Usize) :
    pure.refusal.any_action_refused_loop actions index
      ⦃ r => r = true ↔
        ∃ j, ∃ _ : j < actions.val.length, index.val ≤ j ∧
          ((actions.val[j]).key_empty = true ∨ (actions.val[j]).decision_is_unknown = true) ⦄ := by
  unfold pure.refusal.any_action_refused_loop
  apply loop.spec_decr_nat
    (fun (i : Usize) => actions.length - i.val)
    (fun i => index.val ≤ i.val ∧
      ∀ k (hk : k < actions.val.length), index.val ≤ k → k < i.val →
        ¬ ((actions.val[k]).key_empty = true ∨ (actions.val[k]).decision_is_unknown = true))
  · rintro i ⟨hi, hprev⟩
    unfold pure.refusal.any_action_refused_loop.body
    by_cases hlt : i < Slice.len actions
    · simp only [hlt, ↓reduceIte]
      step
      by_cases hk : aav.key_empty = true
      · simp only [hk, ↓reduceIte, WP.spec_ok]
        exact ⟨fun _ => ⟨i.val, by scalar_tac, hi, .inl (by rw [← aav_post]; exact hk)⟩, fun _ => trivial⟩
      · simp only [hk, Bool.false_eq_true, ↓reduceIte]
        by_cases hd : aav.decision_is_unknown = true
        · simp only [hd, ↓reduceIte, WP.spec_ok]
          exact ⟨fun _ => ⟨i.val, by scalar_tac, hi, .inr (by rw [← aav_post]; exact hd)⟩, fun _ => trivial⟩
        · simp only [hd, Bool.false_eq_true, ↓reduceIte]
          step
          and_intros
          · scalar_tac
          · intro k hk_lt hk_ge hk_lt_i1 hbad
            by_cases hki : k < i.val
            · exact hprev k hk_lt hk_ge hki hbad
            · have heq : k = i.val := by scalar_tac
              subst heq
              rw [← aav_post] at hbad
              rcases hbad with h | h <;> contradiction
          · scalar_tac
    · simp only [hlt, ↓reduceIte, WP.spec_ok]
      constructor
      · intro h; cases h
      · rintro ⟨j, hj, hij, hbad⟩
        exact False.elim (hprev j hj hij (by scalar_tac) hbad)
  · exact ⟨le_rfl, fun _ _ h1 h2 => by omega⟩

@[step]
theorem pure.refusal.is_zero_loop.spec (offer : Array U8 16#usize) (index : Usize) :
    pure.refusal.is_zero_loop offer index ⦃ _ => True ⦄ := by
  unfold pure.refusal.is_zero_loop
  apply loop.spec_decr_nat (fun (i : Usize) => 16 - i.val) (fun _ => True)
  · intro i _
    unfold pure.refusal.is_zero_loop.body
    step*
    all_goals (simp_all; try scalar_tac)
  · trivial

@[step]
theorem pure.refusal.any_option_refused_loop.spec
    (options : Slice pure.refusal.QuestionOptionValues) (index : Usize) :
    pure.refusal.any_option_refused_loop options index ⦃ _ => True ⦄ := by
  unfold pure.refusal.any_option_refused_loop
  apply loop.spec_decr_nat (fun (i : Usize) => options.length - i.val) (fun _ => True)
  · intro i _
    unfold pure.refusal.any_option_refused_loop.body
    step*
    all_goals (simp_all; try scalar_tac)
  · trivial

@[step]
theorem pure.refusal.any_step_header_too_long_loop.spec (lens : Slice Usize) (index : Usize) :
    pure.refusal.any_step_header_too_long_loop lens index ⦃ _ => True ⦄ := by
  unfold pure.refusal.any_step_header_too_long_loop
  apply loop.spec_decr_nat (fun (i : Usize) => lens.length - i.val) (fun _ => True)
  · intro i _
    unfold pure.refusal.any_step_header_too_long_loop.body
    step*
    all_goals (simp_all; try scalar_tac)
  · trivial

prove_total minga_model.pure.refusal "any_action_refused"
prove_total minga_model.pure.refusal "approval_is_refused"
prove_total minga_model.pure.refusal "is_zero"
prove_total minga_model.pure.refusal "source_is_refused"
prove_total minga_model.pure.refusal "message_value_is_refused"
prove_total minga_model.pure.refusal "message_is_refused"

@[step]
theorem pure.refusal.transcript_is_refused_loop.spec
    (messages : Slice pure.refusal.TranscriptEntry) (index : Usize) :
    pure.refusal.transcript_is_refused_loop messages index
      ⦃ r => r = true ↔
        ∃ j, ∃ _ : j < messages.val.length, index.val ≤ j ∧
          pure.refusal.message_is_refused (messages.val[j]) = ok true ⦄ := by
  unfold pure.refusal.transcript_is_refused_loop
  apply loop.spec_decr_nat
    (fun (i : Usize) => messages.length - i.val)
    (fun i => index.val ≤ i.val ∧
      ∀ k (hk : k < messages.val.length), index.val ≤ k → k < i.val →
        pure.refusal.message_is_refused (messages.val[k]) ≠ ok true)
  · rintro i ⟨hi, hprev⟩
    unfold pure.refusal.transcript_is_refused_loop.body
    by_cases hlt : i < Slice.len messages
    · simp only [hlt, ↓reduceIte]
      step
      obtain ⟨b, hb, -⟩ := eq_ok_of_spec (pure.refusal.message_is_refused.total te)
      simp only [hb, bind_ok]
      by_cases hbad : b = true
      · simp only [hbad, ↓reduceIte, WP.spec_ok]
        exact ⟨fun _ => ⟨i.val, by scalar_tac, hi, by rw [← te_post, hb, hbad]⟩, fun _ => trivial⟩
      · simp only [hbad, Bool.false_eq_true, ↓reduceIte]
        step
        and_intros
        · scalar_tac
        · intro k hk_lt hk_ge hk_lt_i1 hm
          by_cases hki : k < i.val
          · exact hprev k hk_lt hk_ge hki hm
          · have heq : k = i.val := by scalar_tac
            subst heq
            rw [← te_post, hb] at hm
            simp_all
        · scalar_tac
    · simp only [hlt, ↓reduceIte, WP.spec_ok]
      constructor
      · intro h; cases h
      · rintro ⟨j, hj, hij, hm⟩
        exact False.elim (hprev j hj hij (by scalar_tac) hm)
  · exact ⟨le_rfl, fun _ _ h1 h2 => by omega⟩

prove_total minga_model.pure.refusal "transcript_is_refused"
prove_total minga_model.pure.refusal "any_option_refused"
prove_total minga_model.pure.refusal "any_step_header_too_long"

@[step]
theorem pure.refusal.question_is_refused.total (question : pure.refusal.QuestionValues) :
    pure.refusal.question_is_refused question ⦃ _ => True ⦄ := by
  unfold pure.refusal.question_is_refused
  obtain ⟨hl, hhl, -⟩ := eq_ok_of_spec (by step : lift (UScalar.cast .Usize question.highlight) ⦃ _ => True ⦄)
  obtain ⟨st, hst, -⟩ := eq_ok_of_spec (by step : lift (UScalar.cast .Usize question.step) ⦃ _ => True ⦄)
  obtain ⟨cu, hcu, -⟩ := eq_ok_of_spec (by step : lift (UScalar.cast .Usize question.cursor) ⦃ _ => True ⦄)
  obtain ⟨b_sh, hb_sh, -⟩ := eq_ok_of_spec
    (pure.refusal.any_step_header_too_long.total (alloc.vec.Vec.deref question.step_header_lens))
  obtain ⟨b_op, hb_op, -⟩ := eq_ok_of_spec
    (pure.refusal.any_option_refused.total (alloc.vec.Vec.deref question.options))
  simp only [hhl, hst, hb_sh, hb_op, bind_ok]
  rcases question.typed_scalar_count with _ | count
  · simp only [bind_ok]; ite_true
  · simp only [hcu, bind_ok]; ite_true

prove_total minga_model.pure.refusal "section_value_is_refused"
prove_total minga_model.pure.refusal "section_is_refused"
prove_total minga_model.pure.refusal "once_bit"

@[step]
theorem pure.refusal.chat_is_refused_loop.spec
    (sections : Slice pure.refusal.ChatSection) (seen : U8) (index : Usize) :
    pure.refusal.chat_is_refused_loop sections seen index
      ⦃ r => (∃ j, ∃ _ : j < sections.val.length, index.val ≤ j ∧
          pure.refusal.section_is_refused (sections.val[j]) = ok true) → r = true ⦄ := by
  unfold pure.refusal.chat_is_refused_loop
  apply loop.spec_decr_nat
    (fun (p : U8 × Usize) => sections.length - p.2.val)
    (fun p => index.val ≤ p.2.val ∧
      ∀ k (hk : k < sections.val.length), index.val ≤ k → k < p.2.val →
        pure.refusal.section_is_refused (sections.val[k]) ≠ ok true)
  · rintro ⟨s, i⟩ ⟨hi, hprev⟩
    unfold pure.refusal.chat_is_refused_loop.body
    by_cases hlt : i < Slice.len sections
    · simp only [hlt, ↓reduceIte]
      step
      obtain ⟨once, honce, -⟩ := eq_ok_of_spec (pure.refusal.once_bit.total cs.id)
      simp only [honce, bind_ok]
      step
      by_cases hseen : (i1 != 0#u8) = true
      · simp only [hseen, ↓reduceIte, WP.spec_ok]
        simp
      · simp only [hseen, Bool.false_eq_true, ↓reduceIte]
        obtain ⟨b, hb, -⟩ := eq_ok_of_spec (pure.refusal.section_is_refused.total cs)
        simp only [hb, bind_ok]
        by_cases hbad : b = true
        · simp only [hbad, ↓reduceIte, WP.spec_ok]
          simp
        · simp only [hbad, Bool.false_eq_true, ↓reduceIte]
          step
          step
          and_intros
          · scalar_tac
          · intro k hk_lt hk_ge hk_lt_i1 hs
            by_cases hki : k < i.val
            · exact hprev k hk_lt hk_ge hki hs
            · have heq : k = i.val := by scalar_tac
              subst heq
              rw [← cs_post, hb] at hs
              simp_all
          · scalar_tac
    · simp only [hlt, ↓reduceIte, WP.spec_ok]
      rintro ⟨j, hj, hij, hs⟩
      exact False.elim (hprev j hj hij (by scalar_tac) hs)
  · exact ⟨le_rfl, fun _ _ h1 h2 => by dsimp at h2; omega⟩

prove_total minga_model.pure.refusal "chat_is_refused"
prove_total minga_model.pure.refusal "is_refused"

@[step]
theorem pure.refusal.any_refused_values_loop.spec
    (commands : Slice pure.refusal.ConversationCommand) (index : Usize) :
    pure.refusal.any_refused_values_loop commands index
      ⦃ r => r = true ↔
        ∃ j, ∃ _ : j < commands.val.length, index.val ≤ j ∧
          pure.refusal.is_refused (commands.val[j]) = ok true ⦄ := by
  unfold pure.refusal.any_refused_values_loop
  apply loop.spec_decr_nat
    (fun (i : Usize) => commands.length - i.val)
    (fun i => index.val ≤ i.val ∧
      ∀ k (hk : k < commands.val.length), index.val ≤ k → k < i.val →
        pure.refusal.is_refused (commands.val[k]) ≠ ok true)
  · rintro i ⟨hi, hprev⟩
    unfold pure.refusal.any_refused_values_loop.body
    by_cases hlt : i < Slice.len commands
    · simp only [hlt, ↓reduceIte]
      step
      obtain ⟨b, hb, -⟩ := eq_ok_of_spec (pure.refusal.is_refused.total cc)
      simp only [hb, bind_ok]
      by_cases hbad : b = true
      · simp only [hbad, ↓reduceIte, WP.spec_ok]
        exact ⟨fun _ => ⟨i.val, by scalar_tac, hi, by rw [← cc_post, hb, hbad]⟩, fun _ => trivial⟩
      · simp only [hbad, Bool.false_eq_true, ↓reduceIte]
        step
        and_intros
        · scalar_tac
        · intro k hk_lt hk_ge hk_lt_i1 hc
          by_cases hki : k < i.val
          · exact hprev k hk_lt hk_ge hki hc
          · have heq : k = i.val := by scalar_tac
            subst heq
            rw [← cc_post, hb] at hc
            simp_all
        · scalar_tac
    · simp only [hlt, ↓reduceIte, WP.spec_ok]
      constructor
      · intro h; cases h
      · rintro ⟨j, hj, hij, hc⟩
        exact False.elim (hprev j hj hij (by scalar_tac) hc)
  · exact ⟨le_rfl, fun _ _ h1 h2 => by omega⟩

prove_total minga_model.pure.refusal "any_refused_values"

/-! ## What the refusal checks decide -/

/-- `any_action_refused` returns `true` iff some action has an empty key or an unknown decision. -/
theorem pure.refusal.any_action_refused.iff_exists
    (actions : Slice pure.refusal.ApprovalActionValues) :
    pure.refusal.any_action_refused actions = ok true ↔
      ∃ a ∈ actions.val, a.key_empty = true ∨ a.decision_is_unknown = true := by
  obtain ⟨r, hr, hspec⟩ := eq_ok_of_spec (pure.refusal.any_action_refused_loop.spec actions 0#usize)
  unfold pure.refusal.any_action_refused
  rw [hr, Result.ok.injEq]
  rw [hspec]
  constructor
  · rintro ⟨j, hj, -, hbad⟩
    exact ⟨actions.val[j], List.getElem_mem hj, hbad⟩
  · rintro ⟨a, ha, hbad⟩
    obtain ⟨j, hj, rfl⟩ := List.mem_iff_getElem.mp ha
    exact ⟨j, hj, Nat.zero_le _, hbad⟩

/-- An approval card with an empty key or unknown decision in any action is refused. -/
theorem pure.refusal.approval_is_refused.of_action
    (tool_call_id_empty session_id_empty request_id_empty : Bool)
    (actions : Slice pure.refusal.ApprovalActionValues)
    (act : pure.refusal.ApprovalActionValues) (hmem : act ∈ actions.val)
    (hbad : act.key_empty = true ∨ act.decision_is_unknown = true) :
    pure.refusal.approval_is_refused tool_call_id_empty session_id_empty request_id_empty actions = ok true := by
  unfold pure.refusal.approval_is_refused
  have hany : pure.refusal.any_action_refused actions = ok true :=
    (pure.refusal.any_action_refused.iff_exists actions).mpr ⟨act, hmem, hbad⟩
  cases tool_call_id_empty <;> cases session_id_empty <;> cases request_id_empty <;> simp [hany]

/-- A transcript entry whose payload is an approval card with a refused action is refused. -/
theorem pure.refusal.message_is_refused.of_approval
    (entry : pure.refusal.TranscriptEntry)
    (t s r : Bool) (actions : alloc.vec.Vec pure.refusal.ApprovalActionValues)
    (hpay : entry.payload = .Approval t s r actions)
    (act : pure.refusal.ApprovalActionValues) (hmem : act ∈ actions.val)
    (hbad : act.key_empty = true ∨ act.decision_is_unknown = true) :
    pure.refusal.message_is_refused entry = ok true := by
  unfold pure.refusal.message_is_refused pure.refusal.message_value_is_refused
  rw [hpay]
  have happ := pure.refusal.approval_is_refused.of_action t s r (alloc.vec.Vec.deref actions) act
    (by simpa [alloc.vec.Vec.deref] using hmem) hbad
  cases hutf : entry.text_is_utf8 <;> simp [happ]

/-- `transcript_is_refused` returns `true` iff some message in the update is refused. -/
theorem pure.refusal.transcript_is_refused.iff_exists
    (messages : Slice pure.refusal.TranscriptEntry) :
    pure.refusal.transcript_is_refused messages = ok true ↔
      ∃ m ∈ messages.val, pure.refusal.message_is_refused m = ok true := by
  obtain ⟨r, hr, hspec⟩ := eq_ok_of_spec (pure.refusal.transcript_is_refused_loop.spec messages 0#usize)
  unfold pure.refusal.transcript_is_refused
  rw [hr, Result.ok.injEq, hspec]
  constructor
  · rintro ⟨j, hj, -, hm⟩
    exact ⟨messages.val[j], List.getElem_mem hj, hm⟩
  · rintro ⟨m, hm, href⟩
    obtain ⟨j, hj, rfl⟩ := List.mem_iff_getElem.mp hm
    exact ⟨j, hj, Nat.zero_le _, href⟩

/-- `chat_is_refused` returns `true` whenever any section in the chat is refused. -/
theorem pure.refusal.chat_is_refused.of_section
    (sections : Slice pure.refusal.ChatSection)
    (sec : pure.refusal.ChatSection) (hmem : sec ∈ sections.val)
    (href : pure.refusal.section_is_refused sec = ok true) :
    pure.refusal.chat_is_refused sections = ok true := by
  obtain ⟨r, hr, hspec⟩ := eq_ok_of_spec (pure.refusal.chat_is_refused_loop.spec sections 0#u8 0#usize)
  unfold pure.refusal.chat_is_refused
  rw [hr, Result.ok.injEq]
  apply hspec
  obtain ⟨j, hj, rfl⟩ := List.mem_iff_getElem.mp hmem
  exact ⟨j, hj, by simp, href⟩

/-- `any_refused_values` returns `true` iff some extracted conversation command is refused. -/
theorem pure.refusal.any_refused_values.iff_exists
    (commands : Slice pure.refusal.ConversationCommand) :
    pure.refusal.any_refused_values commands = ok true ↔
      ∃ c ∈ commands.val, pure.refusal.is_refused c = ok true := by
  obtain ⟨r, hr, hspec⟩ := eq_ok_of_spec (pure.refusal.any_refused_values_loop.spec commands 0#usize)
  unfold pure.refusal.any_refused_values
  rw [hr, Result.ok.injEq, hspec]
  constructor
  · rintro ⟨j, hj, -, hc⟩
    exact ⟨commands.val[j], List.getElem_mem hj, hc⟩
  · rintro ⟨c, hc, href⟩
    obtain ⟨j, hj, rfl⟩ := List.mem_iff_getElem.mp hc
    exact ⟨j, hj, Nat.zero_le _, href⟩

/-- Whenever `conversation::refusal_commands` returns, `any_refused` returns the same boolean as `any_refused_values`. -/
theorem pure.refusal.any_refused.of_commands
    (commands : Slice minga_wire.generated.command.Command)
    (cmds : alloc.vec.Vec pure.refusal.ConversationCommand)
    (hc : conversation.refusal_commands commands = ok cmds) :
    ∃ b, pure.refusal.any_refused commands = ok b ∧
      pure.refusal.any_refused_values (alloc.vec.Vec.deref cmds) = ok b := by
  obtain ⟨b, hb, -⟩ := eq_ok_of_spec (pure.refusal.any_refused_values.total (alloc.vec.Vec.deref cmds))
  refine ⟨b, ?_, hb⟩
  unfold pure.refusal.any_refused
  rw [hc, bind_ok, hb]

/-- If `conversation::refusal_commands` returns commands containing one that `is_refused` refuses, `any_refused` returns `true`. -/
theorem pure.refusal.any_refused.of_refused_command
    (commands : Slice minga_wire.generated.command.Command)
    (cmds : alloc.vec.Vec pure.refusal.ConversationCommand)
    (hc : conversation.refusal_commands commands = ok cmds)
    (c : pure.refusal.ConversationCommand) (hmem : c ∈ cmds.val)
    (href : pure.refusal.is_refused c = ok true) :
    pure.refusal.any_refused commands = ok true := by
  unfold pure.refusal.any_refused
  rw [hc, bind_ok]
  exact (pure.refusal.any_refused_values.iff_exists (alloc.vec.Vec.deref cmds)).mpr
    ⟨c, by simpa [alloc.vec.Vec.deref] using hmem, href⟩

end minga_model
