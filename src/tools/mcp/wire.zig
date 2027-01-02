//! What both transports say to a server, and the framing between a script's
//! `m.mcp` calls and the broker that holds the server for them.

const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Str = []const u8;
const linux = @import("platform").linux;
const json = @import("../../core/json.zig");
const field = @import("config.zig").field;

pub const max_message = 64 * 1024 * 1024;
/// Far past any real message. Writing JSON out again takes stack for each
/// level, and debug builds of std.json stop at 256.
pub const max_depth = 200;
const max_batch = 4096;
/// Asked for first; a server may answer with any of the others.
pub const version = "2025-06-18";
const versions = [_]Str{ version, "2025-11-25", "2025-03-26", "2024-11-05" };
pub const initialize_params = "{\"protocolVersion\":\"" ++ version ++ "\",\"capabilities\":{},\"clientInfo\":{\"name\":\"cinnamon\",\"version\":\"0.0.1\"}}";
pub const initialized = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}";

/// `params` is raw JSON, so its numbers reach the server as they were
/// written. A message has to be one line; outside strings a line break is
/// only space, and inside them valid JSON has none.
pub fn request(arena: Allocator, id: i64, method: Str, params: Str) ![]u8 {
    const text = try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}", .{ id, method, params });
    for (text) |*c| if (c.* == '\n' or c.* == '\r') {
        c.* = ' ';
    };
    return text;
}

pub fn cancelled(arena: Allocator, id: i64) ![]u8 {
    return std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{{\"requestId\":{d},\"reason\":\"timed out or cancelled\"}}}}", .{id});
}

const Present = struct {
    pub fn jsonParse(_: Allocator, source: anytype, _: std.json.ParseOptions) !Present {
        try source.skipValue();
        return .{};
    }
};

/// Enough of a message to know where it goes. Null for anything that isn't
/// a JSON object.
pub const Head = struct {
    id: Value = .null,
    method: ?Str = null,
    result: ?Present = null,
    @"error": ?Present = null,

    pub fn parse(arena: Allocator, text: Str) error{OutOfMemory}!?Head {
        return std.json.parseFromSliceLeaky(Head, arena, text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
    }

    pub fn answers(h: Head, id: i64) bool {
        return h.method == null and h.id == .integer and h.id.integer == id;
    }

    /// What to say to a request from the server; null when it isn't one.
    pub fn respond(h: Head, arena: Allocator) !?Str {
        const method = h.method orelse return null;
        if (h.id != .integer and h.id != .string) return null;
        const id = try std.json.Stringify.valueAlloc(arena, h.id, .{});
        return if (std.mem.eql(u8, method, "ping"))
            try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{}}}}", .{id})
        else
            try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32601,\"message\":\"cinnamon doesn't support this request\"}}}}", .{id});
    }
};

/// Whether `text` nests past what's safe to write out again once parsed.
pub fn tooDeep(text: Str) bool {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '"' => i = stringEnd(text, i),
        '[', '{' => {
            depth += 1;
            if (depth > max_depth) return true;
        },
        ']', '}' => depth -|= 1,
        else => {},
    };
    return false;
}

/// Where the string that opens at `start` closes.
fn stringEnd(text: Str, start: usize) usize {
    var i = start + 1;
    while (i < text.len and text[i] != '"') i += if (text[i] == '\\') 2 else 1;
    return i;
}

/// The messages in `text`: one, or the several of an older protocol's batch.
/// A batch is cut up as it stands, since what's in it can nest to any depth.
pub fn messages(arena: Allocator, text: Str) error{OutOfMemory}![]const Str {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return &.{};
    if (trimmed[0] != '[') return arena.dupe(Str, &.{trimmed});
    if (!try std.json.Scanner.validate(arena, trimmed)) return arena.dupe(Str, &.{trimmed});
    var out: std.ArrayList(Str) = .empty;
    var depth: usize = 0;
    var start: usize = 1;
    var i: usize = 0;
    while (i < trimmed.len) : (i += 1) switch (trimmed[i]) {
        '"' => i = stringEnd(trimmed, i),
        '[', '{' => depth += 1,
        ']', '}', ',' => |c| {
            if (c != ',') depth -= 1;
            if (depth != @intFromBool(c == ',')) continue;
            const item = std.mem.trim(u8, trimmed[start..i], " \t\r\n");
            if (item.len > 0) try out.append(arena, item);
            if (out.items.len > max_batch) return arena.dupe(Str, &.{trimmed});
            start = i + 1;
        },
        else => {},
    };
    return out.items;
}

