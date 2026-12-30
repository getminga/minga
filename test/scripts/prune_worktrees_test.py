"""Exercise the public script against disposable repositories, with no network."""
import os
from pathlib import Path
import runpy
import select
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock


PRUNE = Path(__file__).resolve().parents[2] / "scripts/prune_worktrees"
LEAN = "rust/proofs/aeneas/lean"
MATHLIB = f"{LEAN}/.lake/packages/mathlib"


def load_output_helper():
    with mock.patch.object(sys, "path", [str(PRUNE.parent), *sys.path]):
        return runpy.run_path(str(PRUNE.with_name("prune_worktree_outputs.py")))


class PruneWorktreesTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.main = self.root / "minga"
        self.main.mkdir()
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        self.env.update(HOME=str(self.root), GIT_CONFIG_NOSYSTEM="1", GH_REPO="",
                        GIT_AUTHOR_NAME="Test", GIT_AUTHOR_EMAIL="test@example.org",
                        GIT_COMMITTER_NAME="Test", GIT_COMMITTER_EMAIL="test@example.org",
                        PATH=f"{self.root}:{os.environ['PATH']}")
        self.gh = self.root / "gh"
        self.gh.write_text("""#!/bin/sh
case "$1 $2" in
  "auth status") exit 0 ;;
  "pr list")
    shift 2
    repo=$GH_REPO
    if [ "$1" = "--repo" ]; then
      repo=$2
      shift 2
    fi
    if [ "$repo" != "github.com/getminga/minga" ] && [ "$GH_REPO" ]; then exit 0; fi
    if [ "$1" = "--head" ]; then
      printf '%s' "$PRS" | awk -v b="$2" 'BEGIN { FS = OFS = "\t" } $1 == b { print $2,$3,$4,$5 }'
    elif [ "$2" = "open" ]; then
      printf '%s' "$PRS" | awk -v limit="$4" 'BEGIN { FS = "\t" } $2 == "OPEN" { print; if (++n == limit) exit }'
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
            "/deps/\n/rust/target/\n/_build/\nmacos/DerivedData/\n.env\n.expert/\n"
            "/rust/proofs/fuzz/target/\n.lake/\n")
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

    def mathlib(self, tree, ignore="/.lake/build/\n"):
        package = tree / MATHLIB
        package.mkdir(parents=True)
        self.git(package, "init")
        (package / ".gitignore").write_text(ignore)
        (package / "Mathlib.lean").write_text("tracked library source")
        self.git(package, "add", ".gitignore", "Mathlib.lean")
        self.git(package, "commit", "-m", "initial library")
        return package

    def age(self, directory):
        for path in [*directory.rglob("*"), directory]:
            os.utime(path, (1, 1), follow_symlinks=False)

    def test_artifact_preview_leaves_invoking_checkout_eligible_for_retirement(self):
        scripts = self.main / "scripts"
        scripts.mkdir()
        for name in (PRUNE.name, "prune_worktree_outputs.py", "worktree_fs.py"):
            shutil.copy2(PRUNE.with_name(name), scripts)
        with (self.main / ".gitignore").open("a") as ignored:
            ignored.write("__pycache__/\n")
        self.git(self.main, "add", "scripts", ".gitignore")
        self.git(self.main, "commit", "-m", "install public cleanup scripts")
        self.git(self.main, "update-ref", "refs/remotes/origin/main", "HEAD")
        tree = self.add_tree("preview")
        env = {key: value for key, value in self.env.items() if not key.startswith("PYTHON")}
        preview = subprocess.check_output([tree / "scripts" / PRUNE.name, "--artifacts"],
                                          cwd=tree, env=env, text=True, timeout=10)
        self.assertIn("Dry run:", preview)
        self.assertEqual(self.git(tree, "status", "--porcelain", "--ignored", "--untracked-files=all"), "")

        retired = subprocess.check_output([scripts / PRUNE.name, "--integrated", "0", "--yes"],
                                          cwd=self.main, env=env, text=True, timeout=10)
        self.assertIn("removed preview:", retired)
        self.assertFalse(tree.exists())

    def test_offline_cleanup_of_fuzz_lean_and_exact_mathlib_build(self):
        self.gh.unlink()
        package = self.mathlib(self.tree)
        scratch = package / "local research notes"
        scratch.write_text("not build output")
        other_package = self.output(self.tree, f"{LEAN}/.lake/packages/other/.lake/build")
        outputs = [self.output(self.tree, rel) for rel in (
            "rust/proofs/fuzz/target", f"{LEAN}/.lake/build", f"{MATHLIB}/.lake/build")]
        for path in [*outputs, other_package]:
            self.age(path)
        preview = self.prune("--artifacts")
        for path in outputs:
            self.assertIn(f"would remove {str(path.relative_to(self.base))!r}", preview)
            self.assertTrue(path.is_dir())
        self.assertIn("does not prove a checkout is idle", preview)
        report = self.prune("--artifacts", "--yes")
        self.assertIn("Removed 3 output directories", report)
        self.assertRegex(report, r"Volume at .*: [\d.]+ GiB available before, [\d.]+ GiB after")
        for path in outputs:
            self.assertFalse(path.exists())
        self.assertEqual((package / "Mathlib.lean").read_text(), "tracked library source")
        self.assertEqual(scratch.read_text(), "not build output")
        self.assertEqual(self.git(package, "show", "HEAD:Mathlib.lean"), "tracked library source")
        self.assertTrue((other_package / "object").exists())
        self.assertTrue(self.tree.is_dir())

    def test_mathlib_requires_exact_git_owner_and_its_own_ignore_rules(self):
        output = self.output(self.tree, f"{MATHLIB}/.lake/build")  # Owned only by the outer Git worktree.
        unignored = self.mathlib(self.add_tree("unignored"), ignore="")
        self.output(unignored, ".lake/build")
        # Check the exact package owner, not a different checkout rooted at its .lake.
        other = self.add_tree("wrong-owner")
        package = other / MATHLIB
        lake = package / ".lake"
        lake.mkdir(parents=True)
        self.git(lake, "init")
        (lake / ".gitignore").write_text("/build/\n")
        self.git(lake, "add", ".gitignore")
        self.git(lake, "commit", "-m", "wrong ignore owner")
        wrong_owner = self.output(lake, "build")
        for path in (output, unignored / ".lake/build", wrong_owner):
            self.age(path)
        report = self.prune("--artifacts", "--yes")
        self.assertIn("Removed 0 output directories", report)
        for path in (output, unignored / ".lake/build", wrong_owner):
            self.assertTrue((path / "object").exists())

    def test_mathlib_protects_tracked_overlap_in_both_git_contexts(self):
        for context in ("package", "outer"):
            for form in ("index", "head"):
                with self.subTest(context=context, form=form):
                    tree = self.add_tree(f"{context}-{form}")
                    rel = f"{MATHLIB}/.lake/build/object"
                    # Add the outer overlap before putting the dependency repository in place.
                    output = self.output(tree, f"{MATHLIB}/.lake/build") if context == "outer" else None
                    package = None if output else self.mathlib(tree)
                    output = output or self.output(package, ".lake/build")
                    owner, name = (tree, rel) if context == "outer" else (package, ".lake/build/object")
                    self.git(owner, "add", "-f", name)
                    if form == "head":
                        self.git(owner, "commit", "-m", "track build artifact")
                        self.git(owner, "rm", "--cached", name)
                    if context == "outer":
                        # The outer index can retain a tracked path from before Mathlib was cloned.
                        displaced = self.root / "before-package"
                        (tree / MATHLIB).rename(displaced)
                        package = self.mathlib(tree)
                        (displaced / ".lake").rename(package / ".lake")
                        displaced.rmdir()
                    self.age(output)
        self.assertIn("Removed 0 output directories", self.prune("--artifacts", "--yes"))
        for context in ("package", "outer"):
            for form in ("index", "head"):
                self.assertTrue((self.base / f"{context}-{form}" / rel).is_file())

    def test_artifact_cleanup_keeps_case_aliases_tracked_in_head_and_index(self):
        fuzz = "rust/proofs/fuzz/target"
        alias = self.output(self.tree, "Rust/proofs/fuzz/TARGET")
        name = str((alias / "object").relative_to(self.tree))
        self.git(self.tree, "add", "-f", name)
        self.git(self.tree, "commit", "-m", "track fuzz artifact using mixed case")
        self.git(self.tree, "rm", name)
        fuzz_output = self.output(self.tree, fuzz)

        outer = self.add_tree("outer-alias")
        alias = outer / f"{LEAN}/.lake/packages/Mathlib"
        alias.parent.mkdir(parents=True)
        alias.write_text("tracked ancestor")
        name = str(alias.relative_to(outer))
        self.git(outer, "add", "-f", name)
        self.git(outer, "commit", "-m", "track an alias of the package root")
        self.git(outer, "rm", name)
        outer_output = self.output(self.mathlib(outer), ".lake/build")

        package = self.mathlib(self.add_tree("inner-alias"), ignore="/.lake/\n/.LAKE/\n")
        alias = self.output(package, ".LAKE/BUILD")
        self.git(package, "add", "-f", str((alias / "object").relative_to(package)))
        inner_output = self.output(package, ".lake/build")

        xcode = self.add_tree("xcode")
        xcode_output = self.output(xcode, "macos/DerivedData/Build")
        self.git(xcode, "add", "-f", "macos/DerivedData/Build/object")

        for path in (fuzz_output, outer_output, inner_output, xcode_output):
            self.age(path)
        self.assertIn("Removed 0 output directories", self.prune("--artifacts", "--yes"))
        for path in (fuzz_output, outer_output, inner_output, xcode_output):
            self.assertTrue((path / "object").is_file())

    def test_mathlib_keeps_a_tracked_ancestor_replaced_by_a_directory(self):
        package = self.mathlib(self.tree, ignore="/.lake/\n")
        (package / ".lake").write_text("tracked configuration")
        self.git(package, "add", "-f", ".lake")
        self.git(package, "commit", "-m", "track file where Lake would put its output")
        self.git(package, "rm", ".lake")
        target = self.output(package, ".lake/build")
        self.age(target)
        self.assertIn("Removed 0 output directories", self.prune("--artifacts", "--yes"))
        self.assertTrue((target / "object").is_file())

    def test_mathlib_skips_fresh_descendants_nested_git_and_linked_components(self):
        fresh = self.output(self.mathlib(self.tree), ".lake/build")
        os.utime(fresh, (1, 1))
        nested = self.output(self.mathlib(self.add_tree("nested-git")), ".lake/build")
        repo = nested / "local-history"
        self.git(nested, "clone", "--bare", str(self.main), str(repo))
        self.age(nested)
        mixed_case = self.output(self.mathlib(self.add_tree("mixed-case")), ".lake/build")
        self.git(mixed_case, "init", "scratch")
        scratch_git = mixed_case / "scratch/.git"
        scratch_git.rename(scratch_git.with_name("holding"))
        scratch_git.with_name("holding").rename(scratch_git.with_name(".Git"))
        self.age(mixed_case)
        link = self.add_tree("linked")
        package = self.mathlib(link)
        outside = self.output(self.root, "outside/build")
        self.age(outside)
        (package / ".lake").symlink_to(outside.parent)

        self.assertIn("Removed 0 output directories", self.prune("--artifacts", "--yes"))
        self.assertTrue((fresh / "object").is_file())
        self.assertTrue((repo / "HEAD").is_file())
        self.assertTrue((mixed_case / "scratch/.Git/HEAD").is_file())
        self.assertTrue((outside / "object").is_file())

    def test_mathlib_kept_when_worktree_locks_during_recheck(self):
        package = self.mathlib(self.tree)
        target = self.output(package, ".lake/build")
        self.age(target)
        seen = self.root / "seen"
        commit = self.git(package, "rev-parse", "HEAD")
        wrapper = self.root / "git"
        wrapper.write_text(f"""#!/bin/sh
if [ "$1" = -C ] && [ "$2" = {shlex.quote(str(package))} ] && [ "$3" = check-ignore ]; then
    if [ -f {shlex.quote(str(seen))} ] && [ ! -s {shlex.quote(str(seen))} ]; then
        echo 'paused' > {shlex.quote(str(seen))}
        echo 'second inspection'
        IFS= read -r release || exit 2
    elif [ ! -e {shlex.quote(str(seen))} ]; then
        touch {shlex.quote(str(seen))}
    fi
fi
exec {shlex.quote(shutil.which("git"))} "$@"
""")
        wrapper.chmod(0o755)
        with subprocess.Popen([PRUNE, "--artifacts", "--yes"], cwd=self.main, env=self.env,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              text=True) as prune:
            try:
                self.assertTrue(select.select([prune.stdout], [], [], 5)[0], "no second inspection")
                self.assertEqual(prune.stdout.readline(), "second inspection\n")
                self.git(self.main, "worktree", "lock", str(self.tree))
                report, _ = prune.communicate("continue\n", timeout=5)
            finally:
                if prune.poll() is None:
                    prune.kill()
            self.assertEqual(prune.returncode, 0, report)
        self.assertIn("changed during scan", report)
        self.assertTrue((target / "object").exists())
        self.assertEqual(self.git(package, "rev-parse", "HEAD"), commit)

    def test_index_entry_added_during_artifact_walk_keeps_the_build(self):
        package = self.mathlib(self.tree)
        target = self.output(package, ".lake/build")
        self.age(target)
        self.env.update(PYTHONPATH=str(self.root), ARTIFACT_PATH=str(target))
        (self.root / "sitecustomize.py").write_text("""
import os
from pathlib import Path
import sys

if sys.argv[0].endswith('prune_worktree_outputs.py'):
    original = os.scandir
    target = Path(os.environ['ARTIFACT_PATH']).stat()
    paused = False

    def scandir(path):
        global paused
        if not paused and isinstance(path, int) and os.path.samestat(os.fstat(path), target):
            paused = True
            print('final walk', flush=True)
            input()
        return original(path)
    os.scandir = scandir
""")
        with subprocess.Popen([PRUNE, "--artifacts", "--yes"], cwd=self.main, env=self.env,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              text=True) as prune:
            try:
                self.assertTrue(select.select([prune.stdout], [], [], 5)[0], "no final walk")
                self.assertEqual(prune.stdout.readline(), "final walk\n")
                self.git(package, "add", "-f", ".lake/build/object")
                report, _ = prune.communicate("continue\n", timeout=5)
            finally:
                if prune.poll() is None:
                    prune.kill()
            self.assertEqual(prune.returncode, 0, report)
        self.assertIn("changed during scan", report)
        self.assertEqual((target / "object").read_text(), "build")

    def test_removal_cannot_follow_parent_swap_after_final_checks(self):
        target = self.output(self.tree)
        self.age(target)
        outside = self.output(self.root, "outside/target")
        protected = outside / "object"
        protected.write_text("outside the checkout")
        self.env.update(PYTHONPATH=str(self.root), ARTIFACT_PATH=str(target), OUTSIDE=str(outside))
        (self.root / "sitecustomize.py").write_text("""
import os
from pathlib import Path
import sys

if sys.argv[0].endswith('prune_worktree_outputs.py'):
    original = os.scandir
    target = Path(os.environ['ARTIFACT_PATH'])
    outside = Path(os.environ['OUTSIDE'])
    info = target.stat()
    scans = 0

    def scandir(path):
        global scans
        if isinstance(path, int) and os.path.samestat(os.fstat(path), info):
            scans += 1
            if scans == 2:
                target.parent.rename(target.parent.with_name('moved'))
                target.parent.symlink_to(outside.parent)
        return original(path)
    os.scandir = scandir
""")
        self.prune("--artifacts", "--yes")
        self.assertTrue(target.parent.is_symlink())
        self.assertEqual(protected.read_text(), "outside the checkout")

    def test_removal_keeps_root_replaced_after_opening_candidate(self):
        target = self.output(self.tree)
        self.age(target)
        self.env.update(PYTHONPATH=str(self.root), ARTIFACT_PATH=str(target))
        (self.root / "sitecustomize.py").write_text("""
import os
from pathlib import Path
import sys

if sys.argv[0].endswith('prune_worktree_outputs.py'):
    original = os.scandir
    target = Path(os.environ['ARTIFACT_PATH'])
    info = target.stat()
    scans = 0

    def scandir(path):
        global scans
        if isinstance(path, int) and os.path.samestat(os.fstat(path), info):
            scans += 1
            if scans == 2:
                target.rename(target.with_name('original-target'))
                target.mkdir()
                (target / 'keep').write_text('replacement')
        return original(path)
    os.scandir = scandir
""")
        report = self.prune("--artifacts", "--yes", success=False)
        self.assertIn("Artifact entry changed before removal", report)
        self.assertEqual((target / "keep").read_text(), "replacement")
        self.assertEqual((target.with_name("original-target") / "object").read_text(), "build")

    def test_manifest_rejects_unapproved_entries_at_deletion_handoff(self):
        self.env.update(PYTHONPATH=str(self.root))
        (self.root / "sitecustomize.py").write_text("""
import os
from pathlib import Path
import sys

if sys.argv[0].endswith('prune_worktree_outputs.py'):
    original_scan, original_unlink = os.scandir, os.unlink
    target = Path(os.environ['ARTIFACT_PATH'])
    info = target.stat()
    action = os.environ['CHANGE_ARTIFACT']
    scans = 0

    def scandir(path):
        global scans
        if isinstance(path, int) and os.path.samestat(os.fstat(path), info):
            scans += 1
            if scans == 2:
                if action == 'add':
                    (target / 'new').write_text('unapproved')
                if action == 'replace':
                    (target / 'child').rename(target.with_name('original-child'))
                    target.with_name('unapproved-checkout').rename(target / 'child')
                if action == 'modify':
                    (target / 'object').write_text('modified after approval')
                if action == 'missing':
                    (target / 'object').rename(target.with_name('moved-object'))
        return original_scan(path)

    def unlink(path, *args, dir_fd=None, **kwargs):
        result = original_unlink(path, *args, dir_fd=dir_fd, **kwargs)
        if action == 'partial' and dir_fd is not None and os.path.samestat(os.fstat(dir_fd), info):
            (target / 'new').write_text('unapproved')
        return result

    os.scandir = scandir
    os.unlink = unlink
""")
        for action in ("add", "replace", "modify", "missing", "partial"):
            with self.subTest(action=action):
                tree = self.add_tree(action)
                target = self.output(tree)
                if action == "replace":
                    self.output(target, "child")
                    self.git(target.parent, "clone", "--bare", str(self.main), "unapproved-checkout")
                self.age(target)
                self.env.update(ARTIFACT_PATH=str(target), CHANGE_ARTIFACT=action)
                report = self.prune("--artifacts", "--yes", success=False)
                self.assertNotIn(f"removed {str(target.relative_to(self.base))!r}", report)
                if action == "partial":
                    self.assertIn("Partial cleanup (approved entries removed: 1)", report)
                    self.assertFalse((target / "object").exists())
                    self.assertEqual((target / "new").read_text(), "unapproved")
                elif action == "missing":
                    self.assertIn("Artifact entries went missing", report)
                    self.assertEqual(target.with_name("moved-object").read_text(), "build")
                else:
                    self.assertIn("Artifact entry changed before removal", report)
                    if action == "modify":
                        self.assertEqual((target / "object").read_text(), "modified after approval")
                    else:
                        self.assertEqual((target / "object").read_text(), "build")
                        if action == "add":
                            self.assertEqual((target / "new").read_text(), "unapproved")
                        else:
                            self.assertTrue((target / "child/HEAD").is_file())
                            self.assertEqual((target.with_name("original-child") / "object").read_text(), "build")
                self.git(self.main, "worktree", "lock", str(tree))

    def test_removal_detects_a_late_same_device_mount_and_missing_mount_id(self):
        target = self.output(self.tree, "rust/target/child")
        self.age(target.parent)
        self.env.update(PYTHONPATH=str(self.root), MOUNT_PATH=str(target))
        (self.root / "sitecustomize.py").write_text("""
import os
from pathlib import Path
import sys

if sys.argv[0].endswith('prune_worktree_outputs.py'):
    sys.platform = 'linux'
    original = Path.read_bytes
    mounted = Path(os.environ['MOUNT_PATH'])
    root = mounted.parent.stat()
    mounted = mounted.stat()
    original_scan = os.scandir
    scans = 0

    def scandir(path):
        global scans
        if isinstance(path, int) and os.path.samestat(os.fstat(path), root):
            scans += 1
        return original_scan(path)
    os.scandir = scandir

    def read_bytes(path):
        if path == Path('/proc/self/mountinfo'):
            return b''  # Nothing mounted when the path-based scan runs.
        if path.parent == Path('/proc/self/fdinfo'):
            if scans == 2 and os.path.samestat(os.fstat(int(path.name)), mounted):
                return b'mnt_id:\\t98\\n' if os.environ['MOUNT_STATE'] == 'bound' else b'pos:\\t0\\n'
            return b'mnt_id:\\t97\\n'
        return original(path)
    Path.read_bytes = read_bytes
""")
        for mode, message in (("bound", "different mount"), ("unavailable", "Cannot verify artifact mount identity")):
            with self.subTest(mode=mode):
                self.env["MOUNT_STATE"] = mode
                report = self.prune("--artifacts", "--yes", success=False)
                self.assertIn(message, report)
                self.assertEqual((target / "object").read_text(), "build")

    def test_mathlib_bind_mount_protects_only_its_approved_output(self):
        helper = load_output_helper()
        # These checks invoke Git in-process, so use each real fixture repository's own config.
        target = self.output(self.mathlib(self.tree), ".lake/build")
        mounted = target / "bind mount"
        mounted.mkdir()
        lean = self.output(self.tree, f"{LEAN}/.lake/build")
        cutoff = time.time_ns()
        for mount in (self.tree / MATHLIB, target, mounted):
            with self.subTest(mount=mount):
                path = os.fsencode(mount).replace(b" ", rb"\040")
                mountinfo = b"42 19 8:1 /source " + path + b" rw - ext4 /dev/sda1 rw\n"
                with mock.patch.object(Path, "read_bytes", return_value=mountinfo), mock.patch.object(sys, "platform", "linux"):
                    self.assertIsNone(helper["output_state"](self.tree, f"{MATHLIB}/.lake/build", cutoff))
                    self.assertEqual(helper["output_state"](self.tree, f"{LEAN}/.lake/build", cutoff)[0],
                                     lean.stat().st_ino)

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

    def test_nested_bare_repository_does_not_block_unrelated_build_output(self):
        repo = self.output(self.tree) / "local history"
        self.git(self.main, "clone", "--bare", str(self.main), str(repo))
        head = self.git(repo, "rev-parse", "HEAD")
        ordinary = self.output(self.tree, "_build/dev")
        clean = self.add_tree("clean")
        self.prune("--artifacts", "0", "--yes")
        self.assertFalse(ordinary.exists())
        self.assertEqual(self.git(repo, "rev-parse", "HEAD"), head)
        self.prune("--integrated", "0", "--yes")
        self.assertFalse(clean.exists())
        self.assertEqual(self.git(repo, "rev-parse", "HEAD"), head)

    def test_same_device_mounts_protect_only_overlapping_build_output(self):
        helper = load_output_helper()
        target = self.output(self.tree)
        mounted = target / "bind mount"
        mounted.mkdir()
        sibling = self.output(self.tree, "_build/dev")
        cutoff = time.time_ns()
        for mount in (self.tree, target.parent, target, mounted):
            with self.subTest(mount=mount):
                path = os.fsencode(mount).replace(b" ", rb"\040")
                mountinfo = b"42 19 8:1 /source " + path + b" rw - ext4 /dev/sda1 rw\n"
                with mock.patch.object(Path, "read_bytes", return_value=mountinfo), mock.patch.object(sys, "platform", "linux"):
                    self.assertIsNone(helper["output_state"](self.tree, "rust/target", cutoff))
                    other_state = helper["output_state"](self.tree, "_build/dev", cutoff)
                    if mount == self.tree:
                        self.assertIsNone(other_state)
                    else:
                        self.assertEqual(other_state[0], sibling.stat().st_ino)

    def age_checkout(self, tree):
        self.age(tree)
        self.age(Path(self.git(tree, "rev-parse", "--absolute-git-dir")))

    def test_default_retires_old_dirty_checkout_and_preserves_branch_offline(self):
        self.gh.unlink()
        (self.tree / "source").write_text("old tracked edits")
        (self.tree / "notes").write_text("old untracked notes")
        output = self.output(self.tree)
        tip = self.git(self.tree, "rev-parse", "HEAD")
        self.age_checkout(self.tree)
        report = self.prune()
        self.assertIn("would remove worktree", report)
        self.assertTrue(output.exists())
        self.assertIn("Removed 1 idle worktrees", self.prune("--yes"))
        self.assertFalse(self.tree.exists())
        self.assertEqual(self.git(self.main, "rev-parse", "refs/heads/example"), tip)

    def test_default_uses_36_hours_for_deep_files_and_artifacts(self):
        self.gh.unlink()
        old = self.output(self.tree)
        new = self.output(self.tree, "_build/test")
        self.age_checkout(self.tree)
        now = time.time()
        os.utime(old / "object", (now - 37 * 3600, now - 37 * 3600))
        os.utime(new / "object", (now - 35 * 3600, now - 35 * 3600))
        self.prune()
        self.assertTrue(old.exists())
        self.prune("--artifacts", "--yes")
        self.assertTrue(old.exists(), "explicit artifact cleanup keeps its three-day threshold")
        self.prune("--yes")
        self.assertFalse(old.exists())
        self.assertTrue((new / "object").exists())
        self.assertEqual((self.tree / "source").read_text(), "original\n")

    def test_default_keeps_open_and_locked_worktrees_but_retires_detached_tip(self):
        self.gh.unlink()
        locked = self.add_tree("locked")
        detached = self.main.parent / "elsewhere"
        self.git(self.main, "worktree", "add", "--detach", str(detached))
        (detached / "source").write_text("detached commit\n")
        self.git(detached, "commit", "-am", "detached")
        head = self.git(detached, "rev-parse", "HEAD")
        self.git(self.main, "worktree", "lock", str(locked))
        for tree in (locked, detached, self.tree):
            self.age_checkout(tree)
        holder = subprocess.Popen([sys.executable, "-c", "import sys; input()"], cwd=self.tree,
                                  stdin=subprocess.PIPE)
        try:
            self.prune("--yes")
        finally:
            holder.communicate(b"\n", timeout=10)
        self.assertTrue((locked / "source").is_file())
        self.assertTrue((self.tree / "source").is_file())
        self.assertFalse(detached.exists())
        self.assertEqual(self.git(self.main, "rev-parse", f"refs/minga-prune-retained/{head}"), head)

    def test_default_keeps_a_registered_checkout_inside_build_output_even_without_marker(self):
        output = self.output(self.tree)
        nested = output / "nested"
        self.git(self.main, "worktree", "add", "-b", "nested-output", str(nested))
        (nested / ".git").unlink()
        self.age(output)
        self.age_checkout(self.tree)
        self.prune("--yes")
        self.assertEqual((nested / "source").read_text(), "original\n")
        self.assertTrue((output / "object").exists())

    def test_default_keeps_detached_checkout_touched_while_retaining_its_tip(self):
        if "hook.<friendly-name>.event" not in self.git(self.main, "help", "--config"):
            self.skipTest("Git does not support configured hooks")
        self.git(self.tree, "switch", "--detach")
        hook = self.root / "touch-detached"
        hook.write_text(f"#!/bin/sh\n[ \"$1\" != committed ] || echo active > {shlex.quote(str(self.tree / 'new'))}\n")
        hook.chmod(0o755)
        self.git(self.main, "config", "hook.touch-detached.event", "reference-transaction")
        self.git(self.main, "config", "hook.touch-detached.command", str(hook))
        self.age_checkout(self.tree)
        self.prune("--yes")
        self.assertEqual((self.tree / "new").read_text(), "active\n")

    def test_default_keeps_a_paused_revert_in_reftable(self):
        repo = self.root / "reftable"
        repo.mkdir()
        try:
            self.git(repo, "init", "-b", "main", "--ref-format=reftable")
        except subprocess.CalledProcessError:
            self.skipTest("Git does not support reftable")
        (repo / "source").write_text("original\n")
        self.git(repo, "add", "source")
        self.git(repo, "commit", "-m", "initial")
        paused = self.base / "paused"
        self.git(repo, "worktree", "add", "-b", "paused", str(paused))
        self.git(paused, "update-ref", "REVERT_HEAD", "HEAD")
        self.age_checkout(paused)
        self.prune("--yes", cwd=repo)
        self.assertEqual(self.git(paused, "rev-parse", "REVERT_HEAD"), self.git(repo, "rev-parse", "HEAD"))

    def test_default_keeps_separate_git_history_in_dependency_downloads(self):
        package = self.mathlib(self.tree)
        self.age_checkout(self.tree)
        self.prune("--yes")
        self.assertEqual(self.git(package, "show", "HEAD:Mathlib.lean"), "tracked library source")

    def test_default_does_not_prune_worktree_with_escaped_open_path(self):
        odd = self.base / "back\\slash"
        self.git(self.main, "worktree", "add", "-b", "odd", str(odd))
        self.age_checkout(odd)
        holder = subprocess.Popen([sys.executable, "-c", "input()"], cwd=odd, stdin=subprocess.PIPE)
        try:
            self.prune("--yes")
        finally:
            holder.communicate(b"\n", timeout=10)
        self.assertTrue((odd / "source").is_file())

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
        self.env["GH_REPO"] = "other/repo"
        self.env["PRS"] = "active\tOPEN\tdeadbeef\t1\t\n"
        self.prune("--integrated", "0", "--yes")
        for tree in (self.tree, dirty, private, active):
            self.assertTrue(tree.exists())

    def test_open_pr_outside_the_batch_limit_is_also_protected(self):
        self.env["GH_REPO"] = "other/repo"
        self.env["PRS"] = "".join(f"other-{n}\tOPEN\tdeadbeef\t{n}\t\n" for n in range(1, 601))
        self.env["PRS"] += "example\tOPEN\tdeadbeef\t601\t\n"
        clean = self.add_tree("clean")
        self.assertIn("PR #601 is open", self.prune("--integrated", "0", "--yes"))
        self.assertTrue(self.tree.exists())
        self.assertFalse(clean.exists())

    def test_integrated_reports_missing_python_before_scanning(self):
        for program in ("bash", "dirname"):
            (self.root / program).symlink_to(shutil.which(program))
        self.env["PATH"] = str(self.root)
        self.assertIn("requires Python 3", self.prune("--integrated", "0", "--yes", success=False))
        self.assertTrue(self.tree.exists())

    def test_integrated_reports_failed_scan_or_final_recheck(self):
        python = self.root / "python3"
        python.write_text(f"""#!/bin/sh
if [ "$2" = "$FAIL_PHASE" ]; then exit 2; fi
exec {shlex.quote(sys.executable)} "$@"
""")
        python.chmod(0o755)
        for phase, flags in (("integrated", ()), ("recheck", ("--yes",))):
            with self.subTest(phase=phase):
                self.env["FAIL_PHASE"] = phase
                report = self.prune("--integrated", "0", *flags, success=False)
                self.assertIn("failed  example: integration check failed", report)
                self.assertTrue(self.tree.exists())

    def test_unreadable_pr_cache_does_not_hide_open_pr(self):
        awk = self.root / "awk"
        awk.write_text(f"""#!/bin/sh
case "$*" in *'$1 == b'*) exit 2 ;; esac
exec {shlex.quote(shutil.which("awk"))} "$@"
""")
        awk.chmod(0o755)
        self.env["PRS"] = "example\tOPEN\tdeadbeef\t1\t\n"
        self.assertIn("failed  example: gh pr list failed", self.prune("--integrated", "0", "--yes", success=False))
        self.assertTrue(self.tree.exists())

    def test_git_errors_are_not_counted_as_safe_keeps(self):
        folder = self.output(self.tree)
        git = self.root / "git"
        git.write_text(f"""#!/bin/sh
