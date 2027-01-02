----------------------- MODULE ComputePoolHandoff -----------------------
EXTENDS Naturals, FiniteSets

(*
Bounded TLA+ specification of Minga's portable compute-pool planned session handoff
and worker-retained job reconciliation protocol (#5945, #6811).

Covers both /leave (owner-initiated push A -> B) and /join (requester-initiated pull
from the requester's observed owner via client discovery, where the active owner runs
the exact same owner-driven 3-phase handoff or returns an explicit pull_refused).
Verifies full round-trips laptop(1) -> devbox(2) -> laptop(3) and three-host transfers,
monotonic per-epoch stageSeq fencing against stale pre-crash stage_ack / stage_req
replays, idempotent commit_req handling after commit_ack loss, async worker epoch fencing
and reconciliation of proven-unadmitted running AND unknown attempts after handoff,
at-least-once result delivery with at-most-once consumption, partitioned worker local
completion, at-most-once side-effect protection, host-path-neutral prompt-cache prefix
preservation, dirty-checkout refusal, and waking-client discovery & pull resolution.

Action                             | Elixir owner (planned & existing boundaries)
-----------------------------------+----------------------------------------------------------
RequestPull (/join),               | lib/minga_editor/agent/slash_command.ex,
OwnerInitiateHandoff (/leave),     |   lib/minga_agent/session.ex,
OwnerAcceptPull, OwnerRefusePull,  |   lib/minga_agent/remote_api.ex
RequesterHandlePullRefused         |
DestHandleStage                    | lib/minga_agent/session/continuation_codec.ex,
                                   |   lib/minga_agent/session/prefix_store.ex,
                                   |   lib/minga_agent/session/portable_history.ex
SourceHandleStageAck,              | lib/minga_agent/session_store.ex,
SourceCrashBeforeRelinquish,       |   lib/minga_agent/session.ex
SourceCrashAfterRelinquish,        |
SourceRetryCommit                  |
DestHandleCommit,                  | lib/minga_agent/session_manager.ex,
SourceHandleCommitAck              |   lib/minga_agent/remote_api.ex
OwnerDispatchJob, WorkerStartJob,  | lib/minga/distribution/work.ex,
WorkerFinishJob, WorkerDisconnect, |   lib/minga_agent/session/job_ledger.ex,
WorkerHandleFence, WorkerSendRes,  |   lib/minga_agent/subagent/runner.ex
OwnerCommitResult, WorkerHandleAck,|
OwnerRetryUnknown,                 |
OwnerReconcileFenceReply           |
ClientDiscoverOwner                | lib/minga_editor/remote/session_client.ex,
                                   |   lib/minga/distribution/connection_manager.ex

Seams with existing models:
- Dynamic routing, lane/RAM budgets, warmup, and non-interference on pool churn live in
  specs/compute-pool-routing/.
- Local launch isolation and explicit enrollment stay in specs/remote-activation/.
- Per-turn durable tool checkpoints stay in specs/agent-turn/.
*)

CONSTANTS
    Owners,
    Jobs,
    MaxEpoch,
    AllowPull,
    AllowCrashes,
    AllowDirtyDest,
    AllowTurnBusy,
    AllowWorkerDisconnect,
    Defect

ASSUME Owners \subseteq {"laptop", "devbox", "mini"}
ASSUME "laptop" \in Owners /\ "devbox" \in Owners
ASSUME Jobs \subseteq {"check", "side_effect"}
ASSUME MaxEpoch \in 2..3
ASSUME AllowPull \in BOOLEAN
ASSUME AllowCrashes \in BOOLEAN
ASSUME AllowDirtyDest \in BOOLEAN
ASSUME AllowTurnBusy \in BOOLEAN
ASSUME AllowWorkerDisconnect \in BOOLEAN
ASSUME Defect \in {
    "none",
    "activate_before_relinquish",
    "safe_to_restart_before_commit",
    "no_epoch_fence",
    "drop_unacked_result",
    "retry_unknown_side_effect",
    "host_path_in_prefix",
    "pull_without_owner",
    "no_stage_seq",
    "non_idempotent_commit",
    "ignore_unknown_unadmitted",
    "silent_drop_pull",
    "discard_fence_while_preparing",
    "no_refence_on_crash"
}

HostOS(h) == IF h = "devbox" THEN "linux" ELSE "macos"
InitialOwner == "laptop"
BasePrefix == "portable_prefix"
MaxOutStageSeq == IF AllowCrashes \/ AllowDirtyDest THEN 2 ELSE 1

ComputePrefix(prevPrefix, srcOS, dstOS) ==
    IF Defect = "host_path_in_prefix" /\ srcOS # dstOS
    THEN <<BasePrefix, dstOS>>
    ELSE prevPrefix

EmptyLedger == [j \in Jobs |-> [status |-> "idle", attempt |-> 0, epoch |-> 0]]

EmptyOwner ==
    [state |-> "none", epoch |-> 0, outStageSeq |-> 0, stagedSeq |-> 0,
     peer |-> "none", pullRequester |-> "none",
     safeToRestart |-> FALSE, prefix |-> <<BasePrefix, "neutral">>,
     sessionRev |-> 0, ledger |-> EmptyLedger,
     turnState |-> "idle", handoffPending |-> "none"]

VARIABLES
    ownerRec,        \* Per-owner durable handoff, continuation revision, and local job ledger
    pull,            \* Active/resolved /join pull request ([status, req], bounded to 1 per run)
    maxCommittedRev, \* Highest sessionRev committed by any active owner (state-loss oracle)
    committedJobs,   \* Set of jobs committed as "done" by any active owner
    destDirty,       \* Whether a non-owner has uncommitted local edits blocking clean checkout
    dirtyMarked,     \* Bounded flag allowing at most one dynamic dirty edit on a non-active host
    consumedCount,   \* Total times each job result has been committed to session continuation
    worker,          \* Remote worker executing jobs with epoch fence, idempotency ledger, mailbox
    runsCount,       \* Total actual executions started on worker per job
    net,             \* Unordered network set of in-flight protocol messages
    client,          \* Waking client observed owner (updated via async owner_announce)
    crashed          \* Bounded crash counter (at most 1 crash per run)

vars == <<ownerRec, pull, maxCommittedRev, committedJobs, destDirty, dirtyMarked,
          consumedCount, worker, runsCount, net, client, crashed>>

Init ==
    /\ ownerRec = [h \in Owners |->
            IF h = InitialOwner
            THEN [state |-> "active", epoch |-> 1, outStageSeq |-> 0, stagedSeq |-> 0,
                  peer |-> "none", pullRequester |-> "none",
                  safeToRestart |-> FALSE, prefix |-> <<BasePrefix, "neutral">>,
                  sessionRev |-> 1, ledger |-> EmptyLedger,
                  turnState |-> "idle", handoffPending |-> "none"]
            ELSE EmptyOwner]
    /\ pull = [status |-> "idle", req |-> "none"]
    /\ maxCommittedRev = 1
    /\ committedJobs = {}
    /\ destDirty \in {d \in [Owners -> BOOLEAN] :
            ~d[InitialOwner] /\ (AllowDirtyDest \/ \A h \in Owners : ~d[h])}
    /\ dirtyMarked = FALSE
    /\ consumedCount = [j \in Jobs |-> 0]
    /\ worker = [online |-> TRUE,
                 disconnects |-> 0,
                 highestEpoch |-> 1,
                 running |-> [j \in Jobs |-> [active |-> FALSE, attempt |-> 0, epoch |-> 0]],
                 retained |-> [j \in Jobs |-> [present |-> FALSE, attempt |-> 0, epoch |-> 0]],
                 admitted |-> [j \in Jobs |-> {}],
                 staleExecuted |-> FALSE]
    /\ runsCount = [j \in Jobs |-> 0]
    /\ net = {}
    /\ client = [attached |-> InitialOwner, seenEpoch |-> 1]
    /\ crashed = 0

ActiveOwners == {h \in Owners : ownerRec[h].state \in {"active", "preparing"}}

HasUnreconciledInheritedJob(h) ==
    \E j \in Jobs :
        ownerRec[h].ledger[j].status \in {"running", "unknown"}
        /\ ownerRec[h].ledger[j].epoch < ownerRec[h].epoch

\* Bounded dynamic uncommitted edit on a non-active host (for example, local edits made on
\* laptop while devbox owns epoch 2), allowing a return handoff to hit a dirty checkout refusal.
MarkDestDirty(h) ==
    /\ AllowDirtyDest
    /\ ~dirtyMarked
    /\ ~destDirty[h]
    /\ ownerRec[h].state \notin {"active", "preparing", "staged"}
    /\ destDirty' = [destDirty EXCEPT ![h] = TRUE]
    /\ dirtyMarked' = TRUE
    /\ UNCHANGED <<ownerRec, pull, maxCommittedRev, committedJobs, consumedCount,
                   worker, runsCount, net, client, crashed>>

\* Clear dirty state on a non-active host (user commits/stashes or accepts fresh worktree).
ClearDestDirty(h) ==
    /\ destDirty[h]
    /\ ownerRec[h].state \notin {"active", "preparing", "staged"}
    /\ destDirty' = [destDirty EXCEPT ![h] = FALSE]
    /\ UNCHANGED <<ownerRec, pull, maxCommittedRev, committedJobs, dirtyMarked, consumedCount,
                   worker, runsCount, net, client, crashed>>

\* Bounded active turn on owner (at most one busy turn per ownership epoch).
\* Completing a turn advances sessionRev so pre-crash stale staging can be caught.
OwnerBeginTurn(h) ==
    /\ AllowTurnBusy
    /\ ownerRec[h].state = "active"
    /\ ownerRec[h].turnState = "idle"
    /\ ownerRec[h].handoffPending = "none"
    /\ ownerRec' = [ownerRec EXCEPT ![h].turnState = "busy"]
    /\ UNCHANGED <<pull, maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                   worker, runsCount, net, client, crashed>>

OwnerFinishTurn(h) ==
    /\ ownerRec[h].state = "active"
    /\ ownerRec[h].turnState = "busy"
    /\ LET nextRev == ownerRec[h].sessionRev + 1
       IN /\ ownerRec' = [ownerRec EXCEPT ![h].turnState = "done", ![h].sessionRev = nextRev]
          /\ maxCommittedRev' = IF nextRev > maxCommittedRev THEN nextRev ELSE maxCommittedRev
    /\ UNCHANGED <<pull, committedJobs, destDirty, dirtyMarked, consumedCount, worker, runsCount, net, client, crashed>>

\* /join (requester-initiated pull): targets the requester's observed owner (client.attached at
\* client.seenEpoch) without peeking at global ownerRec[src]. An orphaned "staged" host from a
\* prior aborted transfer can also issue /join.
RequestPull(req) ==
    /\ AllowPull
    /\ pull.status = "idle"
    /\ req # client.attached
    /\ ownerRec[req].state \in {"none", "transferred", "staged"}
    /\ LET src == client.attached
           knownEpoch == client.seenEpoch
           msg == [kind |-> "pull_req", req |-> req, src |-> src, knownEpoch |-> knownEpoch]
       IN IF Defect = "pull_without_owner"
          THEN /\ ownerRec' = [ownerRec EXCEPT ![req] =
                       [state |-> "active", epoch |-> knownEpoch + 1,
                        outStageSeq |-> 0, stagedSeq |-> 0,
                        peer |-> src, pullRequester |-> "none", safeToRestart |-> FALSE,
                        prefix |-> ownerRec[src].prefix,
                        sessionRev |-> ownerRec[src].sessionRev,
                        ledger |-> ownerRec[src].ledger,
                        turnState |-> "idle", handoffPending |-> "none"]]
               /\ pull' = [status |-> "completed", req |-> req]
               /\ UNCHANGED <<maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                              worker, runsCount, net, client, crashed>>
          ELSE /\ pull' = [status |-> "pending", req |-> req]
               /\ net' = net \cup {msg}
               /\ UNCHANGED <<ownerRec, maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                              worker, runsCount, client, crashed>>

