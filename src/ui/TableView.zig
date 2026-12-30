//! Full-screen grid for a result set with cursor navigation, a cell detail
//! view, filtering, sorting and column hiding. In browse mode filter/sort/paging are done by
//! the database (the App re-runs the query); otherwise they are applied locally.

const std = @import("std");
const Allocator = std.mem.Allocator;
const vaxis = @import("vaxis");
const Segment = vaxis.Segment;
const db = @import("../db/db.zig");
const config = @import("../config.zig");
const schema = @import("../db/schema.zig");
const render = @import("../render.zig");
const theme = @import("theme.zig");
const Editor = @import("Editor.zig");
const Transcript = @import("Transcript.zig");
const Spool = @import("Spool.zig");
const complete = @import("complete.zig");
const lexer = @import("../sql/lexer.zig");
const Kind = @import("../conninfo.zig").Kind;

const TableView = @This();

pub const BadgeColor = config.Color;

/// Rows copied from a spooled result into the grid at a time.
pub const spool_page_rows = 1000;
const spool_page_bytes = 4 * 1024 * 1024;

const ForeignKey = struct {
    id: []const u8,
    source: []const u8,
    target_schema: []const u8,
    target_table: []const u8,
    target_column: []const u8,
};

pub const Browse = struct {
    table: []const u8,
    database: []const u8 = "",
    database_color: ?BadgeColor = null,
    filter: []const u8 = "",
    order: ?schema.Order = null,
    offset: usize = 0,
    page_size: usize = 500,
    /// Total rows matching the filter, when known.
    total: ?u64 = null,
    /// SQL dialect, used to quote completed column names.
    kind: Kind = .postgres,
    access: @import("../conninfo.zig").Access = .full,
};

const BrowseRollback = struct {
    old_filter: ?[]const u8 = null,
    order_change: union(enum) {
        unchanged,
        flip_desc: bool,
        replace: ?schema.Order,
    } = .unchanged,
    offset: usize,
    total: ?u64,
};

pub const Action = union(enum) {
    none,
    close,
    /// Browse parameters changed; the App should fetch a new page.
    reload,
    /// Count rows matching the current browse filter on demand.
    count,
    describe,
    follow_fk: []const u8,
    copy: []const u8,
    /// Show a short message in the status bar.
    notice: []const u8,
    /// Confirmed row deletion: run this statement, then reload the page.
    delete_row: []const u8,
    update_cell: []const u8,
};

gpa: Allocator,
/// Owned when `owns_result` is true (browse mode), otherwise borrowed from the transcript.
result: *db.Result,
owns_result: bool,
title: []const u8,
browse: ?Browse,
pending_browse_rollback: ?BrowseRollback = null,
/// Connection badge for a result opened outside browse mode.
result_database: []const u8 = "",
result_database_color: ?BadgeColor = null,

/// Streamed result behind the grid: `result` then holds one page of it, starting at `spool_offset`.
spool: ?*Spool = null,
spool_offset: u64 = 0,
/// Previous offsets pushed only when `nextPage` advances from a non-aligned page (while streaming).
spool_history: std.ArrayList(u64) = .empty,

/// Row indices into `result.rows` after local filter/sort.
view: std.ArrayList(usize) = .empty,
widths: std.ArrayList(u16) = .empty,
/// Per column: true when hidden by the user.
hidden: std.ArrayList(bool) = .empty,
/// Indices of the shown columns, in order. `col` and `left` index into this.
visible: std.ArrayList(usize) = .empty,

row: usize = 0,
/// Position of the cursor column within `visible`.
col: usize = 0,
top: usize = 0,
/// First drawn position within `visible`.
left: usize = 0,

/// Primary key columns of the browsed table (owned); empty when unknown.
primary_key: std.ArrayList([]const u8) = .empty,
unique_keys: std.ArrayList([]const u8) = .empty,
foreign_keys: std.ArrayList(ForeignKey) = .empty,
fk_result: ?*db.Result = null,
fk_target: ?[]const u8 = null,
fk_scroll: usize = 0,
fk_field: usize = 0,
fk_detail: bool = false,
/// DELETE statement awaiting confirmation (owned).
confirm_delete: ?[]const u8 = null,

/// Column chooser overlay state (`c` key).
chooser: ?struct { sel: usize = 0, top: usize = 0 } = null,

local_filter: std.ArrayList(u8) = .empty,
sorted_indices: std.ArrayList(usize) = .empty,
local_sort: ?struct { col: usize, desc: bool } = null,

filter_editor: Editor,
editing_filter: bool = false,
editing_cell: bool = false,
cell_null: bool = false,
/// Column and SQL-operator completion while editing the filter.
completion: std.ArrayList(complete.Candidate) = .empty,
completion_sel: usize = 0,
completion_navigated: bool = false,
/// Bytes before the cursor replaced by the chosen candidate.
completion_len: usize = 0,
detail: bool = false,
detail_scroll: usize = 0,
notice: ?[]const u8 = null,

/// Visible rows from the last draw (for paging).
page_rows: usize = 20,

frame_arena: std.heap.ArenaAllocator,

pub fn init(gpa: Allocator, result: *db.Result, owns_result: bool, title: []const u8, browse: ?Browse, database: []const u8, database_color: ?BadgeColor) Allocator.Error!*TableView {
    const tv = try gpa.create(TableView);
    errdefer gpa.destroy(tv);
    const owned_title = try gpa.dupe(u8, title);
    errdefer gpa.free(owned_title);
    const owned_database = try gpa.dupe(u8, database);
    errdefer gpa.free(owned_database);
    tv.* = .{
        .gpa = gpa,
        .result = result,
        .owns_result = owns_result,
        .title = owned_title,
        .browse = browse,
        .result_database = owned_database,
        .result_database_color = database_color,
        .filter_editor = .init(gpa),
        .frame_arena = .init(gpa),
    };
    errdefer {
        tv.view.deinit(gpa);
        tv.widths.deinit(gpa);
        tv.hidden.deinit(gpa);
        tv.visible.deinit(gpa);
        tv.local_filter.deinit(gpa);
        tv.filter_editor.deinit();
        tv.completion.deinit(gpa);
        tv.primary_key.deinit(gpa);
        tv.unique_keys.deinit(gpa);
        tv.frame_arena.deinit();
    }
    if (tv.browse) |*b| {
        b.table = try gpa.dupe(u8, b.table);
        errdefer gpa.free(b.table);
        b.database = try gpa.dupe(u8, b.database);
        errdefer gpa.free(b.database);
        b.filter = try gpa.dupe(u8, b.filter);
        errdefer gpa.free(b.filter);
        if (b.order) |*o| {
            o.column = try gpa.dupe(u8, o.column);
            errdefer gpa.free(o.column);
            try tv.rebuild();
            return tv;
        }
        try tv.rebuild();
        return tv;
    }
    try tv.rebuild();
    return tv;
}

/// Opens the first page of a spooled result. Takes its own reference to `spool`.
pub fn initSpool(gpa: Allocator, spool: *Spool, title: []const u8, database: []const u8, database_color: ?BadgeColor) (Spool.ReadError || Allocator.Error)!*TableView {
    const result = try gpa.create(db.Result);
    errdefer gpa.destroy(result);
    result.* = try spool.readWindow(gpa, 0, spool_page_rows, null, spool_page_bytes);
    errdefer result.deinit();
    const tv = try init(gpa, result, true, title, null, database, database_color);
    tv.spool = spool.retain();
    return tv;
}

pub fn deinit(tv: *TableView) void {
    if (tv.spool) |spool| spool.release();
    tv.clearBrowseRollback();
    if (tv.owns_result) {
        tv.result.deinit();
        tv.gpa.destroy(tv.result);
    }
    if (tv.browse) |b| {
        tv.gpa.free(b.table);
        tv.gpa.free(b.database);
        tv.gpa.free(b.filter);
        if (b.order) |o| tv.gpa.free(o.column);
    }
    tv.gpa.free(tv.title);
    tv.gpa.free(tv.result_database);
    tv.view.deinit(tv.gpa);
    tv.sorted_indices.deinit(tv.gpa);
    tv.spool_history.deinit(tv.gpa);
    tv.widths.deinit(tv.gpa);
    tv.hidden.deinit(tv.gpa);
    tv.visible.deinit(tv.gpa);
    tv.local_filter.deinit(tv.gpa);
    tv.filter_editor.deinit();
    tv.completion.deinit(tv.gpa);
    tv.clearPrimaryKey();
    tv.clearUniqueKeys();
    tv.clearForeignKeys();
    tv.clearForeignResult();
    if (tv.confirm_delete) |sql| tv.gpa.free(sql);
    tv.frame_arena.deinit();
    tv.gpa.destroy(tv);
}

fn clearBrowseRollback(tv: *TableView) void {
    const rb = tv.pending_browse_rollback orelse return;
    if (rb.old_filter) |f| tv.gpa.free(f);
    switch (rb.order_change) {
        .replace => |ord| if (ord) |o| tv.gpa.free(o.column),
        else => {},
    }
    tv.pending_browse_rollback = null;
}

/// Restores browse filter/order/offset/total when a requested reload fails or is rejected.
pub fn revertPendingBrowse(tv: *TableView) void {
    const rb = tv.pending_browse_rollback orelse return;
    tv.pending_browse_rollback = null;
    if (tv.browse) |*b| {
        if (rb.old_filter) |f| {
            tv.gpa.free(b.filter);
            b.filter = f;
        }
        switch (rb.order_change) {
            .unchanged => {},
            .flip_desc => |was_desc| if (b.order) |*o| {
                o.descending = was_desc;
            },
            .replace => |old_order| {
                if (b.order) |o| tv.gpa.free(o.column);
                b.order = old_order;
            },
        }
        b.offset = rb.offset;
        b.total = rb.total;
    } else {
        if (rb.old_filter) |f| tv.gpa.free(f);
        switch (rb.order_change) {
            .replace => |ord| if (ord) |o| tv.gpa.free(o.column),
            else => {},
        }
    }
}

/// Replaces the result after a browse reload.
pub fn setResult(tv: *TableView, result: *db.Result) Allocator.Error!void {
    tv.clearBrowseRollback();
    tv.clearForeignResult();
    if (tv.owns_result) {
        tv.result.deinit();
        tv.gpa.destroy(tv.result);
    }
    tv.sorted_indices.clearRetainingCapacity();
    if (tv.local_sort) |order| if (order.col >= result.columns.len) {
        tv.local_sort = null;
    };
    tv.result = result;
    tv.owns_result = true;
    tv.row = 0;
    tv.top = 0;
    errdefer {
        tv.view.clearRetainingCapacity();
        tv.sorted_indices.clearRetainingCapacity();
        tv.widths.clearRetainingCapacity();
        tv.visible.clearRetainingCapacity();
        tv.hidden.clearRetainingCapacity();
        tv.row = 0;
        tv.top = 0;
        tv.col = 0;
        tv.left = 0;
    }
    // A page reload keeps the same columns, so hidden columns stay hidden;
    // computeWidths() resets them only if the column count changed.
    try tv.computeWidths();
    try tv.rebuild();
    tv.col = @min(tv.col, tv.visible.items.len -| 1);
    if (tv.left > tv.col) tv.left = tv.col;
}

fn rebuild(tv: *TableView) Allocator.Error!void {
    const r = tv.result;
    tv.view.clearRetainingCapacity();
    const needle = tv.local_filter.items;
    const filter = parseLocalFilter(r.columns, needle);
    if (tv.local_sort) |s| {
        if (tv.sorted_indices.items.len != r.rows.len) {
            try tv.sorted_indices.resize(tv.gpa, r.rows.len);
            errdefer tv.sorted_indices.clearRetainingCapacity();
            for (tv.sorted_indices.items, 0..) |*index, i| index.* = i;
            try sortView(tv.gpa, tv.sorted_indices.items, r.rows, s.col, s.desc);
        }
        for (tv.sorted_indices.items) |i| {
            if (needle.len == 0 or filter.matches(r.rows[i])) try tv.view.append(tv.gpa, i);
        }
    } else for (r.rows, 0..) |row, i| {
        if (needle.len == 0 or filter.matches(row)) try tv.view.append(tv.gpa, i);
    }

    // Widths depend only on the data, not on filter/sort: computed in computeWidths.
    if (tv.widths.items.len != r.columns.len) try tv.computeWidths();
    try tv.rebuildVisible();
    tv.row = @min(tv.row, tv.view.items.len -| 1);
}

/// Column widths for the current result; call when the result changes.
fn computeWidths(tv: *TableView) Allocator.Error!void {
    const r = tv.result;
    tv.widths.clearRetainingCapacity();
    for (r.columns, 0..) |name, ci| {
        // Values are capped at 50 columns; the name (plus room for a sort
        // marker) always fits, so column names are never truncated.
        const name_w = render.displayWidth(name) + 4;
        var data_w: usize = 4;
        for (r.rows) |row| {
            const v = if (tv.browse != null) displayValue(r, ci, row[ci]) else row[ci] orelse render.null_text;
            data_w = @max(data_w, cellWidth(v));
            if (data_w >= 50) break;
        }
        const w = @max(name_w, @min(data_w, 50));
        try tv.widths.append(tv.gpa, @intCast(@min(w, std.math.maxInt(u16) / 2)));
    }
    if (tv.hidden.items.len != r.columns.len) {
        try tv.hidden.resize(tv.gpa, r.columns.len);
        @memset(tv.hidden.items, false);
    }
}

fn rebuildVisible(tv: *TableView) Allocator.Error!void {
    try tv.visible.ensureTotalCapacity(tv.gpa, tv.hidden.items.len);
    tv.rebuildVisibleAssumeCapacity();
}

fn rebuildVisibleAssumeCapacity(tv: *TableView) void {
    tv.visible.clearRetainingCapacity();
    for (tv.hidden.items, 0..) |h, i| {
        if (!h) tv.visible.appendAssumeCapacity(i);
    }
    tv.col = @min(tv.col, tv.visible.items.len -| 1);
    tv.left = @min(tv.left, tv.col);
}

/// Index into `result.columns` of the cursor column.
fn curCol(tv: *const TableView) usize {
    if (tv.visible.items.len == 0) return 0;
    return tv.visible.items[tv.col];
}

fn isForeignKeyColumn(tv: *const TableView, ci: usize) bool {
    if (tv.browse == null) return false;
    for (tv.foreign_keys.items) |fk| {
        if (std.mem.eql(u8, fk.source, tv.result.columns[ci])) return true;
    }
    return false;
}

fn hiddenCount(tv: *const TableView) usize {
    return tv.hidden.items.len - tv.visible.items.len;
}

/// Hides or shows column `ci`, keeping at least one column visible.
fn toggleColumn(tv: *TableView, ci: usize) Allocator.Error!?[]const u8 {
    if (!tv.hidden.items[ci] and tv.visible.items.len <= 1) return "at least one column must stay visible";
    const showing = tv.hidden.items[ci];
    if (showing) try tv.visible.ensureTotalCapacity(tv.gpa, tv.hidden.items.len);
    const cursor_col = tv.curCol();
    tv.hidden.items[ci] = !tv.hidden.items[ci];
    tv.rebuildVisibleAssumeCapacity();
    // Keep the cursor on the same column, or the nearest one after it.
    for (tv.visible.items, 0..) |v, pos| {
        if (v >= cursor_col) {
            tv.col = pos;
            break;
        }
    } else tv.col = tv.visible.items.len -| 1;
    if (tv.left > tv.col) tv.left = tv.col;
    return null;
}

fn cellWidth(v: []const u8) usize {
    // Fast path: avoid full grapheme scanning for long values.
    const head = v[0..@min(v.len, 200)];
    return render.displayWidth(head);
}

const LocalFilter = struct {
    column: ?usize,
    text: []const u8,
    exact: bool,

    fn matches(f: LocalFilter, row: []const ?[]const u8) bool {
        if (f.column) |c| return f.cellMatches(row[c]);
        for (row) |v| if (f.cellMatches(v)) return true;
        return false;
    }

    fn cellMatches(f: LocalFilter, v: ?[]const u8) bool {
        const s = v orelse return std.ascii.eqlIgnoreCase(f.text, "null");
        if (f.exact) return std.mem.eql(u8, s, f.text);
        return std.ascii.findIgnoreCase(s, f.text) != null;
    }
};

