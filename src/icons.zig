//! Icons for windows and processes, found as WayStep finds a window's
//! icon: the desktop entry for the program names an icon, looked for in
//! the hicolor theme (PNG, the sizes nearest a list row's first), then
//! in pixmaps (PNG and XPM). A window's entry is the one for its app_id;
//! a process's is the one whose command, desktop id or window class is
//! its name. A process with no entry, such as a daemon or a kernel
//! thread, has a small window drawn as WayStep draws its frames.
//!
//! The desktop entries are read once, on the first lookup, and each
//! icon is loaded once; later lookups are hash lookups.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const raster = toolkit.raster;

const gpa = std.heap.c_allocator;

pub const Icons = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),
    /// The directories holding applications/, icons/ and pixmaps/, the
    /// user's first.
    data_dirs: std.ArrayList([]const u8) = .empty,
    /// Icon names by what names a program, lower case: its desktop id
    /// and the id's last part, its window class and its command's file
    /// name. The first entry to claim a key keeps it.
    names: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Images by icon name, and by program (an app_id or a process
    /// name), null for none; the images are kept for the program's life.
    images: std.StringHashMapUnmanaged(?*raster.Image) = .empty,
    programs: std.StringHashMapUnmanaged(?*raster.Image) = .empty,
    generic: ?*raster.Image = null,
    loaded: bool = false,

    pub fn deinit(ic: *Icons) void {
        var it = ic.images.valueIterator();
        while (it.next()) |v| if (v.*) |img| img.release();
        if (ic.generic) |g| g.release();
        ic.arena.deinit();
    }

    /// The icon for a window with `app_id`, or null.
    pub fn forApp(ic: *Icons, app_id: []const u8) ?*raster.Image {
        if (app_id.len == 0) return null;
        return ic.program(app_id, true);
    }

    /// The icon for a process named `name`: its program's, else the
    /// generic one.
    pub fn forProcess(ic: *Icons, name: []const u8) *raster.Image {
        return ic.program(name, false) orelse ic.genericIcon();
    }

    fn program(ic: *Icons, key_in: []const u8, theme_name: bool) ?*raster.Image {
        if (ic.programs.get(key_in)) |v| return v;
        ic.load();
        const a = ic.arena.allocator();
        var lower: [128]u8 = undefined;
        const key = std.ascii.lowerString(lower[0..@min(key_in.len, lower.len)], key_in[0..@min(key_in.len, lower.len)]);
        var img: ?*raster.Image = null;
        if (ic.names.get(key)) |n| img = ic.image(n);
        // A window's app_id is often its icon's name too.
        if (img == null and theme_name) img = ic.image(key_in);
        ic.programs.put(gpa, a.dupe(u8, key_in) catch return img, img) catch {};
        return img;
    }

    /// Icon `name` from the themes, or the picture at `name` when it is a
    /// path; null when there is none.
    fn image(ic: *Icons, name: []const u8) ?*raster.Image {
        if (ic.images.get(name)) |v| return v;
        const img = findImage(ic.data_dirs.items, name);
        ic.images.put(gpa, ic.arena.allocator().dupe(u8, name) catch return img, img) catch {};
        return img;
    }

    fn load(ic: *Icons) void {
        if (ic.loaded) return;
        ic.loaded = true;
        const a = ic.arena.allocator();
        if (std.c.getenv("XDG_DATA_HOME")) |d| {
            if (d[0] == '/') ic.data_dirs.append(a, std.mem.span(d)) catch {};
        } else if (std.c.getenv("HOME")) |h| {
            ic.data_dirs.append(a, std.fmt.allocPrint(a, "{s}/.local/share", .{h}) catch "") catch {};
        }
        const dd = if (std.c.getenv("XDG_DATA_DIRS")) |d| std.mem.span(d) else "";
        var it = std.mem.tokenizeScalar(u8, if (dd.len > 0) dd else "/usr/local/share:/usr/share", ':');
        while (it.next()) |d| ic.data_dirs.append(a, d) catch {};
        for (ic.data_dirs.items) |d| ic.readEntries(d);
    }

    fn readEntries(ic: *Icons, data_dir: []const u8) void {
        const a = ic.arena.allocator();
        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        const dir_path = std.fmt.bufPrintSentinel(&pbuf, "{s}/applications", .{data_dir}, 0) catch return;
        const dir = c.opendir(dir_path.ptr) orelse return;
        defer _ = c.closedir(dir);
        var text_buf: [16 * 1024]u8 = undefined;
        while (c.readdir(dir)) |de| {
            const fname = std.mem.span(@as([*:0]const u8, @ptrCast(&de.*.d_name)));
            if (!std.mem.endsWith(u8, fname, ".desktop")) continue;
            var fbuf: [std.fs.max_path_bytes]u8 = undefined;
            const path = std.fmt.bufPrintSentinel(&fbuf, "{s}/{s}", .{ dir_path, fname }, 0) catch continue;
            const text = readFile(path, &text_buf) orelse continue;
            const e = parseEntry(text) orelse continue;
            const icon = a.dupe(u8, e.icon) catch continue;
            const id = fname[0 .. fname.len - ".desktop".len];
            ic.claim(id, icon);
            if (std.mem.lastIndexOfScalar(u8, id, '.')) |i| ic.claim(id[i + 1 ..], icon);
            if (e.wm_class) |w| ic.claim(w, icon);
            if (e.command) |cmd| ic.claim(cmd, icon);
        }
    }

    fn claim(ic: *Icons, key: []const u8, icon: []const u8) void {
        if (key.len == 0) return;
        const a = ic.arena.allocator();
        const k = std.ascii.allocLowerString(a, key) catch return;
        const gp = ic.names.getOrPut(a, k) catch return;
        if (!gp.found_existing) gp.value_ptr.* = icon;
    }

    fn genericIcon(ic: *Icons) *raster.Image {
        if (ic.generic) |g| return g;
        ic.generic = drawWindow() catch @panic("out of memory");
        return ic.generic.?;
    }
};

