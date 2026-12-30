//! Chooses the model for a role that doesn't name one.
//!
//! Two questions, answered apart. What the work needs, light or strong,
//! comes from the role's own words: a decision model judges them when one is
//! up, normally a local Laya, and a word list does otherwise. Which models
//! suit that comes from their names, since decision models don't know one
//! model from another. No language model is asked, so it costs no tokens.
//!
//! The ranking is kept, so only a role's first launch waits for the
//! catalogs. Plan usage changes by the minute and is applied at each launch.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const antigravity = @import("../provider/antigravity.zig");
const auth = @import("../provider/auth.zig");
const config_file = @import("config.zig");
const settings = @import("settings.zig");
const Job = @import("settings_job.zig").Job;
const Trace = @import("../core/trace.zig");
const watch = @import("../ui/watch.zig");
const thinking = @import("../provider/thinking.zig");

const ranking_ms = 24 * 60 * 60 * 1000;
const guessed_ms = 60 * 60 * 1000;
const partial_ms = 5 * 60 * 1000;
const limits_ms = 5 * 60 * 1000;
const max_picks = 6;
const max_cache_bytes = 1024 * 1024;
const poll_ms = 10;
/// Percent of a plan used at which its models give way to the next choice.
const nearly_spent = 80;

pub const Pick = struct { provider: []const u8, model: []const u8, levels: []const u8 = "" };
/// The role with a model filled in. Null means nothing could be chosen and
/// the parent's model has to do; `note` says why either way.
pub const Outcome = struct { role: ?settings.Role, note: []const u8 };

/// `by` names the decision model that judged the role; empty for the words.
const Ranking = struct { key: u64 = 0, until: i64 = 0, by: []const u8 = "", picks: []const Pick = &.{}, listed: usize = 0, judged: ?Judged = null };
const Kind = enum { light, strong };
const Word = struct { word: []const u8, strong: bool };
/// `asked` is the decision model that gave `score`, from light at 0 to
/// strong at 1, and `by` repeats it when that settled the matter. Otherwise
/// `words` are the ones that did.
const Judged = struct { kind: Kind = .strong, by: []const u8 = "", asked: []const u8 = "", score: ?f64 = null, words: []const Word = &.{} };
/// `others` marks the limit Antigravity's non-Gemini models share.
const Limit = struct { provider: []const u8, used: u8, others: bool = false };
const Limits = struct { at: i64 = 0, limits: []const Limit = &.{} };