/// The protocol version a reply to `initialize` settles on.
pub fn negotiate(arena: Allocator, reply: Str, why: *Str) error{ OutOfMemory, Refused }!Str {
    const root = std.json.parseFromSliceLeaky(Value, arena, reply, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => Value.null,
    };
    if (field(root, "error") != .null) {
        why.* = try std.fmt.allocPrint(arena, "refused to initialize: {s}", .{try errorText(arena, root)});
        return error.Refused;
    }
    const chosen = field(field(root, "result"), "protocolVersion");
    if (chosen != .string) {
        why.* = "answered initialize without a protocol version";
        return error.Refused;
    }
    for (versions) |known| if (std.mem.eql(u8, known, chosen.string)) return known;
    why.* = try std.fmt.allocPrint(arena, "speaks MCP version {s}, which cinnamon doesn't", .{try clean(arena, chosen.string, 40)});
    return error.Refused;
}

pub fn errorText(arena: Allocator, root: Value) !Str {
    const failure = field(root, "error");
    const message = field(failure, "message");
    const code = field(failure, "code");
    const text = if (message == .string) try clean(arena, message.string, 2000) else "unknown error";
    return if (code == .integer) std.fmt.allocPrint(arena, "{s} ({d})", .{ text, code.integer }) else text;
}

/// One bounded line of a server's own words, with nothing a terminal would
/// act on.
pub fn clean(arena: Allocator, text: Str, max: usize) error{OutOfMemory}!Str {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var gap = false;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        const char: Str = if (len > 0 and i + len <= text.len and std.unicode.utf8ValidateSlice(text[i..][0..len])) text[i..][0..len] else "\u{FFFD}";
        i += @max(1, if (char.ptr == text.ptr + i) len else 1);
        // Controls, C1 included, and spaces all read as one gap.
        if (char[0] <= ' ' or char[0] == 0x7f or (char.len == 2 and char[0] == 0xc2 and char[1] < 0xa0)) {
            gap = out.items.len > 0;
            continue;
        }
        if (out.items.len + char.len + @intFromBool(gap) > max) {
            try out.appendSlice(arena, "…");
            break;
        }
        if (gap) try out.append(arena, ' ');
        gap = false;
        try out.appendSlice(arena, char);
    }
    return out.items;
}

/// The length of the control character at `i`: C0, DEL or a two-byte C1.
fn controlAt(text: Str, i: usize) usize {
    if (std.ascii.isControl(text[i])) return 1;
    return if (text[i] == 0xc2 and i + 1 < text.len and text[i + 1] < 0xa0) 2 else 0;
}

pub fn hasControl(text: Str) bool {
    for (0..text.len) |i| if (controlAt(text, i) > 0) return true;
    return false;
}

/// A tool's text with its lines and tabs, but no other control characters.
pub fn plain(arena: Allocator, text: Str) error{OutOfMemory}!Str {
    var out: std.ArrayList(u8) = .empty;
    var from: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = controlAt(text, i);
        if (len == 0 or text[i] == '\n' or text[i] == '\t') {
            i += 1;
            continue;
        }
        try out.appendSlice(arena, text[from..i]);
        const line_end = text[i] == '\r';
        i += len;
        from = i;
        if (!line_end) try out.appendSlice(arena, "\u{FFFD}") else if (i == text.len or text[i] != '\n') try out.append(arena, '\n');
    }
    if (from == 0) return text;
    try out.appendSlice(arena, text[from..]);
    return out.items;
}

/// `value` as JSON that's safe to show. std.json leaves DEL and C1 as they
/// are, and only strings can hold them, so an escape means the same.
pub fn jsonText(arena: Allocator, value: Value) error{OutOfMemory}!Str {
    const text = try std.json.Stringify.valueAlloc(arena, value, .{});
    var out: std.ArrayList(u8) = .empty;
    var from: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = controlAt(text, i);
        if (len > 0) {
            try out.print(arena, "{s}\\u{x:0>4}", .{ text[from..i], text[i + len - 1] });
            from = i + len;
        }
        i += @max(len, 1);
    }
    if (from == 0) return text;
    try out.appendSlice(arena, text[from..]);
    return out.items;
}

