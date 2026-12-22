"""Reduce private traces offline. Only a matching window sample can close a visible interval."""

from bisect import bisect_left
from collections import Counter
import json
import math
from pathlib import Path
from statistics import median

import numpy as np


def stats(values):
    values = sorted(x for x in values if x is not None)
    if not values:
        return {"n": 0}
    return dict(n=len(values), median=median(values), p95=values[math.ceil(len(values) * .95) - 1],
                worst=values[-1], small_n=len(values) < 100)


def delta(a, b):
    return round((b - a) * 1000, 4) if a and b and b >= a else None


def stages(events, beam):
    """Retain the whole attempt ledger, including absent callbacks, redraws and presentations that show no new input."""
    commits, attempts, inputs = {}, {}, {}
    dispatch, pipeline, emit = {}, {}, {}
    for span in beam:
        ms = span["ns"] / 1e6
        if span["stage"] == "dispatch":
            dispatch[span["input_seq"]] = ms
        elif span["stage"] == "pipeline":
            pipeline[span["frame_seq"]] = ms
        else:
            emit[span["frame_seq"]] = ms
    current = None
    for event in events:
        t, kind = event["t"], event["kind"]
        if kind == "input":
            current = inputs[event["action"], event["step"]] = dict(sent=t)
        elif kind == "key" and current is not None:
            seq = event["input"]
            current.update(input=seq, enqueue=t, beam_dispatch_ms=dispatch.get(seq))
        elif kind == "dispatched":
            current["appkit_ms"] = delta(current["sent"], t)
            current = None
        elif kind in ("begin", "apply"):
            frame = event["frame"]
            commit = commits.setdefault((event["generation"], frame), {})
            commit[kind] = t
            if kind == "apply":
                commit.update(input=event["input"], mode=event["mode"], drawer=event["drawer"],
                              beam_pipeline_ms=pipeline.get(frame), beam_emit_ms=emit.get(frame),
                              frontend_commit_ms=delta(commit.get("begin"), t))
        elif kind == "draw":
            commit = commits.get((event["generation"], event["frame"]), {})
            attempts[event["attempt"]] = dict(event, **commit, wait_draw_ms=delta(commit.get("apply"), t))
        elif kind in ("submit", "gpu", "present", "display"):
            draw = attempts[event["attempt"]]
            stage = "copy" if event.get("copy") else "render"
            if kind == "submit":
                draw[stage + "_submit"] = t
                if stage == "render":
                    draw["cpu_prep_ms"] = delta(draw["t"], t)
            elif kind == "gpu":
                end = event["end"] if event["completed"] and event["end"] else None
                draw[stage + "_gpu_end"] = end
                draw[stage + "_gpu_ms"] = delta(event["start"], end)
                draw[stage + "_submit_to_gpu_end_ms"] = delta(draw[stage + "_submit"], end)
            elif kind == "present":
                draw.update(drawable=event["drawable"], present=t, draw_to_present_ms=delta(draw["t"], t))
            elif event["presented"] > 0:
                draw.update(display_drawable=event["drawable"], displayed=event["presented"])
    for draw in attempts.values():
        if draw.get("drawable") != draw.get("display_drawable"):
            draw["displayed"] = None
        draw["present_to_display_ms"] = delta(draw.get("present"), draw.get("displayed"))
        draw["apply_to_display_ms"] = delta(draw.get("apply"), draw.get("displayed"))
    return inputs, commits, list(attempts.values())


