//! Token and cost limits for work nobody is watching: `-p`, `--json` and
//! `/goal`. One total covers a run and every subagent it starts.
//!
//! The total lives in a small file in /tmp, updated under a lock, because
//! subagents are separate processes that can run side by side, start in
//! another checkout, or outlive the script that launched them. It has
//! nothing to do with traces, so turning those off changes nothing here.
//! Children get the file's id in the environment. A child given a limit of
//! its own adds a second file rather than replacing the first, so the
//! smallest limit always holds. Whoever closes the file last removes it, and
//! the next run with a limit removes any a killed process left.
//!
//! The total is read before each request. What a request will use isn't
//! known until it ends, so each agent can go past the limit by the request
//! it has in flight.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const auth = @import("../provider/auth.zig");
const usage = @import("usage.zig");
const Goal = @import("../agent/goal.zig").Goal;
const interrupt = @import("interrupt.zig");
const Job = @import("../config/settings_job.zig").Job;
const platform = @import("platform");
const posix = platform.posix;
const linux = platform.linux;

pub const variable = "SAIREN_SPENDING";
/// What `cin -p` returns when a limit stopped it.
pub const exit_status = 3;
pub const none = std.math.maxInt(u64);

pub const prefix = "/tmp/sairen-spending.";
/// Where a sandbox shows its commands the totals of the run they're part of.
/// Only root can write there outside one.
pub const sandbox_prefix = "/run/sairen-spending.";
const max_nested = 4;
const price_wait_ms = 10_000;
const nano = 1e9;
/// The most an image counts for when its tokens have to be estimated.
const image_tokens = 1600;

/// Null means it wasn't given, so a saved value applies; `none` means none.
/// Cost is in billionths of a dollar.
pub const Cap = struct {
    tokens: ?u64 = null,
    cost: ?u64 = null,

    pub fn over(c: Cap, saved: Cap) Cap {
        return .{ .tokens = c.tokens orelse saved.tokens, .cost = c.cost orelse saved.cost };
    }

    pub fn set(c: Cap) bool {
        return (c.tokens orelse none) != none or (c.cost orelse none) != none;
    }
};

/// This launch's flags, which `/reload` hands to the next process.
pub var launch: Cap = .{};

/// `500000`, `500k`, `1.5m` or `none`.
pub fn parseTokens(text: []const u8) ?u64 {
    if (std.mem.eql(u8, text, "none")) return none;
    if (text.len == 0) return null;
    const scale: f64 = switch (text[text.len - 1]) {
        'k', 'K' => 1e3,
        'm', 'M' => 1e6,
        else => 1,
    };
    return amount(if (scale == 1) text else text[0 .. text.len - 1], scale);
}

/// Dollars, such as `2.50`, or `none`.
pub fn parseCost(text: []const u8) ?u64 {
    if (std.mem.eql(u8, text, "none")) return none;
    return amount(std.mem.cutPrefix(u8, text, "$") orelse text, nano);
}

fn amount(text: []const u8, scale: f64) ?u64 {
    // parseFloat also takes inf, hex and exponents.
    for (text) |c| if (!std.ascii.isDigit(c) and c != '.') return null;
    const value = @round((std.fmt.parseFloat(f64, text) catch return null) * scale);
    return if (value >= 1 and value <= 1e15) @intFromFloat(value) else null;
}

/// Dollars per token, however the model list that gave them spells it.
pub const Price = extern struct {
    prompt: f64 = 0,
    completion: f64 = 0,
    cache_read: f64 = 0,
    cache_write: f64 = 0,
    request: f64 = 0,

    /// Null unless both main prices are there. A router model lists -1,
    /// meaning that it depends, which isn't a price either.
    pub fn from(entry: std.json.Value) ?Price {
        if (entry != .object) return null;
        if (entry.object.get("pricing") == null) return opencode(entry);
        const listed = entry.object.get("pricing").?;
        const prompt = dollars(listed, "prompt") orelse return null;
        return .{
            .prompt = prompt,
            .completion = dollars(listed, "completion") orelse return null,
            .cache_read = dollars(listed, "input_cache_read") orelse prompt,
            .cache_write = dollars(listed, "input_cache_write") orelse prompt,
            .request = dollars(listed, "request") orelse 0,
        };
    }

    /// OpenCode lists dollars per million tokens under `cost.text`,
    /// and a cache write can carry a price per lifetime. This price
    /// only lets a cost limit start and stands in where a reply
    /// reported nothing, because a Go reply names its own list cost,
    /// peak hours and long context included.
    fn opencode(entry: std.json.Value) ?Price {
        const text = member(member(entry, "cost") orelse return null, "text") orelse return null;
        const input = member(text, "input") orelse return null;
        const prompt = perMillion(number(input, "price")) orelse return null;
        const cache = member(input, "cache");
        const written: ?f64 = if (cache) |c| switch (member(c, "write") orelse .null) {
            .integer, .float => number(c, "write"),
            // The shorter lifetime is the one a conversation pays for.
            .object => number(member(c, "write").?, "30m") orelse number(member(c, "write").?, "5m"),
            else => null,
        } else null;
        return .{
            .prompt = prompt,
            .completion = perMillion(number(member(text, "output") orelse return null, "price")) orelse return null,
            .cache_read = if (cache) |c| perMillion(number(c, "read")) orelse prompt else prompt,
            .cache_write = perMillion(written) orelse prompt,
        };
    }

    fn perMillion(value: ?f64) ?f64 {
        const dollars_ = value orelse return null;
        return if (dollars_ >= 0 and dollars_ < 100_000) dollars_ / 1_000_000 else null;
    }

    fn dollars(listed: std.json.Value, name: []const u8) ?f64 {
        const value = std.fmt.parseFloat(f64, auth.getString(listed, name) orelse return null) catch return null;
        return if (value >= 0 and value < 1) value else null;
    }

    fn of(p: Price, t: usage.Tokens) u64 {
        const read = t.cache_read orelse 0;
        const written = t.cache_write orelse 0;
        const fresh = (t.input orelse 0) -| read -| written;
        return nanos(p.request + p.prompt * float(fresh) + p.cache_read * float(read) +
            p.cache_write * float(written) + p.completion * float(t.output orelse 0)) orelse 0;
    }
};

