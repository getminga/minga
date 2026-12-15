# Protocol models

Some of Minga's protocols only break under one particular order of messages, crashes and restarts, which unit tests and driver runs rarely hit. For those protocols we keep a bounded TLA+ model under `specs/`. The TLC model checker explores every order of events within the model's bounds and, when a rule can be broken, prints the exact sequence of steps that breaks it.

A model checks the design, not the code. That is why each model maps every one of its actions to the BEAM, Swift and Rust functions that perform it, in a comment table at the top of the `.tla` file, so a reader can hold the two side by side.

## When to update a model

A change to one of these protocols updates its model in a pull request of its own, written by a different agent than the one changing the code, because the required CI check "Spec and code stay apart" (`scripts/check_spec_code_paths.py`) fails a pull request that changes a model and an Elixir or Rust file its `sources.txt` lists. Land the model change first; the code change follows in its own pull request and is checked against the merged model. See the spec rule in `rust/AGENTS.md`. Each model lists the source files it describes in its `sources.txt`, and CI selects the model whenever one of them changes. A model whose own files have not changed reuses main's existing proof (see below), so CI does not tell you the model is out of date; keeping it true is the author's job. A pull request that changes a listed file must leave the model true: either the change keeps the protocol as the model describes it, or the model is updated first in its own pull request.

| Protocol | Model | Contract |
| --- | --- | --- |
| Frame transactions, acknowledgements, rejections, keyframe recovery and frontend output back-pressure | `specs/frame-protocol/` | `docs/PROTOCOL.md`, "Frame Transactions" |
| Live agent edits: the buffer call, parked requests, stop, keep and reject, and the checkpoint record | `specs/live-edits/` | `docs/adr/0012-live-edits.md`, decisions 4 to 8 and 12 |
| Agent turn admission, interruption, tool checkpoint reconciliation, compaction, branching and persistence | `specs/agent-turn/` | `MingaAgent.Session.Continuation`, boundary validation and recovery (#5236) |
| Parser worker lifecycle, incremental edits, sequence barriers, budget isolation, crash/restart replay and buffer eviction | `specs/parser-lifecycle/` | `Minga.Parser.Worker`, `docs/PROTOCOL.md` |
| Modal editor FSM, per-mode keymap precedence, leader walk, modal overlays, pending quit and focus-owner priority | `specs/modal-fsm/` | `docs/KEYMAP-SCOPES.md`, `Minga.Mode`, `MingaEditor.VimState`, `MingaEditor.State.ModalOverlay`, `MingaEditor.FocusOwner` |

"Changes the protocol" means it changes what a message carries, when a party sends or accepts one, what state a crash or restart resets, or a check that decides whether a status is current. A refactor that keeps all of that the same leaves the model alone. If the code and the model disagree, one of them is wrong, so find out which before you merge.

When you change the model, keep the action table at the top of the `.tla` file pointing at the code that performs each action.

## How to run a model

`scripts/tlc` needs only Java 11 or newer. It downloads a pinned `tla2tools.jar` once into `${XDG_CACHE_HOME:-$HOME/.cache}/minga/tla/`, checks its SHA-256, and keeps TLC's working files in a temporary directory.

```bash
scripts/tlc frame-protocol            # the main config and every checks/*.cfg, each of which must pass
scripts/tlc frame-protocol --bugs     # every reintroduced historical bug, each of which must fail as its expect line says
scripts/tlc frame-protocol --findings # every known problem in today's design, the same way
scripts/tlc frame-protocol --config specs/frame-protocol/variants/<name>.cfg  # a design still in review
scripts/tlc --all                     # both, for every model under specs/
scripts/tlc --models frame-protocol   # both, for the named models
```

`TLC_WORKERS` sets the worker count (the default is one per core) and `TLC_JAVA_OPTS` passes JVM options.

CI runs the "TLA+ models" job on Linux. It checks a model when anything in its `specs/<protocol>/` directory changes or when a file its `sources.txt` lists changes (`scripts/tlc --models <affected>`), and every model when `scripts/tlc` or the workflow changes and every night (`scripts/tlc --all`). The job also fails if a `sources.txt` pattern no longer matches any tracked file, so a rename cannot quietly stop a model from running. The job needs no macOS runner. Each must-pass config, the main `<Name>.cfg` and every `checks/*.cfg`, must finish in under 5 minutes on a Linux runner. If a change makes one too slow, split it into `checks/` slices that together cover the same runs, or say which part of the protocol drives the size, rather than cutting the bounds until it passes.

A selected model is not checked again when main's CI has already proved it on the same input. TLC's result depends only on the model's tracked files under `specs/<protocol>/`, on `scripts/tlc` (which pins the TLA+ version and the jar's checksum), on `scripts/tla_results.py` and the `tla-models` job that run it, and on the Java major version, so `scripts/tla_results.py` hashes those into a fingerprint. When the job succeeds on `main` (a push or the nightly), it saves a record per model in the Actions cache: the fingerprint, the Java version, the commit, the run that proved it and every PASS line. A record is written only when the log has exactly one PASS line for each of the model's configs. Pull requests never write records. A later run reuses a record only after checking it: the GitHub API must show that the named run is a `ci.yml` push or nightly run of this repository for the named commit, that the commit is on `main`, and that the run's "TLA+ models" job succeeded, and the model's fingerprint at that commit, computed from git, must equal the fingerprint now. So a stale or forged cache entry can only claim something true. The job log names each reused model and links the run that proved it, and anything that fails a check means the model runs. The nightly run ignores recorded results and checks every model.

