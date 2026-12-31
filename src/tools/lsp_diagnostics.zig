//! What a language server last said is wrong with each file, and which of it
//! the model hasn't heard. It keeps the books for `lsp.zig`: a wrong answer
//! is worse than none here, so anything that might describe older text is
//! dropped or asked for again.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Diagnostics = @This();
const Str = []const u8;

const max_docs = 4096;
const max_errors = 500;
const max_text = 200;
const max_meta = 64;
const max_shown = 5;
/// A server that leaves versions out is taken to have finished with a text
/// once it published for it, or once this long has passed.
const settled_ms = 5000;

pub const Position = struct {
    line: u32 = 0,
    character: u32 = 0,
};

pub const Range = struct {
    start: Position = .{},
    end: Position = .{},
};

pub const Code = union(enum) {
    none,
    int: i64,
    str: Str,
};

pub const Error = struct {
    line: usize,
    message: Str,
    /// Its source line, so an error stays the same one when lines move.
    /// Zero when the text isn't known.
    source: u32,
    range: Range = .{},
    severity: u8 = 1,
    code: Code = .none,
    diag_source: ?Str = null,

    pub fn jsonStringify(e: Error, out: *std.json.Stringify) !void {
        try out.beginObject();
        try out.objectField("range");
        try out.write(e.range);
        try out.objectField("severity");
        try out.write(e.severity);
        switch (e.code) {
            .none => {},
            .int => |n| {
                try out.objectField("code");
                try out.write(n);
            },
            .str => |s| {
                try out.objectField("code");
                try out.write(s);
            },
        }
        if (e.diag_source) |src| {
            try out.objectField("source");
            try out.write(src);
        }
        try out.objectField("message");
        try out.write(e.message);
        try out.endObject();
    }
};

const Set = struct {
    arena: std.heap.ArenaAllocator,
    items: []const Error,
    /// Lines in the file, for telling how far an edit moved the rest.
    lines: usize,
    /// More errors than are kept, so nothing can be called new against it.
    full: bool,
};

pub const Stamp = struct {
    size: u64 = 0,
    mtime: i96 = 0,

    pub fn of(stat: std.Io.File.Stat) Stamp {
        return .{ .size = stat.size, .mtime = stat.mtime.nanoseconds };
    }
};

pub const Doc = struct {
    path: Str,
    language: Str = "",
    open: bool = false,
    version: i64 = 0,
    /// The version opened by a read, before anything changed it.
    base: i64 = 0,
    sent_ms: i64 = 0,
    /// The project's state when the current version went out.
    epoch: u64 = 0,
    stamp: Stamp = .{},
    hash: u64 = 0,
    lines: []const u32 = &.{},
    /// The current version has been published for.
    answered: bool = false,
    /// Whether a publish without a version can be believed.
    trusted: bool = true,
    wanted: bool = false,
    /// Published and not yet weighed against `known`.
    latest: ?Set = null,
    /// What the model has been told, or was there before it edited.
    known: ?Set = null,
};

gpa: Allocator,
docs: std.StringArrayHashMapUnmanaged(*Doc) = .empty,
/// Counts changes to any file's text. An answer to a version sent before
/// the last change may be about a project that no longer exists.
epoch: u64 = 0,

pub fn deinit(d: *Diagnostics) void {
    for (d.docs.values()) |doc| {
        clear(&doc.latest);
        clear(&doc.known);
        d.gpa.free(doc.lines);
        d.gpa.free(doc.path);
        d.gpa.destroy(doc);
    }
    d.docs.deinit(d.gpa);
}

fn clear(set: *?Set) void {
    if (set.*) |*s| s.arena.deinit();
    set.* = null;
}

fn replace(slot: *?Set, set: Set) void {
    clear(slot);
    slot.* = set;
}

/// The path's record. It stays where it is as others are added.
pub fn get(d: *Diagnostics, path: Str) !*Doc {
    if (d.docs.get(path)) |doc| return doc;
    const doc = try d.gpa.create(Doc);
    errdefer d.gpa.destroy(doc);
    doc.* = .{ .path = try d.gpa.dupe(u8, path) };
    errdefer d.gpa.free(doc.path);
    try d.docs.put(d.gpa, doc.path, doc);
    return doc;
}

pub const Why = enum {
    /// Opened as it was on disk.
    read,
    /// The text may have changed.
    edit,
    /// Only to have the server answer for the project as it is now.
    again,
};

