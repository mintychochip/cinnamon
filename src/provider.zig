//! Streaming model requests in the three wire protocols providers use:
//! chat completions, Anthropic Messages and OpenAI Responses.

const std = @import("std");
const Allocator = std.mem.Allocator;
const http = std.http;
const auth = @import("auth.zig");
const interrupt = @import("interrupt.zig");
const sse = @import("sse.zig");
const Tokens = @import("usage.zig").Tokens;
const Output = @import("output.zig").Output;
pub const Config = auth.Config;

pub const Call = struct {
    id: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
    arguments: std.ArrayList(u8) = .empty,
};

/// One assistant message, assembled from deltas. Lives in the caller's arena.
pub const Reply = struct {
    text: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(Call) = .empty,
    finished: bool = false,
    truncated: bool = false,
    failure: ?[]const u8 = null,
    tokens: Tokens = .{},

    fn addText(r: *Reply, arena: Allocator, t: []const u8, out: *Output) !void {
        if (t.len == 0) return;
        try r.text.appendSlice(arena, t);
        try out.emit(.{ .text = t });
    }

    fn newCall(r: *Reply, arena: Allocator, blocks: *std.ArrayList(?usize), block: usize, id: ?[]const u8, name: ?[]const u8) !*Call {
        if (block > 1023) return error.BadToolIndex;
        while (blocks.items.len <= block) try blocks.append(arena, null);
        if (blocks.items[block]) |i| return &r.calls.items[i];
        blocks.items[block] = r.calls.items.len;
        try r.calls.append(arena, .{});
        const call = &r.calls.items[r.calls.items.len - 1];
        if (id) |v| try call.id.appendSlice(arena, v);
        if (name) |v| try call.name.appendSlice(arena, v);
        return call;
    }

    fn callAt(r: *Reply, blocks: *std.ArrayList(?usize), block: usize) ?*Call {
        if (block >= blocks.items.len) return null;
        return if (blocks.items[block]) |i| &r.calls.items[i] else null;
    }

    fn applyAnthropic(r: *Reply, arena: Allocator, blocks: *std.ArrayList(?usize), e: AnthropicEvent, out: *Output) !void {
        if (std.mem.eql(u8, e.type, "message_start")) {
            if (e.message) |m| r.tokens.update(m.usage);
        } else if (std.mem.eql(u8, e.type, "content_block_start")) {
            if (e.content_block) |b| {
                if (std.mem.eql(u8, b.type, "tool_use")) _ = try r.newCall(arena, blocks, e.index orelse 0, b.id, b.name);
            }
        } else if (std.mem.eql(u8, e.type, "content_block_delta")) {
            const d = e.delta orelse return;
            if (d.text) |t| try r.addText(arena, t, out);
            if (d.thinking) |t| try out.emit(.{ .reasoning = t });
            if (d.partial_json) |t| if (r.callAt(blocks, e.index orelse 0)) |c| try c.arguments.appendSlice(arena, t);
        } else if (std.mem.eql(u8, e.type, "message_delta")) {
            r.tokens.update(e.usage);
            if (e.delta) |d| {
                if (d.stop_reason) |reason| r.truncated = std.mem.eql(u8, reason, "max_tokens");
            }
        } else if (std.mem.eql(u8, e.type, "message_stop")) {
            r.finished = true;
        }
    }

    fn applyResponses(r: *Reply, arena: Allocator, blocks: *std.ArrayList(?usize), e: ResponsesEvent, out: *Output) !void {
        const block = e.output_index orelse 0;
        if (std.mem.eql(u8, e.type, "response.output_text.delta")) {
            try r.addText(arena, e.delta orelse "", out);
        } else if (std.mem.endsWith(u8, e.type, "reasoning_summary_text.delta") or std.mem.endsWith(u8, e.type, "reasoning_text.delta")) {
            if (e.delta) |t| try out.emit(.{ .reasoning = t });
        } else if (std.mem.eql(u8, e.type, "response.output_item.added")) {
            if (e.item) |item| if (std.mem.eql(u8, item.type, "function_call")) {
                const c = try r.newCall(arena, blocks, block, item.call_id orelse item.id, item.name);
                if (item.arguments) |args| if (c.arguments.items.len == 0) try c.arguments.appendSlice(arena, args);
            };
        } else if (std.mem.eql(u8, e.type, "response.function_call_arguments.delta")) {
            if (e.delta) |t| if (r.callAt(blocks, block)) |c| try c.arguments.appendSlice(arena, t);
        } else if (std.mem.eql(u8, e.type, "response.output_item.done")) {
            if (e.item) |item| if (std.mem.eql(u8, item.type, "function_call")) {
                const c = try r.newCall(arena, blocks, block, item.call_id orelse item.id, item.name);
                if (item.arguments) |args| if (c.arguments.items.len == 0) try c.arguments.appendSlice(arena, args);
            };
        } else if (std.mem.eql(u8, e.type, "response.completed") or std.mem.eql(u8, e.type, "response.incomplete")) {
            if (e.response) |resp| r.tokens.update(resp.usage);
            r.finished = true;
            r.truncated = std.mem.eql(u8, e.type, "response.incomplete");
        } else if (std.mem.eql(u8, e.type, "response.failed") or std.mem.eql(u8, e.type, "error")) {
            r.failure = try arena.dupe(u8, e.message orelse
                if (e.response) |resp| if (resp.@"error") |err| err.message orelse "the response failed" else "the response failed" else "the response failed");
        }
    }

    fn applyChunk(r: *Reply, arena: Allocator, chunk: Chunk, out: *Output) !void {
        // The final usage chunk often has no choices.
        r.tokens.update(chunk.usage orelse if (chunk.x_groq) |g| g.usage else null);
        for (chunk.choices) |choice| try r.apply(arena, choice, out);
    }

    fn callFor(r: *Reply, arena: Allocator, delta: ToolDelta) !*Call {
        // Some servers omit the index; a new id then starts a new call.
        const index = delta.index orelse
            if (delta.id != null or r.calls.items.len == 0) r.calls.items.len else r.calls.items.len - 1;
        if (index > 255) return error.BadToolIndex;
        while (r.calls.items.len <= index) try r.calls.append(arena, .{});
        return &r.calls.items[index];
    }

    fn apply(r: *Reply, arena: Allocator, choice: Choice, out: *Output) !void {
        const d = choice.delta;
        if (d.reasoning orelse d.reasoning_content) |t| try out.emit(.{ .reasoning = t });
        if (d.content) |t| if (t.len > 0) {
            try r.text.appendSlice(arena, t);
            try out.emit(.{ .text = t });
        };
        for (d.tool_calls orelse &.{}) |delta| {
            const call = try r.callFor(arena, delta);
            // Ids and names arrive whole, and some servers repeat them.
            if (delta.id) |id| if (call.id.items.len == 0) try call.id.appendSlice(arena, id);
            const f = delta.function orelse continue;
            if (f.name) |name| if (call.name.items.len == 0) try call.name.appendSlice(arena, name);
            if (f.arguments) |a| try call.arguments.appendSlice(arena, a);
        }
        if (choice.finish_reason) |reason| {
            r.finished = true;
            r.truncated = std.mem.eql(u8, reason, "length");
        }
    }
};

