----------------------- MODULE AgentSessionLifecycle -----------------------
(*
First-principles specification of Minga Agent Session resource ownership, timer/monitor/lease lifecycle, connection setup fencing, continuation tool-effect admission & branch safety, turn execution guards, subscriber role exclusivity & reclaim conservation, and job/child ledger uniqueness and fair FIFO scheduling.

Action                                  | Elixir owner (paths relative to lib/minga_agent/)
----------------------------------------+--------------------------------------------------
ProviderStart, ProviderInstallLease,    | session/provider_lifecycle.ex (start/1, install_lease/2, attach/3,
ProviderAttach,                         |   install_health_timer/2, health_check_due/2, failure/2, retry/1,
ProviderInstallHealthTimer,             |   install_retry_timer/3, retry_due/2, reset_retry/1, stop/1);
ProviderHealthCheckDue, ProviderFailure,| session.ex (provider startup, process exit & monitor/DOWN lease release,
ProviderBeginStop, ProviderProcDie,     |   generation & liveness-fenced health confirmation)
ProviderProcessDown,                    |
ProviderRetry,                          |
ProviderInstallRetryTimer,              |
ProviderRetryDue, ProviderResetRetry,   |
ProviderStop, ProviderDrainCleanup      |
PersistChanged, PersistScheduled,       | session/persistence.ex (changed/1, scheduled/3, save_due/2, saved/1,
PersistSaveDue, PersistSaved,           |   failed/1, cancel/1, restored/1);
PersistFailed, PersistRestored,         | session.ex (debounce timer lifecycle, install_loaded_session_state/4)
PersistDrainCleanup                     |
ConnBegin, ConnRegisterWorker,          | session/connection.ex (begin/5, register_worker/2, authorize/4, match_method/2,
ConnAuthorize, ConnCancel,              |   cancel/1, committed/2, failed/1, dependency_down/2, invalidate/1,
ConnCommitted, ConnFailed,              |   selection_changed/1);
ConnDependencyDown, ConnSelectionChanged,| session.ex (driver ownership cancellation, worker & admission monitor cleanup)
ConnInvalidate, ConnDrainCleanup        |
ContBeginRequest, ContAssessDispatch,   | session/continuation.ex (begin_request/4, assess_dispatch/4,
ContResumeDispatch, ContFinishRefused,  |   checkpoint_tool_group/4, admit_tool_effect/6, complete_tool_effect/5,
ContDispatchWorkerDown,                 |   cancel_unadmitted_tool/4, stop_waiting_tool/6,
ContDrainCleanup,                       |   complete/3, cancel/1, reconcile_interrupted/3, complete_external/3,
ContCheckpointToolGroup,                |   branch_at/3, switch_branch/2, replace_messages/2);
ContAdmitToolEffect,                    | session/continuation_codec.ex (persisted continuation encoding/decoding);
ContCompleteToolEffect,                 | session/dispatch.ex (begin/2, assess/4);
ContCancelUnadmittedTool,               | session/request.ex (request metadata & dispatch tracking)
ContStopWaitingTool,                    |
ContCompleteRequest, ContCancelRequest, |
ContReconcileSettle, ContReconcileCommit,|
ContReloadRetained,                     |
ContCompleteExternal, ContBranchOp,     |
ContReplaceMessages                     |
NewConversation                         | session.ex (reset_new_session/2, successful clear_mcp_session_history/1)
JobAdmit, JobBackground, JobReadiness,  | session/job_ledger.ex (admit/4, mark_background/2, mark_ready/4,
JobSettle, JobEpochBump,                |   time_out_readiness/3, settle/7, mark_notices_delivered/2, restore/2, decode/1);
JobDeliverNotice, JobRestore,           | session/job_ledger/record.ex (record validation & readiness rules);
JobDecodeCandidate, JobDrainCleanup     | session.ex (job admission caller monitor cleanup & accepted wake-turn handoff)
ChildAdmit, ChildBindRunner,            | session/child_ledger.ex (admit/3, bind_runner/3, start_ready/1,
ChildStartReady, ChildSettle,           |   settle/6-7 with per-run sequence #5784, deliver_notices/2, follow_up/3,
ChildDeliverNotice, ChildFollowUp,      |   cancel_queued/3, fail_start/4, runner_down/4);
ChildCancelQueued, ChildFailStart,      | session/child_ledger/record.ex;
ChildWait, ChildWaitTimeout,            | session/children.ex (child runner spawning, monitor refs, waiter timers)
ChildRunnerDown, ChildDrainCleanup,     |   and event/5 handling of :steer_missed.
ChildSteerMissed                        | ChildReplaceEffect specifies #5887: retire runners, timers, monitors, and
                                        |   waiters in session/children.ex at the conversation installation boundary.
SubReserveEditor, SubTakeEditorReservation,| session/subscriber_lifecycle.ex (attach, detach, monitor_down,
SubAttach, SubClaimDriver,              |   schedule_reclaim, reclaim_due, stop);
SubSetQuestionAccess, SubDetach,        | session/subscriber_attachment.ex (per-client role exclusivity, driver
SubMonitorDown, SubScheduleReclaim,     |   claim, editor reservation takeover, question access, connection fencing)
SubReclaimDue, SubStop,                 |
SubRecoverQuestionDriver, SubDrainCleanup|
TurnBegin, TurnDispatchResolve,         | session/turn_execution.ex (begin_turn, tool_started, tool_completed,
TurnStreamStart, TurnSetAutoApprove,    |   request_question, request_approval, resolve_question, resolve_approval,
TurnRequestInteraction,                 |   begin_completion, finish_completion, send_queued_now, auto_approve/3);
TurnRequestToolApproval,                |   (Session.request_tool_approval/3 excludes move_to_project from auto_approve)
TurnResolveInteraction,                 | session/request.ex (turn request phase state & reclaimable? check)
TurnCompleteRetiringInteraction,        |   interrupt_question, deliver_question_answer,
TurnRetireProviderQuestion,             |   handle_question_worker_down, terminate/2,
TurnReplyProcessDie,                    |   record_provider_end/1,
TurnReplyMonitorDown,                   |   retire_provider_question_on_end/1,
                                        |   Event.QuestionRequest handling in session.ex;
TurnToolStarted, TurnToolCompleted,     |
TurnBeginCompletion, TurnFinishCompletion,|
TurnStop, TurnFail, TurnQueueMessage,   |
TurnEditQueued, TurnDrainQueued,        |
TurnSendQueuedNow                       |
SessionStop                             | session.ex (terminate/2); child runners halt on the parent DOWN
Quiesce                                 | idle or cleanly stopped Session with all enabled ledgers, timers, monitors, and bags drained

This model complements specs/agent-turn/AgentTurn.tla: AgentTurn covers canonical vs display boundary ordering, compaction, and save-candidate boundary validation, while AgentSessionLifecycle models cross-subsystem resource ownership, timer/lease/monitor conservation, connection op_ref/target/epoch fencing, tool-effect admission & branch/compaction safety, turn execution phases & reclaim gating, subscriber role & question-access exclusivity, and job/child ledger uniqueness and fair FIFO scheduling.

Domain slices can be toggled via Enable* constants so coupled multi-subsystem checks/*.cfg slices and AgentSessionLifecycle.cfg run exhaustively within CI limits, bugs/*.cfg falsify historical or design violations under --bugs, and simulate.cfg exercises all eight subsystems concurrently at larger bounds under TLC simulation.
*)

EXTENDS Naturals, FiniteSets, Sequences

CONSTANTS
    EnableProvider,
    EnablePersistence,
    EnableConnection,
    EnableContinuation,
    EnableJobLedger,
    EnableChildLedger,
    EnableSubscriberLifecycle,
    EnableTurnExecution,

    \* Provider bounds
    MaxProviderStarts,
    MaxProviderFailures,
    MaxRetryAttempts,
    MaxHealthTimers,
    MaxProviderResets,

    \* Persistence bounds
    MaxPersistChanges,
    MaxPersistFailures,
    MaxPersistRestores,

    \* Connection bounds
    MaxConnOps,
    MaxTargets,

    \* Continuation bounds
    MaxContReqs,
    MaxContOps,
    MaxContCalls,
    MaxTranscriptId,

    \* JobLedger bounds
    MaxJobSlots,
    MaxRunningJobs,
    MaxJobOps,
    MaxJobEpochs,
    JobServices,

    \* ChildLedger bounds
    MaxChildSlots,
    MaxRunningChildren,
    MaxChildAdmits,
    MaxChildFollowUps,
    MaxChildCancels,
    MaxRunners,
    MaxRunnerCrashes,
    MaxChildWaiters,

    \* SubscriberLifecycle bounds
    MaxSubscribers,
    MaxSubAttaches,
    MaxSubOps,

    \* TurnExecution bounds
    MaxTurnTools,
    MaxQueuedMsgs,
    MaxTurnStarts,
    MaxTurnOps,

    \* Session lifecycle bounds
    MaxSessionStops,

    \* Positive design-rule switches (TRUE in all valid configs; FALSE only in bugs/*.cfg)
    EnforceLeaseClearOnFailure,
    EnforceConnStaleTargetFirst,
    EnforceToolAdmission,
    EnforceChildFIFORequeue,
    EnforcePreserveNoticesOnStop,
    EnforceTurnInteractionGuard,
    EnforceUniqueJobService,
    DropEmptyBoundary,
    EnforceJobDecodeValidation

VARIABLES
    prov,
    pers,
    conn,
    cont,
    jobs,
    child,
    sub,
    turn,
    session_stopped,
    session_stops,
    last_event

vars == <<prov, pers, conn, cont, jobs, child, sub, turn, session_stopped, session_stops, last_event>>

\* ---------------------------------------------------------------------------
\* Helpers & Derived Sets
\* ---------------------------------------------------------------------------

JobSlots == 1..MaxJobSlots
ChildSlots == 1..MaxChildSlots
Targets == 1..MaxTargets
Runners == 1..MaxRunners
Clients == 1..MaxSubscribers

\* Monotonic ID allocation prevents stale handle/timer reuse after cleanup_bag drains.
FreshNatId(live) == CHOOSE id \in 1..(Cardinality(live) + 1) : id \notin live

HeldProviderResources ==
    (IF prov.lease # 0 THEN {prov.lease} ELSE {})
    \cup (IF prov.monitor # 0 THEN {prov.monitor} ELSE {})
    \cup (IF prov.health_timer # 0 THEN {prov.health_timer} ELSE {})
    \cup (IF prov.retry_timer # 0 THEN {prov.retry_timer} ELSE {})

ProviderHealthTokens ==
    {0, prov.health_timer} \cup prov.cleanup_bag \cup (IF prov.retired_health_timer # 0 THEN {prov.retired_health_timer} ELSE {})
ProviderRetryTokens ==
    {0, prov.retry_timer} \cup prov.cleanup_bag \cup (IF prov.retired_retry_timer # 0 THEN {prov.retired_retry_timer} ELSE {})
ProviderProcGens ==
    {0, prov.proc, prov.health_gen} \cup (IF prov.retired_gen # 0 THEN {prov.retired_gen} ELSE {})

PersistTokens ==
    {0, pers.timer} \cup pers.cleanup_bag \cup (IF pers.retired_timer # 0 THEN {pers.retired_timer} ELSE {})

ConnMethods == {"api_key", "oauth"}
ConnRefs ==
    {0, conn.op_ref} \cup (IF conn.retired_ref # 0 THEN {conn.retired_ref} ELSE {})
ConnWriters ==
    {0, conn.worker} \cup conn.live_handles \cup (IF conn.retired_worker # 0 THEN {conn.retired_worker} ELSE {})
ConnOwners == Clients \cup {0}

ContCalls == 1..MaxContCalls
EmptyContCall == [status |-> "none", approval |-> "none", was_admitted |-> FALSE, completed_by |-> "none"]
EmptyContCalls == [k \in ContCalls |-> EmptyContCall]
EmptySavedCont == [checkpoint |-> 0, call_count |-> 0, calls |-> EmptyContCalls, transcript_id |-> 0, has_boundaries |-> FALSE]

ContSnapshot(c) ==
    [ checkpoint |-> c.checkpoint,
      call_count |-> c.call_count,
      calls |-> c.calls,
      transcript_id |-> c.transcript_id,
      has_boundaries |-> c.has_boundaries ]

ContReqProbes == {0, cont.active_req} \cup (IF cont.retired_req # 0 THEN {cont.retired_req} ELSE {})
ContCpProbes == {0, cont.checkpoint, IF cont.checkpoint > 1 THEN cont.checkpoint - 1 ELSE 1}
ContAttemptProbes ==
    {0, cont.dispatch_handle} \cup (IF cont.retired_attempt # 0 THEN {cont.retired_attempt} ELSE {})
ContTidProbes ==
    (IF cont.transcript_id > 0 THEN {cont.transcript_id - 1} ELSE {})
    \cup {cont.transcript_id, cont.transcript_id + 1}

ContCheckpointDone ==
    cont.checkpoint = 0 \/ (\A k \in 1..cont.call_count : cont.calls[k].status = "completed")
ContHasPendingOrAdmitted ==
    cont.checkpoint # 0 /\ (\E k \in 1..cont.call_count : cont.calls[k].status \in {"pending", "admitted"})
ContHasPendingCall ==
    cont.checkpoint # 0 /\ (\E k \in 1..cont.call_count : cont.calls[k].status = "pending")
ContHasAdmittedCall ==
    cont.checkpoint # 0 /\ (\E k \in 1..cont.call_count : cont.calls[k].status = "admitted")

HeldContinuationHandles ==
    IF cont.dispatch_handle # 0 THEN {cont.dispatch_handle} ELSE {}

JobIds == 1..(MaxJobOps + MaxJobSlots + 1)
job_running == {j \in JobSlots : jobs.status[j] = "running"}
job_retained == {j \in JobSlots : jobs.status[j] # "absent"}
JobHasPendingNotice == {j \in JobSlots : jobs.status[j] \in {"settled", "interrupted"} /\ jobs.notice[j] = "pending"}
JobHasInflightNotice == {j \in JobSlots : jobs.status[j] \in {"settled", "interrupted"} /\ jobs.notice[j] = "inflight"}
JobHasUnconfirmedNotice == {j \in JobSlots : jobs.status[j] \in {"settled", "interrupted"} /\ jobs.notice[j] \in {"pending", "inflight"}}
JobProbeIds ==
    {0} \cup {jobs.id[j] : j \in JobSlots} \cup (IF jobs.retired_id # 0 THEN {jobs.retired_id} ELSE {}) \cup (IF jobs.next_seq > 1 THEN {1, jobs.next_seq - 1} ELSE {})

HeldJobMonitors ==
    { jobs.admissions[j] : j \in {k \in JobSlots : jobs.admissions[k] # 0} }

child_running == {c \in ChildSlots : child.status[c] = "running"}
child_retained == {c \in ChildSlots : child.status[c] # "absent"}
ChildHasPendingNotice == \E c \in ChildSlots : child.pending_notices[c] > 0
ChildHasInflightNotice == \E c \in ChildSlots : child.inflight_notices[c] > 0

HeldChildMonitors ==
    { child.monitors[c] : c \in {k \in ChildSlots : child.monitors[k] # 0} }

HeldChildWaiterTimers ==
    { w.tok : w \in child.waiters }

HeldChildResources == HeldChildMonitors \cup HeldChildWaiterTimers

\* Runner indices are bounded capacity slots. The monitor token models the
\* exact runner incarnation (its PID in a child event), even across slot reuse.
ChildReport(c) == [sender |-> child.monitors[c], seq |-> child.seq[c]]

BoundChildRunners ==
    {child.runner[c] : c \in child_retained} \ {0}

ChildWaitTokens ==
    {0} \cup HeldChildWaiterTimers \cup child.cleanup_bag \cup (IF child.retired_wait_timer # 0 THEN {child.retired_wait_timer} ELSE {})

SubAttachments == {c \in Clients : sub.role[c] \in {"observer", "driver"}}
SubReservations == {c \in Clients : sub.role[c] = "editor_reserved"}
SubDrivers == {c \in Clients : sub.role[c] = "driver"}
IsQuestionOwner(c) == c \in SubAttachments /\ sub.role[c] = "driver" /\ sub.support_questions[c]
HasQuestionOwnerState(s) == \E c \in Clients : s.role[c] = "driver" /\ s.support_questions[c]
HasQuestionOwner == HasQuestionOwnerState(sub)

HeldSubResources ==
    { sub.monitors[c] : c \in {x \in Clients : sub.monitors[x] # 0} }
    \cup (IF sub.reclaim_timer # 0 THEN {sub.reclaim_timer} ELSE {})

SubReclaimTokens ==
    {0, sub.reclaim_timer} \cup sub.cleanup_bag \cup (IF sub.retired_reclaim_timer # 0 THEN {sub.retired_reclaim_timer} ELSE {})

TurnInteractionKinds == {"question", "provider_question", "tool_approval"}
IsQuestionInteraction(kind) == kind \in {"question", "provider_question"}
TurnInteractionTargets ==
    {0, turn.interaction_id} \cup (IF turn.next_interaction_id > 1 THEN {1, turn.next_interaction_id - 1} ELSE {})
TurnReplyMonProbes ==
    {0}
    \cup (IF turn.interaction = "pending" /\ IsQuestionInteraction(turn.interaction_kind) /\ ~turn.reply_alive
          THEN {turn.interaction_id}
          ELSE {})
    \cup (IF turn.next_interaction_id > 1
          THEN ({1, turn.next_interaction_id - 1} \ {0, turn.interaction_id})
          ELSE {})

TurnQueueEntryIdx(q, qid) ==
    IF \E i \in 1..Len(q) : q[i].id = qid
    THEN CHOOSE i \in 1..Len(q) : q[i].id = qid
    ELSE 0

RemoveQueueIdx(q, idx) ==
    [i \in 1..(Len(q) - 1) |-> IF i < idx THEN q[i] ELSE q[i + 1]]

TurnQueueIds ==
    {0} \cup {turn.queue[i].id : i \in 1..Len(turn.queue)} \cup (IF turn.next_q_id > 1 THEN {1, turn.next_q_id - 1} ELSE {})

TurnQueueRevsFor(qid) ==
    LET idx == TurnQueueEntryIdx(turn.queue, qid)
    IN IF idx > 0
       THEN {0, turn.queue[idx].rev, IF turn.queue[idx].rev > 1 THEN turn.queue[idx].rev - 1 ELSE 1}
       ELSE {0, 1}

TurnReclaimable ==
    ~EnableTurnExecution \/
        ( /\ turn.phase \in {"idle", "stopped", "failure"}
          /\ turn.active_tools = 0
          /\ turn.interaction = "none"
          /\ turn.queue = <<>>
          /\ ~turn.auto_approve )

\* ---------------------------------------------------------------------------
\* Initial State
\* ---------------------------------------------------------------------------

InitProv ==
    [ phase |-> "stopped",
      lease |-> 0,
      proc |-> 0,
      proc_alive |-> FALSE,
      monitor |-> 0,
      health_timer |-> 0,
      health_gen |-> 0,
      retry_timer |-> 0,
      retired_gen |-> 0,
      retired_health_timer |-> 0,
      retired_retry_timer |-> 0,
      stopping_reason |-> "none",
      failed |-> FALSE,
      retry_attempts |-> 0,
      next_res |-> 1,
      cleanup_bag |-> {},
      live_resources |-> {},
      starts |-> 0,
      failures |-> 0,
      health_installs |-> 0,
      resets |-> 0 ]

InitPers(enabled) ==
    [ enabled |-> enabled,
      dirty |-> FALSE,
      dirty_during_save |-> FALSE,
      timer |-> 0,
      retired_timer |-> 0,
      saving |-> FALSE,
      next_timer |-> 1,
      cleanup_bag |-> {},
      live_timers |-> {},
      changes |-> 0,
      failures |-> 0,
      restores |-> 0 ]

InitConn ==
    [ op |-> "none",
      op_ref |-> 0,
      op_target |-> 0,
      op_epoch |-> 0,
      op_method |-> "none",
      retired_ref |-> 0,
      retired_worker |-> 0,
      retired_owner |-> 0,
      current_target |-> 1,
      epoch |-> 1,
      admission |-> 0,
      worker |-> 0,
      owner |-> 0,
      handles |-> {},
      cleanup_bag |-> {},
      live_handles |-> {},
      next_ref |-> 1,
      next_handle |-> 1,
      ops |-> 0 ]

InitCont ==
    [ active_req |-> 0,
      retired_req |-> 0,
      checkpoint |-> 0,
      call_count |-> 0,
      calls |-> EmptyContCalls,
      dispatch |-> "none",
      dispatch_handle |-> 0,
      retired_attempt |-> 0,
      next_handle |-> 1,
      reconcile_staged |-> FALSE,
      reconcile_failed |-> FALSE,
      reconcile_failures |-> 0,
      saved |-> EmptySavedCont,
      cleanup_bag |-> {},
      live_handles |-> {},
      transcript_id |-> 0,
      has_boundaries |-> FALSE,
      branch_gen |-> 0,
      reqs |-> 0,
      ops |-> 0 ]

InitJobs ==
    [ id |-> [j \in JobSlots |-> 0],
      status |-> [j \in JobSlots |-> "absent"],
      services |-> [j \in JobSlots |-> "none"],
      mode |-> [j \in JobSlots |-> "none"],
      readiness |-> [j \in JobSlots |-> "none"],
      seq |-> [j \in JobSlots |-> 0],
      notice |-> [j \in JobSlots |-> "none"],
      epoch |-> [j \in JobSlots |-> 0],
      admissions |-> [j \in JobSlots |-> 0],
      retired_id |-> 0,
      cleanup_bag |-> {},
      live_monitors |-> {},
      next_seq |-> 1,
      cur_epoch |-> 1,
      ops |-> 0 ]

InitChild ==
    [ status |-> [c \in ChildSlots |-> "absent"],
      seq |-> [c \in ChildSlots |-> 0],
      runner |-> [c \in ChildSlots |-> 0],
      session |-> [c \in ChildSlots |-> FALSE],
      pending_notices |-> [c \in ChildSlots |-> 0],
      inflight_notices |-> [c \in ChildSlots |-> 0],
      waiters |-> {},
      monitors |-> [c \in ChildSlots |-> 0],
      retired_wait_timer |-> 0,
      replaced_reports |-> [c \in ChildSlots |-> [sender |-> 0, seq |-> 0]],
      cleanup_bag |-> {},
      live_resources |-> {},
      next_seq |-> 1,
      next_res |-> 1,
      active_runners |-> Runners,
      wait_ops |-> 0,
      admits |-> 0,
      follow_ups |-> 0,
      cancels |-> 0,
      runner_crashes |-> 0 ]

InitSub ==
    [ role |-> [c \in Clients |-> "none"],
      support_questions |-> [c \in Clients |-> FALSE],
      monitors |-> [c \in Clients |-> 0],
      reclaim_timer |-> 0,
      retired_reclaim_timer |-> 0,
      next_res |-> 1,
      cleanup_bag |-> {},
      live_resources |-> {},
      attaches |-> 0,
      ops |-> 0 ]

InitTurn ==
    [ phase |-> "idle",
      active_tools |-> 0,
      interaction |-> "none",
      interaction_kind |-> "none",
      interaction_id |-> 0,
      interaction_call |-> 0,
      next_interaction_id |-> 1,
      provider_ended |-> FALSE,
      reply_alive |-> FALSE,
      auto_approve |-> FALSE,
      queue |-> <<>>,
      saved_queue |-> <<>>,
      next_q_id |-> 1,
      starts |-> 0,
      ops |-> 0 ]

NoEvent == [op |-> "none", res |-> "ok"]

Init ==
    /\ prov = InitProv
    /\ \E pe \in (IF EnablePersistence THEN BOOLEAN ELSE {FALSE}) : pers = InitPers(pe)
    /\ conn = InitConn
    /\ cont = InitCont
    /\ jobs = InitJobs
    /\ child = InitChild
    /\ sub = InitSub
    /\ turn = InitTurn
    /\ session_stopped = FALSE
    /\ session_stops = 0
    /\ last_event = NoEvent

\* ---------------------------------------------------------------------------
\* 1. Provider Lifecycle & Resource Conservation Actions
\* ---------------------------------------------------------------------------

ProviderStart ==
    /\ EnableProvider
    /\ ~session_stopped
    /\ prov.phase = "stopped"
    /\ ~prov.failed
    /\ prov.starts < MaxProviderStarts
    /\ prov' = [prov EXCEPT !.phase = "starting", !.starts = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ProviderInstallLease ==
    /\ EnableProvider
    /\ IF ~session_stopped /\ prov.phase = "starting" /\ prov.lease = 0
       THEN LET h == prov.next_res
            IN /\ prov' = [prov EXCEPT !.lease = h,
                                       !.next_res = @ + 1,
                                       !.live_resources = @ \cup {h}]
               /\ last_event' = [op |-> "prov_install_lease", res |-> "ok"]
       ELSE /\ UNCHANGED prov
            /\ last_event' = [op |-> "prov_install_lease",
                              res |-> IF session_stopped \/ prov.phase # "starting" THEN "rejected_phase" ELSE "already_installed"]
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ProviderAttach ==
    /\ EnableProvider
    /\ ~session_stopped
    /\ prov.phase = "starting"
    /\ LET g == prov.next_res
           m == prov.next_res + 1
       IN prov' = [prov EXCEPT !.phase = "running",
                               !.proc = g,
                               !.proc_alive = TRUE,
                               !.monitor = m,
                               !.next_res = @ + 2,
                               !.live_resources = @ \cup {m}]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ProviderInstallHealthTimer ==
    /\ EnableProvider
    /\ IF ~session_stopped /\ prov.phase = "running" /\ prov.proc # 0
       THEN /\ prov.health_installs < MaxHealthTimers
            /\ LET h == prov.next_res
                   displaced == IF prov.health_timer # 0 THEN {prov.health_timer} ELSE {}
               IN /\ prov' = [prov EXCEPT !.health_timer = h,
                                          !.health_gen = prov.proc,
                                          !.retired_health_timer = IF prov.health_timer # 0 THEN prov.health_timer ELSE @,
                                          !.next_res = @ + 1,
                                          !.health_installs = @ + 1,
                                          !.cleanup_bag = @ \cup displaced,
                                          !.live_resources = @ \cup {h}]
                  /\ last_event' = [op |-> "prov_install_health_timer", res |-> "ok"]
       ELSE /\ UNCHANGED prov
            /\ last_event' = [op |-> "prov_install_health_timer", res |-> "rejected_phase"]
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ProviderHealthCheckDue(tok, gen) ==
    /\ EnableProvider
    /\ tok \in ProviderHealthTokens
    /\ gen \in ProviderProcGens
    /\ IF ~session_stopped /\ prov.phase = "running" /\ prov.health_timer # 0 /\ tok = prov.health_timer /\ prov.proc # 0 /\ gen = prov.proc /\ gen = prov.health_gen
       THEN IF prov.proc_alive
            THEN /\ prov' = [prov EXCEPT !.health_timer = 0,
                                         !.health_gen = 0,
                                         !.retired_health_timer = tok,
                                         !.failed = FALSE,
                                         !.retry_attempts = 0,
                                         !.live_resources = @ \ {tok}]
                 /\ last_event' = [op |-> "prov_health_due", tok |-> tok, gen |-> gen, res |-> "ok"]
            ELSE /\ prov' = [prov EXCEPT !.health_timer = 0,
                                         !.health_gen = 0,
                                         !.retired_health_timer = tok,
                                         !.live_resources = @ \ {tok}]
                 /\ last_event' = [op |-> "prov_health_due", tok |-> tok, gen |-> gen, res |-> "process_dead"]
       ELSE /\ UNCHANGED prov
            /\ last_event' = [op |-> "prov_health_due", res |-> "stale"]
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ProviderResetRetry(gen) ==
    /\ EnableProvider
    /\ gen \in ProviderProcGens
    /\ IF ~session_stopped /\ prov.phase = "running" /\ prov.proc # 0 /\ prov.proc_alive /\ gen = prov.proc /\ (prov.failed \/ prov.retry_attempts > 0)
       THEN /\ prov.resets < MaxProviderResets
            /\ prov' = [prov EXCEPT !.failed = FALSE,
                                    !.retry_attempts = 0,
                                    !.resets = @ + 1]
            /\ last_event' = [op |-> "prov_reset_retry", gen |-> gen, res |-> "ok"]
       ELSE /\ UNCHANGED prov
            /\ last_event' = [op |-> "prov_reset_retry", res |-> "stale_gen"]
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

\* Failure while starting has no live OS process (proc = 0), so lease clears immediately; failure while running retains lease until DOWN arrives.
ProviderFailure ==
    /\ EnableProvider
    /\ ~session_stopped
    /\ prov.phase \in {"starting", "running"}
    /\ prov.failures < MaxProviderFailures
    /\ (prov.phase = "running" => prov.proc_alive)
    /\ IF prov.phase = "starting"
       THEN LET clear_lease == EnforceLeaseClearOnFailure
                released == IF clear_lease /\ prov.lease # 0 THEN {prov.lease} ELSE {}
            IN prov' = [prov EXCEPT !.phase = "stopped",
                                    !.failed = TRUE,
                                    !.lease = IF clear_lease THEN 0 ELSE @,
                                    !.cleanup_bag = @ \cup released,
                                    !.failures = @ + 1]
       ELSE LET released == IF prov.health_timer # 0 THEN {prov.health_timer} ELSE {}
            IN prov' = [prov EXCEPT !.phase = "stopping",
                                    !.stopping_reason = "failure",
                                    !.failed = TRUE,
                                    !.health_timer = 0,
                                    !.health_gen = 0,
                                    !.retired_health_timer = IF prov.health_timer # 0 THEN prov.health_timer ELSE @,
                                    !.cleanup_bag = @ \cup released,
                                    !.failures = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ProviderBeginStop ==
    /\ EnableProvider
    /\ ~session_stopped
    /\ prov.resets < MaxProviderResets
    /\ prov.phase = "running"
    /\ prov.proc # 0
    /\ LET released == IF prov.health_timer # 0 THEN {prov.health_timer} ELSE {}
       IN prov' = [prov EXCEPT !.phase = "stopping",
                               !.stopping_reason = "stop",
                               !.health_timer = 0,
                               !.health_gen = 0,
                               !.retired_health_timer = IF prov.health_timer # 0 THEN prov.health_timer ELSE @,
                               !.cleanup_bag = @ \cup released,
                               !.resets = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

\* OS process dies before its DOWN notification is dequeued by Session.
ProviderProcDie ==
    /\ EnableProvider
    /\ prov.phase \in {"running", "stopping"}
    /\ prov.proc # 0
    /\ prov.proc_alive
    /\ (prov.phase = "running" => (~session_stopped /\ prov.failures < MaxProviderFailures))
    /\ prov' = [prov EXCEPT !.proc_alive = FALSE]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

\* Explicit process DOWN acknowledgement frees the monitor and finally releases the code lease; stale generation DOWN is ignored.
ProviderProcessDown(g) ==
    /\ EnableProvider
    /\ g \in ProviderProcGens
    /\ IF prov.phase \in {"running", "stopping"} /\ prov.proc # 0 /\ g = prov.proc
       THEN /\ ((prov.phase = "running" /\ prov.proc_alive) => (~session_stopped /\ prov.failures < MaxProviderFailures))
            /\ LET is_failure == (prov.phase = "running") \/ (prov.stopping_reason = "failure" /\ ~session_stopped)
                   clear_lease == ~is_failure \/ EnforceLeaseClearOnFailure
                   released ==
                       (IF clear_lease /\ prov.lease # 0 THEN {prov.lease} ELSE {})
                       \cup (IF prov.monitor # 0 THEN {prov.monitor} ELSE {})
                       \cup (IF prov.health_timer # 0 THEN {prov.health_timer} ELSE {})
               IN prov' = [prov EXCEPT !.phase = "stopped",
                                       !.proc = 0,
                                       !.proc_alive = FALSE,
                                       !.retired_gen = prov.proc,
                                       !.monitor = 0,
                                       !.health_timer = 0,
                                       !.health_gen = 0,
                                       !.retired_health_timer = IF prov.health_timer # 0 THEN prov.health_timer ELSE @,
                                       !.stopping_reason = "none",
                                       !.lease = IF clear_lease THEN 0 ELSE @,
                                       !.failed = is_failure,
                                       !.retry_attempts = IF is_failure THEN prov.retry_attempts ELSE 0,
                                       !.failures = IF prov.phase = "running" /\ @ < MaxProviderFailures THEN @ + 1 ELSE @,
                                       !.cleanup_bag = @ \cup released]
            /\ last_event' = [op |-> "prov_process_down", gen |-> g, res |-> "ok"]
       ELSE /\ UNCHANGED prov
            /\ last_event' = [op |-> "prov_process_down", res |-> "stale"]
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ProviderRetry ==
    /\ EnableProvider
    /\ IF ~session_stopped /\ prov.phase = "stopped" /\ prov.failed
       THEN /\ IF prov.retry_attempts < MaxRetryAttempts
               THEN prov' = [prov EXCEPT !.phase = "retrying",
                                         !.retry_attempts = @ + 1,
                                         !.retry_timer = 0]
               ELSE prov' = [prov EXCEPT !.phase = "terminal_failure"]
            /\ last_event' = NoEvent
       ELSE /\ UNCHANGED prov
            /\ last_event' = [op |-> "prov_retry", res |-> "rejected"]
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ProviderInstallRetryTimer ==
    /\ EnableProvider
    /\ IF ~session_stopped /\ prov.phase = "retrying" /\ prov.retry_timer = 0
       THEN LET h == prov.next_res
            IN /\ prov' = [prov EXCEPT !.retry_timer = h,
                                       !.next_res = @ + 1,
                                       !.live_resources = @ \cup {h}]
               /\ last_event' = [op |-> "prov_install_retry_timer", res |-> "ok"]
       ELSE /\ UNCHANGED prov
            /\ last_event' = [op |-> "prov_install_retry_timer",
                              res |-> IF session_stopped \/ prov.phase # "retrying" THEN "rejected_phase" ELSE "already_installed"]
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ProviderRetryDue(tok) ==
    /\ EnableProvider
    /\ tok \in ProviderRetryTokens
    /\ IF ~session_stopped /\ prov.phase = "retrying" /\ prov.retry_timer # 0 /\ tok = prov.retry_timer
       THEN /\ prov' = [prov EXCEPT !.phase = "starting",
                                    !.retry_timer = 0,
                                    !.retired_retry_timer = tok,
                                    !.live_resources = @ \ {tok}]
            /\ last_event' = [op |-> "prov_retry_due", tok |-> tok, res |-> "ok"]
       ELSE /\ UNCHANGED prov
            /\ last_event' = [op |-> "prov_retry_due", res |-> "stale"]
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ProviderStopEffect ==
    IF prov.proc # 0
    THEN LET released == IF prov.health_timer # 0 THEN {prov.health_timer} ELSE {}
         IN prov' = [prov EXCEPT !.phase = "stopping",
                                 !.stopping_reason = "stop",
                                 !.health_timer = 0,
                                 !.health_gen = 0,
                                 !.retired_health_timer = IF prov.health_timer # 0 THEN prov.health_timer ELSE @,
                                 !.cleanup_bag = @ \cup released]
    ELSE prov' = [prov EXCEPT !.phase = "stopped",
                              !.lease = 0,
                              !.health_timer = 0,
                              !.health_gen = 0,
                              !.retry_timer = 0,
                              !.retired_health_timer = IF prov.health_timer # 0 THEN prov.health_timer ELSE @,
                              !.retired_retry_timer = IF prov.retry_timer # 0 THEN prov.retry_timer ELSE @,
                              !.stopping_reason = "none",
                              !.failed = FALSE,
                              !.retry_attempts = 0,
                              !.cleanup_bag = @ \cup HeldProviderResources]

ProviderStop ==
    /\ EnableProvider
    /\ ~session_stopped
    /\ prov.resets < MaxProviderResets
    /\ prov.proc = 0
    /\ prov.phase # "stopped" \/ prov.failed \/ prov.retry_attempts > 0
    /\ prov' = [prov EXCEPT !.phase = "stopped",
                            !.lease = 0,
                            !.health_timer = 0,
                            !.health_gen = 0,
                            !.retry_timer = 0,
                            !.retired_health_timer = IF prov.health_timer # 0 THEN prov.health_timer ELSE @,
                            !.retired_retry_timer = IF prov.retry_timer # 0 THEN prov.retry_timer ELSE @,
                            !.stopping_reason = "none",
                            !.failed = FALSE,
                            !.retry_attempts = 0,
                            !.cleanup_bag = @ \cup HeldProviderResources,
                            !.resets = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ProviderDrainCleanup ==
    /\ EnableProvider
    /\ prov.cleanup_bag # {}
    /\ prov' = [prov EXCEPT !.live_resources = @ \ prov.cleanup_bag,
                            !.cleanup_bag = {}]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ProviderActions ==
    EnableProvider /\
        ( \/ ProviderStart
          \/ ProviderInstallLease
          \/ ProviderAttach
          \/ ProviderInstallHealthTimer
          \/ \E tok \in ProviderHealthTokens, gen \in (IF prov.proc # 0 THEN ProviderProcGens ELSE {0}) :
                 ((prov.phase # "running" \/ prov.health_timer = 0 \/ prov.proc = 0) => (tok = 0 /\ gen = 0))
                 /\ ProviderHealthCheckDue(tok, gen)
          \/ \E gen \in ProviderProcGens :
                 ((prov.phase # "running" \/ prov.proc = 0 \/ ~(prov.failed \/ prov.retry_attempts > 0)) => gen = 0)
                 /\ ProviderResetRetry(gen)
          \/ ProviderFailure
          \/ ProviderBeginStop
          \/ ProviderProcDie
          \/ \E gen \in ProviderProcGens :
                 ((prov.phase \notin {"running", "stopping"} \/ prov.proc = 0) => gen = 0)
                 /\ ProviderProcessDown(gen)
          \/ ProviderRetry
          \/ ProviderInstallRetryTimer
          \/ \E tok \in ProviderRetryTokens :
                 ((prov.phase # "retrying" \/ prov.retry_timer = 0) => tok = 0)
                 /\ ProviderRetryDue(tok)
          \/ ProviderStop
          \/ ProviderDrainCleanup )

\* ---------------------------------------------------------------------------
\* 2. Persistence Debounce & Dirty Bookkeeping Actions (with Reload Coupling)
\* ---------------------------------------------------------------------------

PersistChanged ==
    /\ EnablePersistence
    /\ IF ~pers.enabled
       THEN /\ UNCHANGED pers
            /\ last_event' = [op |-> "persist_changed", res |-> "disabled"]
       ELSE /\ ~session_stopped
            /\ pers.changes < MaxPersistChanges
            /\ pers' = [pers EXCEPT !.dirty = TRUE,
                                    !.dirty_during_save = (pers.saving \/ pers.dirty_during_save),
                                    !.timer = 0,
                                    !.retired_timer = IF pers.timer # 0 THEN pers.timer ELSE @,
                                    !.cleanup_bag = @ \cup (IF pers.timer # 0 THEN {pers.timer} ELSE {}),
                                    !.changes = @ + 1]
            /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

PersistScheduled ==
    /\ EnablePersistence
    /\ IF ~pers.enabled
       THEN /\ UNCHANGED pers
            /\ last_event' = [op |-> "persist_scheduled", res |-> "disabled"]
       ELSE IF session_stopped
            THEN /\ UNCHANGED pers
                 /\ last_event' = [op |-> "persist_scheduled", res |-> "session_stopped"]
            ELSE IF ~pers.dirty
                 THEN /\ UNCHANGED pers
                      /\ last_event' = [op |-> "persist_scheduled", res |-> "not_dirty"]
                 ELSE IF pers.saving
                      THEN /\ UNCHANGED pers
                           /\ last_event' = [op |-> "persist_scheduled", res |-> "saving"]
                      ELSE IF pers.timer # 0
                           THEN /\ UNCHANGED pers
                                /\ last_event' = [op |-> "persist_scheduled", res |-> "already_scheduled"]
                           ELSE LET t == pers.next_timer
                                IN /\ pers' = [pers EXCEPT !.timer = t,
                                                           !.next_timer = @ + 1,
                                                           !.live_timers = @ \cup {t}]
                                   /\ last_event' = [op |-> "persist_scheduled", res |-> "ok"]
    /\ UNCHANGED <<prov, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

PersistSaveDue(tok) ==
    /\ EnablePersistence
    /\ tok \in PersistTokens
    /\ IF pers.enabled /\ ~session_stopped /\ pers.dirty /\ pers.timer # 0 /\ tok = pers.timer /\ ~pers.saving
       THEN /\ pers' = [pers EXCEPT !.timer = 0,
                                    !.retired_timer = tok,
                                    !.saving = TRUE,
                                    !.dirty_during_save = FALSE,
                                    !.live_timers = @ \ {tok}]
            /\ last_event' = [op |-> "persist_save_due", tok |-> tok, res |-> "ok"]
       ELSE /\ UNCHANGED pers
            /\ last_event' = [op |-> "persist_save_due",
                              res |-> IF ~pers.enabled THEN "disabled" ELSE "ignored"]
    /\ UNCHANGED <<prov, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

PersistSaved ==
    /\ EnablePersistence
    /\ pers.saving
    /\ pers' = [pers EXCEPT !.saving = FALSE,
                            !.dirty = pers.dirty_during_save,
                            !.dirty_during_save = FALSE]
    /\ IF EnableTurnExecution
       THEN turn' = [turn EXCEPT !.saved_queue = turn.queue]
       ELSE UNCHANGED turn
    /\ last_event' = [op |-> "persist_saved", res |-> "ok"]
    /\ UNCHANGED <<prov, conn, cont, jobs, child, sub, session_stopped, session_stops>>

PersistFailed ==
    /\ EnablePersistence
    /\ IF ~pers.enabled
       THEN /\ UNCHANGED pers
            /\ last_event' = [op |-> "persist_failed", res |-> "disabled"]
       ELSE IF ~pers.saving
            THEN /\ UNCHANGED pers
                 /\ last_event' = [op |-> "persist_failed", res |-> "not_saving"]
            ELSE /\ pers.failures < MaxPersistFailures
                 /\ pers' = [pers EXCEPT !.saving = FALSE,
                                         !.dirty = TRUE,
                                         !.dirty_during_save = FALSE,
                                         !.failures = @ + 1]
                 /\ last_event' = [op |-> "persist_failed", res |-> "ok"]
    /\ UNCHANGED <<prov, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

PersistCancelEffect ==
    pers' = [pers EXCEPT !.timer = 0,
                         !.retired_timer = IF pers.timer # 0 THEN pers.timer ELSE @,
                         !.cleanup_bag = @ \cup (IF pers.timer # 0 THEN {pers.timer} ELSE {})]

CancelledContRequest ==
    [cont EXCEPT !.active_req = 0,
                 !.retired_req = IF cont.active_req # 0 THEN cont.active_req ELSE @,
                 !.dispatch = "none",
                 !.reconcile_staged = FALSE,
                 !.cleanup_bag = @ \cup HeldContinuationHandles,
                 !.dispatch_handle = 0,
                 !.retired_attempt = IF cont.dispatch_handle # 0 THEN cont.dispatch_handle ELSE @]

ContCancelRequestEffect ==
    cont' = CancelledContRequest

JobCommitInflightNoticesEffect ==
    IF EnableJobLedger
    THEN jobs' = [jobs EXCEPT !.notice = [j \in JobSlots |-> IF jobs.notice[j] = "inflight" THEN "delivered" ELSE jobs.notice[j]]]
    ELSE UNCHANGED jobs

JobRevertInflightNoticesEffect ==
    IF EnableJobLedger
    THEN jobs' = [jobs EXCEPT !.notice = [j \in JobSlots |-> IF jobs.notice[j] = "inflight" THEN "pending" ELSE jobs.notice[j]]]
    ELSE UNCHANGED jobs

ChildCommitInflightNoticesEffect ==
    IF EnableChildLedger
    THEN child' = [child EXCEPT !.inflight_notices = [c \in ChildSlots |-> 0]]
    ELSE UNCHANGED child

ChildRevertInflightNoticesEffect ==
    IF EnableChildLedger
    THEN child' = [child EXCEPT
                    !.pending_notices = [c \in ChildSlots |-> child.pending_notices[c] + child.inflight_notices[c]],
                    !.inflight_notices = [c \in ChildSlots |-> 0]]
    ELSE UNCHANGED child

\* A committed replacement drops conversation-owned records and notices. Cleanup and
\* replies are effects of that same commit; simply forgetting a waiter is not a reply.
\* The fresh ledger can reuse both a child ID (slot) and its sequence. Runner
\* incarnations and waiter keys remain unique; keep the resource allocator.
ChildReplaceEffect ==
    IF EnableChildLedger
    THEN child' = [child EXCEPT
                    !.status = InitChild.status,
                    !.seq = InitChild.seq,
                    !.runner = InitChild.runner,
                    !.session = InitChild.session,
                    !.pending_notices = InitChild.pending_notices,
                    !.inflight_notices = InitChild.inflight_notices,
                    !.waiters = {},
                    !.monitors = InitChild.monitors,
                    !.replaced_reports = [c \in ChildSlots |->
                        IF child.monitors[c] # 0 THEN ChildReport(c) ELSE child.replaced_reports[c]],
                    !.next_seq = InitChild.next_seq,
                    !.retired_wait_timer = IF HeldChildWaiterTimers # {}
                                          THEN CHOOSE t \in HeldChildWaiterTimers : TRUE
                                          ELSE @,
                    !.cleanup_bag = @ \cup HeldChildResources]
    ELSE UNCHANGED child

ChildReplacementEffects ==
    [halt_runners |-> BoundChildRunners, reply_replaced |-> HeldChildWaiterTimers]

ClearReclaimTimerEffect ==
    IF EnableSubscriberLifecycle /\ sub.reclaim_timer # 0
    THEN sub' = [sub EXCEPT !.cleanup_bag = @ \cup {sub.reclaim_timer}, !.retired_reclaim_timer = sub.reclaim_timer, !.reclaim_timer = 0]
    ELSE UNCHANGED sub

JobRestoreEffect(bump_epoch, count_op) ==
    jobs' = [jobs EXCEPT
           !.status = [j \in JobSlots |-> IF jobs.status[j] = "running" THEN "interrupted" ELSE jobs.status[j]],
           !.readiness = [j \in JobSlots |-> IF jobs.status[j] = "running" /\ jobs.readiness[j] = "waiting" THEN "timed_out" ELSE jobs.readiness[j]],
           !.notice = [j \in JobSlots |-> IF jobs.notice[j] = "inflight" \/ (jobs.status[j] = "running" /\ (jobs.services[j] # "none" \/ jobs.mode[j] = "background")) THEN "pending" ELSE jobs.notice[j]],
           !.cleanup_bag = @ \cup HeldJobMonitors,
           !.admissions = [j \in JobSlots |-> 0],
           !.cur_epoch = IF bump_epoch /\ jobs.cur_epoch < MaxJobEpochs THEN @ + 1 ELSE @,
           !.ops = IF count_op THEN @ + 1 ELSE @]

PersistRestored ==
    /\ EnablePersistence
    /\ IF ~pers.enabled
       THEN /\ UNCHANGED <<pers, jobs, cont, child, turn>>
            /\ last_event' = [op |-> "persist_restored", res |-> "disabled"]
       ELSE /\ ~session_stopped
            /\ (pers.restores < MaxPersistRestores \/ (EnableContinuation /\ cont.reconcile_failed))
            /\ IF \/ pers.dirty
                  \/ pers.timer # 0
                  \/ pers.saving
                  \/ (EnableJobLedger /\ (job_running # {} \/ JobHasInflightNotice # {}))
                  \/ (EnableChildLedger /\ child_retained # {})
                  \/ (EnableContinuation /\ (cont.active_req # 0 \/ cont.reconcile_failed \/ cont.reconcile_staged))
                  \/ (EnableTurnExecution /\ (turn.phase \notin {"idle", "stopped", "failure"} \/ turn.queue # turn.saved_queue))
               THEN TRUE ELSE FALSE
            /\ pers' = [pers EXCEPT !.dirty = FALSE,
                                    !.dirty_during_save = FALSE,
                                    !.timer = 0,
                                    !.retired_timer = IF pers.timer # 0 THEN pers.timer ELSE @,
                                    !.saving = FALSE,
                                    !.cleanup_bag = @ \cup (IF pers.timer # 0 THEN {pers.timer} ELSE {}),
                                    !.restores = IF EnableContinuation /\ cont.reconcile_failed THEN @ ELSE @ + 1]
            /\ IF EnableJobLedger
               THEN JobRestoreEffect(TRUE, FALSE)
               ELSE UNCHANGED jobs
            /\ ChildReplaceEffect
            /\ IF EnableContinuation /\ (cont.active_req # 0 \/ cont.reconcile_failed \/ cont.reconcile_staged \/ cont.checkpoint # cont.saved.checkpoint \/ cont.calls # cont.saved.calls)
               THEN cont' = [cont EXCEPT !.active_req = 0,
                                          !.retired_req = IF cont.active_req # 0 THEN cont.active_req ELSE @,
                                          !.checkpoint = cont.saved.checkpoint,
                                          !.call_count = cont.saved.call_count,
                                          !.calls = cont.saved.calls,
                                          !.transcript_id = cont.saved.transcript_id,
                                          !.has_boundaries = cont.saved.has_boundaries,
                                          !.dispatch = "none",
                                          !.reconcile_staged = FALSE,
                                          !.reconcile_failed = FALSE,
                                          !.cleanup_bag = @ \cup HeldContinuationHandles,
                                          !.dispatch_handle = 0,
                                          !.retired_attempt = IF cont.dispatch_handle # 0 THEN cont.dispatch_handle ELSE @]
               ELSE UNCHANGED cont
            /\ IF EnableTurnExecution
               THEN turn' = [turn EXCEPT !.phase = IF turn.phase \in {"idle", "stopped", "failure"} THEN turn.phase ELSE "stopped",
                                         !.active_tools = 0,
                                         !.interaction = "none",
                                         !.interaction_kind = "none",
                                         !.interaction_id = 0,
                                         !.interaction_call = 0,
                                         !.provider_ended = FALSE,
                                         !.reply_alive = FALSE,
                                         !.auto_approve = FALSE,
                                         !.queue = turn.saved_queue]
               ELSE UNCHANGED turn
            /\ last_event' = [op |-> "persist_restored", res |-> "ok", child_effects |-> ChildReplacementEffects]
    /\ UNCHANGED <<prov, conn, sub, session_stopped, session_stops>>

PersistDrainCleanup ==
    /\ EnablePersistence
    /\ pers.cleanup_bag # {}
    /\ pers' = [pers EXCEPT !.live_timers = @ \ pers.cleanup_bag,
                            !.cleanup_bag = {}]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

PersistenceActions ==
    EnablePersistence /\
        ( \/ PersistChanged
          \/ PersistScheduled
          \/ \E tok \in PersistTokens : PersistSaveDue(tok)
          \/ PersistSaved
          \/ PersistFailed
          \/ PersistRestored
          \/ PersistDrainCleanup )

\* ---------------------------------------------------------------------------
\* 3. Connection Setup Fencing Actions (Coupled with Subscriber Role)
\* ---------------------------------------------------------------------------

\* caller is the authorizing :driver (owner when notify = nil, or notify.subscriber when notify # nil); :viewer callers are always rejected.
ConnBegin(target, caller, method) ==
    /\ EnableConnection
    /\ ~session_stopped
    /\ target \in Targets
    /\ caller \in Clients
    /\ method \in ConnMethods
    /\ IF EnableSubscriberLifecycle /\ sub.role[caller] # "driver"
       THEN /\ UNCHANGED conn
            /\ last_event' = [op |-> "conn_begin", res |-> "not_driver"]
       ELSE /\ conn.ops < MaxConnOps
            /\ LET ref == conn.next_ref
                   adm == conn.next_handle
                   displaced == IF conn.op = "pending" THEN conn.handles ELSE {}
               IN /\ conn' = [conn EXCEPT !.op = "pending",
                                          !.op_ref = ref,
                                          !.op_target = target,
                                          !.op_epoch = conn.epoch,
                                          !.op_method = method,
                                          !.retired_ref = IF conn.op_ref # 0 THEN conn.op_ref ELSE @,
                                          !.retired_worker = IF conn.worker # 0 THEN conn.worker ELSE @,
                                          !.retired_owner = IF conn.owner # 0 THEN conn.owner ELSE @,
                                          !.admission = adm,
                                          !.worker = 0,
                                          !.owner = caller,
                                          !.handles = {adm},
                                          !.cleanup_bag = @ \cup displaced,
                                          !.live_handles = @ \cup {adm},
                                          !.next_ref = @ + 1,
                                          !.next_handle = @ + 1,
                                          !.ops = @ + 1]
                  /\ last_event' = [op |-> "conn_begin", res |-> "ok"]
    /\ UNCHANGED <<prov, pers, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ConnIsStaleTargetOrEpoch(expected) ==
    \/ expected # conn.current_target
    \/ (conn.op # "none" /\ (conn.op_target # conn.current_target \/ conn.op_epoch # conn.epoch))

ConnRegisterWorker(expected, ref, owner) ==
    /\ EnableConnection
    /\ expected \in Targets
    /\ ref \in ConnRefs
    /\ owner \in ConnOwners
    /\ IF session_stopped
       THEN /\ UNCHANGED conn
            /\ last_event' = [op |-> "conn_register_worker", target |-> expected, ref |-> ref, owner |-> owner, res |-> "session_stopped"]
       ELSE IF ConnIsStaleTargetOrEpoch(expected)
            THEN /\ UNCHANGED conn
                 /\ last_event' = [op |-> "conn_register_worker", target |-> expected, ref |-> ref, owner |-> owner, res |-> "stale_target"]
            ELSE IF ~(ref > 0 /\ ref < conn.next_ref)
                 THEN /\ UNCHANGED conn
                      /\ last_event' = [op |-> "conn_register_worker", target |-> expected, ref |-> ref, owner |-> owner, res |-> "invalid_ref"]
                 ELSE IF conn.op = "none" \/ ref # conn.op_ref
                      THEN /\ UNCHANGED conn
                           /\ last_event' = [op |-> "conn_register_worker", target |-> expected, ref |-> ref, owner |-> owner, res |-> "superseded"]
                      ELSE IF conn.op # "pending"
                           THEN /\ UNCHANGED conn
                                /\ last_event' = [op |-> "conn_register_worker", target |-> expected, ref |-> ref, owner |-> owner, res |-> "not_pending"]
                           ELSE IF owner = 0 \/ owner # conn.owner \/ (EnableSubscriberLifecycle /\ sub.role[owner] # "driver")
                                THEN /\ UNCHANGED conn
                                     /\ last_event' = [op |-> "conn_register_worker", target |-> expected, ref |-> ref, owner |-> owner, res |-> "not_connection_actor"]
                                ELSE IF conn.worker # 0
                                     THEN /\ UNCHANGED conn
                                          /\ last_event' = [op |-> "conn_register_worker", target |-> expected, ref |-> ref, owner |-> owner, res |-> "worker_already_registered"]
                                     ELSE LET w == conn.next_handle
                                          IN /\ conn' = [conn EXCEPT !.worker = w,
                                                                     !.handles = @ \cup {w},
                                                                     !.live_handles = @ \cup {w},
                                                                     !.next_handle = @ + 1]
                                             /\ last_event' = [op |-> "conn_register_worker", target |-> expected, ref |-> ref, owner |-> owner, res |-> "ok"]
    /\ UNCHANGED <<prov, pers, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ConnAuthorize(expected, ref, cred_ok) ==
    /\ EnableConnection
    /\ expected \in Targets
    /\ ref \in ConnRefs
    /\ cred_ok \in BOOLEAN
    /\ LET stale == ConnIsStaleTargetOrEpoch(expected)
           valid_ref == (ref > 0 /\ ref < conn.next_ref)
           m == (conn.op # "none" /\ ref = conn.op_ref)
           eff_vr == IF stale THEN FALSE ELSE valid_ref
           eff_m == IF ~stale /\ valid_ref THEN m ELSE FALSE
           eff_cred == IF ~stale /\ valid_ref /\ m /\ conn.op = "pending" THEN cred_ok ELSE FALSE
           outcome ==
               IF EnforceConnStaleTargetFirst THEN
                   IF stale THEN "stale_target"
                   ELSE IF ~valid_ref THEN "invalid_ref"
                   ELSE IF conn.op = "none" \/ ref # conn.op_ref THEN "superseded"
                   ELSE IF conn.op = "committed" THEN "already_committed"
                   ELSE IF conn.op = "cancelled" THEN "cancelled"
                   ELSE IF conn.op = "failed" THEN "credential_store_failed"
                   ELSE IF ~cred_ok THEN "credential_store_failed"
                   ELSE "ok"
               ELSE
                   \* Historical implementation bug: returns already_committed before stale-target check
                   IF conn.op = "committed" /\ ref = conn.op_ref THEN "already_committed"
                   ELSE IF stale THEN "stale_target"
                   ELSE IF ~valid_ref THEN "invalid_ref"
                   ELSE IF conn.op = "none" \/ ref # conn.op_ref THEN "superseded"
                   ELSE IF conn.op \in {"cancelled", "failed"} THEN "cancelled"
                   ELSE IF ~cred_ok THEN "credential_store_failed"
                   ELSE "ok"
       IN last_event' = [op |-> "conn_authorize",
                         stale |-> stale,
                         match |-> eff_m,
                         valid_ref |-> eff_vr,
                         cred |-> eff_cred,
                         res |-> outcome]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ConnCancel(ref) ==
    /\ EnableConnection
    /\ ref \in ConnRefs
    /\ IF conn.op = "pending" /\ ref = conn.op_ref
       THEN /\ conn' = [conn EXCEPT !.op = "cancelled",
                                    !.retired_worker = IF conn.worker # 0 THEN conn.worker ELSE @,
                                    !.retired_owner = IF conn.owner # 0 THEN conn.owner ELSE @,
                                    !.cleanup_bag = @ \cup conn.handles,
                                    !.admission = 0,
                                    !.worker = 0,
                                    !.owner = 0,
                                    !.handles = {}]
            /\ last_event' = [op |-> "conn_cancel", match |-> TRUE, res |-> "ok"]
       ELSE /\ UNCHANGED conn
            /\ last_event' = [op |-> "conn_cancel", match |-> FALSE, res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ConnCommitted(ref, writer, method, store_ok) ==
    /\ EnableConnection
    /\ ref \in ConnRefs
    /\ writer \in ConnWriters
    /\ method \in ConnMethods
    /\ store_ok \in BOOLEAN
    /\ IF conn.op = "pending" /\ ref = conn.op_ref
       THEN IF conn.op_target # conn.current_target \/ conn.op_epoch # conn.epoch
            THEN /\ UNCHANGED conn
                 /\ last_event' = [op |-> "conn_commit", match |-> TRUE, res |-> "stale_target"]
            ELSE IF conn.worker = 0 \/ writer # conn.worker
                 THEN /\ UNCHANGED conn
                      /\ last_event' = [op |-> "conn_commit", match |-> TRUE, writer |-> writer, res |-> "unauthorized_writer"]
                 ELSE IF method # conn.op_method
                      THEN /\ UNCHANGED conn
                           /\ last_event' = [op |-> "conn_commit", match |-> TRUE, writer |-> writer, method |-> method, res |-> "method_mismatch"]
                      ELSE IF ~store_ok
                           THEN /\ conn' = [conn EXCEPT !.op = "failed",
                                                        !.retired_worker = IF conn.worker # 0 THEN conn.worker ELSE @,
                                                        !.retired_owner = IF conn.owner # 0 THEN conn.owner ELSE @,
                                                        !.cleanup_bag = @ \cup conn.handles,
                                                        !.admission = 0,
                                                        !.worker = 0,
                                                        !.owner = 0,
                                                        !.handles = {}]
                                /\ last_event' = [op |-> "conn_commit", match |-> TRUE, writer |-> writer, method |-> method, store_ok |-> FALSE, res |-> "credential_store_failed"]
                           ELSE /\ conn' = [conn EXCEPT !.op = "committed",
                                                        !.retired_worker = IF conn.worker # 0 THEN conn.worker ELSE @,
                                                        !.retired_owner = IF conn.owner # 0 THEN conn.owner ELSE @,
                                                        !.cleanup_bag = @ \cup conn.handles,
                                                        !.admission = 0,
                                                        !.worker = 0,
                                                        !.owner = 0,
                                                        !.handles = {}]
                                /\ last_event' = [op |-> "conn_commit", match |-> TRUE, writer |-> writer, method |-> method, store_ok |-> TRUE, res |-> "ok"]
       ELSE /\ UNCHANGED conn
            /\ last_event' = [op |-> "conn_commit", match |-> FALSE, res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ConnFailed(ref) ==
    /\ EnableConnection
    /\ ref \in ConnRefs
    /\ IF conn.op = "pending" /\ ref = conn.op_ref
       THEN /\ conn' = [conn EXCEPT !.op = "failed",
                                    !.retired_worker = IF conn.worker # 0 THEN conn.worker ELSE @,
                                    !.retired_owner = IF conn.owner # 0 THEN conn.owner ELSE @,
                                    !.cleanup_bag = @ \cup conn.handles,
                                    !.admission = 0,
                                    !.worker = 0,
                                    !.owner = 0,
                                    !.handles = {}]
            /\ last_event' = [op |-> "conn_fail", match |-> TRUE, res |-> "ok"]
       ELSE /\ UNCHANGED conn
            /\ last_event' = [op |-> "conn_fail", match |-> FALSE, res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ConnDependencyDown(dep) ==
    /\ EnableConnection
    /\ conn.op = "pending"
    /\ dep \in conn.handles
    /\ conn' = [conn EXCEPT !.op = "cancelled",
                            !.retired_worker = IF conn.worker # 0 THEN conn.worker ELSE @,
                            !.retired_owner = IF conn.owner # 0 THEN conn.owner ELSE @,
                            !.cleanup_bag = @ \cup (conn.handles \ {dep}),
                            !.live_handles = @ \ {dep},
                            !.admission = 0,
                            !.worker = 0,
                            !.owner = 0,
                            !.handles = {}]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ConnSelectionChanged(new_target) ==
    /\ EnableConnection
    /\ ~session_stopped
    /\ conn.ops < MaxConnOps
    /\ new_target \in Targets
    /\ new_target # conn.current_target
    /\ conn' = [conn EXCEPT !.current_target = new_target,
                            !.epoch = @ + 1,
                            !.ops = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ConnInvalidateEffect ==
    conn' = [conn EXCEPT !.epoch = @ + 1,
                         !.op = "none",
                         !.retired_ref = IF conn.op_ref # 0 THEN conn.op_ref ELSE @,
                         !.retired_worker = IF conn.worker # 0 THEN conn.worker ELSE @,
                         !.retired_owner = IF conn.owner # 0 THEN conn.owner ELSE @,
                         !.op_ref = 0,
                         !.op_target = 0,
                         !.op_epoch = 0,
                         !.op_method = "none",
                         !.cleanup_bag = @ \cup (IF conn.op = "pending" THEN conn.handles ELSE {}),
                         !.admission = 0,
                         !.worker = 0,
                         !.owner = 0,
                         !.handles = {}]

ConnInvalidate ==
    /\ EnableConnection
    /\ ~session_stopped
    /\ conn.ops < MaxConnOps
    /\ conn.op # "none"
    /\ conn' = [conn EXCEPT !.epoch = @ + 1,
                            !.op = "none",
                            !.retired_ref = IF conn.op_ref # 0 THEN conn.op_ref ELSE @,
                            !.retired_worker = IF conn.worker # 0 THEN conn.worker ELSE @,
                            !.retired_owner = IF conn.owner # 0 THEN conn.owner ELSE @,
                            !.op_ref = 0,
                            !.op_target = 0,
                            !.op_epoch = 0,
                            !.op_method = "none",
                            !.cleanup_bag = @ \cup (IF conn.op = "pending" THEN conn.handles ELSE {}),
                            !.admission = 0,
                            !.worker = 0,
                            !.owner = 0,
                            !.handles = {},
                            !.ops = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ConnDrainCleanup ==
    /\ EnableConnection
    /\ conn.cleanup_bag # {}
    /\ conn' = [conn EXCEPT !.live_handles = @ \ conn.cleanup_bag,
                            !.cleanup_bag = {}]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ConnectionActions ==
    EnableConnection /\
        ( \/ \E t \in Targets, c \in Clients, m \in ConnMethods :
                 ((EnableSubscriberLifecycle /\ sub.role[c] # "driver") => (t = 1 /\ m = "api_key"))
                 /\ ConnBegin(t, c, m)
          \/ \E t \in Targets, ref \in ConnRefs, owner \in ConnOwners :
                 /\ ((session_stopped \/ conn.op # "pending") => (t = conn.current_target /\ (ref = conn.op_ref \/ ref = conn.retired_ref) /\ owner = (IF conn.owner # 0 THEN conn.owner ELSE 1)))
                 /\ ((~session_stopped /\ conn.op = "pending") =>
                        ((t # conn.current_target => (ref = conn.op_ref /\ owner = conn.owner))
                         /\ (ref # conn.op_ref => (t = conn.current_target /\ owner = conn.owner))
                         /\ (owner # conn.owner => (t = conn.current_target /\ ref = conn.op_ref))))
                 /\ ConnRegisterWorker(t, ref, owner)
          \/ \E t \in Targets, ref \in ConnRefs, cred \in BOOLEAN :
                 /\ ((EnforceConnStaleTargetFirst /\ ConnIsStaleTargetOrEpoch(t)) => (ref = 0 /\ ~cred))
                 /\ ((~(ref > 0 /\ ref < conn.next_ref) \/ conn.op # "pending" \/ ref # conn.op_ref) => ~cred)
                 /\ ConnAuthorize(t, ref, cred)
          \/ \E ref \in ConnRefs : ConnCancel(ref)
          \/ \E ref \in ConnRefs, w \in ConnWriters, m \in ConnMethods, sok \in BOOLEAN :
                 /\ ((conn.op # "pending" \/ ref # conn.op_ref \/ conn.op_target # conn.current_target \/ conn.op_epoch # conn.epoch) => (w = 0 /\ m = "api_key" /\ ~sok))
                 /\ ((conn.op = "pending" /\ ref = conn.op_ref /\ conn.op_target = conn.current_target /\ conn.op_epoch = conn.epoch /\ (conn.worker = 0 \/ w # conn.worker)) => (m = "api_key" /\ ~sok))
                 /\ ((conn.op = "pending" /\ ref = conn.op_ref /\ conn.op_target = conn.current_target /\ conn.op_epoch = conn.epoch /\ conn.worker # 0 /\ w = conn.worker /\ m # conn.op_method) => ~sok)
                 /\ ConnCommitted(ref, w, m, sok)
          \/ \E ref \in ConnRefs : ConnFailed(ref)
          \/ \E dep \in conn.handles : ConnDependencyDown(dep)
          \/ \E t \in Targets : ConnSelectionChanged(t)
          \/ ConnInvalidate
          \/ ConnDrainCleanup )

\* ---------------------------------------------------------------------------
\* 4. Continuation Tool-Effect Admission, Dispatch & Branch Safety Actions
\* ---------------------------------------------------------------------------

ContBeginRequest ==
    /\ EnableContinuation
    /\ ~EnableTurnExecution
    /\ ~session_stopped
    /\ cont.active_req = 0
    /\ IF cont.checkpoint # 0 \/ cont.reconcile_failed
       THEN /\ UNCHANGED cont
            /\ last_event' = [op |-> "cont_begin_request", res |-> "effect_reconciliation_required"]
       ELSE /\ cont.reqs < MaxContReqs
            /\ LET req == cont.next_handle
                   h == cont.next_handle + 1
               IN /\ cont' = [cont EXCEPT !.active_req = req,
                                          !.dispatch = "assessing",
                                          !.dispatch_handle = h,
                                          !.next_handle = cont.next_handle + 2,
                                          !.live_handles = @ \cup {h},
                                          !.reqs = @ + 1]
                  /\ last_event' = [op |-> "cont_begin_request", res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContResumeDispatch ==
    /\ EnableContinuation
    /\ ~session_stopped
    /\ cont.active_req # 0
    /\ cont.checkpoint # 0
    /\ ContCheckpointDone
    /\ cont.dispatch = "none"
    /\ cont.ops < MaxContOps
    /\ LET h == cont.next_handle
       IN /\ cont' = [cont EXCEPT !.dispatch = "assessing",
                                  !.dispatch_handle = h,
                                  !.next_handle = @ + 1,
                                  !.live_handles = @ \cup {h},
                                  !.ops = @ + 1]
          /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContAssessDispatch(att, outcome) ==
    /\ EnableContinuation
    /\ att \in ContAttemptProbes
    /\ outcome \in {"admitted", "refused"}
    /\ IF cont.active_req # 0 /\ cont.dispatch = "assessing" /\ cont.dispatch_handle # 0 /\ att = cont.dispatch_handle
       THEN IF outcome = "admitted"
            THEN /\ cont' = [cont EXCEPT !.dispatch = "admitted"]
                 /\ IF EnableTurnExecution /\ turn.phase = "admitting"
                    THEN turn' = [turn EXCEPT !.phase = "starting"]
                    ELSE UNCHANGED turn
                 /\ JobCommitInflightNoticesEffect
                 /\ ChildCommitInflightNoticesEffect
                 /\ last_event' = [op |-> "cont_assess_dispatch", att |-> att, outcome |-> "admitted", res |-> "ok"]
            ELSE /\ ((JobHasInflightNotice = {} /\ ~ChildHasInflightNotice) \/ cont.ops < MaxContOps)
                 /\ cont' = [cont EXCEPT !.dispatch = "refused",
                                          !.retired_attempt = IF cont.dispatch_handle # 0 THEN cont.dispatch_handle ELSE @,
                                          !.cleanup_bag = @ \cup HeldContinuationHandles,
                                          !.dispatch_handle = 0,
                                          !.ops = IF (JobHasInflightNotice # {} \/ ChildHasInflightNotice) THEN @ + 1 ELSE @]
                 /\ IF EnableTurnExecution /\ turn.phase \notin {"idle", "stopped", "failure"}
                    THEN turn' = [turn EXCEPT !.phase = "stopped", !.active_tools = 0, !.interaction = "none", !.interaction_kind = "none", !.interaction_id = 0, !.interaction_call = 0, !.provider_ended = FALSE, !.reply_alive = FALSE, !.auto_approve = FALSE]
                    ELSE UNCHANGED turn
                 /\ JobRevertInflightNoticesEffect
                 /\ ChildRevertInflightNoticesEffect
                 /\ last_event' = [op |-> "cont_assess_dispatch", att |-> att, outcome |-> "refused", res |-> "ok"]
       ELSE /\ UNCHANGED <<cont, turn, jobs, child>>
            /\ last_event' = [op |-> "cont_assess_dispatch", res |-> "stale_attempt"]
    /\ UNCHANGED <<prov, pers, conn, sub, session_stopped, session_stops>>

ContFinishRefused ==
    /\ EnableContinuation
    /\ cont.active_req # 0
    /\ cont.dispatch = "refused"
    /\ ContCheckpointDone
    /\ LET new_tid == IF cont.checkpoint # 0 THEN cont.transcript_id + 1 ELSE cont.transcript_id
           new_hb == IF cont.checkpoint # 0 THEN TRUE ELSE cont.has_boundaries
           new_saved == [checkpoint |-> 0, call_count |-> 0, calls |-> EmptyContCalls, transcript_id |-> new_tid, has_boundaries |-> new_hb]
       IN cont' = [cont EXCEPT !.active_req = 0,
                               !.retired_req = cont.active_req,
                               !.checkpoint = 0,
                               !.call_count = 0,
                               !.calls = EmptyContCalls,
                               !.dispatch = "none",
                               !.reconcile_staged = FALSE,
                               !.cleanup_bag = @ \cup HeldContinuationHandles,
                               !.dispatch_handle = 0,
                               !.retired_attempt = IF cont.dispatch_handle # 0 THEN cont.dispatch_handle ELSE @,
                               !.transcript_id = new_tid,
                               !.has_boundaries = new_hb,
                               !.saved = new_saved]
    /\ IF EnableTurnExecution /\ turn.phase \notin {"idle", "stopped", "failure"}
       THEN turn' = [turn EXCEPT !.phase = "stopped", !.active_tools = 0, !.interaction = "none", !.interaction_kind = "none", !.interaction_id = 0, !.interaction_call = 0, !.provider_ended = FALSE, !.reply_alive = FALSE, !.auto_approve = FALSE]
       ELSE UNCHANGED turn
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, session_stopped, session_stops>>

ContDispatchWorkerDown(h) ==
    /\ EnableContinuation
    /\ h \in (cont.live_handles \cup {0})
    /\ IF cont.dispatch_handle # 0 /\ h = cont.dispatch_handle
       THEN /\ ((JobHasInflightNotice = {} /\ ~ChildHasInflightNotice) \/ cont.ops < MaxContOps)
            /\ cont' = [cont EXCEPT !.active_req = 0,
                                    !.retired_req = IF cont.active_req # 0 THEN cont.active_req ELSE @,
                                    !.dispatch = "none",
                                    !.dispatch_handle = 0,
                                    !.retired_attempt = h,
                                    !.reconcile_staged = FALSE,
                                    !.live_handles = @ \ {h},
                                    !.ops = IF (JobHasInflightNotice # {} \/ ChildHasInflightNotice) THEN @ + 1 ELSE @]
            /\ IF EnableTurnExecution /\ turn.phase \notin {"idle", "stopped", "failure"}
               THEN turn' = [turn EXCEPT !.phase = "failure", !.active_tools = 0, !.interaction = "none", !.interaction_kind = "none", !.interaction_id = 0, !.interaction_call = 0, !.provider_ended = FALSE, !.reply_alive = FALSE, !.auto_approve = FALSE]
               ELSE UNCHANGED turn
            /\ JobRevertInflightNoticesEffect
            /\ ChildRevertInflightNoticesEffect
            /\ last_event' = NoEvent
       ELSE IF h \in cont.cleanup_bag
            THEN /\ cont' = [cont EXCEPT !.cleanup_bag = @ \ {h},
                                         !.live_handles = @ \ {h}]
                 /\ UNCHANGED <<turn, jobs, child>>
                 /\ last_event' = NoEvent
            ELSE /\ UNCHANGED <<cont, turn, jobs, child>>
                 /\ last_event' = [op |-> "cont_dispatch_worker_down", res |-> "ignored"]
    /\ UNCHANGED <<prov, pers, conn, sub, session_stopped, session_stops>>

ContDrainCleanup ==
    /\ EnableContinuation
    /\ cont.cleanup_bag # {}
    /\ cont' = [cont EXCEPT !.live_handles = @ \ cont.cleanup_bag,
                            !.cleanup_bag = {}]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContCheckpointToolGroup(n) ==
    /\ EnableContinuation
    /\ ~EnableTurnExecution
    /\ ~session_stopped
    /\ n \in ContCalls
    /\ cont.active_req # 0
    /\ cont.dispatch = "admitted"
    /\ ContCheckpointDone
    /\ LET new_cp == cont.checkpoint + 1
           new_calls == [k \in ContCalls |-> IF k <= n THEN [status |-> "pending", approval |-> "ready", was_admitted |-> FALSE, completed_by |-> "none"] ELSE EmptyContCall]
           new_saved == [checkpoint |-> new_cp, call_count |-> n, calls |-> new_calls, transcript_id |-> cont.transcript_id, has_boundaries |-> cont.has_boundaries]
       IN cont' = [cont EXCEPT !.checkpoint = new_cp,
                               !.call_count = n,
                               !.calls = new_calls,
                               !.dispatch = "none",
                               !.reconcile_staged = FALSE,
                               !.cleanup_bag = @ \cup HeldContinuationHandles,
                               !.dispatch_handle = 0,
                               !.retired_attempt = IF cont.dispatch_handle # 0 THEN cont.dispatch_handle ELSE @,
                               !.saved = new_saved]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContAdmitToolEffect(r, c, call) ==
    /\ EnableContinuation
    /\ r \in ContReqProbes
    /\ c \in ContCpProbes
    /\ call \in ContCalls
    /\ IF cont.active_req # 0 /\ r = cont.active_req /\ cont.checkpoint # 0 /\ c = cont.checkpoint /\ call <= cont.call_count /\ cont.calls[call].status = "pending" /\ ~cont.reconcile_staged
       THEN IF EnableTurnExecution /\ ((turn.interaction = "pending" /\ turn.interaction_kind = "tool_approval" /\ turn.interaction_call = call) \/ cont.calls[call].approval = "required")
            THEN /\ UNCHANGED cont
                 /\ last_event' = [op |-> "cont_admit_tool", req |-> r, cp |-> c, call |-> call, res |-> "approval_pending"]
            ELSE /\ cont' = [cont EXCEPT !.calls[call].status = "admitted",
                                         !.calls[call].was_admitted = TRUE,
                                         !.saved.calls[call].status = "admitted",
                                         !.saved.calls[call].was_admitted = TRUE]
                 /\ last_event' = [op |-> "cont_admit_tool", req |-> r, cp |-> c, call |-> call, res |-> "ok"]
       ELSE /\ UNCHANGED cont
            /\ last_event' = [op |-> "cont_admit_tool", req |-> r, cp |-> c, call |-> call, res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContCompleteToolEffect(r, c, call, payload_call) ==
    /\ EnableContinuation
    /\ r \in ContReqProbes
    /\ c \in ContCpProbes
    /\ call \in ContCalls
    /\ payload_call \in ContCalls
    /\ IF cont.active_req # 0 /\ r = cont.active_req /\ cont.checkpoint # 0 /\ c = cont.checkpoint /\ call <= cont.call_count /\ ~cont.reconcile_staged
       THEN IF payload_call # call
            THEN /\ UNCHANGED cont
                 /\ last_event' = [op |-> "cont_complete_tool", req |-> r, cp |-> c, call |-> call, payload_call |-> payload_call, res |-> "call_mismatch"]
            ELSE IF EnableTurnExecution /\ turn.interaction = "pending" /\ turn.interaction_call = call
                 THEN /\ UNCHANGED cont
                      /\ last_event' = [op |-> "cont_complete_tool", req |-> r, cp |-> c, call |-> call, payload_call |-> payload_call, res |-> "interaction_pending"]
                 ELSE IF cont.calls[call].status = "admitted" \/ (~EnforceToolAdmission /\ cont.calls[call].status = "pending")
                      THEN /\ cont' = [cont EXCEPT !.calls[call].status = "completed",
                                                   !.calls[call].completed_by = "effect",
                                                   !.saved.calls[call].status = "completed",
                                                   !.saved.calls[call].completed_by = "effect"]
                           /\ last_event' = [op |-> "cont_complete_tool", req |-> r, cp |-> c, call |-> call, payload_call |-> payload_call, res |-> "ok"]
                      ELSE IF cont.calls[call].status = "pending"
                           THEN /\ UNCHANGED cont
                                /\ last_event' = [op |-> "cont_complete_tool", req |-> r, cp |-> c, call |-> call, payload_call |-> payload_call, res |-> "effect_not_admitted"]
                           ELSE /\ UNCHANGED cont
                                /\ last_event' = [op |-> "cont_complete_tool", req |-> r, cp |-> c, call |-> call, payload_call |-> payload_call, res |-> "rejected"]
       ELSE /\ UNCHANGED cont
            /\ last_event' = [op |-> "cont_complete_tool", req |-> r, cp |-> c, call |-> call, payload_call |-> payload_call, res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContCancelUnadmittedTool(r, c, call) ==
    /\ EnableContinuation
    /\ r \in ContReqProbes
    /\ c \in ContCpProbes
    /\ call \in ContCalls
    /\ IF cont.active_req # 0 /\ r = cont.active_req /\ cont.checkpoint # 0 /\ c = cont.checkpoint /\ call <= cont.call_count /\ cont.calls[call].status = "pending" /\ ~cont.reconcile_staged /\ (~EnableTurnExecution \/ turn.interaction # "pending" \/ turn.interaction_call # call)
       THEN /\ cont' = [cont EXCEPT !.calls[call].status = "completed",
                                    !.calls[call].completed_by = "cancelled"]
            /\ last_event' = [op |-> "cont_cancel_unadmitted", req |-> r, cp |-> c, call |-> call, res |-> "ok"]
       ELSE /\ UNCHANGED cont
            /\ last_event' = [op |-> "cont_cancel_unadmitted", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContStopWaitingTool(r, c, call) ==
    /\ EnableContinuation
    /\ r \in ContReqProbes
    /\ c \in ContCpProbes
    /\ call \in ContCalls
    /\ IF cont.active_req # 0 /\ r = cont.active_req /\ cont.checkpoint # 0 /\ c = cont.checkpoint /\ call <= cont.call_count /\ cont.calls[call].status = "admitted" /\ ~cont.reconcile_staged /\ (~EnableTurnExecution \/ turn.interaction # "pending" \/ turn.interaction_call # call)
       THEN /\ cont' = [cont EXCEPT !.calls[call].status = "completed",
                                    !.calls[call].completed_by = "stopped"]
            /\ last_event' = [op |-> "cont_stop_waiting", req |-> r, cp |-> c, call |-> call, res |-> "ok"]
       ELSE /\ UNCHANGED cont
            /\ last_event' = [op |-> "cont_stop_waiting", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContCompleteRequest ==
    /\ EnableContinuation
    /\ ~EnableTurnExecution
    /\ cont.active_req # 0
    /\ cont.dispatch \in {"none", "admitted"}
    /\ ContCheckpointDone
    /\ ~cont.reconcile_staged
    /\ LET new_tid == cont.transcript_id + 1
           new_saved == [checkpoint |-> 0, call_count |-> 0, calls |-> EmptyContCalls, transcript_id |-> new_tid, has_boundaries |-> TRUE]
       IN cont' = [cont EXCEPT !.active_req = 0,
                               !.retired_req = cont.active_req,
                               !.checkpoint = 0,
                               !.call_count = 0,
                               !.calls = EmptyContCalls,
                               !.dispatch = "none",
                               !.cleanup_bag = @ \cup HeldContinuationHandles,
                               !.dispatch_handle = 0,
                               !.retired_attempt = IF cont.dispatch_handle # 0 THEN cont.dispatch_handle ELSE @,
                               !.transcript_id = new_tid,
                               !.has_boundaries = TRUE,
                               !.saved = new_saved]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContCancelRequest ==
    /\ EnableContinuation
    /\ ~EnableTurnExecution
    /\ cont.active_req # 0
    /\ cont.ops < MaxContOps
    /\ cont' = [cont EXCEPT !.active_req = 0,
                            !.retired_req = cont.active_req,
                            !.dispatch = "none",
                            !.reconcile_staged = FALSE,
                            !.cleanup_bag = @ \cup HeldContinuationHandles,
                            !.dispatch_handle = 0,
                            !.retired_attempt = IF cont.dispatch_handle # 0 THEN cont.dispatch_handle ELSE @,
                            !.ops = @ + 1]
    /\ JobRevertInflightNoticesEffect
    /\ ChildRevertInflightNoticesEffect
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, sub, turn, session_stopped, session_stops>>

ContReconcileSettle ==
    /\ EnableContinuation
    /\ ~session_stopped
    /\ cont.active_req = 0
    /\ ContHasPendingOrAdmitted
    /\ ~cont.reconcile_staged
    /\ ~cont.reconcile_failed
    /\ cont' = [cont EXCEPT !.reconcile_staged = TRUE,
                            !.dispatch = "none"]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContReconcileCommit(write_ok) ==
    /\ EnableContinuation
    /\ ~session_stopped
    /\ write_ok \in BOOLEAN
    /\ cont.active_req = 0
    /\ cont.checkpoint # 0
    /\ (cont.reconcile_staged \/ ContCheckpointDone)
    /\ ~cont.reconcile_failed
    /\ IF write_ok
       THEN LET new_tid == cont.transcript_id + 1
                new_saved == [checkpoint |-> 0, call_count |-> 0, calls |-> EmptyContCalls, transcript_id |-> new_tid, has_boundaries |-> TRUE]
            IN /\ cont' = [cont EXCEPT !.checkpoint = 0,
                                        !.call_count = 0,
                                        !.calls = EmptyContCalls,
                                        !.dispatch = "none",
                                        !.reconcile_staged = FALSE,
                                        !.reconcile_failed = FALSE,
                                        !.transcript_id = new_tid,
                                        !.has_boundaries = TRUE,
                                        !.saved = new_saved]
               /\ UNCHANGED pers
               /\ last_event' = [op |-> "cont_reconcile_commit", write_ok |-> TRUE, res |-> "ok"]
       ELSE /\ cont.reconcile_failures < MaxPersistFailures
            /\ cont' = [cont EXCEPT !.reconcile_staged = FALSE,
                                    !.reconcile_failed = TRUE,
                                    !.reconcile_failures = @ + 1]
            /\ IF EnablePersistence /\ pers.enabled
               THEN pers' = [pers EXCEPT !.dirty = TRUE,
                                         !.dirty_during_save = (pers.saving \/ pers.dirty_during_save),
                                         !.timer = 0,
                                         !.retired_timer = IF pers.timer # 0 THEN pers.timer ELSE @,
                                         !.cleanup_bag = @ \cup (IF pers.timer # 0 THEN {pers.timer} ELSE {})]
               ELSE UNCHANGED pers
            /\ last_event' = [op |-> "cont_reconcile_commit", write_ok |-> FALSE, res |-> "persist_failed"]
    /\ UNCHANGED <<prov, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContReloadRetained ==
    /\ EnableContinuation
    /\ ~(EnablePersistence /\ pers.enabled)
    /\ ~session_stopped
    /\ cont.reconcile_failed
    /\ cont' = [cont EXCEPT !.reconcile_failed = FALSE,
                            !.reconcile_staged = FALSE,
                            !.active_req = 0,
                            !.retired_req = IF cont.active_req # 0 THEN cont.active_req ELSE @,
                            !.checkpoint = cont.saved.checkpoint,
                            !.call_count = cont.saved.call_count,
                            !.calls = cont.saved.calls,
                            !.transcript_id = cont.saved.transcript_id,
                            !.has_boundaries = cont.saved.has_boundaries,
                            !.dispatch = "none",
                            !.cleanup_bag = @ \cup HeldContinuationHandles,
                            !.dispatch_handle = 0,
                            !.retired_attempt = IF cont.dispatch_handle # 0 THEN cont.dispatch_handle ELSE @]
    /\ IF EnableTurnExecution /\ turn.phase \notin {"idle", "stopped", "failure"}
       THEN turn' = [turn EXCEPT !.phase = "stopped", !.active_tools = 0, !.interaction = "none", !.interaction_kind = "none", !.interaction_id = 0, !.interaction_call = 0, !.provider_ended = FALSE, !.reply_alive = FALSE, !.auto_approve = FALSE]
       ELSE UNCHANGED turn
    /\ last_event' = [op |-> "cont_reload_retained", res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, session_stopped, session_stops>>

ContCompleteExternal(tid) ==
    /\ EnableContinuation
    /\ ~session_stopped
    /\ tid \in ContTidProbes
    /\ IF cont.checkpoint # 0 \/ cont.reconcile_failed
       THEN /\ UNCHANGED cont
            /\ last_event' = [op |-> "cont_complete_external", res |-> "rejected_checkpoint"]
       ELSE IF cont.active_req # 0 \/ cont.dispatch # "none" \/ (EnableTurnExecution /\ turn.phase \notin {"idle", "stopped", "failure"})
            THEN /\ UNCHANGED cont
                 /\ last_event' = [op |-> "cont_complete_external", res |-> "rejected_active"]
            ELSE IF tid <= cont.transcript_id
                 THEN /\ UNCHANGED cont
                      /\ last_event' = [op |-> "cont_complete_external", res |-> "rejected_non_monotonic"]
                 ELSE /\ cont.ops < MaxContOps
                      /\ cont' = [cont EXCEPT !.transcript_id = tid,
                                              !.has_boundaries = TRUE,
                                              !.saved.transcript_id = tid,
                                              !.saved.has_boundaries = TRUE,
                                              !.ops = @ + 1]
                      /\ last_event' = [op |-> "cont_complete_external", tid |-> tid, res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContBranchOp ==
    /\ EnableContinuation
    /\ ~session_stopped
    /\ IF cont.active_req = 0 /\ cont.checkpoint = 0 /\ ~cont.reconcile_failed
       THEN /\ cont.ops < MaxContOps
            /\ cont' = [cont EXCEPT !.branch_gen = @ + 1,
                                    !.ops = @ + 1]
            /\ last_event' = [op |-> "cont_branch", res |-> "ok"]
       ELSE /\ UNCHANGED cont
            /\ last_event' = [op |-> "cont_branch", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

\* Editing the continuation's messages is not a conversation replacement.
ContReplaceMessages(non_empty) ==
    /\ EnableContinuation
    /\ ~session_stopped
    /\ non_empty \in BOOLEAN
    /\ IF cont.active_req # 0 \/ cont.checkpoint # 0 \/ cont.dispatch # "none" \/ cont.reconcile_failed
          \/ (EnableTurnExecution /\ turn.phase \notin {"idle", "stopped", "failure"})
       THEN /\ UNCHANGED cont
            /\ last_event' = [op |-> "cont_replace_messages", res |-> "rejected_active"]
       ELSE /\ cont.ops < MaxContOps
            /\ LET new_hb == IF non_empty
                             THEN cont.has_boundaries
                             ELSE IF DropEmptyBoundary THEN FALSE ELSE cont.has_boundaries
               IN cont' = [cont EXCEPT !.has_boundaries = new_hb,
                                       !.saved.has_boundaries = new_hb,
                                       !.ops = @ + 1]
            /\ last_event' = [op |-> "cont_replace_messages", non_empty |-> non_empty, res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

\* The child-ownership slice of /new's commit, after identity reservation.
\* Unlike ContReplaceMessages, /new cancels admission and resets even an active turn.
\* Only child-bearing conversations are relevant to this slice.
NewConversation ==
    /\ EnableContinuation /\ EnableChildLedger /\ child_retained # {}
    /\ ~session_stopped /\ cont.ops < MaxContOps
    /\ cont' = [CancelledContRequest EXCEPT
                  !.checkpoint = 0,
                  !.call_count = 0,
                  !.calls = EmptyContCalls,
                  !.reconcile_failed = FALSE,
                  !.saved = EmptySavedCont,
                  !.transcript_id = 0,
                  !.has_boundaries = FALSE,
                  !.ops = @ + 1]
    /\ IF EnableTurnExecution
       THEN turn' = [turn EXCEPT !.phase = "idle",
                                 !.active_tools = 0,
                                 !.interaction = "none",
                                 !.interaction_kind = "none",
                                 !.interaction_id = 0,
                                 !.interaction_call = 0,
                                 !.provider_ended = FALSE,
                                 !.reply_alive = FALSE,
                                 !.auto_approve = FALSE,
                                 !.queue = <<>>,
                                 !.saved_queue = <<>>]
       ELSE UNCHANGED turn
    /\ JobRevertInflightNoticesEffect
    /\ ChildReplaceEffect
    /\ last_event' = [op |-> "new_conversation", res |-> "ok", child_effects |-> ChildReplacementEffects]
    /\ UNCHANGED <<prov, pers, conn, sub, session_stopped, session_stops>>

ContinuationActions ==
    EnableContinuation /\
        ( \/ ContBeginRequest
          \/ ContResumeDispatch
          \/ \E att \in ContAttemptProbes, out \in {"admitted", "refused"} : ContAssessDispatch(att, out)
          \/ ContFinishRefused
          \/ \E h \in (cont.live_handles \cup {0}) : ContDispatchWorkerDown(h)
          \/ ContDrainCleanup
          \/ \E n \in ContCalls : ContCheckpointToolGroup(n)
          \/ \E r \in ContReqProbes, c \in ContCpProbes, call \in ContCalls :
                 ((r # cont.active_req \/ c # cont.checkpoint \/ cont.active_req = 0 \/ cont.checkpoint = 0) => call = 1)
                 /\ ContAdmitToolEffect(r, c, call)
          \/ \E r \in ContReqProbes, c \in ContCpProbes, call \in ContCalls, pcall \in ContCalls :
                 ((r # cont.active_req \/ c # cont.checkpoint \/ cont.active_req = 0 \/ cont.checkpoint = 0) => (call = 1 /\ pcall = 1))
                 /\ ContCompleteToolEffect(r, c, call, pcall)
          \/ \E r \in ContReqProbes, c \in ContCpProbes, call \in ContCalls :
                 ((r # cont.active_req \/ c # cont.checkpoint \/ cont.active_req = 0 \/ cont.checkpoint = 0) => call = 1)
                 /\ ContCancelUnadmittedTool(r, c, call)
          \/ \E r \in ContReqProbes, c \in ContCpProbes, call \in ContCalls :
                 ((r # cont.active_req \/ c # cont.checkpoint \/ cont.active_req = 0 \/ cont.checkpoint = 0) => call = 1)
                 /\ ContStopWaitingTool(r, c, call)
          \/ ContCompleteRequest
          \/ ContCancelRequest
          \/ ContReconcileSettle
          \/ \E wok \in BOOLEAN : ContReconcileCommit(wok)
          \/ ContReloadRetained
          \/ \E tid \in ContTidProbes : ContCompleteExternal(tid)
          \/ ContBranchOp
          \/ \E ne \in BOOLEAN : ContReplaceMessages(ne) )

\* ---------------------------------------------------------------------------
\* 5a. JobLedger Actions
\* ---------------------------------------------------------------------------

EvictableJobs ==
    {j \in JobSlots : jobs.status[j] \in {"settled", "interrupted"} /\ jobs.notice[j] \in {"none", "delivered"}}

OldestEvictableJob ==
    CHOOSE j \in EvictableJobs : \A k \in EvictableJobs : jobs.seq[j] <= jobs.seq[k]

JobDecodeAccepts(rc, dup, ended_waiting, non_svc_ready, fg_unnamed_pending, svc_fg) ==
    /\ rc <= MaxRunningJobs
    /\ ~dup
    /\ ~ended_waiting
    /\ ~non_svc_ready
    /\ ~fg_unnamed_pending
    /\ ~svc_fg

JobAdmit(svc, wait_ready, reuse_id) ==
    /\ EnableJobLedger
    /\ ~session_stopped
    /\ svc \in (JobServices \cup {"none"})
    /\ wait_ready \in BOOLEAN
    /\ reuse_id \in BOOLEAN
    /\ (svc = "none" => ~wait_ready)
    /\ IF EnforceUniqueJobService /\ svc # "none" /\ \E j \in job_running : jobs.services[j] = svc
       THEN /\ UNCHANGED jobs
            /\ last_event' = [op |-> "job_admit", svc |-> svc, res |-> "error_service_already_running"]
       ELSE IF Cardinality(job_running) >= MaxRunningJobs
            THEN /\ UNCHANGED jobs
                 /\ last_event' = [op |-> "job_admit", svc |-> svc, res |-> "error_max_running"]
            ELSE IF (~\E j \in JobSlots : jobs.status[j] = "absent") /\ EvictableJobs = {}
                 THEN /\ UNCHANGED jobs
                      /\ last_event' = [op |-> "job_admit", svc |-> svc, res |-> "error_capacity_pending_notices"]
                 ELSE /\ jobs.ops < MaxJobOps
                      /\ LET slot ==
                                 IF \E j \in JobSlots : jobs.status[j] = "absent"
                                 THEN CHOOSE j \in JobSlots : jobs.status[j] = "absent"
                                 ELSE OldestEvictableJob
                             remaining_ids == {jobs.id[k] : k \in (job_retained \ {slot})}
                             can_reuse == jobs.cur_epoch > 1 /\ jobs.next_seq > 1 /\ 1 \notin remaining_ids
                         IN /\ (~reuse_id \/ can_reuse)
                            /\ LET jid == IF reuse_id THEN 1 ELSE jobs.next_seq
                                   mon == FreshNatId(jobs.live_monitors)
                               IN /\ jobs' = [jobs EXCEPT !.id[slot] = jid,
                                                          !.status[slot] = "running",
                                                          !.services[slot] = svc,
                                                          !.mode[slot] = IF svc # "none" THEN "background" ELSE "foreground",
                                                          !.readiness[slot] = IF svc # "none" /\ wait_ready THEN "waiting" ELSE "none",
                                                          !.seq[slot] = jobs.next_seq,
                                                          !.notice[slot] = "none",
                                                          !.epoch[slot] = jobs.cur_epoch,
                                                          !.admissions[slot] = mon,
                                                          !.retired_id = IF jobs.status[slot] # "absent" /\ jobs.id[slot] # 0 THEN jobs.id[slot] ELSE @,
                                                          !.live_monitors = @ \cup {mon},
                                                          !.next_seq = @ + 1,
                                                          !.ops = @ + 1]
                                  /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, child, sub, turn, session_stopped, session_stops>>

JobBackground(j) ==
    /\ EnableJobLedger
    /\ j \in JobSlots
    /\ IF jobs.status[j] = "running" /\ jobs.mode[j] = "foreground" /\ jobs.services[j] = "none"
       THEN /\ jobs' = [jobs EXCEPT !.mode[j] = "background"]
            /\ last_event' = NoEvent
       ELSE /\ UNCHANGED jobs
            /\ last_event' = [op |-> "job_background", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, cont, child, sub, turn, session_stopped, session_stops>>

JobReadiness(jid, ep, outcome) ==
    /\ EnableJobLedger
    /\ jid \in JobProbeIds
    /\ ep \in (0..jobs.cur_epoch)
    /\ outcome \in {"ready", "timed_out"}
    /\ IF \E j \in JobSlots : jobs.status[j] = "running" /\ jobs.id[j] = jid /\ jobs.epoch[j] = ep /\ jobs.services[j] # "none" /\ jobs.readiness[j] = "waiting"
       THEN LET j == CHOOSE k \in JobSlots : jobs.status[k] = "running" /\ jobs.id[k] = jid /\ jobs.epoch[k] = ep /\ jobs.services[k] # "none" /\ jobs.readiness[k] = "waiting"
            IN /\ jobs' = [jobs EXCEPT !.readiness[j] = outcome]
               /\ last_event' = [op |-> "job_readiness", jid |-> jid, ep |-> ep, res |-> "ok"]
       ELSE /\ UNCHANGED jobs
            /\ last_event' = [op |-> "job_readiness", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, cont, child, sub, turn, session_stopped, session_stops>>

JobSettle(jid, ep) ==
    /\ EnableJobLedger
    /\ jid \in JobProbeIds
    /\ ep \in (0..jobs.cur_epoch)
    /\ IF \E j \in JobSlots : jobs.status[j] = "running" /\ jobs.id[j] = jid /\ jobs.epoch[j] = ep
       THEN LET j == CHOOSE k \in JobSlots : jobs.status[k] = "running" /\ jobs.id[k] = jid /\ jobs.epoch[k] = ep
            IN /\ jobs' = [jobs EXCEPT !.status[j] = "settled",
                                       !.readiness[j] = IF jobs.readiness[j] = "waiting" THEN "timed_out" ELSE jobs.readiness[j],
                                       !.notice[j] = IF jobs.services[j] # "none" \/ jobs.mode[j] = "background" THEN "pending" ELSE "none",
                                       !.cleanup_bag = @ \cup (IF jobs.admissions[j] # 0 THEN {jobs.admissions[j]} ELSE {}),
                                       !.admissions[j] = 0]
               /\ last_event' = [op |-> "job_settle", jid |-> jid, ep |-> ep, res |-> "ok"]
       ELSE /\ UNCHANGED jobs
            /\ last_event' = [op |-> "job_settle", jid |-> jid, ep |-> ep, res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, cont, child, sub, turn, session_stopped, session_stops>>

JobEpochBump ==
    /\ EnableJobLedger
    /\ ~session_stopped
    /\ (~EnableTurnExecution \/ JobHasInflightNotice = {})
    /\ jobs.cur_epoch < MaxJobEpochs
    /\ JobRestoreEffect(TRUE, FALSE)
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, child, sub, turn, session_stopped, session_stops>>

CanWakeTurn ==
    /\ ~session_stopped
    /\ EnableTurnExecution
    /\ turn.phase \in {"idle", "stopped", "failure"}
    /\ turn.queue = <<>>
    /\ (~EnableContinuation \/ (cont.active_req = 0 /\ cont.checkpoint = 0 /\ ~cont.reconcile_failed))

JobDeliverNotice(j, accept) ==
    /\ EnableJobLedger
    /\ j \in JobSlots
    /\ accept \in BOOLEAN
    /\ jobs.status[j] \in {"settled", "interrupted"}
    /\ jobs.notice[j] = "pending"
    /\ IF ~\A k \in JobHasPendingNotice : jobs.seq[j] <= jobs.seq[k]
       THEN /\ UNCHANGED <<jobs, cont, turn, sub>>
            /\ last_event' = [op |-> "job_deliver_notice", slot |-> j, res |-> "out_of_order"]
       ELSE IF ~accept
            THEN /\ UNCHANGED <<jobs, cont, turn, sub>>
                 /\ last_event' = [op |-> "job_deliver_notice", res |-> "handoff_refused"]
            ELSE IF session_stopped
                 THEN /\ UNCHANGED <<jobs, cont, turn, sub>>
                      /\ last_event' = [op |-> "job_deliver_notice", res |-> "session_stopped"]
                 ELSE IF EnableTurnExecution
                      THEN IF ~CanWakeTurn
                           THEN /\ UNCHANGED <<jobs, cont, turn, sub>>
                                /\ last_event' = [op |-> "job_deliver_notice", res |-> "wake_blocked"]
                           ELSE /\ jobs' = [jobs EXCEPT !.notice[j] = "inflight"]
                                /\ turn' = [turn EXCEPT !.phase = "admitting"]
                                /\ IF EnableContinuation
                                   THEN LET req == cont.next_handle
                                            h == cont.next_handle + 1
                                        IN cont' = [cont EXCEPT !.active_req = req,
                                                                !.dispatch = "assessing",
                                                                !.dispatch_handle = h,
                                                                !.next_handle = cont.next_handle + 2,
                                                                !.live_handles = @ \cup {h}]
                                   ELSE UNCHANGED cont
                                /\ ClearReclaimTimerEffect
                                /\ last_event' = [op |-> "job_deliver_notice", slot |-> j, accept |-> TRUE, res |-> "inflight"]
                      ELSE IF EnableContinuation /\ (cont.active_req # 0 \/ cont.checkpoint # 0 \/ cont.reconcile_failed)
                           THEN /\ UNCHANGED <<jobs, cont, turn, sub>>
                                /\ last_event' = [op |-> "job_deliver_notice", res |-> "wake_blocked"]
                           ELSE /\ jobs' = [jobs EXCEPT !.notice[j] = "delivered"]
                                /\ UNCHANGED <<cont, turn, sub>>
                                /\ last_event' = [op |-> "job_deliver_notice", slot |-> j, accept |-> TRUE, res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, child, session_stopped, session_stops>>

JobRestore ==
    /\ EnableJobLedger
    /\ ~session_stopped
    /\ (~EnableTurnExecution \/ JobHasInflightNotice = {})
    /\ job_running # {}
    /\ jobs.ops < MaxJobOps
    /\ JobRestoreEffect(FALSE, TRUE)
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, child, sub, turn, session_stopped, session_stops>>

SvcForSlot(k) ==
    IF k = 1 /\ "svcA" \in JobServices THEN "svcA"
    ELSE IF k = 2 /\ "svcB" \in JobServices THEN "svcB"
    ELSE "none"

JobDecodeCandidate(rc, dup, ended_waiting, non_svc_ready, fg_unnamed_pending, svc_fg) ==
    /\ EnableJobLedger
    /\ ~session_stopped
    /\ rc \in {1, MaxRunningJobs, MaxRunningJobs + 1}
    /\ dup \in BOOLEAN
    /\ ended_waiting \in BOOLEAN
    /\ non_svc_ready \in BOOLEAN
    /\ fg_unnamed_pending \in BOOLEAN
    /\ svc_fg \in BOOLEAN
    /\ IF EnforceJobDecodeValidation /\ ~JobDecodeAccepts(rc, dup, ended_waiting, non_svc_ready, fg_unnamed_pending, svc_fg)
       THEN /\ UNCHANGED jobs
            /\ last_event' = [op |-> "job_decode", res |-> "rejected"]
       ELSE /\ job_retained = {}
            /\ rc <= MaxJobSlots
            /\ jobs.ops < MaxJobOps
            /\ jobs' = [jobs EXCEPT
                   !.id = [j \in JobSlots |-> IF j <= rc THEN jobs.next_seq + j - 1 ELSE 0],
                   !.status = [j \in JobSlots |-> IF j <= rc THEN (IF (ended_waiting \/ fg_unnamed_pending) /\ j = 1 THEN "settled" ELSE "running") ELSE "absent"],
                   !.services = [j \in JobSlots |->
                        IF j <= rc
                        THEN IF (non_svc_ready \/ fg_unnamed_pending) /\ j = 1 THEN "none"
                             ELSE IF dup THEN "svcA"
                             ELSE SvcForSlot(j)
                        ELSE "none"],
                   !.mode = [j \in JobSlots |->
                        IF j <= rc
                        THEN IF fg_unnamed_pending /\ j = 1 THEN "foreground"
                             ELSE IF svc_fg /\ j = 1 THEN "foreground"
                             ELSE IF (IF (non_svc_ready \/ fg_unnamed_pending) /\ j = 1 THEN "none" ELSE IF dup THEN "svcA" ELSE SvcForSlot(j)) # "none" THEN "background"
                             ELSE "foreground"
                        ELSE "none"],
                   !.readiness = [j \in JobSlots |->
                        IF j <= rc /\ ((non_svc_ready /\ j = 1) \/ (ended_waiting /\ j = 1) \/ (~((non_svc_ready \/ fg_unnamed_pending) /\ j = 1) /\ (IF dup THEN "svcA" ELSE SvcForSlot(j)) # "none"))
                        THEN (IF non_svc_ready /\ j = 1 THEN "ready" ELSE "waiting")
                        ELSE "none"],
                   !.seq = [j \in JobSlots |-> IF j <= rc THEN jobs.next_seq + j - 1 ELSE 0],
                   !.notice = [j \in JobSlots |-> IF fg_unnamed_pending /\ j = 1 THEN "pending" ELSE "none"],
                   !.epoch = [j \in JobSlots |-> IF j <= rc THEN jobs.cur_epoch ELSE 0],
                   !.admissions = [j \in JobSlots |-> IF j <= rc /\ ~((ended_waiting \/ fg_unnamed_pending) /\ j = 1) THEN j ELSE 0],
                   !.live_monitors = { j \in 1..rc : ~((ended_waiting \/ fg_unnamed_pending) /\ j = 1) },
                   !.next_seq = @ + rc,
                   !.ops = @ + 1]
            /\ last_event' = [op |-> "job_decode", res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, cont, child, sub, turn, session_stopped, session_stops>>

JobDecodeSnapshots ==
    { <<1, FALSE, FALSE, FALSE, FALSE, FALSE>>,
      <<MaxRunningJobs, FALSE, FALSE, FALSE, FALSE, FALSE>>,
      <<MaxRunningJobs + 1, FALSE, FALSE, FALSE, FALSE, FALSE>>,
      <<2, TRUE, FALSE, FALSE, FALSE, FALSE>>,
      <<1, FALSE, TRUE, FALSE, FALSE, FALSE>>,
      <<1, FALSE, FALSE, TRUE, FALSE, FALSE>>,
      <<1, FALSE, FALSE, FALSE, TRUE, FALSE>>,
      <<1, FALSE, FALSE, FALSE, FALSE, TRUE>> }

JobDrainCleanup ==
    /\ EnableJobLedger
    /\ jobs.cleanup_bag # {}
    /\ jobs' = [jobs EXCEPT !.live_monitors = @ \ jobs.cleanup_bag,
                            !.cleanup_bag = {}]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, child, sub, turn, session_stopped, session_stops>>

JobLedgerActions ==
    EnableJobLedger /\
        ( \/ \E svc \in (JobServices \cup {"none"}), wr \in BOOLEAN, reuse \in BOOLEAN : (svc = "none" => ~wr) /\ JobAdmit(svc, wr, reuse)
          \/ \E j \in JobSlots : JobBackground(j)
          \/ \E jid \in JobProbeIds, ep \in (0..jobs.cur_epoch), out \in {"ready", "timed_out"} :
                 JobReadiness(jid, ep, out)
          \/ \E jid \in JobProbeIds, ep \in (0..jobs.cur_epoch) :
                 JobSettle(jid, ep)
          \/ JobEpochBump
          \/ \E j \in JobSlots, acc \in BOOLEAN : JobDeliverNotice(j, acc)
          \/ JobRestore
          \/ \E snap \in JobDecodeSnapshots : JobDecodeCandidate(snap[1], snap[2], snap[3], snap[4], snap[5], snap[6])
          \/ JobDrainCleanup )

\* ---------------------------------------------------------------------------
\* 5b. ChildLedger & Children Actions
\* ---------------------------------------------------------------------------

EvictableChildren ==
    {c \in ChildSlots : child.status[c] \in {"ended_ok", "ended_failed"} /\ child.pending_notices[c] = 0 /\ child.inflight_notices[c] = 0}

OldestEvictableChild ==
    CHOOSE c \in EvictableChildren : \A d \in EvictableChildren : child.seq[c] <= child.seq[d]

ChildReportSlots ==
    {c \in ChildSlots : child.status[c] \in {"queued", "running", "ended_ok"} \/ child.replaced_reports[c].sender # 0}

ChildReportProbes(c) ==
    LET senders == IF HeldChildMonitors # {} THEN HeldChildMonitors ELSE {0}
        seqs == {0, child.seq[c]} \cup (IF child.seq[c] > 1 THEN {1, child.seq[c] - 1} ELSE {})
        replaced == child.replaced_reports[c]
    IN [sender : senders, seq : seqs] \cup (IF replaced.sender # 0 THEN {replaced} ELSE {})

WaiterAllEnded(w, st) ==
    \A c \in w.ids : st[c] \notin {"queued", "running"}

EndedWaiterTimers(st) ==
    { w.tok : w \in {x \in child.waiters : WaiterAllEnded(x, st)} }

SurvivingWaiters(st) ==
    { w \in child.waiters : ~WaiterAllEnded(w, st) }

ActiveChildSlots ==
    { c \in ChildSlots : child.status[c] \in {"queued", "running"} }

WaitCandidateIds ==
    {{c} : c \in ChildSlots} \cup (IF Cardinality(ActiveChildSlots) > 1 THEN {ActiveChildSlots} ELSE {})

ChildAdmit ==
    /\ EnableChildLedger
    /\ ~session_stopped
    /\ child.admits < MaxChildAdmits
    /\ IF (~\E c \in ChildSlots : child.status[c] = "absent") /\ EvictableChildren = {}
       THEN /\ UNCHANGED child
            /\ last_event' = [op |-> "child_admit", res |-> "rejected_capacity_pending_notices"]
       ELSE LET slot ==
                    IF \E c \in ChildSlots : child.status[c] = "absent"
                    THEN CHOOSE c \in ChildSlots : child.status[c] = "absent"
                    ELSE OldestEvictableChild
                evicted_mon == IF child.monitors[slot] # 0 THEN {child.monitors[slot]} ELSE {}
            IN /\ child' = [child EXCEPT !.status[slot] = "queued",
                                         !.seq[slot] = child.next_seq,
                                         !.runner[slot] = 0,
                                         !.session[slot] = FALSE,
                                         !.pending_notices[slot] = 0,
                                         !.inflight_notices[slot] = 0,
                                         !.monitors[slot] = 0,
                                         !.cleanup_bag = @ \cup evicted_mon,
                                         !.next_seq = @ + 1,
                                         !.admits = @ + 1]
               /\ last_event' = [op |-> "child_admit", res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stopped, session_stops>>

ChildBindRunner(c, r) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ r \in Runners
    /\ IF /\ ~session_stopped
          /\ child.status[c] = "queued"
          /\ child.runner[c] = 0
          /\ r \in child.active_runners
          /\ ~\E other \in ChildSlots : other # c /\ child.runner[other] = r
       THEN LET m == child.next_res
            IN /\ child' = [child EXCEPT !.runner[c] = r,
                                         !.monitors[c] = m,
                                         !.next_res = @ + 1,
                                         !.live_resources = @ \cup {m}]
               /\ last_event' = NoEvent
       ELSE /\ UNCHANGED child
            /\ last_event' = [op |-> "child_bind_runner", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stopped, session_stops>>

ChildStartReady(c) ==
    /\ EnableChildLedger
    /\ ~session_stopped
    /\ c \in ChildSlots
    /\ child.status[c] = "queued"
    /\ child.runner[c] \in child.active_runners
    /\ Cardinality(child_running) < MaxRunningChildren
    /\ \A x \in ChildSlots : child.status[x] = "queued" => child.seq[c] <= child.seq[x]
    /\ child' = [child EXCEPT !.status[c] = "running"]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stopped, session_stops>>

ChildSettle(c, report, ok) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ ok \in BOOLEAN
    /\ IF child.status[c] = "running" /\ report.sender # 0 /\ report = ChildReport(c)
       THEN LET retired_mon == IF ~ok /\ child.monitors[c] # 0 THEN {child.monitors[c]} ELSE {}
                next_status == [child.status EXCEPT ![c] = IF ok THEN "ended_ok" ELSE "ended_failed"]
                done_timers == EndedWaiterTimers(next_status)
            IN /\ child' = [child EXCEPT !.status = next_status,
                                         !.pending_notices[c] = @ + 1,
                                         !.waiters = SurvivingWaiters(next_status),
                                         !.retired_wait_timer = IF done_timers # {} THEN CHOOSE t \in done_timers : TRUE ELSE @,
                                         !.session[c] = ok,
                                         !.runner[c] = IF ok THEN @ ELSE 0,
                                         !.monitors[c] = IF ok THEN @ ELSE 0,
                                         !.cleanup_bag = @ \cup done_timers \cup retired_mon]
               /\ last_event' = [op |-> "child_settle", slot |-> c, report |-> report, res |-> "ok"]
       ELSE /\ UNCHANGED child
            /\ last_event' = [op |-> "child_settle", slot |-> c, report |-> report, res |-> "stale_report"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stopped, session_stops>>

ChildDeliverNotice(c, accept) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ accept \in BOOLEAN
    /\ child.pending_notices[c] > 0
    /\ IF ~accept
       THEN /\ UNCHANGED <<child, cont, turn, sub>>
            /\ last_event' = [op |-> "child_deliver_notice", res |-> "handoff_refused"]
       ELSE IF session_stopped
            THEN /\ UNCHANGED <<child, cont, turn, sub>>
                 /\ last_event' = [op |-> "child_deliver_notice", res |-> "session_stopped"]
            ELSE IF EnableTurnExecution
                 THEN IF ~CanWakeTurn
                      THEN /\ UNCHANGED <<child, cont, turn, sub>>
                           /\ last_event' = [op |-> "child_deliver_notice", res |-> "wake_blocked"]
                      ELSE /\ child' = [child EXCEPT !.pending_notices[c] = @ - 1, !.inflight_notices[c] = @ + 1]
                           /\ turn' = [turn EXCEPT !.phase = "admitting"]
                           /\ IF EnableContinuation
                              THEN LET req == cont.next_handle
                                       h == cont.next_handle + 1
                                   IN cont' = [cont EXCEPT !.active_req = req,
                                                           !.dispatch = "assessing",
                                                           !.dispatch_handle = h,
                                                           !.next_handle = cont.next_handle + 2,
                                                           !.live_handles = @ \cup {h}]
                              ELSE UNCHANGED cont
                           /\ ClearReclaimTimerEffect
                           /\ last_event' = [op |-> "child_deliver_notice", slot |-> c, accept |-> TRUE, res |-> "inflight"]
                 ELSE IF EnableContinuation /\ (cont.active_req # 0 \/ cont.checkpoint # 0 \/ cont.reconcile_failed)
                      THEN /\ UNCHANGED <<child, cont, turn, sub>>
                           /\ last_event' = [op |-> "child_deliver_notice", res |-> "wake_blocked"]
                      ELSE /\ child' = [child EXCEPT !.pending_notices[c] = @ - 1]
                           /\ UNCHANGED <<cont, turn, sub>>
                           /\ last_event' = [op |-> "child_deliver_notice", slot |-> c, accept |-> TRUE, res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, jobs, session_stopped, session_stops>>

CanChildFollowUp(c) ==
    /\ ~session_stopped
    /\ child.status[c] \in {"ended_ok", "ended_failed"}
    /\ child.session[c] /\ child.runner[c] \in child.active_runners

ChildFollowUpEffect(c) ==
    /\ child.follow_ups < MaxChildFollowUps
    /\ child' = [child EXCEPT !.status[c] = "queued",
                              !.seq[c] = IF EnforceChildFIFORequeue THEN child.next_seq ELSE @,
                              !.next_seq = IF EnforceChildFIFORequeue THEN @ + 1 ELSE @,
                              !.follow_ups = @ + 1]

ChildFollowUp(c) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ IF CanChildFollowUp(c)
       THEN /\ ChildFollowUpEffect(c)
            /\ last_event' = NoEvent
       ELSE /\ UNCHANGED child
            /\ last_event' = [op |-> "child_follow_up", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stopped, session_stops>>

\* Probe both incarnations once the replacement child could accept a follow-up.
ChildSteerMissed(c, sender) ==
    /\ EnableChildLedger
    /\ child.replaced_reports[c].sender # 0
    /\ CanChildFollowUp(c)
    /\ child.follow_ups < MaxChildFollowUps
    /\ IF sender = child.monitors[c]
       THEN /\ ChildFollowUpEffect(c)
            /\ last_event' = [op |-> "child_steer_missed", slot |-> c, sender |-> sender, res |-> "ok"]
       ELSE /\ UNCHANGED child
            /\ last_event' = [op |-> "child_steer_missed", slot |-> c, sender |-> sender, res |-> "stale_report"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stopped, session_stops>>

ChildCancelQueued(c) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ child.cancels < MaxChildCancels
    /\ child.status[c] = "queued"
    /\ LET retired_mon == IF child.monitors[c] # 0 THEN {child.monitors[c]} ELSE {}
           next_status == [child.status EXCEPT ![c] = "ended_failed"]
           done_timers == EndedWaiterTimers(next_status)
       IN /\ child' = [child EXCEPT !.status = next_status,
                                    !.runner[c] = 0,
                                    !.session[c] = FALSE,
                                    !.pending_notices[c] = @ + 1,
                                    !.waiters = SurvivingWaiters(next_status),
                                    !.retired_wait_timer = IF done_timers # {} THEN CHOOSE t \in done_timers : TRUE ELSE @,
                                    !.monitors[c] = 0,
                                    !.cleanup_bag = @ \cup done_timers \cup retired_mon,
                                    !.cancels = @ + 1]
          /\ last_event' = [op |-> "child_cancel_queued", res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stopped, session_stops>>

ChildFailStart(c) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ IF ~session_stopped /\ child.status[c] = "queued" /\ child.runner[c] = 0
       THEN LET next_status == [child.status EXCEPT ![c] = "ended_failed"]
                done_timers == EndedWaiterTimers(next_status)
            IN /\ child' = [child EXCEPT !.status = next_status,
                                         !.runner[c] = 0,
                                         !.session[c] = FALSE,
                                         !.waiters = SurvivingWaiters(next_status),
                                         !.retired_wait_timer = IF done_timers # {} THEN CHOOSE t \in done_timers : TRUE ELSE @,
                                         !.cleanup_bag = @ \cup done_timers,
                                         !.pending_notices[c] = @ + 1]
               /\ last_event' = [op |-> "child_fail_start", res |-> "ok"]
       ELSE /\ UNCHANGED child
            /\ last_event' = [op |-> "child_fail_start", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stopped, session_stops>>

ChildWait(ids) ==
    /\ EnableChildLedger
    /\ ids \subseteq ChildSlots
    /\ ids # {}
    /\ IF ~session_stopped /\ (\E c \in ids : child.status[c] \in {"queued", "running"})
       THEN /\ child.wait_ops < MaxChildWaiters
            /\ LET t == child.next_res
               IN /\ child' = [child EXCEPT !.waiters = @ \cup {[tok |-> t, ids |-> ids]},
                                            !.next_res = @ + 1,
                                            !.wait_ops = @ + 1,
                                            !.live_resources = @ \cup {t}]
                  /\ last_event' = NoEvent
       ELSE /\ UNCHANGED child
            /\ last_event' = [op |-> "child_wait", res |-> "immediate_ended"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stopped, session_stops>>

ChildWaitTimeout(tok) ==
    /\ EnableChildLedger
    /\ tok \in ChildWaitTokens
    /\ IF ~session_stopped /\ tok # 0 /\ (\E w \in child.waiters : w.tok = tok)
       THEN LET target == CHOOSE w \in child.waiters : w.tok = tok
            IN /\ child' = [child EXCEPT !.waiters = @ \ {target},
                                         !.retired_wait_timer = tok,
                                         !.live_resources = @ \ {tok}]
               /\ last_event' = [op |-> "child_wait_timeout", tok |-> tok, res |-> "ok"]
       ELSE /\ UNCHANGED child
            /\ last_event' = [op |-> "child_wait_timeout", res |-> "stale"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stopped, session_stops>>

ChildRunnerDown(r) ==
    /\ EnableChildLedger
    /\ r \in child.active_runners
    /\ child.runner_crashes < MaxRunnerCrashes
    /\ LET affected == {c \in ChildSlots : child.runner[c] = r}
           lost_mons == {child.monitors[c] : c \in {x \in affected : child.monitors[x] # 0}}
           next_status == [c \in ChildSlots |->
               IF child.runner[c] = r /\ child.status[c] \in {"queued", "running"}
               THEN "ended_failed" ELSE child.status[c]]
           done_timers == EndedWaiterTimers(next_status)
       IN child' = [child EXCEPT
              !.active_runners = @ \ {r},
              !.status = next_status,
              !.pending_notices = [c \in ChildSlots |->
                  IF child.runner[c] = r /\ child.status[c] \in {"queued", "running"}
                  THEN child.pending_notices[c] + 1 ELSE child.pending_notices[c]],
              !.waiters = SurvivingWaiters(next_status),
              !.retired_wait_timer = IF done_timers # {} THEN CHOOSE t \in done_timers : TRUE ELSE @,
              !.runner = [c \in ChildSlots |->
                  IF child.runner[c] = r THEN 0 ELSE child.runner[c]],
              !.monitors = [c \in ChildSlots |->
                  IF child.runner[c] = r THEN 0 ELSE child.monitors[c]],
              !.session = [c \in ChildSlots |->
                  IF child.runner[c] = r THEN FALSE ELSE child.session[c]],
              !.cleanup_bag = @ \cup done_timers,
              !.live_resources = @ \ lost_mons,
              !.runner_crashes = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stopped, session_stops>>

ChildDrainCleanup ==
    /\ EnableChildLedger
    /\ child.cleanup_bag # {}
    /\ child' = [child EXCEPT !.live_resources = @ \ child.cleanup_bag,
                              !.cleanup_bag = {}]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stopped, session_stops>>

ChildLedgerActions ==
    EnableChildLedger /\
        ( \/ ChildAdmit
          \/ \E c \in ChildSlots, r \in Runners : ChildBindRunner(c, r)
          \/ \E c \in ChildSlots : ChildStartReady(c)
          \/ \E c \in ChildReportSlots : \E report \in ChildReportProbes(c), ok \in BOOLEAN :
                 ChildSettle(c, report, ok)
          \/ \E c \in ChildSlots, acc \in BOOLEAN : ChildDeliverNotice(c, acc)
          \/ \E c \in ChildSlots : ChildFollowUp(c)
          \/ \E c \in ChildSlots : \E sender \in {child.monitors[c], child.replaced_reports[c].sender} :
                 ChildSteerMissed(c, sender)
          \/ \E c \in ChildSlots : ChildCancelQueued(c)
          \/ \E c \in ChildSlots : ChildFailStart(c)
          \/ \E ids \in WaitCandidateIds :
                 ((~\E c \in ids : child.status[c] \in {"queued", "running"}) => ids = {CHOOSE c \in ids : TRUE})
                 /\ ChildWait(ids)
          \/ \E tok \in ChildWaitTokens : ChildWaitTimeout(tok)
          \/ \E r \in child.active_runners : ChildRunnerDown(r)
          \/ ChildDrainCleanup )

\* ---------------------------------------------------------------------------
\* 5c. SubscriberLifecycle Actions (Coupled with Turn Reclaim & Connection)
\* ---------------------------------------------------------------------------

SubReserveEditor(c) ==
    /\ EnableSubscriberLifecycle
    /\ ~session_stopped
    /\ c \in Clients
    /\ (sub.role[c] # "none" \/ \A k \in 1..(c - 1) : sub.role[k] # "none")
    /\ IF sub.role[c] = "editor_reserved"
       THEN /\ UNCHANGED sub
            /\ last_event' = [op |-> "sub_reserve_editor", res |-> "double_reservation_rejected"]
       ELSE IF sub.role[c] \in {"observer", "driver"}
            THEN /\ UNCHANGED sub
                 /\ last_event' = [op |-> "sub_reserve_editor", res |-> "already_attached_rejected"]
            ELSE /\ sub.attaches < MaxSubAttaches
                 /\ LET m == sub.next_res
                        cancel_reclaim == IF sub.reclaim_timer # 0 THEN {sub.reclaim_timer} ELSE {}
                    IN /\ sub' = [sub EXCEPT !.role[c] = "editor_reserved",
                                            !.support_questions[c] = FALSE,
                                            !.monitors[c] = m,
                                            !.reclaim_timer = 0,
                                            !.retired_reclaim_timer = IF sub.reclaim_timer # 0 THEN sub.reclaim_timer ELSE @,
                                            !.next_res = @ + 1,
                                            !.cleanup_bag = @ \cup cancel_reclaim,
                                            !.live_resources = @ \cup {m},
                                            !.attaches = @ + 1]
                       /\ last_event' = [op |-> "sub_reserve_editor", res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, turn, session_stopped, session_stops>>

SubTakeEditorReservation(c, sq) ==
    /\ EnableSubscriberLifecycle
    /\ ~session_stopped
    /\ c \in Clients
    /\ sq \in BOOLEAN
    /\ IF sub.role[c] = "editor_reserved"
       THEN LET cancel_reclaim == IF sub.reclaim_timer # 0 THEN {sub.reclaim_timer} ELSE {}
            IN /\ sub' = [sub EXCEPT !.role[c] = IF SubDrivers = {} THEN "driver" ELSE "observer",
                                    !.support_questions[c] = sq,
                                    !.reclaim_timer = 0,
                                    !.retired_reclaim_timer = IF sub.reclaim_timer # 0 THEN sub.reclaim_timer ELSE @,
                                    !.cleanup_bag = @ \cup cancel_reclaim]
               /\ last_event' = [op |-> "sub_take_reservation", res |-> "ok"]
       ELSE /\ UNCHANGED sub
            /\ last_event' = [op |-> "sub_take_reservation", res |-> "stale_reservation"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, turn, session_stopped, session_stops>>

SubAttach(c, sq) ==
    /\ EnableSubscriberLifecycle
    /\ ~session_stopped
    /\ c \in Clients
    /\ sq \in BOOLEAN
    /\ (sub.role[c] # "none" \/ \A k \in 1..(c - 1) : sub.role[k] # "none")
    /\ IF sub.role[c] \in {"observer", "driver"}
       THEN /\ UNCHANGED sub
            /\ last_event' = [op |-> "sub_attach", res |-> "already_attached"]
       ELSE IF sub.role[c] = "editor_reserved"
            THEN /\ UNCHANGED sub
                 /\ last_event' = [op |-> "sub_attach", res |-> "already_reserved"]
            ELSE /\ sub.attaches < MaxSubAttaches
                 /\ LET m == sub.next_res
                        cancel_reclaim == IF sub.reclaim_timer # 0 THEN {sub.reclaim_timer} ELSE {}
                    IN /\ sub' = [sub EXCEPT !.role[c] = "observer",
                                            !.support_questions[c] = sq,
                                            !.monitors[c] = m,
                                            !.reclaim_timer = 0,
                                            !.retired_reclaim_timer = IF sub.reclaim_timer # 0 THEN sub.reclaim_timer ELSE @,
                                            !.next_res = @ + 1,
                                            !.cleanup_bag = @ \cup cancel_reclaim,
                                            !.live_resources = @ \cup {m},
                                            !.attaches = @ + 1]
                       /\ last_event' = [op |-> "sub_attach", res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, turn, session_stopped, session_stops>>

SubClaimDriver(c) ==
    /\ EnableSubscriberLifecycle
    /\ ~session_stopped
    /\ c \in Clients
    /\ IF sub.role[c] \in {"none", "editor_reserved"}
       THEN /\ UNCHANGED sub
            /\ last_event' = [op |-> "sub_claim_driver", res |-> "not_attached"]
       ELSE IF sub.role[c] = "driver"
            THEN /\ UNCHANGED sub
                 /\ last_event' = [op |-> "sub_claim_driver", res |-> "already_driver"]
            ELSE IF SubDrivers # {}
                 THEN /\ UNCHANGED sub
                      /\ last_event' = [op |-> "sub_claim_driver", res |-> "driver_conflict"]
                 ELSE /\ sub' = [sub EXCEPT !.role[c] = "driver"]
                      /\ last_event' = [op |-> "sub_claim_driver", res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, turn, session_stopped, session_stops>>

IsInteractionOwner(c) ==
    (IsQuestionInteraction(turn.interaction_kind) /\ IsQuestionOwner(c)) \/ (turn.interaction_kind = "tool_approval" /\ c \in SubDrivers)

\* Pending interactions remain durable across temporary subscriber disconnect or question-access updates so reconnecting drivers can resolve them; SubscriberLifecycle.stop runs only during Session teardown (SessionStop) or idle periods and never drops active calls or pending questions.
SubSetQuestionAccess(c, sq) ==
    /\ EnableSubscriberLifecycle
    /\ ~session_stopped
    /\ c \in SubAttachments
    /\ sq \in BOOLEAN
    /\ sub.support_questions[c] # sq
    /\ sub.ops < MaxSubOps
    /\ sub' = [sub EXCEPT !.support_questions[c] = sq, !.ops = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, turn, session_stopped, session_stops>>

SubDetach(c) ==
    /\ EnableSubscriberLifecycle
    /\ c \in (SubAttachments \cup SubReservations)
    /\ (~(IsInteractionOwner(c) /\ EnableTurnExecution /\ turn.interaction = "pending") \/ sub.ops < MaxSubOps)
    /\ sub' = [sub EXCEPT !.role[c] = "none",
                          !.support_questions[c] = FALSE,
                          !.cleanup_bag = @ \cup {sub.monitors[c]},
                          !.monitors[c] = 0,
                          !.ops = IF IsInteractionOwner(c) /\ EnableTurnExecution /\ turn.interaction = "pending" THEN @ + 1 ELSE @]
    /\ IF EnableConnection /\ conn.op = "pending" /\ conn.owner = c
       THEN conn' = [conn EXCEPT !.op = "cancelled",
                                  !.retired_worker = IF conn.worker # 0 THEN conn.worker ELSE @,
                                  !.retired_owner = IF conn.owner # 0 THEN conn.owner ELSE @,
                                  !.cleanup_bag = @ \cup conn.handles,
                                  !.admission = 0,
                                  !.worker = 0,
                                  !.owner = 0,
                                  !.handles = {}]
       ELSE UNCHANGED conn
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, cont, jobs, child, turn, session_stopped, session_stops>>

SubMonitorDown(c) ==
    /\ EnableSubscriberLifecycle
    /\ c \in (SubAttachments \cup SubReservations)
    /\ (~(IsInteractionOwner(c) /\ EnableTurnExecution /\ turn.interaction = "pending") \/ sub.ops < MaxSubOps)
    /\ sub' = [sub EXCEPT !.role[c] = "none",
                          !.support_questions[c] = FALSE,
                          !.live_resources = @ \ {sub.monitors[c]},
                          !.monitors[c] = 0,
                          !.ops = IF IsInteractionOwner(c) /\ EnableTurnExecution /\ turn.interaction = "pending" THEN @ + 1 ELSE @]
    /\ IF EnableConnection /\ conn.op = "pending" /\ conn.owner = c
       THEN conn' = [conn EXCEPT !.op = "cancelled",
                                  !.retired_worker = IF conn.worker # 0 THEN conn.worker ELSE @,
                                  !.retired_owner = IF conn.owner # 0 THEN conn.owner ELSE @,
                                  !.cleanup_bag = @ \cup conn.handles,
                                  !.admission = 0,
                                  !.worker = 0,
                                  !.owner = 0,
                                  !.handles = {}]
       ELSE UNCHANGED conn
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, cont, jobs, child, turn, session_stopped, session_stops>>

SubRecoverQuestionDriver(c) ==
    /\ EnableSubscriberLifecycle
    /\ EnableTurnExecution
    /\ ~session_stopped
    /\ turn.interaction = "pending"
    /\ IF IsQuestionInteraction(turn.interaction_kind) THEN ~HasQuestionOwner ELSE SubDrivers = {}
    /\ c \in Clients
    /\ (SubDrivers # {} => sub.role[c] = "driver")
    /\ (SubDrivers = {} /\ SubAttachments # {} => c \in SubAttachments)
    /\ (SubAttachments = {} /\ SubReservations = {} => c = 1)
    /\ LET cancel_reclaim == IF sub.reclaim_timer # 0 THEN {sub.reclaim_timer} ELSE {}
           next_sq == IF IsQuestionInteraction(turn.interaction_kind) THEN TRUE ELSE sub.support_questions[c]
       IN IF sub.monitors[c] # 0
          THEN sub' = [sub EXCEPT !.role[c] = "driver",
                                  !.support_questions[c] = next_sq,
                                  !.reclaim_timer = 0,
                                  !.retired_reclaim_timer = IF sub.reclaim_timer # 0 THEN sub.reclaim_timer ELSE @,
                                  !.cleanup_bag = @ \cup cancel_reclaim]
          ELSE LET m == sub.next_res
               IN sub' = [sub EXCEPT !.role[c] = "driver",
                                     !.support_questions[c] = next_sq,
                                     !.monitors[c] = m,
                                     !.reclaim_timer = 0,
                                     !.retired_reclaim_timer = IF sub.reclaim_timer # 0 THEN sub.reclaim_timer ELSE @,
                                     !.next_res = @ + 1,
                                     !.cleanup_bag = @ \cup cancel_reclaim,
                                     !.live_resources = @ \cup {m}]
    /\ last_event' = [op |-> "sub_recover_question_driver", caller |-> c, res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, turn, session_stopped, session_stops>>

SubScheduleReclaim ==
    /\ EnableSubscriberLifecycle
    /\ IF session_stopped \/ SubAttachments # {} \/ SubReservations # {}
       THEN /\ UNCHANGED sub
            /\ last_event' = [op |-> "sub_schedule_reclaim", res |-> "rejected_subscribers"]
       ELSE IF ~TurnReclaimable
            THEN /\ UNCHANGED sub
                 /\ last_event' = [op |-> "sub_schedule_reclaim", res |-> "rejected_turn_active"]
            ELSE IF sub.reclaim_timer # 0
                 THEN /\ UNCHANGED sub
                      /\ last_event' = [op |-> "sub_schedule_reclaim", res |-> "already_scheduled"]
                 ELSE /\ sub.ops < MaxSubOps
                      /\ LET t == sub.next_res
                         IN /\ sub' = [sub EXCEPT !.reclaim_timer = t,
                                                 !.next_res = @ + 1,
                                                 !.live_resources = @ \cup {t},
                                                 !.ops = @ + 1]
                            /\ last_event' = [op |-> "sub_schedule_reclaim", res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, turn, session_stopped, session_stops>>

SubReclaimDue(tok) ==
    /\ EnableSubscriberLifecycle
    /\ tok \in SubReclaimTokens
    /\ IF ~session_stopped /\ tok # 0 /\ tok = sub.reclaim_timer /\ sub.reclaim_timer # 0 /\ SubAttachments = {} /\ SubReservations = {} /\ TurnReclaimable
       THEN /\ sub' = [sub EXCEPT !.reclaim_timer = 0,
                                   !.retired_reclaim_timer = tok,
                                   !.live_resources = @ \ {tok}]
            /\ last_event' = [op |-> "sub_reclaim_due", tok |-> tok, res |-> "ok"]
       ELSE /\ UNCHANGED sub
            /\ last_event' = [op |-> "sub_reclaim_due", res |-> "stale"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, turn, session_stopped, session_stops>>

SubStopEffect ==
    sub' = [sub EXCEPT !.role = [c \in Clients |-> "none"],
                       !.support_questions = [c \in Clients |-> FALSE],
                       !.monitors = [c \in Clients |-> 0],
                       !.reclaim_timer = 0,
                       !.retired_reclaim_timer = IF sub.reclaim_timer # 0 THEN sub.reclaim_timer ELSE @,
                       !.cleanup_bag = @ \cup HeldSubResources]

SubStop ==
    /\ EnableSubscriberLifecycle
    /\ ~session_stopped
    /\ (~EnableTurnExecution \/ (turn.phase \in {"idle", "stopped", "failure"} /\ turn.interaction = "none"))
    /\ (~EnableContinuation \/ cont.active_req = 0)
    /\ sub.ops < MaxSubOps
    /\ (SubAttachments # {} \/ SubReservations # {} \/ sub.reclaim_timer # 0)
    /\ sub' = [sub EXCEPT !.role = [c \in Clients |-> "none"],
                          !.support_questions = [c \in Clients |-> FALSE],
                          !.monitors = [c \in Clients |-> 0],
                          !.reclaim_timer = 0,
                          !.retired_reclaim_timer = IF sub.reclaim_timer # 0 THEN sub.reclaim_timer ELSE @,
                          !.cleanup_bag = @ \cup HeldSubResources,
                          !.ops = @ + 1]
    /\ IF EnableConnection /\ conn.op = "pending"
       THEN conn' = [conn EXCEPT !.op = "cancelled",
                                  !.retired_worker = IF conn.worker # 0 THEN conn.worker ELSE @,
                                  !.retired_owner = IF conn.owner # 0 THEN conn.owner ELSE @,
                                  !.cleanup_bag = @ \cup conn.handles,
                                  !.admission = 0,
                                  !.worker = 0,
                                  !.owner = 0,
                                  !.handles = {}]
       ELSE UNCHANGED conn
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, cont, jobs, child, turn, session_stopped, session_stops>>

SubDrainCleanup ==
    /\ EnableSubscriberLifecycle
    /\ sub.cleanup_bag # {}
    /\ sub' = [sub EXCEPT !.live_resources = @ \ sub.cleanup_bag,
                          !.cleanup_bag = {}]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, turn, session_stopped, session_stops>>

SubscriberActions ==
    EnableSubscriberLifecycle /\
        ( \/ \E c \in Clients : SubReserveEditor(c)
          \/ \E c \in Clients, sq \in BOOLEAN : SubTakeEditorReservation(c, sq)
          \/ \E c \in Clients, sq \in BOOLEAN : SubAttach(c, sq)
          \/ \E c \in Clients : SubClaimDriver(c)
          \/ \E c \in SubAttachments, sq \in BOOLEAN : SubSetQuestionAccess(c, sq)
          \/ \E c \in (SubAttachments \cup SubReservations) : SubDetach(c)
          \/ \E c \in (SubAttachments \cup SubReservations) : SubMonitorDown(c)
          \/ \E c \in Clients : SubRecoverQuestionDriver(c)
          \/ SubScheduleReclaim
          \/ \E tok \in SubReclaimTokens : SubReclaimDue(tok)
          \/ SubStop
          \/ SubDrainCleanup )

\* ---------------------------------------------------------------------------
\* 5d. TurnExecution Actions (Coupled with Continuation & Subscriber Reclaim)
\* ---------------------------------------------------------------------------

TurnBegin ==
    /\ EnableTurnExecution
    /\ IF session_stopped
       THEN /\ UNCHANGED <<turn, cont, sub>>
            /\ last_event' = [op |-> "turn_begin", res |-> "session_stopped"]
       ELSE IF turn.phase \notin {"idle", "stopped", "failure"}
            THEN /\ UNCHANGED <<turn, cont, sub>>
                 /\ last_event' = [op |-> "turn_begin", res |-> "rejected_phase"]
            ELSE IF EnableContinuation /\ (cont.checkpoint # 0 \/ cont.reconcile_failed)
                 THEN /\ UNCHANGED <<turn, cont, sub>>
                      /\ last_event' = [op |-> "turn_begin", res |-> "effect_reconciliation_required"]
                 ELSE IF EnableContinuation /\ cont.active_req # 0
                      THEN /\ UNCHANGED <<turn, cont, sub>>
                           /\ last_event' = [op |-> "turn_begin", res |-> "rejected_busy"]
                      ELSE /\ turn.starts < MaxTurnStarts
                           /\ (~EnableContinuation \/ cont.reqs + Len(turn.queue) < MaxContReqs)
                           /\ turn' = [turn EXCEPT !.phase = "admitting", !.starts = @ + 1]
                           /\ IF EnableContinuation
                              THEN LET req == cont.next_handle
                                       h == cont.next_handle + 1
                                   IN cont' = [cont EXCEPT !.active_req = req,
                                                           !.dispatch = "assessing",
                                                           !.dispatch_handle = h,
                                                           !.next_handle = cont.next_handle + 2,
                                                           !.live_handles = @ \cup {h},
                                                           !.reqs = @ + 1]
                              ELSE UNCHANGED cont
                           /\ ClearReclaimTimerEffect
                           /\ last_event' = [op |-> "turn_begin", res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, session_stopped, session_stops>>

TurnDispatchResolve(outcome) ==
    /\ EnableTurnExecution
    /\ ~EnableContinuation
    /\ turn.phase = "admitting"
    /\ outcome \in {"admitted", "refused"}
    /\ IF outcome = "admitted"
       THEN /\ turn' = [turn EXCEPT !.phase = "starting"]
            /\ JobCommitInflightNoticesEffect
            /\ ChildCommitInflightNoticesEffect
            /\ last_event' = [op |-> "turn_dispatch_resolve", outcome |-> "admitted", res |-> "ok"]
       ELSE /\ ((JobHasInflightNotice = {} /\ ~ChildHasInflightNotice) \/ turn.ops < MaxTurnOps)
            /\ turn' = [turn EXCEPT !.phase = "stopped",
                                    !.interaction = "none",
                                    !.interaction_kind = "none",
                                    !.interaction_id = 0,
                                    !.interaction_call = 0,
                                    !.provider_ended = FALSE,
                                    !.reply_alive = FALSE,
                                    !.auto_approve = FALSE,
                                    !.ops = IF (JobHasInflightNotice # {} \/ ChildHasInflightNotice) THEN @ + 1 ELSE @]
            /\ JobRevertInflightNoticesEffect
            /\ ChildRevertInflightNoticesEffect
            /\ last_event' = [op |-> "turn_dispatch_resolve", outcome |-> "refused", res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, cont, sub, session_stopped, session_stops>>

TurnStreamStart ==
    /\ EnableTurnExecution
    /\ turn.phase = "starting"
    /\ (~EnableContinuation \/ cont.dispatch = "admitted")
    /\ turn' = [turn EXCEPT !.phase = "thinking"]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, sub, session_stopped, session_stops>>

TurnSetAutoApprove(b) ==
    /\ EnableTurnExecution
    /\ b \in BOOLEAN
    /\ IF session_stopped
       THEN /\ UNCHANGED <<turn, sub>>
            /\ last_event' = [op |-> "turn_auto_approve", res |-> "session_stopped"]
       ELSE IF turn.phase \notin {"starting", "thinking", "tool_execution"}
            THEN /\ UNCHANGED <<turn, sub>>
                 /\ last_event' = [op |-> "turn_auto_approve", res |-> "rejected_phase"]
            ELSE /\ turn.auto_approve # b
                 /\ turn.ops < MaxTurnOps
                 /\ turn' = [turn EXCEPT !.auto_approve = b, !.ops = @ + 1]
                 /\ IF b
                    THEN ClearReclaimTimerEffect
                    ELSE UNCHANGED sub
                 /\ last_event' = [op |-> "turn_auto_approve", res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, session_stopped, session_stops>>

\* Non-auto-approvable tools (such as `move_to_project` in `Session.request_tool_approval/3`) pass allow_auto = FALSE and always require explicit one-time interactive approval even when turn.auto_approve is TRUE.
TurnRequestToolApproval(allow_auto) ==
    /\ EnableTurnExecution
    /\ ~session_stopped
    /\ allow_auto \in BOOLEAN
    /\ turn.interaction = "none"
    /\ IF EnableContinuation /\ MaxTurnTools > 0
       THEN /\ turn.phase \in {"thinking", "tool_execution"}
            /\ cont.checkpoint # 0
            /\ (\E k \in 1..cont.call_count : cont.calls[k].status = "pending" /\ cont.calls[k].approval = "required")
            /\ LET call == CHOOSE k \in 1..cont.call_count : cont.calls[k].status = "pending" /\ cont.calls[k].approval = "required"
               IN IF allow_auto /\ turn.auto_approve
                  THEN /\ UNCHANGED turn
                       /\ cont' = [cont EXCEPT !.calls[call].approval = "approved",
                                               !.saved.calls[call].approval = "approved"]
                       /\ last_event' = [op |-> "turn_request_interaction", kind |-> "tool_approval", call |-> call, allow_auto |-> allow_auto, res |-> "auto_approved"]
                  ELSE LET id == turn.next_interaction_id
                       IN /\ turn' = [turn EXCEPT !.interaction = "pending",
                                                  !.interaction_kind = "tool_approval",
                                                  !.interaction_id = id,
                                                  !.interaction_call = call,
                                                  !.next_interaction_id = @ + 1]
                          /\ UNCHANGED cont
                          /\ last_event' = [op |-> "turn_request_interaction", kind |-> "tool_approval", id |-> id, call |-> call, allow_auto |-> allow_auto, res |-> "pending"]
       ELSE /\ turn.ops < MaxTurnOps
            /\ turn.phase \in {"thinking", "tool_execution"}
            /\ IF allow_auto /\ turn.auto_approve
               THEN /\ turn' = [turn EXCEPT !.ops = @ + 1]
                    /\ UNCHANGED cont
                    /\ last_event' = [op |-> "turn_request_interaction", kind |-> "tool_approval", allow_auto |-> allow_auto, res |-> "auto_approved"]
               ELSE LET id == turn.next_interaction_id
                    IN /\ turn' = [turn EXCEPT !.interaction = "pending",
                                               !.interaction_kind = "tool_approval",
                                               !.interaction_id = id,
                                               !.interaction_call = 0,
                                               !.next_interaction_id = @ + 1,
                                               !.ops = @ + 1]
                       /\ UNCHANGED cont
                       /\ last_event' = [op |-> "turn_request_interaction", kind |-> "tool_approval", id |-> id, allow_auto |-> allow_auto, res |-> "pending"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, session_stopped, session_stops>>

TurnRequestInteraction(kind) ==
    IF kind = "tool_approval"
    THEN TurnRequestToolApproval(TRUE)
    ELSE /\ EnableTurnExecution
         /\ ~session_stopped
         /\ kind \in {"question", "provider_question"}
         /\ turn.interaction = "none"
         /\ turn.ops < MaxTurnOps
         /\ IF kind = "question"
            THEN /\ (IF MaxTurnTools > 0 THEN turn.phase = "tool_execution" ELSE turn.phase \in {"thinking", "tool_execution"})
                 /\ (~(EnableContinuation /\ MaxTurnTools > 0)
                     \/ (cont.checkpoint # 0 /\ \E k \in 1..cont.call_count : cont.calls[k].status = "admitted"))
                 /\ IF turn.provider_ended
                    THEN /\ UNCHANGED <<turn, cont>>
                         /\ last_event' = [op |-> "turn_request_interaction", kind |-> "question", res |-> "turn_ended"]
                    ELSE IF EnableSubscriberLifecycle /\ ~HasQuestionOwner
                         THEN /\ UNCHANGED <<turn, cont>>
                              /\ last_event' = [op |-> "turn_request_interaction", kind |-> "question", res |-> "no_question_owner"]
                         ELSE LET id == turn.next_interaction_id
                                  call == IF EnableContinuation /\ MaxTurnTools > 0
                                          THEN CHOOSE k \in 1..cont.call_count : cont.calls[k].status = "admitted"
                                          ELSE 0
                              IN /\ turn' = [turn EXCEPT !.interaction = "pending",
                                                         !.interaction_kind = "question",
                                                         !.interaction_id = id,
                                                         !.interaction_call = call,
                                                         !.reply_alive = TRUE,
                                                         !.next_interaction_id = @ + 1,
                                                         !.ops = @ + 1]
                                 /\ UNCHANGED cont
                                 /\ last_event' = [op |-> "turn_request_interaction", kind |-> "question", id |-> id, res |-> "pending"]
            ELSE /\ turn.phase \in {"thinking", "tool_execution"}
                 /\ (~EnableContinuation \/ (cont.active_req # 0 /\ cont.checkpoint = 0))
                 /\ IF turn.provider_ended
                    THEN /\ UNCHANGED <<turn, cont>>
                         /\ last_event' = [op |-> "turn_request_interaction", kind |-> "provider_question", res |-> "turn_ended"]
                    ELSE IF EnableSubscriberLifecycle /\ ~HasQuestionOwner
                         THEN /\ UNCHANGED <<turn, cont>>
                              /\ last_event' = [op |-> "turn_request_interaction", kind |-> "provider_question", res |-> "no_question_owner"]
                         ELSE LET id == turn.next_interaction_id
                              IN /\ turn' = [turn EXCEPT !.interaction = "pending",
                                                         !.interaction_kind = "provider_question",
                                                         !.interaction_id = id,
                                                         !.interaction_call = 0,
                                                         !.reply_alive = TRUE,
                                                         !.next_interaction_id = @ + 1,
                                                         !.ops = @ + 1]
                                 /\ UNCHANGED cont
                                 /\ last_event' = [op |-> "turn_request_interaction", kind |-> "provider_question", id |-> id, res |-> "pending"]
         /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, session_stopped, session_stops>>

TurnResolveInteraction(c, kind, target) ==
    /\ EnableTurnExecution
    /\ turn.interaction = "pending"
    /\ c \in Clients
    /\ kind \in TurnInteractionKinds
    /\ target \in TurnInteractionTargets
    /\ IF kind # turn.interaction_kind
       THEN /\ UNCHANGED <<turn, cont>>
            /\ last_event' = [op |-> "turn_resolve_interaction", caller |-> c, kind |-> kind, target |-> target, notified |-> FALSE, res |-> "wrong_kind"]
       ELSE IF EnableSubscriberLifecycle /\ IsQuestionInteraction(kind) /\ ~IsQuestionOwner(c)
            THEN /\ UNCHANGED <<turn, cont>>
                 /\ last_event' = [op |-> "turn_resolve_interaction", caller |-> c, kind |-> kind, target |-> target, notified |-> FALSE, res |-> "not_question_owner"]
            ELSE IF EnableSubscriberLifecycle /\ kind = "tool_approval" /\ sub.role[c] # "driver"
                 THEN /\ UNCHANGED <<turn, cont>>
                      /\ last_event' = [op |-> "turn_resolve_interaction", caller |-> c, kind |-> kind, target |-> target, notified |-> FALSE, res |-> "not_driver"]
                 ELSE IF target # turn.interaction_id
                      THEN /\ UNCHANGED <<turn, cont>>
                           /\ last_event' = [op |-> "turn_resolve_interaction", caller |-> c, kind |-> kind, target |-> target, notified |-> FALSE, res |-> "stale_target"]
                      ELSE IF IsQuestionInteraction(kind) /\ ~turn.reply_alive
                           THEN /\ turn' = [turn EXCEPT !.interaction = "none", !.interaction_kind = "none", !.interaction_id = 0, !.interaction_call = 0, !.reply_alive = FALSE]
                                /\ UNCHANGED cont
                                /\ last_event' = [op |-> "turn_resolve_interaction", caller |-> c, kind |-> kind, target |-> target, notified |-> FALSE, res |-> "process_dead"]
                           ELSE /\ turn' = [turn EXCEPT !.interaction = "none", !.interaction_kind = "none", !.interaction_id = 0, !.interaction_call = 0, !.reply_alive = FALSE]
                                /\ IF EnableContinuation /\ turn.interaction_kind = "tool_approval" /\ turn.interaction_call # 0
                                   THEN cont' = [cont EXCEPT !.calls[turn.interaction_call].approval = "approved",
                                                           !.saved.calls[turn.interaction_call].approval = "approved"]
                                   ELSE UNCHANGED cont
                                /\ last_event' = [op |-> "turn_resolve_interaction", caller |-> c, kind |-> kind, target |-> target, notified |-> IsQuestionInteraction(kind), res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, session_stopped, session_stops>>

TurnReplyProcessDie ==
    /\ EnableTurnExecution
    /\ turn.interaction = "pending"
    /\ IsQuestionInteraction(turn.interaction_kind)
    /\ turn.reply_alive
    /\ turn' = [turn EXCEPT !.reply_alive = FALSE]
    /\ last_event' = [op |-> "turn_reply_die", mon |-> turn.interaction_id, res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, sub, session_stopped, session_stops>>

TurnReplyMonitorDown(mon) ==
    /\ EnableTurnExecution
    /\ mon \in TurnReplyMonProbes
    /\ IF turn.interaction = "pending" /\ IsQuestionInteraction(turn.interaction_kind) /\ ~turn.reply_alive /\ mon = turn.interaction_id
       THEN /\ turn' = [turn EXCEPT !.interaction = "none", !.interaction_kind = "none", !.interaction_id = 0, !.interaction_call = 0, !.reply_alive = FALSE]
            /\ last_event' = [op |-> "turn_reply_down", mon |-> mon, target |-> turn.interaction_id, notified |-> FALSE, res |-> "ok"]
       ELSE /\ UNCHANGED turn
            /\ last_event' = [op |-> "turn_reply_down", mon |-> mon, target |-> 0, notified |-> FALSE, res |-> "stale"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, sub, session_stopped, session_stops>>

\* Provider AgentEnd atomically retires an orphaned pending approval or checkpoint-free provider question on turn completion while TurnBeginCompletion strictly rejects pending interactions. Native human questions tied to active tool calls cannot retire silently here.
TurnCompleteRetiringInteraction ==
    /\ EnableTurnExecution
    /\ turn.phase = "thinking"
    /\ turn.active_tools = 0
    /\ turn.interaction = "pending"
    /\ turn.interaction_kind \in {"tool_approval", "provider_question"}
    /\ (~EnableContinuation \/ (~ContHasPendingOrAdmitted /\ cont.dispatch \notin {"assessing", "refused"}))
    /\ turn' = [turn EXCEPT !.phase = "completing", !.interaction = "none", !.interaction_kind = "none", !.interaction_id = 0, !.interaction_call = 0, !.reply_alive = FALSE]
    /\ last_event' = [op |-> "turn_complete_retiring_interaction", notified |-> (IsQuestionInteraction(turn.interaction_kind) /\ turn.reply_alive), res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, sub, session_stopped, session_stops>>

\* Provider AgentEnd arriving while non-checkpoint provider tools are still active fences further question admissions (provider_ended = TRUE) and retires any pending provider question, notifying its recipient iff still live.
TurnRetireProviderQuestion ==
    /\ EnableTurnExecution
    /\ turn.phase = "tool_execution"
    /\ turn.active_tools > 0
    /\ ~turn.provider_ended
    /\ (~EnableContinuation \/ cont.checkpoint = 0)
    /\ (turn.interaction = "none" \/ turn.interaction_kind = "provider_question")
    /\ LET had_q == (turn.interaction = "pending" /\ turn.interaction_kind = "provider_question")
           tid == IF had_q THEN turn.interaction_id ELSE 0
           notified == had_q /\ turn.reply_alive
       IN /\ turn' = [turn EXCEPT !.provider_ended = TRUE,
                                  !.interaction = "none",
                                  !.interaction_kind = "none",
                                  !.interaction_id = 0,
                                  !.interaction_call = 0,
                                  !.reply_alive = FALSE]
          /\ last_event' = [op |-> "turn_retire_provider_question", target |-> tid, notified |-> notified, res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, sub, session_stopped, session_stops>>

TurnToolStarted(origin, req_app) ==
    /\ EnableTurnExecution
    /\ origin \in {"native", "external"}
    /\ req_app \in BOOLEAN
    /\ IF EnforceTurnInteractionGuard /\ turn.interaction = "pending" /\ ~(origin = "external" /\ turn.interaction_kind = "provider_question")
       THEN /\ UNCHANGED <<turn, cont>>
            /\ last_event' = [op |-> "turn_tool_started", res |-> "blocked_interaction_pending"]
       ELSE IF turn.provider_ended \/ turn.phase \notin {"thinking", "tool_execution", "completing"}
            THEN /\ UNCHANGED <<turn, cont>>
                 /\ last_event' = [op |-> "turn_tool_started", res |-> "rejected_phase"]
            ELSE IF EnableContinuation /\ (cont.active_req = 0 \/ cont.dispatch # "admitted" \/ ContHasPendingOrAdmitted)
                 THEN /\ UNCHANGED <<turn, cont>>
                      /\ last_event' = [op |-> "turn_tool_started", res |-> "rejected_continuation"]
                 ELSE /\ turn.active_tools < MaxTurnTools
                      /\ turn.ops < MaxTurnOps
                      /\ turn' = [turn EXCEPT !.phase = "tool_execution", !.active_tools = @ + 1, !.ops = @ + 1]
                      /\ IF EnableContinuation /\ origin = "native" /\ ContCheckpointDone
                         THEN LET new_cp == cont.checkpoint + 1
                                  new_calls == [k \in ContCalls |-> IF k = 1 THEN [status |-> "pending", approval |-> IF req_app THEN "required" ELSE "ready", was_admitted |-> FALSE, completed_by |-> "none"] ELSE EmptyContCall]
                                  new_saved == [checkpoint |-> new_cp, call_count |-> 1, calls |-> new_calls, transcript_id |-> cont.transcript_id, has_boundaries |-> cont.has_boundaries]
                              IN cont' = [cont EXCEPT !.checkpoint = new_cp,
                                                      !.call_count = 1,
                                                      !.calls = new_calls,
                                                      !.dispatch = "none",
                                                      !.reconcile_staged = FALSE,
                                                      !.cleanup_bag = @ \cup HeldContinuationHandles,
                                                      !.dispatch_handle = 0,
                                                      !.retired_attempt = IF cont.dispatch_handle # 0 THEN cont.dispatch_handle ELSE @,
                                                      !.saved = new_saved]
                         ELSE UNCHANGED cont
                      /\ last_event' = [op |-> "turn_tool_started", res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, session_stopped, session_stops>>

TurnToolCompleted ==
    /\ EnableTurnExecution
    /\ turn.phase = "tool_execution"
    /\ turn.active_tools > 0
    /\ (turn.interaction = "pending" /\ turn.interaction_kind = "question" => turn.active_tools > 1)
    /\ turn' = [turn EXCEPT !.active_tools = @ - 1,
                            !.phase = IF turn.active_tools - 1 = 0 THEN "thinking" ELSE "tool_execution"]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, sub, session_stopped, session_stops>>

\* Rejects pending interactions; provider AgentEnd retires orphaned approvals atomically via TurnCompleteRetiringInteraction instead of TurnBeginCompletion.
TurnBeginCompletion ==
    /\ EnableTurnExecution
    /\ IF turn.phase \notin {"thinking", "tool_execution"}
       THEN /\ UNCHANGED turn
            /\ last_event' = [op |-> "turn_begin_completion", res |-> "rejected_phase"]
       ELSE IF turn.active_tools > 0
            THEN /\ UNCHANGED turn
                 /\ last_event' = [op |-> "turn_begin_completion", res |-> "rejected_active_tools"]
            ELSE IF turn.interaction = "pending"
                 THEN /\ UNCHANGED turn
                      /\ last_event' = [op |-> "turn_begin_completion", res |-> "rejected_pending_interaction"]
                 ELSE IF EnableContinuation /\ ContHasPendingOrAdmitted
                      THEN /\ UNCHANGED turn
                           /\ last_event' = [op |-> "turn_begin_completion", res |-> "rejected_active_checkpoint"]
                      ELSE IF EnableContinuation /\ cont.dispatch \in {"assessing", "refused"}
                           THEN /\ UNCHANGED turn
                                /\ last_event' = [op |-> "turn_begin_completion", res |-> "rejected_continuation"]
                           ELSE /\ turn' = [turn EXCEPT !.phase = "completing"]
                                /\ last_event' = [op |-> "turn_begin_completion", res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, sub, session_stopped, session_stops>>

TurnFinishCompletion ==
    /\ EnableTurnExecution
    /\ turn.phase = "completing"
    /\ (~EnableContinuation \/ (cont.active_req # 0 /\ cont.dispatch \in {"none", "admitted"} /\ ContCheckpointDone /\ ~cont.reconcile_staged))
    /\ turn' = [turn EXCEPT !.phase = "idle",
                            !.provider_ended = FALSE,
                            !.reply_alive = FALSE,
                            !.auto_approve = FALSE,
                            !.saved_queue = IF EnablePersistence /\ pers.enabled THEN turn.queue ELSE @]
    /\ IF EnableContinuation
       THEN LET new_tid == cont.transcript_id + 1
                new_saved == [checkpoint |-> 0, call_count |-> 0, calls |-> EmptyContCalls, transcript_id |-> new_tid, has_boundaries |-> TRUE]
            IN cont' = [cont EXCEPT !.active_req = 0,
                                    !.retired_req = cont.active_req,
                                    !.checkpoint = 0,
                                    !.call_count = 0,
                                    !.calls = EmptyContCalls,
                                    !.dispatch = "none",
                                    !.cleanup_bag = @ \cup HeldContinuationHandles,
                                    !.dispatch_handle = 0,
                                    !.retired_attempt = IF cont.dispatch_handle # 0 THEN cont.dispatch_handle ELSE @,
                                    !.transcript_id = new_tid,
                                    !.has_boundaries = TRUE,
                                    !.saved = new_saved]
       ELSE UNCHANGED cont
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, session_stopped, session_stops>>

TurnStop ==
    /\ EnableTurnExecution
    /\ ~session_stopped
    /\ turn.phase \in {"admitting", "starting", "thinking", "tool_execution", "completing"}
    /\ turn.ops < MaxTurnOps
    /\ turn' = [turn EXCEPT !.phase = "stopped", !.active_tools = 0, !.interaction = "none", !.interaction_kind = "none", !.interaction_id = 0, !.interaction_call = 0, !.provider_ended = FALSE, !.reply_alive = FALSE, !.auto_approve = FALSE, !.ops = @ + 1]
    /\ IF EnableContinuation /\ cont.active_req # 0
       THEN ContCancelRequestEffect
       ELSE UNCHANGED cont
    /\ JobRevertInflightNoticesEffect
    /\ ChildRevertInflightNoticesEffect
    /\ last_event' = [op |-> "turn_stop", notified |-> (turn.interaction = "pending" /\ IsQuestionInteraction(turn.interaction_kind) /\ turn.reply_alive), res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, sub, session_stopped, session_stops>>

TurnFail ==
    /\ EnableTurnExecution
    /\ ~session_stopped
    /\ turn.phase \in {"admitting", "starting", "thinking", "tool_execution", "completing"}
    /\ turn.ops < MaxTurnOps
    /\ turn' = [turn EXCEPT !.phase = "failure", !.active_tools = 0, !.interaction = "none", !.interaction_kind = "none", !.interaction_id = 0, !.interaction_call = 0, !.provider_ended = FALSE, !.reply_alive = FALSE, !.auto_approve = FALSE, !.ops = @ + 1]
    /\ IF EnableContinuation /\ cont.active_req # 0
       THEN ContCancelRequestEffect
       ELSE UNCHANGED cont
    /\ JobRevertInflightNoticesEffect
    /\ ChildRevertInflightNoticesEffect
    /\ last_event' = [op |-> "turn_fail", notified |-> (turn.interaction = "pending" /\ IsQuestionInteraction(turn.interaction_kind) /\ turn.reply_alive), res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, sub, session_stopped, session_stops>>

TurnQueueMessage ==
    /\ EnableTurnExecution
    /\ ~session_stopped
    /\ Len(turn.queue) < MaxQueuedMsgs
    /\ turn.starts < MaxTurnStarts
    /\ (~EnableContinuation \/ cont.reqs + Len(turn.queue) < MaxContReqs)
    /\ LET next_q == Append(turn.queue, [id |-> turn.next_q_id, rev |-> 1])
       IN turn' = [turn EXCEPT !.queue = next_q,
                               !.saved_queue = IF EnablePersistence /\ pers.enabled /\ (~EnableContinuation \/ ~cont.reconcile_failed) THEN next_q ELSE @,
                               !.next_q_id = @ + 1,
                               !.starts = @ + 1]
    /\ ClearReclaimTimerEffect
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, session_stopped, session_stops>>

TurnEditQueued(qid) ==
    /\ EnableTurnExecution
    /\ ~session_stopped
    /\ Len(turn.queue) > 0
    /\ qid \in {turn.queue[i].id : i \in 1..Len(turn.queue)}
    /\ turn.ops < MaxTurnOps
    /\ LET idx == TurnQueueEntryIdx(turn.queue, qid)
           next_q == [turn.queue EXCEPT ![idx].rev = @ + 1]
       IN /\ idx > 0
          /\ turn' = [turn EXCEPT !.queue = next_q,
                                  !.saved_queue = IF EnablePersistence /\ pers.enabled /\ (~EnableContinuation \/ ~cont.reconcile_failed) THEN next_q ELSE @,
                                  !.ops = @ + 1]
          /\ last_event' = [op |-> "turn_edit_queued", qid |-> qid, rev |-> turn.queue[idx].rev + 1, res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, sub, session_stopped, session_stops>>

TurnDrainQueued ==
    /\ EnableTurnExecution
    /\ ~session_stopped
    /\ turn.phase \in {"idle", "stopped", "failure"}
    /\ Len(turn.queue) > 0
    /\ (~EnableContinuation \/ (cont.active_req = 0 /\ cont.checkpoint = 0 /\ ~cont.reconcile_failed))
    /\ LET entry == turn.queue[1]
           next_q == RemoveQueueIdx(turn.queue, 1)
       IN /\ turn' = [turn EXCEPT !.queue = next_q,
                                  !.saved_queue = IF EnablePersistence /\ pers.enabled THEN next_q ELSE @,
                                  !.phase = "admitting"]
          /\ IF EnableContinuation
             THEN LET req == cont.next_handle
                      h == cont.next_handle + 1
                  IN cont' = [cont EXCEPT !.active_req = req,
                                          !.dispatch = "assessing",
                                          !.dispatch_handle = h,
                                          !.next_handle = cont.next_handle + 2,
                                          !.live_handles = @ \cup {h},
                                          !.reqs = @ + 1]
             ELSE UNCHANGED cont
          /\ ClearReclaimTimerEffect
          /\ last_event' = [op |-> "turn_drain_queued", qid |-> entry.id, rev |-> entry.rev, res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, session_stopped, session_stops>>

TurnSendQueuedNow(qid, qrev, reconcile_ok, pre_admit_ok) ==
    /\ EnableTurnExecution
    /\ qid \in TurnQueueIds
    /\ qrev \in TurnQueueRevsFor(qid)
    /\ reconcile_ok \in BOOLEAN
    /\ pre_admit_ok \in BOOLEAN
    /\ IF session_stopped
       THEN /\ UNCHANGED <<turn, cont, pers, sub, jobs, child>>
            /\ last_event' = [op |-> "turn_send_queued_now", res |-> "session_stopped"]
       ELSE IF turn.phase \notin {"admitting", "starting", "thinking", "tool_execution", "completing"}
            THEN /\ UNCHANGED <<turn, cont, pers, sub, jobs, child>>
                 /\ last_event' = [op |-> "turn_send_queued_now", res |-> "requires_active_turn"]
            ELSE LET idx == TurnQueueEntryIdx(turn.queue, qid)
                 IN IF idx = 0
                    THEN /\ UNCHANGED <<turn, cont, pers, sub, jobs, child>>
                         /\ last_event' = [op |-> "turn_send_queued_now", res |-> "not_found"]
                    ELSE IF qrev # turn.queue[idx].rev
                         THEN /\ UNCHANGED <<turn, cont, pers, sub, jobs, child>>
                              /\ last_event' = [op |-> "turn_send_queued_now", res |-> "stale_revision"]
                         ELSE /\ turn.ops < MaxTurnOps
                              /\ IF EnableContinuation /\ cont.checkpoint # 0
                                 THEN IF cont.reconcile_failed \/ ~reconcile_ok
                                      THEN /\ (cont.reconcile_failed \/ cont.reconcile_failures < MaxPersistFailures)
                                           /\ turn' = [turn EXCEPT !.phase = "failure",
                                                                   !.active_tools = 0,
                                                                   !.interaction = "none",
                                                                   !.interaction_kind = "none",
                                                                   !.interaction_id = 0,
                                                                   !.interaction_call = 0,
                                                                   !.provider_ended = FALSE,
                                                                   !.reply_alive = FALSE,
                                                                   !.auto_approve = FALSE,
                                                                   !.ops = @ + 1]
                                           /\ cont' = [cont EXCEPT !.active_req = 0,
                                                                   !.retired_req = IF cont.active_req # 0 THEN cont.active_req ELSE @,
                                                                   !.dispatch = "none",
                                                                   !.reconcile_staged = FALSE,
                                                                   !.reconcile_failed = TRUE,
                                                                   !.reconcile_failures = IF cont.reconcile_failed THEN @ ELSE @ + 1,
                                                                   !.cleanup_bag = @ \cup HeldContinuationHandles,
                                                                   !.dispatch_handle = 0,
                                                                   !.retired_attempt = IF cont.dispatch_handle # 0 THEN cont.dispatch_handle ELSE @]
                                           /\ IF EnablePersistence /\ pers.enabled
                                              THEN pers' = [pers EXCEPT !.dirty = TRUE,
                                                                        !.dirty_during_save = (pers.saving \/ pers.dirty_during_save),
                                                                        !.timer = 0,
                                                                        !.retired_timer = IF pers.timer # 0 THEN pers.timer ELSE @,
                                                                        !.cleanup_bag = @ \cup (IF pers.timer # 0 THEN {pers.timer} ELSE {})]
                                              ELSE UNCHANGED pers
                                           /\ JobRevertInflightNoticesEffect
                                           /\ ChildRevertInflightNoticesEffect
                                           /\ UNCHANGED sub
                                           /\ last_event' = [op |-> "turn_send_queued_now", qid |-> qid, qrev |-> qrev, notified |-> (turn.interaction = "pending" /\ IsQuestionInteraction(turn.interaction_kind) /\ turn.reply_alive), res |-> "blocked_checkpoint"]
                                      ELSE LET new_tid == cont.transcript_id + 1
                                               new_saved == [checkpoint |-> 0, call_count |-> 0, calls |-> EmptyContCalls, transcript_id |-> new_tid, has_boundaries |-> TRUE]
                                           IN IF ~pre_admit_ok
                                              THEN /\ turn' = [turn EXCEPT !.phase = "stopped",
                                                                           !.active_tools = 0,
                                                                           !.interaction = "none",
                                                                           !.interaction_kind = "none",
                                                                           !.interaction_id = 0,
                                                                           !.interaction_call = 0,
                                                                           !.provider_ended = FALSE,
                                                                           !.reply_alive = FALSE,
                                                                           !.auto_approve = FALSE,
                                                                           !.ops = @ + 1]
                                                   /\ cont' = [cont EXCEPT !.active_req = 0,
                                                                           !.retired_req = IF cont.active_req # 0 THEN cont.active_req ELSE @,
                                                                           !.checkpoint = 0,
                                                                           !.call_count = 0,
                                                                           !.calls = EmptyContCalls,
                                                                           !.dispatch = "none",
                                                                           !.reconcile_staged = FALSE,
                                                                           !.reconcile_failed = FALSE,
                                                                           !.cleanup_bag = @ \cup HeldContinuationHandles,
                                                                           !.dispatch_handle = 0,
                                                                           !.retired_attempt = IF cont.dispatch_handle # 0 THEN cont.dispatch_handle ELSE @,
                                                                           !.transcript_id = new_tid,
                                                                           !.has_boundaries = TRUE,
                                                                           !.saved = new_saved]
                                                   /\ UNCHANGED <<pers, sub>>
                                                   /\ JobRevertInflightNoticesEffect
                                                   /\ ChildRevertInflightNoticesEffect
                                                   /\ last_event' = [op |-> "turn_send_queued_now", qid |-> qid, qrev |-> qrev, notified |-> (turn.interaction = "pending" /\ IsQuestionInteraction(turn.interaction_kind) /\ turn.reply_alive), res |-> "refused_before_admission"]
                                              ELSE LET req == cont.next_handle
                                                       h == cont.next_handle + 1
                                                       next_q == RemoveQueueIdx(turn.queue, idx)
                                                   IN /\ turn' = [turn EXCEPT !.queue = next_q,
                                                                              !.saved_queue = IF EnablePersistence /\ pers.enabled THEN next_q ELSE @,
                                                                              !.phase = "admitting",
                                                                              !.active_tools = 0,
                                                                              !.interaction = "none",
                                                                              !.interaction_kind = "none",
                                                                              !.interaction_id = 0,
                                                                              !.interaction_call = 0,
                                                                              !.provider_ended = FALSE,
                                                                              !.reply_alive = FALSE,
                                                                              !.auto_approve = FALSE,
                                                                              !.ops = @ + 1]
                                                      /\ cont' = [cont EXCEPT !.active_req = req,
                                                                              !.retired_req = IF cont.active_req # 0 THEN cont.active_req ELSE @,
                                                                              !.checkpoint = 0,
                                                                              !.call_count = 0,
                                                                              !.calls = EmptyContCalls,
                                                                              !.dispatch = "assessing",
                                                                              !.dispatch_handle = h,
                                                                              !.retired_attempt = IF cont.dispatch_handle # 0 THEN cont.dispatch_handle ELSE @,
                                                                              !.next_handle = cont.next_handle + 2,
                                                                              !.reconcile_staged = FALSE,
                                                                              !.reconcile_failed = FALSE,
                                                                              !.cleanup_bag = @ \cup HeldContinuationHandles,
                                                                              !.live_handles = @ \cup {h},
                                                                              !.transcript_id = new_tid,
                                                                              !.has_boundaries = TRUE,
                                                                              !.saved = new_saved,
                                                                              !.reqs = @ + 1]
                                                      /\ IF EnablePersistence /\ pers.enabled
                                                         THEN pers' = [pers EXCEPT !.dirty = TRUE,
                                                                                   !.dirty_during_save = (pers.saving \/ pers.dirty_during_save),
                                                                                   !.timer = 0,
                                                                                   !.retired_timer = IF pers.timer # 0 THEN pers.timer ELSE @,
                                                                                   !.cleanup_bag = @ \cup (IF pers.timer # 0 THEN {pers.timer} ELSE {})]
                                                         ELSE UNCHANGED pers
                                                      /\ JobRevertInflightNoticesEffect
                                                      /\ ChildRevertInflightNoticesEffect
                                                      /\ ClearReclaimTimerEffect
                                                      /\ last_event' = [op |-> "turn_send_queued_now", qid |-> qid, qrev |-> qrev, notified |-> (turn.interaction = "pending" /\ IsQuestionInteraction(turn.interaction_kind) /\ turn.reply_alive), res |-> "ok"]
                                 ELSE IF ~pre_admit_ok
                                      THEN /\ turn' = [turn EXCEPT !.phase = "stopped",
                                                                   !.active_tools = 0,
                                                                   !.interaction = "none",
                                                                   !.interaction_kind = "none",
                                                                   !.interaction_id = 0,
                                                                   !.interaction_call = 0,
                                                                   !.provider_ended = FALSE,
                                                                   !.reply_alive = FALSE,
                                                                   !.auto_approve = FALSE,
                                                                   !.ops = @ + 1]
                                           /\ IF EnableContinuation /\ cont.active_req # 0
                                              THEN ContCancelRequestEffect
                                              ELSE UNCHANGED cont
                                           /\ UNCHANGED <<pers, sub>>
                                           /\ JobRevertInflightNoticesEffect
                                           /\ ChildRevertInflightNoticesEffect
                                           /\ last_event' = [op |-> "turn_send_queued_now", qid |-> qid, qrev |-> qrev, notified |-> (turn.interaction = "pending" /\ IsQuestionInteraction(turn.interaction_kind) /\ turn.reply_alive), res |-> "refused_before_admission"]
                                      ELSE LET next_q == RemoveQueueIdx(turn.queue, idx)
                                           IN /\ turn' = [turn EXCEPT !.queue = next_q,
                                                                      !.saved_queue = IF EnablePersistence /\ pers.enabled THEN next_q ELSE @,
                                                                      !.phase = "admitting",
                                                                      !.active_tools = 0,
                                                                      !.interaction = "none",
                                                                      !.interaction_kind = "none",
                                                                      !.interaction_id = 0,
                                                                      !.interaction_call = 0,
                                                                      !.provider_ended = FALSE,
                                                                      !.reply_alive = FALSE,
                                                                      !.auto_approve = FALSE,
                                                                      !.ops = @ + 1]
                                              /\ IF EnableContinuation
                                                 THEN LET req == cont.next_handle
                                                          h == cont.next_handle + 1
                                                      IN cont' = [cont EXCEPT !.active_req = req,
                                                                              !.retired_req = IF cont.active_req # 0 THEN cont.active_req ELSE @,
                                                                              !.dispatch = "assessing",
                                                                              !.dispatch_handle = h,
                                                                              !.retired_attempt = IF cont.dispatch_handle # 0 THEN cont.dispatch_handle ELSE @,
                                                                              !.next_handle = cont.next_handle + 2,
                                                                              !.cleanup_bag = @ \cup HeldContinuationHandles,
                                                                              !.live_handles = @ \cup {h},
                                                                              !.reqs = @ + 1]
                                                 ELSE UNCHANGED cont
                                              /\ IF EnablePersistence /\ pers.enabled
                                                 THEN pers' = [pers EXCEPT !.dirty = TRUE,
                                                                           !.dirty_during_save = (pers.saving \/ pers.dirty_during_save),
                                                                           !.timer = 0,
                                                                           !.retired_timer = IF pers.timer # 0 THEN pers.timer ELSE @,
                                                                           !.cleanup_bag = @ \cup (IF pers.timer # 0 THEN {pers.timer} ELSE {})]
                                                 ELSE UNCHANGED pers
                                              /\ JobRevertInflightNoticesEffect
                                              /\ ChildRevertInflightNoticesEffect
                                              /\ ClearReclaimTimerEffect
                                              /\ last_event' = [op |-> "turn_send_queued_now", qid |-> qid, qrev |-> qrev, notified |-> (turn.interaction = "pending" /\ IsQuestionInteraction(turn.interaction_kind) /\ turn.reply_alive), res |-> "ok"]
    /\ UNCHANGED <<prov, conn, session_stopped, session_stops>>

TurnExecutionActions ==
    EnableTurnExecution /\
        ( \/ TurnBegin
          \/ \E out \in {"admitted", "refused"} : TurnDispatchResolve(out)
          \/ TurnStreamStart
          \/ \E b \in BOOLEAN : TurnSetAutoApprove(b)
          \/ \E kind \in {"question", "provider_question"} : TurnRequestInteraction(kind)
          \/ \E allow_auto \in BOOLEAN : TurnRequestToolApproval(allow_auto)
          \/ \E c \in Clients, kind \in TurnInteractionKinds, tgt \in TurnInteractionTargets :
                 /\ ((EnableSubscriberLifecycle /\ ((IsQuestionInteraction(kind) /\ ~IsQuestionOwner(c)) \/ (kind = "tool_approval" /\ sub.role[c] # "driver"))) => (kind = turn.interaction_kind /\ tgt = turn.interaction_id))
                 /\ (kind # turn.interaction_kind => tgt = turn.interaction_id)
                 /\ TurnResolveInteraction(c, kind, tgt)
          \/ TurnReplyProcessDie
          \/ \E mon \in TurnReplyMonProbes : TurnReplyMonitorDown(mon)
          \/ TurnCompleteRetiringInteraction
          \/ TurnRetireProviderQuestion
          \/ IF EnableContinuation
             THEN ( \/ ( ~(turn.interaction = "pending" /\ turn.interaction_kind = "provider_question")
                         /\ ~(cont.checkpoint = 0 /\ turn.active_tools > 0)
                         /\ \E req_app \in (IF MaxTurnTools > 0 /\ EnableSubscriberLifecycle THEN BOOLEAN ELSE {FALSE}) :
                                TurnToolStarted("native", req_app) )
                    \/ ( cont.checkpoint = 0
                         /\ TurnToolStarted("external", FALSE) ) )
             ELSE TurnToolStarted(IF turn.interaction = "pending" /\ turn.interaction_kind = "provider_question" THEN "external" ELSE "native", FALSE)
          \/ TurnToolCompleted
          \/ TurnBeginCompletion
          \/ TurnFinishCompletion
          \/ TurnStop
          \/ TurnFail
          \/ TurnQueueMessage
          \/ \E qid \in {turn.queue[i].id : i \in 1..Len(turn.queue)} : TurnEditQueued(qid)
          \/ TurnDrainQueued
          \/ \E qid \in TurnQueueIds : \E qrev \in TurnQueueRevsFor(qid), rok \in BOOLEAN, pa \in BOOLEAN :
                 /\ ((session_stopped \/ turn.phase \in {"idle", "stopped", "failure"}) => (qid = 0 /\ qrev = 0 /\ rok /\ ~pa))
                 /\ (TurnQueueEntryIdx(turn.queue, qid) = 0 => (qrev = 0 /\ rok /\ ~pa))
                 /\ ((TurnQueueEntryIdx(turn.queue, qid) > 0 /\ qrev # turn.queue[TurnQueueEntryIdx(turn.queue, qid)].rev) => (rok /\ ~pa))
                 /\ ((~(EnableContinuation /\ cont.checkpoint # 0 /\ ~cont.reconcile_failed /\ cont.reconcile_failures < MaxPersistFailures)) => rok)
                 /\ (~rok => ~pa)
                 /\ TurnSendQueuedNow(qid, qrev, rok, pa) )

\* ---------------------------------------------------------------------------
\* 6. Coordinated Session Teardown & Quiescence
\* ---------------------------------------------------------------------------

SessionStop ==
    /\ ~session_stopped
    /\ session_stops < MaxSessionStops
    /\ IF \/ (EnableProvider /\ (prov.phase # "stopped" \/ prov.failed \/ prov.retry_attempts > 0))
          \/ (EnablePersistence /\ (pers.timer # 0 \/ pers.dirty \/ pers.saving))
          \/ (EnableConnection /\ conn.op # "none")
          \/ (EnableContinuation /\ (cont.active_req # 0 \/ cont.checkpoint # 0 \/ cont.reconcile_failed \/ cont.reconcile_staged))
          \/ (EnableJobLedger /\ (job_running # {} \/ JobHasUnconfirmedNotice # {}))
          \/ (EnableChildLedger /\ (HeldChildResources # {} \/ \E c \in ChildSlots : child.status[c] \in {"queued", "running"} \/ child.pending_notices[c] > 0 \/ child.inflight_notices[c] > 0))
          \/ (EnableSubscriberLifecycle /\ (SubAttachments # {} \/ SubReservations # {} \/ sub.reclaim_timer # 0))
          \/ (EnableTurnExecution /\ (turn.phase \notin {"idle", "stopped", "failure"} \/ turn.active_tools > 0 \/ turn.interaction # "none" \/ turn.queue # <<>> \/ turn.auto_approve))
       THEN TRUE ELSE FALSE
    /\ IF EnableProvider THEN ProviderStopEffect ELSE UNCHANGED prov
    /\ IF EnablePersistence THEN PersistCancelEffect ELSE UNCHANGED pers
    /\ IF EnableConnection THEN ConnInvalidateEffect ELSE UNCHANGED conn
    /\ IF EnableContinuation /\ (cont.active_req # 0 \/ cont.reconcile_staged) THEN ContCancelRequestEffect ELSE UNCHANGED cont
    /\ IF EnableJobLedger
       THEN IF EnforcePreserveNoticesOnStop
            THEN jobs' = [jobs EXCEPT
                    !.status = [j \in JobSlots |-> IF jobs.status[j] = "running" THEN "interrupted" ELSE jobs.status[j]],
                    !.readiness = [j \in JobSlots |-> IF jobs.status[j] = "running" /\ jobs.readiness[j] = "waiting" THEN "timed_out" ELSE jobs.readiness[j]],
                    !.notice = [j \in JobSlots |-> IF jobs.notice[j] = "inflight" \/ (jobs.status[j] = "running" /\ (jobs.services[j] # "none" \/ jobs.mode[j] = "background")) THEN "pending" ELSE jobs.notice[j]],
                    !.cleanup_bag = @ \cup HeldJobMonitors,
                    !.admissions = [j \in JobSlots |-> 0]]
            ELSE jobs' = [jobs EXCEPT
                    !.status = [j \in JobSlots |-> IF jobs.status[j] = "running" THEN "interrupted" ELSE jobs.status[j]],
                    !.readiness = [j \in JobSlots |-> IF jobs.status[j] = "running" /\ jobs.readiness[j] = "waiting" THEN "timed_out" ELSE jobs.readiness[j]],
                    !.notice = [j \in JobSlots |-> IF jobs.notice[j] \in {"pending", "inflight"} \/ (jobs.status[j] = "running" /\ (jobs.services[j] # "none" \/ jobs.mode[j] = "background")) THEN "delivered" ELSE jobs.notice[j]],
                    !.cleanup_bag = @ \cup HeldJobMonitors,
                    !.admissions = [j \in JobSlots |-> 0]]
       ELSE UNCHANGED jobs
    /\ IF EnableChildLedger
       THEN LET active_waiters == HeldChildWaiterTimers
                active_mons == HeldChildMonitors
            IN IF EnforcePreserveNoticesOnStop
               THEN child' = [child EXCEPT
                       !.status = [c \in ChildSlots |-> IF child.status[c] \in {"queued", "running"} THEN "ended_failed" ELSE child.status[c]],
                       !.pending_notices = [c \in ChildSlots |-> child.pending_notices[c] + child.inflight_notices[c] + (IF child.status[c] = "running" THEN 1 ELSE 0)],
                       !.inflight_notices = [c \in ChildSlots |-> 0],
                       !.runner = [c \in ChildSlots |-> 0],
                       !.session = [c \in ChildSlots |-> FALSE],
                       !.waiters = {},
                       !.retired_wait_timer = IF active_waiters # {} THEN CHOOSE t \in active_waiters : TRUE ELSE @,
                       !.monitors = [c \in ChildSlots |-> 0],
                       !.cleanup_bag = @ \cup active_mons \cup active_waiters]
               ELSE child' = [child EXCEPT
                       !.status = [c \in ChildSlots |-> IF child.status[c] \in {"queued", "running"} THEN "ended_failed" ELSE child.status[c]],
                       !.pending_notices = [c \in ChildSlots |-> 0],
                       !.inflight_notices = [c \in ChildSlots |-> 0],
                       !.runner = [c \in ChildSlots |-> 0],
                       !.session = [c \in ChildSlots |-> FALSE],
                       !.waiters = {},
                       !.retired_wait_timer = IF active_waiters # {} THEN CHOOSE t \in active_waiters : TRUE ELSE @,
                       !.monitors = [c \in ChildSlots |-> 0],
                       !.cleanup_bag = @ \cup active_mons \cup active_waiters]
       ELSE UNCHANGED child
    /\ IF EnableSubscriberLifecycle THEN SubStopEffect ELSE UNCHANGED sub
    /\ IF EnableTurnExecution
       THEN turn' = [turn EXCEPT !.phase = IF @ \in {"idle", "stopped", "failure"} THEN @ ELSE "stopped",
                                 !.active_tools = 0,
                                 !.interaction = "none",
                                 !.interaction_kind = "none",
                                 !.interaction_id = 0,
                                 !.interaction_call = 0,
                                 !.provider_ended = FALSE,
                                 !.reply_alive = FALSE,
                                 !.auto_approve = FALSE]
       ELSE UNCHANGED turn
    /\ session_stopped' = TRUE
    /\ session_stops' = session_stops + 1
    /\ last_event' = [op |-> "session_stop", notified |-> (EnableTurnExecution /\ turn.interaction = "pending" /\ IsQuestionInteraction(turn.interaction_kind) /\ turn.reply_alive), res |-> "ok"]

ProviderQuiescent ==
    ~EnableProvider \/
        /\ prov.phase \in {"stopped", "running", "terminal_failure"}
        /\ (prov.phase = "running" => prov.proc_alive)
        /\ (prov.phase = "stopped" => ~prov.failed)
        /\ prov.health_timer = 0
        /\ prov.retry_timer = 0
        /\ prov.cleanup_bag = {}
        /\ prov.live_resources = HeldProviderResources

PersistenceQuiescent ==
    ~EnablePersistence \/
        /\ ~pers.saving
        /\ pers.timer = 0
        /\ pers.cleanup_bag = {}
        /\ pers.live_timers = {}
        /\ (session_stopped \/ (~pers.dirty /\ ~pers.dirty_during_save))

ConnectionQuiescent ==
    ~EnableConnection \/
        /\ conn.op # "pending"
        /\ conn.handles = {}
        /\ conn.owner = 0
        /\ conn.cleanup_bag = {}
        /\ conn.live_handles = {}

ContinuationQuiescent ==
    ~EnableContinuation \/
        /\ cont.active_req = 0
        /\ cont.dispatch = "none"
        /\ cont.dispatch_handle = 0
        /\ ~cont.reconcile_staged
        /\ cont.cleanup_bag = {}
        /\ cont.live_handles = {}
        /\ (session_stopped \/ (cont.checkpoint = 0 /\ ContCheckpointDone /\ ~cont.reconcile_failed /\ ~cont.reconcile_staged))

JobLedgerQuiescent ==
    ~EnableJobLedger \/
        /\ job_running = {}
        /\ JobHasInflightNotice = {}
        /\ jobs.cleanup_bag = {}
        /\ jobs.live_monitors = {}
        /\ (session_stopped \/ JobHasPendingNotice = {})

ChildLedgerQuiescent ==
    ~EnableChildLedger \/
        /\ child.waiters = {}
        /\ \A c \in ChildSlots :
               /\ child.status[c] \notin {"queued", "running"}
               /\ child.inflight_notices[c] = 0
               /\ (session_stopped \/ child.pending_notices[c] = 0)
        /\ child.cleanup_bag = {}
        /\ child.live_resources = HeldChildResources

SubscriberQuiescent ==
    ~EnableSubscriberLifecycle \/
        /\ sub.reclaim_timer = 0
        /\ sub.cleanup_bag = {}
        /\ sub.live_resources = HeldSubResources

TurnExecutionQuiescent ==
    ~EnableTurnExecution \/
        /\ turn.phase \in {"idle", "stopped", "failure"}
        /\ turn.active_tools = 0
        /\ turn.interaction = "none"
        /\ ~turn.auto_approve
        /\ (session_stopped \/ turn.queue = <<>>)

AllQuiescent ==
    /\ ProviderQuiescent
    /\ PersistenceQuiescent
    /\ ConnectionQuiescent
    /\ ContinuationQuiescent
    /\ JobLedgerQuiescent
    /\ ChildLedgerQuiescent
    /\ SubscriberQuiescent
    /\ TurnExecutionQuiescent

Quiesce ==
    /\ IF AllQuiescent THEN TRUE ELSE FALSE
    /\ UNCHANGED vars

ClearLastEvent ==
    /\ last_event # NoEvent
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

RawNext ==
    \/ ProviderActions
    \/ PersistenceActions
    \/ ConnectionActions
    \/ ContinuationActions
    \/ JobLedgerActions
    \/ ChildLedgerActions
    \/ SubscriberActions
    \/ TurnExecutionActions
    \/ NewConversation
    \/ SessionStop
    \/ Quiesce

\* Any step that emits an observable last_event resets the observer to NoEvent on the next step so probes never duplicate downstream state trees.
Next ==
    IF last_event # NoEvent
    THEN ClearLastEvent
    ELSE RawNext

\* ---------------------------------------------------------------------------
\* Fairness & Specification (Internal Cleanup vs External Assumptions)
\* ---------------------------------------------------------------------------

ProviderHealthCheckDueValid ==
    /\ EnableProvider
    /\ ~session_stopped
    /\ prov.phase = "running"
    /\ prov.proc # 0
    /\ prov.health_timer # 0
    /\ prov.health_gen = prov.proc
    /\ ProviderHealthCheckDue(prov.health_timer, prov.health_gen)

ProviderProcessDownValid ==
    /\ EnableProvider
    /\ (prov.phase = "stopping" \/ ~prov.proc_alive)
    /\ prov.proc # 0
    /\ ProviderProcessDown(prov.proc)

ProviderRetryValid ==
    /\ EnableProvider
    /\ ~session_stopped
    /\ prov.phase = "stopped"
    /\ prov.failed
    /\ ProviderRetry

ProviderInstallRetryTimerValid ==
    /\ EnableProvider
    /\ ~session_stopped
    /\ prov.phase = "retrying"
    /\ prov.retry_timer = 0
    /\ ProviderInstallRetryTimer

ProviderRetryDueValid ==
    /\ EnableProvider
    /\ ~session_stopped
    /\ prov.phase = "retrying"
    /\ prov.retry_timer # 0
    /\ ProviderRetryDue(prov.retry_timer)

PersistScheduleValid ==
    /\ EnablePersistence
    /\ ~session_stopped
    /\ pers.enabled
    /\ pers.dirty
    /\ pers.timer = 0
    /\ ~pers.saving
    /\ PersistScheduled

PersistSaveDueValid ==
    /\ EnablePersistence
    /\ ~session_stopped
    /\ pers.enabled
    /\ pers.dirty
    /\ pers.timer # 0
    /\ ~pers.saving
    /\ PersistSaveDue(pers.timer)

PersistReloadRecoveryValid ==
    /\ EnablePersistence
    /\ pers.enabled
    /\ ~session_stopped
    /\ EnableContinuation
    /\ cont.reconcile_failed
    /\ PersistRestored

ConnRegisterWorkerValid ==
    /\ EnableConnection
    /\ ~session_stopped
    /\ conn.op = "pending"
    /\ conn.op_target = conn.current_target
    /\ conn.op_epoch = conn.epoch
    /\ conn.owner # 0
    /\ (~EnableSubscriberLifecycle \/ sub.role[conn.owner] = "driver")
    /\ conn.worker = 0
    /\ ConnRegisterWorker(conn.current_target, conn.op_ref, conn.owner)

ConnResolvePending ==
    /\ EnableConnection
    /\ conn.op = "pending"
    /\ ( \/ (conn.op_target = conn.current_target /\ conn.op_epoch = conn.epoch /\ conn.worker # 0 /\ ConnCommitted(conn.op_ref, conn.worker, conn.op_method, TRUE))
         \/ ConnFailed(conn.op_ref)
         \/ ConnCancel(conn.op_ref) )

ContAssessDispatchValid ==
    /\ EnableContinuation
    /\ cont.active_req # 0
    /\ cont.dispatch = "assessing"
    /\ cont.dispatch_handle # 0
    /\ \E out \in {"admitted", "refused"} : ContAssessDispatch(cont.dispatch_handle, out)

ContAdmitValid ==
    /\ EnableContinuation
    /\ cont.active_req # 0
    /\ cont.checkpoint # 0
    /\ \E call \in 1..cont.call_count :
           /\ cont.calls[call].status = "pending"
           /\ (~EnableTurnExecution \/ cont.calls[call].approval \in {"ready", "approved"})
           /\ ContAdmitToolEffect(cont.active_req, cont.checkpoint, call)

TurnRequestApprovalValid ==
    /\ EnableTurnExecution
    /\ EnableContinuation
    /\ MaxTurnTools > 0
    /\ ~session_stopped
    /\ turn.phase \in {"thinking", "tool_execution"}
    /\ turn.interaction = "none"
    /\ cont.checkpoint # 0
    /\ \E call \in 1..cont.call_count : cont.calls[call].status = "pending" /\ cont.calls[call].approval = "required"
    /\ \E allow_auto \in BOOLEAN : TurnRequestToolApproval(allow_auto)

ContCompleteToolValid ==
    /\ EnableContinuation
    /\ cont.active_req # 0
    /\ cont.checkpoint # 0
    /\ \E call \in 1..cont.call_count :
           /\ cont.calls[call].status = "admitted"
           /\ (~EnableTurnExecution \/ turn.interaction # "pending" \/ turn.interaction_call # call)
           /\ ContCompleteToolEffect(cont.active_req, cont.checkpoint, call, call)

ContReconcileCommitValid ==
    /\ EnableContinuation
    /\ ~session_stopped
    /\ cont.active_req = 0
    /\ cont.checkpoint # 0
    /\ (cont.reconcile_staged \/ ContCheckpointDone)
    /\ ~cont.reconcile_failed
    /\ ContReconcileCommit(TRUE)

ContReloadRetainedValid ==
    /\ EnableContinuation
    /\ ~(EnablePersistence /\ pers.enabled)
    /\ ~session_stopped
    /\ cont.reconcile_failed
    /\ ContReloadRetained

JobSettleValid ==
    /\ EnableJobLedger
    /\ \E j \in JobSlots : jobs.status[j] = "running" /\ JobSettle(jobs.id[j], jobs.epoch[j])

JobDeliverNoticeValid ==
    /\ EnableJobLedger
    /\ ~session_stopped
    /\ JobHasPendingNotice # {}
    /\ (~EnableTurnExecution => (~EnableContinuation \/ (cont.active_req = 0 /\ cont.checkpoint = 0 /\ ~cont.reconcile_failed)))
    /\ (EnableTurnExecution => CanWakeTurn)
    /\ LET oldest == CHOOSE j \in JobHasPendingNotice : \A k \in JobHasPendingNotice : jobs.seq[j] <= jobs.seq[k]
       IN JobDeliverNotice(oldest, TRUE)

ChildFreeRunners ==
    {r \in child.active_runners : ~\E other \in ChildSlots : child.runner[other] = r}

ChildBindRunnerValid ==
    /\ EnableChildLedger
    /\ ~session_stopped
    /\ \E c \in ChildSlots, r \in ChildFreeRunners :
           child.status[c] = "queued" /\ child.runner[c] = 0 /\ ChildBindRunner(c, r)

ChildFailStartNoRunnerValid ==
    /\ EnableChildLedger
    /\ ~session_stopped
    /\ ChildFreeRunners = {}
    /\ \E c \in ChildSlots : child.status[c] = "queued" /\ child.runner[c] = 0 /\ ChildFailStart(c)

ChildStartReadyValid ==
    /\ EnableChildLedger
    /\ ~session_stopped
    /\ \E c \in ChildSlots : ChildStartReady(c)

ChildSettleValid ==
    /\ EnableChildLedger
    /\ \E c \in ChildSlots :
           child.status[c] = "running" /\ child.runner[c] \in child.active_runners
           /\ \E ok \in BOOLEAN : ChildSettle(c, ChildReport(c), ok)

ChildDeliverNoticeValid ==
    /\ EnableChildLedger
    /\ ~session_stopped
    /\ ChildHasPendingNotice
    /\ (~EnableTurnExecution => (~EnableContinuation \/ (cont.active_req = 0 /\ cont.checkpoint = 0 /\ ~cont.reconcile_failed)))
    /\ (EnableTurnExecution => CanWakeTurn)
    /\ \E c \in ChildSlots : child.pending_notices[c] > 0 /\ ChildDeliverNotice(c, TRUE)

SubReclaimDueValid ==
    /\ EnableSubscriberLifecycle
    /\ ~session_stopped
    /\ sub.reclaim_timer # 0
    /\ SubAttachments = {}
    /\ SubReservations = {}
    /\ TurnReclaimable
    /\ SubReclaimDue(sub.reclaim_timer)

SubRecoverDriverValid ==
    /\ EnableSubscriberLifecycle
    /\ EnableTurnExecution
    /\ ~session_stopped
    /\ turn.interaction = "pending"
    /\ IF IsQuestionInteraction(turn.interaction_kind) THEN ~HasQuestionOwner ELSE SubDrivers = {}
    /\ \E c \in Clients : SubRecoverQuestionDriver(c)

TurnResolveInteractionValid ==
    /\ EnableTurnExecution
    /\ turn.interaction = "pending"
    /\ (~IsQuestionInteraction(turn.interaction_kind) \/ turn.reply_alive)
    /\ \E c \in Clients : (~EnableSubscriberLifecycle \/ (IF IsQuestionInteraction(turn.interaction_kind) THEN IsQuestionOwner(c) ELSE sub.role[c] = "driver")) /\ TurnResolveInteraction(c, turn.interaction_kind, turn.interaction_id)

TurnReplyMonitorDownValid ==
    /\ EnableTurnExecution
    /\ turn.interaction = "pending"
    /\ IsQuestionInteraction(turn.interaction_kind)
    /\ ~turn.reply_alive
    /\ TurnReplyMonitorDown(turn.interaction_id)

TurnBeginCompletionValid ==
    /\ EnableTurnExecution
    /\ turn.phase \in {"thinking", "tool_execution"}
    /\ turn.active_tools = 0
    /\ turn.interaction = "none"
    /\ (~EnableContinuation \/ (cont.dispatch \in {"none", "admitted"} /\ ContCheckpointDone))
    /\ TurnBeginCompletion

TurnDrainQueuedValid ==
    /\ EnableTurnExecution
    /\ ~session_stopped
    /\ turn.phase \in {"idle", "stopped", "failure"}
    /\ Len(turn.queue) > 0
    /\ (~EnableContinuation \/ (cont.active_req = 0 /\ cont.checkpoint = 0 /\ ~cont.reconcile_failed))
    /\ TurnDrainQueued

InternalCleanup ==
    \/ (EnableProvider /\
          ( \/ ProviderHealthCheckDueValid
            \/ ProviderRetryValid
            \/ ProviderInstallRetryTimerValid
            \/ ProviderRetryDueValid
            \/ ProviderDrainCleanup ))
    \/ (EnablePersistence /\
          ( \/ PersistScheduleValid
            \/ PersistSaveDueValid
            \/ PersistDrainCleanup ))
    \/ (EnableConnection /\ ConnDrainCleanup)
    \/ (EnableContinuation /\
          ( \/ ContCompleteRequest
            \/ ContFinishRefused
            \/ ContReconcileSettle
            \/ ContDrainCleanup ))
    \/ (EnableJobLedger /\
          ( \/ JobDeliverNoticeValid
            \/ JobDrainCleanup ))
    \/ (EnableChildLedger /\
          ( \/ ChildStartReadyValid
            \/ ChildDeliverNoticeValid
            \/ ChildDrainCleanup ))
    \/ (EnableSubscriberLifecycle /\
          ( \/ SubReclaimDueValid
            \/ SubDrainCleanup ))
    \/ (EnableTurnExecution /\
          ( \/ TurnStreamStart
            \/ TurnRequestApprovalValid
            \/ TurnReplyMonitorDownValid
            \/ TurnToolCompleted
            \/ TurnBeginCompletionValid
            \/ TurnFinishCompletion
            \/ TurnDrainQueuedValid ))

ExternalAssumptions ==
    \/ (EnableProvider /\
          ( \/ ProviderAttach
            \/ ProviderProcessDownValid ))
    \/ (EnablePersistence /\
          ( \/ PersistSaved
            \/ PersistReloadRecoveryValid ))
    \/ (EnableConnection /\
          ( \/ ConnRegisterWorkerValid
            \/ ConnResolvePending ))
    \/ (EnableContinuation /\
          ( \/ ContAssessDispatchValid
            \/ ContAdmitValid
            \/ ContCompleteToolValid
            \/ ContReconcileCommitValid
            \/ ContReloadRetainedValid ))
    \/ (EnableJobLedger /\ JobSettleValid)
    \/ (EnableChildLedger /\
          ( \/ ChildBindRunnerValid
            \/ ChildFailStartNoRunnerValid
            \/ ChildSettleValid ))
    \/ (EnableSubscriberLifecycle /\ SubRecoverDriverValid)
    \/ (EnableTurnExecution /\
          ( \/ TurnDispatchResolve("admitted")
            \/ TurnResolveInteractionValid ))

Fairness ==
    /\ WF_vars(ClearLastEvent)
    /\ SF_vars(InternalCleanup)
    /\ SF_vars(ExternalAssumptions)

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---------------------------------------------------------------------------
\* Invariants & Temporal Properties
\* ---------------------------------------------------------------------------

TypeOK ==
    /\ (EnableProvider =>
          /\ prov.phase \in {"stopped", "starting", "running", "stopping", "retrying", "terminal_failure"}
          /\ prov.lease \in Nat
          /\ prov.proc \in Nat
          /\ prov.proc_alive \in BOOLEAN
          /\ prov.monitor \in Nat
          /\ prov.health_timer \in Nat
          /\ prov.health_gen \in Nat
          /\ prov.retry_timer \in Nat
          /\ prov.retired_gen \in Nat
          /\ prov.retired_health_timer \in Nat
          /\ prov.retired_retry_timer \in Nat
          /\ prov.stopping_reason \in {"none", "stop", "failure"}
          /\ prov.failed \in BOOLEAN
          /\ prov.retry_attempts \in 0..MaxRetryAttempts
          /\ prov.next_res \in (Nat \ {0})
          /\ prov.cleanup_bag \subseteq prov.live_resources)
    /\ (EnablePersistence =>
          /\ pers.enabled \in BOOLEAN
          /\ pers.dirty \in BOOLEAN
          /\ pers.dirty_during_save \in BOOLEAN
          /\ pers.timer \in Nat
          /\ pers.retired_timer \in Nat
          /\ pers.saving \in BOOLEAN
          /\ pers.next_timer \in (Nat \ {0})
          /\ pers.cleanup_bag \subseteq pers.live_timers
          /\ pers.restores \in 0..MaxPersistRestores)
    /\ (EnableConnection =>
          /\ conn.op \in {"none", "pending", "cancelled", "committed", "failed"}
          /\ conn.op_ref \in Nat
          /\ conn.op_target \in (Targets \cup {0})
          /\ conn.op_epoch \in Nat
          /\ conn.op_method \in (ConnMethods \cup {"none"})
          /\ conn.retired_ref \in Nat
          /\ conn.retired_worker \in Nat
          /\ conn.retired_owner \in (Clients \cup {0})
          /\ conn.current_target \in Targets
          /\ conn.epoch \in Nat
          /\ conn.admission \in Nat
          /\ conn.worker \in Nat
          /\ conn.owner \in (Clients \cup {0})
          /\ conn.handles \subseteq conn.live_handles
          /\ conn.cleanup_bag \subseteq conn.live_handles
          /\ conn.next_ref \in (Nat \ {0})
          /\ conn.next_handle \in (Nat \ {0})
          /\ conn.ops \in 0..MaxConnOps)
    /\ (EnableContinuation =>
          /\ cont.active_req \in Nat
          /\ cont.retired_req \in Nat
          /\ cont.checkpoint \in Nat
          /\ cont.call_count \in 0..MaxContCalls
          /\ \A k \in ContCalls :
                 /\ cont.calls[k].status \in {"none", "pending", "admitted", "completed"}
                 /\ cont.calls[k].approval \in {"none", "ready", "required", "approved"}
                 /\ cont.calls[k].was_admitted \in BOOLEAN
                 /\ cont.calls[k].completed_by \in {"none", "effect", "cancelled", "stopped", "reconciled"}
          /\ cont.dispatch \in {"none", "assessing", "admitted", "refused"}
          /\ cont.dispatch_handle \in Nat
          /\ cont.retired_attempt \in Nat
          /\ cont.next_handle \in (Nat \ {0})
          /\ cont.reconcile_staged \in BOOLEAN
          /\ cont.reconcile_failed \in BOOLEAN
          /\ cont.reconcile_failures \in 0..MaxPersistFailures
          /\ cont.saved.checkpoint \in Nat
          /\ cont.saved.call_count \in 0..MaxContCalls
          /\ cont.saved.transcript_id \in Nat
          /\ cont.saved.has_boundaries \in BOOLEAN
          /\ cont.cleanup_bag \subseteq cont.live_handles
          /\ cont.transcript_id \in Nat
          /\ cont.has_boundaries \in BOOLEAN
          /\ cont.branch_gen \in Nat)
    /\ (EnableJobLedger =>
          /\ \A j \in JobSlots :
                 /\ jobs.id[j] \in Nat
                 /\ jobs.status[j] \in {"absent", "running", "settled", "interrupted"}
                 /\ jobs.services[j] \in (JobServices \cup {"none"})
                 /\ jobs.mode[j] \in {"none", "foreground", "background"}
                 /\ jobs.readiness[j] \in {"none", "waiting", "ready", "timed_out"}
                 /\ jobs.seq[j] \in Nat
                 /\ jobs.notice[j] \in {"none", "pending", "inflight", "delivered"}
                 /\ jobs.epoch[j] \in Nat
                 /\ jobs.admissions[j] \in Nat
          /\ jobs.retired_id \in Nat
          /\ jobs.cleanup_bag \subseteq jobs.live_monitors
          /\ jobs.cur_epoch \in 1..MaxJobEpochs)
    /\ (EnableChildLedger =>
          /\ \A c \in ChildSlots :
                 /\ child.status[c] \in {"absent", "queued", "running", "ended_ok", "ended_failed"}
                 /\ child.seq[c] \in Nat
                 /\ child.runner[c] \in (Runners \cup {0})
                 /\ child.session[c] \in BOOLEAN
                 /\ child.pending_notices[c] \in Nat
                 /\ child.inflight_notices[c] \in Nat
                 /\ child.monitors[c] \in Nat
          /\ child.waiters \subseteq [tok : child.live_resources, ids : (SUBSET ChildSlots \ {{}})]
          /\ child.retired_wait_timer \in Nat
          /\ \A c \in ChildSlots : child.replaced_reports[c] \in
                 [sender : 0..(child.next_res - 1), seq : 0..(MaxChildAdmits + MaxChildFollowUps)]
          /\ child.cleanup_bag \subseteq child.live_resources
          /\ child.next_res \in (Nat \ {0})
          /\ child.active_runners \subseteq Runners
          /\ child.wait_ops \in 0..MaxChildWaiters)
    /\ (EnableSubscriberLifecycle =>
          /\ \A c \in Clients :
                 /\ sub.role[c] \in {"none", "editor_reserved", "observer", "driver"}
                 /\ sub.support_questions[c] \in BOOLEAN
                 /\ sub.monitors[c] \in Nat
          /\ sub.reclaim_timer \in Nat
          /\ sub.retired_reclaim_timer \in Nat
          /\ sub.next_res \in (Nat \ {0})
          /\ sub.cleanup_bag \subseteq sub.live_resources
          /\ sub.attaches \in 0..MaxSubAttaches
          /\ sub.ops \in 0..MaxSubOps)
    /\ (EnableTurnExecution =>
          /\ turn.phase \in {"idle", "admitting", "starting", "thinking", "tool_execution", "completing", "stopped", "failure"}
          /\ turn.active_tools \in 0..MaxTurnTools
          /\ turn.interaction \in {"none", "pending"}
          /\ turn.interaction_kind \in (TurnInteractionKinds \cup {"none"})
          /\ turn.interaction_id \in Nat
          /\ turn.interaction_call \in Nat
          /\ turn.next_interaction_id \in (Nat \ {0})
          /\ turn.provider_ended \in BOOLEAN
          /\ turn.reply_alive \in BOOLEAN
          /\ turn.auto_approve \in BOOLEAN
          /\ Len(turn.queue) <= MaxQueuedMsgs
          /\ \A i \in 1..Len(turn.queue) : turn.queue[i].id \in (Nat \ {0}) /\ turn.queue[i].rev \in (Nat \ {0})
          /\ Len(turn.saved_queue) <= MaxQueuedMsgs
          /\ \A i \in 1..Len(turn.saved_queue) : turn.saved_queue[i].id \in (Nat \ {0}) /\ turn.saved_queue[i].rev \in (Nat \ {0})
          /\ turn.next_q_id \in (Nat \ {0})
          /\ turn.starts \in 0..MaxTurnStarts
          /\ turn.ops \in 0..MaxTurnOps)
    /\ session_stopped \in BOOLEAN
    /\ session_stops \in 0..MaxSessionStops
    /\ last_event.res \in {"ok", "stale", "rejected", "disabled", "ignored", "not_dirty",
                           "saving", "already_scheduled", "not_saving", "not_driver",
                           "not_pending", "worker_already_registered", "stale_target",
                           "already_committed", "cancelled", "credential_store_failed", "superseded",
                           "effect_not_admitted", "rejected_active", "rejected_empty",
                           "rejected_checkpoint", "rejected_non_monotonic",
                           "error_service_already_running", "error_max_running",
                           "error_capacity_pending_notices", "out_of_order", "immediate_ended",
                           "double_reservation_rejected", "already_attached_rejected",
                           "stale_reservation", "already_reserved", "not_attached",
                           "already_driver", "driver_conflict", "already_attached",
                           "rejected_subscribers", "rejected_turn_active",
                           "blocked_interaction_pending", "rejected_phase", "rejected_continuation",
                           "rejected_active_tools", "rejected_pending_interaction",
                           "rejected_active_checkpoint", "blocked_active_phase", "empty",
                           "session_stopped", "effect_reconciliation_required", "rejected_busy",
                           "auto_approved", "no_question_owner", "not_question_owner", "pending", "blocked_continuation",
                           "already_installed", "invalid_ref", "stale_gen", "unauthorized_writer",
                           "method_mismatch", "stale_attempt", "call_mismatch", "persist_failed",
                           "handoff_refused", "inflight", "wake_blocked", "stale_report",
                           "rejected_capacity_pending_notices", "wrong_kind", "requires_active_turn",
                           "not_found", "stale_revision", "blocked_checkpoint", "refused_before_admission",
                           "not_connection_actor", "interaction_pending", "approval_pending", "process_dead", "turn_ended"}
    /\ (last_event.op = "turn_resolve_interaction" =>
          last_event \in [op : {"turn_resolve_interaction"}, caller : Clients, kind : TurnInteractionKinds, target : Nat, notified : BOOLEAN, res : {"ok", "not_question_owner", "not_driver", "wrong_kind", "stale_target", "process_dead"}])
    /\ (last_event.op = "turn_complete_retiring_interaction" =>
          last_event \in [op : {"turn_complete_retiring_interaction"}, notified : BOOLEAN, res : {"ok"}])
    /\ (last_event.op = "turn_retire_provider_question" =>
          last_event \in [op : {"turn_retire_provider_question"}, target : Nat, notified : BOOLEAN, res : {"ok"}])
    /\ (last_event.op = "turn_reply_die" =>
          last_event \in [op : {"turn_reply_die"}, mon : Nat, res : {"ok"}])
    /\ (last_event.op = "turn_reply_down" =>
          last_event \in [op : {"turn_reply_down"}, mon : Nat, target : Nat, notified : BOOLEAN, res : {"ok", "stale"}])
    /\ (last_event.op \in {"turn_stop", "turn_fail", "session_stop"} =>
          last_event \in [op : {"turn_stop", "turn_fail", "session_stop"}, notified : BOOLEAN, res : {"ok"}])

\* --- 1. Provider Lifecycle & Resource Conservation ---

NoLeaseWhenDetached ==
    EnableProvider =>
        /\ (prov.phase \in {"stopped", "retrying", "terminal_failure"} => (prov.lease = 0 /\ prov.proc = 0 /\ ~prov.proc_alive /\ prov.monitor = 0))
        /\ (prov.phase = "running" => prov.proc # 0)

TimerPhaseExclusivity ==
    EnableProvider =>
        /\ (prov.health_timer # 0 => (prov.phase = "running" /\ prov.proc # 0 /\ prov.health_gen = prov.proc))
        /\ (prov.retry_timer # 0 => prov.phase = "retrying")

NoLeakedProviderResources ==
    EnableProvider =>
        /\ prov.live_resources = (HeldProviderResources \cup prov.cleanup_bag)
        /\ (HeldProviderResources \cap prov.cleanup_bag = {})

RetryStateImpliesPriorFailure ==
    EnableProvider => ((prov.retry_attempts > 0 \/ prov.phase \in {"retrying", "terminal_failure"}) => prov.failed)

RetryRequiresPriorFailure ==
    [][ EnableProvider =>
          /\ ((prov.phase = "stopped" /\ prov'.phase \in {"retrying", "terminal_failure"}) => prov.failed)
          /\ ((last_event'.op = "prov_retry" /\ (session_stopped \/ prov.phase # "stopped" \/ ~prov.failed))
              => (last_event'.res = "rejected" /\ prov' = prov))
          /\ ((last_event'.op \in {"prov_install_lease", "prov_install_health_timer", "prov_install_retry_timer"} /\ last_event'.res # "ok")
              => prov' = prov) ]_vars

LeaseReleasedOnlyAfterDown ==
    [][ EnableProvider =>
          /\ ((prov.lease # 0 /\ prov'.lease = 0 /\ prov.proc # 0)
              => (last_event'.op = "prov_process_down" /\ last_event'.res = "ok" /\ last_event'.gen = prov.proc /\ prov'.proc = 0))
          /\ ((last_event'.op = "prov_process_down" /\ last_event'.res # "ok")
              => prov' = prov) ]_vars

HealthReplyFenced ==
    [][ EnableProvider =>
          /\ ((last_event'.op = "prov_health_due" /\ last_event'.res = "ok")
              => (~session_stopped /\ prov.phase = "running" /\ prov.proc # 0 /\ prov.proc_alive /\ prov.health_timer # 0
                  /\ last_event'.tok = prov.health_timer /\ last_event'.gen = prov.proc /\ last_event'.gen = prov.health_gen))
          /\ ((last_event'.op = "prov_health_due" /\ last_event'.res = "process_dead")
              => (~session_stopped /\ prov.phase = "running" /\ prov.proc # 0 /\ ~prov.proc_alive /\ prov.health_timer # 0
                  /\ last_event'.tok = prov.health_timer /\ last_event'.gen = prov.proc /\ last_event'.gen = prov.health_gen
                  /\ prov'.failed = prov.failed /\ prov'.retry_attempts = prov.retry_attempts /\ prov'.health_timer = 0 /\ prov'.health_gen = 0 /\ prov'.lease = prov.lease))
          /\ ((last_event'.op = "prov_reset_retry" /\ last_event'.res = "ok")
              => (~session_stopped /\ prov.phase = "running" /\ prov.proc # 0 /\ prov.proc_alive /\ last_event'.gen = prov.proc))
          /\ ((last_event'.op = "prov_reset_retry" /\ last_event'.res # "ok")
              => prov' = prov) ]_vars

StaleProviderTimerInert ==
    [][ EnableProvider =>
          /\ ((last_event'.op = "prov_health_due" /\ last_event'.res = "stale") => prov' = prov)
          /\ ((last_event'.op = "prov_health_due" /\ last_event'.res = "ok")
              => (~session_stopped /\ prov.phase = "running" /\ prov.proc_alive /\ prov.health_timer # 0 /\ last_event'.tok = prov.health_timer))
          /\ ((last_event'.op = "prov_retry_due" /\ last_event'.res = "stale") => prov' = prov)
          /\ ((last_event'.op = "prov_retry_due" /\ last_event'.res = "ok")
              => (~session_stopped /\ prov.phase = "retrying" /\ prov.retry_timer # 0 /\ last_event'.tok = prov.retry_timer)) ]_vars

\* --- 2. Persistence Debounce & Dirty Bookkeeping ---

DisabledPersistenceInert ==
    EnablePersistence => (~pers.enabled => (pers.timer = 0 /\ ~pers.dirty /\ ~pers.dirty_during_save /\ ~pers.saving))

StoppedSessionNeverSchedulesTimer ==
    EnablePersistence => (session_stopped => pers.timer = 0)

SavingImpliesEnabledDirty ==
    EnablePersistence => (pers.saving => (pers.enabled /\ pers.dirty /\ pers.timer = 0))

NoLeakedPersistenceTimer ==
    EnablePersistence =>
        LET held == IF pers.timer = 0 THEN {} ELSE {pers.timer}
        IN /\ pers.live_timers = (held \cup pers.cleanup_bag)
           /\ (held \cap pers.cleanup_bag = {})

DisabledPersistenceActionInert ==
    [][ (EnablePersistence /\ ~pers.enabled)
        => /\ pers' = pers
           /\ (last_event'.op \in {"persist_changed", "persist_scheduled", "persist_save_due", "persist_failed", "persist_restored"}
               => last_event'.res = "disabled") ]_vars

SaveDueRequiresDirty ==
    [][ /\ (EnablePersistence /\ ~pers.saving /\ pers'.saving)
           => (pers.enabled /\ ~session_stopped /\ pers.dirty /\ pers.timer # 0 /\ pers'.timer = 0 /\ last_event'.op = "persist_save_due" /\ last_event'.res = "ok")
        /\ (EnablePersistence /\ last_event'.op = "persist_scheduled" /\ last_event'.res # "ok")
           => pers' = pers
        /\ (EnablePersistence /\ last_event'.op = "persist_save_due" /\ last_event'.res # "ok")
           => pers' = pers
        /\ (EnablePersistence /\ last_event'.op = "persist_failed" /\ last_event'.res # "ok")
           => pers' = pers ]_vars

NoLostDirtyDuringSave ==
    [][ (EnablePersistence /\ last_event'.op = "persist_saved" /\ pers.dirty_during_save)
        => pers'.dirty ]_vars

\* --- 3. Connection Setup Fencing & Subscriber Ownership ---

NoLeakedConnectionHandles ==
    EnableConnection =>
        /\ conn.live_handles = (conn.handles \cup conn.cleanup_bag)
        /\ (conn.handles \cap conn.cleanup_bag = {})
        /\ (conn.op # "pending" => (conn.handles = {} /\ conn.admission = 0 /\ conn.worker = 0 /\ conn.owner = 0))
        /\ (conn.op = "pending" =>
              /\ conn.admission # 0
              /\ conn.op_method \in ConnMethods
              /\ conn.handles = ({conn.admission} \cup (IF conn.worker = 0 THEN {} ELSE {conn.worker})))

WorkerBoundOnlyWhenPending ==
    EnableConnection => (conn.worker # 0 => conn.op = "pending")

ConnOwnerIsDriver ==
    (EnableConnection /\ EnableSubscriberLifecycle) =>
        (conn.op = "pending" => (conn.owner \in Clients /\ sub.role[conn.owner] = "driver"))

RegisterWorkerRequiresPending ==
    [][ EnableConnection =>
          /\ ((conn.worker = 0 /\ conn'.worker # 0)
              => (~session_stopped /\ conn.op = "pending" /\ conn'.op = "pending" /\ conn'.op_ref = conn.op_ref
                  /\ last_event'.op = "conn_register_worker" /\ last_event'.res = "ok"
                  /\ last_event'.target = conn.current_target /\ last_event'.ref = conn.op_ref /\ last_event'.owner = conn.owner))
          /\ ((last_event'.op = "conn_register_worker" /\ last_event'.res # "ok")
              => conn' = conn)
          /\ ((last_event'.op = "conn_register_worker" /\ session_stopped)
              => (last_event'.res = "session_stopped" /\ conn' = conn))
          /\ ((last_event'.op = "conn_register_worker" /\ ~session_stopped /\ ConnIsStaleTargetOrEpoch(last_event'.target))
              => (last_event'.res = "stale_target" /\ conn' = conn))
          /\ ((last_event'.op = "conn_register_worker" /\ ~session_stopped /\ ~ConnIsStaleTargetOrEpoch(last_event'.target) /\ ~(last_event'.ref > 0 /\ last_event'.ref < conn.next_ref))
              => (last_event'.res = "invalid_ref" /\ conn' = conn))
          /\ ((last_event'.op = "conn_register_worker" /\ ~session_stopped /\ ~ConnIsStaleTargetOrEpoch(last_event'.target) /\ (last_event'.ref > 0 /\ last_event'.ref < conn.next_ref) /\ (conn.op = "none" \/ last_event'.ref # conn.op_ref))
              => (last_event'.res = "superseded" /\ conn' = conn))
          /\ ((last_event'.op = "conn_register_worker" /\ ~session_stopped /\ ~ConnIsStaleTargetOrEpoch(last_event'.target) /\ (last_event'.ref > 0 /\ last_event'.ref < conn.next_ref) /\ conn.op \notin {"none", "pending"} /\ last_event'.ref = conn.op_ref)
              => (last_event'.res = "not_pending" /\ conn' = conn))
          /\ ((last_event'.op = "conn_register_worker" /\ ~session_stopped /\ ~ConnIsStaleTargetOrEpoch(last_event'.target) /\ conn.op = "pending" /\ last_event'.ref = conn.op_ref /\ (last_event'.owner = 0 \/ last_event'.owner # conn.owner \/ (EnableSubscriberLifecycle /\ sub.role[last_event'.owner] # "driver")))
              => (last_event'.res = "not_connection_actor" /\ conn' = conn))
          /\ ((last_event'.op = "conn_register_worker" /\ ~session_stopped /\ ~ConnIsStaleTargetOrEpoch(last_event'.target) /\ conn.op = "pending" /\ last_event'.ref = conn.op_ref /\ last_event'.owner # 0 /\ last_event'.owner = conn.owner /\ (~EnableSubscriberLifecycle \/ sub.role[last_event'.owner] = "driver") /\ conn.worker # 0)
              => (last_event'.res = "worker_already_registered" /\ conn' = conn)) ]_vars

ConnectionOpRefFenced ==
    [][ EnableConnection =>
          /\ (last_event'.op = "conn_authorize" =>
                LET stale == last_event'.stale
                    m == last_event'.match
                    vr == last_event'.valid_ref
                IN /\ conn' = conn
                   /\ (last_event'.res = "ok") <=> (~stale /\ vr /\ conn.op = "pending" /\ m /\ last_event'.cred)
                   /\ (last_event'.res = "stale_target") <=> stale
                   /\ (last_event'.res = "invalid_ref") <=> (~stale /\ ~vr)
                   /\ (last_event'.res = "superseded") <=> (~stale /\ vr /\ (conn.op = "none" \/ ~m))
                   /\ (last_event'.res = "already_committed") <=> (~stale /\ vr /\ conn.op = "committed" /\ m)
                   /\ (last_event'.res = "cancelled") <=> (~stale /\ vr /\ conn.op = "cancelled" /\ m)
                   /\ (last_event'.res = "credential_store_failed") <=> (~stale /\ vr /\ m /\ (conn.op = "failed" \/ (conn.op = "pending" /\ ~last_event'.cred))))
          /\ ((last_event'.op \in {"conn_cancel", "conn_fail"} /\ last_event'.res # "ok")
              => conn' = conn)
          /\ ((last_event'.op = "conn_commit" /\ last_event'.res \notin {"ok", "credential_store_failed"})
              => conn' = conn)
          /\ ((last_event'.op \in {"conn_cancel", "conn_commit", "conn_fail"} /\ ~last_event'.match)
              => (last_event'.res = "rejected" /\ conn' = conn))
          /\ ((last_event'.op = "conn_commit" /\ last_event'.match /\ ConnIsStaleTargetOrEpoch(conn.current_target))
              => (last_event'.res = "stale_target" /\ conn' = conn))
          /\ ((last_event'.op = "conn_commit" /\ last_event'.match /\ ~ConnIsStaleTargetOrEpoch(conn.current_target) /\ (conn.worker = 0 \/ last_event'.writer # conn.worker))
              => (last_event'.res = "unauthorized_writer" /\ conn' = conn))
          /\ ((last_event'.op = "conn_commit" /\ last_event'.match /\ ~ConnIsStaleTargetOrEpoch(conn.current_target) /\ conn.worker # 0 /\ last_event'.writer = conn.worker /\ last_event'.method # conn.op_method)
              => (last_event'.res = "method_mismatch" /\ conn' = conn))
          /\ ((last_event'.op = "conn_commit" /\ last_event'.match /\ ~ConnIsStaleTargetOrEpoch(conn.current_target) /\ conn.worker # 0 /\ last_event'.writer = conn.worker /\ last_event'.method = conn.op_method /\ ~last_event'.store_ok)
              => (last_event'.res = "credential_store_failed"
                  /\ conn'.op = "failed"
                  /\ conn'.op_ref = conn.op_ref
                  /\ conn'.op_target = conn.op_target
                  /\ conn'.handles = {}
                  /\ conn'.admission = 0
                  /\ conn'.worker = 0
                  /\ conn'.owner = 0
                  /\ conn.handles \subseteq conn'.cleanup_bag))
          /\ ((last_event'.op \in {"conn_cancel", "conn_commit", "conn_fail"} /\ last_event'.res = "ok")
              => (conn.op = "pending" /\ last_event'.match))
          /\ ((conn.op = "pending" /\ conn'.op = "committed")
              => (conn'.op_ref = conn.op_ref /\ conn.op_target = conn.current_target
                  /\ conn.op_epoch = conn.epoch /\ conn.worker # 0
                  /\ last_event'.op = "conn_commit" /\ last_event'.res = "ok"
                  /\ last_event'.writer = conn.worker /\ last_event'.method = conn.op_method /\ last_event'.store_ok)) ]_vars

\* --- 4. Continuation Tool-Effect Admission & Branch Safety ---

NoLeakedContinuationHandles ==
    EnableContinuation =>
        /\ cont.live_handles = (HeldContinuationHandles \cup cont.cleanup_bag)
        /\ (HeldContinuationHandles \cap cont.cleanup_bag = {})
        /\ (cont.dispatch_handle # 0 => cont.dispatch \in {"assessing", "admitted"})
        /\ (cont.reconcile_staged => (cont.checkpoint # 0 /\ cont.active_req = 0 /\ ~cont.reconcile_failed))
        /\ (cont.reconcile_failed => (cont.checkpoint # 0 /\ ~cont.reconcile_staged))

DispatchAttemptFenced ==
    [][ EnableContinuation =>
          /\ ((last_event'.op = "cont_assess_dispatch" /\ last_event'.res = "stale_attempt")
              => UNCHANGED <<cont, turn, jobs, child>>)
          /\ ((last_event'.op = "cont_assess_dispatch" /\ last_event'.res = "ok")
              => (cont.active_req # 0 /\ cont.dispatch = "assessing" /\ cont.dispatch_handle # 0 /\ last_event'.att = cont.dispatch_handle)) ]_vars

NewConversationFencesAdmission ==
    [][ last_event'.op = "new_conversation" =>
          /\ cont'.active_req = 0 /\ cont'.dispatch = "none" /\ cont'.dispatch_handle = 0
          /\ cont'.next_handle = cont.next_handle
          /\ (cont.dispatch_handle # 0 =>
                 /\ cont'.retired_attempt = cont.dispatch_handle
                 /\ cont.dispatch_handle \in cont'.cleanup_bag)
          /\ (EnableTurnExecution => turn'.phase = "idle") ]_vars

ReconciliationWriteSafety ==
    [][ EnableContinuation =>
          /\ ((~cont.reconcile_staged /\ cont'.reconcile_staged)
              => (cont'.calls = cont.calls /\ cont'.saved = cont.saved))
          /\ ((last_event'.op = "cont_reconcile_commit" /\ ~last_event'.write_ok)
              => (last_event'.res = "persist_failed" /\ cont'.checkpoint = cont.checkpoint /\ cont'.checkpoint # 0 /\ cont'.call_count = cont.call_count /\ cont'.calls = cont.calls /\ cont'.saved = cont.saved /\ cont'.reconcile_failed /\ ~cont'.reconcile_staged /\ (~(EnablePersistence /\ pers.enabled) \/ pers'.dirty)))
          /\ ((last_event'.op = "cont_reconcile_commit" /\ last_event'.res = "ok")
              => (last_event'.write_ok /\ cont.active_req = 0 /\ cont.checkpoint # 0 /\ (cont.reconcile_staged \/ ContCheckpointDone) /\ ~cont.reconcile_failed /\ cont'.checkpoint = 0 /\ cont'.saved.checkpoint = 0 /\ cont'.saved.transcript_id = cont'.transcript_id /\ cont'.saved.has_boundaries = cont'.has_boundaries /\ ~cont'.reconcile_staged))
          /\ ((last_event'.op \in {"persist_restored", "cont_reload_retained"} /\ last_event'.res = "ok" /\ cont.reconcile_failed)
              => (cont'.checkpoint = cont.saved.checkpoint /\ cont'.call_count = cont.saved.call_count /\ cont'.calls = cont.saved.calls /\ ~cont'.reconcile_failed /\ ~cont'.reconcile_staged))
          /\ ((last_event'.op \in {"cont_begin_request", "turn_begin"} /\ ~session_stopped /\ cont.active_req = 0 /\ (cont.checkpoint # 0 \/ cont.reconcile_failed) /\ (~EnableTurnExecution \/ turn.phase \in {"idle", "stopped", "failure"}))
              => (last_event'.res = "effect_reconciliation_required" /\ cont' = cont)) ]_vars

ToolCompletionRequiresAdmission ==
    EnableContinuation =>
        (cont.checkpoint # 0 =>
            \A k \in 1..cont.call_count : (cont.calls[k].completed_by = "effect" => cont.calls[k].was_admitted))

ToolCompletionActionRequiresAdmission ==
    [][ EnableContinuation =>
          /\ \A k \in 1..cont.call_count :
                 ((cont.calls[k].status = "pending" /\ cont'.calls[k].status = "completed")
                  => (cont'.calls[k].completed_by \in {"cancelled", "reconciled"}))
          /\ ((last_event'.op = "cont_complete_tool" /\ last_event'.res # "ok")
              => cont' = cont)
          /\ ((last_event'.op = "cont_complete_tool" /\ last_event'.res = "call_mismatch")
              => last_event'.payload_call # last_event'.call)
          /\ ((last_event'.op = "cont_complete_tool" /\ last_event'.res = "effect_not_admitted")
              => (last_event'.call = last_event'.payload_call /\ cont.calls[last_event'.call].status = "pending"))
          /\ ((last_event'.op = "cont_complete_tool" /\ last_event'.res = "ok")
              => (cont.active_req # 0 /\ cont.checkpoint # 0 /\ last_event'.req = cont.active_req
                  /\ last_event'.cp = cont.checkpoint /\ last_event'.call = last_event'.payload_call
                  /\ last_event'.call <= cont.call_count
                  /\ cont.calls[last_event'.call].status = "admitted" /\ cont.calls[last_event'.call].was_admitted)) ]_vars

StopWaitingToolFenced ==
    [][ EnableContinuation =>
          /\ \A k \in 1..cont.call_count :
                 ((cont.calls[k].completed_by # "stopped" /\ cont'.calls[k].completed_by = "stopped")
                  => (cont.active_req # 0 /\ cont.checkpoint # 0 /\ cont.calls[k].status = "admitted"
                      /\ last_event'.op = "cont_stop_waiting" /\ last_event'.res = "ok" /\ last_event'.call = k))
          /\ ((last_event'.op = "cont_stop_waiting" /\ last_event'.res # "ok")
              => cont' = cont)
          /\ ((last_event'.op = "cont_stop_waiting" /\ last_event'.res = "ok")
              => (cont.active_req # 0 /\ cont.checkpoint # 0 /\ last_event'.call <= cont.call_count
                  /\ cont.calls[last_event'.call].status = "admitted"
                  /\ last_event'.req = cont.active_req /\ last_event'.cp = cont.checkpoint)) ]_vars

BranchBlockedWhileTurnOrCheckpointActive ==
    [][ EnableContinuation =>
          /\ ((cont.active_req # 0 \/ cont.checkpoint # 0 \/ cont.reconcile_failed) => (cont'.branch_gen = cont.branch_gen))
          /\ ((last_event'.op = "cont_branch" /\ (cont.active_req # 0 \/ cont.checkpoint # 0 \/ cont.reconcile_failed \/ session_stopped))
              => (last_event'.res = "rejected" /\ cont' = cont)) ]_vars

ReplaceMessagesSafety ==
    [][ EnableContinuation =>
          /\ ((last_event'.op = "cont_replace_messages" /\ last_event'.res # "ok")
              => ( (session_stopped \/ cont.active_req # 0 \/ cont.checkpoint # 0 \/ cont.dispatch # "none" \/ cont.reconcile_failed
                    \/ (EnableTurnExecution /\ turn.phase \notin {"idle", "stopped", "failure"}))
                   /\ cont' = cont ))
          /\ ((last_event'.op = "cont_replace_messages" /\ last_event'.res = "ok")
              => ( ~session_stopped /\ cont.active_req = 0 /\ cont.checkpoint = 0 /\ cont.dispatch = "none" /\ ~cont.reconcile_failed
                   /\ (~EnableTurnExecution \/ turn.phase \in {"idle", "stopped", "failure"})
                   /\ (last_event'.non_empty => cont'.has_boundaries = cont.has_boundaries)
                   /\ (~last_event'.non_empty => ~cont'.has_boundaries) ))
          /\ ((cont.has_boundaries /\ ~cont'.has_boundaries)
              => ( \/ last_event'.op = "new_conversation"
                   \/ last_event'.op = "cont_replace_messages" /\ last_event'.res = "ok" /\ ~last_event'.non_empty )) ]_vars

MonotonicTranscriptId ==
    [][ EnableContinuation =>
          /\ (last_event'.op # "new_conversation" => cont'.transcript_id >= cont.transcript_id)
          /\ ((last_event'.op = "cont_complete_external" /\ ~session_stopped /\ (cont.checkpoint # 0 \/ cont.reconcile_failed))
              => (last_event'.res = "rejected_checkpoint" /\ cont' = cont /\ turn' = turn))
          /\ ((last_event'.op = "cont_complete_external" /\ ~session_stopped /\ cont.checkpoint = 0 /\ ~cont.reconcile_failed
               /\ (cont.active_req # 0 \/ cont.dispatch # "none" \/ (EnableTurnExecution /\ turn.phase \notin {"idle", "stopped", "failure"})))
              => (last_event'.res = "rejected_active" /\ cont' = cont /\ turn' = turn))
          /\ ((last_event'.op = "cont_complete_external" /\ last_event'.res # "ok")
              => (cont' = cont /\ turn' = turn))
          /\ ((last_event'.op = "cont_complete_external" /\ last_event'.res = "ok")
              => (~session_stopped /\ cont.active_req = 0 /\ cont.checkpoint = 0 /\ cont.dispatch = "none" /\ ~cont.reconcile_failed
                  /\ (~EnableTurnExecution \/ turn.phase \in {"idle", "stopped", "failure"})
                  /\ last_event'.tid > cont.transcript_id
                  /\ cont'.transcript_id = last_event'.tid /\ cont'.active_req = 0 /\ cont'.checkpoint = 0 /\ turn' = turn)) ]_vars

\* --- 5a. JobLedger ---

UniqueRunningService ==
    EnableJobLedger =>
        /\ Cardinality(job_running) <= MaxRunningJobs
        /\ \A j1, j2 \in job_running :
               (j1 # j2 /\ jobs.services[j1] # "none") => jobs.services[j1] # jobs.services[j2]

JobReadinessValid ==
    EnableJobLedger =>
        \A j \in JobSlots :
            /\ (jobs.status[j] = "absent" => (jobs.id[j] = 0 /\ jobs.readiness[j] = "none" /\ jobs.mode[j] = "none" /\ jobs.notice[j] = "none" /\ jobs.admissions[j] = 0))
            /\ (jobs.services[j] = "none" => jobs.readiness[j] = "none")
            /\ ((jobs.status[j] # "absent" /\ jobs.services[j] # "none") => jobs.mode[j] = "background")
            /\ (jobs.status[j] \in {"settled", "interrupted"} => jobs.readiness[j] # "waiting")
            /\ ((jobs.status[j] \in {"settled", "interrupted"} /\ jobs.services[j] = "none" /\ jobs.mode[j] = "foreground") => jobs.notice[j] = "none")

NoLeakedJobMonitors ==
    EnableJobLedger =>
        /\ jobs.live_monitors = (HeldJobMonitors \cup jobs.cleanup_bag)
        /\ (HeldJobMonitors \cap jobs.cleanup_bag = {})
        /\ \A j \in JobSlots : (jobs.admissions[j] # 0) <=> (jobs.status[j] = "running")

JobSeqWellOrdered ==
    EnableJobLedger =>
        \A j \in JobSlots :
            jobs.status[j] # "absent" =>
                /\ jobs.id[j] > 0
                /\ jobs.seq[j] > 0
                /\ jobs.seq[j] < jobs.next_seq
                /\ \A k \in JobSlots : (k # j /\ jobs.status[k] # "absent") => (jobs.seq[j] # jobs.seq[k] /\ jobs.id[j] # jobs.id[k])

JobReplyFenced ==
    [][ EnableJobLedger =>
          /\ ((last_event'.op \in {"job_readiness", "job_settle"} /\ last_event'.res # "ok")
              => jobs' = jobs)
          /\ ((last_event'.op = "job_settle" /\ last_event'.res # "ok"
               /\ \E s \in JobSlots : jobs.status[s] = "running" /\ jobs.id[s] = last_event'.jid /\ jobs.epoch[s] # last_event'.ep)
              => \A s \in JobSlots :
                    (jobs.status[s] = "running" /\ jobs.id[s] = last_event'.jid /\ jobs.epoch[s] # last_event'.ep)
                    => (jobs'.status[s] = "running" /\ jobs'.admissions[s] = jobs.admissions[s] /\ jobs'.admissions[s] # 0))
          /\ ((last_event'.op = "job_readiness" /\ last_event'.res = "ok")
              => \E s \in JobSlots :
                    /\ jobs.status[s] = "running"
                    /\ jobs.id[s] = last_event'.jid
                    /\ jobs.epoch[s] = last_event'.ep
                    /\ jobs.services[s] # "none"
                    /\ jobs.readiness[s] = "waiting"
                    /\ jobs'.readiness[s] \in {"ready", "timed_out"})
          /\ ((last_event'.op = "job_settle" /\ last_event'.res = "ok")
              => \E s \in JobSlots :
                    /\ jobs.status[s] = "running"
                    /\ jobs.id[s] = last_event'.jid
                    /\ jobs.epoch[s] = last_event'.ep) ]_vars

JobAdmitDuplicateRejected ==
    [][ (EnableJobLedger /\ last_event'.op = "job_admit" /\ last_event'.svc # "none"
         /\ \E j \in job_running : jobs.services[j] = last_event'.svc)
        => (last_event'.res = "error_service_already_running" /\ jobs' = jobs) ]_vars

JobDecodeRejectedInert ==
    [][ (EnableJobLedger /\ last_event'.op = "job_decode" /\ last_event'.res # "ok")
        => jobs' = jobs ]_vars

PendingNoticesPreservedOnEviction ==
    [][ EnableJobLedger =>
          \A j \in JobSlots :
              /\ ((jobs.status[j] \in {"settled", "interrupted"} /\ jobs.notice[j] = "pending")
                  => /\ jobs'.status[j] = jobs.status[j]
                     /\ jobs'.seq[j] = jobs.seq[j]
                     /\ ( \/ jobs'.notice[j] = "pending"
                          \/ (jobs'.notice[j] = "inflight" /\ last_event'.op = "job_deliver_notice" /\ last_event'.res = "inflight")
                          \/ (jobs'.notice[j] = "delivered" /\ ~EnableTurnExecution /\ last_event'.op = "job_deliver_notice" /\ last_event'.res = "ok" /\ last_event'.accept) ))
              /\ ((jobs.status[j] \in {"settled", "interrupted"} /\ jobs.notice[j] = "inflight")
                  => /\ jobs'.status[j] = jobs.status[j]
                     /\ jobs'.seq[j] = jobs.seq[j]
                     /\ ( \/ jobs'.notice[j] = "inflight"
                          \/ jobs'.notice[j] = "pending"
                          \/ (jobs'.notice[j] = "delivered" /\ last_event'.op \in {"cont_assess_dispatch", "turn_dispatch_resolve"} /\ last_event'.res = "ok" /\ last_event'.outcome = "admitted") ))
              /\ ((jobs.status[j] = "running" /\ (jobs.services[j] # "none" \/ jobs.mode[j] = "background") /\ jobs'.status[j] \in {"settled", "interrupted"})
                  => jobs'.notice[j] = "pending") ]_vars

JobNoticeFIFOOrder ==
    [][ EnableJobLedger =>
          /\ ((last_event'.op = "job_deliver_notice" /\ last_event'.res \in {"ok", "inflight"})
              => (\A j \in JobSlots :
                     (jobs.notice[j] = "pending" /\ jobs'.notice[j] \in {"inflight", "delivered"})
                     => \A k \in JobHasPendingNotice : jobs.seq[j] <= jobs.seq[k]))
          /\ ((last_event'.op = "job_deliver_notice" /\ last_event'.res \in {"out_of_order", "handoff_refused", "wake_blocked", "session_stopped"})
              => (jobs' = jobs /\ cont' = cont /\ turn' = turn))
          /\ ((last_event'.op = "job_deliver_notice" /\ last_event'.res = "out_of_order")
              => \E k \in JobHasPendingNotice : jobs.seq[k] < jobs.seq[last_event'.slot]) ]_vars

\* --- 5b. ChildLedger & Children ---

ChildSeqWellOrdered ==
    EnableChildLedger =>
        \A c \in ChildSlots :
            child.status[c] # "absent" =>
                /\ child.seq[c] > 0
                /\ child.seq[c] < child.next_seq
                /\ \A d \in ChildSlots :
                       (d # c /\ child.status[d] # "absent") => child.seq[c] # child.seq[d]

ChildRunnerBindingValid ==
    EnableChildLedger =>
        /\ \A c \in ChildSlots :
               /\ (child.status[c] = "absent" => (child.runner[c] = 0 /\ ~child.session[c]))
               /\ (child.runner[c] # 0 => child.runner[c] \in child.active_runners)
               /\ (child.status[c] = "running" => (child.runner[c] # 0 /\ child.runner[c] \in child.active_runners))
               /\ ((child.status[c] = "queued" /\ child.session[c]) => (child.runner[c] # 0 /\ child.runner[c] \in child.active_runners))
               /\ (child.session[c] => (child.runner[c] # 0 /\ child.status[c] \in {"queued", "running", "ended_ok"}))
        /\ \A c1, c2 \in ChildSlots :
               (c1 # c2 /\ child.runner[c1] # 0 /\ child.runner[c2] # 0) => child.runner[c1] # child.runner[c2]

ChildWaitersOnlyWhenActive ==
    EnableChildLedger =>
        \A w \in child.waiters : \E c \in w.ids : child.status[c] \in {"queued", "running"}

NoLeakedChildResources ==
    EnableChildLedger =>
        /\ child.live_resources = (HeldChildResources \cup child.cleanup_bag)
        /\ (HeldChildResources \cap child.cleanup_bag = {})
        /\ \A c \in ChildSlots : ((child.monitors[c] # 0) <=> (child.runner[c] # 0))
        /\ \A w1, w2 \in child.waiters : w1 # w2 => w1.tok # w2.tok

ChildFollowUpFairFIFO ==
    [][ EnableChildLedger =>
          \A c \in ChildSlots :
              /\ (child.status[c] \in {"ended_ok", "ended_failed"} /\ child'.status[c] = "queued")
                 => (child'.seq[c] > child.seq[c] /\ \A x \in ChildSlots : child.status[x] = "queued" => child'.seq[c] > child.seq[x])
              /\ (child.status[c] = "queued" /\ child'.status[c] = "running")
                 => (\A x \in ChildSlots : child.status[x] = "queued" => child.seq[c] <= child.seq[x]) ]_vars

ChildBindNeverEnded ==
    [][ EnableChildLedger =>
          /\ \A c \in ChildSlots :
                 (child'.runner[c] # child.runner[c] /\ child'.runner[c] # 0)
                 => (child.status[c] = "queued" /\ child.runner[c] = 0 /\ child'.runner[c] \in child.active_runners)
          /\ ((last_event'.op = "child_bind_runner" /\ last_event'.res # "ok")
              => child' = child)
          /\ ((last_event'.op = "child_fail_start" /\ last_event'.res # "ok")
              => child' = child) ]_vars

ChildWaiterTimeoutFenced ==
    [][ EnableChildLedger =>
          /\ (last_event'.op = "child_settle" =>
                 LET c == last_event'.slot
                     report == last_event'.report
                 IN IF child.status[c] = "running" /\ child.monitors[c] # 0
                       /\ report.sender = child.monitors[c] /\ report.seq = child.seq[c]
                    THEN /\ last_event'.res = "ok"
                         /\ child'.status[c] \in {"ended_ok", "ended_failed"}
                         /\ child'.pending_notices[c] = child.pending_notices[c] + 1
                    ELSE /\ last_event'.res = "stale_report"
                         /\ UNCHANGED <<child, cont, turn>>)
          /\ ((last_event'.op = "child_wait_timeout" /\ last_event'.res # "ok") => UNCHANGED <<child, cont, turn>>)
          /\ ((last_event'.op = "child_wait_timeout" /\ last_event'.res = "ok")
              => (~session_stopped /\ last_event'.tok # 0
                  /\ \E w \in child.waiters : w.tok = last_event'.tok /\ child'.waiters = child.waiters \ {w})) ]_vars

ChildSteerMissedFenced ==
    [][ last_event'.op = "child_steer_missed" =>
          LET c == last_event'.slot
          IN IF last_event'.sender = child.monitors[c]
             THEN /\ last_event'.res = "ok" /\ child'.status[c] = "queued"
             ELSE /\ last_event'.res = "stale_report"
                  /\ UNCHANGED <<child, cont, turn>> ]_vars

ConversationReplaced(event) ==
    event.res = "ok" /\ event.op \in {"new_conversation", "persist_restored"}

ChildReplacementRetiresOwnership ==
    [][ EnableChildLedger /\ last_event' # NoEvent =>
          IF ConversationReplaced(last_event')
          THEN /\ child_retained' = {}
               /\ ~ChildHasPendingNotice' /\ ~ChildHasInflightNotice'
               /\ child'.waiters = {}
               /\ HeldChildResources' = {}
               /\ HeldChildResources \subseteq child'.cleanup_bag
               /\ child'.next_seq = 1 /\ child'.next_res = child.next_res
               /\ last_event'.child_effects.halt_runners = BoundChildRunners
               /\ last_event'.child_effects.reply_replaced = HeldChildWaiterTimers
          ELSE (last_event'.op \in {"persist_restored", "cont_replace_messages"} => UNCHANGED child) ]_vars

StoppedSessionHasNoChildWork ==
    (EnableChildLedger /\ session_stopped) =>
        /\ ActiveChildSlots = {}
        /\ HeldChildResources = {}
        /\ \A c \in ChildSlots : ~child.session[c]

ChildNoticesNeverDropped ==
    [][ EnableChildLedger /\ ~ConversationReplaced(last_event') =>
          \A c \in ChildSlots :
              /\ (child'.pending_notices[c] < child.pending_notices[c]
                  => ( \/ (last_event'.op = "child_deliver_notice" /\ last_event'.res = "inflight" /\ child'.pending_notices[c] = child.pending_notices[c] - 1 /\ child'.inflight_notices[c] = child.inflight_notices[c] + 1)
                       \/ (last_event'.op = "child_deliver_notice" /\ last_event'.res = "ok" /\ last_event'.accept /\ ~EnableTurnExecution /\ child'.pending_notices[c] = child.pending_notices[c] - 1) ))
              /\ (child'.inflight_notices[c] < child.inflight_notices[c]
                  => ( \/ (child'.pending_notices[c] >= child.pending_notices[c] + child.inflight_notices[c] - child'.inflight_notices[c])
                       \/ (last_event'.op \in {"cont_assess_dispatch", "turn_dispatch_resolve"} /\ last_event'.res = "ok" /\ last_event'.outcome = "admitted") ))
              /\ ((last_event'.op = "child_cancel_queued" /\ child.status[c] = "queued" /\ child'.status[c] = "ended_failed")
                  => (child'.pending_notices[c] = child.pending_notices[c] + 1 /\ child'.inflight_notices[c] = child.inflight_notices[c])) ]_vars

\* --- 5c. SubscriberLifecycle ---

SingleDriverExclusivity ==
    EnableSubscriberLifecycle =>
        /\ Cardinality(SubDrivers) <= 1
        /\ \A c1, c2 \in SubDrivers : c1 = c2

DisjointAttachmentsAndReservations ==
    EnableSubscriberLifecycle =>
        /\ (SubAttachments \cap SubReservations = {})
        /\ (SubDrivers \cap SubReservations = {})

NoLeakedSubscriberResources ==
    EnableSubscriberLifecycle =>
        /\ sub.live_resources = (HeldSubResources \cup sub.cleanup_bag)
        /\ (HeldSubResources \cap sub.cleanup_bag = {})
        /\ \A c \in Clients : (sub.monitors[c] # 0) <=> (sub.role[c] # "none")
        /\ (sub.reclaim_timer # 0 => (SubAttachments = {} /\ SubReservations = {} /\ TurnReclaimable))

DoubleReservationRejected ==
    [][ EnableSubscriberLifecycle =>
          /\ (\A c \in Clients : (sub.role[c] # "editor_reserved" /\ sub'.role[c] = "editor_reserved") => sub.role[c] = "none")
          /\ ((last_event'.op = "sub_reserve_editor" /\ last_event'.res # "ok") => sub' = sub)
          /\ ((last_event'.op = "sub_take_reservation" /\ last_event'.res # "ok") => sub' = sub)
          /\ ((last_event'.op = "sub_attach" /\ last_event'.res # "ok") => sub' = sub)
          /\ ((last_event'.op = "sub_claim_driver" /\ last_event'.res # "ok") => sub' = sub)
          /\ ((last_event'.op \in {"sub_schedule_reclaim", "sub_reclaim_due"} /\ last_event'.res # "ok") => sub' = sub)
          /\ ((last_event'.op = "sub_reclaim_due" /\ last_event'.res = "ok")
              => (last_event'.tok = sub.reclaim_timer /\ sub.reclaim_timer # 0 /\ SubAttachments = {} /\ SubReservations = {} /\ TurnReclaimable)) ]_vars

\* --- 5d. TurnExecution & Cross-Subsystem Continuation Coupling ---

TurnCompletionSafety ==
    EnableTurnExecution =>
        /\ (turn.phase = "completing" => (turn.active_tools = 0 /\ turn.interaction = "none"))
        /\ (turn.phase = "tool_execution" => turn.active_tools > 0)
        /\ (turn.phase \in {"idle", "stopped", "failure"} => (~turn.auto_approve /\ ~turn.provider_ended /\ ~turn.reply_alive))
        /\ (turn.phase \in {"idle", "stopped", "failure"} => turn.interaction = "none")
        /\ (turn.provider_ended => ~(turn.interaction = "pending" /\ turn.interaction_kind = "provider_question"))
        /\ (turn.reply_alive => (turn.interaction = "pending" /\ IsQuestionInteraction(turn.interaction_kind)))
        /\ ((turn.interaction = "pending") <=> (turn.interaction_kind \in TurnInteractionKinds /\ turn.interaction_id # 0))
        /\ ((turn.interaction = "none") => (turn.interaction_kind = "none" /\ turn.interaction_id = 0 /\ turn.interaction_call = 0))
        /\ ((turn.interaction = "pending" /\ turn.interaction_kind = "provider_question") => turn.interaction_call = 0)
        /\ ((turn.interaction = "pending" /\ turn.interaction_call # 0) => (EnableContinuation /\ cont.checkpoint # 0 /\ turn.interaction_call <= cont.call_count))
        /\ (EnableContinuation /\ EnableTurnExecution /\ cont.checkpoint # 0 => \A k \in 1..cont.call_count : cont.calls[k].was_admitted => cont.calls[k].approval \in {"ready", "approved"})

TurnContinuationCoupled ==
    (EnableTurnExecution /\ EnableContinuation) =>
        /\ (turn.phase = "idle" => cont.active_req = 0)
        /\ (turn.phase = "admitting" => (cont.active_req # 0 /\ cont.dispatch = "assessing"))
        /\ (turn.phase = "starting" => (cont.active_req # 0 /\ cont.dispatch = "admitted"))
        /\ (turn.phase \in {"thinking", "tool_execution"} => cont.active_req # 0)
        /\ (turn.phase = "completing" => (cont.active_req # 0 /\ ContCheckpointDone))

TurnGuardsEnforced ==
    [][ EnableTurnExecution =>
          /\ ((last_event'.op = "turn_request_interaction" /\ last_event'.kind = "tool_approval" /\ last_event'.allow_auto /\ turn.auto_approve)
              => (last_event'.res = "auto_approved" /\ turn'.interaction = "none"))
          /\ ((last_event'.op = "turn_request_interaction" /\ last_event'.kind = "tool_approval" /\ (~last_event'.allow_auto \/ ~turn.auto_approve))
              => (last_event'.res = "pending" /\ turn'.interaction = "pending" /\ turn'.interaction_kind = "tool_approval"))
          /\ ((last_event'.op = "turn_request_interaction" /\ IsQuestionInteraction(last_event'.kind) /\ turn.provider_ended)
              => (last_event'.res = "turn_ended" /\ turn' = turn))
          /\ ((last_event'.op = "turn_request_interaction" /\ IsQuestionInteraction(last_event'.kind) /\ ~turn.provider_ended /\ EnableSubscriberLifecycle /\ ~HasQuestionOwner)
              => (last_event'.res = "no_question_owner" /\ turn' = turn))
          /\ ((last_event'.op = "turn_request_interaction" /\ IsQuestionInteraction(last_event'.kind) /\ ~turn.provider_ended /\ (~EnableSubscriberLifecycle \/ HasQuestionOwner))
              => (last_event'.res = "pending" /\ turn'.interaction = "pending" /\ turn'.interaction_kind = last_event'.kind /\ turn'.interaction_id = turn.next_interaction_id /\ turn'.next_interaction_id = turn.next_interaction_id + 1 /\ turn'.reply_alive))
          /\ ((turn.interaction = "pending" /\ turn.interaction_kind # "provider_question")
              => (turn'.active_tools <= turn.active_tools /\ (last_event'.op = "turn_tool_started" => last_event'.res = "blocked_interaction_pending")))
          /\ ((turn.interaction = "pending" /\ turn.interaction_kind = "question")
              => (turn'.phase # "completing"
                  /\ ((EnableContinuation /\ last_event'.op = "cont_complete_tool" /\ cont.active_req # 0 /\ cont.checkpoint # 0
                       /\ last_event'.req = cont.active_req /\ last_event'.cp = cont.checkpoint
                       /\ last_event'.call = turn.interaction_call /\ last_event'.payload_call = last_event'.call)
                      => (last_event'.res = "interaction_pending" /\ cont' = cont))))
          /\ ((EnableContinuation /\ last_event'.op = "cont_admit_tool" /\ cont.active_req # 0 /\ cont.checkpoint # 0
               /\ last_event'.req = cont.active_req /\ last_event'.cp = cont.checkpoint
               /\ last_event'.call <= cont.call_count /\ cont.calls[last_event'.call].status = "pending" /\ ~cont.reconcile_staged
               /\ ((turn.interaction = "pending" /\ turn.interaction_kind = "tool_approval" /\ turn.interaction_call = last_event'.call)
                   \/ cont.calls[last_event'.call].approval = "required"))
              => (last_event'.res = "approval_pending" /\ cont' = cont))
          /\ ((EnableContinuation /\ last_event'.op = "cont_admit_tool" /\ last_event'.res = "ok")
              => (cont.calls[last_event'.call].approval \in {"ready", "approved"}
                  /\ (turn.interaction # "pending" \/ turn.interaction_kind # "tool_approval" \/ turn.interaction_call # last_event'.call)))
          /\ ((last_event'.op = "turn_begin_completion" /\ last_event'.res # "ok") => turn' = turn)
          /\ ((last_event'.op = "turn_send_queued_now" /\ turn.phase \in {"idle", "stopped", "failure"} /\ ~session_stopped)
              => (last_event'.res = "requires_active_turn" /\ turn' = turn))
          /\ ((last_event'.op = "turn_send_queued_now" /\ last_event'.res \in {"session_stopped", "requires_active_turn", "not_found", "stale_revision"})
              => (turn' = turn /\ cont' = cont /\ jobs' = jobs /\ child' = child))
          /\ ((last_event'.op = "turn_send_queued_now" /\ last_event'.res = "blocked_checkpoint")
              => (turn'.phase = "failure" /\ turn'.active_tools = 0 /\ turn'.interaction = "none" /\ turn'.queue = turn.queue /\ turn'.saved_queue = turn.saved_queue
                  /\ cont'.active_req = 0 /\ cont'.checkpoint = cont.checkpoint /\ cont'.checkpoint # 0 /\ cont'.calls = cont.calls /\ cont'.saved = cont.saved /\ cont'.reconcile_failed))
          /\ ((last_event'.op = "turn_send_queued_now" /\ last_event'.res = "refused_before_admission")
              => (turn'.phase = "stopped" /\ turn'.active_tools = 0 /\ turn'.interaction = "none" /\ turn'.queue = turn.queue /\ turn'.saved_queue = turn.saved_queue
                  /\ (~EnableContinuation \/ (cont'.active_req = 0 /\ cont'.checkpoint = 0))))
          /\ ((last_event'.op = "turn_send_queued_now" /\ last_event'.res = "ok")
              => (turn.phase \in {"admitting", "starting", "thinking", "tool_execution", "completing"}
                  /\ \E i \in 1..Len(turn.queue) :
                         /\ turn.queue[i].id = last_event'.qid
                         /\ turn.queue[i].rev = last_event'.qrev
                         /\ turn'.queue = RemoveQueueIdx(turn.queue, i)
                         /\ (~(EnablePersistence /\ pers.enabled) \/ turn'.saved_queue = turn'.queue)
                  /\ (~EnableContinuation \/ cont'.checkpoint = 0)))
          /\ ((last_event'.op = "turn_drain_queued" /\ last_event'.res = "ok")
              => (Len(turn.queue) > 0 /\ turn'.queue = RemoveQueueIdx(turn.queue, 1)
                  /\ (~(EnablePersistence /\ pers.enabled) \/ turn'.saved_queue = turn'.queue)))
          /\ ((last_event'.op = "persist_restored" /\ last_event'.res = "ok") => turn'.queue = turn.saved_queue)
          /\ ((last_event'.op = "turn_auto_approve" /\ last_event'.res # "ok") => turn' = turn)
          /\ ((last_event'.op = "turn_begin" /\ last_event'.res # "ok") => turn' = turn)
          /\ ((last_event'.op = "turn_resolve_interaction" /\ last_event'.kind # turn.interaction_kind)
              => (last_event'.res = "wrong_kind" /\ turn' = turn))
          /\ ((last_event'.op = "turn_resolve_interaction" /\ last_event'.kind = turn.interaction_kind /\ EnableSubscriberLifecycle /\ IsQuestionInteraction(last_event'.kind) /\ ~IsQuestionOwner(last_event'.caller))
              => (last_event'.res = "not_question_owner" /\ turn' = turn))
          /\ ((last_event'.op = "turn_resolve_interaction" /\ last_event'.kind = turn.interaction_kind /\ EnableSubscriberLifecycle /\ last_event'.kind = "tool_approval" /\ sub.role[last_event'.caller] # "driver")
              => (last_event'.res = "not_driver" /\ turn' = turn))
          /\ ((last_event'.op = "turn_resolve_interaction" /\ last_event'.kind = turn.interaction_kind
               /\ (~EnableSubscriberLifecycle \/ (IF IsQuestionInteraction(last_event'.kind) THEN IsQuestionOwner(last_event'.caller) ELSE sub.role[last_event'.caller] = "driver"))
               /\ last_event'.target # turn.interaction_id)
              => (last_event'.res = "stale_target" /\ turn' = turn))
          /\ ((last_event'.op = "turn_resolve_interaction" /\ last_event'.res = "ok")
              => ((~EnableSubscriberLifecycle \/ (IF IsQuestionInteraction(last_event'.kind) THEN IsQuestionOwner(last_event'.caller) ELSE sub.role[last_event'.caller] = "driver"))
                  /\ last_event'.kind = turn.interaction_kind /\ last_event'.target = turn.interaction_id))
          /\ ((last_event'.op = "turn_resolve_interaction" /\ last_event'.res = "ok" /\ IsQuestionInteraction(last_event'.kind))
              => (turn.reply_alive /\ last_event'.notified /\ ~turn'.reply_alive))
          /\ ((last_event'.op = "turn_resolve_interaction" /\ last_event'.res = "process_dead")
              => (turn.interaction = "pending" /\ IsQuestionInteraction(turn.interaction_kind) /\ ~turn.reply_alive /\ last_event'.kind = turn.interaction_kind /\ last_event'.target = turn.interaction_id /\ ~last_event'.notified /\ turn'.interaction = "none" /\ ~turn'.reply_alive))
          /\ ((last_event'.op = "turn_resolve_interaction" /\ last_event'.res \notin {"ok", "process_dead"}) => turn' = turn)
          /\ ((last_event'.op = "turn_reply_down" /\ last_event'.res = "ok")
              => (turn.interaction = "pending" /\ IsQuestionInteraction(turn.interaction_kind) /\ ~turn.reply_alive /\ last_event'.mon = turn.interaction_id /\ last_event'.target = turn.interaction_id /\ ~last_event'.notified /\ turn'.interaction = "none" /\ ~turn'.reply_alive))
          /\ ((last_event'.op = "turn_reply_down" /\ last_event'.res = "stale") => turn' = turn)
          /\ (last_event'.op \in {"turn_complete_retiring_interaction", "turn_retire_provider_question", "turn_stop", "turn_fail", "session_stop"}
              => (last_event'.notified <=> (turn.interaction = "pending" /\ IsQuestionInteraction(turn.interaction_kind) /\ turn.reply_alive)))
          /\ ((last_event'.op = "turn_send_queued_now" /\ last_event'.res \in {"ok", "refused_before_admission", "blocked_checkpoint"})
              => (last_event'.notified <=> (turn.interaction = "pending" /\ IsQuestionInteraction(turn.interaction_kind) /\ turn.reply_alive)))
          /\ (last_event'.op = "turn_retire_provider_question" => turn'.provider_ended)
          /\ ((turn.interaction = "pending" /\ turn'.interaction = "none")
              => ( \/ (last_event'.op = "turn_resolve_interaction" /\ last_event'.res \in {"ok", "process_dead"})
                   \/ (last_event'.op = "turn_reply_down" /\ IsQuestionInteraction(turn.interaction_kind) /\ ~turn.reply_alive /\ last_event'.mon = turn.interaction_id /\ last_event'.target = turn.interaction_id /\ ~last_event'.notified /\ last_event'.res = "ok")
                   \/ (last_event'.op = "turn_complete_retiring_interaction" /\ turn.interaction_kind \in {"tool_approval", "provider_question"} /\ last_event'.res = "ok" /\ turn'.phase = "completing")
                   \/ (last_event'.op = "turn_retire_provider_question" /\ turn.interaction_kind = "provider_question" /\ last_event'.target = turn.interaction_id /\ last_event'.res = "ok")
                   \/ (last_event'.op = "turn_send_queued_now" /\ last_event'.res \in {"ok", "refused_before_admission", "blocked_checkpoint"})
                   \/ (turn'.phase \in {"idle", "stopped", "failure"})
                   \/ session_stopped' )) ]_vars

SessionStoppedBlocksNewWork ==
    [][ session_stopped =>
          /\ session_stopped'
          /\ (~EnableProvider \/ prov'.starts = prov.starts)
          /\ (~EnablePersistence \/ (pers'.changes = pers.changes /\ pers'.timer = 0))
          /\ (~EnableConnection \/ conn'.ops = conn.ops)
          /\ (~EnableContinuation \/ cont'.reqs = cont.reqs)
          /\ (~EnableJobLedger \/ jobs'.ops = jobs.ops)
          /\ (~EnableChildLedger \/ child'.admits = child.admits)
          /\ (~EnableSubscriberLifecycle \/ (sub'.attaches = sub.attaches /\ sub'.ops = sub.ops))
          /\ (~EnableTurnExecution \/ (turn'.starts = turn.starts /\ turn'.ops = turn.ops)) ]_vars

\* --- 6. Liveness ---

Progress == []<>AllQuiescent

=============================================================================
