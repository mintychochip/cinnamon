//! Streaming model requests in the three wire protocols providers use:
//! chat completions, Anthropic Messages and OpenAI Responses.

const std = @import("std");
const Allocator = std.mem.Allocator;
const http = std.http;
const auth = @import("auth.zig");
const thinking = @import("thinking.zig");
const tui = @import("tui");
const interrupt = @import("../core/interrupt.zig");
const overflow = @import("overflow.zig");
const sse = @import("sse.zig");
const Tokens = @import("../core/usage.zig").Tokens;
const reportedCost = @import("../core/spending.zig").reportedCost;
const Output = @import("../ui/output.zig").Output;
pub const Config = auth.Config;
const stream_poll_ms = 80;
const max_error_body = 64 * 1024;
const backoff_base_ms = 1000;
const max_backoff_doublings = 6;
const max_jitter_ms = 2000;

pub const Call = struct {
    id: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
    arguments: std.ArrayList(u8) = .empty,
    /// Gemini's thought signature for this call, as the JSON it came in.
    /// The first call of a step has to carry it back or the step is a 400.
    extra: []const u8 = "",
};

/// One signed reasoning detail, merged from the fragments a gateway
/// streams it in. Fragments sharing an index are one block: their text
/// joins, and the signature or encrypted data arrives on a later one.
pub const Detail = struct {
    index: ?i64 = null,
    kind: []const u8 = "",
    id: ?[]const u8 = null,
    format: ?[]const u8 = null,
    text: std.ArrayList(u8) = .empty,
    summary: std.ArrayList(u8) = .empty,
    data: std.ArrayList(u8) = .empty,
    signature: ?[]const u8 = null,
};

/// One block of a reply, in the order it arrived. Anthropic ties a
/// thinking block's signature to everything before it and wants the
/// whole content array back exactly, empty thinking included, and a
/// Responses reasoning item has to return beside the calls it led to.
/// Neither survives being flattened into text plus calls, so the order
/// is kept here and the history is written from it.
pub const Segment = struct {
    kind: enum { thinking, redacted, text, call, reasoning },
    /// Thinking or answer text, a redacted block's data, or a reasoning
    /// item as the JSON it arrived in.
    text: std.ArrayList(u8) = .empty,
    signature: std.ArrayList(u8) = .empty,
    call: usize = 0,
    /// A call segment already owns its call, id or no id yet.
    started: bool = false,
};

