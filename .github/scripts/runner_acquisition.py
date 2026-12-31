"""Identify recoverable Cut Release failures from the exact attempt's jobs and annotations."""

import json
import re
import subprocess
from typing import NamedTuple

import release_ci_coverage


CI = release_ci_coverage.WORKFLOW
RELEASE = ".github/workflows/release.yml"
CI_MAC = "Swift (macOS worker)"
RELEASE_MAC = "Prepare macos_aarch64"
PUBLISHER = "Publish the rolling release and Homebrew packages"
PUBLISH_STEP = re.compile(r"Publish verified prerelease (v\d+\.\d+\.\d+-dev\.\d+)")
GATE = "CI gate"
COVERAGE = release_ci_coverage.VERDICT
SCRIPTS = "Release script checks"
HOSTED_SHORTAGE = "The job was not acquired by Runner of type hosted even after multiple attempts"
GATE_ERROR_PREFIX = "CI gate failed: "
COVERAGE_ERROR = "This attempt needs a passing full CI run on main. Fix any failing checks and select Re-run all jobs."
EXIT_ONE = "Process completed with exit code 1."
BENIGN = ("success", "skipped")
PAGE_SIZE = 100


def _positive_int(value):
    return type(value) is int and value > 0


def _attempt_jobs(root, run_id, attempt):
    endpoint = f"{root}/actions/runs/{run_id}/attempts/{attempt}/jobs?per_page={PAGE_SIZE}"
    jobs = []
    ids = set()
    total = None
    page = 1
    while True:
        data = release_ci_coverage.api(endpoint if page == 1 else f"{endpoint}&page={page}")
        if not isinstance(data, dict):
            return None
        count, batch = data.get("total_count"), data.get("jobs")
        if (not _positive_int(count) or (total is not None and total != count)
                or not isinstance(batch, list) or not 0 < len(batch) <= PAGE_SIZE
                or len(jobs) + len(batch) > count):
            return None
        total = count
        for job in batch:
            if not isinstance(job, dict):
                return None
            job_id, job_attempt, owner = job.get("id"), job.get("run_attempt"), job.get("run_id")
            if (not _positive_int(job_id) or job_id in ids or type(owner) is not int or owner != run_id
                    or not _positive_int(job_attempt) or job_attempt > attempt
                    or not isinstance(job.get("name"), str) or not job["name"]
                    or job.get("status") != "completed"
                    or (job_attempt != attempt and job.get("conclusion") not in BENIGN)):
                return None
            ids.add(job_id)
        jobs.extend(batch)
        if len(jobs) == total:
            return jobs
        page += 1


def _failure_messages(root, job):
    url = job.get("check_run_url")
    if not isinstance(url, str):
        return None
    match = re.fullmatch(fr"https://api\.github\.com/{re.escape(root)}/check-runs/([1-9][0-9]*)", url)
    if not match:
        return None
    annotations = release_ci_coverage.api(f"{root}/check-runs/{match[1]}/annotations?per_page={PAGE_SIZE}")
    # Unlike the jobs endpoint, annotations have no total_count. Do not trust a full page alone.
    if not isinstance(annotations, list) or len(annotations) >= PAGE_SIZE:
        return None
    failures = []
    for annotation in annotations:
        if not isinstance(annotation, dict) or not isinstance(annotation.get("message"), str):
            return None
        level = annotation.get("annotation_level")
        if level == "failure":
            failures.append(annotation["message"])
        elif level not in ("notice", "warning"):
            return None
    return failures


def _unacquired(root, job):
    return (job.get("conclusion") in ("cancelled", "failure")
            and job.get("steps") == []
            and all(job.get(field) in (None, "") for field in ("runner_name", "runner_group_name"))
            and all(job.get(field) is None or (type(job[field]) is int and job[field] == 0)
                    for field in ("runner_id", "runner_group_id"))
            and _failure_messages(root, job) == [HOSTED_SHORTAGE])