## The layout every model follows

- Each model lives in `specs/<protocol>/`, where `<protocol>` is a lowercase, hyphenated name. The main module is `<Name>.tla`, and `<Name>.cfg` next to it describes today's design and must pass.
- `specs/<protocol>/sources.txt` lists the source files the model describes, one glob per line, relative to the repository root, with `#` comments. The globs follow Python's `fnmatch`, where `*` also matches `/`, so `dir/**` covers everything below `dir`. Keep it in step with the action table in the `.tla` file: every file the table names belongs in the list.
- `checks/` holds more configs that must pass, for a model too big to check in one config within the time limit. Each `specs/<protocol>/checks/<slice>.cfg` checks one slice of the bounds (for example crashes without review commands), and `scripts/tlc <protocol>` runs every one after the main config. Say in each config's comment which slice it covers and why the slices together cover every run, and keep each under the same 5-minute budget as the main config.
- `bugs/` holds reintroduced historical bugs, one `specs/<protocol>/bugs/<bug-name>.cfg` each, usually named after its issue (`3274-renderer-restart-reuses-generation.cfg`). It sets the constants that switch the bug back on in the model.
- `findings/` holds known problems in today's design that the model found and the owner has not fixed yet, one `specs/<protocol>/findings/<name>.cfg` each. They are expected to fail until the problem is fixed. A design question the model raised about code that is not built yet is a `findings/<name>.md` instead: it states the question, what the model shows, and the decision once a review has made one. `scripts/tlc` runs only the `.cfg` files.
- Every config in `bugs/` and `findings/` carries a line `\* expect: <InvariantOrPropertyName>`, naming the one invariant or property it must violate. `scripts/tlc` runs both folders (`--bugs`, `--findings`, and as part of `--models` and `--all`) and fails a config that has no expect line, passes, or fails for any other reason, such as a different property, a parse error or a configuration error. So a bug config cannot quietly start failing for the wrong reason. TLC does not name the temporal property it violated (for example `Progress`), so a config that expects one must list only that property under `PROPERTIES`.
- A finding that starts passing fails CI with a message that the problem looks fixed. When that happens, move its rule into the main config (switch the fixed behavior on there) and delete the finding.
- `variants/` holds configs for a design that is still in review, such as an open pull request's rule. CI does not run them; `scripts/tlc <protocol> --config <file>` does.
- PlusCal is fine. Commit the translated TLA+ alongside the algorithm. `scripts/tlc` runs the PlusCal translator on a temporary copy and fails if the committed translation is stale.

## How to read a counterexample

When a property fails, TLC prints `Error: Invariant <name> is violated` (or `Action property`, or `Temporal properties were violated`) followed by the behavior that breaks it, one numbered state at a time. Each state after the first names the action that produced it, such as `<RendererReceive line 361, col 5 ...>`, and lists every variable.

Most of a state does not change from one step to the next, so read the trace as a diff: for each step, note the action and the few variables that changed. The action names match the table at the top of the model, which tells you which function in the code takes that step.

A liveness failure (`Progress`, for example) ends with `Back to state N` or `Stuttering`. That means the behavior loops from state N forever, or stops, without ever reaching the promised condition. Look at what the loop keeps doing: a recovery that restarts itself, or a process waiting for a message that cannot arrive.

Then check the trace against the code. Either the code really can do this, which is a bug to report to the protocol's owner, or the model allows something the code cannot do, which is a modelling mistake to fix in the model. Record which it was in the pull request.

## The frame protocol model

`specs/frame-protocol/FrameProtocol.tla` models the first-principles contract of the frame transaction protocol across BEAM (`Renderer.Server`, `Renderer.State`, `Frontend.Manager`, `OutputPressure`) and both live native frontends (`"macos"` Swift/Metal and `"rust"` GTK4), with zero frontend exemptions. Its bounds are three material intents across two windows (`Window2Intents = {1, 2}`, shape change at intent 3) plus crashes, connected-mode restarts, full pipes, decode failures, missing window references, resource-policy rejections, one-shot local adaptations, spurious timeouts and manual retries. `FrameProtocol.cfg` checks both `"macos"` and `"rust"` together, and six per-frontend slice configs under `checks/` keep every CI check comfortably under 180 seconds on macOS (4 to 14 seconds on Linux with `TLC_WORKERS=4`):

