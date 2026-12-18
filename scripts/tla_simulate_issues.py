#!/usr/bin/env python3
"""Create or update deduplicated GitHub issues from scripts/tlc-simulate JSON reports.

A report entry comes from a random simulation, or from an exhaustive check of one config when its "mode" is "exhaustive".
Each kind has its own label, title, dedup marker and reproduction command.
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path
from typing import Any

SIMULATION_LABEL = "tla-simulation"
EXHAUSTIVE_LABEL = "tla-exhaustive"
LABEL_DESCRIPTIONS = {
    SIMULATION_LABEL: "Nightly TLA+ TLC simulation finding",
    EXHAUSTIVE_LABEL: "Nightly exhaustive TLA+ TLC check finding",
}


def exhaustive(entry: dict[str, Any]) -> bool:
    return entry.get("mode") == "exhaustive"


def label_for(entry: dict[str, Any]) -> str:
    return EXHAUSTIVE_LABEL if exhaustive(entry) else SIMULATION_LABEL


def dedup_marker(protocol: str, violation: str) -> str:
    return f"<!-- tla-simulate:protocol={protocol}:violation={violation} -->"


def entry_marker(entry: dict[str, Any]) -> str:
    """An exhaustive finding is one config's violation, so its marker names the config too."""
    if exhaustive(entry):
        return f"<!-- tla-exhaustive:protocol={entry['protocol']}:config={entry['config']}:violation={entry['violation']} -->"
    return dedup_marker(entry["protocol"], entry["violation"])


def issue_title(entry: dict[str, Any]) -> str:
    if exhaustive(entry):
        config = entry["config"].removeprefix(f"specs/{entry['protocol']}/")
        return f"TLA+ exhaustive check failed: {entry['protocol']} {config} violated {entry['violation']}"
    return f"TLA+ simulation failed: {entry['protocol']} violated {entry['violation']}"


def repro_command(entry: dict[str, Any]) -> str:
    if exhaustive(entry):
        return f"scripts/tlc {entry['protocol']} --config {entry['config']}"
    parts = ["scripts/tlc-simulate", entry["protocol"], "--depth", str(entry.get("depth", 100))]
    if entry.get("seed"):
        parts.extend(["--seed", str(entry["seed"])])
    if entry.get("config"):
        default_cfg = f"specs/{entry['protocol']}/{entry['module']}.cfg"
        if entry["config"] != default_cfg:
            parts.extend(["--config", entry["config"]])
    return " ".join(parts)


def format_exhaustive_body(entry: dict[str, Any], sha: str, run_url: str) -> str:
    counterexample = entry.get("counterexample") or "(no counterexample captured)"
    return (
        f"{entry_marker(entry)}\n"
        f"The nightly exhaustive TLA+ check found a violation in `specs/{entry['protocol']}/`. "
        f"The CI gate checks only each model's main, bug and finding configs, so the checks/ slices are checked here.\n\n"
        f"- **Protocol:** `{entry['protocol']}`\n"
        f"- **Config:** `{entry['config']}`\n"
        f"- **Violation:** `{entry['violation']}`\n"
        f"- **Commit:** `{sha}`\n"
        f"- **Workflow run:** {run_url}\n\n"
        f"### Reproduce locally\n\n"
        f"```bash\n{repro_command(entry)}\n```\n\n"
        f"### Counterexample\n\n"
        f"```text\n{counterexample}\n```\n"
    )


def format_issue_body(entry: dict[str, Any], sha: str, run_url: str) -> str:
    if exhaustive(entry):
        return format_exhaustive_body(entry, sha, run_url)
    marker = dedup_marker(entry["protocol"], entry["violation"])
    seed = entry.get("seed") or "unknown"
    repro = repro_command(entry)
    counterexample = entry.get("counterexample") or "(no counterexample captured)"
    return (
        f"{marker}\n"
        f"Nightly TLA+ TLC random simulation found a violation in `specs/{entry['protocol']}/`.\n\n"
        f"- **Protocol:** `{entry['protocol']}` (`{entry.get('config', '')}`)\n"
        f"- **Violation:** `{entry['violation']}`\n"
        f"- **Seed:** `{seed}`\n"
        f"- **Depth:** `{entry.get('depth', 100)}`\n"
        f"- **Commit:** `{sha}`\n"
        f"- **Workflow run:** {run_url}\n\n"
        f"### Reproduce locally\n\n"
        f"```bash\n{repro}\n```\n\n"
        f"### Counterexample\n\n"
        f"```text\n{counterexample}\n```\n"
    )


