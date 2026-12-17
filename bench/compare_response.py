#!/usr/bin/env python3
"""Compare matched Release plans, not screen samples against snapshots. Run on the Mac after both captures."""

import argparse
from collections import Counter
import json
from pathlib import Path
from statistics import median

import visible_response as replay
from visible_response_report import delta, frame_events, requests, stages, stats, write_lines


def load(path):
    return json.loads(path.read_text())


def check_pair(mac, gtk):
    revisions = {mac["checkout"], gtk["checkout"], mac["rendererBuild"]["commit"], gtk["rendererBuild"]["commit"]}
    if len(revisions) != 1 or any(r["smoke"] or "Release" not in r["build"] for r in (mac, gtk)):
        raise ValueError("Use full Release captures with both renderers and checkouts at the same revision")
    if mac["fixtures"] != gtk["fixtures"] or mac["config"].replace('"Menlo"', '"monospace"') != gtk["config"]:
        raise ValueError("Different fixtures or editor configuration")


def check_windows(mac, gtk):
    for key in ("rows", "cols", "totalLines", "visualRows", "fontSize"):
        if mac[key] != gtk[key]:
            raise ValueError(f"Different {key}: {mac[key]} vs {gtk[key]}")
    if not mac["foreground"] or not gtk["foreground"]:
        raise ValueError("Both windows must be foreground")


def gtk_attempts(events):
    """Only a completed timing for this exact frame clock counter can accompany a snapshot."""
    paints = {e["clock"]: e for e in events if e["kind"] == "paint"}
    timings = {e["clock"]: e for e in events if e["kind"] == "timing" and e["complete"]}
    counts = Counter(e["clock"] for e in events if e["kind"] == "snapshot")
    for e in events:
        if e["kind"] != "snapshot":
            continue
        clock = e["clock"]
        paint = paints.get(clock, {}).get("t")
        feedback = timings.get(clock, {}).get("presentation_us", 0) / 1e6
        yield dict(e, paint=paint, displayed=feedback if paint and feedback >= paint and counts[clock] == 1 else None)


def gtk_match(draw, target):
    state = draw["state"]
    if "range" in target:
        row, left, right = target["range"]
        return state["cursor"] == [row, right] and state["selection"] == ["Char", row, left, row, right + 1]
    if "lines" in target:
        last = target["lines"][-1]
        return state["cursor"] == [last, 0] and state["selection"] == ["Line", 0, 0, last, 0]
    if "inserted_prefix" in target:
        return state["inserted"] and state["cursor"] == [0, 1]
    if "beam" in target:
        return state["beam"]
    if "top" in target:
        return abs(state["top"] + draw.get("offset", 0) - target["top"]) < .15
    return state["cursor"] == target["cursor"] and not state["selection"] and not state["beam"]


