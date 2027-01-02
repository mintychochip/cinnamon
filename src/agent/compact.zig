//! Compaction: replacing older history with the model's own summary.
//! This decides what to ask and where history may be cut; the agent makes
//! the request and rebuilds the conversation.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

/// Recent turns kept as they were, at most.
const max_tail = 48 * 1024;
const max_request = 8 * 1024;
const max_task = 64 * 1024;
const clipped = "\n[The middle of this request was cut to save context; the summary covers it.]\n";
/// Below this a summary costs more than it frees.
pub const min_history = 4 * 1024;
/// Room for the text around a summary when judging whether it helps.
pub const overhead = 1024;

/// Compacts once this share of the window is used. The rest has to hold
/// the summary request and its answer.
pub fn due(tokens: u64, window: u64) bool {
    return window > 0 and tokens >= window - window / 5;
}

/// A zero window means the provider has not reported a limit. An explicit
/// auto pass can still use local trimming or a normal summary in that case.
pub const Route = struct {
    shake_limit: ?u64,
    handoff: bool,
};

pub fn route(tokens: u64, window: u64) Route {
    return .{
        .shake_limit = if (window == 0) null else @intCast(@as(u128, window) * 7 / 10),
        .handoff = window != 0 and tokens >= window - window / 10,
    };
}

test "auto routing reserves handoff for critical pressure" {
    try std.testing.expectEqual(@as(?u64, null), route(100, 0).shake_limit);
    try std.testing.expect(!route(100, 0).handoff);
    try std.testing.expectEqual(@as(?u64, 70), route(89, 101).shake_limit);
    try std.testing.expect(!route(90, 101).handoff);
    try std.testing.expect(route(91, 101).handoff);
    try std.testing.expect(route(90, 100).handoff);
}

pub const instructions =
    \\The conversation is about to be compacted: your reply replaces the older part of it, and you continue from that alone. Don't call any tools and don't continue the work now. Reply only with a summary that has everything needed to carry on:
    \\- what the user asked for, with their constraints, preferences and corrections
    \\- decisions made and why, including approaches that failed
    \\- the state of the work: files read or changed, with paths and the names that matter, and what each change did
    \\- commands, checks and their results, with exact errors that are still open
    \\- what remains, and the next step
    \\Be specific and brief. Quote exact names, paths, numbers and messages rather than describing them. Never present unfinished or unchecked work as done.
;

pub fn prompt(arena: Allocator, focus: []const u8) ![]const u8 {
    if (focus.len == 0) return instructions;
    return std.mem.concat(arena, u8, &.{ instructions, "\nThe user asked for this to be kept in particular: ", focus });
}

pub fn handoffPrompt(arena: Allocator, next: []const u8) ![]const u8 {
    return std.mem.concat(arena, u8, &.{
        instructions,
        "\nThis is a handoff to a fresh session. No prior turns or tool outputs will follow. Include the exact working state, unfinished checks and a safe first step. Separate observed facts from assumptions. Do not do the next task now.",
        if (next.len > 0) "\nPrepare the handoff for this next task: " else "",
        next,
    });
}

pub const acknowledgement = "Understood. I'll continue from that summary.";

const opening_lead = "[The earlier conversation was compacted to save context.";
const request_lead = "\n\n[The latest request before this point, word for word]\n\n";
const working_note = "\n\n[You were in the middle of this work. Continue it from the next step.]";

/// Starts every user message that sairen adds on its own, such as `!command`
/// output or another agent's message. Providers have no role for those, and
/// without a mark they'd read as the user's latest request.
pub const context_mark = "[Context added by cinnamon]\n\n";

/// Also as conversations saved before 1.0.1 spell it.
pub fn added(text: []const u8) bool {
    return std.mem.startsWith(u8, text, context_mark) or std.mem.startsWith(u8, text, "[Context added by sairen]\n\n");
}

