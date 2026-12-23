#!/usr/bin/env python3
"""Unit tests for scripts/find_macho_files.py."""

from __future__ import annotations

import importlib.util
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/find_macho_files.py"
SPEC = importlib.util.spec_from_file_location("find_macho_files", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class FindMachoFilesTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="find-macho-test-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)

    def test_finds_real_macho_skips_non_macho_symlinks_excluded_and_java_class(self) -> None:
        sample = Path("/bin/echo")
        if not sample.exists():
            self.skipTest("/bin/echo not present")

        kept = self.root / "bin" / "tool with spaces"
        kept.parent.mkdir(parents=True)
        shutil.copyfile(sample, kept)

        excluded = self.root / "MacOS" / "Minga"
        excluded.parent.mkdir(parents=True)
        shutil.copyfile(sample, excluded)

        symlink = self.root / "bin" / "tool-link"
        symlink.symlink_to(kept)

        plain = self.root / "beam.beam"
        plain.write_bytes(b"FOR1\x00\x00\x00\x10BEAM")

        # Java class magic (0xcafebabe) collides with Mach-O Fat magic.
        java_class = self.root / "Fake.class"
        java_class.write_bytes(
            b"\xca\xfe\xba\xbe\x00\x00\x00\x3d\x00\x01\x00\x00\x00\x00\x00\x00"
        )

        # Ensure `file` actually treats /bin/echo as Mach-O on this host.
        desc = subprocess.run(
            ["file", "-b", "--", str(kept)],
            capture_output=True,
            text=True,
            check=True,
        ).stdout
        if "Mach-O" not in desc:
            self.skipTest("Host /bin/echo is not Mach-O")

        result = subprocess.run(
            [sys.executable, str(SCRIPT), str(self.root), "--exclude", str(excluded)],
            capture_output=True,
            check=True,
        )
        entries = [entry.decode() for entry in result.stdout.split(b"\0") if entry]
        self.assertEqual(entries, [str(kept)])

    def test_returns_empty_output_when_no_candidates(self) -> None:
        (self.root / "plain.txt").write_text("hello", encoding="utf-8")
        result = subprocess.run(
            [sys.executable, str(SCRIPT), str(self.root)],
            capture_output=True,
            check=True,
        )
        self.assertEqual(result.stdout, b"")

    def test_sorts_results_deterministically(self) -> None:
        sample = Path("/bin/echo")
        if not sample.exists():
            self.skipTest("/bin/echo not present")
        desc = subprocess.run(
            ["file", "-b", "--", str(sample)],
            capture_output=True,
            text=True,
            check=True,
        ).stdout
        if "Mach-O" not in desc:
            self.skipTest("Host /bin/echo is not Mach-O")

        first = self.root / "a" / "one"
        second = self.root / "z" / "two"
        first.parent.mkdir(parents=True)
        second.parent.mkdir(parents=True)
        shutil.copyfile(sample, second)
        shutil.copyfile(sample, first)
        self.assertEqual(MODULE.find_macho_files(self.root), [str(first), str(second)])


if __name__ == "__main__":
    unittest.main()
