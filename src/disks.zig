//! The Disks tab: a graph of each disk's active time, the share of the
//! time it was busy, over a table of the disks with their model, active
//! time, read and write rates and capacity. Partitions, loop devices,
//! RAM disks and drives without media are left out. Selecting a disk
//! gives it the graphs to itself.

const std = @import("std");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Ui = ui.Context;
const Rect = ui.Rect;
const sys = @import("sys.zig");
const graph = @import("graph.zig");
const format = @import("format.zig");
const table = @import("table.zig");
const devices = @import("devices.zig");

const gpa = std.heap.c_allocator;

pub const Column = enum { name, model, busy, read, write, size };

pub const Disks = struct {
    hist: devices.Histories(1) = .{},
    /// The disks shown, as indexes into the sampler's, sorted.
    rows: std.ArrayList(usize) = .empty,
    columns: [6]table.Column = .{
        .{ .title = "Disk", .width = 76 },
        .{ .title = "Model", .width = 132, .fill = true },
        .{ .title = "Active Time", .width = 80, .right = true },
        .{ .title = "Read", .width = 76, .right = true },
        .{ .title = "Write", .width = 76, .right = true },
        .{ .title = "Capacity", .width = 76, .right = true },
    },
    state: table.State = .{},
    selected: ?sys.ShortText = null,
    s: ?*const sys.Sampler = null,

    pub fn record(d: *Disks, s: *const sys.Sampler) void {
        d.s = s;
        d.hist.begin();
        d.rows.clearRetainingCapacity();
        for (s.disks.items, 0..) |*k, i| {
            if (!k.shown()) continue;
            d.rows.append(gpa, i) catch {};
            const e = d.hist.get(k.name.get()) orelse continue;
            e.h[0].push(k.busy);
        }
        d.hist.end();
        d.sort();
    }

    fn disk(d: *const Disks, row: usize) *const sys.Disk {
        return &d.s.?.disks.items[d.rows.items[row]];
    }

    fn sort(d: *Disks) void {
        const disks = if (d.s) |s| s.disks.items else return;
        const Order = struct {
            disks: []const sys.Disk,
            col: Column,
            descending: bool,
            fn less(o: @This(), a: usize, b: usize) bool {
                const x = &o.disks[a];
                const y = &o.disks[b];
                const ord: std.math.Order = switch (o.col) {
                    .name => std.ascii.orderIgnoreCase(x.name.get(), y.name.get()),
                    .model => std.ascii.orderIgnoreCase(x.model.get(), y.model.get()),
                    .busy => std.math.order(format.percent(x.busy), format.percent(y.busy)),
                    .read => std.math.order(x.read_rate, y.read_rate),
                    .write => std.math.order(x.write_rate, y.write_rate),
                    .size => std.math.order(x.size, y.size),
                };
                if (ord == .eq) return a < b;
                return if (o.descending) ord == .gt else ord == .lt;
            }
        };
        std.mem.sort(usize, d.rows.items, Order{ .disks = disks, .col = @enumFromInt(d.state.sort), .descending = d.state.descending }, Order.less);
        d.state.list.selected = null;
        if (d.selected) |sel| for (d.rows.items, 0..) |r, i| if (std.mem.eql(u8, disks[r].name.get(), sel.get())) {
            d.state.list.selected = i;
        };
    }

    pub fn text(d: *const Disks, row: usize, col: usize, buf: *[256]u8) []const u8 {
        const k = d.disk(row);
        return switch (@as(Column, @enumFromInt(col))) {
            .name => k.name.get(),
            .model => k.model.get(),
            .busy => std.fmt.bufPrint(buf, "{d} %", .{format.percent(k.busy)}) catch "?",
            .read => format.rate(buf, k.read_rate),
            .write => format.rate(buf, k.write_rate),
            .size => format.bytes(buf, @floatFromInt(k.size)),
        };
    }

    pub fn pass(d: *Disks, u: *Ui, area: Rect) void {
        const parts = devices.split(u, area, 4);
        const res = table.table(u, "disks", parts.table, &d.columns, &d.state, d.rows.items.len, d);
        if (res.sorted) d.sort();
        if (res.list.clicked) if (d.state.list.selected) |i| {
            d.selected = d.disk(i).name;
        };
        if (u.event == .key and u.event.key.key == .escape and d.selected != null) {
            d.selected = null;
            d.state.list.selected = null;
            u.event = .none;
            u.changed = true;
        }
        const col = graph.Colors.of(&u.theme.palette);
        devices.legend(u, parts.legend, &.{.{ col.line, "Active time" }});
        if (!u.painting()) return;
        if (d.rows.items.len == 0) {
            u.label(parts.graphs, "There are no disks.", .{ .alignment = .center, .color = u.theme.palette.dark_gray });
            return;
        }
        const shown = devices.graphed(d.state.list.selected, d.rows.items.len, 3);
        for (0..shown.n) |i| {
            const k = d.disk(shown.first + i);
            const e = d.hist.find(k.name.get()) orelse continue;
            var title: [80]u8 = undefined;
            const t = if (k.model.len > 0) std.fmt.bufPrint(&title, "{s} ({s})", .{ k.name.get(), k.model.get() }) catch k.name.get() else k.name.get();
            devices.graphFrame(u, devices.stacked(parts.graphs, shown.n, i), t, &.{
                .{ .history = &e.h[0], .line = col.line, .fill = col.fill },
            }, "100 %");
        }
    }
};
