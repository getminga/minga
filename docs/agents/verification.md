# Core verification matrix

Start with the guarantee you need. Lean checks all finite traces admitted by the stated model, not the Elixir implementation. TLC checks the [protocol models](protocol-models.md) within each configuration's bounds. The executable tests check how the real implementations behave on generated traces and fixed examples.

| What must hold | Where to check it | What the check covers |
| --- | --- | --- |
| A write cannot replace unsaved work | [RevisionReview.lean](../../test/minga/buffer/lean/RevisionReview.lean), [live edits](../../specs/live-edits/), [StreamData file model](../../test/minga/buffer/live_edits_model_test.exs) | A full read names a source, generation where applicable, and bytes. A stale proposal fails before admission. Ordinary unsaved edits park an otherwise admissible write. Held swap recovery text refuses it instead. After a save or reload a replacement still needs matching bytes, while a targeted edit can apply to a unique matching region. The Lean model treats token equality as equality of its inputs and models one exact splice at a time. |
| Review decisions keep the other marks valid | [RevisionReview.lean](../../test/minga/buffer/lean/RevisionReview.lean), [undo history properties](../../test/minga/buffer/undo_history_test.exs), [review rejection](../../specs/live-edits/checks/review-buffer-reject.cfg) | The proof projects visible runs and deletion sites after arbitrary decisions on whole review units. Live text spans must be ordered and disjoint. A deletion site is a point, not a second live span. The file model checks both orders of two independent Unicode replacements and compares version, sequence, disk, attribution and pending byte spans after each command. |
| Cursor and selection stay inside the document | [CursorBounds.lean](../../test/minga/buffer/lean/CursorBounds.lean), [cursor laws](../../test/minga/buffer/cursor_laws.exs) | The document is a byte gap buffer. The proof separates raw byte offsets, CRLF-aware row bounds, caret placement and display columns. UTF-8 preservation needs valid input and scalar-aligned cuts for unchecked edits. The model assumes the host supplies the grapheme segmentation. |
| The user can leave a partial command | [ModalFSM](../../specs/modal-fsm/ModalFSM.cfg), [editor traces](../../test/minga_editor/input/modal_sequences_test.exs) | TLC checks recovery to Normal within bounded counts, leader depth and overlays. Generated key traces exercise Normal, Insert, Visual, CUA and the Space leader in the headless editor. |
| Killing an owner does not leave its work active | [Supervised recovery](../../test/minga/supervised_recovery_test.exs) | StreamData interleaves four in-flight operations. The test checks buffer reopen from swap, LSP restart, MCP reacquisition and agent restart, including owned ports, registry entries, cancellation flags and ETS keys. It does not assume every supervisor automatically restarts a killed process. |
| Both frontends interpret the same bytes | [Round-trip driver](../../test/minga/protocol/roundtrip_fuzz.exs), [Rust peer](../../rust/minga-wire/src/golden_tests/roundtrip.rs), [frame protocol](../../specs/frame-protocol/FrameProtocol.cfg) | The driver sends packet streams both ways through the shared Rust codec. Golden values cover the opcode inventory. Generated cases vary payloads, lengths, packet grouping and malformed input. Rust re-encodes inbound commands only where it implements an encoder. Swift uses the Rust library through its native interface. |
| An incremental tree agrees with a fresh parse | [Parser differential tests](../../rust/minga-parser/src/port/tests/incremental.rs), [parser lifecycle](../../specs/parser-lifecycle/ParserLifecycle.cfg) | The Rust tests compare source, tree structure and ranges after generated batches in Elixir, JSON and Rust. The lifecycle model covers delivery, query revisions and recovery, not grammar correctness. |
| Public event types describe the decoded messages | [Event contracts](../../test/minga/protocol/event_contract_test.exs), [golden tests](../../test/minga/protocol/golden_messages_test.exs) | The contract check compares event tags and arities, including the shared parser subset and GUI actions. Golden checks compare fields. Dialyzer checks calls across opaque queue boundaries. None of these proves that every downstream Elixir handler is exhaustive. |

## From a counterexample to an implementation test

