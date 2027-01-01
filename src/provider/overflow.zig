//! Tells a request that didn't fit the model's context from any other refusal.
//! There's no shared error code, so this goes by what providers write.

const std = @import("std");

const phrases = [_][]const u8{
    "context_length", // OpenAI's code, and most that copied it
    "context length", // OpenAI, vLLM, OpenRouter, Mistral
    "context window", // OpenAI Responses, MiniMax
    "context size", // llama.cpp
    "prompt is too long", // Anthropic
    "input is too long", // Bedrock
    "maximum prompt length", // xAI
    "prompt exceeds max", // Z.AI
    "input token count", // Gemini
    "prompt token count", // Copilot
    "model token limit", // Kimi
    "too many tokens:", // Cohere; Bedrock throttles with "Too many tokens, please wait"
    "exceed context limit", // Anthropic, input plus max_tokens
    "range of input length", // DashScope
    "reduce the length of the messages", // Groq, Cerebras
};

/// Limits on use, not on length. Some count tokens too, and Groq sends a
/// 413 for one, but a smaller conversation isn't what they ask for.
const throttles = [_][]const u8{
    "rate_limit",        "rate limit", "ratelimit", "throttl", "too many requests",
    "too_many_requests", "per minute", "per day",   "(tpm)",   "please wait",
    "overloaded",        "quota",
};

/// `status` is 200 for an error that arrived in the stream.
pub fn refused(arena: std.mem.Allocator, status: u16, body: []const u8) bool {
    switch (status) {
        200, 400, 413, 422 => {},
        else => return false,
    }
    var found: Found = .{};
    found.read(arena, body, true);
    return !found.throttled and (found.long or status == 413);
}

/// Reads only what the provider says about the error. The rest of a body
/// can echo the request, and a task may well mention a context window.
const Found = struct {
    long: bool = false,
    throttled: bool = false,

    fn read(f: *Found, arena: std.mem.Allocator, body: []const u8, outer: bool) void {
        var root = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch return f.note(.{ .string = body });
        // Gemini wraps its error in a list.
        if (root == .array and root.array.items.len > 0) root = root.array.items[0];
        f.fields(root);
        if (root != .object) return;
        if (root.object.get("response")) |response| if (response == .object)
            f.fields(response.object.get("error") orelse .null);
        const err = root.object.get("error") orelse return;
        f.fields(err);
        // OpenRouter quotes the upstream provider's own error body.
        if (outer and err == .object) if (err.object.get("metadata")) |metadata| if (metadata == .object)
            if (metadata.object.get("raw")) |raw| if (raw == .string) f.read(arena, raw.string, false);
    }

    fn fields(f: *Found, value: std.json.Value) void {
        if (value != .object) return f.note(value);
        for ([_][]const u8{ "message", "code", "type", "detail" }) |name|
            f.note(value.object.get(name) orelse continue);
    }

    fn note(f: *Found, value: std.json.Value) void {
        switch (value) {
            .integer => |n| if (n == 429) {
                f.throttled = true;
            },
            .string => |text| {
                if (contains(text, &phrases)) f.long = true;
                if (contains(text, &throttles) or std.mem.eql(u8, text, "429")) f.throttled = true;
            },
            else => {},
        }
    }
};

fn contains(text: []const u8, list: []const []const u8) bool {
    for (list) |phrase| if (std.ascii.findIgnoreCase(text, phrase) != null) return true;
    return false;
}

test "only a refusal for length counts as one" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"Too long\"}}",
        "This model's maximum context length is 8192 tokens. However, your messages resulted in 9000 tokens.",
        "prompt is too long: 210000 tokens > 200000 maximum",
        "Your input exceeds the context window of this model.",
        "the request exceeds the available context size, try increasing it",
        "input length and `max_tokens` exceed context limit: 190000 + 21333 > 200000, decrease input length or `max_tokens` and try again",
        "{\"message\":\"too many tokens: total number of tokens in the prompt cannot exceed 4081\"}",
        "[{\"error\":{\"code\":400,\"message\":\"The input token count (9) exceeds the maximum\"}}]",
        "{\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"context_length_exceeded\"}}}",
        "{\"error\":{\"code\":400,\"message\":\"Provider returned error\",\"metadata\":{\"raw\":\"{\\\"error\\\":{\\\"message\\\":\\\"prompt is too long\\\"}}\"}}}",
    }) |text| {
        try std.testing.expect(refused(arena, 400, text) and refused(arena, 200, text));
        try std.testing.expect(!refused(arena, 429, text) and !refused(arena, 500, text));
    }
    try std.testing.expect(refused(arena, 413, ""));
    for ([_][]const u8{
        "",
        "Unknown parameter: stream_options",
        "invalid model",
        "messages must alternate roles",
        "{\"detail\":[{\"loc\":[\"stream_options\"],\"msg\":\"Extra inputs are not permitted\",\"input\":\"context window\"}]}",
        "{\"error\":{\"message\":\"Unknown parameter\"},\"request\":{\"content\":\"prompt is too long\"}}",
    }) |text| try std.testing.expect(!refused(arena, 400, text));
    for ([_][]const u8{
        "Too many tokens, please wait before trying again.",
        "{\"error\":{\"code\":429,\"message\":\"context window tokens used up\"}}",
        "{\"error\":{\"type\":\"rate_limit_error\",\"message\":\"prompt is too long for now\"}}",
        "{\"error\":{\"code\":\"rate_limit_exceeded\",\"message\":\"Request too large on tokens per minute (TPM): Limit 6000, Requested 9000\"}}",
    }) |text| for ([_]u16{ 200, 400, 413, 422, 429 }) |status|
        try std.testing.expect(!refused(arena, status, text));
}
