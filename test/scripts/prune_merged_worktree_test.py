"""Exercise exact worktree retirement with real Git and offline PR responses."""
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest


PRUNE = Path(__file__).resolve().parents[2] / "scripts/prune_worktrees"


class PruneMergedWorktreeTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.main = self.root / "minga"
        self.main.mkdir()
        self.base = self.root / "minga-worktrees"
        self.tree = self.base / "target checkout"
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        self.env.update(HOME=str(self.root), XDG_CONFIG_HOME=str(self.root), GIT_CONFIG_NOSYSTEM="1",
                        GH_HOST="other.example", GH_REPO="other.example/elsewhere/project",
                        PATH=f"{self.root}:{os.environ['PATH']}", TARGET=str(self.tree))
        self.executable("gh", """#!/bin/sh
set -eu
[ "$1 $2" = 'pr view' ] && [ "$3" = '7' ] || exit 1
shift 3
[ "$1 $2" = '--repo github.com/getminga/minga' ] || exit 1
[ "$3 $4" = '--json number,state,baseRefName,headRefOid,mergedAt' ] || exit 1
if [ -n "${GH_PREPARE:-}" ]; then "$GH_PREPARE" >&2; fi
printf '%s' "$PR_RESPONSE"
""")
        self.git(self.main, "init", "-b", "main")
        self.git(self.main, "config", "user.name", "Test")
        self.git(self.main, "config", "user.email", "test@example.org")
        (self.main / ".gitignore").write_text("/rust/target/\n/_build/\n/.env\n/deps/\n")
        (self.main / "source").write_text("original\n")
        self.git(self.main, "add", ".")
        self.git(self.main, "commit", "-qm", "initial")
        self.git(self.main, "worktree", "add", "-qb", "target", self.tree)
        (self.tree / "source").write_text("feature\n")
        self.git(self.tree, "commit", "-qam", "feature")
        self.head = self.git(self.tree, "rev-parse", "HEAD")
        self.build = self.output(self.tree)
        self.response = dict(number=7, state="MERGED", baseRefName="main", headRefOid=self.head,
                             mergedAt="2025-01-01T00:00:00Z")

    def executable(self, name, script):
        path = self.root / name
        path.write_text(script)
        path.chmod(0o755)
        return path

    def before_gh_response(self, script):
        self.env["GH_PREPARE"] = str(self.executable("before-response", "#!/bin/sh\nset -eu\n" + script))

    def after_status(self, script):
        real_git = shlex.quote(shutil.which("git"))
        self.executable("git", f"""#!/bin/sh
set -eu
case " $* " in *' status --porcelain=v1 '*)
  {real_git} "$@"
  {script}
  exit
esac
exec {real_git} "$@"
""")

    def git(self, cwd, *args):
        return subprocess.check_output(["git", *args], cwd=cwd, env=self.env,
                                       stderr=subprocess.PIPE, text=True).strip()

    def invoke(self, *args, cwd=None):
        env = dict(self.env)
        env.setdefault("PR_RESPONSE", json.dumps(self.response))
        return subprocess.run([PRUNE, *args], cwd=cwd or self.main, env=env,
                              capture_output=True, text=True)

    def args(self, path=None, pr="7", head=None):
        return ("--merged-worktree", str(path or self.tree), "--pr", pr,
                "--expected-head", self.head if head is None else head)

    def retire(self, state, *flags, path=None, cwd=None, head=None):
        result = self.invoke(*self.args(path, head=head), *flags, cwd=cwd)
        code = {"would-remove": 0, "removed": 0, "already-absent": 0,
                "kept": 3, "verification-failed": 1}[state]
        self.assertEqual(result.returncode, code, result.stdout + result.stderr)
        self.assertEqual(result.stdout.partition(": ")[0], state, result.stdout + result.stderr)
        return result.stdout

    def output(self, tree, rel="rust/target"):
        folder = tree / rel
        folder.mkdir(parents=True, exist_ok=True)
        (folder / "object").write_text("build\n")
        return folder / "object"

    def pin_registration(self, name):
        marker = self.tree / ".git"
        backlink = Path(self.git(self.tree, "rev-parse", "--absolute-git-dir")) / "gitdir"
        parts = []
        for source in (marker, backlink):
            pin = self.root / f"{name}-{source.name}"
            os.link(source, pin)
            info = pin.stat()
            parts.extend((str(info.st_dev), str(info.st_ino)))
        return ":".join(parts)

    def test_expected_registration_retires_only_the_pinned_checkout(self):
        registration = self.pin_registration("original")
        for index in range(4):
            parts = registration.split(":")
            parts[index] = str(int(parts[index]) + 1)
            with self.subTest(field=index):
                self.assertIn("registration differs",
                              self.retire("kept", "--expected-registration", ":".join(parts), "--yes"))
                self.assertTrue(self.build.is_file())
        flags = ("--expected-registration", registration)
        self.retire("would-remove", *flags)
        self.retire("removed", *flags, "--yes")
        self.env["PR_RESPONSE"] = "unavailable"
        self.retire("already-absent", *flags, "--yes")

    def test_expected_registration_keeps_same_path_branch_and_head_replacement(self):
        original = self.pin_registration("original")
        self.git(self.main, "worktree", "remove", "--", self.tree)
        self.git(self.main, "worktree", "add", "--", self.tree, "target")
        self.output(self.tree)
        self.assertEqual(self.git(self.tree, "rev-parse", "HEAD"), self.head)
        self.assertEqual(self.git(self.tree, "branch", "--show-current"), "target")
        self.assertIn("registration differs",
                      self.retire("kept", "--expected-registration", original, "--yes"))
        self.assertTrue(self.build.is_file())

    def test_expected_registration_keeps_replacement_during_final_scan(self):
        checked_status = shlex.quote(str(self.root / "checked-status"))
        real_git = shlex.quote(shutil.which("git"))
        self.executable("git", f"""#!/bin/sh
set -eu
case " $* " in
  *' status --porcelain=v1 '*)
    {real_git} "$@"
    touch {checked_status}
    exit ;;
  *' ls-files -z --others --ignored --exclude-standard '*)
    if [ -f {checked_status} ]; then
      rm {checked_status}
      {real_git} "$@"
      {real_git} worktree remove -- "$TARGET"
      {real_git} worktree add -- "$TARGET" target >&2
      mkdir -p "$TARGET/rust/target"
      printf 'replacement\\n' > "$TARGET/rust/target/object"
      exit
    fi ;;
esac
exec {real_git} "$@"
""")
        for mode, action in (("preview", "--dry-run"), ("apply", "--yes")):
            with self.subTest(mode=mode):
                original = self.pin_registration(mode)
                self.assertIn("registration differs",
                              self.retire("kept", "--expected-registration", original, action))
                self.assertEqual(self.build.read_text(), "replacement\n")
                self.assertEqual(self.git(self.tree, "rev-parse", "HEAD"), self.head)
                self.assertEqual(self.git(self.tree, "branch", "--show-current"), "target")

    def test_squash_merge_retires_only_exact_checkout_and_keeps_refs(self):
        sibling = self.base / "sibling"
        self.git(self.main, "worktree", "add", "-qb", "sibling", sibling, self.head)
        sibling_build = self.output(sibling)
        self.git(self.main, "merge", "--squash", "target")
        self.git(self.main, "commit", "-qm", "squashed")
        squash = self.git(self.main, "rev-parse", "HEAD")
        self.assertNotEqual(squash, self.head)
        self.git(self.main, "tag", "keep-me", self.head)
        refs = self.git(self.main, "show-ref")
        relative = os.path.relpath(self.tree, self.main)

        self.retire("would-remove", path=relative)
        self.assertTrue(self.build.is_file())
        self.retire("removed", "--yes", path=relative)
        self.assertFalse(self.tree.exists())
        self.assertNotIn(str(self.tree), self.git(self.main, "worktree", "list", "--porcelain"))
        self.assertEqual(sibling_build.read_text(), "build\n")
        self.assertEqual(self.git(sibling, "rev-parse", "HEAD"), self.head)
        self.assertEqual(self.git(self.main, "show-ref"), refs)
        self.env["PR_RESPONSE"] = "unavailable"
        self.retire("already-absent", "--yes", path=relative)

    def test_wrong_pr_state_base_identity_or_head_never_removes_output(self):
        cases = [
            (dict(state="OPEN", mergedAt=None), "kept", "is not merged"),
            (dict(state="CLOSED", mergedAt=None), "kept", "is not merged"),
            (dict(baseRefName="release"), "kept", "did not merge into main"),
            (dict(headRefOid="a" * 40), "kept", "PR #7 head differs"),
            (dict(number=8), "verification-failed", "did not verify its identity"),
            (dict(mergedAt=None), "verification-failed", "merge timestamp"),
        ]
        original = self.response
        for override, state, reason in cases:
            with self.subTest(override=override):
                self.response = dict(original, **override)
                self.assertIn(reason, self.retire(state, "--yes"))
                self.assertTrue(self.build.is_file())

    def test_unavailable_or_unparseable_pr_information_fails_closed(self):
        self.env["PR_RESPONSE"] = "not JSON"
        self.retire("verification-failed", "--yes")
        self.executable("gh", "#!/bin/sh\nexit 1\n")
        self.retire("verification-failed", "--yes")
        self.assertTrue(self.build.is_file())

    def test_head_at_notification_and_head_after_lookup_must_match(self):
        different = self.git(self.main, "rev-parse", "HEAD")
        self.assertIn("checked-out HEAD differs", self.retire("kept", "--yes", head=different))
        self.before_gh_response('git -C "$TARGET" commit --allow-empty -qm later\n')
        self.assertIn("checked-out HEAD differs", self.retire("kept", "--yes"))
        self.assertNotEqual(self.git(self.tree, "rev-parse", "HEAD"), self.head)
        self.assertTrue(self.build.is_file())

    def test_replaced_directory_with_same_git_registration_is_kept(self):
        aside = self.root / "old directory"
        self.env["ASIDE"] = str(aside)
        self.before_gh_response('mv "$TARGET" "$ASIDE"\ncp -R "$ASIDE" "$TARGET"\n')
        self.assertIn("identity changed", self.retire("kept", "--yes"))
        self.assertEqual(self.git(self.tree, "rev-parse", "HEAD"), self.head)
        self.assertTrue(self.build.is_file())
        self.assertTrue((aside / self.build.relative_to(self.tree)).is_file())

    def test_changed_branch_at_same_head_is_kept(self):
        self.before_gh_response('git -C "$TARGET" switch -c replacement\n')
        self.assertIn("identity changed", self.retire("kept", "--yes"))
        self.assertEqual(self.git(self.tree, "rev-parse", "HEAD"), self.head)
        self.assertTrue(self.build.is_file())

    def test_lock_acquired_during_pr_lookup_protects_checkout_and_output(self):
        self.before_gh_response('git worktree lock -- "$TARGET"\n')
        self.assertIn("locked", self.retire("kept", "--yes"))
        self.assertTrue(self.build.is_file())
        del self.env["GH_PREPARE"]
        self.assertIn("locked", self.retire("kept"))

    def test_git_does_not_force_removal_when_lock_arrives_after_final_check(self):
        real_git = shlex.quote(shutil.which("git"))
        self.executable("git", f"""#!/bin/sh
set -eu
case " $* " in *' worktree remove -- '*)
  {real_git} worktree lock -- "$TARGET"
esac
exec {real_git} "$@"
""")
        self.assertIn("locked", self.retire("kept", "--yes"))
        self.assertTrue(self.build.is_file())

    def assert_private_ref_survives(self, namespace):
        ref = f"{namespace}/retain"
        self.git(self.tree, "update-ref", ref, self.head)
        self.assertIn(repr(namespace), self.retire("kept", "--yes"))
        self.assertEqual(self.git(self.tree, "rev-parse", ref), self.head)
        self.assertTrue(self.build.is_file())

    # Deleting a ref can leave its directory behind, so each namespace needs a fresh worktree.
    def test_private_worktree_ref_must_survive(self):
        self.assert_private_ref_survives("refs/worktree")

    def test_private_bisect_ref_must_survive(self):
        self.assert_private_ref_survives("refs/bisect")

    def test_private_rewritten_ref_must_survive(self):
        self.assert_private_ref_survives("refs/rewritten")

    def test_custom_root_ref_and_its_orphaned_reflog_keep_checkout(self):
        recovery = self.git(self.tree, "commit-tree", "HEAD^{tree}", "-m", "unique recovery")
        self.git(self.tree, "update-ref", "--create-reflog", "-m", "keep recovery", "MINGA_RECOVERY", recovery)
        gitdir = Path(self.git(self.tree, "rev-parse", "--absolute-git-dir"))
        log = gitdir / "logs/MINGA_RECOVERY"
        for flags in ((), ("--yes",)):
            self.assertIn("'MINGA_RECOVERY'", self.retire("kept", *flags))
        self.assertEqual(self.git(self.tree, "rev-parse", "MINGA_RECOVERY"), recovery)
        (gitdir / "MINGA_RECOVERY").unlink()

        self.assertIn("'logs/MINGA_RECOVERY'", self.retire("kept", "--yes"))
        self.assertIn(recovery, log.read_text())
        self.assertTrue(self.build.is_file())

    def test_unfinished_commit_message_and_symlinked_metadata_keep_checkout(self):
        gitdir = Path(self.git(self.tree, "rev-parse", "--absolute-git-dir"))
        draft = gitdir / "COMMIT_EDITMSG"
        matching = self.root / "retained-message"
        matching.write_bytes(draft.read_bytes())
        draft.write_text("Unfinished draft\n")
        self.assertIn("COMMIT_EDITMSG differs", self.retire("kept", "--yes"))
        self.assertEqual(draft.read_text(), "Unfinished draft\n")

        draft.unlink()
        draft.symlink_to(matching)
        self.assertIn("unexpected Git worktree metadata 'COMMIT_EDITMSG'", self.retire("kept", "--yes"))
        self.assertTrue(draft.is_symlink())
        self.assertTrue(self.build.is_file())

    def test_editor_commit_with_residual_comments_keeps_checkout(self):
        self.env["GIT_EDITOR"] = "true"
        self.git(self.tree, "commit", "--allow-empty", "--edit", "-qm", "ordinary editor commit")
        self.head = self.git(self.tree, "rev-parse", "HEAD")
        self.response["headRefOid"] = self.head
        gitdir = Path(self.git(self.tree, "rev-parse", "--absolute-git-dir"))
        draft = gitdir / "COMMIT_EDITMSG"
        original = draft.read_bytes()
        self.assertIn(b"\n#", original)

        for flags in ((), ("--yes",)):
            message = self.retire("kept", *flags)
            self.assertIn("COMMIT_EDITMSG differs", message)
            self.assertIn("save it elsewhere or remove it before retrying", message)
        self.assertEqual(draft.read_bytes(), original)
        self.assertTrue(self.build.is_file())

    def test_aborted_amend_keeps_unfinished_editor_draft(self):
        editor = self.executable("abort-editor", """#!/bin/sh
printf '\\n# keep this draft line\\n' >> "$1"
exit 1
""")
        self.env["GIT_EDITOR"] = shlex.quote(str(editor))
        result = subprocess.run(["git", "commit", "--amend", "--edit", "--cleanup=whitespace"],
                                cwd=self.tree, env=self.env, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.git(self.tree, "rev-parse", "HEAD"), self.head)
        gitdir = Path(self.git(self.tree, "rev-parse", "--absolute-git-dir"))
        draft = gitdir / "COMMIT_EDITMSG"
        original = draft.read_bytes()
        self.assertIn(b"# keep this draft line\n", original)

        self.assertIn("COMMIT_EDITMSG differs", self.retire("kept", "--yes"))
        self.assertEqual(draft.read_bytes(), original)
        self.assertTrue(self.build.is_file())

    def test_matching_ref_shaped_commit_message_keeps_recovery(self):
        recovery = self.git(self.tree, "commit-tree", "HEAD^{tree}", "-m", "unique recovery")
        self.git(self.tree, "commit", "--amend", "-qm", recovery)
        self.head = self.git(self.tree, "rev-parse", "HEAD")
        self.response["headRefOid"] = self.head
        self.assertEqual(self.git(self.tree, "rev-parse", "--verify", "COMMIT_EDITMSG"), recovery)
        self.assertIn("COMMIT_EDITMSG could be a worktree ref", self.retire("kept", "--yes"))
        self.assertTrue(self.build.is_file())

    def test_final_admin_check_keeps_late_unknown_metadata(self):
        gitdir = Path(self.git(self.tree, "rev-parse", "--absolute-git-dir"))
        late = gitdir / "logs/notes"
        self.env["LATE_ADMIN"] = str(late)
        self.after_status('printf "keep\\n" > "$LATE_ADMIN"')
        self.assertIn("'logs/notes'", self.retire("kept", "--yes"))
        self.assertEqual(late.read_text(), "keep\n")
        self.assertTrue(self.build.is_file())

    def test_orig_head_keeps_unique_or_unverifiable_recovery_commit(self):
        recovery = self.git(self.tree, "commit-tree", "HEAD^{tree}", "-m", "recovery")
        self.git(self.tree, "update-ref", "ORIG_HEAD", recovery)
        self.git(self.tree, "replace", "--graft", self.head, recovery)
        self.assertIn("ORIG_HEAD is not a verified commit", self.retire("kept", "--yes"))
        self.assertEqual(self.git(self.tree, "rev-parse", "ORIG_HEAD"), recovery)

        gitdir = Path(self.git(self.tree, "rev-parse", "--absolute-git-dir"))
        (gitdir / "ORIG_HEAD").write_text("invalid recovery pointer\n")
        self.assertIn("ORIG_HEAD is not a verified commit", self.retire("kept", "--yes"))
        self.assertTrue(self.build.is_file())

    def test_detached_commit_in_target_head_reflog_keeps_checkout(self):
        self.git(self.main, "merge", "--squash", "target")
        self.git(self.main, "commit", "-qm", "squashed")
        self.git(self.tree, "switch", "--detach")
        self.git(self.tree, "commit", "--allow-empty", "-qm", "detached recovery")
        recovery = self.git(self.tree, "rev-parse", "HEAD")
        self.git(self.tree, "switch", "target")

        self.assertIn(recovery, self.retire("kept"))
        self.assertIn(recovery, self.retire("kept", "--yes"))

        # Expiration without rewriting leaves the detached commit only on
        # the old side of a surviving entry, not in Git's reflog show output.
        self.git(self.tree, "reflog", "delete", "HEAD@{1}")
        self.assertNotIn(recovery, self.git(self.tree, "reflog", "show", "--format=%H", "HEAD"))
        self.assertIn(recovery, self.retire("kept", "--yes"))
        self.assertEqual(self.git(self.tree, "rev-parse", "HEAD"), self.head)
        self.assertTrue(self.build.is_file())

    def test_fresh_checkout_with_standard_admin_scaffolding_can_retire(self):
        fresh = self.base / "fresh"
        self.git(self.main, "worktree", "add", "-qb", "fresh", fresh, self.head)
        build = self.output(fresh)
        self.retire("would-remove", path=fresh)
        self.assertTrue(build.is_file())
        self.retire("removed", "--yes", path=fresh)
        self.assertFalse(fresh.exists())
        self.assertTrue(self.build.is_file())

    def test_amended_commit_retained_by_named_branch_reflog_allows_retirement(self):
        before = self.head
        self.git(self.tree, "commit", "--amend", "-qm", "amended")
        self.head = self.git(self.tree, "rev-parse", "HEAD")
        self.response["headRefOid"] = self.head
        self.assertNotIn(before, self.git(self.main, "rev-list", "--single-worktree", "--all"))
        self.assertIn(before, self.git(self.main, "reflog", "show", "--format=%H", "refs/heads/target"))

        self.retire("would-remove")
        self.retire("removed", "--yes")
        self.assertFalse(self.tree.exists())
        self.assertIn(before, self.git(self.main, "reflog", "show", "--format=%H", "refs/heads/target"))

    def test_final_reflog_check_keeps_late_recovery_record(self):
        recovery = self.git(self.tree, "commit-tree", "HEAD^{tree}", "-m", "late recovery")
        gitdir = Path(self.git(self.tree, "rev-parse", "--absolute-git-dir"))
        self.env.update(RECOVERY=recovery, PR_HEAD=self.head, HEAD_LOG=str(gitdir / "logs/HEAD"))
        self.after_status(
            "printf '%s %s Test <test@example.org> 1735689600 +0000\\tlate record\\n' "
            '"$RECOVERY" "$PR_HEAD" >> "$HEAD_LOG"'
        )
        self.assertIn(recovery, self.retire("kept", "--yes"))
        self.assertTrue(self.build.is_file())

    def test_unverifiable_head_reflog_prevents_retirement(self):
        gitdir = Path(self.git(self.tree, "rev-parse", "--absolute-git-dir"))
        log = gitdir / "logs/HEAD"
        original = log.read_bytes()
        for entry in (
                b"truncated record",
                f"{'a' * len(self.head)} {self.head} Test <test@example.org> 1735689600 +0000\tmissing\n".encode()):
            with self.subTest(entry=entry):
                log.write_bytes(original + entry)
                self.assertIn("could not verify", self.retire("verification-failed", "--yes"))
                self.assertEqual(log.read_bytes(), original + entry)
                self.assertTrue(self.build.is_file())

    def test_reftable_checkout_is_kept_in_preview_and_apply(self):
        primary = self.root / "table" / "main"
        primary.parent.mkdir()
        clone = subprocess.run(
            ["git", "clone", "--quiet", "--ref-format=reftable", self.main, primary],
            env=self.env, capture_output=True, text=True,
        )
        if "unknown option" in clone.stderr and "ref-format" in clone.stderr:
            self.skipTest("installed Git cannot create a reftable repository")
        self.assertEqual(clone.returncode, 0, clone.stderr)
        tree = primary.parent / "minga-worktrees" / "target"
        self.git(primary, "worktree", "add", "-qb", "target", tree)
        build = self.output(tree)
        head = self.git(tree, "rev-parse", "HEAD")
        self.response["headRefOid"] = head

        for flags in ((), ("--yes",)):
            self.assertIn("cannot safely verify the HEAD reflog with reftable",
                          self.retire("kept", *flags, path=tree, cwd=primary, head=head))
        self.assertEqual(build.read_text(), "build\n")
        self.assertIn(str(tree), self.git(primary, "worktree", "list", "--porcelain"))

    def test_no_fsmonitor_script_runs_during_preview_or_apply(self):
        log = self.root / "fsmonitor.log"
        self.env["HOOK_LOG"] = str(log)
        monitor = self.executable(self.build.parent / "monitor", """#!/bin/sh
printf 'ran\\n' >> "$HOOK_LOG"
printf 'token\\000'
""")
        self.git(self.tree, "config", "core.fsmonitor", f"./{monitor.relative_to(self.tree)}")
        self.git(self.tree, "update-index", "--fsmonitor")
        self.git(self.tree, "ls-files", "--others", "--ignored", "--exclude-standard")
        self.assertTrue(log.is_file(), "the configured monitor must run in normal Git")
        log.unlink()
        self.retire("would-remove")
        self.retire("removed", "--yes")
        self.assertFalse(log.exists())

    def test_no_clean_or_process_filter_runs_during_preview_or_apply(self):
        (self.tree / ".gitattributes").write_text("source filter=local\n.gitattributes filter=process-driver\n")
        self.git(self.tree, "add", ".gitattributes")
        self.git(self.tree, "commit", "-qm", "configure attributes")
        self.head = self.git(self.tree, "rev-parse", "HEAD")
        self.response["headRefOid"] = self.head

        log = self.root / "filter.log"
        self.env["HOOK_LOG"] = str(log)
        clean = self.executable(self.build.parent / "clean", """#!/bin/sh
printf 'clean\\n' >> "$HOOK_LOG"
cat
""")
        process = self.executable(self.build.parent / "process", """#!/bin/sh
printf 'process\\n' >> "$HOOK_LOG"
exit 1
""")
        self.git(self.tree, "config", "--local", "filter.local.clean", shlex.quote(str(clean)))
        self.git(self.tree, "config", "--local", "filter.local.required", "true")
        self.git(self.tree, "config", "--global", "filter.process-driver.process", shlex.quote(str(process)))
        self.git(self.tree, "config", "--global", "filter.lfs.clean", "git-lfs clean -- %f")
        for file in ("source", ".gitattributes"):
            os.utime(self.tree / file, (1, 1))
        self.git(self.tree, "--no-optional-locks", "status", "--porcelain")
        self.assertEqual(set(log.read_text().splitlines()), {"clean", "process"})
        log.unlink()

        alternate = self.root / "empty-git-config"
        alternate.touch()
        self.env["GIT_CONFIG"] = str(alternate)
        self.assertIn("configuration is overridden", self.retire("verification-failed", "--yes"))
        self.assertFalse(log.exists())
        self.assertTrue(self.build.is_file())
        del self.env["GIT_CONFIG"]

        self.retire("would-remove")
        self.git(self.tree, "config", "extensions.worktreeConfig", "true")
        self.git(self.tree, "config", "--worktree", "filter.local.clean", shlex.quote(str(clean)))
        gitdir = Path(self.git(self.tree, "rev-parse", "--absolute-git-dir"))
        self.assertIn("'config.worktree'", self.retire("kept", "--yes"))
        self.assertFalse(log.exists())
        (gitdir / "config.worktree").unlink()

        self.retire("removed", "--yes")
        self.assertFalse(log.exists())

    def test_filter_name_with_equals_cannot_bypass_suppression(self):
        (self.tree / ".gitattributes").write_text("source filter=odd=driver\n")
        self.git(self.tree, "add", ".gitattributes")
        self.git(self.tree, "commit", "-qm", "select filter")
        self.head = self.git(self.tree, "rev-parse", "HEAD")
        self.response["headRefOid"] = self.head

        log = self.root / "odd-filter.log"
        self.env["HOOK_LOG"] = str(log)
        clean = self.executable(self.build.parent / "odd-filter", """#!/bin/sh
printf 'ran\\n' >> "$HOOK_LOG"
cat
""")
        self.git(self.tree, "config", "filter.odd=driver.clean", shlex.quote(str(clean)))
        os.utime(self.tree / "source", (1, 1))
        self.git(self.tree, "--no-optional-locks", "status", "--porcelain")
        self.assertTrue(log.is_file())
        log.unlink()

        for flags in ((), ("--yes",)):
            self.assertIn("cannot safely override", self.retire("verification-failed", *flags))
        self.assertFalse(log.exists())
        self.assertTrue(self.build.is_file())

    def test_local_hidden_and_unknown_ignored_work_prevents_any_cleanup(self):
        source = self.tree / "source"
        source.write_text("edited\n")
        for flag in ("--assume-unchanged", "--skip-worktree"):
            self.git(self.tree, "update-index", flag, "source")
            self.assertIn("index flags", self.retire("kept", "--yes"))
            self.git(self.tree, "update-index", "--no-" + flag[2:], "source")
        self.assertIn("uncommitted", self.retire("kept", "--yes"))
        self.assertEqual(source.read_text(), "edited\n")
        self.git(self.tree, "restore", "source")
        local = self.tree / "notes"
        local.write_text("keep\n")
        self.assertIn("untracked", self.retire("kept", "--yes"))
        self.assertEqual(local.read_text(), "keep\n")
        local.unlink()
        for rel in (".env", "_build/prod/object"):
            ignored = self.tree / rel
            ignored.parent.mkdir(parents=True, exist_ok=True)
            ignored.write_text("keep\n")
            self.assertIn("protected ignored file", self.retire("kept", "--yes"))
            self.assertEqual(ignored.read_text(), "keep\n")
            ignored.unlink()
        self.assertTrue(self.build.is_file())

    def test_filemode_configuration_cannot_hide_a_local_executable_bit_change(self):
        self.git(self.tree, "config", "core.filemode", "false")
        source = self.tree / "source"
        source.chmod(0o755)
        self.assertIn("uncommitted", self.retire("kept", "--yes"))
        self.assertTrue(source.stat().st_mode & 0o100)
        self.assertTrue(self.build.is_file())

    def test_registered_neighbor_inside_target_and_nested_repository_are_protected(self):
        nested_repo = self.build.parent / "local repo"
        self.git(self.main, "clone", "--quiet", "--bare", self.main, nested_repo)
        self.assertIn("nested repository", self.retire("kept", "--yes"))
        self.assertEqual(self.git(nested_repo, "rev-parse", "HEAD"), self.git(self.main, "rev-parse", "HEAD"))
        nested = self.tree / "rust/target/linked"
        self.git(self.main, "worktree", "add", "-qb", "nested", nested)
        self.assertIn("overlaps another registered worktree", self.retire("kept", "--yes"))
        self.assertTrue((nested / "source").is_file())
        self.assertTrue(self.build.is_file())

    def test_case_variant_git_markers_in_known_outputs_prevent_removal(self):
        nested = self.build.parent / "nested"
        nested.mkdir()
        marker = nested / ".GiT"
        marker.write_text("gitdir: safe elsewhere\n")
        self.assertIn("nested repository", self.retire("kept", "--yes"))
        self.assertTrue(marker.exists())
        marker.unlink()

        for name in ("oBjeCts", "rEFs"):
            (nested / name).mkdir()
        bare_head = nested / "HeAd"
        bare_head.write_text("ref: refs/heads/main\n")
        self.assertIn("nested repository", self.retire("kept", "--yes"))
        self.assertTrue(bare_head.exists())

    def test_final_scan_keeps_ignored_files_and_git_markers_arriving_after_status(self):
        self.after_status('printf "keep\\n" > "$LATE_PATH"')
        ignored = self.tree / "_build/prod/notes"
        ignored.parent.mkdir(parents=True)
        for late, reason in ((ignored, "protected ignored file"), (self.build.parent / ".git", "nested repository")):
            with self.subTest(late=late):
                self.env["LATE_PATH"] = str(late)
                self.assertIn(reason, self.retire("kept", "--yes"))
                self.assertEqual(late.read_text(), "keep\n")
                self.assertTrue(self.build.is_file())
                late.unlink()

    def test_bind_mount_on_worktree_admin_parent_keeps_checkout(self):
        admin = self.main / ".git/worktrees"
        path = os.fsencode(admin).replace(b" ", rb"\040")
        mountinfo = b"42 19 8:1 /source " + path + b" rw - ext4 /dev/sda1 rw\n"
        self.executable("python3", f"""#!{sys.executable}
import os
from pathlib import Path
import runpy
import sys

mountinfo = Path('/proc/self/mountinfo')
original = Path.read_bytes

def read_bytes(path):
    if path == mountinfo:
        return {mountinfo!r} if Path(os.environ['MOUNT_ACTIVE']).exists() else b''
    return original(path)

Path.read_bytes = read_bytes
sys.platform = 'linux'
sys.argv = sys.argv[1:]
sys.path.insert(0, str(Path(sys.argv[0]).parent))
runpy.run_path(sys.argv[0], run_name='__main__')
""")
        active = self.root / "mount-active"
        self.env["MOUNT_ACTIVE"] = str(active)
        active.touch()
        self.assertIn("unsafe filesystem boundary", self.retire("kept", "--yes"))
        active.unlink()
        self.after_status('touch "$MOUNT_ACTIVE"')
        self.assertIn("unsafe filesystem boundary", self.retire("kept", "--yes"))
        self.assertTrue(self.build.is_file())

    def test_unsafe_unregistered_or_missing_checkout_is_not_treated_as_retired(self):
        alias = self.base / "alias"
        alias.symlink_to(self.tree, target_is_directory=True)
        self.assertIn("canonically", self.retire("kept", "--yes", path=alias))
        self.assertIn("canonically", self.retire("kept", "--yes", path=self.main))
        unrelated = self.base / "unregistered"
        unrelated.mkdir()
        self.assertIn("not a registered worktree", self.retire("kept", "--yes", path=unrelated))
        self.assertIn("primary main checkout", self.retire("kept", "--yes", cwd=self.tree))
        restored = self.root / "missing checkout moved aside"
        self.tree.rename(restored)
        self.assertIn("still registered", self.retire("kept", "--yes"))
        self.assertTrue((restored / self.build.relative_to(self.tree)).is_file())
        self.assertIn(str(self.tree), self.git(self.main, "worktree", "list", "--porcelain"))

    def test_invalid_or_combined_arguments_never_fall_back_to_broad_cleanup(self):
        valid = self.args()
        cases = [
            ("--pr", "7"), ("--expected-head", self.head), valid[:-2], ("--merged-worktree",),
            self.args(pr="0"), self.args(pr="2147483648"), self.args(pr="7.0"), self.args(pr="-1"),
            self.args(head=self.head[:12]), self.args(head="refs/heads/target"),
            (*valid, "--pr", "7"), (*valid, "--expected-head", self.head),
            (*valid, "--merged-worktree", self.tree), (*valid, "--dry-run"),
            (*valid, "--stale-days"), ("--artifacts", "0", *valid), (*valid, "--integrated", "0"),
            ("--expected-registration", "0:1:0:1"),
            ("--artifacts", "0", "--expected-registration", "0:1:0:1"),
            (*valid, "--expected-registration", "0:1:0:1", "--expected-registration", "0:2:0:2"),
        ]
        cases += [(*valid, "--expected-registration", value) for value in (
            "", "0:1:0", "0:1:0:1:0", "0:0:0:1", "0:1:0:00", "0:1:-1:1", "0:1:+1:1",
            "0:1: 0:1", "0:1:0:١", "0:1:0:1\n")]
        for args in cases:
            with self.subTest(args=args):
                result = self.invoke("--yes", *args)
                self.assertEqual(result.returncode, 64, result.stdout + result.stderr)
                self.assertTrue(self.build.is_file())


if __name__ == "__main__":
    unittest.main()