/// One assistant message, assembled from deltas. Lives in the caller's arena.
pub const Reply = struct {
    /// Collected without being shown, for requests the user didn't make.
    silent: bool = false,
    text: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(Call) = .empty,
    segments: std.ArrayList(Segment) = .empty,
    /// Chat reasoning as text, and the signed details some gateways
    /// send beside it. Kept because several providers want it back on
    /// the assistant message that carried the tool calls.
    reasoning: std.ArrayList(u8) = .empty,
    /// The field it arrived under, since Together and the local servers
    /// want it back under the same one.
    reasoning_key: []const u8 = "reasoning_content",
    reasoning_details: std.ArrayList(Detail) = .empty,
    finished: bool = false,
    truncated: bool = false,
    /// Text, reasoning, or a tool call arrived. Protocol bookkeeping
    /// events such as message_start don't count as a first token.
    content: bool = false,
    failure: ?[]const u8 = null,
    tokens: Tokens = .{},
    /// What the provider says it charged, in billionths of a dollar.
    cost: ?u64 = null,
    /// The service tier or speed the provider says it used.
    tier: ?[]const u8 = null,
    /// The thinking level the provider says it used for this reply, when
    /// the stream echoes one. Auto sends nothing, so this is often the
    /// only place the settled level is ever named.
    settled_thinking: ?thinking.Level = null,

    /// Records an echoed effort on the reply and, for a reply the user
    /// asked for, on the output at once: `response.created` names it
    /// before any reasoning arrives, and the footer shouldn't wait for
    /// the whole request. An echoed "default" or "adaptive" names no
    /// level, so it leaves earlier evidence alone.
    fn noteEffort(r: *Reply, out: *Output, value: ?[]const u8) void {
        const level = thinking.Level.parse(value orelse return) orelse return;
        if (level == .auto) return;
        r.settled_thinking = level;
        if (!r.silent) out.noteThinking(level, null);
    }

    /// One cumulative usage object. `Tokens.update` knows the common
    /// spellings; Anthropic counts thinking tokens under their own name.
    fn updateTokens(r: *Reply, usage: ?std.json.Value) void {
        r.tokens.update(usage);
        const v = usage orelse return;
        if (v != .object) return;
        for ([_][]const u8{ "output_tokens_details", "completion_tokens_details" }) |parent| {
            const details = v.object.get(parent) orelse continue;
            if (jsonCount(details, "thinking_tokens")) |n| r.tokens.reasoning = n;
        }
        if (jsonCount(v, "thinking_tokens")) |n| r.tokens.reasoning = n;
    }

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
        if (!r.silent) try out.emit(.{ .text = t });
    }

    fn addReasoning(r: *Reply, t: []const u8, out: *Output) !void {
        if (t.len == 0) return;
        r.content = true;
        if (!r.silent) try out.emit(.{ .reasoning = t });
    }

    /// The segment a block index names, started if this is the first
    /// sight of it. Deltas can arrive for a block whose start a server
    /// skipped, so nothing here assumes it saw one.
    fn segment(r: *Reply, arena: Allocator, blocks: *std.ArrayList(?usize), block: usize, kind: @FieldType(Segment, "kind")) !*Segment {
        if (block > 1023) return error.BadToolIndex;
        while (blocks.items.len <= block) try blocks.append(arena, null);
        if (blocks.items[block]) |i| {
            // A block that turns out to be something else than its first
            // delta suggested takes the later, better-informed kind.
            if (r.segments.items[i].kind == .text and kind != .text) r.segments.items[i].kind = kind;
            return &r.segments.items[i];
        }
        blocks.items[block] = r.segments.items.len;
        try r.segments.append(arena, .{ .kind = kind });
        return &r.segments.items[r.segments.items.len - 1];
    }

    fn segmentAt(r: *Reply, blocks: *std.ArrayList(?usize), block: usize) ?*Segment {
        if (block >= blocks.items.len) return null;
        return if (blocks.items[block]) |i| &r.segments.items[i] else null;
    }

    fn newCall(r: *Reply, arena: Allocator, blocks: *std.ArrayList(?usize), block: usize, id: ?[]const u8, name: ?[]const u8) !*Call {
        const seg = try r.segment(arena, blocks, block, .call);
        if (seg.started) return &r.calls.items[seg.call];
        r.content = true;
        seg.kind = .call;
        seg.started = true;
        seg.call = r.calls.items.len;
        try r.calls.append(arena, .{});
        const call = &r.calls.items[r.calls.items.len - 1];
        if (id) |v| try call.id.appendSlice(arena, v);
        if (name) |v| try call.name.appendSlice(arena, v);
        return call;
    }

    fn callAt(r: *Reply, blocks: *std.ArrayList(?usize), block: usize) ?*Call {
        const seg = r.segmentAt(blocks, block) orelse return null;
        return if (seg.started) &r.calls.items[seg.call] else null;
    }

    fn applyAnthropic(r: *Reply, arena: Allocator, blocks: *std.ArrayList(?usize), e: AnthropicEvent, out: *Output) !void {
        // Where an Anthropic-shaped stream echoes `output_config` or an
        // effort, on the message, the event or its delta.
        if (e.delta) |d| r.noteEffort(out, effortIn(d.output_config) orelse d.effort);
        if (e.message) |m| r.noteEffort(out, effortIn(m.output_config) orelse m.effort orelse m.reasoning_effort);
        r.noteEffort(out, effortIn(e.output_config) orelse e.effort);
        if (std.mem.eql(u8, e.type, "message_start")) {
            if (e.message) |m| {
                r.updateTokens(m.usage);
                try r.servedSpeed(arena, m.usage);
            }
        } else if (std.mem.eql(u8, e.type, "content_block_start")) {
            if (e.content_block) |b| {
                const block = e.index orelse 0;
                if (std.mem.eql(u8, b.type, "tool_use")) {
                    _ = try r.newCall(arena, blocks, block, b.id, b.name);
                } else if (std.mem.eql(u8, b.type, "thinking")) {
                    const seg = try r.segment(arena, blocks, block, .thinking);
                    // Newer Claude models may omit the text entirely.
                    // The block itself settles Auto at the low end now;
                    // its signature says how much further it went.
                    if (!r.silent) out.noteReasoningBytes(600);
                    if (b.thinking) |t| {
                        try seg.text.appendSlice(arena, t);
                        try r.addReasoning(t, out);
                    }
                    if (b.signature) |t| {
                        try seg.signature.appendSlice(arena, t);
                        if (!r.silent) out.noteReasoningBytes(t.len);
                    }
                    r.content = true;
                } else if (std.mem.eql(u8, b.type, "redacted_thinking")) {
                    // It arrives whole, and only the API can read it.
                    const seg = try r.segment(arena, blocks, block, .redacted);
                    if (!r.silent) out.noteReasoningBytes(600);
                    if (b.data) |t| {
                        try seg.text.appendSlice(arena, t);
                        if (!r.silent) out.noteReasoningBytes(t.len);
                    }
                    r.content = true;
                } else if (std.mem.eql(u8, b.type, "text")) {
                    const seg = try r.segment(arena, blocks, block, .text);
                    if (b.text) |t| if (t.len > 0) {
                        try seg.text.appendSlice(arena, t);
                        try r.addText(arena, t, out);
                    };
                }
            }
        } else if (std.mem.eql(u8, e.type, "content_block_delta")) {
            const d = e.delta orelse return;
            const block = e.index orelse 0;
            if (d.text) |t| {
                const seg = try r.segment(arena, blocks, block, .text);
                try seg.text.appendSlice(arena, t);
                try r.addText(arena, t, out);
            }
            if (d.thinking) |t| {
                const seg = try r.segment(arena, blocks, block, .thinking);
                try seg.text.appendSlice(arena, t);
                try r.addReasoning(t, out);
            }
            // The signature is the reasoning itself, encrypted. Dropping
            // it loses the block, and on newer models sending the block
            // back without it is a 400.
            if (d.signature) |t| {
                const seg = try r.segment(arena, blocks, block, .thinking);
                try seg.signature.appendSlice(arena, t);
                if (!r.silent) out.noteReasoningBytes(t.len);
                r.content = true;
            }
            if (d.partial_json) |t| if (r.callAt(blocks, block)) |c| try c.arguments.appendSlice(arena, t);
        } else if (std.mem.eql(u8, e.type, "message_delta")) {
            r.updateTokens(e.usage);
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
        // Every event that carries the response object — created,
        // in_progress, completed — echoes the reasoning it resolved,
        // auto included. The first one settles the footer.
        if (e.response) |resp| r.noteEffort(out, effortIn(resp.reasoning) orelse resp.reasoning_effort orelse effortIn(resp.output_config));
        if (std.mem.eql(u8, e.type, "response.output_text.delta")) {
            const t = e.delta orelse "";
            if (t.len > 0) {
                const seg = try r.segment(arena, blocks, block, .text);
                try seg.text.appendSlice(arena, t);
                try r.addText(arena, t, out);
            }
        } else if (std.mem.endsWith(u8, e.type, "reasoning_summary_text.delta") or std.mem.endsWith(u8, e.type, "reasoning_text.delta")) {
            if (e.delta) |t| try r.addReasoning(t, out);
        } else if (std.mem.eql(u8, e.type, "response.output_item.added") or std.mem.eql(u8, e.type, "response.output_item.done")) {
            const item = e.item orelse return;
            const kind = jsonText(item, "type") orelse return;
            const done = std.mem.endsWith(u8, e.type, "done");
            if (std.mem.eql(u8, kind, "function_call")) {
                const c = try r.newCall(arena, blocks, block, jsonText(item, "call_id") orelse jsonText(item, "id"), jsonText(item, "name"));
                if (jsonText(item, "arguments")) |args| if (c.arguments.items.len == 0) try c.arguments.appendSlice(arena, args);
            } else if (std.mem.eql(u8, kind, "reasoning")) {
                const seg = try r.segment(arena, blocks, block, .reasoning);
                seg.kind = .reasoning;
                r.content = true;
                // The finished item carries the encrypted content, and
                // with store:false nothing else brings the reasoning
                // back. It goes into the history exactly as it arrived,
                // since cinnamon doesn't know which of its fields the
                // backend checks.
                if (done) {
                    seg.text.clearRetainingCapacity();
                    try seg.text.appendSlice(arena, try std.json.Stringify.valueAlloc(arena, item, .{}));
                }
            } else if (std.mem.eql(u8, kind, "message")) {
                _ = try r.segment(arena, blocks, block, .text);
            }
        } else if (std.mem.eql(u8, e.type, "response.function_call_arguments.delta")) {
            if (e.delta) |t| if (r.callAt(blocks, block)) |c| try c.arguments.appendSlice(arena, t);
        } else if (std.mem.eql(u8, e.type, "response.completed") or std.mem.eql(u8, e.type, "response.incomplete")) {
            if (e.response) |resp| {
                r.updateTokens(resp.usage);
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
        r.noteEffort(out, chunk.reasoning_effort orelse effortIn(chunk.reasoning) orelse effortIn(chunk.output_config));
        // The final usage chunk often has no choices.
        r.updateTokens(chunk.usage orelse if (chunk.x_groq) |g| g.usage else null);
        if (reportedCost(chunk.usage)) |cost| r.cost = cost;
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

    fn noteReasoning(r: *Reply, arena: Allocator, t: []const u8, out: *Output) !void {
        try r.reasoning.appendSlice(arena, t);
        try r.addReasoning(t, out);
    }

    fn mergeDetail(r: *Reply, arena: Allocator, item: std.json.Value) !void {
        const index: ?i64 = if (item == .object) if (item.object.get("index")) |v| switch (v) {
            .integer => |n| n,
            .float => |n| @intFromFloat(n),
            else => null,
        } else null else null;
        const detail: *Detail = found: {
            if (index) |wanted| for (r.reasoning_details.items) |*one| {
                if (one.index == wanted) break :found one;
            };
            try r.reasoning_details.append(arena, .{ .index = index });
            break :found &r.reasoning_details.items[r.reasoning_details.items.len - 1];
        };
        if (jsonText(item, "type")) |t| detail.kind = try arena.dupe(u8, t);
        if (jsonText(item, "id")) |t| detail.id = try arena.dupe(u8, t);
        if (jsonText(item, "format")) |t| detail.format = try arena.dupe(u8, t);
        if (jsonText(item, "signature")) |t| if (t.len > 0) {
            detail.signature = try arena.dupe(u8, t);
        };
        if (jsonText(item, "text")) |t| try detail.text.appendSlice(arena, t);
        if (jsonText(item, "summary")) |t| try detail.summary.appendSlice(arena, t);
        if (jsonText(item, "data")) |t| try detail.data.appendSlice(arena, t);
        r.content = true;
    }

    fn apply(r: *Reply, arena: Allocator, choice: Choice, out: *Output) !void {
        const d = choice.delta;
        if (d.reasoning) |t| {
            r.reasoning_key = "reasoning";
            try r.noteReasoning(arena, t, out);
        } else if (d.reasoning_content) |t| try r.noteReasoning(arena, t, out);
        if (d.reasoning_details) |details| if (details == .array) {
            for (details.array.items) |item| try r.mergeDetail(arena, item);
        };
        // Mistral streams thinking as a list of typed chunks, mixes the
        // last thinking fragment and the first answer text into one
        // transition list, and only then switches to plain strings. A
        // parser that expects a string loses the start of the answer.
        if (d.content) |content| switch (content) {
            .string => |t| try r.addText(arena, t, out),
            .array => |chunks| for (chunks.items) |chunk| {
                const kind = jsonText(chunk, "type") orelse continue;
                if (std.mem.eql(u8, kind, "thinking")) {
                    if (chunk.object.get("thinking")) |inner| switch (inner) {
                        .string => |t| try r.noteReasoning(arena, t, out),
                        .array => |parts| for (parts.items) |part| {
                            if (jsonText(part, "text")) |t| try r.noteReasoning(arena, t, out);
                        },
                        else => {},
                    };
                } else if (jsonText(chunk, "text")) |t| try r.addText(arena, t, out);
            },
            else => {},
        };
        for (d.tool_calls orelse &.{}) |delta| {
            const call = try r.callFor(arena, delta);
            if (delta.id) |id| try mergeDeltaText(arena, &call.id, id);
            if (delta.extra_content) |extra| if (extra == .object) {
                call.extra = try std.json.Stringify.valueAlloc(arena, extra, .{});
            };
            const f = delta.function orelse continue;
            if (f.name) |name| try mergeDeltaText(arena, &call.name, name);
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

/// Chat ids and names usually arrive whole, but a server may fragment
/// either, repeat it, or resend everything it has sent so far.
fn mergeDeltaText(arena: Allocator, text: *std.ArrayList(u8), delta: []const u8) !void {
    if (std.mem.startsWith(u8, delta, text.items)) {
        try text.appendSlice(arena, delta[text.items.len..]);
    } else if (!std.mem.startsWith(u8, text.items, delta)) {
        try text.appendSlice(arena, delta);
    }
}

const Chunk = struct {
    choices: []const Choice = &.{},
    usage: ?std.json.Value = null,
    service_tier: ?[]const u8 = null,
    /// Echoed effort, where a gateway sends it back. `reasoning` stays
    /// a whole value: only an object's `effort` means anything here.
    reasoning_effort: ?[]const u8 = null,
    reasoning: ?std.json.Value = null,
    output_config: ?std.json.Value = null,
    x_groq: ?struct { usage: ?std.json.Value = null } = null,
    @"error": ?std.json.Value = null,
};
const Choice = struct { delta: Delta = .{}, finish_reason: ?[]const u8 = null };
const Delta = struct {
    /// A string, or Mistral's list of thinking and text chunks.
    content: ?std.json.Value = null,
    reasoning: ?[]const u8 = null,
    reasoning_content: ?[]const u8 = null,
    reasoning_details: ?std.json.Value = null,
    tool_calls: ?[]const ToolDelta = null,
};
const ToolDelta = struct {
    index: ?usize = null,
    id: ?[]const u8 = null,
    function: ?struct { name: ?[]const u8 = null, arguments: ?[]const u8 = null } = null,
    /// Gemini signs a tool call with the thought that produced it.
    extra_content: ?std.json.Value = null,
};

fn jsonText(v: std.json.Value, name: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const found = v.object.get(name) orelse return null;
    return if (found == .string) found.string else null;
}

/// The `effort` of a `reasoning` or `output_config` object, if it has one.
fn effortIn(v: ?std.json.Value) ?[]const u8 {
    return jsonText(v orelse return null, "effort");
}

fn jsonCount(v: std.json.Value, name: []const u8) ?u64 {
    if (v != .object) return null;
    return switch (v.object.get(name) orelse return null) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        .number_string => |s| std.fmt.parseInt(u64, s, 10) catch null,
        else => null,
    };
}

const AnthropicEvent = struct {
    type: []const u8,
    message: ?struct {
        usage: ?std.json.Value = null,
        output_config: ?std.json.Value = null,
        effort: ?[]const u8 = null,
        reasoning_effort: ?[]const u8 = null,
    } = null,
    usage: ?std.json.Value = null,
    output_config: ?std.json.Value = null,
    effort: ?[]const u8 = null,
    index: ?usize = null,
    content_block: ?struct {
        type: []const u8,
        id: ?[]const u8 = null,
        name: ?[]const u8 = null,
        text: ?[]const u8 = null,
        thinking: ?[]const u8 = null,
        signature: ?[]const u8 = null,
        data: ?[]const u8 = null,
    } = null,
    delta: ?struct {
        type: ?[]const u8 = null,
        text: ?[]const u8 = null,
        thinking: ?[]const u8 = null,
        signature: ?[]const u8 = null,
        partial_json: ?[]const u8 = null,
        stop_reason: ?[]const u8 = null,
        output_config: ?std.json.Value = null,
        effort: ?[]const u8 = null,
    } = null,
    @"error": ?std.json.Value = null,
};

const ResponsesEvent = struct {
    type: []const u8,
    output_index: ?usize = null,
    delta: ?[]const u8 = null,
    message: ?[]const u8 = null,
    /// Kept whole, because a reasoning item has to go back as it came.
    item: ?std.json.Value = null,
    response: ?struct {
        @"error": ?struct { message: ?[]const u8 = null } = null,
        usage: ?std.json.Value = null,
        service_tier: ?[]const u8 = null,
        reasoning: ?std.json.Value = null,
        reasoning_effort: ?[]const u8 = null,
        output_config: ?std.json.Value = null,
    } = null,
};

const parse_options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

/// Interpose only on the socket reader, below HTTP and TLS buffering.
/// Polling at the SSE layer would stall on buffered records and miss
/// waits for headers, partial events and chunk boundaries.
const InteractiveRead = struct {
    io: std.Io,
    out: *Output,
    calls: ?CallHook = null,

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
        while (fds[0].revents == 0) {
            if (self.out.composer != null) {
                self.out.poll(&fds, -1) catch return error.Canceled;
            } else _ = std.posix.poll(fds[0..1], stream_poll_ms) catch return error.Canceled;
            // A pause in the stream still earns the coalesced preview.
            if (self.calls) |hook| hook.flush(hook.context, false) catch return error.Canceled;
        }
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
    /// Approximate shared body bytes with the previous timed attempt, not cache hits.
    stable_prefix_bytes: ?usize = null,
    retry_delay_ms: ?u64 = null,
    tokens: Tokens = .{},
};

pub const TimingSink = struct {
    context: *anyopaque,
    record: *const fn (*anyopaque, RequestTiming) void,
};

/// Called for each tool call an event changed, in every protocol. The
/// provider doesn't know the harness, so parsing the prefix for display
/// belongs to the caller.
pub const CallHook = struct {
    context: *anyopaque,
    update: *const fn (*anyopaque, usize, *const Call) anyerror!void,
    /// Shows coalesced updates; socket waits call it unforced, and the
    /// end of the stream forces whatever arrived last.
    flush: *const fn (*anyopaque, bool) anyerror!void,
};

/// Retain only fingerprints for the first MiB. A mismatch rounds down
/// to the block boundary; matching blocks after a mismatch do not count.
const BodyPrefix = struct {
    const block = 512;
    const limit = 1024 * 1024;
    hashes: [limit / block]u64 = undefined,
    previous_len: ?usize = null,

    fn observe(self: *BodyPrefix, body: []const u8) ?usize {
        const previous = self.previous_len;
        const len = @min(body.len, limit);
        self.previous_len = len;
        var shared: usize = 0;
        var start: usize = 0;
        while (start < len) : (start += block) {
            const end = @min(start + block, len);
            const hash = std.hash.Wyhash.hash(0, body[start..end]);
            const slot = &self.hashes[start / block];
            // A partial block can match only another block of the same length.
            if (shared == start and end == @min(start + block, previous orelse 0) and slot.* == hash)
                shared = end;
            slot.* = hash;
        }
        return if (previous != null) shared else null;
    }
};

test "request prefix counts only consecutive matching blocks from the last body" {
    var prefix: BodyPrefix = .{};
    var body: [BodyPrefix.block * 3 + 5]u8 = @splat(42);
    try std.testing.expectEqual(@as(?usize, null), prefix.observe(&body));
    try std.testing.expectEqual(body.len, prefix.observe(&body).?);
    body[BodyPrefix.block + 1] = 0;
    try std.testing.expectEqual(BodyPrefix.block, prefix.observe(&body).?);
    try std.testing.expectEqual(body.len, prefix.observe(&body).?);
    body[0] = 0;
    try std.testing.expectEqual(0, prefix.observe(&body).?);
    try std.testing.expectEqual(BodyPrefix.block, prefix.observe(body[0 .. BodyPrefix.block + 1]).?);
    try std.testing.expectEqual(BodyPrefix.block, prefix.observe(&body).?);
}

test "request prefix stops at the fingerprint budget" {
    var prefix: BodyPrefix = .{};
    const body = try std.testing.allocator.alloc(u8, BodyPrefix.limit + 1);
    defer std.testing.allocator.free(body);
    @memset(body, 42);
    _ = prefix.observe(body);
    try std.testing.expectEqual(BodyPrefix.limit, prefix.observe(body).?);
}

const TimingState = struct {
    io: std.Io,
    started: std.Io.Timestamp,
    timing: RequestTiming,

    fn init(io: std.Io, request_bytes: usize, stable_prefix_bytes: ?usize) TimingState {
        return .{
            .io = io,
            .started = std.Io.Clock.awake.now(io),
            .timing = .{
                .started_ms = std.Io.Clock.real.now(io).toMilliseconds(),
                .request_bytes = request_bytes,
                .stable_prefix_bytes = stable_prefix_bytes,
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
    prefix: BodyPrefix = .{},
    mode: @import("modes.zig").Mode = .none,
    thinking: @import("thinking.zig").Level = .auto,
    /// The model ID the mode swapped in, if it did.
    variant: ?[]const u8 = null,
    /// Explains the last `error.Provider`.
    message_buf: [1024]u8 = undefined,
    message: []const u8 = "",
    /// HTTP status from the latest response, when one arrived.
    status: ?u16 = null,
    /// The latest request went out whole, so it may be charged for even if
    /// no response came back.
    sent: bool = false,
    /// How often one request may be resent after a rate limit or overload.
    retries: u8 = default_retries,
    cache_key_refused: bool = false,
    /// The last request didn't fit the model's context, and nothing came back.
    too_long: bool = false,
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
            .thinking = config.thinking,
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
        p.thinking = config.thinking;
        p.variant = variantOf(config);
    }

    fn variantOf(config: Config) ?[]const u8 {
        return if (std.mem.eql(u8, config.model, config.chosenModel())) null else config.model;
    }

    /// The mode and the thinking level are the likely reasons for a
    /// refusal, and a mode may have picked a model ID the user never
    /// typed, so an error names them all. They come before the
    /// provider's text, which can be long enough to be cut.
    fn refused(p: *Provider, text: []const u8, wait_ms: ?u64) error{Provider} {
        var buf: [400]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        if (p.mode != .none) {
            w.print(" in {s} mode", .{p.mode.name()}) catch {};
            if (p.variant) |model| w.print(" as {s}", .{model}) catch {};
        }
        if (p.thinking != .auto) w.print(" with {t} thinking", .{p.thinking}) catch {};
        const context = w.buffered();
        if (wait_ms) |ms| return p.fail("HTTP {d}{s}: {s} (retry after {d}s)", .{ p.status.?, context, text, ms / 1000 });
        return p.fail("HTTP {d}{s}: {s}", .{ p.status.?, context, text });
    }

    pub fn deinit(p: *Provider) void {
        p.parser.deinit();
        p.client.deinit();
    }

    /// Sends `body` and fills `reply`, which keeps partial text on failure.
    pub fn stream(p: *Provider, arena: Allocator, body: []const u8, reply: *Reply, out: *Output, sink: ?TimingSink, calls: ?CallHook) !void {
        var attempt: u8 = 0;
        var waited: u64 = 0;
        while (true) : (attempt += 1) {
            p.status = null;
            p.sent = false;
            p.retryable = false;
            p.cache_key_refused = false;
            p.too_long = false;
            p.retry_after_ms = null;
            if (out.composer != null) try out.beginRequest();
            var state: ?TimingState = null;
            if (sink != null) {
                state = TimingState.init(p.client.io, body.len, p.prefix.observe(body));
            } else p.prefix.previous_len = null;
            const timing: ?*TimingState = if (state) |*s| s else null;
            p.streamInner(arena, body, reply, out, timing, calls) catch |err| {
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

    fn streamInner(p: *Provider, arena: Allocator, body: []const u8, reply: *Reply, out: *Output, timing: ?*TimingState, calls: ?CallHook) !void {
        var req: http.Client.Request = undefined;
        var response: http.Client.Response = undefined;
        var input: InteractiveRead = .{ .io = p.client.io, .out = out, .calls = calls };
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
            if (out.composer != null or calls != null) socket_reader.io = .{ .userdata = &input, .vtable = &InteractiveRead.vtable };
            response = exchange(&req, body, &p.sent) catch |err| {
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
            const text = reader.allocRemaining(arena, .limited(max_error_body)) catch "";
            p.cache_key_refused = cacheKeyRefused(p.status.?, text);
            p.too_long = overflow.refused(arena, p.status.?, text);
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
        var call_bytes: std.ArrayList(usize) = .empty;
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
                    if (chunk.@"error" != null) return p.failedInStream(scratch, data, reply, errorMessage(scratch, data));
                    try reply.applyChunk(arena, chunk, out);
                },
                .anthropic => {
                    const event = std.json.parseFromSliceLeaky(AnthropicEvent, scratch, data, parse_options) catch |err|
                        return p.fail("unreadable stream event ({t}): {s}", .{ err, data[0..@min(data.len, 200)] });
                    if (event.@"error" != null) return p.failedInStream(scratch, data, reply, errorMessage(scratch, data));
                    try reply.applyAnthropic(arena, &blocks, event, out);
                },
                .responses => {
                    const event = std.json.parseFromSliceLeaky(ResponsesEvent, scratch, data, parse_options) catch |err|
                        return p.fail("unreadable stream event ({t}): {s}", .{ err, data[0..@min(data.len, 200)] });
                    try reply.applyResponses(arena, &blocks, event, out);
                    if (reply.failure) |message| return p.failedInStream(scratch, data, reply, message);
                },
            }
            if (timing) |s| {
                if (reply.content and s.timing.first_content_ms == null)
                    s.timing.first_content_ms = s.elapsed();
                if (reply.finished and s.timing.finished_ms == null)
                    s.timing.finished_ms = s.elapsed();
            }
            if (out.composer != null or calls != null) {
                var preparing = false;
                while (call_bytes.items.len < reply.calls.items.len) try call_bytes.append(arena, std.math.maxInt(usize));
                for (reply.calls.items, 0..) |*call, i| {
                    const current = call.id.items.len + call.name.items.len + call.arguments.items.len;
                    if (current == call_bytes.items[i]) continue;
                    call_bytes.items[i] = current;
                    preparing = true;
                    if (calls) |hook| try hook.update(hook.context, i, call);
                }
                if (out.composer != null) try out.modelProgress(preparing, reply.tokens.output);
            }
        }
        if (calls) |hook| try hook.flush(hook.context, true);
        if (!reply.finished) return p.fail("the stream ended before the reply was complete", .{});
        reply.tokens.finish(p.protocol == .anthropic);
        if (out.composer != null) out.modelDone(reply.tokens.input);
    }

    /// Some providers refuse a request in the stream, after a 200.
    fn failedInStream(p: *Provider, arena: Allocator, data: []const u8, reply: *const Reply, message: []const u8) error{Provider} {
        p.too_long = !reply.content and overflow.refused(arena, 200, data);
        return p.fail("{s}", .{message});
    }

    fn exchange(req: *http.Client.Request, body: []const u8, sent: *bool) !http.Client.Response {
        // Not sendBodyComplete: it uses `body` as the writer's buffer, and a
        // partial drain shifts the unsent tail over its start. The agent
        // keeps this buffer as the conversation history, so a request too
        // large for one TLS record would corrupt every request after it.
        req.transfer_encoding = .{ .content_length = body.len };
        var bw = try req.sendBodyUnflushed(&.{});
        try bw.writer.writeAll(body);
        try bw.end();
        try req.connection.?.flush();
        sent.* = true;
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
    const backoff = @as(u64, backoff_base_ms) << @intCast(@min(attempt, max_backoff_doublings));
    const asked = retry_after_ms orelse 0;
    const wait = if (asked > 0) asked else backoff;
    const spread: u64 = @min(wait / 4, max_jitter_ms);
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

// Look at the raw validation response: the field can be named in `param`
// or `loc` even when the human-readable message contains no parameter name.
fn cacheKeyRefused(status: u16, text: []const u8) bool {
    return (status == 400 or status == 422) and std.mem.find(u8, text, "prompt_cache_key") != null;
}

test "cache routing fallback only on explicit validation errors" {
    try std.testing.expect(cacheKeyRefused(400, "Unknown parameter: prompt_cache_key"));
    try std.testing.expect(cacheKeyRefused(422, "{\"param\":\"prompt_cache_key\"}"));
    try std.testing.expect(!cacheKeyRefused(400, "context too long"));
    for ([_]u16{ 200, 401, 403, 429, 503 }) |status|
        try std.testing.expect(!cacheKeyRefused(status, "prompt_cache_key"));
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

test "fragmented, repeated and cumulative call names join once" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const reply = try testReply(arena.allocator(), &.{
        \\{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"ca","function":{"name":"exe","arguments":""}}]}}]}
        ,
        \\{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"ll","function":{"name":"cute","arguments":"{"}}]}}]}
        ,
        \\{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call","function":{"name":"execute","arguments":"}"}}]}}]}
        ,
    });
    try std.testing.expectEqualStrings("call", reply.calls.items[0].id.items);
    try std.testing.expectEqualStrings("execute", reply.calls.items[0].name.items);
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

test "thinking keeps its shape: Mistral chunks, signed details, a signed call" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // Mistral mixes the last thinking fragment and the first answer
    // text into one list, then switches to plain strings.
    const mistral = try testReply(arena.allocator(), &.{
        \\{"choices":[{"delta":{"content":[{"type":"thinking","thinking":[{"type":"text","text":"first "}]}]}}]}
        ,
        \\{"choices":[{"delta":{"content":[{"type":"thinking","thinking":[{"type":"text","text":"thought"}]},{"type":"text","text":"The "}]}}]}
        ,
        \\{"choices":[{"delta":{"content":"answer"},"finish_reason":"stop"}]}
        ,
    });
    try std.testing.expectEqualStrings("first thought", mistral.reasoning.items);
    try std.testing.expectEqualStrings("The answer", mistral.text.items);

    // OpenRouter streams one signed block in fragments that share an index.
    const gateway = try testReply(arena.allocator(), &.{
        \\{"choices":[{"delta":{"reasoning":"why","reasoning_details":[{"type":"reasoning.text","text":"why","index":0}]}}]}
        ,
        \\{"choices":[{"delta":{"reasoning_details":[{"type":"reasoning.text","text":" not","index":0,"signature":"sig"}]}}]}
        ,
        \\{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"execute","arguments":"{}"},"extra_content":{"google":{"thought_signature":"t"}}}]},"finish_reason":"tool_calls"}]}
        ,
    });
    try std.testing.expectEqual(1, gateway.reasoning_details.items.len);
    try std.testing.expectEqualStrings("why not", gateway.reasoning_details.items[0].text.items);
    try std.testing.expectEqualStrings("sig", gateway.reasoning_details.items[0].signature.?);
    try std.testing.expect(std.mem.find(u8, gateway.calls.items[0].extra, "thought_signature") != null);
}

