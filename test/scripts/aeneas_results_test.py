"""Recorded Aeneas proof results are reused only when main's CI provably proved the exact same input."""

import importlib.util
import io
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/aeneas_results.py"
SPEC = importlib.util.spec_from_file_location("aeneas_results", SCRIPT)
aeneas = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(aeneas)

REPO = "getminga/minga"
GIT_ENV = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1", GIT_TEMPLATE_DIR="")
WORKFLOW = """jobs:
  changes:
    name: Detect
  # Checks the machine-checked proofs.
  rust-proofs-aeneas:
    name: Rust proofs (Aeneas)
    steps:
      - run: rust/proofs/check aeneas all

  # The gate.
  ci-gate:
    name: CI gate
"""


class FakeGitHub:
    """The runs the API knows about: run id -> (run fields, Aeneas job conclusion)."""

    def __init__(self):
        self.runs = {}
        self.calls = 0
        self.off_main = set()

    def add(self, run_id, sha, conclusion="success", **fields):
        run = {
            "path": ".github/workflows/ci.yml",
            "event": "push",
            "head_branch": "main",
            "head_sha": sha,
            "repository": {"full_name": REPO},
            "head_repository": {"full_name": REPO},
        }
        run.update(fields)
        self.runs[str(run_id)] = (run, conclusion)

    def __call__(self, path):
        self.calls += 1
        if "/compare/" in path:
            sha = path.split("/compare/")[1].split("...")[0]
            return {"status": "diverged" if sha in self.off_main else "ahead"}
        parts = path.split("/")
        run_id = parts[parts.index("runs") + 1]
        if run_id not in self.runs:
            raise subprocess.CalledProcessError(1, ["gh", "api", path])
        run, conclusion = self.runs[run_id]
        if path.endswith("/jobs?per_page=100"):
            return {"jobs": [{"name": "Lint"}, {"name": "Rust proofs (Aeneas)", "conclusion": conclusion}]}
        return run


class AeneasResultsTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name) / "repo"
        self.results = Path(self.tmp.name) / "results"
        for path, text in {
            ".github/workflows/ci.yml": WORKFLOW,
            "scripts/aeneas_results.py": "# runner\n",
            "rust/Cargo.toml": "[workspace]\n",
            "rust/Cargo.lock": "# lock\n",
            "rust/rust-toolchain.toml": "[toolchain]\nchannel = \"1.99.1\"\n",
            "rust/minga-wire/src/lib.rs": "pub fn f() -> u8 { 1 }\n",
            "rust/minga-model/src/lib.rs": "pub fn g() -> u8 { 2 }\n",
            "rust/proofs/check": "#!/bin/sh\n",
            "rust/proofs/aeneas/lean/MingaProofs/Audit.lean": "-- proof\n",
            "lib/minga/editor.ex": "defmodule MingaEditor do end\n",
        }.items():
            self.write(path, text)
        self.git("init", "-q")
        self.main_sha = self.commit()
        self.github = FakeGitHub()
        self.github.add(100, self.main_sha)
        self.fetched = []

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, path, text):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)

    def git(self, *args):
        return subprocess.run(
            ["git", "-c", "user.name=t", "-c", "user.email=t@t", *args],
            cwd=self.root,
            check=True,
            capture_output=True,
            text=True,
            env=GIT_ENV,
        ).stdout.strip()

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", "change")
        return self.git("rev-parse", "HEAD")

    def env(self, sha=None, run_id="100", attempt="1"):
        return {
            "GITHUB_REPOSITORY": REPO,
            "GITHUB_SHA": sha or self.main_sha,
            "GITHUB_RUN_ID": run_id,
            "GITHUB_RUN_ATTEMPT": attempt,
            "GITHUB_SERVER_URL": "https://github.com",
        }

    def record(self, plat="ubuntu-24.04-x86_64", **env):
        return aeneas.record(self.results, self.env(**env), root=self.root, plat=plat)

    def fetch(self, root, sha):
        self.fetched.append(sha)
        return aeneas.fetch_commit(root, sha)

    def select(self, plat="ubuntu-24.04-x86_64"):
        out = io.StringIO()
        verifier = aeneas.Verifier(self.root, REPO, api=self.github, fetch=self.fetch)
        should_run = aeneas.select(str(self.results), self.env(), root=self.root, plat=plat, verifier=verifier, out=out)
        return should_run, out.getvalue()

    def test_main_proven_inputs_are_reused_for_push_schedule_and_workflow_dispatch(self):
        for event in ("push", "schedule", "workflow_dispatch"):
            with self.subTest(event=event):
                self.git("reset", "-q", "--hard", self.main_sha)
                self.github.add(100, self.main_sha, event=event)
                self.record()
                self.write("lib/minga/editor.ex", f"defmodule MingaEditor do # {event}\nend\n")
                self.commit()
                should_run, out = self.select()
                self.assertFalse(should_run)
                self.assertIn("REUSE aeneas", out)
                self.assertIn("https://github.com/getminga/minga/actions/runs/100/attempts/1", out)

    def test_the_run_a_record_names_must_be_mains_successful_ci_run_for_that_commit(self):
        cases = {
            "a pull request run": dict(event="pull_request", head_branch="feature"),
            "another branch": dict(head_branch="feature"),
            "another workflow": dict(path=".github/workflows/release.yml"),
            "another repository": dict(repository={"full_name": "someone/fork"}),
            "a fork's code": dict(head_repository={"full_name": "someone/fork"}),
            "another commit": dict(head_sha="c" * 40),
        }
        for name, fields in cases.items():
            with self.subTest(name):
                self.github.add(100, self.main_sha, **fields)
                self.record()
                should_run, out = self.select()
                self.assertTrue(should_run)
                self.assertIn("run 100", out)
        with self.subTest("a tag named main whose commit is not on main"):
            self.github.add(100, self.main_sha)
            self.github.off_main.add(self.main_sha)
            should_run, out = self.select()
            self.assertTrue(should_run)
            self.assertIn("is not on main", out)
            self.github.off_main.clear()
        with self.subTest("the Aeneas job failed"):
            self.github.add(100, self.main_sha, conclusion="failure")
            self.assertTrue(self.select()[0])
        with self.subTest("the API does not know the run"):
            self.record(run_id="999")
            self.assertTrue(self.select()[0])

    def test_a_forged_fingerprint_for_a_real_main_run_is_not_reused(self):
        self.write("rust/minga-wire/src/lib.rs", "pub fn broken() {}\n")
        broken = self.commit()
        forged = self.record()
        self.assertEqual(forged["sha"], self.main_sha)
        self.assertNotEqual(aeneas.fingerprint(self.root, self.main_sha), aeneas.fingerprint(self.root, broken))
        should_run, out = self.select()
        self.assertTrue(should_run)
        self.assertIn(f"the proof input at {self.main_sha[:12]} does not match", out)

    def test_any_change_to_checked_crates_proofs_or_job_runs_aeneas(self):
        for path, text in [
            ("rust/minga-wire/src/lib.rs", "pub fn f() -> u8 { 2 }\n"),
            ("rust/minga-model/src/lib.rs", "pub fn g() -> u8 { 3 }\n"),
            ("rust/proofs/aeneas/lean/MingaProofs/Audit.lean", "-- changed proof\n"),
            ("rust/Cargo.lock", "# updated lock\n"),
            ("scripts/aeneas_results.py", "# runner 2\n"),
            (".github/workflows/ci.yml", WORKFLOW.replace("check aeneas all", "check aeneas model")),
        ]:
            with self.subTest(path=path):
                self.git("reset", "-q", "--hard", self.main_sha)
                self.record()
                self.write(path, text)
                self.commit()
                should_run, out = self.select()
                self.assertTrue(should_run)
                self.assertIn("a different fingerprint", out)

    def test_other_jobs_and_unrelated_files_do_not_change_the_fingerprint(self):
        before = aeneas.fingerprint(self.root)
        self.write(".github/workflows/ci.yml", WORKFLOW.replace("name: CI gate", "name: Gate").replace("# The gate.", "# Gate."))
        self.write("lib/minga/editor.ex", "defmodule MingaEditor do def x, do: 1 end\n")
        self.commit()
        self.write("rust/proofs/scratch.tmp", "untracked\n")
        self.assertEqual(aeneas.fingerprint(self.root), before)

    def test_a_different_platform_runs_aeneas(self):
        self.record(plat="ubuntu-22.04-x86_64")
        should_run, out = self.select(plat="ubuntu-24.04-x86_64")
        self.assertTrue(should_run)
        self.assertIn("platform ubuntu-22.04-x86_64, not ubuntu-24.04-x86_64", out)

    def test_missing_corrupt_or_malformed_records_run_aeneas(self):
        cases = {
            "missing": None,
            "corrupt": "{not json",
            "not an object": "[]",
            "unknown format": lambda rec: rec.update(format=2),
            "no commit": lambda rec: rec.update(sha="main"),
            "no run": lambda rec: rec.update(run_id="../../x"),
        }
        for name, change in cases.items():
            with self.subTest(name):
                path = self.results / "aeneas.json"
                if change is None:
                    path.unlink(missing_ok=True)
                elif isinstance(change, str):
                    self.results.mkdir(exist_ok=True)
                    path.write_text(change)
                else:
                    rec = self.record()
                    change(rec)
                    path.write_text(json.dumps(rec))
                self.assertTrue(self.select()[0])

    def test_no_results_directory_runs_aeneas(self):
        self.record()
        out = io.StringIO()
        should_run = aeneas.select("", self.env(), root=self.root, plat="ubuntu-24.04-x86_64", verifier=aeneas.Verifier(self.root, REPO, api=self.github), out=out)
        self.assertTrue(should_run)
        self.assertEqual(self.github.calls, 0)

    def test_unrelated_crate_member_or_lock_package_does_not_invalidate_fingerprint(self):
        base_manifest = """[workspace]
members = ["minga-wire", "minga-model", "minga-gtk"]

[workspace.package]
edition = "2024"
"""
        base_lock = """version = 4

[[package]]
name = "minga-wire"
version = "0.0.0"

[[package]]
name = "minga-model"
version = "0.0.0"
dependencies = ["imbl", "minga-wire"]

[[package]]
name = "imbl"
version = "7.0.2"

[[package]]
name = "gtk4"
version = "0.10.0"
"""
        self.write("rust/Cargo.toml", base_manifest)
        self.write("rust/Cargo.lock", base_lock)
        base_sha = self.commit()
        self.github.add(101, base_sha)
        env = self.env(sha=base_sha, run_id="101")
        aeneas.record(self.results, env, root=self.root, plat="ubuntu-24.04-x86_64")

        # Add an unrelated workspace member and an unrelated Cargo.lock dependency.
        self.write("rust/Cargo.toml", base_manifest.replace('"minga-gtk"]', '"minga-gtk", "minga-parser-core"]'))
        self.write("rust/Cargo.lock", base_lock + '\n[[package]]\nname = "tree-sitter"\nversion = "0.25.0"\n')
        self.commit()
        should_run, out = self.select()
        self.assertFalse(should_run, out)

        # Updating a proved dependency or workspace package pin invalidates the fingerprint.
        self.write("rust/Cargo.lock", base_lock.replace('version = "7.0.2"', 'version = "7.0.3"'))
        self.commit()
        should_run, out = self.select()
        self.assertTrue(should_run, out)
        self.assertIn("a different fingerprint", out)

        self.write("rust/Cargo.lock", base_lock)
        self.write("rust/Cargo.toml", base_manifest.replace('edition = "2024"', 'edition = "2027"'))
        self.commit()
        should_run, out = self.select()
        self.assertTrue(should_run, out)
        self.assertIn("a different fingerprint", out)


class RepositoryTest(unittest.TestCase):
    """The real repository's proof inputs and workflow satisfy what the script assumes."""

    def test_real_fingerprint_and_job_block(self):
        self.assertRegex(aeneas.fingerprint(aeneas.ROOT), r"^[0-9a-f]{64}$")
        block = aeneas.job_block((aeneas.ROOT / ".github/workflows/ci.yml").read_text())
        self.assertIn("name: Rust proofs (Aeneas)", block)
        self.assertIn("rust-proofs-aeneas-prep:", block)
        self.assertIn("rust-proofs-aeneas-shard-1:", block)
        self.assertIn("scripts/aeneas_results.py select", block)
        self.assertNotIn("name: Rust proofs (Anneal)", block)

    def test_shard_job_changes_are_included_in_job_block(self):
        workflow = WORKFLOW + "\n  rust-proofs-aeneas-shard-1:\n    steps:\n      - run: echo shard\n"
        self.assertIn("echo shard", aeneas.job_block(workflow))
        self.assertNotEqual(aeneas.job_block(WORKFLOW), aeneas.job_block(workflow))


if __name__ == "__main__":
    unittest.main()
