//! The Processes tab: every process with its name, user, PID, share of the
//! processors, processor time and memory, sorted by any column, and End
//! Process. The selection follows its process as the rows are sorted and
//! refreshed, and goes when the process ends.

const std = @import("std");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Ui = ui.Context;
const Id = ui.Id;
const Rect = ui.Rect;
const sys = @import("sys.zig");
const format = @import("format.zig");
const table = @import("table.zig");

const gpa = std.heap.c_allocator;

pub const Column = enum { name, user, pid, cpu, time, mem };

pub const Procs = struct {
    rows: std.ArrayList(sys.Proc) = .empty,
    columns: [6]table.Column = .{
        .{ .title = "Image Name", .width = 140 },
        .{ .title = "User Name", .width = 80 },
        .{ .title = "PID", .width = 60, .right = true },
        .{ .title = "CPU", .width = 56, .right = true },
        .{ .title = "CPU Time", .width = 80, .right = true },
        .{ .title = "Mem Usage", .width = 88, .right = true },
    },
    state: table.State = .{ .sort = 0 },
    /// The selected process, by PID and start time.
    selected: ?struct { pid: i32, start: u64 } = null,
    hz: u64 = 100,

    /// Takes the sampler's processes as they are now, sorted.
    pub fn refresh(p: *Procs, s: *const sys.Sampler) void {
        p.hz = s.hz;
        p.rows.clearRetainingCapacity();
        p.rows.ensureTotalCapacity(gpa, s.procs.count()) catch return;
        var it = s.procs.valueIterator();
        while (it.next()) |proc| p.rows.appendAssumeCapacity(proc.*);
        p.sort();
    }

    pub fn sort(p: *Procs) void {
        const col: Column = @enumFromInt(p.state.sort);
        std.mem.sort(sys.Proc, p.rows.items, Order{ .col = col, .descending = p.state.descending }, Order.less);
        p.state.list.selected = null;
        if (p.selected) |sel| for (p.rows.items, 0..) |r, i| if (r.pid == sel.pid and r.start == sel.start) {
            p.state.list.selected = i;
            break;
        };
        if (p.state.list.selected == null) p.selected = null;
    }

    const Order = struct {
        col: Column,
        descending: bool,

        fn less(o: Order, a: sys.Proc, b: sys.Proc) bool {
            const ord = compare(o.col, a, b);
            if (ord == .eq) return a.pid < b.pid;
            return if (o.descending) ord == .gt else ord == .lt;
        }
    };

    fn compare(col: Column, a: sys.Proc, b: sys.Proc) std.math.Order {
        return switch (col) {
            .name => std.ascii.orderIgnoreCase(a.name(), b.name()),
            .user => std.ascii.orderIgnoreCase(a.user.get(), b.user.get()),
            .pid => std.math.order(a.pid, b.pid),
            .cpu => std.math.order(format.percent(a.cpu), format.percent(b.cpu)),
            .time => std.math.order(a.ticks, b.ticks),
            .mem => std.math.order(a.mem_kb, b.mem_kb),
        };
    }

    pub fn text(p: *const Procs, row: usize, col: usize, buf: *[256]u8) []const u8 {
        const r = &p.rows.items[row];
        return switch (@as(Column, @enumFromInt(col))) {
            .name => r.name(),
            .user => r.user.get(),
            .pid => std.fmt.bufPrint(buf, "{d}", .{r.pid}) catch "?",
            .cpu => format.percent2(buf, r.cpu),
            .time => format.cpuTime(buf, r.ticks / p.hz),
            .mem => blk: {
                var n: [32]u8 = undefined;
                break :blk std.fmt.bufPrint(buf, "{s} K", .{format.thousands(&n, r.mem_kb)}) catch "?";
            },
        };
    }

    /// The selected process, if it is one that can be ended.
    pub fn selection(p: *const Procs) ?*const sys.Proc {
        const i = p.state.list.selected orelse return null;
        if (i >= p.rows.items.len) return null;
        return &p.rows.items[i];
    }

    /// The tab's contents in `area`. Returns the process to end when End
    /// Process is clicked or Delete pressed.
    pub fn pass(p: *Procs, u: *Ui, area: Rect) ?sys.Proc {
        const bh = u.theme.metrics.button_height;
        const label = "End Process";
        const bw = u.buttonWidth(label, 100);
        const list: Rect = .{ .x = area.x, .y = area.y, .w = area.w, .h = area.h - bh - 8 };
        const res = table.table(u, "procs", list, &p.columns, &p.state, p.rows.items.len, p);
        if (res.sorted) p.sort();
        if (res.list.clicked) if (p.selection()) |s| {
            p.selected = .{ .pid = s.pid, .start = s.start };
        };
        const sel = p.selection();
        const can_end = sel != null and sel.?.pid != sys.idle_pid;
        var end = false;
        if (u.button(Id.of("end-process", 0), .{ .x = area.x + area.w - bw, .y = area.y + area.h - bh, .w = bw, .h = bh }, label, .{ .enabled = can_end })) end = true;
        if (can_end and u.event == .key and u.event.key.key == .delete and u.focus == null) {
            u.event = .none;
            end = true;
        }
        return if (end and can_end) sel.?.* else null;
    }
};

test "rows sort by a column either way, ties by PID, and the selection follows its process" {
    var p: Procs = .{};
    defer p.rows.deinit(gpa);
    const mk = struct {
        fn f(pid: i32, nm: []const u8, mem: u64) sys.Proc {
            var r: sys.Proc = .{ .pid = pid, .start = @intCast(pid * 10), .mem_kb = mem };
            @memcpy(r.name_buf[0..nm.len], nm);
            r.name_len = @intCast(nm.len);
            return r;
        }
    }.f;
    try p.rows.appendSlice(gpa, &.{ mk(30, "bash", 500), mk(4, "Xwayland", 9000), mk(12, "bash", 700), mk(7, "zsh", 700) });
    p.rows.items[1].user = .of("iain");
    p.rows.items[3].user = .of("Daemon");
    p.selected = .{ .pid = 12, .start = 120 };
    p.state.sort = @intFromEnum(Column.name);
    p.state.descending = false;
    p.sort();
    // Case is ignored; the two bash rows keep PID order.
    var pids: [4]i32 = undefined;
    for (p.rows.items, 0..) |r, i| pids[i] = r.pid;
    try std.testing.expectEqualSlices(i32, &.{ 12, 30, 4, 7 }, &pids);
    try std.testing.expectEqual(@as(?usize, 0), p.state.list.selected);
    p.state.sort = @intFromEnum(Column.mem);
    p.state.descending = true;
    p.sort();
    for (p.rows.items, 0..) |r, i| pids[i] = r.pid;
    try std.testing.expectEqualSlices(i32, &.{ 4, 7, 12, 30 }, &pids);
    try std.testing.expectEqual(@as(?usize, 2), p.state.list.selected);
    // By user, case ignored: Daemon, iain, then the two root rows by PID.
    p.state.sort = @intFromEnum(Column.user);
    p.state.descending = false;
    p.sort();
    for (p.rows.items, 0..) |r, i| pids[i] = r.pid;
    try std.testing.expectEqualSlices(i32, &.{ 7, 4, 12, 30 }, &pids);
    // A new process with the selected PID is not the one selected.
    p.rows.items[2].start = 999;
    p.sort();
    try std.testing.expectEqual(@as(?usize, null), p.state.list.selected);
    try std.testing.expect(p.selected == null);
}
