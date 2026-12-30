//! Chooses the model for a role that doesn't name one.
//!
//! A small, fast model ranks everything the signed-in providers list
//! against the role's own words. That ranking is kept for a day, so only a
//! role's first launch waits for it. Plan usage changes by the minute, so
//! it's applied to the ranking at each launch, without asking a model.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const auth = @import("../provider/auth.zig");
const config_file = @import("config.zig");
const settings = @import("settings.zig");
const Job = @import("settings_job.zig").Job;
const Trace = @import("../core/trace.zig");

const ranking_ms = 24 * 60 * 60 * 1000;
/// How long a failed ranking is left alone before asking again.
const failed_ms = 5 * 60 * 1000;
const limits_ms = 5 * 60 * 1000;
const max_picks = 6;
/// Percent of a plan used at which its models give way to the next choice.
const nearly_spent = 80;

pub const Pick = struct { provider: []const u8, model: []const u8 };
/// The role with a model filled in. Null means nothing could be chosen and
/// the parent's model has to do; `note` says why either way.
pub const Outcome = struct { role: ?settings.Role, note: []const u8 };

const Ranking = struct { key: u64 = 0, at: i64 = 0, picks: []const Pick = &.{} };
const Limit = struct { provider: []const u8, used: u8 };
const Limits = struct { at: i64 = 0, limits: []const Limit = &.{} };

