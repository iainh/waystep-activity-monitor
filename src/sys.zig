//! What the activity monitor shows, read from /proc and /sys: the
//! processors' busy time, memory, each process's name, user, processor
//! time, memory and threads, and each network adapter's and disk's
//! traffic. `Sampler.sample` reads it all once a tick, as Windows' Task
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
    /// From -20, first served, to 19.
    nice: i8,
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
        .nice = @intCast(std.math.clamp(int.of(i32, v[16]), -20, 19)),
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

/// A short name kept inline, such as a user's or a device's.
pub const ShortText = struct {
    buf: [32]u8 = undefined,
    len: u8 = 0,

    pub fn of(s: []const u8) ShortText {
        var t: ShortText = .{};
        t.set(s);
        return t;
    }

    /// Cut on a character's boundary when it is too long.
    pub fn set(t: *ShortText, s: []const u8) void {
        var n = @min(s.len, t.buf.len);
        while (n > 0 and n < s.len and s[n] & 0xc0 == 0x80) n -= 1;
        @memcpy(t.buf[0..n], s[0..n]);
        t.len = @intCast(n);
    }

    pub fn get(t: *const ShortText) []const u8 {
        return t.buf[0..t.len];
    }
};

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
    /// Its state, as ps shows it: R running, S sleeping, D waiting on a
    /// device, T stopped, Z a zombie; and its nice value.
    state: u8 = 'R',
    nice: i8 = 0,
    /// The user it runs as: the owner of its /proc directory, which
    /// follows its effective user.
    uid: u32 = std.math.maxInt(u32),
    user: ShortText = .of("root"),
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
    /// The load average over 1, 5 and 15 minutes.
    load: [3]f32 = @splat(0),
    /// Pressure stall information: the share of the last tick in which
    /// some task waited for a processor, memory and I/O, from the
    /// kernel's microsecond totals. Null when the kernel has none.
    pressure: ?[3]f32 = null,
    pressure_total: [3]u64 = @splat(0),
    procs: std.AutoHashMapUnmanaged(i32, Proc) = .empty,
    /// Totals over the processes.
    threads: u64 = 0,
    /// Files open on the whole machine, Windows' handles.
    handles: u64 = 0,
    /// Processes gone since the last sample, kept to remove them.
    gone: std.ArrayList(i32) = .empty,
    /// Network adapters and block devices, in the order the kernel lists
    /// them.
    nets: std.ArrayList(NetDev) = .empty,
    disks: std.ArrayList(Disk) = .empty,
    /// Power supplies, then power sensors.
    power: std.ArrayList(PowerSource) = .empty,
    /// User names by user ID, looked up once each.
    users: std.AutoHashMapUnmanaged(u32, ShortText) = .empty,
    /// When the last sample was taken, and the seconds since the one
    /// before.
    when_ns: i128 = 0,
    dt: f64 = 0,
    /// A sample has been taken, so the next can find differences.
    primed: bool = false,
    /// Samples taken.
    ticks_taken: u64 = 0,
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
        s.nets.deinit(s.gpa);
        s.disks.deinit(s.gpa);
        s.power.deinit(s.gpa);
        s.users.deinit(s.gpa);
    }

    /// The processes, the idle one included.
    pub fn count(s: *const Sampler) usize {
        return s.procs.count();
    }

    /// Reads everything again. Differences from the last sample give the
    /// processors' and processes' use since then.
    pub fn sample(s: *Sampler) void {
        var ts: c.struct_timespec = undefined;
        _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
        const now_ns = @as(i128, ts.tv_sec) * 1_000_000_000 + ts.tv_nsec;
        s.dt = if (s.primed) @as(f64, @floatFromInt(now_ns - s.when_ns)) / 1e9 else 0;
        s.when_ns = now_ns;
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

        if (readFile("/proc/loadavg", &s.buf)) |text| s.load = parseLoadavg(text);
        s.readPressure();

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
            p.uid = 0;
        }

        s.gone.clearRetainingCapacity();
        it = s.procs.valueIterator();
        while (it.next()) |p| if (!p.seen) s.gone.append(s.gpa, p.pid) catch {};
        for (s.gone.items) |pid| _ = s.procs.remove(pid);
        s.readNets();
        s.readDisks();
        s.readPower();
        s.primed = true;
        s.ticks_taken +%= 1;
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
            // A process that ran another program (exec) keeps its PID and
            // start time; its name follows the program.
            const renamed = !std.mem.startsWith(u8, proc.name(), st.comm);
            if (renamed) s.nameProcess(proc, st.comm);
            // Its user, looked for when it is new or ran another program,
            // and else every eighth tick, as a daemon gives up root.
            const recheck = proc.uid == std.math.maxInt(u32) or renamed or
                @as(u64, @intCast(pid)) % 8 == s.ticks_taken % 8;
            proc.cpu = if (elapsed > 0) @floatCast(@min(1, @as(f64, @floatFromInt(ticks -| proc.ticks)) / @as(f64, @floatFromInt(elapsed)))) else 0;
            proc.ticks = ticks;
            proc.ppid = st.ppid;
            proc.mem_kb = st.rss * s.page_kb;
            proc.threads = st.threads;
            proc.state = st.state;
            proc.nice = st.nice;
            proc.seen = true;
            var ds: c.struct_stat = undefined;
            if (recheck and c.fstatat(c.dirfd(dir), @ptrCast(&ent.*.d_name), &ds, 0) == 0 and ds.st_uid != proc.uid) {
                proc.uid = ds.st_uid;
                proc.user = s.userName(ds.st_uid);
            }
            s.threads += st.threads;
        }
    }

    /// Names a process when it is first seen: its command line is read
    /// only then, and only when the kernel's name was cut short.
    fn nameProcess(s: *Sampler, p: *Proc, comm: []const u8) void {
        var cmd: []const u8 = "";
        var path: [64]u8 = undefined;
        var buf: [512]u8 = undefined;
        // `comm` lies in s.buf, which reading cmdline would overwrite. It
        // is kept whole as far as a name holds: a kernel thread's can be
        // longer than 15 bytes, and the sampler takes a process whose name
        // does not start with it for one that ran another program.
        var keep: [@sizeOf(@FieldType(Proc, "name_buf"))]u8 = undefined;
        const kc = keep[0..@min(comm.len, keep.len)];
        @memcpy(kc, comm[0..kc.len]);
        if (kc.len >= 15) if (std.fmt.bufPrintSentinel(&path, "/proc/{d}/cmdline", .{p.pid}, 0)) |cp| {
            cmd = readFile(cp, &buf) orelse "";
        } else |_| {};
        _ = s;
        p.setName(displayName(kc, cmd));
    }

    /// The name of user `uid`, else the number.
    fn userName(s: *Sampler, uid: u32) ShortText {
        if (s.users.get(uid)) |t| return t;
        var t: ShortText = .{};
        if (c.getpwuid(uid)) |pw| {
            t.set(std.mem.span(pw.*.pw_name));
        } else {
            var b: [16]u8 = undefined;
            t.set(std.fmt.bufPrint(&b, "{d}", .{uid}) catch "?");
        }
        s.users.put(s.gpa, uid, t) catch {};
        return t;
    }

    fn readPressure(s: *Sampler) void {
        const files = [3][*:0]const u8{ "/proc/pressure/cpu", "/proc/pressure/memory", "/proc/pressure/io" };
        var out: [3]f32 = undefined;
        for (files, 0..) |path, i| {
            const total = parsePressure(readFile(path, &s.buf) orelse {
                s.pressure = null;
                return;
            }) orelse {
                s.pressure = null;
                return;
            };
            const us = total -| s.pressure_total[i];
            out[i] = if (s.primed and s.dt > 0) @floatCast(@min(1, @as(f64, @floatFromInt(us)) / (s.dt * 1e6))) else 0;
            s.pressure_total[i] = total;
        }
        s.pressure = out;
    }

    /// Bytes a second from a counter's change over the last tick.
    fn rate(s: *const Sampler, before: u64, after: u64) f64 {
        if (s.dt <= 0 or after < before) return 0;
        return @as(f64, @floatFromInt(after - before)) / s.dt;
    }

    fn readNets(s: *Sampler) void {
        var lines: [64]NetLine = undefined;
        const text = readFile("/proc/net/dev", &s.buf) orelse return;
        const n = parseNetDev(text, &lines);
        for (s.nets.items) |*d| d.seen = false;
        var path: [96]u8 = undefined;
        var small: [64]u8 = undefined;
        for (lines[0..n]) |l| {
            const known = findByName(NetDev, &s.nets, l.name) != null;
            const d = findOrAdd(NetDev, s.gpa, &s.nets, l.name) orelse continue;
            d.rx_rate = if (known) s.rate(d.rx, l.rx) else 0;
            d.tx_rate = if (known) s.rate(d.tx, l.tx) else 0;
            d.rx = l.rx;
            d.tx = l.tx;
            d.seen = true;
            d.speed = null;
            if (std.fmt.bufPrintSentinel(&path, "/sys/class/net/{s}/speed", .{l.name}, 0)) |p| {
                if (readFile(p, &small)) |t| {
                    const v = std.fmt.parseInt(i64, std.mem.trim(u8, t, " \n"), 10) catch -1;
                    if (v > 0) d.speed = @intCast(@min(v, std.math.maxInt(u32)));
                }
            } else |_| {}
            d.state.set("unknown");
            if (std.fmt.bufPrintSentinel(&path, "/sys/class/net/{s}/operstate", .{l.name}, 0)) |p| {
                if (readFile(p, &small)) |t| d.state.set(std.mem.trim(u8, t, " \n"));
            } else |_| {}
        }
        removeUnseen(NetDev, &s.nets);
    }

    fn readDisks(s: *Sampler) void {
        var lines: [256]DiskLine = undefined;
        const text = readFile("/proc/diskstats", &s.buf) orelse return;
        const n = parseDiskstats(text, &lines);
        for (s.disks.items) |*d| d.seen = false;
        var path: [96]u8 = undefined;
        var small: [128]u8 = undefined;
        for (lines[0..n]) |l| {
            const known = findByName(Disk, &s.disks, l.name) != null;
            const d = findOrAdd(Disk, s.gpa, &s.disks, l.name) orelse continue;
            if (!known) {
                // Whole disks are in /sys/block; partitions are not.
                const p = std.fmt.bufPrintSentinel(&path, "/sys/block/{s}", .{l.name}, 0) catch continue;
                d.whole = c.access(p, c.F_OK) == 0 and !std.mem.startsWith(u8, l.name, "loop") and !std.mem.startsWith(u8, l.name, "ram");
                for ([_][]const u8{ "device/model", "dm/name" }) |leaf| {
                    const mp = std.fmt.bufPrintSentinel(&path, "/sys/block/{s}/{s}", .{ l.name, leaf }, 0) catch continue;
                    if (readFile(mp, &small)) |t| if (std.mem.trim(u8, t, " \n").len > 0) {
                        d.model.set(std.mem.trim(u8, t, " \n"));
                        break;
                    };
                }
            } else {
                d.read_rate = s.rate(d.read_sectors, l.read_sectors) * 512;
                d.write_rate = s.rate(d.write_sectors, l.write_sectors) * 512;
                d.busy = if (s.dt > 0 and l.io_ms >= d.io_ms) @floatCast(@min(1, @as(f64, @floatFromInt(l.io_ms - d.io_ms)) / (s.dt * 1000))) else 0;
            }
            d.read_sectors = l.read_sectors;
            d.write_sectors = l.write_sectors;
            d.io_ms = l.io_ms;
            d.seen = true;
            if (d.whole) {
                // Media can come and go, as in an optical drive.
                d.size = 0;
                const p = std.fmt.bufPrintSentinel(&path, "/sys/block/{s}/size", .{l.name}, 0) catch continue;
                if (readFile(p, &small)) |t| d.size = (std.fmt.parseInt(u64, std.mem.trim(u8, t, " \n"), 10) catch 0) * 512;
            }
        }
        removeUnseen(Disk, &s.disks);
    }

    /// Apple's SMC answers each battery figure in about 0.2 ms, so the
    /// battery's whole uevent, some 30 figures, is read every eighth
    /// sample and its state and power in between; the sensors are
    /// looked for every 64th and only their readings read in between.
    fn readPower(s: *Sampler) void {
        for (s.power.items) |*p| p.seen = false;
        s.readSupplies(s.ticks_taken % 8 == 0);
        if (s.ticks_taken % 64 == 0) {
            s.readPowerSensors();
        } else for (s.power.items) |*p| if (p.kind == .sensor) {
            var path: [96]u8 = undefined;
            const vp = std.fmt.bufPrintSentinel(&path, "/sys/class/hwmon/{s}_{s}", .{ p.name.get(), if (p.average) "average" else "input" }, 0) catch continue;
            const uw = readInt(vp) orelse continue;
            p.watts = @floatCast(@as(f64, @floatFromInt(@abs(uw))) / 1e6);
            p.seen = true;
        };
        removeUnseen(PowerSource, &s.power);
    }

    /// Batteries, UPSes and AC adapters, and other supplies, such as
    /// USB-C ports, while they are online. Unless `full`, a battery
    /// known already has only its state and power read again.
    fn readSupplies(s: *Sampler, full: bool) void {
        const dir = c.opendir("/sys/class/power_supply") orelse return;
        defer _ = c.closedir(dir);
        var path: [128]u8 = undefined;
        while (c.readdir(dir)) |ent| {
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&ent.*.d_name)), 0);
            if (name.len == 0 or name[0] == '.') continue;
            if (!full) if (findByName(PowerSource, &s.power, name)) |d| if (d.kind == .battery or d.kind == .ups) {
                readBatteryNow(d, name);
                d.seen = true;
                continue;
            };
            const p = std.fmt.bufPrintSentinel(&path, "/sys/class/power_supply/{s}/uevent", .{name}, 0) catch continue;
            var src = parseSupply(readFile(p, &s.buf) orelse continue);
            if (!src.shown()) continue;
            const d = findOrAdd(PowerSource, s.gpa, &s.power, name) orelse continue;
            src.name = d.name;
            src.label = d.name;
            src.seen = true;
            d.* = src;
        }
    }

    /// Whether a power sensor labelled `label` measures what a battery or
    /// AC adapter already listed gives, as Apple's SMC's "Battery Power"
    /// and "AC Input Power" do.
    fn suppliedBy(s: *const Sampler, label: []const u8) bool {
        for (s.power.items) |*p| {
            if (!p.seen) continue;
            if (p.kind == .battery and std.ascii.startsWithIgnoreCase(label, "battery ")) return true;
            if (p.kind == .mains and std.ascii.startsWithIgnoreCase(label, "ac ")) return true;
        }
        return false;
    }

    /// Every hwmon power reading, in microwatts, but those of a power
    /// supply, which its uevent gives, the readings that duplicate a
    /// supply's, and the SMC's unnamed keys.
    fn readPowerSensors(s: *Sampler) void {
        const dir = c.opendir("/sys/class/hwmon") orelse return;
        defer _ = c.closedir(dir);
        var path: [128]u8 = undefined;
        var link: [256]u8 = undefined;
        var chip: [64]u8 = undefined;
        var small: [64]u8 = undefined;
        while (c.readdir(dir)) |ent| {
            const hw = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&ent.*.d_name)), 0);
            if (!std.mem.startsWith(u8, hw, "hwmon")) continue;
            const sp = std.fmt.bufPrintSentinel(&path, "/sys/class/hwmon/{s}/device/subsystem", .{hw}, 0) catch continue;
            const n = c.readlink(sp, &link, link.len);
            if (n > 0 and std.mem.endsWith(u8, link[0..@intCast(n)], "/power_supply")) continue;
            const np = std.fmt.bufPrintSentinel(&path, "/sys/class/hwmon/{s}/name", .{hw}, 0) catch continue;
            const chip_name = std.mem.trim(u8, readFile(np, &chip) orelse "", " \n");
            const dp = std.fmt.bufPrintSentinel(&path, "/sys/class/hwmon/{s}", .{hw}, 0) catch continue;
            const sub = c.opendir(dp) orelse continue;
            defer _ = c.closedir(sub);
            while (c.readdir(sub)) |fe| {
                const file = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&fe.*.d_name)), 0);
                const stem = powerReading(file) orelse continue;
                // A reading's average only when it has no instant one,
                // as amdgpu gives.
                if (std.mem.endsWith(u8, file, "_average")) {
                    const ip = std.fmt.bufPrintSentinel(&path, "/sys/class/hwmon/{s}/{s}_input", .{ hw, stem }, 0) catch continue;
                    if (c.access(ip, c.F_OK) == 0) continue;
                }
                const lp = std.fmt.bufPrintSentinel(&path, "/sys/class/hwmon/{s}/{s}_label", .{ hw, stem }, 0) catch continue;
                var label_buf: [64]u8 = undefined;
                const label = if (readFile(lp, &label_buf)) |t| std.mem.trim(u8, t, " \n") else chip_name;
                if (rawSmcKey(label) or s.suppliedBy(label)) continue;
                const vp = std.fmt.bufPrintSentinel(&path, "/sys/class/hwmon/{s}/{s}", .{ hw, file }, 0) catch continue;
                const uw = std.fmt.parseInt(i64, std.mem.trim(u8, readFile(vp, &small) orelse continue, " \n"), 10) catch continue;
                var key: [32]u8 = undefined;
                const d = findOrAdd(PowerSource, s.gpa, &s.power, std.fmt.bufPrint(&key, "{s}/{s}", .{ hw, stem }) catch continue) orelse continue;
                d.* = .{
                    .name = d.name,
                    .label = .of(label),
                    .device = .of(chip_name),
                    .kind = .sensor,
                    .average = std.mem.endsWith(u8, file, "_average"),
                    .watts = @floatCast(@as(f64, @floatFromInt(@abs(uw))) / 1e6),
                    .seen = true,
                };
            }
        }
    }

    /// Processor time in seconds from clock ticks.
    pub fn seconds(s: *const Sampler, ticks: u64) u64 {
        return ticks / s.hz;
    }
};

