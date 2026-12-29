# When a local core stops

If retiring a broken socket makes the child exit with status zero, the app must leave the recovery choice on screen. To see the opposite happen, run this from the repository root with Java 11 or newer:

```sh
scripts/tlc macos-core-lifecycle --config specs/macos-core-lifecycle/findings/clean-exit.cfg
```

This command deliberately exits nonzero. Follow `core.phase`, `live` and `quit.phase`. After `TimerFires` presents recovery, the child is still alive. `CleanExit` removes the child and closes the app even though `quit.phase` is `none`.

## Four findings at `656f3ca9b`

These configurations reproduce rules in the source at that revision, not observations from running a native app. Replace the filename in the command above to replay any row. Equivalent traces may include other events. The action table in [MacOSCoreLifecycle.tla](MacOSCoreLifecycle.tla) maps them to their owners.

| `findings/` configuration | Decisive ordering | What breaks |
| --- | --- | --- |
| `writer-timer.cfg` | Install, WriterFailed, UnexpectedBytes, TimerFires | `scheduleDeadline` keeps the first closure and its message. `SpecificReason` sees `timer = writer` win over `best = protocol`. |
| `fast-exit.cfg` | Install, UnexpectedBytes, CleanExit before the timer | `coreDidExit` calls `failStartup` with a generic exit. `SpecificReason` sees the protocol evidence disappear from the displayed reason. |
| `clean-exit.cfg` | Install, FrameCommitted, WriterFailed, TimerFires, CleanExit | The stopped lifecycle declines the exit. `terminationOutcome` routes zero to `onNormalExit`. `QuitAuthority` fails. |
| `unbounded-stop.cfg` | Install, FrameCommitted, transport failure, TimerFires, Restart, then stuttering | `restartTransportAfterFailure` requests termination but has no stop deadline. A child that never exits leaves `RestartSettles` false indefinitely. |

The nine `bugs/` controls deliberately break rules in the target design. They start a replacement early, trust installation alone, accept an old frame, writer failure or output, honor a queued reset probe after retirement of the **same** generation, skip draining a pending cancellation, or falsely approve a quit. They are not additional claims about production.

`QuitAuthority` checks the transition into termination. `forge-approval.cfg` routes a clean exit after retirement through `Approve` without a prior handshake. `approve-live.cfg` does have a pending handshake but treats a transport timeout as evidence of process exit. Neither an approval label nor a quit request alone suffices.

## Boundary and evidence

A generation pairs one bundled child with one transport. `live` tracks actual children, not socket handles. Installing the replacement leaves the prior frame number in place until a matching commit. A healthy reset stays within the generation and waits for a keyframe. [Frame protocol](../frame-protocol/) owns packet ordering and publication. An acknowledgement grants no authority to quit or restart. An Editor restart inside a surviving VM (#5177) is outside this boundary.

One delayed callback can outlive retirement or cross two launches. A transcript is a set of source attempts, not bytes. Output for the current startup may arrive after process exit, but `Launch` clears the set. Safe retry is a launch choice, not a separate transport protocol.

`RequestQuit` represents a delivered, correlated request. While Rust is awaiting the answer, process exit with the reader open enters `drain`; a queued final response precedes EOF and the deadline. Cancellation includes save failure. In the deciding and proceeding phases, the model takes the Rust host's approval on actual process exit. A recovery timeout without that exit cancels the outstanding request. `NormalQuit` represents a deliberate editor shutdown, not an inference from status zero. `QuitNow` is the explicit native choice during startup, a prompt, a stop or a delayed launch. These are boundary outcomes, not another implementation of Rust request IDs, AppKit modal loops or the quit prompt.

Weak fairness covers local deadline delivery, the stop deadline, scheduled launch and draining an already queued answer. There is no fairness for child exit, a successful frame, a response from the core or a user decision. `CHECK_DEADLOCK FALSE` permits terminal states and idle prompts. Progress properties check waits where the app owes an outcome.

Run `scripts/tlc --models remote-activation macos-core-lifecycle` without `--quick` for the complete gate. TLC reached 15,930 distinct states with two generations and 45,696 with three (`checks/repeated.cfg`). Both passed. All nine controls and four findings violated exactly their `expect` lines. The exploratory 5,152-state model did not have these bounds and callback, transcript and quit races. Counts describe this run, not a threshold. See the [companion verification notes](../remote-activation/README.md) for the separation check. Actual process termination, clock bounds and presentation still need the native checks in #6468 and #6469.