fn float(n: u64) f64 {
    return @floatFromInt(n);
}

fn nanos(value: f64) ?u64 {
    return if (value >= 0 and value < 1e6) @intFromFloat(@round(value * nano)) else null;
}

/// The charge a gateway puts beside a reply's token counts. With the
/// user's own upstream key OpenRouter's `cost` is only its fee, and
/// OpenCode Go charges nothing inside its allowance, so its list cost
/// is the figure a limit can hold a run to — which is what OpenCode's
/// own documentation says to track.
pub fn reportedCost(value: ?std.json.Value) ?u64 {
    const v = value orelse return null;
    if (member(v, "opencode")) |opencode_| if (number(opencode_, "list_cost")) |listed| return nanos(listed);
    var total = number(v, "cost") orelse return null;
    if (v.object.get("is_byok")) |own| if (own == .bool and own.bool) {
        total += number(v.object.get("cost_details") orelse return null, "upstream_inference_cost") orelse return null;
    };
    return nanos(total);
}

fn member(v: std.json.Value, name: []const u8) ?std.json.Value {
    return if (v == .object) v.object.get(name) else null;
}

fn number(v: std.json.Value, name: []const u8) ?f64 {
    if (v != .object) return null;
    return switch (v.object.get(name) orelse return null) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        else => null,
    };
}

/// `--sairen-price`: one model's prices from its provider's list.
pub fn printPrice(out: *Io.Writer, models: std.json.Value, model: []const u8) !u8 {
    const p = Price.from(auth.modelEntry(models, model) orelse return 1) orelse return 1;
    try out.print("{d} {d} {d} {d} {d}\n", .{ p.prompt, p.completion, p.cache_read, p.cache_write, p.request });
    try out.flush();
    return 0;
}

/// In a child process, so that a stuck connection has a deadline.
fn lookUp(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, config: *const auth.Config) ?Price {
    // The providers whose lists have prices in a documented unit.
    if (!std.mem.eql(u8, config.id, "openrouter") and !std.mem.eql(u8, config.id, "opencode-go")) return null;
    const query = std.json.Stringify.valueAlloc(gpa, auth.WindowQuery.from(config.*), .{}) catch return null;
    defer gpa.free(query);
    var job = Job.start(gpa, io, env, &.{"--sairen-price"}) catch return null;
    defer job.deinit(gpa, io);
    job.answer(io, query) catch return null;
    const start = Io.Clock.awake.now(io);
    while (!interrupt.requested() and start.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < price_wait_ms) {
        const ok = (job.poll(gpa, io) catch return null) orelse {
            io.sleep(.fromMilliseconds(5), .awake) catch return null;
            continue;
        };
        if (!ok) return null;
        var words = std.mem.tokenizeAny(u8, job.output.items, " \n");
        var p: Price = undefined;
        inline for (@typeInfo(Price).@"struct".field_names) |name|
            @field(p, name) = std.fmt.parseFloat(f64, words.next() orelse return null) catch return null;
        return p;
    }
    return null;
}

const Record = extern struct {
    magic: u64 = 0x31646e6570736d63,
    max_tokens: u64,
    max_cost: u64,
    tokens: u64 = 0,
    cost: u64 = 0,
    /// Some counts are estimates, since the provider reported none.
    about_tokens: u64 = 0,
    about_cost: u64 = 0,
    /// Something was used that has no known price.
    unpriced: u64 = 0,
    /// The first model's price, so its subagents don't look it up again.
    price_key: u64 = 0,
    price: Price = .{},

    fn reached(r: *const Record) bool {
        return r.tokens >= r.max_tokens or r.cost >= r.max_cost;
    }
};

