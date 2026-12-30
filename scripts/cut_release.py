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
from runner_acquisition import next_retry

CI_WORKFLOW = "ci.yml"
RELEASE_WORKFLOW = "release.yml"
WORKFLOW_RUN_GRACE_SECONDS = 10
WATCH_INTERVAL_SECONDS = 30
# Leave an hour for dispatch and queue handoff before the hosted job's six-hour limit.
HANDOFF_AT = time.monotonic() + 5 * 3600


class ReleaseTitleMismatch(ValueError):
    """A newly dispatched run can briefly show the workflow name instead of its requested title."""


class Continued(Exception):
    """Another Cut Release run owns the same request."""


def read_dispatched_run(endpoint):
    """GitHub can acknowledge a dispatch before its run is visible to GET."""
    for delay in (0, 1, 2, 4, 8, 15, 30):
        if delay:
            print(f"GET {endpoint} returned HTTP 404 after dispatch; retrying in {delay}s.")
            time.sleep(delay)
        result = subprocess.run(["gh", "api", endpoint, "--include"], capture_output=True, text=True)
        if result.returncode:
            if re.match(r"HTTP/\S+ 404\b", result.stdout):
                continue
            raise ValueError(f"GET {endpoint} failed: {result.stderr.strip() or result.returncode}")
        _, separator, body = result.stdout.partition("\n\n")
        if not separator:
            raise ValueError(f"Missing HTTP headers for {endpoint}")
        return json.loads(body)
    raise ValueError(f"GET {endpoint} still returned HTTP 404 after one minute; the workflow was not dispatched again")


def watch_run(repo, run_id, *, ci=None, attempt=1, just_dispatched=False):
    """Follow one child run, including the dependent checks GitHub reruns with an unassigned job."""
    endpoint = f"repos/{repo}/actions/runs/{run_id}"
    url = f"https://github.com/{repo}/actions/runs/{run_id}"
    print(f"Watching {url} from attempt {attempt}")
    stale_polls = 0
    title_polls = 0
    while True:
        run = read_dispatched_run(endpoint) if just_dispatched else coverage.api(endpoint)
        just_dispatched = False
        if run["id"] != run_id or (ci is None and not coverage.run_for_source(run, repo, run["head_sha"])):
            raise ValueError(f"unexpected workflow run: {url}")
        if run["run_attempt"] < attempt:
            stale_polls += 1
            if stale_polls > 10 or attempt > run["run_attempt"] + 1:
                raise ValueError(f"GitHub did not start {url} attempt {attempt}")
        else:
            stale_polls = 0
        if ci is not None:
            try:
                validate_release_run(repo, run, ci)
            except ReleaseTitleMismatch:
                # Even at the handoff deadline, never act on an unconfirmed title.
                if run["status"] == "completed" or title_polls >= 4:
                    raise
                title_polls += 1
                time.sleep(WATCH_INTERVAL_SECONDS)
                continue
        if run["run_attempt"] >= attempt and run["status"] == "completed":
            if run["conclusion"] == "success":
                return run
            job = next_retry(repo, run)
            if job is None:
                raise ValueError(f"{url} ended with {run['conclusion']}; not a confirmed runner shortage")
            if run["run_attempt"] >= 51:
                raise ValueError(f"{url} reached GitHub's limit of 50 reruns. No other jobs or revisions were started.")
            delay = min(60 * 2 ** (run["run_attempt"] - 1), 600)
            print(f"::warning::No runner acquired job {job} in {url} attempt {run['run_attempt']}. Retrying in {delay}s.")
            time.sleep(delay)
            current = coverage.api(endpoint)
            if current["run_attempt"] != run["run_attempt"] or current["status"] != "completed":
                continue  # A maintainer already reran it.
            if ci is not None:
                coverage.require_latest_for_release(repo, ci["head_sha"], ci["id"], ci["run_attempt"])
            else:
                latest = coverage.latest_substantive_run(repo, run["head_sha"], observed_attempt=(run_id, run["run_attempt"]))
                if latest["id"] != run_id:
                    return watch_run(repo, latest["id"], attempt=latest["run_attempt"])
            subprocess.check_call(["gh", "api", "--method", "POST", f"repos/{repo}/actions/jobs/{job}/rerun"])
            # The API can still show the previous terminal attempt immediately after a successful POST.
            attempt = run["run_attempt"] + 1
        if time.monotonic() >= HANDOFF_AT:
            state = f"{ci['id']}:{ci['run_attempt']}:{run_id}:{attempt}" if ci else f"{run_id}:{attempt}"
            successor = dispatch_workflow(repo, "cut-release.yml", resume=state)
            raise Continued(f"Continuing {url} at https://github.com/{repo}/actions/runs/{successor}")
        time.sleep(WATCH_INTERVAL_SECONDS)


