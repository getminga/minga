"""Exercises the CI workflow's path classification and required gate.

Each test commits a change on top of this checkout's HEAD, builds the two-parent merge commit a pull request run checks out, and runs the step's script there, so the decisions come from the real workflow and the real crate manifests.
"""

import json
import os
import subprocess
import sys
import tempfile
import textwrap
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
WORKFLOW = os.path.join(ROOT, ".github", "workflows", "ci.yml")
GIT_ENV = {
    "GIT_AUTHOR_NAME": "CI classify test",
    "GIT_AUTHOR_EMAIL": "ci-classify@example.invalid",
    "GIT_COMMITTER_NAME": "CI classify test",
    "GIT_COMMITTER_EMAIL": "ci-classify@example.invalid",
}


def workflow_step_script(name):
    with open(WORKFLOW) as handle:
        lines = handle.read().splitlines()
    start = lines.index(f"      - name: {name}")
    opening = next(index for index in range(start, len(lines)) if lines[index].strip() == "python3 - <<'PY'")
    closing = next(index for index in range(opening + 1, len(lines)) if lines[index].strip() == "PY")
    return textwrap.dedent("\n".join(lines[opening + 1 : closing])) + "\n"


class ClassifyChangedPathsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.script = workflow_step_script("Classify changed paths")
        cls.scratch = tempfile.TemporaryDirectory()
        cls.worktree = os.path.join(cls.scratch.name, "checkout")
        cls.git_root("worktree", "add", "--quiet", "--detach", cls.worktree, "HEAD")
        cls.base = cls.git(cls.worktree, "rev-parse", "HEAD")

    @classmethod
    def tearDownClass(cls):
        cls.git_root("worktree", "remove", "--force", cls.worktree)
        cls.scratch.cleanup()

    @staticmethod
    def git(cwd, *args):
        return subprocess.run(
            ["git", *args], cwd=cwd, check=True, capture_output=True, text=True, env={**os.environ, **GIT_ENV}
        ).stdout.strip()

    @classmethod
    def git_root(cls, *args):
        return cls.git(ROOT, *args)

    def classify(self, *paths):
        self.git(self.worktree, "checkout", "--quiet", "--detach", self.base)
        for path in paths:
            destination = os.path.join(self.worktree, path)
            os.makedirs(os.path.dirname(destination), exist_ok=True)
            with open(destination, "a") as handle:
                handle.write("\n// ci classify test\n" if path.endswith(".rs") else "\n# ci classify test\n")
        self.git(self.worktree, "add", "--", *paths)
        self.git(self.worktree, "commit", "--quiet", "--no-verify", "--no-gpg-sign", "-m", "pull request change")
        head = self.git(self.worktree, "rev-parse", "HEAD")
        tree = self.git(self.worktree, "rev-parse", "HEAD^{tree}")
        merge = self.git(self.worktree, "commit-tree", tree, "-p", self.base, "-p", head, "-m", "merge")
        self.git(self.worktree, "checkout", "--quiet", "--detach", merge)

        output = os.path.join(self.scratch.name, "github_output")
        open(output, "w").close()
        subprocess.run(
            [sys.executable, "-"],
            input=self.script,
            cwd=self.worktree,
            check=True,
            capture_output=True,
            text=True,
            env={**os.environ, "EVENT_NAME": "pull_request", "GITHUB_OUTPUT": output},
        )
        with open(output) as handle:
            return dict(line.split("=", 1) for line in handle.read().splitlines() if "=" in line)

    def assert_runs_macos_checks(self, decisions):
        self.assertEqual(decisions["rust_only"], "false")
        self.assertEqual(decisions["swift"], "true")

    def test_a_change_to_a_crate_the_macos_core_links_directly_runs_the_macos_checks(self):
        self.assert_runs_macos_checks(self.classify("rust/minga-wire/src/lib.rs"))

    def test_a_change_to_another_linked_crate_runs_the_macos_checks(self):
        self.assert_runs_macos_checks(self.classify("rust/minga-frontend-core/Cargo.toml"))

    def test_a_workspace_lock_change_runs_the_macos_checks(self):
        self.assert_runs_macos_checks(self.classify("rust/Cargo.lock"))

    def assert_stays_rust_only(self, decisions):
        self.assertEqual(decisions["rust_only"], "true")
        self.assertEqual(decisions["swift"], "false")

    def test_a_crate_the_macos_core_does_not_link_stays_rust_only(self):
        self.assert_stays_rust_only(self.classify("rust/minga-mcp/Cargo.toml"))

    def test_a_crate_the_linked_crates_use_only_in_their_tests_stays_rust_only(self):
        self.assert_stays_rust_only(self.classify("rust/reference/Cargo.toml"))

    def test_macos_core_archive_cache_changes_only_when_a_link_input_changes(self):
        unlinked = self.classify("rust/minga-mcp/Cargo.toml")["macos_core_sources"]
        test_only = self.classify("rust/reference/Cargo.toml")["macos_core_sources"]
        self.assertEqual(test_only, unlinked)
        linked = self.classify("rust/minga-model/Cargo.toml")["macos_core_sources"]
        self.assertNotEqual(linked, unlinked)

    def test_ordinary_swift_file_skips_release_link(self):
        decisions = self.classify("macos/Sources/Views/Shared/ThemeColors.swift")
        self.assertEqual(decisions["swift"], "true")
        self.assertEqual(decisions["swift_release_link"], "false")

    def test_swift_file_with_if_debug_runs_release_link(self):
        decisions = self.classify("macos/Sources/MingaApp.swift")
        self.assertEqual(decisions["swift"], "true")
        self.assertEqual(decisions["swift_release_link"], "true")

    def test_macos_project_yml_runs_release_link(self):
        decisions = self.classify("macos/project.yml")
        self.assertEqual(decisions["swift"], "true")
        self.assertEqual(decisions["swift_release_link"], "true")

    def test_shared_swift_build_setup_runs_both_native_checks(self):
        decisions = self.classify(".github/actions/setup-macos-swift/action.yml")
        self.assert_runs_macos_checks(decisions)
        self.assertEqual(decisions["recovery"], "true")
        self.assertEqual(decisions["swift_release_link"], "true")
        self.assertEqual(decisions["elixir"], "false")

    def test_conformance_build_reuse_changes_run_swift(self):
        decisions = self.classify("scripts/ci_conformance_beam.py")
        self.assertEqual(decisions["swift"], "true")

    def test_elixir_suite_workflow_does_not_trigger_swift(self):
        decisions = self.classify(".github/workflows/elixir-suite.yml")
        self.assertEqual(decisions["swift"], "false")

    def test_packaging_change_does_not_add_release_link_to_swift_checks(self):
        decisions = self.classify("macos/Sources/Views/Shared/ThemeColors.swift", "scripts/build-package-repos")
        self.assertEqual(decisions["swift"], "true")
        self.assertEqual(decisions["swift_release_link"], "false")

    def test_dialyzer_mix_task_skips_swift(self):
        decisions = self.classify("mix/tasks/dialyzer.incremental.ex")
        self.assertEqual(decisions["swift"], "false")

    def test_shared_native_replay_fixtures_run_both_native_suites(self):
        for path in ("test/fixtures/picker_query_echo.tsv", "test/fixtures/output_drawer_viewport.tsv"):
            with self.subTest(path=path):
                decisions = self.classify(path)
                self.assertEqual(decisions["swift"], "true")
                self.assertEqual(decisions["rust"], "true")

    def test_protocol_generator_runs_swift(self):
        decisions = self.classify("mix/protocol_generator.ex")
        self.assertEqual(decisions["swift"], "true")

    def test_conformance_gen_task_runs_swift(self):
        decisions = self.classify("lib/mix/tasks/conformance.gen.ex")
        self.assertEqual(decisions["swift"], "true")

    def test_macos_only_pr_skips_elixir_and_keeps_swift(self):
        decisions = self.classify(
            "macos/Sources/MingaApp.swift",
            "macos/project.yml",
        )
        self.assertEqual(decisions["elixir"], "false")
        self.assertEqual(decisions["swift"], "true")
        self.assertEqual(decisions["rust_only"], "false")

    def test_release_workflow_only_pr_skips_elixir_and_swift(self):
        decisions = self.classify(".github/workflows/release.yml")
        self.assertEqual(decisions["elixir"], "false")
        self.assertEqual(decisions["swift"], "false")
        self.assertEqual(decisions["rust_only"], "false")
        self.assertEqual(decisions["linux_packages"], "true")

    def test_linux_package_contract_changes_run_package_checks(self):
        for path in (
            "mix.exs",
            "rel/env.sh.eex",
            "mix/tasks/native_build_headless.ex",
            "mix/compilers/minga_rust_mcp.ex",
            "priv/tree_sitter/api.h",
            "lib/minga/help/reference.ex",
            "lib/minga/help/reference/builder.ex",
            "scripts/check-release-contents",
            "scripts/build-linux-packages",
            "test/scripts/release_contents_test.py",
            "test/scripts/build_linux_packages_test.py",
            "packaging/linux/dev.mingacode.Minga.desktop",
            "rust/minga-mcp/Cargo.toml",
        ):
            with self.subTest(path=path):
                self.assertEqual(self.classify(path)["linux_packages"], "true")

    def test_mixed_macos_and_elixir_pr_runs_both(self):
        decisions = self.classify("macos/Sources/MingaApp.swift", "lib/minga.ex")
        self.assertEqual(decisions["elixir"], "true")
        self.assertEqual(decisions["swift"], "true")

    def test_elixir_and_ci_workflow_changes_run_elixir(self):
        for path in ("lib/minga.ex", "mix.exs", ".github/workflows/ci.yml"):
            with self.subTest(path=path):
                self.assertEqual(self.classify(path)["elixir"], "true")

    def test_script_tests_only_pr_skips_elixir_and_swift(self):
        decisions = self.classify("test/scripts/ci_classify_test.py")
        self.assertEqual(decisions["elixir"], "false")
        self.assertEqual(decisions["swift"], "false")

    def test_renderer_unit_tests_only_run_elixir(self):
        decisions = self.classify(
            "test/minga_editor/renderer/ack_lease_test.exs",
            "test/minga_editor/renderer/server_test.exs",
        )
        self.assertEqual(decisions["elixir"], "true")
        self.assertEqual(decisions["swift"], "false")
        self.assertEqual(decisions["recovery"], "false")
        self.assertEqual(decisions["linux_packages"], "false")

    def test_renderer_source_and_unit_test_run_native_recovery(self):
        decisions = self.classify("lib/minga_editor/renderer.ex", "test/minga_editor/renderer/server_test.exs")
        self.assertEqual(decisions["elixir"], "true")
        self.assertEqual(decisions["swift"], "true")
        self.assertEqual(decisions["recovery"], "true")

    def test_recovery_decision_test_runs_native_recovery(self):
        decisions = self.classify("test/minga_editor/renderer/recovery_decision_test.exs")
        self.assertEqual(decisions["swift"], "true")
        self.assertEqual(decisions["recovery"], "true")

    def test_paths_read_by_elixir_tests_keep_elixir_enabled(self):
        for path in (
            "macos/Resources/bin/minga",
            "macos/AGENTS.md",
            "scripts/release_erts_sources.json",
            "scripts/build-release-erts.py",
            "scripts/check_conformance_recovery",
            "scripts/test_macos_unit",
            "scripts/xcode_build_settings.py",
            "test/scripts/stamp_rolling_app_test.exs",
            "test/scripts/stamp_rolling_app_test.py",
            "test/scripts/lsp_process_cleanup_test.py",
        ):
            with self.subTest(path=path):
                self.assertEqual(self.classify(path)["elixir"], "true")