const Ledger = struct {
    id: [32]u8,
    file: Io.File,
    /// Made by this process, whose flags can raise it.
    ours: bool,

    fn path(buf: *[512]u8, id: []const u8) error{NameTooLong}![]const u8 {
        const dir = comptime std.mem.findScalarLast(u8, prefix, '/').? + 1;
        return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ if (platform.is_windows) platform.tempDir() else prefix[0..dir], prefix[dir..], id[0..32] }) catch error.NameTooLong;
    }

    /// Everyone who has the total open holds a shared lock saying so, and a
    /// file that can be locked exclusively is unused. The kernel lets go
    /// however a process ends. These are apart from the flock that guards
    /// updates.
    fn mark(file: Io.File, kind: enum { using, unused, done }) bool {
        // BSD kernels may weigh these against flock, and two processes would
        // then wait for each other. Leave the small file behind instead.
        if (platform.is_macos or platform.is_windows) return kind != .unused;
        const lock: linux.Flock = .{
            .type = switch (kind) {
                .using => linux.F.RDLCK,
                .unused => linux.F.WRLCK,
                .done => linux.F.UNLCK,
            },
            .whence = linux.SEEK.SET,
            .start = 0,
            .len = 0,
            .pid = 0,
            ._unused = {},
        };
        while (true) switch (linux.errno(linux.fcntl(platform.fdOfFile(file), if (kind == .using) linux.F.OFD_SETLKW else linux.F.OFD_SETLK, @intFromPtr(&lock)))) {
            .SUCCESS => return true,
            .INTR => continue,
            else => return false,
        };
    }

    /// Marks a file just opened as in use, unless it was removed meanwhile.
    fn hold(io: Io, file: Io.File) !void {
        if (!mark(file, .using)) return error.LockFailed;
        if ((try file.stat(io)).nlink == 0) return error.FileNotFound;
    }

    /// Removes totals whose processes were all killed or replaced.
    fn sweep(io: Io) void {
        const split = comptime std.mem.findScalarLast(u8, prefix, '/').?;
        var dir = Io.Dir.cwd().openDir(io, if (platform.is_windows) platform.tempDir() else prefix[0..split], .{ .iterate = true }) catch return;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch return) |entry| {
            const id = std.mem.cutPrefix(u8, entry.name, prefix[split + 1 ..]) orelse continue;
            if (!validId(id)) continue;
            const file = dir.openFile(io, entry.name, .{ .mode = .read_write, .follow_symlinks = false }) catch continue;
            defer file.close(io);
            if (mark(file, .unused)) dir.deleteFile(io, entry.name) catch {};
        }
    }

    fn validId(id: []const u8) bool {
        if (id.len != 32) return false;
        for (id) |c| if (!std.ascii.isHex(c)) return false;
        return true;
    }

    fn create(io: Io, cap: Cap) !Ledger {
        // Another run's sweep can take a new file before it's marked.
        for (0..8) |_| return createOnce(io, cap) catch |err| if (err == error.FileNotFound) continue else return err;
        return error.FileNotFound;
    }

    fn createOnce(io: Io, cap: Cap) !Ledger {
        var raw: [16]u8 = undefined;
        io.random(&raw);
        const id = std.fmt.bytesToHex(raw, .lower);
        var buf: [512]u8 = undefined;
        const file = try Io.Dir.cwd().createFile(io, try path(&buf, &id), .{
            .read = true,
            .exclusive = true,
            .permissions = @fromBackingInt(@as(posix.mode_t, 0o600)),
        });
        var l: Ledger = .{ .id = id, .file = file, .ours = true };
        errdefer l.close(io);
        try hold(io, file);
        const r: Record = .{ .max_tokens = cap.tokens orelse none, .max_cost = cap.cost orelse none };
        try file.writePositionalAll(io, std.mem.asBytes(&r), 0);
        return l;
    }

    fn open(io: Io, id: []const u8) !Ledger {
        if (!validId(id)) return error.BadId;
        const shared = sandbox_prefix.* ++ id[0..32].*;
        const cwd = Io.Dir.cwd();
        var buf: [512]u8 = undefined;
        // One that a sandbox shares can't be removed from in there.
        const file = cwd.openFile(io, &shared, .{ .mode = .read_write, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => try cwd.openFile(io, try path(&buf, id), .{ .mode = .read_write, .follow_symlinks = false }),
            else => |e| return e,
        };
        errdefer file.close(io);
        try hold(io, file);
        var l: Ledger = .{ .id = id[0..32].*, .file = file, .ours = false };
        _ = try l.read(io);
        return l;
    }

    fn close(l: *Ledger, io: Io) void {
        // Letting go first, so of two closing at once one is always last.
        var buf: [512]u8 = undefined;
        if (mark(l.file, .done) and mark(l.file, .unused)) Io.Dir.cwd().deleteFile(io, path(&buf, &l.id) catch unreachable) catch {};
        l.file.close(io);
    }

    fn load(l: Ledger, io: Io) !Record {
        var r: Record = undefined;
        if (try l.file.readPositionalAll(io, std.mem.asBytes(&r), 0) != @sizeOf(Record)) return error.BadRecord;
        if (r.magic != (Record{ .max_tokens = 0, .max_cost = 0 }).magic) return error.BadRecord;
        return r;
    }

    fn read(l: Ledger, io: Io) !Record {
        try l.file.lock(io, .shared);
        defer l.file.unlock(io);
        return l.load(io);
    }

    const Change = union(enum) {
        spend: struct { tokens: u64, about_tokens: bool = false, cost: ?u64 = null, about_cost: bool = false },
        price: struct { key: u64, price: Price },
        /// As much again, from here.
        grant: Cap,
    };

    fn update(l: Ledger, io: Io, change: Change) !void {
        try l.file.lock(io, .exclusive);
        defer l.file.unlock(io);
        var r = try l.load(io);
        switch (change) {
            .spend => |s| {
                r.tokens +|= s.tokens;
                r.cost +|= s.cost orelse 0;
                if (s.about_tokens) r.about_tokens = 1;
                if (s.about_cost) r.about_cost = 1;
                if (s.cost == null and s.tokens > 0) r.unpriced = 1;
            },
            .price => |p| {
                r.price_key = p.key;
                r.price = p.price;
            },
            .grant => |cap| {
                r.max_tokens = r.tokens +| (cap.tokens orelse none);
                r.max_cost = r.cost +| (cap.cost orelse none);
            },
        }
        try l.file.writePositionalAll(io, std.mem.asBytes(&r), 0);
    }
};

