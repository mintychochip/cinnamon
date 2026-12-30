//! `m.decide`: one typed question about some text, answered by a decision
//! ("System One") model such as Laya or Jev. These models return a pick with
//! probabilities instead of prose, in one pass, so a script can branch on
//! the answer without spending a model turn.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const auth = @import("../provider/auth.zig");
const json = @import("../core/json.zig");
const settings = @import("../config/settings.zig");
const tools = @import("tools.zig");

pub const usage = "m.decide [--min P] QUESTION [OPTION[=MEANING] ... | --score LEVEL ...] <<< \"$text\"";
const max_state = 1024 * 1024;

pub const Target = struct {
    host: enum { laya, typesafe, openrouter, url },
    /// Empty lets a server that has a default choose.
    model: []const u8 = "",
    url: []const u8 = "",

    /// laya[/MODEL], typesafe[/MODEL], openrouter/MODEL or URL[#MODEL].
    pub fn parse(text: []const u8) ?Target {
        if (!settings.displayable(text) or std.mem.findScalar(u8, text, ' ') != null) return null;
        if (std.mem.startsWith(u8, text, "http://") or std.mem.startsWith(u8, text, "https://")) {
            const at = std.mem.findScalar(u8, text, '#') orelse text.len;
            const url = settings.safeUrl(text[0..at]) orelse return null;
            return .{ .host = .url, .url = url, .model = if (at < text.len) text[at + 1 ..] else "" };
        }
        const slash = std.mem.findScalar(u8, text, '/') orelse text.len;
        const model = if (slash < text.len) text[slash + 1 ..] else "";
        if (slash < text.len and model.len == 0) return null;
        const name = text[0..slash];
        if (eql(name, "laya")) return .{ .host = .laya, .model = model };
        if (eql(name, "typesafe")) return .{ .host = .typesafe, .model = if (model.len > 0) model else "jev-latest" };
        if (eql(name, "openrouter") and model.len > 0) return .{ .host = .openrouter, .model = model };
        return null;
    }
};

const Option = struct { key: []const u8, meaning: []const u8 };
const Kind = enum { noul, choice, score };
const Question = struct { kind: Kind = .noul, text: []const u8 = "", options: []const Option = &.{}, min: ?f64 = null };

fn parseArgs(arena: Allocator, args: []const []const u8) !union(enum) { ok: Question, bad: []const u8 } {
    var q: Question = .{};
    var options: std.ArrayList(Option) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eql(arg, "--score")) {
            q.kind = .score;
        } else if (eql(arg, "--min")) {
            i += 1;
            const min = if (i < args.len) std.fmt.parseFloat(f64, args[i]) catch null else null;
            if (min == null or !(min.? >= 0 and min.? <= 1)) return .{ .bad = "--min needs a probability from 0 to 1" };
            q.min = min;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            return .{ .bad = "usage: " ++ usage };
        } else if (q.text.len == 0) {
            q.text = arg;
        } else {
            const at = std.mem.findScalar(u8, arg, '=') orelse arg.len;
            const key = std.mem.trim(u8, arg[0..at], " \t\r\n");
            if (key.len == 0) return .{ .bad = "an option needs a name" };
            for (options.items) |other| if (eql(other.key, key)) return .{ .bad = "two options have the same name" };
            try options.append(arena, .{ .key = key, .meaning = if (at < arg.len) arg[at + 1 ..] else "" });
        }
    }
    if (std.mem.trim(u8, q.text, " \t\r\n").len == 0) return .{ .bad = "usage: " ++ usage };
    if (q.kind == .noul and options.items.len > 0) q.kind = .choice;
    if (q.kind != .noul and options.items.len < 2) return .{ .bad = "give at least two options, or none for yes or no" };
    q.options = options.items;
    return .{ .ok = q };
}

fn body(arena: Allocator, model: []const u8, state: []const u8, q: Question) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("{\"state\":");
    try json.string(w, state);
    if (model.len > 0) try json.field(w, "model", model);
    try w.print(",\"questions\":{{\"q\":{{\"type\":\"{t}\"", .{q.kind});
    try json.field(w, "instructions", q.text);
    if (q.kind != .noul) {
        try w.writeAll(if (q.kind == .choice) ",\"criteria\":{" else ",\"criteria\":[");
        for (q.options, 0..) |option, i| {
            if (i > 0) try w.writeByte(',');
            if (q.kind == .choice) {
                try json.string(w, option.key);
                try w.writeByte(':');
                try json.string(w, if (option.meaning.len > 0) option.meaning else option.key);
            } else try json.string(w, if (option.meaning.len == 0) option.key else try std.fmt.allocPrint(arena, "{s}: {s}", .{ option.key, option.meaning }));
        }
        try w.writeByte(if (q.kind == .choice) '}' else ']');
    }
    try w.writeAll("}}}");
    return out.written();
}

