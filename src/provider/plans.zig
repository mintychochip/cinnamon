//! What signed-in providers say is left of their plans, for `/usage` and
//! the automatic model picker.
//!
//! Each provider is asked in a child, side by side, so a silent one costs a
//! bounded wait. Answers are kept for a few minutes and shared by every
//! session; when a provider fails, its last answer stays, with its age.

const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const antigravity = @import("antigravity.zig");
const auth = @import("auth.zig");
const config_file = @import("../config/config.zig");
const interrupt = @import("../core/interrupt.zig");
const Job = @import("../config/settings_job.zig").Job;
const Trace = @import("../core/trace.zig");

const fresh_ms = 5 * std.time.ms_per_min;
/// A provider that just failed, perhaps with a rate limit, gets a rest.
const retry_ms = std.time.ms_per_min;
const agy_wait_s = 10;
const wait_ms = 11 * std.time.ms_per_s;
const poll_ms = 10;
const max_cache_bytes = 1024 * 1024;

/// `others` is the set Antigravity's non-Gemini models share; `some` covers
/// only particular models or features, so it says little about the plan.
pub const Scope = enum { all, others, some };

pub const Window = struct {
    group: []const u8 = "",
    name: []const u8,
    /// Percent used, rounded up so a nearly spent limit doesn't look open.
    used: u8,
    scope: Scope = .all,
    /// Unix seconds, or 0 when the provider doesn't say.
    resets_at: i64 = 0,
    /// The provider's own words, when it gives no time.
    refresh: []const u8 = "",
};

pub const Plan = struct {
    provider: []const u8,
    /// When `windows` and `note` were reported, in Unix milliseconds.
    at: i64 = 0,
    windows: []const Window = &.{},
    note: []const u8 = "",
    /// Why the latest try, at `tried`, gave nothing newer.
    problem: []const u8 = "",
    tried: i64 = 0,

    pub fn fresh(p: Plan, now: i64) bool {
        return within(now, p.at, fresh_ms);
    }

    pub fn fullest(p: Plan, scope: Scope) ?u8 {
        var most: ?u8 = null;
        for (p.windows) |w| if (w.scope == scope) {
            most = @max(most orelse 0, w.used);
        };
        return most;
    }
};

const Cache = struct { plans: []const Plan = &.{} };

fn within(now: i64, at: i64, ttl: i64) bool {
    return at > 0 and now >= at and now - at < ttl;
}

pub fn clock(io: Io) i64 {
    return Io.Clock.real.now(io).toMilliseconds();
}

/// The providers worth asking. `current` counts even without a credential
/// here, since Antigravity's client can hold its own.
pub fn signedIn(arena: Allocator, store: *auth.Store, env: *const std.process.Environ.Map, current: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "claude", "chatgpt", "copilot", antigravity.id, "opencode-go", "openrouter" }) |id| {
        const def = auth.find(id).?;
        const key = if (def.env_key) |name| if (env.get(name)) |value| value.len > 0 else false else false;
        if (key or std.mem.eql(u8, id, current) or store.get(id) != null) try out.append(arena, id);
    }
    return out.items;
}