pub const Budget = struct {
    gpa: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    /// The run this process belongs to, and any limit it added itself.
    runs: [max_nested]Ledger = undefined,
    count: usize = 0,
    /// The current goal's, in a session. Ordinary turns don't use it.
    goal: ?Ledger = null,
    goal_cap: Cap = .{},
    in_goal: bool = false,
    /// A limit refused a request.
    stopped: bool = false,
    /// The total can't be kept, so nothing more may be spent.
    broken: ?[]const u8 = null,
    /// Prices looked up in this process. One slot isn't enough any more:
    /// a hedged request spends on two models in the same process, and
    /// pricing the fallback mustn't forget what the primary costs.
    prices: [4]?struct { key: u64, price: Price } = @splat(null),
    ids: [max_nested * 33 + 33]u8 = undefined,
    text: [480]u8 = undefined,

    /// What this process has to stay within, or null for no limit at all.
    /// `cap` already has the saved defaults in it unless this run belongs
    /// to another; `session` keeps it for goals.
    pub fn init(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, cap: Cap, session: bool) ?Budget {
        var b: Budget = .{ .gpa = gpa, .io = io, .env = env };
        if (cap.set()) Ledger.sweep(io);
        var ids = std.mem.tokenizeScalar(u8, inherited(env), ':');
        while (ids.next()) |id| {
            if (b.count == max_nested) {
                b.broken = "too many spending limits are nested";
                break;
            }
            b.runs[b.count] = Ledger.open(io, id) catch {
                b.broken = "the run that set this spending limit has ended, or its total can't be read. In a terminal it left open, unset " ++ variable ++ " first";
                break;
            };
            b.count += 1;
        }
        if (cap.set()) {
            if (session) b.goal_cap = cap else if (b.count == max_nested) {
                b.broken = "too many spending limits are nested";
            } else if (Ledger.create(io, cap)) |l| {
                b.runs[b.count] = l;
                b.count += 1;
            } else |_| b.broken = "a spending total couldn't be created in the temporary directory";
        }
        return if (b.count > 0 or b.broken != null or b.goal_cap.set()) b else null;
    }

    pub fn inherited(env: *const std.process.Environ.Map) []const u8 {
        return env.get(variable) orelse "";
    }

    pub fn deinit(b: *Budget) void {
        for (b.runs[0..b.count]) |*l| l.close(b.io);
        if (b.goal) |*l| l.close(b.io);
        b.* = undefined;
    }

    /// Before a turn. A new goal starts from nothing, and one the user
    /// resumes with nothing left gets as much again.
    pub fn enterGoal(b: *Budget, goal: *Goal) void {
        if (!b.goal_cap.set() or goal.state != .active or goal.following) return;
        b.in_goal = true;
        if (!goal.budgeted) {
            if (b.goal) |*l| l.close(b.io);
            b.goal = Ledger.create(b.io, b.goal_cap) catch null;
            goal.budgeted = b.goal != null;
        } else if (goal.resumed and b.goalSpent()) b.goal.?.update(b.io, .{ .grant = b.goal_cap }) catch {
            b.broken = "the goal's spending total can't be written";
        };
        goal.resumed = false;
        b.stopped = false;
    }

    fn goalSpent(b: *const Budget) bool {
        return (b.goal.?.read(b.io) catch return false).reached();
    }

    pub fn leaveGoal(b: *Budget) void {
        b.in_goal = false;
    }

    /// Whether requests are being counted now.
    pub fn active(b: *const Budget) bool {
        return b.count > 0 or b.in_goal or b.broken != null;
    }

    /// For the scripts this agent runs; empty without a limit.
    pub fn childIds(b: *Budget) []const u8 {
        var w: Io.Writer = .fixed(&b.ids);
        for (b.runs[0..b.count]) |l| w.print("{s}{s}", .{ if (w.end > 0) ":" else "", l.id }) catch unreachable;
        if (b.in_goal) if (b.goal) |l| w.print("{s}{s}", .{ if (w.end > 0) ":" else "", l.id }) catch unreachable;
        return w.buffered();
    }

    fn at(b: *Budget, i: usize) ?Ledger {
        return if (i < b.count) b.runs[i] else if (i == b.count and b.in_goal) b.goal else null;
    }

    /// True once there's nothing left, without explaining or stopping.
    pub fn spent(b: *Budget) bool {
        var i: usize = 0;
        while (b.at(i)) |l| : (i += 1) if ((l.read(b.io) catch return true).reached()) return true;
        return false;
    }

    /// Why the next request can't be sent, or null when it can.
    pub fn refusal(b: *Budget, config: ?*const auth.Config) ?[]const u8 {
        if (!b.active()) return null;
        if (b.broken) |why| return why;
        if (b.in_goal and b.goal == null) return "a spending total couldn't be created in the temporary directory";
        if (config) |c| if (std.mem.eql(u8, c.id, "muse-code") or std.mem.eql(u8, c.id, "antigravity"))
            return b.say("{s} sends its own requests, so cinnamon can't hold it to a spending limit. Use another provider.", .{c.id});
        var i: usize = 0;
        while (b.at(i)) |l| : (i += 1) {
            const r = l.read(b.io) catch return "the spending total can't be read";
            if (r.reached()) {
                b.stopped = true;
                return b.explain(&r, l.ours, i == b.count);
            }
            if (r.max_cost != none) if (config) |c| if (!b.priced(l, &r, c))
                return b.say("a cost limit needs the model's price, and cinnamon has none for {s}/{s}. Use a token limit instead: --limit-tokens N with --limit-cost none.", .{ c.id, c.model });
        }
        return null;
    }

    fn priced(b: *Budget, l: Ledger, r: *const Record, config: *const auth.Config) bool {
        const key = keyOf(config);
        if (b.priceOf(key) != null) return true;
        if (r.price_key == key) {
            b.keepPrice(key, r.price);
            return true;
        }
        const price = lookUp(b.gpa, b.io, b.env, config) orelse return false;
        b.keepPrice(key, price);
        if (r.price_key == 0) l.update(b.io, .{ .price = .{ .key = key, .price = price } }) catch {};
        return true;
    }

    fn priceOf(b: *const Budget, key: u64) ?Price {
        for (b.prices) |kept| if (kept) |p| if (p.key == key) return p.price;
        return null;
    }

    fn keepPrice(b: *Budget, key: u64, price: Price) void {
        for (&b.prices) |*slot| if (slot.* == null or slot.*.?.key == key) {
            slot.* = .{ .key = key, .price = price };
            return;
        };
        b.prices[0] = .{ .key = key, .price = price };
    }

    fn keyOf(config: *const auth.Config) u64 {
        var h: std.hash.Wyhash = .init(0);
        for ([_][]const u8{ config.id, config.endpoint, config.model }) |part| {
            h.update(part);
            h.update("\x00");
        }
        return h.final() | 1;
    }

    fn explain(b: *Budget, r: *const Record, ours: bool, goal: bool) []const u8 {
        const by_tokens = r.tokens >= r.max_tokens;
        var buf: [160]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        writeSpent(&w, r) catch unreachable;
        return b.say("{s} limit reached: this {s} used {s}. {s}", .{
            if (by_tokens) "token" else "cost",
            if (goal) "goal and its subagents" else "run and its subagents",
            w.buffered(),
            if (goal)
                "/goal resume allows as much again."
            else if (!ours)
                "No more model requests will be sent."
            else if (by_tokens)
                "Changed files are kept. To go on, run it again with a higher --limit-tokens."
            else
                "Changed files are kept. To go on, run it again with a higher --limit-cost.",
        });
    }

    fn say(b: *Budget, comptime fmt: []const u8, args: anytype) []const u8 {
        var w: Io.Writer = .fixed(&b.text);
        w.print(fmt, args) catch {}; // A long model name can be cut.
        return w.buffered();
    }

    /// `/goal` shows where it stands; empty without a limit.
    pub fn goalStatus(b: *Budget, goal: *const Goal) []const u8 {
        if (!goal.budgeted) return "";
        const r = (b.goal orelse return "").read(b.io) catch return "";
        var w: Io.Writer = .fixed(&b.text);
        w.writeAll("\nUsed ") catch unreachable;
        writeSpent(&w, &r) catch unreachable;
        return w.buffered();
    }

    /// Counts one request, and says what it counted so a caller can show
    /// the cost of a request it cancelled. See `measure` for the estimate
    /// a provider that reported nothing leaves behind.
    pub fn record(b: *Budget, config: *const auth.Config, reply: *const @import("../provider/provider.zig").Reply, sent: []const u8, whole: bool) Spent {
        var used = measure(config, reply, sent, whole);
        if (!b.active()) return used;
        const listed: ?u64 = if (b.priceOf(keyOf(config))) |p| p.of(used.counts) else null;
        // Zero is a charge only where the price is zero as well.
        const reported = if (used.cost) |n| if (n > 0 or (listed orelse 0) == 0) n else null else null;
        used.cost = reported orelse listed;
        used.about_cost = reported == null;
        b.spend(.{ .spend = .{ .tokens = used.tokens, .about_tokens = used.about, .cost = used.cost, .about_cost = used.about_cost } });
        return used;
    }

    /// An image's base64 is far longer than what it's charged as. In a tool's
    /// output or a prompt the quotes would be escaped, so only images match.
    fn estimate(body: []const u8) u64 {
        var bytes = body.len;
        for ([_][2][]const u8{ .{ "url\":\"data:", ";base64," }, .{ "\"source\":{\"type\":\"base64\",", "\"data\":\"" } }) |mark| {
            var end: usize = 0;
            while (std.mem.findPos(u8, body, end, mark[0])) |found| {
                const start = (std.mem.findPos(u8, body, found, mark[1]) orelse break) + mark[1].len;
                end = std.mem.findScalarPos(u8, body, start, '"') orelse body.len;
                bytes -= (end - start) -| image_tokens * 4;
            }
        }
        return (bytes + 3) / 4;
    }

    fn spend(b: *Budget, change: Ledger.Change) void {
        var i: usize = 0;
        while (b.at(i)) |l| : (i += 1) l.update(b.io, change) catch {
            b.broken = "the spending total can't be written";
        };
    }
};

