//! The scrollback of commands and their results, laid out into lines that fit
//! the current width. Layout is cached per entry and redone on resize.

const std = @import("std");
const Allocator = std.mem.Allocator;
const vaxis = @import("vaxis");
const Segment = vaxis.Segment;
const Style = vaxis.Style;
const db = @import("../db/db.zig");
const lexer = @import("../sql/lexer.zig");
const render = @import("../render.zig");
const theme = @import("theme.zig");
const Spool = @import("Spool.zig");

const Transcript = @This();

pub const Line = []const Segment;

pub const MessageKind = enum { info, ok, err, dim, warn };

pub const Content = union(enum) {
    /// A command or SQL typed by the user.
    input: []const u8,
    result: struct {
        result: db.Result,
        elapsed_ms: i64,
        /// Optional heading, e.g. "Tables" or the statement for multi-statement runs.
        title: ?[]const u8 = null,
        /// Row count before `compact` dropped the rows the feed never shows.
        total_rows: ?usize = null,
        /// Full-screen schema views show every retained row.
        expanded: bool = false,
        /// Rows are still arriving; the status line shows progress instead of the final status.
        streaming: bool = false,
        /// Every row of a result too large to keep in `result`, which then holds
        /// only the preview. Owned by the entry.
        spool: ?*Spool = null,
    },
    message: struct { kind: MessageKind, text: []const u8 },
    /// SQL source shown with highlighting (function/view definitions).
    code: []const u8,
    /// Free-form pre-styled lines (help, welcome banner).
    lines: []const Line,
};

pub const Entry = struct {
    arena: std.heap.ArenaAllocator,
    content: Content,
    layout_arena: std.heap.ArenaAllocator,
    layout: []const Line = &.{},
    layout_width: u16 = 0,
    retained_bytes: usize = 0,

    fn deinit(e: *Entry) void {
        if (e.content == .result) {
            e.content.result.result.deinit();
            if (e.content.result.spool) |spool| spool.release();
        }
        e.layout_arena.deinit();
        e.arena.deinit();
    }
};

/// Max rows of a result shown inline; the rest is in the table viewer.
pub const inline_rows = 50;
pub const max_col_width = 40;
pub const max_entries = 200;
pub const max_retained_bytes = 64 * 1024 * 1024;

fn checkedCellCount(columns: usize, rows: usize) Allocator.Error!usize {
    return std.math.mul(usize, columns, rows) catch error.OutOfMemory;
}

fn checkedSizeAdd(left: usize, right: usize) Allocator.Error!usize {
    return std.math.add(usize, left, right) catch error.OutOfMemory;
}

gpa: Allocator,
entries: std.ArrayList(*Entry) = .empty,
/// Lines scrolled up from the bottom.
scroll: usize = 0,
/// Total line count from the last draw, used to clamp scrolling.
total_lines: usize = 0,
layout_width: u16 = 0,
layout_dirty: bool = true,
layout_complete: bool = true,
retained_bytes: usize = 0,
/// The result that rows are currently streaming into, if any.
live_entry: ?*Entry = null,

pub fn init(gpa: Allocator) Transcript {
    return .{ .gpa = gpa };
}

pub fn deinit(t: *Transcript) void {
    for (t.entries.items) |e| {
        e.deinit();
        t.gpa.destroy(e);
    }
    t.entries.deinit(t.gpa);
}

pub fn clear(t: *Transcript) void {
    for (t.entries.items) |e| {
        e.deinit();
        t.gpa.destroy(e);
    }
    t.entries.clearRetainingCapacity();
    t.live_entry = null;
    t.scroll = 0;
    t.total_lines = 0;
    t.layout_dirty = true;
    t.layout_complete = true;
    t.retained_bytes = 0;
}

/// Adds an entry; string data in `content` is copied.
pub fn add(t: *Transcript, content: Content) Allocator.Error!void {
    const e = try t.gpa.create(Entry);
    errdefer t.gpa.destroy(e);
    e.* = .{ .arena = .init(t.gpa), .layout_arena = .init(t.gpa), .content = undefined };
    errdefer e.arena.deinit();
    errdefer e.layout_arena.deinit();
    const a = e.arena.allocator();
    e.content = switch (content) {
        .input => |s| .{ .input = try a.dupe(u8, s) },
        .result => |r| .{ .result = .{
            .result = r.result,
            .elapsed_ms = r.elapsed_ms,
            .title = if (r.title) |s| try a.dupe(u8, s) else null,
            .total_rows = r.total_rows,
            .expanded = r.expanded,
            .streaming = r.streaming,
            .spool = r.spool,
        } },
        .message => |m| .{ .message = .{ .kind = m.kind, .text = try a.dupe(u8, m.text) } },
        .code => |s| .{ .code = try a.dupe(u8, s) },
        .lines => |lines| .{ .lines = try dupeLines(a, lines) },
    };
    e.retained_bytes = switch (e.content) {
        .input => |s| s.len,
        .result => |r| r.result.retained_bytes +| spoolBytes(r.spool),
        .message => |m| m.text.len,
        .code => |s| s.len,
        .lines => |lines| blk: {
            var size: usize = 0;
            for (lines) |line| for (line) |segment| {
                size +|= segment.text.len;
            };
            break :blk size;
        },
    };
    try t.entries.append(t.gpa, e);
    t.retained_bytes +|= e.retained_bytes;
    if (e.content == .result and e.content.result.streaming) t.live_entry = e;
    t.scroll = 0;
    t.layout_dirty = true;
    t.layout_complete = false;
}

/// Memory a spool may keep resident; the rest of its rows live in a temporary file.
fn spoolBytes(spool: ?*Spool) usize {
    const s = spool orelse return 0;
    return s.residentBytes();
}

/// Refreshes the streaming result: `preview` (when given) replaces the shown
/// rows, `total_rows` and `elapsed_ms` feed the progress line. Returns false,
/// leaving `preview` with the caller, when no result is streaming.
pub fn updateLive(t: *Transcript, preview: ?db.Result, total_rows: usize, elapsed_ms: i64) bool {
    const e = t.live_entry orelse return false;
    const c = &e.content.result;
    if (preview) |p| {
        c.result.deinit();
        c.result = p;
    }
    t.retained_bytes -|= e.retained_bytes;
    e.retained_bytes = c.result.retained_bytes +| spoolBytes(c.spool);
    t.retained_bytes +|= e.retained_bytes;
    c.total_rows = total_rows;
    c.elapsed_ms = elapsed_ms;
    t.invalidate(e);
    return true;
}

/// Ends streaming: `result` is the final display copy. A null `total_rows`
/// means `result` holds every row; `spool` is then released. Returns false,
/// leaving `result` with the caller, when no result is streaming.
pub fn finishLive(t: *Transcript, result: db.Result, total_rows: ?usize, elapsed_ms: i64) bool {
    const e = t.live_entry orelse return false;
    const c = &e.content.result;
    c.result.deinit();
    c.result = result;
    c.total_rows = total_rows;
    c.elapsed_ms = elapsed_ms;
    c.streaming = false;
    if (total_rows == null) if (c.spool) |spool| {
        spool.release();
        c.spool = null;
    };
    t.retained_bytes -|= e.retained_bytes;
    e.retained_bytes = result.retained_bytes +| spoolBytes(c.spool);
    t.retained_bytes +|= e.retained_bytes;
    t.live_entry = null;
    t.invalidate(e);
    return true;
}

fn invalidate(t: *Transcript, e: *Entry) void {
    e.layout = &.{};
    e.layout_width = 0;
    t.layout_dirty = true;
    t.layout_complete = false;
}

/// Older results keep only the rows the feed shows: ctrl+o opens just the
/// newest one. Like `prune`, call only when no table view borrows a result.
pub fn compact(t: *Transcript) Allocator.Error!void {
    const newest = t.lastResult();
    for (t.entries.items) |e| {
        if (e.content != .result) continue;
        if (e == t.live_entry) continue;
        const r = &e.content.result.result;
        if (r == newest) continue;
        if (e.content.result.spool) |spool| {
            // The preview copy is already compact; only the newest result stays openable.
            const bytes = e.retained_bytes -| r.retained_bytes;
            spool.release();
            e.content.result.spool = null;
            t.retained_bytes -|= bytes;
            e.retained_bytes -|= bytes;
        }
        if (e.content.result.total_rows != null) continue;
        try t.compactEntry(e);
    }
}