\* /leave (owner-initiated push): parks if turn is busy, otherwise increments monotonic outStageSeq
\* for this epoch, enters preparing, and sends StageReq carrying sessionRev and per-owner ledger.
OwnerInitiateHandoff(src, dst) ==
    /\ src # dst
    /\ ownerRec[src].state = "active"
    /\ ownerRec[src].epoch < MaxEpoch
    /\ ownerRec[src].handoffPending = "none"
    /\ ownerRec[src].outStageSeq < MaxOutStageSeq
    /\ IF ownerRec[src].turnState = "busy"
       THEN /\ ownerRec' = [ownerRec EXCEPT ![src].handoffPending = dst]
            /\ UNCHANGED net
       ELSE LET seq == ownerRec[src].outStageSeq + 1
            IN /\ ownerRec' = [ownerRec EXCEPT ![src].state = "preparing",
                                               ![src].peer = dst,
                                               ![src].pullRequester = "none",
                                               ![src].outStageSeq = seq,
                                               ![src].safeToRestart = FALSE]
               /\ net' = net \cup {[kind |-> "stage_req", src |-> src, dst |-> dst,
                                    nextEpoch |-> ownerRec[src].epoch + 1,
                                    stageSeq |-> seq,
                                    prefix |-> ownerRec[src].prefix,
                                    sessionRev |-> ownerRec[src].sessionRev,
                                    ledger |-> ownerRec[src].ledger]}
    /\ UNCHANGED <<pull, maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                   worker, runsCount, client, crashed>>