// ---- network adapters and disks ----

/// A network adapter, from /proc/net/dev and /sys/class/net.
pub const NetDev = struct {
    name: ShortText,
    /// Bytes received and sent since it came up, and a second over the
    /// last tick.
    rx: u64 = 0,
    tx: u64 = 0,
    rx_rate: f64 = 0,
    tx_rate: f64 = 0,
    /// The link's speed in megabits a second, when it says.
    speed: ?u32 = null,
    /// Its operstate: up, down, dormant, unknown.
    state: ShortText = .{},
    seen: bool = false,
};

/// A block device, from /proc/diskstats and /sys/block.
pub const Disk = struct {
    name: ShortText,
    model: ShortText = .{},
    /// A whole disk, not a partition, a loop device or a RAM disk: the
    /// ones shown.
    whole: bool = false,
    /// Bytes, zero without media.
    size: u64 = 0,
    read_sectors: u64 = 0,
    write_sectors: u64 = 0,
    io_ms: u64 = 0,
    /// Bytes a second, and the share of the last tick it was busy.
    read_rate: f64 = 0,
    write_rate: f64 = 0,
    busy: f32 = 0,
    seen: bool = false,

    pub fn shown(d: *const Disk) bool {
        return d.whole and d.size > 0;
    }
};

// ---- power ----

