//! The interactive console: a transcript of commands and results above an
//! input box, in the spirit of Claude Code. Queries run on a background task
//! so the UI stays responsive and can cancel them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const vaxis = @import("vaxis");
const Segment = vaxis.Segment;

const config = @import("../config.zig");
const conninfo = @import("../conninfo.zig");
const db = @import("../db/db.zig");
const schema = @import("../db/schema.zig");
const lexer = @import("../sql/lexer.zig");
const render = @import("../render.zig");
const theme = @import("theme.zig");
const Editor = @import("Editor.zig");
const Transcript = @import("Transcript.zig");
const Spool = @import("Spool.zig");
const TableView = @import("TableView.zig");
const Picker = @import("Picker.zig");
const complete = @import("complete.zig");
const queries = @import("../queries.zig");
const exporter = @import("../export.zig");
const plan = @import("../plan.zig");

const App = @This();

pub const Options = struct {
    gpa: Allocator,
    io: Io,
    env: *std.process.Environ.Map,
    config: config.Config,
    initial: ?config.Entry,
};

const Event = union(enum) {
    key_press: vaxis.Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
    paste_start,
    paste_end,
    paste: []const u8,
    focus_in,
    focus_out,
    job_done,
    cancel_done,
    stream_update,
    tick,
};

const Loop = vaxis.Loop(Event);

/// Max rows kept for non-streaming results (such as /explain).
const console_row_limit = 10_000;
const stream_notify_interval_ms = 50;
const history_limit = 1000;
const connect_job_timeout_ms = 30_000;
const notify_threshold_ms = 5_000;

const commands = [_]complete.Command{
    .{ .name = "/help", .help = "show commands and keys", .aliases = &.{"/?"} },
    .{ .name = "/connect", .args = "[name|url]", .help = "connect (no argument: pick from config)", .arg = .connection, .aliases = &.{"/c"} },
    .{ .name = "/disconnect", .help = "close the connection" },
    .{ .name = "/config", .args = "[edit | add <name> <#RRGGBB> <url|path> | remove <name>]", .help = "edit config, save/remove connections; no argument: list and help" },
    .{ .name = "/tables", .help = "pick a table to browse", .aliases = &.{"/t"} },
    .{ .name = "/views", .help = "pick a view to show its SQL", .aliases = &.{"/v"} },
    .{ .name = "/types", .help = "pick a type to show its values", .aliases = &.{"/enums"} },
    .{ .name = "/functions", .help = "pick a function or procedure to show its source", .aliases = &.{ "/fn", "/routines" } },
    .{ .name = "/triggers", .help = "pick a trigger to show its source" },
    .{ .name = "/describe", .args = "<table>", .help = "columns, indexes and constraints", .arg = .table, .aliases = &.{"/d"} },
    .{ .name = "/browse", .args = "<table> [where …]", .help = "open table data (no argument: pick a table)", .arg = .table, .aliases = &.{"/b"} },
    .{ .name = "/def", .args = "<name>", .help = "source of a view, function, trigger or enum", .arg = .definition },
    .{ .name = "/databases", .help = "list databases", .aliases = &.{"/dbs"} },
    .{ .name = "/refresh", .help = "reload schema names for completion" },
    .{ .name = "/history", .args = "[search]", .help = "search SQL history (alt+r) and load into editor" },
    .{ .name = "/export", .args = "<csv|json> [path]", .help = "export the last retained result to a new file" },
    .{ .name = "/explain", .args = "[SQL]", .help = "view a query plan without ANALYZE; default: last SQL" },
    .{ .name = "/save", .args = "[name]", .help = "save SQL (no name: open save dialog)" },
    .{ .name = "/copy", .help = "copy the last SQL query or displayed definition to the clipboard" },
    .{ .name = "/queries", .args = "[name]", .help = "saved queries: pick one to put it in the input", .arg = .query, .aliases = &.{"/sq"} },
    .{ .name = "/unsave", .args = "<name>", .help = "delete a saved query", .arg = .query },
    .{ .name = "/clear", .help = "clear the screen" },
    .{ .name = "/quit", .help = "exit", .aliases = &.{ "/q", "/exit" } },
};

const Mode = enum { console, table, picker, config };

const ConfigEdit = struct {
    previous: Editor,
    original: ?[]const u8,
    message: ?[]const u8 = null,
    discard_armed: bool = false,
    show_help: bool = true,
    help_top: usize = 0,
    help_page_size: usize = 5,
};

const config_help = [_][]const u8{
    "default = \"local\"  (before connection sections)",
    "[connections.local]  (one section per connection)",
    "access = \"full\" | \"read_only\" | \"read_delete\"",
    "  full: all; read_only: read; read_delete: read + DELETE",
    "  default: full; DELETE requires WHERE",
    "url = \"postgres://user@localhost/app\"",
    "path = \"~/app.sqlite\"  (SQLite, instead of url)",
    "driver = \"postgres\"  (when url/path is absent)",
    "  postgres | mysql | mariadb | sqlite | clickhouse",
    "host = \"localhost\"",
    "port = 5432  (number; driver default if omitted)",
    "user = \"user\"",
    "database = \"app\"",
    "password_env = \"DB_PASSWORD\"  (environment variable)",
    "password = \"...\"  (plain text; prefer password_env)",
    "color = \"#2F6B43\"  (#RRGGBB)",
    "sslmode = \"prefer\"",
    "  disable | prefer | require | verify-ca | verify-full",
    "read_only = true | false  (legacy; prefer access)",
    "Do not combine conflicting access and read_only values.",
    "Explicit connection fields override values from the URL.",
};

const JobKind = union(enum) {
    connect: struct { name: []const u8, params: conninfo.Params },
    console,
    explain,
    list: schema.Object,
    describe: []const u8,
    browse_describe,
    definition: []const u8,
    browse_open: TableView.Browse,
    browse_reload,
    browse_count,
    browse_fk,
    /// A confirmed single-row DELETE from the table viewer.
    browse_delete,
    browse_update,
    cache,
};

const Outcome = union(enum) {
    result: struct { result: db.Result, ms: i64 },
    failed: []const u8,
    canceled,
};

const StreamDone = struct {
    stmt_index: usize,
    outcome: Outcome,
    /// All rows streamed for this statement (full on success, partial on error/cancel).
    spool: ?*Spool = null,
    partial_ms: i64 = 0,
};

const LiveStream = struct {
    mutex: Io.Mutex = .init,
    notify_pending: std.atomic.Value(bool) = .init(false),
    /// Active spool for the statement currently receiving rows (retained by LiveStream).
    spool: ?*Spool = null,
    stmt_index: usize = 0,
    generation: u64 = 0,
    stmt_started: ?Io.Timestamp = null,
    /// Completed statements waiting for the UI thread to settle them.
    done: std.ArrayList(StreamDone) = .empty,
    /// Number of completed statements dropped because `done.append` ran out of memory.
    dropped_done: usize = 0,
};

const Job = struct {
    arena: std.heap.ArenaAllocator,
    kind: JobKind,
    sqls: []const []const u8 = &.{},
    max_rows: usize = std.math.maxInt(usize),
    max_result_bytes: usize = 32 * 1024 * 1024,
    /// Stop at the first failing statement.
    stop_on_error: bool = true,
    /// Stream console statements progressively into a Spool.
    stream: bool = false,
    spill_dir: ?Io.Dir = null,
    live: LiveStream = .{},
    outcomes: std.ArrayList(Outcome) = .empty,
    /// Set by connect jobs.
    conn: ?db.Connection = null,
    connect_error: ?[]const u8 = null,
    started: Io.Timestamp,
    future: Io.Future(void) = undefined,
    cancel_requested: std.atomic.Value(bool) = .init(false),
    cancel_future: ?Io.Future(bool) = null,
    query_finished: bool = false,
    timed_out: bool = false,
    cancel_uncertain: bool = false,
    connection_lost: bool = false,
};

gpa: Allocator,
io: Io,
env: *std.process.Environ.Map,
cfg: config.Config,
config_arena: ?std.heap.ArenaAllocator = null,
config_edit: ?ConfigEdit = null,

tty: vaxis.Tty = undefined,
tty_buf: [16384]u8 = undefined,
tty_active: bool = false,
vx: vaxis.Vaxis = undefined,
loop: Loop = undefined,

running: bool = true,
dirty: bool = true,
focused: bool = true,
pending_winsize: ?vaxis.Winsize = null,
title_buf: [128]u8 = undefined,
title_len: usize = 0,
progress_shown: bool = false,
mode: Mode = .console,
editor: Editor,
transcript: Transcript,
table_view: ?*TableView = null,
table_description: ?Transcript = null,
table_description_height: u16 = 0,
picker: ?*Picker = null,

conn: ?db.Connection = null,
conn_name: []const u8 = "",
conn_params: ?conninfo.Params = null,
conn_color: ?config.Color = null,
conn_arena: std.heap.ArenaAllocator,
cache: ?complete.SchemaCache = null,

job: ?*Job = null,
busy: std.atomic.Value(bool) = .init(false),
spinner: usize = 0,
ticker: ?Io.Future(void) = null,

popup: ?Popup = null,
popup_arena: std.heap.ArenaAllocator,
saved_query_names: ?struct { arena: std.heap.ArenaAllocator, names: []const []const u8 = &.{} } = null,
pasting: bool = false,
exit_armed: bool = false,
notice: std.ArrayList(u8) = .empty,
/// The last SQL text sent to the server, for /save and /copy.
last_sql: std.ArrayList(u8) = .empty,
pending_save: std.ArrayList(u8) = .empty,
frame_arena: std.heap.ArenaAllocator,
history_path: ?[]const u8 = null,
export_table: bool = false,
spill_dir: ?Io.Dir = null,
owns_spill_dir: bool = false,
live_generation: u64 = 0,
live_stmt: ?usize = null,
live_shown_rows: usize = 0,
live_total_rows: u64 = 0,
live_elapsed_ms: i64 = -1,
live_ddl: bool = false,

const Popup = struct {
    completion: complete.Completion,
    selected: usize = 0,
    top: usize = 0,
    /// The user moved the selection; Enter then inserts instead of running.
    navigated: bool = false,
};

pub fn run(opts: Options) !void {
    const app = try opts.gpa.create(App);
    defer opts.gpa.destroy(app);
    app.* = .{
        .gpa = opts.gpa,
        .io = opts.io,
        .env = opts.env,
        .cfg = opts.config,
        .editor = .init(opts.gpa),
        .transcript = .init(opts.gpa),
        .conn_arena = .init(opts.gpa),
        .popup_arena = .init(opts.gpa),
        .frame_arena = .init(opts.gpa),
    };
    defer app.deinit();
    app.openSpillDir();
    try app.loadHistory();
    defer app.saveHistory();

    app.tty = try vaxis.Tty.init(app.io, &app.tty_buf);
    defer app.tty.deinit();
    app.tty_active = true;
    defer app.tty_active = false;
    const writer = app.tty.writer();

    app.vx = try vaxis.init(app.io, app.gpa, app.env, .{
        .kitty_keyboard_flags = .{ .report_events = false },
        .system_clipboard_allocator = app.gpa,
    });
    defer app.vx.deinit(app.gpa, app.tty.writer());
    defer app.setProgress(false);

    app.loop = .init(app.io, &app.tty, &app.vx);
    try app.loop.installResizeHandler();
    defer app.loop.uninstallResizeHandler();
    try app.loop.start();
    defer app.stopJob();
    defer app.drainPendingEvents();
    defer app.loop.stop();

    try app.vx.enterAltScreen(writer);
    try app.vx.setBracketedPaste(writer, true);
    app.syncTitle();
    try writer.flush();
    try app.vx.queryTerminal(writer, .fromMilliseconds(250));
    try app.vx.setMouseMode(writer, true);
    // RGB colors as `38;2;r;g;b`: the colon form vaxis uses by default is not
    // understood by several terminals (Zed, Terminal.app, …), which then print
    // the parameters as text and shift the layout.
    app.vx.sgr = .legacy;

    try app.welcome();
    if (opts.initial) |e| {
        try app.startConnect(e.name, e.params);
    } else if (app.cfg.connections.len > 0) {
        try app.openConnectPicker();
    }

    while (app.running) {
        const event = try app.loop.nextEvent();
        try app.handleEvent(event);
        while (app.running) {
            const ev = (try app.loop.tryEvent()) orelse break;
            try app.handleEvent(ev);
        }
        if (!app.running) break;
        if (app.pending_winsize) |ws| {
            app.pending_winsize = null;
            try app.vx.resize(app.gpa, writer, ws);
            app.dirty = true;
        }
        app.syncTitle();
        if (!app.dirty) continue;
        app.dirty = false;
        if (app.table_view == null or app.table_view.?.owns_result) {
            app.transcript.compact() catch {}; // only frees memory; keeping rows is safe
            app.transcript.prune();
        }
        try app.draw();
        try app.vx.render(writer);
        try writer.flush();
    }
}

fn drainPendingEvents(app: *App) void {
    while (app.loop.tryEvent() catch null) |ev| switch (ev) {
        .paste => |text| app.gpa.free(text),
        else => {},
    };
}

fn deinit(app: *App) void {
    app.stopJob();
    app.closeTableDescription();
    if (app.table_view) |tv| tv.deinit();
    if (app.picker) |p| p.deinit();
    if (app.conn) |c| c.close();
    if (app.cache) |*c| c.deinit();
    app.editor.deinit();
    if (app.config_edit) |*edit| {
        edit.previous.deinit();
        if (edit.original) |text| app.gpa.free(text);
        if (edit.message) |message| app.gpa.free(message);
    }
    app.transcript.deinit();
    app.conn_arena.deinit();
    app.clearSavedQueryNames();
    app.popup_arena.deinit();
    app.frame_arena.deinit();
    if (app.config_arena) |*arena| arena.deinit();
    app.notice.deinit(app.gpa);
    app.last_sql.deinit(app.gpa);
    app.pending_save.deinit(app.gpa);
    if (app.history_path) |path| app.gpa.free(path);
    if (app.owns_spill_dir) if (app.spill_dir) |d| d.close(app.io);
}

fn openSpillDir(app: *App) void {
    if (app.spill_dir != null) return;
    const path = blk: {
        for ([_][]const u8{ "TMPDIR", "TEMP", "TMP" }) |key| {
            if (app.env.get(key)) |v| if (v.len > 0) break :blk v;
        }
        if (@import("builtin").os.tag != .windows) break :blk "/tmp";
        return;
    };
    if (!std.fs.path.isAbsolute(path)) return;
    app.spill_dir = Io.Dir.openDirAbsolute(app.io, path, .{}) catch return;
    app.owns_spill_dir = true;
}

fn tickerTask(app: *App) void {
    while (true) {
        app.io.sleep(.fromMilliseconds(120), .awake) catch return;
        if (app.busy.load(.acquire)) {
            _ = app.loop.tryPostEvent(.tick) catch return;
        }
    }
}

fn formatTitle(app: *const App, buf: []u8) []const u8 {
    if (app.conn_name.len == 0) return "zpeek";
    if (app.mode == .table) {
        if (app.table_view) |tv| {
            if (tv.browse) |b| {
                return std.fmt.bufPrint(buf, "zpeek · {s} · {s}", .{ app.conn_name, b.table }) catch "zpeek";
            }
        }
    }
    return std.fmt.bufPrint(buf, "zpeek · {s}", .{app.conn_name}) catch "zpeek";
}

fn syncTitle(app: *App) void {
    if (!app.tty_active) return;
    var buf: [128]u8 = undefined;
    const title = app.formatTitle(&buf);
    if (std.mem.eql(u8, app.title_buf[0..app.title_len], title)) return;
    @memcpy(app.title_buf[0..title.len], title);
    app.title_len = title.len;
    app.vx.setTitle(app.tty.writer(), title) catch {};
}

fn setProgress(app: *App, active: bool) void {
    if (!app.tty_active or app.progress_shown == active) return;
    app.progress_shown = active;
    const seq = if (active) "\x1b]9;4;3;0\x1b\\" else "\x1b]9;4;0;0\x1b\\";
    const writer = app.tty.writer();
    writer.writeAll(seq) catch return;
    writer.flush() catch {};
}

/// History lives in $XDG_STATE_HOME/zpeek/history (default ~/.local/state),
/// entries separated by NUL so multi-line SQL survives.
fn historyPath(app: *App) !?[]const u8 {
    const a = app.conn_arena.allocator();
    if (app.env.get("XDG_STATE_HOME")) |x| {
        if (x.len > 0) return try std.fs.path.join(a, &.{ x, "zpeek", "history" });
    }
    if (app.env.get("HOME")) |home| return try std.fs.path.join(a, &.{ home, ".local", "state", "zpeek", "history" });
    if (app.env.get("LOCALAPPDATA")) |local| return try std.fs.path.join(a, &.{ local, "zpeek", "history" });
    return null;
}

fn loadHistory(app: *App) !void {
    // Stored outside conn_arena's resettable lifetime: copy into gpa.
    const path = (try app.historyPath()) orelse return;
    app.history_path = try app.gpa.dupe(u8, path);
    _ = app.conn_arena.reset(.retain_capacity);
    const data = Io.Dir.cwd().readFileAlloc(app.io, app.history_path.?, app.gpa, .limited(16 * 1024 * 1024)) catch return;
    defer app.gpa.free(data);
    var entries = std.mem.splitScalar(u8, data, 0);
    while (entries.next()) |entry| {
        if (entry.len == 0) continue;
        try app.editor.commitHistoryText(redactConnectionInput(entry));
    }
}

fn saveHistory(app: *App) void {
    const path = app.history_path orelse return;
    const editor = if (app.config_edit) |*edit| &edit.previous else &app.editor;
    const start = editor.historyLen() -| history_limit;
    var file = Io.Dir.cwd().createFileAtomic(app.io, path, .{
        .replace = true,
        .make_path = true,
        .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
    }) catch return;
    defer file.deinit(app.io);
    var buffer: [4096]u8 = undefined;
    var writer = file.file.writer(app.io, &buffer);
    for (start..editor.historyLen()) |i| {
        const h = editor.historyAt(i);
        writer.interface.writeAll(h) catch return;
        writer.interface.writeByte(0) catch return;
    }
    writer.interface.flush() catch return;
    file.replace(app.io) catch {};
}

test "history rewrites connection URLs without credentials" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    const state_dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "state" });
    defer a.free(state_dir);
    try env.put("XDG_STATE_HOME", state_dir);
    const history_file = try std.fs.path.join(a, &.{ state_dir, "zpeek", "history" });
    defer a.free(history_file);
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(std.testing.io, std.fs.path.dirname(history_file).?);
    try cwd.writeFile(std.testing.io, .{ .sub_path = history_file, .data = "/connect postgres://user:secret@localhost/db\x00" });

    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = &env,
        .cfg = .{ .path = "", .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
    };
    defer app.deinit();
    try app.loadHistory();
    try std.testing.expectEqual(@as(usize, 1), app.editor.historyLen());
    try std.testing.expectEqualStrings("/connect <redacted>", app.editor.historyAt(0));
    app.saveHistory();
    // Persistence streams directly to disk and can be repeated without consuming the path.
    try app.editor.commitHistoryText("select 42");
    var failing: std.testing.FailingAllocator = .init(a, .{ .fail_index = 0 });
    app.gpa = failing.allocator();
    app.saveHistory();
    app.gpa = a;
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
    try std.testing.expect(!failing.has_induced_failure);
    const saved = try cwd.readFileAlloc(std.testing.io, history_file, a, .limited(1024));
    defer a.free(saved);
    try std.testing.expectEqualStrings("/connect <redacted>\x00select 42\x00", saved);
    var entry: [32]u8 = undefined;
    for (0..1005) |i| try app.editor.commitHistoryText(try std.fmt.bufPrint(&entry, "select {d}", .{i}));
    app.saveHistory();
    const wrapped = try cwd.readFileAlloc(std.testing.io, history_file, a, .limited(64 * 1024));
    defer a.free(wrapped);
    try std.testing.expect(std.mem.startsWith(u8, wrapped, "select 5\x00"));
    try std.testing.expect(std.mem.endsWith(u8, wrapped, "select 1004\x00"));
}

// ───────────────────────────── events ─────────────────────────────

fn handleEvent(app: *App, event: Event) !void {
    app.handleEventInner(event) catch |err| switch (err) {
        error.ConcurrencyUnavailable => try app.transcript.addMessage(.err, "cannot start query: {t}", .{err}),
        else => return err,
    };
}

fn handleEventInner(app: *App, event: Event) !void {
    switch (event) {
        .winsize => |ws| app.pending_winsize = ws,
        .tick => {
            app.spinner +%= 1;
            app.dirty = true;
            if (app.job) |job| {
                if (job.stream) app.drainLiveJob(job);
                if (job.kind == .connect and !job.cancel_requested.load(.acquire) and
                    job.started.untilNow(app.io, .awake).toMilliseconds() >= connect_job_timeout_ms)
                {
                    app.cancelJob(true);
                }
            }
        },
        .stream_update => if (app.job) |job| {
            job.live.notify_pending.store(false, .release);
            if (job.stream) app.drainLiveJob(job);
            app.dirty = true;
        },
        .job_done => if (app.job) |job| {
            job.query_finished = true;
            app.dirty = true;
            if (job.cancel_future == null) app.finishJob();
        },
        .cancel_done => if (app.job) |job| {
            app.joinCancel(job);
            app.dirty = true;
            if (job.query_finished) app.finishJob();
        },
        .paste_start => app.pasting = true,
        .paste_end => {
            app.pasting = false;
            app.closePopup();
            app.dirty = true;
        },
        .paste => |text| {
            defer app.gpa.free(text);
            app.dirty = true;
            if (app.config_edit) |*edit| edit.discard_armed = false;
            if (app.picker) |p| {
                _ = try p.handleKey(.{ .codepoint = 0, .text = text });
                return;
            }
            if (app.mode == .console or app.mode == .config) {
                try app.editor.insertPaste(text);
                app.closePopup();
                app.exit_armed = false;
            }
            if (app.tableEditor() != null) try app.table_view.?.insertEditorPaste(text);
        },
        .focus_in => app.focused = true,
        .focus_out => app.focused = false,
        .mouse => |m| try app.handleMouse(m),
        .key_press => |key| {
            app.dirty = true;
            try app.handleKey(key);
        },
    }
}

fn tableEditor(app: *App) ?*Editor {
    if (app.mode == .table) {
        if (app.table_view) |tv| {
            if (tv.editing_filter or tv.editing_cell) return &tv.filter_editor;
        }
    }
    return null;
}

test "WHERE accepts paste events and bracketed paste without submitting" {
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = &env,
        .cfg = .{ .path = "", .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
    };
    defer app.deinit();
    var builder = db.ResultBuilder.init(a);
    try builder.setColumns(&.{"id"});
    var result = builder.finish();
    defer result.deinit();
    app.table_view = try TableView.init(a, &result, false, "people", .{ .table = "people", .kind = .sqlite }, "", null);
    app.mode = .table;
    const tv = app.table_view.?;
    try app.handleKey(.{ .codepoint = '/' });
    try tv.filter_editor.setText("id = ");
    try app.handleEvent(.{ .paste = try a.dupe(u8, "'Привет'") });
    try std.testing.expectEqualStrings("id = 'Привет'", tv.filter_editor.text());
    try app.handleEvent(.paste_start);
    try app.handleKey(.{ .codepoint = vaxis.Key.enter });
    try app.handleKey(.{ .codepoint = 0, .text = "AND id > 0" });
    try app.handleEvent(.paste_end);
    try std.testing.expectEqualStrings("id = 'Привет'\nAND id > 0", tv.filter_editor.text());
    try std.testing.expect(tv.editing_filter);
    try std.testing.expectEqualStrings("", tv.browse.?.filter);
    try std.testing.expectEqualStrings("", app.editor.text());

    app.tty = try vaxis.Tty.init(app.io, &app.tty_buf);
    defer app.tty.deinit();
    var output: [1024]u8 = undefined;
    const writer = app.tty.writer();
    const original_writer = writer.*;
    writer.* = .fixed(&output);
    defer writer.* = original_writer;
    app.vx = try vaxis.init(app.io, a, &env, .{ .system_clipboard_allocator = a });
    defer app.vx.deinit(a, writer);
    try app.handleKey(.{ .codepoint = 's', .mods = .{ .ctrl = true } });
    try app.handleKey(.{ .codepoint = 'v', .mods = .{ .ctrl = true } });
    try app.handleEvent(.{ .mouse = .{ .button = .right, .type = .press, .col = 0, .row = 0, .mods = .{} } });
    try app.handleEvent(.{ .mouse = .{ .button = .right, .type = .release, .col = 0, .row = 0, .mods = .{} } });
    try std.testing.expectEqualStrings("\x1b]52;c;?\x1b\\\x1b]52;c;?\x1b\\\x1b]52;c;?\x1b\\", writer.buffered());
}

fn handleMouse(app: *App, m: vaxis.Mouse) !void {
    if (m.button == .right and m.type == .press and app.tableEditor() != null) {
        return app.vx.requestSystemClipboard(app.tty.writer());
    }
    var vertical: isize = 0;
    var horizontal: isize = 0;
    switch (m.button) {
        .wheel_up => if (m.mods.shift) {
            horizontal = -1;
        } else {
            vertical = -3;
        },
        .wheel_down => if (m.mods.shift) {
            horizontal = 1;
        } else {
            vertical = 3;
        },
        .wheel_left => horizontal = -1,
        .wheel_right => horizontal = 1,
        else => return,
    }
    switch (app.mode) {
        .console => if (vertical != 0) {
            const before = app.transcript.scroll;
            app.transcript.scrollBy(-vertical, app.transcriptHeight());
            if (app.transcript.scroll != before) app.dirty = true;
        },
        .table => if (app.table_view) |tv| {
            if (app.table_description) |*description| {
                if (vertical != 0 and !description.layout_dirty) {
                    const before = description.scroll;
                    description.scrollBy(-vertical, app.table_description_height);
                    if (description.scroll != before) app.dirty = true;
                }
            } else if (tv.scrollWheel(vertical, horizontal)) {
                app.dirty = true;
            }
        },
        .picker => if (app.picker) |p| {
            if (vertical != 0) {
                const before = p.selected;
                p.scrollBy(vertical);
                if (p.selected != before) app.dirty = true;
            }
        },
        .config => if (app.config_edit) |*edit| {
            if (edit.show_help and vertical != 0) {
                const before = edit.help_top;
                if (vertical < 0) {
                    edit.help_top -|= @intCast(-vertical);
                } else {
                    edit.help_top = @min(edit.help_top + @as(usize, @intCast(vertical)), config_help.len - 1);
                }
                if (edit.help_top != before) app.dirty = true;
            }
        },
    }
}

