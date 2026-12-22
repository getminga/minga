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

    def test_half_point_settle_requires_the_same_phase_in_both_bands(self):
        # A continuous signal sampled on the logical and backing-pixel grids.
        y = np.arange(400)[:, None]
        frequency = np.linspace(.45, .9, 120)

        def image(offset):
            ink = np.rint(128 + 64 * np.sin((y + offset) * frequency)).astype(np.uint8)
            return np.repeat(ink[:, :, None], 3, axis=2)

        down = image(9.5)
        mixed = down.copy()
        mixed[:, :56] = image(9)[:, :56]
        images = np.stack([image(0), down, mixed, image(8.5), image(18.5)])
        captures = [dict(time=i, image=i, missing=False, idle=False) for i in range(len(images))]
        window = dict(origin=[56, 28], cell=[4.25, 9])
        observed = list(gutter.ranks(images, captures, window, .5))
        self.assertEqual([sample["top"] for sample in observed], [0, 1, None, 1, 2])
        self.assertEqual([sample["at_rest"] for sample in observed], [True, False, False, False, False])

    def test_backing_pixel_phase_requires_both_bands_and_rejects_a_neighbor(self):
        original = np.random.default_rng(9).integers(0, 256, (800, 320, 3), dtype=np.uint8)
        def scroll(px):
            return np.roll(original, -px, axis=0)

        mixed = scroll(17)
        mixed[:, :112] = scroll(18)[:, :112]
        neighbor = scroll(18)
        neighbor[:, 112:] = scroll(36)[:, 112:]
        outside = original.copy()
        outside[:, 220:] = scroll(18)[:, 220:]
        outside[-20, 256] = 255
        images = np.stack([original, scroll(17), mixed, neighbor, outside, scroll(19), scroll(18)])
        captures = [dict(time=i, image=i, missing=False, idle=False) for i in range(len(images))]
        window = dict(origin=[56, 28], cell=[4.25, 9])
        observed = list(gutter.ranks(images, captures, window, .5, density=2))
        self.assertEqual([s["top"] for s in observed], [0, 1, None, None, 0, 1, 1])
        self.assertEqual([s["at_rest"] for s in observed], [True, False, False, False, True, False, True])

    def test_split_rounding_cannot_hide_a_stale_or_differently_aligned_band(self):
        original = np.random.default_rng(11).integers(0, 256, (800, 320, 3), dtype=np.uint8)
        rows = np.arange(len(original))
        mixed = original[(rows + 18 + (rows - 56) // 18 % 2) % len(rows)]
        stale, neighbor, shifted = (mixed.copy() for _ in range(3))
        stale[:, :112] = original[:, :112]
        neighbor[:, 112:] = np.roll(mixed[:, 112:], -18, axis=0)
        shifted[:, 112:] = np.roll(mixed[:, 112:], -1, axis=0)
        # At a tie neighboring samples can win even inside the same glyph.
        inside = mixed.copy()
        inside[::2, ::3] = original[(rows[::2] + 18) % len(rows), ::3]
        corrupted = inside.copy()
        corrupted[150, 48] ^= 127
        images = np.stack([original, mixed, stale, neighbor, shifted, inside, corrupted])
        captures = [dict(time=i, image=i, missing=False, idle=False) for i in range(len(images))]
        window = dict(origin=[56, 28], cell=[4.25, 9])
        observed = list(gutter.ranks(images, captures, window, .5, density=2))
        self.assertEqual([s["top"] for s in observed], [0, 1, None, None, None, 1, None])
        self.assertFalse(observed[1]["at_rest"])
        self.assertTrue(observed[1]["mixed"])
        self.assertTrue(observed[5]["mixed"])
    def test_one_refresh_of_stale_numbers_and_text_delays_first_match(self):
        initial = np.random.default_rng(10).integers(0, 256, (800, 320, 3), dtype=np.uint8)
        target = np.roll(initial, -18, axis=0)
        def observe(images):
            captures = [dict(id=i, time=i / 60, image=i, missing=False, idle=False) for i in range(len(images))]
            window = dict(origin=[56, 28], cell=[4.25, 9])
            before, *frames = gutter.ranks(np.stack(images), captures, window, .001, density=2)
            return gutter.probe.observe(.001, before, frames, lambda c: c["top"] == 1, 1000 / 60)

        prompt = observe([initial, target, target, target])
        delayed = observe([initial, initial, target, target, target])
        self.assertEqual((prompt["status"], delayed["status"]), ("matched", "matched"))
        self.assertEqual(delayed["sample"], prompt["sample"] + 1)
        self.assertAlmostEqual(delayed["time"] - prompt["time"], 1 / 60)
    def test_repeated_row_text_is_not_a_unique_viewport_even_with_unique_numbers(self):
        original = np.random.default_rng(8).integers(0, 256, (400, 120, 3), dtype=np.uint8)
        original[:, 56:] = 60
        captures = [dict(time=0, image=0, missing=False, idle=False)]
        window = dict(origin=[56, 28], cell=[4.25, 9])
        first = next(gutter.ranks(original[None], captures, window, .5))
        self.assertIsNone(first["top"])
