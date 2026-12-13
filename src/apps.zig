//! The Applications tab: the windows open on the desktop, with End Task
//! to close one, Switch To to bring it forward (or a double click), and
//! New Task to start a program.

const std = @import("std");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Ui = ui.Context;
const Id = ui.Id;
const Rect = ui.Rect;
const table = @import("table.zig");
const Icons = @import("icons.zig").Icons;
const Toplevels = @import("toplevels.zig").Toplevels;
const Task = @import("toplevels.zig").Task;

const gpa = std.heap.c_allocator;

pub const Action = union(enum) {
    none,
    end: *Task,
    switch_to: *Task,
    new_task,
};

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

    pub fn pass(a: *Apps, u: *Ui, area: Rect, available: bool) Action {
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
