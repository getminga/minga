"""Cut Release retries require check-run evidence from the exact failed attempt."""

import subprocess
import unittest
from unittest.mock import patch

import runner_acquisition


REPO = "getminga/minga"
ROOT = f"repos/{REPO}"
JOBS = f"{ROOT}/actions/runs/100/attempts/2/jobs?per_page=100"
SHORTAGE = "The job was not acquired by Runner of type hosted even after multiple attempts"
GATE_STEP = "Require every substantive job to succeed"
COVERAGE_STEP = "Require full CI on main for this attempt"
COVERAGE_ERROR = "This attempt needs a passing full CI run on main. Fix any failing checks and select Re-run all jobs."


def job(job_id, name, conclusion="success", **fields):
    return {
        "id": job_id, "run_id": 100, "run_attempt": 2, "status": "completed", "name": name,
        "conclusion": conclusion, "check_run_url": f"https://api.github.com/{ROOT}/check-runs/{job_id + 500}",
        **fields,
    }


def annotation(message, level="failure"):
    return {"annotation_level": level, "message": message}


def annotations_path(job_id):
    return f"{ROOT}/check-runs/{job_id + 500}/annotations?per_page=100"


def failed_step(name):
    return {"name": name, "conclusion": "failure", "status": "completed"}


class RunnerAcquisitionTest(unittest.TestCase):
    def setUp(self):
        self.run = {"id": 100, "run_attempt": 2, "conclusion": "failure", "path": ".github/workflows/release.yml"}
        self.mac = job(1000, "Prepare macos_aarch64", "cancelled", steps=[], runner_id=0, runner_name="",
                       runner_group_id=0, runner_group_name="")
        self.jobs = [self.mac, job(1001, "Prepare linux_x86_64"), job(1002, "Prepare linux_aarch64"),
                     job(1003, "Verify uploaded final bytes and bind immutable candidate handle", "skipped"),
                     job(1004, "Publish the rolling release and Homebrew packages", "skipped"),
                     job(1005, "Report release preparation on the source commit")]
        self.responses = {annotations_path(1000): [annotation(SHORTAGE)]}
        fetch = patch.object(runner_acquisition.release_ci_coverage, "api", side_effect=self.fetch)
        fetch.start()
        self.addCleanup(fetch.stop)

    def fetch(self, path):
        response = self.responses[path]
        if isinstance(response, Exception):
            raise response
        return response

    def retry(self):
        self.responses.setdefault(JOBS, {"total_count": len(self.jobs), "jobs": self.jobs})
        return runner_acquisition.next_retry(REPO, self.run)

    def configure_ci(self):
        self.run["path"] = ".github/workflows/ci.yml"
        self.mac["name"] = "Swift (macOS worker)"
        self.jobs[:] = [self.mac, job(1001, "Swift (macOS performance)", "skipped"),
                        job(1002, "Release script checks", "skipped"), job(1003, "Test (Elixir)"),
                        job(1004, "CI gate", "failure", steps=[failed_step(GATE_STEP)]),
                        job(1005, "Release coverage", "failure", steps=[failed_step(COVERAGE_STEP)])]
        self.responses[annotations_path(1004)] = [
            annotation('CI gate failed: {"release-scripts": "skipped", "swift-tests": "abandoned"}'),
            annotation("Process completed with exit code 1."),
        ]
        self.responses[annotations_path(1005)] = [
            annotation(COVERAGE_ERROR), annotation("Process completed with exit code 1."),
        ]

    def test_release_report_can_succeed_after_the_macos_job_was_abandoned(self):
        self.assertEqual(self.retry(), 1000)

    def test_draft_denial_requires_the_only_failure_to_be_the_exact_publish_step(self):
        source = "a" * 40
        denial = annotation(f"GitHub denied draft creation for {source} with the built-in token.")
        publish = failed_step("Publish verified prerelease v0.1.0-dev.3662")
        self.mac["conclusion"] = "success"
        self.jobs[3]["conclusion"] = "success"
        self.jobs[4].update(conclusion="failure", steps=[publish])
        self.responses[annotations_path(1004)] = [denial, annotation("Process completed with exit code 1.")]
        self.assertEqual(self.retry(), runner_acquisition.DraftDenied(source))
        with patch.dict(self.jobs[4], steps=[failed_step("Advance the formula and cask in one tap commit")]):
            self.assertIsNone(self.retry())
        with patch.dict(self.jobs[1], conclusion="failure"):
            self.assertIsNone(self.retry())
        for evidence in ([], [denial, annotation("another cause")], [annotation(denial["message"], "notice")]):
            with self.subTest(evidence=evidence):
                self.responses[annotations_path(1004)] = evidence
                self.assertIsNone(self.retry())

    def test_ci_accepts_only_verdict_failures_explained_by_abandoned_swift(self):
        self.configure_ci()
        self.assertEqual(self.retry(), 1000)

    def test_gate_can_fail_with_only_swift_if_the_scripts_passed(self):
        self.configure_ci()
        self.jobs[2]["conclusion"] = "success"
        self.responses[annotations_path(1004)][0] = annotation('CI gate failed: {"swift-tests": "abandoned"}')
        self.assertEqual(self.retry(), 1000)

    def test_gate_that_failed_for_any_other_reason_is_not_retryable(self):
        self.configure_ci()
        for evidence in (
            [],
            [annotation("Process completed with exit code 1.")],
            [annotation('CI gate failed: {"swift-tests": "abandoned", "test": "skipped"}')],
            [annotation('CI gate failed: {"swift-tests": "failure"}')],
            [annotation('CI gate failed: {"swift-tests":"abandoned","release-scripts":"old attempt"}')],
            [annotation('CI gate failed: {"swift-tests":"abandoned"}'), annotation("another cause")],
            [annotation("CI gate failed: invalid JSON")],
        ):
            with self.subTest(evidence=evidence):
                self.responses[annotations_path(1004)] = evidence
                self.assertIsNone(self.retry())

    def test_gate_skipped_scripts_must_agree_with_the_job_inventory(self):
        self.configure_ci()
        self.jobs[2]["conclusion"] = "success"
        self.assertIsNone(self.retry())

    def test_coverage_failure_must_be_exactly_its_expected_verdict(self):
        self.configure_ci()
        verdict = self.jobs[5]
        with patch.dict(verdict, steps=[failed_step("Set up job")]):
            self.assertIsNone(self.retry())
        self.responses[annotations_path(1005)].append(annotation("additional failure"))
        self.assertIsNone(self.retry())
        self.responses[annotations_path(1005)] = [annotation(COVERAGE_ERROR)]
        self.jobs[4]["conclusion"] = "success"
        self.assertIsNone(self.retry())

    def test_run_cancellation_timeout_and_other_workflows_are_never_retried(self):
        for fields in ({"conclusion": "cancelled"}, {"conclusion": "timed_out"}, {"conclusion": "success"},
                       {"status": "in_progress"}, {"path": ".github/workflows/swift-evidence.yml"}):
            with self.subTest(fields=fields), patch.dict(self.run, fields):
                self.assertIsNone(runner_acquisition.next_retry(REPO, self.run))

    def test_macos_must_not_have_started(self):
        for fields in ({"conclusion": "timed_out"}, {"runner_name": "GitHub Actions 321"}, {"runner_id": 321},
                       {"runner_group_name": "GitHub Actions"}, {"runner_group_id": 5},
                       {"steps": [failed_step("Set up job")]}, {"steps": None}):
            with self.subTest(fields=fields), patch.dict(self.mac, fields):
                self.assertIsNone(self.retry())

    def test_only_exact_hosted_failure_annotation_proves_acquisition_failure(self):
        for evidence in (
            [], [annotation(SHORTAGE, "warning")], [annotation(SHORTAGE + ".")],
            [annotation("The operation was canceled.")],
            [annotation(SHORTAGE.replace("hosted", "self-hosted"))],
            [annotation(SHORTAGE), annotation("The operation was canceled.")],
            [annotation(SHORTAGE)] + [annotation("Other notice", "notice")] * 99,
        ):
            with self.subTest(evidence=evidence[:2], count=len(evidence)):
                self.responses[annotations_path(1000)] = evidence
                self.assertIsNone(self.retry())

    def test_cannot_substitute_unrelated_job_or_second_acquisition_failure(self):
        self.configure_ci()
        self.jobs[1]["conclusion"] = "cancelled"
        self.responses[annotations_path(1001)] = [annotation(SHORTAGE)]
        with patch.dict(self.jobs[1], steps=[], runner_id=0, runner_name=""):
            self.assertIsNone(self.retry())
        self.mac["conclusion"] = "success"
        self.assertIsNone(self.retry())

    def test_release_with_real_error_or_user_cancelled_sibling_is_not_retryable(self):
        for conclusion in ("cancelled", "failure", "timed_out"):
            with self.subTest(conclusion=conclusion), patch.dict(self.jobs[1], conclusion=conclusion):
                self.assertIsNone(self.retry())

    def test_attempt_inventory_can_include_inherited_success_and_skips(self):
        self.jobs[1]["run_attempt"] = 1
        self.jobs[3]["run_attempt"] = 1
        self.assertEqual(self.retry(), 1000)
        for fields in ({"run_attempt": 1}, {"run_attempt": 3}, {"run_id": 101}):
            with self.subTest(fields=fields), patch.dict(self.mac, fields):
                self.assertIsNone(self.retry())

    def test_previous_attempt_gate_failure_is_not_current_evidence(self):
        self.configure_ci()
        self.jobs[4]["run_attempt"] = 1
        self.assertIsNone(self.retry())

    def test_reads_later_pages_before_classifying_the_attempt(self):
        first_page = [self.mac, *(job(2000 + i, f"Matrix job {i}") for i in range(99))]
        second_page = [self.jobs[1]]
        self.responses[JOBS] = {"total_count": 101, "jobs": first_page}
        self.responses[JOBS + "&page=2"] = {"total_count": 101, "jobs": second_page}
        self.assertEqual(self.retry(), 1000)
        second_page[0]["conclusion"] = "failure"
        self.assertIsNone(self.retry())

    def test_missing_duplicate_and_inconsistent_job_pages_fail_closed(self):
        first_page = [self.mac, *(job(2000 + i, f"Matrix job {i}") for i in range(99))]
        self.responses[JOBS] = {"total_count": 101, "jobs": first_page}
        for second_page in ({"total_count": 101, "jobs": []}, {"total_count": 101, "jobs": [first_page[-1]]},
                            {"total_count": 102, "jobs": [self.jobs[1]]}):
            with self.subTest(second_page=second_page):
                self.responses[JOBS + "&page=2"] = second_page
                self.assertIsNone(self.retry())

    def test_bad_check_url_or_api_failure_is_not_retryable(self):
        with patch.dict(self.mac, check_run_url="https://api.github.com/repos/other/minga/check-runs/1500"):
            self.assertIsNone(self.retry())
        self.responses[annotations_path(1000)] = subprocess.CalledProcessError(1, "gh api")
        self.assertIsNone(self.retry())


if __name__ == "__main__":
    unittest.main()
