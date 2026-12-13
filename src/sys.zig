//! What the activity monitor shows, read from /proc: the processors' busy
//! time, memory, and each process's name, processor time, memory and
//! threads. `Sampler.sample` reads it all once a tick, as Windows' Task
//! Manager refreshes: about a millisecond for a few hundred processes,
//! with no allocation once the process table has grown to fit.
//!
//! The parsers take the files' text, so they are tested without /proc.

const std = @import("std");
const c = @import("c");

pub const max_cpus = 256;

/// Reads `path` into `buf` and returns what was read, or null when it
/// cannot be opened, such as a process that has just ended.
pub fn readFile(path: [*:0]const u8, buf: []u8) ?[]u8 {
    const fd = c.open(path, c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    var n: usize = 0;
    while (n < buf.len) {
        const r = c.read(fd, buf.ptr + n, buf.len - n);
        if (r <= 0) break;
        n += @intCast(r);
    }
    return buf[0..n];
}

// ---- processors ----

/// One processor's time, or all of theirs, in clock ticks since boot
/// (a line of /proc/stat).
pub const CpuTimes = struct {
    user: u64 = 0,
    nice: u64 = 0,
    system: u64 = 0,
    idle: u64 = 0,
    iowait: u64 = 0,
    irq: u64 = 0,
    softirq: u64 = 0,
    steal: u64 = 0,

    /// All the time counted. Guests' time is already in user and nice.
    pub fn total(t: CpuTimes) u64 {
        return t.user + t.nice + t.system + t.idle + t.iowait + t.irq + t.softirq + t.steal;
    }

    /// Time not spent waiting: Windows counts waiting for the disk as
    /// idle too.
    pub fn busy(t: CpuTimes) u64 {
        return t.total() - t.idle - t.iowait;
    }

    /// Time in the kernel, as Task Manager's "Show Kernel Times" draws.
    pub fn kernel(t: CpuTimes) u64 {
        return t.system + t.irq + t.softirq;
    }
};

/// How much of the time from `a` to `b` was busy and in the kernel, each
/// from 0 to 1. Zero when no time passed, or the counters went back, as
/// they do when a processor goes offline.
pub fn usage(a: CpuTimes, b: CpuTimes) struct { busy: f32, kernel: f32 } {
    const dt = b.total() -% a.total();
    if (b.total() <= a.total() or dt == 0) return .{ .busy = 0, .kernel = 0 };
    const db = b.busy() -% a.busy();
    const dk = b.kernel() -% a.kernel();
    const f = struct {
        fn frac(n: u64, d: u64) f32 {
            if (n > d) return 1;
            return @floatCast(@as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(d)));
        }
    }.frac;
    return .{ .busy = f(db, dt), .kernel = f(dk, dt) };
}

/// Reads /proc/stat's processor lines: the machine's into `out[0]` and
/// processor n's into `out[n + 1]`. Returns how many processors there
/// are. A processor offline has no line; later ones keep their place.
pub fn parseStat(text: []const u8, out: []CpuTimes) usize {
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "cpu")) break;
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const name = fields.next() orelse continue;
        const slot: usize = if (name.len == 3) 0 else (std.fmt.parseInt(usize, name[3..], 10) catch continue) + 1;
        if (slot >= out.len) continue;
        var v: [8]u64 = @splat(0);
        for (&v) |*x| x.* = std.fmt.parseInt(u64, fields.next() orelse break, 10) catch 0;
        out[slot] = .{ .user = v[0], .nice = v[1], .system = v[2], .idle = v[3], .iowait = v[4], .irq = v[5], .softirq = v[6], .steal = v[7] };
        if (slot > 0) n = @max(n, slot);
    }
    return n;
}

// ---- memory ----

/// /proc/meminfo's figures the monitor shows, in KiB.
pub const Mem = struct {
    total: u64 = 0,
    free: u64 = 0,
    available: u64 = 0,
    buffers: u64 = 0,
    cached: u64 = 0,
    swap_total: u64 = 0,
    swap_free: u64 = 0,
    shmem: u64 = 0,
    s_reclaimable: u64 = 0,
    s_unreclaim: u64 = 0,
    kernel_stack: u64 = 0,
    page_tables: u64 = 0,
    commit_limit: u64 = 0,
    committed: u64 = 0,

    /// Memory programs are using: what could not be had back at once.
    pub fn used(m: Mem) u64 {
        return m.total -| m.available;
    }

    /// Files kept in memory, Windows' "System Cache".
    pub fn cache(m: Mem) u64 {
        return m.buffers + m.cached;
    }

    /// The kernel's memory it can give back when asked, Windows' "Paged".
    pub fn kernelPaged(m: Mem) u64 {
        return m.s_reclaimable;
    }

    /// The kernel's memory it must keep, Windows' "Nonpaged".
    pub fn kernelNonpaged(m: Mem) u64 {
        return m.s_unreclaim + m.kernel_stack + m.page_tables;
    }
};

