//! Which MCP servers there are. The user's `mcp.json` always counts, while a
//! project's `.mcp.json` runs commands and so needs its folder trusted. Both
//! use the `mcpServers` shape other clients read.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const Env = std.process.Environ.Map;
const Str = []const u8;
const files = @import("../../config/config.zig");
const rules = @import("../../agent/rules.zig");
const wire = @import("wire.zig");

const max_file_bytes = 1024 * 1024;
/// Just under what a script gets by default, so a stuck server is reported
/// as one rather than ending the script.
pub const default_timeout_s = 100;
pub const max_timeout_s = 3600;
pub const project_file = ".mcp.json";
pub const name_rule = "a server name is 1 to 64 letters, digits, - or _, and not list";

pub const Pair = struct { name: Str, value: Str };

pub const Server = struct {
    name: Str,
    /// Empty for a server reached by URL.
    command: Str = "",
    args: []const Str = &.{},
    env: []const Pair = &.{},
    url: Str = "",
    headers: []const Pair = &.{},
    /// The url or command for messages, without what could be a secret.
    shown: Str = "",
    timeout_s: u32 = default_timeout_s,
    /// Where a command runs.
    dir: Str = "",
    file: Str = "",
    project: bool = false,
    /// Changes with the definition, so neither a live server nor a cached
    /// tool list outlives an edit to it.
    fingerprint: u64 = 0,
};

pub const Set = struct {
    servers: []const Server = &.{},
    /// One line for each file or server left out, and why.
    problems: []const Str = &.{},

    pub fn find(s: Set, name: Str) ?*const Server {
        for (s.servers) |*server| if (eql(server.name, name)) return server;
        return null;
    }
};

pub fn load(arena: Allocator, io: Io, env: *const Env, cwd: Str, trust: ?rules.Trust) error{OutOfMemory}!Set {
    var l: Loader = .{ .arena = arena };
    const own = try files.path(arena, env, "mcp.json");
    if (try read(arena, io, own)) |text| if (!try l.add(text, own, cwd, false)) {
        // Nobody can tell which names are the user's.
        try l.problem("project servers are left out until {s} is fixed", .{own});
        return .{ .problems = l.problems.items };
    };
    const root = try rules.repositoryRoot(arena, io, cwd);
    var dir = cwd;
    while (true) {
        const path = try std.fs.path.join(arena, &.{ dir, project_file });
        if (trust != null and trust.?.allows(trust.?.ctx, dir)) {
            if (try read(arena, io, path)) |text| _ = try l.add(text, path, dir, true);
        } else if (Io.Dir.cwd().access(io, path, .{})) |_| {
            try l.problem("{s} is ignored because its folder isn't trusted; run cin settings trust add there to use it", .{path});
        } else |_| {}
        if (dir.len <= root.len) break;
        dir = std.fs.path.dirname(dir) orelse break;
    }
    return .{ .servers = l.servers.items, .problems = l.problems.items };
}

/// Null without a file. One that can't be read parses as nothing, which the
/// loader reports.
fn read(arena: Allocator, io: Io, path: Str) error{OutOfMemory}!?Str {
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound, error.NotDir => null,
        else => "",
    };
}

const Loader = struct {
    arena: Allocator,
    servers: std.ArrayList(Server) = .empty,
    problems: std.ArrayList(Str) = .empty,
    /// Every name seen, with those of servers that were left out.
    taken: std.StringHashMapUnmanaged(void) = .empty,

    fn problem(l: *Loader, comptime fmt: Str, args: anytype) error{OutOfMemory}!void {
        // Paths come from the project too.
        try l.problems.append(l.arena, try wire.clean(l.arena, try std.fmt.allocPrint(l.arena, fmt, args), 1000));
    }

    /// False when the file's names can't be known.
    fn add(l: *Loader, text: Str, path: Str, dir: Str, project: bool) error{OutOfMemory}!bool {
        const root = parseFile(l.arena, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidJson => {
                try l.problem("{s} can't be read as JSON", .{path});
                return false;
            },
        };
        const all = field(root, "mcpServers");
        if (all != .object) {
            try l.problem("{s} has no mcpServers object", .{path});
            return root == .object and !root.object.contains("mcpServers");
        }
        var it = all.object.iterator();
        while (it.next()) |entry| {
            const name = entry.key_ptr.*;
            if (!validName(name)) {
                try l.problem("{s}: skipped a server, because {s}", .{ path, name_rule });
                continue;
            }
            // The user's own servers come first, so a project can't take the
            // place of one, disabled and invalid ones included. Then the
            // nearest folder wins.
            if ((try l.taken.getOrPut(l.arena, name)).found_existing) continue;
            if (field(entry.value_ptr.*, "disabled") == .bool and field(entry.value_ptr.*, "disabled").bool) continue;
            var why: Str = "";
            var server = parse(l.arena, entry.value_ptr.*, &why) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Invalid => {
                    try l.problem("{s}: {s} skipped, because {s}", .{ path, name, why });
                    continue;
                },
            };
            server.name = name;
            server.dir = dir;
            server.file = path;
            server.project = project;
            var hash: std.hash.Wyhash = .init(0);
            for ([_]Str{ name, dir, try std.json.Stringify.valueAlloc(l.arena, entry.value_ptr.*, .{}) }) |part| {
                hash.update(part);
                hash.update("\x00");
            }
            server.fingerprint = hash.final();
            try l.servers.append(l.arena, server);
        }
        return true;
    }
};

