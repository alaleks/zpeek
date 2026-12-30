//! Paged, thread-safe store for the rows of a streamed query result.
//!
//! The query worker appends batches while the UI thread reads windows of rows.
//! Rows are packed into pages (at most `page_rows` rows or `page_bytes` bytes);
//! each cell is a length-prefixed byte string, so appending allocates nothing
//! once the tail page has reached its working size. With temporary storage the first MiB
//! of pages stay in memory, later pages are written to an unlinked temporary
//! file and read back on demand. Memory use is therefore bounded no matter how
//! many rows arrive, and every row stays reachable by index.
//!
//! The object is reference counted: the transcript entry, an open table view
//! and the running job each hold a reference, and the last release frees it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const db = @import("../db/db.zig");
const render = @import("../render.zig");

const Spool = @This();

pub const Options = struct {
    /// Directory for the temporary spill file; null keeps everything in memory.
    spill_dir: ?Io.Dir = null,
    /// In-memory capacity when temporary storage is unavailable or fails.
    memory_bytes: usize = 4 * 1024 * 1024,
    /// Upper bound for all encoded rows. Later rows are dropped and `truncated` is set.
    max_bytes: u64 = 2 * 1024 * 1024 * 1024,
    page_rows: u32 = 256,
    page_bytes: u32 = 64 * 1024,
};

pub const ReadError = Allocator.Error || error{ Corrupt, SpillRead };

/// A single encoded row above this size is dropped instead of stored.
const max_row_bytes: usize = 256 * 1024 * 1024;
const name_prefix = "zpeek-spool-";
const name_len = name_prefix.len + 16;

const Page = struct {
    first_row: u64,
    rows: u32,
    len: u32,
    /// Encoded rows when resident in memory; null once written to the spill file.
    data: ?[]u8,
    /// Position in the spill file when `data` is null.
    offset: u64,
};