const Picker = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    saved: *settings.Settings,
    store: *auth.Store,
    parent: auth.Auth.Choice,

    fn now(p: *const Picker) i64 {
        return Io.Clock.real.now(p.io).toMilliseconds();
    }

    /// Runs mcode commands side by side; one that fails or is still going
    /// at the deadline gives null. With `all`, the first to name one of
    /// those models ends the wait for the rest.
    fn commands(p: *Picker, list: []const []const []const u8, input: ?[]const u8, seconds: i64, all: ?[]const Pick) ![]const ?[]const u8 {
        const results = try p.arena.alloc(?[]const u8, list.len);
        const jobs = try p.arena.alloc(?Job, list.len);
        @memset(results, null);
        @memset(jobs, null);
        defer for (jobs) |*slot| if (slot.*) |*job| job.deinit(p.gpa, p.io);
        for (list, jobs) |args, *slot| {
            slot.* = Job.start(p.gpa, p.io, p.env, args) catch continue;
            if (input) |text| slot.*.?.answer(p.io, text) catch {} else slot.*.?.closeInput(p.io);
        }
        const deadline = p.now() + seconds * 1000;
        while (true) {
            var waiting = false;
            for (jobs, results) |*slot, *result| if (slot.*) |*job| {
                const ok = (job.poll(p.gpa, p.io) catch false) orelse {
                    waiting = true;
                    continue;
                };
                if (ok) result.* = try p.arena.dupe(u8, job.output.items);
                job.deinit(p.gpa, p.io);
                slot.* = null;
                if (all) |listed| if (result.*) |text| if ((try chosen(p.arena, text, listed)).len > 0) return results;
            };
            if (!waiting or p.now() >= deadline) return results;
            var none: [0]std.posix.pollfd = .{};
            _ = std.posix.poll(&none, 10) catch {};
        }
    }

    /// Providers with a credential, and the parent's own endpoint. One the
    /// role names is the only one considered.
    fn providers(p: *Picker, role: settings.Role) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        if (role.provider) |id| {
            try out.append(p.arena, id);
            return out.items;
        }
        if (p.parent.provider != null or p.parent.base_url != null)
            try out.append(p.arena, p.parent.provider orelse "custom");
        for (&auth.catalog) |*def| {
            if (out.items.len > 0 and std.mem.eql(u8, def.id, out.items[0])) continue;
            const key = if (def.env_key) |name| if (p.env.get(name)) |value| value.len > 0 else false else false;
            if (key or p.store.get(def.id) != null) try out.append(p.arena, def.id);
        }
        return out.items;
    }

    fn candidates(p: *Picker, ids: []const []const u8) ![]const Pick {
        const list = try p.arena.alloc([]const []const u8, ids.len);
        for (ids, list) |id, *args| args.* = if (std.mem.eql(u8, id, "custom"))
            try p.arena.dupe([]const u8, &.{ "models", "--base-url", p.parent.base_url orelse "" })
        else
            try p.arena.dupe([]const u8, &.{ "models", id });
        var out: std.ArrayList(Pick) = .empty;
        for (ids, try p.commands(list, null, 10, null)) |id, result| {
            var lines = std.mem.tokenizeScalar(u8, result orelse continue, '\n');
            while (lines.next()) |model| {
                if (model.len > 200 or !settings.displayable(model)) continue;
                try out.append(p.arena, .{ .provider = id, .model = model });
            }
        }
        return out.items;
    }

    /// A role called `router` with a model of its own, or else the first two
    /// small models the parent's provider lists. The parent's model is asked
    /// too: a listed model can hang or be refused, and nobody should sit
    /// through that before the next one is tried.
    fn deciders(p: *Picker, all: []const Pick) ![]const auth.Auth.Choice {
        var out: std.ArrayList(auth.Auth.Choice) = .empty;
        for (p.saved.roles.items) |role| if (std.mem.eql(u8, role.name, "router") and !role.auto())
            try out.append(p.arena, settings.roleChoice(role, p.parent));
        if (out.items.len == 0) {
            const id = p.parent.provider orelse "custom";
            for (all) |pick| if (std.mem.eql(u8, pick.provider, id) and quick(pick.model)) {
                if (std.mem.eql(u8, pick.model, p.parent.model orelse "")) continue;
                try out.append(p.arena, settings.roleChoice(.{ .name = "", .model = pick.model }, p.parent));
                if (out.items.len == 2) break;
            };
        }
        try out.append(p.arena, p.parent);
        return out.items;
    }

    fn rank(p: *Picker, role: settings.Role, all: []const Pick) ![]const Pick {
        var prompt: Io.Writer.Allocating = .init(p.arena);
        const w = &prompt.writer;
        try w.print(
            \\Choose models for a coding subagent. Judge from the role what the work needs: careful reasoning, or speed and low cost for simple jobs. Prefer a small, fast model whenever it would do the work well.
            \\
            \\Role: {s}
            \\Description: {s}
            \\Instructions: {s}
            \\
            \\Every model that can be used is listed below as provider/model. The subagent has to hold a conversation and call tools, so leave out embedding, image, audio, safety and other special-purpose models.
            \\
            \\
        , .{ role.name, role.description orelse "-", role.prompt orelse "-" });
        for (all) |pick| try w.print("{s}/{s}\n", .{ pick.provider, pick.model });
        try w.print(
            \\
            \\Reply with up to {d} lines copied exactly from the list, best first, and nothing else. A provider can run out of quota, so include a good choice from a second provider when there is one.
        , .{max_picks});
        var list: std.ArrayList([]const []const u8) = .empty;
        for (try p.deciders(all)) |choice| {
            var args: std.ArrayList([]const u8) = .empty;
            try args.appendSlice(p.arena, &.{ "-p", "--no-tools", "--mode", "none", "--model", choice.model orelse continue });
            if (choice.provider) |id| try args.appendSlice(p.arena, &.{ "--provider", id });
            if (choice.base_url) |url| try args.appendSlice(p.arena, &.{ "--base-url", url });
            if (choice.protocol) |protocol| try args.appendSlice(p.arena, &.{ "--protocol", @tagName(protocol) });
            try list.append(p.arena, args.items);
        }
        for (try p.commands(list.items, prompt.written(), 30, all)) |answer| {
            const picks = try chosen(p.arena, answer orelse continue, all);
            if (picks.len > 0) return picks;
        }
        return &.{};
    }

    fn cachePath(p: *Picker, name: []const u8) ?[]const u8 {
        const dir = Trace.statePath(p.arena, p.env, "picks") catch return null;
        return std.fmt.allocPrint(p.arena, "{s}/{s}.json", .{ dir, name }) catch null;
    }

    fn cached(p: *Picker, comptime T: type, path: ?[]const u8) T {
        const text = Io.Dir.cwd().readFileAlloc(p.io, path orelse return .{}, p.arena, .limited(1024 * 1024)) catch return .{};
        return std.json.parseFromSliceLeaky(T, p.arena, text, .{ .ignore_unknown_fields = true }) catch .{};
    }

    /// Only a cache, so failing to keep it isn't worth a word.
    fn keep(p: *Picker, path: ?[]const u8, value: anytype) void {
        const text = std.json.Stringify.valueAlloc(p.arena, value, .{}) catch return;
        config_file.save(p.io, path orelse return, text) catch {};
    }

    fn fresh(p: *Picker, at: i64, ttl: i64) bool {
        const age = p.now() - at;
        return age >= 0 and age < ttl;
    }

    fn ranking(p: *Picker, role: settings.Role) !struct { []const Pick, []const u8 } {
        const ids = try p.providers(role);
        var words: std.ArrayList(u8) = .empty;
        for ([_][]const u8{ role.name, role.description orelse "", role.prompt orelse "", p.parent.base_url orelse "" }) |text|
            try words.print(p.arena, "{s}\x00", .{text});
        for (ids) |id| try words.print(p.arena, "{s}\x00", .{id});
        const key = std.hash.Wyhash.hash(0, words.items);
        const path = p.cachePath(role.name);
        // Launched together, subagents in one role share the first's answer.
        const lock: ?Io.File = if (path) |file| config_file.lock(p.arena, p.io, file) catch null else null;
        defer if (lock) |file| file.close(p.io);
        const kept = p.cached(Ranking, path);
        if (kept.key == key and kept.picks.len > 0 and p.fresh(kept.at, ranking_ms)) return .{ kept.picks, "" };
        const failed = "no usable ranking came back";
        if (kept.key == key and kept.picks.len == 0 and p.fresh(kept.at, failed_ms)) return .{ &.{}, failed };
        const all = try p.candidates(ids);
        if (all.len == 0) return .{ &.{}, "no provider listed its models" };
        const picks = try p.rank(role, all);
        p.keep(path, Ranking{ .key = key, .at = p.now(), .picks = picks });
        return .{ picks, if (picks.len == 0) failed else "" };
    }

    /// Only subscription sign-ins report how much of the plan is used.
    fn limits(p: *Picker) ![]const Limit {
        // A role name can't contain a dot, so this can't be a role's file.
        const path = p.cachePath("plan.limits");
        const kept = p.cached(Limits, path);
        if (p.fresh(kept.at, limits_ms)) return kept.limits;
        var ids: std.ArrayList([]const u8) = .empty;
        var list: std.ArrayList([]const []const u8) = .empty;
        for ([_][]const u8{ "claude", "chatgpt" }) |id| if (p.store.get(id) != null) {
            try ids.append(p.arena, id);
            try list.append(p.arena, try p.arena.dupe([]const u8, &.{ "--mcode-limits", id }));
        };
        if (ids.items.len == 0) return &.{};
        var out: std.ArrayList(Limit) = .empty;
        for (ids.items, try p.commands(list.items, null, 5, null)) |id, result| {
            const text = std.mem.trim(u8, result orelse continue, " \n");
            try out.append(p.arena, .{ .provider = id, .used = std.fmt.parseInt(u8, text, 10) catch continue });
        }
        p.keep(path, Limits{ .at = p.now(), .limits = out.items });
        return out.items;
    }
};