/// What a power source is, in the order the Power tab lists them.
pub const PowerKind = enum {
    battery,
    ups,
    mains,
    usb,
    other,
    sensor,

    pub fn title(k: PowerKind) []const u8 {
        return switch (k) {
            .battery => "Battery",
            .ups => "UPS",
            .mains => "AC adapter",
            .usb => "USB",
            .other => "Supply",
            .sensor => "Sensor",
        };
    }
};

/// A power supply, from /sys/class/power_supply, or a power reading from
/// /sys/class/hwmon. Each figure is null when the driver does not give it.
pub const PowerSource = struct {
    /// The supply's name, or the sensor's directory and reading, such as
    /// hwmon4/power73.
    name: ShortText = .{},
    /// What it is called: the supply's name or the sensor's label.
    label: ShortText = .{},
    /// The battery's model, or the sensor's chip.
    device: ShortText = .{},
    kind: PowerKind = .other,
    /// Charging, Discharging, Full, Not charging; Online, Offline; empty
    /// for a sensor.
    state: ShortText = .{},
    online: bool = false,
    /// The power it gives or takes now, whichever way it flows.
    watts: ?f32 = null,
    /// A battery's charge, from 0 to 1, and its full charge against
    /// its design's.
    charge: ?f32 = null,
    health: ?f32 = null,
    /// Until it is empty while discharging, or full while charging.
    seconds_left: ?u32 = null,
    cycles: ?u32 = null,
    celsius: ?f32 = null,
    /// A sensor whose reading is an average, as amdgpu's.
    average: bool = false,
    seen: bool = false,

    /// Batteries, UPSes and AC adapters always; other supplies, such
    /// as USB-C ports, while something is plugged in.
    pub fn shown(p: *const PowerSource) bool {
        return switch (p.kind) {
            .battery, .ups, .mains, .sensor => true,
            .usb, .other => p.online,
        };
    }
};

