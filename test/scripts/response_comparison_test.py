"""Exercise the command-line comparison on complete, controlled #5850 ledgers."""

from collections import Counter
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "bench"))
import response_budgets as budgets
import response_pairs as pairs
import visible_response as replay
import visible_response_report as probe


PERIOD = 0.016


def state(case, target):
    # Pixel observations in the same units as Pixels.read, before any timing or outcome classification.
    frame = dict(cursor=[8, 3], columns=50, mode="normal", selection=[], row_text=True, beam=False,
                 x_error=32, shift_error=32, top=0, drawer_ink=0, closed=True)
    if target is None:
        frame.update(mode="visual" if probe.MODES.get(case) == "normal" else "normal", closed=case != "dismiss")
        return frame
    frame.update(mode=probe.MODES.get(case, "normal"))
    if "range" in target:
        row, left, right = target["range"]
        frame.update(cursor=[row, right], mode="visual", selection=[[row, left, right - 1, right - left]])
    elif "lines" in target:
        bottom = target["lines"][-1]
        frame.update(cursor=[bottom, 0], selection=[[i, int(i == bottom), 49, 50 - int(i == bottom)] for i in target["lines"]])
    elif "inserted_prefix" in target:
        frame.update(x_error=0, shift_error=0)
    elif "drawer" in target:
        frame.update(drawer_ink=120 if target["drawer"] else 0, closed=not target["drawer"])
    else:
        frame.update(target)
    return frame


def write_profile(folder, start, delay, *, raw=False):
    folder.mkdir()
    wrapped = folder.name == "wrapped"
    window = dict(foreground=True, totalLines=10000 if wrapped else 200, hostMinusCASeconds=[0, 0])
    plan = list(replay.paired_plan(wrapped, int(folder.parent.name.split("-")[1])))
    events, samples, groups, draws = [], [], [], []
    image = 0

    def emit(kind, at, **fields):
        events.append(dict(t=at, event={kind: fields}))

    for index, action in enumerate(plan):
        case = action["case"]
        sent = start + index
        movement = case in ("scroll", "drag")
        dispatches = {}
        for step in range(budgets.dispatch_count(action)):
            t = sent - .010 if movement and step == 0 else sent + step * PERIOD
            dispatches[step] = dict(sent=t)
            emit("input", t, action=index, step=step)
            emit("dispatched", t + .001, action=index, step=step)
        if case == "reset":
            continue
        emit("scheduled", sent - .024, action=index, target=dispatches[int(movement)]["sent"] - .01 * PERIOD)
        targets = list(probe.requests(action))
        first = 2 + round(action.get("delay", 0) / 16)
        frames = []
        # Keep input timestamps, callback cadence, render work, duration and number of deliveries identical.
        # Only the first window containing the inserted glyph and shifted suffix changes.
        for tick in range(-1, first + len(targets) + 3):
            t = sent + tick * PERIOD
            position = tick - first - int(delay and case == "insert")
            target = None if position < 0 else targets[min(position, len(targets) - 1)][1]
            frames.append(dict(id=image, image=image, time=t, idle=False, missing=False, **state(case, target)))
            tick_time = t - (action["phase"] + .01) * PERIOD
            emit("refresh", tick_time, timestamp=tick_time)
            emit("pixels", t, time=t, idle=False, status=0, width=960)
            image += 1
        emit("apply", sent + .003, generation=1, frame=index)
        draws.append(dict(generation=1, frame=index, attempt=index))
        emit("draw", sent + .004, **draws[-1])
        emit("submit", sent + .005, attempt=index, copy=False)
        emit("gpu", sent + .006, attempt=index, copy=False, completed=True)
        rows = list(probe.sample_action(index, action, dispatches, frames, 16, lambda *_: {}))
        samples.extend(rows)
        groups.append(probe.interaction(action, rows, frames, dispatches, 16))
    events.sort(key=lambda event: event["t"])
    for name, data in (("window", window), ("plan", plan), ("events", events)):
        (folder / f"{name}.json").write_text(json.dumps(data))
    for name, data in (("samples", samples), ("actions", groups), ("draws", draws)):
        probe.write_lines(folder / f"{name}.jsonl", data)
    return dict(window=window, counts=Counter(next(iter(e["event"])) for e in events), refresh_ms=16,
                missing_captures=0, no_presented_time=0,
                evidence=dict(mode="raw" if raw else "stream", raw_recording=raw))


