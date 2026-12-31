"""Offline checks for bench/visible_response.py. No macOS window or live input required."""

import hashlib
import json
import os
from pathlib import Path
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "bench"))
import visible_response as runner
import visible_response_report as response
import compare_response as comparison
import gtk_response


class PairedResponseTest(unittest.TestCase):
    def test_redirected_cargo_build_uses_its_executable_despite_a_stale_default(self):
        with tempfile.TemporaryDirectory() as folder:
            workspace = Path(folder).resolve()
            stale = workspace / "target/release/minga-gtk"
            stale.parent.mkdir(parents=True)
            stale.write_bytes(b"older renderer")
            (workspace / "Cargo.toml").write_text(
                '[package]\nname = "minga-gtk"\nversion = "0.1.0"\nedition = "2021"\n'
                '[features]\nvisible-response = []\n')
            (workspace / "src").mkdir()
            (workspace / "src/main.rs").write_text('fn main() { println!("current renderer"); }\n')
            subprocess.run(["cargo", "generate-lockfile", "--offline"], cwd=workspace, check=True)
            target = workspace / "redirected"
            host = subprocess.check_output(["rustc", "--print", "host-tuple"], text=True).strip()
            with patch.dict(os.environ, CARGO_TARGET_DIR=str(target), CARGO_BUILD_TARGET=host):
                app, digest = gtk_response.build_renderer(workspace)
            self.assertEqual(app, target / host / "release/minga-gtk")
            self.assertEqual(subprocess.check_output([app], text=True), "current renderer\n")
            self.assertEqual(digest, hashlib.sha256(app.read_bytes()).hexdigest())

    def test_matching_checkout_cannot_cover_a_different_renderer_or_viewport(self):
        mac = dict(checkout="a", rendererBuild=dict(commit="a"), smoke=False, build="Release")
        with self.assertRaisesRegex(ValueError, "revision"):
            comparison.check_pair(mac, dict(mac, rendererBuild=dict(commit="b")))
        window = dict(rows=30, cols=106)
        with self.assertRaisesRegex(ValueError, "cols"):
            comparison.check_windows(window, dict(window, cols=104))

    def test_a_paint_and_the_next_clocks_feedback_cannot_close_a_snapshot(self):
        events = [dict(kind="snapshot", clock=9, t=1), dict(kind="paint", clock=9, t=1.01),
                  dict(kind="timing", clock=9, complete=False, presentation_us=1011000),
                  dict(kind="timing", clock=10, complete=True, presentation_us=1012000)]
        draw, = comparison.gtk_attempts(events)
        self.assertEqual(draw["paint"], 1.01)
        self.assertIsNone(draw["displayed"])

    def test_a_later_drawable_does_not_erase_stale_state_at_the_first_attempt(self):
        commits = [dict(id=(2, 9), t=1.001, input=4)]
        draws = [dict(id=(1, 9), t=1.004, row=0, col=0),
                 dict(id=(2, 9), t=1.020, row=1, col=0, displayed=1.032)]
        sample = comparison.link(1, 4, {"cursor": [1, 0]}, commits, draws, False)
        self.assertTrue(sample["stale"])
        self.assertEqual(sample["commit_draw"], 3)
        self.assertEqual(sample["input_feedback"], 32)

    def test_a_mac_echo_does_not_prove_text_selection_or_cursor_shape_at_draw(self):
        commits = [dict(id=(2, 9), t=1.001, input=4)]
        draws = [dict(id=(2, 9), t=1.004, row=2, col=40, mode="VISUAL", displayed=1.016)]
        for target in ({"range": [2, 4, 40]}, {"lines": [0, 1]}, {"inserted_prefix": "x000 one two"},
                       {"cursor": [2, 40], "selection": [], "row_text": True}, {"beam": True}):
            with self.subTest(target=target):
                seq = None if "range" in target else 4
                result = comparison.link(1, seq, target, commits, draws, False)
                self.assertEqual(result["chosen_fields"]["cursor"], [2, 40])
                self.assertEqual(result["commit_draw"], 3)
                self.assertNotIn("input_draw", result)
                self.assertNotIn("input_feedback", result)
                self.assertNotIn("matching_frame", result)

    def test_translucent_drawer_is_neither_opaque_nor_dismissed(self):
        closed = np.full((6, 6, 3), [48, 52, 70])
        faded = np.full_like(closed, [81, 87, 109])
        opened = np.full_like(closed, [198, 208, 245])
        self.assertEqual(comparison.drawer_pixels(faded, closed, True), "unsettled")
        self.assertEqual(comparison.drawer_pixels(faded, closed, False), "unsettled")
        self.assertEqual(comparison.drawer_pixels(opened, closed, True), "verified")
        self.assertEqual(comparison.drawer_pixels(closed, closed, False), "verified")

    def test_mapped_without_final_pixels_cannot_verify_opening(self):
        plan = [dict(case="open", run=0)]
        events = [dict(kind="input", action=0, step=0, t=1), dict(kind="paint", drawer=True, t=1.35, clock=6)]
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "numbered"
            path.mkdir()
            (path / "events.json").write_text(json.dumps(events))
            rows, period, _ = comparison.records(path, plan, dict(refresh_mHz=60000), True)
            result = comparison.summarize(rows, period)
            self.assertEqual(result["mapped"], {"matched": 1})
            self.assertEqual(result["final"], {"unsupported": 1})

    def test_cadence_uses_dispatch_not_planned_delay_or_press_and_release(self):
        plan = [dict(case="drag", run=1, steps=2, intervalMs=10,
                     **{"from": dict(row=2, col=4), "to": dict(row=2, col=8)})]
        events = [dict(kind="input", action=0, step=i, t=t) for i, t in enumerate((1, 1.005, 1.017, 1.035))]
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "numbered"
            path.mkdir()
            (path / "events.json").write_text(json.dumps(events))
            rows, period, _ = comparison.records(path, plan, dict(refresh_mHz=60000), True)
            self.assertEqual(comparison.summarize(rows, period)["dispatch_interval"]["ms"]["median"], 12)

    def test_skipped_commit_counts_as_coalesced_not_stale_or_visible(self):
        commits = [dict(id=(2, 9), t=1.001, input=4), dict(id=(2, 10), t=1.002, input=5)]
        draws = [dict(id=(2, 10), t=1.004, row=2, col=0, displayed=1.016)]
        sample = comparison.link(1, 4, {"cursor": [1, 0]}, commits, draws, False)
        self.assertTrue(sample["coalesced"])
        self.assertFalse(sample["stale"])
        self.assertNotIn("input_feedback", sample)

    def test_scroll_preview_is_not_the_commit_or_a_key_echo(self):
        draws = [dict(id=(3, 1), t=1.001, state=dict(top=0), offset=1.04, paint=1.002),
                 dict(id=(3, 2), t=1.008, state=dict(top=1), offset=.04, paint=1.01)]
        commits = [dict(id=(3, 2), t=1.004, state=dict(top=1), input=77)]
        sample = comparison.link(1, None, {"top": 1}, commits, draws, True)
        self.assertEqual(sample["preview_to_commit"], 3)
        self.assertEqual(sample["commit_draw"], 4)
        self.assertEqual(sample["matching_frame"], (3, 1))

    def test_drag_requires_both_selection_edges_not_just_the_caret(self):
        draw = dict(state=dict(cursor=[2, 40], selection=["Char", 2, 6, 2, 41]))
        self.assertFalse(comparison.gtk_match(draw, {"range": [2, 4, 40]}))


