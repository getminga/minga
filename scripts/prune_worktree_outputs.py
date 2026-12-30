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
from typing import NamedTuple
import unicodedata

from worktree_fs import directory, identity, open_child, same_directory


# Deliberately exclude deps, SourcePackages, local profiles, .env and snapshots.
OUTPUTS = (
    "_build/dev", "_build/test", ".expert/build", "rust/target",
    "zig/.zig-cache", "zig/zig-out", "macos/DerivedData/Build",
    "macos/DerivedData/Index.noindex", "macos/DerivedData/ModuleCache.noindex",
    "macos/DerivedData/CompilationCache.noindex",
)

LEAN_ROOT = "rust/proofs/aeneas/lean"
MATHLIB_ROOT = f"{LEAN_ROOT}/.lake/packages/mathlib"
LAKE_BUILD = ".lake/build"
MATHLIB_BUILD = f"{MATHLIB_ROOT}/{LAKE_BUILD}"
# The additions are disposable only in artifact mode. Do not broaden the
# ignored-file allowlist used to retire entire checkouts.
ARTIFACT_OUTPUTS = OUTPUTS + ("rust/proofs/fuzz/target", f"{LEAN_ROOT}/{LAKE_BUILD}", MATHLIB_BUILD)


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


def snapshot(folder, device, cutoff, *, artifact=False):
    """Account for old directories with recently written files. Never follow links."""
    root = folder.lstat()
    pending = [folder]
    blocks = 0
    newest = 0
    head_name = "head" if artifact else "HEAD"
    while pending:
        path = pending.pop()
        info = path.lstat()
        if info.st_dev != device or info.st_mtime_ns > cutoff:
            return None
        newest = max(newest, info.st_mtime_ns)
        blocks += info.st_blocks
        if stat.S_ISDIR(info.st_mode):
            for child in path.iterdir():
                name = child.name
                if artifact and len(name) == 4:
                    # Git markers can have mixed case on a case-insensitive volume.
                    name = name.lower()
                if name == ".git" and (artifact or path != folder or child.is_dir()):
                    return None
                if name == head_name and ((path / "commondir").is_file() or (
                        (path / "objects").is_dir() and
                        ((path / "refs").is_dir() or (path / "reftable").is_dir()))):
                    return None
                pending.append(child)
        elif not (stat.S_ISREG(info.st_mode) or stat.S_ISLNK(info.st_mode)):
            return None
    return root.st_ino, newest, blocks * 512


def owned_path(path, rel):
    # A nested checkout gives a shorter prefix. A bare repository isn't a worktree.
    return (git(path, "rev-parse", "--is-inside-work-tree", "--show-prefix")
            == b"true\n" + os.fsencode(rel) + b"/\n")


def artifact_spelling(path):
    # Git pathspecs are byte-sensitive. Keep ambiguous case and Unicode aliases
    # even on a case-sensitive volume, where they would happen to be distinct.
    normalized = unicodedata.normalize("NFKC", os.fsdecode(path)).casefold()
    return "".join(ch for ch in normalized if unicodedata.category(ch) != "Cf")


def tracked_overlap(tree, rel):
    # Include paths staged for deletion. Do not restrict by a bytewise pathspec:
    # an ancestor, gitlink or case alias may still overlap on disk.
    paths = git(tree, "ls-files", "-z", "--cached", "--with-tree=HEAD", "--", ".")
    rel = rel.lower()
    prefix = rel + "/"
    for path in paths.split(b"\0"):
        if path:
            name = os.fsdecode(path).lower() if path.isascii() else artifact_spelling(path)
            if name == rel or name.startswith(prefix) or rel.startswith(name + "/"):
                return True
    return False


def output_state(tree, rel, cutoff):
    path = tree
    device = tree.stat().st_dev
    for part in Path(rel).parts:
        path /= part
        try:
            info = path.lstat()
        except FileNotFoundError:
            return None
        if not stat.S_ISDIR(info.st_mode) or info.st_dev != device:
            return None
    if crosses_mount(tree, path) or os.path.lexists(path / ".git"):
        return None

    if not artifact_git_allows(tree, rel):
        return None
    return snapshot(path, device, cutoff, artifact=True)


def artifact_git_allows(tree, rel):
    owner, owner_rel = tree, rel
    if rel == MATHLIB_BUILD:
        owner, owner_rel = tree / MATHLIB_ROOT, LAKE_BUILD
        if (not owned_path(owner.parent, str(Path(MATHLIB_ROOT).parent))
                or (owner / ".git").is_symlink() or tracked_overlap(tree, rel)):
            return False
    if not owned_path(tree / rel, owner_rel) or tracked_overlap(owner, owner_rel):
        return False
    ignored = subprocess.run(["git", "-C", owner, "check-ignore", "-q", "--", owner_rel + "/"])
    if ignored.returncode == 1:
        return False
    ignored.check_returncode()
    return not git(owner, "ls-files", "-z", "--others", "--exclude-standard", "--", owner_rel)


