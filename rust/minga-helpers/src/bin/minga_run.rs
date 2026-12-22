//! Private packet4 PTY runner for Minga. Output credit never owns process lifetime.

use std::collections::HashSet;
use std::ffi::{CString, OsString};
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::process;

use minga_helpers::frame::{MAX_PAYLOAD, decode_length, encode_header};
use minga_helpers::pty::{Command, Message, Run, RunResult};
use minga_helpers::sys;

const VERSION: u16 = 1;

const TAG_READY: u8 = 1;
const TAG_DATA: u8 = 2;
const TAG_SETTLE: u8 = 3;
const TAG_DEMAND: u8 = 5;
const TAG_STOP: u8 = 6;

const FIXED_ENV: [&str; 7] = [
    "TERM=xterm-256color",
    "PAGER=cat",
    "GIT_PAGER=cat",
    "MANPAGER=cat",
    "GH_PAGER=cat",
    "BUILDKIT_PROGRESS=plain",
    "CARGO_TERM_PROGRESS_WHEN=never",
];

const SECRET_NAMES: [&[u8]; 10] = [
    b"OPENAI_API_KEY",
    b"GOOGLE_API_KEY",
    b"OPENROUTER_API_KEY",
    b"GROQ_API_KEY",
    b"MISTRAL_API_KEY",
    b"DEEPSEEK_API_KEY",
    b"MINGA_GATEWAY_TOKEN",
    b"MINGA_COOKIE",
    b"RELEASE_COOKIE",
    b"MINGA_LAUNCH_NONCE",
];

fn main() {
    let _ = sys::set_signal_ignore(libc::SIGPIPE);
    let _ = sys::set_signal_default(libc::SIGCHLD);
    let _ = sys::reset_signal_mask();

    let args: Vec<OsString> = std::env::args_os().collect();
    if sys::set_nonblocking(sys::STDIN_FD).is_err() || sys::set_nonblocking(sys::STDOUT_FD).is_err()
    {
        process::exit(1);
    }

    let mut channel = Channel::new();
    let Ok(command) = command_from_args(&args) else {
        channel.setup_failure();
        return;
    };
    let Ok(mut run) = Run::start(&command) else {
        channel.setup_failure();
        return;
    };

    let served = channel.serve(&mut run);
    drop(run);
    if served.is_err() {
        process::exit(1);
    }
}

fn env_name(entry: &[u8]) -> Option<&[u8]> {
    let eq = entry.iter().position(|&b| b == b'=')?;
    Some(&entry[..eq])
}

fn command_from_args(args: &[OsString]) -> Result<Command, ()> {
    if args.len() < 4 || args[1].as_bytes() != b"--protocol=1" {
        return Err(());
    }
    let cwd_bytes = args[2].as_bytes();
    if cwd_bytes.first() != Some(&b'/') {
        return Err(());
    }
    let cwd = CString::new(cwd_bytes).map_err(|_| ())?;
    let text = CString::new(args[3].as_bytes()).map_err(|_| ())?;

    let mut env = Vec::new();
    let mut seen_names: HashSet<Vec<u8>> = HashSet::new();

    for entry in &args[4..] {
        let entry_bytes = entry.as_bytes();
        let name = env_name(entry_bytes).ok_or(())?;
        if name.is_empty() {
            return Err(());
        }
        if name.starts_with(b"ANTHROPIC_") {
            continue;
        }
        if SECRET_NAMES.contains(&name) {
            continue;
        }
        if FIXED_ENV
            .iter()
            .any(|fixed| env_name(fixed.as_bytes()) == Some(name))
        {
            continue;
        }
        if !seen_names.insert(name.to_vec()) {
            return Err(());
        }
        env.push(CString::new(entry_bytes).map_err(|_| ())?);
    }

    for fixed in FIXED_ENV {
        env.push(CString::new(fixed).map_err(|_| ())?);
    }

    Ok(Command { cwd, text, env })
}

struct Channel {
    frame: Vec<u8>,
    len: usize,
    sent: usize,
    request: [u8; 5],
    request_len: usize,
    pending: bool,
    stopping: bool,
    closed: bool,
    invalid: bool,
}

impl Channel {
    fn new() -> Self {
        Self {
            frame: vec![0u8; 5 + MAX_PAYLOAD],
            len: 0,
            sent: 0,
            request: [0u8; 5],
            request_len: 0,
            pending: false,
            stopping: false,
            closed: false,
            invalid: false,
        }
    }