/// Reusable buffers for reading rows. Slices returned by `read` stay valid
/// until the next call that uses the same reader.
pub const Reader = struct {
    gpa: Allocator,
    buf: std.ArrayList(u8) = .empty,
    cells: std.ArrayList(?[]const u8) = .empty,
    rows: std.ArrayList([]const ?[]const u8) = .empty,
    arena: std.heap.ArenaAllocator,

    pub fn init(gpa: Allocator) Reader {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(r: *Reader) void {
        r.buf.deinit(r.gpa);
        r.cells.deinit(r.gpa);
        r.rows.deinit(r.gpa);
        r.arena.deinit();
    }
};

const Snapshot = struct {
    first_row: u64,
    rows: u32,
    ncols: usize,
};

gpa: Allocator,
io: Io,
opts: Options,
refs: std.atomic.Value(u32) = .init(1),
mutex: Io.Mutex = .init,

columns_arena: std.heap.ArenaAllocator,
columns: []const []const u8 = &.{},
pages: std.ArrayList(Page) = .empty,
tail: std.ArrayList(u8) = .empty,
tail_rows: u32 = 0,
/// Rows held by sealed pages; the tail page starts at this row.
sealed_rows: u64 = 0,
encoded_bytes: u64 = 0,
resident_bytes: usize = 0,
dropped: bool = false,
spill_failed: bool = false,
tail_hint: usize = 1024,
file: ?Io.File = null,
file_len: u64 = 0,
/// Set only when the platform could not unlink the open spill file.
file_name: ?[name_len]u8 = null,

/// Lock-free mirrors for polling from the UI thread.
published_rows: std.atomic.Value(u64) = .init(0),
published_resident_bytes: std.atomic.Value(usize) = .init(0),
published_truncated: std.atomic.Value(bool) = .init(false),

pub fn create(gpa: Allocator, io: Io, opts: Options) Allocator.Error!*Spool {
    const s = try gpa.create(Spool);
    s.* = .{ .gpa = gpa, .io = io, .opts = opts, .columns_arena = .init(gpa) };
    return s;
}

pub fn retain(s: *Spool) *Spool {
    _ = s.refs.fetchAdd(1, .monotonic);
    return s;
}

pub fn release(s: *Spool) void {
    if (s.refs.fetchSub(1, .acq_rel) != 1) return;
    s.freePages();
    s.tail.deinit(s.gpa);
    s.pages.deinit(s.gpa);
    s.closeFile();
    s.columns_arena.deinit();
    const gpa = s.gpa;
    gpa.destroy(s);
}

fn lock(s: *Spool) void {
    s.mutex.lockUncancelable(s.io);
}

fn unlock(s: *Spool) void {
    s.mutex.unlock(s.io);
}

fn freePages(s: *Spool) void {
    for (s.pages.items) |page| if (page.data) |data| s.gpa.free(data);
    s.pages.clearRetainingCapacity();
}

fn closeFile(s: *Spool) void {
    const file = s.file orelse return;
    file.close(s.io);
    s.file = null;
    if (s.file_name) |name| {
        if (s.opts.spill_dir) |dir| dir.deleteFile(s.io, &name) catch {};
        s.file_name = null;
    }
}

/// Rows currently stored. Safe to call from any thread without locking.
pub fn count(s: *const Spool) u64 {
    return s.published_rows.load(.acquire);
}

/// True once a limit was hit and later rows were dropped.
pub fn truncated(s: *const Spool) bool {
    return s.published_truncated.load(.acquire);
}

/// Resident pages and tail at the last batch boundary. Never waits for spill I/O.
pub fn residentBytes(s: *const Spool) usize {
    return s.published_resident_bytes.load(.acquire);
}

pub fn columnCount(s: *Spool) usize {
    s.lock();
    defer s.unlock();
    return s.columns.len;
}

/// True once at least one page has been written to the spill file.
pub fn isSpilled(s: *Spool) bool {
    s.lock();
    defer s.unlock();
    return s.file != null;
}

/// Starts a (new) result set. Rows of an earlier result set are discarded.
pub fn setColumns(s: *Spool, names: []const []const u8) Allocator.Error!void {
    s.lock();
    defer s.unlock();
    s.resetLocked();
    const a = s.columns_arena.allocator();
    const copy = try a.alloc([]const u8, names.len);
    for (names, copy) |name, *dst| dst.* = try a.dupe(u8, name);
    s.columns = copy;
}

fn resetLocked(s: *Spool) void {
    s.freePages();
    s.tail.clearRetainingCapacity();
    s.tail_rows = 0;
    s.sealed_rows = 0;
    s.encoded_bytes = 0;
    s.resident_bytes = 0;
    s.dropped = false;
    s.spill_failed = false;
    s.closeFile();
    s.file_len = 0;
    s.columns = &.{};
    _ = s.columns_arena.reset(.retain_capacity);
    s.published_resident_bytes.store(0, .release);
    s.published_rows.store(0, .release);
    s.published_truncated.store(false, .release);
}

/// Receives one stream batch: columns with no rows start a result set, rows are appended.
pub fn receive(s: *Spool, columns: []const []const u8, rows: []const []const ?[]const u8) Allocator.Error!void {
    if (rows.len == 0) {
        if (columns.len > 0) try s.setColumns(columns);
        return;
    }
    try s.append(rows);
}

pub fn append(s: *Spool, rows: []const []const ?[]const u8) Allocator.Error!void {
    s.lock();
    defer s.unlock();
    defer {
        s.published_resident_bytes.store(s.resident_bytes + s.tail.items.len, .release);
        s.published_rows.store(s.sealed_rows + s.tail_rows, .release);
    }
    for (rows) |row| try s.appendRowLocked(row);
}

fn varintLen(v: usize) usize {
    var n: usize = 1;
    var rest = v >> 7;
    while (rest != 0) : (rest >>= 7) n += 1;
    return n;
}

fn putVarint(out: []u8, value: usize) usize {
    var v = value;
    var i: usize = 0;
    while (v >= 0x80) : (i += 1) {
        out[i] = @as(u8, @truncate(v)) | 0x80;
        v >>= 7;
    }
    out[i] = @truncate(v);
    return i + 1;
}

fn getVarint(data: []const u8, pos: *usize) error{Corrupt}!usize {
    var result: usize = 0;
    var shift: u6 = 0;
    while (true) {
        if (pos.* >= data.len or shift > 56) return error.Corrupt;
        const byte = data[pos.*];
        pos.* += 1;
        result |= @as(usize, byte & 0x7f) << @as(u6, @intCast(shift));
        if (byte & 0x80 == 0) return result;
        shift += 7;
    }
}

fn encodedSize(row: []const ?[]const u8, ncols: usize) usize {
    var size: usize = 0;
    for (0..ncols) |i| {
        const cell = if (i < row.len) row[i] else null;
        size +|= if (cell) |v| varintLen(v.len + 1) +| v.len else 1;
    }
    return size;
}

fn canSpill(s: *const Spool) bool {
    return s.opts.spill_dir != null and !s.spill_failed;
}

fn appendRowLocked(s: *Spool, row: []const ?[]const u8) Allocator.Error!void {
    const ncols = s.columns.len;
    if (ncols == 0 or s.dropped) return;
    const need = encodedSize(row, ncols);
    const in_memory = s.resident_bytes + s.tail.items.len;
    if (need > max_row_bytes or need > s.opts.max_bytes -| s.encoded_bytes or
        (!s.canSpill() and need > s.opts.memory_bytes -| in_memory))
    {
        s.dropped = true;
        s.published_truncated.store(true, .release);
        return;
    }
    if (s.tail.capacity == 0) try s.tail.ensureTotalCapacityPrecise(s.gpa, @max(need, s.tail_hint));
    try s.tail.ensureUnusedCapacity(s.gpa, need);
    const out = s.tail.addManyAsSliceAssumeCapacity(need);
    var pos: usize = 0;
    for (0..ncols) |i| {
        const cell = if (i < row.len) row[i] else null;
        if (cell) |v| {
            pos += putVarint(out[pos..], v.len + 1);
            @memcpy(out[pos..][0..v.len], v);
            pos += v.len;
        } else {
            out[pos] = 0;
            pos += 1;
        }
    }
    s.tail_rows += 1;
    s.encoded_bytes += need;
    if (s.tail_rows >= s.opts.page_rows or s.tail.items.len >= s.opts.page_bytes) try s.sealTail();
}

fn sealTail(s: *Spool) Allocator.Error!void {
    const len = s.tail.items.len;
    try s.pages.ensureUnusedCapacity(s.gpa, 1);
    const page_len: u32 = @intCast(len);
    const first_row = s.sealed_rows;
    const spill_threshold = @min(s.opts.memory_bytes, 1024 * 1024);
    if (s.canSpill() and s.resident_bytes + len > spill_threshold) {
        if (s.spillTail()) |offset| {
            s.pages.appendAssumeCapacity(.{ .first_row = first_row, .rows = s.tail_rows, .len = page_len, .data = null, .offset = offset });
            s.finishSeal(len);
            const max_retained = @max(s.opts.page_bytes, 64 * 1024) *| 4;
            if (s.tail.capacity > max_retained) {
                s.tail.deinit(s.gpa);
                s.tail = .empty;
            } else {
                s.tail.clearRetainingCapacity();
            }
            return;
        } else |_| s.spill_failed = true;
    }
    const data = try s.tail.toOwnedSlice(s.gpa);
    s.pages.appendAssumeCapacity(.{ .first_row = first_row, .rows = s.tail_rows, .len = page_len, .data = data, .offset = 0 });
    s.resident_bytes += len;
    s.finishSeal(len);
}

fn finishSeal(s: *Spool, len: usize) void {
    s.sealed_rows += s.tail_rows;
    s.tail_rows = 0;
    const hint_cap = @max(s.opts.page_bytes, 256) *| 2;
    s.tail_hint = @min(@max(len, 256), hint_cap);
}

/// Appends the tail page to the spill file and returns its offset.
fn spillTail(s: *Spool) !u64 {
    if (s.file == null) try s.openSpillFile();
    const file = s.file.?;
    const offset = s.file_len;
    try file.writePositionalAll(s.io, s.tail.items, offset);
    s.file_len += s.tail.items.len;
    return offset;
}

fn openSpillFile(s: *Spool) !void {
    const dir = s.opts.spill_dir orelse return error.NoSpillDir;
    var random: [8]u8 = undefined;
    s.io.random(&random);
    var name = (name_prefix ++ "0000000000000000").*;
    _ = std.fmt.bufPrint(name[name_prefix.len..], "{x:0>16}", .{std.mem.readInt(u64, &random, .little)}) catch unreachable;
    const file = try dir.createFile(s.io, &name, .{
        .read = true,
        .exclusive = true,
        .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
    });
    // Unlink at once so a crash cannot leave the file behind; platforms that
    // refuse to delete open files keep the name and delete it on release.
    dir.deleteFile(s.io, &name) catch {
        s.file_name = name;
    };
    s.file = file;
}

fn snapshotLocked(s: *Spool, r: *Reader, start: u64) ReadError!Snapshot {
    const ncols = s.columns.len;
    if (start >= s.sealed_rows) {
        try r.buf.resize(r.gpa, s.tail.items.len);
        @memcpy(r.buf.items, s.tail.items);
        return .{ .first_row = s.sealed_rows, .rows = s.tail_rows, .ncols = ncols };
    }
    // Last page whose first row is <= start.
    var lo: usize = 0;
    var hi: usize = s.pages.items.len;
    while (hi - lo > 1) {
        const mid = lo + (hi - lo) / 2;
        if (s.pages.items[mid].first_row <= start) lo = mid else hi = mid;
    }
    const page = s.pages.items[lo];
    try r.buf.resize(r.gpa, page.len);
    if (page.data) |data| {
        @memcpy(r.buf.items, data);
    } else {
        const file = s.file orelse return error.SpillRead;
        const got = file.readPositionalAll(s.io, r.buf.items, page.offset) catch return error.SpillRead;
        if (got != page.len) return error.SpillRead;
    }
    return .{ .first_row = page.first_row, .rows = page.rows, .ncols = ncols };
}

/// Returns rows starting at `start` up to the end of the page that holds it,
/// at most `limit` of them; empty when `start` is past the last row. With
/// `preview`, every cell is shortened to that display width.
pub fn read(s: *Spool, r: *Reader, start: u64, limit: usize, preview: ?usize) ReadError![]const []const ?[]const u8 {
    @import("../memory.zig").clear(&r.buf, r.gpa);
    const snap = blk: {
        s.lock();
        defer s.unlock();
        if (start >= s.sealed_rows + s.tail_rows or limit == 0) return &.{};
        break :blk try s.snapshotLocked(r, start);
    };
    const skip: usize = @intCast(start - snap.first_row);
    const n = @min(snap.rows - skip, limit);
    try r.cells.resize(r.gpa, n * snap.ncols);
    try r.rows.resize(r.gpa, n);
    _ = r.arena.reset(.{ .retain_with_limit = render.scratch_limit });
    const data = r.buf.items;
    var pos: usize = 0;
    for (0..skip + n) |row_index| {
        const emit = row_index >= skip;
        const base = (row_index -| skip) * snap.ncols;
        for (0..snap.ncols) |c| {
            const tag = try getVarint(data, &pos);
            if (tag == 0) {
                if (emit) r.cells.items[base + c] = null;
                continue;
            }
            const len = tag - 1;
            if (len > data.len - pos) return error.Corrupt;
            if (emit) {
                const value = data[pos..][0..len];
                r.cells.items[base + c] = if (preview) |width|
                    (try render.previewMeasured(r.arena.allocator(), value, width)).text
                else
                    value;
            }
            pos += len;
        }
        if (emit) r.rows.items[row_index - skip] = r.cells.items[base..][0..snap.ncols];
    }
    return r.rows.items;
}

/// Copies up to `max_rows` rows from `start` into a new Result. `preview`
/// shortens every cell to that display width (like the transcript does).
pub fn readResult(s: *Spool, gpa: Allocator, start: u64, max_rows: usize, preview: ?usize) ReadError!db.Result {
    return s.readWindow(gpa, start, max_rows, preview, std.math.maxInt(usize));
}

pub fn readWindow(s: *Spool, gpa: Allocator, start: u64, max_rows: usize, preview: ?usize, page_budget: usize) ReadError!db.Result {
    var limit = max_rows;
    while (true) {
        var result = try s.copyWindow(gpa, start, limit, preview, page_budget);
        if (result.rows.len <= 1 or result.capacity() <= page_budget) return result;
        // Arena growth can overshoot the estimate. Release the window before retrying.
        limit = result.rows.len / 2;
        result.deinit();
    }
}

fn copyWindow(s: *Spool, gpa: Allocator, start: u64, max_rows: usize, preview: ?usize, page_budget: usize) ReadError!db.Result {
    var builder = db.ResultBuilder.init(gpa);
    errdefer builder.deinit();
    {
        s.lock();
        defer s.unlock();
        const a = builder.allocator();
        const names = try a.alloc([]const u8, s.columns.len);
        for (s.columns, names) |name, *dst| dst.* = try a.dupe(u8, name);
        builder.result.columns = names;
    }
    const ncols = builder.result.columns.len;
    var reader = Reader.init(gpa);
    defer reader.deinit();
    var next = start;
    var remaining = max_rows;
    var used: usize = 0;
    pages: while (remaining > 0) {
        const rows = try s.read(&reader, next, remaining, preview);
        if (rows.len == 0) break;
        for (rows) |row| {
            var bytes: usize = 0;
            for (row) |cell| bytes += if (cell) |v| v.len else 0;
            // Always admit the first row so navigation advances even for a huge cell.
            const size = bytes +| ncols *| @sizeOf(?[]const u8) +| @sizeOf([]const ?[]const u8);
            if (used > 0 and size > page_budget -| used) break :pages;
            used +|= size;
            var buffer = (try builder.allocRow(ncols, bytes, .{ .max_bytes = std.math.maxInt(usize) })) orelse return error.OutOfMemory;
            for (row, 0..) |cell, i| buffer.put(i, cell);
            builder.commitRow(buffer) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // Only raised when the builder streams, which this one never does.
                error.StreamStopped => unreachable,
            };
            if (page_budget != std.math.maxInt(usize)) {
                const index_bytes = builder.rows.capacity *| @sizeOf([]const ?[]const u8);
                if (builder.result.arena.queryCapacity() +| index_bytes > page_budget) break :pages;
            }
        }
        next += rows.len;
        remaining -= rows.len;
    }
    builder.result.truncated = s.truncated();
    return builder.finish();
}