/// What one request used, as far as anyone can tell. Cost is only what
/// the provider reported until a `Budget` prices it.
pub const Spent = struct {
    tokens: u64,
    about: bool,
    cost: ?u64 = null,
    about_cost: bool = true,
    counts: usage.Tokens = .{},
};

/// Where the provider reported nothing, or counts that can't be right,
/// four bytes make a token, since a limit that ignored the request would
/// be no limit; the result then says "about". A cancelled request counts
/// this way too, because its input really was sent and may be charged for.
pub fn measure(config: *const auth.Config, reply: *const @import("../provider/provider.zig").Reply, sent: []const u8, whole: bool) Spent {
    var t = reply.tokens;
    // A stream that finished already had this done, which adds the cache once.
    if (config.protocol == .anthropic and !whole) t.finish(true);
    const total = t.total orelse 0;
    var bytes = reply.text.items.len + reply.reasoning.items.len;
    for (reply.calls.items) |c| bytes += c.arguments.items.len;
    const seen = (bytes + 3) / 4;
    var input = @max(t.input orelse 0, (t.cache_read orelse 0) +| (t.cache_write orelse 0));
    var output = t.output orelse 0;
    var about = !whole;
    if (output == 0 or !whole) {
        // Input always costs something, so a total beyond it covers the rest.
        output = @max(output, seen, if (input > 0) total -| input else 0);
        about = about or (seen > 0 and total <= input) or (t.output == null and total == 0);
    }
    if (input == 0) {
        input = if (whole and total > output) total - output else Budget.estimate(sent);
        about = about or total <= output;
    }
    t.input = input;
    t.output = output;
    return .{ .tokens = @max(input +| output, total), .about = about, .cost = reply.cost, .about_cost = reply.cost == null, .counts = t };
}

