//! waystep-activity-monitor-helper: signals or renices a process for the
//! activity monitor, run as root with pkexec when the monitor itself was
//! denied. It does nothing but this, uses no toolkit and no libc, and
//! trusts nothing it is given:
//!
//!     waystep-activity-monitor-helper signal PID STARTTIME SIG
//!     waystep-activity-monitor-helper renice PID STARTTIME NICE
//!
//! STARTTIME is field 22 of /proc/PID/stat as the monitor saw it. The
//! helper holds the process with a pidfd before it reads its start time
//! again, so a PID used again by another process is refused, never hit.
//! Its exit status is one of `Exit`.

const std = @import("std");
const linux = std.os.linux;

/// The helper's exit statuses, which the monitor turns into messages.
/// pkexec itself exits 126 when the user cancels and 127 when it is not
/// authorized, so these stay below them.
pub const Exit = enum(u8) {
    done = 0,
    /// Not one of the two commands, or a number malformed.
    usage = 2,
    /// PID 1 or below: init, or a process group.
    protected = 3,
    /// A signal the monitor does not offer.
    bad_signal = 4,
    /// A nice value outside -20..19.
    bad_nice = 5,
    /// The process has ended, or its PID is another process's now.
    gone = 6,
    /// The kernel refused even the helper.
    denied = 7,
    failed = 8,
};

/// The signals the monitor sends: End Process, Kill Now, Suspend,
/// Resume, Hang Up and Interrupt.
pub const signals = [_]linux.SIG{ .TERM, .KILL, .STOP, .CONT, .HUP, .INT };

pub const Command = union(enum) {
    signal: struct { pid: i32, start: u64, sig: linux.SIG },
    renice: struct { pid: i32, start: u64, nice: i8 },
};

/// Reads the command line after the program's name, or the status to
/// exit with if it is not a command to carry out.
pub fn parse(args: []const []const u8) union(enum) { ok: Command, refused: Exit } {
    if (args.len != 4) return .{ .refused = .usage };
    const pid = decimal(i32, args[1]) orelse return .{ .refused = .usage };
    const start = decimal(u64, args[2]) orelse return .{ .refused = .usage };
    if (pid <= 1) return .{ .refused = .protected };
    if (std.mem.eql(u8, args[0], "signal")) {
        const n = decimal(u32, args[3]) orelse return .{ .refused = .usage };
        for (signals) |s| if (@backingInt(s) == n) return .{ .ok = .{ .signal = .{ .pid = pid, .start = start, .sig = s } } };
        return .{ .refused = .bad_signal };
    }
    if (std.mem.eql(u8, args[0], "renice")) {
        const n = decimal(i32, args[3]) orelse return .{ .refused = .usage };
        if (n < -20 or n > 19) return .{ .refused = .bad_nice };
        return .{ .ok = .{ .renice = .{ .pid = pid, .start = start, .nice = @intCast(n) } } };
    }
    return .{ .refused = .usage };
}

/// A decimal number of type T: digits only, with a leading '-' if T is
/// signed; no '+', spaces, underscores or other bases, and not too long.
fn decimal(comptime T: type, s: []const u8) ?T {
    const neg = s.len > 0 and s[0] == '-' and @typeInfo(T).int.signedness == .signed;
    const digits = if (neg) s[1..] else s;
    if (digits.len == 0 or digits.len > 20) return null;
    for (digits) |d| if (d < '0' or d > '9') return null;
    return std.fmt.parseInt(T, s, 10) catch null;
}

/// The start time (field 22) of a /proc/PID/stat line, if it has not
/// ended (state Z or X). The name, field 2, may hold spaces and
/// parentheses, so the fields after it start at the last ')'.
pub fn startOf(stat: []const u8) ?u64 {
    const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
    var f = std.mem.tokenizeAny(u8, stat[close + 1 ..], " \n");
    // Fields 3 (the state) to 22.
    var v: [20][]const u8 = undefined;
    for (&v) |*x| x.* = f.next() orelse return null;
    if (std.mem.eql(u8, v[0], "Z") or std.mem.eql(u8, v[0], "X")) return null;
    return decimal(u64, v[19]);
}