pub fn run(gpa: Allocator, a: *auth.Auth, saved: *settings.Settings, role: settings.Role, parent: auth.Auth.Choice) !Outcome {
    var p: Picker = .{ .gpa = gpa, .arena = a.arena, .io = a.io, .env = a.env, .saved = saved, .store = &a.store, .parent = parent };
    const picks, const problem = try p.ranking(role);
    if (picks.len == 0)
        return .{ .role = null, .note = try std.fmt.allocPrint(a.arena, "parent's model, {s}", .{problem}) };
    const limits: []const Limit = if (picks.len == 1) &.{} else try p.limits();
    const at = available(picks, limits);
    var result = role;
    result.model = picks[at].model;
    // The parent's own endpoint isn't in the catalog when it's a custom one.
    result.provider = if (std.mem.eql(u8, picks[at].provider, "custom")) null else picks[at].provider;
    const note = if (at == 0) "auto" else try std.fmt.allocPrint(a.arena, "auto, {s} plan {d}% used", .{ picks[0].provider, usedOf(picks[0], limits) });
    return .{ .role = result, .note = note };
}

/// `--mcode-catalog`: every signed-in provider's models for the settings
/// panel, one `provider<TAB>model` a line. Providers that listed none are
/// named on stderr.
pub fn printCatalog(gpa: Allocator, a: *auth.Auth, saved: *settings.Settings, out: *Io.Writer, err: *Io.Writer) !u8 {
    var parent = saved.choose(.{});
    if (parent.provider == null and parent.base_url == null) parent.provider = a.store.default_provider;
    var p: Picker = .{ .gpa = gpa, .arena = a.arena, .io = a.io, .env = a.env, .saved = saved, .store = &a.store, .parent = parent };
    const ids = try p.providers(.{ .name = "", .model = "auto" });
    if (ids.len == 0) try err.writeAll("Sign in to a provider first");
    const all = try p.candidates(ids);
    for (all) |pick| try out.print("{s}\t{s}\n", .{ pick.provider, pick.model });
    var missing: usize = 0;
    for (ids) |id| {
        for (all) |pick| {
            if (std.mem.eql(u8, pick.provider, id)) break;
        } else {
            try err.print("{s}{s}", .{ if (missing == 0) "No models from " else ", ", id });
            missing += 1;
        }
    }
    try out.flush();
    try err.flush();
    return @intFromBool(all.len == 0);
}

