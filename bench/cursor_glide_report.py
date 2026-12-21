"""Timestamped cursor, text, selection and chrome probes for cursor_glide.py."""

from bisect import bisect_left
from collections import Counter, defaultdict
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
        patch = position(image)
        for other, (_, reference) in self.references.items():
            if (other == target) != np.array_equal(patch, reference):
                raise ValueError(f"Ambiguous position calibration at {target} vs {other}")
        self.references[target] = box, patch

    def read(self, image, case, target):
        p = self.pixels
        row = target[0]
        box = caret_box(image[self.crop], p.accent, case == "insert")
        if case == "insert":
            # The beam can obscure the new x. Compare only its unobscured
            # columns and independently verify the shift of the entire suffix.
            tile = p.tile(image, 0, 0)
            visible = np.ones(tile.shape[1], dtype=bool)
            if box:
                visible[max(0, box[0] - 2):max(0, box[2] - 1)] = False
            error = np.abs(tile[:, visible] - p.glyph[:, visible]).mean() if visible.sum() >= 5 else 255
            changed = bool(error < 14 and p.read(image, case, None)["shift_error"] < 16)
        elif case == "extend":
            # Exclude only the column under the travelling block. Check both
            # linewise extents and every other visible row for leftover paint.
            selection = response.near(image[p.rows[:, None], p.cols[1:]], [98, 104, 128])
            changed = bool(selection[:2].all() and not selection[2:].any())
        else:
            fill = response.near(image[p.rows, p.cols[12]], [65, 69, 89])
            changed = bool(fill[row] and fill.sum() == 1)
        return dict(box=box, changed=changed, position=np.array_equal(position(image), self.references[target][1]))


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


def reduce_run(folder, source, movie=None):
    window = json.loads((folder / "window.json").read_text())
    plan = json.loads((folder / "plan.json").read_text())
    events = list(response.frame_events(folder))
    inputs, _, draws = response.stages(events, [])
    response.write_lines(folder / "draws.jsonl", draws)
    period = median(np.diff([e["timestamp"] for e in events if e["kind"] == "refresh"])) * 1000
    images, captures = response.read_pixels(folder, window, events)
    times = [c["time"] for c in captures]
    start = bisect_left(times, inputs[1, 0]["sent"]) - 1
    if start < 0 or captures[start]["missing"]:
        raise ValueError("No initial foreground cursor")
    probe = Probe(images[captures[start]["image"]], window, source)
    records = []
    warm_start = None
    for index, action in enumerate(plan):
        case = action["case"]
        if case in ("reset", "visual", "insert_mode", "playback") or (case == "outward" and action["run"]):
            continue
        target = action["row"], action.get("col", 0)
        first = inputs[index, 1 if case == "jump" else 0]["sent"]
        dispatch = inputs[index, action.get("repeat", len(action["keys"]) - 1)]
        last = dispatch["sent"]
        end = inputs.get((index + 1, 0), {}).get("sent", events[-1]["t"])
        samples = captures[bisect_left(times, first) - 1:bisect_left(times, end)]
        if not action["run"]:
            probe.calibrate(images[samples[-1]["image"]], case, target)
            continue
        warm_start = warm_start or first
        frames = []
        state = None
        for sample in samples:
            if sample["missing"]:
                frames.append(dict(sample, box=None))
                state = None
                continue
            if not sample["idle"] or state is None:
                state = probe.read(images[sample["image"]], case, target)
            frames.append(dict(sample, **state))
        goal = probe.references[target][0]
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
            prior = captures[bisect_left(times, outward["sent"]):bisect_left(times, first) - 1]
            history = [dict(s, box=None if s["missing"] else caret_box(images[s["image"]][probe.crop], probe.pixels.accent))
                       for s in prior]
            qualify_reversal(result, dict(outward, target=destination), inputs[index, 0], draws,
                             history + frames, probe.references[destination][0], window)
        records.append(result)
    if movie:
        video(movie, images, captures, warm_start - .08, first + .25, period)
    response.write_lines(folder / "samples.jsonl", records)
    summary = dict(refresh_ms=period, counts=Counter(r["status"] for r in records), expected=len(records),
                   blink=blink, missing_captures=sum(c["missing"] for c in captures),
                   cases=group(records))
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
