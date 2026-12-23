//! The Performance tab, as Windows 2000's Task Manager lays it out: the
//! processors' use now and its history, memory's, then Linux's load
//! average and pressure stall history, then four groups of figures:
//! totals, physical memory, commit charge and kernel memory.

const std = @import("std");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Ui = ui.Context;
const Id = ui.Id;
const Rect = ui.Rect;
const sys = @import("sys.zig");
const graph = @import("graph.zig");
const format = @import("format.zig");

const gpa = std.heap.c_allocator;

pub const speeds = [_][]const u8{ "High", "Normal", "Low", "Paused" };
/// How often each speed samples, in milliseconds; 0 for never.
pub const speed_ms = [_]u32{ 500, 1000, 4000, 0 };

const gap = 8;

pub const Perf = struct {
    cpu: graph.History = .{},
    kernel: graph.History = .{},
    mem: graph.History = .{},
    /// How much of each tick some task stalled for a processor, memory
    /// and I/O.
    pressure: [3]graph.History = @splat(.{}),
    /// Each processor's, made when the number of processors is known.
    per_cpu: []graph.History = &.{},
    per_kernel: []graph.History = &.{},
    show_kernel: bool = false,
    per_cpu_graphs: bool = false,
    speed: usize = 1,

    pub fn deinit(p: *Perf) void {
        gpa.free(p.per_cpu);
        gpa.free(p.per_kernel);
    }

    /// Adds the sampler's figures to the histories.
    pub fn record(p: *Perf, s: *const sys.Sampler) void {
        if (p.per_cpu.len != s.ncpu) {
            p.deinit();
            p.per_cpu = &.{};
            p.per_kernel = &.{};
            if (gpa.alloc(graph.History, s.ncpu)) |a| {
                if (gpa.alloc(graph.History, s.ncpu)) |b| {
                    for (a, b) |*x, *y| {
                        x.* = .{};
                        y.* = .{};
                    }
                    p.per_cpu = a;
                    p.per_kernel = b;
                } else |_| gpa.free(a);
            } else |_| {}
        }
        p.cpu.push(s.busy[0]);
        p.kernel.push(s.kernel[0]);
        for (p.per_cpu, p.per_kernel, 1..) |*b, *k, i| {
            b.push(s.busy[i]);
            k.push(s.kernel[i]);
        }
        const m = s.mem;
        if (s.pressure) |ps| for (&p.pressure, ps) |*h, v| h.push(v);
        p.mem.push(if (m.total > 0) @floatCast(@as(f64, @floatFromInt(m.used())) / @as(f64, @floatFromInt(m.total))) else 0);
    }

    const Parts = struct {
        cpu_meter: Rect,
        cpu_graph: Rect,
        mem_meter: Rect,
        mem_graph: Rect,
        load: Rect,
        pressure: Rect,
        options: Rect,
        groups: [4]Rect,
    };

    fn groupHeight(u: *const Ui) i32 {
        const m = u.theme.metrics;
        return m.frame_top + 3 * m.line_height + 8;
    }

    fn meterWidth(u: *const Ui) i32 {
        // Wide enough for its value, and for the groups' bold titles.
        const titles = @max(ui.textWidth(u.theme.fonts.bold, "CPU Usage"), ui.textWidth(u.theme.fonts.bold, "MEM Usage"));
        const load = u.textWidth(null, "15 min") + 8 + u.textWidth(null, "99.99") + 16;
        return @max(84, u.textWidth(null, "99999 MB") + 28, titles + 20, load);
    }

    fn parts(u: *const Ui, area: Rect) Parts {
        const m = u.theme.metrics;
        const gh = groupHeight(u);
        const groups_h = 2 * gh + gap;
        const opt_h = m.field_height;
        const row_h = @divTrunc(area.h - groups_h - opt_h - 4 * gap, 3);
        const mw = meterWidth(u);
        var out: Parts = undefined;
        out.cpu_meter = .{ .x = area.x, .y = area.y, .w = mw, .h = row_h };
        out.cpu_graph = .{ .x = area.x + mw + gap, .y = area.y, .w = area.w - mw - gap, .h = row_h };
        out.mem_meter = .{ .x = area.x, .y = area.y + row_h + gap, .w = mw, .h = row_h };
        out.mem_graph = .{ .x = out.cpu_graph.x, .y = out.mem_meter.y, .w = out.cpu_graph.w, .h = row_h };
        out.load = .{ .x = area.x, .y = out.mem_meter.y + row_h + gap, .w = mw, .h = row_h };
        out.pressure = .{ .x = out.cpu_graph.x, .y = out.load.y, .w = out.cpu_graph.w, .h = row_h };
        // Up from the bottom, so the last group ends at the page's margin.
        const gy = area.y + area.h - groups_h;
        out.options = .{ .x = area.x, .y = gy - gap - opt_h, .w = area.w, .h = opt_h };
        const gw = @divTrunc(area.w - gap, 2);
        out.groups = .{
            .{ .x = area.x, .y = gy, .w = gw, .h = gh },
            .{ .x = area.x + area.w - gw, .y = gy, .w = gw, .h = gh },
            .{ .x = area.x, .y = gy + gh + gap, .w = gw, .h = gh },
            .{ .x = area.x + area.w - gw, .y = gy + gh + gap, .w = gw, .h = gh },
        };
        return out;
    }

    const kernel_label = "Show kernel times";
    const per_cpu_label = "One graph per CPU";
    const speed_label = "Update speed:";

    /// The smallest page the tab can be laid out in.
    pub fn minSize(u: *const Ui) [2]i32 {
        const m = u.theme.metrics;
        const row_min = m.frame_top + 3 * m.line_height + 8;
        const h = 3 * row_min + 2 * gap + m.field_height + gap + 2 * groupHeight(u) + gap;
        const group_w = u.labelsWidth(&.{ "System Cache", "Processes", "Nonpaged" }) + u.textWidth(null, "999,999,999") + 28;
        const opts_w = u.checkWidth(kernel_label) + u.checkWidth(per_cpu_label) + u.labelWidth(null, speed_label) + u.popUpWidth(&speeds, 90) + 3 * gap;
        return .{ @max(2 * group_w + gap, opts_w), h };
    }

    /// The tab's contents in `area`. Returns true when the update speed
    /// changed.
    pub fn pass(p: *Perf, u: *Ui, area: Rect, s: *const sys.Sampler) !bool {
        const at = parts(u, area);
        const m = u.theme.metrics;
        const col = graph.Colors.of(&u.theme.palette);

        // The options first, so a press on them is theirs.
        const o = at.options;
        var x = o.x;
        const kw = u.checkWidth(kernel_label);
        if (u.checkBox(Id.of("kernel-times", 0), .{ .x = x, .y = o.y, .w = kw, .h = o.h }, kernel_label, &p.show_kernel)) u.changed = true;
        x += kw + gap;
        const pw = u.checkWidth(per_cpu_label);
        if (u.checkBox(Id.of("per-cpu", 0), .{ .x = x, .y = o.y, .w = pw, .h = o.h }, per_cpu_label, &p.per_cpu_graphs)) u.changed = true;
        const popw = u.popUpWidth(&speeds, 90);
        const lw = u.labelWidth(null, speed_label);
        u.label(.{ .x = o.x + o.w - popw - lw, .y = o.y, .w = lw, .h = o.h }, speed_label, .{});
        const speed_changed = try u.popUp(Id.of("speed", 0), .{ .x = o.x + o.w - popw, .y = o.y, .w = popw, .h = o.h }, &p.speed, .{ .items = &speeds });

        if (!u.painting()) return speed_changed;
        const cv = u.canvas();
        const pal = &u.theme.palette;
        const f = u.theme.fonts.normal;
        var buf: [64]u8 = undefined;

        // Processors.
        const cpu_in = frame(u, at.cpu_meter, "CPU Usage");
        const pct = format.percent(s.busy[0]);
        graph.meter(cv, pal, cpu_in, s.busy[0], f, std.fmt.bufPrint(&buf, "{d} %", .{pct}) catch "");
        const hist_in = frame(u, at.cpu_graph, "CPU Usage History");
        if (p.per_cpu_graphs and p.per_cpu.len > 1) {
            const n: i32 = @intCast(p.per_cpu.len);
            const cols = gridColumns(n, hist_in.w, hist_in.h);
            const rows = @divTrunc(n + cols - 1, cols);
            for (p.per_cpu, p.per_kernel, 0..) |*b, *k, i| {
                const ii: i32 = @intCast(i);
                // Each ends 4 before the next starts, the last at the
                // frame's edge whatever the division leaves.
                const x0 = @divTrunc(@mod(ii, cols) * (hist_in.w + 4), cols);
                const x1 = @divTrunc((@mod(ii, cols) + 1) * (hist_in.w + 4), cols);
                const y0 = @divTrunc(@divTrunc(ii, cols) * (hist_in.h + 4), rows);
                const y1 = @divTrunc((@divTrunc(ii, cols) + 1) * (hist_in.h + 4), rows);
                const r: Rect = .{ .x = hist_in.x + x0, .y = hist_in.y + y0, .w = x1 - x0 - 4, .h = y1 - y0 - 4 };
                cpuGraph(cv, pal, col, r, b, k, p.show_kernel);
            }
        } else cpuGraph(cv, pal, col, hist_in, &p.cpu, &p.kernel, p.show_kernel);

        // Memory.
        const mem_in = frame(u, at.mem_meter, "MEM Usage");
        const used_mb = s.mem.used() / 1024;
        graph.meter(cv, pal, mem_in, p.mem.latest(), f, std.fmt.bufPrint(&buf, "{d} MB", .{used_mb}) catch "");
        const mh = frame(u, at.mem_graph, "Memory Usage History");
        graph.graph(cv, pal, mh, &.{.{ .history = &p.mem, .line = col.line, .fill = col.fill }}, .{});

        // Load and pressure.
        const load_in = frame(u, at.load, "Load");
        const small = u.theme.small;
        const lh = m.line_height;
        const load_top = load_in.y + @divTrunc(load_in.h - 3 * lh, 2);
        for ([_][]const u8{ "1 min", "5 min", "15 min" }, s.load, 0..) |name, v, i| {
            const y = load_top + @as(i32, @intCast(i)) * lh;
            u.text(f, load_in.x, y, pal.black, name);
            const t = std.fmt.bufPrint(&buf, "{d:.2}", .{v}) catch "";
            u.text(f, load_in.x + load_in.w - ui.textWidth(f, t), y, pal.black, t);
        }
        const ph = frame(u, at.pressure, "Pressure Stall History");
        if (s.pressure == null) {
            graph.graph(cv, pal, ph, &.{}, .{});
            u.label(ph, "This kernel does not report pressure stalls (CONFIG_PSI).", .{ .alignment = .center, .color = pal.secondary });
        } else {
            const n = graph.visible(ph, .{}, p.pressure[0].len);
            var peak: f32 = 0;
            for (&p.pressure) |*h| peak = @max(peak, h.peak(n));
            const top = format.shareScale(peak);
            const scale = std.fmt.bufPrint(&buf, "{d} %", .{@as(u32, @intFromFloat(@round(top * 100)))}) catch "";
            const keys = [_][]const u8{ "CPU", "Memory", "I/O" };
            const pa = graph.plotArea(ph);
            var key_w: i32 = ui.textWidth(small, scale) + 9;
            for (keys) |name| key_w += ui.textWidth(small, name) + 8;
            graph.graph(cv, pal, ph, &.{
                .{ .history = &p.pressure[0], .line = col.line, .fill = col.fill, .max = top },
                .{ .history = &p.pressure[1], .line = pressure_colors[1], .max = top },
                .{ .history = &p.pressure[2], .line = pressure_colors[2], .max = top },
            }, .{ .clear = .{ .x = pa.x, .y = pa.y, .w = key_w, .h = m.small_height + 1 } });
            // The scale, then a key, in the plot's top left corner.
            const k = cv.clipped(pa.x, pa.y, pa.x + pa.w, pa.y + pa.h);
            var kx = pa.x + 3;
            k.text(small, .{ .x = kx, .y = pa.y + 1 }, pal.secondary, scale);
            kx += ui.textWidth(small, scale) + 10;
            for (keys, 0..) |name, i| {
                k.text(small, .{ .x = kx, .y = pa.y + 1 }, if (i == 0) col.line else pressure_colors[i], name);
                kx += ui.textWidth(small, name) + 8;
            }
        }

        // The figures.
        const mem = s.mem;
        figures(u, at.groups[0], "Totals", .{
            .{ "Handles", s.handles },
            .{ "Threads", s.threads },
            .{ "Processes", @as(u64, s.count()) },
        });
        figures(u, at.groups[1], "Physical Memory (K)", .{
            .{ "Total", mem.total },
            .{ "Available", mem.available },
            .{ "System Cache", mem.cache() },
        });
        figures(u, at.groups[2], "Commit Charge (K)", .{
            .{ "Total", mem.committed },
            .{ "Limit", mem.commit_limit },
            .{ "Peak", s.commit_peak },
        });
        figures(u, at.groups[3], "Kernel Memory (K)", .{
            .{ "Total", mem.kernelPaged() + mem.kernelNonpaged() },
            .{ "Paged", mem.kernelPaged() },
            .{ "Nonpaged", mem.kernelNonpaged() },
        });
        return speed_changed;
    }
};

