#!/usr/bin/env python3
"""Measure real TUI Agent-open keys against an assembled shipping launcher."""

import argparse
import errno
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import pty
import re
import select
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time

import pyte

from go_tui_capture import TerminalGrid

COLUMNS, ROWS = 100, 34
READY_TEXT = "Shipping Agent open timing fixture"
KEYS = (b" ", b"a", b"S", b"n")


def cpu_model():
    if platform.system() == "Darwin":
        return subprocess.check_output(
            ["/usr/sbin/sysctl", "-n", "machdep.cpu.brand_string"], text=True
        ).strip()
    with Path("/proc/cpuinfo").open(encoding="utf-8") as cpuinfo:
        for line in cpuinfo:
            key, _, value = line.partition(":")
            if key.strip() in ("model name", "Hardware"):
                return value.strip()
    return platform.processor() or platform.machine()


def isolated_environment(profile):
    env = {key: os.environ[key] for key in ("PATH", "LANG", "TZ", "TERMINFO", "TERMINFO_DIRS") if key in os.environ}
    for key, name in {
        "HOME": "home",
        "XDG_CONFIG_HOME": "config",
        "XDG_DATA_HOME": "data",
        "XDG_STATE_HOME": "state",
        "XDG_CACHE_HOME": "cache",
        "TMPDIR": "tmp",
        "RELEASE_TMP": "release-tmp",
    }.items():
        directory = profile / name
        directory.mkdir(mode=0o700)
        env[key] = str(directory)
    env.update(
        TERM="xterm-256color",
        OPENAI_API_KEY="sk-minga-offline-fixture-never-submit",
        HTTP_PROXY="http://127.0.0.1:1",
        HTTPS_PROXY="http://127.0.0.1:1",
    )
    return env


def write_input(terminal, data):
    instant = time.monotonic_ns()
    if os.write(terminal, data) != len(data):
        raise RuntimeError("short PTY input write")
    return instant


def read_terminal(terminal, timeout):
    if not select.select([terminal], [], [], timeout)[0]:
        return None, None
    try:
        payload = os.read(terminal, 65536)
    except OSError as error:
        if error.errno != errno.EIO:
            raise
        payload = b""
    return payload, time.monotonic_ns()


def wait_screen(terminal, grid, trace, condition, description, seconds):
    deadline = time.monotonic() + seconds
    while (remaining := deadline - time.monotonic()) > 0:
        chunk, received = read_terminal(terminal, remaining)
        if not chunk:
            break
        trace.write(chunk)
        grid.feed(chunk)
        if grid.replies:
            write_input(terminal, grid.replies)
            grid.replies.clear()
        lines = grid.lines()
        if condition(lines):
            return received, lines
    raise RuntimeError(f"{description} did not appear before the PTY closed or the deadline expired")


def file_visible(lines):
    return any(READY_TEXT in line for line in lines) and not any("╭ Prompt" in line for line in lines)


def prompt_visible(lines, mode):
    for heading, input_line in zip(lines, lines[1:]):
        if (
            "╭ Prompt" in heading
            and f"❯ {mode}" in input_line
            and "Ask Minga to edit" in input_line
        ):
            return True
    return False


def ready_conversation(lines, allow_normal=False):
    return (prompt_visible(lines, "INSERT") or (allow_normal and prompt_visible(lines, "NORMAL"))) and not any(
        phrase in line
        for line in lines
        for phrase in ("Starting Agent", "Agent unavailable", "No model configured", "Model not resolved")
    ) and any("Agent UI registry online" in line or "Session started" in line for line in lines)


def capture_open(terminal, grid, trace, out, condition, seconds, allow_normal=False):
    writes = [write_input(terminal, key) for key in KEYS]
    received, lines = wait_screen(
        terminal, grid, trace, lambda lines: prompt_visible(lines, "INSERT")
        or (allow_normal and prompt_visible(lines, "NORMAL")), f"{condition} Agent composer", seconds
    )
    (out / f"{condition}.txt").write_text("\n".join(lines) + "\n", encoding="utf-8")
    return {"condition": condition, "key_write_ns": writes, "visible_read_ns": received, "elapsed_ns": received - writes[-1]}


def capture_picker(terminal, grid, trace, out, condition, seconds):
    # The first frame may contain only a loading message. Count the first frame
    # with an actual configured model, not merely the picker opening.
    writes = [write_input(terminal, key) for key in (b" ", b"a", b"S", b"m")]
    received, lines = wait_screen(
        terminal, grid, trace,
        lambda lines: any("Models and connections" in line for line in lines)
        and any("✓ Ready" in line for line in lines),
        f"{condition} populated model picker", seconds,
    )
    (out / f"{condition}.txt").write_text("\n".join(lines) + "\n", encoding="utf-8")
    write_input(terminal, b"\x1b")
    wait_screen(terminal, grid, trace, lambda lines: prompt_visible(lines, "NORMAL")
                and not any("Models and connections" in line for line in lines),
                "the composer after closing the picker", seconds)
    return {"condition": condition, "key_write_ns": writes, "visible_read_ns": received, "elapsed_ns": received - writes[-1]}