fn compactEntry(t: *Transcript, e: *Entry) Allocator.Error!void {
    const old = &e.content.result.result;
    var arena: std.heap.ArenaAllocator = .init(t.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    // Everything is copied before `arena` is moved into the new Result.
    const columns = try a.alloc([]const u8, old.columns.len);
    for (columns, old.columns) |*dst, src| dst.* = try a.dupe(u8, src);
    const boolean_columns = try a.dupe(bool, old.boolean_columns);
    const status = try a.dupe(u8, old.status);
    var bytes: usize = 0;
    const shown_rows = @min(inline_rows, old.rows.len);
    const rows = try a.alloc([]const ?[]const u8, shown_rows);
    for (rows, old.rows[0..shown_rows]) |*dst, row| {
        const cells = try a.alloc(?[]const u8, row.len);
        for (cells, row) |*cell, value| {
            cell.* = if (value) |v| blk: {
                const preview = try render.preview(a, v, max_col_width);
                break :blk if (preview.ptr == v.ptr) try a.dupe(u8, preview) else preview;
            } else null;
            bytes = try checkedSizeAdd(bytes, if (cell.*) |v| v.len else 0);
        }
        bytes = try checkedSizeAdd(bytes, try checkedCellCount(cells.len, @sizeOf(?[]const u8)));
        dst.* = cells;
    }
    const total = old.rows.len;
    var dropped = old.*;
    old.* = .{
        .arena = arena,
        .columns = columns,
        .boolean_columns = boolean_columns,
        .rows = rows,
        .affected_rows = dropped.affected_rows,
        .elapsed_ms = dropped.elapsed_ms,
        .status = status,
        .truncated = dropped.truncated,
        .retained_bytes = bytes,
    };
    dropped.deinit();
    e.content.result.total_rows = total;
    // The cached layout pointed into the dropped arena.
    _ = e.layout_arena.reset(.free_all);
    e.layout = &.{};
    e.layout_width = 0;
    t.retained_bytes -|= e.retained_bytes;
    e.retained_bytes = bytes;
    t.retained_bytes +|= bytes;
    t.layout_dirty = true;
    t.layout_complete = false;
}

test "compact stores previews even for a single large cell and preserves newest result" {
    const a = std.testing.allocator;
    var transcript: Transcript = .init(a);
    defer transcript.deinit();
    for (0..2) |_| {
        var builder = db.ResultBuilder.init(a);
        errdefer builder.deinit();
        const value = try builder.allocator().alloc(u8, 1024 * 1024);
        @memset(value, 'x');
        try builder.setColumns(&.{"large"});
        const row = try builder.allocator().alloc(?[]const u8, 1);
        row[0] = value;
        try builder.addRow(row, .{});
        try transcript.add(.{ .result = .{ .result = builder.finish(), .elapsed_ms = 0 } });
    }
    try transcript.compact();
    const older = &transcript.entries.items[0].content.result.result;
    try std.testing.expect(older.rows[0][0].?.len < 128);
    try std.testing.expect(std.mem.endsWith(u8, older.rows[0][0].?, "…"));
    try std.testing.expect(older.arena.queryCapacity() < 8192);
    try std.testing.expectEqual(@as(usize, 1024 * 1024), transcript.lastResult().?.rows[0][0].?.len);
    const capacity = older.arena.queryCapacity();
    try transcript.compact();
    try std.testing.expectEqual(capacity, older.arena.queryCapacity());
    try ensureLayout(transcript.entries.items[0], 80);
}

test "compact keeps shown rows of older results only" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    for (0..2) |_| {
        var b = db.ResultBuilder.init(gpa);
        errdefer b.deinit();
        try b.setColumns(try b.allocator().dupe([]const u8, &.{ "id", "name" }));
        for (0..inline_rows + 30) |i| {
            const row = try b.allocator().alloc(?[]const u8, 2);
            row[0] = try std.fmt.allocPrint(b.allocator(), "{d}", .{i});
            row[1] = if (i % 2 == 0) null else "x";
            try b.addRow(row, .{});
        }
        b.result.status = "80 rows";
        try transcript.add(.{ .result = .{ .result = b.finish(), .elapsed_ms = 1 } });
    }
    try transcript.compact();
    const older = transcript.entries.items[0].content.result;
    try std.testing.expectEqual(@as(usize, inline_rows), older.result.rows.len);
    try std.testing.expectEqual(@as(?usize, inline_rows + 30), older.total_rows);
    try std.testing.expectEqualStrings("49", older.result.rows[49][0].?);
    try std.testing.expect(older.result.rows[0][1] == null);
    try std.testing.expectEqualStrings("80 rows", older.result.status);
    // The newest result stays complete for ctrl+o.
    try std.testing.expectEqual(@as(usize, inline_rows + 30), transcript.lastResult().?.rows.len);
    // Layout still renders "showing 50 of 80".
    try ensureLayout(transcript.entries.items[0], 100);
    const status_line = transcript.entries.items[0].layout[transcript.entries.items[0].layout.len - 1];
    var found = false;
    for (status_line) |seg| {
        if (std.mem.indexOf(u8, seg.text, "showing 50 of 80 rows") != null) found = true;
    }
    try std.testing.expect(found);
}

fn lineContains(line: Line, needle: []const u8) bool {
    for (line) |seg| if (std.mem.indexOf(u8, seg.text, needle) != null) return true;
    return false;
}

fn previewResult(gpa: Allocator, rows: usize) !db.Result {
    var b = db.ResultBuilder.init(gpa);
    errdefer b.deinit();
    try b.setColumns(try b.allocator().dupe([]const u8, &.{ "id", "name" }));
    for (0..rows) |i| {
        const row = try b.allocator().alloc(?[]const u8, 2);
        row[0] = try std.fmt.allocPrint(b.allocator(), "{d}", .{i});
        row[1] = "x";
        try b.addRow(row, .{});
    }
    b.result.status = "done";
    return b.finish();
}

test "a streaming result shows progress, grows in place and settles on finish" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    const spool = try Spool.create(gpa, std.testing.io, .{});
    defer spool.release();
    try spool.setColumns(&.{ "id", "name" });
    try transcript.add(.{ .input = "select * from big" });
    try transcript.add(.{ .result = .{ .result = try previewResult(gpa, 2), .elapsed_ms = 5, .total_rows = 2, .streaming = true, .spool = spool.retain() } });
    try std.testing.expect(transcript.live_entry != null);
    const entry = transcript.entries.items[1];
    try ensureLayout(entry, 100);
    try std.testing.expect(lineContains(entry.layout[entry.layout.len - 1], "streaming · 2 rows · 5 ms"));
    try std.testing.expect(!lineContains(entry.layout[entry.layout.len - 1], "showing"));

    try std.testing.expect(transcript.updateLive(null, 12_345, 80));
    try ensureLayout(entry, 100);
    const progress = entry.layout[entry.layout.len - 1];
    try std.testing.expect(lineContains(progress, "streaming · 12345 rows · 80 ms"));
    try std.testing.expect(lineContains(progress, "showing 2"));
    try std.testing.expect(lineContains(progress, "ctrl+c to stop"));
    try std.testing.expectEqual(@as(usize, 2 + 5), entry.layout.len);

    try std.testing.expect(transcript.updateLive(try previewResult(gpa, 5), 12_345, 90));
    try ensureLayout(entry, 100);
    try std.testing.expectEqual(@as(usize, 5 + 5), entry.layout.len);

    // Fits in the preview: the spool is released and the plain status returns.
    try std.testing.expect(transcript.finishLive(try previewResult(gpa, 5), null, 95));
    try std.testing.expect(transcript.live_entry == null);
    try std.testing.expect(transcript.lastSpool() == null);
    try std.testing.expectEqual(@as(u32, 1), spool.refs.load(.monotonic));
    try ensureLayout(entry, 100);
    const done = entry.layout[entry.layout.len - 1];
    try std.testing.expect(lineContains(done, "done · 95 ms"));
    try std.testing.expect(!lineContains(done, "streaming"));
}

test "finishing a large result keeps its spool until a newer result arrives" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    const spool = try Spool.create(gpa, std.testing.io, .{});
    defer spool.release();
    try spool.setColumns(&.{ "id", "name" });
    try transcript.add(.{ .result = .{ .result = try previewResult(gpa, 3), .elapsed_ms = 1, .total_rows = 3, .streaming = true, .spool = spool.retain() } });
    try spool.append(&.{&.{ "1", "row" }});
    try std.testing.expect(transcript.finishLive(try previewResult(gpa, inline_rows), 90_000, 2_000));
    const retained = transcript.entries.items[0].retained_bytes;
    try std.testing.expectEqual(transcript.lastResult().?.retained_bytes + spool.residentBytes(), retained);
    try spool.append(&.{&.{ "2", "later" }});
    try std.testing.expect(transcript.lastSpool() == spool);
    try std.testing.expectEqual(@as(u32, 2), spool.refs.load(.monotonic));
    const entry = transcript.entries.items[0];
    try ensureLayout(entry, 100);
    try std.testing.expect(lineContains(entry.layout[entry.layout.len - 1], "showing 50 of 90000 rows"));

    // Compacting while it is the newest result must not touch it.
    try transcript.compact();
    try std.testing.expect(transcript.lastSpool() == spool);
    try transcript.add(.{ .result = .{ .result = try previewResult(gpa, 1), .elapsed_ms = 1 } });
    try transcript.compact();
    try std.testing.expect(transcript.lastSpool() == null);
    try std.testing.expectEqual(@as(u32, 1), spool.refs.load(.monotonic));
    try std.testing.expectEqual(entry.content.result.result.retained_bytes, entry.retained_bytes);
    // The older entry still shows its 50 preview rows.
    try std.testing.expectEqual(@as(usize, inline_rows), entry.content.result.result.rows.len);
    try std.testing.expectEqual(@as(?usize, 90_000), entry.content.result.total_rows);
}

test "clearing the transcript forgets the live result" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    try transcript.add(.{ .result = .{ .result = try previewResult(gpa, 1), .elapsed_ms = 1, .total_rows = 1, .streaming = true } });
    transcript.clear();
    try std.testing.expect(transcript.live_entry == null);
    try std.testing.expect(!transcript.updateLive(null, 5, 5));
    var unused = try previewResult(gpa, 1);
    defer unused.deinit();
    try std.testing.expect(!transcript.finishLive(unused, null, 1));
    try std.testing.expectEqual(@as(usize, 0), transcript.entries.items.len);
}

