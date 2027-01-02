//! Language servers for file-card colours, the errors an edit causes and
//! explicit semantic renames.
//!
//! A server starts when a script first touches a file it understands and
//! stays up for the session. Every wait is short and every failure means the
//! built-in highlighter's colours stand, so a slow, missing or broken server
//! never holds up a turn.

const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const linux = @import("platform").linux;
const tui = @import("tui");
const change = @import("change.zig");
const memguard = @import("memguard.zig");
const rename = @import("lsp_rename.zig");
const Diagnostics = @import("lsp_diagnostics.zig");
const Trace = @import("../core/trace.zig");

const Def = struct {
    name: []const u8,
    argv: []const []const u8,
    /// Pairs of a file extension and its protocol language.
    files: []const [2][]const u8,
    options: []const u8 = "null",
};

const defs = [_]Def{
    .{ .name = "zig", .argv = &.{"zls"}, .files = &.{ .{ "zig", "zig" }, .{ "zon", "zig" } } },
    // Colours don't need the project's build scripts or macros to run.
    .{ .name = "rust", .argv = &.{"rust-analyzer"}, .files = &.{.{ "rs", "rust" }}, .options =
    \\{"checkOnSave":false,"cargo":{"buildScripts":{"enable":false}},"procMacro":{"enable":false}}
    },
    .{ .name = "go", .argv = &.{"gopls"}, .files = &.{.{ "go", "go" }} },
    .{ .name = "typescript", .argv = &.{ "typescript-language-server", "--stdio" }, .files = &.{
        .{ "ts", "typescript" }, .{ "mts", "typescript" }, .{ "cts", "typescript" }, .{ "tsx", "typescriptreact" },
        .{ "js", "javascript" }, .{ "mjs", "javascript" }, .{ "cjs", "javascript" }, .{ "jsx", "javascriptreact" },
    } },
    .{ .name = "python", .argv = &.{ "basedpyright-langserver", "--stdio" }, .files = &.{ .{ "py", "python" }, .{ "pyi", "python" } } },
    .{ .name = "c", .argv = &.{"clangd"}, .files = &.{
        .{ "c", "c" }, .{ "h", "cpp" }, .{ "cc", "cpp" }, .{ "cpp", "cpp" }, .{ "cxx", "cpp" }, .{ "hpp", "cpp" }, .{ "hh", "cpp" },
    } },
};

const Class = enum(u8) { none, keyword, type, function, string, comment, parameter, property, constant };

pub fn styleOf(mark: u8) tui.Style {
    return switch (std.enums.fromInt(Class, mark) orelse .none) {
        .none => .{},
        .keyword => tui.highlight.keyword_style,
        .type => tui.highlight.type_style,
        .function => tui.highlight.command_style,
        .string => tui.highlight.string_style,
        .comment => tui.highlight.comment_style,
        .parameter => .{ .fg = tui.colors.parameter },
        .property => .{ .fg = tui.colors.property },
        .constant => .{ .fg = tui.colors.constant },
    };
}

const classes = std.StaticStringMap(Class).initComptime(.{
    .{ "keyword", .keyword },          .{ "modifier", .keyword },      .{ "keywordLiteral", .keyword }, .{ "boolean", .keyword },
    .{ "selfKeyword", .keyword },      .{ "selfParameter", .keyword }, .{ "clsParameter", .keyword },   .{ "namespace", .type },
    .{ "type", .type },                .{ "class", .type },            .{ "enum", .type },              .{ "interface", .type },
    .{ "struct", .type },              .{ "union", .type },            .{ "typeParameter", .type },     .{ "typeAlias", .type },
    .{ "builtinType", .type },         .{ "concept", .type },          .{ "selfTypeKeyword", .type },   .{ "function", .function },
    .{ "method", .function },          .{ "member", .function },       .{ "macro", .function },         .{ "builtin", .function },
    .{ "decorator", .function },       .{ "string", .string },         .{ "number", .string },          .{ "character", .string },
    .{ "escapeSequence", .string },    .{ "regexp", .string },         .{ "comment", .comment },        .{ "parameter", .parameter },
    .{ "constParameter", .parameter }, .{ "property", .property },     .{ "enumMember", .constant },    .{ "errorTag", .constant },
    .{ "const", .constant },
});

const start_ms = 400;
const answer_ms = 250;
/// After a missed answer the cards stop waiting for a while, so a server
/// that's still indexing costs one pause rather than one per edit.
const rest_ms = 3000;
/// The most a tool result waits for errors, over every file and server.
const errors_ms = 220;
/// The most a tool result waits to request and apply safe quick-fixes.
const fix_ms = 260;
const max_fix_files = 8;
const max_fix_diagnostics = 50;
const max_fix_title = 80;
/// Then what has already arrived is read, all of it inside 250.
const reading_ms = 15;
/// Other files' errors tend to come right behind the edited one's.
const trailing_ms = 15;
/// Too little time left to send a file: running out half way ends the server.
const send_floor_ms = 120;
const max_unopened = 16;
const max_source = 1024 * 1024;
const max_message = 32 * 1024 * 1024;
const read_bytes = 64 * 1024;
const max_capture_bytes = 1024 * 1024;
const capture_wait_s = 120;

fn nowMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

const Server = struct {
    child: std.process.Child,
    mem: memguard.Guard = .{},
    /// Owns the legend and the names of open files.
    arena: std.heap.ArenaAllocator,
    in: std.ArrayList(u8) = .empty,
    legend: []const Class = &.{},
    utf8: bool = false,
    code_action: bool = false,
    ready: bool = false,
    resting_until: i64 = 0,
    next_id: i64 = 2,
    /// Open files, their versions and what's wrong with them.
    files: Diagnostics,
    /// Tool results in a row that waited for errors and got none, and when
    /// one may wait again. Slow servers are still heard if they're done.
    misses: u6 = 0,
    no_wait_until: i64 = 0,
    /// Files read before the server was up, to open once it is.
    unopened: std.ArrayList([]const u8) = .empty,
};

