#!/usr/bin/env python3
"""Reuse compilation from a protected-main run, never its conformance verdict."""

import argparse
import hashlib
from itertools import count
import json
import os
import platform
import re
import shutil
import subprocess
import tempfile
import zipfile
from pathlib import Path

ARCHIVE = "minga-test-ebin.tar"
IDENTITY = "minga-test-ebin-identity.json"
WORKFLOW = ".github/workflows/ci.yml"
# These are Xcode unit-test sources, not part of the Mix project or its compile-time resources.
NATIVE_TESTS = b"macos/Tests/MingaTests/"


def run(*args):
    return subprocess.check_output(args, text=True, timeout=15).strip()


def same_beam_inputs(base):
    if not re.fullmatch(r"[0-9a-f]{40}", base) or run("git", "rev-parse", "HEAD^1") != base:
        return False
    changes = subprocess.check_output(
        ["git", "diff", "--raw", "-z", "--no-ext-diff", "--no-renames", base, "HEAD"], timeout=15
    ).split(b"\0")
    return all(
        path.startswith(NATIVE_TESTS) and path.endswith(b".swift")
        and set(change[1:].split()[:2]) <= {b"000000", b"100644"}
        for change, path in zip(changes[0:-1:2], changes[1:-1:2], strict=True)
    )


def build_identity(source):
    image = os.environ.get("ImageOS")
    version = os.environ.get("ImageVersion")
    if not image or not version or os.environ.get("MIX_ENV") != "test":
        raise ValueError("missing hosted Linux image or test build identity")
    return {
        "source": source,
        "image": image,
        "image_version": version,
        "arch": platform.machine(),
        "checkout": str(Path.cwd().resolve()),
        "beam": run("elixir", "-e", 'IO.write([System.version(), "/", System.otp_release(), "/", :erlang.system_info(:version)])'),
    }


def api(path):
    return json.loads(run("gh", "api", path))


def main_artifacts(repo, source):
    root = f"repos/{repo}/actions"
    name = f"minga-test-ebin-{source}"
    # Look up artifacts, not recent runs: scheduled no-ops can succeed without producing a build.
    for page in count(1):
        artifacts = api(f"{root}/artifacts?name={name}&per_page=100&page={page}")["artifacts"]
        for artifact in artifacts:
            producer = artifact.get("workflow_run") or {}
            run_id = producer.get("id")
            if not (
                artifact.get("name") == name and artifact.get("expired") is False
                and producer.get("head_sha") == source and producer.get("head_branch") == "main"
                and type(run_id) is int and run_id > 0
                and type(artifact.get("id")) is int and artifact["id"] > 0
                and re.fullmatch(r"sha256:[0-9a-f]{64}", artifact.get("digest") or "")
            ):
                continue
            run = api(f"{root}/runs/{run_id}")
            if (
                run.get("id") == run_id and run.get("head_branch") == "main"
                and run.get("head_sha") == source and run.get("path") == WORKFLOW
                and run.get("event") in {"push", "schedule", "workflow_dispatch"}
                and run.get("status") == "completed" and run.get("conclusion") == "success"
                and (run.get("repository") or {}).get("full_name") == repo
                and (run.get("head_repository") or {}).get("full_name") == repo
            ):
                yield artifact, run_id
        if len(artifacts) < 100:
            return


def download(repo, artifact, expected, output):
    with tempfile.TemporaryFile() as payload:
        subprocess.run(
            ["gh", "api", f"repos/{repo}/actions/artifacts/{artifact['id']}/zip"],
            stdout=payload, check=True, timeout=25,
        )
        payload.seek(0)
        if "sha256:" + hashlib.file_digest(payload, "sha256").hexdigest() != artifact["digest"]:
            raise ValueError("downloaded archive does not match the GitHub artifact digest")
        payload.seek(0)
        with zipfile.ZipFile(payload) as files:
            if sorted(files.namelist()) != sorted([ARCHIVE, IDENTITY]):
                raise ValueError("artifact lacks a single build identity and BEAM archive")
            with files.open(IDENTITY) as identity:
                if json.loads(identity.read(8192)) != expected:
                    raise ValueError("protected-main build used different compiler or workspace inputs")
            with files.open(ARCHIVE) as source, output.open("wb") as target:
                shutil.copyfileobj(source, target)


def restore(base, directory):
    if not same_beam_inputs(base):
        print("BEAM reuse unavailable: changes are not limited to native Swift unit tests")
        return False
    repo = os.environ["GITHUB_REPOSITORY"]
    expected = build_identity(base)
    for artifact, run_id in main_artifacts(repo, base):
        with tempfile.TemporaryDirectory(dir=directory) as scratch:
            archive = Path(scratch) / ARCHIVE
            try:
                download(repo, artifact, expected, archive)
            except (OSError, subprocess.SubprocessError, ValueError, zipfile.BadZipFile) as error:
                print(f"BEAM artifact from run {run_id} not eligible: {error}")
                continue
            archive.replace(directory / f"reused-{ARCHIVE}")
        print(f"Reusing compilation from protected-main run {run_id} ({base}); rebuilding and checking corpus now")
        return True
    print("BEAM reuse unavailable: no matching protected-main artifact")
    return False


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="action", required=True)
    sub.add_parser("record")
    sub.add_parser("restore").add_argument("base")
    args = parser.parse_args()
    directory = Path(os.environ["RUNNER_TEMP"])
    if args.action == "record":
        try:
            identity = build_identity(run("git", "rev-parse", "HEAD"))
        except (OSError, subprocess.SubprocessError, ValueError) as error:
            print(f"Not publishing a reusable build identity: {error}")
        else:
            (directory / IDENTITY).write_text(json.dumps(identity) + "\n")
        return
    try:
        reused = restore(args.base, directory)
    except (KeyError, OSError, subprocess.SubprocessError, ValueError) as error:
        print(f"BEAM reuse unavailable: {error}")
        reused = False
    with Path(os.environ["GITHUB_OUTPUT"]).open("a") as output:
        print(f"reused={str(reused).lower()}", file=output)


if __name__ == "__main__":
    main()
