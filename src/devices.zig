//! What the Networking and Disks tabs share: each device's histories,
//! kept by name as devices come and go, and their layout of titled graphs
//! stacked over a table.

const std = @import("std");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Ui = ui.Context;
const Rect = ui.Rect;
const sys = @import("sys.zig");
const graph = @import("graph.zig");
const table = @import("table.zig");
const perf = @import("perf.zig");

const gpa = std.heap.c_allocator;

pub const gap = 8;

/// The histories of `n` figures for each device.
pub fn Histories(comptime n: usize) type {
    return struct {
        list: std.ArrayList(*Entry) = .empty,

        const Self = @This();
        pub const Entry = struct {
            name: sys.ShortText,
            h: [n]graph.History = @splat(.{}),
            seen: bool = true,
        };

        pub fn begin(self: *Self) void {
            for (self.list.items) |e| e.seen = false;
        }

        /// The device's entry, made when it is new.
        pub fn get(self: *Self, name: []const u8) ?*Entry {
            const e = self.find(name) orelse blk: {
                const e = gpa.create(Entry) catch return null;
                e.* = .{ .name = .of(name) };
                self.list.append(gpa, e) catch {
                    gpa.destroy(e);
                    return null;
                };
                break :blk e;
            };
            e.seen = true;
            return e;
        }

        /// Drops the devices not seen since `begin`.
        pub fn end(self: *Self) void {
            var i: usize = 0;
            while (i < self.list.items.len) {
                const e = self.list.items[i];
                if (e.seen) {
                    i += 1;
                } else {
                    _ = self.list.orderedRemove(i);
                    gpa.destroy(e);
                }
            }
        }

        pub fn find(self: *const Self, name: []const u8) ?*Entry {
            for (self.list.items) |e| if (std.mem.eql(u8, e.name.get(), name)) return e;
            return null;
        }
    };
}

pub const Parts = struct { graphs: Rect, legend: Rect, table: Rect };

/// Graphs over a legend over a table `rows` rows tall.
pub fn split(u: *const Ui, area: Rect, rows: i32) Parts {
    const m = u.theme.metrics;
    const th = table.headerHeight(u) + rows * m.row_height + 4;
    const lh = m.line_height;
    const gh = area.h - th - lh - 2 * gap;
    return .{
        .graphs = .{ .x = area.x, .y = area.y, .w = area.w, .h = gh },
        .legend = .{ .x = area.x, .y = area.y + gh + gap, .w = area.w, .h = lh },
        .table = .{ .x = area.x, .y = area.y + area.h - th, .w = area.w, .h = th },
    };
}

/// The `i`th of `n` frames stacked in `r`.
pub fn stacked(r: Rect, n: usize, i: usize) Rect {
    const k: i32 = @intCast(@max(1, n));
    const ii: i32 = @intCast(i);
    const h = @divTrunc(r.h - (k - 1) * gap, k);
    return .{ .x = r.x, .y = r.y + ii * (h + gap), .w = r.w, .h = h };
}

/// A titled frame holding a graph of `series`, with `scale`, the value
/// at its top, written in its top left corner.
pub fn graphFrame(u: *Ui, r: Rect, title: []const u8, series: []const graph.Series, scale: []const u8) void {
    if (!u.painting()) return;
    const inner = perf.frame(u, r, title);
    const p = graph.plotArea(inner);
    const clear: Rect = .{ .x = p.x, .y = p.y, .w = ui.textWidth(u.theme.small, scale) + 7, .h = u.theme.metrics.small_height + 1 };
    graph.graph(u.canvas(), &u.theme.palette, inner, series, .{ .clear = clear });
    u.canvas().clipped(p.x, p.y, p.x + p.w, p.y + p.h).text(u.theme.small, .{ .x = p.x + 3, .y = p.y + 1 }, u.theme.palette.secondary, scale);
}

/// Swatches of each colour with its name, as a graph's key.
pub fn legend(u: *Ui, r: Rect, items: []const struct { ui.Color, []const u8 }) void {
    if (!u.painting()) return;
    const f = u.theme.fonts.normal;
    const fh: i32 = @intCast(f.height);
    var x = r.x;
    for (items) |it| {
        u.fill(.{ .x = x, .y = r.y + @divTrunc(r.h - 3, 2), .w = 16, .h = 3 }, it[0]);
        x += 20;
        u.text(f, x, r.y + @divTrunc(r.h - fh, 2), u.theme.palette.black, it[1]);
        x += ui.textWidth(f, it[1]) + 16;
    }
}

/// Which rows have graphs: the selected one alone, else the first few.
pub fn graphed(selected: ?usize, count: usize, most: usize) struct { first: usize, n: usize } {
    if (selected) |s| if (s < count) return .{ .first = s, .n = 1 };
    return .{ .first = 0, .n = @min(count, most) };
}

test "a selected row has the graphs to itself, else the first few share them" {
    try std.testing.expectEqual(@as(usize, 1), graphed(2, 5, 3).n);
    try std.testing.expectEqual(@as(usize, 2), graphed(2, 5, 3).first);
    try std.testing.expectEqual(@as(usize, 3), graphed(null, 5, 3).n);
    try std.testing.expectEqual(@as(usize, 2), graphed(9, 2, 3).n);
}
