//! One-shot hook runner and process-group shell runner for Minga.

use std::ffi::{CString, OsString};
use std::io::{self, Write as _};
use std::os::fd::{AsRawFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::process;
use std::ptr;
use std::time::{Duration, Instant};

use minga_helpers::frame::decode_length;
use minga_helpers::json::push_json_bytes;
use minga_helpers::sys::{self, ForkResult};

const STDERR_LIMIT: usize = 64 * 1024;
const TRUNCATION_MARKER: &[u8] = b"\n[stderr truncated after 65536 bytes]\n";
const HOOK_KILL_GRACE: Duration = Duration::from_millis(50);

const CONTROL_OUTPUT_DRAINED: u8 = 2;
const CONTROL_INPUT: u8 = 3;
const CONTROL_CLOSE_INPUT: u8 = 4;
const SHELL_KILL_GRACE_MS: i32 = 1_000;
const MAX_PENDING_INPUT: usize = 1024 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum HookStatus {
    Allow,
    Veto,
}

#[derive(Debug)]
struct HookResult {
    status: HookStatus,
    exit_status: Option<u8>,
    timed_out: bool,
    stderr: Vec<u8>,
}

#[derive(Debug, Default)]
struct StderrCapture {
    buf: Vec<u8>,
    truncated: bool,
}

impl StderrCapture {
    fn append(&mut self, bytes: &[u8]) {
        if bytes.is_empty() || self.truncated {
            return;
        }
        let remaining = STDERR_LIMIT.saturating_sub(self.buf.len());
        if bytes.len() <= remaining {
            self.buf.extend_from_slice(bytes);
            return;
        }
        if remaining > 0 {
            self.buf.extend_from_slice(&bytes[..remaining]);
        }
        self.buf.extend_from_slice(TRUNCATION_MARKER);
        self.truncated = true;
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ControlRequest {
    None,
    Cancel,
}

struct ShellGroupGuard {
    pid: Option<libc::pid_t>,
}

impl ShellGroupGuard {
    fn disarm(&mut self) -> Option<libc::pid_t> {
        self.pid.take()
    }
}

impl Drop for ShellGroupGuard {
    fn drop(&mut self) {
        if let Some(pid) = self.pid {
            sys::kill_process_group(pid, libc::SIGKILL);
            let _ = sys::waitpid_blocking(pid);
        }
    }
}

fn main() {
    let args: Vec<OsString> = std::env::args_os().collect();

    if args.len() >= 3 && args[1].as_bytes() == b"--shell" {
        match run_owned_shell(&args[2..], false) {
            Ok(code) => process::exit(i32::from(code)),
            Err(_) => process::exit(1),
        }
    }

    if args.len() >= 3 && args[1].as_bytes() == b"--shell-input" {
        match run_owned_shell(&args[2..], true) {
            Ok(code) => process::exit(i32::from(code)),
            Err(_) => process::exit(1),
        }
    }

    if args.len() != 4 {
        write_helper_error(b"usage: minga-hook-runner <timeout_ms> <payload_len> <command>");
        process::exit(2);
    }

    let Some(timeout_ms) = std::str::from_utf8(args[1].as_bytes())
        .ok()
        .and_then(|s| s.parse::<u64>().ok())
    else {
        write_helper_error(b"invalid timeout_ms");
        process::exit(2);
    };

    let Some(payload_len) = std::str::from_utf8(args[2].as_bytes())
        .ok()
        .and_then(|s| s.parse::<usize>().ok())
    else {
        write_helper_error(b"invalid payload_len");
        process::exit(2);
    };

    let mut payload = vec![0u8; payload_len];
    match sys::read_exact_fd(sys::STDIN_FD, &mut payload) {
        Ok(true) => {}
        Ok(false) => {
            write_helper_error(b"stdin ended before payload was complete");
            process::exit(2);
        }
        Err(err) => {
            write_helper_error(format!("hook runner failed: {err}").as_bytes());
            process::exit(2);
        }
    }

    match run_hook(args[3].as_bytes(), &payload, timeout_ms) {
        Ok(result) => write_result(&result),
        Err(err) => {
            write_helper_error(format!("hook runner failed: {err}").as_bytes());
            process::exit(2);
        }
    }
}

fn run_owned_shell(args: &[OsString], with_input: bool) -> io::Result<u8> {
    if args.len() > 6 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "too many shell arguments",
        ));
    }

    let devnull = sys::open_path(c"/dev/null", libc::O_RDONLY, 0)?;
    let mut input_pipe = if with_input {
        let (r, w) = sys::pipe_fds()?;
        (Some(r), Some(w))
    } else {
        (None, None)
    };

    let mut c_args = Vec::with_capacity(args.len() + 2);
    c_args.push(c"/bin/sh".to_owned());
    c_args.push(c"-c".to_owned());
    for arg in args {
        c_args.push(
            CString::new(arg.as_bytes())
                .map_err(|err| io::Error::new(io::ErrorKind::InvalidInput, err))?,
        );
    }
    let mut argv: Vec<*const libc::c_char> = c_args.iter().map(|s| s.as_ptr()).collect();
    argv.push(ptr::null());

    let pid = match sys::fork()? {
        ForkResult::Child => {
            if sys::setpgid(0, 0).is_err() {
                sys::exit_immediately(127);
            }
            let _ = sys::set_signal_default(libc::SIGPIPE);
            let stdin_source = input_pipe
                .0
                .as_ref()
                .map_or_else(|| devnull.as_raw_fd(), AsRawFd::as_raw_fd);
            if sys::dup2(stdin_source, sys::STDIN_FD).is_err() {
                sys::exit_immediately(127);
            }
            forget_if_stdio(devnull);
            if let Some(fd) = input_pipe.0 {
                forget_if_stdio(fd);
            }
            if let Some(fd) = input_pipe.1 {
                forget_if_stdio(fd);
            }
            let _ = sys::execve_with_environ(c"/bin/sh", &argv);
            sys::exit_immediately(127);
        }
        ForkResult::Parent(pid) => pid,
    };

    // Establish the process group before cancellation; if exec won the race, child already set it.
    let _ = sys::setpgid(pid, pid);
    let mut guard = ShellGroupGuard { pid: Some(pid) };

    drop(devnull);
    drop(input_pipe.0.take());

    if let Some(ref writer) = input_pipe.1 {
        sys::set_nonblocking(writer.as_raw_fd())?;
        // Only the runner ignores SIGPIPE so a command closing stdin turns writes into EPIPE.
        let _ = sys::set_signal_ignore(libc::SIGPIPE);
    }

    let mut pending = Vec::new();
    let mut close_input_when_written = false;
    let mut output_drained = args.len() == 1;
    let mut child_exited = false;
    let mut reaped_status: Option<sys::WaitStatus> = None;
    #[cfg(target_os = "linux")]
    let pidfd = sys::linux::pidfd_open(pid).ok();

    loop {
        let writing = input_pipe.1.is_some() && !pending.is_empty();
        let write_fd = if writing {
            input_pipe.1.as_ref().map_or(-1, AsRawFd::as_raw_fd)
        } else {
            -1
        };
        #[cfg(target_os = "linux")]
        let (wait_fd, poll_timeout) = match pidfd.as_ref() {
            Some(fd) if !child_exited => (fd.as_raw_fd(), -1),
            Some(_) => (-1, -1),
            None => (-1, 10),
        };
        #[cfg(not(target_os = "linux"))]
        let (wait_fd, poll_timeout) = (-1, 10);
        let mut pollfds = [
            libc::pollfd {
                fd: sys::STDIN_FD,
                events: libc::POLLIN,
                revents: 0,
            },
            libc::pollfd {
                fd: write_fd,
                events: libc::POLLOUT,
                revents: 0,
            },
            libc::pollfd {
                fd: wait_fd,
                events: libc::POLLIN,
                revents: 0,
            },
        ];
        let _ = sys::poll(&mut pollfds, poll_timeout)?;

        if pollfds[0].revents != 0 {
            match read_shell_control(
                &mut pending,
                &mut close_input_when_written,
                &mut output_drained,
                input_pipe.1.is_some(),
            )? {
                ControlRequest::None => {}
                ControlRequest::Cancel => {
                    sys::kill_process_group(pid, libc::SIGTERM);
                    reaped_status = wait_for_group_exit_or_grace(pid, shell_kill_grace_ms())?;
                    sys::kill_process_group(pid, libc::SIGKILL);
                    break;
                }
            }
        }

        if !pending.is_empty() && pollfds[1].revents != 0 {
            write_pending_input(&mut pending, &mut input_pipe.1);
        }

        if close_input_when_written && pending.is_empty() {
            input_pipe.1 = None;
        }

        if !child_exited
            && sys::waitid_pid(pid, libc::WEXITED | libc::WNOWAIT | libc::WNOHANG)?.is_some()
        {
            child_exited = true;
        }
        if output_drained && child_exited {
            break;
        }
    }

    let _ = guard.disarm();
    // Kill orphaned background children remaining in the process group before reaping the leader.
    sys::kill_process_group(pid, libc::SIGKILL);
    let status = match reaped_status {
        Some(status) => status,
        None => sys::waitpid_blocking(pid)?.1,
    };
    Ok(status.shell_exit_code())
}

