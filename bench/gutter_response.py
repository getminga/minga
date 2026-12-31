"""Measure isolated one-row gestures with the #5854 controls and latency rules.

Prepare both clean trees with bench/response_pairs.py --prepare. From the
instrumented base run this script with --out tmp/control, record its printed
pin and verdict, then --out tmp/trial --head PATH --controls tmp/control --pin PIN.
Use --sample 40 or --sample 100 with --out for a single fit/probe check only.
For the separate continuous-observer experiment use --continuous throughout:
an independent modeline beacon and 2x aperture, unchanged actions and budgets.
After physical interference, repeat with --resume; completed windows stay pinned.
"""

import argparse
import ctypes
import hashlib
import json
import os
from pathlib import Path
import platform
from statistics import median
import subprocess
import sys
import time

import numpy as np

import response_budgets as budgets
from response_budgets import require
import response_pairs as pairs
import visible_response as replay
import visible_response_report as probe

# The GUI promotes the unchanged 1.0 default to 1.2. Request the same 1.00
# wire pitch explicitly (spacing is encoded in hundredths) at both heights.
CONFIG = replay.CONFIG.replace(":font_size, 14", ":font_size, 7\nset :line_spacing, 1.001").replace(":wrap, true", ":wrap, false")
ROWS = (40, 100)


def plan():
    for run in range(4):
        count = 17 if run else 1
        for step in (1, -1):
            for _ in range(count):
                # Keep consecutive gestures close enough that the window stream
                # does not throttle after settling. The three-sample stable-tail
                # gate still applies in full to every individual gesture.
                yield dict(action="scroll", case="scroll", run=run, lines=step, intervalMs=16, pause=140)


def capture(folder, rows, continuous, *, raw=False):
    actions = list(plan())
    density = 2 if continuous else 1
    extent_factory = (lambda window: dict(width=320, height=window["height"] * 2, continuous=True)) if continuous else None
    observer_factory = lambda window, ring: GutterObserver(window, actions, density=density, continuous=continuous, ring=ring)
    replay.capture(folder, source=True, actions=actions, config_text=CONFIG,
                   gtk_env=dict(MINGA_GUI_RENDERER=str(replay.APP), MINGA_GUTTER_ROWS=str(rows),
                                MINGA_GUTTER_CONTINUOUS=str(int(continuous))),
                   raw=raw, observer_factory=observer_factory, extent_factory=extent_factory)


def native_position(reference, sample, digits):
    """Require *every* pixel in both bands at one shared backing-pixel phase.

    At a nearest-filter tie, either neighbor can win per texel, even
    within a glyph. Compare the same observed pixel to both references.
    Pure phase mismatches cannot masquerade as mixed: the first exact
    single offset wins over that band's adjacent pairs.
    """
    difference = np.abs(reference - sample)
    nearest = np.minimum(difference[:, :-1], difference[:, 1:])
    match = None
    for band in (slice(None, digits), slice(digits, None)):
        scores = np.concatenate([diff[..., band].mean(axis=(2, 3)) for diff in (difference, nearest)], axis=1)
        rank, phase = np.unravel_index(scores.argmin(), scores.shape)
        if scores[rank, phase] != 0 or np.partition(scores.min(axis=1), 1)[1] <= .5:
            return None
        if match and match != (rank, phase):
            return None
        match = rank, phase
    return match


