//! Get Info: a window of one process's details, as they are looked up
//! in /proc. General has its program's path, command line, working
//! directory, user, parent, state, priority, start time, processor time
//! and memory; Open Files the files, sockets, pipes and devices it has
//! open; Libraries the libraries and other files mapped into it;
//! Environment its environment variables; Limits its resource limits.
//! It is read when it opens and on Refresh, not every tick. The kernel
//! shows another user's open files, paths, maps and environment only to
//! root, and the window says so where they would be.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Ui = ui.Context;
const Id = ui.Id;
const Rect = ui.Rect;
const sys = @import("sys.zig");
const format = @import("format.zig");
const table = @import("table.zig");
const tabs = ui.tabs;
const procs = @import("procs.zig");

const gpa = std.heap.c_allocator;
const Allocator = std.mem.Allocator;

pub const File = struct { fd: i32, kind: []const u8, target: []const u8 };

/// What kind of thing an open file's link names.
pub fn fileKind(target: []const u8) []const u8 {
    if (std.mem.startsWith(u8, target, "socket:")) return "Socket";
    if (std.mem.startsWith(u8, target, "pipe:")) return "Pipe";
    if (std.mem.startsWith(u8, target, "anon_inode:")) return "Kernel object";
    if (std.mem.startsWith(u8, target, "/memfd:")) return "Shared memory";
    if (std.mem.startsWith(u8, target, "/dev/")) return "Device";
    return "File";
}

/// A process's environment, NAME=VALUE strings apart by NULs as
/// /proc/PID/environ has them, as name and value.
pub fn environment(a: Allocator, text: []const u8, out: *std.ArrayList([2][]const u8)) !void {
    var vars = std.mem.splitScalar(u8, text, 0);
    while (vars.next()) |v| {
        if (v.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, v, '=') orelse v.len;
        try out.append(a, .{ v[0..eq], if (eq < v.len) v[eq + 1 ..] else "" });
    }
}

/// A process's resource limits from /proc/PID/limits: each limit's name,
/// soft and hard values and units, in columns where the header puts
/// them.
pub fn limits(a: Allocator, text: []const u8, out: *std.ArrayList([4][]const u8)) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    const head = lines.next() orelse return;
    const soft = std.mem.indexOf(u8, head, "Soft Limit") orelse return;
    const hard = std.mem.indexOf(u8, head, "Hard Limit") orelse return;
    const units = std.mem.indexOf(u8, head, "Units") orelse return;
    while (lines.next()) |line| {
        if (line.len <= soft) continue;
        const cut = struct {
            fn f(l: []const u8, from: usize, to: usize) []const u8 {
                return std.mem.trim(u8, l[@min(from, l.len)..@min(to, l.len)], " ");
            }
        }.f;
        try out.append(a, .{ cut(line, 0, soft), cut(line, soft, hard), cut(line, hard, units), cut(line, units, line.len) });
    }
}

/// The files mapped into a process, each once, in the order
/// /proc/PID/maps lists them: each line's path, which may hold spaces.
/// Lines without one, and the kernel's such as [heap], are left out.
pub fn mappedFiles(a: Allocator, maps: []const u8, out: *std.ArrayList([]const u8)) !void {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(a);
    var lines = std.mem.splitScalar(u8, maps, '\n');
    while (lines.next()) |line| {
        // Address, permissions, offset, device and inode, then the path.
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        var fields: usize = 0;
        while (fields < 5) : (fields += 1) _ = f.next() orelse break;
        if (fields < 5) continue;
        const path = std.mem.trim(u8, f.rest(), " ");
        if (path.len == 0 or path[0] != '/') continue;
        const gp = try seen.getOrPut(a, path);
        if (gp.found_existing) continue;
        try out.append(a, path);
    }
}

/// A "Key:   1234 kB" line's number from /proc/PID/status.
pub fn statusKb(status: []const u8, key: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, status, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, key) or line.len <= key.len or line[key.len] != ':') continue;
        var f = std.mem.tokenizeAny(u8, line[key.len + 1 ..], " \t");
        return std.fmt.parseInt(u64, f.next() orelse return null, 10) catch null;
    }
    return null;
}

const denied = "Only root can see this for another user's process.";
const kernel_thread = "None: a kernel thread";
const gone = "Not known: the process has ended.";

