//! Streaming export of retained results; values keep the driver's text representation.
const std = @import("std");
const db = @import("db/db.zig");
const render = @import("render.zig");

pub const Format = enum { csv, json };
pub const Selection = struct {
    rows: ?[]const usize = null,
    columns: ?[]const usize = null,
};

/// Borrows matching paths; paths with an appended extension belong to a.
pub fn filePath(a: std.mem.Allocator, path: []const u8, format: Format) std.mem.Allocator.Error![]const u8 {
    if (path.len == 0 or path[path.len - 1] == '/' or
        (@import("builtin").os.tag == .windows and path[path.len - 1] == '\\')) return path;
    const extension = switch (format) {
        .csv => ".csv",
        .json => ".json",
    };
    if (std.ascii.endsWithIgnoreCase(path, extension)) return path;
    return std.mem.concat(a, u8, &.{ path, extension });
}

test "export paths append the selected extension without duplicating it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { path: []const u8, format: Format, expected: []const u8 }{
        .{ .path = "report", .format = .csv, .expected = "report.csv" },
        .{ .path = "folder.with.dots/report", .format = .json, .expected = "folder.with.dots/report.json" },
        .{ .path = "report.csv", .format = .json, .expected = "report.csv.json" },
        .{ .path = "report.CSV", .format = .csv, .expected = "report.CSV" },
        .{ .path = "report.json", .format = .json, .expected = "report.json" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c.expected, try filePath(arena.allocator(), c.path, c.format));
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const existing = "report.csv";
    try std.testing.expectEqual(existing.ptr, (try filePath(failing.allocator(), existing, .csv)).ptr);
    try std.testing.expectEqualStrings("", try filePath(failing.allocator(), "", .csv));
    try std.testing.expectEqualStrings("folder/", try filePath(failing.allocator(), "folder/", .json));
}

pub fn write(w: *std.Io.Writer, result: db.Result, format: Format, selection: Selection) !void {
    const ncols = if (selection.columns) |cols| cols.len else result.columns.len;
    const nrows = if (selection.rows) |rows| rows.len else result.rows.len;
    for (0..ncols) |i| {
        const ci = if (selection.columns) |cols| cols[i] else i;
        if (ci >= result.columns.len) return error.InvalidSelection;
        if (format == .json) for (0..i) |j| {
            const cj = if (selection.columns) |cols| cols[j] else j;
            if (std.mem.eql(u8, result.columns[ci], result.columns[cj])) return error.DuplicateColumns;
        };
    }
    if (format == .csv) {
        for (0..ncols) |i| {
            if (i > 0) try w.writeByte(',');
            try csvString(w, result.columns[if (selection.columns) |cols| cols[i] else i]);
        }
        try w.writeAll("\r\n");
    } else try w.writeByte('[');
    for (0..nrows) |i| {
        const ri = if (selection.rows) |rows| rows[i] else i;
        if (ri >= result.rows.len) return error.InvalidSelection;
        const row = result.rows[ri];
        if (format == .json) try w.writeAll(if (i == 0) "\n  {" else ",\n  {");
        for (0..ncols) |j| {
            const ci = if (selection.columns) |cols| cols[j] else j;
            if (ci >= row.len) return error.InvalidSelection;
            if (j > 0) try w.writeAll(if (format == .csv) "," else ", ");
            if (format == .json) {
                try std.json.Stringify.value(result.columns[ci], .{}, w);
                try w.writeAll(": ");
                try std.json.Stringify.value(row[ci], .{}, w);
            } else if (row[ci]) |value| try csvString(w, value);
        }
        try w.writeAll(if (format == .csv) "\r\n" else "}");
    }
    if (format == .json) try w.writeAll(if (nrows == 0) "]\n" else "\n]\n");
}

fn csvString(w: *std.Io.Writer, value: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    var from: usize = 0;
    for (value, 0..) |c, i| if (c == '"') {
        try w.writeAll(value[from..i]);
        try w.writeAll("\"\"");
        from = i + 1;
    };
    try w.writeAll(value[from..]);
    try w.writeByte('"');
}

