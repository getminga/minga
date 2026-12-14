//! Isolated POSIX syscall wrappers for `minga-mcp`.

use std::sync::atomic::{AtomicBool, Ordering};

/// `O_NOFOLLOW` flag for `open(2)` to reject symlinks atomically.
pub const O_NOFOLLOW: i32 = libc::O_NOFOLLOW;

/// `O_NONBLOCK` flag for `open(2)` to avoid blocking on non-regular files (e.g. FIFOs).
pub const O_NONBLOCK: i32 = libc::O_NONBLOCK;

static SIGNALS_INSTALLED: AtomicBool = AtomicBool::new(false);

/// Returns the effective user ID of the current process.
#[allow(unsafe_code)]
pub fn current_euid() -> u32 {
    // SAFETY: `geteuid` takes no pointers and always succeeds per POSIX.
    unsafe { libc::geteuid() }
}

#[allow(unsafe_code)]
extern "C" fn exit_on_signal(_sig: libc::c_int) {
    // SAFETY: `_exit` is async-signal-safe per POSIX.1-2008.
    unsafe {
        libc::_exit(0);
    }
}

/// Installs SIGINT and SIGTERM handlers that exit with status 0, matching `go/mcp`.
#[allow(unsafe_code)]
pub fn install_signal_handlers() {
    if SIGNALS_INSTALLED.swap(true, Ordering::SeqCst) {
        return;
    }

    // SAFETY: `sigaction` is a standard POSIX struct initialized completely via `sigemptyset`
    // and valid function pointer `exit_on_signal`.
    unsafe {
        let mut sa: libc::sigaction = std::mem::zeroed();
        sa.sa_sigaction = exit_on_signal as *const () as usize;
        libc::sigemptyset(&raw mut sa.sa_mask);
        sa.sa_flags = 0;
        libc::sigaction(libc::SIGINT, &raw const sa, std::ptr::null_mut());
        libc::sigaction(libc::SIGTERM, &raw const sa, std::ptr::null_mut());
    }
}