pub const Info = struct {
    /// Holds everything read, freed on Refresh.
    arena: std.heap.ArenaAllocator = .init(gpa),
    proc: sys.Proc,
    hz: u64 = 100,
    /// It ended since the window opened; what was read stays.
    ended: bool = false,
    /// The parent and start time were read, so a later load that finds
    /// it ended keeps them.
    read: bool = false,
    parent: []const u8 = "",
    exe: ?[]const u8 = null,
    cmdline: []const u8 = "",
    cwd: ?[]const u8 = null,
    started: []const u8 = "",
    peak_kb: ?u64 = null,
    swap_kb: ?u64 = null,
    files: std.ArrayList(File) = .empty,
    files_denied: bool = false,
    libs: std.ArrayList([]const u8) = .empty,
    libs_denied: bool = false,
    env: std.ArrayList([2][]const u8) = .empty,
    env_denied: bool = false,
    limits: std.ArrayList([4][]const u8) = .empty,
    limits_denied: bool = false,
    page: usize = 0,
    page_state: tabs.State = .{},
    file_cols: [3]table.Column = .{
        .{ .title = "FD", .width = 44, .right = true },
        .{ .title = "Type", .width = 100 },
        .{ .title = "Name", .width = 200, .fill = true },
    },
    file_state: table.State = .{},
    lib_cols: [2]table.Column = .{
        .{ .title = "Name", .width = 180 },
        .{ .title = "Folder", .width = 200, .fill = true },
    },
    lib_state: table.State = .{},
    env_cols: [2]table.Column = .{
        .{ .title = "Name", .width = 160 },
        .{ .title = "Value", .width = 200, .fill = true },
    },
    env_state: table.State = .{},
    limit_cols: [4]table.Column = .{
        .{ .title = "Limit", .width = 170 },
        .{ .title = "Soft Limit", .width = 100, .right = true },
        .{ .title = "Hard Limit", .width = 100, .right = true },
        .{ .title = "Units", .width = 80, .fill = true },
    },
    limit_state: table.State = .{},
    scaled: bool = false,

    pub fn create(p: sys.Proc, s: *const sys.Sampler) !*Info {
        const info = try gpa.create(Info);
        info.* = .{ .proc = p };
        info.load(s);
        return info;
    }

    pub fn destroy(info: *Info) void {
        info.arena.deinit();
        gpa.destroy(info);
    }

    /// Reads it all again, unless the process has ended.
    pub fn load(info: *Info, s: *const sys.Sampler) void {
        info.hz = s.hz;
        const now = s.procs.get(info.proc.pid);
        const live = now != null and now.?.start == info.proc.start;
        if (live) info.proc = now.? else {
            info.ended = true;
            if (info.read) return;
        }
        _ = info.arena.reset(.retain_capacity);
        const a = info.arena.allocator();
        const pid = info.proc.pid;
        info.files = .empty;
        info.libs = .empty;
        info.env = .empty;
        info.limits = .empty;
        info.parent = if (s.procs.get(info.proc.ppid)) |pp|
            std.fmt.allocPrint(a, "{s} (PID {d})", .{ pp.name(), pp.pid }) catch ""
        else if (info.proc.ppid == 0) "None: started by the kernel" else std.fmt.allocPrint(a, "PID {d}", .{info.proc.ppid}) catch "";
        info.exe = link(a, pid, "exe");
        info.cwd = link(a, pid, "cwd");
        info.cmdline = commandLine(a, pid);
        info.started = startTime(a, info.proc.start, info.hz);
        info.read = true;
        // Gone before the first read: its PID may already be another's.
        if (!live) {
            info.files_denied = true;
            info.libs_denied = true;
            info.env_denied = true;
            info.limits_denied = true;
            return;
        }
        var buf: [4096]u8 = undefined;
        var path: [64]u8 = undefined;
        info.peak_kb = null;
        info.swap_kb = null;
        const sp = std.fmt.bufPrintSentinel(&path, "/proc/{d}/status", .{pid}, 0) catch "";
        if (sp.len > 0) if (sys.readFile(sp, &buf)) |st| {
            info.peak_kb = statusKb(st, "VmHWM");
            info.swap_kb = statusKb(st, "VmSwap");
        };
        info.files_denied = !info.readFiles(a);
        std.mem.sort(File, info.files.items, {}, struct {
            fn less(_: void, x: File, y: File) bool {
                return x.fd < y.fd;
            }
        }.less);
        info.file_state.sort = 0;
        info.file_state.descending = false;
        info.libs_denied = !info.readLibs(a);
        info.sortLibs();
        if (readAll(a, pid, "environ")) |t| {
            info.env_denied = false;
            environment(a, t, &info.env) catch {};
        } else info.env_denied = true;
        sortRows(2, info.env.items, info.env_state);
        if (readAll(a, pid, "limits")) |t| {
            info.limits_denied = false;
            limits(a, t, &info.limits) catch {};
        } else info.limits_denied = true;
        sortRows(4, info.limits.items, info.limit_state);
        // Ended while being read, so what failed is missing, not hidden.
        var dir: [32]u8 = undefined;
        const d = std.fmt.bufPrintSentinel(&dir, "/proc/{d}", .{pid}, 0) catch "";
        if (d.len > 0 and c.access(d.ptr, c.F_OK) != 0) info.ended = true;
    }

    /// Kernel threads are kthreadd, PID 2, and its children.
    fn kernelThread(info: *const Info) bool {
        return info.proc.pid == 2 or info.proc.ppid == 2;
    }

    /// Why a detail is missing.
    fn missing(info: *const Info) []const u8 {
        if (info.kernelThread()) return kernel_thread;
        if (info.ended or info.proc.state == 'Z' or info.proc.state == 'X') return gone;
        return denied;
    }

    /// The process's open files; false when the kernel will not say.
    fn readFiles(info: *Info, a: Allocator) bool {
        var path: [64]u8 = undefined;
        const p = std.fmt.bufPrintSentinel(&path, "/proc/{d}/fd", .{info.proc.pid}, 0) catch return false;
        const dir = c.opendir(p.ptr) orelse return false;
        defer _ = c.closedir(dir);
        while (c.readdir(dir)) |de| {
            const name: [*:0]const u8 = @ptrCast(&de.*.d_name);
            const fd = std.fmt.parseInt(i32, std.mem.span(name), 10) catch continue;
            var target: [std.fs.max_path_bytes]u8 = undefined;
            const n = c.readlinkat(c.dirfd(dir), name, &target, target.len);
            if (n < 0) continue;
            const t = a.dupe(u8, target[0..@intCast(n)]) catch continue;
            info.files.append(a, .{ .fd = fd, .kind = fileKind(t), .target = t }) catch {};
        }
        return true;
    }

    /// The files mapped into the process; false when the kernel will not
    /// say.
    fn readLibs(info: *Info, a: Allocator) bool {
        mappedFiles(a, readAll(a, info.proc.pid, "maps") orelse return false, &info.libs) catch {};
        return true;
    }

    fn sortFiles(info: *Info) void {
        const Order = struct {
            col: usize,
            desc: bool,
            fn less(o: @This(), x: File, y: File) bool {
                const ord = switch (o.col) {
                    0 => std.math.order(x.fd, y.fd),
                    1 => std.mem.order(u8, x.kind, y.kind),
                    else => std.mem.order(u8, x.target, y.target),
                };
                if (ord == .eq) return x.fd < y.fd;
                return if (o.desc) ord == .gt else ord == .lt;
            }
        };
        std.mem.sort(File, info.files.items, Order{ .col = info.file_state.sort, .desc = info.file_state.descending }, Order.less);
    }

    fn sortLibs(info: *Info) void {
        const Order = struct {
            col: usize,
            desc: bool,
            fn less(o: @This(), x: []const u8, y: []const u8) bool {
                const ord = if (o.col == 0)
                    std.mem.order(u8, std.fs.path.basename(x), std.fs.path.basename(y))
                else
                    std.mem.order(u8, x, y);
                if (ord == .eq) return std.mem.lessThan(u8, x, y);
                return if (o.desc) ord == .gt else ord == .lt;
            }
        };
        std.mem.sort([]const u8, info.libs.items, Order{ .col = info.lib_state.sort, .desc = info.lib_state.descending }, Order.less);
    }

    const Files = struct {
        info: *const Info,
        pub fn text(f: Files, row: usize, col: usize, buf: *[256]u8) []const u8 {
            const x = f.info.files.items[row];
            return switch (col) {
                0 => std.fmt.bufPrint(buf, "{d}", .{x.fd}) catch "?",
                1 => x.kind,
                else => x.target,
            };
        }
    };

    /// Rows of text, such as the environment's.
    fn Rows(comptime n: usize) type {
        return struct {
            rows: []const [n][]const u8,
            pub fn text(t: @This(), row: usize, col: usize, _: *[256]u8) []const u8 {
                return t.rows[row][col];
            }
        };
    }

    /// The limits, their numbers in threes as the monitor's others are.
    const LimitRows = struct {
        rows: []const [4][]const u8,
        pub fn text(t: LimitRows, row: usize, col: usize, buf: *[256]u8) []const u8 {
            const s = t.rows[row][col];
            // Of realtime timeouts.
            if (col == 3 and std.mem.eql(u8, s, "us")) return "µs";
            return format.thousands(buf, std.fmt.parseInt(u64, s, 10) catch return s);
        }
    };

    const Libs = struct {
        info: *const Info,
        pub fn text(l: Libs, row: usize, col: usize, _: *[256]u8) []const u8 {
            const p = l.info.libs.items[row];
            return if (col == 0) std.fs.path.basename(p) else std.fs.path.dirname(p) orelse "/";
        }
    };

    pub const Result = enum { none, close, refresh };

    /// Where the window goes over one `win_w` by `win_h`: 560 by 520 at
    /// the 20-pixel row it was drawn for, centred.
    pub fn bounds(u: *const Ui, win_w: i32, win_h: i32) Rect {
        const k = @as(f32, @floatFromInt(u.theme.metrics.row_height)) / 20;
        const w: i32 = @min(win_w - 24, @as(i32, @intFromFloat(560 * k)));
        const h: i32 = @min(win_h - 24, @as(i32, @intFromFloat(520 * k)));
        return .{ .x = @divTrunc(win_w - w, 2), .y = @divTrunc(win_h - h, 2), .w = w, .h = h };
    }

    /// The window's contents in `r`, its frame already drawn; it takes
    /// all input.
    pub fn pass(info: *Info, u: *Ui, r: Rect) Result {
        const m = u.theme.metrics;
        const k = @as(f32, @floatFromInt(m.row_height)) / 20;
        if (!info.scaled) {
            info.scaled = true;
            inline for (.{ &info.file_cols, &info.lib_cols, &info.env_cols, &info.limit_cols }) |cols| for (cols) |*col| {
                col.width = @max(@as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(col.width)) * k))), u.textWidth(null, col.title) + 21);
            };
        }
        const w = r.w;
        const h = r.h;
        const a = u.arena.allocator();
        const bold = u.theme.fonts.bold;
        const title = std.fmt.allocPrint(a, "{s} (PID {d})", .{ info.proc.name(), info.proc.pid }) catch "";
        var tbuf: [256]u8 = undefined;
        u.text(bold, r.x + 16, r.y + 16, u.theme.palette.black, ui.fit(bold, title, w - 32, &tbuf));
        const bh = m.button_height;
        const bw = u.buttonWidth("Refresh", 84);
        const by = r.y + h - 16 - bh;
        const top = r.y + 16 + m.line_height + 8;
        const body: Rect = .{ .x = r.x + 12, .y = top, .w = w - 24, .h = by - 12 - top };
        const titles = [_][]const u8{ "General", "Open Files", "Libraries", "Environment", "Limits" };
        const o: tabs.Options = .{ .closable = false, .widths = .fit };
        switch (tabs.tabs(u, .of("info-tab", 0), body, &titles, info.page, &info.page_state, o)) {
            .select => |i| {
                info.page = i;
                u.changed = true;
            },
            else => {},
        }
        const area = tabs.content(u, body, o);
        switch (info.page) {
            0 => info.general(u, area),
            1 => if (info.files_denied) note(u, area, info.missing()) else {
                const res = table.table(u, "info-files", area, &info.file_cols, &info.file_state, info.files.items.len, Files{ .info = info });
                if (res.sorted) info.sortFiles();
            },
            3 => if (info.env_denied) note(u, area, info.missing()) else if (info.env.items.len == 0) note(u, area, "It has no environment variables.") else {
                const res = table.table(u, "info-env", area, &info.env_cols, &info.env_state, info.env.items.len, Rows(2){ .rows = info.env.items });
                if (res.sorted) sortRows(2, info.env.items, info.env_state);
            },
            4 => if (info.limits_denied) note(u, area, info.missing()) else {
                const res = table.table(u, "info-limits", area, &info.limit_cols, &info.limit_state, info.limits.items.len, LimitRows{ .rows = info.limits.items });
                if (res.sorted) sortRows(4, info.limits.items, info.limit_state);
            },
            else => if (info.libs_denied) note(u, area, info.missing()) else if (info.libs.items.len == 0) note(u, area, if (info.kernelThread()) "Nothing is mapped into a kernel thread." else gone) else {
                const res = table.table(u, "info-libs", area, &info.lib_cols, &info.lib_state, info.libs.items.len, Libs{ .info = info });
                if (res.sorted) info.sortLibs();
            },
        }
        var result: Result = .none;
        const right = r.x + w - 16;
        if (u.button(Id.of("info-refresh", 0), .{ .x = right - 2 * bw - 8, .y = by, .w = bw, .h = bh }, "Refresh", .{ .enabled = !info.ended })) result = .refresh;
        if (u.button(Id.of("info-close", 0), .{ .x = right - bw, .y = by, .w = bw, .h = bh }, "Close", .{})) result = .close;
        if (u.event == .key) switch (u.event.key.key) {
            .escape, .enter => result = .close,
            .tab => if (u.event.key.mods.ctrl) {
                info.page = if (u.event.key.mods.shift) (info.page + titles.len - 1) % titles.len else (info.page + 1) % titles.len;
                u.changed = true;
            },
            else => {},
        };
        // Nothing under the window sees its input.
        u.event = .none;
        return result;
    }

    fn general(info: *Info, u: *Ui, area: Rect) void {
        if (!u.painting()) return;
        const a = u.arena.allocator();
        const p = &info.proc;
        const why = info.missing();
        var n0: [32]u8 = undefined;
        var n1: [32]u8 = undefined;
        var n2: [32]u8 = undefined;
        var tb: [32]u8 = undefined;
        const kb = struct {
            fn f(al: Allocator, buf: []u8, v: ?u64) []const u8 {
                return std.fmt.allocPrint(al, "{s} K", .{format.thousands(buf, v orelse return format.none)}) catch "";
            }
        }.f;
        const rows = [_][2][]const u8{
            .{ "Name", p.name() },
            .{ "Path", info.exe orelse why },
            .{ "Command line", if (info.cmdline.len == 0) why else info.cmdline },
            .{ "Working folder", info.cwd orelse why },
            .{ "User", std.fmt.allocPrint(a, "{s} (UID {d})", .{ p.user.get(), p.uid }) catch "" },
            .{ "PID", std.fmt.allocPrint(a, "{d}", .{p.pid}) catch "" },
            .{ "Parent", info.parent },
            .{ "State", if (info.ended) "Ended" else procs.stateName(p.state) },
            .{ "Priority", std.fmt.allocPrint(a, "{s} (nice {d})", .{ procs.priorities[procs.priorityOf(p.nice)].title, p.nice }) catch "" },
            .{ "Started", info.started },
            .{ "CPU time", format.cpuTime(&tb, p.ticks / @max(1, info.hz)) },
            .{ "Memory", kb(a, &n0, p.mem_kb) },
            .{ "Peak memory", kb(a, &n1, info.peak_kb) },
            .{ "Swapped out", kb(a, &n2, info.swap_kb) },
            .{ "Threads", std.fmt.allocPrint(a, "{d}", .{p.threads}) catch "" },
            .{ "Open files", if (info.files_denied) format.none else std.fmt.allocPrint(a, "{d}", .{info.files.items.len}) catch "" },
        };
        var labels: [rows.len][]const u8 = undefined;
        for (rows, 0..) |row, i| labels[i] = row[0];
        const lw = u.labelsWidth(&labels) + 8;
        const vw = area.w - lw;
        const line = u.theme.metrics.line_height + 2;
        var heights: [rows.len]i32 = undefined;
        var total: i32 = 0;
        for (rows, 0..) |row, i| {
            heights[i] = @max(line, u.wrapHeight(null, vw, row[1]) + 2);
            total += heights[i];
        }
        // A long command line gets what the other rows leave, cut short,
        // rather than pushing them off the page.
        var shown = rows;
        if (total > area.h) {
            const room = @max(line, area.h - (total - heights[2])) - 2;
            const cmd = rows[2][1];
            var lo: usize = 0;
            var hi: usize = cmd.len;
            while (lo < hi) {
                const mid = (lo + hi + 1) / 2;
                const t = std.fmt.allocPrint(a, "{s}…", .{cmd[0..mid]}) catch break;
                if (u.wrapHeight(null, vw, t) <= room) lo = mid else hi = mid - 1;
            }
            while (lo > 0 and lo < cmd.len and cmd[lo] & 0xc0 == 0x80) lo -= 1;
            shown[2][1] = std.fmt.allocPrint(a, "{s}…", .{cmd[0..lo]}) catch cmd;
            heights[2] = @max(line, u.wrapHeight(null, vw, shown[2][1]) + 2);
        }
        // Between the page's black and the grey of notes, to be read on
        // the panel.
        const label = ui.Color.mix(u.theme.palette.dark_gray, u.theme.palette.black, 2, 5);
        var y = area.y;
        for (shown, heights) |row, hgt| {
            // Rows that do not fit are left out rather than drawn over
            // the buttons.
            if (y + hgt > area.y + area.h) break;
            u.label(.{ .x = area.x, .y = y, .w = lw, .h = line }, row[0], .{ .color = label });
            u.label(.{ .x = area.x + lw, .y = y, .w = vw, .h = hgt }, row[1], .{ .wrap = true });
            y += hgt;
        }
    }
};