const Picker = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    saved: *settings.Settings,
    store: *auth.Store,
    parent: auth.Auth.Choice,
    /// Where `--cinnamon-catalog` writes each provider's models as soon as
    /// that provider answers, and whose command is which.
    stream: ?*Io.Writer = null,
    stream_ids: []const []const u8 = &.{},

    fn now(p: *const Picker) i64 {
        return Io.Clock.real.now(p.io).toMilliseconds();
    }

    /// Runs cinnamon commands side by side; one that fails or is still going
    /// at the deadline gives null.
    fn commands(p: *Picker, list: []const []const []const u8, input: ?[]const u8, seconds: i64) ![]const ?[]const u8 {
        const results = try p.arena.alloc(?[]const u8, list.len);
        const jobs = try p.arena.alloc(?Job, list.len);
        @memset(results, null);
        @memset(jobs, null);
        defer for (jobs) |*slot| if (slot.*) |*job| job.deinit(p.gpa, p.io);
        for (list, jobs) |args, *slot| {
            slot.* = Job.start(p.gpa, p.io, p.env, args) catch continue;
            if (input) |text| slot.*.?.answer(p.io, text) catch {} else slot.*.?.closeInput(p.io);
        }
        const deadline = p.now() + seconds * std.time.ms_per_s;
        while (true) {
            var waiting = false;
            for (jobs, results, 0..) |*slot, *result, i| if (slot.*) |*job| {
                const ok = (job.poll(p.gpa, p.io) catch false) orelse {
                    waiting = true;
                    continue;
                };
                if (ok) result.* = try p.arena.dupe(u8, job.output.items);
                if (ok) if (p.stream) |out| {
                    var lines = models(job.output.items);
                    while (lines.next()) |found| try out.print("{s}\t{s}\t{s}\n", .{ p.stream_ids[i], found.model, found.levels });
                    try out.flush();
                };
                job.deinit(p.gpa, p.io);
                slot.* = null;
            };
            if (!waiting or p.now() >= deadline) return results;
            var none: [0]std.posix.pollfd = .{};
            _ = std.posix.poll(&none, poll_ms) catch {};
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
            try p.arena.dupe([]const u8, &.{ "models", "--cinnamon-levels", "--base-url", p.parent.base_url orelse "" })
        else
            try p.arena.dupe([]const u8, &.{ "models", "--cinnamon-levels", id });
        var out: std.ArrayList(Pick) = .empty;
        p.stream_ids = ids;
        for (ids, try p.commands(list, null, 10)) |id, result| {
            var lines = models(result orelse continue);
            while (lines.next()) |found| {
                try out.append(p.arena, .{ .provider = id, .model = found.model, .levels = found.levels });
            }
        }
        return out.items;
    }

    const Models = struct {
        lines: std.mem.TokenIterator(u8, .scalar),

        fn next(m: *Models) ?struct { model: []const u8, levels: []const u8 } {
            while (m.lines.next()) |line| {
                const tab = std.mem.findScalar(u8, line, '\t') orelse line.len;
                const model = line[0..tab];
                if (model.len <= 200 and settings.displayable(model))
                    return .{ .model = model, .levels = if (tab < line.len) line[tab + 1 ..] else "" };
            }
            return null;
        }
    };

    fn models(text: []const u8) Models {
        return .{ .lines = std.mem.tokenizeScalar(u8, text, '\n') };
    }

    /// Whether a role's work is light or strong, and who judged it. The
    /// decision model gets a few seconds; without an answer, words decide.
    fn kind(p: *Picker, role: settings.Role) !Judged {
        const text = role.description orelse role.prompt orelse role.name;
        var judged: Judged = .{};
        if ((try p.commands(&.{&.{"--cinnamon-kind"}}, text, 5))[0]) |answer| {
            var words = std.mem.tokenizeAny(u8, answer, " \n");
            const said = std.meta.stringToEnum(Kind, words.next() orelse "");
            judged.asked = words.next() orelse "";
            judged.score = std.fmt.parseFloat(f64, words.next() orelse "") catch null;
            if (said) |settled| {
                judged.kind = settled;
                judged.by = judged.asked;
                return judged;
            }
        }
        var found: std.ArrayList(Word) = .empty;
        judged.kind = try weigh(p.arena, role.name, text, &found);
        judged.words = found.items;
        return judged;
    }

    fn cachePath(p: *Picker, name: []const u8) ?[]const u8 {
        const dir = Trace.statePath(p.arena, p.env, "picks") catch return null;
        return std.fmt.allocPrint(p.arena, "{s}/{s}.json", .{ dir, name }) catch null;
    }

    fn cached(p: *Picker, comptime T: type, path: ?[]const u8) T {
        const text = Io.Dir.cwd().readFileAlloc(p.io, path orelse return .{}, p.arena, .limited(max_cache_bytes)) catch return .{};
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

    fn report(p: *Picker, judged: Judged, picks: []const Pick, saved: bool) !void {
        watch.send("judge", .{ .kind = judged.kind, .by = judged.by, .asked = judged.asked, .score = judged.score, .words = judged.words[0..@min(judged.words.len, 24)], .saved = saved });
        const Sized = struct { provider: []const u8, model: []const u8, size: Tier };
        const list = try p.arena.alloc(Sized, picks.len);
        for (list, picks) |*item, pick| item.* = .{ .provider = pick.provider, .model = pick.model, .size = tier(pick.model) orelse .medium };
        watch.send("rank", list);
    }

    fn ranking(p: *Picker, role: settings.Role) !struct { []const Pick, []const u8 } {
        const ids = try p.providers(role);
        var words: std.ArrayList(u8) = .empty;
        for ([_][]const u8{ "2", role.name, role.description orelse "", role.prompt orelse "", p.parent.base_url orelse "", p.saved.decider orelse "" }) |text|
            try words.print(p.arena, "{s}\x00", .{text});
        for (ids) |id| try words.print(p.arena, "{s}\x00", .{id});
        const key = std.hash.Wyhash.hash(0, words.items);
        const path = p.cachePath(role.name);
        // Launched together, subagents in one role share the first's answer.
        const lock: ?Io.File = if (path) |file| config_file.lock(p.arena, p.io, file) catch null else null;
        defer if (lock) |file| file.close(p.io);
        const kept = p.cached(Ranking, path);
        if (kept.key == key and kept.picks.len > 0 and p.now() < kept.until) {
            watch.send("listed", .{ .count = kept.listed });
            if (kept.judged) |judged| try p.report(judged, kept.picks, true);
            return .{ kept.picks, kept.by };
        }
        const all = try p.candidates(ids);
        if (all.len == 0) return .{ &.{}, "no provider listed its models" };
        watch.send("listed", .{ .count = all.len });
        const judged = try p.kind(role);
        const by = judged.by;
        const picks = try rank(p.arena, judged.kind, all, p.parent);
        try p.report(judged, picks, false);
        if (picks.len == 0) return .{ &.{}, "no suitable model is listed" };
        // A provider that didn't answer, or a decision model that wasn't up,
        // may be back soon.
        const complete = for (ids) |id| {
            for (all) |pick| {
                if (std.mem.eql(u8, pick.provider, id)) break;
            } else break false;
        } else true;
        const ttl: i64 = if (!complete) partial_ms else if (by.len == 0) guessed_ms else ranking_ms;
        p.keep(path, Ranking{ .key = key, .until = p.now() + ttl, .by = by, .picks = picks, .listed = all.len, .judged = judged });
        return .{ picks, by };
    }

    /// Only subscription sign-ins report how much of the plan is used.
    fn limits(p: *Picker) ![]const Limit {
        // A role name can't contain a dot, so this can't be a role's file.
        const path = p.cachePath("plan.limits");
        const kept = p.cached(Limits, path);
        if (p.fresh(kept.at, limits_ms)) return kept.limits;
        var ids: std.ArrayList([]const u8) = .empty;
        var list: std.ArrayList([]const []const u8) = .empty;
        for ([_][]const u8{ "claude", "chatgpt", antigravity.id }) |id| if (p.store.get(id) != null) {
            try ids.append(p.arena, id);
            try list.append(p.arena, try p.arena.dupe([]const u8, &.{ "--cinnamon-limits", id }));
        };
        if (ids.items.len == 0) return &.{};
        var out: std.ArrayList(Limit) = .empty;
        for (ids.items, try p.commands(list.items, null, 5)) |id, result| {
            // One line, or a second for the models with their own limit.
            var lines = std.mem.tokenizeScalar(u8, result orelse continue, '\n');
            var others = false;
            while (lines.next()) |line| : (others = true)
                try out.append(p.arena, .{ .provider = id, .others = others, .used = std.fmt.parseInt(u8, std.mem.trim(u8, line, " "), 10) catch continue });
        }
        p.keep(path, Limits{ .at = p.now(), .limits = out.items });
        return out.items;
    }
};

pub fn run(gpa: Allocator, a: *auth.Auth, saved: *settings.Settings, role: settings.Role, parent: auth.Auth.Choice) !Outcome {
    var p: Picker = .{ .gpa = gpa, .arena = a.arena, .io = a.io, .env = a.env, .saved = saved, .store = &a.store, .parent = parent };
    // `why` is who judged the role, or without picks what went wrong.
    const picks, const why = try p.ranking(role);
    if (picks.len == 0) watch.send("nopick", why);
    if (picks.len == 0)
        return .{ .role = null, .note = try std.fmt.allocPrint(a.arena, "parent's model, {s}", .{why}) };
    const limits: []const Limit = if (picks.len == 1) &.{} else try p.limits();
    const at = available(picks, limits);
    watch.send("pick", .{ .index = at, .limits = limits });
    var result = role;
    result.model = picks[at].model;
    result.thinking_levels = thinking.decode(a.arena, picks[at].levels) catch null;
    // The parent's own endpoint isn't in the catalog when it's a custom one.
    result.provider = if (std.mem.eql(u8, picks[at].provider, "custom")) null else picks[at].provider;
    const by = if (why.len == 0) "" else try std.fmt.allocPrint(a.arena, " by {s}", .{why});
    const note = if (at == 0) try std.fmt.allocPrint(a.arena, "auto{s}", .{by}) else try std.fmt.allocPrint(a.arena, "auto{s}, {s} plan {d}% used", .{ by, picks[0].provider, usedOf(picks[0], limits) });
    return .{ .role = result, .note = note };
}

/// `--cinnamon-catalog`: every signed-in provider's models for the settings
/// panel, one `provider<TAB>model<TAB>levels` a line, levels being what the catalog published. Providers that listed none are
/// named on stderr.
pub fn printCatalog(gpa: Allocator, a: *auth.Auth, saved: *settings.Settings, out: *Io.Writer, err: *Io.Writer) !u8 {
    var parent = saved.choose(.{});
    if (parent.provider == null and parent.base_url == null) parent.provider = a.store.default_provider;
    var p: Picker = .{ .gpa = gpa, .arena = a.arena, .io = a.io, .env = a.env, .saved = saved, .store = &a.store, .parent = parent };
    const ids = try p.providers(.{ .name = "", .model = "auto" });
    if (ids.len == 0) try err.writeAll("Sign in to a provider first");
    p.stream = out;
    const all = try p.candidates(ids);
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
    const others = std.mem.eql(u8, pick.provider, antigravity.id) and antigravity.spendsOthers(pick.model);
    for (limits) |limit| if (limit.others == others and std.mem.eql(u8, limit.provider, pick.provider)) return limit.used;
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

/// The stand-in for a decision model: which side's words the text has more
/// of. A tie goes to strong, since a weak model on hard work costs more.
fn weigh(arena: Allocator, name: []const u8, text: []const u8, found: *std.ArrayList(Word)) !Kind {
    const light = [_][]const u8{
        "small",   "simple", "quick", "fast",   "speed",  "cheap",  "chore",     "routine",     "minor",  "lookup",
        "look",    "find",   "where", "search", "list",   "locate", "scout",     "explor",      "format", "lint",
        "rename",  "typo",   "tidy",  "bump",   "copy",   "commit", "summar",    "changelog",   "log",    "docstring",
        "comment", "run",    "fetch", "answer", "update", "label",  "translate", "boilerplate",
    };
    const strong = [_][]const u8{
        "bug",     "secur",  "review",    "audit",   "threat",  "vulnerab", "debug",    "race",   "concurren", "deadlock",
        "corrupt", "leak",   "architect", "design",  "plan",    "polish",   "complex",  "hard",   "tricky",    "difficult",
        "deep",    "depth",  "careful",   "correct", "reason",  "prove",    "algorit",  "invest", "research",  "root",
        "cause",   "migrat", "refactor",  "optimi",  "perform", "critical", "incident",
    };
    var balance: i32 = 0;
    for ([_][]const u8{ name, text }) |part| {
        var words = std.mem.tokenizeAny(u8, part, " \t\r\n,.;:!?()/-_\"'`");
        while (words.next()) |word| {
            for (light) |stem| if (std.ascii.startsWithIgnoreCase(word, stem)) {
                balance -= 1;
                try found.append(arena, .{ .word = watch.clip(word, 40), .strong = false });
                break;
            };
            // Worth more: "find real bugs" is about the bugs.
            for (strong) |stem| if (std.ascii.startsWithIgnoreCase(word, stem)) {
                balance += 2;
                try found.append(arena, .{ .word = watch.clip(word, 40), .strong = true });
                break;
            };
        }
    }
    return if (balance < 0) .light else .strong;
}

const Tier = enum { tiny, small, medium, large, premium };

/// How big a model its name says it is, or null for one that isn't for
/// conversation and tools. Vendors' own size words come first, then a
/// parameter count; a name with neither counts as medium.
fn tier(model: []const u8) ?Tier {
    const special = [_][]const u8{
        "embedding", "embed",      "embedqa", "rerank",    "reranker",   "reward",    "retriever", "image",      "imagen",   "video",
        "tts",       "audio",      "whisper", "speech",    "voice",      "realtime",  "live",      "transcribe", "guard",    "safety",
        "guardian",  "moderation", "vl",      "vision",    "omni",       "ocr",       "parse",     "search",     "detector", "pii",
        "gliner",    "gliner2",    "cosmos",  "starcoder", "starcoder2", "translate", "review",    "decision",   "decider",  "base",
    };
    const names = [_]struct { []const u8, Tier }{
        .{ "haiku", .small },   .{ "flash", .small },   .{ "mini", .small },     .{ "nano", .small },      .{ "lite", .small },
        .{ "small", .small },   .{ "luna", .small },    .{ "spark", .small },    .{ "lightning", .small }, .{ "instant", .small },
        .{ "sonnet", .medium }, .{ "sol", .medium },    .{ "terra", .medium },   .{ "medium", .medium },   .{ "plus", .medium },
        .{ "opus", .large },    .{ "astra", .large },   .{ "pro", .large },      .{ "max", .large },       .{ "ultra", .large },
        .{ "large", .large },   .{ "fable", .premium }, .{ "mythos", .premium },
    };
    var named: ?Tier = null;
    var sized: ?Tier = null;
    // The last segment, so a vendor called "nano-labs" says nothing.
    var words = std.mem.tokenizeAny(u8, model[if (std.mem.findScalarLast(u8, model, '/')) |i| i + 1 else 0..], "-_.: ");
    while (words.next()) |word| {
        for (special) |other| if (std.ascii.eqlIgnoreCase(word, other)) return null;
        // The smaller word wins: a "pro-mini" is a mini.
        for (names) |entry| if (std.ascii.eqlIgnoreCase(word, entry[0])) {
            named = if (named) |old| @fromBackingInt(@min(@backingInt(old), @backingInt(entry[1]))) else entry[1];
        };
        if (sized == null) if (billions(word)) |n| {
            sized = if (n <= 15) .tiny else if (n <= 40) .small else if (n <= 200) .medium else .large;
        };
    }
    if (sized == .tiny) return .tiny;
    return named orelse sized orelse .medium;
}

/// 120 for "120b" and 4 for "e4b". The "a3b" of a sparse model counts only
/// its active part, so it says little about how capable it is.
fn billions(word: []const u8) ?u32 {
    if (word.len < 2 or std.ascii.toLower(word[word.len - 1]) != 'b') return null;
    const digits = word[@intFromBool(std.ascii.toLower(word[0]) == 'e') .. word.len - 1];
    return std.fmt.parseInt(u32, digits, 10) catch null;
}

/// Release numbers as one comparable value: "opus-4-8" is 4008, "k3.1" 3001.
/// Dates and sizes aren't versions.
fn version(model: []const u8) u32 {
    var parts: [2]u32 = .{ 0, 0 };
    var count: usize = 0;
    var words = std.mem.tokenizeAny(u8, model[if (std.mem.findScalarLast(u8, model, '/')) |i| i + 1 else 0..], "-_.: ");
    while (words.next()) |word| {
        const start = if (count == 0) std.mem.findAny(u8, word, "0123456789") orelse continue else 0;
        const n = std.fmt.parseInt(u32, word[start..], 10) catch {
            if (count > 0) break;
            continue;
        };
        if (n >= 100) break;
        parts[count] = n;
        count += 1;
        if (count == parts.len) break;
    }
    return parts[0] * 1000 + parts[1];
}

const Scored = struct {
    pick: Pick,
    /// 0 is the size the work wants.
    misfit: u8,
    version: u32,
    /// On the endpoint, or the very model, the user is already running.
    home: bool,
    current: bool,
    /// Place among its own provider's models.
    place: usize = 0,

    fn within(_: void, a: Scored, b: Scored) bool {
        const order = std.mem.order(u8, a.pick.provider, b.pick.provider);
        if (order != .eq) return order == .lt;
        if (a.misfit != b.misfit) return a.misfit < b.misfit;
        // Versions of different vendors' models don't compare, so where a
        // provider carries several, the one known to work goes first.
        if (a.current != b.current) return a.current;
        if (a.version != b.version) return a.version > b.version;
        return a.pick.model.len < b.pick.model.len;
    }

    fn across(_: void, a: Scored, b: Scored) bool {
        if (a.place != b.place) return a.place < b.place;
        if (a.misfit != b.misfit) return a.misfit < b.misfit;
        if (a.home != b.home) return a.home;
        return false;
    }
};

/// Each provider's best comes before anyone's second best, so a spent plan
/// always has somewhere else to go.
fn rank(arena: Allocator, kind: Kind, all: []const Pick, parent: auth.Auth.Choice) ![]const Pick {
    var list: std.ArrayList(Scored) = .empty;
    for (all) |pick| {
        const size = tier(pick.model) orelse continue;
        const home = std.mem.eql(u8, pick.provider, parent.provider orelse "custom");
        const mixed = std.mem.findScalar(u8, pick.model, '/') != null;
        try list.append(arena, .{
            .pick = pick,
            .misfit = switch (kind) {
                .light => switch (size) {
                    .small => 0,
                    .medium => 1,
                    .large => 2,
                    .premium => 3,
                    .tiny => 4,
                },
                // The premium tier costs about double, so it's asked for by name.
                .strong => switch (size) {
                    .large => 0,
                    .premium => 1,
                    .medium => 2,
                    .small => 3,
                    .tiny => 4,
                },
            },
            .version = version(pick.model),
            .home = home,
            .current = home and mixed and std.mem.eql(u8, pick.model, parent.model orelse ""),
        });
    }
    std.mem.sort(Scored, list.items, {}, Scored.within);
    for (list.items, 0..) |*item, i| if (i > 0 and std.mem.eql(u8, item.pick.provider, list.items[i - 1].pick.provider)) {
        item.place = list.items[i - 1].place + 1;
    };
    std.mem.sort(Scored, list.items, {}, Scored.across);
    const picks = try arena.alloc(Pick, @min(list.items.len, max_picks));
    for (picks, list.items[0..picks.len]) |*pick, item| pick.* = item.pick;
    return picks;
}

/// `--cinnamon-limits ID`: the fullest window of a subscription, in percent.
pub fn printLimit(a: *auth.Auth, id: []const u8, out: *Io.Writer) !u8 {
    const def = auth.find(id) orelse return 2;
    if (def.kind == .antigravity) {
        const all = antigravity.limits(a.arena, a.io, 5);
        try out.print("{d}\n{d}\n", .{ antigravity.fullest(all, false) orelse return 1, antigravity.fullest(all, true) orelse 0 });
        try out.flush();
        return 0;
    }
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

test "a nearly spent plan gives way" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const picks = &[_]Pick{ .{ .provider = "claude", .model = "big" }, .{ .provider = "groq", .model = "openai/small" }, .{ .provider = "chatgpt", .model = "mid" } };
    try testing.expectEqual(0, available(picks, &.{.{ .provider = "claude", .used = 79 }}));
    try testing.expectEqual(1, available(picks, &.{.{ .provider = "claude", .used = 80 }}));
    try testing.expectEqual(1, available(picks[0..2], &.{ .{ .provider = "claude", .used = 99 }, .{ .provider = "groq", .used = 90 } }));

    // A spent Claude limit on Antigravity leaves its Gemini models open.
    const agy = &[_]Pick{ .{ .provider = "antigravity", .model = "claude-opus-5-5" }, .{ .provider = "antigravity", .model = "gemini-4-carbon" } };
    try testing.expectEqual(1, available(agy, &.{ .{ .provider = "antigravity", .used = 5 }, .{ .provider = "antigravity", .others = true, .used = 99 } }));
    try testing.expectEqual(0, available(agy, &.{ .{ .provider = "antigravity", .used = 99 }, .{ .provider = "antigravity", .others = true, .used = 5 } }));

    for ([_]struct { []const u8, ?u8 }{
        .{ "{\"five_hour\":{\"utilization\":12.5},\"seven_day\":{\"utilization\":83},\"seven_day_opus\":null}", 83 },
        .{ "{\"rate_limit\":{\"primary_window\":{\"used_percent\":41},\"secondary_window\":null}}", 41 },
        .{ "{\"five_hour\":null}", null },
        .{ "[]", null },
    }) |case| try testing.expectEqual(case[1], percentUsed(try std.json.parseFromSliceLeaky(std.json.Value, arena, case[0], .{})));
}

test "names rank models, and words judge a role when no decision model is up" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const all = [_]Pick{
        .{ .provider = "claude", .model = "claude-sonnet-5-6" },         .{ .provider = "claude", .model = "claude-opus-4-5-20251101" },
        .{ .provider = "claude", .model = "claude-opus-5-6" },           .{ .provider = "claude", .model = "claude-fable-5-2" },
        .{ .provider = "claude", .model = "claude-haiku-4-5-20251001" }, .{ .provider = "claude", .model = "claude-haiku-5-5" },
        .{ .provider = "chatgpt", .model = "gpt-6-astra" },              .{ .provider = "chatgpt", .model = "gpt-6.3-astra" },
        .{ .provider = "chatgpt", .model = "gpt-6-luna" },               .{ .provider = "chatgpt", .model = "codex-auto-review" },
        .{ .provider = "nvidia", .model = "nvidia/embed-qa-4" },         .{ .provider = "nvidia", .model = "google/gemma-3-4b-it" },
        .{ .provider = "nvidia", .model = "z-ai/glm-5.3-flash" },        .{ .provider = "nvidia", .model = "qwen/qwen4-35b-a3b" },
        .{ .provider = "nvidia", .model = "moonshotai/kimi-k3.1-pro" },
    };
    for ([_]struct { Kind, []const u8, []const u8, [3][]const u8 }{
        .{ .strong, "claude", "claude-sonnet-5-6", .{ "claude-opus-5-6", "gpt-6.3-astra", "moonshotai/kimi-k3.1-pro" } },
        .{ .light, "claude", "claude-opus-5-6", .{ "claude-haiku-5-5", "gpt-6-luna", "z-ai/glm-5.3-flash" } },
        .{ .light, "nvidia", "qwen/qwen4-35b-a3b", .{ "qwen/qwen4-35b-a3b", "gpt-6-luna", "claude-haiku-5-5" } },
    }) |case| {
        const picks = try rank(arena, case[0], &all, .{ .provider = case[1], .model = case[2] });
        try testing.expectEqual(max_picks, picks.len);
        for (case[3], picks[0..3]) |wanted, pick| try testing.expectEqualStrings(wanted, pick.model);
    }
    try testing.expect(tier("gpt-5.4-pro-mini") == .small and tier("gpt-oss:20b") == .small and tier("gpt-oss-120b") == .medium);
    try testing.expect(tier("grok-4.7") == .medium and tier("nemotron-3-nano-omni-30b") == null and tier("bolt-e4b") == .tiny);
    var found: std.ArrayList(Word) = .empty;
    try testing.expectEqual(4005, version("claude-opus-4-5-20251101"));
    try testing.expectEqual(3001, version("moonshotai/kimi-k3.1-pro"));
    try testing.expectEqual(4000, version("qwen4-35b-a3b"));

    for ([_][]const u8{ "small, well-specified edits and chores where speed matters", "finding where and how something works in the codebase, without changing files", "simple lookups", "rename variables and fix typos" }) |text|
        try testing.expectEqual(.light, try weigh(arena, "x", text, &found));
    for ([_][]const u8{ "building and polishing user interfaces: layout, styling, wording and accessibility", "in-depth review of code or a diff for real bugs, without changing files", "Finds real bugs", "plan large features", "something unheard of" }) |text|
        try testing.expectEqual(.strong, try weigh(arena, "x", text, &found));
}
