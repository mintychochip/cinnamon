//! A readable model name for the composer footer, where the provider's
//! logo already says who serves it. This only restyles IDs with a plain
//! shape — words, a version, a size — and hands back anything else
//! exactly as the provider spelled it, because a wrong guess at a model
//! name is worse than a raw one. The exact ID stays in `/model`, the
//! settings panel and usage rows either way.
//!
//! The parser runs when the connection changes, never in a frame.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// `model` in title case when it parses, otherwise `model` itself.
pub fn display(arena: Allocator, model: []const u8) ![]const u8 {
    return (try parse(arena, model)) orelse model;
}

const Kind = enum { word, integer, number, size, active, code };
const Token = struct {
    kind: Kind,
    raw: []const u8,
    text: []const u8,
    /// A one-letter code ending in an integer, like the `v3` in
    /// `deepseek-v3-1`, whose next integer is its decimal part.
    short_code: bool = false,
};

fn parse(arena: Allocator, model: []const u8) !?[]const u8 {
    if (model.len == 0 or model.len > 160 or std.mem.find(u8, model, "://") != null) return null;
    // A namespace names the uploader or the route, not the model, and the
    // logo covers it: `accounts/fireworks/models/glm-5p3-flash` is a GLM.
    var core = model;
    var namespaced = false;
    if (std.mem.findScalarLast(u8, model, '/')) |slash| {
        namespaced = true;
        core = model[slash + 1 ..];
        var parts = std.mem.splitScalar(u8, model[0..slash], '/');
        while (parts.next()) |part| {
            if (part.len == 0) return null;
            for (part) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-' and c != '_') return null;
        }
    }
    // One colon, and only Ollama's size after it (`gpt-oss:120b`). A colon
    // carrying a routing variant (`:fastest`, `:free`) stays raw, since the
    // variant changes what a request costs and where it lands.
    var raw_tokens: [8][]const u8 = undefined;
    var count: usize = 0;
    var head = core;
    var tail: ?[]const u8 = null;
    if (std.mem.findScalar(u8, core, ':')) |colon| {
        head = core[0..colon];
        tail = core[colon + 1 ..];
        const size = (try classify(arena, tail.?)) orelse return null;
        if (size.kind != .size) return null;
    }
    var parts = std.mem.splitScalar(u8, head, '-');
    while (parts.next()) |part| {
        if (count == raw_tokens.len) return null;
        raw_tokens[count] = part;
        count += 1;
    }
    if (tail) |size| {
        if (count == raw_tokens.len) return null;
        raw_tokens[count] = size;
        count += 1;
    }
    // Too little left after a namespace to stand on its own (`claude/opus`).
    if (namespaced and count < 2) return null;

    var tokens: [8]Token = undefined;
    for (raw_tokens[0..count], 0..) |raw, i|
        tokens[i] = (try classify(arena, raw)) orelse return null;

    // Two integers in a row are a version (`claude-opus-5-6`), as is the
    // integer after a short code (`deepseek-v3-1`). Any other run of
    // numbers isn't a shape worth guessing at.
    var merged: [8]Token = undefined;
    var kept: usize = 0;
    var i: usize = 0;
    while (i < count) {
        const token = tokens[i];
        const next: ?Token = if (i + 1 < count) tokens[i + 1] else null;
        if (next != null and next.?.kind == .integer and (token.kind == .integer or token.short_code)) {
            if (i + 2 < count and (tokens[i + 2].kind == .integer or tokens[i + 2].kind == .number)) return null;
            merged[kept] = .{
                .kind = if (token.kind == .integer) .number else .code,
                .raw = token.raw,
                .text = try std.fmt.allocPrint(arena, "{s}.{s}", .{ token.text, next.?.text }),
            };
            i += 2;
        } else {
            merged[kept] = token;
            i += 1;
        }
        kept += 1;
    }
    for (merged[0..kept], 0..) |token, j| {
        if (j == 0) continue;
        const before = merged[j - 1].kind;
        const numeric = token.kind == .integer or token.kind == .number;
        if (numeric and (before == .integer or before == .number or before == .code)) return null;
    }

    var out: std.ArrayList(u8) = .empty;
    for (merged[0..kept], 0..) |token, j| {
        if (j > 0) try out.append(arena, if (hyphen(merged[j - 1], token)) '-' else ' ');
        try out.appendSlice(arena, token.text);
    }
    return out.items;
}

