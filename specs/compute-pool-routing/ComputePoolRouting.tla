----------------------- MODULE ComputePoolRouting -----------------------
EXTENDS Naturals, FiniteSets

(*
Bounded TLA+ specification of Minga's portable compute-pool routing plane (#5945, #6811).

Models worker-owned local capacity admission (named concurrency lanes plus memory budgets)
under concurrent multi-session dispatch races, extensible capability readiness probes
fenced by monotonic (bootEpoch, capsRev) snapshots, single-flight base-checkout cache
warmup (modeled with explicit warmingCount to verify concurrency safety), symmetric
cross-OS routing (both Linux-owned sessions routing macOS jobs and macOS-owned sessions
routing Linux jobs), and sticky session prompt-prefix non-interference across joins,
leaves, drains, capability changes, and warmups.

Action                            | Elixir owner (planned & existing boundaries)
----------------------------------+----------------------------------------------------------
HostToggleOnline, HostSetDraining | lib/minga/distribution/connection_manager.ex
HostSetCap                        | lib/minga/distribution/worker_capabilities.ex
DeliverSnapshot                   | lib/minga/distribution/connection_manager.ex
StartWarmup, FinishWarmup         | lib/minga/distribution/worker_capabilities.ex,
                                  |   lib/minga/distribution/work.ex
RouteJob                          | lib/minga_agent/subagent/router.ex
WorkerAdmit, WorkerReject,        | lib/minga/distribution/work.ex,
WorkerFinish                      |   lib/minga_agent/subagent/runner.ex
SessionTurn                       | lib/minga_agent/providers/native.ex,
                                  |   lib/minga_agent/session/prefix_store.ex,
                                  |   lib/minga_agent/tools/child_agents.ex,
                                  |   lib/minga_agent/tools/introspection.ex

Seams with existing models:
- Local launch isolation and explicit enrollment stay in specs/remote-activation/.
- Durable per-turn admission and unknown-outcome reconciliation stay in specs/agent-turn/.
- Planned /leave and /join session ownership handoff lives in specs/compute-pool-handoff/.
*)

CONSTANTS
    Jobs,
    InitialSessionOwner,
    MaxFaults,
    KeepEligibleAlive,
    WireCap,
    Defect

Hosts == {"devbox", "mini", "laptop"}
Lanes == {"elixir_lint", "swift_build", "linux_build", "git_forge"}
CapKeys == {"gh_auth"}

ASSUME Jobs \subseteq {"j_lint1", "j_lint2", "j_swift", "j_linux", "j_gh"}
ASSUME InitialSessionOwner \in Hosts
ASSUME MaxFaults \in Nat
ASSUME KeepEligibleAlive \in BOOLEAN
ASSUME WireCap \in 1..2
ASSUME Defect \in {
    "none",
    "topology_in_prompt",
    "stale_caps_overwrite",
    "no_worker_admission_gate",
    "parallel_warmup_stampede",
    "rebalance_migrates_session",
    "dispatch_ignores_auth",
    "dispatch_ignores_os"
}

\* Host hardware profiles mirroring a Linux server (devbox), a memory-constrained macOS host
\* (mini), and a macOS laptop. Memory units: 1 unit ~= 4 GiB headroom (mini = 3 => 1 lint [2] + 1 swift [1]).
HostOS(h) ==
    CASE h = "devbox" -> "linux"
      [] h = "mini"   -> "macos"
      [] h = "laptop" -> "macos"

HostRam(h) ==
    CASE h = "devbox" -> 5
      [] h = "mini"   -> 3
      [] h = "laptop" -> 3