pub const Pool = struct {
    gpa: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    servers: [defs.len]?Server = @splat(null),
    /// Missing or broken; not tried again this session.
    failed: [defs.len]bool = @splat(false),
    /// Time `beforeTools` took out of the next result's wait.
    spent_ms: i64 = 0,

    /// Stops every server. A later card starts them again.
    pub fn stop(p: *Pool) void {
        for (0..defs.len) |i| p.drop(i);
    }

    fn drop(p: *Pool, i: usize) void {
        const s = if (p.servers[i]) |*s| s else return;
        s.mem.killCgroup(p.io);
        s.child.kill(p.io);
        _ = s.mem.finish(p.io);
        s.in.deinit(p.gpa);
        s.files.deinit();
        s.arena.deinit();
        p.servers[i] = null;
    }

    /// One mark for each byte of the report's added lines, in `arena`.
    /// Empty when there's no answer in time. A read only warms the server.
    pub fn marks(p: *Pool, arena: Allocator, report: *const change.Report) []const u8 {
        const i, const language = serverFor(report.path) orelse return "";
        if (p.failed[i]) return "";
        return p.ask(arena, i, language, report) catch |err| {
            if (err != error.Timeout) {
                p.drop(i);
                p.failed[i] = true;
            } else if (p.servers[i]) |*s| s.resting_until = nowMs() + rest_ms;
            return "";
        };
    }

    fn ask(p: *Pool, arena: Allocator, i: usize, language: []const u8, report: *const change.Report) ![]const u8 {
        const reading = report.kind == .read;
        if (p.servers[i] == null) try p.start(arena, i, false, 0);
        const s = &p.servers[i].?;
        const now = nowMs();
        const resting = now < s.resting_until;
        if (!s.ready) {
            const wait: i64 = if (reading or resting) 0 else start_ms;
            const reply = p.receive(TokenResult, arena, s, 1, now + wait, false) catch |err| {
                if (err != error.Timeout or !(reading or resting)) return err;
                if (reading and s.unopened.items.len < max_unopened) {
                    const a = s.arena.allocator();
                    try s.unopened.append(a, try std.fs.path.resolve(a, &.{ try workingDir(arena, p.io), report.path }));
                }
                return "";
            };
            try p.initialized(arena, s, reply);
        }
        if (!reading and report.added == 0) return "";

        // A script that changed directory names files this can't find, and
        // comparing the lines below catches a file of the same name.
        const cwd = try workingDir(arena, p.io);
        const path = try std.fs.path.resolve(arena, &.{ cwd, report.path });
        const doc = try s.files.get(path);
        if (reading and doc.open) return "";
        const stamp: Diagnostics.Stamp = .of(Io.Dir.cwd().statFile(p.io, path, .{}) catch return "");
        const text = Io.Dir.cwd().readFileAlloc(p.io, path, arena, .limited(max_source)) catch return "";
        if (!std.unicode.utf8ValidateSlice(text)) return "";
        // What it said about the text this replaces.
        try p.pump(arena, s, nowMs(), nowMs() + trailing_ms, false);
        const deadline = nowMs() + answer_ms;
        const uri = try fileUri(arena, path);
        doc.language = language;
        try p.sendText(arena, s, doc, text, stamp, if (reading) .read else .edit, deadline);
        if (reading or resting) return "";
        const id = s.next_id;
        s.next_id += 1;
        try p.send(arena, s, .{ .id = id, .method = "textDocument/semanticTokens/full", .params = .{ .textDocument = .{ .uri = uri } } }, deadline);
        const reply = try p.receive(TokenResult, arena, s, id, deadline, false);
        const data = (reply.result orelse return "").data orelse return "";
        return lineMarks(arena, text, try classify(arena, text, data, s.legend, s.utf8), report);
    }

    /// Opens the file or replaces the text the server has.
    fn sendText(p: *Pool, arena: Allocator, s: *Server, doc: *Diagnostics.Doc, text: []const u8, stamp: Diagnostics.Stamp, why: Diagnostics.Why, deadline: i64) !void {
        const uri = try fileUri(arena, doc.path);
        const opening = !doc.open;
        try s.files.sending(doc, text, stamp, why, nowMs());
        if (opening) try p.send(arena, s, .{ .method = "textDocument/didOpen", .params = .{
            .textDocument = .{ .uri = uri, .languageId = doc.language, .version = doc.version, .text = text },
        } }, deadline) else try p.send(arena, s, .{ .method = "textDocument/didChange", .params = .{
            .textDocument = .{ .uri = uri, .version = doc.version },
            .contentChanges = .{.{ .text = text }},
        } }, deadline);
    }

    /// Opens the files read while a server was starting, before a script can
    /// change them, so the errors they came with aren't put down to it.
    /// Waits for nothing.
    pub fn beforeTools(p: *Pool, arena: Allocator) void {
        const from = nowMs();
        for (0..defs.len) |i| {
            const s = if (p.servers[i]) |*s| s else continue;
            if (from < s.resting_until or s.unopened.items.len == 0) continue;
            p.openRead(arena, s, from + send_floor_ms + reading_ms) catch |err| p.giveUp(i, err);
        }
        p.spent_ms = nowMs() - from;
    }

    fn openRead(p: *Pool, arena: Allocator, s: *Server, deadline: i64) !void {
        if (!s.ready) try p.initialized(arena, s, try p.receive(TokenResult, arena, s, 1, nowMs(), false));
        while (s.unopened.pop()) |path| {
            const doc = try s.files.get(path);
            _, doc.language = serverFor(path) orelse continue;
            if (!doc.open) try p.refresh(arena, s, doc, .read, deadline);
        }
    }

    /// Applies safe inline LSP quick-fixes (`source.organizeImports` and
    /// preferred `quickfix` actions without commands) to `edited` using
    /// already-running servers only. Returns a short note for the tool
    /// result, or null when nothing was applied.
    pub fn applySafeFixes(p: *Pool, arena: Allocator, edited: []const []const u8) ?[]const u8 {
        if (edited.len == 0) return null;
        const now = nowMs();
        var eligible: [defs.len]bool = @splat(false);
        for (edited) |path| {
            const i, _ = serverFor(path) orelse continue;
            const s = if (p.servers[i]) |*s| s else continue;
            if (s.ready and s.code_action and now >= s.resting_until) eligible[i] = true;
        }
        if (std.mem.findScalar(bool, &eligible, true) == null) return null;
        const spent = p.spent_ms;
        p.spent_ms = 0;
        const deadline = now + fix_ms - spent;
        if (deadline - nowMs() <= 20) return null;
        const root = workingDir(arena, p.io) catch return null;
        var allowed: std.ArrayList([]const u8) = .empty;
        for (edited) |name| {
            const rel = workspaceRelative(arena, root, name) catch continue;
            if (rel) |r| allowed.append(arena, r) catch return null;
        }
        if (allowed.items.len == 0) return null;
        var applied: std.ArrayList(AppliedFix) = .empty;
        for (eligible, 0..) |use_it, i| if (use_it) {
            if (nowMs() >= deadline) break;
            p.applyFixesForServer(arena, i, root, edited, allowed.items, deadline, &applied) catch |err| p.giveUp(i, err);
        };
        return formatAppliedFixes(arena, applied.items) catch null;
    }

    fn applyFixesForServer(
        p: *Pool,
        arena: Allocator,
        i: usize,
        root: []const u8,
        edited: []const []const u8,
        allowed: []const []const u8,
        deadline: i64,
        applied: *std.ArrayList(AppliedFix),
    ) !void {
        const s = &p.servers[i].?;
        try p.sendEdited(arena, i, root, edited, deadline);
        const diag_until = @min(deadline, nowMs() + @divTrunc(@max(0, deadline - nowMs()), 2));
        try p.pump(arena, s, diag_until, deadline + reading_ms, true);

        var touched: std.StringHashMapUnmanaged(void) = .empty;
        var checked: usize = 0;
        for (edited) |name| {
            if (checked >= max_fix_files or nowMs() >= deadline) break;
            const at, _ = serverFor(name) orelse continue;
            if (at != i) continue;
            const rel = (try workspaceRelative(arena, root, name)) orelse continue;
            if (touched.contains(rel)) continue;
            const abs = try std.fs.path.resolve(arena, &.{ root, name });
            const doc = s.files.docs.get(abs) orelse continue;
            if (!doc.open or !doc.answered or doc.epoch != s.files.epoch) continue;
            const stat = Io.Dir.cwd().statFile(p.io, doc.path, .{}) catch continue;
            if (stat.kind != .file or !std.meta.eql(Diagnostics.Stamp.of(stat), doc.stamp)) continue;
            checked += 1;

            const all_diags = s.files.currentDiagnostics(doc);
            const last_line: u32 = @intCast(doc.lines.len -| 1);
            var bounded: std.ArrayList(Diagnostics.Error) = .empty;
            for (all_diags) |diag| {
                if (diag.range.start.line > last_line) continue;
                try bounded.append(arena, diag);
                if (bounded.items.len >= max_fix_diagnostics) break;
            }
            const uri = try fileUri(arena, doc.path);
            const id = s.next_id;
            s.next_id += 1;
            try p.send(arena, s, .{
                .id = id,
                .method = "textDocument/codeAction",
                .params = .{
                    .textDocument = .{ .uri = uri },
                    .range = .{
                        .start = .{ .line = 0, .character = 0 },
                        .end = .{ .line = last_line, .character = 0 },
                    },
                    .context = .{
                        .diagnostics = bounded.items,
                        .only = .{ "quickfix", "source.organizeImports" },
                        .triggerKind = 2,
                    },
                },
            }, deadline);
            const reply = p.receive(Value, arena, s, id, deadline, false) catch |err| {
                if (err == error.Timeout) return;
                return err;
            };
            if (reply.@"error" != .null) continue;
            const list = reply.result orelse continue;
            if (list != .array) continue;
            const action = pickSafeAction(list.array.items) orelse continue;
            const written = rename.applyWorkspaceEdit(arena, p.gpa, p.io, root, doc.path, action.edit, .{
                .root = .cwd(),
                .label = "quick-fix",
                .encoding = if (s.utf8) .utf8 else .utf16,
                .allowed_files = allowed,
                .opened_version = doc.version,
                .expected_hash = doc.hash,
            }) catch continue;
            if (written.len == 0) continue;
            for (written) |wf| {
                try touched.put(arena, wf.path, {});
                const wabs = try std.fs.path.join(arena, &.{ root, wf.path });
                const wdoc = try s.files.get(wabs);
                if (wdoc.language.len == 0) _, wdoc.language = serverFor(wf.path) orelse .{ 0, "" };
                try p.sendText(arena, s, wdoc, wf.text, .of(wf.stat), .edit, @max(deadline, nowMs() + send_floor_ms));
            }
            try applied.append(arena, .{ .title = action.title, .path = written[0].path });
        }
    }

    /// A note on the errors these edits caused, for the end of their tool
    /// result. Null when there are none, or no answer in time. It starts no
    /// server: only one already running for colours is asked.
    pub fn newErrors(p: *Pool, arena: Allocator, edited: []const []const u8) ?[]const u8 {
        const deadline = nowMs() + errors_ms - p.spent_ms;
        p.spent_ms = 0;
        var asked: [defs.len]bool = @splat(false);
        for (edited) |path| {
            const i, _ = serverFor(path) orelse continue;
            const s = if (p.servers[i]) |*s| s else continue;
            asked[i] = s.ready and nowMs() >= s.resting_until;
        }
        if (std.mem.findScalar(bool, &asked, true) == null) return null;
        const root = workingDir(arena, p.io) catch return null;
        // Every server gets the files before any is waited for.
        for (&asked, 0..) |*ask_it, i| if (ask_it.*) p.sendEdited(arena, i, root, edited, deadline) catch |err| {
            ask_it.* = false;
            p.giveUp(i, err);
        };
        var new: std.ArrayList(Diagnostics.Found) = .empty;
        var now: std.ArrayList(Diagnostics.Found) = .empty;
        for (asked, 0..) |ask_it, i| if (ask_it) {
            const s = &p.servers[i].?;
            p.awaitErrors(arena, s, root, deadline) catch |err| {
                p.giveUp(i, err);
                continue;
            };
            s.files.collect(arena, &new, &now) catch return null;
        };
        return Diagnostics.note(arena, root, new.items, now.items) catch null;
    }

    fn giveUp(p: *Pool, i: usize, err: anyerror) void {
        if (err == error.Timeout) return;
        p.drop(i);
        p.failed[i] = true;
    }

    /// Brings the server up to date with the disk, then has it answer for
    /// each edited file with every other change in place.
    fn sendEdited(p: *Pool, arena: Allocator, i: usize, root: []const u8, edited: []const []const u8, deadline: i64) !void {
        const s = &p.servers[i].?;
        for (s.files.docs.values()) |doc| doc.wanted = false;
        try p.pump(arena, s, nowMs(), deadline + reading_ms, false);
        // Commands change files too, and an error from their old text would
        // be a false one.
        for (s.files.docs.values()) |doc| if (doc.open) {
            try p.refresh(arena, s, doc, .edit, deadline);
        };
        var docs: std.ArrayList(*Diagnostics.Doc) = .empty;
        for (edited) |name| {
            const at, const language = serverFor(name) orelse continue;
            if (at != i) continue;
            const doc = try s.files.get(try std.fs.path.resolve(arena, &.{ root, name }));
            doc.language = language;
            if (!doc.open) try p.refresh(arena, s, doc, .edit, deadline);
            if (doc.open) try docs.append(arena, doc);
        }
        for (docs.items) |doc| {
            if (doc.epoch != s.files.epoch) try p.refresh(arena, s, doc, .again, deadline);
            doc.wanted = doc.open;
        }
    }

    /// Sends the file as it is on disk, unless an `edit` left it alone.
    fn refresh(p: *Pool, arena: Allocator, s: *Server, doc: *Diagnostics.Doc, why: Diagnostics.Why, deadline: i64) !void {
        if (deadline - nowMs() < send_floor_ms) return error.Timeout;
        const stat = Io.Dir.cwd().statFile(p.io, doc.path, .{}) catch |err| {
            if (err != error.FileNotFound or !doc.open) return;
            s.files.closed(doc);
            return p.send(arena, s, .{ .method = "textDocument/didClose", .params = .{
                .textDocument = .{ .uri = try fileUri(arena, doc.path) },
            } }, deadline);
        };
        const stamp: Diagnostics.Stamp = .of(stat);
        if (why == .edit and doc.open and std.meta.eql(stamp, doc.stamp)) return;
        if (stat.kind != .file) return;
        const text = Io.Dir.cwd().readFileAlloc(p.io, doc.path, arena, .limited(max_source)) catch return error.Timeout;
        if (!std.unicode.utf8ValidateSlice(text)) return error.Timeout;
        if (deadline - nowMs() < send_floor_ms) return error.Timeout;
        try p.sendText(arena, s, doc, text, stamp, why, deadline);
    }

    fn awaitErrors(p: *Pool, arena: Allocator, s: *Server, root: []const u8, deadline: i64) !void {
        const limit = deadline + reading_ms;
        const patient = nowMs() >= s.no_wait_until;
        try p.pump(arena, s, if (patient) deadline else nowMs(), limit, true);
        if (!patient) return;
        if (s.files.waiting()) {
            s.no_wait_until = nowMs() + (@as(i64, rest_ms) << @min(s.misses, 6));
            s.misses +|= 1;
            return;
        }
        s.misses = 0;
        try p.pump(arena, s, @min(deadline, nowMs() + trailing_ms), limit, false);
        for (try s.files.others(arena, root)) |doc| {
            _, doc.language = serverFor(doc.path) orelse .{ 0, "" };
            if (doc.language.len > 0) p.refresh(arena, s, doc, .again, deadline) catch |err|
                if (err == error.Timeout) break else return err;
            doc.wanted = doc.open;
            if (!doc.open) Diagnostics.forget(doc);
        }
        try p.pump(arena, s, deadline, limit, true);
    }

    /// Takes in what the server sends until `until`, or until it has
    /// answered for every wanted file. What has already arrived is read
    /// even without a wait, but never past `limit`.
    fn pump(p: *Pool, arena: Allocator, s: *Server, until: i64, limit: i64, comptime for_answers: bool) !void {
        while (true) {
            while (try takeMessage(arena, p.gpa, &s.in)) |message| {
                if (message.method) |method| try p.respond(arena, s, message, method, limit + 10, false);
                if (nowMs() >= limit) return;
            }
            if (for_answers and !s.files.waiting()) return;
            var fds = [_]posix.pollfd{.{ .fd = platform.fdOfHandle(s.child.stdout.?.handle), .events = posix.POLL.IN, .revents = 0 }};
            if (try posix.poll(&fds, @intCast(@max(0, until - nowMs()))) == 0) return;
            try p.fill(s);
        }
    }

    fn start(p: *Pool, arena: Allocator, i: usize, comptime for_rename: bool, deadline: i64) !void {
        const argv = try arena.dupe([]const u8, defs[i].argv);
        argv[0] = try locate(arena, p.io, p.env, argv[0]) orelse return error.FileNotFound;
        var mem = memguard.beginManaged(p.io, p.env, "lsp", memguard.defaultLspLimitBytes(p.io), true, 300);
        errdefer _ = mem.finish(p.io);
        var child = try std.process.spawn(p.io, .{
            .argv = try mem.wrapArgv(arena, argv),
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
            // Ctrl-C at the terminal is for the turn.
            .pgid = if (comptime platform.is_windows) null else 0,
        });
        // A full pipe must not block: the server may be blocked on its own.
        const flags = linux.fcntl(platform.fdOfHandle(child.stdin.?.handle), linux.F.GETFL, 0);
        const nonblock: u32 = @bitCast(linux.O{ .NONBLOCK = true });
        if (posix.errno(flags) != .SUCCESS or posix.errno(linux.fcntl(platform.fdOfHandle(child.stdin.?.handle), linux.F.SETFL, flags | nonblock)) != .SUCCESS) {
            mem.killCgroup(p.io);
            child.kill(p.io);
            _ = mem.finish(p.io);
            return error.NoPipe;
        }
        p.servers[i] = .{ .child = child, .mem = mem, .arena = .init(p.gpa), .files = .{ .gpa = p.gpa } };
        const root = try fileUri(arena, try workingDir(arena, p.io));
        try p.send(arena, &p.servers[i].?, .{ .id = 1, .method = "initialize", .params = .{
            .processId = linux.getpid(),
            .rootUri = root,
            .workspaceFolders = .{.{ .uri = root, .name = "project" }},
            .initializationOptions = try std.json.parseFromSliceLeaky(Value, arena, defs[i].options, .{}),
            .capabilities = if (for_rename) .{
                .general = .{ .positionEncodings = .{ "utf-8", "utf-16", "utf-32" } },
                .workspace = .{ .configuration = true, .workspaceEdit = .{ .documentChanges = true } },
                .textDocument = .{ .rename = .{ .prepareSupport = false } },
            } else .{
                .general = .{ .positionEncodings = .{ "utf-8", "utf-16" } },
                .workspace = .{ .configuration = true },
                .textDocument = .{
                    .publishDiagnostics = .{ .versionSupport = true },
                    .codeAction = .{
                        .codeActionLiteralSupport = .{
                            .codeActionKind = .{ .valueSet = .{ "quickfix", "source.organizeImports" } },
                        },
                    },
                    .semanticTokens = .{
                        .requests = .{ .full = true },
                        .tokenTypes = classes.keys(),
                        .tokenModifiers = [0][]const u8{},
                        .formats = .{"relative"},
                    },
                },
            },
        } }, if (for_rename) deadline else nowMs() + start_ms);
    }

    fn initialized(p: *Pool, arena: Allocator, s: *Server, reply: Message(TokenResult)) !void {
        const capabilities = (reply.result orelse return error.NoTokens).capabilities;
        const names = field(field(field(capabilities, "semanticTokensProvider"), "legend"), "tokenTypes");
        if (names != .array) return error.NoTokens;
        const legend = try s.arena.allocator().alloc(Class, names.array.items.len);
        for (legend, names.array.items) |*class, name|
            class.* = if (name == .string) classes.get(name.string) orelse .none else .none;
        s.legend = legend;
        const encoding = field(capabilities, "positionEncoding");
        s.utf8 = encoding == .string and std.mem.eql(u8, encoding.string, "utf-8");
        s.code_action = supportsSafeCodeActions(field(capabilities, "codeActionProvider"));
        s.ready = true;
        try p.send(arena, s, .{ .method = "initialized", .params = struct {}{} }, nowMs() + answer_ms);
    }

    /// A message cut off half way would garble the rest, so running out of
    /// time here ends the server.
    fn send(p: *Pool, arena: Allocator, s: *Server, message: anytype, deadline: i64) !void {
        const body = try std.json.Stringify.valueAlloc(arena, message, .{});
        // Every message is an object; the version goes in front.
        const text = try std.fmt.allocPrint(arena, "Content-Length: {d}\r\n\r\n{{\"jsonrpc\":\"2.0\",{s}", .{ body.len + 16, body[1..] });
        var sent: usize = 0;
        while (sent < text.len) {
            const left = deadline - nowMs();
            if (left <= 0) return error.Stuck;
            var fds = [_]posix.pollfd{
                .{ .fd = platform.fdOfHandle(s.child.stdin.?.handle), .events = posix.POLL.OUT, .revents = 0 },
                .{ .fd = platform.fdOfHandle(s.child.stdout.?.handle), .events = posix.POLL.IN, .revents = 0 },
            };
            _ = try posix.poll(&fds, @intCast(left));
            if (fds[1].revents != 0) try p.fill(s);
            if (fds[0].revents == 0) continue;
            const rc = linux.write(fds[0].fd, text[sent..].ptr, text.len - sent);
            switch (posix.errno(rc)) {
                .SUCCESS => sent += rc,
                .AGAIN, .INTR => {},
                else => return error.Closed,
            }
        }
    }

    fn fill(p: *Pool, s: *Server) !void {
        try s.in.ensureUnusedCapacity(p.gpa, read_bytes);
        const n = try posix.read(platform.fdOfHandle(s.child.stdout.?.handle), s.in.unusedCapacitySlice());
        if (n == 0) return error.Closed;
        s.in.items.len += n;
        if (s.in.items.len > max_message) return error.TooLong;
    }

    /// The reply to `id`. What the server asks meanwhile gets an answer, and
    /// its late replies are dropped.
    fn receive(p: *Pool, comptime Result: type, arena: Allocator, s: *Server, id: i64, deadline: i64, comptime for_rename: bool) !Message(Result) {
        while (true) {
            if (for_rename and nowMs() >= deadline) return error.Timeout;
            while (try takeResult(Result, arena, p.gpa, &s.in)) |message| {
                if (for_rename and nowMs() >= deadline) return error.Timeout;
                if (message.method) |method| {
                    try p.respond(arena, s, message, method, if (for_rename) deadline else nowMs() + answer_ms, for_rename);
                } else if (message.id == .integer and message.id.integer == id) return message;
            }
            var fds = [_]posix.pollfd{.{ .fd = platform.fdOfHandle(s.child.stdout.?.handle), .events = posix.POLL.IN, .revents = 0 }};
            if (try posix.poll(&fds, @intCast(@max(0, deadline - nowMs()))) == 0) return error.Timeout;
            try p.fill(s);
        }
    }

    /// Answers what the server asks, and keeps the errors it announces.
    fn respond(p: *Pool, arena: Allocator, s: *Server, message: anytype, method: []const u8, until: i64, comptime for_rename: bool) !void {
        const its_id = message.id;
        if (its_id == .null) {
            if (!for_rename and std.mem.eql(u8, method, "textDocument/publishDiagnostics")) try s.files.published(arena, message.params);
            return;
        }
        const items = field(message.params, "items");
        if (items == .array and (!for_rename or std.mem.eql(u8, method, "workspace/configuration"))) {
            const nulls = try arena.alloc(?u8, items.array.items.len);
            @memset(nulls, null);
            try p.send(arena, s, .{ .id = its_id, .result = nulls }, until);
        } else if (for_rename and std.mem.eql(u8, method, "workspace/applyEdit")) {
            try p.send(arena, s, .{ .id = its_id, .result = .{
                .applied = false,
                .failureReason = "Return the edits in the rename response instead",
            } }, until);
        } else if (for_rename and std.mem.eql(u8, method, "workspace/workspaceFolders")) {
            const root = try fileUri(arena, try workingDir(arena, p.io));
            try p.send(arena, s, .{ .id = its_id, .result = .{.{ .uri = root, .name = "project" }} }, until);
        } else if (for_rename) {
            try p.send(arena, s, .{ .id = its_id, .@"error" = .{ .code = -32601, .message = "Method not supported" } }, until);
        } else {
            try p.send(arena, s, .{ .id = its_id, .result = @as(?u8, null) }, until);
        }
    }
};

