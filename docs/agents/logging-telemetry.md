# Logging, Telemetry, and Benchmarks

How to surface runtime information, instrument performance, and keep benchmark output out of the tree.

## Logging and the `*Messages*` Buffer

Minga has a `*Messages*` buffer (viewable via `SPC b m`) that acts as the editor's runtime log, similar to Emacs's `*Messages*`. Use it liberally to surface information that helps users understand what the editor is doing and to aid debugging when things go wrong.

**When to log to `*Messages*`:**
- State transitions the user should know about: file opened, file saved, LSP server connected/disconnected, agent session started, config reloaded.
- Errors and warnings that don't warrant a hard failure: clipboard write failed, formatter returned non-zero, file watcher couldn't watch a path.
- Diagnostic context: which LSP server was chosen for a buffer, why a filetype was detected a certain way, what config file was loaded.
- Performance-relevant events during development: parse times, highlight setup duration, port restart recovery.

**How to log (Elixir side):**

Use subsystem-aware `Minga.Log` instead of direct `Logger` calls: `NoDirectLoggerCheck` (EX9003).

Current subsystems: `:render`, `:lsp`, `:agent`, `:editor`, `:config`, `:port`, `:distribution`, `:ext`. To add one, follow `docs/recipes/new-log-subsystem.md`.

**Two-tier logging model:** These are two distinct tiers of the same pipeline, not competing mechanisms.

- **`Minga.API.message(text)`** and **`Minga.Log.message(level, subsystem, text)`** are the unconditional tier. Use them for user-visible lifecycle events that should always appear in `*Messages*` regardless of log level settings: file open/save/close, config reload, format-on-save, editor startup. Both publish a log-message event without calling the Editor synchronously. Use `Minga.Log.message/3` when the event has a specific severity or subsystem. Its event delivery does not depend on OTP Logger; the separate Logger record remains subject to OTP filtering for the log file.
- **`Minga.Log.{level}(:subsystem, text)`** is the filterable tier. Use it for diagnostic output gated by per-subsystem log levels: LSP traces, render timing, debug context.

Decision rule: if the user would be confused by its absence, use the unconditional tier. If it's noise unless you're debugging, use the filterable tier.

**Zig side:** Use `std.log` for debug output. Parser protocol log events pass through `Minga.Parser.EventRouter` to the editor's highlight handler and appear in `*Messages*` with a `[PARSER/{level}]` prefix. Frontend log events are handled separately by `MingaEditor.Frontend.Manager`.

**Guidelines:**
- Keep messages concise and actionable. `"LSP: elixir-ls connected (pid 42031)"` is better than `"The language server process has successfully been started."`
- Include relevant context (file paths, server names, error reasons) so the user doesn't have to guess.
- Don't log per-keystroke or per-frame events to `*Messages*`. Those belong in the log file only (via `Minga.Log.debug`).
- When in doubt, log it. A message the user never reads costs nothing. A missing message when debugging costs time.

## Telemetry and Performance Debugging

The keystroke-to-render critical path is instrumented with `:telemetry` spans via `Minga.Telemetry`. When diagnosing performance issues or adding new instrumented code paths, use these spans instead of ad-hoc timing.

**Viewing timing data:** Set `:log_level_render` to `:debug` to see per-stage render timing in `*Messages*`. The `Minga.Telemetry.DevHandler` (always attached at startup) routes span durations through `Minga.Log.debug`.

**Available spans:**

| Event | Metadata | What it measures |
|-------|----------|------------------|
| `[:minga, :render, :pipeline]` | `window_count` | Full render frame |
| `[:minga, :render, :stage]` | `stage` atom | Individual render stage (layout, scroll, content, agent_content, chrome, compose, emit) |
| `[:minga, :input, :dispatch]` | | Keystroke dispatch through input router |
| `[:minga, :command, :execute]` | `command` atom | Named command execution |
| `[:minga, :port, :emit]` | `byte_count` | Protocol encoding + port write |
| `[:minga, :swap, :write]` | `stage` atom (`snapshot`, `prepare`, `publish`), `byte_count` on `prepare` | One stage of a buffer's swap file write |
| `[:minga, :agent, :draft_images_discard]` | `paths` | Deleting the opened copies of a sent or cleared draft's images, off the Editor |

