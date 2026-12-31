"""Timestamped cursor, text, selection and chrome probes for cursor_glide.py."""

from bisect import bisect_left
from collections import Counter, defaultdict, deque
import json
from statistics import median

import numpy as np

import visible_response_report as response


def caret_box(region, accent, beam=False):
    # At capture resolution a moving block can cover the target cell's centre
    # long before its edges arrive. Require the entire silhouette, not that bit.
    ink = response.near(region, accent, 45 if beam else 16)
    columns = np.flatnonzero(ink.sum(axis=0) >= 7)
    if not len(columns):
        return None
    rows = np.flatnonzero(ink[:, columns].any(axis=1))
    return [int(columns[0]), int(rows[0]), int(columns[-1]), int(rows[-1])]


def position(image):
    # Rightmost modeline segment: Ln ..., Col ... . The mode pill and
    # modified-file indicator must not qualify as a position change.
    return image[-25:-7, -110:-4]


def video(path, images, samples, start, end, period):
    """Real warm images at capture pace. Hold the last image between updates."""
    import imageio_ffmpeg

    times = np.array([s["time"] for s in samples])
    fps = round(1000 / period, 3)
    height, width = images.shape[1:3]
    writer = imageio_ffmpeg.write_frames(str(path), (width, height), fps=fps, macro_block_size=1,
                                         output_params=["-crf", "10"], quality=None)
    writer.send(None)
    try:
        previous = None
        for i in np.searchsorted(times, np.arange(start, end, 1 / fps), side="right") - 1:
            if i < 0 or samples[i]["missing"]:
                raise ValueError("Incomplete paired playback")
            if previous != samples[i]["image"]:
                previous = samples[i]["image"]
                rgb = np.ascontiguousarray(images[previous])
            writer.send(rgb)
    finally:
        writer.close()


def motion(frame, previous, direction):
    """First displacement in the requested direction, not the old glide carrying on."""
    if frame["box"] is None or previous is None:
        return None
    axis, sign = direction
    return (frame["box"][axis] - previous[axis]) * sign > 0


def timings(samples):
    """Only first_motion starts at the first key. All other latencies start at the last key."""
    arrival = samples["arrival"]
    result = {name + "_ms": sample["upper_ms"] for name, sample in samples.items()}
    # The visible gap starts at the sampled text, line or selection change,
    # not a render attempt or motion towards an earlier repeat's destination.
    result.update(final_settle_ms=arrival["settled_ms"],
                  arrival_minus_change_ms=arrival["upper_ms"] - samples["changed"]["upper_ms"],
                  arrival_minus_modeline_ms=arrival["upper_ms"] - samples["modeline"]["upper_ms"])
    return result


def score(frames, first, last, period, goal, direction, draws, dispatch):
    before = frames[0]
    final_before = next((f for f in reversed(frames) if f["time"] < last), None)
    final_frames = [f for f in frames if f["time"] >= last]
    previous = before.get("box")
    for frame in frames:
        frame["moving"] = None if frame["missing"] else motion(frame, previous, direction)
        previous = frame.get("box")
    first_motion = response.observe(first, before, frames[1:], lambda f: f["moving"], period, require_final=False)
    arrival = response.observe(last, final_before, final_frames, lambda f: f["box"] == goal, period)
    modeline = response.observe(last, final_before, final_frames, lambda f: f["position"], period)
    changed = response.observe(last, final_before, final_frames, lambda f: f["changed"], period)
    samples = dict(first_motion=first_motion, arrival=arrival, modeline=modeline, changed=changed)
    record = dict(samples=samples, first=first, last=last, target_box=goal, dispatch=dispatch)
    after = [d for d in draws if d["t"] >= last]
    record.update(draws=len(after), submitted=sum("render_submit" in d for d in after),
                  presented=sum(bool(d.get("displayed")) for d in after))
    correct = next((d for d in after if dispatch.get("input") and d.get("input") == dispatch["input"]
                    and [d["row"], d["col"]] == dispatch["target"] and "render_submit" in d), None)
    if correct:
        record.update(first_target_draw=correct["attempt"], to_target_draw_ms=response.delta(last, correct["t"]),
                      extra_draws=sum(d["t"] > correct["t"] for d in after))
    status = next((name + "_" + s["status"] for name, s in samples.items() if s["status"] != "matched"), None)
    record["status"] = status or ("matched" if correct else "no_target_draw")
    if record["status"] == "matched":
        record.update(timings(samples))
    return record


