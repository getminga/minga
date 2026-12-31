"""Protected push coverage is bound to the GitHub run and attempt that passed."""

from contextlib import chdir
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import release_ci_coverage as coverage

REPO = "getminga/minga"
SOURCE = "a" * 40
ROOT = f"repos/{REPO}/actions"
RUN = f"{ROOT}/runs/100/attempts/2"
JOBS = f"{RUN}/jobs?per_page=100"
LATEST = f"{ROOT}/workflows/ci.yml/runs?branch=main&head_sha={SOURCE}&per_page=100"


class ReleaseCoverageTest(unittest.TestCase):
    def setUp(self):
        self.run = {
            "id": 100, "run_attempt": 2, "path": ".github/workflows/ci.yml", "event": "push", "head_branch": "main",
            "head_sha": SOURCE, "repository": {"full_name": REPO}, "head_repository": {"full_name": REPO},
            "status": "completed", "conclusion": "success",
        }
        self.job = {
            "name": "Release coverage", "head_sha": SOURCE, "run_id": 100,
            "run_attempt": 2, "status": "completed", "conclusion": "success",
        }
        self.responses = {RUN: self.run, JOBS: {"total_count": 1, "jobs": [self.job]}, LATEST: {"total_count": 1, "workflow_runs": [self.run]}}
        fetch = patch.object(coverage, "api", side_effect=self.responses.__getitem__)
        fetch.start()
        self.addCleanup(fetch.stop)

    def test_older_protected_revision_can_still_qualify_from_its_exact_attempt(self):
        coverage.require_coverage(REPO, SOURCE, 100, 2, latest=True)
        with patch.object(coverage.subprocess, "check_output", return_value=f"newer\n{SOURCE}\nroot\n"):
            self.assertEqual(coverage.source_generation(SOURCE), 2)
            self.assertEqual(coverage.source_generation("newer"), 3)
            with self.assertRaisesRegex(ValueError, "first-parent"):
                coverage.source_generation("side-branch")

    def test_green_outer_workflow_does_not_substitute_for_positive_coverage(self):
        for verdict in ("skipped", "cancelled", "failure"):
            with self.subTest(verdict=verdict):
                self.job["conclusion"] = verdict
                with self.assertRaisesRegex(ValueError, "did not pass release coverage"):
                    coverage.require_coverage(REPO, SOURCE, 100, 2)
        self.job["conclusion"] = "success"
        self.responses[JOBS]["jobs"].append(self.job)
        self.responses[JOBS]["total_count"] = 2
        with self.assertRaisesRegex(ValueError, "expected one release coverage verdict"):
            coverage.require_coverage(REPO, SOURCE, 100, 2)

    def test_unrelated_ci_producer_and_job_attempt_are_rejected(self):
        for key, value in (("head_repository", {"full_name": "fork/minga"}), ("head_sha", "b" * 40), ("event", "pull_request")):
            with self.subTest(key=key), patch.dict(self.run, {key: value}):
                with self.assertRaisesRegex(ValueError, "exact source and attempt"):
                    coverage.require_coverage(REPO, SOURCE, 100, 2)
        self.job["run_attempt"] = 1
        with self.assertRaisesRegex(ValueError, "did not pass release coverage"):
            coverage.require_coverage(REPO, SOURCE, 100, 2)

    def test_scheduled_and_manual_main_runs_qualify_for_release_coverage(self):
        for event in ("schedule", "workflow_dispatch"):
            with self.subTest(event=event), patch.dict(self.run, {"event": event}):
                coverage.require_coverage(REPO, SOURCE, 100, 2, latest=True)

    def test_superseded_attempt_cannot_publish_but_retains_historical_provenance(self):
        newer = dict(self.run, run_attempt=3, status="in_progress")
        self.responses[LATEST]["workflow_runs"] = [newer]
        with self.assertRaises(coverage.CoverageSuperseded) as error:
            coverage.require_coverage(REPO, SOURCE, 100, 2, latest=True)
        self.assertEqual(error.exception.newer_run, newer)
        coverage.require_coverage(REPO, SOURCE, 100, 2)

    def test_missing_attempt_cannot_fall_back_to_older_coverage(self):
        self.responses[LATEST]["workflow_runs"] = [dict(self.run, id=99)]
        with self.assertRaisesRegex(ValueError, "missing from the main run inventory"):
            coverage.require_coverage(REPO, SOURCE, 100, 2, latest=True)

    def test_noop_scheduled_run_does_not_supersede_or_hide_passing_coverage(self):
        noop_run = dict(self.run, id=101, run_attempt=1, event="schedule", status="completed", conclusion="success")
        noop_jobs = f"{ROOT}/runs/101/attempts/1/jobs?per_page=100"
        self.responses[noop_jobs] = {
            "total_count": 1,
            "jobs": [{"name": "Release coverage", "head_sha": SOURCE, "run_id": 101, "run_attempt": 1, "status": "completed", "conclusion": "skipped"}],
        }
        self.responses[LATEST] = {"total_count": 2, "workflow_runs": [self.run, noop_run]}
        coverage.require_coverage(REPO, SOURCE, 100, 2, latest=True)
        resolved = coverage.resolve_latest_coverage(REPO, SOURCE)
        self.assertEqual(resolved["id"], 100)
        self.assertEqual(resolved["run_attempt"], 2)

    def test_schedule_and_dispatch_reuse_each_others_exact_pass_even_with_another_waiter(self):
        for first, second in (("schedule", "workflow_dispatch"), ("workflow_dispatch", "schedule")):
            with self.subTest(first=first):
                self.run["event"] = first
                active = dict(self.run, id=101, event=second, status="in_progress", conclusion=None)
                self.responses[LATEST] = {"total_count": 3, "workflow_runs": [self.run, active, dict(active, id=102, status="pending")]}
                self.assertFalse(coverage.needs_main_ci(REPO, SOURCE, 101, second))
                self.run["conclusion"] = "failure"
                self.responses[f"repos/{REPO}/branches/main"] = {"commit": {"sha": SOURCE}}
                self.assertEqual(coverage.needs_main_ci(REPO, SOURCE, 101, second), second == "workflow_dispatch")
                self.run["conclusion"] = "success"

    def test_cut_release_queued_behind_a_failed_schedule_does_not_repeat_the_build(self):
        self.run.update(event="schedule", conclusion="failure")
        self.assertFalse(coverage.needs_main_ci(REPO, SOURCE, 101, "workflow_dispatch", cut_release=True))
        self.assertTrue(coverage.needs_main_ci(REPO, SOURCE, 101, "workflow_dispatch"))

    def test_release_waits_for_duplicate_to_record_its_verdict(self):
        waiter = dict(self.run, id=101, event="workflow_dispatch", run_attempt=1, status="pending", conclusion=None)
        self.responses[LATEST] = {"total_count": 2, "workflow_runs": [self.run, waiter]}
        self.responses[f"{ROOT}/runs/101/attempts/1/jobs?per_page=100"] = {
            "total_count": 1, "jobs": [dict(self.job, run_id=101, run_attempt=1, conclusion="skipped")]}
        with patch.object(coverage.time, "sleep", side_effect=lambda _: waiter.update(status="completed", conclusion="success")):
            coverage.require_latest_for_release(REPO, SOURCE, 100, 2)
        waiter.update(conclusion="failure")
        with self.assertRaises(coverage.CoverageSuperseded):
            coverage.require_latest_for_release(REPO, SOURCE, 100, 2)

    def test_duplicate_manual_request_does_not_hide_the_qualified_attempt(self):
        noop = dict(self.run, id=101, run_attempt=1, event="workflow_dispatch")
        self.responses[f"{ROOT}/runs/101/attempts/1/jobs?per_page=100"] = {
            "total_count": 1, "jobs": [dict(self.job, run_id=101, run_attempt=1, conclusion="skipped")]}
        self.responses[LATEST] = {"total_count": 2, "workflow_runs": [self.run, noop]}
        self.assertEqual(coverage.resolve_latest_coverage(REPO, SOURCE)["id"], 100)

    def test_substantive_scheduled_runs_still_supersede_older_passing_coverage(self):
        cases = (
            ("failed", {"status": "completed", "conclusion": "failure"}, "failure"),
            ("in_progress", {"status": "in_progress", "conclusion": None}, "in_progress"),
            ("passed", {"status": "completed", "conclusion": "success"}, "success"),
        )
        for label, run_patch, job_conclusion in cases:
            with self.subTest(case=label):
                newer_run = dict(self.run, id=101, run_attempt=1, event="schedule", **run_patch)
                newer_jobs = f"{ROOT}/runs/101/attempts/1/jobs?per_page=100"
                self.responses[newer_jobs] = {
                    "total_count": 1,
                    "jobs": [{"name": "Release coverage", "head_sha": SOURCE, "run_id": 101, "run_attempt": 1, "status": run_patch["status"], "conclusion": job_conclusion}],
                }
                self.responses[LATEST] = {"total_count": 2, "workflow_runs": [self.run, newer_run]}
                with self.assertRaisesRegex(ValueError, "has been superseded"):
                    coverage.require_coverage(REPO, SOURCE, 100, 2, latest=True)

    def test_list_source_runs_paginates_and_fails_closed_on_truncated_pages(self):
        run2 = dict(self.run, id=101, run_attempt=1)
        self.responses[LATEST] = {"total_count": 2, "workflow_runs": [self.run]}
        self.responses[f"{LATEST}&page=2"] = {"total_count": 2, "workflow_runs": [run2]}
        runs = coverage.list_source_runs(REPO, SOURCE)
        self.assertEqual([item["id"] for item in runs], [100, 101])

        self.responses[f"{LATEST}&page=2"] = {"total_count": 2, "workflow_runs": []}
        with self.assertRaisesRegex(ValueError, "incomplete source CI run inventory"):
            coverage.list_source_runs(REPO, SOURCE)

    def test_cli_resolve_latest_mode(self):
        import io
        import json
        from contextlib import redirect_stdout

        buf = io.StringIO()
        with patch("sys.argv", ["release_ci_coverage.py", REPO, SOURCE, "--resolve-latest"]), redirect_stdout(buf):
            coverage.main()
        self.assertEqual(json.loads(buf.getvalue()), {"id": 100, "run_attempt": 2})


