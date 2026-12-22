//! The Power tab: a graph of each power source's watts over a table of
//! the batteries, adapters and power sensors, with their state, power,
//! charge, time left, health, cycles and temperature. Batteries come
//! first, then adapters, then sensors. USB-C ports show while something
//! is plugged in. Selecting a source gives it the graphs to itself.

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

pub const Column = enum { name, kind, state, power, charge, time, health, cycles, temp };

pub const Power = struct {
    hist: devices.Histories(1) = .{},
    /// The sources shown, as indexes into the sampler's, sorted.
    rows: std.ArrayList(usize) = .empty,
    columns: [9]table.Column = .{
        .{ .title = "Name", .width = 132, .fill = true },
        .{ .title = "Type", .width = 78 },
        .{ .title = "State", .width = 80 },
        .{ .title = "Power", .width = 56, .right = true },
        .{ .title = "Charge", .width = 56, .right = true },
        .{ .title = "Time Left", .width = 84, .right = true },
        .{ .title = "Health", .width = 52, .right = true },
        .{ .title = "Cycles", .width = 48, .right = true },
        .{ .title = "Temp.", .width = 56, .right = true },
    },
    /// Sorted by type: batteries first.
    state: table.State = .{ .sort = @intFromEnum(Column.kind) },
    selected: ?sys.ShortText = null,
    s: ?*const sys.Sampler = null,

    /// How wide the tab must be to show every column of its table.
    pub fn width(pw: *const Power) i32 {
        var w: i32 = 4;
        for (pw.columns) |col| w += col.width;
        return w;
    }

    pub fn record(pw: *Power, s: *const sys.Sampler) void {
        pw.s = s;
        pw.hist.begin();
        pw.rows.clearRetainingCapacity();
        for (s.power.items, 0..) |*p, i| {
            pw.rows.append(gpa, i) catch {};
            const e = pw.hist.get(p.name.get()) orelse continue;
            e.h[0].push(p.watts orelse 0);
        }
        pw.hist.end();
        pw.sort();
    }

    fn source(pw: *const Power, row: usize) *const sys.PowerSource {
        return &pw.s.?.power.items[pw.rows.items[row]];
    }

    fn sort(pw: *Power) void {
        const list = if (pw.s) |s| s.power.items else return;
        const Order = struct {
            list: []const sys.PowerSource,
            col: Column,
            descending: bool,
            fn opt(comptime T: type, a: ?T, b: ?T) std.math.Order {
                if (a == null or b == null) return std.math.order(@intFromBool(a != null), @intFromBool(b != null));
                return std.math.order(a.?, b.?);
            }
            fn less(o: @This(), a: usize, b: usize) bool {
                const x = &o.list[a];
                const y = &o.list[b];
                var ord: std.math.Order = switch (o.col) {
                    .name => std.ascii.orderIgnoreCase(x.label.get(), y.label.get()),
                    .kind => std.math.order(@intFromEnum(x.kind), @intFromEnum(y.kind)),
                    .state => std.ascii.orderIgnoreCase(x.state.get(), y.state.get()),
                    .power => opt(f32, x.watts, y.watts),
                    .charge => opt(f32, x.charge, y.charge),
                    .time => opt(u32, x.seconds_left, y.seconds_left),
                    .health => opt(f32, x.health, y.health),
                    .cycles => opt(u32, x.cycles, y.cycles),
                    .temp => opt(f32, x.celsius, y.celsius),
                };
                // Alike ones by name, so sensors keep their places.
                if (ord == .eq) ord = std.ascii.orderIgnoreCase(x.label.get(), y.label.get());
                if (ord == .eq) return a < b;
                return if (o.descending) ord == .gt else ord == .lt;
            }
        };
        std.mem.sort(usize, pw.rows.items, Order{ .list = list, .col = @enumFromInt(pw.state.sort), .descending = pw.state.descending }, Order.less);
        pw.state.list.selected = null;
        if (pw.selected) |sel| for (pw.rows.items, 0..) |r, i| if (std.mem.eql(u8, list[r].name.get(), sel.get())) {
            pw.state.list.selected = i;
        };
    }

    pub fn text(pw: *const Power, row: usize, col: usize, buf: *[256]u8) []const u8 {
        const p = pw.source(row);
        return switch (@as(Column, @enumFromInt(col))) {
            .name => p.label.get(),
            .kind => p.kind.title(),
            .state => if (p.state.len > 0) p.state.get() else format.none,
            .power => format.watts(buf, p.watts),
            .charge => share(buf, p.charge),
            .time => format.timeLeft(buf, p.seconds_left),
            .health => share(buf, p.health),
            .cycles => if (p.cycles) |n| (std.fmt.bufPrint(buf, "{d}", .{n}) catch "?") else format.none,
            .temp => if (p.celsius) |t| (std.fmt.bufPrint(buf, "{d:.1} °C", .{t}) catch "?") else format.none,
        };
    }

    /// The rows with graphs: the selected one alone, else the first
    /// three that carried power while the monitor watched, so an
    /// unplugged adapter or an idle rail does not take one.
    fn graphedRows(pw: *const Power, out: *[3]usize) usize {
        const count = pw.rows.items.len;
        if (pw.state.list.selected) |s| if (s < count) {
            out[0] = s;
            return 1;
        };
        var n: usize = 0;
        for (0..count) |row| {
            if (n == out.len) break;
            const e = pw.hist.find(pw.source(row).name.get()) orelse continue;
            // A disconnected adapter can read a few microwatts.
            if (e.h[0].peak(e.h[0].len) < 0.05) continue;
            out[n] = row;
            n += 1;
        }
        if (n > 0) return n;
        n = @min(count, out.len);
        for (0..n) |i| out[i] = i;
        return n;
    }

    pub fn pass(pw: *Power, u: *Ui, area: Rect) void {
        const parts = devices.split(u, area, 6);
        const res = table.table(u, "power", parts.table, &pw.columns, &pw.state, pw.rows.items.len, pw);
        if (res.sorted) pw.sort();
        if (res.list.clicked) if (pw.state.list.selected) |i| {
            pw.selected = pw.source(i).name;
        };
        if (u.event == .key and u.event.key.key == .escape and pw.selected != null) {
            pw.selected = null;
            pw.state.list.selected = null;
            u.event = .none;
            u.changed = true;
        }
        const col = graph.Colors.of(&u.theme.palette);
        devices.legend(u, parts.legend, &.{.{ col.line, "Power" }});
        if (!u.painting()) return;
        if (pw.rows.items.len == 0) {
            u.label(parts.graphs, "There are no batteries, power adapters or power sensors.", .{ .alignment = .center, .color = u.theme.palette.dark_gray });
            return;
        }
        var graphed: [3]usize = undefined;
        const n = pw.graphedRows(&graphed);
        for (graphed[0..n], 0..) |row, i| {
            const p = pw.source(row);
            const e = pw.hist.find(p.name.get()) orelse continue;
            const r = devices.stacked(parts.graphs, n, i);
            const top = format.wattScale(e.h[0].peak(graph.visible(r, .{}, e.h[0].len)));
            var title: [80]u8 = undefined;
            const t = if (p.device.len > 0) std.fmt.bufPrint(&title, "{s} ({s})", .{ p.label.get(), p.device.get() }) catch p.label.get() else p.label.get();
            var label: [32]u8 = undefined;
            devices.graphFrame(u, r, t, &.{
                .{ .history = &e.h[0], .line = col.line, .fill = col.fill, .max = top },
            }, format.watts(&label, top));
        }
    }
};

/// A share from 0 to 1 as a whole percentage, or "–".
fn share(buf: []u8, v: ?f32) []const u8 {
    const x = v orelse return format.none;
    return std.fmt.bufPrint(buf, "{d} %", .{@as(u32, @intFromFloat(@round(@max(0, x) * 100)))}) catch "?";
}
