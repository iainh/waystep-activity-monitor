//! The Applications tab: the windows open on the desktop, with End Task
//! to close one, Switch To to bring it forward (or a double click), and
//! New Task to start a program. A right click on a window opens a menu
//! to switch to it, minimize or maximize it, end it, go to its process
//! or get its process's info.

const std = @import("std");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Ui = ui.Context;
const Id = ui.Id;
const Rect = ui.Rect;
const table = @import("table.zig");
const sys = @import("sys.zig");
const Icons = @import("icons.zig").Icons;
const Toplevels = @import("toplevels.zig").Toplevels;
const Task = @import("toplevels.zig").Task;

const gpa = std.heap.c_allocator;

pub const Action = union(enum) {
    none,
    end: *Task,
    switch_to: *Task,
    new_task,
    minimize: *Task,
    maximize: *Task,
    go_to: *Task,
    info: *Task,
};

const MenuItem = enum { switch_to, minimize, maximize, end, go_to, info, separator };
const menu_id = Id.of("apps-menu", 0);

pub const Apps = struct {
    /// The windows shown, in the order sorted.
    rows: std.ArrayList(*Task) = .empty,
    columns: [2]table.Column = .{
        .{ .title = "Task", .width = 300 },
        .{ .title = "Status", .width = 90 },
    },
    state: table.State = .{},
    selected: ?*Task = null,
    icons: ?*Icons = null,
    /// The window the open menu is for, and its items.
    menu_task: ?*Task = null,
    menu_items: [8]MenuItem = undefined,
    menu_len: usize = 0,

    /// Takes the windows as they are now, sorted.
    pub fn refresh(a: *Apps, t: *const Toplevels) void {
        t.ready(&a.rows);
        if (a.selected) |s| if (!t.contains(s)) {
            a.selected = null;
        };
        a.sort();
    }

    fn sort(a: *Apps) void {
        const Order = struct {
            descending: bool,
            fn less(o: @This(), x: *Task, y: *Task) bool {
                const ord = std.ascii.orderIgnoreCase(x.name(), y.name());
                if (ord == .eq) return x.serial < y.serial;
                return if (o.descending) ord == .gt else ord == .lt;
            }
        };
        // Both columns sort by name: every window is running.
        std.mem.sort(*Task, a.rows.items, Order{ .descending = a.state.descending }, Order.less);
        a.state.list.selected = null;
        if (a.selected) |s| for (a.rows.items, 0..) |r, i| if (r == s) {
            a.state.list.selected = i;
        };
    }

    pub fn text(a: *const Apps, row: usize, col: usize, _: *[256]u8) []const u8 {
        const t = a.rows.items[row];
        return if (col == 0) t.name() else "Running";
    }

    /// The window's program's picture, else a plain window.
    pub fn icon(a: *const Apps, row: usize) ?*toolkit.raster.Image {
        const ic = a.icons orelse return null;
        return ic.forApp(a.rows.items[row].app_id.items) orelse ic.forProcess("");
    }

    fn openMenu(a: *Apps, u: *Ui, task: *Task, window_width: i32) !void {
        const items = [_]MenuItem{ .switch_to, .minimize, .maximize, .separator, .end, .go_to, .separator, .info };
        var titles: [items.len][]const u8 = undefined;
        for (items, 0..) |it, i| titles[i] = switch (it) {
            .switch_to => "Switch To",
            .minimize => if (task.minimized) "Restore" else "Minimize",
            .maximize => if (task.maximized) "Restore Size" else "Maximize",
            .end => "End Task",
            .go_to => "Go To Process",
            .info => "Get Info...",
            .separator => "",
        };
        try table.openMenu(u, menu_id, &titles, null, window_width);
        @memcpy(a.menu_items[0..items.len], &items);
        a.menu_len = items.len;
        a.menu_task = task;
    }

    /// The action for the menu's choice, if one was made for a window
    /// still open.
    fn menuChoice(a: *Apps, u: *Ui, t: *const Toplevels) Action {
        if (u.measuring) return .none;
        const ch = u.chosen orelse return .none;
        if (ch.id != menu_id) return .none;
        u.chosen = null;
        const task = a.menu_task orelse return .none;
        a.menu_task = null;
        if (ch.index >= a.menu_len or !t.contains(task)) return .none;
        return switch (a.menu_items[ch.index]) {
            .switch_to => .{ .switch_to = task },
            .minimize => .{ .minimize = task },
            .maximize => .{ .maximize = task },
            .end => .{ .end = task },
            .go_to => .{ .go_to = task },
            .info => .{ .info = task },
            .separator => .none,
        };
    }

    pub fn pass(a: *Apps, u: *Ui, area: Rect, t: *const Toplevels) Action {
        const available = t.available();
        const chosen = a.menuChoice(u, t);
        if (chosen != .none) return chosen;
        const m = u.theme.metrics;
        const bh = m.button_height;
        const labels = [_][]const u8{ "End Task", "Switch To", "New Task..." };
        const bw = @max(u.buttonWidth(labels[0], 90), @max(u.buttonWidth(labels[1], 90), u.buttonWidth(labels[2], 90)));
        const list: Rect = .{ .x = area.x, .y = area.y, .w = area.w, .h = area.h - bh - 8 };
        // The task column takes the width the status column leaves.
        a.columns[0].width = @max(80, list.w - 4 - a.columns[1].width);
        const res = table.table(u, "apps", list, &a.columns, &a.state, a.rows.items.len, a);
        if (res.sorted) a.sort();
        const sel: ?*Task = if (a.state.list.selected) |i| (if (i < a.rows.items.len) a.rows.items[i] else null) else null;
        if (res.list.clicked) a.selected = sel;
        if (res.context) if (sel) |s| a.openMenu(u, s, area.x + area.w + area.x) catch {};
        if (!available and u.painting()) {
            const hh = table.headerHeight(u);
            u.label(.{ .x = list.x + 8, .y = list.y + hh + 6, .w = list.w - 16, .h = u.wrapHeight(null, list.w - 16, unavailable) }, unavailable, .{ .wrap = true, .color = u.theme.palette.dark_gray });
        }
        var action: Action = .none;
        if (res.list.double_clicked) if (sel) |s| {
            action = .{ .switch_to = s };
        };
        const y = area.y + area.h - bh;
        var x = area.x + area.w - 3 * bw - 16;
        if (u.button(Id.of("end-task", 0), .{ .x = x, .y = y, .w = bw, .h = bh }, labels[0], .{ .enabled = sel != null })) action = .{ .end = sel.? };
        x += bw + 8;
        if (u.button(Id.of("switch-to", 0), .{ .x = x, .y = y, .w = bw, .h = bh }, labels[1], .{ .enabled = sel != null })) action = .{ .switch_to = sel.? };
        x += bw + 8;
        if (u.button(Id.of("new-task", 0), .{ .x = x, .y = y, .w = bw, .h = bh }, labels[2], .{})) action = .new_task;
        if (sel != null and u.event == .key and u.event.key.key == .delete and u.focus == null) {
            u.event = .none;
            action = .{ .end = sel.? };
        }
        return action;
    }
};

