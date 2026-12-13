//! Figures as Task Manager writes them.

const std = @import("std");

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

const testing = std.testing;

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