fn shell_kill_grace_ms() -> i32 {
    parse_shell_kill_grace_ms(std::env::var("MINGA_SHELL_KILL_GRACE_MS").ok().as_deref())
}

fn parse_shell_kill_grace_ms(raw: Option<&str>) -> i32 {
    match raw.and_then(|value| value.trim().parse::<i32>().ok()) {
        Some(ms) if (0..=SHELL_KILL_GRACE_MS).contains(&ms) => ms,
        _ => SHELL_KILL_GRACE_MS,
    }
}

fn process_group_alive(pgid: libc::pid_t) -> bool {
    if pgid <= 0 {
        return false;
    }
    match sys::kill(-pgid, 0) {
        Ok(()) => true,
        Err(err) => err.raw_os_error() != Some(libc::ESRCH),
    }
}

fn wait_for_group_exit_or_grace(
    pid: libc::pid_t,
    grace_ms: i32,
) -> io::Result<Option<sys::WaitStatus>> {
    if grace_ms <= 0 {
        return Ok(None);
    }
    let deadline = Instant::now() + Duration::from_millis(grace_ms as u64);
    let mut reaped = None;
    loop {
        if reaped.is_none()
            && let Some((_, status)) = sys::waitpid_nohang(pid)?
        {
            reaped = Some(status);
        }
        if reaped.is_some() && !process_group_alive(pid) {
            return Ok(reaped);
        }
        let now = Instant::now();
        if now >= deadline {
            return Ok(reaped);
        }
        let remaining_ms = deadline.saturating_duration_since(now).as_millis();
        let step_ms = remaining_ms.clamp(1, 10) as i32;
        sys::sleep_ms(step_ms)?;
    }
}

