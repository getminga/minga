----------------------- MODULE AgentSessionLifecycle -----------------------
(*
First-principles specification of Minga Agent Session resource ownership, timer/monitor/lease lifecycle, connection setup fencing, continuation tool-effect admission & branch safety, turn execution guards, subscriber exclusivity & reclaim conservation, and job/child ledger uniqueness and fair FIFO scheduling.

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
PersistFailed, PersistRestored,         | session.ex (debounce timer lifecycle & cleanup)
PersistDrainCleanup                     |
ConnBegin, ConnRegisterWorker,          | session/connection.ex (begin/5, register_worker/2, authorize/4,
ConnAuthorize, ConnCancel,              |   cancel/1, committed/1, failed/1, dependency_down/2, invalidate/1,
ConnCommitted, ConnFailed,              |   selection_changed/1);
ConnDependencyDown, ConnSelectionChanged,| session.ex (connection setup worker & admission monitor cleanup)
ConnInvalidate, ConnDrainCleanup        |
ContBeginRequest, ContAssessDispatch,   | session/continuation.ex (begin_request/4, assess_dispatch/4,
ContFinishRefused, ContDispatchWorkerDown,| checkpoint_tool_group/4, admit_tool_effect/6, complete_tool_effect/5,
ContDrainCleanup, ContCheckpointToolGroup,| cancel_unadmitted_tool/4, stop_waiting_tool, freeze_dispatch_source/4,
ContAdmitToolEffect, ContCompleteToolEffect,| complete/3, cancel/1, reconcile_interrupted/2, complete_external/2,
ContCancelUnadmittedTool,               |   branch_at/3, switch_branch/2, replace_messages/2);
ContStopWaitingTool, ContFreezeDispatch,| session/continuation_codec.ex (persisted continuation encoding/decoding);
ContCompleteRequest, ContCancelRequest, | session/dispatch.ex (begin/2, assess/4);
ContReconcileSettle, ContReconcileCommit,| session/request.ex (request metadata & dispatch tracking)
ContCompleteExternal, ContBranchOp,     |
ContReplaceMessages                     |
JobAdmit, JobBackground, JobReadiness,  | session/job_ledger.ex (admit/4, mark_background/2, mark_ready/4,
JobSettle, JobEpochBump,                |   time_out_readiness/3, settle/7, deliver_notice/2, restore/2, decode/1);
JobDeliverNotice, JobRestore,           | session/job_ledger/record.ex (record validation & readiness rules)
JobDecodeCandidate                      |
ChildAdmit, ChildBindRunner,            | session/child_ledger.ex (admit/3, bind_runner/3, start_ready/1,
ChildStartReady, ChildSettle,           |   settle/6, deliver_notices/2, follow_up/3, cancel_queued/3,
ChildDeliverNotice, ChildFollowUp,      |   fail_start/4, runner_down/4);
ChildCancelQueued, ChildFailStart,      | session/child_ledger/record.ex;
ChildWait, ChildRunnerDown              | session/children.ex (child runner spawning & waiter coordination)
SubReserveEditor, SubAttach, SubDetach, | session/subscriber_lifecycle.ex (attach, detach, monitor_down,
SubMonitorDown, SubScheduleReclaim,     |   schedule_reclaim, reclaim_due, stop);
SubReclaimDue, SubStop, SubDrainCleanup | session/subscriber_attachment.ex (driver exclusivity & editor reservations)
TurnBegin, TurnSetAutoApprove,          | session/turn_execution.ex (begin_turn, tool_started, tool_completed,
TurnRequestInteraction,                 |   request_interaction, resolve_interaction, begin_completion,
TurnResolveInteraction, TurnToolStarted,|   finish_completion, send_queued_now, auto_approve);
TurnToolCompleted, TurnBeginCompletion, | session/request.ex (turn request phase state)
TurnFinishCompletion, TurnQueueMessage, |
TurnSendQueuedNow                       |
SessionStop                             | session.ex (coordinated teardown across all runtime subsystems)
Quiesce                                 | idle Session with all enabled ledgers, timers, monitors, and bags drained

This model complements specs/agent-turn/AgentTurn.tla: AgentTurn covers canonical vs display boundary ordering, compaction, and save-candidate boundary validation, while AgentSessionLifecycle models resource ownership, timer/lease/monitor conservation, connection op_ref/epoch fencing, tool-effect admission & branch/compaction safety, turn execution guards, subscriber exclusivity & reclaim timers, and ledger fairness/uniqueness.

Domain slices can be toggled independently via Enable* constants so each checks/*.cfg slice runs exhaustively within seconds, while AgentSessionLifecycle.cfg enables all eight subsystems with non-degenerate bounds (MaxConcurrentSubsystems = 1, MaxTargets = 2, MaxConnOps = 2, MaxHealthTimers = 1) under coordinated SessionStop, checks/joint-cont-turn.cfg runs concurrent Continuation + TurnExecution with MaxConcurrentSubsystems = 8, and simulate.cfg runs all eight subsystems concurrently at larger bounds under TLC simulation.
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
    MaxSubOps,

    \* TurnExecution bounds
    MaxTurnTools,
    MaxQueuedMsgs,
    MaxTurnOps,

    \* Cross-domain coordinated teardown & joint admission bounds
    MaxSessionStops,
    MaxConcurrentSubsystems

VARIABLES
    prov,
    pers,
    conn,
    cont,
    jobs,
    child,
    sub,
    turn,
    session_stops,
    active_subs,
    last_event

vars == <<prov, pers, conn, cont, jobs, child, sub, turn, session_stops, active_subs, last_event>>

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

SubNames == {"prov", "pers", "conn", "cont", "jobs", "child", "sub", "turn"}
CanRunSub(s) == MaxConcurrentSubsystems >= 8 \/ s \in active_subs \/ Cardinality(active_subs) < MaxConcurrentSubsystems
TouchSub(s) == active_subs' = IF MaxConcurrentSubsystems >= 8 THEN active_subs ELSE (active_subs \cup {s})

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

child_running == {c \in ChildSlots : child.status[c] = "running"}
child_retained == {c \in ChildSlots : child.status[c] # "absent"}

HeldSubResources ==
    { sub.monitors[c] : c \in {x \in Clients : sub.monitors[x] # 0} }
    \cup (IF sub.reclaim_timer # 0 THEN {sub.reclaim_timer} ELSE {})

SubReclaimTokens == {0, sub.reclaim_timer, IF sub.reclaim_timer = 1 THEN 2 ELSE 1}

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
      conversation |-> 1,
      admission |-> 0,
      worker |-> 0,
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
      dispatch_frozen |-> FALSE,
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
      next_seq |-> 1,
      active_runners |-> Runners,
      admits |-> 0,
      follow_ups |-> 0,
      cancels |-> 0,
      runner_crashes |-> 0 ]

InitSub ==
    [ attachments |-> {},
      driver |-> 0,
      editor_reservations |-> {},
      monitors |-> [c \in Clients |-> 0],
      reclaim_timer |-> 0,
      cleanup_bag |-> {},
      live_resources |-> {},
      ops |-> 0 ]

InitTurn ==
    [ phase |-> "idle",
      active_tools |-> 0,
      interaction |-> "none",
      auto_approve |-> FALSE,
      queued |-> 0,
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
    /\ session_stops = 0
    /\ active_subs = {}
    /\ last_event = NoEvent

\* ---------------------------------------------------------------------------
\* 1. Provider Lifecycle & Resource Conservation Actions
\* ---------------------------------------------------------------------------

ProviderStart ==
    /\ EnableProvider
    /\ prov.phase = "stopped"
    /\ prov.starts < MaxProviderStarts
    /\ prov' = [prov EXCEPT !.phase = "starting", !.starts = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stops>>

ProviderInstallLease ==
    /\ EnableProvider
    /\ prov.phase = "starting"
    /\ prov.lease = 0
    /\ LET h == FreshNatId(prov.live_resources)
       IN /\ prov' = [prov EXCEPT !.lease = h,
                                  !.live_resources = @ \cup {h}]
          /\ last_event' = NoEvent
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stops>>

ProviderAttach ==
    /\ EnableProvider
    /\ prov.phase = "starting"
    /\ prov' = [prov EXCEPT !.phase = "running"]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stops>>

ProviderInstallHealthTimer ==
    /\ EnableProvider
    /\ prov.phase = "running"
    /\ prov.health_timer = 0
    /\ prov.health_installs < MaxHealthTimers
    /\ LET h == FreshNatId(prov.live_resources)
       IN /\ prov' = [prov EXCEPT !.health_timer = h,
                                  !.health_installs = @ + 1,
                                  !.live_resources = @ \cup {h}]
          /\ last_event' = NoEvent
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stops>>

ProviderHealthCheckDue(tok) ==
    /\ EnableProvider
    /\ IF prov.phase = "running" /\ prov.health_timer # 0 /\ tok = prov.health_timer
       THEN /\ prov' = [prov EXCEPT !.health_timer = 0,
                                    !.live_resources = @ \ {tok}]
            /\ last_event' = [op |-> "prov_health_due", tok |-> tok, res |-> "ok"]
       ELSE /\ UNCHANGED prov
            /\ last_event' = [op |-> "prov_health_due", res |-> "stale"]
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stops>>

ProviderFailure ==
    /\ EnableProvider
    /\ prov.phase \in {"starting", "running"}
    /\ prov.failures < MaxProviderFailures
    /\ LET released ==
           (IF prov.lease # 0 THEN {prov.lease} ELSE {})
           \cup (IF prov.health_timer # 0 THEN {prov.health_timer} ELSE {})
       IN prov' = [prov EXCEPT !.phase = "stopped",
                               !.failed = TRUE,
                               !.lease = 0,
                               !.health_timer = 0,
                               !.cleanup_bag = @ \cup released,
                               !.failures = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stops>>

ProviderRetry ==
    /\ EnableProvider
    /\ IF prov.phase = "stopped" /\ prov.failed
       THEN /\ IF prov.retry_attempts < MaxRetryAttempts
               THEN prov' = [prov EXCEPT !.phase = "retrying",
                                         !.retry_attempts = @ + 1,
                                         !.retry_timer = 0]
               ELSE prov' = [prov EXCEPT !.phase = "terminal_failure"]
            /\ last_event' = NoEvent
       ELSE /\ prov.phase = "stopped"
            /\ UNCHANGED prov
            /\ last_event' = [op |-> "prov_retry", res |-> "rejected"]
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stops>>

ProviderInstallRetryTimer ==
    /\ EnableProvider
    /\ prov.phase = "retrying"
    /\ prov.retry_timer = 0
    /\ LET h == FreshNatId(prov.live_resources)
       IN /\ prov' = [prov EXCEPT !.retry_timer = h,
                                  !.live_resources = @ \cup {h}]
          /\ last_event' = NoEvent
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stops>>

ProviderRetryDue(tok) ==
    /\ EnableProvider
    /\ IF prov.phase = "retrying" /\ prov.retry_timer # 0 /\ tok = prov.retry_timer
       THEN /\ prov' = [prov EXCEPT !.phase = "starting",
                                    !.retry_timer = 0,
                                    !.live_resources = @ \ {tok}]
            /\ last_event' = [op |-> "prov_retry_due", tok |-> tok, res |-> "ok"]
       ELSE /\ UNCHANGED prov
            /\ last_event' = [op |-> "prov_retry_due", res |-> "stale"]
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stops>>

ProviderResetRetry ==
    /\ EnableProvider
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
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stops>>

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
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stops>>

ProviderDrainCleanup ==
    /\ EnableProvider
    /\ prov.cleanup_bag # {}
    /\ prov' = [prov EXCEPT !.live_resources = @ \ prov.cleanup_bag,
                            !.cleanup_bag = {}]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<pers, conn, cont, jobs, child, sub, turn, session_stops>>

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
\* 2. Persistence Debounce & Dirty Bookkeeping Actions
\* ---------------------------------------------------------------------------

PersistChanged ==
    /\ EnablePersistence
    /\ IF pers.enabled
       THEN /\ pers.changes < MaxPersistChanges
            /\ pers' = [pers EXCEPT !.dirty = TRUE,
                                    !.dirty_during_save = (pers.saving \/ pers.dirty_during_save),
                                    !.timer = 0,
                                    !.cleanup_bag = @ \cup (IF pers.timer # 0 THEN {pers.timer} ELSE {}),
                                    !.changes = @ + 1]
            /\ last_event' = NoEvent
       ELSE /\ UNCHANGED pers
            /\ last_event' = [op |-> "persist_changed", res |-> "disabled"]
    /\ UNCHANGED <<prov, conn, cont, jobs, child, sub, turn, session_stops>>

PersistScheduled ==
    /\ EnablePersistence
    /\ IF ~pers.enabled
       THEN /\ UNCHANGED pers
            /\ last_event' = [op |-> "persist_scheduled", res |-> "disabled"]
       ELSE IF ~pers.dirty
            THEN /\ UNCHANGED pers
                 /\ last_event' = [op |-> "persist_scheduled", res |-> "not_dirty"]
            ELSE /\ pers.timer = 0
                 /\ LET t == FreshNatId(pers.live_timers)
                    IN /\ pers' = [pers EXCEPT !.timer = t,
                                               !.live_timers = @ \cup {t}]
                       /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, conn, cont, jobs, child, sub, turn, session_stops>>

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
    /\ UNCHANGED <<prov, conn, cont, jobs, child, sub, turn, session_stops>>

PersistSaved ==
    /\ EnablePersistence
    /\ pers.saving
    /\ pers' = [pers EXCEPT !.saving = FALSE,
                            !.dirty = pers.dirty_during_save,
                            !.dirty_during_save = FALSE,
                            !.timer = 0,
                            !.cleanup_bag = @ \cup (IF pers.timer # 0 THEN {pers.timer} ELSE {})]
    /\ last_event' = [op |-> "persist_saved", res |-> "ok"]
    /\ UNCHANGED <<prov, conn, cont, jobs, child, sub, turn, session_stops>>

PersistFailed ==
    /\ EnablePersistence
    /\ pers.saving
    /\ pers.failures < MaxPersistFailures
    /\ pers' = [pers EXCEPT !.saving = FALSE,
                            !.dirty = TRUE,
                            !.dirty_during_save = FALSE,
                            !.timer = 0,
                            !.cleanup_bag = @ \cup (IF pers.timer # 0 THEN {pers.timer} ELSE {}),
                            !.failures = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, conn, cont, jobs, child, sub, turn, session_stops>>

PersistCancelEffect ==
    pers' = [pers EXCEPT !.timer = 0,
                         !.cleanup_bag = @ \cup (IF pers.timer # 0 THEN {pers.timer} ELSE {})]

PersistRestored ==
    /\ EnablePersistence
    /\ pers.restores < MaxPersistRestores
    /\ (pers.dirty \/ pers.timer # 0 \/ pers.saving)
    /\ pers' = [pers EXCEPT !.dirty = FALSE,
                            !.dirty_during_save = FALSE,
                            !.timer = 0,
                            !.saving = FALSE,
                            !.cleanup_bag = @ \cup (IF pers.timer # 0 THEN {pers.timer} ELSE {}),
                            !.restores = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, conn, cont, jobs, child, sub, turn, session_stops>>

PersistDrainCleanup ==
    /\ EnablePersistence
    /\ pers.cleanup_bag # {}
    /\ pers' = [pers EXCEPT !.live_timers = @ \ pers.cleanup_bag,
                            !.cleanup_bag = {}]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, conn, cont, jobs, child, sub, turn, session_stops>>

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
\* 3. Connection Setup Fencing Actions
\* ---------------------------------------------------------------------------

ConnBegin(target) ==
    /\ EnableConnection
    /\ conn.ops < MaxConnOps
    /\ target \in Targets
    /\ LET ref == conn.next_ref
           adm == FreshNatId(conn.live_handles)
           displaced == IF conn.op = "pending" THEN conn.handles ELSE {}
       IN /\ conn' = [conn EXCEPT !.op = "pending",
                                  !.op_ref = ref,
                                  !.op_target = target,
                                  !.op_epoch = conn.epoch,
                                  !.admission = adm,
                                  !.worker = 0,
                                  !.handles = {adm},
                                  !.cleanup_bag = @ \cup displaced,
                                  !.live_handles = @ \cup {adm},
                                  !.next_ref = @ + 1,
                                  !.ops = @ + 1]
          /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, cont, jobs, child, sub, turn, session_stops>>

ConnRegisterWorker ==
    /\ EnableConnection
    /\ IF conn.op = "pending" /\ conn.worker = 0
       THEN LET w == FreshNatId(conn.live_handles)
            IN /\ conn' = [conn EXCEPT !.worker = w,
                                       !.handles = @ \cup {w},
                                       !.live_handles = @ \cup {w}]
               /\ last_event' = [op |-> "conn_register_worker", res |-> "ok"]
       ELSE IF conn.op # "pending"
            THEN /\ UNCHANGED conn
                 /\ last_event' = [op |-> "conn_register_worker", res |-> "not_pending"]
            ELSE /\ UNCHANGED conn
                 /\ last_event' = [op |-> "conn_register_worker", res |-> "worker_already_registered"]
    /\ UNCHANGED <<prov, pers, cont, jobs, child, sub, turn, session_stops>>

ConnAuthorize(expected, ref, cred_ok) ==
    /\ EnableConnection
    /\ expected \in Targets
    /\ ref \in ConnRefs
    /\ cred_ok \in BOOLEAN
    /\ LET outcome ==
           IF conn.op = "none" THEN
               IF ref > 0 /\ ref < conn.next_ref THEN "superseded" ELSE "cancelled"
           ELSE IF ref # conn.op_ref THEN "superseded"
           ELSE IF conn.op = "committed" THEN "already_committed"
           ELSE IF conn.op \in {"cancelled", "failed"} THEN "cancelled"
           ELSE IF expected # conn.current_target \/ conn.op_target # conn.current_target \/ conn.op_epoch # conn.epoch THEN "stale_target"
           ELSE IF ~cred_ok THEN "credential_store_failed"
           ELSE "ok"
       IN IF outcome = "ok"
          THEN last_event' = [op |-> "conn_authorize", ref |-> ref, target |-> expected, cred |-> cred_ok, res |-> "ok"]
          ELSE last_event' = [op |-> "conn_authorize", res |-> outcome]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, sub, turn, session_stops>>

ConnCancel(ref) ==
    /\ EnableConnection
    /\ ref \in ConnRefs
    /\ IF conn.op = "pending" /\ ref = conn.op_ref
       THEN /\ conn' = [conn EXCEPT !.op = "cancelled",
                                    !.cleanup_bag = @ \cup conn.handles,
                                    !.admission = 0,
                                    !.worker = 0,
                                    !.handles = {}]
            /\ last_event' = [op |-> "conn_cancel", ref |-> ref, res |-> "ok"]
       ELSE /\ UNCHANGED conn
            /\ last_event' = [op |-> "conn_cancel", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, cont, jobs, child, sub, turn, session_stops>>

ConnCommitted(ref) ==
    /\ EnableConnection
    /\ ref \in ConnRefs
    /\ IF conn.op = "pending" /\ ref = conn.op_ref
       THEN IF conn.op_target = conn.current_target /\ conn.op_epoch = conn.epoch
            THEN /\ conn' = [conn EXCEPT !.op = "committed",
                                         !.cleanup_bag = @ \cup conn.handles,
                                         !.admission = 0,
                                         !.worker = 0,
                                         !.handles = {}]
                 /\ last_event' = [op |-> "conn_commit", ref |-> ref, res |-> "ok"]
            ELSE /\ UNCHANGED conn
                 /\ last_event' = [op |-> "conn_commit", res |-> "stale_target"]
       ELSE /\ UNCHANGED conn
            /\ last_event' = [op |-> "conn_commit", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, cont, jobs, child, sub, turn, session_stops>>

ConnFailed(ref) ==
    /\ EnableConnection
    /\ ref \in ConnRefs
    /\ IF conn.op = "pending" /\ ref = conn.op_ref
       THEN /\ conn' = [conn EXCEPT !.op = "failed",
                                    !.cleanup_bag = @ \cup conn.handles,
                                    !.admission = 0,
                                    !.worker = 0,
                                    !.handles = {}]
            /\ last_event' = [op |-> "conn_fail", ref |-> ref, res |-> "ok"]
       ELSE /\ UNCHANGED conn
            /\ last_event' = [op |-> "conn_fail", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, cont, jobs, child, sub, turn, session_stops>>

ConnDependencyDown(dep) ==
    /\ EnableConnection
    /\ dep \in conn.live_handles
    /\ IF conn.op = "pending" /\ dep \in conn.handles
       THEN /\ conn' = [conn EXCEPT !.op = "cancelled",
                                    !.cleanup_bag = @ \cup (conn.handles \ {dep}),
                                    !.live_handles = @ \ {dep},
                                    !.admission = 0,
                                    !.worker = 0,
                                    !.handles = {}]
            /\ last_event' = NoEvent
       ELSE /\ conn' = [conn EXCEPT !.cleanup_bag = @ \ {dep},
                                    !.live_handles = @ \ {dep}]
            /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, cont, jobs, child, sub, turn, session_stops>>

ConnSelectionChanged(new_target) ==
    /\ EnableConnection
    /\ conn.ops < MaxConnOps
    /\ new_target \in Targets
    /\ new_target # conn.current_target
    /\ conn' = [conn EXCEPT !.current_target = new_target,
                            !.epoch = @ + 1,
                            !.ops = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, cont, jobs, child, sub, turn, session_stops>>

ConnInvalidateEffect ==
    conn' = [conn EXCEPT !.epoch = @ + 1,
                         !.conversation = @ + 1,
                         !.op = "none",
                         !.op_ref = 0,
                         !.op_target = 0,
                         !.op_epoch = 0,
                         !.cleanup_bag = @ \cup (IF conn.op = "pending" THEN conn.handles ELSE {}),
                         !.admission = 0,
                         !.worker = 0,
                         !.handles = {}]

ConnInvalidate ==
    /\ EnableConnection
    /\ conn.ops < MaxConnOps
    /\ conn.op # "none"
    /\ conn' = [conn EXCEPT !.epoch = @ + 1,
                            !.conversation = @ + 1,
                            !.op = "none",
                            !.op_ref = 0,
                            !.op_target = 0,
                            !.op_epoch = 0,
                            !.cleanup_bag = @ \cup (IF conn.op = "pending" THEN conn.handles ELSE {}),
                            !.admission = 0,
                            !.worker = 0,
                            !.handles = {},
                            !.ops = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, cont, jobs, child, sub, turn, session_stops>>

ConnDrainCleanup ==
    /\ EnableConnection
    /\ conn.cleanup_bag # {}
    /\ conn' = [conn EXCEPT !.live_handles = @ \ conn.cleanup_bag,
                            !.cleanup_bag = {}]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, cont, jobs, child, sub, turn, session_stops>>

ConnectionActions ==
    EnableConnection /\
        ( \/ \E t \in Targets : ConnBegin(t)
          \/ ConnRegisterWorker
          \/ \E t \in Targets, ref \in ConnRefs, cred \in BOOLEAN : ConnAuthorize(t, ref, cred)
          \/ \E ref \in ConnRefs : ConnCancel(ref)
          \/ \E ref \in ConnRefs : ConnCommitted(ref)
          \/ \E ref \in ConnRefs : ConnFailed(ref)
          \/ \E dep \in conn.live_handles : ConnDependencyDown(dep)
          \/ \E t \in Targets : ConnSelectionChanged(t)
          \/ ConnInvalidate
          \/ ConnDrainCleanup )

\* ---------------------------------------------------------------------------
\* 4. Continuation Tool-Effect Admission, Dispatch & Branch Safety Actions
\* ---------------------------------------------------------------------------

ContBeginRequest ==
    /\ EnableContinuation
    /\ cont.active_req = 0
    /\ cont.checkpoint = 0
    /\ cont.reqs < MaxContReqs
    /\ LET req == cont.reqs + 1
           h == FreshNatId(cont.live_handles)
       IN /\ cont' = [cont EXCEPT !.active_req = req,
                                  !.dispatch = "assessing",
                                  !.dispatch_frozen = FALSE,
                                  !.dispatch_handle = h,
                                  !.live_handles = @ \cup {h},
                                  !.reqs = req]
          /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stops>>

ContAssessDispatch(outcome) ==
    /\ EnableContinuation
    /\ cont.active_req # 0
    /\ cont.dispatch = "assessing"
    /\ outcome \in {"admitted", "refused"}
    /\ IF outcome = "admitted"
       THEN /\ cont' = [cont EXCEPT !.dispatch = "admitted"]
            /\ last_event' = NoEvent
       ELSE /\ cont' = [cont EXCEPT !.dispatch = "refused",
                                    !.cleanup_bag = @ \cup HeldContinuationHandles,
                                    !.dispatch_handle = 0]
            /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stops>>

ContFinishRefused ==
    /\ EnableContinuation
    /\ cont.active_req # 0
    /\ cont.dispatch = "refused"
    /\ cont.checkpoint = 0 \/ cont.tool_status = "completed"
    /\ cont' = [cont EXCEPT !.active_req = 0,
                            !.checkpoint = 0,
                            !.tool_status = "none",
                            !.tool_was_admitted = FALSE,
                            !.tool_completed_by = "none",
                            !.dispatch = "none",
                            !.dispatch_frozen = FALSE,
                            !.cleanup_bag = @ \cup HeldContinuationHandles,
                            !.dispatch_handle = 0]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stops>>

ContDispatchWorkerDown(h) ==
    /\ EnableContinuation
    /\ h \in (cont.live_handles \cup {0})
    /\ IF cont.dispatch_handle # 0 /\ h = cont.dispatch_handle
       THEN /\ cont' = [cont EXCEPT !.active_req = 0,
                                    !.dispatch = "none",
                                    !.dispatch_frozen = FALSE,
                                    !.dispatch_handle = 0,
                                    !.live_handles = @ \ {h}]
            /\ last_event' = NoEvent
       ELSE IF h \in cont.cleanup_bag
            THEN /\ cont' = [cont EXCEPT !.cleanup_bag = @ \ {h},
                                         !.live_handles = @ \ {h}]
                 /\ last_event' = NoEvent
            ELSE /\ UNCHANGED cont
                 /\ last_event' = [op |-> "cont_dispatch_worker_down", res |-> "ignored"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stops>>

ContDrainCleanup ==
    /\ EnableContinuation
    /\ cont.cleanup_bag # {}
    /\ cont' = [cont EXCEPT !.live_handles = @ \ cont.cleanup_bag,
                            !.cleanup_bag = {}]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stops>>

ContCheckpointToolGroup ==
    /\ EnableContinuation
    /\ cont.active_req # 0
    /\ cont.dispatch = "admitted"
    /\ cont.checkpoint = 0 \/ (cont.tool_status = "completed" /\ cont.ops < MaxContOps)
    /\ cont' = [cont EXCEPT !.checkpoint = @ + 1,
                            !.tool_status = "pending",
                            !.tool_was_admitted = FALSE,
                            !.tool_completed_by = "none",
                            !.dispatch_frozen = FALSE,
                            !.ops = IF cont.checkpoint # 0 THEN @ + 1 ELSE @]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stops>>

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
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stops>>

ContCompleteToolEffect(r, c) ==
    /\ EnableContinuation
    /\ r \in ContReqProbes
    /\ c \in ContCpProbes
    /\ IF cont.active_req # 0 /\ r = cont.active_req /\ cont.checkpoint # 0 /\ c = cont.checkpoint /\ cont.tool_status = "admitted"
       THEN /\ cont' = [cont EXCEPT !.tool_status = "completed",
                                    !.tool_completed_by = "effect"]
            /\ last_event' = [op |-> "cont_complete_tool", req |-> r, cp |-> c, res |-> "ok"]
       ELSE IF cont.active_req # 0 /\ r = cont.active_req /\ cont.checkpoint # 0 /\ c = cont.checkpoint /\ cont.tool_status = "pending"
            THEN /\ UNCHANGED cont
                 /\ last_event' = [op |-> "cont_complete_tool", res |-> "effect_not_admitted"]
            ELSE /\ UNCHANGED cont
                 /\ last_event' = [op |-> "cont_complete_tool", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stops>>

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
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stops>>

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
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stops>>

ContFreezeDispatch ==
    /\ EnableContinuation
    /\ cont.active_req # 0
    /\ cont.checkpoint # 0
    /\ cont.tool_status = "completed"
    /\ ~cont.dispatch_frozen
    /\ cont' = [cont EXCEPT !.dispatch_frozen = TRUE]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stops>>

ContCompleteRequest ==
    /\ EnableContinuation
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
                            !.dispatch_frozen = FALSE,
                            !.cleanup_bag = @ \cup HeldContinuationHandles,
                            !.dispatch_handle = 0,
                            !.transcript_id = @ + 1,
                            !.has_boundaries = TRUE]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stops>>

ContCancelRequestEffect ==
    cont' = [cont EXCEPT !.active_req = 0,
                         !.dispatch = "none",
                         !.dispatch_frozen = FALSE,
                         !.cleanup_bag = @ \cup HeldContinuationHandles,
                         !.dispatch_handle = 0]

ContCancelRequest ==
    /\ EnableContinuation
    /\ cont.active_req # 0
    /\ cont.ops < MaxContOps
    /\ cont' = [cont EXCEPT !.active_req = 0,
                            !.dispatch = "none",
                            !.dispatch_frozen = FALSE,
                            !.cleanup_bag = @ \cup HeldContinuationHandles,
                            !.dispatch_handle = 0,
                            !.ops = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stops>>

ContReconcileSettle ==
    /\ EnableContinuation
    /\ cont.active_req = 0
    /\ cont.checkpoint # 0
    /\ cont.tool_status \in {"pending", "admitted"}
    /\ cont' = [cont EXCEPT !.tool_status = "completed",
                            !.tool_completed_by = "reconciled",
                            !.dispatch = "none",
                            !.dispatch_frozen = FALSE]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stops>>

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
                            !.dispatch_frozen = FALSE,
                            !.transcript_id = @ + 1,
                            !.has_boundaries = TRUE]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stops>>

ContCompleteExternal(tid) ==
    /\ EnableContinuation
    /\ tid \in ContTidProbes
    /\ tid <= MaxTranscriptId
    /\ IF cont.active_req = 0 /\ cont.checkpoint = 0 /\ tid > cont.transcript_id
       THEN /\ cont.ops < MaxContOps
            /\ cont' = [cont EXCEPT !.transcript_id = tid,
                                    !.has_boundaries = TRUE,
                                    !.dispatch = "none",
                                    !.ops = @ + 1]
            /\ last_event' = [op |-> "cont_complete_external", tid |-> tid, res |-> "ok"]
       ELSE /\ UNCHANGED cont
            /\ last_event' = [op |-> "cont_complete_external", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stops>>

ContBranchOp ==
    /\ EnableContinuation
    /\ IF cont.active_req = 0 /\ cont.checkpoint = 0
       THEN /\ cont.ops < MaxContOps
            /\ cont' = [cont EXCEPT !.branch_gen = @ + 1,
                                    !.ops = @ + 1]
            /\ last_event' = [op |-> "cont_branch", res |-> "ok"]
       ELSE /\ UNCHANGED cont
            /\ last_event' = [op |-> "cont_branch", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stops>>

ContReplaceMessages(non_empty) ==
    /\ EnableContinuation
    /\ non_empty \in BOOLEAN
    /\ IF cont.active_req # 0 \/ cont.checkpoint # 0
       THEN /\ UNCHANGED cont
            /\ last_event' = [op |-> "cont_replace_messages", res |-> "rejected_active"]
       ELSE IF ~non_empty
            THEN /\ UNCHANGED cont
                 /\ last_event' = [op |-> "cont_replace_messages", res |-> "rejected_empty"]
            ELSE /\ cont.ops < MaxContOps
                 /\ cont' = [cont EXCEPT !.ops = @ + 1]
                 /\ last_event' = [op |-> "cont_replace_messages", non_empty |-> non_empty, res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, jobs, child, sub, turn, session_stops>>

ContinuationActions ==
    EnableContinuation /\
        ( \/ ContBeginRequest
          \/ \E out \in {"admitted", "refused"} : ContAssessDispatch(out)
          \/ ContFinishRefused
          \/ \E h \in (cont.live_handles \cup {0}) : ContDispatchWorkerDown(h)
          \/ ContDrainCleanup
          \/ ContCheckpointToolGroup
          \/ \E r \in ContReqProbes, c \in ContCpProbes : ContAdmitToolEffect(r, c)
          \/ \E r \in ContReqProbes, c \in ContCpProbes : ContCompleteToolEffect(r, c)
          \/ \E r \in ContReqProbes, c \in ContCpProbes : ContCancelUnadmittedTool(r, c)
          \/ \E r \in ContReqProbes, c \in ContCpProbes : ContStopWaitingTool(r, c)
          \/ ContFreezeDispatch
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

JobDecodeAccepts(rc, dup, ended_waiting, non_svc_ready) ==
    /\ rc <= MaxRunningJobs
    /\ ~dup
    /\ ~ended_waiting
    /\ ~non_svc_ready

JobAdmit(svc, wait_ready) ==
    /\ EnableJobLedger
    /\ svc \in (JobServices \cup {"none"})
    /\ wait_ready \in BOOLEAN
    /\ (svc = "none" => ~wait_ready)
    /\ IF svc # "none" /\ \E j \in job_running : jobs.services[j] = svc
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
                         IN /\ jobs' = [jobs EXCEPT !.status[slot] = "running",
                                                    !.services[slot] = svc,
                                                    !.mode[slot] = "foreground",
                                                    !.readiness[slot] = IF svc # "none" /\ wait_ready THEN "waiting" ELSE "none",
                                                    !.seq[slot] = jobs.next_seq,
                                                    !.notice[slot] = "none",
                                                    !.epoch[slot] = jobs.cur_epoch,
                                                    !.next_seq = @ + 1,
                                                    !.ops = @ + 1]
                            /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, child, sub, turn, session_stops>>

JobBackground(j) ==
    /\ EnableJobLedger
    /\ j \in JobSlots
    /\ IF jobs.status[j] = "running" /\ jobs.mode[j] = "foreground"
       THEN /\ jobs' = [jobs EXCEPT !.mode[j] = "background"]
            /\ last_event' = NoEvent
       ELSE /\ UNCHANGED jobs
            /\ last_event' = [op |-> "job_background", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, cont, child, sub, turn, session_stops>>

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
    /\ UNCHANGED <<prov, pers, conn, cont, child, sub, turn, session_stops>>

JobSettle(j, ep) ==
    /\ EnableJobLedger
    /\ j \in JobSlots
    /\ ep \in ({0, jobs.cur_epoch} \cup (IF jobs.epoch[j] # 0 THEN {jobs.epoch[j]} ELSE {}))
    /\ IF jobs.status[j] = "running" /\ ep = jobs.epoch[j]
       THEN /\ jobs' = [jobs EXCEPT !.status[j] = "settled",
                                    !.readiness[j] = IF jobs.readiness[j] = "waiting" THEN "timed_out" ELSE jobs.readiness[j],
                                    !.notice[j] = IF jobs.services[j] # "none" \/ jobs.mode[j] = "background" THEN "pending" ELSE "none"]
            /\ last_event' = NoEvent
       ELSE /\ UNCHANGED jobs
            /\ last_event' = [op |-> "job_settle", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, cont, child, sub, turn, session_stops>>

JobEpochBump ==
    /\ EnableJobLedger
    /\ jobs.cur_epoch < MaxJobEpochs
    /\ jobs' = [jobs EXCEPT !.cur_epoch = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, child, sub, turn, session_stops>>

JobDeliverNotice(j) ==
    /\ EnableJobLedger
    /\ j \in JobSlots
    /\ jobs.status[j] \in {"settled", "interrupted"}
    /\ jobs.notice[j] = "pending"
    /\ IF \A k \in JobHasPendingNotice : jobs.seq[j] <= jobs.seq[k]
       THEN /\ jobs' = [jobs EXCEPT !.notice[j] = "delivered"]
            /\ last_event' = [op |-> "job_deliver_notice", res |-> "ok"]
       ELSE /\ UNCHANGED jobs
            /\ last_event' = [op |-> "job_deliver_notice", slot |-> j, res |-> "out_of_order"]
    /\ UNCHANGED <<prov, pers, conn, cont, child, sub, turn, session_stops>>

JobRestore ==
    /\ EnableJobLedger
    /\ job_running # {}
    /\ jobs.ops < MaxJobOps
    /\ jobs' = [jobs EXCEPT
           !.status = [j \in JobSlots |-> IF jobs.status[j] = "running" THEN "interrupted" ELSE jobs.status[j]],
           !.readiness = [j \in JobSlots |-> IF jobs.status[j] = "running" /\ jobs.readiness[j] = "waiting" THEN "timed_out" ELSE jobs.readiness[j]],
           !.notice = [j \in JobSlots |-> IF jobs.status[j] = "running" /\ (jobs.services[j] # "none" \/ jobs.mode[j] = "background") THEN "pending" ELSE jobs.notice[j]],
           !.ops = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, child, sub, turn, session_stops>>

SvcForSlot(k) ==
    IF k = 1 /\ "svcA" \in JobServices THEN "svcA"
    ELSE IF k = 2 /\ "svcB" \in JobServices THEN "svcB"
    ELSE "none"

JobDecodeCandidate(rc, dup, ended_waiting, non_svc_ready) ==
    /\ EnableJobLedger
    /\ rc \in {1, MaxRunningJobs, MaxRunningJobs + 1}
    /\ dup \in BOOLEAN
    /\ ended_waiting \in BOOLEAN
    /\ non_svc_ready \in BOOLEAN
    /\ IF ~JobDecodeAccepts(rc, dup, ended_waiting, non_svc_ready)
       THEN /\ UNCHANGED jobs
            /\ last_event' = [op |-> "job_decode", res |-> "rejected"]
       ELSE /\ job_retained = {}
            /\ rc <= MaxJobSlots
            /\ jobs.ops < MaxJobOps
            /\ jobs' = [jobs EXCEPT
                   !.status = [j \in JobSlots |-> IF j <= rc THEN (IF ended_waiting /\ j = 1 THEN "settled" ELSE "running") ELSE "absent"],
                   !.services = [j \in JobSlots |-> IF j <= rc THEN (IF non_svc_ready /\ j = 1 THEN "none" ELSE IF dup THEN "svcA" ELSE SvcForSlot(j)) ELSE "none"],
                   !.mode = [j \in JobSlots |-> IF j <= rc THEN "foreground" ELSE "none"],
                   !.readiness = [j \in JobSlots |->
                        IF j <= rc /\ ((non_svc_ready /\ j = 1) \/ (ended_waiting /\ j = 1) \/ (~(non_svc_ready /\ j = 1) /\ (IF dup THEN "svcA" ELSE SvcForSlot(j)) # "none"))
                        THEN (IF non_svc_ready /\ j = 1 THEN "ready" ELSE "waiting")
                        ELSE "none"],
                   !.seq = [j \in JobSlots |-> IF j <= rc THEN jobs.next_seq + j - 1 ELSE 0],
                   !.notice = [j \in JobSlots |-> "none"],
                   !.epoch = [j \in JobSlots |-> IF j <= rc THEN jobs.cur_epoch ELSE 0],
                   !.next_seq = @ + rc,
                   !.ops = @ + 1]
            /\ last_event' = [op |-> "job_decode", rc |-> rc, dup |-> dup, ended_waiting |-> ended_waiting, non_svc_ready |-> non_svc_ready, res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, cont, child, sub, turn, session_stops>>

JobDecodeSnapshots ==
    { <<1, FALSE, FALSE, FALSE>>,
      <<MaxRunningJobs, FALSE, FALSE, FALSE>>,
      <<MaxRunningJobs + 1, FALSE, FALSE, FALSE>>,
      <<2, TRUE, FALSE, FALSE>>,
      <<1, FALSE, TRUE, FALSE>>,
      <<1, FALSE, FALSE, TRUE>> }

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
          \/ \E snap \in JobDecodeSnapshots : JobDecodeCandidate(snap[1], snap[2], snap[3], snap[4]) )

\* ---------------------------------------------------------------------------
\* 5b. ChildLedger & Children Actions
\* ---------------------------------------------------------------------------

EvictableChildren ==
    {c \in ChildSlots : child.status[c] \in {"ended_ok", "ended_failed"} /\ child.pending_notices[c] = 0 /\ child.waiters[c] = 0}

OldestEvictableChild ==
    CHOOSE c \in EvictableChildren : \A d \in EvictableChildren : child.seq[c] <= child.seq[d]

ChildAdmit ==
    /\ EnableChildLedger
    /\ child.admits < MaxChildAdmits
    /\ ((\E c \in ChildSlots : child.status[c] = "absent") \/ EvictableChildren # {})
    /\ LET slot ==
           IF \E c \in ChildSlots : child.status[c] = "absent"
           THEN CHOOSE c \in ChildSlots : child.status[c] = "absent"
           ELSE OldestEvictableChild
       IN /\ child' = [child EXCEPT !.status[slot] = "queued",
                                    !.seq[slot] = child.next_seq,
                                    !.runner[slot] = 0,
                                    !.session[slot] = FALSE,
                                    !.pending_notices[slot] = 0,
                                    !.waiters[slot] = 0,
                                    !.next_seq = @ + 1,
                                    !.admits = @ + 1]
          /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stops>>

ChildBindRunner(c, r) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ r \in Runners
    /\ IF child.status[c] = "queued" /\ child.runner[c] = 0 /\ r \in child.active_runners
       THEN /\ child' = [child EXCEPT !.runner[c] = r]
            /\ last_event' = NoEvent
       ELSE /\ UNCHANGED child
            /\ last_event' = [op |-> "child_bind_runner", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stops>>

ChildStartReady(c) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ child.status[c] = "queued"
    /\ child.runner[c] \in child.active_runners
    /\ Cardinality(child_running) < MaxRunningChildren
    /\ \A x \in ChildSlots : child.status[x] = "queued" => child.seq[c] <= child.seq[x]
    /\ child' = [child EXCEPT !.status[c] = "running"]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stops>>

ChildSettle(c, r, ok) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ r \in Runners
    /\ ok \in BOOLEAN
    /\ IF child.status[c] = "running" /\ child.runner[c] = r /\ r \in child.active_runners
       THEN /\ child' = [child EXCEPT !.status[c] = IF ok THEN "ended_ok" ELSE "ended_failed",
                                     !.pending_notices[c] = @ + 1,
                                     !.waiters[c] = 0,
                                     !.session[c] = ok,
                                     !.runner[c] = IF ok THEN r ELSE 0]
            /\ last_event' = NoEvent
       ELSE /\ UNCHANGED child
            /\ last_event' = [op |-> "child_settle", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stops>>

ChildDeliverNotice(c) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ child.pending_notices[c] > 0
    /\ child' = [child EXCEPT !.pending_notices[c] = @ - 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stops>>

ChildFollowUp(c) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ IF child.status[c] \in {"ended_ok", "ended_failed"} /\ child.session[c] /\ child.runner[c] \in child.active_runners
       THEN /\ child.follow_ups < MaxChildFollowUps
            /\ child' = [child EXCEPT !.status[c] = "queued",
                                      !.seq[c] = child.next_seq,
                                      !.next_seq = @ + 1,
                                      !.follow_ups = @ + 1]
            /\ last_event' = NoEvent
       ELSE /\ UNCHANGED child
            /\ last_event' = [op |-> "child_follow_up", res |-> "rejected"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stops>>

ChildCancelQueued(c) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ child.cancels < MaxChildCancels
    /\ child.status[c] = "queued"
    /\ child' = [child EXCEPT !.status[c] = "ended_failed",
                              !.runner[c] = 0,
                              !.session[c] = FALSE,
                              !.waiters[c] = 0,
                              !.cancels = @ + 1]
    /\ last_event' = [op |-> "child_cancel_queued", res |-> "ok"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stops>>

ChildFailStart(c) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ child.status[c] = "queued"
    /\ child' = [child EXCEPT !.status[c] = "ended_failed",
                              !.runner[c] = 0,
                              !.session[c] = FALSE,
                              !.waiters[c] = 0,
                              !.pending_notices[c] = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stops>>

ChildWait(c) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ IF child.status[c] \in {"queued", "running"}
       THEN /\ child.waiters[c] < MaxChildWaiters
            /\ child' = [child EXCEPT !.waiters[c] = @ + 1]
            /\ last_event' = NoEvent
       ELSE /\ UNCHANGED child
            /\ last_event' = [op |-> "child_wait", res |-> "immediate_ended"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stops>>

ChildRunnerDown(r) ==
    /\ EnableChildLedger
    /\ r \in child.active_runners
    /\ child.runner_crashes < MaxRunnerCrashes
    /\ child' = [child EXCEPT
           !.active_runners = @ \ {r},
           !.status = [c \in ChildSlots |->
               IF child.runner[c] = r /\ child.status[c] \in {"queued", "running"}
               THEN "ended_failed" ELSE child.status[c]],
           !.pending_notices = [c \in ChildSlots |->
               IF child.runner[c] = r /\ child.status[c] \in {"queued", "running"}
               THEN child.pending_notices[c] + 1 ELSE child.pending_notices[c]],
           !.waiters = [c \in ChildSlots |->
               IF child.runner[c] = r THEN 0 ELSE child.waiters[c]],
           !.runner = [c \in ChildSlots |->
               IF child.runner[c] = r THEN 0 ELSE child.runner[c]],
           !.session = [c \in ChildSlots |->
               IF child.runner[c] = r THEN FALSE ELSE child.session[c]],
           !.runner_crashes = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, sub, turn, session_stops>>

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
          \/ \E r \in child.active_runners : ChildRunnerDown(r) )

\* ---------------------------------------------------------------------------
\* 5c. SubscriberLifecycle Actions
\* ---------------------------------------------------------------------------

SubReserveEditor(c) ==
    /\ EnableSubscriberLifecycle
    /\ c \in Clients
    /\ IF c \in sub.editor_reservations
       THEN /\ UNCHANGED sub
            /\ last_event' = [op |-> "sub_reserve_editor", res |-> "double_reservation_rejected"]
       ELSE IF c \in sub.attachments
            THEN /\ UNCHANGED sub
                 /\ last_event' = [op |-> "sub_reserve_editor", res |-> "already_attached_rejected"]
            ELSE /\ sub.ops < MaxSubOps
                 /\ LET m == FreshNatId(sub.live_resources)
                        cancel_reclaim == IF sub.reclaim_timer # 0 THEN {sub.reclaim_timer} ELSE {}
                    IN /\ sub' = [sub EXCEPT !.editor_reservations = @ \cup {c},
                                            !.monitors[c] = m,
                                            !.reclaim_timer = 0,
                                            !.cleanup_bag = @ \cup cancel_reclaim,
                                            !.live_resources = @ \cup {m},
                                            !.ops = @ + 1]
                       /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, turn, session_stops>>

SubAttach(c, want_driver) ==
    /\ EnableSubscriberLifecycle
    /\ c \in Clients
    /\ want_driver \in BOOLEAN
    /\ IF c \in sub.attachments
       THEN IF want_driver
            THEN IF sub.driver = 0
                 THEN /\ sub' = [sub EXCEPT !.driver = c]
                      /\ last_event' = NoEvent
                 ELSE IF sub.driver = c
                      THEN /\ UNCHANGED sub
                           /\ last_event' = [op |-> "sub_attach", res |-> "already_driver"]
                      ELSE /\ UNCHANGED sub
                           /\ last_event' = [op |-> "sub_attach", res |-> "driver_conflict"]
            ELSE /\ UNCHANGED sub
                 /\ last_event' = [op |-> "sub_attach", res |-> "already_attached"]
       ELSE IF want_driver /\ sub.driver # 0
            THEN /\ UNCHANGED sub
                 /\ last_event' = [op |-> "sub_attach", res |-> "driver_conflict"]
            ELSE IF c \in sub.editor_reservations
                 THEN LET cancel_reclaim == IF sub.reclaim_timer # 0 THEN {sub.reclaim_timer} ELSE {}
                      IN /\ sub' = [sub EXCEPT !.editor_reservations = @ \ {c},
                                              !.attachments = @ \cup {c},
                                              !.driver = IF want_driver THEN c ELSE @,
                                              !.reclaim_timer = 0,
                                              !.cleanup_bag = @ \cup cancel_reclaim]
                         /\ last_event' = NoEvent
                 ELSE /\ sub.ops < MaxSubOps
                      /\ LET m == FreshNatId(sub.live_resources)
                             cancel_reclaim == IF sub.reclaim_timer # 0 THEN {sub.reclaim_timer} ELSE {}
                         IN /\ sub' = [sub EXCEPT !.attachments = @ \cup {c},
                                                 !.monitors[c] = m,
                                                 !.driver = IF want_driver THEN c ELSE @,
                                                 !.reclaim_timer = 0,
                                                 !.cleanup_bag = @ \cup cancel_reclaim,
                                                 !.live_resources = @ \cup {m},
                                                 !.ops = @ + 1]
                            /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, turn, session_stops>>

SubDetach(c) ==
    /\ EnableSubscriberLifecycle
    /\ c \in (sub.attachments \cup sub.editor_reservations)
    /\ sub' = [sub EXCEPT !.attachments = @ \ {c},
                          !.editor_reservations = @ \ {c},
                          !.driver = IF sub.driver = c THEN 0 ELSE @,
                          !.cleanup_bag = @ \cup {sub.monitors[c]},
                          !.monitors[c] = 0]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, turn, session_stops>>

SubMonitorDown(c) ==
    /\ EnableSubscriberLifecycle
    /\ c \in (sub.attachments \cup sub.editor_reservations)
    /\ sub' = [sub EXCEPT !.attachments = @ \ {c},
                          !.editor_reservations = @ \ {c},
                          !.driver = IF sub.driver = c THEN 0 ELSE @,
                          !.live_resources = @ \ {sub.monitors[c]},
                          !.monitors[c] = 0]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, turn, session_stops>>

SubScheduleReclaim ==
    /\ EnableSubscriberLifecycle
    /\ sub.attachments = {}
    /\ sub.editor_reservations = {}
    /\ sub.reclaim_timer = 0
    /\ sub.ops < MaxSubOps
    /\ LET t == FreshNatId(sub.live_resources)
       IN /\ sub' = [sub EXCEPT !.reclaim_timer = t,
                               !.live_resources = @ \cup {t},
                               !.ops = @ + 1]
          /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, turn, session_stops>>

SubReclaimDue(tok) ==
    /\ EnableSubscriberLifecycle
    /\ tok \in SubReclaimTokens
    /\ IF tok = sub.reclaim_timer /\ sub.reclaim_timer # 0 /\ sub.attachments = {} /\ sub.editor_reservations = {}
       THEN /\ sub' = [sub EXCEPT !.reclaim_timer = 0,
                                   !.live_resources = @ \ {tok}]
            /\ last_event' = [op |-> "sub_reclaim_due", tok |-> tok, res |-> "ok"]
       ELSE /\ UNCHANGED sub
            /\ last_event' = [op |-> "sub_reclaim_due", res |-> "stale"]
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, turn, session_stops>>

SubStopEffect ==
    sub' = [sub EXCEPT !.attachments = {},
                       !.editor_reservations = {},
                       !.driver = 0,
                       !.monitors = [c \in Clients |-> 0],
                       !.reclaim_timer = 0,
                       !.cleanup_bag = @ \cup HeldSubResources]

SubStop ==
    /\ EnableSubscriberLifecycle
    /\ sub.ops < MaxSubOps
    /\ (sub.attachments # {} \/ sub.editor_reservations # {} \/ sub.reclaim_timer # 0)
    /\ sub' = [sub EXCEPT !.attachments = {},
                          !.editor_reservations = {},
                          !.driver = 0,
                          !.monitors = [c \in Clients |-> 0],
                          !.reclaim_timer = 0,
                          !.cleanup_bag = @ \cup HeldSubResources,
                          !.ops = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, turn, session_stops>>

SubDrainCleanup ==
    /\ EnableSubscriberLifecycle
    /\ sub.cleanup_bag # {}
    /\ sub' = [sub EXCEPT !.live_resources = @ \ sub.cleanup_bag,
                          !.cleanup_bag = {}]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, turn, session_stops>>

SubscriberActions ==
    EnableSubscriberLifecycle /\
        ( \/ \E c \in Clients : SubReserveEditor(c)
          \/ \E c \in Clients, wd \in BOOLEAN : SubAttach(c, wd)
          \/ \E c \in (sub.attachments \cup sub.editor_reservations) : SubDetach(c)
          \/ \E c \in (sub.attachments \cup sub.editor_reservations) : SubMonitorDown(c)
          \/ SubScheduleReclaim
          \/ \E tok \in SubReclaimTokens : SubReclaimDue(tok)
          \/ SubStop
          \/ SubDrainCleanup )

\* ---------------------------------------------------------------------------
\* 5d. TurnExecution Actions
\* ---------------------------------------------------------------------------

TurnBegin ==
    /\ EnableTurnExecution
    /\ turn.phase = "idle"
    /\ turn.ops < MaxTurnOps
    /\ turn' = [turn EXCEPT !.phase = "running", !.ops = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, sub, session_stops>>

TurnSetAutoApprove(b) ==
    /\ EnableTurnExecution
    /\ b \in BOOLEAN
    /\ turn.auto_approve # b
    /\ turn.ops < MaxTurnOps
    /\ turn' = [turn EXCEPT !.auto_approve = b, !.ops = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, sub, session_stops>>

TurnRequestInteraction ==
    /\ EnableTurnExecution
    /\ turn.phase = "running"
    /\ turn.interaction = "none"
    /\ turn.ops < MaxTurnOps
    /\ IF turn.auto_approve
       THEN /\ turn' = [turn EXCEPT !.ops = @ + 1]
            /\ last_event' = NoEvent
       ELSE /\ turn' = [turn EXCEPT !.interaction = "pending", !.ops = @ + 1]
            /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, sub, session_stops>>

TurnResolveInteraction ==
    /\ EnableTurnExecution
    /\ turn.interaction = "pending"
    /\ turn' = [turn EXCEPT !.interaction = "none"]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, sub, session_stops>>

TurnToolStarted ==
    /\ EnableTurnExecution
    /\ IF turn.interaction = "pending"
       THEN /\ UNCHANGED turn
            /\ last_event' = [op |-> "turn_tool_started", res |-> "blocked_interaction_pending"]
       ELSE IF turn.phase # "running"
            THEN /\ UNCHANGED turn
                 /\ last_event' = [op |-> "turn_tool_started", res |-> "rejected_phase"]
            ELSE /\ turn.active_tools < MaxTurnTools
                 /\ turn.ops < MaxTurnOps
                 /\ turn' = [turn EXCEPT !.active_tools = @ + 1, !.ops = @ + 1]
                 /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, sub, session_stops>>

TurnToolCompleted ==
    /\ EnableTurnExecution
    /\ turn.phase = "running"
    /\ turn.active_tools > 0
    /\ turn' = [turn EXCEPT !.active_tools = @ - 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, sub, session_stops>>

TurnBeginCompletion ==
    /\ EnableTurnExecution
    /\ IF turn.phase # "running"
       THEN /\ UNCHANGED turn
            /\ last_event' = [op |-> "turn_begin_completion", res |-> "rejected_not_running"]
       ELSE IF turn.active_tools > 0
            THEN /\ UNCHANGED turn
                 /\ last_event' = [op |-> "turn_begin_completion", res |-> "rejected_active_tools"]
            ELSE IF turn.interaction = "pending"
                 THEN /\ UNCHANGED turn
                      /\ last_event' = [op |-> "turn_begin_completion", res |-> "rejected_pending_interaction"]
                 ELSE /\ turn' = [turn EXCEPT !.phase = "completing"]
                      /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, sub, session_stops>>

TurnFinishCompletion ==
    /\ EnableTurnExecution
    /\ turn.phase = "completing"
    /\ turn' = [turn EXCEPT !.phase = "idle"]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, sub, session_stops>>

TurnQueueMessage ==
    /\ EnableTurnExecution
    /\ turn.queued < MaxQueuedMsgs
    /\ turn.ops < MaxTurnOps
    /\ turn' = [turn EXCEPT !.queued = @ + 1, !.ops = @ + 1]
    /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, sub, session_stops>>

TurnSendQueuedNow ==
    /\ EnableTurnExecution
    /\ IF turn.phase # "idle"
       THEN /\ UNCHANGED turn
            /\ last_event' = [op |-> "turn_send_queued_now", res |-> "blocked_active_phase"]
       ELSE IF turn.queued = 0
            THEN /\ UNCHANGED turn
                 /\ last_event' = [op |-> "turn_send_queued_now", res |-> "empty"]
            ELSE /\ turn' = [turn EXCEPT !.queued = @ - 1, !.phase = "running"]
                 /\ last_event' = NoEvent
    /\ UNCHANGED <<prov, pers, conn, cont, jobs, child, sub, session_stops>>

TurnExecutionActions ==
    EnableTurnExecution /\
        ( \/ TurnBegin
          \/ \E b \in BOOLEAN : TurnSetAutoApprove(b)
          \/ TurnRequestInteraction
          \/ TurnResolveInteraction
          \/ TurnToolStarted
          \/ TurnToolCompleted
          \/ TurnBeginCompletion
          \/ TurnFinishCompletion
          \/ TurnQueueMessage
          \/ TurnSendQueuedNow )

\* ---------------------------------------------------------------------------
\* 6. Coordinated Session Teardown & Quiescence
\* ---------------------------------------------------------------------------

SessionStop ==
    /\ session_stops < MaxSessionStops
    /\ (EnableProvider /\ (prov.phase # "stopped" \/ prov.failed \/ prov.retry_attempts > 0))
       \/ (EnablePersistence /\ pers.timer # 0)
       \/ (EnableConnection /\ conn.op # "none")
       \/ (EnableContinuation /\ cont.active_req # 0)
       \/ (EnableJobLedger /\ (job_running # {} \/ JobHasPendingNotice # {}))
       \/ (EnableChildLedger /\ \E c \in ChildSlots : child.status[c] \in {"queued", "running"} \/ child.pending_notices[c] > 0 \/ child.waiters[c] > 0)
       \/ (EnableSubscriberLifecycle /\ (sub.attachments # {} \/ sub.editor_reservations # {} \/ sub.reclaim_timer # 0))
       \/ (EnableTurnExecution /\ (turn.phase # "idle" \/ turn.active_tools > 0 \/ turn.interaction # "none" \/ turn.queued > 0))
    /\ IF EnableProvider THEN ProviderStopEffect ELSE UNCHANGED prov
    /\ IF EnablePersistence THEN PersistCancelEffect ELSE UNCHANGED pers
    /\ IF EnableConnection THEN ConnInvalidateEffect ELSE UNCHANGED conn
    /\ IF EnableContinuation /\ cont.active_req # 0 THEN ContCancelRequestEffect ELSE UNCHANGED cont
    /\ IF EnableJobLedger
       THEN jobs' = [jobs EXCEPT
                !.status = [j \in JobSlots |-> IF jobs.status[j] = "running" THEN "interrupted" ELSE jobs.status[j]],
                !.readiness = [j \in JobSlots |-> IF jobs.status[j] = "running" /\ jobs.readiness[j] = "waiting" THEN "timed_out" ELSE jobs.readiness[j]],
                !.notice = [j \in JobSlots |-> IF jobs.notice[j] = "pending" \/ (jobs.status[j] = "running" /\ (jobs.services[j] # "none" \/ jobs.mode[j] = "background")) THEN "delivered" ELSE jobs.notice[j]]]
       ELSE UNCHANGED jobs
    /\ IF EnableChildLedger
       THEN child' = [child EXCEPT
                !.status = [c \in ChildSlots |-> IF child.status[c] \in {"queued", "running"} THEN "ended_failed" ELSE child.status[c]],
                !.runner = [c \in ChildSlots |-> 0],
                !.session = [c \in ChildSlots |-> FALSE],
                !.waiters = [c \in ChildSlots |-> 0],
                !.pending_notices = [c \in ChildSlots |-> 0]]
       ELSE UNCHANGED child
    /\ IF EnableSubscriberLifecycle THEN SubStopEffect ELSE UNCHANGED sub
    /\ IF EnableTurnExecution
       THEN turn' = [turn EXCEPT !.phase = "idle", !.active_tools = 0, !.interaction = "none", !.queued = 0]
       ELSE UNCHANGED turn
    /\ session_stops' = session_stops + 1
    /\ last_event' = [op |-> "session_stop", res |-> "ok"]
    /\ UNCHANGED active_subs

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

ChildLedgerQuiescent ==
    ~EnableChildLedger \/
        \A c \in ChildSlots :
            /\ child.status[c] \notin {"queued", "running"}
            /\ child.pending_notices[c] = 0
            /\ child.waiters[c] = 0

SubscriberQuiescent ==
    ~EnableSubscriberLifecycle \/
        /\ sub.reclaim_timer = 0
        /\ sub.cleanup_bag = {}
        /\ sub.live_resources = HeldSubResources

TurnExecutionQuiescent ==
    ~EnableTurnExecution \/
        /\ turn.phase = "idle"
        /\ turn.active_tools = 0
        /\ turn.interaction = "none"
        /\ turn.queued = 0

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

CoreState == <<prov, pers, conn, cont, jobs, child, sub, turn>>

ClearLastEvent ==
    /\ last_event # NoEvent
    /\ last_event' = NoEvent
    /\ UNCHANGED <<CoreState, session_stops, active_subs>>

RunSubsystem(s, sub_unchanged, Action) ==
    /\ Action
    /\ IF sub_unchanged
       THEN UNCHANGED active_subs
       ELSE /\ CanRunSub(s)
            /\ TouchSub(s)

RawNext ==
    \/ RunSubsystem("prov", prov' = prov, ProviderActions)
    \/ RunSubsystem("pers", pers' = pers, PersistenceActions)
    \/ RunSubsystem("conn", conn' = conn, ConnectionActions)
    \/ RunSubsystem("cont", cont' = cont, ContinuationActions)
    \/ RunSubsystem("jobs", jobs' = jobs, JobLedgerActions)
    \/ RunSubsystem("child", child' = child, ChildLedgerActions)
    \/ RunSubsystem("sub", sub' = sub, SubscriberActions)
    \/ RunSubsystem("turn", turn' = turn, TurnExecutionActions)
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
    /\ prov.phase = "running"
    /\ prov.health_timer # 0
    /\ ProviderHealthCheckDue(prov.health_timer)

ProviderRetryValid ==
    /\ EnableProvider
    /\ prov.phase = "stopped"
    /\ prov.failed
    /\ ProviderRetry

ProviderRetryDueValid ==
    /\ EnableProvider
    /\ prov.phase = "retrying"
    /\ prov.retry_timer # 0
    /\ ProviderRetryDue(prov.retry_timer)

PersistScheduleValid ==
    /\ EnablePersistence
    /\ pers.enabled
    /\ pers.dirty
    /\ pers.timer = 0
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

ChildBindRunnerValid ==
    /\ EnableChildLedger
    /\ \E c \in ChildSlots, r \in child.active_runners :
           child.status[c] = "queued" /\ child.runner[c] = 0 /\ ChildBindRunner(c, r)

ChildFailStartNoRunnerValid ==
    /\ EnableChildLedger
    /\ child.active_runners = {}
    /\ \E c \in ChildSlots : child.status[c] = "queued" /\ ChildFailStart(c)

ChildStartReadyValid ==
    /\ EnableChildLedger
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
    /\ sub.reclaim_timer # 0
    /\ sub.attachments = {}
    /\ sub.editor_reservations = {}
    /\ SubReclaimDue(sub.reclaim_timer)

TurnBeginCompletionValid ==
    /\ EnableTurnExecution
    /\ turn.phase = "running"
    /\ turn.active_tools = 0
    /\ turn.interaction = "none"
    /\ TurnBeginCompletion

TurnSendQueuedNowValid ==
    /\ EnableTurnExecution
    /\ turn.phase = "idle"
    /\ turn.queued > 0
    /\ TurnSendQueuedNow

DrainProgress ==
    /\ UNCHANGED active_subs
    /\ ( \/ (EnableProvider /\
              ( \/ ProviderAttach
                \/ ProviderHealthCheckDueValid
                \/ ProviderRetryValid
                \/ ProviderInstallRetryTimer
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
                \/ JobDeliverNoticeValid ))
         \/ (EnableChildLedger /\
              ( \/ ChildBindRunnerValid
                \/ ChildFailStartNoRunnerValid
                \/ ChildStartReadyValid
                \/ ChildSettleValid
                \/ ChildDeliverNoticeValid ))
         \/ (EnableSubscriberLifecycle /\
              ( \/ SubReclaimDueValid
                \/ SubDrainCleanup ))
         \/ (EnableTurnExecution /\
              ( \/ TurnToolCompleted
                \/ TurnResolveInteraction
                \/ TurnBeginCompletionValid
                \/ TurnFinishCompletion
                \/ TurnSendQueuedNowValid )) )

Fairness ==
    /\ WF_vars(ClearLastEvent)
    /\ WF_vars(DrainProgress)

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
          /\ conn.conversation \in Nat
          /\ conn.admission \in Nat
          /\ conn.worker \in Nat
          /\ conn.handles \subseteq conn.live_handles
          /\ conn.cleanup_bag \subseteq conn.live_handles)
    /\ (EnableContinuation =>
          /\ cont.active_req \in Nat
          /\ cont.checkpoint \in Nat
          /\ cont.tool_status \in {"none", "pending", "admitted", "completed"}
          /\ cont.tool_was_admitted \in BOOLEAN
          /\ cont.tool_completed_by \in {"none", "effect", "cancelled", "stopped", "reconciled"}
          /\ cont.dispatch \in {"none", "assessing", "admitted", "refused"}
          /\ cont.dispatch_frozen \in BOOLEAN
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
          /\ jobs.cur_epoch \in 1..MaxJobEpochs)
    /\ (EnableChildLedger =>
          /\ \A c \in ChildSlots :
                 /\ child.status[c] \in {"absent", "queued", "running", "ended_ok", "ended_failed"}
                 /\ child.seq[c] \in Nat
                 /\ child.runner[c] \in (Runners \cup {0})
                 /\ child.session[c] \in BOOLEAN
                 /\ child.pending_notices[c] \in Nat
                 /\ child.waiters[c] \in 0..MaxChildWaiters
          /\ child.active_runners \subseteq Runners)
    /\ (EnableSubscriberLifecycle =>
          /\ sub.attachments \subseteq Clients
          /\ sub.driver \in (Clients \cup {0})
          /\ sub.editor_reservations \subseteq Clients
          /\ \A c \in Clients : sub.monitors[c] \in Nat
          /\ sub.reclaim_timer \in Nat
          /\ sub.cleanup_bag \subseteq sub.live_resources)
    /\ (EnableTurnExecution =>
          /\ turn.phase \in {"idle", "running", "completing"}
          /\ turn.active_tools \in 0..MaxTurnTools
          /\ turn.interaction \in {"none", "pending"}
          /\ turn.auto_approve \in BOOLEAN
          /\ turn.queued \in 0..MaxQueuedMsgs)
    /\ session_stops \in 0..MaxSessionStops
    /\ active_subs \subseteq SubNames
    /\ Cardinality(active_subs) <= MaxConcurrentSubsystems
    /\ last_event.res \in {"ok", "stale", "rejected", "disabled", "ignored", "not_dirty",
                           "not_pending", "worker_already_registered", "stale_target",
                           "already_committed", "cancelled", "credential_store_failed", "superseded",
                           "effect_not_admitted", "rejected_active", "rejected_empty",
                           "error_service_already_running", "error_max_running",
                           "error_capacity_pending_notices", "out_of_order", "immediate_ended",
                           "double_reservation_rejected", "already_attached_rejected",
                           "already_driver", "driver_conflict", "already_attached",
                           "blocked_interaction_pending", "rejected_phase",
                           "rejected_not_running", "rejected_active_tools",
                           "rejected_pending_interaction", "blocked_active_phase", "empty"}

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
          /\ ((last_event'.op = "prov_retry" /\ ~prov.failed) => (last_event'.res = "rejected" /\ prov' = prov)) ]_vars

StaleProviderTimerInert ==
    [][ EnableProvider =>
          /\ ((last_event'.op = "prov_health_due" /\ last_event'.res = "stale") => prov' = prov)
          /\ ((last_event'.op = "prov_health_due" /\ last_event'.res = "ok")
              => (prov.phase = "running" /\ prov.health_timer # 0 /\ last_event'.tok = prov.health_timer))
          /\ ((last_event'.op = "prov_retry_due" /\ last_event'.res = "stale") => prov' = prov)
          /\ ((last_event'.op = "prov_retry_due" /\ last_event'.res = "ok")
              => (prov.phase = "retrying" /\ prov.retry_timer # 0 /\ last_event'.tok = prov.retry_timer)) ]_vars

\* --- 2. Persistence Debounce & Dirty Bookkeeping ---

DisabledPersistenceInert ==
    EnablePersistence => (~pers.enabled => (pers.timer = 0 /\ ~pers.dirty /\ ~pers.dirty_during_save /\ ~pers.saving))

SavingImpliesEnabledDirty ==
    EnablePersistence => (pers.saving => (pers.enabled /\ pers.dirty))

NoLeakedPersistenceTimer ==
    EnablePersistence =>
        LET held == IF pers.timer = 0 THEN {} ELSE {pers.timer}
        IN /\ pers.live_timers = (held \cup pers.cleanup_bag)
           /\ (held \cap pers.cleanup_bag = {})

DisabledPersistenceActionInert ==
    [][ (EnablePersistence /\ ~pers.enabled)
        => /\ pers' = pers
           /\ (last_event'.op \in {"persist_changed", "persist_scheduled", "persist_save_due"}
               => last_event'.res = "disabled") ]_vars

SaveDueRequiresDirty ==
    [][ (EnablePersistence /\ ~pers.saving /\ pers'.saving)
        => (pers.enabled /\ pers.dirty /\ pers.timer # 0 /\ pers'.timer = 0 /\ last_event'.op = "persist_save_due" /\ last_event'.res = "ok") ]_vars

NoLostDirtyDuringSave ==
    [][ (EnablePersistence /\ last_event'.op = "persist_saved" /\ pers.dirty_during_save)
        => pers'.dirty ]_vars

\* --- 3. Connection Setup Fencing ---

NoLeakedConnectionHandles ==
    EnableConnection =>
        /\ conn.live_handles = (conn.handles \cup conn.cleanup_bag)
        /\ (conn.handles \cap conn.cleanup_bag = {})
        /\ (conn.op # "pending" => (conn.handles = {} /\ conn.admission = 0 /\ conn.worker = 0))
        /\ (conn.op = "pending" =>
              /\ conn.admission # 0
              /\ conn.handles = ({conn.admission} \cup (IF conn.worker = 0 THEN {} ELSE {conn.worker})))

WorkerBoundOnlyWhenPending ==
    EnableConnection => (conn.worker # 0 => conn.op = "pending")

RegisterWorkerRequiresPending ==
    [][ EnableConnection =>
          /\ ((conn.worker = 0 /\ conn'.worker # 0)
              => (conn.op = "pending" /\ conn'.op = "pending" /\ conn'.op_ref = conn.op_ref /\ last_event'.op = "conn_register_worker" /\ last_event'.res = "ok"))
          /\ ((last_event'.op = "conn_register_worker" /\ conn.op # "pending")
              => (last_event'.res = "not_pending" /\ conn' = conn))
          /\ ((last_event'.op = "conn_register_worker" /\ conn.op = "pending" /\ conn.worker # 0)
              => (last_event'.res = "worker_already_registered" /\ conn' = conn)) ]_vars

ConnectionOpRefFenced ==
    [][ EnableConnection =>
          /\ ((last_event'.op = "conn_authorize" /\ last_event'.res = "ok")
              => (conn.op = "pending" /\ last_event'.ref = conn.op_ref /\ last_event'.target = conn.current_target
                  /\ conn.op_target = conn.current_target /\ conn.op_epoch = conn.epoch /\ last_event'.cred))
          /\ ((last_event'.op = "conn_authorize" /\ last_event'.res # "ok")
              => conn' = conn)
          /\ ((last_event'.op \in {"conn_cancel", "conn_commit", "conn_fail"} /\ last_event'.res # "ok")
              => conn' = conn)
          /\ ((last_event'.op \in {"conn_cancel", "conn_commit", "conn_fail"} /\ last_event'.res = "ok")
              => (conn.op = "pending" /\ last_event'.ref = conn.op_ref))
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
              => cont' = cont)
          /\ ((last_event'.op = "cont_replace_messages" /\ last_event'.res = "ok")
              => (cont.active_req = 0 /\ cont.checkpoint = 0 /\ last_event'.non_empty /\ cont'.has_boundaries = cont.has_boundaries)) ]_vars

MonotonicTranscriptId ==
    [][ EnableContinuation =>
          /\ cont'.transcript_id >= cont.transcript_id
          /\ ((last_event'.op = "cont_complete_external" /\ last_event'.res # "ok")
              => cont' = cont)
          /\ ((last_event'.op = "cont_complete_external" /\ last_event'.res = "ok")
              => (cont.active_req = 0 /\ cont.checkpoint = 0 /\ last_event'.tid > cont.transcript_id
                  /\ last_event'.tid <= MaxTranscriptId /\ cont'.transcript_id = last_event'.tid /\ cont'.checkpoint = 0)) ]_vars

\* --- 5a. JobLedger ---

UniqueRunningService ==
    EnableJobLedger =>
        /\ Cardinality(job_running) <= MaxRunningJobs
        /\ \A j1, j2 \in job_running :
               (j1 # j2 /\ jobs.services[j1] # "none") => jobs.services[j1] # jobs.services[j2]

JobReadinessValid ==
    EnableJobLedger =>
        \A j \in JobSlots :
            /\ (jobs.status[j] = "absent" => (jobs.readiness[j] = "none" /\ jobs.mode[j] = "none" /\ jobs.notice[j] = "none"))
            /\ (jobs.services[j] = "none" => jobs.readiness[j] = "none")
            /\ (jobs.status[j] \in {"settled", "interrupted"} => jobs.readiness[j] # "waiting")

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

JobDecodeValidatesSnapshots ==
    [][ EnableJobLedger =>
          /\ ((last_event'.op = "job_decode" /\ last_event'.res = "ok")
              => JobDecodeAccepts(last_event'.rc, last_event'.dup, last_event'.ended_waiting, last_event'.non_svc_ready))
          /\ ((last_event'.op = "job_decode" /\ last_event'.res # "ok")
              => jobs' = jobs) ]_vars

PendingNoticesPreservedOnEviction ==
    [][ (EnableJobLedger /\ last_event'.op # "session_stop") =>
          \A j \in JobSlots :
              (jobs.status[j] \in {"settled", "interrupted"} /\ jobs.notice[j] = "pending")
              => (jobs'.status[j] = jobs.status[j] /\ jobs'.seq[j] = jobs.seq[j] /\ jobs'.notice[j] \in {"pending", "delivered"}) ]_vars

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
        \A c \in ChildSlots :
            /\ (child.status[c] = "absent" => (child.runner[c] = 0 /\ ~child.session[c]))
            /\ (child.runner[c] # 0 => child.runner[c] \in child.active_runners)
            /\ (child.status[c] = "running" => (child.runner[c] # 0 /\ child.runner[c] \in child.active_runners))
            /\ ((child.status[c] = "queued" /\ child.session[c]) => (child.runner[c] # 0 /\ child.runner[c] \in child.active_runners))
            /\ (child.session[c] => (child.runner[c] # 0 /\ child.status[c] \in {"queued", "running", "ended_ok"}))

ChildWaitersOnlyWhenActive ==
    EnableChildLedger =>
        \A c \in ChildSlots : child.waiters[c] > 0 => child.status[c] \in {"queued", "running"}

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
              => child' = child) ]_vars

ChildNoticesNeverDropped ==
    [][ (EnableChildLedger /\ last_event'.op # "session_stop") =>
          \A c \in ChildSlots :
              /\ (child'.pending_notices[c] < child.pending_notices[c]
                  => child'.pending_notices[c] = child.pending_notices[c] - 1)
              /\ ((last_event'.op = "child_cancel_queued" /\ child.status[c] = "queued" /\ child'.status[c] = "ended_failed")
                  => child'.pending_notices[c] = child.pending_notices[c]) ]_vars

\* --- 5c. SubscriberLifecycle ---

SingleDriverExclusivity ==
    EnableSubscriberLifecycle =>
        /\ (sub.driver # 0 => sub.driver \in sub.attachments)
        /\ \A c \in Clients : (c \in sub.attachments /\ c # sub.driver) => (sub.driver # c)

DisjointAttachmentsAndReservations ==
    EnableSubscriberLifecycle =>
        /\ (sub.attachments \cap sub.editor_reservations = {})
        /\ (sub.driver \notin sub.editor_reservations)

NoLeakedSubscriberResources ==
    EnableSubscriberLifecycle =>
        /\ sub.live_resources = (HeldSubResources \cup sub.cleanup_bag)
        /\ (HeldSubResources \cap sub.cleanup_bag = {})
        /\ \A c \in Clients : (sub.monitors[c] # 0) <=> (c \in (sub.attachments \cup sub.editor_reservations))
        /\ (sub.reclaim_timer # 0 => (sub.attachments = {} /\ sub.editor_reservations = {}))

DoubleReservationRejected ==
    [][ EnableSubscriberLifecycle =>
          /\ (\A c \in (sub'.editor_reservations \ sub.editor_reservations) : c \notin sub.attachments)
          /\ ((last_event'.op = "sub_reserve_editor" /\ last_event'.res # "ok")
              => sub' = sub)
          /\ ((sub'.driver # 0 /\ sub'.driver # sub.driver)
              => sub.driver = 0)
          /\ ((last_event'.op = "sub_attach" /\ last_event'.res # "ok")
              => sub' = sub)
          /\ ((last_event'.op = "sub_reclaim_due" /\ last_event'.res = "ok")
              => (last_event'.tok = sub.reclaim_timer /\ sub.reclaim_timer # 0 /\ sub.attachments = {} /\ sub.editor_reservations = {}))
          /\ ((last_event'.op = "sub_reclaim_due" /\ last_event'.res # "ok")
              => sub' = sub) ]_vars

\* --- 5d. TurnExecution ---

TurnCompletionSafety ==
    EnableTurnExecution => (turn.phase = "completing" => (turn.active_tools = 0 /\ turn.interaction = "none"))

TurnGuardsEnforced ==
    [][ EnableTurnExecution =>
          /\ ((turn.auto_approve /\ turn.interaction = "none") => (turn'.interaction = "none"))
          /\ ((turn.interaction = "pending") => (turn'.active_tools <= turn.active_tools /\ (last_event'.op = "turn_tool_started" => last_event'.res = "blocked_interaction_pending")))
          /\ ((last_event'.op = "turn_begin_completion" /\ (turn.phase # "running" \/ turn.active_tools > 0 \/ turn.interaction = "pending"))
              => (last_event'.res # "ok" /\ turn' = turn))
          /\ ((last_event'.op = "turn_send_queued_now" /\ turn.phase # "idle")
              => (last_event'.res = "blocked_active_phase" /\ turn' = turn)) ]_vars

\* --- 6. Liveness ---

Progress == []<>AllQuiescent

=============================================================================
