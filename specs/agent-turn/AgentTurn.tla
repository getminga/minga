----------------------------- MODULE AgentTurn -----------------------------
(*
The session continuation protocol after #5236 (dc596e445). A user entry's transcript ID is NOT a request ID: Continue appends a model prompt but no display user entry. A completed response can therefore have a boundary later than the next request's turn ID.

This model pairs with specs/agent-session-lifecycle/AgentSessionLifecycle.tla: AgentTurn covers canonical vs display boundary ordering (strictly increasing boundary IDs, counts, and revisions), turn admission, interruption and Continue ID reuse, multi-call mixed-status tool checkpoint reconciliation, compaction, branching, overflow retry, durable save/reload recovery, and save-candidate validation. AgentSessionLifecycle models Session resource ownership across subsystems (provider leases/timers, persistence debounce, connection setup op_ref fencing, dispatch assessment and single-tool admission gating, and job/child ledgers).

Action                                 | Elixir owner (paths relative to lib/minga_agent/)
---------------------------------------+--------------------------------------------------
Send, Continue                         | session.ex:8306 admit_prompt, :6611 continue_target, :6623 resume_stopped_request, :8294 continue_turn, :6483 continue_provider_request, :12391 admit_provider_request, :12463 commit_admitted_request, :12490 request_turn_id; session/continuation.ex:429 begin_request; session/turn_execution.ex:301 begin_turn
OverflowRetry                          | session.ex:16936 note_overflow, :6987 apply_provider_outcome, :6692 complete_provider_turn, :16945 recover_overflow, :16683 finish_compaction, :16985 retry_after_overflow, :16992 dispatch_overflow_retry, :6483 continue_provider_request, :12490 request_turn_id
ProviderResponse                       | session.ex:6692 complete_provider_turn, :6987 apply_provider_outcome, :7040 boundary_transcript_id; session/continuation.ex:511 complete
StartToolGroup, NextToolGroup          | session.ex:3712 session_call(:checkpoint_tool_group); session/continuation.ex:1143 checkpoint_tool_group; providers/native.ex:2272 checkpoint_tool_group
ToolStart                              | providers/native.ex:2256 emit_tool_starts; session.ex:7746 append_tool_start; session/turn_execution.ex:442 tool_started
EffectStart                            | session.ex:3841 session_call(:admit_tool_effect), :4348 start_tool_invocation, :4197 admit_tool_effect_capture; session/continuation.ex:1359 admit_tool_effect; session/turn_execution.ex:442 tool_started; tool/context.ex:133 for_tool_call, :168 file_mutation_options, :217 capture_file, :247 conditional_mutate; tool_router.ex:56 capture_file, :74 conditional_mutate
EffectFinish                           | session.ex:3871 session_call(:complete_tool_effect); session/continuation.ex:1384 complete_tool_effect; session/turn_execution.ex:463 tool_completed
QuestionPending                        | session.ex:4524 install_pending_question; session/turn_execution.ex:331 request_question
QuestionAnswer                         | session.ex:4549 respond_to_question, :4566 deliver_question_answer; session/turn_execution.ex:346 resolve_question
Stop                                   | session.ex:6558 abort_turn, :6804 stop_active_turn, :12508 cancel_provider_request (skips interrupt_request on effect failure), :4591 interrupt_question; session/continuation.ex:562 interrupt_request; session/turn_execution.ex:1181 stop
Reconcile                              | session.ex:7086 finish_interrupted_checkpoint_reconciliation; session/continuation.ex:1633 reconcile_interrupted
Compact                                | session.ex:16732 install_compaction; compaction.ex:583 install, :605 install_native; session/continuation.ex:836 replace_messages
BranchAt                               | session.ex:3663 session_call(:branch_at), :5562 reply_to_branch_at; session/transcript.ex:579 branch_at; session/continuation.ex:739 branch_at
SwitchBranch                           | session.ex:3696 session_call(:switch_branch), :5660 reply_to_switch_branch; session/transcript.ex:605 switch_branch; session/continuation.ex:790 switch_branch
Reload, Restore                        | session.ex:2866 session_call(:load_session), :15696-15752 reconcile_loaded_checkpoint; session_store.ex:1765 load_recoverable
Save, SaveStopped, FailSave            | session.ex:6406 save_session, :7286 persist_completed_boundary, :7300 persist_boundary_candidate, :14402 recover_durable_retry, :14429 commit_effect_snapshot; session/persistence.ex:118 saved, :135 failed; session_store.ex:151 save, :509 commit_conversation, :1282 encode_record, :1600 validate_record_facts, :2661 ContinuationCodec.decode; session/continuation_codec.ex:163 encode, :188 decode
Effect admission/storage FailSave, ProviderAbort | providers/native.ex:2238-2252 checkpoint_tool_group failure, :2884,3366 tool_storage_failed, :4212 reported_error, :4223 error_event; session.ex:3712-3723 session_call(:checkpoint_tool_group), :3833 session_call(:tool_storage_failed), :4176 record_tool_storage_failure, :4197 admit_tool_effect_capture, :4348 start_tool_invocation, :6692 complete_provider_turn, :6987 apply_provider_outcome, :7062 reconcile_interrupted_checkpoint (entry.failure skips reconciliation), :8317 admit_prompt (rejects Send); tool/context.ex:217 capture_file, :247 conditional_mutate; tool_router.ex:56 capture_file, :74 conditional_mutate
Quiesce                                | settled Session (idle or durably saved stopped state) awaiting another user input

Only counts of canonical model messages are needed for ordering. Display entry IDs are positions in the active transcript (`entries`), with gaps abstracted away: Send creates one user entry, ProviderResponse creates a final response entry, Stop and ProviderAbort add a stop or error entry, and checkpoint_tool_group commits a tool checkpoint synchronously without creating a display entry (`cpTail = 0`). ToolStart asynchronously adds a display entry to `live.entries` and sets `cpTail` without committing to disk until the next synchronous Commit (EffectStart, EffectFinish, or NextToolGroup). Consequently, Stop or Reload can win the race before the first ToolStart (or before ToolStart reaches disk), so Reconcile and Restore must attach every new boundary to a selectable display entry in `entries` (`cpTail` if already present, or a freshly materialized display entry otherwise). A request can advance through up to MaxGroups successive tool groups (StartToolGroup when `cpN = 0`, then NextToolGroup replacing an all-completed checkpoint with `cpN + Calls + 1` and resetting `cpTail = 0`), each containing 1..MaxCalls calls (each an ordinary effect or a question) that can advance independently to mixed completed, admitted, and pending states. Each request, tool group commit, and tool effect admission or completion persists synchronously via Commit; failed persistence on StartToolGroup or NextToolGroup returns `:tool_checkpoint_failed` (`FailSave`) without starting new calls, retains the pre-attempt state (including the last good completed Group 1 checkpoint on Group 2 replacement failure), and enters effectFailed for ProviderAbort, Stop, or Reload recovery. On Stop or ProviderAbort after effect failure (`effectFailed`), Session revokes live execution authority and closes new admissions (`phase = "blocked"`) while preserving the continuation and retained durable request (even when `cpN = 0`) until explicit Reload restores durable state. Pending question/answer delivery is runtime state; a reload does not deliver an answer or replay a call. No payload, provider identity, concurrent tool groups, queue, prefix epoch, or artifact semantics are modeled.

A branch snapshots the original message count, snapshot revision, exact boundaries, visible display entry set, and last user/display positions; BranchAt truncates `entries` to IDs up to the selected boundary while accumulating `savedBranchIds` across all branches created in the session so boundary freshness checks cover both the active prefix and all saved branches. The allocator's high-water mark stays strictly monotone across branches. The extra `user` field on a boundary is ghost data for restoring the last visible user position. These abstractions retain the distinction between display and model history, strict boundary ID uniqueness and selectability, empty compaction, and reuse of earlier turn IDs.

User Continue requires a stopped request; maintenance operations (Compact, BranchAt, SwitchBranch) clear the stopped continuation to idle so work after compaction or branching always starts with a fresh Send rather than continuing the pre-maintenance request. OverflowRetry abstracts the successful provider-error, interruption/reconciliation, compaction, and retry path as one transition, consuming both a maintenance operation and a request admission. It does not follow a successful provider response or an ordinary save failure. The `retried` field is ghost runtime data; the retry cannot itself trigger another overflow retry. Normal compaction installs at least a summary message; the zero-count Compact case deliberately also exercises the replace_messages/2 API contract for an empty replacement.

Bounds count request admissions (including Continue), maintenance operations (compact, branch, and switch), voluntary reloads, transient write failures, maximum calls per tool group, and maximum successive tool groups per request. A user can Stop any active turn, including on the final bounded request, without being blocked by request bounds. User Stop is never required for liveness: after an effect storage failure, the provider loop reports the error and ends the turn (ProviderAbort) or explicit error recovery reloads the retained checkpoint, even after the voluntary reload budget is spent. Progress is conditional on weak fairness for pending question answers (`QuestionAnswer` in `Advance`) and eventual explicit `Reload` (`Recover` in `"blocked"` and `"effectFailed"`); the protocol does not promise independent recovery once a session is blocked. The model assumes a writable conversation, a working provider that supports Continue, and eventual successful storage.
*)
EXTENDS Naturals, Sequences

