# Can a silent server block a local save?

Run this from the repository root with Java 11 or newer:

```sh
scripts/tlc remote-activation --config specs/remote-activation/bugs/block-after-dial.cfg
```

Expect a nonzero exit and `LocalProgress`. Find the request in `discovering`. The dial succeeded, but the next operation never has to reply. Both local documents still match. The failure is that the standalone editor can save and the integrated editor cannot. This is why [RemoteActivation.tla](RemoteActivation.tla) checks `ENABLED LocalStep(c)` as well as `SameOutcome` after every step.

## What the checks cover

The main model compares boot, passive restore, up to two edits, saves of dirty revisions and a clean quit. `solo` sees only local commands. The editor can perform them throughout lookup, distribution startup, dialing, discovery, attachment and cleanup. An explicit lookup can list registered hosts without granting a connection. Safe mode forbids even that read. A manager restart invalidates its requests, not the safe-mode policy.

There are two host names and two canonical peers. A may change from `alpha` to B's `beta`. The two saved sessions belong to the original A. A fresh choice of destination can authorize the new endpoint, but a restored conversation cannot follow the name there. A host-only grant selects neither conversation. After A connects, ordinary RPC and sends to stale process identifiers can try to acquire B. Neither may do so implicitly.

The two request IDs are unique across one manager restart and may both target A. The request records hold the grant and the actual peer. `physical` covers dialing through lease retirement, including the time after cancel, disconnect, timeout, alias replacement, restart or quit but before `Cleanup`. Queued dial and session replies may arrive in either order across attempts. To see why cleanup needs the attempt ID, replay `bugs/retire-new.cfg`: an old reply removes the replacement's physical ownership by peer alone.

Only local actions have weak fairness in `FairSpec`: scheduling boot and restore, failing a stuck lookup, expiring each outstanding request and reclaiming each retired physical owner. These are separate assumptions. A timeout settles the request but does not close a socket. No peer action, user command or successful result is fair. Idle and finished editors may stutter, so the configurations disable deadlock detection and check explicit progress obligations instead.

The additional configurations check separate bounds, not the cross product of all three state spaces:

| Configuration | Distinct states | What TLC explored |
| --- | ---: | --- |
| `RemoteActivation.cfg` | 218,566 | All bounded local and activation orders, including silence before and after dialing. |
| `checks/success.cfg` | 17 | A scheduled path through those same actions: deadline on A, physical cleanup, retry A, successful dial and attachment of session `one`. Only this witness schedules replies. It must reach the final connection, so disabling successful work fails the check. |
| `checks/capacity.cfg` | 148 | One slot represents a full budget for each authorized peer and local effects. A stalled peer cannot disable the other lanes or the local editor's actions. |
| `checks/save.cfg` | 112 | A remote write of revision A, edit B, acknowledgment of A, failure, cancellation or lost reply. Inventory can run during a write. Choosing Save may wait, but `CancelAvailable` checks that Cancel stays enabled until the write resolves. Only explicit discard can close with an unacknowledged revision. |

## Verification

```sh
TLC_WORKERS=3 TLC_JOBS=3 scripts/tlc --models remote-activation macos-core-lifecycle
python3 scripts/check_spec_code_paths.py --base origin/main
```

The unabridged run passed both main configurations and all four slices. The 31 remote controls, nine native controls and four [native findings](../macos-core-lifecycle/README.md) each violated their exact `\* expect:` rule. For temporal counterexamples TLC reports no name, so each such configuration lists only its expected property. The separation check reported `No pull request changes a spec and the code it checks.` At the model baseline, #6471 owns Swift enforcement. Separation checks file paths, not model behavior.

The remote `bugs/` configurations deliberately switch on bad rules. They cover launch and input gates, implicit networking, unsafe reads, mistaken grants, stale publication and teardown, missing deadlines and cleanup, shared capacity, dirty tracking, replay and quit. They do not claim that each mutation is a product bug. The action table maps the target to the source boundaries, including the existing eager launch and service paths in #6467 and the discovery wait in #6470.

The exploratory 123,882-state count used different bounds. This run includes explicit lookup accounting, rejected implicit sends and delayed replies, and checks admission and revision safety separately. These counts are observations, not assertions. The model does not execute OTP dialing, measure real scheduler capacity or elapsed time, or compare file bytes. #6467 and #6470 need runtime evidence for those claims.