fn note(u: *Ui, area: Rect, s: []const u8) void {
    if (!u.painting()) return;
    u.label(.{ .x = area.x, .y = area.y, .w = area.w, .h = u.wrapHeight(null, area.w, s) }, s, .{ .wrap = true, .color = u.theme.palette.dark_gray });
}

/// Rows of text in `st`'s order, ties in the order of the other columns.
fn sortRows(comptime n: usize, rows: [][n][]const u8, st: table.State) void {
    const Order = struct {
        col: usize,
        desc: bool,
        fn less(o: @This(), x: [n][]const u8, y: [n][]const u8) bool {
            var ord = std.mem.order(u8, x[o.col], y[o.col]);
            if (ord != .eq) return if (o.desc) ord == .gt else ord == .lt;
            for (0..n) |i| {
                ord = std.mem.order(u8, x[i], y[i]);
                if (ord != .eq) return ord == .lt;
            }
            return false;
        }
    };
    std.mem.sort([n][]const u8, rows, Order{ .col = st.sort, .desc = st.descending }, Order.less);
}

/// All of /proc/PID/NAME, or null when the kernel will not say.
fn readAll(a: Allocator, pid: i32, name: []const u8) ?[]const u8 {
    var path: [64]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&path, "/proc/{d}/{s}", .{ pid, name }, 0) catch return null;
    const fd = c.open(p.ptr, c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    var text: std.ArrayList(u8) = .empty;
    while (true) {
        text.ensureUnusedCapacity(a, 64 * 1024) catch return text.items;
        const r = c.read(fd, text.unusedCapacitySlice().ptr, text.unusedCapacitySlice().len);
        if (r < 0) return null;
        if (r == 0) break;
        text.items.len += @intCast(r);
    }
    return text.items;
}