HostLaneCap(h, lane) ==
    CASE h = "devbox" /\ lane = "elixir_lint" -> 2
      [] h = "devbox" /\ lane = "swift_build" -> 0
      [] h = "devbox" /\ lane = "linux_build" -> 1
      [] h = "devbox" /\ lane = "git_forge"   -> 2
      [] h = "mini"   /\ lane = "elixir_lint" -> 1
      [] h = "mini"   /\ lane = "swift_build" -> 1
      [] h = "mini"   /\ lane = "linux_build" -> 0
      [] h = "mini"   /\ lane = "git_forge"   -> 1
      [] h = "laptop" /\ lane = "elixir_lint" -> 1
      [] h = "laptop" /\ lane = "swift_build" -> 1
      [] h = "laptop" /\ lane = "linux_build" -> 0
      [] h = "laptop" /\ lane = "git_forge"   -> 1

EffectiveLaneCap(h, lane) ==
    IF Defect = "dispatch_ignores_os" /\ lane = "linux_build"
    THEN 1
    ELSE HostLaneCap(h, lane)

\* Recipe requirements for modeled jobs (both macOS-required j_swift and Linux-required j_linux).
JobOS(j) ==
    CASE j = "j_swift" -> "macos"
      [] j = "j_linux" -> "linux"
      [] OTHER         -> "any"

JobLane(j) ==
    CASE j \in {"j_lint1", "j_lint2"} -> "elixir_lint"
      [] j = "j_swift"                -> "swift_build"
      [] j = "j_linux"                -> "linux_build"
      [] j = "j_gh"                   -> "git_forge"

JobRam(j) ==
    IF j \in {"j_lint1", "j_lint2"} THEN 2 ELSE 1

JobReqCap(j) ==
    IF j = "j_gh" THEN "gh_auth" ELSE "none"

JobNeedsWarm(j) ==
    j \in {"j_lint1", "j_lint2"}

WarmupRam == 2
WarmupLane == "elixir_lint"
StaticPromptBase == "stable_session_prefix"

VARIABLES
    host,               \* Per-host authoritative local state
    view,               \* Router's last accepted capability snapshot per host
    maxObservedRev,     \* Highest <<bootEpoch, capsRev>> ever delivered to router per host
    wire,               \* Bounded in-flight capability snapshots per host (may arrive out of order)
    job,                \* Per-job scheduling and execution state
    session,            \* Sticky active session and its computed prompt-prefix signature
    admittedIneligible, \* Safety witness: TRUE if a worker ever admitted an ineligible job
    faults              \* Remaining topology/readiness fault budget

vars == <<host, view, maxObservedRev, wire, job, session, admittedIneligible, faults>>

RECURSIVE SumRam(_)
SumRam(S) ==
    IF S = {} THEN 0
    ELSE LET j == CHOOSE x \in S : TRUE
         IN JobRam(j) + SumRam(S \ {j})

\* Lexicographic ordering on <<bootEpoch, capsRev>> so worker reboots reset capsRev safely
\* while still fencing out pre-reboot delayed snapshots.
RevLT(a, b) ==
    a[1] < b[1] \/ (a[1] = b[1] /\ a[2] < b[2])

RevMax(a, b) ==
    IF RevLT(a, b) THEN b ELSE a

UsedRam(h) ==
    SumRam(host[h].activeJobs) + host[h].warmups * WarmupRam

UsedLane(h, lane) ==
    Cardinality({j \in host[h].activeJobs : JobLane(j) = lane})
    + (IF lane = WarmupLane THEN host[h].warmups ELSE 0)

CapReady(caps, reqCap) ==
    IF reqCap = "none" THEN TRUE ELSE caps[reqCap] = "ready"

OSMatches(h, reqOS) ==
    reqOS = "any" \/ HostOS(h) = reqOS

\* True capability eligibility without any defect bypass.
RealEligible(h, rec, j) ==
    /\ rec.online
    /\ ~rec.draining
    /\ OSMatches(h, JobOS(j))
    /\ HostLaneCap(h, JobLane(j)) > 0
    /\ CapReady(rec.caps, JobReqCap(j))

\* Router/worker eligibility check (with defect toggles for auth-readiness and OS-gate bug controls).
HardEligible(h, rec, j) ==
    /\ rec.online
    /\ ~rec.draining
    /\ (Defect = "dispatch_ignores_os" \/ (OSMatches(h, JobOS(j)) /\ HostLaneCap(h, JobLane(j)) > 0))
    /\ (Defect = "dispatch_ignores_auth" \/ CapReady(rec.caps, JobReqCap(j)))

