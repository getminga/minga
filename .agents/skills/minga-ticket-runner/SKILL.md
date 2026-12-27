---
name: minga-ticket-runner
description: Build one Minga ticket end to end in its own worktree and deliver it as one PR that closes the ticket. Use for a single issue or to continue one existing PR. Use minga-epic-runner for an epic or a queue of tickets.
---

# Minga Ticket Runner

The job is to ship one ticket as one pull request that closes it. Skip any step that would not move the ticket toward its outcome.

## Start from the outcome

Read the ticket with `gh`, including comments and any linked PR. Find its outcome sentence, which says what the user can do when it ships. If there is none, write one and tell the person who asked for the work.

Create a worktree with `scripts/create_worktree <branch>`, or continue an existing PR in its own worktree. In a fresh worktree, run `mix native.build.support` before the first test that needs native helpers, because a test skipped for a missing binary proves nothing.

Write the outcome sentence, ticket number, and branch into `tmp/ticket.md` in the worktree (`tmp/` is gitignored). Re-read it whenever you finish a step, get a review back, or resume. In a long run the outcome gets buried under test output and findings, and this file keeps it in view.

Minga's `AGENTS.md` holds the project rules. Read it, plus the guide for any frontend you touch.

## Build the normal path first

Make the outcome work end to end on the path a user actually takes. Error handling, recovery, and unusual inputs come after that, and only as far as the outcome or the acceptance criteria need them. If the ticket touches a visible surface, read its board in `design/boards/`, `docs/design/anatomy.md`, and `docs/design/style_guide.md` before building, render the board with `python3 design/tools/storyboard/review.py board <board>` on demand, and compare your rendered AstroDark, Catppuccin Frappé, and Catppuccin Latte frames with the board PNG before you open the PR; that is a check you do while building, not an extra review round. When you hit a design choice the ticket does not settle, make it, explain it in the PR, and keep going. Ask only if the choice changes what the user gets.

Run focused local tests for the change and its direct callers, then run `make pre-pr` once before requesting acceptance review or marking the PR ready (`gh pr ready`), as described in `docs/agents/validation.md`. `make pre-pr` runs only the static checks and Storyboard receipt check whose inputs changed and skips untouched domains cleanly. Leave the broad hosted suites to CI.

When the diff touches a visible surface, design board, design tokens, theme, Semantic UI model, or Storyboard spec, run `scripts/check_storyboard --only <pattern>` on a Mac (or `PreviewHost` / `scripts/minga-drive`) once per scenario pattern the PR lists under `Render changes` (repeat `--only` in one run), or run `scripts/check_storyboard` without `--only` when changing themes, tokens, shared chrome, or the render pipeline. Visually inspect the rendered AstroDark, Catppuccin Frappé, and Catppuccin Latte PNGs side by side against their design boards (`python3 design/tools/storyboard/review.py board <board>`) before running `make pre-pr`. Skip this step when no visual path changed. Passing unit tests, structural view tests, and `audit.py` bounds checks do not prove visual layout, wrapping, spacing, iconography, or color fidelity, and generic components (`StructuredList`, `PopoverCard`, `ActMenu`) must be rendered with their target feature's real populated payload before shipping. Record concrete visual observations across the three themes under `Render changes` in the PR description.

## Rust frontend tickets

For a ticket that touches `rust/`, read `rust/AGENTS.md` first; it holds the rules, the spec rule and the checks, so the brief does not have to. Nothing waits on a person: decide a design question from the design docs and boards, then the macOS app, record it in the PR, and go on.

- A pure-crate ticket (`minga-wire`, `minga-model`) is judged by its proofs passing and its list of assumptions not growing. Do not edit a spec, proof or reference model in the same PR as the code it checks; the required job "Spec and code stay apart" fails it.
- A surface ticket is judged by every state named in its acceptance criteria being present. Anything its board shows is fixed in the PR, not dropped with a note.
- The Storyboard step above is macOS only. A Rust surface ticket renders each state its criteria name in the GTK window and compares it with the board instead.
- For this work, and as an exception to the merge rule below, merge once the required checks are green and one fresh review by an agent that did not write the change has passed.

## One review, then decide each finding

When the outcome works and focused checks pass, get one fresh acceptance review before publishing, as described in `docs/agents/validation.md`. If you own the ticket session, start the reviewer yourself. If an orchestrator assigned the ticket, hand back the worktree, outcome, tested candidate and check results, then wait for the orchestrator's review verdict. Sort findings by what they affect:

- It breaks the outcome on a path the feature uses, or it is unsafe: fix it now, with a regression test.
- It is real but outside the outcome: drop it, with a line in the PR.
- It is a recurring pattern worth cleaning up: note it in the PR.

A user-visible bug you confirm on `main`, whether the reviewer found it or your own work turned it up, is not a finding to drop. Don't fix it in this PR unless it is the ticket's outcome. File it as a GitHub issue labelled `triage`, after searching open issues for a duplicate: the bug and how to reproduce it, with no epic or tracker link. Name the issue in the PR and in your report. No runner picks up a `triage` issue; it becomes work only when the owner removes the label, or the owner closes it.

## Failures your diff did not cause

Do not skip a failing check because your diff did not cause it. Follow `AGENTS.md`: reproduce it on `main`, then land a small fix as a separate commit in the same PR. If you cannot make that fix, report the command and reproduction as a delivery blocker rather than treating the check as passed.

## Deliver

Open one PR that says `Closes #N` and gives the outcome, the changes, the checks, and the dropped findings. When the PR changes GUI visuals, verify the affected renders locally and list moved Storyboard scenarios under `Render changes` (do not block on attaching screenshots to GitHub). If you push before local validation and review are finished, open it as a draft (`gh pr create --draft`) and run `gh pr ready` only when ready for the full CI gate.

Watch CI on the PR head. When a job fails, read its log, fix the cause, and push. Merge only when the request includes merging; green CI alone is not permission.

Report the PR, the `triage` issues you filed, and anything else that needs a decision.