/// Where /proc/PID/NAME links to, or null when the kernel will not say.
fn link(a: Allocator, pid: i32, name: []const u8) ?[]const u8 {
    var path: [64]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&path, "/proc/{d}/{s}", .{ pid, name }, 0) catch return null;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = c.readlink(p.ptr, &buf, buf.len);
    if (n <= 0) return null;
    return a.dupe(u8, buf[0..@intCast(n)]) catch null;
}

/// The command line with its arguments apart by spaces, at most 1024
/// bytes of it; empty for a kernel thread.
fn commandLine(a: Allocator, pid: i32) []const u8 {
    var path: [64]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&path, "/proc/{d}/cmdline", .{pid}, 0) catch return "";
    var buf: [1024]u8 = undefined;
    const text = sys.readFile(p, &buf) orelse return "";
    for (text) |*ch| if (ch.* == 0) {
        ch.* = ' ';
    };
    return a.dupe(u8, std.mem.trimEnd(u8, text, " ")) catch "";
}

/// When a process `start` clock ticks after boot began, in local time.
fn startTime(a: Allocator, start: u64, hz: u64) []const u8 {
    var real: c.struct_timespec = undefined;
    var boot: c.struct_timespec = undefined;
    if (c.clock_gettime(c.CLOCK_REALTIME, &real) != 0 or c.clock_gettime(c.CLOCK_BOOTTIME, &boot) != 0) return "";
    const t: c.time_t = real.tv_sec - boot.tv_sec + @as(c.time_t, @intCast(start / @max(1, hz)));
    var tm: c.struct_tm = undefined;
    if (c.localtime_r(&t, &tm) == null) return "";
    var buf: [64]u8 = undefined;
    const n = c.strftime(&buf, buf.len, "%Y-%m-%d %H:%M:%S", &tm);
    return a.dupe(u8, buf[0..n]) catch "";
}

