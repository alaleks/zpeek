//! A small TOML parser covering what config files need: tables, dotted and
//! quoted keys, basic/literal strings (including multi-line), integers,
//! floats, booleans, arrays and inline tables. Dates are not supported.
//!
//! All memory is owned by the arena passed to `parse`.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Table = std.array_hash_map.String(Value);

pub const Value = union(enum) {
    string: []const u8,
    integer: i64,
    float: f64,
    boolean: bool,
    array: []const Value,
    table: *Table,
};

pub const Diagnostic = struct {
    line: usize = 0,
    message: []const u8 = "",
};

pub const Error = error{SyntaxError} || Allocator.Error;

pub const Document = struct {
    root: *Table,
    current: *Table,
};

pub fn parse(arena: Allocator, src: []const u8, diag: ?*Diagnostic) Error!*Table {
    return (try parseDocument(arena, src, diag)).root;
}

pub fn parseDocument(arena: Allocator, src: []const u8, diag: ?*Diagnostic) Error!Document {
    var p: Parser = .{ .arena = arena, .src = src, .diag = diag };
    return p.document();
}

const TableState = enum { implicit, explicit, inline_table };

const Parser = struct {
    arena: Allocator,
    src: []const u8,
    pos: usize = 0,
    line: usize = 1,
    diag: ?*Diagnostic,
    nesting: usize = 0,
    table_state: std.AutoHashMapUnmanaged(*Table, TableState) = .empty,

    fn fail(p: *Parser, message: []const u8) Error {
        if (p.diag) |d| d.* = .{ .line = p.line, .message = message };
        return error.SyntaxError;
    }

    fn peek(p: *Parser) ?u8 {
        return if (p.pos < p.src.len) p.src[p.pos] else null;
    }

    fn advance(p: *Parser) void {
        if (p.src[p.pos] == '\n') p.line += 1;
        p.pos += 1;
    }

    fn startsWith(p: *Parser, s: []const u8) bool {
        return std.mem.startsWith(u8, p.src[p.pos..], s);
    }

    fn skipSpaces(p: *Parser) void {
        while (p.peek()) |c| switch (c) {
            ' ', '\t' => p.advance(),
            else => return,
        };
    }

    /// Skips whitespace, newlines and comments.
    fn skipBlank(p: *Parser) void {
        while (p.peek()) |c| switch (c) {
            ' ', '\t', '\r', '\n' => p.advance(),
            '#' => p.skipComment(),
            else => return,
        };
    }

    fn skipComment(p: *Parser) void {
        while (p.peek()) |c| {
            if (c == '\n') return;
            p.advance();
        }
    }

    /// After a value or header only spaces and a comment may follow.
    fn endOfLine(p: *Parser) Error!void {
        p.skipSpaces();
        if (p.peek()) |c| switch (c) {
            '#' => p.skipComment(),
            '\r', '\n' => {},
            else => return p.fail("unexpected characters after value"),
        };
    }

    fn document(p: *Parser) Error!Document {
        const root = try p.newTable(.implicit);
        var current = root;
        while (true) {
            p.skipBlank();
            const c = p.peek() orelse break;
            if (c == '[') {
                p.nesting = 0;
                if (p.startsWith("[[")) return p.fail("arrays of tables are not supported");
                p.advance();
                p.skipSpaces();
                var path: std.ArrayList([]const u8) = .empty;
                try p.keyPath(&path);
                p.skipSpaces();
                if (p.peek() != ']') return p.fail("expected ']'");
                p.advance();
                try p.endOfLine();
                const parent = try p.descend(root, path.items[0 .. path.items.len - 1]);
                const key = path.items[path.items.len - 1];
                const gop = try parent.getOrPut(p.arena, key);
                if (gop.found_existing) {
                    switch (gop.value_ptr.*) {
                        .table => |sub| switch (p.tableState(sub)) {
                            .implicit => {
                                try p.table_state.put(p.arena, sub, .explicit);
                                current = sub;
                            },
                            .explicit => return p.fail("table already defined"),
                            .inline_table => return p.fail("inline table cannot be extended"),
                        },
                        else => return p.fail("key already defined as a non-table"),
                    }
                } else {
                    const sub = try p.newTable(.explicit);
                    gop.value_ptr.* = .{ .table = sub };
                    current = sub;
                }
                p.nesting = path.items.len;
            } else {
                try p.keyValue(current);
                try p.endOfLine();
            }
        }
        return .{ .root = root, .current = current };
    }

    fn newTable(p: *Parser, state: TableState) Allocator.Error!*Table {
        const t = try p.arena.create(Table);
        t.* = .empty;
        try p.table_state.put(p.arena, t, state);
        return t;
    }

    fn tableState(p: *Parser, t: *Table) TableState {
        return p.table_state.get(t) orelse .implicit;
    }

    /// Walks/creates nested tables for a dotted path.
    fn descend(p: *Parser, root: *Table, path: []const []const u8) Error!*Table {
        var t = root;
        for (path) |key| {
            const gop = try t.getOrPut(p.arena, key);
            if (gop.found_existing) {
                switch (gop.value_ptr.*) {
                    .table => |sub| {
                        if (p.tableState(sub) == .inline_table) return p.fail("inline table cannot be extended");
                        t = sub;
                    },
                    else => return p.fail("key already defined as a non-table"),
                }
            } else {
                const sub = try p.newTable(.implicit);
                gop.value_ptr.* = .{ .table = sub };
                t = sub;
            }
        }
        return t;
    }

    fn keyValue(p: *Parser, table: *Table) Error!void {
        var path: std.ArrayList([]const u8) = .empty;
        try p.keyPath(&path);
        p.skipSpaces();
        if (p.peek() != '=') return p.fail("expected '='");
        p.advance();
        p.skipSpaces();
        p.nesting += path.items.len;
        defer p.nesting -= path.items.len;
        const value = try p.parseValue();
        const parent = try p.descend(table, path.items[0 .. path.items.len - 1]);
        const gop = try parent.getOrPut(p.arena, path.items[path.items.len - 1]);
        if (gop.found_existing) return p.fail("duplicate key");
        gop.value_ptr.* = value;
    }

    fn keyPath(p: *Parser, path: *std.ArrayList([]const u8)) Error!void {
        while (true) {
            p.skipSpaces();
            try path.append(p.arena, try p.parseKey());
            if (p.nesting + path.items.len >= 64) return p.fail("maximum nesting depth exceeded");
            p.skipSpaces();
            if (p.peek() == '.') {
                p.advance();
                continue;
            }
            return;
        }
    }

    fn parseKey(p: *Parser) Error![]const u8 {
        const c = p.peek() orelse return p.fail("expected key");
        if (c == '"') return p.basicString();
        if (c == '\'') return p.literalString();
        const start = p.pos;
        while (p.peek()) |ch| {
            if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-') p.advance() else break;
        }
        if (p.pos == start) return p.fail("expected key");
        return p.src[start..p.pos];
    }

    fn parseValue(p: *Parser) Error!Value {
        if (p.nesting >= 64) return p.fail("maximum nesting depth exceeded");
        p.nesting += 1;
        defer p.nesting -= 1;
        const c = p.peek() orelse return p.fail("expected value");
        switch (c) {
            '"' => {
                if (p.startsWith("\"\"\"")) return .{ .string = try p.multilineBasic() };
                return .{ .string = try p.basicString() };
            },
            '\'' => {
                if (p.startsWith("'''")) return .{ .string = try p.multilineLiteral() };
                return .{ .string = try p.literalString() };
            },
            '[' => return p.array(),
            '{' => return p.inlineTable(),
            't' => if (p.startsWith("true")) {
                p.pos += 4;
                return .{ .boolean = true };
            },
            'f' => if (p.startsWith("false")) {
                p.pos += 5;
                return .{ .boolean = false };
            },
            else => {},
        }
        return p.number();
    }

    fn validNumberSeparators(raw: []const u8) bool {
        var base: u8 = 10;
        var i: usize = 0;
        if (raw.len > 0 and (raw[0] == '+' or raw[0] == '-')) i = 1;
        if (i + 1 < raw.len and raw[i] == '0') {
            base = switch (raw[i + 1]) {
                'x', 'X' => 16,
                'o', 'O' => 8,
                'b', 'B' => 2,
                else => 10,
            };
        }
        for (raw, 0..) |ch, idx| {
            if (ch != '_') continue;
            if (idx == 0 or idx + 1 >= raw.len) return false;
            if (!numberDigitValid(raw[idx - 1], base) or !numberDigitValid(raw[idx + 1], base)) return false;
        }
        return true;
    }

    fn numberDigitValid(ch: u8, base: u8) bool {
        return switch (base) {
            2 => ch == '0' or ch == '1',
            8 => ch >= '0' and ch <= '7',
            10 => std.ascii.isDigit(ch),
            16 => std.ascii.isHex(ch),
            else => false,
        };
    }

    fn number(p: *Parser) Error!Value {
        const start = p.pos;
        while (p.peek()) |ch| {
            if (std.ascii.isAlphanumeric(ch) or ch == '+' or ch == '-' or ch == '.' or ch == '_') p.advance() else break;
        }
        const raw = p.src[start..p.pos];
        if (raw.len == 0) return p.fail("expected value");
        if (!validNumberSeparators(raw)) return p.fail("invalid numeric separator");
        var buf: [64]u8 = undefined;
        var n: usize = 0;
        for (raw) |ch| {
            if (ch == '_') continue;
            if (n == buf.len) return p.fail("number too long");
            buf[n] = ch;
            n += 1;
        }
        const text = buf[0..n];
        if (std.fmt.parseInt(i64, text, 0)) |i| return .{ .integer = i } else |_| {}
        if (std.fmt.parseFloat(f64, text)) |f| return .{ .float = f } else |_| {}
        return p.fail("invalid value");
    }

    fn array(p: *Parser) Error!Value {
        p.advance(); // [
        var items: std.ArrayList(Value) = .empty;
        while (true) {
            p.skipBlank();
            if (p.peek() == ']') {
                p.advance();
                break;
            }
            try items.append(p.arena, try p.parseValue());
            p.skipBlank();
            const c = p.peek() orelse return p.fail("unterminated array");
            if (c == ',') {
                p.advance();
            } else if (c != ']') {
                return p.fail("expected ',' or ']'");
            }
        }
        return .{ .array = items.items };
    }

    fn inlineTable(p: *Parser) Error!Value {
        p.advance(); // {
        const t = try p.newTable(.inline_table);
        p.skipSpaces();
        if (p.peek() == '}') {
            p.advance();
            return .{ .table = t };
        }
        while (true) {
            p.skipSpaces();
            try p.keyValue(t);
            p.skipSpaces();
            const c = p.peek() orelse return p.fail("unterminated inline table");
            p.advance();
            switch (c) {
                ',' => continue,
                '}' => return .{ .table = t },
                else => return p.fail("expected ',' or '}'"),
            }
        }
    }

    fn literalString(p: *Parser) Error![]const u8 {
        p.advance(); // '
        const start = p.pos;
        while (p.peek()) |c| {
            if (c == '\'') {
                const s = p.src[start..p.pos];
                p.advance();
                return s;
            }
            if (c == '\n') break;
            p.advance();
        }
        return p.fail("unterminated string");
    }

    fn multilineLiteral(p: *Parser) Error![]const u8 {
        p.pos += 3;
        if (p.startsWith("\n")) {
            p.advance();
        } else if (p.startsWith("\r\n")) {
            p.advance();
            p.advance();
        }
        const start = p.pos;
        while (p.pos < p.src.len) {
            if (p.startsWith("'''")) {
                const s = p.src[start..p.pos];
                p.pos += 3;
                return s;
            }
            p.advance();
        }
        return p.fail("unterminated string");
    }

    fn basicString(p: *Parser) Error![]const u8 {
        p.advance(); // "
        var out: std.ArrayList(u8) = .empty;
        while (p.peek()) |c| {
            switch (c) {
                '"' => {
                    p.advance();
                    return out.items;
                },
                '\\' => try p.escape(&out),
                '\n' => break,
                else => {
                    try out.append(p.arena, c);
                    p.advance();
                },
            }
        }
        return p.fail("unterminated string");
    }

    fn multilineBasic(p: *Parser) Error![]const u8 {
        p.pos += 3;
        if (p.startsWith("\n")) {
            p.advance();
        } else if (p.startsWith("\r\n")) {
            p.advance();
            p.advance();
        }
        var out: std.ArrayList(u8) = .empty;
        while (p.peek()) |c| {
            if (p.startsWith("\"\"\"")) {
                p.pos += 3;
                return out.items;
            }
            if (c == '\\') {
                // line-ending backslash trims following whitespace
                const next = if (p.pos + 1 < p.src.len) p.src[p.pos + 1] else 0;
                if (next == '\n' or next == '\r' or next == ' ' or next == '\t') {
                    p.advance();
                    while (p.peek()) |w| {
                        if (w != ' ' and w != '\t') break;
                        p.advance();
                    }
                    if (p.startsWith("\r\n")) {
                        p.advance();
                        p.advance();
                    } else if (p.startsWith("\n")) {
                        p.advance();
                    } else return p.fail("line continuation requires a newline");
                    while (p.peek()) |w| switch (w) {
                        ' ', '\t', '\r', '\n' => p.advance(),
                        else => break,
                    };
                    continue;
                }
                try p.escape(&out);
                continue;
            }
            try out.append(p.arena, c);
            p.advance();
        }
        return p.fail("unterminated string");
    }

    fn escape(p: *Parser, out: *std.ArrayList(u8)) Error!void {
        p.advance(); // backslash
        const c = p.peek() orelse return p.fail("unterminated escape");
        p.advance();
        const byte: u8 = switch (c) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            'b' => 8,
            'f' => 12,
            '"' => '"',
            '\\' => '\\',
            'u', 'U' => {
                const len: usize = if (c == 'u') 4 else 8;
                if (p.pos + len > p.src.len) return p.fail("invalid unicode escape");
                const hex = p.src[p.pos .. p.pos + len];
                for (hex) |ch| if (!std.ascii.isHex(ch)) return p.fail("invalid unicode escape");
                const cp = std.fmt.parseInt(u21, hex, 16) catch
                    return p.fail("invalid unicode escape");
                p.pos += len;
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &buf) catch return p.fail("invalid unicode escape");
                try out.appendSlice(p.arena, buf[0..n]);
                return;
            },
            else => return p.fail("invalid escape"),
        };
        try out.append(p.arena, byte);
    }
};