/// A full semantic response has five integers per token. Keep them compact
/// rather than building a dynamic JSON value for each integer.
const TokenResult = struct {
    capabilities: Value = .null,
    data: ?[]const u32 = null,
};

fn Message(comptime Result: type) type {
    return struct {
        id: Value = .null,
        method: ?[]const u8 = null,
        params: Value = .null,
        result: ?Result = null,
        @"error": Value = .null,
    };
}

fn takeMessage(arena: Allocator, gpa: Allocator, in: *std.ArrayList(u8)) !?Message(TokenResult) {
    return takeResult(TokenResult, arena, gpa, in);
}

fn takeResult(comptime Result: type, arena: Allocator, gpa: Allocator, in: *std.ArrayList(u8)) !?Message(Result) {
    const head = std.mem.find(u8, in.items, "\r\n\r\n") orelse return null;
    var len: ?usize = null;
    var lines = std.mem.splitSequence(u8, in.items[0..head], "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], "content-length"))
            len = try std.fmt.parseInt(u32, std.mem.trim(u8, line[colon + 1 ..], " "), 10);
    }
    const end = head + 4 + (len orelse return error.BadMessage);
    if (end > max_message) return error.TooLong;
    if (in.items.len < end) return null;
    // Own strings before compacting the input; the large numeric array needs
    // no second copy of its wire representation.
    const message = try std.json.parseFromSliceLeaky(Message(Result), arena, in.items[head + 4 .. end], .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    try in.replaceRange(gpa, 0, end, &.{});
    return message;
}

/// Null for anything that isn't there, so lookups chain.
fn field(value: Value, name: []const u8) Value {
    return if (value == .object) value.object.get(name) orelse .null else .null;
}

const AppliedFix = struct {
    title: []const u8,
    path: []const u8,
};

pub const SafeAction = struct {
    title: []const u8,
    kind: []const u8,
    edit: Value,
};

fn isSafeKind(kind: []const u8) bool {
    return std.mem.eql(u8, kind, "source.organizeImports") or
        std.mem.eql(u8, kind, "quickfix") or
        std.mem.startsWith(u8, kind, "quickfix.");
}

fn supportsSafeCodeActions(provider: Value) bool {
    if (provider == .bool) return provider.bool;
    if (provider != .object) return false;
    const kinds = field(provider, "codeActionKinds");
    if (kinds != .array or kinds.array.items.len == 0) return true;
    for (kinds.array.items) |k| {
        if (k != .string) continue;
        if (isSafeKind(k.string) or std.mem.eql(u8, k.string, "source")) return true;
    }
    return false;
}

/// Accepts only safe, self-contained LSP CodeActions:
/// - must be a CodeAction object with an inline `edit` object and NO `command`
/// - must not be `disabled`
/// - must be `source.organizeImports`, OR `quickfix`/`quickfix.*` with `isPreferred == true`
pub fn selectSafeAction(item: Value) ?SafeAction {
    if (item != .object) return null;
    if (field(item, "command") != .null) return null;
    if (field(item, "disabled") != .null) return null;
    const edit = field(item, "edit");
    if (edit != .object) return null;
    const kind_val = field(item, "kind");
    if (kind_val != .string) return null;
    const kind = kind_val.string;
    const is_organize = std.mem.eql(u8, kind, "source.organizeImports");
    const is_quickfix = std.mem.eql(u8, kind, "quickfix") or std.mem.startsWith(u8, kind, "quickfix.");
    if (!is_organize and !is_quickfix) return null;
    if (is_quickfix) {
        const preferred = field(item, "isPreferred");
        if (preferred != .bool or !preferred.bool) return null;
    }
    const title_val = field(item, "title");
    const title = if (title_val == .string and title_val.string.len > 0) title_val.string else kind;
    return .{ .title = title, .kind = kind, .edit = edit };
}

fn pickSafeAction(items: []const Value) ?SafeAction {
    var fallback: ?SafeAction = null;
    for (items) |item| {
        const action = selectSafeAction(item) orelse continue;
        if (!std.mem.eql(u8, action.kind, "source.organizeImports")) return action;
        if (fallback == null) fallback = action;
    }
    return fallback;
}

fn workspaceRelative(arena: Allocator, root: []const u8, raw: []const u8) !?[]const u8 {
    if (raw.len == 0 or raw[raw.len - 1] == '/' or !std.unicode.utf8ValidateSlice(raw) or std.mem.findScalar(u8, raw, 0) != null) return null;
    var parts = std.mem.tokenizeScalar(u8, raw, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return null;
    const abs = try std.fs.path.resolve(arena, &.{ root, raw });
    if (std.mem.eql(u8, root, "/")) return if (abs.len > 1) abs[1..] else null;
    if (!std.mem.startsWith(u8, abs, root) or abs.len <= root.len + 1 or abs[root.len] != '/') return null;
    return abs[root.len + 1 ..];
}

fn clipLine(text: []const u8, limit: usize) []const u8 {
    const line = text[0 .. std.mem.findAny(u8, text, "\r\n") orelse text.len];
    if (line.len <= limit) return line;
    var end: usize = limit;
    while (end > 0 and line[end] & 0xC0 == 0x80) end -= 1;
    return line[0..end];
}

fn formatAppliedFixes(arena: Allocator, applied: []const AppliedFix) !?[]const u8 {
    if (applied.len == 0) return null;
    const max_shown = 5;
    var out: std.ArrayList(u8) = .empty;
    const suffix: []const u8 = if (applied.len == 1) "" else "es";
    try out.print(arena, "\n[cinnamon: language server auto-fix: applied {d} quick-fix{s}:", .{ applied.len, suffix });
    const shown = applied[0..@min(applied.len, max_shown)];
    for (shown, 0..) |fix, idx| {
        const sep: []const u8 = if (idx == 0) " " else ", ";
        try out.print(arena, "{s}{f} ({f})", .{
            sep,
            std.json.fmt(clipLine(fix.title, max_fix_title), .{}),
            std.json.fmt(clipLine(fix.path, max_fix_title), .{}),
        });
    }
    if (applied.len > shown.len) try out.print(arena, ", {d} more", .{applied.len - shown.len});
    try out.append(arena, ']');
    return out.items;
}

fn serverFor(path: []const u8) ?struct { usize, []const u8 } {
    const ext = std.fs.path.extension(path);
    if (ext.len < 2) return null;
    for (defs, 0..) |def, i| for (def.files) |f| if (std.ascii.eqlIgnoreCase(ext[1..], f[0])) return .{ i, f[1] };
    return null;
}

fn workingDir(arena: Allocator, io: Io) ![]const u8 {
    return std.process.currentPathAlloc(io, arena);
}

fn fileUri(arena: Allocator, path: []const u8) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll("file://");
    const plain = struct {
        fn ok(c: u8) bool {
            return std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "/-._~", c) != null;
        }
    };
    try std.Uri.Component.percentEncode(&out.writer, path, plain.ok);
    return out.written();
}

