#!/usr/bin/env python3
"""Compare matched Release plans, not screen samples against snapshots. Run on the Mac after both captures."""

import argparse
from collections import Counter
import json
from pathlib import Path
from statistics import median

import numpy as np

import visible_response as replay
from visible_response_report import Pixels, delta, frame_events, matches, near, requests, stages, stats, write_lines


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
    def observed(draw):
        if gtk:
            return gtk_match(draw, target)
        if "top" in target:
            return abs(draw["origin"] + draw["offset_rows"] - target["top"]) < .15
        # A draw's cursor does not establish selection, row text, glyphs or caret shape.
        return set(target) == {"cursor"} and [draw["row"], draw["col"]] == target["cursor"]

    result = {"draw_evidence": "unavailable"}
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
        if "range" in target:
            row, _, col = target["range"]
            ids = {d["id"] for d in draws if [d["row"], d["col"]] == [row, col] and d.get("mode") == "VISUAL"}
            result["link"] = "draw-inferred cursor and mode only"
        else:
            ids = {d["id"] for d in draws if d["origin"] == target["top"]}
            result["link"] = "draw-inferred origin"
        commit = next((c for c in commits if c["id"] in ids), None)
    if commit:
        result.update(frame=commit["id"], input_commit=delta(sent, commit["t"]))
        eligible = next((d for d in draws if d["t"] >= commit["t"]), None)
        if eligible:
            latest = next(c for c in reversed(commits) if c["t"] <= eligible["t"])
            result.update(commit_draw=delta(commit["t"], eligible["t"]), chosen=eligible["id"], latest=latest["id"],
                          stale=eligible["id"] != latest["id"], coalesced=eligible["id"] == latest["id"] != commit["id"])
            result["chosen_fields"] = eligible["state"] if gtk else {
                "cursor": [eligible["row"], eligible["col"]], "mode": eligible.get("mode"),
                "origin": eligible.get("origin"), "offset_rows": eligible.get("offset_rows")}
            result["draw_evidence"] = "identity and fields only"
    candidates = [d for d in draws if (not seq or (commit and d["id"] == commit["id"] and d["t"] >= commit["t"])) and observed(d)]
    if candidates:
        chosen = candidates[0]
        result.update(input_draw=delta(sent, chosen["t"]), matching_frame=chosen["id"],
                      draw_evidence="GTK source" if gtk else "scroll rank" if "top" in target else "caret position")
        if gtk:
            result["snapshot_paint"] = delta(chosen["t"], chosen["paint"])
        if "top" in target and commit and chosen["t"] < commit["t"]:
            result["preview_to_commit"] = delta(chosen["t"], commit["t"])
        displayed = next((d for d in candidates if d.get("displayed") and d["displayed"] >= d["t"]), None)
        if displayed:
            result.update(input_feedback=delta(sent, displayed["displayed"]),
                          draw_feedback=delta(displayed["t"], displayed["displayed"]))
    return result


def image(path):
    from PIL import Image
    with Image.open(path) as png:
        return np.asarray(png.convert("RGB"))


def drawer_pixels(region, closed, opening):
    # Frappé label ink is opaque near RGB 198/208/245. An opacity transition
    # can change the whole tray before any of its labels reach that color.
    if np.array_equal(region, closed):
        return "mismatch" if opening else "verified"
    if opening and near(region, [198, 208, 245], 14).sum() >= 20:
        return "verified"
    return "unsettled"