/// Delivers every stored row to `stream` in batches: first the columns, then
/// the rows page by page. Rows appended while exporting are included.
pub fn forEachBatch(s: *Spool, gpa: Allocator, stream: db.StreamOptions) (ReadError || db.StreamError)!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const columns = blk: {
        s.lock();
        defer s.unlock();
        const a = arena.allocator();
        const names = try a.alloc([]const u8, s.columns.len);
        for (s.columns, names) |name, *dst| dst.* = try a.dupe(u8, name);
        break :blk names;
    };
    var reader = Reader.init(gpa);
    defer reader.deinit();
    try stream.on_batch(stream.ctx, columns, &.{});
    var next: u64 = 0;
    while (true) {
        const rows = try s.read(&reader, next, std.math.maxInt(usize), null);
        if (rows.len == 0) break;
        try stream.on_batch(stream.ctx, columns, rows);
        next += rows.len;
    }
}

const testing = std.testing;

fn testRow(a: Allocator, i: usize, ncols: usize) ![]const ?[]const u8 {
    const row = try a.alloc(?[]const u8, ncols);
    for (row, 0..) |*cell, c| {
        cell.* = switch ((i + c) % 5) {
            0 => null,
            1 => "",
            2 => try std.fmt.allocPrint(a, "row {d} col {d}", .{ i, c }),
            3 => "日本語\n\"quoted\"",
            else => try a.dupe(u8, &[_]u8{ 0, 0xff, 'x' }),
        };
    }
    return row;
}

