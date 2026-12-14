----------------------- MODULE AgentSessionLifecycle -----------------------
(*
First-principles specification of Minga Agent Session resource ownership, timer/monitor/lease lifecycle, connection setup fencing, continuation tool-effect admission & branch safety, and job/child ledger uniqueness and fair FIFO scheduling.

Action                                  | Elixir owner (paths relative to lib/minga_agent/)
----------------------------------------+--------------------------------------------------
ProviderStart, ProviderInstallLease,    | session/provider_lifecycle.ex (start/1, install_lease/2, attach/3,
ProviderAttach, ProviderInstallHealth*, |   install_health_timer/2, health_check_due/2, failure/2, retry/1,
ProviderHealthCheckDue, ProviderFailure,|   install_retry_timer/3, retry_due/2, reset_retry/1, stop/1);
ProviderRetry, ProviderInstallRetry*,   | session.ex (provider startup, monitor/lease/timer cleanup)
ProviderRetryDue, ProviderResetRetry,   |
ProviderStop, ProviderDrainCleanup      |
PersistChanged, PersistScheduled,       | session/persistence.ex (changed/1, scheduled/3, save_due/2, saved/1,
PersistSaveDue, PersistSaved,           |   failed/1, cancel/1, restored/1);
PersistFailed, PersistToggle,           | session.ex (debounce timer lifecycle & cleanup)
PersistRestored, PersistDrainCleanup    |
ConnBegin, ConnRegisterWorker,          | session/connection.ex (begin/5, register_worker/2, authorize/4,
ConnAuthorize, ConnCancel,              |   cancel/1, committed/1, failed/1, dependency_down/2, invalidate/1,
ConnCommitted, ConnFailed,              |   selection_changed/1);
ConnDependencyDown, ConnSelectionChanged,| session.ex (connection setup worker & admission monitor cleanup)
ConnInvalidate, ConnDrainCleanup        |
ContBeginRequest, ContAssessDispatch,   | session/continuation.ex (begin_request/4, assess_dispatch/4,
ContDispatchWorkerDown,                 |   checkpoint_tool_group/4, admit_tool_effect/6, complete_tool_effect/5,
ContCheckpointToolGroup,                |   cancel_unadmitted_tool/4, stop_waiting_tool/5, freeze_dispatch_source/4,
ContAdmitToolEffect,                    |   complete/3, cancel/1, reconcile_interrupted/2, complete_external/2,
ContCompleteToolEffect,                 |   branch_at/3, switch_branch/2);
ContCancelUnadmittedTool,               | session/dispatch.ex (begin/2, assess/4)
ContStopWaitingTool, ContFreezeDispatch,|
ContCompleteRequest, ContCancelRequest, |
ContReconcileInterrupted,               |
ContCompleteExternal, ContBranchOp      |
JobAdmit, JobSettle, JobEpochBump,      | session/job_ledger.ex (admit/4, settle/7, deliver_notice/2, restore/2,
JobDeliverNotice, JobRestore,           |   decode/1);
JobDecodeCandidate                      | session/job_ledger/record.ex
ChildAdmit, ChildBindRunner,            | session/child_ledger.ex (admit/3, bind_runner/3, start_ready/1,
ChildStartReady, ChildSettle,           |   settle/6, deliver_notices/2, follow_up/3, cancel_queued/3,
ChildDeliverNotice, ChildFollowUp,      |   fail_start/4, runner_down/4);
ChildCancelQueued, ChildFailStart,      | session/child_ledger/record.ex
ChildRunnerDown                         |
SessionStop                             | session.ex (coordinated teardown across runtime subsystems)
Quiesce                                 | idle Session with all enabled ledgers, timers, and bags drained

This model complements specs/agent-turn/AgentTurn.tla: AgentTurn covers canonical vs display boundary ordering, compaction, and save-candidate boundary validation, while AgentSessionLifecycle models resource ownership, timer/lease/handle conservation, connection op_ref fencing, tool-effect admission gating, and ledger fairness/uniqueness.

Domain slices can be toggled independently via Enable* constants so each checks/*.cfg slice runs exhaustively within seconds, while simulate.cfg enables all six slices jointly for full-composition simulation.
*)

EXTENDS Naturals, FiniteSets

CONSTANTS
    EnableProvider,
    EnablePersistence,
    EnableConnection,
    EnableContinuation,
    EnableJobLedger,
    EnableChildLedger,

    \* Provider bounds
    MaxProviderStarts,
    MaxProviderFailures,
    MaxRetryAttempts,
    MaxHealthTimers,
    MaxProviderResets,

    \* Persistence bounds
    MaxPersistChanges,
    MaxPersistFailures,
    MaxPersistToggles,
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

    \* Cross-domain coordinated teardown bound
    MaxSessionStops

VARIABLES
    \* 1. Provider Lifecycle & Resource Conservation
    provider_phase,
    provider_lease,
    provider_health_timer,
    provider_retry_timer,
    provider_failed,
    retry_attempts,
    provider_cleanup_bag,
    provider_live_resources,
    provider_next_id,
    provider_starts,
    provider_failures,
    provider_health_installs,
    provider_resets,

    \* 2. Persistence Debounce & Dirty Bookkeeping
    persist_enabled,
    persist_dirty,
    persist_timer,
    persist_saving,
    persist_cleanup_bag,
    persist_live_timers,
    persist_next_id,
    persist_changes,
    persist_failures,
    persist_toggles,
    persist_restores,

    \* 3. Connection Setup Fencing
    conn_op,
    conn_op_ref,
    conn_op_target,
    conn_current_target,
    conn_epoch,
    conn_conversation,
    conn_admission,
    conn_worker,
    conn_handles,
    conn_cleanup_bag,
    conn_live_handles,
    conn_next_id,
    conn_ops,

    \* 4. Continuation Tool-Effect Admission & Branch Safety
    cont_active_req,
    cont_checkpoint,
    tool_status,
    tool_was_admitted,
    tool_completed_by,
    cont_dispatch,
    cont_dispatch_frozen,
    transcript_id,
    cont_branch_gen,
    cont_next_id,
    cont_reqs,
    cont_ops,

    \* 5a. JobLedger
    job_status,
    job_services,
    job_seq,
    job_notice,
    job_epoch,
    job_next_seq,
    job_cur_epoch,
    job_ops,
    job_bad_decode_accepted,

    \* 5b. ChildLedger
    child_status,
    child_seq,
    child_runner,
    child_session,
    child_notice,
    child_next_seq,
    active_runners,
    child_admits,
    child_follow_ups,
    child_cancels,
    runner_crashes,

    \* 6. Coordinated Session Stop
    session_stops

providerVars == <<provider_phase, provider_lease, provider_health_timer, provider_retry_timer,
                  provider_failed, retry_attempts, provider_cleanup_bag, provider_live_resources,
                  provider_next_id, provider_starts, provider_failures, provider_health_installs,
                  provider_resets>>

persistVars == <<persist_enabled, persist_dirty, persist_timer, persist_saving,
                 persist_cleanup_bag, persist_live_timers, persist_next_id,
                 persist_changes, persist_failures, persist_toggles, persist_restores>>

connVars == <<conn_op, conn_op_ref, conn_op_target, conn_current_target,
              conn_epoch, conn_conversation, conn_admission, conn_worker,
              conn_handles, conn_cleanup_bag, conn_live_handles, conn_next_id, conn_ops>>

contVars == <<cont_active_req, cont_checkpoint, tool_status, tool_was_admitted,
              tool_completed_by, cont_dispatch, cont_dispatch_frozen,
              transcript_id, cont_branch_gen, cont_next_id, cont_reqs, cont_ops>>

jobVars == <<job_status, job_services, job_seq, job_notice, job_epoch,
             job_next_seq, job_cur_epoch, job_ops, job_bad_decode_accepted>>

childVars == <<child_status, child_seq, child_runner, child_session, child_notice,
               child_next_seq, active_runners, child_admits, child_follow_ups,
               child_cancels, runner_crashes>>

vars == <<providerVars, persistVars, connVars, contVars, jobVars, childVars, session_stops>>

\* ---------------------------------------------------------------------------
\* Derived helpers
\* ---------------------------------------------------------------------------

ProviderHealthTokens == {0, provider_health_timer} \cup (IF provider_health_timer > 0 THEN {provider_health_timer - 1} ELSE {1})
ProviderRetryTokens == {0, provider_retry_timer} \cup (IF provider_retry_timer > 0 THEN {provider_retry_timer - 1} ELSE {1})
PersistTokens == {0, persist_timer} \cup (IF persist_timer > 0 THEN {persist_timer - 1} ELSE {1})
ConnRefs == {0, conn_op_ref} \cup (IF conn_op_ref > 0 THEN {conn_op_ref - 1} ELSE {1})
ContReqProbes == {0, cont_active_req} \cup (IF cont_active_req > 0 THEN {cont_active_req - 1} ELSE {1})
ContCpProbes == {0, cont_checkpoint} \cup (IF cont_checkpoint > 0 THEN {cont_checkpoint - 1} ELSE {1})

JobSlots == 1..MaxJobSlots
ChildSlots == 1..MaxChildSlots
Targets == 1..MaxTargets
Runners == 1..MaxRunners

HeldProviderResources ==
    (IF provider_lease # 0 THEN {[kind |-> "lease", id |-> provider_lease]} ELSE {})
    \cup (IF provider_health_timer # 0 THEN {[kind |-> "health", id |-> provider_health_timer]} ELSE {})
    \cup (IF provider_retry_timer # 0 THEN {[kind |-> "retry", id |-> provider_retry_timer]} ELSE {})

job_running == {j \in JobSlots : job_status[j] = "running"}
job_retained == {j \in JobSlots : job_status[j] # "absent"}

child_running == {c \in ChildSlots : child_status[c] = "running"}
child_retained == {c \in ChildSlots : child_status[c] # "absent"}

RegisterWorkerOutcome ==
    IF conn_op # "pending" THEN "not_pending"
    ELSE IF conn_worker # 0 THEN "worker_already_registered"
    ELSE "ok"

ConnAuthorizeAllowed(expected, ref) ==
    /\ conn_op = "pending"
    /\ conn_op_ref = ref
    /\ conn_op_target = expected
    /\ expected = conn_current_target

JobDecodeAccepts(running_cnt, dup_svc) ==
    /\ running_cnt <= MaxRunningJobs
    /\ ~dup_svc

\* ---------------------------------------------------------------------------
\* Initial State
\* ---------------------------------------------------------------------------

InitProvider ==
    /\ provider_phase = "stopped"
    /\ provider_lease = 0
    /\ provider_health_timer = 0
    /\ provider_retry_timer = 0
    /\ provider_failed = FALSE
    /\ retry_attempts = 0
    /\ provider_cleanup_bag = {}
    /\ provider_live_resources = {}
    /\ provider_next_id = 1
    /\ provider_starts = 0
    /\ provider_failures = 0
    /\ provider_health_installs = 0
    /\ provider_resets = 0

InitPersistence ==
    /\ persist_enabled \in (IF EnablePersistence THEN BOOLEAN ELSE {FALSE})
    /\ persist_dirty = FALSE
    /\ persist_timer = 0
    /\ persist_saving = FALSE
    /\ persist_cleanup_bag = {}
    /\ persist_live_timers = {}
    /\ persist_next_id = 1
    /\ persist_changes = 0
    /\ persist_failures = 0
    /\ persist_toggles = 0
    /\ persist_restores = 0

InitConnection ==
    /\ conn_op = "none"
    /\ conn_op_ref = 0
    /\ conn_op_target = 0
    /\ conn_current_target = 1
    /\ conn_epoch = 1
    /\ conn_conversation = 1
    /\ conn_admission = 0
    /\ conn_worker = 0
    /\ conn_handles = {}
    /\ conn_cleanup_bag = {}
    /\ conn_live_handles = {}
    /\ conn_next_id = 1
    /\ conn_ops = 0

InitContinuation ==
    /\ cont_active_req = 0
    /\ cont_checkpoint = 0
    /\ tool_status = "none"
    /\ tool_was_admitted = FALSE
    /\ tool_completed_by = "none"
    /\ cont_dispatch = "none"
    /\ cont_dispatch_frozen = FALSE
    /\ transcript_id = 0
    /\ cont_branch_gen = 0
    /\ cont_next_id = 1
    /\ cont_reqs = 0
    /\ cont_ops = 0

InitJobLedger ==
    /\ job_status = [j \in JobSlots |-> "absent"]
    /\ job_services = [j \in JobSlots |-> "none"]
    /\ job_seq = [j \in JobSlots |-> 0]
    /\ job_notice = [j \in JobSlots |-> "none"]
    /\ job_epoch = [j \in JobSlots |-> 0]
    /\ job_next_seq = 1
    /\ job_cur_epoch = 1
    /\ job_ops = 0
    /\ job_bad_decode_accepted = FALSE

InitChildLedger ==
    /\ child_status = [c \in ChildSlots |-> "absent"]
    /\ child_seq = [c \in ChildSlots |-> 0]
    /\ child_runner = [c \in ChildSlots |-> 0]
    /\ child_session = [c \in ChildSlots |-> FALSE]
    /\ child_notice = [c \in ChildSlots |-> "none"]
    /\ child_next_seq = 1
    /\ active_runners = Runners
    /\ child_admits = 0
    /\ child_follow_ups = 0
    /\ child_cancels = 0
    /\ runner_crashes = 0

Init ==
    /\ InitProvider
    /\ InitPersistence
    /\ InitConnection
    /\ InitContinuation
    /\ InitJobLedger
    /\ InitChildLedger
    /\ session_stops = 0

\* ---------------------------------------------------------------------------
\* 1. Provider Lifecycle & Resource Conservation Actions
\* ---------------------------------------------------------------------------

ProviderStart ==
    /\ EnableProvider
    /\ provider_phase = "stopped"
    /\ provider_starts < MaxProviderStarts
    /\ provider_phase' = "starting"
    /\ provider_starts' = provider_starts + 1
    /\ UNCHANGED <<provider_lease, provider_health_timer, provider_retry_timer,
                 provider_failed, retry_attempts, provider_cleanup_bag, provider_live_resources,
                 provider_next_id, provider_failures, provider_health_installs, provider_resets>>
    /\ UNCHANGED <<persistVars, connVars, contVars, jobVars, childVars, session_stops>>

ProviderInstallLease ==
    /\ EnableProvider
    /\ IF provider_phase = "starting" /\ provider_lease = 0
       THEN LET h == provider_next_id
            IN /\ provider_lease' = h
               /\ provider_next_id' = h + 1
               /\ provider_live_resources' = provider_live_resources \cup {[kind |-> "lease", id |-> h]}
               /\ UNCHANGED <<provider_phase, provider_health_timer, provider_retry_timer,
                            provider_failed, retry_attempts, provider_cleanup_bag,
                            provider_starts, provider_failures, provider_health_installs, provider_resets>>
       ELSE UNCHANGED providerVars
    /\ UNCHANGED <<persistVars, connVars, contVars, jobVars, childVars, session_stops>>

ProviderAttach ==
    /\ EnableProvider
    /\ provider_phase = "starting"
    /\ provider_phase' = "running"
    /\ UNCHANGED <<provider_lease, provider_health_timer, provider_retry_timer,
                 provider_failed, retry_attempts, provider_cleanup_bag, provider_live_resources,
                 provider_next_id, provider_starts, provider_failures, provider_health_installs,
                 provider_resets>>
    /\ UNCHANGED <<persistVars, connVars, contVars, jobVars, childVars, session_stops>>

ProviderInstallHealthTimer ==
    /\ EnableProvider
    /\ IF provider_phase = "running" /\ provider_health_timer = 0 /\ provider_health_installs < MaxHealthTimers
       THEN LET h == provider_next_id
            IN /\ provider_health_timer' = h
               /\ provider_next_id' = h + 1
               /\ provider_health_installs' = provider_health_installs + 1
               /\ provider_live_resources' = provider_live_resources \cup {[kind |-> "health", id |-> h]}
               /\ UNCHANGED <<provider_phase, provider_lease, provider_retry_timer,
                            provider_failed, retry_attempts, provider_cleanup_bag,
                            provider_starts, provider_failures, provider_resets>>
       ELSE UNCHANGED providerVars
    /\ UNCHANGED <<persistVars, connVars, contVars, jobVars, childVars, session_stops>>

ProviderHealthCheckDue(tok) ==
    /\ EnableProvider
    /\ IF provider_phase = "running" /\ provider_health_timer # 0 /\ tok = provider_health_timer
       THEN /\ provider_health_timer' = 0
            /\ provider_live_resources' = provider_live_resources \ {[kind |-> "health", id |-> tok]}
            /\ UNCHANGED <<provider_phase, provider_lease, provider_retry_timer,
                         provider_failed, retry_attempts, provider_cleanup_bag,
                         provider_next_id, provider_starts, provider_failures,
                         provider_health_installs, provider_resets>>
       ELSE UNCHANGED providerVars
    /\ UNCHANGED <<persistVars, connVars, contVars, jobVars, childVars, session_stops>>

ProviderFailure ==
    /\ EnableProvider
    /\ provider_phase \in {"starting", "running"}
    /\ provider_failures < MaxProviderFailures
    /\ LET released ==
           (IF provider_lease # 0 THEN {[kind |-> "lease", id |-> provider_lease]} ELSE {})
           \cup (IF provider_health_timer # 0 THEN {[kind |-> "health", id |-> provider_health_timer]} ELSE {})
       IN /\ provider_phase' = "stopped"
          /\ provider_failed' = TRUE
          /\ provider_lease' = 0
          /\ provider_health_timer' = 0
          /\ provider_cleanup_bag' = provider_cleanup_bag \cup released
          /\ provider_failures' = provider_failures + 1
          /\ UNCHANGED <<provider_retry_timer, retry_attempts, provider_live_resources,
                       provider_next_id, provider_starts, provider_health_installs, provider_resets>>
    /\ UNCHANGED <<persistVars, connVars, contVars, jobVars, childVars, session_stops>>

ProviderRetry ==
    /\ EnableProvider
    /\ IF provider_phase = "stopped" /\ provider_failed
       THEN /\ IF retry_attempts < MaxRetryAttempts
               THEN /\ provider_phase' = "retrying"
                    /\ retry_attempts' = retry_attempts + 1
                    /\ provider_retry_timer' = 0
               ELSE /\ provider_phase' = "terminal_failure"
                    /\ UNCHANGED <<retry_attempts, provider_retry_timer>>
            /\ UNCHANGED <<provider_lease, provider_health_timer, provider_failed,
                         provider_cleanup_bag, provider_live_resources, provider_next_id,
                         provider_starts, provider_failures, provider_health_installs, provider_resets>>
       ELSE UNCHANGED providerVars
    /\ UNCHANGED <<persistVars, connVars, contVars, jobVars, childVars, session_stops>>

ProviderInstallRetryTimer ==
    /\ EnableProvider
    /\ IF provider_phase = "retrying" /\ provider_retry_timer = 0
       THEN LET h == provider_next_id
            IN /\ provider_retry_timer' = h
               /\ provider_next_id' = h + 1
               /\ provider_live_resources' = provider_live_resources \cup {[kind |-> "retry", id |-> h]}
               /\ UNCHANGED <<provider_phase, provider_lease, provider_health_timer,
                            provider_failed, retry_attempts, provider_cleanup_bag,
                            provider_starts, provider_failures, provider_health_installs, provider_resets>>
       ELSE UNCHANGED providerVars
    /\ UNCHANGED <<persistVars, connVars, contVars, jobVars, childVars, session_stops>>

ProviderRetryDue(tok) ==
    /\ EnableProvider
    /\ IF provider_phase = "retrying" /\ provider_retry_timer # 0 /\ tok = provider_retry_timer
       THEN /\ provider_phase' = "starting"
            /\ provider_retry_timer' = 0
            /\ provider_live_resources' = provider_live_resources \ {[kind |-> "retry", id |-> tok]}
            /\ UNCHANGED <<provider_lease, provider_health_timer, provider_failed,
                         retry_attempts, provider_cleanup_bag, provider_next_id,
                         provider_starts, provider_failures, provider_health_installs, provider_resets>>
       ELSE UNCHANGED providerVars
    /\ UNCHANGED <<persistVars, connVars, contVars, jobVars, childVars, session_stops>>

ProviderResetRetry ==
    /\ EnableProvider
    /\ provider_resets < MaxProviderResets
    /\ provider_failed \/ retry_attempts > 0 \/ provider_phase \in {"retrying", "terminal_failure"}
    /\ LET released ==
           IF provider_phase = "retrying" /\ provider_retry_timer # 0
           THEN {[kind |-> "retry", id |-> provider_retry_timer]}
           ELSE IF provider_phase = "running" /\ provider_health_timer # 0
                THEN {[kind |-> "health", id |-> provider_health_timer]}
                ELSE {}
       IN /\ provider_phase' = IF provider_phase \in {"retrying", "terminal_failure"} THEN "stopped" ELSE provider_phase
          /\ provider_health_timer' = IF provider_phase = "running" THEN 0 ELSE provider_health_timer
          /\ provider_retry_timer' = IF provider_phase = "retrying" THEN 0 ELSE provider_retry_timer
          /\ provider_failed' = FALSE
          /\ retry_attempts' = 0
          /\ provider_cleanup_bag' = provider_cleanup_bag \cup released
          /\ provider_resets' = provider_resets + 1
          /\ UNCHANGED <<provider_lease, provider_live_resources, provider_next_id,
                       provider_starts, provider_failures, provider_health_installs>>
    /\ UNCHANGED <<persistVars, connVars, contVars, jobVars, childVars, session_stops>>

ProviderStopEffect ==
    /\ provider_phase' = "stopped"
    /\ provider_lease' = 0
    /\ provider_health_timer' = 0
    /\ provider_retry_timer' = 0
    /\ provider_failed' = FALSE
    /\ retry_attempts' = 0
    /\ provider_cleanup_bag' = provider_cleanup_bag \cup HeldProviderResources
    /\ UNCHANGED <<provider_live_resources, provider_next_id, provider_starts,
                 provider_failures, provider_health_installs, provider_resets>>

ProviderStop ==
    /\ EnableProvider
    /\ provider_resets < MaxProviderResets
    /\ provider_phase # "stopped" \/ provider_failed \/ retry_attempts > 0
    /\ ProviderStopEffect
    /\ provider_resets' = provider_resets + 1
    /\ UNCHANGED <<persistVars, connVars, contVars, jobVars, childVars, session_stops>>

ProviderDrainCleanup ==
    /\ EnableProvider
    /\ provider_cleanup_bag # {}
    /\ provider_live_resources' = provider_live_resources \ provider_cleanup_bag
    /\ provider_cleanup_bag' = {}
    /\ UNCHANGED <<provider_phase, provider_lease, provider_health_timer, provider_retry_timer,
                 provider_failed, retry_attempts, provider_next_id, provider_starts,
                 provider_failures, provider_health_installs, provider_resets>>
    /\ UNCHANGED <<persistVars, connVars, contVars, jobVars, childVars, session_stops>>

ProviderActions ==
    \/ ProviderStart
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
    \/ ProviderDrainCleanup

\* ---------------------------------------------------------------------------
\* 2. Persistence Debounce & Dirty Bookkeeping Actions
\* ---------------------------------------------------------------------------

PersistChanged ==
    /\ EnablePersistence
    /\ persist_changes < MaxPersistChanges
    /\ IF persist_enabled
       THEN /\ persist_dirty' = TRUE
            /\ persist_timer' = 0
            /\ persist_cleanup_bag' = persist_cleanup_bag \cup (IF persist_timer # 0 THEN {persist_timer} ELSE {})
            /\ persist_changes' = persist_changes + 1
            /\ UNCHANGED <<persist_enabled, persist_saving, persist_live_timers,
                         persist_next_id, persist_failures, persist_toggles, persist_restores>>
       ELSE UNCHANGED persistVars
    /\ UNCHANGED <<providerVars, connVars, contVars, jobVars, childVars, session_stops>>

PersistScheduled ==
    /\ EnablePersistence
    /\ IF persist_enabled /\ persist_dirty /\ persist_timer = 0
       THEN LET t == persist_next_id
            IN /\ persist_timer' = t
               /\ persist_next_id' = t + 1
               /\ persist_live_timers' = persist_live_timers \cup {t}
               /\ UNCHANGED <<persist_enabled, persist_dirty, persist_saving, persist_cleanup_bag,
                            persist_changes, persist_failures, persist_toggles, persist_restores>>
       ELSE UNCHANGED persistVars
    /\ UNCHANGED <<providerVars, connVars, contVars, jobVars, childVars, session_stops>>

PersistSaveDue(tok) ==
    /\ EnablePersistence
    /\ IF persist_enabled /\ persist_dirty /\ persist_timer # 0 /\ tok = persist_timer /\ ~persist_saving
       THEN /\ persist_timer' = 0
            /\ persist_saving' = TRUE
            /\ persist_live_timers' = persist_live_timers \ {tok}
            /\ UNCHANGED <<persist_enabled, persist_dirty, persist_cleanup_bag, persist_next_id,
                         persist_changes, persist_failures, persist_toggles, persist_restores>>
       ELSE UNCHANGED persistVars
    /\ UNCHANGED <<providerVars, connVars, contVars, jobVars, childVars, session_stops>>

PersistSaved ==
    /\ EnablePersistence
    /\ persist_saving
    /\ persist_saving' = FALSE
    /\ persist_dirty' = FALSE
    /\ persist_timer' = 0
    /\ persist_cleanup_bag' = persist_cleanup_bag \cup (IF persist_timer # 0 THEN {persist_timer} ELSE {})
    /\ UNCHANGED <<persist_enabled, persist_live_timers, persist_next_id,
                 persist_changes, persist_failures, persist_toggles, persist_restores>>
    /\ UNCHANGED <<providerVars, connVars, contVars, jobVars, childVars, session_stops>>

PersistFailed ==
    /\ EnablePersistence
    /\ persist_saving
    /\ persist_failures < MaxPersistFailures
    /\ persist_saving' = FALSE
    /\ persist_dirty' = IF persist_enabled THEN persist_dirty ELSE FALSE
    /\ persist_timer' = 0
    /\ persist_cleanup_bag' = persist_cleanup_bag \cup (IF persist_timer # 0 THEN {persist_timer} ELSE {})
    /\ persist_failures' = persist_failures + 1
    /\ UNCHANGED <<persist_enabled, persist_live_timers, persist_next_id,
                 persist_changes, persist_toggles, persist_restores>>
    /\ UNCHANGED <<providerVars, connVars, contVars, jobVars, childVars, session_stops>>

PersistToggle ==
    /\ EnablePersistence
    /\ persist_toggles < MaxPersistToggles
    /\ IF persist_enabled
       THEN /\ persist_enabled' = FALSE
            /\ persist_dirty' = FALSE
            /\ persist_timer' = 0
            /\ persist_saving' = FALSE
            /\ persist_cleanup_bag' = persist_cleanup_bag \cup (IF persist_timer # 0 THEN {persist_timer} ELSE {})
            /\ persist_toggles' = persist_toggles + 1
            /\ UNCHANGED <<persist_live_timers, persist_next_id, persist_changes,
                         persist_failures, persist_restores>>
       ELSE /\ persist_enabled' = TRUE
            /\ persist_toggles' = persist_toggles + 1
            /\ UNCHANGED <<persist_dirty, persist_timer, persist_saving, persist_cleanup_bag,
                         persist_live_timers, persist_next_id, persist_changes,
                         persist_failures, persist_restores>>
    /\ UNCHANGED <<providerVars, connVars, contVars, jobVars, childVars, session_stops>>

PersistCancelEffect ==
    /\ persist_timer' = 0
    /\ persist_cleanup_bag' = persist_cleanup_bag \cup (IF persist_timer # 0 THEN {persist_timer} ELSE {})
    /\ UNCHANGED <<persist_enabled, persist_dirty, persist_saving, persist_live_timers,
                 persist_next_id, persist_changes, persist_failures, persist_toggles, persist_restores>>

PersistRestored ==
    /\ EnablePersistence
    /\ persist_restores < MaxPersistRestores
    /\ persist_dirty \/ persist_timer # 0 \/ persist_saving
    /\ persist_dirty' = FALSE
    /\ persist_timer' = 0
    /\ persist_saving' = FALSE
    /\ persist_cleanup_bag' = persist_cleanup_bag \cup (IF persist_timer # 0 THEN {persist_timer} ELSE {})
    /\ persist_restores' = persist_restores + 1
    /\ UNCHANGED <<persist_enabled, persist_live_timers, persist_next_id,
                 persist_changes, persist_failures, persist_toggles>>
    /\ UNCHANGED <<providerVars, connVars, contVars, jobVars, childVars, session_stops>>

PersistDrainCleanup ==
    /\ EnablePersistence
    /\ persist_cleanup_bag # {}
    /\ persist_live_timers' = persist_live_timers \ persist_cleanup_bag
    /\ persist_cleanup_bag' = {}
    /\ UNCHANGED <<persist_enabled, persist_dirty, persist_timer, persist_saving,
                 persist_next_id, persist_changes, persist_failures, persist_toggles, persist_restores>>
    /\ UNCHANGED <<providerVars, connVars, contVars, jobVars, childVars, session_stops>>

PersistenceActions ==
    \/ PersistChanged
    \/ PersistScheduled
    \/ \E tok \in PersistTokens : PersistSaveDue(tok)
    \/ PersistSaved
    \/ PersistFailed
    \/ PersistToggle
    \/ PersistRestored
    \/ PersistDrainCleanup

\* ---------------------------------------------------------------------------
\* 3. Connection Setup Fencing Actions
\* ---------------------------------------------------------------------------

ConnBegin(target) ==
    /\ EnableConnection
    /\ conn_ops < MaxConnOps
    /\ target \in Targets
    /\ LET ref == conn_next_id
           adm == conn_next_id + 1
           displaced == IF conn_op = "pending" THEN conn_handles ELSE {}
       IN /\ conn_op' = "pending"
          /\ conn_op_ref' = ref
          /\ conn_op_target' = target
          /\ conn_admission' = adm
          /\ conn_worker' = 0
          /\ conn_handles' = {adm}
          /\ conn_cleanup_bag' = conn_cleanup_bag \cup displaced
          /\ conn_live_handles' = conn_live_handles \cup {adm}
          /\ conn_next_id' = conn_next_id + 2
          /\ conn_ops' = conn_ops + 1
          /\ UNCHANGED <<conn_current_target, conn_epoch, conn_conversation>>
    /\ UNCHANGED <<providerVars, persistVars, contVars, jobVars, childVars, session_stops>>

ConnRegisterWorker ==
    /\ EnableConnection
    /\ IF RegisterWorkerOutcome = "ok"
       THEN LET w == conn_next_id
            IN /\ conn_worker' = w
               /\ conn_handles' = conn_handles \cup {w}
               /\ conn_live_handles' = conn_live_handles \cup {w}
               /\ conn_next_id' = w + 1
               /\ UNCHANGED <<conn_op, conn_op_ref, conn_op_target, conn_current_target,
                            conn_epoch, conn_conversation, conn_admission, conn_cleanup_bag, conn_ops>>
       ELSE UNCHANGED connVars
    /\ UNCHANGED <<providerVars, persistVars, contVars, jobVars, childVars, session_stops>>

ConnAuthorize(expected, ref) ==
    /\ EnableConnection
    /\ expected \in Targets
    /\ ref \in 0..conn_next_id
    /\ UNCHANGED vars

ConnFinishPending(ref, outcome) ==
    /\ EnableConnection
    /\ outcome \in {"cancelled", "committed", "failed"}
    /\ IF conn_op = "pending" /\ ref = conn_op_ref
       THEN /\ conn_op' = outcome
            /\ conn_cleanup_bag' = conn_cleanup_bag \cup conn_handles
            /\ conn_admission' = 0
            /\ conn_worker' = 0
            /\ conn_handles' = {}
            /\ UNCHANGED <<conn_op_ref, conn_op_target, conn_current_target,
                         conn_epoch, conn_conversation, conn_live_handles, conn_next_id, conn_ops>>
       ELSE UNCHANGED connVars
    /\ UNCHANGED <<providerVars, persistVars, contVars, jobVars, childVars, session_stops>>

ConnCancel(ref) == ConnFinishPending(ref, "cancelled")
ConnCommitted(ref) == ConnFinishPending(ref, "committed")
ConnFailed(ref) == ConnFinishPending(ref, "failed")

ConnDependencyDown(dep) ==
    /\ EnableConnection
    /\ IF conn_op = "pending" /\ dep \in conn_handles
       THEN /\ conn_op' = "cancelled"
            /\ conn_cleanup_bag' = conn_cleanup_bag \cup (conn_handles \ {dep})
            /\ conn_live_handles' = conn_live_handles \ {dep}
            /\ conn_admission' = 0
            /\ conn_worker' = 0
            /\ conn_handles' = {}
            /\ UNCHANGED <<conn_op_ref, conn_op_target, conn_current_target,
                         conn_epoch, conn_conversation, conn_next_id, conn_ops>>
       ELSE UNCHANGED connVars
    /\ UNCHANGED <<providerVars, persistVars, contVars, jobVars, childVars, session_stops>>

ConnSelectionChanged(new_target) ==
    /\ EnableConnection
    /\ conn_ops < MaxConnOps
    /\ new_target \in Targets
    /\ new_target # conn_current_target
    /\ conn_current_target' = new_target
    /\ conn_epoch' = conn_epoch + 1
    /\ conn_ops' = conn_ops + 1
    /\ UNCHANGED <<conn_op, conn_op_ref, conn_op_target, conn_conversation,
                 conn_admission, conn_worker, conn_handles, conn_cleanup_bag,
                 conn_live_handles, conn_next_id>>
    /\ UNCHANGED <<providerVars, persistVars, contVars, jobVars, childVars, session_stops>>

ConnInvalidateEffect ==
    /\ conn_epoch' = conn_epoch + 1
    /\ conn_conversation' = conn_conversation + 1
    /\ conn_op' = "none"
    /\ conn_op_ref' = 0
    /\ conn_op_target' = 0
    /\ conn_cleanup_bag' = conn_cleanup_bag \cup (IF conn_op = "pending" THEN conn_handles ELSE {})
    /\ conn_admission' = 0
    /\ conn_worker' = 0
    /\ conn_handles' = {}
    /\ UNCHANGED <<conn_current_target, conn_live_handles, conn_next_id>>

ConnInvalidate ==
    /\ EnableConnection
    /\ conn_ops < MaxConnOps
    /\ conn_op # "none"
    /\ ConnInvalidateEffect
    /\ conn_ops' = conn_ops + 1
    /\ UNCHANGED <<providerVars, persistVars, contVars, jobVars, childVars, session_stops>>

ConnDrainCleanup ==
    /\ EnableConnection
    /\ conn_cleanup_bag # {}
    /\ conn_live_handles' = conn_live_handles \ conn_cleanup_bag
    /\ conn_cleanup_bag' = {}
    /\ UNCHANGED <<conn_op, conn_op_ref, conn_op_target, conn_current_target,
                 conn_epoch, conn_conversation, conn_admission, conn_worker,
                 conn_handles, conn_next_id, conn_ops>>
    /\ UNCHANGED <<providerVars, persistVars, contVars, jobVars, childVars, session_stops>>

ConnectionActions ==
    \/ \E t \in Targets : ConnBegin(t)
    \/ ConnRegisterWorker
    \/ \E t \in Targets, ref \in ConnRefs : ConnAuthorize(t, ref)
    \/ \E ref \in ConnRefs : ConnCancel(ref)
    \/ \E ref \in ConnRefs : ConnCommitted(ref)
    \/ \E ref \in ConnRefs : ConnFailed(ref)
    \/ \E dep \in conn_live_handles : ConnDependencyDown(dep)
    \/ \E t \in Targets : ConnSelectionChanged(t)
    \/ ConnInvalidate
    \/ ConnDrainCleanup

\* ---------------------------------------------------------------------------
\* 4. Continuation Tool-Effect Admission & Branch Safety Actions
\* ---------------------------------------------------------------------------

ContBeginRequest ==
    /\ EnableContinuation
    /\ cont_active_req = 0
    /\ cont_checkpoint = 0
    /\ cont_reqs < MaxContReqs
    /\ cont_active_req' = cont_next_id
    /\ cont_dispatch' = "assessing"
    /\ cont_next_id' = cont_next_id + 1
    /\ cont_reqs' = cont_reqs + 1
    /\ UNCHANGED <<cont_checkpoint, tool_status, tool_was_admitted, tool_completed_by,
                 cont_dispatch_frozen, transcript_id, cont_branch_gen, cont_ops>>
    /\ UNCHANGED <<providerVars, persistVars, connVars, jobVars, childVars, session_stops>>

ContAssessDispatch ==
    /\ EnableContinuation
    /\ cont_active_req # 0
    /\ cont_dispatch = "assessing"
    /\ cont_dispatch' = "admitted"
    /\ UNCHANGED <<cont_active_req, cont_checkpoint, tool_status, tool_was_admitted,
                 tool_completed_by, cont_dispatch_frozen, transcript_id,
                 cont_branch_gen, cont_next_id, cont_reqs, cont_ops>>
    /\ UNCHANGED <<providerVars, persistVars, connVars, jobVars, childVars, session_stops>>

ContDispatchWorkerDown ==
    /\ EnableContinuation
    /\ cont_dispatch # "none"
    /\ cont_dispatch' = "none"
    /\ UNCHANGED <<cont_active_req, cont_checkpoint, tool_status, tool_was_admitted,
                 tool_completed_by, cont_dispatch_frozen, transcript_id,
                 cont_branch_gen, cont_next_id, cont_reqs, cont_ops>>
    /\ UNCHANGED <<providerVars, persistVars, connVars, jobVars, childVars, session_stops>>

ContCheckpointToolGroup ==
    /\ EnableContinuation
    /\ cont_active_req # 0
    /\ cont_checkpoint = 0
    /\ cont_checkpoint' = cont_next_id
    /\ tool_status' = "pending"
    /\ tool_was_admitted' = FALSE
    /\ tool_completed_by' = "none"
    /\ cont_dispatch_frozen' = FALSE
    /\ cont_next_id' = cont_next_id + 1
    /\ UNCHANGED <<cont_active_req, cont_dispatch, transcript_id, cont_branch_gen, cont_reqs, cont_ops>>
    /\ UNCHANGED <<providerVars, persistVars, connVars, jobVars, childVars, session_stops>>

ContAdmitToolEffect(req_id, cp_id) ==
    /\ EnableContinuation
    /\ IF /\ cont_active_req # 0 /\ req_id = cont_active_req
          /\ cont_checkpoint # 0 /\ cp_id = cont_checkpoint
          /\ tool_status = "pending"
       THEN /\ tool_status' = "admitted"
            /\ tool_was_admitted' = TRUE
            /\ UNCHANGED <<cont_active_req, cont_checkpoint, tool_completed_by,
                         cont_dispatch, cont_dispatch_frozen, transcript_id,
                         cont_branch_gen, cont_next_id, cont_reqs, cont_ops>>
       ELSE UNCHANGED contVars
    /\ UNCHANGED <<providerVars, persistVars, connVars, jobVars, childVars, session_stops>>

ContCompleteToolEffect(req_id, cp_id) ==
    /\ EnableContinuation
    /\ IF /\ cont_active_req # 0 /\ req_id = cont_active_req
          /\ cont_checkpoint # 0 /\ cp_id = cont_checkpoint
          /\ tool_status = "admitted"
       THEN /\ tool_status' = "completed"
            /\ tool_completed_by' = "effect"
            /\ UNCHANGED <<cont_active_req, cont_checkpoint, tool_was_admitted,
                         cont_dispatch, cont_dispatch_frozen, transcript_id,
                         cont_branch_gen, cont_next_id, cont_reqs, cont_ops>>
       ELSE UNCHANGED contVars
    /\ UNCHANGED <<providerVars, persistVars, connVars, jobVars, childVars, session_stops>>

ContCancelUnadmittedTool(req_id, cp_id) ==
    /\ EnableContinuation
    /\ IF /\ cont_active_req # 0 /\ req_id = cont_active_req
          /\ cont_checkpoint # 0 /\ cp_id = cont_checkpoint
          /\ tool_status = "pending"
       THEN /\ tool_status' = "completed"
            /\ tool_completed_by' = "cancelled"
            /\ UNCHANGED <<cont_active_req, cont_checkpoint, tool_was_admitted,
                         cont_dispatch, cont_dispatch_frozen, transcript_id,
                         cont_branch_gen, cont_next_id, cont_reqs, cont_ops>>
       ELSE UNCHANGED contVars
    /\ UNCHANGED <<providerVars, persistVars, connVars, jobVars, childVars, session_stops>>

ContStopWaitingTool(req_id, cp_id) ==
    /\ EnableContinuation
    /\ IF /\ cont_active_req # 0 /\ req_id = cont_active_req
          /\ cont_checkpoint # 0 /\ cp_id = cont_checkpoint
          /\ tool_status = "admitted"
       THEN /\ tool_status' = "completed"
            /\ tool_completed_by' = "stopped"
            /\ UNCHANGED <<cont_active_req, cont_checkpoint, tool_was_admitted,
                         cont_dispatch, cont_dispatch_frozen, transcript_id,
                         cont_branch_gen, cont_next_id, cont_reqs, cont_ops>>
       ELSE UNCHANGED contVars
    /\ UNCHANGED <<providerVars, persistVars, connVars, jobVars, childVars, session_stops>>

ContFreezeDispatch ==
    /\ EnableContinuation
    /\ cont_active_req # 0
    /\ cont_checkpoint # 0
    /\ tool_status = "completed"
    /\ ~cont_dispatch_frozen
    /\ cont_dispatch_frozen' = TRUE
    /\ UNCHANGED <<cont_active_req, cont_checkpoint, tool_status, tool_was_admitted,
                 tool_completed_by, cont_dispatch, transcript_id, cont_branch_gen,
                 cont_next_id, cont_reqs, cont_ops>>
    /\ UNCHANGED <<providerVars, persistVars, connVars, jobVars, childVars, session_stops>>

ContCompleteRequest ==
    /\ EnableContinuation
    /\ cont_active_req # 0
    /\ cont_checkpoint = 0 \/ tool_status = "completed"
    /\ transcript_id < MaxTranscriptId
    /\ cont_active_req' = 0
    /\ cont_checkpoint' = 0
    /\ tool_status' = "none"
    /\ tool_was_admitted' = FALSE
    /\ tool_completed_by' = "none"
    /\ cont_dispatch' = "none"
    /\ cont_dispatch_frozen' = FALSE
    /\ transcript_id' = transcript_id + 1
    /\ UNCHANGED <<cont_branch_gen, cont_next_id, cont_reqs, cont_ops>>
    /\ UNCHANGED <<providerVars, persistVars, connVars, jobVars, childVars, session_stops>>

ContCancelRequestEffect ==
    /\ cont_active_req' = 0
    /\ cont_dispatch' = "none"
    /\ UNCHANGED <<cont_checkpoint, tool_status, tool_was_admitted, tool_completed_by,
                 cont_dispatch_frozen, transcript_id, cont_branch_gen, cont_next_id, cont_reqs>>

ContCancelRequest ==
    /\ EnableContinuation
    /\ cont_active_req # 0
    /\ cont_ops < MaxContOps
    /\ ContCancelRequestEffect
    /\ cont_ops' = cont_ops + 1
    /\ UNCHANGED <<providerVars, persistVars, connVars, jobVars, childVars, session_stops>>

ContReconcileInterrupted ==
    /\ EnableContinuation
    /\ cont_active_req = 0
    /\ cont_checkpoint # 0
    /\ transcript_id < MaxTranscriptId
    /\ cont_checkpoint' = 0
    /\ tool_status' = "none"
    /\ tool_was_admitted' = FALSE
    /\ tool_completed_by' = "none"
    /\ cont_dispatch_frozen' = FALSE
    /\ transcript_id' = transcript_id + 1
    /\ UNCHANGED <<cont_active_req, cont_dispatch, cont_branch_gen, cont_next_id, cont_reqs, cont_ops>>
    /\ UNCHANGED <<providerVars, persistVars, connVars, jobVars, childVars, session_stops>>

ContCompleteExternal(tid) ==
    /\ EnableContinuation
    /\ IF cont_active_req = 0 /\ cont_checkpoint = 0 /\ tid > transcript_id /\ tid <= MaxTranscriptId /\ cont_ops < MaxContOps
       THEN /\ transcript_id' = transcript_id + 1
            /\ cont_ops' = cont_ops + 1
            /\ UNCHANGED <<cont_active_req, cont_checkpoint, tool_status, tool_was_admitted,
                         tool_completed_by, cont_dispatch, cont_dispatch_frozen,
                         cont_branch_gen, cont_next_id, cont_reqs>>
       ELSE UNCHANGED contVars
    /\ UNCHANGED <<providerVars, persistVars, connVars, jobVars, childVars, session_stops>>

ContBranchOp ==
    /\ EnableContinuation
    /\ IF cont_active_req = 0 /\ cont_checkpoint = 0 /\ cont_ops < MaxContOps
       THEN /\ cont_branch_gen' = cont_branch_gen + 1
            /\ cont_ops' = cont_ops + 1
            /\ UNCHANGED <<cont_active_req, cont_checkpoint, tool_status, tool_was_admitted,
                         tool_completed_by, cont_dispatch, cont_dispatch_frozen,
                         transcript_id, cont_next_id, cont_reqs>>
       ELSE UNCHANGED contVars
    /\ UNCHANGED <<providerVars, persistVars, connVars, jobVars, childVars, session_stops>>

ContinuationActions ==
    \/ ContBeginRequest
    \/ ContAssessDispatch
    \/ ContDispatchWorkerDown
    \/ ContCheckpointToolGroup
    \/ \E r \in ContReqProbes, c \in ContCpProbes : ContAdmitToolEffect(r, c)
    \/ \E r \in ContReqProbes, c \in ContCpProbes : ContCompleteToolEffect(r, c)
    \/ \E r \in ContReqProbes, c \in ContCpProbes : ContCancelUnadmittedTool(r, c)
    \/ \E r \in ContReqProbes, c \in ContCpProbes : ContStopWaitingTool(r, c)
    \/ ContFreezeDispatch
    \/ ContCompleteRequest
    \/ ContCancelRequest
    \/ ContReconcileInterrupted
    \/ \E tid \in {transcript_id, transcript_id + 1} : ContCompleteExternal(tid)
    \/ ContBranchOp

\* ---------------------------------------------------------------------------
\* 5a. JobLedger Actions
\* ---------------------------------------------------------------------------

EvictableJobs ==
    {j \in JobSlots : job_status[j] \in {"settled", "interrupted"} /\ job_notice[j] # "pending"}

OldestEvictableJob ==
    CHOOSE j \in EvictableJobs : \A k \in EvictableJobs : job_seq[j] <= job_seq[k]

JobAdmit(svc) ==
    /\ EnableJobLedger
    /\ job_ops < MaxJobOps
    /\ svc \in (JobServices \cup {"none"})
    /\ IF /\ Cardinality(job_running) < MaxRunningJobs
          /\ (svc = "none" \/ ~\E j \in job_running : job_services[j] = svc)
          /\ ((\E j \in JobSlots : job_status[j] = "absent") \/ EvictableJobs # {})
       THEN LET slot ==
                IF \E j \in JobSlots : job_status[j] = "absent"
                THEN CHOOSE j \in JobSlots : job_status[j] = "absent"
                ELSE OldestEvictableJob
            IN /\ job_status' = [job_status EXCEPT ![slot] = "running"]
               /\ job_services' = [job_services EXCEPT ![slot] = svc]
               /\ job_seq' = [job_seq EXCEPT ![slot] = job_next_seq]
               /\ job_notice' = [job_notice EXCEPT ![slot] = "none"]
               /\ job_epoch' = [job_epoch EXCEPT ![slot] = job_cur_epoch]
               /\ job_next_seq' = job_next_seq + 1
               /\ job_ops' = job_ops + 1
               /\ UNCHANGED <<job_cur_epoch, job_bad_decode_accepted>>
       ELSE UNCHANGED jobVars
    /\ UNCHANGED <<providerVars, persistVars, connVars, contVars, childVars, session_stops>>

JobSettle(j, ep) ==
    /\ EnableJobLedger
    /\ j \in JobSlots
    /\ ep \in 1..job_cur_epoch
    /\ IF job_status[j] = "running" /\ job_epoch[j] = ep
       THEN /\ job_status' = [job_status EXCEPT ![j] = "settled"]
            /\ job_notice' = [job_notice EXCEPT ![j] = IF job_services[j] # "none" THEN "pending" ELSE "none"]
            /\ UNCHANGED <<job_services, job_seq, job_epoch, job_next_seq, job_cur_epoch, job_ops, job_bad_decode_accepted>>
       ELSE UNCHANGED jobVars
    /\ UNCHANGED <<providerVars, persistVars, connVars, contVars, childVars, session_stops>>

JobEpochBump ==
    /\ EnableJobLedger
    /\ job_cur_epoch < MaxJobEpochs
    /\ job_cur_epoch' = job_cur_epoch + 1
    /\ UNCHANGED <<job_status, job_services, job_seq, job_notice, job_epoch,
                 job_next_seq, job_ops, job_bad_decode_accepted>>
    /\ UNCHANGED <<providerVars, persistVars, connVars, contVars, childVars, session_stops>>

JobDeliverNotice(j) ==
    /\ EnableJobLedger
    /\ j \in JobSlots
    /\ job_status[j] \in {"settled", "interrupted"}
    /\ job_notice[j] = "pending"
    /\ job_notice' = [job_notice EXCEPT ![j] = "delivered"]
    /\ UNCHANGED <<job_status, job_services, job_seq, job_epoch,
                 job_next_seq, job_cur_epoch, job_ops, job_bad_decode_accepted>>
    /\ UNCHANGED <<providerVars, persistVars, connVars, contVars, childVars, session_stops>>

JobRestore ==
    /\ EnableJobLedger
    /\ job_running # {}
    /\ job_ops < MaxJobOps
    /\ job_status' = [j \in JobSlots |-> IF job_status[j] = "running" THEN "interrupted" ELSE job_status[j]]
    /\ job_notice' = [j \in JobSlots |-> IF job_status[j] = "running" /\ job_services[j] # "none" THEN "pending" ELSE job_notice[j]]
    /\ job_ops' = job_ops + 1
    /\ UNCHANGED <<job_services, job_seq, job_epoch, job_next_seq, job_cur_epoch, job_bad_decode_accepted>>
    /\ UNCHANGED <<providerVars, persistVars, connVars, contVars, childVars, session_stops>>

JobDecodeCandidate(rc, dup) ==
    /\ EnableJobLedger
    /\ rc \in {MaxRunningJobs, MaxRunningJobs + 1}
    /\ dup \in BOOLEAN
    /\ IF ~JobDecodeAccepts(rc, dup)
       THEN UNCHANGED jobVars
       ELSE UNCHANGED jobVars
    /\ UNCHANGED <<providerVars, persistVars, connVars, contVars, childVars, session_stops>>

JobLedgerActions ==
    \/ \E svc \in (JobServices \cup {"none"}) : JobAdmit(svc)
    \/ \E j \in job_running : \E ep \in {job_epoch[j], job_cur_epoch} : JobSettle(j, ep)
    \/ JobEpochBump
    \/ \E j \in JobSlots : JobDeliverNotice(j)
    \/ JobRestore
    \/ \E rc \in {MaxRunningJobs, MaxRunningJobs + 1}, dup \in BOOLEAN : JobDecodeCandidate(rc, dup)

\* ---------------------------------------------------------------------------
\* 5b. ChildLedger Actions
\* ---------------------------------------------------------------------------

EvictableChildren ==
    {c \in ChildSlots : child_status[c] \in {"ended_ok", "ended_failed"} /\ child_notice[c] # "pending"}

OldestEvictableChild ==
    CHOOSE c \in EvictableChildren : \A d \in EvictableChildren : child_seq[c] <= child_seq[d]

ChildAdmit ==
    /\ EnableChildLedger
    /\ child_admits < MaxChildAdmits
    /\ ((\E c \in ChildSlots : child_status[c] = "absent") \/ EvictableChildren # {})
    /\ LET slot ==
           IF \E c \in ChildSlots : child_status[c] = "absent"
           THEN CHOOSE c \in ChildSlots : child_status[c] = "absent"
           ELSE OldestEvictableChild
       IN /\ child_status' = [child_status EXCEPT ![slot] = "queued"]
          /\ child_seq' = [child_seq EXCEPT ![slot] = child_next_seq]
          /\ child_runner' = [child_runner EXCEPT ![slot] = 0]
          /\ child_session' = [child_session EXCEPT ![slot] = FALSE]
          /\ child_notice' = [child_notice EXCEPT ![slot] = "none"]
          /\ child_next_seq' = child_next_seq + 1
          /\ child_admits' = child_admits + 1
          /\ UNCHANGED <<active_runners, child_follow_ups, child_cancels, runner_crashes>>
    /\ UNCHANGED <<providerVars, persistVars, connVars, contVars, jobVars, session_stops>>

ChildBindRunner(c, r) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ r \in active_runners
    /\ IF child_status[c] = "queued" /\ child_runner[c] = 0
       THEN /\ child_runner' = [child_runner EXCEPT ![c] = r]
            /\ UNCHANGED <<child_status, child_seq, child_session, child_notice,
                         child_next_seq, active_runners, child_admits,
                         child_follow_ups, child_cancels, runner_crashes>>
       ELSE UNCHANGED childVars
    /\ UNCHANGED <<providerVars, persistVars, connVars, contVars, jobVars, session_stops>>

ChildStartReady(c) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ child_status[c] = "queued"
    /\ child_runner[c] \in active_runners
    /\ Cardinality(child_running) < MaxRunningChildren
    /\ \A x \in ChildSlots : child_status[x] = "queued" => child_seq[c] <= child_seq[x]
    /\ child_status' = [child_status EXCEPT ![c] = "running"]
    /\ UNCHANGED <<child_seq, child_runner, child_session, child_notice,
                 child_next_seq, active_runners, child_admits,
                 child_follow_ups, child_cancels, runner_crashes>>
    /\ UNCHANGED <<providerVars, persistVars, connVars, contVars, jobVars, session_stops>>

ChildSettle(c, r, ok) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ r \in Runners
    /\ ok \in BOOLEAN
    /\ IF child_status[c] = "running" /\ child_runner[c] = r /\ r \in active_runners
       THEN /\ child_status' = [child_status EXCEPT ![c] = IF ok THEN "ended_ok" ELSE "ended_failed"]
            /\ child_notice' = [child_notice EXCEPT ![c] = "pending"]
            /\ child_session' = [child_session EXCEPT ![c] = ok]
            /\ child_runner' = [child_runner EXCEPT ![c] = IF ok THEN r ELSE 0]
            /\ UNCHANGED <<child_seq, child_next_seq, active_runners, child_admits,
                         child_follow_ups, child_cancels, runner_crashes>>
       ELSE UNCHANGED childVars
    /\ UNCHANGED <<providerVars, persistVars, connVars, contVars, jobVars, session_stops>>

ChildDeliverNotice(c) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ child_status[c] \in {"ended_ok", "ended_failed"}
    /\ child_notice[c] = "pending"
    /\ child_notice' = [child_notice EXCEPT ![c] = "delivered"]
    /\ UNCHANGED <<child_status, child_seq, child_runner, child_session,
                 child_next_seq, active_runners, child_admits,
                 child_follow_ups, child_cancels, runner_crashes>>
    /\ UNCHANGED <<providerVars, persistVars, connVars, contVars, jobVars, session_stops>>

ChildFollowUp(c) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ child_follow_ups < MaxChildFollowUps
    /\ child_status[c] \in {"ended_ok", "ended_failed"}
    /\ child_session[c]
    /\ child_runner[c] \in active_runners
    /\ child_notice[c] # "pending"
    /\ child_status' = [child_status EXCEPT ![c] = "queued"]
    /\ child_seq' = [child_seq EXCEPT ![c] = child_next_seq]
    /\ child_next_seq' = child_next_seq + 1
    /\ child_follow_ups' = child_follow_ups + 1
    /\ UNCHANGED <<child_runner, child_session, child_notice, active_runners,
                 child_admits, child_cancels, runner_crashes>>
    /\ UNCHANGED <<providerVars, persistVars, connVars, contVars, jobVars, session_stops>>

ChildCancelQueued(c) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ child_cancels < MaxChildCancels
    /\ child_status[c] = "queued"
    /\ child_status' = [child_status EXCEPT ![c] = "ended_failed"]
    /\ child_runner' = [child_runner EXCEPT ![c] = 0]
    /\ child_session' = [child_session EXCEPT ![c] = FALSE]
    /\ child_notice' = [child_notice EXCEPT ![c] = "none"]
    /\ child_cancels' = child_cancels + 1
    /\ UNCHANGED <<child_seq, child_next_seq, active_runners, child_admits,
                 child_follow_ups, runner_crashes>>
    /\ UNCHANGED <<providerVars, persistVars, connVars, contVars, jobVars, session_stops>>

ChildFailStart(c) ==
    /\ EnableChildLedger
    /\ c \in ChildSlots
    /\ child_cancels < MaxChildCancels
    /\ child_status[c] = "queued"
    /\ child_runner[c] # 0
    /\ child_status' = [child_status EXCEPT ![c] = "ended_failed"]
    /\ child_runner' = [child_runner EXCEPT ![c] = 0]
    /\ child_session' = [child_session EXCEPT ![c] = FALSE]
    /\ child_notice' = [child_notice EXCEPT ![c] = "pending"]
    /\ child_cancels' = child_cancels + 1
    /\ UNCHANGED <<child_seq, child_next_seq, active_runners, child_admits,
                 child_follow_ups, runner_crashes>>
    /\ UNCHANGED <<providerVars, persistVars, connVars, contVars, jobVars, session_stops>>

ChildRunnerDown(r) ==
    /\ EnableChildLedger
    /\ r \in active_runners
    /\ Cardinality(active_runners) > 1
    /\ runner_crashes < MaxRunnerCrashes
    /\ active_runners' = active_runners \ {r}
    /\ child_status' = [c \in ChildSlots |->
           IF child_runner[c] = r /\ child_status[c] \in {"queued", "running"}
           THEN "ended_failed"
           ELSE child_status[c]]
    /\ child_notice' = [c \in ChildSlots |->
           IF child_runner[c] = r /\ child_status[c] \in {"queued", "running"}
           THEN "pending"
           ELSE child_notice[c]]
    /\ child_runner' = [c \in ChildSlots |->
           IF child_runner[c] = r THEN 0 ELSE child_runner[c]]
    /\ child_session' = [c \in ChildSlots |->
           IF child_runner[c] = r THEN FALSE ELSE child_session[c]]
    /\ runner_crashes' = runner_crashes + 1
    /\ UNCHANGED <<child_seq, child_next_seq, child_admits, child_follow_ups, child_cancels>>
    /\ UNCHANGED <<providerVars, persistVars, connVars, contVars, jobVars, session_stops>>

ChildLedgerActions ==
    \/ ChildAdmit
    \/ \E c \in ChildSlots : child_status[c] = "queued" /\ \E r \in active_runners : ChildBindRunner(c, r)
    \/ \E c \in ChildSlots : ChildStartReady(c)
    \/ \E c \in child_running : \E r \in Runners, ok \in BOOLEAN : ChildSettle(c, r, ok)
    \/ \E c \in ChildSlots : ChildDeliverNotice(c)
    \/ \E c \in ChildSlots : ChildFollowUp(c)
    \/ \E c \in ChildSlots : ChildCancelQueued(c)
    \/ \E c \in ChildSlots : ChildFailStart(c)
    \/ \E r \in active_runners : ChildRunnerDown(r)

\* ---------------------------------------------------------------------------
\* 6. Coordinated Session Teardown & Quiescence
\* ---------------------------------------------------------------------------

SessionStop ==
    /\ session_stops < MaxSessionStops
    /\ EnableProvider \/ EnablePersistence \/ EnableConnection \/ EnableContinuation
    /\ (EnableProvider /\ (provider_phase # "stopped" \/ provider_failed \/ retry_attempts > 0))
       \/ (EnablePersistence /\ persist_timer # 0)
       \/ (EnableConnection /\ conn_op # "none")
       \/ (EnableContinuation /\ cont_active_req # 0)
    /\ IF EnableProvider THEN ProviderStopEffect ELSE UNCHANGED providerVars
    /\ IF EnablePersistence THEN PersistCancelEffect ELSE UNCHANGED persistVars
    /\ IF EnableConnection THEN (ConnInvalidateEffect /\ UNCHANGED conn_ops) ELSE UNCHANGED connVars
    /\ IF EnableContinuation /\ cont_active_req # 0 THEN (ContCancelRequestEffect /\ UNCHANGED cont_ops) ELSE UNCHANGED contVars
    /\ session_stops' = session_stops + 1
    /\ UNCHANGED <<jobVars, childVars>>

ProviderQuiescent ==
    ~EnableProvider \/
        /\ provider_phase \in {"stopped", "running", "terminal_failure"}
        /\ (provider_phase = "stopped" => ~provider_failed)
        /\ provider_health_timer = 0
        /\ provider_retry_timer = 0
        /\ provider_cleanup_bag = {}
        /\ provider_live_resources = HeldProviderResources

PersistenceQuiescent ==
    ~EnablePersistence \/
        /\ ~persist_dirty
        /\ persist_timer = 0
        /\ ~persist_saving
        /\ persist_cleanup_bag = {}
        /\ persist_live_timers = {}

ConnectionQuiescent ==
    ~EnableConnection \/
        /\ conn_op # "pending"
        /\ conn_handles = {}
        /\ conn_cleanup_bag = {}
        /\ conn_live_handles = {}

ContinuationQuiescent ==
    ~EnableContinuation \/
        /\ cont_active_req = 0
        /\ cont_checkpoint = 0
        /\ tool_status = "none"
        /\ cont_dispatch = "none"

JobLedgerQuiescent ==
    ~EnableJobLedger \/
        /\ job_running = {}
        /\ \A j \in JobSlots : job_notice[j] # "pending"

ChildLedgerQuiescent ==
    ~EnableChildLedger \/
        \A c \in ChildSlots : child_status[c] \notin {"queued", "running"} /\ child_notice[c] # "pending"

AllQuiescent ==
    /\ ProviderQuiescent
    /\ PersistenceQuiescent
    /\ ConnectionQuiescent
    /\ ContinuationQuiescent
    /\ JobLedgerQuiescent
    /\ ChildLedgerQuiescent

Quiesce ==
    /\ AllQuiescent
    /\ UNCHANGED vars

Next ==
    \/ ProviderActions
    \/ PersistenceActions
    \/ ConnectionActions
    \/ ContinuationActions
    \/ JobLedgerActions
    \/ ChildLedgerActions
    \/ SessionStop
    \/ Quiesce

\* ---------------------------------------------------------------------------
\* Fairness & Specification
\* ---------------------------------------------------------------------------

ProviderHealthCheckDueValid ==
    /\ EnableProvider
    /\ provider_phase = "running"
    /\ provider_health_timer # 0
    /\ ProviderHealthCheckDue(provider_health_timer)

ProviderRetryValid ==
    /\ EnableProvider
    /\ provider_phase = "stopped"
    /\ provider_failed
    /\ ProviderRetry

ProviderRetryDueValid ==
    /\ EnableProvider
    /\ provider_phase = "retrying"
    /\ provider_retry_timer # 0
    /\ ProviderRetryDue(provider_retry_timer)

PersistScheduleValid ==
    /\ EnablePersistence
    /\ persist_enabled
    /\ persist_dirty
    /\ persist_timer = 0
    /\ PersistScheduled

PersistSaveDueValid ==
    /\ EnablePersistence
    /\ persist_enabled
    /\ persist_dirty
    /\ persist_timer # 0
    /\ ~persist_saving
    /\ PersistSaveDue(persist_timer)

ConnResolvePending ==
    /\ EnableConnection
    /\ conn_op = "pending"
    /\ (ConnCommitted(conn_op_ref) \/ ConnFailed(conn_op_ref) \/ ConnCancel(conn_op_ref))

ContAdmitValid ==
    /\ EnableContinuation
    /\ cont_active_req # 0
    /\ cont_checkpoint # 0
    /\ tool_status = "pending"
    /\ ContAdmitToolEffect(cont_active_req, cont_checkpoint)

ContCompleteToolValid ==
    /\ EnableContinuation
    /\ cont_active_req # 0
    /\ cont_checkpoint # 0
    /\ tool_status = "admitted"
    /\ ContCompleteToolEffect(cont_active_req, cont_checkpoint)

JobSettleValid ==
    /\ EnableJobLedger
    /\ \E j \in JobSlots : job_status[j] = "running" /\ JobSettle(j, job_epoch[j])

JobDeliverNoticeValid ==
    /\ EnableJobLedger
    /\ \E j \in JobSlots : job_status[j] \in {"settled", "interrupted"} /\ job_notice[j] = "pending" /\ JobDeliverNotice(j)

ChildBindRunnerValid ==
    /\ EnableChildLedger
    /\ \E c \in ChildSlots, r \in active_runners :
           child_status[c] = "queued" /\ child_runner[c] = 0 /\ ChildBindRunner(c, r)

ChildStartReadyValid ==
    /\ EnableChildLedger
    /\ \E c \in ChildSlots : ChildStartReady(c)

ChildSettleValid ==
    /\ EnableChildLedger
    /\ \E c \in ChildSlots :
           child_status[c] = "running" /\ child_runner[c] \in active_runners
           /\ \E ok \in BOOLEAN : ChildSettle(c, child_runner[c], ok)

ChildDeliverNoticeValid ==
    /\ EnableChildLedger
    /\ \E c \in ChildSlots : ChildDeliverNotice(c)

Fairness ==
    /\ WF_vars(ProviderAttach)
    /\ WF_vars(ProviderHealthCheckDueValid)
    /\ WF_vars(ProviderRetryValid)
    /\ WF_vars(ProviderInstallRetryTimer)
    /\ WF_vars(ProviderRetryDueValid)
    /\ WF_vars(ProviderDrainCleanup)
    /\ WF_vars(PersistScheduleValid)
    /\ WF_vars(PersistSaveDueValid)
    /\ WF_vars(PersistSaved)
    /\ WF_vars(PersistDrainCleanup)
    /\ WF_vars(ConnResolvePending)
    /\ WF_vars(ConnDrainCleanup)
    /\ WF_vars(ContAdmitValid)
    /\ WF_vars(ContCompleteToolValid)
    /\ WF_vars(ContCompleteRequest)
    /\ WF_vars(ContReconcileInterrupted)
    /\ WF_vars(JobSettleValid)
    /\ WF_vars(JobDeliverNoticeValid)
    /\ WF_vars(ChildBindRunnerValid)
    /\ WF_vars(ChildStartReadyValid)
    /\ WF_vars(ChildSettleValid)
    /\ WF_vars(ChildDeliverNoticeValid)

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---------------------------------------------------------------------------
\* Invariants & Temporal Properties
\* ---------------------------------------------------------------------------

TypeOK ==
    /\ provider_phase \in {"stopped", "starting", "running", "retrying", "terminal_failure"}
    /\ provider_lease \in Nat
    /\ provider_health_timer \in Nat
    /\ provider_retry_timer \in Nat
    /\ provider_failed \in BOOLEAN
    /\ retry_attempts \in 0..MaxRetryAttempts
    /\ persist_enabled \in BOOLEAN
    /\ persist_dirty \in BOOLEAN
    /\ persist_timer \in Nat
    /\ persist_saving \in BOOLEAN
    /\ conn_op \in {"none", "pending", "cancelled", "committed", "failed"}
    /\ conn_op_ref \in Nat
    /\ conn_op_target \in (Targets \cup {0})
    /\ conn_current_target \in Targets
    /\ conn_epoch \in Nat
    /\ conn_conversation \in Nat
    /\ conn_admission \in Nat
    /\ conn_worker \in Nat
    /\ cont_active_req \in Nat
    /\ cont_checkpoint \in Nat
    /\ tool_status \in {"none", "pending", "admitted", "completed"}
    /\ tool_was_admitted \in BOOLEAN
    /\ tool_completed_by \in {"none", "effect", "cancelled", "stopped", "reconciled"}
    /\ cont_dispatch \in {"none", "assessing", "admitted"}
    /\ cont_dispatch_frozen \in BOOLEAN
    /\ transcript_id \in 0..MaxTranscriptId

\* --- 1. Provider Lifecycle & Resource Conservation ---

NoLeaseWhenDetached ==
    EnableProvider => (provider_phase \in {"stopped", "retrying", "terminal_failure"} => provider_lease = 0)

TimerPhaseExclusivity ==
    EnableProvider =>
        /\ (provider_health_timer # 0 => provider_phase = "running")
        /\ (provider_retry_timer # 0 => provider_phase = "retrying")

NoLeakedProviderResources ==
    EnableProvider =>
        /\ provider_live_resources = (HeldProviderResources \cup provider_cleanup_bag)
        /\ (HeldProviderResources \cap provider_cleanup_bag = {})

RetryRequiresPriorFailure ==
    [][ (EnableProvider /\ provider_phase = "stopped" /\ provider_phase' \in {"retrying", "terminal_failure"})
        => provider_failed ]_vars

RetryStateImpliesPriorFailure ==
    EnableProvider => ((retry_attempts > 0 \/ provider_phase \in {"retrying", "terminal_failure"}) => provider_failed)

StaleProviderTimerInert ==
    [][ EnableProvider =>
          /\ \A tok \in ProviderHealthTokens :
               ((tok # provider_health_timer \/ provider_phase # "running") /\ ProviderHealthCheckDue(tok))
               => UNCHANGED <<provider_phase, provider_lease, provider_health_timer, provider_retry_timer,
                            provider_failed, retry_attempts, provider_cleanup_bag, provider_live_resources>>
          /\ \A tok \in ProviderRetryTokens :
               ((tok # provider_retry_timer \/ provider_phase # "retrying") /\ ProviderRetryDue(tok))
               => UNCHANGED <<provider_phase, provider_lease, provider_health_timer, provider_retry_timer,
                            provider_failed, retry_attempts, provider_cleanup_bag, provider_live_resources>>
      ]_vars

\* --- 2. Persistence Debounce & Dirty Bookkeeping ---

DisabledPersistenceInert ==
    EnablePersistence => (~persist_enabled => (persist_timer = 0 /\ ~persist_dirty /\ ~persist_saving))

DisabledPersistenceActionInert ==
    [][ (EnablePersistence /\ ~persist_enabled)
        => UNCHANGED <<persist_dirty, persist_timer, persist_saving>> ]_vars

SaveDueRequiresDirty ==
    [][ (EnablePersistence /\ ~persist_saving /\ persist_saving')
        => (persist_enabled /\ persist_dirty /\ persist_timer # 0 /\ persist_timer' = 0) ]_vars

SavingImpliesEnabledDirty ==
    EnablePersistence => (persist_saving => (persist_enabled /\ persist_dirty))

NoLeakedPersistenceTimer ==
    EnablePersistence =>
        LET held == IF persist_timer = 0 THEN {} ELSE {persist_timer}
        IN /\ persist_live_timers = (held \cup persist_cleanup_bag)
           /\ (held \cap persist_cleanup_bag = {})

\* --- 3. Connection Setup Fencing ---

ConnectionOpRefFenced ==
    [][ EnableConnection =>
          /\ \A ref \in ConnRefs :
               ((ref # conn_op_ref \/ conn_op # "pending") /\ (ConnCancel(ref) \/ ConnCommitted(ref) \/ ConnFailed(ref)))
               => UNCHANGED <<conn_op, conn_op_ref, conn_op_target, conn_admission, conn_worker,
                            conn_handles, conn_cleanup_bag, conn_live_handles>>
          /\ ((conn_op = "pending" /\ conn_op' \in {"committed", "failed"}) => conn_op_ref' = conn_op_ref)
          /\ \A t \in Targets, ref \in ConnRefs :
               (ConnAuthorizeAllowed(t, ref) => (conn_op = "pending" /\ conn_op_ref = ref))
      ]_vars

NoLeakedConnectionHandles ==
    EnableConnection =>
        /\ conn_live_handles = (conn_handles \cup conn_cleanup_bag)
        /\ (conn_handles \cap conn_cleanup_bag = {})
        /\ (conn_op # "pending" => (conn_handles = {} /\ conn_admission = 0 /\ conn_worker = 0))
        /\ (conn_op = "pending" =>
              /\ conn_admission # 0
              /\ conn_handles = ({conn_admission} \cup (IF conn_worker = 0 THEN {} ELSE {conn_worker})))

RegisterWorkerRequiresPending ==
    [][ (EnableConnection /\ conn_worker = 0 /\ conn_worker' # 0)
        => (conn_op = "pending" /\ conn_op' = "pending" /\ conn_op_ref' = conn_op_ref) ]_vars

WorkerBoundOnlyWhenPending ==
    EnableConnection =>
        /\ (conn_worker # 0 => conn_op = "pending")
        /\ (conn_op # "pending" => RegisterWorkerOutcome = "not_pending")
        /\ (conn_op = "pending" /\ conn_worker # 0 => RegisterWorkerOutcome = "worker_already_registered")

\* --- 4. Continuation Tool-Effect Admission & Branch Safety ---

ToolCompletionRequiresAdmission ==
    EnableContinuation => ((tool_completed_by = "effect") => tool_was_admitted)

ToolCompletionActionRequiresAdmission ==
    [][ EnableContinuation =>
          ((tool_status = "pending" /\ tool_status' = "completed")
           => (tool_completed_by' \in {"cancelled", "reconciled"}))
      ]_vars

StopWaitingToolFenced ==
    [][ EnableContinuation =>
          /\ ((tool_completed_by # "stopped" /\ tool_completed_by' = "stopped")
              => (cont_active_req # 0 /\ cont_checkpoint # 0 /\ tool_status = "admitted"))
          /\ \A r \in ContReqProbes, c \in ContCpProbes :
               ((r # cont_active_req \/ c # cont_checkpoint \/ cont_checkpoint = 0 \/ tool_status # "admitted")
                /\ ContStopWaitingTool(r, c))
               => UNCHANGED <<cont_active_req, cont_checkpoint, tool_status, tool_completed_by>>
      ]_vars

BranchBlockedWhileTurnOrCheckpointActive ==
    [][ (EnableContinuation /\ (cont_active_req # 0 \/ cont_checkpoint # 0))
        => (cont_branch_gen' = cont_branch_gen) ]_vars

MonotonicTranscriptId ==
    [][ EnableContinuation =>
          /\ transcript_id' >= transcript_id
          /\ ((cont_active_req = 0 /\ cont_checkpoint = 0 /\ cont_branch_gen' = cont_branch_gen
               /\ cont_active_req' = cont_active_req /\ cont_checkpoint' = cont_checkpoint
               /\ cont_ops' > cont_ops) => transcript_id' > transcript_id)
      ]_vars

\* --- 5. JobLedger & ChildLedger Uniqueness and Fair FIFO ---

UniqueRunningService ==
    EnableJobLedger =>
        /\ ~job_bad_decode_accepted
        /\ Cardinality(job_running) <= MaxRunningJobs
        /\ \A j1, j2 \in job_running :
               (j1 # j2 /\ job_services[j1] # "none") => job_services[j1] # job_services[j2]

ChildSeqWellOrdered ==
    EnableChildLedger =>
        \A c \in ChildSlots :
            child_status[c] # "absent" =>
                /\ child_seq[c] > 0
                /\ child_seq[c] < child_next_seq
                /\ \A d \in ChildSlots :
                       (d # c /\ child_status[d] # "absent") => child_seq[c] # child_seq[d]

ChildFollowUpFairFIFO ==
    [][ EnableChildLedger =>
          \A c \in ChildSlots :
              /\ (child_status[c] \in {"ended_ok", "ended_failed"} /\ child_status'[c] = "queued")
                 => (child_seq'[c] > child_seq[c] /\ \A x \in ChildSlots : child_status[x] = "queued" => child_seq'[c] > child_seq[x])
              /\ (child_status[c] = "queued" /\ child_status'[c] = "running")
                 => (\A x \in ChildSlots : child_status[x] = "queued" => child_seq[c] <= child_seq[x])
      ]_vars

ChildRunnerBindingValid ==
    EnableChildLedger =>
        \A c \in ChildSlots :
            /\ (child_status[c] = "absent" => (child_runner[c] = 0 /\ ~child_session[c]))
            /\ (child_runner[c] # 0 => child_runner[c] \in active_runners)
            /\ (child_status[c] = "running" => (child_runner[c] # 0 /\ child_runner[c] \in active_runners))
            /\ ((child_status[c] = "queued" /\ child_session[c]) => (child_runner[c] # 0 /\ child_runner[c] \in active_runners))
            /\ (child_session[c] => (child_runner[c] # 0 /\ child_status[c] \in {"queued", "running", "ended_ok"}))

ChildBindNeverEnded ==
    [][ EnableChildLedger =>
          \A c \in ChildSlots :
              (child_status[c] \in {"absent", "ended_ok", "ended_failed"} /\ child_status'[c] = child_status[c] /\ child_runner'[c] # 0)
              => (child_runner'[c] = child_runner[c])
      ]_vars

\* --- 6. Liveness ---

Progress == []<>AllQuiescent

=============================================================================
