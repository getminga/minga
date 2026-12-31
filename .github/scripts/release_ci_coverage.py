#!/usr/bin/env python3
"""Qualify a rolling candidate against the recorded verdict of its exact push CI attempt."""

import argparse
import json
import re
import subprocess
import time


WORKFLOW = ".github/workflows/ci.yml"
VERDICT = "Release coverage"
RUN_BASELINE = ".github/rolling-release-run-baseline"


class CoverageSuperseded(ValueError):
    def __init__(self, newer_run):
        super().__init__("release coverage has been superseded")
        self.newer_run = newer_run


def api(path):
    return json.loads(subprocess.check_output(["gh", "api", path]))


def run_for_source(run, repo, source):
    return (run.get("path") == WORKFLOW and run.get("event") in ("push", "schedule", "workflow_dispatch")
            and run.get("head_branch") == "main" and run.get("head_sha") == source
            and (run.get("repository") or {}).get("full_name") == repo
            and (run.get("head_repository") or {}).get("full_name") == repo)


def is_noop_run(repo, run):
    """A duplicate main request is not a new coverage verdict."""
    if run.get("event") not in ("schedule", "workflow_dispatch") or run.get("status") != "completed" or run.get("conclusion") != "success":
        return False
    run_id = run.get("id")
    attempt = run.get("run_attempt")
    if type(run_id) is not int or run_id < 1 or type(attempt) is not int or attempt < 1:
        return False
    data = api(f"repos/{repo}/actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100")
    jobs = data["jobs"]
    if data.get("total_count") != len(jobs):
        return False
    verdicts = [job for job in jobs if job.get("name") == VERDICT]
    return len(verdicts) == 1 and verdicts[0].get("conclusion") == "skipped"


def list_source_runs(repo, source):
    """Fetch all CI runs on main for source across pages, failing closed on truncated inventory."""
    base_path = f"repos/{repo}/actions/workflows/ci.yml/runs?branch=main&head_sha={source}&per_page=100"
    data = api(base_path)
    total_count = data["total_count"]
    if type(total_count) is not int or total_count < 0:
        raise ValueError("incomplete source CI run inventory")
    all_runs = list(data["workflow_runs"])
    page = 2
    while len(all_runs) < total_count:
        next_page = api(f"{base_path}&page={page}")
        page_runs = next_page["workflow_runs"]
        if not page_runs:
            raise ValueError("incomplete source CI run inventory")
        all_runs.extend(page_runs)
        page += 1
    if len(all_runs) < total_count:
        raise ValueError("incomplete source CI run inventory")
    return [candidate for candidate in all_runs if run_for_source(candidate, repo, source)]


def needs_main_ci(repo, source, run_id, event, *, cut_release=False):
    """Called only while holding CI's per-source concurrency lock."""
    def covered(sha, newer_than=0):
        for run in sorted(list_source_runs(repo, sha), key=lambda r: r["id"], reverse=True):
            # Another request queued behind this one cannot have a verdict yet.
            if run["id"] == run_id or run["status"] in ("pending", "queued") or is_noop_run(repo, run):
                continue
            if run["id"] <= newer_than:
                return False
            if run["conclusion"] != "success":
                # Only an explicit manual CI request can repeat a failed build. Cut Release adopts the earlier verdict.
                return (event == "schedule" or cut_release) and sha == source and run["status"] == "completed"
            require_coverage(repo, sha, run["id"], run["run_attempt"])
            return True
        return False

    if covered(source):
        return False
    if event == "schedule":
        head = api(f"repos/{repo}/branches/main")["commit"]["sha"]
        if head != source and covered(head, run_id):
            return False
    return True


def latest_substantive_run(repo, source, *, observed_attempt=None):
    """Return the newest non-no-op CI run, requiring the inventory to include any observed attempt or its rerun."""
    runs = list_source_runs(repo, source)
    if observed_attempt is not None:
        observed_id, attempt = observed_attempt
        if not any(run["id"] == observed_id and run["run_attempt"] >= attempt for run in runs):
            raise ValueError("main run inventory is missing the observed CI attempt")
    runs.sort(key=lambda item: item["id"], reverse=True)
    for candidate in runs:
        if is_noop_run(repo, candidate):
            continue
        return candidate
    return None