def observe(start, before, frames, matches, period, *, superseded=False, require_final=True):
    """The upper end is an observed match. Neither the lower end nor a midpoint is a presentation timestamp."""
    if before is None or not frames:
        return {"status": "missing"}
    initial = None if before.get("missing") else matches(before)
    if initial is None:
        return {"status": "missing", "missing_samples": [before["id"]]}
    if initial:
        return {"status": "already_matching"}
    missing = []
    first = None
    last_wrong = before
    regression = recovery = None
    stable = None
    distinct = 0
    previous_time = None
    for frame in frames:
        match = None if frame.get("missing") else matches(frame)
        # Idle confirms a previously observed state. It cannot supply a new match or recovery.
        if match is None or (match and frame.get("idle") and stable is None):
            # An unreadable sample is neither evidence against the target nor proof of stability.
            missing.append(frame["id"])
            stable = None
            distinct = 0
        elif match:
            if first is None:
                first = frame
            if regression and recovery is None:
                recovery = frame
            if stable is None or not frame.get("same_as_previous", True):
                stable = frame
                distinct = 1
            elif frame["time"] > previous_time:
                distinct += 1
        else:
            if first is None:
                last_wrong = frame
            elif regression is None:
                regression = frame
            stable = None
            distinct = 0
        previous_time = frame["time"]
    if first is None:
        if missing:
            return {"status": "missing", "missing_samples": missing}
        return {"status": "superseded" if superseded else "wrong", "last_sample": frames[-1]["id"]}
    result = dict(status="matched",
                  sample=first["id"], previous_sample=last_wrong["id"], time=first["time"],
                  lower_ms=delta(start, max(last_wrong["time"], start)), upper_ms=delta(start, first["time"]))
    if "image" in first:
        result["image"] = first["image"]
    if missing:
        result["missing_samples"] = missing
    if period:
        result["missed_refreshes"] = [max(0, math.ceil(result[k] / period) - 1) for k in ("lower_ms", "upper_ms")]
    if require_final:
        if regression:
            result.update(status="regressed", regression_sample=regression["id"], regression_observation=regression)
            if stable:
                result["recovered_sample"] = recovery["id"]
        elif distinct < 3:
            result["status"] = "missing" if stable is None else "unsettled"
        if distinct >= 3:
            result.update(settled_sample=stable["id"], settled_ms=delta(start, stable["time"]))
    return result


def frame_events(out):
    raw = json.loads((out / "events.json").read_text())
    for entry in raw:
        name, values = next(iter(entry["event"].items()))
        yield dict(kind=name, t=entry["t"], **values)


def write_lines(path, records):
    with path.open("w") as f:
        for record in records:
            print(json.dumps(record, separators=(",", ":")), file=f)


def near(rgb, color, tolerance=6):
    return np.max(np.abs(rgb.astype(np.int16) - color), axis=-1) <= tolerance


