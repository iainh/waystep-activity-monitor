//! A history graph and a meter, drawn as the toolkit's `look` draws its
//! controls: from values the caller passes in, keeping nothing between
//! calls, in a white well like a list's, in the palette's colours.
//!
//! The graph is Task Manager's history: the newest sample at the right
//! edge, older ones further left, on a grid that scrolls left with them.
//! Its curves are antialiased and drawn at device pixels, so they stay
//! sharp on a scaled output; the cost is one pass over the plot's pixels.

const std = @import("std");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Canvas = ui.Canvas;
const Rect = ui.Rect;
const Rgb = ui.Color;
const Palette = ui.Palette;
const Font = ui.Font;

/// The last samples of a figure, such as a share from 0 to 1 or bytes a
/// second, oldest dropped first.
pub const History = struct {
    /// Enough for a plot 2048 logical pixels wide at the closest step.
    pub const capacity = 1024;

    values: [capacity]f32 = @splat(0),
    /// Where the next sample goes, and how many are kept.
    head: usize = 0,
    len: usize = 0,
    /// Samples ever added: the grid scrolls by it.
    added: u64 = 0,

    pub fn push(h: *History, v: f32) void {
        h.values[h.head] = if (std.math.isNan(v)) 0 else @max(0, v);
        h.head = (h.head + 1) % capacity;
        h.len = @min(h.len + 1, capacity);
        h.added +%= 1;
    }

    /// The sample `age` ticks old: 0 is the newest. Only for
    /// `age < len`.
    pub fn at(h: *const History, age: usize) f32 {
        return h.values[(h.head + capacity - 1 - age) % capacity];
    }

    pub fn latest(h: *const History) f32 {
        return if (h.len == 0) 0 else h.at(0);
    }

    /// The largest of the newest `n` samples.
    pub fn peak(h: *const History, n: usize) f32 {
        var m: f32 = 0;
        for (0..@min(n, h.len)) |i| m = @max(m, h.at(i));
        return m;
    }
};

/// A curve on a graph: its history, its line, and what fills under it.
pub const Series = struct {
    history: *const History,
    line: Rgb,
    fill: ?Rgb = null,
    /// The value at the plot's top; larger ones are drawn at it.
    max: f32 = 1,

    fn at(s: Series, age: usize) f32 {
        return std.math.clamp(s.history.at(age) / s.max, 0, 1);
    }
};

pub const Colors = struct {
    grid: Rgb,
    /// The busy time's line and what fills under it.
    line: Rgb,
    fill: Rgb,
    /// The kernel's share, a second line.
    kernel: Rgb,
    /// A meter's lit and unlit segments.
    lit: Rgb,
    unlit: Rgb,

    /// The palette's accent for the curve, as a slider fills its track,
    /// with a light blue grid and a red kernel line as Task Manager's.
    pub fn of(pal: *const Palette) Colors {
        return .{
            .grid = Rgb.mix(pal.white, pal.selection_edge, 2, 5),
            .line = pal.focus,
            .fill = pal.selection,
            .kernel = .hex(0xd02828),
            .lit = pal.accent_bottom,
            .unlit = Rgb.mix(pal.white, pal.shade, 1, 2),
        };
    }
};

pub const Options = struct {
    /// Logical pixels between samples.
    step: i32 = 3,
    /// Logical pixels between grid lines.
    grid: i32 = 12,
    /// Left clear of the grid, under text the caller writes there.
    clear: Rect = .{ .w = 0, .h = 0 },
};

/// Where a graph in `r` plots: inside the well's outline and shadow.
pub fn plotArea(r: Rect) Rect {
    return r.inset(2);
}

/// A history graph of `series` in a well at `r`, each drawn over the
/// ones before it.
pub fn graph(cv: Canvas, pal: *const Palette, r: Rect, series: []const Series, o: Options) void {
    if (r.w < 6 or r.h < 6) return;
    const col = Colors.of(pal);
    const corners: ui.look.Corners = .save(cv, r.x, r.y, r.w, r.h);
    defer corners.round(cv, pal.outline);
    cv.fill(r, pal.white);
    ui.look.well(cv, pal, r, false);
    const p = plotArea(r);
    const k = cv.clipped(p.x, p.y, p.x + p.w, p.y + p.h);
    const x0: f32 = @floatFromInt(p.x);
    const y0: f32 = @floatFromInt(p.y);
    const x1: f32 = @floatFromInt(p.x + p.w);
    const y1: f32 = @floatFromInt(p.y + p.h);
    const flat = Canvas.Ramp.flat;

    // The grid: rows up from the bottom, columns moving left with the
    // samples. Drawn as the curves are, so they lie over it at any scale.
    const g = @max(2, o.grid);
    var y = p.y + p.h - g;
    while (y > p.y) : (y -= g) {
        const fy: f32 = @floatFromInt(y);
        k.rect(x0, fy, x1, fy + 1, flat(col.grid));
    }
    const added = if (series.len > 0) series[0].history.added else 0;
    const shift: i32 = @intCast((added * @as(u64, @intCast(@max(1, o.step)))) % @as(u64, @intCast(g)));
    var x = p.x + p.w - 1 - shift;
    while (x >= p.x) : (x -= g) {
        const fx: f32 = @floatFromInt(x);
        k.rect(fx, y0, fx + 1, y1, flat(col.grid));
    }

    k.fill(o.clear, pal.white);

    for (series) |s| plot(k, p, s, o.step);
}