\* Worker-local atomic admission check against authoritative host state.
WorkerCanAdmit(h, j) ==
    /\ HardEligible(h, host[h], j)
    /\ (~JobNeedsWarm(j) \/ host[h].cache = "warm")
    /\ UsedLane(h, JobLane(j)) + 1 <= EffectiveLaneCap(h, JobLane(j))
    /\ UsedRam(h) + JobRam(j) <= HostRam(h)

\* Independent session routers decide from each host's published snapshot without a global lock,
\* so two queued jobs can concurrently race into "dispatched" on the same host and genuinely
\* exercise the worker-side atomic admission gate under Defect = "none".
ViewCanDispatch(h, j) ==
    /\ HardEligible(h, view[h], j)
    /\ (~JobNeedsWarm(j) \/ view[h].cache = "warm")
    /\ view[h].usedLane[JobLane(j)] < EffectiveLaneCap(h, JobLane(j))
    /\ view[h].usedRam + JobRam(j) <= HostRam(h)

\* Pure routing classification computed from the router's view.
RouterQueuedClass(j) ==
    LET eligible == {h \in Hosts : HardEligible(h, view[h], j)}
        coldOnly == eligible # {} /\ \A h \in eligible : JobNeedsWarm(j) /\ view[h].cache # "warm"
    IN IF \E h \in Hosts : ViewCanDispatch(h, j) THEN "dispatch"
       ELSE IF eligible = {} THEN "ineligible"
       ELSE IF coldOnly THEN "warmup_and_queue"
       ELSE "wait_busy"

