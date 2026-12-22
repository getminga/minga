"""Unit tests for the one-step Cut Release orchestrator."""

import importlib.util
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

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


def make_release_run(run_id, sha, *, status="completed", conclusion="success", event="workflow_dispatch"):
    return {
        "id": run_id,
        "path": ".github/workflows/release.yml",
        "event": event,
        "head_branch": "main",
        "head_sha": sha,
        "status": status,
        "conclusion": conclusion,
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
        release_run = make_release_run(202, MAIN_SHA, status="queued", conclusion=None)
        release_list_calls = 0

        def fake_api(path):
            nonlocal release_list_calls
            if path == f"repos/{REPO}/commits/main":
                return {"sha": MAIN_SHA}
            if path.startswith(f"repos/{REPO}/actions/workflows/ci.yml/runs?branch=main&head_sha={MAIN_SHA}"):
                return {"total_count": 1, "workflow_runs": [ci_run]}
            if path == f"repos/{REPO}/actions/runs/101/attempts/1/jobs?per_page=100":
                return {"total_count": 1, "jobs": [make_coverage_job(101, MAIN_SHA)]}
            if path == f"repos/{REPO}/actions/workflows/release.yml/runs?branch=main&per_page=10":
                release_list_calls += 1
                return {"workflow_runs": [make_release_run(200, MAIN_SHA)]}
            if path == f"repos/{REPO}/actions/workflows/release.yml/runs?branch=main&event=workflow_dispatch&per_page=10":
                return {"workflow_runs": [release_run]}
            raise AssertionError(f"Unexpected API path: {path}")

        gh_calls = []
        with tempfile.TemporaryDirectory() as tmpdir:
            summary_path = Path(tmpdir) / "summary.md"
            with patch.object(cut_release.coverage, "api", side_effect=fake_api), patch.object(cut_release, "run_gh", side_effect=gh_calls.append):
                result = cut_release.cut_release(REPO, summary_file=str(summary_path))

            self.assertEqual(result, (101, MAIN_SHA, 202))
            self.assertEqual(gh_calls, [
                ["workflow", "run", "release.yml", "--repo", REPO, "--ref", "main", "-f", f"source_sha={MAIN_SHA}", "-f", "publish=true"],
                ["run", "watch", "202", "--repo", REPO, "--interval", "15", "--exit-status"],
            ])
            summary = summary_path.read_text(encoding="utf-8")
            self.assertIn(MAIN_SHA, summary)
            self.assertIn("actions/runs/101", summary)
            self.assertIn("actions/runs/202", summary)

    def test_waits_for_in_progress_ci_and_follows_workflow_run_release(self):
        in_progress_ci = make_ci_run(101, MAIN_SHA, status="in_progress", conclusion=None, event="schedule")
        completed_ci = make_ci_run(101, MAIN_SHA, status="completed", conclusion="success", event="schedule")
        triggered_release = make_release_run(205, MAIN_SHA, status="queued", conclusion=None, event="workflow_run")

        def fake_api(path):
            if path == f"repos/{REPO}/commits/main":
                return {"sha": MAIN_SHA}
            if path.startswith(f"repos/{REPO}/actions/workflows/ci.yml/runs?branch=main&head_sha={MAIN_SHA}"):
                run = in_progress_ci if not gh_calls else completed_ci
                return {"total_count": 1, "workflow_runs": [run]}
            if path == f"repos/{REPO}/actions/runs/101":
                return completed_ci
            if path == f"repos/{REPO}/actions/runs/101/attempts/1":
                return completed_ci
            if path == f"repos/{REPO}/actions/runs/101/attempts/1/jobs?per_page=100":
                return {"total_count": 1, "jobs": [make_coverage_job(101, MAIN_SHA)]}
            if path == f"repos/{REPO}/actions/workflows/release.yml/runs?branch=main&per_page=10":
                return {"workflow_runs": [make_release_run(200, MAIN_SHA)]}
            if path == f"repos/{REPO}/actions/workflows/release.yml/runs?branch=main&event=workflow_run&per_page=10":
                return {"workflow_runs": [triggered_release]}
            raise AssertionError(f"Unexpected API path: {path}")

        gh_calls = []
        with patch.object(cut_release.coverage, "api", side_effect=fake_api), patch.object(cut_release, "run_gh", side_effect=gh_calls.append):
            result = cut_release.cut_release(REPO)

        self.assertEqual(result, (101, MAIN_SHA, 205))
        self.assertEqual(gh_calls, [
            ["run", "watch", "101", "--repo", REPO, "--interval", "15", "--exit-status"],
            ["run", "watch", "205", "--repo", REPO, "--interval", "15", "--exit-status"],
        ])

    def test_dispatches_ci_then_uses_dispatched_sha_for_release(self):
        dispatched_ci = make_ci_run(105, MOVED_SHA, status="queued", conclusion=None, event="workflow_dispatch")
        completed_ci = make_ci_run(105, MOVED_SHA, status="completed", conclusion="success", event="workflow_dispatch")
        dispatched_release = make_release_run(210, MOVED_SHA, status="queued", conclusion=None, event="workflow_dispatch")

        def fake_api(path):
            if path == f"repos/{REPO}/commits/main":
                return {"sha": MAIN_SHA}
            if path.startswith(f"repos/{REPO}/actions/workflows/ci.yml/runs?branch=main&head_sha={MAIN_SHA}"):
                return {"total_count": 0, "workflow_runs": []}
            if path.startswith(f"repos/{REPO}/actions/workflows/ci.yml/runs?branch=main&head_sha={MOVED_SHA}"):
                return {"total_count": 1, "workflow_runs": [completed_ci]}
            if path == f"repos/{REPO}/actions/workflows/ci.yml/runs?branch=main&per_page=10":
                return {"workflow_runs": [make_ci_run(100, MAIN_SHA, conclusion="failure")]}
            if path == f"repos/{REPO}/actions/workflows/ci.yml/runs?branch=main&event=workflow_dispatch&per_page=10":
                return {"workflow_runs": [dispatched_ci]}
            if path == f"repos/{REPO}/actions/runs/105":
                return completed_ci
            if path == f"repos/{REPO}/actions/runs/105/attempts/1":
                return completed_ci
            if path == f"repos/{REPO}/actions/runs/105/attempts/1/jobs?per_page=100":
                return {"total_count": 1, "jobs": [make_coverage_job(105, MOVED_SHA)]}
            if path == f"repos/{REPO}/actions/workflows/release.yml/runs?branch=main&per_page=10":
                return {"workflow_runs": [make_release_run(200, MAIN_SHA)]}
            if path == f"repos/{REPO}/actions/workflows/release.yml/runs?branch=main&event=workflow_run&per_page=10":
                return {"workflow_runs": []}
            if path == f"repos/{REPO}/actions/workflows/release.yml/runs?branch=main&event=workflow_dispatch&per_page=10":
                return {"workflow_runs": [dispatched_release]}
            raise AssertionError(f"Unexpected API path: {path}")

        gh_calls = []
        with patch.object(cut_release.coverage, "api", side_effect=fake_api), patch.object(cut_release, "run_gh", side_effect=gh_calls.append):
            result = cut_release.cut_release(REPO)

        self.assertEqual(result, (105, MOVED_SHA, 210))
        self.assertEqual(gh_calls, [
            ["workflow", "run", "ci.yml", "--repo", REPO, "--ref", "main"],
            ["run", "watch", "105", "--repo", REPO, "--interval", "15", "--exit-status"],
            ["workflow", "run", "release.yml", "--repo", REPO, "--ref", "main", "-f", f"source_sha={MOVED_SHA}", "-f", "publish=true"],
            ["run", "watch", "210", "--repo", REPO, "--interval", "15", "--exit-status"],
        ])

    def test_aborts_before_release_when_ci_fails(self):
        dispatched_ci = make_ci_run(105, MAIN_SHA, status="queued", conclusion=None, event="workflow_dispatch")

        def fake_api(path):
            if path == f"repos/{REPO}/commits/main":
                return {"sha": MAIN_SHA}
            if path.startswith(f"repos/{REPO}/actions/workflows/ci.yml/runs?branch=main&head_sha={MAIN_SHA}"):
                return {"total_count": 0, "workflow_runs": []}
            if path == f"repos/{REPO}/actions/workflows/ci.yml/runs?branch=main&per_page=10":
                return {"workflow_runs": [make_ci_run(100, MAIN_SHA, conclusion="failure")]}
            if path == f"repos/{REPO}/actions/workflows/ci.yml/runs?branch=main&event=workflow_dispatch&per_page=10":
                return {"workflow_runs": [dispatched_ci]}
            if path == f"repos/{REPO}/actions/workflows/release.yml/runs?branch=main&per_page=10":
                return {"workflow_runs": []}
            raise AssertionError(f"Unexpected API path: {path}")

        gh_calls = []

        def fake_run_gh(args):
            gh_calls.append(args)
            if args[:2] == ["run", "watch"]:
                raise subprocess.CalledProcessError(1, ["gh", *args])

        with patch.object(cut_release.coverage, "api", side_effect=fake_api), patch.object(cut_release, "run_gh", side_effect=fake_run_gh):
            with self.assertRaises(subprocess.CalledProcessError):
                cut_release.cut_release(REPO)

        self.assertEqual(gh_calls, [
            ["workflow", "run", "ci.yml", "--repo", REPO, "--ref", "main"],
            ["run", "watch", "105", "--repo", REPO, "--interval", "15", "--exit-status"],
        ])

    def test_reuses_passing_ci_even_after_newer_noop_scheduled_run(self):
        passing_ci = make_ci_run(101, MAIN_SHA, event="workflow_dispatch")
        noop_ci = make_ci_run(102, MAIN_SHA, event="schedule")
        release_run = make_release_run(202, MAIN_SHA, status="queued", conclusion=None)

        def fake_api(path):
            if path == f"repos/{REPO}/commits/main":
                return {"sha": MAIN_SHA}
            if path.startswith(f"repos/{REPO}/actions/workflows/ci.yml/runs?branch=main&head_sha={MAIN_SHA}"):
                return {"total_count": 2, "workflow_runs": [passing_ci, noop_ci]}
            if path == f"repos/{REPO}/actions/runs/102/attempts/1/jobs?per_page=100":
                return {"total_count": 1, "jobs": [make_coverage_job(102, MAIN_SHA, conclusion="skipped")]}
            if path == f"repos/{REPO}/actions/runs/101/attempts/1/jobs?per_page=100":
                return {"total_count": 1, "jobs": [make_coverage_job(101, MAIN_SHA, conclusion="success")]}
            if path == f"repos/{REPO}/actions/workflows/release.yml/runs?branch=main&per_page=10":
                return {"workflow_runs": [make_release_run(200, MAIN_SHA)]}
            if path == f"repos/{REPO}/actions/workflows/release.yml/runs?branch=main&event=workflow_dispatch&per_page=10":
                return {"workflow_runs": [release_run]}
            raise AssertionError(f"Unexpected API path: {path}")

        gh_calls = []
        with patch.object(cut_release.coverage, "api", side_effect=fake_api), patch.object(cut_release, "run_gh", side_effect=gh_calls.append):
            result = cut_release.cut_release(REPO)

        self.assertEqual(result, (101, MAIN_SHA, 202))
        self.assertEqual(gh_calls, [
            ["workflow", "run", "release.yml", "--repo", REPO, "--ref", "main", "-f", f"source_sha={MAIN_SHA}", "-f", "publish=true"],
            ["run", "watch", "202", "--repo", REPO, "--interval", "15", "--exit-status"],
        ])


if __name__ == "__main__":
    unittest.main()
