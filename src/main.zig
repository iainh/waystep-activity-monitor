//! waystep-activity-monitor: Windows 2000's Task Manager for WayStep,
//! drawn with WayStep's toolkit. Six tabs: the windows open
//! (Applications), every process (Processes), the processors' and
//! memory's use over time (Performance), each network adapter's and
//! disk's traffic (Networking, Disks), and the batteries, adapters and
//! power sensors (Power), with a status bar under them.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const build_options = @import("build_options");
const ui = toolkit.ui;
const Ui = ui.Context;
const Id = ui.Id;
const Rect = ui.Rect;
const client = toolkit.client;
const sys = @import("sys.zig");
const helper = @import("helper.zig");
const format = @import("format.zig");
const tabs = ui.tabs;
const procs_mod = @import("procs.zig");
const Info = @import("info.zig").Info;
const Task = @import("toplevels.zig").Task;
const apps_mod = @import("apps.zig");
const Procs = procs_mod.Procs;
const Apps = @import("apps.zig").Apps;
const Perf = @import("perf.zig").Perf;
const Net = @import("net.zig").Net;
const Disks = @import("disks.zig").Disks;
const Power = @import("power.zig").Power;
const perf_mod = @import("perf.zig");
const Toplevels = @import("toplevels.zig").Toplevels;

const gpa = std.heap.c_allocator;

const Tab = enum { applications, processes, performance, networking, disks, power };
const tab_titles = [_][]const u8{ "Applications", "Processes", "Performance", "Networking", "Disks", "Power" };
/// The tabs across the window: sized to their titles, with no close buttons.
const page_tabs: tabs.Options = .{ .closable = false, .widths = .fit };

/// A dialog over the window, which takes all input while it shows.
const Dialog = union(enum) {
    none,
    new_task,
    /// Ending a process, it and every process under it, or killing it.
    confirm_end: struct { proc: sys.Proc, how: enum { term, tree, kill } },
    message: struct { title: []const u8, text: []const u8 },
    /// The Processes tab's columns, as they will be on OK.
    columns: [procs_mod.column_count]bool,
    /// Get Info, in `App.info`.
    info,
};

/// How long a process asked to end has before it is made to.
const kill_grace_s = 3;

/// What the monitor asks the root helper to do to a process it was
/// denied, through pkexec.
const Elevation = struct {
    proc: sys.Proc,
    action: union(enum) {
        /// End Process: SIGTERM, and SIGKILL later if it has not ended.
        end,
        /// SIGKILL to a process asked to end as administrator, which did
        /// not; a failure is not shown.
        kill_later,
        signal: struct { sig: c_int, what: []const u8 },
        nice: i8,
    },

    /// The helper's command line after its path: `signal PID STARTTIME
    /// SIG` or `renice PID STARTTIME NICE`.
    fn args(e: Elevation, buf: *[3][24:0]u8) [4][*:0]const u8 {
        const p = e.proc;
        const cmd: [*:0]const u8, const arg: i32 = switch (e.action) {
            .end => .{ "signal", c.SIGTERM },
            .kill_later => .{ "signal", c.SIGKILL },
            .signal => |s| .{ "signal", s.sig },
            .nice => |n| .{ "renice", n },
        };
        const pid = std.fmt.bufPrintSentinel(&buf[0], "{d}", .{p.pid}, 0) catch unreachable;
        const start = std.fmt.bufPrintSentinel(&buf[1], "{d}", .{p.start}, 0) catch unreachable;
        const last = std.fmt.bufPrintSentinel(&buf[2], "{d}", .{arg}, 0) catch unreachable;
        return .{ cmd, pid.ptr, start.ptr, last.ptr };
    }
};

/// How a run of pkexec and the helper ended.
const Outcome = enum {
    done,
    /// The user cancelled polkit's prompt: nothing is said.
    cancelled,
    /// The process ended first, or its PID is another's now.
    gone,
    denied,
    protected,
    /// The helper refused its command line.
    refused,
    /// pkexec could not be started.
    no_pkexec,
    failed,

    /// The child's exit status, or null if a signal ended it.
    fn of(status: ?u8) Outcome {
        const code = status orelse return .failed;
        return switch (code) {
            // pkexec's own: dismissed, and not authorized.
            126 => .cancelled,
            127 => .denied,
            exec_failed => .no_pkexec,
            else => switch (std.enums.fromInt(helper.Exit, code) orelse return .failed) {
                .done => .done,
                .gone => .gone,
                .denied => .denied,
                .protected => .protected,
                .usage, .bad_signal, .bad_nice => .refused,
                .failed => .failed,
            },
        };
    }

    /// The sentence that ends the message about it.
    fn reason(o: Outcome) []const u8 {
        return switch (o) {
            .denied => "Access is denied.",
            .protected => "The system's first process cannot be changed.",
            .refused => "The administrator's helper refused the request.",
            .no_pkexec => "pkexec, which runs it as administrator, could not be started.",
            else => "It could not be done as administrator either.",
        };
    }

    /// The exit status of a child that could not run pkexec.
    const exec_failed = 120;
};

/// A child's exit status from waitpid's, or null if a signal ended it.
fn exitStatus(status: c_int) ?u8 {
    if (status & 0x7f != 0) return null;
    return @intCast((status >> 8) & 0xff);
}

