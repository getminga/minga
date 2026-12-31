#!/usr/bin/env python3
"""Replay a private foreground Release window. See docs/agents/logging-telemetry.md for interpretation."""

import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import platform
import signal
import subprocess

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / "tmp/response-build"
APP = BUILD / "Build/Products/Release/Minga.app/Contents/MacOS/Minga"
RECEIPT = BUILD / "visible-response-build.json"
DELAY = 300  # WhichKeyWorkflow's default, in ms. Verify against the checkout being measured.
CONFIG = """use Minga.Config
set :editing_model, :vim
set :font_family, "Menlo"
set :font_size, 14
set :font_ligatures, false
set :cursor_blink, false
set :cursor_animate, false
set :line_numbers, :absolute
set :lsp_auto_start, false
set :wrap, true
set :theme, :catppuccin_frappe
"""


def revision():
    return subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()


def binary_hashes(app):
    frameworks = app.parents[1] / "Frameworks"
    paths = [app, *(directory / directory.stem for directory in sorted(frameworks.glob("*.framework")))]
    if len(paths) == 1:
        raise ValueError("No embedded renderer frameworks in the benchmark app")
    hashes = {}
    for path in paths:
        with path.open("rb") as binary:
            hashes[str(path.relative_to(app.parents[1]))] = hashlib.file_digest(binary, "sha256").hexdigest()
    return hashes


def verified_build(app, receipt):
    if not receipt.exists():
        raise ValueError("No benchmark build receipt. Run without --no-build first.")
    info = json.loads(receipt.read_text())
    if info["sha256"] != binary_hashes(app):
        raise ValueError("The benchmark binaries changed. Rebuild without --no-build.")
    return info


def build():
    commit = revision()
    for step in (["mix", "native.build.support"], ["mix", "protocol.gen"], ["mix", "compile"],
                 ["mix", "swift.build", "--", "-project", "macos/Minga.xcodeproj", "-scheme", "Minga",
                  "-configuration", "Release", "-derivedDataPath", str(BUILD), "-destination", f"platform=macOS,arch={platform.machine()}",
                  "SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) MINGA_VISIBLE_RESPONSE",
                  "MINGA_APP_BUNDLE_IDENTIFIER=com.minga.bench.response", "CODE_SIGNING_ALLOWED=NO", "build"]):
        subprocess.run(step, cwd=ROOT, check=True)
    receipt = dict(commit=commit, sha256=binary_hashes(APP))
    RECEIPT.write_text(json.dumps(receipt, indent=2))
    return receipt


def fixture(source):
    if source:
        # Keep the held j targets one visual row apart. The lower half and the scroll path contain wraps.
        return "\n".join(f'row_{i:05} = {{:entry, {i}, "{"word " * (24 if i > 8 and i % 4 == 3 else 4)}"}}' for i in range(10_000))
    return "\n".join(f"{i:03} one two three four five six seven eight nine ten" for i in range(200))


def plan(source, smoke):
    def key(case, keys, pause=180, **extra):
        return dict(action="key", case=case, keys=keys, pause=pause, run=run, **extra)

    for run in range(1 if smoke else 4):
        pairs = 1 if smoke or run == 0 else 17
        for _ in range(pairs):
            yield key("isolated", "j", 115, row=1, col=0)
            yield key("isolated", "k", 115, row=0, col=0)
        yield key("held", "j", 220, repeat=7, col=0)
        yield key("reset", "gg0")
        if not source:
            yield key("insert_mode", "i")
            yield key("insert", "x")
            yield key("normal_mode", "<Esc>")
            yield key("reset", "u0")
            yield key("visual", "V")
            yield key("extend", "j")
            yield key("escape", "<Esc>")
            yield key("reset", "gg0")
            for row in range(2, 3 if smoke else 7):
                yield {"case": "drag", "run": run, "action": "drag", "from": {"row": row, "col": 4},
                       "to": {"row": row, "col": 40}, "steps": 18, "intervalMs": 10, "pause": 200}
                yield key("drag_escape", "<Esc>", row=row)
            yield key("reset", "gg0")
            yield key("open", "<Space>", DELAY + 360, delay=DELAY)
            yield key("dismiss", "<Esc>", 360)
        yield dict(case="scroll", run=run, action="scroll", lines=8, intervalMs=16, pause=350)
        yield key("reset", "gg0", 280)


def paired_plan(source, pair):
    """Cover early, middle and late dispatches in the same order on both sides of each pair."""
    counts = {}
    for action in plan(source, False):
        case, run = action["case"], action["run"]
        if case != "reset":
            occurrence = counts.get((case, run), 0)
            counts[case, run] = occurrence + 1
            action["phase"] = ((pair - 1 + run + occurrence) % 3 + .5) / 3
        yield action


