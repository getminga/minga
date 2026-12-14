#!/usr/bin/env python3
"""Create or update deduplicated GitHub issues from scripts/tlc-simulate JSON reports."""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path
from typing import Any

SIMULATION_LABEL = "tla-simulation"


def dedup_marker(protocol: str, violation: str) -> str:
    return f"<!-- tla-simulate:protocol={protocol}:violation={violation} -->"


def issue_title(entry: dict[str, Any]) -> str:
    return f"TLA+ simulation failed: {entry['protocol']} violated {entry['violation']}"


def repro_command(entry: dict[str, Any]) -> str:
    parts = ["scripts/tlc-simulate", entry["protocol"], "--depth", str(entry.get("depth", 100))]
    if entry.get("seed"):
        parts.extend(["--seed", str(entry["seed"])])
    if entry.get("config"):
        default_cfg = f"specs/{entry['protocol']}/{entry['module']}.cfg"
        if entry["config"] != default_cfg:
            parts.extend(["--config", entry["config"]])
    return " ".join(parts)


def format_issue_body(entry: dict[str, Any], sha: str, run_url: str) -> str:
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


def ensure_label(repo: str) -> None:
    subprocess.run(
        [
            "gh",
            "label",
            "create",
            SIMULATION_LABEL,
            "--repo",
            repo,
            "--color",
            "5319e7",
            "--description",
            "Nightly TLA+ TLC simulation finding",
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
        ensure_label(repo)
        raw = gh_runner(
            [
                "issue",
                "list",
                "--repo",
                repo,
                "--label",
                SIMULATION_LABEL,
                "--state",
                "open",
                "--json",
                "number,title,body",
                "--limit",
                "100",
            ]
        )
        open_issues = json.loads(raw)

    actions: list[dict[str, Any]] = []
    for entry in failures:
        marker = dedup_marker(entry["protocol"], entry["violation"])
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
                        f"bug,{SIMULATION_LABEL}",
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