**Adding new spans:** Use `Minga.Telemetry.span/3` (not raw `:telemetry.span/3`). It handles the metadata passthrough correctly for telemetry 1.3:

```elixir
result = Minga.Telemetry.span([:minga, :my_domain, :operation], %{key: :value}, fn ->
  do_expensive_work()
end)
```

For fire-and-forget measurements (no duration), use `Minga.Telemetry.execute/3`.

**Do not** add ad-hoc `System.monotonic_time` timing or `Minga.Log.debug` timing strings. Use telemetry spans so all performance data is structured and aggregatable.

See [CONTRIBUTING.md](../../CONTRIBUTING.md#performance-debugging-with-telemetry) for the full usage guide including custom handler examples.

## Benchmark results stay out of the tree

Commit the benchmark, not its results. A bench script under `bench/` (with any fixtures it needs in `bench/fixtures/`) is the reproducible part and belongs in the repository; so do the baselines and budgets CI reads, `bench/baselines/keystroke_latency.json` and `bench/latency_budgets.json`. Run output (samples, summaries, identity files, logs, captures, per-run folders) and write-ups of a measurement do not: they describe one machine on one day, nothing reads them after review, and they go stale with the next change to the measured path.

Put the numbers where the decision is made: the PR description for a change you ship, or a comment on the issue for a measurement or a rejected approach. Include the command that produced them and the baseline and candidate commits, so anyone can rerun the script. `.gitignore` allows benchmark sources and fixtures under `bench/`, not run output. Do not force-add results past it.

## Which frame showed my keystroke on macOS?

If the modeline says Normal but the editor still shows the selection, a quick Metal submission isn't a quick Escape. `bench/visible_response.py` replays inputs in a foreground Release window and looks for the requested change in each ScreenCaptureKit sample of that window. It also records what happened to the underlying editor frames, separately.

Use a Mac with the [source build prerequisites](../../CONTRIBUTING.md), Xcode 27, a desktop session, and Python 3.11 or later. Default runs stream ScreenCaptureKit frames over a private local Unix socket into an incremental consumer without writing raw frames to disk; pass `--raw` when you explicitly want full `window.bgra` recordings for offline pixel replay (budget about 20 GB free when using `--raw`). Start at the repository root. Keep the display, power settings and other load the same across comparisons. Don't switch apps or type during the replay. It uses private `scripts/minga-drive` profiles, generated files and window-local AppKit events, not global input or a physical trackpad. Loss of focus interrupts the run.

```sh
python3 -m venv tmp/response-venv
tmp/response-venv/bin/python -m pip install numpy
tmp/response-venv/bin/python bench/visible_response.py --out tmp/response-before
```

Choose a new directory each time. `--smoke` runs a short calibration on the numbered file, not a baseline. `--no-build` checks the launcher and embedded framework hashes against the last benchmark build receipt before reuse. `--raw` opts into writing full `window.bgra` recordings for offline pixel replay (supported by `bench/visible_response.py`, `bench/response_pairs.py`, `bench/cursor_glide.py`, and `bench/gutter_response.py`). `environment.json` records the renderer build revision, `pixelMode` (`"stream"` or `"raw"`), and `rawRecording` separately from the checkout running the benchmark. Omit `--no-build` after any native change. The ordinary Release build has no replay or probes. This one opts in with `MINGA_VISIBLE_RESPONSE`, runs against the source BEAM and uses no debug socket. The test disables cursor animation and blink, not drawer animations.

In default streaming mode, raw pixel storage stays within a fixed memory budget regardless of replay duration: 64 MiB for the Swift producer handoff ring (`MINGA_RESPONSE_BUFFER_BYTES` overrides it for overflow tests) plus 32 MiB for the Python consumer's rolling diagnostic ring. If a slow consumer exhausts the handoff ring, the capture invalidates immediately with the offending sample index and never stalls the editor or reports a pass. Successful streaming runs write zero raw frames (only compact `observations.jsonl` and `capture.json` telemetry, including `peakBufferedBytes` and kernel write deltas). When a capture or measurement fails, the consumer saves its bounded private `diagnostics/frames.bgra` and `diagnostics/manifest.json` (`0700`/`0600`) with timestamps and sample indices. Each run's `summary.json` records `evidence.mode` (`"stream"`, `"raw"`, or `"none"`) and `evidence.raw_recording` so reports distinguish live incremental observations from offline raw recordings.

`environment.json` and each `window.json` record the inputs and machine conditions. `numbered` has 200 lines. `wrapped` has 10,000 lines of Elixir with syntax highlighting and wrapping. The first pass measures cold use of each interaction in that window, not a cold system boot. Three warm passes follow. Each has 34 isolated `j`/`k` inputs. Compare the pooled warm tails and check the three passes separately in `summary.json`. `small_n` marks fewer than 100 matches. Don't read the tail of three drawer opens like the tail of 102 keys.

For a single Escape, ask for the requested state and the first matching window samples:

```sh
jq 'select(.case == "escape") | {requested, visible, modeline, modeline_minus_editor_refreshes, stages}' tmp/response-before/numbered/samples.jsonl
```

- `visible.sample` indexes all window capture callbacks from zero. `visible.image` indexes the corresponding complete frame (streamed in memory by default, or in `window.bgra` when `--raw` is used). A timestamped idle callback can confirm an unchanged image but can't start a match. A missing image breaks continuity. `lower_ms` and `upper_ms` bound the change between a nonmatching sample (or dispatch) and the first matching sample. The summary uses the upper end. Refresh estimates use the window display link's median period. A positive gap means the modeline was sampled later. A zero gap means the same sample, not proof of simultaneous scanout.
- The probes use the fixed font and theme. They check the block or beam, the `x` glyph against `six` and the rightward shift of the text after it, selection across the visible text width, the modeline pill and seven individual rows of digits. Escape requires the expected caret and row text to remain after the highlight disappears.
- Which-key times refer to a **sampled patch** of otherwise blank space, not the entire drawer. Opening means first sampled ink. Dismissal requires the patch to return exactly to its closed appearance. `beyond_delay_ms` subtracts the nominal 300 ms wait, not measured timer delivery. The drawer link identifies a state transition. Only a matching input sequence on that commit establishes an echo.
- `actions.jsonl` counts a hold, drag or gesture once. `first_ms` measures the first sampled progress from the first movement request, `cadence_ms` the intervals between matching steps and `settle_ms` the last request to its sustained match. Settling requires a tail of at least three distinct sample times through the end of the observation window. For scrolling and drawer animations the sampled region must also stop changing.
- Check the statuses before comparing timings. A later dispatched state closes a skipped step as superseded. `unsettled` means the capture couldn't establish a stable tail. `regressed` means the gesture went backward or its final state stopped matching, even if it later recovered. Inspect `regression_observation`. Step counts include failed gestures for diagnosis, but their timings don't contribute to successful latency estimates. The scroll probe aligns seven rows at one shared vertical offset. An unreadable rank appears in `missing_samples`, interrupts the stable tail and doesn't count as a reversal.
- `draws.jsonl` keeps render attempts, including discarded ones. Follow a key's input sequence to a generation and frame, then the render attempt and drawable. `beam_transport_and_decode_ms` includes BEAM work, both directions of transport, the shared Rust core's framing on the reader thread and the handoff to the main thread, up to where the main thread starts settling the frame. Don't add the overlapping BEAM spans. Their clocks aren't subtracted from frontend timestamps. `hostMinusCASeconds` brackets the host-clock comparison. Metal `presentedTime` and the window server's sample time are distinct observations. Neither a SwiftUI update nor a call to `present` proves that the requested pixels appeared.
- The `pixels_only` control drops the stage probes, while `stages_only` drops window sampling. Both replay the numbered plan including intervening gestures and edits. Compare only identical sequences in `plan.json`, using sampled keys for the first control and drawable timestamps for the second. These separate launches can expose observer effects, but load and run order can also change the result. Don't attribute a difference to tracing alone.

To check the replay against a physical drag, record a foreground horizontal selection in Instruments with Metal System Trace and Core Animation signposts. Compare the physical pointer press to the next `SemanticApply` and the return from `present` to the drawable's presented time with `press` in `actions.jsonl`. The replay reports these only for a displayed Normal-mode frame applied at the pressed cell before movement. `PresentationComplete` comes later than the return from `present`, after state publication and callbacks. Neither a press nor an applied frame identifies the first visible highlight. Keep the traces private.

You can rerun the reducer without activating a window: `tmp/response-venv/bin/python bench/visible_response_report.py tmp/response-before`. On a `--raw` capture this re-reads `window.bgra` from scratch; on a default streaming capture it re-reduces the saved compact `observations.jsonl` and marks `evidence.raw_recording: false`. Delete the private result directory when you no longer need it.

### Did the change cost a refresh?

Suppose Escape still produces 60 frames a second, but Normal appears a frame before the old highlight clears. Compare the **first matching window samples** for the editor and modeline separately. The native render and BEAM gates don't measure this interval.

Use two clean worktrees and the Mac setup above, with **exactly one display**. Start at a base revision that contains this checker. The candidate must use the same checker, driver and probes. Don't copy a new runner into an older checkout or apply a new pin to old captures. Keep the display, desktop, power and load fixed.

Use the checked-in Xcode project. From each worktree, run this command before collecting anything. It builds the traced Release renderer and recompiles the source application with `MIX_ENV=dev`, the environment used by the private launcher. The receipt binds the commit, native binaries and compiled BEAM files, including dependencies and consolidated protocols. The collector checks the BEAM before and after each launch pair. Don't run other builds in those worktrees during collection.

```sh
python3 bench/response_pairs.py --prepare
```

Run the following commands **from the unchanged base worktree**. Use new private paths. The first command opens 12 disposable windows in sequence. Don't touch the keyboard, pointer or trackpad. Physical input or loss of focus invalidates the run. Each launch pair uses the full numbered and wrapped plans with both probes, without repeating the observer-cost experiments. Default paired runs stream pixels incrementally and never write `window.bgra`; pass `--raw` if you explicitly want to retain full raw recordings for offline pixel replay.

```sh
py=tmp/response-venv/bin/python
"$py" bench/response_pairs.py --out tmp/controls
"$py" bench/response_budgets.py --controls tmp/controls --out tmp/limits.json
jq '{pin, reference, surfaces, work_issues, escape: .metrics["numbered/warm/escape/editor"]}' tmp/limits.json
```

The first pass in each window stays cold. The next three passes are warm. By default three pairs of unchanged builds establish the spread in AB, BA, AB order. Each side supplies 306 warm isolated inputs per fixture, 45 warm drags and nine warm opens, not one observation per animation frame. The first response to a gesture starts at the first movement request and ends at the first sampled progress, even if it skipped a position.

A key sent just before a refresh can wait a different number of frames from the same key sent just after it. Each pair targets the same early, middle and late points in the refresh cycle. First uses rotate across pairs. Warm inputs cover all three points in each window. Latency and `phase_error_periods` both start at actual key dispatch or the first movement, not the press or gesture begin. On a 2x display a small animated square outside the sampled regions keeps the window changing without asking the editor to draw.

Both sides must dispatch at or just after the planned instant. The driver records that instant before dispatch, so a key sent a full cycle late can't look on time. An input has unknown timing at the intended phase if it starts early, starts more than 2.5% of a refresh late, or lacks display ticks bracketing the target at the planned phase. `off_phase_actions` lists those inputs per endpoint and run.

The display link can skip a callback. The two surrounding timestamps must still be a whole number of refreshes apart and each must put the scheduled target at the planned phase, all within 2.5% of one refresh. Only the display clock gets this check. Actual dispatch is always compared to the absolute target, and a missing window sample stays missing.

The checker tries those inputs at both zero and unbounded latency when calculating `bounds_ms` and carries those bounds through the paired medians. A null upper bound means unbounded, not a dropped sample. Two clear one-refresh regressions in three pairs still fail even if the third launch missed its target. If the uncertainty could change the decision, the result is inconclusive. This measures observed latency. It cannot infer a missed internal submission deadline that produced no visible delay.

If input or lost focus interrupts a launch, the runner discards that incomplete launch and writes `interrupted.json`. Once the desktop is idle, repeat the same collection command with `--resume`. It checks the display, binaries and all completed receipts before continuing in order. The report lists interruptions. A measured miss isn't an interruption and can't be retried this way.

**Record the pin, base commit, limits and any misses with their causes before evaluating a candidate.** Keep the controls and measured base build. The pin binds the checking code and the control manifest, which binds every receipt. Take it from that independent record, never from the candidate. Don't replace the reference or relax a limit in the change under test. A new reference needs a separate review comparing it with the old one.

Set `candidate` to the second worktree and `pin` to the recorded digest. Repeat the same schedule with the candidate in the B slots:

```sh
"$py" bench/response_pairs.py --head "$candidate" --out tmp/trial
"$py" bench/response_budgets.py --controls tmp/controls --pin "$pin" --pairs tmp/trial --out tmp/verdict.json
jq '{verdict, surfaces, work_issues, editor: .metrics["numbered/warm/escape/editor"], pill: .metrics["numbered/warm/escape/modeline"]}' tmp/verdict.json
```

Exit 0 means pass, 1 regression and 2 insufficient evidence. In calibration a pass means the probe could separate a refresh from unchanged runs, not that a candidate passed. Each surface includes both cold and warm cases. A regression outranks missing evidence. Check `work_issues` as well: stale draws, failed or unfinished GPU commands, or a peak number of outstanding GPU commands above the highest unchanged peak fail independently. A stale draw uses a different generation or frame from the latest apply at draw start. A missing positive drawable presentation time is reported separately, not treated as a pending GPU command.

- `ms` gives the upper bound to the first sampled match. `refreshes` expresses it in measured periods. `missed` excludes the first opportunity and, for Which-key opening, the nominal 300 ms delay. `skew_refreshes` is modeline minus editor. A positive number means the modeline appeared later. The drawer endpoint is the sampled patch described above.
- Check `widest_interval_ms` from the callback immediately before dispatch through the first matching image. Count the whole interval across dispatch: dispatch itself isn't a window observation. A timestamped idle callback confirms the previous image. Missing images still block a pass. Readable wrong pixels and reversals still fail.
- A gap of at least 1.5 periods between readable samples leaves the exact first response uncertain. The report retains the gap under `failures` with both the first observed match and `earliest_ms`, the start of the first gap or dispatch, whichever came later. The checker recomputes the median and qualified p95 with every gap at both extremes. One uncertain key out of 102 need not change either statistic. A gap that could change the verdict or conceal a full refresh in a gated statistic blocks a pass. No sample is removed or counted as an earlier observed match.
- For each case and endpoint the checker takes the median of the run medians and the median paired change. It also checks nearest-rank p95 the same way when each run has at least 100 actions. Smaller p95s are descriptive, marked insufficient and never used as evidence of tail parity. The report keeps each repeat and its count. A missing planned step, action, window sample or mode can't improve the verdict. Superseded intermediate positions count separately. A wrong final state or reversal fails, even in the original controls.
- The absolute ceiling is the median of the slower side in each control pair plus a tenth of a refresh. The paired allowance is the median absolute within-pair difference plus the same margin. The report gives both in milliseconds and the paired allowance as a percentage of the control center. When the controls contain gaps, the widest possible spread must still distinguish one refresh, and a pass must clear the strictest possible ceilings. For example, if the paired base might have responded earlier, `worst_paired_delta_ms` compares that earlier base with the observed candidate. A definite miss of either ceiling fails. If only some possible timings miss, the result is inconclusive.
- The checker requires the same plans, probes, fixture hashes, Release profile, hardware, displays and window settings, with measured periods within 2% of the control median. `--pairs N` on both collections increases the repeat count, never below three. The manifest and capture order prevent dropping a repeat or substituting a previous run. Keep the files private. CI exercises the decisions on controlled samples, not a foreground timing threshold.

If a cold case is noisy, count new launches, not more movements in the same window. For a separate investigation, choose a larger `--pairs N` up front for both collections and keep the original verdict alongside it. This adds independent first uses and more warm medians. It doesn't turn three opens per launch into a qualified p95. That would require a separately reviewed longer plan with at least 100 opens per launch for both builds. Neither investigation changes the original reference or resolves a miss by replacing it.