CanAcceptPull(msg) ==
    /\ ownerRec[msg.src].state = "active"
    /\ ownerRec[msg.src].epoch = msg.knownEpoch
    /\ ownerRec[msg.src].epoch < MaxEpoch
    /\ ownerRec[msg.src].handoffPending = "none"
    /\ ownerRec[msg.src].outStageSeq < MaxOutStageSeq

OwnerAcceptPull(msg) ==
    /\ msg \in net
    /\ msg.kind = "pull_req"
    /\ CanAcceptPull(msg)
    /\ IF ownerRec[msg.src].turnState = "busy"
       THEN /\ ownerRec' = [ownerRec EXCEPT ![msg.src].handoffPending = msg.req,
                                            ![msg.src].pullRequester = msg.req]
            /\ net' = net \ {msg}
       ELSE LET seq == ownerRec[msg.src].outStageSeq + 1
            IN /\ ownerRec' = [ownerRec EXCEPT ![msg.src].state = "preparing",
                                               ![msg.src].peer = msg.req,
                                               ![msg.src].pullRequester = msg.req,
                                               ![msg.src].outStageSeq = seq,
                                               ![msg.src].safeToRestart = FALSE]
               /\ net' = (net \ {msg}) \cup
                           {[kind |-> "stage_req", src |-> msg.src, dst |-> msg.req,
                             nextEpoch |-> ownerRec[msg.src].epoch + 1,
                             stageSeq |-> seq,
                             prefix |-> ownerRec[msg.src].prefix,
                             sessionRev |-> ownerRec[msg.src].sessionRev,
                             ledger |-> ownerRec[msg.src].ledger]}
    /\ UNCHANGED <<pull, maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                   worker, runsCount, client, crashed>>

\* When a pull_req can no longer proceed (stale owner/epoch, busy with another handoff, or at epoch
\* bound), return an explicit pull_refused unless Defect = "silent_drop_pull" simulates silent drop.
OwnerRefusePull(msg) ==
    /\ msg \in net
    /\ msg.kind = "pull_req"
    /\ ~CanAcceptPull(msg)
    /\ IF Defect = "silent_drop_pull"
       THEN net' = net \ {msg}
       ELSE net' = (net \ {msg}) \cup
                     {[kind |-> "pull_refused", req |-> msg.req, src |-> msg.src,
                       knownEpoch |-> msg.knownEpoch]}
    /\ UNCHANGED <<ownerRec, pull, maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                   worker, runsCount, client, crashed>>

RequesterHandlePullRefused(msg) ==
    /\ msg \in net
    /\ msg.kind = "pull_refused"
    /\ net' = net \ {msg}
    /\ IF pull.status = "pending" /\ pull.req = msg.req
       THEN pull' = [pull EXCEPT !.status = "refused"]
       ELSE UNCHANGED pull
    /\ UNCHANGED <<ownerRec, maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                   worker, runsCount, client, crashed>>

OwnerStartParkedHandoff(src) ==
    /\ ownerRec[src].state = "active"
    /\ ownerRec[src].turnState # "busy"
    /\ ownerRec[src].handoffPending # "none"
    /\ ownerRec[src].epoch < MaxEpoch
    /\ ownerRec[src].outStageSeq < MaxOutStageSeq
    /\ LET dst == ownerRec[src].handoffPending
           seq == ownerRec[src].outStageSeq + 1
       IN /\ ownerRec' = [ownerRec EXCEPT ![src].state = "preparing",
                                          ![src].peer = dst,
                                          ![src].outStageSeq = seq,
                                          ![src].handoffPending = "none",
                                          ![src].safeToRestart = FALSE]
          /\ net' = net \cup {[kind |-> "stage_req", src |-> src, dst |-> dst,
                               nextEpoch |-> ownerRec[src].epoch + 1,
                               stageSeq |-> seq,
                               prefix |-> ownerRec[src].prefix,
                               sessionRev |-> ownerRec[src].sessionRev,
                               ledger |-> ownerRec[src].ledger]}
    /\ UNCHANGED <<pull, maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                   worker, runsCount, client, crashed>>

