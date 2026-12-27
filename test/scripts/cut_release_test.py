"""Unit tests for the one-step Cut Release orchestrator."""

import importlib.util
import json
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import call, patch

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/cut_release.py"
SPEC = importlib.util.spec_from_file_location("cut_release", SCRIPT)
cut_release = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(cut_release)

REPO = "getminga/minga"
MAIN_SHA = "a" * 40
MOVED_SHA = "b" * 40


def make_ci_run(run_id, sha, *, status="completed", conclusion="success", event="schedule", attempt=1):
    return {
        "id": run_id,
        "run_attempt": attempt,
        "path": ".github/workflows/ci.yml",
        "event": event,
        "head_branch": "main",
        "head_sha": sha,
        "repository": {"full_name": REPO},
        "head_repository": {"full_name": REPO},
        "status": status,
        "conclusion": conclusion,
    }


def make_release_run(run_id, workflow_sha, ci_run_id, attempt):
    return {
        "id": run_id,
        "head_sha": workflow_sha,
        "display_title": f"Prepare Release Candidate from CI {ci_run_id} attempt {attempt}",
        "status": "in_progress",
        "event": "workflow_run",
    }


def make_coverage_job(run_id, sha, *, conclusion="success", attempt=1):
    return {
        "name": "Release coverage",
        "head_sha": sha,
        "run_id": run_id,
        "run_attempt": attempt,
        "status": "completed",
        "conclusion": conclusion,
    }