/// What a desktop entry says about its program's icon.
pub const Entry = struct {
    icon: []const u8,
    /// StartupWMClass.
    wm_class: ?[]const u8 = null,
    /// The file name of the program Exec runs, past `env` and its
    /// settings.
    command: ?[]const u8 = null,
};

/// The [Desktop Entry] group's icon and what names its program; null for
/// an entry without an icon, or one that is hidden.
pub fn parseEntry(text: []const u8) ?Entry {
    var icon: ?[]const u8 = null;
    var e: Entry = .{ .icon = "" };
    var in_entry = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len > 0 and line[0] == '[') {
            in_entry = std.mem.eql(u8, line, "[Desktop Entry]");
            continue;
        }
        if (!in_entry) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trimEnd(u8, line[0..eq], " \t");
        const v = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (std.mem.eql(u8, key, "Icon")) {
            if (v.len > 0) icon = v;
        } else if (std.mem.eql(u8, key, "StartupWMClass")) {
            if (v.len > 0) e.wm_class = v;
        } else if (std.mem.eql(u8, key, "Exec")) {
            e.command = execProgram(v);
        } else if (std.mem.eql(u8, key, "Hidden")) {
            if (std.mem.eql(u8, v, "true")) return null;
        }
    }
    e.icon = icon orelse return null;
    return e;
}

/// The file name of the program an Exec line runs: its first word that is
/// not `env` or a setting for it, unquoted, without its directory.
fn execProgram(exec: []const u8) ?[]const u8 {
    var words = std.mem.tokenizeAny(u8, exec, " \t");
    while (words.next()) |w0| {
        const w = std.mem.trim(u8, w0, "\"'");
        if (w.len == 0 or std.mem.eql(u8, w, "env") or std.mem.indexOfScalar(u8, w, '=') != null) continue;
        if (w[0] == '-') continue;
        const base = w[if (std.mem.lastIndexOfScalar(u8, w, '/')) |i| i + 1 else 0..];
        return if (base.len > 0) base else null;
    }
    return null;
}

/// The sizes looked for in the hicolor theme: those that scale down to
/// a row's 16 pixels, or 32 on a doubled output, cleanly first.
const theme_sizes = [_]u32{ 32, 48, 64, 24, 22, 16, 96, 128, 256, 512 };

