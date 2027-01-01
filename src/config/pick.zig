//! Chooses the model for a role that doesn't name one.
//!
//! Two questions, answered apart. What the work needs, light or strong,
//! comes from the role's own words: a decision model judges them when one is
//! configured (OpenCode Go jev-1.16 by default when signed in), and a word
//! list does otherwise. Which models
//! suit that comes from their names, since decision models don't know one
//! model from another. No language model is asked, so it costs no tokens.
//!
//! The ranking is kept, so only a role's first launch waits for the
//! catalogs. Plan usage changes by the minute and is applied at each launch.

const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const antigravity = @import("../provider/antigravity.zig");
const auth = @import("../provider/auth.zig");
const plans = @import("../provider/plans.zig");
const config_file = @import("config.zig");
const settings = @import("settings.zig");
const Job = @import("settings_job.zig").Job;
const Trace = @import("../core/trace.zig");
const watch = @import("../ui/watch.zig");
const thinking = @import("../provider/thinking.zig");

const ranking_ms = 24 * 60 * 60 * 1000;
const guessed_ms = 60 * 60 * 1000;
const partial_ms = 5 * 60 * 1000;
/// How long a kept catalog answers for the providers themselves. Asking
/// again costs a network round trip each, and seconds for the providers
/// that answer through their own command.
const catalog_fresh_ms = 10 * std.time.ms_per_min;
const max_picks = 6;
const max_cache_bytes = 1024 * 1024;
const max_catalog_bytes = 4 * 1024 * 1024;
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

