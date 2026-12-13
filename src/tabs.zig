//! A row of tabs over a page, as Task Manager switches between
//! Applications, Processes and Performance, drawn in the toolkit's look:
//! the tabs behind are control faces, and the chosen one is the page's
//! gray, a little taller, joined to the page's raised frame.

const std = @import("std");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Ui = ui.Context;
const Id = ui.Id;
const Rect = ui.Rect;

/// How tall the tabs are.
pub fn height(u: *const Ui) i32 {
    return u.theme.metrics.button_height;
}

/// Where a page in `r` lays out its contents, inside its frame.
pub fn content(u: *const Ui, r: Rect) Rect {
    const th = height(u);
    return .{ .x = r.x + 8, .y = r.y + th + 8, .w = r.w - 16, .h = r.h - th - 16 };
}

/// Tabs titled `titles` across the top of `r`, the page below them. A
/// press on a tab chooses it; returns true when `selected` changed.
pub fn tabs(u: *Ui, comptime name: []const u8, r: Rect, titles: []const []const u8, selected: *usize) bool {
    const th = height(u);
    const f = u.theme.fonts.normal;
    var changed = false;
    var x = r.x + 4;
    var sel_rect: Rect = .{};
    for (titles, 0..) |t, i| {
        const w = ui.textWidth(f, t) + 24;
        const tr: Rect = .{ .x = x, .y = r.y, .w = w, .h = th };
        if (u.pressIn(Id.of(name, i), tr) != null and selected.* != i) {
            selected.* = i;
            changed = true;
        }
        _ = u.released(Id.of(name, i));
        if (i == selected.*) sel_rect = tr;
        x += w - 1;
    }
    if (!u.painting()) return changed;
    const cv = u.canvas();
    const pal = &u.theme.palette;
    // The page: raised, its top under the tabs.
    const page: Rect = .{ .x = r.x, .y = r.y + th - 1, .w = r.w, .h = r.h - th + 1 };
    cv.fill(page, pal.gray);
    cv.outline(page, pal.outline);
    cv.fill(.{ .x = page.x + 1, .y = page.y + 1, .w = page.w - 2, .h = 1 }, pal.white);
    cv.fill(.{ .x = page.x + 1, .y = page.y + 1, .w = 1, .h = page.h - 2 }, pal.white);
    // The tabs behind, a little lower.
    x = r.x + 4;
    for (titles, 0..) |t, i| {
        const w = ui.textWidth(f, t) + 24;
        if (i != selected.*) {
            const tr: Rect = .{ .x = x, .y = r.y + 2, .w = w, .h = th - 2 };
            ui.look.face(cv, pal, tr, .normal, .vertical);
            title(u, tr, t, pal.black);
        }
        x += w - 1;
    }
    // The chosen tab, open to the page below it.
    const s = sel_rect;
    cv.fill(.{ .x = s.x, .y = s.y, .w = s.w, .h = s.h + 1 }, pal.gray);
    cv.fill(.{ .x = s.x, .y = s.y, .w = s.w, .h = 1 }, pal.outline);
    cv.fill(.{ .x = s.x, .y = s.y, .w = 1, .h = s.h }, pal.outline);
    cv.fill(.{ .x = s.x + s.w - 1, .y = s.y, .w = 1, .h = s.h }, pal.outline);
    cv.fill(.{ .x = s.x + 1, .y = s.y + 1, .w = s.w - 2, .h = 1 }, pal.white);
    cv.fill(.{ .x = s.x + 1, .y = s.y + 1, .w = 1, .h = s.h }, pal.white);
    title(u, .{ .x = s.x, .y = s.y, .w = s.w, .h = s.h - 1 }, titles[selected.*], pal.black);
    return changed;
}

fn title(u: *Ui, r: Rect, t: []const u8, col: ui.Color) void {
    const f = u.theme.fonts.normal;
    const tw = ui.textWidth(f, t);
    u.text(f, r.x + @divTrunc(r.w - tw, 2), r.y + @divTrunc(r.h - @as(i32, @intCast(f.height)), 2), col, t);
}