pub fn parseMeminfo(text: []const u8) Mem {
    var m: Mem = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = line[0..colon];
        var rest = std.mem.tokenizeScalar(u8, line[colon + 1 ..], ' ');
        const v = std.fmt.parseInt(u64, rest.next() orelse continue, 10) catch continue;
        inline for (.{
            .{ "MemTotal", "total" },
            .{ "MemFree", "free" },
            .{ "MemAvailable", "available" },
            .{ "Buffers", "buffers" },
            .{ "Cached", "cached" },
            .{ "SwapTotal", "swap_total" },
            .{ "SwapFree", "swap_free" },
            .{ "Shmem", "shmem" },
            .{ "SReclaimable", "s_reclaimable" },
            .{ "SUnreclaim", "s_unreclaim" },
            .{ "KernelStack", "kernel_stack" },
            .{ "PageTables", "page_tables" },
            .{ "CommitLimit", "commit_limit" },
            .{ "Committed_AS", "committed" },
        }) |kv| if (std.mem.eql(u8, key, kv[0])) {
            @field(m, kv[1]) = v;
        };
    }
    return m;
}

// ---- processes ----

/// The parts of /proc/PID/stat the monitor uses.
pub const Stat = struct {
    /// The program's name as the kernel keeps it: at most 15 bytes.
    comm: []const u8,
    state: u8,
    ppid: i32,
    /// Clock ticks in the program and in the kernel for it.
    utime: u64,
    stime: u64,
    threads: u32,
    /// When it started, in clock ticks since boot: with the PID, names
    /// one process, as PIDs are used again.
    start: u64,
    /// Pages in memory.
    rss: u64,
};

/// Reads a process's stat line. The name may hold spaces and
/// parentheses, so it runs to the last ')'.
pub fn parseProcStat(text: []const u8) ?Stat {
    const open = std.mem.indexOfScalar(u8, text, '(') orelse return null;
    const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
    if (close < open) return null;
    var f = std.mem.tokenizeAny(u8, text[close + 1 ..], " \n");
    // Fields from the third, the state, counted from 0.
    var v: [22][]const u8 = undefined;
    for (&v) |*x| x.* = f.next() orelse return null;
    const int = struct {
        fn of(comptime T: type, s: []const u8) T {
            return std.fmt.parseInt(T, s, 10) catch 0;
        }
    };
    return .{
        .comm = text[open + 1 .. close],
        .state = if (v[0].len > 0) v[0][0] else '?',
        .ppid = int.of(i32, v[1]),
        .utime = int.of(u64, v[11]),
        .stime = int.of(u64, v[12]),
        .threads = int.of(u32, v[17]),
        .start = int.of(u64, v[19]),
        .rss = @intCast(@max(0, int.of(i64, v[21]))),
    };
}

/// The name to show for a process: the kernel's name for it, unless
/// that was cut to 15 bytes and its first argument's file name starts
/// with it, as `gnome-control-center` is kept as `gnome-control-c`. A
/// script run by an interpreter keeps the script's name, which the
/// kernel gives it.
pub fn displayName(comm: []const u8, cmdline: []const u8) []const u8 {
    if (comm.len < 15) return comm;
    const arg0 = cmdline[0 .. std.mem.indexOfScalar(u8, cmdline, 0) orelse cmdline.len];
    const base = arg0[if (std.mem.lastIndexOfScalar(u8, arg0, '/')) |i| i + 1 else 0..];
    if (base.len > comm.len and std.mem.startsWith(u8, base, comm)) return base;
    return comm;
}