\* Phase 1 on destination: verify clean checkout and strictly newer (nextEpoch, stagedSeq).
\* Re-staging the same (src, nextEpoch) requires strictly greater stageSeq so delayed pre-crash
\* stage_req messages cannot overwrite a newer checkpoint.
DestHandleStage(msg) ==
    /\ msg \in net
    /\ msg.kind = "stage_req"
    /\ LET dst == msg.dst
           src == msg.src
           newerRestage ==
               ownerRec[dst].state = "staged"
               /\ ownerRec[dst].epoch = msg.nextEpoch
               /\ ownerRec[dst].peer = src
               /\ (Defect = "no_stage_seq" \/ msg.stageSeq > ownerRec[dst].stagedSeq)
           canStage ==
               ~destDirty[dst]
               /\ (msg.nextEpoch > ownerRec[dst].epoch \/ newerRestage)
           nextPrefix == ComputePrefix(msg.prefix, HostOS(src), HostOS(dst))
       IN IF ~canStage
          THEN /\ net' = (net \ {msg}) \cup
                           {[kind |-> "stage_ack", dst |-> dst, src |-> src,
                             nextEpoch |-> msg.nextEpoch, stageSeq |-> msg.stageSeq, ok |-> FALSE]}
               /\ UNCHANGED ownerRec
          ELSE IF Defect = "activate_before_relinquish"
               THEN /\ ownerRec' = [ownerRec EXCEPT ![dst] =
                            [state |-> "active", epoch |-> msg.nextEpoch,
                             outStageSeq |-> 0, stagedSeq |-> msg.stageSeq,
                             peer |-> src, pullRequester |-> "none",
                             safeToRestart |-> FALSE, prefix |-> nextPrefix,
                             sessionRev |-> msg.sessionRev, ledger |-> msg.ledger,
                             turnState |-> "idle", handoffPending |-> "none"]]
                    /\ net' = (net \ {msg}) \cup
                                {[kind |-> "stage_ack", dst |-> dst, src |-> src,
                                  nextEpoch |-> msg.nextEpoch, stageSeq |-> msg.stageSeq, ok |-> TRUE]}
               ELSE /\ ownerRec' = [ownerRec EXCEPT ![dst] =
                            [state |-> "staged", epoch |-> msg.nextEpoch,
                             outStageSeq |-> 0, stagedSeq |-> msg.stageSeq,
                             peer |-> src, pullRequester |-> "none",
                             safeToRestart |-> FALSE, prefix |-> nextPrefix,
                             sessionRev |-> msg.sessionRev, ledger |-> msg.ledger,
                             turnState |-> "idle", handoffPending |-> "none"]]
                    /\ net' = (net \ {msg}) \cup
                                {[kind |-> "stage_ack", dst |-> dst, src |-> src,
                                  nextEpoch |-> msg.nextEpoch, stageSeq |-> msg.stageSeq, ok |-> TRUE]}
    /\ UNCHANGED <<pull, maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                   worker, runsCount, client, crashed>>

\* Phase 2 on source: validate exact (peer, nextEpoch, outStageSeq); abort cleanly on refusal
\* (returning pull_refused if this handoff came from /join), or durably write relinquished
\* BEFORE emitting CommitReq carrying the exact stageSeq.
SourceHandleStageAck(msg) ==
    /\ msg \in net
    /\ msg.kind = "stage_ack"
    /\ LET src == msg.src
           dst == msg.dst
           seqMatches == (Defect = "no_stage_seq" \/ ownerRec[src].outStageSeq = msg.stageSeq)
           refusal ==
               IF ownerRec[src].pullRequester # "none" /\ Defect # "silent_drop_pull"
               THEN {[kind |-> "pull_refused", req |-> ownerRec[src].pullRequester,
                      src |-> src, knownEpoch |-> ownerRec[src].epoch]}
               ELSE {}
       IN IF ownerRec[src].state = "preparing"
             /\ ownerRec[src].peer = dst
             /\ ownerRec[src].epoch + 1 = msg.nextEpoch
             /\ seqMatches
          THEN IF ~msg.ok
               THEN /\ ownerRec' = [ownerRec EXCEPT ![src].state = "active",
                                                    ![src].peer = "none",
                                                    ![src].pullRequester = "none"]
                    /\ net' = (net \ {msg}) \cup refusal
               ELSE /\ ownerRec' = [ownerRec EXCEPT ![src].state = "relinquished",
                                                    ![src].pullRequester = "none",
                                                    ![src].safeToRestart =
                                                        (Defect = "safe_to_restart_before_commit")]
                    /\ net' = (net \ {msg}) \cup
                                {[kind |-> "commit_req", src |-> src, dst |-> dst,
                                  nextEpoch |-> msg.nextEpoch, stageSeq |-> ownerRec[src].outStageSeq]}
          ELSE /\ net' = net \ {msg}
               /\ UNCHANGED ownerRec
    /\ UNCHANGED <<pull, maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                   worker, runsCount, client, crashed>>

\* Source crash before relinquish recovers active while preserving its monotonic outStageSeq.
\* In-flight fence_reply messages to the crashed process may be lost, so recovery requests a
\* fresh fence_req whenever an inherited older-epoch running/unknown job remains unreconciled.
\* If a /join pull requester was waiting on this attempt, notify it with pull_refused (monitor DOWN).
SourceCrashBeforeRelinquish(src) ==
    /\ AllowCrashes
    /\ crashed = 0
    /\ ownerRec[src].state = "preparing"
    /\ crashed' = 1
    /\ LET refusal ==
               IF ownerRec[src].pullRequester # "none" /\ Defect # "silent_drop_pull"
               THEN {[kind |-> "pull_refused", req |-> ownerRec[src].pullRequester,
                      src |-> src, knownEpoch |-> ownerRec[src].epoch]}
               ELSE {}
           survivingNet ==
               {m \in net :
                   ~(m.kind = "fence_reply"
                     /\ m.owner = src
                     /\ m.epoch = ownerRec[src].epoch)}
           refence ==
               IF HasUnreconciledInheritedJob(src) /\ Defect # "no_refence_on_crash"
               THEN {[kind |-> "fence_req", owner |-> src, epoch |-> ownerRec[src].epoch]}
               ELSE {}
       IN /\ ownerRec' = [ownerRec EXCEPT ![src].state = "active",
                                          ![src].peer = "none",
                                          ![src].pullRequester = "none"]
          /\ net' = survivingNet \cup refusal \cup refence
    /\ UNCHANGED <<pull, maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                   worker, runsCount, client>>

\* Source crash after durable relinquish may drop in-flight commit_req AND commit_ack to src;
\* recovery retries commit_req using its durable relinquished record.
SourceCrashAfterRelinquish(src) ==
    /\ AllowCrashes
    /\ crashed = 0
    /\ ownerRec[src].state = "relinquished"
    /\ crashed' = 1
    /\ net' = {m \in net :
                ~(m.kind \in {"commit_req", "commit_ack"}
                  /\ m.src = src
                  /\ m.nextEpoch = ownerRec[src].epoch + 1)}
    /\ UNCHANGED <<ownerRec, pull, maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                   worker, runsCount, client>>