fn read_shell_control(
    pending: &mut Vec<u8>,
    close_input_when_written: &mut bool,
    output_drained: &mut bool,
    input_open: bool,
) -> io::Result<ControlRequest> {
    let mut request = [0u8; 1];
    let count = loop {
        match sys::read_fd(sys::STDIN_FD, &mut request) {
            Ok(n) => break n,
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(err) => return Err(err),
        }
    };
    if count != 1 {
        return Ok(ControlRequest::Cancel);
    }

    match request[0] {
        CONTROL_OUTPUT_DRAINED => {
            *output_drained = true;
            Ok(ControlRequest::None)
        }
        CONTROL_INPUT => {
            let mut header = [0u8; 4];
            if !sys::read_exact_fd(sys::STDIN_FD, &mut header)? {
                return Ok(ControlRequest::Cancel);
            }
            let len = decode_length(header) as usize;
            let mut remaining = len;
            let mut chunk = [0u8; 4096];
            let accept = input_open
                && !*close_input_when_written
                && len <= MAX_PENDING_INPUT
                && pending.len() <= MAX_PENDING_INPUT - len;
            while remaining > 0 {
                let take = remaining.min(chunk.len());
                if !sys::read_exact_fd(sys::STDIN_FD, &mut chunk[..take])? {
                    return Ok(ControlRequest::Cancel);
                }
                if accept {
                    pending.extend_from_slice(&chunk[..take]);
                }
                remaining -= take;
            }
            Ok(ControlRequest::None)
        }
        CONTROL_CLOSE_INPUT => {
            *close_input_when_written = true;
            Ok(ControlRequest::None)
        }
        _ => Ok(ControlRequest::Cancel),
    }
}