const testing = std.testing;

test "excessive nesting returns a diagnostic instead of exhausting the stack" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var nested: std.ArrayList(u8) = .empty;
    try nested.appendSlice(a, "value = ");
    try nested.appendNTimes(a, '[', 256);
    try nested.appendSlice(a, "0");
    try nested.appendNTimes(a, ']', 256);
    var diag: Diagnostic = .{};
    try std.testing.expectError(error.SyntaxError, parse(a, nested.items, &diag));
    try std.testing.expectEqualStrings("maximum nesting depth exceeded", diag.message);
    nested.clearRetainingCapacity();
    try nested.appendSlice(a, "[root");
    for (0..256) |_| try nested.appendSlice(a, ".child");
    try nested.appendSlice(a, "]");
    try std.testing.expectError(error.SyntaxError, parse(a, nested.items, &diag));
}

test "parse config-like document" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const src =
        \\# comment
        \\default = "local"   # trailing
        \\
        \\[connections.local]
        \\url = "postgres://u:p@localhost/app"
        \\
        \\[connections."my shop"]
        \\driver = 'mysql'
        \\port = 3_306
        \\tags = ["a", "b",]
        \\opts = { ssl = true, timeout = 1.5 }
        \\notes = """
        \\multi \
        \\   line"""
    ;
    const root = try parse(arena.allocator(), src, null);
    try testing.expectEqualStrings("local", root.get("default").?.string);
    const conns = root.get("connections").?.table;
    try testing.expectEqual(@as(usize, 2), conns.count());
    try testing.expectEqualStrings("local", conns.keys()[0]);
    const shop = conns.get("my shop").?.table;
    try testing.expectEqualStrings("mysql", shop.get("driver").?.string);
    try testing.expectEqual(@as(i64, 3306), shop.get("port").?.integer);
    try testing.expectEqual(@as(usize, 2), shop.get("tags").?.array.len);
    try testing.expect(shop.get("opts").?.table.get("ssl").?.boolean);
    try testing.expectEqualStrings("multi line", shop.get("notes").?.string);
}

