"""Exercises the CI workflow's path classification and required gate.

Each test commits a change on top of this checkout's HEAD, builds the two-parent merge commit a pull request run checks out, and runs the step's script there, so the decisions come from the real workflow and the real crate manifests.
"""

import itertools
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

    def test_site_copy_and_worktree_tools_do_not_build_the_editor(self):
        for path, selected in (
            ("site/index.html", "site_copy"),
            ("scripts/create_worktree", "worktrees"),
            ("docs/agents/validation.md", "guides"),
            ("docs/agents/protocol-models.md", "guides"),
            (".github/scripts/cut_release.py", "github_helpers"),
        ):
            with self.subTest(path=path):
                decisions = self.classify(path)
                for job in ("elixir", "elixir_runtime", "neovim", "swift", "rust", "linux_packages", "release_tools"):
                    self.assertEqual(decisions[job], "false", job)
                self.assertEqual(decisions["lint"], "true")
                self.assertEqual(decisions[selected], "true")

    def test_markdown_does_not_add_editor_checks_to_a_model_pr(self):
        decisions = self.classify("docs/agents/protocol-models.md", "specs/scroll/Scroll.tla")
        self.assertEqual(decisions["elixir"], "false")
        self.assertEqual(decisions["tla_models"], "scroll")

    def test_design_and_protocol_inputs_are_not_classified_as_prose(self):
        for path in ("docs/protocol_schema.toml", "docs/design_tokens.toml", "docs/design/scenarios.toml", "docs/agents/elixir-style.md"):
            with self.subTest(path=path):
                self.assertEqual(self.classify(path)["elixir"], "true")

    def test_unit_test_only_pr_does_not_need_runtime_checks(self):
        decisions = self.classify("test/minga/buffer/document_test.exs")
        self.assertEqual(decisions["elixir"], "true")
        self.assertEqual(decisions["elixir_runtime"], "false")
        self.assertEqual(decisions["neovim"], "false")

    def test_neovim_test_only_pr_keeps_neovim_conformance(self):
        decisions = self.classify("test/conformance/motion_test.exs")
        self.assertEqual(decisions["elixir"], "true")
        self.assertEqual(decisions["elixir_runtime"], "false")
        self.assertEqual(decisions["neovim"], "true")

    def test_mixed_pr_keeps_runtime_and_tooling_checks(self):
        decisions = self.classify("scripts/prune_worktrees", "lib/minga.ex")
        for job in ("worktrees", "elixir", "elixir_runtime", "neovim"):
            self.assertEqual(decisions[job], "true", job)

    def test_release_tool_change_needs_its_unit_tests_not_package_fixtures(self):
        for path in ("scripts/release_candidate.py", "test/scripts/release_candidate_test.py"):
            with self.subTest(path=path):
                decisions = self.classify(path)
                self.assertEqual(decisions["release_tools"], "true")
                self.assertEqual(decisions["linux_packages"], "false")
                self.assertEqual(decisions["elixir"], "false")

    def test_xcode_pin_change_runs_swift_correctness_and_release_link(self):
        decisions = self.classify("scripts/release_erts_sources.json")
        self.assertEqual(decisions["swift"], "true")
        self.assertEqual(decisions["swift_release_link"], "true")
        self.assertEqual(decisions["linux_packages"], "true")

    def test_elixir_compile_and_sdk_test_inputs_are_not_classified_as_prose(self):
        configuration = self.classify("docs/CONFIGURATION.md")
        sdk_reference = self.classify("docs/EXTENSION_API.md")
        self.assertEqual(configuration["elixir"], "true")
        self.assertEqual(configuration["elixir_runtime"], "true")
        self.assertEqual(sdk_reference["elixir"], "true")
        self.assertEqual(sdk_reference["elixir_runtime"], "false")

    def test_lint_tool_tests_run_when_their_inputs_change(self):
        for path in ("bin/minga", ".xcodegen-version", "test/fixtures/native_approval_geometry_observer.py"):
            with self.subTest(path=path):
                self.assertEqual(self.classify(path)["lint_tools"], "true")

    def test_storyboard_arguments_are_checked_without_a_macos_runner(self):
        for path in ("design/tools/storyboard/renders.py", "design/tools/storyboard/selection.py"):
            with self.subTest(path=path):
                decisions = self.classify(path)
                self.assertEqual(decisions["lint"], "true")
                self.assertEqual(decisions["lint_tools"], "true")
                self.assertEqual(decisions["swift"], "false")

    def test_launcher_changes_run_launcher_tests_without_building_linux_packages(self):
        for path in ("bin/lib/source-cli.sh", "macos/Resources/bin/minga"):
            with self.subTest(path=path):
                decisions = self.classify(path)
                self.assertEqual(decisions["release_tools"], "true")
                self.assertEqual(decisions["linux_packages"], "false")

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


class CiGateTest(unittest.TestCase):
    def gate(self, event, detection, decisions, results):
        needs = {
            "changes": {"result": detection, "outputs": {"native_detection": detection, **decisions}},
            **results,
        }
        return subprocess.run(
            [sys.executable, "-"],
            input=workflow_step_script("Require every substantive job to succeed"),
            capture_output=True,
            text=True,
            env={
                **os.environ,
                "NEEDS_JSON": json.dumps(needs),
                "GITHUB_EVENT_NAME": event,
                "GITHUB_RUN_ATTEMPT": "2",
            },
        )

    def test_release_scripts_skip_only_when_both_inputs_are_proven_unaffected(self):
        for package, tools, result in itertools.product(
            (None, "false", "true"), (None, "false", "true"), ("success", "skipped", "failure", "cancelled")
        ):
            with self.subTest(package=package, tools=tools, result=result):
                decisions = {key: value for key, value in (("linux_packages", package), ("release_tools", tools)) if value is not None}
                gate = self.gate("pull_request", "success", decisions, {"release-scripts": {"result": result}})
                valid_skip = result == "skipped" and package == tools == "false"
                self.assertEqual(gate.returncode, 0 if result == "success" or valid_skip else 1, gate.stdout)

    def test_only_explicit_deselection_allows_a_skipped_job_after_successful_detection(self):
        for job, flag in (("lint", "lint"), ("conformance", "neovim"),
                          ("dialyzer", "elixir_runtime"), ("test-extensions", "elixir_runtime")):
            for selection, detection, result in itertools.product(
                (None, "true", "false"), ("success", "failure"), ("success", "skipped", "failure", "cancelled")
            ):
                with self.subTest(job=job, selection=selection, detection=detection, result=result):
                    decisions = {} if selection is None else {flag: selection}
                    gate = self.gate("pull_request", detection, decisions, {job: {"result": result}})
                    valid_job = result == "success" or (result == "skipped" and selection == "false")
                    self.assertEqual(gate.returncode, 0 if detection == "success" and valid_job else 1, gate.stdout)

    def test_full_main_run_requires_current_release_script_attestation(self):
        for attempt in ("1", "2"):
            with self.subTest(attempt=attempt):
                gate = self.gate("workflow_dispatch", "success", {"linux_packages": "true", "release_tools": "true"},
                                 {"release-scripts": {"result": "success", "outputs": {"run_attempt": attempt}}})
                self.assertEqual(gate.returncode, 0 if attempt == "2" else 1, gate.stdout)


if __name__ == "__main__":
    unittest.main()
