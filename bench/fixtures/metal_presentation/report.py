#!/usr/bin/env python3
"""Offline companion to the #5854 verdict. Usage: report.py tmp/results/direct >tmp/direct-stages.json"""

from bisect import bisect_left, bisect_right
from collections import Counter, defaultdict
import json
from pathlib import Path
from statistics import median
import sys

from run import BENCH

sys.path.insert(0, str(BENCH))
import response_pairs as pairs
import visible_response_report as probe


def opportunity(ticks, sent, shown, period):
    """One-based refresh after dispatch. Missing callbacks and ambiguous phases get no slot."""
    if not shown or shown <= sent:
        return None
    first = bisect_right(ticks, sent)
    slot = bisect_left(ticks, shown - .0001)
    if not first or slot < first or slot == len(ticks) or abs(ticks[slot] - shown) > .0001:
        return None
    if any(abs(ticks[i] - ticks[i-1] - period) > .0001 for i in range(first, slot + 1)):
        return None
    return slot - first + 1


def feedback(draw, callback):
    """Treat a missing or zero callback as unknown, not a presented frame or a pending GPU command."""
    if not draw.get("present"):
        return "no_return"
    if not callback:
        return "no_feedback"
    if draw["drawable"] != callback["drawable"]:
        return "wrong_drawable"
    return "positive" if callback["presented"] > 0 else "zero"


def dispatch_quarter(ticks, sent, period):
    """Bin by remaining time until the first opportunity. Do not infer phase across a gap."""
    i = bisect_right(ticks, sent)
    if not i or i == len(ticks) or abs(ticks[i] - ticks[i-1] - period) > .0001:
        return None
    return min(3, int(4 * (ticks[i] - sent) / period))


def key_outcome(sample, candidates, callbacks):
    """#5850 joins the first positive matching draw, even when the pixel tail is unsettled."""
    stage = sample["stages"]
    if stage.get("displayed"):
        return "positive"
    if "frame" not in stage:
        return "no_echo"
    target = sample["requested"]["cursor"]
    draw = next((d for d in candidates if [d["row"], d["col"]] == target), None)
    if not draw:
        return "no_matching_draw"
    result = feedback(draw, callbacks.get(draw["attempt"]))
    # A later redraw outside this input window cannot rescue a missing response.
    return "outside_window" if result == "positive" else result


