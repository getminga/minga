//! POSIX PTY and group lifetime for a non-interactive run. The session guard remains foreground; only the command is in the background group.
const std = @import("std");
const c = std.c;
const posix = std.posix;
const linux = @import("builtin").os.tag == .linux;

extern "c" fn minga_pty_open(slave: *c_int) c_int;
extern "c" fn minga_pty_session(slave: c_int) c_int;
extern "c" fn minga_pty_observe(child: c.pid_t, detail: *c_int) c_int;
extern "c" fn minga_pty_close_extra() c_int;
extern "c" fn minga_pty_kill_adopted() c_int;
extern "c" fn minga_pty_signal_group(child: c.pid_t, sig: c_int) c_int;

/// Terminal outcome, separate from helper exit status and ordinary shell exit codes.
pub const Result = enum(u8) { exited = 0, signalled = 1, input_required = 2, stopped = 3, setup_failed = 4, other_stop = 5, cleanup_failed = 6 };

/// The guard sends a fixed-size message, never command bytes. The first message carries the group PID (zero on setup failure), the second carries the result.
pub const Message = [5]u8;

/// Explicit command environment, passed directly to execve.
pub const Command = struct {
    cwd: [:0]const u8,
    text: [:0]const u8,
    env: [*:null]const ?[*:0]const u8,
};

/// The helper owns the master and the guard control channel. Closing control always requests cleanup, including on helper death.
pub const Run = struct {
    master: c_int,
    hold: c_int,
    control: c_int,
    status: c_int,
    guard: c.pid_t,

    /// Start a guard, leaving its command gated until the group identity has been reported to the client.
    pub fn start(command: Command) !Run {
        var slave: c_int = undefined;
        const master = minga_pty_open(&slave);
        if (master < 0) return error.PtyOpenFailed;
        errdefer close(master);
        errdefer close(slave);
        try nonblocking(master);
        const ctl = try pipe();
        errdefer closePair(ctl);
        const status = try pipe();
        errdefer closePair(status);
        try nonblocking(status[0]);
        const guard = c.fork();
        if (guard < 0) return error.ForkFailed;
        if (guard == 0) {
            close(master);
            close(ctl[1]);
            close(status[0]);
            // Never retain the Port channels in the guard or command.
            const null_fd = c.open("/dev/null", .{ .ACCMODE = .RDWR });
            if (null_fd < 0) startFailed(status[1]);
            for (0..3) |fd| {
                if (c.dup2(null_fd, @intCast(fd)) < 0) startFailed(status[1]);
            }
            if (null_fd > 2) close(null_fd);
            runGuard(slave, ctl[0], status[1], command);
        }
        close(ctl[0]);
        close(status[1]);
        return .{ .master = master, .hold = slave, .control = ctl[1], .status = status[0], .guard = guard };
    }

    /// Release the command after publishing its process group identity.
    pub fn launch(self: *Run) !void {
        if (self.control < 0 or c.write(self.control, "\x01", 1) != 1) return error.GuardClosed;
    }

    /// Request stop without needing any output credit.
    pub fn stop(self: *Run) void {
        close(self.control);
        self.control = -1;
    }

    /// Drop the parent-side slave reference once the guard has cleaned up the group.
    pub fn finished(self: *Run) void {
        close(self.hold);
        self.hold = -1;
    }

    /// Close control before reaping the guard, including on protocol or I/O error.
    pub fn deinit(self: *Run) void {
        self.stop();
        self.finished();
        close(self.master);
        close(self.status);
        _ = reap(self.guard);
    }
};

/// Set a descriptor non-blocking without replacing its other flags.
pub fn nonblocking(fd: c_int) !void {
    const flags = c.fcntl(fd, posix.F.GETFL);
    const nonblock: u32 = @bitCast(posix.O{ .NONBLOCK = true });
    if (flags < 0 or c.fcntl(fd, posix.F.SETFL, flags | @as(c_int, @intCast(nonblock))) < 0) return error.NonblockingFailed;
}

