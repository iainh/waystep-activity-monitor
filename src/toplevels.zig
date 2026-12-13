//! The other programs' windows, for the Applications tab, from
//! wlr-foreign-toplevel-management: each window's title and state, and
//! asking the compositor to bring one forward or close it. Without the
//! protocol the list is empty and says so.

const std = @import("std");
const c = @import("c");

const gpa = std.heap.c_allocator;

pub const Task = struct {
    handle: *c.struct_zwlr_foreign_toplevel_handle_v1,
    title: std.ArrayList(u8) = .empty,
    app_id: std.ArrayList(u8) = .empty,
    minimized: bool = false,
    maximized: bool = false,
    activated: bool = false,
    /// Its first `done` came, so its title is known.
    ready: bool = false,
    /// The order it was first seen, for a stable list.
    serial: u64 = 0,

    fn deinit(t: *Task) void {
        t.title.deinit(gpa);
        t.app_id.deinit(gpa);
        c.zwlr_foreign_toplevel_handle_v1_destroy(t.handle);
    }

    /// What the Task column shows: the title, else the program's id.
    pub fn name(t: *const Task) []const u8 {
        if (t.title.items.len > 0) return t.title.items;
        if (t.app_id.items.len > 0) return t.app_id.items;
        return "(untitled)";
    }
};