fn handleKey(app: *App, key: vaxis.Key) !void {
    if (app.pasting) {
        if (app.picker) |p| {
            if (key.text) |text| _ = try p.handleKey(.{ .codepoint = 0, .text = text });
            return;
        }
        if (app.tableEditor() != null) {
            const tv = app.table_view.?;
            if (key.matches(vaxis.Key.enter, .{}) or key.matches('j', .{ .ctrl = true })) {
                try tv.insertEditorPaste("\n");
            } else if (key.matches(vaxis.Key.tab, .{})) {
                try tv.insertEditorPaste("\t");
            } else if (key.text) |text| {
                try tv.insertEditorPaste(text);
            }
            return;
        }
        if (app.mode != .console and app.mode != .config) return;
        if (key.matches(vaxis.Key.enter, .{}) or key.matches('j', .{ .ctrl = true })) {
            try app.editor.insert("\n");
        } else if (key.matches(vaxis.Key.tab, .{})) {
            try app.editor.insert("    ");
        } else if (key.text) |t| {
            try app.editor.insert(t);
        }
        return;
    }

    const paste_key = key.matches('v', .{ .ctrl = true }) or key.matches('v', .{ .ctrl = true, .shift = true }) or
        key.matches('v', .{ .super = true });
    const table_editing = app.tableEditor() != null;
    if ((paste_key and (table_editing or app.mode == .console or app.mode == .config)) or
        (table_editing and key.matches('s', .{ .ctrl = true })))
    {
        app.exit_armed = false;
        return app.vx.requestSystemClipboard(app.tty.writer());
    }

    switch (app.mode) {
        .picker => return app.handlePickerKey(key),
        .table => return app.handleTableKey(key),
        .console, .config => {},
    }

    const editing_config = app.mode == .config;
    if (editing_config) {
        if (app.popup != null and try app.handlePopupKey(key)) return;
        if (key.matches(vaxis.Key.f1, .{})) {
            app.config_edit.?.show_help = !app.config_edit.?.show_help;
            return;
        }
        if (app.config_edit.?.show_help) {
            if (key.matches(vaxis.Key.page_down, .{})) {
                app.config_edit.?.help_top = @min(app.config_edit.?.help_top + app.config_edit.?.help_page_size, config_help.len - 1);
                return;
            }
            if (key.matches(vaxis.Key.page_up, .{})) {
                app.config_edit.?.help_top -|= app.config_edit.?.help_page_size;
                return;
            }
        }
        if (key.matches('s', .{ .ctrl = true })) return app.saveConfigEditor();
        if (key.matches(vaxis.Key.escape, .{}) or key.matches('c', .{ .ctrl = true })) {
            const edit = &app.config_edit.?;
            if (!edit.discard_armed and !std.mem.eql(u8, app.editor.text(), edit.original orelse config.example)) {
                edit.discard_armed = true;
                return app.configNotice("Unsaved changes — press esc again to discard, or ctrl+s to save");
            }
            app.closeConfigEditor();
            return;
        }
        app.config_edit.?.discard_armed = false;
        if (key.matches(vaxis.Key.enter, .{}) or key.matches('j', .{ .ctrl = true })) return app.editor.insert("\n");
        if (key.matches(vaxis.Key.tab, .{})) return app.openCompletion(true);
        if (key.matches(vaxis.Key.up, .{}) or key.matches('p', .{ .ctrl = true })) {
            app.editor.up();
            return;
        }
        if (key.matches(vaxis.Key.down, .{}) or key.matches('n', .{ .ctrl = true })) {
            app.editor.down();
            return;
        }
        if (key.matches('d', .{ .ctrl = true }) or key.matches('y', .{ .ctrl = true }) or
            key.matches('r', .{ .ctrl = true }) or key.matches('o', .{ .ctrl = true }) or key.matches('l', .{ .ctrl = true }) or
            key.matches(vaxis.Key.page_up, .{}) or key.matches(vaxis.Key.page_down, .{}) or
            key.matches(vaxis.Key.up, .{ .shift = true }) or key.matches(vaxis.Key.down, .{ .shift = true })) return;
        if (key.matches('r', .{ .alt = true })) return;
    }

    const exit_was_armed = app.exit_armed;
    app.exit_armed = false;

    const ctrl_c = key.matches('c', .{ .ctrl = true });
    const copy_key = key.matches('c', .{ .super = true }) or key.matches('c', .{ .ctrl = true, .shift = true });
    if (app.mode == .console and (ctrl_c or copy_key)) {
        if (ctrl_c and app.job != null) {
            app.cancelJob(false);
            return;
        }
        const input = std.mem.trimStart(u8, app.editor.text(), " \t\r\n");
        if (input.len > 0 and input[0] != '/') return app.copyQuery(app.editor.text());
        if (copy_key) return app.copyQuery(app.sqlToCopy());
        if (app.popup != null) {
            app.closePopup();
        } else if (!app.editor.isEmpty()) {
            app.clearSavedQueryNames();
            app.editor.clear();
        } else if (exit_was_armed) {
            app.running = false;
        } else {
            app.exit_armed = true;
        }
        return;
    }
    if (key.matches('d', .{ .ctrl = true }) and app.editor.isEmpty()) {
        app.running = false;
        return;
    }
    if (app.mode == .console and key.matches('g', .{ .ctrl = true })) {
        app.closePopup();
        app.clearSavedQueryNames();
        app.editor.clear();
        return;
    }
    if (key.matches('y', .{ .ctrl = true })) {
        return app.copyQuery(if (app.editor.isEmpty()) app.sqlToCopy() else app.editor.text());
    }
    if (key.matches('s', .{ .ctrl = true })) return app.saveQuery("");
    if (key.matches('r', .{ .ctrl = true })) {
        app.closePopup();
        return app.openQueriesPicker();
    }
    if (key.matches('r', .{ .alt = true })) {
        app.closePopup();
        return app.openHistory("");
    }
    if (key.matches(vaxis.Key.enter, .{ .ctrl = true }) or key.matches(vaxis.Key.enter, .{ .alt = true }) or
        key.matches(vaxis.Key.enter, .{ .shift = true }) or key.matches('j', .{ .ctrl = true }))
    {
        app.closePopup();
        return app.editor.insertNewline();
    }

    if (app.popup != null) {
        if (try app.handlePopupKey(key)) return;
    }

    const e = &app.editor;
    if (key.matches(vaxis.Key.enter, .{})) {
        // A trailing backslash continues the input on a new line.
        if (std.mem.endsWith(u8, e.text()[0..e.cursor], "\\")) {
            e.backspace();
            try e.insertNewline();
        } else {
            try app.submit();
        }
        return;
    } else if (key.matches(vaxis.Key.tab, .{})) {
        try app.openCompletion(true);
        return;
    } else if (key.matches(vaxis.Key.up, .{}) or key.matches('p', .{ .ctrl = true })) {
        if (e.onFirstLine()) try e.historyPrev() else e.up();
    } else if (key.matches(vaxis.Key.down, .{}) or key.matches('n', .{ .ctrl = true })) {
        if (e.onLastLine()) try e.historyNext() else e.down();
    } else if (key.matches(vaxis.Key.left, .{}) or key.matches('b', .{ .ctrl = true })) {
        e.left();
    } else if (key.matches(vaxis.Key.right, .{}) or key.matches('f', .{ .ctrl = true })) {
        e.right();
    } else if (key.matches(vaxis.Key.left, .{ .alt = true }) or key.matches('b', .{ .alt = true }) or key.matches(vaxis.Key.left, .{ .ctrl = true })) {
        e.wordLeft();
    } else if (key.matches(vaxis.Key.right, .{ .alt = true }) or key.matches('f', .{ .alt = true }) or key.matches(vaxis.Key.right, .{ .ctrl = true })) {
        e.wordRight();
    } else if (key.matches(vaxis.Key.home, .{}) or key.matches('a', .{ .ctrl = true }) or key.matches(vaxis.Key.left, .{ .super = true })) {
        e.home();
    } else if (key.matches(vaxis.Key.end, .{}) or key.matches('e', .{ .ctrl = true }) or key.matches(vaxis.Key.right, .{ .super = true })) {
        e.end();
    } else if (key.matches(vaxis.Key.backspace, .{}) or key.matches('h', .{ .ctrl = true })) {
        e.backspace();
    } else if (key.matches(vaxis.Key.backspace, .{ .alt = true }) or key.matches('w', .{ .ctrl = true })) {
        e.deleteWordLeft();
    } else if (key.matches(vaxis.Key.delete, .{})) {
        e.deleteForward();
    } else if (key.matches('u', .{ .ctrl = true }) or key.matches(vaxis.Key.backspace, .{ .super = true })) {
        e.killToLineStart();
    } else if (key.matches('k', .{ .ctrl = true })) {
        e.killToLineEnd();
    } else if (key.matches('l', .{ .ctrl = true })) {
        app.transcript.clear();
        app.vx.queueRefresh();
    } else if (key.matches('o', .{ .ctrl = true })) {
        try app.openLastResult();
    } else if (key.matches(vaxis.Key.page_up, .{}) or key.matches(vaxis.Key.up, .{ .shift = true })) {
        const step: isize = if (key.codepoint == vaxis.Key.page_up) @intCast(app.transcriptHeight() -| 2) else 1;
        app.transcript.scrollBy(step, app.transcriptHeight());
    } else if (key.matches(vaxis.Key.page_down, .{}) or key.matches(vaxis.Key.down, .{ .shift = true })) {
        const step: isize = if (key.codepoint == vaxis.Key.page_down) @intCast(app.transcriptHeight() -| 2) else 1;
        app.transcript.scrollBy(-step, app.transcriptHeight());
    } else if (key.matches(vaxis.Key.escape, .{})) {
        app.closePopup();
    } else if (key.text) |t| {
        if (!key.mods.ctrl and !key.mods.super and !(key.mods.alt and t.len == 1)) {
            try e.insert(t);
            if (editing_config) return app.openCompletion(false);
            if (std.mem.startsWith(u8, e.text(), "/")) {
                try app.openCompletion(false);
            } else if (app.conn != null) {
                // SQL suggestions follow typing (keywords for the dialect,
                // tables after FROM, columns after WHERE, operators).
                try app.openCompletion(false);
                if (app.popup) |p| {
                    if (!p.completion.auto) app.closePopup();
                }
            }
        }
    }
}

/// Returns true when the popup consumed the key.
fn handlePopupKey(app: *App, key: vaxis.Key) !bool {
    const p = &(app.popup orelse return false);
    const n = p.completion.candidates.len;
    if (key.matches(vaxis.Key.down, .{}) or key.matches('n', .{ .ctrl = true })) {
        p.selected = (p.selected + 1) % n;
        p.navigated = true;
        return true;
    }
    if (key.matches(vaxis.Key.up, .{}) or key.matches('p', .{ .ctrl = true })) {
        p.selected = (p.selected + n - 1) % n;
        p.navigated = true;
        return true;
    }
    if (key.matches(vaxis.Key.tab, .{}) or key.matches(vaxis.Key.enter, .{})) {
        const is_enter = key.matches(vaxis.Key.enter, .{});
        const cand = p.completion.candidates[p.selected];
        // Keep exact matches visible without changing Enter-to-run.
        if (is_enter and app.mode != .config and !p.navigated and p.completion.exact_match) {
            app.closePopup();
            return false;
        }
        // Explicitly selected suggestions are inserted like Tab.
        try app.acceptCandidate(cand, p.completion.replace_len, p.completion.replace_after);
        return true;
    }
    if (key.matches(vaxis.Key.escape, .{})) {
        app.closePopup();
        return true;
    }
    if (key.matches(vaxis.Key.backspace, .{})) {
        app.editor.backspace();
        try app.openCompletion(false);
        return true;
    }
    if (key.text) |t| {
        if (!key.mods.ctrl and !key.mods.alt) {
            try app.editor.insert(t);
            if (app.mode == .config) {
                try app.openCompletion(false);
                return true;
            }
            // keep filtering while typing identifier characters
            if (t.len == 1 and !lexer.isIdentChar(t[0]) and t[0] != '/' and t[0] != '.') {
                app.closePopup();
            } else {
                try app.openCompletion(false);
                if (app.popup) |np| {
                    const is_command = std.mem.startsWith(u8, app.editor.text(), "/");
                    if (!is_command and !np.completion.auto) app.closePopup();
                }
            }
            return true;
        }
    }
    app.closePopup();
    return false;
}

fn acceptCandidate(app: *App, cand: complete.Candidate, replace_len: usize, replace_after: usize) Allocator.Error!void {
    var text = cand.text;
    var cursor_back: usize = 0;
    const a = app.popup_arena.allocator();
    if (cand.kind == .table or cand.kind == .column) text = try app.maybeQuote(a, text);
    if (cand.kind == .command) {
        const cmd = findCommand(text);
        if (cmd != null and cmd.?.args.len > 0) text = try std.mem.concat(a, u8, &.{ text, " " });
    }
    if (cand.kind == .operator) {
        const snippet = complete.operatorSnippet(text);
        text = try std.mem.concat(a, u8, &.{ text, snippet.suffix });
        cursor_back = snippet.cursor_back;
    }
    if (cand.kind == .keyword) text = try std.mem.concat(a, u8, &.{ text, " " });
    if (replace_after > 0) try app.editor.buf.replaceRange(app.gpa, app.editor.cursor, replace_after, "");
    try app.editor.replaceBeforeCursorAndMove(replace_len, text, cursor_back);
    app.closePopup();
    if (cand.kind == .config_key and std.mem.endsWith(u8, text, " = ")) return app.openCompletion(false);
    // Show what can follow right away: tables after FROM, columns after WHERE…
    if ((cand.kind == .command or cand.kind == .keyword) and std.mem.endsWith(u8, text, " ")) {
        try app.openCompletion(false);
        if (app.popup) |p| {
            if (!p.completion.auto) app.closePopup();
        }
    }
}

/// Quotes identifiers that are not plain lowercase names.
fn maybeQuote(app: *App, a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    const kind = if (app.conn) |c| c.kind else conninfo.Kind.postgres;
    var plain = name.len > 0 and !std.ascii.isDigit(name[0]);
    for (name) |c| {
        if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_' or c == '.')) plain = false;
    }
    // MySQL and ClickHouse accept mixed-case bare identifiers.
    if ((kind == .mysql or kind == .clickhouse) and !lexer.isKeyword(name)) {
        for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '.')) return schema.quoteName(a, kind, name);
        return name;
    }
    if (plain and !lexer.isKeyword(name)) return name;
    if (std.mem.indexOfScalar(u8, name, '.') != null) return schema.quoteName(a, kind, name);
    return schema.quoteIdent(a, kind, name);
}

fn openCompletion(app: *App, explicit: bool) Allocator.Error!void {
    app.closePopup();
    _ = app.popup_arena.reset(.{ .retain_with_limit = render.scratch_limit });
    const a = app.popup_arena.allocator();
    const input = app.editor.text();
    const name_end = std.mem.indexOfAny(u8, input, " \t\n") orelse input.len;
    const command = findCommand(input[0..name_end]);
    if (explicit or app.mode == .config or command == null or command.?.arg != .query) app.clearSavedQueryNames();
    var names: std.ArrayList([]const u8) = .empty;
    if (app.mode == .config or (command != null and command.?.arg == .connection)) {
        for (app.cfg.connections) |c| try names.append(a, c.name);
    }
    const result = if (app.mode == .config) try complete.configComplete(a, app.editor.text(), app.editor.cursor, names.items) else try complete.complete(a, .{
        .text = app.editor.text(),
        .cursor = app.editor.cursor,
        .cache = if (app.cache) |*c| c else null,
        .connections = names.items,
        .queries = if (command != null and command.?.arg == .query) try app.savedQueryNames() else &.{},
        .commands = &commands,
        .kind = if (app.conn) |conn| conn.kind else null,
    });
    if (result.candidates.len == 0 or (!explicit and !result.auto)) {
        app.popup = null;
        return;
    }
    if (explicit and result.candidates.len == 1) {
        try app.acceptCandidate(result.candidates[0], result.replace_len, result.replace_after);
        return;
    }
    if (explicit and app.mode != .config) {
        // Insert the longest common prefix right away.
        const lcp = commonPrefix(result.candidates);
        if (lcp.len > result.replace_len) {
            const typed = app.editor.text()[app.editor.cursor - result.replace_len .. app.editor.cursor];
            if (std.ascii.startsWithIgnoreCase(lcp, typed)) {
                try app.editor.replaceBeforeCursor(result.replace_len, lcp);
                return app.openCompletion(false);
            }
        }
    }
    app.popup = .{ .completion = result };
}

test "browse completion keeps exact names visible while typing" {
    const a = std.testing.allocator;
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = undefined,
        .cfg = .{ .path = "", .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
        .cache = .{ .arena = .init(a), .tables = &.{ "ne", "networks" } },
    };
    defer app.deinit();
    try app.editor.setText("/browse ");
    for ([_][]const u8{ "n", "e" }) |text| {
        try app.handleKey(.{ .codepoint = text[0], .text = text });
        try std.testing.expect(app.popup != null);
        const found = for (app.popup.?.completion.candidates) |candidate| {
            if (std.mem.eql(u8, candidate.text, "ne")) break true;
        } else false;
        try std.testing.expect(found);
    }
    try std.testing.expect(!try app.handlePopupKey(.{ .codepoint = vaxis.Key.enter }));
    try std.testing.expect(app.popup == null);
    try std.testing.expectEqualStrings("/browse ne", app.editor.text());
    try app.openCompletion(false);
    _ = try app.handlePopupKey(.{ .codepoint = vaxis.Key.down });
    try std.testing.expect(try app.handlePopupKey(.{ .codepoint = vaxis.Key.enter }));
    try std.testing.expectEqualStrings("/browse networks", app.editor.text());
    try app.editor.setText("select * from n");
    try app.openCompletion(false);
    _ = try app.handlePopupKey(.{ .codepoint = 'e', .text = "e" });
    try std.testing.expect(app.popup != null);
    try std.testing.expectEqualStrings("ne", app.popup.?.completion.candidates[0].text);
}

fn commonPrefix(cands: []const complete.Candidate) []const u8 {
    var p = cands[0].text;
    for (cands[1..]) |c| {
        var i: usize = 0;
        while (i < p.len and i < c.text.len and p[i] == c.text[i]) i += 1;
        p = p[0..i];
    }
    return p;
}

fn closePopup(app: *App) void {
    app.popup = null;
}

fn handlePickerKey(app: *App, key: vaxis.Key) !void {
    const p = app.picker.?;
    switch (try p.handleKey(key)) {
        .none => {},
        .cancel => app.closePicker(),
        .choose => |i| {
            const label = p.items[i].label;
            const purpose = p.purpose;
            switch (purpose) {
                .connect => {
                    const name = try app.gpa.dupe(u8, p.items[i].label);
                    defer app.gpa.free(name);
                    app.closePicker();
                    try app.transcript.add(.{ .input = try app.tmpPrint("/connect {s}", .{name}) });
                    try app.connectTarget(name);
                },
                .browse, .describe => {
                    const name = try app.gpa.dupe(u8, label);
                    defer app.gpa.free(name);
                    app.closePicker();
                    if (purpose == .browse) try app.startBrowse(name, "") else try app.startDescribe(name, false);
                },
                .definition => {
                    try app.startDefinitionSql(label, p.items[i].value);
                    app.closePicker();
                },
                .type_value => {
                    try app.transcript.add(.{ .code = p.items[i].value });
                    app.closePicker();
                },
                .query => {
                    const name = try app.gpa.dupe(u8, label);
                    defer app.gpa.free(name);
                    app.closePicker();
                    try app.loadSavedQuery(name);
                },
                .history => {
                    try app.editor.setText(p.items[i].value);
                    app.editor.history_pos = null;
                    app.closePicker();
                },
                .confirm_sql => {
                    if (i == 1) try app.executeSql(p.items[i].value, true);
                    app.closePicker();
                },
                .export_format => {
                    const format: exporter.Format = if (i == 0) .csv else .json;
                    app.closePicker();
                    try app.openExportPath(format);
                },
                .export_csv, .export_json => {},
                .save_query, .overwrite_query => {
                    const name = try app.gpa.dupe(u8, if (purpose == .overwrite_query) p.items[i].value else label);
                    defer app.gpa.free(name);
                    app.closePicker();
                    if (name.len > 0) try app.writeSavedQuery(name, purpose == .overwrite_query);
                },
            }
        },
        .raw => |text| {
            const purpose = p.purpose;
            const t = try app.gpa.dupe(u8, text);
            defer app.gpa.free(t);
            app.closePicker();
            if (purpose == .export_csv or purpose == .export_json) {
                try app.exportResult(if (purpose == .export_csv) .csv else .json, t);
            } else if (purpose == .save_query) try app.writeSavedQuery(t, false) else try app.connectTarget(t);
        },
    }
}

fn setPicker(app: *App, picker: *Picker) void {
    if (app.picker) |old| old.deinit();
    app.picker = picker;
    app.mode = .picker;
}

fn clearPicker(app: *App) void {
    if (app.picker) |old| old.deinit();
    app.picker = null;
}

fn closePicker(app: *App) void {
    const returning_to_table = if (app.picker) |p| app.export_table and (p.purpose == .export_format or p.purpose == .export_csv or p.purpose == .export_json) else false;
    app.clearPicker();
    app.mode = if (returning_to_table and app.table_view != null) .table else .console;
}

fn handleTableKey(app: *App, key: vaxis.Key) !void {
    const tv = app.table_view.?;
    if (app.table_description) |*description| {
        if (key.matchesAny(&.{ vaxis.Key.escape, 'q' }, .{}) or key.matches('c', .{ .ctrl = true })) {
            app.closeTableDescription();
            if (app.job != null) app.cancelJob(false);
        } else if (description.layout_dirty) {
            return;
        } else if (key.matchesAny(&.{ vaxis.Key.up, 'k' }, .{})) {
            description.scrollBy(1, app.table_description_height);
        } else if (key.matchesAny(&.{ vaxis.Key.down, 'j' }, .{})) {
            description.scrollBy(-1, app.table_description_height);
        } else if (key.matches(vaxis.Key.page_up, .{})) {
            description.scrollBy(@intCast(app.table_description_height), app.table_description_height);
        } else if (key.matches(vaxis.Key.page_down, .{})) {
            description.scrollBy(-@as(isize, app.table_description_height), app.table_description_height);
        }
        return;
    }
    if (app.job != null) {
        if (key.matches('c', .{ .ctrl = true })) {
            app.cancelJob(false);
        }
        return;
    }
    if (key.matches('e', .{}) and !tv.editing_filter and !tv.editing_cell and tv.chooser == null and !tv.detail and tv.confirm_delete == null) {
        app.export_table = true;
        const prompt = if (tv.spool != null)
            "Export all spooled rows · all columns in query order"
        else
            "Export current view · retained rows and visible columns";
        app.setPicker(try Picker.init(app.gpa, .export_format, prompt, &.{ .{ .label = "CSV" }, .{ .label = "JSON" } }, false));
        return;
    }
    const action = try tv.handleKey(key);
    // After a failed reconnect the viewer stays open without a connection.
    if (app.conn == null) switch (action) {
        .reload, .count, .describe, .follow_fk, .delete_row, .update_cell => {
            switch (action) {
                .reload => tv.revertPendingBrowse(),
                .follow_fk, .delete_row, .update_cell => |sql| app.gpa.free(sql),
                else => {},
            }
            tv.notice = "not connected — close with q and use /connect";
            return;
        },
        else => {},
    };
    switch (action) {
        .none => {},
        .close => {
            tv.deinit();
            app.table_view = null;
            app.mode = .console;
        },
        .reload => try app.startBrowseReload(),
        .count => try app.startBrowseCount(),
        .describe => try app.startDescribe(tv.browse.?.table, true),
        .follow_fk => |sql| {
            defer app.gpa.free(sql);
            const job = try app.newJob(.browse_fk);
            errdefer if (app.job != job) app.destroyJob(job);
            job.sqls = try job.arena.allocator().dupe([]const u8, &.{try job.arena.allocator().dupe(u8, sql)});
            try app.startJob(job);
        },
        .copy => |text| {
            try app.vx.copyToSystemClipboard(app.tty.writer(), text, app.gpa);
            tv.notice = "copied to clipboard";
        },
        .notice => |n| tv.notice = n,
        .delete_row => |sql| {
            defer app.gpa.free(sql);
            if (app.readOnly()) {
                tv.notice = "read-only connection — row delete is disabled";
                return;
            }
            const job = try app.newJob(.browse_delete);
            errdefer if (app.job != job) app.destroyJob(job);
            job.sqls = try job.arena.allocator().dupe([]const u8, &.{try job.arena.allocator().dupe(u8, sql)});
            try app.startJob(job);
        },
        .update_cell => |sql| {
            defer app.gpa.free(sql);
            if (app.conn.?.access != .full or (if (app.conn_params) |p| p.access != .full else false)) {
                tv.notice = "cell editing requires full access";
                return;
            }
            const job = try app.newJob(.browse_update);
            errdefer if (app.job != job) app.destroyJob(job);
            job.sqls = try job.arena.allocator().dupe([]const u8, &.{try job.arena.allocator().dupe(u8, sql)});
            try app.startJob(job);
        },
    }
}

// ───────────────────────────── commands ─────────────────────────────

fn submit(app: *App) !void {
    const raw = std.mem.trim(u8, app.editor.text(), " \t\r\n");
    if (raw.len == 0) return;
    if (raw[0] != '/') {
        if (app.job != null) return app.transcript.addMessage(.warn, "a query is still running (ctrl+c cancels it)", .{});
        if (app.conn == null) return app.transcript.addMessage(.err, "not connected — use /connect", .{});
    }
    app.closePopup();
    const text = try app.gpa.dupe(u8, raw);
    defer app.gpa.free(text);
    const visible_text = redactConnectionInput(text);
    try app.editor.commitHistoryText(visible_text);
    app.clearSavedQueryNames();
    app.editor.clear();
    try app.transcript.add(.{ .input = visible_text });

    if (text[0] == '/') return app.runCommand(text);
    return app.executeSql(text, false);
}

fn executeSql(app: *App, text: []const u8, approved: bool) !void {
    const conn = app.conn orelse return app.transcript.addMessage(.err, "not connected — use /connect", .{});
    if (app.job != null) return app.transcript.addMessage(.warn, "busy — wait for the running query", .{});

    const dialect: lexer.Dialect = switch (conn.kind) {
        .postgres => .postgres,
        .mysql => .mysql,
        .sqlite => .sqlite,
        // Backslash escapes in strings, like MySQL.
        .clickhouse => .mysql,
    };
    if ((if (app.conn_params) |p| p.access else conn.access).violation(text, dialect)) |word| {
        if (app.readOnly()) return app.transcript.addMessage(.err, read_only_message, .{word});
        return app.transcript.addMessage(.err, read_delete_message, .{word});
    }
    if (lexer.hasDeleteWithoutWhere(text, dialect)) {
        return app.transcript.addMessage(.err, "{s}", .{delete_without_where_message});
    }
    const access = if (app.conn_params) |p| p.access else conn.access;
    if (!approved and access == .full) if (lexer.dangerousStatement(text, dialect)) |word| {
        app.setPicker(try Picker.init(app.gpa, .confirm_sql, "Confirm full-access SQL · review before running", &.{
            .{ .label = "Cancel", .detail = "keep the database unchanged" },
            .{ .label = "Run SQL", .detail = word, .value = text },
        }, false));
        return;
    };
    const job = try app.newJob(.console);
    errdefer if (app.job != job) app.destroyJob(job);
    const a = job.arena.allocator();
    const owned_text = try a.dupe(u8, text);
    var stmts: std.ArrayList([]const u8) = .empty;
    try lexer.splitStatements(owned_text, dialect, &stmts, a);
    if (stmts.items.len == 0) {
        app.destroyJob(job);
        return;
    }
    job.sqls = stmts.items;
    job.stream = true;
    job.spill_dir = app.spill_dir;
    @import("../memory.zig").clear(&app.last_sql, app.gpa);
    try app.last_sql.appendSlice(app.gpa, text);
    try app.startJob(job);
}

// ───────────────────────────── saved queries ─────────────────────────────

fn openHistory(app: *App, search: []const u8) !void {
    const a = app.frame_arena.allocator();
    var items: std.ArrayList(Picker.Item) = .empty;
    var i = app.editor.historyLen();
    while (i > 0) {
        i -= 1;
        const sql = app.editor.historyAt(i);
        if (sql.len == 0 or sql[0] == '/') continue;
        const first_line = sql[0 .. std.mem.indexOfScalar(u8, sql, '\n') orelse sql.len];
        try items.append(a, .{ .label = try std.fmt.allocPrint(a, "#{d}", .{i + 1}), .detail = first_line, .value = sql });
    }
    if (items.items.len == 0) return app.transcript.addMessage(.dim, "no SQL history yet — type a query first", .{});
    const p = try Picker.init(app.gpa, .history, "SQL history · newest first · type to search · enter loads", items.items, false);
    errdefer p.deinit();
    if (search.len > 0) _ = try p.handleKey(.{ .codepoint = 0, .text = search });
    app.setPicker(p);
}

fn openExportPath(app: *App, format: exporter.Format) !void {
    app.setPicker(try Picker.init(app.gpa, if (format == .csv) .export_csv else .export_json, if (format == .csv) "Export CSV · .csv added automatically · existing files are never overwritten" else "Export JSON · .json added automatically · existing files are never overwritten", &.{}, true));
}

fn saveSpool(io: Io, gpa: Allocator, path: []const u8, spool: *Spool, format: exporter.Format) !u64 {
    var file = try Io.Dir.cwd().createFileAtomic(io, path, .{
        .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
    });
    defer file.deinit(io);
    var buffer: [16 * 1024]u8 = undefined;
    var writer = file.file.writer(io, &buffer);
    var formatter = exporter.StreamFormatter.init(gpa, &writer.interface, if (format == .csv) .csv else .json);
    defer formatter.deinit();
    spool.forEachBatch(gpa, formatter.streamOptions()) catch |err| switch (err) {
        error.StreamStopped => return formatter.write_err orelse error.WriteFailed,
        else => return err,
    };
    try formatter.finish();
    try file.link(io);
    return @intCast(formatter.total_rows);
}

fn exportResult(app: *App, format: exporter.Format, path: []const u8) !void {
    const spool: ?*Spool = if (app.export_table and app.table_view != null)
        app.table_view.?.spool
    else
        app.transcript.lastSpool();
    if (spool) |s| {
        const destination = try exporter.filePath(app.frame_arena.allocator(), path, format);
        const exported = saveSpool(app.io, app.gpa, destination, s, format) catch |err| {
            if (app.export_table) {
                if (app.table_view) |tv| {
                    app.notice.clearRetainingCapacity();
                    try app.notice.print(app.gpa, "export failed: {t}", .{err});
                    tv.notice = app.notice.items;
                }
            }
            return app.transcript.addMessage(.err, "cannot export: {t} — use a new path; JSON columns need unique names", .{err});
        };
        if (app.export_table) {
            if (app.table_view) |tv| tv.notice = "exported all spooled rows";
        }
        try app.transcript.addMessage(.ok, "exported {d} spooled rows to {s}{s}", .{
            exported,
            destination,
            if (s.truncated()) " (source result was truncated)" else "",
        });
        return;
    }
    const result = if (app.export_table and app.table_view != null) app.table_view.?.result else app.transcript.lastResult() orelse
        return app.transcript.addMessage(.warn, "no result to export — run a query first", .{});
    const selection: exporter.Selection = if (app.export_table and app.table_view != null)
        .{ .rows = app.table_view.?.view.items, .columns = app.table_view.?.visible.items }
    else
        .{};
    const destination = try exporter.filePath(app.frame_arena.allocator(), path, format);
    exporter.save(app.io, destination, result.*, format, selection) catch |err| {
        if (app.export_table) {
            if (app.table_view) |tv| {
                app.notice.clearRetainingCapacity();
                try app.notice.print(app.gpa, "export failed: {t}", .{err});
                tv.notice = app.notice.items;
            }
        }
        return app.transcript.addMessage(.err, "cannot export: {t} — use a new path; JSON columns need unique names", .{err});
    };
    if (app.export_table) {
        if (app.table_view) |tv| tv.notice = "exported current view (retained rows only)";
    }
    try app.transcript.addMessage(.ok, "exported {d} retained rows to {s}{s}", .{
        if (selection.rows) |rows| rows.len else result.rows.len,
        destination,
        if (result.truncated) " (source result was truncated)" else "",
    });
}

