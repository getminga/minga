//! Private packet4 transport for one run. Output credit never owns process lifetime.
const std = @import("std");
const pty = @import("pty.zig");
const c = std.c;
const posix = std.posix;

const version: u16 = 1;
const max_data = 65_536;
const Tag = enum(u8) { ready = 1, data = 2, settle = 3, demand = 5, stop = 6 };
const fixed_env = [_][:0]const u8{ "TERM=xterm-256color", "PAGER=cat", "GIT_PAGER=cat", "MANPAGER=cat", "GH_PAGER=cat", "BUILDKIT_PROGRESS=plain", "CARGO_TERM_PROGRESS_WHEN=never" };
const secret_names = [_][]const u8{ "OPENAI_API_KEY", "GOOGLE_API_KEY", "OPENROUTER_API_KEY", "GROQ_API_KEY", "MISTRAL_API_KEY", "DEEPSEEK_API_KEY", "MINGA_GATEWAY_TOKEN", "MINGA_COOKIE", "RELEASE_COOKIE", "MINGA_LAUNCH_NONCE" };

/// Starts one local command; stdout contains only versioned packet4 responses.
pub fn main(init: std.process.Init) void {
    const ignore: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
    const default: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.PIPE, &ignore, null);
    posix.sigaction(.CHLD, &default, null);
    const empty = posix.sigemptyset();
    _ = c.sigprocmask(posix.SIG.SETMASK, &empty, null);
    const alloc = init.arena.allocator();
    const args = init.minimal.args.toSlice(alloc) catch std.process.exit(1);
    pty.nonblocking(0) catch std.process.exit(1);
    pty.nonblocking(1) catch std.process.exit(1);
    var channel: Channel = .{};
    const command = commandFromArgs(alloc, args) catch {
        channel.setupFailure();
        return;
    };
    var run = pty.Run.start(command) catch {
        channel.setupFailure();
        return;
    };
    const served = channel.serve(&run);
    run.deinit();
    served catch std.process.exit(1);
}

fn commandFromArgs(alloc: std.mem.Allocator, args: []const [:0]const u8) !pty.Command {
    if (args.len < 4 or !std.mem.eql(u8, args[1], "--protocol=1") or args[2].len == 0 or args[2][0] != '/') return error.InvalidArguments;
    var env: std.ArrayList(?[*:0]const u8) = .empty;
    for (args[4..]) |entry| {
        const name = envName(entry) orelse return error.InvalidEnvironment;
        if (name.len == 0) return error.InvalidEnvironment;
        if (std.mem.startsWith(u8, name, "ANTHROPIC_")) continue;
        for (secret_names) |secret| {
            if (std.mem.eql(u8, name, secret)) break;
        } else {
            for (fixed_env) |fixed| {
                if (std.mem.eql(u8, name, envName(fixed).?)) break;
            } else {
                for (env.items) |existing| {
                    if (std.mem.eql(u8, name, envName(std.mem.span(existing.?)).?)) return error.DuplicateEnvironment;
                }
                try env.append(alloc, entry.ptr);
            }
        }
    }
    for (fixed_env) |entry| try env.append(alloc, entry.ptr);
    try env.append(alloc, null);
    return .{ .cwd = args[2], .text = args[3], .env = @ptrCast(env.items.ptr) };
}

fn envName(entry: []const u8) ?[]const u8 {
    const end = std.mem.indexOfScalar(u8, entry, '=') orelse return null;
    return entry[0..end];
}