/// An integer from a sysfs file, such as a power supply's power_now.
fn readInt(path: [*:0]const u8) ?i64 {
    var buf: [32]u8 = undefined;
    return std.fmt.parseInt(i64, std.mem.trim(u8, readFile(path, &buf) orelse return null, " \n"), 10) catch null;
}

/// A battery's state and power read again from its own files, power
/// from current and voltage when it gives no power.
fn readBatteryNow(p: *PowerSource, name: []const u8) void {
    var path: [128]u8 = undefined;
    var buf: [32]u8 = undefined;
    const Attr = struct {
        fn of(out: *[128]u8, supply: []const u8, attr: []const u8) [*:0]const u8 {
            return std.fmt.bufPrintSentinel(out, "/sys/class/power_supply/{s}/{s}", .{ supply, attr }, 0) catch "";
        }
    };
    if (readFile(Attr.of(&path, name, "status"), &buf)) |t| p.state.set(std.mem.trim(u8, t, " \n"));
    if (readInt(Attr.of(&path, name, "power_now"))) |uw| {
        p.watts = @floatCast(@as(f64, @floatFromInt(@abs(uw))) / 1e6);
    } else if (readInt(Attr.of(&path, name, "current_now"))) |ua| if (readInt(Attr.of(&path, name, "voltage_now"))) |uv| {
        p.watts = @floatCast(@as(f64, @floatFromInt(@abs(ua))) * @as(f64, @floatFromInt(uv)) / 1e12);
    };
}