/// The program that runs the helper as root. Tests point
/// WAYSTEP_ACTIVITY_MONITOR_PKEXEC at a stand-in.
fn pkexecPath() [*:0]const u8 {
    return c.getenv("WAYSTEP_ACTIVITY_MONITOR_PKEXEC") orelse "pkexec";
}

pub const App = struct {
    disp: *client.Display,
    win: *client.Surface,
    ui: Ui,
    lib: *toolkit.font.Library,
    sampler: sys.Sampler,
    toplevels: Toplevels = .{},
    procs: Procs = .{},
    apps: Apps = .{},
    icons: @import("icons.zig").Icons = .{},
    /// The open Get Info window's process.
    info: ?*Info = null,
    perf: Perf = .{},
    net: Net = .{},
    disks: Disks = .{},
    power: Power = .{},
    tab: usize = 0,
    tab_state: tabs.State = .{},
    dialog: Dialog = .none,
    /// While a pass paints: its paint, and the dialog's rectangle once
    /// the window under it is flushed.
    paint_to: ?*ui.Paint = null,
    dialog_rect: ?Rect = null,
    command: ui.TextField,
    /// The sampling timer, and the one that ends a process that did not
    /// end when asked.
    timer_fd: i32,
    kill_fd: i32,
    /// Processes asked to end, made to when the kill timer fires; as
    /// administrator if they were asked as administrator.
    ending: std.ArrayList(struct { proc: sys.Proc, elevated: bool }) = .empty,
    /// What the root helper is to do, in turn: the first runs under
    /// pkexec while `elevating` is set.
    elevations: std.ArrayList(Elevation) = .empty,
    elevating: ?c.pid_t = null,
    /// A process tree being ended, parents first.
    tree: std.ArrayList(sys.Proc) = .empty,
    /// The message the last dialog shows, kept here as it is built.
    message_buf: [256]u8 = undefined,

    fn sampleNow(app: *App) void {
        app.sampler.sample();
        app.perf.record(&app.sampler);
        app.net.record(&app.sampler);
        app.disks.record(&app.sampler);
        app.power.record(&app.sampler);
        app.procs.refresh(&app.sampler);
        app.win.redraw();
    }

    fn setSpeed(app: *App) void {
        const ms = perf_mod.speed_ms[app.perf.speed];
        var spec = std.mem.zeroes(c.struct_itimerspec);
        if (ms > 0) {
            spec.it_interval.tv_sec = @intCast(ms / 1000);
            spec.it_interval.tv_nsec = @intCast(@as(u64, ms % 1000) * 1_000_000);
            spec.it_value = spec.it_interval;
        }
        _ = c.timerfd_settime(app.timer_fd, 0, &spec, null);
    }

    /// The smallest window the tabs fit in, for the font.
    fn minSize(app: *App) [2]i32 {
        const u = &app.ui;
        const page = Perf.minSize(u);
        // The tabs and the page's frame around its contents.
        const inner = tabs.content(u, .{ .w = 1000, .h = 1000 }, page_tabs);
        const w = @max(page[0], Procs.minWidth(u)) + 1000 - inner.w + 12;
        const h = page[1] + 1000 - inner.h + 12 + statusHeight(u);
        return .{ @max(w, 420), h };
    }

    fn statusHeight(u: *const Ui) i32 {
        return u.theme.metrics.row_height + 6;
    }

    fn pass(app: *App) !void {
        const u = &app.ui;
        if (app.toplevels.changed) {
            app.toplevels.changed = false;
            app.apps.refresh(&app.toplevels);
        }
        const width = app.win.width;
        const height = app.win.height;
        u.fill(.{ .w = width, .h = height }, u.theme.palette.gray);
        const sh = statusHeight(u);
        const body: Rect = .{ .x = 6, .y = 6, .w = width - 12, .h = height - 12 - sh };

        // While a dialog shows, the window only paints; the dialog has
        // the event.
        var held: ?ui.Event = null;
        if (app.dialog != .none) {
            held = u.event;
            u.event = .none;
        }
        switch (tabs.tabs(u, .of("tab", 0), body, &tab_titles, app.tab, &app.tab_state, page_tabs)) {
            .select => |i| app.tab = i,
            else => {},
        }
        const area = tabs.content(u, body, page_tabs);
        switch (@as(Tab, @enumFromInt(app.tab))) {
            .applications => switch (app.apps.pass(u, area, &app.toplevels)) {
                .none => {},
                .end => |t| app.toplevels.close(t),
                .switch_to => |t| app.toplevels.activate(t, app.disp.seat),
                .new_task => app.openNewTask(),
                .minimize => |t| app.toplevels.toggleMinimized(t),
                .maximize => |t| app.toplevels.toggleMaximized(t),
                .go_to => |t| if (app.taskProcess(t, "Go To Process")) |p| {
                    app.procs.reveal(p, &app.sampler);
                    app.tab = @intFromEnum(Tab.processes);
                    u.changed = true;
                },
                .info => |t| if (app.taskProcess(t, "Get Info")) |p| app.openInfo(p),
            },
            .processes => switch (app.procs.pass(u, area)) {
                .none => {},
                .end => |p| {
                    app.dialog = .{ .confirm_end = .{ .proc = p, .how = .term } };
                    u.changed = true;
                },
                .end_tree => |p| {
                    app.procs.descendants(p, &app.tree) catch {};
                    app.dialog = .{ .confirm_end = .{ .proc = p, .how = .tree } };
                    u.changed = true;
                },
                .kill => |p| {
                    app.dialog = .{ .confirm_end = .{ .proc = p, .how = .kill } };
                    u.changed = true;
                },
                .signal => |sg| app.signalProcess(sg.proc, sg.sig, sg.name),
                .nice => |n| app.setPriority(n.proc, n.nice),
                .refilter => app.procs.refresh(&app.sampler),
                .info => |p| app.openInfo(p),
                .select_columns => {
                    app.dialog = .{ .columns = app.procs.shown };
                    u.changed = true;
                },
            },
            .performance => if (try app.perf.pass(u, area, &app.sampler)) app.setSpeed(),
            .networking => app.net.pass(u, area),
            .disks => app.disks.pass(u, area),
            .power => app.power.pass(u, area),
        }
        app.statusBar(.{ .x = 0, .y = height - sh, .w = width, .h = sh });
        if (held) |e| {
            u.event = e;
            try app.dialogPass();
        }
        // Keys no widget took.
        if (u.event == .key and app.dialog == .none) {
            const k = u.event.key;
            if (k.key == .tab and k.mods.ctrl) {
                app.tab = if (k.mods.shift) (app.tab + tab_titles.len - 1) % tab_titles.len else (app.tab + 1) % tab_titles.len;
                u.event = .none;
                u.changed = true;
            } else if (k.key == .other and k.key.other == c.XKB_KEY_F5) {
                // Refresh Now.
                app.sampleNow();
                u.event = .none;
            }
        }
    }

    fn statusBar(app: *App, r: Rect) void {
        const u = &app.ui;
        if (!u.painting()) return;
        const s = &app.sampler;
        var b0: [64]u8 = undefined;
        var b1: [64]u8 = undefined;
        var b2: [128]u8 = undefined;
        var n0: [32]u8 = undefined;
        var n1: [32]u8 = undefined;
        const texts = [_][]const u8{
            std.fmt.bufPrint(&b0, "Processes: {d}", .{s.count()}) catch "",
            std.fmt.bufPrint(&b1, "CPU Usage: {d}%", .{format.percent(s.busy[0])}) catch "",
            std.fmt.bufPrint(&b2, "Mem Usage: {s}K / {s}K", .{ format.thousands(&n0, s.mem.used()), format.thousands(&n1, s.mem.total) }) catch "",
        };
        const f = u.theme.fonts.normal;
        // Fields as wide as their text could be, the last taking the rest.
        const widths = [_]i32{
            u.textWidth(f, "Processes: 99999") + 12,
            u.textWidth(f, "CPU Usage: 100%") + 12,
            0,
        };
        u.fill(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, u.theme.palette.shade);
        var x = r.x + 2;
        for (texts, widths, 0..) |t, w0, i| {
            const w = if (i == texts.len - 1) r.x + r.w - 2 - x else w0;
            const fr: Rect = .{ .x = x, .y = r.y + 3, .w = w, .h = r.h - 5 };
            u.relief(fr, .sunken);
            var buf: [256]u8 = undefined;
            const shown = ui.fit(f, t, fr.w - 8, &buf);
            u.canvas().clipped(fr.x, fr.y, fr.x + fr.w - 2, fr.y + fr.h).text(f, .{ .x = fr.x + 4, .y = fr.y + @divTrunc(fr.h - @as(i32, @intCast(f.height)), 2) }, u.theme.palette.black, shown);
            x += w + 2;
        }
    }

    fn openNewTask(app: *App) void {
        app.dialog = .new_task;
        app.command.setText(gpa, "") catch {};
        app.ui.focus = Id.of("command", 0);
        app.ui.changed = true;
    }

    fn showMessage(app: *App, title: []const u8, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&app.message_buf, fmt, args) catch "The operation could not be completed.";
        app.dialog = .{ .message = .{ .title = title, .text = text } };
        app.ui.changed = true;
    }

    fn openInfo(app: *App, p: sys.Proc) void {
        if (app.info) |i| i.destroy();
        app.info = Info.create(p, &app.sampler) catch {
            app.info = null;
            return;
        };
        app.dialog = .info;
        app.ui.changed = true;
    }

    /// The process that owns window `t`, else a message that none could
    /// be found, titled `title`.
    fn taskProcess(app: *App, t: *const Task, title: []const u8) ?sys.Proc {
        const id = t.app_id.items;
        if (apps_mod.processFor(id, &app.sampler, app.icons.commandFor(id))) |p| return p;
        app.showMessage(title, "No process could be found for \"{s}\". The desktop does not say which process owns a window, and no process is named after its application ID, \"{s}\".", .{ t.name(), id });
        return null;
    }

    /// A dialog's frame at `r`. On a scaled output the window's text and
    /// pictures are drawn at device pixels only when the paint is flushed,
    /// so the window under the dialog is flushed first, or its text would
    /// be drawn over the dialog.
    fn dialogFrame(app: *App, r: Rect) void {
        const u = &app.ui;
        // What lies under the dialog cannot be resized.
        u.cursor = .default;
        if (!u.painting()) return;
        if (app.paint_to) |p| {
            p.flush(null);
            app.dialog_rect = r;
        }
        u.fill(r, u.theme.palette.gray);
        u.canvas().outline(r, u.theme.palette.black);
        u.relief(r.inset(1), .raised);
    }

    fn dialogPass(app: *App) !void {
        const u = &app.ui;
        if (app.dialog == .info) {
            const info = app.info.?;
            const r = Info.bounds(u, app.win.width, app.win.height);
            app.dialogFrame(r);
            switch (info.pass(u, r)) {
                .none => {},
                .refresh => {
                    info.load(&app.sampler);
                    u.changed = true;
                },
                .close => {
                    info.destroy();
                    app.info = null;
                    app.dialog = .none;
                    u.changed = true;
                },
            }
            return;
        }
        const m = u.theme.metrics;
        const bh = m.button_height;
        const bw = u.buttonWidth("Cancel", 84);
        // 400 wide at the 20-pixel row the dialogs were drawn for.
        const w: i32 = @min(app.win.width - 24, @divTrunc(400 * m.row_height, 20));
        const inner_w = w - 32;
        var title: []const u8 = "";
        var text: []const u8 = "";
        switch (app.dialog) {
            .none, .info => return,
            .new_task => {
                title = "Create New Task";
                text = "Type the name of a program or command, and WayStep will start it for you.";
            },
            .confirm_end => |e| {
                title = "Task Manager Warning";
                const p = e.proc;
                const others = app.tree.items.len -| 1;
                text = switch (e.how) {
                    .term => std.fmt.bufPrint(&app.message_buf, "WARNING: Ending \"{s}\" (PID {d}) can lose unsaved data and make the system unstable. Are you sure you want to end it?", .{ p.name(), p.pid }) catch "",
                    .kill => std.fmt.bufPrint(&app.message_buf, "WARNING: Killing \"{s}\" (PID {d}) ends it at once, with no chance to save its data or clean up. Are you sure you want to kill it?", .{ p.name(), p.pid }) catch "",
                    .tree => std.fmt.bufPrint(&app.message_buf, "WARNING: Ending the tree of \"{s}\" (PID {d}) ends it and the {d} process{s} it started, and can lose unsaved data and make the system unstable. Are you sure you want to end them?", .{ p.name(), p.pid, others, if (others == 1) "" else "es" }) catch "",
                };
            },
            .message => |msg| {
                title = msg.title;
                text = msg.text;
            },
            .columns => {
                title = "Select Columns";
                text = "Select the columns that will appear on the Processes page. Image Name always does.";
            },
        }
        const text_h = u.wrapHeight(null, inner_w, text);
        // The column check boxes in as many columns as fit, filled down
        // then across, all as wide as the widest.
        const check_h = m.row_height + 2;
        const choices = procs_mod.column_count - 1;
        var check_w: i32 = 0;
        for (app.procs.columns[1..]) |col| check_w = @max(check_w, u.checkWidth(col.title));
        check_w += 12;
        const per_row: usize = @intCast(std.math.clamp(@divTrunc(inner_w + 12, check_w), 1, choices));
        const check_rows = (choices + per_row - 1) / per_row;
        const field_h = switch (app.dialog) {
            .new_task => m.field_height + 8,
            .columns => check_h * @as(i32, @intCast(check_rows)) + 8,
            else => 0,
        };
        const h = 16 + m.line_height + 8 + text_h + 12 + field_h + bh + 16;
        const r: Rect = .{ .x = @divTrunc(app.win.width - w, 2), .y = @divTrunc(app.win.height - h, 2), .w = w, .h = h };
        app.dialogFrame(r);
        var y = r.y + 16;
        u.text(u.theme.fonts.bold, r.x + 16, y, u.theme.palette.black, title);
        y += m.line_height + 8;
        u.label(.{ .x = r.x + 12, .y = y, .w = inner_w + 8, .h = text_h }, text, .{ .wrap = true });
        y += text_h + 12;
        const by = r.y + r.h - 16 - bh;
        const right = r.x + r.w - 16;
        var ok = false;
        var cancel = false;
        switch (app.dialog) {
            .new_task => {
                const lw = u.labelWidth(null, "Open:");
                u.label(.{ .x = r.x + 12, .y = y, .w = lw, .h = m.field_height }, "Open:", .{});
                if (u.focus == null) u.focus = Id.of("command", 0);
                const res = try u.textField(Id.of("command", 0), &app.command, .{ .x = r.x + 16 + lw, .y = y, .w = right - r.x - 16 - lw, .h = m.field_height }, .{});
                if (res == .submitted) ok = true;
                if (u.button(Id.of("dlg-ok", 0), .{ .x = right - 2 * bw - 8, .y = by, .w = bw, .h = bh }, "OK", .{ .enabled = app.command.text.items.len > 0 })) ok = true;
                if (u.button(Id.of("dlg-cancel", 0), .{ .x = right - bw, .y = by, .w = bw, .h = bh }, "Cancel", .{})) cancel = true;
            },
            .confirm_end => {
                if (u.button(Id.of("dlg-yes", 0), .{ .x = right - 2 * bw - 8, .y = by, .w = bw, .h = bh }, "Yes", .{})) ok = true;
                if (u.button(Id.of("dlg-no", 0), .{ .x = right - bw, .y = by, .w = bw, .h = bh }, "No", .{})) cancel = true;
            },
            .message => {
                if (u.button(Id.of("dlg-ok", 0), .{ .x = right - bw, .y = by, .w = bw, .h = bh }, "OK", .{})) cancel = true;
            },
            .columns => |*shown| {
                for (app.procs.columns[1..], shown[1..], 0..) |col, *on, i| {
                    const cx = r.x + 16 + @as(i32, @intCast(i / check_rows)) * check_w;
                    const cy = y + @as(i32, @intCast(i % check_rows)) * check_h;
                    _ = u.checkBox(Id.of("dlg-column", i), .{ .x = cx, .y = cy, .w = u.checkWidth(col.title), .h = check_h }, col.title, on);
                }
                if (u.button(Id.of("dlg-ok", 0), .{ .x = right - 2 * bw - 8, .y = by, .w = bw, .h = bh }, "OK", .{})) ok = true;
                if (u.button(Id.of("dlg-cancel", 0), .{ .x = right - bw, .y = by, .w = bw, .h = bh }, "Cancel", .{})) cancel = true;
            },
            .none, .info => unreachable,
        }
        if (u.event == .key) switch (u.event.key.key) {
            .escape => cancel = true,
            .enter => if (app.dialog != .new_task) {
                ok = app.dialog == .confirm_end or app.dialog == .columns;
                cancel = !ok;
            },
            else => {},
        };
        // Nothing under the dialog sees its input.
        u.event = .none;
        if (cancel) {
            app.dialog = .none;
            u.focus = null;
            u.changed = true;
        } else if (ok) {
            const d = app.dialog;
            app.dialog = .none;
            u.focus = null;
            u.changed = true;
            switch (d) {
                .new_task => app.newTask(),
                .confirm_end => |e| switch (e.how) {
                    .term => app.endProcess(e.proc),
                    .tree => app.endTree(e.proc),
                    .kill => app.signalProcess(e.proc, c.SIGKILL, "Kill"),
                },
                .columns => |shown| app.procs.setShown(shown),
                else => {},
            }
        }
    }

    fn newTask(app: *App) void {
        const cmd = std.mem.trim(u8, app.command.text.items, " \t");
        if (cmd.len == 0) return;
        var prog_buf: [256]u8 = undefined;
        const prog = firstWord(cmd);
        if (!findProgram(prog, &prog_buf)) {
            app.showMessage("Create New Task", "Cannot find '{s}'. Make sure you typed the name correctly, and then try again.", .{prog});
            return;
        }
        if (!spawn(cmd)) app.showMessage("Create New Task", "'{s}' could not be started.", .{cmd});
    }

    fn endProcess(app: *App, p: sys.Proc) void {
        sys.end(p.pid, false) catch |e| switch (e) {
            error.NoSuchProcess => {},
            // As administrator, it is made to end later if it succeeds.
            error.AccessDenied => return if (!app.elevate(.{ .proc = p, .action = .end }))
                app.showMessage("Unable to Terminate Process", "The operation could not be completed. Access is denied to \"{s}\" (PID {d}).", .{ p.name(), p.pid }),
            error.Failed => app.showMessage("Unable to Terminate Process", "The operation could not be completed.", .{}),
        };
        if (app.dialog != .none) return;
        app.killLater(&.{p}, false);
        app.sampleNow();
    }

    /// Ends `root` and every process under it, as listed now: parents
    /// first, so none starts a new child in place of one ended. The
    /// monitor ends itself last, if it is in the tree.
    fn endTree(app: *App, root: sys.Proc) void {
        app.procs.descendants(root, &app.tree) catch return;
        const self = c.getpid();
        var denied: usize = 0;
        var me: ?sys.Proc = null;
        for (app.tree.items) |p| {
            if (p.pid == self) {
                me = p;
                continue;
            }
            sys.end(p.pid, false) catch |e| switch (e) {
                error.NoSuchProcess => {},
                // Asked as administrator after the others, in the same
                // order.
                error.AccessDenied => if (!app.elevate(.{ .proc = p, .action = .end })) {
                    denied += 1;
                },
                error.Failed => denied += 1,
            };
        }
        app.killLater(app.tree.items, false);
        if (me != null) sys.end(self, false) catch {};
        if (denied > 0) app.showMessage("Unable to Terminate Process", "{d} of the {d} processes in the tree of \"{s}\" (PID {d}) could not be ended. Access is denied.", .{ denied, app.tree.items.len, root.name(), root.pid });
        app.sampleNow();
    }

    /// Sends `sig` to `p`, if it is still the process it was.
    fn signalProcess(app: *App, p: sys.Proc, sig: c_int, what: []const u8) void {
        if (!sys.alive(p.pid, p.start)) return;
        sys.signal(p.pid, sig) catch |e| switch (e) {
            error.NoSuchProcess => {},
            error.AccessDenied => if (!app.elevate(.{ .proc = p, .action = .{ .signal = .{ .sig = sig, .what = what } } }))
                app.showMessage("Unable to Signal Process", "{s} could not be done to \"{s}\" (PID {d}). Access is denied.", .{ what, p.name(), p.pid }),
            error.Failed => app.showMessage("Unable to Signal Process", "{s} could not be done to \"{s}\" (PID {d}).", .{ what, p.name(), p.pid }),
        };
        app.sampleNow();
    }

    fn setPriority(app: *App, p: sys.Proc, nice: i8) void {
        if (!sys.alive(p.pid, p.start)) return;
        sys.setNice(p.pid, nice) catch |e| switch (e) {
            error.NoSuchProcess => {},
            error.AccessDenied => if (!app.elevate(.{ .proc = p, .action = .{ .nice = nice } }))
                app.showMessage("Unable to Change Priority", "The priority of \"{s}\" (PID {d}) could not be changed. Access is denied.", .{ p.name(), p.pid }),
            error.Failed => app.showMessage("Unable to Change Priority", "The priority of \"{s}\" (PID {d}) could not be changed.", .{ p.name(), p.pid }),
        };
        app.sampleNow();
    }

    /// Makes `procs` end if they have not in a few seconds; as
    /// administrator if `elevated`, as they were asked to.
    fn killLater(app: *App, procs: []const sys.Proc, elevated: bool) void {
        for (procs) |p| app.ending.append(gpa, .{ .proc = p, .elevated = elevated }) catch {};
        var spec = std.mem.zeroes(c.struct_itimerspec);
        spec.it_value.tv_sec = kill_grace_s;
        _ = c.timerfd_settime(app.kill_fd, 0, &spec, null);
    }

    /// Asks the root helper to do `e`, through pkexec and so polkit's
    /// prompt, after any asked before; false if it would only be refused.
    fn elevate(app: *App, e: Elevation) bool {
        if (e.proc.pid <= 1) return false;
        app.elevations.append(gpa, e) catch return false;
        if (app.elevating == null) app.startElevation();
        return true;
    }

    /// Runs pkexec on the helper for the first elevation queued. The
    /// window goes on while it waits for the user.
    fn startElevation(app: *App) void {
        while (app.elevations.items.len > 0) {
            const e = app.elevations.items[0];
            var bufs: [3][24:0]u8 = undefined;
            const a = e.args(&bufs);
            const argv = [_:null]?[*:0]const u8{ pkexecPath(), build_options.helper, a[0], a[1], a[2], a[3] };
            const null_fd = c.open("/dev/null", c.O_RDWR | c.O_CLOEXEC);
            const pid = c.fork();
            if (pid == 0) {
                if (null_fd >= 0) _ = c.dup2(null_fd, 0);
                _ = c.execvp(argv[0].?, @ptrCast(&argv));
                c._exit(Outcome.exec_failed);
            }
            if (null_fd >= 0) _ = c.close(null_fd);
            if (pid > 0) {
                const rc = std.os.linux.pidfd_open(pid, 0);
                if (std.os.linux.errno(rc) == .SUCCESS) {
                    const fd: i32 = @intCast(rc);
                    app.elevating = pid;
                    app.disp.watch(fd, app, onElevated);
                    return;
                }
                // Not to be watched: waited for here instead.
                var status: c_int = 0;
                _ = c.waitpid(pid, &status, 0);
                app.finishElevation(exitStatus(status));
            } else app.finishElevation(Outcome.exec_failed);
        }
    }

    fn onElevated(ctx: *anyopaque, fd: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        const child = app.elevating orelse return;
        app.disp.unwatch(fd);
        _ = c.close(fd);
        var status: c_int = 0;
        _ = c.waitpid(child, &status, 0);
        app.elevating = null;
        app.finishElevation(exitStatus(status));
        app.startElevation();
    }

    /// Reports how the first elevation queued went, and takes it off.
    fn finishElevation(app: *App, status: ?u8) void {
        const e = app.elevations.orderedRemove(0);
        const p = e.proc;
        const o = Outcome.of(status);
        switch (o) {
            .done => if (e.action == .end) app.killLater(&.{p}, true),
            // Nothing more is asked: a tree's other processes would only
            // ask again.
            .cancelled => app.elevations.clearRetainingCapacity(),
            .gone => {},
            else => switch (e.action) {
                .end => app.showMessage("Unable to Terminate Process", "The operation could not be completed for \"{s}\" (PID {d}). {s}", .{ p.name(), p.pid, o.reason() }),
                .kill_later => {},
                .signal => |s| app.showMessage("Unable to Signal Process", "{s} could not be done to \"{s}\" (PID {d}). {s}", .{ s.what, p.name(), p.pid, o.reason() }),
                .nice => app.showMessage("Unable to Change Priority", "The priority of \"{s}\" (PID {d}) could not be changed. {s}", .{ p.name(), p.pid, o.reason() }),
            },
        }
        app.sampleNow();
    }

    // ---- the window's callbacks ----

    fn paint(ctx: *anyopaque, p: *ui.Paint) ?ui.Rect {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.paint_to = p;
        app.dialog_rect = null;
        defer app.paint_to = null;
        app.ui.begin(.none, p.surface());
        app.pass() catch |e| std.log.err("drawing the window: {t}", .{e});
        app.ui.end();
        app.ui.changed = false;
        return app.dialog_rect;
    }

    fn overlay(ctx: *anyopaque, p: *ui.Paint) ?ui.Rect {
        const app: *App = @ptrCast(@alignCast(ctx));
        return app.ui.overlay(p.surface());
    }

    fn input(ctx: *anyopaque, ev: client.Input) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        const u = &app.ui;
        const e = client.uiEvent(u, ev) orelse return;
        u.begin(e, null);
        app.pass() catch |err| std.log.err("handling input: {t}", .{err});
        u.end();
        app.win.redrawAfter(u, e);
    }

    fn onClose(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.disp.quit();
    }

    fn onTick(ctx: *anyopaque, fd: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        client.drain(fd);
        app.sampleNow();
    }

    fn onKillTimer(ctx: *anyopaque, fd: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        client.drain(fd);
        for (app.ending.items) |e| if (sys.alive(e.proc.pid, e.proc.start)) sys.end(e.proc.pid, true) catch |err| {
            if (err == error.AccessDenied and e.elevated) _ = app.elevate(.{ .proc = e.proc, .action = .kill_later });
        };
        app.ending.clearRetainingCapacity();
        app.sampleNow();
    }
};

