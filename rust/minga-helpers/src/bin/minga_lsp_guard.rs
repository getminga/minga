//! Process lifetime guard for language servers.
//!
//! Keeps stdio directly attached to the original BEAM Port pipes while tracking
//! and reaping the server and all its descendants when stdin closes.

use std::ffi::{CString, OsString};
use std::os::fd::AsRawFd;
use std::os::unix::ffi::OsStrExt;
use std::process;
use std::ptr;

use minga_helpers::sys::{self, WaitStatus};

fn main() {
    let args: Vec<OsString> = std::env::args_os().collect();
    if args.len() < 3 {
        process::exit(64);
    }

    let Ok(log_path) = CString::new(args[1].as_bytes()) else {
        eprintln!("minga-lsp-guard: opening stderr log: invalid path");
        process::exit(71);
    };
    let log_fd = match sys::open_path(
        &log_path,
        libc::O_WRONLY | libc::O_CREAT | libc::O_APPEND,
        0o666,
    ) {
        Ok(fd) => fd,
        Err(err) => {
            eprintln!("minga-lsp-guard: opening stderr log: {err}");
            process::exit(71);
        }
    };
    if let Err(err) = sys::dup2(log_fd.as_raw_fd(), sys::STDERR_FD) {
        eprintln!("minga-lsp-guard: opening stderr log: {err}");
        process::exit(71);
    }
    if log_fd.as_raw_fd() == sys::STDERR_FD {
        std::mem::forget(log_fd);
    } else {
        drop(log_fd);
    }

    // Keep direct children waitable and restore default SIGPIPE before spawning the server.
    let _ = sys::set_signal_default(libc::SIGCHLD);
    let _ = sys::set_signal_default(libc::SIGPIPE);

    #[cfg(target_os = "linux")]
    if let Err(err) = sys::linux::set_child_subreaper() {
        eprintln!("minga-lsp-guard: enabling child reaping: {err}");
        process::exit(71);
    }

    let mut c_args = Vec::with_capacity(args.len() - 2);
    for arg in &args[2..] {
        match CString::new(arg.as_bytes()) {
            Ok(cstr) => c_args.push(cstr),
            Err(err) => {
                eprintln!("minga-lsp-guard: starting language server: {err}");
                process::exit(71);
            }
        }
    }
    let mut argv: Vec<*const libc::c_char> = c_args.iter().map(|s| s.as_ptr()).collect();
    argv.push(ptr::null());

    let server = match sys::posix_spawn_setpgroup(&c_args[0], &argv) {
        Ok(pid) => pid,
        Err(err) => {
            eprintln!("minga-lsp-guard: starting language server: {err}");
            process::exit(71);
        }
    };

    match stop_and_reap(server) {
        Ok(status) => process::exit(i32::from(status.shell_exit_code())),
        Err(()) => process::exit(71),
    }
}