class CutReleaseTest(unittest.TestCase):
    def setUp(self):
        patch.object(cut_release.time, "sleep", return_value=None).start()
        self.addCleanup(patch.stopall)

    def test_reuses_passing_ci_and_dispatches_release_for_that_sha(self):
        ci_run = make_ci_run(101, MAIN_SHA)

        def fake_api(path):
            if path == f"repos/{REPO}/commits/main":
                return {"sha": MAIN_SHA}
            if path.startswith(f"repos/{REPO}/actions/workflows/ci.yml/runs?branch=main&head_sha={MAIN_SHA}"):
                return {"total_count": 1, "workflow_runs": [ci_run]}
            if path == f"repos/{REPO}/actions/runs/101/attempts/1":
                return ci_run
            if path == f"repos/{REPO}/actions/runs/101/attempts/1/jobs?per_page=100":
                return {"total_count": 1, "jobs": [make_coverage_job(101, MAIN_SHA)]}
            raise AssertionError(f"Unexpected API path: {path}")

        with tempfile.TemporaryDirectory() as tmpdir:
            summary_path = Path(tmpdir) / "summary.md"
            with (
                patch.object(cut_release.coverage, "api", side_effect=fake_api),
                patch.object(cut_release, "dispatch_workflow", return_value=202) as dispatch,
                patch.object(cut_release, "watch_run") as watch,
            ):
                result = cut_release.cut_release(REPO, summary_file=str(summary_path))

            self.assertEqual(result, (101, MAIN_SHA, 202))
            dispatch.assert_called_once_with(REPO, "release.yml", source_sha=MAIN_SHA, publish=True)
            watch.assert_called_once_with(REPO, 202)
            summary = summary_path.read_text(encoding="utf-8")
            self.assertIn(MAIN_SHA, summary)
            self.assertIn("actions/runs/101", summary)
            self.assertIn("actions/runs/202", summary)

    def test_follows_the_release_for_the_exact_ci_attempt_after_main_advances(self):
        in_progress_ci = make_ci_run(101, MAIN_SHA, status="in_progress", conclusion=None, attempt=2)
        completed_ci = make_ci_run(101, MAIN_SHA, attempt=2)
        matched_release = make_release_run(205, MOVED_SHA, 101, 2)
        previous_attempt_release = make_release_run(206, MAIN_SHA, 101, 1)
        other_ci_release = make_release_run(207, MAIN_SHA, 102, 2)

        def fake_api(path):
            if path == f"repos/{REPO}/commits/main":
                return {"sha": MAIN_SHA}
            if path.startswith(f"repos/{REPO}/actions/workflows/ci.yml/runs?branch=main&head_sha={MAIN_SHA}"):
                run = completed_ci if watch.called else in_progress_ci
                return {"total_count": 1, "workflow_runs": [run]}
            if path == f"repos/{REPO}/actions/runs/101/attempts/2":
                return completed_ci
            if path == f"repos/{REPO}/actions/runs/101/attempts/2/jobs?per_page=100":
                return {"total_count": 1, "jobs": [make_coverage_job(101, MAIN_SHA, attempt=2)]}
            if path == f"repos/{REPO}/actions/workflows/release.yml/runs?branch=main&event=workflow_run&per_page=10":
                return {"workflow_runs": [other_ci_release, previous_attempt_release, matched_release]}
            raise AssertionError(f"Unexpected API path: {path}")

        with (
            patch.object(cut_release.coverage, "api", side_effect=fake_api),
            patch.object(cut_release, "dispatch_workflow") as dispatch,
            patch.object(cut_release, "watch_run") as watch,
        ):
            result = cut_release.cut_release(REPO)

        self.assertEqual(result, (101, MAIN_SHA, 205))
        dispatch.assert_not_called()
        self.assertEqual(watch.call_args_list, [call(REPO, 101), call(REPO, 205)])

    def test_dispatches_ci_then_uses_dispatched_sha_for_release(self):
        completed_ci = make_ci_run(105, MOVED_SHA, event="workflow_dispatch")

        def fake_api(path):
            if path == f"repos/{REPO}/commits/main":
                return {"sha": MAIN_SHA}
            if path.startswith(f"repos/{REPO}/actions/workflows/ci.yml/runs?branch=main&head_sha={MAIN_SHA}"):
                return {"total_count": 0, "workflow_runs": []}
            if path.startswith(f"repos/{REPO}/actions/workflows/ci.yml/runs?branch=main&head_sha={MOVED_SHA}"):
                return {"total_count": 1, "workflow_runs": [completed_ci]}
            if path == f"repos/{REPO}/actions/runs/105/attempts/1":
                return completed_ci
            if path == f"repos/{REPO}/actions/runs/105/attempts/1/jobs?per_page=100":
                return {"total_count": 1, "jobs": [make_coverage_job(105, MOVED_SHA)]}
            if path == f"repos/{REPO}/actions/workflows/release.yml/runs?branch=main&event=workflow_run&per_page=10":
                return {"workflow_runs": [make_release_run(208, MOVED_SHA, 104, 1)]}
            raise AssertionError(f"Unexpected API path: {path}")

        def fake_dispatch_api(args, *, input, text):
            self.assertIn("POST", args)
            self.assertIn("X-GitHub-Api-Version: 2026-03-10", args)
            payload = json.loads(input)
            if f"repos/{REPO}/actions/workflows/ci.yml/dispatches" in args:
                self.assertEqual(payload, {"ref": "main"})
                return '{"workflow_run_id": 105}'
            if f"repos/{REPO}/actions/workflows/release.yml/dispatches" in args:
                self.assertEqual(payload, {"ref": "main", "inputs": {"source_sha": MOVED_SHA, "publish": True}})
                return '{"workflow_run_id": 210}'
            raise AssertionError(f"Unexpected dispatch: {args}")

        with (
            patch.object(cut_release.coverage, "api", side_effect=fake_api),
            patch.object(subprocess, "check_output", side_effect=fake_dispatch_api),
            patch.object(cut_release, "watch_run") as watch,
        ):
            result = cut_release.cut_release(REPO)

        self.assertEqual(result, (105, MOVED_SHA, 210))
        self.assertEqual(watch.call_args_list, [call(REPO, 105), call(REPO, 210)])

    def test_aborts_before_release_when_ci_fails(self):
        def fake_api(path):
            if path == f"repos/{REPO}/commits/main":
                return {"sha": MAIN_SHA}
            if path.startswith(f"repos/{REPO}/actions/workflows/ci.yml/runs?branch=main&head_sha={MAIN_SHA}"):
                return {"total_count": 0, "workflow_runs": []}
            raise AssertionError(f"Unexpected API path: {path}")

        with (
            patch.object(cut_release.coverage, "api", side_effect=fake_api),
            patch.object(cut_release, "dispatch_workflow", return_value=105) as dispatch,
            patch.object(cut_release, "watch_run", side_effect=subprocess.CalledProcessError(1, ["gh", "run", "watch"])) as watch,
            self.assertRaises(subprocess.CalledProcessError),
        ):
            cut_release.cut_release(REPO)

        dispatch.assert_called_once_with(REPO, "ci.yml")
        watch.assert_called_once_with(REPO, 105)

    def test_waits_for_ci_that_supersedes_the_watched_run(self):
        cases = (
            ("new coverage", "success", None, (102, 205)),
            ("no-op", "skipped", None, (101, 206)),
            ("failure", "failure", None, subprocess.CalledProcessError),
            ("failure then rerun", "failure", make_ci_run(102, MAIN_SHA, attempt=2), "expected successful protected-main push CI"),
            ("stale inventory", "skipped", make_ci_run(100, MAIN_SHA, event="workflow_dispatch"), "inventory fell behind"),
            ("missing observed no-op", "skipped", make_ci_run(101, MAIN_SHA, event="workflow_dispatch"), "inventory is missing the observed CI attempt"),
            ("new coverage after no-op", "skipped", make_ci_run(103, MAIN_SHA, event="workflow_dispatch"), (103, 207)),
        )
        for label, verdict, later, outcome in cases:
            with self.subTest(scheduled_outcome=label):
                self.check_superseding_schedule(verdict, later, outcome)

    def check_superseding_schedule(self, verdict, later, outcome):
        original = make_ci_run(101, MAIN_SHA, event="workflow_dispatch")
        scheduled = make_ci_run(102, MAIN_SHA, conclusion="failure" if verdict == "failure" else "success")
        watched = []

        def watch(repo, run_id):
            self.assertEqual(repo, REPO)
            watched.append(run_id)
            if run_id == 102 and verdict == "failure" and later is None:
                raise subprocess.CalledProcessError(1, ["gh", "run", "watch", "102"])

        def fake_api(path):
            if path == f"repos/{REPO}/commits/main":
                return {"sha": MAIN_SHA}
            if path.startswith(f"repos/{REPO}/actions/workflows/ci.yml/runs?branch=main&head_sha={MAIN_SHA}"):
                if not watched:
                    return {"total_count": 1, "workflow_runs": [dict(original, status="in_progress", conclusion=None)]}
                if 102 in watched and later is not None:
                    runs = [later] if later["id"] in (101, 102) else [later, scheduled]
                    return {"total_count": len(runs), "workflow_runs": runs}
                newer = scheduled if 102 in watched else dict(scheduled, status="in_progress", conclusion=None)
                return {"total_count": 2, "workflow_runs": [newer, original]}
            records = [(original, "success"), (scheduled, verdict)]
            if later is not None:
                records.append((later, "skipped" if later["id"] == 102 else "success"))
            for ci_run, conclusion in records:
                run_id, attempt = ci_run["id"], ci_run["run_attempt"]
                endpoint = f"repos/{REPO}/actions/runs/{run_id}/attempts/{attempt}"
                if path == endpoint:
                    return ci_run
                if path == f"{endpoint}/jobs?per_page=100":
                    return {"total_count": 1, "jobs": [make_coverage_job(run_id, MAIN_SHA, conclusion=conclusion, attempt=attempt)]}
            if later is not None and later["id"] == 102 and path == f"repos/{REPO}/actions/runs/102":
                return later
            if path == f"repos/{REPO}/actions/workflows/release.yml/runs?branch=main&event=workflow_run&per_page=10":
                return {"workflow_runs": [make_release_run(207, MOVED_SHA, 103, 1), make_release_run(205, MOVED_SHA, 102, 1)]}
            raise AssertionError(f"Unexpected API path: {path}")

        with (
            patch.object(cut_release.coverage, "api", side_effect=fake_api),
            patch.object(cut_release, "dispatch_workflow", return_value=206) as dispatch,
            patch.object(cut_release, "watch_run", side_effect=watch),
        ):
            if outcome is subprocess.CalledProcessError or isinstance(outcome, str):
                expected = self.assertRaisesRegex(ValueError, outcome) if isinstance(outcome, str) else self.assertRaises(outcome)
                with expected:
                    cut_release.cut_release(REPO)
                dispatch.assert_not_called()
                self.assertEqual(watched, [101, 102])
            else:
                ci_run_id, release_run_id = outcome
                self.assertEqual(cut_release.cut_release(REPO), (ci_run_id, MAIN_SHA, release_run_id))
                self.assertEqual(watched, [101, 102, release_run_id])
                if release_run_id == 206:
                    dispatch.assert_called_once_with(REPO, "release.yml", source_sha=MAIN_SHA, publish=True)
                else:
                    dispatch.assert_not_called()

    def test_reuses_passing_ci_even_after_newer_noop_scheduled_run(self):
        passing_ci = make_ci_run(101, MAIN_SHA, event="workflow_dispatch")
        noop_ci = make_ci_run(102, MAIN_SHA, event="schedule")

        def fake_api(path):
            if path == f"repos/{REPO}/commits/main":
                return {"sha": MAIN_SHA}
            if path.startswith(f"repos/{REPO}/actions/workflows/ci.yml/runs?branch=main&head_sha={MAIN_SHA}"):
                return {"total_count": 2, "workflow_runs": [passing_ci, noop_ci]}
            if path == f"repos/{REPO}/actions/runs/102/attempts/1/jobs?per_page=100":
                return {"total_count": 1, "jobs": [make_coverage_job(102, MAIN_SHA, conclusion="skipped")]}
            if path == f"repos/{REPO}/actions/runs/101/attempts/1":
                return passing_ci
            if path == f"repos/{REPO}/actions/runs/101/attempts/1/jobs?per_page=100":
                return {"total_count": 1, "jobs": [make_coverage_job(101, MAIN_SHA, conclusion="success")]}
            raise AssertionError(f"Unexpected API path: {path}")

        with (
            patch.object(cut_release.coverage, "api", side_effect=fake_api),
            patch.object(cut_release, "dispatch_workflow", return_value=202) as dispatch,
            patch.object(cut_release, "watch_run") as watch,
        ):
            result = cut_release.cut_release(REPO)

        self.assertEqual(result, (101, MAIN_SHA, 202))
        dispatch.assert_called_once_with(REPO, "release.yml", source_sha=MAIN_SHA, publish=True)
        watch.assert_called_once_with(REPO, 202)


if __name__ == "__main__":
    unittest.main()
