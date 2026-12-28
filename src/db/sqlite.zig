//! SQLite driver on top of the vendored amalgamation.

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("sqlite_c");
const db = @import("db.zig");
const conninfo = @import("../conninfo.zig");
const schema = @import("schema.zig");
const lexer = @import("../sql/lexer.zig");

const Sqlite = struct {
    gpa: Allocator,
    handle: *c.sqlite3,
    err: db.ErrorText = .{},

    const vtable: db.Connection.VTable = .{
        .query = query,
        .last_error = lastError,
        .cancel = cancel,
        .close = close,
    };

    fn query(ptr: *anyopaque, gpa: Allocator, sql: []const u8, opts: db.QueryOptions) db.QueryError!db.Result {
        const self: *Sqlite = @ptrCast(@alignCast(ptr));
        var builder: db.ResultBuilder = .init(gpa);
        builder.stream = opts.stream;
        errdefer builder.deinit();

        if (std.mem.indexOfScalar(u8, sql, 0) != null) {
            self.err.set(self.gpa, "SQL contains a NUL byte", .{});
            return error.QueryFailed;
        }
        var rest = sql;
        var ran_any = false;
        var cells: std.ArrayList(Cell) = .empty;
        defer cells.deinit(gpa);
        while (true) {
            rest = std.mem.trimStart(u8, rest, " \t\r\n;");
            if (rest.len == 0) break;

            var stmt: ?*c.sqlite3_stmt = null;
            var tail: [*c]const u8 = null;
            const rc = c.sqlite3_prepare_v2(self.handle, rest.ptr, @intCast(rest.len), &stmt, &tail);
            if (rc != c.SQLITE_OK) {
                self.setError();
                return if ((rc & 0xff) == c.SQLITE_INTERRUPT) error.Canceled else error.QueryFailed;
            }
            const consumed = @intFromPtr(tail) - @intFromPtr(rest.ptr);
            if (consumed == 0) {
                if (stmt) |s| _ = c.sqlite3_finalize(s);
                self.err.set(self.gpa, "SQLite did not consume the SQL input", .{});
                return error.QueryFailed;
            }
            rest = rest[consumed..];
            const s = stmt orelse continue; // comment-only input
            defer _ = c.sqlite3_finalize(s);
            ran_any = true;
            self.runStatement(s, &builder, opts, &cells) catch |err| {
                if (err != error.StreamStopped) try builder.flushStream();
                return err;
            };
        }
        if (!ran_any) builder.result.status = "OK";
        return builder.finishQuery();
    }

    fn runStatement(self: *Sqlite, s: *c.sqlite3_stmt, b: *db.ResultBuilder, opts: db.QueryOptions, cell_buf: *std.ArrayList(Cell)) db.QueryError!void {
        try b.resetResult();
        const a = b.allocator();
        var types: std.ArrayList(db.SqliteType) = .empty;
        const ncols: usize = @intCast(c.sqlite3_column_count(s));
        try cell_buf.resize(b.gpa, ncols);
        const cells = cell_buf.items;
        const word = firstWord(std.mem.span(c.sqlite3_sql(s)));
        const dml = isDml(word) or (std.ascii.eqlIgnoreCase(word, "with") and c.sqlite3_stmt_readonly(s) == 0);
        if (ncols > 0) {
            const names = try allocColumnNames(a, s, ncols);
            try b.setColumns(names);
        }

        while (true) {
            const rc = c.sqlite3_step(s);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) {
                self.setError();
                return if (rc == c.SQLITE_INTERRUPT) error.Canceled else error.QueryFailed;
            }
            if (b.full(opts)) {
                b.result.truncated = true;
                // Finish RETURNING writes to commit them and obtain the real affected count.
                if (dml) continue;
                break;
            }
            var value_bytes: usize = 0;
            const types_start = types.items.len;
            for (0..ncols) |i| {
                const index: c_int = @intCast(i);
                const storage = c.sqlite3_column_type(s, index);
                if (opts.retain_cell_types) try types.append(a, switch (storage) {
                    c.SQLITE_INTEGER => .integer,
                    c.SQLITE_FLOAT => .real,
                    c.SQLITE_TEXT => .text,
                    c.SQLITE_BLOB => .blob,
                    else => .null_value,
                });
                const ptr: ?[*]const u8 = switch (storage) {
                    c.SQLITE_NULL => null,
                    c.SQLITE_BLOB => @as(?[*]const u8, @ptrCast(c.sqlite3_column_blob(s, index))),
                    else => c.sqlite3_column_text(s, index),
                };
                if (columnConversionError(storage, if (ptr) |p| @as(*const anyopaque, @ptrCast(p)) else null, c.sqlite3_errcode(self.handle))) |code| {
                    self.setError();
                    return if (code == c.SQLITE_INTERRUPT) error.Canceled else error.QueryFailed;
                }
                const size: usize = if (ptr == null) 0 else @intCast(c.sqlite3_column_bytes(s, index));
                cells[i] = .{
                    .value = if (ptr) |bytes| bytes[0..size] else if (storage == c.SQLITE_NULL) null else "",
                    .blob = storage == c.SQLITE_BLOB,
                };
                value_bytes +|= if (storage == c.SQLITE_BLOB) hexBlobLen(size) else size;
            }
            var row = (try b.allocRow(ncols, value_bytes, opts)) orelse {
                types.shrinkRetainingCapacity(types_start);
                if (dml) continue;
                break;
            };
            for (cells, 0..) |cell, i| {
                if (cell.blob) {
                    const bytes = cell.value orelse "";
                    hexBlobInto(row.reserve(i, hexBlobLen(bytes.len)), bytes);
                } else row.put(i, cell.value);
            }
            try b.commitRow(row);
        }
        b.result.sqlite_types = types.items;

        if (ncols > 0) {
            b.result.affected_rows = if (dml) @intCast(c.sqlite3_changes64(self.handle)) else null;
            const n = b.totalRows();
            b.result.status = try std.fmt.allocPrint(a, "{d}{s} row{s}", .{
                n, if (b.result.truncated) "+" else "", plural(n),
            });
        } else {
            const verb = try std.ascii.allocUpperString(a, word);
            if (dml) {
                const changes: u64 = @intCast(c.sqlite3_changes64(self.handle));
                b.result.affected_rows = changes;
                b.result.status = try std.fmt.allocPrint(a, "{s} {d}", .{ verb, changes });
            } else {
                b.result.affected_rows = null;
                b.result.status = verb;
            }
        }
    }

    // SQLite owns the values until the next step.
    const Cell = struct { value: ?[]const u8, blob: bool };

    fn setError(self: *Sqlite) void {
        self.err.set(self.gpa, "ERROR: {s}", .{std.mem.span(c.sqlite3_errmsg(self.handle))});
    }

    fn cancel(ptr: *anyopaque) void {
        const self: *Sqlite = @ptrCast(@alignCast(ptr));
        c.sqlite3_interrupt(self.handle);
    }

    fn lastError(ptr: *anyopaque) []const u8 {
        const self: *Sqlite = @ptrCast(@alignCast(ptr));
        return self.err.slice();
    }

    fn close(ptr: *anyopaque) void {
        const self: *Sqlite = @ptrCast(@alignCast(ptr));
        _ = c.sqlite3_close_v2(self.handle);
        self.err.deinit(self.gpa);
        self.gpa.destroy(self);
    }
};