/// A web search answered by a model reports tokens, but not a price.
pub fn recordSearch(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, t: usage.Tokens) void {
    var b = Budget.init(gpa, io, env, .{}, false) orelse return;
    defer b.deinit();
    b.spend(.{ .spend = .{ .tokens = @max(t.total orelse 0, (t.input orelse 0) +| (t.output orelse 0)) } });
}

/// "about 12,345 of 10,000 tokens and $0.0312 of $5.0000"
fn writeSpent(w: *Io.Writer, r: *const Record) !void {
    if (r.about_tokens != 0) try w.writeAll("about ");
    try grouped(w, r.tokens);
    if (r.max_tokens != none) {
        try w.writeAll(" of ");
        try grouped(w, r.max_tokens);
    }
    try w.writeAll(" tokens");
    if (r.max_cost == none) return;
    try w.print(" and {s}${d:.4} of ${d:.4}", .{ if (r.about_cost != 0) "about " else "", float(r.cost) / nano, float(r.max_cost) / nano });
    if (r.unpriced != 0) try w.writeAll(", not counting web searches");
}

fn grouped(w: *Io.Writer, n: u64) !void {
    var buf: [20]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable;
    for (text, 0..) |c, i| {
        if (i > 0 and (text.len - i) % 3 == 0) try w.writeByte(',');
        try w.writeByte(c);
    }
}

