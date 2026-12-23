#!/usr/bin/env python3
"""Unit tests for scripts/prune_gh_caches.py."""

from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import subprocess
import unittest
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/prune_gh_caches.py"
SPEC = importlib.util.spec_from_file_location("prune_gh_caches", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


def _entry(cache_id: int, key: str, created_at: str, ref: str = "refs/heads/main", size: int = 1000):
    return {
        "id": cache_id,
        "key": key,
        "created_at": created_at,
        "ref": ref,
        "size_in_bytes": size,
    }


class PruneGhCachesTest(unittest.TestCase):
    def test_selects_superseded_caches_and_preserves_keep_key(self) -> None:
        caches = [
            _entry(1, "prefix-old", "2026-12-01T00:00:00Z"),
            _entry(2, "prefix-keep-me", "2026-12-02T00:00:00Z"),
            _entry(3, "prefix-mid", "2026-12-03T00:00:00Z"),
            _entry(4, "prefix-new", "2026-12-04T00:00:00Z"),
        ]
        to_delete = MODULE.select_caches_to_delete(caches, keep=1, keep_key="prefix-keep-me")
        self.assertEqual([entry["id"] for entry in to_delete], [3, 1])

    def test_filters_by_prefix_and_ref_and_handles_missing_keep_key(self) -> None:
        payload = [
            {
                "actions_caches": [
                    _entry(1, "xcode-cas-v1-a", "2026-12-01T00:00:00Z", ref="refs/heads/main"),
                    _entry(2, "xcode-cas-v1-b", "2026-12-02T00:00:00Z", ref="refs/heads/main"),
                    _entry(3, "xcode-cas-v1-pr", "2026-12-01T00:00:00Z", ref="refs/pull/12/merge"),
                    _entry(4, "other-prefix-x", "2026-12-01T00:00:00Z", ref="refs/heads/main"),
                ]
            }
        ]
        calls: list[list[str]] = []

        def fake_run(cmd: list[str], **_kwargs):
            calls.append(cmd)
            if "--paginate" in cmd:
                return subprocess.CompletedProcess(cmd, 0, stdout=json.dumps(payload), stderr="")
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        with mock.patch.object(MODULE.subprocess, "run", side_effect=fake_run):
            rc = MODULE.prune_caches(
                repo="getminga/minga",
                prefix="xcode-cas-v1-",
                keep=1,
                keep_key="xcode-cas-v1-missing",
                ref="refs/heads/main",
            )
        self.assertEqual(rc, 0)
        delete_calls = [cmd for cmd in calls if "-X" in cmd and "DELETE" in cmd]
        self.assertEqual(len(delete_calls), 1)
        self.assertIn("repos/getminga/minga/actions/caches/1", delete_calls[0])

    def test_handles_empty_cache_list(self) -> None:
        def fake_run(cmd: list[str], **_kwargs):
            return subprocess.CompletedProcess(cmd, 0, stdout='[{"actions_caches": []}]', stderr="")

        with mock.patch.object(MODULE.subprocess, "run", side_effect=fake_run):
            rc = MODULE.prune_caches(repo="getminga/minga", prefix="xcode-cas-v1-")
        self.assertEqual(rc, 0)

    def test_orders_mixed_precision_iso_timestamps_accurately(self) -> None:
        caches = [
            _entry(1, "prefix-whole", "2026-12-01T00:00:00Z"),
            _entry(2, "prefix-frac", "2026-12-01T00:00:00.500Z"),
        ]
        to_delete = MODULE.select_caches_to_delete(caches, keep=1)
        self.assertEqual([entry["id"] for entry in to_delete], [1])

    def test_handles_404_delete_gracefully_unless_strict(self) -> None:
        payload = [
            {
                "actions_caches": [
                    _entry(10, "prefix-old", "2026-12-01T00:00:00Z"),
                    _entry(11, "prefix-new", "2026-12-02T00:00:00Z"),
                ]
            }
        ]

        def fake_run(cmd: list[str], **_kwargs):
            if "--paginate" in cmd:
                return subprocess.CompletedProcess(cmd, 0, stdout=json.dumps(payload), stderr="")
            return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="gh: Not Found (HTTP 404)")

        with mock.patch.object(MODULE.subprocess, "run", side_effect=fake_run):
            self.assertEqual(
                MODULE.prune_caches(repo="getminga/minga", prefix="prefix-", keep=1), 0
            )
            self.assertEqual(
                MODULE.prune_caches(repo="getminga/minga", prefix="prefix-", keep=1, strict=True),
                1,
            )


if __name__ == "__main__":
    unittest.main()