/// `text` searches all columns; `col:text` one column; `col=value` exact match.
fn parseLocalFilter(columns: []const []const u8, s: []const u8) LocalFilter {
    for ([_]u8{ '=', ':' }) |sep| {
        if (std.mem.indexOfScalar(u8, s, sep)) |i| {
            const name = std.mem.trim(u8, s[0..i], " ");
            for (columns, 0..) |c, ci| {
                if (std.ascii.eqlIgnoreCase(c, name)) {
                    return .{ .column = ci, .text = std.mem.trim(u8, s[i + 1 ..], " "), .exact = sep == '=' };
                }
            }
        }
    }
    return .{ .column = null, .text = s, .exact = false };
}

const SortKey = union(enum) {
    integer: i128,
    number: f64,
    text: []const u8,
    null_value,

    fn init(value: ?[]const u8) SortKey {
        const text = value orelse return .null_value;
        if (std.fmt.parseInt(i128, text, 10)) |n| return .{ .integer = n } else |_| {}
        if (std.fmt.parseFloat(f64, text)) |n| {
            if (std.math.isFinite(n)) return .{ .number = n };
        } else |_| {}
        return .{ .text = text };
    }

    fn order(a: SortKey, b: SortKey) std.math.Order {
        return switch (a) {
            .null_value => if (b == .null_value) .eq else .gt,
            .text => |x| switch (b) {
                .null_value => .lt,
                .text => |y| std.mem.order(u8, x, y),
                else => .gt,
            },
            .integer => |x| switch (b) {
                .integer => |y| std.math.order(x, y),
                .number => |y| integerFloatOrder(x, y),
                else => .lt,
            },
            .number => |x| switch (b) {
                .integer => |y| integerFloatOrder(y, x).invert(),
                .number => |y| std.math.order(x, y),
                else => .lt,
            },
        };
    }
};

fn integerFloatOrder(integer: i128, number: f64) std.math.Order {
    if (number >= 0x1p127) return .lt;
    if (number < -0x1p127) return .gt;
    const whole: i128 = @intFromFloat(number);
    const ord = std.math.order(integer, whole);
    if (ord != .eq) return ord;
    return std.math.order(@as(f64, 0), number - @trunc(number));
}

test "cached sort keys preserve bigint precision and order mixed values consistently" {
    const rows: []const []const ?[]const u8 = &.{
        &.{"9007199254740993"},    &.{"9007199254740992"},
        &.{"9223372036854775807"}, &.{"-9223372036854775808"},
        &.{"0.5"},                 &.{"0"},
        &.{"text"},                &.{null},
    };
    var view = [_]usize{ 0, 1, 2, 3, 4, 5, 6, 7 };
    try sortView(std.testing.allocator, &view, rows, 0, false);
    try std.testing.expectEqualSlices(usize, &.{ 3, 5, 4, 1, 0, 2, 6, 7 }, &view);
    try sortView(std.testing.allocator, &view, rows, 0, true);
    try std.testing.expectEqualSlices(usize, &.{ 7, 6, 2, 0, 1, 4, 5, 3 }, &view);
    try std.testing.expectEqual(std.math.Order.gt, SortKey.init("9007199254740993").order(SortKey.init("9007199254740992.0")));
    try std.testing.expectEqual(std.math.Order.gt, SortKey.init("0").order(SortKey.init("-0.5")));
    try std.testing.expectEqual(std.math.Order.lt, integerFloatOrder(std.math.maxInt(i128), 0x1p127));
    try std.testing.expectEqual(std.math.Order.eq, integerFloatOrder(std.math.minInt(i128), -0x1p127));
}

fn sortView(gpa: Allocator, view: []usize, rows: []const []const ?[]const u8, col: usize, desc: bool) !void {
    const Item = struct {
        index: usize,
        key: SortKey,
        fn lessThan(reverse: bool, a: @This(), b: @This()) bool {
            const ord = a.key.order(b.key);
            return if (reverse) ord == .gt else ord == .lt;
        }
    };
    const items = try gpa.alloc(Item, view.len);
    defer gpa.free(items);
    for (items, view) |*item, index| item.* = .{ .index = index, .key = .init(rows[index][col]) };
    std.sort.block(Item, items, desc, Item.lessThan);
    for (view, items) |*index, item| index.* = item.index;
}

fn browseCellStyle(value: ?[]const u8, foreign_key: bool, primary_key: bool, unique_key: bool) vaxis.Style {
    if (value == null) return .{ .italic = true };
    if (foreign_key) return .{ .fg = theme.fk_color, .bold = true };
    if (primary_key) return .{ .fg = theme.warn_color, .bold = true };
    if (unique_key) return .{ .fg = .{ .index = 5 }, .bold = true };
    return .{};
}

test "browse colors only key values" {
    const testing = std.testing;
    try testing.expect(!std.meta.eql(theme.fk_color, theme.accent));
    try testing.expectEqual(vaxis.Style{ .italic = true }, browseCellStyle(null, false, false, false));
    try testing.expectEqual(vaxis.Style{}, browseCellStyle("123", false, false, false));
    try testing.expectEqual(vaxis.Style{}, browseCellStyle("true", false, false, false));
    try testing.expectEqual(vaxis.Style{ .fg = theme.fk_color, .bold = true }, browseCellStyle("1", true, false, false));
    try testing.expectEqual(vaxis.Style{ .fg = theme.warn_color, .bold = true }, browseCellStyle("1", false, true, false));
    try testing.expectEqual(vaxis.Style{ .fg = .{ .index = 5 }, .bold = true }, browseCellStyle("1", false, false, true));
}

fn currentValue(tv: *const TableView) ?[]const u8 {
    if (tv.fk_detail) {
        const r = tv.fk_result orelse return null;
        if (r.rows.len == 0 or r.columns.len == 0) return null;
        return r.rows[0][tv.fk_field];
    }
    if (tv.view.items.len == 0 or tv.result.columns.len == 0) return null;
    return tv.result.rows[tv.view.items[tv.row]][tv.curCol()];
}

/// Scrolls the active TableView surface (chooser, detail, FK preview, or grid)
/// without moving selection unexpectedly when scrolling the grid viewport.
pub fn scrollWheel(tv: *TableView, vertical: isize, horizontal: isize) bool {
    if (tv.editing_cell) return false;
    if (tv.chooser) |*ch| {
        const n = tv.result.columns.len;
        if (n == 0 or vertical == 0) return false;
        const before = ch.sel;
        if (vertical < 0) {
            ch.sel -|= @intCast(-vertical);
        } else {
            ch.sel = @min(ch.sel + @as(usize, @intCast(vertical)), n - 1);
        }
        return ch.sel != before;
    }
    if (tv.detail) {
        if (vertical == 0) return false;
        const before = tv.detail_scroll;
        if (vertical < 0) {
            tv.detail_scroll -|= @intCast(-vertical);
        } else {
            tv.detail_scroll +|= @intCast(vertical);
        }
        return tv.detail_scroll != before;
    }
    if (tv.fk_result) |r| {
        const n = r.columns.len;
        if (n == 0 or vertical == 0) return false;
        const before = tv.fk_field;
        if (vertical < 0) {
            tv.fk_field -|= @intCast(-vertical);
        } else {
            tv.fk_field = @min(tv.fk_field + @as(usize, @intCast(vertical)), n - 1);
        }
        return tv.fk_field != before;
    }

    var changed = false;
    if (vertical != 0 and tv.view.items.len > 0) {
        const max_top = tv.view.items.len -| tv.page_rows;
        const old_top = tv.top;
        const old_row = tv.row;
        if (vertical < 0) {
            tv.top -|= @intCast(-vertical);
        } else {
            tv.top = @min(tv.top + @as(usize, @intCast(vertical)), max_top);
        }
        if (tv.top == old_top) {
            // Already at top/bottom edge: move selection to edge.
            if (vertical < 0) tv.row -|= @intCast(-vertical) else tv.row = @min(tv.row + @as(usize, @intCast(vertical)), tv.view.items.len - 1);
        } else {
            // Keep selection inside the visible viewport.
            const max_vis = @min(tv.top + tv.page_rows -| 1, tv.view.items.len - 1);
            if (tv.row < tv.top) tv.row = tv.top;
            if (tv.row > max_vis) tv.row = max_vis;
        }
        changed = changed or tv.top != old_top or tv.row != old_row;
    }
    if (horizontal != 0 and tv.visible.items.len > 0) {
        const old_col = tv.col;
        if (horizontal < 0) {
            tv.col -|= @intCast(-horizontal);
        } else {
            tv.col = @min(tv.col + @as(usize, @intCast(horizontal)), tv.visible.items.len - 1);
        }
        changed = changed or tv.col != old_col;
    }
    return changed;
}

pub fn handleKey(tv: *TableView, key: vaxis.Key) Allocator.Error!Action {
    tv.notice = null;
    if (tv.editing_filter or tv.editing_cell) return tv.handleFilterKey(key);
    if (tv.chooser != null) return tv.handleChooserKey(key);
    if (tv.confirm_delete) |sql| {
        // Only an explicit "y" deletes; any other key cancels.
        tv.confirm_delete = null;
        if (key.matches('y', .{}) or key.matches('Y', .{})) return .{ .delete_row = sql };
        tv.gpa.free(sql);
        tv.notice = "delete canceled";
        return .none;
    }
    if (tv.detail) {
        if (key.matchesAny(&.{ vaxis.Key.escape, vaxis.Key.enter, 'q' }, .{})) {
            tv.detail = false;
            tv.fk_detail = false;
        } else if (key.matchesAny(&.{ vaxis.Key.down, 'j' }, .{})) {
            tv.detail_scroll += 1;
        } else if (key.matchesAny(&.{ vaxis.Key.up, 'k' }, .{})) {
            tv.detail_scroll -|= 1;
        } else if (key.matches('y', .{})) {
            return .{ .copy = tv.currentValue() orelse "" };
        } else if (key.matchesAny(&.{ 'e', vaxis.Key.f2 }, .{})) {
            return tv.requestEdit();
        }
        return .none;
    }
    if (tv.fk_result != null) {
        const r = tv.fk_result.?;
        if (key.matchesAny(&.{ vaxis.Key.down, 'j', 'J' }, .{}) or key.matches('j', .{ .shift = true })) {
            tv.fk_field = @min(tv.fk_field + 1, r.columns.len -| 1);
            return .none;
        }
        if (key.matchesAny(&.{ vaxis.Key.up, 'k', 'K' }, .{}) or key.matches('k', .{ .shift = true })) {
            tv.fk_field -|= 1;
            return .none;
        }
        if (key.matches(vaxis.Key.enter, .{}) and r.rows.len > 0 and r.columns.len > 0) {
            tv.detail = true;
            tv.fk_detail = true;
            tv.detail_scroll = 0;
            return .none;
        }
        if (key.matches('y', .{}) and r.rows.len > 0 and r.columns.len > 0)
            return .{ .copy = r.rows[0][tv.fk_field] orelse "" };
        if (key.matchesAny(&.{ 'f', 'q', vaxis.Key.escape }, .{})) tv.clearForeignResult();
        return .none;
    }

    const nrows = tv.view.items.len;
    const ncols = tv.visible.items.len;
    if (key.matchesAny(&.{ vaxis.Key.escape, 'q' }, .{}) or key.matches('c', .{ .ctrl = true })) return .close;
    if (key.matchesAny(&.{ vaxis.Key.down, 'j' }, .{})) {
        if (tv.row + 1 < nrows) tv.row += 1 else return tv.nextPage();
    } else if (key.matchesAny(&.{ vaxis.Key.up, 'k' }, .{})) {
        if (tv.row > 0) tv.row -= 1 else if (tv.spool != null) return tv.prevPage(true);
    } else if (key.matchesAny(&.{ vaxis.Key.right, 'l', vaxis.Key.tab }, .{})) {
        if (tv.col + 1 < ncols) tv.col += 1;
    } else if (key.matchesAny(&.{ vaxis.Key.left, 'h' }, .{}) or key.matches(vaxis.Key.tab, .{ .shift = true })) {
        if (tv.col > 0) tv.col -= 1;
    } else if (key.matches(vaxis.Key.page_down, .{}) or key.matches('f', .{ .ctrl = true }) or key.matches(' ', .{})) {
        if (tv.row + 1 >= nrows) return tv.nextPage();
        tv.row = @min(tv.row + tv.page_rows, nrows -| 1);
    } else if (key.matches(vaxis.Key.page_up, .{}) or key.matches('b', .{ .ctrl = true })) {
        tv.row -|= tv.page_rows;
    } else if (key.matches('d', .{ .ctrl = true })) {
        tv.row = @min(tv.row + tv.page_rows / 2, nrows -| 1);
    } else if (key.matches('u', .{ .ctrl = true })) {
        tv.row -|= tv.page_rows / 2;
    } else if (key.matchesAny(&.{ vaxis.Key.home, 'g' }, .{})) {
        tv.row = 0;
    } else if (key.matchesAny(&.{ vaxis.Key.end, 'G' }, .{}) or key.matches('g', .{ .shift = true })) {
        tv.row = nrows -| 1;
    } else if (key.matches('0', .{}) or key.matches('^', .{})) {
        tv.col = 0;
    } else if (key.matches('$', .{})) {
        tv.col = ncols -| 1;
    } else if (key.matches(vaxis.Key.enter, .{}) or key.matches('v', .{})) {
        if (nrows > 0) {
            tv.detail = true;
            tv.detail_scroll = 0;
        }
    } else if (key.matches(vaxis.Key.f2, .{})) {
        return tv.requestEdit();
    } else if (key.matches('/', .{}) or (tv.browse == null and key.matches('f', .{}))) {
        tv.editing_filter = true;
        const current = if (tv.browse) |b| b.filter else tv.local_filter.items;
        try tv.filter_editor.setText(current);
        tv.completion.clearRetainingCapacity();
    } else if (key.matches('f', .{})) {
        return tv.followForeignKey();
    } else if (key.matches('d', .{}) or key.matches(vaxis.Key.delete, .{})) {
        return tv.requestDelete();
    } else if (key.matches('s', .{})) {
        return tv.toggleSort();
    } else if (key.matches('c', .{})) {
        if (tv.result.columns.len > 0) tv.chooser = .{ .sel = tv.curCol() };
    } else if (key.matches('x', .{})) {
        if (tv.result.columns.len > 0) {
            if (try tv.toggleColumn(tv.curCol())) |msg| return .{ .notice = msg };
        }
    } else if (key.matches('n', .{}) or key.matches(']', .{})) {
        return tv.nextPage();
    } else if (key.matches('p', .{}) or key.matches('[', .{})) {
        return tv.prevPage(false);
    } else if (key.matches('r', .{}) or key.matches(vaxis.Key.f5, .{})) {
        if (tv.spool != null) return tv.loadSpoolPage(tv.spool_offset, false);
        if (tv.browse) |*b| {
            if (tv.pending_browse_rollback == null) tv.pending_browse_rollback = .{ .offset = b.offset, .total = b.total };
            b.total = null;
            return .reload;
        }
    } else if (key.matches('t', .{})) {
        if (tv.browse != null) return .count;
    } else if (key.matches('w', .{})) {
        if (tv.browse != null) return .describe;
    } else if (key.matches('y', .{})) {
        return .{ .copy = tv.currentValue() orelse "" };
    } else if (key.matches('Y', .{}) or key.matches('y', .{ .shift = true })) {
        return .{ .copy = try tv.rowAsTsv() };
    }
    return .none;
}

