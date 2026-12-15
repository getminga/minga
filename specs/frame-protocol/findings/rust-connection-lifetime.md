# Rust client: what happens to the connection when the BEAM side restarts?

Status: settled. Each connection owns its reader, slot and writer queue, and the process never keeps its pipes across a BEAM-side restart. The decision is at the end.

## The question

#5401 asks the model to cover "reconnect with a new generation" and "one owner per connection". Two things about a reconnect were not settled:

1. Can the Rust process keep its pipes while the frontend manager, renderer and Editor restart behind them, as the macOS app does in connected mode?
2. When a connection is replaced inside a living process, what happens to the frame the old reader holds, the frame in the old slot, and the statuses in the old writer's queue?

## What the model shows

**Keeping the pipes stalls rendering without re-handshake.** `bugs/rust-keeps-pipes-across-manager-restart.cfg` restarts the manager, renderer and Editor while the Rust client keeps its pipes without re-handshaking and sends no new ready. It violates `Progress`: the new manager waits for a ready that never comes. `bugs/macos-manager-restart-stalls.cfg` reproduces the current macOS bug when `ConnectedRehandshake = FALSE`, whereas `FrameProtocol.cfg` requires `ConnectedRehandshake = TRUE` (`ResetProbe` plus epoch-tagged `Ready`) for connected-mode macOS restarts.

**Sharing anything across connections breaks the acknowledgement contract.** `bugs/rust-reconnect-shares-old-connection.cfg` lets the old connection's slot and writer queue deliver into the new connection. It violates `AppliedMeansPublished`: the new connection carries a `frame_applied` for a frame its client never published. Both connections start at generation 1 and frame_seq 1, so the BEAM cannot tell the old status from a new one, and it can take a frame it has only just sent as applied.

**A reconnect that drops everything passes.** In `FrameProtocol.cfg` (covering both macOS and Rust) a reconnect starts a new connection generation with empty retained state, an empty slot, a new writer queue whose first message is ready, and nothing left from the old reader. Every rule holds.

## What the model does not show

The model treats "the process exits and a new one starts" and "the process survives and replaces its connection" as the same step, because in both the new connection starts from nothing. It does not say which the Linux app should do. Today the BEAM starts the GTK frontend as a Port in spawn mode (`MingaEditor.Frontend.Manager`), where a manager restart closes the Port and starts a new process, so pipes cannot outlive the manager.

## Options

1. Every end of the transport ends the connection generation. The Rust client never keeps pipes across a BEAM-side restart. A connection owns its reader, slot and writer queue, and replacing it drops all three, so no generation check is needed at each step.
2. The same, but with a shared slot and queue whose entries carry a connection generation that each step checks.
3. Keep the pipes across a manager restart and add a way for the new manager to ask for ready. This needs a protocol change, which the epic forbids until the first version ships.

## Decision

Decided on 2026-12-09 by a design review from an agent that did not write the model.

**Option 1.** Each connection owns its reader, slot and writer queue, and they are dropped together. The Rust process never keeps its pipes across a BEAM-side restart.

Why: the GTK frontend runs in spawn mode, so a manager restart closes the Port and pipes cannot outlive the manager. In-process connection replacement is speculative for the first version, so the Rust process exits when its transport ends and the manager starts a new one from zero. Option 3 requires `ResetProbe` and epoch-tagged `Ready` re-handshake (which `FrameProtocol.tla` specifies for macOS connected mode, not Rust spawn mode). Option 2 adds a check at every step to protect state that should not be shared at all, where Rust can enforce ownership by type.

The model's behavior already matched this; only its wording changed. `bugs/rust-reconnect-shares-old-connection.cfg` and `bugs/rust-keeps-pipes-across-manager-restart.cfg` stay as the tests of it.

Conditions for the tickets that build the client:

- Stdin EOF or a failed write quits the app.
- One `Connection` value owns the reader thread handle, the slot and the writer queue. Nothing in the transport path is a `static` or a `OnceLock`.
- The model crate has no connection concept: a new process builds a new model with empty retained state.
- Ready is the first message in a new writer queue.
