//! POSIX PTY and session guard lifetime management for `minga-run`.

use std::ffi::CString;
use std::io;
use std::os::fd::{AsRawFd, OwnedFd, RawFd};
use std::ptr;

use crate::sys::{self, ForkResult, WaitIdEvent};

/// Terminal outcome of a `minga-run` invocation, separate from helper exit status.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RunResult {
    Exited = 0,
    Signalled = 1,
    InputRequired = 2,
    Stopped = 3,
    SetupFailed = 4,
    OtherStop = 5,
    CleanupFailed = 6,
}

impl TryFrom<u8> for RunResult {
    type Error = ();

    fn try_from(value: u8) -> Result<Self, ()> {
        match value {
            0 => Ok(Self::Exited),
            1 => Ok(Self::Signalled),
            2 => Ok(Self::InputRequired),
            3 => Ok(Self::Stopped),
            4 => Ok(Self::SetupFailed),
            5 => Ok(Self::OtherStop),
            6 => Ok(Self::CleanupFailed),
            _ => Err(()),
        }
    }
}

/// Fixed 5-byte message sent from the session guard to the protocol process.
pub type Message = [u8; 5];

/// Command specification passed to `/bin/sh -c` with explicit environment.
#[derive(Debug)]
pub struct Command {
    pub cwd: CString,
    pub text: CString,
    pub env: Vec<CString>,
}

/// Parent-side handle to the PTY master and session guard.
///
/// Closing `control` requests cleanup, including on abrupt helper death.
pub struct Run {
    master: Option<OwnedFd>,
    hold: Option<OwnedFd>,
    control: Option<OwnedFd>,
    status: Option<OwnedFd>,
    guard: libc::pid_t,
}

impl Run {
    /// Starts a session guard with the command gated until its process group ID is reported.
    pub fn start(command: &Command) -> io::Result<Self> {
        let (master, slave) = sys::open_pty_master_slave(50, 120)?;
        sys::set_nonblocking(master.as_raw_fd())?;
        let (ctl_r, ctl_w) = sys::pipe_cloexec()?;
        let (status_r, status_w) = sys::pipe_cloexec()?;
        sys::set_nonblocking(status_r.as_raw_fd())?;

        // Build C pointer arrays before forking so post-fork child execution avoids allocations.
        let sh = c"/bin/sh";
        let dash_c = c"-c";
        let argv = [
            sh.as_ptr(),
            dash_c.as_ptr(),
            command.text.as_ptr(),
            ptr::null(),
        ];
        let mut env_ptrs: Vec<*const libc::c_char> =
            command.env.iter().map(|entry| entry.as_ptr()).collect();
        env_ptrs.push(ptr::null());

        match sys::fork()? {
            ForkResult::Child => {
                drop(master);
                drop(ctl_w);
                drop(status_r);
                let Ok(null_fd) = sys::open_path(c"/dev/null", libc::O_RDWR, 0) else {
                    start_failed(status_w.as_raw_fd());
                };
                for fd in [sys::STDIN_FD, sys::STDOUT_FD, sys::STDERR_FD] {
                    if sys::dup2(null_fd.as_raw_fd(), fd).is_err() {
                        start_failed(status_w.as_raw_fd());
                    }
                }
                if null_fd.as_raw_fd() <= 2 {
                    std::mem::forget(null_fd);
                } else {
                    drop(null_fd);
                }
                run_guard(slave, ctl_r, status_w, &command.cwd, &argv, &env_ptrs);
            }
            ForkResult::Parent(guard) => {
                drop(ctl_r);
                drop(status_w);
                Ok(Self {
                    master: Some(master),
                    hold: Some(slave),
                    control: Some(ctl_w),
                    status: Some(status_r),
                    guard,
                })
            }
        }
    }

    /// Returns the raw PTY master descriptor.
    #[must_use]
    pub fn master_fd(&self) -> RawFd {
        self.master.as_ref().map_or(-1, AsRawFd::as_raw_fd)
    }

