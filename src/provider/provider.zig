//! Streaming model requests in the three wire protocols providers use:
//! chat completions, Anthropic Messages and OpenAI Responses.

const std = @import("std");
const Allocator = std.mem.Allocator;
const http = std.http;
const auth = @import("auth.zig");
const tui = @import("tui");
const interrupt = @import("../core/interrupt.zig");
const sse = @import("sse.zig");
const Tokens = @import("../core/usage.zig").Tokens;
const Output = @import("../ui/output.zig").Output;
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
    /// Text, reasoning, or a tool call arrived. Protocol bookkeeping
    /// events such as message_start don't count as a first token.
    content: bool = false,
    failure: ?[]const u8 = null,
    tokens: Tokens = .{},
    /// The service tier or speed the provider says it used.
    tier: ?[]const u8 = null,

    fn served(r: *Reply, arena: Allocator, value: ?[]const u8) !void {
        const text = value orelse return;
        if (r.tier) |old| if (std.mem.eql(u8, old, text)) return;
        r.tier = try arena.dupe(u8, text);
    }

    /// Anthropic reports speed inside usage, beside a tier that says
    /// nothing about fast mode.
    fn servedSpeed(r: *Reply, arena: Allocator, usage: ?std.json.Value) !void {
        const v = usage orelse return;
        if (v != .object) return;
        const speed = v.object.get("speed") orelse return;
        if (speed == .string) try r.served(arena, speed.string);
    }

    fn addText(r: *Reply, arena: Allocator, t: []const u8, out: *Output) !void {
        if (t.len == 0) return;
        r.content = true;
        try r.text.appendSlice(arena, t);
        try out.emit(.{ .text = t });
    }

    fn addReasoning(r: *Reply, t: []const u8, out: *Output) !void {
        if (t.len == 0) return;
        r.content = true;
        try out.emit(.{ .reasoning = t });
    }

    fn newCall(r: *Reply, arena: Allocator, blocks: *std.ArrayList(?usize), block: usize, id: ?[]const u8, name: ?[]const u8) !*Call {
        if (block > 1023) return error.BadToolIndex;
        while (blocks.items.len <= block) try blocks.append(arena, null);
        if (blocks.items[block]) |i| return &r.calls.items[i];
        r.content = true;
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
            if (e.message) |m| {
                r.tokens.update(m.usage);
                try r.servedSpeed(arena, m.usage);
            }
        } else if (std.mem.eql(u8, e.type, "content_block_start")) {
            if (e.content_block) |b| {
                if (std.mem.eql(u8, b.type, "tool_use")) _ = try r.newCall(arena, blocks, e.index orelse 0, b.id, b.name);
            }
        } else if (std.mem.eql(u8, e.type, "content_block_delta")) {
            const d = e.delta orelse return;
            if (d.text) |t| try r.addText(arena, t, out);
            if (d.thinking) |t| try r.addReasoning(t, out);
            if (d.partial_json) |t| if (r.callAt(blocks, e.index orelse 0)) |c| try c.arguments.appendSlice(arena, t);
        } else if (std.mem.eql(u8, e.type, "message_delta")) {
            r.tokens.update(e.usage);
            try r.servedSpeed(arena, e.usage);
            if (e.delta) |d| {
                if (d.stop_reason) |reason| r.truncated = std.mem.eql(u8, reason, "max_tokens") or
                    std.mem.eql(u8, reason, "model_context_window_exceeded");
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
            if (e.delta) |t| try r.addReasoning(t, out);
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
            if (e.response) |resp| {
                r.tokens.update(resp.usage);
                try r.served(arena, resp.service_tier);
            }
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
        try r.served(arena, chunk.service_tier);
        for (chunk.choices) |choice| try r.apply(arena, choice, out);
    }

    fn callFor(r: *Reply, arena: Allocator, delta: ToolDelta) !*Call {
        // Some servers omit the index; a new id then starts a new call.
        const index = delta.index orelse
            if (delta.id != null or r.calls.items.len == 0) r.calls.items.len else r.calls.items.len - 1;
        if (index > 255) return error.BadToolIndex;
        r.content = true;
        while (r.calls.items.len <= index) try r.calls.append(arena, .{});
        return &r.calls.items[index];
    }

    fn apply(r: *Reply, arena: Allocator, choice: Choice, out: *Output) !void {
        const d = choice.delta;
        if (d.reasoning orelse d.reasoning_content) |t| try r.addReasoning(t, out);
        if (d.content) |t| try r.addText(arena, t, out);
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
            // Mistral and Z.AI have their own names for a full context.
            r.truncated = for ([_][]const u8{ "length", "model_length", "model_context_window_exceeded" }) |name| {
                if (std.mem.eql(u8, reason, name)) break true;
            } else false;
        }
    }
};

