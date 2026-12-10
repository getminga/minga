"""Tests for shared local Xcode build cache, job cap, and Storyboard build settings.

Run: python3 -m unittest discover -s test/scripts -p 'xcode_build_settings_test.py'
"""

import argparse
import importlib.util
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "design/tools/storyboard"))

import xcode_build_settings  # noqa: E402


def load_renders():
    spec = importlib.util.spec_from_file_location("renders", ROOT / "design/tools/storyboard/renders.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


renders = load_renders()


class LocalCacheSettingsTest(unittest.TestCase):
    def test_defaults_to_xdg_cache_home_outside_ci(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = {"XDG_CACHE_HOME": tmp}
            settings = xcode_build_settings.local_cache_settings(env)
            expected = Path(tmp) / "minga" / "xcode-cas"
            self.assertTrue(expected.is_dir())
            self.assertEqual(settings, [
                "COMPILATION_CACHE_ENABLE_CACHING=YES",
                f"COMPILATION_CACHE_CAS_PATH={expected}",
                "COMPILATION_CACHE_KEEP_CAS_DIRECTORY=YES",
                "COMPILATION_CACHE_LIMIT_SIZE=4G",
            ])

    def test_skips_in_ci_or_when_xcconfig_is_set(self):
        self.assertEqual(xcode_build_settings.local_cache_settings({"CI": "true"}, create_dir=False), [])
        self.assertEqual(
            xcode_build_settings.local_cache_settings({"XCODE_XCCONFIG_FILE": "/tmp/ci.xcconfig"}, create_dir=False),
            [],
        )

    def test_explicit_cas_dir_overrides_ci_and_false_disables(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = {"CI": "true", "MINGA_XCODE_CAS_DIR": tmp, "MINGA_XCODE_CAS_LIMIT": "8G"}
            settings = xcode_build_settings.local_cache_settings(env)
            self.assertIn(f"COMPILATION_CACHE_CAS_PATH={tmp}", settings)
            self.assertIn("COMPILATION_CACHE_LIMIT_SIZE=8G", settings)

        for value in ("", "0", "false", "off", "NO"):
            with self.subTest(value=value):
                self.assertEqual(
                    xcode_build_settings.local_cache_settings({"MINGA_XCODE_CAS_DIR": value}, create_dir=False),
                    [],
                )


class JobLimitArgsTest(unittest.TestCase):
    def test_caps_to_perf_cores_on_heterogeneous_darwin_outside_ci(self):
        self.assertEqual(
            xcode_build_settings.job_limit_args({}, perf_cores=4, total_cores=8, platform="darwin"),
            ["-jobs", "4"],
        )
        self.assertEqual(
            xcode_build_settings.job_limit_args({}, perf_cores=8, total_cores=8, platform="darwin"),
            [],
        )
        self.assertEqual(
            xcode_build_settings.job_limit_args({"CI": "true"}, perf_cores=4, total_cores=8, platform="darwin"),
            [],
        )
        self.assertEqual(
            xcode_build_settings.job_limit_args({}, perf_cores=4, total_cores=8, platform="linux"),
            [],
        )

    def test_explicit_override_and_validation(self):
        self.assertEqual(xcode_build_settings.job_limit_args({"MINGA_XCODEBUILD_JOBS": "6"}), ["-jobs", "6"])
        for value in ("", "0", "auto", "unlimited", "off"):
            with self.subTest(value=value):
                self.assertEqual(xcode_build_settings.job_limit_args({"MINGA_XCODEBUILD_JOBS": value}), [])
        for bad in ("-2", "fast"):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                xcode_build_settings.job_limit_args({"MINGA_XCODEBUILD_JOBS": bad})


class XcodegenArgsTest(unittest.TestCase):
    def test_uses_cache_only_when_project_pbxproj_exists(self):
        with tempfile.TemporaryDirectory() as tmp:
            macos = Path(tmp)
            self.assertEqual(xcode_build_settings.xcodegen_args(macos), ["xcodegen", "generate", "--quiet"])
            pbx = macos / "Minga.xcodeproj" / "project.pbxproj"
            pbx.parent.mkdir(parents=True)
            pbx.write_text("// project\n")
            self.assertEqual(
                xcode_build_settings.xcodegen_args(macos),
                ["xcodegen", "generate", "--quiet", "--use-cache"],
            )


class RenderMacosBuildSettingsTest(unittest.TestCase):
    def test_render_macos_shares_macos_derived_data_and_disables_indexing(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out = root / "_build" / "storyboard"
            transcript = out / "transcripts" / "edit.plain" / "macos-doom_one-1440.json"
            transcript.parent.mkdir(parents=True)
            transcript.write_text("{}")
            pbx = root / "macos" / "Minga.xcodeproj" / "project.pbxproj"
            pbx.parent.mkdir(parents=True)
            pbx.write_text("// project\n")

            calls = []

            def fake_run(command, cwd=renders.ROOT, env=None):
                calls.append((command, cwd))
                if command[0] == "xcodebuild":
                    derived = Path(command[command.index("-derivedDataPath") + 1])
                    binary = derived / "Build/Products/Debug/PreviewHost.app/Contents/MacOS/PreviewHost"
                    binary.parent.mkdir(parents=True, exist_ok=True)
                    binary.write_text("#!/bin/sh\n")
                elif command[0].endswith("/PreviewHost"):
                    jobs = json.loads(Path(env["PREVIEW_STORYBOARD_JOBS"]).read_text())
                    for job in jobs:
                        Path(job["output"] + ".json").parent.mkdir(parents=True, exist_ok=True)
                        Path(job["output"] + ".json").write_text("{}")

            args = argparse.Namespace(out=out, skip_build=False, quarantine_native_tooltip=True, interactive_tooltip=False)
            fake_env = {"XDG_CACHE_HOME": str(root / "cache"), "MINGA_APP_PROTOCOL_PREGENERATED": "1"}
            with patch.object(renders, "ROOT", root), \
                    patch.object(renders, "run", fake_run), \
                    patch.object(xcode_build_settings, "_sysctl_int", side_effect=[4, 8]), \
                    patch.object(xcode_build_settings.sys, "platform", "darwin"), \
                    patch.dict(os.environ, fake_env, clear=True):
                renders.cmd_render_macos(args)

            xcodegen_cmd, xcodegen_cwd = calls[0]
            self.assertEqual(xcodegen_cmd, ["xcodegen", "generate", "--quiet", "--use-cache"])
            self.assertEqual(xcodegen_cwd, root / "macos")

            xcodebuild_cmd, _ = calls[1]
            self.assertEqual(xcodebuild_cmd[xcodebuild_cmd.index("-derivedDataPath") + 1], str(root / "macos" / "DerivedData"))
            self.assertIn("CODE_SIGNING_ALLOWED=NO", xcodebuild_cmd)
            self.assertIn("COMPILER_INDEX_STORE_ENABLE=NO", xcodebuild_cmd)
            self.assertIn("COMPILATION_CACHE_ENABLE_CACHING=YES", xcodebuild_cmd)
            self.assertEqual(xcodebuild_cmd[xcodebuild_cmd.index("-jobs") + 1], "4")


class XcodebuildLockTest(unittest.TestCase):
    def test_lock_path_defaults_outside_ci_and_honors_overrides(self):
        with tempfile.TemporaryDirectory() as tmp:
            expected = Path(tmp) / "minga" / "xcodebuild.lock"
            self.assertEqual(xcode_build_settings.lock_path({"XDG_CACHE_HOME": tmp}), expected)
            self.assertIsNone(xcode_build_settings.lock_path({"CI": "true"}))
            self.assertEqual(
                xcode_build_settings.lock_path({"CI": "true", "XDG_CACHE_HOME": tmp, "MINGA_XCODEBUILD_LOCK": "1"}),
                expected,
            )
            custom = Path(tmp) / "custom.lock"
            self.assertEqual(
                xcode_build_settings.lock_path({"MINGA_XCODEBUILD_LOCK": str(custom)}),
                custom,
            )
            for value in ("", "0", "false", "off", "NO"):
                with self.subTest(value=value):
                    self.assertIsNone(xcode_build_settings.lock_path({"MINGA_XCODEBUILD_LOCK": value}))

    def test_xcodebuild_lock_serializes_concurrent_processes(self):
        import subprocess
        with tempfile.TemporaryDirectory() as tmp:
            lock_file = Path(tmp) / "xcodebuild.lock"
            env = {"MINGA_XCODEBUILD_LOCK": str(lock_file)}
            with xcode_build_settings.xcodebuild_lock(env) as acquired:
                self.assertEqual(acquired, lock_file)
                probe = subprocess.run(
                    [
                        sys.executable, "-c",
                        (
                            "import fcntl, sys; "
                            f"f = open({str(lock_file)!r}, 'a+'); "
                            "fcntl.flock(f.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)"
                        ),
                    ],
                    capture_output=True,
                    text=True,
                )
                self.assertNotEqual(probe.returncode, 0, "second process must not acquire held lock")

            probe_after = subprocess.run(
                [
                    sys.executable, "-c",
                    (
                        "import fcntl; "
                        f"f = open({str(lock_file)!r}, 'a+'); "
                        "fcntl.flock(f.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)"
                    ),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(probe_after.returncode, 0, probe_after.stderr)


class FocusedMacosUnitTest(unittest.TestCase):
    def test_normalize_only_selector_prefixes_minga_tests_by_default(self):
        from importlib.machinery import SourceFileLoader
        loader = SourceFileLoader("test_macos_unit_mod", str(ROOT / "scripts/test_macos_unit"))
        spec = importlib.util.spec_from_loader(loader.name, loader)
        mod = importlib.util.module_from_spec(spec)
        loader.exec_module(mod)
        self.assertEqual(mod.normalize_only_selector("AgentChatViewTests"), "MingaTests/AgentChatViewTests")
        self.assertEqual(mod.normalize_only_selector("MingaHostedTests/EditorFocusPolicyTests"), "MingaHostedTests/EditorFocusPolicyTests")
        self.assertEqual(mod.normalize_only_selector("MingaTests"), "MingaTests")
        with self.assertRaises(ValueError):
            mod.normalize_only_selector("   ")

    def test_skip_build_without_only_is_rejected(self):
        import subprocess
        result = subprocess.run(
            [sys.executable, str(ROOT / "scripts/test_macos_unit"), "--skip-build"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("--skip-build requires --only", result.stderr)


if __name__ == "__main__":
    unittest.main()