def collection(out, controls, *, raw=False):
    out.mkdir()
    builds, runs = {}, {}
    for i, name in enumerate(pairs.schedule(3)):
        side = name.split("-")[0]
        changed = not controls and side == "head"
        build = builds[side] = dict(commit="candidate" if changed else "base", sha256={"app": "a", "framework": "b"},
                                    beam=dict(mix_env="dev", sha256="compiled"))
        folder = out / name
        folder.mkdir()
        info = dict(checkout=build["commit"], rendererBuild=build, model="unit", chip="unit", macOS="test", smoke=False,
                    pixelMode="raw" if raw else "stream", rawRecording=raw,
                    build="Release, MINGA_VISIBLE_RESPONSE; source BEAM", config=replay.CONFIG,
                    input="synthetic AppKit NSWindow.sendEvent, US keys and precise point deltas",
                    fixtures={f: hashlib.sha256(replay.fixture(f == "wrapped").encode()).hexdigest() for f in pairs.FIXTURES})
        start = 1000 * (1 + i + (0 if controls else 6))
        summary = {f: write_profile(folder / f, start + offset * 500, changed, raw=raw) for offset, f in enumerate(pairs.FIXTURES)}
        (folder / "environment.json").write_text(json.dumps(info))
        (folder / "summary.json").write_text(json.dumps(summary))
        runs[name] = pairs.receipt(folder)
    manifest = dict(controls=controls, raw=raw, builds=builds, pairs=3, runs=runs, interruptions=[], ruler=pairs.ruler(replay.ROOT),
                    displays=pairs.display_identity([dict(displayID=1)]))
    (out / "pairs.json").write_text(json.dumps(manifest))


