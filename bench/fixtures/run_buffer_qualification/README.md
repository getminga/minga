# Runs resident-store qualification (#4387)

Use this benchmark to check whether one project buffer can carry interleaved run output through a real frontend. The [final issue comment](https://github.com/getminga/minga/issues/4387#issuecomment-7460377007) contains the paired full-scale results and recommendation. The older `bench/run_buffer_stream.exs` measures the headless adapter, and `bench/run_buffer_live.exs` and its remote script measure the earlier unfolded A/B workload; neither establishes the folded resident-store, exact byte and commit acknowledgement checks needed here.

## Run

Use a clean, separate product checkout with an existing `MIX_ENV=test` compile, native support binaries, and the actual frontend built from that checkout. For historical reproduction, use product commit `c7b93cf33f4d7443d0e6bc5d500efafc5b09e3e8`, tree `bca6baf9741d7bfffec35e5b545027ef7af19dd7`. The measured build was `4d18d62dd097e0cca5ce8945f132c7308bb6903b`, which has exactly that tree. Keep the actual build command and log with the run; hashes of existing binaries alone cannot establish how they were built. The runner checks the compiled Elixir manifest against the checkout and records the source tree, binary and fixture hashes and toolchain. It does not build anything.

On Linux, the frontend must be `priv/minga-renderer-go` and the machine must support `unshare -Un --map-current-user` and util-linux `script`. On macOS, use the Debug stdio AppKit/Metal app at `macos/DerivedData/Build/Products/Debug/Minga.app` (not an embedded-core or Release app), an available `sandbox-exec`, and a graphical session. The runner opens only the private Debug app's driver socket, and verifies the native executable, exact port PID, socket peer PID, prohibited activation, presented pane and unchanged measured grid. It never drives the user's active window. If these checks cannot be established, the run fails rather than substituting a simulated frontend.

Set `REPO` to the absolute product checkout, `OUT` to a new output directory on disk, `TOOLS` to a colon-separated list of absolute pinned Elixir/OTP executable directories (also Go on Linux), and `HEX` to an offline archive directory containing exactly one `hex-*` installation. Do not point the runner at your normal application profile. It creates an isolated HOME/XDG/Mix/Hex profile and disk-backed TMPDIR, passes an allowlisted environment without provider credentials or scheduler overrides, and requires network isolation. Run from the checkout containing this recipe:

```bash
BENCH="$PWD/bench/fixtures/run_buffer_qualification"
python3 -B "$BENCH/run.py" --repo "$REPO" --out "$OUT/E-5000" --toolchain-path "$TOOLS" --hex-archives "$HEX" E 5000 1
```

Only after the actual frontend smoke passes, run the three full cases, each in its own fresh profile. Use the same build and tools for all cases, on each platform independently:

```bash
for case in A D E; do
  python3 -B "$BENCH/run.py" --repo "$REPO" --out "$OUT/$case-50000" --toolchain-path "$TOOLS" --hex-archives "$HEX" "$case" 50000 3 || break
done
```

## What it measures

The seed is `run row N\n` for each zero-based source row (plus the trailing empty buffer row). A appends at the end. D and E partition the same source into 22 blocks, with a middle block of 10,000 source rows and the remaining rows divided among 21 blocks. Decoration fold regions close all but blocks 5 and 22; a virtual dropped-output marker sits above the growing block. Two independent writers insert three lines per flush into those open blocks at 30 Hz, staggered by half a period. E also removes the entire middle block halfway through the middle writer's schedule. The scaled fixture removes one fifth of the source instead. Wrapping is off, and a separate focused split keeps the run viewport held. No writer waits for a render frame.

Startup and measurement are separate. Before writing, the fixture requires an actual ACK of the exact resident source version with an idle renderer and no pending deltas. The measured interval starts at the writer deadline and ends after the final exact source version has been acknowledged. A watchdog stops on faults or a lack of progress. Frame time is pipeline start to matching frontend commit acknowledgement, not pixel scanout. Percentiles use the sorted sample at index `min(n-1, floor(n*p))`. Acknowledged bytes per flush are the integer mean of prepared semantic payload bytes for matched frames divided by all successful edits, including the eviction; this is not raw transport overhead. The Editor mailbox is sampled every 10 ms. Rows composed per acknowledged frame and source rows fetched are also recorded.

The runner writes `qualification.json` only after running `audit-telemetry.exs` over its own recorded events and `audit.py` over those artifacts. The audit independently generates the final expected bytes, expands the consumed version ranges in chronological order, verifies all emitted frames have matching actual ACKs in the original generation and exact byte accounting, and checks final residency, held viewport and no pending deltas or measured hydration, reset, keyframe, retries or exceptions. Full-scale p95 must be under 16 ms. Inspect the sampled maximum Editor mailbox alongside the other checks; the original Linux qualification also required a maximum of one. The Mac-specific audit verifies native ownership, background placement, presentation and grid stability. Startup stalls are separate from measured faults. A one-off eviction does not prove the steady-state cap.

Keep all run artifacts outside the tracked tree. To audit an existing case without rerunning the editor, use the same Elixir version and run `elixir "$BENCH/audit-telemetry.exs" "$CASE_DIR"`, then `python3 -B "$BENCH/audit.py" "$CASE_DIR" 50000 3 E` (substitute the actual case parameters; move the previous qualification receipt aside first). Audit only artifacts you produced locally; the telemetry is an Erlang term file. Post measurements on #4387, not in the repository.

## Provenance of this recipe

The shared measured fixture (`run_buffer_live_remote.exs`), scalar readiness probe (`probe.exs`) and telemetry audit (`audit-telemetry.exs`) are byte-for-byte identical to the private paired proof. Their SHA-256 values, respectively, are:

- `125b3570719f46f5a048c1ce0e35e87dc5c4d18b1ecdf85ae546614abd932122`
- `f1ef785e70bd6083a9df6d2d8ccc01ce0684a625eb9188094119cc8eadaec819`
- `29904d437fbc7469ae530103991665d9ba38d3c2e689247a932ef154c1150c8a`

The two measured platform launchers are retained verbatim under platform-specific names (`launch_linux.exs`: `4f6445bc46188b43466f7f68e769562fd0a7c92afd0565ba95ef3cccf48c0360`; `launch_macos.exs`: `eb5c0ef8bbd08339310eb148d60d45d2d1d9b3eb770f4dffa98014ec7ce40fa8`). The private Mac driver, PID and binary probes are also retained. The new common runner and qualification audit replace the disposable platform wrappers and receipt assemblers, not the measured fixture. Their source hashes are different: the published recipe has not itself been run at full scale or on macOS, and the historical full PASS belongs to the exact original proof and product tree linked above, not to a new measurement on this publication commit.