pub const Proc = struct {
    pid: i32,
    ppid: i32 = 0,
    start: u64,
    name_buf: [64]u8 = undefined,
    name_len: u8 = 0,
    /// Clock ticks of processor time since it started.
    ticks: u64 = 0,
    /// Its share of all the processors over the last tick, 0 to 1.
    cpu: f32 = 0,
    /// KiB in memory.
    mem_kb: u64 = 0,
    threads: u32 = 0,
    seen: bool = true,

    pub fn name(p: *const Proc) []const u8 {
        return p.name_buf[0..p.name_len];
    }

    fn setName(p: *Proc, s: []const u8) void {
        // Cut on a character's boundary.
        var n = @min(s.len, p.name_buf.len);
        while (n > 0 and n < s.len and s[n] & 0xc0 == 0x80) n -= 1;
        @memcpy(p.name_buf[0..n], s[0..n]);
        p.name_len = @intCast(n);
    }
};

/// The process Windows shows for the processors' idle time.
pub const idle_pid = 0;

pub const Sampler = struct {
    gpa: std.mem.Allocator,
    /// Clock ticks a second, and KiB a page.
    hz: u64,
    page_kb: u64,
    /// The processors' times at the last sample: the machine's first.
    times: [max_cpus + 1]CpuTimes = @splat(.{}),
    ncpu: usize = 0,
    /// Each processor's use over the last tick, the machine's first.
    busy: [max_cpus + 1]f32 = @splat(0),
    kernel: [max_cpus + 1]f32 = @splat(0),
    mem: Mem = .{},
    /// The most memory committed since the monitor started.
    commit_peak: u64 = 0,
    procs: std.AutoHashMapUnmanaged(i32, Proc) = .empty,
    /// Totals over the processes.
    threads: u64 = 0,
    /// Files open on the whole machine, Windows' handles.
    handles: u64 = 0,
    /// Processes gone since the last sample, kept to remove them.
    gone: std.ArrayList(i32) = .empty,
    /// A sample has been taken, so the next can find differences.
    primed: bool = false,
    buf: [64 * 1024]u8 = undefined,

    pub fn init(gpa: std.mem.Allocator) Sampler {
        const hz = c.sysconf(c._SC_CLK_TCK);
        const page = c.sysconf(c._SC_PAGESIZE);
        return .{
            .gpa = gpa,
            .hz = if (hz > 0) @intCast(hz) else 100,
            .page_kb = if (page >= 1024) @intCast(@divTrunc(page, 1024)) else 4,
        };
    }

    pub fn deinit(s: *Sampler) void {
        s.procs.deinit(s.gpa);
        s.gone.deinit(s.gpa);
    }

    /// The processes, the idle one included.
    pub fn count(s: *const Sampler) usize {
        return s.procs.count();
    }

    /// Reads everything again. Differences from the last sample give the
    /// processors' and processes' use since then.
    pub fn sample(s: *Sampler) void {
        // Processors.
        var now: [max_cpus + 1]CpuTimes = @splat(.{});
        if (readFile("/proc/stat", &s.buf)) |text| {
            s.ncpu = @max(1, parseStat(text, &now));
            for (0..s.ncpu + 1) |i| {
                const u = usage(s.times[i], now[i]);
                s.busy[i] = if (s.primed) u.busy else 0;
                s.kernel[i] = if (s.primed) u.kernel else 0;
            }
        }
        const elapsed = now[0].total() -| s.times[0].total();
        s.times = now;

        if (readFile("/proc/meminfo", &s.buf)) |text| s.mem = parseMeminfo(text);
        s.commit_peak = @max(s.commit_peak, s.mem.committed);
        if (readFile("/proc/sys/fs/file-nr", &s.buf)) |text| {
            var it = std.mem.tokenizeAny(u8, text, " \t\n");
            s.handles = std.fmt.parseInt(u64, it.next() orelse "0", 10) catch 0;
        }

        // Processes.
        var it = s.procs.valueIterator();
        while (it.next()) |p| p.seen = false;
        s.threads = 0;
        s.readProcesses(elapsed);

        // The idle time, as the idle process's.
        const idle = s.procs.getOrPut(s.gpa, idle_pid) catch null;
        if (idle) |gp| {
            if (!gp.found_existing) {
                gp.value_ptr.* = .{ .pid = idle_pid, .start = 0 };
                gp.value_ptr.setName("System Idle Process");
            }
            const p = gp.value_ptr;
            p.seen = true;
            p.cpu = if (s.primed) 1 - s.busy[0] else 0;
            p.ticks = now[0].idle + now[0].iowait;
            p.threads = @intCast(s.ncpu);
        }

        s.gone.clearRetainingCapacity();
        it = s.procs.valueIterator();
        while (it.next()) |p| if (!p.seen) s.gone.append(s.gpa, p.pid) catch {};
        for (s.gone.items) |pid| _ = s.procs.remove(pid);
        s.primed = true;
    }

    fn readProcesses(s: *Sampler, elapsed: u64) void {
        const dir = c.opendir("/proc") orelse return;
        defer _ = c.closedir(dir);
        var path: [64]u8 = undefined;
        while (c.readdir(dir)) |ent| {
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&ent.*.d_name)), 0);
            const pid = std.fmt.parseInt(i32, name, 10) catch continue;
            if (pid <= 0) continue;
            const p = std.fmt.bufPrintSentinel(&path, "/proc/{d}/stat", .{pid}, 0) catch continue;
            const text = readFile(p, &s.buf) orelse continue;
            const st = parseProcStat(text) orelse continue;
            const gp = s.procs.getOrPut(s.gpa, pid) catch continue;
            const ticks = st.utime + st.stime;
            if (!gp.found_existing or gp.value_ptr.start != st.start) {
                // New, or its PID was used again.
                gp.value_ptr.* = .{ .pid = pid, .start = st.start, .ticks = ticks };
                s.nameProcess(gp.value_ptr, st.comm);
            }
            const proc = gp.value_ptr;
            proc.cpu = if (elapsed > 0) @floatCast(@min(1, @as(f64, @floatFromInt(ticks -| proc.ticks)) / @as(f64, @floatFromInt(elapsed)))) else 0;
            proc.ticks = ticks;
            proc.ppid = st.ppid;
            proc.mem_kb = st.rss * s.page_kb;
            proc.threads = st.threads;
            proc.seen = true;
            s.threads += st.threads;
        }
    }

    /// Names a process when it is first seen: its command line is read
    /// only then, and only when the kernel's name was cut short.
    fn nameProcess(s: *Sampler, p: *Proc, comm: []const u8) void {
        var cmd: []const u8 = "";
        var path: [64]u8 = undefined;
        var buf: [512]u8 = undefined;
        // `comm` lies in s.buf, which reading cmdline would overwrite.
        var keep: [16]u8 = undefined;
        const kc = keep[0..@min(comm.len, keep.len)];
        @memcpy(kc, comm[0..kc.len]);
        if (kc.len >= 15) if (std.fmt.bufPrintSentinel(&path, "/proc/{d}/cmdline", .{p.pid}, 0)) |cp| {
            cmd = readFile(cp, &buf) orelse "";
        } else |_| {};
        _ = s;
        p.setName(displayName(kc, cmd));
    }

    /// Processor time in seconds from clock ticks.
    pub fn seconds(s: *const Sampler, ticks: u64) u64 {
        return ticks / s.hz;
    }
};