def directory_mount(fd, device):
    if sys.platform == "linux":
        # A new bind mount may have the same device and inode as the directory
        # it covers. The ID belongs to the mount we actually opened.
        info = Path(f"/proc/self/fdinfo/{fd}").read_bytes()
        match = re.search(rb"^mnt_id:[ \t]*([0-9]+)$", info, re.MULTILINE)
        if match is None:
            raise OSError("Cannot verify artifact mount identity")
        return device, int(match[1])
    return device, None


class ApprovedDirectory(NamedTuple):
    key: tuple
    children: dict


def artifact_key(info):
    mode = stat.S_IFMT(info.st_mode)
    key = (info.st_dev, info.st_ino, mode)
    return key if mode == stat.S_IFDIR else (*key, info.st_mtime_ns, info.st_size)


def require_artifact_entry(parent, name, key):
    if artifact_key(os.stat(name, dir_fd=parent, follow_symlinks=False)) != key:
        raise OSError(f"Artifact entry changed before removal: {name!r}")


def check_open_artifact(fd, name, key, mount):
    info = os.fstat(fd)
    if artifact_key(info) != key:
        raise OSError(f"Artifact directory changed before removal: {name!r}")
    if directory_mount(fd, info.st_dev) != mount:
        raise OSError(f"Artifact directory is on a different mount: {name!r}")
    return info


def artifact_manifest(parent, name, fd, key, mount, cutoff):
    """Freeze names and metadata from one safe, pinned walk, not from deletion."""
    newest = blocks = 0

    def account(info, name):
        nonlocal newest, blocks
        if info.st_dev != mount[0] or info.st_mtime_ns > cutoff:
            raise OSError(f"Artifact entry is on another volume or was recently modified: {name!r}")
        newest = max(newest, info.st_mtime_ns)
        blocks += info.st_blocks

    def scan(parent, name, fd, key):
        account(check_open_artifact(fd, name, key, mount), name)
        require_artifact_entry(parent, name, key)
        children = {}
        with os.scandir(fd) as entries:
            for entry in entries:
                info = entry.stat(follow_symlinks=False)
                entry_key = artifact_key(info)
                if stat.S_ISREG(info.st_mode) or stat.S_ISLNK(info.st_mode):
                    account(info, entry.name)
                elif not stat.S_ISDIR(info.st_mode):
                    raise OSError(f"Artifact entry has an unsupported file type: {entry.name!r}")
                children[entry.name] = entry_key
        # Look for Git metadata before visiting any child directory. A bare
        # repository may use symlinks for its metadata; don't follow them.
        git_names = {child.lower() for child in children if len(child) in (4, 7, 8, 9)}
        if (".git" in git_names or ("head" in git_names and (
                "commondir" in git_names or ("objects" in git_names and
                                           ("refs" in git_names or "reftable" in git_names))))):
            raise OSError(f"Artifact directory contains a Git repository: {name!r}")
        for child, entry_key in children.items():
            if entry_key[2] == stat.S_IFDIR:
                opened = open_child(fd, child)
                try:
                    children[child] = scan(fd, child, opened, entry_key)
                finally:
                    os.close(opened)
        return ApprovedDirectory(key, children)

    manifest = scan(parent, name, fd, key)
    return manifest, (key[1], newest, blocks * 512)


def require_artifact_children(fd, name, approved):
    missing = set(approved.children)
    # Re-enumerate the pinned directory with a fresh cursor, not a cached
    # enumeration stream retained from approval.
    scan = open_child(fd, ".")
    try:
        with os.scandir(scan) as entries:
            for entry in entries:
                if entry.name not in missing:
                    raise OSError(f"Artifact entry changed before removal: {entry.name!r}")
                expected = approved.children[entry.name]
                if isinstance(expected, ApprovedDirectory):
                    expected = expected.key
                if artifact_key(entry.stat(follow_symlinks=False)) != expected:
                    raise OSError(f"Artifact entry changed before removal: {entry.name!r}")
                missing.remove(entry.name)
    finally:
        os.close(scan)
    if missing:
        raise OSError(f"Artifact entries went missing from {name!r}")