class Validation:
    """Final node readback on a separate identical plan, never a presentation receipt."""

    def __init__(self, folder, window, plan):
        self.folder = folder
        self.control = folder.with_name(folder.name + "_pixels")
        self.probe = None
        if not (self.control / "initial.png").exists():
            return
        control = load(self.control / "window.json")
        check_windows(window, control)
        if not control["validation"] or load(self.control / "plan.json") != plan:
            raise ValueError("Different GTK validation plan")
        # The GTK caret may be in its blink-off phase in the idle window. Its
        # Frappé color is the Normal pill's fill, independent of any action.
        first = image(self.control / "initial.png")
        self.probe = Pixels(first, control, wrapped=folder.name == "wrapped",
                            cursor_color=np.median(Pixels.pill(first), axis=(0, 1)))

    def verify(self, index, action, target):
        path = self.control / f"{index}.png"
        if self.probe is None or not path.exists():
            return {"pixels": "unsupported"}
        capture = image(path)
        case = action["case"]
        if "drawer" in target:
            def check(pixels):
                return drawer_pixels(self.probe.tray(pixels), self.probe.drawer, target["drawer"])
            primary = self.folder / f"{case}-{action['run']}.png"
            return {"pixels": check(capture), "timed_drawer_pixels": check(image(primary)) if primary.exists() else "unsupported"}
        evidence = self.probe.read(capture, case, None)
        return {"pixels": "verified" if matches(evidence, target) else "mismatch", "pixel_fields": evidence}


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
        validation = Validation(folder, window, plan)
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
        for position, (step, target) in enumerate(targets):
            dispatch = inputs[action, step]
            sent = dispatch["sent"]
            result = link(sent, dispatch.get("seq"), target, [c for c in applied if c["t"] >= sent],
                          [d for d in attempts if d["t"] >= sent], gtk)
            final = step == targets[-1][0]
            if position:
                result["dispatch_interval"] = delta(inputs[action, targets[position - 1][0]]["sent"], sent)
            elif request["case"] == "isolated" and action and plan[action - 1]["case"] == "isolated":
                result["dispatch_interval"] = delta(inputs[action - 1, 0]["sent"], sent)
            if gtk:
                if "drawer" in target:
                    paints = [e for e in events if e["kind"] == "paint" and sent <= e["t"] < end]
                    matched = paints and paints[-1]["drawer"] == target["drawer"]
                    transition = next((p for p in paints if p["drawer"] == target["drawer"]), None)
                    if transition and "frame" in result:
                        result["drawer_mapped_paint"] = delta(sent, transition["t"])
                else:
                    matched = attempts and attempts[-1]["t"] >= sent and gtk_match(attempts[-1], target)
                basis = "mapped" if "drawer" in target else "source"
                status = "matched" if (matched if final else "input_draw" in result) else "unmatched"
                if not final and status == "unmatched" and result.get("coalesced"):
                    status = "superseded"
                result[basis] = status
                if final:
                    result.update(validation.verify(action, request, target))
                    if "range" in target or "lines" in target:
                        result["selected_range"] = status
                    status = result["pixels"]
                    if result.get("timed_drawer_pixels", "verified") != "verified":
                        status = result["timed_drawer_pixels"]
                    if status == "verified" and not matched:
                        status = "unconfirmed primary state"
            else:
                sample = samples[action, step]
                status = outcomes[action] if final and outcomes[action] != "matched" else sample["status"]
                if status == "matched":
                    result.update(lower=sample["visible"]["lower_ms"], upper=sample["visible"]["upper_ms"])
                if final:
                    result["pixels"] = "verified" if status == "matched" else status
                    status = result["pixels"]
            rows.append(dict(action=action, step=step, case=request["case"], run=request["run"], status=status,
                             final=final, requested=target, **result))
    return rows, period, Counter(e["kind"] for e in events)


def summarize(rows, period):
    # Keep the measured stages even when a separate pixel check cannot verify completion.
    result = dict(steps=len(rows), eligible=sum("chosen" in r for r in rows),
                  stale=sum(bool(r.get("stale")) for r in rows), coalesced=sum(bool(r.get("coalesced")) for r in rows))
    for key in ("status", "link", "draw_evidence", "source", "mapped", "pixels", "timed_drawer_pixels", "selected_range"):
        result[key] = Counter(r[key] for r in rows if key in r)
    result["final"] = Counter(r["status"] for r in rows if r["final"])
    for key in ("dispatch_interval", "input_commit", "commit_draw", "input_draw", "preview_to_commit", "snapshot_paint", "drawer_mapped_paint",
                "input_feedback", "draw_feedback", "lower", "upper"):
        values = [r[key] for r in rows if r.get(key) is not None]
        result[key] = {"ms": stats(values), "periods": stats(v / period for v in values)}
    return result


def compare(mac, gtk, out):
    environments = [load(p / "environment.json") for p in (mac, gtk)]
    check_pair(*environments)
    out.mkdir(mode=0o700)
    report = dict(mac=environments[0], gtk=environments[1], endpoints={
        "input_commit": "synthetic dispatch to frontend publication; drawer transition for Which-key",
        "commit_draw": "publication to first editor draw attempt at or after it, whether stale or superseded",
        "dispatch_interval": "measured spacing of consecutive requested steps (not gesture boundaries)",
        "input_draw": "first observed GTK source state or Mac caret position/scroll rank only; see draw_evidence",
        "pixels": "Mac window samples or GTK final GSK texture on independent replay; timed_drawer_pixels checks GTK timing run separately",
        "final": "verification outcome, separate from measured stage counts; no physical scanout or GTK stability inferred",
        "selected_range": "exact selection and cursor in the last timed GTK snapshot",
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
