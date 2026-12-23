//! The Networking tab, as Windows XP added it to Task Manager: a graph of
//! each adapter's traffic, received and sent, scaled to what it carried,
//! over a table of the adapters with their use of the link, link speed,
//! rates and state. Selecting an adapter gives it the graphs to itself.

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

pub const Column = enum { name, use, speed, received, sent, state };

/// The colour of the sent line, beside the received one in the accent.
pub const sent_color: ui.Color = .hex(0xe08a00);

pub const Net = struct {
    hist: devices.Histories(2) = .{},
    /// The adapters shown, as indexes into the sampler's, sorted.
    rows: std.ArrayList(usize) = .empty,
    columns: [6]table.Column = .{
        .{ .title = "Adapter", .width = 92 },
        .{ .title = "Utilization", .width = 78, .right = true },
        .{ .title = "Link Speed", .width = 78, .right = true },
        .{ .title = "Received", .width = 82, .right = true },
        .{ .title = "Sent", .width = 82, .right = true },
        .{ .title = "State", .width = 70, .fill = true },
    },
    state: table.State = .{},
    selected: ?sys.ShortText = null,
    s: ?*const sys.Sampler = null,

    /// Adds the sampler's rates to the histories and takes the adapters
    /// as they are now. The loopback adapter is left out, as Windows
    /// leaves it out.
    pub fn record(n: *Net, s: *const sys.Sampler) void {
        n.s = s;
        n.hist.begin();
        n.rows.clearRetainingCapacity();
        for (s.nets.items, 0..) |*d, i| {
            if (std.mem.eql(u8, d.name.get(), "lo")) continue;
            n.rows.append(gpa, i) catch {};
            const e = n.hist.get(d.name.get()) orelse continue;
            e.h[0].push(@floatCast(d.rx_rate));
            e.h[1].push(@floatCast(d.tx_rate));
        }
        n.hist.end();
        n.sort();
    }

    fn dev(n: *const Net, row: usize) *const sys.NetDev {
        return &n.s.?.nets.items[n.rows.items[row]];
    }

    fn sort(n: *Net) void {
        const nets = if (n.s) |s| s.nets.items else return;
        const Order = struct {
            nets: []const sys.NetDev,
            col: Column,
            descending: bool,
            fn less(o: @This(), a: usize, b: usize) bool {
                const x = &o.nets[a];
                const y = &o.nets[b];
                const ord: std.math.Order = switch (o.col) {
                    .name => std.ascii.orderIgnoreCase(x.name.get(), y.name.get()),
                    .use => std.math.order(utilization(x) orelse -1, utilization(y) orelse -1),
                    .speed => std.math.order(x.speed orelse 0, y.speed orelse 0),
                    .received => std.math.order(x.rx_rate, y.rx_rate),
                    .sent => std.math.order(x.tx_rate, y.tx_rate),
                    .state => std.ascii.orderIgnoreCase(x.state.get(), y.state.get()),
                };
                if (ord == .eq) return a < b;
                return if (o.descending) ord == .gt else ord == .lt;
            }
        };
        std.mem.sort(usize, n.rows.items, Order{ .nets = nets, .col = @enumFromInt(n.state.sort), .descending = n.state.descending }, Order.less);
        n.state.list.selected = null;
        if (n.selected) |sel| for (n.rows.items, 0..) |r, i| if (std.mem.eql(u8, nets[r].name.get(), sel.get())) {
            n.state.list.selected = i;
        };
    }

    pub fn text(n: *const Net, row: usize, col: usize, buf: *[256]u8) []const u8 {
        const d = n.dev(row);
        return switch (@as(Column, @enumFromInt(col))) {
            .name => d.name.get(),
            .use => if (utilization(d)) |u| (std.fmt.bufPrint(buf, "{d:.2} %", .{u * 100}) catch "?") else format.none,
            .speed => format.linkSpeed(buf, d.speed),
            .received => format.rate(buf, d.rx_rate),
            .sent => format.rate(buf, d.tx_rate),
            .state => d.state.get(),
        };
    }

    pub fn pass(n: *Net, u: *Ui, area: Rect) void {
        const parts = devices.split(u, area, 4);
        const res = table.table(u, "nets", parts.table, &n.columns, &n.state, n.rows.items.len, n);
        if (res.sorted) n.sort();
        if (res.list.clicked) if (n.state.list.selected) |i| {
            n.selected = n.dev(i).name;
        };
        if (u.event == .key and u.event.key.key == .escape and n.selected != null) {
            n.selected = null;
            n.state.list.selected = null;
            u.event = .none;
            u.changed = true;
        }
        devices.legend(u, parts.legend, &.{ .{ u.theme.palette.focus, "Received" }, .{ sent_color, "Sent" } });
        if (!u.painting()) return;
        if (n.rows.items.len == 0) {
            u.label(parts.graphs, "There are no network adapters.", .{ .alignment = .center, .color = u.theme.palette.secondary });
            return;
        }
        const col = graph.Colors.of(&u.theme.palette);
        const shown = devices.graphed(n.state.list.selected, n.rows.items.len, 3);
        for (0..shown.n) |k| {
            const d = n.dev(shown.first + k);
            const e = n.hist.find(d.name.get()) orelse continue;
            const r = devices.stacked(parts.graphs, shown.n, k);
            const count = graph.visible(r, .{}, e.h[0].len);
            const top = format.rateScale(@max(e.h[0].peak(count), e.h[1].peak(count)));
            var title: [64]u8 = undefined;
            var sp: [32]u8 = undefined;
            const t = if (d.speed != null) std.fmt.bufPrint(&title, "{s} ({s})", .{ d.name.get(), format.linkSpeed(&sp, d.speed) }) catch d.name.get() else d.name.get();
            var label: [32]u8 = undefined;
            devices.graphFrame(u, r, t, &.{
                .{ .history = &e.h[0], .line = col.line, .fill = col.fill, .max = @floatCast(top) },
                .{ .history = &e.h[1], .line = sent_color, .max = @floatCast(top) },
            }, format.rate(&label, top));
        }
    }
};

/// The share of its link an adapter used over the last tick, both ways,
/// when the link says its speed.
pub fn utilization(d: *const sys.NetDev) ?f64 {
    const mbps = d.speed orelse return null;
    return (d.rx_rate + d.tx_rate) * 8 / (@as(f64, @floatFromInt(mbps)) * 1e6);
}

test "utilization counts both ways against the link's speed" {
    var d: sys.NetDev = .{ .name = .of("eth0"), .speed = 100, .rx_rate = 1_000_000, .tx_rate = 250_000 };
    try std.testing.expectApproxEqAbs(@as(f64, 0.1), utilization(&d).?, 1e-9);
    d.speed = null;
    try std.testing.expect(utilization(&d) == null);
}