fn handleFilterKey(tv: *TableView, key: vaxis.Key) Allocator.Error!Action {
    const e = &tv.filter_editor;
    if (tv.editing_cell) {
        if (key.matches(vaxis.Key.escape, .{}) or key.matches('c', .{ .ctrl = true })) {
            tv.editing_cell = false;
            return .none;
        }
        if (key.matches(vaxis.Key.enter, .{})) return tv.saveCell();
        if (key.matches('n', .{ .ctrl = true })) {
            tv.cell_null = !tv.cell_null;
            if (tv.cell_null) e.clear();
            return .none;
        }
        if (key.matches('j', .{ .ctrl = true }) or key.matches(vaxis.Key.tab, .{})) {
            try e.insert(if (key.codepoint == vaxis.Key.tab) "\t" else "\n");
            tv.cell_null = false;
            return .none;
        }
        if (key.matches(vaxis.Key.up, .{})) {
            e.up();
            return .none;
        }
        if (key.matches(vaxis.Key.down, .{})) {
            e.down();
            return .none;
        }
    }
    if (tv.completion.items.len > 0) {
        const n = tv.completion.items.len;
        if (key.matches(vaxis.Key.down, .{}) or key.matches('n', .{ .ctrl = true })) {
            tv.completion_sel = (tv.completion_sel + 1) % n;
            tv.completion_navigated = true;
            return .none;
        }
        if (key.matches(vaxis.Key.up, .{}) or key.matches('p', .{ .ctrl = true })) {
            tv.completion_sel = (tv.completion_sel + n - 1) % n;
            tv.completion_navigated = true;
            return .none;
        }
        if (key.matches(vaxis.Key.tab, .{}) or key.matches(vaxis.Key.enter, .{})) {
            const word = std.mem.trim(u8, e.text()[e.cursor - tv.completion_len .. e.cursor], "\"`");
            const exact = for (tv.completion.items) |candidate| {
                if (std.ascii.eqlIgnoreCase(candidate.text, word)) break true;
            } else false;
            if (key.matches(vaxis.Key.enter, .{}) and exact and !tv.completion_navigated) {
                tv.completion.clearRetainingCapacity();
            } else {
                try tv.acceptCompletion();
                return .none;
            }
        }
        if (key.matches(vaxis.Key.escape, .{})) {
            tv.completion.clearRetainingCapacity();
            return .none;
        }
    }
    defer tv.updateCompletion() catch {};
    if (key.matches(vaxis.Key.escape, .{}) or key.matches('c', .{ .ctrl = true })) {
        tv.editing_filter = false;
    } else if (key.matches(vaxis.Key.enter, .{})) {
        tv.editing_filter = false;
        const text = std.mem.trim(u8, e.text(), " \t");
        if (tv.browse) |*b| {
            const filter = try tv.gpa.dupe(u8, text);
            if (tv.pending_browse_rollback == null) {
                tv.pending_browse_rollback = .{
                    .old_filter = b.filter,
                    .offset = b.offset,
                    .total = b.total,
                };
            } else {
                tv.gpa.free(b.filter);
            }
            b.filter = filter;
            b.offset = 0;
            b.total = null;
            return .reload;
        }
        tv.local_filter.clearRetainingCapacity();
        try tv.local_filter.appendSlice(tv.gpa, text);
        tv.row = 0;
        tv.top = 0;
        try tv.rebuild();
    } else if (key.matches(vaxis.Key.backspace, .{}) or key.matches('h', .{ .ctrl = true })) {
        e.backspace();
    } else if (key.matches(vaxis.Key.backspace, .{ .alt = true }) or key.matches('w', .{ .ctrl = true })) {
        e.deleteWordLeft();
    } else if (key.matches(vaxis.Key.backspace, .{ .super = true }) or key.matches('u', .{ .ctrl = true })) {
        e.killToLineStart();
    } else if (key.matches('k', .{ .ctrl = true })) {
        e.killToLineEnd();
    } else if (key.matches(vaxis.Key.delete, .{})) {
        e.deleteForward();
    } else if (key.matches(vaxis.Key.left, .{ .alt = true }) or key.matches('b', .{ .alt = true }) or key.matches(vaxis.Key.left, .{ .ctrl = true })) {
        e.wordLeft();
    } else if (key.matches(vaxis.Key.right, .{ .alt = true }) or key.matches('f', .{ .alt = true }) or key.matches(vaxis.Key.right, .{ .ctrl = true })) {
        e.wordRight();
    } else if (key.matches(vaxis.Key.left, .{ .super = true }) or key.matches(vaxis.Key.home, .{}) or key.matches('a', .{ .ctrl = true })) {
        e.home();
    } else if (key.matches(vaxis.Key.right, .{ .super = true }) or key.matches(vaxis.Key.end, .{}) or key.matches('e', .{ .ctrl = true })) {
        e.end();
    } else if (key.matches(vaxis.Key.left, .{}) or key.matches('b', .{ .ctrl = true })) {
        e.left();
    } else if (key.matches(vaxis.Key.right, .{}) or key.matches('f', .{ .ctrl = true })) {
        e.right();
    } else if (key.text) |t| {
        if (!key.mods.ctrl and !key.mods.super and !(key.mods.alt and t.len == 1)) {
            try e.insert(t);
            if (tv.editing_cell) tv.cell_null = false;
        }
    }
    return .none;
}

pub fn insertEditorPaste(tv: *TableView, text: []const u8) Allocator.Error!void {
    if (tv.editing_cell) {
        try tv.filter_editor.insert(text);
        tv.cell_null = false;
    } else {
        try tv.filter_editor.insertPaste(text);
        tv.completion.clearRetainingCapacity();
    }
}

fn handleChooserKey(tv: *TableView, key: vaxis.Key) Allocator.Error!Action {
    const ch = &tv.chooser.?;
    const n = tv.result.columns.len;
    if (key.matchesAny(&.{ vaxis.Key.escape, 'q', 'c' }, .{}) or key.matches('c', .{ .ctrl = true })) {
        tv.chooser = null;
    } else if (key.matches(vaxis.Key.enter, .{})) {
        const selected = ch.sel;
        if (tv.hidden.items[selected]) {
            try tv.visible.ensureTotalCapacity(tv.gpa, tv.hidden.items.len);
            tv.hidden.items[selected] = false;
            tv.rebuildVisibleAssumeCapacity();
        }
        for (tv.visible.items, 0..) |ci, i| {
            if (ci == selected) {
                tv.col = i;
                tv.left = i;
                break;
            }
        }
        tv.chooser = null;
    } else if (key.matchesAny(&.{ vaxis.Key.down, 'j' }, .{})) {
        if (ch.sel + 1 < n) ch.sel += 1;
    } else if (key.matchesAny(&.{ vaxis.Key.up, 'k' }, .{})) {
        ch.sel -|= 1;
    } else if (key.matchesAny(&.{ vaxis.Key.page_down, vaxis.Key.end, 'G' }, .{})) {
        ch.sel = if (key.codepoint == vaxis.Key.page_down) @min(ch.sel + 10, n - 1) else n - 1;
    } else if (key.matchesAny(&.{ vaxis.Key.page_up, vaxis.Key.home, 'g' }, .{})) {
        ch.sel = if (key.codepoint == vaxis.Key.page_up) ch.sel -| 10 else 0;
    } else if (key.matchesAny(&.{ ' ', 'x' }, .{})) {
        if (try tv.toggleColumn(ch.sel)) |msg| return .{ .notice = msg };
    } else if (key.matches('a', .{})) {
        // show all
        try tv.visible.ensureTotalCapacity(tv.gpa, tv.hidden.items.len);
        @memset(tv.hidden.items, false);
        tv.rebuildVisibleAssumeCapacity();
    } else if (key.matches('o', .{})) {
        // only this column
        try tv.visible.ensureTotalCapacity(tv.gpa, 1);
        @memset(tv.hidden.items, true);
        tv.hidden.items[ch.sel] = false;
        tv.rebuildVisibleAssumeCapacity();
        tv.col = 0;
        tv.left = 0;
    }
    return .none;
}

const max_completions = 8;

fn filterLabel(tv: *const TableView) []const u8 {
    return if (tv.browse != null) " WHERE " else " filter ";
}

fn dialect(tv: *const TableView) lexer.Dialect {
    const b = tv.browse orelse return .postgres;
    return switch (b.kind) {
        .postgres => .postgres,
        .mysql, .clickhouse => .mysql,
        .sqlite => .sqlite,
    };
}

/// The identifier being typed before the cursor (with an opening quote, if any),
/// or null when the cursor is inside a string literal or comment.
fn completionWord(tv: *const TableView) ?[]const u8 {
    const e = &tv.filter_editor;
    const before = e.text()[0..e.cursor];
    var start = before.len;
    while (start > 0 and lexer.isIdentChar(before[start - 1])) start -= 1;
    if (start > 0 and (before[start - 1] == '"' or before[start - 1] == '`')) start -= 1;
    const word = before[start..];
    if (word.len == 0) return null;
    // Only complete outside of strings/comments: the token ending at the
    // cursor must be an identifier, keyword or quoted identifier.
    var it: lexer.Iterator = .initDialect(before, tv.dialect());
    var last: ?lexer.Token = null;
    while (it.next()) |t| last = t;
    const t = last orelse return null;
    if (t.end != before.len) return null;
    return switch (t.tag) {
        .identifier, .keyword, .builtin, .quoted_identifier => word,
        else => null,
    };
}

/// Recomputes column or SQL-operator suggestions before the cursor.
fn updateCompletion(tv: *TableView) Allocator.Error!void {
    tv.completion.clearRetainingCapacity();
    tv.completion_sel = 0;
    tv.completion_navigated = false;
    if (!tv.editing_filter) return;
    if (tv.browse) |b| {
        if (complete.operatorPrefixDialect(tv.filter_editor.text(), tv.filter_editor.cursor, true, tv.dialect())) |prefix| {
            tv.completion_len = prefix.len;
            for (complete.operators(b.kind)) |candidate| {
                if (tv.completion.items.len >= max_completions) return;
                if (!std.ascii.startsWithIgnoreCase(candidate.text, prefix)) continue;
                try tv.completion.append(tv.gpa, candidate);
            }
            return;
        }
    }
    const word = tv.completionWord() orelse return;
    tv.completion_len = word.len;
    const needle = std.mem.trimStart(u8, word, "\"`");
    if (needle.len == 0) return;
    const cols = tv.result.columns;
    // Exact names first, then prefixes and substrings; hidden columns are skipped.
    const Match = enum { exact, prefix, substring };
    for ([_]Match{ .exact, .prefix, .substring }) |pass| {
        for (tv.visible.items) |ci| {
            if (tv.completion.items.len >= max_completions) return;
            const name = cols[ci];
            const is_prefix = std.ascii.startsWithIgnoreCase(name, needle);
            const match: Match = if (std.ascii.eqlIgnoreCase(name, needle)) .exact else if (is_prefix) .prefix else .substring;
            if (match != pass) continue;
            if (match == .substring and std.ascii.findIgnoreCase(name, needle) == null) continue;
            try tv.completion.append(tv.gpa, .{ .text = name, .kind = .column });
        }
    }
}

fn acceptCompletion(tv: *TableView) Allocator.Error!void {
    const candidate = tv.completion.items[tv.completion_sel];
    const a = tv.frame_arena.allocator();
    var text = candidate.text;
    var cursor_back: usize = 0;
    if (candidate.kind == .column) text = if (tv.browse) |b| try quoteIfNeeded(a, b.kind, text) else text;
    if (candidate.kind == .operator) {
        const snippet = complete.operatorSnippet(text);
        text = try std.mem.concat(a, u8, &.{ text, snippet.suffix });
        cursor_back = snippet.cursor_back;
    }
    try tv.filter_editor.replaceBeforeCursorAndMove(tv.completion_len, text, cursor_back);
    tv.completion.clearRetainingCapacity();
}

/// Plain lowercase identifiers stay as-is; anything else is quoted for the dialect.
fn quoteIfNeeded(a: Allocator, kind: Kind, name: []const u8) Allocator.Error![]const u8 {
    var plain = name.len > 0 and !std.ascii.isDigit(name[0]) and !lexer.isKeyword(name);
    for (name) |c| {
        const ok = if (kind == .mysql or kind == .clickhouse) std.ascii.isAlphanumeric(c) or c == '_' else std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_';
        if (!ok) plain = false;
    }
    return if (plain) name else schema.quoteIdent(a, kind, name);
}