/// A power supply's uevent: its kind, state and figures, in the kernel's
/// microwatts, microamps, microvolts, microwatt-hours, microamp-hours
/// and tenths of a degree. Drivers differ: some give energy, some only
/// charge; some give power, some current and voltage; current is
/// negative while discharging on some and positive on others.
pub fn parseSupply(text: []const u8) PowerSource {
    const Key = enum {
        power_now,
        current_now,
        voltage_now,
        energy_now,
        energy_full,
        energy_full_design,
        charge_now,
        charge_full,
        charge_full_design,
        capacity,
        time_to_empty_now,
        time_to_full_now,
        cycle_count,
        temp,
        online,
        present,
    };
    var v: std.EnumArray(Key, ?i64) = .initFill(null);
    var status: []const u8 = "";
    var kind_name: []const u8 = "";
    var model: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const rest = if (std.mem.startsWith(u8, line, "POWER_SUPPLY_")) line["POWER_SUPPLY_".len..] else continue;
        const eq = std.mem.indexOfScalar(u8, rest, '=') orelse continue;
        const val = rest[eq + 1 ..];
        var lower: [64]u8 = undefined;
        if (eq > lower.len) continue;
        const key = std.ascii.lowerString(&lower, rest[0..eq]);
        if (std.mem.eql(u8, key, "status")) {
            status = val;
        } else if (std.mem.eql(u8, key, "type")) {
            kind_name = val;
        } else if (std.mem.eql(u8, key, "model_name")) {
            model = val;
        } else if (std.meta.stringToEnum(Key, key)) |k| {
            v.set(k, std.fmt.parseInt(i64, val, 10) catch null);
        }
    }
    var p: PowerSource = .{
        .kind = if (std.mem.eql(u8, kind_name, "Battery")) .battery else if (std.mem.eql(u8, kind_name, "UPS")) .ups else if (std.mem.eql(u8, kind_name, "Mains")) .mains else if (std.mem.startsWith(u8, kind_name, "USB")) .usb else .other,
        .device = .of(model),
        .online = (v.get(.online) orelse 0) != 0,
    };
    if (p.kind != .battery and p.kind != .ups) {
        p.state.set(if (p.online) "Online" else "Offline");
        if (v.get(.power_now)) |w| p.watts = @floatCast(@as(f64, @floatFromInt(@abs(w))) / 1e6);
        return p;
    }
    if (v.get(.present) == 0) {
        p.state.set("Not present");
        return p;
    }
    p.state.set(status);
    const f = struct {
        fn ratio(a: ?i64, b: ?i64) ?f32 {
            const x = a orelse return null;
            const y = b orelse return null;
            if (y <= 0) return null;
            return @floatCast(@as(f64, @floatFromInt(x)) / @as(f64, @floatFromInt(y)));
        }
    };
    // Watts from power, else from current and voltage.
    var amps: ?f64 = null;
    if (v.get(.current_now)) |ua| amps = @as(f64, @floatFromInt(@abs(ua))) / 1e6;
    if (v.get(.power_now)) |uw| {
        p.watts = @floatCast(@as(f64, @floatFromInt(@abs(uw))) / 1e6);
    } else if (amps) |a| if (v.get(.voltage_now)) |uv| {
        p.watts = @floatCast(a * @as(f64, @floatFromInt(uv)) / 1e6);
    };
    p.charge = if (v.get(.capacity)) |pc| @as(f32, @floatFromInt(std.math.clamp(pc, 0, 100))) / 100 else f.ratio(v.get(.energy_now), v.get(.energy_full)) orelse f.ratio(v.get(.charge_now), v.get(.charge_full));
    p.health = f.ratio(v.get(.energy_full), v.get(.energy_full_design)) orelse f.ratio(v.get(.charge_full), v.get(.charge_full_design));
    if (v.get(.cycle_count)) |n| if (n > 0) {
        p.cycles = @intCast(@min(n, std.math.maxInt(u32)));
    };
    if (v.get(.temp)) |t| p.celsius = @as(f32, @floatFromInt(t)) / 10;
    // Time left as the driver says, else what is left at the rate it
    // flows: energy at the power, or charge at the current.
    const charging = std.mem.eql(u8, status, "Charging");
    if (!charging and !std.mem.eql(u8, status, "Discharging")) return p;
    const said = v.get(if (charging) .time_to_full_now else .time_to_empty_now);
    if (said) |s| if (s > 0) {
        p.seconds_left = @intCast(@min(s, std.math.maxInt(u32)));
        return p;
    };
    const Left = struct {
        fn of(now: ?i64, full: ?i64, rate: ?f64, to_full: bool) ?f64 {
            const n = now orelse return null;
            const r = rate orelse return null;
            if (r <= 0) return null;
            const amount = if (to_full) (full orelse return null) - n else n;
            return @as(f64, @floatFromInt(@max(0, amount))) / 1e6 / r * 3600;
        }
    };
    const hours_s = Left.of(v.get(.energy_now), v.get(.energy_full), if (p.watts) |w| @as(f64, w) else null, charging) orelse
        Left.of(v.get(.charge_now), v.get(.charge_full), amps, charging);
    if (hours_s) |s| p.seconds_left = @intFromFloat(@min(s, std.math.maxInt(u32)));
    return p;
}

