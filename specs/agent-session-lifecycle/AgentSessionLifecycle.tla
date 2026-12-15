----------------------- MODULE AgentSessionLifecycle -----------------------
(*
First-principles specification of Minga Agent Session resource ownership, timer/monitor/lease lifecycle, connection setup fencing, continuation tool-effect admission & branch safety, turn execution guards, subscriber role exclusivity & reclaim conservation, and job/child ledger uniqueness and fair FIFO scheduling.

Action                                  | Elixir owner (paths relative to lib/minga_agent/)
----------------------------------------+--------------------------------------------------
ProviderStart, ProviderInstallLease,    | session/provider_lifecycle.ex (start/1, install_lease/2, attach/3,
ProviderAttach,                         |   install_health_timer/2, health_check_due/2, failure/2, retry/1,
ProviderInstallHealthTimer,             |   install_retry_timer/3, retry_due/2, reset_retry/1, stop/1);
ProviderHealthCheckDue, ProviderFailure,| session.ex (provider startup, monitor/lease/timer cleanup)
ProviderRetry,                          |
ProviderInstallRetryTimer,              |
ProviderRetryDue, ProviderResetRetry,   |
ProviderStop, ProviderDrainCleanup      |
PersistChanged, PersistScheduled,       | session/persistence.ex (changed/1, scheduled/3, save_due/2, saved/1,
PersistSaveDue, PersistSaved,           |   failed/1, cancel/1, restored/1);
PersistFailed, PersistRestored,         | session.ex (debounce timer lifecycle, reload & job/continuation restore)
PersistDrainCleanup                     |
ConnBegin, ConnRegisterWorker,          | session/connection.ex (begin/5, register_worker/2, authorize/4,
ConnAuthorize, ConnCancel,              |   cancel/1, committed/1, failed/1, dependency_down/2, invalidate/1,
ConnCommitted, ConnFailed,              |   selection_changed/1);
ConnDependencyDown, ConnSelectionChanged,| session.ex (driver ownership cancellation, worker & admission monitor cleanup)
ConnInvalidate, ConnDrainCleanup        |
ContBeginRequest, ContAssessDispatch,   | session/continuation.ex (begin_request/4, assess_dispatch/4,
ContResumeDispatch, ContFinishRefused,  |   checkpoint_tool_group/4, admit_tool_effect/6, complete_tool_effect/5,
ContDispatchWorkerDown,                 |   cancel_unadmitted_tool/4, stop_waiting_tool [request_id & checkpoint_id fenced],
ContDrainCleanup,                       |   complete/3, cancel/1, reconcile_interrupted/2, complete_external/2,
ContCheckpointToolGroup,                |   branch_at/3, switch_branch/2, replace_messages/2);
ContAdmitToolEffect,                    | session/continuation_codec.ex (persisted continuation encoding/decoding);
ContCompleteToolEffect,                 | session/dispatch.ex (begin/2, assess/4);
ContCancelUnadmittedTool,               | session/request.ex (request metadata & dispatch tracking)
ContStopWaitingTool,                    |
ContCompleteRequest, ContCancelRequest, |
ContReconcileSettle, ContReconcileCommit,|
ContCompleteExternal, ContBranchOp,     |
ContReplaceMessages                     |
JobAdmit, JobBackground, JobReadiness,  | session/job_ledger.ex (admit/4, mark_background/2, mark_ready/4,
JobSettle, JobEpochBump,                |   time_out_readiness/3, settle/7, mark_notices_delivered/2, restore/2, decode/1);
JobDeliverNotice, JobRestore,           | session/job_ledger/record.ex (record validation & readiness rules);
JobDecodeCandidate, JobDrainCleanup     | session.ex (job admission caller monitor cleanup & wake-turn scheduling)
ChildAdmit, ChildBindRunner,            | session/child_ledger.ex (admit/3, bind_runner/3, start_ready/1,
ChildStartReady, ChildSettle,           |   settle/6, deliver_notices/2, follow_up/3, cancel_queued/3,
ChildDeliverNotice, ChildFollowUp,      |   fail_start/4, runner_down/4);
ChildCancelQueued, ChildFailStart,      | session/child_ledger/record.ex;
ChildWait, ChildWaitTimeout,            | session/children.ex (child runner spawning, monitor refs, waiter timers)
ChildRunnerDown, ChildDrainCleanup      |
SubReserveEditor, SubTakeEditorReservation,| session/subscriber_lifecycle.ex (attach, detach, monitor_down,
SubAttach, SubClaimDriver,              |   schedule_reclaim, reclaim_due, stop);
SubSetQuestionAccess, SubDetach,        | session/subscriber_attachment.ex (per-client role exclusivity, driver
SubMonitorDown, SubScheduleReclaim,     |   claim, editor reservation takeover, question access, connection fencing)
SubReclaimDue, SubStop, SubDrainCleanup |
TurnBegin, TurnDispatchResolve,         | session/turn_execution.ex (begin_turn, tool_started, tool_completed,
TurnStreamStart, TurnSetAutoApprove,    |   request_interaction, resolve_interaction, begin_completion,
TurnRequestInteraction,                 |   finish_completion, send_queued_now, auto_approve/3);
TurnResolveInteraction, TurnCompleteRetiringInteraction, TurnToolStarted,| session/request.ex (turn request phase state & reclaimable? check)
TurnToolCompleted, TurnBeginCompletion, |
TurnFinishCompletion, TurnStop,         |
TurnFail, TurnQueueMessage,             |
TurnSendQueuedNow                       |
SessionStop                             | session.ex (cleanly halts session, cancels active handles, preserves notices & checkpoints)
Quiesce                                 | idle or cleanly stopped Session with all enabled ledgers, timers, monitors, and bags drained

This model complements specs/agent-turn/AgentTurn.tla: AgentTurn covers canonical vs display boundary ordering, compaction, and save-candidate boundary validation, while AgentSessionLifecycle models cross-subsystem resource ownership, timer/lease/monitor conservation, connection op_ref/target/epoch fencing, tool-effect admission & branch/compaction safety, turn execution phases & reclaim gating, subscriber role & question-access exclusivity, and job/child ledger uniqueness and fair FIFO scheduling.

Domain slices can be toggled via Enable* constants so coupled multi-subsystem checks/*.cfg slices and AgentSessionLifecycle.cfg run exhaustively within CI limits, bugs/*.cfg falsify historical or design violations under --bugs, and simulate.cfg exercises all eight subsystems concurrently at larger bounds under TLC simulation.
*)

EXTENDS Naturals, FiniteSets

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

\* Reusable fresh handle/timer ID allocation so drained IDs merge states cleanly.
FreshNatId(live) == CHOOSE id \in 1..(Cardinality(live) + 1) : id \notin live

HeldProviderResources ==
    (IF prov.lease # 0 THEN {prov.lease} ELSE {})
    \cup (IF prov.health_timer # 0 THEN {prov.health_timer} ELSE {})
    \cup (IF prov.retry_timer # 0 THEN {prov.retry_timer} ELSE {})

ProviderHealthTokens == {0, prov.health_timer, IF prov.health_timer = 1 THEN 2 ELSE 1}
ProviderRetryTokens == {0, prov.retry_timer, IF prov.retry_timer = 1 THEN 2 ELSE 1}
PersistTokens == {0, pers.timer, IF pers.timer = 1 THEN 2 ELSE 1}

ConnRefs ==
    {0, conn.op_ref, IF conn.op_ref > 1 THEN conn.op_ref - 1 ELSE 1}
    \cup (IF conn.next_ref > 1 THEN {conn.next_ref - 1} ELSE {})

ContReqProbes == {0, cont.active_req, IF cont.active_req > 1 THEN cont.active_req - 1 ELSE 1}
ContCpProbes == {0, cont.checkpoint, IF cont.checkpoint > 1 THEN cont.checkpoint - 1 ELSE 1}
ContTidProbes ==
    (IF cont.transcript_id > 0 THEN {cont.transcript_id - 1} ELSE {})
    \cup {cont.transcript_id, cont.transcript_id + 1}

HeldContinuationHandles ==
    IF cont.dispatch_handle # 0 THEN {cont.dispatch_handle} ELSE {}

job_running == {j \in JobSlots : jobs.status[j] = "running"}
job_retained == {j \in JobSlots : jobs.status[j] # "absent"}

HeldJobMonitors ==
    { jobs.admissions[j] : j \in {k \in JobSlots : jobs.admissions[k] # 0} }

child_running == {c \in ChildSlots : child.status[c] = "running"}
child_retained == {c \in ChildSlots : child.status[c] # "absent"}

HeldChildMonitors ==
    { child.monitors[c] : c \in {k \in ChildSlots : child.monitors[k] # 0} }

HeldChildWaiterTimers ==
    UNION { child.waiter_timers[c] : c \in ChildSlots }

HeldChildResources == HeldChildMonitors \cup HeldChildWaiterTimers

SubAttachments == {c \in Clients : sub.role[c] \in {"observer", "driver"}}
SubReservations == {c \in Clients : sub.role[c] = "editor_reserved"}
SubDrivers == {c \in Clients : sub.role[c] = "driver"}
IsQuestionOwner(c) == c \in SubAttachments /\ sub.role[c] = "driver" /\ sub.support_questions[c]
HasQuestionOwnerState(s) == \E c \in Clients : s.role[c] = "driver" /\ s.support_questions[c]
HasQuestionOwner == HasQuestionOwnerState(sub)

HeldSubResources ==
    { sub.monitors[c] : c \in {x \in Clients : sub.monitors[x] # 0} }
    \cup (IF sub.reclaim_timer # 0 THEN {sub.reclaim_timer} ELSE {})

SubReclaimTokens == {0, sub.reclaim_timer, IF sub.reclaim_timer = 1 THEN 2 ELSE 1}

TurnReclaimable ==
    ~EnableTurnExecution \/
        ( /\ turn.phase \in {"idle", "stopped", "failure"}
          /\ turn.active_tools = 0
          /\ turn.interaction = "none"
          /\ turn.queued = 0
          /\ ~turn.auto_approve )

\* ---------------------------------------------------------------------------
\* Initial State
\* ---------------------------------------------------------------------------

InitProv ==
    [ phase |-> "stopped",
      lease |-> 0,
      health_timer |-> 0,
      retry_timer |-> 0,
      failed |-> FALSE,
      retry_attempts |-> 0,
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
      saving |-> FALSE,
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
      current_target |-> 1,
      epoch |-> 1,
      admission |-> 0,
      worker |-> 0,
      owner |-> 0,
      handles |-> {},
      cleanup_bag |-> {},
      live_handles |-> {},
      next_ref |-> 1,
      ops |-> 0 ]

InitCont ==
    [ active_req |-> 0,
      checkpoint |-> 0,
      tool_status |-> "none",
      tool_was_admitted |-> FALSE,
      tool_completed_by |-> "none",
      dispatch |-> "none",
      dispatch_handle |-> 0,
      cleanup_bag |-> {},
      live_handles |-> {},
      transcript_id |-> 0,
      has_boundaries |-> FALSE,
      branch_gen |-> 0,
      reqs |-> 0,
      ops |-> 0 ]

InitJobs ==
    [ status |-> [j \in JobSlots |-> "absent"],
      services |-> [j \in JobSlots |-> "none"],
      mode |-> [j \in JobSlots |-> "none"],
      readiness |-> [j \in JobSlots |-> "none"],
      seq |-> [j \in JobSlots |-> 0],
      notice |-> [j \in JobSlots |-> "none"],
      epoch |-> [j \in JobSlots |-> 0],
      admissions |-> [j \in JobSlots |-> 0],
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
      waiters |-> [c \in ChildSlots |-> 0],
      monitors |-> [c \in ChildSlots |-> 0],
      waiter_timers |-> [c \in ChildSlots |-> {}],
      cleanup_bag |-> {},
      live_resources |-> {},
      next_seq |-> 1,
      active_runners |-> Runners,
      admits |-> 0,
      follow_ups |-> 0,
      cancels |-> 0,
      runner_crashes |-> 0 ]

InitSub ==
    [ role |-> [c \in Clients |-> "none"],
      support_questions |-> [c \in Clients |-> FALSE],
      monitors |-> [c \in Clients |-> 0],
      reclaim_timer |-> 0,
      cleanup_bag |-> {},
      live_resources |-> {},
      attaches |-> 0,
      ops |-> 0 ]

InitTurn ==
    [ phase |-> "idle",
      active_tools |-> 0,
      interaction |-> "none",
      auto_approve |-> FALSE,
      queued |-> 0,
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
       THEN LET h == FreshNatId(prov.live_resources)
            IN /\ prov' = [prov EXCEPT !.lease = h,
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
    /\ prov' = [prov EXCEPT !.phase = "running"]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ProviderInstallHealthTimer ==
    /\ EnableProvider
    /\ IF ~session_stopped /\ prov.phase = "running"
       THEN /\ prov.health_installs < MaxHealthTimers
            /\ LET h == FreshNatId(prov.live_resources)
                   displaced == IF prov.health_timer # 0 THEN {prov.health_timer} ELSE {}
               IN /\ prov' = [prov EXCEPT !.health_timer = h,
                                          !.health_installs = @ + 1,
                                          !.cleanup_bag = @ \cup displaced,
                                          !.live_resources = @ \cup {h}]
                  /\ last_event' = [op |-> "prov_install_health_timer", res |-> "ok"]
       ELSE /\ UNCHANGED prov
            /\ last_event' = [op |-> "prov_install_health_timer", res |-> "rejected_phase"]
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ProviderHealthCheckDue(tok) ==
    /\ EnableProvider
    /\ IF ~session_stopped /\ prov.phase = "running" /\ prov.health_timer # 0 /\ tok = prov.health_timer
       THEN /\ prov' = [prov EXCEPT !.health_timer = 0,
                                    !.live_resources = @ \ {tok}]
            /\ last_event' = [op |-> "prov_health_due", tok |-> tok, res |-> "ok"]
       ELSE /\ UNCHANGED prov
            /\ last_event' = [op |-> "prov_health_due", res |-> "stale"]
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ProviderFailure ==
    /\ EnableProvider
    /\ ~session_stopped
    /\ prov.phase \in {"starting", "running"}
    /\ prov.failures < MaxProviderFailures
    /\ LET clear_lease == EnforceLeaseClearOnFailure
           released ==
               (IF clear_lease /\ prov.lease # 0 THEN {prov.lease} ELSE {})
               \cup (IF prov.health_timer # 0 THEN {prov.health_timer} ELSE {})
       IN prov' = [prov EXCEPT !.phase = "stopped",
                               !.failed = TRUE,
                               !.lease = IF clear_lease THEN 0 ELSE @,
                               !.health_timer = 0,
                               !.cleanup_bag = @ \cup released,
                               !.failures = @ + 1]
    /\ last_event' = NoEvent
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
       THEN LET h == FreshNatId(prov.live_resources)
            IN /\ prov' = [prov EXCEPT !.retry_timer = h,
                                       !.live_resources = @ \cup {h}]
               /\ last_event' = [op |-> "prov_install_retry_timer", res |-> "ok"]
       ELSE /\ UNCHANGED prov
            /\ last_event' = [op |-> "prov_install_retry_timer",
                              res |-> IF session_stopped \/ prov.phase # "retrying" THEN "rejected_phase" ELSE "already_installed"]
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ProviderRetryDue(tok) ==
    /\ EnableProvider
    /\ IF ~session_stopped /\ prov.phase = "retrying" /\ prov.retry_timer # 0 /\ tok = prov.retry_timer
       THEN /\ prov' = [prov EXCEPT !.phase = "starting",
                                    !.retry_timer = 0,
                                    !.live_resources = @ \ {tok}]
            /\ last_event' = [op |-> "prov_retry_due", tok |-> tok, res |-> "ok"]
       ELSE /\ UNCHANGED prov
            /\ last_event' = [op |-> "prov_retry_due", res |-> "stale"]
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ProviderResetRetry ==
    /\ EnableProvider
    /\ ~session_stopped
    /\ prov.resets < MaxProviderResets
    /\ prov.failed \/ prov.retry_attempts > 0 \/ prov.phase \in {"retrying", "terminal_failure"}
    /\ LET released ==
           IF prov.phase = "retrying" /\ prov.retry_timer # 0
           THEN {prov.retry_timer}
           ELSE IF prov.phase = "running" /\ prov.health_timer # 0
                THEN {prov.health_timer}
                ELSE {}
       IN prov' = [prov EXCEPT !.phase = IF @ \in {"retrying", "terminal_failure"} THEN "stopped" ELSE @,
                               !.health_timer = IF prov.phase = "running" THEN 0 ELSE @,
                               !.retry_timer = IF prov.phase = "retrying" THEN 0 ELSE @,
                               !.failed = FALSE,
                               !.retry_attempts = 0,
                               !.cleanup_bag = @ \cup released,
                               !.resets = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ProviderStopEffect ==
    prov' = [prov EXCEPT !.phase = "stopped",
                         !.lease = 0,
                         !.health_timer = 0,
                         !.retry_timer = 0,
                         !.failed = FALSE,
                         !.retry_attempts = 0,
                         !.cleanup_bag = @ \cup HeldProviderResources]

ProviderStop ==
    /\ EnableProvider
    /\ ~session_stopped
    /\ prov.resets < MaxProviderResets
    /\ prov.phase # "stopped" \/ prov.failed \/ prov.retry_attempts > 0
    /\ prov' = [prov EXCEPT !.phase = "stopped",
                            !.lease = 0,
                            !.health_timer = 0,
                            !.retry_timer = 0,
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
          \/ \E tok \in ProviderHealthTokens : ProviderHealthCheckDue(tok)
          \/ ProviderFailure
          \/ ProviderRetry
          \/ ProviderInstallRetryTimer
          \/ \E tok \in ProviderRetryTokens : ProviderRetryDue(tok)
          \/ ProviderResetRetry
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
                                    !.cleanup_bag = @ \cup (IF pers.timer # 0 THEN {pers.timer} ELSE {}),
                                    !.changes = @ + 1]
            /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

PersistScheduled ==
    /\ EnablePersistence
    /\ IF ~pers.enabled
       THEN /\ UNCHANGED pers
            /\ last_event' = [op |-> "persist_scheduled", res |-> "disabled"]
       ELSE IF ~pers.dirty
            THEN /\ UNCHANGED pers
                 /\ last_event' = [op |-> "persist_scheduled", res |-> "not_dirty"]
            ELSE IF pers.saving
                 THEN /\ UNCHANGED pers
                      /\ last_event' = [op |-> "persist_scheduled", res |-> "saving"]
                 ELSE IF pers.timer # 0
                      THEN /\ UNCHANGED pers
                           /\ last_event' = [op |-> "persist_scheduled", res |-> "already_scheduled"]
                      ELSE LET t == FreshNatId(pers.live_timers)
                           IN /\ pers' = [pers EXCEPT !.timer = t,
                                                      !.live_timers = @ \cup {t}]
                              /\ last_event' = [op |-> "persist_scheduled", res |-> "ok"]
    /\ UNCHANGED <<prov, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

PersistSaveDue(tok) ==
    /\ EnablePersistence
    /\ IF pers.enabled /\ pers.dirty /\ pers.timer # 0 /\ tok = pers.timer /\ ~pers.saving
       THEN /\ pers' = [pers EXCEPT !.timer = 0,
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
    /\ last_event' = [op |-> "persist_saved", res |-> "ok"]
    /\ UNCHANGED <<prov, conn, cont, jobs, child, sub, turn, session_stopped, session_stops>>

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
                         !.cleanup_bag = @ \cup (IF pers.timer # 0 THEN {pers.timer} ELSE {})]

ContCancelRequestEffect ==
    cont' = [cont EXCEPT !.active_req = 0,
                         !.dispatch = "none",
                         !.cleanup_bag = @ \cup HeldContinuationHandles,
                         !.dispatch_handle = 0]

JobRestoreEffect(bump_epoch, count_op) ==
    jobs' = [jobs EXCEPT
           !.status = [j \in JobSlots |-> IF jobs.status[j] = "running" THEN "interrupted" ELSE jobs.status[j]],
           !.readiness = [j \in JobSlots |-> IF jobs.status[j] = "running" /\ jobs.readiness[j] = "waiting" THEN "timed_out" ELSE jobs.readiness[j]],
           !.notice = [j \in JobSlots |-> IF jobs.status[j] = "running" /\ (jobs.services[j] # "none" \/ jobs.mode[j] = "background") THEN "pending" ELSE jobs.notice[j]],
           !.cleanup_bag = @ \cup HeldJobMonitors,
           !.admissions = [j \in JobSlots |-> 0],
           !.cur_epoch = IF bump_epoch /\ jobs.cur_epoch < MaxJobEpochs THEN @ + 1 ELSE @,
           !.ops = IF count_op THEN @ + 1 ELSE @]

PersistRestored ==
    /\ EnablePersistence
    /\ IF ~pers.enabled
       THEN /\ UNCHANGED <<pers, jobs, cont, turn>>
            /\ last_event' = [op |-> "persist_restored", res |-> "disabled"]
       ELSE /\ ~session_stopped
            /\ pers.restores < MaxPersistRestores
            /\ \/ pers.dirty
               \/ pers.timer # 0
               \/ pers.saving
               \/ (EnableJobLedger /\ job_running # {})
               \/ (EnableContinuation /\ cont.active_req # 0)
            /\ pers' = [pers EXCEPT !.dirty = FALSE,
                                    !.dirty_during_save = FALSE,
                                    !.timer = 0,
                                    !.saving = FALSE,
                                    !.cleanup_bag = @ \cup (IF pers.timer # 0 THEN {pers.timer} ELSE {}),
                                    !.restores = @ + 1]
            /\ IF EnableJobLedger
               THEN JobRestoreEffect(TRUE, FALSE)
               ELSE UNCHANGED jobs
            /\ IF EnableContinuation /\ cont.active_req # 0
               THEN ContCancelRequestEffect
               ELSE UNCHANGED cont
            /\ IF EnableTurnExecution /\ turn.phase \notin {"idle", "stopped", "failure"}
               THEN turn' = [turn EXCEPT !.phase = "stopped", !.active_tools = 0, !.interaction = "none", !.auto_approve = FALSE]
               ELSE UNCHANGED turn
            /\ last_event' = [op |-> "persist_restored", res |-> "ok"]
    /\ UNCHANGED <<prov, conn, child, sub, session_stopped, session_stops>>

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
ConnBegin(target, caller) ==
    /\ EnableConnection
    /\ ~session_stopped
    /\ target \in Targets
    /\ caller \in Clients
    /\ IF EnableSubscriberLifecycle /\ sub.role[caller] # "driver"
       THEN /\ UNCHANGED conn
            /\ last_event' = [op |-> "conn_begin", res |-> "not_driver"]
       ELSE /\ conn.ops < MaxConnOps
            /\ LET ref == conn.next_ref
                   adm == FreshNatId(conn.live_handles)
                   displaced == IF conn.op = "pending" THEN conn.handles ELSE {}
               IN /\ conn' = [conn EXCEPT !.op = "pending",
                                          !.op_ref = ref,
                                          !.op_target = target,
                                          !.op_epoch = conn.epoch,
                                          !.admission = adm,
                                          !.worker = 0,
                                          !.owner = IF EnableSubscriberLifecycle THEN caller ELSE 0,
                                          !.handles = {adm},
                                          !.cleanup_bag = @ \cup displaced,
                                          !.live_handles = @ \cup {adm},
                                          !.next_ref = @ + 1,
                                          !.ops = @ + 1]
                  /\ last_event' = [op |-> "conn_begin", res |-> "ok"]
    /\ UNCHANGED <<prov, pers, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ConnRegisterWorker ==
    /\ EnableConnection
    /\ IF session_stopped
       THEN /\ UNCHANGED conn
            /\ last_event' = [op |-> "conn_register_worker", res |-> "session_stopped"]
       ELSE IF conn.op # "pending"
            THEN /\ UNCHANGED conn
                 /\ last_event' = [op |-> "conn_register_worker", res |-> "not_pending"]
            ELSE IF conn.worker # 0
                 THEN /\ UNCHANGED conn
                      /\ last_event' = [op |-> "conn_register_worker", res |-> "worker_already_registered"]
                 ELSE LET w == FreshNatId(conn.live_handles)
                      IN /\ conn' = [conn EXCEPT !.worker = w,
                                                 !.handles = @ \cup {w},
                                                 !.live_handles = @ \cup {w}]
                         /\ last_event' = [op |-> "conn_register_worker", res |-> "ok"]
    /\ UNCHANGED <<prov, pers, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ConnIsStaleTargetOrEpoch(expected) ==
    \/ expected # conn.current_target
    \/ (conn.op # "none" /\ (conn.op_target # conn.current_target \/ conn.op_epoch # conn.epoch))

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
                                    !.cleanup_bag = @ \cup conn.handles,
                                    !.admission = 0,
                                    !.worker = 0,
                                    !.owner = 0,
                                    !.handles = {}]
            /\ last_event' = [op |-> "conn_cancel", match |-> TRUE, res |-> "ok"]
       ELSE /\ UNCHANGED conn
            /\ last_event' = [op |-> "conn_cancel", match |-> FALSE, res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ConnCommitted(ref) ==
    /\ EnableConnection
    /\ ref \in ConnRefs
    /\ IF conn.op = "pending" /\ ref = conn.op_ref
       THEN IF conn.op_target = conn.current_target /\ conn.op_epoch = conn.epoch
            THEN /\ conn' = [conn EXCEPT !.op = "committed",
                                         !.cleanup_bag = @ \cup conn.handles,
                                         !.admission = 0,
                                         !.worker = 0,
                                         !.owner = 0,
                                         !.handles = {}]
                 /\ last_event' = [op |-> "conn_commit", match |-> TRUE, res |-> "ok"]
            ELSE /\ UNCHANGED conn
                 /\ last_event' = [op |-> "conn_commit", match |-> TRUE, res |-> "stale_target"]
       ELSE /\ UNCHANGED conn
            /\ last_event' = [op |-> "conn_commit", match |-> FALSE, res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, cont, jobs, child, sub, turn, session_stopped, session_stops>>

ConnFailed(ref) ==
    /\ EnableConnection
    /\ ref \in ConnRefs
    /\ IF conn.op = "pending" /\ ref = conn.op_ref
       THEN /\ conn' = [conn EXCEPT !.op = "failed",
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
                         !.op_ref = 0,
                         !.op_target = 0,
                         !.op_epoch = 0,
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
                            !.op_ref = 0,
                            !.op_target = 0,
                            !.op_epoch = 0,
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
        ( \/ \E t \in Targets, c \in Clients : ConnBegin(t, c)
          \/ ConnRegisterWorker
          \/ \E t \in Targets, ref \in ConnRefs, cred \in BOOLEAN : ConnAuthorize(t, ref, cred)
          \/ \E ref \in ConnRefs : ConnCancel(ref)
          \/ \E ref \in ConnRefs : ConnCommitted(ref)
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
    /\ cont.checkpoint = 0
    /\ cont.reqs < MaxContReqs
    /\ LET req == cont.reqs + 1
           h == FreshNatId(cont.live_handles)
       IN /\ cont' = [cont EXCEPT !.active_req = req,
                                  !.dispatch = "assessing",
                                  !.dispatch_handle = h,
                                  !.live_handles = @ \cup {h},
                                  !.reqs = req]
          /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContResumeDispatch ==
    /\ EnableContinuation
    /\ ~session_stopped
    /\ cont.active_req # 0
    /\ cont.checkpoint # 0
    /\ cont.tool_status = "completed"
    /\ cont.dispatch = "none"
    /\ cont.ops < MaxContOps
    /\ LET h == FreshNatId(cont.live_handles)
       IN /\ cont' = [cont EXCEPT !.dispatch = "assessing",
                                  !.dispatch_handle = h,
                                  !.live_handles = @ \cup {h},
                                  !.ops = @ + 1]
          /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContAssessDispatch(outcome) ==
    /\ EnableContinuation
    /\ cont.active_req # 0
    /\ cont.dispatch = "assessing"
    /\ outcome \in {"admitted", "refused"}
    /\ IF outcome = "admitted"
       THEN /\ cont' = [cont EXCEPT !.dispatch = "admitted"]
            /\ IF EnableTurnExecution /\ turn.phase = "admitting"
               THEN turn' = [turn EXCEPT !.phase = "starting"]
               ELSE UNCHANGED turn
            /\ last_event' = NoEvent
       ELSE /\ cont' = [cont EXCEPT !.dispatch = "refused",
                                    !.cleanup_bag = @ \cup HeldContinuationHandles,
                                    !.dispatch_handle = 0]
            /\ IF EnableTurnExecution /\ turn.phase \notin {"idle", "stopped", "failure"}
               THEN turn' = [turn EXCEPT !.phase = "stopped", !.active_tools = 0, !.interaction = "none", !.auto_approve = FALSE]
               ELSE UNCHANGED turn
            /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, session_stopped, session_stops>>

ContFinishRefused ==
    /\ EnableContinuation
    /\ cont.active_req # 0
    /\ cont.dispatch = "refused"
    /\ cont.checkpoint = 0 \/ (cont.tool_status = "completed" /\ cont.transcript_id < MaxTranscriptId)
    /\ cont' = [cont EXCEPT !.active_req = 0,
                            !.checkpoint = 0,
                            !.tool_status = "none",
                            !.tool_was_admitted = FALSE,
                            !.tool_completed_by = "none",
                            !.dispatch = "none",
                            !.cleanup_bag = @ \cup HeldContinuationHandles,
                            !.dispatch_handle = 0,
                            !.transcript_id = IF cont.checkpoint # 0 THEN @ + 1 ELSE @,
                            !.has_boundaries = IF cont.checkpoint # 0 THEN TRUE ELSE @]
    /\ IF EnableTurnExecution /\ turn.phase \notin {"idle", "stopped", "failure"}
       THEN turn' = [turn EXCEPT !.phase = "stopped", !.active_tools = 0, !.interaction = "none", !.auto_approve = FALSE]
       ELSE UNCHANGED turn
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, session_stopped, session_stops>>

ContDispatchWorkerDown(h) ==
    /\ EnableContinuation
    /\ h \in (cont.live_handles \cup {0})
    /\ IF cont.dispatch_handle # 0 /\ h = cont.dispatch_handle
       THEN /\ cont' = [cont EXCEPT !.active_req = 0,
                                    !.dispatch = "none",
                                    !.dispatch_handle = 0,
                                    !.live_handles = @ \ {h}]
            /\ IF EnableTurnExecution /\ turn.phase \notin {"idle", "stopped", "failure"}
               THEN turn' = [turn EXCEPT !.phase = "failure", !.active_tools = 0, !.interaction = "none", !.auto_approve = FALSE]
               ELSE UNCHANGED turn
            /\ last_event' = NoEvent
       ELSE IF h \in cont.cleanup_bag
            THEN /\ cont' = [cont EXCEPT !.cleanup_bag = @ \ {h},
                                         !.live_handles = @ \ {h}]
                 /\ UNCHANGED turn
                 /\ last_event' = NoEvent
            ELSE /\ UNCHANGED <<cont, turn>>
                 /\ last_event' = [op |-> "cont_dispatch_worker_down", res |-> "ignored"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, session_stopped, session_stops>>

ContDrainCleanup ==
    /\ EnableContinuation
    /\ cont.cleanup_bag # {}
    /\ cont' = [cont EXCEPT !.live_handles = @ \ cont.cleanup_bag,
                            !.cleanup_bag = {}]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContCheckpointToolGroup ==
    /\ EnableContinuation
    /\ ~EnableTurnExecution
    /\ ~session_stopped
    /\ cont.active_req # 0
    /\ cont.dispatch = "admitted"
    /\ cont.checkpoint = 0 \/ cont.tool_status = "completed"
    /\ cont' = [cont EXCEPT !.checkpoint = @ + 1,
                            !.tool_status = "pending",
                            !.tool_was_admitted = FALSE,
                            !.tool_completed_by = "none",
                            !.dispatch = "none",
                            !.cleanup_bag = @ \cup HeldContinuationHandles,
                            !.dispatch_handle = 0]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContAdmitToolEffect(r, c) ==
    /\ EnableContinuation
    /\ r \in ContReqProbes
    /\ c \in ContCpProbes
    /\ IF cont.active_req # 0 /\ r = cont.active_req /\ cont.checkpoint # 0 /\ c = cont.checkpoint /\ cont.tool_status = "pending"
       THEN /\ cont' = [cont EXCEPT !.tool_status = "admitted",
                                    !.tool_was_admitted = TRUE]
            /\ last_event' = [op |-> "cont_admit_tool", req |-> r, cp |-> c, res |-> "ok"]
       ELSE /\ UNCHANGED cont
            /\ last_event' = [op |-> "cont_admit_tool", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContCompleteToolEffect(r, c) ==
    /\ EnableContinuation
    /\ r \in ContReqProbes
    /\ c \in ContCpProbes
    /\ IF cont.active_req # 0 /\ r = cont.active_req /\ cont.checkpoint # 0 /\ c = cont.checkpoint
          /\ (cont.tool_status = "admitted" \/ (~EnforceToolAdmission /\ cont.tool_status = "pending"))
       THEN /\ cont' = [cont EXCEPT !.tool_status = "completed",
                                    !.tool_completed_by = "effect"]
            /\ last_event' = [op |-> "cont_complete_tool", req |-> r, cp |-> c, res |-> "ok"]
       ELSE IF cont.active_req # 0 /\ r = cont.active_req /\ cont.checkpoint # 0 /\ c = cont.checkpoint /\ cont.tool_status = "pending"
            THEN /\ UNCHANGED cont
                 /\ last_event' = [op |-> "cont_complete_tool", res |-> "effect_not_admitted"]
            ELSE /\ UNCHANGED cont
                 /\ last_event' = [op |-> "cont_complete_tool", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContCancelUnadmittedTool(r, c) ==
    /\ EnableContinuation
    /\ r \in ContReqProbes
    /\ c \in ContCpProbes
    /\ IF cont.active_req # 0 /\ r = cont.active_req /\ cont.checkpoint # 0 /\ c = cont.checkpoint /\ cont.tool_status = "pending"
       THEN /\ cont' = [cont EXCEPT !.tool_status = "completed",
                                    !.tool_completed_by = "cancelled"]
            /\ last_event' = [op |-> "cont_cancel_unadmitted", req |-> r, cp |-> c, res |-> "ok"]
       ELSE /\ UNCHANGED cont
            /\ last_event' = [op |-> "cont_cancel_unadmitted", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContStopWaitingTool(r, c) ==
    /\ EnableContinuation
    /\ r \in ContReqProbes
    /\ c \in ContCpProbes
    /\ IF cont.active_req # 0 /\ r = cont.active_req /\ cont.checkpoint # 0 /\ c = cont.checkpoint /\ cont.tool_status = "admitted"
       THEN /\ cont' = [cont EXCEPT !.tool_status = "completed",
                                    !.tool_completed_by = "stopped"]
            /\ last_event' = [op |-> "cont_stop_waiting", req |-> r, cp |-> c, res |-> "ok"]
       ELSE /\ UNCHANGED cont
            /\ last_event' = [op |-> "cont_stop_waiting", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContCompleteRequest ==
    /\ EnableContinuation
    /\ ~EnableTurnExecution
    /\ cont.active_req # 0
    /\ cont.dispatch \in {"none", "admitted"}
    /\ cont.checkpoint = 0 \/ cont.tool_status = "completed"
    /\ cont.transcript_id < MaxTranscriptId
    /\ cont' = [cont EXCEPT !.active_req = 0,
                            !.checkpoint = 0,
                            !.tool_status = "none",
                            !.tool_was_admitted = FALSE,
                            !.tool_completed_by = "none",
                            !.dispatch = "none",
                            !.cleanup_bag = @ \cup HeldContinuationHandles,
                            !.dispatch_handle = 0,
                            !.transcript_id = @ + 1,
                            !.has_boundaries = TRUE]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContCancelRequest ==
    /\ EnableContinuation
    /\ ~EnableTurnExecution
    /\ cont.active_req # 0
    /\ cont.ops < MaxContOps
    /\ cont' = [cont EXCEPT !.active_req = 0,
                            !.dispatch = "none",
                            !.cleanup_bag = @ \cup HeldContinuationHandles,
                            !.dispatch_handle = 0,
                            !.ops = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContReconcileSettle ==
    /\ EnableContinuation
    /\ cont.active_req = 0
    /\ cont.checkpoint # 0
    /\ cont.tool_status \in {"pending", "admitted"}
    /\ cont' = [cont EXCEPT !.tool_status = "completed",
                            !.tool_completed_by = "reconciled",
                            !.dispatch = "none"]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContReconcileCommit ==
    /\ EnableContinuation
    /\ cont.active_req = 0
    /\ cont.checkpoint # 0
    /\ cont.tool_status = "completed"
    /\ cont.transcript_id < MaxTranscriptId
    /\ cont' = [cont EXCEPT !.checkpoint = 0,
                            !.tool_status = "none",
                            !.tool_was_admitted = FALSE,
                            !.tool_completed_by = "none",
                            !.dispatch = "none",
                            !.transcript_id = @ + 1,
                            !.has_boundaries = TRUE]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContCompleteExternal(tid) ==
    /\ EnableContinuation
    /\ tid \in ContTidProbes
    /\ tid <= MaxTranscriptId
    /\ IF cont.checkpoint # 0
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
                                              !.ops = @ + 1]
                      /\ last_event' = [op |-> "cont_complete_external", tid |-> tid, res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContBranchOp ==
    /\ EnableContinuation
    /\ IF cont.active_req = 0 /\ cont.checkpoint = 0
       THEN /\ cont.ops < MaxContOps
            /\ cont' = [cont EXCEPT !.branch_gen = @ + 1,
                                    !.ops = @ + 1]
            /\ last_event' = [op |-> "cont_branch", res |-> "ok"]
       ELSE /\ UNCHANGED cont
            /\ last_event' = [op |-> "cont_branch", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContReplaceMessages(non_empty) ==
    /\ EnableContinuation
    /\ non_empty \in BOOLEAN
    /\ IF cont.active_req # 0 \/ cont.checkpoint # 0 \/ cont.dispatch # "none"
          \/ (EnableTurnExecution /\ turn.phase \notin {"idle", "stopped", "failure"})
       THEN /\ UNCHANGED cont
            /\ last_event' = [op |-> "cont_replace_messages", res |-> "rejected_active"]
       ELSE /\ cont.ops < MaxContOps
            /\ cont' = [cont EXCEPT !.has_boundaries = IF non_empty
                                                      THEN cont.has_boundaries
                                                      ELSE IF DropEmptyBoundary THEN FALSE ELSE cont.has_boundaries,
                                    !.ops = @ + 1]
            /\ last_event' = [op |-> "cont_replace_messages", non_empty |-> non_empty, res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stopped, session_stops>>

ContinuationActions ==
    EnableContinuation /\
        ( \/ ContBeginRequest
          \/ ContResumeDispatch
          \/ \E out \in {"admitted", "refused"} : ContAssessDispatch(out)
          \/ ContFinishRefused
          \/ \E h \in (cont.live_handles \cup {0}) : ContDispatchWorkerDown(h)
          \/ ContDrainCleanup
          \/ ContCheckpointToolGroup
          \/ \E r \in ContReqProbes, c \in ContCpProbes : ContAdmitToolEffect(r, c)
          \/ \E r \in ContReqProbes, c \in ContCpProbes : ContCompleteToolEffect(r, c)
          \/ \E r \in ContReqProbes, c \in ContCpProbes : ContCancelUnadmittedTool(r, c)
          \/ \E r \in ContReqProbes, c \in ContCpProbes : ContStopWaitingTool(r, c)
          \/ ContCompleteRequest
          \/ ContCancelRequest
          \/ ContReconcileSettle
          \/ ContReconcileCommit
          \/ \E tid \in ContTidProbes : ContCompleteExternal(tid)
          \/ ContBranchOp
          \/ \E ne \in BOOLEAN : ContReplaceMessages(ne) )

\* ---------------------------------------------------------------------------
\* 5a. JobLedger Actions
\* ---------------------------------------------------------------------------

EvictableJobs ==
    {j \in JobSlots : jobs.status[j] \in {"settled", "interrupted"} /\ jobs.notice[j] # "pending"}

OldestEvictableJob ==
    CHOOSE j \in EvictableJobs : \A k \in EvictableJobs : jobs.seq[j] <= jobs.seq[k]

JobHasPendingNotice == {j \in JobSlots : jobs.status[j] \in {"settled", "interrupted"} /\ jobs.notice[j] = "pending"}

JobDecodeAccepts(rc, dup, ended_waiting, non_svc_ready, fg_unnamed_pending, svc_fg) ==
    /\ rc <= MaxRunningJobs
    /\ ~dup
    /\ ~ended_waiting
    /\ ~non_svc_ready
    /\ ~fg_unnamed_pending
    /\ ~svc_fg

JobAdmit(svc, wait_ready) ==
    /\ EnableJobLedger
    /\ ~session_stopped
    /\ svc \in (JobServices \cup {"none"})
    /\ wait_ready \in BOOLEAN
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
                             mon == FreshNatId(jobs.live_monitors)
                         IN /\ jobs' = [jobs EXCEPT !.status[slot] = "running",
                                                    !.services[slot] = svc,
                                                    !.mode[slot] = IF svc # "none" THEN "background" ELSE "foreground",
                                                    !.readiness[slot] = IF svc # "none" /\ wait_ready THEN "waiting" ELSE "none",
                                                    !.seq[slot] = jobs.next_seq,
                                                    !.notice[slot] = "none",
                                                    !.epoch[slot] = jobs.cur_epoch,
                                                    !.admissions[slot] = mon,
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

JobReadiness(j, ep, outcome) ==
    /\ EnableJobLedger
    /\ j \in JobSlots
    /\ ep \in ({0, jobs.cur_epoch} \cup (IF jobs.epoch[j] # 0 THEN {jobs.epoch[j]} ELSE {}))
    /\ outcome \in {"ready", "timed_out"}
    /\ IF /\ jobs.status[j] = "running"
          /\ jobs.services[j] # "none"
          /\ jobs.readiness[j] = "waiting"
          /\ ep = jobs.epoch[j]
       THEN /\ jobs' = [jobs EXCEPT !.readiness[j] = outcome]
            /\ last_event' = [op |-> "job_readiness", ep |-> ep, res |-> "ok"]
       ELSE /\ UNCHANGED jobs
            /\ last_event' = [op |-> "job_readiness", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, cont, child, sub, turn, session_stopped, session_stops>>

JobSettle(j, ep) ==
    /\ EnableJobLedger
    /\ j \in JobSlots
    /\ ep \in ({0, jobs.cur_epoch} \cup (IF jobs.epoch[j] # 0 THEN {jobs.epoch[j]} ELSE {}))
    /\ IF jobs.status[j] = "running" /\ ep = jobs.epoch[j]
       THEN /\ jobs' = [jobs EXCEPT !.status[j] = "settled",
                                    !.readiness[j] = IF jobs.readiness[j] = "waiting" THEN "timed_out" ELSE jobs.readiness[j],
                                    !.notice[j] = IF jobs.services[j] # "none" \/ jobs.mode[j] = "background" THEN "pending" ELSE "none",
                                    !.cleanup_bag = @ \cup (IF jobs.admissions[j] # 0 THEN {jobs.admissions[j]} ELSE {}),
                                    !.admissions[j] = 0]
            /\ last_event' = NoEvent
       ELSE /\ UNCHANGED jobs
            /\ last_event' = [op |-> "job_settle", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, cont, child, sub, turn, session_stopped, session_stops>>

JobEpochBump ==
    /\ EnableJobLedger
    /\ ~session_stopped
    /\ jobs.cur_epoch < MaxJobEpochs
    /\ jobs' = [jobs EXCEPT !.cur_epoch = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, child, sub, turn, session_stopped, session_stops>>

CanWakeTurn ==
    /\ ~session_stopped
    /\ EnableTurnExecution
    /\ turn.phase \in {"idle", "stopped", "failure"}
    /\ turn.queued < MaxQueuedMsgs
    /\ turn.starts < MaxTurnStarts
    /\ (~EnableContinuation \/ (cont.active_req = 0 /\ cont.checkpoint = 0 /\ cont.reqs + turn.queued < MaxContReqs /\ cont.transcript_id < MaxTranscriptId))

JobDeliverNotice(j) ==
    /\ EnableJobLedger
    /\ j \in JobSlots
    /\ jobs.status[j] \in {"settled", "interrupted"}
    /\ jobs.notice[j] = "pending"
    /\ IF \A k \in JobHasPendingNotice : jobs.seq[j] <= jobs.seq[k]
       THEN /\ jobs' = [jobs EXCEPT !.notice[j] = "delivered"]
            /\ IF CanWakeTurn
               THEN /\ turn' = [turn EXCEPT !.queued = @ + 1, !.starts = @ + 1]
                    /\ IF EnableSubscriberLifecycle /\ sub.reclaim_timer # 0
                       THEN sub' = [sub EXCEPT !.cleanup_bag = @ \cup {sub.reclaim_timer}, !.reclaim_timer = 0]
                       ELSE UNCHANGED sub
               ELSE UNCHANGED <<turn, sub>>
            /\ last_event' = [op |-> "job_deliver_notice", res |-> "ok"]
       ELSE /\ UNCHANGED <<jobs, turn, sub>>
            /\ last_event' = [op |-> "job_deliver_notice", slot |-> j, res |-> "out_of_order"]
    /\ UNCHANGED <<prov, pers, conn, cont, child, session_stopped, session_stops>>

JobRestore ==
    /\ EnableJobLedger
    /\ ~session_stopped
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
        ( \/ \E svc \in (JobServices \cup {"none"}), wr \in BOOLEAN : (svc = "none" => ~wr) /\ JobAdmit(svc, wr)
          \/ \E j \in JobSlots : JobBackground(j)
          \/ \E j \in JobSlots : \E ep \in ({0, jobs.cur_epoch} \cup (IF jobs.epoch[j] # 0 THEN {jobs.epoch[j]} ELSE {})), out \in {"ready", "timed_out"} :
                 JobReadiness(j, ep, out)
          \/ \E j \in JobSlots : \E ep \in ({0, jobs.cur_epoch} \cup (IF jobs.epoch[j] # 0 THEN {jobs.epoch[j]} ELSE {})) :
                 JobSettle(j, ep)
          \/ JobEpochBump
          \/ \E j \in JobSlots : JobDeliverNotice(j)
          \/ JobRestore
          \/ \E snap \in JobDecodeSnapshots : JobDecodeCandidate(snap[1], snap[2], snap[3], snap[4], snap[5], snap[6])
          \/ JobDrainCleanup )

\* ---------------------------------------------------------------------------
\* 5b. ChildLedger & Children Actions
\* ---------------------------------------------------------------------------

EvictableChildren ==
    {c \in ChildSlots : child.status[c] \in {"ended_ok", "ended_failed"} /\ child.pending_notices[c] = 0 /\ child.waiters[c] = 0}

OldestEvictableChild ==
    CHOOSE c \in EvictableChildren : \A d \in EvictableChildren : child.seq[c] <= child.seq[d]

ChildAdmit ==
    /\ EnableChildLedger
    /\ ~session_stopped
    /\ child.admits < MaxChildAdmits
    /\ ((\E c \in ChildSlots : child.status[c] = "absent") \/ EvictableChildren # {})
    /\ LET slot ==
           IF \E c \in ChildSlots : child.status[c] = "absent"
           THEN CHOOSE c \in ChildSlots : child.status[c] = "absent"
           ELSE OldestEvictableChild
           evicted_mon == IF child.monitors[slot] # 0 THEN {child.monitors[slot]} ELSE {}
       IN /\ child' = [child EXCEPT !.status[slot] = "queued",
                                    !.seq[slot] = child.next_seq,
                                    !.runner[slot] = 0,
                                    !.session[slot] = FALSE,
                                    !.pending_notices[slot] = 0,
                                    !.waiters[slot] = 0,
                                    !.monitors[slot] = 0,
                                    !.waiter_timers[slot] = {},
                                    !.cleanup_bag = @ \cup evicted_mon,
                                    !.next_seq = @ + 1,
                                    !.admits = @ + 1]
          /\ last_event' = NoEvent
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
       THEN LET m == FreshNatId(child.live_resources)
            IN /\ child' = [child EXCEPT !.runner[c] = r,
                                         !.monitors[c] = m,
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

ChildSettle(c, r, ok) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ r \in Runners
    /\ ok \in BOOLEAN
    /\ IF child.status[c] = "running" /\ child.runner[c] = r /\ r \in child.active_runners
       THEN LET retired_mon == IF ~ok /\ child.monitors[c] # 0 THEN {child.monitors[c]} ELSE {}
            IN /\ child' = [child EXCEPT !.status[c] = IF ok THEN "ended_ok" ELSE "ended_failed",
                                         !.pending_notices[c] = @ + 1,
                                         !.waiters[c] = 0,
                                         !.waiter_timers[c] = {},
                                         !.session[c] = ok,
                                         !.runner[c] = IF ok THEN r ELSE 0,
                                         !.monitors[c] = IF ok THEN @ ELSE 0,
                                         !.cleanup_bag = @ \cup child.waiter_timers[c] \cup retired_mon]
               /\ last_event' = NoEvent
       ELSE /\ UNCHANGED child
            /\ last_event' = [op |-> "child_settle", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stopped, session_stops>>

ChildDeliverNotice(c) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ child.pending_notices[c] > 0
    /\ child' = [child EXCEPT !.pending_notices[c] = @ - 1]
    /\ IF CanWakeTurn
       THEN /\ turn' = [turn EXCEPT !.queued = @ + 1, !.starts = @ + 1]
            /\ IF EnableSubscriberLifecycle /\ sub.reclaim_timer # 0
               THEN sub' = [sub EXCEPT !.cleanup_bag = @ \cup {sub.reclaim_timer}, !.reclaim_timer = 0]
               ELSE UNCHANGED sub
       ELSE UNCHANGED <<turn, sub>>
    /\ last_event' = [op |-> "child_deliver_notice", res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, session_stopped, session_stops>>

ChildFollowUp(c) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ IF ~session_stopped /\ child.status[c] \in {"ended_ok", "ended_failed"} /\ child.session[c] /\ child.runner[c] \in child.active_runners
       THEN /\ child.follow_ups < MaxChildFollowUps
            /\ child' = [child EXCEPT !.status[c] = "queued",
                                      !.seq[c] = IF EnforceChildFIFORequeue THEN child.next_seq ELSE @,
                                      !.next_seq = IF EnforceChildFIFORequeue THEN @ + 1 ELSE @,
                                      !.follow_ups = @ + 1]
            /\ last_event' = NoEvent
       ELSE /\ UNCHANGED child
            /\ last_event' = [op |-> "child_follow_up", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stopped, session_stops>>

ChildCancelQueued(c) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ child.cancels < MaxChildCancels
    /\ child.status[c] = "queued"
    /\ LET retired_mon == IF child.monitors[c] # 0 THEN {child.monitors[c]} ELSE {}
       IN /\ child' = [child EXCEPT !.status[c] = "ended_failed",
                                    !.runner[c] = 0,
                                    !.session[c] = FALSE,
                                    !.waiters[c] = 0,
                                    !.waiter_timers[c] = {},
                                    !.monitors[c] = 0,
                                    !.cleanup_bag = @ \cup child.waiter_timers[c] \cup retired_mon,
                                    !.cancels = @ + 1]
          /\ last_event' = [op |-> "child_cancel_queued", res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stopped, session_stops>>

ChildFailStart(c) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ IF ~session_stopped /\ child.status[c] = "queued" /\ child.runner[c] = 0
       THEN /\ child' = [child EXCEPT !.status[c] = "ended_failed",
                                    !.runner[c] = 0,
                                    !.session[c] = FALSE,
                                    !.waiters[c] = 0,
                                    !.waiter_timers[c] = {},
                                    !.cleanup_bag = @ \cup child.waiter_timers[c],
                                    !.pending_notices[c] = @ + 1]
            /\ last_event' = [op |-> "child_fail_start", res |-> "ok"]
       ELSE /\ UNCHANGED child
            /\ last_event' = [op |-> "child_fail_start", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stopped, session_stops>>

ChildWait(c) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ IF ~session_stopped /\ child.status[c] \in {"queued", "running"}
       THEN /\ child.waiters[c] < MaxChildWaiters
            /\ LET t == FreshNatId(child.live_resources)
               IN /\ child' = [child EXCEPT !.waiters[c] = @ + 1,
                                            !.waiter_timers[c] = @ \cup {t},
                                            !.live_resources = @ \cup {t}]
                  /\ last_event' = NoEvent
       ELSE /\ UNCHANGED child
            /\ last_event' = [op |-> "child_wait", res |-> "immediate_ended"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stopped, session_stops>>

ChildWaitTimeout(c) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ child.waiters[c] > 0
    /\ LET t == CHOOSE id \in child.waiter_timers[c] : TRUE
       IN /\ child' = [child EXCEPT !.waiters[c] = @ - 1,
                                    !.waiter_timers[c] = @ \ {t},
                                    !.live_resources = @ \ {t}]
          /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stopped, session_stops>>

ChildRunnerDown(r) ==
    /\ EnableChildLedger
    /\ r \in child.active_runners
    /\ child.runner_crashes < MaxRunnerCrashes
    /\ LET affected == {c \in ChildSlots : child.runner[c] = r}
           lost_mons == {child.monitors[c] : c \in {x \in affected : child.monitors[x] # 0}}
           lost_timers == UNION {child.waiter_timers[c] : c \in affected}
       IN child' = [child EXCEPT
              !.active_runners = @ \ {r},
              !.status = [c \in ChildSlots |->
                  IF child.runner[c] = r /\ child.status[c] \in {"queued", "running"}
                  THEN "ended_failed" ELSE child.status[c]],
              !.pending_notices = [c \in ChildSlots |->
                  IF child.runner[c] = r /\ child.status[c] \in {"queued", "running"}
                  THEN child.pending_notices[c] + 1 ELSE child.pending_notices[c]],
              !.waiters = [c \in ChildSlots |->
                  IF child.runner[c] = r THEN 0 ELSE child.waiters[c]],
              !.waiter_timers = [c \in ChildSlots |->
                  IF child.runner[c] = r THEN {} ELSE child.waiter_timers[c]],
              !.runner = [c \in ChildSlots |->
                  IF child.runner[c] = r THEN 0 ELSE child.runner[c]],
              !.monitors = [c \in ChildSlots |->
                  IF child.runner[c] = r THEN 0 ELSE child.monitors[c]],
              !.session = [c \in ChildSlots |->
                  IF child.runner[c] = r THEN FALSE ELSE child.session[c]],
              !.cleanup_bag = @ \cup lost_timers,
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
          \/ \E c \in child_running, r \in Runners, ok \in BOOLEAN : ChildSettle(c, r, ok)
          \/ \E c \in ChildSlots : ChildDeliverNotice(c)
          \/ \E c \in ChildSlots : ChildFollowUp(c)
          \/ \E c \in ChildSlots : ChildCancelQueued(c)
          \/ \E c \in ChildSlots : ChildFailStart(c)
          \/ \E c \in ChildSlots : ChildWait(c)
          \/ \E c \in ChildSlots : ChildWaitTimeout(c)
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
                 /\ LET m == FreshNatId(sub.live_resources)
                        cancel_reclaim == IF sub.reclaim_timer # 0 THEN {sub.reclaim_timer} ELSE {}
                    IN /\ sub' = [sub EXCEPT !.role[c] = "editor_reserved",
                                            !.support_questions[c] = FALSE,
                                            !.monitors[c] = m,
                                            !.reclaim_timer = 0,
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
                 /\ LET m == FreshNatId(sub.live_resources)
                        cancel_reclaim == IF sub.reclaim_timer # 0 THEN {sub.reclaim_timer} ELSE {}
                    IN /\ sub' = [sub EXCEPT !.role[c] = "observer",
                                            !.support_questions[c] = sq,
                                            !.monitors[c] = m,
                                            !.reclaim_timer = 0,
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

CancelOrphanInteractionEffect(nextSub) ==
    IF EnableTurnExecution /\ turn.interaction = "pending" /\ ~HasQuestionOwnerState(nextSub)
    THEN turn' = [turn EXCEPT !.interaction = "none"]
    ELSE UNCHANGED turn

\* Pending interactions remain durable across temporary subscriber disconnect or question-access updates so reconnecting drivers can resolve them; only SubStop cancels them via CancelOrphanInteractionEffect.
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
    /\ sub' = [sub EXCEPT !.role[c] = "none",
                          !.support_questions[c] = FALSE,
                          !.cleanup_bag = @ \cup {sub.monitors[c]},
                          !.monitors[c] = 0]
    /\ IF EnableConnection /\ conn.op = "pending" /\ conn.owner = c
       THEN conn' = [conn EXCEPT !.op = "cancelled",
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
    /\ sub' = [sub EXCEPT !.role[c] = "none",
                          !.support_questions[c] = FALSE,
                          !.live_resources = @ \ {sub.monitors[c]},
                          !.monitors[c] = 0]
    /\ IF EnableConnection /\ conn.op = "pending" /\ conn.owner = c
       THEN conn' = [conn EXCEPT !.op = "cancelled",
                                  !.cleanup_bag = @ \cup conn.handles,
                                  !.admission = 0,
                                  !.worker = 0,
                                  !.owner = 0,
                                  !.handles = {}]
       ELSE UNCHANGED conn
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, cont, jobs, child, turn, session_stopped, session_stops>>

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
                      /\ LET t == FreshNatId(sub.live_resources)
                         IN /\ sub' = [sub EXCEPT !.reclaim_timer = t,
                                                 !.live_resources = @ \cup {t},
                                                 !.ops = @ + 1]
                            /\ last_event' = [op |-> "sub_schedule_reclaim", res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, turn, session_stopped, session_stops>>

SubReclaimDue(tok) ==
    /\ EnableSubscriberLifecycle
    /\ tok \in SubReclaimTokens
    /\ IF ~session_stopped /\ tok = sub.reclaim_timer /\ sub.reclaim_timer # 0 /\ SubAttachments = {} /\ SubReservations = {} /\ TurnReclaimable
       THEN /\ sub' = [sub EXCEPT !.reclaim_timer = 0,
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
                       !.cleanup_bag = @ \cup HeldSubResources]

SubStop ==
    /\ EnableSubscriberLifecycle
    /\ ~session_stopped
    /\ sub.ops < MaxSubOps
    /\ (SubAttachments # {} \/ SubReservations # {} \/ sub.reclaim_timer # 0)
    /\ LET nextSub == [sub EXCEPT !.role = [c \in Clients |-> "none"],
                                  !.support_questions = [c \in Clients |-> FALSE],
                                  !.monitors = [c \in Clients |-> 0],
                                  !.reclaim_timer = 0,
                                  !.cleanup_bag = @ \cup HeldSubResources,
                                  !.ops = @ + 1]
       IN /\ sub' = nextSub
          /\ CancelOrphanInteractionEffect(nextSub)
    /\ IF EnableConnection /\ conn.op = "pending"
       THEN conn' = [conn EXCEPT !.op = "cancelled",
                                  !.cleanup_bag = @ \cup conn.handles,
                                  !.admission = 0,
                                  !.worker = 0,
                                  !.owner = 0,
                                  !.handles = {}]
       ELSE UNCHANGED conn
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, cont, jobs, child, session_stopped, session_stops>>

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
          \/ SubScheduleReclaim
          \/ \E tok \in SubReclaimTokens : SubReclaimDue(tok)
          \/ SubStop
          \/ SubDrainCleanup )

\* ---------------------------------------------------------------------------
\* 5d. TurnExecution Actions (Coupled with Continuation & Subscriber Reclaim)
\* ---------------------------------------------------------------------------

ClearReclaimTimerEffect ==
    IF EnableSubscriberLifecycle /\ sub.reclaim_timer # 0
    THEN sub' = [sub EXCEPT !.cleanup_bag = @ \cup {sub.reclaim_timer}, !.reclaim_timer = 0]
    ELSE UNCHANGED sub

TurnBegin ==
    /\ EnableTurnExecution
    /\ IF session_stopped
       THEN /\ UNCHANGED <<turn, cont, sub>>
            /\ last_event' = [op |-> "turn_begin", res |-> "session_stopped"]
       ELSE IF turn.phase \notin {"idle", "stopped", "failure"}
            THEN /\ UNCHANGED <<turn, cont, sub>>
                 /\ last_event' = [op |-> "turn_begin", res |-> "rejected_phase"]
            ELSE IF EnableContinuation /\ cont.checkpoint # 0
                 THEN /\ UNCHANGED <<turn, cont, sub>>
                      /\ last_event' = [op |-> "turn_begin", res |-> "effect_reconciliation_required"]
                 ELSE IF EnableContinuation /\ cont.active_req # 0
                      THEN /\ UNCHANGED <<turn, cont, sub>>
                           /\ last_event' = [op |-> "turn_begin", res |-> "rejected_busy"]
                      ELSE /\ turn.starts < MaxTurnStarts
                           /\ (~EnableContinuation \/ cont.reqs + turn.queued < MaxContReqs)
                           /\ turn' = [turn EXCEPT !.phase = "admitting", !.starts = @ + 1]
                           /\ IF EnableContinuation
                              THEN LET req == cont.reqs + 1
                                       h == FreshNatId(cont.live_handles)
                                   IN cont' = [cont EXCEPT !.active_req = req,
                                                           !.dispatch = "assessing",
                                                           !.dispatch_handle = h,
                                                           !.live_handles = @ \cup {h},
                                                           !.reqs = req]
                              ELSE UNCHANGED cont
                           /\ ClearReclaimTimerEffect
                           /\ last_event' = [op |-> "turn_begin", res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, session_stopped, session_stops>>

TurnDispatchResolve(outcome) ==
    /\ EnableTurnExecution
    /\ ~EnableContinuation
    /\ turn.phase = "admitting"
    /\ outcome \in {"admitted", "refused"}
    /\ turn' = [turn EXCEPT !.phase = IF outcome = "admitted" THEN "starting" ELSE "stopped",
                            !.auto_approve = IF outcome = "refused" THEN FALSE ELSE @]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, sub, session_stopped, session_stops>>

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

TurnRequestInteraction ==
    /\ EnableTurnExecution
    /\ ~session_stopped
    /\ turn.phase \in {"thinking", "tool_execution"}
    /\ turn.interaction = "none"
    /\ turn.ops < MaxTurnOps
    /\ IF turn.auto_approve
       THEN /\ turn' = [turn EXCEPT !.ops = @ + 1]
            /\ last_event' = [op |-> "turn_request_interaction", res |-> "auto_approved"]
       ELSE IF EnableSubscriberLifecycle /\ ~HasQuestionOwner
            THEN /\ UNCHANGED turn
                 /\ last_event' = [op |-> "turn_request_interaction", res |-> "no_question_owner"]
            ELSE /\ turn' = [turn EXCEPT !.interaction = "pending", !.ops = @ + 1]
                 /\ last_event' = [op |-> "turn_request_interaction", res |-> "pending"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, sub, session_stopped, session_stops>>

TurnResolveInteraction(c) ==
    /\ EnableTurnExecution
    /\ turn.interaction = "pending"
    /\ c \in Clients
    /\ IF EnableSubscriberLifecycle /\ ~IsQuestionOwner(c)
       THEN /\ UNCHANGED turn
            /\ last_event' = [op |-> "turn_resolve_interaction", caller |-> c, res |-> "not_question_owner"]
       ELSE /\ turn' = [turn EXCEPT !.interaction = "none"]
            /\ last_event' = [op |-> "turn_resolve_interaction", caller |-> c, res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, sub, session_stopped, session_stops>>

\* Provider AgentEnd atomically retires an orphaned pending interaction on turn completion while TurnBeginCompletion strictly rejects pending interactions.
TurnCompleteRetiringInteraction ==
    /\ EnableTurnExecution
    /\ turn.phase \in {"thinking", "tool_execution"}
    /\ turn.active_tools = 0
    /\ turn.interaction = "pending"
    /\ (~EnableContinuation \/ (~(cont.checkpoint # 0 /\ cont.tool_status \in {"pending", "admitted"}) /\ cont.dispatch \notin {"assessing", "refused"}))
    /\ turn' = [turn EXCEPT !.phase = "completing", !.interaction = "none"]
    /\ last_event' = [op |-> "turn_complete_retiring_interaction", res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, sub, session_stopped, session_stops>>

TurnToolStarted ==
    /\ EnableTurnExecution
    /\ IF EnforceTurnInteractionGuard /\ turn.interaction = "pending"
       THEN /\ UNCHANGED <<turn, cont>>
            /\ last_event' = [op |-> "turn_tool_started", res |-> "blocked_interaction_pending"]
       ELSE IF turn.phase \notin {"thinking", "tool_execution", "completing"}
            THEN /\ UNCHANGED <<turn, cont>>
                 /\ last_event' = [op |-> "turn_tool_started", res |-> "rejected_phase"]
            ELSE IF EnableContinuation /\ (cont.active_req = 0 \/ cont.dispatch # "admitted" \/ (cont.checkpoint # 0 /\ cont.tool_status \in {"pending", "admitted"}))
                 THEN /\ UNCHANGED <<turn, cont>>
                      /\ last_event' = [op |-> "turn_tool_started", res |-> "rejected_continuation"]
                 ELSE /\ turn.active_tools < MaxTurnTools
                      /\ turn.ops < MaxTurnOps
                      /\ turn' = [turn EXCEPT !.phase = "tool_execution", !.active_tools = @ + 1, !.ops = @ + 1]
                      /\ IF EnableContinuation /\ (cont.checkpoint = 0 \/ cont.tool_status = "completed")
                         THEN cont' = [cont EXCEPT !.checkpoint = @ + 1,
                                                   !.tool_status = "pending",
                                                   !.tool_was_admitted = FALSE,
                                                   !.tool_completed_by = "none",
                                                   !.dispatch = "none",
                                                   !.cleanup_bag = @ \cup HeldContinuationHandles,
                                                   !.dispatch_handle = 0]
                         ELSE UNCHANGED cont
                      /\ last_event' = [op |-> "turn_tool_started", res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, session_stopped, session_stops>>

TurnToolCompleted ==
    /\ EnableTurnExecution
    /\ turn.phase = "tool_execution"
    /\ turn.active_tools > 0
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
                 ELSE IF EnableContinuation /\ cont.checkpoint # 0 /\ cont.tool_status \in {"pending", "admitted"}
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
    /\ (~EnableContinuation \/ (cont.active_req # 0 /\ cont.dispatch \in {"none", "admitted"} /\ cont.transcript_id < MaxTranscriptId /\ (cont.checkpoint = 0 \/ cont.tool_status = "completed")))
    /\ turn' = [turn EXCEPT !.phase = "idle", !.auto_approve = FALSE]
    /\ IF EnableContinuation
       THEN cont' = [cont EXCEPT !.active_req = 0,
                                !.checkpoint = 0,
                                !.tool_status = "none",
                                !.tool_was_admitted = FALSE,
                                !.tool_completed_by = "none",
                                !.dispatch = "none",
                                !.cleanup_bag = @ \cup HeldContinuationHandles,
                                !.dispatch_handle = 0,
                                !.transcript_id = @ + 1,
                                !.has_boundaries = TRUE]
       ELSE UNCHANGED cont
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, session_stopped, session_stops>>

TurnStop ==
    /\ EnableTurnExecution
    /\ ~session_stopped
    /\ turn.phase \in {"admitting", "starting", "thinking", "tool_execution", "completing"}
    /\ turn.ops < MaxTurnOps
    /\ turn' = [turn EXCEPT !.phase = "stopped", !.active_tools = 0, !.interaction = "none", !.auto_approve = FALSE, !.ops = @ + 1]
    /\ IF EnableContinuation /\ cont.active_req # 0
       THEN ContCancelRequestEffect
       ELSE UNCHANGED cont
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, session_stopped, session_stops>>

TurnFail ==
    /\ EnableTurnExecution
    /\ ~session_stopped
    /\ turn.phase \in {"admitting", "starting", "thinking", "tool_execution", "completing"}
    /\ turn.ops < MaxTurnOps
    /\ turn' = [turn EXCEPT !.phase = "failure", !.active_tools = 0, !.interaction = "none", !.auto_approve = FALSE, !.ops = @ + 1]
    /\ IF EnableContinuation /\ cont.active_req # 0
       THEN ContCancelRequestEffect
       ELSE UNCHANGED cont
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, session_stopped, session_stops>>

TurnQueueMessage ==
    /\ EnableTurnExecution
    /\ ~session_stopped
    /\ turn.queued < MaxQueuedMsgs
    /\ turn.starts < MaxTurnStarts
    /\ (~EnableContinuation \/ cont.reqs + turn.queued < MaxContReqs)
    /\ turn' = [turn EXCEPT !.queued = @ + 1, !.starts = @ + 1]
    /\ ClearReclaimTimerEffect
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, session_stopped, session_stops>>

TurnSendQueuedNow ==
    /\ EnableTurnExecution
    /\ IF session_stopped
       THEN /\ UNCHANGED <<turn, cont, sub>>
            /\ last_event' = [op |-> "turn_send_queued_now", res |-> "session_stopped"]
       ELSE IF turn.phase \notin {"idle", "stopped", "failure"}
            THEN /\ UNCHANGED <<turn, cont, sub>>
                 /\ last_event' = [op |-> "turn_send_queued_now", res |-> "blocked_active_phase"]
            ELSE IF turn.queued = 0
                 THEN /\ UNCHANGED <<turn, cont, sub>>
                      /\ last_event' = [op |-> "turn_send_queued_now", res |-> "empty"]
                 ELSE IF EnableContinuation /\ (cont.active_req # 0 \/ cont.checkpoint # 0)
                      THEN /\ UNCHANGED <<turn, cont, sub>>
                           /\ last_event' = [op |-> "turn_send_queued_now", res |-> "blocked_continuation"]
                      ELSE /\ (~EnableContinuation \/ cont.reqs < MaxContReqs)
                           /\ turn' = [turn EXCEPT !.queued = @ - 1, !.phase = "admitting"]
                           /\ IF EnableContinuation
                              THEN LET req == cont.reqs + 1
                                       h == FreshNatId(cont.live_handles)
                                   IN cont' = [cont EXCEPT !.active_req = req,
                                                           !.dispatch = "assessing",
                                                           !.dispatch_handle = h,
                                                           !.live_handles = @ \cup {h},
                                                           !.reqs = req]
                              ELSE UNCHANGED cont
                           /\ ClearReclaimTimerEffect
                           /\ last_event' = [op |-> "turn_send_queued_now", res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, session_stopped, session_stops>>

TurnExecutionActions ==
    EnableTurnExecution /\
        ( \/ TurnBegin
          \/ \E out \in {"admitted", "refused"} : TurnDispatchResolve(out)
          \/ TurnStreamStart
          \/ \E b \in BOOLEAN : TurnSetAutoApprove(b)
          \/ TurnRequestInteraction
          \/ \E c \in Clients : TurnResolveInteraction(c)
          \/ TurnCompleteRetiringInteraction
          \/ TurnToolStarted
          \/ TurnToolCompleted
          \/ TurnBeginCompletion
          \/ TurnFinishCompletion
          \/ TurnStop
          \/ TurnFail
          \/ TurnQueueMessage
          \/ TurnSendQueuedNow )

\* ---------------------------------------------------------------------------
\* 6. Coordinated Session Teardown & Quiescence
\* ---------------------------------------------------------------------------

SessionStop ==
    /\ ~session_stopped
    /\ session_stops < MaxSessionStops
    /\ (EnableProvider /\ (prov.phase # "stopped" \/ prov.failed \/ prov.retry_attempts > 0))
       \/ (EnablePersistence /\ (pers.timer # 0 \/ pers.dirty \/ pers.saving))
       \/ (EnableConnection /\ conn.op # "none")
       \/ (EnableContinuation /\ (cont.active_req # 0 \/ cont.checkpoint # 0))
       \/ (EnableJobLedger /\ (job_running # {} \/ JobHasPendingNotice # {}))
       \/ (EnableChildLedger /\ \E c \in ChildSlots : child.status[c] \in {"queued", "running"} \/ child.pending_notices[c] > 0 \/ child.waiters[c] > 0)
       \/ (EnableSubscriberLifecycle /\ (SubAttachments # {} \/ SubReservations # {} \/ sub.reclaim_timer # 0))
       \/ (EnableTurnExecution /\ (turn.phase \notin {"idle", "stopped", "failure"} \/ turn.active_tools > 0 \/ turn.interaction # "none" \/ turn.queued > 0 \/ turn.auto_approve))
    /\ IF EnableProvider THEN ProviderStopEffect ELSE UNCHANGED prov
    /\ IF EnablePersistence THEN PersistCancelEffect ELSE UNCHANGED pers
    /\ IF EnableConnection THEN ConnInvalidateEffect ELSE UNCHANGED conn
    /\ IF EnableContinuation /\ cont.active_req # 0 THEN ContCancelRequestEffect ELSE UNCHANGED cont
    /\ IF EnableJobLedger
       THEN IF EnforcePreserveNoticesOnStop
            THEN jobs' = [jobs EXCEPT
                    !.status = [j \in JobSlots |-> IF jobs.status[j] = "running" THEN "interrupted" ELSE jobs.status[j]],
                    !.readiness = [j \in JobSlots |-> IF jobs.status[j] = "running" /\ jobs.readiness[j] = "waiting" THEN "timed_out" ELSE jobs.readiness[j]],
                    !.notice = [j \in JobSlots |-> IF jobs.status[j] = "running" /\ (jobs.services[j] # "none" \/ jobs.mode[j] = "background") THEN "pending" ELSE jobs.notice[j]],
                    !.cleanup_bag = @ \cup HeldJobMonitors,
                    !.admissions = [j \in JobSlots |-> 0]]
            ELSE jobs' = [jobs EXCEPT
                    !.status = [j \in JobSlots |-> IF jobs.status[j] = "running" THEN "interrupted" ELSE jobs.status[j]],
                    !.readiness = [j \in JobSlots |-> IF jobs.status[j] = "running" /\ jobs.readiness[j] = "waiting" THEN "timed_out" ELSE jobs.readiness[j]],
                    !.notice = [j \in JobSlots |-> IF jobs.notice[j] = "pending" \/ (jobs.status[j] = "running" /\ (jobs.services[j] # "none" \/ jobs.mode[j] = "background")) THEN "delivered" ELSE jobs.notice[j]],
                    !.cleanup_bag = @ \cup HeldJobMonitors,
                    !.admissions = [j \in JobSlots |-> 0]]
       ELSE UNCHANGED jobs
    /\ IF EnableChildLedger
       THEN LET active_waiters == UNION {child.waiter_timers[c] : c \in ChildSlots}
                active_mons == HeldChildMonitors
            IN IF EnforcePreserveNoticesOnStop
               THEN child' = [child EXCEPT
                       !.status = [c \in ChildSlots |-> IF child.status[c] \in {"queued", "running"} THEN "ended_failed" ELSE child.status[c]],
                       !.pending_notices = [c \in ChildSlots |-> IF child.status[c] = "running" THEN child.pending_notices[c] + 1 ELSE child.pending_notices[c]],
                       !.runner = [c \in ChildSlots |-> 0],
                       !.session = [c \in ChildSlots |-> FALSE],
                       !.waiters = [c \in ChildSlots |-> 0],
                       !.waiter_timers = [c \in ChildSlots |-> {}],
                       !.monitors = [c \in ChildSlots |-> 0],
                       !.cleanup_bag = @ \cup active_mons \cup active_waiters]
               ELSE child' = [child EXCEPT
                       !.status = [c \in ChildSlots |-> IF child.status[c] \in {"queued", "running"} THEN "ended_failed" ELSE child.status[c]],
                       !.pending_notices = [c \in ChildSlots |-> 0],
                       !.runner = [c \in ChildSlots |-> 0],
                       !.session = [c \in ChildSlots |-> FALSE],
                       !.waiters = [c \in ChildSlots |-> 0],
                       !.waiter_timers = [c \in ChildSlots |-> {}],
                       !.monitors = [c \in ChildSlots |-> 0],
                       !.cleanup_bag = @ \cup active_mons \cup active_waiters]
       ELSE UNCHANGED child
    /\ IF EnableSubscriberLifecycle THEN SubStopEffect ELSE UNCHANGED sub
    /\ IF EnableTurnExecution
       THEN turn' = [turn EXCEPT !.phase = IF @ \in {"idle", "stopped", "failure"} THEN @ ELSE "stopped",
                                 !.active_tools = 0,
                                 !.interaction = "none",
                                 !.auto_approve = FALSE,
                                 !.queued = 0]
       ELSE UNCHANGED turn
    /\ session_stopped' = TRUE
    /\ session_stops' = session_stops + 1
    /\ last_event' = [op |-> "session_stop", res |-> "ok"]

ProviderQuiescent ==
    ~EnableProvider \/
        /\ prov.phase \in {"stopped", "running", "terminal_failure"}
        /\ (prov.phase = "stopped" => ~prov.failed)
        /\ prov.health_timer = 0
        /\ prov.retry_timer = 0
        /\ prov.cleanup_bag = {}
        /\ prov.live_resources = HeldProviderResources

PersistenceQuiescent ==
    ~EnablePersistence \/
        /\ ~pers.dirty
        /\ ~pers.dirty_during_save
        /\ pers.timer = 0
        /\ ~pers.saving
        /\ pers.cleanup_bag = {}
        /\ pers.live_timers = {}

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
        /\ cont.checkpoint = 0
        /\ cont.tool_status = "none"
        /\ cont.dispatch = "none"
        /\ cont.dispatch_handle = 0
        /\ cont.cleanup_bag = {}
        /\ cont.live_handles = {}

JobLedgerQuiescent ==
    ~EnableJobLedger \/
        /\ job_running = {}
        /\ JobHasPendingNotice = {}
        /\ jobs.cleanup_bag = {}
        /\ jobs.live_monitors = {}

ChildLedgerQuiescent ==
    ~EnableChildLedger \/
        /\ \A c \in ChildSlots :
               /\ child.status[c] \notin {"queued", "running"}
               /\ child.pending_notices[c] = 0
               /\ child.waiters[c] = 0
               /\ child.waiter_timers[c] = {}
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
        /\ turn.queued = 0
        /\ ~turn.auto_approve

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
    /\ AllQuiescent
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
    \/ SessionStop
    \/ Quiesce

\* Any step that emits an observable last_event resets the observer to NoEvent on the next step so probes never duplicate downstream state trees.
Next ==
    IF last_event # NoEvent
    THEN ClearLastEvent
    ELSE RawNext

\* ---------------------------------------------------------------------------
\* Fairness & Specification
\* ---------------------------------------------------------------------------

ProviderHealthCheckDueValid ==
    /\ EnableProvider
    /\ ~session_stopped
    /\ prov.phase = "running"
    /\ prov.health_timer # 0
    /\ ProviderHealthCheckDue(prov.health_timer)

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
    /\ pers.enabled
    /\ pers.dirty
    /\ pers.timer = 0
    /\ ~pers.saving
    /\ PersistScheduled

PersistSaveDueValid ==
    /\ EnablePersistence
    /\ pers.enabled
    /\ pers.dirty
    /\ pers.timer # 0
    /\ ~pers.saving
    /\ PersistSaveDue(pers.timer)

ConnResolvePending ==
    /\ EnableConnection
    /\ conn.op = "pending"
    /\ ( \/ (conn.op_target = conn.current_target /\ conn.op_epoch = conn.epoch /\ ConnCommitted(conn.op_ref))
         \/ ConnFailed(conn.op_ref)
         \/ ConnCancel(conn.op_ref) )

ContAssessDispatchValid ==
    /\ EnableContinuation
    /\ cont.active_req # 0
    /\ cont.dispatch = "assessing"
    /\ \E out \in {"admitted", "refused"} : ContAssessDispatch(out)

ContAdmitValid ==
    /\ EnableContinuation
    /\ cont.active_req # 0
    /\ cont.checkpoint # 0
    /\ cont.tool_status = "pending"
    /\ ContAdmitToolEffect(cont.active_req, cont.checkpoint)

ContCompleteToolValid ==
    /\ EnableContinuation
    /\ cont.active_req # 0
    /\ cont.checkpoint # 0
    /\ cont.tool_status = "admitted"
    /\ ContCompleteToolEffect(cont.active_req, cont.checkpoint)

JobSettleValid ==
    /\ EnableJobLedger
    /\ \E j \in JobSlots : jobs.status[j] = "running" /\ JobSettle(j, jobs.epoch[j])

JobDeliverNoticeValid ==
    /\ EnableJobLedger
    /\ JobHasPendingNotice # {}
    /\ LET oldest == CHOOSE j \in JobHasPendingNotice : \A k \in JobHasPendingNotice : jobs.seq[j] <= jobs.seq[k]
       IN JobDeliverNotice(oldest)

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
           /\ \E ok \in BOOLEAN : ChildSettle(c, child.runner[c], ok)

ChildDeliverNoticeValid ==
    /\ EnableChildLedger
    /\ \E c \in ChildSlots : ChildDeliverNotice(c)

SubReclaimDueValid ==
    /\ EnableSubscriberLifecycle
    /\ ~session_stopped
    /\ sub.reclaim_timer # 0
    /\ SubAttachments = {}
    /\ SubReservations = {}
    /\ TurnReclaimable
    /\ SubReclaimDue(sub.reclaim_timer)

TurnResolveInteractionValid ==
    /\ EnableTurnExecution
    /\ turn.interaction = "pending"
    /\ \E c \in Clients : (~EnableSubscriberLifecycle \/ IsQuestionOwner(c)) /\ TurnResolveInteraction(c)

TurnBeginCompletionValid ==
    /\ EnableTurnExecution
    /\ turn.phase \in {"thinking", "tool_execution"}
    /\ turn.active_tools = 0
    /\ turn.interaction = "none"
    /\ (~EnableContinuation \/ (cont.dispatch \in {"none", "admitted"} /\ (cont.checkpoint = 0 \/ cont.tool_status = "completed")))
    /\ TurnBeginCompletion

TurnSendQueuedNowValid ==
    /\ EnableTurnExecution
    /\ ~session_stopped
    /\ turn.phase \in {"idle", "stopped", "failure"}
    /\ turn.queued > 0
    /\ (~EnableContinuation \/ (cont.active_req = 0 /\ cont.checkpoint = 0))
    /\ TurnSendQueuedNow

DrainProgress ==
    \/ (EnableProvider /\
          ( \/ ProviderAttach
            \/ ProviderHealthCheckDueValid
            \/ ProviderRetryValid
            \/ ProviderInstallRetryTimerValid
            \/ ProviderRetryDueValid
            \/ ProviderDrainCleanup ))
    \/ (EnablePersistence /\
          ( \/ PersistScheduleValid
            \/ PersistSaveDueValid
            \/ PersistSaved
            \/ PersistDrainCleanup ))
    \/ (EnableConnection /\
          ( \/ ConnResolvePending
            \/ ConnDrainCleanup ))
    \/ (EnableContinuation /\
          ( \/ ContAssessDispatchValid
            \/ ContFinishRefused
            \/ ContAdmitValid
            \/ ContCompleteToolValid
            \/ ContCompleteRequest
            \/ ContReconcileSettle
            \/ ContReconcileCommit
            \/ ContDrainCleanup ))
    \/ (EnableJobLedger /\
          ( \/ JobSettleValid
            \/ JobDeliverNoticeValid
            \/ JobDrainCleanup ))
    \/ (EnableChildLedger /\
          ( \/ ChildBindRunnerValid
            \/ ChildFailStartNoRunnerValid
            \/ ChildStartReadyValid
            \/ ChildSettleValid
            \/ ChildDeliverNoticeValid
            \/ ChildDrainCleanup ))
    \/ (EnableSubscriberLifecycle /\
          ( \/ SubReclaimDueValid
            \/ SubDrainCleanup ))
    \/ (EnableTurnExecution /\
          ( \/ TurnDispatchResolve("admitted")
            \/ TurnStreamStart
            \/ TurnToolCompleted
            \/ TurnResolveInteractionValid
            \/ TurnCompleteRetiringInteraction
            \/ TurnBeginCompletionValid
            \/ TurnFinishCompletion
            \/ TurnSendQueuedNowValid ))

Fairness ==
    /\ WF_vars(ClearLastEvent)
    /\ SF_vars(DrainProgress)

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---------------------------------------------------------------------------
\* Invariants & Temporal Properties
\* ---------------------------------------------------------------------------

TypeOK ==
    /\ (EnableProvider =>
          /\ prov.phase \in {"stopped", "starting", "running", "retrying", "terminal_failure"}
          /\ prov.lease \in Nat
          /\ prov.health_timer \in Nat
          /\ prov.retry_timer \in Nat
          /\ prov.failed \in BOOLEAN
          /\ prov.retry_attempts \in 0..MaxRetryAttempts
          /\ prov.cleanup_bag \subseteq prov.live_resources)
    /\ (EnablePersistence =>
          /\ pers.enabled \in BOOLEAN
          /\ pers.dirty \in BOOLEAN
          /\ pers.dirty_during_save \in BOOLEAN
          /\ pers.timer \in Nat
          /\ pers.saving \in BOOLEAN
          /\ pers.cleanup_bag \subseteq pers.live_timers)
    /\ (EnableConnection =>
          /\ conn.op \in {"none", "pending", "cancelled", "committed", "failed"}
          /\ conn.op_ref \in Nat
          /\ conn.op_target \in (Targets \cup {0})
          /\ conn.op_epoch \in Nat
          /\ conn.current_target \in Targets
          /\ conn.epoch \in Nat
          /\ conn.admission \in Nat
          /\ conn.worker \in Nat
          /\ conn.owner \in (Clients \cup {0})
          /\ conn.handles \subseteq conn.live_handles
          /\ conn.cleanup_bag \subseteq conn.live_handles)
    /\ (EnableContinuation =>
          /\ cont.active_req \in Nat
          /\ cont.checkpoint \in Nat
          /\ cont.tool_status \in {"none", "pending", "admitted", "completed"}
          /\ cont.tool_was_admitted \in BOOLEAN
          /\ cont.tool_completed_by \in {"none", "effect", "cancelled", "stopped", "reconciled"}
          /\ cont.dispatch \in {"none", "assessing", "admitted", "refused"}
          /\ cont.dispatch_handle \in Nat
          /\ cont.cleanup_bag \subseteq cont.live_handles
          /\ cont.transcript_id \in 0..MaxTranscriptId
          /\ cont.has_boundaries \in BOOLEAN
          /\ cont.branch_gen \in Nat)
    /\ (EnableJobLedger =>
          /\ \A j \in JobSlots :
                 /\ jobs.status[j] \in {"absent", "running", "settled", "interrupted"}
                 /\ jobs.services[j] \in (JobServices \cup {"none"})
                 /\ jobs.mode[j] \in {"none", "foreground", "background"}
                 /\ jobs.readiness[j] \in {"none", "waiting", "ready", "timed_out"}
                 /\ jobs.seq[j] \in Nat
                 /\ jobs.notice[j] \in {"none", "pending", "delivered"}
                 /\ jobs.epoch[j] \in Nat
                 /\ jobs.admissions[j] \in Nat
          /\ jobs.cleanup_bag \subseteq jobs.live_monitors
          /\ jobs.cur_epoch \in 1..MaxJobEpochs)
    /\ (EnableChildLedger =>
          /\ \A c \in ChildSlots :
                 /\ child.status[c] \in {"absent", "queued", "running", "ended_ok", "ended_failed"}
                 /\ child.seq[c] \in Nat
                 /\ child.runner[c] \in (Runners \cup {0})
                 /\ child.session[c] \in BOOLEAN
                 /\ child.pending_notices[c] \in Nat
                 /\ child.waiters[c] \in 0..MaxChildWaiters
                 /\ child.monitors[c] \in Nat
                 /\ child.waiter_timers[c] \subseteq child.live_resources
          /\ child.cleanup_bag \subseteq child.live_resources
          /\ child.active_runners \subseteq Runners)
    /\ (EnableSubscriberLifecycle =>
          /\ \A c \in Clients :
                 /\ sub.role[c] \in {"none", "editor_reserved", "observer", "driver"}
                 /\ sub.support_questions[c] \in BOOLEAN
                 /\ sub.monitors[c] \in Nat
          /\ sub.reclaim_timer \in Nat
          /\ sub.cleanup_bag \subseteq sub.live_resources
          /\ sub.attaches \in 0..MaxSubAttaches
          /\ sub.ops \in 0..MaxSubOps)
    /\ (EnableTurnExecution =>
          /\ turn.phase \in {"idle", "admitting", "starting", "thinking", "tool_execution", "completing", "stopped", "failure"}
          /\ turn.active_tools \in 0..MaxTurnTools
          /\ turn.interaction \in {"none", "pending"}
          /\ turn.auto_approve \in BOOLEAN
          /\ turn.queued \in 0..MaxQueuedMsgs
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
                           "already_installed", "invalid_ref"}
    /\ (last_event.op = "turn_resolve_interaction" =>
          last_event \in [op : {"turn_resolve_interaction"}, caller : Clients, res : {"ok", "not_question_owner"}])
    /\ (last_event.op = "turn_complete_retiring_interaction" =>
          last_event \in [op : {"turn_complete_retiring_interaction"}, res : {"ok"}])

\* --- 1. Provider Lifecycle & Resource Conservation ---

NoLeaseWhenDetached ==
    EnableProvider => (prov.phase \in {"stopped", "retrying", "terminal_failure"} => prov.lease = 0)

TimerPhaseExclusivity ==
    EnableProvider =>
        /\ (prov.health_timer # 0 => prov.phase = "running")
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

StaleProviderTimerInert ==
    [][ EnableProvider =>
          /\ ((last_event'.op = "prov_health_due" /\ last_event'.res = "stale") => prov' = prov)
          /\ ((last_event'.op = "prov_health_due" /\ last_event'.res = "ok")
              => (~session_stopped /\ prov.phase = "running" /\ prov.health_timer # 0 /\ last_event'.tok = prov.health_timer))
          /\ ((last_event'.op = "prov_retry_due" /\ last_event'.res = "stale") => prov' = prov)
          /\ ((last_event'.op = "prov_retry_due" /\ last_event'.res = "ok")
              => (~session_stopped /\ prov.phase = "retrying" /\ prov.retry_timer # 0 /\ last_event'.tok = prov.retry_timer)) ]_vars

\* --- 2. Persistence Debounce & Dirty Bookkeeping ---

DisabledPersistenceInert ==
    EnablePersistence => (~pers.enabled => (pers.timer = 0 /\ ~pers.dirty /\ ~pers.dirty_during_save /\ ~pers.saving))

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
           => (pers.enabled /\ pers.dirty /\ pers.timer # 0 /\ pers'.timer = 0 /\ last_event'.op = "persist_save_due" /\ last_event'.res = "ok")
        /\ (EnablePersistence /\ last_event'.op = "persist_scheduled" /\ last_event'.res # "ok")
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
              /\ conn.handles = ({conn.admission} \cup (IF conn.worker = 0 THEN {} ELSE {conn.worker})))

WorkerBoundOnlyWhenPending ==
    EnableConnection => (conn.worker # 0 => conn.op = "pending")

ConnOwnerIsDriver ==
    (EnableConnection /\ EnableSubscriberLifecycle) =>
        (conn.op = "pending" => (conn.owner \in Clients /\ sub.role[conn.owner] = "driver"))

RegisterWorkerRequiresPending ==
    [][ EnableConnection =>
          /\ ((conn.worker = 0 /\ conn'.worker # 0)
              => (~session_stopped /\ conn.op = "pending" /\ conn'.op = "pending" /\ conn'.op_ref = conn.op_ref /\ last_event'.op = "conn_register_worker" /\ last_event'.res = "ok"))
          /\ ((last_event'.op = "conn_register_worker" /\ session_stopped)
              => (last_event'.res = "session_stopped" /\ conn' = conn))
          /\ ((last_event'.op = "conn_register_worker" /\ ~session_stopped /\ conn.op # "pending")
              => (last_event'.res = "not_pending" /\ conn' = conn))
          /\ ((last_event'.op = "conn_register_worker" /\ ~session_stopped /\ conn.op = "pending" /\ conn.worker # 0)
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
          /\ ((last_event'.op \in {"conn_cancel", "conn_commit", "conn_fail"} /\ last_event'.res # "ok")
              => conn' = conn)
          /\ ((last_event'.op \in {"conn_cancel", "conn_commit", "conn_fail"} /\ ~last_event'.match)
              => (last_event'.res = "rejected" /\ conn' = conn))
          /\ ((last_event'.op = "conn_commit" /\ last_event'.match /\ ConnIsStaleTargetOrEpoch(conn.current_target))
              => (last_event'.res = "stale_target" /\ conn' = conn))
          /\ ((last_event'.op \in {"conn_cancel", "conn_commit", "conn_fail"} /\ last_event'.res = "ok")
              => (conn.op = "pending" /\ last_event'.match))
          /\ ((conn.op = "pending" /\ conn'.op = "committed")
              => (conn'.op_ref = conn.op_ref /\ conn.op_target = conn.current_target
                  /\ conn.op_epoch = conn.epoch /\ last_event'.op = "conn_commit" /\ last_event'.res = "ok")) ]_vars

\* --- 4. Continuation Tool-Effect Admission & Branch Safety ---

NoLeakedContinuationHandles ==
    EnableContinuation =>
        /\ cont.live_handles = (HeldContinuationHandles \cup cont.cleanup_bag)
        /\ (HeldContinuationHandles \cap cont.cleanup_bag = {})
        /\ (cont.dispatch_handle # 0 => cont.dispatch \in {"assessing", "admitted"})

ToolCompletionRequiresAdmission ==
    EnableContinuation => ((cont.tool_completed_by = "effect") => cont.tool_was_admitted)

ToolCompletionActionRequiresAdmission ==
    [][ EnableContinuation =>
          /\ ((cont.tool_status = "pending" /\ cont'.tool_status = "completed")
              => (cont'.tool_completed_by \in {"cancelled", "reconciled"}))
          /\ ((last_event'.op = "cont_complete_tool" /\ last_event'.res # "ok")
              => cont' = cont)
          /\ ((last_event'.op = "cont_complete_tool" /\ cont.tool_status = "pending")
              => (last_event'.res # "ok" /\ cont'.tool_status = "pending"))
          /\ ((last_event'.op = "cont_complete_tool" /\ last_event'.res = "ok")
              => (cont.active_req # 0 /\ cont.checkpoint # 0 /\ last_event'.req = cont.active_req
                  /\ last_event'.cp = cont.checkpoint /\ cont.tool_status = "admitted" /\ cont.tool_was_admitted)) ]_vars

StopWaitingToolFenced ==
    [][ EnableContinuation =>
          /\ ((cont.tool_completed_by # "stopped" /\ cont'.tool_completed_by = "stopped")
              => (cont.active_req # 0 /\ cont.checkpoint # 0 /\ cont.tool_status = "admitted"
                  /\ last_event'.op = "cont_stop_waiting" /\ last_event'.res = "ok"))
          /\ ((last_event'.op = "cont_stop_waiting" /\ last_event'.res # "ok")
              => cont' = cont)
          /\ ((last_event'.op = "cont_stop_waiting" /\ last_event'.res = "ok")
              => (cont.active_req # 0 /\ cont.checkpoint # 0 /\ cont.tool_status = "admitted"
                  /\ last_event'.req = cont.active_req /\ last_event'.cp = cont.checkpoint)) ]_vars

BranchBlockedWhileTurnOrCheckpointActive ==
    [][ EnableContinuation =>
          /\ ((cont.active_req # 0 \/ cont.checkpoint # 0) => (cont'.branch_gen = cont.branch_gen))
          /\ ((last_event'.op = "cont_branch" /\ (cont.active_req # 0 \/ cont.checkpoint # 0))
              => (last_event'.res = "rejected" /\ cont' = cont)) ]_vars

ReplaceMessagesSafety ==
    [][ EnableContinuation =>
          /\ ((last_event'.op = "cont_replace_messages" /\ last_event'.res # "ok")
              => ( (cont.active_req # 0 \/ cont.checkpoint # 0 \/ cont.dispatch # "none"
                    \/ (EnableTurnExecution /\ turn.phase \notin {"idle", "stopped", "failure"}))
                   /\ cont' = cont ))
          /\ ((last_event'.op = "cont_replace_messages" /\ last_event'.res = "ok")
              => ( cont.active_req = 0 /\ cont.checkpoint = 0 /\ cont.dispatch = "none"
                   /\ (~EnableTurnExecution \/ turn.phase \in {"idle", "stopped", "failure"})
                   /\ (last_event'.non_empty => cont'.has_boundaries = cont.has_boundaries)
                   /\ (~last_event'.non_empty => ~cont'.has_boundaries) ))
          /\ ((cont.has_boundaries /\ ~cont'.has_boundaries)
              => (last_event'.op = "cont_replace_messages" /\ last_event'.res = "ok" /\ ~last_event'.non_empty)) ]_vars

MonotonicTranscriptId ==
    [][ EnableContinuation =>
          /\ cont'.transcript_id >= cont.transcript_id
          /\ ((last_event'.op = "cont_complete_external" /\ cont.checkpoint # 0)
              => (last_event'.res = "rejected_checkpoint" /\ cont' = cont /\ turn' = turn))
          /\ ((last_event'.op = "cont_complete_external" /\ cont.checkpoint = 0
               /\ (cont.active_req # 0 \/ cont.dispatch # "none" \/ (EnableTurnExecution /\ turn.phase \notin {"idle", "stopped", "failure"})))
              => (last_event'.res = "rejected_active" /\ cont' = cont /\ turn' = turn))
          /\ ((last_event'.op = "cont_complete_external" /\ last_event'.res # "ok")
              => (cont' = cont /\ turn' = turn))
          /\ ((last_event'.op = "cont_complete_external" /\ last_event'.res = "ok")
              => (cont.active_req = 0 /\ cont.checkpoint = 0 /\ cont.dispatch = "none"
                  /\ (~EnableTurnExecution \/ turn.phase \in {"idle", "stopped", "failure"})
                  /\ last_event'.tid > cont.transcript_id /\ last_event'.tid <= MaxTranscriptId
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
            /\ (jobs.status[j] = "absent" => (jobs.readiness[j] = "none" /\ jobs.mode[j] = "none" /\ jobs.notice[j] = "none" /\ jobs.admissions[j] = 0))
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
                /\ jobs.seq[j] > 0
                /\ jobs.seq[j] < jobs.next_seq
                /\ \A k \in JobSlots : (k # j /\ jobs.status[k] # "absent") => jobs.seq[j] # jobs.seq[k]

JobReadinessOneShotAndEpochFenced ==
    [][ EnableJobLedger =>
          /\ ((last_event'.op = "job_readiness" /\ last_event'.res = "ok")
              => \E s \in JobSlots :
                    /\ jobs.status[s] = "running"
                    /\ jobs.services[s] # "none"
                    /\ jobs.readiness[s] = "waiting"
                    /\ last_event'.ep = jobs.epoch[s]
                    /\ jobs'.readiness[s] \in {"ready", "timed_out"})
          /\ ((last_event'.op = "job_readiness" /\ last_event'.res # "ok")
              => jobs' = jobs) ]_vars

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
                     /\ (jobs'.notice[j] = "pending" \/ (jobs'.notice[j] = "delivered" /\ last_event'.op = "job_deliver_notice")))
              /\ ((jobs.status[j] = "running" /\ (jobs.services[j] # "none" \/ jobs.mode[j] = "background") /\ jobs'.status[j] \in {"settled", "interrupted"})
                  => jobs'.notice[j] = "pending") ]_vars

JobNoticeFIFOOrder ==
    [][ EnableJobLedger =>
          /\ ((last_event'.op = "job_deliver_notice" /\ last_event'.res = "ok")
              => (\A j \in JobSlots :
                     (jobs.notice[j] = "pending" /\ jobs'.notice[j] = "delivered")
                     => \A k \in JobHasPendingNotice : jobs.seq[j] <= jobs.seq[k]))
          /\ ((last_event'.op = "job_deliver_notice" /\ last_event'.res = "out_of_order")
              => (jobs' = jobs /\ \E k \in JobHasPendingNotice : jobs.seq[k] < jobs.seq[last_event'.slot])) ]_vars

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
        \A c \in ChildSlots : child.waiters[c] > 0 => child.status[c] \in {"queued", "running"}

NoLeakedChildResources ==
    EnableChildLedger =>
        /\ child.live_resources = (HeldChildResources \cup child.cleanup_bag)
        /\ (HeldChildResources \cap child.cleanup_bag = {})
        /\ \A c \in ChildSlots :
               /\ ((child.monitors[c] # 0) <=> (child.runner[c] # 0))
               /\ (Cardinality(child.waiter_timers[c]) = child.waiters[c])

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

ChildNoticesNeverDropped ==
    [][ EnableChildLedger =>
          \A c \in ChildSlots :
              /\ (child'.pending_notices[c] < child.pending_notices[c]
                  => (last_event'.op = "child_deliver_notice" /\ child'.pending_notices[c] = child.pending_notices[c] - 1))
              /\ ((last_event'.op = "child_cancel_queued" /\ child.status[c] = "queued" /\ child'.status[c] = "ended_failed")
                  => child'.pending_notices[c] = child.pending_notices[c]) ]_vars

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
        /\ (turn.phase \in {"idle", "stopped", "failure"} => ~turn.auto_approve)
        /\ (turn.phase \in {"idle", "stopped", "failure"} => turn.interaction = "none")

TurnContinuationCoupled ==
    (EnableTurnExecution /\ EnableContinuation) =>
        /\ (turn.phase = "idle" => cont.active_req = 0)
        /\ (turn.phase = "admitting" => (cont.active_req # 0 /\ cont.dispatch = "assessing"))
        /\ (turn.phase = "starting" => (cont.active_req # 0 /\ cont.dispatch = "admitted"))
        /\ (turn.phase \in {"thinking", "tool_execution"} => cont.active_req # 0)
        /\ (turn.phase = "completing" => (cont.active_req # 0 /\ (cont.checkpoint = 0 \/ cont.tool_status = "completed")))

TurnGuardsEnforced ==
    [][ EnableTurnExecution =>
          /\ ((turn.auto_approve /\ turn.interaction = "none") => (turn'.interaction = "none"))
          /\ ((turn.interaction = "pending") => (turn'.active_tools <= turn.active_tools /\ (last_event'.op = "turn_tool_started" => last_event'.res = "blocked_interaction_pending")))
          /\ ((last_event'.op = "turn_request_interaction" /\ EnableSubscriberLifecycle /\ ~HasQuestionOwner /\ ~turn.auto_approve)
              => (last_event'.res = "no_question_owner" /\ turn' = turn))
          /\ ((last_event'.op = "turn_request_interaction" /\ last_event'.res = "pending")
              => (~turn.auto_approve /\ (~EnableSubscriberLifecycle \/ HasQuestionOwner)))
          /\ ((last_event'.op = "turn_begin_completion" /\ last_event'.res # "ok") => turn' = turn)
          /\ ((last_event'.op = "turn_send_queued_now" /\ last_event'.res # "ok") => turn' = turn)
          /\ ((last_event'.op = "turn_auto_approve" /\ last_event'.res # "ok") => turn' = turn)
          /\ ((last_event'.op = "turn_begin" /\ last_event'.res # "ok") => turn' = turn)
          /\ ((last_event'.op = "turn_resolve_interaction" /\ EnableSubscriberLifecycle /\ ~IsQuestionOwner(last_event'.caller))
              => (last_event'.res = "not_question_owner" /\ turn' = turn))
          /\ ((last_event'.op = "turn_resolve_interaction" /\ last_event'.res = "ok")
              => (~EnableSubscriberLifecycle \/ IsQuestionOwner(last_event'.caller)))
          /\ ((last_event'.op = "turn_resolve_interaction" /\ last_event'.res # "ok") => turn' = turn)
          /\ ((turn.interaction = "pending" /\ turn'.interaction = "none")
              => ( \/ (last_event'.op = "turn_resolve_interaction" /\ last_event'.res = "ok")
                   \/ (last_event'.op = "turn_complete_retiring_interaction" /\ last_event'.res = "ok" /\ turn'.phase = "completing")
                   \/ (turn'.phase \in {"idle", "stopped", "failure"})
                   \/ session_stopped'
                   \/ (EnableSubscriberLifecycle /\ (\A c \in Clients : sub'.role[c] = "none") /\ sub'.reclaim_timer = 0 /\ sub'.ops = sub.ops + 1) )) ]_vars

SessionStoppedBlocksNewWork ==
    [][ session_stopped =>
          /\ session_stopped'
          /\ (~EnableProvider \/ prov'.starts = prov.starts)
          /\ (~EnablePersistence \/ pers'.changes = pers.changes)
          /\ (~EnableConnection \/ conn'.ops = conn.ops)
          /\ (~EnableContinuation \/ cont'.reqs = cont.reqs)
          /\ (~EnableJobLedger \/ jobs'.ops = jobs.ops)
          /\ (~EnableChildLedger \/ child'.admits = child.admits)
          /\ (~EnableSubscriberLifecycle \/ (sub'.attaches = sub.attaches /\ sub'.ops = sub.ops))
          /\ (~EnableTurnExecution \/ (turn'.starts = turn.starts /\ turn'.ops = turn.ops)) ]_vars

\* --- 6. Liveness ---

Progress == []<>AllQuiescent

=============================================================================