/// Drops old entries after the App has released any borrowed table result.
pub fn prune(t: *Transcript) void {
    while (t.entries.items.len > 1 and
        (t.entries.items.len > max_entries or t.retained_bytes > max_retained_bytes))
    {
        const oldest = t.entries.orderedRemove(0);
        if (t.live_entry == oldest) t.live_entry = null;
        t.retained_bytes -= oldest.retained_bytes;
        oldest.deinit();
        t.gpa.destroy(oldest);
        t.layout_dirty = true;
        t.layout_complete = false;
    }
}

test "layout rebuild releases oversized scratch capacity" {
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    var transcript: Transcript = .init(std.testing.allocator);
    defer transcript.deinit();
    try transcript.add(.{ .input = "select 1" });
    const entry = transcript.entries.items[0];
    try ensureLayout(entry, 80);
    _ = try entry.layout_arena.allocator().alloc(u8, render.scratch_limit * 4);
    try std.testing.expect(entry.layout_arena.queryCapacity() > render.scratch_limit);
    try ensureLayout(entry, 79);
    try std.testing.expect(entry.layout.len > 0);
    try std.testing.expect(entry.layout_arena.queryCapacity() <= render.scratch_limit);
    const large = try entry.arena.allocator().alloc(u8, render.scratch_limit * 4);
    @memset(large, 'x');
    entry.content.input = large;
    entry.layout_arena.child_allocator = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, ensureLayout(entry, 80));
    try std.testing.expectEqual(@as(usize, 0), entry.layout.len);
    try std.testing.expectEqual(@as(u16, 0), entry.layout_width);
    entry.layout_arena.child_allocator = std.testing.allocator;
    entry.content.input = "select 1";
    try ensureLayout(entry, 79);
    try std.testing.expect(entry.layout.len > 0);
}

test "narrow result layout clips measured cells to the forced width" {
    const a = std.testing.allocator;
    var transcript: Transcript = .init(a);
    defer transcript.deinit();
    var builder = db.ResultBuilder.init(a);
    errdefer builder.deinit();
    try builder.setColumns(&.{"value"});
    const row = try builder.allocator().alloc(?[]const u8, 1);
    row[0] = "abc";
    try builder.addRow(row, .{});
    try transcript.add(.{ .result = .{ .result = builder.finish(), .elapsed_ms = 0 } });
    const entry = transcript.entries.items[0];
    try ensureLayout(entry, 8);
    try std.testing.expectEqualStrings("ab", entry.layout[3][2].text);
}

test "prune old transcript entries" {
    var transcript: Transcript = .init(std.testing.allocator);
    defer transcript.deinit();
    for (0..max_entries + 1) |_| try transcript.add(.{ .input = "select 1" });
    transcript.prune();
    try std.testing.expectEqual(@as(usize, max_entries), transcript.entries.items.len);
}

pub fn addMessage(t: *Transcript, kind: MessageKind, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    const s = try std.fmt.allocPrint(t.gpa, fmt, args);
    defer t.gpa.free(s);
    try t.add(.{ .message = .{ .kind = kind, .text = s } });
}

fn dupeLines(a: Allocator, lines: []const Line) Allocator.Error![]const Line {
    const out = try a.alloc(Line, lines.len);
    for (lines, out) |line, *o| {
        const segs = try a.alloc(Segment, line.len);
        for (line, segs) |s, *d| d.* = .{ .text = try a.dupe(u8, s.text), .style = s.style };
        o.* = segs;
    }
    return out;
}

/// The newest result entry that has rows.
pub fn lastEntry(t: *const Transcript) ?*Entry {
    var i = t.entries.items.len;
    while (i > 0) {
        i -= 1;
        const e = t.entries.items[i];
        if (e.content == .result and e.content.result.result.hasRows()) return e;
    }
    return null;
}

/// The newest result with rows. For a spooled result this is only the preview;
/// use `lastSpool` for every row.
pub fn lastResult(t: *const Transcript) ?*db.Result {
    const e = t.lastEntry() orelse return null;
    return &e.content.result.result;
}

/// The spool behind the newest result, when that result was too large to keep whole.
pub fn lastSpool(t: *const Transcript) ?*Spool {
    const e = t.lastEntry() orelse return null;
    return e.content.result.spool;
}

pub fn scrollBy(t: *Transcript, delta: isize, viewport: u16) void {
    if (delta < 0) {
        t.scroll -|= @intCast(-delta);
        if (t.scroll == 0) t.layout_complete = false;
    } else if (t.layout_complete) {
        const max = t.total_lines -| viewport;
        t.scroll = @min(t.scroll + @as(usize, @intCast(delta)), max);
    } else {
        t.scroll +|= @intCast(delta);
    }
}

pub fn draw(t: *Transcript, win: vaxis.Window) Allocator.Error!void {
    if (win.height == 0 or win.width == 0) return;
    if (t.layout_dirty or t.layout_width != win.width or !t.layout_complete) {
        if (t.layout_width != win.width) {
            t.layout_width = win.width;
            t.layout_complete = false;
        }
        const needed = t.scroll +| win.height;
        var laid_out: usize = 0;
        var i = t.entries.items.len;
        while (i > 0) {
            i -= 1;
            const e = t.entries.items[i];
            try ensureLayout(e, win.width);
            laid_out += e.layout.len;
            if (i + 1 < t.entries.items.len and gapAfter(e, t.entries.items[i + 1])) laid_out += 1;
            if (laid_out >= needed and i > 0) break;
        }
        // Keep recent layouts warm. Older entries can rebuild from their content.
        for (t.entries.items[0..i -| 8]) |entry| {
            if (entry.layout.len == 0) continue;
            entry.layout = &.{};
            entry.layout_width = 0;
            _ = entry.layout_arena.reset(.free_all);
        }
        t.total_lines = laid_out;
        if (i == 0) t.layout_complete = true;
        t.layout_dirty = false;
    }
    if (t.layout_complete) {
        t.scroll = @min(t.scroll, t.total_lines -| win.height);
    }

    // Walk lines from the bottom up and draw those inside the viewport.
    const bottom_skip = t.scroll;
    var row: isize = @as(isize, win.height) - 1;
    var skipped: usize = 0;
    var i = t.entries.items.len;
    outer: while (i > 0) {
        i -= 1;
        const e = t.entries.items[i];
        const gap: usize = if (i + 1 < t.entries.items.len and gapAfter(e, t.entries.items[i + 1])) 1 else 0;
        // gap line
        if (gap == 1) {
            if (skipped < bottom_skip) skipped += 1 else {
                row -= 1;
                if (row < 0) break :outer;
            }
        }
        var l = e.layout.len;
        while (l > 0) {
            l -= 1;
            if (skipped < bottom_skip) {
                skipped += 1;
                continue;
            }
            _ = win.print(e.layout[l], .{ .row_offset = @intCast(row), .wrap = .none });
            row -= 1;
            if (row < 0) break :outer;
        }
    }
}

fn gapAfter(e: *const Entry, next: *const Entry) bool {
    // Separate expanded schema sections (Columns, Indexes, Constraints/Engine).
    if (e.content == .result and e.content.result.expanded) return true;
    // Keep a command visually attached to its output.
    return next.content == .input or next.content == .lines;
}

fn ensureLayout(e: *Entry, width: u16) Allocator.Error!void {
    if (e.layout_width == width and e.layout.len > 0) return;
    e.layout = &.{};
    e.layout_width = 0;
    _ = e.layout_arena.reset(.{ .retain_with_limit = render.scratch_limit });
    const a = e.layout_arena.allocator();
    var lines: std.ArrayList(Line) = .empty;
    switch (e.content) {
        .input => |s| {
            var w = try LineWrapper.init(a, &lines, width, .{ .text = "> ", .style = theme.accent_bold }, "  ");
            try w.pushHighlighted(s, .sql);
            try w.finish();
        },
        .message => |m| {
            const style: Style = switch (m.kind) {
                .info => theme.plain,
                .ok => theme.ok,
                .err => theme.err,
                .dim => theme.dim,
                .warn => theme.warn,
            };
            const segs = try a.dupe(Segment, &.{.{ .text = m.text, .style = style }});
            try wrapWithPrefix(a, &lines, segs, width, .{ .text = "  └ ", .style = theme.dim }, "    ");
        },
        .code => |s| {
            var w = try LineWrapper.init(a, &lines, width, .{ .text = "  ", .style = .{} }, "  ");
            try w.pushHighlighted(s, .sql);
            try w.finish();
        },
        .lines => |ls| {
            for (ls) |line| try lines.append(a, line);
        },
        .result => |r| try layoutResult(a, &lines, r.result, r.total_rows orelse r.result.rows.len, r.elapsed_ms, r.title, width, r.expanded, r.streaming),
    }
    e.layout = lines.items;
    e.layout_width = width;
}

const CellHighlight = enum {
    plain,
    sql,
    sql_type,
    key_badge,
    keyword_badge,
};

