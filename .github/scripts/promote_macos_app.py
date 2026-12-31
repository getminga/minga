"""Promote the optimized Xcode product of a qualified protected-main CI run."""

import argparse
from collections import deque
from datetime import datetime, timezone
import json
import os
from pathlib import Path, PurePosixPath
import platform
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unicodedata
import zipfile

# The release job runs from the selected source tree. Import the verifier from this script's trusted checkout.
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
from release_candidate import (
    Archive, SHA, artifact_ref, decode_json, positive_int, read_json, require, timestamp,
    validate_context, write_json,
)

REPOSITORY = "getminga/minga"
JOB = "Swift (macOS worker)"
UPLOAD = "Upload the optimized Release app for promotion"
APP = "Minga.app"
TAR = f"{APP}.tar"
IDENTITY = "identity.json"
PINS = Path("scripts/release_erts_sources.json")
MAX_TAR_SIZE = 512 * 1024 * 1024
MAX_MEMBERS = 10_000
REGULAR_TYPES = (tarfile.REGTYPE, tarfile.AREGTYPE)
RESOURCES = f"{APP}/Contents/Resources"
ASSEMBLY_OUTPUTS = (f"{RESOURCES}/release", f"{RESOURCES}/bin/minga-mcp")
EXECUTABLES = (f"{APP}/Contents/MacOS/Minga", *(f"{RESOURCES}/bin/{name}" for name in (
    "minga", "minga-headless", "minga-ipc",
)))


def artifact_name(source, attempt):
    return f"minga-macos-release-{source}-{attempt}"


def inventory(endpoint, field):
    pages = json.loads(subprocess.check_output(["gh", "api", "--paginate", "--slurp", endpoint]))
    items = [item for page in pages for item in page[field]]
    require(pages and all(page["total_count"] == len(items) for page in pages), f"incomplete CI {field} inventory")
    return items


def select_artifact(source, run_id, qualified_attempt, jobs, artifacts_for_name):
    """Bind only the latest execution of the producing job in this qualified run."""
    matching = [job for job in jobs if job.get("name") == JOB]
    require(all(job.get("head_sha") == source and job.get("run_id") == run_id
                and positive_int(job.get("run_attempt")) for job in matching), "wrong Swift job provenance")
    eligible = [job for job in matching if job["run_attempt"] <= qualified_attempt]
    require(eligible, "no Swift build in the qualified CI run")
    attempt = max(job["run_attempt"] for job in eligible)
    producers = [job for job in eligible if job["run_attempt"] == attempt]
    require(len(producers) == 1, "ambiguous Swift job in the producing CI attempt")
    producer = producers[0]
    require(producer.get("status") == "completed" and producer.get("conclusion") == "success",
            "latest Swift build did not succeed")
    uploads = [step for step in producer["steps"] if step.get("name") == UPLOAD]
    require(len(uploads) == 1 and uploads[0].get("conclusion") == "success", "Swift build did not upload a Release app")

    name = artifact_name(source, attempt)
    artifacts = artifacts_for_name(name)
    require(len(artifacts) == 1, "missing or ambiguous Release app for producing CI attempt")
    artifact = artifacts[0]
    run = artifact.get("workflow_run") or {}
    require(artifact.get("name") == name and positive_int(artifact.get("id"))
            and run.get("id") == run_id and run.get("head_sha") == source and run.get("head_branch") == "main"
            and positive_int(run.get("repository_id")) and run.get("head_repository_id") == run["repository_id"],
            "wrong Release app artifact provenance")
    require(artifact.get("expired") is False and timestamp(artifact.get("expires_at")) > datetime.now(timezone.utc),
            "Release app artifact expired")
    # GitHub can finalize artifact metadata after the upload step ends, while the producer is still running its post steps.
    require(timestamp(uploads[0].get("started_at")) <= timestamp(artifact.get("created_at"))
            <= timestamp(producer.get("completed_at")), "Release app was not uploaded by the producing Swift job")
    require(valid_digest(artifact.get("digest")), "missing Release app ZIP digest")
    return {**artifact_ref(artifact), "run_attempt": attempt}


def valid_digest(value):
    return isinstance(value, str) and re.fullmatch(r"sha256:[0-9a-f]{64}", value) is not None