\* Real prefix calculation: healthy design depends ONLY on StaticPromptBase;
\* Defect = "topology_in_prompt" (#6788) couples it to live pool view (online, draining, caps, cache).
LiveTopologyInput(v) ==
    [h \in Hosts |-> <<v[h].online, v[h].draining, v[h].caps, v[h].cache>>]

ComputeSessionPrefix(v) ==
    IF Defect = "topology_in_prompt"
    THEN <<StaticPromptBase, LiveTopologyInput(v)>>
    ELSE <<StaticPromptBase, "static">>

MakeSnapshot(h, rec) ==
    [h |-> h,
     rev |-> <<rec.bootEpoch, rec.capsRev>>,
     online |-> rec.online,
     draining |-> rec.draining,
     caps |-> rec.caps,
     cache |-> rec.cache,
     usedRam |-> SumRam(rec.activeJobs) + rec.warmups * WarmupRam,
     usedLane |-> [lane \in Lanes |->
         Cardinality({j \in rec.activeJobs : JobLane(j) = lane})
         + (IF lane = WarmupLane THEN rec.warmups ELSE 0)]]

SnapshotToView(msg) ==
    [rev |-> msg.rev, online |-> msg.online, draining |-> msg.draining,
     caps |-> msg.caps, cache |-> msg.cache,
     usedRam |-> msg.usedRam, usedLane |-> msg.usedLane]

WireCount(h) == Cardinality({m \in wire : m.h = h})

\* Keep up to WireCap snapshots per host in wire, never dropping the newest snapshot.
\* With WireCap = 2 (safety slices), an older snapshot stays alongside the newest so out-of-order
\* delivery is always reachable; with WireCap = 1 (liveness slice), snapshots remain delayed in wire
\* without multiplying liveness state by wire-reordering combinations.
EmitSnapshot(w, h, rec) ==
    LET msg == MakeSnapshot(h, rec)
        sameH == {m \in w : m.h = h}
    IN IF WireCap = 1
       THEN (w \ sameH) \cup {msg}
       ELSE IF Cardinality(sameH) < WireCap
            THEN w \cup {msg}
            ELSE LET oldest == CHOOSE m \in sameH : \A m2 \in sameH : ~RevLT(m2.rev, m.rev)
                 IN (w \ {oldest}) \cup {msg}

InitHost(h) ==
    CASE h = "devbox" ->
            [online |-> TRUE, draining |-> FALSE, caps |-> [gh_auth |-> "ready"],
             cache |-> "warm", warmups |-> 0, bootEpoch |-> 1, capsRev |-> 1, activeJobs |-> {}]
      [] h = "mini" ->
            [online |-> TRUE, draining |-> FALSE, caps |-> [gh_auth |-> "expired"],
             cache |-> "cold", warmups |-> 0, bootEpoch |-> 1, capsRev |-> 1, activeJobs |-> {}]
      [] h = "laptop" ->
            [online |-> FALSE, draining |-> FALSE, caps |-> [gh_auth |-> "ready"],
             cache |-> "cold", warmups |-> 0, bootEpoch |-> 1, capsRev |-> 1, activeJobs |-> {}]

InitView(h) ==
    LET rec == InitHost(h)
    IN [rev |-> <<1, 1>>, online |-> rec.online, draining |-> FALSE,
        caps |-> rec.caps, cache |-> rec.cache,
        usedRam |-> 0, usedLane |-> [lane \in Lanes |-> 0]]

InitViewMap == [h \in Hosts |-> InitView(h)]
InitTopologySig == LiveTopologyInput(InitViewMap)
InitPrefix == ComputeSessionPrefix(InitViewMap)

Init ==
    /\ host = [h \in Hosts |-> InitHost(h)]
    /\ view = InitViewMap
    /\ maxObservedRev = [h \in Hosts |-> <<1, 1>>]
    /\ wire = {}
    /\ job = [j \in Jobs |-> [status |-> "queued", target |-> "none"]]
    /\ session = [owner |-> InitialSessionOwner,
                  prefix |-> InitPrefix,
                  turnTaken |-> FALSE]
    /\ admittedIneligible = FALSE
    /\ faults = MaxFaults

\* Host membership, reboot, drain, and extensible capability transitions.
\* Coming back online increments bootEpoch and resets capsRev to 1, modeling an in-memory
\* counter across daemon restarts without losing monotonicity against pre-reboot snapshots.

HostToggleOnline(h) ==
    /\ faults > 0
    /\ (~KeepEligibleAlive \/ h = "laptop")
    /\ LET nextOnline == ~host[h].online
           nextBoot == IF nextOnline THEN host[h].bootEpoch + 1 ELSE host[h].bootEpoch
           nextRev == IF nextOnline THEN 1 ELSE host[h].capsRev + 1
           dropped == IF nextOnline THEN host[h].activeJobs ELSE {}
           nextWarmups == IF nextOnline THEN host[h].warmups ELSE 0
           nextCache == IF ~nextOnline /\ host[h].cache = "warming" THEN "cold" ELSE host[h].cache
           nextRec == [host[h] EXCEPT !.online = nextOnline,
                                      !.bootEpoch = nextBoot,
                                      !.capsRev = nextRev,
                                      !.warmups = nextWarmups,
                                      !.cache = nextCache,
                                      !.activeJobs = dropped]
       IN /\ host' = [host EXCEPT ![h] = nextRec]
          /\ wire' = EmitSnapshot(wire, h, nextRec)
          /\ job' = [j \in Jobs |->
                IF ~nextOnline /\ job[j].target = h /\ job[j].status \in {"dispatched", "running"}
                THEN [status |-> "queued", target |-> "none"]
                ELSE job[j]]
          /\ faults' = faults - 1
          /\ IF Defect = "rebalance_migrates_session" /\ nextOnline /\ h # session.owner
             THEN session' = [session EXCEPT !.owner = h]
             ELSE UNCHANGED session
          /\ UNCHANGED <<view, maxObservedRev, admittedIneligible>>

