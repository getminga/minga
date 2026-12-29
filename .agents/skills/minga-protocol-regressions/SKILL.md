---
name: minga-protocol-regressions
description: Runs parallel discovery for formal verification gaps across Minga, backfills tests from existing TLA+ counterexamples, and carries new models through to implementation coverage. Use even when no bug or subsystem is named.
---

# Turn protocol counterexamples into regression tests

Read `docs/agents/protocol-models.md` for the model checks, the spec/code split, and the test handoff. Read `docs/agents/testing.md` before writing tests. The goal is an executable test of the real protocol, not another successful TLC run.

## Route a discovery pass across Minga

When asked for discovery without a named subsystem, the coordinator reads `docs/agents/code-organization.md` and maps the current `specs/*/sources.txt` to the areas below. Dispatch one read-only agent per area in a single parallel batch. Narrow to the relevant areas if the user names a workflow or guarantee. If the user already names a protocol, inspect it directly rather than dispatching a broad audit.

- **Input and language services:** Follow commands across focus and mode changes, queued input, parser and language server requests, and worker restarts. Start at `MingaEditor.Input`, `Minga.Mode`, `Minga.Parser`, and `Minga.LSP`. Own whether a command or reply is still valid when it arrives.
- **Buffers, files, and recovery:** Follow edits across `Minga.Buffer.Process`, session and swap persistence, autosave, outside file changes, and reopen. Own what survives on disk and which edits may still land, including agent edits once submitted to the buffer.
- **Rendering and native frontends:** Follow publication, acknowledgements, reconnect, scroll reconciliation, and surface actions across the renderer, frontend transport, Swift, and Rust. Own what the frontend may present or act on while its view of editor state is behind.
- **Agent execution and clients:** Follow turns, tool admission and completion, cancellation, checkpoints, and client reconnects across `MingaAgent` sessions, providers, tools, and gateway. Own what a turn or client is still authorized to do, and what can be resumed without repeating an effect.
- **Project and workspace lifecycle:** Follow project switching and teardown across `Minga.Project`, editor workspace and session orchestration, and in-flight project work. Own which workspace receives late completions after a switch or close. Leave individual buffer durability and parser reply validity to their respective areas.

Give each agent the same brief, with its area and the existing models that touch it:
> Find at most two user-visible guarantees in this area that depend on event order. No reported bug is required. For each candidate, cite the implementation paths and show exactly how one event can change state the other event relies on. Give two plausible orders and identify the distinct state, decision, or user-visible result that existing coverage misses. A missing combination of individually tested events, or a larger bound, is not evidence on its own. If you cannot show a credible interaction, recommend no new check. Otherwise recommend the cheapest useful check. If it is a model, state the smallest useful boundary and its first property. Do not edit files or run checks in this pass.

The coordinator checks the cited paths before ranking a candidate. Reject combinations that exercise the same decisions as existing checks, or whose events cannot affect one another's outcome. Merge duplicate findings by the guarantee at stake and assign cross-area candidates to its owner. Return at most three candidates that clear the evidence bar. If none does, report that no new check is justified. Discovery ends with a recommendation, not a set of new specs.

## Backfill an existing model

1. Start with the named protocol and its existing `bugs/` and `findings/` configs. Use the action table and `sources.txt` to locate the implementation, then look for tests that already force the relevant ordering. Prioritize historical bugs and user-visible guarantees; do not turn every model variant into a test.
2. For each uncovered case you select, read or reproduce the counterexample. Record the starting state, the precise order the test must force, and the observable result. Check each step against current code. Distinguish a historical bug from a live divergence or a modeling mistake. If the case is already covered, cite the test and explain what ordering it forces.
3. Write and run focused tests at the cheapest layer that exercises the real rule. Synchronize explicitly, not with sleeps. When feasible, verify that the test fails with the old behavior and passes with the fix in place. If you uncover a live divergence, report it and fix it only if the requested scope includes implementation fixes. Do not weaken the test to make it pass.

## Start from a new or changed model

Model the intended contract and state its bounds and scheduling assumptions. Run the main config and relevant `checks/` slices. For critical races, use negative controls and confirm that TLC finds the named violation for the intended reason. Follow the guide's spec-first PR split: hand off the traces in the implementation ticket's Developer Notes, then have a different author write and run the implementation tests against the merged model. For a backfill from an unchanged model, skip the spec PR.

Report the model configs and implementation tests you actually ran, which cases were already covered, and which selected cases still lack a passing implementation test. Do not count a trace or a test plan as implementation coverage.