fn keyBadgeStyle(text: []const u8) Style {
    if (std.mem.eql(u8, text, "PK") or std.mem.eql(u8, text, "PRI")) return .{ .fg = theme.warn_color, .bold = true };
    if (std.mem.eql(u8, text, "UNI") or std.mem.eql(u8, text, "UQ")) return .{ .fg = .{ .index = 5 }, .bold = true };
    if (std.mem.eql(u8, text, "MUL") or std.mem.eql(u8, text, "FK")) return .{ .fg = theme.fk_color, .bold = true };
    if (std.mem.eql(u8, text, "sort")) return theme.sqlStyle(.keyword);
    return theme.plain;
}

fn tokenStyle(tag: lexer.Tag, mode: CellHighlight) Style {
    return switch (mode) {
        .plain, .key_badge => theme.plain,
        .keyword_badge => theme.sqlStyle(.keyword),
        .sql => theme.sqlStyle(tag),
        .sql_type => switch (tag) {
            .builtin, .identifier, .keyword => theme.sqlStyle(.builtin),
            .number => theme.sqlStyle(.number),
            .string => theme.sqlStyle(.string),
            .quoted_identifier => theme.sqlStyle(.quoted_identifier),
            .punctuation => theme.dim,
            .operator => theme.sqlStyle(.operator),
            .comment => theme.sqlStyle(.comment),
            .parameter => theme.sqlStyle(.parameter),
            .whitespace => theme.plain,
        },
    };
}

fn cellHighlight(title: ?[]const u8, column: []const u8) CellHighlight {
    if (title) |t| {
        if (std.mem.eql(u8, t, "Columns")) {
            if (std.mem.eql(u8, column, "type")) return .sql_type;
            if (std.mem.eql(u8, column, "key")) return .key_badge;
            if (std.mem.eql(u8, column, "default")) return .sql;
            return .plain;
        }
        if (std.mem.eql(u8, t, "Indexes")) {
            if (std.mem.eql(u8, column, "uniq")) return .keyword_badge;
            if (std.mem.eql(u8, column, "type")) return .sql_type;
            if (std.mem.eql(u8, column, "definition") or
                std.mem.eql(u8, column, "columns") or
                std.mem.eql(u8, column, "expr")) return .sql;
            return .plain;
        }
        if (std.mem.eql(u8, t, "Constraints")) {
            if (std.mem.eql(u8, column, "definition") or
                std.mem.eql(u8, column, "references") or
                std.mem.eql(u8, column, "on_update") or
                std.mem.eql(u8, column, "on_delete")) return .sql;
            return .plain;
        }
        if (std.mem.eql(u8, t, "Engine")) {
            if (std.mem.eql(u8, column, "sorting_key") or
                std.mem.eql(u8, column, "primary_key") or
                std.mem.eql(u8, column, "partition_key")) return .sql;
            return .plain;
        }
    }
    if (std.mem.eql(u8, column, "type")) return .sql_type;
    if (std.mem.eql(u8, column, "key")) return .key_badge;
    if (std.mem.eql(u8, column, "definition")) return .sql;
    return .plain;
}

const LineWrapper = struct {
    a: Allocator,
    out: *std.ArrayList(Line),
    line: std.ArrayList(Segment) = .empty,
    avail: usize,
    first_style: Style,
    cont: []const u8,
    col: usize = 0,
    has_content: bool = false,

    fn init(a: Allocator, out: *std.ArrayList(Line), width: u16, first: Segment, cont: []const u8) Allocator.Error!LineWrapper {
        const prefix_w = render.displayWidth(first.text);
        var w: LineWrapper = .{
            .a = a,
            .out = out,
            .avail = @max(@as(usize, width) -| prefix_w, 1),
            .first_style = first.style,
            .cont = cont,
        };
        try w.line.append(a, first);
        return w;
    }

    fn newline(w: *LineWrapper) Allocator.Error!void {
        try w.out.append(w.a, w.line.items);
        w.line = .empty;
        try w.line.append(w.a, .{ .text = w.cont, .style = w.first_style });
        w.col = 0;
        w.has_content = false;
    }

    fn push(w: *LineWrapper, seg: Segment) Allocator.Error!void {
        var rest = seg.text;
        while (rest.len > 0) {
            if (rest[0] == '\n') {
                try w.newline();
                rest = rest[1..];
                continue;
            }
            const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
            const piece = rest[0..nl];
            var fit = render.fitWidth(piece, w.avail -| w.col);
            if (fit.text.len > 0 and fit.text.len < piece.len and
                !std.ascii.isWhitespace(piece[fit.text.len - 1]) and !std.ascii.isWhitespace(piece[fit.text.len]))
            {
                const space = std.mem.lastIndexOfAny(u8, fit.text, " \t");
                if (space != null and std.mem.trim(u8, fit.text[0 .. space.? + 1], " \t").len > 0) {
                    const text = fit.text[0 .. space.? + 1];
                    fit = .{ .text = text, .width = render.displayWidth(text) };
                } else if (w.has_content) {
                    fit = .{ .text = "", .width = 0 };
                }
            }
            if (fit.text.len == 0 and w.col > 0) {
                try w.newline();
                continue;
            }
            const take = if (fit.text.len == 0) firstGrapheme(piece) else fit.text;
            try w.line.append(w.a, .{ .text = take, .style = seg.style });
            w.col += if (fit.text.len == 0) render.displayWidth(take) else fit.width;
            w.has_content = w.has_content or std.mem.trim(u8, take, " \t\r").len > 0;
            rest = rest[take.len..];
            if (rest.len > 0 and rest[0] != '\n' and w.col >= w.avail) {
                try w.newline();
            }
        }
    }

    fn pushHighlighted(w: *LineWrapper, src: []const u8, mode: CellHighlight) Allocator.Error!void {
        switch (mode) {
            .plain => try w.push(.{ .text = src, .style = theme.plain }),
            .key_badge => try w.push(.{ .text = src, .style = keyBadgeStyle(src) }),
            .keyword_badge => try w.push(.{ .text = src, .style = if (src.len > 0) theme.sqlStyle(.keyword) else theme.plain }),
            .sql, .sql_type => {
                var it: lexer.Iterator = .init(src);
                while (it.next()) |t| {
                    try w.push(.{ .text = t.text(src), .style = tokenStyle(t.tag, mode) });
                }
            },
        }
    }

    fn finish(w: *LineWrapper) Allocator.Error!void {
        try w.out.append(w.a, w.line.items);
    }
};

/// Wraps at word boundaries, splitting oversized words only at graphemes.
/// The first line gets `first`, following lines get `cont` as prefix.
pub fn wrapWithPrefix(
    a: Allocator,
    out: *std.ArrayList(Line),
    segs: []const Segment,
    width: u16,
    first: Segment,
    cont: []const u8,
) Allocator.Error!void {
    var w = try LineWrapper.init(a, out, width, first, cont);
    for (segs) |seg| try w.push(seg);
    try w.finish();
}

fn firstGrapheme(s: []const u8) []const u8 {
    var it = vaxis.unicode.graphemeIterator(s);
    const g = it.next() orelse return s;
    return g.bytes(s);
}

test "trigger source wraps whole highlighted words and reflows on resize" {
    const a = std.testing.allocator;
    const source = "CREATE TRIGGER audit_orders BEFORE INSERT ON orders\nEXECUTE FUNCTION audit_orders();";
    var transcript = Transcript.init(a);
    defer transcript.deinit();
    try transcript.add(.{ .code = source });
    const entry = transcript.entries.items[0];
    for ([_]u16{ 22, 80, 22 }) |width| {
        try ensureLayout(entry, width);
        const expected: []const []const u8 = if (width == 22) &.{
            "  CREATE TRIGGER",
            "  audit_orders BEFORE",
            "  INSERT ON orders",
            "  EXECUTE FUNCTION",
            "  audit_orders();",
        } else &.{
            "  CREATE TRIGGER audit_orders BEFORE INSERT ON orders",
            "  EXECUTE FUNCTION audit_orders();",
        };
        try std.testing.expectEqual(expected.len, entry.layout.len);
        var found_keyword = false;
        for (entry.layout, expected) |line, text| {
            var memory: [128]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&memory);
            for (line) |segment| {
                try writer.writeAll(segment.text);
                if (std.mem.eql(u8, segment.text, "CREATE")) {
                    try std.testing.expect(std.meta.eql(theme.sqlStyle(.keyword), segment.style));
                    found_keyword = true;
                }
            }
            try std.testing.expectEqualStrings(text, std.mem.trimEnd(u8, writer.buffered(), " \t"));
            try std.testing.expect(render.displayWidth(writer.buffered()) <= width);
        }
        try std.testing.expect(found_keyword);
        try std.testing.expectEqualStrings(source, entry.content.code);
    }
}

