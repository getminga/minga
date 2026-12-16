"""Offline checks for bench/visible_response.py. No macOS window or live input required."""

from pathlib import Path
import sys
import unittest

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "bench"))
import visible_response_report as response


class VisibleResponseTest(unittest.TestCase):
    def test_an_old_selection_returning_after_escape_is_not_fast(self):
        frames = [dict(id=i, time=t, mode="normal" if i else "visual", selection=selection)
                  for i, (t, selection) in enumerate([(0.99, [[0, 0, 8, 9]]), (1.02, []), (1.04, [[0, 0, 8, 9]])])]
        records = list(response.sample_action(1, dict(case="escape", run=1), {0: dict(sent=1)}, frames, 16, lambda *_: {}))
        self.assertEqual(records[0]["status"], "regressed")
        self.assertEqual(response.summarize(records, [])["upper_ms"], {"n": 0})

    def test_modeline_lead_has_a_negative_sign_and_does_not_close_the_editor_interval(self):
        frames = [dict(id=i, time=t, mode="normal" if i else "visual", selection=[] if i >= 2 else [[0, 0, 8, 9]])
                  for i, t in enumerate([.99, 1.016, 1.032, 1.048, 1.064])]
        records = list(response.sample_action(1, dict(case="escape", run=1), {0: dict(sent=1)}, frames, 16, lambda *_: {}))
        self.assertEqual(records[0]["modeline_minus_editor_refreshes"], -1)
        self.assertEqual(records[0]["modeline"]["sample"], 1)
        self.assertEqual(records[0]["visible"]["sample"], 2)
        self.assertEqual(records[0]["visible"]["missed_refreshes"], [0, 1])

    def test_a_jump_skips_one_input_but_still_yields_a_first_response_and_final_settle(self):
        events = {0: dict(sent=1), 1: dict(sent=1.012)}
        action = dict(case="held", run=1, repeat=1)
        frames = [dict(id=i, time=t, cursor=[2 if i >= 2 else 0, 0]) for i, t in enumerate([.99, 1.016, 1.032, 1.048, 1.064])]
        records = list(response.sample_action(1, action, events, frames, 16, lambda *_: {}))
        group = response.interaction(action, records, frames, events, 16)
        self.assertEqual([r["status"] for r in records], ["superseded", "matched"])
        self.assertEqual((group["first_ms"], group["settle_ms"]), (32, 20))
        self.assertEqual(group["cadence_ms"], [])

    def test_a_drawable_cannot_stand_in_for_missing_window_pixels(self):
        event = dict(action=0, step=0, t=1, kind="input")
        events = [event, dict(kind="key", input=7, t=1.001), dict(kind="dispatched", t=1.002),
                  dict(kind="begin", generation=1, frame=3, t=1.003),
                  dict(kind="apply", generation=1, frame=3, t=1.004, input=7, mode="NORMAL", drawer=False),
                  dict(kind="draw", generation=1, frame=3, t=1.005, attempt=10),
                  dict(kind="draw", generation=1, frame=3, t=1.006, attempt=11),
                  dict(kind="present", drawable=8, attempt=10, t=1.007),
                  dict(kind="present", drawable=9, attempt=11, t=1.008),
                  dict(kind="display", drawable=8, attempt=10, t=1.03, presented=0),
                  dict(kind="display", drawable=9, attempt=11, t=1.04, presented=1.032)]
        inputs, commits, draws = response.stages(events, [])
        linked = response.link_stages(inputs[0, 0], {"cursor": [1, 0]}, commits, draws, 2, 20)
        self.assertEqual(linked["attempt"], 11)
        self.assertEqual(linked["input_to_drawable_ms"], 32)
        self.assertIsNone(draws[0]["apply_to_display_ms"])
        self.assertIsNone(linked["beam_dispatch_ms"])
        self.assertEqual(response.observe(1, None, [], lambda _: True, 16), {"status": "missing"})

    def test_first_legible_scroll_row_can_precede_the_end_of_the_motion(self):
        before = dict(id=0, time=.99, top=0)
        frames = [dict(id=i, time=1 + .016 * i, top=1, same_as_previous=i >= 3) for i in range(1, 5)]
        result = response.observe(1, before, frames, lambda f: f["top"] == 1, 16)
        self.assertEqual((result["upper_ms"], result["settled_ms"]), (16, 32))

    def test_reappearing_selection_excludes_an_early_match_even_when_escape_recovers(self):
        frames = [dict(id=i, time=.99 + .016 * i, selection=[[0, 0, 8, 9]] if i in (0, 2) else [],
                       mode="normal" if i else "visual") for i in range(6)]
        records = list(response.sample_action(1, dict(case="escape", run=1), {0: dict(sent=1)}, frames, 16, lambda *_: {}))
        visible = records[0]["visible"]
        self.assertEqual(visible["status"], "regressed")
        self.assertEqual((visible["sample"], visible["regression_sample"], visible["recovered_sample"]), (1, 2, 3))
        self.assertEqual(visible["settled_sample"], 3)
        self.assertEqual(response.summarize(records, [])["upper_ms"], {"n": 0})

    def test_ending_the_capture_while_the_target_row_is_sliding_does_not_imply_settling(self):
        frames = [dict(id=i, time=1 + .016 * i, top=1, same_as_previous=False) for i in range(1, 5)]
        visible = response.observe(1, dict(id=0, time=.99, top=0), frames, lambda f: f["top"] == 1, 16)
        self.assertEqual((visible["sample"], visible["status"]), (1, "unsettled"))
        self.assertNotIn("settled_ms", visible)

    def test_unreadable_digits_do_not_prove_a_scroll_reversal_or_a_settled_tail(self):
        frames = [dict(id=i, time=1 + .016 * i, top=top) for i, top in enumerate([0, 1, None, 1, 1, 1])]
        def score(tail):
            return response.observe(1.01, frames[0], tail, lambda f: response.matches(f, {"top": 1}), 16)
        visible = score(frames[1:])
        self.assertEqual(visible["missing_samples"], [2])
        self.assertEqual((visible["status"], visible["sample"], visible["settled_sample"]), ("matched", 1, 3))
        clipped = score(frames[1:3])
        self.assertEqual(clipped["status"], "missing")
        self.assertNotIn("settled_ms", clipped)

    def test_wrong_range_during_a_drag_is_not_counted_as_an_unobserved_step(self):
        action = {"case": "drag", "run": 1, "from": {"row": 2, "col": 4}, "to": {"col": 8}, "steps": 2}
        events = {1: dict(sent=1), 2: dict(sent=1.012)}
        frames = [dict(id=0, time=.99, cursor=[2, 4], selection=[]),
                  dict(id=1, time=1.016, cursor=[2, 6], selection=[[1, 4, 5, 2], [2, 4, 5, 2]]),
                  *[dict(id=i, time=1 + .016 * i, cursor=[2, 8], selection=[[2, 4, 7, 4]]) for i in range(2, 5)]]
        records = list(response.sample_action(1, action, events, frames, 16, lambda *_: {}))
        self.assertEqual([r["status"] for r in records], ["wrong", "matched"])
        self.assertEqual(response.interaction(action, records, frames, events, 16)["status"], "wrong")

    def test_drag_matches_the_requested_span_not_just_the_moving_caret(self):
        frame = dict(cursor=[4, 40], selection=[[4, 4, 39, 36]])
        self.assertTrue(response.matches(frame, {"range": [4, 4, 40]}))
        frame["selection"].append([2, 4, 39, 36])
        self.assertFalse(response.matches(frame, {"range": [4, 4, 40]}))


