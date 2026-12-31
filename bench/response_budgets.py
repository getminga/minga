#!/usr/bin/env python3
"""Calibrate with unchanged --controls, then compare --pairs against those controls with --pin."""

import argparse
from bisect import bisect_right
from collections import Counter, defaultdict
import hashlib
import json
import math
import os
from pathlib import Path
from statistics import median

import response_pairs
import visible_response as replay
import visible_response_report as probe

PASS, INSUFFICIENT, REGRESSION = "pass", "insufficient-evidence", "regression"
EXIT = {PASS: 0, REGRESSION: 1, INSUFFICIENT: 2}
SURFACES = {
    "typing": ("insert_mode", "insert", "normal_mode"),
    "navigation": ("isolated", "held"),
    "selection": ("visual", "extend", "escape", "drag", "drag_escape"),
    "scrolling": ("scroll",),
    "Which-key": ("open", "dismiss"),
}
PERIOD_TOLERANCE = .02
TAIL_MIN = 100
MAX_INTERVAL_PERIODS = 1.5  # Nearest refresh count: jitter is allowed, an unresolved second refresh isn't.
TIMING_GAP = "gap before first matching window sample"
PHASE_TOLERANCE = .025  # Only accept the same side of the planned dispatch boundary.
WRONG = {"wrong", "wrong final pixels", "regressed", "superseded"}
BAD_EVIDENCE = (OSError, ValueError, TypeError, KeyError, IndexError, StopIteration)


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def verdict(statuses):
    statuses = set(statuses)
    if REGRESSION in statuses:
        return REGRESSION
    return PASS if statuses == {PASS} else INSUFFICIENT


def work(events):
    """Identity at draw start, not at eventual presentation. GPU completion is not scanout."""
    latest = None
    pending = set()
    stale = failed = peak = attempts = 0
    for event in events:
        kind = event["kind"]
        if kind == "apply":
            latest = event["generation"], event["frame"]
        elif kind == "draw":
            attempts += 1
            stale += latest is not None and (event["generation"], event["frame"]) != latest
        elif kind == "submit":
            pending.add((event["attempt"], event["copy"]))
            peak = max(peak, len(pending))
        elif kind == "gpu":
            pending.remove((event["attempt"], event["copy"]))
            failed += not event["completed"]
    require(latest and attempts and peak, "Missing stage trace")
    return dict(draws=attempts, stale_draws=stale, peak_outstanding_gpu=peak,
                outstanding_gpu_at_end=len(pending), failed_gpu=failed)


def capture_bounds(start, first, captures, period):
    """Bound when an earlier match could have gone unseen, including across dispatch."""
    widest = 0
    earliest = captures[first]["time"]
    for i in range(first, -1, -1):
        current = captures[i]
        if current["time"] <= start:
            break
        if current["missing"] or i == 0 or captures[i - 1]["missing"]:
            return None, None
        previous = captures[i - 1]["time"]
        interval = (current["time"] - previous) * 1000
        widest = max(widest, interval)
        if interval >= MAX_INTERVAL_PERIODS * period:
            earliest = max(start, previous)
    return widest, probe.delta(start, earliest)


