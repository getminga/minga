----------------------------- MODULE AgentTurn -----------------------------
(*
The session continuation protocol after #5236 (dc596e445). A user entry's transcript ID is NOT a request ID: Continue appends a model prompt but no display user entry. A completed response can therefore have a boundary later than the next request's turn ID.

This model pairs with specs/agent-session-lifecycle/AgentSessionLifecycle.tla: AgentTurn covers canonical vs display boundary ordering (strictly increasing boundary IDs, counts, and revisions), turn admission, interruption and Continue ID reuse, multi-call mixed-status tool checkpoint reconciliation, compaction, branching, overflow retry, durable save/reload recovery, and save-candidate validation. AgentSessionLifecycle models Session resource ownership across subsystems (provider leases/timers, persistence debounce, connection setup op_ref fencing, dispatch assessment and single-tool admission gating, and job/child ledgers).

Action                                 | Elixir owner (paths relative to lib/minga_agent/)
---------------------------------------+--------------------------------------------------
Send, Continue                         | session.ex:8022 admit_prompt, :6501 continue_target, :6513 resume_stopped_request, :8010 continue_turn, :6375 continue_provider_request, :12036 admit_provider_request, :12108 commit_admitted_request, :12129 request_turn_id; session/continuation.ex:427 begin_request; session/turn_execution.ex:301 begin_turn
OverflowRetry                          | session.ex:16512 note_overflow, :6733 apply_provider_outcome, :6582 complete_provider_turn, :16521 recover_overflow, :16259 finish_compaction, :16561 retry_after_overflow, :16568 dispatch_overflow_retry, :6375 continue_provider_request, :12129 request_turn_id
ProviderResponse                       | session.ex:6582 complete_provider_turn, :6733 apply_provider_outcome, :6795 boundary_transcript_id; session/continuation.ex:509 complete
ToolGroup                              | session.ex:3694 session_call(:checkpoint_tool_group); session/continuation.ex:1052 checkpoint_tool_group
EffectStart                            | session.ex:3810 session_call(:admit_tool_effect), :4272 start_tool_invocation, :4121 admit_tool_effect_capture; session/continuation.ex:1256 admit_tool_effect; session/turn_execution.ex:438 tool_started; tool/context.ex:133 for_tool_call, :168 file_mutation_options, :217 capture_file, :247 conditional_mutate; tool_router.ex:56 capture_file, :74 conditional_mutate
EffectFinish                           | session.ex:3840 session_call(:complete_tool_effect); session/continuation.ex:1281 complete_tool_effect; session/turn_execution.ex:459 tool_completed
QuestionPending                        | session.ex:4437 install_pending_question; session/turn_execution.ex:331 request_question
QuestionAnswer                         | session.ex:4462 respond_to_question, :4479 deliver_question_answer; session/turn_execution.ex:346 resolve_question
Stop                                   | session.ex:6450 abort_turn, :12147 cancel_provider_request, :4504 interrupt_question; session/continuation.ex:560 interrupt_request; session/turn_execution.ex:1177 stop
Reconcile                              | session.ex:6841 finish_interrupted_checkpoint_reconciliation; session/continuation.ex:1457 reconcile_interrupted
Compact                                | session.ex:16308 install_compaction; compaction.ex:583 install, :605 install_native; session/continuation.ex:748 replace_messages
BranchAt                               | session.ex:3631 session_call(:branch_at), :5475 reply_to_branch_at; session/transcript.ex:579 branch_at; session/continuation.ex:672 branch_at
SwitchBranch                           | session.ex:3664 session_call(:switch_branch), :5573 reply_to_switch_branch; session/transcript.ex:605 switch_branch; session/continuation.ex:712 switch_branch
Reload, Restore                        | session.ex:2853 load_session, :15292-15348 reconcile_loaded_checkpoint; session_store.ex:1747 load_recoverable
Save, SaveStopped, FailSave            | session.ex:6300 save_session, :7041 persist_completed_boundary, :7055 persist_boundary_candidate, :13994 recover_durable_retry, :14021 commit_effect_snapshot; session/persistence.ex:64 saved, :70 failed; session_store.ex:151 save, :501 commit_conversation, :1264 encode_record, :1582 validate_record_facts, :2620 ContinuationCodec.decode; session/continuation_codec.ex:163 encode, :188 decode
Effect admission/storage FailSave, ProviderAbort | providers/native.ex:2860 tool_storage_failed, :4152 reported_error, :4163 error_event; session.ex:3802 session_call(:tool_storage_failed), :4100 record_tool_storage_failure, :4121 admit_tool_effect_capture, :4272 start_tool_invocation, :6582 complete_provider_turn, :6754 apply_provider_outcome, :6817 reconcile_interrupted_checkpoint (entry.failure skips reconciliation), :8033 admit_prompt (rejects Send); tool/context.ex:217 capture_file, :247 conditional_mutate; tool_router.ex:56 capture_file, :74 conditional_mutate
Quiesce                                | settled Session (idle or durably saved stopped state) awaiting another user input

Only counts of canonical model messages are needed for ordering. Display IDs are positions, with gaps abstracted away: one user entry on Send, one further entry for a tool group or final response. A Stop notice is another display entry. Each request adds one model user prompt; a tool group adds an assistant tool-call message and one result per call. A single group per request contains 1..MaxCalls calls (each an ordinary effect or a question), where calls can advance independently to produce mixed completed, admitted, and pending checkpoints on interruption. The request, its group, and each tool effect admission or completion are persisted synchronously via Commit before advancing (matching Session.commit_effect_snapshot/3); failed persistence leaves disk and continuation unchanged and enters effectFailed. The pending question/answer delivery is runtime state; a reload does not deliver an answer or replay a call. No payload, provider identity, concurrent tool groups, queue, prefix epoch or artifact semantics are modeled.

A branch stores the original message count, snapshot revision, and exact boundaries, plus the last user/display positions. The allocator's high-water mark remains monotone across branches. The extra user field on a boundary is ghost data for restoring the last visible user position. These abstractions retain the distinction between display and model history, strict boundary ID uniqueness, empty compaction and reuse of earlier turn IDs.

User Continue requires a stopped request. OverflowRetry abstracts the successful provider-error, interruption/reconciliation, compaction and retry path as one transition, consuming both a maintenance operation and a request admission. It does not follow a successful provider response or an ordinary save failure. The retried field is ghost runtime data; the retry cannot itself trigger another overflow retry. Normal compaction installs at least a summary message; the zero-count Compact case deliberately also exercises the replace_messages/2 API contract for an empty replacement.

Bounds count request admissions (including Continue), maintenance operations (compact, branch and switch), voluntary reloads, transient write failures, and maximum calls per tool group. A user can Stop any active turn, including on the final bounded request, without being blocked by request bounds. User Stop is never required for liveness: after an effect storage failure, the provider loop reports the error and ends the turn (ProviderAbort) or explicit error recovery reloads the retained checkpoint, even after the voluntary reload budget is spent. The model assumes a writable conversation, a working provider which supports Continue, and eventual successful storage.
*)
EXTENDS Naturals, Sequences