/// The reading a hwmon file holds when it is a power one: "power3" for
/// power3_input or power3_average.
pub fn powerReading(file: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, file, "power")) return null;
    const us = std.mem.indexOfScalar(u8, file, '_') orelse return null;
    if (us == "power".len) return null;
    for (file["power".len..us]) |ch| if (!std.ascii.isDigit(ch)) return null;
    const suffix = file[us..];
    if (!std.mem.eql(u8, suffix, "_input") and !std.mem.eql(u8, suffix, "_average")) return null;
    return file[0..us];
}

/// A label Apple's SMC gives a key it has no name for, such as
/// "SMC PP0b": dozens of them, whose meanings are not published.
pub fn rawSmcKey(label: []const u8) bool {
    return label.len == 8 and std.mem.startsWith(u8, label, "SMC ") and std.mem.indexOfScalar(u8, label[4..], ' ') == null;
}

fn findByName(comptime T: type, list: *std.ArrayList(T), name: []const u8) ?*T {
    for (list.items) |*x| if (std.mem.eql(u8, x.name.get(), name)) return x;
    return null;
}

fn findOrAdd(comptime T: type, gpa: std.mem.Allocator, list: *std.ArrayList(T), name: []const u8) ?*T {
    if (findByName(T, list, name)) |x| return x;
    list.append(gpa, .{ .name = .of(name) }) catch return null;
    return &list.items[list.items.len - 1];
}

fn removeUnseen(comptime T: type, list: *std.ArrayList(T)) void {
    var i: usize = 0;
    while (i < list.items.len) {
        if (list.items[i].seen) i += 1 else _ = list.orderedRemove(i);
    }
}

/// The 1, 5 and 15 minute load averages from /proc/loadavg.
pub fn parseLoadavg(text: []const u8) [3]f32 {
    var out: [3]f32 = @splat(0);
    var f = std.mem.tokenizeAny(u8, text, " \n");
    for (&out) |*v| v.* = std.fmt.parseFloat(f32, f.next() orelse break) catch 0;
    return out;
}

/// The microseconds some task stalled, from a /proc/pressure file's
/// "some" line.
pub fn parsePressure(text: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "some ")) continue;
        const at = std.mem.indexOf(u8, line, "total=") orelse return null;
        return std.fmt.parseInt(u64, std.mem.trim(u8, line[at + 6 ..], " "), 10) catch null;
    }
    return null;
}

pub const NetLine = struct { name: []const u8, rx: u64, tx: u64 };

/// Reads /proc/net/dev's adapters: bytes received and sent.
pub fn parseNetDev(text: []const u8, out: []NetLine) usize {
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (n == out.len) break;
        // Large counters can run into the name's colon: "eth0:123".
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " ");
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, '|') != null) continue;
        var f = std.mem.tokenizeScalar(u8, line[colon + 1 ..], ' ');
        var v: [9]u64 = undefined;
        var got: usize = 0;
        while (got < v.len) : (got += 1) {
            const tok = f.next() orelse break;
            v[got] = std.fmt.parseInt(u64, tok, 10) catch 0;
        }
        if (got < v.len) continue;
        out[n] = .{ .name = name, .rx = v[0], .tx = v[8] };
        n += 1;
    }
    return n;
}

pub const DiskLine = struct { name: []const u8, read_sectors: u64, write_sectors: u64, io_ms: u64 };

/// Reads /proc/diskstats: each device's 512-byte sectors read and
/// written, and the milliseconds it was busy.
pub fn parseDiskstats(text: []const u8, out: []DiskLine) usize {
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (n == out.len) break;
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        _ = f.next() orelse continue;
        _ = f.next() orelse continue;
        const name = f.next() orelse continue;
        var v: [10]u64 = undefined;
        var got: usize = 0;
        while (got < v.len) : (got += 1) {
            const tok = f.next() orelse break;
            v[got] = std.fmt.parseInt(u64, tok, 10) catch 0;
        }
        if (got < v.len) continue;
        out[n] = .{ .name = name, .read_sectors = v[2], .write_sectors = v[6], .io_ms = v[9] };
        n += 1;
    }
    return n;
}

/// Ends process `pid` as Task Manager's End Process does: asks it to
/// end (SIGTERM); `kill` makes it (SIGKILL).
pub fn end(pid: i32, kill: bool) Error!void {
    return signal(pid, if (kill) c.SIGKILL else c.SIGTERM);
}

pub const Error = error{ AccessDenied, NoSuchProcess, Failed };

/// Sends signal `sig` to process `pid`.
pub fn signal(pid: i32, sig: c_int) Error!void {
    if (pid <= 0) return error.AccessDenied;
    if (c.kill(pid, sig) == 0) return;
    return errnoError();
}

/// Sets process `pid`'s nice value. Lowering it, to be served sooner,
/// needs CAP_SYS_NICE or room under RLIMIT_NICE.
pub fn setNice(pid: i32, nice: i8) Error!void {
    if (pid <= 0) return error.AccessDenied;
    if (c.setpriority(c.PRIO_PROCESS, @intCast(pid), nice) == 0) return;
    return errnoError();
}