/// Starts the acceptance criteria sairen puts after a prompt while it follows
/// an objective. They go along with every prompt, so a carried request
/// leaves them out rather than keep an old state of the checks.
pub const criteria_lead = "\n\n[cinnamon: Original acceptance criteria, for context only.";

pub fn opening(arena: Allocator, summary: []const u8, request: []const u8, working: bool) ![]const u8 {
    return std.mem.concat(arena, u8, &.{
        opening_lead ++ " This is your summary of it. Files may have changed since, so read what you need again.]\n\n",
        // The next compaction finds the request by its heading, which a
        // model that has read one may well repeat.
        try std.mem.replaceOwned(u8, arena, std.mem.trim(u8, summary, " \t\r\n"), request_lead, "\n\n[Earlier request]\n\n"),
        if (request.len > 0) request_lead else "",
        request,
        if (working) working_note else "",
    });
}

pub const Cut = struct {
    /// Whole items to keep, without a leading comma. It starts with a user
    /// prompt, so no tool result loses its call.
    tail: []const u8,
    /// The last request that isn't in `tail`, even if an earlier compaction
    /// already carried it here.
    request: []const u8,
    /// That request when it's too long to carry whole.
    oversized: []const u8 = "",
};

/// The start and end of a request that's too long to carry whole. A run
/// without a session has nobody to repeat its task, so it keeps this much.
pub fn clip(arena: Allocator, request: []const u8, history_len: usize) ![]const u8 {
    const room = @max(max_request, @min(max_task, history_len / 4));
    if (request.len <= room) return request;
    var head = room / 4 * 3;
    var tail = request.len - room / 4;
    while (request[head] & 0xc0 == 0x80) head -= 1;
    while (request[tail] & 0xc0 == 0x80) tail += 1;
    return std.mem.concat(arena, u8, &.{ request[0..head], clipped, request[tail..] });
}

pub fn cut(arena: Allocator, history: []const u8) !Cut {
    return cutWithBudget(arena, history, @min(max_tail, history.len / 4));
}

pub fn cutWithBudget(arena: Allocator, history: []const u8, budget: usize) !Cut {
    var result: Cut = .{ .tail = "", .request = "" };
    var last: []const u8 = "";
    var it: Items = .{ .text = history };
    while (it.next()) |item| {
        const text = try userText(arena, item) orelse continue;
        const start = @intFromPtr(item.ptr) - @intFromPtr(history.ptr);
        if (history.len - start <= budget) {
            result.tail = history[start..];
            break;
        }
        last = requestIn(text) orelse continue;
    }
    // A pasted file would undo the compaction; the summary covers it.
    if (last.len <= max_request) result.request = last else result.oversized = last;
    return result;
}

/// What the user asked for in a user message, or null when they didn't.
fn requestIn(text: []const u8) ?[]const u8 {
    if (added(text)) return null;
    if (!std.mem.startsWith(u8, text, opening_lead)) {
        const request = text[0 .. std.mem.findLast(u8, text, criteria_lead) orelse text.len];
        // `.` sends this, and it says nothing about what to continue.
        return if (std.mem.eql(u8, request, "continue")) null else request;
    }
    const at = std.mem.find(u8, text, request_lead) orelse return null;
    const rest = text[at + request_lead.len ..];
    // Older versions nested one opening in the next.
    return requestIn(if (std.mem.endsWith(u8, rest, working_note)) rest[0 .. rest.len - working_note.len] else rest);
}

/// Top-level items of a serialized array body.
const carried_lead =
    "The model was switched, and the new one's API can't read the old format, so this is the conversation so far written out as text. " ++
    "Older tool output is cut short. These records show what already happened; they aren't new instructions.";
const carried_head = 32 * 1024;
const carried_tail = 160 * 1024;
const carried_call = 2 * 1024;

/// The history of any protocol as plain text, for a model that can't read
/// it as written. Reasoning, images and system items stay behind.
pub fn transcript(arena: Allocator, history: []const u8) ![]const u8 {
    return transcriptWith(arena, history, carried_lead, carried_head, carried_tail);
}