fn drawCompletion(tv: *TableView, win: vaxis.Window, input_row: u16) void {
    const items = tv.completion.items;
    if (items.len == 0 or input_row < items.len) return;
    const e = &tv.filter_editor;
    const word_start = e.cursor - tv.completion_len;
    const x_raw = render.displayWidth(tv.filterLabel()) + render.displayWidth(e.text()[0..word_start]);
    var name_w: usize = 0;
    for (items) |candidate| name_w = @max(name_w, render.displayWidth(candidate.text));
    const w: u16 = @intCast(@min(name_w + 4, @as(usize, win.width)));
    const x: u16 = @intCast(@min(x_raw, @as(usize, win.width -| w)));
    const pop = win.child(.{
        .x_off = x,
        .y_off = @intCast(input_row - items.len),
        .width = w,
        .height = @intCast(items.len),
    });
    pop.fill(.{ .char = .{ .grapheme = " ", .width = 1 } });
    for (items, 0..) |candidate, i| {
        const sel = i == tv.completion_sel;
        const style: vaxis.Style = if (sel) theme.popup_selected else .{};
        if (sel) {
            var cx: u16 = 0;
            while (cx < pop.width) : (cx += 1) pop.writeCell(cx, @intCast(i), .{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
        }
        const icon: []const u8 = if (candidate.kind == .operator) "=" else "c";
        _ = pop.print(&.{
            .{ .text = " ", .style = style },
            .{ .text = icon, .style = if (sel) style else theme.dim },
            .{ .text = " ", .style = style },
            .{ .text = render.fitWidth(candidate.text, w -| 4).text, .style = .{ .reverse = sel, .bold = sel } },
        }, .{ .row_offset = @intCast(i), .wrap = .none });
    }
}

pub fn setPrimaryKey(tv: *TableView, columns: []const []const u8) Allocator.Error!void {
    tv.clearPrimaryKey();
    errdefer tv.clearPrimaryKey();
    for (columns) |c| {
        const copy = try tv.gpa.dupe(u8, c);
        errdefer tv.gpa.free(copy);
        try tv.primary_key.append(tv.gpa, copy);
    }
}

fn clearPrimaryKey(tv: *TableView) void {
    for (tv.primary_key.items) |c| tv.gpa.free(c);
    tv.primary_key.clearRetainingCapacity();
    tv.primary_key.deinit(tv.gpa);
    tv.primary_key = .empty;
}

pub fn setUniqueKeys(tv: *TableView, columns: []const []const u8) Allocator.Error!void {
    tv.clearUniqueKeys();
    errdefer tv.clearUniqueKeys();
    for (columns) |c| {
        const copy = try tv.gpa.dupe(u8, c);
        errdefer tv.gpa.free(copy);
        try tv.unique_keys.append(tv.gpa, copy);
    }
}

fn clearUniqueKeys(tv: *TableView) void {
    for (tv.unique_keys.items) |c| tv.gpa.free(c);
    tv.unique_keys.deinit(tv.gpa);
    tv.unique_keys = .empty;
}

fn hasColumn(columns: []const []const u8, name: []const u8) bool {
    for (columns) |column| if (std.mem.eql(u8, column, name)) return true;
    return false;
}

fn keyMarkers(tv: *const TableView, ci: usize) []const u8 {
    if (tv.browse == null) return "";
    const name = tv.result.columns[ci];
    const pk = hasColumn(tv.primary_key.items, name);
    const uq = hasColumn(tv.unique_keys.items, name);
    const fk = tv.isForeignKeyColumn(ci);
    if (pk and uq and fk) return " PK UQ ↗";
    if (pk and uq) return " PK UQ";
    if (pk and fk) return " PK ↗";
    if (uq and fk) return " UQ ↗";
    if (pk) return " PK";
    if (uq) return " UQ";
    return if (fk) " ↗" else "";
}

pub fn fitKeyMarkers(tv: *TableView) void {
    for (tv.result.columns, 0..) |name, ci| {
        const width = render.displayWidth(name) + render.displayWidth(tv.keyMarkers(ci)) + 4;
        tv.widths.items[ci] = @max(tv.widths.items[ci], @as(u16, @intCast(@min(width, std.math.maxInt(u16) / 2))));
    }
}

pub fn setForeignKeys(tv: *TableView, result: db.Result) Allocator.Error!void {
    tv.clearForeignKeys();
    errdefer tv.clearForeignKeys();
    for (result.rows) |row| {
        if (row.len < 5 or row[0] == null or row[1] == null or row[3] == null or row[4] == null) continue;
        const fields = [_][]const u8{ row[0].?, row[1].?, row[2] orelse "", row[3].?, row[4].? };
        var owned: [5][]const u8 = undefined;
        var n: usize = 0;
        errdefer for (owned[0..n]) |v| tv.gpa.free(v);
        for (fields, 0..) |v, i| {
            owned[i] = try tv.gpa.dupe(u8, v);
            n += 1;
        }
        try tv.foreign_keys.append(tv.gpa, .{
            .id = owned[0],
            .source = owned[1],
            .target_schema = owned[2],
            .target_table = owned[3],
            .target_column = owned[4],
        });
    }
}

fn clearForeignKeys(tv: *TableView) void {
    for (tv.foreign_keys.items) |fk| {
        tv.gpa.free(fk.id);
        tv.gpa.free(fk.source);
        tv.gpa.free(fk.target_schema);
        tv.gpa.free(fk.target_table);
        tv.gpa.free(fk.target_column);
    }
    tv.foreign_keys.deinit(tv.gpa);
    tv.foreign_keys = .empty;
}

pub fn setForeignResult(tv: *TableView, result: *db.Result) void {
    const target = tv.fk_target;
    tv.clearForeignResult();
    tv.fk_result = result;
    tv.fk_target = target;
}

fn clearForeignResult(tv: *TableView) void {
    if (tv.fk_result) |r| {
        r.deinit();
        tv.gpa.destroy(r);
    }
    tv.fk_result = null;
    tv.fk_target = null;
    tv.fk_scroll = 0;
    tv.fk_field = 0;
    tv.fk_detail = false;
}

fn followForeignKey(tv: *TableView) Allocator.Error!Action {
    const b = tv.browse orelse return .{ .notice = "foreign keys work in /browse" };
    if (tv.view.items.len == 0) return .{ .notice = "no row selected" };
    const col_name = tv.result.columns[tv.curCol()];
    const selected = for (tv.foreign_keys.items) |fk| {
        if (std.mem.eql(u8, fk.source, col_name)) break fk;
    } else return .{ .notice = "this column is not a foreign key" };
    const a = tv.frame_arena.allocator();
    const row = tv.result.rows[tv.view.items[tv.row]];
    var cols: std.ArrayList([]const u8) = .empty;
    var vals: std.ArrayList([]const u8) = .empty;
    for (tv.foreign_keys.items) |fk| {
        if (!std.mem.eql(u8, fk.id, selected.id)) continue;
        const ci = for (tv.result.columns, 0..) |name, i| {
            if (std.mem.eql(u8, name, fk.source)) break i;
        } else return .{ .notice = "foreign key column is missing from the result" };
        const value = row[ci] orelse return .{ .notice = "foreign key is NULL" };
        try cols.append(a, fk.target_column);
        try vals.append(a, value);
    }
    const target = if (selected.target_schema.len > 0)
        try std.fmt.allocPrint(a, "{s}.{s}", .{ try schema.quoteIdent(a, b.kind, selected.target_schema), try schema.quoteIdent(a, b.kind, selected.target_table) })
    else
        try schema.quoteIdent(a, b.kind, selected.target_table);
    const sql = try schema.foreignRowSql(a, b.kind, target, cols.items, vals.items);
    tv.fk_target = selected.target_table;
    return .{ .follow_fk = try tv.gpa.dupe(u8, sql) };
}

/// Prepares `DELETE … WHERE <primary key> = <values>` for the current row and
/// asks for confirmation. Without a primary key nothing is offered, because
/// the row could not be identified unambiguously.
fn requestDelete(tv: *TableView) Allocator.Error!Action {
    const b = tv.browse orelse return .{ .notice = "row delete works in /browse" };
    // ClickHouse has no cheap point deletes (mutations rewrite data parts), so
    // deleting single rows from the viewer is not offered.
    if (b.kind == .clickhouse) return .{ .notice = "row delete is not available for ClickHouse" };
    if (b.access == .read_only) return .{ .notice = "read-only connection — row delete is disabled" };
    if (tv.view.items.len == 0) return .{ .notice = "no row to delete" };
    if (tv.primary_key.items.len == 0) return .{ .notice = "table has no primary key — delete with an SQL statement" };
    const row = tv.result.rows[tv.view.items[tv.row]];
    const a = tv.frame_arena.allocator();
    const values = try a.alloc(?[]const u8, tv.primary_key.items.len);
    for (tv.primary_key.items, values) |pk, *v| {
        const ci = for (tv.result.columns, 0..) |c, i| {
            if (std.mem.eql(u8, c, pk)) break i;
        } else return .{ .notice = "primary key column is not in the result — cannot delete" };
        v.* = row[ci];
    }
    const sql = try schema.deleteRowSql(a, b.kind, b.table, tv.primary_key.items, values);
    tv.confirm_delete = try tv.gpa.dupe(u8, sql);
    return .none;
}

fn sqliteType(tv: *const TableView, ci: usize) ?db.SqliteType {
    const index = tv.view.items[tv.row] * tv.result.columns.len + ci;
    if (index >= tv.result.sqlite_types.len) return null;
    return tv.result.sqlite_types[index];
}

fn editBlocked(tv: *const TableView) ?[]const u8 {
    const b = tv.browse orelse return "cell editing works in /browse";
    if (b.access != .full) return "cell editing requires full access";
    if (b.kind == .clickhouse) return "cell editing is not available for ClickHouse";
    if (tv.fk_detail) return "open the referenced table in /browse to edit it";
    if (tv.view.items.len == 0) return "no row to edit";
    if (tv.primary_key.items.len == 0) return "table has no primary key — edit with SQL";
    const row = tv.result.rows[tv.view.items[tv.row]];
    for (tv.primary_key.items) |pk| {
        const ci = for (tv.result.columns, 0..) |name, i| {
            if (std.mem.eql(u8, name, pk)) break i;
        } else return "primary key column is missing from the result";
        const key = row[ci] orelse return "primary key contains NULL — edit with SQL";
        if (b.kind == .mysql and !std.unicode.utf8ValidateSlice(key)) return "binary primary key — edit with SQL";
        if (b.kind == .sqlite) {
            const storage = tv.sqliteType(ci) orelse return "primary key type is unknown — reload the page";
            if (storage != .integer and storage != .text) return "primary key is not losslessly represented — edit with SQL";
        }
    }
    if (b.kind == .sqlite and tv.sqliteType(tv.curCol()) == .blob) return "binary cell — edit with SQL";
    if (tv.currentValue()) |value| {
        if (!std.unicode.utf8ValidateSlice(value)) return "binary cell — edit with SQL";
    }
    return null;
}

fn requestEdit(tv: *TableView) Allocator.Error!Action {
    if (tv.editBlocked()) |reason| return .{ .notice = reason };
    const value = tv.currentValue();
    try tv.filter_editor.setText(value orelse "");
    tv.completion.clearRetainingCapacity();
    tv.cell_null = value == null;
    tv.editing_cell = true;
    return .none;
}

fn saveCell(tv: *TableView) Allocator.Error!Action {
    if (tv.editBlocked()) |reason| return .{ .notice = reason };
    const b = tv.browse.?;
    const text = tv.filter_editor.text();
    const value = if (tv.cell_null) null else text;
    const old = tv.currentValue();
    if ((old == null and value == null) or (old != null and value != null and std.mem.eql(u8, old.?, value.?))) {
        tv.editing_cell = false;
        return .none;
    }
    if (b.kind == .postgres and std.mem.indexOfScalar(u8, text, 0) != null) return .{ .notice = "PostgreSQL values cannot contain NUL" };
    const a = tv.frame_arena.allocator();
    const row = tv.result.rows[tv.view.items[tv.row]];
    const keys = try a.alloc(schema.UpdateKey, tv.primary_key.items.len);
    for (tv.primary_key.items, keys) |pk, *key| {
        const ci = for (tv.result.columns, 0..) |name, i| {
            if (std.mem.eql(u8, name, pk)) break i;
        } else unreachable; // editBlocked checked every key column.
        key.* = .{ .column = pk, .value = row[ci].?, .sqlite_integer = tv.sqliteType(ci) == .integer };
    }
    const sql = try schema.updateCellSql(a, b.kind, b.table, tv.result.columns[tv.curCol()], value, keys);
    const owned = try tv.gpa.dupe(u8, sql);
    tv.editing_cell = false;
    tv.detail = false;
    return .{ .update_cell = owned };
}

test "browse controls reload pages and require confirmation to delete" {
    const a = std.testing.allocator;
    var builder = db.ResultBuilder.init(a);
    try builder.setColumns(&.{ "id", "name" });
    try builder.addRow(&.{ "1", "Alice" }, .{});
    try builder.addRow(&.{ "2", "Bob" }, .{});
    const result = try a.create(db.Result);
    result.* = builder.finish();
    const tv = TableView.init(a, result, true, "people", .{ .table = "people", .kind = .sqlite, .page_size = 2, .total = 3 }, "", null) catch |err| {
        result.deinit();
        a.destroy(result);
        return err;
    };
    defer tv.deinit();

    try std.testing.expect((try tv.handleKey(.{ .codepoint = 'w' })) == .describe);

    try std.testing.expect((try tv.handleKey(.{ .codepoint = 'n' })) == .reload);
    try std.testing.expectEqual(@as(usize, 2), tv.browse.?.offset);
    try std.testing.expect((try tv.handleKey(.{ .codepoint = 'n' })) == .notice);
    try std.testing.expect((try tv.handleKey(.{ .codepoint = 'p' })) == .reload);
    try std.testing.expectEqual(@as(usize, 0), tv.browse.?.offset);

    try std.testing.expect((try tv.handleKey(.{ .codepoint = 's' })) == .reload);
    try std.testing.expectEqualStrings("id", tv.browse.?.order.?.column);
    try std.testing.expect(!tv.browse.?.order.?.descending);
    try std.testing.expect((try tv.handleKey(.{ .codepoint = 's' })) == .reload);
    try std.testing.expect(tv.browse.?.order.?.descending);
    try std.testing.expect((try tv.handleKey(.{ .codepoint = 's' })) == .reload);
    try std.testing.expect(tv.browse.?.order == null);

    tv.browse.?.offset = 2;
    try std.testing.expect((try tv.handleKey(.{ .codepoint = '/' })) == .none);
    try tv.filter_editor.setText("id > 1");
    try std.testing.expect((try tv.handleKey(.{ .codepoint = vaxis.Key.enter })) == .reload);
    try std.testing.expectEqualStrings("id > 1", tv.browse.?.filter);
    try std.testing.expectEqual(@as(usize, 0), tv.browse.?.offset);

    try tv.setPrimaryKey(&.{"id"});
    try std.testing.expect((try tv.handleKey(.{ .codepoint = 'd' })) == .none);
    try std.testing.expect(tv.confirm_delete != null);
    try std.testing.expect((try tv.handleKey(.{ .codepoint = 'x' })) == .none);
    try std.testing.expect(tv.confirm_delete == null);
    try std.testing.expect((try tv.handleKey(.{ .codepoint = 'd' })) == .none);
    const confirmed = try tv.handleKey(.{ .codepoint = 'y' });
    try std.testing.expect(confirmed == .delete_row);
    defer a.free(confirmed.delete_row);
    try std.testing.expectEqualStrings("DELETE FROM \"people\" WHERE \"id\" = '1'", confirmed.delete_row);

    try tv.setPrimaryKey(&.{});
    try std.testing.expect((try tv.handleKey(.{ .codepoint = 'd' })) == .notice);
}

test "filter completion keeps exact column names and substrings" {
    const a = std.testing.allocator;
    var result: db.Result = .{ .arena = .init(a), .columns = &.{ "ne", "name", "some_ne" } };
    defer result.deinit();
    const tv = try TableView.init(a, &result, false, "table", .{ .table = "table" }, "", null);
    defer tv.deinit();
    _ = try tv.handleKey(.{ .codepoint = '/' });
    for ([_][]const u8{ "n", "e" }) |text| {
        _ = try tv.handleKey(.{ .codepoint = text[0], .text = text });
        const found = for (tv.completion.items) |candidate| {
            if (std.mem.eql(u8, candidate.text, "ne")) break true;
        } else false;
        try std.testing.expect(found);
    }
    try std.testing.expect((try tv.handleKey(.{ .codepoint = vaxis.Key.enter })) == .reload);
    try std.testing.expectEqualStrings("ne", tv.browse.?.filter);
    _ = try tv.handleKey(.{ .codepoint = '/' });
    try tv.filter_editor.setText("e");
    try tv.updateCompletion();
    try std.testing.expectEqual(@as(usize, 3), tv.completion.items.len);
}

test "browse follows a composite foreign key and handles null values" {
    const a = std.testing.allocator;
    var rows = db.ResultBuilder.init(a);
    try rows.setColumns(&.{ "tenant", "parent_id", "note" });
    try rows.addRow(&.{ "b", "O'Brien", "linked" }, .{});
    try rows.addRow(&.{ "b", null, "empty" }, .{});
    const result = try a.create(db.Result);
    result.* = rows.finish();
    const tv = TableView.init(a, result, true, "child", .{ .table = "child", .kind = .sqlite }, "", null) catch |err| {
        result.deinit();
        a.destroy(result);
        return err;
    };
    defer tv.deinit();

    var keys = db.ResultBuilder.init(a);
    try keys.setColumns(&.{ "id", "source", "schema", "table", "target" });
    try keys.addRow(&.{ "0", "tenant", "", "parent", "tenant" }, .{});
    try keys.addRow(&.{ "0", "parent_id", "", "parent", "id" }, .{});
    var metadata = keys.finish();
    defer metadata.deinit();
    try tv.setForeignKeys(metadata);

    const action = try tv.handleKey(.{ .codepoint = 'f' });
    try std.testing.expect(action == .follow_fk);
    defer a.free(action.follow_fk);
    try std.testing.expectEqualStrings("select * from \"parent\" where \"tenant\" = 'b' and \"id\" = 'O''Brien' limit 1", action.follow_fk);
    try std.testing.expectEqualStrings("parent", tv.fk_target.?);

    var target = db.ResultBuilder.init(a);
    try target.setColumns(&.{ "tenant", "id", "name" });
    try target.addRow(&.{ "b", "O'Brien", "Bob" }, .{});
    const linked = try a.create(db.Result);
    linked.* = target.finish();
    tv.setForeignResult(linked);
    try std.testing.expectEqualStrings("Bob", tv.fk_result.?.rows[0][2].?);
    try std.testing.expect((try tv.handleKey(.{ .codepoint = vaxis.Key.down })) == .none);
    try std.testing.expect((try tv.handleKey(.{ .codepoint = vaxis.Key.down })) == .none);
    try std.testing.expectEqual(@as(usize, 2), tv.fk_field);
    try std.testing.expect((try tv.handleKey(.{ .codepoint = vaxis.Key.enter })) == .none);
    try std.testing.expect(tv.fk_detail);
    const copied = try tv.handleKey(.{ .codepoint = 'y' });
    try std.testing.expect(copied == .copy);
    try std.testing.expectEqualStrings("Bob", copied.copy);
    try std.testing.expect((try tv.handleKey(.{ .codepoint = vaxis.Key.escape })) == .none);
    try std.testing.expect(!tv.fk_detail);
    try std.testing.expect((try tv.handleKey(.{ .codepoint = 'f' })) == .none);
    try std.testing.expect(tv.fk_result == null);

    try std.testing.expect((try tv.handleKey(.{ .codepoint = vaxis.Key.down })) == .none);
    const null_action = try tv.handleKey(.{ .codepoint = 'f' });
    try std.testing.expect(null_action == .notice);
    try std.testing.expectEqualStrings("foreign key is NULL", null_action.notice);
}

fn spoolWithRows(gpa: Allocator, dir: ?std.Io.Dir, rows: usize) !*Spool {
    const spool = try Spool.create(gpa, std.testing.io, .{ .spill_dir = dir, .memory_bytes = 8 * 1024, .page_rows = 64 });
    errdefer spool.release();
    try spool.setColumns(&.{ "id", "label" });
    var label: [24]u8 = undefined;
    var id: [16]u8 = undefined;
    for (0..rows) |i| {
        const label_text = std.fmt.bufPrint(&label, "label {d}", .{i}) catch unreachable;
        const id_text = std.fmt.bufPrint(&id, "{d}", .{i}) catch unreachable;
        try spool.append(&.{&.{ id_text, if (i % 7 == 0) null else label_text }});
    }
    return spool;
}

fn footerText(a: Allocator, screen: *vaxis.Screen, row: u16) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..screen.width) |x| {
        const cell = screen.readCell(@intCast(x), row) orelse continue;
        try out.appendSlice(a, if (cell.char.grapheme.len == 0) " " else cell.char.grapheme);
    }
    return out.items;
}

