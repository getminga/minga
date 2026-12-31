"""Unit tests for the one-step Cut Release orchestrator."""

import json
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import call, patch

import cut_release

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


def run_response(status, body):
    return subprocess.CompletedProcess(
        ["gh", "api"], 0 if status == 200 else 1,
        stdout=f"HTTP/2.0 {status}\nContent-Type: application/json\n\n{json.dumps(body)}",
        stderr="" if status == 200 else f"gh: {body['message']} (HTTP {status})",
    )


class CutReleaseTest(unittest.TestCase):
    def setUp(self):
        patch.object(cut_release.time, "sleep", return_value=None).start()
        patch.object(cut_release, "published_tag", return_value="v0.1.0-dev.42").start()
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
            if path.startswith(f"repos/{REPO}/actions/workflows/release.yml/runs?"):
                return {"workflow_runs": []}
            raise AssertionError(f"Unexpected API path: {path}")

        with tempfile.TemporaryDirectory() as tmpdir:
            summary_path = Path(tmpdir) / "summary.md"
            with (
                patch.object(cut_release.coverage, "api", side_effect=fake_api),
                patch.object(cut_release, "dispatch_workflow", return_value=202) as dispatch,
                patch.object(cut_release, "watch_run", return_value={"id": 202}) as watch,
            ):
                result = cut_release.cut_release(REPO, summary_file=str(summary_path))

            self.assertEqual(result, (101, MAIN_SHA, 202))
            dispatch.assert_called_once_with(REPO, "release.yml", source_sha=MAIN_SHA, publish=True, ci_run_id="101", ci_attempt="1")
            watch.assert_called_once_with(REPO, 202, ci=ci_run, just_dispatched=True)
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
            if path == f"repos/{REPO}/actions/workflows/release.yml/runs?branch=main&per_page=100":
                return {"workflow_runs": [other_ci_release, previous_attempt_release, matched_release]}
            raise AssertionError(f"Unexpected API path: {path}")

        with (
            patch.object(cut_release.coverage, "api", side_effect=fake_api),
            patch.object(cut_release, "dispatch_workflow") as dispatch,
            patch.object(cut_release, "watch_run", side_effect=[completed_ci, matched_release]) as watch,
        ):
            result = cut_release.cut_release(REPO)

        self.assertEqual(result, (101, MAIN_SHA, 205))
        dispatch.assert_not_called()
        self.assertEqual(watch.call_args_list, [call(REPO, 101, attempt=2, requalifying=False), call(REPO, 205, ci=completed_ci, just_dispatched=False)])

    def test_both_dispatches_survive_initial_404s_without_repeating_either_post(self):
        completed_ci = make_ci_run(105, MOVED_SHA, event="workflow_dispatch")
        release = dict(completed_ci, id=210, path=".github/workflows/release.yml",
                       display_title="Publish rolling release from CI 105 attempt 1")
        missing = run_response(404, {"message": "Not Found"})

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
            if path == f"repos/{REPO}/actions/workflows/release.yml/runs?branch=main&per_page=100":
                return {"workflow_runs": [make_release_run(208, MOVED_SHA, 104, 1)]}
            raise AssertionError(f"Unexpected API path: {path}")

        def fake_dispatch_api(args, *, input, text):
            self.assertIn("POST", args)
            self.assertIn("X-GitHub-Api-Version: 2026-03-10", args)
            payload = json.loads(input)
            if f"repos/{REPO}/actions/workflows/ci.yml/dispatches" in args:
                self.assertEqual(payload, {"ref": "main", "inputs": {"cut_release": True}})
                return '{"workflow_run_id": 105}'
            if f"repos/{REPO}/actions/workflows/release.yml/dispatches" in args:
                self.assertEqual(payload, {"ref": "main", "inputs": {"source_sha": MOVED_SHA, "publish": True, "ci_run_id": "105", "ci_attempt": "1"}})
                return '{"workflow_run_id": 210}'
            raise AssertionError(f"Unexpected dispatch: {args}")

        with (
            patch.object(cut_release.coverage, "api", side_effect=fake_api),
            patch.object(subprocess, "check_output", side_effect=fake_dispatch_api) as dispatch,
            patch.object(subprocess, "run", side_effect=[
                missing, run_response(200, completed_ci),
                missing, missing, run_response(200, release),
            ]) as lookup,
        ):
            result = cut_release.cut_release(REPO)

        self.assertEqual(result, (105, MOVED_SHA, 210))
        self.assertEqual(dispatch.call_count, 2)
        self.assertEqual([request.args[0] for request in lookup.call_args_list], [
            ["gh", "api", f"repos/{REPO}/actions/runs/{run_id}", "--include"]
            for run_id in (105, 105, 210, 210, 210)
        ])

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

        dispatch.assert_called_once_with(REPO, "ci.yml", cut_release=True)
        watch.assert_called_once_with(REPO, 105, just_dispatched=True, requalifying=False)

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

        def watch(repo, run_id, **kwargs):
            self.assertEqual(repo, REPO)
            watched.append(run_id)
            if run_id == 102 and verdict == "failure" and later is None:
                raise subprocess.CalledProcessError(1, ["gh", "run", "watch", "102"])
            return {101: original, 102: scheduled, 103: later}.get(run_id, {"id": run_id})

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
            if path == f"repos/{REPO}/actions/workflows/release.yml/runs?branch=main&per_page=100":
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
                    dispatch.assert_called_once_with(REPO, "release.yml", source_sha=MAIN_SHA, publish=True, ci_run_id="101", ci_attempt="1")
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
            if path.startswith(f"repos/{REPO}/actions/workflows/release.yml/runs?"):
                return {"workflow_runs": []}
            raise AssertionError(f"Unexpected API path: {path}")

        with (
            patch.object(cut_release.coverage, "api", side_effect=fake_api),
            patch.object(cut_release, "dispatch_workflow", return_value=202) as dispatch,
            patch.object(cut_release, "watch_run", return_value={"id": 202}) as watch,
        ):
            result = cut_release.cut_release(REPO)

        self.assertEqual(result, (101, MAIN_SHA, 202))
        dispatch.assert_called_once_with(REPO, "release.yml", source_sha=MAIN_SHA, publish=True, ci_run_id="101", ci_attempt="1")
        watch.assert_called_once_with(REPO, 202, ci=passing_ci, just_dispatched=True)


