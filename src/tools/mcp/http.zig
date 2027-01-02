//! Streamable HTTP: one POST per message, answered as JSON or as an event
//! stream. Each caller talks to the server itself, so calls overlap, and the
//! broker only hands out the session.

const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Str = []const u8;
const http = std.http;
const config = @import("config.zig");
const wire = @import("wire.zig");
const deadline = @import("deadline.zig");
const Parser = @import("../../provider/sse.zig").Parser;

const max_error = 64 * 1024;

pub const Client = struct {
    gpa: Allocator,
    arena: Allocator,
    client: http.Client,
    server: *const config.Server,
    broker: posix.fd_t,
    session: Str = "",
    version: Str = "",
    /// Unlikely to repeat, since every caller numbers its own requests.
    next_id: i64,
    /// Why the last request failed.
    message: Str = "",
    expired: bool = false,

    pub fn init(gpa: Allocator, arena: Allocator, io: Io, server: *const config.Server, broker: posix.fd_t) Client {
        var seed: [4]u8 = undefined;
        io.random(&seed);
        return .{ .gpa = gpa, .arena = arena, .client = .{ .allocator = gpa, .io = io }, .server = server, .broker = broker, .next_id = @as(i64, std.mem.readInt(u32, &seed, .little)) << 8 };
    }

    fn fail(c: *Client, comptime fmt: Str, args: anytype) error{ OutOfMemory, Mcp } {
        c.message = try std.fmt.allocPrint(c.arena, fmt, args);
        return error.Mcp;
    }

    /// The reply to one request, as the server wrote it. `note` is set when
    /// the session had to be replaced on the way.
    pub fn call(c: *Client, method: Str, params: Str, note: *Str) error{ OutOfMemory, Mcp }![]const u8 {
        for (0..2) |attempt| {
            if (c.version.len == 0) try c.open();
            c.next_id += 1;
            const id = c.next_id;
            return c.post(try wire.request(c.arena, id, method, params), id) catch |err| {
                if (deadline.passed()) {
                    c.sayCancelled(id);
                    return c.fail("didn't answer in time", .{});
                }
                // The server has forgotten the session, so it didn't run
                // the request either and a second try is safe.
                if (err == error.Mcp and c.expired and attempt == 0) {
                    wire.writeFrame(c.broker, try std.fmt.allocPrint(c.arena, "expired\n{s}\n", .{c.session})) catch {};
                    c.session = "";
                    c.version = "";
                    note.* = "its session had expired and was replaced, so anything it kept from earlier calls is gone";
                    continue;
                }
                return c.explain(err);
            } orelse c.fail("accepted the request but sent no answer", .{});
        }
        unreachable;
    }

    fn explain(c: *Client, err: anyerror) error{ OutOfMemory, Mcp } {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Mcp => error.Mcp,
            error.StreamTooLong => c.fail("sent more than 64 MB", .{}),
            error.HttpConnectionClosing, error.EndOfStream, error.ReadFailed, error.WriteFailed => c.fail("closed the connection before it answered", .{}),
            else => c.fail("can't be reached at {s} ({t})", .{ try wire.clean(c.arena, c.server.shown, 200), err }),
        };
    }

    fn open(c: *Client) !void {
        wire.writeFrame(c.broker, "session") catch return c.fail("lost its broker", .{});
        const before = deadline.watch(c.broker);
        defer _ = deadline.watch(before);
        const answer = wire.readFrame(c.arena, c.broker) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else c.fail("{s}", .{if (deadline.passed()) "didn't finish starting in time" else "lost its broker"});
        if (answer[0] == 's') {
            const split = std.mem.findScalarLast(u8, answer, '\n') orelse return c.fail("lost its broker", .{});
            c.session = answer[1..split];
            c.version = answer[split + 1 ..];
            return;
        }
        const reply = c.post(try wire.request(c.arena, 0, "initialize", wire.initialize_params), 0) catch |err|
            return if (deadline.passed()) c.fail("didn't finish starting in time", .{}) else c.explain(err);
        var why: Str = "";
        const version = wire.negotiate(c.arena, reply orelse return c.fail("didn't answer initialize", .{}), &why) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Refused => c.fail("{s}", .{why}),
        };
        c.version = version;
        _ = c.post(wire.initialized, null) catch |err| return c.explain(err);
        wire.writeFrame(c.broker, try std.fmt.allocPrint(c.arena, "ready\n{s}\n{s}", .{ c.session, c.version })) catch return c.fail("lost its broker", .{});
    }

    fn sayCancelled(c: *Client, id: i64) void {
        deadline.extend();
        const text = wire.cancelled(c.arena, id) catch return;
        _ = c.post(text, null) catch {};
    }

    /// Sends one message, and waits for the reply to `id` if there is one.
    fn post(c: *Client, body: Str, id: ?i64) anyerror!?[]const u8 {
        c.expired = false;
        var req = try c.client.request(.POST, std.Uri.parse(c.server.url) catch return c.fail("has an invalid url", .{}), .{
            .redirect_behavior = .not_allowed,
            .headers = .{
                .authorization = .omit,
                .content_type = .{ .override = "application/json" },
                .accept_encoding = .{ .override = "identity" },
                .user_agent = .{ .override = "sairen" },
            },
            .extra_headers = try headers(c.arena, c.server, c.session, c.version),
        });
        defer req.deinit();
        // An answer to the server goes out while its stream is still read.
        const before = deadline.watch(platform.fdOfHandle(req.connection.?.stream_reader.stream.socket.handle));
        defer _ = deadline.watch(before);
        // Whatever follows the answer on this connection isn't wanted.
        errdefer if (req.connection) |connection| {
            connection.closing = true;
        };
        req.transfer_encoding = .{ .content_length = body.len };
        var writer = try req.sendBodyUnflushed(&.{});
        try writer.writer.writeAll(body);
        try writer.end();
        try req.connection.?.flush();
        var response = try req.receiveHead(&.{});

        const status = @backingInt(response.head.status);
        const stream = if (response.head.content_type) |kind| std.ascii.startsWithIgnoreCase(kind, "text/event-stream") else false;
        if (std.mem.find(u8, body, "\"method\":\"initialize\"") != null) {
            var it = response.head.iterateHeaders();
            while (it.next()) |header| if (std.ascii.eqlIgnoreCase(header.name, "mcp-session-id")) {
                for (header.value) |ch| if (ch < 0x21 or ch > 0x7e) return c.fail("sent an invalid session id", .{});
                c.session = try c.arena.dupe(u8, header.value);
            };
        }
        var transfer_buf: [8192]u8 = undefined;
        const raw = response.reader(&transfer_buf);
        if (status < 200 or status >= 300) {
            const text = raw.allocRemaining(c.arena, .limited(max_error)) catch "";
            c.expired = status == 404 and c.session.len > 0;
            return c.refused(status, text);
        }
        if (id == null) {
            _ = raw.allocRemaining(c.arena, .limited(max_error)) catch {
                req.connection.?.closing = true;
            };
            return null;
        }
        if (!stream) {
            const text = try raw.allocRemaining(c.arena, .limited(wire.max_message));
            for (try wire.messages(c.arena, text)) |message| if (try c.settle(message, id.?)) return message;
            if (text.len == 0) return null;
            return c.fail("answered with something that isn't an MCP message: {s}", .{try wire.clean(c.arena, text, 200)});
        }
        var limit_buf: [8192]u8 = undefined;
        var limited = raw.limited(.limited(wire.max_message), &limit_buf);
        var parser: Parser = .{ .gpa = c.arena };
        // An event may spread its JSON over several data lines.
        var event: std.ArrayList(u8) = .empty;
        while (true) {
            // A last event without its blank line still counts.
            const raw_line = try parser.line(&limited.interface);
            const line = std.mem.trimEnd(u8, raw_line orelse "", "\r");
            if (std.mem.cutPrefix(u8, line, "data:")) |data| {
                if (event.items.len > 0) try event.append(c.arena, '\n');
                try event.appendSlice(c.arena, std.mem.trimStart(u8, data, " "));
            }
            if (line.len > 0) continue;
            for (try wire.messages(c.arena, event.items)) |message| if (try c.settle(message, id.?)) {
                req.connection.?.closing = true;
                return try c.arena.dupe(u8, message);
            };
            event.clearRetainingCapacity();
            if (raw_line == null) break;
        }
        return c.fail("ended its stream before it answered", .{});
    }

    /// True for the reply to `id`. A request from the server gets an answer.
    fn settle(c: *Client, message: Str, id: i64) !bool {
        const head = try wire.Head.parse(c.arena, message) orelse return false;
        if (try head.respond(c.arena)) |answer| {
            _ = c.post(answer, null) catch {};
            return false;
        }
        return head.answers(id) or (head.method == null and head.id == .null and head.@"error" != null);
    }

    fn refused(c: *Client, status: u16, text: Str) error{ OutOfMemory, Mcp } {
        const root = std.json.parseFromSliceLeaky(std.json.Value, c.arena, text, .{}) catch std.json.Value.null;
        const said = if (config.field(root, "error") == .object) try wire.errorText(c.arena, root) else try wire.clean(c.arena, text, 300);
        return c.fail("answered HTTP {d}{s}{s}{s}", .{
            status,
            if (said.len > 0) ": " else "",
            said,
            switch (status) {
                401, 403 => "\ncheck the headers in its configuration and the variables they use; cinnamon doesn't do OAuth sign-in",
                404, 405 => "\ncheck its url; only the streamable HTTP transport is supported, not the older SSE one",
                else => "",
            },
        });
    }
};