#[cfg(target_os = "macos")]
fn stop_and_reap(server: libc::pid_t) -> Result<WaitStatus, ()> {
    use minga_helpers::sys::darwin::{self, AuditToken, Kqueue};

    #[derive(Clone, Copy)]
    struct Descendant {
        pid: libc::pid_t,
        watch: usize,
        start_sec: u64,
        start_usec: u64,
        identity: AuditToken,
    }

    struct Tracker {
        queue: Kqueue,
        children: Vec<Descendant>,
        last_watch: usize,
    }

    impl Tracker {
        fn refresh_identity(entry: &mut Descendant) -> bool {
            if darwin::identity_is_live(&entry.identity) {
                return true;
            }
            let Some(id) = darwin::read_process_identity(entry.pid) else {
                return false;
            };
            if id.start_sec != entry.start_sec || id.start_usec != entry.start_usec {
                return false;
            }
            entry.identity = id.token;
            true
        }

        fn already_watched(&mut self, pid: libc::pid_t) -> bool {
            for entry in &mut self.children {
                if entry.pid == pid && Self::refresh_identity(entry) {
                    return true;
                }
            }
            false
        }

        fn remember(&mut self, mut child: Descendant) -> bool {
            self.last_watch += 1;
            child.watch = self.last_watch;
            if self.queue.watch_proc(child.pid, child.watch).is_err() {
                return false;
            }
            self.children.push(child);
            true
        }

        fn discover_children(&mut self, parent: libc::pid_t, parent_identity: Option<&AuditToken>) {
            for pid in darwin::list_child_pids(parent) {
                if self.already_watched(pid) {
                    continue;
                }
                let Some(info) = darwin::read_process_identity(pid) else {
                    continue;
                };
                if info.ppid != parent.cast_unsigned() {
                    continue;
                }
                if parent_identity.is_some_and(|id| !darwin::identity_is_live(id)) {
                    continue;
                }
                let child = Descendant {
                    pid,
                    watch: 0,
                    start_sec: info.start_sec,
                    start_usec: info.start_usec,
                    identity: info.token,
                };
                let token = child.identity;
                if self.remember(child) {
                    self.discover_children(pid, Some(&token));
                }
            }
        }
    }

    fn watch_until_closed(tracker: &mut Tracker, server: libc::pid_t) -> std::io::Result<()> {
        tracker.queue.register_read(sys::STDIN_FD)?;
        match tracker.queue.watch_proc(server, 0) {
            Ok(()) => {}
            Err(err) if err.raw_os_error() == Some(libc::ESRCH) => return Ok(()),
            Err(err) => return Err(err),
        }
        tracker.discover_children(server, None);

        let mut events = [libc::kevent {
            ident: 0,
            filter: 0,
            flags: 0,
            fflags: 0,
            data: 0,
            udata: ptr::null_mut(),
        }; 1];
        loop {
            let count = tracker.queue.poll_events(&mut events, None)?;
            if count == 0 {
                continue;
            }
            let event = events[0];
            if event.filter == libc::EVFILT_READ {
                if (event.flags & libc::EV_EOF) != 0 {
                    return Ok(());
                }
            } else if event.udata.is_null() {
                if (event.fflags & libc::NOTE_EXIT) != 0 {
                    return Ok(());
                }
                tracker.discover_children(server, None);
            } else {
                let watch = event.udata as usize;
                if let Some(idx) = tracker.children.iter().position(|c| c.watch == watch) {
                    if (event.fflags & libc::NOTE_EXIT) != 0 {
                        tracker.children.swap_remove(idx);
                    } else if Tracker::refresh_identity(&mut tracker.children[idx]) {
                        let pid = tracker.children[idx].pid;
                        let id = tracker.children[idx].identity;
                        tracker.discover_children(pid, Some(&id));
                    }
                }
            }
        }
    }

    let mut tracker_opt = Kqueue::new().ok().map(|queue| Tracker {
        queue,
        children: Vec::new(),
        last_watch: 0,
    });

    let watched_ok = match tracker_opt.as_mut() {
        Some(tracker) => match watch_until_closed(tracker, server) {
            Ok(()) => true,
            Err(err) => {
                eprintln!("minga-lsp-guard: watching language server: {err}");
                false
            }
        },
        None => {
            eprintln!("minga-lsp-guard: watching language server: failed to create kqueue");
            false
        }
    };

    // NOTE_EXIT arrives after reparenting on Darwin; freeze and collect survivors before SIGKILL.
    let _ = sys::kill(-server, libc::SIGSTOP);
    let _ = sys::kill(server, libc::SIGSTOP);

    if let Some(tracker) = tracker_opt.as_mut() {
        tracker.discover_children(server, None);
        let mut idx = 0;
        while idx < tracker.children.len() {
            if Tracker::refresh_identity(&mut tracker.children[idx]) {
                let pid = tracker.children[idx].pid;
                let id = tracker.children[idx].identity;
                if darwin::signal_with_audittoken(&id, libc::SIGSTOP) {
                    tracker.discover_children(pid, Some(&id));
                }
            }
            idx += 1;
        }
        for child in &tracker.children {
            let _ = darwin::signal_with_audittoken(&child.identity, libc::SIGKILL);
        }
    }

    let _ = sys::kill(-server, libc::SIGKILL);
    let _ = sys::kill(server, libc::SIGKILL);

    match sys::waitpid_blocking(server) {
        Ok((_, status)) if watched_ok => Ok(status),
        Ok(_) => Err(()),
        Err(err) => {
            eprintln!("minga-lsp-guard: reaping language server: {err}");
            Err(())
        }
    }
}

#[cfg(target_os = "linux")]
fn stop_and_reap(server: libc::pid_t) -> Result<WaitStatus, ()> {
    fn wait_for_close_or_exit(server: libc::pid_t) -> std::io::Result<()> {
        let child = match sys::linux::pidfd_open(server) {
            Ok(fd) => fd,
            Err(err) if err.raw_os_error() == Some(libc::ESRCH) => return Ok(()),
            Err(err) => return Err(err),
        };
        // With no requested stdin events, poll reports hangup even with unread bytes.
        let mut fds = [
            libc::pollfd {
                fd: sys::STDIN_FD,
                events: 0,
                revents: 0,
            },
            libc::pollfd {
                fd: child.as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            },
        ];
        let _ = sys::poll(&mut fds, -1)?;
        Ok(())
    }

    let watched_ok = match wait_for_close_or_exit(server) {
        Ok(()) => true,
        Err(err) => {
            eprintln!("minga-lsp-guard: watching language server: {err}");
            false
        }
    };

    let _ = sys::kill(-server, libc::SIGKILL);
    let _ = sys::kill(server, libc::SIGKILL);

    let mut server_status: Option<WaitStatus> = None;
    let mut backoff_ms = 1;
    for _pass in 0..110 {
        loop {
            match sys::waitpid_nohang(-1) {
                Ok(Some((pid, status))) => {
                    if pid == server {
                        server_status = Some(status);
                    }
                }
                Ok(None) => break,
                Err(err) if err.raw_os_error() == Some(libc::ECHILD) => {
                    if let Some(status) = server_status {
                        return if watched_ok { Ok(status) } else { Err(()) };
                    }
                    eprintln!("minga-lsp-guard: could not reap all language server processes");
                    return Err(());
                }
                Err(_) => {
                    eprintln!("minga-lsp-guard: could not reap all language server processes");
                    return Err(());
                }
            }
        }

        if sys::linux::kill_adopted_children().is_err() {
            break;
        }
        let _ = sys::sleep_ms(backoff_ms);
        backoff_ms = (backoff_ms * 2).min(10);
    }

    eprintln!("minga-lsp-guard: could not reap all language server processes");
    Err(())
}