def resolve(repo, source, run_id, qualified_attempt):
    # Release preparation has already checked the exact CI coverage verdict and workflow identity.
    require(repo == REPOSITORY and SHA.fullmatch(source) and positive_int(run_id) and positive_int(qualified_attempt),
            "invalid protected-main CI identity")
    run = f"repos/{repo}/actions/runs/{run_id}"
    # filter=all includes executions from earlier attempts that selective reruns did not repeat.
    jobs = inventory(f"{run}/jobs?filter=all&per_page=100", "jobs")
    return select_artifact(source, run_id, qualified_attempt, jobs, lambda name: inventory(
        f"{run}/artifacts?name={name}&per_page=100", "artifacts",
    ))


def build_identity(repo, source, run_id, attempt):
    require(platform.machine() == "arm64", "Release app requires an Apple Silicon build host")
    pinned = read_json(PINS)["macos_build_environment"]
    env = {**os.environ, "DEVELOPER_DIR": pinned["developer_dir"]}
    xcode = subprocess.check_output(["/usr/bin/xcodebuild", "-version"], env=env, text=True).strip()
    require(xcode == f'Xcode {pinned["xcode_version"]}\nBuild version {pinned["xcode_build"]}',
            "active Xcode differs from the exact source pin")
    sdk = subprocess.check_output(["/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-version"],
                                  env=env, text=True).strip()
    require(re.fullmatch(r"\d+(?:\.\d+)+", sdk), "missing macOS SDK version")
    return {"repository": repo, "source_sha": source, "run_id": run_id, "run_attempt": attempt,
            "configuration": "Release", "arch": "arm64", "xcode": xcode,
            "developer_dir": pinned["developer_dir"], "sdk": sdk}


def validate_members(entries):
    members = {}
    names = set()
    links = []
    for member in entries:
        path = PurePosixPath(member.name)
        key = unicodedata.normalize("NFD", member.name).casefold()
        require(str(path) == member.name and path.parts[:1] == (APP,) and ".." not in path.parts
                and "\\" not in member.name and "\0" not in member.name, f"unsafe app member: {member.name!r}")
        require(key not in names and len(names) < MAX_MEMBERS, f"duplicate or excessive app member: {member.name!r}")
        require(member.type in (*REGULAR_TYPES, tarfile.DIRTYPE, tarfile.SYMTYPE)
                and member.sparse is None and not member.mode & 0o7000, f"unsupported app member: {member.name!r}")
        names.add(key)
        members[path] = member
        if member.issym():
            links.append(member)

    root = PurePosixPath(APP)
    for path in members:
        require(path == root or (path.parent in members and members[path.parent].isdir()),
                f"app member lacks a real parent directory: {path}")
    for name in (f"{APP}/Contents/Info.plist", *EXECUTABLES):
        member = members.get(PurePosixPath(name))
        require(member is not None and member.type in REGULAR_TYPES and member.size > 0
                and (name not in EXECUTABLES or member.mode & 0o100), f"missing app product file: {name}")
    require(all(name.casefold() not in names for name in ASSEMBLY_OUTPUTS),
            "CI product already contains assembled release files")

    for link in links:
        # Follow archive-relative links component by component, including through other links. A lexical
        # normalization alone is wrong when a path uses '..' after traversing a symlink.
        path = PurePosixPath(link.name).parent
        pending = deque()
        hops = 0
        while True:
            target = PurePosixPath(link.linkname)
            hops += 1
            require(hops <= 40 and not target.is_absolute() and target.parts
                    and "\\" not in link.linkname and "\0" not in link.linkname,
                    f"unsafe app symlink: {link.name!r}")
            pending.extendleft(reversed(target.parts))
            while pending:
                part = pending.popleft()
                if part == "..":
                    require(path != root, f"app symlink escapes bundle: {link.name!r}")
                    path = path.parent
                    continue
                member = members.get(path / part)
                require(member is not None, f"dangling app symlink: {link.name!r}")
                if member.issym():
                    link = member
                    break
                require(not pending or member.isdir(), f"app symlink traverses a non-directory: {link.name!r}")
                path /= part
            else:
                break

    return members.values(), links


def extract_app(archive, destination):
    with tarfile.open(archive, "r:") as bundle:
        members, links = validate_members(bundle)
        bundle.extractall(destination, (member for member in members if not member.issym()),
                          filter=lambda member, _: member.replace(uid=None, gid=None, uname=None, gname=None, deep=False))
        for link in links:
            path = destination / link.name
            require(path.parent.resolve(strict=True) == path.parent, f"app symlink has an aliased parent: {link.name!r}")
            path.symlink_to(link.linkname)