fn headers(arena: Allocator, server: *const config.Server, session: Str, version: Str) ![]const http.Header {
    var list: std.ArrayList(http.Header) = .empty;
    try list.append(arena, .{ .name = "Accept", .value = "application/json, text/event-stream" });
    if (version.len > 0) try list.append(arena, .{ .name = "MCP-Protocol-Version", .value = version });
    if (session.len > 0) try list.append(arena, .{ .name = "Mcp-Session-Id", .value = session });
    for (server.headers) |pair| try list.append(arena, .{ .name = pair.name, .value = pair.value });
    return list.items;
}

/// Tells the server its session is over. `text` is "SESSION\nVERSION".
pub fn end(gpa: Allocator, io: Io, server: *const config.Server, text: Str) !void {
    const split = std.mem.findScalar(u8, text, '\n') orelse return;
    if (split == 0) return;
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    var client: http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var req = try client.request(.DELETE, try std.Uri.parse(server.url), .{
        .redirect_behavior = .not_allowed,
        .keep_alive = false,
        .headers = .{ .authorization = .omit, .accept_encoding = .{ .override = "identity" }, .user_agent = .{ .override = "sairen" } },
        .extra_headers = try headers(state.allocator(), server, text[0..split], text[split + 1 ..]),
    });
    defer req.deinit();
    try req.sendBodiless();
    try req.connection.?.flush();
    _ = try req.receiveHead(&.{});
}