fn number(value: ?std.json.Value) ?f64 {
    return switch (value orelse return null) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        else => null,
    };
}

/// Only an answer the question allows counts. Anything else fails, so a
/// script never branches on a refusal or a made-up option.
fn read(arena: Allocator, q: Question, reply: std.json.Value) !tools.Result {
    const missing: tools.Result = .{ .ok = false, .text = "the decision model gave no usable answer" };
    if (reply != .object) return missing;
    const answers = reply.object.get("answers") orelse return missing;
    if (answers != .object) return missing;
    const answer = answers.object.get("q") orelse return missing;
    if (answer != .object) return missing;
    var sure: ?f64 = null;
    const probabilities = answer.object.get("probabilities");
    const text = switch (q.kind) {
        .noul => text: {
            const yes = number(answer.object.get("noul")) orelse return missing;
            sure = @max(yes, 1 - yes);
            break :text if (yes >= 0.5) "yes" else "no";
        },
        .choice => text: {
            const pick = auth.getString(answer, "choice") orelse return missing;
            for (q.options) |option| {
                if (eql(option.key, pick)) break;
            } else return missing;
            if (probabilities) |p| if (p == .object) {
                sure = number(p.object.get(pick));
            };
            break :text pick;
        },
        .score => text: {
            const score = number(answer.object.get("score")) orelse return missing;
            if (probabilities) |p| if (p == .object) for (p.object.values()) |value| {
                if (number(value)) |n| sure = @max(sure orelse 0, n);
            };
            break :text try std.fmt.allocPrint(arena, "{d:.2}", .{score});
        },
    };
    if (q.min) |min| {
        const p = sure orelse return .{ .ok = false, .text = "the decision model gave no probability, so --min can't be checked" };
        if (p < min) return tools.failure(arena, "unsure: {s} at {d:.2}, below {d:.2}", .{ text, p, min });
    }
    return .{ .ok = true, .text = text };
}

fn endpoint(arena: Allocator, base: []const u8) ![]const u8 {
    const url = std.mem.trimEnd(u8, base, "/");
    if (std.mem.endsWith(u8, url, "/systemone") or std.mem.endsWith(u8, url, "/decisions")) return url;
    return std.mem.concat(arena, u8, &.{ url, if (std.mem.endsWith(u8, url, "/v1")) "/systemone" else "/v1/systemone" });
}