def release_titles(ci):
    origin = f"from CI {ci['id']} attempt {ci['run_attempt']}"
    return {"workflow_run": f"Prepare Release Candidate {origin}", "workflow_dispatch": f"Publish rolling release {origin}"}


def validate_release_run(repo, run, ci):
    expected = release_titles(ci)
    if (run["path"] != f".github/workflows/{RELEASE_WORKFLOW}" or run["head_branch"] != "main"
            or run["repository"]["full_name"] != repo or run["head_repository"]["full_name"] != repo
            or run["event"] not in expected):
        raise ValueError("release run does not match the qualified main request")
    if run.get("display_title") != expected[run["event"]]:
        raise ReleaseTitleMismatch("release title does not match the qualified main request")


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


def find_release(repo, ci):
    runs = coverage.api(f"repos/{repo}/actions/workflows/{RELEASE_WORKFLOW}/runs?branch=main&per_page=100")["workflow_runs"]
    # The release's head SHA identifies the workflow checkout, not its triggering CI.
    titles = release_titles(ci)
    return next((run["id"] for run in runs if run["event"] in titles and run["display_title"] == titles[run["event"]]), None)


def ensure_ci_passes(repo, main_sha, *, resume=None):
    if resume:
        ci_run = watch_run(repo, resume[0], attempt=resume[1])
        check_workflow_run = True
    else:
        ci_run = coverage.latest_substantive_run(repo, main_sha)
        check_workflow_run = True
        if not ci_run:
            print(f"Dispatching CI on main (HEAD {main_sha})")
            ci_run = watch_run(repo, dispatch_workflow(repo, CI_WORKFLOW), just_dispatched=True)
        elif ci_run["status"] == "completed" and ci_run["conclusion"] == "success":
            check_workflow_run = False

    qualified_floor = None
    while True:
        if ci_run["status"] != "completed" or ci_run["conclusion"] != "success":
            ci_run = watch_run(repo, ci_run["id"], attempt=ci_run["run_attempt"])

        ci_sha = ci_run["head_sha"]
        identity = (ci_run["id"], ci_run["run_attempt"])
        if coverage.is_noop_run(repo, ci_run):
            ci_run = coverage.latest_substantive_run(repo, ci_sha, observed_attempt=identity)
            if ci_run is None:
                raise ValueError(f"no qualifying main CI attempt found after a duplicate request for {ci_sha}")
            replacement = (ci_run["id"], ci_run["run_attempt"])
            if qualified_floor is not None and replacement < qualified_floor:
                raise ValueError("main run inventory fell behind already qualified coverage")
            check_workflow_run = True
            continue

        try:
            coverage.require_coverage(repo, ci_sha, *identity, latest=True)
        except coverage.CoverageSuperseded as superseded:
            qualified_floor = identity
            ci_run = superseded.newer_run
            print(f"Newer CI run {ci_run['id']} takes precedence for {ci_sha}")
            check_workflow_run = True
        else:
            return ci_run, check_workflow_run


def trigger_and_watch_release(repo, ci_run, *, check_workflow_run):
    ci_sha = ci_run["head_sha"]
    if check_workflow_run:
        time.sleep(WORKFLOW_RUN_GRACE_SECONDS)
    release_run_id = find_release(repo, ci_run)

    just_dispatched = release_run_id is None
    if just_dispatched:
        print(f"Dispatching {RELEASE_WORKFLOW} for {ci_sha} (publish=true)")
        release_run_id = dispatch_workflow(repo, RELEASE_WORKFLOW, source_sha=ci_sha, publish=True,
                                           ci_run_id=str(ci_run["id"]), ci_attempt=str(ci_run["run_attempt"]))

    print(f"Watching release run {release_run_id} for {ci_sha}")
    return watch_run(repo, release_run_id, ci=ci_run, just_dispatched=just_dispatched)["id"]


