------------------- MODULE AgentTurnConfirmationFence -------------------
EXTENDS Naturals, Sequences

(* External provider confirmation at the Session boundary. AgentSessionLifecycle
 * owns resource lifetimes, interaction waits and the queue/continuation store.
 * This companion varies request and conversation identity independently without
 * multiplying that model's turn, tool, subscriber and persistence states.
 *
 * Action            | Elixir owner (paths relative to lib/minga_agent/)
 * ------------------+---------------------------------------------------
 * Admit             | session.ex: handle_prompt, continue_target, continue_turn
 * DispatchReply     | session.ex: invoke_provider_turn, confirmed_dispatch_refusal,
 *                   |   persist_unconfirmed_dispatch, watch_admitted_external_turn
 * Queue             | session.ex: queue_follow_up; session/turn_execution.ex
 * Start, ToolStart  | session.ex: request-tagged provider event handlers;
 *                   |   session/turn_execution.ex: provider_started, tool_started
 * ProviderError     | session.ex: handle_live_provider_event, report_turn_error
 * Silence           | session.ex: expire_external_turn_watch, fail_unsettled_external_turn
 * Stop              | session.ex: stop_active_turn, abort_provider, settle_interrupted_turn
 * StopAfterEnd      | session.ex: abort_turn, interrupt_provider_tools and the
 *                   |   retained terminal in session/turn_execution.ex
 * End               | session.ex: request-tagged AgentEnd, settle_fenced_provider_turn,
 *                   |   complete_provider_turn, begin_completion_for_turn;
 *                   |   session/turn_execution.ex: begin_completion, record_provider_end
 * ToolResult        | session.ex: settle_orphaned_external_tools,
 *                   |   settle_completed_provider_tool; session/turn_execution.ex:
 *                   |   tool_completed, take_provider_end
 * Finish            | session.ex: finish_provider_turn and queued dispatch;
 *                   |   session/turn_execution.ex: finish_completion
 * NewConversation   | session.ex: reset_new_session, restart_external_provider
 *
 * provider.ex carries request IDs on turn events. The model includes the
 * conversation scope of the provider binding, not a new field on the wire.
 *)

CONSTANTS MaxConversations, MaxRequests, MaxQueued, Defect
VARIABLE s

ASSUME MaxConversations \in Nat \ {0}
ASSUME MaxRequests \in Nat \ {0}
ASSUME MaxQueued \in Nat
ASSUME Defect \in {"none", "ignore_request", "ignore_conversation",
                   "early_end_succeeds", "unknown_tool_drains", "stop_refences_ended"}

Conversations == 1..MaxConversations
Requests == 1..MaxRequests
Ids == Conversations \X Requests
NoId == <<0, 0>>
Inactive == {"idle", "stopped", "stopped_after_end", "failed"}
AwaitingEnd == {"starting", "running"}
Active == {"dispatch", "tool_grace"} \cup AwaitingEnd
Sources == {"send", "continue", "queued"}
Ops == {"none", "admit", "accepted", "refused", "ambiguous_dispatch", "queue",
        "start", "tool_start", "provider_error", "silence", "confirmed_stop",
        "ambiguous_stop", "local_stop", "end", "known_tool", "unknown_tool", "reset"}
Event(op, id) == [op |-> op, id |-> id]

Empty(conversation) ==
    [conversation |-> conversation, request |-> 0, phase |-> "idle",
     source |-> "none", fence |-> NoId, reportedError |-> FALSE,
     tool |-> "none", queued |-> 0, queue |-> <<>>, batch |-> <<>>,
     last |-> Event("none", NoId)]

Init == s = Empty(1)
CurrentId == <<s.conversation, s.request>>

Admitted(base, source) ==
    [base EXCEPT !.request = @ + 1, !.phase = "dispatch", !.source = source,
                 !.reportedError = FALSE, !.tool = "none",
                 !.batch = IF source = "queued" THEN base.queue ELSE <<>>]

Admit(source) ==
    /\ s.fence = NoId
    /\ s.phase \in Inactive
    /\ source \in IF s.phase = "stopped" THEN {"send", "continue"} ELSE {"send"}
    /\ s.request < MaxRequests
    /\ s' = [Admitted(s, source) EXCEPT !.last = Event("admit", <<s.conversation, s.request + 1>>)]

Failed(fence, op, id) ==
    [s EXCEPT !.phase = "failed", !.fence = fence,
              !.tool = IF @ = "pending" THEN "unknown" ELSE @,
              !.last = Event(op, id)]

DispatchReply(reply) ==
    /\ s.phase = "dispatch"
    /\ CASE reply = "accepted" ->
                s' = [s EXCEPT !.phase = "starting", !.last = Event("accepted", CurrentId)]
         [] reply = "refused" -> s' = Failed(NoId, "refused", CurrentId)
         [] reply = "ambiguous" -> s' = Failed(CurrentId, "ambiguous_dispatch", CurrentId)