pub fn connect(gpa: Allocator, params: conninfo.Params, err_out: *db.ErrorText) db.ConnectError!db.Connection {
    const path = try gpa.dupeSentinel(u8, params.database, 0);
    defer gpa.free(path);

    var handle: ?*c.sqlite3 = null;
    // No SQLITE_OPEN_CREATE: a typo in the path should not silently create an empty database.
    const flags = (if (params.access == .read_only) c.SQLITE_OPEN_READONLY else c.SQLITE_OPEN_READWRITE) | c.SQLITE_OPEN_URI;
    const rc = c.sqlite3_open_v2(path.ptr, &handle, flags, null);
    if (rc != c.SQLITE_OK) {
        if (handle) |h| {
            err_out.set(gpa, "{s}: {s}", .{ params.database, std.mem.span(c.sqlite3_errmsg(h)) });
            _ = c.sqlite3_close_v2(h);
        } else {
            err_out.set(gpa, "{s}: cannot open database", .{params.database});
        }
        return error.ConnectFailed;
    }
    errdefer _ = c.sqlite3_close_v2(handle.?);

    if (params.access == .read_delete and c.sqlite3_set_authorizer(handle.?, authorizeReadDelete, null) != c.SQLITE_OK) {
        err_out.set(gpa, "cannot restrict SQLite to reading and row deletion", .{});
        return error.ConnectFailed;
    }

    const self = try gpa.create(Sqlite);
    self.* = .{ .gpa = gpa, .handle = handle.? };
    _ = c.sqlite3_extended_result_codes(self.handle, 1);
    _ = c.sqlite3_busy_timeout(self.handle, 2000);
    return .{
        .ptr = self,
        .vtable = &Sqlite.vtable,
        .kind = .sqlite,
        .server_version = std.mem.span(c.sqlite3_libversion()),
    };
}