def _verdict_error(root, job, step_name):
    steps = job.get("steps")
    if not isinstance(steps, list) or any(
        not isinstance(step, dict) or step.get("status") != "completed"
        or step.get("conclusion") not in (*BENIGN, "failure") for step in steps
    ):
        return None
    if [step.get("name") for step in steps if step["conclusion"] == "failure"] != [step_name]:
        return None
    failures = _failure_messages(root, job)
    if failures is not None:
        specific = [message for message in failures if message != EXIT_ONE]
        if len(specific) == 1:
            return specific[0]
    return None


def _swift_gate_failure(root, gate, jobs):
    error = _verdict_error(root, gate, "Require every substantive job to succeed")
    if error is None or not error.startswith(GATE_ERROR_PREFIX):
        return False
    reasons = json.loads(error.removeprefix(GATE_ERROR_PREFIX))
    # Actions reports an unacquired runner as "abandoned" in `needs` and
    # "cancelled" in REST. On main, the Swift-dependent release scripts are skipped.
    return (isinstance(reasons, dict) and reasons.get("swift-tests") in ("abandoned", "cancelled")
            and (set(reasons) == {"swift-tests"}
                 or (set(reasons) == {"swift-tests", "release-scripts"}
                     and reasons["release-scripts"] == "skipped"
                     and [job.get("conclusion") for job in jobs if job["name"] == SCRIPTS] == ["skipped"])))


class DraftDenied(NamedTuple):
    source_sha: str


def _draft_denial(root, job):
    steps = job.get("steps")
    if not isinstance(steps, list):
        return None
    publish = [s["name"] for s in steps if isinstance(s, dict) and isinstance(s.get("name"), str) and PUBLISH_STEP.fullmatch(s["name"])]
    if len(publish) != 1:
        return None
    error = _verdict_error(root, job, publish[0])
    match = re.fullmatch(r"GitHub denied draft creation for ([0-9a-f]{40}) with the built-in token\.", error or "")
    return DraftDenied(match[1]) if match else None


def next_retry(repo, run) -> int | DraftDenied | None:
    """Only an unassigned runner yields a job ID. A draft denial needs separate proof of workflow changes."""
    run_id, attempt, path = run.get("id"), run.get("run_attempt"), run.get("path")
    if (not _positive_int(run_id) or not _positive_int(attempt) or path not in (CI, RELEASE)
            or run.get("status", "completed") != "completed" or run.get("conclusion") != "failure"):
        return None

    root = f"repos/{repo}"
    try:
        jobs = _attempt_jobs(root, run_id, attempt)
        if jobs is None:
            return None
        if path == RELEASE:
            failures = [job for job in jobs if job.get("conclusion") not in BENIGN]
            if len(failures) == 1 and failures[0]["name"] == PUBLISHER and failures[0]["conclusion"] == "failure":
                return _draft_denial(root, failures[0])
        mac_name = CI_MAC if path == CI else RELEASE_MAC
        mac = None
        verdicts = {}
        for job in jobs:
            name, conclusion = job["name"], job.get("conclusion")
            if name == mac_name:
                if mac is not None:
                    return None
                mac = job
            elif path == CI and name in (GATE, COVERAGE):
                if name in verdicts or conclusion not in (*BENIGN, "failure"):
                    return None
                verdicts[name] = job
            elif conclusion not in BENIGN:
                # In particular, do not choose between independent shortages.
                return None
        if mac is None or not _unacquired(root, mac):
            return None

        gate = verdicts.get(GATE)
        gate_failed = gate is not None and gate["conclusion"] == "failure"
        if gate_failed and not _swift_gate_failure(root, gate, jobs):
            return None
        coverage = verdicts.get(COVERAGE)
        if coverage is not None and coverage["conclusion"] == "failure":
            if not gate_failed or _verdict_error(root, coverage, "Require full CI on main for this attempt") != COVERAGE_ERROR:
                return None
        return mac["id"]
    except (OSError, subprocess.CalledProcessError, ValueError):
        return None
