#!/usr/bin/env python3
"""Collect alternating, foreground Release pairs. Omit --head to measure unchanged controls."""

import argparse
import ctypes
import hashlib
import json
import os
from pathlib import Path
import re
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


def beam_identity(root):
    """Hash the code paths Mix puts on the dev VM, including dependencies and consolidated protocols."""
    lib = root / "_build/dev/lib"
    digest = hashlib.sha256()
    if not (lib / "minga/ebin/minga.app").is_file():
        raise ValueError("Missing compiled dev application")
    for path in sorted([*lib.glob("*/ebin/*.beam"), *lib.glob("*/ebin/*.app"), *lib.glob("*/consolidated/*.beam")]):
        digest.update(str(path.relative_to(lib)).encode() + b"\0")
        with path.open("rb") as binary:
            digest.update(hashlib.file_digest(binary, "sha256").digest())
    return dict(mix_env="dev", sha256=digest.hexdigest())


def clean_revision(root):
    if subprocess.check_output(["git", "status", "--porcelain"], cwd=root):
        raise ValueError(f"Use a clean benchmark checkout: {root}")
    return subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip()


def prepare():
    root = replay.ROOT
    commit = clean_revision(root)
    build = replay.build()
    # A cloned worktree can have compiled modules from a different revision.
    subprocess.run(["mix", "compile", "--force"], cwd=root, check=True)
    if build["commit"] != commit or clean_revision(root) != commit:
        raise ValueError("Checkout changed while building")
    build["beam"] = beam_identity(root)
    replay.RECEIPT.write_text(json.dumps(build, indent=2))


def verify(root, build):
    if build["commit"] != clean_revision(root) or build.get("beam") != beam_identity(root):
        raise ValueError(f"Checkout or compiled BEAM changed. Run --prepare again in {root}")


def ruler(root):
    try:
        return fingerprint(root / name for name in (
            "bench/visible_response.py", "bench/visible_response.exs", "bench/visible_response_report.py",
            "macos/Sources/Driver/VisibleResponse.swift", "scripts/drive/response.exs",
            "scripts/drive/instance.exs", "scripts/drive/profile.exs",
            "bench/response_pairs.py", "bench/response_budgets.py"))
    except FileNotFoundError as error:
        missing = Path(error.filename).relative_to(root)
        raise ValueError(f"Incomplete replay and probes in {root}: missing {missing}") from error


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
    return display_identity(screens)


def display_identity(screens):
    if len(screens) != 1 or not screens[0]:
        raise ValueError("Use exactly one display to identify the benchmark screen")
    return dict(count=1, sha256=hashlib.sha256(json.dumps(screens, sort_keys=True).encode()).hexdigest())


def focus_interruption(message):
    # A responder or size failure is not an external focus interruption.
    return message == 'Failure(message: "Foreground lost during capture")' or bool(re.fullmatch(
        r'Failure\(message: "Interrupted at action \d+: foreground=(?:false, prior focus loss=(?:true|false)|true, prior focus loss=true), '
        r'editor responder=true, size=\(960\.0, 680\.0\)"\)', message))


def collect(root, folder, since, *, raw=False):
    command = [sys.executable, "bench/visible_response.py", "--pair", folder.name.split("-")[1], "--no-build", "--out", str(folder)]
    if raw:
        command.append("--raw")
    with replay.capture_process(command, cwd=root) as process:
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
                process.terminate()  # Wait for the Elixir launcher to stop the app and remove its profile.
                process.wait()
        if since() < 0:
            raise InterruptedError("Physical input during replay; discarding interrupted window")
        if status:
            for fixture in FIXTURES:
                error = folder / fixture / "error.txt"
                if error.exists() and focus_interruption(reason := error.read_text().strip()):
                    raise InterruptedError(f"{folder.name}/{fixture}: {reason}")
            raise RuntimeError(f"Incomplete replay in {folder.name}")
    # The reducer checks image count, shape and stride. Read back every reduced ledger before finalizing.
    summary = json.loads((folder / "summary.json").read_text())
    for fixture in FIXTURES:
        section = summary[fixture]
        for kind, filename in (("counts", "samples"), ("actions", "actions")):
            expected = sum(sum(case[kind].values()) for phase in ("cold", "warm") for case in section[phase].values())
            with (folder / fixture / f"{filename}.jsonl").open() as f:
                if not expected or sum(1 for _ in map(json.loads, f)) != expected:
                    raise ValueError(f"Incomplete {fixture} {filename}")
        if not raw and (folder / fixture / "window.bgra").exists():
            raise ValueError(f"Unexpected raw pixel recording in stream mode: {fixture}/window.bgra")
    return receipt(folder)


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
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--out", type=Path)
    mode.add_argument("--prepare", action="store_true", help="build and bind this clean checkout's Release renderer and dev BEAM")
    parser.add_argument("--pairs", type=int, default=MIN_PAIRS)
    parser.add_argument("--head", type=Path, help="candidate checkout with a prepared Release build")
    parser.add_argument("--resume", action="store_true", help="continue an interrupted foreground session with identical settings")
    parser.add_argument("--raw", action="store_true", help="record full raw window.bgra files for offline pixel replay")
    args = parser.parse_args()
    os.umask(0o077)
    # Match the private launch, which pins MIX_ENV and omits caller-supplied code paths.
    for key in ("MIX_BUILD_PATH", "MIX_BUILD_ROOT", "MIX_TARGET", "MIX_DEPS_PATH", "MIX_EXS",
                "ERL_LIBS", "ERL_FLAGS", "ERL_AFLAGS", "ERL_ZFLAGS", "ELIXIR_ERL_OPTIONS"):
        os.environ.pop(key, None)
    os.environ["MIX_ENV"] = "dev"
    if args.prepare:
        return prepare()
    base = replay.ROOT
    head = args.head.resolve() if args.head else base
    base_ruler = ruler(base)
    if head != base and ruler(head) != base_ruler:
        raise ValueError("Use the same replay and pixel probes on both revisions")
    builds = {}
    for root in {base, head}:
        build = replay.verified_build(root / replay.APP.relative_to(base), root / replay.RECEIPT.relative_to(base))
        verify(root, build)
        builds[root] = build
    out = args.out.resolve()
    order = list(schedule(args.pairs))
    conditions = dict(pairs=args.pairs, controls=args.head is None, raw=args.raw, ruler=base_ruler, displays=displays(),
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
            root = head if name.startswith("head") else base
            verify(root, builds[root])
            manifest["runs"][name] = collect(root, folder, since, raw=args.raw)
            verify(root, builds[root])
        except InterruptedError as error:
            if (folder / "summary.json").exists():
                raise  # Never discard a completed measurement, even if the desktop changed during reduction.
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