class ReleaseScriptsGateTest(unittest.TestCase):
    def test_only_unaffected_pull_requests_may_skip_release_scripts(self):
        script = workflow_step_script("Require every substantive job to succeed")
        for event, detection, package_checks, result, attestation, passes in (
            ("pull_request", "success", "false", "skipped", None, True),
            ("pull_request", "success", "true", "success", None, True),
            ("pull_request", "success", "true", "skipped", None, False),
            ("pull_request", "success", "true", "failure", None, False),
            ("pull_request", "success", None, "skipped", None, False),
            ("pull_request", "failure", "false", "skipped", None, False),
            ("workflow_dispatch", "success", "true", "success", "2", True),
            ("workflow_dispatch", "success", "true", "success", "1", False),
        ):
            with self.subTest(event=event, detection=detection, selection=package_checks, result=result, attestation=attestation):
                needs = {
                    "changes": {"result": detection, "outputs": {"native_detection": detection}},
                    "release-scripts": {"result": result, "outputs": {"run_attempt": attestation}},
                }
                if package_checks is not None:
                    needs["changes"]["outputs"]["linux_packages"] = package_checks
                gate = subprocess.run(
                    [sys.executable, "-"],
                    input=script,
                    capture_output=True,
                    text=True,
                    env={
                        **os.environ,
                        "NEEDS_JSON": json.dumps(needs),
                        "GITHUB_EVENT_NAME": event,
                        "GITHUB_RUN_ATTEMPT": "2",
                    },
                )
                self.assertEqual(gate.returncode, 0 if passes else 1, gate.stderr or gate.stdout)
                if not passes:
                    self.assertIn('"release-scripts"', gate.stdout)


if __name__ == "__main__":
    unittest.main()