/// Notes that `text` is about to be sent as the document's next version.
pub fn sending(d: *Diagnostics, doc: *Doc, text: Str, stamp: Stamp, why: Why, now: i64) !void {
    const hash = std.hash.Wyhash.hash(0, text);
    if (why == .edit and (!doc.open or hash != doc.hash)) d.epoch += 1;
    var lines: std.ArrayList(u32) = .empty;
    errdefer lines.deinit(d.gpa);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const sum: u32 = @truncate(std.hash.Wyhash.hash(0, std.mem.trim(u8, line, " \t\r")));
        try lines.append(d.gpa, @max(1, sum));
    }
    const kept = try lines.toOwnedSlice(d.gpa);
    d.gpa.free(doc.lines);
    doc.lines = kept;
    doc.trusted = doc.version == 0 or (doc.trusted and doc.answered) or now - doc.sent_ms >= settled_ms;
    doc.version += 1;
    if (why == .read) doc.base = doc.version;
    doc.open = true;
    doc.sent_ms = now;
    doc.epoch = d.epoch;
    doc.stamp = stamp;
    doc.hash = hash;
    doc.answered = false;
    // It was about the version this replaces.
    clear(&doc.latest);
}

pub fn closed(d: *Diagnostics, doc: *Doc) void {
    d.epoch += 1;
    doc.open = false;
    doc.wanted = false;
    clear(&doc.latest);
}

/// The answer covers this version and every other file as last sent.
fn current(d: *const Diagnostics, doc: *const Doc) bool {
    return doc.open and doc.answered and doc.epoch == d.epoch;
}

pub fn waiting(d: *const Diagnostics) bool {
    for (d.docs.values()) |doc| if (doc.wanted and !d.current(doc)) return true;
    return false;
}

/// Diagnostics for `doc` if the server has answered for its current text
/// and project state. Valid until `doc` is next updated.
pub fn currentDiagnostics(d: *const Diagnostics, doc: *const Doc) []const Error {
    if (!d.current(doc)) return &.{};
    const set = doc.latest orelse doc.known orelse return &.{};
    return set.items;
}

fn field(value: Value, name: Str) Value {
    return if (value == .object) value.object.get(name) orelse .null else .null;
}

/// Servers escape paths differently, so they're compared decoded.
fn pathOf(arena: Allocator, uri: Value) !?Str {
    if (uri != .string or !std.mem.startsWith(u8, uri.string, "file:///")) return null;
    const path = std.Uri.percentDecodeInPlace(try arena.dupe(u8, uri.string["file://".len..]));
    if (path.len > std.fs.max_path_bytes or !std.unicode.utf8ValidateSlice(path) or std.mem.findScalar(u8, path, 0) != null) return null;
    return path;
}

fn clip(text: Str) Str {
    const line = text[0 .. std.mem.findAny(u8, text, "\r\n") orelse text.len];
    if (line.len <= max_text) return line;
    var end: usize = max_text;
    while (end > 0 and line[end] & 0xC0 == 0x80) end -= 1;
    return line[0..end];
}

fn parsePos(value: Value) ?Position {
    const line = field(value, "line");
    if (line != .integer or line.integer < 0 or line.integer > std.math.maxInt(u32)) return null;
    const character = field(value, "character");
    const ch: u32 = if (character == .integer and character.integer >= 0 and character.integer <= std.math.maxInt(u32))
        @intCast(character.integer)
    else
        0;
    return .{ .line = @intCast(line.integer), .character = ch };
}