CONSTANTS MaxRequests, MaxMaintenance, MaxReloads, MaxFailures, MaxCalls, MaxGroups,
          PreserveEarlierBoundary, DropEmptyBoundary, AtomicReconcileDisk,
          PreserveEffectFailureRequest, GuardEffectFailureOnStop

VARIABLES live, disk, phase, nextId, requests, maintenance, reloads, failures, badSave
vars == <<live, disk, phase, nextId, requests, maintenance, reloads, failures, badSave>>

NoBranch == [exists |-> FALSE, n |-> 0, rev |-> 0, bounds |-> <<>>,
             entries |-> {}, user |-> 0, tail |-> 0]
Empty == [n |-> 0, rev |-> 0, bounds |-> <<>>, entries |-> {}, user |-> 0, tail |-> 0,
          req |-> 0, cpN |-> 0, calls |-> <<>>, cpTail |-> 0, groups |-> 0,
          retried |-> FALSE, branch |-> NoBranch, savedBranchIds |-> {}]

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

\* Continuation.validate_boundaries/3, valid_boundary?/3, ordered_boundary?/2 (continuation.ex:1773-1809).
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

AllPriorBoundaryIds(c) ==
    {c.bounds[i].id : i \in 1..Len(c.bounds)}
    \cup (IF c.branch.exists THEN {c.branch.bounds[i].id : i \in 1..Len(c.branch.bounds)} ELSE {})
    \cup c.savedBranchIds