def observations(action, rows, group, period, captures):
    """One first response per action, even if several steps were superseded."""
    case = action["case"]
    final = rows[-1]
    last = final.get("last_observation")
    start = rows[0]["sent"]
    mode = "visual" if case == "drag" else probe.MODES.get(case)
    editor = "drawer" if case in ("open", "dismiss") else "editor"
    first = next((r["visible"] for r in rows if r["visible"]["status"] == "matched"), None)
    failed = [r["visible"]["status"] for r in rows[:-1] if r["visible"]["status"] not in ("matched", "superseded")]
    failed.append(final["visible"]["status"])
    problem = next((s for s in failed if s in WRONG), failed[0])
    result = {}
    for endpoint in ([editor, "modeline"] if mode else [editor]):
        if endpoint == "modeline":
            source = group if case == "drag" else final
            sample = source.get("modeline", {})
            status = sample.get("status", "missing")
            require(not sample or source.get("requested_mode") == mode, "Missing or different modeline target")
            matches = last and probe.matches_mode(last, mode)
        else:
            sample = first or {}
            status = problem
            matches = last and not last.get("missing") and probe.matches(last, final["requested"])
        if status not in WRONG and last and not last.get("missing") and matches is False:
            status = "wrong final pixels"
        if status == "matched":
            if not last or last.get("missing") or matches is None:
                status = "missing final observation"
            elif "settled_sample" not in (sample if endpoint == "modeline" else final["visible"]):
                status = "missing stable tail"
            elif sample.get("missing_samples"):
                status = "gap in observation"
        if status != "matched":
            result[endpoint] = dict(status=status)
            continue
        ms = probe.delta(start, sample["time"])
        capture = captures[sample["sample"]]
        settled = (sample if endpoint == "modeline" else final["visible"])["settled_sample"]
        require(ms is not None and not capture["idle"] and not capture["missing"] and capture["time"] == sample["time"]
                and capture["image"] == sample["image"] and 0 <= sample["sample"] <= settled <= last["id"]
                and captures[last["id"]]["time"] == last["time"], "Invalid first or final window sample")
        tail = captures[settled:last["id"] + 1]
        require(not any(c["missing"] for c in tail) and len({c["time"] for c in tail}) >= 3, "Incomplete stable tail")
        if endpoint != "modeline" and group["status"] == "matched":
            require(group["first_sample"] == sample["sample"] and group["first_ms"] == ms, "Different first-response endpoint")
        lost = max(0, math.ceil((ms - action.get("delay", 0)) / period) - 1)
        interval, earliest = capture_bounds(start, sample["sample"], captures, period)
        if interval is None or interval >= MAX_INTERVAL_PERIODS * period:
            status = TIMING_GAP
        result[endpoint] = dict(status=status, ms=ms, missed=lost, refreshes=ms / period, widest_interval_ms=interval)
        if status == TIMING_GAP and earliest is not None:
            result[endpoint]["earliest_ms"] = earliest
        if "delay" in action:
            result[endpoint]["beyond_delay_ms"] = ms - action["delay"]
    if mode and all(item["status"] == "matched" for item in result.values()):
        result["modeline"]["skew_refreshes"] = (result["modeline"]["ms"] - result[editor]["ms"]) / period
    return result


def _on_refresh_grid(ticks, target, phase, period):
    """A skipped callback is usable only if both ticks and the target agree on the same refresh grid."""
    right = bisect_right(ticks, target)
    if right == 0 or right == len(ticks):
        return False
    span = (ticks[right] - ticks[right - 1]) * 1000 / period
    cycles = round(span)
    if cycles < 1 or abs(span - cycles) > PHASE_TOLERANCE:
        return False
    before = (target - ticks[right - 1]) * 1000 / period
    expected = round(before - phase) + phase
    return (0 < expected < cycles and abs(before - expected) <= PHASE_TOLERANCE
            and abs((span - before) - (cycles - expected)) <= PHASE_TOLERANCE)


def actions(plan, samples, groups, inputs, period, captures, ticks, targets):
    cells = defaultdict(list)
    steps = Counter()
    for index, action in enumerate(plan):
        case, run = action["case"], action["run"]
        if case == "reset":
            continue
        key = f"{'warm' if run else 'cold'}/{case}"
        group = next(groups)
        rows = []
        for step, target in probe.requests(action):
            record = next(samples)
            require((record["action"], record["case"], record["run"], record["step"], record["requested"], record["sent"]) ==
                    (index, case, run, step, target, inputs[index, step]), f"Missing or changed {key} input {index}:{step}")
            rows.append(record)
            steps[record["status"]] += 1
        require((group["action"], group["case"], group["run"]) == (index, case, run), f"Missing {key} action {index}")
        endpoints = observations(action, rows, group, period, captures)
        # Sampling uncertainty never excuses a contradictory success or failure receipt.
        if all(obs["status"] in ("matched", TIMING_GAP) for obs in endpoints.values()):
            require(group["status"] == "matched" and all(row["status"] == row["visible"]["status"] for row in rows)
                    and group["final_sample"] == rows[-1]["visible"]["settled_sample"]
                    and group["settle_ms"] == rows[-1]["visible"]["settled_ms"], f"Inconsistent {case} outcome at {index}")

        # Bracket the scheduled instant, not the dispatch. A whole refresh late must not wrap back to zero.
        target = targets[index]
        aligned = _on_refresh_grid(ticks, target, action["phase"], period)
        error = (rows[0]["sent"] - target) * 1000 / period
        for endpoint, obs in endpoints.items():
            cells[f"{key}/{endpoint}"].append(dict(action=index, phase_error_periods=error, target_bracketed=aligned, **obs))
    require(next(samples, None) is None and next(groups, None) is None, "Unexpected actions or observations")
    return cells, steps