/// Close a descriptor if it is still owned.
pub fn close(fd: c_int) void {
    if (fd >= 0) _ = c.close(fd);
}

fn closePair(fds: [2]c_int) void {
    close(fds[0]);
    close(fds[1]);
}

fn pipe() ![2]c_int {
    var fds: [2]c_int = undefined;
    if (c.pipe(&fds) != 0) return error.PipeFailed;
    errdefer closePair(fds);
    for (fds) |fd| {
        if (c.fcntl(fd, posix.F.SETFD, @as(c_int, posix.FD_CLOEXEC)) < 0) return error.CloexecFailed;
    }
    return fds;
}

fn send(fd: c_int, msg: Message) bool {
    while (true) {
        const n = c.write(fd, &msg, msg.len);
        if (n < 0 and posix.errno(n) == .INTR) continue;
        return n == msg.len;
    }
}

fn resultMessage(result: Result, detail: u32) Message {
    var msg: Message = undefined;
    msg[0] = @backingInt(result);
    std.mem.writeInt(u32, msg[1..5], detail, .big);
    return msg;
}

fn readyMessage(pid: c.pid_t) Message {
    var msg: Message = @splat(0);
    std.mem.writeInt(u32, msg[1..5], @intCast(pid), .big);
    return msg;
}

fn startFailed(status: c_int) noreturn {
    _ = send(status, readyMessage(0));
    _ = send(status, resultMessage(.setup_failed, 0));
    c._exit(0);
}

fn runGuard(slave: c_int, control: c_int, status: c_int, command: Command) noreturn {
    // Closing the master (including a helper SIGKILL) sends SIGHUP to the foreground session leader. The guard must survive that long enough to clean up the background group.
    const ignore: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.HUP, &ignore, null);
    if (minga_pty_session(slave) < 0) startFailed(status);
    const gate = pipe() catch startFailed(status);
    const exec_status = pipe() catch startFailed(status);
    const child = c.fork();
    if (child < 0) startFailed(status);
    if (child == 0) {
        close(control);
        close(status);
        close(gate[1]);
        close(exec_status[0]);
        childExec(slave, gate[0], exec_status[1], command);
    }
    close(gate[0]);
    close(exec_status[1]);
    // The child cannot exec or fork until the guard has put it in its own group.
    if (c.setpgid(child, child) < 0) {
        close(gate[1]);
        _ = c.kill(child, .KILL);
        _ = reap(child);
        startFailed(status);
    }
    const announced = send(status, readyMessage(child));
    var byte: [1]u8 = undefined;
    const launched = announced and readByte(control, &byte) and byte[0] == 1 and c.write(gate[1], "\x01", 1) == 1;
    close(gate[1]);
    const result = if (launched) observe(child, control, exec_status[0]) else resultMessage(.stopped, 0);
    close(exec_status[0]);
    const cleaned = cleanup(child, @fromBackingInt(@intCast(result[0])));
    close(slave);
    _ = send(status, if (cleaned) result else resultMessage(.cleanup_failed, 0));
    c._exit(if (cleaned) 0 else 1);
}

fn readByte(fd: c_int, byte: *[1]u8) bool {
    while (true) {
        const n = c.read(fd, byte, 1);
        if (n < 0 and posix.errno(n) == .INTR) continue;
        return n == 1;
    }
}

fn childExec(slave: c_int, gate: c_int, exec_status: c_int, command: Command) noreturn {
    var byte: [1]u8 = undefined;
    if (!readByte(gate, &byte)) c._exit(1);
    close(gate);
    // Inherited SIGPIPE is ignored by the protocol process, not by the command.
    const action: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
    for ([_]posix.SIG{ .PIPE, .INT, .TERM, .HUP, .QUIT, .TTIN, .TTOU, .TSTP, .CHLD }) |sig| posix.sigaction(sig, &action, null);
    const input = c.open("/dev/null", .{ .ACCMODE = .RDONLY });
    // Keep the exec-status pipe open on fd 3, marked close-on-exec.
    if (input < 0 or c.dup2(input, 0) < 0 or c.dup2(slave, 1) < 0 or c.dup2(slave, 2) < 0) childFailed(exec_status);
    if (c.dup2(exec_status, 3) < 0) childFailed(exec_status);
    if (c.fcntl(3, posix.F.SETFD, @as(c_int, posix.FD_CLOEXEC)) < 0 or minga_pty_close_extra() < 0 or c.chdir(command.cwd) < 0) childFailed(3);
    const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", command.text.ptr };
    _ = c.execve("/bin/sh", &argv, command.env);
    childFailed(3);
}

