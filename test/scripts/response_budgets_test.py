"""Controlled window samples. No live display, private captures or timing gate."""

from copy import deepcopy
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "bench"))
import response_budgets as budgets
import response_pairs
import visible_response as replay
import visible_response_report as probe


PERIOD = 16


def batch():
    # One action is one observation, regardless of how many individual positions were sampled.
    runs, work = {}, {}
    for name in response_pairs.schedule(3):
        cells = runs[name] = {}
        work[name] = {"numbered": dict(draws=300, trace_seconds=5, draws_per_second=60, stale_draws=0,
                                       peak_outstanding_gpu=2, outstanding_gpu_at_end=0, failed_gpu=0, missing_captures=0)}
        for action in replay.plan(False, False):
            case = action["case"]
            if case == "reset":
                continue
            phase = "warm" if action["run"] else "cold"
            endpoints = ["drawer" if case in ("open", "dismiss") else "editor"]
            if case in probe.MODES or case == "drag":
                endpoints.append("modeline")
            for endpoint in endpoints:
                rows = cells.setdefault(f"numbered/{phase}/{case}/{endpoint}", [])
                ms = action.get("delay", 0) + 40 + int(name[-1])
                rows.append(dict(action=len(rows), status="matched", ms=ms, missed=2, refreshes=ms / PERIOD))
    build = dict(commit="unchanged")
    return dict(settings=dict(display="fixed", input="AppKit", build="Release"), builds=dict(base=build, head=build), receipts={name: name for name in runs},
                runs=runs, work=work, periods=[PERIOD] * 6, interruptions=[])


def delay(trial, path, n=None):
    for name, cells in trial["runs"].items():
        if name.startswith("head"):
            for obs in cells[path][:n]:
                obs["ms"] += PERIOD
                obs["refreshes"] += 1
                obs["missed"] += 1


