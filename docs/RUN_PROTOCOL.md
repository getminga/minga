# Native run helper protocol, version 1

`minga-run` starts one local shell command with terminal output and no keyboard input, as specified by [ADR-0010](adr/0010-runs.md). It is the native prerequisite for the future `Minga.Run.Transport` and Worker. No editor or agent command uses it yet. This protocol is private to the helper and does not use the frontend protocol schema or its revision number.

## Start and environment

Start the executable with `--protocol=1`, the absolute working directory, the complete shell command, and zero or more explicit `NAME=VALUE` arguments. The helper invokes `/bin/sh -c` with the supplied working directory and an environment built from those arguments, not its inherited environment. It overrides the fixed values from Spike A (#4386): `TERM=xterm-256color`, `PAGER`, `GIT_PAGER`, `MANPAGER` and `GH_PAGER` set to `cat`, `BUILDKIT_PROGRESS=plain`, and `CARGO_TERM_PROGRESS_WHEN=never`. Duplicate non-fixed environment names and malformed entries are setup failures. The helper drops the built-in provider key variables, `ANTHROPIC_*`, and Minga's gateway, cookie and launch nonce variables even if explicitly supplied. The helper does not inspect the editor's credentials or login profile.

The future Transport must launch `minga-run` itself with a credential-free environment, explicitly removing Minga's credential variables from the Port's inherited environment as well as excluding them from the command arguments. This includes credentials for contributed routes, whose variable names are arbitrary. Filtering only the child's `execve` environment is not sufficient: the helper and its forked guard would still hold inherited credentials. No current routing uses this helper.

The PTY is fixed at 120 columns by 50 rows. Stdout and stderr share the read-write slave, without echo or output postprocessing; stdin is `/dev/null`. The guard is the session leader and foreground process group of the controlling terminal. The command has its own background group, so a terminal read or settings change stops it with `SIGTTIN` or `SIGTTOU`. The guard observes these signals on the direct child, even when a descendant caused them. No command bytes or output are logged. The helper never writes input to the PTY.

## Frames

Each message starts with a four-byte unsigned big-endian payload length, excluding the length itself. This is compatible with Erlang Port `{:packet, 4}`. All integers are unsigned big-endian. The first payload byte is the tag. Valid control payloads have exactly one byte.

| Direction | Tag | Remaining payload | Meaning |
|---|---:|---|---|
| Helper → owner | `1` | `version:u16`, `pgid:u32` | Ready. The guard has created the actual command group; the helper releases the command only after writing this frame. |
| Owner → helper | `5` | None | Demand one output chunk or final settlement. |
| Helper → owner | `2` | 1 to 65,536 bytes | Exact terminal bytes in order, in response to one demand. |
| Owner → helper | `6` | None | Stop. No further demands are accepted. |
| Helper → owner | `3` | `result:u8`, `detail:u32` | Final settlement. |

Result values: `0` = exited (shell exit status); `1` = signalled (native signal number); `2` = needs keyboard input (native `SIGTTIN` or `SIGTTOU` number); `3` = stopped (detail zero); `4` = setup failed (detail zero); `5` = other job-control stop (native signal number); `6` = cleanup failed (detail zero). A setup failure can arrive before Ready, or after Ready if the command cannot be prepared or exec fails. Command exit status 127 or 200 is still an ordinary command exit, not a helper sentinel.

Send one demand only after receiving Ready and wait for its response before requesting another. The helper has one response buffer of at most 65,541 bytes including framing; there is no output prefetch. When the command finishes, the guard cleans up its group even if demand is withheld. Keep requesting until the final settlement, so all buffered terminal bytes are delivered first. A Stop or control EOF ends the run without waiting for another demand; any already-framed data and at most one outstanding demand may be delivered before settlement, and unrequested terminal bytes are discarded. If stdout is closed or cannot accept the remaining frame after control EOF or malformed control, the helper abandons the response and still cleans up. Malformed control frames or a second outstanding demand end the operation with nonzero helper exit status after cleanup.

## Process ownership and failures

The guard escalates `SIGINT`, `SIGTERM`, and `SIGKILL` to the exact group, with 200 ms grace periods between signals on a stop request and 50 ms on ordinary exit cleanup. A job-control stop is a typed failure, so the guard kills the stopped group immediately rather than resuming the command. It retains the direct child's waitable PID until the final group signal, then reaps it. On Linux, it is a child subreaper and also kills and reaps adopted descendants, including those that changed groups, using only its own direct children. On Darwin, descendants that change process group or session are outside the stop guarantee; the helper cannot reap a non-child, and the OS reaps orphaned group members. Neither platform can promise termination of an unkillable process blocked in the kernel. The job-control input detection has the same detached-descendant limit as Spike A.

Darwin may return `EPERM` for a group containing only an unreaped, exited leader. The guard accepts that error only after confirming the leader is dead but still waitable and a bounded, group-specific kernel membership snapshot contains exactly that leader. If another member is present (even an unverified zombie), or the query fails, cleanup fails closed rather than treating a possible permission failure as success.

The guard's control pipe has only the helper as writer. A helper crash or control EOF requests cleanup independently of output demand; the guard does not depend on the protocol output pipe. An abnormal helper exit without settlement is not a command exit. The future Worker must retain the reported group identity and prove its own direct cleanup rule as required by ADR-0010; this helper slice does not implement that Worker. A typed cleanup failure is an abnormal helper result, not a successful stop.

## Build and release inventory

The pinned Zig 0.17.1 build installs `zig/zig-out/bin/minga-run` alongside `minga-parser`. `mix native.build.support` and `mix native.build.tui` copy it to `priv/minga-run` and ad-hoc sign it on macOS. Both the Linux release and the macOS embedded release package the executable as `lib/minga-<version>/priv/minga-run` (relative to the release root; on Mac the root is `Minga.app/Contents/Resources/release`). The release checker requires the executable and checks its target OS and architecture when the selected source contains `zig/src/run_main.zig`, so older source releases remain compatible.

For a focused native check, run `cd zig && zig build run-install -Doptimize=ReleaseSafe` from a checkout with the pinned toolchain; use `-Dcpu=baseline` on Linux, matching the support build. On macOS use the native architecture with `-Dtarget=aarch64-macos.15.0` or `-Dtarget=x86_64-macos.15.0`, then `codesign --force --sign - --identifier minga-run zig-out/bin/minga-run`. From the repository root run `python3 test/zig/run_protocol_test.py zig/zig-out/bin/minga-run`. The serial tests use disposable local processes with finite lifetimes and temporary private directories. A Linux build or a cross-build is not evidence of Darwin job-control behavior.
