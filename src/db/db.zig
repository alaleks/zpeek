//! Driver-independent connection interface.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const conninfo = @import("../conninfo.zig");
const lexer = @import("../sql/lexer.zig");
pub const Kind = conninfo.Kind;
pub const SqliteType = enum { integer, real, text, blob, null_value };

const sqlite = @import("sqlite.zig");
const postgres = @import("postgres.zig");
const mysql = @import("mysql.zig");
const clickhouse = @import("clickhouse.zig");

/// Result of one statement. Values are kept in their text form; `null` is SQL NULL.
pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    columns: []const []const u8 = &.{},
    /// PostgreSQL boolean columns; empty when the driver does not provide types.
    boolean_columns: []const bool = &.{},
    /// Original SQLite storage classes in row-major order, when requested.
    sqlite_types: []const SqliteType = &.{},
    rows: []const []const ?[]const u8 = &.{},
    row_storage: ?struct { gpa: Allocator, allocation: [][]const ?[]const u8 } = null,
    /// Rows changed by INSERT/UPDATE/DELETE when the server reports it.
    affected_rows: ?u64 = null,
    elapsed_ms: ?i64 = null,
    /// Short status line, e.g. "SELECT 3" or "CREATE TABLE".
    status: []const u8 = "",
    /// True when more rows were returned than `QueryOptions.max_rows`; the
    /// extra rows were read and discarded.
    truncated: bool = false,
    /// Approximate retained row storage, used to bound transcript memory.
    retained_bytes: usize = 0,

    pub fn deinit(r: *Result) void {
        if (r.row_storage) |storage| storage.gpa.free(storage.allocation);
        r.arena.deinit();
    }

    pub fn capacity(r: *const Result) usize {
        return r.arena.queryCapacity() +| (if (r.row_storage) |storage| storage.allocation.len *| @sizeOf([]const ?[]const u8) else @as(usize, 0));
    }

    pub fn hasRows(r: Result) bool {
        return r.columns.len > 0;
    }
};

/// A row pointer array and one contiguous buffer for its non-null values.
pub const RowBuffer = struct {
    row: []?[]const u8,
    remaining: []u8,
    size: usize,

    pub fn put(r: *RowBuffer, index: usize, value: ?[]const u8) void {
        const v = value orelse {
            r.row[index] = null;
            return;
        };
        const dest = r.reserve(index, v.len);
        @memcpy(dest, v);
    }

    pub fn reserve(r: *RowBuffer, index: usize, len: usize) []u8 {
        const dest = r.remaining[0..len];
        r.row[index] = dest;
        r.remaining = r.remaining[len..];
        return dest;
    }
};

pub const StreamError = error{StreamStopped} || Allocator.Error;

/// Delivers rows in borrowed batches as the server produces them. Row slices are
/// valid only until the callback returns. Column names remain
/// valid until the next result set. Returning `error.StreamStopped` aborts the
/// query immediately (the connection may be closed by the driver). Columns
/// arrive in an empty `rows` batch before the result's rows.
pub const StreamOptions = struct {
    ctx: ?*anyopaque = null,
    on_batch: *const fn (ctx: ?*anyopaque, columns: []const []const u8, rows: []const []const ?[]const u8) StreamError!void,
    /// Row count per batch after the first batch (the first row is delivered immediately).
    batch_rows: usize = 256,
    /// Approximate payload size per batch in bytes.
    batch_bytes: usize = 64 * 1024,
};

