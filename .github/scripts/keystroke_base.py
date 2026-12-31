"""Find a previously qualified main revision for a same-runner latency comparison."""

import os
import subprocess
import sys

import release_ci_coverage as coverage


def previous_main(repo, ancestors):
    # A successful workflow can be a duplicate that skipped every substantive job.
    # Search recent successes, not every commit between this cut and the last passing one.
    endpoint = f"repos/{repo}/actions/workflows/ci.yml/runs?branch=main&status=success&per_page=100"
    page = 1
    while True:
        runs = coverage.api(f"{endpoint}&page={page}")["workflow_runs"]
        for run in runs:
            sha = run["head_sha"]
            if sha not in ancestors or not coverage.run_for_source(run, repo, sha):
                continue
            if coverage.is_noop_run(repo, run):
                continue
            try:
                coverage.require_coverage(repo, sha, run["id"], run["run_attempt"], latest=True)
            except coverage.CoverageSuperseded:
                continue
            print(f"Latency base: {sha} (CI {run['id']} attempt {run['run_attempt']})", file=sys.stderr)
            return sha
        if len(runs) < 100:
            raise ValueError("No earlier main revision with successful release coverage")
        page += 1


if __name__ == "__main__":
    history = subprocess.check_output(["git", "rev-list", "--first-parent", "--skip=1", "HEAD"], text=True)
    print(previous_main(os.environ["GITHUB_REPOSITORY"], set(history.splitlines())))