class VisibleResponseTest(unittest.TestCase):
    def test_an_old_selection_returning_after_escape_is_not_fast(self):
        frames = [dict(id=i, time=t, mode="normal" if i else "visual", cursor=[1, 0], row_text=True, selection=selection)
                  for i, (t, selection) in enumerate([(0.99, [[0, 0, 8, 9]]), (1.02, []), (1.04, [[0, 0, 8, 9]])])]
        records = list(response.sample_action(1, dict(case="escape", run=1), {0: dict(sent=1)}, frames, 16, lambda *_: {}))
        self.assertEqual(records[0]["status"], "regressed")
        self.assertEqual(response.summarize(records, [])["upper_ms"], {"n": 0})

    def test_modeline_lead_has_a_negative_sign_and_does_not_close_the_editor_interval(self):
        frames = [dict(id=i, time=t, mode="normal" if i else "visual", cursor=[1, 0], row_text=True,
                       selection=[] if i >= 2 else [[0, 0, 8, 9]])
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
                  dict(kind="draw", generation=1, frame=3, t=1.005, attempt=10, row=1, col=0),
                  dict(kind="draw", generation=1, frame=3, t=1.006, attempt=11, row=1, col=0),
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

    def test_return_to_a_superseded_row_is_not_fast_monotone_movement(self):
        events = {i: dict(sent=1 + .005 * i) for i in range(3)}
        action = dict(case="held", run=1, repeat=2)
        frames = [dict(id=i, time=.99 + .025 * i, cursor=[row, 0]) for i, row in enumerate([0, 2, 1, 3, 3, 3])]
        records = list(response.sample_action(1, action, events, frames, 16, lambda *_: {}))
        group = response.interaction(action, records, frames, events, 16)
        self.assertEqual([r["status"] for r in records], ["superseded", "regressed", "matched"])
        self.assertEqual(records[1]["visible"]["regression_sample"], 2)
        self.assertEqual(group["status"], "regressed")
        self.assertEqual(response.summarize(records, [group])["upper_ms"], {"n": 0})

    def test_a_return_to_the_start_invalidates_a_gesture_even_if_its_last_position_settles(self):
        held = dict(case="held", run=1, repeat=1)
        scroll = dict(case="scroll", run=1, lines=2)
        drag = {"case": "drag", "run": 1, "from": {"row": 2, "col": 4}, "to": {"col": 8}, "steps": 2}
        for action in (held, scroll, drag):
            with self.subTest(case=action["case"]):
                frames = []
                for i, pos in enumerate([0, 1, 0, 2, 2, 2]):
                    col = 4 + 2 * pos
                    cursor = [2, col] if action is drag else [pos, 0]
                    selection = [[2, 4, col - 1, 2 * pos]] if pos else []
                    frames.append(dict(id=i, time=.99 + i * .025, top=pos, cursor=cursor, selection=selection))
                events = {step: dict(sent=1 + step * .005) for step in range(3)}
                records = list(response.sample_action(1, action, events, frames, 16, lambda *_: {}))
                group = response.interaction(action, records, frames, events, 16)
                self.assertEqual([r["status"] for r in records], ["regressed", "matched"])
                self.assertEqual(records[0]["visible"]["regression_sample"], 2)
                self.assertEqual(group["status"], "regressed")
                self.assertEqual(response.summarize(records, [group])["upper_ms"], {"n": 0})

    def test_stationary_start_idle_and_unreadable_samples_do_not_prove_a_reversal(self):
        events = {1: dict(sent=1), 2: dict(sent=1.01)}
        action = dict(case="scroll", run=1, lines=2)
        frames = [dict(id=i, time=.99 + i * .016, top=top, idle=i == 3)
                  for i, top in enumerate([0, 0, 1, 0, None, 2, 2, 2])]
        records = list(response.sample_action(1, action, events, frames, 16, lambda *_: {}))
        self.assertEqual([r["status"] for r in records], ["matched", "matched"])
        self.assertEqual(records[0]["visible"]["missing_samples"], [4])

    def test_a_later_gap_does_not_reopen_a_skipped_scroll_step(self):
        events = {1: dict(sent=1), 2: dict(sent=1.01)}
        frames = [dict(id=i, time=.99 + .025 * i, top=row) for i, row in enumerate([0, 2, None, 2, 2, 2])]
        action = dict(case="scroll", run=1, lines=2)
        records = list(response.sample_action(1, action, events, frames, 16, lambda *_: {}))
        self.assertEqual([r["status"] for r in records], ["superseded", "matched"])
        self.assertNotIn("missing_samples", records[0]["visible"])
        self.assertEqual(records[1]["visible"]["missing_samples"], [2])

    def test_an_echo_with_the_old_caret_does_not_close_the_drawable_interval(self):
        key = dict(sent=1, input=4, enqueue=1.001)
        commits = {(2, 3): dict(begin=1.002, apply=1.003, input=4)}
        old = dict(t=1.004, displayed=1.020, generation=2, frame=3, row=0, col=0, attempt=1)
        result = response.link_stages(key, {"cursor": [1, 0]}, commits, [old], 2, 20)
        self.assertEqual(result["frame"], 3)
        self.assertNotIn("input_to_drawable_ms", result)
        new = dict(old, t=1.012, displayed=1.036, row=1, attempt=2)
        result = response.link_stages(key, {"cursor": [1, 0]}, commits, [old, new], 2, 20)
        self.assertEqual(result["input_to_drawable_ms"], 36)

    def test_drawer_link_needs_a_transition_and_only_the_right_echo_proves_dispatch(self):
        key = dict(sent=1, input=4, enqueue=1.001)
        commits = {(2, i): dict(begin=t - .001, apply=t, input=3, drawer=shown)
                   for i, (t, shown) in enumerate([(.99, True), (1.01, True), (1.02, False), (1.03, True)])}
        result = response.link_stages(key, {"drawer": True}, commits, [], 2, 20)
        self.assertEqual((result["link"], result["frame"]), ("state only", 3))
        self.assertNotIn("beam_transport_and_decode_ms", result)
        commits[2, 3]["input"] = 4
        result = response.link_stages(key, {"drawer": True}, commits, [], 2, 20)
        self.assertEqual(result["link"], "input sequence")
        self.assertEqual(result["beam_transport_and_decode_ms"], 28)

    def test_first_legible_scroll_row_can_precede_the_end_of_the_motion(self):
        before = dict(id=0, time=.99, top=0)
        frames = [dict(id=i, time=1 + .016 * i, top=1, same_as_previous=i >= 3) for i in range(1, 5)]
        result = response.observe(1, before, frames, lambda f: f["top"] == 1, 16)
        self.assertEqual((result["upper_ms"], result["settled_ms"]), (16, 32))

    def test_reappearing_selection_excludes_an_early_match_even_when_escape_recovers(self):
        frames = [dict(id=i, time=.99 + .016 * i, selection=[[0, 0, 8, 9]] if i in (0, 2) else [],
                       mode="normal" if i else "visual", cursor=[1, 0], row_text=True) for i in range(6)]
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

    def test_six_matching_rows_cannot_hide_one_wrong_scroll_label(self):
        for row in range(1, 17):
            y = 35 + row * 20
            self.window[y + 6:y + 13, 10 + row:22 + row] = 250
        probe = response.Pixels(self.window, self.geometry)
        self.assertEqual(probe.rank(self.window), 0)
        self.window[115:135] = self.window[135:155]
        self.assertIsNone(probe.rank(self.window))

    def test_escape_requires_the_expected_caret_and_row_text_not_an_empty_editor(self):
        self.window[60:69, 98:150] = 235
        probe = response.Pixels(self.window, self.geometry)
        target = next(response.requests({"case": "escape"}))[1]
        self.window[:640] = 48
        self.assertFalse(response.matches(probe.read(self.window, "escape", None), target))
        self.window[55:75, 80:88] = [0, 115, 250]
        self.assertFalse(response.matches(probe.read(self.window, "escape", None), target))
        self.window[60:69, 98:150] = 235
        self.assertTrue(response.matches(probe.read(self.window, "escape", None), target))

    def test_idle_corroborates_only_the_prior_complete_image_and_a_gap_breaks_the_tail(self):
        previous = self.window.copy()
        self.line[:, 1:] = [98, 104, 128]
        events = [dict(kind="pixels", t=1 + i * .02, time=0 if status == -1 else .99 + i * .02,
                       status=status, width=960 if status == 0 else 0, idle=status == 1)
                  for i, status in enumerate([0, 1, 0, 1, 1, -1, 1])]
        captures = response.capture_timeline(events)
        frames = list(response.observations([previous, self.window], captures, self.probe, "visual"))
        def score(end):
            return response.observe(1, frames[0], frames[1:end], lambda f: response.matches(f, {"lines": [0]}), 20)
        visible = score(5)
        self.assertEqual((visible["status"], visible["sample"], visible["image"]), ("matched", 2, 1))
        self.assertEqual(visible["settled_sample"], 2)
        clipped = score(7)
        self.assertEqual((clipped["status"], clipped["missing_samples"]), ("missing", [5, 6]))
        self.assertNotIn("settled_ms", clipped)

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


class StreamingObserverTest(unittest.TestCase):
    """Exercise identical synthetic frame sequences through raw window.bgra and live AF_UNIX streaming."""

    def _base_window(self):
        image = np.full((680, 960, 3), 48, dtype=np.uint8)
        line = image[35:55, 80:904].reshape(20, 103, 8, 3)
        line[:] = [65, 69, 89]
        line[:, 0] = [0, 115, 250]
        line[4:17, (1, 2, 4, 6, 8, 10, 12), :4] = 230
        line[4:17, (5, 9, 13), 4:] = 230
        line[4:17, 30, 2:6] = 230
        for row in range(1, 17):
            y = 35 + row * 20
            image[y + 6:y + 13, 10 + row:22 + row] = 250
            image[y + 6:y + 13, 88 + (row % 6):96 + (row % 6)] = 250
        image[60:69, 98:150] = 235
        response.Pixels.pill(image)[:] = [140, 170, 238]
        return image

    def _geometry(self):
        return dict(origin=[80, 35], cell=[8, 20], width=960, height=680, cols=106, rows=30,
                    scale=2, foreground=True, totalLines=200, visualRows=200, hostMinusCASeconds=[0, 0])

    def _with_cursor(self, base, row, col=0, *, selection=False, mode="normal"):
        img = base.copy()
        img[35:55, 80:904] = 48
        y = 35 + row * 20
        img[y:y + 20, 80:904] = [65, 69, 89]
        if selection:
            img[35:55, 80:904] = [98, 104, 128]
            img[55:75, 88:904] = [98, 104, 128]
        x = 80 + col * 8
        img[y:y + 20, x:x + 8] = [0, 115, 250]
        if row == 1:
            img[60:69, 98:150] = 235
        pill = response.Pixels.pill(img)
        if mode == "visual":
            pill[:] = [140, 170, 238]
            pill[0:2, :] = [48, 52, 70]
        elif mode == "normal":
            pill[:] = response.Pixels.pill(base)
        return img

    def _scrolled(self, base, rows_down):
        img = base.copy()
        shift = rows_down * 20
        img[55:55 + 15 * 20 - shift, 10:110] = base[55 + shift:55 + 15 * 20, 10:110]
        return img

    def _to_bgra(self, rgb):
        bgra = np.empty((rgb.shape[0], rgb.shape[1], 4), dtype=np.uint8)
        bgra[:, :, :3] = rgb[:, :, ::-1]
        bgra[:, :, 3] = 255
        return np.ascontiguousarray(bgra).tobytes()

    def _run_both_paths(self, plan, timeline_entries, *, delay_ms=0.0):
        """Run the same events + BGRA frames through raw window.bgra and live PixelStreamServer."""
        geom = self._geometry()
        events = []
        raw_chunks = []
        stream_records = []
        sample_index = 0
        # Populate display refreshes every 16 ms across the whole run.
        for tick in range(120):
            t = 0.8 + tick * 0.016
            events.append(dict(t=t, event=dict(refresh=dict(timestamp=t))))
        for entry in timeline_entries:
            if entry["kind"] == "input":
                events.append(dict(t=entry["t"], event=dict(input=dict(action=entry["action"], step=entry["step"]))))
                events.append(dict(t=entry["t"] + 0.001, event=dict(dispatched=dict(action=entry["action"], step=entry["step"]))))
                stream_records.append(("input", entry["action"], entry["step"], entry["t"]))
            else:
                rgb = entry.get("rgb")
                idle = entry.get("idle", False)
                status = entry.get("status", 0 if rgb is not None else (1 if idle else -1))
                display_time = entry["time"]
                callback_time = entry.get("callback", display_time + 0.0005 if display_time else entry["t"])
                if rgb is not None:
                    w, h, stride = geom["width"], geom["height"], geom["width"] * 4
                    payload = self._to_bgra(rgb)
                    raw_chunks.append(payload)
                else:
                    w = h = stride = 0
                    payload = b""
                events.append(dict(t=callback_time, event=dict(pixels=dict(
                    status=status, time=display_time, width=w, height=h, stride=stride, idle=idle))))
                stream_records.append(("sample", status, w, h, stride, 1 if idle else 0, len(payload),
                                       sample_index, display_time, callback_time, payload))
                sample_index += 1
        events.sort(key=lambda item: item["t"])
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            raw_dir = root / "raw" / "numbered"
            stream_dir = root / "stream" / "numbered"
            raw_dir.mkdir(parents=True)
            stream_dir.mkdir(parents=True)
            for folder in (raw_dir, stream_dir):
                (folder / "window.json").write_text(json.dumps(geom))
                (folder / "plan.json").write_text(json.dumps(plan))
                (folder / "events.json").write_text(json.dumps(events))
            raw_bytes = b"".join(raw_chunks)
            (raw_dir / "window.bgra").write_bytes(raw_bytes)
            (raw_dir / "capture.json").write_text(json.dumps(dict(
                mode="raw", rawRecording=True, continuous=False,
                bufferBudgetBytes=response.DEFAULT_HANDOFF_BUDGET_BYTES,
                peakBufferedBytes=len(raw_chunks[0]) if raw_chunks else 0,
                acceptedSamples=sample_index, acceptedImages=len(raw_chunks),
                bytesStreamed=0, rawBytesWritten=len(raw_bytes),
                processLogicalWritesDelta=len(raw_bytes), processDiskIoBytesWrittenDelta=len(raw_bytes),
                overflowSample=None,
            )))
            server = response.PixelStreamServer(
                stream_dir,
                lambda window, ring: response.VisibleResponseObserver(window, plan, wrapped=False, ring=ring),
                diagnostic_budget_bytes=len(raw_chunks[0]) * 4 if raw_chunks else response.DEFAULT_DIAGNOSTIC_BUDGET_BYTES,
                delay_ms=delay_ms,
            )
            client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            client.connect(str(server.socket_path))
            sent_bytes = 0
            try:
                for rec in stream_records:
                    if rec[0] == "input":
                        _, action_i, step_i, sent_t = rec
                        hdr = response.STREAM_HEADER.pack(1, action_i, step_i, 0, 0, 0, 0, 0, sent_t, 0.0)
                        client.sendall(hdr)
                        sent_bytes += len(hdr)
                    else:
                        _, status, w, h, stride, flags, plen, sidx, dtime, ctime, payload = rec
                        hdr = response.STREAM_HEADER.pack(0, status, w, h, stride, flags, plen, sidx, dtime, ctime)
                        client.sendall(hdr)
                        if payload:
                            client.sendall(payload)
                        sent_bytes += len(hdr) + len(payload)
            finally:
                client.close()
            (stream_dir / "capture.json").write_text(json.dumps(dict(
                mode="stream", rawRecording=False, continuous=False,
                bufferBudgetBytes=response.DEFAULT_HANDOFF_BUDGET_BYTES,
                peakBufferedBytes=len(raw_chunks[0]) if raw_chunks else 0,
                acceptedSamples=sample_index, acceptedImages=len(raw_chunks),
                bytesStreamed=sent_bytes, rawBytesWritten=0,
                processLogicalWritesDelta=0, processDiskIoBytesWrittenDelta=0,
                overflowSample=None,
            )))
            server.finish()
            raw_summary = response.reduce_run(raw_dir)
            stream_summary = response.reduce_run(stream_dir)
            raw_samples = [json.loads(line) for line in (raw_dir / "samples.jsonl").read_text().splitlines()]
            stream_samples = [json.loads(line) for line in (stream_dir / "samples.jsonl").read_text().splitlines()]
            raw_actions = [json.loads(line) for line in (raw_dir / "actions.jsonl").read_text().splitlines()]
            stream_actions = [json.loads(line) for line in (stream_dir / "actions.jsonl").read_text().splitlines()]
            diag_dir = stream_dir / "diagnostics"
            diag_manifest = json.loads((diag_dir / "manifest.json").read_text()) if (diag_dir / "manifest.json").exists() else None
            diag_mode = stat.S_IMODE(diag_dir.stat().st_mode) if diag_dir.exists() else None
            diag_bgra_mode = stat.S_IMODE((diag_dir / "frames.bgra").stat().st_mode) if (diag_dir / "frames.bgra").exists() else None
            return dict(
                raw_summary=raw_summary, stream_summary=stream_summary,
                raw_samples=raw_samples, stream_samples=stream_samples,
                raw_actions=raw_actions, stream_actions=stream_actions,
                stream_has_raw=(stream_dir / "window.bgra").exists(),
                raw_has_raw=(raw_dir / "window.bgra").exists(),
                diag_manifest=diag_manifest, diag_mode=diag_mode, diag_bgra_mode=diag_bgra_mode,
            )

    def test_stream_and_raw_agree_on_idle_missing_reversal_and_drain(self):
        base = self._base_window()
        row1 = self._with_cursor(base, 1)
        vis = self._with_cursor(base, 1, selection=True, mode="visual")
        esc_ok = self._with_cursor(base, 1, selection=False, mode="normal")
        scroll1 = self._scrolled(base, 1)
        plan = [
            dict(action="key", case="isolated", keys="j", run=0, row=1, col=0),
            dict(action="key", case="escape", keys="<Esc>", run=0),
            dict(action="scroll", case="scroll", run=0, lines=1, intervalMs=16),
        ]
        entries = [
            dict(kind="sample", time=0.98, rgb=base),
            dict(kind="input", action=0, step=0, t=1.00),
            dict(kind="sample", time=1.016, rgb=row1),
            dict(kind="sample", time=1.032, idle=True),
            dict(kind="sample", time=1.048, idle=True),
            # Setup visual state before escape, then trigger a visible reversal on escape.
            dict(kind="sample", time=1.080, rgb=vis),
            dict(kind="input", action=1, step=0, t=1.10),
            dict(kind="sample", time=1.116, rgb=esc_ok),
            dict(kind="sample", time=1.132, rgb=vis),      # Visible reversal back to old selection!
            dict(kind="sample", time=1.148, rgb=esc_ok),
            dict(kind="sample", time=1.164, idle=True),
            dict(kind="sample", time=1.180, idle=True),
            # Scroll with a missing untimestamped sample before settling at row 1.
            dict(kind="sample", time=1.200, rgb=base),
            dict(kind="input", action=2, step=0, t=1.22),
            dict(kind="input", action=2, step=1, t=1.236),
            dict(kind="sample", time=1.252, rgb=scroll1),
            dict(kind="sample", time=0.0, t=1.260, status=-1),  # Missing sample breaks continuity.
            dict(kind="sample", time=1.268, rgb=scroll1),
            dict(kind="sample", time=1.284, idle=True),
            dict(kind="sample", time=1.300, idle=True),
        ]
        out = self._run_both_paths(plan, entries, delay_ms=1.0)
        self.assertEqual(out["stream_samples"], out["raw_samples"])
        self.assertEqual(out["stream_actions"], out["raw_actions"])
        self.assertEqual(out["stream_summary"]["cold"], out["raw_summary"]["cold"])
        self.assertEqual([a["status"] for a in out["stream_actions"]], ["matched", "regressed", "matched"])
        self.assertEqual(out["stream_samples"][2]["visible"]["missing_samples"], [12])
        self.assertFalse(out["stream_has_raw"])
        self.assertTrue(out["raw_has_raw"])
        self.assertEqual(out["stream_summary"]["evidence"]["mode"], "stream")
        self.assertFalse(out["stream_summary"]["evidence"]["raw_recording"])
        self.assertEqual(out["raw_summary"]["evidence"]["mode"], "raw")
        self.assertTrue(out["raw_summary"]["evidence"]["raw_recording"])
        # Reversal latched a bounded, private diagnostic window with timestamps and sample indices.
        self.assertIsNotNone(out["diag_manifest"])
        self.assertEqual(out["diag_mode"], 0o700)
        self.assertEqual(out["diag_bgra_mode"], 0o600)
        self.assertLessEqual(out["diag_manifest"]["retained_bytes"], out["diag_manifest"]["budget_bytes"])
        self.assertIn("escape", out["diag_manifest"]["reason"])
        self.assertTrue(all("id" in s and "time" in s for s in out["diag_manifest"]["samples"]))

    def test_passing_stream_writes_zero_raw_or_diagnostic_frames(self):
        base = self._base_window()
        row1 = self._with_cursor(base, 1)
        plan = [dict(action="key", case="isolated", keys="j", run=0, row=1, col=0)]
        entries = [
            dict(kind="sample", time=0.98, rgb=base),
            dict(kind="input", action=0, step=0, t=1.00),
            dict(kind="sample", time=1.016, rgb=row1),
            dict(kind="sample", time=1.032, idle=True),
            dict(kind="sample", time=1.048, idle=True),
        ]
        out = self._run_both_paths(plan, entries)
        self.assertEqual(out["stream_samples"], out["raw_samples"])
        self.assertEqual(out["stream_actions"][0]["status"], "matched")
        self.assertFalse(out["stream_has_raw"])
        self.assertIsNone(out["diag_manifest"])
        self.assertEqual(out["stream_summary"]["evidence"]["raw_bytes_written"], 0)
        self.assertIsNone(out["stream_summary"]["evidence"]["diagnostic_frames"])

    def test_diagnostic_ring_enforces_fixed_memory_budget_and_latches_early_failure(self):
        ring = response.DiagnosticRing(budget_bytes=300)
        for i in range(25):
            ring.push(dict(id=i, image=i, time=1.0 + i * 0.016, callback=1.0 + i * 0.016,
                           status=0, width=10, height=2, stride=40, idle=False, missing=False),
                      bytes([i]) * 100)
            self.assertLessEqual(ring.buffered_bytes, 300)
            self.assertLessEqual(ring.peak_bytes, 300)
            if i == 7:
                ring.latch("action 2 (escape): regressed")
        with tempfile.TemporaryDirectory() as tmp:
            meta = ring.save(Path(tmp) / "diagnostics")
            self.assertEqual(meta["sample_indices"], [5, 6, 7])
            self.assertEqual(meta["retained_bytes"], 300)
            self.assertEqual(meta["reason"], "action 2 (escape): regressed")

    def test_forced_overflow_or_truncated_stream_invalidates_run_and_retains_diagnostics(self):
        base = self._base_window()
        bgra = self._to_bgra(base)
        geom = self._geometry()
        plan = [dict(action="key", case="isolated", keys="j", run=0, row=1, col=0)]
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "numbered"
            out.mkdir()
            (out / "window.json").write_text(json.dumps(geom))
            (out / "plan.json").write_text(json.dumps(plan))
            server = response.PixelStreamServer(
                out,
                lambda window, ring: response.VisibleResponseObserver(window, plan, wrapped=False, ring=ring),
                diagnostic_budget_bytes=len(bgra) * 2,
            )
            client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            client.connect(str(server.socket_path))
            # Send 1 complete frame, then simulate producer overflow truncating sample 1 mid-payload.
            client.sendall(response.STREAM_HEADER.pack(0, 0, 960, 680, 960 * 4, 0, len(bgra), 0, 0.98, 0.981))
            client.sendall(bgra)
            client.sendall(response.STREAM_HEADER.pack(0, 0, 960, 680, 960 * 4, 0, len(bgra), 1, 1.016, 1.017))
            client.sendall(bgra[:128])
            client.close()
            (out / "capture.json").write_text(json.dumps(dict(
                mode="stream", rawRecording=False, continuous=False,
                bufferBudgetBytes=len(bgra), peakBufferedBytes=len(bgra),
                acceptedSamples=1, acceptedImages=1, bytesStreamed=len(bgra),
                rawBytesWritten=0, overflowSample=1,
            )))
            diag = server.finish(failure_reason="Pixel buffer overflow at sample 1")
            self.assertIsNotNone(server.error)
            self.assertIsNotNone(diag)
            self.assertEqual(diag["sample_indices"], [0])
            self.assertFalse((out / "window.bgra").exists())
            self.assertFalse((out / "observations.jsonl").exists())
            with self.assertRaisesRegex(ValueError, "Missing pixel observations"):
                (out / "events.json").write_text(json.dumps([]))
                response.reduce_run(out)

    def _with_drawer(self, base, opened):
        img = base.copy()
        if opened:
            response.Pixels.tray(img)[:12, :12] = [198, 208, 245]
        return img

    def _with_insert_mode(self, base):
        img = base.copy()
        img[35:55, 80:88] = [65, 69, 89]
        img[35 + 2:35 + 18, 80 - 1:80 + 2] = [0, 115, 250]
        response.Pixels.pill(img)[:] = [166, 209, 137]
        return img

    def _with_inserted_x(self, base):
        img = self._with_insert_mode(base)
        line = img[35:55, 80:904].reshape(20, 103, 8, 3)
        line[:, 0] = base[35:55, 80 + 30 * 8:80 + 31 * 8]
        line[:, 2:16] = base[35:55, 80 + 8:80 + 15 * 8].reshape(20, 14, 8, 3)
        return img

    def _with_drag(self, base, row, left, right):
        img = base.copy()
        img[35:55, 80:904] = 48
        y = 35 + row * 20
        img[y:y + 20, 80:904] = [65, 69, 89]
        img[y:y + 20, 80 + left * 8:80 + right * 8] = [98, 104, 128]
        img[y:y + 20, 80 + right * 8:80 + (right + 1) * 8] = [0, 115, 250]
        pill = response.Pixels.pill(img)
        pill[:] = [140, 170, 238]
        pill[0:2, :] = [48, 52, 70]
        return img

    def test_stream_and_raw_agree_across_all_cases_superseded_unsettled_and_untimestamped_gaps(self):
        base = self._base_window()
        row1 = self._with_cursor(base, 1)
        row2 = self._with_cursor(base, 2)
        ins_mode = self._with_insert_mode(base)
        inserted = self._with_inserted_x(base)
        drag2 = self._with_drag(base, 2, 4, 8)
        tray_open = self._with_drawer(base, True)
        scroll1 = self._scrolled(base, 1)
        plan = [
            dict(action="key", case="held", keys="j", run=0, repeat=1, col=0),
            dict(action="key", case="reset", keys="gg0", run=0),
            dict(action="key", case="insert_mode", keys="i", run=0),
            dict(action="key", case="insert", keys="x", run=0),
            dict(action="key", case="normal_mode", keys="<Esc>", run=0),
            {"action": "drag", "case": "drag", "run": 0, "from": {"row": 2, "col": 4},
             "to": {"row": 2, "col": 8}, "steps": 2, "intervalMs": 10},
            dict(action="key", case="reset", keys="<Esc>gg0", run=0),
            dict(action="key", case="open", keys="<Space>", run=0, delay=300),
            dict(action="key", case="dismiss", keys="<Esc>", run=0),
            dict(action="scroll", case="scroll", run=0, lines=1, intervalMs=16),
            dict(action="key", case="isolated", keys="j", run=0, row=1, col=0),
            dict(action="key", case="isolated", keys="k", run=0, row=0, col=0),
        ]
        entries = [
            # Untimestamped gap with callback >= t0 arriving BEFORE a pre-t0 complete sample (Blocker #3).
            dict(kind="sample", time=0.95, rgb=base),
            dict(kind="input", action=0, step=0, t=1.00),
            dict(kind="sample", time=0.0, t=1.001, callback=1.001, status=-1),
            dict(kind="sample", time=0.99, callback=1.002, rgb=base),
            # Held j (repeat=1): skip row1 straight to row2 -> step 0 superseded, step 1 matched.
            dict(kind="input", action=0, step=1, t=1.01),
            dict(kind="sample", time=1.016, rgb=row2),
            dict(kind="sample", time=1.032, idle=True),
            dict(kind="sample", time=1.048, idle=True),
            # Reset to base before insert_mode -> insert -> normal_mode.
            dict(kind="input", action=1, step=0, t=1.07),
            dict(kind="sample", time=1.080, rgb=base),
            dict(kind="input", action=2, step=0, t=1.10),
            dict(kind="sample", time=1.116, rgb=ins_mode),
            dict(kind="sample", time=1.132, idle=True),
            dict(kind="sample", time=1.148, idle=True),
            dict(kind="input", action=3, step=0, t=1.20),
            dict(kind="sample", time=1.216, rgb=inserted),
            dict(kind="sample", time=1.232, idle=True),
            dict(kind="sample", time=1.248, idle=True),
            dict(kind="input", action=4, step=0, t=1.30),
            dict(kind="sample", time=1.316, rgb=base),
            dict(kind="sample", time=1.332, idle=True),
            dict(kind="sample", time=1.348, idle=True),
            # Drag (steps=2): skip col 6 straight to col 8 -> step 1 superseded, step 2 matched.
            dict(kind="input", action=5, step=0, t=1.40),
            dict(kind="input", action=5, step=1, t=1.41),
            dict(kind="input", action=5, step=2, t=1.42),
            dict(kind="sample", time=1.432, rgb=drag2),
            dict(kind="sample", time=1.448, idle=True),
            dict(kind="sample", time=1.464, idle=True),
            # Reset then Open -> Dismiss drawer.
            dict(kind="input", action=6, step=0, t=1.48),
            dict(kind="sample", time=1.490, rgb=base),
            dict(kind="input", action=7, step=0, t=1.50),
            dict(kind="sample", time=1.820, rgb=tray_open),
            dict(kind="sample", time=1.836, idle=True),
            dict(kind="sample", time=1.852, idle=True),
            dict(kind="input", action=8, step=0, t=1.90),
            dict(kind="sample", time=1.916, rgb=base),
            dict(kind="sample", time=1.932, idle=True),
            dict(kind="sample", time=1.948, idle=True),
            # Scroll with unsettled tail (only 2 matching frames) AND delayed frame after action+2 input.
            dict(kind="input", action=9, step=0, t=2.00),
            dict(kind="input", action=9, step=1, t=2.016),
            dict(kind="input", action=10, step=0, t=2.10),
            dict(kind="input", action=11, step=0, t=2.20),
            dict(kind="sample", time=2.032, rgb=scroll1),
            dict(kind="sample", time=2.048, rgb=scroll1),
            dict(kind="sample", time=2.116, rgb=row1),
            dict(kind="sample", time=2.132, idle=True),
            dict(kind="sample", time=2.148, idle=True),
            dict(kind="sample", time=2.216, rgb=base),
            dict(kind="sample", time=2.232, idle=True),
            dict(kind="sample", time=2.248, idle=True),
        ]
        out = self._run_both_paths(plan, entries)
        self.assertEqual(out["stream_samples"], out["raw_samples"])
        self.assertEqual(out["stream_actions"], out["raw_actions"])
        self.assertEqual(out["stream_summary"]["cold"], out["raw_summary"]["cold"])
        statuses = {a["case"]: a["status"] for a in out["stream_actions"]}
        self.assertEqual(statuses["held"], "matched")
        self.assertEqual(statuses["insert_mode"], "matched")
        self.assertEqual(statuses["insert"], "matched")
        self.assertEqual(statuses["normal_mode"], "matched")
        self.assertEqual(statuses["drag"], "matched")
        self.assertEqual(statuses["open"], "matched")
        self.assertEqual(statuses["dismiss"], "matched")
        self.assertEqual(statuses["scroll"], "unsettled")
        self.assertEqual(out["stream_samples"][0]["status"], "superseded")
        self.assertEqual(out["stream_samples"][5]["status"], "superseded")

    def test_verify_observations_rejects_missing_or_reordered_stream_samples(self):
        events = [
            dict(kind="pixels", t=1.0, time=0.99, status=0, width=960, idle=False),
            dict(kind="pixels", t=1.02, time=1.01, status=0, width=960, idle=False),
        ]
        captures = response.capture_timeline(events)
        with self.assertRaisesRegex(ValueError, "count mismatch"):
            response.verify_observations([captures[0]], captures)
        with self.assertRaisesRegex(ValueError, "timeline mismatch"):
            response.verify_observations([captures[1], captures[0]], captures)

    def test_finalization_error_persists_buffered_diagnostic_frames_before_raising(self):
        base = self._base_window()
        bgra = self._to_bgra(base)
        geom = self._geometry()
        plan = [dict(action="key", case="isolated", keys="j", run=0, row=1, col=0)]
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "numbered"
            out.mkdir()
            (out / "window.json").write_text(json.dumps(geom))
            (out / "plan.json").write_text(json.dumps(plan))
            (out / "capture.json").write_text(json.dumps(dict(
                mode="stream", rawRecording=False, continuous=False,
                bufferBudgetBytes=response.DEFAULT_HANDOFF_BUDGET_BYTES,
                peakBufferedBytes=len(bgra), acceptedSamples=1, acceptedImages=1,
                bytesStreamed=len(bgra), rawBytesWritten=0,
            )))
            server = response.PixelStreamServer(
                out,
                lambda window, ring: response.VisibleResponseObserver(window, plan, wrapped=False, ring=ring),
                diagnostic_budget_bytes=len(bgra) * 2,
            )
            client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            client.connect(str(server.socket_path))
            # Send one complete frame without any input marker so observer.finish() fails at finalization.
            client.sendall(response.STREAM_HEADER.pack(0, 0, 960, 680, 960 * 4, 0, len(bgra), 0, 0.98, 0.981))
            client.sendall(bgra)
            client.close()
            with self.assertRaisesRegex(ValueError, "No usable window sample"):
                server.finish()
            manifest = json.loads((out / "diagnostics" / "manifest.json").read_text())
            self.assertEqual([s["id"] for s in manifest["samples"]], [0])
            self.assertEqual(manifest["retained_bytes"], len(bgra))
            self.assertIn("Finalization error", manifest["reason"])
            cap = json.loads((out / "capture.json").read_text())
            self.assertTrue(cap["diagnosticFrames"]["retained"])
            self.assertEqual(cap["diagnosticFrames"]["sample_indices"], [0])


class BuildReceiptTest(unittest.TestCase):
    def test_a_changed_embedded_framework_invalidates_reuse_with_the_same_launcher(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            app = root / "MacOS/Minga"
            framework = root / "Frameworks/MingaCore.framework/MingaCore"
            receipt = root / "build.json"
            app.parent.mkdir()
            framework.parent.mkdir(parents=True)
            app.write_bytes(b"launcher")
            framework.write_bytes(b"renderer")
            receipt.write_text(json.dumps(dict(commit="original", sha256=runner.binary_hashes(app))))
            self.assertEqual(runner.verified_build(app, receipt)["commit"], "original")
            framework.write_bytes(b"other renderer")
            with self.assertRaisesRegex(ValueError, "binaries changed"):
                runner.verified_build(app, receipt)


if __name__ == "__main__":
    unittest.main()