/// Ends process `pid` as Task Manager's End Process does: asks it to
/// end (SIGTERM); `kill` makes it (SIGKILL).
pub fn end(pid: i32, kill: bool) error{ AccessDenied, NoSuchProcess, Failed }!void {
    if (pid <= 0) return error.AccessDenied;
    if (c.kill(pid, if (kill) c.SIGKILL else c.SIGTERM) == 0) return;
    return switch (std.c._errno().*) {
        c.EPERM => error.AccessDenied,
        c.ESRCH => error.NoSuchProcess,
        else => error.Failed,
    };
}

/// Whether process `pid` started at `start` still runs (a zombie has
/// ended).
pub fn alive(pid: i32, start: u64) bool {
    var path: [64]u8 = undefined;
    var buf: [1024]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&path, "/proc/{d}/stat", .{pid}, 0) catch return false;
    const st = parseProcStat(readFile(p, &buf) orelse return false) orelse return false;
    return st.start == start and st.state != 'Z' and st.state != 'X';
}

const testing = std.testing;

test "processor lines give the machine first and each processor in its place" {
    const text =
        \\cpu  100 5 50 800 20 3 2 0 0 0
        \\cpu0 60 5 30 400 10 2 1 0 0 0
        \\cpu2 40 0 20 400 10 1 1 0 0 0
        \\intr 12345 0 0
        \\cpu9 1 1 1 1 1 1 1 1
    ;
    var out: [5]CpuTimes = @splat(.{});
    // cpu1 is offline; the line after intr is not a processor's.
    try testing.expectEqual(@as(usize, 3), parseStat(text, &out));
    try testing.expectEqual(@as(u64, 980), out[0].total());
    try testing.expectEqual(@as(u64, 40), out[3].user);
    try testing.expectEqual(@as(u64, 0), out[2].total());
    try testing.expectEqual(@as(u64, 0), out[4].total());
}