SourceRetryCommit(src) ==
    /\ ownerRec[src].state = "relinquished"
    /\ LET nextEpoch == ownerRec[src].epoch + 1
           seq == ownerRec[src].outStageSeq
           reqMsg == [kind |-> "commit_req", src |-> src, dst |-> ownerRec[src].peer,
                      nextEpoch |-> nextEpoch, stageSeq |-> seq]
       IN /\ reqMsg \notin net
          /\ ~(\E m \in net : m.kind = "commit_ack" /\ m.src = src /\ m.nextEpoch = nextEpoch)
          /\ net' = net \cup {reqMsg}
    /\ UNCHANGED <<ownerRec, pull, maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                   worker, runsCount, client, crashed>>

\* Phase 3 on destination: promote staged -> active durably when stagedSeq matches, emit CommitAck,
\* publish owner_announce, resolve any pending /join pull on dst as completed, and emit ASYNC
\* fence_req to the worker (never teleporting worker state). Idempotently re-emits CommitAck if
\* dst has already committed msg.nextEpoch (or higher), unless Defect = "non_idempotent_commit".
DestHandleCommit(msg) ==
    /\ msg \in net
    /\ msg.kind = "commit_req"
    /\ LET dst == msg.dst
           src == msg.src
           seqMatches == (Defect = "no_stage_seq" \/ ownerRec[dst].stagedSeq = msg.stageSeq)
           alreadyCommitted ==
               ownerRec[dst].epoch >= msg.nextEpoch
               /\ ownerRec[dst].state \in {"active", "preparing", "relinquished", "transferred"}
       IN IF ownerRec[dst].state = "staged"
             /\ ownerRec[dst].epoch = msg.nextEpoch
             /\ ownerRec[dst].peer = src
             /\ seqMatches
          THEN /\ ownerRec' = [ownerRec EXCEPT ![dst].state = "active"]
               /\ pull' = IF pull.status = "pending" /\ pull.req = dst
                          THEN [pull EXCEPT !.status = "completed"]
                          ELSE pull
               /\ net' = (net \ {msg}) \cup
                           {[kind |-> "commit_ack", dst |-> dst, src |-> src,
                             nextEpoch |-> msg.nextEpoch, stageSeq |-> msg.stageSeq],
                            [kind |-> "owner_announce", host |-> dst, epoch |-> msg.nextEpoch]}
                           \cup (IF Jobs # {}
                                 THEN {[kind |-> "fence_req", owner |-> dst, epoch |-> msg.nextEpoch]}
                                 ELSE {})
          ELSE IF alreadyCommitted /\ Defect # "non_idempotent_commit"
               THEN /\ net' = (net \ {msg}) \cup
                                {[kind |-> "commit_ack", dst |-> dst, src |-> src,
                                  nextEpoch |-> msg.nextEpoch, stageSeq |-> msg.stageSeq]}
                    /\ UNCHANGED <<ownerRec, pull>>
               ELSE /\ net' = net \ {msg}
                    /\ UNCHANGED <<ownerRec, pull>>
    /\ UNCHANGED <<maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                   worker, runsCount, client, crashed>>

SourceHandleCommitAck(msg) ==
    /\ msg \in net
    /\ msg.kind = "commit_ack"
    /\ LET src == msg.src
           dst == msg.dst
       IN IF ownerRec[src].state = "relinquished"
             /\ ownerRec[src].peer = dst
             /\ ownerRec[src].epoch + 1 = msg.nextEpoch
          THEN /\ ownerRec' = [ownerRec EXCEPT ![src].state = "transferred",
                                               ![src].safeToRestart = TRUE]
               /\ net' = net \ {msg}
          ELSE /\ net' = net \ {msg}
               /\ UNCHANGED ownerRec
    /\ UNCHANGED <<pull, maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                   worker, runsCount, client, crashed>>

\* ── Async job dispatch, worker fencing, retained results, and at-most-once consumption ──

OwnerDispatchJob(h, j) ==
    /\ ownerRec[h].state = "active"
    /\ ownerRec[h].ledger[j].status = "idle"
    /\ LET nextAttempt == ownerRec[h].ledger[j].attempt + 1
           e == ownerRec[h].epoch
       IN /\ ownerRec' = [ownerRec EXCEPT ![h].ledger =
                [@ EXCEPT ![j] = [status |-> "running", attempt |-> nextAttempt, epoch |-> e]]]
          /\ net' = net \cup {[kind |-> "dispatch", owner |-> h, epoch |-> e,
                               job |-> j, attempt |-> nextAttempt]}
    /\ UNCHANGED <<pull, maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                   worker, runsCount, client, crashed>>

\* Worker receives async fence_req ONLY when online; advances highestEpoch and replies with
\* its local admitted ledger so the new owner can reconcile unadmitted older-epoch dispatches.
WorkerHandleFence(msg) ==
    /\ msg \in net
    /\ msg.kind = "fence_req"
    /\ worker.online
    /\ LET nextEpoch == IF msg.epoch > worker.highestEpoch THEN msg.epoch ELSE worker.highestEpoch
           nextRetained == IF Defect = "drop_unacked_result"
                           THEN [j \in Jobs |-> [present |-> FALSE, attempt |-> 0, epoch |-> 0]]
                           ELSE worker.retained
       IN /\ worker' = [worker EXCEPT !.highestEpoch = nextEpoch, !.retained = nextRetained]
          /\ net' = (net \ {msg}) \cup
                      {[kind |-> "fence_reply", owner |-> msg.owner, epoch |-> msg.epoch,
                        workerEpoch |-> nextEpoch, admitted |-> worker.admitted]}
    /\ UNCHANGED <<ownerRec, pull, maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                   runsCount, client, crashed>>