class PixelProbeTest(unittest.TestCase):
    def setUp(self):
        self.window = np.full((680, 960, 3), 48, dtype=np.uint8)
        self.line = self.window[35:55, 80:904].reshape(20, 103, 8, 3)
        self.line[:] = [65, 69, 89]
        self.line[:, 0] = [0, 115, 250]
        # Include spaces and distinct glyphs. A row of identical cells cannot expose a one-cell shift.
        self.line[4:17, (1, 2, 4, 6, 8, 10, 12), :4] = 230
        self.line[4:17, (5, 9, 13), 4:] = 230
        self.line[4:17, 30, 2:6] = 230
        response.Pixels.pill(self.window)[:] = [140, 170, 238]
        self.geometry = dict(origin=[80, 35], cell=[8, 20], width=960, cols=106, rows=30)
        self.probe = response.Pixels(self.window, self.geometry)

    def test_all_scroll_rows_must_match_at_one_shared_vertical_offset(self):
        # The first seven markers only fit if each row can slide independently. The second
        # group is the actual viewport and its single shared one-pixel offset is unambiguous.
        def marker(row, offset):
            y = 35 + row * 20
            self.window[y:y + 20, 10:44] = 48
            self.window[y + 8 + offset:y + 11 + offset, 10:44] = 250

        for row in range(1, 8):
            marker(row, 2 if row % 2 else -2)
            marker(row + 8, 0)
        probe = response.Pixels(self.window, self.geometry)
        for row in range(1, 8):
            marker(row, 1)
        self.assertEqual(probe.rank(self.window), 8)

    def test_darker_or_faint_drawer_does_not_count_as_closed(self):
        tray = response.Pixels.tray(self.window)
        for color in (30, 50, 48):
            tray[:] = color
            frame = self.probe.read(self.window, "dismiss", None)
            self.assertEqual(response.matches(frame, {"drawer": False}), color == 48)

    def test_truncated_line_and_far_right_stale_highlight_are_both_detected(self):
        self.line[:, 1:96] = [98, 104, 128]
        self.assertFalse(response.matches(self.probe.read(self.window, "visual", None), {"lines": [0]}))
        self.line[:, 96:] = [98, 104, 128]
        self.assertTrue(response.matches(self.probe.read(self.window, "visual", None), {"lines": [0]}))
        self.line[:, 1:102] = [65, 69, 89]
        self.assertFalse(response.matches(self.probe.read(self.window, "escape", None), {"selection": []}))

    def test_overwriting_a_zero_with_x_is_not_insertion(self):
        self.line[:, 0] = self.line[:, 30]
        target = {"inserted_prefix": "x000 one two"}
        self.assertFalse(response.matches(self.probe.read(self.window, "insert", None), target))
        self.line[:, 2:16] = self.line[:, 1:15].copy()
        self.assertTrue(response.matches(self.probe.read(self.window, "insert", None), target))


if __name__ == "__main__":
    unittest.main()