@contextmanager
def capture_process(command, **options):
    """Forward an interruption to the immediate child and let it finish cleanup."""
    process = interrupted = None

    def forward(signum, _frame):
        nonlocal interrupted
        if interrupted is None:
            interrupted = signum
            if process is not None:
                process.terminate()

    previous = {sig: signal.getsignal(sig) for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)}
    try:
        for sig in previous:
            signal.signal(sig, forward)
        with subprocess.Popen(command, start_new_session=True, **options) as child:
            process = child
            if interrupted is not None:
                child.terminate()
            yield child
    finally:
        for sig, handler in previous.items():
            signal.signal(sig, handler)
        if interrupted is not None:
            raise SystemExit(128 + interrupted)


def capture(out, source=False, smoke=False, trace=True, pixels=True, *, gtk_env=None, config_text=CONFIG, actions=None,
            raw=False, observer_factory=None, extent_factory=None, retain_ring=False):
    out.mkdir(mode=0o700)
    # Preserve the same intervening edits and gestures in both observer controls.
    if actions is None:
        actions = list(plan(source, smoke))
    (out / "plan.json").write_text(json.dumps(actions, indent=2))
    env = dict(gtk_env) if gtk_env is not None else {"MINGA_GUI_RENDERER": str(APP)}
    is_gtk = "MINGA_GTK_RENDERER" in env
    server = None
    if pixels and not is_gtk:
        if "MINGA_RESPONSE_BUFFER_BYTES" in os.environ:
            env["MINGA_RESPONSE_BUFFER_BYTES"] = os.environ["MINGA_RESPONSE_BUFFER_BYTES"]
        if raw:
            env["MINGA_RESPONSE_RAW_PIXELS"] = "1"
        else:
            from visible_response_report import PixelStreamServer, VisibleResponseObserver
            factory = observer_factory or (lambda window, ring: VisibleResponseObserver(
                window, actions, wrapped=bool(source), ring=ring))
            server = PixelStreamServer(out, factory, extent_factory=extent_factory)
            env["MINGA_RESPONSE_PIXEL_SOCKET"] = str(server.socket_path)
    request = dict(out=str(out.resolve()), source=bool(source), sample=fixture(source), config=config_text,
                   env=env, trace=trace, pixels=pixels, timeout_ms=30_000 + 1000 * len(actions))
    process_error = None
    try:
        with capture_process(["elixir", "scripts/drive/response.exs"], cwd=ROOT, stdin=subprocess.PIPE) as process:
            process.communicate(json.dumps(request).encode())
        if (out / "error.txt").exists():
            process_error = (out / "error.txt").read_text().strip()
        elif process.returncode or not (out / "events.json").exists():
            process_error = f"Release replay exited {process.returncode}, see {out / 'launcher.log'}"
    except BaseException as exc:
        if server is not None:
            server.finish(failure_reason=str(exc) or type(exc).__name__)
        raise
    if server is not None:
        server.finish(failure_reason=process_error, retain_ring=retain_ring and process_error is None)
        if process_error is not None:
            server.release_diagnostics()
            raise RuntimeError(process_error)
        if server.error is not None:
            server.release_diagnostics()
            raise RuntimeError(f"Pixel stream consumer failed: {server.error}")
        if retain_ring:
            return server
    elif process_error is not None:
        raise RuntimeError(process_error)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True, help="new, private results folder")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--smoke", action="store_true", help="short numbered-file diagnostic, not a baseline")
    mode.add_argument("--pair", type=int, help="paired workloads at matching refresh phases, without observer controls")
    parser.add_argument("--no-build", action="store_true", help="reuse the traced Release build during development")
    parser.add_argument("--raw", action="store_true", help="write complete raw window.bgra recordings for offline pixel replay")
    args = parser.parse_args()
    os.umask(0o077)
    out = args.out.resolve()
    out.mkdir(parents=True)
    receipt = verified_build(APP, RECEIPT) if args.no_build else build()

    def command(*cmd):
        return subprocess.check_output(cmd, cwd=ROOT, text=True).strip()

    info = {"checkout": revision(), "model": command("sysctl", "-n", "hw.model"),
            "chip": command("sysctl", "-n", "machdep.cpu.brand_string"), "macOS": platform.mac_ver()[0],
            "build": "Release, MINGA_VISIBLE_RESPONSE; source BEAM", "smoke": args.smoke, "reusedBuild": args.no_build,
            "pixelMode": "raw" if args.raw else "stream", "rawRecording": args.raw,
            "rendererBuild": receipt, "config": CONFIG,
            "input": "synthetic AppKit NSWindow.sendEvent, US keys and precise point deltas",
            "fixtures": {name: hashlib.sha256(fixture(src).encode()).hexdigest() for name, src in [("numbered", False), ("wrapped", True)]}}
    (out / "environment.json").write_text(json.dumps(info, indent=2))

    def workload(source):
        return list(paired_plan(source, args.pair)) if args.pair is not None else None

    capture(out / "numbered", smoke=args.smoke, actions=workload(False), raw=args.raw)
    if not args.smoke:
        capture(out / "wrapped", source=True, actions=workload(True), raw=args.raw)
        if args.pair is None:
            capture(out / "pixels_only", trace=False, raw=args.raw)
            capture(out / "stages_only", pixels=False)
    from visible_response_report import report
    report(out)


if __name__ == "__main__":
    main()