StrictlyFreshBoundaryId(id, before) ==
    \A prev \in AllPriorBoundaryIds(before): id > prev

\* Every boundary MUST resolve to a transcript display entry so BranchAt can always select it.
BoundariesSelectable(c) ==
    /\ \A i \in 1..Len(c.bounds): c.bounds[i].id \in c.entries
    /\ c.branch.exists => \A i \in 1..Len(c.branch.bounds): c.branch.bounds[i].id \in c.branch.entries

\* validate_branches/1, validate_branch_snapshot/2, valid_branch_boundaries?/2 (continuation.ex:1813-1851), and validate_active_request/4 (continuation.ex:1078-1102).
\* Branch boundary revisions MUST validate against BOTH the branch's own monotonic bounds AND the continuation revision bound c.rev. Any active tool checkpoint MUST retain its owning req > 0 (no orphan {req = 0, cpN > 0} in live or saved state).
Valid(c) ==
    /\ ValidBoundaries(c.bounds, c.n, c.rev)
    /\ BoundariesSelectable(c)
    /\ IF c.branch.exists
       THEN /\ c.branch.rev > 0
            /\ c.branch.rev <= c.rev
            /\ ValidBoundaries(c.branch.bounds, c.branch.n, c.branch.rev)
            /\ ValidBoundaries(c.branch.bounds, c.branch.n, c.rev)
       ELSE c.branch = NoBranch
    /\ (c.cpN = 0) <=> (c.calls = <<>>)
    /\ (c.cpN = 0) => (c.cpTail = 0 /\ c.groups = 0)
    /\ (c.cpN > 0) => /\ c.cpN > c.n
                       /\ Len(c.calls) \in 1..MaxCalls
                       /\ c.groups \in 1..MaxGroups
                       /\ c.req > 0
                       /\ (c.cpTail > 0 => c.cpTail \in c.entries)