    /// Returns the raw guard status pipe descriptor.
    #[must_use]
    pub fn status_fd(&self) -> RawFd {
        self.status.as_ref().map_or(-1, AsRawFd::as_raw_fd)
    }

    /// Releases the gated child command after its process group ID has been published.
    pub fn launch(&self) -> io::Result<()> {
        let Some(control) = self.control.as_ref() else {
            return Err(io::Error::new(io::ErrorKind::BrokenPipe, "guard closed"));
        };
        if sys::write_fd(control.as_raw_fd(), &[1])? == 1 {
            Ok(())
        } else {
            Err(io::Error::new(io::ErrorKind::BrokenPipe, "guard closed"))
        }
    }

    /// Requests stop by closing the guard control pipe without requiring output credit.
    pub fn stop(&mut self) {
        self.control = None;
    }

    /// Drops the parent-side slave reference once the guard has cleaned up the process group.
    pub fn finished(&mut self) {
        self.hold = None;
    }
}

impl Drop for Run {
    fn drop(&mut self) {
        self.stop();
        self.finished();
        self.master = None;
        self.status = None;
        let _ = reap(self.guard);
    }
}

fn send_message(fd: RawFd, msg: Message) -> bool {
    loop {
        match sys::write_fd(fd, &msg) {
            Ok(n) => return n == msg.len(),
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => return false,
        }
    }
}

fn result_message(result: RunResult, detail: u32) -> Message {
    let bytes = detail.to_be_bytes();
    [result as u8, bytes[0], bytes[1], bytes[2], bytes[3]]
}

fn ready_message(pid: libc::pid_t) -> Message {
    let bytes = pid.cast_unsigned().to_be_bytes();
    [0, bytes[0], bytes[1], bytes[2], bytes[3]]
}

fn start_failed(status_fd: RawFd) -> ! {
    let _ = send_message(status_fd, ready_message(0));
    let _ = send_message(status_fd, result_message(RunResult::SetupFailed, 0));
    sys::exit_immediately(0);
}

fn read_single_byte(fd: RawFd) -> Option<u8> {
    let mut byte = [0u8; 1];
    loop {
        match sys::read_fd(fd, &mut byte) {
            Ok(1) => return Some(byte[0]),
            Ok(_) => return None,
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => return None,
        }
    }
}

fn write_single_byte(fd: RawFd, value: u8) -> bool {
    let byte = [value];
    loop {
        match sys::write_fd(fd, &byte) {
            Ok(n) => return n == 1,
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => return false,
        }
    }
}

fn run_guard(
    slave: OwnedFd,
    control: OwnedFd,
    status: OwnedFd,
    cwd: &CString,
    argv: &[*const libc::c_char],
    env_ptrs: &[*const libc::c_char],
) -> ! {
    let status_fd = status.as_raw_fd();
    // Closing the master (including a helper SIGKILL) sends SIGHUP to the foreground session leader.
    // Ignore SIGHUP so the guard survives long enough to clean up the background group.
    if sys::set_signal_ignore(libc::SIGHUP).is_err() {
        start_failed(status_fd);
    }
    if sys::setup_pty_session(slave.as_raw_fd()).is_err() {
        start_failed(status_fd);
    }
    let Ok((gate_r, gate_w)) = sys::pipe_cloexec() else {
        start_failed(status_fd);
    };
    let Ok((exec_status_r, exec_status_w)) = sys::pipe_cloexec() else {
        start_failed(status_fd);
    };
    let Ok(fork_res) = sys::fork() else {
        start_failed(status_fd);
    };
    match fork_res {
        ForkResult::Child => {
            drop(control);
            drop(status);
            drop(gate_w);
            drop(exec_status_r);
            child_exec(
                slave.as_raw_fd(),
                gate_r.as_raw_fd(),
                exec_status_w.as_raw_fd(),
                cwd,
                argv,
                env_ptrs,
            );
        }
        ForkResult::Parent(child) => {
            drop(gate_r);
            drop(exec_status_w);
            if sys::setpgid(child, child).is_err() {
                drop(gate_w);
                let _ = sys::kill(child, libc::SIGKILL);
                let _ = reap(child);
                start_failed(status_fd);
            }
            let announced = send_message(status_fd, ready_message(child));
            let launched = announced
                && read_single_byte(control.as_raw_fd()) == Some(1)
                && write_single_byte(gate_w.as_raw_fd(), 1);
            drop(gate_w);

            let result = if launched {
                observe(child, control.as_raw_fd(), exec_status_r.as_raw_fd())
            } else {
                result_message(RunResult::Stopped, 0)
            };
            drop(exec_status_r);
            let kind = RunResult::try_from(result[0]).unwrap_or(RunResult::CleanupFailed);
            let cleaned = cleanup(child, kind);
            drop(slave);
            let final_msg = if cleaned {
                result
            } else {
                result_message(RunResult::CleanupFailed, 0)
            };
            let _ = send_message(status_fd, final_msg);
            sys::exit_immediately(if cleaned { 0 } else { 1 });
        }
    }
}