pub const StreamFormat = enum { csv, json, table };

/// Formats streaming batches directly to a writer with constant row memory.
/// Pass as `StreamOptions` via `formatter.streamOptions()`. Call `finish` after a
/// successful query to close JSON arrays or the table border. If `onBatch` stops a
/// query with `error.StreamStopped`, check `write_err` for the underlying cause.
pub const StreamFormatter = struct {
    w: *std.Io.Writer,
    format: StreamFormat,
    arena: std.heap.ArenaAllocator,
    columns: []const []const u8 = &.{},
    widths: []usize = &.{},
    rows_in_result: usize = 0,
    total_rows: usize = 0,
    open_result: bool = false,
    write_err: ?anyerror = null,

    const table_col_max = 40;

    pub fn init(gpa: std.mem.Allocator, w: *std.Io.Writer, format: StreamFormat) StreamFormatter {
        return .{ .w = w, .format = format, .arena = .init(gpa) };
    }

    pub fn deinit(self: *StreamFormatter) void {
        self.arena.deinit();
    }

    pub fn streamOptions(self: *StreamFormatter) db.StreamOptions {
        return .{ .ctx = self, .on_batch = onBatch };
    }

    fn onBatch(ctx: ?*anyopaque, columns: []const []const u8, rows: []const []const ?[]const u8) db.StreamError!void {
        const self: *StreamFormatter = @ptrCast(@alignCast(ctx orelse return error.StreamStopped));
        self.run(columns, rows) catch |err| {
            if (self.write_err == null) self.write_err = err;
            return error.StreamStopped;
        };
    }

    fn run(self: *StreamFormatter, columns: []const []const u8, rows: []const []const ?[]const u8) !void {
        if (rows.len == 0) {
            if (columns.len == 0) return;
            try self.startResult(columns);
        } else {
            if (!self.open_result) try self.startResult(columns);
            for (rows) |row| {
                if (row.len < self.columns.len) return error.InvalidRow;
                switch (self.format) {
                    .csv => {
                        for (0..self.columns.len) |j| {
                            if (j > 0) try self.w.writeByte(',');
                            if (row[j]) |value| try csvString(self.w, value);
                        }
                        try self.w.writeAll("\r\n");
                    },
                    .json => {
                        try self.w.writeAll(if (self.rows_in_result == 0) "\n  {" else ",\n  {");
                        for (0..self.columns.len) |j| {
                            if (j > 0) try self.w.writeAll(", ");
                            try std.json.Stringify.value(self.columns[j], .{}, self.w);
                            try self.w.writeAll(": ");
                            try std.json.Stringify.value(row[j], .{}, self.w);
                        }
                        try self.w.writeByte('}');
                    },
                    .table => {
                        try self.w.writeAll("│");
                        var scratch_buf: [preview_scratch]u8 = undefined;
                        var fixed: std.heap.FixedBufferAllocator = .init(&scratch_buf);
                        for (0..self.columns.len) |j| {
                            const width = self.widths[j];
                            const m = try render.previewMeasured(fixed.allocator(), row[j] orelse render.null_text, width);
                            fixed.reset();
                            try self.w.writeByte(' ');
                            try self.w.writeAll(m.text);
                            try writeSpaces(self.w, width -| m.width + 1);
                            try self.w.writeAll("│");
                        }
                        try self.w.writeByte('\n');
                    },
                }
                self.rows_in_result += 1;
            }
            self.total_rows += rows.len;
        }
        try self.w.flush();
    }

    fn startResult(self: *StreamFormatter, columns: []const []const u8) !void {
        try self.closeResult();
        self.columns = columns;
        self.rows_in_result = 0;
        switch (self.format) {
            .csv => {
                for (columns, 0..) |name, j| {
                    if (j > 0) try self.w.writeByte(',');
                    try csvString(self.w, name);
                }
                try self.w.writeAll("\r\n");
            },
            .json => {
                for (columns, 0..) |name, i| {
                    for (columns[0..i]) |prev| {
                        if (std.mem.eql(u8, name, prev)) return error.DuplicateColumns;
                    }
                }
                try self.w.writeByte('[');
            },
            .table => {
                _ = self.arena.reset(.{ .retain_with_limit = 16 * 1024 });
                const a = self.arena.allocator();
                self.widths = try a.alloc(usize, columns.len);
                for (columns, 0..) |name, j| {
                    const line = try render.singleLine(a, name);
                    self.widths[j] = @max(4, @min(render.displayWidth(line), table_col_max));
                }
                try self.tableRule("┌", "┬", "┐");
                try self.w.writeAll("│");
                for (columns, self.widths) |name, width| {
                    const line = try render.singleLine(a, name);
                    const fit = render.fitWidth(line, width);
                    try self.w.writeByte(' ');
                    try self.w.writeAll(fit.text);
                    try writeSpaces(self.w, width - fit.width + 1);
                    try self.w.writeAll("│");
                }
                try self.w.writeByte('\n');
                try self.tableRule("├", "┼", "┤");
            },
        }
        self.open_result = true;
    }

    fn closeResult(self: *StreamFormatter) !void {
        if (!self.open_result) return;
        switch (self.format) {
            .csv => {},
            .json => try self.w.writeAll(if (self.rows_in_result == 0) "]\n" else "\n]\n"),
            .table => try self.tableRule("└", "┴", "┘"),
        }
        self.open_result = false;
    }

    pub fn finish(self: *StreamFormatter) !void {
        try self.closeResult();
        try self.w.flush();
    }

    fn tableRule(self: *StreamFormatter, left: []const u8, mid: []const u8, right: []const u8) !void {
        try self.w.writeAll(left);
        for (self.widths, 0..) |width, i| {
            if (i > 0) try self.w.writeAll(mid);
            for (0..width + 2) |_| try self.w.writeAll("─");
        }
        try self.w.writeAll(right);
        try self.w.writeByte('\n');
    }

    const preview_scratch = 4096 + "…".len;

    fn writeSpaces(w: *std.Io.Writer, n: usize) std.Io.Writer.Error!void {
        const spaces = "                                                                ";
        var rem = n;
        while (rem > 0) {
            const chunk = @min(rem, spaces.len);
            try w.writeAll(spaces[0..chunk]);
            rem -= chunk;
        }
    }
};

