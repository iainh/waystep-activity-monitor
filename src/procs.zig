//! The Processes tab: every process with its name, user, PID, share of the
//! processors, processor time and memory, sorted by any column, as a
//! list or as a tree of parents and children, with End Process and End
//! Process Tree. My processes hides those other users run. Select
//! Columns adds each process's state, nice value, thread count and
//! parent's PID. A right click on a process opens a menu to end, kill,
//! suspend, resume, hang up or interrupt it, or set its priority. The selection follows its process as the rows are
//! sorted and refreshed, and goes when the process ends.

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
const Icons = @import("icons.zig").Icons;
const raster = toolkit.raster;

const gpa = std.heap.c_allocator;

pub const Action = union(enum) {
    none,
    end: sys.Proc,
    end_tree: sys.Proc,
    kill: sys.Proc,
    signal: struct { proc: sys.Proc, sig: c_int, name: []const u8 },
    nice: struct { proc: sys.Proc, nice: i8 },
    select_columns,
    /// Get Info on a process.
    info: sys.Proc,
    /// My processes was turned on or off: the rows are taken again.
    refilter,
};

/// Task Manager's priorities, as nice values.
pub const priorities = [_]struct { title: []const u8, nice: i8 }{
    .{ .title = "High Priority", .nice = -10 },
    .{ .title = "Above Normal Priority", .nice = -5 },
    .{ .title = "Normal Priority", .nice = 0 },
    .{ .title = "Below Normal Priority", .nice = 5 },
    .{ .title = "Low Priority", .nice = 19 },
};

/// The priority nearest a nice value: each level takes the values
/// nearer it than its neighbours.
pub fn priorityOf(nice: i8) usize {
    var best: usize = 0;
    for (priorities, 0..) |pr, i| {
        if (@abs(@as(i32, nice) - pr.nice) < @abs(@as(i32, nice) - priorities[best].nice)) best = i;
    }
    return best;
}

/// What a process's menu can do.
const MenuItem = union(enum) {
    end,
    end_tree,
    kill,
    signal: struct { sig: c_int, title: []const u8 },
    priority: usize,
    info,
    separator,

    fn title(m: MenuItem) []const u8 {
        return switch (m) {
            .separator => "",
            .info => "Get Info...",
            .end => "End Process",
            .end_tree => "End Process Tree",
            .kill => "Kill Now",
            .signal => |sg| sg.title,
            .priority => |i| priorities[i].title,
        };
    }
};

const menu_id = Id.of("proc-menu", 0);

pub const Column = enum { name, user, pid, cpu, time, mem, state, nice, threads, ppid };
pub const column_count = @typeInfo(Column).@"enum".field_names.len;

/// Every column the tab can show, in the order shown; Image Name always.
const all_columns = [column_count]table.Column{
    .{ .title = "Image Name", .width = 140, .fill = true },
    .{ .title = "User Name", .width = 80 },
    .{ .title = "PID", .width = 60, .right = true },
    .{ .title = "CPU", .width = 56, .right = true },
    .{ .title = "CPU Time", .width = 80, .right = true },
    .{ .title = "Mem Usage", .width = 88, .right = true },
    .{ .title = "State", .width = 84 },
    .{ .title = "Nice", .width = 52, .right = true },
    .{ .title = "Threads", .width = 70, .right = true },
    .{ .title = "Parent PID", .width = 76, .right = true },
};
/// Task Manager's columns show at first; the rest when chosen.
const default_shown = [column_count]bool{ true, true, true, true, true, true, false, false, false, false };

/// What a process's state letter means, as ps documents it.
pub fn stateName(state: u8) []const u8 {
    return switch (state) {
        'R' => "Running",
        'S' => "Sleeping",
        'D' => "Disk Wait",
        'T' => "Stopped",
        't' => "Traced",
        'Z' => "Zombie",
        'X' => "Dead",
        'I' => "Idle",
        'P' => "Parked",
        'W' => "Paging",
        else => "Unknown",
    };
}