class Probe:
    def __init__(self, initial, window, source):
        p = self.pixels = response.Pixels(initial, window, wrapped=source)
        self.crop = np.s_[p.y - 1:p.y + round(9 * p.rh) + 2, p.x - 2:p.x + round(2 * p.cw) + 2]
        self.references = {}

    def calibrate(self, image, case, target):
        p = self.pixels
        box = caret_box(image[self.crop], p.accent, case == "insert")
        row, col = target
        if (not box or abs(box[0] - 2 - col * p.cw) > 2 or abs(box[1] - 1 - row * p.rh) > 2
                or abs(box[3] - box[1] + 1 - p.rh) > 3
                or abs(box[2] - box[0] + 1 - (2 if case == "insert" else p.cw)) > 2):
            raise ValueError(f"Bad cold reference: {case} at {target}, box {box}, cell {p.cw, p.rh}")
        patch = position(image).copy()
        for other, (_, reference) in self.references.items():
            if (other == target) != np.array_equal(patch, reference):
                raise ValueError(f"Ambiguous position calibration at {target} vs {other}")
        self.references[target] = box, patch

    def read_compact(self, image, *, include_insert=True):
        p = self.pixels
        box = caret_box(image[self.crop], p.accent, False)
        beam_box = caret_box(image[self.crop], p.accent, True) if include_insert else None
        insert_changed = False
        if include_insert:
            tile = p.tile(image, 0, 0)
            visible = np.ones(tile.shape[1], dtype=bool)
            if beam_box:
                visible[max(0, beam_box[0] - 2):max(0, beam_box[2] - 1)] = False
            error = np.abs(tile[:, visible] - p.glyph[:, visible]).mean() if visible.sum() >= 5 else 255
            insert_changed = bool(error < 14 and p.read(image, "insert", None)["shift_error"] < 16)
        selection = response.near(image[p.rows[:, None], p.cols[1:]], [98, 104, 128])
        extend_changed = bool(selection[:2].all() and not selection[2:].any())
        fill = response.near(image[p.rows, p.cols[12]], [65, 69, 89])
        fill_row = int(np.flatnonzero(fill)[0]) if fill.sum() == 1 else None
        pos = position(image)
        position_target = next((list(target) for target, (_, ref) in self.references.items()
                                if np.array_equal(pos, ref)), None)
        return dict(box=box, beam_box=beam_box, fill_row=fill_row, extend_changed=extend_changed,
                    insert_changed=insert_changed, position_target=position_target)

    def read(self, image, case, target):
        compact = self.read_compact(image, include_insert=case == "insert")
        return project_glide_observation(compact, case, target)


def project_glide_observation(compact, case, target):
    box = compact["beam_box"] if case == "insert" else compact["box"]
    if case == "insert":
        changed = compact["insert_changed"]
    elif case == "extend":
        changed = compact["extend_changed"]
    else:
        changed = compact["fill_row"] == target[0]
    return dict(box=box, changed=changed, position=compact["position_target"] == list(target))