    fn setup_failure(&mut self) {
        self.queue_settle(RunResult::SetupFailed, 0);
        let _ = self.flush();
    }

    fn queue(&mut self, tag: u8, payload_len: usize) {
        self.frame[..5].copy_from_slice(&encode_header(tag, payload_len));
        self.len = 5 + payload_len;
        self.sent = 0;
    }

    fn queue_settle(&mut self, result: RunResult, detail: u32) {
        self.frame[5] = result as u8;
        self.frame[6..10].copy_from_slice(&detail.to_be_bytes());
        self.queue(TAG_SETTLE, 5);
    }

    fn flush(&mut self) -> Result<(), ()> {
        while self.sent < self.len {
            match sys::write_fd(sys::STDOUT_FD, &self.frame[self.sent..self.len]) {
                Ok(0) => return Err(()),
                Ok(n) => self.sent += n,
                Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
                Err(err) if err.kind() == io::ErrorKind::WouldBlock => return Ok(()),
                Err(_) => return Err(()),
            }
        }
        Ok(())
    }

    fn read_control(&mut self) -> Result<(), ()> {
        if self.closed || self.invalid {
            return Ok(());
        }
        match sys::read_fd(sys::STDIN_FD, &mut self.request[self.request_len..]) {
            Ok(0) => {
                self.closed = true;
                self.stopping = true;
                return Ok(());
            }
            Ok(n) => self.request_len += n,
            Err(err)
                if err.kind() == io::ErrorKind::WouldBlock
                    || err.kind() == io::ErrorKind::Interrupted =>
            {
                return Ok(());
            }
            Err(_) => return Err(()),
        }

        if self.request_len >= 4 {
            let len_bytes: [u8; 4] = self.request[..4].try_into().map_err(|_| ())?;
            if decode_length(len_bytes) != 1 {
                self.invalid = true;
                self.stopping = true;
                return Ok(());
            }
        }
        if self.request_len != self.request.len() {
            return Ok(());
        }
        self.request_len = 0;
        match self.request[4] {
            TAG_DEMAND => {
                if self.pending || self.stopping {
                    self.invalid = true;
                    self.stopping = true;
                } else {
                    self.pending = true;
                }
            }
            TAG_STOP => self.stopping = true,
            _ => {
                self.invalid = true;
                self.stopping = true;
            }
        }
        Ok(())
    }

