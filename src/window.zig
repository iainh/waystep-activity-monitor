//! The activity monitor's one window: a Wayland connection, a resizable
//! xdg toplevel with WayStep's own frame (xdg-decoration, server side),
//! shared-memory buffers, and the pointer and keyboard. It also binds
//! wlr-foreign-toplevel-management, for the list of applications. The contents are painted in
//! logical pixels and shown at the output's scale the way WayStep shows
//! its own panels: each logical pixel becomes the device pixels it
//! covers, then text, lines and images are drawn again at device pixels.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;

const gpa = std.heap.c_allocator;

/// What the window tells the application.
pub const Handler = struct {
    ctx: *anyopaque,
    /// Paint the whole window into `paint`, `width` x `height` logical
    /// pixels. Returns null, or the rectangle of a dialog painted after
    /// flushing the rest of the window, which alone still needs a flush.
    paint: *const fn (ctx: *anyopaque, paint: *ui.Paint) ?ui.Rect,
    input: *const fn (ctx: *anyopaque, ev: Input) void,
    /// Paint what lies over everything, such as an open pop-up menu, and
    /// return its rectangle (x, y, w, h), or null when there is nothing.
    /// On a scaled output its text and images are drawn after the window's,
    /// so the window's text cannot show through it.
    overlay: *const fn (ctx: *anyopaque, paint: *ui.Paint) ?ui.Rect,
};

pub const Mods = ui.Mods;

pub const Input = union(enum) {
    motion: struct { x: i32, y: i32 },
    leave,
    press: struct { x: i32, y: i32, button: u32, time: u32 },
    release: struct { x: i32, y: i32, button: u32 },
    /// Wheel notches, positive downwards.
    scroll: struct { x: i32, y: i32, steps: i32 },
    key: struct { sym: u32, mods: Mods, utf8: []const u8 },
};

/// Images scaled for the window's pictures, kept from frame to frame.
/// Main thread only.
var image_cache: ui.Paint.ImageCache = .{ .gpa = gpa };