class RollingGenerationTest(unittest.TestCase):
    def test_cutover_keeps_legacy_candidates_verifiable_and_assigns_numbers_by_release_run(self):
        self.enterContext(chdir(self.enterContext(tempfile.TemporaryDirectory())))
        self.enterContext(patch.dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1", GIT_TEMPLATE_DIR=""))

        def git(*args):
            return subprocess.check_output(["git", *args], text=True).strip()

        def commit(message):
            git("-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-qm", message, "--allow-empty")
            return git("rev-parse", "HEAD")

        git("init", "-q", "-b", "main")
        previous = commit("old numbering")
        git("switch", "-qc", "numbering")
        marker = Path(".github/rolling-release-run-baseline")
        marker.parent.mkdir()
        marker.write_text("784\n")
        git("add", str(marker))
        commit("switch numbering")
        git("switch", "-q", "main")
        git("-c", "user.name=Test", "-c", "user.email=test@example.com", "merge", "-q", "--no-ff", "--no-edit", "numbering")
        cutover = git("rev-parse", "HEAD")
        git("update-ref", "refs/remotes/origin/main", cutover)

        self.assertEqual(coverage.rolling_generation(previous, previous, 784), 1)
        # CI can finish for an older source after the workflow itself has switched.
        self.assertEqual(coverage.rolling_generation(previous, cutover, 785), 3)
        current = commit("advance main")
        git("update-ref", "refs/remotes/origin/main", current)
        self.assertEqual(coverage.rolling_generation(current, current, 786), 4)
        self.assertEqual(coverage.rolling_generation(previous, cutover, 785), 3)
        with self.assertRaisesRegex(ValueError, "cutover run baseline"):
            coverage.rolling_generation(current, current, 784)


if __name__ == "__main__":
    unittest.main()
