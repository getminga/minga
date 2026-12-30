# Local Validation and the Hosted Merge Gate

What to run before opening a PR, what CI owns, and how acceptance review works. `AGENTS.md` summarizes the rules. This guide covers how to handle test failures and worktrees.

## Local validation and hosted merge gate

**Before opening or marking a PR ready (`gh pr ready`):** review your own diff, run focused tests for the changed behavior and its direct callers, and run `make pre-pr` once (rerun it only after changing code). `make pre-pr` (`scripts/pre_pr_check`) checks `scripts/check_spec_code_paths.py` against the merge-base and uses the shared path rules in `scripts/lib/changed_files.sh` and `scripts/lib/visual_receipt.py` to run only the applicable checks and skip untouched domains: `scripts/lint fast` for Elixir or site changes, `cargo fmt --check` and `cargo clippy --locked --workspace --all-targets -- -D warnings` for non-doc Rust or schema/token generator changes, and verification of a fresh `_build/storyboard/receipt.json` for visual changes. Run `scripts/pre_pr_check --plan` to inspect which checks apply to the current branch without running them.

Treat the visual path list in `scripts/lib/visual_receipt.py` as a minimum: if your diff changes visible output through a file outside that list, still run the visual check. For visible changes, run [Storyboard locally on a Mac](../design/storyboard.md#run-storyboard-on-a-mac) (`scripts/check_storyboard --only <pattern>` for targeted scenarios, or `scripts/check_storyboard` without `--only` for full-suite inputs such as design tokens, themes, anatomy/style docs, `ContentView.swift`, shared chrome, fonts, or the render pipeline), render the target board with `python3 design/tools/storyboard/review.py board <board>`, and inspect AstroDark, Catppuccin Frappé, and Catppuccin Latte side by side against the board once before `make pre-pr`. Skip this step when nothing visible changed. `scripts/check_storyboard` writes `_build/storyboard/receipt.json` with a fingerprint of the changed visual files and the `--only` patterns used (unless `--skip-build` is passed, which is for fast iteration only and does not issue a pre-PR receipt); editing a visual file invalidates the receipt, and `make pre-pr` rejects filtered `--only` receipts whenever a full-suite visual input changed. Unit tests, structural view tests, and `audit.py` bounds checks do not prove visual layout, wrapping, spacing, iconography, or color fidelity, and generic frontend components (`StructuredList`, `PopoverCard`, `ActMenu`) must be visually rendered with the real populated payload of their target feature before shipping. Record moved scenarios and concrete visual observations across all three themes under `Render changes` in the PR description.

Fix known failures before publishing. For touched `.ex` files, check that public functions have `@spec`, modules have `@moduledoc`, and required struct fields have `@enforce_keys`. Run `cargo test --locked --workspace` when `.rs` files change.

A pull request does not change a spec (`specs/`, `rust/proofs/`, `rust/reference/`) and the Elixir, Rust or Swift code that spec checks; the required job "Spec and code stay apart" fails it. The same job treats the cross-language golden fixtures as a spec for every file under `rust/`, except the generated sources and the golden lists in `rust/minga-wire/src/golden_tests.rs`; `rust/AGENTS.md` lists the files that make up that spec. Run `python3 scripts/check_spec_code_paths.py --base origin/main` to see the result locally. Rust frontend tickets also follow the checks in `rust/AGENTS.md`.

In a fresh worktree, run `mix native.build.support` before the first test that needs the parser or native helpers. Rebuild when the native inputs or toolchain change. A test skipped because a binary is missing is not coverage.

**Ordering:** run focused checks, then request acceptance review before starting any optional full local suite. Publish the reviewed candidate so hosted CI can run. `make done` is optional for reproducing integration failures or investigating broader risk, not a prerequisite to review, commit, or push.

**Before merging:** verify acceptance and all required hosted checks on the exact PR head. Keep the applicable local frontend and visual evidence with the PR. A green local run or checks from an earlier head do not substitute for hosted results. Do not repeat acceptance review on an unchanged diff.

In a coordinated queue, run independent tickets in parallel in separate worktrees. Wait for prerequisites to merge before starting dependent work. Once a candidate has been reviewed and published, leave it alone unless a check or reviewer finds a blocker.

`make lint` runs the local Elixir static checks (`scripts/lint fast`) without the test suite, and `make pre-pr` runs it automatically whenever Elixir or site paths changed. It reports each stage independently, with logs for failures and for compile warnings. Dialyzer and Reach are skipped if compilation fails. Branches with no Elixir-relevant changes skip the compile chain, Reach, and ExDNA. The gate requires the Elixir version pinned in `.tool-versions`.

`make done` runs the fast lint stages first, then runs `mix test.llm` alongside any applicable site and macOS checks. Use `scripts/lint --serial done` if you want those checks to run one at a time. When any file under `macos/` or `docs/protocol_schema.toml` changed, the native runner builds the shipping Debug app and the test bundles together, so there is no separate `mix swift.build` pass. Lint, changed-file Credo, and the Swift gate share one change detector: branch changes against the merge-base with `main`, staged changes, unstaged changes, and untracked files. Set `CREDO_CHANGED_BASE_REF` to compare against another base. The Swift stage reports a skip reason when no macOS input changed or `xcodebuild` is unavailable. Build and test failures retain the build log, test logs, and any xcresult bundles in a printed temporary directory. Set `MINGA_DONE_DIR` to choose that directory (use a fresh directory for each run).

**Leave the broad checks to CI by default.** Use `make lint.full`, classic Dialyzer, full strict Credo, or Reach smells locally only to reproduce a corresponding CI failure or investigate a specific risk. Use `mix test.llm` for a local non-heavy suite with a compact failure report.

**Expected one-time costs, do not interrupt them:** changing `mix.exs` or `mix.lock` forces a full recompile (about 60s); a `mix.lock` or toolchain change also cold-starts incremental Dialyzer (about 3 minutes). Run `mix codegen` after changing the protocol schema, language aliases, design tokens (`docs/design_tokens.toml`), or generator code, and commit the changed generated sources. Ordinary Elixir compilation does not generate these sources. Two Elixir installs on `PATH` (for example Homebrew ahead of asdf) make every shell switch a full recompile; the toolchain must be the one in `.tool-versions`.

**Protocol coverage across languages:** the BEAM's encoders and every frontend decoder meet at the golden fixtures in `test/fixtures/protocol_golden/`. When you touch the protocol schema or a `Minga.Frontend.Adapter.GUI` encoder, run the ExUnit encoder tests under `test/minga/frontend/adapter/gui/`, then `(cd rust && cargo test --locked -p minga-wire -p minga-macos-core)`: minga-wire's golden tests prove the decoders, and `minga-macos-core`'s committed-state golden tests prove what the macOS core commits from each fixture. There is no Swift decoder or Swift protocol harness to rebuild.

**First diff before advisors.** When a ticket has Developer Notes or clear acceptance criteria, implement the first working diff before calling advisory subagents unless there is a hard trigger: unresolved architecture choice, unclear test layer for risky behavior, security/privacy boundary, cross-platform contract decision, or the user explicitly asks for upfront advice. Before any pre-implementation advisory call, write: `Pre-implementation advisor needed because: ...`. If you cannot give a concrete hard-trigger reason, skip the subagent and implement first.

**Elixir craftsmanship.** Use the [Minga Elixir review skill](../../.agents/skills/minga-elixir-review/SKILL.md) as part of the same review when `.ex` or `.exs` files change. Craftsmanship advice alone does not block a merge. It does not require another reviewer or CI job.

**Before opening a PR: one acceptance reviewer, one verdict.** After focused checks pass, the session running a single ticket starts a fresh `reviewer` (or a general-purpose subagent if `reviewer` is unavailable). In a coordinated queue, the orchestrator starts that reviewer after the worker hands back its tested candidate, so the worker does not need to spawn a reviewer. Pass the worktree, comparison base, tested commit or working-tree diff, and check results. Give the reviewer a brief like this:

```text
Review the focused checks and the diff for this pull request. Ticket: #{N}. Outcome: {the ticket's outcome sentence}. Compare BASE_SHA to HEAD_SHA, or to the working tree if uncommitted, including new files. Report correctness gaps on the paths the outcome uses, and skip style.
```

Use the PR's actual comparison base, not the name of an unrelated or stale local branch. For a published PR, give the reviewer its exact head SHA.

The reviewer verifies acceptance criteria, hard project rules, validation evidence (including a passing `make pre-pr` run and, when visual files changed, concrete side-by-side theme observations in `Render changes`), and merge safety. It should not be used after every fresh-eyes fix, every amend, every rebase, or every small cleanup. If it returns BLOCKED, fix the listed blockers. The session that started the review, either the orchestrator or the standalone ticket owner, requests one targeted re-review limited to those blockers. Do not request another broad review unless the fix materially changes architecture, API contract, security surface, data model, or acceptance scope.

Reviewer must not block solely because `test-advisor` was not consulted when Developer Notes, acceptance criteria, or nearby tests already prescribe a reasonable test strategy. Block for missing coverage, weak tests, failing validation, unsafe behavior, or explicit hard project gates, not missing advisory evidence.

## Handling test failures

When a test fails, you have exactly two options:
1. **Fix the code** so the test passes.
2. **Fix the test** if it's genuinely wrong (outdated assertion, testing removed behavior).

You do NOT have the option to:
- Claim the failure is "flaky" and move on. If it's flaky, fix the flakiness.
- Claim "not caused by my changes." If it fails on your branch, it's your problem. Prove it by running the test on `main` if you believe it's pre-existing.
- Re-run and hope it passes. If it failed once, understand why before re-running.
- Treat a passing focused check as a substitute for a required hosted check.

A failure your diff did not cause is still a delivery blocker. Reproduce it on `main`, then fix it in a separate commit in the same PR when the fix is small and you are authorized to make it. Do not open another PR or file a follow-up issue. If the fix is large or your harness or permissions prevent it, stop and report the reproduction to the owner so someone authorized can resolve it. Do not publish a new revision as ready or bypass the failing check.

## Worktree setup and cleanup

All feature branches use git worktrees. This keeps the main checkout clean and lets multiple agent sessions work on different features concurrently without stepping on each other.

**Starting work:**

1. Create the worktree and branch with the helper script:
   ```bash
   scripts/create_worktree <branch-name>
   ```
   A new branch starts from the latest `origin/main` (the helper fetches first), so it never starts from a stale local `main`.
2. Do all work inside the created worktree under `../minga-worktrees/`. The agent's working directory must be set to the worktree, not the main checkout.
3. The helper clones compatible build caches. See [Worktree build caches](#worktree-build-caches) for what it copies and how to rebuild when it skips the clone.
4. Run the helper from any Minga checkout, but only when no Mix or Expert command is active in the source checkout, the primary checkout, or target worktree. Cloning build caches while they are being written can produce confusing compile, Dialyzer, or Expert failures.
5. Local macOS `xcodebuild` runs (`scripts/test_macos_unit`, Storyboard `PreviewHost`, `scripts/preview_capture.py`, and `mix swift.build`) share `macos/DerivedData`, disable compiler indexing (`COMPILER_INDEX_STORE_ENABLE=NO`), cap `-jobs` to the Mac's performance core count on P+E Apple Silicon, serialize overlapping `xcodebuild` runs across worktrees with a lockfile at `${XDG_CACHE_HOME:-$HOME/.cache}/minga/xcodebuild.lock`, and enable Xcode's content-addressed compilation cache at `${XDG_CACHE_HOME:-$HOME/.cache}/minga/xcode-cas` outside CI so new worktrees reuse compiled Swift/Clang artifacts. Override or disable with `MINGA_XCODE_CAS_DIR` (`0`/`off` disables), `MINGA_XCODE_CAS_LIMIT` (default `4G`), `MINGA_XCODEBUILD_JOBS` (`auto`/`0` lets Xcode choose), and `MINGA_XCODEBUILD_LOCK` (`0`/`off` disables). For fast inner-loop iteration on a fanless Mac, use `scripts/test_macos_unit --only <Suite> [--skip-build]`, `scripts/check_storyboard --only <pattern> [--skip-build]`, and `MINGA_LINT_SERIAL=1` (or `scripts/lint --serial`).

**After the PR is merged:**

1. With at least 20 GiB available on the destination volume, `scripts/create_worktree` runs `scripts/prune_worktrees --yes --quiet` before it creates a worktree, so eligible finished worktrees are removed automatically. A pruning failure prints a warning and does not stop the new worktree. Set `MINGA_SKIP_PRUNE=1` to skip this retirement. Below 20 GiB, the helper shows the offline artifact preview instead and deletes nothing. It can still create a cold checkout with at least 2 GiB available. Below 2 GiB, or if it cannot measure free space, it stops before creating the checkout or branch. Override the defaults with `MINGA_WORKTREE_PRESSURE_GIB` and `MINGA_WORKTREE_MIN_FREE_GIB` in whole GiB. These thresholds are not a reservation or a guarantee that a build will fit. The helper checks again before checkout and skips remaining seeds if space falls below the pressure threshold afterward.
2. To clean up by hand, run `scripts/prune_worktrees` for a dry run, then `scripts/prune_worktrees --yes` to remove clean eligible worktrees. Dirty worktrees stay unless you explicitly opt in with `scripts/prune_worktrees --stale-days` (default 3 days), review the candidates, then pass `--yes`. A dirty candidate must match a merged PR head, and its files (plus containing directories for untracked files) must have stopped changing within one hour after merge and remained unchanged for the stale period. Dirty removal moves the checkout and its worktree Git metadata into a recovery directory under the common Git directory; inspect the recovered checkout and delete the recovery directory manually to reclaim its disk space. Gitignored files may be deleted during clean removal. The script always keeps the primary checkout, current worktree, locked and detached worktrees, and branches with open PRs. Removing a checkout requires an authenticated `gh`. Local branches are kept.
3. Pull main in the primary checkout: `cd <your-main-checkout> && git pull origin main`

### Retiring one merged worktree

To manage a checkout from creation through retirement, start it with `scripts/create_worktree --claim NONCE BRANCH [BASE_REF]`, using a fresh nonce of 32 lowercase hexadecimal digits. The helper refuses an existing path, skips automatic retirement of other checkouts, and creates the new one already locked with reason `minga-managed:NONCE`. Verify the lock reason before using the checkout. Leave it locked until all jobs using it have stopped and you are ready to release it.

When you have finished with one worktree, use `--merged-worktree` to retire that checkout without scanning other candidates or deleting any branches. Stop the builds, editors, and agents using it, leave its directory, and relinquish ownership before running cleanup. A merge does not tell you whether a checkout is still in use.

Run this from the primary checkout on `main`. Replace the example path and PR number, and use the full checkout commit you recorded for the PR. Do not substitute the squash merge commit or reread a potentially replaced checkout to fill in the expected head.

```sh
scripts/prune_worktrees --merged-worktree ../minga-worktrees/feat-example \
  --pr 123 --expected-head 0123456789abcdef0123456789abcdef01234567
```

Review the preview, then repeat the command with `--yes` to remove the checkout and its known build output. The command uses Python 3 and `gh` to check that the PR merged into `getminga/minga`'s `main` at the expected PR head. It keeps locked or unverifiable checkouts, and checkouts with local work, private worktree refs, or unrecognized ignored files. It never forces removal or switches to another cleanup mode.

To reject a replacement at the same path and commit, add `--expected-registration MARKER_DEV:MARKER_INO:BACKLINK_DEV:BACKLINK_INO` to the retirement command. Before releasing the lock, pin the checkout's `.git` file and the `gitdir` backlink file in its Git administrative directory, using hardlinks or another method that prevents inode reuse. Put each hardlink on the same filesystem as its source and outside both the checkout and its Git administrative directory. Use their device and inode numbers in that order, in decimal, and keep both files pinned until retirement exits. Do not reread a replacement to supply the numbers. A mismatch keeps the checkout. The helper checks again after the final scan, before reporting a successful preview or handing the path to Git. Git removes by path and does not check the pinned identities as part of removal, so keep other processes from replacing the checkout until retirement exits.

Git may create an `ORIG_HEAD` when it first creates a worktree. That recovery pointer does not block removal when its commit is already reachable from the branch that cleanup keeps. If the commit cannot be verified or is not in that branch's history, the checkout stays. The checkout also stays if its `HEAD` reflog records a commit that is not reachable from the refs or reflogs retained with the primary checkout. Exact retirement keeps checkouts in repositories using Git's optional reftable storage because it cannot reliably verify their complete reflog history.

Exact retirement also keeps checkouts with unrecognized worktree-specific Git metadata. A `COMMIT_EDITMSG` file must match the retained commit's message byte for byte and must not look like a Git ref. Even after a successful editor commit, leftover comments can be indistinguishable from an unfinished draft. If cleanup keeps the checkout for a message mismatch, inspect the file at the reported path and save it elsewhere or explicitly remove it before retrying.

For automation, read the token before `: ` on standard output. Exit `0` reports `would-remove` in preview, `removed` after applying, or `already-absent` when neither the path nor its registration remains. Exit `3` reports `kept` with a reason; exit `1` reports `verification-failed`. Invalid arguments exit `64`.

### Reclaiming space from old builds

`git worktree prune` clears metadata for missing checkouts. When the directories still exist, run these previews from the primary checkout. Both modes use Python 3 and only consider registered branches under the primary checkout's sibling `minga-worktrees/`. Worktree creation under disk pressure runs only the artifact preview, never either cleanup.

```sh
git fetch origin
scripts/prune_worktrees --integrated
scripts/prune_worktrees --artifacts
```

Review the paths, stop builds and agents, then repeat the chosen command with `--yes`. Artifact removal runs on macOS and Linux. Lock any checkout you want to keep with `git worktree lock <path>`. Both modes skip locked, detached, primary and current worktrees. The default minimum age is three days. Pass a number after the mode to change it. Zero disables the age check, so even a fresh build can qualify.

Use `--integrated` first to retire clean, idle branches even when a PR is missing or the PR head changed. It keeps local branches and checks for open PRs in `getminga/minga`, so a local GitHub CLI override can't hide an open PR. The commit must be an ancestor of your local `origin/main` or merge into it without changing its tree (Git 2.38+ for the merge simulation). Newer files or a recent checkout block removal. Ignored files outside the build outputs also block removal, except for identical copies of files in the primary checkout's `deps/`.

Use `--artifacts` offline to reclaim space even in a dirty checkout or one with an open PR. It leaves the checkout in place and checks each ignored build directory and its contents for recent writes. It targets Mix dev and test builds, Expert builds, Rust and Rust fuzz targets, the Lean project build and Mathlib's compiled `.lake/build`, Zig output and cache, and selected Xcode DerivedData build and index directories. Everything inside a selected build directory is treated as disposable. Keep research notes, evidence and local configuration outside those paths. The cleanup leaves Mathlib sources, other dependency checkouts, global caches and unregistered directories alone.

A preview does not prove that a checkout is idle. Keep builds and agents stopped until cleanup finishes. If a candidate changes during removal, the command stops on that candidate and reports any entries it already removed. The report counts allocated blocks separately from the actual free space on the volume; APFS clones can share blocks. To measure the effect of caching on APFS, record actual free space before checkout, after seeding, after representative builds, and after cleanup. Do not use `du` as a savings target.

Both modes skip a candidate if removing it would delete a nested Git repository or cross into a mounted directory, including a Linux bind mount. With `--artifacts`, that only skips the affected build directory, so other eligible output in the same checkout can still be removed.

## Worktree build caches

The helper clones `deps/`, `_build/dev`, `_build/test`, and Expert's `.expert/build/` cache into the new worktree when `mix.lock` matches, which keeps first-run Mix commands, Dialyzer, and Expert fast. Other `_build` environments (`prod`, `highlight_bench`, Storyboard builds) are not cloned; a worktree that needs one builds it. The helper intentionally skips Expert's project indexes because they are large and specific to each worktree.

Worktree creation uses Python 3 to measure available space. Seeding needs Python 3.11 or newer and a filesystem that supports copy-on-write clones, such as APFS or Btrfs. A failed or unsupported clone leaves the cache cold. An existing destination is left alone. The helper never falls back to a full copy or a hard link. Each worktree can write to its own caches independently, but those writes still consume disk space. If your checkout starts cold, run `mix deps.get` and rebuild normally.

Incremental Dialyzer PLTs are seeded only from the primary checkout. Dialyzer compares current BEAM hashes and analyzes changed modules, so a stale primary seed can slow the first analysis without affecting its correctness. The helper also clones `rust/target` when `rust/Cargo.lock` matches and `CARGO_TARGET_DIR` is not set. It keeps file timestamps so the first `cargo build` can reuse third-party crates; see [Worktrees and the Rust build cache](../../rust/AGENTS.md#worktrees-and-the-rust-build-cache). On macOS it clones `macos/DerivedData/SourcePackages` when `Package.resolved` matches, so new worktrees can reuse SwiftPM checkouts such as `ViewInspector` without racing on a shared checkout directory.