CONSTANTS MaxRequests, MaxMaintenance, MaxReloads, MaxFailures, MaxCalls,
          PreserveEarlierBoundary, DropEmptyBoundary

VARIABLES live, disk, phase, nextId, requests, maintenance, reloads, failures, badSave
vars == <<live, disk, phase, nextId, requests, maintenance, reloads, failures, badSave>>

NoBranch == [exists |-> FALSE, n |-> 0, rev |-> 0, bounds |-> <<>>, user |-> 0, tail |-> 0]
Empty == [n |-> 0, rev |-> 0, bounds |-> <<>>, user |-> 0, tail |-> 0,
          req |-> 0, cpN |-> 0, calls |-> <<>>, retried |-> FALSE,
          branch |-> NoBranch]

Init == /\ live = Empty
        /\ disk = Empty
        /\ phase = "idle"
        /\ nextId = 1
        /\ requests = 0
        /\ maintenance = 0
        /\ reloads = 0
        /\ failures = 0
        /\ badSave = FALSE

Last(s) == s[Len(s)]
Boundary(id, count, rev, user) == [id |-> id, count |-> count, rev |-> rev, user |-> user]

\* Continuation.validate_boundaries/3, valid_boundary?/3, ordered_boundary?/2 (continuation.ex:1597-1633).
\* Boundary transcript_ids MUST be strictly increasing (unique per boundary; no duplicate transcript_id accommodation), and count/rev MUST be strictly positive.
ValidBoundaries(bs, n, rev) ==
    /\ \A i \in 1..Len(bs):
           /\ bs[i].id > 0
           /\ bs[i].count > 0
           /\ bs[i].count \in 1..n
           /\ bs[i].rev > 0
           /\ bs[i].rev \in 1..rev
    /\ \A i \in 2..Len(bs):
           /\ bs[i-1].id < bs[i].id
           /\ bs[i-1].count <= bs[i].count
           /\ bs[i-1].rev < bs[i].rev