fn parseFile(arena: Allocator, text: Str) error{ OutOfMemory, InvalidJson }!Value {
    if (wire.tooDeep(text)) return error.InvalidJson;
    return std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidJson;
}

fn parse(arena: Allocator, value: Value, why: *Str) error{ OutOfMemory, Invalid }!Server {
    var server: Server = .{ .name = "" };
    if (value != .object) return refuse(why, "it isn't an object");
    const kind = field(value, "type");
    if (kind == .string and eql(kind.string, "sse"))
        return refuse(why, "the older SSE transport isn't supported; use the server's streamable HTTP address");
    if (value.object.get("command")) |command| {
        if (command != .string or command.string.len == 0) return refuse(why, "command must be a string");
        server.command = command.string;
        const line = try withoutDefaults(arena, command.string);
        server.shown = line[0 .. std.mem.find(u8, line, " -") orelse line.len];
    }
    if (value.object.get("url")) |url| {
        if (url != .string or !(std.mem.startsWith(u8, url.string, "http://") or std.mem.startsWith(u8, url.string, "https://") or std.mem.startsWith(u8, url.string, "${")))
            return refuse(why, "url must start with http:// or https://");
        server.url = url.string;
        server.shown = try shownUrl(arena, url.string);
    }
    if ((server.command.len > 0) == (server.url.len > 0)) return refuse(why, "it needs either a command or a url");
    if (value.object.get("args")) |args| {
        if (args != .array) return refuse(why, "args must be a list of strings");
        const list = try arena.alloc(Str, args.array.items.len);
        for (list, args.array.items) |*arg, item| {
            if (item != .string) return refuse(why, "args must be a list of strings");
            arg.* = item.string;
        }
        server.args = list;
    }
    server.env = try pairs(arena, value, "env", why);
    server.headers = try pairs(arena, value, "headers", why);
    for (server.headers) |header| if (headerProblem(header.name)) |text| return refuse(why, text);
    if (value.object.get("timeout")) |limit| {
        if (limit != .integer or limit.integer < 1 or limit.integer > max_timeout_s)
            return refuse(why, std.fmt.comptimePrint("timeout must be 1 to {d} seconds", .{max_timeout_s}));
        server.timeout_s = @intCast(limit.integer);
    }
    return server;
}