fn parse(d: *Diagnostics, doc: *const Doc, list: []const Value) !Set {
    var set: Set = .{ .arena = .init(d.gpa), .items = &.{}, .lines = doc.lines.len, .full = false };
    errdefer set.arena.deinit();
    const a = set.arena.allocator();
    var items: std.ArrayList(Error) = .empty;
    for (list) |item| {
        const severity = field(item, "severity");
        const message = field(item, "message");
        const range_val = field(item, "range");
        if (severity != .integer or severity.integer != 1 or message != .string) continue;
        const start = parsePos(field(range_val, "start")) orelse continue;
        const end_raw = parsePos(field(range_val, "end")) orelse start;
        const end = if (end_raw.line > start.line or (end_raw.line == start.line and end_raw.character >= start.character))
            end_raw
        else
            start;
        if (items.items.len == max_errors) {
            set.full = true;
            break;
        }
        const code_val = field(item, "code");
        const code: Code = switch (code_val) {
            .integer => |n| .{ .int = n },
            .string => |s| if (s.len <= max_meta and std.unicode.utf8ValidateSlice(s)) .{ .str = try a.dupe(u8, s) } else .none,
            else => .none,
        };
        const source_val = field(item, "source");
        const diag_source: ?Str = if (source_val == .string and source_val.string.len <= max_meta and std.unicode.utf8ValidateSlice(source_val.string))
            try a.dupe(u8, source_val.string)
        else
            null;
        const at: usize = @intCast(start.line);
        try items.append(a, .{
            .line = at + 1,
            .message = try a.dupe(u8, clip(message.string)),
            .source = if (at < doc.lines.len) doc.lines[at] else 0,
            .range = .{ .start = start, .end = end },
            .severity = @intCast(severity.integer),
            .code = code,
            .diag_source = diag_source,
        });
    }
    set.items = items.items;
    return set;
}

/// Takes in one `textDocument/publishDiagnostics`.
pub fn published(d: *Diagnostics, arena: Allocator, params: Value) !void {
    const list = field(params, "diagnostics");
    if (list != .array) return;
    const path = try pathOf(arena, field(params, "uri")) orelse return;
    if (!d.docs.contains(path) and d.docs.count() >= max_docs) return;
    const doc = try d.get(path);
    if (!doc.open) {
        // Whatever was wrong before the first edit isn't the edit's doing.
        const set = try d.parse(doc, list.array.items);
        return replace(if (d.epoch == 0) &doc.known else &doc.latest, set);
    }
    const version = field(params, "version");
    if (version == .integer and version.integer != doc.version) {
        // Too late to describe the file, but still how it was before.
        if (doc.known == null and doc.base != 0 and version.integer == doc.base)
            doc.known = try d.parse(doc, list.array.items);
        return;
    }
    if (version != .integer and !doc.trusted) return;
    const set = try d.parse(doc, list.array.items);
    doc.answered = true;
    const before = doc.base == doc.version and doc.epoch == d.epoch and doc.latest == null;
    replace(if (before) &doc.known else &doc.latest, set);
}

/// Errors in `now` that `base` doesn't have, in order.
fn fresh(arena: Allocator, now: Set, base: Set) ![]const Error {
    if (base.full) return &.{};
    const old = try arena.alloc(bool, now.items.len);
    @memset(old, false);
    const used = try arena.alloc(bool, base.items.len);
    @memset(used, false);
    // The surest matches first, so of two alike the moved one stays old.
    for (0..3) |pass| for (now.items, old) |e, *is_old| {
        if (is_old.*) continue;
        for (base.items, used) |b, *is_used| {
            if (is_used.* or !std.mem.eql(u8, e.message, b.message)) continue;
            const in_place = e.line == b.line or e.line + base.lines == b.line + now.lines;
            const same = e.source == b.source;
            if (!switch (pass) {
                0 => same and in_place,
                1 => same,
                else => in_place or e.source == 0 or b.source == 0,
            }) continue;
            is_old.* = true;
            is_used.* = true;
            break;
        }
    };
    var out: std.ArrayList(Error) = .empty;
    for (now.items, old) |e, is_old| if (!is_old) try out.append(arena, e);
    return out.items;
}

/// Files the server found something new in without being sent them since
/// the last change. What it said may be out of date, so the caller sends
/// them for a sure answer.
pub fn others(d: *Diagnostics, arena: Allocator, root: Str) ![]const *Doc {
    var out: std.ArrayList(*Doc) = .empty;
    for (d.docs.values()) |doc| {
        if (doc.wanted or out.items.len == max_shown) continue;
        const latest = doc.latest orelse continue;
        const news = if (doc.known) |known| (try fresh(arena, latest, known)).len > 0 else latest.items.len > 0;
        if (news and under(root, doc.path) != null) try out.append(arena, doc);
    }
    return out.items;
}

/// It can't be asked about, so what was said of it is no use.
pub fn forget(doc: *Doc) void {
    clear(&doc.latest);
}

fn under(root: Str, path: Str) ?Str {
    if (!std.mem.startsWith(u8, path, root)) return null;
    const rest = path[root.len..];
    return if (std.mem.endsWith(u8, root, "/")) rest else if (rest.len > 1 and rest[0] == '/') rest[1..] else null;
}

