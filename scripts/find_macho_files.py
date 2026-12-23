#!/usr/bin/env python3
"""Print NUL-delimited Mach-O files under a directory without forking `file` per file.

Pre-filters regular files by their 4-byte Mach-O or Fat magic header, then runs
`file -b` in batches on only the matching candidates so universal headers that
collide with Java .class files keep exact `file -b | grep -q 'Mach-O'` parity.
"""

from __future__ import annotations

import argparse
import os
from pathlib import Path
import subprocess
import sys

MACHO_MAGICS = frozenset(
    {
        b"\xfe\xed\xfa\xce",  # MH_MAGIC
        b"\xce\xfa\xed\xfe",  # MH_CIGAM
        b"\xfe\xed\xfa\xcf",  # MH_MAGIC_64
        b"\xcf\xfa\xed\xfe",  # MH_CIGAM_64
        b"\xca\xfe\xba\xbe",  # FAT_MAGIC
        b"\xbe\xba\xfe\xca",  # FAT_CIGAM
        b"\xca\xfe\xba\xbf",  # FAT_MAGIC_64
        b"\xbf\xba\xfe\xca",  # FAT_CIGAM_64
    }
)


def _is_macho_candidate(path: Path) -> bool:
    try:
        with path.open("rb") as handle:
            magic = handle.read(4)
    except OSError:
        return False
    return magic in MACHO_MAGICS


def _confirm_with_file(candidates: list[Path]) -> list[str]:
    confirmed: list[str] = []
    for path in candidates:
        # Run `file -b` per magic-matching candidate (~34 files in a bundle) because
        # macOS emits multiple lines for universal Mach-O binaries.
        result = subprocess.run(
            ["file", "-b", "--", str(path)],
            capture_output=True,
            check=True,
        )
        if b"Mach-O" in result.stdout:
            confirmed.append(str(path))
    return confirmed


def find_macho_files(root: Path, excludes: list[Path] | None = None) -> list[str]:
    excluded = {os.path.normpath(str(path)) for path in (excludes or [])}
    candidates: list[Path] = []
    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        dirnames.sort()
        for name in sorted(filenames):
            candidate = Path(dirpath) / name
            if os.path.normpath(str(candidate)) in excluded:
                continue
            if candidate.is_symlink() or not candidate.is_file():
                continue
            if _is_macho_candidate(candidate):
                candidates.append(candidate)
    if not candidates:
        return []
    return sorted(_confirm_with_file(candidates))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path, help="Directory to scan")
    parser.add_argument(
        "--exclude",
        dest="excludes",
        action="append",
        default=[],
        type=Path,
        help="File path to exclude (may be repeated)",
    )
    args = parser.parse_args(argv)
    if not args.root.is_dir():
        parser.error(f"Not a directory: {args.root}")
    for path in find_macho_files(args.root, args.excludes):
        sys.stdout.buffer.write(os.fsencode(path) + b"\0")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
