#!/usr/bin/env python3
"""Measure macOS cursor glide with #5850's foreground Release replay.

Install numpy and imageio-ffmpeg. Run `python bench/cursor_glide.py --out tmp/glide`
on an idle Mac; don't interact with the replay. Give the viewer only blind/A.mp4
and blind/B.mp4. Ask which seemed earlier for typing and navigation, and which
made it easier to stay oriented (A, B, or neither). Open key.json only afterwards.
"""

import argparse
import ctypes
import hashlib
import json
import os
from pathlib import Path
import platform
import secrets
import subprocess
import time

import visible_response as replay
from cursor_glide_report import CursorGlideObserver, reduce_run, summarize


def plan(source, pairs, *, reduced=False):
    def key(case, keys, row=0, pause=160, **extra):
        return dict(action="key", case=case, keys=keys, pause=pause, run=run, row=row, **extra)

    # Wake the cursor even in a profile with blink enabled. Calibration and
    # measured input share exactly the same targets, not the same samples.
    run = 0
    yield key("reset", "l0", cursorReduceMotion=reduced)
    for run in (0, 1):
        for _ in range(pairs if run else 1):
            yield key("isolated", "j", 1)
            yield key("isolated", "k", 0)
        yield key("repeat", "j", 8, repeat=7)
        yield key("jump", "gg")
        # Let the cold leg settle for pixel calibration. The warm pause alone
        # cannot establish that the reverse key interrupted a visible glide.
        yield key("outward", "j", 4, 24 if run else 160, repeat=3)
        yield key("reverse", "k", 1, repeat=2)
        yield key("reset", "gg0")
        yield key("visual", "V")
        yield key("extend", "j", 1)
        yield key("reset", "<Esc>gg0")
        if not source:
            yield key("insert_mode", "i")
            yield key("insert", "x", col=1)
            yield key("reset", "<Esc>u0")
    if not source:
        # A short typing burst for the blind viewer, not additional isolated
        # samples. Restore the generated fixture before the blink observation.
        for char in "icaret ":
            yield key("playback", "<Space>" if char == " " else char, pause=130)
        yield key("reset", "<Esc>u0")
    yield key("idle", "j", 1, 1450)


def configuration(profile):
    config = replay.CONFIG
    if profile == "default":
        config = config.replace("set :cursor_animate, false\n", "")
    elif profile != "off":
        config = config.replace("set :cursor_animate, false", "set :cursor_animate, true")
    if profile == "blink":
        config = config.replace("set :cursor_blink, false", "set :cursor_blink, true")
    # Don't mix the independent navigation flash into the jump measurement.
    return config + "set :nav_flash, false\n"


def schedule(smoke):
    for pair in range(1, 2 if smoke else 4):
        for source in (False, True):
            for profile in (("off", "on") if pair % 2 else ("on", "off")):
                yield pair, source, profile, 1 if smoke else 17
    for profile in ("default", "reduced", "blink"):
        yield 0, False, profile, 1


def check_window(window, reference, profile, fixture_reference):
    if not window["foreground"] or not window["display"]:
        raise ValueError("A foreground window with an identified display is required")
    if window["reduceMotion"]:
        raise ValueError("System Reduce Motion already suppresses both arms; cannot compare glide")
    if (window["cursorPreference"] != (profile != "off") or window["cursorReduceMotion"] != (profile == "reduced")
            or window["cursorAnimate"] != (profile not in ("off", "reduced"))):
        raise ValueError(f"Unexpected effective preferences for {profile}: {window}")
    for key in ("display", "width", "height", "scale", "font", "fontSize", "cell", "lowPower", "cursorDuration"):
        if window[key] != reference[key]:
            raise ValueError(f"Changed {key} during comparison")
    for key in ("origin", "rows", "cols", "totalLines", "visualRows"):
        if window[key] != fixture_reference[key]:
            raise ValueError(f"Changed {key} within fixture")


