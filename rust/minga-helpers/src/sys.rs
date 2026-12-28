//! Tightly scoped POSIX `libc` FFI wrappers shared by the Minga helper binaries.

use std::ffi::{CStr, CString};
use std::io;
use std::os::fd::{AsRawFd, BorrowedFd, FromRawFd, OwnedFd, RawFd};
use std::ptr;

/// Standard input file descriptor.
pub const STDIN_FD: RawFd = libc::STDIN_FILENO;
/// Standard output file descriptor.
pub const STDOUT_FD: RawFd = libc::STDOUT_FILENO;
/// Standard error file descriptor.
pub const STDERR_FD: RawFd = libc::STDERR_FILENO;

/// Outcome of a `fork()` call.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ForkResult {
    /// Execution continues in the newly created child process.
    Child,
    /// Execution continues in the parent process with the child's PID.
    Parent(libc::pid_t),
}

/// Decoded `waitpid` status.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct WaitStatus(libc::c_int);

impl WaitStatus {
    /// Returns `true` if the process terminated normally via `exit` or `_exit`.
    #[must_use]
    pub fn if_exited(self) -> bool {
        libc::WIFEXITED(self.0)
    }

    /// Returns the 8-bit exit code when `if_exited()` is `true`.
    #[must_use]
    pub fn exit_status(self) -> i32 {
        libc::WEXITSTATUS(self.0)
    }

    /// Returns `true` if the process was terminated by a signal.
    #[must_use]
    pub fn if_signaled(self) -> bool {
        libc::WIFSIGNALED(self.0)
    }

    /// Returns the terminating signal number when `if_signaled()` is `true`.
    #[must_use]
    pub fn term_sig(self) -> i32 {
        libc::WTERMSIG(self.0)
    }

    /// Converts the wait status to the conventional shell exit code (`code` or `128 + sig`).
    #[must_use]
    pub fn shell_exit_code(self) -> u8 {
        if self.if_exited() {
            (self.exit_status() & 0xff) as u8
        } else {
            128u8.saturating_add((self.term_sig() & 0x7f) as u8)
        }
    }
}

/// Process state event reported by `waitid`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WaitIdEvent {
    /// Process exited normally with the given status.
    Exited(i32),
    /// Process was killed or dumped core by the given signal.
    Signalled(i32),
    /// Process was stopped or traced by the given signal.
    Stopped(i32),
}

#[allow(unsafe_code)]
fn environ_ptr() -> *const *const libc::c_char {
    unsafe extern "C" {
        static environ: *const *const libc::c_char;
    }
    // SAFETY: `environ` is the process-wide C environment array maintained by libc.
    unsafe { environ }
}

/// Creates a pipe and returns `(read_end, write_end)`.
#[allow(unsafe_code)]
pub fn pipe_fds() -> io::Result<(OwnedFd, OwnedFd)> {
    let mut fds = [-1 as libc::c_int; 2];
    // SAFETY: `fds` points to a valid 2-element array of `c_int`.
    if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: `pipe` succeeded and returned two newly opened file descriptors.
    let read_fd = unsafe { OwnedFd::from_raw_fd(fds[0]) };
    // SAFETY: `pipe` succeeded and returned two newly opened file descriptors.
    let write_fd = unsafe { OwnedFd::from_raw_fd(fds[1]) };
    Ok((read_fd, write_fd))
}

/// Creates a pipe with `FD_CLOEXEC` set on both ends.
pub fn pipe_cloexec() -> io::Result<(OwnedFd, OwnedFd)> {
    let (read_fd, write_fd) = pipe_fds()?;
    set_cloexec(read_fd.as_raw_fd())?;
    set_cloexec(write_fd.as_raw_fd())?;
    Ok((read_fd, write_fd))
}