/// Non-blocking plan loader so mid-turn `/usage` can show cached numbers
/// immediately and refresh stale providers without stalling the stream.
pub const Loader = struct {
    arena: std.heap.ArenaAllocator,
    file: ?[]const u8 = null,
    ids: []const []const u8 = &.{},
    plans: []Plan = &.{},
    jobs: []?Job = &.{},
    started: i64 = 0,
    done: bool = false,

    pub fn start(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, ids: []const []const u8) !Loader {
        var self: Loader = .{ .arena = .init(gpa) };
        errdefer self.deinit(gpa, io);
        const arena = self.arena.allocator();
        self.file = cachePath(arena, env);
        const kept = read(arena, io, self.file);
        const owned_ids = try arena.alloc([]const u8, ids.len);
        for (ids, owned_ids) |id, *slot| slot.* = try arena.dupe(u8, id);
        self.ids = owned_ids;
        self.plans = try arena.alloc(Plan, ids.len);
        self.jobs = try arena.alloc(?Job, ids.len);
        @memset(self.jobs, null);
        self.started = clock(io);
        var asked = false;
        for (owned_ids, self.plans, self.jobs) |id, *plan, *slot| {
            plan.* = for (kept.plans) |old| {
                if (std.mem.eql(u8, old.provider, id)) break old;
            } else .{ .provider = id };
            if (plan.fresh(self.started) or within(self.started, plan.tried, retry_ms)) continue;
            asked = true;
            plan.tried = self.started;
            slot.* = Job.start(gpa, io, env, &.{ "--sairen-plan", id }) catch {
                plan.problem = "couldn't be asked";
                continue;
            };
            slot.*.?.closeInput(io);
        }
        if (!asked) self.done = true;
        return self;
    }

    pub fn pendingFlags(self: *const Loader, arena: Allocator) ![]const bool {
        const flags = try arena.alloc(bool, self.jobs.len);
        for (self.jobs, flags) |slot, *flag| flag.* = slot != null;
        return flags;
    }

    /// Advances any finished jobs without blocking. Returns true when plan
    /// data changed or the loader completed.
    pub fn poll(self: *Loader, gpa: Allocator, io: Io) !bool {
        if (self.done) return false;
        const arena = self.arena.allocator();
        var changed = false;
        var waiting = false;
        for (self.jobs, self.plans) |*slot, *plan| if (slot.*) |*job| {
            const ok = (job.poll(gpa, io) catch false) orelse {
                waiting = true;
                continue;
            };
            changed = true;
            const text = try arena.dupe(u8, job.output.items);
            const told: ?Plan = if (ok) std.json.parseFromSliceLeaky(Plan, arena, text, .{ .ignore_unknown_fields = true }) catch null else null;
            if (told) |new| {
                if (new.problem.len > 0) plan.problem = new.problem else {
                    plan.* = new;
                    plan.at = clock(io);
                }
            } else plan.problem = "gave no usable answer";
            job.deinit(gpa, io);
            slot.* = null;
        };
        if (!waiting or clock(io) - self.started >= wait_ms) {
            self.finish(gpa, io);
            changed = true;
        }
        return changed;
    }

    fn finish(self: *Loader, gpa: Allocator, io: Io) void {
        for (self.jobs, self.plans) |*slot, *plan| if (slot.*) |*job| {
            plan.problem = "didn't answer in time";
            job.deinit(gpa, io);
            slot.* = null;
        };
        const arena = self.arena.allocator();
        // Read again, so what another session learned meanwhile isn't lost.
        const disk = read(arena, io, self.file).plans;
        var all: std.ArrayList(Plan) = .empty;
        for (self.plans) |plan| {
            all.append(arena, newerPlan(plan, disk)) catch return;
        }
        appendOthers(arena, &all, disk, self.ids) catch return;
        write(arena, io, self.file, all.items);
        self.done = true;
    }

    /// Blocks until every pending job finishes, times out, or is interrupted.
    pub fn wait(self: *Loader, gpa: Allocator, io: Io) !void {
        while (!self.done) {
            _ = try self.poll(gpa, io);
            if (self.done) break;
            // Stopping the wait says nothing about the provider: don't keep it.
            if (interrupt.requested()) break;
            var none: [0]posix.pollfd = .{};
            _ = posix.poll(&none, poll_ms) catch {};
        }
    }

    pub fn deinit(self: *Loader, gpa: Allocator, io: Io) void {
        for (self.jobs) |*slot| if (slot.*) |*job| {
            job.deinit(gpa, io);
            slot.* = null;
        };
        self.arena.deinit();
        self.* = undefined;
    }
};

/// One plan for each ID, from the cache where that's recent enough.
pub fn load(gpa: Allocator, arena: Allocator, io: Io, env: *const std.process.Environ.Map, ids: []const []const u8) ![]const Plan {
    var loader = try Loader.start(gpa, io, env, ids);
    defer loader.deinit(gpa, io);
    try loader.wait(gpa, io);
    const text = try std.json.Stringify.valueAlloc(arena, loader.plans, .{});
    return std.json.parseFromSliceLeaky([]const Plan, arena, text, .{});
}