test "a spooled result pages through every row and follows rows that arrive later" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const spool = try spoolWithRows(a, tmp.dir, 2500);
    defer spool.release();
    const tv = try TableView.initSpool(a, spool, "Result", "", null);
    defer tv.deinit();
    try std.testing.expectEqual(@as(u32, 2), spool.refs.load(.monotonic));
    try std.testing.expectEqual(@as(usize, spool_page_rows), tv.result.rows.len);
    try std.testing.expectEqualStrings("0", tv.result.rows[0][0].?);
    try std.testing.expect(tv.result.rows[0][1] == null);

    // Walking past the end of a page loads the next one; the footer shows the global position.
    tv.row = spool_page_rows - 1;
    try std.testing.expect((try tv.handleKey(.{ .codepoint = vaxis.Key.down })) == .none);
    try std.testing.expectEqual(@as(u64, spool_page_rows), tv.spool_offset);
    try std.testing.expectEqualStrings("1000", tv.result.rows[0][0].?);
    try std.testing.expectEqual(@as(usize, 0), tv.row);
    _ = try tv.handleKey(.{ .codepoint = 'n' });
    try std.testing.expectEqual(@as(usize, 500), tv.result.rows.len);
    try std.testing.expectEqualStrings("2499", tv.result.rows[499][0].?);
    const last = try tv.handleKey(.{ .codepoint = 'n' });
    try std.testing.expect(last == .notice);
    try std.testing.expectEqualStrings("last page", last.notice);
    try std.testing.expectEqual(@as(u64, 2000), tv.spool_offset);

    {
        var arena: std.heap.ArenaAllocator = .init(a);
        defer arena.deinit();
        var screen = try vaxis.Screen.init(a, .{ .cols = 120, .rows = 16, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(a);
        const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 120, .height = 16, .screen = &screen };
        try tv.draw(win);
        const footer = try footerText(arena.allocator(), &screen, 14);
        try std.testing.expect(std.mem.indexOf(u8, footer, "rows 2001–2500 of 2500") != null);
        try std.testing.expect(std.mem.indexOf(u8, try footerText(arena.allocator(), &screen, 15), "n/p page") != null);
    }

    // Up from the first row of a page goes back to the end of the previous one.
    tv.row = 0;
    _ = try tv.handleKey(.{ .codepoint = vaxis.Key.up });
    try std.testing.expectEqual(@as(u64, 1000), tv.spool_offset);
    try std.testing.expectEqual(@as(usize, spool_page_rows - 1), tv.row);
    _ = try tv.handleKey(.{ .codepoint = 'p' });
    try std.testing.expectEqual(@as(u64, 0), tv.spool_offset);
    const first = try tv.handleKey(.{ .codepoint = 'p' });
    try std.testing.expectEqualStrings("first page", first.notice);
    try std.testing.expect((try tv.handleKey(.{ .codepoint = vaxis.Key.up })) == .none);
    try std.testing.expectEqual(@as(u64, 0), tv.spool_offset);

    // Rows appended while the viewer is open show up after a refresh.
    _ = try tv.handleKey(.{ .codepoint = 'G' });
    tv.spool_offset = 2000;
    try spool.append(&.{&.{ "2500", "late" }});
    _ = try tv.handleKey(.{ .codepoint = 'r' });
    try std.testing.expectEqual(@as(usize, 501), tv.result.rows.len);
    try std.testing.expectEqualStrings("late", tv.result.rows[500][1].?);
}

test "non-aligned spool paging returns to the exact previous offset" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const spool = try spoolWithRows(a, tmp.dir, 300);
    defer spool.release();
    const tv = try TableView.initSpool(a, spool, "Result", "", null);
    defer tv.deinit();
    try std.testing.expectEqual(@as(usize, 300), tv.result.rows.len);
    var label: [24]u8 = undefined;
    var id: [16]u8 = undefined;
    for (300..1500) |i| {
        const label_text = std.fmt.bufPrint(&label, "label {d}", .{i}) catch unreachable;
        const id_text = std.fmt.bufPrint(&id, "{d}", .{i}) catch unreachable;
        try spool.append(&.{&.{ id_text, label_text }});
    }
    _ = try tv.handleKey(.{ .codepoint = 'n' });
    try std.testing.expectEqual(@as(u64, 300), tv.spool_offset);
    try std.testing.expectEqual(@as(usize, 1000), tv.result.rows.len);
    _ = try tv.handleKey(.{ .codepoint = 'n' });
    try std.testing.expectEqual(@as(u64, 1300), tv.spool_offset);
    _ = try tv.handleKey(.{ .codepoint = 'p' });
    try std.testing.expectEqual(@as(u64, 300), tv.spool_offset);
    _ = try tv.handleKey(.{ .codepoint = 'p' });
    try std.testing.expectEqual(@as(u64, 0), tv.spool_offset);
    try std.testing.expectEqual(@as(usize, 300), tv.result.rows.len);
    try std.testing.expectEqual(@as(usize, 0), tv.spool_history.items.len);
}

test "up returns to the preceding wide row after a live page grows" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const spool = try Spool.create(a, std.testing.io, .{ .spill_dir = tmp.dir });
    defer spool.release();
    try spool.setColumns(&.{ "id", "payload" });
    const payload: [8192]u8 = @splat('z');
    var id: [16]u8 = undefined;
    for (0..250) |i| try spool.append(&.{&.{ try std.fmt.bufPrint(&id, "{d}", .{i}), &payload }});
    const tv = try TableView.initSpool(a, spool, "Result", "", null);
    defer tv.deinit();
    const first_len = tv.result.rows.len;
    for (250..1000) |i| try spool.append(&.{&.{ try std.fmt.bufPrint(&id, "{d}", .{i}), &payload }});
    _ = try tv.handleKey(.{ .codepoint = 'n' });
    try std.testing.expectEqual(first_len, tv.spool_offset);
    _ = try tv.handleKey(.{ .codepoint = vaxis.Key.up });
    try std.testing.expectEqual(@as(u64, 0), tv.spool_offset);
    try std.testing.expectEqual(first_len - 1, tv.row);
    _ = try tv.handleKey(.{ .codepoint = vaxis.Key.down });
    try std.testing.expectEqual(first_len, tv.spool_offset);
}

