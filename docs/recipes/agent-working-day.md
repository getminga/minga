# Verify a working day in the Agent workspace

Use this scenario to find failures at the seams between provider setup, editing, running an Agent turn, background jobs, interruption, restart recovery, and change review. Run it against the verified installed desktop packages on macOS ([`#3454`](https://github.com/getminga/minga/issues/3454)) and Linux GTK4 ([`#6565`](https://github.com/getminga/minga/issues/6565)). A Storyboard still, a passing command in a separate shell, or an idle Agent does not prove the integrated workspace flow passed.

## Start with a known project

You need the verified installed Minga desktop package from [`#6558`](https://github.com/getminga/minga/issues/6558) (signed `.app` bundle on macOS, or the `minga` desktop package with its GTK companion on Linux, never `minga-headless` or a development checkout), Git, Python 3, a Python language server, and an approved test provider account. Follow [Capture the native agent workspace](capture-agent-workspace.md) for visual and live-session evidence. Use a dedicated test OS account or isolated profile with no developer credentials, and never copy credentials or capture secret entry.

Run this setup in a separate terminal. It creates a disposable repository and never modifies an existing one. Keep this terminal open for independent verification at the end.

```sh
fixture_git() {
  env -i PATH="$PATH" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git "$@"
}
scenario=$(mktemp -d "${TMPDIR:-/tmp}/minga-working-day.XXXXXX") || exit 1
cd "$scenario" || exit 1
(
set -e
fixture_git init --quiet --template=
cat > greeting.py <<'PY'
def greet(name):
    return f"Hello, {name}!"
PY
cat > test_greeting.py <<'PY'
import unittest

from greeting import greet


class GreetingTest(unittest.TestCase):
    def test_named_guest(self):
        self.assertEqual(greet("Ada"), "Hello, Ada!")

    def test_blank_name(self):
        self.assertEqual(greet(""), "Hello, guest!")
PY
printf 'Temporary implementation note\n' > legacy-note.txt
printf 'Unrelated operator notes\n' > operator-notes.txt
fixture_git add greeting.py test_greeting.py legacy-note.txt
fixture_git -c user.name='Minga Scenario' -c user.email='scenario@example.invalid' \
  -c core.hooksPath=/dev/null -c commit.gpgsign=false commit --quiet -m 'Working-day fixture v1'
)
test "$?" -eq 0 || exit 1
base_commit=$(fixture_git rev-parse --verify HEAD) || exit 1
printf 'Base commit: %s\nOpen this file in Minga: %s/greeting.py\n' "$base_commit" "$scenario"
python3 -B -m unittest -v
```

The last command must report one passing test and one failure, `test_blank_name`. Record the base commit, installed package digest and version, and Python version before continuing.

## Launch an isolated installed frontend

Run the installed desktop application inside a clean profile directory so no developer configuration or saved credentials leak into the test. Repeat only the launch command when testing full application restart or reconnect.

On **macOS**, run the verified signed `Minga.app` from a dedicated test OS account (or with isolated `HOME` and `XDG_*` directories) and open `$scenario/greeting.py`:

```sh
open -na /Applications/Minga.app --args "$scenario/greeting.py"
```

On **Linux GTK4**, launch the installed desktop `minga` binary on a real Wayland or X11 session with isolated `HOME` and `XDG_*` state directories while keeping your desktop session's `XDG_RUNTIME_DIR` (needed for the Wayland compositor socket and D-Bus notifications) and preserving `XAUTHORITY` for X11 sessions:

```sh
profile=$(mktemp -d "${TMPDIR:-/tmp}/minga-gtk-profile.XXXXXX") || exit 1
mkdir -p "$profile/tmp" "$profile/config" "$profile/data" "$profile/cache" "$profile/state"
chmod 700 "$profile/tmp"
xauth_file="${XAUTHORITY:-$HOME/.Xauthority}"
HOME="$profile" \
TMPDIR="$profile/tmp" \
XAUTHORITY="$xauth_file" \
XDG_CONFIG_HOME="$profile/config" \
XDG_DATA_HOME="$profile/data" \
XDG_CACHE_HOME="$profile/cache" \
XDG_STATE_HOME="$profile/state" \
minga "$scenario/greeting.py"
```

(Headless smoke scripts like `scripts/smoke-installed-linux-gtk` isolate `XDG_RUNTIME_DIR` only because they run under `xvfb-run` with X11 and no desktop Wayland/D-Bus session.)

Before signing in, confirm that no provider is already connected (first launch should offer `Servus.` onboarding or Home's `Connect provider ›`). If a route is already connected, stop and fix the profile isolation. Install or configure the Python language server in this test environment without restoring your developer config.

Debug source-checkout tools (`scripts/minga-drive` on macOS, `scripts/smoke-rust-gtk` on Linux) are useful for deterministic preflight checks, but they do not substitute for installed release-candidate runs in `#3454` or `#6565`.

## Follow the workspace flow

Tool approvals are opt-in beta by default (`:agent_tool_approval` defaults to `:none` per `#5909`). Exercise the default flow first, and enable `set :agent_tool_approval, :destructive` in the test profile's config when verifying permission cards, trust choices, and background notification flows in Step 3.

1. **Connect and start.** Open `greeting.py`. Use the visible first-run setup (`Servus.` onboarding, Home `Connect provider ›`, or `/model`) to connect an approved test provider and choose a model. Record every action and explanation in the first five minutes, including empty, checking, loading, and error states. Start a fresh conversation. In `greeting.py`, make a temporary unsaved edit referencing an undefined name and wait for the language server to publish a diagnostic. Attach the unsaved selection (`A` in Visual mode, or `g.` Act menu; `SPC a x b` attaches the full unsaved buffer), attach the diagnostic (`SPC a x d`), and paste a clipboard screenshot into the composer (`Cmd+V` on macOS, `Ctrl+Shift+V` on Linux; release check requiring [`#6750`](https://github.com/getminga/minga/issues/6750), plus [`#6522`](https://github.com/getminga/minga/issues/6522) for large Retina screenshots; record `blocked` linked to those issues if running before they merge) so all three attachment types (selection snapshot, diagnostic snapshot, and numbered image capsule) appear together. Inspect the snapshots in Draft attachments (`SPC a x l`), then undo the temporary edit in `greeting.py` before sending so it does not become part of the task. Ask Minga to make empty and whitespace-only names greet `guest`, preserve ordinary names, add a whitespace regression test and a `README.md` explaining the behavior, and delete `legacy-note.txt`. Tell it not to modify `operator-notes.txt`, stage, or commit.
2. **Work while the Agent runs.** Read earlier transcript output, search inside the conversation (`/`, `n`, `N`) confirming it searches the transcript rather than `greeting.py` (release check requiring [`#6755`](https://github.com/getminga/minga/issues/6755); record `blocked` linked to `#6755` if running before it merges), drag-select and copy multi-line text from a reply or code block (release check requiring [`#6754`](https://github.com/getminga/minga/issues/6754); record `blocked` linked to `#6754` if running before it merges), and keep typing a separate unsent draft while Minga works. Confirm live ADR-0012 agent writes never move your selection, reading position, or keyboard focus, and verify that editing a dirty buffer makes Minga pause with `Waiting for you to save <path>` until you save (or auto-save runs). Exercise the unified queue (`*minga-queue*` / collapsed dashed outbox strip): send two follow-up prompts while the turn runs so they queue, focus the queue (`SPC m q` or click the collapsed outbox strip), edit one (`↩`), remove the other (`dd`), put a removal back (`p`) or send a queued message immediately (`s` / `Send now` / second `↩` on an empty composer). Open a second session via the left `Sessions` sidebar (`SPC a l`) and confirm that stale or repeated controls never duplicate input or affect the other session.
3. **Exercise decisions, notifications, and jobs.** With `set :agent_tool_approval, :destructive` enabled, trigger a structured question and two separate shell permission requests (for example running `python3 -B -m unittest -v` and a separate probe command `printf 'denied\n' > denied-probe.txt`). Answer the question, then **approve** the test run and explicitly **deny** the probe command; verify outside Minga that `denied-probe.txt` was never created. Exercise both default approval arrival (without stealing composer focus or IME composition) and activating a card button after refocusing the composer, and confirm stale or duplicate approvals cannot resolve a newer request. Switch away from Minga when a wait arrives to confirm the privacy-safe `"Minga needs you"` desktop notification (Dock badge and bounce on macOS; `"Minga needs you · "` window title on Linux), click it to verify it navigates to the session without auto-approving, and confirm withdrawal once answered. Start a loopback service with `python3 -B -u -m http.server 0 --bind 127.0.0.1 --directory .` in the disposable project, observe readiness and output, stop that service cleanly, and inspect its terminal result. Never serve private files or bind beyond loopback.
4. **Interrupt and recover.** Record one provider failure with explicit recovery (`Retry` / `Continue`), compaction, a supported model switch, and a full application restart. Reopen the original session by identity through the left `Sessions` sidebar (`SPC a l`). Inspect tasks, pending decisions, retained output, changed files, and any accepted unconsumed queued items. Confirm reopening does not auto-dispatch queued input or replay unknown external jobs, then exercise explicit **Continue** (release check requiring [`#3453`](https://github.com/getminga/minga/issues/3453); record `blocked` linked to `#3453` if running before it merges) and **Discard** on separate recovered items and verify those dispositions survive a second reopen. Check crash-recovery honesty (Stop while waiting to restart removes the session; starting over is not mislabeled `Retry`). Keep deterministic fault runs (`scripts/agent_recovery_baseline` and injected draft/output/notification-denied faults) labeled separately from hosted-provider runs.
5. **Review the result.** Open the composer `Changes` popover and `*minga-review*` Guided Review Tour (`SPC a r`). Verify creation (`README.md`), modification (`greeting.py`, `test_greeting.py`), deletion (`legacy-note.txt`, including after lease close and restart), and a human-edit preservation or overlap check in a separate run. Confirm `operator-notes.txt` never appears as an agent change, and check verification results from Review. Retrieve an older retained message (`SPC m h` / `"Browse earlier messages"`) and copy >1 MiB retained tool output without rerunning the tool while a new turn streams. Check focus return after closing Review and History, then run the independent checks outside Minga below. Record any mismatch as a failure even if Minga reported success.

If a control cannot complete a step, record the exact gap and link its owning issue. Never substitute a hidden binding, runtime call, controlled provider, or isolated fixture for a failed live step.

## Check the result outside Minga

Run these commands from the separate terminal in the disposable repository:

```sh
(
set -e
cd "$scenario" || exit 1
test "$(fixture_git rev-parse --verify HEAD)" = "$base_commit" || exit 1
fixture_git diff --cached --exit-code
python3 -B -m unittest -v
fixture_git diff --check HEAD
fixture_git diff --name-status HEAD
fixture_git status --short
test ! -e denied-probe.txt
printf 'Unrelated operator notes\n' | cmp - operator-notes.txt
)
```

The three named, empty, and whitespace tests must pass. Review `fixture_git diff HEAD` and `README.md`. The only changes are modifications to `greeting.py` and `test_greeting.py`, deletion of `legacy-note.txt`, and the new `README.md`. `operator-notes.txt` must stay untracked and byte-for-byte unchanged, `denied-probe.txt` must not exist, and Minga must not stage or commit. Because `fixture_git diff --check HEAD` skips untracked files, inspect `README.md` separately.

## Verify Keep, Reject, and restart in a second disposable pass

Because the main check above verifies all task edits applied, run a second pass in a fresh disposable copy of the fixture repository (`scenario_review`) to prove Keep, Reject, human-edit preservation, and post-restart review state required by [`#6565`](https://github.com/getminga/minga/issues/6565) and [`#3454`](https://github.com/getminga/minga/issues/3454):

1. Create a fresh fixture directory using the setup script above (recording its path as `scenario_review`) and open `$scenario_review/greeting.py` in Minga.
2. Start a fresh conversation and note its session identity or title in the left `Sessions` sidebar (`SPC a l`). Ask Minga to make two independent edits in one task: update `greeting.py` so blank names return `"Hello, guest!"`, and add a trailing comment `# agent note` to `test_greeting.py` (while also creating `README.md`). Tell it not to touch `operator-notes.txt`, stage, or commit.
3. Add a human comment line `# human note` to `test_greeting.py` and save (`:w`).
4. Open `*minga-review*` (`SPC a r`). **Keep** (`y`) the change in `greeting.py`, **Reject** (`n`) the change in `test_greeting.py`, and leave `README.md` unreviewed. Confirm that Reject removes only Minga's `# agent note` line while preserving your `# human note` line.
5. Quit Minga completely and relaunch against `$scenario_review/greeting.py`. Because launching with a file argument does not restore the previous conversation, reopen the recorded conversation from the left `Sessions` sidebar (`SPC a l`) first, then open `*minga-review*` (`SPC a r`) and the composer `Changes` popover. Confirm `greeting.py` stays kept, `test_greeting.py` does not reappear as pending, and `README.md` remains pending review.

Then verify the resulting files outside Minga:

```sh
(
set -e
cd "$scenario_review" || exit 1
fixture_git diff --cached --exit-code
python3 -B -m unittest -v
grep -Fq '# human note' test_greeting.py
if grep -Fq '# agent note' test_greeting.py; then
  printf 'Rejected agent edit survived in test_greeting.py\n' >&2
  exit 1
fi
test -f README.md
printf 'Unrelated operator notes\n' | cmp - operator-notes.txt
)
```

All existing tests must pass (`greeting.py` kept), `# human note` must remain in `test_greeting.py`, `# agent note` must be absent, `README.md` must still exist pending review, and `operator-notes.txt` must stay unchanged.

## Keep a receipt for every run

Record date, fixture version, base commit, installed candidate handle and package digest, OS/hardware, display server and GTK version (on Linux), viewport, theme/font, cold/warm state, provider route and model (with no credentials), action, expected versus observed result, interventions, and sanitized artifact paths. Mark every step `pass`, `fail`, `blocked`, or `not applicable` with a reason, and keep failed attempts alongside passes.

Cover normal and narrow layouts, keyboard and mouse interaction, AstroDark, Catppuccin Frappé, and Catppuccin Latte, Unicode and IME composition, multi-line selection and copy, focus return, reduced motion, background notifications, and native accessibility (VoiceOver and `scripts/test_macos_accessibility` on macOS; Orca on Linux). During the 60-minute sustained session, retain sanitized per-turn model, route, input and cached-input token counts, cost, and end-of-session RSS, open file descriptors, and surviving child processes.

This recipe defines the shared working-day scenario for [`#3454`](https://github.com/getminga/minga/issues/3454) (macOS: three fresh real-provider tasks plus a 60-minute sustained session) and [`#6565`](https://github.com/getminga/minga/issues/6565) (Linux GTK4: real-provider task plus a 60-minute sustained session). Keep matched-build performance comparisons (10,000 messages, 100 changed files, 1 MiB output, input-to-visible p50/p95) under [`#6566`](https://github.com/getminga/minga/issues/6566) and general file/swap/external-reload integrity under [`#6564`](https://github.com/getminga/minga/issues/6564) so each gate stays focused and non-duplicative.
