"""Local checks for the opt-in modes of scripts/prune_worktrees."""
import argparse
import filecmp
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time


# Deliberately exclude deps, SourcePackages, local profiles, .env and snapshots.
OUTPUTS = (
    "_build/dev", "_build/test", ".expert/build", "rust/target",
    "zig/.zig-cache", "zig/zig-out", "macos/DerivedData/Build",
    "macos/DerivedData/Index.noindex", "macos/DerivedData/ModuleCache.noindex",
    "macos/DerivedData/CompilationCache.noindex",
)


def git(tree, *args, env=None):
    return subprocess.check_output(
        ["git", "--no-optional-locks", "-C", tree, *args], env=env, text=False
    )


def worktrees():
    for record in git(".", "worktree", "list", "--porcelain", "-z").split(b"\0\0"):
        if record:
            fields = dict(line.partition(" ")[::2] for line in os.fsdecode(record).split("\0") if line)
            yield Path(fields["worktree"]), fields


def eligible(path, fields, primary, cwd):
    return (primary.parent / "minga-worktrees" in path.parents
            and path != primary and path != cwd and path not in cwd.parents
            and "branch" in fields and "locked" not in fields and "prunable" not in fields
            and path.is_dir() and path.resolve() == path and (path / ".git").is_file()
            and Path(os.fsdecode(git(path, "rev-parse", "--show-toplevel")).rstrip("\n")) == path
            and (path / os.fsdecode(git(path, "rev-parse", "--git-common-dir")).rstrip("\n")).resolve()
            == (primary / ".git").resolve())


def crosses_mount(tree, folder):
    if tree.stat().st_dev != tree.parent.stat().st_dev:
        return True
    if sys.platform != "linux":
        return False

    # Linux bind mounts can have the same device number as their parent.
    for entry in Path("/proc/self/mountinfo").read_bytes().splitlines():
        encoded = entry.split(b" ", 5)[4]
        mount = Path(os.fsdecode(re.sub(rb"\\([0-7]{3})", lambda m: bytes([int(m[1], 8)]), encoded)))
        if mount == tree or (tree in mount.parents and
                             (mount == folder or mount in folder.parents or folder in mount.parents)):
            return True
    return False


def snapshot(folder, device, cutoff):
    """Account for old directories with recently written files. Never follow links."""
    root = folder.lstat()
    pending = [folder]
    blocks = 0
    newest = 0
    while pending:
        path = pending.pop()
        info = path.lstat()
        if info.st_dev != device or info.st_mtime_ns > cutoff:
            return None
        newest = max(newest, info.st_mtime_ns)
        blocks += info.st_blocks
        if stat.S_ISDIR(info.st_mode):
            for child in path.iterdir():
                if child.name == ".git" and (path != folder or child.is_dir()):
                    return None
                if child.name == "HEAD" and ((path / "commondir").is_file() or (
                        (path / "objects").is_dir() and
                        ((path / "refs").is_dir() or (path / "reftable").is_dir()))):
                    return None
                pending.append(child)
        elif not (stat.S_ISREG(info.st_mode) or stat.S_ISLNK(info.st_mode)):
            return None
    return root.st_ino, newest, blocks * 512


def output_state(tree, rel, cutoff):
    path = tree / rel
    if not path.is_dir() or path.resolve() != path or crosses_mount(tree, path):
        return None
    if (path / ".git").exists() or (path / ".git").is_symlink():
        return None
    # A nested checkout gives a shorter prefix. A bare repository isn't a worktree.
    if git(path, "rev-parse", "--is-inside-work-tree", "--show-prefix") != b"true\n" + os.fsencode(rel) + b"/\n":
        return None
    # Check both HEAD and the index, including paths staged for deletion.
    if git(tree, "ls-tree", "-z", "HEAD", "--", rel):
        return None
    if git(tree, "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", rel):
        return None
    ignored = subprocess.run(["git", "-C", tree, "check-ignore", "-q", "--", rel + "/"])
    if ignored.returncode == 1:
        return None
    ignored.check_returncode()
    return snapshot(path, tree.stat().st_dev, cutoff)


def artifacts(days, apply, quiet):
    checkouts = dict(worktrees())
    primary = next(iter(checkouts))
    base = primary.parent / "minga-worktrees"
    cwd = Path.cwd()
    cutoff = time.time_ns() - days * 86400 * 10**9
    before = shutil.disk_usage(primary).free
    count = total = failed = 0
    if not quiet and base.is_dir() and not base.is_symlink():
        for item in sorted(base.iterdir()):
            if item not in checkouts and item.is_dir():
                nested = sum(item in p.parents for p in checkouts)
                print(f"inspect {item.name!r}: unregistered directory ({nested} registered trees below), keeping")
    for tree, fields in checkouts.items():
        try:
            if not eligible(tree, fields, primary, cwd):
                continue
            for rel in OUTPUTS:
                state = output_state(tree, rel, cutoff)
                if state is None:
                    continue
                if apply:
                    # Re-read registration, lock, Git status and file timestamps before removal.
                    if (dict(worktrees()).get(tree) != fields or not eligible(tree, fields, primary, cwd)
                            or output_state(tree, rel, cutoff) != state
                            or crosses_mount(tree, tree / rel)):
                        print(f"keep    {tree / rel}: changed during scan")
                        continue
                    shutil.rmtree(tree / rel)
                count += 1
                total += state[2]
                if apply or not quiet:
                    action = "removed" if apply else "would remove"
                    print(f"{action} {str((tree / rel).relative_to(base))!r} ({state[2] / 2**20:.1f} MiB)")
        except (OSError, subprocess.CalledProcessError) as error:
            print(f"failed  {tree}: {error}", file=sys.stderr)
            failed += 1
    if count or not quiet:
        print(f"{'Removed' if apply else 'Dry run:'} {count} output directories, "
              f"{total / 2**30:.2f} GiB counted (shared blocks may overlap).")
        if apply:
            print(f"Free space changed by {(shutil.disk_usage(primary).free - before) / 2**20:.1f} MiB.")
    return int(failed != 0)


