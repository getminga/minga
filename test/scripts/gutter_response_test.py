"""First-correct scroll timing must wait for both the numbers and the text."""

from pathlib import Path
import sys
import unittest

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "bench"))
import gutter_response as gutter


class GutterResponseTests(unittest.TestCase):
    def test_a_moving_label_cannot_hide_a_stale_number_or_the_reverse(self):
        pitch = 9
        window = dict(origin=[56, 28], cell=[4.25, pitch])
        original = np.random.default_rng(7).integers(0, 256, (400, 120, 3), dtype=np.uint8)
        advanced = np.roll(original, -pitch, axis=0)
        stale_gutter = advanced.copy()
        stale_gutter[:, :56] = original[:, :56]
        stale_text = advanced.copy()
        stale_text[:, 56:] = original[:, 56:]
        images = np.stack([original, stale_gutter, stale_text, np.roll(advanced, 1, axis=0), original])
        captures = [dict(time=i, image=i, missing=False, idle=False) for i in range(len(images))]
        observed = list(gutter.ranks(images, captures, window, .5))
        self.assertEqual([sample["top"] for sample in observed], [0, None, None, 1, 0])

    def test_repeated_row_text_is_not_a_unique_viewport_even_with_unique_numbers(self):
        original = np.random.default_rng(8).integers(0, 256, (400, 120, 3), dtype=np.uint8)
        original[:, 56:] = 60
        captures = [dict(time=0, image=0, missing=False, idle=False)]
        window = dict(origin=[56, 28], cell=[4.25, 9])
        first = next(gutter.ranks(original[None], captures, window, .5))
        self.assertIsNone(first["top"])