\* validate_branches/1, validate_branch_snapshot/2, valid_branch_boundaries?/2 (continuation.ex:1637-1675), and validate_active_request/4 (continuation.ex:981-1012).
\* Branch boundary revisions MUST validate against BOTH the branch's own monotonic bounds AND the continuation revision bound c.rev. Any active tool checkpoint MUST retain its owning req > 0 (no orphan {req = 0, cpN > 0} in live or saved state).
Valid(c) ==
    /\ ValidBoundaries(c.bounds, c.n, c.rev)
    /\ IF c.branch.exists
       THEN /\ c.branch.rev > 0
            /\ c.branch.rev <= c.rev
            /\ ValidBoundaries(c.branch.bounds, c.branch.n, c.branch.rev)
            /\ ValidBoundaries(c.branch.bounds, c.branch.n, c.rev)
       ELSE c.branch = NoBranch
    /\ (c.cpN = 0) <=> (c.calls = <<>>)
    /\ (c.cpN > 0) => (c.cpN > c.n /\ Len(c.calls) \in 1..MaxCalls /\ c.req > 0)

ContinuationValid == Valid(live)
SavedContinuationValid == Valid(disk)
SaveCandidatesValid == ~badSave
BoundaryIdsFresh ==
    /\ (Len(live.bounds) > 0) => Last(live.bounds).id < nextId
    /\ (live.branch.exists /\ Len(live.branch.bounds) > 0) => Last(live.branch.bounds).id < nextId
    /\ (live.cpN > 0) =>
           /\ live.tail < nextId
           /\ (Len(live.bounds) > 0) => Last(live.bounds).id < live.tail
           /\ (live.branch.exists /\ Len(live.branch.bounds) > 0) => Last(live.branch.bounds).id < live.tail

\* SessionStore validates the candidate before replacing disk. Keep a ghost bit for a rejected candidate so the invariant cannot pass merely because the store rejected an invalid record.
Commit(c, p) ==
    IF Valid(c)
    THEN /\ live' = c /\ disk' = c /\ phase' = p /\ UNCHANGED badSave
    ELSE /\ badSave' = TRUE /\ UNCHANGED <<live, disk, phase>>

ClearRequest(c) == [c EXCEPT !.req = 0, !.cpN = 0, !.calls = <<>>, !.retried = FALSE]
AppendBoundary(c, n, id, user) ==
    [c EXCEPT !.n = n, !.rev = @ + 1,
              !.bounds = Append(@, Boundary(id, n, c.rev + 1, user))]

Inactive == phase \in {"idle", "stopped", "saveFailed"}
CanStart == Inactive /\ live.req = 0 /\ live.cpN = 0 /\ requests < MaxRequests

Send == /\ CanStart
        /\ Commit([live EXCEPT !.user = nextId, !.tail = nextId, !.req = nextId], "running")
        /\ nextId' = nextId + 1
        /\ requests' = requests + 1
        /\ UNCHANGED <<maintenance, reloads, failures>>