test "echoed effort settles each protocol, and cumulative usage counts once" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sink_buf: [64]u8 = undefined;
    var sink: std.Io.Writer.Discarding = .init(&sink_buf);
    var out: Output = .{ .mode = .text, .out = &sink.writer, .err = &sink.writer, .allocator = arena };

    // Responses names the resolved effort on `response.created`, before
    // any reasoning, and the output hears it then rather than at the end.
    var blocks: std.ArrayList(?usize) = .empty;
    var responses: Reply = .{};
    try responses.applyResponses(arena, &blocks, try std.json.parseFromSliceLeaky(ResponsesEvent, arena,
        \\{"type":"response.created","response":{"reasoning":{"effort":"xhigh","summary":"auto"}}}
    , parse_options), &out);
    try testing.expectEqual(thinking.Level.xhigh, out.settled_thinking.?);
    for ([_][]const u8{
        \\{"type":"response.reasoning_summary_text.delta","output_index":0,"delta":"abc"}
        ,
        \\{"type":"response.reasoning_summary_text.delta","output_index":0,"delta":"de"}
        ,
        \\{"type":"response.completed","response":{"reasoning":{"effort":"xhigh"},"usage":{"input_tokens":10,"output_tokens":20,"output_tokens_details":{"reasoning_tokens":12}}}}
    }) |event| try responses.applyResponses(arena, &blocks, try std.json.parseFromSliceLeaky(ResponsesEvent, arena, event, parse_options), &out);
    try testing.expectEqual(thinking.Level.xhigh, responses.settled_thinking.?);
    try testing.expectEqual(5, out.reasoning_bytes);
    try testing.expectEqual(12, responses.tokens.reasoning.?);

    // Chat echoes it flat or nested, and repeated cumulative usage
    // replaces rather than adds, so the agent can add the reply once.
    const chat = try testReply(arena, &.{
        \\{"reasoning":{"effort":"high"},"choices":[{"delta":{"reasoning_content":"why"}}],"usage":{"completion_tokens":8,"completion_tokens_details":{"reasoning_tokens":5}}}
        ,
        \\{"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"completion_tokens":14,"completion_tokens_details":{"reasoning_tokens":9}}}
    });
    try testing.expectEqual(thinking.Level.high, chat.settled_thinking.?);
    try testing.expectEqual(9, chat.tokens.reasoning.?);
    const flat = try testReply(arena, &.{
        \\{"reasoning_effort":"none","choices":[{"delta":{"content":"hi"},"finish_reason":"stop"}]}
    });
    try testing.expectEqual(thinking.Level.off, flat.settled_thinking.?);

    // Anthropic-shaped streams echo `output_config`, and count thinking
    // tokens under their own name.
    var anthropic: Reply = .{};
    var anthropic_blocks: std.ArrayList(?usize) = .empty;
    for ([_][]const u8{
        \\{"type":"message_start","message":{"output_config":{"effort":"max"},"usage":{"input_tokens":10,"output_tokens":1}}}
        ,
        \\{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"deep"}}
        ,
        \\{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":30,"output_tokens_details":{"thinking_tokens":25}}}
    }) |event| try anthropic.applyAnthropic(arena, &anthropic_blocks, try std.json.parseFromSliceLeaky(AnthropicEvent, arena, event, parse_options), &out);
    try testing.expectEqual(thinking.Level.max, anthropic.settled_thinking.?);
    try testing.expectEqual(25, anthropic.tokens.reasoning.?);

    // Claude may omit thinking text entirely, leaving an empty block
    // and its encrypted signature as the only evidence it thought.
    out.beginThinking();
    var omitted: Reply = .{};
    var omitted_blocks: std.ArrayList(?usize) = .empty;
    for ([_][]const u8{
        \\{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}
        ,
        \\{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"abc123"}}
        ,
    }) |event| try omitted.applyAnthropic(arena, &omitted_blocks, try std.json.parseFromSliceLeaky(AnthropicEvent, arena, event, parse_options), &out);
    try testing.expect(out.reasoning_bytes >= 600);
    // A silent reply keeps what it learned to itself, and an echoed
    // "adaptive" names no level at all.
    out.beginThinking();
    var silent: Reply = .{ .silent = true };
    var silent_blocks: std.ArrayList(?usize) = .empty;
    try silent.applyResponses(arena, &silent_blocks, try std.json.parseFromSliceLeaky(ResponsesEvent, arena,
        \\{"type":"response.created","response":{"reasoning":{"effort":"low"}}}
    , parse_options), &out);
    try silent.applyResponses(arena, &silent_blocks, try std.json.parseFromSliceLeaky(ResponsesEvent, arena,
        \\{"type":"response.reasoning_text.delta","output_index":0,"delta":"hidden"}
    , parse_options), &out);
    try testing.expectEqual(thinking.Level.low, silent.settled_thinking.?);
    try testing.expect(out.settled_thinking == null and out.reasoning_bytes == 0);
    var vague: Reply = .{};
    vague.noteEffort(&out, "adaptive");
    vague.noteEffort(&out, "turbo");
    try testing.expect(vague.settled_thinking == null and out.settled_thinking == null);
}