def record(app, output):
    repo, source = os.environ["GITHUB_REPOSITORY"], os.environ["GITHUB_SHA"]
    require(repo == REPOSITORY and source == subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip(),
            "Release app checkout does not match protected-main CI source")
    identity = build_identity(repo, source, int(os.environ["GITHUB_RUN_ID"]), int(os.environ["GITHUB_RUN_ATTEMPT"]))
    output.mkdir()
    with tarfile.open(output / TAR, "w:") as archive:
        archive.add(app, arcname=APP)
        validate_members(archive.members)
    require((output / TAR).stat().st_size <= MAX_TAR_SIZE, "oversized Release app tar")
    write_json(output / IDENTITY, identity)


def restore_downloaded(downloads, ref, expected, destination):
    require(not destination.exists() and not destination.is_symlink(), "Release app destination already exists")
    with Archive(downloads, ref, {TAR, IDENTITY}) as artifact:
        # Archive checks the raw ZIP digest before opening it or reading any entries.
        identity = decode_json(artifact.bounded(IDENTITY))
        require(identity == expected and positive_int(identity["run_id"]) and positive_int(identity["run_attempt"]),
                "CI Release app source, attempt or toolchain mismatch")
        require(0 < artifact.zip.getinfo(TAR).file_size <= MAX_TAR_SIZE, "invalid Release app tar size")
        with tempfile.TemporaryDirectory(dir=destination.parent) as temporary:
            stage = Path(temporary).resolve()
            tar_path = stage / TAR
            with artifact.zip.open(TAR) as source, tar_path.open("wb") as target:
                shutil.copyfileobj(source, target)
            extracted = stage / "extracted"
            extract_app(tar_path, extracted)
            require(not any(os.path.lexists(extracted / name) for name in ASSEMBLY_OUTPUTS),
                    "assembly output already exists on target filesystem")
            extracted.rename(destination)


def restore(ref, context, output):
    require(context["repository"] == REPOSITORY and context.get("channel") == "homebrew",
            "Release app promotion requires protected-main rolling context")
    source, coverage = context["source_sha"], context["coverage"]
    require(isinstance(ref, dict) and positive_int(ref.get("id")) and valid_digest(ref.get("digest"))
            and positive_int(ref.get("run_attempt")) and ref["run_attempt"] <= coverage["run_attempt"]
            and ref.get("name") == artifact_name(source, ref["run_attempt"]), "invalid Release app artifact reference")
    identity = build_identity(REPOSITORY, source, coverage["run_id"], ref["run_attempt"])
    with tempfile.TemporaryDirectory(dir=output.parent) as temporary:
        with (Path(temporary) / f'{ref["id"]}.zip').open("wb") as archive:
            subprocess.run(["gh", "api", f'repos/{REPOSITORY}/actions/artifacts/{ref["id"]}/zip'],
                           stdout=archive, check=True)
        restore_downloaded(temporary, ref, identity, output)
    print(f'Restored Release app from CI run {coverage["run_id"]} attempt {ref["run_attempt"]}, artifact {ref["id"]}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="action", required=True)
    producer = sub.add_parser("record")
    producer.add_argument("app", type=Path)
    producer.add_argument("output", type=Path)
    selection = sub.add_parser("resolve")
    selection.add_argument("repo")
    selection.add_argument("source")
    selection.add_argument("run_id", type=int)
    selection.add_argument("attempt", type=int)
    consumer = sub.add_parser("restore")
    consumer.add_argument("ref")
    consumer.add_argument("context", type=Path)
    consumer.add_argument("output", type=Path)
    args = parser.parse_args()
    try:
        if args.action == "record":
            record(args.app, args.output)
        elif args.action == "resolve":
            print(json.dumps(resolve(args.repo, args.source, args.run_id, args.attempt), separators=(",", ":")))
        else:
            restore(decode_json(args.ref), validate_context(read_json(args.context)), args.output)
    except (KeyError, OSError, ValueError, subprocess.SubprocessError, zipfile.BadZipFile, tarfile.TarError) as error:
        parser.exit(1, f"CI Release app unavailable: {error}\n")


if __name__ == "__main__":
    main()