/// The compositor's PID, from the Wayland socket's peer, or -1.
fn compositorPid(display: *c.struct_wl_display) i32 {
    var cred: c.struct_ucred = undefined;
    var len: c.socklen_t = @sizeOf(c.struct_ucred);
    if (c.getsockopt(c.wl_display_get_fd(display), c.SOL_SOCKET, c.SO_PEERCRED, &cred, &len) != 0) return -1;
    return cred.pid;
}

/// The program a command runs: its first word.
fn firstWord(cmd: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, cmd, " \t") orelse cmd.len;
    return cmd[0..end];
}

/// Whether `prog` names a program that can be run: a path to one, or one
/// on $PATH. A shell word with quotes or a variable is let through to
/// the shell.
fn findProgram(prog: []const u8, buf: *[256]u8) bool {
    if (std.mem.indexOfAny(u8, prog, "'\"$=;|&<>") != null) return true;
    if (std.mem.indexOfScalar(u8, prog, '/') != null) {
        const z = std.fmt.bufPrintSentinel(buf, "{s}", .{prog}, 0) catch return false;
        return c.access(z, c.X_OK) == 0;
    }
    const path = std.mem.span(c.getenv("PATH") orelse return false);
    var dirs = std.mem.splitScalar(u8, path, ':');
    while (dirs.next()) |d| {
        const z = std.fmt.bufPrintSentinel(buf, "{s}/{s}", .{ if (d.len == 0) "." else d, prog }, 0) catch continue;
        var st: c.struct_stat = undefined;
        if (c.stat(z, &st) == 0 and st.st_mode & c.S_IFMT == c.S_IFREG and c.access(z, c.X_OK) == 0) return true;
    }
    return false;
}