pub const Window = struct {
    display: *c.struct_wl_display,
    registry: *c.struct_wl_registry,
    compositor: ?*c.struct_wl_compositor = null,
    shm: ?*c.struct_wl_shm = null,
    seat: ?*c.struct_wl_seat = null,
    wm_base: ?*c.struct_xdg_wm_base = null,
    deco_manager: ?*c.struct_zxdg_decoration_manager_v1 = null,
    viewporter: ?*c.struct_wp_viewporter = null,
    fractional_manager: ?*c.struct_wp_fractional_scale_manager_v1 = null,
    cursor_shape_manager: ?*c.struct_wp_cursor_shape_manager_v1 = null,
    /// The other programs' windows, for the Applications tab; bound by
    /// whoever lists them.
    toplevel_manager_name: u32 = 0,
    toplevel_manager_version: u32 = 0,

    surface: ?*c.struct_wl_surface = null,
    xdg_surface: ?*c.struct_xdg_surface = null,
    toplevel: ?*c.struct_xdg_toplevel = null,
    decoration: ?*c.struct_zxdg_toplevel_decoration_v1 = null,
    viewport: ?*c.struct_wp_viewport = null,
    fractional: ?*c.struct_wp_fractional_scale_v1 = null,

    pointer: ?*c.struct_wl_pointer = null,
    keyboard: ?*c.struct_wl_keyboard = null,
    cursor_device: ?*c.struct_wp_cursor_shape_device_v1 = null,
    xkb: ?*c.struct_xkb_context = null,
    keymap: ?*c.struct_xkb_keymap = null,
    xkb_state: ?*c.struct_xkb_state = null,
    mods: Mods = .{},
    /// The pointer's shape, set with the serial of its last enter.
    cursor: ui.Context.Cursor = .default,
    enter_serial: u32 = 0,
    pointer_x: i32 = 0,
    pointer_y: i32 = 0,
    scroll_acc: f64 = 0,

    /// Key repeat: the timer, the key held and the rate.
    repeat_fd: i32 = -1,
    repeat_key: u32 = 0,
    repeat_rate: i32 = 25,
    repeat_delay: i32 = 600,

    /// The window's size in logical pixels.
    width: i32,
    height: i32,
    /// The smallest size it may be resized to.
    min_width: i32,
    min_height: i32,
    /// A size the compositor asked for, taken when it configures the
    /// surface.
    pending: ?[2]i32 = null,
    /// The largest size that fits on the compositor's screen, from
    /// configure_bounds: a window larger is cut to it when its smallest
    /// size is set, though never below that.
    bounds: ?[2]i32 = null,
    /// The preferred scale: from fractional-scale (in 120ths), else the
    /// integer preferred buffer scale.
    scale120: u32 = 120,
    configured: bool = false,
    closed: bool = false,
    dirty: bool = true,
    frame_pending: bool = false,

    handler: Handler,
    buffers: [2]Buffer = .{ .{}, .{} },

    const Buffer = struct {
        wl: ?*c.struct_wl_buffer = null,
        data: []u8 = &.{},
        width: i32 = 0,
        height: i32 = 0,
        busy: bool = false,
    };

    pub fn connect(handler: Handler, title: [:0]const u8, app_id: [:0]const u8, width: i32, height: i32) !*Window {
        const display = c.wl_display_connect(null) orelse return error.NoWaylandDisplay;
        const w = try gpa.create(Window);
        w.* = .{
            .display = display,
            .registry = c.wl_display_get_registry(display) orelse return error.NoRegistry,
            .handler = handler,
            .width = width,
            .height = height,
            .min_width = width,
            .min_height = height,
        };
        _ = c.wl_registry_add_listener(w.registry, &registry_listener, w);
        _ = c.wl_display_roundtrip(display);
        if (w.compositor == null or w.shm == null or w.wm_base == null) return error.MissingGlobals;
        w.xkb = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS);
        w.repeat_fd = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_CLOEXEC | c.TFD_NONBLOCK);

        const surface = c.wl_compositor_create_surface(w.compositor.?) orelse return error.NoSurface;
        w.surface = surface;
        _ = c.wl_surface_add_listener(surface, &surface_listener, w);
        w.xdg_surface = c.xdg_wm_base_get_xdg_surface(w.wm_base.?, surface);
        _ = c.xdg_surface_add_listener(w.xdg_surface.?, &xdg_surface_listener, w);
        w.toplevel = c.xdg_surface_get_toplevel(w.xdg_surface.?);
        _ = c.xdg_toplevel_add_listener(w.toplevel.?, &toplevel_listener, w);
        c.xdg_toplevel_set_title(w.toplevel.?, title.ptr);
        c.xdg_toplevel_set_app_id(w.toplevel.?, app_id.ptr);
        w.setSize();
        if (w.deco_manager) |m| {
            w.decoration = c.zxdg_decoration_manager_v1_get_toplevel_decoration(m, w.toplevel.?);
            c.zxdg_toplevel_decoration_v1_set_mode(w.decoration.?, c.ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
        }
        if (w.viewporter) |v| w.viewport = c.wp_viewporter_get_viewport(v, surface);
        if (w.fractional_manager) |m| if (w.viewport != null) {
            w.fractional = c.wp_fractional_scale_manager_v1_get_fractional_scale(m, surface);
            _ = c.wp_fractional_scale_v1_add_listener(w.fractional.?, &fractional_listener, w);
        };
        c.wl_surface_commit(surface);
        _ = c.wl_display_roundtrip(display);
        return w;
    }

    /// The output's scale.
    pub fn scale(w: *const Window) f32 {
        // Without a viewport only whole scales can be shown.
        if (w.viewport == null) return @floatFromInt(@max(1, (w.scale120 + 119) / 120));
        return @as(f32, @floatFromInt(w.scale120)) / 120;
    }

    /// Sets the smallest size the window may be, as its contents need
    /// for the font: grows it to that size if it is smaller, and cuts
    /// one larger than the screen to fit, if that size allows.
    pub fn setMinSize(w: *Window, width: i32, height: i32) void {
        w.min_width = width;
        w.min_height = height;
        w.setSize();
        var fit: [2]i32 = .{ w.width, w.height };
        if (w.bounds) |b| fit = .{ @min(fit[0], b[0]), @min(fit[1], b[1]) };
        fit = .{ @max(fit[0], width), @max(fit[1], height) };
        if (fit[0] != w.width or fit[1] != w.height) {
            w.width = fit[0];
            w.height = fit[1];
            w.dirty = true;
        }
    }

    fn setSize(w: *Window) void {
        c.xdg_toplevel_set_min_size(w.toplevel.?, w.min_width, w.min_height);
    }

    /// A file descriptor polled with the window's, such as a timerfd or an
    /// eventfd: when it is readable, its 8-byte count is read and
    /// `ready` runs with the handler's context. A `raw` one, such as a
    /// socket, is left for `ready` to read; a negative one is not polled.
    pub const Watch = struct { fd: i32, ready: *const fn (ctx: *anyopaque) void, raw: bool = false };

    /// Runs until the window is closed, polling `watches` too.
    pub fn run(w: *Window, comptime n_watches: usize, watches: [n_watches]Watch) void {
        while (!w.closed) {
            if (w.dirty and w.configured and !w.frame_pending) w.present();
            while (c.wl_display_prepare_read(w.display) != 0) _ = c.wl_display_dispatch_pending(w.display);
            _ = c.wl_display_flush(w.display);
            var fds: [2 + n_watches]c.struct_pollfd = undefined;
            fds[0] = .{ .fd = c.wl_display_get_fd(w.display), .events = c.POLLIN, .revents = 0 };
            fds[1] = .{ .fd = w.repeat_fd, .events = c.POLLIN, .revents = 0 };
            for (watches, 2..) |wa, i| fds[i] = .{ .fd = wa.fd, .events = c.POLLIN, .revents = 0 };
            const n = c.poll(&fds, fds.len, -1);
            if (n < 0) {
                c.wl_display_cancel_read(w.display);
                if (std.c._errno().* == @backingInt(std.c.E.INTR)) continue;
                return;
            }
            if (fds[0].revents & c.POLLIN != 0) {
                if (c.wl_display_read_events(w.display) != 0) return;
            } else c.wl_display_cancel_read(w.display);
            if (fds[0].revents & (c.POLLERR | c.POLLHUP) != 0) return;
            if (c.wl_display_dispatch_pending(w.display) < 0) return;
            if (fds[1].revents & c.POLLIN != 0) w.repeatFired();
            for (watches, 2..) |wa, i| if (fds[i].revents & c.POLLIN != 0) {
                var count: u64 = 0;
                if (!wa.raw) _ = c.read(wa.fd, &count, 8);
                wa.ready(w.handler.ctx);
            };
        }
    }

    /// Shows `shape` while the pointer is over the window.
    pub fn setCursor(w: *Window, shape: ui.Context.Cursor) void {
        if (shape == w.cursor) return;
        w.cursor = shape;
        const d = w.cursor_device orelse return;
        c.wp_cursor_shape_device_v1_set_shape(d, w.enter_serial, switch (shape) {
            .default => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT,
            .col_resize => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_COL_RESIZE,
        });
    }

    pub fn redraw(w: *Window) void {
        w.dirty = true;
    }

    fn present(w: *Window) void {
        w.dirty = false;
        defer image_cache.sweep();
        var p = ui.Paint.init(gpa, @intCast(w.width), @intCast(w.height), w.scale(), &image_cache) catch return;
        defer p.deinit();
        // The overlay is drawn over the window's pictures and text.
        p.flush(w.handler.paint(w.handler.ctx, &p));
        if (w.handler.overlay(w.handler.ctx, &p)) |r| p.flush(r);
        const dw: i32 = @intCast(p.deviceWidth());
        const dh: i32 = @intCast(p.deviceHeight());
        const buf = w.buffer(dw, dh) orelse return;
        p.output(buf.data);
        const surface = w.surface.?;
        c.wl_surface_attach(surface, buf.wl, 0, 0);
        if (w.viewport) |v| {
            c.wp_viewport_set_destination(v, w.width, w.height);
        } else {
            c.wl_surface_set_buffer_scale(surface, @intFromFloat(w.scale()));
        }
        c.wl_surface_damage_buffer(surface, 0, 0, dw, dh);
        const cb = c.wl_surface_frame(surface);
        _ = c.wl_callback_add_listener(cb, &frame_listener, w);
        w.frame_pending = true;
        buf.busy = true;
        c.wl_surface_commit(surface);
    }

    /// A free buffer of the size, made when needed.
    fn buffer(w: *Window, width: i32, height: i32) ?*Buffer {
        for (&w.buffers) |*b| {
            if (b.busy) continue;
            if (b.wl != null and (b.width != width or b.height != height)) {
                c.wl_buffer_destroy(b.wl);
                _ = c.munmap(b.data.ptr, b.data.len);
                b.* = .{};
            }
            if (b.wl == null) {
                const size: usize = @as(usize, @intCast(width)) * @as(usize, @intCast(height)) * 4;
                const fd = c.memfd_create("waystep-activity-monitor", c.MFD_CLOEXEC);
                if (fd < 0) return null;
                defer _ = c.close(fd);
                if (c.ftruncate(fd, @intCast(size)) != 0) return null;
                const p = c.mmap(null, size, c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fd, 0);
                if (p == c.MAP_FAILED) return null;
                const pool = c.wl_shm_create_pool(w.shm.?, fd, @intCast(size));
                defer c.wl_shm_pool_destroy(pool);
                b.wl = c.wl_shm_pool_create_buffer(pool, 0, width, height, width * 4, c.WL_SHM_FORMAT_XRGB8888);
                _ = c.wl_buffer_add_listener(b.wl, &buffer_listener, b);
                b.data = @as([*]u8, @ptrCast(p))[0..size];
                b.width = width;
                b.height = height;
            }
            return b;
        }
        return null;
    }

    // ---- input ----

    fn send(w: *Window, ev: Input) void {
        w.handler.input(w.handler.ctx, ev);
    }

    fn keyEvent(w: *Window, key: u32) void {
        const st = w.xkb_state orelse return;
        const code = key + 8;
        const sym = c.xkb_state_key_get_one_sym(st, code);
        var utf8: [16]u8 = undefined;
        const n = c.xkb_state_key_get_utf8(st, code, &utf8, utf8.len);
        const len: usize = if (n > 0 and n < utf8.len) @intCast(n) else 0;
        w.send(.{ .key = .{ .sym = sym, .mods = w.mods, .utf8 = utf8[0..len] } });
    }

    fn repeatFired(w: *Window) void {
        var expirations: u64 = 0;
        if (c.read(w.repeat_fd, &expirations, 8) != 8) return;
        if (w.repeat_key == 0) return;
        w.keyEvent(w.repeat_key);
    }

    fn setRepeat(w: *Window, key: u32) void {
        w.repeat_key = key;
        var spec = std.mem.zeroes(c.struct_itimerspec);
        if (key != 0 and w.repeat_rate > 0) {
            spec.it_value.tv_sec = @divTrunc(w.repeat_delay, 1000);
            spec.it_value.tv_nsec = @as(c_long, @rem(w.repeat_delay, 1000)) * 1_000_000;
            const interval_ns: i64 = @divTrunc(1_000_000_000, w.repeat_rate);
            spec.it_interval.tv_sec = @intCast(@divTrunc(interval_ns, 1_000_000_000));
            spec.it_interval.tv_nsec = @intCast(@rem(interval_ns, 1_000_000_000));
        }
        _ = c.timerfd_settime(w.repeat_fd, 0, &spec, null);
    }

    // ---- listeners ----

    const registry_listener: c.struct_wl_registry_listener = .{ .global = onGlobal, .global_remove = onGlobalRemove };

    fn bind(reg: ?*c.struct_wl_registry, name: u32, iface: *const c.struct_wl_interface, version: u32) ?*anyopaque {
        return c.wl_registry_bind(reg, name, iface, version);
    }

    fn onGlobal(data: ?*anyopaque, reg: ?*c.struct_wl_registry, name: u32, iface_c: [*c]const u8, version: u32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        const iface = std.mem.span(iface_c);
        const eql = std.mem.eql;
        if (eql(u8, iface, "wl_compositor")) {
            w.compositor = @ptrCast(bind(reg, name, &c.wl_compositor_interface, @min(version, 6)));
        } else if (eql(u8, iface, "wl_shm")) {
            w.shm = @ptrCast(bind(reg, name, &c.wl_shm_interface, 1));
        } else if (eql(u8, iface, "wl_seat") and w.seat == null) {
            w.seat = @ptrCast(bind(reg, name, &c.wl_seat_interface, @min(version, 5)));
            _ = c.wl_seat_add_listener(w.seat.?, &seat_listener, w);
        } else if (eql(u8, iface, "xdg_wm_base")) {
            w.wm_base = @ptrCast(bind(reg, name, &c.xdg_wm_base_interface, @min(version, 4)));
            _ = c.xdg_wm_base_add_listener(w.wm_base.?, &wm_base_listener, w);
        } else if (eql(u8, iface, "zxdg_decoration_manager_v1")) {
            w.deco_manager = @ptrCast(bind(reg, name, &c.zxdg_decoration_manager_v1_interface, 1));
        } else if (eql(u8, iface, "wp_viewporter")) {
            w.viewporter = @ptrCast(bind(reg, name, &c.wp_viewporter_interface, 1));
        } else if (eql(u8, iface, "wp_fractional_scale_manager_v1")) {
            w.fractional_manager = @ptrCast(bind(reg, name, &c.wp_fractional_scale_manager_v1_interface, 1));
        } else if (eql(u8, iface, "wp_cursor_shape_manager_v1")) {
            w.cursor_shape_manager = @ptrCast(bind(reg, name, &c.wp_cursor_shape_manager_v1_interface, 1));
        } else if (eql(u8, iface, "zwlr_foreign_toplevel_manager_v1")) {
            w.toplevel_manager_name = name;
            w.toplevel_manager_version = version;
        }
    }

    fn onGlobalRemove(_: ?*anyopaque, _: ?*c.struct_wl_registry, _: u32) callconv(.c) void {}

    const wm_base_listener: c.struct_xdg_wm_base_listener = .{ .ping = onPing };

    fn onPing(_: ?*anyopaque, base: ?*c.struct_xdg_wm_base, serial: u32) callconv(.c) void {
        c.xdg_wm_base_pong(base, serial);
    }

    const xdg_surface_listener: c.struct_xdg_surface_listener = .{ .configure = onSurfaceConfigure };

    fn onSurfaceConfigure(data: ?*anyopaque, xs: ?*c.struct_xdg_surface, serial: u32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        c.xdg_surface_ack_configure(xs, serial);
        if (w.pending) |sz| {
            w.pending = null;
            if (sz[0] != w.width or sz[1] != w.height) {
                w.width = sz[0];
                w.height = sz[1];
            }
        }
        // `run` paints: the first configure comes while connecting,
        // before the application is ready to paint.
        w.configured = true;
        w.dirty = true;
    }

    const toplevel_listener: c.struct_xdg_toplevel_listener = .{
        .configure = onToplevelConfigure,
        .close = onClose,
        .configure_bounds = onConfigureBounds,
        .wm_capabilities = null,
    };

    fn onConfigureBounds(data: ?*anyopaque, _: ?*c.struct_xdg_toplevel, width: i32, height: i32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        w.bounds = if (width > 0 and height > 0) .{ width, height } else null;
    }

    /// The compositor's size for the window, taken with the surface's
    /// configure; zero leaves the size to the window.
    fn onToplevelConfigure(data: ?*anyopaque, _: ?*c.struct_xdg_toplevel, width: i32, height: i32, _: ?*c.struct_wl_array) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        if (width > 0 and height > 0) w.pending = .{ @max(width, w.min_width), @max(height, w.min_height) };
    }

    fn onClose(data: ?*anyopaque, _: ?*c.struct_xdg_toplevel) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        w.closed = true;
    }

    const surface_listener: c.struct_wl_surface_listener = .{
        .enter = onEnter,
        .leave = onLeave,
        .preferred_buffer_scale = onPreferredScale,
        .preferred_buffer_transform = null,
    };

    fn onEnter(_: ?*anyopaque, _: ?*c.struct_wl_surface, _: ?*c.struct_wl_output) callconv(.c) void {}
    fn onLeave(_: ?*anyopaque, _: ?*c.struct_wl_surface, _: ?*c.struct_wl_output) callconv(.c) void {}

    fn onPreferredScale(data: ?*anyopaque, _: ?*c.struct_wl_surface, factor: i32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        if (w.fractional != null) return;
        w.scale120 = @intCast(@max(1, factor) * 120);
        w.dirty = true;
    }

    const fractional_listener: c.struct_wp_fractional_scale_v1_listener = .{ .preferred_scale = onFractionalScale };

    fn onFractionalScale(data: ?*anyopaque, _: ?*c.struct_wp_fractional_scale_v1, s: u32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        if (s == w.scale120) return;
        w.scale120 = s;
        w.dirty = true;
    }

    const frame_listener: c.struct_wl_callback_listener = .{ .done = onFrameDone };

    fn onFrameDone(data: ?*anyopaque, cb: ?*c.struct_wl_callback, _: u32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        c.wl_callback_destroy(cb);
        w.frame_pending = false;
    }

    const buffer_listener: c.struct_wl_buffer_listener = .{ .release = onBufferRelease };

    fn onBufferRelease(data: ?*anyopaque, _: ?*c.struct_wl_buffer) callconv(.c) void {
        const b: *Buffer = @ptrCast(@alignCast(data));
        b.busy = false;
    }

    const seat_listener: c.struct_wl_seat_listener = .{ .capabilities = onCapabilities, .name = onSeatName };

    fn onSeatName(_: ?*anyopaque, _: ?*c.struct_wl_seat, _: [*c]const u8) callconv(.c) void {}

    fn onCapabilities(data: ?*anyopaque, seat: ?*c.struct_wl_seat, caps: u32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        if (caps & c.WL_SEAT_CAPABILITY_POINTER != 0 and w.pointer == null) {
            w.pointer = c.wl_seat_get_pointer(seat);
            _ = c.wl_pointer_add_listener(w.pointer.?, &pointer_listener, w);
            if (w.cursor_shape_manager) |m| w.cursor_device = c.wp_cursor_shape_manager_v1_get_pointer(m, w.pointer.?);
        }
        if (caps & c.WL_SEAT_CAPABILITY_KEYBOARD != 0 and w.keyboard == null) {
            w.keyboard = c.wl_seat_get_keyboard(seat);
            _ = c.wl_keyboard_add_listener(w.keyboard.?, &keyboard_listener, w);
        }
    }

    const pointer_listener: c.struct_wl_pointer_listener = .{
        .enter = onPointerEnter,
        .leave = onPointerLeave,
        .motion = onPointerMotion,
        .button = onPointerButton,
        .axis = onPointerAxis,
        .frame = onPointerFrame,
        .axis_source = onAxisSource,
        .axis_stop = onAxisStop,
        .axis_discrete = onAxisDiscrete,
        .axis_value120 = null,
        .axis_relative_direction = null,
    };

    /// A surface coordinate in logical pixels.
    fn fixed(w: *const Window, v: c.wl_fixed_t) i32 {
        _ = w;
        return @intFromFloat(@floor(c.wl_fixed_to_double(v)));
    }

    fn onPointerEnter(data: ?*anyopaque, _: ?*c.struct_wl_pointer, serial: u32, _: ?*c.struct_wl_surface, x: c.wl_fixed_t, y: c.wl_fixed_t) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        w.enter_serial = serial;
        w.cursor = .default;
        if (w.cursor_device) |d| c.wp_cursor_shape_device_v1_set_shape(d, serial, c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT);
        w.pointer_x = w.fixed(x);
        w.pointer_y = w.fixed(y);
        w.send(.{ .motion = .{ .x = w.pointer_x, .y = w.pointer_y } });
    }

    fn onPointerLeave(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: ?*c.struct_wl_surface) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        w.send(.leave);
    }

    fn onPointerMotion(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, x: c.wl_fixed_t, y: c.wl_fixed_t) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        w.pointer_x = w.fixed(x);
        w.pointer_y = w.fixed(y);
        w.send(.{ .motion = .{ .x = w.pointer_x, .y = w.pointer_y } });
    }

    fn onPointerButton(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, time: u32, button: u32, state: u32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        if (state == c.WL_POINTER_BUTTON_STATE_PRESSED) {
            w.send(.{ .press = .{ .x = w.pointer_x, .y = w.pointer_y, .button = button, .time = time } });
        } else {
            w.send(.{ .release = .{ .x = w.pointer_x, .y = w.pointer_y, .button = button } });
        }
    }

    fn onPointerAxis(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, axis: u32, value: c.wl_fixed_t) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        if (axis != c.WL_POINTER_AXIS_VERTICAL_SCROLL) return;
        // A wheel notch is 10 units by convention.
        w.scroll_acc += c.wl_fixed_to_double(value) / 10;
    }

    fn onPointerFrame(data: ?*anyopaque, _: ?*c.struct_wl_pointer) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        const steps: i32 = @intFromFloat(std.math.trunc(w.scroll_acc));
        if (steps == 0) return;
        w.scroll_acc -= @floatFromInt(steps);
        w.send(.{ .scroll = .{ .x = w.pointer_x, .y = w.pointer_y, .steps = steps } });
    }

    fn onAxisSource(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32) callconv(.c) void {}
    fn onAxisStop(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: u32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        w.scroll_acc = 0;
    }
    fn onAxisDiscrete(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: i32) callconv(.c) void {}

    const keyboard_listener: c.struct_wl_keyboard_listener = .{
        .keymap = onKeymap,
        .enter = onKeyboardEnter,
        .leave = onKeyboardLeave,
        .key = onKey,
        .modifiers = onModifiers,
        .repeat_info = onRepeatInfo,
    };

    fn onKeymap(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, format: u32, fd: i32, size: u32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        defer _ = c.close(fd);
        if (format != c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1) return;
        const map = c.mmap(null, size, c.PROT_READ, c.MAP_PRIVATE, fd, 0);
        if (map == c.MAP_FAILED) return;
        defer _ = c.munmap(map, size);
        const keymap = c.xkb_keymap_new_from_string(w.xkb, @ptrCast(map), c.XKB_KEYMAP_FORMAT_TEXT_V1, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return;
        if (w.xkb_state) |s| c.xkb_state_unref(s);
        if (w.keymap) |k| c.xkb_keymap_unref(k);
        w.keymap = keymap;
        w.xkb_state = c.xkb_state_new(keymap);
    }

    fn onKeyboardEnter(_: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, _: ?*c.struct_wl_surface, _: ?*c.struct_wl_array) callconv(.c) void {}

    fn onKeyboardLeave(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, _: ?*c.struct_wl_surface) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        w.setRepeat(0);
    }

    fn onKey(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, _: u32, key: u32, state: u32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        if (state == c.WL_KEYBOARD_KEY_STATE_PRESSED) {
            w.keyEvent(key);
            const repeats = if (w.keymap) |k| c.xkb_keymap_key_repeats(k, key + 8) != 0 else false;
            w.setRepeat(if (repeats) key else 0);
        } else if (key == w.repeat_key) {
            w.setRepeat(0);
        }
    }

    fn onModifiers(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, depressed: u32, latched: u32, locked: u32, group: u32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        const st = w.xkb_state orelse return;
        _ = c.xkb_state_update_mask(st, depressed, latched, locked, 0, 0, group);
        const active = struct {
            fn f(s: *c.struct_xkb_state, name: [*c]const u8) bool {
                return c.xkb_state_mod_name_is_active(s, name, c.XKB_STATE_MODS_EFFECTIVE) > 0;
            }
        }.f;
        w.mods = .{ .shift = active(st, c.XKB_MOD_NAME_SHIFT), .ctrl = active(st, c.XKB_MOD_NAME_CTRL), .alt = active(st, c.XKB_MOD_NAME_ALT) };
    }

    fn onRepeatInfo(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, rate: i32, delay: i32) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(data));
        w.repeat_rate = rate;
        w.repeat_delay = delay;
    }
};
