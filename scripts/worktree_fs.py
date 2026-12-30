"""Descriptor-relative directory walks for worktree cache operations."""
from contextlib import contextmanager, ExitStack
import os
from pathlib import Path
import shutil
import sys


def identity(info):
    return info.st_dev, info.st_ino


def open_child(parent, name):
    return os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)


@contextmanager
def directory(path, create_below=None):
    """Pin each component of an absolute path, optionally making dirs below a pinned root."""
    if not path.is_absolute() or ".." in path.parts:
        raise ValueError(f"Non-canonical directory: {path}")
    with ExitStack() as opened:
        fd = open_child(None, path.anchor)
        opened.callback(os.close, fd)
        chain = [identity(os.fstat(fd))]
        current = Path(path.anchor)
        for name in path.parts[1:]:
            if create_below is not None and (current == create_below or create_below in current.parents):
                try:
                    os.mkdir(name, dir_fd=fd)
                except FileExistsError:
                    pass
            fd = open_child(fd, name)
            opened.callback(os.close, fd)
            chain.append(identity(os.fstat(fd)))
            current /= name
        yield fd, tuple(chain)


def same_directory(path, expected):
    try:
        with directory(path) as (_, chain):
            return chain == expected
    except (FileNotFoundError, NotADirectoryError):
        return False


def relative_rmtree_supported():
    return sys.version_info >= (3, 11) and shutil.rmtree.avoids_symlink_attacks
