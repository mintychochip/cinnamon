//! Streaming model requests in the three wire protocols providers use:
//! chat completions, Anthropic Messages and OpenAI Responses.

const std = @import("std");
const Allocator = std.mem.Allocator;
const http = std.http;

const platform = @import("platform");
const linux = platform.linux;
const posix = platform.posix;
const tui = @import("tui");

const interrupt = @import("../core/interrupt.zig");
const reportedCost = @import("../core/spending.zig").reportedCost;
const Tokens = @import("../core/usage.zig").Tokens;
const Output = @import("../ui/output.zig").Output;
const auth = @import("auth.zig");
pub const Config = auth.Config;
const overflow = @import("overflow.zig");
const sse = @import("sse.zig");
const thinking = @import("thinking.zig");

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
    /// A hedge may still replace this stream, so an effort it names before
    /// its first token stays off the footer until the stream has won.
    hold_effort: bool = false,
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
    /// Bytes of assistant output streamed so far (text, reasoning, tool
    /// arguments), for the live token estimate. The provider's reported
    /// count replaces it once the reply completes.
    generated: usize = 0,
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
        if (!r.silent and !r.hold_effort) out.noteThinking(level, null);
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

    /// Output tokens known so far: the provider's count when it has
    /// reported one, otherwise an estimate from the streamed bytes.
    /// Four bytes a token matches the estimate the rest of sairen uses.
    pub fn liveTokens(r: *const Reply) ?u64 {
        if (r.tokens.output) |n| if (n > 0) return n;
        return if (r.generated > 0) @intCast((r.generated + 3) / 4) else null;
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
        r.generated +|= t.len;
        try r.text.appendSlice(arena, t);
        if (!r.silent) {
            out.modelOutput(r.liveTokens());
            try out.emit(.{ .text = t });
        }
    }

    fn addReasoning(r: *Reply, t: []const u8, out: *Output) !void {
        if (t.len == 0) return;
        r.content = true;
        r.generated +|= t.len;
        if (!r.silent) {
            out.modelOutput(r.liveTokens());
            try out.emit(.{ .reasoning = t });
        }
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
                // The output count here is a placeholder; the real one
                // arrives with message_delta, so the live rate uses the
                // streamed estimate until then.
                r.tokens.output = null;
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
            if (d.partial_json) |t| if (r.callAt(blocks, block)) |c| {
                try c.arguments.appendSlice(arena, t);
                r.generated +|= t.len;
            };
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
                if (jsonText(item, "arguments")) |args| if (c.arguments.items.len == 0) {
                    try c.arguments.appendSlice(arena, args);
                    r.generated +|= args.len;
                };
            } else if (std.mem.eql(u8, kind, "reasoning")) {
                const seg = try r.segment(arena, blocks, block, .reasoning);
                seg.kind = .reasoning;
                r.content = true;
                // The finished item carries the encrypted content, and
                // with store:false nothing else brings the reasoning
                // back. It goes into the history exactly as it arrived,
                // since sairen doesn't know which of its fields the
                // backend checks.
                if (done) {
                    seg.text.clearRetainingCapacity();
                    try seg.text.appendSlice(arena, try std.json.Stringify.valueAlloc(arena, item, .{}));
                }
            } else if (std.mem.eql(u8, kind, "message")) {
                _ = try r.segment(arena, blocks, block, .text);
            }
        } else if (std.mem.eql(u8, e.type, "response.function_call_arguments.delta")) {
            if (e.delta) |t| if (r.callAt(blocks, block)) |c| {
                try c.arguments.appendSlice(arena, t);
                r.generated +|= t.len;
            };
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
        // Text and summary are model output; `data` is often encrypted
        // reasoning and would overstate the tokens.
        if (jsonText(item, "text")) |t| {
            try detail.text.appendSlice(arena, t);
            r.generated +|= t.len;
        }
        if (jsonText(item, "summary")) |t| {
            try detail.summary.appendSlice(arena, t);
            r.generated +|= t.len;
        }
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
            if (f.name) |name| {
                const before = call.name.items.len;
                try mergeDeltaText(arena, &call.name, name);
                r.generated +|= call.name.items.len - before;
            }
            if (f.arguments) |a| {
                try call.arguments.appendSlice(arena, a);
                r.generated +|= a.len;
            }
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

/// The connect, TLS handshake and upload come before there's a reader to
/// interpose on, and std blocks in all three, which leaves the composer
/// dead for as long as the network stalls. This is the client's Io with
/// only the socket operations swapped for ones that wait in the composer's
/// poll. Every other call keeps the original userdata, so the state is
/// global, which is safe because Sairen is single-threaded.
///
/// The name lookup and TCP connect aren't operations and still block.
const InteractiveIo = struct {
    var base: std.Io = undefined;
    var out: *Output = undefined;
    var vtable: std.Io.VTable = undefined;

    /// Small enough that a writable socket takes it without blocking.
    const write_piece = 4096;

    fn wrap(io: std.Io, output: *Output) std.Io {
        base = io;
        out = output;
        vtable = io.vtable.*;
        vtable.operate = operate;
        return .{ .userdata = io.userdata, .vtable = &vtable };
    }

    fn operate(ctx: ?*anyopaque, op: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        switch (op) {
            .net_read => |read| try wait(platform.fdOfHandle(read.socket_handle), posix.POLL.IN),
            .net_write => |write| {
                try wait(platform.fdOfHandle(write.socket_handle), posix.POLL.OUT);
                var piece = write.header;
                for (write.data, 0..) |bytes, i| {
                    if (piece.len > 0) break;
                    if (i + 1 < write.data.len or write.splat > 0) piece = bytes;
                }
                // A short write is allowed, and the writer comes back for the rest.
                return base.vtable.operate(ctx, .{ .net_write = .{
                    .socket_handle = write.socket_handle,
                    .header = piece[0..@min(piece.len, write_piece)],
                    .data = &.{""},
                    .splat = 0,
                    .control = write.control,
                } });
            },
            else => {},
        }
        return base.vtable.operate(ctx, op);
    }

    fn wait(fd: posix.fd_t, events: i16) std.Io.Cancelable!void {
        // Headless runs have no composer to keep alive.
        if (out.composer == null) return;
        while (true) {
            if (interrupt.requested()) return error.Canceled;
            var fds = [_]posix.pollfd{ .{ .fd = fd, .events = events, .revents = 0 }, undefined };
            out.poll(&fds, stream_poll_ms) catch return error.Canceled;
            if (fds[0].revents != 0) return;
        }
    }
};

/// Interpose only on the socket reader, below HTTP and TLS buffering.
/// Polling at the SSE layer would stall on buffered records and miss
/// waits for headers, partial events and chunk boundaries.
///
/// This wait is also where a hedge lives, because it's the only place
/// that sees every stall: before the headers, inside a partial event,
/// and after bookkeeping that isn't a first token. Sairen is built
/// single-threaded, so the fallback runs in a forked child and its pipe
/// joins this poll beside the socket and the composer.
const InteractiveRead = struct {
    io: std.Io,
    out: *Output,
    calls: ?CallHook = null,
    race: ?*Race = null,
    /// No-data deadline for this attempt; 0 waits forever.
    stall_ms: u32 = 0,
    last_event: ?i64 = null,
    /// Set when the deadline above, not the user, ended the wait.
    stalled: bool = false,

    const vtable = blk: {
        var v = std.Io.failing.vtable.*;
        v.operate = operate;
        break :blk v;
    };

    fn operate(ctx: ?*anyopaque, op: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        const self: *InteractiveRead = @ptrCast(@alignCast(ctx.?));
        if (self.last_event == null) self.last_event = tui.session.milliseconds();
        while (true) {
            if (interrupt.requested()) {
                if (self.race) |r| r.lose();
                return error.Canceled;
            }
            var fds = [_]posix.pollfd{
                .{ .fd = platform.fdOfHandle(op.net_read.socket_handle), .events = posix.POLL.IN, .revents = 0 },
                .{ .fd = if (self.race) |r| r.fd else -1, .events = posix.POLL.IN, .revents = 0 },
                undefined,
            };
            // Wake at the threshold, but never before looking at the
            // socket: an answer already sitting in it has won, however
            // late this process got scheduled.
            const left: ?i32 = if (self.race) |r| r.left() else null;
            if (self.out.composer != null) {
                self.out.poll(&fds, left orelse -1) catch return error.Canceled;
            } else _ = posix.poll(fds[0..2], if (left) |ms| @min(ms, stream_poll_ms) else stream_poll_ms) catch return error.Canceled;
            // A pause in the stream still earns the coalesced preview.
            if (self.calls) |hook| hook.flush(hook.context, false) catch return error.Canceled;
            if (fds[0].revents != 0) {
                self.last_event = tui.session.milliseconds();
                break;
            }
            // A stream that goes silent is dead: neither the protocol nor
            // the operating system ends a 200 that stops sending, so the
            // reader's deadline does. A running hedge still gets its
            // chance, because the caller waits for it once this cancels.
            if (self.stall_ms != 0 and tui.session.milliseconds() - self.last_event.? > self.stall_ms) {
                self.stalled = true;
                return error.Canceled;
            }
            // The primary gets first look above, so a near tie goes to
            // it and the fallback is only read once it's really ahead.
            if (self.race) |r| {
                if (fds[1].revents != 0) {
                    r.drain();
                    if (r.won) return error.Canceled;
                }
                if (r.due()) r.start(platform.fdOfHandle(op.net_read.socket_handle));
            }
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
    /// A fallback was asked as well, this long into the attempt, and
    /// whether the reply came from it. The offsets stay on the original
    /// clock, because that's the wait the user sat through.
    hedged: bool = false,
    hedge_ms: ?i64 = null,
    fallback: bool = false,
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

/// A second request to a fallback model when this one hasn't produced
/// a first token in time. The provider owns the race; the caller decides
/// whether a fallback exists and pays for whichever request loses.
///
/// `prepare` runs only once the threshold has passed, so a request that
/// answers promptly pays nothing for the feature beyond a clock check in
/// a socket wait it was already making. Returning null declines, which
/// is how a spent budget or an unusable fallback leaves the primary alone.
pub const Hedge = struct {
    after_ms: u64,
    context: *anyopaque,
    prepare: *const fn (*anyopaque, Allocator) anyerror!?Prepared,
    /// A request that really went out and lost, with what it reported.
    /// `fallback` says which one it was. Refusals never arrive here.
    lost: *const fn (*anyopaque, bool, *const Reply, []const u8) void,
    races: usize = 0,
    fallback_won: bool = false,

    pub const Prepared = struct { config: Config, body: []const u8 };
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

/// One attempt's race against a fallback model.
///
/// The fallback runs in a forked child, the way the ACP reader does,
/// because this program is single-threaded and std's HTTP and TLS
/// readers block. The child sends the request on a connection of its
/// own — the primary keeps its pooled one, so a prompt request loses
/// no handshake to the feature — and forwards each event over a pipe
/// as it arrives, marked with whether that event carried a first
/// token. Nothing is shown from the pipe until it has won, and then
/// the buffered events and the rest of the pipe go through the same
/// `readStream` a socket would, so the winner streams live and the
/// loser reaches no transcript, history or tool call.
const Race = struct {
    provider: *Provider,
    hedge: *Hedge,
    arena: Allocator,
    started: std.Io.Timestamp,
    state: enum { waiting, running, done } = .waiting,
    prepared: ?Hedge.Prepared = null,
    pid: i32 = 0,
    fd: i32 = -1,
    incoming: std.ArrayList(u8) = .empty,
    buffered: std.ArrayList(u8) = .empty,
    read: usize = 0,
    sent: bool = false,
    status: ?u16 = null,
    won: bool = false,
    clean: bool = false,
    accounted: bool = false,
    failure: ?[]const u8 = null,
    hedge_ms: ?i64 = null,
    head_ms: ?i64 = null,
    first_data_ms: ?i64 = null,

    fn elapsed(r: *const Race) i64 {
        return r.started.durationTo(std.Io.Clock.awake.now(r.provider.client.io)).toMilliseconds();
    }

    fn left(r: *const Race) ?i32 {
        if (r.state != .waiting) return null;
        return @intCast(@max(0, @as(i64, @intCast(r.hedge.after_ms)) - r.elapsed()));
    }

    fn due(r: *const Race) bool {
        return r.state == .waiting and r.elapsed() >= @as(i64, @intCast(r.hedge.after_ms));
    }

    fn deinit(r: *Race) void {
        r.stop();
        r.incoming.deinit(r.provider.gpa);
        r.buffered.deinit(r.provider.gpa);
    }

    /// Asks the fallback too. Anything that goes wrong here leaves the
    /// primary request exactly as it was, since a hedge that could
    /// break the request it was meant to save wouldn't be worth having.
    fn start(r: *Race, primary: i32) void {
        r.state = .done;
        r.prepared = r.hedge.prepare(r.hedge.context, r.arena) catch null orelse return;
        var fds: [2]i32 = undefined;
        if (posix.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return;
        const parent = linux.getpid();
        const rc = linux.fork();
        if (posix.errno(rc) != .SUCCESS) {
            _ = linux.close(fds[0]);
            _ = linux.close(fds[1]);
            return;
        }
        if (rc == 0) {
            _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(posix.SIG.KILL), 0, 0, 0);
            _ = linux.close(fds[0]);
            // Holding the primary's socket would keep its connection
            // open after the parent closes it, so the server would
            // never see the cancellation this child exists to cause.
            _ = linux.close(primary);
            if (linux.getppid() == parent)
                hedgeChild(r.provider.client.io, r.prepared.?.config, r.prepared.?.body, fds[1]);
            linux.exit_group(0);
        }
        _ = linux.close(fds[1]);
        r.pid = @intCast(rc);
        r.fd = fds[0];
        r.state = .running;
        r.hedge_ms = r.elapsed();
        r.hedge.races += 1;
    }

    /// The fallback lost, or nobody wants it any more. Killing the child
    /// closes its socket, which is the cancellation its server sees;
    /// whatever it had already written still counts toward spending, so
    /// the pipe is drained after the child is gone and before it's priced.
    fn lose(r: *Race) void {
        // Waiting counts too: a first token settles the race before the
        // threshold as surely as after it.
        if (r.state == .waiting) {
            r.state = .done;
            return;
        }
        if (r.state != .running) return;
        r.stop();
        r.account();
    }

    fn stop(r: *Race) void {
        if (r.state != .running) return;
        r.state = .done;
        if (r.pid > 0) _ = linux.kill(r.pid, .KILL);
        if (r.fd >= 0) {
            // The child is dead or dying, so this ends at its EOF.
            while (true) {
                var buf: [16384]u8 = undefined;
                const n = posix.read(r.fd, &buf) catch break;
                if (n == 0) break;
                r.incoming.appendSlice(r.provider.gpa, buf[0..n]) catch break;
                r.frames();
            }
            _ = linux.close(r.fd);
            r.fd = -1;
        }
        if (r.pid > 0) {
            var status: i32 = 0;
            while (posix.errno(linux.waitpid(r.pid, &status, 0)) == .INTR) {}
            r.pid = 0;
        }
    }

    fn account(r: *Race) void {
        if (r.accounted or !r.sent) return;
        // A refusal isn't charged for, here or anywhere else.
        if (r.status != null and r.status.? != 200) return;
        r.accounted = true;
        const reply = r.reported();
        r.hedge.lost(r.hedge.context, true, &reply, r.prepared.?.body);
    }

    /// What the fallback reported before it was stopped, read back out
    /// of its own buffered events and shown to nobody.
    fn reported(r: *Race) Reply {
        var reply: Reply = .{ .silent = true };
        var sink_buf: [64]u8 = undefined;
        var sink: std.Io.Writer.Discarding = .init(&sink_buf);
        var out: Output = .{ .mode = .text, .out = &sink.writer, .err = &sink.writer, .allocator = r.arena };
        var parser: sse.Parser = .{ .gpa = r.provider.gpa };
        defer parser.deinit();
        var reader = std.Io.Reader.fixed(r.buffered.items);
        var blocks: std.ArrayList(?usize) = .empty;
        while (parser.next(&reader) catch null) |data| {
            if (data.len == 0 or std.mem.eql(u8, data, "[DONE]")) continue;
            r.provider.applyEvent(r.arena, r.arena, &blocks, data, &reply, &out) catch return reply;
        }
        return reply;
    }

    fn drain(r: *Race) void {
        if (r.state != .running) return;
        var buf: [16384]u8 = undefined;
        const n = posix.read(r.fd, &buf) catch 0;
        if (n == 0) {
            if (r.failure == null and !r.clean) r.failure = "the fallback request ended unexpectedly";
            r.stop();
            if (!r.won) r.account();
            return;
        }
        r.incoming.appendSlice(r.provider.gpa, buf[0..n]) catch return;
        r.frames();
    }

    fn frames(r: *Race) void {
        while (r.incoming.items.len >= 5) {
            const len: usize = std.mem.readInt(u32, r.incoming.items[1..5], .little);
            if (r.incoming.items.len < 5 + len) return;
            const kind = r.incoming.items[0];
            const payload = r.incoming.items[5 .. 5 + len];
            switch (kind) {
                'H' => {
                    r.sent = true;
                    r.status = std.mem.readInt(u16, payload[0..2], .little);
                    r.head_ms = r.elapsed();
                },
                'D' => {
                    if (r.first_data_ms == null) r.first_data_ms = r.elapsed();
                    r.buffered.appendSlice(r.provider.gpa, payload[1..]) catch return;
                    if (payload[0] != 0) r.won = true;
                },
                'E' => {
                    r.sent = payload[2] != 0;
                    const status = std.mem.readInt(u16, payload[0..2], .little);
                    if (status != 0) r.status = status;
                    r.failure = r.arena.dupe(u8, payload[3..]) catch "the fallback request failed";
                },
                'F' => {
                    r.clean = true;
                    if (!r.won and r.failure == null)
                        r.failure = "the fallback stream ended before the reply was complete";
                },
                else => {},
            }
            const rest = r.incoming.items.len - 5 - len;
            std.mem.copyForwards(u8, r.incoming.items[0..rest], r.incoming.items[5 + len ..]);
            r.incoming.shrinkRetainingCapacity(rest);
            if (kind == 'E' or kind == 'F') {
                const was_running = r.state == .running;
                if (was_running) r.stop();
                if (!r.won) r.account();
                return;
            }
        }
    }

    /// Waits for the pipe, keeping the composer alive the way a socket
    /// wait does. Short slices keep Ctrl-C prompt, since std's poll
    /// resumes after the signal.
    fn waitReadable(r: *Race, out: *Output, calls: ?CallHook) void {
        while (r.state == .running and !interrupt.requested()) {
            var fds = [_]posix.pollfd{
                .{ .fd = r.fd, .events = posix.POLL.IN, .revents = 0 },
                undefined,
            };
            if (out.composer != null) {
                out.poll(&fds, -1) catch return;
            } else _ = posix.poll(fds[0..1], stream_poll_ms) catch return;
            if (calls) |hook| hook.flush(hook.context, false) catch return;
            if (fds[0].revents != 0) return;
        }
    }

    /// The primary failed before a first token while the fallback was
    /// still working, so the fallback gets to finish the job.
    fn wait(r: *Race, out: *Output, calls: ?CallHook) void {
        while (r.state == .running and !r.won and !interrupt.requested()) {
            r.waitReadable(out, calls);
            if (r.state == .running) r.drain();
        }
        if (interrupt.requested()) r.lose();
    }

    fn noteTiming(r: *const Race, timing: ?*TimingState, fallback: bool) void {
        const s = timing orelse return;
        s.timing.hedged = r.hedge_ms != null;
        s.timing.hedge_ms = r.hedge_ms;
        s.timing.fallback = fallback;
        if (fallback) {
            s.timing.head_ms = r.head_ms;
            s.timing.first_event_ms = r.first_data_ms;
            s.timing.connection_reused = false;
            s.timing.request_bytes = r.prepared.?.body.len;
        }
    }

    const Reader = struct {
        race: *Race,
        out: *Output,
        calls: ?CallHook,
        interface: std.Io.Reader,

        fn init(race: *Race, out: *Output, calls: ?CallHook, buffer: []u8) Reader {
            return .{
                .race = race,
                .out = out,
                .calls = calls,
                .interface = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 },
            };
        }

        fn stream(io_r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
            const self: *Reader = @alignCast(@fieldParentPtr("interface", io_r));
            const r = self.race;
            while (r.read == r.buffered.items.len) {
                if (interrupt.requested()) {
                    r.stop();
                    return error.ReadFailed;
                }
                if (r.state != .running)
                    return if (r.clean and r.failure == null) error.EndOfStream else error.ReadFailed;
                r.waitReadable(self.out, self.calls);
                if (r.state == .running and !interrupt.requested()) r.drain();
            }
            const n = try w.write(limit.sliceConst(r.buffered.items[r.read..]));
            r.read += n;
            // A long reply shouldn't be held twice, here and in the reply.
            if (r.read > 65536) {
                const rest = r.buffered.items.len - r.read;
                std.mem.copyForwards(u8, r.buffered.items[0..rest], r.buffered.items[r.read..]);
                r.buffered.shrinkRetainingCapacity(rest);
                r.read = 0;
            }
            return n;
        }
    };
};

fn writeFrame(fd: i32, kind: u8, payload: []const u8) bool {
    var head: [5]u8 = undefined;
    head[0] = kind;
    std.mem.writeInt(u32, head[1..5], @intCast(payload.len), .little);
    for ([_][]const u8{ &head, payload }) |part| {
        var rest = part;
        while (rest.len > 0) {
            const rc = linux.write(fd, rest.ptr, rest.len);
            switch (posix.errno(rc)) {
                .SUCCESS => rest = rest[@intCast(rc)..],
                .INTR => {},
                else => return false,
            }
        }
    }
    return true;
}

/// The forked fallback: one request, forwarded event by event. It parses
/// a silent copy as it goes, because only the real parsers know a first
/// token from `message_start` or a ping, and the parent shouldn't grow a
/// second, worse opinion about that.
fn hedgeChild(io: std.Io, config: Config, body: []const u8, fd: i32) void {
    // The parent decides when this ends, and a Ctrl-C meant for the turn
    // reaches the whole process group. Nothing here may touch the
    // terminal either, a panic included.
    const ignore: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
    for ([_]posix.SIG{ .INT, .TERM, .HUP, .USR1, .PIPE }) |sig| posix.sigaction(sig, &ignore, null);
    const none = linux.open("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (posix.errno(none) == .SUCCESS) {
        for (0..3) |to| _ = linux.dup2(@intCast(none), @intCast(to));
    }
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var p = Provider.init(std.heap.page_allocator, arena, io, config) catch {
        _ = hedgeError(fd, null, false, "the fallback endpoint isn't a usable URL");
        return;
    };
    var req = p.open() catch |err| {
        _ = hedgeError(fd, null, false, std.fmt.allocPrint(arena, "the fallback request failed: {t}", .{err}) catch "the fallback request failed");
        return;
    };
    var response = Provider.exchange(&req, body, &p.sent) catch |err| {
        _ = hedgeError(fd, null, p.sent, std.fmt.allocPrint(arena, "the fallback request failed: {t}", .{err}) catch "the fallback request failed");
        return;
    };
    const status = response.head.status;
    p.status = @backingInt(status);
    var transfer_buf: [8192]u8 = undefined;
    const reader = response.reader(&transfer_buf);
    if (status != .ok) {
        const text = reader.allocRemaining(arena, .limited(max_error_body)) catch "";
        _ = p.refused(errorMessage(arena, text), null) catch {};
        _ = hedgeError(fd, p.status, true, p.message);
        return;
    }
    var head: [2]u8 = undefined;
    std.mem.writeInt(u16, &head, p.status.?, .little);
    if (!writeFrame(fd, 'H', &head)) return;
    var reply: Reply = .{ .silent = true };
    var sink_buf: [64]u8 = undefined;
    var sink: std.Io.Writer.Discarding = .init(&sink_buf);
    var out: Output = .{ .mode = .text, .out = &sink.writer, .err = &sink.writer, .allocator = arena };
    var event_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer event_arena.deinit();
    var blocks: std.ArrayList(?usize) = .empty;
    while (true) {
        const data = p.parser.next(reader) catch |err| {
            _ = hedgeError(fd, p.status, true, std.fmt.allocPrint(arena, "the fallback request failed: {t}", .{err}) catch "the fallback request failed");
            return;
        } orelse break;
        // The parser's slice dies at the next read, and the frame below
        // is built from it.
        const event = arena.dupe(u8, data) catch return;
        if (event.len > 0 and !std.mem.eql(u8, event, "[DONE]")) {
            _ = event_arena.reset(.retain_capacity);
            p.applyEvent(arena, event_arena.allocator(), &blocks, event, &reply, &out) catch |err| {
                _ = hedgeError(fd, p.status, true, if (err == error.Provider) p.message else "the fallback stream couldn't be read");
                return;
            };
        }
        var frame: std.ArrayList(u8) = .empty;
        frame.append(arena, @intFromBool(reply.content or reply.finished)) catch return;
        frame.appendSlice(arena, "data: ") catch return;
        frame.appendSlice(arena, event) catch return;
        frame.appendSlice(arena, "\n\n") catch return;
        if (!writeFrame(fd, 'D', frame.items)) return;
    }
    _ = writeFrame(fd, 'F', "");
}

fn hedgeError(fd: i32, status: ?u16, sent: bool, message: []const u8) bool {
    var head: [3]u8 = undefined;
    std.mem.writeInt(u16, head[0..2], status orelse 0, .little);
    head[2] = @intFromBool(sent);
    var frame: [3 + 1024]u8 = undefined;
    const text = message[0..@min(message.len, 1024)];
    @memcpy(frame[0..3], &head);
    @memcpy(frame[3..][0..text.len], text);
    return writeFrame(fd, 'E', frame[0 .. 3 + text.len]);
}

pub const Provider = struct {
    gpa: Allocator,
    client: http.Client,
    uri: std.Uri,
    headers: []const http.Header,
    /// The credentials beside the session header, rebuilt for each
    /// request and kept so a tool loop doesn't keep allocating it.
    sent_headers: std.ArrayList(http.Header) = .empty,
    /// Which header names the conversation, and the conversation the
    /// agent is having now. Configured providers start without one, so
    /// switching provider can't carry an old conversation across.
    session_header: ?[]const u8 = null,
    session: ?[36]u8 = null,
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
    /// How long a streaming reply may go silent before the request is
    /// abandoned; 0 waits forever. Only the response is covered: name
    /// lookup and TCP connect have no reader to interpose on.
    stall_ms: u32 = default_stall_ms,
    /// True when `SAIREN_STALL_MS` explicitly overrode `stall_ms`.
    stall_ms_set: bool = false,
    cache_key_refused: bool = false,
    /// The last request didn't fit the model's context, and nothing came back.
    too_long: bool = false,
    retryable: bool = false,
    retry_after_ms: ?u64 = null,

    pub const default_retries = 5;
    /// Past this much waiting on one request, the error is more useful.
    pub const max_wait_ms = 120_000;
    /// Five minutes of streaming silence. Generous on purpose: a gateway
    /// that buffers a whole reply and flushes it at the end looks silent
    /// for as long as the model takes, and the env override is for those.
    pub const default_stall_ms = 300_000;

    /// Silence watchdog for ACP / external clients: uses the shorter ACP
    /// default unless `SAIREN_STALL_MS` was set explicitly.
    pub fn acpStallMs(p: *const Provider) u32 {
        return if (p.stall_ms_set) p.stall_ms else @import("acp_retry.zig").default_stall_ms;
    }

    /// `arena` must outlive the provider.
    pub fn init(gpa: Allocator, arena: Allocator, io: std.Io, config: Config) !Provider {
        _ = arena;
        return .{
            .gpa = gpa,
            .client = .{ .allocator = gpa, .io = io },
            .uri = try std.Uri.parse(config.endpoint),
            .headers = config.headers,
            .session_header = config.session_header,
            .session = sessionValue(config.session),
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
        p.session_header = config.session_header;
        p.session = sessionValue(config.session);
        p.user_agent = config.user_agent;
        p.protocol = config.protocol;
        p.mode = config.mode;
        p.thinking = config.thinking;
        p.variant = variantOf(config);
    }

    /// Names the conversation later requests belong to. The agent owns
    /// its identity, because only it knows when one conversation ends
    /// and another begins inside a session that outlives both.
    pub fn setSession(p: *Provider, id: ?[32]u8) void {
        p.session = sessionValue(id);
    }

    fn sessionValue(id: ?[32]u8) ?[36]u8 {
        var value: [36]u8 = undefined;
        @memcpy(value[0..4], "ses_");
        value[4..].* = id orelse return null;
        return value;
    }

    /// What a request goes out with. A provider that requires a session
    /// gets one even from a path that never set it, since a request
    /// without the header is refused rather than merely uncached; that
    /// stand-in then stays put until the provider is configured again.
    fn requestHeaders(p: *Provider) ![]const http.Header {
        const name = p.session_header orelse return p.headers;
        if (p.session == null) {
            var bytes: [16]u8 = undefined;
            p.client.io.random(&bytes);
            p.session = sessionValue(std.fmt.bytesToHex(bytes, .lower));
        }
        p.sent_headers.clearRetainingCapacity();
        try p.sent_headers.appendSlice(p.gpa, p.headers);
        try p.sent_headers.append(p.gpa, .{ .name = name, .value = &p.session.? });
        return p.sent_headers.items;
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
        p.sent_headers.deinit(p.gpa);
        p.parser.deinit();
        p.client.deinit();
    }

    /// Sends `body` and fills `reply`, which keeps partial text on failure.
    /// With a hedge, an attempt that hasn't produced a first token in time
    /// races a fallback, and `reply` ends up holding whichever stream won
    /// and nothing of the other. Connection setup isn't covered: the
    /// socket reader is interposed only once a connection exists, so a
    /// connect that never completes still waits for the operating system.
    pub fn stream(p: *Provider, arena: Allocator, body: []const u8, reply: *Reply, out: *Output, sink: ?TimingSink, calls: ?CallHook, hedge: ?*Hedge) !void {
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
            var race: ?Race = if (hedge) |h| if (!reply.content) .{
                .provider = p,
                .hedge = h,
                .arena = arena,
                .started = std.Io.Clock.awake.now(p.client.io),
            } else null else null;
            defer if (race) |*r| r.deinit();
            if (race != null) reply.hold_effort = true;
            var use_hedge = false;
            p.streamInner(arena, body, reply, out, timing, calls, if (race) |*r| r else null) catch |err| {
                if (interrupt.requested()) {
                    if (race) |*r| {
                        r.lose();
                        r.noteTiming(timing, false);
                    }
                    p.recordTiming(sink, timing, reply, false);
                    return error.Interrupted;
                }
                if (race) |*r| {
                    if (!r.won and r.state == .running and !reply.content and err != error.OutOfMemory and err != error.WriteFailed)
                        r.wait(out, calls);
                    if (interrupt.requested()) {
                        r.noteTiming(timing, false);
                        p.recordTiming(sink, timing, reply, false);
                        return error.Interrupted;
                    }
                    if (r.won) use_hedge = true else r.noteTiming(timing, false);
                }
                if (!use_hedge) switch (err) {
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
                };
            };
            if (use_hedge) {
                const r = &race.?;
                // The primary is closed already; what it reported before
                // losing still counts, and then nothing of it remains.
                if (p.sent and (p.status == 200 or p.status == null))
                    hedge.?.lost(hedge.?.context, false, reply, body);
                const silent = reply.silent;
                reply.* = .{ .silent = silent };
                p.status = r.status;
                p.sent = true;
                p.retryable = false;
                p.cache_key_refused = false;
                p.too_long = false;
                hedge.?.fallback_won = true;
                r.noteTiming(timing, true);
                var buffer: [8192]u8 = undefined;
                var reader: Race.Reader = .init(r, out, calls, &buffer);
                p.readStream(arena, &reader.interface, reply, out, timing, calls, null) catch |err| {
                    r.stop();
                    if (interrupt.requested()) {
                        p.recordTiming(sink, timing, reply, false);
                        return error.Interrupted;
                    }
                    p.recordTiming(sink, timing, reply, false);
                    if (err == error.Provider or err == error.OutOfMemory) return err;
                    if (r.failure) |why| return p.fail("{s}", .{why});
                    return p.fail("the fallback request failed: {t}", .{err});
                };
                r.stop();
            } else if (race) |*r| {
                r.lose();
                r.noteTiming(timing, false);
            }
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
        const reason = if (p.status.? == 429) "Rate limited" else "Provider overloaded";
        try p.waitToRetryReason(reason, p.status.?, delay, attempt, out);
    }

    pub fn waitToRetryReason(p: *Provider, reason: []const u8, status_code: ?u16, delay: u64, attempt: u8, out: *Output) !void {
        const until = tui.session.milliseconds() + @as(i64, @intCast(delay));
        try out.beginRetryReason(reason, status_code, until, delay, attempt, p.retries);
        // std's poll resumes after EINTR, so short slices keep Ctrl-C prompt.
        while (!interrupt.requested()) {
            const left = until - tui.session.milliseconds();
            if (left <= 0) break;
            const slice: i32 = @intCast(@min(left, 50));
            if (out.composer != null) {
                var fds: [1]posix.pollfd = undefined;
                try out.poll(&fds, slice);
            } else {
                var none: [0]posix.pollfd = .{};
                _ = try posix.poll(&none, slice);
            }
        }
        out.endRetry();
        if (interrupt.requested()) return error.Interrupted;
    }

    fn streamInner(p: *Provider, arena: Allocator, body: []const u8, reply: *Reply, out: *Output, timing: ?*TimingState, calls: ?CallHook, race: ?*Race) !void {
        var req: http.Client.Request = undefined;
        var response: http.Client.Response = undefined;
        var input: InteractiveRead = .{ .io = p.client.io, .out = out, .calls = calls, .race = race, .stall_ms = p.stall_ms };
        while (true) {
            const reused = p.client.connection_pool.free.first != null;
            if (timing) |s| s.timing.connection_reused = reused;
            const plain_io = p.client.io;
            const waiting_io = if (out.composer != null) InteractiveIo.wrap(plain_io, out) else plain_io;
            req = open: {
                p.client.io = waiting_io;
                defer p.client.io = plain_io;
                break :open try p.open();
            };
            // A pooled connection still carries the plain one.
            req.connection.?.stream_writer.io = waiting_io;
            req.connection.?.stream_reader.io = waiting_io;
            const socket_reader = &req.connection.?.stream_reader;
            interrupt.setSocket(platform.fdOfHandle(socket_reader.stream.socket.handle));
            if (out.composer != null or calls != null or race != null) socket_reader.io = .{ .userdata = &input, .vtable = &InteractiveRead.vtable };
            response = exchange(&req, body, &p.sent) catch |err| {
                socket_reader.io = input.io;
                req.connection.?.stream_writer.io = input.io;
                interrupt.clearSocket();
                req.connection.?.closing = true;
                req.deinit();
                // The server may have dropped an idle pooled connection.
                // A winning fallback looks the same from here, and resending
                // the primary would undo the race it just won.
                if (reused and !interrupt.requested() and !(if (race) |r| r.won else false)) {
                    if (timing) |s| s.timing.stale_connection_retry = true;
                    continue;
                }
                return err;
            };
            break;
        }
        defer {
            // Deinit drains an unfinished body before pooling the
            // connection, which would wait out the very stall the
            // fallback just beat. Closing it is also the cancellation
            // the server sees.
            if (if (race) |r| r.won else false) req.connection.?.closing = true;
            req.deinit();
        }
        defer interrupt.clearSocket();
        // A pooled connection outlives this request's input adapter.
        defer req.connection.?.stream_reader.io = input.io;
        defer req.connection.?.stream_writer.io = input.io;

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

        p.readStream(arena, reader, reply, out, timing, calls, race) catch |err| {
            // The reader's deadline ended a silent stream, not the user.
            // The connection is closed rather than drained, because a
            // body that never ends would wait out the very stall it hit.
            if (input.stalled and !interrupt.requested()) {
                req.connection.?.closing = true;
                // Nothing was received, so a resend repeats nothing the
                // user or the history saw. Once content has streamed, the
                // reply stays half-finished instead, per the policy above.
                if (!reply.content) p.retryable = true;
                return p.fail("the provider stopped streaming: no data for {d} seconds", .{p.stall_ms / 1000});
            }
            return err;
        };
    }

    fn open(p: *Provider) !http.Client.Request {
        return p.client.request(.POST, p.uri, .{
            .redirect_behavior = .not_allowed,
            .headers = .{
                .authorization = .omit,
                .content_type = .{ .override = "application/json" },
                .accept_encoding = .{ .override = "identity" },
                .user_agent = .{ .override = p.user_agent },
            },
            .extra_headers = try p.requestHeaders(),
        });
    }

    /// One event stream into a reply, showing it as it lands. The reader
    /// is a socket for the primary and a pipe for a winning fallback,
    /// which is why winning changes nothing the user or the history sees.
    fn readStream(p: *Provider, arena: Allocator, reader: *std.Io.Reader, reply: *Reply, out: *Output, timing: ?*TimingState, calls: ?CallHook, race: ?*Race) !void {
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
            try p.applyEvent(arena, scratch, &blocks, data, reply, out);
            if (timing) |s| {
                if (reply.content and s.timing.first_content_ms == null)
                    s.timing.first_content_ms = s.elapsed();
                if (reply.finished and s.timing.finished_ms == null)
                    s.timing.finished_ms = s.elapsed();
            }
            // Content settles the race. Until then nothing this stream
            // said may reach the footer either, because it may lose.
            if (race) |r| if (reply.content or reply.finished) r.lose();
            if (reply.content and reply.hold_effort) {
                reply.hold_effort = false;
                if (!reply.silent) out.noteThinking(reply.settled_thinking, null);
            }
            const held = if (race) |r| r.state != .done and !reply.content else false;
            if (!held and (out.composer != null or calls != null)) {
                var preparing = false;
                while (call_bytes.items.len < reply.calls.items.len) try call_bytes.append(arena, std.math.maxInt(usize));
                for (reply.calls.items, 0..) |*call, i| {
                    const current = call.id.items.len + call.name.items.len + call.arguments.items.len;
                    if (current == call_bytes.items[i]) continue;
                    call_bytes.items[i] = current;
                    preparing = true;
                    if (calls) |hook| try hook.update(hook.context, i, call);
                }
                if (out.composer != null) try out.modelProgress(preparing, reply.liveTokens());
            }
        }
        if (calls) |hook| try hook.flush(hook.context, true);
        if (!reply.finished) return p.fail("the stream ended before the reply was complete", .{});
        reply.tokens.finish(p.protocol == .anthropic);
        if (out.composer != null) out.modelDone(reply.tokens.input, reply.tokens.output);
    }

    fn applyEvent(p: *Provider, arena: Allocator, scratch: Allocator, blocks: *std.ArrayList(?usize), data: []const u8, reply: *Reply, out: *Output) !void {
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
                try reply.applyAnthropic(arena, blocks, event, out);
            },
            .responses => {
                const event = std.json.parseFromSliceLeaky(ResponsesEvent, scratch, data, parse_options) catch |err|
                    return p.fail("unreadable stream event ({t}): {s}", .{ err, data[0..@min(data.len, 200)] });
                try reply.applyResponses(arena, blocks, event, out);
                if (reply.failure) |message| return p.failedInStream(scratch, data, reply, message);
            },
        }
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
pub fn retryDelay(attempt: u8, retry_after_ms: ?u64, random: u16) u64 {
    const backoff = @as(u64, backoff_base_ms) << @intCast(@min(attempt, max_backoff_doublings));
    const asked = retry_after_ms orelse 0;
    const wait = if (asked > 0) asked else backoff;
    const spread: u64 = @min(wait / 4, max_jitter_ms);
    return wait +| spread * random / std.math.maxInt(u16);
}

test "a session header names one conversation and never another provider's" {
    const t = std.testing;
    const base: Config = .{
        .id = "opencode-go",
        .protocol = .chat,
        .base_url = "http://127.0.0.1:9/v1",
        .endpoint = "http://127.0.0.1:9/v1/chat/completions",
        .models_url = "http://127.0.0.1:9/v1/models",
        .model = "m",
        .headers = &.{.{ .name = "Authorization", .value = "Bearer token" }},
        .session_header = "x-opencode-session",
    };
    var p = try Provider.init(t.allocator, t.allocator, t.io, base);
    defer p.deinit();
    // Nobody has named a conversation yet, and a request still can't
    // go out without one. The stand-in stays put rather than changing
    // under every request.
    const first = (try p.requestHeaders())[1].value;
    try t.expect(std.mem.startsWith(u8, first, "ses_") and first.len == 36);
    try t.expectEqualStrings("Bearer token", (try p.requestHeaders())[0].value);
    try t.expectEqualStrings(first, (try p.requestHeaders())[1].value);
    // The agent's own conversation replaces it wholesale.
    p.setSession(@splat('a'));
    try t.expectEqualStrings("ses_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", (try p.requestHeaders())[1].value);
    // A hedge arrives already knowing the conversation.
    var hedged = base;
    hedged.session = @splat('b');
    var other = try Provider.init(t.allocator, t.allocator, t.io, hedged);
    defer other.deinit();
    try t.expectEqualStrings("ses_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", (try other.requestHeaders())[1].value);
    // Switching providers drops the conversation with the credentials,
    // and a provider that never asked gets no header at all.
    var plain = base;
    plain.id = "groq";
    plain.session_header = null;
    try p.configure(plain);
    try t.expect(p.session == null);
    try t.expectEqual(@as(usize, 1), (try p.requestHeaders()).len);
    try p.configure(base);
    try t.expect(!std.mem.eql(u8, "ses_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", (try p.requestHeaders())[1].value));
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
    return (status == 400 or status == 422) and
        (std.mem.find(u8, text, "prompt_cache_key") != null or std.mem.find(u8, text, "cache_control") != null);
}

test "cache routing fallback only on explicit validation errors" {
    try std.testing.expect(cacheKeyRefused(400, "Unknown parameter: prompt_cache_key"));
    try std.testing.expect(cacheKeyRefused(422, "{\"param\":\"prompt_cache_key\"}"));
    try std.testing.expect(cacheKeyRefused(400, "Unknown parameter: cache_control"));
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

test "streamed output estimates tokens until the provider reports a count" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const estimate = try testReply(arena, &.{
        \\{"choices":[{"delta":{"content":"abcdefgh"}}]}
    });
    try testing.expectEqual(@as(usize, 8), estimate.generated);
    try testing.expectEqual(@as(?u64, 2), estimate.liveTokens());

    // Tool names and arguments are output too.
    const called = try testReply(arena, &.{
        \\{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"read","arguments":"{\"path\":\"a\"}"}}]}}]}
    });
    try testing.expectEqual(@as(usize, "read".len + "{\"path\":\"a\"}".len), called.generated);
    try testing.expect(called.liveTokens().? > 0);

    // A reported count wins over the estimate.
    const reported = try testReply(arena, &.{
        \\{"choices":[{"delta":{"content":"abcdefgh"}}]}
        ,
        \\{"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"completion_tokens":7}}
    });
    try testing.expectEqual(@as(?u64, 7), reported.liveTokens());

    // Anthropic's message_start output count is a placeholder; the
    // streamed text estimates it until message_delta reports the total.
    var sink_buf: [64]u8 = undefined;
    var sink: std.Io.Writer.Discarding = .init(&sink_buf);
    var out: Output = .{ .mode = .text, .out = &sink.writer, .err = &sink.writer, .allocator = arena };
    var anthropic: Reply = .{};
    var blocks: std.ArrayList(?usize) = .empty;
    for ([_][]const u8{
        \\{"type":"message_start","message":{"usage":{"input_tokens":10,"output_tokens":1}}}
        ,
        \\{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"abcdefgh"}}
        ,
        \\{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":30}}
    }, 0..) |event, i| {
        try anthropic.applyAnthropic(arena, &blocks, try std.json.parseFromSliceLeaky(AnthropicEvent, arena, event, parse_options), &out);
        if (i == 0) try testing.expectEqual(@as(?u64, null), anthropic.liveTokens());
        if (i == 1) try testing.expectEqual(@as(?u64, 2), anthropic.liveTokens());
        if (i == 2) try testing.expectEqual(@as(?u64, 30), anthropic.liveTokens());
    }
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