fn startExplain(app: *App, query: []const u8) !void {
    const source = if (query.len > 0) query else app.last_sql.items;
    if (source.len == 0) return app.transcript.addMessage(.err, "usage: /explain <SQL> — or run a query first", .{});
    const sql = plan.sql(app.frame_arena.allocator(), app.conn.?.kind, source) catch |err| {
        return app.transcript.addMessage(.err, "cannot explain: {t} — supply one SELECT or DML statement; ANALYZE is not enabled", .{err});
    };
    const job = try app.newJob(.explain);
    errdefer if (app.job != job) app.destroyJob(job);
    const a = job.arena.allocator();
    job.sqls = try a.dupe([]const u8, &.{try a.dupe(u8, sql)});
    job.max_rows = console_row_limit;
    try app.startJob(job);
}

fn queriesDir(app: *App) !?[]const u8 {
    return queries.dirPath(app.frame_arena.allocator(), app.cfg.path);
}

fn clearSavedQueryNames(app: *App) void {
    if (app.saved_query_names) |*cache| {
        app.closePopup();
        cache.arena.deinit();
        app.saved_query_names = null;
    }
}

fn savedQueryNames(app: *App) Allocator.Error![]const []const u8 {
    if (app.saved_query_names) |cache| return cache.names;
    app.saved_query_names = .{ .arena = .init(app.gpa) };
    errdefer app.clearSavedQueryNames();
    const a = app.saved_query_names.?.arena.allocator();
    const dir = (try queries.dirPath(a, app.cfg.path)) orelse return &.{};
    const entries = queries.list(a, app.io, dir, false) catch return &.{};
    const names = try a.alloc([]const u8, entries.len);
    for (entries, names) |e, *n| n.* = e.name;
    app.saved_query_names.?.names = names;
    return names;
}

fn sqlToCopy(app: *const App) []const u8 {
    var i = app.transcript.entries.items.len;
    while (i > 0) {
        i -= 1;
        switch (app.transcript.entries.items[i].content) {
            .code => |sql| return sql,
            .input => |text| if (!std.mem.startsWith(u8, text, "/")) break,
            else => {},
        }
    }
    return app.last_sql.items;
}

fn copyQuery(app: *App, sql: []const u8) !void {
    if (sql.len == 0) return app.transcript.addMessage(.warn, "nothing to copy — type or run an SQL query first", .{});
    app.vx.copyToSystemClipboard(app.tty.writer(), sql, app.gpa) catch |err| {
        return app.transcript.addMessage(.err, "cannot copy query: {t}", .{err});
    };
    try app.transcript.addMessage(.ok, "query copied to clipboard", .{});
}

