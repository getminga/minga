#!/usr/bin/env python3
"""Owns the visual path rules and Storyboard receipt verification for `make pre-pr`.

Both check selection (`scripts/lib/changed_files.sh` / `scripts/pre_pr_check`) and receipt verification (`scripts/check_storyboard` / `scripts/pre_pr_check`) read the same path lists defined here. Treat these paths as a minimum: visible changes outside the list still require local visual inspection.
"""

import argparse
import datetime
import hashlib
import json
import os
import platform
import re
import subprocess
import sys
from pathlib import Path

SCHEMA_VERSION = 1
RECEIPT_REL_PATH = Path("_build/storyboard/receipt.json")

# Single source of truth for visual paths and full-suite requirements.
SHARED_TARGETED_VISUAL_PATTERNS = (
    r"^design/boards/",
    r"^docs/design/scenarios\.toml$",
    r"^lib/minga_editor/render_model/ui/",
)
SHARED_FULL_SUITE_VISUAL_PATTERNS = (
    r"^docs/design_tokens\.toml$",
    r"^docs/design/anatomy\.md$",
    r"^docs/design/style_guide\.md$",
    r"^lib/minga/theme",
)
MACOS_TARGETED_VISUAL_PATTERNS = (
    r"^macos/Sources/Views/",
    r"^macos/Sources/AgentPromptAperture\.swift$",
    r"^macos/Sources/EditorGeometry\+App\.swift$",
    r"^macos/Sources/PreviewRegistry\+Storyboard",
)
MACOS_FULL_SUITE_VISUAL_PATTERNS = (
    r"^macos/Sources/ContentView\.swift$",
    r"^macos/Sources/Views/Shared/",
    r"^macos/Sources/Renderer/",
    r"^macos/Sources/Font/",
)
GTK_TARGETED_VISUAL_PATTERNS = (
    r"^rust/minga-gtk/src/",
)
GTK_FULL_SUITE_VISUAL_PATTERNS = (
    r"^rust/minga-gtk/src/(?:app|window|overlay|symbols_font)\.rs$",
    r"^rust/minga-gtk/src/(?:style|shell|editor|generated)/",
)


def _compile(patterns):
    return re.compile("|".join(f"(?:{pattern})" for pattern in patterns))


SHARED_VISUAL_RE = _compile(SHARED_TARGETED_VISUAL_PATTERNS + SHARED_FULL_SUITE_VISUAL_PATTERNS)
MACOS_VISUAL_RE = _compile(MACOS_TARGETED_VISUAL_PATTERNS + MACOS_FULL_SUITE_VISUAL_PATTERNS)
GTK_VISUAL_RE = _compile(GTK_TARGETED_VISUAL_PATTERNS + GTK_FULL_SUITE_VISUAL_PATTERNS)

SHARED_FULL_SUITE_RE = _compile(SHARED_FULL_SUITE_VISUAL_PATTERNS)
MACOS_FULL_SUITE_RE = _compile(MACOS_FULL_SUITE_VISUAL_PATTERNS)
GTK_FULL_SUITE_RE = _compile(GTK_FULL_SUITE_VISUAL_PATTERNS)


def repo_root(cwd=None):
    out = subprocess.check_output(
        ["git", "rev-parse", "--show-toplevel"],
        cwd=cwd,
        text=True,
    )
    return Path(out.strip())


def resolve_base_ref(root, base_ref):
    candidates = [base_ref] if base_ref else [os.environ.get("CREDO_CHANGED_BASE_REF") or "main"]
    if not base_ref and "CREDO_CHANGED_BASE_REF" not in os.environ:
        candidates.append("origin/main")
    for candidate in candidates:
        probe = subprocess.run(
            ["git", "merge-base", "HEAD", candidate],
            cwd=root,
            capture_output=True,
            text=True,
        )
        if probe.returncode == 0 and probe.stdout.strip():
            return candidate, probe.stdout.strip()
    raise RuntimeError(f"Could not determine merge-base against {candidates[0]}.")


