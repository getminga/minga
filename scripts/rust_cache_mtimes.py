#!/usr/bin/env python3
"""Preserve content-addressed mtimes for Cargo workspace inputs across CI cache restores.

GitHub Actions' checkout gives every source file a fresh mtime, which makes Cargo
recompile unchanged workspace crates (notably the 49 C grammars in
rust/minga-treesitter-sys) even when rust/target is restored from cache.

Saving a per-file SHA-256 + mtime manifest inside rust/target and restoring mtimes
only for byte-identical files (and directories whose contents are completely
unchanged) lets Cargo skip unchanged crates while still rebuilding anything whose
content changed.
"""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile

SCHEMA_VERSION = 1
TRACKED_PATHS = (
    "rust",
    "priv/queries",
    "config/language_aliases.json",
    "lib/mcp/version",
    "lib/minga_editor/mcp/bridge.json",
)
SKIP_DIRS = {
    ("rust", "target"),
}


def _sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while chunk := handle.read(65536):
            digest.update(chunk)
    return digest.hexdigest()


def _is_skipped_dir(rel_parts: tuple[str, ...]) -> bool:
    return rel_parts in SKIP_DIRS


def _walk_tracked(source_root: Path):
    """Yield (rel_dir_path, dir_path, child_dirs, child_files) bottom-up, plus standalone files."""
    standalone_files: list[tuple[str, Path]] = []
    dir_entries: list[tuple[str, Path, list[str], list[str]]] = []

    for rel in TRACKED_PATHS:
        target = source_root / rel
        if not target.exists():
            continue
        if target.is_file() and not target.is_symlink():
            standalone_files.append((rel, target))
            continue
        if not target.is_dir() or target.is_symlink():
            continue

        # Walk top-down to prune skipped directories, then emit bottom-up.
        collected: list[tuple[str, Path, list[str], list[str]]] = []
        for dirpath, dirnames, filenames in os.walk(target, topdown=True, followlinks=False):
            current = Path(dirpath)
            rel_dir = current.relative_to(source_root)
            rel_parts = rel_dir.parts

            kept_dirs: list[str] = []
            for name in sorted(dirnames):
                child_path = current / name
                if child_path.is_symlink():
                    continue
                if _is_skipped_dir(rel_parts + (name,)):
                    continue
                kept_dirs.append(name)
            dirnames[:] = kept_dirs

            kept_files = [
                name
                for name in sorted(filenames)
                if not (current / name).is_symlink() and (current / name).is_file()
            ]
            collected.append((rel_dir.as_posix(), current, list(kept_dirs), kept_files))

        collected.reverse()
        dir_entries.extend(collected)

    return standalone_files, dir_entries


def save_manifest(source_root: Path, manifest_path: Path) -> tuple[int, int]:
    standalone_files, dir_entries = _walk_tracked(source_root)
    files: dict[str, dict[str, object]] = {}
    dirs: dict[str, dict[str, object]] = {}

    for rel, path in standalone_files:
        st = path.stat()
        files[rel] = {"sha256": _sha256_file(path), "mtime_ns": st.st_mtime_ns}

    for rel_dir, current, child_dirs, child_files in dir_entries:
        for name in child_files:
            file_path = current / name
            rel_file = f"{rel_dir}/{name}"
            st = file_path.stat()
            files[rel_file] = {"sha256": _sha256_file(file_path), "mtime_ns": st.st_mtime_ns}
        dir_st = current.stat()
        dirs[rel_dir] = {
            "entries": sorted(child_dirs + child_files),
            "mtime_ns": dir_st.st_mtime_ns,
        }

    payload = {
        "schema_version": SCHEMA_VERSION,
        "files": files,
        "dirs": dirs,
    }
    manifest_path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=".rust-mtimes-", dir=manifest_path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, separators=(",", ":"), sort_keys=True)
        os.replace(tmp_name, manifest_path)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise

    return len(files), len(dirs)


def restore_manifest(source_root: Path, manifest_path: Path) -> tuple[int, int, int, int]:
    if not manifest_path.is_file():
        return (0, 0, 0, 0)

    try:
        payload = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return (0, 0, 0, 0)

    if not isinstance(payload, dict) or payload.get("schema_version") != SCHEMA_VERSION:
        return (0, 0, 0, 0)

    saved_files = payload.get("files")
    saved_dirs = payload.get("dirs")
    if not isinstance(saved_files, dict) or not isinstance(saved_dirs, dict):
        return (0, 0, 0, 0)

    standalone_files, dir_entries = _walk_tracked(source_root)
    restored_files = 0
    total_files = 0
    restored_dirs = 0
    total_dirs = 0
    unchanged_dirs: set[str] = set()

    for rel, path in standalone_files:
        total_files += 1
        entry = saved_files.get(rel)
        if isinstance(entry, dict) and entry.get("sha256") == _sha256_file(path):
            mtime_ns = entry.get("mtime_ns")
            if isinstance(mtime_ns, int):
                os.utime(path, ns=(mtime_ns, mtime_ns))
                restored_files += 1

    for rel_dir, current, child_dirs, child_files in dir_entries:
        total_dirs += 1
        all_children_unchanged = True

        for name in child_files:
            total_files += 1
            file_path = current / name
            rel_file = f"{rel_dir}/{name}"
            entry = saved_files.get(rel_file)
            if isinstance(entry, dict) and entry.get("sha256") == _sha256_file(file_path):
                mtime_ns = entry.get("mtime_ns")
                if isinstance(mtime_ns, int):
                    os.utime(file_path, ns=(mtime_ns, mtime_ns))
                    restored_files += 1
                else:
                    all_children_unchanged = False
            else:
                all_children_unchanged = False

        for name in child_dirs:
            if f"{rel_dir}/{name}" not in unchanged_dirs:
                all_children_unchanged = False

        dir_entry = saved_dirs.get(rel_dir)
        if (
            all_children_unchanged
            and isinstance(dir_entry, dict)
            and dir_entry.get("entries") == sorted(child_dirs + child_files)
            and isinstance(dir_entry.get("mtime_ns"), int)
        ):
            mtime_ns = dir_entry["mtime_ns"]
            os.utime(current, ns=(mtime_ns, mtime_ns))
            unchanged_dirs.add(rel_dir)
            restored_dirs += 1

    return (restored_files, total_files, restored_dirs, total_dirs)


def main(argv: list[str]) -> int:
    if len(argv) != 4 or argv[1] not in ("save", "restore"):
        print("Usage: rust_cache_mtimes.py <save|restore> <source_root> <manifest_path>", file=sys.stderr)
        return 2

    command, source_root, manifest_path = argv[1], Path(argv[2]), Path(argv[3])
    if command == "save":
        file_count, dir_count = save_manifest(source_root, manifest_path)
        print(f"Recorded Rust input mtimes for {file_count} files and {dir_count} directories.")
        return 0

    restored_files, total_files, restored_dirs, total_dirs = restore_manifest(source_root, manifest_path)
    if total_files == 0 and total_dirs == 0:
        print("No Rust mtime manifest available; leaving checkout mtimes untouched.")
    else:
        print(
            f"Restored mtimes for {restored_files}/{total_files} Rust input files "
            f"and {restored_dirs}/{total_dirs} directories."
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