class Pixels:
    """Fixed Frappé fixture. Calibrate against the untouched window, never the end of a measured action."""

    def __init__(self, first, window, *, wrapped=False, cursor_color=None):
        x, y = window["origin"]
        cw, rh = window["cell"]
        self.x = round(x)
        self.y = round(y)
        self.cw, self.rh = cw, rh
        # Sample above the glyphs, not on their antialiased edges. Check every visible line for stale paint.
        centers = (x + (np.arange(window["cols"]) + .5) * cw).astype(int)
        centers = centers[centers < window["width"]]
        self.rows = (y + (np.arange(window["rows"]) + .11) * rh).astype(int)
        # The logical grid includes columns covered by the gutter inset. Find the last painted cell
        # from the initial cursor-line fill, independently of any later linewise selection.
        painted = np.flatnonzero(near(first[self.rows[0], centers], [65, 69, 89]))
        if not len(painted):
            raise ValueError("No cursor-line fill in the initial window")
        self.cols = centers[:painted[-1] + 1]
        self.accent = (first[self.rows[0], self.cols[0]] if cursor_color is None else cursor_color).astype(int)
        self.normal = self.pill(first).astype(int)
        self.drawer = self.tray(first).astype(int)
        # Include the full gutter of both fixtures and the last two digits of each text label.
        end = len("row_00000" if wrapped else "000")
        self.digit_cols = np.r_[10:54, round(x + (end - 2) * cw):round(x + end * cw)]
        self.starts = self.y + np.rint(np.arange(18) * rh).astype(int)
        reference_rows = self.starts[np.arange(10)[:, None] + np.arange(1, 8)]
        self.reference = self.digits(first, reference_rows)
        self.row_ink = self.column_ink(first, reference_rows)
        self.text = {row: self.text_ink(first, row) for row in range(1, 7)}
        self.glyph = self.tile(first, 0, "000 one two three four five six".index("x"))
        # Exclude the cursor. The third zero, space and following words must move one full cell.
        self.suffix = self.following(first, 0).astype(int)
        if near(self.normal, [140, 170, 238], 14).sum() <= 100 or near(self.accent, [65, 69, 89], 15):
            raise ValueError("No Normal pill or block cursor in the initial window")

    @staticmethod
    def pill(image):
        return image[-25:-7, 16:81]

    @staticmethod
    def tray(image):
        # The numbered file ends at x=518. Three text columns of the drawer extend into this empty area.
        return image[-174:-42:2, 555:910:2]

    def tile(self, image, row, col):
        x = round(self.x + col * self.cw)
        y = round(self.y + row * self.rh)
        return image[y + 4:y + 17, x:x + 8].mean(axis=2).astype(float)

    def following(self, image, shift):
        left = self.x + round(2 * self.cw) + shift
        return image[self.y + 4:self.y + 17, left:left + round(12 * self.cw)]

    def digits(self, image, starts):
        ys = starts[..., None] + np.arange(4, 17)
        return image[ys[..., None], self.digit_cols, 1].astype(np.float32)

    def text_ink(self, image, row):
        y = self.starts[row]
        # Include the line label and first words, excluding both possible Escape caret cells.
        return image[y + 4:y + 17, self.x + round(self.cw):self.x + round(17 * self.cw), 1] > 130

    def column_ink(self, image, starts):
        # Allow pixel snapping within a cell without shifting individual rows to improve their fit.
        ys = starts[..., None] + np.arange(1, 19)
        digits = image[ys[..., None], self.digit_cols, 1].astype(np.float32)
        return np.maximum(digits - 90, 0).sum(-2)

    def rank(self, image):
        # All seven rows move together. Pick one vertical offset for the whole viewport.
        starts = self.starts[1:8] + np.arange(-4, 4)[:, None]
        scores = np.abs(self.reference[:, None] - self.digits(image, starts)).mean((2, 3, 4))
        errors = scores.min(1)
        best = int(np.argmin(errors))
        if errors[best] >= 8 or np.partition(errors, 1)[1] <= errors[best] + 2:
            return None
        expected = self.row_ink[best]
        actual = self.column_ink(image, starts[scores[best].argmin()])
        row_error = np.abs(expected - actual).sum(1)
        return best if np.all(row_error <= .075 * expected.sum(1)) else None

    def read(self, image, case, previous):
        if case in ("open", "dismiss"):
            region = self.tray(image)
            bright = np.max(region - self.drawer, axis=2)
            return dict(drawer_ink=int((bright > 18).sum()), closed=np.array_equal(region, self.drawer),
                        same_as_previous=previous is not None and np.array_equal(region, self.tray(previous)))
        if case == "scroll":
            # Exclude the caret, title bar, modeline and fading scroll indicator.
            region = np.s_[self.y + 30:self.y + 150, 10:self.x + 80, 1]
            return dict(top=self.rank(image), same_as_previous=previous is not None and np.array_equal(image[region], previous[region]))
        cells = image[self.rows[:, None], self.cols]
        cursors = np.argwhere(near(cells, self.accent, 16))
        selection = near(cells, [98, 104, 128], 6)
        ranges = []
        for i in np.where(selection.any(axis=1))[0]:
            cols = np.flatnonzero(selection[i])
            ranges.append([int(i), int(cols[0]), int(cols[-1]), len(cols)])
        pill = self.pill(image)
        blue = near(pill, [140, 170, 238], 14).sum() > 100
        normal = np.abs(self.normal - pill).mean() < 9
        mode = "normal" if normal else "visual" if blue else "insert" if near(pill, [166, 209, 137], 14).sum() > 100 else None
        result = dict(cursor=cursors[0].tolist() if len(cursors) == 1 else None, selection=ranges, columns=len(self.cols), mode=mode)
        if case in ("escape", "drag_escape"):
            row = result["cursor"][0] if result["cursor"] else None
            ref = self.text.get(row)
            result["row_text"] = bool(ref is not None and ref.any() and
                                      np.count_nonzero(self.text_ink(image, row) != ref) <= .2 * ref.sum())
        if case in ("insert_mode", "insert", "normal_mode"):
            tile = self.tile(image, 0, 0)
            result["x_error"] = round(float(np.abs(tile - self.glyph).mean()), 2)
            shift_error = min(np.abs(self.suffix - self.following(image, dx)).mean()
                              for dx in {math.floor(self.cw), math.ceil(self.cw)})
            result["shift_error"] = round(float(shift_error), 2)
            edge = image[self.y + 2:self.y + 18, self.x - 1:self.x + 2]
            result["beam"] = bool(near(edge, self.accent, 45).sum() >= 9 and not len(cursors))
        return result