WorkerStartJob(msg) ==
    /\ msg \in net
    /\ msg.kind = "dispatch"
    /\ worker.online
    /\ LET j == msg.job
           stale == msg.epoch < worker.highestEpoch
       IN IF stale /\ Defect # "no_epoch_fence"
          THEN /\ net' = net \ {msg}
               /\ UNCHANGED <<worker, runsCount>>
          ELSE /\ ~worker.running[j].active
               /\ ~worker.retained[j].present
               /\ msg.attempt \notin worker.admitted[j]
               /\ net' = net \ {msg}
               /\ worker' = [worker EXCEPT
                               !.highestEpoch = IF msg.epoch > @ THEN msg.epoch ELSE @,
                               !.running = [@ EXCEPT ![j] =
                                   [active |-> TRUE, attempt |-> msg.attempt, epoch |-> msg.epoch]],
                               !.admitted = [@ EXCEPT ![j] = @ \cup {msg.attempt}],
                               !.staleExecuted = (@ \/ stale)]
               /\ runsCount' = [runsCount EXCEPT ![j] = @ + 1]
    /\ UNCHANGED <<ownerRec, pull, maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                   client, crashed>>

\* Worker finishes running attempt EVEN IF disconnected from owner (network partition);
\* result stays durably retained on worker until owner acknowledges after reconnect.
WorkerFinishJob(j) ==
    /\ worker.running[j].active
    /\ LET r == worker.running[j]
       IN worker' = [worker EXCEPT
                       !.running = [@ EXCEPT ![j] = [active |-> FALSE, attempt |-> 0, epoch |-> 0]],
                       !.retained = [@ EXCEPT ![j] = [present |-> TRUE, attempt |-> r.attempt, epoch |-> r.epoch]]]
    /\ UNCHANGED <<ownerRec, pull, maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                   runsCount, net, client, crashed>>

\* Worker sends (or re-sends) a retained result over net while online until acked.
WorkerSendResult(j) ==
    /\ worker.online
    /\ worker.retained[j].present
    /\ LET ret == worker.retained[j]
           msg == [kind |-> "result_msg", job |-> j, attempt |-> ret.attempt, epoch |-> ret.epoch]
       IN /\ msg \notin net
          /\ net' = net \cup {msg}
    /\ UNCHANGED <<ownerRec, pull, maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                   worker, runsCount, client, crashed>>

\* Active owner commits result into its own ledger ONCE, then emits async ack_result over net.
\* Re-delivery of result_msg (including after handoff before ack arrived) re-emits ack_result
\* idempotently without incrementing consumedCount a second time.
OwnerCommitResult(h, msg) ==
    /\ msg \in net
    /\ msg.kind = "result_msg"
    /\ ownerRec[h].state = "active"
    /\ ownerRec[h].epoch >= msg.epoch
    /\ LET j == msg.job
           entry == ownerRec[h].ledger[j]
           freshCommit == entry.status \in {"running", "unknown"} /\ entry.attempt = msg.attempt
           nextRev == IF freshCommit THEN ownerRec[h].sessionRev + 1 ELSE ownerRec[h].sessionRev
           ackMsg == [kind |-> "ack_result", owner |-> h, epoch |-> ownerRec[h].epoch,
                      job |-> j, attempt |-> msg.attempt]
       IN /\ IF freshCommit
             THEN /\ ownerRec' = [ownerRec EXCEPT
                                    ![h].sessionRev = nextRev,
                                    ![h].ledger = [@ EXCEPT ![j].status = "done"]]
                  /\ maxCommittedRev' = IF nextRev > maxCommittedRev THEN nextRev ELSE maxCommittedRev
                  /\ committedJobs' = committedJobs \cup {j}
                  /\ consumedCount' = [consumedCount EXCEPT ![j] = @ + 1]
             ELSE UNCHANGED <<ownerRec, maxCommittedRev, committedJobs, consumedCount>>
          /\ net' = (net \ {msg}) \cup {ackMsg}
    /\ UNCHANGED <<pull, destDirty, dirtyMarked, worker, runsCount, client, crashed>>

WorkerHandleAck(msg) ==
    /\ msg \in net
    /\ msg.kind = "ack_result"
    /\ worker.online
    /\ LET j == msg.job
           ret == worker.retained[j]
       IN /\ IF msg.epoch >= worker.highestEpoch /\ ret.present /\ ret.attempt = msg.attempt
             THEN worker' = [worker EXCEPT
                               !.highestEpoch = IF msg.epoch > @ THEN msg.epoch ELSE @,
                               !.retained = [@ EXCEPT ![j] = [present |-> FALSE, attempt |-> 0, epoch |-> 0]]]
             ELSE UNCHANGED worker
          /\ net' = net \ {msg}
    /\ UNCHANGED <<ownerRec, pull, maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                   runsCount, client, crashed>>

\* Worker network partition / disconnect (bounded to 1 partition for liveness checks): active owner
\* marks in-flight running attempts unknown (including unadmitted dispatches still in net) while
\* already-admitted attempts may complete locally offline and retain results until reconnect.
WorkerDisconnect ==
    /\ AllowWorkerDisconnect
    /\ worker.online
    /\ worker.disconnects = 0
    /\ \E h \in ActiveOwners, j \in Jobs : ownerRec[h].ledger[j].status = "running"
    /\ worker' = [worker EXCEPT !.online = FALSE, !.disconnects = 1]
    /\ ownerRec' = [h \in Owners |->
            IF ownerRec[h].state = "active"
            THEN [ownerRec[h] EXCEPT !.ledger = [j \in Jobs |->
                    IF ownerRec[h].ledger[j].status = "running"
                    THEN [ownerRec[h].ledger[j] EXCEPT !.status = "unknown"]
                    ELSE ownerRec[h].ledger[j]]]
            ELSE ownerRec[h]]
    /\ UNCHANGED <<pull, maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                   runsCount, net, client, crashed>>

WorkerReconnect ==
    /\ ~worker.online
    /\ worker' = [worker EXCEPT !.online = TRUE]
    /\ UNCHANGED <<ownerRec, pull, maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                   runsCount, net, client, crashed>>

