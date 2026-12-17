#!/usr/bin/env python3
"""Replay visible_response.py's plans in a foreground GTK window. Compare on the Mac with compare_response.py."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import subprocess

import visible_response as replay


CONFIG = replay.CONFIG.replace('"Menlo"', '"monospace"')


def build_renderer(workspace):
    # Cargo resolves target-dir and target triples. Never guess a path from the checkout.
    output = subprocess.check_output(
        ["cargo", "build", "--release", "--locked", "-p", "minga-gtk", "--bin", "minga-gtk",
         "--features", "visible-response", "--message-format=json-render-diagnostics"], cwd=workspace, text=True)
    for artifact in map(json.loads, output.splitlines()):
        if (artifact["reason"] == "compiler-artifact" and artifact["target"]["name"] == "minga-gtk"
                and "bin" in artifact["target"]["kind"] and artifact["executable"]):
            app = Path(artifact["executable"])
            with app.open("rb") as f:
                return app, hashlib.file_digest(f, "sha256").hexdigest()
    raise RuntimeError("Cargo did not report a minga-gtk executable")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--compositor", required=True, help="Compositor/version and real or virtual output")
    parser.add_argument("--rows", type=int, default=30)
    parser.add_argument("--cols", type=int, nargs=2, default=(106, 104), metavar=("NUMBERED", "WRAPPED"))
    parser.add_argument("--smoke", action="store_true")
    args = parser.parse_args()
    os.umask(0o077)
    replay.DRIVE["install_exit_signals"]()
    out = args.out.resolve()
    out.mkdir(parents=True)
    revision = replay.revision()
    for command in (["mix", "native.build.support"], ["mix", "compile"]):
        subprocess.run(command, cwd=replay.ROOT, check=True)
    app, digest = build_renderer(replay.ROOT / "rust")
    env = {k: os.environ[k] for k in ("WAYLAND_DISPLAY", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS",
                                     "GSK_RENDERER", "LIBGL_ALWAYS_SOFTWARE", "VK_DRIVER_FILES") if k in os.environ}
    env.update(GDK_BACKEND="wayland", MINGA_GTK_RENDERER=str(app))
    info = dict(checkout=revision, rendererBuild=dict(commit=revision, sha256=digest), smoke=args.smoke,
                linux=platform.release(), cpu=next((line.split(":", 1)[1].strip() for line in
                Path("/proc/cpuinfo").read_text().splitlines() if line.startswith("model name")), platform.machine()),
                compositor=args.compositor, build="Release, visible-response; source BEAM", config=CONFIG,
                input="synthetic GTK key-pressed signal and editor pointer callback, precise surface deltas",
                font=subprocess.check_output(["fc-match", "monospace"], text=True).strip(),
                fixtures={name: hashlib.sha256(replay.fixture(source).encode()).hexdigest()
                          for name, source in [("numbered", False), ("wrapped", True)]})
    (out / "environment.json").write_text(json.dumps(info, indent=2))
    for i, name in enumerate(("numbered", "wrapped")):
        env["MINGA_RESPONSE_VIEWPORT"] = json.dumps([args.rows, args.cols[i]])
        replay.capture(out / name, source=bool(i), smoke=args.smoke, pixels=False, gtk_env=env, config_text=CONFIG)
        # Sample final GSK content on a separate replay. These are not compositor timestamps.
        replay.capture(out / (name + "_pixels"), source=bool(i), smoke=args.smoke, pixels=True, gtk_env=env, config_text=CONFIG)
        if args.smoke:
            break


if __name__ == "__main__":
    main()