pub const Procs = struct {
    rows: std.ArrayList(sys.Proc) = .empty,
    /// Every column, with its width, and which are shown.
    columns: [column_count]table.Column = all_columns,
    shown: [column_count]bool = default_shown,
    /// The shown columns as the table has them, and which each is.
    visible: [column_count]table.Column = all_columns,
    order: [column_count]Column = std.enums.values(Column)[0..column_count].*,
    visible_len: usize = 6,
    state: table.State = .{ .sort = 0 },
    /// The selected process, by PID and start time.
    selected: ?struct { pid: i32, start: u64 } = null,
    hz: u64 = 100,
    /// Rows as a tree, each under its parent, siblings in the sort order.
    tree: bool = false,
    /// Only the processes run by `my_uid`, the monitor's user.
    mine_only: bool = false,
    my_uid: u32 = std.math.maxInt(u32),
    /// Each row's depth in the tree; all 0 in a list.
    depths: std.ArrayList(u16) = .empty,
    /// For each row, a bit for each depth up to its own at which another
    /// row follows under the same parent.
    more: std.ArrayList(u64) = .empty,
    /// Scratch for the tree, kept to keep its capacity.
    by_pid: std.AutoHashMapUnmanaged(i32, u32) = .empty,
    links: std.ArrayList(Links) = .empty,
    stack: std.ArrayList(struct { i: u32, depth: u16 }) = .empty,
    ordered: std.ArrayList(sys.Proc) = .empty,
    /// The process the open menu is for, and its items.
    menu_proc: ?sys.Proc = null,
    menu_items: [16]MenuItem = undefined,
    menu_len: usize = 0,
    /// Processes that must not be suspended, as nothing could resume
    /// them from the desktop: the monitor and the compositor.
    keep_running: [2]i32 = .{ -1, -1 },
    /// The window's width, to keep the menu inside it.
    window_width: i32 = 0,
    /// Where each process's picture comes from; none in tests.
    icons: ?*Icons = null,

    const none = std.math.maxInt(u32);
    const Links = struct { first: u32 = none, last: u32 = none, next: u32 = none, done: bool = false };

    /// Takes the sampler's processes as they are now, sorted.
    pub fn refresh(p: *Procs, s: *const sys.Sampler) void {
        p.hz = s.hz;
        p.rows.clearRetainingCapacity();
        p.rows.ensureTotalCapacity(gpa, s.procs.count()) catch return;
        var it = s.procs.valueIterator();
        while (it.next()) |proc| if (!p.mine_only or proc.uid == p.my_uid) p.rows.appendAssumeCapacity(proc.*);
        p.sort();
    }

    /// Builds the table's columns from those shown, with their widths.
    pub fn layout(p: *Procs) void {
        p.visible_len = 0;
        for (p.columns, p.shown, 0..) |col, on, i| if (on or i == 0) {
            p.visible[p.visible_len] = col;
            p.order[p.visible_len] = @enumFromInt(i);
            p.visible_len += 1;
        };
    }

    /// Shows the columns `shown` says, keeping each one's width and the
    /// sort, unless its column goes: then by name.
    pub fn setShown(p: *Procs, shown: [column_count]bool) void {
        for (p.visible[0..p.visible_len], p.order[0..p.visible_len]) |v, col| p.columns[@intFromEnum(col)].width = v.width;
        const sorted_by = p.order[@min(p.state.sort, p.visible_len - 1)];
        p.shown = shown;
        p.shown[0] = true;
        p.layout();
        p.state.sort = 0;
        p.state.descending = if (p.shown[@intFromEnum(sorted_by)]) p.state.descending else false;
        for (p.order[0..p.visible_len], 0..) |col, i| if (col == sorted_by) {
            p.state.sort = i;
        };
        p.sort();
    }

    pub fn sort(p: *Procs) void {
        const col = p.order[@min(p.state.sort, p.visible_len - 1)];
        std.mem.sort(sys.Proc, p.rows.items, Order{ .col = col, .descending = p.state.descending }, Order.less);
        p.depths.resize(gpa, p.rows.items.len) catch {
            p.depths.clearRetainingCapacity();
        };
        @memset(p.depths.items, 0);
        if (p.tree) p.treeOrder() catch {};
        p.followed();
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

    /// Works out `more` from the depths, from the last row up.
    fn followed(p: *Procs) void {
        p.more.resize(gpa, p.depths.items.len) catch return p.more.clearRetainingCapacity();
        var open: u64 = 0;
        var i = p.depths.items.len;
        while (i > 0) {
            i -= 1;
            const d: u6 = @intCast(@min(p.depths.items[i], 63));
            const bit = @as(u64, 1) << d;
            open &= bit | (bit - 1);
            p.more.items[i] = open;
            open |= bit;
        }
    }

    pub fn siblings(p: *const Procs, row: usize) u64 {
        return if (row < p.more.items.len) p.more.items[row] else 0;
    }

    /// Selects `proc` and scrolls to it, showing every user's processes
    /// if it is another's.
    pub fn reveal(p: *Procs, proc: sys.Proc, s: *const sys.Sampler) void {
        if (p.mine_only and proc.uid != p.my_uid) p.mine_only = false;
        p.selected = .{ .pid = proc.pid, .start = proc.start };
        p.refresh(s);
        if (p.state.list.selected) |i| p.state.list.top = i -| 3;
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
            .state => std.mem.order(u8, stateName(a.state), stateName(b.state)),
            .nice => std.math.order(a.nice, b.nice),
            .threads => std.math.order(a.threads, b.threads),
            .ppid => std.math.order(a.ppid, b.ppid),
        };
    }

    pub fn text(p: *const Procs, row: usize, col: usize, buf: *[256]u8) []const u8 {
        const r = &p.rows.items[row];
        return switch (p.order[col]) {
            .name => r.name(),
            .user => r.user.get(),
            .pid => std.fmt.bufPrint(buf, "{d}", .{r.pid}) catch "?",
            .cpu => format.percent2(buf, r.cpu),
            .time => format.cpuTime(buf, r.ticks / p.hz),
            .mem => blk: {
                var n: [32]u8 = undefined;
                break :blk std.fmt.bufPrint(buf, "{s} K", .{format.thousands(&n, r.mem_kb)}) catch "?";
            },
            .state => stateName(r.state),
            .nice => std.fmt.bufPrint(buf, "{d}", .{r.nice}) catch "?",
            .threads => std.fmt.bufPrint(buf, "{d}", .{r.threads}) catch "?",
            .ppid => std.fmt.bufPrint(buf, "{d}", .{r.ppid}) catch "?",
        };
    }

    pub fn icon(p: *const Procs, row: usize) ?*raster.Image {
        const ic = p.icons orelse return null;
        return ic.forProcess(p.rows.items[row].name());
    }

    /// The selected process, if it is one that can be ended.
    pub fn selection(p: *const Procs) ?*const sys.Proc {
        const i = p.state.list.selected orelse return null;
        if (i >= p.rows.items.len) return null;
        return &p.rows.items[i];
    }

    /// Opens the menu for `proc` at the pointer.
    fn openMenu(p: *Procs, u: *Ui, proc: sys.Proc) !void {
        if (u.menu != null) return;
        var items: [16]MenuItem = undefined;
        var n: usize = 0;
        items[n] = .end;
        n += 1;
        if (proc.pid != 1) {
            items[n] = .end_tree;
            n += 1;
        }
        items[n] = .kill;
        n += 1;
        // Signals apart from ending, and priorities apart from both.
        items[n] = .separator;
        n += 1;
        const stopped = proc.state == 'T' or proc.state == 't';
        if (stopped) {
            items[n] = .{ .signal = .{ .sig = c.SIGCONT, .title = "Resume" } };
            n += 1;
        } else if (std.mem.indexOfScalar(i32, &p.keep_running, proc.pid) == null) {
            items[n] = .{ .signal = .{ .sig = c.SIGSTOP, .title = "Suspend" } };
            n += 1;
        }
        items[n] = .{ .signal = .{ .sig = c.SIGHUP, .title = "Hang Up (Reload)" } };
        n += 1;
        items[n] = .{ .signal = .{ .sig = c.SIGINT, .title = "Interrupt" } };
        n += 1;
        items[n] = .separator;
        n += 1;
        const first_priority = n;
        for (0..priorities.len) |i| {
            items[n] = .{ .priority = i };
            n += 1;
        }
        items[n] = .separator;
        n += 1;
        items[n] = .info;
        n += 1;
        var titles: [16][]const u8 = undefined;
        for (items[0..n], 0..) |it, i| titles[i] = it.title();
        // The check mark beside the priority it has now.
        try table.openMenu(u, menu_id, titles[0..n], first_priority + priorityOf(proc.nice), p.window_width);
        p.menu_items = items;
        p.menu_len = n;
        p.menu_proc = proc;
    }

    /// The action for the menu's choice, if one was made.
    fn menuChoice(p: *Procs, u: *Ui) Action {
        if (u.measuring) return .none;
        const ch = u.chosen orelse return .none;
        if (ch.id != menu_id) return .none;
        u.chosen = null;
        const proc = p.menu_proc orelse return .none;
        p.menu_proc = null;
        if (ch.index >= p.menu_len) return .none;
        return switch (p.menu_items[ch.index]) {
            .end => .{ .end = proc },
            .end_tree => .{ .end_tree = proc },
            .kill => .{ .kill = proc },
            .signal => |sg| .{ .signal = .{ .proc = proc, .sig = sg.sig, .name = sg.title } },
            .priority => |i| .{ .nice = .{ .proc = proc, .nice = priorities[i].nice } },
            .info => .{ .info = proc },
            .separator => .none,
        };
    }

    /// The tab's contents in `area`: what to end, when End Process or End
    /// Process Tree is clicked, or Delete or Shift+Delete pressed, or what
    /// was chosen in a process's menu.
    const end_label = "End Process";
    const tree_label = "End Process Tree";
    const show_tree = "Show tree";
    const mine_label = "My processes";
    const cols_label = "Select Columns...";

    /// How wide the tab must be for its row of buttons.
    pub fn minWidth(u: *const Ui) i32 {
        return u.checkWidth(show_tree) + 8 + u.buttonWidth(cols_label, 100) + 8 + u.checkWidth(mine_label) + 16 +
            u.buttonWidth(tree_label, 100) + 8 + u.buttonWidth(end_label, 100);
    }

    pub fn pass(p: *Procs, u: *Ui, area: Rect) Action {
        p.window_width = area.x + area.w + area.x;
        const chosen = p.menuChoice(u);
        if (chosen != .none) return chosen;
        const bh = u.theme.metrics.button_height;
        const label = end_label;
        const bw = u.buttonWidth(label, 100);
        const tw = u.buttonWidth(tree_label, 100);
        const list: Rect = .{ .x = area.x, .y = area.y, .w = area.w, .h = area.h - bh - 8 };
        const res = table.table(u, "procs", list, p.visible[0..p.visible_len], &p.state, p.rows.items.len, p);
        if (res.sorted) p.sort();
        if (res.list.clicked) if (p.selection()) |s| {
            p.selected = .{ .pid = s.pid, .start = s.start };
        };
        if (res.context) if (p.selection()) |s| {
            if (s.pid != sys.idle_pid) p.openMenu(u, s.*) catch {};
        };
        const y = area.y + area.h - bh;
        if (u.checkBox(Id.of("show-tree", 0), .{ .x = area.x, .y = y, .w = u.checkWidth(show_tree), .h = bh }, show_tree, &p.tree)) {
            p.sort();
            u.changed = true;
        }
        const cx = area.x + u.checkWidth(show_tree) + 8;
        const cw = u.buttonWidth(cols_label, 100);
        if (u.button(Id.of("select-columns", 0), .{ .x = cx, .y = y, .w = cw, .h = bh }, cols_label, .{})) return .select_columns;
        if (u.checkBox(Id.of("mine-only", 0), .{ .x = cx + cw + 8, .y = y, .w = u.checkWidth(mine_label), .h = bh }, mine_label, &p.mine_only)) {
            u.changed = true;
            return .refilter;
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

test "a nice value is shown as the nearest of Task Manager's priorities" {
    try std.testing.expectEqualStrings("High Priority", priorities[priorityOf(-20)].title);
    try std.testing.expectEqualStrings("High Priority", priorities[priorityOf(-8)].title);
    try std.testing.expectEqualStrings("Above Normal Priority", priorities[priorityOf(-7)].title);
    try std.testing.expectEqualStrings("Normal Priority", priorities[priorityOf(2)].title);
    try std.testing.expectEqualStrings("Below Normal Priority", priorities[priorityOf(3)].title);
    try std.testing.expectEqualStrings("Below Normal Priority", priorities[priorityOf(12)].title);
    try std.testing.expectEqualStrings("Low Priority", priorities[priorityOf(13)].title);
}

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
        p.more.deinit(gpa);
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
    // The daemon has zsh after it, less has vim, and zsh is init's last.
    try std.testing.expectEqualSlices(u64, &.{ 1, 3, 1, 5, 1 }, p.more.items[0..5]);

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

test "chosen columns keep their widths and the sort, which falls back to the name when its column goes" {
    var p: Procs = .{};
    defer {
        p.rows.deinit(gpa);
        p.depths.deinit(gpa);
        p.more.deinit(gpa);
    }
    const mk = struct {
        fn f(pid: i32, nm: []const u8, threads: u32, mem: u64) sys.Proc {
            var r: sys.Proc = .{ .pid = pid, .start = 1, .threads = threads, .mem_kb = mem, .state = 'S' };
            @memcpy(r.name_buf[0..nm.len], nm);
            r.name_len = @intCast(nm.len);
            return r;
        }
    }.f;
    try p.rows.appendSlice(gpa, &.{ mk(3, "c", 1, 900), mk(1, "a", 40, 100), mk(2, "b", 7, 500) });
    var buf: [256]u8 = undefined;
    var pids: [3]i32 = undefined;

    // Threads and State shown, PID hidden: the table's columns are Image
    // Name, User Name, CPU, CPU Time, Mem Usage, State, Threads.
    var shown = default_shown;
    shown[@intFromEnum(Column.threads)] = true;
    shown[@intFromEnum(Column.state)] = true;
    shown[@intFromEnum(Column.pid)] = false;
    p.state.sort = 2; // PID
    p.setShown(shown);
    try std.testing.expectEqual(@as(usize, 7), p.visible_len);
    try std.testing.expectEqualStrings("Threads", p.visible[6].title);
    try std.testing.expectEqualStrings("Sleeping", p.text(0, 5, &buf));
    // PID went, so the rows sort by name.
    try std.testing.expectEqual(@as(usize, 0), p.state.sort);
    for (p.rows.items, 0..) |r, i| pids[i] = r.pid;
    try std.testing.expectEqualSlices(i32, &.{ 1, 2, 3 }, &pids);

    // Sorted by Threads, most first, and its cells are the counts.
    p.state.sort = 6;
    p.state.descending = true;
    p.sort();
    for (p.rows.items, 0..) |r, i| pids[i] = r.pid;
    try std.testing.expectEqualSlices(i32, &.{ 1, 2, 3 }, &pids);
    try std.testing.expectEqualStrings("40", p.text(0, 6, &buf));
    p.state.descending = false;
    p.sort();
    try std.testing.expectEqualStrings("1", p.text(0, 6, &buf));

    // Hiding State moves Threads left; it stays the sort, and its
    // width, dragged to 99, is kept when it is hidden and shown again.
    p.visible[6].width = 99;
    shown[@intFromEnum(Column.state)] = false;
    p.setShown(shown);
    try std.testing.expectEqual(@as(usize, 5), p.state.sort);
    try std.testing.expectEqual(Column.threads, p.order[5]);
    try std.testing.expect(!p.state.descending);
    shown[@intFromEnum(Column.threads)] = false;
    p.setShown(shown);
    try std.testing.expectEqual(@as(usize, 0), p.state.sort);
    shown[@intFromEnum(Column.threads)] = true;
    p.setShown(shown);
    try std.testing.expectEqual(@as(i32, 99), p.visible[5].width);

    // Image Name cannot be hidden.
    shown[0] = false;
    p.setShown(shown);
    try std.testing.expectEqual(Column.name, p.order[0]);
}

test "My processes keeps only the monitor's user's processes, and turning it off brings the rest back" {
    var s: sys.Sampler = .init(gpa);
    defer s.deinit();
    for ([_][2]u32{ .{ 10, 1000 }, .{ 11, 0 }, .{ 12, 1000 }, .{ 13, 1001 } }) |e| {
        try s.procs.put(gpa, @intCast(e[0]), .{ .pid = @intCast(e[0]), .start = 1, .uid = e[1] });
    }
    var p: Procs = .{ .my_uid = 1000, .mine_only = true };
    defer {
        p.rows.deinit(gpa);
        p.depths.deinit(gpa);
        p.more.deinit(gpa);
    }
    p.state.sort = @intFromEnum(Column.pid);
    p.refresh(&s);
    var pids: [4]i32 = undefined;
    for (p.rows.items, 0..) |r, i| pids[i] = r.pid;
    try std.testing.expectEqualSlices(i32, &.{ 10, 12 }, pids[0..p.rows.items.len]);
    p.mine_only = false;
    p.refresh(&s);
    try std.testing.expectEqual(@as(usize, 4), p.rows.items.len);
}