pub const Found = struct { path: Str, line: usize, message: Str };

/// Moves what is current and unheard into `new`, or `now` for a file with
/// nothing to compare against, copied to `arena`.
pub fn collect(d: *Diagnostics, arena: Allocator, new: *std.ArrayList(Found), now: *std.ArrayList(Found)) !void {
    for (d.docs.values()) |doc| {
        if (!doc.wanted) continue;
        doc.wanted = false;
        if (!d.current(doc)) continue;
        const latest = doc.latest orelse continue;
        const errors = if (doc.known) |known| try fresh(arena, latest, known) else latest.items;
        const out = if (doc.known == null) now else new;
        for (errors) |e| try out.append(arena, .{
            .path = try arena.dupe(u8, doc.path),
            .line = e.line,
            .message = try arena.dupe(u8, e.message),
        });
        doc.latest = null;
        replace(&doc.known, latest);
    }
}

/// One line for the end of a tool result; null when there's nothing to say.
pub fn note(arena: Allocator, root: Str, new: []const Found, now: []const Found) !?Str {
    if (new.len + now.len == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "\n[cinnamon: language server:");
    var room: usize = max_shown;
    for ([_][]const Found{ new, now }, [_]bool{ true, false }) |list, is_new| {
        if (list.len == 0) continue;
        const s: Str = if (list.len == 1) "" else "s";
        if (is_new)
            try out.print(arena, " {d} new error{s}:", .{ list.len, s })
        else
            try out.print(arena, " {d} error{s} now, with no earlier check to compare:", .{ list.len, s });
        const shown = list[0..@min(list.len, room)];
        room -= shown.len;
        for (shown) |f| {
            const path = clip(under(root, f.path) orelse f.path);
            try out.print(arena, " {f}:{d} {f};", .{ std.json.fmt(path, .{}), f.line, std.json.fmt(f.message, .{}) });
        }
        if (list.len > shown.len) try out.print(arena, " {d} more;", .{list.len - shown.len});
    }
    out.items[out.items.len - 1] = ']';
    return out.items;
}

const testing = std.testing;

/// `errors` is a list of line and message pairs.
fn say(d: *Diagnostics, a: Allocator, path: Str, version: ?i64, errors: []const struct { usize, Str }) !void {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{{\"uri\":\"file://{s}\",\"diagnostics\":[", .{path});
    for (errors) |e| try out.print(a, "{{\"severity\":1,\"range\":{{\"start\":{{\"line\":{d}}}}},\"message\":{f}}},", .{ e[0] - 1, std.json.fmt(e[1], .{}) });
    try out.appendSlice(a, "{\"severity\":2,\"range\":{\"start\":{\"line\":0}},\"message\":\"only a warning\"}]");
    if (version) |v| try out.print(a, ",\"version\":{d}", .{v});
    try out.append(a, '}');
    try d.published(a, try std.json.parseFromSliceLeaky(Value, a, out.items, .{}));
}

fn told(d: *Diagnostics, a: Allocator, path: Str) !Str {
    (try d.get(path)).wanted = true;
    var new: std.ArrayList(Found) = .empty;
    var now: std.ArrayList(Found) = .empty;
    try d.collect(a, &new, &now);
    return try note(a, "/p", new.items, now.items) orelse "";
}

test "only errors the file didn't have are new, wherever its lines moved" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diagnostics = .{ .gpa = testing.allocator };
    defer d.deinit();
    const doc = try d.get("/p/a b.ts");
    try d.sending(doc, "old()\nx\n", .{}, .read, 0);
    try d.say(a, "/p/a%20b.ts", 1, &.{.{ 1, "bad" }});
    try testing.expectEqualStrings("", try d.told(a, doc.path));
    // The same message on a line above the old one.
    try d.sending(doc, "new()\nold()\nx\n", .{}, .edit, 1);
    try d.say(a, "/p/a b.ts", 2, &.{ .{ 1, "bad" }, .{ 2, "bad" } });
    try testing.expectEqualStrings("\n[cinnamon: language server: 1 new error: \"a b.ts\":1 \"bad\"]", try d.told(a, doc.path));
    // Editing the line an old error is on doesn't make it new.
    try d.sending(doc, "newer()\nold()\nx\n", .{}, .edit, 2);
    try d.say(a, "/p/a b.ts", 3, &.{ .{ 1, "bad" }, .{ 2, "bad" } });
    try testing.expectEqualStrings("", try d.told(a, doc.path));
    // Fixed, then back.
    try d.sending(doc, "x\n", .{}, .edit, 3);
    try d.say(a, "/p/a b.ts", 4, &.{});
    try testing.expectEqualStrings("", try d.told(a, doc.path));
    try d.sending(doc, "old()\nx\n", .{}, .edit, 4);
    try d.say(a, "/p/a b.ts", 5, &.{.{ 1, "bad" }});
    try testing.expect(std.mem.find(u8, try d.told(a, doc.path), "1 new error:") != null);
}