\* Pure check jobs may retry under a fresh attempt_id after disconnect; side-effecting jobs MUST NOT.
OwnerRetryUnknown(h, j) ==
    /\ ownerRec[h].state = "active"
    /\ ownerRec[h].ledger[j].status = "unknown"
    /\ (j = "check" \/ Defect = "retry_unknown_side_effect")
    /\ ownerRec[h].ledger[j].attempt < 2
    /\ LET nextAttempt == ownerRec[h].ledger[j].attempt + 1
           e == ownerRec[h].epoch
       IN /\ ownerRec' = [ownerRec EXCEPT ![h].ledger =
                [@ EXCEPT ![j] = [status |-> "running", attempt |-> nextAttempt, epoch |-> e]]]
          /\ net' = net \cup {[kind |-> "dispatch", owner |-> h, epoch |-> e,
                               job |-> j, attempt |-> nextAttempt]}
    /\ UNCHANGED <<pull, maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                   worker, runsCount, client, crashed>>

\* Active owner processes async fence_reply: when workerEpoch >= ownerRec[h].epoch, any
\* older-epoch running OR unknown attempt absent from msg.admitted[j] is provably unadmitted
\* (and its older dispatch is fenced out), so it can be safely re-issued at the new epoch even
\* for side-effecting jobs without risking double execution.
\* While the owner is "preparing" an outgoing handoff at msg.epoch, preserve fence_reply in net
\* rather than discarding it so an aborted handoff (such as a dirty-checkout refusal) reconciles
\* once it returns to "active"; once ownership advances or relinquishes, discard obsolete replies.
OwnerReconcileFenceReply(msg) ==
    /\ msg \in net
    /\ msg.kind = "fence_reply"
    /\ LET h == msg.owner
       IN /\ (Defect = "discard_fence_while_preparing"
              \/ ~(ownerRec[h].state = "preparing" /\ ownerRec[h].epoch = msg.epoch))
          /\ IF ownerRec[h].state = "active" /\ ownerRec[h].epoch = msg.epoch
             THEN LET e == ownerRec[h].epoch
                      eligibleStatuses ==
                          IF Defect = "ignore_unknown_unadmitted"
                          THEN {"running"}
                          ELSE {"running", "unknown"}
                      toReissue == {j \in Jobs :
                          ownerRec[h].ledger[j].status \in eligibleStatuses
                          /\ ownerRec[h].ledger[j].epoch < e
                          /\ ownerRec[h].ledger[j].attempt \notin msg.admitted[j]}
                      reDispatches == {[kind |-> "dispatch", owner |-> h, epoch |-> e,
                                        job |-> j, attempt |-> ownerRec[h].ledger[j].attempt]
                                       : j \in toReissue}
                  IN /\ ownerRec' = [ownerRec EXCEPT ![h].ledger = [j \in Jobs |->
                           IF j \in toReissue
                           THEN [ownerRec[h].ledger[j] EXCEPT !.status = "running", !.epoch = e]
                           ELSE ownerRec[h].ledger[j]]]
                     /\ net' = (net \ {msg}) \cup reDispatches
             ELSE /\ net' = net \ {msg}
                  /\ UNCHANGED ownerRec
    /\ UNCHANGED <<pull, maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                   worker, runsCount, client, crashed>>

\* Waking client processes owner_announce messages over net, adopting strictly higher epochs
\* and ignoring stale announcements from earlier owners.
ClientDiscoverOwner(msg) ==
    /\ msg \in net
    /\ msg.kind = "owner_announce"
    /\ net' = net \ {msg}
    /\ IF msg.epoch > client.seenEpoch
       THEN client' = [attached |-> msg.host, seenEpoch |-> msg.epoch]
       ELSE UNCHANGED client
    /\ UNCHANGED <<ownerRec, pull, maxCommittedRev, committedJobs, destDirty, dirtyMarked, consumedCount,
                   worker, runsCount, crashed>>

Next ==
    \/ \E h \in Owners : MarkDestDirty(h)
    \/ \E h \in Owners : ClearDestDirty(h)
    \/ \E h \in Owners : OwnerBeginTurn(h)
    \/ \E h \in Owners : OwnerFinishTurn(h)
    \/ \E req \in Owners : RequestPull(req)
    \/ \E src \in Owners, dst \in Owners : OwnerInitiateHandoff(src, dst)
    \/ \E msg \in net : OwnerAcceptPull(msg)
    \/ \E msg \in net : OwnerRefusePull(msg)
    \/ \E msg \in net : RequesterHandlePullRefused(msg)
    \/ \E src \in Owners : OwnerStartParkedHandoff(src)
    \/ \E msg \in net : DestHandleStage(msg)
    \/ \E msg \in net : SourceHandleStageAck(msg)
    \/ \E src \in Owners : SourceCrashBeforeRelinquish(src)
    \/ \E src \in Owners : SourceCrashAfterRelinquish(src)
    \/ \E src \in Owners : SourceRetryCommit(src)
    \/ \E msg \in net : DestHandleCommit(msg)
    \/ \E msg \in net : SourceHandleCommitAck(msg)
    \/ \E h \in Owners, j \in Jobs : OwnerDispatchJob(h, j)
    \/ \E msg \in net : WorkerHandleFence(msg)
    \/ \E msg \in net : WorkerStartJob(msg)
    \/ \E j \in Jobs : WorkerFinishJob(j)
    \/ \E j \in Jobs : WorkerSendResult(j)
    \/ \E h \in Owners, msg \in net : OwnerCommitResult(h, msg)
    \/ \E msg \in net : WorkerHandleAck(msg)
    \/ WorkerDisconnect
    \/ WorkerReconnect
    \/ \E h \in Owners, j \in Jobs : OwnerRetryUnknown(h, j)
    \/ \E msg \in net : OwnerReconcileFenceReply(msg)
    \/ \E msg \in net : ClientDiscoverOwner(msg)

Spec == Init /\ [][Next]_vars