/// `from` moved `units` along its line, and never past it.
fn advance(text: []const u8, from: usize, units: usize, utf8: bool) usize {
    var at = from;
    var left = units;
    while (left > 0 and at < text.len and text[at] != '\n') {
        const len: usize = if (utf8) 1 else std.unicode.utf8ByteSequenceLength(text[at]) catch 1;
        left -|= if (len == 4) 2 else 1;
        at = @min(text.len, at + len);
    }
    return at;
}

/// One class for each byte of `text`.
fn classify(arena: Allocator, text: []const u8, data: []const u32, legend: []const Class, utf8: bool) ![]const u8 {
    const out = try arena.alloc(u8, text.len);
    @memset(out, 0);
    var at: usize = 0;
    var i: usize = 0;
    while (i + 5 <= data.len) : (i += 5) {
        const n = data[i..][0..4];
        for (0..n[0]) |_| at = 1 + (std.mem.findScalarPos(u8, text, at, '\n') orelse return out);
        at = advance(text, at, n[1], utf8);
        const end = advance(text, at, n[2], utf8);
        if (n[3] < legend.len) @memset(out[at..end], @backingInt(legend[n[3]]));
    }
    return out;
}

/// The marks of the lines a report shows, laid out as it shows them. Empty
/// when the file no longer has those lines there.
fn lineMarks(arena: Allocator, text: []const u8, all: []const u8, report: *const change.Report) ![]const u8 {
    var at: usize = 0;
    for (1..@max(1, report.line)) |_| at = 1 + (std.mem.findScalarPos(u8, text, at, '\n') orelse return "");
    var out: std.ArrayList(u8) = .empty;
    var it = report.iterator();
    var index: usize = 0;
    while (it.next()) |signed| : (index += 1) {
        if (index == report.gap()) for (0..report.hidden()) |_| {
            at = 1 + (std.mem.findScalarPos(u8, text, at, '\n') orelse return "");
        };
        if (signed[0] == '@') {
            const skip = std.fmt.parseInt(u32, signed[1..], 10) catch return "";
            for (0..skip) |_| at = 1 + (std.mem.findScalarPos(u8, text, at, '\n') orelse return "");
            continue;
        }
        if (signed[0] == ' ') {
            at = 1 + (std.mem.findScalarPos(u8, text, at, '\n') orelse return "");
            continue;
        }
        if (signed[0] != '+') continue;
        const wanted = signed[1..];
        if (at > text.len) return "";
        const end = std.mem.findScalarPos(u8, text, at, '\n') orelse text.len;
        var shown: std.ArrayList(u8) = .empty;
        const from = out.items.len;
        for (text[at..end], all[at..end]) |c, mark| {
            // The same trades the report makes.
            const piece: []const u8 = switch (c) {
                '\t' => "    ",
                '\r' => "",
                else => &.{c},
            };
            try shown.appendSlice(arena, piece);
            try out.appendNTimes(arena, mark, piece.len);
        }
        if (!std.mem.eql(u8, shown.items, wanted)) {
            const cut = "…";
            if (!std.mem.endsWith(u8, wanted, cut)) return "";
            const kept = wanted.len - cut.len;
            if (!std.mem.startsWith(u8, shown.items, wanted[0..kept])) return "";
            out.shrinkRetainingCapacity(from + kept);
            try out.appendNTimes(arena, 0, cut.len);
        }
        at = end + 1;
    }
    return out.items;
}

