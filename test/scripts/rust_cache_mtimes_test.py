"""Content-addressed mtime preservation for cached Rust workspace builds."""

import importlib.util
import os
from pathlib import Path
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/rust_cache_mtimes.py"
SPEC = importlib.util.spec_from_file_location("rust_cache_mtimes", SCRIPT)
mtimes = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mtimes)


class RustCacheMtimesTest(unittest.TestCase):
    def _write(self, path: Path, content: str, mtime_ns: int) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
        os.utime(path, ns=(mtime_ns, mtime_ns))

    def _set_dir_mtime(self, path: Path, mtime_ns: int) -> None:
        os.utime(path, ns=(mtime_ns, mtime_ns))

    def test_restores_unchanged_files_and_dirs_and_skips_target(self):
        old_ns = 1_700_000_000_123_456_000
        new_ns = 1_700_000_500_000_000_000

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            manifest = root / "rust/target/.release-source-manifest.json"
            grammar = root / "rust/minga-treesitter-sys/vendor/grammars/elixir/src/parser.c"
            query = root / "priv/queries/elixir/highlights.scm"
            aliases = root / "config/language_aliases.json"
            target_obj = root / "rust/target/release/deps/libfoo.rlib"

            self._write(grammar, "int parser = 1;\n", old_ns)
            self._write(query, "(identifier) @variable\n", old_ns)
            self._write(aliases, '{"aliases": []}\n', old_ns)
            self._write(target_obj, "compiled", old_ns)
            self._set_dir_mtime(grammar.parent, old_ns)

            file_count, _dir_count = mtimes.save_manifest(root, manifest)
            self.assertEqual(file_count, 3)

            # Simulate a fresh checkout rewriting mtimes to new_ns.
            for p in (grammar, query, aliases, grammar.parent):
                os.utime(p, ns=(new_ns, new_ns))

            restored_files, total_files, restored_dirs, _total_dirs = mtimes.restore_manifest(root, manifest)
            self.assertEqual((restored_files, total_files), (3, 3))
            self.assertGreaterEqual(restored_dirs, 1)
            self.assertEqual(grammar.stat().st_mtime_ns, old_ns)
            self.assertEqual(query.stat().st_mtime_ns, old_ns)
            self.assertEqual(aliases.stat().st_mtime_ns, old_ns)
            self.assertEqual(grammar.parent.stat().st_mtime_ns, old_ns)

    def test_modified_file_keeps_new_mtime_and_invalidates_parent_dir(self):
        old_ns = 1_700_000_000_000_000_000
        new_ns = 1_700_000_500_000_000_000

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            manifest = root / "rust/target/.release-source-manifest.json"
            unchanged = root / "rust/minga-treesitter-sys/src/lib.rs"
            changed = root / "rust/minga-gtk/src/main.rs"

            self._write(unchanged, "pub fn ok() {}\n", old_ns)
            self._write(changed, "fn main() {}\n", old_ns)
            self._set_dir_mtime(unchanged.parent, old_ns)
            self._set_dir_mtime(changed.parent, old_ns)

            mtimes.save_manifest(root, manifest)

            # Fresh checkout: unchanged has same bytes, changed has new bytes.
            os.utime(unchanged, ns=(new_ns, new_ns))
            os.utime(unchanged.parent, ns=(new_ns, new_ns))
            self._write(changed, "fn main() { println!(\"v2\"); }\n", new_ns)
            os.utime(changed.parent, ns=(new_ns, new_ns))

            restored_files, total_files, _restored_dirs, _total_dirs = mtimes.restore_manifest(root, manifest)
            self.assertEqual((restored_files, total_files), (1, 2))
            self.assertEqual(unchanged.stat().st_mtime_ns, old_ns)
            self.assertEqual(unchanged.parent.stat().st_mtime_ns, old_ns)
            self.assertEqual(changed.stat().st_mtime_ns, new_ns)
            self.assertEqual(changed.parent.stat().st_mtime_ns, new_ns)

    def test_added_or_deleted_file_invalidates_directory_mtime(self):
        old_ns = 1_700_000_000_000_000_000
        new_ns = 1_700_000_500_000_000_000

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            manifest = root / "rust/target/.release-source-manifest.json"
            existing = root / "rust/minga-parser/src/lib.rs"
            added = root / "rust/minga-parser/src/extra.rs"

            self._write(existing, "pub fn a() {}\n", old_ns)
            self._set_dir_mtime(existing.parent, old_ns)
            mtimes.save_manifest(root, manifest)

            os.utime(existing, ns=(new_ns, new_ns))
            self._write(added, "pub fn b() {}\n", new_ns)
            os.utime(existing.parent, ns=(new_ns, new_ns))

            mtimes.restore_manifest(root, manifest)
            self.assertEqual(existing.stat().st_mtime_ns, old_ns)
            self.assertEqual(added.stat().st_mtime_ns, new_ns)
            self.assertEqual(existing.parent.stat().st_mtime_ns, new_ns)

    def test_missing_or_corrupt_manifest_is_safe_noop(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            missing = root / "rust/target/.release-source-manifest.json"
            self.assertEqual(mtimes.restore_manifest(root, missing), (0, 0, 0, 0))

            missing.parent.mkdir(parents=True, exist_ok=True)
            missing.write_text("{not-json", encoding="utf-8")
            self.assertEqual(mtimes.restore_manifest(root, missing), (0, 0, 0, 0))


if __name__ == "__main__":
    unittest.main()
