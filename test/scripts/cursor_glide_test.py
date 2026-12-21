"""Offline edge cases for the cursor-glide comparison. No window or input required."""

from pathlib import Path
import sys
import time
import unittest

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "bench"))
import cursor_glide_report as glide
from cursor_glide import check_activity, check_window


def observation(i, y, changed=False, position=False):
    return dict(id=i, time=1 + .01 * i, box=[2, y, 9, y + 19], changed=changed, position=position, missing=False)


def score(frames, direction=(1, 1)):
    draws = [dict(t=1.001, attempt=1, input=2, row=1, col=0, render_submit=1.002),
             dict(t=1.003, attempt=2, input=3, row=1, col=0, render_submit=1.004),
             dict(t=1.015, attempt=3, input=3, row=1, col=0)]
    return glide.score(frames, 1.0, 1.0, 10, [2, 20, 9, 39], direction, draws, dict(input=3, target=[1, 0]))


class CursorGlideTest(unittest.TestCase):
    def test_covering_cell_centre_is_not_arrival(self):
        block = np.zeros((46, 16, 3), np.uint8)
        block[15:35, 2:10] = [0, 122, 255]
        intermediate = observation(2, 15, True, True)
        intermediate["box"] = glide.caret_box(block, [0, 122, 255])
        frames = [observation(-1, 0), observation(1, 0, True), intermediate,
                  *[observation(i, 20, True, True) for i in range(3, 6)]]
        row = score(frames)
        self.assertEqual(row["status"], "matched")
        self.assertEqual((row["changed_ms"], row["first_motion_ms"], row["arrival_ms"], row["modeline_ms"]), (10, 20, 30, 20))
        self.assertEqual((row["to_target_draw_ms"], row["extra_draws"], row["submitted"]), (3, 1, 2))

    def test_motion_toward_old_target_does_not_start_a_reversal(self):
        frames = [observation(-1, 45), observation(1, 50), observation(2, 40, True, True),
                  *[observation(i, 20, True, True) for i in range(3, 6)]]
        row = score(frames, (1, -1))
        self.assertEqual((row["first_motion_ms"], row["final_settle_ms"]), (20, 30))

    def test_snapped_repeat_and_reversal_have_no_caret_gap_despite_earlier_motion(self):
        for sign in (1, -1):
            with self.subTest(direction=sign):
                frames = [observation(-1, 20 - 40 * sign), observation(2, 20 - 20 * sign),
                          *[observation(i, 20, True, True) for i in range(13, 16)]]
                draws = [dict(t=1.105, attempt=2, input=3, row=1, col=0, render_submit=1.106)]
                row = glide.score(frames, 1, 1.1, 10, [2, 20, 9, 39], (1, sign), draws,
                                  dict(input=3, target=[1, 0]))
                self.assertEqual(row["first_motion_ms"], 20)
                self.assertEqual(row["to_target_draw_ms"], 5)
                self.assertEqual(row["final_settle_ms"], 30)
                self.assertEqual(row["arrival_minus_change_ms"], 0)

    def test_only_a_visible_interruption_enters_the_paired_reversal_timings(self):
        outward = dict(sent=1, input=3, target=[4, 0])
        draw = dict(input=3, row=4, col=0, attempt=1, t=1.001, render_submit=1.002, displayed=1.005)
        reverse = dict(sent=1.024, enqueue=1.025)
        goal = observation(0, 80)["box"]
        control = dict(case="reverse", action=1, status="matched", arrival_ms=40, first_motion_ms=10,
                       final_settle_ms=40, modeline_ms=15, changed_ms=40, to_target_draw_ms=13,
                       arrival_minus_change_ms=0, extra_draws=0, period_ms=10)
        glide.qualify_reversal(control, outward, reverse, [], [], goal, dict(cursorAnimate=False))
        self.assertEqual(control["outward"]["status"], "snap_control")
        for reason, ys, presentation, key in [
            ("mid_glide", [51, 61, 72], draw, reverse),
            ("already_arrived", [61, 80, 80], draw, reverse),
            ("insufficient_pixels", [61, None, 72], draw, reverse),
            ("no_travel_across_key", [51, 61, 61], draw, reverse),
            ("no_outward_presentation_before_key", [51, 61, 72], dict(draw, displayed=1.030), reverse),
            ("no_outward_presentation_before_key", [51, 61, 72], dict(draw, input=2), reverse),
            ("outside_glide_interval", [51, 61, 72], draw, dict(reverse, enqueue=1.065)),
        ]:
            with self.subTest(reason=reason):
                frames = [observation(i, y) if y else dict(observation(i, 0), box=None)
                          for i, y in enumerate(ys, 1)]
                row = dict(control, arrival_ms=90)
                glide.qualify_reversal(row, outward, key, [presentation], frames, goal,
                                       dict(cursorAnimate=True, cursorDuration=.035))
                self.assertEqual(row["outward"]["status"], reason)
                count = int(reason == "mid_glide")
                self.assertEqual(glide.paired([row], [control])["reverse"]["arrival_ms"]["n"], count)
                summary = glide.group([row])["reverse"]
                self.assertEqual("arrival_ms" in summary, bool(count))
                self.assertEqual(summary["return_move"]["arrival_ms"]["median"], 90)

    def test_pointer_movement_alone_invalidates_the_idle_control(self):
        def idle(source, event):
            return 0 if event == 5 else 1000
        with self.assertRaisesRegex(RuntimeError, "User activity"):
            check_activity(idle, time.monotonic() - 2)

    def test_reappearing_old_caret_cannot_enter_successful_timings(self):
        frames = [observation(-1, 0), observation(1, 20, True, True), observation(2, 0, True, True),
                  *[observation(i, 20, True, True) for i in range(3, 6)]]
        row = score(frames)
        self.assertEqual(row["status"], "arrival_regressed")
        self.assertNotIn("arrival_ms", glide.group([dict(row, case="isolated")])["isolated"])

    def test_missing_image_does_not_count_as_blink_or_restoration(self):
        visible = [2, 20, 9, 39]
        frames = [dict(time=1.3, missing=False, idle=True, box=visible),
                  dict(time=1.5, missing=True, idle=False, box=None),
                  dict(time=1.55, missing=False, idle=False, box=None),
                  dict(time=2.1, missing=False, idle=False, box=visible)]
        result = glide.idle_observation(frames, visible, 1, [dict(t=1.01), dict(t=1.54), dict(t=2.09)])
        self.assertEqual((result["first_hidden_ms"], result["restored_ms"], result["idle_draws"]), (550, 1100, 2))

    def test_pair_does_not_use_an_unmatched_fast_arm_for_the_delta(self):
        common = dict(case="jump", status="matched", first_motion_ms=10, modeline_ms=10,
                      changed_ms=10, to_target_draw_ms=2, extra_draws=0, final_settle_ms=25, arrival_minus_change_ms=0)
        on = [dict(common, action=1, arrival_ms=60), dict(common, action=2, status="wrong")]
        off = [dict(common, action=1, arrival_ms=25), dict(common, action=2, arrival_ms=10)]
        paired = glide.paired(on, off)["jump"]
        self.assertEqual((paired["matched"], paired["arrival_ms"]["median"]), (1, 35))

    def test_failed_setting_or_different_display_cannot_enter_pair(self):
        window = dict(display=1, foreground=True, reduceMotion=False, cursorPreference=True, cursorReduceMotion=True,
                      cursorAnimate=False, width=960, height=680, scale=2, font="Menlo", fontSize=14,
                      cell=[8, 20], lowPower=False, cursorDuration=.035)
        with self.assertRaisesRegex(ValueError, "Unexpected effective"):
            check_window(window, window, "on", window)
        with self.assertRaisesRegex(ValueError, "Changed display"):
            check_window(dict(window, display=2), window, "reduced", window)


if __name__ == "__main__":
    unittest.main()