def read(folder, arm, pixels):
    events = list(probe.frame_events(folder))
    ticks = [e["timestamp"] for e in events if e["kind"] == "refresh"]
    period = median(b - a for a, b in zip(ticks, ticks[1:]))
    draws = [json.loads(line) for line in (folder / "draws.jsonl").read_text().splitlines()]
    start = next(e["t"] for e in events if e["kind"] == "input")
    by_kind = defaultdict(dict)
    applies = []
    for e in events:
        if e["kind"] == "apply":
            applies.append((e["t"], e["generation"], e["frame"]))
        if "attempt" in e:
            by_kind[e["kind"]][e["attempt"]] = e
        elif "revision" in e:
            by_kind[e["kind"]][e["revision"]] = e
    times = [t for t, _, _ in applies]
    counts = Counter()
    values = defaultdict(list)
    identities, revisions = {}, set()
    candidates = defaultdict(list)
    shown = sorted((d["displayed"], d["attempt"]) for d in draws if d.get("displayed"))
    counts["out_of_order"] = sum(a[1] >= b[1] for a, b in zip(shown, shown[1:]) if b[0] >= start)
    attempts = [d for d in draws if d["t"] >= start]
    for d in attempts:
        n = d["attempt"]
        meta = by_kind["attempt"][n]
        revision = meta["revision"]
        demand = by_kind["demand"][revision]
        counts["draws"] += 1
        counts[meta["route"]] += 1
        counts["reused_revision"] += revision in revisions
        revisions.add(revision)
        if meta["route"] == "early":
            counts["early_without_tick"] += not meta["firstTick"]
            counts["bad_echo"] += demand["source"] != "echo" or not demand["input"] or d.get("input") != demand["input"]
        for k in ("held", "inFlight"):
            values[k].append(meta[k])
        for k in ("wait_draw_ms", "cpu_prep_ms", "render_gpu_ms", "copy_gpu_ms", "draw_to_present_ms", "present_to_display_ms"):
            values[k].append(d.get(k))
        values["demand_to_draw_ms"].append(probe.delta(demand["t"], d["t"]))
        counts["copy"] += "copy_submit" in d
        if a := by_kind["acquire"].get(n):
            values["provider_ms"].append(probe.delta(a["start"], a["t"]))
        identity = (d["generation"], d["frame"])
        candidates[identity].append(d)
        status = feedback(d, by_kind["display"].get(n))
        counts[status] += 1
        if status == "no_return":
            continue
        request = by_kind["request"][n]["t"]
        values["present_call_ms"].append(probe.delta(request, d["present"]))
        values["copy_path_ms"].append(probe.delta(d.get("render_gpu_end"), request) if "copy_submit" in d else None)
        if arm == "link":
            link = by_kind["link"][revision]
            if link["drawable"] != d["drawable"]:
                raise ValueError("Link update and requested drawable differ")
            counts["link_bound"] += 1
            values["link_to_draw_ms"].append(probe.delta(link["t"], d["t"]))
            values["target_lead_ms"].append((link["target"] - link["reference"]) * 1000)
            counts["handoff_after_reference"] += request > link["reference"] + .0001
        if status != "positive":
            continue
        t = d["displayed"]
        # Repeating a frame can be legitimate (local scroll). Neither a projection nor a revision is a pixel hash.
        projection = (d["origin"], d["offset"], d["row"], d["col"])
        if identity in identities:
            previous, route = identities[identity]
            counts["repeated_identity"] += 1
            counts["same_projection"] += previous == projection
            counts["appkit_after_early"] += route == "early" and meta["route"] == "appkit"
        identities[identity] = projection, meta["route"]
        for label, stamp in (("handoff", request), ("display", t)):
            i = bisect_right(times, stamp) - 1
            counts["newer_apply_at_" + label] += i >= 0 and applies[i][1:] != identity
        slot = opportunity(ticks, request, t, period)
        counts[f"request_to_slot_{slot}"] += 1
        # Preserve repeated identities as occupants, not new input responses. Unknown CA acceptance/cutoff.
        i = bisect_left(shown, (t, n))
        if i and abs(shown[i-1][0] + period - t) <= .0001 and shown[i-1][1] < n:
            counts["preceding_slot_occupied"] += 1
        if arm == "link":
            error = t - link["target"]
            values["target_error_ms"].append(error * 1000)
            counts["after_target" if error > .0001 else "before_target" if error < -.0001 else "on_target"] += 1
            counts[f"target_offset_{round(error / period)}"] += 1
    counts["failure"] = sum(e["kind"] == "failure" and e["t"] >= start for e in events)
    counts["incomplete_transition"] = sum(not item["distinct"] for item in pixels["isolated"])
    counts["other_patch"] = sum(item["other"] for item in pixels["isolated"])
    counts["transition_samples"] = sum(item["complete"] for item in pixels["isolated"])
    if (arm == "direct" and counts["copy"]) or not counts[arm if arm in ("early", "link") else "appkit"]:
        raise ValueError(f"Missing path evidence for {arm}")
    checkpoints = {e["phase"]: e for e in events if e["kind"] == "checkpoint"}
    if checkpoints:
        a, b = checkpoints["idle-start"], checkpoints["idle-end"]
        values["idle_cpu_ms"].append((b["cpu"] - a["cpu"]) / 1e6)
        values["idle_seconds"].append(b["t"] - a["t"])
        counts.update("idle_" + e["kind"] for e in events if a["t"] < e["t"] < b["t"])
        counts["checkpoint_pending"] = sum(bool(e["held"] or e["inFlight"]) for e in checkpoints.values())
    slots = {}
    for line in (folder / "samples.jsonl").read_text().splitlines():
        sample = json.loads(line)
        stage = sample["stages"]
        if sample["run"] == 0 or sample["case"] in ("open", "dismiss"):
            continue
        case = sample["case"]
        values[case + "_feedback_ms"].append(stage.get("input_to_drawable_ms"))
        if case == "isolated":
            identity = stage.get("generation"), stage.get("frame")
            result = key_outcome(sample, candidates.get(identity, ()), by_kind["display"])
            counts["isolated_" + result] += 1
            if "upper_ms" in sample["visible"]:
                values["isolated_first_patch_including_unsettled_ms"].append(sample["visible"]["upper_ms"])
        if stage["link"] == "input sequence" or case == "isolated":
            slot = opportunity(ticks, sample["sent"], stage.get("displayed"), period)
            quarter = dispatch_quarter(ticks, sample["sent"], period)
            slots[sample["action"], sample["step"], case] = slot, quarter
            if stage.get("displayed"):
                counts[f"{case}_slot_{slot if slot else 'ambiguous'}"] += 1
    for line in (folder / "actions.jsonl").read_text().splitlines():
        action = json.loads(line)
        if action["run"] and action["status"] == "matched":
            values[action["case"] + "_cadence_ms"].extend(action["cadence_ms"])
            values[action["case"] + "_settle_ms"].append(action["settle_ms"])
    return counts, values, slots