def await_exit(pid, terminal, trace, seconds):
    deadline = time.monotonic() + seconds
    while (remaining := deadline - time.monotonic()) > 0:
        child, status = os.waitpid(pid, os.WNOHANG)
        if child:
            return os.waitstatus_to_exitcode(status)
        chunk, _ = read_terminal(terminal, min(remaining, 0.1))
        if chunk:
            trace.write(chunk)
        elif chunk == b"":
            # A closed PTY stays readable while the launcher finishes exiting.
            time.sleep(min(remaining, 0.01))
    return None


def measure_pair(launcher, out, seconds, record_sample, model_picker=False):
    grid = TerminalGrid(pyte, COLUMNS, ROWS)
    with tempfile.TemporaryDirectory(prefix="minga-agent-open-profile-") as private:
        profile = Path(private)
        env = isolated_environment(profile)
        project = profile / "project"
        project.mkdir()
        fixture = project / "agent-open.txt"
        fixture.write_text(READY_TEXT + "\n", encoding="utf-8")
        # Standalone archives with GUI dispatch need an explicit terminal request.
        # Older archives and the app's minga-tui already force the terminal.
        selection = ["--tui"] if (launcher.parent / "frontend.sh").is_file() else []
        with (out / "terminal.ansi").open("wb") as trace:
            started = time.monotonic_ns()
            pid, terminal = pty.fork()
            if pid == 0:
                try:
                    fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", ROWS, COLUMNS, 0, 0))
                    os.chdir(project)
                    os.execve(launcher, [str(launcher), *selection, "--safe", "--editor", str(fixture)], env)
                except OSError as error:
                    os.write(2, f"Could not launch shipping Minga: {error}\n".encode())
                    os._exit(127)

            exit_code = None
            try:
                first_frame, _ = wait_screen(terminal, grid, trace, file_visible, "the initial editor file", seconds)
                if model_picker:
                    record_sample({"condition": "boot_first_frame", "launch_ns": started, "visible_read_ns": first_frame,
                                   "elapsed_ns": first_frame - started})
                    write_input(terminal, b"iINPUT-READY")
                    input_ready, _ = wait_screen(terminal, grid, trace,
                                                 lambda lines: file_visible(lines) and any("INPUT-READY" in line for line in lines),
                                                 "an editable initial buffer", seconds)
                    record_sample({"condition": "boot_input_ready", "launch_ns": started, "visible_read_ns": input_ready,
                                   "elapsed_ns": input_ready - started})
                    write_input(terminal, b"\x1b")
                    wait_screen(terminal, grid, trace, lambda lines: file_visible(lines) and "NORMAL" in lines[-1],
                                "normal mode after the input probe", seconds)
                record_sample(capture_open(terminal, grid, trace, out, "cold", seconds, allow_normal=model_picker))
                # Opening a composer may precede the catalog, so wait for the first conversation before the warm pair.
                ready = lambda lines: ready_conversation(lines, allow_normal=model_picker)
                if not ready(grid.lines()):
                    wait_screen(terminal, grid, trace, ready, "the first configured conversation", seconds)
                if not model_picker or not prompt_visible(grid.lines(), "NORMAL"):
                    write_input(terminal, b"\x1b")
                    wait_screen(terminal, grid, trace, lambda lines: prompt_visible(lines, "NORMAL"), "normal composer mode", seconds)
                if model_picker:
                    record_sample(capture_picker(terminal, grid, trace, out, "picker_first_open", seconds))
                    record_sample(capture_picker(terminal, grid, trace, out, "picker_reopen", seconds))
                write_input(terminal, b" av")
                wait_screen(terminal, grid, trace, file_visible, "the file before the warm open", seconds)
                record_sample(capture_open(terminal, grid, trace, out, "warm", seconds, allow_normal=model_picker))
                if model_picker and not ready(grid.lines()):
                    wait_screen(terminal, grid, trace, ready, "the second configured conversation", seconds)
                if not model_picker or not prompt_visible(grid.lines(), "NORMAL"):
                    write_input(terminal, b"\x1b")
                    wait_screen(terminal, grid, trace, lambda lines: prompt_visible(lines, "NORMAL"), "normal composer mode before quit", seconds)
                if model_picker:
                    record_sample(capture_picker(terminal, grid, trace, out, "picker_other_conversation", seconds))
                write_input(terminal, b":qa!\r")
                exit_code = await_exit(pid, terminal, trace, seconds)
                if exit_code != 0:
                    raise RuntimeError(f"shipping editor did not quit cleanly: exit={exit_code}")
            except (RuntimeError, OSError) as error:
                (out / "last-screen.txt").write_text("\n".join(grid.lines()) + "\n", encoding="utf-8")
                raise RuntimeError(f"{error}; see {out}") from error
            finally:
                if exit_code is None:
                    try:
                        os.kill(pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    os.waitpid(pid, 0)
                os.close(terminal)


def prepare_timing(launcher, revision, output, model_picker):
    output.mkdir(parents=True, exist_ok=False)
    identity = {
        "revision": revision,
        "build_mode": "shipping-release",
        "fixture": "native-offline-openai-model-discovery-v1",
        "model_picker": model_picker,
        "os": platform.platform(),
        "machine": platform.machine(),
        "cpu_count": os.cpu_count(),
        "cpu_model": cpu_model(),
        "launcher_sha256": hashlib.sha256(launcher.read_bytes()).hexdigest(),
        "terminal": {"columns": COLUMNS, "rows": ROWS, "term": "xterm-256color"},
    }
    (output / "identity.json").write_text(json.dumps(identity, indent=2) + "\n", encoding="utf-8")
    values = {"cold": [], "warm": []}
    if model_picker:
        values.update({condition: [] for condition in (
            "boot_first_frame", "boot_input_ready", "picker_first_open", "picker_reopen", "picker_other_conversation",
        )})
    return identity, values


def measure_series(cases, runs, timeout, model_picker):
    timing = {label: prepare_timing(launcher, revision, output, model_picker)
              for label, (launcher, revision, output) in cases.items()}
    labels = list(cases)
    for index in range(1, runs + 1):
        # Alternate order on the same runner to reduce temperature and load bias.
        for label in labels if index % 2 else reversed(labels):
            launcher, _, output = cases[label]
            _, values = timing[label]
            out = output / f"pair-{index:03}"
            out.mkdir()
            with (output / "samples.ndjson").open("a", encoding="utf-8", buffering=1) as samples:
                def record(sample):
                    samples.write(json.dumps({"pair": index, **sample}) + "\n")
                    values[sample["condition"]].append(sample["elapsed_ns"])

                measure_pair(launcher, out, timeout, record, model_picker=model_picker)
        print(f"Completed pair {index}/{runs}", flush=True)
    for label, (_, _, output) in cases.items():
        identity, values = timing[label]
        summarize_timing(label, output, identity, values)


def summarize_timing(label, output, identity, values):
    for value in values.values():
        value.sort()
    summary = {
        condition: {"samples": len(results), **{
            f"p{p}_ms": round(results[math.ceil(len(results) * p / 100) - 1] / 1_000_000, 3)
            for p in (50, 95)
        }}
        for condition, results in values.items()
    }
    (output / "summary.json").write_text(json.dumps({**identity, "timing": summary}, indent=2) + "\n", encoding="utf-8")
    for condition, stats in summary.items():
        print(f"{label} {condition}: n={stats['samples']} p50={stats['p50_ms']} ms p95={stats['p95_ms']} ms")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--launcher", type=Path, required=True, help="Packaged launchers/minga or the app's bundled minga-tui")
    parser.add_argument("--revision", required=True, help="Full commit SHA used when assembling that release")
    parser.add_argument("--baseline-launcher", type=Path, help="Packaged baseline launcher to measure on the same machine")
    parser.add_argument("--baseline-revision", help="Full commit SHA used when assembling the baseline")
    parser.add_argument("--output", required=True, type=Path, help="New directory for the summary and raw evidence")
    parser.add_argument("--runs", type=int, default=20, help="Cold/warm pairs (at least 20)")
    parser.add_argument("--timeout", type=float, default=30, help="Seconds before a missing screen fails the run")
    parser.add_argument("--model-picker", action="store_true", help="Also time first frame, input readiness, and populated model picker opens")
    args = parser.parse_args()
    if args.runs < 20 or not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("--runs must be at least 20 and --timeout must be positive and finite")
    if bool(args.baseline_launcher) != bool(args.baseline_revision):
        parser.error("--baseline-launcher and --baseline-revision must be supplied together")
    cases = {"candidate": (args.launcher, args.revision, args.output)}
    if args.baseline_launcher:
        cases = {
            "baseline": (args.baseline_launcher, args.baseline_revision, args.output / "baseline"),
            "candidate": (args.launcher, args.revision, args.output / "candidate"),
        }
    for label, (launcher, revision, output) in cases.items():
        if not re.fullmatch(r"[0-9a-f]{40}", revision):
            parser.error(f"{label} revision must be a full source commit SHA")
        launcher = launcher.resolve()
        if not launcher.is_file() or not os.access(launcher, os.X_OK):
            parser.error(f"{label} launcher must be an executable shipping launcher")
        cases[label] = launcher, revision, output
    if args.baseline_launcher:
        args.output.mkdir(parents=True, exist_ok=False)
    measure_series(cases, args.runs, args.timeout, args.model_picker)


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, OSError) as error:
        sys.exit(str(error))