/// Helper used by drivers to accumulate rows into a Result, or deliver them in batches.
pub const ResultBuilder = struct {
    result: Result,
    gpa: Allocator,
    rows: std.ArrayList([]const ?[]const u8) = .empty,
    fields: std.ArrayList(?[]const u8) = .empty,
    row_chunk: []align(@alignOf(?[]const u8)) u8 = &.{},
    next_chunk_bytes: usize = 8 * 1024,
    stored_bytes: usize = 0,
    batch_arena: std.heap.ArenaAllocator,
    stream: ?StreamOptions = null,
    stream_rows: usize = 0,
    batch_bytes: usize = 0,
    batches_sent: usize = 0,
    stream_failed: bool = false,

    pub fn init(gpa: Allocator) ResultBuilder {
        return .{ .gpa = gpa, .result = .{ .arena = .init(gpa) }, .batch_arena = .init(gpa) };
    }

    pub fn allocator(b: *ResultBuilder) Allocator {
        return b.result.arena.allocator();
    }

    /// Discard the previous result before allocating metadata or rows for the next one.
    pub fn resetResult(b: *ResultBuilder) (Allocator.Error || error{StreamStopped})!void {
        if (b.stream != null) try b.flushStream();
        _ = b.result.arena.reset(.free_all);
        _ = b.batch_arena.reset(.free_all);
        b.rows.clearRetainingCapacity();
        b.fields.clearRetainingCapacity();
        const gpa = b.gpa;
        const arena = b.result.arena;
        const batch_arena = b.batch_arena;
        const rows = b.rows;
        const fields = b.fields;
        const stream = b.stream;
        const stream_failed = b.stream_failed;
        b.* = .{
            .gpa = gpa,
            .result = .{ .arena = arena },
            .batch_arena = batch_arena,
            .rows = rows,
            .fields = fields,
            .stream = stream,
            .stream_failed = stream_failed,
        };
    }

    pub fn totalRows(b: *const ResultBuilder) usize {
        return if (b.stream != null) b.stream_rows else b.rows.items.len;
    }

    /// Borrowed from the current packet until RowBuffer.put copies the values.
    pub fn scratchFields(b: *ResultBuilder, count: usize) ![]?[]const u8 {
        try b.fields.resize(b.gpa, count);
        return b.fields.items;
    }

    pub fn allocRow(b: *ResultBuilder, ncols: usize, value_bytes: usize, opts: QueryOptions) Allocator.Error!?RowBuffer {
        const pointer_bytes = std.math.mul(usize, ncols, @sizeOf(?[]const u8)) catch return error.OutOfMemory;
        const row_bytes = std.math.add(usize, pointer_bytes, value_bytes) catch return error.OutOfMemory;
        if (!b.acceptsRow(row_bytes, opts)) return null;
        const a = if (b.stream != null) b.batch_arena.allocator() else b.allocator();
        const alignment = @alignOf(?[]const u8);
        const padded_bytes = std.math.add(usize, row_bytes, alignment - 1) catch return error.OutOfMemory;
        const stride = std.mem.alignBackward(usize, padded_bytes, alignment);
        if (b.row_chunk.len < stride) {
            const chunk_bytes = @max(stride, @min(b.next_chunk_bytes, opts.max_bytes - b.stored_bytes, stride *| (opts.max_rows - b.totalRows())));
            b.row_chunk = try a.alignedAlloc(u8, .of(?[]const u8), std.mem.alignBackward(usize, chunk_bytes, alignment));
            b.next_chunk_bytes = @min(64 * 1024, @max(b.next_chunk_bytes, stride) *| 2);
        }
        const block = b.row_chunk[0..row_bytes];
        b.row_chunk = @alignCast(b.row_chunk[stride..]);
        const row = std.mem.bytesAsSlice(?[]const u8, block[0..pointer_bytes]);
        const data = block[pointer_bytes..];
        return .{ .row = row, .remaining = data, .size = row_bytes };
    }

    pub fn setColumns(b: *ResultBuilder, names: []const []const u8) (Allocator.Error || error{StreamStopped})!void {
        if (b.stream != null) try b.flushStream();
        std.debug.assert(b.rows.items.len == 0);
        b.result.columns = names;
        if (b.stream) |s| if (names.len > 0 and !b.stream_failed) s.on_batch(s.ctx, names, &.{}) catch |err| {
            b.stream_failed = true;
            return err;
        };
    }

    pub fn commitRow(b: *ResultBuilder, row: RowBuffer) (Allocator.Error || error{StreamStopped})!void {
        try b.rows.append(b.gpa, row.row);
        const added = row.size - row.remaining.len;
        b.stored_bytes += added;
        if (b.stream) |s| {
            b.stream_rows += 1;
            b.batch_bytes += added;
            if (b.batches_sent == 0 or b.rows.items.len >= @max(s.batch_rows, 1) or b.batch_bytes >= @max(s.batch_bytes, 1)) try b.flushStream();
        }
    }

    pub fn flushStream(b: *ResultBuilder) (Allocator.Error || error{StreamStopped})!void {
        const s = b.stream orelse return;
        if (b.stream_failed) {
            b.discardStreamBatch();
            return;
        }
        if (b.rows.items.len > 0) {
            s.on_batch(s.ctx, b.result.columns, b.rows.items) catch |err| {
                b.stream_failed = true;
                b.discardStreamBatch();
                return err;
            };
            b.batches_sent += 1;
        }
        b.discardStreamBatch();
    }

    fn discardStreamBatch(b: *ResultBuilder) void {
        b.rows.clearRetainingCapacity();
        _ = b.batch_arena.reset(.{ .retain_with_limit = @import("../memory.zig").retained_buffer_limit });
        b.row_chunk = &.{};
        b.batch_bytes = 0;
    }

    pub fn addRow(b: *ResultBuilder, row: []const ?[]const u8, opts: QueryOptions) Allocator.Error!void {
        var row_bytes: usize = row.len *| @sizeOf(?[]const u8);
        for (row) |cell| if (cell) |value| {
            row_bytes +|= value.len;
        };
        if (!b.acceptsRow(row_bytes, opts)) return;
        try b.rows.append(b.gpa, row);
        b.stored_bytes += row_bytes;
    }

    /// Drivers call this before copying a row into the result arena.
    pub fn acceptsRow(b: *ResultBuilder, row_bytes: usize, opts: QueryOptions) bool {
        if (b.full(opts) or row_bytes > opts.max_bytes -| b.stored_bytes) {
            b.result.truncated = true;
            return false;
        }
        return true;
    }

    /// True when a result limit is reached; drivers then skip storing rows.
    pub fn full(b: *const ResultBuilder, opts: QueryOptions) bool {
        return b.result.truncated or b.totalRows() >= opts.max_rows or b.stored_bytes >= opts.max_bytes;
    }

    pub fn finishQuery(b: *ResultBuilder) (Allocator.Error || error{StreamStopped})!Result {
        try b.flushStream();
        return b.finish();
    }

    pub fn finish(b: *ResultBuilder) Result {
        b.batch_arena.deinit();
        b.batch_arena = .init(b.gpa);
        b.result.rows = b.rows.items;
        b.result.row_storage = .{ .gpa = b.gpa, .allocation = b.rows.allocatedSlice() };
        b.result.retained_bytes +|= (if (b.stream != null) 0 else b.stored_bytes) +| b.rows.capacity *| @sizeOf([]const ?[]const u8);
        b.rows = .empty;
        return b.result;
    }

    pub fn deinit(b: *ResultBuilder) void {
        b.batch_arena.deinit();
        b.fields.deinit(b.gpa);
        b.rows.deinit(b.gpa);
        b.result.deinit();
    }
};

