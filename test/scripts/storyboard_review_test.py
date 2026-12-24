"""Tests for the visual review records (#4036, AC 6 to AC 8): the comment.

Run: python3 -m unittest discover -s test/scripts -p 'storyboard_review_test.py'
"""

import importlib.util
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("review", ROOT / "design/tools/storyboard/review.py")
review = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(review)

RECORD = {
    "scenarios": ["edit.plain", "edit.whichkey.leader"],
    "verdicts": [
        {"scenario": "edit.plain", "reviewer": "structure-1", "verdict": "pass", "notes": ""},
        {"scenario": "edit.plain", "reviewer": "structure-2", "verdict": "pass", "notes": ""},
        {"scenario": "edit.whichkey.leader", "reviewer": "structure-1", "verdict": "concern",
         "notes": "TUI 80x24: labels cut without …"},
        {"scenario": "edit.whichkey.leader", "reviewer": "structure-2", "verdict": "pass", "notes": ""},
    ],
    "critic": [
        {"round": 1, "items": [
            {"scenario": "edit.whichkey.leader", "part": "whichKey.entry", "issue": "rows are 22 pt", "suggested": "24 pt",
             "status": "declined", "reason": "owned by #4044"},
            {"scenario": "edit.plain", "part": "modeline", "issue": "0%% shows a doubled percent", "suggested": "0%",
             "status": "open"},
        ]},
    ],
}


class LocalReviewTest(unittest.TestCase):
    def test_selected_local_scenario_uses_both_frontends_without_github(self):
        with tempfile.TemporaryDirectory() as tmp:
            storyboard = Path(tmp) / "storyboard"
            for scenario in ("edit.plain", "edit.other"):
                frames = storyboard / "renders" / scenario
                frames.mkdir(parents=True, exist_ok=True)
                (frames / "tui-a-80x24.txt").write_text("grid")
                (frames / "tui-a-80x24.parts.json").write_text("{}")
                (frames / "macos-a-1440.json").write_text("{}")
                (frames / "macos-a-1440.png").write_bytes(b"native")
            (storyboard / "manifest.json").write_text(json.dumps({
                "scenarios": [
                    {"id": "edit.plain", "title": "Plain edit", "status": "built"},
                    {"id": "edit.other", "title": "Other edit", "status": "built"},
                ],
                "targets": [{"frontend": "tui", "size": "80x24"}, {"frontend": "macos", "size": "1440"}],
                "themes": ["a"],
            }))
            out = Path(tmp) / "review"
            args = ["inputs", "--storyboard", str(storyboard), "--scenario", "edit.plain", "--out", str(out)]
            with patch("sys.stderr"):
                self.assertEqual(1, review.main(args))
            (storyboard / "validation.json").write_text(json.dumps({"native_tooltip": False}))
            with patch.object(review, "tui_png", side_effect=lambda frame, png: png.write_bytes(b"terminal")), \
                    patch.object(review, "download_review_artifacts", side_effect=AssertionError("unexpected CI lookup")):
                self.assertEqual(0, review.main(args))
            record = json.loads((out / "review.json").read_text())
            self.assertEqual(["edit.plain"], [item["id"] for item in record["scenarios"]])
            self.assertEqual(["tui", "macos"], [item["frontend"] for item in record["scenarios"][0]["frames"]])

    def test_a_filtered_local_run_reviews_only_its_selection(self):
        with tempfile.TemporaryDirectory() as tmp:
            storyboard = Path(tmp) / "storyboard"
            frames = storyboard / "renders" / "edit.plain"
            frames.mkdir(parents=True)
            for name, data in (("tui-a-80x24.txt", b"grid"), ("tui-a-80x24.parts.json", b"{}"),
                               ("macos-a-1440.json", b"{}"), ("macos-a-1440.png", b"native")):
                (frames / name).write_bytes(data)
            (storyboard / "manifest.json").write_text(json.dumps({
                "scenarios": [{"id": "edit.plain", "title": "Plain edit", "status": "built"},
                              {"id": "edit.other", "title": "Other edit", "status": "built"}],
                "targets": [{"frontend": "tui", "size": "80x24"}, {"frontend": "macos", "size": "1440"}],
                "themes": ["a"],
            }))
            (storyboard / "selection.json").write_text(json.dumps({"patterns": ["edit.p*"], "scenarios": ["edit.plain"]}))
            (storyboard / "validation.json").write_text(json.dumps({"native_tooltip": False}))
            out = Path(tmp) / "review"
            with patch.object(review, "tui_png", side_effect=lambda frame, png: png.write_bytes(b"terminal")):
                self.assertEqual(0, review.main(["inputs", "--storyboard", str(storyboard), "--out", str(out)]))
            record = json.loads((out / "review.json").read_text())
            self.assertEqual(["edit.plain"], [item["id"] for item in record["scenarios"]])
            with patch("sys.stderr"):
                self.assertEqual(1, review.main(["inputs", "--storyboard", str(storyboard), "--scenario", "edit.other",
                                                 "--out", str(Path(tmp) / "other")]))

    def test_inputs_captures_board_at_inferred_dimensions_not_fixed_1460x920(self):
        with tempfile.TemporaryDirectory() as tmp:
            storyboard = Path(tmp) / "storyboard"
            boards = Path(tmp) / "design" / "boards"
            boards.mkdir(parents=True)
            tall_board = boards / "Tall_Board.dc.html"
            tall_board.write_text(
                '<body style="box-sizing:border-box;width:2400px;height:3600px;margin:0"></body>'
            )
            frames = storyboard / "renders" / "start.empty"
            frames.mkdir(parents=True)
            for name, data in (("tui-a-80x24.txt", b"grid"), ("tui-a-80x24.parts.json", b"{}"),
                               ("macos-a-1440.json", b"{}"), ("macos-a-1440.png", b"native")):
                (frames / name).write_bytes(data)
            (storyboard / "manifest.json").write_text(json.dumps({
                "scenarios": [{
                    "id": "start.empty",
                    "title": "Home",
                    "status": "built",
                    "boards": {"macos": "Tall_Board.dc.html"},
                }],
                "targets": [{"frontend": "tui", "size": "80x24"}, {"frontend": "macos", "size": "1440"}],
                "themes": ["a"],
            }))
            (storyboard / "selection.json").write_text(json.dumps({"patterns": ["start.*"], "scenarios": ["start.empty"]}))
            (storyboard / "validation.json").write_text(json.dumps({"native_tooltip": False}))
            out = Path(tmp) / "review"
            captured = []

            def fake_screenshot(src, dst, w, h):
                captured.append((src.name, w, h))
                dst.write_bytes(b"png")

            with patch.object(review.renders, "BOARDS", boards), \
                    patch.object(review, "tui_png", side_effect=lambda frame, png: png.write_bytes(b"terminal")), \
                    patch.object(review, "screenshot", side_effect=fake_screenshot):
                self.assertEqual(0, review.main(["inputs", "--storyboard", str(storyboard), "--out", str(out)]))
            self.assertEqual([("Tall_Board.dc.html", 2400, 3600)], captured)