test "syntax error reports line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    try testing.expectError(error.SyntaxError, parse(arena.allocator(), "a = 1\nb = \"x\n", &diag));
    try testing.expectEqual(@as(usize, 2), diag.line);
}

test "multiline continuation requires LF or CRLF after optional spaces" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ " ", "\t", "\r", " \r" }) |gap| {
        const src = try std.mem.concat(a, u8, &.{ "value = \"\"\"a\\", gap, "b\"\"\"" });
        try testing.expectError(error.SyntaxError, parse(a, src, null));
    }
    for ([_][]const u8{ "\n", " \t\n  ", "\r\n", " \t\r\n  \n  " }) |gap| {
        const src = try std.mem.concat(a, u8, &.{ "value = \"\"\"a\\", gap, "b\"\"\"" });
        const root = try parse(a, src, null);
        try testing.expectEqualStrings("ab", root.get("value").?.string);
    }
}

test "CRLF multiline strings preserve error line numbers and reject signed unicode escapes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostic = .{};
    try testing.expectError(error.SyntaxError, parse(a, "a = \"\"\"\r\nline2\\\r\nline3\"\"\"\r\nbad =", &diag));
    try testing.expectEqual(@as(usize, 4), diag.line);
    try testing.expectError(error.SyntaxError, parse(a, "a = '''\r\nline2'''\r\nbad =", &diag));
    try testing.expectEqual(@as(usize, 3), diag.line);
    try testing.expectError(error.SyntaxError, parse(a, "a = \"\\u+041\"", &diag));
    try testing.expectError(error.SyntaxError, parse(a, "a = \"\\U+0000041\"", &diag));
}