/// Runs `cmd` with the shell in a session of its own, so it outlives the
/// activity monitor; the child between them is waited for at once, so
/// nothing is left to reap.
fn spawn(cmd: []const u8) bool {
    const z = gpa.dupeSentinel(u8, cmd, 0) catch return false;
    defer gpa.free(z);
    const pid = c.fork();
    if (pid < 0) return false;
    if (pid == 0) {
        _ = c.setsid();
        if (c.fork() == 0) {
            const argv = [_:null]?[*:0]const u8{ "sh", "-c", z.ptr };
            _ = c.execv("/bin/sh", @ptrCast(&argv));
            c._exit(127);
        }
        c._exit(0);
    }
    var status: c_int = 0;
    _ = c.waitpid(pid, &status, 0);
    return true;
}

fn usage() u8 {
    std.debug.print(
        \\Usage: waystep-activity-monitor [--tab applications|processes|performance|networking|disks|power]
        \\
        \\Shows the windows open, the processes running, and the use of the
        \\processors, memory, network, disks and power, as Windows' Task Manager.
        \\
    , .{});
    return 1;
}

pub fn main(init: std.process.Init) u8 {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 1;
    var start: ?Tab = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-v")) {
            std.debug.print("waystep-activity-monitor {s}\n", .{build_options.version});
            return 0;
        } else if (std.mem.eql(u8, a, "--tab") and i + 1 < args.len) {
            i += 1;
            start = std.meta.stringToEnum(Tab, args[i]) orelse return usage();
        } else return usage();
    }
    run(init, start) catch |e| {
        std.debug.print("waystep-activity-monitor: {t}\n", .{e});
        return 1;
    };
    return 0;
}