/// The pressure lines' colours: processors in the accent, memory amber,
/// I/O red.
const pressure_colors = [3]ui.Color{ .hex(0x224cd6), .hex(0xe08a00), .hex(0xd02828) };

fn cpuGraph(cv: ui.Canvas, pal: *const ui.Palette, col: graph.Colors, r: Rect, busy: *const graph.History, kernel: *const graph.History, show_kernel: bool) void {
    if (show_kernel) {
        graph.graph(cv, pal, r, &.{
            .{ .history = busy, .line = col.line, .fill = col.fill },
            .{ .history = kernel, .line = col.kernel },
        }, .{});
    } else graph.graph(cv, pal, r, &.{.{ .history = busy, .line = col.line, .fill = col.fill }}, .{});
}

/// How many columns `n` graphs take in a `w` by `h` area, so each is
/// about as wide as it is tall, but no more than fill the rows that makes.
pub fn gridColumns(n: i32, w: i32, h: i32) i32 {
    const ratio = @as(f32, @floatFromInt(@max(1, w))) / @as(f32, @floatFromInt(@max(1, h)));
    const cols: i32 = @intFromFloat(@ceil(@sqrt(@as(f32, @floatFromInt(n)) * ratio)));
    const rows = @divTrunc(n + cols - 1, cols);
    return std.math.clamp(@divTrunc(n + rows - 1, rows), 1, n);
}

