#!/usr/bin/env python3
"""Preserve content-addressed mtimes for SwiftPM package inputs across CI cache restores.

GitHub Actions' checkout and artifact downloads give source files fresh mtimes, which
makes `swift test` recompile unchanged SwiftPM packages (`MingaProtocol`,
`MingaRustCore`) even when their `.build` directories are restored from cache.

Saving a per-file SHA-256 + mtime manifest inside `<package-dir>/.build` and restoring
mtimes only for byte-identical files lets SwiftPM skip unchanged compilations while
still rebuilding anything whose content changed.
"""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile

SCHEMA_VERSION = 1


def _sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while chunk := handle.read(65536):
            digest.update(chunk)
    return digest.hexdigest()


def _walk_package_files(package_dir: Path):
    """Yield (relative_posix_path, path) for non-hidden regular files outside `.build`."""
    results: list[tuple[str, Path]] = []
    for dirpath, dirnames, filenames in os.walk(package_dir, topdown=True, followlinks=False):
        current = Path(dirpath)
        rel_dir = current.relative_to(package_dir)
        dirnames[:] = sorted(
            name
            for name in dirnames
            if not name.startswith(".") and name != ".build" and not (current / name).is_symlink()
        )
        for name in sorted(filenames):
            if name.startswith("."):
                continue
            path = current / name
            if path.is_symlink() or not path.is_file():
                continue
            rel = (rel_dir / name).as_posix() if rel_dir.parts else name
            results.append((rel, path))
    return results


def save_manifest(package_dir: Path, manifest_path: Path) -> int:
    files: dict[str, dict[str, object]] = {}
    for rel, path in _walk_package_files(package_dir):
        st = path.stat()
        files[rel] = {"sha256": _sha256_file(path), "mtime_ns": st.st_mtime_ns}

    manifest = {"schema": SCHEMA_VERSION, "files": files}
    manifest_path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=".swiftpm-mtimes-", dir=manifest_path.parent)
    try:
        with os.fdopen(fd, "w") as handle:
            json.dump(manifest, handle, indent=2, sort_keys=True)
            handle.write("\n")
        os.replace(tmp_name, manifest_path)
    except Exception:
        Path(tmp_name).unlink(missing_ok=True)
        raise
    return len(files)


def restore_manifest(package_dir: Path, manifest_path: Path) -> tuple[int, int]:
    if not manifest_path.is_file():
        return 0, 0
    try:
        manifest = json.loads(manifest_path.read_text())
    except (OSError, ValueError):
        return 0, 0
    if manifest.get("schema") != SCHEMA_VERSION or not isinstance(manifest.get("files"), dict):
        return 0, 0

    recorded = manifest["files"]
    restored = 0
    skipped = 0
    for rel, path in _walk_package_files(package_dir):
        entry = recorded.get(rel)
        if not isinstance(entry, dict):
            skipped += 1
            continue
        expected_sha = entry.get("sha256")
        mtime_ns = entry.get("mtime_ns")
        if not isinstance(expected_sha, str) or type(mtime_ns) is not int:
            skipped += 1
            continue
        if _sha256_file(path) != expected_sha:
            skipped += 1
            continue
        st = path.stat()
        os.utime(path, ns=(st.st_atime_ns, mtime_ns))
        restored += 1
    return restored, skipped


def main(argv: list[str]) -> int:
    if len(argv) != 4 or argv[1] not in ("save", "restore"):
        print(f"usage: {argv[0]} {{save|restore}} <package-dir> <manifest-path>", file=sys.stderr)
        return 2
    action = argv[1]
    package_dir = Path(argv[2])
    manifest_path = Path(argv[3])
    if not package_dir.is_dir():
        print(f"error: package directory does not exist: {package_dir}", file=sys.stderr)
        return 1
    if action == "save":
        count = save_manifest(package_dir, manifest_path)
        print(f"swiftpm_cache_mtimes: saved {count} files to {manifest_path}")
    else:
        restored, skipped = restore_manifest(package_dir, manifest_path)
        print(f"swiftpm_cache_mtimes: restored {restored} files, skipped {skipped} from {manifest_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
