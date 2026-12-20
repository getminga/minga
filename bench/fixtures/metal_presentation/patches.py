"""Additional sampled editor comparisons before #5854 removes the private pixel stream."""

from bisect import bisect_left
import hashlib
import json
import os

import visible_response_report as probe


def fingerprint_pixels(folder, expected):
    events = list(probe.frame_events(folder))
    window = json.loads((folder / "window.json").read_text())
    plan = json.loads((folder / "plan.json").read_text())
    exercise = os.environ["METAL_EXERCISE"] == "1"
    if [(e["arm"], e["exercise"]) for e in events if e["kind"] == "experiment"] != [(expected, exercise)]:
        raise ValueError(f"Wrong arm or diagnostic mode: {folder}")
    images, captures = probe.read_pixels(folder, window, events)
    times = [c["time"] for c in captures]
    starts = [e["t"] for e in events if e["kind"] == "input" and e["step"] == 0]
    if len(starts) != len(plan):
        raise ValueError("Incomplete input plan")
    checks = {e["phase"]: e["t"] for e in events if e["kind"] == "checkpoint"}
    x, y = map(round, window["origin"])
    cw, rh = window["cell"]
    # A fixed text + gutter rectangle, not the overlay scrollbar, title bar or chrome.
    crop = images[:, y:y + round(9 * rh), 10:x + round(44 * cw)]
    cached = {}

    def patch(index):
        if index is None:
            return None
        if index not in cached:
            cached[index] = hashlib.sha256(crop[index].tobytes()).hexdigest()
        return cached[index]

    def before(t):
        i = bisect_left(times, t) - 1
        return captures[i]["image"] if i >= 0 else None

    pixels = probe.Pixels(images[before(starts[0])], window, wrapped=folder.name == "wrapped")
    final = []
    faults = {}
    transitions = []
    for action, start, end in zip(plan, starts, starts[1:] + [events[-1]["t"]], strict=True):
        last = before(end)
        final.append(patch(last))
        if fault := action.get("fault"):
            def state(t):
                index = before(t)
                return None if index is None else dict(hash=patch(index), **pixels.read(images[index], "isolated", None))
            faults[fault] = dict(prior=state(start), spontaneous=state(checks[fault]), redraw=state(checks["redraw-" + fault]))
        if action["case"] == "isolated" and not exercise:
            # A complete j/k observation should be either endpoint, not a mixture of the two.
            old, new = patch(before(start)), patch(last)
            complete = [patch(c["image"]) for c in captures[bisect_left(times, start):bisect_left(times, end)]
                        if not c["idle"] and not c["missing"]]
            transitions.append(dict(complete=len(complete), distinct=bool(old and new and old != new),
                                    other=sum(value not in (old, new) for value in complete)))
    return dict(arm=expected, finals=final, isolated=transitions, faults=faults)
