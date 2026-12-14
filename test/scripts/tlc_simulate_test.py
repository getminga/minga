"""Unit tests for scripts/tlc-simulate and scripts/tla_simulate_issues.py."""

import importlib.machinery
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

SIM_PATH = ROOT / "scripts/tlc-simulate"
SIM_LOADER = importlib.machinery.SourceFileLoader("tlc_simulate", str(SIM_PATH))
SIM_SPEC = importlib.util.spec_from_loader("tlc_simulate", SIM_LOADER)
tlc_sim = importlib.util.module_from_spec(SIM_SPEC)
SIM_LOADER.exec_module(tlc_sim)

ISSUES_PATH = ROOT / "scripts/tla_simulate_issues.py"
ISSUES_SPEC = importlib.util.spec_from_file_location("tla_simulate_issues", ISSUES_PATH)
tla_issues = importlib.util.module_from_spec(ISSUES_SPEC)
ISSUES_SPEC.loader.exec_module(tla_issues)


class TlcSimulateTest(unittest.TestCase):
    def test_strip_properties_removes_temporal_sections_only(self) -> None:
        cfg = (
            "SPECIFICATION Spec\n\n"
            "CONSTANTS\n    MaxModals = 2\n\n"
            "INVARIANTS\n    TypeOK\n    NoDeadVisualSubmodes\n\n"
            "PROPERTIES\n    Progress\n    LivenessProp\n\n"
            "CHECK_DEADLOCK FALSE\n"
        )
        stripped = tlc_sim.strip_properties(cfg)
        self.assertIn("SPECIFICATION Spec", stripped)
        self.assertIn("MaxModals = 2", stripped)
        self.assertIn("NoDeadVisualSubmodes", stripped)
        self.assertIn("CHECK_DEADLOCK FALSE", stripped)
        self.assertNotIn("PROPERTIES", stripped)
        self.assertNotIn("Progress", stripped)
        self.assertNotIn("LivenessProp", stripped)

    def test_parse_tlc_output_extracts_seed_violation_and_counterexample(self) -> None:
        sample = (
            "TLC2 Version 2.19\n"
            "Running Random Simulation with seed -8253336942690027102 with 4 workers.\n"
            "Error: Invariant NoLeaderDuringPending is violated.\n"
            "Error: The behavior up to this point is:\n"
            "State 1: <Initial predicate>\n"
            "/\\ mode = \"normal\"\n"
        )
        parsed = tlc_sim.parse_tlc_output(sample)
        self.assertEqual(parsed["seed"], "-8253336942690027102")
        self.assertEqual(parsed["violation"], "NoLeaderDuringPending")
        self.assertIn("State 1: <Initial predicate>", parsed["counterexample"])
        self.assertEqual(tlc_sim.classify_run(False, 12, parsed), "fail")

    def test_classify_run_treats_clean_timeout_as_pass(self) -> None:
        parsed = tlc_sim.parse_tlc_output("Running Random Simulation with seed 12345 with 4 workers.\n")
        self.assertIsNone(parsed["violation"])
        self.assertEqual(tlc_sim.classify_run(True, -15, parsed), "pass")

    def test_issue_filer_deduplicates_and_creates_once(self) -> None:
        entry = {
            "protocol": "modal-fsm",
            "module": "ModalFSM",
            "config": "specs/modal-fsm/ModalFSM.cfg",
            "status": "fail",
            "seed": "7411409754009079117",
            "depth": 100,
            "violation": "NoLeaderDuringPending",
            "counterexample": "Error: Invariant NoLeaderDuringPending is violated.",
        }
        calls: list[list[str]] = []

        def fake_gh(args: list[str]) -> str:
            calls.append(args)
            return ""

        created = tla_issues.process_failures(
            [entry],
            repo="getminga/minga",
            sha="abc1234",
            run_url="https://github.com/getminga/minga/actions/runs/42",
            open_issues_override=[],
            gh_runner=fake_gh,
        )
        self.assertEqual(len(created), 1)
        self.assertEqual(created[0]["action"], "create")
        self.assertIn("TLA+ simulation failed: modal-fsm violated NoLeaderDuringPending", created[0]["title"])
        self.assertIn("<!-- tla-simulate:protocol=modal-fsm:violation=NoLeaderDuringPending -->", created[0]["body"])
        self.assertIn("--seed 7411409754009079117", created[0]["body"])

        marker = tla_issues.dedup_marker("modal-fsm", "NoLeaderDuringPending")
        commented = tla_issues.process_failures(
            [entry],
            repo="getminga/minga",
            sha="def5678",
            run_url="https://github.com/getminga/minga/actions/runs/43",
            open_issues_override=[{"number": 999, "title": "old", "body": f"header\n{marker}\n"}],
            gh_runner=fake_gh,
        )
        self.assertEqual(len(commented), 1)
        self.assertEqual(commented[0]["action"], "comment")
        self.assertEqual(commented[0]["issue_number"], 999)
        self.assertIn("--seed 7411409754009079117", commented[0]["body"])


if __name__ == "__main__":
    unittest.main()