def duplicate_dependency(primary, tree, name):
    """create_worktree seeds deps from the primary checkout. Keep local changes."""
    if not name.startswith("deps/"):
        return False
    original, copy = primary / name, tree / name
    return (original.resolve() == original and copy.resolve() == copy
            and original.is_file() and copy.is_file()
            and original.stat().st_mode == copy.stat().st_mode
            and filecmp.cmp(original, copy, shallow=False))


def landed(tree, primary, head):
    main = git(tree, "rev-parse", "--verify", "refs/remotes/origin/main^{commit}").strip().decode()
    ancestry = subprocess.run(["git", "-C", tree, "merge-base", "--is-ancestor", head, main])
    if ancestry.returncode == 0:
        return True
    if ancestry.returncode != 1:
        ancestry.check_returncode()
    # merge-tree can write temporary Git objects even during a dry run.
    with tempfile.TemporaryDirectory() as temp:
        env = dict(os.environ, GIT_OBJECT_DIRECTORY=temp,
                   GIT_ALTERNATE_OBJECT_DIRECTORIES=str(primary / ".git/objects"))
        result = subprocess.run(["git", "--no-optional-locks", "-C", tree, "merge-tree", "--write-tree", main, head],
                                env=env, stdout=subprocess.PIPE)
        if result.returncode == 1:  # Merge conflicts are not a failed safety check.
            return False
        result.check_returncode()
        return result.stdout.strip() == git(tree, "rev-parse", main + "^{tree}").strip()


def keep_reason(tree, branch, head, days, cwd, recheck):
    trees = dict(worktrees())
    primary = next(iter(trees))
    fields = trees.get(tree)
    if (not fields or fields.get("HEAD") != head or fields.get("branch") != "refs/heads/" + branch
            or not eligible(tree, fields, primary, cwd)
            or any(tree in other.parents for other in trees)):
        return "checkout changed, outside minga-worktrees or contains another worktree"
    cutoff = time.time_ns() - days * 86400 * 10**9
    gitdir = Path(os.fsdecode(git(tree, "rev-parse", "--absolute-git-dir")).strip())
    if any((gitdir / item).exists() for item in (
            "rebase-merge", "rebase-apply", "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD",
            "BISECT_START", "sequencer", "index.lock")):
        return "Git operation in progress"
    if (gitdir / "HEAD").stat().st_mtime_ns > cutoff:
        return "recent checkout"
    if not recheck and not landed(tree, primary, head):
        return "merging HEAD would change origin/main"
    # A clean status can hide assume-unchanged and skip-worktree edits.
    if any(entry and entry[:1] != b"H" for entry in git(tree, "ls-files", "-v", "-z").split(b"\0")):
        return "index flags may hide local edits"
    if crosses_mount(tree, tree):
        return "checkout contains or is a mount point"
    if snapshot(tree, tree.stat().st_dev, cutoff) is None:
        return "recent activity, nested repository, mount or special file"
    # Git worktree remove also discards ignored files. Protect local configuration
    # and any dependency that cannot be reconstructed from the primary checkout.
    ignored = git(tree, "ls-files", "-z", "--others", "--ignored", "--exclude-standard")
    roots = tuple(p + "/" for p in OUTPUTS)
    for name in filter(None, os.fsdecode(ignored).split("\0")):
        if not name.startswith(roots) and not duplicate_dependency(primary, tree, name):
            return f"protected ignored file {name!r}"
    if recheck and crosses_mount(tree, tree):
        return "checkout contains or is a mount point"
    return None


if __name__ == "__main__":
    if any(os.environ.get(key) for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE")):
        sys.exit("Refusing cleanup with an overridden Git worktree or index.")
    mode, days, *args = sys.argv[1:]
    if mode == "artifacts":
        parser = argparse.ArgumentParser(allow_abbrev=False)
        parser.add_argument("--yes", action="store_true")
        parser.add_argument("--quiet", action="store_true")
        options = parser.parse_args(args)
        sys.exit(artifacts(int(days), options.yes, options.quiet))
    tree, branch, head, cwd = args
    try:
        reason = keep_reason(Path(tree), branch, head, int(days), Path(cwd), mode == "recheck")
    except (OSError, subprocess.CalledProcessError) as error:
        sys.exit(f"could not verify integration: {error}")
    if reason:
        print(reason)
        sys.exit(3)