test "use counts waiting for the disk as idle, and the kernel's share apart" {
    const a: CpuTimes = .{ .user = 100, .system = 50, .idle = 800, .iowait = 50 };
    // 200 ticks pass: 60 in programs, 20 in the kernel, 10 in interrupts,
    // 100 idle and 10 waiting.
    const b: CpuTimes = .{ .user = 160, .system = 70, .idle = 900, .iowait = 60, .irq = 10 };
    const u = usage(a, b);
    try testing.expectApproxEqAbs(@as(f32, 90.0 / 200.0), u.busy, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 30.0 / 200.0), u.kernel, 1e-6);
    // Counters that went back give nothing rather than nonsense.
    try testing.expectEqual(@as(f32, 0), usage(b, a).busy);
}

test "a process's stat line is read past a name with spaces and parentheses" {
    const line = "1234 (Web (Content) x) S 1000 1234 1234 0 -1 4194560 500 0 0 0 250 75 0 0 20 0 7 0 98765 123456789 3000 18446744073709551615 1 1 0 0 0 0 0 0 0 0 0 0 17 3 0 0 0 0 0\n";
    const st = parseProcStat(line).?;
    try testing.expectEqualStrings("Web (Content) x", st.comm);
    try testing.expectEqual(@as(u8, 'S'), st.state);
    try testing.expectEqual(@as(i32, 1000), st.ppid);
    try testing.expectEqual(@as(u64, 250), st.utime);
    try testing.expectEqual(@as(u64, 75), st.stime);
    try testing.expectEqual(@as(u32, 7), st.threads);
    try testing.expectEqual(@as(u64, 98765), st.start);
    try testing.expectEqual(@as(u64, 3000), st.rss);
    try testing.expect(parseProcStat("1 (x) S 0 0") == null);
}

test "a name cut to 15 bytes is completed from the command line, a script's is kept" {
    try testing.expectEqualStrings("gnome-control-center", displayName("gnome-control-c", "/usr/bin/gnome-control-center\x00--verbose\x00"));
    // An interpreter's first argument is not the program the kernel named.
    try testing.expectEqualStrings("update-desktop-", displayName("update-desktop-", "/usr/bin/python3\x00/usr/bin/update-desktop-database\x00"));
    try testing.expectEqualStrings("bash", displayName("bash", "/bin/bash-other\x00"));
    try testing.expectEqualStrings("kworker/0:1-eve", displayName("kworker/0:1-eve", ""));
}

test "meminfo is read by name, in KiB" {
    const m = parseMeminfo(
        \\MemTotal:       16000000 kB
        \\MemFree:         1000000 kB
        \\MemAvailable:    6000000 kB
        \\Buffers:           20000 kB
        \\Cached:          3000000 kB
        \\SReclaimable:     400000 kB
        \\SUnreclaim:       100000 kB
        \\KernelStack:       20000 kB
        \\PageTables:        30000 kB
        \\Committed_AS:    9000000 kB
        \\HugePages_Total:       0
    );
    try testing.expectEqual(@as(u64, 10_000_000), m.used());
    try testing.expectEqual(@as(u64, 3_020_000), m.cache());
    try testing.expectEqual(@as(u64, 150_000), m.kernelNonpaged());
    try testing.expectEqual(@as(u64, 9_000_000), m.committed);
}

test "sampling this machine finds this process, and the idle one" {
    var s: Sampler = .init(testing.allocator);
    defer s.deinit();
    s.sample();
    s.sample();
    const me = s.procs.get(@intCast(c.getpid())) orelse return error.NotFound;
    try testing.expect(me.mem_kb > 0);
    try testing.expect(me.threads >= 1);
    try testing.expect(s.procs.contains(idle_pid));
    try testing.expect(s.mem.total > 0 and s.mem.used() <= s.mem.total);
    try testing.expect(s.ncpu >= 1);
    for (s.busy[0 .. s.ncpu + 1]) |b| try testing.expect(b >= 0 and b <= 1);
}