def published_tag(repo, sha, release_run_id):
    # A stale candidate skips the publish step and can still have a green workflow.
    # The publisher job also covers the tap update. Use its latest execution, including inherited success.
    data = coverage.api(f"repos/{repo}/actions/runs/{release_run_id}/jobs?filter=latest&per_page=100")
    publishers = [job for job in data["jobs"] if job["name"] == "Publish the rolling release and Homebrew packages"]
    if data["total_count"] != len(data["jobs"]) or len(publishers) != 1 or publishers[0]["conclusion"] != "success":
        raise ValueError(f"No successful publisher for release run {release_run_id}")
    tags = [match[1] for step in publishers[0]["steps"] if step["conclusion"] == "success"
            and (match := re.fullmatch(r"Publish verified prerelease (v\d+\.\d+\.\d+-dev\.\d+)", step["name"]))]
    if len(tags) != 1:
        raise ValueError(f"No published candidate for run {release_run_id}; check for a stale or skipped release")
    release = coverage.api(f"repos/{repo}/releases/tags/{tags[0]}")
    if release["draft"] or not release["published_at"] or release["target_commitish"] != sha or release["tag_name"] != tags[0]:
        raise ValueError(f"No published rolling release {tags[0]} for {sha}")
    return tags[0]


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


def scheduled_recovery(repo, run_id):
    """Attach only to the first proven shortage on the automatic scheduled path."""
    endpoint = f"repos/{repo}/actions/runs"
    run = coverage.api(f"{endpoint}/{int(run_id)}")
    if run["run_attempt"] != 1 or run["conclusion"] != "failure":
        return None  # Another watcher already picked it up.
    if run["path"] == coverage.WORKFLOW:
        ci = run
        state = f"{run['id']}:1"
    elif run["path"] == f".github/workflows/{RELEASE_WORKFLOW}" and run["event"] == "workflow_run":
        match = re.fullmatch(r"Prepare Release Candidate from CI ([0-9]+) attempt ([0-9]+)", run["display_title"])
        if not match:
            return None
        ci = coverage.api(f"{endpoint}/{match[1]}/attempts/{match[2]}")
        validate_release_run(repo, run, ci)
        state = f"{ci['id']}:{ci['run_attempt']}:{run['id']}:1"
    else:
        return None
    if ci["event"] != "schedule" or not coverage.run_for_source(ci, repo, ci["head_sha"]):
        return None
    return state if next_retry(repo, run) is not None else None


def cut_release(repo, *, summary_file=None, resume=""):
    if resume:
        if not re.fullmatch(r"[1-9]\d*:[1-9]\d*(?::[1-9]\d*:[1-9]\d*)?", resume):
            raise ValueError("invalid Cut Release continuation")
        state = tuple(map(int, resume.split(":")))
        if len(state) == 4:
            ci_id, attempt, release_id, release_attempt = state
            ci_run = coverage.api(f"repos/{repo}/actions/runs/{ci_id}/attempts/{attempt}")
            coverage.require_latest_for_release(repo, ci_run["head_sha"], ci_id, attempt)
            release_run_id = watch_run(repo, release_id, ci=ci_run, attempt=release_attempt)["id"]
        else:
            ci_run, check = ensure_ci_passes(repo, None, resume=state)
            release_run_id = trigger_and_watch_release(repo, ci_run, check_workflow_run=check)
    else:
        main_sha = coverage.api(f"repos/{repo}/commits/main")["sha"]
        if not re.fullmatch(r"[0-9a-f]{40}", main_sha):
            raise ValueError(f"unexpected main SHA: {main_sha}")
        ci_run, check = ensure_ci_passes(repo, main_sha)
        release_run_id = trigger_and_watch_release(repo, ci_run, check_workflow_run=check)
    tag = published_tag(repo, ci_run["head_sha"], release_run_id)
    print(f"Published https://github.com/{repo}/releases/tag/{tag}")
    write_summary(summary_file, repo, ci_run["head_sha"], ci_run["id"], release_run_id)
    return ci_run["id"], ci_run["head_sha"], release_run_id


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("repo")
    parser.add_argument("--resume", default="")
    parser.add_argument("--recover", default="")
    parser.add_argument("--summary-file", default=os.environ.get("GITHUB_STEP_SUMMARY"))
    args = parser.parse_args()
    try:
        if args.recover:
            args.resume = scheduled_recovery(args.repo, args.recover)
            if not args.resume:
                print("No unhandled scheduled runner shortage.")
                return
        cut_release(args.repo, summary_file=args.summary_file, resume=args.resume)
    except Continued as continuation:
        print(continuation)
        if args.summary_file:
            with open(args.summary_file, "a", encoding="utf-8") as handle:
                print(continuation, file=handle)
    except (KeyError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Cut release failed: {error}\n")


if __name__ == "__main__":
    main()