def link(sent, seq, target, commits, draws, gtk):
    """Keep the first eligible attempt, including discarded/stale attempts. Never backfill it from presentation."""
    def matches(draw):
        if gtk:
            return gtk_match(draw, target)
        if "top" in target:
            return abs(draw["origin"] + draw["offset_rows"] - target["top"]) < .15
        if "range" in target:
            row, _, col = target["range"]
            return [draw["row"], draw["col"]] == [row, col] and draw.get("mode") == "VISUAL"
        return "cursor" not in target or [draw["row"], draw["col"]] == target["cursor"]

    result = {}
    if "drawer" in target:
        # The Space key can commit before the delayed drawer transition. This is not an editor draw.
        commit = next((c for c in commits if c.get("drawer_transition") and c["drawer"] == target["drawer"]), None)
        if commit:
            result.update(input_commit=delta(sent, commit["t"]), frame=commit["id"], link="drawer transition")
        return result
    if seq is None and not ("range" in target or "top" in target):
        return result
    if seq:
        commit = next((c for c in commits if c["input"] == seq), None)
        result["link"] = "input sequence"
    elif gtk:
        commit = next((c for c in commits if "state" in c and gtk_match(c, target)), None)
        result["link"] = "installed state"
    else:
        # Pointer events have no key echo. On Mac only an attempted draw reveals the committed
        # cursor/origin, so an earlier unseen equal state cannot be ruled out.
        ids = {d["id"] for d in draws if matches(d) and ("top" not in target or d["origin"] == target["top"])}
        commit = next((c for c in commits if c["id"] in ids), None)
        result["link"] = "draw-inferred state"
    if commit:
        result.update(frame=commit["id"], input_commit=delta(sent, commit["t"]))
        eligible = next((d for d in draws if d["t"] >= commit["t"]), None)
        if eligible:
            latest = next(c for c in reversed(commits) if c["t"] <= eligible["t"])
            result.update(commit_draw=delta(commit["t"], eligible["t"]), chosen=eligible["id"], latest=latest["id"],
                          stale=eligible["id"] != latest["id"], coalesced=eligible["id"] == latest["id"] != commit["id"])
    candidates = [d for d in draws if (not seq or (commit and d["id"] == commit["id"] and d["t"] >= commit["t"])) and matches(d)]
    if candidates:
        chosen = candidates[0]
        result.update(input_draw=delta(sent, chosen["t"]), matching_frame=chosen["id"])
        if gtk:
            result["snapshot_paint"] = delta(chosen["t"], chosen["paint"])
        if "top" in target and commit and chosen["t"] < commit["t"]:
            result["preview_to_commit"] = delta(chosen["t"], commit["t"])
        displayed = next((d for d in candidates if d.get("displayed") and d["displayed"] >= d["t"]), None)
        if displayed:
            result.update(input_feedback=delta(sent, displayed["displayed"]),
                          draw_feedback=delta(displayed["t"], displayed["displayed"]))
    return result


def records(folder, plan, window, gtk):
    events = load(folder / "events.json") if gtk else list(frame_events(folder))
    inputs = {}
    commits = {}
    drawers = {}
    for event in events:
        kind = event["kind"]
        if kind == "input":
            current = inputs[event["action"], event["step"]] = dict(sent=event["t"])
        elif kind == "key":
            current["seq"] = event["input"]
        elif kind == "apply":
            identity = (event["generation"], event["frame"])
            generation = event["generation"]
            changed = drawers.get(generation) == (not event["drawer"])
            commits[identity] = dict(event, id=identity, drawer_transition=changed)
            drawers[generation] = event["drawer"]
        elif kind == "source" and tuple(event["id"]) in commits:
            commits[tuple(event["id"])]["state"] = event["state"]
    if gtk:
        draws = list(gtk_attempts(events))
        for draw in draws:
            draw["id"] = tuple(draw["id"])
        if window["refresh_mHz"] <= 0:
            raise ValueError("GTK monitor refresh unavailable")
        period = 1e6 / window["refresh_mHz"]
    else:
        _, _, draws = stages(events, [])
        for draw in draws:
            draw.update(id=(draw["generation"], draw["frame"]), offset_rows=draw["offset"] / window["cell"][1])
        refreshes = [e["timestamp"] for e in events if e["kind"] == "refresh"]
        period = median(b - a for a, b in zip(refreshes, refreshes[1:])) * 1000
        samples = {(s["action"], s["step"]): s for s in map(json.loads, (folder / "samples.jsonl").read_text().splitlines())}
        outcomes = {a["action"]: a["status"] for a in map(json.loads, (folder / "actions.jsonl").read_text().splitlines())}
    rows = []
    for action, request in enumerate(plan):
        if request["case"] == "reset":
            continue
        start = inputs[action, 0]["sent"]
        end = inputs.get((action + 1, 0), {}).get("sent", float("inf"))
        attempts = [d for d in draws if start <= d["t"] < end]
        applied = [c for c in commits.values() if start <= c["t"] < end]
        targets = list(requests(request))
        for step, target in targets:
            dispatch = inputs[action, step]
            sent = dispatch["sent"]
            result = link(sent, dispatch.get("seq"), target, [c for c in applied if c["t"] >= sent],
                          [d for d in attempts if d["t"] >= sent], gtk)
            final = step == targets[-1][0]
            if gtk:
                if "drawer" in target:
                    paints = [e for e in events if e["kind"] == "paint" and sent <= e["t"] < end]
                    matched = paints and paints[-1]["drawer"] == target["drawer"]
                    transition = next((p for p in paints if p["drawer"] == target["drawer"]), None)
                    if transition and "frame" in result:
                        result["drawer_mapped_paint"] = delta(sent, transition["t"])
                else:
                    matched = attempts and attempts[-1]["t"] >= sent and gtk_match(attempts[-1], target)
                status = "matched" if (matched if final else "input_draw" in result) else "unmatched"
                if not final and status == "unmatched" and result.get("coalesced"):
                    status = "superseded"
            else:
                sample = samples[action, step]
                status = outcomes[action] if final and outcomes[action] != "matched" else sample["status"]
                if status == "matched":
                    result.update(lower=sample["visible"]["lower_ms"], upper=sample["visible"]["upper_ms"])
            rows.append(dict(action=action, step=step, case=request["case"], run=request["run"], status=status,
                             final=final, requested=target, **result))
    return rows, period, Counter(e["kind"] for e in events)