- `FrameProtocol.cfg`: one fault and one spurious timeout across both `"macos"` and `"rust"` (`34,657` distinct states; `4 s` on Linux `TLC_WORKERS=4`, `86 s` on macOS).
- `checks/adapted-retry-macos.cfg` and `checks/adapted-retry-rust.cfg`: two faults and one producer-local adaptation record (`62,256` distinct states in `9 s` Linux / `176 s` macOS for macOS slice; `55,276` distinct states in `14 s` Linux / `81 s` macOS for Rust slice).
- `checks/adapted-spurious-macos.cfg` and `checks/adapted-spurious-rust.cfg`: one producer-local adaptation record, one spurious timeout and up to two faults on one material intent so a spurious timeout hitting an already-adapted frame followed by a second `resource_policy` fault is explored cleanly (`34,204` distinct states in `9 s` Linux / `80 s` macOS for macOS slice; `30,180` distinct states in `8 s` Linux / `75 s` macOS for Rust slice).
- `checks/multi-fault-macos.cfg` and `checks/multi-fault-rust.cfg`: two concurrent or sequential faults (`25,050` distinct states in `6 s` Linux / `71 s` macOS for macOS slice; `21,459` distinct states in `7 s` Linux / `36 s` macOS for Rust slice).

It checks:

- `BaseIsApplied` and `NoWrongBase`: the BEAM builds deltas only on a frame the frontend actually committed on the active connection with matching intent identity, without any ghost wire intent field.
- `IdentityMovesForward` and `MonotonicCommitSeq`: both admitted (`ManagerWrite`) and committed (`ClientApply`) frame identities advance monotonically per connection (`generation` non-decreasing, `frame_seq` strictly increasing) across both macOS and Rust.
- `OnlyMatchingAppliedAdvances`, `StaleStatusIsInert` and `RecoveryClearsOnKeyframeAck`: only a matching `frame_applied` advances `rBase` or clears recovery on an awaiting keyframe; stale or mismatched statuses never mutate renderer state, and unsolicited `request_keyframe` never reopens a terminally failed intent.
- `AppliedMeansPublished`, `PublishIsWholeOrNothing` and `KeyframeAppliesFromEmpty`: a `frame_applied` after the latest `ready` exists only for a frame already committed on that connection; rejections and `window_ref_miss` leave every committed field untouched; healthy keyframes apply regardless of prior committed state.
- `ReaderWaitsForAdmission` and `SlotKeepsNewest`: the frontend reader owns the admission slot (`"free" -> "reader" -> "slot" -> "main"`) before decoding so at most one decoded frame exists ahead of publish, and admitted frames on a live connection are never silently lost.
- `SlowReaderKeepsConnection`: under `SlowReaderIsBackPressure = TRUE`, retained controls waiting on an unwritable pipe stay pure back-pressure and never tear down the transport (current `output_pressure.ex` still has a 10s `:transport_failure` timer gap recorded against `bugs/4666-slow-reader-ends-connection.cfg`).
- `DeltaRefMissIsTargeted`: both halves of scoped recovery hold cleanly: a missing window reference on a delta emits `window_ref_miss` without entering global resync, and the BEAM responds with same-generation targeted replacement while the window remains active (or falls back to a keyframe if retired), whereas a keyframe ref miss emits `frame_rejected`.
- `ResourcePolicyIsTerminal`, `AdaptedEvidenceValid`, `AdaptedRetryBounded` and `TerminalFailureStopsUnchangedRetry`: `resource_policy` rejections default to `terminal` or explicit `adapted` disposition and never `retryable`; one-shot local adaptation evidence (`rAdapt`) authorizes at most one fresh-generation adapted keyframe with distinct payload variant; a `"terminal"` disposition or a repeated `resource_policy` rejection on an adapted retry cancels credit and halts unchanged retries while clearing frontend resync state.
- `NoRecoveryLoop` and `Progress`: connected-mode macOS `Manager` restarts re-handshake via `ResetProbe` and epoch-tagged `Ready` (`ConnectedRehandshake = TRUE`), recovery always clears or reaches a terminal halt, and once intents and faults stop, the frontend settles on the latest intent.