Continue == /\ CanStart
            /\ phase = "stopped"
            /\ live.user > 0
            /\ Commit([live EXCEPT !.req = live.user], "running")
            /\ requests' = requests + 1
            /\ UNCHANGED <<nextId, maintenance, reloads, failures>>

Calls(c) == Len(c.calls)
EffectsDone(c) == \A idx \in 1..Len(c.calls): c.calls[idx].status = "done"
OutcomeCount(c) == IF c.cpN = 0 THEN c.n + 2 ELSE c.cpN + Calls(c) + 1

\* An outcome and its required save are split at the in-memory completed boundary. The store may fail, leaving that completion available for a retry.
ProviderResponse ==
    /\ phase = "running" /\ EffectsDone(live)
    /\ live' = ClearRequest(AppendBoundary([live EXCEPT !.tail = nextId], OutcomeCount(live), nextId, live.user))
    /\ phase' = "finishing"
    /\ nextId' = nextId + 1
    /\ UNCHANGED <<disk, requests, maintenance, reloads, failures, badSave>>

AllCallKinds(k) ==
    { [idx \in 1..k |-> "effect"],
      [idx \in 1..k |-> IF idx = k THEN "question" ELSE "effect"] }

ToolGroup ==
    /\ phase = "running" /\ live.cpN = 0
    /\ \E k \in 1..MaxCalls:
           \E kinds \in AllCallKinds(k):
               LET calls == [idx \in 1..k |-> [kind |-> kinds[idx], status |-> "pending"]]
               IN Commit([live EXCEPT !.cpN = live.n + 2, !.calls = calls, !.tail = nextId], "running")
    /\ nextId' = nextId + 1
    /\ UNCHANGED <<requests, maintenance, reloads, failures>>

EffectStart ==
    /\ phase = "running" /\ live.cpN > 0
    /\ \E idx \in 1..Len(live.calls):
           /\ live.calls[idx].status = "pending"
           /\ live.calls[idx].kind = "effect"
              \/ ~\E j \in 1..Len(live.calls):
                     live.calls[j].kind = "question" /\ live.calls[j].status = "admitted"
           /\ Commit([live EXCEPT !.calls[idx].status = "admitted"], "running")
    /\ UNCHANGED <<nextId, requests, maintenance, reloads, failures>>

EffectFinish ==
    /\ IF phase = "running"
       THEN \E idx \in 1..Len(live.calls):
                /\ live.calls[idx].kind = "effect"
                /\ live.calls[idx].status = "admitted"
                /\ Commit([live EXCEPT !.calls[idx].status = "done"], "running")
       ELSE /\ phase = "answered"
            /\ \E idx \in 1..Len(live.calls):
                   /\ live.calls[idx].kind = "question"
                   /\ live.calls[idx].status = "admitted"
                   /\ Commit([live EXCEPT !.calls[idx].status = "done"], "running")
    /\ UNCHANGED <<nextId, requests, maintenance, reloads, failures>>

QuestionPending ==
    /\ phase = "running"
    /\ \E idx \in 1..Len(live.calls):
           live.calls[idx].kind = "question" /\ live.calls[idx].status = "admitted"
    /\ phase' = "question"
    /\ UNCHANGED <<live, disk, nextId, requests, maintenance, reloads, failures, badSave>>

QuestionAnswer == /\ phase = "question"
                  /\ phase' = "answered"
                  /\ UNCHANGED <<live, disk, nextId, requests, maintenance, reloads, failures, badSave>>

ReusedTurn(c) == c.req > 0 /\ Len(c.bounds) > 0 /\ c.req <= Last(c.bounds).id