def format_repeat_comment(entry: dict[str, Any], sha: str, run_url: str) -> str:
    if exhaustive(entry):
        return f"Still failing in the nightly exhaustive TLA+ check on `{sha}` ({run_url}).\n\n- **Reproduce locally:** `{repro_command(entry)}`\n"
    seed = entry.get("seed") or "unknown"
    repro = repro_command(entry)
    return (
        f"Still failing in nightly TLA+ simulation on `{sha}` ({run_url}).\n\n"
        f"- **Seed:** `{seed}`\n"
        f"- **Reproduce locally:** `{repro}`\n"
    )


def find_matching_issue(open_issues: list[dict[str, Any]], marker: str) -> dict[str, Any] | None:
    for issue in open_issues:
        if marker in (issue.get("body") or ""):
            return issue
    return None


def load_failed_entries(report_paths: list[Path]) -> list[dict[str, Any]]:
    failures: list[dict[str, Any]] = []
    for path in report_paths:
        data = json.loads(path.read_text(encoding="utf-8"))
        for entry in data.get("results", []):
            if entry.get("status") == "fail":
                failures.append(entry)
    return failures


def run_gh(args: list[str]) -> str:
    result = subprocess.run(["gh", *args], capture_output=True, text=True, check=True)
    return result.stdout


def ensure_label(repo: str, label: str = SIMULATION_LABEL) -> None:
    subprocess.run(
        [
            "gh",
            "label",
            "create",
            label,
            "--repo",
            repo,
            "--color",
            "5319e7",
            "--description",
            LABEL_DESCRIPTIONS[label],
            "--force",
        ],
        capture_output=True,
        text=True,
        check=False,
    )


def process_failures(
    failures: list[dict[str, Any]],
    repo: str,
    sha: str,
    run_url: str,
    dry_run: bool = False,
    open_issues_override: list[dict[str, Any]] | None = None,
    gh_runner: Any = run_gh,
) -> list[dict[str, Any]]:
    if not failures:
        return []

    if open_issues_override is not None:
        open_issues = open_issues_override
    elif dry_run:
        open_issues = []
    else:
        open_issues = []
        for label in sorted({label_for(entry) for entry in failures}):
            ensure_label(repo, label)
            raw = gh_runner(
                [
                    "issue",
                    "list",
                    "--repo",
                    repo,
                    "--label",
                    label,
                    "--state",
                    "open",
                    "--json",
                    "number,title,body",
                    "--limit",
                    "100",
                ]
            )
            open_issues += json.loads(raw)

    actions: list[dict[str, Any]] = []
    for entry in failures:
        marker = entry_marker(entry)
        existing = find_matching_issue(open_issues, marker)
        if existing is not None:
            comment = format_repeat_comment(entry, sha, run_url)
            actions.append({"action": "comment", "issue_number": existing["number"], "body": comment})
            if not dry_run:
                gh_runner(["issue", "comment", str(existing["number"]), "--repo", repo, "--body", comment])
        else:
            title = issue_title(entry)
            body = format_issue_body(entry, sha, run_url)
            actions.append({"action": "create", "title": title, "body": body})
            if not dry_run:
                gh_runner(
                    [
                        "issue",
                        "create",
                        "--repo",
                        repo,
                        "--title",
                        title,
                        "--label",
                        f"bug,{label_for(entry)}",
                        "--body",
                        body,
                    ]
                )
    return actions


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="File deduplicated GitHub issues for TLA+ simulation failures.")
    parser.add_argument("--report", action="append", required=True, help="Path to JSON report (repeatable)")
    parser.add_argument("--repo", required=True, help="GitHub repository (OWNER/REPO)")
    parser.add_argument("--sha", required=True, help="Commit SHA")
    parser.add_argument("--run-url", required=True, help="Workflow run URL")
    parser.add_argument("--dry-run", action="store_true", help="Print planned issue actions without calling gh")
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    failures = load_failed_entries([Path(p) for p in args.report])
    if not failures:
        print("No simulation failures to report.")
        return 0
    actions = process_failures(failures, repo=args.repo, sha=args.sha, run_url=args.run_url, dry_run=args.dry_run)
    for item in actions:
        if item["action"] == "comment":
            print(f"Commented on issue #{item['issue_number']}")
        else:
            print(f"Issue: {item['title']}")
        if args.dry_run:
            print(item["body"])
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