class ResponseBudgetTest(unittest.TestCase):
    def setUp(self):
        self.controls = batch()
        self.pairs = deepcopy(self.controls)
        self.pairs["receipts"] = {name: "fresh-" + name for name in self.pairs["runs"]}

    def test_one_refresh_at_any_endpoint_fails_despite_identical_draw_counts(self):
        for surface, case, endpoint in (("typing", "insert", "editor"), ("navigation", "held", "editor"),
                                        ("selection", "escape", "modeline"), ("selection", "drag", "editor"),
                                        ("scrolling", "scroll", "editor"), ("Which-key", "open", "drawer"),
                                        ("Which-key", "dismiss", "drawer")):
            with self.subTest(case=case):
                trial = deepcopy(self.pairs)
                path = f"numbered/warm/{case}/{endpoint}"
                delay(trial, path)
                report = budgets.decide(self.controls, trial)
                self.assertEqual(report["work"], report["control_work"])
                self.assertEqual(report["surfaces"][surface], budgets.REGRESSION)
                self.assertEqual(report["metrics"][path]["p50"]["paired_delta_refreshes"], 1)
                if endpoint == "modeline":
                    self.assertEqual(report["metrics"]["numbered/warm/escape/editor"]["verdict"], budgets.PASS)

    def test_a_real_tail_can_fail_without_moving_the_median(self):
        path = "numbered/warm/isolated/editor"
        delay(self.pairs, path, 6)
        entry = budgets.decide(self.controls, self.pairs)["metrics"][path]
        self.assertEqual(entry["p50"]["verdict"], budgets.PASS)
        self.assertEqual(entry["p95"]["verdict"], budgets.REGRESSION)
        self.assertEqual(entry["verdict"], budgets.REGRESSION)

    def test_skipped_grid_ticks_preserve_tail_resolution_but_irregular_ticks_do_not(self):
        path = "numbered/warm/isolated/editor"
        for missing in (6, 12):
            for ticks, expected in (([.976, 1.008], budgets.REGRESSION), ([.992, 1.024], budgets.REGRESSION),
                                    ([.976, 1.024], budgets.REGRESSION), ([.992, 1.020], budgets.INSUFFICIENT)):
                with self.subTest(ticks=ticks, missing=missing):
                    controls, trial = deepcopy(self.controls), deepcopy(self.pairs)
                    for batch_data in (controls, trial):
                        for cells in batch_data["runs"].values():
                            for obs in cells[path][:missing]:
                                obs["target_bracketed"] = budgets._on_refresh_grid(ticks, 1, .5, PERIOD)
                    before = budgets.decide(controls, trial)["metrics"][path]
                    self.assertEqual(before["p95"]["verdict"], budgets.PASS if expected == budgets.REGRESSION else expected)
                    delay(trial, path, 6)
                    after = budgets.decide(controls, trial)["metrics"][path]
                    self.assertEqual(after["p50"]["verdict"], budgets.PASS)
                    self.assertEqual(after["p95"]["verdict"], expected)

    def test_a_sparse_tail_is_not_a_claim_of_parity(self):
        report = budgets.decide(self.controls, self.pairs)
        self.assertEqual(report["verdict"], budgets.PASS)
        self.assertEqual(report["metrics"]["numbered/warm/open/drawer"]["p95"]["verdict"], budgets.INSUFFICIENT)

    def test_noisy_controls_cannot_buy_a_wider_pass(self):
        path = "numbered/warm/insert/editor"
        delay(self.controls, path)
        report = budgets.decide(self.controls, self.pairs)
        self.assertEqual(report["surfaces"]["typing"], budgets.INSUFFICIENT)
        self.assertIn("overlaps", report["metrics"][path]["p50"]["reason"])

    def test_phase_rotation_preserves_actions_and_balances_first_uses_and_warm_repeats(self):
        for source in (False, True):
            plans = [list(replay.paired_plan(source, pair)) for pair in (1, 2, 3)]
            for ordinary, *paired in zip(replay.plan(source, False), *plans, strict=True):
                if ordinary["case"] != "reset":
                    self.assertEqual(sorted(a["phase"] for a in paired), [1/6, 1/2, 5/6])
                for action in paired:
                    self.assertEqual({k: v for k, v in action.items() if k != "phase"}, ordinary)
            for plan in plans:
                for case in {a["case"] for a in plan} - {"reset"}:
                    phases = [a["phase"] for a in plan if a["case"] == case and a["run"]]
                    self.assertEqual([phases.count(p) for p in (1/6, 1/2, 5/6)], [len(phases) // 3] * 3)

    def test_many_on_time_keys_cannot_hide_a_cold_insert_on_opposite_sides_of_a_refresh_boundary(self):
        path = "numbered/cold/insert/editor"
        for error in (.04, .02):
            with self.subTest(error=error):
                for name, cells in self.pairs["runs"].items():
                    offset = -error if name.startswith("head") else error
                    cells[path][0].update(phase_error_periods=offset, ms=41 - PERIOD * offset)
                report = budgets.decide(self.controls, self.pairs)
                self.assertEqual(report["metrics"][path]["verdict"], budgets.INSUFFICIENT)
                self.assertEqual(report["surfaces"]["navigation"], budgets.PASS)

    def test_off_phase_inputs_keep_their_rank_at_both_extremes_of_a_qualified_tail(self):
        path = "numbered/warm/isolated/editor"
        for name in ("head-1", "head-2"):
            for obs in self.pairs["runs"][name][path][:6]:
                obs["phase_error_periods"] = .2
        entry = budgets.decide(self.controls, self.pairs)["metrics"][path]
        self.assertEqual(entry["p50"]["verdict"], budgets.PASS)
        self.assertEqual(entry["p95"]["verdict"], budgets.INSUFFICIENT)
        self.assertEqual(entry["paired"]["head-1"]["off_phase_actions"], list(range(6)))

    def test_one_unbounded_launch_cannot_overrule_two_decisive_pairs(self):
        path = "numbered/cold/insert/editor"
        for changed, expected in ((0, budgets.PASS), (1, budgets.INSUFFICIENT), (2, budgets.REGRESSION)):
            trial = deepcopy(self.pairs)
            trial["runs"]["head-3"][path][0]["phase_error_periods"] = 1
            for i in range(1, changed + 1):
                trial["runs"][f"head-{i}"][path][0]["ms"] += PERIOD
            report = budgets.decide(self.controls, trial)
            self.assertEqual(report["metrics"][path]["verdict"], expected)
            json.dumps(report, allow_nan=False)

    def test_one_unbounded_control_does_not_hide_a_measured_regression(self):
        path = "numbered/cold/insert/editor"
        self.controls["runs"]["base-1"][path][0]["target_bracketed"] = False
        delay(self.pairs, path)
        self.assertEqual(budgets.decide(self.controls, self.pairs)["verdict"], budgets.REGRESSION)
        self.controls["runs"]["base-2"][path][0]["target_bracketed"] = False
        report = budgets.decide(self.controls, self.pairs)
        self.assertEqual(report["metrics"][path]["verdict"], budgets.INSUFFICIENT)
        json.dumps(report, allow_nan=False)

    def test_a_bounded_gap_cannot_hide_a_delay_or_inflate_the_reference(self):
        path = "numbered/warm/isolated/editor"
        for cells in self.controls["runs"].values():
            cells[path][0].update(status=budgets.TIMING_GAP, earliest_ms=0, ms=90)
        report = budgets.decide(self.controls, self.pairs)
        self.assertEqual(report["verdict"], budgets.PASS)
        entry = report["metrics"][path]
        self.assertEqual(entry["controls"]["base-1"]["ms"]["n"], 102)
        self.assertEqual(entry["controls"]["base-1"]["failures"][0]["ms"], 90)
        self.assertEqual(entry["p95"]["relative_ms"], PERIOD / 10)
        delay(self.pairs, path, 6)
        self.assertEqual(budgets.decide(self.controls, self.pairs)["metrics"][path]["p95"]["verdict"], budgets.REGRESSION)

    def test_uncertain_paired_base_cannot_mask_one_refresh_or_erase_wrong_pixels(self):
        path = "numbered/cold/insert/editor"
        for i in range(1, 4):
            self.pairs["runs"][f"base-{i}"][path][0].update(status=budgets.TIMING_GAP, earliest_ms=20)
        entry = budgets.decide(self.controls, self.pairs)["metrics"][path]
        self.assertEqual(entry["verdict"], budgets.INSUFFICIENT)
        self.assertGreater(entry["p50"]["worst_paired_delta_ms"], PERIOD)
        self.pairs["runs"]["head-1"][path][0].update(status="wrong final pixels")
        self.assertEqual(budgets.decide(self.controls, self.pairs)["verdict"], budgets.REGRESSION)

    def test_a_gap_that_moves_the_tail_leaves_the_comparison_inconclusive(self):
        path = "numbered/warm/isolated/editor"
        for cells in self.controls["runs"].values():
            for obs in cells[path][:6]:
                obs.update(status=budgets.TIMING_GAP, earliest_ms=10, ms=90)
        entry = budgets.decide(self.controls, self.pairs)["metrics"][path]
        self.assertEqual(entry["p50"]["verdict"], budgets.PASS)
        self.assertEqual(entry["p95"]["verdict"], budgets.INSUFFICIENT)

    def test_a_missing_observation_cannot_be_bounded_like_a_late_callback(self):
        path = "numbered/warm/isolated/editor"
        self.pairs["runs"]["head-1"][path][0].update(status=budgets.TIMING_GAP, widest_interval_ms=None)
        self.assertEqual(budgets.decide(self.controls, self.pairs)["verdict"], budgets.INSUFFICIENT)

    def test_reference_cannot_be_replayed_as_the_comparison(self):
        with self.assertRaisesRegex(ValueError, "reuse"):
            budgets.decide(self.controls, self.controls)

    def test_discarding_a_last_position_is_not_a_speedup(self):
        path = "numbered/warm/scroll/editor"
        self.pairs["runs"]["head-1"][path][0] = dict(action=43, status="superseded")
        report = budgets.decide(self.controls, self.pairs)
        self.assertEqual(report["surfaces"]["scrolling"], budgets.REGRESSION)
        self.assertEqual(report["metrics"][path]["reason"], {"superseded": 1})

    def test_sparse_repeat_set_cannot_become_a_baseline(self):
        with self.assertRaisesRegex(ValueError, "alternating"):
            list(response_pairs.schedule(2))

    def test_resuming_cannot_skip_a_side_or_change_displays(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            order = list(response_pairs.schedule(3))
            checkpoint = dict(displays="same", raw=False, runs={}, interruptions=[dict(before="base-1")])
            (out / "interrupted.json").write_text(json.dumps(checkpoint))
            with self.assertRaisesRegex(ValueError, "conditions"):
                response_pairs.resume(out, dict(displays="different", raw=False), order)
            with self.assertRaisesRegex(ValueError, "conditions"):
                response_pairs.resume(out, dict(displays="same", raw=True), order)
            checkpoint["interruptions"][0]["before"] = "head-1"
            (out / "interrupted.json").write_text(json.dumps(checkpoint))
            with self.assertRaisesRegex(ValueError, "order"):
                response_pairs.resume(out, dict(displays="same", raw=False), order)

    def test_completed_launch_survives_resume_but_cannot_be_substituted(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            folder = out / "base-1"
            folder.mkdir()
            for file in ("environment.json", "summary.json"):
                (folder / file).write_text("{}")
            for fixture in response_pairs.FIXTURES:
                (folder / fixture).mkdir()
                for file in ("window.json", "plan.json", "events.json", "draws.jsonl", "samples.jsonl", "actions.jsonl"):
                    (folder / fixture / file).write_text("{}")
            order = list(response_pairs.schedule(3))
            checkpoint = dict(displays="fixed", runs={"base-1": response_pairs.receipt(folder)}, interruptions=[dict(before="head-1")])
            (out / "interrupted.json").write_text(json.dumps(checkpoint))
            kept = response_pairs.resume(out, dict(displays="fixed"), order)
            self.assertEqual(order[len(kept["runs"]):], ["head-1", "head-2", "base-2", "base-3", "head-3"])
            (folder / "numbered" / "samples.jsonl").write_text("")
            with self.assertRaisesRegex(ValueError, "replace"):
                response_pairs.resume(out, dict(displays="fixed"), order)

    def test_even_consistent_debug_receipts_cannot_be_a_release_reference(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            info = dict(checkout="a", rendererBuild=dict(commit="a", sha256={"app": "x", "framework": "y"}),
                        smoke=False, build="Debug", config=replay.CONFIG,
                        input="synthetic AppKit NSWindow.sendEvent, US keys and precise point deltas")
            (out / "environment.json").write_text(json.dumps(info))
            with self.assertRaisesRegex(ValueError, "Release"):
                budgets.read_run(out, {}, 0, [])

    def test_beam_identity_covers_application_dependencies_and_consolidated_protocols(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            lib = root / "_build/dev/lib"
            for relative in ("minga/ebin/minga.app", "minga/ebin/Editor.beam", "dep/ebin/Dep.beam", "minga/consolidated/Protocol.beam"):
                file = lib / relative
                file.parent.mkdir(exist_ok=True, parents=True)
                file.write_bytes(b"old")
                original = response_pairs.beam_identity(root)
                file.write_bytes(b"new")
                self.assertNotEqual(response_pairs.beam_identity(root), original, relative)

    def test_two_identically_scaled_displays_do_not_identify_the_screen(self):
        screen = dict(displayID=1, scale=2)
        with self.assertRaisesRegex(ValueError, "exactly one"):
            response_pairs.display_identity([screen, dict(screen, displayID=2)])

    def test_responder_and_geometry_failures_cannot_be_retried_as_focus_loss(self):
        message = 'Failure(message: "Interrupted at action 58: foreground=false, prior focus loss=true, editor responder=true, size=(960.0, 680.0)")'
        self.assertTrue(response_pairs.focus_interruption(message))
        for failure in (message.replace("responder=true", "responder=false"), message.replace("960.0", "900.0"),
                        message.replace("foreground=false", "foreground=true").replace("loss=true", "loss=false")):
            self.assertFalse(response_pairs.focus_interruption(failure))

    def test_a_bad_reference_stays_visible_even_if_the_trial_is_clean(self):
        path = "numbered/cold/drag/editor"
        self.controls["runs"]["head-2"][path][0] = dict(action=6, status="regressed")
        report = budgets.decide(self.controls, self.pairs)
        self.assertEqual(report["surfaces"]["selection"], budgets.REGRESSION)
        self.assertEqual(report["metrics"][path]["controls"]["head-2"]["failures"], [dict(action=6, status="regressed")])

    def test_display_period_endpoint_and_build_must_remain_comparable(self):
        for field in ("display", "input", "build"):
            trial = dict(self.pairs, settings=dict(self.pairs["settings"], **{field: "different"}))
            with self.assertRaises(ValueError):
                budgets.decide(self.controls, trial)
        with self.assertRaisesRegex(ValueError, "refresh"):
            budgets.decide(self.controls, dict(self.pairs, periods=[8]))
        with self.assertRaisesRegex(ValueError, "reference"):
            budgets.decide(self.controls, dict(self.pairs, builds=dict(base="new reference")))

    def test_altering_the_original_control_manifest_invalidates_the_pin(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            manifest = root / "pairs.json"
            manifest.write_text("{}")
            pin = response_pairs.fingerprint([manifest, Path(budgets.__file__), Path(response_pairs.__file__)])
            manifest.write_text('{"pairs": 1}')
            with self.assertRaisesRegex(ValueError, "pin"):
                budgets.compare(root, root, pin)

    def test_draws_older_than_latest_commit_and_unfinished_gpu_work_are_not_lost(self):
        events = [dict(kind="apply", generation=2, frame=1), dict(kind="draw", generation=1, frame=9),
                  dict(kind="submit", attempt=7, copy=False), dict(kind="draw", generation=2, frame=1)]
        counters = budgets.work(events)
        self.assertEqual((counters["stale_draws"], counters["outstanding_gpu_at_end"]), (1, 1))
        self.pairs["work"]["head-1"]["numbered"].update(counters)
        self.assertEqual(budgets.decide(self.controls, self.pairs)["verdict"], budgets.REGRESSION)


class SampleEvidenceTest(unittest.TestCase):
    def test_final_pixels_rechecked_even_if_an_earlier_sample_matched(self):
        for case, wrong in (("insert", dict(x_error=22, shift_error=0)), ("isolated", dict(cursor=[0, 0])),
                            ("escape", dict(cursor=[1, 0], row_text=True, selection=[[1, 2, 3, 2]], mode="normal")),
                            ("scroll", dict(top=7)), ("open", dict(drawer_ink=0)), ("dismiss", dict(closed=False))):
            with self.subTest(case=case):
                action = next(a for a in replay.plan(False, False) if a["case"] == case)
                final = list(probe.requests(action))[-1][1]
                sample = dict(status="matched", image=1, sample=3, time=1.032, settled_sample=4)
                captures = [dict(image=1, time=1.002 + .01 * i, idle=False, missing=False) for i in range(9)]
                row = dict(requested=final, requested_mode="normal", sent=1, visible=sample, modeline=sample,
                           last_observation=dict(wrong, id=8, time=captures[-1]["time"]))
                result = budgets.observations(action, [row], dict(status="matched", first_ms=32, first_sample=3), PERIOD, captures)
                endpoint = "drawer" if "drawer" in final else "editor"
                self.assertEqual(result[endpoint]["status"], "wrong final pixels")

    def test_an_unobserved_movement_does_not_mask_a_wrong_or_regressed_final_state(self):
        for case, endpoint in (("scroll", dict(top=7)), ("drag", dict(cursor=[2, 4], selection=[]))):
            action = next(a for a in replay.plan(False, False) if a["case"] == case)
            for status in ("wrong", "regressed", "missing"):
                rows = [dict(visible=dict(status="missing"), sent=1),
                        dict(visible=dict(status=status), requested=list(probe.requests(action))[-1][1], last_observation=endpoint)]
                result = budgets.observations(action, rows, dict(status="missing"), PERIOD, [])
                self.assertIn(result["editor"]["status"], budgets.WRONG)

    def test_idle_callbacks_cover_jitter_but_an_absent_refresh_is_inconclusive(self):
        action = dict(case="isolated", row=1, col=0, run=1)
        for middle, expected in (([1.018], "matched"), ([], "gap before first matching window sample")):
            frames = [dict(id=i, time=t, idle=t in middle, image=i, missing=False, cursor=[int(t >= 1.032), 0])
                      for i, t in enumerate([.998, *middle, 1.032, 1.048, 1.064])]
            events = {0: dict(sent=1)}
            rows = list(probe.sample_action(0, action, events, frames, PERIOD, lambda *_: {}))
            group = probe.interaction(action, rows, frames, events, PERIOD)
            obs = budgets.observations(action, rows, group, PERIOD, frames)["editor"]
            self.assertEqual(obs["status"], expected)
            self.assertEqual(obs["ms"], 32)

    def test_missing_refresh_straddling_dispatch_is_not_clipped_to_the_input_time(self):
        action = dict(case="isolated", row=1, col=0, run=1)
        # At 60 Hz the 0→32 ms interval misses the 16 ms observation, even though 10→32 is only 22 ms.
        for before, status, width in (([0], "gap before first matching window sample", 32),
                                      ([-.032, 0, .016], "matched", 16)):
            frames = [dict(id=i, time=t, image=i, idle=False, missing=False, cursor=[int(t >= .032), 0])
                      for i, t in enumerate([*before, .032, .048, .064])]
            events = {0: dict(sent=.010)}
            rows = list(probe.sample_action(0, action, events, frames, 1000 / 60, lambda *_: {}))
            group = probe.interaction(action, rows, frames, events, 1000 / 60)
            editor = budgets.observations(action, rows, group, 1000 / 60, frames)["editor"]
            self.assertEqual((editor["status"], editor["ms"], editor["widest_interval_ms"]), (status, 22, width))
            if width == 32:
                self.assertEqual(editor["earliest_ms"], 0)

    def test_earliest_gap_bounds_progress_even_if_a_later_gap_is_wider(self):
        captures = [dict(time=t, missing=False) for t in (1, 1.016, 1.046, 1.062, 1.098)]
        widest, earliest = budgets.capture_bounds(1.005, 4, captures, PERIOD)
        self.assertAlmostEqual(widest, 36)
        self.assertEqual(earliest, 11)
        captures[2]["missing"] = True
        self.assertEqual(budgets.capture_bounds(1.005, 4, captures, PERIOD), (None, None))

    def test_a_full_cycle_late_or_an_unbracketed_target_is_not_on_time(self):
        action = dict(case="isolated", row=1, col=0, run=0, phase=.5)
        frames = [dict(id=i, time=t, image=i, idle=False, missing=False, cursor=[int(i > 0), 0])
                  for i, t in enumerate((.999, 1.016, 1.032, 1.048))]
        events = {0: dict(sent=1)}
        rows = list(probe.sample_action(0, action, events, frames, PERIOD, lambda *_: {}))
        group = probe.interaction(action, rows, frames, events, PERIOD)
        for ticks, target in (([.976, .992, 1.008], .984), ([.976, 1.008], .984), ([.992], 1), ([1.008], 1),
                              ([.978, 1.010], 1), ([.992, 1.025], 1), ([.9917, 1.0243], 1)):
            cells, _ = budgets.actions([action], iter(rows), iter([group]), {(0, 0): 1}, PERIOD, frames, ticks, {0: target})
            summary = budgets.describe(cells["cold/isolated/editor"])
            self.assertEqual(summary["off_phase_actions"], [0])
            self.assertEqual(summary["bounds_ms"]["median"], [0, None])

    def test_timing_gap_does_not_excuse_contradictory_action_receipts(self):
        action = dict(case="isolated", row=1, col=0, run=0, phase=.5)
        frames = [dict(id=i, time=t, image=i, idle=False, missing=False, cursor=[int(i > 0), 0])
                  for i, t in enumerate((.999, 1.032, 1.048, 1.064))]
        events = {0: dict(sent=1)}
        rows = list(probe.sample_action(0, action, events, frames, PERIOD, lambda *_: {}))
        group = probe.interaction(action, rows, frames, events, PERIOD)
        for change in (dict(status="wrong"), dict(final_sample=3), dict(settle_ms=200)):
            with self.assertRaisesRegex(ValueError, "Inconsistent isolated"):
                budgets.actions([action], iter(rows), iter([dict(group, **change)]), {(0, 0): 1}, PERIOD, frames, [.992, 1.008], {0: 1})

    def test_missing_modeline_cannot_be_hidden_by_a_fast_editor(self):
        action = dict(case="escape", run=1, phase=.5)
        frames = [dict(id=i, image=i, time=t, idle=False, missing=False, mode="normal" if i else "visual", cursor=[1, 0],
                       row_text=True, selection=[] if i else [[0, 0, 8, 9]]) for i, t in enumerate([.999, 1.016, 1.032, 1.048])]
        events = {0: dict(sent=1)}
        rows = list(probe.sample_action(0, action, events, frames, PERIOD, lambda *_: {}))
        group = probe.interaction(action, rows, frames, events, PERIOD)
        del rows[0]["modeline"]
        cells, _ = budgets.actions([action], iter(rows), iter([group]), {(0, 0): 1}, PERIOD, frames, [.992, 1.008], {0: 1})
        self.assertEqual(cells["warm/escape/editor"][0]["ms"], 16)
        self.assertEqual(cells["warm/escape/modeline"][0]["status"], "missing")

    def test_unreadable_pill_is_not_a_reversal_or_a_wrong_final_mode(self):
        escape = dict(case="escape", run=1)
        drag = {"case": "drag", "run": 1, "steps": 1, "from": dict(row=1, col=0), "to": dict(row=1, col=4)}
        for action, expected, wrong in ((escape, "normal", "visual"), (drag, "visual", "normal")):
            case = action["case"]
            events = {0: dict(sent=.984), 1: dict(sent=1)} if case == "drag" else {0: dict(sent=1)}
            for modes, reduced, status, verdict in (
                ([expected, expected, expected, None], "missing", "missing", budgets.INSUFFICIENT),
                ([expected, expected, expected, wrong], "regressed", "regressed", budgets.REGRESSION),
                ([None, None, None, wrong], "missing", "wrong final pixels", budgets.REGRESSION),
                ([expected, wrong, expected, None], "regressed", "regressed", budgets.REGRESSION),
            ):
                with self.subTest(case=case, modes=modes):
                    frames = [dict(id=0, image=0, time=.999, idle=False, missing=False, mode=wrong,
                                   cursor=[0, 0], row_text=True, selection=[])]
                    for i, mode in enumerate(modes, 1):
                        frames.append(dict(id=i, image=i, time=1 + i * .016, idle=False, missing=False, mode=mode,
                                           cursor=[1, 4 if case == "drag" else 0], row_text=True,
                                           selection=[[1, 0, 3, 4]] if case == "drag" else []))
                    rows = list(probe.sample_action(0, action, events, frames, PERIOD, lambda *_: {}))
                    group = probe.interaction(action, rows, frames, events, PERIOD)
                    self.assertEqual(group["status"], "modeline_" + reduced)
                    endpoints = budgets.observations(action, rows, group, PERIOD, frames)
                    self.assertEqual(endpoints["editor"]["status"], "matched")
                    self.assertEqual(endpoints["modeline"]["status"], status)
                    controls = batch()
                    path = f"numbered/warm/{case}/modeline"
                    controls["runs"]["base-1"][path][0].update(endpoints["modeline"])
                    self.assertEqual(budgets.decide(controls)["verdict"], verdict)

    def test_a_signed_modeline_lead_does_not_replace_the_later_editor_response(self):
        action = dict(case="escape", run=1, phase=.5)
        frames = [dict(id=i, image=i, time=t, idle=False, missing=False, mode="normal" if i else "visual", cursor=[1, 0], row_text=True,
                       selection=[] if i >= 2 else [[0, 0, 8, 9]]) for i, t in enumerate([.999, 1.016, 1.032, 1.048, 1.064])]
        events = {0: dict(sent=1)}
        rows = list(probe.sample_action(0, action, events, frames, PERIOD, lambda *_: {}))
        group = probe.interaction(action, rows, frames, events, PERIOD)
        cells, _ = budgets.actions([action], iter(rows), iter([group]), {(0, 0): 1}, PERIOD, frames, [.992, 1.008], {0: 1})
        self.assertEqual(cells["warm/escape/editor"][0]["ms"], 32)
        self.assertEqual(cells["warm/escape/modeline"][0]["skew_refreshes"], -1)
        with self.assertRaises(StopIteration):
            budgets.actions([action], iter([]), iter([group]), {(0, 0): 1}, PERIOD, frames, [.992], {0: 1})
        with self.assertRaises(KeyError):
            budgets.actions([action], iter(rows), iter([group]), {}, PERIOD, frames, [.992], {0: 1})
        frames[2]["idle"] = True
        with self.assertRaisesRegex(ValueError, "Invalid first"):
            budgets.actions([action], iter(rows), iter([group]), {(0, 0): 1}, PERIOD, frames, [.992], {0: 1})


if __name__ == "__main__":
    unittest.main()