const bins = [_][]const u8{ "bin", "node_modules/.bin" };

/// The user's own server first, then one `cin lsp install` put here.
fn locate(arena: Allocator, io: Io, env: *const std.process.Environ.Map, name: []const u8) !?[]const u8 {
    var dirs = std.mem.tokenizeScalar(u8, env.get("PATH") orelse "", ':');
    while (dirs.next()) |dir| {
        const path = try std.fs.path.join(arena, &.{ dir, name });
        Io.Dir.cwd().access(io, path, .{ .execute = true }) catch continue;
        return path;
    }
    const own = Trace.statePath(arena, env, "lsp") catch return null;
    for (bins) |bin| {
        const path = try std.fs.path.join(arena, &.{ own, bin, name });
        Io.Dir.cwd().access(io, path, .{ .execute = true }) catch continue;
        return path;
    }
    return null;
}

const rename_ms = 10_000;

fn renameFailure(err: *Io.Writer, step: []const u8, server: []const u8, why: anyerror) !u8 {
    const hint: []const u8 = switch (why) {
        error.Timeout, error.Stuck => "timed out after 10 seconds; retry after the project is ready",
        error.Closed => "closed the connection; check that the server starts in this project",
        error.FileNotFound => "not found; check PATH or run cin lsp install",
        error.NoRename => "server does not advertise rename support",
        error.BadEncoding => "server selected an unsupported position encoding",
        else => @errorName(why),
    };
    try err.print("cinnamon: rename: {s} ({s}): {s}\n", .{ step, server, hint });
    try err.flush();
    return 1;
}

