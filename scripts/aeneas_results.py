#!/usr/bin/env python3
"""Reuses Aeneas Lean proof results that main's CI already proved on the same input.

An Aeneas result depends only on the proof sources and tools under rust/proofs/, the checked crates (rust/minga-wire and rust/minga-model), the Rust workspace build inputs (rust/Cargo.toml, rust/Cargo.lock, rust/rust-toolchain.toml, rust/.cargo/), this script, the CI job that runs them, and the Linux host platform.

    scripts/aeneas_results.py select --results DIR [--github-output FILE]
        Prints whether the proof run is reused or checked, and writes `run=true|false` to FILE.
    scripts/aeneas_results.py record --results DIR
        Writes aeneas.json after a full passing Aeneas proof run.

Nothing in a cached record is believed on its word. A record is reused only when the GitHub API says its run is a ci.yml run of this repository on main for the commit the record names, that run's "Rust proofs (Aeneas)" job succeeded, and the proof fingerprint at that commit, computed from git, equals the fingerprint now.
"""

import argparse
import hashlib
import json
import os
import platform
import re
import subprocess
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
FORMAT = 1
WORKFLOW = ".github/workflows/ci.yml"
JOB = "rust-proofs-aeneas"
JOB_NAME = "Rust proofs (Aeneas)"
PROVED_CRATES = ("minga-wire", "minga-model")
PROVED_WORKSPACE_MEMBERS = frozenset({"minga-wire", "minga-model", "reference"})
INPUT_PATHS = [
    "rust/proofs",
    "rust/minga-wire",
    "rust/minga-model",
    "rust/.cargo",
    "rust/rust-toolchain.toml",
    "scripts/aeneas_results.py",
]


def git(root, *args):
    return subprocess.check_output(["git", *args], cwd=root)


def tree(root, rev, paths):
    """Maps each tracked path under `paths` at `rev` to its blob id."""
    output = git(root, "ls-tree", "-r", "-z", rev, "--", *paths)
    entries = {}
    for line in output.split(b"\0"):
        if not line:
            continue
        meta, path = line.split(b"\t", 1)
        kind, blob = meta.split()[1:3]
        if kind == b"blob":
            entries[os.fsdecode(path)] = blob.decode()
    return entries


def job_block(workflow_text, job=JOB):
    """The text of the Aeneas job(s) in ci.yml, so a change to how proofs run invalidates reuse."""
    lines = workflow_text.splitlines()
    blocks = []
    for start, line in enumerate(lines):
        if not re.match(r"^  [A-Za-z0-9_-]+:\s*$", line):
            continue
        name = line.strip()[:-1]
        if name != job and not name.startswith(f"{job}-"):
            continue
        end = len(lines)
        for i in range(start + 1, len(lines)):
            if re.match(r"^  [A-Za-z0-9_-]+:\s*$", lines[i]):
                end = i
                break
        block = lines[start:end]
        while block and (not block[-1].strip() or block[-1].startswith("  #")):
            block.pop()
        blocks.append("\n".join(block) + "\n")
    if not blocks:
        raise ValueError(f"{WORKFLOW} has no {job} job")
    return "\n".join(blocks)


def normalized_workspace_manifest(text):
    """Normalizes rust/Cargo.toml so adding unrelated workspace members does not invalidate proofs."""
    try:
        data = tomllib.loads(text)
    except tomllib.TOMLDecodeError:
        return text
    workspace = data.get("workspace")
    if isinstance(workspace, dict) and isinstance(workspace.get("members"), list):
        data = dict(data)
        workspace = dict(workspace)
        workspace["members"] = sorted(m for m in workspace["members"] if m in PROVED_WORKSPACE_MEMBERS)
        data["workspace"] = workspace
    return json.dumps(data, sort_keys=True)


def proved_lock_closure(text):
    """Returns canonical JSON for only the Cargo.lock closure reachable from minga-wire and minga-model."""
    try:
        data = tomllib.loads(text)
    except tomllib.TOMLDecodeError:
        return text
    packages = data.get("package")
    if not isinstance(packages, list):
        return text
    by_name = {}
    for pkg in packages:
        if isinstance(pkg, dict) and isinstance(pkg.get("name"), str):
            by_name.setdefault(pkg["name"], []).append(pkg)
    if not any(name in by_name for name in PROVED_CRATES):
        return text
    visited = set()
    queue = [name for name in PROVED_CRATES if name in by_name]
    closure = []
    while queue:
        name = queue.pop()
        if name in visited:
            continue
        visited.add(name)
        for pkg in by_name.get(name, []):
            closure.append(pkg)
            for dep in pkg.get("dependencies", []):
                if isinstance(dep, str):
                    dep_name = dep.split()[0]
                    if dep_name not in visited:
                        queue.append(dep_name)
    closure.sort(key=lambda pkg: (pkg.get("name", ""), pkg.get("version", ""), pkg.get("source", "")))
    return json.dumps({"version": data.get("version"), "package": closure}, sort_keys=True)


