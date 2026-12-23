//! Figures as Task Manager writes them.

const std = @import("std");

/// Shown for a figure that is not known; tables draw it in grey.
pub const none = @import("toolkit").ui.table.none;

/// `n` with a comma between each group of three digits: 48,578,592.
pub fn thousands(buf: []u8, n: u64) []const u8 {
    var digits: [32]u8 = undefined;
    const d = std.fmt.bufPrint(&digits, "{d}", .{n}) catch return "?";
    var o: usize = 0;
    for (d, 0..) |ch, i| {
        if (i > 0 and (d.len - i) % 3 == 0) {
            if (o >= buf.len) return "?";
            buf[o] = ',';
            o += 1;
        }
        if (o >= buf.len) return "?";
        buf[o] = ch;
        o += 1;
    }
    return buf[0..o];
}

/// Processor time as hours, minutes and seconds: 0:01:05, 123:45:00.
pub fn cpuTime(buf: []u8, seconds: u64) []const u8 {
    return std.fmt.bufPrint(buf, "{d}:{d:0>2}:{d:0>2}", .{ seconds / 3600, seconds / 60 % 60, seconds % 60 }) catch "?";
}

/// A share from 0 to 1 as two digits, as Task Manager's CPU column:
/// 00, 07, 42, 100.
pub fn percent2(buf: []u8, v: f32) []const u8 {
    return std.fmt.bufPrint(buf, "{d:0>2}", .{percent(v)}) catch "?";
}

/// A share from 0 to 1 as a whole percentage, rounded; any use above
/// nothing is at least 1.
pub fn percent(v: f32) u32 {
    const p: u32 = @intFromFloat(@round(std.math.clamp(v, 0, 1) * 100));
    return if (p == 0 and v > 0.005) 1 else p;
}

const units = [_][]const u8{ "B", "KB", "MB", "GB", "TB", "PB" };

/// Bytes in the largest unit of 1024 that keeps a figure of 1 or more:
/// 512 B, 1.5 KB, 2 MB, 932 GB: one decimal below 100, unless it is 0.
pub fn bytes(buf: []u8, v: f64) []const u8 {
    var x = @max(0, v);
    var u: usize = 0;
    while (x >= 1024 and u + 1 < units.len) : (u += 1) x /= 1024;
    // Rounding up to the next unit, as 1023.96 KB to 1024.0 KB, is not.
    if (u + 1 < units.len and @round(x * 10) / 10 >= 1024) {
        x /= 1024;
        u += 1;
    }
    if (u == 0 or x >= 100 or @round(x * 10) == @round(x) * 10) return std.fmt.bufPrint(buf, "{d:.0} {s}", .{ x, units[u] }) catch "?";
    return std.fmt.bufPrint(buf, "{d:.1} {s}", .{ x, units[u] }) catch "?";
}

/// A rate in bytes a second: 1.5 MB/s.
pub fn rate(buf: []u8, v: f64) []const u8 {
    var b: [32]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s}/s", .{bytes(&b, v)}) catch "?";
}

/// A link's speed from megabits a second: 100 Mbps, 2.5 Gbps.
pub fn linkSpeed(buf: []u8, mbps: ?u32) []const u8 {
    const m = mbps orelse return none;
    if (m >= 1000) {
        if (m % 1000 == 0) return std.fmt.bufPrint(buf, "{d} Gbps", .{m / 1000}) catch "?";
        return std.fmt.bufPrint(buf, "{d:.1} Gbps", .{@as(f64, @floatFromInt(m)) / 1000}) catch "?";
    }
    return std.fmt.bufPrint(buf, "{d} Mbps", .{m}) catch "?";
}

/// The top of a rate graph whose highest sample is `peak` bytes a
/// second: 1, 2 or 5 tens of a unit of 1024, so the scale reads as a
/// round figure, at least 1 KB/s.
pub fn rateScale(peak: f64) f64 {
    var unit: f64 = 1024;
    while (peak > unit * 1000 and unit < 1024 * 1024 * 1024 * 1024) unit *= 1024;
    for ([_]f64{ 1, 2, 5, 10, 20, 50, 100, 200, 500 }) |m| if (peak <= m * unit) return m * unit;
    return 1024 * unit;
}

/// Power: 7.7 W, one decimal below 100; "–" when it is not known.
pub fn watts(buf: []u8, w: ?f32) []const u8 {
    const v = w orelse return none;
    if (v >= 99.95) return std.fmt.bufPrint(buf, "{d:.0} W", .{v}) catch "?";
    return std.fmt.bufPrint(buf, "{d:.1} W", .{v}) catch "?";
}

/// The top of a power graph whose highest sample is `peak` watts: 1, 2
/// or 5 of a power of ten, at least 1 W.
pub fn wattScale(peak: f32) f32 {
    var unit: f32 = 1;
    while (unit < 1e6) : (unit *= 10) {
        for ([_]f32{ 1, 2, 5 }) |m| if (peak <= m * unit) return m * unit;
    }
    return unit;
}