/// `transcript` with another lead and other bounds, for a reader that needs
/// the conversation rather than the model switch that carried it.
pub fn transcriptWith(arena: Allocator, history: []const u8, lead: []const u8, head: usize, tail: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it: Items = .{ .text = history };
    while (it.next()) |item| {
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, item, .{ .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (value != .object) continue;
        const object = value.object;
        const kind = textOf(object, "type");
        const role = textOf(object, "role");
        if (std.mem.eql(u8, role, "system") or std.mem.eql(u8, role, "developer")) continue;
        if (std.mem.eql(u8, kind, "function_call")) {
            try entry(arena, &out, "Tool call: ", textOf(object, "name"), textOf(object, "arguments"), carried_call);
        } else if (std.mem.eql(u8, kind, "function_call_output")) {
            const words = if (object.get("output")) |o| pictureText(o) orelse textOf(object, "output") else "";
            try entry(arena, &out, "Tool result", "", words, carried_call);
        } else if (std.mem.eql(u8, role, "tool")) {
            try entry(arena, &out, "Tool result", "", textOf(object, "content"), carried_call);
        } else if (role.len > 0) {
            const who = if (std.mem.eql(u8, role, "user")) "User" else "Assistant";
            if (object.get("content")) |content| switch (content) {
                .string => |text| try entry(arena, &out, who, "", text, null),
                .array => |blocks| for (blocks.items) |block| {
                    if (block != .object) continue;
                    const tag = textOf(block.object, "type");
                    if (std.mem.eql(u8, tag, "tool_use")) {
                        const input = block.object.get("input") orelse continue;
                        try entry(arena, &out, "Tool call: ", textOf(block.object, "name"), try std.json.Stringify.valueAlloc(arena, input, .{}), carried_call);
                    } else if (std.mem.eql(u8, tag, "tool_result")) {
                        const result = block.object.get("content") orelse continue;
                        const text = if (result == .string) result.string else pictureText(result) orelse try std.json.Stringify.valueAlloc(arena, result, .{});
                        try entry(arena, &out, "Tool result", "", text, carried_call);
                    } else if (std.mem.eql(u8, tag, "image") or std.mem.eql(u8, tag, "input_image") or std.mem.eql(u8, tag, "image_url")) {
                        try entry(arena, &out, who, "", "[an image, not carried over]", null);
                    } else try entry(arena, &out, who, "", textOf(block.object, "text"), null);
                },
                else => {},
            };
            if (object.get("tool_calls")) |calls| if (calls == .array) for (calls.array.items) |call| {
                if (call != .object) continue;
                const function = call.object.get("function") orelse continue;
                if (function != .object) continue;
                try entry(arena, &out, "Tool call: ", textOf(function.object, "name"), textOf(function.object, "arguments"), carried_call);
            };
        }
    }
    var body: []const u8 = out.items;
    if (body.len > head + tail) {
        var start: usize = head;
        var end = body.len - tail;
        while (body[start] & 0xc0 == 0x80) start -= 1;
        while (body[end] & 0xc0 == 0x80) end += 1;
        body = try std.mem.concat(arena, u8, &.{ body[0..start], "\n\n[The middle of the conversation was left out.]\n\n", body[end..] });
    }
    return std.mem.concat(arena, u8, &.{ lead, body });
}

fn textOf(object: std.json.ObjectMap, name: []const u8) []const u8 {
    const value = object.get(name) orelse return "";
    return if (value == .string) value.string else "";
}

fn entry(arena: Allocator, out: *std.ArrayList(u8), who: []const u8, name: []const u8, text: []const u8, limit: ?usize) !void {
    if (text.len == 0) return;
    try out.appendSlice(arena, "\n\n");
    try out.appendSlice(arena, who);
    try out.appendSlice(arena, name);
    try out.appendSlice(arena, ":\n");
    const max = limit orelse return out.appendSlice(arena, text);
    if (text.len <= max) return out.appendSlice(arena, text);
    var head = max / 3;
    var tail = text.len - (max - max / 3);
    while (text[head] & 0xc0 == 0x80) head -= 1;
    while (text[tail] & 0xc0 == 0x80) tail += 1;
    try out.appendSlice(arena, text[0..head]);
    try out.appendSlice(arena, omission);
    try out.appendSlice(arena, text[tail..]);
}

test "a transcript carries every protocol's text and calls, and no reasoning" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const big = @as([5000]u8, @splat('x'));
    const history = ",{\"role\":\"user\",\"content\":\"fix it\"}" ++
        ",{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"secret plan\",\"signature\":\"s\"},{\"type\":\"text\",\"text\":\"looking\"},{\"type\":\"tool_use\",\"id\":\"1\",\"name\":\"execute\",\"input\":{\"script\":\"ls\"}}]}" ++
        ",{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"1\",\"content\":\"" ++ big ++ "\"}]}" ++
        ",{\"role\":\"assistant\",\"content\":null,\"tool_calls\":[{\"id\":\"2\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]}" ++
        ",{\"role\":\"tool\",\"tool_call_id\":\"2\",\"content\":\"chat result\"}" ++
        ",{\"type\":\"reasoning\",\"encrypted_content\":\"opaque\"}" ++
        ",{\"type\":\"function_call\",\"name\":\"edit\",\"arguments\":\"{}\"}" ++
        ",{\"type\":\"function_call_output\",\"output\":\"responses result\"}";
    const text = try transcript(arena, history);
    for ([_][]const u8{ "User:\nfix it", "Assistant:\nlooking", "Tool call: execute", "{\"script\":\"ls\"}", "Tool call: read", "chat result", "Tool call: edit", "responses result", "trimmed" }) |wanted|
        try testing.expect(std.mem.find(u8, text, wanted) != null);
    try testing.expect(std.mem.find(u8, text, "secret plan") == null);
    try testing.expect(std.mem.find(u8, text, "opaque") == null);
    try testing.expect(text.len < 4000);
}

