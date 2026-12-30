"""Stage one cache beside its destination and publish it without replacement."""
from contextlib import contextmanager
import ctypes
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import uuid

from worktree_fs import directory, identity, open_child, relative_rmtree_supported, same_directory


RENAME_NOREPLACE = 1  # Linux renameat2
RENAME_EXCL = 4  # Darwin renameatx_np


def check(result):
    if result != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error))


def darwin_cloner(libc):
    clonefile = libc.fclonefileat
    clonefile.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]

    def clone(source, dest, excluded):
        with os.scandir(source) as entries:
            for entry in entries:
                name = entry.name
                if name in excluded:
                    continue
                info = entry.stat(follow_symlinks=False)
                if stat.S_ISLNK(info.st_mode):
                    os.symlink(os.readlink(name, dir_fd=source), name, dir_fd=dest)
                elif stat.S_ISDIR(info.st_mode):
                    os.mkdir(name, dir_fd=dest)
                    child = open_child(source, name)
                    try:
                        if identity(os.fstat(child)) != identity(info):
                            raise OSError(f"Source changed during clone: {name!r}")
                        copied = open_child(dest, name)
                        try:
                            clone(child, copied, ())
                        finally:
                            os.close(copied)
                    finally:
                        os.close(child)
                elif stat.S_ISREG(info.st_mode):
                    file = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=source)
                    try:
                        opened = os.fstat(file)
                        if not stat.S_ISREG(opened.st_mode) or identity(opened) != identity(info):
                            raise OSError(f"Source changed during clone: {name!r}")
                        check(clonefile(file, dest, os.fsencode(name), 0))
                    finally:
                        os.close(file)
                else:
                    raise OSError(f"Unsupported cache entry: {name!r}")
        info = os.fstat(source)
        os.fchmod(dest, stat.S_IMODE(info.st_mode))
        os.utime(dest, ns=(info.st_atime_ns, info.st_mtime_ns))

    return clone


def clone_linux(source, dest, excluded):
    src, dst = Path(f"/proc/self/fd/{source}"), Path(f"/proc/self/fd/{dest}")
    command = ["cp", "-a", "--reflink=always", "--"]
    if not excluded:
        subprocess.run([*command, f"{src}/.", f"{dst}/."], pass_fds=(source, dest), check=True)
        return
    # For _build/dev, do not even clone the non-primary Dialyzer cache or its lock.
    with os.scandir(source) as entries:
        for entry in entries:
            if entry.name not in excluded:
                subprocess.run([*command, src / entry.name, f"{dst}/."], pass_fds=(source, dest), check=True)
    shutil.copystat(src, dst)


def cloner_and_publisher():
    libc = ctypes.CDLL(None, use_errno=True)
    if sys.platform == "darwin":
        clone, rename, flags = darwin_cloner(libc), libc.renameatx_np, RENAME_EXCL
    elif sys.platform == "linux":
        clone, rename, flags = clone_linux, libc.renameat2, RENAME_NOREPLACE
    else:
        raise OSError("no clone-only support on this platform")
    rename.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]

    def publish(stage, parent, name):
        check(rename(stage, b"cache", parent, os.fsencode(name), flags))

    return clone, publish


def git_common_dir(checkout):
    result = subprocess.check_output(["git", "--no-optional-locks", "-C", checkout, "rev-parse",
                                      "--path-format=absolute", "--show-toplevel", "--git-common-dir"])
    root, _, common = result.rstrip(b"\n").partition(b"\n")
    if root != os.fsencode(checkout) or not common:
        raise OSError(f"Not a Git checkout: {checkout}")
    return common


def entry_identity(parent, name):
    return identity(os.stat(name, dir_fd=parent, follow_symlinks=False))


def make_stage_writable(folder):
    mode = stat.S_IMODE(os.fstat(folder).st_mode)
    if mode & stat.S_IRWXU != stat.S_IRWXU:
        os.fchmod(folder, mode | stat.S_IRWXU)
    with os.scandir(folder) as entries:
        for entry in entries:
            if entry.is_dir(follow_symlinks=False):
                child = open_child(folder, entry.name)
                try:
                    make_stage_writable(child)
                finally:
                    os.close(child)


@contextmanager
def staged_cache(parent):
    stage_name = f".minga-seed-{uuid.uuid4().hex}"
    os.mkdir(stage_name, mode=0o700, dir_fd=parent)
    stage = open_child(parent, stage_name)
    published = False
    try:
        os.mkdir("cache", dir_fd=stage)
        cache = open_child(stage, "cache")
        try:
            yield stage, cache
            published = True
        finally:
            os.close(cache)
    finally:
        try:
            staged = identity(os.fstat(stage))
            if entry_identity(parent, stage_name) == staged:
                if not published:
                    # Source permissions may have made staged directories read-only.
                    # Use a fresh enumeration handle: the pinned one predates the cloned entries.
                    scan = open_child(stage, ".")
                    try:
                        make_stage_writable(scan)
                    finally:
                        os.close(scan)
                if entry_identity(parent, stage_name) == staged:
                    shutil.rmtree(stage_name, dir_fd=parent)
        except FileNotFoundError:
            pass
        finally:
            os.close(stage)


def seed(source_checkout, checkout, rel, excluded):
    if not relative_rmtree_supported():
        raise OSError("descriptor-relative cache cleanup is unavailable")
    source = source_checkout / rel
    target = checkout / rel
    clone, publish = cloner_and_publisher()
    with directory(source) as (src, source_chain), directory(target.parent, create_below=checkout) as (parent, target_chain):
        if git_common_dir(source_checkout) != git_common_dir(checkout):
            raise OSError("Cache source and destination are not worktrees of the same repository")
        try:
            os.stat(target.name, dir_fd=parent, follow_symlinks=False)
        except FileNotFoundError:
            pass
        else:
            raise FileExistsError(target)
        with staged_cache(parent) as (stage, cache):
            clone(src, cache, excluded)
            if (not same_directory(source, source_chain) or not same_directory(target.parent, target_chain)
                    or entry_identity(stage, "cache") != identity(os.fstat(cache))):
                raise OSError("Cache source or destination changed during clone")
            publish(stage, parent, target.name)


def main():
    source, checkout, rel, *excluded = sys.argv[1:]
    try:
        seed(Path(source), Path(checkout), Path(rel), excluded)
    except (AttributeError, OSError, subprocess.CalledProcessError, ValueError) as error:
        sys.exit(f"Skipping cache seed {rel}: {error}")


if __name__ == "__main__":
    main()