const Chunk = struct {
    choices: []const Choice = &.{},
    usage: ?std.json.Value = null,
    x_groq: ?struct { usage: ?std.json.Value = null } = null,
    @"error": ?std.json.Value = null,
};
const Choice = struct { delta: Delta = .{}, finish_reason: ?[]const u8 = null };
const Delta = struct {
    content: ?[]const u8 = null,
    reasoning: ?[]const u8 = null,
    reasoning_content: ?[]const u8 = null,
    tool_calls: ?[]const ToolDelta = null,
};
const ToolDelta = struct {
    index: ?usize = null,
    id: ?[]const u8 = null,
    function: ?struct { name: ?[]const u8 = null, arguments: ?[]const u8 = null } = null,
};

const AnthropicEvent = struct {
    type: []const u8,
    message: ?struct { usage: ?std.json.Value = null } = null,
    usage: ?std.json.Value = null,
    index: ?usize = null,
    content_block: ?struct { type: []const u8, id: ?[]const u8 = null, name: ?[]const u8 = null } = null,
    delta: ?struct {
        type: ?[]const u8 = null,
        text: ?[]const u8 = null,
        thinking: ?[]const u8 = null,
        partial_json: ?[]const u8 = null,
        stop_reason: ?[]const u8 = null,
    } = null,
    @"error": ?std.json.Value = null,
};