const Items = struct {
    text: []const u8,
    at: usize = 0,

    fn next(it: *Items) ?[]const u8 {
        while (it.at < it.text.len and it.text[it.at] != '{') it.at += 1;
        const start = it.at;
        var depth: usize = 0;
        var quoted = false;
        while (it.at < it.text.len) {
            const c = it.text[it.at];
            it.at += 1;
            if (quoted) switch (c) {
                '\\' => it.at += 1,
                '"' => quoted = false,
                else => {},
            } else switch (c) {
                '"' => quoted = true,
                '{', '[' => depth += 1,
                '}', ']' => {
                    depth -= 1;
                    if (depth == 0) return it.text[start..it.at];
                },
                else => {},
            }
        }
        return null;
    }
};

/// The text of a message someone sent, or null for anything else.
/// Anthropic's tool results are user messages too, and don't count.
fn userText(arena: Allocator, item: []const u8) !?[]const u8 {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, item, .{ .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (value != .object) return null;
    const role = value.object.get("role") orelse return null;
    if (role != .string or !std.mem.eql(u8, role.string, "user")) return null;
    const content = value.object.get("content") orelse return null;
    if (content == .string) return content.string;
    if (content != .array) return null;
    var text: []const u8 = "";
    for (content.array.items) |block| {
        if (block != .object) return null;
        const kind = block.object.get("type") orelse return null;
        if (kind == .string and std.mem.eql(u8, kind.string, "tool_result")) return null;
        if (block.object.get("text")) |t| if (t == .string) {
            text = t.string;
        };
    }
    return if (std.mem.startsWith(u8, text, image_note)) null else text;
}

/// Opens the message that carries `read`'s pictures where a tool result can't.
/// It is nobody's request, and it goes with the results it follows.
pub const image_note = "[cinnamon: the pictures returned by read]";
const image_item = "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"" ++ image_note;
const dropped_image = " [picture dropped to save room; read it again if needed]";

/// The words of a result that came with a picture, or null for other arrays.
fn pictureText(value: std.json.Value) ?[]const u8 {
    if (value != .array) return null;
    var text: ?[]const u8 = null;
    var pictured = false;
    for (value.array.items) |block| {
        if (block != .object) continue;
        const kind = textOf(block.object, "type");
        if (std.mem.eql(u8, kind, "image") or std.mem.eql(u8, kind, "input_image") or std.mem.eql(u8, kind, "image_url")) pictured = true;
        if (text == null and (std.mem.eql(u8, kind, "text") or std.mem.eql(u8, kind, "input_text"))) text = textOf(block.object, "text");
    }
    return if (pictured) text orelse "" else null;
}

fn dropPicture(arena: Allocator, value: *std.json.Value) !bool {
    const text = pictureText(value.*) orelse return false;
    value.* = .{ .string = try std.mem.concat(arena, u8, &.{ text, dropped_image }) };
    return true;
}

/// Consecutive results belong to one parallel batch. Match only the
/// envelopes written by Agent.toolResults, never text inside a message.
fn resultItem(item: []const u8) bool {
    return std.mem.startsWith(u8, item, "{\"role\":\"tool\",") or
        std.mem.startsWith(u8, item, "{\"type\":\"function_call_output\",") or
        std.mem.startsWith(u8, item, image_item) or
        std.mem.startsWith(u8, item, "{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",");
}

const omission = "\n[Older tool output trimmed; recheck the source if needed.]\n";
const large_result = 4096;

fn excerpt(arena: Allocator, value: *std.json.Value) !bool {
    if (value.* != .string or value.string.len < large_result) return false;
    const text = value.string;
    var head: usize = 512;
    var tail = text.len - 1024;
    while (text[head] & 0xc0 == 0x80) head -= 1;
    while (text[tail] & 0xc0 == 0x80) tail += 1;
    value.string = try std.mem.concat(arena, u8, &.{ text[0..head], omission, text[tail..] });
    return true;
}

/// Keep the newest two batches verbatim. Copy untouched items (including
/// signed reasoning and the protocol-specific leading comma) byte for byte.
pub fn shake(arena: Allocator, history: []const u8) !?[]const u8 {
    return trim(arena, history, true);
}

/// `shake` for a conversation that no longer fits, which is usually the
/// newest output's doing.
pub fn shakeAll(arena: Allocator, history: []const u8) !?[]const u8 {
    return trim(arena, history, false);
}

fn trim(arena: Allocator, history: []const u8, keep_recent: bool) !?[]const u8 {
    var it: Items = .{ .text = history };
    var previous: usize = 0;
    var latest: usize = 0;
    var in_batch = false;
    while (it.next()) |item| {
        const result = resultItem(item);
        if (result and !in_batch) {
            previous = latest;
            latest = it.at - item.len;
        }
        in_batch = result;
    }
    if (!keep_recent) previous = history.len;
    if (previous < large_result) return null;
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    it = .{ .text = history[0..previous] };
    while (it.next()) |item| {
        if (item.len < large_result or !resultItem(item)) continue;
        var msg = try std.json.parseFromSliceLeaky(std.json.Value, arena, item, .{});
        const field = msg.object.getPtr("content") orelse msg.object.getPtr("output") orelse continue;
        var changed = false;
        if (std.mem.startsWith(u8, item, image_item) or std.mem.eql(u8, textOf(msg.object, "type"), "function_call_output")) {
            changed = try dropPicture(arena, field) or try excerpt(arena, field);
        } else if (field.* == .array) {
            for (field.array.items) |*block| {
                if (block.* != .object) continue;
                const kind = block.object.get("type") orelse continue;
                if (kind != .string or !std.mem.eql(u8, kind.string, "tool_result")) continue;
                const content = block.object.getPtr("content") orelse continue;
                if (try dropPicture(arena, content) or try excerpt(arena, content)) changed = true;
            }
        } else changed = try excerpt(arena, field);
        if (!changed) continue;
        try out.appendSlice(arena, history[copied .. it.at - item.len]);
        try out.appendSlice(arena, try std.json.Stringify.valueAlloc(arena, msg, .{}));
        copied = it.at;
    }
    if (copied == 0) return null;
    try out.appendSlice(arena, history[copied..]);
    return if (out.items.len < history.len) out.items else null;
}

test "shake preserves recent batches, IDs, error flags and UTF-8 across protocols" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const chars: [2000][3]u8 = comptime @splat("界".*);
    const big = "start" ++ @as([6000]u8, @bitCast(chars)) ++ "end";
    const ask = "{\"role\":\"user\",\"content\":\"" ++ big ++ "\"},";
    const call = "{\"role\":\"assistant\",\"content\":\"calling\"},";
    for ([_][]const u8{
        ",{\"role\":\"tool\",\"tool_call_id\":\"id1\",\"content\":\"" ++ big ++ "\"}",
        ",{\"type\":\"function_call_output\",\"call_id\":\"id1\",\"output\":\"" ++ big ++ "\"}",
        ",{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"id1\",\"is_error\":true,\"content\":\"" ++ big ++ "\"}]}",
    }) |result| {
        const recent = try std.mem.concat(arena, u8, &.{ ",", call, result[1..], result, ",", call, result[1..] });
        const original = try std.mem.concat(arena, u8, &.{ ",", ask, call, result[1..], recent });
        const trimmed = (try shake(arena, original)).?;
        try testing.expect(std.mem.startsWith(u8, trimmed, original[0..std.mem.findLast(u8, original[0 .. original.len - recent.len], big).?]));
        try testing.expect(std.mem.endsWith(u8, trimmed, recent));
        try testing.expectEqual(1, std.mem.count(u8, trimmed, "Older tool output trimmed"));
        try testing.expectEqual(null, try shake(arena, trimmed));
        try testing.expectEqual(4, std.mem.count(u8, (try shakeAll(arena, original)).?, "Older tool output trimmed"));
        const array = try std.mem.concat(arena, u8, &.{ "[", trimmed[1..], "]" });
        _ = try std.json.parseFromSliceLeaky(std.json.Value, arena, array, .{});
    }
}

test "history is cut at prompts, never between a call and its result" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const big: [4000]u8 = comptime @splat('x');
    const Case = struct { lead: []const u8, old: []const u8, tools: []const u8, recent: []const u8 };
    for ([_]Case{
        .{
            .lead = ",",
            .old = "{\"role\":\"user\",\"content\":\"old } \\\" ask\"}",
            .tools = ",{\"role\":\"assistant\",\"content\":null,\"tool_calls\":[{\"id\":\"a\"}]},{\"role\":\"tool\",\"tool_call_id\":\"a\",\"content\":\"" ++ big ++ "\"}",
            .recent = "{\"role\":\"user\",\"content\":\"new ask\"},{\"role\":\"assistant\",\"content\":\"ok\"}",
        },
        .{
            .lead = "",
            .old = "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"old } \\\" ask\"}]}",
            .tools = ",{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"a\"}]},{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"a\",\"content\":\"" ++ big ++ "\"}]}",
            .recent = "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"new ask\"}]},{\"role\":\"assistant\",\"content\":\"ok\"}",
        },
        .{
            .lead = "",
            .old = "{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"old } \\\" ask\"}]}",
            .tools = ",{\"type\":\"function_call\",\"call_id\":\"a\"},{\"type\":\"function_call_output\",\"call_id\":\"a\",\"output\":\"" ++ big ++ "\"}",
            .recent = "{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"new ask\"}]}",
        },
    }) |case| {
        const working = try std.mem.concat(arena, u8, &.{ case.lead, case.old, case.tools });
        // A small result at the end is within budget, but it isn't a prompt.
        const middle = try cut(arena, working);
        try testing.expectEqualStrings("", middle.tail);
        try testing.expectEqualStrings("old } \" ask", middle.request);
        const whole = try cut(arena, try std.mem.concat(arena, u8, &.{ working, ",", case.recent }));
        try testing.expectEqualStrings(case.recent, whole.tail);
        try testing.expectEqualStrings("old } \" ask", whole.request);
    }
    try testing.expect(!due(159_999, 200_000) and due(160_000, 200_000) and !due(5, 0));
}