/// The height in `p` of value `v`, from the bottom edge (0) to the top
/// edge (1).
pub fn valueY(p: Rect, v: f32) f32 {
    return @as(f32, @floatFromInt(p.y + p.h)) - v * @as(f32, @floatFromInt(p.h));
}

/// How many samples a graph at `r` shows of a history `len` long.
pub fn visible(r: Rect, o: Options, len: usize) usize {
    return shown(plotArea(r).w, o.step, len);
}

/// How many samples show in a plot `w` wide: the newest at its right
/// edge, then one each `step` pixels to the left, the last at or past
/// the left edge.
pub fn shown(w: i32, step: i32, len: usize) usize {
    const n: usize = @intCast(@divTrunc(@max(0, w) + step - 1, @max(1, step)) + 1);
    return @min(n, len);
}

fn plot(k: Canvas, p: Rect, s: Series, step_: i32) void {
    const h = s.history;
    const step = @max(1, step_);
    const n = shown(p.w, step, h.len);
    if (n == 0) return;
    const right: f32 = @floatFromInt(p.x + p.w);
    const fstep: f32 = @floatFromInt(step);
    const bottom: f32 = @floatFromInt(p.y + p.h);
    if (s.fill) |fill| {
        // A column for each logical pixel, its top where the curve
        // crosses the column's middle.
        const oldest_x = right - fstep * @as(f32, @floatFromInt(n - 1));
        var cx: i32 = @max(p.x, @as(i32, @intFromFloat(@floor(oldest_x))));
        while (cx < p.x + p.w) : (cx += 1) {
            const fx: f32 = @floatFromInt(cx);
            const age = (right - (fx + 0.5)) / fstep;
            const a: usize = @intFromFloat(@max(0, @floor(age)));
            if (a + 1 >= n and n > 1 and age > @as(f32, @floatFromInt(n - 1))) continue;
            const t = age - @as(f32, @floatFromInt(a));
            const v0 = s.at(a);
            const v1 = if (a + 1 < n) s.at(a + 1) else v0;
            const top = valueY(p, v0 + (v1 - v0) * t);
            if (top < bottom) k.rect(fx, top, fx + 1, bottom, .flat(fill));
        }
    }
    if (n == 1) {
        const yy = valueY(p, s.at(0));
        k.line(right - 1, yy, right, yy, 1.5, .round, s.line);
        return;
    }
    var i: usize = 0;
    while (i + 1 < n) : (i += 1) {
        const xa = right - fstep * @as(f32, @floatFromInt(i));
        k.line(xa, valueY(p, s.at(i)), xa - fstep, valueY(p, s.at(i + 1)), 1.5, .round, s.line);
    }
}

/// A meter in a well at `r`, as Task Manager's beside its graphs: lit
/// segments up to `value` (0 to 1) from the bottom, with `text`, such as
/// "12 %", centred below them in `f`.
pub fn meter(cv: Canvas, pal: *const Palette, r: Rect, value: f32, f: *Font, text: []const u8) void {
    if (r.w < 8 or r.h < 8) return;
    const col = Colors.of(pal);
    const corners: ui.look.Corners = .save(cv, r.x, r.y, r.w, r.h);
    defer corners.round(cv, pal.outline);
    cv.fill(r, pal.white);
    ui.look.well(cv, pal, r, false);
    const p = plotArea(r);
    const th: i32 = @intCast(f.height);
    const tw = ui.textWidth(f, text);
    cv.text(f, .{ .x = p.x + @divTrunc(p.w - tw, 2), .y = p.y + p.h - th - 2 }, pal.black, text);
    // Two columns of segments, 2 pixels high with a pixel between.
    const bars: Rect = .{ .x = p.x + 6, .y = p.y + 4, .w = p.w - 12, .h = p.h - th - 10 };
    if (bars.h < 3 or bars.w < 3) return;
    const segs = litSegments(bars.h, value);
    const half = @divTrunc(bars.w - 1, 2);
    var i: i32 = 0;
    while (i < segs.total) : (i += 1) {
        const sy = bars.y + bars.h - 2 - i * 3;
        const c = if (i < segs.lit) col.lit else col.unlit;
        cv.fill(.{ .x = bars.x, .y = sy, .w = half, .h = 2 }, c);
        cv.fill(.{ .x = bars.x + bars.w - half, .y = sy, .w = half, .h = 2 }, c);
    }
}