fn authorizeReadDelete(_: ?*anyopaque, action: c_int, first: [*c]const u8, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8) callconv(.c) c_int {
    return switch (action) {
        c.SQLITE_SELECT, c.SQLITE_READ, c.SQLITE_FUNCTION, c.SQLITE_RECURSIVE => c.SQLITE_OK,
        c.SQLITE_DELETE => if (first != null and !std.ascii.eqlIgnoreCase(std.mem.span(first), "sqlite_master") and
            !std.ascii.eqlIgnoreCase(std.mem.span(first), "sqlite_schema") and
            !std.ascii.eqlIgnoreCase(std.mem.span(first), "sqlite_temp_master") and
            !std.ascii.eqlIgnoreCase(std.mem.span(first), "sqlite_temp_schema")) c.SQLITE_OK else c.SQLITE_DENY,
        c.SQLITE_PRAGMA => if (first != null and lexer.isReadPragma(std.mem.span(first))) c.SQLITE_OK else c.SQLITE_DENY,
        else => c.SQLITE_DENY,
    };
}

fn hexBlobLen(len: usize) usize {
    return 3 + @as(usize, @min(len, 64)) * 2 + (if (len > 64) std.fmt.count("… ({d} bytes)", .{len}) else @as(usize, 0));
}

fn hexBlobInto(out: []u8, bytes: []const u8) void {
    const digits = "0123456789abcdef";
    const shown = @min(bytes.len, 64);
    var pos: usize = 0;
    out[pos] = 'x';
    out[pos + 1] = '\'';
    pos += 2;
    for (bytes[0..shown]) |byte| {
        out[pos] = digits[byte >> 4];
        out[pos + 1] = digits[byte & 0x0f];
        pos += 2;
    }
    out[pos] = '\'';
    pos += 1;
    if (shown < bytes.len) _ = std.fmt.bufPrint(out[pos..], "… ({d} bytes)", .{bytes.len}) catch unreachable;
}

fn allocColumnNames(a: Allocator, s: *c.sqlite3_stmt, ncols: usize) Allocator.Error![][]const u8 {
    const names = try a.alloc([]const u8, ncols);
    var total: usize = 0;
    for (0..ncols) |i| {
        const name = std.mem.span(c.sqlite3_column_name(s, @intCast(i)));
        total = std.math.add(usize, total, name.len) catch return error.OutOfMemory;
    }
    const buf = try a.alloc(u8, total);
    var offset: usize = 0;
    for (names, 0..) |*name, i| {
        const source = std.mem.span(c.sqlite3_column_name(s, @intCast(i)));
        @memcpy(buf[offset..][0..source.len], source);
        name.* = buf[offset..][0..source.len];
        offset += source.len;
    }
    return names;
}

/// A NULL conversion pointer for a non-NULL value is only valid for an empty
/// value; any other error code must not be silently turned into "".
fn columnConversionError(storage: c_int, ptr: ?*const anyopaque, errcode: c_int) ?c_int {
    if (storage == c.SQLITE_NULL or ptr != null) return null;
    const primary = errcode & 0xff;
    if (primary == c.SQLITE_OK or primary == c.SQLITE_ROW or primary == c.SQLITE_DONE) return null;
    return primary;
}

fn firstWord(sql: []const u8) []const u8 {
    var tokens: lexer.Iterator = .initDialect(sql, .sqlite);
    while (tokens.next()) |token| {
        if (token.tag != .whitespace and token.tag != .comment) return token.text(sql);
    }
    return "";
}

fn isDml(word: []const u8) bool {
    for ([_][]const u8{ "insert", "update", "delete", "replace" }) |w| {
        if (std.ascii.eqlIgnoreCase(word, w)) return true;
    }
    return false;
}

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

