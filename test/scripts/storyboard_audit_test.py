"""Tests for the storyboard layout audit (#4036, AC 5): the scales it reads and the rules it applies.

Run: python3 -m unittest discover -s test/scripts -p 'storyboard_audit_test.py'
"""

import importlib.util
import json
import re
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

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
        self.assertEqual(scale.mac("modelineSegmentGap"), 8)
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

    def test_modeline_hit_target_minimum_ignores_empty_state_pitch(self):
        with tempfile.TemporaryDirectory() as directory:
            tokens = Path(directory) / "design_tokens.toml"
            source = audit.DESIGN_TOKENS.read_text()
            tokens.write_text(re.sub(r"(?m)^action_pitch = .*$", 'action_pitch = "spacing.lg"', source))
            with patch.object(audit, "DESIGN_TOKENS", tokens):
                result = audit.Audit(audit.Scale())

        parts = [part("modeline", 0, 870, 1440, 22), part("modeline.control", 16, 870, 26, 22),
                 part("modeline.segment", 50, 872, 50, 18)]
        audit.modeline(result, FRAME, parts, mac=True)
        hit_targets = {finding["part"]: finding["expected"] for finding in result.findings
                       if finding["rule"] == "hit target at least one row pitch"}
        self.assertEqual(hit_targets, {"modeline": 24, "modeline.control": 24})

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
            (out / "renders/s/macos-t-1440.json").write_text(json.dumps(
                {"frontend": "macos", "theme": "t", "size": "1440", "parts": [{"part": "modeline", "text": "NORMAL", "missing": True}]}))
            findings = audit.run_audit(out, ["macos"])
        self.assertEqual([(f["part"], f["rule"]) for f in findings], [("modeline", "part located")])

    def test_home_narrow_pane_in_wide_window_uses_stacked_rules(self):
        # 1440 pt window holding a 700 pt Home pane (e.g. beside a sidebar and split): stacked card height < 420 passes.
        parts = [
            part("home.pane", 240, 30, 700, 870),
            part("home.composer", 264, 123, 652, 97),
            part("home.primaryCard", 264, 234, 652, 196),
            part("home.chatsCard", 264, 444, 652, 181),
        ]
        audit.home(self.audit, FRAME, parts, mac=True)
        self.assertEqual(self.audit.findings, [])

    def test_home_narrow_pane_in_wide_window_flags_unstacked_side_by_side_layout(self):
        parts = [
            part("home.pane", 240, 30, 700, 870),
            part("home.composer", 264, 123, 360, 97),
            part("home.chatsCard", 644, 123, 272, 181),
        ]
        audit.home(self.audit, FRAME, parts, mac=True)
        self.assertEqual(self.rules(), {("home.chatsCard", "stacked below")})

    def test_home_wide_pane_in_same_wide_window_requires_two_column_min_height_and_gap(self):
        # Same 1440 pt window, now with a 900 pt Home pane (>= 840): two-column checks apply.
        wide_passing = [
            part("home.pane", 240, 30, 900, 870),
            part("home.composer", 264, 123, 485, 97),
            part("home.chatsCard", 769, 123, 347, 420),
        ]
        audit.home(self.audit, FRAME, wide_passing, mac=True)
        self.assertEqual(self.audit.findings, [])

        wide_short = [
            part("home.pane", 240, 30, 900, 870),
            part("home.composer", 264, 123, 485, 97),
            part("home.chatsCard", 769, 123, 347, 181),
        ]
        audit.home(self.audit, FRAME, wide_short, mac=True)
        self.assertEqual(self.rules(), {("home.chatsCard", "min height")})

        wide_wrong_gap = [
            part("home.pane", 240, 30, 900, 870),
            part("home.composer", 264, 123, 485, 97),
            part("home.chatsCard", 785, 123, 347, 420),
        ]
        self.audit.findings.clear()
        audit.home(self.audit, FRAME, wide_wrong_gap, mac=True)
        self.assertEqual(self.rules(), {("home.chatsCard", "column gap")})

    def test_home_infers_pane_width_from_cards_when_pane_part_absent(self):
        # Without home.pane in a 1440 pt window, stacked cards narrower than 840 pt still use stacked rules.
        stacked_without_pane = [
            part("home.composer", 264, 123, 652, 97),
            part("home.chatsCard", 264, 234, 652, 181),
        ]
        audit.home(self.audit, FRAME, stacked_without_pane, mac=True)
        self.assertEqual(self.audit.findings, [])

        # Two-column cards in the same 1440 pt window without home.pane still get the min height check.
        two_col_without_pane = [
            part("home.composer", 264, 123, 485, 97),
            part("home.chatsCard", 769, 123, 347, 181),
        ]
        audit.home(self.audit, FRAME, two_col_without_pane, mac=True)
        self.assertEqual(self.rules(), {("home.chatsCard", "min height")})

    def test_home_exported_layout_mode_disambiguates_839_75_rounded_to_840_from_840(self):
        # 839.75 pt rounds to 840.0 in AnatomyExport, but text="stacked" keeps stacked rules.
        rounded_stacked = [
            part("home.pane", 0, 35, 840.0, 865, text="stacked"),
            part("home.composer", 24, 117, 791.5, 97),
            part("home.chatsCard", 24, 228, 791.5, 181),
        ]
        audit.home(self.audit, FRAME, rounded_stacked, mac=True)
        self.assertEqual(self.audit.findings, [])

        # At true 840.0 pt, text="twoColumn" enforces two-column rules (min height >= 420 and 20 pt column gap).
        exact_two_col_short = [
            part("home.pane", 0, 35, 840.0, 865, text="twoColumn"),
            part("home.composer", 24, 117, 450, 97),
            part("home.chatsCard", 494, 117, 322, 181),
        ]
        audit.home(self.audit, FRAME, exact_two_col_short, mac=True)
        self.assertEqual(self.rules(), {("home.chatsCard", "min height")})

        # An explicit layout mode that disagrees with a clear non-boundary pane width is flagged.
        mismatch_audit = audit.Audit(audit.Scale())
        audit.home(mismatch_audit, FRAME, [part("home.pane", 0, 35, 841.0, 865, text="stacked")], mac=True)
        self.assertEqual({(f["part"], f["rule"]) for f in mismatch_audit.findings}, {("home.pane", "layout mode")})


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