test "wrapping prefers spaces within a segment and preserves long Unicode words" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var lines: std.ArrayList(Line) = .empty;
    try wrapWithPrefix(arena.allocator(), &lines, &.{.{ .text = "alpha beta gamma", .style = theme.info }}, 14, .{ .text = "  " }, "  ");
    try std.testing.expectEqual(@as(usize, 2), lines.items.len);
    const expected = [_][]const u8{ "  alpha beta ", "  gamma" };
    for (lines.items, expected) |line, text| {
        var memory: [64]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&memory);
        for (line) |segment| try writer.writeAll(segment.text);
        try std.testing.expectEqualStrings(text, writer.buffered());
        for (line[1..]) |segment| try std.testing.expect(std.meta.eql(theme.info, segment.style));
    }
    const segments = [_]Segment{
        .{ .text = "日本é0123456789", .style = theme.info },
        .{ .text = "語abc", .style = theme.bold },
    };
    for ([_]u16{ 3, 4, 5, 8 }) |width| {
        lines = .empty;
        try wrapWithPrefix(arena.allocator(), &lines, &segments, width, .{ .text = "  " }, "  ");
        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(a);
        for (lines.items) |line| {
            var line_width: usize = 0;
            for (line, 0..) |segment, i| {
                try std.testing.expect(std.unicode.utf8ValidateSlice(segment.text));
                line_width += render.displayWidth(segment.text);
                if (i > 0) try joined.appendSlice(a, segment.text);
            }
            // A two-cell grapheme cannot fit beside the prefix in a three-cell window.
            try std.testing.expect(line_width <= @max(width, 4));
        }
        try std.testing.expectEqualStrings("日本é0123456789語abc", joined.items);
    }
}

test "expanded schema results show rows beyond the console preview" {
    const a = std.testing.allocator;
    var rows: [inline_rows + 1][]const ?[]const u8 = @splat(&.{"value"});
    rows[inline_rows] = &.{"last_column"};
    for ([_]bool{ false, true }) |expanded| {
        var transcript = Transcript.init(a);
        defer transcript.deinit();
        try transcript.add(.{ .result = .{
            .result = .{ .arena = .init(a), .columns = &.{"column"}, .rows = &rows },
            .elapsed_ms = 0,
            .expanded = expanded,
        } });
        const entry = transcript.entries.items[0];
        try ensureLayout(entry, 80);
        var found = false;
        for (entry.layout) |line| {
            for (line) |segment| {
                if (std.mem.indexOf(u8, segment.text, "last_column") != null) found = true;
            }
        }
        try std.testing.expectEqual(expanded, found);
    }
}

test "schema layouts preserve long index definitions and later fields" {
    const a = std.testing.allocator;
    var transcript = Transcript.init(a);
    defer transcript.deinit();
    const definition = "CREATE INDEX orders_by_customer ON orders (customer_id, created_at) WHERE archived_at IS NULL";
    try transcript.add(.{ .result = .{
        .result = .{
            .arena = .init(a),
            .columns = &.{ "index", "definition", "status" },
            .rows = &.{&.{ "orders_by_customer", definition, "valid" }},
        },
        .elapsed_ms = 0,
        .expanded = true,
    } });
    const entry = transcript.entries.items[0];
    for ([_]u16{ 32, 160, 32 }) |width| {
        try ensureLayout(entry, width);
        var found_end = false;
        var found_status = false;
        for (entry.layout) |line| {
            var line_width: usize = 0;
            for (line) |segment| {
                line_width += render.displayWidth(segment.text);
                found_end = found_end or std.mem.indexOf(u8, segment.text, "NULL") != null;
                found_status = found_status or std.mem.indexOf(u8, segment.text, "valid") != null;
            }
            try std.testing.expect(line_width <= width);
        }
        try std.testing.expect(found_end);
        try std.testing.expect(found_status);
    }
}

test "wide result layout retains only screen-sized previews" {
    const a = std.testing.allocator;
    const payload: [512]u8 = @splat('x');
    for ([_]usize{ 8, 128, 1024 }) |ncols| {
        var input = std.heap.ArenaAllocator.init(a);
        defer input.deinit();
        const columns = try input.allocator().alloc([]const u8, ncols);
        for (columns, 0..) |*column, i| column.* = try std.fmt.allocPrint(input.allocator(), "column_{d}", .{i});
        const values = try input.allocator().alloc(?[]const u8, ncols);
        @memset(values, &payload);
        values[0] = null;
        values[2] = "日本\n語";
        const rows: [inline_rows][]const ?[]const u8 = @splat(values);
        var counted = std.testing.FailingAllocator.init(std.heap.c_allocator, .{});
        {
            var transcript = Transcript.init(a);
            defer transcript.deinit();
            try transcript.add(.{ .result = .{
                .result = .{ .arena = .init(a), .columns = columns, .rows = &rows },
                .elapsed_ms = 0,
            } });
            const entry = transcript.entries.items[0];
            entry.layout_arena.child_allocator = counted.allocator();
            const start = std.Io.Timestamp.now(std.testing.io, .awake);
            try ensureLayout(entry, 120);
            const elapsed = start.untilNow(std.testing.io, .awake).toMicroseconds();
            var hash = std.hash.Wyhash.init(0);
            for (entry.layout) |line| {
                for (line) |segment| hash.update(segment.text);
                hash.update("\n");
            }
            const text_hash = hash.final();
            if (@import("build_options").bench_tui) std.debug.print("\nUI layout: {d} columns, {d} rows, {d} allocations, {d} cached bytes, {d} us, text hash {x}\n", .{
                ncols, rows.len, counted.allocations, entry.layout_arena.queryCapacity(), elapsed, text_hash,
            });
            try std.testing.expect(entry.layout_arena.queryCapacity() < 512 * 1024);
            try std.testing.expectEqual(ncols, entry.content.result.result.columns.len);
            try std.testing.expectEqualStrings(&payload, entry.content.result.result.rows[0][ncols - 1].?);
            const allocations = counted.allocations;
            try ensureLayout(entry, 120);
            try std.testing.expectEqual(allocations, counted.allocations);
            try ensureLayout(entry, 40);
            try ensureLayout(entry, 120);
            var resized_hash = std.hash.Wyhash.init(0);
            for (entry.layout) |line| {
                for (line) |segment| resized_hash.update(segment.text);
                resized_hash.update("\n");
            }
            try std.testing.expectEqual(text_hash, resized_hash.final());
        }
        try std.testing.expectEqual(counted.allocated_bytes, counted.freed_bytes);
    }
}

fn layoutResult(
    a: Allocator,
    out: *std.ArrayList(Line),
    r: db.Result,
    total_rows: usize,
    elapsed_ms: i64,
    title: ?[]const u8,
    width: u16,
    expanded: bool,
    streaming: bool,
) Allocator.Error!void {
    if (title) |t| try out.append(a, try a.dupe(Segment, &.{
        .{ .text = "  " },
        .{ .text = t, .style = theme.bold },
    }));

    if (!r.hasRows()) {
        var status: std.Io.Writer.Allocating = .init(a);
        render.writeStatus(&status.writer, r, elapsed_ms) catch return error.OutOfMemory;
        try out.append(a, try a.dupe(Segment, &.{
            .{ .text = "  └ ", .style = theme.dim },
            .{ .text = status.written(), .style = theme.ok },
        }));
        return;
    }

    if (expanded) {
        try layoutExpandedResult(a, out, r, total_rows, elapsed_ms, title, width);
        return;
    }

    const shown_rows = @min(r.rows.len, inline_rows);
    const ncols = r.columns.len;
    const avail: usize = @as(usize, width) -| 3;
    // The hidden-column marker " …" takes two cells whenever more than one
    // column exists; a single column can never be hidden.
    const marker_width: usize = if (ncols > 1) 2 else 0;

    // Each column needs at least three screen cells; always keep the first.
    const column_limit = @min(ncols, @max(1, avail / 3));
    const widths = try a.alloc(usize, column_limit);
    const header = try a.alloc([]const u8, column_limit);
    const cells = try a.alloc(?render.Measured, try checkedCellCount(column_limit, shown_rows));
    var used: usize = 0;
    var visible: usize = 0;
    for (r.columns[0..column_limit], 0..) |name, i| {
        header[i] = try render.singleLine(a, name); // names are never truncated
        widths[i] = render.displayWidth(header[i]);
        for (r.rows[0..shown_rows], 0..) |row, ri| {
            const v = row[i];
            const cell: ?render.Measured = if (v) |s| try cellText(a, s) else null;
            cells[ri * column_limit + i] = cell;
            widths[i] = @max(widths[i], if (cell) |c| c.width else render.null_text.len);
        }
        const marker: usize = if (i + 1 < ncols) 2 else 0;
        if (used + widths[i] + 3 + marker > avail) break;
        used += widths[i] + 3;
        visible += 1;
    }
    if (visible == 0) {
        visible = 1;
        const fallback = avail -| marker_width -| 3;
        widths[0] = if (marker_width > 0) fallback else @max(fallback, 1);
    }
    const hidden = ncols - visible;

    try out.append(a, try ruleLine(a, widths[0..visible], "  ┌", "┬", "┐", hidden > 0));
    {
        var line: std.ArrayList(Segment) = .empty;
        try line.append(a, .{ .text = "  │", .style = theme.border });
        for (header[0..visible], widths[0..visible]) |h, w| try appendCell(a, &line, h, w, theme.header);
        if (hidden > 0) try line.append(a, .{ .text = " …", .style = theme.dim });
        try out.append(a, line.items);
    }
    try out.append(a, try ruleLine(a, widths[0..visible], "  ├", "┼", "┤", hidden > 0));
    for (0..shown_rows) |ri| {
        var line: std.ArrayList(Segment) = .empty;
        try line.append(a, .{ .text = "  │", .style = theme.border });
        for (0..visible) |i| {
            const cell = cells[ri * column_limit + i];
            if (cell) |c| {
                if (c.width > widths[i]) {
                    try appendCell(a, &line, c.text, widths[i], theme.plain);
                } else {
                    try appendMeasuredCell(a, &line, c, widths[i], theme.plain);
                }
            } else {
                try appendCell(a, &line, render.null_text, widths[i], theme.null_value);
            }
        }
        if (hidden > 0) try line.append(a, .{ .text = " …", .style = theme.dim });
        try out.append(a, line.items);
    }
    try out.append(a, try ruleLine(a, widths[0..visible], "  └", "┴", "┘", hidden > 0));

    if (streaming) {
        try appendStreamingStatus(a, out, total_rows, shown_rows, hidden, elapsed_ms);
    } else {
        try appendResultStatus(a, out, r, total_rows, shown_rows, hidden, elapsed_ms);
    }
}