test "the files mapped into a process are listed once each, paths with spaces whole" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var out: std.ArrayList([]const u8) = .empty;
    try mappedFiles(arena.allocator(),
        \\55d0-55d1 r--p 00000000 00:1f 123  /usr/bin/my app
        \\55d1-55d2 r-xp 00001000 00:1f 123  /usr/bin/my app
        \\7f00-7f01 r--p 00000000 00:1f 456  /usr/lib/libc.so.6
        \\7f01-7f02 rw-p 00000000 00:00 0
        \\7ffc-7ffd rw-p 00000000 00:00 0    [stack]
        \\7f02-7f03 r--p 00000000 00:1f 789  /tmp/gone (deleted)
    , &out);
    try std.testing.expectEqual(@as(usize, 3), out.items.len);
    try std.testing.expectEqualStrings("/usr/bin/my app", out.items[0]);
    try std.testing.expectEqualStrings("/usr/lib/libc.so.6", out.items[1]);
    try std.testing.expectEqualStrings("/tmp/gone (deleted)", out.items[2]);
}

test "status numbers and open files' kinds" {
    const st = "Name:\tbash\nVmHWMish:\t1 kB\nVmHWM:\t    4096 kB\nVmSwap:\t       0 kB\n";
    try std.testing.expectEqual(@as(?u64, 4096), statusKb(st, "VmHWM"));
    try std.testing.expectEqual(@as(?u64, 0), statusKb(st, "VmSwap"));
    try std.testing.expectEqual(@as(?u64, null), statusKb(st, "VmRSS"));
    try std.testing.expectEqualStrings("Socket", fileKind("socket:[1234]"));
    try std.testing.expectEqualStrings("Pipe", fileKind("pipe:[99]"));
    try std.testing.expectEqualStrings("Kernel object", fileKind("anon_inode:[eventfd]"));
    try std.testing.expectEqualStrings("Device", fileKind("/dev/null"));
    try std.testing.expectEqualStrings("File", fileKind("/home/me/devices.txt"));
}

