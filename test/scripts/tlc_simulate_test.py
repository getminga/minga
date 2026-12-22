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

    def test_exhaustive_entries_report_each_config_scripts_tlc_checked(self) -> None:
        output = (
            "=== scroll: Scroll.cfg must pass\n"
            "Model checking completed. No error has been found.\n"
            "PASS scroll/Scroll.cfg (12 s)\n"
            "=== scroll: checks/wide.cfg must pass\n"
            "Error: Invariant TextStays is violated.\n"
            "State 1: <Initial predicate>\n"
            "FAIL scroll/checks/wide.cfg (40 s)\n"
        )
        entries = tlc_sim.exhaustive_entries("scroll", "Scroll", output, 1)
        self.assertEqual([(e["config"], e["status"]) for e in entries], [
            ("specs/scroll/Scroll.cfg", "pass"),
            ("specs/scroll/checks/wide.cfg", "fail"),
        ])
        failed = entries[1]
        self.assertEqual(failed["mode"], "exhaustive")
        self.assertEqual(failed["violation"], "TextStays")
        self.assertEqual(failed["duration_seconds"], 40.0)
        self.assertIn("State 1", failed["counterexample"])
        self.assertNotIn("PASS scroll/Scroll.cfg", failed["counterexample"])

    def test_exhaustive_entries_report_a_failure_before_any_config(self) -> None:
        output = "FAIL specs/scroll/Scroll.tla: the committed TLA+ translation is stale; run the PlusCal translator and commit it\n"
        entries = tlc_sim.exhaustive_entries("scroll", "Scroll", output, 1)
        self.assertEqual(len(entries), 1)
        self.assertEqual(entries[0]["status"], "fail")
        self.assertEqual(entries[0]["violation"], "ExitCode1")
        self.assertIn("translation is stale", entries[0]["counterexample"])

    def test_exhaustive_entries_fail_a_config_with_no_result_line(self) -> None:
        output = "=== scroll: checks/wide.cfg must pass\nError: TLC threw an unexpected exception.\n"
        entries = tlc_sim.exhaustive_entries("scroll", "Scroll", output, 1)
        self.assertEqual([(e["status"], e["violation"]) for e in entries], [("fail", "TLCError")])

    def test_exhaustive_entries_report_the_config_running_at_the_time_limit(self) -> None:
        output = (
            "=== scroll: Scroll.cfg must pass\nPASS scroll/Scroll.cfg (12 s)\n"
            "=== scroll: checks/wide.cfg must pass\nProgress(30) at 2026-12-18: 9,000,000 states generated\n"
        )
        entries = tlc_sim.exhaustive_entries("scroll", "Scroll", output, -15, timed_out=True)
        self.assertEqual([(e["config"], e["status"], e["violation"]) for e in entries], [
            ("specs/scroll/Scroll.cfg", "pass", None),
            ("specs/scroll/checks/wide.cfg", "fail", "Timeout"),
        ])

    def test_exhaustive_run_stops_at_its_time_limit(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            specs = Path(tmp)
            (specs / "scroll").mkdir()
            (specs / "scroll/Scroll.tla").write_text("")
            (specs / "scroll/Scroll.cfg").write_text("")
            original = tlc_sim.ROOT
            fake_root = Path(tmp) / "root"
            (fake_root / "scripts").mkdir(parents=True)
            script = fake_root / "scripts/tlc"
            script.write_text("#!/bin/sh\necho '=== scroll: checks/wide.cfg must pass'\nexec sleep 30\n")
            script.chmod(0o755)
            tlc_sim.ROOT = fake_root
            try:
                entries = tlc_sim.run_protocol_exhaustive("scroll", workers="1", seconds=1, specs_dir=specs)
            finally:
                tlc_sim.ROOT = original
        self.assertEqual([(e["config"], e["violation"]) for e in entries], [("specs/scroll/checks/wide.cfg", "Timeout")])

    def test_exhaustive_entries_name_a_temporal_violation(self) -> None:
        output = "=== scroll: checks/live.cfg must pass\nError: Temporal properties were violated.\nFAIL scroll/checks/live.cfg (5 s)\n"
        entries = tlc_sim.exhaustive_entries("scroll", "Scroll", output, 1)
        self.assertEqual(entries[0]["violation"], "TemporalProperties")

    def test_issue_filer_files_exhaustive_findings_per_config_under_their_own_label(self) -> None:
        entry = {
            "mode": "exhaustive",
            "protocol": "scroll",
            "module": "Scroll",
            "config": "specs/scroll/checks/wide.cfg",
            "status": "fail",
            "seed": None,
            "violation": "TextStays",
            "counterexample": "Error: Invariant TextStays is violated.",
        }
        calls: list[list[str]] = []

        def fake_gh(args: list[str]) -> str:
            calls.append(args)
            return "[]" if args[:2] == ["issue", "list"] else ""

        created = tla_issues.process_failures(
            [entry],
            repo="getminga/minga",
            sha="abc1234",
            run_url="https://github.com/getminga/minga/actions/runs/42",
            open_issues_override=[],
            gh_runner=fake_gh,
        )
        self.assertEqual(created[0]["title"], "TLA+ exhaustive check failed: scroll checks/wide.cfg violated TextStays")
        self.assertIn("<!-- tla-exhaustive:protocol=scroll:config=specs/scroll/checks/wide.cfg:violation=TextStays -->", created[0]["body"])
        self.assertIn("scripts/tlc scroll --config specs/scroll/checks/wide.cfg", created[0]["body"])
        self.assertIn("bug,tla-exhaustive", calls[-1])

        # The same violation in another slice is a different finding; in the same slice it is a repeat.
        other = dict(entry, config="specs/scroll/checks/narrow.cfg")
        existing = [{"number": 7, "title": "old", "body": tla_issues.entry_marker(entry)}]
        actions = tla_issues.process_failures(
            [entry, other],
            repo="getminga/minga",
            sha="def5678",
            run_url="https://github.com/getminga/minga/actions/runs/43",
            open_issues_override=existing,
            gh_runner=fake_gh,
        )
        self.assertEqual([a["action"] for a in actions], ["comment", "create"])
        self.assertEqual(actions[0]["issue_number"], 7)


if __name__ == "__main__":
    unittest.main()