pub fn save(io: std.Io, path: []const u8, result: db.Result, format: Format, selection: Selection) !void {
    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{
        .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
    });
    defer file.deinit(io);
    var buffer: [4096]u8 = undefined;
    var writer = file.file.writer(io, &buffer);
    try write(&writer.interface, result, format, selection);
    try writer.interface.flush();
    try file.link(io);
}

test "streaming formatter matches buffered CSV/JSON and handles zero rows and errors" {
    const gpa = std.testing.allocator;
    var result: db.Result = .{
        .arena = .init(gpa),
        .columns = &.{ "name", "note" },
        .rows = &.{ &.{ "Ada, \"A\"", "a\nb" }, &.{ "日本", null }, &.{ "", "" } },
    };
    defer result.deinit();

    inline for ([_]Format{ .csv, .json }) |fmt| {
        const sf: StreamFormat = if (fmt == .csv) .csv else .json;
        var expected_buf: [1024]u8 = undefined;
        var ew: std.Io.Writer = .fixed(&expected_buf);
        try write(&ew, result, fmt, .{});

        var actual_buf: [1024]u8 = undefined;
        var aw: std.Io.Writer = .fixed(&actual_buf);
        var f = StreamFormatter.init(gpa, &aw, sf);
        defer f.deinit();
        const sopts = f.streamOptions();
        try sopts.on_batch(sopts.ctx, result.columns, &.{});
        try sopts.on_batch(sopts.ctx, result.columns, result.rows[0..1]);
        try sopts.on_batch(sopts.ctx, result.columns, result.rows[1..]);
        try f.finish();
        try std.testing.expectEqualStrings(ew.buffered(), aw.buffered());
        try std.testing.expectEqual(@as(usize, 3), f.total_rows);
    }

    // Empty result: header and closing bracket only.
    var empty_buf: [128]u8 = undefined;
    var empty_w: std.Io.Writer = .fixed(&empty_buf);
    {
        var f = StreamFormatter.init(gpa, &empty_w, .json);
        defer f.deinit();
        const sopts = f.streamOptions();
        try sopts.on_batch(sopts.ctx, &.{"id"}, &.{});
        try f.finish();
    }
    try std.testing.expectEqualStrings("[]\n", empty_w.buffered());

    // Duplicate JSON column names stop the stream and record the real error.
    var dup_buf: [128]u8 = undefined;
    var dup_w: std.Io.Writer = .fixed(&dup_buf);
    var dup_f = StreamFormatter.init(gpa, &dup_w, .json);
    defer dup_f.deinit();
    const dup_opts = dup_f.streamOptions();
    try std.testing.expectError(error.StreamStopped, dup_opts.on_batch(dup_opts.ctx, &.{ "x", "x" }, &.{}));
    try std.testing.expect(dup_f.write_err.? == error.DuplicateColumns);

    // Table format streams fixed-width rows without buffering the result.
    var table_buf: [512]u8 = undefined;
    var tw: std.Io.Writer = .fixed(&table_buf);
    {
        var f = StreamFormatter.init(gpa, &tw, .table);
        defer f.deinit();
        const sopts = f.streamOptions();
        try sopts.on_batch(sopts.ctx, &.{ "id", "name" }, &.{});
        try sopts.on_batch(sopts.ctx, &.{ "id", "name" }, &.{&.{ "1", "abc" }});
        try f.finish();
    }
    try std.testing.expect(std.mem.startsWith(u8, tw.buffered(), "┌"));
    try std.testing.expect(std.mem.indexOf(u8, tw.buffered(), "abc") != null);
    try std.testing.expect(std.mem.indexOf(u8, tw.buffered(), "└") != null);
}