fn run(init: std.process.Init, start: ?Tab) !void {
    const app = try gpa.create(App);
    const home = init.environ_map.get("HOME") orelse "/";
    const cfg = toolkit.gtk_settings.fontConfig(gpa, init.io, init.environ_map, home) orelse ui.FontConfig{};
    ui.scroller_arrows.* = .read(gpa, init.io, init.environ_map);
    app.lib = try gpa.create(toolkit.font.Library);
    app.lib.* = try toolkit.font.Library.init(gpa, .{});
    var u = try Ui.init(gpa, app.lib, cfg);
    u.theme.palette = .withAccent(ui.readAccent(gpa, init.io, init.environ_map));
    app.* = .{
        .disp = undefined,
        .win = undefined,
        .ui = u,
        .lib = app.lib,
        .sampler = .init(gpa),
        .command = ui.TextField.init(u.theme.fonts.normal, .{ .h = u.theme.metrics.field_height }),
        .timer_fd = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_CLOEXEC | c.TFD_NONBLOCK),
        .kill_fd = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_CLOEXEC | c.TFD_NONBLOCK),
    };
    // Column widths were chosen for a 20-pixel row; wider for a larger
    // font, and at least as wide as their titles with a sort arrow.
    const k = @as(f32, @floatFromInt(app.ui.theme.metrics.row_height)) / 20;
    inline for (.{ &app.procs.columns, &app.apps.columns, &app.net.columns, &app.disks.columns, &app.power.columns }) |cols| {
        for (cols) |*col| col.width = @max(
            @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(col.width)) * k))),
            app.ui.textWidth(null, col.title) + 21,
        );
    }
    app.procs.layout();
    app.procs.icons = &app.icons;
    app.apps.icons = &app.icons;

    const min = app.minSize();
    const size: [2]i32 = .{ @max(min[0], @as(i32, @intFromFloat(600 * k))), @max(min[1], @as(i32, @intFromFloat(660 * k))) };
    app.disp = try client.Display.connect();
    app.win = try app.disp.window(.{ .ctx = app, .paint = App.paint, .overlay = App.overlay, .ui = &app.ui, .input = App.input, .close = App.onClose }, "Activity Monitor", "waystep-activity-monitor", size[0], size[1]);
    app.win.setMinSize(min[0], min[1]);
    app.toplevels.dirty = &app.win.dirty;
    app.procs.my_uid = c.getuid();
    app.procs.keep_running = .{ c.getpid(), compositorPid(app.disp.display) };
    if (app.disp.global("zwlr_foreign_toplevel_manager_v1")) |g| app.toplevels.bind(app.disp.registry, g.name, g.version);
    _ = c.wl_display_roundtrip(app.disp.display);
    app.apps.refresh(&app.toplevels);
    app.tab = @intFromEnum(start orelse if (app.toplevels.available()) Tab.applications else Tab.processes);

    app.sampleNow();
    app.setSpeed();
    app.disp.watch(app.timer_fd, app, App.onTick);
    app.disp.watch(app.kill_fd, app, App.onKillTimer);
    app.disp.run();
}