class GutterMatcher:
    """Single-pass gutter and row-label rank matcher shared by live streaming and offline replay."""

    def __init__(self, first_image, window, density=1):
        x, y = (round(v * density) for v in window["origin"])
        cw, pitch = (v * density for v in window["cell"])
        require(int(pitch) == pitch, "Need an integral row pitch")
        pitch = int(pitch)
        self.density = density
        self.columns = np.r_[6 * density:x - 14 * density, x + round(4 * cw):x + round(9 * cw)]
        self.lines = y + np.arange(4 * pitch, 17 * pitch)
        rows = self.lines + np.arange(18)[:, None] * pitch
        base = first_image[:, self.columns, 1].astype(np.int16 if density == 2 else np.float32)
        self.dtype = base.dtype
        self.reference = base[rows]
        # On a 2x display a settle draw can move one backing pixel, half of a
        # capture pixel. Compare those samples on the intervening quarter-point
        # grid, interpolating each side equally, rather than loosening the cutoff.
        self.reach = 2 * density
        self.offsets = np.arange(-self.reach, self.reach + 1)[:, None]
        if density == 2:
            self.native = base[rows[:, None] - self.offsets]
        else:
            self.quarter = .75 * self.reference + .25 * base[rows + 1]
            self.phases = self.lines + self.offsets
        self.digits = x - 20 * density
        require(self.digits > 0 and np.ptp(self.reference[:, :, :self.digits]) > 20, "Blank number column")
        self.previous = None
        self._last_aperture = None
        self.top = None
        self.at_rest = False
        self.mixed = False

    def step(self, capture, image):
        if capture["missing"]:
            self.previous = None
            return dict(capture)
        if capture["idle"] and self.previous is None and image is None and self._last_aperture is not None:
            self.previous = self._last_aperture.copy()
            return dict(capture, top=self.top, at_rest=self.at_rest, mixed=self.mixed, same_as_previous=True)
        if not capture["idle"] or self.previous is None:
            strip = image[:, self.columns, 1]
            aperture = strip[self.lines[0] - self.reach:self.lines[-1] + self.reach + 1]
            same = True if capture["idle"] else (
                self.previous is not None and np.array_equal(self.previous[self.reach:-self.reach], aperture[self.reach:-self.reach])
            )
            if same and self.previous is not None and np.array_equal(self.previous, aperture):
                return dict(capture, top=self.top, at_rest=self.at_rest, mixed=self.mixed, same_as_previous=True)
            self.previous = aperture.copy()
            self._last_aperture = self.previous
            if self.density == 2:
                match = native_position(self.native, strip[self.lines], self.digits)
            else:
                sample = strip[self.phases].astype(self.dtype)
                whole = np.abs(self.reference[:, None] - sample)
                half = np.abs(self.quarter[:, None] - (.75 * sample[1:] + .25 * sample[:-1]))
                match = None
                for band in (slice(None, self.digits), slice(self.digits, None)):
                    scores = np.concatenate([diff[..., band].mean(axis=(2, 3)) for diff in (whole, half)], axis=1)
                    rank, phase = np.unravel_index(scores.argmin(), scores.shape)
                    best = scores[rank, phase]
                    other = np.partition(scores.min(axis=1), 1)[1]
                    if best >= 5 or other <= best + .5 or (match and match != (rank, phase)):
                        match = None
                        break
                    match = rank, phase
            self.top = int(match[0]) if match else None
            self.at_rest = bool(match and match[1] == self.reach)
            self.mixed = bool(self.density == 2 and match and match[1] >= len(self.offsets))
        else:
            same = True
        return dict(capture, top=self.top, at_rest=self.at_rest, mixed=self.mixed, same_as_previous=same)


def ranks(images, captures, window, start, density=1):
    """Compare the gutter and row labels together at one shared vertical offset.

    The first window contains every strip needed for ranks 0..17. Stay clear of
    cursor emphasis, the scrollbar and the bottom edge, even at 40 rows.
    """
    first = next(c for c in reversed(captures) if c["time"] < start and not c["missing"])
    matcher = GutterMatcher(images[first["image"]], window, density=density)
    for c in captures:
        rgb = None if c["missing"] or (c["idle"] and matcher.previous is not None) else images[c["image"]]
        yield matcher.step(c, rgb)