const testing = std.testing;

test "limits are amounts, not whatever parses" {
    try testing.expectEqual(500_000, parseTokens("500000").?);
    try testing.expectEqual(500_000, parseTokens("500k").?);
    try testing.expectEqual(1_500_000, parseTokens("1.5M").?);
    try testing.expectEqual(none, parseTokens("none").?);
    try testing.expectEqual(2_500_000_000, parseCost("2.50").?);
    try testing.expectEqual(10_000_000, parseCost("$0.01").?);
    for ([_][]const u8{ "", "0", "-1", "inf", "nan", "1e9", "0x10", "k", ".", "1..2", "99999999999999999" }) |bad| {
        try testing.expectEqual(null, parseTokens(bad));
        try testing.expectEqual(null, parseCost(bad));
    }
}

test "prices come only from a list that gives them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parse = std.json.parseFromSliceLeaky;
    const p = Price.from(try parse(std.json.Value, arena, "{\"pricing\":{\"prompt\":\"0.000003\",\"completion\":\"0.000015\",\"input_cache_read\":\"0.0000003\"}}", .{})).?;
    // 100 fresh, 900 cached, 10 out.
    try testing.expectEqual(300_000 + 270_000 + 150_000, p.of(.{ .input = 1000, .cache_read = 900, .output = 10 }));
    for ([_][]const u8{
        "{}",                                                      "{\"pricing\":{\"prompt\":\"0.1\"}}",
        "{\"pricing\":{\"prompt\":\"-1\",\"completion\":\"-1\"}}",
        // Numbers are dollars per million tokens in some other lists.
        "{\"pricing\":{\"prompt\":0.5,\"completion\":0.5}}",
    }) |text| try testing.expectEqual(null, Price.from(try parse(std.json.Value, arena, text, .{})));
    // OpenCode gives dollars per million, and a cache write can be
    // priced by lifetime.
    const go = Price.from(try parse(std.json.Value, arena, "{\"cost\":{\"text\":{\"input\":{\"price\":0.1,\"cache\":{\"read\":0.01,\"write\":{\"30m\":0.125,\"12h\":0.25}}},\"output\":{\"price\":0.5}}}}", .{})).?;
    try testing.expectEqual(10_000 + 9_000 + 1_250 + 5_000, go.of(.{ .input = 1010, .cache_read = 900, .cache_write = 10, .output = 10 }));
    for ([_][]const u8{
        "{\"cost\":{\"text\":{\"input\":{\"price\":0.1}}}}",
        "{\"cost\":{\"text\":{\"input\":{\"price\":-1},\"output\":{\"price\":0.5}}}}",
        "{\"cost\":{\"text\":{\"input\":{\"price\":\"0.1\"},\"output\":{\"price\":0.5}}}}",
    }) |text| try testing.expectEqual(null, Price.from(try parse(std.json.Value, arena, text, .{})));
    for ([_]struct { []const u8, ?u64 }{
        .{ "{\"cost\":0.25}", 250_000_000 },
        .{ "{\"cost\":0.01,\"is_byok\":true,\"cost_details\":{\"upstream_inference_cost\":0.2}}", 210_000_000 },
        .{ "{\"cost\":0.01,\"is_byok\":true}", null },
        // Inside the allowance Go charges nothing, and a limit held to
        // that figure would never stop a run.
        .{ "{\"cost\":0,\"opencode\":{\"billing_source\":\"go\",\"list_cost\":0.00412,\"allowance\":0.001}}", 4_120_000 },
        .{ "{\"cost\":0.00412,\"opencode\":{\"billing_source\":\"balance\",\"list_cost\":0.00412}}", 4_120_000 },
        .{ "{\"cost\":0,\"opencode\":{\"billing_source\":\"go\",\"list_cost\":0}}", 0 },
        .{ "{\"prompt_tokens\":5}", null },
        .{ "3", null },
    }) |case| try testing.expectEqual(case[1], reportedCost(try parse(std.json.Value, arena, case[0], .{})));
}