def dispatch_count(action):
    if action["case"] == "reset":
        return len(action["keys"])
    if action["action"] == "key":
        return action.get("repeat", 0) + 1
    # The pointer press/release or scroll begin/end bracket the measured movement.
    return (action["steps"] if action["action"] == "drag" else action["lines"]) + 2


def read_run(folder, settings, previous, periods):
    info = json.loads((folder / "environment.json").read_text())
    build = info["rendererBuild"]
    require(info["checkout"] == build["commit"] and len(build["sha256"]) > 1 and not info["smoke"]
            and info["input"] == "synthetic AppKit NSWindow.sendEvent, US keys and precise point deltas"
            and info["build"] == "Release, MINGA_VISIBLE_RESPONSE; source BEAM" and info["config"] == replay.CONFIG,
            f"Need a matching full traced Release build and profile: {folder.name}")
    require(build.get("beam", {}).get("mix_env") == "dev" and build["beam"].get("sha256"),
            "Missing compiled dev BEAM identity; run --prepare")
    for field in ("model", "chip", "macOS", "build", "config", "input", "fixtures"):
        require(settings.setdefault(field, info[field]) == info[field], f"Incompatible {field}")
    expected_mode = None
    if "raw" in settings:
        raw = settings["raw"]
        expected_mode = "raw" if raw else "stream"
        require(info.get("pixelMode") == expected_mode and info.get("rawRecording") is raw,
                f"Incompatible capture mode in {folder.name}")
    summary = json.loads((folder / "summary.json").read_text())
    measurements, counters = {}, {}
    for name in response_pairs.FIXTURES:
        directory = folder / name
        wrapped = name == "wrapped"
        if expected_mode is not None:
            evidence = summary[name].get("evidence")
            require(isinstance(evidence, dict) and evidence.get("mode") == expected_mode
                    and evidence.get("raw_recording") is settings["raw"],
                    f"Mismatched {name} evidence mode in {folder.name}")
        plan = json.loads((directory / "plan.json").read_text())
        pair = int(folder.name.split("-")[1])
        require(plan == list(replay.paired_plan(wrapped, pair)) and info["fixtures"][name] == hashlib.sha256(replay.fixture(wrapped).encode()).hexdigest(),
                f"Different {name} plan or fixture")
        window = json.loads((directory / "window.json").read_text())
        require(window == summary[name]["window"] and window["foreground"] and window["totalLines"] == (10000 if wrapped else 200),
                f"Invalid {name} foreground fixture")
        clock = window.pop("hostMinusCASeconds")
        require(max(map(abs, clock)) < .001 and settings.setdefault(name, window) == window, f"Different {name} window, display, power or clock")
        events = list(probe.frame_events(directory))
        require(previous < events[0]["t"] and Counter(e["kind"] for e in events) == summary[name]["counts"],
                f"Missing, reused or out-of-order events in {directory}")
        previous = events[-1]["t"]
        ticks = [e["timestamp"] for e in events if e["kind"] == "refresh"]
        period = median((b - a) * 1000 for a, b in zip(ticks, ticks[1:]))
        require(len(ticks) >= 100 and all(b > a for a, b in zip(ticks, ticks[1:]))
                and math.isclose(period, summary[name]["refresh_ms"]), "Missing or unordered measured refresh")
        periods.append(period)
        inputs = {(e["action"], e["step"]): e["t"] for e in events if e["kind"] == "input"}
        dispatched = [(e["action"], e["step"]) for e in events if e["kind"] == "dispatched"]
        require(len(inputs) == summary[name]["counts"]["input"] and list(inputs) == dispatched and
                dispatched == [(i, step) for i, action in enumerate(plan) for step in range(dispatch_count(action))],
                f"Incomplete dispatches in {directory}")
        scheduled = [e for e in events if e["kind"] == "scheduled"]
        require([e["action"] for e in scheduled] == [i for i, action in enumerate(plan) if action["case"] != "reset"]
                and all(e["t"] <= inputs[e["action"], 0] and e["t"] < e["target"] for e in scheduled),
                f"Missing or inconsistent dispatch targets in {directory}")
        targets = {e["action"]: e["target"] for e in scheduled}
        with (directory / "samples.jsonl").open() as samples, (directory / "actions.jsonl").open() as groups:
            cells, steps = actions(plan, map(json.loads, samples), map(json.loads, groups), inputs, period, probe.capture_timeline(events), ticks, targets)
        measurements.update({f"{name}/{key}": values for key, values in cells.items()})
        duration = previous - events[0]["t"]
        require(duration > 0, "Missing observation interval")
        ledger = work(events)
        counters[name] = dict(**ledger, steps=steps, missing_captures=summary[name]["missing_captures"],
                              no_presented_time=summary[name]["no_presented_time"], refresh_ms=period,
                              trace_seconds=duration, draws_per_second=ledger["draws"] / duration)
    return build, measurements, counters, previous