fn isIndexTable(title: ?[]const u8, columns: []const []const u8) bool {
    if (title) |t| if (std.mem.eql(u8, t, "Indexes")) return true;
    var has_index = false;
    var has_def = false;
    for (columns) |col| {
        if (std.mem.eql(u8, col, "index")) has_index = true;
        if (std.mem.eql(u8, col, "definition")) has_def = true;
    }
    return has_index and has_def;
}

/// Distributes `budget` cells across columns via water-filling: short columns
/// keep their natural width while wide columns share the remaining space.
fn fitWrappedWidths(widths: []usize, nat: []const usize, budget: usize) void {
    @memset(widths, 0);
    var remaining = budget;
    while (remaining > 0) {
        var active: usize = 0;
        for (widths, nat) |w, n| {
            if (w < n) active += 1;
        }
        if (active == 0) break;
        const share = @max(@as(usize, 1), remaining / active);
        for (widths, nat) |*w, n| {
            if (remaining == 0) break;
            if (w.* >= n) continue;
            const give = @min(n - w.*, @min(share, remaining));
            w.* += give;
            remaining -= give;
        }
    }
}

const WrappedCellLine = struct {
    segs: []const Segment,
    width: usize,
};

const CellWrapper = struct {
    a: Allocator,
    out: *std.ArrayList(WrappedCellLine),
    line: std.ArrayList(Segment) = .empty,
    avail: usize,
    col: usize = 0,
    has_content: bool = false,

    fn newline(w: *CellWrapper) Allocator.Error!void {
        try w.out.append(w.a, .{ .segs = w.line.items, .width = w.col });
        w.line = .empty;
        w.col = 0;
        w.has_content = false;
    }

    fn push(w: *CellWrapper, seg: Segment) Allocator.Error!void {
        var rest = seg.text;
        while (rest.len > 0) {
            if (w.col == 0 and w.out.items.len > 0) {
                rest = std.mem.trimStart(u8, rest, " \t");
                if (rest.len == 0) break;
            }
            var fit = render.fitWidth(rest, w.avail -| w.col);
            if (fit.text.len > 0 and fit.text.len < rest.len and
                !std.ascii.isWhitespace(rest[fit.text.len - 1]) and !std.ascii.isWhitespace(rest[fit.text.len]))
            {
                const space = std.mem.lastIndexOfAny(u8, fit.text, " \t");
                if (space != null and std.mem.trim(u8, fit.text[0 .. space.? + 1], " \t").len > 0) {
                    const text = fit.text[0 .. space.? + 1];
                    fit = .{ .text = text, .width = render.displayWidth(text) };
                } else if (w.has_content) {
                    fit = .{ .text = "", .width = 0 };
                }
            }
            if (fit.text.len == 0 and w.col > 0) {
                try w.newline();
                continue;
            }
            const take = if (fit.text.len == 0) firstGrapheme(rest) else fit.text;
            try w.line.append(w.a, .{ .text = take, .style = seg.style });
            w.col += if (fit.text.len == 0) render.displayWidth(take) else fit.width;
            w.has_content = w.has_content or std.mem.trim(u8, take, " \t\r").len > 0;
            rest = rest[take.len..];
            if (rest.len > 0 and w.col >= w.avail) {
                try w.newline();
            }
        }
    }

    fn pushHighlighted(w: *CellWrapper, src: []const u8, mode: CellHighlight) Allocator.Error!void {
        switch (mode) {
            .plain => try w.push(.{ .text = src, .style = theme.plain }),
            .key_badge => try w.push(.{ .text = src, .style = keyBadgeStyle(src) }),
            .keyword_badge => try w.push(.{ .text = src, .style = if (src.len > 0) theme.sqlStyle(.keyword) else theme.plain }),
            .sql, .sql_type => {
                var it: lexer.Iterator = .init(src);
                while (it.next()) |t| {
                    try w.push(.{ .text = t.text(src), .style = tokenStyle(t.tag, mode) });
                }
            },
        }
    }

    fn finish(w: *CellWrapper) Allocator.Error!void {
        if (w.line.items.len > 0 or w.out.items.len == 0) {
            try w.out.append(w.a, .{ .segs = w.line.items, .width = w.col });
        }
    }
};

fn wrapTableCell(
    a: Allocator,
    cell: ?render.Measured,
    col_width: usize,
    mode: CellHighlight,
) Allocator.Error![]const WrappedCellLine {
    var out: std.ArrayList(WrappedCellLine) = .empty;
    var w: CellWrapper = .{ .a = a, .out = &out, .avail = @max(col_width, 1) };
    if (cell) |c| {
        try w.pushHighlighted(c.text, mode);
    } else {
        try w.push(.{ .text = render.null_text, .style = theme.null_value });
    }
    try w.finish();
    return out.items;
}

fn layoutExpandedResult(
    a: Allocator,
    out: *std.ArrayList(Line),
    r: db.Result,
    total_rows: usize,
    elapsed_ms: i64,
    title: ?[]const u8,
    width: u16,
) Allocator.Error!void {
    const ncols = r.columns.len;
    const nrows = r.rows.len;
    const chrome = try checkedSizeAdd(3, try checkedCellCount(3, ncols));
    const is_indexes = isIndexTable(title, r.columns);
    if (!is_indexes and (@as(usize, width) < chrome or @as(usize, width) - chrome < ncols)) {
        try layoutSchemaFields(a, out, r, title, width);
        try appendResultStatus(a, out, r, total_rows, nrows, 0, elapsed_ms);
        return;
    }
    const header = try a.alloc([]const u8, ncols);
    const nat = try a.alloc(usize, ncols);
    const cells = try a.alloc(?render.Measured, try checkedCellCount(ncols, nrows));
    var total_nat: usize = 0;

    for (r.columns, 0..) |name, i| {
        header[i] = try render.singleLine(a, name);
        nat[i] = render.displayWidth(header[i]);
        for (r.rows, 0..) |row, ri| {
            const cell: ?render.Measured = if (row[i]) |s| blk: {
                const text = try render.singleLine(a, s);
                break :blk .{ .text = text, .width = render.displayWidth(text) };
            } else null;
            cells[ri * ncols + i] = cell;
            nat[i] = @max(nat[i], if (cell) |c| c.width else render.null_text.len);
        }
        total_nat = try checkedSizeAdd(total_nat, nat[i]);
    }

    // Table chrome: "  │" (3) + for each col: " " + w + " │" (3).
    const min_table_width = try checkedSizeAdd(chrome, ncols);
    const can_table = @as(usize, width) >= min_table_width and
        (total_nat <= @as(usize, width) - chrome or is_indexes or
            (@as(usize, width) - chrome) >= try checkedCellCount(ncols, 4));

    if (!can_table) {
        try layoutSchemaFields(a, out, r, title, width);
        try appendResultStatus(a, out, r, total_rows, nrows, 0, elapsed_ms);
        return;
    }

    const budget = @as(usize, width) - chrome;
    const widths = try a.alloc(usize, ncols);
    const needs_wrap = total_nat > budget;
    if (needs_wrap) {
        fitWrappedWidths(widths, nat, budget);
    } else {
        @memcpy(widths, nat);
    }

    const modes = try a.alloc(CellHighlight, ncols);
    for (r.columns, modes) |col, *m| m.* = cellHighlight(title, col);

    try out.append(a, try ruleLine(a, widths, "  ┌", "┬", "┐", false));
    {
        var line: std.ArrayList(Segment) = .empty;
        try line.append(a, .{ .text = "  │", .style = theme.border });
        for (header, widths) |h, w| try appendCell(a, &line, h, w, theme.header);
        try out.append(a, line.items);
    }
    try out.append(a, try ruleLine(a, widths, "  ├", "┼", "┤", false));

    if (!needs_wrap) {
        for (0..nrows) |ri| {
            var line: std.ArrayList(Segment) = .empty;
            try line.append(a, .{ .text = "  │", .style = theme.border });
            for (0..ncols) |i| {
                const cell = cells[ri * ncols + i];
                if (cell) |c| {
                    if (modes[i] != .plain) {
                        try appendHighlightedCell(a, &line, c, widths[i], modes[i]);
                    } else {
                        try appendMeasuredCell(a, &line, c, widths[i], theme.plain);
                    }
                } else {
                    try appendCell(a, &line, render.null_text, widths[i], theme.null_value);
                }
            }
            try out.append(a, line.items);
        }
    } else {
        const col_lines = try a.alloc([]const WrappedCellLine, ncols);
        for (0..nrows) |ri| {
            var row_height: usize = 1;
            for (0..ncols) |i| {
                col_lines[i] = try wrapTableCell(a, cells[ri * ncols + i], widths[i], modes[i]);
                row_height = @max(row_height, col_lines[i].len);
            }
            for (0..row_height) |sub| {
                var line: std.ArrayList(Segment) = .empty;
                try line.append(a, .{ .text = "  │", .style = theme.border });
                for (0..ncols) |i| {
                    try line.append(a, .{ .text = " " });
                    if (sub < col_lines[i].len) {
                        const wl = col_lines[i][sub];
                        try line.appendSlice(a, wl.segs);
                        try appendSpaces(a, &line, widths[i] -| wl.width);
                    } else {
                        try appendSpaces(a, &line, widths[i]);
                    }
                    try line.append(a, .{ .text = " │", .style = theme.border });
                }
                try out.append(a, line.items);
            }
        }
    }

    try out.append(a, try ruleLine(a, widths, "  └", "┴", "┘", false));
    try appendResultStatus(a, out, r, total_rows, nrows, 0, elapsed_ms);
}

