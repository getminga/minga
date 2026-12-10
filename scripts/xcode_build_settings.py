"""Shared xcodebuild and xcodegen settings for local macOS builds.

Keeps local Debug, unit-test, preview, and Storyboard builds aligned on build
settings so they share `macos/DerivedData` and Xcode's content-addressed
compilation cache instead of triggering duplicate cold builds, and caps
concurrent compile jobs on heterogeneous Apple Silicon Macs to avoid thermal
throttling.

Environment overrides:
- MINGA_XCODE_CAS_DIR: path for Xcode's compilation CAS. Set to `0`, `off`,
  `false`, `no`, or empty to disable local CAS injection. Defaults to
  `${XDG_CACHE_HOME:-$HOME/.cache}/minga/xcode-cas` outside CI when
  `XCODE_XCCONFIG_FILE` is not set.
- MINGA_XCODE_CAS_LIMIT: CAS size cap passed to `COMPILATION_CACHE_LIMIT_SIZE`
  (default `4G`).
- MINGA_XCODEBUILD_JOBS: max concurrent build tasks passed to `xcodebuild -jobs`.
  Set to `0`, `auto`, `unlimited`, `off`, or empty to let Xcode choose. Defaults
  outside CI to the number of performance cores (`hw.perflevel0.physicalcpu`)
  when a Mac has both performance and efficiency cores.
- MINGA_XCODEBUILD_LOCK: path for the machine-wide `xcodebuild` lockfile used
  to serialize concurrent builds across worktrees on fanless Macs. Set to `0`,
  `off`, `false`, `no`, or empty to disable. Defaults outside CI to
  `${XDG_CACHE_HOME:-$HOME/.cache}/minga/xcodebuild.lock`.
"""

from __future__ import annotations

from contextlib import contextmanager
import fcntl
import os
from pathlib import Path
import subprocess
import sys


BASE_BUILD_SETTINGS = ("CODE_SIGNING_ALLOWED=NO", "COMPILER_INDEX_STORE_ENABLE=NO")
DEFAULT_CAS_LIMIT = "4G"
_FALSY = frozenset({"", "0", "false", "no", "off"})
_TRUTHY = frozenset({"1", "true", "yes", "on"})
_UNLIMITED_JOBS = frozenset({"", "0", "auto", "unlimited", "off"})


def _is_ci(env):
    value = env.get("CI")
    if value is None:
        return False
    return value.strip().lower() not in _FALSY


def _cache_root(env):
    xdg_cache = env.get("XDG_CACHE_HOME", "").strip()
    return Path(xdg_cache).expanduser() if xdg_cache else Path.home() / ".cache"


def _default_cas_dir(env):
    return _cache_root(env) / "minga" / "xcode-cas"


def lock_path(env=None):
    """Return the shared xcodebuild lockfile path, or None when disabled / in CI."""
    env = os.environ if env is None else env
    if "MINGA_XCODEBUILD_LOCK" in env:
        raw = env["MINGA_XCODEBUILD_LOCK"].strip()
        lowered = raw.lower()
        if lowered in _FALSY:
            return None
        if lowered in _TRUTHY:
            return _cache_root(env) / "minga" / "xcodebuild.lock"
        return Path(raw).expanduser()
    if _is_ci(env):
        return None
    return _cache_root(env) / "minga" / "xcodebuild.lock"


@contextmanager
def xcodebuild_lock(env=None, *, stream=None):
    """Serialize concurrent xcodebuild invocations across worktrees with flock."""
    path = lock_path(env)
    if path is None:
        yield None
        return

    path.parent.mkdir(parents=True, exist_ok=True)
    err = sys.stderr if stream is None else stream
    with path.open("a+") as handle:
        try:
            fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print(f"Waiting for another xcodebuild to finish ({path})...", file=err, flush=True)
            fcntl.flock(handle.fileno(), fcntl.LOCK_EX)
        try:
            yield path
        finally:
            fcntl.flock(handle.fileno(), fcntl.LOCK_UN)


def local_cache_settings(env=None, *, create_dir=True):
    """Return Xcode CAS build settings for local builds, or [] in CI / opt-out."""
    env = os.environ if env is None else env
    if "MINGA_XCODE_CAS_DIR" in env:
        raw = env["MINGA_XCODE_CAS_DIR"].strip()
        if raw.lower() in _FALSY:
            return []
        cas_dir = Path(raw).expanduser()
    elif env.get("XCODE_XCCONFIG_FILE", "").strip() or _is_ci(env):
        return []
    else:
        cas_dir = _default_cas_dir(env)

    if create_dir:
        cas_dir.mkdir(parents=True, exist_ok=True)

    limit = env.get("MINGA_XCODE_CAS_LIMIT", "").strip() or DEFAULT_CAS_LIMIT
    return [
        "COMPILATION_CACHE_ENABLE_CACHING=YES",
        f"COMPILATION_CACHE_CAS_PATH={cas_dir}",
        "COMPILATION_CACHE_KEEP_CAS_DIRECTORY=YES",
        f"COMPILATION_CACHE_LIMIT_SIZE={limit}",
    ]


def _sysctl_int(name):
    try:
        result = subprocess.run(
            ["sysctl", "-n", name],
            capture_output=True,
            text=True,
            check=False,
        )
    except OSError:
        return None
    if result.returncode != 0:
        return None
    try:
        value = int(result.stdout.strip())
    except ValueError:
        return None
    return value if value > 0 else None


def job_limit_args(env=None, *, perf_cores=None, total_cores=None, platform=None):
    """Return `['-jobs', N]` for local builds when configured or on P+E Apple Silicon."""
    env = os.environ if env is None else env
    if "MINGA_XCODEBUILD_JOBS" in env:
        raw = env["MINGA_XCODEBUILD_JOBS"].strip()
        if raw.lower() in _UNLIMITED_JOBS:
            return []
        try:
            jobs = int(raw)
        except ValueError as error:
            raise ValueError(
                f"MINGA_XCODEBUILD_JOBS must be a positive integer or 'auto', got {raw!r}"
            ) from error
        if jobs <= 0:
            raise ValueError(
                f"MINGA_XCODEBUILD_JOBS must be a positive integer or 'auto', got {raw!r}"
            )
        return ["-jobs", str(jobs)]

    if _is_ci(env):
        return []

    current_platform = sys.platform if platform is None else platform
    if current_platform != "darwin":
        return []

    if perf_cores is None:
        perf_cores = _sysctl_int("hw.perflevel0.physicalcpu")
    if total_cores is None:
        total_cores = _sysctl_int("hw.ncpu")

    if perf_cores and total_cores and perf_cores < total_cores:
        return ["-jobs", str(perf_cores)]
    return []


def xcodegen_args(macos_dir):
    """Return xcodegen args, using its cache when Minga.xcodeproj already exists."""
    command = ["xcodegen", "generate", "--quiet"]
    if (Path(macos_dir) / "Minga.xcodeproj" / "project.pbxproj").is_file():
        command.append("--use-cache")
    return command