test "a child shares the total, can only add a smaller limit, and nothing is lost" {
    if (platform.is_windows) return error.SkipZigTest;
    const io = testing.io;
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expect(Budget.init(testing.allocator, io, &env, .{ .tokens = none }, false) == null);
    var root = Budget.init(testing.allocator, io, &env, .{ .tokens = 1000 }, false).?;
    defer root.deinit();
    try env.put(variable, root.childIds());

    var child = Budget.init(testing.allocator, io, &env, .{ .tokens = 1_000_000 }, false).?;
    defer child.deinit();
    try testing.expectEqual(2, child.count);
    // Separate opens, as separate processes have; tests/spending.py runs
    // them side by side.
    for (0..400) |_| recordSearch(testing.allocator, io, &env, .{ .total = 2 });
    try testing.expectEqual(800, (try root.runs[0].read(io)).tokens);
    try testing.expect(child.refusal(null) == null);
    child.spend(.{ .spend = .{ .tokens = 200 } });
    try testing.expect(std.mem.find(u8, child.refusal(null).?, "1,000 of 1,000 tokens") != null and child.stopped);
    try testing.expect(std.mem.find(u8, root.refusal(null).?, "higher --limit-tokens") != null);
}

test "an ended run's limit refuses rather than disappearing" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put(variable, "0123456789abcdef0123456789abcdef");
    for ([_][]const u8{ "0123456789abcdef0123456789abcdef", "../../etc/passwd" }) |id| {
        try env.put(variable, id);
        var b = Budget.init(testing.allocator, testing.io, &env, .{}, false).?;
        defer b.deinit();
        try testing.expect(std.mem.find(u8, b.refusal(null).?, "has ended") != null);
    }
}

test "a resumed goal gets as much again and a new one starts over" {
    if (platform.is_windows) return error.SkipZigTest;
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var b = Budget.init(testing.allocator, testing.io, &env, .{ .tokens = 100 }, true).?;
    defer b.deinit();
    var goal: Goal = .{ .gpa = testing.allocator };
    defer goal.deinit();
    b.enterGoal(&goal);
    try testing.expect(!b.active()); // an ordinary turn
    try goal.set(.goal, "ship it");
    b.enterGoal(&goal);
    b.spend(.{ .spend = .{ .tokens = 130 } });
    b.leaveGoal();
    // The turn before went over but finished; that isn't a resume.
    b.enterGoal(&goal);
    try testing.expect(std.mem.find(u8, b.refusal(null).?, "/goal resume") != null);
    b.leaveGoal();
    // One resume is enough, whether or not a request was refused first.
    goal.@"resume"();
    b.enterGoal(&goal);
    try testing.expect(b.refusal(null) == null);
    goal.@"resume"(); // Nothing is added while some is left.
    b.enterGoal(&goal);
    try testing.expectEqualStrings("\nUsed 130 of 230 tokens", b.goalStatus(&goal));
    try goal.set(.goal, "another");
    b.enterGoal(&goal);
    try testing.expectEqualStrings("\nUsed 0 of 100 tokens", b.goalStatus(&goal));
}

test "a total stays while anyone uses it and goes with the last" {
    if (platform.is_windows) return error.SkipZigTest;
    const io = testing.io;
    var first = try Ledger.create(io, .{ .tokens = 10 });
    var second = try Ledger.open(io, &first.id);
    var name_buf: [512]u8 = undefined;
    const name = try Ledger.path(&name_buf, &first.id);
    first.close(io);
    Ledger.sweep(io);
    try second.update(io, .{ .spend = .{ .tokens = 3 } });
    var third = try Ledger.open(io, &second.id);
    try testing.expectEqual(3, (try third.read(io)).tokens);
    third.close(io);
    try Io.Dir.cwd().access(io, name, .{});
    // As after a kill: closed by the kernel, without cleaning up.
    second.file.close(io);
    try Io.Dir.cwd().access(io, name, .{});
    Ledger.sweep(io);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, name, .{}));
}

test "an estimate counts text, not the length of an image" {
    const pixels: [40_000]u8 = @splat('A');
    inline for (.{ "{\"image_url\":{\"url\":\"data:image/png;base64,", "{\"image_url\":\"data:image/png;base64,", "{\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"" }) |head| {
        const n = Budget.estimate(head ++ pixels ++ "\"}" ++ head ++ pixels ++ "\"}");
        try testing.expect(n > 2 * image_tokens and n < 2 * image_tokens + 60);
    }
    // The same data as text is charged as text.
    try testing.expect(Budget.estimate("{\"content\":\"{\\\"url\\\":\\\"data:image/png;base64," ++ pixels ++ "\\\"}\"}") > 10_000);
}