Queue ==
    /\ s.phase \in AwaitingEnd \cup {"tool_grace"}
    /\ s.queued < MaxQueued
    /\ s' = [s EXCEPT !.queued = @ + 1, !.queue = Append(@, s.queued + 1),
                       !.last = Event("queue", CurrentId)]

Start ==
    /\ s.phase = "starting"
    /\ ~s.reportedError
    /\ s' = [s EXCEPT !.phase = "running", !.last = Event("start", CurrentId)]

ToolStart ==
    /\ s.phase = "running"
    /\ ~s.reportedError
    /\ s.tool = "none"
    /\ s' = [s EXCEPT !.tool = "pending", !.last = Event("tool_start", CurrentId)]

ProviderError ==
    /\ s.phase \in AwaitingEnd
    /\ ~s.reportedError
    /\ s' = [s EXCEPT !.reportedError = TRUE, !.last = Event("provider_error", CurrentId)]

Silence ==
    /\ s.phase \in AwaitingEnd
    /\ s' = Failed(CurrentId, "silence", CurrentId)

Stop(reply) ==
    /\ \/ s.phase \in AwaitingEnd
       \/ /\ Defect = "stop_refences_ended"
          /\ s.phase = "tool_grace"
          /\ s.queue # <<>>
          /\ reply = "ambiguous"
    /\ IF reply = "confirmed"
       THEN s' = [s EXCEPT !.phase = "stopped", !.tool = "none",
                           !.last = Event("confirmed_stop", CurrentId)]
       ELSE s' = Failed(CurrentId, "ambiguous_stop", CurrentId)

(* AgentEnd already confirmed the provider is finished. Stop retires only the
 * local tool wait and can return :ok without a provider callback. Unknown
 * effects remain unknown, and there is no provider turn to Continue. *)
StopAfterEnd ==
    /\ s.phase = "tool_grace"
    /\ s' = [s EXCEPT !.phase = "stopped_after_end", !.tool = "unknown",
                       !.last = Event("local_stop", CurrentId)]

(* Complete a healthy turn and hand off pending follow-ups as one ordered
 * batch. Invoking the next provider callback is not itself a successful turn. *)
Finish(base) ==
    IF base.queue # <<>> /\ base.request < MaxRequests
    THEN [Admitted(base, "queued") EXCEPT !.queue = <<>>]
    ELSE [base EXCEPT !.phase = "idle"]

MatchesFence(id) ==
    /\ s.fence # NoId
    /\ (id[1] = s.fence[1] \/ (Defect = "ignore_conversation" /\ id[1] < s.conversation))
    /\ (id[2] = s.fence[2] \/ (Defect = "ignore_request" /\ id[2] < s.request))

End(id) ==
    LET observed == [s EXCEPT !.last = Event("end", id)]
    IN IF MatchesFence(id)
       THEN s' = [observed EXCEPT !.fence = NoId]
       ELSE IF id # CurrentId \/ s.phase \notin AwaitingEnd
            THEN s' = observed
            ELSE IF s.phase = "starting" \/ s.reportedError
                 THEN IF Defect = "early_end_succeeds" /\ s.phase = "starting" /\
                         ~s.reportedError /\ s.queue # <<>> /\ s.request < MaxRequests
                      THEN s' = Finish(observed)
                      ELSE s' = Failed(NoId, "end", id)
                 ELSE IF s.tool = "pending"
                      THEN s' = [observed EXCEPT !.phase = "tool_grace"]
                      ELSE s' = Finish(observed)

ToolResult(result) ==
    /\ s.tool = "pending"
    /\ IF result = "known"
       THEN LET recorded == [s EXCEPT !.tool = "known", !.last = Event("known_tool", CurrentId)]
            IN s' = IF s.phase = "tool_grace" THEN Finish(recorded) ELSE recorded
       ELSE /\ s.phase = "tool_grace"
            /\ s' = IF Defect = "unknown_tool_drains" /\ s.queue # <<>> /\ s.request < MaxRequests
                     THEN Finish([s EXCEPT !.tool = "unknown", !.last = Event("unknown_tool", CurrentId)])
                     ELSE Failed(NoId, "unknown_tool", CurrentId)

NewConversation ==
    /\ s.conversation < MaxConversations
    /\ s.phase \in Inactive
    /\ s.request > 0
    /\ s' = [Empty(s.conversation + 1) EXCEPT !.last = Event("reset", CurrentId)]

Next ==
    \/ \E source \in {"send", "continue"}: Admit(source)
    \/ \E reply \in {"accepted", "refused", "ambiguous"}: DispatchReply(reply)
    \/ Queue \/ Start \/ ToolStart \/ ProviderError \/ Silence
    \/ \E reply \in {"confirmed", "ambiguous"}: Stop(reply)
    \/ StopAfterEnd
    \/ \E id \in Ids: End(id)
    \/ \E result \in {"known", "unknown"}: ToolResult(result)
    \/ NewConversation

(* Safety, not eventual provider response. The environment can stay silent. *)
Spec == Init /\ [][Next]_s

