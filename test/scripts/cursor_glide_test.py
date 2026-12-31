"""Offline edge cases for the cursor-glide comparison. No window or input required."""

import json
from pathlib import Path
import socket
import sys
import tempfile
import time
import unittest
import unittest.mock

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "bench"))
import cursor_glide_report as glide
from cursor_glide import check_activity, check_window
import visible_response_report as response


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

    def test_cursor_glide_stream_and_raw_agree_on_calibration_and_scoring(self):
        window = dict(display=1, foreground=True, reduceMotion=False, cursorPreference=False, cursorReduceMotion=False,
                      cursorAnimate=False, width=960, height=680, scale=2, font="Menlo", fontSize=14,
                      cell=[8, 20], origin=[80, 35], rows=30, cols=106, totalLines=200, visualRows=200,
                      lowPower=False, cursorDuration=.035, hostMinusCASeconds=[0, 0])

        def frame_at(row):
            img = np.full((680, 960, 3), 48, dtype=np.uint8)
            y = 35 + row * 20
            img[y:y + 20, 80:904] = [65, 69, 89]
            img[y:y + 20, 80:88] = [0, 115, 250]
            response.Pixels.pill(img)[:] = [140, 170, 238]
            glide.position(img)[:] = [50 + row * 20, 60, 70]
            return img

        f0 = frame_at(0)
        f1 = frame_at(1)
        plan = [
            dict(action="key", case="reset", keys="l0", run=0, row=0),
            dict(action="key", case="isolated", keys="j", run=0, row=1),
            dict(action="key", case="isolated", keys="k", run=0, row=0),
            dict(action="key", case="isolated", keys="j", run=1, row=1),
            dict(action="key", case="idle", keys="j", run=1, row=1),
        ]
        sequence = [
            ("input", 0, 0, 0.90),
            ("sample", 0.98, f0, False),
            ("input", 1, 0, 1.00),
            ("sample", 1.02, f1, False),
            ("input", 2, 0, 1.10),
            ("sample", 1.12, f0, False),
            ("input", 3, 0, 1.20),
            ("draw", 1.202, 1, 1, 1, 0, 10),
            ("sample", 1.216, f1, False),
            ("sample", 1.232, None, True),
            ("sample", 1.248, None, True),
            ("input", 4, 0, 1.30),
            ("sample", 1.60, f1, False),
        ]
        events = [dict(t=0.8 + i * 0.016, event=dict(refresh=dict(timestamp=0.8 + i * 0.016))) for i in range(60)]
        raw_chunks = []
        stream_records = []
        sidx = 0
        for item in sequence:
            if item[0] == "input":
                _, a, s, t = item
                events.append(dict(t=t, event=dict(input=dict(action=a, step=s))))
                if a == 3:
                    events.append(dict(t=t + 0.0002, event=dict(key=dict(input=10))))
                events.append(dict(t=t + 0.0005, event=dict(dispatched=dict(action=a, step=s))))
                stream_records.append(("input", a, s, t))
            elif item[0] == "draw":
                _, t, gen, frm, row, col, seq = item
                events.append(dict(t=t - 0.0005, event=dict(apply=dict(generation=gen, frame=frm, input=seq, mode="NORMAL", drawer=False))))
                events.append(dict(t=t, event=dict(draw=dict(generation=gen, frame=frm, attempt=1, row=row, col=col, origin=0, offset=0.0))))
                events.append(dict(t=t + 0.0005, event=dict(submit=dict(attempt=1, copy=False))))
            else:
                _, t, rgb, idle = item
                if rgb is not None:
                    bgra = np.empty((680, 960, 4), dtype=np.uint8)
                    bgra[:, :, :3] = rgb[:, :, ::-1]
                    bgra[:, :, 3] = 255
                    payload = np.ascontiguousarray(bgra).tobytes()
                    raw_chunks.append(payload)
                    w, h, stride, status, flags = 960, 680, 960 * 4, 0, 0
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
            root = Path(tmp)
            raw_dir, stream_dir = root / "raw", root / "stream"
            raw_dir.mkdir()
            stream_dir.mkdir()
            for folder in (raw_dir, stream_dir):
                (folder / "window.json").write_text(json.dumps(window))
                (folder / "plan.json").write_text(json.dumps(plan))
                (folder / "events.json").write_text(json.dumps(events))
            (raw_dir / "window.bgra").write_bytes(b"".join(raw_chunks))
            server = response.PixelStreamServer(
                stream_dir,
                lambda w, ring: glide.CursorGlideObserver(w, plan, source=False, ring=ring),
            )
            client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            client.connect(str(server.socket_path))
            try:
                for rec in stream_records:
                    if rec[0] == "input":
                        client.sendall(response.STREAM_HEADER.pack(1, rec[1], rec[2], 0, 0, 0, 0, 0, rec[3], 0.0))
                    else:
                        client.sendall(response.STREAM_HEADER.pack(0, *rec[1:10]))
                        if rec[10]:
                            client.sendall(rec[10])
            finally:
                client.close()
            server.finish(retain_ring=True)
            raw_summary = glide.reduce_run(raw_dir, False)
            stream_summary = glide.reduce_run(stream_dir, False, diagnostics=server)
            server.release_diagnostics()
            self.assertEqual((stream_dir / "samples.jsonl").read_text(), (raw_dir / "samples.jsonl").read_text())
            self.assertEqual(stream_summary["counts"], raw_summary["counts"])
            self.assertEqual(stream_summary["blink"], raw_summary["blink"])
            self.assertEqual(stream_summary["evidence"]["mode"], "stream")
            self.assertFalse(stream_summary["evidence"]["raw_recording"])
            self.assertIsNone(stream_summary["evidence"]["diagnostic_frames"])
            self.assertEqual(raw_summary["evidence"]["mode"], "raw")
            self.assertTrue(raw_summary["evidence"]["raw_recording"])
            self.assertFalse((stream_dir / "window.bgra").exists())
            self.assertFalse((stream_dir / "diagnostics").exists())

            # Withholding the target draw's submit record produces `no_target_draw` only in the
            # authoritative final reducer; the retained ring must save bounded diagnostics on failure.
            raw_fail, stream_fail = root / "raw-fail", root / "stream-fail"
            raw_fail.mkdir()
            stream_fail.mkdir()
            no_submit_events = [e for e in events if "submit" not in e["event"]]
            for folder in (raw_fail, stream_fail):
                (folder / "window.json").write_text(json.dumps(window))
                (folder / "plan.json").write_text(json.dumps(plan))
                (folder / "events.json").write_text(json.dumps(no_submit_events))
            (raw_fail / "window.bgra").write_bytes(b"".join(raw_chunks))
            (stream_fail / "capture.json").write_text(json.dumps(dict(
                mode="stream", rawRecording=False, continuous=False,
                bufferBudgetBytes=response.DEFAULT_HANDOFF_BUDGET_BYTES,
                peakBufferedBytes=len(raw_chunks[0]), acceptedSamples=sidx,
                acceptedImages=len(raw_chunks), bytesStreamed=sum(len(c) for c in raw_chunks),
                rawBytesWritten=0,
            )))
            fail_server = response.PixelStreamServer(
                stream_fail,
                lambda w, ring: glide.CursorGlideObserver(w, plan, source=False, ring=ring),
            )
            client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            client.connect(str(fail_server.socket_path))
            try:
                for rec in stream_records:
                    if rec[0] == "input":
                        client.sendall(response.STREAM_HEADER.pack(1, rec[1], rec[2], 0, 0, 0, 0, 0, rec[3], 0.0))
                    else:
                        client.sendall(response.STREAM_HEADER.pack(0, *rec[1:10]))
                        if rec[10]:
                            client.sendall(rec[10])
            finally:
                client.close()
            fail_server.finish(retain_ring=True)
            self.assertFalse((stream_fail / "diagnostics").exists())
            raw_fail_summary = glide.reduce_run(raw_fail, False)
            stream_fail_summary = glide.reduce_run(stream_fail, False, diagnostics=fail_server)
            fail_server.release_diagnostics()
            self.assertEqual(raw_fail_summary["counts"], {"no_target_draw": 1})
            self.assertEqual(stream_fail_summary["counts"], {"no_target_draw": 1})
            self.assertEqual((stream_fail / "samples.jsonl").read_text(), (raw_fail / "samples.jsonl").read_text())
            manifest_path = stream_fail / "diagnostics" / "manifest.json"
            frames_path = stream_fail / "diagnostics" / "frames.bgra"
            self.assertTrue(manifest_path.exists())
            self.assertTrue(frames_path.exists())
            self.assertEqual((stream_fail / "diagnostics").stat().st_mode & 0o777, 0o700)
            self.assertEqual(manifest_path.stat().st_mode & 0o777, 0o600)
            self.assertEqual(frames_path.stat().st_mode & 0o777, 0o600)
            manifest = json.loads(manifest_path.read_text())
            self.assertIn("no_target_draw", manifest["reason"])
            self.assertGreater(manifest["retained_bytes"], 0)
            self.assertLessEqual(manifest["retained_bytes"], response.DEFAULT_DIAGNOSTIC_BUDGET_BYTES)
            cap = json.loads((stream_fail / "capture.json").read_text())
            self.assertTrue(cap["diagnosticFrames"]["retained"])
            self.assertTrue(stream_fail_summary["evidence"]["diagnostic_frames"]["retained"])
            self.assertEqual(fail_server.ring.buffered_bytes, 0)

    def test_streaming_video_uses_refresh_fps_independent_lead_in_rejects_gaps_and_closes(self):
        class FakeWriter:
            def __init__(self):
                self.frames = []
                self.closed = False

            def send(self, frame):
                if frame is not None:
                    self.frames.append(frame)

            def close(self):
                self.closed = True

        created = {}

        class FakeFFmpeg:
            @staticmethod
            def write_frames(path, size, fps, **kwargs):
                writer = FakeWriter()
                created["fps"] = fps
                created["writer"] = writer
                created["kwargs"] = kwargs
                return writer

        frame = np.zeros((20, 20, 3), dtype=np.uint8)
        with unittest.mock.patch.dict(sys.modules, {"imageio_ffmpeg": FakeFFmpeg}):
            vid = glide._StreamingVideo(Path("out.mp4"), 20, 20)
            # Buffer 24 lead-in frames at 120 Hz (> 12 diagnostic ring frames).
            for i in range(24):
                vid.buffer_lead_in(1.0 + i / 120.0, frame)
            refreshes = [1.0 + i / 120.0 for i in range(30)]
            vid.start(1.18, refreshes)
            self.assertAlmostEqual(created["fps"], 120.0, places=2)
            self.assertIn("-preset", created["kwargs"]["output_params"])
            vid.advance(1.20, frame)
            # A missing sample inside the playback window must fail like offline video().
            vid.advance(1.21, None, missing=True)
            with self.assertRaisesRegex(ValueError, "Incomplete paired playback"):
                vid.advance(1.23, frame)
            vid.close()
            self.assertTrue(created["writer"].closed)

            # One complete frame followed by idle samples spanning >120 ms before warm_start
            # must carry the evicted complete frame forward instead of raising Incomplete paired playback.
            vid2 = glide._StreamingVideo(Path("out2.mp4"), 20, 20)
            vid2.buffer_lead_in(1.016, frame)
            vid2.buffer_lead_in(1.032, None, idle=True)
            vid2.buffer_lead_in(1.160, None, idle=True)
            vid2.start(1.180, refreshes)
            vid2.advance(1.200, None)
            self.assertGreater(len(created["writer"].frames), 0)
            vid2.close()
            self.assertTrue(created["writer"].closed)


if __name__ == "__main__":
    unittest.main()