fn expectRowsMatch(s: *Spool, a: Allocator, start: usize, n: usize, ncols: usize) !void {
    var reader = Reader.init(testing.allocator);
    defer reader.deinit();
    var next = start;
    while (next < start + n) {
        const rows = try s.read(&reader, next, start + n - next, null);
        try testing.expect(rows.len > 0);
        for (rows, 0..) |row, k| {
            const expected = try testRow(a, next + k, ncols);
            try testing.expectEqual(ncols, row.len);
            for (row, expected) |got, want| {
                try testing.expectEqual(want == null, got == null);
                if (want) |w| try testing.expectEqualSlices(u8, w, got.?);
            }
        }
        next += rows.len;
    }
}

test "rows keep NULL, empty, binary and multi-byte values across pages" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const s = try Spool.create(testing.allocator, testing.io, .{ .page_rows = 7, .page_bytes = 1024 });
    defer s.release();
    try s.setColumns(&.{ "a", "b", "c" });
    for (0..100) |i| try s.append(&.{try testRow(arena.allocator(), i, 3)});
    try testing.expectEqual(@as(u64, 100), s.count());
    try expectRowsMatch(s, arena.allocator(), 0, 100, 3);
    try expectRowsMatch(s, arena.allocator(), 13, 40, 3);
    var reader = Reader.init(testing.allocator);
    defer reader.deinit();
    try testing.expectEqual(@as(usize, 0), (try s.read(&reader, 100, 10, null)).len);
    try testing.expectEqual(@as(usize, 0), (try s.read(&reader, 5, 0, null)).len);
}