const Picker = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    saved: *settings.Settings,
    store: *auth.Store,
    parent: auth.Auth.Choice,
    /// Where `--sairen-catalog` writes each provider's models as soon as
    /// that provider answers, and whose command is which.
    stream: ?*Io.Writer = null,
    stream_ids: []const []const u8 = &.{},
    /// How long `candidates` waits on the providers. The picker can be
    /// used from the kept catalog while it waits, so it waits longer.
    wait_s: i64 = 10,
    /// The catalog printer answers from the kept catalog (see
    /// `candidates`). A role pick leaves this off: which models a
    /// provider lists right now decides where work runs, and its own
    /// ranking is already kept.
    use_kept: bool = false,

    fn now(p: *const Picker) i64 {
        return Io.Clock.real.now(p.io).toMilliseconds();
    }

    /// Runs sairen commands side by side; one that fails or is still going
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
            var none: [0]posix.pollfd = .{};
            _ = posix.poll(&none, poll_ms) catch {};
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
        // For the picker, the last catalog answers first. A fresh one is
        // the whole answer; an older one fills the list while the
        // providers are asked, and a provider that stays silent this time
        // keeps its kept models instead of dropping out until it answers.
        const kept = if (p.use_kept) p.loadCatalog(ids) else null;
        if (kept) |catalog| {
            if (p.stream) |out| {
                for (catalog.picks) |pick| try out.print("{s}\t{s}\t{s}\n", .{ pick.provider, pick.model, pick.levels });
                try out.flush();
            }
            if (catalog.fresh) return catalog.picks;
        }
        const list = try p.arena.alloc([]const []const u8, ids.len);
        for (ids, list) |id, *args| args.* = if (std.mem.eql(u8, id, "custom"))
            try p.arena.dupe([]const u8, &.{ "models", "--sairen-levels", "--base-url", p.parent.base_url orelse "" })
        else
            try p.arena.dupe([]const u8, &.{ "models", "--sairen-levels", id });
        var out: std.ArrayList(Pick) = .empty;
        p.stream_ids = ids;
        for (ids, try p.commands(list, null, p.wait_s)) |id, result| {
            var lines = models(result orelse continue);
            while (lines.next()) |found| {
                try out.append(p.arena, .{ .provider = id, .model = found.model, .levels = found.levels });
            }
        }
        const all = if (kept) |catalog| try withCached(p.arena, out.items, catalog.picks, ids) else out.items;
        // Kept only on a real answer, so a run where nobody answered can't
        // make an old catalog look fresh.
        if (out.items.len > 0 and p.use_kept) p.saveCatalog(ids, all);
        return all;
    }

    const Catalog = struct { picks: []const Pick, fresh: bool };

    fn catalogPath(p: *Picker) ?[]const u8 {
        const dir = Trace.statePath(p.arena, p.env, "catalog") catch return null;
        return std.fmt.allocPrint(p.arena, "{s}/models.tsv", .{dir}) catch null;
    }

    /// Which answering context a kept catalog belongs to. A sign-in, an
    /// env key appearing or a different custom endpoint asks afresh.
    fn catalogKey(p: *Picker, ids: []const []const u8) !u64 {
        var words: std.ArrayList(u8) = .empty;
        for ([_][]const u8{ "1", p.parent.provider orelse "", p.parent.base_url orelse "" }) |text|
            try words.print(p.arena, "{s}\x00", .{text});
        for (ids) |id| try words.print(p.arena, "{s}\x00", .{id});
        return std.hash.Wyhash.hash(0, words.items);
    }

    fn loadCatalog(p: *Picker, ids: []const []const u8) ?Catalog {
        const path = p.catalogPath() orelse return null;
        const stat = Io.Dir.cwd().statFile(p.io, path, .{}) catch return null;
        const text = Io.Dir.cwd().readFileAlloc(p.io, path, p.arena, .limited(max_catalog_bytes)) catch return null;
        const key = p.catalogKey(ids) catch return null;
        const picks = (parseCatalog(p.arena, text, key, ids) catch return null) orelse return null;
        if (picks.len == 0) return null;
        const signed: ?i64 = if (Io.Dir.cwd().statFile(p.io, p.store.path, .{})) |s| s.mtime.toMilliseconds() else |_| null;
        return .{ .picks = picks, .fresh = catalogFresh(p.now(), stat.mtime.toMilliseconds(), signed) };
    }

    fn saveCatalog(p: *Picker, ids: []const []const u8, picks: []const Pick) void {
        const path = p.catalogPath() orelse return;
        const key = p.catalogKey(ids) catch return;
        const text = catalogText(p.arena, key, picks) catch return;
        config_file.save(p.io, path, text) catch {};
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
        if ((try p.commands(&.{&.{"--sairen-kind"}}, text, 5))[0]) |answer| {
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

    /// Only subscriptions are weighed: a key's spending cap isn't a plan.
    /// Go shares one allowance across its models, so a nearly spent one
    /// gives way exactly as Claude's does, key and all.
    fn limits(p: *Picker) ![]const Limit {
        var ids: std.ArrayList([]const u8) = .empty;
        for ([_][]const u8{ "claude", "chatgpt", antigravity.id, "opencode-go" }) |id| {
            const def = auth.find(id).?;
            const key = if (def.env_key) |name| if (p.env.get(name)) |value| value.len > 0 else false else false;
            if (key or p.store.get(id) != null) try ids.append(p.arena, id);
        }
        var out: std.ArrayList(Limit) = .empty;
        for (try plans.load(p.gpa, p.arena, p.io, p.env, ids.items)) |plan| {
            // An answer kept from before a failure may have reset since.
            if (!plan.fresh(p.now())) continue;
            for ([_]plans.Scope{ .all, .others }) |scope| if (plan.fullest(scope)) |used|
                try out.append(p.arena, .{ .provider = plan.provider, .others = scope == .others, .used = used });
        }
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

/// `--sairen-catalog`: every signed-in provider's models for the settings
/// panel, one `provider<TAB>model<TAB>levels` a line, levels being what the catalog published. Providers that listed none are
/// named on stderr. The kept catalog streams first (see `candidates`), so
/// a model can appear twice; readers keep the first line for it.
pub fn printCatalog(gpa: Allocator, a: *auth.Auth, saved: *settings.Settings, out: *Io.Writer, err: *Io.Writer) !u8 {
    var parent = saved.choose(.{});
    if (parent.provider == null and parent.base_url == null) parent.provider = a.store.default_provider;
    var p: Picker = .{ .gpa = gpa, .arena = a.arena, .io = a.io, .env = a.env, .saved = saved, .store = &a.store, .parent = parent, .wait_s = 20, .use_kept = true };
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

/// A kept catalog is fresh inside the window, and only while no sign-in
/// has landed since it was kept (the credential store is newer then).
fn catalogFresh(now_ms: i64, kept_ms: i64, signed_ms: ?i64) bool {
    const age = now_ms -| kept_ms;
    if (age < 0 or age >= catalog_fresh_ms) return false;
    if (signed_ms) |signed| if (signed > kept_ms) return false;
    return true;
}

/// The kept catalog as text. The first line names whose it is; the rest is
/// what `--sairen-catalog` prints.
fn catalogText(arena: Allocator, key: u64, picks: []const Pick) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "#catalog1\t{x}\n", .{key});
    for (picks) |pick| try out.print(arena, "{s}\t{s}\t{s}\n", .{ pick.provider, pick.model, pick.levels });
    return out.items;
}

/// A kept catalog's models, or null when it belongs to another context.
/// Lines for a provider nobody would ask now are left out.
fn parseCatalog(arena: Allocator, text: []const u8, key: u64, ids: []const []const u8) !?[]const Pick {
    var header: [40]u8 = undefined;
    const first = std.fmt.bufPrint(&header, "#catalog1\t{x}", .{key}) catch return null;
    const end = std.mem.findScalar(u8, text, '\n') orelse return null;
    if (!std.mem.eql(u8, text[0..end], first)) return null;
    var out: std.ArrayList(Pick) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text[end + 1 ..], '\n');
    while (lines.next()) |line| {
        const one = std.mem.findScalar(u8, line, '\t') orelse continue;
        const rest = line[one + 1 ..];
        const two = std.mem.findScalar(u8, rest, '\t') orelse rest.len;
        const model = rest[0..two];
        if (model.len == 0 or model.len > 200 or !settings.displayable(model)) continue;
        const provider = for (ids) |id| {
            if (std.mem.eql(u8, id, line[0..one])) break id;
        } else continue;
        try out.append(arena, .{ .provider = provider, .model = model, .levels = if (two < rest.len) rest[two + 1 ..] else "" });
    }
    return out.items;
}

/// Fresh answers replace a provider's kept models; a provider that listed
/// none this time keeps them.
fn withCached(arena: Allocator, fresh: []const Pick, kept: []const Pick, ids: []const []const u8) ![]const Pick {
    var out: std.ArrayList(Pick) = .empty;
    try out.appendSlice(arena, fresh);
    for (ids) |id| {
        for (fresh) |pick| {
            if (std.mem.eql(u8, pick.provider, id)) break;
        } else for (kept) |pick| {
            if (std.mem.eql(u8, pick.provider, id)) try out.append(arena, pick);
        }
    }
    return out.items;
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

test "a nearly spent plan gives way" {
    const testing = std.testing;
    const picks = &[_]Pick{ .{ .provider = "claude", .model = "big" }, .{ .provider = "groq", .model = "openai/small" }, .{ .provider = "chatgpt", .model = "mid" } };
    try testing.expectEqual(0, available(picks, &.{.{ .provider = "claude", .used = 79 }}));
    try testing.expectEqual(1, available(picks, &.{.{ .provider = "claude", .used = 80 }}));
    try testing.expectEqual(1, available(picks[0..2], &.{ .{ .provider = "claude", .used = 99 }, .{ .provider = "groq", .used = 90 } }));

    // A spent Claude limit on Antigravity leaves its Gemini models open.
    const agy = &[_]Pick{ .{ .provider = "antigravity", .model = "claude-opus-5-5" }, .{ .provider = "antigravity", .model = "gemini-4-carbon" } };
    try testing.expectEqual(1, available(agy, &.{ .{ .provider = "antigravity", .used = 5 }, .{ .provider = "antigravity", .others = true, .used = 99 } }));
    try testing.expectEqual(0, available(agy, &.{ .{ .provider = "antigravity", .used = 99 }, .{ .provider = "antigravity", .others = true, .used = 5 } }));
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

test "a kept catalog answers for its context and keeps silent providers listed" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ids = &[_][]const u8{ "groq", "nvidia" };
    const picks = &[_]Pick{ .{ .provider = "groq", .model = "g-1", .levels = "low,high" }, .{ .provider = "nvidia", .model = "n-1" } };
    const text = try catalogText(arena, 42, picks);
    const parsed = (try parseCatalog(arena, text, 42, ids)).?;
    try testing.expectEqual(2, parsed.len);
    try testing.expectEqualStrings("g-1", parsed[0].model);
    try testing.expectEqualStrings("low,high", parsed[0].levels);
    // Another context's catalog, and text that never was one, answer nothing.
    try testing.expect(try parseCatalog(arena, text, 43, ids) == null);
    try testing.expect(try parseCatalog(arena, "groq\tg-1\n", 42, ids) == null);
    // A provider nobody would ask now leaves with its models.
    try testing.expectEqual(1, (try parseCatalog(arena, text, 42, &.{"groq"})).?.len);
    // Fresh inside the window, stale outside it, and a sign-in since wins.
    try testing.expect(catalogFresh(1000, 999, null));
    try testing.expect(catalogFresh(1000, 999, 999));
    try testing.expect(!catalogFresh(1000, 999, 1000));
    try testing.expect(!catalogFresh(catalog_fresh_ms + 1, 0, null));
    try testing.expect(!catalogFresh(999, 1000, null));
    // An answering provider replaces its kept rows; a silent one keeps them.
    const all = try withCached(arena, &.{.{ .provider = "groq", .model = "g-2" }}, parsed, ids);
    try testing.expectEqual(2, all.len);
    try testing.expectEqualStrings("g-2", all[0].model);
    try testing.expectEqualStrings("n-1", all[1].model);
}
