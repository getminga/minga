#!/usr/bin/env python3
"""One private Release build, one replay and one budget checker. Never edits the live sources.

The patch targets the sources at aa038c995545efed335bc0f3b7d9fd301c5e092a.
Use a clean checkout of this PR, not the latest main. The hardware series ran on
ca91cc1e19564e010988f699c8fca7391767da3d; the subsequent report reads those same
receipts. Xcode 27.3 (27C47), Swift 6.4.4, Rust 1.100.1, Python 3.15.3, NumPy 2.5.5.
Run from the root with the #5854 prerequisites (including the NumPy venv):
  run.py prepare
  run.py pilot tmp/pilot
  run.py exercise tmp/faults
  run.py controls tmp/results
  run.py direct tmp/results --pin DIGEST   # repeat for link, early
Add --resume only after an interrupted pair. No raw images survive completed runs.
For each completed arm run report.py tmp/results/ARM (also tmp/faults/ARM).
Exit codes are the #5854 verdicts: 0 pass, 1 regression, 2 insufficient evidence.
A missing verdict file means collection failed. Keep all receipts private.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
PRIVATE = ROOT / "tmp/metal-presentation"
BUILD = PRIVATE / "tmp/response-build"
BENCH = PRIVATE / "bench"
ARMS = ("base", "direct", "link", "early")


def run(*command, cwd=ROOT):
    subprocess.run(command, cwd=cwd, check=True)


def materialize():
    # Only private copies receive the experiment. Build scripts see the same core and protocol inputs.
    PRIVATE.mkdir(mode=0o700, parents=True, exist_ok=True)
    for name in ("macos", "bench"):
        if (PRIVATE / name).exists():
            shutil.rmtree(PRIVATE / name)
    for name in ("_build", "scripts", "mix", "docs", "rust"):
        link = PRIVATE / name
        if not link.exists():
            link.symlink_to(ROOT / name)
    shutil.copytree(ROOT / "macos", PRIVATE / "macos", symlinks=True,
                    ignore=shutil.ignore_patterns("DerivedData", ".build", ".swiftpm", "xcuserdata"))
    BENCH.mkdir()
    for filename in ("visible_response.py", "visible_response.exs", "visible_response_report.py",
                     "response_pairs.py", "response_budgets.py"):
        shutil.copyfile(ROOT / "bench" / filename, BENCH / filename)
    shutil.copyfile(HERE / "patches.py", BENCH / "patches.py")
    run("patch", "-p1", "-F0", "-i", HERE / "experiment.patch", cwd=PRIVATE)
    with (PRIVATE / "macos/Sources/Driver/VisibleResponse.swift").open("a") as driver:
        driver.write((HERE / "Probe.swift").read_text())


def source_hash():
    digest = hashlib.sha256()
    paths = [*BENCH.glob("*.py"), BENCH / "visible_response.exs", PRIVATE / "rust/target/release/libminga_macos_core.a"]
    paths.extend(p for p in (PRIVATE / "macos").rglob("*") if p.suffix in {
        ".swift", ".metal", ".h", ".pbxproj", ".xcscheme", ".modulemap"})
    for path in sorted(paths):
        digest.update(str(path.relative_to(PRIVATE)).encode() + b"\0")
        with path.open("rb") as f:
            digest.update(hashlib.file_digest(f, "sha256").digest())
    return digest.hexdigest()


def prepare():
    for step in (["mix", "native.build.support"], ["mix", "protocol.gen"], ["mix", "compile", "--force"]):
        run(*step)
    run("cargo", "build", "--locked", "--release", "-p", "minga-macos-core", cwd=ROOT / "rust")
    materialize()
    import response_pairs as pairs
    import visible_response as replay
    commit = pairs.clean_revision(ROOT)
    digest = source_hash()
    run("mix", "swift.build", "--", "-project", PRIVATE / "macos/Minga.xcodeproj", "-scheme", "Minga",
        "-configuration", "Release", "-derivedDataPath", BUILD, "-destination", f"platform=macOS,arch={platform.machine()}",
        "SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) MINGA_VISIBLE_RESPONSE",
        "MINGA_APP_PROTOCOL_PREGENERATED=1", "MINGA_RUST_CORE_PREBUILT=1",
        "MINGA_APP_BUNDLE_IDENTIFIER=com.minga.bench.metal", "CODE_SIGNING_ALLOWED=NO", "build")
    if digest != source_hash() or commit != pairs.clean_revision(ROOT):
        raise ValueError("Benchmark sources changed while building")
    info = dict(commit=commit, sha256=replay.binary_hashes(replay.APP), sources=digest, beam=pairs.beam_identity(ROOT))
    replay.RECEIPT.write_text(json.dumps(info, indent=2))
    print(info)


def collect(folder, arm, *, diagnostic=False, exercise=False, resume=False):
    import visible_response as replay
    build = replay.verified_build(replay.APP, replay.RECEIPT)
    if build["sources"] != source_hash():
        raise ValueError("Private build inputs changed. Prepare again.")
    os.environ.update(METAL_ARM=arm, METAL_DIAGNOSTIC=str(int(diagnostic)), METAL_EXERCISE=str(int(exercise)))
    run(sys.executable, BENCH / "response_pairs.py", "--out", folder, *(["--head", PRIVATE] if arm != "base" else []),
        *(["--resume"] if resume else []), cwd=PRIVATE)
    if build != replay.verified_build(replay.APP, replay.RECEIPT) or build["sources"] != source_hash():
        raise ValueError("Build or inputs changed during the trial")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("step", choices=("prepare", "pilot", "exercise", "controls", *ARMS[1:]))
    parser.add_argument("folder", nargs="?", type=Path)
    parser.add_argument("--pin")
    parser.add_argument("--resume", action="store_true")
    args = parser.parse_args()
    os.umask(0o077)
    sys.path.insert(0, str(BENCH))
    os.environ.update(MIX_ENV="dev", METAL_DIAGNOSTIC="0", METAL_EXERCISE="0")
    if args.step == "prepare":
        return prepare()
    if args.folder is None:
        parser.error("Missing results folder")
    out = args.folder.resolve()
    if args.step in ("pilot", "exercise"):
        for arm in ARMS:
            collect(out / arm, arm, diagnostic=True, exercise=args.step == "exercise")
        return
    import response_budgets as budgets
    controls = out / "controls"
    trial = args.step != "controls"
    folder = out / args.step
    if trial and (not args.pin or budgets.compare(controls)["pin"] != args.pin):
        parser.error("Record the original limits and supply their pin before collecting a candidate")
    collect(folder, args.step if trial else "base", resume=args.resume)
    report = budgets.compare(controls, folder if trial else None, args.pin)
    with (out / (args.step + ".json")).open("x") as f:
        json.dump(report, f, indent=2, allow_nan=False)
    print(report["pin"], report["verdict"], report["surfaces"], report["work_issues"])
    return budgets.EXIT[report["verdict"]]


if __name__ == "__main__":
    sys.exit(main())