fn carryOut(cmd: Command) Exit {
    const pid, const start = switch (cmd) {
        inline else => |a| .{ a.pid, a.start },
    };
    // The pidfd names the process the PID names now, whatever happens to
    // the PID later; if that is not the process started at `start`, the
    // monitor's process has gone.
    const pidfd_rc = linux.pidfd_open(pid, 0);
    switch (linux.errno(pidfd_rc)) {
        .SUCCESS => {},
        .SRCH => return .gone,
        else => return .failed,
    }
    const pidfd: linux.fd_t = @intCast(pidfd_rc);
    defer _ = linux.close(pidfd);
    var path_buf: [32]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/stat", .{pid}, 0) catch return .failed;
    const fd_rc = linux.openat(linux.AT.FDCWD, path, .{ .CLOEXEC = true }, 0);
    if (linux.errno(fd_rc) != .SUCCESS) return .gone;
    const fd: linux.fd_t = @intCast(fd_rc);
    var buf: [1024]u8 = undefined;
    const n = linux.read(fd, &buf, buf.len);
    _ = linux.close(fd);
    if (linux.errno(n) != .SUCCESS) return .gone;
    if (startOf(buf[0..n]) != start) return .gone;
    switch (cmd) {
        .signal => |a| return status(linux.pidfd_send_signal(pidfd, a.sig, null, 0)),
        .renice => |a| {
            // setpriority has no pidfd form. The process held the PID
            // when its start time was read; if it still lives after, the
            // PID was its throughout, and the nice value is its.
            const PRIO_PROCESS = 0;
            const rc = linux.syscall3(.setpriority, PRIO_PROCESS, @as(u32, @bitCast(a.pid)), @as(usize, @bitCast(@as(isize, a.nice))));
            const done = status(rc);
            if (status(linux.pidfd_send_signal(pidfd, @enumFromInt(0), null, 0)) == .gone) return .gone;
            return done;
        },
    }
}

fn status(rc: usize) Exit {
    return switch (linux.errno(rc)) {
        .SUCCESS => .done,
        .SRCH => .gone,
        .PERM, .ACCES => .denied,
        else => .failed,
    };
}

pub fn main(init: std.process.Init.Minimal) u8 {
    var args: [5][]const u8 = undefined;
    var n: usize = 0;
    var it = init.args.iterate();
    _ = it.skip();
    while (it.next()) |a| {
        if (n == args.len) return @intFromEnum(Exit.usage);
        args[n] = a;
        n += 1;
    }
    return @intFromEnum(switch (parse(args[0..n])) {
        .refused => |e| e,
        .ok => |cmd| carryOut(cmd),
    });
}

const testing = std.testing;

test "the helper takes its two commands" {
    const s = parse(&.{ "signal", "1234", "5678", "15" }).ok.signal;
    try testing.expectEqual(@as(i32, 1234), s.pid);
    try testing.expectEqual(@as(u64, 5678), s.start);
    try testing.expectEqual(linux.SIG.TERM, s.sig);
    const r = parse(&.{ "renice", "1234", "5678", "-20" }).ok.renice;
    try testing.expectEqual(@as(i8, -20), r.nice);
    try testing.expectEqual(@as(i8, 19), parse(&.{ "renice", "2", "0", "19" }).ok.renice.nice);
}

test "the helper refuses anything else" {
    const cases = [_]struct { []const []const u8, Exit }{
        .{ &.{}, .usage },
        .{ &.{ "signal", "1234", "5678" }, .usage },
        .{ &.{ "signal", "1234", "5678", "15", "x" }, .usage },
        .{ &.{ "kill", "1234", "5678", "15" }, .usage },
        .{ &.{ "signal", "+1234", "5678", "15" }, .usage },
        .{ &.{ "signal", "1_234", "5678", "15" }, .usage },
        .{ &.{ "signal", " 1234", "5678", "15" }, .usage },
        .{ &.{ "signal", "0x10", "5678", "15" }, .usage },
        .{ &.{ "signal", "1234", "-5678", "15" }, .usage },
        .{ &.{ "signal", "1234", "", "15" }, .usage },
        .{ &.{ "signal", "1234", "5678", "-15" }, .usage },
        .{ &.{ "signal", "99999999999", "5678", "15" }, .usage },
        .{ &.{ "renice", "1234", "5678", "-" }, .usage },
        .{ &.{ "signal", "1", "5678", "15" }, .protected },
        .{ &.{ "signal", "0", "5678", "15" }, .protected },
        .{ &.{ "signal", "-1", "5678", "15" }, .protected },
        .{ &.{ "signal", "1234", "5678", "0" }, .bad_signal },
        .{ &.{ "signal", "1234", "5678", "11" }, .bad_signal },
        .{ &.{ "renice", "1234", "5678", "-21" }, .bad_nice },
        .{ &.{ "renice", "1234", "5678", "20" }, .bad_nice },
    };
    for (cases) |t| try testing.expectEqual(t[1], parse(t[0]).refused);
}

test "the start time is the stat line's 22nd field, after a name with spaces and parentheses" {
    try testing.expectEqual(@as(?u64, 98765), startOf("42 (a) b) (c) S 1 42 42 0 -1 4194560 100 0 0 0 5 3 0 0 20 0 1 0 98765 1000 50 18446744073709551615\n"));
    try testing.expectEqual(@as(?u64, null), startOf("42 (a) Z 1 42 42 0 -1 4194560 100 0 0 0 5 3 0 0 20 0 1 0 98765 0 0\n"));
    try testing.expectEqual(@as(?u64, null), startOf("42 (a) S 1 42\n"));
}