class _StreamingVideo:
    """Encode warm frames directly into imageio_ffmpeg without writing raw BGRA to disk."""

    LEAD_IN_SECONDS = 0.08
    LEAD_IN_RETENTION_SECONDS = 0.12

    def __init__(self, path, width, height):
        import imageio_ffmpeg

        self._ffmpeg = imageio_ffmpeg
        self.path = path
        self.width = width
        self.height = height
        self.writer = None
        self.fps = 60.0
        self.next_t = None
        self.end_t = None
        self.current_rgb = None
        self.current_missing = True
        self.done = False
        self.lead_in = deque()

    def buffer_lead_in(self, sample_time, rgb, *, missing=False, idle=False):
        if self.writer is not None or not sample_time:
            return
        if missing:
            self.lead_in.append((sample_time, True, None))
        elif idle:
            self.lead_in.append((sample_time, False, None))
        else:
            self.lead_in.append((sample_time, False, np.ascontiguousarray(rgb)))
        # Keep the last ~120 ms plus the one frame immediately preceding it, independent of DiagnosticRing.
        # Preserve evicted complete/missing state so long idle tails before warm_start keep the last image.
        while len(self.lead_in) >= 2 and self.lead_in[1][0] <= sample_time - self.LEAD_IN_RETENTION_SECONDS:
            _, evicted_missing, evicted_rgb = self.lead_in.popleft()
            if evicted_missing:
                self.current_missing = True
                self.current_rgb = None
            elif evicted_rgb is not None:
                self.current_missing = False
                self.current_rgb = evicted_rgb

    def start(self, warm_start, refresh_times):
        if len(refresh_times) > 1:
            period = median(np.diff(refresh_times)) * 1000
            if period > 0:
                self.fps = round(1000 / period, 3)
        self.writer = self._ffmpeg.write_frames(
            str(self.path), (self.width, self.height), fps=self.fps, macro_block_size=1,
            output_params=["-preset", "ultrafast", "-crf", "10"], quality=None)
        self.writer.send(None)
        self.next_t = warm_start - self.LEAD_IN_SECONDS
        lead_entries = list(self.lead_in)
        self.lead_in.clear()
        for t, is_missing, rgb in lead_entries:
            self.advance(t, rgb, missing=is_missing)

    def advance(self, sample_time, rgb, *, missing=False):
        if self.writer is None or self.done or not sample_time:
            return
        limit = sample_time if self.end_t is None else min(sample_time, self.end_t)
        while self.next_t < limit:
            if self.current_missing or self.current_rgb is None:
                raise ValueError("Incomplete paired playback")
            self.writer.send(self.current_rgb)
            self.next_t += 1.0 / self.fps
        if self.end_t is not None and self.next_t >= self.end_t:
            self.done = True
            return
        if missing:
            self.current_missing = True
            self.current_rgb = None
        elif rgb is not None:
            self.current_missing = False
            self.current_rgb = np.ascontiguousarray(rgb)

    def finish(self, end_t):
        if self.writer is None:
            return
        try:
            if not self.done and end_t is not None:
                while self.next_t < end_t:
                    if self.current_missing or self.current_rgb is None:
                        raise ValueError("Incomplete paired playback")
                    self.writer.send(self.current_rgb)
                    self.next_t += 1.0 / self.fps
        finally:
            self.close()

    def close(self):
        self.lead_in.clear()
        if self.writer is not None:
            try:
                self.writer.close()
            finally:
                self.writer = None