fn serverRejection(err: *Io.Writer, server: []const u8, rejection: Value) !u8 {
    try err.print("cinnamon: rename: {s} rejected the request: ", .{server});
    try std.json.Stringify.value(if (field(rejection, "message") == .null) rejection else field(rejection, "message"), .{}, err);
    try err.writeByte('\n');
    try err.flush();
    return 1;
}

/// One independent server session: rename does not require semantic tokens.
pub fn runRename(gpa: Allocator, arena: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Io.Writer, err: *Io.Writer, args: []const []const u8) !u8 {
    const apply = args.len > 0 and std.mem.eql(u8, args[0], "--apply");
    const operands = args[@intFromBool(apply)..];
    const line, const column = renameArgs(operands) orelse {
        try err.writeAll("cinnamon: usage: lsp rename [--apply] PATH LINE COLUMN NEW_NAME (line and UTF-8 byte column are 1-based)\n");
        try err.flush();
        return 2;
    };
    const cwd = try workingDir(arena, io);
    var plan: rename.Plan = .{ .a = arena, .gpa = gpa, .io = io, .cwd = cwd, .root = .cwd(), .err = err };
    const target = plan.target(operands[0]) catch |why| return plan.failure(operands[0], why);
    const i, const language = serverFor(target.path) orelse {
        try err.writeAll("cinnamon: rename: no language server configured for this file extension\n");
        try err.flush();
        return 1;
    };
    const position = rename.requestPosition(target.text, line, column) catch |why| {
        try err.print("cinnamon: rename: line {d}, UTF-8 byte column {d} is not on a character boundary in the file ({t})\n", .{ line, column, why });
        try err.flush();
        return 2;
    };
    var pool: Pool = .{ .gpa = gpa, .io = io, .env = env };
    defer pool.stop();
    const deadline = nowMs() + rename_ms;
    const server = defs[i].argv[0];
    pool.start(arena, i, true, deadline) catch |why| return renameFailure(err, "starting language server", server, why);
    const s = &pool.servers[i].?;
    const hello = pool.receive(Value, arena, s, 1, deadline, true) catch |why| return renameFailure(err, "initializing", server, why);
    if (hello.@"error" != .null) return serverRejection(err, server, hello.@"error");
    const capabilities = field(hello.result orelse .null, "capabilities");
    const provider = field(capabilities, "renameProvider");
    if (!(provider == .bool and provider.bool) and provider != .object) return renameFailure(err, "initializing", server, error.NoRename);
    const encoding = rename.Encoding.parse(field(capabilities, "positionEncoding")) orelse return renameFailure(err, "initializing", server, error.BadEncoding);
    plan.encoding = encoding;
    const uri = try fileUri(arena, try std.fs.path.join(arena, &.{ cwd, target.path }));
    pool.send(arena, s, .{ .method = "initialized", .params = struct {}{} }, deadline) catch |why| return renameFailure(err, "notifying initialization", server, why);
    pool.send(arena, s, .{ .method = "textDocument/didOpen", .params = .{
        .textDocument = .{ .uri = uri, .languageId = language, .version = rename.open_version, .text = target.text },
    } }, deadline) catch |why| return renameFailure(err, "opening file", server, why);
    pool.send(arena, s, .{ .id = 2, .method = "textDocument/rename", .params = .{
        .textDocument = .{ .uri = uri },
        .position = .{ .line = line - 1, .character = position.units(encoding) },
        .newName = operands[3],
    } }, deadline) catch |why| return renameFailure(err, "requesting rename", server, why);
    const reply = pool.receive(Value, arena, s, 2, deadline, true) catch |why| return renameFailure(err, "waiting for rename", server, why);
    pool.stop();
    if (reply.@"error" != .null) return serverRejection(err, server, reply.@"error");
    const edit = reply.result orelse {
        try err.print("cinnamon: rename: {s} returned no workspace edit; check that the position names a renamable symbol\n", .{server});
        try err.flush();
        return 1;
    };
    if (!try plan.collect(target, edit)) return 1;
    return plan.finish(target, env, out, apply);
}