test "pages spill to an unlinked file and stay readable in any order" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const s = try Spool.create(testing.allocator, testing.io, .{
        .spill_dir = tmp.dir,
        .memory_bytes = 2048,
        .page_rows = 16,
        .page_bytes = 512,
    });
    defer s.release();
    try s.setColumns(&.{ "a", "b" });
    for (0..2000) |i| try s.append(&.{try testRow(arena.allocator(), i, 2)});
    try testing.expect(s.file != null);
    try testing.expect(s.file_len > 0);
    try testing.expect(s.residentBytes() <= 2048 + s.opts.page_bytes + 256);
    var spilled: usize = 0;
    for (s.pages.items) |page| spilled += @intFromBool(page.data == null);
    try testing.expect(spilled > 50);
    try expectRowsMatch(s, arena.allocator(), 0, 2000, 2);
    try expectRowsMatch(s, arena.allocator(), 1500, 100, 2);
    try expectRowsMatch(s, arena.allocator(), 3, 20, 2);
    try expectRowsMatch(s, arena.allocator(), 1990, 10, 2);
    // The spill file is gone from the directory (unlinked on creation).
    var dir = try tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer dir.close(testing.io);
    var it = dir.iterate();
    try testing.expect((try it.next(testing.io)) == null);
}

test "without a spill directory the spool stops at its memory budget and says so" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const s = try Spool.create(testing.allocator, testing.io, .{ .memory_bytes = 4096, .page_rows = 8 });
    defer s.release();
    try s.setColumns(&.{"a"});
    for (0..1000) |i| try s.append(&.{try testRow(arena.allocator(), i, 1)});
    try testing.expect(s.truncated());
    try testing.expect(s.count() > 10 and s.count() < 1000);
    try testing.expect(s.residentBytes() <= 4096);
    try expectRowsMatch(s, arena.allocator(), 0, @intCast(s.count()), 1);
}