test "environment variables split at the first equals sign" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var out: std.ArrayList([2][]const u8) = .empty;
    try environment(arena.allocator(), "HOME=/home/me\x00OPTS=a=b c\x00ODD\x00EMPTY=\x00", &out);
    try std.testing.expectEqual(@as(usize, 4), out.items.len);
    try std.testing.expectEqualStrings("OPTS", out.items[1][0]);
    try std.testing.expectEqualStrings("a=b c", out.items[1][1]);
    try std.testing.expectEqualStrings("ODD", out.items[2][0]);
    try std.testing.expectEqualStrings("", out.items[2][1]);
    try std.testing.expectEqualStrings("EMPTY", out.items[3][0]);
}

test "limits are cut where the header's columns start" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var out: std.ArrayList([4][]const u8) = .empty;
    try limits(arena.allocator(),
        \\Limit                     Soft Limit           Hard Limit           Units     
        \\Max stack size            8388608              unlimited            bytes     
        \\Max open files            1024                 524288               files     
        \\Max nice priority         0                    0                    
        \\
    , &out);
    try std.testing.expectEqual(@as(usize, 3), out.items.len);
    try std.testing.expectEqualStrings("Max stack size", out.items[0][0]);
    try std.testing.expectEqualStrings("8388608", out.items[0][1]);
    try std.testing.expectEqualStrings("unlimited", out.items[0][2]);
    try std.testing.expectEqualStrings("bytes", out.items[0][3]);
    try std.testing.expectEqualStrings("524288", out.items[1][2]);
    try std.testing.expectEqualStrings("Max nice priority", out.items[2][0]);
    try std.testing.expectEqualStrings("0", out.items[2][2]);
    try std.testing.expectEqualStrings("", out.items[2][3]);
}