test "SQLite column conversion failures are not treated as empty values" {
    const a = std.testing.allocator;
    try std.testing.expectEqual(@as(?c_int, null), columnConversionError(c.SQLITE_NULL, null, c.SQLITE_NOMEM));
    const dummy: u8 = 1;
    try std.testing.expectEqual(@as(?c_int, null), columnConversionError(c.SQLITE_TEXT, &dummy, c.SQLITE_NOMEM));
    try std.testing.expectEqual(@as(?c_int, null), columnConversionError(c.SQLITE_BLOB, null, c.SQLITE_OK));
    try std.testing.expectEqual(@as(?c_int, null), columnConversionError(c.SQLITE_BLOB, null, c.SQLITE_ROW));
    try std.testing.expectEqual(@as(?c_int, null), columnConversionError(c.SQLITE_BLOB, null, c.SQLITE_DONE));
    try std.testing.expectEqual(@as(?c_int, c.SQLITE_NOMEM), columnConversionError(c.SQLITE_TEXT, null, c.SQLITE_NOMEM));
    try std.testing.expectEqual(@as(?c_int, c.SQLITE_NOMEM), columnConversionError(c.SQLITE_BLOB, null, c.SQLITE_NOMEM));
    try std.testing.expectEqual(@as(?c_int, c.SQLITE_INTERRUPT), columnConversionError(c.SQLITE_TEXT, null, c.SQLITE_INTERRUPT));

    var err: db.ErrorText = .{};
    defer err.deinit(a);
    const conn = try connect(a, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    defer conn.close();
    var result = try conn.query(a, "select '', x'', null, cast(x'' as text)");
    defer result.deinit();
    try std.testing.expectEqualStrings("", result.rows[0][0].?);
    try std.testing.expect(result.rows[0][1] != null);
    try std.testing.expect(result.rows[0][2] == null);
    try std.testing.expectEqualStrings("", result.rows[0][3].?);
}

test "SQLite column names use two allocations and row scratch is reused" {
    const a = std.testing.allocator;
    var err: db.ErrorText = .{};
    defer err.deinit(a);
    const conn = try connect(a, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    defer conn.close();
    const self: *Sqlite = @ptrCast(@alignCast(conn.ptr));

    var stmt: ?*c.sqlite3_stmt = null;
    const sql = "select 1 as alpha, 2 as beta, 3 as gamma, 4 as delta";
    var tail: [*c]const u8 = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(self.handle, sql, -1, &stmt, &tail));
    defer _ = c.sqlite3_finalize(stmt.?);

    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 2 });
    const names = try allocColumnNames(failing.allocator(), stmt.?, 4);
    defer failing.allocator().free(names);
    const buf: []u8 = @constCast(names[0].ptr[0 .. "alpha".len + "beta".len + "gamma".len + "delta".len]);
    defer failing.allocator().free(buf);
    try std.testing.expectEqual(@as(usize, 2), failing.allocations);
    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expectEqualStrings("alpha", names[0]);
    try std.testing.expectEqualStrings("delta", names[3]);

    var builder = db.ResultBuilder.init(a);
    defer builder.deinit();
    var cells: std.ArrayList(Sqlite.Cell) = .empty;
    defer cells.deinit(a);
    try self.runStatement(stmt.?, &builder, .{}, &cells);
    try std.testing.expectEqual(@as(usize, 4), cells.items.len);
    try std.testing.expect(cells.capacity >= 4);
    try std.testing.expectEqualStrings("4", builder.rows.items[0][3].?);
    const scratch_ptr = cells.items.ptr;
    try self.runStatement(stmt.?, &builder, .{}, &cells);
    try std.testing.expectEqual(scratch_ptr, cells.items.ptr);
}