test "max_bytes drops later rows but keeps the prefix intact" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const s = try Spool.create(testing.allocator, testing.io, .{ .spill_dir = tmp.dir, .memory_bytes = 1024, .max_bytes = 10_000, .page_rows = 8 });
    defer s.release();
    try s.setColumns(&.{ "a", "b" });
    for (0..5000) |i| try s.append(&.{try testRow(arena.allocator(), i, 2)});
    try testing.expect(s.truncated());
    try testing.expect(s.encoded_bytes <= 10_000);
    try testing.expect(s.count() > 50);
    try expectRowsMatch(s, arena.allocator(), 0, @intCast(s.count()), 2);
}

test "a new column batch starts a fresh result set" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try Spool.create(testing.allocator, testing.io, .{ .spill_dir = tmp.dir, .memory_bytes = 256, .page_rows = 2 });
    defer s.release();
    try s.receive(&.{"x"}, &.{});
    for (0..50) |_| try s.receive(&.{"x"}, &.{&.{"old"}});
    try testing.expectEqual(@as(u64, 50), s.count());
    try s.receive(&.{ "p", "q" }, &.{});
    try testing.expectEqual(@as(u64, 0), s.count());
    try s.receive(&.{ "p", "q" }, &.{ &.{ "1", null }, &.{ "2", "z" } });
    var result = try s.readResult(testing.allocator, 0, 10, null);
    defer result.deinit();
    try testing.expectEqual(@as(usize, 2), result.columns.len);
    try testing.expectEqualStrings("q", result.columns[1]);
    try testing.expectEqual(@as(usize, 2), result.rows.len);
    try testing.expect(result.rows[0][1] == null);
    try testing.expectEqualStrings("z", result.rows[1][1].?);
}

test "readResult copies a window and shortens previews" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try Spool.create(testing.allocator, testing.io, .{ .spill_dir = tmp.dir, .memory_bytes = 512, .page_rows = 4 });
    defer s.release();
    try s.setColumns(&.{ "id", "note" });
    const long_value: [200]u8 = @splat('x');
    const long: []const u8 = &long_value;
    for (0..30) |i| {
        var buf: [8]u8 = undefined;
        const id = std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable;
        try s.append(&.{&.{ id, long }});
    }
    var window = try s.readResult(testing.allocator, 10, 12, null);
    defer window.deinit();
    try testing.expectEqual(@as(usize, 12), window.rows.len);
    try testing.expectEqualStrings("10", window.rows[0][0].?);
    try testing.expectEqualStrings("21", window.rows[11][0].?);
    try testing.expectEqual(@as(usize, 200), window.rows[0][1].?.len);
    var short = try s.readResult(testing.allocator, 0, 5, 20);
    defer short.deinit();
    try testing.expectEqual(@as(usize, 5), short.rows.len);
    try testing.expect(short.rows[0][1].?.len < 40);
    try testing.expect(std.mem.endsWith(u8, short.rows[0][1].?, "…"));
    var past = try s.readResult(testing.allocator, 30, 5, null);
    defer past.deinit();
    try testing.expectEqual(@as(usize, 0), past.rows.len);
    try testing.expectEqual(@as(usize, 2), past.columns.len);
}

