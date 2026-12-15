"""Exercise the public script against disposable repositories, with no network."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


PRUNE = Path(__file__).resolve().parents[2] / "scripts/prune_worktrees"


class PruneWorktreesTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.main = self.root / "minga"
        self.main.mkdir()
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        self.env.update(HOME=str(self.root), GIT_CONFIG_NOSYSTEM="1",
                        PATH=f"{self.root}:{os.environ['PATH']}")
        self.gh = self.root / "gh"
        self.gh.write_text("""#!/bin/sh
case "$1 $2" in
  "auth status") exit 0 ;;
  "pr list")
    if [ "$3" = "--head" ]; then
      printf '%s' "$PRS" | awk -v b="$4" 'BEGIN { FS = OFS = "\t" } $1 == b { print $2,$3,$4,$5 }'
    elif [ "$4" = "open" ]; then
      printf '%s' "$PRS" | awk 'BEGIN { FS = "\t" } $2 == "OPEN"'
    else
      printf '%s' "$PRS"
    fi ;;
  *) exit 1 ;;
esac
""")
        self.gh.chmod(0o755)
        self.git(self.main, "init", "-b", "main")
        self.git(self.main, "config", "user.name", "Test")
        self.git(self.main, "config", "user.email", "test@example.org")
        (self.main / ".gitignore").write_text(
            "/deps/\n/rust/target/\n/_build/\nmacos/DerivedData/\n.env\n.expert/\n")
        (self.main / "source").write_text("original\n")
        self.git(self.main, "add", ".")
        self.git(self.main, "commit", "-m", "initial")
        self.git(self.main, "update-ref", "refs/remotes/origin/main", "HEAD")
        self.base = self.root / "minga-worktrees"
        self.tree = self.add_tree("example")

    def git(self, cwd, *args):
        return subprocess.check_output(["git", *args], cwd=cwd, env=self.env,
                                       stderr=subprocess.PIPE, text=True).strip()

    def add_tree(self, name):
        path = self.base / name
        self.git(self.main, "worktree", "add", "-q", "-b", name, str(path))
        return path

    def prune(self, *args, cwd=None, success=True):
        result = subprocess.run([PRUNE, *args], cwd=cwd or self.main, env=self.env, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.assertEqual(result.returncode == 0, success, result.stdout)
        return result.stdout

    def output(self, tree, rel="rust/target"):
        folder = tree / rel
        folder.mkdir(parents=True, exist_ok=True)
        (folder / "object").write_text("build")
        return folder

    def test_offline_cleanup_keeps_edits_and_only_deletes_old_build_outputs(self):
        self.gh.write_text("#!/bin/sh\nexit 1\n")
        dirty = self.tree / "source"
        dirty.write_text("not committed")
        (self.tree / "notes").touch()
        outputs = [self.output(self.tree, d) for d in
                   ("rust/target", "_build/dev", "macos/DerivedData/Build", ".expert/build")]
        for folder in outputs:
            for path in (folder, folder / "object"):
                os.utime(path, (1, 1))
        packages = self.output(self.tree, "macos/DerivedData/SourcePackages")
        fresh = self.output(self.tree, "_build/test")
        os.utime(fresh, (1, 1))  # Child is newer than its parent.
        preview = self.prune("--artifacts")
        self.assertIn("rust/target", preview)
        self.assertTrue(all(d.exists() for d in outputs))
        self.prune("--artifacts", "--yes")
        self.assertFalse(any(d.exists() for d in outputs))
        self.assertEqual(dirty.read_text(), "not committed")
        for path in (packages, fresh, self.tree / "notes"):
            self.assertTrue(path.exists())
        self.prune("--artifacts", "--yes")

    def test_protected_trees_and_unregistered_container(self):
        locked = self.add_tree("locked")
        detached = self.add_tree("detached")
        self.git(self.main, "worktree", "lock", str(locked))
        self.git(detached, "switch", "--detach")
        container = self.base / "dispatch.test"
        for tree in (self.main, locked, detached, self.tree, container):
            self.output(tree)
        nested = self.add_tree("dispatch.test/nested")
        target = self.output(nested)
        report = self.prune("--artifacts", "0", "--yes", cwd=self.tree)
        self.assertIn("dispatch.test", report)
        self.assertFalse(target.exists())
        for tree in (self.main, locked, detached, self.tree, container):
            self.assertTrue((tree / "rust/target").exists())

    def test_preserves_links_tracked_unignored_and_nested_repositories(self):
        outside = self.output(self.main)
        (self.tree / "rust").symlink_to(outside.parent)
        tracked = self.output(self.tree, "_build/test")
        self.git(self.tree, "add", "-f", "_build/test/object")
        nested = self.output(self.tree, "_build/dev")
        (nested / ".git").touch()
        source = self.output(self.tree, "zig/zig-out")
        self.prune("--artifacts", "0", "--yes")
        for folder in (outside, tracked, nested, source):
            self.assertTrue((folder / "object").exists())

    def test_output_beneath_a_nested_checkout_belongs_to_that_checkout(self):
        expert = self.tree / ".expert"
        self.git(self.main, "worktree", "add", "-q", "-b", "nested", str(expert))
        self.git(self.main, "worktree", "lock", str(expert))
        locked = self.output(expert, "build")
        rust = self.tree / "rust"
        self.git(self.main, "init", str(rust))
        tracked = self.output(rust, "target")
        self.git(rust, "add", "target/object")
        for flags in ((), ("--yes",)):
            report = self.prune("--artifacts", "0", *flags)
            self.assertIn("0 output directories", report)
            for directory in (locked, tracked):
                self.assertTrue((directory / "object").exists())

    def test_no_pr_kept_by_default_and_new_tree_protected_by_age(self):
        self.prune("--yes", "--quiet")
        self.prune("--integrated", "--yes")
        self.assertTrue(self.tree.exists())
        self.prune("--integrated", "0", "--yes")
        self.assertFalse(self.tree.exists())
        self.assertTrue(self.git(self.main, "rev-parse", "refs/heads/example"))

    def test_squash_with_divergent_head_is_integrated_but_local_commits_survive(self):
        (self.tree / "source").write_text("feature\n")
        self.git(self.tree, "commit", "-am", "feature")
        head = self.git(self.tree, "rev-parse", "HEAD")
        self.git(self.main, "merge", "--squash", "example")
        self.git(self.main, "commit", "-m", "squashed")
        self.git(self.main, "update-ref", "refs/remotes/origin/main", "HEAD")
        self.env["PRS"] = "example\tMERGED\tdeadbeef\t7\t2025-01-01T00:00:00Z\n"
        self.assertIn("integrated", self.prune("--integrated", "0"))
        self.assertTrue(self.tree.exists())
        self.prune("--integrated", "0", "--yes")
        self.assertFalse(self.tree.exists())
        self.assertEqual(self.git(self.main, "rev-parse", "example"), head)

    def test_unlanded_edit_ignored_file_dirty_and_open_pr_block_removal(self):
        (self.tree / "source").write_text("local only")
        self.git(self.tree, "commit", "-am", "unpublished")
        dirty = self.add_tree("dirty")
        (dirty / "notes").touch()
        private = self.add_tree("private")
        (private / ".env").touch()
        active = self.add_tree("active")
        self.env["PRS"] = "active\tOPEN\tdeadbeef\t1\t\n"
        self.prune("--integrated", "0", "--yes")
        for tree in (self.tree, dirty, private, active):
            self.assertTrue(tree.exists())

    def test_only_identical_seed_dependencies_can_be_discarded(self):
        self.output(self.main, "deps/pkg")
        self.output(self.tree, "deps/pkg")
        modified = self.add_tree("modified")
        (self.output(modified, "deps/pkg") / "object").write_text("edited")
        self.output(self.tree)
        self.assertIn("protected ignored file", self.prune("--integrated", "0", "--yes"))
        self.assertFalse(self.tree.exists())
        self.assertTrue(modified.exists())

    def test_integrated_preserves_hidden_edits_and_in_progress_operations(self):
        self.git(self.tree, "update-index", "--assume-unchanged", "source")
        (self.tree / "source").write_text("local")
        busy = self.add_tree("busy")
        gitdir = Path(self.git(busy, "rev-parse", "--absolute-git-dir"))
        (gitdir / "CHERRY_PICK_HEAD").write_text(self.git(busy, "rev-parse", "HEAD") + "\n")
        self.prune("--integrated", "0", "--yes")
        self.assertTrue(busy.exists())
        self.assertEqual((self.tree / "source").read_text(), "local")

    def test_integration_requires_gh_and_conflicts_fail_closed(self):
        self.gh.write_text("#!/bin/sh\nexit 1\n")
        self.prune("--integrated", "0", "--yes", success=False)
        self.assertTrue(self.tree.exists())
        self.gh.write_text("#!/bin/sh\nexit 0\n")
        for tree in (self.tree, self.main):
            (tree / "source").write_text(tree.name)
            self.git(tree, "commit", "-am", tree.name)
        self.git(self.main, "update-ref", "refs/remotes/origin/main", "HEAD")
        self.prune("--integrated", "0", "--yes")
        self.assertTrue(self.tree.exists())

    def test_auto_prune_still_removes_matching_clean_merged_head_only(self):
        head = self.git(self.tree, "rev-parse", "HEAD")
        dirty = self.add_tree("dirty")
        (dirty / "source").write_text("uncommitted")
        self.env["PRS"] = "".join(f"{b}\tMERGED\t{head}\t7\t2025-01-01T00:00:00Z\n"
                                  for b in ("example", "dirty"))
        self.prune("--yes", "--quiet")
        self.assertFalse(self.tree.exists())
        self.assertTrue(dirty.exists())

    def test_invalid_or_combined_modes_fail_before_mutation(self):
        for flags in (("--artifacts", "-1"), ("--integrated", "x"),
                      ("--artifacts", "--integrated"), ("--artifacts", "--stale-days")):
            self.prune(*flags, "--yes", success=False)
        self.assertTrue(self.tree.exists())


if __name__ == "__main__":
    unittest.main()