/// A titled group frame at `r`; returns the area inside it.
pub fn frame(u: *Ui, r: Rect, title: []const u8) Rect {
    u.frameBox(r, title);
    const ft = u.theme.metrics.frame_top;
    return .{ .x = r.x + 8, .y = r.y + ft, .w = r.w - 16, .h = r.h - ft - 8 };
}

/// A group of three figures, each a label with its value on the right.
fn figures(u: *Ui, r: Rect, title: []const u8, rows: [3]struct { []const u8, u64 }) void {
    const inner = frame(u, r, title);
    const lh = u.theme.metrics.line_height;
    const f = u.theme.fonts.normal;
    const black = u.theme.palette.black;
    for (rows, 0..) |row, i| {
        const y = inner.y + @as(i32, @intCast(i)) * lh;
        u.text(f, inner.x, y, black, row[0]);
        var buf: [32]u8 = undefined;
        const v = format.thousands(&buf, row[1]);
        u.text(f, inner.x + inner.w - ui.textWidth(f, v), y, black, v);
    }
}

test "processor graphs are laid out about square" {
    // 14 processors in a 360 by 120 area: 7 across, 2 down.
    try std.testing.expectEqual(@as(i32, 7), gridColumns(14, 360, 120));
    try std.testing.expectEqual(@as(i32, 2), gridColumns(4, 200, 200));
    // 9 across would leave 5 in the second row; 7 fill both.
    try std.testing.expectEqual(@as(i32, 7), gridColumns(14, 470, 91));
    try std.testing.expectEqual(@as(i32, 1), gridColumns(1, 10, 500));
    try std.testing.expectEqual(@as(i32, 3), gridColumns(3, 1000, 10));
}