test "appending reuses buffers and a spilled spool holds memory flat" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var counted = testing.FailingAllocator.init(testing.allocator, .{});
    const s = try Spool.create(counted.allocator(), testing.io, .{ .spill_dir = tmp.dir, .memory_bytes = 64 * 1024 });
    defer s.release();
    try s.setColumns(&.{ "id", "name", "note" });
    const batch = [_][]const ?[]const u8{
        &.{ "1", "Ada Lovelace", null },
        &.{ "2", "Grace Hopper", "navy" },
        &.{ "3", "", "x" },
    };
    // Warm up past the memory budget so every buffer reached its working size.
    for (0..20_000) |_| try s.append(&batch);
    try testing.expect(s.file != null);
    const allocations = counted.allocations;
    const resident = s.residentBytes();
    for (0..100_000) |_| try s.append(&batch);
    // Only the page table grows (a handful of doublings); rows and pages allocate nothing.
    try testing.expect(counted.allocations - allocations <= 4);
    try testing.expect(s.residentBytes() <= resident + 1024);
    try testing.expectEqual(@as(u64, 360_000), s.count());
    var reader = Reader.init(testing.allocator);
    defer reader.deinit();
    const rows = try s.read(&reader, 359_998, 10, null);
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqualStrings("Grace Hopper", rows[0][1].?);
}

test "forEachBatch streams columns then every row in order" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try Spool.create(testing.allocator, testing.io, .{ .spill_dir = tmp.dir, .memory_bytes = 512, .page_rows = 5 });
    defer s.release();
    try s.setColumns(&.{"n"});
    for (0..23) |i| {
        var buf: [8]u8 = undefined;
        try s.append(&.{&.{std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable}});
    }
    const Collector = struct {
        batches: usize = 0,
        rows: usize = 0,
        saw_columns: bool = false,
        next: usize = 0,
        fn onBatch(ctx: ?*anyopaque, columns: []const []const u8, rows: []const []const ?[]const u8) db.StreamError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (rows.len == 0) {
                self.saw_columns = columns.len == 1 and std.mem.eql(u8, columns[0], "n");
                return;
            }
            self.batches += 1;
            for (rows) |row| {
                var buf: [8]u8 = undefined;
                const want = std.fmt.bufPrint(&buf, "{d}", .{self.next}) catch unreachable;
                if (!std.mem.eql(u8, want, row[0].?)) return error.StreamStopped;
                self.next += 1;
            }
            self.rows += rows.len;
        }
    };
    var collector: Collector = .{};
    try s.forEachBatch(testing.allocator, .{ .ctx = &collector, .on_batch = Collector.onBatch });
    try testing.expect(collector.saw_columns);
    try testing.expectEqual(@as(usize, 23), collector.rows);
    try testing.expectEqual(@as(usize, 5), collector.batches);
    try testing.expectError(error.StreamStopped, s.forEachBatch(testing.allocator, .{ .ctx = &collector, .on_batch = Collector.onBatch }));
}

test "a reader sees a consistent prefix while another thread appends" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try Spool.create(testing.allocator, testing.io, .{ .spill_dir = tmp.dir, .memory_bytes = 4096, .page_rows = 16 });
    defer s.release();
    try s.setColumns(&.{ "n", "text" });
    const total = 20_000;
    const Producer = struct {
        fn run(spool: *Spool) void {
            var buf: [16]u8 = undefined;
            for (0..total) |i| {
                const n = std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable;
                spool.append(&.{&.{ n, "payload payload payload" }}) catch return;
            }
        }
    };
    var future = try testing.io.concurrent(Producer.run, .{s});
    var reader = Reader.init(testing.allocator);
    defer reader.deinit();
    var seen: u64 = 0;
    var spins: usize = 0;
    while (seen < total) {
        const published = s.count();
        try testing.expect(published >= seen);
        if (published > seen) {
            const rows = try s.read(&reader, seen, 64, null);
            try testing.expect(rows.len > 0);
            var buf: [16]u8 = undefined;
            for (rows, 0..) |row, k| {
                const want = std.fmt.bufPrint(&buf, "{d}", .{seen + k}) catch unreachable;
                try testing.expectEqualStrings(want, row[0].?);
            }
            seen += rows.len;
        } else {
            spins += 1;
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
    }
    future.await(testing.io);
    try testing.expectEqual(@as(u64, total), s.count());
}

test "a single huge row does not pin an oversized tail buffer or tail hint" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try Spool.create(testing.allocator, testing.io, .{
        .spill_dir = tmp.dir,
        .memory_bytes = 64 * 1024,
        .page_bytes = 64 * 1024,
    });
    defer s.release();
    try s.setColumns(&.{"blob"});
    const huge = try testing.allocator.alloc(u8, 1024 * 1024);
    defer testing.allocator.free(huge);
    @memset(huge, 'z');
    try s.append(&.{&.{huge}});
    try testing.expect(s.tail_hint <= 128 * 1024);
    // Spill the huge row too by appending another one past memory_bytes.
    try s.append(&.{&.{huge}});
    try testing.expect(s.file != null);
    try testing.expect(s.tail.capacity <= 256 * 1024);
    try s.append(&.{&.{"small"}});
    try testing.expect(s.tail.capacity <= 128 * 1024);
    var reader = Reader.init(testing.allocator);
    defer reader.deinit();
    const got = try s.read(&reader, 2, 1, null);
    try testing.expectEqualStrings("small", got[0][0].?);
}