fn usedOf(pick: Pick, limits: []const Limit) u8 {
    for (limits) |limit| if (std.mem.eql(u8, limit.provider, pick.provider)) return limit.used;
    return 0;
}

/// The best pick whose plan has room, or the one with the most left.
fn available(picks: []const Pick, limits: []const Limit) usize {
    var least: usize = 0;
    for (picks, 0..) |pick, i| {
        const used = usedOf(pick, limits);
        if (used < nearly_spent) return i;
        if (used < usedOf(picks[least], limits)) least = i;
    }
    return least;
}

/// Lines that name a listed model. Anything else the model says is dropped.
fn chosen(arena: Allocator, answer: []const u8, all: []const Pick) ![]const Pick {
    var out: std.ArrayList(Pick) = .empty;
    var lines = std.mem.tokenizeScalar(u8, answer, '\n');
    next: while (lines.next()) |raw| {
        var line = std.mem.trim(u8, raw, " \t\r`*-");
        // "1. " in front, which no provider name starts with.
        const digits = std.mem.findNone(u8, line, "0123456789") orelse continue;
        if (digits > 0 and std.mem.startsWith(u8, line[digits..], ". ")) line = std.mem.trim(u8, line[digits + 2 ..], " `*");
        for (all) |pick| {
            if (line.len != pick.provider.len + 1 + pick.model.len or line[pick.provider.len] != '/' or
                !std.mem.startsWith(u8, line, pick.provider) or !std.mem.endsWith(u8, line, pick.model)) continue;
            for (out.items) |old| if (std.mem.eql(u8, old.provider, pick.provider) and std.mem.eql(u8, old.model, pick.model)) continue :next;
            try out.append(arena, pick);
            if (out.items.len == max_picks) return out.items;
            break;
        }
    }
    return out.items;
}