/// Another account may have signed in, so the old one's numbers go.
pub fn forget(arena: Allocator, io: Io, env: *const std.process.Environ.Map, id: []const u8) void {
    const file = cachePath(arena, env);
    const kept = read(arena, io, file);
    if (kept.plans.len == 0) return;
    var all: std.ArrayList(Plan) = .empty;
    appendOthers(arena, &all, kept.plans, &.{id}) catch return;
    write(arena, io, file, all.items);
}

fn newerPlan(plan: Plan, disk: []const Plan) Plan {
    for (disk) |other| {
        if (std.mem.eql(u8, other.provider, plan.provider) and other.at > plan.at) return other;
    }
    return plan;
}

fn appendOthers(arena: Allocator, all: *std.ArrayList(Plan), plans: []const Plan, ids: []const []const u8) !void {
    for (plans) |plan| {
        for (ids) |id| {
            if (std.mem.eql(u8, id, plan.provider)) break;
        } else try all.append(arena, plan);
    }
}

fn cachePath(arena: Allocator, env: *const std.process.Environ.Map) ?[]const u8 {
    // Beside the picker's files: a role name can't contain a dot.
    const dir = Trace.statePath(arena, env, "picks") catch return null;
    return std.fmt.allocPrint(arena, "{s}/plan.usage.json", .{dir}) catch null;
}

fn read(arena: Allocator, io: Io, file: ?[]const u8) Cache {
    const text = Io.Dir.cwd().readFileAlloc(io, file orelse return .{}, arena, .limited(max_cache_bytes)) catch return .{};
    return std.json.parseFromSliceLeaky(Cache, arena, text, .{ .ignore_unknown_fields = true }) catch .{};
}

/// Only a cache, so failing to keep it isn't worth a word.
fn write(arena: Allocator, io: Io, file: ?[]const u8, plans: []const Plan) void {
    const text = std.json.Stringify.valueAlloc(arena, Cache{ .plans = plans }, .{}) catch return;
    config_file.save(io, file orelse return, text) catch {};
}

/// `--sairen-plan ID`: asks one provider and prints a `Plan` as JSON.
pub fn print(a: *auth.Auth, id: []const u8, out: *Io.Writer) !u8 {
    const def = auth.find(id) orelse return 2;
    var plan = ask(a, def) catch |err| switch (err) {
        error.Auth => Plan{ .provider = def.id, .problem = a.message },
        else => |e| return e,
    };
    if (plan.problem.len == 0 and plan.windows.len == 0 and plan.note.len == 0) plan.problem = "reported no limits";
    try std.json.Stringify.value(plan, .{}, out);
    try out.writeByte('\n');
    try out.flush();
    return 0;
}

fn ask(a: *auth.Auth, def: *const auth.Definition) !Plan {
    if (def.kind == .antigravity) {
        var windows: std.ArrayList(Window) = .empty;
        for (antigravity.limits(a.arena, a.io, agy_wait_s)) |limit| try windows.append(a.arena, .{
            .group = limit.group,
            .name = limit.name,
            .used = limit.used,
            .scope = if (limit.others) .others else .all,
            .resets_at = parseTime(limit.reset_time) orelse 0,
            .refresh = limit.refresh,
        });
        return .{ .provider = def.id, .windows = windows.items };
    }
    // The placeholder keeps a missing default model from mattering.
    const cfg = try a.resolveDefinition(def, "placeholder", null);
    // Go is a subscription behind a key, and OpenRouter reports the
    // key itself. Every other key has no plan to report.
    if (std.mem.eql(u8, def.id, "opencode-go"))
        return parse(a.arena, def, try a.fetchJson(try usageUrl(a.arena, cfg.base_url), .{ .headers = cfg.headers, .user_agent = cfg.user_agent }));
    if (def.kind != .openrouter and !cfg.oauth) return a.fail("reports limits only for an account sign-in", .{});
    var headers = cfg.headers;
    const url = switch (def.kind) {
        .claude => try std.fmt.allocPrint(a.arena, "{s}/api/oauth/usage", .{std.mem.cutSuffix(u8, cfg.base_url, "/v1") orelse cfg.base_url}),
        .chatgpt => try std.fmt.allocPrint(a.arena, "{s}/wham/usage", .{cfg.base_url}),
        .openrouter => try std.fmt.allocPrint(a.arena, "{s}/key", .{cfg.base_url}),
        .copilot => copilot: {
            // GitHub answers this one, to the token Copilot's came from.
            const credential = a.store.get(def.id) orelse return a.fail("not signed in", .{});
            const token = credential.refresh orelse return a.fail("the sign-in has no GitHub token", .{});
            headers = try a.arena.dupe(std.http.Header, &.{.{ .name = "Authorization", .value = try std.fmt.allocPrint(a.arena, "token {s}", .{token}) }});
            break :copilot "https://api.github.com/copilot_internal/user";
        },
        else => return a.fail("doesn't report plan limits", .{}),
    };
    return parse(a.arena, def, try a.fetchJson(url, .{ .headers = headers, .user_agent = cfg.user_agent }));
}