fn child_exec(
    slave_fd: RawFd,
    gate_fd: RawFd,
    exec_status_fd: RawFd,
    cwd: &CString,
    argv: &[*const libc::c_char],
    env_ptrs: &[*const libc::c_char],
) -> ! {
    if read_single_byte(gate_fd).is_none() {
        sys::exit_immediately(1);
    }
    // Inherited SIGPIPE (and Rust runtime's SIG_IGN) must not carry into the command.
    for sig in [
        libc::SIGPIPE,
        libc::SIGINT,
        libc::SIGTERM,
        libc::SIGHUP,
        libc::SIGQUIT,
        libc::SIGTTIN,
        libc::SIGTTOU,
        libc::SIGTSTP,
        libc::SIGCHLD,
    ] {
        let _ = sys::set_signal_default(sig);
    }

    let Ok(input_fd) = sys::open_path(c"/dev/null", libc::O_RDONLY, 0) else {
        child_failed(exec_status_fd);
    };
    if sys::dup2(input_fd.as_raw_fd(), sys::STDIN_FD).is_err()
        || sys::dup2(slave_fd, sys::STDOUT_FD).is_err()
        || sys::dup2(slave_fd, sys::STDERR_FD).is_err()
    {
        child_failed(exec_status_fd);
    }
    if input_fd.as_raw_fd() <= 2 {
        std::mem::forget(input_fd);
    } else {
        drop(input_fd);
    }
    if sys::dup2(exec_status_fd, 3).is_err() {
        child_failed(exec_status_fd);
    }
    if sys::set_cloexec(3).is_err() || sys::close_extra_fds(4).is_err() || sys::chdir(cwd).is_err()
    {
        child_failed(3);
    }
    let _ = sys::execve(c"/bin/sh", argv, env_ptrs);
    child_failed(3);
}

fn child_failed(fd: RawFd) -> ! {
    let _ = sys::write_fd(fd, &[1]);
    sys::exit_immediately(127);
}

fn exec_setup_failed(exec_status_fd: RawFd) -> bool {
    let mut byte = [0u8; 1];
    matches!(sys::read_fd(exec_status_fd, &mut byte), Ok(n) if n > 0)
}