const ResponsesEvent = struct {
    type: []const u8,
    output_index: ?usize = null,
    delta: ?[]const u8 = null,
    message: ?[]const u8 = null,
    item: ?struct {
        type: []const u8,
        id: ?[]const u8 = null,
        call_id: ?[]const u8 = null,
        name: ?[]const u8 = null,
        arguments: ?[]const u8 = null,
    } = null,
    response: ?struct {
        @"error": ?struct { message: ?[]const u8 = null } = null,
        usage: ?std.json.Value = null,
    } = null,
};

const parse_options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

/// Interpose only on the socket reader, below HTTP and TLS buffering.
/// Polling at the SSE layer would stall on buffered records and miss
/// waits for headers, partial events and chunk boundaries.
const InteractiveRead = struct {
    io: std.Io,
    out: *Output,

    const vtable = blk: {
        var v = std.Io.failing.vtable.*;
        v.operate = operate;
        break :blk v;
    };

    fn operate(ctx: ?*anyopaque, op: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        const self: *InteractiveRead = @ptrCast(@alignCast(ctx.?));
        var fds = [_]std.posix.pollfd{
            .{ .fd = op.net_read.socket_handle, .events = std.posix.POLL.IN, .revents = 0 },
            undefined,
        };
        while (fds[0].revents == 0) self.out.poll(&fds, -1) catch return error.Canceled;
        return self.io.operate(op);
    }
};