fn renameArgs(args: []const []const u8) ?struct { usize, usize } {
    if (args.len != 4 or args[0].len == 0 or args[3].len == 0 or !std.unicode.utf8ValidateSlice(args[3])) return null;
    for (args[3]) |c| if (std.ascii.isControl(c)) return null;
    for (args[1..3]) |str| {
        if (str.len == 0) return null;
        for (str) |c| if (!std.ascii.isDigit(c)) return null;
    }
    const line = std.fmt.parseInt(usize, args[1], 10) catch return null;
    const column = std.fmt.parseInt(usize, args[2], 10) catch return null;
    return if (line == 0 or column == 0) null else .{ line, column };
}

// -- cin lsp --------------------------------------------------------------

/// What each server is installed with. `$1` is sairen's own directory.
const Recipe = struct { needs: []const u8, script: []const u8 };
const recipes = [defs.len]Recipe{
    .{ .needs = "zig", .script = "" }, // see installZls
    .{ .needs = "rustup", .script = "rustup component add rust-analyzer" },
    .{ .needs = "go", .script = "GOBIN=\"$1/bin\" go install golang.org/x/tools/gopls@latest" },
    // TypeScript 7 has no tsserver, which this server runs.
    .{ .needs = "npm", .script = "npm install --no-audit --no-fund --prefix \"$1\" typescript@5 typescript-language-server" },
    .{ .needs = "npm", .script = "npm install --no-audit --no-fund --prefix \"$1\" basedpyright" },
    .{ .needs = "uv", .script = "UV_TOOL_DIR=\"$1/uv\" UV_TOOL_BIN_DIR=\"$1/bin\" uv tool install clangd" },
};

const Cli = struct {
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    out: *Io.Writer,
    dir: []const u8,

    fn capture(c: Cli, argv: []const []const u8) ![]const u8 {
        const r = try std.process.run(c.arena, c.io, .{
            .argv = argv,
            .stdout_limit = .limited(max_capture_bytes),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(capture_wait_s), .clock = .awake } },
        });
        if (!r.term.success()) return error.CommandFailed;
        return std.mem.trim(u8, r.stdout, " \r\n");
    }

    /// Installed and able to run: rustup leaves a stand-in on PATH for a
    /// component that isn't there.
    fn working(c: Cli, i: usize) !?[]const u8 {
        const path = try locate(c.arena, c.io, c.env, defs[i].argv[0]) orelse return null;
        if (i == 1) _ = c.capture(&.{ path, "--version" }) catch return null;
        return path;
    }

    fn sh(c: Cli, script: []const u8, args: []const []const u8) !void {
        try c.out.flush();
        var child = try std.process.spawn(c.io, .{
            .argv = try std.mem.concat(c.arena, []const u8, &.{ &.{ "sh", "-ec", script, "sairen" }, args }),
            .stdin = .ignore,
        });
        if (!(try child.wait(c.io)).success()) return error.CommandFailed;
    }

    /// The build made for this compiler, checked against its published hash.
    fn installZls(c: Cli) !void {
        const version = try std.mem.replaceOwned(u8, c.arena, try c.capture(&.{ "zig", "version" }), "+", "%2B");
        const url = try std.fmt.allocPrint(c.arena, "https://releases.zigtools.org/v1/zls/select-version?zig_version={s}&compatibility=only-runtime", .{version});
        const release = try std.json.parseFromSliceLeaky(Value, c.arena, try c.capture(&.{ "curl", "-fsSL", url }), .{});
        const build = field(release, @tagName(@import("builtin").cpu.arch) ++ "-" ++ @tagName(@import("builtin").os.tag));
        const tarball = field(build, "tarball");
        const hash = field(build, "shasum");
        if (tarball != .string or hash != .string) return error.NoBuildForThisZig;
        try c.sh(
            \\tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
            \\curl -fsSL -o "$tmp/zls.tar.xz" "$2"
            \\sum=sha256sum; command -v sha256sum >/dev/null || sum='shasum -a 256'
            \\echo "$3  $tmp/zls.tar.xz" | $sum -c - >/dev/null
            \\tar -xJf "$tmp/zls.tar.xz" -C "$tmp"
            \\install -m755 "$(find "$tmp" -type f -name zls)" "$1/bin/zls"
        , &.{ c.dir, tarball.string, hash.string });
    }

    fn install(c: Cli, i: usize) !bool {
        const def = defs[i];
        if (try c.working(i)) |path| {
            try c.out.print("✓ {s}: {s}\n", .{ def.name, path });
            return true;
        }
        const recipe = recipes[i];
        if (try locate(c.arena, c.io, c.env, recipe.needs) == null) {
            try c.out.print("- {s}: skipped; installing {s} needs {s}\n", .{ def.name, def.argv[0], recipe.needs });
            return true;
        }
        try c.out.print("  {s}: installing {s}\n", .{ def.name, def.argv[0] });
        try c.out.flush();
        var why: anyerror = error.StillMissing;
        if (if (i == 0) c.installZls() else c.sh(recipe.script, &.{c.dir})) |_| {
            if (try c.working(i)) |path| {
                try c.out.print("✓ {s}: {s}\n", .{ def.name, path });
                return true;
            }
        } else |err| why = err;
        try c.out.print("✗ {s}: couldn't install {s} ({t})\n", .{ def.name, def.argv[0], why });
        return false;
    }
};

/// `cin lsp` lists the servers; `cin lsp install [LANGUAGE...]` adds the
/// missing ones.
pub fn run(arena: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Io.Writer, err: *Io.Writer, args: []const []const u8) !u8 {
    const c: Cli = .{ .arena = arena, .io = io, .env = env, .out = out, .dir = try Trace.statePath(arena, env, "lsp") };
    if (args.len == 0) {
        for (defs, 0..) |def, i| if (try c.working(i)) |path|
            try out.print("✓ {s}: {s}\n", .{ def.name, path })
        else
            try out.print("- {s}: {s} isn't installed\n", .{ def.name, def.argv[0] });
        try out.flush();
        return 0;
    }
    var wanted: [defs.len]bool = @splat(args.len == 1);
    var known = std.mem.eql(u8, args[0], "install");
    for (args[1..]) |name| {
        for (defs, 0..) |def, i| {
            if (!std.mem.eql(u8, name, def.name)) continue;
            wanted[i] = true;
            break;
        } else known = false;
    }
    if (!known) {
        try err.writeAll("cinnamon: usage: cin lsp [install [zig|rust|go|typescript|python|c]...]\n");
        try err.flush();
        return 2;
    }
    var dir = try Io.Dir.cwd().createDirPathOpen(io, try std.fs.path.join(arena, &.{ c.dir, "bin" }), .{});
    dir.close(io);
    var ok = true;
    for (wanted, 0..) |want, i| if (want and !try c.install(i)) {
        ok = false;
    };
    try out.flush();
    return if (ok) 0 else 1;
}

