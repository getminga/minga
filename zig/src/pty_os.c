// Libc ABI adapters for pty.zig; keep platform constants and waitid's siginfo layout in C.
#define _GNU_SOURCE
#define _DARWIN_C_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>
#ifdef __linux__
#include <sys/prctl.h>
#include <sys/syscall.h>
#elif defined(__APPLE__)
#include <libproc.h>
#include <sys/proc_info.h>
#endif

int minga_pty_open(int *slave) {
    int master = posix_openpt(O_RDWR | O_NOCTTY);
    if (master < 0) return -1;
    if (fcntl(master, F_SETFD, FD_CLOEXEC) < 0) goto fail;
    if (grantpt(master) < 0 || unlockpt(master) < 0) goto fail;
    char *name = ptsname(master);
    if (!name) goto fail;
    *slave = open(name, O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (*slave < 0) goto fail;
    struct winsize size = {.ws_row = 50, .ws_col = 120};
    struct termios settings;
    if (ioctl(*slave, TIOCSWINSZ, &size) < 0 || tcgetattr(*slave, &settings) < 0) goto fail_slave;
    settings.c_oflag &= ~OPOST;
    settings.c_lflag &= ~(ECHO | TOSTOP);
    if (tcsetattr(*slave, TCSANOW, &settings) < 0) goto fail_slave;
    return master;
fail_slave:
    close(*slave);
fail:
    close(master);
    return -1;
}

int minga_pty_session(int slave) {
    char *name = ttyname(slave);
    if (!name || setsid() < 0) return -1;
    int terminal = open(name, O_RDWR | O_CLOEXEC);
    if (terminal < 0) return -1;
    if (ioctl(terminal, TIOCSCTTY, 0) < 0 || tcsetpgrp(terminal, getpgrp()) < 0) {
        close(terminal);
        return -1;
    }
    close(terminal);
#ifdef __linux__
    if (prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) < 0) return -1;
#endif
    return 0;
}

// Observe the leader without releasing its PID until the last group signal.
// Returns 0 while running, 1 exited, 2 signalled, 3 stopped, -1 on failure.
int minga_pty_observe(pid_t child, int *detail) {
    siginfo_t info = {0};
    int result;
    do {
        result = waitid(P_PID, child, &info, WEXITED | WSTOPPED | WNOHANG | WNOWAIT);
    } while (result < 0 && errno == EINTR);
    if (result < 0) return -1;
    if (!info.si_pid) return 0;
    *detail = info.si_status;
    switch (info.si_code) {
    case CLD_EXITED: return 1;
    case CLD_KILLED: case CLD_DUMPED: return 2;
    case CLD_STOPPED: case CLD_TRAPPED: return 3;
    default: return -1;
    }
}

#ifdef __APPLE__
// Darwin POSIX kill(-pgid, sig) can report EPERM for a group containing only
// zombies. Prove the direct, unreaped leader is dead and is the sole member of
// its still-pinned group. proc_listpids takes a group-filtered PID snapshot under
// the kernel's process-list lock, including zombies and in-progress forks.
// A second slot detects any other member (even a truncated list). Do not infer
// its state from a later per-PID query: that identity could have changed.
int minga_pty_group_dead(pid_t child) {
    if (child <= 1) return 0;
    int detail;
    int event = minga_pty_observe(child, &detail);
    if (event != 1 && event != 2) return 0;
    pid_t members[2];
    int bytes = proc_listpids(PROC_PGRP_ONLY, (uint32_t)child, members, sizeof(members));
    return bytes == (int)sizeof(members[0]) && members[0] == child;
}
#endif

// Called while the command leader still pins the owned group identity. Keep
// Linux's existing success/ESRCH contract; Darwin EPERM needs positive proof.
int minga_pty_signal_group(pid_t child, int sig) {
    if (child <= 1) return -1;
    if (kill(-child, sig) == 0 || errno == ESRCH) return 0;
#ifdef __APPLE__
    if (errno == EPERM && minga_pty_group_dead(child)) return 0;
#endif
    return -1;
}

int minga_pty_close_extra(void) {
#if defined(__linux__) && defined(SYS_close_range)
    if (syscall(SYS_close_range, 4u, UINT_MAX, 0u) == 0) return 0;
#endif
    // Darwin's supported SDK has no closefrom; keep stdio and the exec-status fd 3.
    long limit = sysconf(_SC_OPEN_MAX);
    if (limit < 4 || limit > INT_MAX) return -1;
    for (int fd = 4; fd < limit; ++fd) {
        int result;
        do {
            result = close(fd);
        } while (result < 0 && errno == EINTR);
        if (result < 0 && errno != EBADF) return -1;
    }
    return 0;
}

// On Linux, reparented descendants are our direct, unreaped children. No PID
// discovered here can be recycled before we wait on it; never scan host groups.
int minga_pty_kill_adopted(void) {
#ifdef __linux__
    char path[64];
    snprintf(path, sizeof(path), "/proc/self/task/%ld/children", (long)getpid());
    FILE *children = fopen(path, "r");
    if (!children) return -1;
    pid_t child;
    while (fscanf(children, "%d", &child) == 1) {
        if (child > 1 && kill(child, SIGKILL) < 0 && errno != ESRCH) {
            fclose(children);
            return -1;
        }
    }
    int failed = ferror(children);
    fclose(children);
    if (failed) return -1;
#endif
    return 0;
}