Each of the 17 configs under `specs/frame-protocol/bugs/` reintroduces a historical defect or current-code divergence (`bugs/macos-manager-restart-stalls.cfg`, `bugs/rust-task-review-miss-sends-rejected.cfg`, `bugs/ref-miss-forces-full-keyframe.cfg`, `bugs/rust-resource-policy-retryable.cfg`, `bugs/terminal-rejection-retried.cfg`, `bugs/non-increasing-seq-accepted.cfg` and the #3274, #3278, #3886, #4666 and `bugs/rust-*` defects) and must violate its expected invariant or property. `findings/*.md` records the two settled design decisions for the Rust client; `findings/` holds zero `.cfg` exemptions. `sources.txt` tracks the BEAM, Swift and Rust files implementing these steps.

## The agent turn model

`specs/agent-turn/AgentTurn.tla` models the distinction between a user entry's display transcript ID and the provider request's message count, including Continue reusing an earlier user entry. It checks strictly increasing boundary transcript IDs, positive counts and revisions, branch boundary validation against both the branch's own monotonic bounds and the continuation revision `c.rev`, and no orphan checkpoints (`(c.cpN > 0) => (c.req > 0)` in `Valid(c)` for both live and saved state). Its invariants and properties verify in-memory, save-candidate and saved validity (`ContinuationValid`, `SaveCandidatesValid`, `SavedContinuationValid`), that reconciled and restored boundary IDs always exceed every active and branch boundary ID (`BoundaryIdsFresh`), that interrupting, reconciling, restoring or branching preserves earlier boundaries across `Stop`, `ProviderAbort`, `Reconcile`, `Restore` and `BranchAt` (`PreservedReusedBoundary`), that every unsettled state has an enabled progress or recovery step (`CanUnblock`), and that every turn eventually reaches a settled idle or durably saved stopped state (`Progress`).

`Stop` is always enabled on any active turn, including the final bounded request. `Progress` assumes weak fairness only of system and recovery steps (`Advance` and `Recover`, including provider replies, `ProviderAbort` on effect failures, tool progress, question answers, reconciliation, durable saves and explicit error reload recovery from `"blocked"` or `"effectFailed"` without spending the voluntary reload budget); user `Send`, `Continue` and `Stop` remain unconstrained user choices rather than fairness assumptions. User Continue is enabled only after Stop; a successful overflow retry (`OverflowRetry`, enabled whenever `live.n > 0 \/ live.cpN > 0` to cover first-turn tool-round overflows) consumes one maintenance operation and one request admission after a provider error, not after an ordinary completion or failed save. `BranchAt` is unconstrained by prior branch snapshots, so `BranchAt -> SwitchBranch -> BranchAt` is explored directly.

Three must-pass configs check the model within CI bounds:

- `AgentTurn.cfg`: three request admissions, two maintenance operations, one voluntary reload, one transient failure and single-call checkpoints (`442,277` distinct states, `136 s`).
- `checks/branch-compaction.cfg`: sequences of three maintenance operations (compact, branch and repeated switch/branch) across two admissions (`61,843` distinct states, `25 s`).
- `checks/multi-call-checkpoint.cfg`: up to three calls per tool group (`MaxCalls = 3`) across two admissions, exhaustively reaching mixed completed, admitted and pending call states during `Stop`, `Reconcile`, `FailSave`, `Reload` and `Restore` (`88,792` distinct states, `40 s`).

The two configs under `bugs/` reintroduce the #5236 regressions and must fail:

- Reused turn ID: `Send → ProviderResponse → Save → Continue → Stop` was an over-approximation. `Session.continue_target/1` requires `:stopped`, and automatic Continue through `dispatch_overflow_retry/1` requires a reported overflow followed by successful compaction. The historical bug has a reachable witness instead: `Send → ToolGroup → Stop → Reconcile → Continue → ToolGroup → EffectStart → QuestionPending → Stop`. The first reconciliation creates a boundary later than the user entry; the new request refers to that same user entry, and its interruption used to append the earlier ID. The bug config constrains the second Stop to a waiting question; the must-pass configs do not.
- Empty replacement: `Send → ProviderResponse → Save → Compact` with zero replacement messages violates `SaveCandidatesValid` under the historical rule. This is reachable at the `Continuation.replace_messages/2` API (see the empty native window regression in `session/prefix_test.exs`), not through successful `Compaction.install/4`, which always inserts a summary message. The model deliberately checks this boundary contract as well as the session protocol.

An effect admission or tool storage failure records `entry.failure` in `Session` and stops model execution in the provider loop (`lib/minga_agent/providers/native.ex` emits `"Tool state could not be saved. Model execution stopped. Reload this saved conversation to recover safely."`), leaving `phase` in `"effectFailed"` until `ProviderAbort`, `Stop`, or explicit `Reload` moves it to recovery. Both `ProviderAbort` and `Stop` skip reconciliation, retain the checkpoint with its owning request, and reject `Send` with `:effect_reconciliation_required` until reload. The model pairs with `specs/agent-session-lifecycle/` (`AgentSessionLifecycle.tla`), which covers Session resource ownership, timer/lease conservation, connection `op_ref` fencing, dispatch assessment and job/child ledgers.