fn write_pending_input(pending: &mut Vec<u8>, writer: &mut Option<OwnedFd>) {
    let Some(fd) = writer.as_ref().map(AsRawFd::as_raw_fd) else {
        return;
    };
    match sys::write_fd(fd, pending) {
        Ok(written) => {
            pending.drain(..written);
        }
        Err(err) if err.kind() == io::ErrorKind::WouldBlock => {}
        Err(err) if err.kind() == io::ErrorKind::Interrupted => {}
        Err(_) => {
            pending.clear();
            *writer = None;
        }
    }
}

fn run_hook(command: &[u8], payload: &[u8], timeout_ms: u64) -> io::Result<HookResult> {
    let (stdin_r, stdin_w) = sys::pipe_fds()?;
    let (stderr_r, stderr_w) = sys::pipe_fds()?;
    let devnull = sys::open_path(c"/dev/null", libc::O_WRONLY, 0)?;

    let command_cstr =
        CString::new(command).map_err(|err| io::Error::new(io::ErrorKind::InvalidInput, err))?;
    let argv = [
        c"/bin/sh".as_ptr(),
        c"-c".as_ptr(),
        command_cstr.as_ptr(),
        ptr::null(),
    ];

    let pid = match sys::fork()? {
        ForkResult::Child => {
            let _ = sys::setsid();
            let _ = sys::set_signal_default(libc::SIGPIPE);
            drop(stdin_w);
            drop(stderr_r);
            if sys::dup2(stdin_r.as_raw_fd(), sys::STDIN_FD).is_err()
                || sys::dup2(devnull.as_raw_fd(), sys::STDOUT_FD).is_err()
                || sys::dup2(stderr_w.as_raw_fd(), sys::STDERR_FD).is_err()
            {
                sys::exit_immediately(127);
            }
            forget_if_stdio(stdin_r);
            forget_if_stdio(stderr_w);
            forget_if_stdio(devnull);
            let _ = sys::execve_with_environ(c"/bin/sh", &argv);
            sys::exit_immediately(127);
        }
        ForkResult::Parent(pid) => pid,
    };

    drop(stdin_r);
    drop(stderr_w);
    drop(devnull);

    let _ = sys::set_signal_ignore(libc::SIGPIPE);
    sys::set_nonblocking(stdin_w.as_raw_fd())?;
    sys::set_nonblocking(stderr_r.as_raw_fd())?;

    let mut stdin_writer = if payload.is_empty() {
        drop(stdin_w);
        None
    } else {
        Some(stdin_w)
    };
    let mut stderr_reader = Some(stderr_r);
    let mut stderr_capture = StderrCapture::default();

    let start = Instant::now();
    let deadline = start
        .checked_add(Duration::from_millis(timeout_ms))
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "invalid timeout"))?;
    let kill_deadline = deadline + HOOK_KILL_GRACE;

    let mut payload_offset = 0usize;
    let mut timed_out = false;
    let mut zombie_wait_ms: u128 = 1;
    #[cfg(target_os = "linux")]
    let pidfd = sys::linux::pidfd_open(pid).ok();
    let status;

    loop {
        let now = Instant::now();
        if now >= deadline && !timed_out {
            timed_out = true;
            sys::kill_process_group(pid, libc::SIGTERM);
        }
        if timed_out && now >= kill_deadline {
            sys::kill_process_group(pid, libc::SIGKILL);
        }

        if (!timed_out || now >= kill_deadline)
            && let Some((wpid, st)) = sys::waitpid_nohang(pid)?
            && wpid == pid
        {
            status = st;
            break;
        }

        let stdin_fd = match stdin_writer.as_ref() {
            Some(fd) if payload_offset < payload.len() => fd.as_raw_fd(),
            _ => -1,
        };
        let stderr_fd = stderr_reader.as_ref().map_or(-1, AsRawFd::as_raw_fd);
        #[cfg(target_os = "linux")]
        let wait_pid_fd = match pidfd.as_ref() {
            Some(fd) if !timed_out || now >= kill_deadline => fd.as_raw_fd(),
            _ => -1,
        };
        #[cfg(not(target_os = "linux"))]
        let wait_pid_fd = -1;
        let mut pollfds = [
            libc::pollfd {
                fd: stdin_fd,
                events: libc::POLLOUT,
                revents: 0,
            },
            libc::pollfd {
                fd: stderr_fd,
                events: libc::POLLIN,
                revents: 0,
            },
            libc::pollfd {
                fd: wait_pid_fd,
                events: libc::POLLIN,
                revents: 0,
            },
        ];

        let target = if timed_out { kill_deadline } else { deadline };
        let remaining_ms = if now >= target {
            0
        } else {
            let cap = if wait_pid_fd >= 0 {
                // With pidfd, poll wakes immediately on child exit; only wake for the deadline.
                i32::MAX as u128
            } else if stdin_writer.is_none() && stderr_reader.is_none() && !timed_out {
                let current = zombie_wait_ms;
                zombie_wait_ms = (zombie_wait_ms * 2).min(50);
                current
            } else {
                50
            };
            let millis = target.saturating_duration_since(now).as_millis();
            (millis.clamp(1, cap)) as i32
        };
        let _ = sys::poll(&mut pollfds, remaining_ms);

        if pollfds[0].revents != 0
            && let Some(ref writer) = stdin_writer
        {
            match sys::write_fd(writer.as_raw_fd(), &payload[payload_offset..]) {
                Ok(n) => {
                    payload_offset += n;
                    if payload_offset >= payload.len() {
                        stdin_writer = None;
                    }
                }
                Err(err) if err.kind() == io::ErrorKind::WouldBlock => {}
                Err(err) if err.kind() == io::ErrorKind::Interrupted => {}
                Err(err) if err.kind() == io::ErrorKind::BrokenPipe => {
                    stdin_writer = None;
                }
                Err(err) => return Err(err),
            }
        }

        if pollfds[1].revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) != 0
            && let Some(ref reader) = stderr_reader
        {
            let mut read_buf = [0u8; 16384];
            match sys::read_fd(reader.as_raw_fd(), &mut read_buf) {
                Ok(0) => stderr_reader = None,
                Ok(n) => stderr_capture.append(&read_buf[..n]),
                Err(err)
                    if err.kind() == io::ErrorKind::WouldBlock
                        || err.kind() == io::ErrorKind::Interrupted => {}
                Err(err) => return Err(err),
            }
        }
    }

    // Drain any buffered stderr written just before the child exited.
    if let Some(ref reader) = stderr_reader {
        let mut read_buf = [0u8; 16384];
        loop {
            match sys::read_fd(reader.as_raw_fd(), &mut read_buf) {
                Ok(0) => break,
                Ok(n) => stderr_capture.append(&read_buf[..n]),
                Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
                Err(err) if err.kind() == io::ErrorKind::WouldBlock => break,
                Err(err) => return Err(err),
            }
        }
    }

    if timed_out {
        return Ok(HookResult {
            status: HookStatus::Veto,
            exit_status: None,
            timed_out: true,
            stderr: stderr_capture.buf,
        });
    }

    if status.if_exited() {
        let code = (status.exit_status() & 0xff) as u8;
        let hook_status = if code == 0 {
            HookStatus::Allow
        } else {
            HookStatus::Veto
        };
        return Ok(HookResult {
            status: hook_status,
            exit_status: Some(code),
            timed_out: false,
            stderr: stderr_capture.buf,
        });
    }

    Ok(HookResult {
        status: HookStatus::Veto,
        exit_status: None,
        timed_out: false,
        stderr: stderr_capture.buf,
    })
}

