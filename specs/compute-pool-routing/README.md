# Compute pool routing and prompt-cache non-interference

Enrolled Minga hosts join, leave, drain, warm build caches, and refresh capability readiness probes throughout the day. Routing discrete jobs across those hosts must never exceed a host's memory or named concurrency lane budgets, must never admit a job to a host whose required capability is unavailable or expired, and must never mutate an active session's immutable request prefix or migrate a running session.

This model specifies the routing plane of [#5945](https://github.com/getminga/minga/issues/5945) under [#6811](https://github.com/getminga/minga/issues/6811). It models three asymmetric hosts (`devbox` on Linux with 5 RAM units and 2 `elixir_lint` lanes, `mini` on macOS with 3 RAM units, 1 `elixir_lint` lane, 1 `swift_build` lane, cold build cache, and expired `gh_auth`, and `laptop` on macOS starting offline), an extensible capability map (`CapKeys`, starting with `gh_auth`), out-of-order capability snapshots fenced by lexicographic `(bootEpoch, capsRev)` pairs so daemon restarts safely reset `capsRev`, independent multi-session routers racing against a worker-owned atomic lane and memory admission gate, single-flight base-checkout cache warmup (modeled with an explicit `warmups` count), and a sticky session taking Turn 2 across live topology changes.

## Bounds and checks

```sh
TLC_WORKERS=2 scripts/tlc --models compute-pool-routing
```

- [Main](ComputePoolRouting.cfg): 3 hosts, 3 distinct job classes (`j_lint1`, `j_swift`, `j_gh`), `WireCap = 2`, and 1 topology or readiness fault (1,028,283 distinct states, 42 s). Proves split-capability routing (`j_swift` to `mini`, `j_gh` to `devbox` while `mini` has expired `gh_auth`, and `j_lint1` across warm lanes), multi-session concurrent dispatch races, warmup exclusivity, and prefix non-interference.
- [Concurrent lint lanes](checks/concurrent-lint-lanes.cfg): 2 concurrent `elixir_lint` jobs racing across `devbox`, `mini`, and `laptop` with `WireCap = 2`, 2 faults, reboots incrementing `bootEpoch`, and out-of-order snapshot delivery (1,114,345 distinct states, 40 s). Exercises the worker-side atomic admission gate and monotonic `(bootEpoch, capsRev)` rejection.
- [Liveness (compute and OS lanes)](checks/liveness.cfg): `FairSpec` over `j_lint1` and `j_swift` with `MaxFaults = 2` (`WireCap = 1`) so `laptop` can join, warm up, admit work, and disconnect or drain, displacing jobs for re-routing to `devbox` or `mini` (101,299 distinct states, 17 s). Proves `AllJobsComplete`.
- [Liveness (capability-gated lane)](checks/liveness-auth.cfg): `FairSpec` over `j_gh` with `MaxFaults = 2` (`WireCap = 1`) so `mini` toggles `gh_auth` ready/expired and `laptop` joins, admits `j_gh`, and disconnects/drains while `j_gh` re-routes to an auth-ready host (11,736 distinct states, 3 s). Proves `AllJobsComplete`.

Checked invariants and properties:

- `PrefixIndependentOfPool`: `ComputeSessionPrefix(view)` returns the immutable Turn 1 prefix across live joins, leaves, drains, readiness updates, and warmups (#6788).
- `SessionAffinityPreserved`: active sessions stay pinned on their owning host across routine worker joins, leaves, and drains; only explicit planned handoff (`specs/compute-pool-handoff/`) moves a session.
- `MemoryAndLaneBudgetNeverExceeded`: active jobs plus any active base-checkout warmup on a host stay within both per-lane limits and host RAM budget, even when independent session routers race concurrent dispatches against a stale view.
- `NeverAdmittedToIneligibleHost`: a worker never admits a job when offline, draining, wrong OS, or missing a ready required capability (a capability that expires after legal admission stops future admissions without invalidating the past admit).
- `SingleFlightWarmup`: at most one base-checkout warmup runs per host (`warmups <= 1`), only while online, and within the host's `elixir_lint` lane and RAM budget.
- `StaleCapsRejected`: delayed capability snapshots with `(bootEpoch, capsRev) < view[h].rev` cannot overwrite a newer observed state, including pre-reboot snapshots after a host restarts.
- `ClassificationTruthful`: queued job classification (`RouterQueuedClass`, computed from `HardEligible`) matches `RealEligible` without bypass, cleanly separating `"ineligible"`, `"warmup_and_queue"`, and `"wait_busy"`.
- `AccountingConsistent`: worker-held active jobs always agree with job running state and target.

## Bug controls (`bugs/*.cfg`)

Each control reintroduces one failure mode and must violate its named invariant:

1. `bugs/6788-topology-in-system-prompt.cfg` -> violates `PrefixIndependentOfPool`. Models #6788, where `ComputeSessionPrefix(view)` injects live remote worker topology into the Native base system prompt and changes the prefix on Turn 2 after a host joins, drains, or changes readiness.
2. `bugs/stale-caps-overwrites-auth-expiry.cfg` -> violates `StaleCapsRejected`. A delayed older snapshot with `gh_auth = "ready"` overwrites a newer `gh_auth = "expired"` observation when `(bootEpoch, capsRev)` fencing is missing.
3. `bugs/concurrent-dispatch-double-books-lane.cfg` -> violates `MemoryAndLaneBudgetNeverExceeded`. Two concurrent `elixir_lint` dispatches both land on `mini`'s single 2-unit lint lane when the worker skips its local atomic admission gate.
4. `bugs/parallel-cold-warmup-stampede.cfg` -> violates `SingleFlightWarmup`. Starting a second concurrent cold base-checkout warmup without single-flight gating stacks parallel warmups on the same host.
5. `bugs/rebalance-migrates-session.cfg` -> violates `SessionAffinityPreserved`. Migrating a running session onto a newly joined host violates sticky session ownership.
6. `bugs/dispatch-ignores-auth-readiness.cfg` -> violates `NeverAdmittedToIneligibleHost`. Checking only OS or `PATH` presence lets a `gh` job start on a host whose `gh_auth` is expired.

## Seams with other models

- `specs/remote-activation/` owns local launch isolation and ensures passive `servers.exs` entries never auto-dial; automatic pool enrollment sits strictly behind explicit opt-in on isolated peer leases.
- `specs/compute-pool-handoff/` owns explicit `/leave` and `/join` session ownership handoff and worker-retained job result reconciliation.
- `specs/agent-turn/` owns durable per-turn tool admission and unknown-outcome reconciliation.