test "packed rows preserve nulls and empty values and respect the byte budget" {
    var builder = ResultBuilder.init(std.testing.allocator);
    defer builder.deinit();
    var row = (try builder.allocRow(4, 3, .{})).?;
    row.put(0, "ab");
    row.put(1, null);
    row.put(2, "");
    row.put(3, "c");
    try std.testing.expectEqualStrings("ab", row.row[0].?);
    try std.testing.expect(row.row[1] == null);
    try std.testing.expectEqualStrings("", row.row[2].?);
    try std.testing.expectEqualStrings("c", row.row[3].?);
    try std.testing.expectEqual(@intFromPtr(row.row.ptr) + 4 * @sizeOf(?[]const u8), @intFromPtr(row.row[0].?.ptr));
    try std.testing.expectEqual(@as(usize, 0), row.remaining.len);
    try builder.commitRow(row);
    try std.testing.expect((try builder.allocRow(1, 1, .{ .max_bytes = builder.stored_bytes })) == null);
    try std.testing.expectError(error.OutOfMemory, builder.allocRow(std.math.maxInt(usize), 1, .{}));
}

pub const QueryOptions = struct {
    max_rows: usize = std.math.maxInt(usize),
    max_bytes: usize = 16 * 1024 * 1024,
    retain_cell_types: bool = false,
    /// When set, rows are delivered to the callback and not retained in Result.rows.
    stream: ?StreamOptions = null,
};