/// Sets `O_NONBLOCK` on `fd` while preserving its existing status flags.
#[allow(unsafe_code)]
pub fn set_nonblocking(fd: RawFd) -> io::Result<()> {
    // SAFETY: `fcntl(F_GETFL)` reads the flags for `fd` with no pointer arguments.
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
    if flags < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: `fcntl(F_SETFL)` updates the file status flags on `fd`.
    if unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// Sets `FD_CLOEXEC` on `fd`.
#[allow(unsafe_code)]
pub fn set_cloexec(fd: RawFd) -> io::Result<()> {
    // SAFETY: `fcntl(F_SETFD)` sets the descriptor flags on `fd`.
    if unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// Opens `path` with `flags` and `mode`.
#[allow(unsafe_code)]
pub fn open_path(path: &CStr, flags: libc::c_int, mode: libc::mode_t) -> io::Result<OwnedFd> {
    // SAFETY: `path` is a valid NUL-terminated string; variadic `mode` is passed as `c_uint`.
    let fd = unsafe { libc::open(path.as_ptr(), flags, libc::c_uint::from(mode)) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: `open` succeeded and returned a newly owned file descriptor.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

/// Opens one filename relative to `directory` without following symlinks or blocking on special files.
#[allow(unsafe_code)]
pub fn open_drop_file(directory: BorrowedFd<'_>, name: &CStr) -> io::Result<OwnedFd> {
    let flags = libc::O_RDONLY | libc::O_CLOEXEC | libc::O_NONBLOCK | libc::O_NOFOLLOW;
    // SAFETY: `directory` remains open for the call, `name` is NUL-terminated, and no creation mode is needed.
    let fd = unsafe { libc::openat(directory.as_raw_fd(), name.as_ptr(), flags) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: `openat` succeeded and returned a newly owned file descriptor.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

/// Duplicates `old` onto `new` via `dup2`.
#[allow(unsafe_code)]
pub fn dup2(old: RawFd, new: RawFd) -> io::Result<()> {
    // SAFETY: standard POSIX `dup2` on integer descriptors.
    if unsafe { libc::dup2(old, new) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// Performs a single `read(2)` call into `buf`.
#[allow(unsafe_code)]
pub fn read_fd(fd: RawFd, buf: &mut [u8]) -> io::Result<usize> {
    // SAFETY: `buf` is valid for `buf.len()` writable bytes.
    let n = unsafe { libc::read(fd, buf.as_mut_ptr().cast(), buf.len()) };
    if n < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(n.cast_unsigned())
}

/// Performs a single `write(2)` call from `buf`.
#[allow(unsafe_code)]
pub fn write_fd(fd: RawFd, buf: &[u8]) -> io::Result<usize> {
    // SAFETY: `buf` is valid for `buf.len()` readable bytes.
    let n = unsafe { libc::write(fd, buf.as_ptr().cast(), buf.len()) };
    if n < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(n.cast_unsigned())
}

/// Reads until `buf` is completely filled or EOF is reached, retrying `EINTR`.
pub fn read_exact_fd(fd: RawFd, buf: &mut [u8]) -> io::Result<bool> {
    let mut total = 0;
    while total < buf.len() {
        match read_fd(fd, &mut buf[total..]) {
            Ok(0) => return Ok(false),
            Ok(n) => total += n,
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(err) => return Err(err),
        }
    }
    Ok(true)
}

/// Polls `fds` with `timeout_ms`, retrying on `EINTR`.
#[allow(unsafe_code)]
pub fn poll(fds: &mut [libc::pollfd], timeout_ms: i32) -> io::Result<usize> {
    loop {
        let ptr = if fds.is_empty() {
            ptr::null_mut()
        } else {
            fds.as_mut_ptr()
        };
        let nfds = libc::nfds_t::try_from(fds.len()).map_err(|_| {
            io::Error::new(
                io::ErrorKind::InvalidInput,
                "poll descriptor count overflow",
            )
        })?;
        // SAFETY: `ptr` is either null with `nfds == 0` or points to `fds.len()` valid `pollfd`s.
        let ret = unsafe { libc::poll(ptr, nfds, timeout_ms) };
        if ret >= 0 {
            return Ok(ret.cast_unsigned() as usize);
        }
        let err = io::Error::last_os_error();
        if err.kind() != io::ErrorKind::Interrupted {
            return Err(err);
        }
    }
}

/// Sleeps for `ms` milliseconds using `poll`, retrying on `EINTR`.
pub fn sleep_ms(ms: i32) -> io::Result<()> {
    let _ = poll(&mut [], ms)?;
    Ok(())
}

#[allow(unsafe_code)]
fn set_signal_handler(sig: libc::c_int, handler: libc::sighandler_t) -> io::Result<()> {
    // SAFETY: `sigaction` is zero-initialized and populated with a valid `sa_sigaction` handler.
    unsafe {
        let mut sa: libc::sigaction = std::mem::zeroed();
        sa.sa_sigaction = handler;
        if libc::sigemptyset(&raw mut sa.sa_mask) != 0 {
            return Err(io::Error::last_os_error());
        }
        sa.sa_flags = 0;
        if libc::sigaction(sig, &raw const sa, ptr::null_mut()) != 0 {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(())
}

/// Sets `sig` disposition to `SIG_IGN`.
pub fn set_signal_ignore(sig: libc::c_int) -> io::Result<()> {
    set_signal_handler(sig, libc::SIG_IGN)
}

/// Sets `sig` disposition to `SIG_DFL`.
pub fn set_signal_default(sig: libc::c_int) -> io::Result<()> {
    set_signal_handler(sig, libc::SIG_DFL)
}

/// Clears the calling thread's signal mask.
#[allow(unsafe_code)]
pub fn reset_signal_mask() -> io::Result<()> {
    // SAFETY: `sigset_t` is initialized via `sigemptyset` before `sigprocmask`.
    unsafe {
        let mut set: libc::sigset_t = std::mem::zeroed();
        if libc::sigemptyset(&raw mut set) != 0 {
            return Err(io::Error::last_os_error());
        }
        if libc::sigprocmask(libc::SIG_SETMASK, &raw const set, ptr::null_mut()) != 0 {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(())
}

/// Arms a one-shot SIGALRM with default termination for a standalone helper.
#[allow(unsafe_code)]
pub fn arm_process_deadline(seconds: u32) -> io::Result<()> {
    set_signal_default(libc::SIGALRM)?;
    reset_signal_mask()?;
    // SAFETY: the standalone process owns its alarm and uses the default signal disposition.
    unsafe { libc::alarm(seconds) };
    Ok(())
}

/// Forks the current process.
#[allow(unsafe_code)]
pub fn fork() -> io::Result<ForkResult> {
    // SAFETY: standard POSIX `fork`; callers ensure post-fork async-signal-safe discipline.
    let pid = unsafe { libc::fork() };
    if pid < 0 {
        return Err(io::Error::last_os_error());
    }
    if pid == 0 {
        Ok(ForkResult::Child)
    } else {
        Ok(ForkResult::Parent(pid))
    }
}

/// Creates a new session with the calling process as leader.
#[allow(unsafe_code)]
pub fn setsid() -> io::Result<libc::pid_t> {
    // SAFETY: `setsid` takes no pointers.
    let sid = unsafe { libc::setsid() };
    if sid < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(sid)
}

/// Sets the process group ID of `pid` to `pgid`.
#[allow(unsafe_code)]
pub fn setpgid(pid: libc::pid_t, pgid: libc::pid_t) -> io::Result<()> {
    // SAFETY: `setpgid` takes only integer PIDs.
    if unsafe { libc::setpgid(pid, pgid) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// Returns the calling process's PID.
#[allow(unsafe_code)]
#[must_use]
pub fn getpid() -> libc::pid_t {
    // SAFETY: `getpid` never fails and takes no arguments.
    unsafe { libc::getpid() }
}

/// Returns the calling process's process group ID.
#[allow(unsafe_code)]
#[must_use]
pub fn getpgrp() -> libc::pid_t {
    // SAFETY: `getpgrp` never fails and takes no arguments.
    unsafe { libc::getpgrp() }
}

/// Sends `sig` to `pid`.
#[allow(unsafe_code)]
pub fn kill(pid: libc::pid_t, sig: libc::c_int) -> io::Result<()> {
    // SAFETY: `kill` takes only integer PID and signal number.
    if unsafe { libc::kill(pid, sig) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// Sends `sig` to the process group `-pgid`, ignoring errors (such as `ESRCH`).
pub fn kill_process_group(pgid: libc::pid_t, sig: libc::c_int) {
    if pgid > 0 {
        let _ = kill(-pgid, sig);
    }
}

/// Terminates the process immediately without running stdio or `atexit` handlers.
#[allow(unsafe_code)]
pub fn exit_immediately(code: i32) -> ! {
    // SAFETY: `_exit` is async-signal-safe and never returns.
    unsafe { libc::_exit(code) }
}

/// Replaces the current process image using the inherited `environ`.
#[allow(unsafe_code)]
pub fn execve_with_environ(path: &CStr, argv: &[*const libc::c_char]) -> io::Error {
    // SAFETY: `path`, `argv` (null-terminated), and `environ_ptr()` are valid C arrays.
    unsafe {
        libc::execve(path.as_ptr(), argv.as_ptr(), environ_ptr());
    }
    io::Error::last_os_error()
}

/// Replaces the current process image with explicit null-terminated `argv` and `envp` arrays.
#[allow(unsafe_code)]
pub fn execve(
    path: &CStr,
    argv: &[*const libc::c_char],
    envp: &[*const libc::c_char],
) -> io::Error {
    // SAFETY: `path`, `argv` (null-terminated), and `envp` (null-terminated) are valid C arrays.
    unsafe {
        libc::execve(path.as_ptr(), argv.as_ptr(), envp.as_ptr());
    }
    io::Error::last_os_error()
}

/// Changes the current working directory.
#[allow(unsafe_code)]
pub fn chdir(path: &CStr) -> io::Result<()> {
    // SAFETY: `path` is a valid NUL-terminated string.
    if unsafe { libc::chdir(path.as_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// Waits for `pid` to change state, retrying on `EINTR`.
#[allow(unsafe_code)]
pub fn waitpid_blocking(pid: libc::pid_t) -> io::Result<(libc::pid_t, WaitStatus)> {
    let mut status: libc::c_int = 0;
    loop {
        // SAFETY: `status` points to a valid `c_int`.
        let ret = unsafe { libc::waitpid(pid, &raw mut status, 0) };
        if ret >= 0 {
            return Ok((ret, WaitStatus(status)));
        }
        let err = io::Error::last_os_error();
        if err.kind() != io::ErrorKind::Interrupted {
            return Err(err);
        }
    }
}

/// Polls `waitpid(pid, WNOHANG)`, retrying on `EINTR`.
#[allow(unsafe_code)]
pub fn waitpid_nohang(pid: libc::pid_t) -> io::Result<Option<(libc::pid_t, WaitStatus)>> {
    let mut status: libc::c_int = 0;
    loop {
        // SAFETY: `status` points to a valid `c_int`.
        let ret = unsafe { libc::waitpid(pid, &raw mut status, libc::WNOHANG) };
        if ret == 0 {
            return Ok(None);
        }
        if ret > 0 {
            return Ok(Some((ret, WaitStatus(status))));
        }
        let err = io::Error::last_os_error();
        if err.kind() != io::ErrorKind::Interrupted {
            return Err(err);
        }
    }
}

/// Calls `waitid(P_PID, pid, ..., options)`, retrying on `EINTR`.
#[allow(unsafe_code)]
pub fn waitid_pid(pid: libc::pid_t, options: libc::c_int) -> io::Result<Option<WaitIdEvent>> {
    // SAFETY: `siginfo_t` is zero-initialized and populated by `waitid`; `si_pid` and `si_status`
    // are read according to `si_code` as specified by POSIX.
    unsafe {
        let mut info: libc::siginfo_t = std::mem::zeroed();
        loop {
            let ret = libc::waitid(libc::P_PID, pid.cast_unsigned(), &raw mut info, options);
            if ret == 0 {
                break;
            }
            let err = io::Error::last_os_error();
            if err.kind() != io::ErrorKind::Interrupted {
                return Err(err);
            }
        }
        if info.si_pid() == 0 {
            return Ok(None);
        }
        let detail = info.si_status();
        match info.si_code {
            libc::CLD_EXITED => Ok(Some(WaitIdEvent::Exited(detail))),
            libc::CLD_KILLED | libc::CLD_DUMPED => Ok(Some(WaitIdEvent::Signalled(detail))),
            libc::CLD_STOPPED | libc::CLD_TRAPPED => Ok(Some(WaitIdEvent::Stopped(detail))),
            _ => Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "unexpected waitid si_code",
            )),
        }
    }
}

/// Closes every open file descriptor greater than or equal to `first_fd`.
#[allow(unsafe_code)]
pub fn close_extra_fds(first_fd: RawFd) -> io::Result<()> {
    #[cfg(target_os = "linux")]
    {
        // SAFETY: `SYS_close_range` closes `[first_fd, UINT_MAX]` with flags `0`.
        let ret = unsafe {
            libc::syscall(
                libc::SYS_close_range,
                first_fd.cast_unsigned(),
                libc::c_uint::MAX,
                0 as libc::c_uint,
            )
        };
        if ret == 0 {
            return Ok(());
        }
    }

    // SAFETY: `sysconf(_SC_OPEN_MAX)` queries the file descriptor limit.
    let limit = unsafe { libc::sysconf(libc::_SC_OPEN_MAX) };
    if limit < i64::from(first_fd) || limit > i64::from(libc::c_int::MAX) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "invalid _SC_OPEN_MAX limit",
        ));
    }
    for fd in first_fd..(limit as RawFd) {
        loop {
            // SAFETY: closing descriptor `fd` in pre-exec cleanup.
            let ret = unsafe { libc::close(fd) };
            if ret == 0 {
                break;
            }
            let err = io::Error::last_os_error();
            match err.raw_os_error() {
                Some(libc::EBADF) => break,
                Some(libc::EINTR) => continue,
                _ => return Err(err),
            }
        }
    }
    Ok(())
}

/// Resolves `path` via `realpath(3)`.
#[allow(unsafe_code)]
pub fn realpath(path: &CStr) -> io::Result<CString> {
    // SAFETY: passing `NULL` lets `realpath` allocate a buffer of exact resolved size (POSIX.1-2008).
    let ptr = unsafe { libc::realpath(path.as_ptr(), ptr::null_mut()) };
    if ptr.is_null() {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: `ptr` is a valid NUL-terminated C string allocated by `realpath`; freed immediately after copying.
    let resolved = unsafe { CStr::from_ptr(ptr) }.to_owned();
    // SAFETY: `ptr` was allocated by `realpath(..., NULL)`.
    unsafe { libc::free(ptr.cast()) };
    Ok(resolved)
}

/// Creates a unique directory from `template` (ending in `XXXXXX`) using `mkdtemp(3)`.
#[allow(unsafe_code)]
pub fn mkdtemp(template: CString) -> io::Result<CString> {
    let mut bytes = template.into_bytes_with_nul();
    // SAFETY: `bytes` is a writable NUL-terminated buffer ending in `XXXXXX`.
    let ret = unsafe { libc::mkdtemp(bytes.as_mut_ptr().cast()) };
    if ret.is_null() {
        return Err(io::Error::last_os_error());
    }
    CString::from_vec_with_nul(bytes).map_err(|err| io::Error::new(io::ErrorKind::InvalidData, err))
}

/// Creates a FIFO special file at `path` with `mode`.
#[allow(unsafe_code)]
pub fn mkfifo(path: &CStr, mode: libc::mode_t) -> io::Result<()> {
    // SAFETY: `path` is a valid NUL-terminated string.
    if unsafe { libc::mkfifo(path.as_ptr(), mode) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// Changes permissions of `path` to `mode`.
#[allow(unsafe_code)]
pub fn chmod(path: &CStr, mode: libc::mode_t) -> io::Result<()> {
    // SAFETY: `path` is a valid NUL-terminated string.
    if unsafe { libc::chmod(path.as_ptr(), mode) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// Unlinks `path`.
#[allow(unsafe_code)]
pub fn unlink(path: &CStr) -> io::Result<()> {
    // SAFETY: `path` is a valid NUL-terminated string.
    if unsafe { libc::unlink(path.as_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// Removes an empty directory at `path`.
#[allow(unsafe_code)]
pub fn rmdir(path: &CStr) -> io::Result<()> {
    // SAFETY: `path` is a valid NUL-terminated string.
    if unsafe { libc::rmdir(path.as_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// Opens a PTY master/slave pair, configures `rows` x `cols` window size, and clears `OPOST`, `ECHO`, and `TOSTOP`.
#[allow(unsafe_code)]
pub fn open_pty_master_slave(rows: u16, cols: u16) -> io::Result<(OwnedFd, OwnedFd)> {
    // SAFETY: standard POSIX PTY setup sequence.
    unsafe {
        let master_raw = libc::posix_openpt(libc::O_RDWR | libc::O_NOCTTY);
        if master_raw < 0 {
            return Err(io::Error::last_os_error());
        }
        let master = OwnedFd::from_raw_fd(master_raw);
        set_cloexec(master.as_raw_fd())?;
        if libc::grantpt(master.as_raw_fd()) < 0 || libc::unlockpt(master.as_raw_fd()) < 0 {
            return Err(io::Error::last_os_error());
        }
        let name_ptr = libc::ptsname(master.as_raw_fd());
        if name_ptr.is_null() {
            return Err(io::Error::last_os_error());
        }
        let slave_raw = libc::open(name_ptr, libc::O_RDWR | libc::O_NOCTTY | libc::O_CLOEXEC);
        if slave_raw < 0 {
            return Err(io::Error::last_os_error());
        }
        let slave = OwnedFd::from_raw_fd(slave_raw);
        let size = libc::winsize {
            ws_row: rows,
            ws_col: cols,
            ws_xpixel: 0,
            ws_ypixel: 0,
        };
        if libc::ioctl(slave.as_raw_fd(), libc::TIOCSWINSZ, &raw const size) < 0 {
            return Err(io::Error::last_os_error());
        }
        let mut settings: libc::termios = std::mem::zeroed();
        if libc::tcgetattr(slave.as_raw_fd(), &raw mut settings) < 0 {
            return Err(io::Error::last_os_error());
        }
        settings.c_oflag &= !libc::OPOST;
        settings.c_lflag &= !(libc::ECHO | libc::TOSTOP);
        if libc::tcsetattr(slave.as_raw_fd(), libc::TCSANOW, &raw const settings) < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok((master, slave))
    }
}

/// Establishes a new session with `slave` as the controlling terminal and enables Linux subreaper adoption.
#[allow(unsafe_code)]
pub fn setup_pty_session(slave: RawFd) -> io::Result<()> {
    // SAFETY: `ttyname`, `setsid`, `TIOCSCTTY`, and `tcsetpgrp` establish the session's controlling TTY.
    unsafe {
        let name_ptr = libc::ttyname(slave);
        if name_ptr.is_null() {
            return Err(io::Error::last_os_error());
        }
        let name = CStr::from_ptr(name_ptr).to_owned();
        if libc::setsid() < 0 {
            return Err(io::Error::last_os_error());
        }
        let terminal = open_path(&name, libc::O_RDWR | libc::O_CLOEXEC, 0)?;
        #[cfg(target_os = "macos")]
        let tiocsctty = libc::c_ulong::from(libc::TIOCSCTTY);
        #[cfg(not(target_os = "macos"))]
        let tiocsctty = libc::TIOCSCTTY;
        if libc::ioctl(terminal.as_raw_fd(), tiocsctty, 0 as libc::c_int) < 0
            || libc::tcsetpgrp(terminal.as_raw_fd(), libc::getpgrp()) < 0
        {
            return Err(io::Error::last_os_error());
        }
    }
    #[cfg(target_os = "linux")]
    linux::set_child_subreaper()?;
    Ok(())
}

/// Sends `sig` to the process group `-child`, treating `ESRCH` and Darwin zombie-only `EPERM` as clean.
pub fn signal_pty_group(child: libc::pid_t, sig: libc::c_int) -> io::Result<()> {
    if child <= 1 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "invalid process group leader pid",
        ));
    }
    #[cfg(target_os = "macos")]
    {
        for attempt in 0..20 {
            match kill(-child, sig) {
                Ok(()) => return Ok(()),
                Err(err) if err.raw_os_error() == Some(libc::ESRCH) => return Ok(()),
                Err(err) if err.raw_os_error() == Some(libc::EPERM) => {
                    if darwin::pty_group_dead(child) {
                        return Ok(());
                    }
                    // On Darwin, an in-flight exit() sets P_WEXIT before P_SZOMB; killpg1 returns
                    // EPERM while waitid(WNOHANG) still reports running until exit1() completes.
                    if attempt < 19 {
                        let _ = sleep_ms(1);
                        continue;
                    }
                    return Err(err);
                }
                Err(err) => return Err(err),
            }
        }
        unreachable!()
    }
    #[cfg(not(target_os = "macos"))]
    {
        match kill(-child, sig) {
            Ok(()) => Ok(()),
            Err(err) if err.raw_os_error() == Some(libc::ESRCH) => Ok(()),
            Err(err) => Err(err),
        }
    }
}

/// Spawns `path` in its own process group (`POSIX_SPAWN_SETPGROUP`) using `posix_spawn`.
#[allow(unsafe_code)]
pub fn posix_spawn_setpgroup(path: &CStr, argv: &[*const libc::c_char]) -> io::Result<libc::pid_t> {
    // SAFETY: `attr` is initialized and destroyed; `argv` is null-terminated; `environ_ptr()` is valid.
    unsafe {
        let mut attr: libc::posix_spawnattr_t = std::mem::zeroed();
        let rc = libc::posix_spawnattr_init(&raw mut attr);
        if rc != 0 {
            return Err(io::Error::from_raw_os_error(rc));
        }
        let result = (|| -> Result<libc::pid_t, libc::c_int> {
            let rc =
                libc::posix_spawnattr_setflags(&raw mut attr, libc::POSIX_SPAWN_SETPGROUP as _);
            if rc != 0 {
                return Err(rc);
            }
            let mut pid: libc::pid_t = 0;
            let rc = libc::posix_spawn(
                &raw mut pid,
                path.as_ptr(),
                ptr::null(),
                &raw const attr,
                argv.as_ptr().cast::<*mut libc::c_char>(),
                environ_ptr().cast::<*mut libc::c_char>(),
            );
            if rc != 0 {
                return Err(rc);
            }
            Ok(pid)
        })();
        let _ = libc::posix_spawnattr_destroy(&raw mut attr);
        result.map_err(io::Error::from_raw_os_error)
    }
}

/// Linux-specific process lifetime and subreaper helpers.
#[cfg(target_os = "linux")]
pub mod linux {
    use super::*;

    /// Enables `PR_SET_CHILD_SUBREAPER` so orphaned descendants reparent to this process.
    #[allow(unsafe_code)]
    pub fn set_child_subreaper() -> io::Result<()> {
        // SAFETY: `prctl(PR_SET_CHILD_SUBREAPER, 1, ...)` takes only integer arguments.
        if unsafe { libc::prctl(libc::PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) } < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    /// Opens a process file descriptor for `pid` via `pidfd_open`.
    #[allow(unsafe_code)]
    pub fn pidfd_open(pid: libc::pid_t) -> io::Result<OwnedFd> {
        // SAFETY: `SYS_pidfd_open` takes a PID and flags (`0`) and returns a new fd or -1.
        let fd = unsafe { libc::syscall(libc::SYS_pidfd_open, pid, 0 as libc::c_uint) };
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: `pidfd_open` succeeded and returned a newly owned file descriptor.
        Ok(unsafe { OwnedFd::from_raw_fd(fd as RawFd) })
    }

    /// Reads direct unreaped child PIDs of the current thread from `/proc/self/task/<tid>/children`.
    pub fn read_task_children() -> io::Result<Vec<libc::pid_t>> {
        let path = format!("/proc/self/task/{}/children", getpid());
        let contents = std::fs::read_to_string(path)?;
        let mut pids = Vec::new();
        for token in contents.split_whitespace() {
            if let Ok(pid) = token.parse::<libc::pid_t>() {
                pids.push(pid);
            }
        }
        Ok(pids)
    }

    /// Returns `Some(true)` if `/proc/self/task/<pid>/children` fits in a small stack buffer and
    /// lists no PID other than `expected`. Returns `None` on read error or potential truncation.
    #[must_use]
    pub fn adopted_children_only(expected: libc::pid_t) -> Option<bool> {
        use std::io::Write as _;

        let mut path_buf = [0u8; 64];
        let pid = getpid();
        let path_len = {
            let mut cursor = io::Cursor::new(&mut path_buf[..]);
            write!(cursor, "/proc/self/task/{pid}/children\0").ok()?;
            cursor.position() as usize
        };
        let path_cstr = CStr::from_bytes_with_nul(&path_buf[..path_len]).ok()?;
        let fd = open_path(path_cstr, libc::O_RDONLY | libc::O_CLOEXEC, 0).ok()?;
        let mut buf = [0u8; 256];
        let mut total = 0usize;
        loop {
            if total == buf.len() {
                return None;
            }
            match read_fd(fd.as_raw_fd(), &mut buf[total..]) {
                Ok(0) => break,
                Ok(n) => total += n,
                Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
                Err(_) => return None,
            }
        }
        let text = std::str::from_utf8(&buf[..total]).ok()?;
        for token in text.split_whitespace() {
            let child_pid = token.parse::<libc::pid_t>().ok()?;
            if child_pid != expected {
                return Some(false);
            }
        }
        Some(true)
    }

    /// Sends `SIGKILL` to every direct adopted child currently listed in `/proc/self/task/<tid>/children`.
    pub fn kill_adopted_children() -> io::Result<()> {
        for pid in read_task_children()? {
            if pid > 1
                && let Err(err) = kill(pid, libc::SIGKILL)
                && err.raw_os_error() != Some(libc::ESRCH)
            {
                return Err(err);
            }
        }
        Ok(())
    }
}

/// macOS-specific kqueue, `select`, and `libproc`/Mach process-identity helpers.
#[cfg(target_os = "macos")]
pub mod darwin {
    use super::*;
    use std::mem::size_of;

    const PROC_PGRP_ONLY: u32 = 2;
    const TASK_AUDIT_TOKEN: libc::task_flavor_t = 15;
    const TASK_AUDIT_TOKEN_COUNT: libc::mach_msg_type_number_t = 8;

    /// Darwin `audit_token_t` identifying a specific process instance across PID reuse.
    #[repr(C)]
    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub struct AuditToken {
        pub val: [u32; 8],
    }

    /// Snapshot of a process's identity and parent/start timestamps.
    #[derive(Debug, Clone, Copy)]
    pub struct ProcessIdentity {
        pub token: AuditToken,
        pub ppid: u32,
        pub start_sec: u64,
        pub start_usec: u64,
    }

    #[allow(unsafe_code)]
    unsafe extern "C" {
        fn task_name_for_pid(
            target_tport: libc::mach_port_t,
            pid: libc::c_int,
            tn: *mut libc::mach_port_t,
        ) -> libc::kern_return_t;
        fn mach_port_deallocate(
            task: libc::mach_port_t,
            name: libc::mach_port_t,
        ) -> libc::kern_return_t;
        fn proc_pidpath_audittoken(
            audittoken: *const AuditToken,
            buffer: *mut libc::c_void,
            buffersize: u32,
        ) -> libc::c_int;
        fn proc_signal_with_audittoken(
            audittoken: *const AuditToken,
            sig: libc::c_int,
        ) -> libc::c_int;
    }

    /// RAII wrapper around a macOS `kqueue` descriptor.
    #[derive(Debug)]
    pub struct Kqueue {
        fd: OwnedFd,
    }

    impl Kqueue {
        /// Creates a new `kqueue`.
        #[allow(unsafe_code)]
        pub fn new() -> io::Result<Self> {
            // SAFETY: `kqueue()` takes no arguments.
            let raw = unsafe { libc::kqueue() };
            if raw < 0 {
                return Err(io::Error::last_os_error());
            }
            // SAFETY: `kqueue()` succeeded and returned a newly owned descriptor.
            Ok(Self {
                fd: unsafe { OwnedFd::from_raw_fd(raw) },
            })
        }

        /// Returns the underlying raw descriptor.
        #[must_use]
        pub fn as_raw_fd(&self) -> RawFd {
            self.fd.as_raw_fd()
        }

        /// Registers `EVFILT_READ` and `EVFILT_WRITE` for `stdin` and `stdout`.
        #[allow(unsafe_code)]
        pub fn register_stdio(&self, stdin_fd: RawFd, stdout_fd: RawFd) -> io::Result<()> {
            let changes = [
                libc::kevent {
                    ident: stdin_fd.cast_unsigned() as libc::uintptr_t,
                    filter: libc::EVFILT_READ,
                    flags: libc::EV_ADD | libc::EV_CLEAR,
                    fflags: 0,
                    data: 0,
                    udata: ptr::null_mut(),
                },
                libc::kevent {
                    ident: stdout_fd.cast_unsigned() as libc::uintptr_t,
                    filter: libc::EVFILT_WRITE,
                    flags: libc::EV_ADD | libc::EV_CLEAR,
                    fflags: 0,
                    data: 0,
                    udata: ptr::null_mut(),
                },
            ];
            // SAFETY: `changes` is a valid slice of `kevent`; `eventlist` is empty.
            let ret = unsafe {
                libc::kevent(
                    self.fd.as_raw_fd(),
                    changes.as_ptr(),
                    changes.len() as libc::c_int,
                    ptr::null_mut(),
                    0,
                    ptr::null(),
                )
            };
            if ret < 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        }

        /// Registers `EVFILT_READ` (`EV_ADD | EV_CLEAR`) for `fd`.
        #[allow(unsafe_code)]
        pub fn register_read(&self, fd: RawFd) -> io::Result<()> {
            let change = libc::kevent {
                ident: fd.cast_unsigned() as libc::uintptr_t,
                filter: libc::EVFILT_READ,
                flags: libc::EV_ADD | libc::EV_CLEAR,
                fflags: 0,
                data: 0,
                udata: ptr::null_mut(),
            };
            // SAFETY: `change` is a valid `kevent`; `eventlist` is empty.
            let ret = unsafe {
                libc::kevent(
                    self.fd.as_raw_fd(),
                    &raw const change,
                    1,
                    ptr::null_mut(),
                    0,
                    ptr::null(),
                )
            };
            if ret < 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        }

        /// Registers `EVFILT_PROC` (`NOTE_FORK | NOTE_EXEC | NOTE_EXIT`) for `pid` with `watch` as `udata`.
        #[allow(unsafe_code)]
        pub fn watch_proc(&self, pid: libc::pid_t, watch: usize) -> io::Result<()> {
            let change = libc::kevent {
                ident: pid.cast_unsigned() as libc::uintptr_t,
                filter: libc::EVFILT_PROC,
                flags: libc::EV_ADD | libc::EV_CLEAR,
                fflags: libc::NOTE_FORK | libc::NOTE_EXEC | libc::NOTE_EXIT,
                data: 0,
                udata: watch as *mut libc::c_void,
            };
            // SAFETY: `change` is a valid `kevent`; `eventlist` is empty.
            let ret = unsafe {
                libc::kevent(
                    self.fd.as_raw_fd(),
                    &raw const change,
                    1,
                    ptr::null_mut(),
                    0,
                    ptr::null(),
                )
            };
            if ret < 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        }

        /// Waits for up to `events.len()` events, retrying on `EINTR`.
        #[allow(unsafe_code)]
        pub fn poll_events(
            &self,
            events: &mut [libc::kevent],
            timeout: Option<&libc::timespec>,
        ) -> io::Result<usize> {
            let timeout_ptr = timeout.map_or(ptr::null(), ptr::from_ref);
            loop {
                // SAFETY: `events` is valid for `events.len()` `kevent` outputs; `timeout_ptr` is null or valid.
                let ret = unsafe {
                    libc::kevent(
                        self.fd.as_raw_fd(),
                        ptr::null(),
                        0,
                        events.as_mut_ptr(),
                        events.len() as libc::c_int,
                        timeout_ptr,
                    )
                };
                if ret >= 0 {
                    return Ok(ret.cast_unsigned() as usize);
                }
                let err = io::Error::last_os_error();
                if err.kind() != io::ErrorKind::Interrupted {
                    return Err(err);
                }
            }
        }
    }

    /// Readiness flags returned by `select_read_triplet`.
    #[derive(Debug, Clone, Copy)]
    pub struct SelectTriplet {
        pub stdin_ready: bool,
        pub kqueue_ready: bool,
        pub fifo_ready: bool,
    }

    /// Calls `select(2)` for read readiness on `stdin_fd`, `kqueue_fd`, and optional `fifo_fd`.
    #[allow(unsafe_code)]
    pub fn select_read_triplet(
        stdin_fd: RawFd,
        kqueue_fd: RawFd,
        fifo_fd: Option<RawFd>,
    ) -> io::Result<SelectTriplet> {
        let limit = libc::FD_SETSIZE as RawFd;
        if stdin_fd >= limit || kqueue_fd >= limit || fifo_fd.is_some_and(|fd| fd >= limit) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "select descriptor out of range",
            ));
        }

        loop {
            // SAFETY: `reads` is zeroed via `FD_ZERO`, populated only with bounds-checked fds `< FD_SETSIZE`.
            let ret = unsafe {
                let mut reads: libc::fd_set = std::mem::zeroed();
                libc::FD_ZERO(&raw mut reads);
                libc::FD_SET(stdin_fd, &raw mut reads);
                libc::FD_SET(kqueue_fd, &raw mut reads);
                let mut highest = stdin_fd.max(kqueue_fd);
                if let Some(fd) = fifo_fd {
                    libc::FD_SET(fd, &raw mut reads);
                    highest = highest.max(fd);
                }
                let n = libc::select(
                    highest + 1,
                    &raw mut reads,
                    ptr::null_mut(),
                    ptr::null_mut(),
                    ptr::null_mut(),
                );
                if n >= 0 {
                    return Ok(SelectTriplet {
                        stdin_ready: libc::FD_ISSET(stdin_fd, &raw const reads),
                        kqueue_ready: libc::FD_ISSET(kqueue_fd, &raw const reads),
                        fifo_ready: fifo_fd.is_some_and(|fd| libc::FD_ISSET(fd, &raw const reads)),
                    });
                }
                n
            };
            let _ = ret;
            let err = io::Error::last_os_error();
            if err.kind() != io::ErrorKind::Interrupted {
                return Err(err);
            }
        }
    }

    /// Returns `true` if the process identified by `token` is still live.
    #[allow(unsafe_code)]
    #[must_use]
    pub fn identity_is_live(token: &AuditToken) -> bool {
        let mut path = [0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
        // SAFETY: `token` points to a valid `AuditToken`; `path` is valid for `path.len()` bytes.
        unsafe { proc_pidpath_audittoken(token, path.as_mut_ptr().cast(), path.len() as u32) > 0 }
    }

    /// Reads the `AuditToken` and `proc_bsdinfo` timestamps for `pid`.
    #[allow(unsafe_code)]
    #[must_use]
    pub fn read_process_identity(pid: libc::pid_t) -> Option<ProcessIdentity> {
        if pid <= 1 {
            return None;
        }
        // SAFETY: queries Mach task audit token and BSD proc info for `pid`, deallocating the Mach port.
        unsafe {
            #[allow(deprecated)]
            let self_task = libc::mach_task_self();
            let mut task: libc::mach_port_t = 0;
            if task_name_for_pid(self_task, pid, &raw mut task) != libc::KERN_SUCCESS {
                return None;
            }
            let mut token = AuditToken { val: [0; 8] };
            let mut count = TASK_AUDIT_TOKEN_COUNT;
            let result = libc::task_info(
                task,
                TASK_AUDIT_TOKEN,
                token.val.as_mut_ptr().cast(),
                &raw mut count,
            );
            let _ = mach_port_deallocate(self_task, task);
            if result != libc::KERN_SUCCESS {
                return None;
            }
            let mut info: libc::proc_bsdinfo = std::mem::zeroed();
            let info_size = size_of::<libc::proc_bsdinfo>() as libc::c_int;
            if libc::proc_pidinfo(
                pid,
                libc::PROC_PIDTBSDINFO,
                0,
                (&raw mut info).cast(),
                info_size,
            ) != info_size
            {
                return None;
            }
            if !identity_is_live(&token) {
                return None;
            }
            Some(ProcessIdentity {
                token,
                ppid: info.pbi_ppid,
                start_sec: info.pbi_start_tvsec,
                start_usec: info.pbi_start_tvusec,
            })
        }
    }

    /// Sends `sig` to the process authenticated by `token`.
    #[allow(unsafe_code)]
    #[must_use]
    pub fn signal_with_audittoken(token: &AuditToken, sig: libc::c_int) -> bool {
        // SAFETY: `token` points to a valid `AuditToken`.
        unsafe { proc_signal_with_audittoken(token, sig) == 0 }
    }

    /// Lists direct child PIDs of `parent` via `proc_listchildpids`.
    #[allow(unsafe_code)]
    #[must_use]
    pub fn list_child_pids(parent: libc::pid_t) -> Vec<libc::pid_t> {
        let mut capacity: usize = 32;
        loop {
            let mut pids = vec![0 as libc::pid_t; capacity];
            let byte_len = (pids.len() * size_of::<libc::pid_t>()) as libc::c_int;
            // SAFETY: `pids` is valid for `byte_len` bytes.
            let count =
                unsafe { libc::proc_listchildpids(parent, pids.as_mut_ptr().cast(), byte_len) };
            if count <= 0 {
                return Vec::new();
            }
            let count_usize = count as usize;
            if count_usize < capacity {
                pids.truncate(count_usize);
                return pids;
            }
            capacity *= 2;
        }
    }

    /// Checks whether the unreaped `child` is dead and is the sole remaining member of its process group.
    #[allow(unsafe_code)]
    #[must_use]
    pub fn pty_group_dead(child: libc::pid_t) -> bool {
        if child <= 1 {
            return false;
        }
        let Ok(Some(WaitIdEvent::Exited(_) | WaitIdEvent::Signalled(_))) = waitid_pid(
            child,
            libc::WEXITED | libc::WSTOPPED | libc::WNOHANG | libc::WNOWAIT,
        ) else {
            return false;
        };
        let mut members = [0 as libc::pid_t; 2];
        // SAFETY: `members` points to a 2-element `pid_t` buffer.
        let bytes = unsafe {
            libc::proc_listpids(
                PROC_PGRP_ONLY,
                child.cast_unsigned(),
                members.as_mut_ptr().cast(),
                size_of_val(&members) as libc::c_int,
            )
        };
        bytes == size_of::<libc::pid_t>() as libc::c_int && members[0] == child
    }
}
