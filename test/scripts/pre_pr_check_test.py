"""Tests for `scripts/pre_pr_check` and `scripts/lib/visual_receipt.py`.

Run: python3 -m unittest discover -s test/scripts -p 'pre_pr_check_test.py'
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


class PrePrCheckTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.repo = self.root / "repo"
        self.bin_dir = self.root / "bin"
        self.log = self.root / "calls.log"
        self.repo.mkdir()
        self.bin_dir.mkdir()

        # Copy the real gate scripts and helpers into the isolated repo.
        (self.repo / "scripts" / "lib").mkdir(parents=True)
        for rel in (
            "scripts/pre_pr_check",
            "scripts/check_storyboard",
            "scripts/lib/changed_files.sh",
            "scripts/lib/visual_receipt.py",
            "scripts/check_spec_code_paths.py",
        ):
            dest = self.repo / rel
            shutil.copy2(ROOT / rel, dest)
        (self.repo / "scripts/pre_pr_check").chmod(0o755)
        (self.repo / "scripts/check_storyboard").chmod(0o755)
        (self.repo / "scripts/lib/visual_receipt.py").chmod(0o755)

        # Stub `scripts/lint` inside the repo so we can observe calls cleanly without invoking Mix.
        lint_stub = self.repo / "scripts/lint"
        lint_stub.write_text(
            f'#!/bin/sh\necho "lint $*" >> "{self.log}"\nexit "${{LINT_EXIT:-0}}"\n',
            encoding="utf-8",
        )
        lint_stub.chmod(0o755)

        # Provide controlled PATH binaries: real git/bash/grep/awk/tr/mktemp/cat/rm/mkdir/python3, plus stubbed cargo and uname.
        for cmd in ("bash", "git", "grep", "awk", "tr", "mktemp", "cat", "rm", "mkdir"):
            resolved = shutil.which(cmd)
            self.assertIsNotNone(resolved, f"expected {cmd} on PATH")
            (self.bin_dir / cmd).symlink_to(resolved)
        (self.bin_dir / "python3").symlink_to(sys.executable)

        cargo_stub = self.bin_dir / "cargo"
        cargo_stub.write_text(
            f'#!/bin/sh\necho "cargo $*" >> "{self.log}"\nexit "${{CARGO_EXIT:-0}}"\n',
            encoding="utf-8",
        )
        cargo_stub.chmod(0o755)

        uname_stub = self.bin_dir / "uname"
        uname_stub.write_text(
            '#!/bin/sh\necho "${FAKE_HOST_OS:-Darwin}"\n',
            encoding="utf-8",
        )
        uname_stub.chmod(0o755)

        self.env = {
            "HOME": str(self.root),
            "PATH": str(self.bin_dir),
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_AUTHOR_NAME": "Pre PR Test",
            "GIT_AUTHOR_EMAIL": "pre-pr@example.com",
            "GIT_COMMITTER_NAME": "Pre PR Test",
            "GIT_COMMITTER_EMAIL": "pre-pr@example.com",
            "CREDO_CHANGED_BASE_REF": "main",
        }

        self.git("init", "-b", "main")
        self.write_file(".gitignore", "_build/\n")
        self.write_file("README.md", "baseline\n")
        self.write_file("lib/example.ex", "defmodule Example do\nend\n")
        self.write_file("rust/Cargo.toml", "[workspace]\n")
        self.write_file("rust/proofs/README.md", "proofs readme\n")
        self.write_file("docs/design_tokens.toml", "spacing = 8\n")
        self.write_file("lib/minga/theme/astro_dark.ex", "defmodule Minga.Theme.AstroDark do\nend\n")
        self.write_file("macos/Sources/ContentView.swift", "struct ContentView {}\n")
        self.write_file("macos/Sources/Views/ExampleView.swift", "struct ExampleView {}\n")
        self.write_file("rust/minga-gtk/src/main.rs", "fn main() {}\n")
        self.write_file("rust/minga-gtk/src/surface/example.rs", "pub fn draw() {}\n")
        self.commit("initial")
        self.git("checkout", "-b", "feature")

    def tearDown(self):
        self.tmp.cleanup()

    def git(self, *args):
        subprocess.run(["git", *args], cwd=self.repo, env=self.env, check=True, capture_output=True, text=True)

    def write_file(self, rel, content):
        path = self.repo / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")

    def commit(self, message):
        self.git("add", "-A")
        self.git("commit", "-m", message)

    def run_gate(self, *args, extra_env=None):
        env = dict(self.env)
        if extra_env:
            env.update(extra_env)
        result = subprocess.run(
            ["bash", str(self.repo / "scripts/pre_pr_check"), *args],
            cwd=self.repo,
            env=env,
            capture_output=True,
            text=True,
        )
        calls = self.log.read_text(encoding="utf-8").splitlines() if self.log.is_file() else []
        return result, calls

    def run_receipt(self, *args, extra_env=None):
        env = dict(self.env)
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            [sys.executable, str(self.repo / "scripts/lib/visual_receipt.py"), *args],
            cwd=self.repo,
            env=env,
            capture_output=True,
            text=True,
        )

    def test_docs_only_branch_skips_elixir_rust_and_storyboard(self):
        self.write_file("README.md", "updated docs\n")
        self.commit("docs change")

        result, calls = self.run_gate()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, [])
        self.assertIn("[pass] spec-code", result.stdout)
        self.assertIn("[skip] elixir.lint", result.stdout)
        self.assertIn("[skip] rust.fmt", result.stdout)
        self.assertIn("[skip] storyboard", result.stdout)

    def test_elixir_only_branch_runs_lint_fast_and_skips_rust_and_storyboard(self):
        self.write_file("lib/example.ex", "defmodule Example do\n  def ok, do: :ok\nend\n")
        self.commit("elixir change")

        result, calls = self.run_gate()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, ["lint fast"])
        self.assertIn("[pass] elixir.lint", result.stdout)
        self.assertIn("[skip] rust.fmt", result.stdout)
        self.assertIn("[skip] storyboard", result.stdout)

    def test_serial_flag_forwards_to_lint(self):
        self.write_file("lib/example.ex", "defmodule Example do\n  def ok, do: :serial\nend\n")
        self.commit("elixir change")

        result, calls = self.run_gate("--serial")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, ["lint --serial fast"])

    def test_rust_only_branch_runs_cargo_fmt_and_clippy(self):
        self.write_file("rust/minga-wire/src/lib.rs", "pub fn ok() {}\n")
        self.commit("rust change")

        result, calls = self.run_gate()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(
            calls,
            [
                "cargo fmt --check",
                "cargo clippy --locked --workspace --all-targets -- -D warnings",
            ],
        )
        self.assertIn("[skip] elixir.lint", result.stdout)
        self.assertIn("[pass] rust.fmt", result.stdout)
        self.assertIn("[pass] rust.clippy", result.stdout)
        self.assertIn("[skip] storyboard", result.stdout)

    def test_macos_visual_change_fails_without_receipt_and_passes_with_fresh_receipt(self):
        self.write_file("macos/Sources/Views/ExampleView.swift", "struct ExampleView { let x = 1 }\n")
        self.commit("macos view change")

        missing, _ = self.run_gate()
        self.assertEqual(missing.returncode, 1)
        self.assertIn("[FAIL] storyboard", missing.stdout)
        self.assertIn("Missing Storyboard receipt", missing.stdout)
        self.assertIn("macos/Sources/Views/ExampleView.swift", missing.stdout)

        wrote = self.run_receipt("write", "--host-os", "Darwin", "--only", "chrome.example")
        self.assertEqual(wrote.returncode, 0, wrote.stderr)
        receipt = json.loads((self.repo / "_build/storyboard/receipt.json").read_text(encoding="utf-8"))
        self.assertEqual(receipt["host_os"], "Darwin")
        self.assertEqual(receipt["only"], ["chrome.example"])

        passed, _ = self.run_gate()
        self.assertEqual(passed.returncode, 0, passed.stdout + passed.stderr)
        self.assertIn("[pass] storyboard", passed.stdout)

        # Editing the visual file after Storyboard ran invalidates the receipt.
        self.write_file("macos/Sources/Views/ExampleView.swift", "struct ExampleView { let x = 2 }\n")
        stale, _ = self.run_gate()
        self.assertEqual(stale.returncode, 1)
        self.assertIn("[FAIL] storyboard", stale.stdout)
        self.assertIn("Storyboard receipt is stale", stale.stdout)
        self.assertIn("macos/Sources/Views/ExampleView.swift", stale.stdout)

    def test_platform_scoping_for_macos_vs_gtk_visual_files(self):
        self.write_file("macos/Sources/Views/ExampleView.swift", "struct ExampleView { let x = 3 }\n")
        self.commit("macos view change")

        linux_result, _ = self.run_gate(extra_env={"FAKE_HOST_OS": "Linux"})
        self.assertEqual(linux_result.returncode, 0, linux_result.stdout + linux_result.stderr)
        self.assertIn("[skip] storyboard", linux_result.stdout)
        self.assertIn("macOS-only visual files changed", linux_result.stdout)

    def test_gtk_visual_change_requires_receipt_on_linux_and_skips_macos_storyboard(self):
        self.write_file("rust/minga-gtk/src/main.rs", "fn main() { let _ = 1; }\n")
        self.commit("gtk view change")

        darwin_result, _ = self.run_gate(extra_env={"FAKE_HOST_OS": "Darwin"})
        self.assertEqual(darwin_result.returncode, 0, darwin_result.stdout + darwin_result.stderr)
        self.assertIn("[skip] storyboard", darwin_result.stdout)
        self.assertIn("Linux GTK-only visual files changed", darwin_result.stdout)

        linux_missing, _ = self.run_gate(extra_env={"FAKE_HOST_OS": "Linux"})
        self.assertEqual(linux_missing.returncode, 1)
        self.assertIn("[FAIL] storyboard", linux_missing.stdout)

        wrote = self.run_receipt("write", "--host-os", "Linux")
        self.assertEqual(wrote.returncode, 0, wrote.stderr)

        linux_ok, _ = self.run_gate(extra_env={"FAKE_HOST_OS": "Linux"})
        self.assertEqual(linux_ok.returncode, 0, linux_ok.stdout + linux_ok.stderr)
        self.assertIn("[pass] storyboard", linux_ok.stdout)

    def test_rust_doc_only_change_skips_cargo_checks_and_mixed_change_runs_them(self):
        self.write_file("rust/proofs/README.md", "updated proofs readme\n")
        self.commit("rust proofs readme only")

        proofs_readme_only, calls = self.run_gate()
        self.assertEqual(proofs_readme_only.returncode, 0, proofs_readme_only.stdout + proofs_readme_only.stderr)
        self.assertEqual(calls, [])
        self.assertIn("[skip] rust.fmt", proofs_readme_only.stdout)
        self.assertIn("[skip] rust.clippy", proofs_readme_only.stdout)

        # Reset off the spec root before testing a mixed README + Rust source change so spec-code stays clean.
        self.git("reset", "--hard", "main")
        self.write_file("rust/minga-wire/README.md", "wire readme\n")
        self.commit("rust crate readme only")

        crate_readme_only, calls = self.run_gate()
        self.assertEqual(crate_readme_only.returncode, 0, crate_readme_only.stdout + crate_readme_only.stderr)
        self.assertEqual(calls, [])
        self.assertIn("[skip] rust.fmt", crate_readme_only.stdout)
        self.assertIn("[skip] rust.clippy", crate_readme_only.stdout)

        self.write_file("rust/minga-wire/src/lib.rs", "pub fn mixed() {}\n")
        self.commit("mixed rust readme and source")

        mixed, calls = self.run_gate()
        self.assertEqual(mixed.returncode, 0, mixed.stdout + mixed.stderr)
        self.assertEqual(
            calls,
            [
                "cargo fmt --check",
                "cargo clippy --locked --workspace --all-targets -- -D warnings",
            ],
        )
        self.assertIn("[pass] rust.fmt", mixed.stdout)
        self.assertIn("[pass] rust.clippy", mixed.stdout)

    def test_large_mixed_diff_with_early_rust_path_still_schedules_rust_checks(self):
        # Commit a Rust source first so `changed_files` emits it at the start of a >64 KiB stream, exercising SIGPIPE handling under `set -o pipefail`.
        self.write_file("rust/minga-wire/src/lib.rs", "pub fn early() {}\n")
        self.write_file("rust/minga-wire/README.md", "wire readme\n")
        self.commit("early rust change")
        docs_dir = self.repo / "docs" / "bulk"
        docs_dir.mkdir(parents=True, exist_ok=True)
        for i in range(3000):
            (docs_dir / f"example-{i:05d}.md").write_text("x\n", encoding="utf-8")

        plan, calls = self.run_gate("--plan")
        self.assertEqual(plan.returncode, 0, plan.stdout + plan.stderr)
        self.assertEqual(calls, [])
        self.assertIn("[run]  rust.fmt", plan.stdout)
        self.assertIn("[run]  rust.clippy", plan.stdout)

    def test_full_suite_visual_change_rejects_filtered_receipt_and_passes_with_full_receipt(self):
        self.write_file("docs/design_tokens.toml", "spacing = 12\n")
        self.commit("design token change")

        filtered = self.run_receipt("write", "--host-os", "Darwin", "--only", "start.empty")
        self.assertEqual(filtered.returncode, 0, filtered.stderr)

        rejected, _ = self.run_gate()
        self.assertEqual(rejected.returncode, 1)
        self.assertIn("[FAIL] storyboard", rejected.stdout)
        self.assertIn("filtered run (--only start.empty)", rejected.stdout)
        self.assertIn("docs/design_tokens.toml", rejected.stdout)
        self.assertIn("without `--only`", rejected.stdout)

        full = self.run_receipt("write", "--host-os", "Darwin")
        self.assertEqual(full.returncode, 0, full.stderr)

        passed, _ = self.run_gate()
        self.assertEqual(passed.returncode, 0, passed.stdout + passed.stderr)
        self.assertIn("[pass] storyboard", passed.stdout)

    def test_theme_change_rejects_filtered_receipt(self):
        self.write_file("lib/minga/theme/astro_dark.ex", "defmodule Minga.Theme.AstroDark do\n  def bg, do: 0\nend\n")
        self.commit("theme change")

        filtered = self.run_receipt("write", "--host-os", "Darwin", "--only", "edit.plain")
        self.assertEqual(filtered.returncode, 0, filtered.stderr)

        rejected, _ = self.run_gate()
        self.assertEqual(rejected.returncode, 1)
        self.assertIn("[FAIL] storyboard", rejected.stdout)
        self.assertIn("lib/minga/theme/astro_dark.ex", rejected.stdout)
        self.assertIn("without `--only`", rejected.stdout)

    def test_content_view_triggers_macos_storyboard_and_requires_full_suite(self):
        self.write_file("macos/Sources/ContentView.swift", "struct ContentView { let overlay = true }\n")
        self.commit("content view overlay change")

        plan, _ = self.run_gate("--plan")
        self.assertEqual(plan.returncode, 0, plan.stdout + plan.stderr)
        self.assertIn("[run]  storyboard", plan.stdout)

        filtered = self.run_receipt("write", "--host-os", "Darwin", "--only", "chrome.picker")
        self.assertEqual(filtered.returncode, 0, filtered.stderr)

        rejected, _ = self.run_gate()
        self.assertEqual(rejected.returncode, 1)
        self.assertIn("[FAIL] storyboard", rejected.stdout)
        self.assertIn("macos/Sources/ContentView.swift", rejected.stdout)

        full = self.run_receipt("write", "--host-os", "Darwin")
        self.assertEqual(full.returncode, 0, full.stderr)

        passed, _ = self.run_gate()
        self.assertEqual(passed.returncode, 0, passed.stdout + passed.stderr)
        self.assertIn("[pass] storyboard", passed.stdout)

    def test_check_storyboard_skip_build_never_issues_a_pre_pr_receipt(self):
        # Stub mix and storyboard design tools inside the fixture repo so the real scripts/check_storyboard runs end to end.
        mix_stub = self.bin_dir / "mix"
        mix_stub.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        mix_stub.chmod(0o755)
        for tool in ("selection.py", "check.py", "renders.py", "audit.py"):
            self.write_file(f"design/tools/storyboard/{tool}", "import sys\nraise SystemExit(0)\n")
        (self.repo / "_build" / "storyboard").mkdir(parents=True, exist_ok=True)
        self.commit("add storyboard stubs for skip-build test")

        self.write_file("macos/Sources/Views/ExampleView.swift", "struct ExampleView { let skipBuild = 1 }\n")
        self.commit("edit view before skip-build")

        skip_run = subprocess.run(
            ["bash", str(self.repo / "scripts/check_storyboard"), "--only", "chrome.example", "--skip-build"],
            cwd=self.repo,
            env=self.env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(skip_run.returncode, 0, skip_run.stdout + skip_run.stderr)
        self.assertIn("rerun scripts/check_storyboard without --skip-build", skip_run.stdout)
        self.assertFalse((self.repo / "_build/storyboard/receipt.json").exists())

        gate_after_skip, _ = self.run_gate()
        self.assertEqual(gate_after_skip.returncode, 1)
        self.assertIn("[FAIL] storyboard", gate_after_skip.stdout)
        self.assertIn("Missing Storyboard receipt", gate_after_skip.stdout)

        full_build_run = subprocess.run(
            ["bash", str(self.repo / "scripts/check_storyboard"), "--only", "chrome.example"],
            cwd=self.repo,
            env=self.env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(full_build_run.returncode, 0, full_build_run.stdout + full_build_run.stderr)
        self.assertTrue((self.repo / "_build/storyboard/receipt.json").exists())

        gate_after_build, _ = self.run_gate()
        self.assertEqual(gate_after_build.returncode, 0, gate_after_build.stdout + gate_after_build.stderr)
        self.assertIn("[pass] storyboard", gate_after_build.stdout)

    def test_plan_mode_prints_applicable_checks_without_running_them(self):
        self.write_file("lib/example.ex", "defmodule Example do\n  def ok, do: :plan\nend\n")
        self.write_file("macos/Sources/Views/ExampleView.swift", "struct ExampleView { let p = 1 }\n")
        self.commit("elixir and macos view change")

        result, calls = self.run_gate("--plan")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, [])
        self.assertIn("[run]  spec-code", result.stdout)
        self.assertIn("[run]  elixir.lint", result.stdout)
        self.assertIn("[skip] rust.fmt", result.stdout)
        self.assertIn("[run]  storyboard", result.stdout)


if __name__ == "__main__":
    unittest.main()