fn findImage(data_dirs: []const []const u8, name: []const u8) ?*raster.Image {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (name.len == 0) return null;
    if (name[0] == '/') {
        const path = std.fmt.bufPrintSentinel(&buf, "{s}", .{name}, 0) catch return null;
        return loadFile(path);
    }
    if (std.mem.indexOfScalar(u8, name, '/') != null) return null;
    for (theme_sizes) |size| for (data_dirs) |dir| {
        const path = std.fmt.bufPrintSentinel(&buf, "{s}/icons/hicolor/{d}x{d}/apps/{s}.png", .{ dir, size, size, name }, 0) catch continue;
        if (loadFile(path)) |img| return img;
    };
    for (data_dirs) |dir| for ([_][]const u8{ "png", "xpm" }) |ext| {
        const path = std.fmt.bufPrintSentinel(&buf, "{s}/pixmaps/{s}.{s}", .{ dir, name, ext }, 0) catch continue;
        if (loadFile(path)) |img| return img;
    };
    return null;
}

fn loadFile(path: [:0]const u8) ?*raster.Image {
    if (c.access(path.ptr, c.R_OK) != 0) return null;
    return raster.loadImage(gpa, path, .{}) catch null;
}

fn readFile(path: [:0]const u8, buf: []u8) ?[]const u8 {
    const fd = c.open(path.ptr, c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    var n: usize = 0;
    while (n < buf.len) {
        const r = c.read(fd, buf[n..].ptr, buf.len - n);
        if (r <= 0) break;
        n += @intCast(r);
    }
    return buf[0..n];
}

/// `src` scaled to w x h. raster's scaler drops the alpha channel, so
/// images with one are scaled here: averaged over the source pixels each
/// covers when shrinking, interpolated when growing, with premultiplied
/// alpha so transparent pixels' colours do not bleed into the edges.
pub fn scale(src: *raster.Image, w: u32, h: u32) ?*raster.Image {
    if (src.channels() != 4) return raster.smoothScaleImage(src, w, h, .mitchell) catch null;
    const out = raster.Image.create(gpa, w, h, true) catch return null;
    const sw = src.width;
    const sh = src.height;
    const sp = src.pixels();
    const dp = out.pixels();
    for (0..h) |y| for (0..w) |x| {
        var acc = [4]f32{ 0, 0, 0, 0 };
        var weight: f32 = 0;
        if (w <= sw and h <= sh) {
            const x0 = x * sw / w;
            const x1 = @max(x0 + 1, (x + 1) * sw / w);
            const y0 = y * sh / h;
            const y1 = @max(y0 + 1, (y + 1) * sh / h);
            for (y0..y1) |sy| for (x0..x1) |sx| {
                addPixel(&acc, sp, (sy * sw + sx) * 4, 1);
                weight += 1;
            };
        } else {
            // Bilinear, on pixel centres.
            const fx = std.math.clamp((@as(f32, @floatFromInt(x)) + 0.5) * @as(f32, @floatFromInt(sw)) / @as(f32, @floatFromInt(w)) - 0.5, 0, @as(f32, @floatFromInt(sw - 1)));
            const fy = std.math.clamp((@as(f32, @floatFromInt(y)) + 0.5) * @as(f32, @floatFromInt(sh)) / @as(f32, @floatFromInt(h)) - 0.5, 0, @as(f32, @floatFromInt(sh - 1)));
            const ix: usize = @intFromFloat(fx);
            const iy: usize = @intFromFloat(fy);
            const tx = fx - @as(f32, @floatFromInt(ix));
            const ty = fy - @as(f32, @floatFromInt(iy));
            const ix1 = @min(ix + 1, sw - 1);
            const iy1 = @min(iy + 1, sh - 1);
            addPixel(&acc, sp, (iy * sw + ix) * 4, (1 - tx) * (1 - ty));
            addPixel(&acc, sp, (iy * sw + ix1) * 4, tx * (1 - ty));
            addPixel(&acc, sp, (iy1 * sw + ix) * 4, (1 - tx) * ty);
            addPixel(&acc, sp, (iy1 * sw + ix1) * 4, tx * ty);
            weight = 1;
        }
        const d = (y * w + x) * 4;
        const a = acc[3] / weight;
        // acc[k] sums colour times alpha in 0 to 1; acc[3] alpha in 0 to 255.
        for (0..3) |k| dp[d + k] = if (acc[3] > 0) @intFromFloat(@round(std.math.clamp(acc[k] * 255 / acc[3] * 255, 0, 255))) else 0;
        dp[d + 3] = @intFromFloat(@round(std.math.clamp(a, 0, 255)));
    };
    return out;
}

/// Adds a pixel to `acc` with its colour premultiplied by its alpha (0
/// to 1) and its alpha in 0 to 255.
fn addPixel(acc: *[4]f32, px: []const u8, o: usize, k: f32) void {
    const a = @as(f32, @floatFromInt(px[o + 3])) / 255;
    for (0..3) |i| acc[i] += @as(f32, @floatFromInt(px[o + i])) / 255 * a * k;
    acc[3] += @as(f32, @floatFromInt(px[o + 3])) * k;
}

/// A program without an icon of its own: a small window, 32 pixels, as
/// WayStep draws one: a black title bar over a grey face, raised.
fn drawWindow() !*raster.Image {
    const n = 32;
    const img = try raster.Image.create(gpa, n, n, true);
    const px = img.pixels();
    @memset(px, 0);
    const Rgb = [3]u8;
    const put = struct {
        fn f(p: []u8, x: u32, y: u32, col: Rgb) void {
            const i = (y * n + x) * 4;
            p[i] = col[0];
            p[i + 1] = col[1];
            p[i + 2] = col[2];
            p[i + 3] = 255;
        }
    }.f;
    const black: Rgb = .{ 0, 0, 0 };
    const face: Rgb = .{ 0xae, 0xaa, 0xae };
    const light: Rgb = .{ 0xff, 0xff, 0xff };
    const shade: Rgb = .{ 0x55, 0x55, 0x55 };
    const title: Rgb = .{ 0x00, 0x00, 0x00 };
    const text: Rgb = .{ 0xff, 0xff, 0xff };
    // The window, 2 in from each side, its outline black.
    const x0 = 2;
    const x1 = n - 3;
    const y0 = 3;
    const y1 = n - 4;
    var y: u32 = y0;
    while (y <= y1) : (y += 1) {
        var x: u32 = x0;
        while (x <= x1) : (x += 1) {
            const edge = x == x0 or x == x1 or y == y0 or y == y1;
            const in_title = y > y0 and y < y0 + 8;
            const col = if (edge) black else if (in_title) title else if (y == y0 + 8) black else if (x == x0 + 1 or y == y0 + 9) light else if (x == x1 - 1 or y == y1 - 1) shade else face;
            put(px, x, y, col);
        }
    }
    // A title's worth of light marks, and the close box's square.
    var x: u32 = x0 + 4;
    while (x < x1 - 8) : (x += 1) put(px, x, y0 + 4, text);
    var i: u32 = 0;
    while (i < 4) : (i += 1) {
        put(px, x1 - 6 + i, y0 + 2, text);
        put(px, x1 - 6 + i, y0 + 5, text);
        put(px, x1 - 6, y0 + 2 + i, text);
        put(px, x1 - 3, y0 + 2 + i, text);
    }
    return img;
}

test "scaling an icon keeps its transparency, and transparent pixels add no colour" {
    // One opaque red pixel among three transparent black ones.
    const src = try raster.Image.create(gpa, 2, 2, true);
    defer src.release();
    const px = src.pixels();
    @memset(px, 0);
    px[0..4].* = .{ 255, 0, 0, 255 };
    const out = scale(src, 1, 1).?;
    defer out.release();
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 64 }, out.pixels()[0..4]);
    // Growing keeps the alpha channel too.
    const big = scale(src, 4, 4).?;
    defer big.release();
    try std.testing.expectEqual(@as(usize, 4), big.channels());
    try std.testing.expectEqual(@as(u8, 0), big.pixels()[(3 * 4 + 3) * 4 + 3]);
}

test "a desktop entry names its icon, window class and program" {
    const e = parseEntry(
        \\[Desktop Entry]
        \\Name=Files
        \\Exec=env GTK_THEME=Adwaita "/usr/bin/nautilus" --new-window %U
        \\Icon=org.gnome.Nautilus
        \\StartupWMClass=Org.gnome.Nautilus
        \\
        \\[Desktop Action new-window]
        \\Exec=other
        \\Icon=wrong
    ).?;
    try std.testing.expectEqualStrings("org.gnome.Nautilus", e.icon);
    try std.testing.expectEqualStrings("nautilus", e.command.?);
    try std.testing.expectEqualStrings("Org.gnome.Nautilus", e.wm_class.?);
    try std.testing.expect(parseEntry("[Desktop Entry]\nExec=a\n") == null);
    try std.testing.expect(parseEntry("[Desktop Entry]\nIcon=a\nHidden=true\n") == null);
}