def remove_open_output(parent, name, fd, approved, mount):
    removed = 0

    def remove(parent, name, fd, approved):
        nonlocal removed
        check_open_artifact(fd, name, approved.key, mount)
        require_artifact_entry(parent, name, approved.key)
        require_artifact_children(fd, name, approved)
        require_artifact_entry(parent, name, approved.key)
        for child, expected in approved.children.items():
            if isinstance(expected, ApprovedDirectory):
                opened = open_child(fd, child)
                try:
                    remove(fd, child, opened, expected)
                finally:
                    os.close(opened)
            else:
                require_artifact_entry(fd, child, expected)
                os.unlink(child, dir_fd=fd)
                removed += 1
        require_artifact_entry(parent, name, approved.key)
        os.rmdir(name, dir_fd=parent)
        removed += 1

    try:
        remove(parent, name, fd, approved)
    except OSError as error:
        if removed:
            raise OSError(f"Partial cleanup (approved entries removed: {removed}): {error}") from error
        raise


def remove_artifact(tree, fields, primary, cwd, rel, cutoff, state, expected_chain, expected):
    path = tree / rel
    try:
        with directory(path.parent) as (parent, chain):
            if chain != expected_chain:
                return False
            fd = open_child(parent, path.name)
            try:
                info = os.fstat(fd)
                if identity(info) != expected or crosses_mount(tree, path) or not artifact_git_allows(tree, rel):
                    return False
                mount = directory_mount(parent, chain[-1][0])
                approved, final_state = artifact_manifest(parent, path.name, fd, artifact_key(info), mount, cutoff)
                if final_state != state:
                    return False
                # Repeat ownership/index/ignore checks after the scan, when a new
                # index entry or worktree lock can still protect the candidate.
                if (not artifact_git_allows(tree, rel) or not eligible(tree, fields, primary, cwd)
                        or dict(worktrees()).get(tree) != fields or not same_directory(path.parent, chain)
                        or crosses_mount(tree, path)):
                    return False
                remove_open_output(parent, path.name, fd, approved, mount)
            finally:
                os.close(fd)
    except (FileNotFoundError, NotADirectoryError):
        return False
    return True


def artifacts(days, apply, quiet):
    if apply and sys.platform not in ("darwin", "linux"):
        sys.exit("Artifact cleanup requires descriptor-relative filesystem operations on macOS or Linux.")
    checkouts = dict(worktrees())
    primary = next(iter(checkouts))
    base = primary.parent / "minga-worktrees"
    cwd = Path.cwd()
    cutoff = time.time_ns() - days * 86400 * 10**9
    volume = base if base.is_dir() else primary.parent
    volumes = {volume.stat().st_dev: (volume, shutil.disk_usage(volume).free)}
    count = total = failed = 0
    candidates = []
    if not quiet and base.is_dir() and not base.is_symlink():
        for item in sorted(base.iterdir()):
            if item not in checkouts and item.is_dir():
                nested = sum(item in p.parents for p in checkouts)
                print(f"inspect {item.name!r}: unregistered directory ({nested} registered trees below), keeping")
    for tree, fields in checkouts.items():
        try:
            if not eligible(tree, fields, primary, cwd):
                continue
            for rel in ARTIFACT_OUTPUTS:
                state = output_state(tree, rel, cutoff)
                if state is None:
                    continue
                path = tree / rel
                with directory(path) as (_, chain):
                    device, inode = chain[-1]
                    if inode != state[0]:
                        continue
                    if device not in volumes:
                        volumes[device] = (tree, shutil.disk_usage(tree).free)
                    candidates.append((tree, fields, rel, state, chain))
        except (OSError, subprocess.CalledProcessError) as error:
            print(f"failed  {tree}: {error}", file=sys.stderr)
            failed += 1
    # Establish every volume's baseline before the first deletion, even when
    # another output lives in a worktree under a different mounted directory.
    for tree, fields, rel, state, chain in candidates:
        if apply:
            try:
                if not remove_artifact(tree, fields, primary, cwd, rel, cutoff, state, chain[:-1], chain[-1]):
                    print(f"keep    {tree / rel}: changed during scan")
                    continue
            except (OSError, subprocess.CalledProcessError) as error:
                print(f"failed  {tree / rel}: {error}", file=sys.stderr)
                failed += 1
                continue
        count += 1
        total += state[2]
        if apply or not quiet:
            action = "removed" if apply else "would remove"
            print(f"{action} {str((tree / rel).relative_to(base))!r} ({state[2] / 2**20:.1f} MiB)")
    if count or not quiet:
        print(f"{'Removed' if apply else 'Dry run:'} {count} output directories, "
              f"{total / 2**30:.2f} GiB counted (shared blocks may overlap).")
        for path, before in volumes.values():
            space = f"{before / 2**30:.2f} GiB available"
            if apply:
                space += f" before, {shutil.disk_usage(path).free / 2**30:.2f} GiB after"
            print(f"Volume at {path}: {space}.")
        if not apply:
            print("A preview does not prove a checkout is idle. Stop builds and agents before using --yes.")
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
