"""Offline checks for bench/visible_response.py. No macOS window or live input required."""

import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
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