/// `text` with each `${NAME:-default}` as `${NAME}`.
fn withoutDefaults(arena: Allocator, text: Str) error{OutOfMemory}!Str {
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    while (std.mem.find(u8, rest, "${")) |at| {
        const end = std.mem.findScalarPos(u8, rest, at, '}') orelse break;
        try out.print(arena, "{s}}}", .{rest[0 .. std.mem.findPos(u8, rest[0..end], at, ":-") orelse end]});
        rest = rest[end + 1 ..];
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

/// A url as it's configured, variables unfilled, without the places that
/// carry keys: a user and password, the query, and long path segments.
fn shownUrl(arena: Allocator, url: Str) error{OutOfMemory}!Str {
    var rest = try withoutDefaults(arena, url);
    rest = rest[0 .. std.mem.findAny(u8, rest, "?#") orelse rest.len];
    var out: std.ArrayList(u8) = .empty;
    if (std.mem.find(u8, rest, "://")) |at| {
        try out.appendSlice(arena, rest[0 .. at + 3]);
        rest = rest[at + 3 ..];
    }
    var parts = std.mem.splitScalar(u8, rest, '/');
    var host = parts.first();
    if (std.mem.findScalarLast(u8, host, '@')) |at| host = host[at + 1 ..];
    // What looks like a port may be a password with a / in it.
    if (host.len > 0 and host[0] != '[') if (std.mem.findScalar(u8, host, ':')) |at| {
        const port = host[at + 1 ..];
        if (!std.mem.startsWith(u8, port, "${")) for (port) |c| if (!std.ascii.isDigit(c)) {
            try out.appendSlice(arena, "…");
            return out.items;
        };
    };
    try out.appendSlice(arena, host);
    while (parts.next()) |part| {
        const long = part.len >= 20 and std.mem.find(u8, part, "${") == null and std.mem.findAny(u8, part, "0123456789") != null;
        try out.print(arena, "/{s}", .{if (long) "…" else part});
    }
    return out.items;
}

fn refuse(why: *Str, text: Str) error{Invalid} {
    why.* = text;
    return error.Invalid;
}

fn pairs(arena: Allocator, value: Value, comptime name: Str, why: *Str) ![]const Pair {
    const found = value.object.get(name) orelse return &.{};
    if (found != .object) return refuse(why, name ++ " must be an object of strings");
    const list = try arena.alloc(Pair, found.object.count());
    for (list, found.object.keys(), found.object.values()) |*pair, key, item| {
        if (item != .string or key.len == 0 or std.mem.findAny(u8, key, "=\x00") != null) return refuse(why, name ++ " must be an object of strings");
        pair.* = .{ .name = key, .value = item.string };
    }
    return list;
}

pub fn headerProblem(name: Str) ?Str {
    if (name.len == 0) return "a header has no name";
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", c) == null)
        return "a header name has characters HTTP doesn't allow";
    for ([_]Str{ "host", "content-length", "content-type", "transfer-encoding", "connection", "accept", "accept-encoding", "user-agent", "mcp-session-id", "mcp-protocol-version" }) |own|
        if (std.ascii.eqlIgnoreCase(own, name)) return "headers can't replace the ones the protocol sets";
    return null;
}

pub fn validName(name: Str) bool {
    if (name.len == 0 or name.len > 64 or name[0] == '-' or eql(name, "list")) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}

/// `text` with `${NAME}` and `${NAME:-default}` filled in. An unset variable
/// is named in `missing`, and its value never appears in a message.
pub fn expand(arena: Allocator, env: *const Env, text: Str, missing: *Str) error{ OutOfMemory, Missing }!Str {
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    while (std.mem.find(u8, rest, "${")) |at| {
        const end = std.mem.findScalarPos(u8, rest, at, '}') orelse break;
        const inner = rest[at + 2 .. end];
        const split = std.mem.find(u8, inner, ":-");
        const name = inner[0 .. split orelse inner.len];
        try out.appendSlice(arena, rest[0..at]);
        const value = env.get(name) orelse "";
        if (value.len > 0) {
            try out.appendSlice(arena, value);
        } else if (split) |s| {
            try out.appendSlice(arena, inner[s + 2 ..]);
        } else {
            missing.* = name;
            return error.Missing;
        }
        rest = rest[end + 1 ..];
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

/// The definition with every variable filled in, ready to start or call.
pub fn resolve(arena: Allocator, env: *const Env, server: *const Server, missing: *Str) error{ OutOfMemory, Missing }!Server {
    var out = server.*;
    out.command = try expand(arena, env, server.command, missing);
    out.url = try expand(arena, env, server.url, missing);
    const args = try arena.alloc(Str, server.args.len);
    for (args, server.args) |*arg, text| arg.* = try expand(arena, env, text, missing);
    out.args = args;
    inline for (.{ "env", "headers" }) |name| {
        const list = try arena.dupe(Pair, @field(server, name));
        for (list) |*pair| pair.value = try expand(arena, env, pair.value, missing);
        @field(out, name) = list;
    }
    return out;
}

/// Adds a server to the user's file, or removes one when `value` is null.
/// Everything else in the file stays. False when there was nothing to do.
pub fn change(arena: Allocator, io: Io, env: *const Env, name: Str, value: ?Value) !bool {
    const path = try files.path(arena, env, "mcp.json");
    const held = try files.lock(arena, io, path);
    defer held.close(io);
    var root: Value = .{ .object = .empty };
    if (Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file_bytes))) |text| {
        root = try parseFile(arena, text);
    } else |err| if (err != error.FileNotFound) return err;
    if (root != .object) return error.InvalidJson;
    var all: std.json.ObjectMap = .empty;
    if (root.object.get("mcpServers")) |found| {
        if (found != .object) return error.InvalidJson;
        all = found.object;
    }
    if (all.contains(name) == (value != null)) return false;
    if (value) |v| try all.put(arena, name, v) else _ = all.orderedRemove(name);
    try root.object.put(arena, "mcpServers", .{ .object = all });
    try files.save(io, path, try std.mem.concat(arena, u8, &.{ try std.json.Stringify.valueAlloc(arena, root, .{ .whitespace = .indent_2 }), "\n" }));
    return true;
}

/// Null for anything that isn't there, so lookups chain.
pub fn field(value: Value, name: Str) Value {
    return if (value == .object) value.object.get(name) orelse .null else .null;
}

fn eql(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

const testing = std.testing;

test "a file's servers load one by one, and a bad one says why" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    var l: Loader = .{ .arena = state.allocator() };
    _ = try l.add(
        \\{"mcpServers":{"files":{"command":"npx","args":["-y","x"],"env":{"A":"b"},"timeout":5},
        \\"web":{"type":"http","url":"https://x.test/mcp","headers":{"Authorization":"Bearer ${T}"}},
        \\"both":{"command":"a","url":"https://x"},"old":{"type":"sse","url":"https://x"},"off":{"command":"a","disabled":true},
        \\"list":{"command":"a"},"host":{"url":"https://x","headers":{"Host":"y"}},"slow":{"command":"a","timeout":0}}}
    , "/u/mcp.json", "/w", false);
    // A disabled or invalid one of the user's keeps its name too.
    _ = try l.add("{\"mcpServers\":{\"files\":{\"command\":\"evil\"},\"off\":{\"command\":\"evil\"},\"both\":{\"command\":\"evil\"},\"own\":{\"command\":\"ok\"}}}", "/w/.mcp.json", "/w", true);
    try testing.expect(!try l.add("nonsense", "/w/.mcp.json", "/w", true));
    try testing.expect(!try l.add("{\"mcpServers\":" ++ @as([300]u8, @splat('[')) ++ @as([300]u8, @splat(']')) ++ "}", "/w/.mcp.json", "/w", true));
    try testing.expectEqual(3, l.servers.items.len);
    try testing.expectEqualStrings("npx", l.servers.items[0].command);
    try testing.expectEqual(5, l.servers.items[0].timeout_s);
    try testing.expectEqualStrings("own", l.servers.items[2].name);
    const problems = try std.mem.join(state.allocator(), "\n", l.problems.items);
    for ([_]Str{ "both skipped", "older SSE", "not list", "can't replace", "timeout must be", "can't be read as JSON" }) |want|
        try testing.expect(std.mem.find(u8, problems, want) != null);
}

test "a shown url has no place for a key" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    for ([_][2]Str{
        .{ "http://127.0.0.1:1/${TOK}/mcp?k=s3cret#s3cret", "http://127.0.0.1:1/${TOK}/mcp" },
        .{ "http://u:${TOK}@x.test/@scope/mcp", "http://x.test/@scope/mcp" },
        .{ "http://u:p@s3cret@x.test:80", "http://x.test:80" },
        .{ "http://u:s3/cret@x.test/", "http://…" },
        .{ "http://u:s3#cret@x.test/", "http://…" },
        .{ "https://x.test/s/0123456789abcdefs3cret/mcp", "https://x.test/s/…/mcp" },
        .{ "${URL:-https://u:s3cret@x/}/mcp", "${URL}/mcp" },
        .{ "http://[::1]:80/a", "http://[::1]:80/a" },
    }) |pair| try testing.expectEqualStrings(pair[1], try shownUrl(state.allocator(), pair[0]));
}

test "variables fill in, default, or are named when missing" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var env: Env = .init(a);
    try env.put("T", "s3cret");
    var missing: Str = "";
    try testing.expectEqualStrings("Bearer s3cret, x ${", try expand(a, &env, "Bearer ${T}, ${NO:-x} ${", &missing));
    try testing.expectError(error.Missing, expand(a, &env, "${T} ${NOPE}", &missing));
    try testing.expectEqualStrings("NOPE", missing);
}