class CursorGlideObserver:
    """Single-pass incremental observer for cursor_glide.py (cold calibration + warm probing)."""

    def __init__(self, window, plan, *, source=False, movie=None, ring=None):
        self.window = window
        self.plan = plan
        self.source = source
        self.ring = ring
        self.video = _StreamingVideo(movie, window["width"], window["height"]) if movie else None
        self.inputs = {}
        self.refresh_times = []
        self.probe = None
        self.observations = []
        self.last_pre_sample = None
        self.last_pre_image = None
        self.deferred_pre_t1 = []
        self.deferred_cold = []
        self.cold_queue = [
            (i, action["case"], (action["row"], action.get("col", 0)))
            for i, action in enumerate(plan)
            if not action["run"] and action["case"] not in ("reset", "visual", "insert_mode", "playback")
        ]
        self.first_warm_index = next(
            (i for i, action in enumerate(plan)
             if action["run"] and action["case"] not in ("reset", "visual", "insert_mode", "playback", "outward")),
            None,
        )
        self.idle_index = next((i for i, action in enumerate(plan) if action["case"] == "idle"), None)
        self.cold_cursor = 0
        self.warm_checked_until = 0
        self.last_sample = None
        self.last_image = None
        self.last_state = None
        self.first_failure = None
        self.missing_count = 0

    def on_input(self, action, step, sent):
        self.inputs[(action, step)] = sent

    def on_refresh(self, timestamp):
        if timestamp:
            self.refresh_times.append(timestamp)

    def close(self):
        if self.video is not None:
            self.video.close()

    def _finish_cold_up_to(self, current_time):
        finished_now = False
        while self.cold_cursor < len(self.cold_queue):
            idx, case, target = self.cold_queue[self.cold_cursor]
            end_t = self.inputs.get((idx + 1, 0))
            if current_time is not None and (end_t is None or current_time < end_t):
                break
            if self.last_sample is None or self.last_sample["missing"] or self.last_image is None:
                raise ValueError(f"Missing cold calibration frame for action {idx} ({case})")
            self.probe.calibrate(self.last_image, case, target)
            self.cold_cursor += 1
            finished_now = self.cold_cursor == len(self.cold_queue)
        if finished_now and self.last_sample is not None and self.last_image is not None:
            state = self.probe.read_compact(self.last_image, include_insert=not self.source)
            self.last_state = state
            self.observations[self.last_sample["id"]] = dict(self.last_sample, **state)
            if self.video is not None and self.last_sample["time"]:
                self.video.buffer_lead_in(self.last_sample["time"], self.last_image, missing=False, idle=False)
            self.last_image = None
            for missing_sample in self.deferred_cold:
                if missing_sample["id"] > self.last_sample["id"]:
                    self.last_state = None
                    self.missing_count += 1
                    self.observations[missing_sample["id"]] = dict(missing_sample)
            self.deferred_cold.clear()
        elif self.cold_cursor == len(self.cold_queue):
            self.last_image = None
            self.deferred_cold.clear()

    def _check_warm_actions(self, limit_time):
        if self.probe is None or self.cold_cursor < len(self.cold_queue):
            return
        times = None
        while self.warm_checked_until < len(self.plan):
            idx = self.warm_checked_until
            action = self.plan[idx]
            next_t = self.inputs.get((idx + 1, 0))
            if limit_time is not None and (next_t is None or limit_time < next_t):
                break
            self.warm_checked_until += 1
            case = action["case"]
            if (not action["run"] or case in ("reset", "visual", "insert_mode", "playback", "outward", "idle")):
                continue
            first_key = (idx, 1 if case == "jump" else 0)
            last_key = (idx, action.get("repeat", len(action["keys"]) - 1))
            if first_key not in self.inputs or last_key not in self.inputs:
                continue
            first_t = self.inputs[first_key]
            last_t = self.inputs[last_key]
            end_t = next_t if next_t is not None else float("inf")
            if times is None:
                times = response._monotone_times(self.observations)
            begin = max(0, bisect_left(times, first_t) - 1)
            stop = len(self.observations) if end_t == float("inf") else bisect_left(times, end_t)
            target = action["row"], action.get("col", 0)
            frames = []
            for obs in self.observations[begin:stop]:
                base = {k: obs[k] for k in ("id", "image", "idle", "missing", "time", "callback", "status")}
                if obs["missing"]:
                    frames.append(dict(base, box=None))
                elif "box" in obs:
                    frames.append(dict(base, **project_glide_observation(obs, case, target)))
            if not frames:
                continue
            goal = self.probe.references[target][0]
            direction = (0, 1) if case == "insert" else (1, -1 if case in ("jump", "reverse") or not target[0] else 1)
            before = frames[0]
            final_before = next((f for f in reversed(frames) if f["time"] < last_t), None)
            final_frames = [f for f in frames if f["time"] >= last_t]
            prev_box = before.get("box")
            for frame in frames:
                frame["moving"] = None if frame["missing"] else motion(frame, prev_box, direction)
                prev_box = frame.get("box")
            checks = (
                ("first_motion", response.observe(first_t, before, frames[1:], lambda f: f["moving"], None, require_final=False)),
                ("arrival", response.observe(last_t, final_before, final_frames, lambda f: f["box"] == goal, None)),
                ("modeline", response.observe(last_t, final_before, final_frames, lambda f: f["position"], None)),
                ("changed", response.observe(last_t, final_before, final_frames, lambda f: f["changed"], None)),
            )
            bad = next((f"{name}_{res['status']}" for name, res in checks if res["status"] != "matched"), None)
            if bad and self.first_failure is None:
                self.first_failure = f"action {idx} ({case}): {bad}"
                if self.ring is not None:
                    self.ring.latch(self.first_failure)

    def _maybe_start_video(self):
        if self.video is None or self.video.writer is not None or self.first_warm_index is None:
            return
        action = self.plan[self.first_warm_index]
        step = 1 if action["case"] == "jump" else 0
        warm_start = self.inputs.get((self.first_warm_index, step))
        if warm_start is not None:
            self.video.start(warm_start, self.refresh_times)

    def on_sample(self, sample, rgb):
        t1 = self.inputs.get((1, 0))
        if self.probe is None:
            if t1 is not None and sample["time"] and sample["time"] >= t1:
                if self.last_pre_sample is None or self.last_pre_sample["missing"] or self.last_pre_image is None:
                    raise ValueError("No initial foreground cursor")
                self.probe = Probe(self.last_pre_image, self.window, self.source)
                self.last_sample = self.last_pre_sample
                self.last_image = self.last_pre_image
                self.last_pre_image = None
                for missing_sample in self.deferred_pre_t1:
                    if missing_sample["id"] > self.last_pre_sample["id"]:
                        self.last_sample = missing_sample
                        self.last_image = None
                        self.missing_count += 1
                self.deferred_pre_t1.clear()
            elif t1 is not None and not sample["time"] and sample["callback"] >= t1:
                self.observations.append(dict(sample))
                self.deferred_pre_t1.append(dict(sample))
                return
            else:
                if self.deferred_pre_t1:
                    self.missing_count += len(self.deferred_pre_t1)
                    self.deferred_pre_t1.clear()
                self.observations.append(dict(sample))
                self.last_pre_sample = dict(sample)
                if sample["missing"]:
                    self.last_pre_image = None
                    self.missing_count += 1
                elif not sample["idle"]:
                    self.last_pre_image = rgb.copy()
                return
        if sample["time"]:
            self._finish_cold_up_to(sample["time"])
        if self.cold_cursor < len(self.cold_queue):
            next_end = self.inputs.get((self.cold_queue[self.cold_cursor][0] + 1, 0))
            if next_end is not None and not sample["time"] and sample["callback"] >= next_end:
                self.observations.append(dict(sample))
                self.deferred_cold.append(dict(sample))
                return
            if self.deferred_cold:
                self.missing_count += len(self.deferred_cold)
                self.deferred_cold.clear()
            self.observations.append(dict(sample))
            self.last_sample = dict(sample)
            if sample["missing"]:
                self.last_image = None
                self.missing_count += 1
            elif not sample["idle"]:
                self.last_image = rgb.copy()
            return
        if self.video is not None:
            if self.idle_index is not None and (self.idle_index, 0) in self.inputs:
                self.video.end_t = self.inputs[self.idle_index, 0] + .25
            self._maybe_start_video()
            sample_t = sample["time"] or sample["callback"]
            if self.video.writer is None:
                self.video.buffer_lead_in(sample_t, None if sample["idle"] or sample["missing"] else rgb,
                                          missing=sample["missing"], idle=sample["idle"])
            else:
                self.video.advance(sample_t, None if sample["idle"] or sample["missing"] else rgb,
                                   missing=sample["missing"])
        if sample["missing"]:
            self.last_state = None
            self.missing_count += 1
            self.observations.append(dict(sample))
            if self.ring is not None and self.first_failure is None:
                self.first_failure = f"missing capture at sample {sample['id']}"
                self.ring.latch(self.first_failure)
        elif sample["idle"]:
            if self.last_state is None:
                self.missing_count += 1
                self.observations.append(dict(sample, missing=True, image=None))
            else:
                self.observations.append(dict(sample, **self.last_state))
        else:
            state = self.probe.read_compact(rgb, include_insert=not self.source)
            self.last_state = state
            self.observations.append(dict(sample, **state))
        if sample["time"]:
            self._check_warm_actions(sample["time"])

    def finalize(self):
        if self.probe is None:
            raise ValueError("No initial foreground cursor")
        self._finish_cold_up_to(None)
        self._check_warm_actions(None)
        if self.video is not None:
            end_t = self.inputs[self.idle_index, 0] + .25 if self.idle_index is not None and (self.idle_index, 0) in self.inputs else None
            self.video.finish(end_t)
        if self.missing_count > 0 and self.first_failure is None:
            self.first_failure = f"{self.missing_count} missing capture(s)"
            if self.ring is not None:
                self.ring.latch(self.first_failure)
        return self.observations, {f"{r},{c}": box for (r, c), (box, _) in self.probe.references.items()}

    def finish(self, folder, ring=None):
        obs, refs = self.finalize()
        response.write_lines(folder / "observations.jsonl", obs)
        (folder / "glide_meta.json").write_text(json.dumps(dict(references=refs), indent=2))
        return self.first_failure


