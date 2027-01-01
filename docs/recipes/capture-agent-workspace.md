# Capture the native agent workspace

Use Storyboard stills to inspect layout across themes, and a real native session to prove keyboard, mouse, and BEAM state ownership. Neither replaces the other: a Storyboard frame cannot prove that physical input reached the BEAM, and a headless Elixir test cannot prove what the native macOS or Linux GTK4 window actually drew.

To exercise setup, live work, recovery, and review end to end in a disposable repository on installed desktop packages, use the [Agent working-day scenario](agent-working-day.md).

## Repeatable Storyboard renders (primary visual gate)

For any visible change to the agent workspace, capture Storyboard frames and compare them side by side with the target design board across AstroDark, Catppuccin Frappé, and Catppuccin Latte before opening or marking a PR ready. See [Storyboard](../design/storyboard.md) and [Visual review](visual-review.md) for the full procedure.

From a development checkout on macOS, run:

```bash
scripts/check_storyboard --only minga.conversation
python3 design/tools/storyboard/review.py board V41Talk
```

Replace `minga.conversation` and `V41Talk` with the scenario ID and matching board from `docs/design/scenarios.toml` (for example `minga.sessions_sidebar` against `Chrome_Sessions_Sidebar`, or `minga.review.buffer` against `V41Review`). Always look up the scenario's `boards` entry in `docs/design/scenarios.toml` so you compare against the exact board assigned in the inventory. Run `scripts/check_storyboard` without `--only` whenever shared chrome, tokens, themes, or the render pipeline change.

Inspect the full shell, transcript, activity rail, composer, popovers, and modeline across all three themes at normal and narrow widths. Never treat exit code 0 or `audit.py` bounds checks alone as visual proof, and never commit Storyboard PNG baselines (CI on `main` records accepted renders after merge).

On Linux GTK4, run the real window/widget tests (`cargo test --manifest-path rust/Cargo.toml --locked -p minga-gtk`) alongside live visual inspection on Wayland or X11.

For legacy width-sweep captures of the frozen single-theme Doom One fixture on macOS, `scripts/preview.sh --agent-workspace --wall-timeout 600` remains available (`PREVIEW_OUTPUT_DIR` selects output and `PREVIEW_DERIVED_DATA` isolates cold/warm builds; `PREVIEW_AGENT_WIDTH` applies only when invoking `PreviewHost` directly), but Storyboard is the canonical three-theme visual acceptance path.

## Scripted live driving on macOS Debug builds

To reproduce interactive bugs or verify focus, scrolling, and keyboard/mouse flows deterministically against a live BEAM and Debug macOS app, use `scripts/minga-drive` (see the `minga-snapshot` skill) and the JSONL scripts under `test/drive/`:

```bash
scripts/minga-drive run test/drive/agent_prompt_insert_mode.jsonl
```

For launched-app macOS accessibility checks (`#3321`), run:

```bash
scripts/test_macos_accessibility
```

Driver runs on Debug builds prove deterministic interaction regressions cleanly, but they do not substitute for installed release-candidate qualification in [`#3454`](https://github.com/getminga/minga/issues/3454).

## Live BEAM session identity observation (IEx)

When you need to correlate what a live native window displays with authoritative BEAM session identity and render acknowledgements on macOS, build runtime support and launch the native frontend from IEx (on Linux GTK4, build with `cargo build --manifest-path rust/Cargo.toml --locked -p minga-gtk` and use `Application.put_env(:minga, :backend, :gtk)`):

```bash
mix native.build.support
mix swift.build
iex -S mix run --no-start -e 'Minga.SafeMode.put(true); Application.put_env(:minga, :start_editor, true); Application.put_env(:minga, :backend, :gui); Mix.Task.run("app.start"); Minga.CLI.main(["--safe"])'
```

Safe mode skips user extensions. Authenticate through the normal supported setup flow and never copy credentials or private transcripts into an evidence directory.

Wait for the native window, create two distinct fresh agent sessions through the native UI, and type a unique visible marker into each composer. Then define this read-only observer in IEx once a conversation is active:

```elixir
observe = fn ->
  started = DateTime.utc_now()
  state = :sys.get_state(MingaEditor)
  session = MingaEditor.State.Conversations.session(state)
  true = is_pid(session)
  session_id = MingaAgent.Session.session_id(session)
  {:ok, ^session_id} = MingaAgent.SessionManager.session_id_for_pid(session)
  correlation = state.render.render_correlation
  acknowledged = MingaEditor.Renderer.Server.acknowledgement_state(state.render.renderer)

  %{
    observed_from: started,
    observed_to: DateTime.utc_now(),
    session_id: session_id,
    process_ids: {Process.whereis(MingaEditor), session, state.render.renderer},
    latest_intent: MingaEditor.State.RenderCorrelation.latest_intent_revision(correlation),
    render_receipt: {
      MingaEditor.State.RenderCorrelation.last_receipt_revision(correlation),
      MingaEditor.State.RenderCorrelation.last_receipt_sequence(correlation)
    },
    frontend_acknowledged: acknowledged,
    render_scheduled?: MingaEditor.State.RenderCorrelation.scheduled?(correlation)
  }
end

evidence = Path.join(System.tmp_dir!(), "minga-live-#{System.system_time(:microsecond)}")
File.mkdir_p!(evidence)
File.chmod!(evidence, 0o700)
File.write!(Path.join(evidence, "a-before.term"), inspect(observe.(), pretty: true))
```

Record observations before and after each physical interaction, using a distinct filename for each snapshot. Pair each file with the corresponding window capture and a short ledger listing the action, physical input method, visible marker, authoritative `session_id`, observation interval, build/source provenance, OS, font, and display scale.

A session PID is not a durable business identity, and a tab title or transcript epoch is not a `session_id`. Check the visible transcript marker against the recorded `session_id`, and treat render receipts and frontend acknowledgements as transport bounds rather than proof of compositor pixels: human visual inspection of the window is still required.

Cover each case independently:

| Case | Required observation |
|---|---|
| Keyboard | Native typing and submission update the active session and its visible transcript. |
| Mouse | Selecting the other session in the `Sessions` sidebar (`SPC a l`) switches the BEAM `session_id` and visible marker. |
| Session switch during capture | The capture shows the expected visible marker and observation bounds, or records an explicit temporal failure. |
| Streaming during capture | The partial streaming transcript matches the active session, or the unsettled attempt is recorded as failed. |
| Disconnect | No stale frame or unavailable query is recorded as a passing evidence row. |
| Restart and reconnect | Record the new process/generation episode and restored `session_id`, or the explicit failure. |

The ownership boundary behind these checks is documented in [Architecture](../ARCHITECTURE.md) and [Rendering ownership](../agents/rendering-ownership.md).