const unavailable = "This desktop does not list its windows to other programs (wlr-foreign-toplevel-management).";

/// The process that owns a window with `app_id`, as near as it can be
/// told: the protocol gives windows no PID, so it is the process named
/// after the app_id, its last dotted part or the program its desktop
/// entry runs. Of several, such as a browser's, the first of the group:
/// one whose parent is not one of them, the oldest of those.
pub fn processFor(app_id: []const u8, s: *const sys.Sampler, command: ?[]const u8) ?sys.Proc {
    if (app_id.len == 0) return null;
    const last = app_id[if (std.mem.lastIndexOfScalar(u8, app_id, '.')) |i| i + 1 else 0..];
    const names = [_][]const u8{ app_id, last, command orelse "" };
    const Match = struct {
        fn any(ns: []const []const u8, name: []const u8) bool {
            for (ns) |n| if (n.len > 0 and std.ascii.eqlIgnoreCase(n, name)) return true;
            return false;
        }
    };
    var best: ?sys.Proc = null;
    var best_root = false;
    var it = s.procs.valueIterator();
    while (it.next()) |p| {
        if (p.pid == sys.idle_pid or !Match.any(&names, p.name())) continue;
        const root = if (s.procs.get(p.ppid)) |pp| !Match.any(&names, pp.name()) else true;
        const better = if (best) |b| (root and !best_root) or (root == best_root and (p.start < b.start or (p.start == b.start and p.pid < b.pid))) else true;
        if (better) {
            best = p.*;
            best_root = root;
        }
    }
    return best;
}

test "a window's process is the first of those named after its app_id" {
    var s: sys.Sampler = .init(gpa);
    defer s.deinit();
    const mk = struct {
        fn f(pid: i32, ppid: i32, start: u64, nm: []const u8) sys.Proc {
            var r: sys.Proc = .{ .pid = pid, .ppid = ppid, .start = start };
            @memcpy(r.name_buf[0..nm.len], nm);
            r.name_len = @intCast(nm.len);
            return r;
        }
    }.f;
    // A browser's parent and its children, the children started earlier
    // in ticks than nothing: the parent is the one whose parent is not
    // a browser. Another program is named after the desktop entry's
    // command, not its id.
    for ([_]sys.Proc{
        mk(1, 0, 1, "systemd"),
        mk(50, 1, 500, "Firefox"),
        mk(40, 50, 600, "firefox"),
        mk(60, 50, 700, "firefox"),
        mk(70, 1, 800, "nautilus"),
    }) |p| try s.procs.put(gpa, p.pid, p);
    try std.testing.expectEqual(@as(i32, 50), processFor("firefox", &s, null).?.pid);
    try std.testing.expectEqual(@as(i32, 50), processFor("org.mozilla.firefox", &s, null).?.pid);
    try std.testing.expectEqual(@as(i32, 70), processFor("org.gnome.Files", &s, "nautilus").?.pid);
    try std.testing.expect(processFor("org.gnome.Files", &s, null) == null);
    try std.testing.expect(processFor("", &s, null) == null);
}
