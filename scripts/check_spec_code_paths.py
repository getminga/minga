#!/usr/bin/env python3
"""Fails a pull request that changes a spec and the code that spec checks (#5400).

A spec, a proof or a reference model lands before the code checked against it, from a different author, and the implementer does not edit it (rust/AGENTS.md). CI cannot see authorship, so it enforces the part it can see: one pull request does not change both.

The spec roots are specs/ (TLA+ models), rust/proofs/ (Lean proofs and their assumption lists) and rust/reference/ (reference models for property tests). A spec unit is a directory directly under a root, such as specs/frame-protocol or rust/proofs/wire. A file directly in a root is its own unit.

A unit checks Elixir, Rust and Swift files (.ex, .exs, .rs, .swift) that match the globs in its sources.txt at either the base revision or HEAD. Removing a pattern cannot free the code it covered in the same PR. Write one glob per line, start comments with "#" and remember that "*" also matches "/" (Python fnmatch). A rust/proofs or rust/reference unit with no sources.txt checks every Rust file under rust/ outside the proof and reference roots. A specs/ unit with no sources.txt checks nothing.

The cross-language golden fixtures are a spec too (#5429): the BEAM writes them, and the Rust decoders and encoders are checked against them. Their unit is test/fixtures/protocol_golden together with the code that writes them (test/support/protocol_golden.ex, test/support/protocol_golden/ and the protocol.golden Mix task) and the Rust code that reads and compares them (rust/minga-wire/src/golden_tests/spec.rs and the JSON reader rust/minga-wire/src/test_support.rs). It checks every other file under rust/ outside the spec roots, whatever its type apart from Markdown documentation, except two that may change on either side: the generated sources in rust/minga-wire/src/generated/, which `mix protocol.gen` writes from the schema and CI regenerates, and rust/minga-wire/src/golden_tests.rs, which holds only the NOT_DECODED_YET and NOT_ENCODED_YET lists and one dispatch arm per message. A decoder's conversion to golden values lives beside the decoder, so it counts as checked code.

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
CODE_SUFFIXES = (".ex", ".exs", ".rs", ".swift")
RUST_FALLBACK = ["rust/*.rs", "rust/**/*.rs"]
GOLDEN_UNIT = "test/fixtures/protocol_golden"
GOLDEN_PATHS = (
    "test/fixtures/protocol_golden/*",
    "test/support/protocol_golden.ex",
    "test/support/protocol_golden/*",
    "test/support/mix/tasks/protocol.golden.ex",
    "rust/minga-wire/src/golden_tests/*",
    "rust/minga-wire/src/test_support.rs",
)
GOLDEN_EXEMPT = ("rust/minga-wire/src/generated/*", "rust/minga-wire/src/golden_tests.rs", "rust/*.md")


def spec_unit(path):
    """The spec unit a path belongs to, or None when it is not under a spec root."""
    for spec_root in SPEC_ROOTS:
        prefix = spec_root + "/"
        if path.startswith(prefix):
            rest = path[len(prefix):]
            first = rest.split("/", 1)[0]
            return prefix + first
    return None


def parse_patterns(text):
    lines = (line.strip() for line in text.splitlines())
    return [line for line in lines if line and not line.startswith("#")]


def read_patterns(root, unit):
    """The globs in a unit's sources.txt in the working tree, or None when it has none."""
    sources = Path(root) / unit / "sources.txt"
    return parse_patterns(sources.read_text()) if sources.is_file() else None


def read_base_patterns(root, base, unit):
    """The globs in a unit's sources.txt at the base revision, or None when it had none."""
    if base is None:
        return None
    result = subprocess.run(["git", "show", f"{base}:{unit}/sources.txt"], cwd=root, capture_output=True, text=True)
    return parse_patterns(result.stdout) if result.returncode == 0 else None


def unit_patterns(root, unit, base=None):
    """The union of the unit's globs at the base and at HEAD, so a PR cannot shrink a list, or delete a unit, to free the code it covered."""
    lists = [p for p in (read_patterns(root, unit), read_base_patterns(root, base, unit)) if p is not None]
    if lists:
        return [pattern for patterns in lists for pattern in patterns]
    return RUST_FALLBACK if unit.startswith(("rust/proofs/", "rust/reference/")) else []


def matches_any(path, patterns):
    return any(fnmatch.fnmatchcase(path, pattern) for pattern in patterns)


def golden_conflicts(changed):
    """The Rust files a change to the golden spec collides with: every file under rust/ outside the spec roots, the golden spec itself, the generated sources and the golden lists."""
    if not any(matches_any(path, GOLDEN_PATHS) for path in changed):
        return []
    return [
        p
        for p in changed
        if p.startswith("rust/") and spec_unit(p) is None and not matches_any(p, GOLDEN_EXEMPT) and not matches_any(p, GOLDEN_PATHS)
    ]


def conflicts(changed, root=ROOT, base=None):
    """Returns {unit: [changed code files it checks]} for every changed unit that has changed code."""
    units = sorted({unit for path in changed if (unit := spec_unit(path))})
    code = [p for p in changed if spec_unit(p) is None and p.endswith(CODE_SUFFIXES)]
    found = {}
    for unit in units:
        patterns = unit_patterns(root, unit, base)
        hits = [p for p in code if matches_any(p, patterns)]
        if hits:
            found[unit] = hits
    if golden := golden_conflicts(changed):
        found[GOLDEN_UNIT] = golden
    return found


def changed_paths(base):
    output = subprocess.check_output(["git", "diff", "--name-only", "--no-renames", "-z", f"{base}..HEAD", "--"], cwd=ROOT)
    return [os.fsdecode(path) for path in output.split(b"\0") if path]


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--base", default="HEAD^1", help="the revision to compare HEAD with (default: HEAD^1)")
    args = parser.parse_args(argv)

    changed = changed_paths(args.base)
    found = conflicts(changed, ROOT, args.base)
    print(f"{len(changed)} changed paths between {args.base} and HEAD")
    if not found:
        print("No pull request changes a spec and the code it checks.")
        return 0

    print("This pull request changes a spec, proof, reference model or golden fixture together with code that it checks.")
    print("Spec changes land in a PR of their own, from a different agent than the implementer (rust/AGENTS.md).")
    for unit, hits in found.items():
        print(f"\n{unit} changed together with:")
        for path in hits:
            print(f"  {path}")
    return 1


if __name__ == "__main__":
    sys.exit(main())