class PinnedComparisonTest(unittest.TestCase):
    def test_peer_ruler_checks_the_elixir_launcher_without_the_old_driver(self):
        with tempfile.TemporaryDirectory() as tmp:
            peer = Path(tmp)
            for name in ("bench", "macos"):
                (peer / name).symlink_to(replay.ROOT / name, target_is_directory=True)
            drive = peer / "scripts/drive"
            drive.mkdir(parents=True)
            for path in (replay.ROOT / "scripts/drive").glob("*.exs"):
                (drive / path.name).write_bytes(path.read_bytes())
            baseline = pairs.ruler(replay.ROOT)
            self.assertEqual(pairs.ruler(peer), baseline)
            for name in ("response.exs", "instance.exs", "profile.exs"):
                path = drive / name
                original = path.read_bytes()
                path.write_bytes(original + b"\n# Changed private launcher\n")
                self.assertNotEqual(pairs.ruler(peer), baseline, name)
                path.write_bytes(original)

    def test_delayed_insert_is_a_regression_with_unchanged_work_and_cadence(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            controls, trial = root / "controls", root / "trial"
            collection(controls, True)
            command = [sys.executable, budgets.__file__, "--controls", controls]
            calibration = root / "limits.json"
            subprocess.run([*command, "--out", calibration], check=True, capture_output=True)
            pin = json.loads(calibration.read_text())["pin"]
            collection(trial, False)
            report = root / "result.json"
            result = subprocess.run([*command, "--pairs", trial, "--pin", pin, "--out", report], capture_output=True)
            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            data = json.loads(report.read_text())
            self.assertEqual(data["surfaces"]["typing"], "regression")
            self.assertEqual(data["surfaces"]["selection"], "pass")
            self.assertEqual(data["surfaces"]["scrolling"], "pass")
            for case in ("scroll", "drag"):
                endpoint = data["metrics"][f"numbered/cold/{case}/editor"]
                self.assertAlmostEqual(endpoint["paired"]["head-1"]["phase_error_periods"]["worst"], .01)
            self.assertEqual(data["metrics"]["numbered/warm/insert/editor"]["p50"]["paired_delta_ms"], 16)
            self.assertAlmostEqual(data["work"]["base-1"]["numbered"]["draws_per_second"],
                                   data["work"]["head-1"]["numbered"]["draws_per_second"])
            (trial / "head-1" / "wrapped" / "samples.jsonl").write_text("")
            broken = budgets.compare(controls, trial, pin)
            self.assertEqual(broken["verdict"], "insufficient-evidence")
            self.assertIn("Changed receipt", broken["reason"])

    def test_stream_collection_succeeds_without_raw_file_and_rejects_unexpected_bgra(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            collection(root / "batch", True)
            folder = root / "batch" / "base-1"
            summary_path = folder / "summary.json"
            summary = json.loads(summary_path.read_text())
            for fixture in pairs.FIXTURES:
                s_count = len((folder / fixture / "samples.jsonl").read_text().splitlines())
                a_count = len((folder / fixture / "actions.jsonl").read_text().splitlines())
                summary[fixture]["cold"] = {"isolated": {"counts": {"matched": s_count}, "actions": {"matched": a_count}}}
                summary[fixture]["warm"] = {}
            summary_path.write_text(json.dumps(summary))

            class DummyProcess:
                def wait(self, timeout=None):
                    return 0

                def poll(self):
                    return 0

            from contextlib import contextmanager
            from unittest.mock import patch

            @contextmanager
            def fake_capture(command, cwd=None):
                self.assertNotIn("--raw", command)
                yield DummyProcess()

            with patch.object(replay, "capture_process", fake_capture):
                digest = pairs.collect(replay.ROOT, folder, lambda: 10.0)
            self.assertEqual(digest, pairs.receipt(folder))
            (folder / "numbered" / "window.bgra").write_bytes(b"unexpected")
            with patch.object(replay, "capture_process", fake_capture):
                with self.assertRaisesRegex(ValueError, "Unexpected raw pixel recording"):
                    pairs.collect(replay.ROOT, folder, lambda: 10.0)

    def test_paired_budgets_reject_mismatched_capture_or_evidence_mode(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            controls, trial = root / "controls", root / "trial"
            collection(controls, True, raw=True)
            calibration = budgets.compare(controls)
            pin = calibration["pin"]
            collection(trial, False, raw=False)
            mixed = budgets.compare(controls, trial, pin)
            self.assertEqual(mixed["verdict"], budgets.INSUFFICIENT)
            self.assertIn("Different reference build", mixed["reason"])

            # Even when manifests agree on raw=False, tampered evidence mode must be rejected.
            stream_controls, bad_trial = root / "stream-controls", root / "bad-trial"
            collection(stream_controls, True, raw=False)
            stream_pin = budgets.compare(stream_controls)["pin"]
            collection(bad_trial, False, raw=False)
            summary_path = bad_trial / "head-1" / "summary.json"
            summary = json.loads(summary_path.read_text())
            summary["numbered"]["evidence"] = dict(mode="raw", raw_recording=True)
            summary_path.write_text(json.dumps(summary))
            manifest_path = bad_trial / "pairs.json"
            manifest = json.loads(manifest_path.read_text())
            manifest["runs"]["head-1"] = pairs.receipt(bad_trial / "head-1")
            manifest_path.write_text(json.dumps(manifest))
            mismatched = budgets.compare(stream_controls, bad_trial, stream_pin)
            self.assertEqual(mismatched["verdict"], budgets.INSUFFICIENT)
            self.assertIn("Mismatched numbered evidence mode", mismatched["reason"])


if __name__ == "__main__":
    unittest.main()
