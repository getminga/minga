"""Local worktree and build-output cleanup for scripts/prune_worktrees."""
import argparse
from datetime import datetime
import filecmp
from functools import lru_cache
import json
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
ARTIFACT_OUTPUTS = OUTPUTS + (
    "_build/prod", "_build/storyboard", ".expert/indexes", "rust/proofs/fuzz/target", "rust/proofs/aeneas/trial/target",
    f"{LEAN_ROOT}/{LAKE_BUILD}", MATHLIB_BUILD,
    "macos/Packages/MingaProtocol/.build", "macos/Packages/MingaRustCore/.build",
    "macos/DerivedData/SDKStatCaches.noindex", "macos/DerivedData/SDKExplicitPrecompiledModules",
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


def linked_to_primary(path, primary):
    return (Path(os.fsdecode(git(path, "rev-parse", "--show-toplevel")).rstrip("\n")) == path
            and (path / os.fsdecode(git(path, "rev-parse", "--git-common-dir")).rstrip("\n")).resolve()
            == (primary / ".git").resolve())


def eligible(path, fields, primary, cwd):
    return (primary.parent / "minga-worktrees" in path.parents
            and path != primary and path != cwd and path not in cwd.parents
            and "branch" in fields and "locked" not in fields and "prunable" not in fields
            and path.is_dir() and path.resolve() == path and (path / ".git").is_file()
            and linked_to_primary(path, primary))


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


def looks_like_gitdir(path, casefold_git):
    if not casefold_git:
        return ((path / "commondir").is_file() or (
            (path / "objects").is_dir() and ((path / "refs").is_dir() or (path / "reftable").is_dir())))
    directories = set()
    for child in path.iterdir():
        name = child.name.casefold()
        if name == "commondir" and child.is_file():
            return True
        if name in ("objects", "refs", "reftable") and child.is_dir():
            directories.add(name)
    return "objects" in directories and bool(directories & {"refs", "reftable"})


def snapshot(folder, device, cutoff, *, artifact=False, casefold_git=False, administration=False):
    """Check file and directory modification times without following symlinks."""
    root = folder.lstat()
    if root.st_dev != device or (cutoff is not None and root.st_mtime_ns > cutoff):
        return None
    root_path = os.fspath(folder)
    pending = [root_path]
    blocks, newest = root.st_blocks, root.st_mtime_ns
    head_name = "head" if artifact or casefold_git else "HEAD"
    while pending:
        path = pending.pop()
        with os.scandir(path) as children:
            for child in children:
                info = child.stat(follow_symlinks=False)
                if info.st_dev != device or (cutoff is not None and info.st_mtime_ns > cutoff):
                    return None
                newest = max(newest, info.st_mtime_ns)
                blocks += info.st_blocks
                is_dir = stat.S_ISDIR(info.st_mode)
                name = child.name
                if not administration:
                    if casefold_git or (artifact and len(name) == 4):
                        name = name.casefold()
                    if name == ".git" and (artifact or path != root_path or is_dir):
                        return None
                    if name == head_name and looks_like_gitdir(Path(path), casefold_git):
                        return None
                if is_dir:
                    pending.append(child.path)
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

    state = snapshot(path, device, cutoff, artifact=True)
    return state if state is not None and artifact_git_allows(tree, rel) else None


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


def remove_artifact(tree, fields, primary, cwd, rel, cutoff, state, expected_chain, expected,
                    *, eligible_tree=eligible):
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
                registrations = dict(worktrees())
                if (not artifact_git_allows(tree, rel) or not eligible_tree(tree, fields, primary, cwd)
                        or registrations.get(tree) != fields or overlaps_checkout(path, tree, registrations)
                        or not same_directory(path.parent, chain)
                        or crosses_mount(tree, path)):
                    return False
                remove_open_output(parent, path.name, fd, approved, mount)
            finally:
                os.close(fd)
    except (FileNotFoundError, NotADirectoryError):
        return False
    return True


def artifacts(cutoff, apply, quiet, *, checkouts=None, exclude=(), idle_mode=False):
    if apply and sys.platform not in ("darwin", "linux"):
        sys.exit("Artifact cleanup requires descriptor-relative filesystem operations on macOS or Linux.")
    if checkouts is None:
        checkouts = dict(worktrees())
    primary = next(iter(checkouts))
    base = primary.parent / "minga-worktrees"
    cwd = Path.cwd()
    volume = base if base.is_dir() else primary.parent
    volumes = {volume.stat().st_dev: (volume, shutil.disk_usage(volume).free)}
    count = total = failed = 0
    candidates = []
    eligible_tree = idle_artifact_tree if idle_mode else eligible
    if not quiet and base.is_dir() and not base.is_symlink():
        for item in sorted(base.iterdir()):
            if item not in checkouts and item.is_dir():
                nested = sum(item in p.parents for p in checkouts)
                print(f"inspect {item.name!r}: unregistered directory ({nested} registered trees below), keeping")
    for tree, fields in checkouts.items():
        try:
            if tree in exclude:
                continue
            if idle_mode:
                registration = idle_registration(tree, fields, primary, cwd)
                if registration is None:
                    continue
            elif not eligible(tree, fields, primary, cwd):
                continue
            for rel in ARTIFACT_OUTPUTS:
                state = output_state(tree, rel, cutoff)
                if state is None:
                    continue
                if idle_mode and (tree in open_paths() or registration[0] in open_paths()):
                    break
                path = tree / rel
                if overlaps_checkout(path, tree, checkouts):
                    continue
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
                if not remove_artifact(tree, fields, primary, cwd, rel, cutoff, state, chain[:-1], chain[-1],
                                       eligible_tree=eligible_tree):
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
            path = tree / rel
            print(f"{action} {str(path.relative_to(base) if base in path.parents else path)!r} "
                  f"({state[2] / 2**20:.1f} MiB)")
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


@lru_cache(maxsize=1)
def open_paths():
    # Artifact removal holds open directory descriptors of its own.
    result = subprocess.run(["lsof", "-nP", "-w", "-p", f"^{os.getpid()}", "-F0fn"],
                           stdout=subprocess.PIPE, check=True)
    paths = set()
    for field in result.stdout.split(b"\0"):
        if field.startswith(b"\n"):
            field = field[1:]
        if not field.startswith(b"n/"):
            continue
        # Repeated descriptors and siblings share ancestors. Stop at the
        # first known ancestor instead of decoding and walking it again.
        path = field[1:]
        while path not in paths:
            paths.add(path)
            parent = os.path.dirname(path)
            if parent == path:
                break
            path = parent
    if not paths:
        raise OSError("lsof returned no open paths; cannot verify worktree activity")
    return {Path(os.fsdecode(path)) for path in paths}


def directory_id(path):
    try:
        return identity(path.stat())
    except (FileNotFoundError, NotADirectoryError):
        return None


@lru_cache(maxsize=1)
def current_directory_ids(cwd, primary):
    return {directory_id(path) for path in (primary, cwd, *cwd.parents)}


def overlaps_checkout(path, owner, registrations):
    """Keep outputs that contain, or belong to, a different registered checkout."""
    output = directory_id(path)
    ancestors = {directory_id(parent) for parent in path.parents}
    owner_ancestors = {directory_id(parent) for parent in owner.parents}
    for other in registrations:
        if other == owner:
            continue
        if path == other or path in other.parents or (other in path.parents and other not in owner.parents):
            return True
        other_id = directory_id(other)
        if other_id is not None and (output == other_id
                or (other_id in ancestors and other_id not in owner_ancestors)
                or (output is not None and any(directory_id(parent) == output for parent in other.parents))):
            return True
    return False


def plain_lsof_path(path):
    # lsof display-escapes some names even in NUL mode. A literal, printable
    # ASCII prefix can still be matched when a filename below it is escaped.
    name = os.fsencode(path)
    return all(32 <= byte < 127 and byte not in (ord("\\"), ord("^")) for byte in name)


def idle_registration(tree, fields, primary, cwd):
    if (tree == primary or tree == cwd or tree in cwd.parents or tree.resolve() != tree
            or directory_id(tree) in current_directory_ids(cwd, primary) or not plain_lsof_path(tree)
            or "locked" in fields or "prunable" in fields):
        return None
    marker_path = tree / ".git"
    marker = regular_file_info(marker_path)
    if marker is None:
        return None
    prefix, _, link = marker_path.read_bytes().rstrip(b"\n").partition(b": ")
    if prefix != b"gitdir" or not link:
        return None
    admin = (tree / os.fsdecode(link)).resolve()
    backlink_path = admin / "gitdir"
    backlink = regular_file_info(backlink_path)
    if (admin.parent != primary / ".git/worktrees" or backlink is None or not plain_lsof_path(admin)
            or (admin / os.fsdecode(backlink_path.read_bytes()).rstrip("\n")).resolve() != marker_path):
        return None
    return admin, file_identity(marker), file_identity(backlink)


def idle_artifact_tree(tree, fields, primary, cwd):
    registration = idle_registration(tree, fields, primary, cwd)
    open_paths.cache_clear()
    return registration is not None and tree not in open_paths() and registration[0] not in open_paths()


def operation_in_progress(tree, admin, reftable):
    if git_operation_in_progress(admin):
        return True
    if reftable:
        for ref in ("CHERRY_PICK_HEAD", "REVERT_HEAD"):
            result = subprocess.run(["git", "-C", tree, "rev-parse", "--verify", "--quiet", ref],
                                    stdout=subprocess.DEVNULL)
            if result.returncode == 0:
                return True
            if result.returncode != 1:
                result.check_returncode()
    return False


def stale_state(tree, admin, cutoff, reftable):
    if operation_in_progress(tree, admin, reftable) or crosses_mount(tree, tree) or crosses_mount(admin, admin):
        return None
    # Git metadata is small and records checkout and commit activity even when the files are unchanged.
    metadata = snapshot(admin, admin.stat().st_dev, cutoff, administration=True)
    if metadata is None:
        return None
    checkout = snapshot(tree, tree.stat().st_dev, cutoff, casefold_git=True)
    return (checkout, metadata) if checkout else None


def idle_cleanup(cutoff, apply, quiet):
    checkouts = dict(worktrees())
    primary = next(iter(checkouts))
    cwd = Path.cwd()
    excluded = set()
    candidates = []
    reftable = git(primary, "rev-parse", "--show-ref-format").strip() == b"reftable"
    failed = 0
    for tree, fields in checkouts.items():
        try:
            registration = idle_registration(tree, fields, primary, cwd)
            if registration is None:
                continue
            admin = registration[0]
            state = stale_state(tree, admin, cutoff, reftable)
            if (state is not None and not overlaps_checkout(tree, tree, checkouts)
                    and tree not in open_paths() and admin not in open_paths()):
                candidates.append((tree, fields, registration, state))
        except (OSError, subprocess.CalledProcessError) as error:
            print(f"failed  {tree}: {error}", file=sys.stderr)
            failed += 1

    for tree, fields, registration, state in candidates:
        try:
            if apply:
                admin = registration[0]
                if "detached" in fields:
                    head = fields["HEAD"]
                    git(primary, "-c", f"core.hooksPath={os.devnull}",
                        "update-ref", f"refs/minga-prune-retained/{head}", head)
                current = dict(worktrees())
                open_paths.cache_clear()
                if (current.get(tree) != fields or overlaps_checkout(tree, tree, current)
                        or idle_registration(tree, fields, primary, cwd) != registration
                        or stale_state(tree, admin, cutoff, reftable) != state
                        or tree in open_paths() or admin in open_paths()
                        or idle_registration(tree, fields, primary, cwd) != registration):
                    print(f"keep    {tree}: changed or became active during cleanup")
                    continue
                git(primary, "worktree", "remove", "--force", "--", tree)
            excluded.add(tree)
            if apply or not quiet:
                print(f"{'removed' if apply else 'would remove'} worktree {str(tree)!r}")
        except (OSError, subprocess.CalledProcessError) as error:
            print(f"failed  {tree}: {error}", file=sys.stderr)
            failed += 1
    if not quiet or excluded:
        print(f"{'Removed' if apply else 'Dry run:'} {len(excluded)} idle worktrees.")
    output_status = artifacts(cutoff, apply, quiet, checkouts=checkouts, exclude=excluded, idle_mode=True)
    return int(failed != 0 or output_status != 0)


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


def git_operation_in_progress(gitdir):
    return any((gitdir / item).exists() for item in (
        "rebase-merge", "rebase-apply", "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD",
        "BISECT_START", "sequencer", "index.lock"))


def whole_tree_keep_reason(tree, primary, cutoff=None, *, git_config=(), casefold_git=False):
    # A clean status can hide assume-unchanged and skip-worktree edits.
    if any(entry and entry[:1] != b"H"
           for entry in git(tree, *git_config, "ls-files", "-v", "-z").split(b"\0")):
        return "index flags may hide local edits"
    if crosses_mount(tree, tree):
        return "checkout contains or is a mount point"
    if snapshot(tree, tree.stat().st_dev, cutoff, casefold_git=casefold_git) is None:
        unsafe = "nested repository, mount or special file"
        return unsafe if cutoff is None else f"recent activity, {unsafe}"
    # Git worktree remove also discards ignored files. Protect local configuration
    # and any dependency that cannot be reconstructed from the primary checkout.
    ignored = git(tree, *git_config, "ls-files", "-z", "--others", "--ignored", "--exclude-standard")
    roots = tuple(p + "/" for p in OUTPUTS)
    for name in filter(None, os.fsdecode(ignored).split("\0")):
        if not name.startswith(roots) and not duplicate_dependency(primary, tree, name):
            return f"protected ignored file {name!r}"
    return None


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
    if git_operation_in_progress(gitdir):
        return "Git operation in progress"
    if (gitdir / "HEAD").stat().st_mtime_ns > cutoff:
        return "recent checkout"
    if not recheck and not landed(tree, primary, head):
        return "merging HEAD would change origin/main"
    reason = whole_tree_keep_reason(tree, primary, cutoff)
    if reason:
        return reason
    if recheck and crosses_mount(tree, tree):
        return "checkout contains or is a mount point"
    return None


class KeepWorktree(Exception):
    """The exact checkout does not qualify for removal."""


def file_identity(info):
    return info.st_dev, info.st_ino, info.st_ctime_ns


def regular_file_info(path):
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    return info if stat.S_ISREG(info.st_mode) else None


def verify_registration(registration, marker, backlink):
    if (marker is None or backlink is None
            or f"{marker.st_dev}:{marker.st_ino}:{backlink.st_dev}:{backlink.st_ino}" != registration):
        raise KeepWorktree("worktree registration differs from --expected-registration")


def exact_candidate(path, head, cwd, registration):
    trees = dict(worktrees())
    primary = next(iter(trees), None)
    if (primary is None or trees[primary].get("branch") != "refs/heads/main"
            or not (cwd == primary or primary in cwd.parents)):
        raise KeepWorktree("run from the primary main checkout")
    base = primary.parent / "minga-worktrees"
    tree = Path(os.path.normpath(path))
    if base not in tree.parents or path.resolve() != tree:
        raise KeepWorktree("path must resolve canonically under the managed minga-worktrees directory")
    if any(other in tree.parents or tree in other.parents for other in trees):
        raise KeepWorktree("path overlaps another registered worktree")

    fields = trees.get(tree)
    try:
        info = tree.lstat()
    except FileNotFoundError:
        if fields is None:
            return None
        raise KeepWorktree("checkout directory is missing but still registered") from None
    if fields is None:
        raise KeepWorktree("path exists but is not a registered worktree")
    if "locked" in fields:
        raise KeepWorktree("worktree is locked")
    if not fields.get("branch", "").startswith("refs/heads/") or "prunable" in fields:
        raise KeepWorktree("worktree has no checked-out local branch or is marked prunable")
    if fields.get("HEAD") != head:
        raise KeepWorktree("checked-out HEAD differs from --expected-head")
    if not stat.S_ISDIR(info.st_mode):
        raise KeepWorktree("path is not a linked worktree directory")
    marker = tree / ".git"
    marker_info = regular_file_info(marker)
    if marker_info is None:
        raise KeepWorktree("path is not a linked worktree directory")
    gitdir = Path(os.fsdecode(git(tree, "rev-parse", "--absolute-git-dir"))[:-1])
    common = primary / ".git"
    if gitdir.parent != common / "worktrees" or gitdir.resolve() != gitdir or not gitdir.is_dir():
        raise KeepWorktree("linked worktree or Git registration does not match the path")
    backlink = gitdir / "gitdir"
    backlink_info = regular_file_info(backlink)
    if (backlink_info is None
            or (gitdir / os.fsdecode(backlink.read_bytes()).rstrip("\n")).resolve() != marker
            or not linked_to_primary(tree, primary)):
        raise KeepWorktree("linked worktree or Git registration does not match the path")
    if registration:
        verify_registration(registration, marker_info, backlink_info)
    if git(tree, "rev-parse", "--verify", "HEAD").strip() != head.encode():
        raise KeepWorktree("checked-out HEAD differs from --expected-head")
    ref_format = git(tree, "rev-parse", "--show-ref-format").strip()
    if ref_format == b"reftable":
        raise KeepWorktree("cannot safely verify the HEAD reflog with reftable ref storage")
    # Git versions before reftable echo the unknown option.
    if ref_format not in (b"files", b"--show-ref-format"):
        raise ValueError("could not verify Git ref storage format")
    if git_operation_in_progress(gitdir):
        raise KeepWorktree("Git operation in progress")
    return (primary, tree, gitdir, fields, file_identity(info), file_identity(marker_info),
            file_identity(gitdir.lstat()), file_identity(backlink_info))


def full_oid(value):
    return re.fullmatch(r"(?:[0-9a-f]{40}|[0-9a-f]{64})", value) is not None


def verify_merged_pr(number, head):
    result = subprocess.run(
        ["gh", "pr", "view", str(number), "--repo", "github.com/getminga/minga",
         "--json", "number,state,baseRefName,headRefOid,mergedAt"],
        check=True, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
    )
    pr = json.loads(result.stdout)
    if (not isinstance(pr, dict) or type(pr.get("number")) is not int or pr["number"] != number
            or pr.get("state") not in ("OPEN", "CLOSED", "MERGED")
            or not isinstance(pr.get("baseRefName"), str) or not pr["baseRefName"]
            or not isinstance(pr.get("headRefOid"), str) or not full_oid(pr["headRefOid"])):
        raise ValueError(f"PR #{number} response did not verify its identity, state, base and head")
    if pr["state"] != "MERGED":
        raise KeepWorktree(f"PR #{number} is not merged")
    merged_at = pr.get("mergedAt")
    if not isinstance(merged_at, str):
        raise ValueError(f"PR #{number} has no verified merge timestamp")
    datetime.strptime(merged_at, "%Y-%m-%dT%H:%M:%SZ")
    if pr["baseRefName"] != "main":
        raise KeepWorktree(f"PR #{number} did not merge into main")
    if pr["headRefOid"] != head:
        raise KeepWorktree(f"PR #{number} head differs from --expected-head")


def exact_git_config(tree):
    # Both status and the status started by worktree remove must compare without
    # running configured programs. This also permits unrelated global LFS config.
    config = ["--no-replace-objects", "-c", "core.fsmonitor=false",
              "-c", "core.untrackedCache=false", "-c", "core.filemode=true"]
    filters = subprocess.run(
        ["git", "-C", tree, "config", "--null", "--name-only", "--get-regexp",
         r"^filter\..*\.(clean|process|smudge)$"], stdout=subprocess.PIPE,
    )
    if filters.returncode == 1:
        return config  # Nothing matches Git's config query.
    filters.check_returncode()
    names = {os.fsdecode(key).rpartition(".")[0] for key in filters.stdout.split(b"\0") if key}
    for name in sorted(names):
        # Git splits each -c argument at the first equals sign.
        if "=" in name:
            raise ValueError("cannot safely override a Git filter name containing '='")
        config.extend(("-c", f"{name}.clean=", "-c", f"{name}.process=", "-c", f"{name}.smudge=",
                       "-c", f"{name}.required=false"))
    return config


def original_head_is_retained(tree, original, head, git_config):
    # A newly created worktree can already have ORIG_HEAD. Discard its name
    # only if the branch we're retaining really contains that exact commit.
    if not full_oid(original):
        return False
    commit = subprocess.run(
        ["git", "-C", tree, *git_config, "rev-parse", "--verify", "--quiet", original + "^{commit}"],
        stdout=subprocess.PIPE,
    )
    if commit.returncode != 0 or commit.stdout.strip() != original.encode():
        return False
    ancestry = subprocess.run(
        ["git", "-C", tree, *git_config, "merge-base", "--is-ancestor", original, head],
        env=dict(os.environ, GIT_GRAFT_FILE=os.devnull),
    )
    return ancestry.returncode == 0


def exact_admin_files(gitdir):
    # Worktree removal also deletes the linked Git directory. Unlike the
    # shared Git directory, only these specific entries can be discarded.
    required = {"HEAD", "index", "gitdir", "commondir"}
    allowed = required | {"ORIG_HEAD", "COMMIT_EDITMSG"}
    device = gitdir.stat().st_dev
    files = set()
    pending = [gitdir]
    while pending:
        for entry in pending.pop().iterdir():
            rel = entry.relative_to(gitdir).as_posix()
            info = entry.lstat()
            if info.st_dev != device:
                raise KeepWorktree("checkout Git metadata crosses a filesystem boundary")
            if rel in ("refs", "logs") and stat.S_ISDIR(info.st_mode):
                pending.append(entry)
            elif (rel in allowed or rel == "logs/HEAD") and stat.S_ISREG(info.st_mode):
                files.add(rel)
            else:
                raise KeepWorktree(f"unexpected Git worktree metadata {rel!r}")
    if not required <= files:
        raise KeepWorktree("required Git worktree metadata is missing")
    return files


def reflog_git(tree, git_config, *args, input=None):
    result = subprocess.run(
        ["git", "--no-optional-locks", "-C", tree, *git_config, "-c", "advice.graftFileDeprecated=false", *args],
        input=input, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        env=dict(os.environ, GIT_GRAFT_FILE=os.devnull, GIT_NO_LAZY_FETCH="1"),
    )
    if result.returncode or result.stderr:
        detail = os.fsdecode(result.stderr).strip() or f"Git exited {result.returncode}"
        raise ValueError(f"could not verify reflog history: {detail}")
    return result.stdout


def loose_head_reflog(log, oid_length):
    # Git's reflog show prints only each entry's new OID. The old OID,
    # including the oldest entry's old OID, can also be a recovery root.
    endpoints = re.compile(rb"([0-9a-f]{%d}) ([0-9a-f]{%d}) " % (oid_length, oid_length))
    commits = set()
    with log.open("rb") as entries:
        for line in entries:
            entry = endpoints.match(line)
            if entry is None or not line.endswith(b"\n"):
                raise ValueError("could not verify malformed HEAD reflog entry")
            commits.update(entry.groups())
    commits.discard(b"0" * oid_length)
    return commits


def verify_head_reflog(primary, tree, log, head, git_config):
    commits = loose_head_reflog(log, len(head))
    if not commits:
        return
    roots = b"\n".join(commits) + b"\n"
    types = reflog_git(tree, git_config, "cat-file", "--batch-check=%(objecttype)", input=roots)
    if types != b"commit\n" * len(commits):
        raise ValueError("could not verify commits in HEAD reflog")
    # Use the primary checkout so --reflog does not accidentally count
    # the target's own log as retained. OIDs from stdin are positive roots.
    lost = reflog_git(primary, git_config, "rev-list", "--single-worktree", "--max-count=1",
                      "--not", "--all", "--reflog", "--stdin", input=roots)
    if lost:
        raise KeepWorktree(f"checkout HEAD reflog is the only verified recovery for {lost.decode().strip()}")


def exact_mounts(base, tree, gitdir):
    admin = gitdir.parent
    return (crosses_mount(base, tree) or crosses_mount(admin, gitdir)
            or gitdir.stat().st_dev != admin.stat().st_dev)


def verify_exact_tree(primary, tree, gitdir, head, git_config):
    if exact_mounts(primary.parent / "minga-worktrees", tree, gitdir):
        raise KeepWorktree("checkout or its Git metadata has an unsafe filesystem boundary")
    files = exact_admin_files(gitdir)
    if "ORIG_HEAD" in files:
        with (gitdir / "ORIG_HEAD").open("rb") as ref:
            value = ref.read(66)
        original = os.fsdecode(value[:-1] if value.endswith(b"\n") else value)
        if not original_head_is_retained(tree, original, head, git_config):
            raise KeepWorktree("ORIG_HEAD is not a verified commit in the retained branch history")
    if "logs/HEAD" in files:
        verify_head_reflog(primary, tree, gitdir / "logs/HEAD", head, git_config)
    if "COMMIT_EDITMSG" in files:
        draft_path = gitdir / "COMMIT_EDITMSG"
        draft = draft_path.read_bytes()
        # Git can also resolve the raw file as a root ref.
        if re.match(rb"(?:ref:|[0-9a-fA-F]{%d}(?:\s|\0|$))" % len(head), draft):
            raise KeepWorktree("COMMIT_EDITMSG could be a worktree ref")
        commit = git(tree, *git_config, "cat-file", "commit", head)
        _, separator, message = commit.partition(b"\n\n")
        if not separator:
            raise ValueError("could not verify retained commit message")
        if draft != message:
            raise KeepWorktree("COMMIT_EDITMSG differs from the retained commit message; "
                               f"inspect {str(draft_path)!r} and save it elsewhere or remove it before retrying")
    reason = whole_tree_keep_reason(tree, primary, git_config=git_config, casefold_git=True)
    if reason:
        raise KeepWorktree(reason)


def exact_retirement(path, pr, head, registration, dry_run):
    if (not re.fullmatch(r"[1-9][0-9]{0,9}", pr) or int(pr) > 2147483647
            or not full_oid(head)):
        print("--pr requires a positive PR number and --expected-head a full lowercase Git object ID.",
              file=sys.stderr)
        return 64
    if registration:
        if not re.fullmatch(r"[0-9]+:0*[1-9][0-9]*:[0-9]+:0*[1-9][0-9]*", registration):
            print("--expected-registration requires MARKER_DEV:MARKER_INO:BACKLINK_DEV:BACKLINK_INO "
                  "in decimal, with positive inode numbers.", file=sys.stderr)
            return 64
        registration = ":".join(part.lstrip("0") or "0" for part in registration.split(":"))
    number = int(pr)
    try:
        if any(key in os.environ for key in (
                "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE",
                "GIT_CONFIG", "GIT_CONFIG_COUNT", "GIT_CONFIG_PARAMETERS")):
            raise ValueError("Git worktree, index or command configuration is overridden")
        cwd = Path.cwd()
        target = cwd / path
        candidate = exact_candidate(target, head, cwd, registration)
        if candidate is None:
            print("already-absent: no checkout or registration at the requested path")
            return 0

        verify_merged_pr(number, head)
        if exact_candidate(target, head, cwd, registration) != candidate:
            raise KeepWorktree("checkout identity changed during verification")
        primary, tree, gitdir, *_ = candidate
        safe_config = exact_git_config(tree)
        verify_exact_tree(primary, tree, gitdir, head, safe_config)
        if git(tree, *safe_config, "status", "--porcelain=v1", "-z", "--untracked-files=all",
               "--ignore-submodules=none"):
            raise KeepWorktree("checkout has uncommitted or untracked files")
        if exact_candidate(target, head, cwd, registration) != candidate:
            raise KeepWorktree("checkout identity changed during verification")
        safe_config = exact_git_config(tree)
        verify_exact_tree(primary, tree, gitdir, head, safe_config)
        if exact_git_config(tree) != safe_config:
            raise KeepWorktree("Git filter configuration changed during verification")
        if exact_mounts(primary.parent / "minga-worktrees", tree, gitdir):
            raise KeepWorktree("checkout or its Git metadata has an unsafe filesystem boundary")
        if registration:
            # Git removes by path, not inode. Recheck after the final scan,
            # before reporting success or handing the path to Git.
            verify_registration(registration, regular_file_info(tree / ".git"),
                                regular_file_info(gitdir / "gitdir"))
        if not dry_run:
            try:
                git(primary, *safe_config, "worktree", "remove", "--", tree)
            except subprocess.CalledProcessError:
                if "locked" in dict(worktrees()).get(tree, {}):
                    raise KeepWorktree("worktree is locked") from None
                raise
        action = "would-remove" if dry_run else "removed"
        print(f"{action}: {str(tree)!r} matches merged PR #{number}")
        return 0
    except KeepWorktree as error:
        print(f"kept: {error}")
        return 3
    except (OSError, RuntimeError, ValueError, subprocess.CalledProcessError) as error:
        print(f"verification-failed: {error}")
        return 1


if __name__ == "__main__":
    if sys.argv[1] == "merged-worktree":
        path, pr, head, registration, dry_run = sys.argv[2:]
        sys.exit(exact_retirement(path, pr, head, registration, dry_run == "1"))
    if any(os.environ.get(key) for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE")):
        sys.exit("Refusing cleanup with an overridden Git worktree or index.")
    mode, days, *args = sys.argv[1:]
    if mode in ("default", "artifacts"):
        parser = argparse.ArgumentParser(allow_abbrev=False)
        parser.add_argument("--yes", action="store_true")
        parser.add_argument("--quiet", action="store_true")
        options = parser.parse_args(args)
        cutoff = time.time_ns() - int(days) * 3600 * 10**9
        if mode == "default" and options.yes and sys.platform not in ("darwin", "linux"):
            sys.exit("Idle cleanup is supported on macOS and Linux only.")
        cleanup = idle_cleanup if mode == "default" else artifacts
        sys.exit(cleanup(cutoff, options.yes, options.quiet))
    tree, branch, head, cwd = args
    try:
        reason = keep_reason(Path(tree), branch, head, int(days), Path(cwd), mode == "recheck")
    except (OSError, subprocess.CalledProcessError) as error:
        sys.exit(f"could not verify integration: {error}")
    if reason:
        print(reason)
        sys.exit(3)