pub fn runCli(gpa: Allocator, arena: Allocator, io: Io, env: *const std.process.Environ.Map, args: []const []const u8) !tools.Result {
    const q = switch (try parseArgs(arena, args)) {
        .ok => |q| q,
        .bad => |text| return .{ .ok = false, .text = text },
    };
    var saved = try settings.Settings.init(arena, io, env);
    saved.load() catch return .{ .ok = false, .text = saved.message };
    const target = Target.parse(saved.decider orelse
        return .{ .ok = false, .text = "no decision model is set up; decide this yourself. The user can add one with mcode settings set decider laya" }) orelse
        return .{ .ok = false, .text = "the saved decider isn't usable" };

    const stdin = Io.File.stdin();
    if (try stdin.isTty(io)) return .{ .ok = false, .text = "pipe in the text to decide about" };
    var buf: [4096]u8 = undefined;
    var reader = stdin.readerStreaming(io, &buf);
    const state = reader.interface.allocRemaining(arena, .limited(max_state)) catch |e| switch (e) {
        error.StreamTooLong => return .{ .ok = false, .text = "that's over 1 MB; pass only the part that matters" },
        else => return tools.failure(arena, "reading the text: {t}", .{e}),
    };
    if (std.mem.trim(u8, state, " \t\r\n").len == 0) return .{ .ok = false, .text = "pipe in the text to decide about" };

    var a = auth.Auth.init(gpa, arena, io, env) catch |e| return tools.failure(arena, "credentials: {t}", .{e});
    defer a.deinit();
    // Each key goes only to the service it belongs to.
    var url: []const u8 = undefined;
    var headers: []const std.http.Header = &.{};
    var key: ?[]const u8 = null;
    switch (target.host) {
        .laya => {
            url = try endpoint(arena, env.get("LAYA_API_BASE") orelse "http://localhost:8000");
            key = env.get("LAYA_API_KEY");
        },
        .typesafe => {
            url = "https://api.typesafe.ai/v1/systemone";
            key = env.get("TYPESAFE_API_KEY") orelse return .{ .ok = false, .text = "set TYPESAFE_API_KEY to use the typesafe decider" };
        },
        .url => {
            url = try endpoint(arena, target.url);
            key = env.get("MCODE_DECIDER_API_KEY");
        },
        .openrouter => {
            const cfg = a.resolveDefinition(auth.find("openrouter").?, target.model, null) catch return .{ .ok = false, .text = a.message };
            url = try std.fmt.allocPrint(arena, "{s}/decisions", .{cfg.base_url});
            headers = cfg.headers;
        },
    }
    if (key) |k| headers = try arena.dupe(std.http.Header, &.{.{ .name = "Authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{k}) }});
    const reply = a.fetchJson(url, .{ .method = .POST, .headers = headers, .body = try body(arena, target.model, state, q) }) catch
        return tools.failure(arena, "decision model: {s}{s}", .{ a.message, if (target.host == .laya) " (is laya-serve running?)" else "" });
    // Laya reads about 512 tokens and says so when it dropped the rest.
    if (reply == .object) if (reply.object.get("usage")) |use| if (use == .object) if (use.object.get("truncated")) |cut|
        if (cut == .bool and cut.bool) std.debug.print("note: the text was too long for the decision model, so it judged only part of it\n", .{});
    return read(arena, q, reply);
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "deciders parse, and only answers the question allows count" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("", Target.parse("laya").?.model);
    try testing.expectEqualStrings("jev-latest", Target.parse("typesafe").?.model);
    try testing.expectEqualStrings("typesafe/jev-1.16", Target.parse("openrouter/typesafe/jev-1.16").?.model);
    const custom = Target.parse("http://localhost:9000/v1#m").?;
    try testing.expectEqualStrings("m", custom.model);
    try testing.expectEqualStrings("http://localhost:9000/v1/systemone", try endpoint(arena, custom.url));
    try testing.expectEqualStrings("http://h/v1/systemone", try endpoint(arena, "http://h/"));
    for ([_][]const u8{ "", "laya/", "openrouter", "claude/opus", "http://u:p@h/v1", "a b" }) |text|
        try testing.expect(Target.parse(text) == null);

    const pick = (try parseArgs(arena, &.{ "--min", "0.7", "Which?", "bug=it's broken", "other" })).ok;
    try testing.expect(pick.kind == .choice and pick.options.len == 2);
    try testing.expect((try parseArgs(arena, &.{"Broken?"})).ok.kind == .noul);
    for ([_][]const []const u8{ &.{}, &.{ "Q", "one" }, &.{ "Q", "a", "a" }, &.{ "Q", "--min", "2" }, &.{ "Q", "--what" } }) |args|
        try testing.expect(try parseArgs(arena, args) == .bad);
    try testing.expect(try std.json.validate(arena, try body(arena, "m", "say \"hi\"\n", pick)));

    for ([_]struct { []const u8, bool, []const u8 }{
        .{ "{\"answers\":{\"q\":{\"choice\":\"bug\",\"probabilities\":{\"bug\":0.9,\"other\":0.1}}}}", true, "bug" },
        .{ "{\"answers\":{\"q\":{\"choice\":\"bug\",\"probabilities\":{\"bug\":0.6,\"other\":0.4}}}}", false, "unsure: bug at 0.60" },
        .{ "{\"answers\":{\"q\":{\"choice\":\"invented\"}}}", false, "no usable answer" },
        .{ "{\"answers\":{}}", false, "no usable answer" },
    }) |case| {
        const result = try read(arena, pick, try std.json.parseFromSliceLeaky(std.json.Value, arena, case[0], .{}));
        try testing.expectEqual(case[1], result.ok);
        try testing.expect(std.mem.find(u8, result.text, case[2]) != null);
    }
}