def check_activity(idle, started):
    # The catch-all clock also resets on window activation. Read only idle
    # durations for buttons, movement, drags, keyboard, modifiers and wheel.
    input_types = (1, 2, 3, 4, 5, 6, 7, 10, 11, 12, 22, 25, 26, 27)
    elapsed = time.monotonic() - started
    if any(idle(1, event) < elapsed for event in input_types):
        raise RuntimeError("User activity interrupted comparison")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True, help="new private results directory")
    parser.add_argument("--no-build", action="store_true", help="reuse verified #5850 benchmark binaries")
    parser.add_argument("--smoke", action="store_true", help="short calibration only, not a comparison")
    parser.add_argument("--raw", "--keep-raw", dest="raw", action="store_true",
                        help="write and retain complete raw window.bgra recordings for offline diagnosis")
    args = parser.parse_args()
    os.umask(0o077)
    out = args.out.resolve()
    out.mkdir(parents=True)
    receipt = replay.verified_build(replay.APP, replay.RECEIPT) if args.no_build else replay.build()
    info = dict(checkout=replay.revision(), rendererBuild=receipt, smoke=args.smoke, macOS=platform.mac_ver()[0],
                pixelMode="raw" if args.raw else "stream", rawRecording=args.raw,
                model=subprocess.check_output(["sysctl", "-n", "hw.model"], text=True).strip(),
                chip=subprocess.check_output(["sysctl", "-n", "machdep.cpu.brand_string"], text=True).strip(),
                build="Release, MINGA_VISIBLE_RESPONSE; source BEAM", input="AppKit NSWindow.sendEvent, synthetic US keys",
                fixtures={name: hashlib.sha256(replay.fixture(src).encode()).hexdigest()
                          for src, name in enumerate(("numbered", "wrapped"))}, runs=[])
    labels = ["A", "B"]
    secrets.SystemRandom().shuffle(labels)
    blind = dict(zip(("on", "off"), labels))
    (out / "blind").mkdir()
    (out / "key.json").write_text(json.dumps(blind))
    reference = None
    windows = {}
    cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
    idle = cg.CGEventSourceSecondsSinceLastEventType
    idle.restype = ctypes.c_double
    started = time.monotonic()
    for pair, source, profile, pairs in schedule(args.smoke):
        check_activity(idle, started)
        fixture = "wrapped" if source else "numbered"
        name = f"{fixture}-{pair}-{profile}"
        folder = out / name
        actions = list(plan(source, pairs, reduced=profile == "reduced"))
        config = configuration(profile)
        info["runs"].append(dict(name=name, fixture=fixture, pair=pair, profile=profile, config=config))
        (out / "environment.json").write_text(json.dumps(info, indent=2))
        movie = out / "blind" / f"{blind[profile]}.mp4" if pair == 1 and not source else None
        observer_factory = lambda window, ring, s=source, a=actions, m=movie: CursorGlideObserver(
            window, a, source=s, movie=m, ring=ring)
        server = replay.capture(folder, source=source, actions=actions, config_text=config,
                                raw=args.raw, observer_factory=observer_factory, retain_ring=not args.raw)
        try:
            # Pointer motion can redraw the gutter even during the last idle tail.
            check_activity(idle, started)
            window = json.loads((folder / "window.json").read_text())
            reference = reference or window
            check_window(window, reference, profile, windows.setdefault(fixture, window))
            result = reduce_run(folder, source, movie if args.raw else None, diagnostics=server)
        except BaseException as exc:
            if server is not None:
                server.save_diagnostics(str(exc) or type(exc).__name__)
            raise
        finally:
            if server is not None:
                server.release_diagnostics()
        print(name, result["counts"], flush=True)
        if not args.raw and (folder / "window.bgra").exists():
            raise ValueError(f"Unexpected raw pixel recording in stream mode: {folder / 'window.bgra'}")
    summarize(out, info)


if __name__ == "__main__":
    main()