def workspace_affects_proofs(base_manifest, head_manifest, base_lock, head_lock):
    """Returns True when workspace manifest or Cargo.lock changes can affect minga-wire or minga-model."""
    return (
        normalized_workspace_manifest(base_manifest) != normalized_workspace_manifest(head_manifest)
        or proved_lock_closure(base_lock) != proved_lock_closure(head_lock)
    )


def maybe_git_show(root, rev, path):
    result = subprocess.run(["git", "show", f"{rev}:{path}"], cwd=root, capture_output=True)
    return result.stdout.decode(errors="replace") if result.returncode == 0 else None


def fingerprint(root=ROOT, rev="HEAD"):
    """Hashes every tracked input of the Aeneas proof job at `rev`."""
    entries = tree(root, rev, INPUT_PATHS)
    if not entries:
        raise ValueError(f"No Aeneas inputs found at {rev}")
    digest = hashlib.sha256()
    for path, blob in sorted(entries.items()):
        digest.update(f"{path}\0{blob}\0".encode())
    manifest_text = maybe_git_show(root, rev, "rust/Cargo.toml")
    if manifest_text is not None:
        digest.update(f"rust/Cargo.toml#normalized\0{normalized_workspace_manifest(manifest_text)}\0".encode())
    lock_text = maybe_git_show(root, rev, "rust/Cargo.lock")
    if lock_text is not None:
        digest.update(f"rust/Cargo.lock#proved\0{proved_lock_closure(lock_text)}\0".encode())
    job = job_block(git(root, "show", f"{rev}:{WORKFLOW}").decode())
    digest.update(f"{WORKFLOW}#{JOB}\0{job}".encode())
    return digest.hexdigest()


def host_platform():
    """Returns the Linux distribution and CPU architecture identifier."""
    os_id = "unknown"
    version_id = "unknown"
    os_release = Path("/etc/os-release")
    if os_release.is_file():
        for line in os_release.read_text(encoding="utf-8", errors="replace").splitlines():
            key, sep, value = line.partition("=")
            if not sep:
                continue
            value = value.strip().strip('"')
            if key == "ID":
                os_id = value
            elif key == "VERSION_ID":
                version_id = value
    return f"{os_id}-{version_id}-{platform.machine()}"


def gh_api(path):
    return json.loads(subprocess.check_output(["gh", "api", path]))


def fetch_commit(root, sha):
    """Makes `sha` available locally; the checkout is shallow. Returns False when it cannot be fetched."""
    if subprocess.run(["git", "cat-file", "-e", f"{sha}^{{commit}}"], cwd=root, capture_output=True).returncode == 0:
        return True
    return subprocess.run(["git", "fetch", "--no-tags", "--depth=1", "origin", sha], cwd=root, capture_output=True).returncode == 0


class Verifier:
    """Checks a record's claimed producer against the GitHub API and git, caching per run and per commit."""

    def __init__(self, root, repository, api=gh_api, fetch=fetch_commit):
        self.root, self.repository, self.api, self.fetch = root, repository, api, fetch
        self.runs, self.commits, self.fetched = {}, {}, {}

    def run_problem(self, run_id, attempt, sha):
        key = (run_id, attempt, sha)
        if key not in self.runs:
            self.runs[key] = self._run_problem(run_id, attempt, sha)
        return self.runs[key]

    def _run_problem(self, run_id, attempt, sha):
        base = f"repos/{self.repository}/actions/runs/{run_id}/attempts/{attempt}"
        try:
            run = self.api(base)
            jobs = self.api(f"{base}/jobs?per_page=100").get("jobs", [])
        except (subprocess.CalledProcessError, OSError, ValueError, AttributeError) as error:
            return f"cannot read run {run_id}: {error}"
        facts = [
            (run.get("path") == WORKFLOW, f"run {run_id} is not {WORKFLOW}"),
            ((run.get("repository") or {}).get("full_name") == self.repository, f"run {run_id} is in another repository"),
            ((run.get("head_repository") or {}).get("full_name") == self.repository, f"run {run_id} built another repository's code"),
            (run.get("event") in ("push", "schedule", "workflow_dispatch"), f"run {run_id} is a {run.get('event')} run, not main's"),
            (run.get("head_branch") == "main", f"run {run_id} is on {run.get('head_branch')}, not main"),
            (run.get("head_sha") == sha, f"run {run_id} built {run.get('head_sha')}, not {sha}"),
        ]
        for ok, reason in facts:
            if not ok:
                return reason
        named = [job for job in jobs if job.get("name") == JOB_NAME]
        if len(named) != 1 or named[0].get("conclusion") != "success":
            return f"run {run_id}'s {JOB_NAME} job did not succeed"
        try:
            status = self.api(f"repos/{self.repository}/compare/{sha}...main").get("status")
        except (subprocess.CalledProcessError, OSError, ValueError, AttributeError) as error:
            return f"cannot compare {sha[:12]} with main: {error}"
        if status not in ("ahead", "identical"):
            return f"{sha[:12]} is not on main"
        return None

    def fingerprint_at(self, sha):
        if sha not in self.commits:
            if sha not in self.fetched:
                self.fetched[sha] = self.fetch(self.root, sha)
            if not self.fetched[sha]:
                self.commits[sha] = None
            else:
                try:
                    self.commits[sha] = fingerprint(self.root, sha)
                except (subprocess.CalledProcessError, ValueError):
                    self.commits[sha] = None
        return self.commits[sha]