/// Whether a model's name marks it as a small general one.
fn quick(model: []const u8) bool {
    var found = false;
    var words = std.mem.tokenizeAny(u8, model, "-_/.: ");
    while (words.next()) |word| {
        for ([_][]const u8{ "embedding", "embed", "image", "tts", "audio", "transcribe", "realtime", "live", "guard", "safety", "vl", "omni", "search" }) |other|
            if (std.ascii.eqlIgnoreCase(word, other)) return false;
        for ([_][]const u8{ "haiku", "flash", "mini", "nano", "lite", "small", "spark" }) |small|
            if (std.ascii.eqlIgnoreCase(word, small)) {
                found = true;
            };
    }
    return found;
}

/// `--mcode-limits ID`: the fullest window of a subscription, in percent.
pub fn printLimit(a: *auth.Auth, id: []const u8, out: *Io.Writer) !u8 {
    const def = auth.find(id) orelse return 2;
    const cfg = a.resolveDefinition(def, "placeholder", null) catch return 1;
    if (!cfg.oauth) return 1;
    const url = switch (def.kind) {
        .claude => try std.fmt.allocPrint(a.arena, "{s}/api/oauth/usage", .{std.mem.cutSuffix(u8, cfg.base_url, "/v1") orelse cfg.base_url}),
        .chatgpt => try std.fmt.allocPrint(a.arena, "{s}/wham/usage", .{cfg.base_url}),
        else => return 1,
    };
    const value = a.fetchJson(url, .{ .headers = cfg.headers, .user_agent = cfg.user_agent }) catch return 1;
    try out.print("{d}\n", .{percentUsed(value) orelse return 1});
    try out.flush();
    return 0;
}

fn percentUsed(value: std.json.Value) ?u8 {
    if (value != .object) return null;
    const windows = if (value.object.get("rate_limit")) |limit| if (limit == .object) limit.object else return null else value.object;
    var most: ?f64 = null;
    for ([_][]const u8{ "five_hour", "seven_day", "primary_window", "secondary_window" }) |name| {
        const window = windows.get(name) orelse continue;
        if (window != .object) continue;
        const used: f64 = switch (window.object.get("utilization") orelse window.object.get("used_percent") orelse continue) {
            .integer => |n| @floatFromInt(n),
            .float => |n| n,
            else => continue,
        };
        most = @max(most orelse 0, used);
    }
    return if (most) |used| @intFromFloat(std.math.clamp(used, 0, 100)) else null;
}

test "a ranking keeps listed models in order, and a nearly spent plan gives way" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const all = [_]Pick{ .{ .provider = "claude", .model = "big" }, .{ .provider = "chatgpt", .model = "mid" }, .{ .provider = "groq", .model = "openai/small" } };
    const picks = try chosen(arena, "Here you go:\n1. `claude/big`\nclaude/invented\n- groq/openai/small\nclaude/big\nchatgpt/mid\n42\n", &all);
    try testing.expectEqual(3, picks.len);
    try testing.expectEqualStrings("big", picks[0].model);
    try testing.expectEqualStrings("openai/small", picks[1].model);
    try testing.expectEqual(0, available(picks, &.{.{ .provider = "claude", .used = 79 }}));
    try testing.expectEqual(1, available(picks, &.{.{ .provider = "claude", .used = 80 }}));
    try testing.expectEqual(1, available(picks[0..2], &.{ .{ .provider = "claude", .used = 99 }, .{ .provider = "groq", .used = 90 } }));

    for ([_]struct { []const u8, ?u8 }{
        .{ "{\"five_hour\":{\"utilization\":12.5},\"seven_day\":{\"utilization\":83},\"seven_day_opus\":null}", 83 },
        .{ "{\"rate_limit\":{\"primary_window\":{\"used_percent\":41},\"secondary_window\":null}}", 41 },
        .{ "{\"five_hour\":null}", null },
        .{ "[]", null },
    }) |case| try testing.expectEqual(case[1], percentUsed(try std.json.parseFromSliceLeaky(std.json.Value, arena, case[0], .{})));

    try testing.expect(quick("claude-haiku-4-5") and quick("google/gemini-3-flash"));
    try testing.expect(!quick("gemini-pro") and !quick("MiniMax-M3.1") and !quick("gpt-4o-mini-transcribe"));
}