def idle_observation(frames, goal, first, draws):
    # After a quiet quarter second, score actual disappear/reappear pairs.
    # Idle callbacks corroborate the last image, never start a blink.
    tail = [f for f in frames if f["time"] >= first + .25]
    hidden = restored = None
    for f in tail:
        if f["missing"] or f["idle"]:
            continue
        if hidden is None and f["box"] is None:
            hidden = f["time"]
        if hidden and restored is None and f["box"] == goal:
            restored = f["time"]
    return dict(first_hidden_ms=response.delta(first, hidden), restored_ms=response.delta(first, restored),
                last_sample_ms=response.delta(first, tail[-1]["time"]) if tail else None,
                visible_samples=sum(f["box"] == goal for f in tail),
                missing_samples=sum(f["missing"] for f in tail),
                idle_draws=sum(d["t"] >= first + .25 for d in draws))


def qualify_reversal(record, outward, reverse, draws, frames, goal, window):
    """Require visible outward travel across the first reverse key, not just a short pause."""
    record["reversal_interval_ms"] = response.delta(outward["sent"], reverse["sent"])
    key = reverse.get("enqueue")
    evidence = record["outward"] = dict(input=outward.get("input"), reverse_key=key, target_box=goal)
    if not window["cursorAnimate"]:
        evidence["status"] = "snap_control"
        return

    draw = next((d for d in draws if outward.get("input") and d.get("input") == outward["input"]
                 and (d["row"], d["col"]) == tuple(outward["target"]) and "render_submit" in d
                 and d["t"] >= outward["sent"] and d.get("displayed")), None)
    if draw:
        evidence.update(attempt=draw["attempt"], displayed=draw["displayed"])
    if not key or not draw or draw["displayed"] >= key:
        evidence["status"] = "no_outward_presentation_before_key"
    elif key - draw["displayed"] >= window["cursorDuration"]:
        evidence["status"] = "outside_glide_interval"
    else:
        before = [f for f in frames if outward["sent"] <= f["time"] < key]
        after = next((f for f in frames if f["time"] >= key), None)
        evidence["path"] = [{k: f[k] for k in ("id", "time", "box")} for f in before + ([after] if after else [])]
        if (not goal or len(before) < 2 or before[-1]["time"] < draw["displayed"] or not after
                or any(not f["box"] for f in before + [after])):
            evidence["status"] = "insufficient_pixels"
        elif any(f["box"][1] >= goal[1] for f in before):
            evidence["status"] = "already_arrived"
        elif before[-2]["box"][1] < before[-1]["box"][1] < after["box"][1] < goal[1]:
            evidence["status"] = "mid_glide"
            return
        else:
            evidence["status"] = "no_travel_across_key"
    if record["status"] == "matched":
        record["status"] = "inconclusive_reversal"


