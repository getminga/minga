"""Measure isolated one-row gestures with the #5854 controls and latency rules.

Prepare both clean trees with bench/response_pairs.py --prepare. From the
instrumented base run this script with --out tmp/control, record its printed
pin and verdict, then --out tmp/trial --head PATH --controls tmp/control --pin PIN.
Use --sample 40 or --sample 100 with --out for a single fit/probe check only.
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

CONFIG = replay.CONFIG.replace(":font_size, 14", ":font_size, 7").replace(":wrap, true", ":wrap, false")
ROWS = (40, 100)


def plan():
    for run in range(4):
        count = 17 if run else 1
        for step in (1, -1):
            for _ in range(count):
                yield dict(action="scroll", case="scroll", run=run, lines=step, intervalMs=16, pause=200)


def capture(folder, rows):
    replay.DRIVE["install_exit_signals"]()
    replay.capture(folder, source=True, actions=list(plan()), config_text=CONFIG,
                   gtk_env=dict(MINGA_GUI_RENDERER=str(replay.APP), MINGA_GUTTER_ROWS=str(rows)))


def ranks(images, captures, window, start):
    """Compare the gutter and row labels together at one shared vertical offset.

    The first window contains every strip needed for ranks 0..17. Stay clear of
    cursor emphasis, the scrollbar and the bottom edge, even at 40 rows.
    """
    x, y = map(round, window["origin"])
    cw, pitch = window["cell"]
    require(int(pitch) == pitch, "Need an integral row pitch")
    pitch = int(pitch)
    first = next(c for c in reversed(captures) if c["time"] < start and not c["missing"])
    columns = np.r_[6:x - 14, x + round(4 * cw):x + round(9 * cw)]
    strips = images[:, :, :, 1][:, :, columns]
    base = strips[first["image"]].astype(np.float32)
    lines = y + np.arange(4 * pitch, 17 * pitch)
    reference = base[lines + np.arange(18)[:, None] * pitch]
    digits = x - 20
    require(np.ptp(reference[:, :, :digits]) > 20, "Blank number column")
    previous = None
    for c in captures:
        if c["missing"]:
            previous = None
            yield c
            continue
        if not c["idle"]:
            strip = strips[c["image"]]
            # The whole-point wheel steps overshoot/undershoot by one point.
            sample = strip[lines + np.arange(-2, 3)[:, None]]
            diff = np.abs(reference[:, None] - sample)
            errors = diff.mean(axis=(2, 3))
            rank, shift = np.unravel_index(errors.argmin(), errors.shape)
            matched = True
            for part in (diff[:, :, :, :digits], diff[:, :, :, digits:]):
                scores = part.mean(axis=(2, 3))
                other = np.partition(scores.min(axis=1), 1)[1]
                matched &= scores[rank, shift] < 5 and other > scores[rank, shift] + .5
            current = strip[lines]
            same = previous is not None and np.array_equal(previous, current)
            previous = current
            top = int(rank) if matched else None
        else:
            same = True
        yield dict(c, top=top, same_as_previous=same)


def reduce_window(folder, rows, settings):
    window = json.loads((folder / "window.json").read_text())
    require(window["rows"] == rows and window["totalLines"] == window["visualRows"] == 10_000 and window["foreground"],
            f"Wrong foreground fixture: {window}")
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
    for draw in draws:
        draw["atlas"] = atlas.get(draw["attempt"])
        require(not draw.get("render_submit") or draw["atlas"], "Missing renderer counters")
    probe.write_lines(folder / "draws.jsonl", draws)
    images, captures = probe.read_pixels(folder, window, events)
    timeline = list(ranks(images, captures, window, inputs[0, 0]["sent"]))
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
        visible = probe.observe(start, before, frames,
                                lambda c: None if c["top"] is None else c["top"] == top, period)
        target = dict(top=top)
        record = dict(sent=start, requested=target, visible=visible, last_observation=frames[-1] if frames else None)
        group = dict(status=visible["status"], first_sample=visible.get("sample"), first_ms=visible.get("upper_ms"))
        result = budgets.observations(action, [record], group, period, captures)["editor"]
        cells[f"{rows}/{phase}/scroll/editor"].append(dict(action=i, **result))
        linked = probe.link_stages(inputs[i, 1], target, commits, draws, end, window["cell"][1])
        work = [d for d in draws if start <= d["t"] < end]
        records.append(dict(action=i, phase=phase, **record, **result, metal_ms=linked.get("input_to_drawable_ms"),
                            draws=[d["attempt"] for d in work]))
    probe.write_lines(folder / "samples.jsonl", records)
    ledger = dict(**budgets.work(events), missing_captures=sum(c["missing"] for c in captures),
                  no_presented_time=sum(not d.get("displayed") for d in draws), refresh_ms=period)
    return cells, ledger, events[0]["t"], events[-1]["t"]


def receipt(folder):
    return pairs.fingerprint(folder / str(rows) / file for rows in ROWS for file in
                             ("plan.json", "window.json", "events.json", "draws.jsonl", "samples.jsonl"))


def desktop_guard():
    idle = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics").CGEventSourceSecondsSinceLastEventType
    idle.restype = ctypes.c_double
    time.sleep(1)
    start = time.monotonic()

    def check():
        if min(idle(1, event) for event in pairs.HID_INPUTS) < time.monotonic() - start:
            raise InterruptedError("Physical input during replay")
    return check


def collect(root, folder, rows, check):
    check()
    with subprocess.Popen([sys.executable, "bench/gutter_response.py", "--out", str(folder), "--capture", str(rows)], cwd=root) as p:
        try:
            while True:
                check()
                try:
                    status = p.wait(timeout=.1)
                    break
                except subprocess.TimeoutExpired:
                    pass
            require(status == 0, f"Interrupted or incomplete capture in {folder}")
            check()
        finally:
            if p.poll() is None:
                p.terminate()
                p.wait()


def run(out, head=None, controls=None, pin=None):
    base = replay.ROOT
    def ruler(root):
        return (pairs.ruler(root), pairs.fingerprint([root / "bench/gutter_response.py"]))
    builds = {}
    for side, root in (("base", base), ("head", head or base)):
        require(ruler(root) == ruler(base), "Mismatched ruler")
        build = replay.verified_build(root / replay.APP.relative_to(base), root / replay.RECEIPT.relative_to(base))
        pairs.verify(root, build)
        builds[side] = build
    settings = dict(displays=pairs.displays(), config=CONFIG, ruler=list(ruler(base)), system=platform.platform(),
                    fixture=hashlib.sha256(replay.fixture(True).encode()).hexdigest())
    data = dict(settings=settings, builds=builds, receipts={}, interruptions=[], runs={}, work={}, periods=[])
    if head:
        require(pairs.fingerprint([controls / "pairs.json"]) == pin, "Mismatched control pin")
        baseline = json.loads((controls / "pairs.json").read_text())
        require(baseline["builds"]["head"] == baseline["builds"]["base"] == builds["base"] and
                list(baseline["runs"]) == list(pairs.schedule(3)), "Different or incomplete controls")
        for name, digest in baseline["receipts"].items():
            require(digest == receipt(controls / name), "Changed control receipt")
    out.mkdir(mode=0o700, parents=True)
    check = desktop_guard()
    previous = 0
    for name in pairs.schedule(3):
        side = name.split("-")[0]
        root = head if side == "head" and head else base
        runs, work = {}, {}
        for rows in ROWS:
            print(name, rows, flush=True)
            folder = out / name / str(rows)
            folder.parent.mkdir(exist_ok=True)
            pairs.verify(root, builds[side])
            require(pairs.displays() == settings["displays"], "Display changed")
            collect(root, folder, rows, check)
            pairs.verify(root, builds[side])
            cells, counters, start, end = reduce_window(folder, rows, settings)
            require(start > previous and end > start, "Reused or out-of-order capture")
            previous = end
            runs.update(cells)
            work[str(rows)] = counters
            data["periods"].append(counters["refresh_ms"])
            (folder / "window.bgra").unlink()
        data["runs"][name] = runs
        data["work"][name] = work
        data["receipts"][name] = receipt(out / name)
    check()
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
    parser.add_argument("--capture", type=int, choices=ROWS, help=argparse.SUPPRESS)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--head", type=Path)
    parser.add_argument("--controls", type=Path)
    parser.add_argument("--pin")
    args = parser.parse_args()
    if args.capture:
        capture(args.out.resolve(), args.capture)
    elif args.sample:
        folder = args.out.resolve()
        collect(replay.ROOT, folder, args.sample, desktop_guard())
        cells, counters, *_ = reduce_window(folder, args.sample, {})
        print(counters, {key: budgets.describe(items) for key, items in cells.items()})
        (folder / "window.bgra").unlink()
    else:
        require(bool(args.head) == bool(args.controls) == bool(args.pin), "Provide --head, --controls and --pin together")
        sys.exit(run(args.out.resolve(), args.head.resolve() if args.head else None, args.controls, args.pin))
