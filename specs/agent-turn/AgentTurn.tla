----------------------------- MODULE AgentTurn -----------------------------
(* The session continuation protocol after #5236 (dc596e445). A user entry's transcript ID is NOT a request ID: Continue appends a model prompt but no display user entry. A completed response can therefore have a boundary later than the next request's turn ID. *)
(*
Action              | Elixir owner (paths relative to lib/minga_agent/)
--------------------+--------------------------------------------------
Send, Continue      | session.ex:6527 admit_prompt, :6515 continue_turn, :5073 continue_provider_request, :9467 admit_provider_request, :9539 commit_admitted_request, :9560 request_turn_id; session/continuation.ex:427 begin_request; session/turn_execution.ex:282 begin_turn
ProviderResponse    | session.ex:5267 complete_provider_turn, :5434 apply_provider_outcome, :5465 boundary_transcript_id; session/continuation.ex:489 complete
ToolGroup           | session.ex:3257 session_call(:checkpoint_tool_group); session/continuation.ex:957 checkpoint_tool_group
EffectStart         | session.ex:3380 session_call(:admit_tool_effect); session/continuation.ex:1161 admit_tool_effect; session/turn_execution.ex:399 tool_started
EffectFinish        | session.ex:3410 session_call(:complete_tool_effect); session/continuation.ex:1186 complete_tool_effect; session/turn_execution.ex:419 tool_completed
SubagentStartFailure| session.ex:3331 admitted_subagent_context, :3357 run_admitted_subagent, :3410 complete_tool_effect
QuestionPending     | session.ex:3979 install_pending_question; session/turn_execution.ex:312 request_question
QuestionAnswer      | session.ex:4004 respond_to_question, :4021 deliver_question_answer; session/turn_execution.ex:327 resolve_question
Stop                | session.ex:5149 abort_turn, :9578 cancel_provider_request, :4045 interrupt_question; session/continuation.ex:531 interrupt_request; session/turn_execution.ex:1105 stop
Reconcile           | session.ex:5511 finish_interrupted_checkpoint_reconciliation; session/continuation.ex:1375 reconcile_interrupted
Compact             | session.ex:13386 install_compaction; session/continuation.ex:676 replace_messages
BranchAt            | session.ex:3190-3212 branch_at calls, :4369 reply_to_branch_at; session/transcript.ex:567 branch_at; session/continuation.ex:604 branch_at
SwitchBranch        | session.ex:3218-3244 switch_branch calls, :4416 reply_to_switch_branch; session/transcript.ex:593 switch_branch; session/continuation.ex:643 switch_branch
Reload, Restore     | session.ex:2493 load_recoverable, :12514-12569 reconcile_loaded_checkpoint; session_store.ex:1573 load_recoverable
Save, SaveStopped, FailSave | session.ex:4998 save_session, :5711 persist_completed_boundary, :5725 persist_boundary_candidate, :11440 recover_durable_retry, :11467 commit_effect_snapshot; session/persistence.ex:63 saved, :70 failed; session_store.ex:145 save, :495 commit_conversation, :1090 encode_record, :1408 validate_record_facts, :2391 ContinuationCodec.decode
Quiesce             | idle Session awaiting another user input (finite-world terminal state)

Only counts of canonical model messages are needed for ordering. Display IDs are positions, with gaps abstracted away: one user entry on Send, one further entry for a tool group or final response. A Stop notice is another display entry. Each request adds one model user prompt; the group adds an assistant tool-call message and one result per call. A single group per request can contain one ordinary effect, one question, or a failed subagent and a question in that order. The request and its group are durable before dispatch/effects. The pending question/answer delivery is runtime state; a reload does not deliver an answer or replay a call. No payload, provider identity, concurrent tool groups, queue, prefix epoch or artifact semantics are modeled.

A branch stores the original message count and exact boundaries, plus the last user/display positions. The allocator's high-water mark remains monotone across branches. The extra user field on a boundary is ghost data for restoring the last visible user position. These abstractions retain the distinction between display and model history, including equal boundary IDs, empty compaction and reuse of earlier turn IDs.

Bounds count request admissions (including Continue), maintenance operations (compact, branch and switch), voluntary reloads and transient boundary write failures. One final admission is reserved for progress after Stop; it can finish normally or be recovered by reload. The bound excludes Stop on that last request, not any earlier Stop, including after an answer or with an admitted effect. A blocked reconciliation can always be reloaded even after the voluntary reload budget is spent. The model assumes a writable conversation, a working provider which supports Continue, and eventual successful storage (one transient failure in the main config).
*)
EXTENDS Naturals, Sequences

CONSTANTS MaxRequests, MaxMaintenance, MaxReloads, MaxFailures,
          PreserveEarlierBoundary, DropEmptyBoundary

VARIABLES live, disk, phase, nextId, requests, maintenance, reloads, failures, badSave
vars == <<live, disk, phase, nextId, requests, maintenance, reloads, failures, badSave>>

NoBranch == [exists |-> FALSE, n |-> 0, bounds |-> <<>>, user |-> 0, tail |-> 0]
Empty == [n |-> 0, rev |-> 0, bounds |-> <<>>, user |-> 0, tail |-> 0,
          req |-> 0, cpN |-> 0, kind |-> "none", effect |-> "none", question |-> "none",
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

\* Continuation.validate_boundaries/3, valid_boundary?/3, ordered_boundary?/2 (continuation.ex:1481-1517).
ValidBoundaries(bs, n, rev) ==
    /\ \A i \in 1..Len(bs):
           /\ bs[i].id > 0
           /\ bs[i].count \in 1..n
           /\ bs[i].rev \in 1..rev
    /\ \A i \in 2..Len(bs):
           /\ bs[i-1].id <= bs[i].id
           /\ bs[i-1].count <= bs[i].count
           /\ bs[i-1].rev < bs[i].rev

\* validate_branch_snapshot/2 and valid_branch_boundaries?/2 (continuation.ex:1537-1559).
Valid(c) == /\ ValidBoundaries(c.bounds, c.n, c.rev)
            /\ ValidBoundaries(c.branch.bounds, c.branch.n, c.rev)

ContinuationValid == Valid(live)
SavedContinuationValid == Valid(disk)
SaveCandidatesValid == ~badSave

\* SessionStore validates the candidate before replacing disk. Keep a ghost bit for a rejected candidate so the invariant cannot pass merely because the store rejected an invalid record.
Commit(c, p) ==
    IF Valid(c)
    THEN /\ live' = c /\ disk' = c /\ phase' = p /\ UNCHANGED badSave
    ELSE /\ badSave' = TRUE /\ UNCHANGED <<live, disk, phase>>

ClearRequest(c) == [c EXCEPT !.req = 0, !.cpN = 0, !.kind = "none",
                            !.effect = "none", !.question = "none"]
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
            /\ live.user > 0
            /\ Commit([live EXCEPT !.req = live.user], "running")
            /\ requests' = requests + 1
            /\ UNCHANGED <<nextId, maintenance, reloads, failures>>

Calls(c) == IF c.kind = "subagent-question" THEN 2 ELSE 1
EffectsDone(c) == /\ c.effect \in {"none", "done", "failed"}
                  /\ c.question \in {"none", "done"}
OutcomeCount(c) == IF c.cpN = 0 THEN c.n + 2 ELSE c.cpN + Calls(c) + 1

\* An outcome and its required save are split at the in-memory completed boundary. The store may fail, leaving that completion available for a retry.
ProviderResponse ==
    /\ phase = "running" /\ EffectsDone(live)
    /\ live' = ClearRequest(AppendBoundary([live EXCEPT !.tail = nextId], OutcomeCount(live), nextId, live.user))
    /\ phase' = "finishing"
    /\ nextId' = nextId + 1
    /\ UNCHANGED <<disk, requests, maintenance, reloads, failures, badSave>>

ToolGroup ==
    /\ phase = "running" /\ live.cpN = 0
    /\ \E kind \in {"effect", "question", "subagent-question"}:
           Commit([live EXCEPT !.cpN = live.n + 2, !.kind = kind, !.tail = nextId,
                               !.effect = IF kind = "question" THEN "none" ELSE "pending",
                               !.question = IF kind = "effect" THEN "none" ELSE "pending"], "running")
    /\ nextId' = nextId + 1
    /\ UNCHANGED <<requests, maintenance, reloads, failures>>

EffectStart ==
    /\ phase = "running"
    /\ IF live.effect = "pending"
       THEN Commit([live EXCEPT !.effect = "admitted"], "running")
       ELSE /\ live.effect \in {"none", "done", "failed"} /\ live.question = "pending"
            /\ Commit([live EXCEPT !.question = "admitted"], "running")
    /\ UNCHANGED <<nextId, requests, maintenance, reloads, failures>>

EffectFinish ==
    /\ IF phase = "running" /\ live.kind = "effect" /\ live.effect = "admitted"
       THEN Commit([live EXCEPT !.effect = "done"], "running")
       ELSE /\ phase = "answered" /\ live.question = "admitted"
            /\ Commit([live EXCEPT !.question = "done"], "running")
    /\ UNCHANGED <<nextId, requests, maintenance, reloads, failures>>

SubagentStartFailure ==
    /\ phase = "running" /\ live.kind = "subagent-question" /\ live.effect = "admitted"
    /\ Commit([live EXCEPT !.effect = "failed"], "running")
    /\ UNCHANGED <<nextId, requests, maintenance, reloads, failures>>

QuestionPending == /\ phase = "running" /\ live.question = "admitted"
                   /\ phase' = "question"
                   /\ UNCHANGED <<live, disk, nextId, requests, maintenance, reloads, failures, badSave>>

QuestionAnswer == /\ phase = "question"
                  /\ phase' = "answered"
                  /\ UNCHANGED <<live, disk, nextId, requests, maintenance, reloads, failures, badSave>>

ReusedTurn(c) == c.req > 0 /\ Len(c.bounds) > 0 /\ c.req <= Last(c.bounds).id

\* The #5236 fix: preserve the existing exact display boundary if the new request refers to an earlier (or equal) user entry. Its model prompt still belongs to the continuation.
Interrupt(c) ==
    IF c.req = 0 THEN c
    ELSE LET n == c.n + 1
         IN [c EXCEPT !.n = n, !.rev = @ + 1, !.req = 0,
                     !.bounds = IF PreserveEarlierBoundary /\ ReusedTurn(c)
                                THEN @ ELSE Append(@, Boundary(c.req, n, c.rev + 1, c.user))]

Stop == /\ phase \in {"running", "question", "answered"}
        /\ requests < MaxRequests
        /\ IF live.cpN = 0
           THEN /\ live' = [Interrupt(live) EXCEPT !.tail = nextId]
                /\ phase' = "stopped"
                /\ nextId' = nextId + 1
           ELSE /\ live' = Interrupt(live)
                /\ phase' = "stopping"
                /\ UNCHANGED nextId
        /\ UNCHANGED <<disk, requests, maintenance, reloads, failures, badSave>>

\* Reconciliation uses the checkpoint's model messages, not the interrupted prompt count, and appends one result for every call (completed, indeterminate or not executed).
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

\* One transient failure: the prior durable snapshot survives. If a stopped effect group cannot be reconciled, send/Continue must reject it until a reload safely settles the checkpoint (session.ex:5531-5541, :6538-6539; continuation.ex:421).
FailSave ==
    /\ failures < MaxFailures
    /\ phase \in {"finishing", "stopping"} \/ (phase = "stopped" /\ live # disk)
    /\ CASE phase = "finishing" -> /\ phase' = "saveFailed" /\ UNCHANGED <<live, nextId>>
         [] phase = "stopping" -> /\ live' = [live EXCEPT !.tail = nextId]
                                  /\ nextId' = nextId + 1
                                  /\ phase' = "blocked"
         [] OTHER -> UNCHANGED <<live, nextId, phase>>
    /\ failures' = failures + 1
    /\ UNCHANGED <<disk, requests, maintenance, reloads, badSave>>

\* Stop returns before the ordinary transcript save, so this can race with Send, Continue, compaction and reload. A successful reconciliation also schedules a save for the subsequent Stop notice.
SaveStopped == /\ phase = "stopped" /\ live # disk
               /\ Commit(live, "stopped")
               /\ UNCHANGED <<nextId, requests, maintenance, reloads, failures>>

CanMaintain == Inactive /\ live.req = 0 /\ live.cpN = 0 /\ maintenance < MaxMaintenance

Compact ==
    /\ CanMaintain /\ live.n > 0
    /\ \E n \in 0..1:
           LET bounds == IF Len(live.bounds) = 0 \/ (n = 0 /\ DropEmptyBoundary)
                         THEN <<>> ELSE <<Boundary(Last(live.bounds).id, n, live.rev + 1, Last(live.bounds).user)>>
           IN Commit([live EXCEPT !.n = n, !.bounds = bounds, !.rev = @ + 1], phase)
    /\ maintenance' = maintenance + 1
    /\ UNCHANGED <<nextId, requests, reloads, failures>>

BranchAt ==
    /\ CanMaintain /\ ~live.branch.exists
    /\ \E i \in 1..Len(live.bounds):
           LET b == live.bounds[i]
           IN /\ \A j \in 1..(i-1): live.bounds[j].id # b.id
              /\ Commit([live EXCEPT !.branch = [exists |-> TRUE, n |-> live.n, bounds |-> live.bounds,
                                                 user |-> live.user, tail |-> live.tail],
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

\* Reload abstracts process loss followed by opening the last durable record. A blocked Stop requires it; optional reloads also explore discarding a dirty completion/stop or losing a request at any provider/tool stage. Loaded active checkpoints are reconciled directly, not interrupted first (session.ex:12519-12569).
Reload ==
    /\ phase = "blocked" \/ (reloads < MaxReloads /\ phase # "restoring")
    /\ live' = disk
    /\ phase' = IF disk.req = 0 /\ disk.cpN = 0 THEN "idle" ELSE "restoring"
    /\ reloads' = IF phase = "blocked" THEN reloads ELSE reloads + 1
    /\ UNCHANGED <<disk, nextId, requests, maintenance, failures, badSave>>

Restore ==
    /\ phase = "restoring"
    /\ Commit(IF live.cpN = 0 THEN Interrupt(live) ELSE Reconciled(live), "idle")
    /\ UNCHANGED <<nextId, requests, maintenance, reloads, failures>>

\* Idle with no request or unresolved checkpoint is already finished. A failed save is not finished until it is retried, and a stopped session is not finished just because the runtime is inactive.
Ready == (phase = "running" /\ live.cpN = 0) \/ (phase = "idle" /\ live.req = 0 /\ live.cpN = 0)
Quiesce == /\ phase = "idle" /\ UNCHANGED vars

Next == Send \/ Continue \/ ProviderResponse \/ ToolGroup \/ EffectStart \/ EffectFinish
        \/ SubagentStartFailure \/ QuestionPending \/ QuestionAnswer \/ Stop \/ Reconcile \/ Save \/ FailSave
        \/ SaveStopped \/ Compact \/ BranchAt \/ SwitchBranch \/ Reload \/ Restore \/ Quiesce

\* Weak fairness of Send or Continue is required after Stop. Provider/tool replies, question answers and successful save retries must also eventually arrive when continuously enabled; an interrupted checkpoint whose save failed requires the user to reload (not another model dispatch). These are explicit environment assumptions, not a claim that an unavailable backend or a user who refuses to answer can make progress.
Resume == Send \/ Continue
Advance == ProviderResponse \/ EffectStart \/ EffectFinish \/ SubagentStartFailure \/ QuestionPending \/ QuestionAnswer \/ Reconcile \/ Save \/ SaveStopped \/ Restore
Recover == /\ phase = "blocked" /\ Reload
Spec == Init /\ [][Next]_vars /\ WF_vars(Resume) /\ WF_vars(Advance) /\ WF_vars(Recover)

Progress == []<>Ready
\* Unlike Progress, this checks the existence of a next unblocking step independently of fairness. No terminal self-loop is available in a stopped, waiting or failed state.
CanUnblock == ~Ready => ENABLED (Resume \/ Advance \/ Recover \/ Stop)

\* Equal transcript IDs pass ordered_boundary?/2 but still must not replace or duplicate the old exact display boundary on interruption. Check that separately from boundary validity.
PreservedReusedBoundary ==
    [][ ((Stop \/ (Restore /\ live.cpN = 0)) /\ ReusedTurn(live)) => live'.bounds = live.bounds ]_vars

=============================================================================