def summarize(rows, period):
    failed = {r["action"] for r in rows if r["final"] and r["status"] != "matched"}
    ok = [r for r in rows if r["action"] not in failed]
    result = dict(steps=len(rows), failed_actions=len(failed), status=Counter(r["status"] for r in rows),
                  stale=sum(bool(r.get("stale")) for r in ok), coalesced=sum(bool(r.get("coalesced")) for r in ok))
    result["link"] = Counter(r.get("link", "unavailable") for r in rows)
    result["eligible"] = sum("chosen" in r for r in ok)
    for key in ("input_commit", "commit_draw", "input_draw", "preview_to_commit", "snapshot_paint", "drawer_mapped_paint",
                "input_feedback", "draw_feedback", "lower", "upper"):
        values = [r[key] for r in ok if r.get(key) is not None]
        result[key] = {"ms": stats(values), "periods": stats(v / period for v in values)}
    return result


def compare(mac, gtk, out):
    environments = [load(p / "environment.json") for p in (mac, gtk)]
    check_pair(*environments)
    out.mkdir(mode=0o700)
    report = dict(mac=environments[0], gtk=environments[1], endpoints={
        "input_commit": "synthetic dispatch to frontend publication; drawer transition for Which-key",
        "commit_draw": "publication to first editor draw attempt at or after it, whether stale or superseded",
        "input_draw": "first matching state/identity at editor draw, including local previews",
        "stale": "first eligible draw used an identity older than the latest publication",
        "coalesced": "first eligible draw selected a newer publication, not necessarily a new input",
        "input_feedback": "Metal presentedTime or complete GDK presentation_time (possibly estimated); not scanout",
        "lower/upper": "Mac window-sample bounds only; drawer ink patch, not panel completion",
        "snapshot_paint": "GTK snapshot to after-paint, not presentation",
        "drawer_mapped_paint": "GTK first after-paint with the drawer mapped/unmapped, not an ink or presentation time",
        "preview_to_commit": "first matching preview to later committed top (Mac origin only observable on a draw)",
        "limitations": "No equivalent drawer draw or physical presentation. Mac drag/scroll commits inferred only for drawn states. Missing timings are n=0.",
    })
    for fixture in ("numbered", "wrapped"):
        plan = list(replay.plan(fixture == "wrapped", False))
        if any(load(p / fixture / "plan.json") != plan for p in (mac, gtk)):
            raise ValueError(f"Incompatible {fixture} input plans")
        windows = [load(p / fixture / "window.json") for p in (mac, gtk)]
        check_windows(*windows)
        report[fixture] = {}
        for path, window, name in zip((mac, gtk), windows, ("mac", "gtk")):
            rows, period, counts = records(path / fixture, plan, window, name == "gtk")
            write_lines(out / f"{fixture}-{name}.jsonl", rows)
            table = report[fixture][name] = dict(period_ms=period, window=window, events=counts)
            for section, runs in (("cold", [0]), ("warm", [1, 2, 3]), ("warm1", [1]), ("warm2", [2]), ("warm3", [3])):
                table[section] = {case: summarize([r for r in rows if r["run"] in runs and r["case"] == case], period)
                                  for case in sorted({r["case"] for r in rows})}
    (out / "comparison.json").write_text(json.dumps(report, indent=2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("mac", "gtk", "out"):
        parser.add_argument(arg, type=Path)
    args = parser.parse_args()
    compare(args.mac, args.gtk, args.out)
