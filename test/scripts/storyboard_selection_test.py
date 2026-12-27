"""Tests for a filtered Storyboard run (#5462): `scripts/check_storyboard --only PATTERN`.

They cover the pattern resolution, what `renders.py render`, `check-frames` and `audit.py` judge after a filtered render,
and how `scripts/check_storyboard` hands its options to each step.

Run: python3 -m unittest discover -s test/scripts -p 'storyboard_selection_test.py'
"""

import argparse
import contextlib
import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "design/tools/storyboard"))


def load(name):
    spec = importlib.util.spec_from_file_location(name, ROOT / f"design/tools/storyboard/{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


import selection  # noqa: E402  (the module renders.py and audit.py import, so patches reach them)

renders = load("renders")
audit = load("audit")

IDS = ["edit.plain", "edit.modeline.essential", "edit.modeline.notice", "search.project", "minga.queue"]


class ResolveTest(unittest.TestCase):
    def test_globs_select_matching_ids_in_inventory_order_and_can_repeat(self):
        self.assertEqual(selection.resolve(["edit.modeline.*"], IDS), ["edit.modeline.essential", "edit.modeline.notice"])
        self.assertEqual(selection.resolve(["minga.queue", "edit.p*"], IDS), ["edit.plain", "minga.queue"])
        self.assertEqual(selection.resolve(["edit.*", "edit.plain"], IDS),
                         ["edit.plain", "edit.modeline.essential", "edit.modeline.notice"])

    def test_a_pattern_that_matches_nothing_fails_naming_the_pattern(self):
        with self.assertRaisesRegex(selection.Failure, r"--only edit\.modelin\b.*matches no designed"):
            selection.resolve(["edit.plain", "edit.modelin"], IDS)

    def test_a_pattern_outside_the_scenario_id_characters_is_rejected(self):
        with self.assertRaisesRegex(selection.Failure, "not a scenario pattern"):
            selection.resolve(["edit plain"], IDS)

    def test_a_pattern_selects_what_the_render_changes_list_would_match(self):
        listing = renders.parse_render_changes("## Render changes\n- `edit.modeline.*`: a shorter label\n")
        pattern = listing["entries"][0]["pattern"]
        listed = [sid for sid in IDS if selection.matches(sid, pattern)]
        self.assertEqual(selection.resolve([pattern], IDS), listed)

    def test_the_designed_ids_come_from_the_inventory_and_skip_states_of_other_places(self):
        ids = selection.designed_ids()
        self.assertIn("edit.modeline.notice", ids)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "scenarios.toml"
            path.write_text('[[scenario]]\nid = "a"\nstatus = "designed"\n'
                            '[[scenario]]\nid = "b"\nstatus = "missing"\n'
                            '[[scenario]]\nid = "c"\nstatus = "designed"\nstate_of = true\n')
            self.assertEqual(selection.designed_ids(path), ["a"])


class FilteredRunTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.out = Path(self.tmp.name) / "out"
        self.out.mkdir()
        self.manifest = {"themes": ["a"], "targets": [{"frontend": "macos", "size": "1440"}],
                         "scenarios": [{"id": "s", "status": "built", "frontends": ["macos"]},
                                       {"id": "t", "status": "built", "frontends": ["macos"]},
                                       {"id": "p", "status": "pending", "issue": 1, "reason": "later"}],
                         "journeys": [], "strip_theme": "a"}

    def tearDown(self):
        self.tmp.cleanup()

    def write_manifest(self, out=None):
        (out or self.out).joinpath("manifest.json").write_text(json.dumps(self.manifest))

    def frames(self, sid):
        directory = self.out / "renders" / sid
        directory.mkdir(parents=True)
        for name in ("macos-a-1440.json", "macos-a-1440.png"):
            (directory / name).write_text("{}")

    def render(self, only, environ=None):
        """Runs `renders.py render --check` with the suite replaced by a fake that records how it
        was called and writes the selected transcripts, as the suite does."""
        calls = []

        def fake_run(command, cwd=renders.ROOT, env=None):
            calls.append({"command": command, "env": env})
            if command[0] == "mix":
                self.write_manifest(Path(env["MINGA_STORYBOARD_OUT"]))
                wanted = env.get(selection.ENV, "s,t").split(",")
                for sid in wanted:
                    directory = Path(env["MINGA_STORYBOARD_OUT"]) / "transcripts" / sid
                    directory.mkdir(parents=True, exist_ok=True)
                    (directory / "macos-a-1440.json").write_text("{}")

        args = argparse.Namespace(out=self.out, check=True, only=only)
        with patch.object(renders, "run", fake_run), patch.object(selection, "designed_ids", lambda: ["s", "t", "p"]), \
                patch.dict(os.environ, environ or {}), contextlib.redirect_stdout(io.StringIO()) as output:
            renders.cmd_render(args)
        return calls, output.getvalue()

    def test_a_filtered_render_records_the_selection_and_passes_only_its_ids_to_the_suite(self):
        stale = self.out / "transcripts" / "t" / "macos-a-1440.json"
        stale.parent.mkdir(parents=True)
        stale.write_text("{}")
        calls, output = self.render(["s"])
        mix = calls[0]
        self.assertEqual(mix["command"][:2], ["mix", "test"])
        self.assertEqual(mix["command"][-3:], list(renders.FILTERED_SUITE))
        self.assertEqual(mix["env"][selection.ENV], "s")
        self.assertEqual(selection.load(self.out), {"patterns": ["s"], "scenarios": ["s"]})
        self.assertFalse(stale.exists(), "an earlier run's transcripts must not be drawn or counted")
        self.assertIn("Filtered run (--only s): covers 1 scenario, not the full set: s", output)

    def test_without_only_the_render_covers_everything_and_drops_an_inherited_selection(self):
        calls, output = self.render([], environ={selection.ENV: "s"})
        self.assertNotIn(selection.ENV, calls[0]["env"])
        self.assertEqual(calls[0]["command"][-1], "test/storyboard")
        self.assertIsNone(selection.load(self.out))
        self.assertEqual(sorted(p.name for p in (self.out / "transcripts").iterdir()), ["s", "t"])
        self.assertNotIn("Filtered run", output)

    def test_a_pattern_that_matches_no_scenario_fails_before_the_suite_runs(self):
        with self.assertRaisesRegex(selection.Failure, "--only nothing.here"):
            self.render(["nothing.here"])

    def test_a_pattern_that_matches_only_a_pending_scenario_fails_after_the_suite(self):
        with self.assertRaisesRegex(selection.Failure, r"--only p matches no built"):
            self.render(["p"])

    def test_check_frames_judges_only_the_selected_scenarios(self):
        self.write_manifest()
        self.frames("s")
        args = argparse.Namespace(out=self.out, quarantine_native_tooltip=False)
        with self.assertRaisesRegex(renders.Failure, "^t render targets: missing"):
            renders.cmd_check_frames(args)
        selection.write(self.out, ["s"], ["s"])
        with contextlib.redirect_stdout(io.StringIO()) as output:
            renders.cmd_check_frames(args)
        self.assertIn("covers 1 scenario", output.getvalue())

    def test_the_audit_covers_only_the_selection_and_says_so(self):
        self.write_manifest()
        for sid in ("s", "t"):
            directory = self.out / "renders" / sid
            directory.mkdir(parents=True)
            (directory / "macos-a-1440.json").write_text(json.dumps(
                {"frontend": "macos", "theme": "a", "size": "1440", "parts": [{"part": "modeline", "text": "N", "missing": True}]}))
        selection.write(self.out, ["s"], ["s"])
        exceptions = [{"scenario": ["s", "t"], "frontend": "macos", "part": "modeline", "rule": "part located",
                       "reason": "r", "issue": 1},
                      {"scenario": "*", "frontend": "macos", "part": "nothing", "rule": "r", "reason": "r", "issue": 2}]
        with patch.object(audit, "load_exceptions", lambda: exceptions), contextlib.redirect_stdout(io.StringIO()):
            status = audit.main(["--out", str(self.out), "--frontends", "macos", "--check"])
        report = json.loads((self.out / "audit.json").read_text())
        self.assertEqual([f["scenario"] for f in report["findings"]], ["s"])
        # The exception for an unselected scenario, and a wildcard one, may still excuse findings a full run sees.
        self.assertEqual(report["stale_exceptions"], [])
        self.assertEqual(status, 0)
        self.assertIn("Filtered run (--only s): covers 1 scenario, not the full set: s", (self.out / "audit.md").read_text())

    def test_a_full_audit_report_has_no_coverage_note(self):
        self.write_manifest()
        (self.out / "renders").mkdir()
        with patch.object(audit, "load_exceptions", lambda: []), contextlib.redirect_stdout(io.StringIO()):
            audit.main(["--out", str(self.out), "--frontends", "macos"])
        self.assertNotIn("Filtered run", (self.out / "audit.md").read_text())


class CheckStoryboardArgumentsTest(unittest.TestCase):
    """Runs the real script with every tool it calls replaced by a stub that logs its arguments."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.repo = root / "repo"
        (self.repo / "_build" / "storyboard").mkdir(parents=True)
        self.log = root / "calls.log"
        bin_dir = root / "bin"
        bin_dir.mkdir()
        stubs = {
            "uname": "echo Darwin",
            "git": f'echo "{self.repo}"',
            "mix": f'echo "mix $*" >> "{self.log}"',
            "python3": f'echo "python3 $*" >> "{self.log}"',
        }
        for name, body in stubs.items():
            path = bin_dir / name
            path.write_text(f"#!/bin/sh\n{body}\n")
            path.chmod(0o755)
        self.env = dict(os.environ, PATH=f"{bin_dir}:/usr/bin:/bin")

    def tearDown(self):
        self.tmp.cleanup()

    def check(self, *args):
        result = subprocess.run(["bash", str(ROOT / "scripts/check_storyboard"), *args], env=self.env,
                                capture_output=True, text=True)
        calls = self.log.read_text().splitlines() if self.log.is_file() else []
        return result, calls

    def step(self, calls, name):
        return next(call for call in calls if name in call)

    def test_only_and_interactive_tooltip_combine_in_either_order(self):
        for args in (["--only", "edit.modeline.*", "--interactive-tooltip", "--only=chrome.tooltip"],
                     ["--interactive-tooltip", "--only", "edit.modeline.*", "--only=chrome.tooltip"]):
            self.log.unlink(missing_ok=True)
            result, calls = self.check(*args)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(calls[0], "python3 design/tools/storyboard/selection.py --only edit.modeline.* --only chrome.tooltip")
            self.assertEqual(self.step(calls, "renders.py render "),
                             "python3 design/tools/storyboard/renders.py render --check --only edit.modeline.* --only chrome.tooltip")
            self.assertEqual(self.step(calls, "renders.py render-macos"),
                             "python3 design/tools/storyboard/renders.py render-macos --interactive-tooltip")
            self.assertEqual(self.step(calls, "check-frames"), "python3 design/tools/storyboard/renders.py check-frames")
            self.assertEqual(self.step(calls, "audit.py"), "python3 design/tools/storyboard/audit.py --check")
            self.assertEqual(
                self.step(calls, "visual_receipt.py"),
                "python3 scripts/lib/visual_receipt.py write --host-os Darwin --only edit.modeline.* --only chrome.tooltip",
            )
            self.assertEqual((self.repo / "_build/storyboard/validation.json").read_text(), '{"native_tooltip":true}\n')

    def test_without_options_the_steps_are_unchanged(self):
        result, calls = self.check()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, [
            "python3 design/tools/storyboard/check.py --final",
            "mix deps.get",
            "mix native.build.support",
            "python3 design/tools/storyboard/renders.py render --check",
            "python3 design/tools/storyboard/renders.py render-macos",
            "python3 design/tools/storyboard/renders.py check-frames --quarantine-native-tooltip",
            "python3 design/tools/storyboard/audit.py --check --quarantine-native-tooltip",
            "python3 scripts/lib/visual_receipt.py write --host-os Darwin",
        ])
        self.assertEqual((self.repo / "_build/storyboard/validation.json").read_text(), '{"native_tooltip":false}\n')

    def test_skip_build_forwards_to_render_macos_and_omits_pre_pr_receipt(self):
        result, calls = self.check("--only", "edit.plain", "--skip-build", "--interactive-tooltip")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.step(calls, "renders.py render-macos"),
            "python3 design/tools/storyboard/renders.py render-macos --skip-build --interactive-tooltip",
        )
        self.assertFalse(any("visual_receipt.py" in call for call in calls))
        self.assertIn("rerun scripts/check_storyboard without --skip-build", result.stdout)

    def test_skip_build_on_linux_also_omits_pre_pr_receipt(self):
        linux_bin = self.repo.parent / "linux-bin"
        linux_bin.mkdir()
        for name in ("git", "mix", "python3"):
            (linux_bin / name).symlink_to(self.repo.parent / "bin" / name)
        uname = linux_bin / "uname"
        uname.write_text("#!/bin/sh\necho Linux\n")
        uname.chmod(0o755)
        env = dict(self.env, PATH=f"{linux_bin}:/usr/bin:/bin")
        result = subprocess.run(
            ["bash", str(ROOT / "scripts/check_storyboard"), "--only", "edit.plain", "--skip-build"],
            env=env,
            capture_output=True,
            text=True,
        )
        calls = self.log.read_text().splitlines() if self.log.is_file() else []
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("python3 design/tools/storyboard/renders.py render-gtk --skip-build", calls)
        self.assertFalse(any("visual_receipt.py" in call for call in calls))
        self.assertIn("rerun scripts/check_storyboard without --skip-build", result.stdout)

    def test_only_needs_a_pattern_and_unknown_options_are_rejected(self):
        for args in (["--only"], ["--only", ""], ["--only="], ["--all"]):
            result, calls = self.check(*args)
            self.assertEqual(result.returncode, 2, args)
            self.assertIn("usage: scripts/check_storyboard [--only PATTERN]... [--interactive-tooltip]", result.stderr)
            self.assertEqual(calls, [])


if __name__ == "__main__":
    unittest.main()
