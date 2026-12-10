# Minga Rust frontend: agent and developer guide

This is the guide for every ticket that touches `rust/`, the native GTK4 frontend for Linux written in Rust. It holds the facts and rules a worker needs with or without a runner skill, so a brief only has to name the ticket and point here. The epic is #5396. The macOS guide is `macos/AGENTS.md`, and the repository rules are in the root `AGENTS.md`.

## Read first

Before you build a surface, read `docs/design/linux.md` and the surface's board in `design/boards/`. The board is the acceptance target for the surface's structure, and `docs/design/linux.md` holds the few places where Linux differs from macOS. For anything else the macOS app is the reference for behavior.

## Standing rules

1. **Do not read `go/gtk4` for design.** It is the old Go frontend, it is unpolished, and it is deleted when the Rust app replaces it. Copying from it copies the problems the Rust app exists to fix.
2. **No protocol changes until the first published version ships.** Do not edit the wire format, `docs/protocol_schema.toml` on the wire, or any generated Go or Swift file. A surface the app does not draw yet shows one designed fallback message and keeps passing keys to the BEAM.
3. **Do not retry what the macOS app abandoned.** Velocity-based scroll prefetch (removed in #2680), cursor prediction in the frontend (ADR-0005), synchronous rendering for a live frontend (#2970), and absolute latency ceilings in CI. Read `docs/adr/0005-frontend-owns-immediate-ui-feedback.md` before touching anything that gives immediate feedback.
4. **One surface per ticket, finished in every state its board shows:** empty, loading, error, focus lost, reduced motion, each bundled theme, keyboard, mouse and Orca. The states are the ticket's acceptance criteria. A surface that is not finished is left out, not shipped rough. Anything the board shows is fixed in the PR, not dropped with a note.
5. **Motion comes from the macOS code, not the boards.** Most boards are still frames. For each animation, the ticket names its duration, its curve, what it does under Reduce Motion, and the Swift source file it came from, and you match the macOS code. A surface that is instant on macOS is instant on Linux, and you do not invent motion. Where macOS itself ignores Reduce Motion, follow `docs/design/runs.md`, which says Reduce Motion makes layout changes immediate. On Linux, Reduce Motion is GTK's `gtk-enable-animations` setting.
6. **The BEAM decides, the frontend presents.** Read `docs/agents/rendering-ownership.md` before you change what crosses the boundary, scrolling, or a scrollable surface. Before any scrolling work, read `specs/scroll/findings/`: the Rust app implements the behavior the model says is correct, not a third variant. Before touching the frame path, read `docs/agents/protocol-models.md` and check the code against `specs/frame-protocol/FrameProtocol.tla`.
7. **Inherit what the macOS app learned.** Decode on the reader thread into an immutable frame and hand it to the main loop through a one-slot handoff taken before the next read. Build a frame whole and publish it in one swap, never by replaying staged commands, and run side effects only after all state is installed. A keyframe starts from empty retained state. Send `frame_applied` after the model is published, not after it is drawn. Input, IME and hit-testing use the last presented snapshot. Accepted input is never dropped, and writes to stdout are queued in order without blocking the main loop. Frame delivery keeps working inside nested main loops and never applies a second frame while one is being applied. Window rows are the hot path, so read them through one borrowed buffer.

## The spec rule

A spec, a proof or a reference model lands before the code that is checked against it, written by a different author than the implementer, and the implementer does not edit it.

- **What counts as a spec:** anything under `specs/` (TLA+ models), `rust/proofs/` (Lean proofs and proof harnesses for the Rust crates, with their lists of assumptions), and `rust/reference/` (the simple reference models that property-based tests compare the code against).
- **Order:** the spec ticket merges first. The implementing ticket then builds against it. If the implementation shows the spec is wrong, stop and say so in the PR; do not fix the spec in the same PR.
- **Changing a spec:** the change is its own PR, written by a different agent than the one implementing the code, and reviewed by a third. Never edit a spec file to make your own check pass. A list of assumptions that grows is a failed proof, not progress.
- **How it is enforced:** the required CI job "Spec and code stay apart" (`scripts/check_spec_code_paths.py`) fails a PR that changes a spec path and the code that spec checks in the same PR. Each spec directory may list the code it checks in a `sources.txt` next to it, one glob per line, in the same format as `specs/*/sources.txt`. Only `.ex`, `.exs` and `.rs` files in those lists count as checked code. A `rust/proofs/` or `rust/reference/` directory with no `sources.txt` is taken to check every Rust file under `rust/` outside those two roots. CI cannot tell who wrote a PR, so the different-author part is on the workers and the orchestrator.

## When a design question comes up

Nothing in this build waits on a person. The order of authority is: the design docs and boards (`docs/design/`, `design/boards/`), then the macOS app's behavior, then a design review by an agent that is not building the ticket. Make the decision, record it and its reason in the PR description, and keep going.

## Layout and conventions

- `rust/` is one Cargo workspace with three crates. `minga-wire` holds protocol types and has no dependencies. `minga-model` holds frontend-neutral state, depends only on `minga-wire` and `imbl`, and never on GTK, so a terminal frontend can reuse it. `minga-gtk` is the app.
- A pinned toolchain, exact `=x.y.z` dependency pins, and `--locked` on every cargo command.
- Write the two pure crates so they can be proven: safe Rust only, no interior mutability, simple loops, and as few dependencies as possible.
- The editor is one custom widget drawn in `snapshot()` with Pango, not `GtkTextView` or `GtkSourceView`, which would own the buffer, cursor and selection that the BEAM owns.
- Chrome is real GTK widgets so Orca can reach it, under a stylesheet that resets GTK's default theme, with every value from `docs/design_tokens.toml`. Plain `gtk4-rs`; no relm4 and no libadwaita.
- Each surface is one module implementing one small trait: it reads the committed model by shared reference and sends intents through a typed sink. Edit only your surface's module.

## Checks to run before a PR

Run the cargo commands from `rust/`.

```bash
cargo fmt --check
cargo clippy --locked --workspace --all-targets -- -D warnings
cargo test --locked --workspace
mix protocol.gen && git diff --exit-code
```

The last line regenerates the protocol sources and fails if the generated files, including the Rust ones, differ from what is committed. If your ticket changes a proof, or the crate a proof covers, also run the proof. The proof run is added here by the ticket that lands the first proof harness, and until then there is none. Also run `python3 scripts/check_spec_code_paths.py --base origin/main` to see whether your diff mixes a spec path with the code it checks.

A ticket that draws a visible surface also compares its render with the board before the PR. There is no Mac on a Linux host, so a Rust surface ticket does not run Storyboard: it renders the states its criteria name in the GTK window and compares each with the board. The visual look-back (`docs/recipes/visual-review.md`) runs once when a surface's last PR merges, and its findings are fixed before another surface in the same area starts.

## Worktrees and the Rust build cache

`scripts/create_worktree` clones `rust/target` from the source checkout into the new worktree, next to `_build/dev` and `_build/test`. It copies with timestamps kept and uses copy-on-write where the filesystem supports it, so the clone costs little disk until the builds diverge. The first `cargo build` in the new worktree then rebuilds only the workspace crates, whose sources are newer than their artifacts after the checkout, and reuses every third-party crate, including `gtk4-rs`, which is where the cold-build time goes.

A shared `CARGO_TARGET_DIR` was the other option and was rejected: Cargo locks the target directory, so concurrent worktrees would queue behind one another, and the workspace crates share package names across worktrees, so each worktree would keep invalidating the others' artifacts. If you already export `CARGO_TARGET_DIR`, the script clones nothing and your setting wins.

The clone only helps when the source checkout has a built `rust/target`. A source checkout that has never run `cargo build` gives the new worktree a cold build.