/// How many of a meter's segments fit in `h` pixels, and how many of
/// them `value` lights: any use shown as 1 % or more lights one, so the
/// meter never shows use its figure does not.
pub fn litSegments(h: i32, value: f32) struct { total: i32, lit: i32 } {
    const total = @divTrunc(h + 1, 3);
    const v = std.math.clamp(value, 0, 1);
    var lit: i32 = @intFromFloat(@round(v * @as(f32, @floatFromInt(total))));
    if (v > 0.005 and lit == 0) lit = 1;
    return .{ .total = total, .lit = lit };
}

const testing = std.testing;

test "a history gives its newest sample first, and drops the oldest when full" {
    var h: History = .{};
    for (0..History.capacity + 5) |i| h.push(@as(f32, @floatFromInt(i % 100)) / 100);
    try testing.expectEqual(History.capacity, h.len);
    // The newest was sample capacity + 4.
    const newest = (History.capacity + 4) % 100;
    try testing.expectApproxEqAbs(@as(f32, @floatFromInt(newest)) / 100, h.at(0), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, @floatFromInt(newest - 1)) / 100, h.at(1), 1e-6);
    // Rates are kept as they are; only negatives are held to 0.
    h.push(1.5);
    try testing.expectEqual(@as(f32, 1.5), h.latest());
    h.push(-2);
    try testing.expectEqual(@as(f32, 0), h.latest());
    try testing.expectEqual(@as(f32, 1.5), h.peak(2));
}

test "a plot shows as many samples as reach its left edge" {
    // 30 pixels at 3 apart: the newest at 30, the eleventh at 0.
    try testing.expectEqual(@as(usize, 11), shown(30, 3, 100));
    // 31 pixels: a twelfth just past the left edge, so the line reaches it.
    try testing.expectEqual(@as(usize, 12), shown(31, 3, 100));
    try testing.expectEqual(@as(usize, 4), shown(30, 3, 4));
}

test "a meter lights its segments in proportion, and one for any use" {
    try testing.expectEqual(@as(i32, 10), litSegments(29, 0).total);
    try testing.expectEqual(@as(i32, 0), litSegments(29, 0).lit);
    try testing.expectEqual(@as(i32, 1), litSegments(29, 0.01).lit);
    // Shown as 0 %, so nothing lit.
    try testing.expectEqual(@as(i32, 0), litSegments(29, 0.004).lit);
    try testing.expectEqual(@as(i32, 5), litSegments(29, 0.5).lit);
    try testing.expectEqual(@as(i32, 10), litSegments(29, 1).lit);
}

test "the graph fills under its curve to the right edge, and only under it" {
    const w = 40;
    const hgt = 24;
    var px: [w * hgt * 4]u8 = @splat(0);
    const cv: Canvas = .{ .width = w, .height = hgt, .pixels = &px };
    const pal = Palette.default;
    const col = Colors.of(&pal);
    // Old samples at 1, then the newest six at a quarter: the curve is
    // low at the right and full height at the left.
    var h: History = .{};
    for (0..20) |_| h.push(1);
    for (0..6) |_| h.push(0.25);
    const r: Rect = .{ .w = w, .h = hgt };
    graph(cv, &pal, r, &.{.{ .history = &h, .line = pal.focus, .fill = col.fill }}, .{ .step = 3, .grid = 100 });
    const p = plotArea(r);
    // 20 pixels tall: a quarter is 5 up, so the row 2 above the bottom is
    // filled and the row 9 above it is not, near the right.
    const right = p.x + p.w - 2;
    try testing.expectEqual(col.fill, cv.get(.{ .x = right, .y = p.y + p.h - 2 }));
    try testing.expectEqual(pal.white, cv.get(.{ .x = right, .y = p.y + p.h - 10 }));
    // The older samples, at the left, fill the plot's whole height.
    try testing.expectEqual(col.fill, cv.get(.{ .x = p.x + 4, .y = p.y + 4 }));
    try testing.expectEqual(col.fill, cv.get(.{ .x = p.x + 4, .y = p.y + p.h - 1 }));
    // The line crosses the newest sample's height at the right edge.
    const line_px = cv.get(.{ .x = right, .y = p.y + p.h - 5 });
    try testing.expect(line_px.b > line_px.r and line_px.r < 0x90);
    // The well's outline is untouched by the plot.
    try testing.expectEqual(pal.outline, cv.get(.{ .x = 0, .y = 10 }));
    try testing.expectEqual(pal.outline, cv.get(.{ .x = w - 1, .y = 10 }));
}
