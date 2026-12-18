#!/usr/bin/env python3
"""Collect alternating, foreground Release pairs. Omit --head to measure unchanged controls."""

import argparse
import ctypes
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

import visible_response as replay

FIXTURES = ("numbered", "wrapped")
MIN_PAIRS = 3
# CGEventType: left/right buttons and motion, keys and modifiers, wheel, tablet and other buttons.
# The all-events selector also sees window activation between disposable launches.
HID_INPUTS = (1, 2, 3, 4, 5, 6, 7, 10, 11, 12, 22, 23, 24, 25, 26, 27)


def schedule(pairs):
    if pairs < MIN_PAIRS:
        raise ValueError(f"Need at least {MIN_PAIRS} alternating pairs")
    for i in range(1, pairs + 1):
        for side in (("base", "head") if i % 2 else ("head", "base")):
            yield f"{side}-{i}"


def fingerprint(paths):
    digest = hashlib.sha256()
    for path in paths:
        with path.open("rb") as f:
            digest.update(hashlib.file_digest(f, "sha256").digest())
    return digest.hexdigest()


def ruler(root):
    return fingerprint(root / name for name in (
        "bench/visible_response.py", "bench/visible_response.exs", "bench/visible_response_report.py",
        "macos/Sources/Driver/VisibleResponse.swift"))


def receipt(folder):
    paths = [folder / "environment.json", folder / "summary.json"]
    for fixture in FIXTURES:
        paths.extend(folder / fixture / name for name in (
            "window.json", "plan.json", "events.json", "draws.jsonl", "samples.jsonl", "actions.jsonl"))
    return fingerprint(paths)


def displays():
    # Compare the whole topology and modes, without exporting monitor serial numbers.
    data = json.loads(subprocess.check_output(["system_profiler", "SPDisplaysDataType", "-json"]))
    screens = [s for gpu in data["SPDisplaysDataType"] for s in gpu.get("spdisplays_ndrvs", [])]
    if not screens:
        raise ValueError("No display identity")
    return hashlib.sha256(json.dumps(screens, sort_keys=True).encode()).hexdigest()


def collect(root, folder, since):
    command = [sys.executable, "bench/visible_response.py", "--primary-only", "--no-build", "--out", str(folder)]
    with subprocess.Popen(command, cwd=root) as process:
        try:
            while True:
                if since() < 0:
                    raise InterruptedError("Physical input during replay; discarding interrupted window")
                try:
                    status = process.wait(timeout=.1)
                    break
                except subprocess.TimeoutExpired:
                    continue
        finally:
            if process.poll() is None:
                process.terminate()  # minga-drive stops the private app and removes its profile.
                process.wait()
        if since() < 0:
            raise InterruptedError("Physical input during replay; discarding interrupted window")
        if status:
            for fixture in FIXTURES:
                error = folder / fixture / "error.txt"
                if error.exists() and any(message in error.read_text() for message in (
                    "Interrupted at action", "Foreground lost during capture")):
                    raise InterruptedError(f"Focus lost during {folder.name}/{fixture}")
            raise RuntimeError(f"Incomplete replay in {folder.name}")
    # The reducer checks image count, shape and stride. Read back every reduced ledger before unlinking pixels.
    summary = json.loads((folder / "summary.json").read_text())
    for fixture in FIXTURES:
        section = summary[fixture]
        for kind, filename in (("counts", "samples"), ("actions", "actions")):
            expected = sum(sum(case[kind].values()) for phase in ("cold", "warm") for case in section[phase].values())
            with (folder / fixture / f"{filename}.jsonl").open() as f:
                if not expected or sum(1 for _ in map(json.loads, f)) != expected:
                    raise ValueError(f"Incomplete {fixture} {filename}")
    digest = receipt(folder)
    for fixture in FIXTURES:
        (folder / fixture / "window.bgra").unlink()
    return digest


def resume(out, conditions, order):
    checkpoint = json.loads((out / "interrupted.json").read_text())
    previous = checkpoint["runs"]
    require_order = order[:len(previous)]
    if (any(checkpoint[key] != value for key, value in conditions.items())
            or list(previous) != require_order or len(previous) >= len(order)
            or checkpoint["interruptions"][-1]["before"] != order[len(previous)]
            or (out / "pairs.json").exists()):
        raise ValueError("Cannot resume under different conditions or change the alternating order")
    for name in previous:
        if receipt(out / name) != previous[name]:
            raise ValueError(f"Cannot replace a completed measurement: {name}")
    return checkpoint


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--pairs", type=int, default=MIN_PAIRS)
    parser.add_argument("--head", type=Path, help="candidate checkout with a prepared Release build")
    parser.add_argument("--resume", action="store_true", help="continue an interrupted foreground session with identical settings")
    args = parser.parse_args()
    os.umask(0o077)
    replay.DRIVE["install_exit_signals"]()
    base = replay.ROOT
    head = args.head.resolve() if args.head else base
    if ruler(base) != ruler(head):
        raise ValueError("Use the same replay and pixel probes on both revisions")
    builds = {}
    for root in {base, head}:
        build = replay.verified_build(root / replay.APP.relative_to(base), root / replay.RECEIPT.relative_to(base))
        if build["commit"] != subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip():
            raise ValueError(f"Rebuild at the checkout revision in {root}")
        builds[root] = build
    out = args.out.resolve()
    order = list(schedule(args.pairs))
    conditions = dict(pairs=args.pairs, controls=args.head is None, ruler=ruler(base), displays=displays(),
                      builds={"base": builds[base], "head": builds[head]})
    if args.resume:
        manifest = resume(out, conditions, order)
    else:
        out.mkdir(parents=True)
        manifest = dict(**conditions, runs={}, interruptions=[])
    # HID state excludes our process-local NSWindow.sendEvent calls. Never observe input contents.
    idle = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics").CGEventSourceSecondsSinceLastEventType
    idle.restype = ctypes.c_double
    time.sleep(1)  # Allow the invocation's Return key to come up before guarding the desktop.
    started = time.monotonic()

    def since():
        return min(idle(1, event) for event in HID_INPUTS) - (time.monotonic() - started)

    if since() < .5:
        raise InterruptedError("Leave the desktop idle before starting the replay")
    for name in order[len(manifest["runs"]):]:
        folder = out / name
        if folder.exists():
            raise ValueError(f"Refusing to overwrite {name}")
        try:
            if displays() != manifest["displays"] or since() < 0:
                raise InterruptedError("Input or display change between replays")
            print(name, flush=True)
            manifest["runs"][name] = collect(head if name.startswith("head") else base, folder, since)
        except InterruptedError as error:
            if folder.exists():
                shutil.rmtree(folder)
            manifest["interruptions"].append(dict(before=name, reason=str(error)))
            (out / "interrupted.json").write_text(json.dumps(manifest, indent=2))
            raise
    if displays() != manifest["displays"]:
        raise InterruptedError("Display change during capture")
    (out / "pairs.json").write_text(json.dumps(manifest, indent=2))


if __name__ == "__main__":
    main()