def reduce_run(folder, source, movie=None, *, diagnostics=None):
    try:
        return _reduce_run(folder, source, movie=movie, diagnostics=diagnostics)
    except Exception as exc:
        if diagnostics is not None:
            diagnostics.save_diagnostics(f"Reduction error: {exc}")
        raise


def _reduce_run(folder, source, movie=None, *, diagnostics=None):
    window = json.loads((folder / "window.json").read_text())
    plan = json.loads((folder / "plan.json").read_text())
    events = list(response.frame_events(folder))
    inputs, _, draws = response.stages(events, [])
    response.write_lines(folder / "draws.jsonl", draws)
    period = median(np.diff([e["timestamp"] for e in events if e["kind"] == "refresh"])) * 1000
    raw_mode = (folder / "window.bgra").exists()
    images = probe = obs_timeline = references = None
    if raw_mode:
        images, captures = response.read_pixels(folder, window, events)
        times = [c["time"] for c in captures]
        start = bisect_left(times, inputs[1, 0]["sent"]) - 1
        if start < 0 or captures[start]["missing"]:
            raise ValueError("No initial foreground cursor")
        probe = Probe(images[captures[start]["image"]], window, source)
        evidence = response.capture_evidence(folder, "raw")
    elif (folder / "observations.jsonl").exists():
        captures = response.capture_timeline(events)
        times = [c["time"] for c in captures]
        raw_obs = [json.loads(line) for line in (folder / "observations.jsonl").read_text().splitlines() if line]
        obs_timeline = response.verify_observations(raw_obs, captures)
        meta = json.loads((folder / "glide_meta.json").read_text())
        references = {tuple(map(int, k.split(","))): v for k, v in meta["references"].items()}
        evidence = response.capture_evidence(folder, "stream")
    else:
        raise ValueError("Missing pixel observations and raw window recording")
    records = []
    warm_start = None
    blink = None
    for index, action in enumerate(plan):
        case = action["case"]
        if case in ("reset", "visual", "insert_mode", "playback") or (case == "outward" and action["run"]):
            continue
        target = action["row"], action.get("col", 0)
        first = inputs[index, 1 if case == "jump" else 0]["sent"]
        dispatch = inputs[index, action.get("repeat", len(action["keys"]) - 1)]
        last = dispatch["sent"]
        end = inputs.get((index + 1, 0), {}).get("sent", events[-1]["t"])
        begin_i = bisect_left(times, first) - 1
        end_i = bisect_left(times, end)
        if not action["run"]:
            if raw_mode:
                probe.calibrate(images[captures[begin_i:end_i][-1]["image"]], case, target)
            continue
        warm_start = warm_start or first
        frames = []
        if raw_mode:
            state = None
            for sample in captures[begin_i:end_i]:
                if sample["missing"]:
                    frames.append(dict(sample, box=None))
                    state = None
                    continue
                if not sample["idle"] or state is None:
                    state = probe.read(images[sample["image"]], case, target)
                frames.append(dict(sample, **state))
            goal = probe.references[target][0]
        else:
            for sample in obs_timeline[begin_i:end_i]:
                base = {k: sample[k] for k in ("id", "image", "idle", "missing", "time", "callback", "status")}
                if sample["missing"]:
                    frames.append(dict(base, box=None))
                else:
                    frames.append(dict(base, **project_glide_observation(sample, case, target)))
            goal = references[target]
        if case == "idle":
            # Blink is deliberately scored outside the movement window.
            blink = idle_observation(frames, goal, first, draws)
            break
        direction = (0, 1) if case == "insert" else (1, -1 if case in ("jump", "reverse") or not target[0] else 1)
        action_draws = [d for d in draws if first <= d["t"] < end]
        result = score(frames, first, last, period, goal, direction, action_draws, dict(dispatch, target=list(target)))
        result.update(action=index, case=case, period_ms=period,
                      path=[{k: f[k] for k in ("id", "time", "box")} for f in frames if not f["idle"]])
        if case == "reverse":
            leg = plan[index - 1]
            outward = inputs[index - 1, leg["repeat"]]
            destination = leg["row"], leg.get("col", 0)
            p_begin, p_end = bisect_left(times, outward["sent"]), bisect_left(times, first) - 1
            if raw_mode:
                history = [dict(s, box=None if s["missing"] else caret_box(images[s["image"]][probe.crop], probe.pixels.accent))
                           for s in captures[p_begin:p_end]]
                dest_goal = probe.references[destination][0]
            else:
                history = [dict({k: s[k] for k in ("id", "image", "idle", "missing", "time", "callback", "status")},
                                box=None if s["missing"] else s["box"])
                           for s in obs_timeline[p_begin:p_end]]
                dest_goal = references[destination]
            qualify_reversal(result, dict(outward, target=destination), inputs[index, 0], draws,
                             history + frames, dest_goal, window)
        records.append(result)
    if movie and raw_mode:
        video(movie, images, captures, warm_start - .08, first + .25, period)
    missing_captures = sum(c["missing"] for c in captures)
    if not raw_mode and diagnostics is not None:
        failed = next((r for r in records if r["status"] != "matched"), None)
        if failed is not None or missing_captures > 0:
            reason = (f"action {failed['action']} ({failed['case']}): {failed['status']}"
                      if failed is not None else f"{missing_captures} missing capture(s)")
            diagnostics.save_diagnostics(reason)
            evidence = response.capture_evidence(folder, "stream")
    response.write_lines(folder / "samples.jsonl", records)
    summary = dict(refresh_ms=period, counts=Counter(r["status"] for r in records), expected=len(records),
                   blink=blink, missing_captures=missing_captures,
                   evidence=evidence, cases=group(records))
    (folder / "summary.json").write_text(json.dumps(summary, allow_nan=False, indent=2))
    return summary