fn forget_if_stdio(fd: OwnedFd) {
    if fd.as_raw_fd() <= 2 {
        std::mem::forget(fd);
    }
}

fn write_result(result: &HookResult) {
    let mut out = String::with_capacity(result.stderr.len() + 128);
    match result.status {
        HookStatus::Allow => out.push_str("{\"status\":\"allow\",\"stderr\":"),
        HookStatus::Veto => out.push_str("{\"status\":\"veto\",\"stderr\":"),
    }
    push_json_bytes(&mut out, &result.stderr);
    if result.status == HookStatus::Veto {
        if result.timed_out {
            out.push_str(",\"reason\":{\"type\":\"timeout\"}}");
        } else if let Some(code) = result.exit_status {
            out.push_str(",\"reason\":{\"type\":\"exit\",\"status\":");
            out.push_str(&code.to_string());
            out.push_str("}}");
        } else {
            out.push_str(",\"reason\":{\"type\":\"failed\"}}");
        }
    } else {
        out.push('}');
    }
    let stdout = io::stdout();
    let mut handle = stdout.lock();
    let _ = handle.write_all(out.as_bytes());
    let _ = handle.flush();
}

fn write_helper_error(message: &[u8]) {
    let mut out = String::from("{\"status\":\"error\",\"message\":");
    push_json_bytes(&mut out, message);
    out.push('}');
    let stdout = io::stdout();
    let mut handle = stdout.lock();
    let _ = handle.write_all(out.as_bytes());
    let _ = handle.flush();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stderr_capture_appends_truncation_marker_once() {
        let mut cap = StderrCapture::default();
        let chunk = vec![b'x'; 80_000];
        cap.append(&chunk);
        cap.append(&chunk);

        assert!(cap.truncated);
        assert!(cap.buf.len() <= STDERR_LIMIT + TRUNCATION_MARKER.len());
        assert!(cap.buf.ends_with(TRUNCATION_MARKER));
    }

    #[test]
    fn format_hook_result_matches_expected_json_shapes() {
        let mut out = String::new();
        push_json_bytes(&mut out, b"hello \"world\"\n");
        assert_eq!(out, "\"hello \\\"world\\\"\\n\"");
    }

    #[test]
    fn parse_shell_kill_grace_ms_uses_override_or_default() {
        assert_eq!(parse_shell_kill_grace_ms(None), SHELL_KILL_GRACE_MS);
        assert_eq!(parse_shell_kill_grace_ms(Some("50")), 50);
        assert_eq!(parse_shell_kill_grace_ms(Some("0")), 0);
        assert_eq!(parse_shell_kill_grace_ms(Some("1000")), SHELL_KILL_GRACE_MS);
        assert_eq!(parse_shell_kill_grace_ms(Some("1001")), SHELL_KILL_GRACE_MS);
        assert_eq!(parse_shell_kill_grace_ms(Some("5000")), SHELL_KILL_GRACE_MS);
        assert_eq!(parse_shell_kill_grace_ms(Some("-1")), SHELL_KILL_GRACE_MS);
        assert_eq!(parse_shell_kill_grace_ms(Some("abc")), SHELL_KILL_GRACE_MS);
    }

    #[test]
    fn wait_for_group_exit_or_grace_waits_for_descendant_cleanup_after_leader_exits() {
        use std::fs;
        use std::os::unix::process::CommandExt;
        use std::process::Command;

        let dir =
            std::env::temp_dir().join(format!("minga-hook-runner-grace-test-{}", process::id()));
        let _ = fs::create_dir_all(&dir);
        let ready = dir.join("ready");
        let cleaned = dir.join("cleaned");
        let _ = fs::remove_file(&ready);
        let _ = fs::remove_file(&cleaned);

        // Descendant traps TERM, waits 80ms, writes `cleaned`, and exits.
        // Leader exits immediately on TERM so leader exit precedes descendant exit.
        let script = format!(
            "(trap 'sleep 0.08; printf ok > \"{}\"; exit 0' TERM; printf ready > \"{}\"; while true; do sleep 0.01; done) & exec sleep 30",
            cleaned.display(),
            ready.display()
        );

        let mut cmd = Command::new("/bin/sh");
        cmd.arg("-c").arg(script);
        #[allow(unsafe_code)]
        unsafe {
            cmd.pre_exec(|| {
                if libc::setpgid(0, 0) != 0 {
                    return Err(io::Error::last_os_error());
                }
                Ok(())
            });
        }

        let mut child = cmd.spawn().expect("spawn test process group");
        let pid = child.id() as libc::pid_t;

        let ready_deadline = Instant::now() + Duration::from_secs(2);
        while !ready.exists() && Instant::now() < ready_deadline {
            std::thread::sleep(Duration::from_millis(5));
        }
        assert!(ready.exists(), "descendant did not become ready");

        sys::kill_process_group(pid, libc::SIGTERM);
        let reaped =
            wait_for_group_exit_or_grace(pid, SHELL_KILL_GRACE_MS).expect("grace wait failed");
        sys::kill_process_group(pid, libc::SIGKILL);
        if reaped.is_none() {
            let _ = child.wait();
        } else {
            let _ = child.try_wait();
        }

        let contents = fs::read_to_string(&cleaned).unwrap_or_default();
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(contents, "ok");
    }
}