test "answers about older text or an older project are never shown" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diagnostics = .{ .gpa = testing.allocator };
    defer d.deinit();
    const doc = try d.get("/p/a.ts");
    const other = try d.get("/p/b.ts");
    try d.sending(doc, "1", .{}, .read, 0);
    try d.sending(doc, "2", .{}, .edit, 1);
    // Late for the read: a baseline, not an answer.
    try d.say(a, doc.path, 1, &.{.{ 1, "old" }});
    doc.wanted = true;
    try testing.expect(d.waiting());
    try testing.expectEqualStrings("", try d.told(a, doc.path));
    try d.say(a, doc.path, 2, &.{ .{ 1, "old" }, .{ 1, "new" } });
    // Another file changed since, and might have fixed it.
    try d.sending(other, "3", .{}, .edit, 2);
    doc.wanted = true;
    try testing.expect(d.waiting());
    try testing.expectEqualStrings("", try d.told(a, doc.path));
    try d.sending(doc, "2", .{}, .again, 3);
    try d.say(a, doc.path, 3, &.{ .{ 1, "old" }, .{ 1, "new" } });
    try testing.expectEqualStrings("\n[cinnamon: language server: 1 new error: \"a.ts\":1 \"new\"]", try d.told(a, doc.path));
    // Without versions, an answer after two quick changes could be to either.
    try d.sending(other, "4", .{}, .edit, 4);
    try d.say(a, other.path, null, &.{.{ 1, "which" }});
    try testing.expectEqualStrings("", try d.told(a, other.path));
    try d.sending(other, "5", .{}, .edit, 4 + settled_ms);
    try d.say(a, other.path, null, &.{.{ 1, "this" }});
    try testing.expect(std.mem.find(u8, try d.told(a, other.path), "1 error now, with no earlier check to compare: \"b.ts\":1 \"this\"]") != null);
}

test "other files are asked about again, and notes stay short" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diagnostics = .{ .gpa = testing.allocator };
    defer d.deinit();
    try d.say(a, "/p/old.go", null, &.{.{ 1, "before" }});
    try d.sending(try d.get("/p/a.go"), "1", .{}, .edit, 0);
    try d.say(a, "/p/old.go", null, &.{.{ 1, "before" }});
    try d.say(a, "/p/b.go", null, &.{.{ 1, "broken" }});
    try d.say(a, "/usr/c.go", null, &.{.{ 1, "elsewhere" }});
    const list = try d.others(a, "/p");
    try testing.expectEqual(1, list.len);
    try testing.expectEqualStrings("/p/b.go", list[0].path);
    try testing.expectEqualStrings("", try d.told(a, "/p/b.go"));

    var long_buf: [1000]u8 = @splat(0x80);
    const long = try std.fmt.bufPrint(&long_buf, "\"\x1b[31m{s}", .{try std.mem.join(a, "é", &@as([400]Str, @splat("")))});
    try d.say(a, "/p/a.go", 1, &.{ .{ 1, long }, .{ 1, "b\nrest" }, .{ 1, "c" }, .{ 1, "d" }, .{ 1, "e" }, .{ 1, "f" }, .{ 1, "g" } });
    const text = try d.told(a, "/p/a.go");
    try testing.expect(std.mem.find(u8, text, "7 errors now") != null and std.mem.endsWith(u8, text, "; 2 more]"));
    try testing.expect(text.len < 600 and std.mem.find(u8, text, "\\\"\\u001b[31m") != null and std.mem.find(u8, text, "rest") == null);
    // Malformed answers change nothing.
    for ([_]Str{ "{}", "[]", "{\"uri\":1,\"diagnostics\":[]}", "{\"uri\":\"file:///p/%ff\",\"diagnostics\":[]}", "{\"uri\":\"file:///p/a.go\",\"diagnostics\":[1,{\"severity\":1,\"message\":\"x\",\"range\":{\"start\":{\"line\":-1}}}]}" }) |bad|
        try d.published(a, try std.json.parseFromSliceLeaky(Value, a, bad, .{}));
}