fn observe(child: libc::pid_t, control_fd: RawFd, exec_status_fd: RawFd) -> Message {
    if sys::set_nonblocking(exec_status_fd).is_err() {
        return result_message(RunResult::SetupFailed, 0);
    }
    if sys::set_nonblocking(control_fd).is_err() {
        return result_message(RunResult::CleanupFailed, 0);
    }

    #[cfg(target_os = "linux")]
    let pidfd = sys::linux::pidfd_open(child).ok();
    #[cfg(target_os = "linux")]
    let pidfd_raw = pidfd.as_ref().map_or(-1, AsRawFd::as_raw_fd);
    #[cfg(not(target_os = "linux"))]
    let pidfd_raw = -1;

    let mut byte = [0u8; 1];
    loop {
        match sys::read_fd(control_fd, &mut byte) {
            Ok(0) | Ok(_) => return result_message(RunResult::Stopped, 0),
            Err(err)
                if err.kind() != io::ErrorKind::WouldBlock
                    && err.kind() != io::ErrorKind::Interrupted =>
            {
                return result_message(RunResult::Stopped, 0);
            }
            Err(_) => {}
        }

        if exec_setup_failed(exec_status_fd) {
            return result_message(RunResult::SetupFailed, 0);
        }

        match sys::waitid_pid(
            child,
            libc::WEXITED | libc::WSTOPPED | libc::WNOHANG | libc::WNOWAIT,
        ) {
            Ok(Some(event)) => {
                // Re-check exec_status after observing exit in case a failed exec raced the read.
                if exec_setup_failed(exec_status_fd) {
                    return result_message(RunResult::SetupFailed, 0);
                }
                return match event {
                    WaitIdEvent::Exited(detail) => {
                        result_message(RunResult::Exited, detail.cast_unsigned())
                    }
                    WaitIdEvent::Signalled(detail) => {
                        result_message(RunResult::Signalled, detail.cast_unsigned())
                    }
                    WaitIdEvent::Stopped(detail) => {
                        let kind = if detail == libc::SIGTTIN || detail == libc::SIGTTOU {
                            RunResult::InputRequired
                        } else {
                            RunResult::OtherStop
                        };
                        result_message(kind, detail.cast_unsigned())
                    }
                };
            }
            Ok(None) => {}
            Err(_) => return result_message(RunResult::CleanupFailed, 0),
        }

        let mut fds = [
            libc::pollfd {
                fd: control_fd,
                events: libc::POLLIN,
                revents: 0,
            },
            libc::pollfd {
                fd: pidfd_raw,
                events: libc::POLLIN,
                revents: 0,
            },
        ];
        if sys::poll(&mut fds, 5).is_err() {
            return result_message(RunResult::CleanupFailed, 0);
        }
    }
}

fn reap(child: libc::pid_t) -> bool {
    matches!(sys::waitpid_blocking(child), Ok((pid, _)) if pid == child)
}

fn cleanup(child: libc::pid_t, result: RunResult) -> bool {
    #[cfg(target_os = "linux")]
    let skip_grace = matches!(result, RunResult::Exited | RunResult::Signalled)
        && sys::linux::adopted_children_only(child) == Some(true);
    #[cfg(not(target_os = "linux"))]
    let skip_grace = false;

    if !skip_grace && !matches!(result, RunResult::InputRequired | RunResult::OtherStop) {
        let grace_ms = if result == RunResult::Stopped {
            200
        } else {
            50
        };
        for sig in [libc::SIGINT, libc::SIGTERM] {
            if sys::signal_pty_group(child, sig).is_err() {
                return false;
            }
            let _ = sys::kill(-child, libc::SIGCONT);
            if sys::sleep_ms(grace_ms).is_err() {
                return false;
            }
        }
    }
    if sys::signal_pty_group(child, libc::SIGKILL).is_err() {
        return false;
    }
    if !reap(child) {
        return false;
    }
    #[cfg(target_os = "linux")]
    {
        let mut backoff_ms = 1;
        loop {
            match sys::waitpid_nohang(-1) {
                Ok(Some(_)) => continue,
                Ok(None) => {
                    if sys::linux::kill_adopted_children().is_err() {
                        return false;
                    }
                    if sys::sleep_ms(backoff_ms).is_err() {
                        return false;
                    }
                    backoff_ms = (backoff_ms * 2).min(10);
                }
                Err(err) => return err.raw_os_error() == Some(libc::ECHILD),
            }
        }
    }
    #[cfg(not(target_os = "linux"))]
    {
        true
    }
}