\* The #5236 fix: preserve the existing exact display boundary if the new request refers to an earlier (or equal) user entry. When an active tool checkpoint exists (c.cpN > 0), keep c.req non-zero until Reconcile settles the checkpoint and clears both req and cpN atomically.
Interrupt(c) ==
    IF c.req = 0 THEN c
    ELSE LET n == c.n + 1
         IN [c EXCEPT !.n = n, !.rev = @ + 1,
                     !.req = IF c.cpN = 0 THEN 0 ELSE @,
                     !.retried = FALSE,
                     !.bounds = IF PreserveEarlierBoundary /\ ReusedTurn(c)
                                THEN @ ELSE Append(@, Boundary(c.req, n, c.rev + 1, c.user))]

Stop == /\ phase \in {"running", "question", "answered", "effectFailed"}
        /\ CASE phase = "effectFailed" ->
                   /\ live' = [Interrupt(live) EXCEPT !.tail = nextId]
                   /\ phase' = "blocked"
                   /\ nextId' = nextId + 1
             [] live.cpN = 0 ->
                   /\ live' = [Interrupt(live) EXCEPT !.tail = nextId]
                   /\ phase' = "stopped"
                   /\ nextId' = nextId + 1
             [] OTHER ->
                   /\ live' = Interrupt(live)
                   /\ phase' = "stopping"
                   /\ UNCHANGED nextId
        /\ UNCHANGED <<disk, requests, maintenance, reloads, failures, badSave>>

\* When tool effect admission or storage fails, the provider loop emits the error and ends the turn without a valid outcome; Session preserves the checkpoint and its owning request until reload.
ProviderAbort ==
    /\ phase = "effectFailed"
    /\ live' = [Interrupt(live) EXCEPT !.tail = nextId]
    /\ phase' = "blocked"
    /\ nextId' = nextId + 1
    /\ UNCHANGED <<disk, requests, maintenance, reloads, failures, badSave>>

\* Reconciliation uses the checkpoint's model messages, not the interrupted prompt count, and appends one result for every call (completed, indeterminate or not executed). It MUST allocate the fresh display boundary ID c.tail (strictly greater than all prior boundary IDs, never colliding with or clamping to an earlier boundary), clearing req and cpN atomically.
Reconciled(c) == ClearRequest(AppendBoundary(c, c.cpN + Calls(c), c.tail, c.user))
Reconcile ==
    /\ phase = "stopping" /\ live.cpN > 0
    /\ LET candidate == Reconciled(live)
       IN IF Valid(candidate)
          THEN /\ disk' = candidate
               /\ live' = [candidate EXCEPT !.tail = nextId]
               /\ phase' = "stopped"
               /\ UNCHANGED badSave
          ELSE /\ badSave' = TRUE
               /\ UNCHANGED <<live, disk, phase>>
    /\ nextId' = nextId + 1
    /\ UNCHANGED <<requests, maintenance, reloads, failures>>

\* Successful retries after a failed completion return to idle.
Save == /\ phase \in {"finishing", "saveFailed"}
        /\ Commit(live, "idle")
        /\ UNCHANGED <<nextId, requests, maintenance, reloads, failures>>

\* One transient failure: the prior durable snapshot survives. Effect admission or tool storage failure records entry.failure, so Stop or ProviderAbort skips reconciliation and retains the checkpoint with its owning request until reload. A reconciliation save failure also blocks until reload.
EffectAdmissionOrStorage ==
    \/ /\ phase = "running"
       /\ \E idx \in 1..Len(live.calls): live.calls[idx].status \in {"pending", "admitted"}
    \/ /\ phase = "answered"
       /\ \E idx \in 1..Len(live.calls): live.calls[idx].kind = "question" /\ live.calls[idx].status = "admitted"

