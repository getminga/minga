---
name: minga-epic-runner
description: Run a Minga epic or ticket queue as a software factory. Covers the outcome and state file, parallel tickets in worktrees, briefing workers, sorting findings, and the visual look-back. Use minga-ticket-runner for one ticket.
---

# Minga Epic Runner

You orchestrate; workers build. Each child ticket goes to one worker that ships it as one PR, and your job is to keep the epic's outcome in view, decide what runs when, judge what comes back, and keep going until every child is done.

## The method

Start by writing the epic's outcome sentence (what a user can do when the whole epic ships) and the list of child tickets into a state file. Re-read it whenever a worker reports, a PR merges, or you resume after a break; in a long run it is the only thing that keeps the outcome from getting buried.

Run independent tickets in parallel, each in its own worktree, and run dependent ones in order. Give every worker a self-contained brief: the ticket number, the outcome sentence, the worktree path, the skill to follow, and what to report back. When a result comes back, check it against the outcome rather than trusting the summary. Sort every finding the same way: fix it now if it breaks the outcome or is unsafe, drop it with a note if it is outside the outcome. Do not file follow-ups for things nobody needs. Record each decision and merge in the state file so a fresh session can resume from it.

If a `software-factory` skill is installed, it has a longer version of this method. This skill only needs the summary above plus the Minga specifics below.

## Scope

The epic's scope is the child tickets it planned. Issues added to the epic later, or carrying its label, are not in scope unless the person who asked for the run adds them. Keep the state file at `tmp/epic-<N>.md` in the checkout you orchestrate from; `tmp/` is gitignored.

## Worktrees and workers

Create each ticket's worktree with `scripts/create_worktree <branch>`, one at a time, because it copies build caches and must not run while another Mix or Expert command is active in the source or target checkout. Each worker owns its ticket through the `minga-ticket-runner` skill; tell it to use that skill rather than copying its steps. A fresh worktree needs `mix native.build.support` before tests that use the parser or native helpers.

Tell each worker to hand back its tested candidate before publishing. Start the one fresh reviewer as described in `docs/agents/validation.md` and relay the verdict to the same worker. The worker fixes any blockers and waits for acceptance before opening the PR, then owns its hosted checks. Do not ask the worker to start another reviewer.

Two Minga tickets are not independent when they change the same contract: a protocol message in `docs/protocol_schema.toml`, a shared render model struct, or a keymap scope. Run those in order.

## Visual verification and look-back

When a ticket touches a visible surface, design board, design tokens, theme, or Storyboard spec, the worker renders the real macOS (and GTK4, for Rust surface tickets) frames locally, inspects AstroDark, Catppuccin Frappé, and Catppuccin Latte side by side against the design board, and passes `make pre-pr` (which verifies the Storyboard receipt against the current visual diff) before handing the candidate back for review. Skip visual rendering when no visual path changed. Do not split a generic frontend widget PR from its first real consumer without rendering the consumer's real populated payload in that widget; unit tests and `audit.py` bounds checks do not catch layout, wrapping, spacing, or color bugs. The acceptance reviewer verifies `make pre-pr` passed and checks that `Render changes` records concrete visual observations across the three themes.

After the last PR of a major ticket merges (a child that adds or reshapes a visible surface), also run `docs/recipes/visual-review.md` once against the merged revision as a final look-back across all affected scenarios, and post the result with the recipe's `comment` command on the merged PR. Sort findings like any other: fix mismatches against the board immediately, drop the rest. Nothing is filed as a follow-up.

## Rust frontend epics

For a ticket under the Rust frontend epic, point the worker at `rust/AGENTS.md` and the ticket; the rules live there, so do not retype them in the brief. Run a spec ticket before the ticket that implements against it, and give them different workers, because the implementer may not edit the spec.

- A pure-crate ticket is judged by its proofs passing and its list of assumptions not growing.
- A surface ticket is judged by every state named in its acceptance criteria being present, and anything its board shows is fixed, not dropped with a note.
- A visual look-back's findings are fixed before another surface in the same area starts.
- Nothing waits on a person. As an exception to the merge rule below, merge each PR once its required checks are green and one fresh review by an agent that did not write it has passed.

## Merging

Merge only when the request includes merging. `main` is protected, so every change goes through a PR. Confirm a merge with `gh pr view --json mergedAt`.
