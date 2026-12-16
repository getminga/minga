"""Offline checks for bench/visible_response.py. No macOS window or live input required."""

from pathlib import Path
import sys
import unittest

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
        frames = [dict(id=i, time=t, mode=mode, selection=[] if i == 2 else [[0, 0, 8, 9]])
                  for i, (t, mode) in enumerate([(0.99, "visual"), (1.016, "normal"), (1.032, "normal")])]
        records = list(response.sample_action(1, dict(case="escape", run=1), {0: dict(sent=1)}, frames, 16, lambda *_: {}))
        self.assertEqual(records[0]["modeline_minus_editor_refreshes"], -1)
        self.assertEqual(records[0]["modeline"]["sample"], 1)
        self.assertEqual(records[0]["visible"]["sample"], 2)
        self.assertEqual(records[0]["visible"]["missed_refreshes"], [0, 1])

    def test_a_jump_skips_one_input_but_still_yields_a_first_response_and_final_settle(self):
        events = {0: dict(sent=1), 1: dict(sent=1.012)}
        action = dict(case="held", run=1, repeat=1)
        frames = [dict(id=i, time=t, cursor=[row, 0]) for i, (t, row) in enumerate([(0.99, 0), (1.016, 0), (1.032, 2)])]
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
        frames = [dict(id=1, time=1.016, top=1, at_rest=False), dict(id=2, time=1.032, top=1, at_rest=True)]
        result = response.observe(1, before, frames, lambda f: f["top"] == 1, 16)
        self.assertEqual((result["upper_ms"], result["settled_ms"]), (16, 32))

    def test_wrong_range_during_a_drag_is_not_counted_as_an_unobserved_step(self):
        action = {"case": "drag", "run": 1, "from": {"row": 2, "col": 4}, "to": {"col": 8}, "steps": 2}
        events = {1: dict(sent=1), 2: dict(sent=1.012)}
        frames = [dict(id=0, time=.99, cursor=[2, 4], selection=[]),
                  dict(id=1, time=1.016, cursor=[2, 6], selection=[[1, 4, 5, 2], [2, 4, 5, 2]]),
                  dict(id=2, time=1.032, cursor=[2, 8], selection=[[2, 4, 7, 4]])]
        records = list(response.sample_action(1, action, events, frames, 16, lambda *_: {}))
        self.assertEqual([r["status"] for r in records], ["wrong", "matched"])
        self.assertEqual(response.interaction(action, records, frames, events, 16)["status"], "wrong")

    def test_drag_matches_the_requested_span_not_just_the_moving_caret(self):
        frame = dict(cursor=[4, 40], selection=[[4, 4, 39, 36]])
        self.assertTrue(response.matches(frame, {"range": [4, 4, 40]}))
        frame["selection"].append([2, 4, 39, 36])
        self.assertFalse(response.matches(frame, {"range": [4, 4, 40]}))


if __name__ == "__main__":
    unittest.main()