FailSave ==
    /\ failures < MaxFailures
    /\ phase \in {"finishing", "stopping"} \/ (phase = "stopped" /\ live # disk) \/ EffectAdmissionOrStorage
    /\ CASE phase = "finishing" -> /\ phase' = "saveFailed" /\ UNCHANGED <<live, nextId>>
         [] phase = "stopping" -> /\ live' = [live EXCEPT !.tail = nextId]
                                  /\ nextId' = nextId + 1
                                  /\ phase' = "blocked"
         [] EffectAdmissionOrStorage -> /\ phase' = "effectFailed" /\ UNCHANGED <<live, nextId>>
         [] OTHER -> UNCHANGED <<live, nextId, phase>>
    /\ failures' = failures + 1
    /\ UNCHANGED <<disk, requests, maintenance, reloads, badSave>>

\* Stop returns before the ordinary transcript save, so this can race with Send, Continue, compaction and reload. A successful reconciliation also schedules a save for the subsequent Stop notice.
SaveStopped == /\ phase = "stopped" /\ live # disk
               /\ Commit(live, "stopped")
               /\ UNCHANGED <<nextId, requests, maintenance, reloads, failures>>

CanMaintain == Inactive /\ live.req = 0 /\ live.cpN = 0 /\ maintenance < MaxMaintenance

Compacted(c, n) ==
    LET bounds == IF Len(c.bounds) = 0 \/ (n = 0 /\ DropEmptyBoundary)
                  THEN <<>> ELSE <<Boundary(Last(c.bounds).id, n, c.rev + 1, Last(c.bounds).user)>>
    IN [c EXCEPT !.n = n, !.bounds = bounds, !.rev = @ + 1]

Compact ==
    /\ CanMaintain /\ live.n > 0
    /\ \E n \in 0..1: Commit(Compacted(live, n), phase)
    /\ maintenance' = maintenance + 1
    /\ UNCHANGED <<nextId, requests, reloads, failures>>

\* Successful overflow recovery after a provider error (not a successful ProviderResponse). An interrupted request is persisted and any completed tool group reconciled before compaction installs a nonempty context and dispatches Continue.
OverflowRetry ==
    /\ phase = "running" /\ EffectsDone(live) /\ ~live.retried
    /\ (live.n > 0 \/ live.cpN > 0) /\ requests < MaxRequests /\ maintenance < MaxMaintenance
    /\ LET interrupted == Interrupt(live)
           settled == IF live.cpN = 0 THEN interrupted ELSE Reconciled(interrupted)
           candidate == [Compacted(settled, 1) EXCEPT !.req = live.user, !.retried = TRUE]
       IN IF Valid(interrupted) /\ Valid(settled)
          THEN Commit(candidate, "running")
          ELSE /\ badSave' = TRUE /\ UNCHANGED <<live, disk, phase>>
    /\ requests' = requests + 1
    /\ maintenance' = maintenance + 1
    /\ UNCHANGED <<nextId, reloads, failures>>

BranchAt ==
    /\ CanMaintain
    /\ \E i \in 1..Len(live.bounds):
           LET b == live.bounds[i]
           IN Commit([live EXCEPT !.branch = [exists |-> TRUE, n |-> live.n, rev |-> live.rev,
                                              bounds |-> live.bounds, user |-> live.user, tail |-> live.tail],
                                  !.n = b.count, !.bounds = SubSeq(@, 1, i), !.rev = @ + 1,
                                  !.user = b.user, !.tail = b.id], phase)
    /\ maintenance' = maintenance + 1
    /\ UNCHANGED <<nextId, requests, reloads, failures>>

SwitchBranch ==
    /\ CanMaintain /\ live.branch.exists
    /\ Commit([live EXCEPT !.n = live.branch.n, !.bounds = live.branch.bounds, !.rev = @ + 1,
                            !.user = live.branch.user, !.tail = live.branch.tail], phase)
    /\ maintenance' = maintenance + 1
    /\ UNCHANGED <<nextId, requests, reloads, failures>>

\* Reload abstracts process loss followed by opening the last durable record. Explicit error recovery from blocked or effectFailed never depends on voluntary reload budget; optional reloads also explore discarding a dirty completion/stop or losing a request at any provider/tool stage. Loaded active checkpoints are reconciled directly, not interrupted first (session.ex:15292-15348).
Reload ==
    /\ phase \in {"blocked", "effectFailed"} \/ (reloads < MaxReloads /\ phase # "restoring")
    /\ live' = disk
    /\ phase' = IF disk.req = 0 /\ disk.cpN = 0 THEN "idle" ELSE "restoring"
    /\ reloads' = IF phase \in {"blocked", "effectFailed"} THEN reloads ELSE reloads + 1
    /\ UNCHANGED <<disk, nextId, requests, maintenance, failures, badSave>>

Restore ==
    /\ phase = "restoring"
    /\ Commit(IF live.cpN = 0 THEN Interrupt(live) ELSE Reconciled(live), "idle")
    /\ UNCHANGED <<nextId, requests, maintenance, reloads, failures>>

\* An idle session or a stopped session whose interrupted state and stop notice are durably saved (live = disk) with no active request or unresolved checkpoint is settled. A failed save, pending reconciliation, effect failure, blocked state, or unsaved stop notice is not settled until recovered or saved.
Settled == phase \in {"idle", "stopped"} /\ live.req = 0 /\ live.cpN = 0 /\ live = disk
Quiesce == Settled /\ UNCHANGED vars

NonStop == Send \/ Continue \/ OverflowRetry \/ ProviderResponse \/ ProviderAbort \/ ToolGroup
           \/ EffectStart \/ EffectFinish \/ QuestionPending \/ QuestionAnswer \/ Reconcile
           \/ Save \/ FailSave \/ SaveStopped \/ Compact \/ BranchAt \/ SwitchBranch
           \/ Reload \/ Restore \/ Quiesce
Next == NonStop \/ Stop

\* A witness for the historical bug with the second admitted request stopped while a question is waiting. Restrict only the bug witness, never the must-pass spec.
QuestionTraceNext == NonStop \/ ((requests # 2 \/ phase = "question") /\ Stop)

\* Provider/tool replies, provider abort on effect failure, question answers, reconciliation, durable saves, and explicit error reload recovery must eventually happen when enabled. User Stop and Send/Continue remain unconstrained user choices.
Advance == ProviderResponse \/ ProviderAbort \/ EffectStart \/ EffectFinish \/ QuestionPending
           \/ QuestionAnswer \/ Reconcile \/ Save \/ SaveStopped \/ Restore
Recover == phase \in {"blocked", "effectFailed"} /\ Reload
Spec == Init /\ [][Next]_vars /\ WF_vars(Advance) /\ WF_vars(Recover)

Progress == []<>Settled
CanUnblock == ~Settled => ENABLED (Advance \/ Recover)

PrefixOf(s, t) == Len(s) <= Len(t) /\ SubSeq(t, 1, Len(s)) = s

ReconcilePreservesPrefix(before, after) ==
    /\ Len(after) = Len(before) + 1
    /\ PrefixOf(before, after)
    /\ (Len(before) > 0 => Last(after).id > Last(before).id)

BranchPreservesBoundaries(before, after, br) ==
    /\ br.exists
    /\ br.bounds = before
    /\ PrefixOf(after, before)
    /\ Len(after) \in 1..Len(before)

\* Boundary transcript_ids are strictly increasing (<), so duplicate IDs fail ValidBoundaries and SaveCandidatesValid loudly. PreservedReusedBoundary additionally ensures interrupting/reconciling a reused turn never alters or collides with earlier boundaries across Stop, ProviderAbort, Reconcile, Restore, and BranchAt.
PreservedReusedBoundary ==
    [][ /\ ((Stop \/ ProviderAbort \/ (Restore /\ live.cpN = 0)) /\ ReusedTurn(live)) => live'.bounds = live.bounds
        /\ (((phase = "stopping" /\ phase' = "stopped") \/ (phase = "restoring" /\ phase' = "idle" /\ live.cpN > 0)) /\ ~badSave')
               => ReconcilePreservesPrefix(live.bounds, live'.bounds)
        /\ (live'.branch.exists /\ live'.branch.rev # live.branch.rev /\ ~badSave')
               => BranchPreservesBoundaries(live.bounds, live'.bounds, live'.branch)
      ]_vars

=============================================================================
