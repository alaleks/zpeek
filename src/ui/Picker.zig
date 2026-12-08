//! A modal list with type-to-filter, used to pick a connection or a table.

const std = @import("std");
const Allocator = std.mem.Allocator;
const vaxis = @import("vaxis");
const Segment = vaxis.Segment;
const theme = @import("theme.zig");
const render = @import("../render.zig");

const Picker = @This();

pub const Purpose = enum { connect, browse, describe, query, history, confirm_sql, export_format, export_csv, export_json, save_query, overwrite_query, definition, type_value };

pub const Item = struct {
    label: []const u8,
    detail: []const u8 = "",
    value: []const u8 = "",
};

pub const Action = union(enum) {
    none,
    cancel,
    /// Index into the original item list.
    choose: usize,
    /// Text typed that matches no item (e.g. a connection URL).
    raw: []const u8,
};

gpa: Allocator,
arena: std.heap.ArenaAllocator,
purpose: Purpose,
title: []const u8,
items: []const Item,
query: std.ArrayList(u8) = .empty,
matches: std.ArrayList(usize) = .empty,
selected: usize = 0,
top: usize = 0,
/// When true, Enter with no match returns the typed text (`raw`).
allow_raw: bool = false,

pub fn init(gpa: Allocator, purpose: Purpose, title: []const u8, items: []const Item, allow_raw: bool) Allocator.Error!*Picker {
    const p = try gpa.create(Picker);
    p.* = .{ .gpa = gpa, .arena = .init(gpa), .purpose = purpose, .title = undefined, .items = undefined, .allow_raw = allow_raw };
    errdefer p.deinit();
    const a = p.arena.allocator();
    p.title = try a.dupe(u8, title);
    const copy = try a.alloc(Item, items.len);
    for (items, copy) |it, *c| c.* = .{ .label = try a.dupe(u8, it.label), .detail = try a.dupe(u8, it.detail), .value = try a.dupe(u8, it.value) };
    p.items = copy;
    try p.refilter();
    return p;
}

pub fn deinit(p: *Picker) void {
    p.query.deinit(p.gpa);
    p.matches.deinit(p.gpa);
    p.arena.deinit();
    p.gpa.destroy(p);
}

fn refilter(p: *Picker) Allocator.Error!void {
    p.matches.clearRetainingCapacity();
    p.selected = 0;
    p.top = 0;
    const q = p.query.items;
    const Match = enum { exact, prefix, substring };
    for ([_]Match{ .exact, .prefix, .substring }) |pass| {
        for (p.items, 0..) |it, i| {
            const match: Match = if (q.len > 0 and std.ascii.eqlIgnoreCase(it.label, q)) .exact else if (std.ascii.startsWithIgnoreCase(it.label, q)) .prefix else .substring;
            if (match != pass) continue;
            if (match == .substring and std.ascii.findIgnoreCase(it.label, q) == null and std.ascii.findIgnoreCase(it.detail, q) == null and
                !((p.purpose == .query or p.purpose == .history) and std.ascii.findIgnoreCase(it.value, q) != null)) continue;
            try p.matches.append(p.gpa, i);
        }
    }
}

pub fn handleKey(p: *Picker, key: vaxis.Key) Allocator.Error!Action {
    if (key.matches(vaxis.Key.escape, .{}) or key.matches('c', .{ .ctrl = true })) return .cancel;
    if (key.matches(vaxis.Key.enter, .{}) or key.matches(vaxis.Key.tab, .{})) {
        if (p.purpose == .save_query and key.matches(vaxis.Key.enter, .{}) and p.query.items.len > 0)
            return .{ .raw = p.query.items };
        if (p.matches.items.len > 0) return .{ .choose = p.matches.items[p.selected] };
        if (p.allow_raw and p.query.items.len > 0) return .{ .raw = p.query.items };
        return .none;
    }
    if (key.matches(vaxis.Key.down, .{}) or key.matches('n', .{ .ctrl = true })) {
        if (p.selected + 1 < p.matches.items.len) p.selected += 1;
    } else if (key.matches(vaxis.Key.up, .{}) or key.matches('p', .{ .ctrl = true })) {
        p.selected -|= 1;
    } else if (key.matches(vaxis.Key.page_down, .{})) {
        p.selected = @min(p.selected + 10, p.matches.items.len -| 1);
    } else if (key.matches(vaxis.Key.page_up, .{})) {
        p.selected -|= 10;
    } else if (key.matches(vaxis.Key.backspace, .{})) {
        if (p.query.items.len > 0) {
            var i = p.query.items.len - 1;
            while (i > 0 and (p.query.items[i] & 0xC0) == 0x80) i -= 1;
            p.query.shrinkRetainingCapacity(i);
            try p.refilter();
        }
    } else if (key.matches('u', .{ .ctrl = true })) {
        p.query.clearRetainingCapacity();
        try p.refilter();
    } else if (key.text) |t| {
        if (!key.mods.ctrl and !key.mods.alt) {
            try p.query.appendSlice(p.gpa, t);
            try p.refilter();
        }
    }
    return .none;
}

