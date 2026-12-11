"""Tests for the storyboard layout audit (#4036, AC 5): the scales it reads and the rules it applies.

Run: python3 -m unittest discover -s test/scripts -p 'storyboard_audit_test.py'
"""

import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "design/tools/storyboard"))
SPEC = importlib.util.spec_from_file_location("audit", ROOT / "design/tools/storyboard/audit.py")
audit = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(audit)

FRAME = {"scenario": "s", "frontend": "macos", "theme": "t", "size": "1440"}


def part(name, x, y, w, h, **extra):
    return {"part": name, "frame": [x, y, w, h], **extra}


class ScaleTest(unittest.TestCase):
    def test_the_scale_comes_from_the_token_sources(self):
        scale = audit.Scale()
        self.assertEqual(scale.mac("whichKeyColumnGap"), 24)
        self.assertEqual(scale.cols("whichKeyColumnGap"), 3)
        self.assertEqual(scale.cols("whichKeyKeyToLabel"), 1)
        self.assertEqual(scale.cols("whichKeyMarginCols"), 0)
        self.assertEqual(scale.rows("whichKeyInsetV"), 0)
        self.assertEqual(scale.row_pitch, 24)


class RuleTest(unittest.TestCase):
    def setUp(self):
        self.audit = audit.Audit(audit.Scale())

    def which_key(self, pitch=32, gap=8, inset=16, row_inset=10):
        panel = part("whichKey.panel", 0, 100, 1440, 220)
        parts = [panel]
        for row in range(3):
            y = 148 + row * pitch
            parts.append(part("whichKey.entryIcon", inset + row_inset, y + 6, 14, 14))
            parts.append(part("whichKey.entryLabel", inset + row_inset + 14 + gap, y + 5, 60, 16))
            parts.append(part("whichKey.entryKey", inset + 200, y + 6, 12, 14))
        return parts

    def wrapped_which_key(self, column_gap=24):
        # Match the native 480pt export: three columns in the first band, and a wider column at the same x below.
        parts = [part("whichKey.panel", 0, 500, 480, 360)]
        columns = [(16, 548, 120), (136 + column_gap, 548, 120),
                   (256 + 2 * column_gap, 548, 144), (16, 710, 130)]
        for x, y, width in columns:
            parts.append(part("whichKey.column", x, y, width, 150))
            parts.append(part("whichKey.groupName", x, y, 25, 14))
            for row in range(4):
                top = y + 22 + row * 32
                parts.append(part("whichKey.entry", x, top, width, 26))
                parts.append(part("whichKey.entryIcon", x + 10, top + 6, 14, 14))
                label_width = width - 60 if row == 3 else 30
                parts.append(part("whichKey.entryLabel", x + 10 + 14 + 8, top + 5, label_width, 16))
                parts.append(part("whichKey.entryKey", x + width - 22, top + 6, 12, 14))
        return parts

    def rules(self):
        return {(f["part"], f["rule"]) for f in self.audit.findings}

    def test_a_which_key_panel_on_the_anatomy_passes(self):
        audit.which_key(self.audit, FRAME, self.which_key(), mac=True)
        self.assertEqual(self.audit.findings, [])

    def test_row_pitch_gap_and_inset_are_measured(self):
        audit.which_key(self.audit, FRAME, self.which_key(pitch=22, gap=6, inset=10), mac=True)
        self.assertEqual(self.rules(), {("whichKey.entry", "entry pitch"), ("whichKey.entry", "icon to label"),
                                        ("whichKey.panel", "inset")})

    def test_native_wrapped_columns_have_independent_gaps(self):
        audit.which_key(self.audit, FRAME, self.wrapped_which_key(), mac=True)
        self.assertEqual(self.audit.findings, [])

    def test_native_wrapped_columns_still_measure_wrong_gaps(self):
        audit.which_key(self.audit, FRAME, self.wrapped_which_key(column_gap=18), mac=True)
        self.assertEqual(self.rules(), {("whichKey.column", "column gap")})
        self.assertEqual(self.audit.findings[0]["actual"], [18])
        self.assertEqual(self.audit.findings[0]["count"], 2)

    def test_native_wrapped_columns_still_measure_entries_and_clipping(self):
        parts = self.wrapped_which_key()
        for label in audit.by_part(parts, "whichKey.entryLabel"):
            if label["frame"][1] > 710:
                label["frame"][0] += 2
        last_label = parts[-2]
        last_label["frame"][0] += 2
        last_label["frame"][2] = 450
        last_key = parts[-1]
        last_key["frame"][1] += 1
        audit.which_key(self.audit, FRAME, parts, mac=True)
        self.assertEqual(self.rules(), {("whichKey.entry", "entry pitch"), ("whichKey.entry", "icon to label"),
                                        ("whichKey.entryLabel", "one leading edge per key column"),
                                        ("whichKey.entryLabel", "nothing clips")})

    def test_a_label_cut_without_an_ellipsis_fails(self):
        parts = self.which_key()
        parts[2]["truncated"] = True
        audit.which_key(self.audit, FRAME, parts, mac=True)
        self.assertIn(("whichKey.entryLabel", "truncates with …"), self.rules())

    def test_tui_wrapped_bands_and_wider_headings_pass(self):
        tui_frame = {"scenario": "edit.whichkey.leader", "frontend": "tui", "theme": "astrodark", "size": "80x24"}
        parts = [
            part("whichKey.panel", 0, 8, 80, 15),
            part("whichKey.groupName", 2, 9, 11, 1, text="Core Groups"),
            part("whichKey.groupName", 16, 9, 13, 1, text="Files & Views"),
            part("whichKey.entryKey", 2, 10, 1, 1, text="a"),
            part("whichKey.entryLabel", 4, 10, 7, 1, text="Agent ›"),
            part("whichKey.entryKey", 16, 10, 1, 1, text="f"),
            part("whichKey.entryLabel", 18, 10, 7, 1, text="Files ›"),
            part("whichKey.groupName", 2, 16, 4, 1, text="More"),
            part("whichKey.entryKey", 2, 17, 1, 1, text="1"),
            part("whichKey.entryLabel", 4, 17, 8, 1, text="Pinned 1"),
        ]
        audit.which_key(self.audit, tui_frame, parts, mac=False)
        self.assertEqual(self.audit.findings, [])

    def test_one_finding_per_rule_keeps_every_value(self):
        for value in (22, 23, 22):
            self.audit.check(FRAME, "p", "r", 24, value)
        self.assertEqual(len(self.audit.findings), 1)
        self.assertEqual(self.audit.findings[0]["actual"], [22, 23])


    def test_the_modeline_inset_gap_and_hit_targets_are_measured(self):
        parts = [part("modeline", 0, 870, 1440, 22), part("modeline.control", 10, 870, 26, 22),
                 part("modeline.segment", 120, 872, 50, 18), part("modeline.segment", 174, 872, 80, 18)]
        audit.modeline(self.audit, FRAME, parts, mac=True)
        self.assertEqual(self.rules(), {("modeline", "leading inset"), ("modeline.segment", "gap between segments"),
                                        ("modeline", "hit target at least one row pitch"),
                                        ("modeline.control", "hit target at least one row pitch")})

    def test_act_menu_cannot_pass_with_unequal_buttons_or_unmeasured_text(self):
        frame = {**FRAME, "scenario": "minga.act_menu"}
        parts = [part("actMenu.panel", 40, 80, 400, 160),
                 part("actMenu.title", 48, 84, 150, 18, text="48 lines"),
                 part("actMenu.filter", 400, 84, 35, 18, text="Filter"),
                 part("actMenu.label", 65, 117, 74, 18, text="Keep"),
                 part("actMenu.decision", 50, 110, 182, 65),
                 part("actMenu.decision", 240, 113, 182, 62)]
        samples = [{"part": p["part"], "text": p["text"], "inks": ["#000000"], "bg": "#ffffff"}
                   for p in parts if p.get("text") and p["part"] != "actMenu.label"]
        audit.act_menu(self.audit, frame, parts, samples, mac=True)
        self.assertEqual(self.rules(), {("actMenu.label", "pixels sampled"), ("actMenu.decision", "aligned decisions")})

    def test_a_decoration_fold_capsule_needs_its_count_after_it_and_stays_in_its_row(self):
        frame = FRAME
        samples = [{"part": "editor.foldCapsule", "text": "⋯", "inks": ["#c6d0f5"], "bg": "#4e5369"},
                   {"part": "editor.foldCount", "text": "3 lines", "inks": ["#949cbb"], "bg": "#303446"}]
        capsule = part("editor.foldCapsule", 264, 126, 24, 12, text="⋯", fold="decoration")
        count = part("editor.foldCount", 296, 122, 56, 19, text="3 lines")
        audit.fold_summary(self.audit, frame, [capsule, count], samples, mac=True)
        self.assertEqual(self.audit.findings, [])

        audit.fold_summary(self.audit, frame, [part("editor.foldCapsule", 264, 118, 24, 12, text="⋯", fold="decoration"),
                                               part("editor.foldCount", 296, 122, 56, 19, text="3 lines")],
                           samples[:1], mac=True)
        self.assertEqual(self.rules(), {("editor.foldCapsule", "within its row"), ("editor.foldCount", "pixels sampled")})

    def test_a_window_fold_capsule_may_be_followed_by_its_closer_or_by_nothing_but_never_by_a_count(self):
        samples = [{"part": "editor.foldCapsule", "text": "⋯", "inks": ["#c6d0f5"], "bg": "#4e5369"}]
        capsule = part("editor.foldCapsule", 264, 126, 24, 12, text="⋯")
        closer = part("editor.foldCloser", 296, 122, 24, 19, text="end")
        audit.fold_summary(self.audit, FRAME, [capsule, closer], samples, mac=True)
        audit.fold_summary(self.audit, FRAME, [capsule], samples, mac=True)
        self.assertEqual(self.audit.findings, [])

        audit.fold_summary(self.audit, {**FRAME, "frontend": "tui"},
                           [part("editor.foldCapsule", 20, 4, 3, 1), part("editor.foldCloser", 24, 4, 3, 1),
                            part("editor.foldCount", 29, 4, 7, 1)], [], mac=False)
        audit.fold_summary(self.audit, FRAME, [part("editor.foldCloser", 10, 4, 3, 1)], [], mac=False)
        self.assertEqual(self.rules(), {("editor.foldCount", "on a window fold"), ("editor.foldCapsule", "part tagged")})

    def test_a_frame_without_a_fold_header_row_is_not_judged_by_the_fold_rules(self):
        audit.fold_summary(self.audit, FRAME, [], [], mac=False)
        self.assertEqual(self.audit.findings, [])

    def test_a_fold_header_row_without_its_capsule_or_a_decoration_capsule_without_its_count_after_it_is_a_finding(self):
        audit.fold_summary(self.audit, FRAME, [part("editor.foldCount", 10, 4, 7, 1)], [], mac=False)
        audit.fold_summary(self.audit, {**FRAME, "frontend": "tui"},
                           [part("editor.foldCapsule", 20, 4, 3, 1, fold="decoration"), part("editor.foldCount", 10, 4, 7, 1)],
                           [], mac=False)
        self.assertEqual(self.rules(), {("editor.foldCapsule", "part tagged"),
                                        ("editor.foldCount", "after a decoration fold's capsule")})

    def test_a_part_the_locator_could_not_find_is_a_finding(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            (out / "manifest.json").write_text(json.dumps({"scenarios": [{"id": "s", "status": "built"}]}))
            (out / "renders/s").mkdir(parents=True)
            (out / "renders/s/tui-t-4x1.parts.json").write_text(json.dumps(
                {"frontend": "tui", "theme": "t", "size": "4x1", "parts": [{"part": "modeline", "text": "NORMAL", "missing": True}]}))
            (out / "renders/s/tui-t-4x1.txt").write_text("# size: 4x1\n## text\n\n## styles (row start-end fg bg attrs)\n")
            findings = audit.run_audit(out, ["tui"])
        self.assertEqual([(f["part"], f["rule"]) for f in findings], [("modeline", "part located")])


class ExceptionTest(unittest.TestCase):
    FINDING = {**FRAME, "part": "whichKey.entry", "rule": "entry pitch"}

    def test_an_exception_names_scenarios_frontend_part_rule_and_optionally_a_theme(self):
        base = {"frontend": "macos", "part": "whichKey.entry", "rule": "entry pitch"}
        self.assertTrue(audit.matches({**base, "scenario": "s"}, self.FINDING))
        self.assertTrue(audit.matches({**base, "scenario": ["x", "s"]}, self.FINDING))
        self.assertTrue(audit.matches({**base, "scenario": "*", "theme": "t"}, self.FINDING))
        self.assertFalse(audit.matches({**base, "scenario": "other"}, self.FINDING))
        self.assertFalse(audit.matches({**base, "scenario": "s", "theme": "latte"}, self.FINDING))

    def test_each_listed_scenario_that_excuses_nothing_is_stale(self):
        exception = {"scenario": ["s", "fixed"], "frontend": "macos", "part": "whichKey.entry", "rule": "entry pitch"}
        stale = audit.stale_entries([exception], {0: [self.FINDING]}, ["macos"])
        self.assertEqual(stale[0]["unused_scenarios"], ["fixed"])
        self.assertEqual(audit.stale_entries([exception], {}, ["tui"]), [])

    def test_native_tooltip_quarantine_preserves_other_scenario_checks(self):
        exception = {"scenario": ["chrome.tooltip", "edit.working"], "frontend": "macos"}
        stale, = audit.stale_entries([exception], {}, ["macos"], quarantine_native_tooltip=True)
        self.assertEqual(stale["unused_scenarios"], ["edit.working"])
        strict, = audit.stale_entries([exception], {}, ["macos"])
        self.assertEqual(strict["unused_scenarios"], exception["scenario"])

    def test_an_exception_without_a_reason_or_an_issue_is_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            saved = audit.EXCEPTIONS
            audit.EXCEPTIONS = Path(tmp) / "x.toml"
            audit.EXCEPTIONS.write_text('[[exception]]\nscenario = "s"\nfrontend = "tui"\npart = "p"\nrule = "r"\nreason = "why"\n')
            try:
                with self.assertRaises(audit.Failure):
                    audit.load_exceptions()
            finally:
                audit.EXCEPTIONS = saved


if __name__ == "__main__":
    unittest.main()