def read_pairs(path, controls):
    manifest = json.loads((path / "pairs.json").read_text())
    screen = manifest["displays"]
    require(isinstance(screen, dict) and screen.get("count") == 1 and screen.get("sha256"), "Need one identified display")
    require(manifest["controls"] is controls and manifest["ruler"] == response_pairs.ruler(replay.ROOT),
            "Different display, probe or control role")
    order = list(response_pairs.schedule(manifest["pairs"]))
    require(list(manifest["runs"]) == order, "Expected complete alternating AB/BA pairs")
    raw = manifest.get("raw")
    require(isinstance(raw, bool), "Missing capture mode in pairs manifest")
    settings = dict(displays=manifest["displays"], pairs=manifest["pairs"], ruler=manifest["ruler"], raw=raw)
    builds, runs, counters, periods = {}, {}, {}, []
    previous = 0
    for name in order:
        folder = path / name
        require(response_pairs.receipt(folder) == manifest["runs"][name], f"Changed receipt: {name}")
        build, runs[name], counters[name], previous = read_run(folder, settings, previous, periods)
        side = name.split("-")[0]
        require(builds.setdefault(side, build) == build, f"Mixed {side} builds")
    require(builds == manifest["builds"], "Changed build receipt during collection")
    if controls:
        require(builds["head"] == builds["base"], "Controls require identical binaries and revision")
    return dict(settings=settings, builds=builds, runs=runs, work=counters, periods=periods, receipts=manifest["runs"],
                interruptions=manifest["interruptions"])


def describe(values):
    result = dict(planned=len(values), failures=[v for v in values if v["status"] != "matched"])
    # For an off-phase input the matching-phase time is unknown. Keep its full rank in the sample, from zero to unbounded.
    misses = {v["action"] for v in values if not v.get("target_bracketed", True)
              or not 0 <= v.get("phase_error_periods", 0) <= PHASE_TOLERANCE}
    if misses:
        result["off_phase_actions"] = sorted(misses)
    if misses or any("earliest_ms" in v for v in values):
        early = probe.stats(0 if v["action"] in misses else v.get("earliest_ms", v.get("ms")) for v in values)
        late = probe.stats(math.inf if v["action"] in misses else v.get("ms") for v in values)
        result["bounds_ms"] = {key: [early[key], late[key] if math.isfinite(late[key]) else None]
                               for key in ("median", "p95") if key in early and key in late}
    for field in ("ms", "refreshes", "missed", "skew_refreshes", "beyond_delay_ms", "widest_interval_ms", "phase_error_periods"):
        if any(field in v for v in values):
            result[field] = probe.stats(v.get(field) for v in values)
    return result