/// Go serves inference under `/inference/go/openai/v1` and its usage
/// beside the catalog, at `/inference/go/v1/usage`. A base someone
/// pointed at their own gateway keeps the usage beside itself, which
/// is where a gateway that forwards inference will have put it.
fn usageUrl(arena: Allocator, base: []const u8) ![]const u8 {
    if (std.mem.cutSuffix(u8, base, "/openai/v1")) |root|
        return std.fmt.allocPrint(arena, "{s}/v1/usage", .{root});
    return std.fmt.allocPrint(arena, "{s}/usage", .{base});
}

fn parse(arena: Allocator, def: *const auth.Definition, value: std.json.Value) !Plan {
    var windows: std.ArrayList(Window) = .empty;
    var note: []const u8 = "";
    switch (def.kind) {
        .claude => for ([_]struct { []const u8, []const u8, Scope }{
            .{ "five_hour", "5-hour", .all },
            .{ "seven_day", "Weekly", .all },
            .{ "seven_day_opus", "Weekly, Opus", .some },
            .{ "seven_day_sonnet", "Weekly, Sonnet", .some },
        }) |row| {
            const window = member(value, row[0]) orelse continue;
            try windows.append(arena, .{
                .name = row[1],
                .used = percent(number(window, "utilization") orelse continue),
                .scope = row[2],
                .resets_at = if (auth.getString(window, "resets_at")) |text| parseTime(text) orelse 0 else 0,
            });
        },
        .chatgpt => {
            if (member(value, "rate_limit")) |limit| try chatgptWindows(arena, &windows, limit, "", .all);
            if (member(value, "additional_rate_limits")) |more| if (more == .array) for (more.array.items) |item| {
                const limit = member(item, "rate_limit") orelse continue;
                try chatgptWindows(arena, &windows, limit, auth.getString(item, "limit_name") orelse "Other", .some);
            };
            if (auth.getString(value, "plan_type")) |kind| note = try std.fmt.allocPrint(arena, "{s} plan", .{kind});
        },
        .copilot => {
            const reset = if (auth.getString(value, "quota_reset_date")) |text| parseTime(text) orelse 0 else 0;
            if (member(value, "quota_snapshots")) |quotas| for ([_][2][]const u8{
                .{ "premium_interactions", "Premium requests" },
                .{ "chat", "Chat" },
            }) |row| {
                const quota = member(quotas, row[0]) orelse continue;
                if (member(quota, "unlimited")) |u| if (u == .bool and u.bool) continue;
                try windows.append(arena, .{ .name = row[1], .used = percent(100 - (number(quota, "percent_remaining") orelse continue)), .resets_at = reset });
            };
            if (auth.getString(value, "copilot_plan")) |kind| note = try std.fmt.allocPrint(arena, "{s} plan", .{kind});
        },
        .openrouter => if (member(value, "data")) |data| {
            if (number(data, "limit")) |limit| if (number(data, "limit_remaining")) |left| if (limit > 0)
                try windows.append(arena, .{ .name = "Key limit", .used = percent(100 - left / limit * 100) });
            if (number(data, "usage")) |spent| note = if (number(data, "usage_monthly")) |month|
                try std.fmt.allocPrint(arena, "${d:.2} this month, ${d:.2} in all", .{ month, spent })
            else
                try std.fmt.allocPrint(arena, "${d:.2} spent", .{spent});
        },
        // One allowance across every Go model, metered over five hours,
        // a week and the billing month.
        else => if (std.mem.eql(u8, def.id, "opencode-go")) {
            if (member(value, "usage")) |usage| for ([_][2][]const u8{
                .{ "rolling", "5-hour" },
                .{ "weekly", "Weekly" },
                .{ "monthly", "Monthly" },
            }) |row| {
                const window = member(usage, row[0]) orelse continue;
                try windows.append(arena, .{
                    .name = row[1],
                    .used = percent(number(window, "percent") orelse continue),
                    .resets_at = if (auth.getString(window, "resetsAt")) |text| parseTime(text) orelse 0 else 0,
                });
            };
        },
    }
    return .{ .provider = def.id, .windows = windows.items, .note = note };
}