test "tokens land on the lines a card shows, in either encoding" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text = "x\n\t\"😀\" fn\n";
    const legend = [_]Class{ .none, .keyword };
    const report = change.Report.parse("write\t1\t0\t2\t0\ta.zig\t0\t1\t+    \"😀\" fn").?;
    // The emoji is two UTF-16 units and four bytes.
    for ([_][]const u8{ "[1,6,2,1,0]", "[1,8,2,1,0]" }, [_]bool{ false, true }) |json, utf8| {
        const data = try std.json.parseFromSliceLeaky([]const u32, a, json, .{});
        const all = try classify(a, text, data, &legend, utf8);
        try testing.expectEqualSlices(u8, &(@as([11]u8, @splat(0)) ++ [_]u8{ 1, 1 }), try lineMarks(a, text, all, &report));
        // The file moved on since the report.
        try testing.expectEqualStrings("", try lineMarks(a, "x\nother line\n", all, &report));
    }
    // A long write's last lines keep their marks past the gap.
    const long = change.Report.parse("write\t1\t0\t1\t0\ta.zig\t0\t8\t+1\t+2\t+3\t+6\t+7\t+8").?;
    try testing.expectEqualStrings("abcfgh", try lineMarks(a, "1\n2\n3\n4\n5\n6\n7\n8\n", "a.b.c.d.e.f.g.h.", &long));
    // Hostile positions stay inside the text.
    const wild = [_]u32{ 0, 99, 99, 1, 0, 1, 4000000000, 9, 9, 0, 7, 0, 1, 1, 0 };
    _ = try classify(a, text, &wild, &legend, false);
}

test "messages are taken whole, in order" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var in: std.ArrayList(u8) = .empty;
    try in.appendSlice(a, "Content-Length: 8\r\n\r\n{\"id\":1}content-length: 8\r\n\r\n{\"id\"");
    try testing.expectEqual(1, (try takeMessage(a, a, &in)).?.id.integer);
    try testing.expect(try takeMessage(a, a, &in) == null);
    try in.appendSlice(a, ":2}");
    try testing.expectEqual(2, (try takeMessage(a, a, &in)).?.id.integer);
    try testing.expectEqualStrings("file:///a%20b/c.zig", try fileUri(a, "/a b/c.zig"));
}

test "semantic replies fit a small scratch buffer and survive input reuse" {
    var payload_buf: [11000]u8 = undefined;
    var w = Io.Writer.fixed(&payload_buf);
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"resultId\":\"a\",\"data\":[");
    for (0..999) |_| try w.writeAll("0,1,2,3,0,");
    try w.writeAll("0,1,2,3,0]}}");
    const body = w.buffered();
    var buf: [64 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buf);
    const gpa = std.testing.allocator;
    var in: std.ArrayList(u8) = .empty;
    defer in.deinit(gpa);
    const request = "{\"method\":\"workspace/configuration\",\"id\":\"abc\",\"params\":{\"items\":[{}]}}";
    for ([_][]const u8{ request, body }) |payload|
        try in.print(gpa, "Content-Length: {d}\r\n\r\n{s}", .{ payload.len, payload });
    const req = (try takeMessage(fixed.allocator(), gpa, &in)).?;
    try std.testing.expectEqualStrings("abc", req.id.string);
    try std.testing.expectEqualStrings("workspace/configuration", req.method.?);
    const reply = (try takeMessage(fixed.allocator(), gpa, &in)).?;
    const data = reply.result.?.data.?;
    try std.testing.expectEqual(5000, data.len);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3, 0 }, data[4995..]);
}

test "selectSafeAction filters quick-fix and organizeImports actions strictly" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // Accepted: preferred quickfix with inline edit and no command.
    const good_qf = try std.json.parseFromSliceLeaky(Value, a,
        \\{"title":"Add missing import","kind":"quickfix","isPreferred":true,"edit":{"changes":{}}}
    , .{});
    const picked_qf = selectSafeAction(good_qf).?;
    try testing.expectEqualStrings("Add missing import", picked_qf.title);
    try testing.expectEqualStrings("quickfix", picked_qf.kind);

    // Accepted: quickfix subtype with isPreferred=true.
    const good_sub = try std.json.parseFromSliceLeaky(Value, a,
        \\{"title":"Fix import","kind":"quickfix.missingImport","isPreferred":true,"edit":{"changes":{}}}
    , .{});
    try testing.expect(selectSafeAction(good_sub) != null);

    // Accepted: source.organizeImports with inline edit and no command (even without isPreferred).
    const good_org = try std.json.parseFromSliceLeaky(Value, a,
        \\{"title":"Organize imports","kind":"source.organizeImports","edit":{"changes":{}}}
    , .{});
    try testing.expectEqualStrings("source.organizeImports", selectSafeAction(good_org).?.kind);

    // Rejected cases.
    const rejected = [_][]const u8{
        // Command-only object
        \\{"title":"Run fix","command":"fix.it","arguments":[]}
        ,
        // CodeAction with follow-up command
        \\{"title":"Fix and run","kind":"quickfix","isPreferred":true,"edit":{"changes":{}},"command":{"title":"run","command":"x"}}
        ,
        // Requires codeAction/resolve (no inline edit)
        \\{"title":"Deferred fix","kind":"quickfix","isPreferred":true}
        ,
        // Non-preferred quickfix
        \\{"title":"Maybe fix","kind":"quickfix","isPreferred":false,"edit":{"changes":{}}}
        ,
        // Missing isPreferred on quickfix
        \\{"title":"Unpreferred fix","kind":"quickfix","edit":{"changes":{}}}
        ,
        // Disabled action
        \\{"title":"Disabled","kind":"source.organizeImports","disabled":{"reason":"no"},"edit":{"changes":{}}}
        ,
        // Unsafe kind (refactor)
        \\{"title":"Extract function","kind":"refactor.extract","isPreferred":true,"edit":{"changes":{}}}
        ,
    };
    for (rejected) |raw| {
        const val = try std.json.parseFromSliceLeaky(Value, a, raw, .{});
        try testing.expect(selectSafeAction(val) == null);
    }

    // pickSafeAction prefers a safe quickfix over organizeImports.
    const list = try std.json.parseFromSliceLeaky(Value, a,
        \\[{"title":"Organize imports","kind":"source.organizeImports","edit":{"changes":{}}},
        \\ {"title":"Add import","kind":"quickfix","isPreferred":true,"edit":{"changes":{}}}]
    , .{});
    try testing.expectEqualStrings("Add import", pickSafeAction(list.array.items).?.title);

    // Capability check.
    try testing.expect(supportsSafeCodeActions(.{ .bool = true }));
    try testing.expect(!supportsSafeCodeActions(.{ .bool = false }));
    try testing.expect(!supportsSafeCodeActions(.null));
    const cap_refactor = try std.json.parseFromSliceLeaky(Value, a, "{\"codeActionKinds\":[\"refactor\"]}", .{});
    try testing.expect(!supportsSafeCodeActions(cap_refactor));
    const cap_source = try std.json.parseFromSliceLeaky(Value, a, "{\"codeActionKinds\":[\"source\"]}", .{});
    try testing.expect(supportsSafeCodeActions(cap_source));

    // Formatting note.
    const note = (try formatAppliedFixes(a, &.{.{ .title = "Add\nimport", .path = "a.ts" }})).?;
    try testing.expectEqualStrings("\n[cinnamon: language server auto-fix: applied 1 quick-fix: \"Add\" (\"a.ts\")]", note);
}
