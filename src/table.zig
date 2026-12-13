//! A list with columns, as Task Manager shows processes: a header of
//! column titles over the toolkit's `list`. Clicking a title sorts by it,
//! again the other way; dragging the edge between two titles resizes the
//! column before it. The header lines up with the rows whether or not the
//! list's scroller shows.

const std = @import("std");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Ui = ui.Context;
const Id = ui.Id;
const Rect = ui.Rect;

pub const Column = struct {
    title: []const u8,
    width: i32,
    /// Numbers line up on the right.
    right: bool = false,
};

pub const State = struct {
    list: Ui.ListState = .{},
    /// The column sorted by, and which way.
    sort: usize = 0,
    descending: bool = false,
    /// The column whose edge is dragged, and its width when the drag
    /// began.
    resizing: ?usize = null,
    start_width: i32 = 0,
};

pub const Result = struct {
    list: Ui.ListResult = .{},
    /// The sort changed: the caller sorts its rows again.
    sorted: bool = false,
};

/// How tall the header is.
pub fn headerHeight(u: *const Ui) i32 {
    return u.theme.metrics.row_height + 2;
}

const edge_grab = 3;
const min_width = 24;

/// A table `name` in `r` of `count` rows. `cells.text(row, column, buf)`
/// gives each cell's text, written in `buf` or not.
pub fn table(u: *Ui, comptime name: []const u8, r: Rect, columns: []Column, st: *State, count: usize, cells: anytype) Result {
    var res: Result = .{};
    const hh = headerHeight(u);
    const lr: Rect = .{ .x = r.x, .y = r.y + hh - 1, .w = r.w, .h = r.h - hh + 1 };
    const row_h = u.theme.metrics.row_height;
    // Where the list's rows start, as `list` places them.
    const visible: usize = @intCast(@max(1, @divTrunc(lr.h - 4, row_h)));
    const sw: i32 = if (count > visible) ui.scroller_width - 1 else 0;
    const left = lr.x + 2 + sw;

    // The header: a face over the scroller's place, then each title.
    const pal = &u.theme.palette;
    if (u.painting()) {
        const cv = u.canvas();
        cv.fill(.{ .x = r.x, .y = r.y, .w = r.w, .h = hh }, pal.gray);
        if (sw > 0) ui.look.face(cv, pal, .{ .x = r.x, .y = r.y, .w = sw + 3, .h = hh }, .normal, .vertical);
    }
    const clip = u.canvas();
    var x = left;
    for (columns, 0..) |*col, i| {
        const cell: Rect = .{ .x = x, .y = r.y, .w = col.width, .h = hh };
        const edge: Rect = .{ .x = x + col.width - edge_grab, .y = r.y, .w = 2 * edge_grab, .h = hh };
        if (u.pressIn(Id.of(name ++ ".edge", i), edge) != null) {
            st.resizing = i;
            st.start_width = col.width;
        }
        if (st.resizing == i and u.dragging(Id.of(name ++ ".edge", i))) {
            col.width = @max(min_width, st.start_width + u.pointer.x - u.press.x);
            u.changed = true;
        }
        if (u.released(Id.of(name ++ ".edge", i))) st.resizing = null;
        const title_id = Id.of(name ++ ".title", i);
        _ = u.pressIn(title_id, .{ .x = cell.x, .y = cell.y, .w = cell.w - edge_grab, .h = cell.h });
        const held = u.active == title_id and cell.contains(u.pointer);
        if (u.released(title_id) and cell.contains(u.pointer)) {
            if (st.sort == i) st.descending = !st.descending else {
                st.sort = i;
                // Numbers sort largest first, as Task Manager does.
                st.descending = col.right;
            }
            res.sorted = true;
        }
        if (u.painting()) {
            // Clipped to the table, so a wide column ends at its edge.
            const cv = clip.clipped(r.x, r.y, r.x + r.w, r.y + hh);
            const shown = cv.view(.{ .x = r.x, .y = r.y, .w = r.w, .h = hh });
            const at: Rect = .{ .x = cell.x - r.x, .y = 0, .w = cell.w + 1, .h = hh };
            ui.look.face(shown, pal, at, if (held) .pushed else .normal, .vertical);
            const f = u.theme.fonts.normal;
            const arrow_w: i32 = if (st.sort == i) 12 else 0;
            var buf: [256]u8 = undefined;
            const t = ui.fit(f, col.title, cell.w - 8 - arrow_w, &buf);
            const tw = ui.textWidth(f, t);
            const tx = if (col.right) at.x + at.w - 5 - arrow_w - tw else at.x + 4;
            const ty = @divTrunc(hh - @as(i32, @intCast(f.height)), 2);
            shown.clipped(at.x, 0, at.x + at.w - 1, hh).text(f, .{ .x = tx, .y = ty }, pal.black, t);
            if (st.sort == i and cell.w > 20) {
                const ar: Rect = .{ .x = at.x + at.w - 15, .y = 0, .w = 10, .h = hh };
                ui.look.arrow(shown, ar, if (st.descending) .down else .up, 7, pal.mark);
            }
        }
        x += col.width;
    }
    if (u.painting() and x < r.x + r.w) {
        const cv = u.canvas();
        ui.look.face(cv, pal, .{ .x = x, .y = r.y, .w = r.x + r.w - x, .h = hh }, .normal, .vertical);
    }

    const Rows = struct {
        u: *Ui,
        columns: []const Column,
        cells: @TypeOf(cells),
        pub fn drawRow(rows: @This(), cx: *Ui, row: Ui.Row) void {
            const f = cx.theme.fonts.normal;
            const ty = @divTrunc(row.rect.h - @as(i32, @intCast(f.height)), 2);
            const cv = cx.canvas();
            var cx_: i32 = 0;
            for (rows.columns, 0..) |col, ci| {
                var raw: [256]u8 = undefined;
                var fitted: [256]u8 = undefined;
                const s = rows.cells.text(row.index, ci, &raw);
                const t = ui.fit(f, s, col.width - 8, &fitted);
                const tx = if (col.right) cx_ + col.width - 5 - ui.textWidth(f, t) else cx_ + 4;
                cv.clipped(cx_, 0, cx_ + col.width - 1, row.rect.h).text(f, .{ .x = tx, .y = ty }, cx.theme.palette.black, t);
                cx_ += col.width;
            }
        }
    };
    res.list = u.list(Id.of(name, 0), lr, count, &st.list, Rows{ .u = u, .columns = columns, .cells = cells }, .{});
    return res;
}