test "a spooled grid filters and sorts only the page it shows" {
    const a = std.testing.allocator;
    const spool = try spoolWithRows(a, null, 30);
    defer spool.release();
    const tv = try TableView.initSpool(a, spool, "Result", "", null);
    defer tv.deinit();
    _ = try tv.handleKey(.{ .codepoint = '/' });
    try tv.filter_editor.setText("label 1");
    _ = try tv.handleKey(.{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(tv.view.items.len > 0 and tv.view.items.len < 30);
    try std.testing.expectEqual(@as(usize, 30), tv.result.rows.len);
    {
        var arena: std.heap.ArenaAllocator = .init(a);
        defer arena.deinit();
        var screen = try vaxis.Screen.init(a, .{ .cols = 120, .rows = 12, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(a);
        const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 120, .height = 12, .screen = &screen };
        try tv.draw(win);
        const footer = try footerText(arena.allocator(), &screen, 10);
        try std.testing.expect(std.mem.indexOf(u8, footer, "matched)") != null);
    }
    _ = try tv.handleKey(.{ .codepoint = '/' });
    try tv.filter_editor.setText("definitely-no-match");
    _ = try tv.handleKey(.{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqual(@as(usize, 0), tv.view.items.len);
    {
        var arena: std.heap.ArenaAllocator = .init(a);
        defer arena.deinit();
        var screen = try vaxis.Screen.init(a, .{ .cols = 120, .rows = 12, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(a);
        const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 120, .height = 12, .screen = &screen };
        try tv.draw(win);
        const footer = try footerText(arena.allocator(), &screen, 10);
        try std.testing.expect(std.mem.indexOf(u8, footer, "0/30 matched") != null);
    }
    _ = try tv.handleKey(.{ .codepoint = '/' });
    try tv.filter_editor.setText("label 1");
    _ = try tv.handleKey(.{ .codepoint = vaxis.Key.enter });
    const action = try tv.handleKey(.{ .codepoint = 'y' });
    try std.testing.expect(action == .copy);
}

fn drawConfirmDelete(tv: *TableView, a: Allocator, win: vaxis.Window, sql: []const u8) Allocator.Error!void {
    _ = tv;
    const w: u16 = @min(win.width -| 4, 90);
    var lines: std.ArrayList(Transcript.Line) = .empty;
    try Transcript.wrapWithPrefix(a, &lines, try theme.highlight(a, sql, .{}), w -| 4, .{ .text = "" }, "");
    // border(2) + title + blank + sql + blank + hint
    const h: u16 = @intCast(@min(@as(usize, win.height -| 2), lines.items.len + 6));
    const box = win.child(.{
        .x_off = @intCast((win.width -| w) / 2),
        .y_off = @intCast((win.height -| h) / 2),
        .width = w,
        .height = h,
        .border = .{ .where = .all, .style = theme.err },
    });
    box.clear();
    _ = box.print(&.{.{ .text = "Delete this row?", .style = theme.err_bold }}, .{ .row_offset = 0, .col_offset = 1, .wrap = .none });
    for (lines.items, 0..) |line, i| {
        if (i + 2 >= box.height -| 2) break;
        _ = box.print(line, .{ .row_offset = @intCast(i + 2), .col_offset = 1, .wrap = .none });
    }
    _ = box.print(&.{
        .{ .text = "y", .style = theme.err_bold },
        .{ .text = " delete   ", .style = theme.dim },
        .{ .text = "any other key", .style = theme.bold },
        .{ .text = " cancel", .style = theme.dim },
    }, .{ .row_offset = box.height -| 1, .col_offset = 1, .wrap = .none });
}

fn toggleSort(tv: *TableView) Allocator.Error!Action {
    if (tv.result.columns.len == 0) return .none;
    const name = tv.result.columns[tv.curCol()];
    if (tv.browse) |*b| {
        // asc -> desc -> none
        if (b.order) |o| {
            const same = std.mem.eql(u8, o.column, name);
            if (same and !o.descending) {
                if (tv.pending_browse_rollback == null) {
                    tv.pending_browse_rollback = .{
                        .order_change = .{ .flip_desc = false },
                        .offset = b.offset,
                        .total = b.total,
                    };
                }
                b.order.?.descending = true;
            } else if (same) {
                if (tv.pending_browse_rollback == null) {
                    tv.pending_browse_rollback = .{
                        .order_change = .{ .replace = o },
                        .offset = b.offset,
                        .total = b.total,
                    };
                } else {
                    tv.gpa.free(o.column);
                }
                b.order = null;
            } else {
                const column = try tv.gpa.dupe(u8, name);
                if (tv.pending_browse_rollback == null) {
                    tv.pending_browse_rollback = .{
                        .order_change = .{ .replace = o },
                        .offset = b.offset,
                        .total = b.total,
                    };
                } else {
                    tv.gpa.free(o.column);
                }
                b.order = .{ .column = column };
            }
        } else {
            const column = try tv.gpa.dupe(u8, name);
            if (tv.pending_browse_rollback == null) {
                tv.pending_browse_rollback = .{
                    .order_change = .{ .replace = null },
                    .offset = b.offset,
                    .total = b.total,
                };
            }
            b.order = .{ .column = column };
        }
        b.offset = 0;
        return .reload;
    }
    const cc = tv.curCol();
    tv.sorted_indices.clearRetainingCapacity();
    if (tv.local_sort) |s| {
        tv.local_sort = if (s.col == cc and !s.desc) .{ .col = cc, .desc = true } else if (s.col == cc) null else .{ .col = cc, .desc = false };
    } else {
        tv.local_sort = .{ .col = cc, .desc = false };
    }
    try tv.rebuild();
    return .none;
}

/// Replaces the grid with the spooled rows that start at `offset`. `to_end`
/// puts the cursor on the last row of the new page.
fn loadSpoolPage(tv: *TableView, offset: u64, to_end: bool) Allocator.Error!Action {
    const spool = tv.spool orelse return .none;
    // On return, preserve the original boundary even if more rows arrived.
    const limit: usize = if (offset < tv.spool_offset) @intCast(tv.spool_offset - offset) else spool_page_rows;
    var page = spool.readWindow(tv.gpa, offset, limit, null, spool_page_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Corrupt, error.SpillRead => return .{ .notice = "cannot read the spooled rows" },
    };
    const owned = tv.gpa.create(db.Result) catch |err| {
        page.deinit();
        return err;
    };
    owned.* = page;
    tv.setResult(owned) catch |err| {
        // setResult swaps tv.result before rebuilding widths/view; keep offset in sync.
        tv.spool_offset = offset;
        return err;
    };
    tv.spool_offset = offset;
    if (to_end) tv.row = tv.view.items.len -| 1;
    return .none;
}

fn nextPage(tv: *TableView) Allocator.Error!Action {
    if (tv.spool) |spool| {
        const next = tv.spool_offset + tv.result.rows.len;
        if (next >= spool.count()) return .{ .notice = "last page" };
        if (next % spool_page_rows != 0 or tv.spool_history.items.len > 0) {
            try tv.spool_history.ensureUnusedCapacity(tv.gpa, 1);
            const previous = tv.spool_offset;
            const action = try tv.loadSpoolPage(next, false);
            if (action == .none) tv.spool_history.appendAssumeCapacity(previous);
            return action;
        }
        return tv.loadSpoolPage(next, false);
    }
    const b = &(tv.browse orelse return .none);
    if (tv.result.rows.len < b.page_size) return .{ .notice = "last page" };
    if (b.total) |total| {
        if (@as(u128, b.offset) + b.page_size >= total) return .{ .notice = "last page" };
    }
    if (tv.pending_browse_rollback == null) tv.pending_browse_rollback = .{ .offset = b.offset, .total = b.total };
    b.offset += b.page_size;
    return .reload;
}

fn prevPage(tv: *TableView, to_end: bool) Allocator.Error!Action {
    if (tv.spool != null) {
        if (tv.spool_offset == 0) return if (to_end) .none else .{ .notice = "first page" };
        const has_history = tv.spool_history.items.len > 0;
        const target = if (has_history) tv.spool_history.items[tv.spool_history.items.len - 1] else tv.spool_offset -| spool_page_rows;
        const action = try tv.loadSpoolPage(target, to_end);
        if (has_history and action == .none) _ = tv.spool_history.pop();
        return action;
    }
    const b = &(tv.browse orelse return .none);
    if (b.offset == 0) return .{ .notice = "first page" };
    if (tv.pending_browse_rollback == null) tv.pending_browse_rollback = .{ .offset = b.offset, .total = b.total };
    b.offset -|= b.page_size;
    return .reload;
}

fn rowAsTsv(tv: *TableView) Allocator.Error![]const u8 {
    const a = tv.frame_arena.allocator();
    if (tv.view.items.len == 0) return "";
    const row = tv.result.rows[tv.view.items[tv.row]];
    var out: std.ArrayList(u8) = .empty;
    for (tv.visible.items, 0..) |ci, i| {
        if (i > 0) try out.append(a, '\t');
        try out.appendSlice(a, row[ci] orelse "NULL");
    }
    return out.items;
}

pub fn draw(tv: *TableView, win: vaxis.Window) Allocator.Error!void {
    _ = tv.frame_arena.reset(.{ .retain_with_limit = render.scratch_limit });
    const a = tv.frame_arena.allocator();
    win.clear();
    if (win.height < 4 or win.width < 10) return;

    const r = tv.result;
    const footer_h: u16 = if (tv.browse != null or tv.spool != null or tv.editing_filter or tv.chooser != null or tv.fk_result != null) 2 else 1;
    const fk_h: u16 = if (tv.fk_result != null) @min(10, @max(5, win.height / 3), win.height -| footer_h) else 0;
    const grid_h = win.height - footer_h - fk_h;
    // title, gap, top border, header, divider, bottom border
    const body_h: usize = grid_h -| 6;
    tv.page_rows = @max(body_h, 1);

    // Title
    {
        var title: std.ArrayList(Segment) = .empty;
        try title.append(a, .{ .text = " ", .style = .{} });
        const database = if (tv.browse) |b| b.database else tv.result_database;
        const database_color = if (tv.browse) |b| b.database_color else tv.result_database_color;
        if (database.len > 0) {
            try title.append(a, .{ .text = try std.fmt.allocPrint(a, " {s} ", .{database}), .style = databaseBadgeStyle(database_color) });
            try title.append(a, .{ .text = "  ", .style = .{} });
        }
        if (tv.browse) |b| {
            try title.append(a, .{ .text = tv.title, .style = theme.accent_bold });
            if (b.filter.len > 0) {
                try title.append(a, .{ .text = "  where ", .style = theme.dim });
                try title.appendSlice(a, try theme.highlight(a, b.filter, .{}));
            }
            if (b.order) |o| {
                try title.append(a, .{ .text = try std.fmt.allocPrint(a, "  order by {s}{s}", .{ o.column, if (o.descending) " desc" else "" }), .style = theme.dim });
            }
        } else {
            try title.append(a, .{ .text = tv.title, .style = theme.accent_bold });
            if (tv.local_filter.items.len > 0) {
                try title.append(a, .{ .text = "  filter: ", .style = theme.dim });
                try title.append(a, .{ .text = tv.local_filter.items, .style = theme.warn });
            }
        }
        _ = win.print(title.items, .{ .row_offset = 0, .wrap = .none });
    }

    if (r.columns.len == 0) {
        _ = win.printSegment(.{ .text = " no columns", .style = theme.dim }, .{ .row_offset = 2 });
        return;
    }
    if (tv.fk_result != null and grid_h < 7) {
        try tv.drawForeignPreview(a, win.child(.{ .y_off = 1, .height = win.height - footer_h - 1 }));
        try tv.drawFooter(a, win.child(.{ .y_off = @intCast(win.height - footer_h), .height = footer_h }), tv.visible.items.len);
        if (tv.detail) try tv.drawDetail(a, win);
        return;
    }

    // Keep the cursor visible.
    tv.top = @min(tv.top, tv.view.items.len -| 1);
    if (tv.row < tv.top) tv.top = tv.row;
    if (body_h > 0 and tv.row >= tv.top + body_h) tv.top = tv.row + 1 - body_h;
    if (tv.col < tv.left) tv.left = tv.col;
    const vis = tv.visible.items;
    const cur_col = tv.curCol();
    // Make sure the cursor column fits; shift `left` until it does.
    while (tv.left < tv.col) {
        var used: usize = 1;
        for (vis[tv.left .. tv.col + 1]) |ci| used += tv.widths.items[ci] + 3;
        if (used <= win.width) break;
        tv.left += 1;
    }

    // Visible positions [left, last_col) are drawn.
    var x: usize = 1;
    var last_col = tv.left;
    while (last_col < vis.len) : (last_col += 1) {
        const w = tv.widths.items[vis[last_col]];
        if (x + w + 3 > win.width and last_col > tv.left) break;
        x += w + 3;
    }

    // A blank line separates the title from the boxed table.
    const grid = win.child(.{ .y_off = 2, .height = grid_h -| 2 });
    const columns = vis[tv.left..last_col];
    tv.drawRule(grid, columns, 0, "┌", "┬", "┐");

    // Header
    {
        var col_x: u16 = 1;
        grid.writeCell(0, 1, .{ .char = .{ .grapheme = "│", .width = 1 }, .style = theme.border });
        for (columns) |ci| {
            const w = @min(tv.widths.items[ci], grid.width -| col_x -| 3);
            const name = r.columns[ci];
            const marker: []const u8 = blk: {
                if (tv.browse) |b| if (b.order) |o| if (std.mem.eql(u8, o.column, name)) break :blk if (o.descending) " ↓" else " ↑";
                if (tv.local_sort) |s| if (s.col == ci) break :blk if (s.desc) " ↓" else " ↑";
                break :blk "";
            };
            const style: vaxis.Style = if (ci == cur_col) theme.accent_bold else theme.header;
            var labels: [5]Segment = undefined;
            labels[0] = .{ .text = name, .style = style };
            var count: usize = 1;
            if (tv.browse != null) {
                if (hasColumn(tv.primary_key.items, r.columns[ci])) {
                    labels[count] = .{ .text = " PK", .style = .{ .fg = theme.warn_color, .bold = true } };
                    count += 1;
                }
                if (hasColumn(tv.unique_keys.items, r.columns[ci])) {
                    labels[count] = .{ .text = " UQ", .style = .{ .fg = .{ .index = 5 }, .bold = true } };
                    count += 1;
                }
                if (tv.isForeignKeyColumn(ci)) {
                    labels[count] = .{ .text = " ↗", .style = .{ .fg = theme.fk_color, .bold = true } };
                    count += 1;
                }
            }
            labels[count] = .{ .text = marker, .style = style };
            count += 1;
            const header = grid.child(.{ .x_off = col_x + 1, .y_off = 1, .width = w, .height = 1 });
            _ = header.print(labels[0..count], .{ .wrap = .none });
            var label_width: usize = 0;
            for (labels[0..count]) |label| label_width += render.displayWidth(label.text);
            if (label_width > w and w > 0) header.writeCell(w - 1, 0, .{ .char = .{ .grapheme = "…", .width = 1 }, .style = theme.dim });
            grid.writeCell(col_x + w + 2, 1, .{ .char = .{ .grapheme = "│", .width = 1 }, .style = theme.border });
            col_x += w + 3;
        }
    }
    tv.drawRule(grid, columns, 2, "├", "┼", "┤");

    // Body
    const end_row = @min(tv.top + body_h, tv.view.items.len);
    var col_x: u16 = 1;
    for (columns, 0..) |ci, column_index| {
        const w = @min(tv.widths.items[ci], grid.width -| col_x -| 3);
        const key_style = if (tv.browse != null) browseCellStyle("", tv.isForeignKeyColumn(ci), hasColumn(tv.primary_key.items, r.columns[ci]), hasColumn(tv.unique_keys.items, r.columns[ci])) else vaxis.Style{};
        for (tv.top..end_row, 0..) |vi, screen_row| {
            const row = r.rows[tv.view.items[vi]];
            const y: u16 = @intCast(screen_row + 3);
            const is_cur_row = vi == tv.row;
            if (column_index == 0) grid.writeCell(0, y, .{ .char = .{ .grapheme = "│", .width = 1 }, .style = theme.border });
            const v = row[ci];
            const text = try cellPreview(a, if (tv.browse != null) displayValue(r, ci, v) else v orelse render.null_text, w);
            const selected = is_cur_row and ci == cur_col;
            var style: vaxis.Style = if (tv.browse != null)
                (if (selected) vaxis.Style{ .fg = theme.accent, .reverse = true, .bold = true } else if (is_cur_row) theme.selected else if (v == null) vaxis.Style{ .italic = true } else key_style)
            else if (v == null) theme.null_value else .{};
            if (tv.browse == null and selected) style = theme.selected_cell;
            if (selected or (tv.browse != null and is_cur_row)) fillRow(grid, col_x, y, w + 2, style);
            drawCell(grid, col_x, y, w, text, style);
            grid.writeCell(col_x + w + 2, y, .{ .char = .{ .grapheme = "│", .width = 1 }, .style = if (tv.browse != null and is_cur_row and column_index + 1 < columns.len) theme.selected else theme.border });
        }
        col_x += w + 3;
    }
    tv.drawRule(grid, columns, @intCast(3 + end_row - tv.top), "└", "┴", "┘");

    if (fk_h > 0) try tv.drawForeignPreview(a, win.child(.{ .y_off = grid_h, .height = fk_h }));
    try tv.drawFooter(a, win.child(.{ .y_off = @intCast(win.height - footer_h), .height = footer_h }), last_col);
    if (tv.editing_filter) tv.drawCompletion(win, win.height - footer_h);

    if (tv.editing_cell) {
        try tv.drawCellEditor(a, win);
    } else if (tv.detail) try tv.drawDetail(a, win);
    if (tv.chooser != null) try tv.drawChooser(a, win);
    if (tv.confirm_delete) |sql| try tv.drawConfirmDelete(a, win, sql);
}

pub fn databaseBadgeStyle(color: ?BadgeColor) vaxis.Style {
    const c = color orelse BadgeColor{ .r = 0x2f, .g = 0x6b, .b = 0x43 };
    const luminance = 0.2126 * linearChannel(c.r) + 0.7152 * linearChannel(c.g) + 0.0722 * linearChannel(c.b);
    // Black and white have equal contrast at this relative luminance.
    const foreground: vaxis.Color = if (luminance > 0.179) .{ .rgb = .{ 0, 0, 0 } } else .{ .rgb = .{ 255, 255, 255 } };
    return .{ .fg = foreground, .bg = .{ .rgb = .{ c.r, c.g, c.b } }, .bold = true };
}

fn linearChannel(channel: u8) f64 {
    const value = @as(f64, @floatFromInt(channel)) / 255.0;
    return if (value <= 0.04045) value / 12.92 else std.math.pow(f64, (value + 0.055) / 1.055, 2.4);
}

test "database badge chooses contrasting text" {
    const default = databaseBadgeStyle(null);
    try std.testing.expectEqual(vaxis.Color{ .rgb = .{ 0xff, 0xff, 0xff } }, default.fg);
    try std.testing.expectEqual(vaxis.Color{ .rgb = .{ 0x2f, 0x6b, 0x43 } }, default.bg);
    const dark = databaseBadgeStyle(.{ .r = 0x10, .g = 0x20, .b = 0x30 });
    try std.testing.expectEqual(vaxis.Color{ .rgb = .{ 0xff, 0xff, 0xff } }, dark.fg);
    const light = databaseBadgeStyle(.{ .r = 0xf0, .g = 0xe0, .b = 0xd0 });
    try std.testing.expectEqual(vaxis.Color{ .rgb = .{ 0x00, 0x00, 0x00 } }, light.fg);
    const red = databaseBadgeStyle(.{ .r = 0xff, .g = 0x00, .b = 0x00 });
    try std.testing.expectEqual(vaxis.Color{ .rgb = .{ 0x00, 0x00, 0x00 } }, red.fg);
}

test "database badge preserves configured background" {
    const tomato = databaseBadgeStyle(.{ .r = 0xff, .g = 0x63, .b = 0x47 });
    try std.testing.expectEqual(vaxis.Color{ .rgb = .{ 0xff, 0x63, 0x47 } }, tomato.bg);
}

fn drawRule(tv: *TableView, win: vaxis.Window, columns: []const usize, y: u16, left: []const u8, middle: []const u8, right: []const u8) void {
    win.writeCell(0, y, .{ .char = .{ .grapheme = left, .width = 1 }, .style = theme.border });
    var x: usize = 1;
    for (columns, 0..) |ci, i| {
        const end = x + @min(tv.widths.items[ci], win.width -| x -| 3) + 2;
        while (x < end) : (x += 1) {
            win.writeCell(@intCast(x), y, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = theme.border });
        }
        if (x >= win.width) break;
        win.writeCell(@intCast(x), y, .{ .char = .{ .grapheme = if (i + 1 < columns.len) middle else right, .width = 1 }, .style = theme.border });
        x += 1;
    }
}

test "browse grid boxes headers and rows without losing selection" {
    const a = std.testing.allocator;
    var result: db.Result = .{ .arena = .init(a), .columns = &.{ "id", "item" }, .rows = &.{ &.{ "1", "a" }, &.{ "2", "b" } } };
    defer result.deinit();
    const tv = try TableView.init(a, &result, false, "orders", .{ .table = "orders" }, "", null);
    defer tv.deinit();
    try tv.setPrimaryKey(&.{"id"});
    try tv.setUniqueKeys(&.{"item"});
    tv.fitKeyMarkers();
    try std.testing.expectEqualStrings(" PK", tv.keyMarkers(0));
    try std.testing.expectEqualStrings(" UQ", tv.keyMarkers(1));
    var screen = try vaxis.Screen.init(a, .{ .cols = 40, .rows = 12, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 40, .height = 12, .screen = &screen };

    try tv.draw(win);
    try std.testing.expectEqualStrings("┌", screen.readCell(0, 2).?.char.grapheme);
    try std.testing.expectEqualStrings("┬", screen.readCell(12, 2).?.char.grapheme);
    try std.testing.expectEqualStrings("│", screen.readCell(0, 3).?.char.grapheme);
    try std.testing.expectEqualStrings("├", screen.readCell(0, 4).?.char.grapheme);
    try std.testing.expectEqualStrings("┼", screen.readCell(12, 4).?.char.grapheme);
    try std.testing.expect(!screen.readCell(0, 5).?.style.reverse);
    try std.testing.expect(screen.readCell(2, 5).?.style.reverse);
    try std.testing.expectEqual(theme.accent, screen.readCell(2, 5).?.style.fg);
    try std.testing.expectEqual(vaxis.Style.Underline.off, screen.readCell(2, 5).?.style.ul_style);
    try std.testing.expect(screen.readCell(15, 5).?.style.reverse);
    try std.testing.expect(screen.readCell(12, 5).?.style.reverse);
    try std.testing.expect(!screen.readCell(15, 6).?.style.reverse);
    try std.testing.expect(screen.readCell(2, 5).?.style.bold);
    try std.testing.expect(!screen.readCell(15, 5).?.style.bold);
    try std.testing.expectEqual(theme.warn_color, screen.readCell(5, 3).?.style.fg);
    try std.testing.expectEqual(vaxis.Color{ .index = 5 }, screen.readCell(19, 3).?.style.fg);
    try std.testing.expectEqualStrings("└", screen.readCell(0, 7).?.char.grapheme);
    try std.testing.expect(!screen.readCell(13 + tv.widths.items[1] + 2, 5).?.style.reverse);

    _ = try tv.handleKey(.{ .codepoint = 'c' });
    _ = try tv.handleKey(.{ .codepoint = vaxis.Key.down });
    _ = try tv.handleKey(.{ .codepoint = ' ' });
    try std.testing.expect(tv.hidden.items[1]);
    _ = try tv.handleKey(.{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(tv.chooser == null);
    try std.testing.expect(!tv.hidden.items[1]);
    try std.testing.expectEqual(@as(usize, 1), tv.curCol());

    var narrow: db.Result = .{ .arena = .init(a), .columns = &.{"long_column_name"}, .rows = &.{&.{"value"}} };
    defer narrow.deinit();
    const narrow_tv = try TableView.init(a, &narrow, false, "orders", .{ .table = "orders" }, "", null);
    defer narrow_tv.deinit();
    var narrow_screen = try vaxis.Screen.init(a, .{ .cols = 12, .rows = 12, .x_pixel = 0, .y_pixel = 0 });
    defer narrow_screen.deinit(a);
    const narrow_win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 12, .height = 12, .screen = &narrow_screen };
    try narrow_tv.draw(narrow_win);
    try std.testing.expectEqualStrings("┐", narrow_screen.readCell(11, 2).?.char.grapheme);
    try std.testing.expect(!narrow_screen.readCell(11, 5).?.style.reverse);

    var empty: db.Result = .{ .arena = .init(a), .columns = &.{ "id", "item" } };
    defer empty.deinit();
    const empty_tv = try TableView.init(a, &empty, false, "orders", .{ .table = "orders" }, "", null);
    defer empty_tv.deinit();
    try empty_tv.draw(win);
    try std.testing.expectEqualStrings("└", screen.readCell(0, 5).?.char.grapheme);
}

test "FK preview and its controls remain visible on a short terminal" {
    const a = std.testing.allocator;
    var result: db.Result = .{ .arena = .init(a), .columns = &.{"customer_id"}, .rows = &.{&.{"1"}} };
    defer result.deinit();
    const tv = try TableView.init(a, &result, false, "orders", .{ .table = "orders" }, "", null);
    defer tv.deinit();
    const linked = try a.create(db.Result);
    linked.* = .{ .arena = .init(a), .columns = &.{ "id", "name" }, .rows = &.{&.{ "1", "Ada" }} };
    tv.setForeignResult(linked);
    var screen = try vaxis.Screen.init(a, .{ .cols = 24, .rows = 8, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 24, .height = 8, .screen = &screen };

    try tv.draw(win);
    try std.testing.expectEqualStrings("F", screen.readCell(2, 2).?.char.grapheme);
    try std.testing.expect(screen.readCell(2, 4).?.style.reverse);
    try std.testing.expectEqualStrings("↑", screen.readCell(1, 7).?.char.grapheme);
}

// drawCell supplies the ellipsis, so printable ASCII needs no owned preview.
fn cellPreview(a: Allocator, text: []const u8, width: u16) Allocator.Error![]const u8 {
    const prefix = text[0..@min(text.len, @as(usize, width) + 1)];
    for (prefix) |byte| {
        if (byte < 0x20 or byte >= 0x7f) return render.preview(a, text, width);
    }
    return prefix;
}

test "ASCII table previews borrow truncated values without allocating" {
    var fixed: std.heap.FixedBufferAllocator = .init(&.{});
    const input = "a long cell value";
    const preview = try cellPreview(fixed.allocator(), input, 4);
    try std.testing.expectEqual(input.ptr, preview.ptr);
    try std.testing.expectEqualStrings("a lon", preview);
    try std.testing.expectEqualStrings("short", try cellPreview(fixed.allocator(), "short", 10));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("a¶b", try cellPreview(arena.allocator(), "a\nb", 3));
    try std.testing.expectEqualStrings("日…", try cellPreview(arena.allocator(), "日本", 3));
    var screen = try vaxis.Screen.init(std.testing.allocator, .{ .cols = 6, .rows = 1, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(std.testing.allocator);
    const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 6, .height = 1, .screen = &screen };
    const selected: vaxis.Style = .{ .reverse = true, .fg = theme.accent, .bold = true };
    drawCell(win, 0, 0, 4, preview, selected);
    try std.testing.expectEqualStrings("…", screen.readCell(4, 0).?.char.grapheme);
    try std.testing.expectEqual(selected, screen.readCell(4, 0).?.style);
}

fn drawCell(win: vaxis.Window, x: u16, y: u16, width: u16, text: []const u8, style: vaxis.Style) void {
    const fit = render.fitWidth(text, width);
    var segs = [_]Segment{.{ .text = fit.text, .style = style }};
    _ = win.print(&segs, .{ .row_offset = y, .col_offset = x + 1, .wrap = .none });
    if (fit.text.len < text.len and width > 0) {
        // mark truncation in the last column of the cell
        win.writeCell(x + width, y, .{ .char = .{ .grapheme = "…", .width = 1 }, .style = style });
    }
}

fn fillRow(win: vaxis.Window, x: u16, y: u16, width: u16, style: vaxis.Style) void {
    var i: u16 = 0;
    while (i < width) : (i += 1) {
        win.writeCell(x + i, y, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
    }
}

fn drawForeignPreview(tv: *TableView, a: Allocator, win: vaxis.Window) Allocator.Error!void {
    const result = tv.fk_result orelse return;
    const box = win.child(.{ .width = win.width, .height = win.height, .border = .{ .where = .all, .style = theme.border_focus } });
    box.clear();
    const title = try std.fmt.allocPrint(a, " FK → {s}  ·  {d}/{d}", .{ tv.fk_target orelse "row", if (result.columns.len == 0) 0 else tv.fk_field + 1, result.columns.len });
    _ = box.print(&.{.{ .text = title, .style = .{ .fg = theme.fk_color, .bold = true } }}, .{ .row_offset = 0, .wrap = .none });
    if (result.rows.len == 0) {
        _ = box.print(&.{.{ .text = "No related row", .style = theme.warn }}, .{ .row_offset = 2, .wrap = .none });
        return;
    }
    const field_w: u16 = @min(24, box.width / 3);
    const value_w = box.width -| (field_w + 4);
    drawCell(box, 0, 1, field_w, "Column", theme.header);
    drawCell(box, field_w + 2, 1, value_w, "Value", theme.header);
    const shown = box.height -| 2;
    if (tv.fk_field < tv.fk_scroll) tv.fk_scroll = tv.fk_field;
    if (shown > 0 and tv.fk_field >= tv.fk_scroll + shown) tv.fk_scroll = tv.fk_field + 1 - shown;
    for (result.columns[tv.fk_scroll..], 0..) |name, i| {
        if (i >= shown) break;
        const y: u16 = @intCast(i + 2);
        const column = tv.fk_scroll + i;
        const selected = column == tv.fk_field;
        if (selected) fillRow(box, 0, y, box.width, theme.selected_cell);
        drawCell(box, 0, y, field_w, name, if (selected) theme.selected_cell else theme.header);
        const value = result.rows[0][column];
        const label = try render.preview(a, displayValue(result, column, value), value_w);
        drawCell(box, field_w + 2, y, value_w, label, if (selected) theme.selected_cell else if (value == null) theme.null_value else .{});
    }
}

fn displayValue(result: *const db.Result, column: usize, raw: ?[]const u8) []const u8 {
    const value = raw orelse return render.null_text;
    if (column < result.boolean_columns.len and result.boolean_columns[column]) {
        if (std.mem.eql(u8, value, "t")) return "true";
        if (std.mem.eql(u8, value, "f")) return "false";
    }
    return value;
}

test "typed boolean values display fully in browse and FK preview" {
    var result: db.Result = .{
        .arena = .init(std.testing.allocator),
        .boolean_columns = &.{ true, true, false, true },
        .rows = &.{&.{ "t", "f", "f", null }},
    };
    defer result.deinit();
    try std.testing.expectEqualStrings("true", displayValue(&result, 0, result.rows[0][0]));
    try std.testing.expectEqualStrings("false", displayValue(&result, 1, result.rows[0][1]));
    try std.testing.expectEqualStrings("f", displayValue(&result, 2, result.rows[0][2]));
    try std.testing.expectEqualStrings(render.null_text, displayValue(&result, 3, result.rows[0][3]));
}

test "browse column fits full boolean value" {
    var result: db.Result = .{
        .arena = .init(std.testing.allocator),
        .columns = &.{""},
        .boolean_columns = &.{true},
        .rows = &.{&.{"f"}},
    };
    defer result.deinit();
    const tv = try TableView.init(std.testing.allocator, &result, false, "x", .{ .table = "x" }, "", null);
    defer tv.deinit();
    try std.testing.expect(tv.widths.items[0] >= "false".len);
}

fn drawFooter(tv: *TableView, a: Allocator, win: vaxis.Window, last_col: usize) Allocator.Error!void {
    const r = tv.result;
    // Line 1: position / filter editor
    if (tv.editing_filter) {
        const label = tv.filterLabel();
        var segs: std.ArrayList(Segment) = .empty;
        try segs.append(a, .{ .text = label, .style = theme.accent_bold });
        const text = tv.filter_editor.text();
        if (tv.browse != null) {
            try segs.appendSlice(a, try theme.highlight(a, text, .{}));
        } else {
            try segs.append(a, .{ .text = text });
        }
        _ = win.print(segs.items, .{ .row_offset = 0, .wrap = .none });
        const cursor_col = render.displayWidth(label) + render.displayWidth(text[0..tv.filter_editor.cursor]);
        win.showCursor(@intCast(@min(cursor_col, win.width -| 1)), 0);
        win.setCursorShape(.beam);
    } else {
        var info: std.ArrayList(u8) = .empty;
        const col_name = if (r.columns.len > 0) r.columns[tv.curCol()] else "";
        if (tv.browse) |b| {
            const first = b.offset + 1;
            const last = b.offset + r.rows.len;
            if (r.rows.len == 0) {
                try info.print(a, " no rows", .{});
                if (b.total) |t| try info.print(a, " of {d}", .{t});
            } else {
                try info.print(a, " rows {d}–{d}", .{ first, last });
                if (b.total) |t| try info.print(a, " of {d}", .{t});
                try info.print(a, " · row {d}", .{b.offset + tv.row + 1});
            }
        } else if (tv.spool) |spool| {
            const total = spool.count();
            if (r.rows.len == 0) {
                try info.print(a, " no rows", .{});
            } else if (tv.view.items.len == 0) {
                try info.print(a, " rows {d}–{d} of {d}{s} · 0/{d} matched", .{ tv.spool_offset + 1, tv.spool_offset + r.rows.len, total, if (spool.truncated()) "+" else "", r.rows.len });
            } else {
                try info.print(a, " rows {d}–{d} of {d}{s} · row {d}", .{ tv.spool_offset + 1, tv.spool_offset + r.rows.len, total, if (spool.truncated()) "+" else "", tv.spool_offset + tv.row + 1 });
                if (tv.view.items.len != r.rows.len) try info.print(a, " ({d}/{d} matched)", .{ tv.view.items.len, r.rows.len });
            }
        } else {
            try info.print(a, " row {d}/{d}", .{ if (tv.view.items.len == 0) 0 else tv.row + 1, tv.view.items.len });
            if (tv.view.items.len != r.rows.len) try info.print(a, " (of {d})", .{r.rows.len});
        }
        try info.print(a, " · col {d}/{d} ", .{ tv.col + 1, tv.visible.items.len });
        const name_start = info.items.len;
        try info.appendSlice(a, col_name);
        const name_end = info.items.len;
        if (last_col < tv.visible.items.len) try info.print(a, " · {d} more →", .{tv.visible.items.len - last_col});
        if (tv.hiddenCount() > 0) try info.print(a, " · {d} hidden", .{tv.hiddenCount()});
        if (r.elapsed_ms) |ms| try info.print(a, " · {d} ms", .{ms});
        if (r.affected_rows) |n| try info.print(a, " · {d} affected", .{n});
        var segs: std.ArrayList(Segment) = .empty;
        try segs.append(a, .{ .text = info.items[0..name_start], .style = theme.bold });
        try segs.append(a, .{ .text = info.items[name_start..name_end], .style = theme.accent_bold });
        try segs.append(a, .{ .text = info.items[name_end..], .style = theme.bold });
        if (tv.notice) |n| try segs.append(a, .{ .text = try std.fmt.allocPrint(a, "  {s}", .{n}), .style = theme.warn });
        _ = win.print(segs.items, .{ .row_offset = 0, .wrap = .none });
        win.hideCursor();
    }

    if (win.height > 1) {
        const show_edit = if (tv.browse) |b|
            b.access == .full and b.kind != .clickhouse and tv.primary_key.items.len > 0 and tv.chooser == null and !tv.editing_filter and tv.fk_result == null
        else
            false;
        const hint_width = win.width -| @as(u16, if (show_edit) 10 else 0);
        const hint: []const u8 = if (tv.chooser != null)
            " space hide/show · enter jump · a all · o only · esc close"
        else if (tv.editing_filter and tv.completion.items.len > 0)
            " ↑↓ choose · tab insert · esc dismiss"
        else if (tv.editing_filter)
            " enter apply · esc cancel"
        else if (tv.fk_result != null)
            (if (win.width >= 52) " ↑↓ fields · enter full value · y copy · f/esc close" else if (win.width >= 32) " ↑↓ fields · enter full · f close" else " ↑↓ fields · f close")
        else if (tv.spool != null)
            (if (win.width >= 90) " n/p page · r refresh · / filter · s sort (this page) · y copy · e export all · q back" else if (win.width >= 44) " n/p page · r refresh · e export all · q back" else " n/p · r · q")
        else if (tv.browse == null)
            " / filter · s sort · c columns · y copy · e export · q back"
        else if (hint_width >= 87)
            " r/F5 refresh · w schema · f FK · / filter · s sort · c cols · y copy · e export · q back"
        else if (hint_width >= 55)
            " r refresh · w schema · / filter · s sort · q back"
        else if (hint_width >= 32)
            " r refresh · w schema · q back"
        else if (hint_width >= 21)
            " r refresh · q back"
        else if (hint_width >= 18)
            " r reload · q back"
        else
            " r/F5 · q";
        _ = win.print(&.{
            .{ .text = if (show_edit) " F2 edit ·" else "", .style = theme.plain },
            .{ .text = hint, .style = theme.plain },
        }, .{ .row_offset = 1, .wrap = .none });
    }
}

fn drawDetail(tv: *TableView, a: Allocator, win: vaxis.Window) Allocator.Error!void {
    const value = tv.currentValue();
    const result = if (tv.fk_detail) tv.fk_result.? else tv.result;
    const column = if (tv.fk_detail) tv.fk_field else tv.curCol();
    const w: u16 = @min(win.width -| 4, 100);
    var lines: std.ArrayList(Transcript.Line) = .empty;
    const segs: []const Segment = if (value) |v|
        &.{.{ .text = if (tv.browse != null) displayValue(result, column, v) else v }}
    else
        &.{.{ .text = "NULL", .style = theme.null_value }};
    try Transcript.wrapWithPrefix(a, &lines, segs, w -| 2, .{ .text = "" }, "");
    // title + blank line + content + borders
    const h: u16 = @intCast(@min(@as(usize, win.height -| 4), lines.items.len + 4));
    const box = win.child(.{
        .x_off = @intCast((win.width - w) / 2),
        .y_off = @intCast((win.height - h) / 2),
        .width = w,
        .height = h,
        .border = .{ .where = .all, .style = theme.border_focus },
    });
    box.clear();
    const col_name = result.columns[column];
    _ = box.print(&.{
        .{ .text = col_name, .style = theme.accent_bold },
        .{ .text = if (tv.editBlocked() == null) "  e edit · y copy · esc close · ↑↓ scroll" else "  esc close · y copy · ↑↓ scroll", .style = theme.dim },
    }, .{ .row_offset = 0, .wrap = .none });

    const body_h = box.height -| 2;
    tv.detail_scroll = @min(tv.detail_scroll, lines.items.len -| body_h);
    for (lines.items[tv.detail_scroll..], 0..) |line, i| {
        if (i >= body_h) break;
        _ = box.print(line, .{ .row_offset = @intCast(i + 2), .wrap = .none });
    }
}

fn drawCellEditor(tv: *TableView, a: Allocator, win: vaxis.Window) Allocator.Error!void {
    const w: u16 = @min(win.width -| 2, 100);
    const h: u16 = @min(win.height, 18);
    const box = win.child(.{
        .x_off = @intCast((win.width -| w) / 2),
        .y_off = @intCast((win.height -| h) / 2),
        .width = w,
        .height = h,
        .border = .{ .where = .all, .style = theme.border_focus },
    });
    box.clear();
    _ = box.print(&.{
        .{ .text = "Edit ", .style = theme.accent_bold },
        .{ .text = tv.result.columns[tv.curCol()], .style = theme.accent_bold },
        .{ .text = if (tv.cell_null) " · NULL" else "", .style = theme.null_value },
    }, .{ .wrap = .none });
    const body = box.child(.{ .y_off = 2, .height = box.height -| @as(u16, if (tv.notice == null) 4 else 5) });
    if (body.height > 0 and body.width > 0) {
        const e = &tv.filter_editor;
        const cursor_start = e.lineStart(e.cursor);
        const cursor_line = std.mem.count(u8, e.text()[0..cursor_start], "\n");
        const first = cursor_line -| (body.height - 1);
        var lines = std.mem.splitScalar(u8, e.text(), '\n');
        var index: usize = 0;
        while (lines.next()) |raw| : (index += 1) {
            if (index < first) continue;
            if (index >= first + body.height) break;
            const line = try render.singleLine(a, raw);
            var start: usize = 0;
            const y: u16 = @intCast(index - first);
            if (index == cursor_line) {
                const prefix = try render.singleLine(a, e.text()[cursor_start..e.cursor]);
                var cursor_width = render.displayWidth(prefix);
                var it = vaxis.unicode.graphemeIterator(prefix);
                while (cursor_width >= body.width) {
                    const g = it.next() orelse break;
                    cursor_width -|= render.displayWidth(g.bytes(prefix));
                    start = g.start + g.bytes(prefix).len;
                }
                body.showCursor(@intCast(@min(cursor_width, body.width - 1)), y);
                body.setCursorShape(.beam);
            }
            _ = body.printSegment(.{ .text = line[start..] }, .{ .row_offset = y, .wrap = .none });
        }
    }
    if (tv.notice) |notice| _ = box.printSegment(.{ .text = notice, .style = theme.warn }, .{ .row_offset = box.height -| 3, .wrap = .none });
    _ = box.printSegment(.{ .text = "enter save · esc cancel · ctrl+n NULL", .style = theme.dim }, .{ .row_offset = box.height -| 2, .wrap = .none });
    _ = box.printSegment(.{ .text = "ctrl+j newline · ctrl+v paste", .style = theme.dim }, .{ .row_offset = box.height -| 1, .wrap = .none });
}

/// Column chooser: a checklist of all columns over the grid.
fn drawChooser(tv: *TableView, a: Allocator, win: vaxis.Window) Allocator.Error!void {
    const ch = &tv.chooser.?;
    const cols = tv.result.columns;
    var name_w: usize = 0;
    for (cols) |c| name_w = @max(name_w, render.displayWidth(c));
    const title = "Columns";
    const w: u16 = @intCast(@min(@as(usize, win.width -| 4), @max(name_w + 8, 34)));
    const visible: usize = @min(cols.len, @as(usize, win.height -| 8), 20);
    // borders (2) + title + blank line
    const h: u16 = @intCast(visible + 4);
    const box = win.child(.{
        .x_off = @intCast((win.width -| w) / 2),
        .y_off = @intCast(@max((win.height -| h) / 3, 1)),
        .width = w,
        .height = h,
        .border = .{ .where = .all, .style = theme.border_focus },
    });
    box.clear();
    const counter = try std.fmt.allocPrint(a, "{d}/{d} shown", .{ tv.visible.items.len, cols.len });
    _ = box.print(&.{.{ .text = title, .style = theme.accent_bold }}, .{ .row_offset = 0, .col_offset = 1, .wrap = .none });
    _ = box.print(&.{.{ .text = counter, .style = theme.dim }}, .{
        .row_offset = 0,
        .col_offset = box.width -| @as(u16, @intCast(counter.len + 1)),
        .wrap = .none,
    });
    _ = box.print(&.{.{ .text = " space hide/show · enter jump", .style = theme.plain }}, .{ .row_offset = 1, .wrap = .none });

    if (visible == 0) return;
    if (ch.sel < ch.top) ch.top = ch.sel;
    if (ch.sel >= ch.top + visible) ch.top = ch.sel + 1 - visible;
    ch.top = @min(ch.top, cols.len -| visible);
    for (cols[ch.top..][0..visible], ch.top..) |name, ci| {
        const sel = ci == ch.sel;
        const row: u16 = @intCast(ci - ch.top + 2);
        const shown = !tv.hidden.items[ci];
        const style: vaxis.Style = if (sel) theme.popup_selected else .{};
        if (sel) {
            var x: u16 = 0;
            while (x < box.width) : (x += 1) box.writeCell(x, row, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
        }
        _ = box.print(&.{
            .{ .text = " ", .style = style },
            .{ .text = if (shown) "[x] " else "[ ] ", .style = .{ .fg = if (sel) .default else if (shown) theme.accent else theme.muted_color, .reverse = sel, .bold = shown } },
            .{ .text = render.fitWidth(name, box.width -| 6).text, .style = .{ .fg = if (sel or shown) .default else theme.muted_color, .reverse = sel, .bold = sel } },
        }, .{ .row_offset = row, .wrap = .none });
    }
}

test "optional TUI frame benchmark" {
    if (!@import("build_options").bench_tui) return error.SkipZigTest;
    for ([_][]const u8{ "short", "a long ASCII value that is deliberately wider than the fifty character cell limit", "日本語の顧客情報とデータベース 日本語の顧客情報とデータベース 日本語の顧客情報とデータベース" }) |value| {
        var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const a = counted.allocator();
        const row: [8]?[]const u8 = @splat(value);
        const rows: [200][]const ?[]const u8 = @splat(&row);
        var result: db.Result = .{ .arena = .init(a), .columns = &.{ "id", "name", "city", "email", "notes", "status", "created", "updated" }, .rows = &rows };
        defer result.deinit();
        const tv = try TableView.init(a, &result, false, "bench", .{ .table = "bench" }, "", null);
        defer tv.deinit();
        var screen = try vaxis.Screen.init(a, .{ .cols = 120, .rows = 40, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(a);
        const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 120, .height = 40, .screen = &screen };
        for (0..200) |i| {
            tv.row = i;
            tv.col = i % 8;
            try tv.draw(win);
        }
        const before = counted.allocations;
        const start = std.Io.Timestamp.now(std.testing.io, .awake);
        for (0..2000) |i| {
            tv.row = i % 200;
            tv.col = i % 8;
            try tv.draw(win);
        }
        const elapsed = start.untilNow(std.testing.io, .awake).toMicroseconds();
        std.debug.print("\nTUI {s}: 2000 frames, {d} us, {d} backing allocations, {d} scratch bytes\n", .{ value[0..@min(value.len, 12)], elapsed, counted.allocations - before, tv.frame_arena.queryCapacity() });
    }
}

test "browse allocation failures preserve owned filter and sort" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = failing.allocator();
    var result: db.Result = .{ .arena = .init(a), .columns = &.{ "id", "name" }, .rows = &.{&.{ "1", "Ada" }} };
    defer result.deinit();
    const tv = try TableView.init(a, &result, false, "t", .{ .table = "t", .filter = "id=1", .order = .{ .column = "id" } }, "", null);
    defer tv.deinit();
    try tv.filter_editor.setText("id=2");
    tv.editing_filter = true;
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, tv.handleFilterKey(.{ .codepoint = vaxis.Key.enter }));
    try std.testing.expectEqualStrings("id=1", tv.browse.?.filter);
    tv.col = 1;
    try std.testing.expectError(error.OutOfMemory, tv.toggleSort());
    try std.testing.expectEqualStrings("id", tv.browse.?.order.?.column);
    try std.testing.expect(!tv.browse.?.order.?.descending);
    tv.col = 0;
    _ = try tv.toggleSort();
    try std.testing.expect(tv.browse.?.order.?.descending);
    _ = try tv.toggleSort();
    try std.testing.expect(tv.browse.?.order == null);
}

test "column chooser clamps top when terminal grows or shrinks to zero visible rows" {
    const a = std.testing.allocator;
    const cols = [_][]const u8{ "c0", "c1", "c2", "c3", "c4", "c5", "c6", "c7", "c8", "c9", "c10", "c11" };
    var result: db.Result = .{ .arena = .init(a), .columns = &cols, .rows = &.{} };
    defer result.deinit();
    const tv = try TableView.init(a, &result, false, "t", null, "", null);
    defer tv.deinit();
    tv.chooser = .{ .sel = 11, .top = 8 };

    // Grow taller (height 24 -> visible 12): ch.top must clamp to 0 without slice OOB.
    var tall = try vaxis.Screen.init(a, .{ .cols = 80, .rows = 24, .x_pixel = 0, .y_pixel = 0 });
    defer tall.deinit(a);
    const tall_win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 80, .height = 24, .screen = &tall };
    try tv.draw(tall_win);
    try std.testing.expectEqual(@as(usize, 0), tv.chooser.?.top);

    // Very short terminal (height 8 -> visible 0): must not panic.
    var tiny = try vaxis.Screen.init(a, .{ .cols = 80, .rows = 8, .x_pixel = 0, .y_pixel = 0 });
    defer tiny.deinit(a);
    const tiny_win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 80, .height = 8, .screen = &tiny };
    try tv.draw(tiny_win);
}

test "setPrimaryKey cleans up partial allocations on OOM" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(a: Allocator) !void {
            var result: db.Result = .{ .arena = .init(a), .columns = &.{ "a", "b", "c" }, .rows = &.{} };
            defer result.deinit();
            const tv = try TableView.init(a, &result, false, "t", .{ .table = "t" }, "", null);
            defer tv.deinit();
            try tv.setPrimaryKey(&.{ "a", "b", "c" });
        }
    }.run, .{});
}

test "filter completion respects dialect comments and browse rollback restores failed reloads" {
    const a = std.testing.allocator;
    var result: db.Result = .{ .arena = .init(a), .columns = &.{ "id", "name" }, .rows = &.{&.{ "1", "Ada" }} };
    defer result.deinit();
    const tv = try TableView.init(a, &result, false, "t", .{
        .table = "t",
        .kind = .mysql,
        .filter = "id = 1",
        .order = .{ .column = "id", .descending = false },
        .offset = 50,
        .total = 100,
        .page_size = 1,
    }, "", null);
    defer tv.deinit();

    // MySQL '#' comment suppresses column and operator completion.
    tv.editing_filter = true;
    try tv.filter_editor.setText("id = 1 # nam");
    try tv.updateCompletion();
    try std.testing.expectEqual(@as(usize, 0), tv.completion.items.len);
    tv.editing_filter = false;

    // Filter change rollback restores old filter, offset and total.
    _ = try tv.handleKey(.{ .codepoint = '/' });
    try tv.filter_editor.setText("broken =");
    try std.testing.expect((try tv.handleKey(.{ .codepoint = vaxis.Key.enter })) == .reload);
    try std.testing.expectEqualStrings("broken =", tv.browse.?.filter);
    try std.testing.expectEqual(@as(usize, 0), tv.browse.?.offset);
    tv.revertPendingBrowse();
    try std.testing.expectEqualStrings("id = 1", tv.browse.?.filter);
    try std.testing.expectEqual(@as(usize, 50), tv.browse.?.offset);
    try std.testing.expectEqual(@as(?u64, 100), tv.browse.?.total);

    // Sort flip rollback restores descending=false and offset=50.
    try std.testing.expect((try tv.handleKey(.{ .codepoint = 's' })) == .reload);
    try std.testing.expect(tv.browse.?.order.?.descending);
    tv.revertPendingBrowse();
    try std.testing.expect(!tv.browse.?.order.?.descending);
    try std.testing.expectEqual(@as(usize, 50), tv.browse.?.offset);

    // Sort column replacement rollback restores previous column and frees new column.
    tv.col = 1;
    try std.testing.expect((try tv.handleKey(.{ .codepoint = 's' })) == .reload);
    try std.testing.expectEqualStrings("name", tv.browse.?.order.?.column);
    tv.revertPendingBrowse();
    try std.testing.expectEqualStrings("id", tv.browse.?.order.?.column);
    try std.testing.expectEqual(@as(usize, 50), tv.browse.?.offset);

    // Page navigation rollback restores offset=50.
    try std.testing.expect((try tv.handleKey(.{ .codepoint = 'n' })) == .reload);
    try std.testing.expectEqual(@as(usize, 51), tv.browse.?.offset);
    tv.revertPendingBrowse();
    try std.testing.expectEqual(@as(usize, 50), tv.browse.?.offset);
}

test "corrupt spool page does not leave phantom page history" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const spool = try Spool.create(a, std.testing.io, .{ .spill_dir = tmp.dir, .memory_bytes = 1024 * 1024, .page_rows = 64 });
    defer spool.release();
    try spool.setColumns(&.{"id"});
    var id_buf: [24]u8 = undefined;
    for (0..1500) |i| {
        const id_text = std.fmt.bufPrint(&id_buf, "{d}", .{i}) catch unreachable;
        try spool.append(&.{&.{id_text}});
    }
    const tv = try TableView.initSpool(a, spool, "Result", "", null);
    defer tv.deinit();
    try std.testing.expectEqual(@as(usize, spool_page_rows), tv.result.rows.len);
    tv.spool_offset = 300;
    // The next page starts at row 1300, which lives in the page starting at row 1280.
    const page = &spool.pages.items[20];
    const data = page.data orelse return error.TestUnexpectedResult;
    @memset(data[0..@min(data.len, 9)], 0xff);
    const action = try tv.nextPage();
    try std.testing.expectEqualStrings("cannot read the spooled rows", action.notice);
    try std.testing.expectEqual(@as(usize, 0), tv.spool_history.items.len);
    try std.testing.expectEqual(@as(u64, 300), tv.spool_offset);
}

test "column visibility allocation failure keeps hidden and visible in sync" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = failing.allocator();
    const cols = [_][]const u8{ "a", "b", "c" };
    const rows = [_][]const ?[]const u8{&.{ "1", "2", "3" }};
    var result: db.Result = .{ .arena = .init(a), .columns = &cols, .rows = &rows };
    defer result.deinit();
    const tv = try TableView.init(a, &result, false, "t", null, "", null);
    defer tv.deinit();

    _ = try tv.toggleColumn(1);
    try std.testing.expectEqualSlices(bool, &.{ false, true, false }, tv.hidden.items);
    try std.testing.expectEqualSlices(usize, &.{ 0, 2 }, tv.visible.items);
    tv.visible.shrinkAndFree(a, tv.visible.items.len);

    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try std.testing.expectError(error.OutOfMemory, tv.toggleColumn(1));
    try std.testing.expectEqualSlices(bool, &.{ false, true, false }, tv.hidden.items);
    try std.testing.expectEqualSlices(usize, &.{ 0, 2 }, tv.visible.items);

    tv.chooser = .{ .sel = 1, .top = 0 };
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try std.testing.expectError(error.OutOfMemory, tv.handleChooserKey(.{ .codepoint = vaxis.Key.enter }));
    try std.testing.expectEqualSlices(bool, &.{ false, true, false }, tv.hidden.items);
    try std.testing.expectEqualSlices(usize, &.{ 0, 2 }, tv.visible.items);
    try std.testing.expect(tv.chooser != null);

    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try std.testing.expectError(error.OutOfMemory, tv.handleChooserKey(.{ .codepoint = 'a' }));
    try std.testing.expectEqualSlices(bool, &.{ false, true, false }, tv.hidden.items);
    try std.testing.expectEqualSlices(usize, &.{ 0, 2 }, tv.visible.items);

    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    _ = try tv.handleChooserKey(.{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqualSlices(bool, &.{ false, false, false }, tv.hidden.items);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 2 }, tv.visible.items);
    try std.testing.expect(tv.chooser == null);

    _ = try tv.toggleColumn(1);
    _ = try tv.toggleColumn(2);
    try std.testing.expectEqualSlices(usize, &.{0}, tv.visible.items);
    tv.visible.shrinkAndFree(a, tv.visible.items.len);
    tv.chooser = .{ .sel = 2, .top = 0 };
    _ = try tv.handleChooserKey(.{ .codepoint = 'o' });
    try std.testing.expectEqualSlices(bool, &.{ true, true, false }, tv.hidden.items);
    try std.testing.expectEqualSlices(usize, &.{2}, tv.visible.items);
    try std.testing.expectEqual(@as(usize, 0), tv.col);
    try std.testing.expectEqual(@as(usize, 0), tv.left);
}

test "filtering reuses the full sorted order without allocating" {
    var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = counted.allocator();
    var result = blk: {
        var b = db.ResultBuilder.init(a);
        errdefer b.deinit();
        try b.setColumns(&.{"value"});
        try b.addRow(&.{"12"}, .{});
        try b.addRow(&.{"2"}, .{});
        try b.addRow(&.{"10"}, .{});
        break :blk b.finish();
    };
    defer result.deinit();
    const tv = try TableView.init(a, &result, false, "", null, "", null);
    defer tv.deinit();
    _ = try tv.toggleSort();
    try tv.local_filter.append(a, '1');
    counted.fail_index = counted.alloc_index;
    try tv.rebuild();
    try std.testing.expectEqualSlices(usize, &.{ 2, 0 }, tv.view.items);
    tv.local_filter.clearRetainingCapacity();
    try tv.rebuild();
    try std.testing.expectEqualSlices(usize, &.{ 1, 2, 0 }, tv.view.items);
}

test "scrollWheel moves viewport and supports horizontal scroll and filter shortcuts" {
    const a = std.testing.allocator;
    var b = db.ResultBuilder.init(a);
    errdefer b.deinit();
    try b.setColumns(&.{ "id", "name", "email" });
    for (0..12) |i| {
        var buf: [16]u8 = undefined;
        const id = try std.fmt.bufPrint(&buf, "{d}", .{i});
        try b.addRow(&.{ id, "user", "a@b.c" }, .{});
    }
    var result = b.finish();
    defer result.deinit();
    const tv = try TableView.init(a, &result, false, "users", null, "", null);
    defer tv.deinit();
    tv.page_rows = 4;
    tv.row = 2;

    // Wheel down scrolls viewport (top) while keeping selection inside visible range.
    try std.testing.expect(tv.scrollWheel(3, 0));
    try std.testing.expectEqual(@as(usize, 3), tv.top);
    try std.testing.expectEqual(@as(usize, 3), tv.row);

    // Horizontal wheel moves column cursor.
    try std.testing.expect(tv.scrollWheel(0, 1));
    try std.testing.expectEqual(@as(usize, 1), tv.col);

    // Filter editor supports Alt+Left, Alt+Backspace, and Ctrl+K.
    _ = try tv.handleKey(.{ .codepoint = '/' });
    try tv.filter_editor.setText("one two three");
    _ = try tv.handleKey(.{ .codepoint = vaxis.Key.left, .mods = .{ .alt = true } });
    _ = try tv.handleKey(.{ .codepoint = 'k', .mods = .{ .ctrl = true } });
    try std.testing.expectEqualStrings("one two ", tv.filter_editor.text());
    _ = try tv.handleKey(.{ .codepoint = vaxis.Key.backspace, .mods = .{ .alt = true } });
    try std.testing.expectEqualStrings("one ", tv.filter_editor.text());
}