class GutterObserver:
    """Incremental pixel observer for gutter_response.py (1x and 2x continuous)."""

    def __init__(self, window, actions, *, density=1, continuous=False, ring=None):
        self.window = window
        self.actions = actions
        self.density = density
        self.continuous = continuous
        self.ring = ring
        self.y = round(window["origin"][1] * density)
        self.inputs = {}
        self.matcher = None
        self.observations = []
        self.calibration_sample = None
        self.calibration_image = None
        self.pre_after_cal = []
        self.max_pre_id = -1
        self.deferred_after_t0 = []
        self.strips = [None, None, None]
        self.last_crop = None
        self.last_complete_crop = None
        self.beacon_min = None
        self.beacon_max = None
        self.beacon_prev = None
        self.beacon_changes = 0
        self.beacon_count = 0
        self.checked_until = 0
        self.expected_top = 0
        self.first_failure = None
        self.missing_count = 0

    def on_input(self, action, step, sent):
        self.inputs[(action, step)] = sent

    def _crop(self, image):
        return image[self.y:self.y + 150 * self.density, :160 * self.density].copy()

    def _update_beacon(self, image):
        if not self.continuous:
            return
        value = int(image[-20, 256, 1])
        self.beacon_count += 1
        self.beacon_min = value if self.beacon_min is None else min(self.beacon_min, value)
        self.beacon_max = value if self.beacon_max is None else max(self.beacon_max, value)
        if self.beacon_prev is not None and value != self.beacon_prev:
            self.beacon_changes += 1
        self.beacon_prev = value

    def _calibrate(self):
        if self.calibration_sample is None or self.calibration_image is None:
            raise ValueError("No usable window sample preceding the first input")
        self.matcher = GutterMatcher(self.calibration_image, self.window, density=self.density)
        self.strips[0] = self._crop(self.calibration_image)
        self.last_complete_crop = self.strips[0]
        self.last_crop = self.strips[0]
        obs = self.matcher.step(self.calibration_sample, self.calibration_image)
        self.observations[self.calibration_sample["id"]] = obs
        for pre in self.pre_after_cal:
            if pre["missing"]:
                self.matcher.step(pre, None)
                self.last_crop = None
            else:
                self.observations[pre["id"]] = self.matcher.step(pre, None)
                if self.last_crop is None:
                    self.last_crop = self.last_complete_crop
        self.calibration_image = None
        self.pre_after_cal.clear()
        for missing_sample in self.deferred_after_t0:
            if missing_sample["id"] > self.max_pre_id:
                self._apply_missing(missing_sample, append=False)
        self.deferred_after_t0.clear()

    def _apply_missing(self, sample, *, append):
        obs = self.matcher.step(sample, None)
        self.last_crop = None
        self.missing_count += 1
        if append:
            self.observations.append(obs)
        else:
            self.observations[sample["id"]] = obs
        if self.ring is not None and self.first_failure is None:
            self.first_failure = f"missing capture at sample {sample['id']}"
            self.ring.latch(self.first_failure)

    def _check_actions(self, limit_time):
        if self.matcher is None:
            return
        times = None
        while self.checked_until < len(self.actions):
            idx = self.checked_until
            next_t = self.inputs.get((idx + 1, 0))
            if limit_time is not None and (next_t is None or limit_time < next_t):
                break
            action = self.actions[idx]
            self.checked_until += 1
            self.expected_top += action["lines"]
            if (idx, 1) not in self.inputs:
                continue
            start = self.inputs[idx, 1]
            end = next_t if next_t is not None else float("inf")
            if times is None:
                times = probe._monotone_times(self.observations)
            before = next((self.observations[i] for i in range(len(self.observations) - 1, -1, -1)
                           if times[i] <= start), None)
            frames = [self.observations[i] for i in range(len(self.observations))
                      if start < times[i] < end]
            ties = [c["id"] for c in frames if c.get("mixed")]
            target = self.expected_top
            visible = probe.observe(start, before, frames,
                                    lambda c, t=target: None if c.get("top") is None else c["top"] == t, None)
            if visible.get("sample") in ties or (before and before.get("mixed")):
                visible["status"] = "unresolved first phase"
            if visible["status"] == "matched" and frames and not frames[-1].get("at_rest"):
                visible["status"] = "unsettled"
            if visible["status"] != "matched" and self.first_failure is None:
                self.first_failure = f"action {idx} (scroll): {visible['status']}"
                if self.ring is not None:
                    self.ring.latch(self.first_failure)

    def on_sample(self, sample, rgb):
        if not sample["missing"] and not sample["idle"]:
            self._update_beacon(rgb)
        t0 = self.inputs.get((0, 0))
        if self.matcher is None:
            if t0 is not None and sample["time"] and sample["time"] >= t0:
                self._calibrate()
            elif t0 is not None and not sample["time"] and sample["callback"] >= t0:
                self.observations.append(dict(sample))
                self.deferred_after_t0.append(dict(sample))
                return
            else:
                if self.deferred_after_t0:
                    self.missing_count += len(self.deferred_after_t0)
                    self.deferred_after_t0.clear()
                self.observations.append(dict(sample))
                self.max_pre_id = sample["id"]
                if sample["missing"]:
                    self.missing_count += 1
                    if self.calibration_sample is not None:
                        self.pre_after_cal.append(dict(sample))
                elif sample["idle"]:
                    if self.calibration_sample is not None:
                        self.pre_after_cal.append(dict(sample))
                else:
                    self.calibration_sample = dict(sample)
                    self.calibration_image = rgb.copy()
                    self.pre_after_cal = []
                return
        if sample["missing"]:
            self._apply_missing(sample, append=True)
        else:
            if not sample["idle"]:
                self.last_complete_crop = self._crop(rgb)
                self.last_crop = self.last_complete_crop
            elif self.last_crop is None:
                self.last_crop = self.last_complete_crop
            self.observations.append(self.matcher.step(sample, rgb))
        t = sample["time"]
        if t:
            for slot in (1, 2):
                start = self.inputs.get((slot - 1, 1))
                end = self.inputs.get((slot, 0))
                if start is not None and t > start and (end is None or t < end):
                    self.strips[slot] = self.last_crop
            self._check_actions(t)

    def finalize(self):
        if self.matcher is None:
            if self.inputs.get((0, 0)) is not None:
                self._calibrate()
            else:
                raise ValueError("No usable window sample preceding the first input")
        self._check_actions(None)
        if self.missing_count > 0 and self.first_failure is None:
            self.first_failure = f"{self.missing_count} missing capture(s)"
            if self.ring is not None:
                self.ring.latch(self.first_failure)
        if self.continuous and self.first_failure is None:
            if (self.window.get("scale") != 2 or self.beacon_min is None or self.beacon_max is None
                    or self.beacon_max - self.beacon_min <= 128):
                self.first_failure = "No compositor beacon"
                if self.ring is not None:
                    self.ring.latch(self.first_failure)
        return self.observations

    def finish(self, folder, ring=None):
        self.finalize()
        probe.write_lines(folder / "observations.jsonl", self.observations)
        if all(crop is not None for crop in self.strips):
            np.save(folder / "strips.npy", np.stack(self.strips))
        meta = dict(continuous=self.continuous, density=self.density)
        if self.continuous:
            meta["beacon"] = dict(min=self.beacon_min, max=self.beacon_max,
                                  changes=self.beacon_changes, count=self.beacon_count)
        (folder / "gutter_meta.json").write_text(json.dumps(meta, indent=2))
        return self.first_failure