test "CSV and JSON preserve nulls, quotes, Unicode and selected row order" {
    var result: db.Result = .{ .arena = .init(std.testing.allocator), .columns = &.{ "name", "note" }, .rows = &.{ &.{ "Ada, \"A\"", "a\nb" }, &.{ "日本", null } } };
    defer result.deinit();
    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try write(&writer, result, .csv, .{});
    try std.testing.expectEqualStrings("\"name\",\"note\"\r\n\"Ada, \"\"A\"\"\",\"a\nb\"\r\n\"日本\",\r\n", writer.buffered());
    writer.end = 0;
    try write(&writer, result, .json, .{ .rows = &.{ 1, 0 }, .columns = &.{1} });
    try std.testing.expectEqualStrings("[\n  {\"note\": null},\n  {\"note\": \"a\\nb\"}\n]\n", writer.buffered());
    writer.end = 0;
    try std.testing.expectError(error.DuplicateColumns, write(&writer, result, .json, .{ .columns = &.{ 0, 0 } }));
}

test "file export is atomic and refuses to overwrite existing data" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "result.csv" });
    defer a.free(path);
    var result: db.Result = .{ .arena = .init(a), .columns = &.{"value"}, .rows = &.{&.{"first"}} };
    defer result.deinit();
    try std.testing.expectError(error.InvalidSelection, save(std.testing.io, path, result, .csv, .{ .rows = &.{99} }));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, a, .limited(4096)));
    try save(std.testing.io, path, result, .csv, .{});
    result.rows = &.{&.{"second"}};
    try std.testing.expectError(error.PathAlreadyExists, save(std.testing.io, path, result, .csv, .{}));
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, a, .limited(4096));
    defer a.free(bytes);
    try std.testing.expectEqualStrings("\"value\"\r\n\"first\"\r\n", bytes);
}