test "copy command and shortcut preserve SQL and handle empty input" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = &env,
        .cfg = .{ .path = "", .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
    };
    defer app.deinit();
    app.tty = try vaxis.Tty.init(app.io, &app.tty_buf);
    defer app.tty.deinit();
    var output: [1024]u8 = undefined;
    const writer = app.tty.writer();
    const original_writer = writer.*;
    writer.* = .fixed(&output);
    defer writer.* = original_writer;
    app.vx = try vaxis.init(app.io, a, &env, .{ .system_clipboard_allocator = a });
    defer app.vx.deinit(a, writer);

    try app.runCommand("/copy");
    try app.handleKey(.{ .codepoint = 'y', .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(@as(usize, 0), writer.buffered().len);
    try std.testing.expectEqual(.warn, app.transcript.entries.items[0].content.message.kind);
    try std.testing.expectEqual(.warn, app.transcript.entries.items[1].content.message.kind);

    const sql = "select 'Привет';\nselect 2;";
    try app.last_sql.appendSlice(a, "select 1;");
    try app.editor.setText(sql);
    for ([_]vaxis.Key{
        .{ .codepoint = 'y', .mods = .{ .ctrl = true } },
        .{ .codepoint = 'c', .mods = .{ .ctrl = true } },
        .{ .codepoint = 'c', .mods = .{ .super = true } },
    }) |key| {
        writer.end = 0;
        try app.handleKey(key);
        try std.testing.expectEqualStrings(sql, app.editor.text());
        try std.testing.expectEqualStrings("\x1b]52;c;c2VsZWN0ICfQn9GA0LjQstC10YInOwpzZWxlY3QgMjs=\x1b\\", writer.buffered());
    }
    app.editor.clear();
    writer.end = 0;
    try app.handleKey(.{ .codepoint = 'y', .mods = .{ .ctrl = true } });
    try app.runCommand("/copy");
    try std.testing.expectEqualStrings(
        "\x1b]52;c;c2VsZWN0IDE7\x1b\\" ++
            "\x1b]52;c;c2VsZWN0IDE7\x1b\\",
        writer.buffered(),
    );

    try app.editor.setText("  SELECT * FROM orders");
    app.editor.cursor = "  SELECT *".len;
    try app.openCompletion(true);
    try std.testing.expect(app.popup != null);
    try app.handleKey(.{ .codepoint = vaxis.Key.enter, .mods = .{ .ctrl = true } });
    try std.testing.expect(app.popup == null);
    try std.testing.expect(app.job == null);
    try std.testing.expectEqualStrings("  SELECT *\n   FROM orders", app.editor.text());
    for ([_]vaxis.Key.Modifiers{ .{ .ctrl = true }, .{ .super = true } }) |mods| {
        writer.end = 0;
        try app.handleKey(.{ .codepoint = 'v', .mods = mods });
        try std.testing.expectEqualStrings("\x1b]52;c;?\x1b\\", writer.buffered());
    }
    try app.handleEvent(.{ .paste = try a.dupe(u8, "-- comment\r\n  ") });
    try std.testing.expectEqualStrings("  SELECT *\n  -- comment\n   FROM orders", app.editor.text());
    try std.testing.expect(app.job == null);
    try app.handleKey(.{ .codepoint = 'g', .mods = .{ .ctrl = true } });
    try std.testing.expect(app.editor.isEmpty());

    var db_error: db.ErrorText = .{};
    defer db_error.deinit(a);
    app.conn = try @import("../db/sqlite.zig").connect(a, .{ .kind = .sqlite, .database = ":memory:" }, &db_error);
    const definition = "CREATE VIEW recent_orders AS SELECT 1";
    var setup = try app.conn.?.query(a, definition);
    defer setup.deinit();
    var views = try app.conn.?.query(a, schema.listSql(.sqlite, .views).?);
    defer views.deinit();
    app.loop = .init(app.io, &app.tty, &app.vx);
    try app.openObjectPicker(.views, views);
    try app.handlePickerKey(.{ .codepoint = vaxis.Key.enter });
    app.job.?.future.await(app.io);
    app.finishJob();
    try std.testing.expectEqualStrings(definition, app.sqlToCopy());
    // /copy itself must not hide the displayed definition.
    try app.transcript.add(.{ .input = "/copy" });
    var encoded: [128]u8 = undefined;
    const expected = try std.fmt.allocPrint(a, "\x1b]52;c;{s}\x1b\\", .{std.base64.standard.Encoder.encode(&encoded, definition)});
    defer a.free(expected);
    writer.end = 0;
    try app.runCommand("/copy");
    try std.testing.expectEqualStrings(expected, writer.buffered());
    writer.end = 0;
    try app.handleKey(.{ .codepoint = 'y', .mods = .{ .ctrl = true } });
    try std.testing.expectEqualStrings(expected, writer.buffered());
    try std.testing.expectEqualStrings("select 1;", app.last_sql.items);
    try app.transcript.add(.{ .input = "select 1;" });
    try std.testing.expectEqualStrings("select 1;", app.sqlToCopy());
}

test "saved query shortcuts preserve drafts and confirm replacement" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "config.toml" });
    defer a.free(path);
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = &env,
        .cfg = .{ .path = path, .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
    };
    defer app.deinit();
    const sql = "select *\nfrom people;";
    try app.editor.setText(sql);
    try app.handleKey(.{ .codepoint = 's', .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(Picker.Purpose.save_query, app.picker.?.purpose);
    try app.handlePickerKey(.{ .codepoint = 'r', .text = "recent" });
    try app.handlePickerKey(.{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqualStrings(sql, app.editor.text());
    const dir = (try app.queriesDir()).?;
    try std.testing.expectEqualStrings(sql, try queries.load(app.frame_arena.allocator(), app.io, dir, "recent"));
    try app.editor.setText("select 2;");
    try app.saveQuery("recent");
    try std.testing.expectEqual(Picker.Purpose.overwrite_query, app.picker.?.purpose);
    try app.handlePickerKey(.{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqualStrings(sql, try queries.load(app.frame_arena.allocator(), app.io, dir, "recent"));
    try app.handleKey(.{ .codepoint = 'r', .mods = .{ .ctrl = true } });
    try app.handlePickerKey(.{ .codepoint = 'p', .text = "people" });
    try std.testing.expectEqual(@as(usize, 1), app.picker.?.matches.items.len);
    try app.handlePickerKey(.{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqualStrings("select 2;", app.editor.text());
    try app.handleKey(.{ .codepoint = 'r', .mods = .{ .ctrl = true } });
    try app.handlePickerKey(.{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqualStrings(sql, app.editor.text());
    try std.testing.expect(app.conn == null);
    try app.editor.setText("select 2;");
    try app.saveQuery("recent");
    try app.handlePickerKey(.{ .codepoint = vaxis.Key.down });
    try app.handlePickerKey(.{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqualStrings("select 2;", try queries.load(app.frame_arena.allocator(), app.io, dir, "recent"));
    try app.editor.setText("select 3;");
    try app.runCommand("/save");
    try app.handlePickerKey(.{ .codepoint = 'r', .text = "rec" });
    try app.handlePickerKey(.{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqualStrings("select 3;", try queries.load(app.frame_arena.allocator(), app.io, dir, "rec"));
}

test "saved query completion reuses names while typing and refreshes after changes" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "config.toml" });
    defer a.free(path);
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var counted = std.testing.FailingAllocator.init(a, .{});
    var app: App = .{
        .gpa = counted.allocator(),
        .io = std.testing.io,
        .env = &env,
        .cfg = .{ .path = path, .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(counted.allocator()),
        .frame_arena = .init(a),
    };
    defer app.deinit();
    const dir = (try app.queriesDir()).?;
    try queries.save(app.io, dir, "alpha", "select 1;", false);
    try queries.save(app.io, dir, "beta", "select 2;", false);
    try app.editor.setText("/queries ");
    try app.openCompletion(false);
    try std.testing.expectEqual(@as(usize, 2), app.popup.?.completion.candidates.len);
    const allocations = counted.allocations;
    const names = app.saved_query_names.?.names;
    for (0..250) |_| {
        for ([_][]const u8{ "/queries ", "/queries a", "/queries al", "/queries missing" }) |input| {
            try app.editor.setText(input);
            try app.openCompletion(false);
        }
    }
    try std.testing.expectEqual(allocations, counted.allocations);
    try std.testing.expectEqual(names.ptr, app.saved_query_names.?.names.ptr);
    try queries.save(app.io, dir, "external", "select 3;", false);
    try app.editor.setText("/queries ext");
    try app.openCompletion(false);
    try std.testing.expect(app.popup == null);
    try app.openCompletion(true);
    try std.testing.expectEqualStrings("/queries external", app.editor.text());
    try std.testing.expectEqual(@as(usize, 3), app.saved_query_names.?.names.len);
    try queries.save(app.io, dir, "external", "select 99;", true);
    try app.runCommand(app.editor.text());
    try std.testing.expectEqualStrings("select 99;", app.editor.text());
    try std.testing.expect(app.saved_query_names == null);

    try app.editor.setText("/queries ");
    try app.openCompletion(false);
    try app.pending_save.appendSlice(app.gpa, "select 4;");
    try app.writeSavedQuery("gamma", false);
    try std.testing.expect(app.saved_query_names == null);
    try app.openCompletion(false);
    try std.testing.expectEqual(@as(usize, 4), app.saved_query_names.?.names.len);
    try app.runCommand("/unsave gamma");
    try std.testing.expect(app.saved_query_names == null);
    try app.openCompletion(false);
    try std.testing.expectEqual(@as(usize, 3), app.saved_query_names.?.names.len);

    try queries.remove(app.io, dir, "external");
    try app.editor.setText("/queries external");
    try app.openCompletion(false);
    try std.testing.expect(app.popup != null);
    try app.handleKey(.{ .codepoint = 'c', .mods = .{ .ctrl = true } });
    try app.handleKey(.{ .codepoint = 'c', .mods = .{ .ctrl = true } });
    try std.testing.expect(app.editor.isEmpty());
    try std.testing.expect(app.saved_query_names == null);
    try app.editor.setText("/queries external");
    try app.openCompletion(false);
    try std.testing.expect(app.popup == null);
    try app.editor.setText("/unsave beta");
    try app.openCompletion(false);
    try app.submit();
    try std.testing.expect(app.saved_query_names == null);
    try app.editor.setText("/queries ");
    try app.openCompletion(false);
    try std.testing.expectEqual(@as(usize, 1), app.saved_query_names.?.names.len);
}

fn saveQuery(app: *App, name: []const u8) !void {
    const input = std.mem.trim(u8, app.editor.text(), " \t\r\n");
    const sql = if (input.len > 0 and input[0] != '/') input else app.last_sql.items;
    if (sql.len == 0) return app.transcript.addMessage(.warn, "nothing to save — type SQL first, then press ctrl+s", .{});
    app.pending_save.clearRetainingCapacity();
    try app.pending_save.appendSlice(app.gpa, sql);
    app.closePopup();
    if (name.len > 0) return app.writeSavedQuery(name, false);
    const dir = (try app.queriesDir()) orelse return app.transcript.addMessage(.err, "cannot determine the config directory", .{});
    const a = app.frame_arena.allocator();
    const entries = queries.list(a, app.io, dir, true) catch |err| return app.transcript.addMessage(.err, "cannot read saved queries: {t}", .{err});
    var items: std.ArrayList(Picker.Item) = .empty;
    for (entries) |entry| try items.append(a, .{ .label = entry.name, .detail = entry.preview });
    app.setPicker(try Picker.init(app.gpa, .save_query, "Save query · type a name · enter saves · tab selects · esc cancels", items.items, true));
}

fn writeSavedQuery(app: *App, name: []const u8, overwrite: bool) !void {
    if (!queries.validName(name)) return app.transcript.addMessage(.err, "invalid query name — use letters, digits, '_', '-', '.' (up to 64 characters)", .{});
    const dir = (try app.queriesDir()) orelse return app.transcript.addMessage(.err, "cannot determine the config directory", .{});
    queries.save(app.io, dir, name, app.pending_save.items, overwrite) catch |err| {
        if (err == error.PathAlreadyExists and !overwrite) {
            app.setPicker(try Picker.init(app.gpa, .overwrite_query, "Query already exists · overwrite?", &.{
                .{ .label = "Cancel" },
                .{ .label = "Overwrite", .detail = name, .value = name },
            }, false));
            return;
        }
        return app.transcript.addMessage(.err, "cannot save query: {t}", .{err});
    };
    defer app.clearSavedQueryNames();
    try app.transcript.addMessage(.ok, "saved as '{s}' ({s}) — /queries to use it", .{ name, dir });
}

fn loadSavedQuery(app: *App, name: []const u8) !void {
    defer app.clearSavedQueryNames();
    const dir = (try app.queriesDir()) orelse return;
    const sql = queries.load(app.frame_arena.allocator(), app.io, dir, name) catch {
        return app.transcript.addMessage(.err, "no saved query named '{s}'", .{name});
    };
    // Put it in the input for review instead of running it right away.
    try app.editor.setText(sql);
}

fn openQueriesPicker(app: *App) !void {
    app.clearSavedQueryNames();
    const dir = (try app.queriesDir()) orelse return app.transcript.addMessage(.err, "cannot determine the config directory", .{});
    const a = app.frame_arena.allocator();
    const entries = queries.list(a, app.io, dir, true) catch |err| return app.transcript.addMessage(.err, "cannot read {s}: {t}", .{ dir, err });
    if (entries.len == 0) return app.transcript.addMessage(.dim, "no saved queries yet — type SQL and press ctrl+s to save it", .{});
    var items: std.ArrayList(Picker.Item) = .empty;
    for (entries) |e| try items.append(a, .{ .label = e.name, .detail = e.preview, .value = e.sql });
    app.setPicker(try Picker.init(app.gpa, .query, "Saved queries", items.items, false));
}

pub const read_only_message = "read-only connection: only reading statements run ('{s}' was refused, nothing was run)";
pub const read_delete_message = "read-delete connection: only reading statements and DELETE with WHERE are allowed ('{s}' was refused, nothing was run)";

fn readOnly(app: *const App) bool {
    return if (app.conn_params) |p| p.access == .read_only else false;
}

/// A browse filter is a reading expression, never a second channel for SQL writes.
fn filterViolation(app: *App, filter: []const u8) !?[]const u8 {
    if (filter.len == 0) return null;
    const conn = app.conn orelse return null;
    const dialect: lexer.Dialect = switch (conn.kind) {
        .postgres => .postgres,
        .mysql, .clickhouse => .mysql,
        .sqlite => .sqlite,
    };
    return lexer.readOnlyViolation(try app.tmpPrint("select 1 where {s}", .{filter}), dialect);
}

pub const delete_without_where_message = "DELETE without WHERE is blocked: nothing was run. Add a WHERE clause (WHERE true deletes every row).";

fn redactConnectionInput(text: []const u8) []const u8 {
    const name_end = std.mem.indexOfAny(u8, text, " \t\n") orelse return text;
    const name = text[0..name_end];
    if (std.mem.eql(u8, name, "/config")) {
        var words = std.mem.tokenizeAny(u8, text[name_end..], " \t\r\n");
        if (words.next()) |action| {
            if (std.mem.eql(u8, action, "add")) return "/config add <redacted>";
        }
    }
    if (!std.mem.eql(u8, name, "/connect") and !std.mem.eql(u8, name, "/c")) return text;
    const arg = std.mem.trim(u8, text[name_end..], " \t\r\n");
    if (arg.len == 0 or !conninfo.isConnectionString(arg)) return text;
    return "/connect <redacted>";
}

test "connection URLs are redacted before display and history" {
    try std.testing.expectEqualStrings("/connect <redacted>", redactConnectionInput("/connect postgres://user:secret@localhost/db"));
    try std.testing.expectEqualStrings("/connect <redacted>", redactConnectionInput("/c ./private.sqlite"));
    try std.testing.expectEqualStrings("/connect production", redactConnectionInput("/connect production"));
    try std.testing.expectEqualStrings("/config add <redacted>", redactConnectionInput("/config add prod #ff0000 postgres://user:secret@localhost/db"));
    try std.testing.expectEqualStrings("/config remove prod", redactConnectionInput("/config remove prod"));
}

fn findCommand(name: []const u8) ?complete.Command {
    for (commands) |c| {
        if (std.mem.eql(u8, c.name, name)) return c;
        for (c.aliases) |al| if (std.mem.eql(u8, al, name)) return c;
    }
    return null;
}

fn runCommand(app: *App, text: []const u8) !void {
    const name_end = std.mem.indexOfAny(u8, text, " \t\n") orelse text.len;
    const name = text[0..name_end];
    const arg = std.mem.trim(u8, text[name_end..], " \t\r\n");
    const cmd = findCommand(name) orelse
        return app.transcript.addMessage(.err, "unknown command {s} — /help lists commands", .{name});

    const needs_conn = !(std.mem.eql(u8, cmd.name, "/help") or std.mem.eql(u8, cmd.name, "/connect") or
        std.mem.eql(u8, cmd.name, "/clear") or std.mem.eql(u8, cmd.name, "/quit") or
        std.mem.eql(u8, cmd.name, "/queries") or std.mem.eql(u8, cmd.name, "/save") or std.mem.eql(u8, cmd.name, "/unsave") or
        std.mem.eql(u8, cmd.name, "/copy") or std.mem.eql(u8, cmd.name, "/config") or std.mem.eql(u8, cmd.name, "/history") or std.mem.eql(u8, cmd.name, "/export"));
    if (needs_conn and app.conn == null) return app.transcript.addMessage(.err, "not connected — use /connect", .{});
    const needs_idle = !(std.mem.eql(u8, cmd.name, "/help") or std.mem.eql(u8, cmd.name, "/clear") or std.mem.eql(u8, cmd.name, "/quit") or
        std.mem.eql(u8, cmd.name, "/copy"));
    if (needs_idle and app.job != null) return app.transcript.addMessage(.warn, "busy — wait for the running query or press ctrl+c", .{});

    const eql = std.mem.eql;
    if (eql(u8, cmd.name, "/help")) return app.showHelp();
    if (eql(u8, cmd.name, "/config")) return app.configure(arg);
    if (eql(u8, cmd.name, "/history")) return app.openHistory(arg);
    if (eql(u8, cmd.name, "/explain")) return app.startExplain(arg);
    if (eql(u8, cmd.name, "/export")) {
        var args = std.mem.tokenizeAny(u8, arg, " \t");
        const format = std.meta.stringToEnum(exporter.Format, args.next() orelse "") orelse
            return app.transcript.addMessage(.err, "usage: /export <csv|json> [new-file-path]", .{});
        app.export_table = false;
        const path = std.mem.trim(u8, args.rest(), " \t");
        if (path.len == 0) return app.openExportPath(format);
        return app.exportResult(format, path);
    }
    if (eql(u8, cmd.name, "/quit")) {
        app.running = false;
        return;
    }
    if (eql(u8, cmd.name, "/clear")) {
        app.transcript.clear();
        app.vx.queueRefresh();
        return;
    }
    if (eql(u8, cmd.name, "/connect")) {
        if (arg.len == 0) return app.openConnectPicker();
        return app.connectTarget(arg);
    }
    if (eql(u8, cmd.name, "/disconnect")) {
        app.disconnect();
        return app.transcript.addMessage(.dim, "disconnected", .{});
    }
    if (eql(u8, cmd.name, "/tables")) return app.startList(.tables);
    if (eql(u8, cmd.name, "/views")) return app.startList(.views);
    if (eql(u8, cmd.name, "/types")) return app.startList(.types);
    if (eql(u8, cmd.name, "/functions")) return app.startList(.functions);
    if (eql(u8, cmd.name, "/triggers")) return app.startList(.triggers);
    if (eql(u8, cmd.name, "/describe")) {
        if (arg.len == 0) return app.openTablePicker(.describe);
        return app.startDescribe(arg, false);
    }
    if (eql(u8, cmd.name, "/browse")) {
        if (arg.len == 0) return app.openTablePicker(.browse);
        const split = splitBrowseArg(arg);
        return app.startBrowse(split.table, split.filter);
    }
    if (eql(u8, cmd.name, "/def")) {
        if (arg.len == 0) return app.transcript.addMessage(.err, "usage: /def <name>", .{});
        return app.startDefinition(arg);
    }
    if (eql(u8, cmd.name, "/databases")) {
        const sql = schema.databasesSql(app.conn.?.kind) orelse return;
        const job = try app.newJob(.console);
        errdefer if (app.job != job) app.destroyJob(job);
        job.sqls = try job.arena.allocator().dupe([]const u8, &.{sql});
        return app.startJob(job);
    }
    if (eql(u8, cmd.name, "/refresh")) return app.startCacheLoad(true);
    if (eql(u8, cmd.name, "/save")) return app.saveQuery(arg);
    if (eql(u8, cmd.name, "/copy")) return app.copyQuery(app.sqlToCopy());
    if (eql(u8, cmd.name, "/queries")) {
        if (arg.len == 0) return app.openQueriesPicker();
        return app.loadSavedQuery(arg);
    }
    if (eql(u8, cmd.name, "/unsave")) {
        const dir = (try app.queriesDir()) orelse return;
        queries.remove(app.io, dir, arg) catch return app.transcript.addMessage(.err, "no saved query named '{s}'", .{arg});
        defer app.clearSavedQueryNames();
        return app.transcript.addMessage(.dim, "deleted saved query '{s}'", .{arg});
    }
}

fn openConfigEditor(app: *App) !void {
    if (app.cfg.path.len == 0) return app.transcript.addMessage(.err, "cannot determine config path — start zpeek with --config <path>", .{});
    const original = Io.Dir.cwd().readFileAlloc(app.io, app.cfg.path, app.gpa, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return app.transcript.addMessage(.err, "cannot open config: {t}", .{err}),
    };
    errdefer if (original) |text| app.gpa.free(text);
    var editor: Editor = .init(app.gpa);
    errdefer editor.deinit();
    try editor.setText(original orelse config.example);
    editor.cursor = 0;
    app.closePopup();
    app.config_edit = .{ .previous = app.editor, .original = original };
    app.editor = editor;
    app.mode = .config;
}

fn closeConfigEditor(app: *App) void {
    app.closePopup();
    const edit = app.config_edit.?;
    app.editor.deinit();
    app.editor = edit.previous;
    if (edit.original) |text| app.gpa.free(text);
    if (edit.message) |message| app.gpa.free(message);
    app.config_edit = null;
    app.mode = .console;
}

fn configNotice(app: *App, message: []const u8) !void {
    const owned = try app.gpa.dupe(u8, message);
    if (app.config_edit.?.message) |old| app.gpa.free(old);
    app.config_edit.?.message = owned;
}

fn saveConfigEditor(app: *App) !void {
    app.config_edit.?.discard_armed = false;
    var arena: std.heap.ArenaAllocator = .init(app.gpa);
    var transferred = false;
    defer if (!transferred) arena.deinit();
    var diag: config.Diagnostic = .{};
    const cfg = config.saveText(arena.allocator(), app.io, app.env, app.cfg.path, app.editor.text(), app.config_edit.?.original, &diag) catch |err| {
        return app.configNotice(switch (err) {
            error.InvalidConfig => try app.tmpPrint("Not saved: {s}", .{diag.message}),
            error.ConfigChanged => "Not saved: config changed outside zpeek — reopen /config edit to load the latest version",
            error.ConfigTooLarge => "Not saved: config exceeds the 4 MiB limit",
            else => try app.tmpPrint("Not saved: {t} — check the config path and file permissions", .{err}),
        });
    };
    const access_changed = app.useConfig(cfg, arena);
    transferred = true;
    app.closeConfigEditor();
    if (access_changed) {
        return app.transcript.addMessage(.warn, "config saved; access changed or active entry was removed — old session closed; use /connect <name> to apply the saved settings", .{});
    }
    return app.transcript.addMessage(.ok, "config saved: {s} — saved connections updated; reconnect to apply changed connection parameters", .{cfg.path});
}

/// Takes ownership of arena and closes sessions whose saved access no longer matches.
fn useConfig(app: *App, cfg: config.Config, arena: std.heap.ArenaAllocator) bool {
    const active_entry = cfg.find(app.conn_name);
    const access_changed = if (app.conn_params) |params|
        (if (active_entry) |entry| params.access != entry.params.access else app.cfg.find(app.conn_name) != null)
    else
        false;
    if (app.config_arena) |*old| old.deinit();
    app.config_arena = arena;
    app.cfg = cfg;
    if (active_entry) |entry| app.conn_color = entry.color;
    if (access_changed) app.disconnect();
    return access_changed;
}

fn reloadConfig(app: *App) !bool {
    if (app.cfg.path.len == 0) return true;
    var arena: std.heap.ArenaAllocator = .init(app.gpa);
    var transferred = false;
    defer if (!transferred) arena.deinit();
    const a = arena.allocator();
    var diag: config.Diagnostic = .{};
    const path = try a.dupe(u8, app.cfg.path);
    const cfg = config.load(a, app.io, app.env, path, &diag) catch |err| {
        try app.transcript.addMessage(.err, "cannot reload config: {s} — connection was not opened", .{if (diag.message.len > 0) diag.message else @errorName(err)});
        return false;
    };
    const closed = app.useConfig(cfg, arena);
    transferred = true;
    if (closed) try app.transcript.addMessage(.warn, "saved access changed or active entry was removed — old session closed", .{});
    return true;
}

fn configure(app: *App, arg: []const u8) !void {
    const add_usage = "usage: /config add <name> <#RRGGBB> <url|path> — example: /config add local #2F6B43 postgres://postgres@localhost/app";
    const remove_usage = "usage: /config remove <name> — example: /config remove local";
    var words = std.mem.tokenizeAny(u8, arg, " \t\r\n");
    const action = words.next() orelse {
        try app.transcript.addMessage(.dim, "config: {s}", .{app.cfg.path});
        if (app.cfg.connections.len == 0) try app.transcript.addMessage(.dim, "no saved connections yet — add one with /config add", .{});
        for (app.cfg.connections) |entry| try app.transcript.addMessage(.dim, "  {s}", .{entry.name});
        try app.transcript.addMessage(.info, "{s}", .{add_usage});
        try app.transcript.addMessage(.info, "edit the file in zpeek: /config edit", .{});
        return app.transcript.addMessage(.info, "{s}", .{remove_usage});
    };
    if (std.mem.eql(u8, action, "edit")) {
        if (words.next() != null) return app.transcript.addMessage(.err, "usage: /config edit — no arguments needed", .{});
        return app.openConfigEditor();
    }
    const adding = std.mem.eql(u8, action, "add");
    if (!adding and !std.mem.eql(u8, action, "remove"))
        return app.transcript.addMessage(.err, "unknown /config action — use add, remove or edit; /config shows examples", .{});
    const usage = if (adding) add_usage else remove_usage;
    const name = words.next() orelse return app.transcript.addMessage(.err, "missing connection name; {s}", .{usage});
    const change: config.Change = if (adding) blk: {
        const color = words.next() orelse return app.transcript.addMessage(.err, "missing connection color (example: #2F6B43); {s}", .{usage});
        _ = config.parseColor(color) catch return app.transcript.addMessage(.err, "invalid connection color — use # followed by 6 hexadecimal digits (example: #2F6B43); {s}", .{usage});
        const url = std.mem.trim(u8, words.rest(), " \t\r\n");
        if (url.len == 0) return app.transcript.addMessage(.err, "missing connection URL or SQLite file path; {s}", .{usage});
        break :blk .{ .add = .{ .name = name, .url = url, .color = color } };
    } else if (words.next() == null)
        .{ .remove = name }
    else
        return app.transcript.addMessage(.err, "too many arguments — remove accepts only a connection name; {s}", .{usage});

    var arena: std.heap.ArenaAllocator = .init(app.gpa);
    var transferred = false;
    defer if (!transferred) arena.deinit();
    const cfg = config.update(arena.allocator(), app.io, app.env, app.cfg.path, change) catch |err| {
        const message = switch (err) {
            error.ConnectionExists => "this connection name is already saved — choose another name or remove the existing connection first",
            error.UnknownConnection => "no saved connection has this name — use /config to list saved connections",
            error.InvalidName => "invalid connection name — use a non-empty name without spaces",
            error.InvalidConnectionString => "malformed connection string — example: postgres://postgres@localhost/app or ./app.sqlite",
            error.UnknownScheme => "unsupported connection URL scheme — use postgres://, mysql://, mariadb://, sqlite:// or clickhouse://",
            error.InvalidPort => "invalid connection port — use a number between 0 and 65535",
            error.InvalidSslMode => "invalid sslmode — use disable, prefer, require, verify-ca or verify-full",
            error.InvalidConfig => "the config file contains invalid settings or TOML syntax — fix it before saving connections",
            error.MissingConfigPath => "cannot determine the config path — start zpeek with --config <path>",
            error.ConfigTooLarge => "the config file exceeds the 4 MiB limit — reduce its size before saving",
            else => return app.transcript.addMessage(.err, "cannot read or write config {s}: {t} — check the file and directory permissions; no changes were saved", .{ app.cfg.path, err }),
        };
        return app.transcript.addMessage(.err, "{s}; config was not changed ({s})", .{ message, app.cfg.path });
    };
    if (app.config_arena) |*old| old.deinit();
    app.config_arena = arena;
    transferred = true;
    app.cfg = cfg;
    return app.transcript.addMessage(.dim, "{s} connection '{s}' in {s}", .{ if (change == .add) "saved" else "removed", name, cfg.path });
}

test "config editor preserves SQL drafts and never submits config as SQL" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "config.toml" });
    defer a.free(path);
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = &env,
        .cfg = .{ .path = path, .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
    };
    defer app.deinit();
    try app.editor.setText("select 42;");
    try app.editor.commitHistoryText("select 1;");
    try app.runCommand("/config edit extra");
    try std.testing.expectEqual(Mode.console, app.mode);
    try app.runCommand("/config edit");
    try std.testing.expectEqual(Mode.config, app.mode);
    try std.testing.expectEqualStrings(config.example, app.editor.text());
    try std.testing.expect(app.config_edit.?.show_help);
    try app.handleKey(.{ .codepoint = vaxis.Key.page_down });
    try std.testing.expectEqual(@as(usize, 5), app.config_edit.?.help_top);
    try app.handleKey(.{ .codepoint = vaxis.Key.page_up });
    try std.testing.expectEqual(@as(usize, 0), app.config_edit.?.help_top);
    try app.handleKey(.{ .codepoint = vaxis.Key.f1 });
    try std.testing.expect(!app.config_edit.?.show_help);
    try std.testing.expectEqualStrings(config.example, app.editor.text());
    try app.handleKey(.{ .codepoint = vaxis.Key.f1 });
    try std.testing.expect(app.config_edit.?.show_help);
    var output: [4096]u8 = undefined;
    var writer: Io.Writer = .fixed(&output);
    app.vx = try vaxis.init(app.io, a, &env, .{});
    defer app.vx.deinit(a, &writer);
    var long_url: [400]u8 = undefined;
    @memset(&long_url, 'x');
    std.mem.copyForwards(u8, &long_url, "url = \"postgres://");
    long_url[long_url.len - 1] = '"';
    for ([_]u16{ 120, 80, 40 }) |cols| {
        try app.vx.resize(a, &writer, .{ .cols = cols, .rows = 24, .x_pixel = 0, .y_pixel = 0 });
        try app.editor.setText(&long_url);
        const editor_width = if (cols >= 110) cols - 56 else cols;
        app.editor.cursor = editor_width - 4;
        try app.draw();
        const win = app.vx.window();
        try std.testing.expect(app.vx.screen.cursor_vis);
        try std.testing.expectEqual(@as(u16, 7), app.vx.screen.cursor.col);
        try std.testing.expectEqual(@as(u16, 2), app.vx.screen.cursor.row);
        try std.testing.expect(win.readCell(3, 2).?.default);
        try std.testing.expectEqualStrings("x", win.readCell(7, 2).?.char.grapheme);
        const help_col: u16 = if (cols >= 110) cols - 53 else 1;
        const help_row: u16 = if (cols >= 110) 1 else 13;
        try std.testing.expectEqualStrings("P", win.readCell(help_col, help_row).?.char.grapheme);
        if (cols >= 110) try std.testing.expect(win.readCell(cols - 56, 2).?.default);
        _ = app.drawInput(win.child(.{ .width = 40, .height = 1 }));
        _ = app.drawInput(win.child(.{ .width = 40, .height = 0 }));
    }
    {
        app.mode = .console;
        defer app.mode = .config;
        const win = app.vx.window();
        try app.editor.setText("select 1;");
        _ = app.drawInput(win);
        try std.testing.expect(std.meta.eql(theme.sqlStyle(.keyword), win.readCell(3, 0).?.style));
        try std.testing.expect(std.meta.eql(theme.sqlStyle(.number), win.readCell(10, 0).?.style));
        try app.editor.setText("/tables");
        _ = app.drawInput(win);
        try std.testing.expect(std.meta.eql(theme.accent_bold, win.readCell(3, 0).?.style));
    }
    try app.editor.setText("[connections.local]\nacc");
    try app.openCompletion(false);
    try std.testing.expect(app.popup != null);
    try app.handleKey(.{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("[connections.local]\naccess = ", app.editor.text());
    try std.testing.expectEqual(@as(usize, 3), app.popup.?.completion.candidates.len);
    for ([_]u16{ 120, 80, 40 }) |cols| {
        try app.vx.resize(a, &writer, .{ .cols = cols, .rows = 24, .x_pixel = 0, .y_pixel = 0 });
        try app.draw();
        const help_col: u16 = if (cols >= 110) cols - 53 else 1;
        const help_row: u16 = if (cols >= 110) 1 else 13;
        try std.testing.expectEqualStrings("P", app.vx.window().readCell(help_col, help_row).?.char.grapheme);
        try std.testing.expect(app.vx.screen.cursor_vis);
    }
    try app.handleKey(.{ .codepoint = vaxis.Key.down });
    try app.handleKey(.{ .codepoint = vaxis.Key.down });
    try app.handleKey(.{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqualStrings("[connections.local]\naccess = \"read_delete\"", app.editor.text());
    try std.testing.expect(app.popup == null);
    try app.editor.setText("[connections.local]\nsslmode = 'verify-full' # keep");
    app.editor.cursor = "[connections.local]\nsslmode = 'verify-f".len;
    try app.handleKey(.{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("[connections.local]\nsslmode = 'verify-full' # keep", app.editor.text());
    try app.editor.setText("[connections.local]\nco");
    try app.openCompletion(false);
    try app.handleKey(.{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqual(Mode.config, app.mode);
    try std.testing.expect(!app.config_edit.?.discard_armed);
    try app.handleKey(.{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("[connections.local]\ncolor = ", app.editor.text());
    try std.testing.expect(app.popup == null);
    try app.editor.setText("[broken");
    try app.handleKey(.{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqualStrings("[broken\n", app.editor.text());
    try std.testing.expectEqual(@as(usize, 0), app.editor.historyLen());
    try app.handleKey(.{ .codepoint = 's', .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(Mode.config, app.mode);
    try std.testing.expect(std.mem.indexOf(u8, app.config_edit.?.message.?, "Not saved:") != null);
    try std.testing.expect(!app.cfg.found);
    try app.handleKey(.{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqual(Mode.config, app.mode);
    try app.handleKey(.{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqualStrings("select 42;", app.editor.text());
    try app.runCommand("/config edit");
    const text = "# preserved comment\n[connections.local]\nurl = 'postgres://user:secret@localhost/app'\ncolor = '#2F6B43'\n";
    try app.editor.setText(text);
    try app.handleKey(.{ .codepoint = 's', .mods = .{ .ctrl = true } });
    try std.testing.expectEqual(Mode.console, app.mode);
    try std.testing.expectEqualStrings("select 42;", app.editor.text());
    try std.testing.expectEqual(@as(usize, 1), app.editor.historyLen());
    try std.testing.expect(app.cfg.find("local") != null);
    const saved = try Io.Dir.cwd().readFileAlloc(app.io, path, a, .limited(4096));
    defer a.free(saved);
    try std.testing.expectEqualStrings(text, saved);
    for (app.transcript.entries.items) |entry| {
        if (entry.content == .message) try std.testing.expect(std.mem.indexOf(u8, entry.content.message.text, "secret") == null);
    }
    try app.runCommand("/config edit");
    try std.testing.expectEqualStrings(text, app.editor.text());
    try app.handleKey(.{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqual(Mode.console, app.mode);
}

test "changing access closes the old session and schema SQL is blocked after reconnect" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "config.toml" });
    defer a.free(path);
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var err: db.ErrorText = .{};
    defer err.deinit(a);
    const conn = try db.connect(a, std.testing.io, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = &env,
        .cfg = .{ .path = path, .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
        .conn = conn,
        .conn_name = "local",
        .conn_params = .{ .kind = .sqlite, .database = ":memory:" },
    };
    defer app.deinit();
    app.loop = .init(app.io, &app.tty, &app.vx);
    try app.runCommand("/config edit");
    try app.editor.setText("[connections.local]\npath = ':memory:'\naccess = 'read_delete'\n");
    try app.saveConfigEditor();
    defer while (app.job) |job| {
        job.future.await(app.io);
        app.finishJob();
    };
    const sql = "DROP SCHEMA IF EXISTS public CASCADE;\nCREATE SCHEMA IF NOT EXISTS public;";
    try std.testing.expect(app.conn == null);
    try app.editor.setText(sql);
    try app.submit();
    try std.testing.expect(app.job == null);
    const entry = app.cfg.find("local").?;
    app.conn = try db.connect(a, app.io, entry.params, &err);
    app.conn_name = "local";
    app.conn_params = entry.params;
    try app.editor.setText(sql);
    try app.submit();
    try std.testing.expect(app.job == null);
    try std.testing.expectEqual(conninfo.Access.read_delete, app.conn.?.access);
    try std.testing.expectEqual(conninfo.Access.read_delete, app.conn_params.?.access);
    try std.testing.expectError(error.AccessDenied, app.conn.?.query(a, sql));
    try Io.Dir.cwd().writeFile(app.io, .{ .sub_path = path, .data = "[connections.local]\npath = ':memory:'\naccess = 'read_only'\n" });
    try app.connectTarget("local");
    try std.testing.expectEqual(conninfo.Access.read_only, app.job.?.kind.connect.params.access);
}

test "config commands work disconnected and refresh saved connections" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "config.toml" });
    defer a.free(path);
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = &env,
        .cfg = .{ .path = path, .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
    };
    defer app.deinit();
    const invalid_commands = [_][2][]const u8{
        .{ "/config", "example: /config remove local" },
        .{ "/config nonsense", "unknown /config action" },
        .{ "/config add", "missing connection name" },
        .{ "/config remove", "missing connection name" },
        .{ "/config add local", "missing connection color" },
        .{ "/config add local red ./app.sqlite", "invalid connection color" },
        .{ "/config add local #2F6B43", "missing connection URL" },
        .{ "/config remove local extra", "too many arguments" },
        .{ "/config remove missing", "no saved connection has this name" },
        .{ "/config add local #2F6B43 unknown://user:secret@host/db", "unsupported connection URL scheme" },
    };
    for (invalid_commands) |case| {
        try app.runCommand(case[0]);
        const message = app.transcript.entries.items[app.transcript.entries.items.len - 1].content.message;
        try std.testing.expect(std.mem.indexOf(u8, message.text, case[1]) != null);
        try std.testing.expect(std.mem.indexOf(u8, message.text, "secret") == null);
        try std.testing.expectEqual(if (std.mem.eql(u8, case[0], "/config")) Transcript.MessageKind.info else .err, message.kind);
        try std.testing.expect(!app.cfg.found);
    }
    try app.runCommand("/config add local #2F6B43 ./my database.sqlite");
    try std.testing.expect(app.cfg.found);
    try std.testing.expectEqualStrings("./my database.sqlite", app.cfg.find("local").?.params.database);
    try app.runCommand("/config add local #2F6B43 ./other.sqlite");
    try std.testing.expect(std.mem.indexOf(u8, app.transcript.entries.items[app.transcript.entries.items.len - 1].content.message.text, "already saved") != null);
    try std.testing.expectEqualStrings("./my database.sqlite", app.cfg.find("local").?.params.database);
    try app.runCommand("/config add second #FF0000 ./second.sqlite");
    try std.testing.expectEqual(@as(usize, 2), app.cfg.connections.len);
    try app.runCommand("/config add invalid #bad ./bad.sqlite");
    try std.testing.expectEqual(@as(usize, 2), app.cfg.connections.len);
    try app.openConnectPicker();
    try std.testing.expectEqual(Mode.picker, app.mode);
    app.closePicker();
    try app.runCommand("/config remove local");
    try std.testing.expect(app.cfg.find("local") == null);
    try std.testing.expect(app.cfg.find("second") != null);
    try app.runCommand("/config");
}

/// `users where id > 3` -> table + filter. Also accepts a bare filter after the name.
fn splitBrowseArg(arg: []const u8) struct { table: []const u8, filter: []const u8 } {
    const space = std.mem.indexOfAny(u8, arg, " \t") orelse return .{ .table = arg, .filter = "" };
    var rest = std.mem.trim(u8, arg[space..], " \t");
    if (rest.len >= 5 and std.ascii.eqlIgnoreCase(rest[0..5], "where")) rest = std.mem.trim(u8, rest[5..], " \t");
    return .{ .table = arg[0..space], .filter = rest };
}

fn showHelp(app: *App) !void {
    const a = app.frame_arena.allocator();
    var lines: std.ArrayList(Transcript.Line) = .empty;
    try lines.append(a, try a.dupe(Segment, &.{.{ .text = "  Commands", .style = theme.bold }}));
    for (commands) |c| {
        const left = try std.fmt.allocPrint(a, "{s} {s}", .{ c.name, c.args });
        const pad = 30 -| render.displayWidth(left);
        var alias_text: []const u8 = "";
        if (c.aliases.len > 0) alias_text = try std.fmt.allocPrint(a, "  ({s})", .{try std.mem.join(a, ", ", c.aliases)});
        try lines.append(a, try a.dupe(Segment, &.{
            .{ .text = "    " },
            .{ .text = left, .style = theme.accent_bold },
            .{ .text = try Transcript.spaces(a, pad) },
            .{ .text = c.help },
            .{ .text = alias_text, .style = theme.dim },
        }));
    }
    try lines.append(a, &.{});
    try lines.append(a, try a.dupe(Segment, &.{.{ .text = "  Keys", .style = theme.bold }}));
    const keys = [_][2][]const u8{
        .{ "enter", "run SQL / command (several statements separated by ;)" },
        .{ "ctrl+enter, shift+enter, alt+enter, ctrl+j, \\", "new line with indentation" },
        .{ "tab", "complete commands, tables, columns, operators, keywords" },
        .{ "tab, enter (list open)", "insert the highlighted suggestion; esc closes the list" },
        .{ "↑ ↓", "history (or move between lines)" },
        .{ "ctrl+o", "open the last result in the table viewer" },
        .{ "ctrl+c, cmd+c", "copy SQL input" },
        .{ "ctrl+y", "copy input (or the last SQL / definition if input is empty)" },
        .{ "ctrl+v, cmd+v", "paste at the cursor" },
        .{ "ctrl+s", "save input SQL (or the last query if input is empty)" },
        .{ "ctrl+r", "search saved queries and preview SQL" },
        .{ "alt+r", "search SQL history and load a query for review" },
        .{ "pgup pgdn, mouse wheel", "scroll" },
        .{ "ctrl+g", "clear input" },
        .{ "ctrl+c", "cancel a running query or exit (twice on empty input)" },
        .{ "ctrl+d", "exit (on an empty input)" },
        .{ "ctrl+l", "clear the screen" },
    };
    for (keys) |k| {
        const pad = 34 -| render.displayWidth(k[0]);
        try lines.append(a, try a.dupe(Segment, &.{
            .{ .text = "    " },
            .{ .text = k[0], .style = theme.info },
            .{ .text = try Transcript.spaces(a, pad) },
            .{ .text = k[1] },
        }));
    }
    try app.transcript.add(.{ .lines = lines.items });
}

fn welcome(app: *App) !void {
    const lines = [_]Transcript.Line{
        &.{
            .{ .text = "  zpeek", .style = theme.accent_bold },
            .{ .text = " · PostgreSQL · MySQL/MariaDB · SQLite · ClickHouse", .style = theme.dim },
        },
        &.{.{ .text = "  /help · tab completes · ctrl+c twice exits", .style = theme.dim }},
    };
    try app.transcript.add(.{ .lines = &lines });

    if (!app.cfg.found) {
        try app.transcript.addMessage(.dim, "no config at {s} — connect with /connect <url>, or run `zpeek --init-config`", .{app.cfg.path});
    }
}

test "welcome banner is compact and borderless" {
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = &env,
        .cfg = .{ .path = "/tmp/zpeek.toml", .found = true },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
    };
    defer {
        app.editor.deinit();
        app.transcript.deinit();
        app.conn_arena.deinit();
        app.popup_arena.deinit();
        app.frame_arena.deinit();
    }

    try app.welcome();
    try std.testing.expectEqual(@as(usize, 1), app.transcript.entries.items.len);
    const lines = app.transcript.entries.items[0].content.lines;
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    for (lines) |line| {
        for (line) |seg| {
            try std.testing.expect(std.mem.indexOf(u8, seg.text, "╭") == null);
            try std.testing.expect(std.mem.indexOf(u8, seg.text, "╰") == null);
            try std.testing.expect(std.mem.indexOf(u8, seg.text, "│") == null);
            try std.testing.expect(std.mem.indexOf(u8, seg.text, "─") == null);
        }
    }
}

fn tmpPrint(app: *App, comptime fmt: []const u8, args: anytype) ![]const u8 {
    return std.fmt.allocPrint(app.frame_arena.allocator(), fmt, args);
}

fn openConnectPicker(app: *App) !void {
    if (!try app.reloadConfig()) return;
    if (app.cfg.connections.len == 0) {
        return app.transcript.addMessage(.dim, "no connections in config — use /connect <url|path>", .{});
    }
    const a = app.frame_arena.allocator();
    var items: std.ArrayList(Picker.Item) = .empty;
    var buf: [256]u8 = undefined;
    for (app.cfg.connections) |c| {
        const desc = c.params.describe(&buf);
        try items.append(a, .{ .label = c.name, .detail = try std.fmt.allocPrint(a, "{s}  {s}", .{ c.params.kind.label(), desc }) });
    }
    app.setPicker(try Picker.init(app.gpa, .connect, "Connect to", items.items, true));
    // preselect the default connection
    if (app.cfg.default) |d| {
        for (app.picker.?.matches.items, 0..) |m, i| {
            if (std.mem.eql(u8, app.cfg.connections[m].name, d)) app.picker.?.selected = i;
        }
    }
}

fn openTablePicker(app: *App, purpose: Picker.Purpose) !void {
    const cache = if (app.cache) |*c| c else return app.transcript.addMessage(.warn, "table list is still loading — try again in a moment", .{});
    if (cache.tables.len == 0) return app.transcript.addMessage(.dim, "no tables", .{});
    const a = app.frame_arena.allocator();
    var items: std.ArrayList(Picker.Item) = .empty;
    for (cache.tables, cache.columns) |t, cols| {
        try items.append(a, .{ .label = t, .detail = try std.fmt.allocPrint(a, "{d} columns", .{cols.len}) });
    }
    const title: []const u8 = if (purpose == .browse) "Browse table" else "Describe table";
    app.setPicker(try Picker.init(app.gpa, purpose, title, items.items, false));
}

fn openLastResult(app: *App) !void {
    const tv = if (app.transcript.lastSpool()) |spool|
        try TableView.initSpool(app.gpa, spool, "Result", app.conn_name, app.conn_color)
    else blk: {
        const r = app.transcript.lastResult() orelse return app.transcript.addMessage(.dim, "no result to open yet", .{});
        break :blk try TableView.init(app.gpa, r, false, "Result", null, app.conn_name, app.conn_color);
    };
    app.clearPicker();
    if (app.table_view) |old| old.deinit();
    app.table_view = tv;
    app.mode = .table;
}

fn connectTarget(app: *App, target: []const u8) !void {
    if (app.cfg.find(target) != null or !conninfo.isConnectionString(target)) {
        if (!try app.reloadConfig()) return;
        if (app.cfg.find(target)) |e| return app.startConnect(e.name, e.params);
        return app.transcript.addMessage(.err, "no connection named '{s}' (and it does not look like a URL or file path)", .{target});
    }
    const params = conninfo.parse(app.frame_arena.allocator(), target) catch |err| {
        return app.transcript.addMessage(.err, "invalid connection string: {s}", .{conninfo.errorText(err)});
    };
    var p = params;
    if (p.kind == .sqlite) p.database = try config.expandHome(app.frame_arena.allocator(), app.env, p.database);
    // Never show the raw string: it may carry a password.
    var buf: [256]u8 = undefined;
    const name = if (p.kind == .sqlite) std.fs.path.basename(p.database) else p.describe(&buf);
    return app.startConnect(try app.tmpPrint("{s}", .{name}), p);
}

fn disconnect(app: *App) void {
    app.closePopup();
    app.closeTableDescription();
    if (app.conn) |c| c.close();
    app.conn = null;
    if (app.conn_params) |p| @memset(@constCast(p.password), 0);
    app.conn_params = null;
    app.conn_color = null;
    if (app.cache) |*c| c.deinit();
    app.cache = null;
    _ = app.conn_arena.reset(.retain_capacity);
    app.conn_name = "";
}

// ───────────────────────────── jobs ─────────────────────────────

test "connection preparation frees jobs on allocation and task start failures" {
    const Fail = struct {
        fn concurrent(_: ?*anyopaque, _: usize, _: std.mem.Alignment, _: []const u8, _: std.mem.Alignment, _: *const fn (*const anyopaque, *anyopaque) void) Io.ConcurrentError!*Io.AnyFuture {
            return error.ConcurrencyUnavailable;
        }
    };
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    const large = try a.alloc(u8, 8192);
    defer a.free(large);
    @memset(large, 'x');
    var vtable = std.testing.io.vtable.*;
    vtable.concurrent = Fail.concurrent;
    for (0..5) |fail_index| {
        var failing: std.testing.FailingAllocator = .init(a, .{ .fail_index = if (fail_index == 4) std.math.maxInt(usize) else fail_index });
        const gpa = failing.allocator();
        var app: App = .{
            .gpa = gpa,
            .io = if (fail_index == 4) .{ .userdata = std.testing.io.userdata, .vtable = &vtable } else std.testing.io,
            .env = &env,
            .cfg = .{ .path = "", .found = false },
            .editor = .init(gpa),
            .transcript = .init(gpa),
            .conn_arena = .init(gpa),
            .popup_arena = .init(gpa),
            .frame_arena = .init(gpa),
        };
        defer app.deinit();
        try std.testing.expectError(if (fail_index == 4) error.ConcurrencyUnavailable else error.OutOfMemory, app.startConnect(large, .{
            .kind = .postgres,
            .host = large,
            .user = large,
            .password = large,
            .database = large,
        }));
        try std.testing.expect(app.job == null);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

fn newJob(app: *App, kind: JobKind) !*Job {
    const job = try app.gpa.create(Job);
    job.* = .{ .arena = .init(app.gpa), .kind = kind, .started = .now(app.io, .awake) };
    return job;
}

/// Takes ownership only on success; the caller cleans up a failed start.
fn startJob(app: *App, job: *Job) !void {
    std.debug.assert(app.job == null);
    std.debug.assert(app.ticker == null);
    app.ticker = try app.io.concurrent(tickerTask, .{app});
    errdefer app.stopTicker();
    app.job = job;
    app.live_generation = 0;
    app.live_stmt = null;
    app.live_shown_rows = 0;
    app.live_total_rows = 0;
    app.live_elapsed_ms = -1;
    app.live_ddl = false;
    app.busy.store(true, .release);
    app.setProgress(true);
    job.started = .now(app.io, .awake);
    job.future = app.io.concurrent(jobTask, .{ app, job }) catch |err| {
        app.job = null;
        app.busy.store(false, .release);
        app.setProgress(false);
        return err;
    };
}

fn cancelJob(app: *App, timed_out: bool) void {
    const job = app.job orelse return;
    if (job.cancel_requested.swap(true, .acq_rel)) return;
    job.timed_out = timed_out;
    if (job.kind == .connect) {
        job.future.cancel(app.io);
    } else if (app.conn) |conn| {
        if (conn.kind == .sqlite) return conn.cancel();
        job.cancel_future = app.io.concurrent(cancelTask, .{ app, conn }) catch {
            app.transcript.addMessage(.err, "cannot start cancellation worker; remaining statements will be skipped", .{}) catch {};
            return;
        };
    }
}

fn cancelTask(app: *App, conn: db.Connection) bool {
    defer _ = app.loop.postEvent(.cancel_done) catch {};
    const Race = union(enum) { finished: void, timeout: Io.Cancelable!void };
    var buffer: [2]Race = undefined;
    var race: Io.Select(Race) = .init(app.io, &buffer);
    defer race.cancelDiscard();
    race.concurrent(.timeout, Io.sleep, .{ app.io, Io.Duration.fromSeconds(5), .awake }) catch return false;
    race.concurrent(.finished, db.Connection.cancel, .{conn}) catch return false;
    return (race.await() catch return false) == .finished;
}

fn joinCancel(app: *App, job: *Job) void {
    if (job.cancel_future) |*future| job.cancel_uncertain = !future.await(app.io);
    job.cancel_future = null;
}

fn destroyJob(app: *App, job: *Job) void {
    if (job.conn) |conn| conn.close();
    if (job.live.spool) |spool| spool.release();
    for (job.live.done.items) |*done| {
        if (done.outcome == .result) done.outcome.result.result.deinit();
        if (done.spool) |spool| spool.release();
    }
    job.live.done.deinit(app.gpa);
    for (job.outcomes.items) |*outcome| if (outcome.* == .result) outcome.result.result.deinit();
    job.arena.deinit();
    app.gpa.destroy(job);
}

fn stopJob(app: *App) void {
    app.stopTicker();
    const job = app.job orelse return;
    // A worker may be blocked posting completion to a full event queue.
    app.loop.queue.close(error.Closed);
    app.cancelJob(false);
    app.joinCancel(job);
    job.future.await(app.io);
    app.job = null;
    app.busy.store(false, .release);
    app.setProgress(false);
    app.destroyJob(job);
}

fn stopTicker(app: *App) void {
    if (app.ticker) |*ticker| ticker.cancel(app.io);
    app.ticker = null;
}

/// Runs on a background task. Only touches `job` and the connection.
fn jobTask(app: *App, job: *Job) void {
    defer _ = app.loop.postEvent(.job_done) catch {};
    const a = job.arena.allocator();

    if (job.kind == .connect) {
        var err: db.ErrorText = .{};
        defer err.deinit(app.gpa);
        const conn = db.connect(app.gpa, app.io, job.kind.connect.params, &err) catch |e| {
            job.connect_error = switch (e) {
                error.ConnectFailed => a.dupe(u8, err.slice()) catch "connection failed",
                error.OutOfMemory => "out of memory",
            };
            return;
        };
        if (job.cancel_requested.load(.acquire)) {
            conn.close();
            return;
        }
        job.conn = conn;
        return;
    }

    const conn = app.conn orelse return;
    if (job.stream) {
        app.runStreamingConsoleJob(job, conn);
        return;
    }
    var retained: usize = 0;
    for (job.sqls) |sql| {
        if (job.cancel_requested.load(.acquire)) {
            job.outcomes.append(a, .canceled) catch return;
            return;
        }
        const remaining = job.max_result_bytes - retained;
        if (remaining == 0) {
            job.outcomes.append(a, .{ .failed = "batch result memory limit reached; remaining statements were not run" }) catch {};
            return;
        }
        const t0: Io.Timestamp = .now(app.io, .awake);
        const result = conn.queryOpts(app.gpa, sql, .{
            .max_rows = job.max_rows,
            .max_bytes = @min((db.QueryOptions{}).max_bytes, remaining),
            .retain_cell_types = job.kind == .browse_open or job.kind == .browse_reload,
        });
        const ms = t0.untilNow(app.io, .awake).toMilliseconds();
        if (result) |r| {
            var timed_result = r;
            const capacity = r.capacity();
            if (capacity > remaining) {
                timed_result.deinit();
                job.outcomes.append(a, .{ .failed = "statement completed but its result exceeded the batch memory limit and was discarded; remaining statements were not run" }) catch {};
                return;
            }
            retained += capacity;
            timed_result.elapsed_ms = ms;
            job.outcomes.append(a, .{ .result = .{ .result = timed_result, .ms = ms } }) catch {
                var rr = r;
                rr.deinit();
                return;
            };
        } else |e| {
            const outcome: Outcome = switch (e) {
                error.Canceled => .canceled,
                error.StreamStopped => .canceled,
                error.AccessDenied => .{ .failed = "connection access policy blocked this statement; nothing was run" },
                error.OutOfMemory => .{ .failed = "out of memory" },
                error.QueryFailed => .{ .failed = a.dupe(u8, conn.lastError()) catch "query failed" },
                error.ConnectionLost => blk: {
                    job.connection_lost = true;
                    break :blk .{ .failed = a.dupe(u8, conn.lastError()) catch "connection lost" };
                },
            };
            job.outcomes.append(a, outcome) catch return;
            if (job.connection_lost or job.stop_on_error or outcome == .canceled) return;
        }
    }
}

fn notifyStream(app: *App, job: *Job) void {
    if (job.live.notify_pending.swap(true, .acq_rel)) return;
    if (!(app.loop.tryPostEvent(.stream_update) catch false)) {
        job.live.notify_pending.store(false, .release);
    }
}

fn runStreamingConsoleJob(app: *App, job: *Job, conn: db.Connection) void {
    const a = job.arena.allocator();
    for (job.sqls, 0..) |sql, stmt_index| {
        if (job.cancel_requested.load(.acquire)) {
            app.pushStreamDone(job, .{ .stmt_index = stmt_index, .outcome = .canceled });
            app.notifyStream(job);
            return;
        }
        const StmtStream = struct {
            app: *App,
            job: *Job,
            stmt_index: usize,
            started: Io.Timestamp,
            spool: ?*Spool = null,
            last_notify_ms: i64 = 0,

            fn ensureSpool(self: *@This(), columns: []const []const u8) db.StreamError!*Spool {
                // Always start a fresh spool for a new result set so concurrent readers
                // (TableView / export) holding the previous spool never see it reset.
                const spool = try Spool.create(self.app.gpa, self.app.io, .{
                    .spill_dir = self.job.spill_dir,
                });
                errdefer spool.release();
                try spool.setColumns(columns);
                if (self.spool) |old| old.release();
                self.spool = spool;
                const retained = spool.retain();
                self.job.live.mutex.lockUncancelable(self.app.io);
                if (self.job.live.spool) |old| old.release();
                self.job.live.spool = retained;
                self.job.live.stmt_index = self.stmt_index;
                self.job.live.stmt_started = self.started;
                self.job.live.generation +%= 1;
                self.job.live.mutex.unlock(self.app.io);
                return spool;
            }

            fn onBatch(ctx: ?*anyopaque, columns: []const []const u8, rows: []const []const ?[]const u8) db.StreamError!void {
                const self: *@This() = @ptrCast(@alignCast(ctx orelse return error.StreamStopped));
                if (rows.len == 0) {
                    if (columns.len == 0) return;
                    _ = try self.ensureSpool(columns);
                    self.last_notify_ms = self.started.untilNow(self.app.io, .awake).toMilliseconds();
                    self.app.notifyStream(self.job);
                    return;
                }
                const spool = self.spool orelse try self.ensureSpool(columns);
                try spool.append(rows);
                const now_ms = self.started.untilNow(self.app.io, .awake).toMilliseconds();
                if (spool.count() <= Transcript.inline_rows or now_ms - self.last_notify_ms >= stream_notify_interval_ms) {
                    self.last_notify_ms = now_ms;
                    self.app.notifyStream(self.job);
                }
            }
        };

        var stmt: StmtStream = .{
            .app = app,
            .job = job,
            .stmt_index = stmt_index,
            .started = .now(app.io, .awake),
        };
        defer if (stmt.spool) |s| s.release();

        const result = conn.queryOpts(app.gpa, sql, .{
            .max_bytes = std.math.maxInt(usize),
            .stream = .{ .ctx = &stmt, .on_batch = StmtStream.onBatch },
        });
        const ms = stmt.started.untilNow(app.io, .awake).toMilliseconds();
        if (result) |r| {
            var timed_result = r;
            timed_result.elapsed_ms = ms;
            const moved_spool = stmt.spool;
            stmt.spool = null;
            app.pushStreamDone(job, .{
                .stmt_index = stmt_index,
                .outcome = .{ .result = .{ .result = timed_result, .ms = ms } },
                .spool = moved_spool,
            });
            app.notifyStream(job);
        } else |e| {
            const outcome: Outcome = switch (e) {
                error.Canceled => .canceled,
                error.StreamStopped => .canceled,
                error.AccessDenied => .{ .failed = "connection access policy blocked this statement; nothing was run" },
                error.OutOfMemory => .{ .failed = "out of memory" },
                error.QueryFailed => .{ .failed = a.dupe(u8, conn.lastError()) catch "query failed" },
                error.ConnectionLost => blk: {
                    job.connection_lost = true;
                    break :blk .{ .failed = a.dupe(u8, conn.lastError()) catch "connection lost" };
                },
            };
            var partial: ?*Spool = null;
            if (stmt.spool) |s| {
                if (s.count() > 0) {
                    partial = s;
                    stmt.spool = null;
                }
            }
            app.pushStreamDone(job, .{
                .stmt_index = stmt_index,
                .outcome = outcome,
                .spool = partial,
                .partial_ms = ms,
            });
            app.notifyStream(job);
            if (job.connection_lost or job.stop_on_error or outcome == .canceled) return;
        }
    }
}

fn pushStreamDone(app: *App, job: *Job, done: StreamDone) void {
    var owned = done;
    job.live.mutex.lockUncancelable(app.io);
    if (job.live.spool) |s| {
        if (job.live.stmt_index == done.stmt_index) {
            s.release();
            job.live.spool = null;
        }
    }
    job.live.done.append(app.gpa, owned) catch {
        if (owned.outcome == .result) owned.outcome.result.result.deinit();
        if (owned.spool) |s| s.release();
        job.live.dropped_done += 1;
    };
    job.live.mutex.unlock(app.io);
}

fn drainLiveJob(app: *App, job: *Job) void {
    const Active = struct {
        spool: *Spool,
        gen: u64,
        stmt_index: usize,
        started: ?Io.Timestamp,
    };
    var done_list: std.ArrayList(StreamDone) = .empty;
    var active: ?Active = null;
    var dropped_done: usize = 0;
    job.live.mutex.lockUncancelable(app.io);
    done_list = job.live.done;
    job.live.done = .empty;
    dropped_done = job.live.dropped_done;
    job.live.dropped_done = 0;
    if (job.live.spool) |s| {
        active = .{
            .spool = s.retain(),
            .gen = job.live.generation,
            .stmt_index = job.live.stmt_index,
            .started = job.live.stmt_started,
        };
    }
    job.live.mutex.unlock(app.io);
    defer {
        for (done_list.items) |*done| {
            if (done.outcome == .result) done.outcome.result.result.deinit();
            if (done.spool) |s| s.release();
        }
        done_list.deinit(app.gpa);
        if (active) |act| act.spool.release();
    }

    for (done_list.items) |*done| {
        app.finishStreamStatement(job, done) catch |err| {
            app.transcript.addMessage(.err, "internal error: {t}", .{err}) catch {};
        };
    }

    if (dropped_done > 0) {
        if (app.transcript.live_entry != null) {
            var empty: db.Result = .{ .arena = .init(app.gpa) };
            empty.status = "out of memory";
            if (!app.transcript.finishLive(empty, null, 0)) empty.deinit();
            app.live_stmt = null;
            app.live_shown_rows = 0;
            app.live_total_rows = 0;
            app.live_elapsed_ms = -1;
        }
        app.transcript.addMessage(.err, "out of memory while finishing query result", .{}) catch {};
    }

    const act = active orelse return;
    const counted = act.spool.count();
    const elapsed_ms = if (act.started) |t0| t0.untilNow(app.io, .awake).toMilliseconds() else 0;
    if (app.transcript.live_entry == null or app.live_generation != act.gen) {
        var preview = act.spool.readResult(app.gpa, 0, Transcript.inline_rows, Transcript.max_col_width) catch return;
        const preview_len = preview.rows.len;
        const total = @max(counted, preview_len);
        if (app.transcript.live_entry != null) {
            var empty: db.Result = .{ .arena = .init(app.gpa) };
            if (!app.transcript.finishLive(empty, null, 0)) empty.deinit();
        }
        const title: ?[]const u8 = if (job.sqls.len > 1)
            statementTitle(app.frame_arena.allocator(), job.sqls[act.stmt_index]) catch null
        else
            null;
        const retained_spool = act.spool.retain();
        app.transcript.add(.{ .result = .{
            .result = preview,
            .elapsed_ms = elapsed_ms,
            .title = title,
            .total_rows = @intCast(total),
            .streaming = true,
            .spool = retained_spool,
        } }) catch {
            preview.deinit();
            retained_spool.release();
            return;
        };
        app.live_generation = act.gen;
        app.live_stmt = act.stmt_index;
        app.live_shown_rows = preview_len;
        app.live_total_rows = total;
        app.live_elapsed_ms = elapsed_ms;
    } else if (app.live_shown_rows < Transcript.inline_rows and counted > app.live_shown_rows) {
        var preview = act.spool.readResult(app.gpa, 0, Transcript.inline_rows, Transcript.max_col_width) catch return;
        const preview_len = preview.rows.len;
        const total = @max(counted, preview_len);
        if (app.transcript.updateLive(preview, @intCast(total), elapsed_ms)) {
            app.live_shown_rows = preview_len;
            app.live_total_rows = total;
            app.live_elapsed_ms = elapsed_ms;
        } else {
            preview.deinit();
        }
    } else if (counted != app.live_total_rows or elapsed_ms != app.live_elapsed_ms) {
        _ = app.transcript.updateLive(null, @intCast(counted), elapsed_ms);
        app.live_total_rows = counted;
        app.live_elapsed_ms = elapsed_ms;
    }
}

fn finishStreamStatement(app: *App, job: *Job, done: *StreamDone) !void {
    const multi = job.sqls.len > 1;
    const title: ?[]const u8 = if (multi) try statementTitle(app.frame_arena.allocator(), job.sqls[done.stmt_index]) else null;
    const matches_live = app.transcript.live_entry != null and app.live_stmt == done.stmt_index;
    defer if (matches_live) {
        app.live_stmt = null;
        app.live_shown_rows = 0;
        app.live_total_rows = 0;
        app.live_elapsed_ms = -1;
    };

    switch (done.outcome) {
        .result => |r| {
            if (done.spool) |spool| {
                const total = spool.count();
                // A temporary spill must not change a small result's view or export selection.
                const keep_inline = total <= Transcript.inline_rows and spool.encoded_bytes <= spool.opts.memory_bytes and
                    !spool.truncated() and !r.result.truncated;
                var res = try spool.readResult(app.gpa, 0, Transcript.inline_rows, if (keep_inline) null else Transcript.max_col_width);
                var res_owned = true;
                defer if (res_owned) res.deinit();
                res.status = try res.arena.allocator().dupe(u8, r.result.status);
                res.affected_rows = r.result.affected_rows;
                res.elapsed_ms = r.ms;
                res.truncated = r.result.truncated or spool.truncated();
                const total_rows: ?usize = if (keep_inline) null else @intCast(total);
                if (matches_live) {
                    if (app.transcript.finishLive(res, total_rows, r.ms)) {
                        res_owned = false;
                    }
                } else {
                    const attached: ?*Spool = if (keep_inline) null else spool.retain();
                    errdefer if (attached) |s| s.release();
                    try app.transcript.add(.{ .result = .{
                        .result = res,
                        .elapsed_ms = r.ms,
                        .title = title,
                        .total_rows = total_rows,
                        .spool = attached,
                    } });
                    res_owned = false;
                }
                if (keep_inline and app.table_view != null and app.table_view.?.spool == spool)
                    try app.openLastResult();
            } else {
                if (matches_live) {
                    if (app.transcript.finishLive(r.result, null, r.ms)) {
                        done.outcome = .canceled; // ownership moved to the transcript
                    }
                } else {
                    try app.transcript.add(.{ .result = .{ .result = r.result, .elapsed_ms = r.ms, .title = title } });
                    done.outcome = .canceled; // ownership moved to the transcript
                }
            }
            if (isDdl(job.sqls[done.stmt_index])) app.live_ddl = true;
        },
        .failed => |msg| {
            try app.settlePartialStream(done, title, matches_live, "failed");
            try app.transcript.addMessage(.err, "{s}", .{msg});
        },
        .canceled => {
            try app.settlePartialStream(done, title, matches_live, "canceled");
            try app.transcript.addMessage(.warn, "canceled", .{});
        },
    }
}

fn settlePartialStream(app: *App, done: *StreamDone, title: ?[]const u8, matches_live: bool, status: []const u8) !void {
    if (done.spool) |spool| {
        const total = spool.count();
        if (total > 0) {
            var res = try spool.readResult(app.gpa, 0, Transcript.inline_rows, Transcript.max_col_width);
            var res_owned = true;
            defer if (res_owned) res.deinit();
            res.status = try res.arena.allocator().dupe(u8, "partial");
            res.elapsed_ms = done.partial_ms;
            res.truncated = spool.truncated();
            if (matches_live) {
                if (app.transcript.finishLive(res, @intCast(total), done.partial_ms)) res_owned = false;
            } else {
                const retained = spool.retain();
                errdefer retained.release();
                try app.transcript.add(.{ .result = .{
                    .result = res,
                    .elapsed_ms = done.partial_ms,
                    .title = title,
                    .total_rows = @intCast(total),
                    .spool = retained,
                } });
                res_owned = false;
            }
            return;
        }
    }
    if (matches_live) {
        var empty: db.Result = .{ .arena = .init(app.gpa) };
        empty.status = status;
        if (!app.transcript.finishLive(empty, null, done.partial_ms)) empty.deinit();
    }
}

test "browse keys after a lost connection do not crash" {
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = &env,
        .cfg = .{ .path = "", .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
    };
    defer app.deinit();
    var builder = db.ResultBuilder.init(a);
    try builder.setColumns(&.{"id"});
    try builder.addRow(&.{"1"}, .{});
    const result = try a.create(db.Result);
    result.* = builder.finish();
    app.table_view = TableView.init(a, result, true, "t", .{ .table = "t", .kind = .postgres }, "", null) catch |err| {
        result.deinit();
        a.destroy(result);
        return err;
    };
    app.mode = .table;
    for ("rtw") |c| {
        try app.handleTableKey(.{ .codepoint = c });
        try std.testing.expect(app.job == null);
        try std.testing.expectEqualStrings("not connected — close with q and use /connect", app.table_view.?.notice.?);
    }
}

test "definition completion refreshes cached objects and reuses popup allocations" {
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var err: db.ErrorText = .{};
    defer err.deinit(a);
    var counted = std.testing.FailingAllocator.init(a, .{});
    const conn = try db.connect(a, std.testing.io, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = &env,
        .cfg = .{ .path = "", .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(counted.allocator()),
        .frame_arena = .init(a),
        .conn = conn,
    };
    defer app.deinit();
    app.loop = .init(app.io, &app.tty, &app.vx);
    defer while (app.job) |job| {
        job.future.await(app.io);
        app.finishJob();
    };
    var setup = try conn.query(a,
        \\create table users(id integer);
        \\create table audit(user_id integer);
        \\create view active_users as select id from users;
        \\create view "Recent Users" as select id from users;
        \\create trigger audit_users after insert on users begin insert into audit values(new.id); end;
    );
    setup.deinit();
    try app.startCacheLoad(false);
    app.job.?.future.await(app.io);
    app.finishJob();
    try std.testing.expectEqual(@as(usize, 3), app.cache.?.definitions.len);
    try app.editor.setText("/def ");
    try app.openCompletion(false);
    const allocations = counted.allocations;
    for (0..250) |_| {
        for ([_][]const u8{ "/def a", "/def au", "/def active_users", "/def missing" }) |input| {
            try app.editor.setText(input);
            try app.openCompletion(false);
        }
    }
    try std.testing.expectEqual(allocations, counted.allocations);
    try std.testing.expect(app.job == null);
    try app.editor.setText("/def Recent U");
    try app.openCompletion(true);
    try std.testing.expectEqualStrings("/def Recent Users", app.editor.text());
    try app.runCommand(app.editor.text());
    app.job.?.future.await(app.io);
    app.finishJob();
    try std.testing.expect(std.mem.indexOf(u8, app.sqlToCopy(), "Recent Users") != null);
    try app.editor.setText("/def audit_");
    try app.openCompletion(true);
    try std.testing.expectEqualStrings("/def audit_users", app.editor.text());
    try app.runCommand(app.editor.text());
    app.job.?.future.await(app.io);
    app.finishJob();
    try std.testing.expect(std.mem.indexOf(u8, app.sqlToCopy(), "insert into audit values(new.id)") != null);

    var changed = try conn.query(a, "drop view active_users; create view current_users as select id from users;");
    changed.deinit();
    try app.editor.setText("/def active");
    try app.openCompletion(false);
    try std.testing.expect(app.popup != null);
    try app.runCommand("/refresh");
    app.job.?.future.await(app.io);
    app.finishJob();
    try std.testing.expect(app.popup == null);
    try app.editor.setText("/def current");
    try app.openCompletion(true);
    try std.testing.expectEqualStrings("/def current_users", app.editor.text());
    try app.editor.setText("/def active");
    try app.openCompletion(false);
    try std.testing.expect(app.popup == null);
}

test "SQL tools confirm writes, search history, export views and show plans" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const csv_path = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "rows.csv" });
    defer a.free(csv_path);
    const json_path = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "view.json" });
    defer a.free(json_path);
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var err: db.ErrorText = .{};
    defer err.deinit(a);
    const conn = try db.connect(a, std.testing.io, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = &env,
        .cfg = .{ .path = "", .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
        .conn = conn,
        .conn_params = .{ .kind = .sqlite, .database = ":memory:" },
    };
    defer app.deinit();
    app.loop = .init(app.io, &app.tty, &app.vx);
    defer while (app.job) |job| {
        job.future.await(app.io);
        app.finishJob();
    };
    var setup = try conn.query(a, "create table people(id integer primary key, name text); insert into people values (1,'Ada'),(2,'Grace'),(3,'Linus');");
    setup.deinit();
    const update = "update people set name = 'changed' where true";
    try app.editor.setText(update);
    try app.submit();
    try std.testing.expect(app.job == null);
    try std.testing.expectEqual(Picker.Purpose.confirm_sql, app.picker.?.purpose);
    try app.handlePickerKey(.{ .codepoint = vaxis.Key.enter });
    var unchanged = try conn.query(a, "select name from people where id=1");
    defer unchanged.deinit();
    try std.testing.expectEqualStrings("Ada", unchanged.rows[0][0].?);
    try app.editor.setText(update);
    try app.submit();
    try app.handlePickerKey(.{ .codepoint = vaxis.Key.down });
    try app.handlePickerKey(.{ .codepoint = vaxis.Key.enter });
    app.job.?.future.await(app.io);
    app.finishJob();
    const changed = app.transcript.entries.items[app.transcript.entries.items.len - 1].content.result.result;
    try std.testing.expectEqual(@as(?u64, 3), changed.affected_rows);
    try std.testing.expect(changed.elapsed_ms != null);
    try app.editor.setText("select id, name from people order by id");
    try app.submit();
    app.job.?.future.await(app.io);
    app.finishJob();
    try app.runCommand(try app.tmpPrint("/export csv {s}", .{csv_path[0 .. csv_path.len - 4]}));
    const csv = try Io.Dir.cwd().readFileAlloc(app.io, csv_path, a, .limited(4096));
    defer a.free(csv);
    try std.testing.expect(std.mem.indexOf(u8, csv, "\"1\",\"changed\"") != null);
    try app.runCommand("/history changed");
    try std.testing.expectEqual(@as(usize, 1), app.picker.?.matches.items.len);
    try app.handlePickerKey(.{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqualStrings(update, app.editor.text());
    try std.testing.expect(app.job == null);
    try app.openLastResult();
    const tv = app.table_view.?;
    tv.col = 1;
    _ = try tv.handleKey(.{ .codepoint = 'x' });
    _ = try tv.handleKey(.{ .codepoint = 's' });
    _ = try tv.handleKey(.{ .codepoint = 's' });
    try app.handleTableKey(.{ .codepoint = 'e' });
    try app.handlePickerKey(.{ .codepoint = vaxis.Key.down });
    try app.handlePickerKey(.{ .codepoint = vaxis.Key.enter });
    try app.handlePickerKey(.{ .codepoint = 0, .text = json_path[0 .. json_path.len - 5] });
    try app.handlePickerKey(.{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqual(Mode.table, app.mode);
    const json = try Io.Dir.cwd().readFileAlloc(app.io, json_path, a, .limited(4096));
    defer a.free(json);
    try std.testing.expectEqualStrings("[\n  {\"id\": \"3\"},\n  {\"id\": \"2\"},\n  {\"id\": \"1\"}\n]\n", json);
    try app.handleTableKey(.{ .codepoint = 'q' });
    try app.runCommand("/explain select * from people where id=2");
    app.job.?.future.await(app.io);
    app.finishJob();
    try std.testing.expectEqual(Mode.table, app.mode);
    try std.testing.expect(std.mem.indexOf(u8, app.table_view.?.result.rows[0][3].?, "SEARCH") != null);
    try std.testing.expect(app.table_view.?.result.elapsed_ms != null);
    try app.handleTableKey(.{ .codepoint = 'q' });
    try app.runCommand("/explain update people set name='should not execute' where id=2");
    app.job.?.future.await(app.io);
    app.finishJob();
    try std.testing.expectEqual(Mode.table, app.mode);
    try app.handleTableKey(.{ .codepoint = 'q' });
    try app.runCommand("/explain select 1; drop table people");
    try std.testing.expect(app.job == null);
    try app.startBrowse("people", "true; drop table people");
    try std.testing.expect(app.job == null);
    var rows = try conn.query(a, "select count(*) from people");
    defer rows.deinit();
    try std.testing.expectEqualStrings("3", rows.rows[0][0].?);
    var name = try conn.query(a, "select name from people where id=2");
    defer name.deinit();
    try std.testing.expectEqualStrings("changed", name.rows[0][0].?);
}

test "read-only connections refuse writes before running them" {
    const a = std.testing.allocator;
    var err: db.ErrorText = .{};
    defer err.deinit(a);
    // A writable SQLite session: only the client-side check stands in the way.
    const conn = try @import("../db/sqlite.zig").connect(a, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = undefined,
        .cfg = .{ .path = "", .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
        .conn = conn,
        .conn_name = "test",
        .conn_params = .{ .kind = .sqlite, .database = ":memory:", .access = .read_only },
    };
    defer app.deinit();
    var setup = try conn.query(a, "create table people(id integer primary key); insert into people values (1);");
    setup.deinit();

    for ([_][]const u8{ "delete from people where id = 1", "select 1; insert into people values (2)", "with x as (select 1) update people set id = 3" }) |sql| {
        try app.editor.setText(sql);
        try app.submit();
        try std.testing.expect(app.job == null);
        const last = app.transcript.entries.items[app.transcript.entries.items.len - 1].content;
        try std.testing.expect(last == .message and last.message.kind == .err);
        try std.testing.expect(std.mem.startsWith(u8, last.message.text, "read-only connection"));
    }
    app.conn_params.?.access = .read_delete;
    for ([_][]const u8{ "create table other(id integer)", "update people set id = 2", "delete from people where id = 1; drop table people" }) |sql| {
        try app.editor.setText(sql);
        try app.submit();
        try std.testing.expect(app.job == null);
        const last = app.transcript.entries.items[app.transcript.entries.items.len - 1].content;
        try std.testing.expect(std.mem.startsWith(u8, last.message.text, "read-delete connection"));
    }
    try app.startBrowse("people", "id = 1; delete from people");
    try std.testing.expect(app.job == null);
    var left = try conn.query(a, "select count(*) from people");
    defer left.deinit();
    try std.testing.expectEqualStrings("1", left.rows[0][0].?);
}

test "query jobs honor cancellation and stop after connection loss" {
    const Fake = struct {
        calls: usize = 0,
        allow_cancel: Io.Event = .unset,
        canceled: bool = false,
        closed: bool = false,

        const vtable: db.Connection.VTable = .{
            .query = query,
            .last_error = lastError,
            .cancel = cancel,
            .close = close,
        };

        fn query(ptr: *anyopaque, _: Allocator, _: []const u8, _: db.QueryOptions) db.QueryError!db.Result {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.calls += 1;
            return error.ConnectionLost;
        }

        fn lastError(_: *anyopaque) []const u8 {
            return "server disconnected";
        }

        fn cancel(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.allow_cancel.waitUncancelable(std.testing.io);
            self.canceled = true;
        }

        fn close(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.closed = true;
        }
    };

    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = &env,
        .cfg = .{ .path = "", .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
    };
    defer app.deinit();
    app.loop = .init(app.io, &app.tty, &app.vx);
    var fake: Fake = .{};
    app.conn = .{ .ptr = &fake, .vtable = &Fake.vtable, .kind = .postgres };

    {
        const job = try app.newJob(.console);
        defer {
            job.arena.deinit();
            a.destroy(job);
        }
        job.sqls = &.{"select 1"};
        app.job = job;
        app.cancelJob(false);
        app.jobTask(job);
        const done = (try app.loop.tryEvent()).?;
        try std.testing.expect(done == .job_done);
        try app.handleEvent(done);
        try std.testing.expect(app.job == job);
        fake.allow_cancel.set(app.io);
        app.joinCancel(job);
        try std.testing.expect(fake.canceled);
        try std.testing.expectEqual(@as(usize, 0), fake.calls);
        try std.testing.expect(job.outcomes.items[0] == .canceled);
        try std.testing.expect((try app.loop.tryEvent()).? == .cancel_done);
        app.job = null;
    }

    {
        const job = try app.newJob(.console);
        defer {
            job.arena.deinit();
            a.destroy(job);
        }
        job.sqls = &.{ "select 1", "select 2" };
        app.jobTask(job);
        try std.testing.expectEqual(@as(usize, 1), fake.calls);
        try std.testing.expect(job.connection_lost);
        try std.testing.expectEqual(@as(usize, 1), job.outcomes.items.len);
        try std.testing.expectEqualStrings("server disconnected", job.outcomes.items[0].failed);
        try std.testing.expect((try app.loop.tryEvent()).? == .job_done);
    }

    app.conn.?.kind = .sqlite;
    app.conn_name = "local";
    app.conn_params = .{ .kind = .sqlite, .database = ":memory:" };
    const job = try app.newJob(.console);
    job.sqls = &.{ "select 1", "select 2" };
    try app.startJob(job);
    try app.handleEvent(try app.loop.nextEvent());
    try std.testing.expect(fake.closed);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    try std.testing.expect(app.conn == null);
    try std.testing.expect(app.job != null);
    try app.handleEvent(try app.loop.nextEvent());
    try app.handleEvent(try app.loop.nextEvent());
    try std.testing.expect(app.job == null);
    try std.testing.expectEqual(db.Kind.sqlite, app.conn.?.kind);
    try std.testing.expectEqualStrings("local", app.conn_name);
}

test "shutdown joins a worker even when the event queue is full" {
    const Fake = struct {
        started: Io.Event = .unset,
        released: Io.Event = .unset,
        finished: Io.Event = .unset,
        closed: bool = false,

        const vtable: db.Connection.VTable = .{ .query = query, .last_error = lastError, .cancel = cancel, .close = close };

        fn query(ptr: *anyopaque, a: Allocator, _: []const u8, _: db.QueryOptions) db.QueryError!db.Result {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.started.set(std.testing.io);
            self.released.waitUncancelable(std.testing.io);
            defer self.finished.set(std.testing.io);
            var result: db.Result = .{ .arena = .init(a) };
            errdefer result.deinit();
            result.status = try result.arena.allocator().dupe(u8, "completed during shutdown");
            return result;
        }

        fn lastError(_: *anyopaque) []const u8 {
            return "";
        }

        fn cancel(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.released.set(std.testing.io);
        }

        fn close(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            std.debug.assert(self.finished.isSet());
            self.closed = true;
        }
    };
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var fake: Fake = .{};
    {
        var app: App = .{
            .gpa = a,
            .io = std.testing.io,
            .env = &env,
            .cfg = .{ .path = "", .found = false },
            .editor = .init(a),
            .transcript = .init(a),
            .conn_arena = .init(a),
            .popup_arena = .init(a),
            .frame_arena = .init(a),
        };
        defer app.deinit();
        app.loop = .init(app.io, &app.tty, &app.vx);
        while (try app.loop.tryPostEvent(.tick)) {}
        const job = try app.newJob(.console);
        job.sqls = &.{"select 1"};
        app.conn = .{ .ptr = &fake, .vtable = &Fake.vtable, .kind = .postgres };
        try app.startJob(job);
        try fake.started.wait(app.io);
        try std.testing.expect(app.ticker != null);
        app.stopJob();
        try std.testing.expect(app.ticker == null);
        try std.testing.expect(app.job == null);
        try std.testing.expect(!app.busy.load(.acquire));
        try std.testing.expect(!fake.closed);
    }
    try std.testing.expect(fake.closed);
}

test "SQL batch budgets include retained arenas and skip subsequent writes" {
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var err: db.ErrorText = .{};
    defer err.deinit(a);
    const conn = try db.connect(a, std.testing.io, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = &env,
        .cfg = .{ .path = "", .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
        .conn = conn,
    };
    defer app.deinit();
    app.loop = .init(app.io, &app.tty, &app.vx);
    var setup = try conn.query(a, "create table t(id integer)");
    setup.deinit();
    var sample = try conn.query(a, "select 1");
    const capacity = sample.capacity();
    sample.deinit();
    try std.testing.expect(capacity > 0);
    for ([_]usize{ 0, capacity, capacity + 1 }) |budget| {
        const job = try app.newJob(.console);
        defer app.destroyJob(job);
        job.max_result_bytes = budget;
        job.sqls = &.{ "select 1", "select 2", "insert into t values (1)" };
        app.jobTask(job);
        const n: usize = if (budget == 0) 1 else 2;
        try std.testing.expectEqual(n, job.outcomes.items.len);
        if (budget > 0) try std.testing.expect(job.outcomes.items[0] == .result);
        try std.testing.expect(job.outcomes.items[n - 1] == .failed);
        try std.testing.expect(std.mem.indexOf(u8, job.outcomes.items[n - 1].failed, "remaining statements were not run") != null);
    }
    var count = try conn.query(a, "select count(*) from t");
    defer count.deinit();
    try std.testing.expectEqualStrings("0", count.rows[0][0].?);
}

fn finishJob(app: *App) void {
    const job = app.job orelse return;
    const elapsed_ms = job.started.untilNow(app.io, .awake).toMilliseconds();
    const notify_done = !app.focused and app.tty_active and job.kind != .cache and elapsed_ms >= notify_threshold_ms;
    app.stopTicker();
    job.future.await(app.io);
    app.job = null;
    app.busy.store(false, .release);
    app.setProgress(false);
    defer app.destroyJob(job);
    app.processJob(job) catch |err| {
        app.transcript.addMessage(.err, "internal error: {t}", .{err}) catch {};
    };
    if (notify_done) {
        app.vx.notify(app.tty.writer(), "zpeek", "Query finished") catch {};
    }
    if (job.connection_lost or job.cancel_uncertain) {
        if (app.conn_params) |params| {
            if (app.job == null) {
                app.startConnect(app.conn_name, params) catch |err| {
                    app.transcript.addMessage(.err, "cannot reconnect: {t}", .{err}) catch {};
                };
            }
        }
        const reconnecting = app.job != null;
        app.disconnect();
        if (reconnecting) {
            app.transcript.addMessage(.warn, "connection lost — reconnecting", .{}) catch {};
        } else {
            app.transcript.addMessage(.warn, "connection lost — disconnected", .{}) catch {};
        }
    }
}

test "uncertain cancel closes the old connection before starting any follow-up job" {
    const Fake = struct {
        closed: std.atomic.Value(bool) = .init(false),
        queries: std.atomic.Value(usize) = .init(0),
        used_after_close: std.atomic.Value(bool) = .init(false),

        const vtable: db.Connection.VTable = .{ .query = query, .last_error = lastError, .cancel = cancel, .close = close };

        fn query(ptr: *anyopaque, a: Allocator, _: []const u8, _: db.QueryOptions) db.QueryError!db.Result {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const io = std.testing.io;
            if (self.closed.load(.acquire)) {
                self.used_after_close.store(true, .release);
            } else {
                io.sleep(.fromMilliseconds(50), .awake) catch {};
                if (self.closed.load(.acquire)) self.used_after_close.store(true, .release);
            }
            _ = self.queries.fetchAdd(1, .acq_rel);
            var result: db.Result = .{ .arena = .init(a) };
            errdefer result.deinit();
            result.status = try result.arena.allocator().dupe(u8, "CREATE TABLE");
            return result;
        }

        fn lastError(_: *anyopaque) []const u8 {
            return "";
        }

        fn cancel(_: *anyopaque) void {}

        fn close(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.closed.store(true, .release);
        }
    };

    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var fake: Fake = .{};
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = &env,
        .cfg = .{ .path = "", .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
        .conn = .{ .ptr = &fake, .vtable = &Fake.vtable, .kind = .postgres },
    };
    defer app.deinit();
    app.loop = .init(app.io, &app.tty, &app.vx);

    const job = try app.newJob(.console);
    errdefer if (app.job != job) app.destroyJob(job);
    job.sqls = &.{"create table t(x)"};
    job.cancel_future = try app.io.concurrent(struct {
        fn timedOut() bool {
            return false;
        }
    }.timedOut, .{});
    try app.startJob(job);
    try app.loop.postEvent(.cancel_done);
    while (app.job != null) try app.handleEvent(try app.loop.nextEvent());

    try std.testing.expect(app.conn == null);
    try std.testing.expect(fake.closed.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), fake.queries.load(.acquire));
    try std.testing.expect(!fake.used_after_close.load(.acquire));
}

fn processJob(app: *App, job: *Job) !void {
    switch (job.kind) {
        .connect => |c| {
            if (job.cancel_requested.load(.acquire)) {
                if (job.conn) |conn| {
                    conn.close();
                    job.conn = null;
                }
                if (job.timed_out) return app.transcript.addMessage(.warn, "connection timed out", .{});
                return app.transcript.addMessage(.warn, "connection canceled", .{});
            }
            if (job.conn) |conn| {
                app.disconnect();
                app.conn = conn;
                job.conn = null;
                const a = app.conn_arena.allocator();
                app.conn_name = try a.dupe(u8, c.name);
                var p = c.params;
                p.host = try a.dupe(u8, p.host);
                p.user = try a.dupe(u8, p.user);
                p.database = try a.dupe(u8, p.database);
                p.password = try a.dupe(u8, p.password);
                app.conn_params = p;
                app.conn_color = if (app.cfg.find(c.name)) |entry| entry.color else null;
                try app.transcript.addMessage(.ok, "connected to {s} · {s} {s} · access: {s}", .{ c.name, conn.kind.label(), conn.server_version, @tagName(p.access) });
                try app.startCacheLoad(false);
            } else {
                try app.transcript.addMessage(.err, "{s}", .{job.connect_error orelse "connection failed"});
            }
        },
        .explain => {
            if (job.outcomes.items.len == 0) return;
            const outcome = &job.outcomes.items[0];
            switch (outcome.*) {
                .result => |r| {
                    const result = try app.gpa.create(db.Result);
                    errdefer app.gpa.destroy(result);
                    result.* = r.result;
                    const tv = try TableView.init(app.gpa, result, true, "Query plan · enter expands a step · e exports", null, app.conn_name, app.conn_color);
                    outcome.* = .canceled;
                    app.clearPicker();
                    if (app.table_view) |old| old.deinit();
                    app.table_view = tv;
                    app.mode = .table;
                },
                .failed => |msg| try app.transcript.addMessage(.err, "{s}", .{msg}),
                .canceled => try app.transcript.addMessage(.warn, "plan canceled", .{}),
            }
        },
        .console => {
            if (job.stream) {
                app.drainLiveJob(job);
                if (app.live_ddl and !job.connection_lost and !job.cancel_uncertain) try app.startCacheLoad(false);
                return;
            }
            const multi = job.sqls.len > 1;
            var ddl = false;
            for (job.outcomes.items, 0..) |*o, i| {
                switch (o.*) {
                    .result => |r| {
                        const title: ?[]const u8 = if (multi) try statementTitle(app.frame_arena.allocator(), job.sqls[i]) else null;
                        try app.transcript.add(.{ .result = .{ .result = r.result, .elapsed_ms = r.ms, .title = title } });
                        o.* = .canceled; // ownership moved to the transcript
                        if (isDdl(job.sqls[i])) ddl = true;
                    },
                    .failed => |msg| try app.transcript.addMessage(.err, "{s}", .{msg}),
                    .canceled => try app.transcript.addMessage(.warn, "canceled", .{}),
                }
            }
            if (ddl and !job.connection_lost and !job.cancel_uncertain) try app.startCacheLoad(false);
        },
        .list => |obj| {
            const o = if (job.outcomes.items.len > 0) job.outcomes.items[0] else return;
            switch (o) {
                .result => |r| {
                    if (r.result.rows.len == 0) return app.transcript.addMessage(.dim, "no {s}", .{try std.ascii.allocLowerString(app.frame_arena.allocator(), obj.title())});
                    try app.openObjectPicker(obj, r.result);
                },
                .failed => |msg| try app.transcript.addMessage(.err, "{s}", .{msg}),
                .canceled => try app.transcript.addMessage(.warn, "canceled", .{}),
            }
        },
        .describe, .browse_describe => {
            const transcript = if (job.kind == .browse_describe)
                if (app.table_description) |*description| description else return
            else
                &app.transcript;
            const third: []const u8 = if (app.conn != null and app.conn.?.kind == .clickhouse) "Engine" else "Constraints";
            try app.showOutcomes(job, &.{ "Columns", "Indexes", third }, false, transcript);
            if (job.kind == .browse_describe) transcript.scroll = std.math.maxInt(usize);
        },
        .definition => |name| {
            const o = if (job.outcomes.items.len > 0) &job.outcomes.items[0] else return;
            switch (o.*) {
                .result => |r| {
                    if (r.result.rows.len == 0) return app.transcript.addMessage(.dim, "no view, function, trigger or enum named '{s}'", .{name});
                    for (r.result.rows) |row| {
                        try app.transcript.addMessage(.dim, "{s} {s}", .{ row[0] orelse "", row[1] orelse "" });
                        try app.transcript.add(.{ .code = row[2] orelse "-- definition not available" });
                    }
                },
                .failed => |msg| try app.transcript.addMessage(.err, "{s}", .{msg}),
                .canceled => try app.transcript.addMessage(.warn, "canceled", .{}),
            }
        },
        .browse_open => |b| {
            if (job.outcomes.items.len == 0) return;
            switch (job.outcomes.items[0]) {
                .result => |r| {
                    const owned = try app.gpa.create(db.Result);
                    owned.* = r.result;
                    job.outcomes.items[0] = .canceled;
                    const browse = b;
                    const tv = TableView.init(app.gpa, owned, true, b.table, browse, "", null) catch |err| {
                        owned.deinit();
                        app.gpa.destroy(owned);
                        return err;
                    };
                    if (app.table_view) |old| old.deinit();
                    app.table_view = tv;
                    // Primary key (second query) enables row deletion and cell editing.
                    if (job.outcomes.items.len > 1) switch (job.outcomes.items[1]) {
                        .result => |pk| {
                            var names: std.ArrayList([]const u8) = .empty;
                            defer names.deinit(app.gpa);
                            for (pk.result.rows) |row| if (row.len > 0) if (row[0]) |n| try names.append(app.gpa, n);
                            try tv.setPrimaryKey(names.items);
                        },
                        else => {},
                    };
                    if (job.outcomes.items.len > 2) switch (job.outcomes.items[2]) {
                        .result => |fk| try tv.setForeignKeys(fk.result),
                        else => {},
                    };
                    if (job.outcomes.items.len > 3) switch (job.outcomes.items[3]) {
                        .result => |uq| {
                            var names: std.ArrayList([]const u8) = .empty;
                            defer names.deinit(app.gpa);
                            for (uq.result.rows) |row| if (row.len > 0) if (row[0]) |n| try names.append(app.gpa, n);
                            try tv.setUniqueKeys(names.items);
                        },
                        else => {},
                    };
                    tv.fitKeyMarkers();
                    app.clearPicker();
                    app.mode = .table;
                    try app.transcript.addMessage(.dim, "{s}: {d} rows loaded in {d} ms", .{ b.table, r.result.rows.len, r.ms });
                },
                .failed => |msg| try app.transcript.addMessage(.err, "{s}", .{msg}),
                .canceled => try app.transcript.addMessage(.warn, "canceled", .{}),
            }
        },
        .browse_delete, .browse_update => {
            const tv = app.table_view orelse return;
            if (job.outcomes.items.len == 0) return;
            switch (job.outcomes.items[0]) {
                .result => |r| {
                    const n = r.result.affected_rows orelse 0;
                    app.notice.clearRetainingCapacity();
                    try app.notice.print(app.gpa, "{d} row{s} {s}", .{ n, if (n == 1) "" else "s", if (job.kind == .browse_delete) "deleted" else "updated" });
                    tv.notice = app.notice.items;
                    if (tv.browse) |*b| b.total = null;
                    if (!job.connection_lost and !job.cancel_uncertain) try app.startBrowseReload();
                },
                .failed => |msg| {
                    app.notice.clearRetainingCapacity();
                    try app.notice.appendSlice(app.gpa, msg);
                    tv.notice = app.notice.items;
                },
                .canceled => tv.notice = "canceled",
            }
        },
        .browse_fk => {
            const tv = app.table_view orelse return;
            if (job.outcomes.items.len == 0) return;
            switch (job.outcomes.items[0]) {
                .result => |r| {
                    if (r.result.rows.len == 0) {
                        tv.notice = "referenced row not found";
                        return;
                    }
                    const owned = try app.gpa.create(db.Result);
                    owned.* = r.result;
                    job.outcomes.items[0] = .canceled;
                    tv.setForeignResult(owned);
                },
                .failed => |msg| {
                    app.notice.clearRetainingCapacity();
                    try app.notice.appendSlice(app.gpa, msg);
                    tv.notice = app.notice.items;
                },
                .canceled => tv.notice = "foreign key lookup canceled",
            }
        },
        .browse_reload => {
            const tv = app.table_view orelse return;
            if (job.outcomes.items.len == 0) {
                tv.revertPendingBrowse();
                return;
            }
            switch (job.outcomes.items[0]) {
                .result => |r| {
                    const owned = try app.gpa.create(db.Result);
                    owned.* = r.result;
                    job.outcomes.items[0] = .canceled;
                    try tv.setResult(owned);
                },
                .failed => |msg| {
                    tv.revertPendingBrowse();
                    app.notice.clearRetainingCapacity();
                    try app.notice.appendSlice(app.gpa, msg);
                    tv.notice = app.notice.items;
                },
                .canceled => {
                    tv.revertPendingBrowse();
                    tv.notice = "canceled";
                },
            }
        },
        .browse_count => {
            const tv = app.table_view orelse return;
            if (tv.browse == null or job.outcomes.items.len == 0) return;
            switch (job.outcomes.items[0]) {
                .result => {
                    if (countFromOutcome(job.outcomes.items[0])) |total| {
                        tv.browse.?.total = total;
                        tv.notice = null;
                    } else {
                        tv.notice = "could not read row count";
                    }
                },
                .failed => |msg| {
                    app.notice.clearRetainingCapacity();
                    try app.notice.appendSlice(app.gpa, msg);
                    tv.notice = app.notice.items;
                },
                .canceled => tv.notice = "count canceled",
            }
        },
        .cache => {
            if (job.outcomes.items.len == 0) return;
            switch (job.outcomes.items[0]) {
                .result => |r| {
                    var cache = try complete.SchemaCache.fromResult(app.gpa, r.result);
                    errdefer cache.deinit();
                    if (job.outcomes.items.len > 1) switch (job.outcomes.items[1]) {
                        .result => |definitions| try cache.addDefinitions(definitions.result),
                        .failed => |msg| try app.transcript.addMessage(.warn, "could not load /def names: {s}", .{msg}),
                        .canceled => {},
                    };
                    app.closePopup();
                    if (app.cache) |*old| old.deinit();
                    app.cache = cache;
                },
                .failed => |msg| try app.transcript.addMessage(.warn, "could not load table names for completion: {s}", .{msg}),
                .canceled => {},
            }
        },
    }
}

fn countFromOutcome(outcome: Outcome) ?u64 {
    const r = switch (outcome) {
        .result => |value| value.result,
        else => return null,
    };
    if (r.rows.len != 1 or r.rows[0].len == 0) return null;
    const value = r.rows[0][0] orelse return null;
    return std.fmt.parseInt(u64, value, 10) catch null;
}

/// Adds results with titles; secondary empty results are skipped.
fn showOutcomes(app: *App, job: *Job, titles: []const []const u8, show_empty_first: bool, transcript: *Transcript) !void {
    for (job.outcomes.items, 0..) |*o, i| {
        const title = if (i < titles.len) titles[i] else null;
        switch (o.*) {
            .result => |r| {
                if (r.result.rows.len == 0) {
                    if (i == 0 and show_empty_first) try transcript.addMessage(.dim, "no {s}", .{std.ascii.lowerString(try app.frame_arena.allocator().alloc(u8, title.?.len), title.?)});
                    if (i == 0 and !show_empty_first) try transcript.addMessage(.dim, "table not found or has no columns", .{});
                    continue;
                }
                const res = &o.result.result;
                res.status = try countNoun(res.arena.allocator(), res.rows.len, title orelse "rows");
                try transcript.add(.{ .result = .{ .result = res.*, .elapsed_ms = r.ms, .title = title, .expanded = job.kind == .browse_describe } });
                o.* = .canceled;
            },
            .failed => |msg| try transcript.addMessage(.err, "{s}", .{msg}),
            .canceled => try transcript.addMessage(.warn, "canceled", .{}),
        }
    }
}

/// "3 tables", "1 table", "2 indexes", "1 index".
fn countNoun(a: Allocator, n: usize, plural_title: []const u8) Allocator.Error![]const u8 {
    const lower = try std.ascii.allocLowerString(a, plural_title);
    var noun: []const u8 = lower;
    if (n == 1) {
        if (std.mem.endsWith(u8, lower, "xes")) noun = lower[0 .. lower.len - 2] else if (std.mem.endsWith(u8, lower, "s")) noun = lower[0 .. lower.len - 1];
    }
    return std.fmt.allocPrint(a, "{d} {s}", .{ n, noun });
}

fn statementTitle(a: Allocator, sql: []const u8) ![]const u8 {
    const one = try render.singleLine(a, sql);
    const fit = render.fitWidth(one, 70);
    if (fit.text.len == one.len) return one;
    return std.mem.concat(a, u8, &.{ fit.text, "…" });
}

fn isDdl(sql: []const u8) bool {
    var it: lexer.Iterator = .init(sql);
    while (it.next()) |t| {
        if (t.tag == .whitespace or t.tag == .comment) continue;
        const w = t.text(sql);
        for ([_][]const u8{ "create", "alter", "drop", "rename" }) |k| if (std.ascii.eqlIgnoreCase(w, k)) return true;
        return false;
    }
    return false;
}

fn startList(app: *App, obj: schema.Object) !void {
    const kind = app.conn.?.kind;
    const sql = schema.listSql(kind, obj) orelse return app.transcript.addMessage(.dim, "{s}", .{schema.unsupportedReason(kind, obj)});
    const job = try app.newJob(.{ .list = obj });
    errdefer if (app.job != job) app.destroyJob(job);
    job.sqls = try job.arena.allocator().dupe([]const u8, &.{sql});
    try app.startJob(job);
}

fn closeTableDescription(app: *App) void {
    if (app.table_description) |*description| description.deinit();
    app.table_description = null;
}

fn startDescribe(app: *App, table: []const u8, from_browse: bool) !void {
    const job = try app.newJob(.{ .describe = undefined });
    errdefer if (app.job != job) app.destroyJob(job);
    const a = job.arena.allocator();
    job.kind = if (from_browse) .browse_describe else .{ .describe = try a.dupe(u8, table) };
    job.sqls = try schema.describeSql(a, app.conn.?.kind, table);
    job.stop_on_error = true;
    if (from_browse) app.table_description = .init(app.gpa);
    errdefer if (from_browse) app.closeTableDescription();
    try app.startJob(job);
}

fn startDefinition(app: *App, name: []const u8) !void {
    const job = try app.newJob(.{ .definition = undefined });
    errdefer if (app.job != job) app.destroyJob(job);
    const a = job.arena.allocator();
    const sql = try schema.definitionSql(a, app.conn.?.kind, name);
    job.kind = .{ .definition = try a.dupe(u8, name) };
    job.sqls = try a.dupe([]const u8, &.{sql});
    try app.startJob(job);
}

fn startDefinitionSql(app: *App, name: []const u8, sql: []const u8) !void {
    const job = try app.newJob(.{ .definition = undefined });
    errdefer if (app.job != job) app.destroyJob(job);
    const a = job.arena.allocator();
    job.kind = .{ .definition = try a.dupe(u8, name) };
    job.sqls = try a.dupe([]const u8, &.{try a.dupe(u8, sql)});
    try app.startJob(job);
}

fn objectColumn(result: db.Result, row: []const ?[]const u8, name: []const u8) []const u8 {
    for (result.columns, 0..) |column, i| {
        if (std.ascii.eqlIgnoreCase(column, name)) return row[i] orelse "";
    }
    return "";
}

fn formatTypeValues(a: Allocator, dialect: conninfo.Kind, label: []const u8, type_name: []const u8, raw: []const u8) Allocator.Error![]const u8 {
    var values = raw;
    if (dialect == .clickhouse) {
        for ([_][]const u8{ "Enum8(", "Enum16(", "Enum(" }) |prefix| {
            if (std.mem.indexOf(u8, raw, prefix)) |pos| {
                values = raw[pos + prefix.len ..];
                break;
            }
        }
    }
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{s} {s}\n", .{ type_name, label });
    var start: usize = 0;
    var i: usize = 0;
    var depth: usize = 0;
    var quote: u8 = 0;
    var count: usize = 0;
    scan: while (i < values.len) : (i += 1) {
        const c = values[i];
        if (quote != 0) {
            if (c == '\\' and i + 1 < values.len) {
                i += 1;
            } else if (c == quote) {
                if (i + 1 < values.len and values[i + 1] == quote) i += 1 else quote = 0;
            }
            continue;
        }
        switch (c) {
            '\'', '"' => quote = c,
            '(' => depth += 1,
            ')' => {
                if (depth == 0 and dialect == .clickhouse) break :scan;
                depth -|= 1;
            },
            ',' => if (depth == 0) {
                const item = std.mem.trim(u8, values[start..i], " \t\r\n");
                if (item.len > 0) {
                    count += 1;
                    try out.print(a, "  {d}. {s}\n", .{ count, item });
                }
                start = i + 1;
            },
            else => {},
        }
    }
    const last = std.mem.trim(u8, values[start..i], " \t\r\n");
    if (last.len > 0) {
        count += 1;
        try out.print(a, "  {d}. {s}\n", .{ count, last });
    }
    if (count == 0) try out.appendSlice(a, "  (no values available)");
    return out.toOwnedSlice(a);
}

test "custom type values are listed without splitting quoted commas" {
    const a = std.testing.allocator;
    const pg = try formatTypeValues(a, .postgres, "public.mood", "enum", "'happy, calm', 'sad', 'it''s fine'");
    defer a.free(pg);
    try std.testing.expectEqualStrings("enum public.mood\n  1. 'happy, calm'\n  2. 'sad'\n  3. 'it''s fine'\n", pg);
    const mysql = try formatTypeValues(a, .mysql, "orders.status", "enum", "'new, open','done'");
    defer a.free(mysql);
    try std.testing.expectEqualStrings("enum orders.status\n  1. 'new, open'\n  2. 'done'\n", mysql);
    const ch = try formatTypeValues(a, .clickhouse, "events.state", "type", "LowCardinality(Enum8('new' = 1, 'in, progress' = 2))");
    defer a.free(ch);
    try std.testing.expectEqualStrings("type events.state\n  1. 'new' = 1\n  2. 'in, progress' = 2\n", ch);
    const domain = try formatTypeValues(a, .postgres, "public.price", "domain", "numeric(10, 2) CHECK (VALUE > 0)");
    defer a.free(domain);
    try std.testing.expectEqualStrings("domain public.price\n  1. numeric(10, 2) CHECK (VALUE > 0)\n", domain);
}

fn openObjectPicker(app: *App, obj: schema.Object, result: db.Result) !void {
    const a = app.frame_arena.allocator();
    const kind = app.conn.?.kind;
    var items: std.ArrayList(Picker.Item) = .empty;
    for (result.rows) |row| {
        const name = objectColumn(result, row, "name");
        const namespace = objectColumn(result, row, "schema");
        const table = objectColumn(result, row, "table");
        const label = if (obj == .types and name.len == 0)
            try std.fmt.allocPrint(a, "{s}.{s}", .{ table, objectColumn(result, row, "column") })
        else if (obj == .triggers)
            name
        else if (kind == .postgres)
            try std.fmt.allocPrint(a, "{s}.{s}", .{ namespace, name })
        else
            name;
        const detail = if (obj == .triggers) blk: {
            const table_name = if (namespace.len > 0) try std.fmt.allocPrint(a, "{s}.{s}", .{ namespace, table }) else table;
            const event = objectColumn(result, row, "event");
            const status = objectColumn(result, row, "status");
            break :blk try std.fmt.allocPrint(a, "{s}{s}{s}{s}{s}", .{
                table_name,
                if (event.len > 0) " · " else "",
                event,
                if (status.len > 0) " · " else "",
                status,
            });
        } else if (obj == .functions) objectColumn(result, row, "arguments") else objectColumn(result, row, "kind");
        const value = if (obj == .tables)
            ""
        else if (obj == .types)
            try formatTypeValues(a, kind, label, if (detail.len > 0) detail else "type", if (objectColumn(result, row, "values").len > 0) objectColumn(result, row, "values") else objectColumn(result, row, "type"))
        else if (kind == .postgres)
            try schema.definitionSqlForOid(a, obj, objectColumn(result, row, "oid"))
        else
            try schema.definitionSqlForObject(a, kind, obj, try schema.quoteIdent(a, kind, name), objectColumn(result, row, "kind"));
        try items.append(a, .{ .label = label, .detail = detail, .value = value });
    }
    app.setPicker(try Picker.init(app.gpa, if (obj == .tables) .browse else if (obj == .types) .type_value else .definition, obj.title(), items.items, false));
}

test "schema pickers select the requested object" {
    const a = std.testing.allocator;
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = undefined,
        .cfg = .{ .path = "", .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
    };
    defer {
        if (app.picker) |p| p.deinit();
        app.editor.deinit();
        app.transcript.deinit();
        app.conn_arena.deinit();
        app.popup_arena.deinit();
        app.frame_arena.deinit();
    }
    app.conn = .{ .ptr = undefined, .vtable = undefined, .kind = .sqlite };

    const table_rows = [_][]const ?[]const u8{ &.{ "users", "table" }, &.{ "orders", "table" } };
    const tables: db.Result = .{ .arena = .init(a), .columns = &.{ "name", "kind" }, .rows = &table_rows };
    try app.openObjectPicker(.tables, tables);
    var p = app.picker.?;
    try std.testing.expectEqual(Picker.Purpose.browse, p.purpose);
    _ = try p.handleKey(.{ .codepoint = 'o', .text = "o" });
    const table_choice = try p.handleKey(.{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqual(@as(usize, 1), table_choice.choose);
    try std.testing.expectEqualStrings("orders", p.items[table_choice.choose].label);
    app.closePicker();

    const view_rows = [_][]const ?[]const u8{&.{"sales.recent_orders"}};
    const views: db.Result = .{ .arena = .init(a), .columns = &.{"name"}, .rows = &view_rows };
    try app.openObjectPicker(.views, views);
    p = app.picker.?;
    try std.testing.expectEqual(Picker.Purpose.definition, p.purpose);
    try std.testing.expect(std.mem.indexOf(u8, p.items[0].value, "type = 'view'") != null);
    try std.testing.expect(std.mem.indexOf(u8, p.items[0].value, "name = 'sales.recent_orders'") != null);
    app.closePicker();

    const trigger_rows = [_][]const ?[]const u8{&.{ "orders", "audit_orders" }};
    const triggers: db.Result = .{ .arena = .init(a), .columns = &.{ "table", "name" }, .rows = &trigger_rows };
    try app.openObjectPicker(.triggers, triggers);
    p = app.picker.?;
    try std.testing.expect(std.mem.indexOf(u8, p.items[0].value, "type = 'trigger'") != null);
    try std.testing.expectEqualStrings("audit_orders", p.items[0].label);
    try std.testing.expectEqualStrings("orders", p.items[0].detail);
    _ = try p.handleKey(.{ .codepoint = 0, .text = "orders" });
    try std.testing.expectEqual(@as(usize, 1), p.matches.items.len);
    app.closePicker();

    app.conn.?.kind = .mysql;
    const type_rows = [_][]const ?[]const u8{&.{ "orders", "status", "enum", "'new','done'" }};
    const types: db.Result = .{ .arena = .init(a), .columns = &.{ "table", "column", "kind", "values" }, .rows = &type_rows };
    try app.openObjectPicker(.types, types);
    p = app.picker.?;
    try std.testing.expectEqual(Picker.Purpose.type_value, p.purpose);
    try std.testing.expectEqualStrings("enum orders.status\n  1. 'new'\n  2. 'done'\n", p.items[0].value);
    app.closePicker();

    app.conn.?.kind = .postgres;
    const pg_trigger_rows = [_][]const ?[]const u8{
        &.{ "public", "orders", "audit", "AFTER INSERT", "enabled", "201" },
        &.{ "public", "users", "audit", "BEFORE UPDATE", "disabled", "202" },
    };
    const pg_triggers: db.Result = .{ .arena = .init(a), .columns = &.{ "schema", "table", "name", "event", "status", "oid" }, .rows = &pg_trigger_rows };
    try app.openObjectPicker(.triggers, pg_triggers);
    p = app.picker.?;
    try std.testing.expectEqualStrings("audit", p.items[0].label);
    try std.testing.expectEqualStrings("public.orders · AFTER INSERT · enabled", p.items[0].detail);
    _ = try p.handleKey(.{ .codepoint = 0, .text = "users" });
    const trigger_choice = try p.handleKey(.{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqual(@as(usize, 1), trigger_choice.choose);
    try std.testing.expect(std.mem.indexOf(u8, p.items[trigger_choice.choose].value, "t.oid = 202") != null);
    try std.testing.expect(std.mem.indexOf(u8, p.items[trigger_choice.choose].value, "pg_get_functiondef(t.tgfoid)") != null);
    app.closePicker();

    const function_rows = [_][]const ?[]const u8{ &.{ "public", "calculate", "integer", "101" }, &.{ "public", "calculate", "text", "102" } };
    const functions: db.Result = .{ .arena = .init(a), .columns = &.{ "schema", "name", "arguments", "oid" }, .rows = &function_rows };
    try app.openObjectPicker(.functions, functions);
    p = app.picker.?;
    try std.testing.expectEqual(@as(usize, 2), p.items.len);
    try std.testing.expect(std.mem.indexOf(u8, p.items[0].value, "p.oid = 101") != null);
    try std.testing.expect(std.mem.indexOf(u8, p.items[1].value, "p.oid = 102") != null);
}

test "choosing a table opens its SQLite browse view" {
    const a = std.testing.allocator;
    var err: db.ErrorText = .{};
    defer err.deinit(a);
    const conn = try @import("../db/sqlite.zig").connect(a, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = undefined,
        .cfg = .{ .path = "", .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
        .conn = conn,
        .conn_name = "test",
        .conn_params = .{ .kind = .sqlite, .database = ":memory:" },
    };
    defer app.deinit();
    app.loop = .init(app.io, &app.tty, &app.vx);
    var setup = try conn.query(a, "create table teams(id integer primary key); create table people(id integer primary key, name text, email text unique, team_id integer references teams(id)); insert into people values (1, 'Alice', 'a@example.com', null), (2, 'Bob', 'b@example.com', null);");
    setup.deinit();
    var listed = try conn.query(a, schema.listSql(.sqlite, .tables).?);
    defer listed.deinit();
    try app.openObjectPicker(.tables, listed);
    try app.handlePickerKey(.{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(app.picker == null);
    try std.testing.expect(app.job != null);
    try app.handleEvent(try app.loop.nextEvent());
    try std.testing.expectEqual(Mode.table, app.mode);
    try std.testing.expectEqualStrings("people", app.table_view.?.browse.?.table);
    try std.testing.expectEqualStrings("Alice", app.table_view.?.result.rows[0][1].?);
    try std.testing.expectEqualStrings("id", app.table_view.?.primary_key.items[0]);
    try std.testing.expectEqualStrings("email", app.table_view.?.unique_keys.items[0]);
    const tv = app.table_view.?;
    _ = try tv.handleKey(.{ .codepoint = '/' });
    try tv.filter_editor.setText("id > 0");
    _ = try tv.handleKey(.{ .codepoint = vaxis.Key.enter });
    _ = try tv.handleKey(.{ .codepoint = 's' });
    tv.col = 2;
    _ = try tv.handleKey(.{ .codepoint = 'x' });
    tv.row = 1;
    tv.top = 1;
    tv.col = 1;
    const history_len = app.transcript.entries.items.len;
    try app.handleKey(.{ .codepoint = 'w' });
    try std.testing.expect(app.table_description != null);
    while (app.job != null) try app.handleEvent(try app.loop.nextEvent());
    const entries = app.table_description.?.entries.items;
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expectEqualStrings("Columns", entries[0].content.result.title.?);
    try std.testing.expectEqualStrings("PK", entries[0].content.result.result.rows[0][4].?);
    try std.testing.expectEqualStrings("Indexes", entries[1].content.result.title.?);
    try std.testing.expectEqualStrings("email", entries[1].content.result.result.rows[0][2].?);
    try std.testing.expectEqualStrings("Constraints", entries[2].content.result.title.?);
    try std.testing.expectEqualStrings("teams(id)", entries[2].content.result.result.rows[0][1].?);
    {
        var env: std.process.Environ.Map = .init(a);
        defer env.deinit();
        var output: [4096]u8 = undefined;
        var writer: Io.Writer = .fixed(&output);
        app.vx = try vaxis.init(app.io, a, &env, .{});
        defer app.vx.deinit(a, &writer);
        for ([_]u16{ 120, 32 }) |width| {
            try app.vx.resize(a, &writer, .{ .cols = width, .rows = 24, .x_pixel = 0, .y_pixel = 0 });
            app.table_description.?.scroll = std.math.maxInt(usize);
            try app.draw();
            const win = app.vx.window();
            try std.testing.expectEqualStrings("S", win.readCell(1, 0).?.char.grapheme);
            try std.testing.expectEqualStrings("C", win.readCell(2, 1).?.char.grapheme);
            try std.testing.expectEqual(@as(u16, 22), app.table_description_height);
        }
    }
    app.table_description.?.total_lines = 100;
    app.table_description.?.scroll = 0;
    app.table_description_height = 20;
    try app.handleKey(.{ .codepoint = vaxis.Key.up });
    try std.testing.expectEqual(@as(usize, 1), app.table_description.?.scroll);
    try app.handleMouse(.{ .button = .wheel_up, .type = .press, .col = 0, .row = 0, .mods = .{} });
    try std.testing.expectEqual(@as(usize, 4), app.table_description.?.scroll);
    try app.handleKey(.{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(app.table_description == null);
    try std.testing.expect(app.table_view.? == tv);
    try std.testing.expectEqual(Mode.table, app.mode);
    try std.testing.expectEqualStrings("id > 0", tv.browse.?.filter);
    try std.testing.expectEqualStrings("id", tv.browse.?.order.?.column);
    try std.testing.expectEqual(@as(usize, 1), tv.row);
    try std.testing.expectEqual(@as(usize, 1), tv.top);
    try std.testing.expectEqual(@as(usize, 1), tv.col);
    try std.testing.expect(tv.hidden.items[2]);
    try std.testing.expectEqualStrings("Bob", tv.result.rows[tv.row][1].?);
    var update = try conn.query(a, "update people set name = 'Robert' where id = 2");
    update.deinit();
    tv.browse.?.total = 2;
    try app.handleKey(.{ .codepoint = vaxis.Key.f5 });
    while (app.job != null) try app.handleEvent(try app.loop.nextEvent());
    try std.testing.expectEqualStrings("Robert", tv.result.rows[1][1].?);
    try std.testing.expect(tv.browse.?.total == null);
    try std.testing.expectEqualStrings("id > 0", tv.browse.?.filter);
    try std.testing.expectEqualStrings("id", tv.browse.?.order.?.column);
    try app.handleKey(.{ .codepoint = 'w' });
    try app.handleKey(.{ .codepoint = vaxis.Key.escape });
    while (app.job != null) try app.handleEvent(try app.loop.nextEvent());
    try std.testing.expect(app.table_description == null);
    try std.testing.expect(app.table_view.? == tv);
    try std.testing.expectEqual(history_len, app.transcript.entries.items.len);
    app.mode = .console;
    try app.startDescribe("people", false);
    while (app.job != null) try app.handleEvent(try app.loop.nextEvent());
    try std.testing.expectEqual(history_len + 3, app.transcript.entries.items.len);
}

fn startBrowse(app: *App, table: []const u8, filter: []const u8) !void {
    if (try app.filterViolation(filter)) |word| return app.transcript.addMessage(.err, "browse filters may only read ('{s}' was refused)", .{word});
    const job = try app.newJob(.{ .browse_open = undefined });
    errdefer if (app.job != job) app.destroyJob(job);
    const a = job.arena.allocator();
    const kind = app.conn.?.kind;
    const params = app.conn_params.?;
    // Connections from the config are shown by their name ([connections.core_dev]
    // -> "core_dev"); ad-hoc URLs/paths fall back to the database name.
    const database = if (app.cfg.find(app.conn_name) != null) app.conn_name else databaseLabel(params, app.conn_name);
    const b: TableView.Browse = .{
        .table = try a.dupe(u8, table),
        .database = try a.dupe(u8, database),
        .database_color = app.conn_color,
        .filter = try a.dupe(u8, filter),
        .kind = kind,
        .access = if (params.access == .full) app.conn.?.access else params.access,
    };
    job.kind = .{ .browse_open = b };
    job.sqls = try a.dupe([]const u8, &.{
        try schema.browseSql(a, kind, b.table, b.filter, null, b.page_size, 0),
        try schema.primaryKeySql(a, kind, b.table),
        (try schema.foreignKeySql(a, kind, b.table)) orelse "select 1 where 0",
        try schema.uniqueKeySql(a, kind, b.table),
    });
    job.stop_on_error = false;
    try app.startJob(job);
}

test "browse edits cells from the grid and full value with full access only" {
    const a = std.testing.allocator;
    var err: db.ErrorText = .{};
    defer err.deinit(a);
    const conn = try @import("../db/sqlite.zig").connect(a, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = undefined,
        .cfg = .{ .path = "", .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
        .conn = conn,
        .conn_params = .{ .kind = .sqlite, .database = ":memory:" },
        .conn_name = "test",
    };
    defer app.deinit();
    app.loop = .init(app.io, &app.tty, &app.vx);
    var setup = try conn.query(a, "create table people(tenant text, id, name text, primary key(tenant,id)); insert into people values ('O''Brien', 1, 'Alice'), ('O''Brien', '1', 'Bob'), ('other', 1, 'Other');");
    setup.deinit();
    try app.startBrowse("people", "tenant = 'O''Brien'");
    while (app.job != null) try app.handleEvent(try app.loop.nextEvent());
    const tv = app.table_view.?;
    tv.col = 1;
    try app.handleKey(.{ .codepoint = 's' });
    while (app.job != null) try app.handleEvent(try app.loop.nextEvent());
    tv.col = 0;
    try app.handleKey(.{ .codepoint = 'x' }); // The hidden key remains part of the row identity.
    tv.col = 1;
    try app.handleKey(.{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(tv.detail);
    const copied = try tv.handleKey(.{ .codepoint = 'y' });
    try std.testing.expect(copied == .copy);
    try std.testing.expectEqualStrings("Alice", copied.copy);
    try app.handleKey(.{ .codepoint = 'e' });
    try std.testing.expect(tv.editing_cell);
    try std.testing.expectEqualStrings("Alice", tv.filter_editor.text());
    try app.handleKey(.{ .codepoint = 'u', .mods = .{ .ctrl = true } });
    const replacement = "O'Brien\\\n\t; DELETE FROM people; --";
    try app.handleEvent(.{ .paste = try a.dupe(u8, replacement) });
    {
        var screen = try vaxis.Screen.init(a, .{ .cols = 32, .rows = 12, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(a);
        const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 32, .height = 12, .screen = &screen };
        try tv.draw(win);
        try std.testing.expectEqualStrings("E", screen.readCell(2, 1).?.char.grapheme);
        try std.testing.expect(screen.cursor_vis);
        try std.testing.expectEqual(vaxis.Cell.CursorShape.beam, screen.cursor_shape);
    }
    try app.handleKey(.{ .codepoint = vaxis.Key.enter });
    while (app.job != null) try app.handleEvent(try app.loop.nextEvent());
    try std.testing.expectEqualStrings(replacement, tv.result.rows[0][2].?);
    try std.testing.expectEqualStrings("Bob", tv.result.rows[1][2].?);
    try std.testing.expect(tv.hidden.items[0]);
    try std.testing.expectEqualStrings("tenant = 'O''Brien'", tv.browse.?.filter);
    try app.handleKey(.{ .codepoint = vaxis.Key.f2 });
    try app.handleKey(.{ .codepoint = 'n', .mods = .{ .ctrl = true } });
    try app.handleKey(.{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(!tv.editing_cell);
    try std.testing.expect(app.job == null);
    try std.testing.expectEqualStrings(replacement, tv.result.rows[0][2].?);
    try app.handleKey(.{ .codepoint = vaxis.Key.f2 });
    try app.handleKey(.{ .codepoint = 'n', .mods = .{ .ctrl = true } });
    try app.handleKey(.{ .codepoint = vaxis.Key.enter });
    while (app.job != null) try app.handleEvent(try app.loop.nextEvent());
    try std.testing.expect(tv.result.rows[0][2] == null);
    try app.handleKey(.{ .codepoint = vaxis.Key.f2 });
    try std.testing.expect(tv.cell_null);
    try app.handleKey(.{ .codepoint = 'n', .mods = .{ .ctrl = true } });
    try app.handleKey(.{ .codepoint = vaxis.Key.enter });
    while (app.job != null) try app.handleEvent(try app.loop.nextEvent());
    try std.testing.expectEqualStrings("", tv.result.rows[0][2].?);

    // Recheck the live access mode even if it changed after the editor opened.
    try app.handleKey(.{ .codepoint = vaxis.Key.f2 });
    try tv.filter_editor.setText("refused");
    app.conn_params.?.access = .read_only;
    try app.handleKey(.{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(app.job == null);
    try std.testing.expectEqualStrings("cell editing requires full access", tv.notice.?);

    for ([_]conninfo.Access{ .read_only, .read_delete }) |access| {
        tv.browse.?.access = access;
        app.conn_params.?.access = access;
        try app.handleKey(.{ .codepoint = vaxis.Key.f2 });
        try std.testing.expect(!tv.editing_cell);
        try app.handleKey(.{ .codepoint = vaxis.Key.enter });
        try app.handleKey(.{ .codepoint = 'e' });
        try std.testing.expect(!tv.editing_cell);
        try std.testing.expect(app.job == null);
        try std.testing.expectEqualStrings("cell editing requires full access", tv.notice.?);
        try app.handleKey(.{ .codepoint = vaxis.Key.escape });
    }
    var check = try conn.query(a, "select name from people where tenant = 'other'");
    defer check.deinit();
    try std.testing.expectEqualStrings("Other", check.rows[0][0].?);
    var unchanged = try conn.query(a, "select name from people where tenant = 'O''Brien' and typeof(id) = 'integer'");
    defer unchanged.deinit();
    try std.testing.expectEqualStrings("", unchanged.rows[0][0].?);
}

test "browse follows a composite foreign key from either key column" {
    const a = std.testing.allocator;
    var err: db.ErrorText = .{};
    defer err.deinit(a);
    const conn = try @import("../db/sqlite.zig").connect(a, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = undefined,
        .cfg = .{ .path = "", .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
        .conn = conn,
        .conn_params = .{ .kind = .sqlite, .database = ":memory:" },
        .conn_name = "test",
    };
    defer app.deinit();
    app.loop = .init(app.io, &app.tty, &app.vx);
    // Same `id` under two tenants: only the full (tenant, id) pair identifies the parent.
    var setup = try conn.query(a,
        \\create table parent(tenant text, id text, label text, primary key(tenant, id));
        \\insert into parent values ('a', 'O''Brien', 'Alice'), ('b', 'O''Brien', 'Bob');
        \\create table child(n integer primary key, tenant text, parent_id text, foreign key(tenant, parent_id) references parent(tenant, id));
        \\insert into child values (1, 'b', 'O''Brien'), (2, 'b', null);
        \\pragma foreign_keys = off;
        \\insert into child values (3, 'missing', 'O''Brien');
    );
    setup.deinit();
    try app.startBrowse("child", "");
    while (app.job != null) try app.handleEvent(try app.loop.nextEvent());
    const tv = app.table_view.?;
    try std.testing.expectEqual(@as(usize, 2), tv.foreign_keys.items.len);

    // `f` works on each column of the key and resolves the same parent row.
    for ([_]usize{ 1, 2 }) |col| {
        tv.row = 0;
        tv.col = col;
        try app.handleKey(.{ .codepoint = 'f' });
        while (app.job != null) try app.handleEvent(try app.loop.nextEvent());
        try std.testing.expectEqualStrings("parent", tv.fk_target.?);
        try std.testing.expectEqualStrings("Bob", tv.fk_result.?.rows[0][2].?);
        try app.handleKey(.{ .codepoint = 'f' });
        try std.testing.expect(tv.fk_result == null);
    }

    // A NULL component does not start a lookup.
    tv.row = 1;
    tv.col = 1;
    try app.handleKey(.{ .codepoint = 'f' });
    try std.testing.expect(app.job == null);
    try std.testing.expectEqualStrings("foreign key is NULL", tv.notice.?);

    // A dangling reference reports a missing row instead of opening a preview.
    tv.row = 2;
    try app.handleKey(.{ .codepoint = 'f' });
    while (app.job != null) try app.handleEvent(try app.loop.nextEvent());
    try std.testing.expect(tv.fk_result == null);
    try std.testing.expectEqualStrings("referenced row not found", tv.notice.?);
}

fn databaseLabel(params: conninfo.Params, connection_name: []const u8) []const u8 {
    if (params.kind == .sqlite) return std.fs.path.basename(params.database);
    if (params.database.len > 0) return params.database;
    if (params.kind == .postgres and params.user.len > 0) return params.user;
    if (params.kind == .postgres) return "postgres";
    return connection_name;
}

test "database label follows driver defaults" {
    try std.testing.expectEqualStrings("app", databaseLabel(.{ .kind = .postgres, .database = "app" }, "local"));
    try std.testing.expectEqualStrings("alice", databaseLabel(.{ .kind = .postgres, .user = "alice" }, "local"));
    try std.testing.expectEqualStrings("notes.db", databaseLabel(.{ .kind = .sqlite, .database = "/tmp/notes.db" }, "notes"));
    try std.testing.expectEqualStrings("shop", databaseLabel(.{ .kind = .mysql }, "shop"));
}

fn startBrowseReload(app: *App) !void {
    const tv = app.table_view orelse return;
    const b = tv.browse orelse return;
    errdefer tv.revertPendingBrowse();
    if (try app.filterViolation(b.filter) != null) {
        tv.revertPendingBrowse();
        tv.notice = "browse filters may only read";
        return;
    }
    const job = try app.newJob(.browse_reload);
    errdefer if (app.job != job) app.destroyJob(job);
    const a = job.arena.allocator();
    const kind = app.conn.?.kind;
    job.sqls = try a.dupe([]const u8, &.{try schema.browseSql(a, kind, b.table, b.filter, b.order, b.page_size, b.offset)});
    try app.startJob(job);
}

fn startBrowseCount(app: *App) !void {
    const tv = app.table_view orelse return;
    const b = tv.browse orelse return;
    if (try app.filterViolation(b.filter) != null) {
        tv.notice = "browse filters may only read";
        return;
    }
    const job = try app.newJob(.browse_count);
    errdefer if (app.job != job) app.destroyJob(job);
    const a = job.arena.allocator();
    job.sqls = try a.dupe([]const u8, &.{try schema.countSql(a, b.kind, b.table, b.filter)});
    try app.startJob(job);
}

fn startCacheLoad(app: *App, announce: bool) !void {
    const conn = app.conn orelse return;
    if (app.job != null) return;
    const job = try app.newJob(.cache);
    errdefer if (app.job != job) app.destroyJob(job);
    job.sqls = try job.arena.allocator().dupe([]const u8, &.{ schema.completionSql(conn.kind), schema.definitionCompletionSql(conn.kind) });
    try app.startJob(job);
    if (announce) try app.transcript.addMessage(.dim, "reloading schema names…", .{});
}

fn startConnect(app: *App, name: []const u8, params: conninfo.Params) !void {
    if (app.job != null) return app.transcript.addMessage(.warn, "busy — wait for the running query", .{});
    const job = try app.newJob(.{ .connect = undefined });
    errdefer if (app.job != job) app.destroyJob(job);
    const a = job.arena.allocator();
    var p = params;
    conninfo.passwordFromEnv(&p, app.env);
    p.host = try a.dupe(u8, p.host);
    p.user = try a.dupe(u8, p.user);
    p.password = try a.dupe(u8, p.password);
    p.database = try a.dupe(u8, p.database);
    job.kind = .{ .connect = .{ .name = try a.dupe(u8, name), .params = p } };
    try app.startJob(job);
}

// ───────────────────────────── drawing ─────────────────────────────

fn transcriptHeight(app: *App) u16 {
    const win = app.vx.window();
    return win.height -| (app.inputHeight(win.width) + 2 + 1);
}

fn inputHeight(app: *App, width: u16) u16 {
    _ = width;
    const lines = app.editor.lineCount();
    return @intCast(@min(@max(lines, 1), 12));
}

fn draw(app: *App) !void {
    _ = app.frame_arena.reset(.{ .retain_with_limit = render.scratch_limit });
    const a = app.frame_arena.allocator();
    const win = app.vx.window();
    win.clear();
    win.hideCursor();
    win.setCursorShape(.default);
    if (win.width < 20 or win.height < 8) {
        _ = win.printSegment(.{ .text = "terminal too small" }, .{});
        return;
    }

    if (app.mode == .config) {
        _ = win.print(&.{.{ .text = try app.tmpPrint(" Config: {s}", .{app.cfg.path}), .style = theme.accent_bold }}, .{ .wrap = .none });
        const body = win.child(.{ .y_off = 1, .height = win.height - 3 });
        var box = body;
        const edit = &app.config_edit.?;
        if (edit.show_help) {
            const side = win.width >= 110;
            const help_width: u16 = if (side) 55 else win.width;
            const help_height: u16 = if (side) body.height else @min(10, body.height - 2);
            const panel = body.child(.{
                .x_off = if (side) @intCast(win.width - help_width) else 0,
                .y_off = if (side) 0 else @intCast(body.height - help_height),
                .width = help_width,
                .height = help_height,
                .border = .{ .where = if (side) .left else .top, .style = theme.border },
            });
            const help = panel.child(.{ .x_off = 1, .width = panel.width -| 2 });
            box = body.child(.{
                .width = if (side) body.width - help_width - 1 else body.width,
                .height = if (side) body.height else body.height - help_height - 1,
            });
            edit.help_top = @min(edit.help_top, config_help.len - 1);
            _ = help.print(&.{.{ .text = "Parameters · PgUp/PgDn · F1 hide", .style = theme.accent_bold }}, .{ .wrap = .none });
            var help_row: u16 = 1;
            var shown: usize = 0;
            for (config_help[edit.help_top..]) |line| {
                if (help_row >= help.height) break;
                const result = help.print(&.{.{ .text = line, .style = theme.dim }}, .{ .row_offset = help_row, .wrap = .word });
                shown += 1;
                if (result.overflow) break;
                help_row = result.row + 1;
            }
            edit.help_page_size = @max(1, shown -| 1);
        }
        const cursor = app.drawInput(box);
        if (app.popup) |*p| try app.drawPopup(a, box, p, cursor.row, cursor.col);
        box.showCursor(cursor.col, cursor.row);
        box.setCursorShape(.beam);
        if (app.config_edit.?.message) |message| {
            _ = win.print(&.{.{ .text = message, .style = theme.warn }}, .{ .row_offset = win.height - 2, .wrap = .none });
        }
        _ = win.print(&.{.{ .text = " ctrl+s save · esc cancel · tab complete · F1 parameters", .style = theme.dim }}, .{ .row_offset = win.height - 1, .wrap = .none });
        return;
    }

    if (app.mode == .table) {
        if (app.table_view) |tv| {
            if (app.table_description) |*description| {
                const body = win.child(.{ .y_off = @min(1, win.height), .height = win.height -| 2 });
                app.table_description_height = body.height;
                try description.draw(body);
                _ = win.printSegment(.{ .text = try std.fmt.allocPrint(a, " Schema · {s}", .{tv.browse.?.table}), .style = theme.accent_bold }, .{ .wrap = .none });
                _ = win.printSegment(.{ .text = " ↑↓ scroll · PgUp/PgDn · esc back to browse", .style = theme.dim }, .{ .row_offset = win.height -| 1, .wrap = .none });
                win.hideCursor();
            } else try tv.draw(win);
            if (app.job != null) {
                const msg = try std.fmt.allocPrint(a, " {s} loading… ", .{spinnerFrame(app.spinner)});
                _ = win.print(&.{.{ .text = msg, .style = theme.accent_bold }}, .{ .row_offset = 0, .col_offset = win.width -| @as(u16, @intCast(render.displayWidth(msg) + 1)), .wrap = .none });
            }
            return;
        }
    }

    const input_h = app.inputHeight(win.width);
    const box_h = input_h + 2;
    const footer_h: u16 = 1;
    const status_h: u16 = if (app.job != null) 1 else 0;
    const trans_h = win.height -| (box_h + footer_h + status_h);

    const trans_win = win.child(.{ .x_off = 0, .y_off = 0, .width = win.width, .height = trans_h });
    try app.transcript.draw(trans_win);

    if (app.job) |job| {
        const elapsed = job.started.untilNow(app.io, .awake).toMilliseconds();
        const what: []const u8 = switch (job.kind) {
            .connect => "Connecting",
            .cache => "Loading schema",
            else => "Running",
        };
        const msg = try std.fmt.allocPrint(a, "{s}… {d}.{d}s", .{ what, @divTrunc(elapsed, 1000), @divTrunc(@mod(elapsed, 1000), 100) });
        _ = win.print(&.{
            .{ .text = " " },
            .{ .text = spinnerFrame(app.spinner), .style = theme.accent_bold },
            .{ .text = " " },
            .{ .text = msg, .style = .{ .fg = theme.accent } },
            .{ .text = "  (ctrl+c to cancel)", .style = theme.dim },
        }, .{ .row_offset = trans_h, .wrap = .none });
    }

    const box = win.child(.{
        .x_off = 0,
        .y_off = @intCast(trans_h + status_h + 1),
        .width = win.width,
        .height = input_h,
    });
    const cursor = app.drawInput(box);

    try app.drawFooter(a, win.child(.{ .y_off = @intCast(win.height - footer_h), .height = footer_h }));

    if (app.popup) |*p| try app.drawPopup(a, win, p, @intCast(trans_h + status_h + 1), cursor.col);

    if (app.mode == .picker) {
        if (app.picker) |pk| try pk.draw(win, a);
    } else {
        box.showCursor(cursor.col, cursor.row);
        box.setCursorShape(.beam);
    }
}

fn spinnerFrame(i: usize) []const u8 {
    // WGL4 characters only, so every terminal font can draw the spinner.
    const frames = [_][]const u8{ "·", "•", "●", "•" };
    return frames[(i / 1) % frames.len];
}

const CursorPos = struct { col: u16, row: u16 };

/// Draws the editor contents with highlighting and soft wrapping. Returns the
/// cursor position relative to `box`.
fn drawInput(app: *App, box: vaxis.Window) CursorPos {
    const text = app.editor.text();
    const prompt_w: u16 = 3;
    const config_editor = app.mode == .config;
    const width = box.width -| (prompt_w + @as(u16, if (config_editor) 1 else 0));
    if (width == 0 or box.height == 0) return .{ .col = 0, .row = 0 };
    const continuation_indent = if (config_editor) @min(4, width - 1) else 0;

    // Lay out graphemes into rows.
    var row: usize = 0;
    var col: usize = 0;
    var cursor_pos: CursorPos = .{ .col = prompt_w, .row = 0 };
    var cursor_row: usize = 0;
    var found_cursor = false;
    var gi = vaxis.unicode.graphemeIterator(text);
    while (gi.next()) |g| {
        const s = g.bytes(text);
        if (std.mem.eql(u8, s, "\n")) {
            if (g.start == app.editor.cursor) {
                cursor_row = row;
                cursor_pos = .{ .col = @intCast(@min(col, width - 1) + prompt_w), .row = 0 };
                found_cursor = true;
            }
            row += 1;
            col = 0;
            continue;
        }
        const w = vaxis.gwidth.gwidth(s, .unicode);
        if (col + w > width) {
            row += 1;
            col = continuation_indent;
        }
        if (g.start == app.editor.cursor) {
            cursor_row = row;
            cursor_pos = .{ .col = @intCast(col + prompt_w), .row = 0 };
            found_cursor = true;
        }
        col += w;
    }
    if (!found_cursor) {
        if (col >= width) {
            row += 1;
            col = continuation_indent;
        }
        cursor_row = row;
        cursor_pos = .{ .col = @intCast(col + prompt_w), .row = 0 };
    }
    const total_rows = row + 1;
    const visible: usize = box.height;
    // scroll so the cursor row is visible
    var first: usize = 0;
    if (total_rows > visible) {
        first = @min(cursor_row -| (visible - 1), total_rows - visible);
        if (cursor_row < first) first = cursor_row;
    }

    // prompt
    const prompt_style: vaxis.Style = if (app.job == null) theme.accent_bold else theme.dim;
    if (first == 0) _ = box.print(&.{.{ .text = " > ", .style = prompt_style }}, .{ .row_offset = 0, .wrap = .none });

    row = 0;
    col = 0;
    var tokens: lexer.Iterator = .init(text);
    var token: ?lexer.Token = null;
    const command_end = if (std.mem.startsWith(u8, text, "/")) std.mem.indexOfAny(u8, text, " \t") orelse text.len else 0;
    gi = vaxis.unicode.graphemeIterator(text);
    while (gi.next()) |g| {
        if (row >= first + visible) break;
        const s = g.bytes(text);
        if (std.mem.eql(u8, s, "\n")) {
            row += 1;
            col = 0;
            continue;
        }
        const w = vaxis.gwidth.gwidth(s, .unicode);
        if (col + w > width) {
            row += 1;
            col = continuation_indent;
        }
        if (row >= first and row < first + visible) {
            var style: vaxis.Style = .{};
            if (!config_editor) {
                while (token == null or token.?.end <= g.start) {
                    token = tokens.next();
                    if (token == null) break;
                }
                if (token) |t| {
                    style = if (command_end > 0 and t.start <= command_end) theme.accent_bold else theme.sqlStyle(t.tag);
                }
            }
            box.writeCell(@intCast(col + prompt_w), @intCast(row - first), .{
                .char = .{ .grapheme = s, .width = @intCast(w) },
                .style = style,
            });
        }
        col += w;
    }

    if (text.len == 0 and app.mode != .config) {
        const placeholder: []const u8 = if (app.conn == null)
            "/connect to a database, or /help"
        else
            "SQL or /command — try /tables";
        _ = box.print(&.{.{ .text = placeholder, .style = theme.dim }}, .{ .row_offset = 0, .col_offset = prompt_w, .wrap = .none });
    }

    cursor_pos.row = @intCast(cursor_row - first);
    return cursor_pos;
}

fn drawFooter(app: *App, a: Allocator, win: vaxis.Window) !void {
    var left: std.ArrayList(Segment) = .empty;
    if (app.exit_armed) {
        try left.append(a, .{ .text = "  Press ctrl+c again to exit", .style = theme.warn });
    } else if (app.conn) |c| {
        var buf: [256]u8 = undefined;
        const desc = if (app.conn_params) |p| p.describe(&buf) else "";
        try left.append(a, .{ .text = "  ● ", .style = theme.ok });
        if (app.conn_name.len > 0) {
            try left.append(a, .{ .text = try std.fmt.allocPrint(a, " {s} ", .{app.conn_name}), .style = TableView.databaseBadgeStyle(app.conn_color) });
        }
        try left.append(a, .{ .text = try std.fmt.allocPrint(a, "  {s} {s}", .{ c.kind.label(), c.server_version }), .style = theme.plain });
        if (!std.mem.eql(u8, desc, app.conn_name)) try left.append(a, .{ .text = try std.fmt.allocPrint(a, " · {s}", .{desc}), .style = theme.plain });
        if (app.readOnly()) try left.append(a, .{ .text = " · read-only", .style = theme.warn });
        if (app.conn_params) |params| {
            if (params.access == .read_delete) try left.append(a, .{ .text = " · read + delete", .style = theme.warn });
            if (params.access == .full) try left.append(a, .{ .text = " · full", .style = theme.dim });
        }
    } else {
        try left.append(a, .{ .text = "  ○ not connected", .style = theme.dim });
    }
    _ = win.print(left.items, .{ .row_offset = 0, .wrap = .none });

    const hint = "/help ";
    const hw: u16 = @intCast(render.displayWidth(hint));
    var lw: usize = 0;
    for (left.items) |s| lw += render.displayWidth(s.text);
    if (lw + hw + 2 < win.width) {
        _ = win.print(&.{.{ .text = hint, .style = theme.dim }}, .{ .row_offset = 0, .col_offset = win.width - hw, .wrap = .none });
    }
}

/// Draws the completion list just above the input box.
fn drawPopup(app: *App, a: Allocator, win: vaxis.Window, p: *Popup, box_top: u16, cursor_col: u16) !void {
    const cands = p.completion.candidates;
    const below = app.mode == .config and box_top < @min(4, win.height / 2);
    const available = if (below) win.height -| (box_top + 1) else box_top;
    const max_visible: usize = @min(10, @as(usize, available));
    if (max_visible == 0) return;
    const visible = @min(cands.len, max_visible);
    if (p.selected < p.top) p.top = p.selected;
    if (p.selected >= p.top + visible) p.top = p.selected + 1 - visible;
    p.top = @min(p.top, cands.len -| visible);

    var label_w: usize = 0;
    var detail_w: usize = 0;
    for (cands[p.top .. p.top + visible]) |c| {
        label_w = @max(label_w, render.displayWidth(c.text));
        detail_w = @max(detail_w, render.displayWidth(c.detail));
    }
    label_w = @min(label_w, @min(40, win.width / 2));
    detail_w = @min(detail_w, win.width -| @as(u16, @intCast(label_w + 7)));
    const inner: usize = 2 + 2 + label_w + (if (detail_w > 0) detail_w + 2 else 0) + 1;
    const w: u16 = @intCast(@min(inner, win.width));
    const x: u16 = @min(cursor_col -| @as(u16, @intCast(@min(p.completion.replace_len, cursor_col))), win.width -| w);
    const y: u16 = if (below) box_top + 1 else box_top - @as(u16, @intCast(visible));
    const pop = win.child(.{ .x_off = x, .y_off = y, .width = w, .height = @intCast(visible) });
    pop.fill(.{ .char = .{ .grapheme = " ", .width = 1 } });

    for (cands[p.top .. p.top + visible], 0..) |c, i| {
        const sel = p.top + i == p.selected;
        const style: vaxis.Style = if (sel) theme.popup_selected else .{};
        if (sel) {
            var cx: u16 = 0;
            while (cx < pop.width) : (cx += 1) pop.writeCell(cx, @intCast(i), .{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
        }
        const icon: []const u8 = switch (c.kind) {
            // Plain letters: decorative symbols are missing from many terminal fonts.
            .command => "·",
            .table => "t",
            .column => "c",
            .operator => "=",
            .keyword => "k",
            .function => "f",
            .definition => "d",
            .connection => "●",
            .query => "q",
            .config_key => "=",
            .config_value => "v",
        };
        const fit = render.fitWidth(c.text, label_w);
        const detail = render.fitWidth(c.detail, detail_w);
        const shown_detail = if (detail.text.len == c.detail.len) c.detail else if (detail_w > 0)
            try std.mem.concat(a, u8, &.{ render.fitWidth(c.detail, detail_w - 1).text, "…" })
        else
            "";
        _ = pop.print(&.{
            .{ .text = " ", .style = style },
            .{ .text = icon, .style = if (sel) style else theme.dim },
            .{ .text = " ", .style = style },
            .{ .text = fit.text, .style = .{ .reverse = sel, .bold = sel } },
            .{ .text = try Transcript.spaces(a, label_w - fit.width + 2), .style = style },
            .{ .text = shown_detail, .style = if (sel) style else theme.dim },
        }, .{ .row_offset = @intCast(i), .wrap = .none });
    }
}

test "config mode pastes via Cmd+V/Ctrl+V, ignores Super text, and cleans up overwritten pickers and views" {
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var err: db.ErrorText = .{};
    defer err.deinit(a);
    const conn = try db.connect(a, std.testing.io, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = &env,
        .cfg = .{ .path = "", .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
        .conn = conn,
        .conn_params = .{ .kind = .sqlite, .database = ":memory:" },
    };
    defer app.deinit();
    app.loop = .init(app.io, &app.tty, &app.vx);

    // Super+a in console must not insert 'a'.
    try app.handleKey(.{ .codepoint = 'a', .text = "a", .mods = .{ .super = true } });
    try std.testing.expectEqualStrings("", app.editor.text());

    // Cmd+V and Ctrl+V in config mode request clipboard rather than inserting 'v'.
    app.tty = try vaxis.Tty.init(app.io, &app.tty_buf);
    defer app.tty.deinit();
    var output: [1024]u8 = undefined;
    const writer = app.tty.writer();
    const original_writer = writer.*;
    writer.* = .fixed(&output);
    defer writer.* = original_writer;
    app.vx = try vaxis.init(app.io, a, &env, .{ .system_clipboard_allocator = a });
    defer app.vx.deinit(a, writer);

    app.config_edit = .{ .previous = .init(a), .original = null };
    app.mode = .config;
    try app.handleKey(.{ .codepoint = 'v', .text = "v", .mods = .{ .super = true } });
    try app.handleKey(.{ .codepoint = 'v', .text = "v", .mods = .{ .ctrl = true } });
    try app.handleKey(.{ .codepoint = 'a', .text = "a", .mods = .{ .super = true } });
    try std.testing.expectEqualStrings("", app.editor.text());
    try std.testing.expectEqualStrings("\x1b]52;c;?\x1b\\\x1b]52;c;?\x1b\\", writer.buffered());
    app.closeConfigEditor();

    // Overwriting an existing picker and table_view does not leak.
    const rows = [_][]const ?[]const u8{&.{ "users", "table" }};
    const res: db.Result = .{ .arena = .init(a), .columns = &.{ "name", "kind" }, .rows = &rows };
    try app.openObjectPicker(.tables, res);
    try app.openObjectPicker(.tables, res);
    try app.transcript.add(.{ .result = .{ .result = try conn.query(a, "select 1"), .elapsed_ms = 0 } });
    try app.openLastResult();
    try std.testing.expect(app.picker == null);
    try app.openLastResult();
    try std.testing.expectEqual(Mode.table, app.mode);

    // drainPendingEvents frees unread paste allocations on exit.
    try app.loop.postEvent(.{ .paste = try a.dupe(u8, "queued paste") });
    app.drainPendingEvents();

    // drawPopup clamps top when growing taller after scrolling to the bottom.
    var cands: [15]complete.Candidate = undefined;
    for (&cands) |*c| c.* = .{ .text = "col", .kind = .column };
    var popup: Popup = .{ .completion = .{ .replace_len = 0, .candidates = &cands }, .selected = 14, .top = 12 };
    var screen = try vaxis.Screen.init(a, .{ .cols = 80, .rows = 24, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(a);
    const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 80, .height = 24, .screen = &screen };
    try app.drawPopup(app.frame_arena.allocator(), win, &popup, 15, 4);
    try std.testing.expectEqual(@as(usize, 5), popup.top);
}

test "progressive SQL editor streams first row before finish, pages past 10k rows, and exports all" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const csv_path = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "streamed.csv" });
    defer a.free(csv_path);
    const json_path = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "streamed.json" });
    defer a.free(json_path);
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var err: db.ErrorText = .{};
    defer err.deinit(a);
    const conn = try db.connect(a, std.testing.io, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = &env,
        .cfg = .{ .path = "", .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
        .conn = conn,
        .conn_params = .{ .kind = .sqlite, .database = ":memory:" },
        .spill_dir = tmp.dir,
    };
    defer app.deinit();
    app.loop = .init(app.io, &app.tty, &app.vx);

    // 15,000 rows exceeds the old 10,000-row console cap.
    try app.editor.setText("with recursive n(x) as (select 1 union all select x + 1 from n where x < 15000) select x as id, 'row-' || x as label from n");
    try app.submit();
    try std.testing.expect(app.job != null and app.job.?.stream);
    while (app.job != null) try app.handleEvent(try app.loop.nextEvent());
    try std.testing.expect(app.transcript.live_entry == null);
    const entry = app.transcript.lastEntry().?;
    try std.testing.expectEqual(@as(?usize, 15_000), entry.content.result.total_rows);
    try std.testing.expectEqual(@as(usize, Transcript.inline_rows), entry.content.result.result.rows.len);
    try std.testing.expect(!entry.content.result.result.truncated);
    try std.testing.expect(app.transcript.lastSpool() != null);

    // ctrl+o pages across all 15,000 rows via the spool.
    try app.openLastResult();
    const tv = app.table_view.?;
    try std.testing.expect(tv.spool != null);
    try std.testing.expectEqual(@as(usize, TableView.spool_page_rows), tv.result.rows.len);
    for (0..14) |_| _ = try tv.handleKey(.{ .codepoint = 'n' });
    try std.testing.expectEqual(@as(u64, 14_000), tv.spool_offset);
    try std.testing.expectEqualStrings("14001", tv.result.rows[0][0].?);
    try std.testing.expectEqualStrings("15000", tv.result.rows[999][0].?);

    // Export from the spooled TableView writes every row, not just the visible page.
    try app.handleTableKey(.{ .codepoint = 'e' });
    try app.handlePickerKey(.{ .codepoint = vaxis.Key.enter });
    try app.handlePickerKey(.{ .codepoint = 0, .text = csv_path[0 .. csv_path.len - 4] });
    try app.handlePickerKey(.{ .codepoint = vaxis.Key.enter });
    const csv = try Io.Dir.cwd().readFileAlloc(app.io, csv_path, a, .limited(2 * 1024 * 1024));
    defer a.free(csv);
    try std.testing.expect(std.mem.indexOf(u8, csv, "\"15000\",\"row-15000\"") != null);
    try std.testing.expectEqualStrings("exported all spooled rows", tv.notice.?);
    try app.handleTableKey(.{ .codepoint = 'q' });

    // /export json from console mode also streams all 15,000 rows.
    try app.runCommand(try app.tmpPrint("/export json {s}", .{json_path[0 .. json_path.len - 5]}));
    const json = try Io.Dir.cwd().readFileAlloc(app.io, json_path, a, .limited(4 * 1024 * 1024));
    defer a.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"id\": \"15000\"") != null);
}

test "a small result that spills still exports only the visible columns" {
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    const payload = try a.alloc(u8, 2_000_000);
    defer a.free(payload);
    @memset(payload, 'x');
    for ([_]bool{ false, true }) |open_live| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var app: App = .{
            .gpa = a,
            .io = std.testing.io,
            .env = &env,
            .cfg = .{ .path = "", .found = false },
            .editor = .init(a),
            .transcript = .init(a),
            .conn_arena = .init(a),
            .popup_arena = .init(a),
            .frame_arena = .init(a),
        };
        defer app.deinit();
        const job = try app.newJob(.console);
        defer app.destroyJob(job);
        job.sqls = &.{"select id, payload"};
        const spool = try Spool.create(a, app.io, .{ .spill_dir = tmp.dir });
        defer spool.release();
        try spool.setColumns(&.{ "id", "payload" });
        try spool.append(&.{&.{ "1", "first" }});
        if (open_live) {
            job.live.spool = spool.retain();
            app.drainLiveJob(job);
            try app.openLastResult();
        }
        try spool.append(&.{&.{ "2", payload }});
        try std.testing.expect(spool.isSpilled());
        var done: StreamDone = .{
            .stmt_index = 0,
            .spool = spool,
            .outcome = .{ .result = .{ .result = .{ .arena = .init(a) }, .ms = 1 } },
        };
        defer done.outcome.result.result.deinit();
        try app.finishStreamStatement(job, &done);
        if (!open_live) try app.openLastResult();
        try app.handleTableKey(.{ .codepoint = 'l' });
        try app.handleTableKey(.{ .codepoint = 'x' });
        try app.handleTableKey(.{ .codepoint = 'e' });
        try app.handlePickerKey(.{ .codepoint = vaxis.Key.enter });
        const path = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "view" });
        defer a.free(path);
        try app.handlePickerKey(.{ .codepoint = 0, .text = path });
        try app.handlePickerKey(.{ .codepoint = vaxis.Key.enter });
        const csv = try tmp.dir.readFileAlloc(app.io, "view.csv", a, .limited(1024));
        defer a.free(csv);
        try std.testing.expectEqualStrings("\"id\"\r\n\"1\"\r\n\"2\"\r\n", csv);
    }
}

test "live console stream displays rows before the query finishes and settles partial errors" {
    const Fake = struct {
        first_sent: std.atomic.Value(bool) = .init(false),
        release: std.atomic.Value(bool) = .init(false),
        fail_after: bool = false,
        cancel_after: bool = false,

        const vtable: db.Connection.VTable = .{ .query = query, .last_error = lastError, .cancel = cancel, .close = close };

        fn query(ptr: *anyopaque, gpa: Allocator, _: []const u8, opts: db.QueryOptions) db.QueryError!db.Result {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const stream = opts.stream orelse unreachable;
            try stream.on_batch(stream.ctx, &.{"n"}, &.{});
            try stream.on_batch(stream.ctx, &.{"n"}, &.{&.{"1"}});
            self.first_sent.store(true, .release);
            while (!self.release.load(.acquire)) {
                std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
            var buf: [16]u8 = undefined;
            for (2..80) |i| {
                const s = std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable;
                try stream.on_batch(stream.ctx, &.{"n"}, &.{&.{s}});
            }
            if (self.cancel_after) return error.Canceled;
            if (self.fail_after) return error.QueryFailed;
            var res: db.Result = .{ .arena = .init(gpa) };
            res.status = "79 rows";
            return res;
        }

        fn lastError(_: *anyopaque) []const u8 {
            return "mid-stream error";
        }
        fn cancel(_: *anyopaque) void {}
        fn close(_: *anyopaque) void {}
    };

    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var fake: Fake = .{};
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = &env,
        .cfg = .{ .path = "", .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
        .conn = .{ .ptr = &fake, .vtable = &Fake.vtable, .kind = .postgres },
    };
    defer app.deinit();
    app.loop = .init(app.io, &app.tty, &app.vx);

    // 1. First row arrives and renders while query is still blocked.
    try app.editor.setText("select n");
    try app.submit();
    while (app.transcript.live_entry == null) {
        try app.handleEvent(try app.loop.nextEvent());
    }
    try std.testing.expect(app.job != null);
    try std.testing.expectEqual(@as(usize, 1), app.transcript.live_entry.?.content.result.result.rows.len);
    try std.testing.expect(app.transcript.live_entry.?.content.result.streaming);
    // ctrl+o works while streaming.
    try app.openLastResult();
    try std.testing.expect(app.table_view.?.spool != null);
    try app.handleTableKey(.{ .codepoint = 'q' });

    fake.release.store(true, .release);
    while (app.job != null) try app.handleEvent(try app.loop.nextEvent());
    try std.testing.expect(app.transcript.live_entry == null);
    try std.testing.expectEqual(@as(?usize, 79), app.transcript.lastEntry().?.content.result.total_rows);
    try std.testing.expectEqualStrings("79 rows", app.transcript.lastEntry().?.content.result.result.status);

    // 2. Progress-only updates allocate zero bytes once all 50 preview rows are loaded.
    var counted = std.testing.FailingAllocator.init(a, .{});
    const prev_gpa = app.gpa;
    app.gpa = prev_gpa;
    const job = try app.newJob(.console);
    job.stream = true;
    job.sqls = try job.arena.allocator().dupe([]const u8, &.{"select n"});
    const spool = try Spool.create(a, app.io, .{});
    defer spool.release();
    try spool.setColumns(&.{"n"});
    for (0..60) |i| {
        var buf: [16]u8 = undefined;
        try spool.append(&.{&.{std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable}});
    }
    job.live.spool = spool.retain();
    job.live.generation = 1;
    job.live.stmt_index = 0;
    app.job = job;
    app.drainLiveJob(job);
    try std.testing.expectEqual(@as(usize, Transcript.inline_rows), app.live_shown_rows);
    try spool.append(&.{&.{"61"}});
    app.gpa = counted.allocator();
    const allocs_before = counted.allocations;
    app.drainLiveJob(job);
    app.gpa = prev_gpa;
    try std.testing.expectEqual(allocs_before, counted.allocations);
    try std.testing.expectEqual(@as(?usize, 61), app.transcript.live_entry.?.content.result.total_rows);
    app.transcript.clear();
    app.job = null;
    app.destroyJob(job);

    // 3. Error mid-stream preserves partial rows and reports the error.
    fake = .{ .fail_after = true, .release = .init(true) };
    try app.editor.setText("select n");
    try app.submit();
    while (app.job != null) try app.handleEvent(try app.loop.nextEvent());
    try std.testing.expect(app.transcript.live_entry == null);
    try std.testing.expectEqualStrings("partial", app.transcript.lastEntry().?.content.result.result.status);
    try std.testing.expectEqual(@as(?usize, 79), app.transcript.lastEntry().?.content.result.total_rows);
    const last_msg = app.transcript.entries.items[app.transcript.entries.items.len - 1].content.message;
    try std.testing.expectEqualStrings("mid-stream error", last_msg.text);

    // 4. Dropped completion (OOM in pushStreamDone) still settles the live entry out of streaming.
    const drop_job = try app.newJob(.console);
    drop_job.stream = true;
    drop_job.sqls = try drop_job.arena.allocator().dupe([]const u8, &.{"select n"});
    const drop_spool = try Spool.create(a, app.io, .{});
    defer drop_spool.release();
    try drop_spool.setColumns(&.{"n"});
    try drop_spool.append(&.{&.{"1"}});
    drop_job.live.spool = drop_spool.retain();
    drop_job.live.generation = 1;
    drop_job.live.stmt_index = 0;
    app.job = drop_job;
    app.drainLiveJob(drop_job);
    try std.testing.expect(app.transcript.live_entry != null);
    drop_job.live.spool.?.release();
    drop_job.live.spool = null;
    drop_job.live.dropped_done = 1;
    app.drainLiveJob(drop_job);
    try std.testing.expect(app.transcript.live_entry == null);
    try std.testing.expectEqualStrings("out of memory while finishing query result", app.transcript.entries.items[app.transcript.entries.items.len - 1].content.message.text);
    app.job = null;
    app.destroyJob(drop_job);
}

test "multi-statement streaming console keeps both results and refreshes cache on DDL" {
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var err: db.ErrorText = .{};
    defer err.deinit(a);
    const conn = try db.connect(a, std.testing.io, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = &env,
        .cfg = .{ .path = "", .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
        .conn = conn,
        .conn_params = .{ .kind = .sqlite, .database = ":memory:" },
    };
    defer app.deinit();
    app.loop = .init(app.io, &app.tty, &app.vx);

    try app.editor.setText("create table items(id integer primary key, name text); insert into items values (1,'a'),(2,'b'); select id, name from items order by id");
    try app.submit();
    while (app.job != null) try app.handleEvent(try app.loop.nextEvent());
    try std.testing.expect(app.transcript.live_entry == null);
    try std.testing.expectEqual(@as(usize, 2), app.transcript.lastResult().?.rows.len);
    try std.testing.expectEqualStrings("b", app.transcript.lastResult().?.rows[1][1].?);
    try std.testing.expect(app.cache != null);
}

test "table mode Ctrl+C marks job canceled and failed browse reload reverts filter" {
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var err: db.ErrorText = .{};
    defer err.deinit(a);
    const conn = try db.connect(a, std.testing.io, .{ .kind = .sqlite, .database = ":memory:" }, &err);
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = &env,
        .cfg = .{ .path = "", .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
        .conn = conn,
        .conn_params = .{ .kind = .sqlite, .database = ":memory:" },
    };
    defer app.deinit();
    app.loop = .init(app.io, &app.tty, &app.vx);
    var setup = try conn.query(a, "create table people(id integer primary key, name text); insert into people values (1,'Ada'),(2,'Bob');");
    setup.deinit();

    try app.startBrowse("people", "id > 0");
    try app.handleEvent(try app.loop.nextEvent());
    try std.testing.expectEqual(Mode.table, app.mode);
    const tv = app.table_view.?;
    try std.testing.expectEqualStrings("id > 0", tv.browse.?.filter);

    // Invalid SQL filter fails reload and reverts browse filter back to "id > 0".
    try app.handleTableKey(.{ .codepoint = '/' });
    try tv.filter_editor.setText("nonexistent_column = 1");
    try app.handleTableKey(.{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(app.job != null);
    try app.handleEvent(try app.loop.nextEvent());
    try std.testing.expectEqualStrings("id > 0", tv.browse.?.filter);

    // Write attempt in filter is rejected before running and reverts filter.
    try app.handleTableKey(.{ .codepoint = '/' });
    try tv.filter_editor.setText("1; drop table people");
    try app.handleTableKey(.{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(app.job == null);
    try std.testing.expectEqualStrings("id > 0", tv.browse.?.filter);

    // Ctrl+C in table mode while a job is active sets cancel_requested via cancelJob.
    const fake_job = try app.newJob(.browse_reload);
    defer {
        app.job = null;
        app.destroyJob(fake_job);
    }
    app.job = fake_job;
    try app.handleTableKey(.{ .codepoint = 'c', .mods = .{ .ctrl = true } });
    try std.testing.expect(fake_job.cancel_requested.load(.acquire));
}

test "winsize coalesces, focus tracks dirty state, and title/progress emit OSC sequences" {
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = &env,
        .cfg = .{ .path = "", .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
    };
    defer app.deinit();

    // Focus events update focused state without marking the frame dirty.
    app.dirty = false;
    try app.handleEvent(.focus_out);
    try std.testing.expect(!app.focused);
    try std.testing.expect(!app.dirty);
    try app.handleEvent(.focus_in);
    try std.testing.expect(app.focused);
    try std.testing.expect(!app.dirty);

    // Consecutive winsize events coalesce to the latest size.
    try app.handleEvent(.{ .winsize = .{ .cols = 80, .rows = 24, .x_pixel = 0, .y_pixel = 0 } });
    try app.handleEvent(.{ .winsize = .{ .cols = 120, .rows = 40, .x_pixel = 0, .y_pixel = 0 } });
    try std.testing.expectEqual(@as(u16, 120), app.pending_winsize.?.cols);
    try std.testing.expectEqual(@as(u16, 40), app.pending_winsize.?.rows);

    // Picker wheel scrolling moves selection and marks dirty.
    app.setPicker(try Picker.init(a, .browse, "Tables", &.{ .{ .label = "a" }, .{ .label = "b" }, .{ .label = "c" }, .{ .label = "d" } }, false));
    app.dirty = false;
    try app.handleMouse(.{ .button = .wheel_down, .type = .press, .col = 0, .row = 0, .mods = .{} });
    try std.testing.expectEqual(@as(usize, 3), app.picker.?.selected);
    try std.testing.expect(app.dirty);

    // Title and OSC 9;4 progress deduplicate repeated writes.
    app.tty = try vaxis.Tty.init(app.io, &app.tty_buf);
    defer app.tty.deinit();
    var output: [512]u8 = undefined;
    const writer = app.tty.writer();
    const original_writer = writer.*;
    writer.* = .fixed(&output);
    defer writer.* = original_writer;
    app.vx = try vaxis.init(app.io, a, &env, .{});
    defer app.vx.deinit(a, writer);
    app.tty_active = true;
    defer app.tty_active = false;

    app.conn_name = "prod";
    app.syncTitle();
    app.syncTitle();
    app.setProgress(true);
    app.setProgress(true);
    app.setProgress(false);
    try std.testing.expectEqualStrings("\x1b]2;zpeek · prod\x1b\\\x1b]9;4;3;0\x1b\\\x1b]9;4;0;0\x1b\\", writer.buffered());
}

test "stream settlement frees rejected results" {
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var app: App = .{
        .gpa = a,
        .io = std.testing.io,
        .env = &env,
        .cfg = .{ .path = "", .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
    };
    defer app.deinit();

    const spool = try Spool.create(a, std.testing.io, .{});
    defer spool.release();
    try spool.setColumns(&.{"n"});
    try spool.append(&.{&.{"1"}});

    var failed: StreamDone = .{ .stmt_index = 0, .outcome = .{ .failed = "failed" }, .spool = spool, .partial_ms = 5 };
    try app.settlePartialStream(&failed, null, true, "failed");
    try std.testing.expect(app.transcript.live_entry == null);
    try std.testing.expectEqual(@as(usize, 0), app.transcript.entries.items.len);
}

test "console SQL splitting and definition SQL allocate in the job arena" {
    const Fail = struct {
        fn concurrent(_: ?*anyopaque, _: usize, _: std.mem.Alignment, _: []const u8, _: std.mem.Alignment, _: *const fn (*const anyopaque, *anyopaque) void) Io.ConcurrentError!*Io.AnyFuture {
            return error.ConcurrencyUnavailable;
        }
    };
    const Fake = struct {
        const vtable: db.Connection.VTable = .{ .query = query, .last_error = lastError, .cancel = cancel, .close = close };
        fn query(_: *anyopaque, _: Allocator, _: []const u8, _: db.QueryOptions) db.QueryError!db.Result {
            return error.QueryFailed;
        }
        fn lastError(_: *anyopaque) []const u8 {
            return "";
        }
        fn cancel(_: *anyopaque) void {}
        fn close(_: *anyopaque) void {}
    };
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var fake: Fake = .{};
    var vtable = std.testing.io.vtable.*;
    vtable.concurrent = Fail.concurrent;

    for (0..13) |fail_index| {
        var failing: std.testing.FailingAllocator = .init(a, .{ .fail_index = if (fail_index == 12) std.math.maxInt(usize) else fail_index });
        const gpa = failing.allocator();
        var app: App = .{
            .gpa = gpa,
            .io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable },
            .env = &env,
            .cfg = .{ .path = "", .found = false },
            .editor = .init(gpa),
            .transcript = .init(gpa),
            .conn_arena = .init(gpa),
            .popup_arena = .init(gpa),
            .frame_arena = .init(gpa),
            .conn = .{ .ptr = &fake, .vtable = &Fake.vtable, .kind = .sqlite, .access = .read_only },
        };
        const outcome = app.executeSql("select 1; select 2; select 3", false);
        if (fail_index == 12) {
            try std.testing.expectError(error.ConcurrencyUnavailable, outcome);
        } else if (outcome) |_| {
            return error.TestUnexpectedResult;
        } else |err| switch (err) {
            error.OutOfMemory, error.ConcurrencyUnavailable => {},
        }
        try std.testing.expect(app.job == null);
        app.deinit();
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }

    var app: App = .{
        .gpa = a,
        .io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable },
        .env = &env,
        .cfg = .{ .path = "", .found = false },
        .editor = .init(a),
        .transcript = .init(a),
        .conn_arena = .init(a),
        .popup_arena = .init(a),
        .frame_arena = .init(a),
        .conn = .{ .ptr = &fake, .vtable = &Fake.vtable, .kind = .sqlite, .access = .read_only },
    };
    defer app.deinit();
    try std.testing.expectError(error.ConcurrencyUnavailable, app.startDefinition("view"));
    try std.testing.expect(app.job == null);
    try std.testing.expectEqual(@as(usize, 0), app.frame_arena.queryCapacity());
}