def read_record(results):
    try:
        record = json.loads((Path(results) / "aeneas.json").read_text())
    except (OSError, ValueError):
        return None
    return record if isinstance(record, dict) else None


def reusable(record, current, plat, verifier):
    """Returns why a record cannot be reused, or None when it can."""
    if record is None:
        return "no readable record"
    sha, run_id, attempt = record.get("sha"), record.get("run_id"), record.get("run_attempt")
    checks = [
        (record.get("format") == FORMAT, "an unknown record format"),
        (record.get("fingerprint") == current, "a different fingerprint"),
        (record.get("platform") == plat, f"platform {record.get('platform')}, not {plat}"),
        (isinstance(sha, str) and re.fullmatch(r"[0-9a-f]{40}", sha or ""), "no commit"),
        (isinstance(run_id, str) and run_id.isdigit() and isinstance(attempt, str) and attempt.isdigit(), "no run"),
    ]
    for ok, reason in checks:
        if not ok:
            return reason
    problem = verifier.run_problem(run_id, attempt, sha)
    if problem:
        return problem
    if verifier.fingerprint_at(sha) != current:
        return f"the proof input at {sha[:12]} does not match"
    return None


def select(results, env, root=ROOT, plat=None, verifier=None, out=sys.stdout):
    """Returns True if Aeneas proofs must run, or False when a verified main record is reused."""
    current = fingerprint(root)
    plat = plat or host_platform()
    verifier = verifier or Verifier(root, env["GITHUB_REPOSITORY"])
    server = env.get("GITHUB_SERVER_URL", "https://github.com")
    record = read_record(results) if results else None
    reason = reusable(record, current, plat, verifier) if results else "recorded results are not used on this run"
    if reason is None:
        url = f"{server}/{env['GITHUB_REPOSITORY']}/actions/runs/{record['run_id']}/attempts/{record['run_attempt']}"
        print(f"REUSE aeneas ({current[:12]}): proved on main at {record['sha'][:12]} by {url}", file=out)
        return False
    print(f"CHECK aeneas ({current[:12]}): {reason}", file=out)
    return True


def record(results, env, root=ROOT, plat=None):
    entry = {
        "format": FORMAT,
        "fingerprint": fingerprint(root),
        "platform": plat or host_platform(),
        "sha": env["GITHUB_SHA"],
        "run_id": env["GITHUB_RUN_ID"],
        "run_attempt": env["GITHUB_RUN_ATTEMPT"],
    }
    Path(results).mkdir(parents=True, exist_ok=True)
    target = Path(results) / "aeneas.json"
    partial = target.with_suffix(".json.partial")
    partial.write_text(json.dumps(entry, indent=2) + "\n")
    partial.replace(target)
    return entry


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    commands = parser.add_subparsers(dest="command", required=True)
    choose = commands.add_parser("select")
    choose.add_argument("--results", default="")
    choose.add_argument("--github-output")
    write = commands.add_parser("record")
    write.add_argument("--results", required=True)
    args = parser.parse_args(argv)

    if args.command == "select":
        should_run = select(args.results, os.environ)
        value = "true" if should_run else "false"
        if args.github_output:
            with open(args.github_output, "a") as handle:
                handle.write(f"run={value}\n")
        else:
            print(value)
    else:
        entry = record(args.results, os.environ)
        print(f"Recorded aeneas ({entry['fingerprint'][:12]}) on {entry['platform']}")


if __name__ == "__main__":
    main()
