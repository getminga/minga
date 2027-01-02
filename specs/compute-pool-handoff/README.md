# Compute pool planned `/leave` and `/join` handoff

When a laptop closes its lid (`/leave`), a Linux server reboots, or the laptop wakes back up and pulls a session back (`/join`), Minga must transfer session ownership without a consensus quorum, without split-brain, without losing committed continuation state, without losing or duplicating a remote job that finishes mid-handoff, and without invalidating the provider prompt cache across macOS and Linux.

This model specifies the session ownership and job reconciliation plane of [#5945](https://github.com/getminga/minga/issues/5945) under [#6811](https://github.com/getminga/minga/issues/6811). Both `/leave` (owner-initiated push `A -> B`) and `/join` (requester-initiated pull targeting the requester's observed owner `client.attached` at `client.seenEpoch`, including from an orphaned `"staged"` state after an aborted transfer) execute the exact same owner-driven 3-phase protocol (`StageHandoff -> RelinquishDurable -> CommitHandoff`) fenced by a strictly monotonic `owner_epoch` that never resets across round-trips (`laptop(1) -> devbox(2) -> laptop(3)`) and a per-epoch monotonic `stageSeq` on every stage/commit exchange. When a pull request can no longer proceed (stale observed owner or epoch, active handoff collision, epoch bound, dirty destination, or pre-relinquish source crash), the target returns an explicit `pull_refused` so `/join` always resolves cleanly instead of hanging. Every cross-host interaction with the worker (`dispatch`, `fence_req`, `fence_reply`, `result_msg`, `ack_result`) and waking client (`owner_announce`) travels asynchronously over the unordered network `net`.

## Bounds and checks

```sh
TLC_WORKERS=2 scripts/tlc --models compute-pool-handoff
```

- [Main](ComputePoolHandoff.cfg): 2 owners (`laptop`, `devbox`), full round-trip `MaxEpoch = 3`, pre- and post-relinquish crashes (including `commit_ack` loss), `stageSeq` fencing across job completion, `/join` from observed owner with explicit refusal, and async worker fencing and result reconciliation (2,397,707 distinct states, 84 s).
- [Dirty checkouts and parked turns](checks/dirty-and-parked-turns.cfg): full round-trip `MaxEpoch = 3` with uncommitted destination edits refusing `StageHandoff` (and returning `pull_refused` on `/join`), active local turns parking `/leave` and `/join` while advancing `sessionRev`, and pre-crash stale `stage_ack`/`stage_req` fencing (41,945 distinct states, 2 s).
- [Side-effect disconnect and progress](checks/side-effect-disconnect.cfg): `FairSpec` over `"side_effect"` across worker partition (covering both offline local completion and unadmitted dispatches marked `"unknown"` before handoff) and handoff (9,130 distinct states, 7 s). Proves proven-unadmitted `"unknown"` attempts reconcile under the new epoch while preserving `SideEffectAtMostOnce` and `RunningJobEventuallyConsumed`.
- [Pure check retry disconnect and progress](checks/check-retry-disconnect.cfg): `FairSpec` over `"check"` across worker disconnect, fresh-attempt retry, stale retained-attempt disposal, and handoff (47,634 distinct states, 27 s). Proves `ResultConsumedAtMostOnce` and `RunningJobEventuallyConsumed`.
- [Mixed-job disconnect safety](checks/mixed-jobs-disconnect.cfg): concurrent `"check"` and `"side_effect"` jobs sharing a worker across partition and handoff (2,687,397 distinct states, 91 s).
- [Three-host handoff](checks/three-host-handoff.cfg): 3 owners (`laptop`, `devbox`, `mini`) across `MaxEpoch = 3` with async worker fencing, result reconciliation, and stale observed-owner `/join` refusals (1,242,282 distinct states, 51 s).
- [Liveness (crashes, `/join`, and worker reconciliation)](checks/liveness.cfg): `FairSpec` over `laptop(1) -> devbox(2)` with pre- and post-relinquish crashes dropping `commit_req`/`commit_ack` and async worker jobs (24,787 distinct states, 16 s). Proves `HandoffEventuallySettles`, `PullEventuallyResolves`, `ClientEventuallyDiscoversActiveOwner`, and `RunningJobEventuallyConsumed`.
- [Liveness (parked turns, dirty refusal, and crashes)](checks/liveness-parked-turns.cfg): `FairSpec` over full `laptop(1) -> devbox(2) -> laptop(3)` round-trip with active local turns, dirty-checkout refusal, and crashes (41,945 distinct states, 16 s). Proves `HandoffEventuallySettles`, `PullEventuallyResolves`, and `ClientEventuallyDiscoversActiveOwner` without state regression.
- [Liveness (round-trip, `/join`, and async worker)](checks/liveness-roundtrip.cfg): `FairSpec` over full `laptop(1) -> devbox(2) -> laptop(3)` round-trip with async worker jobs (183,578 distinct states, 212 s). Proves `HandoffEventuallySettles`, `PullEventuallyResolves`, `ClientEventuallyDiscoversActiveOwner`, and `RunningJobEventuallyConsumed`.

Checked invariants and properties:

- `AtMostOneActiveOwner`: never more than one host in `"active"` or `"preparing"` at any instant.
- `SafeToRestartIsTruthful`: a source reports **Safe to restart** / **Safe to sleep** only after the destination has durably committed `"active"` at `epoch + 1`.
- `StaleOwnerCannotRun`: delayed dispatches carrying `epoch < worker.highestEpoch` are fenced out and never executed by the worker.
- `HandoffPreservesPrefix`: cross-OS `/leave` and `/join` handoffs preserve `prefix` via `ComputePrefix` (requiring host-path-neutral portable prefixes rather than host-specific OS paths like `/Users/...` versus `/home/...`).
- `CommittedStateNeverRegresses`: every active owner retains at least `maxCommittedRev` and every job in `committedJobs` as `"done"`, catching stale pre-crash checkpoint commits that would otherwise silently drop post-crash work.
- `DirtyCheckoutNeverClobbered`: a destination with uncommitted local edits refuses `StageHandoff` cleanly so the source retains ownership without losing edits.
- `ResultConsumedAtMostOnce`: every completed job result is committed into the session continuation at most once, even when `result_msg` is re-delivered across a handoff before `ack_result` reaches the worker.
- `SideEffectAtMostOnce`: a side-effecting job executes at most once across worker disconnect (`:outcome_unknown`), partitioned local completion, unadmitted-attempt reconciliation, and handoff.
- `ClientEpochNeverRegresses` and `ClientEventuallyDiscoversActiveOwner`: a waking client consuming out-of-order `owner_announce` messages never moves backward and eventually observes every published active owner epoch.
- `HandoffEventuallySettles`, `PullEventuallyResolves`, and `RunningJobEventuallyConsumed`: under fair delivery and commit retry after crash, every preparing or relinquished host settles out of source-handoff limbo, every `/join` pull resolves to either completed ownership transfer or explicit `pull_refused`, and every running or disconnected-unknown job is eventually consumed without permanent limbo.

## Design requirements uncovered during TLC and review verification

Six concrete protocol rules surfaced directly during TLC model checking and review and must be preserved in the implementation:

1. **Monotonic `stageSeq` on every stage/commit exchange:** After a source crashes before `RelinquishDurable`, recovers active at `epoch = 1`, completes new work (advancing `sessionRev` or committing a job result), and retries `/leave`, a delayed `stage_ack` or `stage_req` from the pre-crash attempt must not match the new attempt. Carrying a strictly monotonic per-epoch `stageSeq` on `stage_req`, `stage_ack`, and `commit_req` (checking `msg.stageSeq > stagedSeq` on destination re-stage, exact `outStageSeq` match on `SourceHandleStageAck`, and exact `stagedSeq` match on `DestHandleCommit`) prevents committing a stale checkpoint that drops post-crash state.
2. **Idempotent `DestHandleCommit` after `commit_ack` loss:** If `commit_ack` is lost after the destination already committed `"active"` (or handed off further to a higher epoch), the relinquished source retries `commit_req`. The destination must reply with `commit_ack` idempotently whenever `ownerRec[dst].epoch >= msg.nextEpoch` and its state is past `"staged"`, otherwise the source remains stuck in `"relinquished"` forever.
3. **Idempotent re-staging on destination:** If a source crashes before `RelinquishDurable` and retries `/leave` at the same `nextEpoch` with a strictly higher `stageSeq`, the destination must refresh its unactivated `"staged"` checkpoint and return `ok = TRUE` rather than rejecting `epoch == nextEpoch`.
4. **Async worker epoch fencing and reconciliation of proven-unadmitted `running` AND `unknown` attempts:** When a destination commits `nextEpoch`, it sends an asynchronous `fence_req` to the worker; the worker advances `highestEpoch`, fences out any delayed older-epoch dispatch, and returns a `fence_reply` carrying its local `admitted` attempt set. When the new owner processes `fence_reply`, any older-epoch attempt in `"running"` OR `"unknown"` (including a side-effecting job marked `"unknown"` during a disconnect before its dispatch reached the worker) that is absent from `msg.admitted[j]` is provably unadmitted and its old dispatch is fenced out, so the new owner can safely re-issue it at the new epoch without risking double execution.
5. **Explicit `pull_refused` for every `/join` request that cannot proceed:** Because `/join` targets the requester's observed owner (`client.attached`, `client.seenEpoch`), the target may have already transferred ownership, entered `"preparing"`, hit an active-handoff collision, rejected a dirty destination checkout, or restarted before relinquishing. Returning an explicit `pull_refused` (or monitor `:DOWN` refusal) in every non-committing path guarantees `/join` never hangs indefinitely.
6. **Higher-epoch `stage_req` supersedes a delayed `commit_ack`:** If a destination commits epoch 2 and initiates a return handoff (`stage_req` for epoch 3) before `commit_ack(2)` reaches the original source (still in `"relinquished"` at epoch 1), accepting `stage_req(3)` proves epoch 2 committed and cleanly moves that host out of `"relinquished"` limbo into `"staged"` at epoch 3.

## Bug controls (`bugs/*.cfg`)

Each control reintroduces one failure mode and must violate its named invariant or property:

1. `bugs/activate-before-relinquish.cfg` -> violates `AtMostOneActiveOwner`. Activating the destination during `StageHandoff` before the source durably relinquishes causes split-brain.
2. `bugs/pull-activates-without-owner.cfg` -> violates `AtMostOneActiveOwner`. A naive `/join` that activates locally without asking the active owner to run the 3-phase handoff causes split-brain.
3. `bugs/safe-to-restart-before-commit.cfg` -> violates `SafeToRestartIsTruthful`. Showing **Safe to restart** as soon as the source writes `:relinquished` lies before the destination commits `:active`.
4. `bugs/no-epoch-fence-stale-dispatch.cfg` -> violates `StaleOwnerCannotRun`. Without monotonic `worker.highestEpoch`, a delayed dispatch from an earlier owner executes after handoff.
5. `bugs/drop-unacked-result-on-handoff.cfg` -> violates `RunningJobEventuallyConsumed`. Dropping worker-retained results when handling `fence_req` strands the new owner waiting on a job that already ran.
6. `bugs/retry-unknown-side-effect.cfg` -> violates `SideEffectAtMostOnce`. Automatically retrying an `:outcome_unknown` side-effecting job without worker proof risks double execution.
7. `bugs/host-path-in-prefix-on-handoff.cfg` -> violates `HandoffPreservesPrefix`. Recomputing a host-specific OS path in the system prompt across macOS and Linux handoff mutates the prefix and busts provider prompt caches.
8. `bugs/stale-stage-ack-drops-state.cfg` -> violates `CommittedStateNeverRegresses`. Without monotonic `stageSeq`, a delayed pre-crash `stage_ack` causes the source to relinquish and commit an older staged checkpoint, dropping post-crash work.
9. `bugs/non-idempotent-commit-sticks-source.cfg` -> violates `HandoffEventuallySettles`. Dropping retried `commit_req` messages after the destination already committed strands the relinquished source permanently when `commit_ack` is lost.
10. `bugs/unknown-unadmitted-job-strands-after-handoff.cfg` -> violates `RunningJobEventuallyConsumed`. Restricting `OwnerReconcileFenceReply` to `"running"` only strands a side-effecting job marked `"unknown"` across disconnect and handoff even after `fence_reply` proves it was never admitted.
11. `bugs/silent-drop-pull-hangs-join.cfg` -> violates `PullEventuallyResolves`. Silently dropping an unacceptable `pull_req` instead of sending `pull_refused` hangs `/join` permanently.

## Seams with other models

- `specs/compute-pool-routing/` owns dynamic worker joins, leaves, lane/RAM admission, single-flight warmup, and prefix non-interference during routine pool churn.
- `specs/remote-activation/` owns local launch isolation and explicit peer connection consent.
- `specs/agent-turn/` owns durable per-turn tool checkpoints and unknown-outcome reconciliation within a session.