ContinuationValid == Valid(live)
SavedContinuationValid == Valid(disk)
SaveCandidatesValid == ~badSave
BoundaryIdsFresh ==
    /\ \A prev \in AllPriorBoundaryIds(live): prev < nextId
    /\ \A prev \in AllPriorBoundaryIds(disk): prev < nextId
    /\ (live.tail > 0) => live.tail < nextId
    /\ (live.cpN > 0 /\ live.cpTail > 0) =>
           /\ live.cpTail < nextId
           /\ \A prev \in AllPriorBoundaryIds(live): prev < live.cpTail

\* SessionStore validates the candidate before replacing disk. Keep a ghost bit for a rejected candidate so the invariant cannot pass merely because the store rejected an invalid record.
Commit(c, p) ==
    IF Valid(c)
    THEN /\ live' = c /\ disk' = c /\ phase' = p /\ UNCHANGED badSave
    ELSE /\ badSave' = TRUE /\ UNCHANGED <<live, disk, phase>>

ClearRequest(c) == [c EXCEPT !.req = 0, !.cpN = 0, !.calls = <<>>, !.cpTail = 0, !.groups = 0, !.retried = FALSE]
AppendBoundary(c, n, id, user) ==
    [c EXCEPT !.n = n, !.rev = @ + 1,
              !.bounds = Append(@, Boundary(id, n, c.rev + 1, user))]

Inactive == phase \in {"idle", "stopped", "saveFailed"}
CanStart == Inactive /\ live.req = 0 /\ live.cpN = 0 /\ requests < MaxRequests

Send == /\ CanStart
        /\ Commit([live EXCEPT !.user = nextId, !.tail = nextId, !.entries = @ \cup {nextId},
                               !.req = nextId, !.cpTail = 0, !.groups = 0], "running")
        /\ nextId' = nextId + 1
        /\ requests' = requests + 1
        /\ UNCHANGED <<maintenance, reloads, failures>>

Continue == /\ CanStart
            /\ phase = "stopped"
            /\ live.user > 0
            /\ Commit([live EXCEPT !.req = live.user, !.cpTail = 0, !.groups = 0], "running")
            /\ requests' = requests + 1
            /\ UNCHANGED <<nextId, maintenance, reloads, failures>>

Calls(c) == Len(c.calls)
EffectsDone(c) == \A idx \in 1..Len(c.calls): c.calls[idx].status = "done"
OutcomeCount(c) == IF c.cpN = 0 THEN c.n + 2 ELSE c.cpN + Calls(c) + 1

\* An outcome and its required save are split at the in-memory completed boundary. The store may fail, leaving that completion available for a retry.
ProviderResponse ==
    /\ phase = "running" /\ EffectsDone(live)
    /\ live' = ClearRequest(AppendBoundary([live EXCEPT !.tail = nextId, !.entries = @ \cup {nextId}],
                                           OutcomeCount(live), nextId, live.user))
    /\ phase' = "finishing"
    /\ nextId' = nextId + 1
    /\ UNCHANGED <<disk, requests, maintenance, reloads, failures, badSave>>

AllCallKinds(k) ==
    { [idx \in 1..k |-> "effect"],
      [idx \in 1..k |-> IF idx = k THEN "question" ELSE "effect"] }
NewCalls(k, kinds) == [idx \in 1..k |-> [kind |-> kinds[idx], status |-> "pending"]]