def requests(action):
    case = action["case"]
    if case == "isolated":
        yield 0, {"cursor": [action["row"], 0]}
    elif case == "held":
        for i in range(action["repeat"] + 1):
            yield i, {"cursor": [i + 1, 0]}
    elif case == "scroll":
        for i in range(1, action["lines"] + 1):
            yield i, {"top": i}
    elif case == "drag":
        start, end = action["from"], action["to"]
        for i in range(1, action["steps"] + 1):
            col = round(start["col"] + i * (end["col"] - start["col"]) / action["steps"])
            yield i, {"range": [start["row"], start["col"], col]}
    elif case == "open" or case == "dismiss":
        yield 0, {"drawer": case == "open", "region": "sampled drawer patch"}
    elif case == "insert_mode":
        yield 0, {"beam": True}
    elif case == "insert":
        yield 0, {"inserted_prefix": "x000 one two"}
    elif case == "normal_mode":
        yield 0, {"cursor": [0, 0]}
    elif case in ("visual", "extend"):
        yield 0, {"lines": [0] if case == "visual" else [0, 1]}
    elif case in ("escape", "drag_escape"):
        cursor = [1, 0] if case == "escape" else [action["row"], 40]
        yield 0, {"selection": [], "cursor": cursor, "row_text": True}
    else:
        raise ValueError(case)


def matches(frame, target):
    if "top" in target and frame["top"] is None:
        return None
    if "range" in target:
        row, left, right = target["range"]
        # The block cursor obscures the final selected character.
        return frame["cursor"] == [row, right] and frame["selection"] == [[row, left, right - 1, right - left]]
    if "lines" in target:
        rows = frame["selection"]
        cursor = [target["lines"][-1], 0]
        width = frame["columns"]
        expected = [[row, int(row == cursor[0]), width - 1, width - int(row == cursor[0])] for row in target["lines"]]
        return frame["cursor"] == cursor and rows == expected
    if "drawer" in target:
        return frame["drawer_ink"] >= 90 if target["drawer"] else frame["closed"]
    if "inserted_prefix" in target:
        return frame["x_error"] < 14 and frame["shift_error"] < 16
    return all(frame[key] == wanted for key, wanted in target.items())


MODES = dict(insert_mode="insert", visual="visual", normal_mode="normal", escape="normal", drag_escape="normal")


def matches_mode(frame, expected):
    """A complete image can still contain an unreadable mode pill."""
    mode = frame.get("mode")
    return None if mode is None else mode == expected