test "diagnostic metadata is preserved, bounded and serialized for code actions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diagnostics = .{ .gpa = testing.allocator };
    defer d.deinit();
    const doc = try d.get("/p/a.ts");
    try d.sending(doc, "const x = foo;\nconst y = bar;\nconst z = baz;\n", .{}, .edit, 0);
    // Unanswered documents expose no current diagnostics.
    try testing.expectEqual(@as(usize, 0), d.currentDiagnostics(doc).len);

    const long_meta = try std.mem.join(a, "", &@as([max_meta + 1]Str, @splat("x")));
    const payload = try std.fmt.allocPrint(a,
        \\{{"uri":"file:///p/a.ts","version":1,"diagnostics":[
        \\  {{"severity":1,"range":{{"start":{{"line":0,"character":10}},"end":{{"line":0,"character":13}}}},"code":"TS2304","source":"ts","message":"Cannot find name 'foo'."}},
        \\  {{"severity":1,"range":{{"start":{{"line":1,"character":5}},"end":{{"line":0,"character":1}}}},"code":42,"source":"{s}","message":"Reversed end clamped"}},
        \\  {{"severity":1,"range":{{"start":{{"line":2}}}},"code":"{s}","message":"Missing end and char"}}
        \\]}}
    , .{ long_meta, long_meta });
    try d.published(a, try std.json.parseFromSliceLeaky(Value, a, payload, .{}));

    const diags = d.currentDiagnostics(doc);
    try testing.expectEqual(@as(usize, 3), diags.len);

    try testing.expectEqual(@as(u32, 0), diags[0].range.start.line);
    try testing.expectEqual(@as(u32, 10), diags[0].range.start.character);
    try testing.expectEqual(@as(u32, 0), diags[0].range.end.line);
    try testing.expectEqual(@as(u32, 13), diags[0].range.end.character);
    try testing.expectEqual(@as(u8, 1), diags[0].severity);
    try testing.expectEqualStrings("TS2304", diags[0].code.str);
    try testing.expectEqualStrings("ts", diags[0].diag_source.?);
    try testing.expectEqualStrings("Cannot find name 'foo'.", diags[0].message);

    try testing.expectEqual(@as(u32, 1), diags[1].range.start.line);
    try testing.expectEqual(@as(u32, 5), diags[1].range.start.character);
    try testing.expectEqual(@as(u32, 1), diags[1].range.end.line);
    try testing.expectEqual(@as(u32, 5), diags[1].range.end.character);
    try testing.expectEqual(@as(i64, 42), diags[1].code.int);
    try testing.expect(diags[1].diag_source == null);

    try testing.expectEqual(@as(u32, 2), diags[2].range.start.line);
    try testing.expectEqual(@as(u32, 0), diags[2].range.start.character);
    try testing.expectEqual(@as(u32, 2), diags[2].range.end.line);
    try testing.expectEqual(@as(u32, 0), diags[2].range.end.character);
    try testing.expect(diags[2].code == .none);

    const encoded = try std.json.Stringify.valueAlloc(a, diags[0], .{});
    try testing.expectEqualStrings(
        "{\"range\":{\"start\":{\"line\":0,\"character\":10},\"end\":{\"line\":0,\"character\":13}},\"severity\":1,\"code\":\"TS2304\",\"source\":\"ts\",\"message\":\"Cannot find name 'foo'.\"}",
        encoded,
    );
    const encoded_minimal = try std.json.Stringify.valueAlloc(a, diags[2], .{});
    try testing.expect(std.mem.find(u8, encoded_minimal, "\"code\"") == null);
    try testing.expect(std.mem.find(u8, encoded_minimal, "\"source\"") == null);

    // Editing invalidates currentDiagnostics until the server answers again.
    try d.sending(doc, "const x = 1;\n", .{}, .edit, 1);
    try testing.expectEqual(@as(usize, 0), d.currentDiagnostics(doc).len);
}
