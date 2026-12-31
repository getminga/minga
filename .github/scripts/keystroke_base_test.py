"""Only an earlier, fully tested main revision can serve as a latency reference."""

import unittest
from unittest.mock import patch

import keystroke_base


REPO = "getminga/minga"
BASE = "a" * 40
HEAD = "b" * 40


def run(run_id, sha, **changes):
    return dict({
        "id": run_id, "head_sha": sha, "head_branch": "main", "run_attempt": 2,
        "path": ".github/workflows/ci.yml", "event": "workflow_dispatch",
        "repository": {"full_name": REPO}, "head_repository": {"full_name": REPO},
        "status": "completed", "conclusion": "success",
    }, **changes)


def verdict(run_id, conclusion):
    return {"total_count": 1, "jobs": [{
        "name": "Release coverage", "run_id": run_id, "run_attempt": 2,
        "head_sha": BASE, "status": "completed", "conclusion": conclusion,
    }]}


class KeystrokeBaseTest(unittest.TestCase):
    def test_skips_self_unrelated_history_forks_prs_and_duplicates(self):
        candidate = run(3, BASE, event="schedule")
        runs = [run(9, HEAD), run(8, "c" * 40), run(7, BASE, head_repository={"full_name": "fork/minga"}),
                run(6, BASE, event="pull_request"), run(5, BASE), candidate]
        endpoint = f"repos/{REPO}/actions/runs/3/attempts/2"
        responses = {
            f"repos/{REPO}/actions/workflows/ci.yml/runs?branch=main&status=success&per_page=100&page=1": {"workflow_runs": runs},
            f"repos/{REPO}/actions/runs/5/attempts/2/jobs?per_page=100": verdict(5, "skipped"),
            endpoint: candidate, f"{endpoint}/jobs?per_page=100": verdict(3, "success"),
            f"repos/{REPO}/actions/workflows/ci.yml/runs?branch=main&head_sha={BASE}&per_page=100": {"total_count": 2, "workflow_runs": [runs[-2], candidate]},
        }
        with patch.object(keystroke_base.coverage, "api", side_effect=responses.__getitem__):
            self.assertEqual(BASE, keystroke_base.previous_main(REPO, {BASE}))

    def test_searches_past_a_full_page_and_rejects_the_wrong_attempt(self):
        candidate = run(3, BASE)
        responses = [{"workflow_runs": [run(9, HEAD)] * 100}, {"workflow_runs": [candidate]},
                     verdict(3, "success"), candidate, verdict(4, "success")]
        with patch.object(keystroke_base.coverage, "api", side_effect=responses), self.assertRaisesRegex(ValueError, "exact CI attempt"):
            keystroke_base.previous_main(REPO, {BASE})

    def test_later_substantive_failure_supersedes_an_earlier_pass(self):
        candidate = run(3, BASE)
        responses = [{"workflow_runs": [candidate]}, verdict(3, "success"), candidate, verdict(3, "success"),
                     {"total_count": 2, "workflow_runs": [run(4, BASE, conclusion="failure"), candidate]}]
        with patch.object(keystroke_base.coverage, "api", side_effect=responses), self.assertRaisesRegex(ValueError, "No earlier main"):
            keystroke_base.previous_main(REPO, {BASE})

    def test_no_eligible_history_does_not_compare_head_to_itself(self):
        with patch.object(keystroke_base.coverage, "api", return_value={"workflow_runs": [run(9, HEAD)]}), self.assertRaisesRegex(ValueError, "No earlier main"):
            keystroke_base.previous_main(REPO, {BASE})