fn chatgptWindows(arena: Allocator, windows: *std.ArrayList(Window), limit: std.json.Value, group: []const u8, scope: Scope) !void {
    for ([_][]const u8{ "primary_window", "secondary_window" }) |key| {
        const window = member(limit, key) orelse continue;
        const hours: u64 = @intFromFloat(std.math.clamp((number(window, "limit_window_seconds") orelse 0) / std.time.s_per_hour, 0, 1e6));
        try windows.append(arena, .{
            .group = group,
            .name = if (hours == 0) "Limit" else if (hours == 7 * 24) "Weekly" else if (hours % 24 == 0)
                try std.fmt.allocPrint(arena, "{d}-day", .{hours / 24})
            else
                try std.fmt.allocPrint(arena, "{d}-hour", .{hours}),
            .used = percent(number(window, "used_percent") orelse continue),
            .scope = scope,
            .resets_at = @intFromFloat(std.math.clamp(number(window, "reset_at") orelse 0, 0, 1e12)),
        });
    }
}

fn member(value: std.json.Value, key: []const u8) ?std.json.Value {
    return if (value == .object) value.object.get(key) else null;
}

fn number(value: std.json.Value, key: []const u8) ?f64 {
    return switch (member(value, key) orelse return null) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        else => null,
    };
}

fn percent(used: f64) u8 {
    return @intFromFloat(@ceil(std.math.clamp(used, 0, 100)));
}

/// Unix seconds for "2026-02-08", alone or followed by "T04:59:59", any
/// fraction, and "Z" or an offset.
fn parseTime(text: []const u8) ?i64 {
    if (text.len < 10 or text[4] != '-' or text[7] != '-') return null;
    const year = digits(text[0..4]) orelse return null;
    const month = digits(text[5..7]) orelse return null;
    const day = digits(text[8..10]) orelse return null;
    if (month < 1 or month > 12 or day < 1 or day > 31) return null;
    // Counting years from March puts the leap day last.
    const y = if (month <= 2) year - 1 else year;
    const m = if (month <= 2) month + 9 else month - 3;
    const days = 365 * y + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400) + @divFloor(153 * m + 2, 5) + day - 1 - 719468;
    var at = days * std.time.s_per_day;
    if (text.len < 19) return at;
    at += (digits(text[11..13]) orelse return null) * 3600 + (digits(text[14..16]) orelse return null) * 60 + (digits(text[17..19]) orelse return null);
    const zone = std.mem.findAny(u8, text[19..], "+-") orelse return at;
    const offset = text[19 + zone ..];
    if (offset.len < 6) return at;
    const ahead = (digits(offset[1..3]) orelse return null) * 3600 + (digits(offset[4..6]) orelse return null) * 60;
    return if (offset[0] == '+') at - ahead else at + ahead;
}

fn digits(text: []const u8) ?i64 {
    for (text) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(i64, text, 10) catch null;
}