\* Synchronous checkpoint_tool_group writes disk without creating a transcript display entry (`cpTail = 0`).
StartToolGroup ==
    /\ phase = "running" /\ live.cpN = 0 /\ live.groups < MaxGroups
    /\ \E k \in 1..MaxCalls:
           \E kinds \in AllCallKinds(k):
               Commit([live EXCEPT !.cpN = live.n + 2, !.calls = NewCalls(k, kinds),
                                   !.cpTail = 0, !.groups = 1], "running")
    /\ UNCHANGED <<nextId, requests, maintenance, reloads, failures>>

\* Once all effects in a checkpoint complete, the next model round may replace the checkpoint with a second tool group before Stop, failure, or reload.
NextToolGroup ==
    /\ phase = "running" /\ live.cpN > 0 /\ EffectsDone(live) /\ live.groups < MaxGroups
    /\ \E k \in 1..MaxCalls:
           \E kinds \in AllCallKinds(k):
               Commit([live EXCEPT !.cpN = live.cpN + Calls(live) + 1, !.calls = NewCalls(k, kinds),
                                   !.cpTail = 0, !.groups = live.groups + 1], "running")
    /\ UNCHANGED <<nextId, requests, maintenance, reloads, failures>>

ToolGroup == StartToolGroup \/ NextToolGroup

\* Async ToolStart creates the display entry in live transcript only (`entries`, `cpTail`, `tail`) without committing to disk.
ToolStart ==
    /\ phase \in {"running", "question", "answered"}
    /\ live.cpN > 0 /\ live.cpTail = 0
    /\ live' = [live EXCEPT !.entries = @ \cup {nextId}, !.cpTail = nextId, !.tail = nextId]
    /\ nextId' = nextId + 1
    /\ UNCHANGED <<disk, phase, requests, maintenance, reloads, failures, badSave>>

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

\* After an effect or checkpoint persistence failure, Stop and ProviderAbort revoke live execution and close new admissions while preserving the continuation and its retained durable request (even when cpN = 0) until Reload restores durable state.
EffectFailureAbort(c) ==
    LET base == IF PreserveEffectFailureRequest THEN c ELSE Interrupt(c)
    IN [base EXCEPT !.tail = nextId, !.entries = @ \cup {nextId}]

Stop == /\ phase \in {"running", "question", "answered", "effectFailed"}
        /\ CASE (GuardEffectFailureOnStop /\ phase = "effectFailed") ->
                   /\ live' = EffectFailureAbort(live)
                   /\ phase' = "blocked"
                   /\ nextId' = nextId + 1
             [] live.cpN = 0 ->
                   /\ live' = [Interrupt(live) EXCEPT !.tail = nextId, !.entries = @ \cup {nextId}]
                   /\ phase' = "stopped"
                   /\ nextId' = nextId + 1
             [] OTHER ->
                   /\ live' = Interrupt(live)
                   /\ phase' = "stopping"
                   /\ UNCHANGED nextId
        /\ UNCHANGED <<disk, requests, maintenance, reloads, failures, badSave>>

\* When tool effect admission, storage, or checkpoint persistence fails, the provider loop emits the error and ends the turn without a valid outcome; Session closes live execution while preserving the retained request and any checkpoint until reload.
ProviderAbort ==
    /\ phase = "effectFailed"
    /\ live' = EffectFailureAbort(live)
    /\ phase' = "blocked"
    /\ nextId' = nextId + 1
    /\ UNCHANGED <<disk, requests, maintenance, reloads, failures, badSave>>

\* Reconciliation uses the checkpoint's model messages, not the interrupted prompt count, and appends one result for every call (completed, indeterminate or not executed). It MUST attach the new boundary to a selectable display entry (`cpTail` if ToolStart arrived, otherwise a newly materialized display entry) whose ID is strictly greater than all prior active and saved branch boundaries, clearing req and cpN atomically.
Reconciled(c, bId) ==
    ClearRequest(AppendBoundary([c EXCEPT !.entries = @ \cup {bId}, !.tail = bId],
                                c.cpN + Calls(c), bId, c.user))