pub const Provider = struct {
    gpa: Allocator,
    client: http.Client,
    uri: std.Uri,
    headers: []const http.Header,
    user_agent: []const u8,
    protocol: auth.Protocol,
    parser: sse.Parser,
    /// Explains the last `error.Provider`.
    message_buf: [1024]u8 = undefined,
    message: []const u8 = "",
    /// HTTP status from the latest response, when one arrived.
    status: ?u16 = null,

    /// `arena` must outlive the provider.
    pub fn init(gpa: Allocator, arena: Allocator, io: std.Io, config: Config) !Provider {
        _ = arena;
        return .{
            .gpa = gpa,
            .client = .{ .allocator = gpa, .io = io },
            .uri = try std.Uri.parse(config.endpoint),
            .headers = config.headers,
            .user_agent = config.user_agent,
            .protocol = config.protocol,
            .parser = .{ .gpa = gpa },
        };
    }

    pub fn deinit(p: *Provider) void {
        p.parser.deinit();
        p.client.deinit();
    }

    /// Sends `body` and fills `reply`, which keeps partial text on failure.
    pub fn stream(p: *Provider, arena: Allocator, body: []const u8, reply: *Reply, out: *Output) !void {
        p.status = null;
        if (out.composer != null) try out.beginRequest();
        p.streamInner(arena, body, reply, out) catch |err| {
            if (interrupt.requested()) return error.Interrupted;
            switch (err) {
                error.Provider, error.OutOfMemory => |e| return e,
                else => return p.fail("request failed: {t}", .{err}),
            }
        };
        // A shut-down socket can also look like a clean end of stream.
        if (interrupt.requested()) return error.Interrupted;
    }

    fn streamInner(p: *Provider, arena: Allocator, body: []const u8, reply: *Reply, out: *Output) !void {
        var req: http.Client.Request = undefined;
        var response: http.Client.Response = undefined;
        var input: InteractiveRead = .{ .io = p.client.io, .out = out };
        while (true) {
            const reused = p.client.connection_pool.free.first != null;
            req = try p.client.request(.POST, p.uri, .{
                .redirect_behavior = .not_allowed,
                .headers = .{
                    .authorization = .omit,
                    .content_type = .{ .override = "application/json" },
                    .accept_encoding = .{ .override = "identity" },
                    .user_agent = .{ .override = p.user_agent },
                },
                .extra_headers = p.headers,
            });
            const socket_reader = &req.connection.?.stream_reader;
            interrupt.setSocket(socket_reader.stream.socket.handle);
            if (out.composer != null) socket_reader.io = .{ .userdata = &input, .vtable = &InteractiveRead.vtable };
            response = exchange(&req, body) catch |err| {
                socket_reader.io = input.io;
                interrupt.clearSocket();
                req.connection.?.closing = true;
                req.deinit();
                // The server may have dropped an idle pooled connection.
                if (reused and !interrupt.requested()) continue;
                return err;
            };
            break;
        }
        defer req.deinit();
        defer interrupt.clearSocket();
        // A pooled connection outlives this request's input adapter.
        defer req.connection.?.stream_reader.io = input.io;

        const status = response.head.status;
        p.status = @backingInt(status);
        var transfer_buf: [8192]u8 = undefined;
        const reader = response.reader(&transfer_buf);
        if (status != .ok) {
            const text = reader.allocRemaining(arena, .limited(64 * 1024)) catch "";
            return p.fail("HTTP {d}: {s}", .{ @backingInt(status), errorMessage(arena, text) });
        }

        var event_arena: std.heap.ArenaAllocator = .init(p.gpa);
        defer event_arena.deinit();
        p.parser.partial.clearRetainingCapacity();
        // Reads past [DONE] to the end of the body so the connection is reused.
        var blocks: std.ArrayList(?usize) = .empty;
        var call_bytes: usize = 0;
        while (try p.parser.next(reader)) |data| {
            if (data.len == 0 or std.mem.eql(u8, data, "[DONE]")) continue;
            _ = event_arena.reset(.retain_capacity);
            const scratch = event_arena.allocator();
            switch (p.protocol) {
                .chat => {
                    const chunk = std.json.parseFromSliceLeaky(Chunk, scratch, data, parse_options) catch |err|
                        return p.fail("unreadable stream event ({t}): {s}", .{ err, data[0..@min(data.len, 200)] });
                    if (chunk.@"error" != null) return p.fail("{s}", .{errorMessage(scratch, data)});
                    try reply.applyChunk(arena, chunk, out);
                },
                .anthropic => {
                    const event = std.json.parseFromSliceLeaky(AnthropicEvent, scratch, data, parse_options) catch |err|
                        return p.fail("unreadable stream event ({t}): {s}", .{ err, data[0..@min(data.len, 200)] });
                    if (event.@"error" != null) return p.fail("{s}", .{errorMessage(scratch, data)});
                    try reply.applyAnthropic(arena, &blocks, event, out);
                },
                .responses => {
                    const event = std.json.parseFromSliceLeaky(ResponsesEvent, scratch, data, parse_options) catch |err|
                        return p.fail("unreadable stream event ({t}): {s}", .{ err, data[0..@min(data.len, 200)] });
                    try reply.applyResponses(arena, &blocks, event, out);
                    if (reply.failure) |message| return p.fail("{s}", .{message});
                },
            }
            if (out.composer != null) {
                var current = reply.calls.items.len;
                for (reply.calls.items) |*call| current += call.id.items.len + call.name.items.len + call.arguments.items.len;
                try out.modelProgress(current != call_bytes, reply.tokens.output);
                call_bytes = current;
            }
        }
        if (!reply.finished) return p.fail("the stream ended before the reply was complete", .{});
        reply.tokens.finish(p.protocol == .anthropic);
    }

    fn exchange(req: *http.Client.Request, body: []const u8) !http.Client.Response {
        // Not sendBodyComplete: it uses `body` as the writer's buffer, and a
        // partial drain shifts the unsent tail over its start. The agent
        // keeps this buffer as the conversation history, so a request too
        // large for one TLS record would corrupt every request after it.
        req.transfer_encoding = .{ .content_length = body.len };
        var bw = try req.sendBodyUnflushed(&.{});
        try bw.writer.writeAll(body);
        try bw.end();
        try req.connection.?.flush();
        return req.receiveHead(&.{});
    }

    fn fail(p: *Provider, comptime fmt: []const u8, args: anytype) error{Provider} {
        var w: std.Io.Writer = .fixed(&p.message_buf);
        w.print(fmt, args) catch {}; // Truncation is fine for a message.
        p.message = w.buffered();
        return error.Provider;
    }
};