test "pkexec's and the helper's exit statuses say what happened" {
    try std.testing.expectEqual(Outcome.done, Outcome.of(0));
    try std.testing.expectEqual(Outcome.cancelled, Outcome.of(126));
    try std.testing.expectEqual(Outcome.denied, Outcome.of(127));
    try std.testing.expectEqual(Outcome.gone, Outcome.of(@intFromEnum(helper.Exit.gone)));
    try std.testing.expectEqual(Outcome.denied, Outcome.of(@intFromEnum(helper.Exit.denied)));
    try std.testing.expectEqual(Outcome.protected, Outcome.of(@intFromEnum(helper.Exit.protected)));
    try std.testing.expectEqual(Outcome.refused, Outcome.of(@intFromEnum(helper.Exit.bad_nice)));
    try std.testing.expectEqual(Outcome.no_pkexec, Outcome.of(Outcome.exec_failed));
    try std.testing.expectEqual(Outcome.failed, Outcome.of(1));
    try std.testing.expectEqual(Outcome.failed, Outcome.of(null));
    try std.testing.expectEqual(@as(?u8, 126), exitStatus(126 << 8));
    try std.testing.expectEqual(@as(?u8, null), exitStatus(c.SIGKILL));
}

test "the helper is asked by PID, start time and signal or nice value" {
    var p: sys.Proc = .{ .pid = 4321, .start = 98765 };
    var bufs: [3][24:0]u8 = undefined;
    const a = (Elevation{ .proc = p, .action = .{ .nice = -10 } }).args(&bufs);
    try std.testing.expectEqualStrings("renice", std.mem.span(a[0]));
    try std.testing.expectEqualStrings("4321", std.mem.span(a[1]));
    try std.testing.expectEqualStrings("98765", std.mem.span(a[2]));
    try std.testing.expectEqualStrings("-10", std.mem.span(a[3]));
    p.pid = 7;
    const k = (Elevation{ .proc = p, .action = .kill_later }).args(&bufs);
    try std.testing.expectEqualStrings("signal", std.mem.span(k[0]));
    try std.testing.expectEqualStrings("9", std.mem.span(k[3]));
    // Every signal the monitor sends is one the helper takes.
    for ([_]c_int{ c.SIGTERM, c.SIGKILL, c.SIGSTOP, c.SIGCONT, c.SIGHUP, c.SIGINT }) |sig| {
        var b: [24]u8 = undefined;
        const s = try std.fmt.bufPrint(&b, "{d}", .{sig});
        try std.testing.expect(helper.parse(&.{ "signal", "2", "0", s }) == .ok);
    }
}

test {
    _ = @import("helper.zig");
    _ = @import("sys.zig");
    _ = @import("graph.zig");
    _ = @import("format.zig");
    _ = @import("procs.zig");
    _ = @import("icons.zig");
    _ = @import("info.zig");
    _ = @import("apps.zig");
    _ = @import("perf.zig");
    _ = @import("net.zig");
    _ = @import("devices.zig");
    _ = @import("power.zig");
}
