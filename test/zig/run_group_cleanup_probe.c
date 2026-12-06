/* Standalone native diagnostic for the Darwin zombie-only EPERM decision. Link with zig/src/pty_os.c. */
#define _DARWIN_C_SOURCE
#include <assert.h>
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <sys/wait.h>
#include <unistd.h>

extern int minga_pty_open(int *slave);
extern int minga_pty_session(int slave);
extern int minga_pty_observe(pid_t child, int *detail);
extern int minga_pty_signal_group(pid_t child, int sig);
#ifdef __APPLE__
extern int minga_pty_group_dead(pid_t child);
#endif

static pid_t gated_child(pid_t group, int *release) {
    int gate[2];
    assert(pipe(gate) == 0);
    pid_t child = fork();
    assert(child >= 0);
    if (child == 0) {
        close(gate[1]);
        alarm(10); // A broken diagnostic cannot leave its fixture running indefinitely.
        char byte;
        _exit(read(gate[0], &byte, 1) == 1 ? 23 : 125);
    }
    close(gate[0]);
    assert(setpgid(child, group == 0 ? child : group) == 0);
    assert(getpgid(child) == (group == 0 ? child : group));
    *release = gate[1];
    return child;
}

static void exit_and_observe(pid_t child, int release) {
    assert(write(release, "x", 1) == 1);
    close(release);
    siginfo_t info = {0};
    assert(waitid(P_PID, child, &info, WEXITED | WNOWAIT) == 0);
    assert(info.si_pid == child && info.si_code == CLD_EXITED && info.si_status == 23);
    int detail;
    assert(minga_pty_observe(child, &detail) == 1 && detail == 23);
}

static void reap(pid_t child) {
    int status;
    assert(waitpid(child, &status, 0) == child);
    assert(WIFEXITED(status) && WEXITSTATUS(status) == 23);
}

static void probe(int slave) {
    assert(minga_pty_session(slave) == 0);
    int leader_release, member_release;
    pid_t leader = gated_child(0, &leader_release);
#ifdef __APPLE__
    assert(!minga_pty_group_dead(leader)); // A live leader is not proof.
#endif
    pid_t member = gated_child(leader, &member_release);
    exit_and_observe(leader, leader_release);
#ifdef __APPLE__
    assert(!minga_pty_group_dead(leader)); // A dead leader does not imply a dead group.
#endif
    assert(minga_pty_signal_group(leader, 0) == 0);
    int detail;
    assert(minga_pty_observe(member, &detail) == 0);
    puts("waitable zombie leader + live owned member: still live");

    exit_and_observe(member, member_release);
#ifdef __APPLE__
    // Another member's identity is not pinned by the production guard. Fail closed until the group snapshot contains only the leader.
    assert(!minga_pty_group_dead(leader));
#endif
    reap(member);
#ifdef __APPLE__
    assert(minga_pty_group_dead(leader));
#endif
    errno = 0;
    int raw_result = kill(-leader, 0);
    int raw_errno = errno;
    printf("sole waitable zombie leader: raw kill(0)=%d errno=%d\n", raw_result, raw_errno);
    assert(minga_pty_signal_group(leader, SIGINT) == 0);
    assert(minga_pty_signal_group(leader, SIGTERM) == 0);
    assert(minga_pty_signal_group(leader, SIGKILL) == 0);
    assert(minga_pty_observe(leader, &detail) == 1 && detail == 23);
    reap(leader);
#ifdef __APPLE__
    assert(!minga_pty_group_dead(leader)); // The guard no longer owns a waitable leader.
#endif
    puts("classified cleanup successful; reaped exact leader last");
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    signal(SIGCHLD, SIG_DFL);
    int slave;
    int master = minga_pty_open(&slave);
    assert(master >= 0);
    pid_t guard = fork();
    assert(guard >= 0);
    if (guard == 0) {
        close(master);
        probe(slave);
        _exit(0);
    }
    int status;
    assert(waitpid(guard, &status, 0) == guard);
    close(slave);
    close(master);
    assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    return 0;
}
