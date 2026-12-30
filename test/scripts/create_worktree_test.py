"""Exercise worktree creation using local repositories and controlled free-space readings."""
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[2] / "scripts"
GIB = 1024**2  # The creation policy measures KiB.
PRESSURE = 20 * GIB
FLOOR = 2 * GIB
STAMP = 1_700_000_000


class CreateWorktreeTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.main = self.root / "main"
        self.main.mkdir()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.env = {key: value for key, value in os.environ.items()
                    if not key.startswith(("GIT_", "MINGA_WORKTREE_"))
                    and key not in {"CARGO_TARGET_DIR", "PYTHONPATH"}}
        self.env.update(HOME=str(self.root), GIT_CONFIG_NOSYSTEM="1", PATH=f"{self.bin}:{os.environ['PATH']}")
        self.git(self.main, "init", "-b", "main")
        self.git(self.main, "config", "user.name", "Fixture")
        self.git(self.main, "config", "user.email", "fixture@example.org")
        self.file(self.main / ".gitignore", "/rust/target/\n/_build/\n/deps/\n")
        self.file(self.main / "rust/Cargo.lock", "workspace lock\n")
        self.file(self.main / "mix.lock", "mix lock\n")
        self.git(self.main, "add", ".")
        self.git(self.main, "commit", "-m", "base")
        self.origin = self.root / "origin.git"
        self.git(self.main, "clone", "--bare", str(self.main), str(self.origin))
        self.git(self.main, "remote", "add", "origin", str(self.origin))
        self.siblings = self.root / "minga-worktrees"
        self.target = self.siblings / "topic"
        scripts = self.root / "scripts"
        scripts.mkdir()
        for name in ("create_worktree", "clone_worktree_cache.py", "worktree_fs.py",
                     "prune_worktrees", "prune_worktree_outputs.py"):
            shutil.copy2(SCRIPTS / name, scripts)
        self.create = scripts / "create_worktree"
        self.env.update(PYTHONPATH=str(self.root), SPACE_READINGS=str(self.root / "readings"),
                        SPACE_CALLS=str(self.root / "space-calls"), DEST_PARENT=str(self.siblings),
                        GH_CALLS=str(self.root / "gh-calls"))
        self.file(self.root / "sitecustomize.py", """
import os
from pathlib import Path
import sys
from types import SimpleNamespace

if sys.argv[0] == '-c':
    def probe(path):
        if path != os.environ['DEST_PARENT']:
            raise OSError('probed the wrong filesystem')
        calls = Path(os.environ['SPACE_CALLS'])
        count = len(calls.read_text().splitlines()) if calls.exists() else 0
        with calls.open('a') as log:
            print(path, file=log)
        readings = Path(os.environ['SPACE_READINGS']).read_text().splitlines()
        value = readings[min(count, len(readings) - 1)]
        if value == 'error':
            raise OSError('fixture statvfs failure')
        return SimpleNamespace(f_bavail=int(value), f_frsize=1024)
    os.statvfs = probe
""")
        self.command("gh", """#!/bin/sh
printf '%s\\n' "$*" >> "$GH_CALLS"
case "$1 $2" in
  'auth status') exit 0 ;;
  'pr list')
    if [ "$3" = '--head' ]; then
      [ "$4" != merged ] || printf 'MERGED\t%s\t12\t2020-01-01T00:00:00Z\\n' "$MERGED_HEAD"
    else
      printf 'merged\tMERGED\t%s\t12\t2020-01-01T00:00:00Z\\n' "$MERGED_HEAD"
    fi ;;
  *) exit 1 ;;
esac
""")

    def command(self, name, content):
        script = self.bin / name
        script.write_text(content)
        script.chmod(0o755)

    def git(self, cwd, *args):
        return subprocess.run(["git", *args], cwd=cwd, env=self.env, check=True,
                              capture_output=True, text=True, timeout=10).stdout.strip()

    def file(self, path, text):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        os.utime(path, (STAMP, STAMP))
        return path

    def spaces(self, *readings):
        Path(self.env["SPACE_READINGS"]).write_text("".join(f"{reading}\n" for reading in readings))
        Path(self.env["SPACE_CALLS"]).unlink(missing_ok=True)

    def run_create(self, *args, cwd=None, succeeds=True):
        result = subprocess.run([self.create, *(args or ("topic",))], cwd=cwd or self.main, env=self.env,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=15)
        self.assertEqual(result.returncode == 0, succeeds, result.stdout)
        return result.stdout

    def enabled_seed(self):
        self.spaces(PRESSURE)
        return self.file(self.main / "rust/target/object", "source artifact")

    def merged_tree(self):
        tree = self.siblings / "merged"
        self.git(self.main, "worktree", "add", "-b", "merged", str(tree))
        self.env["MERGED_HEAD"] = self.git(tree, "rev-parse", "HEAD")
        artifact = self.file(tree / "rust/target/object", "old artifact")
        os.utime(artifact.parent, (STAMP, STAMP))
        return tree

    def assert_unregistered(self):
        self.assertFalse(self.target.exists())
        self.assertNotIn(str(self.target), self.git(self.main, "worktree", "list", "--porcelain"))
        self.assertEqual(self.git(self.main, "branch", "--list", "topic"), "")

    def test_pressure_previews_without_retiring_an_eligible_merged_tree(self):
        merged = self.merged_tree()
        self.file(self.main / "rust/target/object", "seed")
        self.spaces(FLOOR)
        report = self.run_create()
        self.assertIn(f"{FLOOR} KiB available", report)
        self.assertIn("would remove 'merged/rust/target'", report)
        self.assertIn("scripts/prune_worktrees --artifacts --yes", report)
        self.assertEqual((merged / "rust/target/object").read_text(), "old artifact")
        self.assertFalse(Path(self.env["GH_CALLS"]).exists())
        self.assertTrue((self.target / "rust/Cargo.lock").is_file())
        self.assertFalse((self.target / "rust/target").exists())

    def test_creating_a_worktree_does_not_remove_an_idle_checkout(self):
        merged = self.merged_tree()
        gitdir = Path(self.git(merged, "rev-parse", "--absolute-git-dir"))
        for root in (merged, gitdir):
            for path in [*root.rglob("*"), root]:
                os.utime(path, (STAMP, STAMP))
        self.spaces(PRESSURE)
        self.run_create()
        self.assertEqual((merged / "rust/target/object").read_text(), "old artifact")
        self.assertFalse(Path(self.env["GH_CALLS"]).exists())
        self.assertTrue((self.target / "rust/Cargo.lock").is_file())

    def test_claim_locks_each_new_checkout_during_creation_and_skips_automatic_retirement(self):
        merged = self.merged_tree()
        self.git(self.main, "branch", "local-topic")
        self.git(self.main, "push", "origin", "HEAD:refs/heads/remote-topic")
        observed_lock = self.root / "lock-at-checkout"
        self.env["LOCK_AT_CHECKOUT"] = str(observed_lock)
        hook = self.main / ".git/hooks/post-checkout"
        hook.write_text('#!/bin/sh\ncat "$(git rev-parse --absolute-git-dir)/locked" > "$LOCK_AT_CHECKOUT"\n')
        hook.chmod(0o755)
        nonce = "a0123456789abcdef0123456789abcde"
        reason = f"minga-managed:{nonce}"

        for branch in ("topic", "local-topic", "remote-topic"):
            with self.subTest(branch=branch):
                observed_lock.unlink(missing_ok=True)
                self.spaces(PRESSURE)
                base = ("main",) if branch == "topic" else ()
                self.run_create("--claim", nonce, branch, *base)
                self.assertEqual(observed_lock.read_text().strip(), reason)
                self.assertIn(f"locked {reason}", self.git(self.main, "worktree", "list", "--porcelain"))
                self.assertEqual(self.git(self.siblings / branch, "branch", "--show-current"), branch)
        self.assertEqual((merged / "rust/target/object").read_text(), "old artifact")
        self.assertFalse(Path(self.env["GH_CALLS"]).exists())

    def test_claim_refuses_existing_matching_checkout_without_locking_it(self):
        self.git(self.main, "worktree", "add", "-b", "topic", str(self.target))
        self.assertIn("Cannot claim an existing worktree path",
                      self.run_create("--claim", "0" * 32, "topic", succeeds=False))
        self.assertNotIn("\nlocked", self.git(self.main, "worktree", "list", "--porcelain"))
        self.assertFalse(Path(self.env["SPACE_CALLS"]).exists())

    def test_claim_requires_a_lowercase_hex_nonce_before_checkout(self):
        for nonce in ("", "ab" * 15, "A" * 32, "g" * 32, "0" * 33):
            with self.subTest(nonce=nonce):
                self.assertIn("32 lowercase hexadecimal digits",
                              self.run_create("--claim", nonce, "topic", succeeds=False))
                self.assert_unregistered()

    def test_option_looking_base_ref_does_not_create_a_branch_or_checkout(self):
        for options in ((), ("--claim", "0" * 32)):
            with self.subTest(options=options):
                self.spaces(PRESSURE)
                self.run_create(*options, "topic", "--force", succeeds=False)
                self.assert_unregistered()

    def test_refuses_before_branch_registration_on_unreadable_or_insufficient_space(self):
        for initial, message in (("error", "Cannot measure"), ("unknown", "Cannot measure"),
                                 (FLOOR - 1, "refusing to create")):
            with self.subTest(initial=initial):
                self.spaces(initial)
                self.assertIn(message, self.run_create(succeeds=False))
                self.assertFalse(Path(self.env["GH_CALLS"]).exists())
                self.assert_unregistered()

    def test_unreadable_probe_does_not_trust_ambiguous_df_output(self):
        merged = self.merged_tree()
        self.command("df", """#!/bin/sh
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\\n'
printf 'numeric name 100000000 0 90000000 1%% 10000000 9000000 1000000 90%% mount\\n'
""")
        self.spaces("error")
        self.assertIn("Cannot measure", self.run_create(succeeds=False))
        self.assertFalse(Path(self.env["GH_CALLS"]).exists())
        self.assertTrue(merged.is_dir())
        self.assert_unregistered()

    def test_rechecks_checkout_floor_before_adding_worktree(self):
        self.spaces(PRESSURE, FLOOR - 1)
        self.assertIn("refusing to create", self.run_create(succeeds=False))
        self.assert_unregistered()

    def test_drop_after_checkout_keeps_cold_worktree(self):
        self.enabled_seed()
        self.spaces(PRESSURE, PRESSURE, FLOOR - 1)
        report = self.run_create()
        self.assertLess(report.index("Creating worktree:"), report.index("Low disk space:"))
        self.assertIn("Worktree ready:", report)
        self.assertFalse((self.target / "rust/target").exists())

    def test_existing_worktree_does_not_need_space_probe(self):
        self.git(self.main, "worktree", "add", "-b", "topic", str(self.target))
        self.spaces("error")
        self.assertIn("Worktree already exists", self.run_create())
        self.assertFalse(Path(self.env["SPACE_CALLS"]).exists())

    def test_configured_thresholds_apply(self):
        self.spaces(3 * GIB)
        self.env.update(MINGA_WORKTREE_MIN_FREE_GIB="3", MINGA_WORKTREE_PRESSURE_GIB="4")
        self.assertIn(f"needs {4 * GIB} KiB", self.run_create())
        self.assertTrue(self.target.is_dir())

    def test_tracked_seed_destination_is_not_replaced(self):
        source = self.enabled_seed()
        self.git(self.main, "add", "-f", "rust/target/object")
        self.git(self.main, "commit", "-m", "tracked seed destination")
        self.git(self.main, "push", "origin", "main")
        source.write_text("different source artifact")
        self.run_create()
        self.assertEqual((self.target / "rust/target/object").read_text(), "source artifact")
        self.assertFalse(list(self.target.rglob(".minga-seed-*")))

    def test_seed_does_not_follow_a_tracked_parent_symlink(self):
        self.spaces(PRESSURE)
        outside = self.root / "outside"
        outside.mkdir()
        (self.main / "_build").symlink_to(outside)
        self.git(self.main, "add", "-f", "_build")
        self.git(self.main, "commit", "-m", "tracked build symlink")
        self.git(self.main, "push", "origin", "main")
        self.file(outside / "keep", "leave alone")
        (self.main / "_build").unlink()
        self.file(self.main / "_build/dev/object", "local build")
        self.run_create()
        self.assertTrue((self.target / "_build").is_symlink())
        self.assertEqual(sorted(outside.iterdir()), [outside / "keep"])
        self.assertEqual((outside / "keep").read_text(), "leave alone")

    def test_seed_does_not_follow_a_source_parent_symlink(self):
        self.spaces(PRESSURE)
        outside = self.root / "outside"
        private = self.file(outside / "dev/object", "not from the source checkout")
        (self.main / "_build").symlink_to(outside)
        report = self.run_create()
        self.assertIn("Skipping cache seed _build/dev", report)
        self.assertFalse((self.target / "_build/dev").exists())
        self.assertEqual(private.read_text(), "not from the source checkout")

    @unittest.skipUnless(sys.platform in ("darwin", "linux"), "native clone publication is Darwin/Linux only")
    def test_partial_failure_and_racing_destination_leave_no_stage(self):
        source = self.enabled_seed()
        outside = self.root / "outside"
        keep = self.file(outside / "keep", "preserve outside")
        self.env["SEED_OUTSIDE"] = str(outside)
        hook = self.file(self.root / "seed_fixture.py", """
import os
from pathlib import Path
import runpy
import sys

sys.argv = sys.argv[1:]
sys.path.insert(0, str(Path(sys.argv[0]).parent))
helper = runpy.run_path(sys.argv[0])
native_cloner = helper['cloner_and_publisher']

def endpoints():
    _, publish = native_cloner()

    def clone(source, dest, excluded):
        with os.fdopen(os.open('partial', os.O_WRONLY | os.O_CREAT, 0o600, dir_fd=dest), 'w') as output:
            output.write('partial clone')
        action = os.environ['SEED_ACTION']
        if action == 'fail':
            os.fchmod(dest, 0o500)
            raise OSError('fixture clone failure')
        parent = Path(sys.argv[2]) / 'rust'
        if action == 'race':
            (parent / 'target').mkdir()  # Protect even an empty directory.
        else:
            parent.rename(parent.with_name('displaced-rust'))
            parent.symlink_to(os.environ['SEED_OUTSIDE'])
    return clone, publish

helper['seed'].__globals__['cloner_and_publisher'] = endpoints
helper['main']()
""")
        python = shlex.quote(sys.executable)
        self.command("python3", f"""#!/bin/sh
case "$1" in
  */clone_worktree_cache.py) exec {python} {shlex.quote(str(hook))} "$@" ;;
  *) exec {python} "$@" ;;
esac
""")
        self.command("rsync", """#!/bin/sh
printf 'unexpected full copy\\n'
exit 91
""")
        for action in ("fail", "race", "swap-parent"):
            with self.subTest(action=action):
                self.env["SEED_ACTION"] = action
                report = self.run_create()
                self.assertIn("Skipping cache seed rust/target", report)
                self.assertNotIn("unexpected full copy", report)
                target = self.target / "rust/target"
                if action == "race":
                    self.assertEqual(list(target.iterdir()), [])
                else:
                    self.assertFalse(target.exists())
                self.assertEqual(list(outside.iterdir()), [keep])
                self.assertFalse(list(self.target.rglob(".minga-seed-*")))
                self.assertEqual(source.read_text(), "source artifact")
                self.git(self.main, "worktree", "remove", "--force", str(self.target))
                self.git(self.main, "branch", "-D", "topic")

    @unittest.skipUnless(sys.platform == "darwin", "native APFS clonefile fixture")
    def test_native_darwin_clone_has_independent_files_timestamps_and_symlinks(self):
        self.enabled_seed()
        self.file(self.main / "_build/dev/dialyzer_incremental/cache", "primary PLT")
        caller = self.siblings / "caller"
        self.git(self.main, "worktree", "add", "-b", "caller", str(caller))
        caller_source = self.file(caller / "rust/target/object", "source artifact")
        caller_source.with_name("link").symlink_to("object")
        self.file(caller / "_build/dev/dialyzer_incremental/cache", "feature PLT")
        self.file(caller / "_build/dev/.dialyzer_incremental.lock", "stale lock")
        report = self.run_create(cwd=caller)
        clone = self.target / "rust/target/object"
        self.assertIn("Cloned rust/target/", report)
        self.assertEqual(clone.stat().st_mtime_ns, caller_source.stat().st_mtime_ns)
        self.assertNotEqual(clone.stat().st_ino, caller_source.stat().st_ino)
        self.assertEqual(clone.with_name("link").readlink(), Path("object"))
        clone.write_text("changed in new checkout")
        self.assertEqual(caller_source.read_text(), "source artifact")
        self.assertEqual((self.target / "_build/dev/dialyzer_incremental/cache").read_text(), "primary PLT")
        self.assertFalse((self.target / "_build/dev/.dialyzer_incremental.lock").exists())


if __name__ == "__main__":
    unittest.main()