def render_work(draws, records):
    """Count every draw in each gesture interval, not just the best presentation."""
    by_attempt = {draw["attempt"]: draw for draw in draws}
    for phase in ("cold", "warm"):
        gestures = [r for r in records if r["phase"] == phase]
        frames = [by_attempt[i] for r in gestures for i in r["draws"]]
        atlas = [d["atlas"] for d in frames if d["atlas"]]
        totals = {k: sum(a[k] for a in atlas) for k in ("text", "rows", "uploads", "bytes", "evictions")}
        yield phase, dict(gestures=len(gestures), draws=len(frames), submitted=len(atlas), **totals,
                          occupied=probe.stats(a["occupied"] for a in atlas),
                          capacity=probe.stats(a["capacity"] for a in atlas),
                          prep_ms=probe.stats(d.get("cpu_prep_ms") for d in frames),
                          metal_ms=probe.stats(r["metal_ms"] for r in gestures))


def reduce_window(folder, rows, settings):
    window = json.loads((folder / "window.json").read_text())
    require(window["rows"] == rows and window["totalLines"] == window["visualRows"] == 10_000 and window["foreground"],
            f"Wrong foreground fixture: {window}")
    font = [window["font"], window["fontSize"], window["cell"], window["scale"]]
    require(settings.setdefault("font", font) == font, "Different font, pitch or scale")
    require(max(map(abs, window.pop("hostMinusCASeconds"))) < .001 and settings.setdefault(str(rows), window) == window,
            "Different clock, window, power or display")
    actions = json.loads((folder / "plan.json").read_text())
    require(actions == list(plan()), "Different scroll plan")
    events = list(probe.frame_events(folder))
    ticks = [e["timestamp"] for e in events if e["kind"] == "refresh"]
    period = median((b - a) * 1000 for a, b in zip(ticks, ticks[1:]))
    require(len(ticks) >= 100 and period > 0, "Missing display ticks")
    inputs, commits, draws = probe.stages(events, [])
    for kind in ("input", "dispatched"):
        require([(e["action"], e["step"]) for e in events if e["kind"] == kind] ==
                [(i, j) for i in range(len(actions)) for j in range(3)], "Incomplete wheel dispatch")
    atlas = {e["attempt"]: e for e in events if e["kind"] == "atlas"}
    require(len(atlas) == sum(e["kind"] == "atlas" for e in events), "Repeated renderer counters")
    for draw in draws:
        draw["atlas"] = atlas.get(draw["attempt"])
        require(not draw.get("render_submit") or draw["atlas"], "Missing renderer counters")
    probe.write_lines(folder / "draws.jsonl", draws)
    continuous = settings.get("continuous", False)
    density = 2 if continuous else 1
    extent = dict(width=320, height=window["height"] * 2) if continuous else window
    raw_mode = (folder / "window.bgra").exists()
    if raw_mode:
        images, captures = probe.read_pixels(folder, extent, events)
        timeline = list(ranks(images, captures, window, inputs[0, 0]["sent"], density))
        evidence = probe.capture_evidence(folder, "raw")
    elif (folder / "observations.jsonl").exists():
        images = None
        captures = probe.capture_timeline(events)
        raw_obs = [json.loads(line) for line in (folder / "observations.jsonl").read_text().splitlines() if line]
        timeline = probe.verify_observations(raw_obs, captures)
        evidence = probe.capture_evidence(folder, "stream")
    else:
        raise ValueError("Missing pixel observations and raw window recording")
    require(len(timeline) == len(captures), "Truncated pixel timeline")
    cells = {f"{rows}/{phase}/scroll/editor": [] for phase in ("cold", "warm")}
    records = []
    top = 0
    for i, action in enumerate(actions):
        phase = "warm" if action["run"] else "cold"
        top += action["lines"]
        start = inputs[i, 1]["sent"]
        end = inputs[i + 1, 0]["sent"] if i + 1 < len(actions) else float("inf")
        before = next((c for c in reversed(timeline) if c["time"] <= start), None)
        frames = [c for c in timeline if start < c["time"] < end]
        # A nearest-filter tie may explain an intermediate settle frame,
        # never first response or the final settled grid.
        ties = [c["id"] for c in frames if c.get("mixed")]
        visible = probe.observe(start, before, frames,
                                lambda c: None if c["top"] is None else c["top"] == top, period)
        if visible.get("sample") in ties or (before and before.get("mixed")):
            visible["status"] = "unresolved first phase"
        # A moving image can be the first correct row. It cannot also serve as
        # a stable final position if the gesture never reached the exact grid.
        if visible["status"] == "matched" and not frames[-1].get("at_rest"):
            visible["status"] = "unsettled"
        target = dict(top=top)
        record = dict(sent=start, requested=target, visible=visible, mixed_samples=ties,
                      last_observation=frames[-1] if frames else None)
        group = dict(status=visible["status"], first_sample=visible.get("sample"), first_ms=visible.get("upper_ms"))
        result = budgets.observations(action, [record], group, period, captures)["editor"]
        cells[f"{rows}/{phase}/scroll/editor"].append(dict(action=i, **result))
        linked = probe.link_stages(inputs[i, 1], target, commits, draws, end, window["cell"][1])
        work = [d for d in draws if start <= d["t"] < end]
        records.append(dict(action=i, phase=phase, **record, **result, metal_ms=linked.get("input_to_drawable_ms"),
                            draws=[d["attempt"] for d in work]))
    probe.write_lines(folder / "samples.jsonl", records)
    if raw_mode:
        # Keep only a small strip of this generated fixture for visual inspection.
        crop = [c for c in timeline if not c["missing"] and c["time"] < inputs[0, 0]["sent"]][-1]
        y = round(window["origin"][1] * density)
        selected = [crop] + [r["last_observation"] for r in records[:2]]
        if all(c and not c["missing"] for c in selected):
            np.save(folder / "strips.npy", images[[c["image"] for c in selected], y:y + 150*density, :160*density])
    ledger = dict(**budgets.work(events), **dict(render_work(draws, records)),
                  missing_captures=sum(c["missing"] for c in captures),
                  no_presented_time=sum(not d.get("displayed") for d in draws), refresh_ms=period,
                  evidence=evidence)
    if continuous:
        # The clock is outside both label bands. It proves the listener is
        # active, never that an editor gesture matched or was presented.
        if raw_mode:
            beacon = images[:, -20, 256, 1]
            require(window["scale"] == 2 and np.ptp(beacon) > 128, "No compositor beacon")
            beacon_changes = int(np.count_nonzero(np.diff(beacon)))
        else:
            meta = json.loads((folder / "gutter_meta.json").read_text())
            beacon_info = meta.get("beacon", {})
            bmin, bmax = beacon_info.get("min"), beacon_info.get("max")
            require(window["scale"] == 2 and bmin is not None and bmax is not None and bmax - bmin > 128,
                    "No compositor beacon")
            beacon_changes = int(beacon_info["changes"])
        gaps = np.diff([c["time"] for c in captures]) * 1000
        ledger["listener"] = dict(samples=len(captures), changes=beacon_changes,
                                  max_gap_ms=float(gaps.max()), gaps=int((gaps >= period * budgets.MAX_INTERVAL_PERIODS).sum()))
    return cells, ledger, events[0]["t"], events[-1]["t"]