test "short results fit in a small allocation budget" {
    var memory: [16 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&memory);
    var result = blk: {
        var builder = ResultBuilder.init(fixed.allocator());
        errdefer builder.deinit();
        try builder.setColumns(&.{ "id", "name", "note" });
        var row = (try builder.allocRow(3, 7, .{})).?;
        row.put(0, "1");
        row.put(1, "日本");
        row.put(2, null);
        try builder.commitRow(row);
        break :blk builder.finish();
    };
    defer result.deinit();
    try std.testing.expect(result.capacity() < memory.len);
    try std.testing.expectEqualStrings("日本", result.rows[0][1].?);
    try std.testing.expect(result.rows[0][2] == null);
}

test "stream_failed marks failed callbacks so cleanup does not replay them" {
    const Failing = struct {
        calls: usize = 0,
        fn onBatch(ctx: ?*anyopaque, _: []const []const u8, _: []const []const ?[]const u8) StreamError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            return error.StreamStopped;
        }
    };
    var failing: Failing = .{};
    var result = blk: {
        var b = ResultBuilder.init(std.testing.allocator);
        errdefer b.deinit();
        b.stream = .{ .ctx = &failing, .on_batch = Failing.onBatch };
        try std.testing.expectError(error.StreamStopped, b.setColumns(&.{"id"}));
        try std.testing.expect(b.stream_failed);
        // Pending rows must never reach a failed callback, including after reset/flush.
        var row = (try b.allocRow(1, 1, .{})).?;
        row.put(0, "x");
        try b.commitRow(row);
        try b.resetResult();
        var later = (try b.allocRow(1, 1, .{})).?;
        later.put(0, "y");
        try b.commitRow(later);
        try b.flushStream();
        break :blk try b.finishQuery();
    };
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 1), failing.calls);
}

test "resetResult preserves scratch field capacity across results" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var b = ResultBuilder.init(failing.allocator());
    defer b.deinit();
    try b.setColumns(&.{"id"});
    const fields = try b.scratchFields(8);
    fields[0] = "value";
    const fields_ptr = fields.ptr;
    try b.resetResult();
    failing.fail_index = failing.alloc_index;
    const reused = try b.scratchFields(8);
    try std.testing.expectEqual(@as(usize, 8), reused.len);
    try std.testing.expectEqual(fields_ptr, reused.ptr);
    try std.testing.expect(!failing.has_induced_failure);
}

test "row chunks bound backing allocations and preserve earlier values" {
    var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    var builder = ResultBuilder.init(std.testing.allocator);
    builder.result.arena.child_allocator = counted.allocator();
    defer builder.deinit();
    try builder.setColumns(&.{"id"});
    for (0..5000) |i| {
        const value: [3]u8 = @splat(@intCast(i % 251));
        var row = (try builder.allocRow(1, value.len, .{})).?;
        row.put(0, &value);
        try builder.commitRow(row);
    }
    // Count row data separately from growth of the array of row references.
    try std.testing.expect(counted.allocations <= 4);
    counted.fail_index = counted.alloc_index;
    try std.testing.expect(builder.result.arena.queryCapacity() < 1024 * 1024);
    try std.testing.expectError(error.OutOfMemory, builder.allocRow(1, 1024 * 1024, .{}));
    for (builder.rows.items, 0..) |row, i| {
        const value: [3]u8 = @splat(@intCast(i % 251));
        try std.testing.expectEqualStrings(&value, row[0].?);
    }
}

test "row chunks respect small limits and accept values larger than a chunk" {
    for ([_]QueryOptions{ .{ .max_rows = 1 }, .{ .max_bytes = @sizeOf(?[]const u8) + 1 } }) |opts| {
        var memory: [256]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&memory);
        // Bound row chunks independently of the row-reference list's growth.
        var builder = ResultBuilder.init(std.testing.allocator);
        builder.result.arena.child_allocator = fixed.allocator();
        defer builder.deinit();
        var row = (try builder.allocRow(1, 1, opts)).?;
        row.put(0, "x");
        try builder.commitRow(row);
        try std.testing.expect((try builder.allocRow(1, 1, opts)) == null);
        try std.testing.expectEqualStrings("x", builder.rows.items[0][0].?);
    }
    var builder = ResultBuilder.init(std.testing.allocator);
    defer builder.deinit();
    const value: [64 * 1024 + 1]u8 = @splat('x');
    var row = (try builder.allocRow(1, value.len, .{})).?;
    row.put(0, &value);
    try builder.commitRow(row);
    try std.testing.expectEqualStrings(&value, builder.rows.items[0][0].?);
}