def collect_changed_paths(root, merge_base):
    paths = set()
    commands = [
        ["git", "diff", "--no-renames", "--name-only", "-z", "--diff-filter=ACMRD", f"{merge_base}...HEAD"],
        ["git", "diff", "--no-renames", "--name-only", "-z", "--diff-filter=ACMRD", "--cached"],
        ["git", "diff", "--no-renames", "--name-only", "-z", "--diff-filter=ACMRD"],
        ["git", "ls-files", "--others", "--exclude-standard", "-z"],
    ]
    for cmd in commands:
        raw = subprocess.check_output(cmd, cwd=root)
        for entry in raw.split(b"\0"):
            if entry:
                paths.add(os.fsdecode(entry))
    return sorted(paths)


def is_visual_path(path, target):
    if SHARED_VISUAL_RE.search(path):
        return True
    if target in ("Darwin", "macos"):
        return bool(MACOS_VISUAL_RE.search(path))
    if target in ("Linux", "gtk"):
        return bool(GTK_VISUAL_RE.search(path))
    return bool(MACOS_VISUAL_RE.search(path) or GTK_VISUAL_RE.search(path))


def requires_full_suite_path(path, target):
    if SHARED_FULL_SUITE_RE.search(path):
        return True
    if target in ("Darwin", "macos"):
        return bool(MACOS_FULL_SUITE_RE.search(path))
    if target in ("Linux", "gtk"):
        return bool(GTK_FULL_SUITE_RE.search(path))
    return bool(MACOS_FULL_SUITE_RE.search(path) or GTK_FULL_SUITE_RE.search(path))


def visual_files_for_host(changed_paths, host_os):
    return sorted(path for path in changed_paths if is_visual_path(path, host_os))


def full_suite_files_for_host(changed_paths, host_os):
    return sorted(path for path in changed_paths if requires_full_suite_path(path, host_os))


def file_digest(root, rel_path):
    target = root / rel_path
    if not target.exists():
        return "DELETED"
    if target.is_symlink():
        return "SYMLINK:" + hashlib.sha256(os.readlink(target).encode("utf-8")).hexdigest()
    if target.is_dir():
        return "DIR"
    h = hashlib.sha256()
    with target.open("rb") as handle:
        while True:
            chunk = handle.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def fingerprint_files(root, rel_paths):
    per_file = {}
    overall = hashlib.sha256()
    for rel_path in sorted(rel_paths):
        digest = file_digest(root, rel_path)
        per_file[rel_path] = digest
        overall.update(rel_path.encode("utf-8"))
        overall.update(b"\0")
        overall.update(digest.encode("utf-8"))
        overall.update(b"\n")
    return overall.hexdigest(), per_file


def current_head(root):
    probe = subprocess.run(["git", "rev-parse", "HEAD"], cwd=root, capture_output=True, text=True)
    return probe.stdout.strip() if probe.returncode == 0 else ""


def cmd_match(args):
    paths = [line for line in sys.stdin.read().splitlines() if line]
    return 0 if any(is_visual_path(path, args.target) for path in paths) else 1