test "oversized text is rejected before allocation and BLOB uses preview size" {
    const a = std.testing.allocator;
    var err: db.ErrorText = .{};
    defer err.deinit(a);
    const conn = try connect(a, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    defer conn.close();
    var memory: [32 * 1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    var large = try conn.queryOpts(fixed.allocator(), "select printf('%.*c', 1000000, 'x')", .{ .max_bytes = 512 });
    try std.testing.expect(large.truncated);
    try std.testing.expectEqual(@as(usize, 0), large.rows.len);
    large.deinit();
    fixed.reset();
    var blob = try conn.queryOpts(fixed.allocator(), "select zeroblob(1000000)", .{ .max_bytes = 512 });
    defer blob.deinit();
    try std.testing.expectEqual(@as(usize, 1), blob.rows.len);
    try std.testing.expect(!blob.truncated);
    try std.testing.expect(std.mem.endsWith(u8, blob.rows[0][0].?, "(1000000 bytes)"));
    var setup = try conn.query(a, "create table t(id integer)");
    setup.deinit();
    var insert = try conn.queryOpts(a, "insert into t values(1),(2),(3) returning printf('%.*c', 10000, 'x')", .{ .max_bytes = 512 });
    defer insert.deinit();
    try std.testing.expectEqual(@as(?u64, 3), insert.affected_rows);
    var count = try conn.query(a, "select count(*) from t");
    defer count.deinit();
    try std.testing.expectEqualStrings("3", count.rows[0][0].?);
}

test "borrowed SQLite values survive subsequent steps and distinguish empty values from NULL" {
    const a = std.testing.allocator;
    var err: db.ErrorText = .{};
    defer err.deinit(a);
    const conn = try connect(a, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    defer conn.close();
    var result = try conn.query(a, "select 42, '', null, x'' union all select 99, 'text', 1, x'ab'");
    defer result.deinit();
    try std.testing.expectEqualStrings("42", result.rows[0][0].?);
    try std.testing.expectEqualStrings("", result.rows[0][1].?);
    try std.testing.expect(result.rows[0][2] == null);
    try std.testing.expect(result.rows[0][3] != null);
    try std.testing.expectEqualStrings("text", result.rows[1][1].?);
}

test "sqlite in-memory round trip" {
    const gpa = std.testing.allocator;
    var err: db.ErrorText = .{};
    defer err.deinit(gpa);
    const conn = try connect(gpa, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    defer conn.close();

    var r1 = try conn.query(gpa, "create table t(id integer primary key, name text, data blob); insert into t(name, data) values ('a', x'00ff'), (null, null);");
    defer r1.deinit();
    try std.testing.expectEqual(@as(?u64, 2), r1.affected_rows);

    var r2 = try conn.query(gpa, "select id, name, data from t order by id");
    defer r2.deinit();
    try std.testing.expectEqual(@as(usize, 3), r2.columns.len);
    try std.testing.expectEqual(@as(usize, 2), r2.rows.len);
    try std.testing.expectEqualStrings("a", r2.rows[0][1].?);
    try std.testing.expectEqualStrings("x'00ff'", r2.rows[0][2].?);
    try std.testing.expect(r2.rows[1][1] == null);

    var r3 = try conn.queryOpts(gpa, "with recursive n(v) as (select 1 union all select v + 1 from n where v < 1000) select v from n", .{ .max_rows = 10 });
    defer r3.deinit();
    try std.testing.expectEqual(@as(usize, 10), r3.rows.len);
    try std.testing.expect(r3.truncated);

    try std.testing.expectError(error.QueryFailed, conn.query(gpa, "select * from missing"));
    try std.testing.expect(std.mem.indexOf(u8, conn.lastError(), "missing") != null);
}

test "RETURNING keeps the actual affected count when returned rows are limited" {
    const a = std.testing.allocator;
    var err: db.ErrorText = .{};
    defer err.deinit(a);
    const conn = try connect(a, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    defer conn.close();
    var setup = try conn.query(a, "create table t(id integer); insert into t values(1),(2),(3);");
    setup.deinit();
    var result = try conn.queryOpts(a, "-- comment\nwith input as (select 1) update t set id=id+1 returning id", .{ .max_rows = 1 });
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 1), result.rows.len);
    try std.testing.expect(result.truncated);
    try std.testing.expectEqual(@as(?u64, 3), result.affected_rows);
    var empty = try conn.query(a, "update t set id=4 where false returning id");
    defer empty.deinit();
    try std.testing.expectEqual(@as(?u64, 0), empty.affected_rows);
}

test "read-only sqlite refuses writes" {
    const gpa = std.testing.allocator;
    var err: db.ErrorText = .{};
    defer err.deinit(gpa);
    const conn = try connect(gpa, .{ .kind = .sqlite, .database = ":memory:", .access = .read_only }, &err);
    defer conn.close();
    try std.testing.expectError(error.QueryFailed, conn.query(gpa, "create table t(id integer)"));
    try std.testing.expect(std.mem.indexOf(u8, conn.lastError(), "readonly") != null);
    var r = try conn.query(gpa, "select 1");
    r.deinit();
}

test "schema browsing and selected definitions run on SQLite" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var err: db.ErrorText = .{};
    defer err.deinit(gpa);
    const conn = try connect(gpa, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    defer conn.close();

    var setup = try conn.query(gpa,
        \\create table people(id integer primary key, name text);
        \\insert into people values (1, 'Alice'), (2, 'Bob');
        \\create table audit(name text);
        \\create view named_people as select name from people;
        \\create trigger audit_delete after delete on people begin insert into audit values(old.name); end;
    );
    defer setup.deinit();

    for ([_]struct { object: schema.Object, expected: []const u8 }{
        .{ .object = .tables, .expected = "people" },
        .{ .object = .views, .expected = "named_people" },
        .{ .object = .triggers, .expected = "audit_delete" },
    }) |case| {
        var listed = try conn.query(gpa, schema.listSql(.sqlite, case.object).?);
        defer listed.deinit();
        var found = false;
        for (listed.rows) |row| for (row) |cell| {
            if (cell != null and std.mem.eql(u8, cell.?, case.expected)) found = true;
        };
        try std.testing.expect(found);
    }

    for ([_]struct { object: schema.Object, name: []const u8, source: []const u8 }{
        .{ .object = .views, .name = "named_people", .source = "select name from people" },
        .{ .object = .triggers, .name = "audit_delete", .source = "insert into audit" },
    }) |case| {
        const sql = try schema.definitionSqlForObject(a, .sqlite, case.object, case.name, "");
        var definition = try conn.query(gpa, sql);
        defer definition.deinit();
        try std.testing.expectEqual(@as(usize, 1), definition.rows.len);
        try std.testing.expect(std.mem.indexOf(u8, definition.rows[0][2].?, case.source) != null);
    }

    var table_definition = try conn.query(gpa, try schema.definitionSql(a, .sqlite, "people"));
    defer table_definition.deinit();
    try std.testing.expectEqual(@as(usize, 0), table_definition.rows.len);
    for ([_][]const u8{ "named_people", "audit_delete" }) |name| {
        var definition = try conn.query(gpa, try schema.definitionSql(a, .sqlite, name));
        defer definition.deinit();
        try std.testing.expectEqual(@as(usize, 1), definition.rows.len);
    }

    var page = try conn.query(gpa, try schema.browseSql(a, .sqlite, "people", "id > 1", .{ .column = "id", .descending = true }, 1, 0));
    defer page.deinit();
    try std.testing.expectEqual(@as(usize, 1), page.rows.len);
    try std.testing.expectEqualStrings("Bob", page.rows[0][1].?);

    var keys = try conn.query(gpa, try schema.primaryKeySql(a, .sqlite, "people"));
    defer keys.deinit();
    try std.testing.expectEqualStrings("id", keys.rows[0][0].?);
    var deleted = try conn.query(gpa, try schema.deleteRowSql(a, .sqlite, "people", &.{"id"}, &.{"1"}));
    defer deleted.deinit();
    try std.testing.expectEqual(@as(?u64, 1), deleted.affected_rows);
    var audit = try conn.query(gpa, "select name from audit");
    defer audit.deinit();
    try std.testing.expectEqualStrings("Alice", audit.rows[0][0].?);
}

test "foreign key metadata and composite row lookup on SQLite" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var err: db.ErrorText = .{};
    defer err.deinit(gpa);
    const conn = try connect(gpa, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    defer conn.close();
    var setup = try conn.query(gpa,
        \\create table parent(tenant text, id text, label text, primary key(tenant, id));
        \\insert into parent values ('a', 'O''Brien', 'Alice'), ('b', 'O''Brien', 'Bob');
        \\create table child(tenant text, parent_id text, foreign key(tenant, parent_id) references parent(tenant, id));
        \\create table single_parent(id integer primary key, label text);
        \\create table single_child(parent_id integer references single_parent);
    );
    defer setup.deinit();
    var keys = try conn.query(gpa, (try schema.foreignKeySql(a, .sqlite, "child")).?);
    defer keys.deinit();
    try std.testing.expectEqual(@as(usize, 2), keys.rows.len);
    try std.testing.expectEqualStrings(keys.rows[0][0].?, keys.rows[1][0].?);
    try std.testing.expectEqualStrings("tenant", keys.rows[0][1].?);
    try std.testing.expectEqualStrings("id", keys.rows[1][4].?);
    const sql = try schema.foreignRowSql(a, .sqlite, "parent", &.{ "tenant", "id" }, &.{ "b", "O'Brien" });
    var target = try conn.query(gpa, sql);
    defer target.deinit();
    try std.testing.expectEqual(@as(usize, 1), target.rows.len);
    try std.testing.expectEqualStrings("Bob", target.rows[0][2].?);
    var implicit = try conn.query(gpa, (try schema.foreignKeySql(a, .sqlite, "single_child")).?);
    defer implicit.deinit();
    try std.testing.expectEqualStrings("id", implicit.rows[0][4].?);
}

test "SQLite browse metadata comes from the attached schema" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var err: db.ErrorText = .{};
    defer err.deinit(gpa);
    const conn = try connect(gpa, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    defer conn.close();

    var setup = try conn.query(gpa,
        \\create table example(id integer primary key, main_name text unique);
        \\create view summary as select 1;
        \\attach ':memory:' as extra;
        \\create table extra.example(id integer, item integer primary key, extra_name text unique);
        \\create table extra.child(ref integer references example);
        \\create view extra.summary as select 2;
        \\insert into extra.example values (1, 1, 'first'), (1, 2, 'second');
    );
    setup.deinit();
    var keys = try conn.query(gpa, try schema.primaryKeySql(a, .sqlite, "extra.example"));
    defer keys.deinit();
    try std.testing.expectEqual(@as(usize, 1), keys.rows.len);
    try std.testing.expectEqualStrings("item", keys.rows[0][0].?);

    var deleted = try conn.query(gpa, try schema.deleteRowSql(a, .sqlite, "extra.example", &.{keys.rows[0][0].?}, &.{"1"}));
    defer deleted.deinit();
    try std.testing.expectEqual(@as(?u64, 1), deleted.affected_rows);

    const describe = try schema.describeSql(a, .sqlite, "extra.example");
    var indexes = try conn.query(gpa, describe[1]);
    defer indexes.deinit();
    try std.testing.expectEqualStrings("extra_name", indexes.rows[0][2].?);
    var unique = try conn.query(gpa, try schema.uniqueKeySql(a, .sqlite, "extra.example"));
    defer unique.deinit();
    try std.testing.expectEqualStrings("extra_name", unique.rows[0][0].?);
    var foreign = try conn.query(gpa, (try schema.foreignKeySql(a, .sqlite, "extra.child")).?);
    defer foreign.deinit();
    try std.testing.expectEqualStrings("extra", foreign.rows[0][2].?);
    try std.testing.expectEqualStrings("item", foreign.rows[0][4].?);
    var def = try conn.query(gpa, try schema.definitionSql(a, .sqlite, "extra.summary"));
    defer def.deinit();
    try std.testing.expect(std.mem.endsWith(u8, def.rows[0][2].?, "select 2"));
}

test "failed SQLite batch stops and explicit rollback restores transaction" {
    const a = std.testing.allocator;
    var err: db.ErrorText = .{};
    defer err.deinit(a);
    const conn = try connect(a, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    defer conn.close();
    var setup = try conn.query(a, "create table t(id integer primary key); insert into t values(1)");
    setup.deinit();
    try std.testing.expectError(error.QueryFailed, conn.query(a, "begin; insert into t values(2); insert into t values(1); insert into t values(3); commit"));
    var pending = try conn.query(a, "select count(*) from t");
    defer pending.deinit();
    try std.testing.expectEqualStrings("2", pending.rows[0][0].?);
    var rollback = try conn.query(a, "rollback");
    rollback.deinit();
    var remaining = try conn.query(a, "select count(*) from t");
    defer remaining.deinit();
    try std.testing.expectEqualStrings("1", remaining.rows[0][0].?);
    var success = try conn.query(a, "begin; insert into t values(4); commit; select sum(id) from t");
    defer success.deinit();
    try std.testing.expectEqualStrings("5", success.rows[0][0].?);
}

test "SQLite cancellation interrupts execution and connection remains usable" {
    const a = std.testing.allocator;
    var err: db.ErrorText = .{};
    defer err.deinit(a);
    const conn = try connect(a, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    defer conn.close();
    const self: *Sqlite = @ptrCast(@alignCast(conn.ptr));
    const Progress = struct {
        fn interrupt(context: ?*anyopaque) callconv(.c) c_int {
            Sqlite.cancel(context.?);
            return 0;
        }
    };
    c.sqlite3_progress_handler(self.handle, 100, Progress.interrupt, conn.ptr);
    try std.testing.expectError(error.Canceled, conn.query(a, "with recursive n(x) as (select 1 union all select x+1 from n where x<1000000) select sum(x) from n"));
    c.sqlite3_progress_handler(self.handle, 0, null, null);
    var result = try conn.query(a, "select 42");
    defer result.deinit();
    try std.testing.expectEqualStrings("42", result.rows[0][0].?);
}

test "SQLite releases discarded results before allocating the next result" {
    const a = std.testing.allocator;
    var err: db.ErrorText = .{};
    defer err.deinit(a);
    const conn = try connect(a, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    defer conn.close();
    const limit = 512 * 1024;
    var bounded: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .{ .requested_memory_limit = limit };
    defer {
        const status = bounded.deinit();
        std.debug.assert(status == .ok);
    }
    var result = try conn.queryOpts(bounded.allocator(),
        \\select cast(zeroblob(327680) as text);
        \\select cast(zeroblob(327680) as text);
        \\select 'ok';
    , .{ .max_bytes = limit });
    defer result.deinit();
    try std.testing.expect(!result.truncated);
    try std.testing.expectEqual(@as(usize, 1), result.rows.len);
    try std.testing.expectEqualStrings("ok", result.rows[0][0].?);
    try std.testing.expect(result.capacity() < 16 * 1024);
}

test "embedded NUL rejects the whole SQLite batch" {
    const a = std.testing.allocator;
    var err: db.ErrorText = .{};
    defer err.deinit(a);
    const conn = try connect(a, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    defer conn.close();
    try std.testing.expectError(error.QueryFailed, conn.query(a, "create table t(x);\x00select 1"));
    var result = try conn.query(a, "select count(*) from sqlite_schema where name='t'");
    defer result.deinit();
    try std.testing.expectEqualStrings("0", result.rows[0][0].?);
}

test "streamQuery delivers first row immediately with bounded allocations and clean abort" {
    const gpa = std.testing.allocator;
    var err: db.ErrorText = .{};
    defer err.deinit(gpa);
    const conn = try connect(gpa, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    defer conn.close();

    const Collector = struct {
        headers: usize = 0,
        batches: usize = 0,
        rows: usize = 0,
        first_value: i64 = 0,
        bad_column: bool = false,
        stop_after: usize = std.math.maxInt(usize),

        fn onBatch(ctx: ?*anyopaque, columns: []const []const u8, rows: []const []const ?[]const u8) db.StreamError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (rows.len == 0) {
                self.headers += 1;
                self.bad_column = self.bad_column or !std.mem.eql(u8, columns[0], "n");
                return;
            }
            self.batches += 1;
            for (rows) |row| {
                if (self.rows == 0) self.first_value = std.fmt.parseInt(i64, row[0].?, 10) catch -1;
                self.rows += 1;
            }
            if (self.rows >= self.stop_after) return error.StreamStopped;
        }
    };

    const sql = "with recursive n(x) as (select 1 union all select x + 1 from n where x < 10000) select x as n from n";
    for ([_]usize{ 1_000, 10_000 }) |limit| {
        var counted = std.testing.FailingAllocator.init(gpa, .{});
        var col: Collector = .{};
        var res = try conn.queryOpts(counted.allocator(), sql, .{ .max_rows = limit, .max_bytes = std.math.maxInt(usize), .stream = .{
            .ctx = &col,
            .on_batch = Collector.onBatch,
            .batch_rows = 128,
        } });
        defer res.deinit();
        try std.testing.expect(!col.bad_column);
        try std.testing.expectEqual(@as(usize, 1), col.headers);
        try std.testing.expect(col.batches >= 2);
        try std.testing.expectEqual(limit, col.rows);
        if (limit == 1_000) try std.testing.expectEqual(@as(i64, 1), col.first_value);
        try std.testing.expect(counted.allocations < 64);
    }

    // Early abort propagates StreamStopped without leaks and keeps SQLite usable.
    var stopper: Collector = .{ .stop_after = 300 };
    try std.testing.expectError(error.StreamStopped, conn.streamQuery(gpa, sql, .{
        .ctx = &stopper,
        .on_batch = Collector.onBatch,
        .batch_rows = 64,
    }));
    try std.testing.expect(stopper.rows >= 300 and stopper.rows < 400);

    var after = try conn.query(gpa, "select 42");
    defer after.deinit();
    try std.testing.expectEqualStrings("42", after.rows[0][0].?);
}
