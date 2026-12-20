"""Run with the same Python environment as the benchmark, after prepare."""

import unittest

from report import dispatch_quarter, feedback, key_outcome, opportunity


class OpportunityTests(unittest.TestCase):
    def test_a_bound_zero_callback_is_not_a_lost_draw_or_positive_feedback(self):
        sample = {"stages": {"frame": 2}, "requested": {"cursor": [1, 0]}}
        draw = dict(row=1, col=0, drawable=12, attempt=3, present=1.01)
        callback = dict(drawable=12, presented=0)
        self.assertEqual(key_outcome(sample, [draw], {3: callback}), "zero")
        self.assertEqual(key_outcome(sample, [draw], {}), "no_feedback")
        self.assertEqual(key_outcome(sample, [], {}), "no_matching_draw")
        self.assertEqual(feedback(draw, dict(drawable=13, presented=1.03)), "wrong_drawable")

    def test_a_window_gap_does_not_cancel_independent_positive_metal_feedback(self):
        sample = {"status": "unsettled", "stages": {"frame": 2, "displayed": 1.032}}
        self.assertEqual(key_outcome(sample, [], {}), "positive")
        self.assertIsNone(dispatch_quarter([1, 1.032], 1.025, .016))
        self.assertEqual(dispatch_quarter([1.016, 1.032], 1.025, .016), 1)

    def test_an_earlier_submission_does_not_mean_an_earlier_display(self):
        ticks = [1, 1.016, 1.032, 1.048]
        self.assertEqual(opportunity(ticks, 1.011, 1.03204, .016), 2)
        self.assertEqual(opportunity(ticks, 1.002, 1.03197, .016), 2)
        self.assertEqual(opportunity(ticks, 1.011, 1.016, .016), 1)

    def test_dropped_callback_straddling_dispatch_cannot_claim_one_refresh(self):
        self.assertIsNone(opportunity([1, 1.032, 1.048], 1.022, 1.032, .016))

    def test_an_unobserved_or_off_phase_drawable_never_wins(self):
        for shown in (None, 0, 1.002, 1.024, 1.048):
            with self.subTest(shown=shown):
                self.assertIsNone(opportunity([1, 1.016, 1.032], 1.003, shown, .016))


if __name__ == "__main__":
    unittest.main()