def receipt(folder):
    return pairs.fingerprint(folder / file for file in
                             ("plan.json", "window.json", "events.json", "draws.jsonl", "samples.jsonl"))


def desktop_guard():
    idle = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics").CGEventSourceSecondsSinceLastEventType
    idle.restype = ctypes.c_double
    time.sleep(1)
    start = time.monotonic()

    def check():
        if min(idle(1, event) for event in pairs.HID_INPUTS) < time.monotonic() - start + .5:
            raise InterruptedError("Physical input during replay")
    check()
    return check


def collect(root, folder, rows, check, continuous=False, *, raw=False):
    check()
    command = [sys.executable, "bench/gutter_response.py", "--out", str(folder), "--capture", str(rows)]
    if continuous:
        command.append("--continuous")
    if raw:
        command.append("--raw")
    with replay.capture_process(command, cwd=root) as p:
        try:
            while True:
                check()
                try:
                    status = p.wait(timeout=.1)
                    break
                except subprocess.TimeoutExpired:
                    pass
            check()
            require(status == 0, f"Interrupted or incomplete capture in {folder}")
        finally:
            if p.poll() is None:
                p.terminate()
                p.wait()


def run(out, head=None, controls=None, pin=None, resume=False, continuous=False, *, raw=False):
    base = replay.ROOT
    def ruler(root):
        return (pairs.ruler(root), pairs.fingerprint([root / "bench/gutter_response.py"]))
    base_ruler = ruler(base)
    if head is not None:
        require(ruler(head) == base_ruler, "Mismatched ruler")
    builds = {}
    for side, root in (("base", base), ("head", head or base)):
        build = replay.verified_build(root / replay.APP.relative_to(base), root / replay.RECEIPT.relative_to(base))
        pairs.verify(root, build)
        builds[side] = build
    settings = dict(continuous=continuous, raw=raw, displays=pairs.displays(), config=CONFIG, ruler=list(base_ruler), system=platform.platform(),
                    fixture=hashlib.sha256(replay.fixture(True).encode()).hexdigest())
    order = [f"{name}/{rows}" for name in pairs.schedule(pairs.MIN_PAIRS) for rows in ROWS]
    data = dict(settings=settings, builds=builds, control_pin=pin,
                receipts={}, interruptions=[], runs={}, work={}, periods=[], last_end=0)
    if head:
        require(pairs.fingerprint([controls / "pairs.json"]) == pin, "Mismatched control pin")
        baseline = json.loads((controls / "pairs.json").read_text())
        require(baseline["builds"]["head"] == baseline["builds"]["base"] == builds["base"] and
                list(baseline["receipts"]) == order, "Different or incomplete controls")
        require(baseline["settings"]["continuous"] == continuous, "Different window observer")
        if continuous:
            qualification = budgets.decide(baseline)
            require(not qualification["work_issues"] and qualification["surfaces"]["scrolling"] == budgets.PASS,
                    "Continuous controls did not qualify")
        for name, digest in baseline["receipts"].items():
            require(digest == receipt(controls / name), "Changed control receipt")
    checkpoint = out / "interrupted.json"
    if resume:
        data = json.loads(checkpoint.read_text())
        require(data["builds"] == builds and data["control_pin"] == pin and
                all(data["settings"][k] == v for k, v in settings.items()), "Changed replay conditions")
        done = data["receipts"]
        require(list(done) == order[:len(done)] and not (out / "pairs.json").exists()
                and data["interruptions"][-1]["before"] == order[len(done)], "Invalid interruption point")
        for name, digest in done.items():
            require(receipt(out / name) == digest, f"Changed completed window: {name}")
    else:
        out.mkdir(mode=0o700, parents=True)
    check = desktop_guard()
    for path in order[len(data["receipts"]):]:
        print(path, flush=True)
        name, height = path.split("/")
        side = name.split("-")[0]
        root = head if side == "head" and head else base
        folder = out / path
        folder.parent.mkdir(exist_ok=True)
        pairs.verify(root, builds[side])
        require(pairs.displays() == settings["displays"], "Display changed")
        try:
            collect(root, folder, int(height), check, continuous, raw=raw)
        except InterruptedError as error:
            data["interruptions"].append(dict(before=path, reason=str(error)))
            if folder.exists():
                (folder / "window.bgra").unlink(missing_ok=True)
                folder.rename(out / f"interrupted-{len(data['interruptions'])}")
            checkpoint.write_text(json.dumps(data, indent=2))
            raise
        pairs.verify(root, builds[side])
        cells, counters, start, end = reduce_window(folder, int(height), data["settings"])
        require(start > data["last_end"] and end > start, "Reused or out-of-order capture")
        data["last_end"] = end
        data["runs"].setdefault(name, {}).update(cells)
        data["work"].setdefault(name, {})[height] = counters
        data["periods"].append(counters["refresh_ms"])
        data["receipts"][path] = receipt(folder)
        if not raw:
            require(not (folder / "window.bgra").exists(), "Unexpected raw pixel recording in stream mode")
    require(pairs.displays() == settings["displays"], "Display changed")
    (out / "pairs.json").write_text(json.dumps(data, indent=2))
    report = budgets.decide(baseline, data) if head else budgets.decide(data)
    # This focused plan has no measurements for the other four surfaces.
    report["surfaces"] = {"scrolling": report["surfaces"]["scrolling"]}
    report["verdict"] = budgets.verdict([*report["surfaces"].values(), *(i["verdict"] for i in report["work_issues"])])
    report["pin"] = pin or pairs.fingerprint([out / "pairs.json"])
    (out / "verdict.json").write_text(json.dumps(report, indent=2))
    print(report["pin"], report["verdict"])
    return budgets.EXIT[report["verdict"]]


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sample", type=int, choices=ROWS)
    parser.add_argument("--continuous", action="store_true")
    parser.add_argument("--capture", type=int, choices=ROWS, help=argparse.SUPPRESS)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--head", type=Path)
    parser.add_argument("--controls", type=Path)
    parser.add_argument("--pin")
    parser.add_argument("--resume", action="store_true")
    parser.add_argument("--raw", action="store_true", help="record full raw window.bgra files for offline pixel replay")
    args = parser.parse_args()
    if args.capture:
        capture(args.out.resolve(), args.capture, args.continuous, raw=args.raw)
    elif args.sample:
        folder = args.out.resolve()
        collect(replay.ROOT, folder, args.sample, desktop_guard(), args.continuous, raw=args.raw)
        cells, counters, *_ = reduce_window(folder, args.sample, dict(continuous=args.continuous))
        print(counters, {key: budgets.describe(items) for key, items in cells.items()})
        if not args.raw:
            require(not (folder / "window.bgra").exists(), "Unexpected raw pixel recording in stream mode")
    else:
        require(bool(args.head) == bool(args.controls) == bool(args.pin), "Provide --head, --controls and --pin together")
        sys.exit(run(args.out.resolve(), args.head.resolve() if args.head else None, args.controls, args.pin, args.resume, args.continuous, raw=args.raw))