pub const Toplevels = struct {
    manager: ?*c.struct_zwlr_foreign_toplevel_manager_v1 = null,
    /// Each window, by pointer so handles' listeners can keep them.
    tasks: std.ArrayList(*Task) = .empty,
    next_serial: u64 = 0,
    /// Set when the list or a title changed, for the window to take the
    /// list again.
    changed: bool = false,
    /// The window's flag to paint again, set with `changed`.
    dirty: ?*bool = null,

    fn touch(t: *Toplevels) void {
        t.changed = true;
        if (t.dirty) |d| d.* = true;
    }

    /// Binds the manager the registry announced, if any.
    pub fn bind(t: *Toplevels, registry: *c.struct_wl_registry, name: u32, version: u32) void {
        if (name == 0) return;
        const m: *c.struct_zwlr_foreign_toplevel_manager_v1 = @ptrCast(c.wl_registry_bind(registry, name, &c.zwlr_foreign_toplevel_manager_v1_interface, @min(version, 3)) orelse return);
        t.manager = m;
        _ = c.zwlr_foreign_toplevel_manager_v1_add_listener(m, &manager_listener, t);
    }

    pub fn available(t: *const Toplevels) bool {
        return t.manager != null;
    }

    /// The windows whose titles are known, in the order they opened.
    pub fn ready(t: *const Toplevels, out: *std.ArrayList(*Task)) void {
        out.clearRetainingCapacity();
        for (t.tasks.items) |task| if (task.ready) out.append(gpa, task) catch return;
    }

    pub fn activate(_: *Toplevels, task: *Task, seat: ?*c.struct_wl_seat) void {
        const s = seat orelse return;
        if (task.minimized) c.zwlr_foreign_toplevel_handle_v1_unset_minimized(task.handle);
        c.zwlr_foreign_toplevel_handle_v1_activate(task.handle, s);
    }

    /// Minimizes `task`, or restores it when it is minimized.
    pub fn toggleMinimized(_: *Toplevels, task: *Task) void {
        if (task.minimized) c.zwlr_foreign_toplevel_handle_v1_unset_minimized(task.handle) else c.zwlr_foreign_toplevel_handle_v1_set_minimized(task.handle);
    }

    /// Maximizes `task`, or restores it when it is maximized.
    pub fn toggleMaximized(_: *Toplevels, task: *Task) void {
        if (task.maximized) c.zwlr_foreign_toplevel_handle_v1_unset_maximized(task.handle) else c.zwlr_foreign_toplevel_handle_v1_set_maximized(task.handle);
    }

    pub fn close(_: *Toplevels, task: *Task) void {
        c.zwlr_foreign_toplevel_handle_v1_close(task.handle);
    }

    /// Whether `task` is still in the list: a pointer kept across a
    /// dispatch, such as the selected window's, may have closed.
    pub fn contains(t: *const Toplevels, task: *const Task) bool {
        for (t.tasks.items) |x| if (x == task) return true;
        return false;
    }

    fn remove(t: *Toplevels, task: *Task) void {
        for (t.tasks.items, 0..) |x, i| if (x == task) {
            _ = t.tasks.orderedRemove(i);
            break;
        };
        task.deinit();
        gpa.destroy(task);
        t.touch();
    }

    const manager_listener: c.struct_zwlr_foreign_toplevel_manager_v1_listener = .{
        .toplevel = onToplevel,
        .finished = onFinished,
    };

    fn onToplevel(data: ?*anyopaque, _: ?*c.struct_zwlr_foreign_toplevel_manager_v1, handle: ?*c.struct_zwlr_foreign_toplevel_handle_v1) callconv(.c) void {
        const t: *Toplevels = @ptrCast(@alignCast(data));
        const h = handle orelse return;
        const task = gpa.create(Task) catch return c.zwlr_foreign_toplevel_handle_v1_destroy(h);
        task.* = .{ .handle = h, .serial = t.next_serial };
        t.next_serial += 1;
        t.tasks.append(gpa, task) catch {
            task.deinit();
            gpa.destroy(task);
            return;
        };
        _ = c.zwlr_foreign_toplevel_handle_v1_add_listener(h, &handle_listener, t);
    }

    fn onFinished(data: ?*anyopaque, m: ?*c.struct_zwlr_foreign_toplevel_manager_v1) callconv(.c) void {
        const t: *Toplevels = @ptrCast(@alignCast(data));
        c.zwlr_foreign_toplevel_manager_v1_destroy(m);
        t.manager = null;
        t.touch();
    }

    const handle_listener: c.struct_zwlr_foreign_toplevel_handle_v1_listener = .{
        .title = onTitle,
        .app_id = onAppId,
        .output_enter = onOutput,
        .output_leave = onOutput,
        .state = onState,
        .done = onDone,
        .closed = onClosed,
        .parent = onParent,
    };

    fn find(t: *Toplevels, h: ?*c.struct_zwlr_foreign_toplevel_handle_v1) ?*Task {
        for (t.tasks.items) |task| if (task.handle == h) return task;
        return null;
    }

    fn setText(list: *std.ArrayList(u8), s: [*c]const u8) void {
        list.clearRetainingCapacity();
        if (s != null) list.appendSlice(gpa, std.mem.span(s)) catch {};
    }

    fn onTitle(data: ?*anyopaque, h: ?*c.struct_zwlr_foreign_toplevel_handle_v1, title: [*c]const u8) callconv(.c) void {
        const t: *Toplevels = @ptrCast(@alignCast(data));
        if (t.find(h)) |task| setText(&task.title, title);
    }

    fn onAppId(data: ?*anyopaque, h: ?*c.struct_zwlr_foreign_toplevel_handle_v1, id: [*c]const u8) callconv(.c) void {
        const t: *Toplevels = @ptrCast(@alignCast(data));
        if (t.find(h)) |task| setText(&task.app_id, id);
    }

    fn onOutput(_: ?*anyopaque, _: ?*c.struct_zwlr_foreign_toplevel_handle_v1, _: ?*c.struct_wl_output) callconv(.c) void {}

    fn onState(data: ?*anyopaque, h: ?*c.struct_zwlr_foreign_toplevel_handle_v1, states: ?*c.struct_wl_array) callconv(.c) void {
        const t: *Toplevels = @ptrCast(@alignCast(data));
        const task = t.find(h) orelse return;
        task.minimized = false;
        task.maximized = false;
        task.activated = false;
        const a = states orelse return;
        const n = a.size / @sizeOf(u32);
        const items: [*]const u32 = @ptrCast(@alignCast(a.data orelse return));
        for (items[0..n]) |s| switch (s) {
            c.ZWLR_FOREIGN_TOPLEVEL_HANDLE_V1_STATE_MINIMIZED => task.minimized = true,
            c.ZWLR_FOREIGN_TOPLEVEL_HANDLE_V1_STATE_MAXIMIZED => task.maximized = true,
            c.ZWLR_FOREIGN_TOPLEVEL_HANDLE_V1_STATE_ACTIVATED => task.activated = true,
            else => {},
        };
    }

    fn onDone(data: ?*anyopaque, h: ?*c.struct_zwlr_foreign_toplevel_handle_v1) callconv(.c) void {
        const t: *Toplevels = @ptrCast(@alignCast(data));
        const task = t.find(h) orelse return;
        task.ready = true;
        t.touch();
    }

    fn onClosed(data: ?*anyopaque, h: ?*c.struct_zwlr_foreign_toplevel_handle_v1) callconv(.c) void {
        const t: *Toplevels = @ptrCast(@alignCast(data));
        if (t.find(h)) |task| t.remove(task);
    }

    fn onParent(_: ?*anyopaque, _: ?*c.struct_zwlr_foreign_toplevel_handle_v1, _: ?*c.struct_zwlr_foreign_toplevel_handle_v1) callconv(.c) void {}
};