class ReviewRecordTest(unittest.TestCase):
    def test_the_comment_records_the_count_both_reviewers_and_the_critic(self):
        body = review.comment_body(RECORD)
        self.assertIn("## Visual review", body)
        self.assertIn("Changed scenarios reviewed: **2**", body)
        self.assertIn("| `edit.whichkey.leader` | **concern**: TUI 80x24: labels cut without … | **pass** |", body)
        self.assertIn("1 round(s)", body)
        self.assertIn("never changes the merge decision", body)

    def test_the_comment_says_nothing_is_filed_as_a_follow_up(self):
        self.assertIn("none is filed as a follow-up", review.comment_body(RECORD))
        self.assertFalse(hasattr(review, "followup_entries"))

    def test_a_record_missing_a_verdict_or_a_scenario_is_refused(self):
        review.validate(RECORD)
        missing = {**RECORD, "verdicts": RECORD["verdicts"][:3]}
        with self.assertRaisesRegex(review.Failure, "edit.whichkey.leader needs one verdict"):
            review.validate(missing)
        with self.assertRaisesRegex(review.Failure, "differ from review.json"):
            review.validate(RECORD, {"scenarios": [{"id": "edit.plain"}]})
        too_many = {**RECORD, "critic": [{"round": n, "items": []} for n in (1, 2)]}
        with self.assertRaisesRegex(review.Failure, "the critic runs once"):
            review.validate(too_many)


class BoardRenderTest(unittest.TestCase):
    def test_resolves_board_by_stem_filename_or_relative_path_and_rejects_outside(self):
        with tempfile.TemporaryDirectory() as tmp:
            boards = Path(tmp) / "design" / "boards"
            boards.mkdir(parents=True)
            target = boards / "Chrome_Chat.dc.html"
            target.write_text("<html></html>")
            outside = Path(tmp) / "other.dc.html"
            outside.write_text("<html></html>")
            with patch.object(review.renders, "BOARDS", boards), patch.object(review, "ROOT", Path(tmp)):
                self.assertEqual(target.resolve(), review.resolve_board("Chrome_Chat"))
                self.assertEqual(target.resolve(), review.resolve_board("Chrome_Chat.dc.html"))
                self.assertEqual(target.resolve(), review.resolve_board("design/boards/Chrome_Chat.dc.html"))
                with self.assertRaisesRegex(review.Failure, "outside design/boards"):
                    review.resolve_board(str(outside))
                with self.assertRaisesRegex(review.Failure, "not found"):
                    review.resolve_board("Missing_Board")

    def test_infers_board_dimensions_and_renders_png_to_out_dir(self):
        with tempfile.TemporaryDirectory() as tmp:
            boards = Path(tmp) / "design" / "boards"
            boards.mkdir(parents=True)
            v4 = boards / "V41WhichKey.dc.html"
            v4.write_text(
                "<script type='text/x-dc' data-props='{\"$preview\":{\"width\":1440,\"height\":900}}'></script>"
            )
            states = boards / "Chrome_Chat_States.dc.html"
            states.write_text(
                '<body style="margin:0;padding:24px;width:1518px"><div style="height:200px"></div></body>'
            )
            self.assertEqual((1460, 920), review.board_dimensions(v4))
            self.assertEqual((1566, 1600), review.board_dimensions(states))
            out = Path(tmp) / "_build" / "boards"
            calls = []

            def fake_screenshot(src, dst, w, h):
                calls.append((src.name, dst.name, w, h))
                dst.write_bytes(b"png")

            with patch.object(review.renders, "BOARDS", boards), patch.object(review, "ROOT", Path(tmp)), patch.object(
                review, "screenshot", side_effect=fake_screenshot
            ):
                self.assertEqual(0, review.main(["board", "V41WhichKey", "Chrome_Chat_States.dc.html", "--out", str(out)]))
                self.assertEqual(0, review.main(["board", "V41WhichKey", "--width", "1200", "--height", "800", "--out", str(out)]))
            self.assertTrue((out / "V41WhichKey.png").is_file())
            self.assertTrue((out / "Chrome_Chat_States.png").is_file())
            self.assertIn(("Chrome_Chat_States.dc.html", "Chrome_Chat_States.png", 1566, 1600), calls)
            self.assertIn(("V41WhichKey.dc.html", "V41WhichKey.png", 1200, 800), calls)


if __name__ == "__main__":
    unittest.main()