/// The hyphens a name keeps in prose. Everything else becomes a space,
/// which is what `Claude Opus 5.6` and `Kimi K3.1 Pro` both want.
fn hyphen(before: Token, token: Token) bool {
    if (before.kind == .size and token.kind == .active) return true;
    if (before.kind != .word) return false;
    if (std.ascii.eqlIgnoreCase(before.raw, "gpt") or std.ascii.eqlIgnoreCase(before.raw, "glm"))
        return token.kind != .word or std.ascii.eqlIgnoreCase(token.raw, "oss");
    return std.ascii.eqlIgnoreCase(before.raw, "minimax") and token.kind == .code;
}

fn classify(arena: Allocator, raw: []const u8) !?Token {
    if (raw.len == 0 or raw.len > 16) return null;
    for (raw) |c| if (!std.ascii.isAlphanumeric(c) and c != '.') return null;
    const cased = for (raw) |c| {
        if (std.ascii.isUpper(c)) break true;
    } else false;

    if (letters(raw)) return .{
        .kind = .word,
        .raw = raw,
        // Casing the provider chose (`MiniMax`, `GLM`, `Flash`) survives.
        .text = if (cased) raw else known(raw) orelse try title(arena, raw),
    };
    if (integer(raw, 3)) return .{ .kind = .integer, .raw = raw, .text = raw };
    if (decimal(raw)) return .{ .kind = .number, .raw = raw, .text = raw };
    // Fireworks spells a version with a p, since its IDs can't hold a dot.
    if (std.mem.findAny(u8, raw, "pP")) |at| {
        if (integer(raw[0..at], 2) and digits(raw[at + 1 ..], 2))
            return .{ .kind = .number, .raw = raw, .text = try std.fmt.allocPrint(arena, "{s}.{s}", .{ raw[0..at], raw[at + 1 ..] }) };
    }
    // A parameter count: `120b`, `1.5b`, `270m`, already-cased `35B`.
    const last = raw[raw.len - 1];
    if (std.mem.findScalar(u8, "bBmMtT", last) != null) {
        const amount = raw[0 .. raw.len - 1];
        if (integer(amount, 4) or decimal(amount)) return .{
            .kind = .size,
            .raw = raw,
            .text = try std.fmt.allocPrint(arena, "{s}{c}", .{ amount, std.ascii.toUpper(last) }),
        };
        // The active share after a size, or Gemma's effective one.
        if ((last == 'b' or last == 'B') and raw.len >= 3 and std.ascii.isAlphabetic(raw[0]) and
            (integer(raw[1 .. raw.len - 1], 3) or decimal(raw[1 .. raw.len - 1])))
            return .{
                .kind = .active,
                .raw = raw,
                .text = try std.fmt.allocPrint(arena, "{c}{s}B", .{ std.ascii.toUpper(raw[0]), raw[1 .. raw.len - 1] }),
            };
    }
    // A name or letter carrying its version: `qwen3.6`, `k3.1`, `r1`, `fp8`.
    var split: usize = 0;
    while (split < raw.len and std.ascii.isAlphabetic(raw[split])) split += 1;
    if (split > 0 and split < raw.len and (integer(raw[split..], 3) or decimal(raw[split..]))) {
        const name = raw[0..split];
        return .{
            .kind = .code,
            .raw = raw,
            // OpenAI's o-series really is lowercase.
            .text = if (cased or std.mem.eql(u8, name, "o"))
                raw
            else
                try std.fmt.allocPrint(arena, "{s}{s}", .{ known(name) orelse try title(arena, name), raw[split..] }),
            .short_code = split == 1 and integer(raw[split..], 3),
        };
    }
    // The other way round, as in `4o`.
    split = 0;
    while (split < raw.len and std.ascii.isDigit(raw[split])) split += 1;
    if (integer(raw[0..split], 2) and split < raw.len and raw.len - split <= 2 and letters(raw[split..]))
        return .{ .kind = .code, .raw = raw, .text = raw };
    return null;
}

fn letters(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| if (!std.ascii.isAlphabetic(c)) return false;
    return true;
}