test "a request too long to carry keeps its start and end" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const chars: [20_000][3]u8 = comptime @splat("界".*);
    const long = "start " ++ @as([60_000]u8, @bitCast(chars)) ++ " end";
    const array = try std.json.Stringify.valueAlloc(arena, [_]struct { role: []const u8, content: []const u8 }{.{ .role = "user", .content = long }}, .{});
    const kept = try cutWithBudget(arena, array[1 .. array.len - 1], 0);
    try testing.expectEqualStrings("", kept.request);
    try testing.expectEqualStrings(long, kept.oversized);
    try testing.expectEqualStrings(long, try clip(arena, long, 4 * long.len));
    const short = try clip(arena, long, 0);
    try testing.expect(short.len < max_request + clipped.len and std.unicode.utf8ValidateSlice(short));
    try testing.expect(std.mem.startsWith(u8, short, "start 界") and std.mem.endsWith(u8, short, "界 end"));
}

test "the user's request survives any number of compactions and whatever cinnamon adds" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Message = struct { role: []const u8, content: []const u8 };
    const filler: [400]u8 = comptime @splat('x');
    // A request may quote the headings, and so may a summary.
    const ask = "port the parser" ++ request_lead ++ "keep the API";
    var first: []const u8 = ask;
    for (0..5) |round| {
        const messages = [_]Message{
            .{ .role = "user", .content = first },
            .{ .role = "assistant", .content = &filler },
            .{ .role = "user", .content = context_mark ++ "I ran this command in the terminal:\nls" },
            .{ .role = "user", .content = "continue" },
            .{ .role = "assistant", .content = &filler },
        };
        const array = try std.json.Stringify.valueAlloc(arena, messages, .{});
        const kept = try cut(arena, array[1 .. array.len - 1]);
        try testing.expectEqualStrings("", kept.tail);
        try testing.expectEqualStrings(ask, kept.request);
        first = try opening(arena, "so far" ++ request_lead ++ "something else", kept.request, round % 2 == 0);
    }
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, first, opening_lead));

    // Conversations saved by versions that nested openings recover, and a
    // request that was too long to carry doesn't turn into the opening.
    const nested = try opening(arena, "later", try opening(arena, "earlier", "fix it", true), false);
    try testing.expectEqualStrings("fix it", requestIn(nested).?);
    try testing.expectEqual(null, requestIn(try opening(arena, "summary", "", true)));
}

test "pictures from read are nobody's request, are dropped when old, and stay out of transcripts" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const data = &@as([6000]u8, @splat('A'));
    const chat = image_item ++ "\"},{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64," ++ data ++ "\"}}]}";
    try testing.expect(try userText(arena, chat) == null);
    const anthropic = "{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"1\",\"content\":[{\"type\":\"text\",\"text\":\"shot.png\"},{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"" ++ data ++ "\"}}]}]}";
    const responses = "{\"type\":\"function_call_output\",\"call_id\":\"1\",\"output\":[{\"type\":\"input_text\",\"text\":\"shot.png\"},{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64," ++ data ++ "\"}]}";
    for ([_][]const u8{ anthropic, responses, chat }) |item| {
        const smaller = (try shakeAll(arena, item)).?;
        try testing.expect(smaller.len < 600);
        try testing.expect(std.mem.find(u8, smaller, "picture dropped") != null);
    }
    for ([_][]const u8{ anthropic, responses }) |item| {
        const text = try transcript(arena, item);
        try testing.expect(std.mem.find(u8, text, "shot.png") != null);
        try testing.expect(std.mem.find(u8, text, "AAAA") == null);
    }
}