pub const QueryError = error{
    /// The server rejected the statement; see `Connection.lastError`.
    QueryFailed,
    /// The connection is unusable; the caller should reconnect.
    ConnectionLost,
    Canceled,
    AccessDenied,
    /// A streaming callback asked to stop the query early.
    StreamStopped,
} || Allocator.Error;

pub const ConnectError = error{ConnectFailed} || Allocator.Error;

/// Human readable error text written by drivers.
pub const ErrorText = struct {
    buf: std.ArrayList(u8) = .empty,

    pub fn set(e: *ErrorText, gpa: Allocator, comptime fmt: []const u8, args: anytype) void {
        e.buf.clearRetainingCapacity();
        e.buf.print(gpa, fmt, args) catch {};
    }

    pub fn slice(e: ErrorText) []const u8 {
        return e.buf.items;
    }

    pub fn deinit(e: *ErrorText, gpa: Allocator) void {
        e.buf.deinit(gpa);
    }
};

pub const Connection = struct {
    ptr: *anyopaque,
    vtable: *const VTable,
    kind: Kind,
    access: conninfo.Access = .full,
    /// Server version string, e.g. "16.2" or "11.4.2-MariaDB".
    server_version: []const u8 = "",

    pub const VTable = struct {
        query: *const fn (ptr: *anyopaque, gpa: Allocator, sql: []const u8, opts: QueryOptions) QueryError!Result,
        last_error: *const fn (ptr: *anyopaque) []const u8,
        /// Asks the server to stop the running query. Called from another
        /// thread while `query` is in progress; must be thread-safe.
        cancel: *const fn (ptr: *anyopaque) void,
        close: *const fn (ptr: *anyopaque) void,
    };

    pub fn query(c: Connection, gpa: Allocator, sql: []const u8) QueryError!Result {
        return c.queryOpts(gpa, sql, .{});
    }

    pub fn queryOpts(c: Connection, gpa: Allocator, sql: []const u8, opts: QueryOptions) QueryError!Result {
        const dialect: lexer.Dialect = switch (c.kind) {
            .postgres => .postgres,
            .mysql, .clickhouse => .mysql,
            .sqlite => .sqlite,
        };
        if (c.access.violation(sql, dialect) != null) return error.AccessDenied;
        if (c.access != .full and lexer.hasDeleteWithoutWhere(sql, dialect)) return error.AccessDenied;
        return c.vtable.query(c.ptr, gpa, sql, opts);
    }

    /// Streams rows to `opts.on_batch` with no row or byte cap and returns only
    /// result metadata/status. `Result.rows` is empty; rows arrive via the callback.
    pub fn streamQuery(c: Connection, gpa: Allocator, sql: []const u8, stream: StreamOptions) QueryError!Result {
        return c.queryOpts(gpa, sql, .{ .max_bytes = std.math.maxInt(usize), .stream = stream });
    }

    pub fn cancel(c: Connection) void {
        c.vtable.cancel(c.ptr);
    }

    pub fn lastError(c: Connection) []const u8 {
        return c.vtable.last_error(c.ptr);
    }

    pub fn close(c: Connection) void {
        c.vtable.close(c.ptr);
    }
};