    fn serve(&mut self, run: &mut Run) -> Result<(), ()> {
        let mut message: Message = [0u8; 5];
        let mut message_len = 0usize;
        let mut announced = false;
        let mut started = false;
        let mut result: Option<(RunResult, u32)> = None;
        let mut terminal_queued = false;

        loop {
            // Nonblocking control reads stay independent of PTY and stdout readiness.
            self.read_control()?;
            if self.stopping {
                run.stop();
            }
            if self.sent < self.len {
                self.flush()?;
            }
            if self.len != 0 && self.sent == self.len {
                let tag = self.frame[4];
                self.len = 0;
                self.sent = 0;
                if tag == TAG_READY && !self.stopping {
                    run.launch().map_err(|_| ())?;
                    started = true;
                }
                if tag == TAG_DATA {
                    self.pending = false;
                }
                if terminal_queued {
                    let cleanup_failed = matches!(result, Some((RunResult::CleanupFailed, _)));
                    if self.invalid || cleanup_failed {
                        return Err(());
                    }
                    return Ok(());
                }
            }

            if result.is_none() && (announced || self.len == 0) {
                match sys::read_fd(run.status_fd(), &mut message[message_len..]) {
                    Ok(0) => return Err(()),
                    Ok(n) => message_len += n,
                    Err(err)
                        if err.kind() == io::ErrorKind::WouldBlock
                            || err.kind() == io::ErrorKind::Interrupted => {}
                    Err(_) => return Err(()),
                }
                if message_len == message.len() {
                    message_len = 0;
                    let detail =
                        u32::from_be_bytes([message[1], message[2], message[3], message[4]]);
                    if !announced {
                        announced = true;
                        if detail != 0 {
                            self.frame[5..7].copy_from_slice(&VERSION.to_be_bytes());
                            self.frame[7..11].copy_from_slice(&detail.to_be_bytes());
                            self.queue(TAG_READY, 6);
                        }
                    } else {
                        let kind = RunResult::try_from(message[0])?;
                        result = Some((kind, detail));
                        run.finished();
                    }
                }
            }

            if self.len == 0 {
                // Stop admits at most the final outstanding demand; normal exit retains bytes until demanded.
                let is_setup_failed = matches!(result, Some((RunResult::SetupFailed, _)));
                let may_read = self.pending
                    && started
                    && (!self.stopping || result.is_some())
                    && !is_setup_failed;
                if may_read {
                    match sys::read_fd(run.master_fd(), &mut self.frame[5..]) {
                        Ok(n) if n > 0 => self.queue(TAG_DATA, n),
                        Err(err)
                            if err.kind() != io::ErrorKind::WouldBlock
                                && err.kind() != io::ErrorKind::Interrupted
                                && err.raw_os_error() != Some(libc::EIO) =>
                        {
                            return Err(());
                        }
                        Err(err) if err.kind() == io::ErrorKind::Interrupted => {}
                        _ if result.is_some() => {
                            self.pending = false;
                            self.stopping = true;
                        }
                        _ => {}
                    }
                }

                if self.len == 0
                    && let Some((kind, detail)) = result
                    && (self.stopping
                        || matches!(kind, RunResult::SetupFailed | RunResult::CleanupFailed))
                {
                    self.queue_settle(kind, detail);
                    terminal_queued = true;
                }
            }

            if (self.closed || self.invalid) && self.len != 0 && self.sent != self.len {
                // EOF and malformed control revoke the owner channel immediately if response cannot flush.
                self.flush()?;
                if self.sent != self.len {
                    return Err(());
                }
            }

            let mut fds = [
                libc::pollfd {
                    fd: if self.closed || self.invalid {
                        -1
                    } else {
                        sys::STDIN_FD
                    },
                    events: libc::POLLIN,
                    revents: 0,
                },
                libc::pollfd {
                    fd: sys::STDOUT_FD,
                    events: if self.sent < self.len {
                        libc::POLLOUT
                    } else {
                        0
                    },
                    revents: 0,
                },
                libc::pollfd {
                    fd: if result.is_none() {
                        run.status_fd()
                    } else {
                        -1
                    },
                    events: libc::POLLIN,
                    revents: 0,
                },
                libc::pollfd {
                    fd: if self.pending && started && self.len == 0 && !self.stopping {
                        run.master_fd()
                    } else {
                        -1
                    },
                    events: libc::POLLIN,
                    revents: 0,
                },
            ];
            sys::poll(&mut fds, 10).map_err(|_| ())?;
            if fds[1].revents & (libc::POLLHUP | libc::POLLERR | libc::POLLNVAL) != 0 {
                return Err(());
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn os_args(items: &[&str]) -> Vec<OsString> {
        items.iter().map(OsString::from).collect()
    }

    #[test]
    fn command_from_args_filters_secrets_and_overrides_fixed_env() {
        let args = os_args(&[
            "minga-run",
            "--protocol=1",
            "/tmp",
            "echo ok",
            "EXPLICIT=provided",
            "TERM=bad",
            "OPENAI_API_KEY=secret",
            "ANTHROPIC_API_KEY=secret",
            "MINGA_GATEWAY_TOKEN=secret",
        ]);
        let cmd = command_from_args(&args).expect("valid command");
        let env_strs: Vec<&str> = cmd.env.iter().map(|c| c.to_str().unwrap()).collect();
        assert!(env_strs.contains(&"EXPLICIT=provided"));
        assert!(env_strs.contains(&"TERM=xterm-256color"));
        assert!(!env_strs.contains(&"TERM=bad"));
        assert!(!env_strs.iter().any(|e| e.starts_with("OPENAI_API_KEY=")));
        assert!(!env_strs.iter().any(|e| e.starts_with("ANTHROPIC_")));
        assert!(
            !env_strs
                .iter()
                .any(|e| e.starts_with("MINGA_GATEWAY_TOKEN="))
        );
    }

    #[test]
    fn command_from_args_rejects_bad_protocol_relative_cwd_and_duplicate_env() {
        assert!(command_from_args(&os_args(&["minga-run", "--protocol=0", "/tmp", "ls"])).is_err());
        assert!(command_from_args(&os_args(&["minga-run", "--protocol=1", "rel", "ls"])).is_err());
        assert!(
            command_from_args(&os_args(&[
                "minga-run",
                "--protocol=1",
                "/tmp",
                "ls",
                "FOO=1",
                "FOO=2"
            ]))
            .is_err()
        );
        assert!(
            command_from_args(&os_args(&[
                "minga-run",
                "--protocol=1",
                "/tmp",
                "ls",
                "NO_EQ"
            ]))
            .is_err()
        );
    }
}
