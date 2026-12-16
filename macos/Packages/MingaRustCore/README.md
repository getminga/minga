# MingaRustCore

Swift 6 package wrapping `rust/minga-macos-core` (`libminga_macos_core.a`) via `CMingaMacosCore`.

The app uses two handles. `MingaInboundFramer` belongs to one connection's reader thread: it frames the BEAM stream, refuses an over-limit length prefix (which ends the connection), and decodes each packet into deliveries. While it holds a transaction open across packets it bounds what it retains (`rust/minga-macos-core/src/weight.rs`): the frame bytes macOS advertises to the BEAM, the command count and text Swift's staging counted, and the rows, spans, overlays, splice entries and row locators of `FrameResourcePolicy.default.staging`, counted as Swift's decoder counts them. A transaction over any of them is dropped and answered once with a terminal `resource_policy` rejection. `MingaCoreSession` is the one session on the main thread: `receive` takes those deliveries, `settleStep` settles them in wire order with Swift's content verdict as an input to each frame's commit, `chromeSnapshot` hands out the chrome the last published frame left as an immutable `MingaChromeSnapshot` (focus owner, search state, authorship, which-key, the minibuffer, the act menu, the picker with its selection and preview, the status bar with its modeline, the tasks drawer, the agent queue, agent help, the surface layout, task review with a separate identity for its nodes, completion with its selection, the hover popup with the offer the core paired with it, signature help, the float popup, the file tree with the selection the core merged into it, git status with the warnings for entries it dropped, the sidebar host, the Observatory, the diagnostics, quickfix and output drawers with the rows the core kept, pruned or appended for each and a separate identity for those rows, notifications, the edit timeline, the project home, settings, the menu bar, the extension overlays and panels, and the committed theme), `conversationSnapshot` hands out the agent conversation the same frame left as an immutable `MingaConversationSnapshot` (the agent chat, with `hasSameChat(as:)` saying whether it is the chat a previous snapshot held), `drainEffects` yields the shell effects once (an extension runtime message among them, once each in its frame's wire order and only from a published frame), `takeOutbound` yields each core-built status for the writer, and `replaceConnection` resets it for a new connection. `feedBytes` and `feedData` (bytes straight into the session) are only a test seam.

## Building and Testing

Generate the Swift protocol sources and build the Rust static library before running `swift test` (the differential test suite imports `MingaProtocol`, which requires generated files from `mix protocol.gen`):

```bash
mix protocol.gen
(cd rust && cargo build --locked --release -p minga-macos-core)
swift test --package-path macos/Packages/MingaRustCore
```

`Package.swift` configures linker search paths for `rust/target/release` and `rust/target/debug`, so `swift test` links `libminga_macos_core.a` directly without extra `-Xlinker` flags. If you build into a custom target directory, pass `-Xlinker -L<dir>` to `swift build` or `swift test`.