test "numeric underscores must separate valid digits" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "value = 3_306",
        "value = 0xdead_beef",
        "value = 0o7_5",
        "value = 0b1010_0101",
        "value = 1_000.5_5",
    }) |src| {
        _ = try parse(a, src, null);
    }
    var diag: Diagnostic = .{};
    for ([_][]const u8{
        "value = 1__2",
        "value = _1",
        "value = 1_",
        "value = 1_.2",
        "value = 1._2",
        "value = 0x_1",
        "value = 1e_2",
        "value = 0b1_2",
    }) |src| {
        try testing.expectError(error.SyntaxError, parse(a, src, &diag));
        try testing.expectEqualStrings("invalid numeric separator", diag.message);
    }
}

test "table headers reject redefinition and inline table extension" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostic = .{};
    const implicit_parent = try parse(a, "[a.b]\nx = 1\n[a]\ny = 2\n", null);
    const parent = implicit_parent.get("a").?.table;
    try testing.expectEqual(@as(i64, 1), parent.get("b").?.table.get("x").?.integer);
    try testing.expectEqual(@as(i64, 2), parent.get("y").?.integer);
    _ = try parse(a, "[a]\nx = 1\n[a.b]\ny = 2\n", null);
    _ = try parse(a, "a = { b = 1 }\n[b]\nc = 2\n", null);
    try testing.expectError(error.SyntaxError, parse(a, "[a]\nx = 1\n[a]\ny = 2\n", &diag));
    try testing.expectEqualStrings("table already defined", diag.message);
    try testing.expectError(error.SyntaxError, parse(a, "a = { b = 1 }\n[a]\nc = 2\n", &diag));
    try testing.expectEqualStrings("inline table cannot be extended", diag.message);
    try testing.expectError(error.SyntaxError, parse(a, "a = { b = 1 }\na.c = 2\n", &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message, "inline table") != null);
}