const Chunk = struct {
    choices: []const Choice = &.{},
    usage: ?std.json.Value = null,
    service_tier: ?[]const u8 = null,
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
        service_tier: ?[]const u8 = null,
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

/// One HTTP attempt, including a refused or interrupted one. Offsets are
/// monotonic milliseconds from just before connection setup; started_ms
/// places that attempt beside tool and child records from other processes.
pub const RequestTiming = struct {
    started_ms: i64,
    elapsed_ms: i64 = 0,
    head_ms: ?i64 = null,
    first_event_ms: ?i64 = null,
    first_content_ms: ?i64 = null,
    finished_ms: ?i64 = null,
    status: ?u16 = null,
    ok: bool = false,
    connection_reused: bool = false,
    stale_connection_retry: bool = false,
    request_bytes: usize,
    retry_delay_ms: ?u64 = null,
    tokens: Tokens = .{},
};

pub const TimingSink = struct {
    context: *anyopaque,
    record: *const fn (*anyopaque, RequestTiming) void,
};

const TimingState = struct {
    io: std.Io,
    started: std.Io.Timestamp,
    timing: RequestTiming,

    fn init(io: std.Io, request_bytes: usize) TimingState {
        return .{
            .io = io,
            .started = std.Io.Clock.awake.now(io),
            .timing = .{
                .started_ms = std.Io.Clock.real.now(io).toMilliseconds(),
                .request_bytes = request_bytes,
            },
        };
    }

    fn elapsed(s: *const TimingState) i64 {
        return s.started.durationTo(std.Io.Clock.awake.now(s.io)).toMilliseconds();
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
    mode: @import("modes.zig").Mode = .none,
    /// The model ID the mode swapped in, if it did.
    variant: ?[]const u8 = null,
    /// Explains the last `error.Provider`.
    message_buf: [1024]u8 = undefined,
    message: []const u8 = "",
    /// HTTP status from the latest response, when one arrived.
    status: ?u16 = null,
    /// How often one request may be resent after a rate limit or overload.
    retries: u8 = default_retries,
    retryable: bool = false,
    retry_after_ms: ?u64 = null,

    pub const default_retries = 5;
    /// Past this much waiting on one request, the error is more useful.
    const max_wait_ms = 120_000;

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
            .mode = config.mode,
            .variant = variantOf(config),
            .parser = .{ .gpa = gpa },
        };
    }

    /// Points later requests at another resolved provider.
    pub fn configure(p: *Provider, config: Config) !void {
        p.uri = try std.Uri.parse(config.endpoint);
        p.headers = config.headers;
        p.user_agent = config.user_agent;
        p.protocol = config.protocol;
        p.mode = config.mode;
        p.variant = variantOf(config);
    }

    fn variantOf(config: Config) ?[]const u8 {
        return if (std.mem.eql(u8, config.model, config.chosenModel())) null else config.model;
    }

    /// The mode is a likely reason for a refusal, and it may have picked a
    /// model ID the user never typed, so an error names both. They come
    /// before the provider's text, which can be long enough to be cut.
    fn refused(p: *Provider, text: []const u8, wait_ms: ?u64) error{Provider} {
        var buf: [400]u8 = undefined;
        const context: []const u8 = if (p.mode == .none)
            ""
        else if (p.variant) |model|
            std.fmt.bufPrint(&buf, " in {t} mode as {s}", .{ p.mode, model }) catch ""
        else
            std.fmt.bufPrint(&buf, " in {t} mode", .{p.mode}) catch "";
        if (wait_ms) |ms| return p.fail("HTTP {d}{s}: {s} (retry after {d}s)", .{ p.status.?, context, text, ms / 1000 });
        return p.fail("HTTP {d}{s}: {s}", .{ p.status.?, context, text });
    }

    pub fn deinit(p: *Provider) void {
        p.parser.deinit();
        p.client.deinit();
    }

    /// Sends `body` and fills `reply`, which keeps partial text on failure.
    pub fn stream(p: *Provider, arena: Allocator, body: []const u8, reply: *Reply, out: *Output, sink: ?TimingSink) !void {
        var attempt: u8 = 0;
        var waited: u64 = 0;
        while (true) : (attempt += 1) {
            p.status = null;
            p.retryable = false;
            p.retry_after_ms = null;
            if (out.composer != null) try out.beginRequest();
            var state: ?TimingState = if (sink != null) TimingState.init(p.client.io, body.len) else null;
            const timing: ?*TimingState = if (state) |*s| s else null;
            p.streamInner(arena, body, reply, out, timing) catch |err| {
                if (interrupt.requested()) {
                    p.recordTiming(sink, timing, reply, false);
                    return error.Interrupted;
                }
                switch (err) {
                    error.Provider => {
                        // Only a refused request is retryable. Once a 200
                        // starts streaming, a resend could repeat output.
                        if (p.retryable and attempt < p.retries) {
                            var random: [2]u8 = undefined;
                            p.client.io.random(&random);
                            const delay = retryDelay(attempt, p.retry_after_ms, std.mem.readInt(u16, &random, .little));
                            if (waited +| delay <= max_wait_ms) {
                                waited += delay;
                                if (timing) |s| s.timing.retry_delay_ms = delay;
                                p.recordTiming(sink, timing, reply, false);
                                try p.waitToRetry(delay, attempt + 1, out);
                                continue;
                            }
                        }
                        p.recordTiming(sink, timing, reply, false);
                        return error.Provider;
                    },
                    error.OutOfMemory => |e| {
                        p.recordTiming(sink, timing, reply, false);
                        return e;
                    },
                    else => {
                        p.recordTiming(sink, timing, reply, false);
                        return p.fail("request failed: {t}", .{err});
                    },
                }
            };
            // A shut-down socket can also look like a clean end of stream.
            const interrupted = interrupt.requested();
            p.recordTiming(sink, timing, reply, !interrupted);
            if (interrupted) return error.Interrupted;
            return;
        }
    }

    fn recordTiming(p: *Provider, sink: ?TimingSink, timing: ?*TimingState, reply: *Reply, ok: bool) void {
        const state = timing orelse return;
        state.timing.elapsed_ms = state.elapsed();
        state.timing.status = p.status;
        state.timing.ok = ok;
        if (ok) state.timing.tokens = reply.tokens;
        sink.?.record(sink.?.context, state.timing);
    }

    fn waitToRetry(p: *Provider, delay: u64, attempt: u8, out: *Output) !void {
        const until = tui.session.milliseconds() + @as(i64, @intCast(delay));
        try out.beginRetry(p.status.?, until, delay, attempt, p.retries);
        // std's poll resumes after EINTR, so short slices keep Ctrl-C prompt.
        while (!interrupt.requested()) {
            const left = until - tui.session.milliseconds();
            if (left <= 0) break;
            const slice: i32 = @intCast(@min(left, 50));
            if (out.composer != null) {
                var fds: [1]std.posix.pollfd = undefined;
                try out.poll(&fds, slice);
            } else {
                var none: [0]std.posix.pollfd = .{};
                _ = try std.posix.poll(&none, slice);
            }
        }
        out.endRetry();
        if (interrupt.requested()) return error.Interrupted;
    }

    fn streamInner(p: *Provider, arena: Allocator, body: []const u8, reply: *Reply, out: *Output, timing: ?*TimingState) !void {
        var req: http.Client.Request = undefined;
        var response: http.Client.Response = undefined;
        var input: InteractiveRead = .{ .io = p.client.io, .out = out };
        while (true) {
            const reused = p.client.connection_pool.free.first != null;
            if (timing) |s| s.timing.connection_reused = reused;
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
                if (reused and !interrupt.requested()) {
                    if (timing) |s| s.timing.stale_connection_retry = true;
                    continue;
                }
                return err;
            };
            break;
        }
        defer req.deinit();
        defer interrupt.clearSocket();
        // A pooled connection outlives this request's input adapter.
        defer req.connection.?.stream_reader.io = input.io;

        if (timing) |s| s.timing.head_ms = s.elapsed();
        const status = response.head.status;
        p.status = @backingInt(status);
        // Reading the body invalidates the header bytes.
        if (status != .ok) p.retry_after_ms = retryAfter(response.head.iterateHeaders());
        var transfer_buf: [8192]u8 = undefined;
        const reader = response.reader(&transfer_buf);
        if (status != .ok) {
            const text = reader.allocRemaining(arena, .limited(64 * 1024)) catch "";
            // An exhausted balance is also a 429, but waiting won't refill it.
            p.retryable = switch (p.status.?) {
                // 498 is Groq out of flex capacity; 408 is OpenAI timing
                // out a queued flex request.
                408, 429, 498, 503, 529 => std.mem.find(u8, text, "insufficient_quota") == null,
                else => false,
            };
            if (p.retryable) if (p.retry_after_ms) |ms| if (ms > max_wait_ms)
                return p.refused(errorMessage(arena, text), ms);
            return p.refused(errorMessage(arena, text), null);
        }

        var event_arena: std.heap.ArenaAllocator = .init(p.gpa);
        defer event_arena.deinit();
        p.parser.partial.clearRetainingCapacity();
        // Reads past [DONE] to the end of the body so the connection is reused.
        var blocks: std.ArrayList(?usize) = .empty;
        var call_bytes: usize = 0;
        while (try p.parser.next(reader)) |data| {
            if (timing) |s| if (data.len > 0 and s.timing.first_event_ms == null) {
                s.timing.first_event_ms = s.elapsed();
            };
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
            if (timing) |s| {
                if (reply.content and s.timing.first_content_ms == null)
                    s.timing.first_content_ms = s.elapsed();
                if (reply.finished and s.timing.finished_ms == null)
                    s.timing.finished_ms = s.elapsed();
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
        if (out.composer != null) out.modelDone(reply.tokens.input);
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

    pub fn fail(p: *Provider, comptime fmt: []const u8, args: anytype) error{Provider} {
        var w: std.Io.Writer = .fixed(&p.message_buf);
        w.print(fmt, args) catch {}; // Truncation is fine for a message.
        p.message = w.buffered();
        return error.Provider;
    }
};

fn retryAfter(headers: http.HeaderIterator) ?u64 {
    var it = headers;
    var result: ?u64 = null;
    while (it.next()) |h| {
        // The millisecond form is more precise, so it wins in either order.
        if (std.ascii.eqlIgnoreCase(h.name, "retry-after-ms")) {
            if (wholeNumber(h.value)) |ms| return ms;
        } else if (std.ascii.eqlIgnoreCase(h.name, "retry-after")) {
            if (wholeNumber(h.value)) |s| result = s *| 1000;
        }
    }
    return result;
}

/// Rounds a decimal up. An HTTP date gives null, leaving plain backoff.
fn wholeNumber(value: []const u8) ?u64 {
    const text = std.mem.trim(u8, value, " \t");
    const dot = std.mem.findScalar(u8, text, '.') orelse return std.fmt.parseInt(u64, text, 10) catch null;
    const whole = std.fmt.parseInt(u64, text[0..dot], 10) catch return null;
    const fraction = std.mem.trimEnd(u8, text[dot + 1 ..], "0");
    return whole +| @intFromBool(fraction.len > 0);
}

/// The server's wait, or 1s doubling. Jitter only adds to it, so parallel
/// subagents spread out without resending before the server allows it.
fn retryDelay(attempt: u8, retry_after_ms: ?u64, random: u16) u64 {
    const backoff = @as(u64, 1000) << @intCast(@min(attempt, 6));
    const asked = retry_after_ms orelse 0;
    const wait = if (asked > 0) asked else backoff;
    const spread: u64 = @min(wait / 4, 2000);
    return wait +| spread * random / std.math.maxInt(u16);
}

test "retry waits honor the server and otherwise back off" {
    try std.testing.expectEqual(1000, retryDelay(0, null, 0));
    try std.testing.expectEqual(10_000, retryDelay(3, 0, std.math.maxInt(u16)));
    try std.testing.expectEqual(7000, retryDelay(4, 7000, 0));
    try std.testing.expectEqual(62_000, retryDelay(0, 60_000, std.math.maxInt(u16)));
    try std.testing.expectEqual(3000, retryAfter(.init("HTTP/1.1 429 x\r\nRetry-After: 2.5\r\n\r\n")).?);
    try std.testing.expectEqual(40, retryAfter(.init("HTTP/1.1 429 x\r\nretry-after-ms: 40\r\nretry-after: 1\r\n\r\n")).?);
    try std.testing.expectEqual(null, retryAfter(.init("HTTP/1.1 429 x\r\nRetry-After: Wed, 21 Oct 2026 07:28:00 GMT\r\n\r\n")));
}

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