Reconcile ==
    /\ phase = "stopping" /\ live.cpN > 0
    /\ LET bId == IF live.cpTail > 0 THEN live.cpTail ELSE nextId
           stopId == IF live.cpTail > 0 THEN nextId ELSE nextId + 1
           stepIds == IF live.cpTail > 0 THEN 1 ELSE 2
           candidate == Reconciled(live, bId)
       IN /\ IF Valid(candidate)
             THEN /\ disk' = IF AtomicReconcileDisk THEN candidate ELSE disk
                  /\ live' = [candidate EXCEPT !.tail = stopId, !.entries = @ \cup {stopId}]
                  /\ phase' = "stopped"
                  /\ UNCHANGED badSave
             ELSE /\ badSave' = TRUE
                  /\ UNCHANGED <<live, disk, phase>>
          /\ nextId' = nextId + stepIds
    /\ UNCHANGED <<requests, maintenance, reloads, failures>>

\* Successful retries after a failed completion return to idle.
Save == /\ phase \in {"finishing", "saveFailed"}
        /\ Commit(live, "idle")
        /\ UNCHANGED <<nextId, requests, maintenance, reloads, failures>>

\* One transient failure (known write refusal where the prior durable snapshot survives; post-rename commit uncertainty is outside this model). Effect admission, tool storage, or checkpoint commit failure (`:tool_checkpoint_failed` on StartToolGroup or NextToolGroup) retains the last durable checkpoint without starting new calls, entering effectFailed until Stop, ProviderAbort, or Reload recovery. A reconciliation save failure also blocks until reload.
EffectAdmissionOrStorage ==
    \/ /\ phase = "running"
       /\ \E idx \in 1..Len(live.calls): live.calls[idx].status \in {"pending", "admitted"}
    \/ /\ phase = "answered"
       /\ \E idx \in 1..Len(live.calls): live.calls[idx].kind = "question" /\ live.calls[idx].status = "admitted"

FailStartToolGroup ==
    phase = "running" /\ live.cpN = 0 /\ live.groups < MaxGroups

FailNextToolGroup ==
    phase = "running" /\ live.cpN > 0 /\ EffectsDone(live) /\ live.groups < MaxGroups

FailSave ==
    /\ failures < MaxFailures
    /\ \/ phase \in {"finishing", "stopping"}
       \/ EffectAdmissionOrStorage
       \/ FailStartToolGroup
       \/ FailNextToolGroup
    /\ CASE phase = "finishing" -> /\ phase' = "saveFailed" /\ UNCHANGED <<live, nextId>>
         [] phase = "stopping" -> /\ live' = [live EXCEPT !.tail = nextId, !.entries = @ \cup {nextId}]
                                  /\ nextId' = nextId + 1
                                  /\ phase' = "blocked"
         [] (EffectAdmissionOrStorage \/ FailStartToolGroup \/ FailNextToolGroup) ->
               /\ phase' = "effectFailed" /\ UNCHANGED <<live, nextId>>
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
    /\ \E n \in 0..1: Commit(Compacted(live, n), "idle")
    /\ maintenance' = maintenance + 1
    /\ UNCHANGED <<nextId, requests, reloads, failures>>

\* Successful overflow recovery after a provider error (not a successful ProviderResponse). An interrupted request is persisted and any completed tool group reconciled before compaction installs a nonempty context and dispatches Continue.
OverflowRetry ==
    /\ phase = "running" /\ EffectsDone(live) /\ ~live.retried
    /\ (live.n > 0 \/ live.cpN > 0) /\ requests < MaxRequests /\ maintenance < MaxMaintenance
    /\ LET interrupted == Interrupt(live)
           bId == IF interrupted.cpTail > 0 THEN interrupted.cpTail ELSE nextId
           settled == IF live.cpN = 0 THEN interrupted ELSE Reconciled(interrupted, bId)
           candidate == [Compacted(settled, 1) EXCEPT !.req = live.user, !.retried = TRUE]
       IN /\ IF Valid(interrupted) /\ Valid(settled)
             THEN Commit(candidate, "running")
             ELSE /\ badSave' = TRUE /\ UNCHANGED <<live, disk, phase>>
          /\ nextId' = IF live.cpN > 0 /\ live.cpTail = 0 THEN nextId + 1 ELSE nextId
    /\ requests' = requests + 1
    /\ maintenance' = maintenance + 1
    /\ UNCHANGED <<reloads, failures>>