const Channel = struct {
    // One response buffer. PTY bytes are read directly into it, only on demand.
    frame: [5 + max_data]u8 = undefined,
    len: usize = 0,
    sent: usize = 0,
    request: [5]u8 = undefined,
    request_len: usize = 0,
    pending: bool = false,
    stopping: bool = false,
    closed: bool = false,
    invalid: bool = false,

    fn setupFailure(self: *Channel) void {
        self.queueSettle(.setup_failed, 0);
        self.flush() catch {};
    }

    fn queue(self: *Channel, tag: Tag, payload_len: usize) void {
        std.mem.writeInt(u32, self.frame[0..4], @intCast(1 + payload_len), .big);
        self.frame[4] = @backingInt(tag);
        self.len = 5 + payload_len;
        self.sent = 0;
    }

    fn queueSettle(self: *Channel, result: pty.Result, detail: u32) void {
        self.frame[5] = @backingInt(result);
        std.mem.writeInt(u32, self.frame[6..10], detail, .big);
        self.queue(.settle, 5);
    }

    fn flush(self: *Channel) !void {
        while (self.sent < self.len) {
            const n = c.write(1, self.frame[self.sent..self.len].ptr, self.len - self.sent);
            if (n > 0) {
                self.sent += @intCast(n);
                continue;
            }
            if (n < 0) switch (posix.errno(n)) {
                .INTR => continue,
                .AGAIN => return,
                else => return error.OutputClosed,
            };
            return error.OutputClosed;
        }
    }

    fn readControl(self: *Channel) !void {
        if (self.closed or self.invalid) return;
        const n = c.read(0, self.request[self.request_len..].ptr, self.request.len - self.request_len);
        if (n < 0) switch (posix.errno(n)) {
            .AGAIN, .INTR => return,
            else => return error.ControlFailed,
        };
        if (n == 0) {
            self.closed = true;
            self.stopping = true;
            return;
        }
        self.request_len += @intCast(n);
        if (self.request_len >= 4 and std.mem.readInt(u32, self.request[0..4], .big) != 1) {
            self.invalid = true;
            self.stopping = true;
            return;
        }
        if (self.request_len != self.request.len) return;
        self.request_len = 0;
        switch (self.request[4]) {
            @backingInt(Tag.demand) => {
                if (self.pending or self.stopping) {
                    self.invalid = true;
                    self.stopping = true;
                } else self.pending = true;
            },
            @backingInt(Tag.stop) => self.stopping = true,
            else => {
                self.invalid = true;
                self.stopping = true;
            },
        }
    }

    fn serve(self: *Channel, run: *pty.Run) !void {
        var message: pty.Message = undefined;
        var message_len: usize = 0;
        var announced = false;
        var started = false;
        var result: ?struct { kind: pty.Result, detail: u32 } = null;
        var terminal_queued = false;
        while (true) {
            // Nonblocking control reads remain independent of PTY and stdout readiness, including EOF while a response is partially written.
            try self.readControl();
            if (self.stopping) run.stop();
            if (self.sent < self.len) try self.flush();
            if (self.len != 0 and self.sent == self.len) {
                const tag = self.frame[4];
                self.len = 0;
                self.sent = 0;
                if (tag == @backingInt(Tag.ready) and !self.stopping) {
                    try run.launch();
                    started = true;
                }
                if (tag == @backingInt(Tag.data)) self.pending = false;
                if (terminal_queued) {
                    if (self.invalid or result.?.kind == .cleanup_failed) return error.RunFailed;
                    return;
                }
            }
            if (result == null and (announced or self.len == 0)) {
                const n = c.read(run.status, message[message_len..].ptr, message.len - message_len);
                if (n < 0 and posix.errno(n) != .AGAIN and posix.errno(n) != .INTR) return error.GuardFailed;
                if (n == 0) return error.GuardFailed;
                if (n > 0) message_len += @intCast(n);
                if (message_len == message.len) {
                    message_len = 0;
                    const detail = std.mem.readInt(u32, message[1..5], .big);
                    if (!announced) {
                        announced = true;
                        if (detail != 0) {
                            std.mem.writeInt(u16, self.frame[5..7], version, .big);
                            std.mem.writeInt(u32, self.frame[7..11], detail, .big);
                            self.queue(.ready, 6);
                        }
                    } else {
                        result = .{ .kind = std.enums.fromInt(pty.Result, message[0]) orelse return error.GuardFailed, .detail = detail };
                        run.finished();
                    }
                }
            }
            if (self.len == 0) {
                // Stop admits at most the final outstanding demand; it never waits for new output credit. A normal exit retains bytes until demanded, even if the command already exited.
                const may_read = self.pending and started and (!self.stopping or result != null) and resultKind(result) != .setup_failed;
                if (may_read) {
                    const n = c.read(run.master, self.frame[5..].ptr, max_data);
                    if (n > 0) {
                        self.queue(.data, @intCast(n));
                    } else if (n < 0 and posix.errno(n) != .AGAIN and posix.errno(n) != .INTR and posix.errno(n) != .IO) {
                        return error.PtyReadFailed;
                    } else if (result != null and !(n < 0 and posix.errno(n) == .INTR)) {
                        self.pending = false;
                        self.stopping = true;
                    }
                }
                if (self.len == 0 and result != null and (self.stopping or result.?.kind == .setup_failed or result.?.kind == .cleanup_failed)) {
                    self.queueSettle(result.?.kind, result.?.detail);
                    terminal_queued = true;
                }
            }
            if ((self.closed or self.invalid) and self.len != 0 and self.sent != self.len) {
                // EOF and malformed control both revoke the owner channel. Never let a blocked response retain a run.
                try self.flush();
                if (self.sent != self.len) return error.OutputClosed;
            }
            var fds = [_]posix.pollfd{
                .{ .fd = if (self.closed or self.invalid) -1 else 0, .events = posix.POLL.IN, .revents = 0 },
                .{ .fd = 1, .events = if (self.sent < self.len) posix.POLL.OUT else 0, .revents = 0 },
                .{ .fd = if (result == null) run.status else -1, .events = posix.POLL.IN, .revents = 0 },
                .{ .fd = if (self.pending and started and self.len == 0 and !self.stopping) run.master else -1, .events = posix.POLL.IN, .revents = 0 },
            };
            _ = try posix.poll(&fds, 10);
            if (fds[1].revents & (posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL) != 0) return error.OutputClosed;
        }
    }
};

fn resultKind(result: anytype) ?pty.Result {
    return if (result) |r| r.kind else null;
}