def metric(rows, key, period, candidates):
    """Bound the paired statistic across every possible exchange of unchanged sides."""
    def bounds(run):
        if "bounds_ms" in run:
            lower, upper = run["bounds_ms"][key]
            return lower, math.inf if upper is None else upper
        return run["ms"][key], run["ms"][key]

    def numbers(data):
        return [(bounds(data[f"base-{i}"]), bounds(data[f"head-{i}"])) for i in range(1, len(data) // 2 + 1)]

    def finite(value):
        return value if math.isfinite(value) else None

    # Order statistics are monotone. Evaluate each run at both extremes, never omit a slow or ambiguous observation.
    pairs = numbers(rows)
    center = median(run["ms"][key] for run in rows.values())
    low = median(min(a, b) for (a, _), (b, _) in pairs)
    high = median(max(a, b) for (_, a), (_, b) in pairs)
    noise = median(max(a - y, b - x) for (x, a), (y, b) in pairs)
    # Reserve a tenth of a refresh beyond the observed envelope. Never widen to accept a noisy control.
    margin = .1 * period
    # Only the strictest possible ceilings can certify a pass. Use the widest spread to check resolution.
    absolute = median(max(a, b) for (a, _), (b, _) in pairs) + margin
    relative = median(max(0, x - b, y - a) for (x, a), (y, b) in pairs) + margin
    limits = dict(control_ms=center, side_range_ms=[low, finite(high)], paired_noise_ms=finite(noise),
                  absolute_ms=absolute, relative_ms=relative, relative_pct_of_control=100 * relative / center if center else None)
    if candidates:
        trial = numbers(candidates)
        observed = [(candidates[f"base-{i}"]["ms"][key], candidates[f"head-{i}"]["ms"][key]) for i in range(1, len(trial) + 1)]
        base, head = (median(side) for side in zip(*observed))
        difference = median(b - a for a, b in observed)
        worst_base = median(a for (_, a), _ in trial)
        worst_head = median(b for _, (_, b) in trial)
        worst_delta = median(b - x for (x, _), (_, b) in trial)
        limits.update(worst_paired_delta_ms=finite(worst_delta), worst_head_ms=finite(worst_head), worst_base_ms=finite(worst_base))
        limits.update(base_ms=base, head_ms=head, paired_delta_ms=difference,
                      paired_delta_refreshes=difference / period, paired_delta_pct_of_control=100 * difference / center if center else None)
    if key == "p95" and any(r["planned"] < TAIL_MIN for r in rows.values()):
        return dict(**limits, verdict=INSUFFICIENT, reason=f"descriptive tail only: fewer than {TAIL_MIN} actions per repeat")
    if not math.isfinite(high) or not math.isfinite(noise):
        return dict(**limits, verdict=INSUFFICIENT, reason="unbounded control timing at the requested refresh phase")
    if low + period <= high + margin or period - noise <= noise + margin:
        return dict(**limits, verdict=INSUFFICIENT, reason="unchanged spread overlaps a one-refresh delay")
    if candidates:
        best_head = median(y for _, (y, _) in trial)
        best_delta = median(y - a for (_, a), (y, _) in trial)
        if best_head > high + margin or best_delta > noise + margin:
            return dict(**limits, verdict=REGRESSION, reason="absolute or paired latency limit exceeded")
        if worst_head > absolute or worst_delta > relative or worst_head - best_head >= period or worst_delta - best_delta >= period:
            return dict(**limits, verdict=INSUFFICIENT, reason="timing uncertainty could change the latency verdict")
        if worst_base > absolute:
            return dict(**limits, verdict=INSUFFICIENT, reason="paired base outside original absolute limit")
    return dict(**limits, verdict=PASS, reason="within limits" if candidates else "one refresh clears the unchanged envelope")


def decide(controls, pairs=None):
    if pairs:
        require(set(controls["receipts"].values()).isdisjoint(pairs["receipts"].values()), "Cannot reuse a control in the trial")
        require(controls["settings"] == pairs["settings"] and controls["builds"]["base"] == pairs["builds"]["base"],
                "Different reference build, pair count, display, workload or endpoint")
    period = median(controls["periods"])
    periods = controls["periods"] + (pairs["periods"] if pairs else [])
    require(all(math.isclose(p, period, rel_tol=PERIOD_TOLERANCE) for p in periods), "Incompatible measured refresh periods")
    report = dict(reference=controls["builds"]["base"], settings=controls["settings"], refresh_ms=period,
                  minimum_pairs=response_pairs.MIN_PAIRS, minimum_tail_per_run=TAIL_MIN, refresh_tolerance=PERIOD_TOLERANCE,
                  capture_gap_periods=MAX_INTERVAL_PERIODS, phase_tolerance_periods=PHASE_TOLERANCE,
                  maximum_outstanding_gpu={name: max(run[name]["peak_outstanding_gpu"] for run in controls["work"].values())
                                           for name in next(iter(controls["work"].values()))},
                  correctness="Every planned action, first matching window sample, stable final pixels and requested mode; zero stale draws or unfinished GPU commands",
                  control_work=controls["work"], control_interruptions=controls["interruptions"], metrics={}, surfaces={})
    if pairs:
        report.update(builds=pairs["builds"], work=pairs["work"], interruptions=pairs["interruptions"])
    for path in controls["runs"]["base-1"]:
        rows = {name: describe(run[path]) for name, run in controls["runs"].items()}
        trial = {name: describe(run[path]) for name, run in pairs["runs"].items()} if pairs else None
        entry = report["metrics"][path] = dict(controls=rows)
        if trial:
            entry["paired"] = trial
        failures = [v["status"] for series in (rows, trial or {}) for run in series.values()
                    for v in run["failures"] if v["status"] != TIMING_GAP or "earliest_ms" not in v]
        if failures:
            wrong = any(s in WRONG for s in failures)
            entry.update(verdict=REGRESSION if wrong else INSUFFICIENT, reason=dict(Counter(failures)))
            continue
        entry["p50"] = metric(rows, "median", period, trial)
        entry["p95"] = metric(rows, "p95", period, trial)
        gates = [entry["p50"]["verdict"]]
        if rows["base-1"]["planned"] >= TAIL_MIN:
            gates.append(entry["p95"]["verdict"])
        entry["verdict"] = verdict(gates)
    for surface, cases in SURFACES.items():
        report["surfaces"][surface] = verdict(r["verdict"] for path, r in report["metrics"].items() if path.split("/")[2] in cases)
    work_issues = []
    for source, batch in (("controls", controls), ("pairs", pairs)):
        if batch:
            for name, fixtures in batch["work"].items():
                for fixture, counters in fixtures.items():
                    if counters["peak_outstanding_gpu"] > report["maximum_outstanding_gpu"][fixture]:
                        work_issues.append(dict(source=source, run=name, fixture=fixture, field="peak_outstanding_gpu",
                                                count=counters["peak_outstanding_gpu"], verdict=REGRESSION))
                    for field in ("stale_draws", "outstanding_gpu_at_end", "failed_gpu", "missing_captures"):
                        if counters[field]:
                            work_issues.append(dict(source=source, run=name, fixture=fixture, field=field, count=counters[field],
                                                    verdict=INSUFFICIENT if field == "missing_captures" else REGRESSION))
    report["work_issues"] = work_issues
    report["verdict"] = verdict([*report["surfaces"].values(), *(issue["verdict"] for issue in work_issues)])
    return report


def compare(controls, pairs=None, pin=None):
    reference = response_pairs.fingerprint([controls / "pairs.json", Path(__file__), Path(response_pairs.__file__)])
    if pairs:
        require(reference == pin, "Use the original independently recorded control and checker pin")
    baseline = read_pairs(controls, True)
    if not pairs:
        return dict(pin=reference, **decide(baseline))
    try:
        return dict(pin=reference, **decide(baseline, read_pairs(pairs, False)))
    except BAD_EVIDENCE as error:
        # An unusable trial cannot erase an existing correctness miss or change its reference.
        report = decide(baseline)
        return dict(pin=reference, calibration=report, verdict=verdict([INSUFFICIENT, report["verdict"]]),
                    reason=str(error) or "Truncated trial", surfaces={s: verdict([v, INSUFFICIENT]) for s, v in report["surfaces"].items()})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--controls", type=Path, required=True)
    parser.add_argument("--pairs", type=Path)
    parser.add_argument("--pin", help="control and checker digest from calibration, required with --pairs")
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    os.umask(0o077)
    try:
        report = compare(args.controls, args.pairs, args.pin)
    except BAD_EVIDENCE as error:
        report = dict(verdict=INSUFFICIENT, reason=str(error) or "Truncated evidence", surfaces=dict.fromkeys(SURFACES, INSUFFICIENT))
    with args.out.open("x") as output:
        json.dump(report, output, indent=2, allow_nan=False)
    print(report["verdict"], report.get("reason", report.get("pin")), report["surfaces"])
    return EXIT[report["verdict"]]


if __name__ == "__main__":
    raise SystemExit(main())
