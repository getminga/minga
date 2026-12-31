"""First-correct scroll timing must wait for both the numbers and the text."""

import json
from pathlib import Path
import socket
import sys
import tempfile
import unittest
from unittest import mock

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "bench"))
import gutter_response as gutter
import visible_response_report as probe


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

    def test_gutter_stream_and_raw_agree_for_1x_and_2x_continuous(self):
        for continuous in (False, True):
            with self.subTest(continuous=continuous):
                density = 2 if continuous else 1
                width, height = (320, 800) if continuous else (320, 400)
                window = dict(origin=[56, 28], cell=[4.25, 9], width=320, height=400,
                              rows=40, totalLines=10_000, visualRows=10_000, foreground=True,
                              font="Menlo", fontSize=7, scale=2, hostMinusCASeconds=[0, 0])
                initial = np.random.default_rng(14).integers(40, 220, (height, width, 3), dtype=np.uint8)
                if continuous:
                    initial[-20, 256, 1] = 10
                down = np.roll(initial, -9 * density, axis=0)
                if continuous:
                    down[-20, 256, 1] = 240
                back = initial.copy()
                if continuous:
                    back[-20, 256, 1] = 20
                actions = [
                    dict(action="scroll", case="scroll", run=0, lines=1, intervalMs=16, pause=140),
                    dict(action="scroll", case="scroll", run=0, lines=-1, intervalMs=16, pause=140),
                ]
                sequence = [
                    ("sample", 0.98, initial, False),
                    ("input", 0, 0, 1.00),
                    ("input", 0, 1, 1.016),
                    ("input", 0, 2, 1.032),
                    ("sample", 1.032, down, False),
                    ("sample", 1.048, None, True),
                    ("sample", 1.064, None, True),
                    ("input", 1, 0, 1.12),
                    ("input", 1, 1, 1.136),
                    ("input", 1, 2, 1.152),
                    ("sample", 1.152, back, False),
                    ("sample", 1.168, None, True),
                    ("sample", 1.184, None, True),
                ]
                events = [dict(t=0.8 + i * 0.016, event=dict(refresh=dict(timestamp=0.8 + i * 0.016))) for i in range(110)]
                raw_chunks = []
                stream_records = []
                sidx = 0
                for item in sequence:
                    if item[0] == "input":
                        _, a, s, t = item
                        events.append(dict(t=t, event=dict(input=dict(action=a, step=s))))
                        events.append(dict(t=t + 0.0005, event=dict(dispatched=dict(action=a, step=s))))
                        stream_records.append(("input", a, s, t))
                    else:
                        _, t, rgb, idle = item
                        if rgb is not None:
                            bgra = np.empty((height, width, 4), dtype=np.uint8)
                            bgra[:, :, :3] = rgb[:, :, ::-1]
                            bgra[:, :, 3] = 255
                            payload = np.ascontiguousarray(bgra).tobytes()
                            raw_chunks.append(payload)
                            w, h, stride, status, flags = width, height, width * 4, 0, 0
                        else:
                            payload = b""
                            w = h = stride = 0
                            status, flags = (1, 1) if idle else (-1, 0)
                        events.append(dict(t=t + 0.0005, event=dict(pixels=dict(
                            status=status, time=t, width=w, height=h, stride=stride, idle=idle))))
                        stream_records.append(("sample", status, w, h, stride, flags, len(payload), sidx, t, t + 0.0005, payload))
                        sidx += 1
                events.sort(key=lambda e: e["t"])
                with tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp)
                    raw_dir, stream_dir = root / "raw", root / "stream"
                    raw_dir.mkdir()
                    stream_dir.mkdir()
                    for folder in (raw_dir, stream_dir):
                        (folder / "window.json").write_text(json.dumps(window))
                        (folder / "plan.json").write_text(json.dumps(actions))
                        (folder / "events.json").write_text(json.dumps(events))
                    (raw_dir / "window.bgra").write_bytes(b"".join(raw_chunks))
                    extent_factory = (lambda w: dict(width=320, height=w["height"] * 2, continuous=True)) if continuous else None
                    server = probe.PixelStreamServer(
                        stream_dir,
                        lambda w, ring: gutter.GutterObserver(w, actions, density=density, continuous=continuous, ring=ring),
                        extent_factory=extent_factory,
                    )
                    client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                    client.connect(str(server.socket_path))
                    try:
                        for rec in stream_records:
                            if rec[0] == "input":
                                client.sendall(probe.STREAM_HEADER.pack(1, rec[1], rec[2], 0, 0, 0, 0, 0, rec[3], 0.0))
                            else:
                                client.sendall(probe.STREAM_HEADER.pack(0, *rec[1:10]))
                                if rec[10]:
                                    client.sendall(rec[10])
                    finally:
                        client.close()
                    server.finish()
                    raw_events = list(probe.frame_events(raw_dir))
                    raw_images, raw_caps = probe.read_pixels(raw_dir, dict(width=width, height=height), raw_events)
                    raw_timeline = list(gutter.ranks(raw_images, raw_caps, window, 1.00, density))
                    stream_caps = probe.capture_timeline(list(probe.frame_events(stream_dir)))
                    stream_obs = probe.verify_observations(
                        [json.loads(line) for line in (stream_dir / "observations.jsonl").read_text().splitlines()],
                        stream_caps,
                    )
                    self.assertEqual([c["top"] for c in stream_obs], [c["top"] for c in raw_timeline])
                    self.assertEqual([c["at_rest"] for c in stream_obs], [c["at_rest"] for c in raw_timeline])
                    self.assertEqual([c["same_as_previous"] for c in stream_obs], [c["same_as_previous"] for c in raw_timeline])
                    self.assertFalse((stream_dir / "window.bgra").exists())
                    self.assertFalse((stream_dir / "diagnostics").exists())
                    # Compare saved strips.npy against raw crop slices.
                    y = round(window["origin"][1] * density)
                    expected_strips = np.stack([initial[y:y + 150 * density, :160 * density],
                                                down[y:y + 150 * density, :160 * density],
                                                back[y:y + 150 * density, :160 * density]])
                    self.assertTrue(np.array_equal(np.load(stream_dir / "strips.npy"), expected_strips))
                    if continuous:
                        meta = json.loads((stream_dir / "gutter_meta.json").read_text())
                        self.assertEqual((meta["beacon"]["min"], meta["beacon"]["max"], meta["beacon"]["changes"]), (10, 240, 2))

    def test_gutter_1x_idle_before_t0_and_untimestamped_gap_preserve_action_0(self):
        width, height = 320, 400
        window = dict(origin=[56, 28], cell=[4.25, 9], width=width, height=height,
                      rows=40, totalLines=10_000, visualRows=10_000, foreground=True,
                      font="Menlo", fontSize=7, scale=2, hostMinusCASeconds=[0, 0])
        initial = np.random.default_rng(19).integers(40, 220, (height, width, 3), dtype=np.uint8)
        down = np.roll(initial, -9, axis=0)
        actions = [dict(action="scroll", case="scroll", run=0, lines=1, intervalMs=16, pause=140)]
        observer = gutter.GutterObserver(window, actions, density=1, continuous=False)
        # Complete frame, untimestamped gap with callback >= t0, then pre-t0 idle frame (Blockers #2 & #3).
        observer.on_sample(dict(id=0, image=0, idle=False, missing=False, time=0.90, callback=0.901, status=0), initial)
        observer.on_input(0, 0, 1.00)
        observer.on_sample(dict(id=1, image=None, idle=False, missing=True, time=0.0, callback=1.001, status=-1), None)
        observer.on_sample(dict(id=2, image=0, idle=False, missing=False, time=0.95, callback=0.951, status=0), initial)
        observer.on_sample(dict(id=3, image=0, idle=True, missing=False, time=0.98, callback=0.981, status=1), None)
        observer.on_input(0, 1, 1.016)
        observer.on_input(0, 2, 1.032)
        observer.on_sample(dict(id=4, image=1, idle=False, missing=False, time=1.032, callback=1.033, status=0), down)
        observer.on_sample(dict(id=5, image=1, idle=True, missing=False, time=1.048, callback=1.049, status=1), None)
        observer.on_sample(dict(id=6, image=1, idle=True, missing=False, time=1.064, callback=1.065, status=1), None)
        timeline = observer.finalize()
        self.assertEqual(timeline[3]["top"], 0)
        self.assertTrue(timeline[3]["at_rest"])
        self.assertTrue(timeline[3]["same_as_previous"])
        self.assertEqual([timeline[i]["top"] for i in (4, 5, 6)], [1, 1, 1])
        visible = probe.observe(1.016, timeline[3], timeline[4:], lambda c: c["top"] == 1, 16)
        self.assertEqual(visible["status"], "matched")

    def test_gutter_missing_callback_before_t0_keeps_prior_calibration_image_and_gap(self):
        width, height = 320, 400
        window = dict(origin=[56, 28], cell=[4.25, 9], width=width, height=height,
                      rows=40, totalLines=10_000, visualRows=10_000, foreground=True,
                      font="Menlo", fontSize=7, scale=2, hostMinusCASeconds=[0, 0])
        initial = np.random.default_rng(23).integers(40, 220, (height, width, 3), dtype=np.uint8)
        down = np.roll(initial, -9, axis=0)
        actions = [dict(action="scroll", case="scroll", run=0, lines=1, intervalMs=16, pause=140)]
        captures = [
            dict(id=0, image=0, idle=False, missing=False, time=0.90, callback=0.901, status=0),
            dict(id=1, image=None, idle=False, missing=True, time=0.95, callback=0.951, status=-1),
            dict(id=2, image=1, idle=False, missing=False, time=1.010, callback=1.011, status=0),
            dict(id=3, image=2, idle=False, missing=False, time=1.032, callback=1.033, status=0),
            dict(id=4, image=2, idle=True, missing=False, time=1.048, callback=1.049, status=1),
            dict(id=5, image=2, idle=True, missing=False, time=1.064, callback=1.065, status=1),
        ]
        images = np.stack([initial, initial, down])
        raw_timeline = list(gutter.ranks(images, captures, window, 1.00, density=1))
        observer = gutter.GutterObserver(window, actions, density=1, continuous=False)
        observer.on_sample(captures[0], initial)
        observer.on_sample(captures[1], None)
        observer.on_input(0, 0, 1.00)
        observer.on_input(0, 1, 1.016)
        observer.on_input(0, 2, 1.032)
        observer.on_sample(captures[2], initial)
        observer.on_sample(captures[3], down)
        observer.on_sample(captures[4], None)
        observer.on_sample(captures[5], None)
        stream_timeline = observer.finalize()
        self.assertEqual([c.get("missing") for c in stream_timeline], [c.get("missing") for c in raw_timeline])
        self.assertEqual([c.get("top") for c in stream_timeline], [c.get("top") for c in raw_timeline])
        self.assertEqual([c.get("same_as_previous") for c in stream_timeline], [c.get("same_as_previous") for c in raw_timeline])
        visible = probe.observe(1.016, stream_timeline[2], stream_timeline[3:], lambda c: c["top"] == 1, 16)
        self.assertEqual(visible["status"], "matched")

        # Pre-t0 complete -> missing -> idle and post-t0 missing -> idle must also match raw ranks().
        idle_captures = [
            dict(id=0, image=0, idle=False, missing=False, time=0.90, callback=0.901, status=0),
            dict(id=1, image=None, idle=False, missing=True, time=0.94, callback=0.941, status=-1),
            dict(id=2, image=0, idle=True, missing=False, time=0.98, callback=0.981, status=1),
            dict(id=3, image=None, idle=False, missing=True, time=1.010, callback=1.011, status=-1),
            dict(id=4, image=0, idle=True, missing=False, time=1.024, callback=1.025, status=1),
            dict(id=5, image=1, idle=False, missing=False, time=1.040, callback=1.041, status=0),
        ]
        raw_idle = list(gutter.ranks(np.stack([initial, down]), idle_captures, window, 1.00, density=1))
        obs_idle = gutter.GutterObserver(window, actions, density=1, continuous=False)
        obs_idle.on_sample(idle_captures[0], initial)
        obs_idle.on_sample(idle_captures[1], None)
        obs_idle.on_sample(idle_captures[2], None)
        obs_idle.on_input(0, 0, 1.00)
        obs_idle.on_input(0, 1, 1.016)
        obs_idle.on_input(0, 2, 1.032)
        obs_idle.on_sample(idle_captures[3], None)
        obs_idle.on_sample(idle_captures[4], None)
        obs_idle.on_sample(idle_captures[5], down)
        stream_idle = obs_idle.finalize()
        self.assertEqual(stream_idle, raw_idle)

    def test_continuous_gutter_flat_beacon_retains_diagnostics_and_fails_reduction(self):
        density = 2
        width, height = 320, 800
        window = dict(origin=[56, 28], cell=[4.25, 9], width=320, height=400,
                      rows=40, totalLines=10_000, visualRows=10_000, foreground=True,
                      font="Menlo", fontSize=7, scale=2, hostMinusCASeconds=[0, 0])
        initial = np.random.default_rng(31).integers(40, 220, (height, width, 3), dtype=np.uint8)
        down = np.roll(initial, -18, axis=0)
        back = initial.copy()
        # Keep the compositor beacon pixel flat across all frames while scrolls match cleanly.
        for frame in (initial, down, back):
            frame[-20, 256, 1] = 100
        actions = [
            dict(action="scroll", case="scroll", run=0, lines=1, intervalMs=16, pause=140),
            dict(action="scroll", case="scroll", run=0, lines=-1, intervalMs=16, pause=140),
        ]
        sequence = [
            ("sample", 0.90, initial, False),
            ("input", 0, 0, 1.00),
            ("input", 0, 1, 1.016),
            ("input", 0, 2, 1.032),
            ("sample", 1.032, down, False),
            ("sample", 1.048, None, True),
            ("sample", 1.064, None, True),
            ("input", 1, 0, 1.12),
            ("input", 1, 1, 1.136),
            ("input", 1, 2, 1.152),
            ("sample", 1.152, back, False),
            ("sample", 1.168, None, True),
            ("sample", 1.184, None, True),
        ]
        events = [dict(t=0.8 + i * 0.016, event=dict(refresh=dict(timestamp=0.8 + i * 0.016))) for i in range(110)]
        events.extend([
            dict(t=1.018, event=dict(apply=dict(generation=1, frame=1, input=1, mode="NORMAL", drawer=False))),
            dict(t=1.019, event=dict(draw=dict(generation=1, frame=1, attempt=1, row=0, col=0, origin=1, offset=0.0))),
            dict(t=1.0195, event=dict(atlas=dict(attempt=1, poolSlot=0, occupied=10, capacity=64, text=1, rows=40, uploads=1, bytes=1024, evictions=0))),
            dict(t=1.020, event=dict(submit=dict(attempt=1, copy=False))),
            dict(t=1.021, event=dict(gpu=dict(attempt=1, copy=False, start=1.0202, end=1.0209, completed=True))),
        ])
        stream_records = []
        sidx = 0
        for item in sequence:
            if item[0] == "input":
                _, a, s, t = item
                events.append(dict(t=t, event=dict(input=dict(action=a, step=s))))
                events.append(dict(t=t + 0.0005, event=dict(dispatched=dict(action=a, step=s))))
                stream_records.append(("input", a, s, t))
            else:
                _, t, rgb, idle = item
                if rgb is not None:
                    bgra = np.empty((height, width, 4), dtype=np.uint8)
                    bgra[:, :, :3] = rgb[:, :, ::-1]
                    bgra[:, :, 3] = 255
                    payload = np.ascontiguousarray(bgra).tobytes()
                    w, h, stride, status, flags = width, height, width * 4, 0, 0
                else:
                    payload = b""
                    w = h = stride = 0
                    status, flags = 1, 1
                events.append(dict(t=t + 0.0005, event=dict(pixels=dict(
                    status=status, time=t, width=w, height=h, stride=stride, idle=idle))))
                stream_records.append(("sample", status, w, h, stride, flags, len(payload), sidx, t, t + 0.0005, payload))
                sidx += 1
        events.sort(key=lambda e: e["t"])
        with tempfile.TemporaryDirectory() as tmp:
            stream_dir = Path(tmp) / "stream"
            stream_dir.mkdir()
            (stream_dir / "window.json").write_text(json.dumps(window))
            (stream_dir / "plan.json").write_text(json.dumps(actions))
            (stream_dir / "events.json").write_text(json.dumps(events))
            frame_bytes = width * height * 4
            (stream_dir / "capture.json").write_text(json.dumps(dict(
                mode="stream", rawRecording=False, continuous=True,
                bufferBudgetBytes=probe.DEFAULT_HANDOFF_BUDGET_BYTES,
                peakBufferedBytes=frame_bytes, acceptedSamples=sidx,
                acceptedImages=3, bytesStreamed=frame_bytes * 3, rawBytesWritten=0,
            )))
            server = probe.PixelStreamServer(
                stream_dir,
                lambda w, ring: gutter.GutterObserver(w, actions, density=density, continuous=True, ring=ring),
                extent_factory=lambda w: dict(width=320, height=w["height"] * 2, continuous=True),
            )
            client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            client.connect(str(server.socket_path))
            try:
                for rec in stream_records:
                    if rec[0] == "input":
                        client.sendall(probe.STREAM_HEADER.pack(1, rec[1], rec[2], 0, 0, 0, 0, 0, rec[3], 0.0))
                    else:
                        client.sendall(probe.STREAM_HEADER.pack(0, *rec[1:10]))
                        if rec[10]:
                            client.sendall(rec[10])
            finally:
                client.close()
            diagnostic = server.finish()
            self.assertIsNotNone(diagnostic)
            self.assertEqual(diagnostic["reason"], "No compositor beacon")
            self.assertFalse((stream_dir / "window.bgra").exists())
            manifest_path = stream_dir / "diagnostics" / "manifest.json"
            frames_path = stream_dir / "diagnostics" / "frames.bgra"
            self.assertTrue(manifest_path.exists())
            self.assertTrue(frames_path.exists())
            self.assertEqual((stream_dir / "diagnostics").stat().st_mode & 0o777, 0o700)
            self.assertEqual(manifest_path.stat().st_mode & 0o777, 0o600)
            self.assertEqual(frames_path.stat().st_mode & 0o777, 0o600)
            manifest = json.loads(manifest_path.read_text())
            self.assertEqual(manifest["reason"], "No compositor beacon")
            self.assertGreater(manifest["retained_bytes"], 0)
            cap = json.loads((stream_dir / "capture.json").read_text())
            self.assertTrue(cap["diagnosticFrames"]["retained"])
            # Parent reducer still rejects the capture with the authoritative beacon failure.
            with mock.patch.object(gutter, "plan", return_value=actions):
                with self.assertRaisesRegex(ValueError, "No compositor beacon"):
                    gutter.reduce_window(stream_dir, 40, dict(continuous=True))