def report(path):
    manifest = json.loads((path / "pairs.json").read_text())
    diagnostic = manifest["diagnostic"]
    fixtures = ("numbered",) if diagnostic else ("numbered", "wrapped")
    if not diagnostic and list(manifest["runs"]) != list(pairs.schedule(manifest["pairs"])):
        raise ValueError("Incomplete alternating pairs")
    result = {}
    for fixture in fixtures:
        sides = defaultdict(Counter)
        stats = defaultdict(lambda: defaultdict(list))
        slots, finals = {}, {}
        for run, receipt in manifest["runs"].items():
            folder = path / run
            side = run.split("-")[0]
            if not diagnostic and pairs.receipt(folder) != receipt:
                raise ValueError(f"Changed receipt: {run}")
            arm = manifest["arm"] if side == "head" else "base"
            pixels = json.loads((folder / "environment.json").read_text())["metal"][fixture]
            if pixels["arm"] != arm:
                raise ValueError("Wrong arm")
            counts, values, slots[run] = read(folder / fixture, arm, pixels)
            sides[side].update(counts)
            finals[run] = pixels["finals"]
            for k, series in values.items():
                stats[side][k].extend(series)
            if diagnostic:
                result["faults"] = pixels["faults"]
        result[fixture] = {side: dict(counts=counts, measurements={k: probe.stats(v) for k, v in stats[side].items()})
                           for side, counts in sides.items()}
        if not diagnostic:
            changes = defaultdict(Counter)
            for i in range(1, manifest["pairs"] + 1):
                base, head = f"base-{i}", f"head-{i}"
                for key in slots[base].keys() | slots[head].keys():
                    a, qa = slots[base].get(key, (None, None))
                    b, qb = slots[head].get(key, (None, None))
                    transition = f"{a}->{b}" if a and b else "unresolved"
                    changes[key[2]][transition] += 1
                    if qa is not None and qa == qb:
                        changes[key[2] + "_same_quarter"][transition] += 1
                for a, b in zip(finals[base], finals[head], strict=True):
                    changes["patches"]["missing" if not a or not b else "same" if a == b else "different"] += 1
            result[fixture]["paired"] = changes
    return result


if __name__ == "__main__":
    print(json.dumps(report(Path(sys.argv[1])), indent=2, allow_nan=False))