test "each provider's report becomes windows" {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { id: []const u8, json: []const u8, count: usize, fullest: ?u8, name: []const u8 = "", resets_at: i64 = 0, note: []const u8 = "" }{
        .{ .id = "claude", .count = 3, .fullest = 83, .name = "5-hour", .resets_at = 1770526799, .json =
        \\{"five_hour":{"utilization":12.5,"resets_at":"2026-02-08T04:59:59.943648+00:00"},"seven_day":{"utilization":83},"seven_day_opus":{"utilization":99},"seven_day_sonnet":null}
        },
        .{ .id = "claude", .count = 0, .fullest = null, .json = "{\"five_hour\":null}" },
        .{ .id = "claude", .count = 0, .fullest = null, .json = "[]" },
        .{ .id = "chatgpt", .count = 2, .fullest = 41, .name = "5-hour", .resets_at = 1770526799, .note = "pro plan", .json =
        \\{"plan_type":"pro","rate_limit":{"primary_window":{"used_percent":41,"limit_window_seconds":18000,"reset_at":1770526799},"secondary_window":null},"additional_rate_limits":[{"limit_name":"Spark","rate_limit":{"primary_window":{"used_percent":90,"limit_window_seconds":604800}}}]}
        },
        .{ .id = "copilot", .count = 1, .fullest = 26, .name = "Premium requests", .resets_at = 1772323200, .note = "individual plan", .json =
        \\{"copilot_plan":"individual","quota_reset_date":"2026-03-01","quota_snapshots":{"premium_interactions":{"percent_remaining":74.5,"unlimited":false},"chat":{"percent_remaining":100,"unlimited":true}}}
        },
        .{ .id = "openrouter", .count = 1, .fullest = 25, .name = "Key limit", .note = "$1.50 this month, $2.50 in all", .json =
        \\{"data":{"limit":10,"limit_remaining":7.5,"usage":2.5,"usage_monthly":1.5}}
        },
        .{ .id = "openrouter", .count = 0, .fullest = null, .note = "$2.50 spent", .json = "{\"data\":{\"limit\":null,\"limit_remaining\":null,\"usage\":2.5}}" },
        .{ .id = "opencode-go", .count = 3, .fullest = 100, .name = "5-hour", .resets_at = 1795273200, .json =
        \\{"usage":{"rolling":{"status":"ok","percent":30,"resetsAt":"2026-11-21T15:00:00.000Z"},"weekly":{"status":"rate-limited","percent":100,"resetsAt":"2026-11-23T00:00:00.000Z"},"monthly":{"status":"ok","percent":50,"resetsAt":"2026-12-01T00:00:00.000Z"}}}
        },
        .{ .id = "opencode-go", .count = 0, .fullest = null, .json = "{\"usage\":{}}" },
    }) |case| {
        const plan = try parse(arena, auth.find(case.id).?, try std.json.parseFromSliceLeaky(std.json.Value, arena, case.json, .{}));
        try t.expectEqual(case.count, plan.windows.len);
        try t.expectEqual(case.fullest, plan.fullest(.all));
        try t.expectEqualStrings(case.note, plan.note);
        if (case.count > 0) {
            try t.expectEqualStrings(case.name, plan.windows[0].name);
            try t.expectEqual(case.resets_at, plan.windows[0].resets_at);
        }
    }
    try t.expectEqualStrings("https://opencode.ai/inference/go/v1/usage", try usageUrl(arena, auth.find("opencode-go").?.base_url));
    try t.expectEqualStrings("http://127.0.0.1:9/v1/usage", try usageUrl(arena, "http://127.0.0.1:9/v1"));
    try t.expectEqual(@as(?i64, 0), parseTime("1970-01-01T01:00:00+01:00"));
    try t.expectEqual(@as(?i64, null), parseTime("tomorrow, at the latest"));
}

test "newerPlan preserves fresher cached data from another session" {
    const t = std.testing;
    const stale: Plan = .{ .provider = "claude", .at = 100, .problem = "HTTP 429" };
    const fresh: Plan = .{ .provider = "claude", .at = 500, .windows = &.{.{ .name = "5-hour", .used = 20 }} };
    const other: Plan = .{ .provider = "opencode-go", .at = 999 };
    const merged = newerPlan(stale, &.{ other, fresh });
    try t.expectEqual(@as(i64, 500), merged.at);
    try t.expectEqual(@as(usize, 0), merged.problem.len);
    try t.expectEqual(@as(i64, 500), newerPlan(fresh, &.{ other, stale }).at);
}