/// Status line while rows are still arriving.
fn appendStreamingStatus(
    a: Allocator,
    out: *std.ArrayList(Line),
    total_rows: usize,
    shown_rows: usize,
    hidden: usize,
    elapsed_ms: i64,
) Allocator.Error!void {
    var status: std.ArrayList(u8) = .empty;
    try status.print(a, "streaming · {d} row{s} · {d} ms", .{ total_rows, if (total_rows == 1) "" else "s", elapsed_ms });
    if (shown_rows < total_rows) try status.print(a, " · showing {d}", .{shown_rows});
    if (hidden > 0) try status.print(a, " · {d} column{s} hidden", .{ hidden, if (hidden == 1) "" else "s" });
    try status.appendSlice(a, " — ctrl+o to browse, ctrl+c to stop");
    try out.append(a, try a.dupe(Segment, &.{
        .{ .text = "  └ ", .style = theme.dim },
        .{ .text = status.items, .style = theme.warn },
    }));
}

fn appendResultStatus(
    a: Allocator,
    out: *std.ArrayList(Line),
    r: db.Result,
    total_rows: usize,
    shown_rows: usize,
    hidden: usize,
    elapsed_ms: i64,
) Allocator.Error!void {
    var status: std.ArrayList(u8) = .empty;
    try status.print(a, "{s} · {d} ms", .{ r.status, elapsed_ms });
    if (r.affected_rows) |n| try status.print(a, " · {d} row{s} affected", .{ n, if (n == 1) "" else "s" });
    if (r.truncated) try status.appendSlice(a, " · row limit reached");
    if (shown_rows < total_rows or hidden > 0) {
        try status.appendSlice(a, " · ");
        if (shown_rows < total_rows) try status.print(a, "showing {d} of {d} rows", .{ shown_rows, total_rows });
        if (shown_rows < total_rows and hidden > 0) try status.appendSlice(a, ", ");
        if (hidden > 0) try status.print(a, "{d} column{s} hidden", .{ hidden, if (hidden == 1) "" else "s" });
        try status.appendSlice(a, " — ctrl+o to open");
    }
    try out.append(a, try a.dupe(Segment, &.{
        .{ .text = "  └ ", .style = theme.dim },
        .{ .text = status.items, .style = theme.dim },
    }));
}

fn layoutSchemaFields(a: Allocator, out: *std.ArrayList(Line), r: db.Result, title: ?[]const u8, width: u16) Allocator.Error!void {
    const names = try a.alloc([]const u8, r.columns.len);
    for (names, r.columns) |*name, column| name.* = try render.singleLine(a, column);
    for (r.rows, 0..) |row, i| {
        if (i != 0) try out.append(a, &.{});
        for (names, r.columns, row) |name, raw_col, cell| {
            var w = try LineWrapper.init(a, out, width, .{ .text = "  " }, "  ");
            try w.push(.{ .text = name, .style = theme.header });
            try w.push(.{ .text = ": ", .style = theme.dim });
            if (cell) |text| {
                const value = try render.singleLine(a, text);
                try w.pushHighlighted(value, cellHighlight(title, raw_col));
            } else {
                try w.push(.{ .text = render.null_text, .style = theme.null_value });
            }
            try w.finish();
        }
    }
}

fn cellText(a: Allocator, s: []const u8) Allocator.Error!render.Measured {
    return render.previewMeasured(a, s, max_col_width);
}

const static_spaces: [256]u8 = @splat(' ');

fn appendSpaces(a: Allocator, line: *std.ArrayList(Segment), n: usize) Allocator.Error!void {
    var rem = n;
    while (rem > 0) {
        const chunk = @min(rem, static_spaces.len);
        try line.append(a, .{ .text = static_spaces[0..chunk] });
        rem -= chunk;
    }
}

fn appendHighlightedCell(a: Allocator, line: *std.ArrayList(Segment), cell: render.Measured, width: usize, mode: CellHighlight) Allocator.Error!void {
    const fit_text, const fit_width = if (cell.width <= width)
        .{ cell.text, cell.width }
    else blk: {
        const fit = render.fitWidth(cell.text, width);
        break :blk .{ fit.text, fit.width };
    };
    try line.append(a, .{ .text = " " });
    switch (mode) {
        .plain => try line.append(a, .{ .text = fit_text, .style = theme.plain }),
        .key_badge => try line.append(a, .{ .text = fit_text, .style = keyBadgeStyle(fit_text) }),
        .keyword_badge => try line.append(a, .{ .text = fit_text, .style = if (fit_text.len > 0) theme.sqlStyle(.keyword) else theme.plain }),
        .sql, .sql_type => {
            var it: lexer.Iterator = .init(fit_text);
            while (it.next()) |t| {
                try line.append(a, .{ .text = t.text(fit_text), .style = tokenStyle(t.tag, mode) });
            }
        },
    }
    try appendSpaces(a, line, width - fit_width);
    try line.append(a, .{ .text = " │", .style = theme.border });
}

fn appendMeasuredCell(a: Allocator, line: *std.ArrayList(Segment), cell: render.Measured, width: usize, style: Style) Allocator.Error!void {
    std.debug.assert(cell.width <= width);
    const pad = width - cell.width;
    try line.append(a, .{ .text = " " });
    try line.append(a, .{ .text = cell.text, .style = style });
    try appendSpaces(a, line, pad);
    try line.append(a, .{ .text = " │", .style = theme.border });
}

fn appendCell(a: Allocator, line: *std.ArrayList(Segment), text: []const u8, width: usize, style: Style) Allocator.Error!void {
    const fit = render.fitWidth(text, width);
    try appendMeasuredCell(a, line, .{ .text = fit.text, .width = fit.width }, width, style);
}

fn ruleLine(a: Allocator, widths: []const usize, l: []const u8, m: []const u8, r: []const u8, more: bool) Allocator.Error!Line {
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(a, l);
    for (widths, 0..) |w, i| {
        if (i > 0) try s.appendSlice(a, m);
        for (0..w + 2) |_| try s.appendSlice(a, "─");
    }
    try s.appendSlice(a, r);
    if (more) try s.appendSlice(a, " …");
    return a.dupe(Segment, &.{.{ .text = s.items, .style = theme.border }});
}

pub fn spaces(a: Allocator, n: usize) Allocator.Error![]const u8 {
    if (n <= static_spaces.len) return static_spaces[0..n];
    const s = try a.alloc(u8, n);
    @memset(s, ' ');
    return s;
}

test "expanded layout rejects overflowing cell counts" {
    try std.testing.expectEqual(@as(usize, 6), try checkedCellCount(2, 3));
    try std.testing.expectError(error.OutOfMemory, checkedCellCount(std.math.maxInt(usize), 2));
}

test "draw lays out only visible bottom entries until scrolled up" {
    const a = std.testing.allocator;
    var transcript: Transcript = .init(a);
    defer transcript.deinit();
    for (0..30) |_| try transcript.add(.{ .input = "select 1" });
    var screen = try vaxis.Screen.init(a, .{ .cols = 40, .rows = 6, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 40, .height = 6, .screen = &screen };

    try transcript.draw(win);
    try std.testing.expect(!transcript.layout_complete);
    try std.testing.expectEqual(@as(u16, 0), transcript.entries.items[0].layout_width);
    try std.testing.expectEqual(@as(u16, 40), transcript.entries.items[29].layout_width);

    transcript.scrollBy(100, win.height);
    try transcript.draw(win);
    const oldest = transcript.entries.items[0];
    try std.testing.expect(oldest.layout_arena.queryCapacity() > 0);
    transcript.scrollBy(-100, win.height);
    try transcript.draw(win);
    try std.testing.expectEqual(@as(usize, 0), oldest.layout_arena.queryCapacity());
    try ensureLayout(oldest, 40);
    try std.testing.expect(oldest.layout.len > 0);

    // Resizing only re-lays out the visible bottom entries.
    var narrow_screen = try vaxis.Screen.init(a, .{ .cols = 20, .rows = 6, .x_pixel = 0, .y_pixel = 0 });
    defer narrow_screen.deinit(a);
    const narrow_win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 20, .height = 6, .screen = &narrow_screen };
    try transcript.draw(narrow_win);
    try std.testing.expect(!transcript.layout_complete);
    try std.testing.expectEqual(@as(u16, 0), transcript.entries.items[0].layout_width);
    try std.testing.expectEqual(@as(u16, 20), transcript.entries.items[29].layout_width);

    // Scrolling to the top lays out remaining entries and clamps scroll.
    transcript.scrollBy(1000, narrow_win.height);
    try transcript.draw(narrow_win);
    try std.testing.expect(transcript.layout_complete);
    try std.testing.expectEqual(@as(u16, 20), transcript.entries.items[0].layout_width);
    try std.testing.expectEqual(transcript.total_lines - narrow_win.height, transcript.scroll);
}

