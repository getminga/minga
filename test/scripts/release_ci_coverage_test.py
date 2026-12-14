"""Protected push coverage is bound to the GitHub run and attempt that passed."""

from contextlib import chdir
import importlib.util
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/release_ci_coverage.py"
SPEC = importlib.util.spec_from_file_location("release_ci_coverage", SCRIPT)
coverage = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(coverage)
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
        self.responses[LATEST]["workflow_runs"] = [dict(self.run, run_attempt=3, status="in_progress")]
        with self.assertRaisesRegex(ValueError, "has been superseded"):
            coverage.require_coverage(REPO, SOURCE, 100, 2, latest=True)
        coverage.require_coverage(REPO, SOURCE, 100, 2)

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

    def test_workflow_sha_requires_passing_main_coverage_when_distinct_from_source(self):
        coverage.require_coverage(REPO, SOURCE, 100, 2, latest=True, workflow_sha=SOURCE)

        wf_sha = "c" * 40
        wf_list = f"{ROOT}/workflows/ci.yml/runs?branch=main&head_sha={wf_sha}&per_page=100"
        wf_run = dict(self.run, id=200, run_attempt=1, head_sha=wf_sha, event="workflow_dispatch")
        wf_noop = dict(self.run, id=201, run_attempt=1, head_sha=wf_sha, event="schedule")
        self.responses[f"{ROOT}/runs/200/attempts/1"] = wf_run
        self.responses[f"{ROOT}/runs/200/attempts/1/jobs?per_page=100"] = {
            "total_count": 1,
            "jobs": [{"name": "Release coverage", "head_sha": wf_sha, "run_id": 200, "run_attempt": 1, "status": "completed", "conclusion": "success"}],
        }
        self.responses[f"{ROOT}/runs/201/attempts/1/jobs?per_page=100"] = {
            "total_count": 1,
            "jobs": [{"name": "Release coverage", "head_sha": wf_sha, "run_id": 201, "run_attempt": 1, "status": "completed", "conclusion": "skipped"}],
        }

        # No runs on workflow_sha yet.
        self.responses[wf_list] = {"total_count": 0, "workflow_runs": []}
        with self.assertRaisesRegex(ValueError, "workflow revision does not have passing main CI release coverage"):
            coverage.require_coverage(REPO, SOURCE, 100, 2, latest=True, workflow_sha=wf_sha)

        # Only a no-op scheduled run on workflow_sha.
        self.responses[wf_list] = {"total_count": 1, "workflow_runs": [wf_noop]}
        with self.assertRaisesRegex(ValueError, "workflow revision does not have passing main CI release coverage"):
            coverage.require_coverage(REPO, SOURCE, 100, 2, latest=True, workflow_sha=wf_sha)

        # Failed run on workflow_sha.
        failed_wf_run = dict(wf_run, conclusion="failure")
        self.responses[wf_list] = {"total_count": 1, "workflow_runs": [failed_wf_run]}
        self.responses[f"{ROOT}/runs/200/attempts/1"] = failed_wf_run
        with self.assertRaisesRegex(ValueError, "workflow revision does not have passing main CI release coverage"):
            coverage.require_coverage(REPO, SOURCE, 100, 2, latest=True, workflow_sha=wf_sha)

        # Passing substantive run on workflow_sha even when followed by a newer no-op scheduled run.
        self.responses[f"{ROOT}/runs/200/attempts/1"] = wf_run
        self.responses[wf_list] = {"total_count": 2, "workflow_runs": [wf_run, wf_noop]}
        coverage.require_coverage(REPO, SOURCE, 100, 2, latest=True, workflow_sha=wf_sha)

    def test_cli_resolve_latest_and_workflow_sha_modes(self):
        wf_sha = "c" * 40
        wf_list = f"{ROOT}/workflows/ci.yml/runs?branch=main&head_sha={wf_sha}&per_page=100"
        wf_run = dict(self.run, id=200, run_attempt=1, head_sha=wf_sha)
        self.responses[wf_list] = {"total_count": 1, "workflow_runs": [wf_run]}
        self.responses[f"{ROOT}/runs/200/attempts/1"] = wf_run
        self.responses[f"{ROOT}/runs/200/attempts/1/jobs?per_page=100"] = {
            "total_count": 1,
            "jobs": [{"name": "Release coverage", "head_sha": wf_sha, "run_id": 200, "run_attempt": 1, "status": "completed", "conclusion": "success"}],
        }

        import io
        import json
        from contextlib import redirect_stdout

        buf = io.StringIO()
        with patch("sys.argv", ["release_ci_coverage.py", REPO, SOURCE, "--resolve-latest", "--workflow-sha", wf_sha]), redirect_stdout(buf):
            coverage.main()
        self.assertEqual(json.loads(buf.getvalue()), {"id": 100, "run_attempt": 2})

        with patch("sys.argv", ["release_ci_coverage.py", REPO, SOURCE, "100", "2", "--latest", "--workflow-sha", "not-a-sha"]):
            with self.assertRaises(SystemExit) as cm:
                coverage.main()
            self.assertEqual(cm.exception.code, 1)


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