fn errnoError() Error {
    return switch (std.c._errno().*) {
        c.EPERM, c.EACCES => error.AccessDenied,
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
    const line = "1234 (Web (Content) x) S 1000 1234 1234 0 -1 4194560 500 0 0 0 250 75 0 0 25 5 7 0 98765 123456789 3000 18446744073709551615 1 1 0 0 0 0 0 0 0 0 0 0 17 3 0 0 0 0 0\n";
    const st = parseProcStat(line).?;
    try testing.expectEqualStrings("Web (Content) x", st.comm);
    try testing.expectEqual(@as(u8, 'S'), st.state);
    try testing.expectEqual(@as(i32, 1000), st.ppid);
    try testing.expectEqual(@as(u64, 250), st.utime);
    try testing.expectEqual(@as(u64, 75), st.stime);
    try testing.expectEqual(@as(u32, 7), st.threads);
    try testing.expectEqual(@as(i8, 5), st.nice);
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

test "pressure is the some line's total, and the load is three averages" {
    const text =
        \\some avg10=0.52 avg60=0.10 avg300=0.02 total=35350684
        \\full avg10=0.00 avg60=0.00 avg300=0.00 total=99
    ;
    try testing.expectEqual(@as(?u64, 35350684), parsePressure(text));
    try testing.expectEqual(@as(?u64, null), parsePressure("full avg10=0 total=5\n"));
    const l = parseLoadavg("0.00 0.05 1.50 4/626 48360\n");
    try testing.expectEqual(@as(f32, 1.5), l[2]);
    try testing.expectEqual(@as(f32, 0.05), l[1]);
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

test "network adapters are read past the headers, a name touching its counters too" {
    const text =
        \\Inter-|   Receive                                                |  Transmit
        \\ face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed
        \\    lo:     100       1    0    0    0     0          0         0      100       1    0    0    0     0       0          0
        \\eth0:4294967296 9 0 0 0 0 0 0 77 3 0 0 0 0 0 0
        \\ bad: 1 2 3
    ;
    var out: [4]NetLine = undefined;
    const n = parseNetDev(text, &out);
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expectEqualStrings("eth0", out[1].name);
    try testing.expectEqual(@as(u64, 4294967296), out[1].rx);
    try testing.expectEqual(@as(u64, 77), out[1].tx);
}

test "diskstats gives sectors read and written and the busy milliseconds" {
    const text =
        \\ 259       0 nvme0n1 50514 1226 3064392 7300 81300 30646 3812368 10979 0 10601 25354 0 0 0 0 1738 7074
        \\   8      16 sdb 10 0 20 1 2 0 4 0 0 9 1
        \\   1       0 short 1 2 3
    ;
    var out: [4]DiskLine = undefined;
    try testing.expectEqual(@as(usize, 2), parseDiskstats(text, &out));
    try testing.expectEqualStrings("nvme0n1", out[0].name);
    try testing.expectEqual(@as(u64, 3064392), out[0].read_sectors);
    try testing.expectEqual(@as(u64, 3812368), out[0].write_sectors);
    try testing.expectEqual(@as(u64, 10601), out[0].io_ms);
    try testing.expectEqual(@as(u64, 9), out[1].io_ms);
}

test "a battery that gives energy and power reads as its driver says" {
    // An Apple Silicon MacBook's, which is negative while discharging.
    const p = parseSupply(
        \\DEVTYPE=power_supply
        \\POWER_SUPPLY_NAME=macsmc-battery
        \\POWER_SUPPLY_TYPE=Battery
        \\POWER_SUPPLY_STATUS=Discharging
        \\POWER_SUPPLY_PRESENT=1
        \\POWER_SUPPLY_CYCLE_COUNT=157
        \\POWER_SUPPLY_VOLTAGE_NOW=12309000
        \\POWER_SUPPLY_CURRENT_NOW=-629000
        \\POWER_SUPPLY_POWER_NOW=-7742000
        \\POWER_SUPPLY_CHARGE_FULL_DESIGN=8579000
        \\POWER_SUPPLY_CHARGE_FULL=8120000
        \\POWER_SUPPLY_ENERGY_FULL_DESIGN=97800600
        \\POWER_SUPPLY_ENERGY_FULL=92568000
        \\POWER_SUPPLY_ENERGY_NOW=74487600
        \\POWER_SUPPLY_CAPACITY=85
        \\POWER_SUPPLY_TEMP=271
        \\POWER_SUPPLY_TIME_TO_EMPTY_NOW=36840
        \\POWER_SUPPLY_MODEL_NAME=bq40z651
    );
    try testing.expectEqual(PowerKind.battery, p.kind);
    try testing.expectEqualStrings("Discharging", p.state.get());
    try testing.expectEqualStrings("bq40z651", p.device.get());
    try testing.expectApproxEqAbs(@as(f32, 7.742), p.watts.?, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.85), p.charge.?, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 92568000.0 / 97800600.0), p.health.?, 1e-6);
    try testing.expectEqual(@as(?u32, 157), p.cycles);
    try testing.expectApproxEqAbs(@as(f32, 27.1), p.celsius.?, 1e-4);
    try testing.expectEqual(@as(?u32, 36840), p.seconds_left);
}

test "a battery that gives only charge and current has its watts and time worked out" {
    // Positive current while discharging, no power, energy, capacity or
    // time: 3 Ah left at 1.5 A is two hours.
    const p = parseSupply(
        \\POWER_SUPPLY_TYPE=Battery
        \\POWER_SUPPLY_STATUS=Discharging
        \\POWER_SUPPLY_CURRENT_NOW=1500000
        \\POWER_SUPPLY_VOLTAGE_NOW=12000000
        \\POWER_SUPPLY_CHARGE_NOW=3000000
        \\POWER_SUPPLY_CHARGE_FULL=4000000
        \\POWER_SUPPLY_CHARGE_FULL_DESIGN=5000000
        \\POWER_SUPPLY_CYCLE_COUNT=0
    );
    try testing.expectApproxEqAbs(@as(f32, 18), p.watts.?, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.75), p.charge.?, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.8), p.health.?, 1e-6);
    try testing.expectEqual(@as(?u32, 7200), p.seconds_left);
    // A cycle count of 0 is a driver that does not count.
    try testing.expectEqual(@as(?u32, null), p.cycles);
    try testing.expectEqual(@as(?f32, null), p.celsius);
}