/// Opens a connection. On failure `err_out` receives a description.
pub fn connect(gpa: Allocator, io: Io, params: conninfo.Params, err_out: *ErrorText) ConnectError!Connection {
    const Race = union(enum) {
        connection: ConnectError!Connection,
        timer: Io.Cancelable!void,
    };
    var results: [2]Race = undefined;
    var race: Io.Select(Race) = .init(io, &results);
    race.concurrent(.connection, connectRaw, .{ gpa, io, params, err_out }) catch return connectRaw(gpa, io, params, err_out);
    race.concurrent(.timer, Io.sleep, .{ io, Io.Duration.fromSeconds(30), Io.Clock.awake }) catch {
        const first = race.await() catch {
            while (race.cancel()) |late| closeLateConnection(late);
            return error.ConnectFailed;
        };
        return first.connection;
    };
    const first = race.await() catch {
        while (race.cancel()) |late| closeLateConnection(late);
        return error.ConnectFailed;
    };
    while (race.cancel()) |late| closeLateConnection(late);
    return switch (first) {
        .connection => |result| result,
        .timer => {
            err_out.set(gpa, "connection timed out after 30 s during handshake", .{});
            return error.ConnectFailed;
        },
    };
}

fn closeLateConnection(result: anytype) void {
    switch (result) {
        .connection => |conn| if (conn) |c| c.close() else |_| {},
        .timer => {},
    }
}

fn connectRaw(gpa: Allocator, io: Io, params: conninfo.Params, err_out: *ErrorText) ConnectError!Connection {
    var conn = try switch (params.kind) {
        .sqlite => sqlite.connect(gpa, params, err_out),
        .postgres => postgres.connect(gpa, io, params, err_out),
        .mysql => mysql.connect(gpa, io, params, err_out),
        .clickhouse => clickhouse.connect(gpa, io, params, err_out),
    };
    // SQLite opens the file read-only and ClickHouse sends readonly=2 with
    // every request; the network servers get a read-only session.
    if (params.access != .read_only) {
        conn.access = params.access;
        return conn;
    }
    const sql = switch (params.kind) {
        .postgres => "SET default_transaction_read_only = on",
        .mysql => "SET SESSION TRANSACTION READ ONLY",
        .sqlite, .clickhouse => {
            conn.access = params.access;
            return conn;
        },
    };
    var r = conn.query(gpa, sql) catch |err| {
        // Fail closed: never hand out a writable session for a read-only entry.
        err_out.set(gpa, "cannot make the session read-only: {s}", .{conn.lastError()});
        conn.close();
        return if (err == error.OutOfMemory) error.OutOfMemory else error.ConnectFailed;
    };
    r.deinit();
    conn.access = params.access;
    return conn;
}

test {
    _ = sqlite;
    _ = postgres;
    _ = mysql;
    _ = clickhouse;
}

test "read-delete connection refuses schema writes and only deletes matching rows" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "app.sqlite", .data = "" });
    const path = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "app.sqlite" });
    var err: ErrorText = .{};
    defer err.deinit(gpa);
    const full = try connect(gpa, std.testing.io, .{ .kind = .sqlite, .database = path }, &err);
    defer full.close();
    var setup = try full.query(gpa, "create table people(id integer primary key); insert into people values (1), (2), (3);");
    setup.deinit();
    const limited = try connect(gpa, std.testing.io, .{ .kind = .sqlite, .database = path, .access = .read_delete }, &err);
    defer limited.close();
    var columns = try limited.query(gpa, "select * from pragma_table_info('people')");
    columns.deinit();
    var removed = try limited.query(gpa, "delete from people where id = 1");
    removed.deinit();
    for ([_][]const u8{
        "create table other(id integer)",
        "create view other as select * from people",
        "create index idx on people(id)",
        "alter table people add column name text",
        "drop table people",
        "insert into people values (4)",
        "update people set id = 4",
        "delete from people",
        "delete from people where id = 2; drop table people",
        "pragma writable_schema = on",
    }) |sql| try std.testing.expectError(error.AccessDenied, limited.query(gpa, sql));
    var rows = try limited.query(gpa, "select id from people order by id");
    defer rows.deinit();
    try std.testing.expectEqual(@as(usize, 2), rows.rows.len);
    try std.testing.expectEqualStrings("2", rows.rows[0][0].?);
    var trigger = try full.query(gpa, "create table audit(id integer); create trigger audit_delete after delete on people begin insert into audit values (old.id); end;");
    trigger.deinit();
    // SQLite's authorizer also rejects writes hidden in an existing trigger.
    try std.testing.expectError(error.QueryFailed, limited.query(gpa, "delete from people where id = 2"));
    try std.testing.expectError(error.QueryFailed, limited.vtable.query(limited.ptr, gpa, "drop table people", .{}));
    var remaining = try limited.query(gpa, "select count(*) from people");
    defer remaining.deinit();
    try std.testing.expectEqualStrings("2", remaining.rows[0][0].?);
}