if [ "$1" = "-C" ] && [ "$3" = "$FAIL_GIT" ]; then exit "$FAIL_STATUS"; fi
exec {shlex.quote(shutil.which("git"))} "$@"
""")
        git.chmod(0o755)
        for mode, command, message in (
                ("--artifacts", "check-ignore", "check-ignore"),
                ("--integrated", "symbolic-ref", "could not verify checkout branch"),
                ("--integrated", "rev-parse", "could not verify checkout HEAD")):
            with self.subTest(command=command):
                self.env.update(FAIL_GIT=command, FAIL_STATUS="128")
                self.assertIn(message, self.prune(mode, "0", "--yes", success=False))
                self.assertTrue(folder.exists())
        self.env.update(FAIL_GIT="symbolic-ref", FAIL_STATUS="1")
        self.assertIn("checkout detached during scan", self.prune("--integrated", "0", "--yes"))
        self.assertTrue(folder.exists())

    def test_artifact_extensions_do_not_expand_whole_checkout_allowlist(self):
        for rel in ("rust/proofs/fuzz/target", f"{LEAN}/.lake/build"):
            tree = self.add_tree(rel.replace("/", "-"))
            self.age(self.output(tree, rel))
        report = self.prune("--integrated", "0", "--yes")
        self.assertEqual(report.count("protected ignored file"), 2)
        self.assertFalse(self.tree.exists())  # The unrelated clean checkout still retires.
        for rel in ("rust/proofs/fuzz/target", f"{LEAN}/.lake/build"):
            self.assertTrue((self.base / rel.replace("/", "-") / rel / "object").is_file())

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

    def test_default_keeps_a_recent_checkout_even_when_pr_is_merged(self):
        head = self.git(self.tree, "rev-parse", "HEAD")
        self.env["PRS"] = f"example\tMERGED\t{head}\t7\t2025-01-01T00:00:00Z\n"
        self.prune("--yes", "--quiet")
        self.assertEqual((self.tree / "source").read_text(), "original\n")

    def test_invalid_or_combined_modes_fail_before_mutation(self):
        for flags in (("--artifacts", "-1"), ("--integrated", "x"),
                      ("--artifacts", "--integrated"), ("--artifacts", "--stale-days")):
            self.prune(*flags, "--yes", success=False)
        self.assertTrue(self.tree.exists())


if __name__ == "__main__":
    unittest.main()