HostSetDraining(h) ==
    /\ faults > 0
    /\ host[h].online
    /\ (~KeepEligibleAlive \/ h = "laptop")
    /\ LET nextDrain == ~host[h].draining
           nextRec == [host[h] EXCEPT !.draining = nextDrain, !.capsRev = @ + 1]
       IN /\ host' = [host EXCEPT ![h] = nextRec]
          /\ wire' = EmitSnapshot(wire, h, nextRec)
          /\ faults' = faults - 1
          /\ UNCHANGED <<view, maxObservedRev, job, session, admittedIneligible>>

HostSetCap(h, k, val) ==
    /\ faults > 0
    /\ host[h].online
    /\ host[h].caps[k] # val
    /\ (~KeepEligibleAlive \/ h # "devbox" \/ val = "ready")
    /\ LET nextRec == [host[h] EXCEPT !.caps = [@ EXCEPT ![k] = val], !.capsRev = @ + 1]
       IN /\ host' = [host EXCEPT ![h] = nextRec]
          /\ wire' = EmitSnapshot(wire, h, nextRec)
          /\ faults' = faults - 1
          /\ UNCHANGED <<view, maxObservedRev, job, session, admittedIneligible>>

\* Deliver an in-flight capability snapshot. Stale snapshots (rev < view[h].rev) are dropped
\* unless Defect = "stale_caps_overwrite" simulates missing version fencing.
DeliverSnapshot(msg) ==
    /\ msg \in wire
    /\ LET h == msg.h
           stale == RevLT(msg.rev, view[h].rev)
           newMax == RevMax(msg.rev, maxObservedRev[h])
       IN /\ wire' = wire \ {msg}
          /\ maxObservedRev' = [maxObservedRev EXCEPT ![h] = newMax]
          /\ IF ~stale \/ Defect = "stale_caps_overwrite"
             THEN view' = [view EXCEPT ![h] = SnapshotToView(msg)]
             ELSE UNCHANGED view
          /\ UNCHANGED <<host, job, session, admittedIneligible, faults>>

\* Single-flight base-checkout cache warmup (worker-owned).
\* Under Defect = "parallel_warmup_stampede", a cold/warming host allows a second concurrent
\* warmup without single-flight gating, violating both SingleFlightWarmup and memory budgets.

StartWarmup(h) ==
    /\ host[h].online
    /\ ~host[h].draining
    /\ HostLaneCap(h, WarmupLane) > 0
    /\ IF Defect = "parallel_warmup_stampede"
       THEN host[h].cache \in {"cold", "warming"} /\ host[h].warmups < 2
       ELSE /\ host[h].cache = "cold"
            /\ host[h].warmups = 0
            /\ UsedLane(h, WarmupLane) + 1 <= HostLaneCap(h, WarmupLane)
            /\ UsedRam(h) + WarmupRam <= HostRam(h)
    /\ LET nextRec == [host[h] EXCEPT !.cache = "warming",
                                      !.warmups = @ + 1,
                                      !.capsRev = @ + 1]
       IN /\ host' = [host EXCEPT ![h] = nextRec]
          /\ wire' = EmitSnapshot(wire, h, nextRec)
          /\ UNCHANGED <<view, maxObservedRev, job, session, admittedIneligible, faults>>

FinishWarmup(h) ==
    /\ host[h].online
    /\ host[h].warmups > 0
    /\ LET nextWarmups == host[h].warmups - 1
           nextCache == IF nextWarmups = 0 THEN "warm" ELSE "warming"
           nextRec == [host[h] EXCEPT !.warmups = nextWarmups,
                                      !.cache = nextCache,
                                      !.capsRev = @ + 1]
       IN /\ host' = [host EXCEPT ![h] = nextRec]
          /\ wire' = EmitSnapshot(wire, h, nextRec)
          /\ UNCHANGED <<view, maxObservedRev, job, session, admittedIneligible, faults>>

\* Pure routing dispatch and worker-side atomic admission.

RouteJob(j, h) ==
    /\ job[j].status = "queued"
    /\ ViewCanDispatch(h, j)
    /\ job' = [job EXCEPT ![j] = [status |-> "dispatched", target |-> h]]
    /\ UNCHANGED <<host, view, maxObservedRev, wire, session, admittedIneligible, faults>>

WorkerAdmit(h, j) ==
    /\ job[j].status = "dispatched"
    /\ job[j].target = h
    /\ (WorkerCanAdmit(h, j)
        \/ (Defect = "no_worker_admission_gate" /\ HardEligible(h, host[h], j)))
    /\ LET nextRec == [host[h] EXCEPT !.activeJobs = @ \cup {j}, !.capsRev = @ + 1]
       IN /\ host' = [host EXCEPT ![h] = nextRec]
          /\ wire' = EmitSnapshot(wire, h, nextRec)
          /\ job' = [job EXCEPT ![j].status = "running"]
          /\ admittedIneligible' = (admittedIneligible \/ ~RealEligible(h, host[h], j))
          /\ UNCHANGED <<view, maxObservedRev, session, faults>>

\* Worker rejects an infeasible racing dispatch and includes its authoritative snapshot in the
\* RPC rejection reply so the caller refreshes view[h] immediately without spinning on stale view.
WorkerReject(h, j) ==
    /\ job[j].status = "dispatched"
    /\ job[j].target = h
    /\ ~WorkerCanAdmit(h, j)
    /\ Defect # "no_worker_admission_gate"
    /\ LET snap == MakeSnapshot(h, host[h])
           stale == RevLT(snap.rev, view[h].rev)
       IN /\ job' = [job EXCEPT ![j] = [status |-> "queued", target |-> "none"]]
          /\ maxObservedRev' = [maxObservedRev EXCEPT ![h] = RevMax(snap.rev, @)]
          /\ IF ~stale \/ Defect = "stale_caps_overwrite"
             THEN view' = [view EXCEPT ![h] = SnapshotToView(snap)]
             ELSE UNCHANGED view
          /\ UNCHANGED <<host, wire, session, admittedIneligible, faults>>

WorkerFinish(h, j) ==
    /\ job[j].status = "running"
    /\ job[j].target = h
    /\ j \in host[h].activeJobs
    /\ LET nextRec == [host[h] EXCEPT !.activeJobs = @ \ {j}, !.capsRev = @ + 1]
       IN /\ host' = [host EXCEPT ![h] = nextRec]
          /\ wire' = EmitSnapshot(wire, h, nextRec)
          /\ job' = [job EXCEPT ![j] = [status |-> "done", target |-> h]]
          /\ UNCHANGED <<view, maxObservedRev, session, admittedIneligible, faults>>

\* Sticky session prompt turn recomputing its prefix from ComputeSessionPrefix(view) after any
\* live pool view change (online, draining, caps, or cache). Nondeterministic firing lets TLC
\* test Turn 2 at every reachable changed topology without multiplying state by turn history.
SessionTurn ==
    /\ ~session.turnTaken
    /\ LiveTopologyInput(view) # InitTopologySig
    /\ session' = [session EXCEPT !.prefix = ComputeSessionPrefix(view),
                                  !.turnTaken = TRUE]
    /\ UNCHANGED <<host, view, maxObservedRev, wire, job, admittedIneligible, faults>>