test "without a spill directory a single row larger than memory_bytes is rejected" {
    const s = try Spool.create(testing.allocator, testing.io, .{ .memory_bytes = 1024 });
    defer s.release();
    try s.setColumns(&.{"big"});
    const oversized: [2048]u8 = @splat('x');
    try s.append(&.{&.{&oversized}});
    try testing.expect(s.truncated());
    try testing.expectEqual(@as(u64, 0), s.count());
    try testing.expectEqual(@as(usize, 0), s.residentBytes());
}

test "setColumns resets spill state and clears isSpilled" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try Spool.create(testing.allocator, testing.io, .{ .spill_dir = tmp.dir, .memory_bytes = 256, .page_rows = 2, .page_bytes = 256 });
    defer s.release();
    try s.setColumns(&.{"a"});
    const chunk: [200]u8 = @splat('a');
    try s.append(&.{ &.{&chunk}, &.{&chunk}, &.{&chunk} });
    try testing.expect(s.isSpilled());
    {
        s.lock();
        defer s.unlock();
        try testing.expectEqual(@as(usize, 202), s.residentBytes());
    }
    s.spill_failed = true;
    try s.setColumns(&.{"b"});
    try testing.expect(!s.isSpilled());
    try testing.expect(!s.spill_failed);
    try testing.expectEqual(@as(u64, 0), s.count());
    try testing.expectEqual(@as(usize, 0), s.residentBytes());
}

test "release frees the spool only after the last reference" {
    const s = try Spool.create(testing.allocator, testing.io, .{});
    const other = s.retain();
    try s.setColumns(&.{"a"});
    s.release();
    try other.append(&.{&.{"still alive"}});
    try testing.expectEqual(@as(u64, 1), other.count());
    other.release();
}

test "page budget admits an oversized row alone and resumes at its successor" {
    const a = testing.allocator;
    const spool = try Spool.create(a, testing.io, .{});
    defer spool.release();
    try spool.setColumns(&.{"v"});
    try spool.append(&.{ &.{"a"}, &.{"large value"}, &.{"b"} });
    for ([_][]const u8{ "a", "large value", "b" }, 0..) |value, index| {
        var page = try spool.readWindow(a, index, 1000, null, 1);
        defer page.deinit();
        try testing.expectEqual(@as(usize, 1), page.rows.len);
        try testing.expectEqualStrings(value, page.rows[0][0].?);
        try testing.expect(!page.truncated);
    }
}

test "default spool spills after one MiB and retains four MiB without disk" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const value = try a.alloc(u8, 64 * 1024);
    defer a.free(value);
    @memset(value, 'x');
    for ([_]?Io.Dir{ tmp.dir, null }) |dir| {
        const s = try Spool.create(a, testing.io, .{ .spill_dir = dir });
        defer s.release();
        try s.setColumns(&.{"v"});
        for (0..60) |_| try s.append(&.{&.{value}});
        try testing.expectEqual(dir != null, s.isSpilled());
        try testing.expect(!s.truncated());
        try testing.expectEqual(@as(u64, 60), s.count());
        if (dir != null) try testing.expect(s.residentBytes() <= 1024 * 1024);
        var last = try s.readResult(a, 59, 1, null);
        defer last.deinit();
        try testing.expectEqualStrings(value, last.rows[0][0].?);
    }
}

test "grid page includes arena slack and row index in its budget" {
    const a = testing.allocator;
    const s = try Spool.create(a, testing.io, .{});
    defer s.release();
    try s.setColumns(&.{"v"});
    const value = try a.alloc(u8, 32761);
    defer a.free(value);
    for (0..127) |i| {
        @memset(value, @intCast(i));
        try s.append(&.{&.{value}});
    }
    const limit = 4 * 1024 * 1024;
    var start: usize = 0;
    while (start < 127) {
        var page = try s.readWindow(a, start, 1000, null, limit);
        defer page.deinit();
        try testing.expect(page.capacity() <= limit);
        try testing.expect(page.rows.len > 0);
        for (page.rows) |row| {
            try testing.expectEqual(start, row[0].?[0]);
            start += 1;
        }
    }
    try testing.expectEqual(@as(usize, 127), start);
}
