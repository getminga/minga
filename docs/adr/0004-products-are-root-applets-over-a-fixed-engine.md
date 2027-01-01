# ADR-0004: Minga is a programmable editor with shared definitions

**Status:** Accepted product and release direction in [#3542](https://github.com/getminga/minga/issues/3542), clarified by the self-extension goal in [#6734](https://github.com/getminga/minga/issues/6734). Supersedes the 2026-11-03 decision at this path. This decision does not approve a production restricted live-source contract.

## Why this decision changed

Minga must let engineers improve their working environment without turning each customization into a fork of the editor. The previous decision made a neutral product host, a separate Chat product, fresh executable module names for every revision and deferred Go rendering prerequisites for that goal. Those mechanisms are no longer the approved direction.

The product is a programmable editor. Core features ship as working defaults, not as the limits of what a user can build. Where a core feature makes a user-facing policy or composition decision, the goal is for users to be able to inspect it and use trusted Elixir to customize, compose or replace it in their own setup. Existing editor services may stay as they are until a real customization exposes a decision that user code cannot reach. A coupling count, namespace rewrite or second application does not prove that customization works.

[#3542](https://github.com/getminga/minga/issues/3542) defines the full v0.1.0 outcome. The requirements below describe that accepted outcome, not an inventory of features that already ship.

## Two ways to develop the environment

1. **Customize Minga:** inspect and reuse the installed capabilities, author the behavior in trusted `config.exs` or a local extension, and try it through the applicable activation path. For eligible live definitions, Save attempts activation and Keep retains a useful definition. Local customization does not require a fork, native rebuild, pull request or upstream approval.
2. **Develop Minga itself:** when a real customization needs a decision that user code cannot reach, add the smallest reusable host capability through ordinary source changes, tests, builds and a pull request. That is work for Minga contributors, not another step for the extension author. It does not imply that arbitrary native, dependency or engine code hot-reloads.

Test the design as the user intended it. In [#6728](https://github.com/getminga/minga/issues/6728), the user-authored Notebook outline belongs on the right with File Tree on the left. After an unsaved edit, selecting a heading in that outline must still navigate to the intended heading without saving the document or displacing File Tree. A built-in Notebook feature or a panel substitute would not prove that the placement decision is programmable. When the host exposes that decision, retry the design on an installed build and record the next concrete limitation. If the operation already exists but the author cannot find it, fix discovery instead of adding another API.

The release workload exercises both paths. An engineer uses Minga's real editor and built-in agent to develop a reusable interactive graph component, inspect and edit source, steer architecture, request independent adversarial reviews, inspect actual checks and prepare the PR. During that work, the agent authors a meaningful review-workflow and interface improvement, Keeps it, restarts or reopens it, and reuses it on a different change without regenerating its definition. The graph capability must be merged into the release candidate, not left only in the demonstration PR.

The workflow must control actual review/check behavior. Prompt wording, a decorative dashboard, a static graph picture or a supplied completed application does not satisfy the promise. Existing build tools, Git and a browser remain usable; Minga does not need replacements for them.

The main conversation and one retained editor group stay independently usable while task-local views are created, changed, hidden and reopened. Inspecting a worker must not retarget the main conversation, lose its reading position or discard an unsent draft. Supported authored text inputs offer Vim and CUA; chat sends on ↩ like a chat input while a Vim composer keeps Vim editing (#5242, with `:chat_enter_sends` to opt out), help uses active bindings and native OS dialogs remain native.

## Keep the existing authorities

Programmability changes policy and composition through supported contracts. It does not create a second owner for facts Minga already owns.

| Owner | Responsibility that remains authoritative |
|---|---|
| Buffer, document and history owners | Canonical text, edits, undo, revisions, selection and editing semantics. A view over a document edits that document, not a competing task database. Rebuildable indexes are allowed. |
| Agent, Session, tool and permission owners | Conversations, admitted turns, execution, cancellation, permissions and observed execution evidence. Authored UI does not gain its own scheduler, conversation store or execution journal. |
| Authored workflow policy | Context selection, delegation, check/review strategy and the domain decision that work is ready, using actual correlated outcomes from existing execution owners. |
| Proposed definition/admission owner | Shared source identity, trusted snapshots, namespace ownership, installed revision and bounded activation. This is not an all-instance migration transaction. |
| Application/record owner, where needed | Domain state not already owned by documents or runtime resources, named transitions, independent instance upgrades and truthful per-record persistence. Not a process per visual widget or Editor-generation state. |
| Composition and native presentation owners | Stable structure, bindings, action offers and semantic focus upstream; measurement, drawing, accessibility, native input and discardable presentation in each client. |

When a core feature and an authored replacement need the same capability, use the same supported contract for both. For example, an authored review workflow can choose what to check, but it does not replace the job scheduler or permission owner. For layout, trusted Elixir can choose the structure and placement of exposed surfaces through the BEAM; native frontends measure, render and report input. Session lifecycle, arbitrary native code and permission enforcement do not become dynamically replaceable as a consequence.

Preserve [ADR-0001](0001-frontend-owns-row-fit.md), [ADR-0002](0002-editor-state-transitions-have-explicit-owners.md) and [ADR-0003](0003-extension-code-updates-require-a-new-vm-generation.md). The BEAM remains the semantic authority. Frontends report measurements and row fit; the BEAM must not derive row counts from pixel math or line spacing. Resident models and stable identities remain the navigation contract, with only discardable local presentation in frontends.

When a surface moves into shared composition, delete its superseded placement, visibility and input-routing authority. Do not leave two writable layout or input paths. Preserve canonical parser and native input owners rather than removing them to obtain a neutral host.

## Save source, then report activation separately

A shared definition has one current executable revision. Named extensions are shared across instances, with local instance data and settings. Saving an improvement must not silently fork its code for each workspace or keep historical executables permanently pinned per instance. Explicit variants remain possible.

An ordinary Save attempts one immutable source-unit snapshot. A grouped save has explicit membership and begin/complete/abort ownership; completion attempts exactly one snapshot. An interrupted group stays visibly pending or aborted, never inferred complete from elapsed time. Source-save success and activation success are separate outcomes. There is no additional Apply command for every revision.

Preparation, including compilation, requires an explicit revocable session grant as well as installation authority. The grant identifies the source unit, editing/execution scope and attribution. Check it before preparation and again before installation/publication, without prompting for every saved revision within its scope. Revocation closes new admission; it does not undo prior effects.

Trusted Elixir runs with OS-user privileges, including during disposable compilation. This is not a sandbox. Supported inspection and execution APIs still carry explicit permitted subjects: access to shared source is not permission to include unrelated workspaces' private content. Those API rules are not OS-level containment of full-trust code.

Keep makes useful source discoverable in future sessions, tabs and workspaces. It does not copy private task data or implicitly install an autostart policy. Preserve readable source and original instance data when code is missing or incompatible. Demonstrate missing-source inspection, restart/reopen and live authoring separately. Historical extension API compatibility is not promised, but wire negotiation and schema identification remain necessary for safe decoding.

Other Minga OS processes adopt shared-source changes by explicit reload or a later start, not a synchronized global hot update. An older process must not overwrite newer incompatible stored state.

## Definition, instance and record have different outcomes

Coupling source activation to every dormant saved record would make one incompatible instance block all users of a shared definition. The accepted contract separates those decisions.

| Operation | Required outcome |
|---|---|
| Definition activation | Admit one coherent current shared revision. Account for active executable consumers, in-flight work and publication, not an inventory and migration of every dormant record. |
| Instance upgrade | On open or use, upgrade that instance's data under the current definition. A failure preserves its original source/data and reports unavailability without reverting the shared definition or blocking unrelated instances. Do not silently reinitialize it. |
| Record commit | Report committed, conflict, definite failure or uncertain settlement truthfully. Identify the record, expected stored revision/schema, producing definition revision and operation identity; reject stale writers across Minga OS processes. |

A preparation or admission failure is not an instance-upgrade failure. Rejected candidates need a proved unchanged or restored accepted executable artifact before callbacks reopen; an uncertain restoration or interrupted authority must not be reported as successful activation. No force purge may be used to make replacement progress.

Source replacement must reconcile or fence active migration callbacks and pending writes without involving dormant records. An unavailable instance still accepts host-owned settlement evidence. An uncertain write stays uncertain until reconciled; do not claim rollback or automatically replay an uncertain external operation. Executable restoration cannot undo compilation or external effects; the supported definition-validation contract must be effect-free.

## What R0 establishes, and what remains a gate

The merged [R0 investigation](https://github.com/getminga/minga/blob/main/docs/investigations/3547_live_definition.md) demonstrates a bounded stable-name replacement sequence with helper-dependent calls, rejected-candidate restoration and independent instance failure/recovery. All four admission-owner interruption schedules remain explicitly unavailable. The fixture does not demonstrate automatic production recovery, arbitrary-source confinement, durable storage, grants, grouped Save, packaged compilation or native interaction.

That evidence enables the next restricted-source specification, not a production loader. ADR-0003 still requires a new VM generation for arbitrary extension code and dependency updates. Its restricted-API exit clause needs a separately reviewed boundary and real proof; this document grants no global loader exemption.

The candidate lanes in #3542 retain their own promotion contracts:

- **B0/L0:** specify the eligible source family, complete namespace inventory and admission owner, trusted preparation, grants/revocation, grouped Save, bounded callback/drain behavior, installer lifetime, restoration and publication authority before production implementation.
- **S0/S1/K0:** specify independent instance envelopes, per-record concurrency, durable commit/fencing, restart reconciliation, settlement after instance failure and retained-source discovery/reuse. Do not reuse the superseded all-record transaction.
- **D0/W0:** provide scoped capability/source discovery and an execution-facing check-plus-independent-review seam through the existing runtime. Results identify the assessed source/worktree revision; idleness, session handles and text are not completion evidence. Closing a view does not end admitted work. Stop closes new dependent-work admission before targeted cancellation; cancellation is not undo. Restart restores data without automatically resuming uncertain work.
- **H0/H1:** prove shared placement and input ownership through actual native interaction while preserving the retained editor and main conversation. Remove old authorities at cutover.
- **X0:** demonstrate real graph development and the agent-authored, kept review-workflow/UI improvement reused on a second change in the Swift frontend, as required by [#6570](https://github.com/getminga/minga/issues/6570) and [#6553](https://github.com/getminga/minga/issues/6553). Other clients have their own qualification requirements under #3542.
- **REL0/REL1:** qualify installed candidate artifacts without a source checkout or build caches, including provider access, editing, parser/helpers, live preparation and retained-source reuse. Development builds are not packaged-runtime proof.

Retain the canonical [runtime recovery gate #3441](https://github.com/getminga/minga/issues/3441), [delegation gate #3442](https://github.com/getminga/minga/issues/3442) and [real workspace gate #3454](https://github.com/getminga/minga/issues/3454), including their approved dependencies. Required bounded TLA+/PlusCal models and implementation-linked regressions belong at the affected admission, record, workflow and composition protocols. Model checking does not replace actual loader, filesystem, process or native evidence.

## Language and frontend direction

Elixir/BEAM remains the programmable editor and agent core. Swift and Metal provide native macOS presentation, input and accessibility; Rust and GTK4 provide the native Linux frontend. Both use the shared protocol, with Rust code handling the wire and committed frame state. The repository's Rust workspace also supplies the tree-sitter parser and process helpers. See [Architecture](../ARCHITECTURE.md) for the current boundaries.

A shared authored surface must keep the same targets, actions and editor semantics across the required clients. It can use platform-native presentation, but must not require the author to maintain separate Swift and GTK implementations.

A real release consumer and a tested contract justify a required capability. There is no mandatory two-catalog-consumer prerequisite. A prebuilt factory board, universal workflow/effect interpreter, second long-lived authoring BEAM, automatic source forks and default webview escape hatch are not the implementation plan.

## Release checkpoint

Live authoring, composition, Keep, independent upgrades and second-change reuse remain inside the full v0.1.0 scope. The release qualification in [#3542](https://github.com/getminga/minga/issues/3542) names the supported artifacts and installed-build evidence. This ADR does not add a release target, broaden that scope or authorize publication.

Freeze an exact candidate with assets/checksums, toolchains, channel side effects, evidence and limitations. The current execution grant stops before creating or pushing any release tag or publishing any release, including a prerelease. Publication requires explicit candidate approval; post-v0.1 work requires a separate scope decision.