\* Narrow the late-terminal witnesses to requests the provider might have taken.
\* The positive configs also explore explicit refusal.
MayHaveAccepted == s.last.op # "refused"

\* For the Stop regression, queue work after ToolStart but before AgentEnd.
QueueWhileToolRunning == s.last.op = "queue" => s.phase = "running" /\ s.tool = "pending"

TypeOK ==
    /\ s.conversation \in Conversations
    /\ s.request \in 0..MaxRequests
    /\ s.phase \in Inactive \cup Active
    /\ s.source \in Sources \cup {"none"}
    /\ s.fence \in Ids \cup {NoId}
    /\ s.reportedError \in BOOLEAN
    /\ s.tool \in {"none", "pending", "known", "unknown"}
    /\ s.queued \in 0..MaxQueued
    /\ s.queue \in Seq(1..s.queued)
    /\ s.batch \in Seq(1..s.queued)
    /\ s.last \in [op: Ops, id: Ids \cup {NoId}]
    /\ s.phase \in Active => CurrentId \in Ids
    /\ s.fence # NoId => s.fence = CurrentId /\ s.phase = "failed"
    /\ s.tool = "pending" => s.phase \in {"running", "tool_grace"}
    /\ s.phase = "tool_grace" => s.tool = "pending" /\ ~s.reportedError

UncertaintyKeepsExactFence ==
    [][s'.last.op \in {"ambiguous_dispatch", "ambiguous_stop", "silence"} =>
          s'.fence = CurrentId /\ s'.phase = "failed" /\ s'.queue = s.queue]_s

FenceReleaseIsExact ==
    [][(s.fence # NoId /\ s'.last.op # "reset") =>
         LET observed == [s EXCEPT !.last = s'.last]
         IN IF s'.last = Event("end", s.fence)
            THEN s' = [observed EXCEPT !.fence = NoId]
            ELSE s' = observed]_s

ResetsRetireOldWork ==
    /\ [](s.fence # NoId /\ s.conversation < MaxConversations => ENABLED NewConversation)
    /\ [][s'.last.op = "reset" =>
            s'.conversation = s.conversation + 1 /\ s'.fence = NoId /\
            s'.phase = "idle" /\ s'.queue = <<>>]_s

StaleTerminalIsInert ==
    [][s'.last.op = "end" /\ s'.last.id \notin {CurrentId, s.fence} =>
          s' = [s EXCEPT !.last = s'.last]]_s

(* Once the exact terminal lifts a fence, Send is admissible, not mandatory.
 * This also checks it is not silently admitted or replaced by a queued Send. *)
AdmissionWhenConfirmed ==
    ([]((s.phase \in Inactive /\ s.request < MaxRequests) =>
          (ENABLED Admit("send") <=> s.fence = NoId))) /\
    ([](s.fence # NoId => ~ENABLED Admit("continue")))

ExplicitSendKeepsQueue ==
    [][s'.last.op = "admit" => s'.queue = s.queue]_s

StopAfterEndIsAvailable ==
    [](s.phase = "tool_grace" => ENABLED StopAfterEnd)

StopAfterEndKeepsConfirmation ==
    [][s.phase = "tool_grace" /\ s'.last.op \in {"confirmed_stop", "ambiguous_stop", "local_stop"} =>
          /\ s'.last = Event("local_stop", CurrentId)
          /\ s'.phase = "stopped_after_end" /\ s'.tool = "unknown" /\ s'.fence = NoId
          /\ s'.queue = s.queue]_s

LocalStopAllowsOnlyFreshSend ==
    [](s.phase = "stopped_after_end" =>
         /\ (s.request < MaxRequests => ENABLED Admit("send"))
         /\ ~ENABLED Admit("continue"))

EarlyEndFails ==
    [][s.phase = "starting" /\ s'.last = Event("end", CurrentId) =>
          s'.phase = "failed" /\ s'.fence = NoId /\ s'.queue = s.queue]_s

FailedResultStaysFailed ==
    [][(s'.last.op = "unknown_tool" \/
        (s.phase \in AwaitingEnd /\ s.reportedError /\ s'.last = Event("end", CurrentId))) =>
          s'.phase = "failed" /\ s'.fence = NoId /\ s'.queue = s.queue]_s

HealthyCompletion ==
    /\ ~s.reportedError
    /\ \/ s.phase = "running" /\ s.tool # "pending" /\ s'.last = Event("end", CurrentId)
       \/ s.phase = "tool_grace" /\ s'.last = Event("known_tool", CurrentId)

FailureNeverDrains ==
    [][Len(s'.queue) < Len(s.queue) /\ s'.last.op # "reset" => HealthyCompletion]_s

HealthyCompletionDrainsQueue ==
    [][HealthyCompletion /\ s.queue # <<>> /\ s.request < MaxRequests =>
          s'.source = "queued" /\ s'.phase = "dispatch" /\ s'.queue = <<>> /\ s'.batch = s.queue]_s

=============================================================================