fn digits(text: []const u8, most: usize) bool {
    if (text.len == 0 or text.len > most) return false;
    for (text) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// A plain integer of at most `most` digits. The length bound is what
/// keeps snapshot dates out, and a leading zero keeps `001` out.
fn integer(text: []const u8, most: usize) bool {
    return digits(text, most) and (text.len == 1 or text[0] != '0');
}

fn decimal(text: []const u8) bool {
    const dot = std.mem.findScalar(u8, text, '.') orelse return false;
    return integer(text[0..dot], 3) and digits(text[dot + 1 ..], 3);
}

/// Names title case alone would get wrong. Anything else just gets a
/// capital, which covers `claude`, `qwen` and `mercury` alike.
fn known(word: []const u8) ?[]const u8 {
    const names = [_][2][]const u8{
        .{ "gpt", "GPT" },           .{ "glm", "GLM" },
        .{ "oss", "OSS" },           .{ "ai", "AI" },
        .{ "llm", "LLM" },           .{ "vl", "VL" },
        .{ "fp", "FP" },             .{ "moe", "MoE" },
        .{ "deepseek", "DeepSeek" }, .{ "openai", "OpenAI" },
        .{ "chatgpt", "ChatGPT" },   .{ "minimax", "MiniMax" },
        .{ "stepfun", "StepFun" },   .{ "xai", "xAI" },
    };
    for (names) |name| if (std.mem.eql(u8, word, name[0])) return name[1];
    return null;
}

fn title(arena: Allocator, word: []const u8) ![]const u8 {
    const copy = try arena.dupe(u8, word);
    copy[0] = std.ascii.toUpper(copy[0]);
    return copy;
}

test "model names title-case the plain shapes providers use" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        // The shapes in the provider catalog's defaults.
        .{ "claude-opus-5-6", "Claude Opus 5.6" },
        .{ "claude-sonnet-4-6", "Claude Sonnet 4.6" },
        .{ "claude-3-5-sonnet", "Claude 3.5 Sonnet" },
        .{ "claude-fable-5-2", "Claude Fable 5.2" },
        .{ "gpt-5.6-sol", "GPT-5.6 Sol" },
        .{ "gpt-5.4-mini", "GPT-5.4 Mini" },
        .{ "gpt-6-astra", "GPT-6 Astra" },
        .{ "muse-spark-1.3", "Muse Spark 1.3" },
        .{ "gemini-flash-latest", "Gemini Flash Latest" },
        .{ "grok-4.7", "Grok 4.7" },
        .{ "deepseek-flash", "DeepSeek Flash" },
        .{ "mistral-small-latest", "Mistral Small Latest" },
        .{ "gpt-oss-120b", "GPT-OSS 120B" },
        .{ "kimi-k3.1-pro", "Kimi K3.1 Pro" },
        .{ "kimi-k3.1-pro-highspeed", "Kimi K3.1 Pro Highspeed" },
        .{ "glm-5.3-flash", "GLM-5.3 Flash" },
        .{ "mercury-3", "Mercury 3" },
        .{ "step-5", "Step 5" },
        // Casing the provider already chose survives.
        .{ "MiniMax-M3.1-Flash", "MiniMax-M3.1 Flash" },
        .{ "zai-org/GLM-5.3-Fast", "GLM-5.3 Fast" },
        .{ "Qwen/Qwen3.6-35B-A3B", "Qwen3.6 35B-A3B" },
        // Namespaces and routing prefixes aren't part of the name.
        .{ "openai/gpt-oss-120b", "GPT-OSS 120B" },
        .{ "accounts/fireworks/models/glm-5p3-flash", "GLM-5.3 Flash" },
        .{ "accounts/fireworks/routers/glm-5p3-fast", "GLM-5.3 Fast" },
        .{ "qwen/qwen4-35b-a3b", "Qwen4 35B-A3B" },
        .{ "moonshotai/kimi-k3.1-pro", "Kimi K3.1 Pro" },
        .{ "openai-gpt-oss-120b", "OpenAI GPT-OSS 120B" },
        // Sizes, codes and Ollama's colon.
        .{ "gpt-oss:120b", "GPT-OSS 120B" },
        .{ "llama3.1:8b", "Llama3.1 8B" },
        .{ "qwen3-coder-480b-a35b-instruct", "Qwen3 Coder 480B-A35B Instruct" },
        .{ "gpt-4o-mini", "GPT-4o Mini" },
        .{ "o3-mini", "o3 Mini" },
        .{ "deepseek-v3-1", "DeepSeek V3.1" },
        .{ "llama-3.3-70b-instruct", "Llama 3.3 70B Instruct" },
    }) |case| try std.testing.expectEqualStrings(case[1], try display(arena, case[0]));
}

test "model names leave anything unparseable exactly alone" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "pluto_preview_ext", // underscores aren't a name shape here
        "qwen3:32b-q8_0",
        "claude-opus-4-1-20250805", // a snapshot date identifies it
        "claude-3-5-sonnet-20241022",
        "gemini-2.0-flash-001",
        "openai/gpt-oss-120b:fastest", // routing variant, not a size
        "model:free",
        "accounts/me/models/x", // too little left after the namespace
        "claude/opus",
        "",
        "a--b",
        "-claude-3",
        "claude-3-",
        "model-1-2-3",
        "model-1.5-2",
        "model 1",
        "modél-1",
        "model-abcdef0123456789",
        "https://example.com/model-1",
        "model@1",
    }) |model| try std.testing.expectEqualStrings(model, try display(arena, model));
}