FairSpec ==
    /\ Spec
    /\ (\A h \in Owners : WF_vars(OwnerFinishTurn(h)))
    /\ (\A h \in Owners : WF_vars(OwnerStartParkedHandoff(h)))
    /\ WF_vars(\E msg \in net : OwnerAcceptPull(msg))
    /\ WF_vars(\E msg \in net : OwnerRefusePull(msg))
    /\ WF_vars(\E msg \in net : RequesterHandlePullRefused(msg))
    /\ WF_vars(\E msg \in net : ClientDiscoverOwner(msg))
    /\ WF_vars(\E msg \in net : DestHandleStage(msg))
    /\ WF_vars(\E msg \in net : SourceHandleStageAck(msg))
    /\ (\A h \in Owners : WF_vars(SourceRetryCommit(h)))
    /\ WF_vars(\E msg \in net : DestHandleCommit(msg))
    /\ WF_vars(\E msg \in net : SourceHandleCommitAck(msg))
    /\ WF_vars(\E msg \in net : WorkerHandleFence(msg))
    /\ WF_vars(\E msg \in net : WorkerStartJob(msg))
    /\ (\A j \in Jobs : WF_vars(WorkerFinishJob(j)))
    /\ (\A j \in Jobs : WF_vars(WorkerSendResult(j)))
    /\ (\A h \in Owners : WF_vars(\E msg \in net : OwnerCommitResult(h, msg)))
    /\ WF_vars(\E msg \in net : WorkerHandleAck(msg))
    /\ WF_vars(\E msg \in net : OwnerReconcileFenceReply(msg))
    /\ WF_vars(WorkerReconnect)

\* Safety Invariants.

TypeOK ==
    /\ \A h \in Owners :
        /\ ownerRec[h].state \in {"none", "active", "preparing", "staged", "relinquished", "transferred"}
        /\ ownerRec[h].epoch \in 0..MaxEpoch
        /\ ownerRec[h].safeToRestart \in BOOLEAN
        /\ ownerRec[h].sessionRev \in Nat
    /\ dirtyMarked \in BOOLEAN
    /\ pull.status \in {"idle", "pending", "completed", "refused"}
    /\ pull.req \in Owners \cup {"none"}
    /\ \A j \in Jobs :
        /\ consumedCount[j] \in 0..2
        /\ runsCount[j] \in 0..2
    /\ worker.highestEpoch \in 1..MaxEpoch

AtMostOneActiveOwner ==
    Cardinality(ActiveOwners) <= 1

SafeToRestartIsTruthful ==
    \A h \in Owners :
        ownerRec[h].safeToRestart =>
            \E d \in Owners \ {h} :
                ownerRec[d].epoch > ownerRec[h].epoch
                /\ ownerRec[d].state \in {"active", "preparing", "relinquished", "transferred"}

StaleOwnerCannotRun ==
    ~worker.staleExecuted

\* Host-path-neutral prefix continuity: cross-OS /leave and /join preserve portable prefix.
HandoffPreservesPrefix ==
    \A h \in Owners :
        ownerRec[h].state \in {"active", "preparing", "staged"} =>
            ownerRec[h].prefix = <<BasePrefix, "neutral">>

\* No handoff ever drops committed continuation revisions or completed job results.
CommittedStateNeverRegresses ==
    \A h \in ActiveOwners :
        /\ ownerRec[h].sessionRev >= maxCommittedRev
        /\ \A j \in committedJobs : ownerRec[h].ledger[j].status = "done"

DirtyCheckoutNeverClobbered ==
    \A h \in Owners :
        destDirty[h] => ownerRec[h].state \notin {"staged", "active", "preparing"}

ResultConsumedAtMostOnce ==
    \A j \in Jobs : consumedCount[j] <= 1

SideEffectAtMostOnce ==
    ("side_effect" \in Jobs) => runsCount["side_effect"] <= 1

\* Every running or unknown job on the active owner must retain a live path to completion:
\* the worker is running it, retains its unacked result, a result_msg or non-stale dispatch
\* for that attempt is in flight, or an active fence_req/fence_reply for this owner epoch
\* will reconcile the inherited older-epoch attempt.
RunningJobHasLiveBacking ==
    \A h \in ActiveOwners, j \in Jobs :
        LET entry == ownerRec[h].ledger[j]
        IN entry.status \in {"running", "unknown"} =>
            \/ (worker.running[j].active /\ worker.running[j].attempt = entry.attempt)
            \/ (worker.retained[j].present /\ worker.retained[j].attempt = entry.attempt)
            \/ (\E m \in net : m.kind = "result_msg" /\ m.job = j /\ m.attempt = entry.attempt)
            \/ (\E m \in net : m.kind = "dispatch" /\ m.job = j /\ m.attempt = entry.attempt
                               /\ m.epoch >= worker.highestEpoch)
            \/ (entry.epoch < ownerRec[h].epoch
                /\ \E m \in net : m.kind \in {"fence_req", "fence_reply"}
                                  /\ m.owner = h /\ m.epoch = ownerRec[h].epoch)

\* Action property: waking client's discovered owner epoch never regresses.
ClientEpochNeverRegresses ==
    [][client'.seenEpoch >= client.seenEpoch]_vars

\* Liveness Properties (checked in liveness slices).

\* Every preparing or relinquished host settles cleanly out of source-handoff limbo:
\* either back to "active" (abort/crash before relinquish), to "transferred" (CommitAck),
\* or to "staged" at a strictly higher epoch (if the new owner starts the next handoff
\* before a delayed CommitAck arrives, which itself proves the prior relinquish committed).
HandoffEventuallySettles ==
    \A h \in Owners :
        (ownerRec[h].state \in {"preparing", "relinquished"}) ~>
            (ownerRec[h].state \notin {"preparing", "relinquished"})

\* Every /join pull request eventually resolves to either completed ownership transfer or an
\* explicit refusal (never hanging forever in "pending").
PullEventuallyResolves ==
    (pull.status = "pending") ~> (pull.status \in {"completed", "refused"})

\* Waking clients eventually discover every active owner epoch published via owner_announce.
ClientEventuallyDiscoversActiveOwner ==
    \A e \in 1..MaxEpoch :
        (\E h \in Owners : ownerRec[h].state = "active" /\ ownerRec[h].epoch = e) ~>
            (client.seenEpoch >= e)

\* Every dispatched job (including one marked unknown across disconnect before handoff) is
\* eventually consumed once the worker reconnects and reconciles with the active owner.
RunningJobEventuallyConsumed ==
    \A j \in Jobs :
        (\E h \in ActiveOwners : ownerRec[h].ledger[j].status \in {"running", "unknown"}) ~>
            (consumedCount[j] = 1)
=========================================================================
