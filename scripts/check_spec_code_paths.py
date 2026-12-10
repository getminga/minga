#!/usr/bin/env python3
"""Fails a pull request that changes a spec and the code that spec checks (#5400).

A spec, a proof or a reference model lands before the code checked against it, from a different author, and the implementer does not edit it (rust/AGENTS.md). CI cannot see authorship, so it enforces the part it can see: one pull request does not change both.

The spec roots are specs/ (TLA+ models), rust/proofs/ (Lean proofs and their assumption lists) and rust/reference/ (reference models for property tests). A spec unit is a directory directly under a root, such as specs/frame-protocol or rust/proofs/wire. A file directly in a root is its own unit.

The code a unit checks is the Elixir and Rust files (.ex, .exs, .rs) that match the globs in the unit's sources.txt, one per line, "#" starts a comment, and "*" also matches "/" (Python fnmatch). A rust/proofs or rust/reference unit with no sources.txt checks every Rust file under rust/ outside the proof and reference roots. A specs/ unit with no sources.txt checks nothing.

    scripts/check_spec_code_paths.py [--base REF]
        Compares REF (default: the first parent of HEAD, which is the base of a pull request's merge commit) with HEAD and exits 1 when a changed unit and code it checks both changed.
"""

import argparse
import fnmatch
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SPEC_ROOTS = ("specs", "rust/proofs", "rust/reference")
CODE_SUFFIXES = (".ex", ".exs", ".rs")
RUST_FALLBACK = ["rust/**/*.rs"]


def spec_unit(path):
    """The spec unit a path belongs to, or None when it is not under a spec root."""
    for spec_root in SPEC_ROOTS:
        prefix = spec_root + "/"
        if path.startswith(prefix):
            rest = path[len(prefix):]
            first = rest.split("/", 1)[0]
            return prefix + first
    return None


def read_patterns(root, unit):
    """The globs in a unit's sources.txt, or None when it has none."""
    sources = Path(root) / unit / "sources.txt"
    if not sources.is_file():
        return None
    lines = (line.strip() for line in sources.read_text().splitlines())
    return [line for line in lines if line and not line.startswith("#")]


def unit_patterns(root, unit):
    patterns = read_patterns(root, unit)
    if patterns is not None:
        return patterns
    return RUST_FALLBACK if unit.startswith(("rust/proofs/", "rust/reference/")) else []


def conflicts(changed, root=ROOT):
    """Returns {unit: [changed code files it checks]} for every changed unit that has changed code."""
    units = sorted({unit for path in changed if (unit := spec_unit(path))})
    code = [p for p in changed if spec_unit(p) is None and p.endswith(CODE_SUFFIXES)]
    found = {}
    for unit in units:
        patterns = unit_patterns(root, unit)
        hits = [p for p in code if any(fnmatch.fnmatchcase(p, pattern) for pattern in patterns)]
        if hits:
            found[unit] = hits
    return found


def changed_paths(base):
    output = subprocess.check_output(["git", "diff", "--name-only", "--no-renames", "-z", f"{base}..HEAD", "--"], cwd=ROOT)
    return [os.fsdecode(path) for path in output.split(b"\0") if path]


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--base", default="HEAD^1", help="the revision to compare HEAD with (default: HEAD^1)")
    args = parser.parse_args(argv)

    changed = changed_paths(args.base)
    found = conflicts(changed)
    print(f"{len(changed)} changed paths between {args.base} and HEAD")
    if not found:
        print("No pull request changes a spec and the code it checks.")
        return 0

    print("This pull request changes a spec, proof or reference model together with code that it checks.")
    print("Spec changes land in a PR of their own, from a different agent than the implementer (rust/AGENTS.md).")
    for unit, hits in found.items():
        print(f"\n{unit} changed together with:")
        for path in hits:
            print(f"  {path}")
    return 1


if __name__ == "__main__":
    sys.exit(main())
