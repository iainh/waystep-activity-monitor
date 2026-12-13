//! The Processes tab: every process with its name, user, PID, share of the
//! processors, processor time and memory, sorted by any column, as a
//! list or as a tree of parents and children, with End Process and End
//! Process Tree. The selection follows its process as the rows are
//! sorted and refreshed, and goes when the process ends.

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

pub const Action = union(enum) {
    none,
    end: sys.Proc,
    end_tree: sys.Proc,
};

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
    /// Rows as a tree, each under its parent, siblings in the sort order.
    tree: bool = false,
    /// Each row's depth in the tree; all 0 in a list.
    depths: std.ArrayList(u16) = .empty,
    /// Scratch for the tree, kept to keep its capacity.
    by_pid: std.AutoHashMapUnmanaged(i32, u32) = .empty,
    links: std.ArrayList(Links) = .empty,
    stack: std.ArrayList(struct { i: u32, depth: u16 }) = .empty,
    ordered: std.ArrayList(sys.Proc) = .empty,

    const none = std.math.maxInt(u32);
    const Links = struct { first: u32 = none, last: u32 = none, next: u32 = none, done: bool = false };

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
        p.depths.resize(gpa, p.rows.items.len) catch {
            p.depths.clearRetainingCapacity();
        };
        @memset(p.depths.items, 0);
        if (p.tree) p.treeOrder() catch {};
        p.state.list.selected = null;
        if (p.selected) |sel| for (p.rows.items, 0..) |r, i| if (r.pid == sel.pid and r.start == sel.start) {
            p.state.list.selected = i;
            break;
        };
        if (p.state.list.selected == null) p.selected = null;
    }

    /// Puts each row under its parent, depth first, keeping siblings in
    /// the sort order. A row whose parent is not listed, or is 0 as
    /// init's and kthreadd's are, is a root: the idle row's PID 0 is no
    /// one's parent. rows
    /// left over, as in a loop of PIDs used again, start trees of their
    /// own.
    fn treeOrder(p: *Procs) !void {
        const rows = p.rows.items;
        const n: u32 = @intCast(rows.len);
        p.by_pid.clearRetainingCapacity();
        try p.by_pid.ensureTotalCapacity(gpa, n);
        for (rows, 0..) |r, i| p.by_pid.putAssumeCapacity(r.pid, @intCast(i));
        try p.links.resize(gpa, n);
        @memset(p.links.items, .{});
        const links = p.links.items;
        // Children in the sorted order: each appended after the last.
        var roots: Links = .{};
        for (rows, 0..) |r, ii| {
            const i: u32 = @intCast(ii);
            const parent = if (r.ppid == sys.idle_pid) null else p.by_pid.get(r.ppid);
            const list = if (parent != null and parent.? != i) &links[parent.?] else &roots;
            if (list.last == none) list.first = i else links[list.last].next = i;
            list.last = i;
        }
        p.ordered.clearRetainingCapacity();
        try p.ordered.ensureTotalCapacity(gpa, n);
        var at: u32 = roots.first;
        var start: u32 = 0;
        while (p.ordered.items.len < n) {
            // The next root, else the first row not yet placed.
            const root = if (at != none) blk: {
                const r = at;
                at = links[at].next;
                break :blk r;
            } else blk: {
                while (links[start].done) start += 1;
                break :blk start;
            };
            if (links[root].done) continue;
            p.stack.clearRetainingCapacity();
            try p.stack.append(gpa, .{ .i = root, .depth = 0 });
            while (p.stack.pop()) |e| {
                if (links[e.i].done) continue;
                links[e.i].done = true;
                p.depths.items[p.ordered.items.len] = e.depth;
                p.ordered.appendAssumeCapacity(rows[e.i]);
                // Pushed last child first, so the first comes out first.
                const mark = p.stack.items.len;
                var ch = links[e.i].first;
                while (ch != none) : (ch = links[ch].next) try p.stack.append(gpa, .{ .i = ch, .depth = e.depth +| 1 });
                std.mem.reverse(@TypeOf(p.stack.items[0]), p.stack.items[mark..]);
            }
        }
        @memcpy(p.rows.items, p.ordered.items);
    }

    pub fn depth(p: *const Procs, row: usize) u16 {
        return if (row < p.depths.items.len) p.depths.items[row] else 0;
    }

    /// `root` and every process under it, parents before their children.
    pub fn descendants(p: *const Procs, root: sys.Proc, out: *std.ArrayList(sys.Proc)) !void {
        out.clearRetainingCapacity();
        try out.append(gpa, root);
        var i: usize = 0;
        while (i < out.items.len) : (i += 1) {
            const pid = out.items[i].pid;
            for (p.rows.items) |r| if (r.ppid == pid and r.pid != pid and r.pid != sys.idle_pid) try out.append(gpa, r);
        }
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

    /// The tab's contents in `area`: what to end, when End Process or End
    /// Process Tree is clicked, or Delete or Shift+Delete pressed.
    pub fn pass(p: *Procs, u: *Ui, area: Rect) Action {
        const bh = u.theme.metrics.button_height;
        const label = "End Process";
        const tree_label = "End Process Tree";
        const show_tree = "Show tree";
        const bw = u.buttonWidth(label, 100);
        const tw = u.buttonWidth(tree_label, 100);
        const list: Rect = .{ .x = area.x, .y = area.y, .w = area.w, .h = area.h - bh - 8 };
        const res = table.table(u, "procs", list, &p.columns, &p.state, p.rows.items.len, p);
        if (res.sorted) p.sort();
        if (res.list.clicked) if (p.selection()) |s| {
            p.selected = .{ .pid = s.pid, .start = s.start };
        };
        const y = area.y + area.h - bh;
        if (u.checkBox(Id.of("show-tree", 0), .{ .x = area.x, .y = y, .w = u.checkWidth(show_tree), .h = bh }, show_tree, &p.tree)) {
            p.sort();
            u.changed = true;
        }
        const sel = p.selection();
        const can_end = sel != null and sel.?.pid != sys.idle_pid;
        // Not init's: that is every process.
        const can_end_tree = can_end and sel.?.pid != 1;
        var action: Action = .none;
        if (u.button(Id.of("end-tree", 0), .{ .x = area.x + area.w - bw - 8 - tw, .y = y, .w = tw, .h = bh }, tree_label, .{ .enabled = can_end_tree })) action = .{ .end_tree = sel.?.* };
        if (u.button(Id.of("end-process", 0), .{ .x = area.x + area.w - bw, .y = y, .w = bw, .h = bh }, label, .{ .enabled = can_end })) action = .{ .end = sel.?.* };
        if (can_end and u.event == .key and u.event.key.key == .delete and u.focus == null) {
            const shift = u.event.key.mods.shift;
            u.event = .none;
            if (!shift) action = .{ .end = sel.?.* } else if (can_end_tree) action = .{ .end_tree = sel.?.* };
        }
        return action;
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

test "a tree puts children under their parents in the sort order, and keeps every row" {
    var p: Procs = .{ .tree = true };
    defer {
        p.rows.deinit(gpa);
        p.depths.deinit(gpa);
        p.by_pid.deinit(gpa);
        p.links.deinit(gpa);
        p.stack.deinit(gpa);
        p.ordered.deinit(gpa);
    }
    const mk = struct {
        fn f(pid: i32, ppid: i32, nm: []const u8) sys.Proc {
            var r: sys.Proc = .{ .pid = pid, .ppid = ppid, .start = 1 };
            @memcpy(r.name_buf[0..nm.len], nm);
            r.name_len = @intCast(nm.len);
            return r;
        }
    }.f;
    // init has zsh and a daemon; zsh has two children, named so that
    // name order is not PID order; an orphan's parent is gone; 50 and 51
    // are each other's parents, as PIDs used again can leave them.
    try p.rows.appendSlice(gpa, &.{
        mk(0, 0, "System Idle Process"),
        mk(2, 0, "kthreadd"),
        mk(1, 0, "init"),
        mk(20, 1, "zsh"),
        mk(30, 20, "vim"),
        mk(31, 20, "less"),
        mk(10, 1, "daemon"),
        mk(77, 999, "orphan"),
        mk(50, 51, "loop-a"),
        mk(51, 50, "loop-b"),
    });
    p.state.sort = @intFromEnum(Column.name);
    p.sort();
    var pids: [10]i32 = undefined;
    var depths: [10]u16 = undefined;
    for (p.rows.items, 0..) |r, i| {
        pids[i] = r.pid;
        depths[i] = p.depth(i);
    }
    try std.testing.expectEqualSlices(i32, &.{ 1, 10, 20, 31, 30, 2, 77, 0, 50, 51 }, &pids);
    try std.testing.expectEqualSlices(u16, &.{ 0, 1, 1, 2, 2, 0, 0, 0, 0, 1 }, &depths);

    // The tree of zsh is it and both its children, it first.
    var out: std.ArrayList(sys.Proc) = .empty;
    defer out.deinit(gpa);
    try p.descendants(p.rows.items[2], &out);
    try std.testing.expectEqual(@as(i32, 20), p.rows.items[2].pid);
    try std.testing.expectEqual(@as(usize, 3), out.items.len);
    try std.testing.expectEqual(@as(i32, 20), out.items[0].pid);

    // As a list again, every depth is 0.
    p.tree = false;
    p.sort();
    for (0..p.rows.items.len) |i| try std.testing.expectEqual(@as(u16, 0), p.depth(i));
}
