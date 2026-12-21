# Minga Rust frontend: agent and developer guide

This is the guide for every ticket that touches `rust/`, the native GTK4 frontend for Linux written in Rust. It holds the facts and rules a worker needs with or without a runner skill, so a brief only has to name the ticket and point here. The epic is #5396. The macOS guide is `macos/AGENTS.md`, and the repository rules are in the root `AGENTS.md`.

## Read first

Before you build a surface, read `docs/design/linux.md` and the surface's board in `design/boards/`. The board is the acceptance target for the surface's structure, and `docs/design/linux.md` holds the few places where Linux differs from macOS. For anything else the macOS app is the reference for behavior.

## Standing rules

1. **Do not revive or port old Go GTK4 patterns.** The legacy Go GTK4 prototype was removed because it was unpolished and bypassed the design boards. Start from the design docs, boards, and macOS app.
2. **No protocol changes until the first published version ships.** Do not edit the wire format, `docs/protocol_schema.toml` on the wire, or any generated file. A surface the app does not draw yet shows one designed fallback message and keeps passing keys to the BEAM.
3. **Do not retry what the macOS app abandoned.** Velocity-based scroll prefetch (removed in #2680), cursor prediction in the frontend (ADR-0005), synchronous rendering for a live frontend (#2970), and absolute latency ceilings in CI. Read `docs/adr/0005-frontend-owns-immediate-ui-feedback.md` before touching anything that gives immediate feedback.
4. **One surface per ticket, finished in every state its board shows:** empty, loading, error, focus lost, reduced motion, each bundled theme, keyboard, mouse and Orca. The states are the ticket's acceptance criteria. A surface that is not finished is left out, not shipped rough. Anything the board shows is fixed in the PR, not dropped with a note.
5. **Motion comes from the macOS code, not the boards.** Most boards are still frames. For each animation, the ticket names its duration, its curve, what it does under Reduce Motion, and the Swift source file it came from, and you match the macOS code. A surface that is instant on macOS is instant on Linux, and you do not invent motion. Where macOS itself ignores Reduce Motion, follow `docs/design/runs.md`, which says Reduce Motion makes layout changes immediate. On Linux, Reduce Motion is GTK's `gtk-enable-animations` setting.
6. **The BEAM decides, the frontend presents.** Read `docs/agents/rendering-ownership.md` before you change what crosses the boundary, scrolling, or a scrollable surface. Before any scrolling work, read `specs/scroll/findings/`: the Rust app implements the behavior the model says is correct, not a third variant. Before touching the frame path, read `docs/agents/protocol-models.md` and check the code against `specs/frame-protocol/FrameProtocol.tla`.
7. **Inherit what the macOS app learned.** Decode on the reader thread into an immutable frame and hand it to the main loop through a one-slot handoff taken before the next read. Build a frame whole and publish it in one swap, never by replaying staged commands, and run side effects only after all state is installed. A keyframe starts from empty retained state. Send `frame_applied` after the model is published, not after it is drawn. Input, IME and hit-testing use the last presented snapshot. Accepted input is never dropped, and writes to stdout are queued in order without blocking the main loop. Frame delivery keeps working inside nested main loops and never applies a second frame while one is being applied. Window rows are the hot path, so read them through one borrowed buffer.

## The spec rule

A spec, a proof or a reference model lands before the code that is checked against it, written by a different author than the implementer, and the implementer does not edit it.

- **What counts as a spec:** anything under `specs/` (TLA+ models), `rust/proofs/` (Lean proofs and proof harnesses for the Rust crates, with their lists of assumptions), and `rust/reference/` (the simple reference models that property-based tests compare the code against). The cross-language golden fixtures are a spec too: `test/fixtures/protocol_golden/`, the code that writes them (`test/support/protocol_golden.ex`, `test/support/protocol_golden/` and the `protocol.golden` Mix task), and the Rust code that reads and compares them (`minga-wire/src/golden_tests/spec.rs` and the JSON reader `minga-wire/src/test_support.rs`).
- **Order:** the spec ticket merges first. The implementing ticket then builds against it. If the implementation shows the spec is wrong, stop and say so in the PR; do not fix the spec in the same PR.
- **Changing a spec:** the change is its own PR, written by a different agent than the one implementing the code, and reviewed by a third. Never edit a spec file to make your own check pass. A list of assumptions that grows is a failed proof, not progress.
- **How it is enforced:** the required CI job "Spec and code stay apart" (`scripts/check_spec_code_paths.py`) fails a PR that changes a spec path and the code that spec checks in the same PR. Each spec directory may list the code it checks in a `sources.txt` next to it, one glob per line, in the same format as `specs/*/sources.txt`. Only `.ex`, `.exs` and `.rs` files in those lists count as checked code. A `rust/proofs/` or `rust/reference/` directory with no `sources.txt` is taken to check every Rust file under `rust/` outside those two roots. The golden spec checks every file under `rust/` except Markdown, `minga-wire/src/generated/` and `minga-wire/src/golden_tests.rs`, which may change on either side. CI cannot tell who wrote a PR, so the different-author part is on the workers and the orchestrator.

## When a design question comes up

Nothing in this build waits on a person. The order of authority is: the design docs and boards (`docs/design/`, `design/boards/`), then the macOS app's behavior, then a design review by an agent that is not building the ticket. Make the decision, record it and its reason in the PR description, and keep going.

## Layout and conventions

- The GTK frontend is three crates in the `rust/` Cargo workspace, which also holds the parser, helper, MCP bridge and shared frontend-core crates. `minga-wire` holds protocol types and has no dependencies. `minga-model` holds frontend-neutral state, depends only on `minga-wire` and `imbl`, and never on GTK, so a terminal frontend can reuse it. `minga-gtk` is the app. The workspace also builds `rust/reference` (`minga-reference`), which is a spec and not one of the three: the reference model and test harness that `minga-model` is checked against (`rust/reference/README.md`). It depends only on `minga-wire`, and `minga-model` takes it as a dev-dependency.
- A pinned toolchain (`rust/rust-toolchain.toml`, the same `RUST_TOOLCHAIN` as `rust/proofs/tools.env`), exact `=x.y.z` dependency pins, and `--locked` on every cargo command. A crate pins its own dependencies in its own `Cargo.toml`, so adding one never edits the workspace `Cargo.toml`; only `Cargo.lock` changes with it.
- Lints come from `[workspace.lints]`, which every crate opts into with `[lints] workspace = true`. The workspace denies `unsafe_code` so the GTK crate can allow the few blocks subclassing needs; `minga-wire` and `minga-model` forbid it in their `lib.rs`, and `minga-wire/clippy.toml` disallows `Rc`, `Arc`, `Cell` and `RefCell`.
- Write the two pure crates so they can be proven: safe Rust only, no interior mutability, simple loops, and as few dependencies as possible.
- In `minga-wire`, shape each function the way the pinned Aeneas can translate it, which is the shape of the generated `read_array_*` functions: at most one loop, the loop is the function's last fallible step (only the final `Ok(..)` follows it), and the loop body returns early at most once, so a loop body with several reads becomes one helper that returns a `Result`. Early returns before the loop are fine. Do not let a run of `if` or `if let` blocks fall through one after another, because each one doubles the translated code; give each optional part its own helper that returns a `Result<Option<_>, _>`. When Aeneas reports "a loan and its corresponding borrow in the same region abstraction" on a `match` whose arms borrow `message` or its fields and join into one `Result`, let each arm return its own error instead. Write arithmetic so it cannot wrap on any input, by comparing before subtracting or adding.
- The editor is one custom widget drawn in `snapshot()` with Pango, not `GtkTextView` or `GtkSourceView`, which would own the buffer, cursor and selection that the BEAM owns.
- Chrome is real GTK widgets so Orca can reach it, under a stylesheet that resets GTK's default theme, with every value from `docs/design_tokens.toml`. Plain `gtk4-rs`; no relm4 and no libadwaita.
- Each surface is one module implementing one small trait: it reads the committed model by shared reference and sends intents through a typed sink ("The app shell and the surface trait" below). Edit only your surface's module.

## The app shell and the surface trait

`minga-gtk/src/app.rs` is the shell. The BEAM starts the binary as its frontend; `make native.gtk` builds and installs it to `priv/minga-renderer-gtk`, and `MINGA_GTK_RENDERER` overrides the binary path (for example to a debug build). Once the editor pane knows how many rows and columns fit, the shell sends `ready` and from then on hands each delivery to `Model::handle_checked`, with `Chrome::stage` (`shell/chrome.rs`) as the check, so the model and everything the frame carries beside it (gutters, guides, presentation identities, the focus owner, which surfaces are open) publish together or not at all. Only after the status is queued do the frame's effects run (title, clipboard, fonts, the quit response) and every surface present. `scripts/smoke-rust-gtk` runs a real BEAM with the app under Xvfb with Cairo and no GPU; CI runs it in "GTK4 editor smoke".

Each part of the window is a surface: one module under `minga-gtk/src/surface/` that implements this trait.

```rust
pub struct Presented<'a> {
    pub committed: &'a Committed,
    pub chrome: &'a Chrome,
}

pub trait Surface {
    fn kind(&self) -> SurfaceKind;
    fn widget(&self) -> gtk::Widget;
    fn present(&self, model: Presented<'_>);
}
```

- **Construction.** A surface's constructor takes an `IntentSink` (`shell/intents.rs`) and builds its widget once. The shell places the widget where `SurfaceKind::placement` says and never reparents it.
- **Reading.** `present` runs on the main loop after every published frame, with the published model by shared reference. A surface keeps only what it needs to draw, never writes the model, and never presents anything the BEAM did not commit. `Chrome::is_open(kind)` says whether the BEAM last said the surface is open.
- **Writing.** What the user does goes out through the sink, which wraps `minga_wire::Outbound`: `key`, `text_commit`, `paste`, `editor_text`, `mouse`, `scroll`, `pan`, `action` and the rest. The sink stamps the sequence numbers. A surface never sends anything else and never touches the connection.
- **Not built yet.** A surface without its ticket is a `Placeholder` that shows `Fallback` (`surface/fallback.rs`) while the BEAM says it is open: the empty-state anatomy of `docs/design/anatomy.md`, a title naming the surface ("The diagnostics drawer is open") and one muted line ("The Linux app does not draw it yet. Its keys still work."), never a blank area. The modeline's placeholder is a one-line bar. A surface ticket replaces its module's placeholder with the real surface and keeps the trait; it edits only its own module, plus its payload's state in `Chrome` if `minga_model::Committed` does not hold it.
- **Payloads.** The model holds window rows, the theme and fonts. A surface whose payload the model does not hold reads it from `Chrome`, which `Chrome::stage` builds from each frame's commands; add the payload there, with the frame's keyframe and retain rules, in the surface's ticket.

## The wire crate

`minga-wire` turns the BEAM's output into typed commands. Read `docs/PROTOCOL.md` for the framing and `docs/protocol_schema.toml` for the message layouts; when generated code and the schema or the protocol docs disagree, the schema and the docs win.

- **`src/codec.rs`** holds the byte primitives. `Cursor`, `read_u8`, `read_u32` and `write_u32` are copied from `rust/proofs/aeneas/trial/src/codec.rs` with their shape unchanged, and every other primitive is built the same way, so one lemma per primitive covers every decoder. `DecodeError { opcode, offset, kind }` is the one error type: `opcode` is `None` only before any opcode byte, and `offset` counts from the start of the slice the caller passed (the stream for packets, the packet for commands).
- **`src/framing.rs`** splits a stream into packets (`split_packets`, which refuses a length over `MAX_PACKET_BYTES`, 64 MiB, from the prefix alone) and a packet into commands (`split_commands`, which names each one). An unknown opcode at or above 0x90 is skipped by its u16 length, as `docs/GUI_PROTOCOL.md` says; one below 0x90 stops the packet.
- **`src/generated/`** is written by `mix protocol.gen`. Never edit it; change the schema or `mix/protocol_generator/rust.ex` and regenerate. It holds the opcode constants, the closed enums, a plain struct per structure, section and described opcode, their decoders and encoders, and `Command`, with a variant for every `beam_to_frontend` opcode.
- **`src/hand/`** has one module per opcode the schema does not describe whole. `generated::opcodes::HAND_WRITTEN` lists them. Each has its final `decode` signature and returns `ErrorKind::NotDecodedYet` until its ticket lands, and a custom-framed one also has a working `size`, so a packet splits past it.

An opcode is generated when the schema describes all of it: a `command_fields` entry without `prefix = true`, or a `sectioned` or `sectioned32` opcode whose sections are all described. Two exceptions are decided in the generator: a `command_fields` entry marked `prefix = true` (`gui_theme`, `gui_which_key`, `gui_picker_preview`, `gui_minibuffer`, `gui_hover_popup`, `gui_signature_help`, `gui_float_popup`, `gui_file_tree`, `gui_sidebars`, `gui_split_separators`, `gui_edit_timeline`, `gui_extension_panel`) describes only the start of its command, and `gui_window_viewport_delta` carries rows, which are read through one borrowed buffer (#5398) with `gui_window_content` and `gui_window_rows_delta`. The generated decoders for described sections and prefixes (`decode_gui_status_bar_*`, `decode_gui_theme_prefix` and so on) stay available to the hand-written modules.

To write a hand decoder, edit only its module under `src/hand/`: add the struct's fields and replace the body of `decode`. For a framed opcode the cursor starts after the opcode and any length prefix, and its bytes end where the command ends, so stopping short fails with `TrailingBytes`. For a custom-framed one the cursor runs to the end of the packet, and `decode` must leave it where `size` would. Every hand-written opcode has golden fixtures in `test/fixtures/protocol_golden/beam_to_frontend.json`. Write the conversion from your struct to a `GoldenValue`, keyed as the fixtures' `expected` values are, beside your decoder; then, in `src/golden_tests.rs`, add the dispatch arm in `hand_golden` that calls it and remove the opcode's fixtures from `NOT_DECODED_YET`. The test fails while a listed fixture passes. An encoder for a frontend-to-BEAM message does the same with `encode_outbound` and `NOT_ENCODED_YET`, against `frontend_to_beam.json`. Do not change `src/golden_tests/spec.rs`, `src/test_support.rs` or a fixture in the same PR: they are the spec your code is checked against.

Decoding rules every decoder keeps:
- Strings decode to their UTF-8 bytes as `Vec<u8>`. Checking UTF-8 is the model's job, not the wire crate's.
- Enums are closed. A value the vocabulary lacks is `UnknownEnumValue`, because `ready` requires an exact protocol version, so the two sides should never disagree.
- Optional trailing fields that the body has no room for take their zero value. Any other byte left in a command or a known section is `TrailingBytes`. A section id the schema lacks is skipped.
- A count is checked against the bytes left before any element is decoded, and nothing is allocated from a wire length before that length is checked.

Two tests hold the crate to the BEAM's real output. The golden tests run the three files `MIX_ENV=test mix protocol.golden` writes: `manifest.json` holds schema-generated payload units that the generated decoders read; `beam_to_frontend.json` holds whole commands for every hand-written opcode as the BEAM's encoders wrote them, with the values a decoder must read; and `frontend_to_beam.json` holds whole commands for every frontend-to-BEAM message and `gui_action` kind, with the values an encoder is given and the bytes it must write, which the BEAM's decoder reads. The value format is described in `test/support/protocol_golden/wire.ex`. The tests also check that every inbound fixture splits as one command of its opcode, and that every hand-written opcode has a fixture. `corpus_tests.rs` splits every BEAM packet in `test/conformance/corpus`, checks the split against the encoder's own chunk boundaries, names every command, and requires every generated command to decode whole and encode back to the same bytes. To see it on a capture of your own, run `cargo run --example name_messages -- capture.bin` on the bytes the BEAM wrote to a frontend's stdin.

## Checks to run before a PR

Run the cargo commands from `rust/`.

```bash
cargo fmt --check
cargo clippy --locked --workspace --all-targets -- -D warnings
cargo test --locked --workspace
mix protocol.gen && git diff --exit-code
```

The last line regenerates the protocol sources and fails if the generated files, including the Rust ones under `rust/minga-wire/src/generated/`, differ from what is committed. CI runs the first three as "Test (Rust)" on any pull request that touches `rust/`, the schema, the generator or the fixtures it reads, and that job feeds the required "CI gate". If your ticket changes `minga-wire`, also run `rust/proofs/check aeneas` and `rust/proofs/check fuzz` (after `rust/proofs/check install` once). If it changes `minga-model`, run `rust/proofs/check aeneas model`, which checks the state crate's proofs alone in about a minute. The first translates the crate to Lean and checks the proofs in `rust/proofs/aeneas` against your code, and fails if you wrote a function Aeneas cannot translate; keep each loop in its own function, shaped like the generated `read_array_*` functions. The second fuzzes every decoder for five minutes from the fixtures. `rust/proofs/README.md` says what is proved, what is assumed and what only the fuzzer covers. CI runs them as "Rust proofs (Aeneas)" and "Rust wire fuzz". Also run `python3 scripts/check_spec_code_paths.py --base origin/main` to see whether your diff mixes a spec path with the code it checks.

A ticket that draws a visible surface also compares its render with the board before the PR. There is no Mac on a Linux host, so a Rust surface ticket does not run Storyboard: it renders the states its criteria name in the GTK window and compares each with the board. The visual look-back (`docs/recipes/visual-review.md`) runs once when a surface's last PR merges, and its findings are fixed before another surface in the same area starts.

## Worktrees and the Rust build cache

`scripts/create_worktree` clones `rust/target` from the source checkout into the new worktree, next to `_build/dev` and `_build/test`. It copies with timestamps kept and uses copy-on-write where the filesystem supports it, so the clone costs little disk until the builds diverge. The first `cargo build` in the new worktree then rebuilds only the workspace crates, whose sources are newer than their artifacts after the checkout, and reuses every third-party crate, including `gtk4-rs`, which is where the cold-build time goes.

A shared `CARGO_TARGET_DIR` was the other option and was rejected: Cargo locks the target directory, so concurrent worktrees would queue behind one another, and the workspace crates share package names across worktrees, so each worktree would keep invalidating the others' artifacts. If you already export `CARGO_TARGET_DIR`, the script clones nothing and your setting wins.

The clone only helps when the source checkout has a built `rust/target`. A source checkout that has never run `cargo build` gives the new worktree a cold build.