// -- Frames ---------------------------------------------------------------

fn writeAll(fd: posix.fd_t, bytes: Str) !void {
    var rest = bytes;
    while (rest.len > 0) {
        const rc = linux.write(fd, rest.ptr, rest.len);
        switch (posix.errno(rc)) {
            .SUCCESS => rest = rest[rc..],
            .INTR => {},
            else => return error.Closed,
        }
    }
}

pub fn writeFrame(fd: posix.fd_t, body: Str) !void {
    try writeAll(fd, &std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(body.len))));
    try writeAll(fd, body);
}

fn readExact(fd: posix.fd_t, buf: []u8) !void {
    var rest = buf;
    while (rest.len > 0) {
        const n = posix.read(fd, rest) catch return error.Closed;
        if (n == 0) return error.Closed;
        rest = rest[n..];
    }
}

pub fn readFrame(arena: Allocator, fd: posix.fd_t) ![]u8 {
    var head: [4]u8 = undefined;
    try readExact(fd, &head);
    const len = std.mem.readInt(u32, &head, .little);
    if (len == 0 or len > max_message + 1024) return error.Closed;
    const body = try arena.alloc(u8, len);
    try readExact(fd, body);
    return body;
}

pub fn nowMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

const testing = std.testing;

test "requests are one line and keep their numbers" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const text = try request(a, 3, "tools/call", "{\"n\":\n1.0,\"big\":12345678901234567890}");
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"n\": 1.0,\"big\":12345678901234567890}}", text);
    const head = (try Head.parse(a, "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"a\":[1]}}")).?;
    try testing.expect(head.answers(3) and head.result != null and head.@"error" == null and try head.respond(a) == null);
    try testing.expectEqual(null, try Head.parse(a, "Listening on stdio"));
    const ping = (try Head.parse(a, "{\"id\":\"x\",\"method\":\"ping\"}")).?;
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"result\":{}}", (try ping.respond(a)).?);
    const batch = try messages(a, " [ {\"id\":1,\"a\":[1,{}]} ,{\"s\":\"],\\\"[\"}] ");
    try testing.expectEqual(2, batch.len);
    try testing.expectEqualStrings("{\"id\":1,\"a\":[1,{}]}", batch[0]);
    try testing.expectEqualStrings("{\"s\":\"],\\\"[\"}", batch[1]);
    try testing.expectEqual(0, (try messages(a, "[]")).len);
    try testing.expectEqual(1, (try messages(a, "[1,")).len);
}

test "any depth can be split, and what's too deep is known" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const n = 100_000;
    const deep = try std.mem.concat(a, u8, &.{ &@as([n]u8, @splat('[')), &@as([n]u8, @splat(']')) });
    try testing.expectEqual(1, (try messages(a, deep)).len);
    try testing.expectEqual(null, try Head.parse(a, (try messages(a, deep))[0]));
    try testing.expect(tooDeep(deep) and !tooDeep(deep[n - max_depth ..][0 .. 2 * max_depth]) and !tooDeep("\"" ++ @as([300]u8, @splat('[')) ++ "\""));
}

test "only known versions are accepted, and a server's words come out plain" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var why: Str = "";
    try testing.expectEqualStrings("2024-11-05", try negotiate(a, "{\"result\":{\"protocolVersion\":\"2024-11-05\"}}", &why));
    try testing.expectError(error.Refused, negotiate(a, "{\"result\":{\"protocolVersion\":\"1999\"}}", &why));
    try testing.expect(std.mem.find(u8, why, "1999") != null);
    try testing.expectEqualStrings("a [31m b é", try clean(a, " a\x1b[31m\n\n b \u{85}é", 40));
    try testing.expectEqualStrings("ab…", try clean(a, "abcdef", 2));
    try testing.expectEqualStrings("a\u{FFFD}b", try clean(a, "a\xffb", 20));
    try testing.expectEqualStrings("a\n\tb\nc\n\u{FFFD}[1m\u{FFFD}é\u{FFFD}", try plain(a, "a\n\tb\r\nc\r\x1b[1m\u{9b}é\x7f"));
    try testing.expectEqualStrings("[\"\\u001b\\u007f\\u009bé\"]", try jsonText(a, try std.json.parseFromSliceLeaky(Value, a, "[\"\\u001b\x7f\u{9b}é\"]", .{})));
}