def group(records):
    result = {}
    for case in sorted({r["case"] for r in records}):
        rows = [r for r in records if r["case"] == case]
        ok = [r for r in rows if r["status"] == "matched"]
        totals = dict(counts=Counter(r["status"] for r in rows),
                      changed={"insert": "text", "extend": "selection"}.get(case, "cursor line"))
        if case == "reverse":
            totals["outward"] = Counter(r["outward"]["status"] for r in rows)
            # The ordinary return leg remains measurable even when interruption is unproven.
            returns = [dict(r, case="return_move", status="matched") for r in rows
                       if r["status"] in ("matched", "inconclusive_reversal")]
            if returns:
                totals["return_move"] = group(returns)["return_move"]
        for field in ("first_motion_ms", "arrival_ms", "final_settle_ms", "modeline_ms", "changed_ms", "to_target_draw_ms",
                      "arrival_minus_change_ms", "arrival_minus_modeline_ms", "reversal_interval_ms",
                      "draws", "submitted", "presented", "extra_draws"):
            values = [(r[field], r["period_ms"]) for r in ok if r.get(field) is not None]
            if values:
                totals[field] = response.stats(v for v, _ in values)
                if field.endswith("_ms"):
                    totals[field[:-3] + "_refreshes"] = response.stats(v / period for v, period in values)
        result[case] = totals
    return result