Next ==
    \/ \E h \in Hosts : HostToggleOnline(h)
    \/ \E h \in Hosts : HostSetDraining(h)
    \/ \E h \in Hosts, k \in CapKeys, v \in {"ready", "expired"} : HostSetCap(h, k, v)
    \/ \E msg \in wire : DeliverSnapshot(msg)
    \/ \E h \in Hosts : StartWarmup(h)
    \/ \E h \in Hosts : FinishWarmup(h)
    \/ \E j \in Jobs, h \in Hosts : RouteJob(j, h)
    \/ \E h \in Hosts, j \in Jobs : WorkerAdmit(h, j)
    \/ \E h \in Hosts, j \in Jobs : WorkerReject(h, j)
    \/ \E h \in Hosts, j \in Jobs : WorkerFinish(h, j)
    \/ SessionTurn

Spec == Init /\ [][Next]_vars

FairSpec ==
    /\ Spec
    /\ (\A h \in Hosts : WF_vars(StartWarmup(h)))
    /\ (\A h \in Hosts : WF_vars(FinishWarmup(h)))
    /\ WF_vars(\E msg \in wire : DeliverSnapshot(msg))
    /\ (\A j \in Jobs : WF_vars(\E h \in Hosts : RouteJob(j, h)))
    /\ (\A h \in Hosts, j \in Jobs : WF_vars(WorkerAdmit(h, j)))
    /\ (\A h \in Hosts, j \in Jobs : WF_vars(WorkerReject(h, j)))
    /\ (\A h \in Hosts, j \in Jobs : WF_vars(WorkerFinish(h, j)))