BranchAt ==
    /\ CanMaintain
    /\ \E i \in 1..Len(live.bounds):
           LET b == live.bounds[i]
           IN Commit([live EXCEPT !.branch = [exists |-> TRUE, n |-> live.n, rev |-> live.rev,
                                              bounds |-> live.bounds, entries |-> live.entries,
                                              user |-> live.user, tail |-> live.tail],
                                  !.savedBranchIds = @ \cup {live.bounds[j].id : j \in 1..Len(live.bounds)},
                                  !.n = b.count, !.bounds = SubSeq(@, 1, i), !.rev = @ + 1,
                                  !.entries = {id \in @ : id <= b.id},
                                  !.user = b.user, !.tail = b.id], "idle")
    /\ maintenance' = maintenance + 1
    /\ UNCHANGED <<nextId, requests, reloads, failures>>

SwitchBranch ==
    /\ CanMaintain /\ live.branch.exists
    /\ Commit([live EXCEPT !.n = live.branch.n, !.bounds = live.branch.bounds, !.rev = @ + 1,
                            !.entries = live.branch.entries,
                            !.user = live.branch.user, !.tail = live.branch.tail], "idle")
    /\ maintenance' = maintenance + 1
    /\ UNCHANGED <<nextId, requests, reloads, failures>>