/// Digs `error.message` out of an error body, or returns the body itself.
fn errorMessage(arena: Allocator, text: []const u8) []const u8 {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return text;
    if (root != .object) return text;
    const err = root.object.get("error") orelse return text;
    return switch (err) {
        .string => |s| s,
        .object => |o| if (o.get("message")) |m| (if (m == .string) m.string else text) else text,
        else => text,
    };
}

fn testReply(arena: Allocator, chunks: []const []const u8) !Reply {
    var sink_buf: [64]u8 = undefined;
    var sink: std.Io.Writer.Discarding = .init(&sink_buf);
    var out: Output = .{ .mode = .text, .out = &sink.writer, .err = &sink.writer, .allocator = arena };
    var reply: Reply = .{};
    for (chunks) |c| {
        const chunk = try std.json.parseFromSliceLeaky(Chunk, arena, c, parse_options);
        try reply.applyChunk(arena, chunk, &out);
    }
    return reply;
}

test "interleaved tool-call deltas are joined by index" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const reply = try testReply(arena.allocator(), &.{
        \\{"choices":[{"delta":{"role":"assistant","content":null,"tool_calls":[{"index":0,"id":"a","type":"function","function":{"name":"read","arguments":""}}]}}]}
        ,
        \\{"choices":[{"delta":{"tool_calls":[{"index":1,"id":"b","function":{"name":"bash","arguments":"{\"c"}},{"index":0,"function":{"arguments":"{\"p\":"}}]}}]}
        ,
        \\{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"1}"}},{"index":1,"function":{"arguments":"\":2}"}}]}}]}
        ,
        \\{"choices":[{"delta":{},"finish_reason":"tool_calls"}],"usage":{}}
    });
    try std.testing.expect(reply.finished);
    try std.testing.expectEqual(2, reply.calls.items.len);
    try std.testing.expectEqualStrings("{\"p\":1}", reply.calls.items[0].arguments.items);
    try std.testing.expectEqualStrings("b", reply.calls.items[1].id.items);
    try std.testing.expectEqualStrings("{\"c\":2}", reply.calls.items[1].arguments.items);
}

test "tool calls without an index are split by id" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const reply = try testReply(arena.allocator(), &.{
        \\{"choices":[{"delta":{"tool_calls":[{"id":"a","function":{"name":"read","arguments":"{"}}]}}]}
        ,
        \\{"choices":[{"delta":{"tool_calls":[{"function":{"arguments":"}"}},{"id":"b","function":{"name":"bash","arguments":"{}"}}]}}]}
    });
    try std.testing.expectEqual(2, reply.calls.items.len);
    try std.testing.expectEqualStrings("{}", reply.calls.items[0].arguments.items);
}