test "a charging battery's time left is until it is full" {
    // 20 Wh to go at 10 W is two hours; a time to empty of 0 is unknown.
    const p = parseSupply(
        \\POWER_SUPPLY_TYPE=Battery
        \\POWER_SUPPLY_STATUS=Charging
        \\POWER_SUPPLY_POWER_NOW=10000000
        \\POWER_SUPPLY_ENERGY_NOW=30000000
        \\POWER_SUPPLY_ENERGY_FULL=50000000
        \\POWER_SUPPLY_TIME_TO_EMPTY_NOW=0
    );
    try testing.expectEqual(@as(?u32, 7200), p.seconds_left);
    try testing.expectApproxEqAbs(@as(f32, 0.6), p.charge.?, 1e-6);
    const full = parseSupply("POWER_SUPPLY_TYPE=Battery\nPOWER_SUPPLY_STATUS=Full\nPOWER_SUPPLY_POWER_NOW=0\nPOWER_SUPPLY_ENERGY_NOW=5\nPOWER_SUPPLY_ENERGY_FULL=5\n");
    try testing.expectEqual(@as(?u32, null), full.seconds_left);
    const gone = parseSupply("POWER_SUPPLY_TYPE=Battery\nPOWER_SUPPLY_PRESENT=0\nPOWER_SUPPLY_STATUS=Unknown\n");
    try testing.expectEqualStrings("Not present", gone.state.get());
}

test "adapters are online or offline, and USB ports show only when in use" {
    const ac = parseSupply("POWER_SUPPLY_TYPE=Mains\nPOWER_SUPPLY_ONLINE=1\n");
    try testing.expectEqual(PowerKind.mains, ac.kind);
    try testing.expectEqualStrings("Online", ac.state.get());
    try testing.expect(ac.shown());
    try testing.expect(!parseSupply("POWER_SUPPLY_TYPE=Mains\nPOWER_SUPPLY_ONLINE=0\n").online);
    try testing.expect(parseSupply("POWER_SUPPLY_TYPE=Mains\nPOWER_SUPPLY_ONLINE=0\n").shown());
    try testing.expect(!parseSupply("POWER_SUPPLY_TYPE=USB\nPOWER_SUPPLY_ONLINE=0\n").shown());
    try testing.expect(parseSupply("POWER_SUPPLY_TYPE=USB\nPOWER_SUPPLY_ONLINE=1\n").shown());
}

test "hwmon power readings are inputs or averages, and raw SMC keys are not named" {
    try testing.expectEqualStrings("power73", powerReading("power73_input").?);
    try testing.expectEqualStrings("power1", powerReading("power1_average").?);
    try testing.expect(powerReading("power1_label") == null);
    try testing.expect(powerReading("power_input") == null);
    try testing.expect(powerReading("power1_cap") == null);
    try testing.expect(powerReading("curr1_input") == null);
    try testing.expect(rawSmcKey("SMC PP0b"));
    try testing.expect(!rawSmcKey("Total System Power"));
    try testing.expect(!rawSmcKey("SMC Fan Power"));
}

test "sampling this machine finds this process, and the idle one" {
    var s: Sampler = .init(testing.allocator);
    defer s.deinit();
    s.sample();
    s.sample();
    const me = s.procs.get(@intCast(c.getpid())) orelse return error.NotFound;
    try testing.expect(me.mem_kb > 0);
    try testing.expect(me.threads >= 1);
    try testing.expectEqual(@as(u32, @intCast(c.geteuid())), me.uid);
    try testing.expect(me.user.len > 0);
    try testing.expect(s.procs.contains(idle_pid));
    try testing.expect(s.mem.total > 0 and s.mem.used() <= s.mem.total);
    try testing.expect(s.ncpu >= 1);
    for (s.busy[0 .. s.ncpu + 1]) |b| try testing.expect(b >= 0 and b <= 1);
}

test "a process that runs another program takes that program's name" {
    var fds: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&fds));
    const pid = c.fork();
    if (pid == 0) {
        _ = c.dup2(fds[0], 0);
        _ = c.close(fds[1]);
        const argv = [_:null]?[*:0]const u8{ "sh", "-c", "read l; exec sleep 30" };
        _ = c.execv("/bin/sh", @ptrCast(&argv));
        c._exit(127);
    }
    _ = c.close(fds[0]);
    defer {
        _ = c.kill(pid, c.SIGKILL);
        _ = c.waitpid(pid, null, 0);
        _ = c.close(fds[1]);
    }
    var s: Sampler = .init(testing.allocator);
    defer s.deinit();
    // Until the shell has started, the child is still this test.
    var tries: usize = 0;
    while (tries < 200) : (tries += 1) {
        s.sample();
        if (std.mem.eql(u8, s.procs.get(pid).?.name(), "sh")) break;
        _ = c.usleep(10_000);
    }
    try testing.expectEqualStrings("sh", s.procs.get(pid).?.name());
    _ = c.write(fds[1], "go\n", 3);
    tries = 0;
    while (tries < 200) : (tries += 1) {
        s.sample();
        if (std.mem.eql(u8, s.procs.get(pid).?.name(), "sleep")) break;
        _ = c.usleep(10_000);
    }
    try testing.expectEqualStrings("sleep", s.procs.get(pid).?.name());
}