pub fn scrollBy(p: *Picker, delta: isize) void {
    const n = p.matches.items.len;
    if (n == 0) return;
    if (delta < 0) {
        p.selected -|= @intCast(-delta);
    } else {
        p.selected = @min(p.selected + @as(usize, @intCast(delta)), n - 1);
    }
}

pub fn draw(p: *Picker, win: vaxis.Window, a: Allocator) Allocator.Error!void {
    const w: u16 = @min(win.width -| 4, 90);
    const preview_rows: u16 = if (p.purpose == .query or p.purpose == .history or p.purpose == .confirm_sql) @min(6, win.height -| 12) else 0;
    const visible: usize = @min(@max(p.matches.items.len, 1), @as(usize, win.height -| (8 + preview_rows)), 15);
    // borders (2) + title + query + blank line
    const h: u16 = @intCast(visible + 5 + preview_rows);
    const box = win.child(.{
        .x_off = @intCast((win.width -| w) / 2),
        .y_off = @intCast(@max((win.height -| h) / 3, 1)),
        .width = w,
        .height = h,
        .border = .{ .where = .all, .style = theme.border_focus },
    });
    box.clear();

    _ = box.print(&.{.{ .text = p.title, .style = theme.accent_bold }}, .{ .row_offset = 0, .col_offset = 1, .wrap = .none });
    const prompt = "> ";
    _ = box.print(&.{
        .{ .text = prompt, .style = theme.accent_bold },
        .{ .text = p.query.items },
    }, .{ .row_offset = 1, .col_offset = 1, .wrap = .none });
    box.showCursor(@intCast(@min(1 + render.displayWidth(prompt) + render.displayWidth(p.query.items), box.width -| 1)), 1);
    box.setCursorShape(.beam);

    if (visible > 0) {
        if (p.selected < p.top) p.top = p.selected;
        if (p.selected >= p.top + visible) p.top = p.selected + 1 - visible;
        p.top = @min(p.top, p.matches.items.len -| visible);
    } else {
        p.top = 0;
    }

    if (p.matches.items.len == 0) {
        const msg: []const u8 = if (p.purpose == .export_csv or p.purpose == .export_json) "type a path and filename · enter exports · esc cancels" else if (p.purpose == .save_query) "type a name · enter saves · esc cancels" else if (p.allow_raw and p.query.items.len > 0) "no match — enter connects to this URL / path" else "no matches";
        _ = box.print(&.{.{ .text = msg, .style = theme.dim }}, .{ .row_offset = 3, .col_offset = 1, .wrap = .none });
        return;
    }
    if (preview_rows > 0) {
        _ = box.print(&.{.{ .text = if (p.purpose == .confirm_sql) "enter: choose · esc: cancel · nothing has run" else "enter: load into editor · esc: cancel", .style = theme.dim }}, .{ .row_offset = @intCast(visible + 3), .col_offset = 1, .wrap = .none });
        const preview = if (p.purpose == .confirm_sql) p.items[1].value else p.items[p.matches.items[p.selected]].value;
        var lines = std.mem.splitScalar(u8, preview, '\n');
        var row: u16 = @intCast(visible + 4);
        while (lines.next()) |line| {
            if (row >= box.height) break;
            _ = box.print(&.{.{ .text = line, .style = theme.info }}, .{ .row_offset = row, .col_offset = 1, .wrap = .none });
            row += 1;
        }
    }
    var label_w: usize = 0;
    const shown = p.matches.items[p.top..@min(p.top + visible, p.matches.items.len)];
    for (shown) |m| label_w = @max(label_w, render.displayWidth(p.items[m].label));
    label_w = @min(label_w, w / 2);

    for (p.matches.items[p.top..], 0..) |m, i| {
        if (i >= visible) break;
        const it = p.items[m];
        const sel = p.top + i == p.selected;
        const style: vaxis.Style = if (sel) theme.popup_selected else .{};
        const row: u16 = @intCast(i + 3);
        if (sel) {
            var x: u16 = 0;
            while (x < box.width) : (x += 1) box.writeCell(x, row, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
        }
        const fit = render.fitWidth(it.label, label_w);
        const pad = label_w - fit.width + 2;
        const detail_style = if (sel) style else theme.dim;
        _ = box.print(&.{
            .{ .text = if (sel) " > " else "   ", .style = style },
            .{ .text = fit.text, .style = .{ .bold = true, .reverse = sel } },
            .{ .text = try spaces(a, pad), .style = style },
            .{ .text = it.detail, .style = detail_style },
        }, .{ .row_offset = row, .wrap = .none });
    }
    if (p.matches.items.len > visible) {
        const more = try std.fmt.allocPrint(a, "{d}/{d}", .{ p.selected + 1, p.matches.items.len });
        _ = box.print(&.{.{ .text = more, .style = theme.dim }}, .{
            .row_offset = 0,
            .col_offset = box.width -| @as(u16, @intCast(more.len + 1)),
            .wrap = .none,
        });
    }
}

fn spaces(a: Allocator, n: usize) Allocator.Error![]const u8 {
    const s = try a.alloc(u8, n);
    @memset(s, ' ');
    return s;
}

test "picker initialization cleans up every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(a: Allocator) !void {
            const p = try Picker.init(a, .query, "Saved queries", &.{.{ .label = "example", .detail = "select 1", .value = "select 1" }}, false);
            defer p.deinit();
            _ = try p.handleKey(.{ .codepoint = 'x', .text = "x" });
        }
    }.run, .{});
}

