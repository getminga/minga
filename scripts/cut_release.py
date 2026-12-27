#!/usr/bin/env python3
"""Ensure full main CI passes for main HEAD, then trigger and watch the release workflow."""

import argparse
import json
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


def dispatch_workflow(repo, workflow_file, **inputs):
    request = {"ref": "main"}
    if inputs:
        request["inputs"] = inputs
    response = subprocess.check_output(
        ["gh", "api", "--method", "POST", "-H", "X-GitHub-Api-Version: 2026-03-10", f"repos/{repo}/actions/workflows/{workflow_file}/dispatches", "--input", "-"],
        input=json.dumps(request),
        text=True,
    )
    return json.loads(response)["workflow_run_id"]


def find_workflow_run_release(repo, ci_run_id, ci_attempt):
    runs = coverage.api(f"repos/{repo}/actions/workflows/{RELEASE_WORKFLOW}/runs?branch=main&event=workflow_run&per_page=10")["workflow_runs"]
    # The release's head SHA identifies the workflow checkout, not its triggering CI.
    title = f"Prepare Release Candidate from CI {ci_run_id} attempt {ci_attempt}"
    return next((run["id"] for run in runs if run.get("display_title") == title), None)


def ensure_ci_passes(repo, main_sha):
    latest = coverage.latest_substantive_run(repo, main_sha)
    if latest and ci_run_has_release_coverage(repo, latest):
        print(f"Reusing passing CI run {latest['id']} for {main_sha}")
        return latest, False

    if latest and latest.get("status") in ("queued", "in_progress", "waiting"):
        ci_run_id = latest["id"]
    else:
        print(f"Dispatching CI on main (HEAD {main_sha})")
        ci_run_id = dispatch_workflow(repo, CI_WORKFLOW)

    print(f"Watching CI run {ci_run_id}")
    watch_run(repo, ci_run_id)
    ci_run = coverage.api(f"repos/{repo}/actions/runs/{ci_run_id}")
    coverage.require_coverage(repo, ci_run["head_sha"], ci_run_id, ci_run["run_attempt"], latest=True)
    return ci_run, True


def trigger_and_watch_release(repo, ci_run, *, check_workflow_run):
    release_run_id = None
    ci_sha = ci_run["head_sha"]
    if check_workflow_run:
        time.sleep(WORKFLOW_RUN_GRACE_SECONDS)
        release_run_id = find_workflow_run_release(repo, ci_run["id"], ci_run["run_attempt"])

    if release_run_id is None:
        print(f"Dispatching {RELEASE_WORKFLOW} for {ci_sha} (publish=true)")
        release_run_id = dispatch_workflow(repo, RELEASE_WORKFLOW, source_sha=ci_sha, publish=True)

    print(f"Watching release run {release_run_id} for {ci_sha}")
    watch_run(repo, release_run_id)
    return release_run_id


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
    ci_run, check_workflow_run = ensure_ci_passes(repo, main_sha)
    release_run_id = trigger_and_watch_release(repo, ci_run, check_workflow_run=check_workflow_run)
    write_summary(summary_file, repo, ci_run["head_sha"], ci_run["id"], release_run_id)
    return ci_run["id"], ci_run["head_sha"], release_run_id


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("repo")
    parser.add_argument("--summary-file", default=os.environ.get("GITHUB_STEP_SUMMARY"))
    args = parser.parse_args()
    try:
        cut_release(args.repo, summary_file=args.summary_file)
    except (KeyError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Cut release failed: {error}\n")


if __name__ == "__main__":
    main()