\* Safety Invariants.

TypeOK ==
    /\ \A h \in Hosts :
        /\ host[h].online \in BOOLEAN
        /\ host[h].draining \in BOOLEAN
        /\ host[h].cache \in {"cold", "warming", "warm"}
        /\ host[h].warmups \in 0..2
        /\ host[h].activeJobs \subseteq Jobs
        /\ view[h].online \in BOOLEAN
        /\ view[h].draining \in BOOLEAN
        /\ view[h].cache \in {"cold", "warming", "warm"}
    /\ \A j \in Jobs :
        /\ job[j].status \in {"queued", "dispatched", "running", "done"}
        /\ job[j].target \in Hosts \cup {"none"}
    /\ session.owner \in Hosts

\* #6788 invariant: live joins, leaves, drains, readiness changes, and warmups never mutate prefix
\* relative to the immutable Turn 1 prefix captured at session start.
PrefixIndependentOfPool ==
    session.prefix = InitPrefix

\* Active sessions stay sticky on their owning host across routine joins, leaves, and drains.
SessionAffinityPreserved ==
    session.owner = InitialSessionOwner

\* Worker-owned admission never exceeds either named lane limits or host RAM budget (including warmup).
MemoryAndLaneBudgetNeverExceeded ==
    \A h \in Hosts :
        /\ UsedRam(h) <= HostRam(h)
        /\ \A lane \in Lanes : UsedLane(h, lane) <= HostLaneCap(h, lane)

\* No job is ever admitted onto a host lacking its required OS, lane, or verified capability readiness.
NeverAdmittedToIneligibleHost ==
    ~admittedIneligible

\* Single-flight warmup: at most one warmup runs on a host at a time, only while online,
\* and within lane limits.
SingleFlightWarmup ==
    \A h \in Hosts :
        /\ host[h].warmups <= 1
        /\ (host[h].warmups > 0 => host[h].online /\ UsedLane(h, WarmupLane) <= HostLaneCap(h, WarmupLane))

\* Out-of-order delayed capability snapshots never overwrite a newer accepted (bootEpoch, capsRev).
StaleCapsRejected ==
    \A h \in Hosts : view[h].rev = maxObservedRev[h]

\* Non-tautological classification check: compares RouterQueuedClass (computed via HardEligible)
\* against RealEligible (which enforces verified OS, lane, and capability readiness with no bypass).
ClassificationTruthful ==
    \A j \in Jobs :
        job[j].status = "queued" =>
            /\ (RouterQueuedClass(j) = "ineligible" <=> ~\E h \in Hosts : RealEligible(h, view[h], j))
            /\ (RouterQueuedClass(j) = "warmup_and_queue" =>
                    (\E h \in Hosts : RealEligible(h, view[h], j))
                    /\ (\A h \in Hosts : RealEligible(h, view[h], j) => view[h].cache # "warm"))

\* Active jobs on hosts match job[j].status = "running" and target = h.
AccountingConsistent ==
    \A j \in Jobs, h \in Hosts :
        (j \in host[h].activeJobs) <=> (job[j].status = "running" /\ job[j].target = h)

\* Liveness Property (checked in liveness slices).

AllJobsComplete ==
    <>(\A j \in Jobs : job[j].status = "done")
=========================================================================