`scripts/tlc --quick --all` checks each main configuration and requires every example in `bugs/` and `findings/` to violate its named property. A passing counterexample check means TLC caught the specified failure, not that the current product has it. `scripts/tlc --all` adds the other bounded configurations under `checks/`. Compare the event order with the corresponding implementation test before diagnosing a regression.

| Model | What to check in the implementation |
| --- | --- |
| `live-edits` | [Park two writes](../../test/minga/buffer/minga_wait_test.exs), replace or duplicate the first target on disk, then reload. Refuse the first write and still run the second. Rejecting it must restore exactly the outside text. |
| `agent-session-lifecycle`, `agent-turn` | [Stop before notice delivery](../../test/minga_agent/session_job_notice_test.exs) and reload twice. Check the completed job reaches the provider once. [An admitted write racing Stop](../../test/minga_agent/session/native_execution_receipt_test.exs) must leave the actual execution receipt. |
| `parser-key-order`, `parser-lifecycle`, `modal-fsm` | [Undo while a selection reply is outstanding](../../test/minga_editor/commands/parser_order_test.exs) restores the version but not the right to publish. [Parser metadata](../../test/minga/parser/parse_sync_test.exs) must belong to the producing parse. [Focus ownership](../../test/minga_editor/focus_owner_test.exs) must follow the visible surface. |
| `surface-revisions`, `frame-protocol` | [A reordered sidebar](../../test/minga_editor/renderer/category2_revision_gating_test.exs) must reject a delayed visit to a reused row number. [Frame settlement](../../test/minga_editor/renderer/server_test.exs) must not grant credit for an old acknowledgement. |
| `remote-activation` | [Retire an attachment](../../test/minga/distribution/remote_session_e2e_test.exs) without retiring the next driver. [Acknowledging an earlier draft](../../test/minga_editor/agent/draft_save_test.exs) does not save newer typing. These cases do not establish bounded network progress. |
| `scroll` | Restore a pending wrapped continuation after widening and narrowing before acknowledgement in [Swift](../../macos/Tests/MingaTests/ContentViewTests.swift) and [GTK](../../rust/minga-gtk/src/shell/scroll/tests.rs). |
| `macos-core-lifecycle` | [Core lifecycle tests](../../macos/Tests/MingaTests/EditorCoreLifecycleTests.swift) distinguish approved exits from transport failure and retire old deadlines. See the [four modeled races](../../specs/macos-core-lifecycle/README.md) for the limits of those tests. |
| `modeline-flush`, `presentation-scheduler`, `compositor-timing` | [Request another flush during a flush](../../macos/Tests/MingaTests/SwiftUIViewTests.swift). [Renderer tests](../../macos/Tests/MingaTests/NativeRenderResourcesTests.swift) exercise refusal, retry and display ordering. No deterministic test here establishes a compositor deadline. |

Run `elixir scripts/lynx/check.exs` after compiling the test environment for the Lean law suite. [Rust proofs](../../rust/proofs/README.md) describe the coverage and trust assumptions of `rust/proofs/check aeneas` and the Linux-only `rust/proofs/check anneal` canary.

## Reproducing a failure

Keep the seed from a failing run. In a fresh checkout build the native helpers first. The two Lean files use the pinned toolchain and `Std` and also run in the repository's law suite.

```sh
mix native.build.support
lean -DwarningAsError=true test/minga/buffer/lean/RevisionReview.lean
lean -DwarningAsError=true test/minga/buffer/lean/CursorBounds.lean
mix test.debug --seed 1729 test/minga/buffer/live_edits_model_test.exs test/minga/supervised_recovery_test.exs test/minga_editor/input/modal_sequences_test.exs test/minga/protocol/event_contract_test.exs
MIX_ENV=test MINGA_WIRE_FUZZ_SEED=1426291 mix run --no-start test/minga/protocol/roundtrip_fuzz.exs
(cd rust && cargo test --locked -p minga-parser --lib port::tests::incremental::)
scripts/tlc live-edits --config specs/live-edits/checks/review-buffer-reject.cfg
```

When investigating a stale write, compare the read token to the current file, not the last sequence number. Undo can restore an earlier content version and its token. The change sequence still advances, so it orders observations even when the text returns to an earlier state. See [Live edits](../adr/0012-live-edits.md) for the admission and review rules.