\* Reload abstracts process loss followed by opening the last durable record. Explicit error recovery from blocked or effectFailed never depends on voluntary reload budget; optional reloads also explore discarding a dirty completion/stop or losing a request at any provider/tool stage. Loaded active checkpoints are reconciled directly, not interrupted first (session.ex:15696-15752).
Reload ==
    /\ phase \in {"blocked", "effectFailed"}
       \/ (reloads < MaxReloads /\ phase # "restoring" /\ (phase # "idle" \/ live # disk))
    /\ live' = disk
    /\ phase' = IF disk.req = 0 /\ disk.cpN = 0 THEN "idle" ELSE "restoring"
    /\ reloads' = IF phase \in {"blocked", "effectFailed"} THEN reloads ELSE reloads + 1
    /\ UNCHANGED <<disk, nextId, requests, maintenance, failures, badSave>>

Restore ==
    /\ phase = "restoring"
    /\ IF live.cpN = 0
       THEN /\ Commit(Interrupt(live), "idle")
            /\ UNCHANGED nextId
       ELSE LET bId == IF live.cpTail > 0 THEN live.cpTail ELSE nextId
            IN /\ Commit(Reconciled(live, bId), "idle")
               /\ nextId' = IF live.cpTail > 0 THEN nextId ELSE nextId + 1
    /\ UNCHANGED <<requests, maintenance, reloads, failures>>

\* An idle session or a stopped session whose interrupted state and stop notice are durably saved (live = disk) with no active request or unresolved checkpoint is settled. A failed save, pending reconciliation, effect failure, blocked state, or unsaved stop notice is not settled until recovered or saved.
Settled == phase \in {"idle", "stopped"} /\ live.req = 0 /\ live.cpN = 0 /\ live = disk
Quiesce == Settled /\ UNCHANGED vars

NonStop == Send \/ Continue \/ OverflowRetry \/ ProviderResponse \/ ProviderAbort
           \/ StartToolGroup \/ NextToolGroup \/ ToolStart
           \/ EffectStart \/ EffectFinish \/ QuestionPending \/ QuestionAnswer \/ Reconcile
           \/ Save \/ FailSave \/ SaveStopped \/ Compact \/ BranchAt \/ SwitchBranch
           \/ Reload \/ Restore \/ Quiesce
Next == NonStop \/ Stop

\* A witness for the historical bug with the second admitted request stopped while a question is waiting. Restrict only the bug witness, never the must-pass spec.
QuestionTraceNext == NonStop \/ ((requests # 2 \/ phase = "question") /\ Stop)

\* Provider/tool replies, provider abort on effect failure, reconciliation, durable saves, and restore recovery advance when enabled.
\* Progress is conditional: WF_vars(Advance) assumes any pending question eventually receives an answer (QuestionAnswer), and WF_vars(Recover) assumes blocked or effectFailed sessions eventually receive an explicit Reload rather than recovering independently while blocked.
\* User Stop, Send, Continue, and ToolStart remain unconstrained choices not required for liveness.
Advance == ProviderResponse \/ ProviderAbort \/ EffectStart \/ EffectFinish \/ QuestionPending
           \/ QuestionAnswer \/ Reconcile \/ Save \/ SaveStopped \/ Restore
Recover == phase \in {"blocked", "effectFailed"} /\ Reload
Spec == Init /\ [][Next]_vars /\ WF_vars(Advance) /\ WF_vars(Recover)

Progress == []<>Settled
CanUnblock == ~Settled => ENABLED (Advance \/ Recover)

EffectFailureClosed ==
    Send \/ Continue \/ OverflowRetry \/ ProviderResponse \/ ToolGroup \/ ToolStart
    \/ EffectStart \/ EffectFinish \/ QuestionPending \/ QuestionAnswer
    \/ Reconcile \/ Save \/ FailSave \/ SaveStopped \/ Compact \/ BranchAt
    \/ SwitchBranch \/ Restore \/ Quiesce

\* After an effect or checkpoint persistence failure, the retained durable request stays present (even when cpN = 0) while live execution and new admissions remain closed until Reload restores durable state.
EffectFailurePreservesRequest ==
    phase \in {"effectFailed", "blocked"} =>
        /\ live.req > 0
        /\ live.req = disk.req
        /\ ~ENABLED EffectFailureClosed
        /\ (phase = "blocked" => ~ENABLED (Stop \/ ProviderAbort))

PrefixOf(s, t) == Len(s) <= Len(t) /\ SubSeq(t, 1, Len(s)) = s

ReconcilePreservesPrefix(before, after) ==
    /\ Len(after) = Len(before) + 1
    /\ PrefixOf(before, after)
    /\ (Len(before) > 0 => Last(after).id > Last(before).id)

FreshAppendedBoundary(before, after, afterDisk) ==
    /\ ReconcilePreservesPrefix(before.bounds, after.bounds)
    /\ StrictlyFreshBoundaryId(Last(after.bounds).id, before)
    /\ afterDisk.bounds = after.bounds
    /\ Last(afterDisk.bounds) = Last(after.bounds)
    /\ Last(after.bounds).id \in after.entries
    /\ Last(after.bounds).id \in afterDisk.entries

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

\* Every boundary appended by Reconcile or Restore (whether cpN = 0 or cpN > 0) must be strictly greater than every boundary in pre-transition active history and saved branches, backed by a selectable display entry in both live and persisted state.
ReconcileAndRestoreFresh ==
    [][ /\ (phase = "stopping" /\ phase' = "stopped" /\ ~badSave')
           => FreshAppendedBoundary(live, live', disk')
        /\ (phase = "restoring" /\ phase' = "idle" /\ ~badSave'
            /\ (live.cpN > 0 \/ Len(live'.bounds) > Len(live.bounds)))
           => FreshAppendedBoundary(live, live', disk')
      ]_vars

\* Every non-stuttering step out of effectFailed must be Reload (restoring live from disk into restoring) or enter blocked without calling Interrupt or mutating the retained request, continuation counts, boundaries, checkpoint, or disk snapshot.
EffectFailureAbortPreservesContinuation ==
    [][ phase = "effectFailed" =>
            \/ (Reload /\ phase' = "restoring" /\ live' = disk /\ disk' = disk)
            \/ /\ phase' = "blocked"
               /\ live'.req = live.req
               /\ live'.n = live.n
               /\ live'.rev = live.rev
               /\ live'.bounds = live.bounds
               /\ live'.cpN = live.cpN
               /\ live'.calls = live.calls
               /\ live'.cpTail = live.cpTail
               /\ live'.groups = live.groups
               /\ live'.retried = live.retried
               /\ disk' = disk
      ]_vars

=============================================================================