class RetryTest(unittest.TestCase):
    def setUp(self):
        self.sleep = self.enterContext(patch.object(cut_release.time, "sleep"))
        self.api = self.enterContext(patch.object(cut_release.coverage, "api"))
        self.rerun = self.enterContext(patch.object(subprocess, "check_call"))
        self.dispatch = self.enterContext(patch.object(cut_release, "dispatch_workflow"))
        self.ci = make_ci_run(111, MAIN_SHA, attempt=3)
        self.latest = self.enterContext(patch.object(cut_release.coverage, "latest_substantive_run", return_value=self.ci))
        self.release = dict(self.ci, **make_release_run(222, MOVED_SHA, 111, 3))
        self.release.update(path=".github/workflows/release.yml", status="completed", run_attempt=1)
        self.publisher = {"name": "Publish the rolling release and Homebrew packages", "conclusion": "success",
                          "steps": [{"name": "Publish verified prerelease v0.1.0-dev.99", "conclusion": "success"}]}
        self.jobs = {"total_count": 1, "jobs": [self.publisher]}

    def test_permanent_dispatch_404_stops_after_bounded_backoff(self):
        self.dispatch.return_value = 222
        with (patch.object(cut_release, "find_release", return_value=None),
              patch.object(subprocess, "run", return_value=run_response(404, {"message": "Not Found"})),
              self.assertRaisesRegex(ValueError, "runs/222 still returned HTTP 404")):
            cut_release.trigger_and_watch_release(REPO, self.ci, check_workflow_run=False)
        self.assertEqual(self.sleep.call_args_list, [call(n) for n in (1, 2, 4, 8, 15, 30)])
        self.dispatch.assert_called_once()
        self.rerun.assert_not_called()

    def test_other_http_errors_do_not_retry_even_if_body_mentions_404(self):
        for status in (403, 429, 500):
            with (self.subTest(status=status),
                  patch.object(subprocess, "run", return_value=run_response(status, {"message": "not HTTP 404"})),
                  self.assertRaisesRegex(ValueError, f"HTTP {status}")):
                cut_release.watch_run(REPO, 111, just_dispatched=True)
        self.sleep.assert_not_called()
        self.rerun.assert_not_called()

    def test_visibility_retry_ends_at_first_read_and_preserves_identity_checks(self):
        queued = dict(self.ci, status="queued", conclusion=None)
        with patch.object(subprocess, "run", return_value=run_response(200, queued)) as lookup:
            self.api.side_effect = subprocess.CalledProcessError(1, ["gh", "api"], stderr="gh: Not Found (HTTP 404)")
            with self.assertRaises(subprocess.CalledProcessError):
                cut_release.watch_run(REPO, 111, just_dispatched=True)
            lookup.assert_called_once()
        with (patch.object(subprocess, "run", side_effect=[
                  run_response(404, {"message": "Not Found"}), run_response(200, dict(self.ci, id=112))]),
              self.assertRaisesRegex(ValueError, "unexpected workflow run")):
            cut_release.watch_run(REPO, 111, just_dispatched=True)
        self.rerun.assert_not_called()

    def test_repeated_misses_wait_for_new_attempt_and_rerun_only_the_missing_job(self):
        runs = []
        for attempt in range(1, 7):
            failed = make_ci_run(111, MAIN_SHA, attempt=attempt, conclusion="failure")
            runs.extend([failed, failed, failed])  # completion, preflight and a stale response after the POST
        self.api.side_effect = [*runs, make_ci_run(111, MAIN_SHA, attempt=7)]
        with patch.object(cut_release, "next_retry", side_effect=range(70, 76)):
            result = cut_release.watch_run(REPO, 111)
        self.assertEqual(result["run_attempt"], 7)
        self.assertEqual([c.args[0][-1] for c in self.rerun.call_args_list],
                         [f"repos/{REPO}/actions/jobs/{job}/rerun" for job in range(70, 76)])
        self.assertEqual([c.args[0] for c in self.sleep.call_args_list if c.args[0] >= 60], [60, 120, 240, 480, 600, 600])
        self.dispatch.assert_not_called()

    def test_existing_real_failure_does_not_dispatch_a_new_ci(self):
        failed = make_ci_run(111, MAIN_SHA, conclusion="failure")
        self.latest.return_value = failed
        self.api.return_value = failed
        with patch.object(cut_release, "next_retry", return_value=None), self.assertRaisesRegex(ValueError, "not a confirmed"):
            cut_release.ensure_ci_passes(REPO, MAIN_SHA)
        self.rerun.assert_not_called()
        self.dispatch.assert_not_called()

    def test_newer_run_during_backoff_wins_instead_of_rerunning_old_job(self):
        failed = make_ci_run(111, MAIN_SHA, conclusion="failure")
        newer = make_ci_run(112, MAIN_SHA)
        self.latest.return_value = newer
        self.api.side_effect = [failed, failed, newer]
        with patch.object(cut_release, "next_retry", return_value=78):
            self.assertEqual(cut_release.watch_run(REPO, 111), newer)
        self.rerun.assert_not_called()

    def test_scheduled_recovery_only_adopts_unhandled_main_shortages(self):
        failed = make_ci_run(111, MAIN_SHA, conclusion="failure")
        self.api.side_effect = [failed, dict(self.release, conclusion="failure"), self.ci,
                                dict(failed, event="workflow_dispatch"), dict(failed, run_attempt=2),
                                dict(failed, head_repository={"full_name": "fork/minga"}), failed]
        with patch.object(cut_release, "next_retry", side_effect=[73, 74, None]):
            self.assertEqual(cut_release.scheduled_recovery(REPO, "111"), "111:1")
            self.assertEqual(cut_release.scheduled_recovery(REPO, "222"), "111:3:222:1")
            for reason in ("manual", "already handled", "fork", "real failure"):
                with self.subTest(reason=reason):
                    self.assertIsNone(cut_release.scheduled_recovery(REPO, "111"))

    def test_release_resumes_the_same_candidate_and_confirms_publication(self):
        failed = dict(self.release, conclusion="failure")
        public = dict(draft=False, target_commitish=MAIN_SHA, published_at="2026-12-30", tag_name="v0.1.0-dev.99")
        self.api.side_effect = [self.ci, failed, failed, dict(self.release, run_attempt=2), self.jobs, public]
        with patch.object(cut_release, "next_retry", return_value=71), patch.object(cut_release.coverage, "require_coverage") as qualify:
            self.assertEqual(cut_release.cut_release(REPO, resume="111:3:222:1"), (111, MAIN_SHA, 222))
        qualify.assert_called_with(REPO, MAIN_SHA, 111, 3, latest=True)
        self.rerun.assert_called_once_with(["gh", "api", "--method", "POST", f"repos/{REPO}/actions/jobs/71/rerun"])
        self.dispatch.assert_not_called()

    def test_draft_denial_after_runner_retry_qualifies_new_main_before_publishing(self):
        failed = dict(self.release, conclusion="failure", run_attempt=2)
        newer = make_ci_run(333, MOVED_SHA, event="workflow_dispatch")
        newer["actor"] = {"login": "github-actions[bot]"}
        replacement = dict(self.release, id=444, event="workflow_dispatch",
                           display_title="Publish rolling release from CI 333 attempt 1")
        public = dict(draft=False, target_commitish=MOVED_SHA, published_at="2026-12-31", tag_name="v0.1.0-dev.99")
        diff = {"status": "ahead", "base_commit": {"sha": MAIN_SHA},
                "files": [{"status": "modified", "filename": ".github/workflows/ci.yml"}]}
        self.api.side_effect = [self.ci, failed, {"sha": MOVED_SHA}, diff, failed, {"workflow_runs": []}, self.jobs, public]
        self.latest.return_value = None
        self.dispatch.side_effect = [333, 444]
        with (patch.object(cut_release, "next_retry", return_value=cut_release.DraftDenied(MAIN_SHA)),
              patch.object(cut_release, "read_dispatched_run", side_effect=[newer, replacement]),
              patch.object(cut_release.coverage, "is_noop_run", return_value=False),
              patch.object(cut_release.coverage, "require_coverage") as qualify):
            result = cut_release.cut_release(REPO, resume="111:3:222:2")
        self.assertEqual(result, (333, MOVED_SHA, 444))
        qualify.assert_called_with(REPO, MOVED_SHA, 333, 1, latest=True)
        self.assertEqual(self.dispatch.call_args_list, [
            call(REPO, "ci.yml", cut_release=True),
            call(REPO, "release.yml", source_sha=MOVED_SHA, publish=True, ci_run_id="333", ci_attempt="1"),
        ])
        self.rerun.assert_not_called()

    def test_normal_ci_continuation_after_runner_retry_dispatches_missing_preparation(self):
        self.api.side_effect = [self.ci, {"workflow_runs": []}]
        self.dispatch.return_value = 222
        release = dict(self.release, event="workflow_dispatch", display_title="Publish rolling release from CI 111 attempt 3")
        with (patch.object(cut_release.coverage, "is_noop_run", return_value=False),
              patch.object(cut_release.coverage, "require_coverage") as qualify,
              patch.object(cut_release, "read_dispatched_run", return_value=release),
              patch.object(cut_release, "published_tag", return_value="v0.1.0-dev.99")):
            self.assertEqual(cut_release.cut_release(REPO, resume="111:3"), (111, MAIN_SHA, 222))
        qualify.assert_called_once_with(REPO, MAIN_SHA, 111, 3, latest=True)
        self.dispatch.assert_called_once_with(REPO, "release.yml", source_sha=MAIN_SHA, publish=True, ci_run_id="111", ci_attempt="3")

    def test_requalification_handoff_keeps_waiting_for_scheduled_preparation(self):
        self.latest.return_value = dict(self.ci, status="queued", conclusion=None)
        self.api.return_value = self.latest.return_value
        self.dispatch.return_value = 555
        with patch.object(cut_release, "HANDOFF_AT", 0), self.assertRaises(cut_release.Continued):
            cut_release.ensure_ci_passes(REPO, MAIN_SHA, requalifying=True)
        continuation = self.dispatch.call_args.kwargs["resume"]
        self.dispatch.reset_mock()
        self.api.side_effect = [self.ci, {"workflow_runs": []}, {"workflow_runs": [self.release]}, self.release]
        with (patch.object(cut_release.coverage, "is_noop_run", return_value=False),
              patch.object(cut_release.coverage, "require_coverage"),
              patch.object(cut_release, "published_tag", return_value="v0.1.0-dev.99")):
            self.assertEqual(cut_release.cut_release(REPO, resume=continuation), (111, MAIN_SHA, 222))
        self.dispatch.assert_not_called()

    def test_requalification_follows_late_automatic_preparation_without_competing_with_it(self):
        self.api.side_effect = [{"workflow_runs": []}, {"workflow_runs": []}, {"workflow_runs": [self.release]}, self.release]
        result = cut_release.trigger_and_watch_release(REPO, self.ci, check_workflow_run=False, requalifying=True)
        self.assertEqual(result, 222)
        self.dispatch.assert_not_called()

    def test_requalification_does_not_start_duplicate_packages_when_automatic_run_is_missing(self):
        self.api.return_value = {"workflow_runs": []}
        with self.assertRaisesRegex(ValueError, "No automatic release"):
            cut_release.trigger_and_watch_release(REPO, self.ci, check_workflow_run=False, requalifying=True)
        self.dispatch.assert_not_called()

    def test_draft_denial_needs_workflow_changes_on_a_newer_main_for_this_source(self):
        failed = dict(self.release, conclusion="failure")
        for source, head, status, files in (
            (MOVED_SHA, MOVED_SHA, "ahead", []),
            (MAIN_SHA, MAIN_SHA, "identical", []),
            (MAIN_SHA, MOVED_SHA, "ahead", [{"status": "modified", "filename": "lib/minga.ex"}]),
            (MAIN_SHA, MOVED_SHA, "diverged", [{"status": "modified", "filename": ".github/workflows/ci.yml"}]),
        ):
            diff = {"status": status, "base_commit": {"sha": MAIN_SHA}, "files": files}
            self.api.side_effect = [failed, {"sha": head}, diff]
            with (self.subTest(source=source, head=head, status=status),
                  patch.object(cut_release, "next_retry", return_value=cut_release.DraftDenied(source)),
                  self.assertRaisesRegex(ValueError, "draft (denial|creation)")):
                cut_release.watch_run(REPO, 222, ci=self.ci)
        self.rerun.assert_not_called()
        self.dispatch.assert_not_called()

    def test_maintainer_rerun_during_workflow_comparison_keeps_the_same_source(self):
        failed = dict(self.release, conclusion="failure")
        diff = {"status": "ahead", "base_commit": {"sha": MAIN_SHA},
                "files": [{"status": "removed", "filename": ".github/workflows/old.yml"}]}
        recovered = dict(self.release, run_attempt=2)
        self.api.side_effect = [failed, {"sha": MOVED_SHA}, diff, recovered, recovered]
        with patch.object(cut_release, "next_retry", return_value=cut_release.DraftDenied(MAIN_SHA)):
            self.assertEqual(cut_release.watch_run(REPO, 222, ci=self.ci), recovered)
        self.dispatch.assert_not_called()

    def test_no_success_for_draft_unrelated_or_stable_publication(self):
        public = dict(draft=False, target_commitish=MAIN_SHA, published_at="2026-12-30", tag_name="v0.1.0-dev.99")
        for release in (dict(public, draft=True), dict(public, target_commitish=MOVED_SHA), dict(public, tag_name="v0.1.0"),
                        dict(public, tag_name="v0.1.0-dev.98")):
            self.api.side_effect = [self.jobs, release]
            with self.assertRaisesRegex(ValueError, "No published"):
                cut_release.published_tag(REPO, MAIN_SHA, 222)

    def test_stale_or_failed_publication_never_counts_an_earlier_tag(self):
        self.api.return_value = self.jobs
        self.publisher["steps"][0]["conclusion"] = "skipped"
        with self.assertRaisesRegex(ValueError, "stale"):
            cut_release.published_tag(REPO, MAIN_SHA, 222)
        self.publisher["steps"][0]["conclusion"] = "success"
        self.publisher["conclusion"] = "failure"
        with self.assertRaisesRegex(ValueError, "No successful publisher"):
            cut_release.published_tag(REPO, MAIN_SHA, 222)

    def test_manual_publish_fallback_is_bound_to_the_ci_attempt(self):
        manual = dict(self.release, event="workflow_dispatch", display_title="Publish rolling release from CI 111 attempt 3")
        self.api.return_value = {"workflow_runs": [manual]}
        self.assertEqual(cut_release.find_release(REPO, self.ci), 222)
        self.assertIsNone(cut_release.find_release(REPO, dict(self.ci, run_attempt=4)))

    def test_dispatched_release_can_acquire_its_title_after_the_first_poll(self):
        release = dict(self.release, event="workflow_dispatch", display_title="Publish rolling release from CI 111 attempt 3")
        queued = dict(release, status="queued", conclusion=None, display_title="Prepare Release Candidate")
        self.api.side_effect = [queued, release]
        self.assertEqual(cut_release.watch_run(REPO, 222, ci=self.ci), release)
        self.rerun.assert_not_called()
        self.dispatch.assert_not_called()

    def test_handoff_waits_for_the_dispatched_title_before_transferring_the_watch(self):
        active = dict(self.release, event="workflow_dispatch", status="in_progress", conclusion=None,
                      display_title="Publish rolling release from CI 111 attempt 3")
        self.api.side_effect = [dict(active, display_title="Prepare Release Candidate"), active]
        with patch.object(cut_release, "HANDOFF_AT", 0), self.assertRaises(cut_release.Continued):
            cut_release.watch_run(REPO, 222, ci=self.ci)
        self.sleep.assert_called_once_with(cut_release.WATCH_INTERVAL_SECONDS)
        self.dispatch.assert_called_once_with(REPO, "cut-release.yml", resume="111:3:222:1")

    def test_queued_wrong_workflow_is_not_a_provisional_title(self):
        self.api.return_value = dict(self.release, status="queued", conclusion=None, path=".github/workflows/ci.yml")
        with self.assertRaisesRegex(ValueError, "does not match"):
            cut_release.watch_run(REPO, 222, ci=self.ci)
        self.sleep.assert_not_called()
        self.dispatch.assert_not_called()

    def test_wrong_final_title_blocks_retry_and_handoff(self):
        for status in ("completed", "in_progress"):
            self.api.return_value = dict(self.release, status=status, conclusion="failure" if status == "completed" else None,
                                         display_title="Prepare Release Candidate from CI 111 attempt 2")
            with (self.subTest(status=status), patch.object(cut_release, "HANDOFF_AT", 0),
                  patch.object(cut_release, "next_retry", return_value=71), self.assertRaisesRegex(ValueError, "does not match")):
                cut_release.watch_run(REPO, 222, ci=self.ci)
        self.rerun.assert_not_called()
        self.dispatch.assert_not_called()

    def test_unrelated_release_cannot_be_resumed(self):
        self.api.return_value = dict(self.release, display_title="Prepare Release Candidate from CI 111 attempt 2")
        with self.assertRaisesRegex(ValueError, "does not match"):
            cut_release.watch_run(REPO, 222, ci=self.ci)
        self.rerun.assert_not_called()

    def test_real_failure_or_cancellation_stops_after_a_capacity_retry(self):
        for conclusion in ("failure", "cancelled"):
            self.rerun.reset_mock()
            failed = make_ci_run(111, MAIN_SHA, conclusion="failure")
            self.api.side_effect = [failed, failed, dict(failed, conclusion=conclusion, run_attempt=2)]
            with patch.object(cut_release, "next_retry", side_effect=[70, None]), self.assertRaisesRegex(ValueError, "not a confirmed"):
                cut_release.watch_run(REPO, 111)
            self.rerun.assert_called_once()
            self.dispatch.assert_not_called()

    def test_long_shortage_hands_off_exact_attempt_without_a_second_build(self):
        self.api.return_value = dict(self.release, conclusion="failure")
        self.dispatch.return_value = 333
        with (patch.object(cut_release, "HANDOFF_AT", 0), patch.object(cut_release, "next_retry", return_value=72),
              patch.object(cut_release.coverage, "require_coverage"), self.assertRaisesRegex(cut_release.Continued, "333")):
            cut_release.watch_run(REPO, 222, ci=self.ci)
        self.dispatch.assert_called_once_with(REPO, "cut-release.yml", resume="111:3:222:2")

    def test_runner_limit_never_switches_commits_or_rebuilds_successful_jobs(self):
        self.api.return_value = make_ci_run(111, MAIN_SHA, attempt=51, conclusion="failure")
        with patch.object(cut_release, "next_retry", return_value=73), self.assertRaisesRegex(ValueError, "50 reruns"):
            cut_release.watch_run(REPO, 111)
        self.dispatch.assert_not_called()
        self.rerun.assert_not_called()


if __name__ == "__main__":
    unittest.main()