def cmd_write(args):
    root = repo_root()
    host_os = args.host_os or platform.system()
    try:
        base_ref, merge_base = resolve_base_ref(root, args.base)
        changed = collect_changed_paths(root, merge_base)
    except (RuntimeError, subprocess.CalledProcessError):
        base_ref = args.base or os.environ.get("CREDO_CHANGED_BASE_REF") or "main"
        changed = []

    visual_files = visual_files_for_host(changed, host_os)
    fingerprint, per_file = fingerprint_files(root, visual_files)
    receipt = {
        "schema_version": SCHEMA_VERSION,
        "host_os": host_os,
        "base_ref": base_ref,
        "head": current_head(root),
        "only": list(args.only or []),
        "visual_fingerprint": fingerprint,
        "visual_files": per_file,
        "completed_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
    }
    receipt_path = root / RECEIPT_REL_PATH
    receipt_path.parent.mkdir(parents=True, exist_ok=True)
    receipt_path.write_text(json.dumps(receipt, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return 0


def cmd_verify(args):
    root = repo_root()
    host_os = args.host_os or platform.system()
    try:
        _, merge_base = resolve_base_ref(root, args.base)
    except RuntimeError as exc:
        print(str(exc), file=sys.stderr)
        return 2

    changed = collect_changed_paths(root, merge_base)
    visual_files = visual_files_for_host(changed, host_os)
    if not visual_files:
        print(f"No {host_os} visual files changed.")
        return 0

    full_suite_files = full_suite_files_for_host(visual_files, host_os)
    recommended_cmd = (
        "`scripts/check_storyboard` (without `--only`)"
        if full_suite_files
        else "`scripts/check_storyboard --only <pattern>` (or `scripts/check_storyboard`)"
    )

    receipt_path = root / RECEIPT_REL_PATH
    if not receipt_path.is_file():
        print(f"Missing Storyboard receipt ({RECEIPT_REL_PATH}) for {len(visual_files)} changed visual file(s):")
        for path in visual_files:
            print(f"  - {path}")
        print(f"Run {recommended_cmd},")
        print("render the target board with `python3 design/tools/storyboard/review.py board <board>`,")
        print("and inspect AstroDark, Catppuccin Frappé, and Catppuccin Latte side by side before opening or marking the PR ready.")
        return 1

    try:
        receipt = json.loads(receipt_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        print(f"Unreadable Storyboard receipt ({RECEIPT_REL_PATH}): {exc}")
        print(f"Re-run {recommended_cmd}.")
        return 1

    if receipt.get("schema_version") != SCHEMA_VERSION or receipt.get("host_os") != host_os:
        print(
            f"Storyboard receipt host/schema mismatch (found host_os={receipt.get('host_os')!r}, expected {host_os!r})."
        )
        print(f"Re-run {recommended_cmd}.")
        return 1

    current_fp, current_files = fingerprint_files(root, visual_files)
    if receipt.get("visual_fingerprint") != current_fp:
        recorded = receipt.get("visual_files") or {}
        drifted = sorted(
            path
            for path in set(current_files) | set(recorded)
            if current_files.get(path) != recorded.get(path)
        )
        print("Storyboard receipt is stale; visual files changed after the last Storyboard run:")
        for path in drifted:
            print(f"  - {path}")
        print(f"Re-run {recommended_cmd} and re-inspect the updated PNGs.")
        return 1

    only = receipt.get("only") or []
    if full_suite_files and only:
        print(
            f"Storyboard receipt used a filtered run (--only {' '.join(only)}), but full-suite visual file(s) changed:"
        )
        for path in full_suite_files:
            print(f"  - {path}")
        print("Re-run `scripts/check_storyboard` without `--only` and re-inspect AstroDark, Catppuccin Frappé, and Catppuccin Latte.")
        return 1

    scope = f"--only {' '.join(only)}" if only else "full suite"
    print(f"Storyboard receipt matches {len(visual_files)} changed visual file(s) ({host_os}, {scope}).")
    print("Confirm `Render changes` notes concrete visual observations across AstroDark, Catppuccin Frappé, and Catppuccin Latte.")
    return 0


def build_parser():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)

    p_match = sub.add_parser("match", help="Exit 0 if any stdin path matches the visual path list for TARGET.")
    p_match.add_argument("--target", choices=("macos", "gtk", "any"), default="any")
    p_match.set_defaults(func=cmd_match)

    p_write = sub.add_parser("write", help="Write _build/storyboard/receipt.json for the current visual diff.")
    p_write.add_argument("--base", default=None, help="Git base ref (defaults to CREDO_CHANGED_BASE_REF or main).")
    p_write.add_argument("--host-os", default=None, help="Host OS override (Darwin or Linux).")
    p_write.add_argument("--only", action="append", default=[], help="Storyboard --only pattern passed to check_storyboard.")
    p_write.set_defaults(func=cmd_write)

    p_verify = sub.add_parser("verify", help="Verify _build/storyboard/receipt.json matches the current visual diff.")
    p_verify.add_argument("--base", default=None, help="Git base ref (defaults to CREDO_CHANGED_BASE_REF or main).")
    p_verify.add_argument("--host-os", default=None, help="Host OS override (Darwin or Linux).")
    p_verify.set_defaults(func=cmd_verify)

    return parser


def main(argv=None):
    args = build_parser().parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