test "result byte limit stops storing rows" {
    var b: ResultBuilder = .init(std.testing.allocator);
    defer b.deinit();
    const opts: QueryOptions = .{ .max_bytes = 3 };
    try b.addRow(&.{"abcd"}, opts);
    try std.testing.expect(b.result.truncated);
    try std.testing.expectEqual(@as(usize, 0), b.rows.items.len);
    try std.testing.expect(b.full(opts));
}

test "resetResult releases row memory and restores the byte budget" {
    var b: ResultBuilder = .init(std.testing.allocator);
    errdefer b.deinit();
    const opts: QueryOptions = .{ .max_bytes = @sizeOf(?[]const u8) + 4 };
    try b.setColumns(&.{"a"});
    var row1 = (try b.allocRow(1, 4, opts)).?;
    row1.put(0, "1234");
    try b.commitRow(row1);
    try std.testing.expect(b.full(opts));

    try b.resetResult();
    try std.testing.expectEqual(@as(usize, 0), b.result.arena.queryCapacity());
    try b.setColumns(&.{"b"});
    try std.testing.expect(!b.full(opts));
    var row2 = (try b.allocRow(1, 2, opts)).?;
    row2.put(0, "ok");
    try b.commitRow(row2);
    var res = b.finish();
    defer res.deinit();
    try std.testing.expect(!res.truncated);
    try std.testing.expectEqual(@as(usize, 1), res.rows.len);
    try std.testing.expectEqualStrings("ok", res.rows[0][0].?);
}

test "resetResult flushes a partial stream batch before the next result" {
    const Collector = struct {
        rows: usize = 0,
        fn onBatch(ctx: ?*anyopaque, _: []const []const u8, rows: []const []const ?[]const u8) StreamError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.rows += rows.len;
        }
    };

    var collector: Collector = .{};
    var b: ResultBuilder = .init(std.testing.allocator);
    errdefer b.deinit();
    b.stream = .{ .ctx = &collector, .on_batch = Collector.onBatch, .batch_rows = 256 };

    try b.setColumns(&.{"first"});
    var first = (try b.allocRow(1, 1, .{})).?;
    first.put(0, "1");
    try b.commitRow(first); // First row is sent immediately.
    var pending = (try b.allocRow(1, 1, .{})).?;
    pending.put(0, "2");
    try b.commitRow(pending); // This row waits for the next batch.

    try b.resetResult();
    try b.setColumns(&.{"second"});
    var last = (try b.allocRow(1, 1, .{})).?;
    last.put(0, "3");
    try b.commitRow(last);
    var result = try b.finishQuery();
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 3), collector.rows);
}

fn buildOwnedRows(a: Allocator) !void {
    var builder = ResultBuilder.init(a);
    errdefer builder.deinit();
    try builder.setColumns(&.{"id"});
    for (0..1000) |_| {
        var row = (try builder.allocRow(1, 3, .{})).?;
        row.put(0, "123");
        try builder.commitRow(row);
    }
    var result = builder.finish();
    defer result.deinit();
    std.debug.assert(result.row_storage != null);
    std.debug.assert(result.rows.len == 1000);
    std.debug.assert(result.capacity() > result.arena.queryCapacity());
    std.debug.assert(std.mem.eql(u8, result.rows[999][0].?, "123"));
}

test "row storage transfers ownership and survives allocation failures" {
    try buildOwnedRows(std.testing.allocator);
    // In-place arena/list growth otherwise changes the allocation count between runs.
    var no_resize = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(no_resize.allocator(), buildOwnedRows, .{});
}

test "discarding an oversized stream batch bounds the next batch arena" {
    var b = ResultBuilder.init(std.testing.allocator);
    defer b.deinit();
    const limit = @import("../memory.zig").retained_buffer_limit;
    _ = try b.batch_arena.allocator().alloc(u8, limit * 4);
    b.discardStreamBatch();
    try std.testing.expect(b.batch_arena.queryCapacity() <= limit);
}
