"""Unit tests for scripts/swiftpm_cache_mtimes.py."""

import importlib.util
import os
from pathlib import Path
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/swiftpm_cache_mtimes.py"
SPEC = importlib.util.spec_from_file_location("swiftpm_cache_mtimes", SCRIPT)
mod = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mod)


class SwiftPMCacheMtimesTest(unittest.TestCase):
    def test_save_and_restore_preserves_unchanged_skips_modified_and_build_dir(self):
        with tempfile.TemporaryDirectory() as directory:
            pkg = Path(directory) / "MingaProtocol"
            src = pkg / "Sources/MingaProtocol"
            build = pkg / ".build"
            src.mkdir(parents=True)
            build.mkdir(parents=True)

            unchanged = src / "A.swift"
            modified = src / "B.swift"
            added = src / "C.swift"
            manifest = build / ".swiftpm-source-manifest.json"
            build_artifact = build / "artifact.o"

            unchanged.write_text("struct A {}\n")
            modified.write_text("struct B { let v = 1 }\n")
            build_artifact.write_text("obj")

            old_ns = 1_700_000_000_000_000_000
            new_ns = 1_750_000_000_000_000_000
            os.utime(unchanged, ns=(old_ns, old_ns))
            os.utime(modified, ns=(old_ns, old_ns))

            count = mod.save_manifest(pkg, manifest)
            self.assertEqual(count, 2)

            # Simulate checkout/artifact refresh plus one modified and one added file.
            os.utime(unchanged, ns=(new_ns, new_ns))
            modified.write_text("struct B { let v = 2 }\n")
            os.utime(modified, ns=(new_ns, new_ns))
            added.write_text("struct C {}\n")
            os.utime(added, ns=(new_ns, new_ns))

            restored, skipped = mod.restore_manifest(pkg, manifest)
            self.assertEqual((restored, skipped), (1, 2))
            self.assertEqual(unchanged.stat().st_mtime_ns, old_ns)
            self.assertEqual(modified.stat().st_mtime_ns, new_ns)
            self.assertEqual(added.stat().st_mtime_ns, new_ns)

    def test_restore_missing_manifest_is_a_noop(self):
        with tempfile.TemporaryDirectory() as directory:
            pkg = Path(directory) / "MingaProtocol"
            pkg.mkdir()
            self.assertEqual(mod.restore_manifest(pkg, pkg / ".build/missing.json"), (0, 0))


if __name__ == "__main__":
    unittest.main()