test "schema table mode highlights columns, wrapped index tables, constraints, and block gaps" {
    const a = std.testing.allocator;
    var transcript: Transcript = .init(a);
    defer transcript.deinit();

    // Columns: type, key, and default highlighted.
    try transcript.add(.{ .result = .{
        .result = .{
            .arena = .init(a),
            .columns = &.{ "column", "type", "nullable", "default", "key" },
            .rows = &.{
                &.{ "id", "bigint", "NO", null, "PK" },
                &.{ "email", "character varying(255)", "NO", "'none'", null },
                &.{ "status", "enum('open','closed')", "YES", "0", null },
            },
        },
        .elapsed_ms = 0,
        .title = "Columns",
        .expanded = true,
    } });

    // Indexes: always rendered as a box-drawing table with full non-truncated wrapped definitions and SQL highlighting.
    const long_def = "CREATE INDEX orders_active_idx ON public.orders USING btree (customer_id, created_at DESC) INCLUDE (total) WHERE (archived_at IS NULL)";
    try transcript.add(.{ .result = .{
        .result = .{
            .arena = .init(a),
            .columns = &.{ "index", "definition" },
            .rows = &.{
                &.{ "users_pkey", "CREATE UNIQUE INDEX users_pkey ON public.users USING btree (id)" },
                &.{ "orders_active_idx", long_def },
            },
        },
        .elapsed_ms = 0,
        .title = "Indexes",
        .expanded = true,
    } });

    // Constraints: SQL highlighted in definition.
    try transcript.add(.{ .result = .{
        .result = .{
            .arena = .init(a),
            .columns = &.{ "constraint", "definition" },
            .rows = &.{
                &.{ "orders_user_fkey", "FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE" },
                &.{ "orders_amount_chk", "CHECK (amount > 0)" },
            },
        },
        .elapsed_ms = 0,
        .title = "Constraints",
        .expanded = true,
    } });

    // Verify gaps between expanded schema blocks (after Columns and after Indexes).
    try std.testing.expect(gapAfter(transcript.entries.items[0], transcript.entries.items[1]));
    try std.testing.expect(gapAfter(transcript.entries.items[1], transcript.entries.items[2]));

    for ([_]u16{ 120, 48 }) |width| {
        // Verify Columns type + key highlighting
        const cols_entry = transcript.entries.items[0];
        try ensureLayout(cols_entry, width);
        var saw_type_word = false;
        var saw_type_num = false;
        var saw_type_str = false;
        var saw_pk = false;
        for (cols_entry.layout) |line| {
            var line_w: usize = 0;
            for (line) |seg| {
                line_w += render.displayWidth(seg.text);
                if (std.mem.eql(u8, seg.text, "bigint") and std.meta.eql(seg.style, theme.sqlStyle(.builtin))) saw_type_word = true;
                if (std.mem.eql(u8, seg.text, "255") and std.meta.eql(seg.style, theme.sqlStyle(.number))) saw_type_num = true;
                if (std.mem.eql(u8, seg.text, "'open'") and std.meta.eql(seg.style, theme.sqlStyle(.string))) saw_type_str = true;
                if (std.mem.eql(u8, seg.text, "PK") and std.meta.eql(seg.style, Style{ .fg = theme.warn_color, .bold = true })) saw_pk = true;
            }
            try std.testing.expect(line_w <= width);
        }
        try std.testing.expect(saw_type_word);
        try std.testing.expect(saw_type_num);
        try std.testing.expect(saw_type_str);
        try std.testing.expect(saw_pk);

        // Verify Indexes is ALWAYS a box-drawing table, highlighted, and never truncated
        const idx_entry = transcript.entries.items[1];
        try ensureLayout(idx_entry, width);
        var saw_table_top = false;
        var saw_table_bottom = false;
        var saw_unique = false;
        var saw_include = false;
        var saw_where = false;
        var saw_null_end = false;
        var saw_ellipsis = false;
        for (idx_entry.layout) |line| {
            var line_w: usize = 0;
            for (line) |seg| {
                line_w += render.displayWidth(seg.text);
                if (std.mem.startsWith(u8, seg.text, "  ┌")) saw_table_top = true;
                if (std.mem.startsWith(u8, seg.text, "  └─")) saw_table_bottom = true;
                if (std.mem.eql(u8, seg.text, "UNIQUE") and std.meta.eql(seg.style, theme.sqlStyle(.keyword))) saw_unique = true;
                if (std.mem.eql(u8, seg.text, "INCLUDE") and std.meta.eql(seg.style, theme.sqlStyle(.keyword))) saw_include = true;
                if (std.mem.eql(u8, seg.text, "WHERE") and std.meta.eql(seg.style, theme.sqlStyle(.keyword))) saw_where = true;
                if (std.mem.indexOf(u8, seg.text, "NULL") != null) saw_null_end = true;
                if (std.mem.indexOf(u8, seg.text, "…") != null) saw_ellipsis = true;
            }
            try std.testing.expect(line_w <= width);
        }
        try std.testing.expect(saw_table_top);
        try std.testing.expect(saw_table_bottom);
        try std.testing.expect(saw_unique);
        try std.testing.expect(saw_include);
        try std.testing.expect(saw_where);
        try std.testing.expect(saw_null_end);
        try std.testing.expect(!saw_ellipsis);

        // Verify Constraints SQL highlighting
        const con_entry = transcript.entries.items[2];
        try ensureLayout(con_entry, width);
        var saw_fk = false;
        var saw_cascade = false;
        var saw_zero = false;
        for (con_entry.layout) |line| {
            var line_w: usize = 0;
            for (line) |seg| {
                line_w += render.displayWidth(seg.text);
                if (std.mem.eql(u8, seg.text, "FOREIGN") and std.meta.eql(seg.style, theme.sqlStyle(.keyword))) saw_fk = true;
                if (std.mem.eql(u8, seg.text, "CASCADE") and std.meta.eql(seg.style, theme.sqlStyle(.keyword))) saw_cascade = true;
                if (std.mem.eql(u8, seg.text, "0") and std.meta.eql(seg.style, theme.sqlStyle(.number))) saw_zero = true;
            }
            try std.testing.expect(line_w <= width);
        }
        try std.testing.expect(saw_fk);
        try std.testing.expect(saw_cascade);
        try std.testing.expect(saw_zero);
    }
}

test "inline table respects width budget and border length when columns are hidden" {
    const a = std.testing.allocator;
    const columns = [_][]const u8{ "first", "second", "third" };
    const rows = [_][]const ?[]const u8{&.{ "abcdefghijklmnopqrstuvwxyz", "b", "c" }};
    for ([_]u16{ 8, 12, 20, 21, 40 }) |width| {
        var transcript = Transcript.init(a);
        defer transcript.deinit();
        try transcript.add(.{ .result = .{
            .result = .{ .arena = .init(a), .columns = &columns, .rows = &rows },
            .elapsed_ms = 4,
        } });
        const entry = transcript.entries.items[0];
        try ensureLayout(entry, width);
        try std.testing.expect(entry.layout.len > 0);

        var data_width: ?usize = null;
        var saw_border_marker = false;
        var saw_data_marker = false;
        for (entry.layout) |line| {
            var line_width: usize = 0;
            var has_marker = false;
            var border = false;
            var data = false;
            var status = false;
            for (line, 0..) |seg, i| {
                line_width += render.displayWidth(seg.text);
                if (std.mem.indexOf(u8, seg.text, "…") != null) has_marker = true;
                if (i == 0) {
                    border = std.mem.startsWith(u8, seg.text, "  ┌") or
                        std.mem.startsWith(u8, seg.text, "  ├") or
                        std.mem.startsWith(u8, seg.text, "  └─");
                    data = std.mem.startsWith(u8, seg.text, "  │");
                    status = std.mem.startsWith(u8, seg.text, "  └ ");
                }
            }
            if (!status) try std.testing.expect(line_width <= width);
            if (border) {
                if (has_marker) saw_border_marker = true;
                if (data_width) |dw| try std.testing.expectEqual(dw, line_width);
            } else if (data) {
                if (data_width) |dw| try std.testing.expectEqual(dw, line_width) else data_width = line_width;
                if (has_marker) saw_data_marker = true;
            }
        }
        try std.testing.expect(data_width != null);
        try std.testing.expect(saw_border_marker);
        try std.testing.expect(saw_data_marker);
    }
}

test "inline table fits both columns exactly" {
    const a = std.testing.allocator;
    var t = Transcript.init(a);
    defer t.deinit();
    try t.add(.{ .result = .{
        .result = .{ .arena = .init(a), .columns = &.{ "a", "b" }, .rows = &.{&.{ "1", "2" }} },
        .elapsed_ms = 0,
    } });
    const entry = t.entries.items[0];
    try ensureLayout(entry, 11);
    try std.testing.expectEqualStrings("  ┌───┬───┐", entry.layout[0][0].text);
}