fn childFailed(fd: c_int) noreturn {
    _ = c.write(fd, "\x01", 1);
    c._exit(127);
}

fn observe(child: c.pid_t, control: c_int, exec_status: c_int) Message {
    // The exec-status pipe closes on successful exec or reports a setup failure.
    // Keep it nonblocking so a stuck pre-exec child cannot prevent stop.
    nonblocking(exec_status) catch return resultMessage(.setup_failed, 0);
    nonblocking(control) catch return resultMessage(.cleanup_failed, 0);
    while (true) {
        var byte: [1]u8 = undefined;
        const n = c.read(control, &byte, 1);
        if (n == 0 or n > 0 or (posix.errno(n) != .AGAIN and posix.errno(n) != .INTR)) return resultMessage(.stopped, 0);
        const failed = c.read(exec_status, &byte, 1);
        if (failed > 0) return resultMessage(.setup_failed, 0);
        var detail: c_int = 0;
        const event = minga_pty_observe(child, &detail);
        if (event != 0) {
            // A failed exec can race the first pipe read; check again after observing exit.
            if (c.read(exec_status, &byte, 1) > 0) return resultMessage(.setup_failed, 0);
            const value: u32 = @intCast(detail);
            return switch (event) {
                1 => resultMessage(.exited, value),
                2 => resultMessage(.signalled, value),
                3 => resultMessage(if (detail == @backingInt(posix.SIG.TTIN) or detail == @backingInt(posix.SIG.TTOU)) .input_required else .other_stop, value),
                else => resultMessage(.cleanup_failed, 0),
            };
        }
        var fds = [_]posix.pollfd{.{ .fd = control, .events = posix.POLL.IN, .revents = 0 }};
        _ = posix.poll(&fds, 5) catch return resultMessage(.cleanup_failed, 0);
    }
}

fn reap(child: c.pid_t) bool {
    while (true) {
        const result = c.waitpid(child, null, 0);
        if (result == child) return true;
        if (result < 0 and posix.errno(result) == .INTR) continue;
        return false;
    }
}

fn cleanup(child: c.pid_t, result: Result) bool {
    // Keep the direct child waitable until the final group signal. Otherwise an exited leader could release a reusable group identity during escalation.
    // A job-control stop is a typed failure, not a request to resume the command. Match Spike A by killing the stopped group without giving it another turn.
    if (result != .input_required and result != .other_stop) {
        const grace: i32 = if (result == .stopped) 200 else 50;
        for ([_]posix.SIG{ .INT, .TERM }) |sig| {
            if (minga_pty_signal_group(child, @intCast(@backingInt(sig))) < 0) return false;
            _ = c.kill(-child, .CONT);
            _ = posix.poll(&.{}, grace) catch return false;
        }
    }
    if (minga_pty_signal_group(child, @intCast(@backingInt(posix.SIG.KILL))) < 0) return false;
    if (!reap(child)) return false;
    if (linux) {
        // As subreaper, Linux owns orphaned descendants even if they left the group. Kill only our direct unreaped children, then let the next generation reparent.
        while (true) {
            const pid = c.waitpid(-1, null, c.W.NOHANG);
            if (pid > 0) continue;
            if (pid < 0) {
                if (posix.errno(pid) == .INTR) continue;
                return posix.errno(pid) == .CHILD;
            }
            if (minga_pty_kill_adopted() < 0) return false;
            _ = posix.poll(&.{}, 10) catch return false;
        }
    }
    return true;
}