def capture_timeline(events):
    """Keep callback order, with separate indices for capture observations and complete BGRA images."""
    samples = []
    image = None
    count = 0
    for event in events:
        if event["kind"] != "pixels":
            continue
        idle = bool(event["time"] and event["idle"])
        if event["width"]:
            image = count
            count += 1
        elif not idle:
            image = None
        samples.append(dict(id=len(samples), image=image, idle=idle, missing=image is None,
                            time=event["time"], callback=event["t"], status=event["status"]))
    # An untimestamped gap is bounded by its callback and the next ordered display sample.
    # This bound only places missing evidence in the action window. It never times a match.
    limit = math.inf
    for sample in reversed(samples):
        if not sample["time"]:
            sample["time"] = min(limit, sample["callback"])
        if sample["time"] > limit or sample["time"] > sample["callback"] + .001:
            raise ValueError("Invalid sample clock")
        limit = sample["time"]
    return samples


def read_pixels(folder, window, events):
    complete = [e for e in events if e["kind"] == "pixels" and e["width"]]
    if not complete:
        raise ValueError("No complete timestamped ScreenCaptureKit samples")
    w, h = window["width"], window["height"]
    stride = complete[0]["stride"]
    raw = np.memmap(folder / "window.bgra", np.uint8, mode="r")
    if any((s["width"], s["height"], s["stride"]) != (w, h, stride) for s in complete):
        raise ValueError("Capture size or stride changed")
    images = raw.reshape((len(complete), h, stride // 4, 4))[:, :, :w, 2::-1]
    return images, capture_timeline(events)


def observations(images, captures, pixels, case):
    previous = None
    state = None
    for capture in captures:
        if capture["missing"]:
            previous = state = None
            yield capture
            continue
        if not capture["idle"] or state is None:
            image = images[capture["image"]]
            state = pixels.read(image, case, previous)
            previous = image
        frame = dict(capture, **state)
        if capture["idle"]:
            frame["same_as_previous"] = True
        yield frame


def progress(targets, dispatches, frames):
    """Close earlier requests at the first later dispatched state. Never sort away a reversal."""
    closed, regressions = {}, {}
    first_step, first_target = targets[0]
    field = "top" if "top" in first_target else "cursor"
    if "range" in first_target:
        # The press defines the drag anchor even if the last sample still shows the old caret.
        origin = first_target["range"][:2]
    else:
        start = dispatches[first_step]["sent"]
        origin = next((f.get(field) for f in reversed(frames) if f["time"] < start), None)
    furthest = -1
    for index, frame in enumerate(frames):
        if frame.get("missing") or frame.get("idle"):
            continue
        if furthest >= 0 and origin is not None and frame.get(field) == origin:
            regressions.setdefault(furthest, frame)
            continue
        for position, (step, target) in enumerate(targets):
            if dispatches[step]["sent"] > frame["time"]:
                break
            if not matches(frame, target):
                continue
            if position < furthest:
                regressions.setdefault(furthest, frame)
            elif position > furthest:
                for previous in range(max(0, furthest), position):
                    closed[previous] = index + 1
                furthest = position
            break
    return closed, regressions


def sample_action(index, action, dispatches, frames, period, stages_by_input):
    case, run = action["case"], action["run"]
    targets = list(requests(action))
    final = len(targets) - 1
    closed, reversals = progress(targets, dispatches, frames) if final else ({}, {})
    for position, (step, target) in enumerate(targets):
        sent = dispatches[step]["sent"]
        before = next((f for f in reversed(frames) if f["time"] < sent), None)
        stop = closed.get(position, len(frames))
        after = [frames[i] for i in range(stop) if frames[i]["time"] >= sent]
        # A visible caret at the requested endpoint with the wrong range isn't a skipped input.
        painted_wrong_range = "range" in target and any(f.get("cursor") == [target["range"][0], target["range"][2]] for f in after)
        visible = observe(sent, before, after, lambda f: matches(f, target), period,
                          superseded=position in closed and not painted_wrong_range, require_final=position == final)
        if position in reversals:
            frame = reversals[position]
            visible.update(status="regressed", regression_sample=frame["id"], regression_observation=frame)
        record = dict(action=index, case=case, run=run, step=step, requested=target, sent=sent, visible=visible,
                      stages=stages_by_input(dispatches[step], target), status=visible["status"])
        if position == final and after:
            record["last_observation"] = after[-1]
        if position == 0 and case in MODES:
            mode = MODES[case]
            modeline = observe(sent, before, after, lambda f: matches_mode(f, mode), period)
            record.update(requested_mode=mode, modeline=modeline)
            if modeline["status"] != "matched" and record["status"] == "matched":
                record["status"] = "modeline_" + modeline["status"]
            if "time" in visible and "time" in modeline and period:
                gap = (modeline["time"] - visible["time"]) * 1000 / period
                record["modeline_minus_editor_refreshes"] = round(gap, 3)
                record["gap_bounds_refreshes"] = [round((modeline["lower_ms"] - visible["upper_ms"]) / period, 3),
                                                    round((modeline["upper_ms"] - visible["lower_ms"]) / period, 3)]
        if case == "open":
            record["intentional_ms"] = action["delay"]
            if "time" in visible:
                record["beyond_delay_ms"] = visible["upper_ms"] - action["delay"]
                if period:
                    record["missed_after_delay_upper"] = max(0, math.ceil(record["beyond_delay_ms"] / period) - 1)
        if case in ("open", "dismiss") and "time" in visible:
            record["drawer_commit_to_sample_ms"] = delta(record["stages"].get("apply"), visible["time"])
        yield record


def link_stages(dispatch, target, commits, attempts, end, row_height):
    """A sequence proves a key echo. Pointer inputs only have state and time; never reuse the preceding key's echo."""
    start = dispatch["sent"]
    seq = dispatch.get("input")
    result = dict(dispatch)
    if "drawer" in target:
        result["link"] = "state only"
        chosen = None
        previous = {}
        for key, commit in commits.items():
            if "apply" not in commit:
                continue
            if (start <= commit["apply"] < end and commit["drawer"] == target["drawer"]
                    and previous.get(key[0]) == (not target["drawer"])):
                chosen = key
                if seq and commit["input"] == seq:
                    result["link"] = "input sequence"
                break
            previous[key[0]] = commit["drawer"]
    elif seq:
        result["link"] = "input sequence"
        chosen = next((key for key, c in commits.items() if start <= c.get("apply", 0) < end and c.get("input") == seq), None)
    else:
        chosen = None
        result["link"] = "state only"
    if chosen:
        commit = commits[chosen]
        result.update(generation=chosen[0], frame=chosen[1], **{k: v for k, v in commit.items() if k != "input"})
        result["commit_input"] = commit["input"]
        if result["link"] == "input sequence":
            result["beam_transport_and_decode_ms"] = delta(dispatch["enqueue"], commit["begin"])
    if "drawer" in target:
        return result  # Which-key belongs to SwiftUI, not to a Metal drawable.

    def candidate(draw):
        if not (start <= draw["t"] < end and draw.get("displayed")):
            return False
        if seq:
            return (chosen == (draw["generation"], draw["frame"])
                    and ("cursor" not in target or target["cursor"] == [draw["row"], draw["col"]]))
        if "range" in target:
            row, _, col = target["range"]
            return [draw["row"], draw["col"]] == [row, col] and draw.get("mode") == "VISUAL"
        if "top" in target:
            return abs(draw["origin"] + draw["offset"] / row_height - target["top"]) < .15
        return False

    draw = next((draw for draw in attempts if candidate(draw)), None)
    if draw:
        result.update({k: v for k, v in draw.items() if k not in ("kind", "input", "t")})
        result["draw"] = draw["t"]
        result["input_to_drawable_ms"] = delta(start, draw["displayed"])
    return result


def interaction(action, records, frames, dispatches, period):
    """The first sampled progress can skip the first requested state. Count it once, even for a long hold."""
    case = action["case"]
    sent = records[0]["sent"]
    matched = [r for r in records if r["status"] == "matched"]
    result = dict(case=case, run=action["run"], action=records[0]["action"], status=records[-1]["status"])
    failure = next((r for r in records if r["status"] not in ("matched", "superseded")), None)
    if failure:
        result["status"] = failure["status"]
    if not matched or result["status"] != "matched":
        return result
    first = matched[0]["visible"]
    final = records[-1]["visible"]
    times = [r["visible"]["time"] for r in matched]
    result.update(first_sample=first["sample"], first_ms=delta(sent, times[0]), cadence_ms=[delta(a, b) for a, b in zip(times, times[1:])],
                  final_sample=final["settled_sample"], settle_ms=final["settled_ms"])
    if case == "drag":
        before = next((f for f in reversed(frames) if f["time"] < sent), None)
        after = [f for f in frames if f["time"] >= sent]
        mode = observe(sent, before, after, lambda f: matches_mode(f, "visual"), period)
        result.update(modeline=mode, requested_mode="visual", press_to_first_ms=delta(dispatches[0]["sent"], first["time"]))
        if mode["status"] != "matched":
            result["status"] = "modeline_" + mode["status"]
        elif period:
            result["modeline_minus_editor_refreshes"] = round((mode["time"] - first["time"]) * 1000 / period, 3)
    return result


def summarize(records, interactions):
    failed = {g["action"] for g in interactions if g["status"] != "matched"}
    ok = [r for r in records if r["status"] == "matched" and r["action"] not in failed]
    groups = [g for g in interactions if g["status"] == "matched"]
    return dict(counts=dict(Counter(r["status"] for r in records)), actions=dict(Counter(g["status"] for g in interactions)),
                lower_ms=stats(r["visible"]["lower_ms"] for r in ok), upper_ms=stats(r["visible"]["upper_ms"] for r in ok),
                missed_refreshes_upper=stats(r["visible"]["missed_refreshes"][1] for r in ok if "missed_refreshes" in r["visible"]),
                modeline_upper_ms=stats(r["modeline"]["upper_ms"] for r in ok + groups if "modeline" in r),
                modeline_minus_editor_refreshes=stats(r.get("modeline_minus_editor_refreshes") for r in ok + groups),
                beyond_delay_ms=stats(r.get("beyond_delay_ms") for r in ok),
                drawer_commit_to_sample_ms=stats(r.get("drawer_commit_to_sample_ms") for r in ok),
                missed_after_delay_upper=stats(r.get("missed_after_delay_upper") for r in ok),
                first_ms=stats(g["first_ms"] for g in groups), cadence_ms=stats(v for g in groups for v in g["cadence_ms"]),
                settle_ms=stats(g["settle_ms"] for g in groups), drawable_ms=stats(r["stages"].get("input_to_drawable_ms") for r in ok))


def reduce_run(folder):
    events = list(frame_events(folder))
    window = json.loads((folder / "window.json").read_text())
    plan = json.loads((folder / "plan.json").read_text())
    beam = folder / "beam.jsonl"
    spans = [json.loads(line) for line in beam.read_text().splitlines()] if beam.exists() else []
    inputs, commits, draws = stages(events, spans)
    write_lines(folder / "draws.jsonl", draws)
    refreshes = [e["timestamp"] for e in events if e["kind"] == "refresh"]
    period = median(np.diff(refreshes)) * 1000 if len(refreshes) > 1 else None
    summary = dict(window=window, refresh_ms=period, counts=dict(Counter(e["kind"] for e in events)),
                   no_presented_time=sum(not d.get("displayed") for d in draws), beam_spans=len(spans))
    no_pixels = folder.name == "stages_only"
    if not no_pixels:
        images, captures = read_pixels(folder, window, events)
        times = [capture["time"] for capture in captures]
        first = bisect_left(times, inputs[0, 0]["sent"]) - 1
        if first < 0 or captures[first]["missing"]:
            raise ValueError("No usable window sample preceding the first input")
        pixels = Pixels(images[captures[first]["image"]], window, wrapped=folder.name == "wrapped")
        summary["capture_interval_ms"] = stats(np.diff([c["time"] for c in captures if not c["missing"]]) * 1000)
        summary["missing_captures"] = sum(c["missing"] for c in captures)
        summary["capture_status"] = dict(Counter(e["status"] for e in events if e["kind"] == "pixels"))
    samples, groups, drag_stages, control = [], [], [], []
    for index, action in enumerate(plan):
        case = action["case"]
        if case == "reset":
            continue
        start = inputs[index, 0]["sent"]
        end = inputs.get((index + 1, 0), {}).get("sent", events[-1]["t"])
        action_draws = [d for d in draws if start <= d["t"] < end]
        if case == "drag":
            drag_stages.extend(d for d in action_draws if d.get("displayed") and start <= d.get("apply", 0))

        def link(dispatch, target):
            return link_stages(dispatch, target, commits, action_draws, end, window["cell"][1])

        if no_pixels:
            if case == "isolated" and action["run"] > 0:
                control.append(link(inputs[index, 0], {"cursor": [action["row"], 0]}).get("input_to_drawable_ms"))
            continue
        dispatches = {i: d for (j, i), d in inputs.items() if j == index}
        stop = bisect_left(times, end)
        frames = list(observations(images, captures[max(0, bisect_left(times, start) - 1):stop], pixels, case))
        records = list(sample_action(index, action, dispatches, frames, period, link))
        samples.extend(records)
        group = interaction(action, records, frames, dispatches, period)
        if case == "drag":
            # Comparable to a press in a physical trace only if the caret identifies a displayed
            # Normal-mode frame applied before movement. Do not infer the missing presses.
            press = next((d for d in action_draws if d.get("displayed") and start <= d.get("apply", 0) < dispatches[1]["sent"]
                          and d.get("mode") == "NORMAL" and d.get("row") == action["from"]["row"]
                          and d.get("col") == action["from"]["col"]), None)
            group["press"] = None if press is None else dict(
                frame=press["frame"], attempt=press["attempt"], press_to_apply_ms=delta(start, press["apply"]),
                present_to_display_ms=press["present_to_display_ms"])
        groups.append(group)
    if no_pixels:
        summary["isolated_drawable_ms"] = stats(control)
        return summary
    write_lines(folder / "samples.jsonl", samples)
    write_lines(folder / "actions.jsonl", groups)
    summary["drag_drawables"] = {key: stats(d.get(key) for d in drag_stages)
                                 for key in ("wait_draw_ms", "draw_to_present_ms", "present_to_display_ms", "apply_to_display_ms")}
    for section, runs in [("cold", [0]), ("warm", [1, 2, 3]), ("warm1", [1]), ("warm2", [2]), ("warm3", [3])]:
        summary[section] = {}
        for case in sorted({r["case"] for r in samples if r["run"] in runs}):
            summary[section][case] = summarize([r for r in samples if r["case"] == case and r["run"] in runs],
                                               [g for g in groups if g["case"] == case and g["run"] in runs])
    return summary


def report(out):
    result = {name: reduce_run(out / name) for name in ("numbered", "wrapped", "pixels_only", "stages_only") if (out / name).is_dir()}
    result["unavailable"] = [
        "Physical device, OS queue and scanout times. Replay starts at NSWindow.sendEvent.",
        "One-way transport and cross-process clock alignment. BEAM durations overlap frontend round trips.",
        "Pointer and leader key sequence correlation where no sequence was emitted. Their links are by state, not causality.",
        "Exact SwiftUI presentation and pixel-to-drawable identity. Window-server samples bound pixels, independently of Metal presentedTime.",
    ]
    (out / "summary.json").write_text(json.dumps(result, indent=2, allow_nan=False))
    for name, summary in result.items():
        if isinstance(summary, dict):
            for case, values in summary.get("warm" if summary.get("warm") else "cold", {}).items():
                print(name, case, values["counts"], values["upper_ms"])


if __name__ == "__main__":
    import sys
    report(Path(sys.argv[1]))
