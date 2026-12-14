#!/usr/bin/env python3
"""Ensure full main CI passes for main HEAD, then trigger and watch the release workflow."""

import argparse
import os
import re
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import release_ci_coverage as coverage

CI_WORKFLOW = "ci.yml"
RELEASE_WORKFLOW = "release.yml"
POLL_INTERVAL_SECONDS = 5
DISPATCH_TIMEOUT_SECONDS = 120
WORKFLOW_RUN_GRACE_SECONDS = 10
WATCH_INTERVAL_SECONDS = 15


def run_gh(args):
    subprocess.check_call(["gh", *args])


def watch_run(repo, run_id):
    run_gh(["run", "watch", str(run_id), "--repo", repo, "--interval", str(WATCH_INTERVAL_SECONDS), "--exit-status"])


def ci_run_has_release_coverage(repo, run):
    if run.get("status") != "completed" or run.get("conclusion") != "success":
        return False
    jobs_data = coverage.api(f"repos/{repo}/actions/runs/{run['id']}/attempts/{run['run_attempt']}/jobs?per_page=100")
    if jobs_data.get("total_count") != len(jobs_data.get("jobs", [])):
        return False
    verdicts = [job for job in jobs_data["jobs"] if job.get("name") == coverage.VERDICT]
    return len(verdicts) == 1 and verdicts[0].get("conclusion") == "success"


def latest_ci_run_for_sha(repo, sha):
    runs = coverage.api(f"repos/{repo}/actions/workflows/{CI_WORKFLOW}/runs?branch=main&head_sha={sha}&per_page=20").get("workflow_runs", [])
    matching = [run for run in runs if coverage.run_for_source(run, repo, sha)]
    return max(matching, key=lambda run: run["id"], default=None)


def latest_workflow_run_id(repo, workflow_file):
    runs = coverage.api(f"repos/{repo}/actions/workflows/{workflow_file}/runs?branch=main&per_page=10").get("workflow_runs", [])
    return max((run["id"] for run in runs), default=0)


def wait_for_dispatched_run(repo, workflow_file, min_id, *, timeout=DISPATCH_TIMEOUT_SECONDS, poll_interval=POLL_INTERVAL_SECONDS):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        runs = coverage.api(f"repos/{repo}/actions/workflows/{workflow_file}/runs?branch=main&event=workflow_dispatch&per_page=10").get("workflow_runs", [])
        candidates = [run for run in runs if run["id"] > min_id]
        if candidates:
            return min(candidates, key=lambda run: run["id"])
        time.sleep(poll_interval)
    raise TimeoutError(f"Timed out waiting for dispatched {workflow_file} run after ID {min_id}")


def find_active_workflow_run_release(repo, sha, min_id):
    runs = coverage.api(f"repos/{repo}/actions/workflows/{RELEASE_WORKFLOW}/runs?branch=main&event=workflow_run&per_page=10").get("workflow_runs", [])
    matching = [
        run for run in runs
        if run["id"] > min_id and run.get("head_sha") == sha and run.get("status") in ("queued", "in_progress", "waiting")
    ]
    return max(matching, key=lambda run: run["id"], default=None)


def ensure_ci_passes(repo, main_sha):
    latest = latest_ci_run_for_sha(repo, main_sha)
    if latest and ci_run_has_release_coverage(repo, latest):
        print(f"Reusing passing CI run {latest['id']} for {main_sha}")
        return latest["id"], main_sha

    if latest and latest.get("status") in ("queued", "in_progress", "waiting"):
        print(f"Waiting for in-progress CI run {latest['id']} for {main_sha}")
        watch_run(repo, latest["id"])
        refreshed = coverage.api(f"repos/{repo}/actions/runs/{latest['id']}")
        coverage.require_coverage(repo, main_sha, refreshed["id"], refreshed["run_attempt"], latest=True)
        return refreshed["id"], main_sha

    prev_id = latest_workflow_run_id(repo, CI_WORKFLOW)
    print(f"Dispatching CI on main (HEAD {main_sha})")
    run_gh(["workflow", "run", CI_WORKFLOW, "--repo", repo, "--ref", "main"])
    ci_run = wait_for_dispatched_run(repo, CI_WORKFLOW, prev_id)
    ci_sha = ci_run["head_sha"]
    print(f"Watching CI run {ci_run['id']} for {ci_sha}")
    watch_run(repo, ci_run["id"])
    refreshed = coverage.api(f"repos/{repo}/actions/runs/{ci_run['id']}")
    coverage.require_coverage(repo, ci_sha, refreshed["id"], refreshed["run_attempt"], latest=True)
    return refreshed["id"], ci_sha


def trigger_and_watch_release(repo, ci_sha, prev_release_id, *, check_workflow_run=True):
    if check_workflow_run:
        time.sleep(WORKFLOW_RUN_GRACE_SECONDS)
        existing = find_active_workflow_run_release(repo, ci_sha, prev_release_id)
        if existing:
            print(f"Following workflow_run release {existing['id']} for {ci_sha}")
            watch_run(repo, existing["id"])
            return existing["id"]

    current_max_id = latest_workflow_run_id(repo, RELEASE_WORKFLOW)
    print(f"Dispatching {RELEASE_WORKFLOW} for {ci_sha} (publish=true)")
    run_gh(["workflow", "run", RELEASE_WORKFLOW, "--repo", repo, "--ref", "main", "-f", f"source_sha={ci_sha}", "-f", "publish=true"])
    release_run = wait_for_dispatched_run(repo, RELEASE_WORKFLOW, max(prev_release_id, current_max_id))
    print(f"Watching release run {release_run['id']} for {ci_sha}")
    watch_run(repo, release_run["id"])
    return release_run["id"]


def write_summary(summary_file, repo, ci_sha, ci_run_id, release_run_id):
    if not summary_file:
        return
    lines = [
        "### Cut Release",
        f"- Source SHA: `{ci_sha}`",
        f"- CI run: https://github.com/{repo}/actions/runs/{ci_run_id}",
        f"- Release run: https://github.com/{repo}/actions/runs/{release_run_id}",
    ]
    with open(summary_file, "a", encoding="utf-8") as handle:
        handle.write("\n".join(lines) + "\n")


def cut_release(repo, *, summary_file=None):
    main_sha = coverage.api(f"repos/{repo}/commits/main")["sha"]
    if not re.fullmatch(r"[0-9a-f]{40}", main_sha):
        raise ValueError(f"Invalid main SHA: {main_sha}")
    prev_release_id = latest_workflow_run_id(repo, RELEASE_WORKFLOW)
    already_passing = latest_ci_run_for_sha(repo, main_sha)
    reused_ci = bool(already_passing and ci_run_has_release_coverage(repo, already_passing))
    ci_run_id, ci_sha = ensure_ci_passes(repo, main_sha)
    release_run_id = trigger_and_watch_release(repo, ci_sha, prev_release_id, check_workflow_run=not reused_ci)
    write_summary(summary_file, repo, ci_sha, ci_run_id, release_run_id)
    return ci_run_id, ci_sha, release_run_id


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("repo")
    parser.add_argument("--summary-file", default=os.environ.get("GITHUB_STEP_SUMMARY"))
    args = parser.parse_args()
    try:
        cut_release(args.repo, summary_file=args.summary_file)
    except (KeyError, TimeoutError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Cut release failed: {error}\n")


if __name__ == "__main__":
    main()
