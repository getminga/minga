#!/usr/bin/env python3
"""Prune superseded GitHub Actions caches for a given key prefix.

Best-effort by default so concurrent eviction or transient API errors never
fail a release build.
"""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import json
import subprocess
import sys
from typing import Any
from urllib.parse import quote


def _list_caches(repo: str, prefix: str, ref: str | None) -> list[dict[str, Any]]:
    endpoint = f"repos/{repo}/actions/caches?per_page=100&key={quote(prefix, safe='')}"
    result = subprocess.run(
        ["gh", "api", "--paginate", "--slurp", endpoint],
        capture_output=True,
        text=True,
        check=True,
    )
    pages = json.loads(result.stdout)
    caches: list[dict[str, Any]] = []
    for page in pages:
        for entry in page.get("actions_caches", []):
            key = entry.get("key", "")
            if not key.startswith(prefix):
                continue
            if ref is not None and entry.get("ref") != ref:
                continue
            caches.append(entry)
    return caches


def _created_at_key(entry: dict[str, Any]) -> tuple[datetime, int]:
    raw = entry.get("created_at")
    if isinstance(raw, str) and raw:
        try:
            parsed = datetime.fromisoformat(raw.replace("Z", "+00:00"))
            if parsed.tzinfo is None:
                parsed = parsed.replace(tzinfo=timezone.utc)
        except ValueError:
            parsed = datetime.min.replace(tzinfo=timezone.utc)
    else:
        parsed = datetime.min.replace(tzinfo=timezone.utc)
    return (parsed, int(entry.get("id", 0)))


def select_caches_to_delete(
    caches: list[dict[str, Any]],
    keep: int = 1,
    keep_key: str | None = None,
) -> list[dict[str, Any]]:
    ordered = sorted(caches, key=_created_at_key, reverse=True)
    kept_ids: set[int] = set()
    if keep_key:
        for entry in ordered:
            if entry.get("key") == keep_key:
                kept_ids.add(int(entry["id"]))
    for entry in ordered[: max(keep, 0)]:
        kept_ids.add(int(entry["id"]))
    return [entry for entry in ordered if int(entry["id"]) not in kept_ids]


def _delete_cache(repo: str, cache_id: int) -> tuple[bool, str]:
    result = subprocess.run(
        ["gh", "api", "-X", "DELETE", f"repos/{repo}/actions/caches/{cache_id}"],
        capture_output=True,
        text=True,
    )
    if result.returncode == 0:
        return True, ""
    detail = (result.stderr or result.stdout).strip()
    return False, detail


def prune_caches(
    repo: str,
    prefix: str,
    keep: int = 1,
    keep_key: str | None = None,
    ref: str | None = None,
    dry_run: bool = False,
    strict: bool = False,
) -> int:
    try:
        caches = _list_caches(repo, prefix, ref)
    except (subprocess.CalledProcessError, json.JSONDecodeError, OSError) as exc:
        print(f"warning: failed to list caches for prefix {prefix!r}: {exc}", file=sys.stderr)
        return 1 if strict else 0

    to_delete = select_caches_to_delete(caches, keep=keep, keep_key=keep_key)
    if not to_delete:
        print(f"No superseded caches to prune for prefix {prefix!r} ({len(caches)} matched).")
        return 0

    deleted = 0
    freed_bytes = 0
    failures = 0
    for entry in to_delete:
        cache_id = int(entry["id"])
        size = int(entry.get("size_in_bytes", 0))
        key = entry.get("key", "")
        if dry_run:
            print(f"[dry-run] Would delete cache {cache_id} ({size} B): {key}")
            deleted += 1
            freed_bytes += size
            continue
        ok, detail = _delete_cache(repo, cache_id)
        if ok:
            print(f"Deleted cache {cache_id} ({size} B): {key}")
            deleted += 1
            freed_bytes += size
        else:
            failures += 1
            print(
                f"warning: failed to delete cache {cache_id} ({key}): {detail}",
                file=sys.stderr,
            )

    print(
        f"Pruned {deleted}/{len(to_delete)} superseded caches for prefix {prefix!r} "
        f"(freed {freed_bytes / 1_000_000:.1f} MB)."
    )
    if failures and strict:
        return 1
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", required=True, help="GitHub repository (owner/name)")
    parser.add_argument("--prefix", required=True, help="Cache key prefix to prune")
    parser.add_argument("--keep", type=int, default=1, help="Number of newest caches to keep")
    parser.add_argument("--keep-key", default=None, help="Exact cache key to always keep")
    parser.add_argument("--ref", default=None, help="Only prune caches on this git ref")
    parser.add_argument("--dry-run", action="store_true", help="Report deletions without acting")
    parser.add_argument("--strict", action="store_true", help="Exit non-zero on API failures")
    args = parser.parse_args(argv)
    return prune_caches(
        repo=args.repo,
        prefix=args.prefix,
        keep=args.keep,
        keep_key=args.keep_key,
        ref=args.ref,
        dry_run=args.dry_run,
        strict=args.strict,
    )


if __name__ == "__main__":
    raise SystemExit(main())