/// Time left in hours and minutes: 10 h 14 min, 45 min; "–" when it is
/// not known.
pub fn timeLeft(buf: []u8, seconds: ?u32) []const u8 {
    const s = seconds orelse return none;
    const m = (s + 30) / 60;
    if (m < 60) return std.fmt.bufPrint(buf, "{d} min", .{m}) catch "?";
    return std.fmt.bufPrint(buf, "{d} h {d} min", .{ m / 60, m % 60 }) catch "?";
}

/// The top of a pressure graph whose highest sample is `peak`, a share
/// from 0 to 1: 1, 2, 5, 10, 20, 50 or 100 %.
pub fn shareScale(peak: f32) f32 {
    for ([_]f32{ 0.01, 0.02, 0.05, 0.1, 0.2, 0.5 }) |m| if (peak <= m) return m;
    return 1;
}

const testing = std.testing;

test "a pressure graph's scale is a round percentage above its peak" {
    try testing.expectEqual(@as(f32, 0.01), shareScale(0));
    try testing.expectEqual(@as(f32, 0.05), shareScale(0.021));
    try testing.expectEqual(@as(f32, 1), shareScale(0.7));
}

test "power reads in watts, its graph's scale is round, and time left in hours and minutes" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings(none, watts(&buf, null));
    try testing.expectEqualStrings("0.0 W", watts(&buf, 0.0001));
    try testing.expectEqualStrings("7.7 W", watts(&buf, 7.742));
    try testing.expectEqualStrings("120 W", watts(&buf, 120.4));
    try testing.expectEqual(@as(f32, 1), wattScale(0));
    try testing.expectEqual(@as(f32, 10), wattScale(7.7));
    try testing.expectEqual(@as(f32, 20), wattScale(10.5));
    try testing.expectEqual(@as(f32, 500), wattScale(240));
    try testing.expectEqualStrings(none, timeLeft(&buf, null));
    try testing.expectEqualStrings("45 min", timeLeft(&buf, 45 * 60));
    try testing.expectEqualStrings("10 h 14 min", timeLeft(&buf, 36840));
    // 59 minutes 40 seconds rounds up to the hour.
    try testing.expectEqualStrings("1 h 0 min", timeLeft(&buf, 3580));
}

test "bytes are shown in the largest unit that keeps a figure of one or more" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("0 B", bytes(&buf, 0));
    try testing.expectEqualStrings("1023 B", bytes(&buf, 1023));
    try testing.expectEqualStrings("1.5 KB", bytes(&buf, 1536));
    try testing.expectEqualStrings("1 MB", bytes(&buf, 1024 * 1024 - 20));
    try testing.expectEqualStrings("932 GB", bytes(&buf, 1000204886016));
    try testing.expectEqualStrings("99.5 MB", bytes(&buf, 99.5 * 1024 * 1024));
    try testing.expectEqualStrings("2 MB/s", rate(&buf, 2 * 1024 * 1024));
}

test "link speeds read in megabits or gigabits" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings(none, linkSpeed(&buf, null));
    try testing.expectEqualStrings("100 Mbps", linkSpeed(&buf, 100));
    try testing.expectEqualStrings("1 Gbps", linkSpeed(&buf, 1000));
    try testing.expectEqualStrings("2.5 Gbps", linkSpeed(&buf, 2500));
}

test "a rate graph's scale is a round figure above its peak" {
    try testing.expectEqual(@as(f64, 1024), rateScale(0));
    try testing.expectEqual(@as(f64, 5 * 1024), rateScale(3000));
    try testing.expectEqual(@as(f64, 500 * 1024), rateScale(300 * 1024));
    try testing.expectEqual(@as(f64, 1024 * 1024), rateScale(900 * 1024));
    try testing.expectEqual(@as(f64, 20 * 1024 * 1024), rateScale(12.5 * 1024 * 1024));
}

test "thousands are grouped by threes from the right" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("0", thousands(&buf, 0));
    try testing.expectEqualStrings("999", thousands(&buf, 999));
    try testing.expectEqualStrings("1,000", thousands(&buf, 1000));
    try testing.expectEqualStrings("48,578,592", thousands(&buf, 48578592));
    try testing.expectEqualStrings("?", thousands(buf[0..4], 12345));
}

test "processor time counts hours past a day" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("0:00:00", cpuTime(&buf, 0));
    try testing.expectEqualStrings("0:01:05", cpuTime(&buf, 65));
    try testing.expectEqualStrings("27:46:40", cpuTime(&buf, 100000));
}

test "percentages are two digits, and a little use shows" {
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("00", percent2(&buf, 0));
    try testing.expectEqualStrings("07", percent2(&buf, 0.07));
    try testing.expectEqualStrings("100", percent2(&buf, 1));
    try testing.expectEqual(@as(u32, 0), percent(0.004));
    try testing.expectEqual(@as(u32, 1), percent(0.006));
}