test "picker keeps exact and substring table matches" {
    const p = try Picker.init(std.testing.allocator, .browse, "Tables", &.{ .{ .label = "networks" }, .{ .label = "ne" }, .{ .label = "some_ne" } }, false);
    defer p.deinit();
    for ([_][]const u8{ "n", "e" }) |text| {
        _ = try p.handleKey(.{ .codepoint = text[0], .text = text });
        try std.testing.expectEqual(@as(usize, 3), p.matches.items.len);
    }
    try std.testing.expectEqual(@as(usize, 1), p.matches.items[0]);
}

test "picker refilter resets selection before OOM and draw clamps on small or growing terminal" {
    const a = std.testing.allocator;
    // OOM mid-refilter must not leave selected/top out of bounds.
    var items: [16]Item = undefined;
    for (&items, 0..) |*it, i| it.* = .{ .label = if (i % 2 == 0) "alpha" else "beta" };
    var failing = std.testing.FailingAllocator.init(a, .{});
    const p = try Picker.init(failing.allocator(), .browse, "Tables", &items, false);
    defer p.deinit();
    p.selected = 10;
    p.top = 5;
    p.matches.deinit(failing.allocator());
    p.matches = .empty;
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, p.refilter());
    try std.testing.expectEqual(@as(usize, 0), p.selected);
    try std.testing.expectEqual(@as(usize, 0), p.top);

    // Draw on a tiny terminal (height 8 -> visible 0) and after growing taller from scrolled bottom.
    const p2 = try Picker.init(a, .browse, "Tables", &items, false);
    defer p2.deinit();
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();

    // Small screen (height 12 -> visible 4), scroll to bottom
    var small = try vaxis.Screen.init(a, .{ .cols = 60, .rows = 12, .x_pixel = 0, .y_pixel = 0 });
    defer small.deinit(a);
    const small_win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 60, .height = 12, .screen = &small };
    p2.selected = 15;
    try p2.draw(small_win, arena.allocator());
    try std.testing.expectEqual(@as(usize, 12), p2.top);

    // Grow taller (height 24 -> visible 15): top must clamp to 16 - 15 = 1
    var tall = try vaxis.Screen.init(a, .{ .cols = 60, .rows = 24, .x_pixel = 0, .y_pixel = 0 });
    defer tall.deinit(a);
    const tall_win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 60, .height = 24, .screen = &tall };
    try p2.draw(tall_win, arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), p2.top);

    // Very short terminal (height 8 -> visible 0): must not underflow or panic
    var tiny = try vaxis.Screen.init(a, .{ .cols = 60, .rows = 8, .x_pixel = 0, .y_pixel = 0 });
    defer tiny.deinit(a);
    const tiny_win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 60, .height = 8, .screen = &tiny };
    try p2.draw(tiny_win, arena.allocator());
    try std.testing.expectEqual(@as(usize, 0), p2.top);
}