def paired(on, off):
    """Keep launch order visible. Don't subtract distributions with different lost samples."""
    cases = defaultdict(list)
    for a, b in zip(on, off, strict=True):
        if (a["case"], a["action"]) != (b["case"], b["action"]):
            raise ValueError("Mismatched plans")
        cases[a["case"]].append((a, b))
    result = {}
    for case, rows in cases.items():
        matched = [(a, b) for a, b in rows if a["status"] == b["status"] == "matched"]
        totals = dict(expected=len(rows), matched=len(matched))
        for field in ("first_motion_ms", "arrival_ms", "final_settle_ms", "modeline_ms", "changed_ms",
                      "to_target_draw_ms", "arrival_minus_change_ms", "extra_draws"):
            totals[field] = response.stats(a[field] - b[field] for a, b in matched)
        result[case] = totals
    return result


def summarize(out, info):
    records = defaultdict(list)
    pairs = defaultdict(dict)
    for run in info["runs"]:
        fixture, profile = run["fixture"], run["profile"]
        rows = [json.loads(line) for line in (out / run["name"] / "samples.jsonl").read_text().splitlines()]
        records[fixture + "-" + profile].extend(rows)
        if run["pair"]:
            pairs[f"{fixture}-{run['pair']}"][profile] = rows
    result = {name: group(rows) for name, rows in records.items()}
    result["on_minus_off"] = {name: paired(**arms) for name, arms in pairs.items()}
    result["basis"] = dict(
        reverse="Glide requires a displayed outward target draw and sampled travel short of the target across the first reverse key. Snap is a control.",
        first_motion="First movement request to first sampled displacement in the requested direction.",
        to_target_draw="Last request to start of first submitted draw with its sequence and row/column. Not visibility.",
        changed="Last request to first sampled final text, selection or cursor line.",
        arrival="Last request to first sampled final caret silhouette.",
        final_settle="Last request to start of the sustained final caret match (at least three sample times).",
        arrival_minus_change="Sampled arrival minus sampled final content change, not the renderer's interpolation duration.",
        modeline="Last request to first sampled final Ln/Col segment.",
        extra_draws="Additional attempts after the first submitted draw of the target state, before the next action.")
    (out / "summary.json").write_text(json.dumps(result, allow_nan=False, indent=2))