def require_coverage(repo, source, run_id, attempt, *, latest=False):
    if not re.fullmatch(r"[0-9a-f]{40}", source) or run_id < 1 or attempt < 1:
        raise ValueError("invalid source or CI attempt identity")
    root = f"repos/{repo}/actions"
    endpoint = f"{root}/runs/{run_id}/attempts/{attempt}"
    run = api(endpoint)
    if (not run_for_source(run, repo, source) or run.get("id") != run_id or run.get("run_attempt") != attempt
            or run.get("status") != "completed" or run.get("conclusion") != "success"):
        raise ValueError("expected successful protected-main push CI for the exact source and attempt")

    data = api(f"{endpoint}/jobs?per_page=100")
    jobs = data["jobs"]
    if data["total_count"] != len(jobs):
        raise ValueError("incomplete CI attempt job inventory")
    verdicts = [job for job in jobs if job.get("name") == VERDICT]
    if len(verdicts) != 1:
        raise ValueError("expected one release coverage verdict for the CI attempt")
    job = verdicts[0]
    if (job.get("head_sha") != source or job.get("run_id") != run_id or job.get("run_attempt") != attempt
            or job.get("status") != "completed" or job.get("conclusion") != "success"):
        raise ValueError("the exact CI attempt did not pass release coverage")

    if latest:
        runs = sorted(list_source_runs(repo, source), key=lambda item: item["id"], reverse=True)
        expected = (run_id, attempt)
        for candidate in runs:
            identity = (candidate["id"], candidate["run_attempt"])
            if identity == expected:
                return
            if identity < expected:
                break
            if not is_noop_run(repo, candidate):
                raise CoverageSuperseded(candidate)
        raise ValueError("qualified CI attempt is missing from the main run inventory")


def require_latest_for_release(repo, source, run_id, attempt):
    # The next serialized request can be visible before it records its skipped verdict.
    # Never waive freshness: give that request time to finish, then check again.
    for poll in range(31):
        try:
            return require_coverage(repo, source, run_id, attempt, latest=True)
        except CoverageSuperseded as error:
            if error.newer_run["status"] == "completed" or poll == 30:
                raise
            time.sleep(10)


def resolve_latest_coverage(repo, source):
    """Find and verify the latest substantive passing CI run on main for source."""
    if not re.fullmatch(r"[0-9a-f]{40}", source):
        raise ValueError("invalid source or CI attempt identity")
    run = latest_substantive_run(repo, source)
    if run is None:
        raise ValueError(f"no passing main CI run exists for {source}")
    require_coverage(repo, source, run["id"], run["run_attempt"], latest=True)
    return run


def source_generation(source):
    history = subprocess.check_output(["git", "rev-list", "--first-parent", "refs/remotes/origin/main"], text=True).splitlines()
    try:
        return len(history) - history.index(source)
    except ValueError as error:
        raise ValueError("rolling source is not on protected main first-parent history") from error


def rolling_generation(source, workflow, run_number):
    # The first main revision with the baseline bounds the numbers issued by the old workflow.
    cutover = subprocess.check_output([
        "git", "log", "--first-parent", "--diff-merges=first-parent", "--diff-filter=A", "--no-patch", "-1", "--format=%H",
        workflow, "--", RUN_BASELINE,
    ], text=True).strip()
    if not cutover:
        return source_generation(source)
    baseline = int(subprocess.check_output(["git", "show", f"{cutover}:{RUN_BASELINE}"], text=True))
    if type(run_number) is not int or run_number <= baseline:
        raise ValueError("rolling release run must be after the cutover run baseline")
    ceiling = int(subprocess.check_output(["git", "rev-list", "--count", "--first-parent", cutover], text=True))
    return ceiling + run_number - baseline


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("repo")
    parser.add_argument("source")
    parser.add_argument("run_id", nargs="?", type=int)
    parser.add_argument("attempt", nargs="?", type=int)
    parser.add_argument("--latest", action="store_true")
    parser.add_argument("--resolve-latest", action="store_true")
    args = parser.parse_args()
    if args.resolve_latest:
        if args.run_id is not None or args.attempt is not None:
            parser.error("run_id and attempt cannot be used with --resolve-latest")
    elif args.run_id is None or args.attempt is None:
        parser.error("run_id and attempt are required unless --resolve-latest is set")
    try:
        if args.resolve_latest:
            run = resolve_latest_coverage(args.repo, args.source)
            print(json.dumps({"id": run["id"], "run_attempt": run["run_attempt"]}))
        elif args.latest:
            require_latest_for_release(args.repo, args.source, args.run_id, args.attempt)
        else:
            require_coverage(args.repo, args.source, args.run_id, args.attempt)
    except (KeyError, TypeError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Release coverage unavailable: {error}\n")


if __name__ == "__main__":
    main()
