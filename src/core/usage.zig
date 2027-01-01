//! Provider-reported token counts and the `cmn usage` report.
//!
//! Input includes cache reads and writes, and output includes reasoning
//! where the provider reports those subsets. A missing count stays null:
//! it isn't evidence that a request used zero tokens.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("json.zig");
const tui = @import("tui");
const plans = @import("../provider/plans.zig");

/// Transcript colours travel through the captured text as a shift-out byte
/// and a palette letter. `spans` turns them into styles; the shell and JSON
/// reports never write them. Names from disk can't, since `clean` drops
/// control bytes.
const ink_byte = 0x0e;
const plain_ink = "\x0ez";
const dim_ink = "\x0ey";
const title_ink = "\x0ex";
const bold_ink = "\x0ew";
const input_ink = "\x0eh";
const cache_ink = "\x0ei";
const output_ink = "\x0ej";

/// Fixed 256-colour entries: distinct hues whatever the theme does to the
/// basic sixteen, and no need for truecolor.
const part_colors = [_]tui.Color{ tui.colors.accent, tui.colors.heading, tui.colors.path, tui.colors.chart_green, tui.colors.queued, tui.colors.chart_orange, tui.colors.chart_red };
const free_ink = "\x0ek";

fn partInk(i: usize) [2]u8 {
    return .{ ink_byte, 'a' + @as(u8, @intCast(i)) };
}

fn inkStyle(c: u8) tui.Style {
    return switch (c) {
        'a'...'g' => .{ .fg = part_colors[c - 'a'] },
        'h' => .{ .fg = tui.colors.input_tokens },
        'i' => .{ .fg = tui.colors.cache_tokens },
        'j' => .{ .fg = tui.colors.output_tokens },
        'k' => .{ .fg = tui.colors.free_context },
        'w' => .{ .bold = true },
        'x' => .{ .fg = tui.colors.heading, .bold = true },
        'y' => .{ .dim = true },
        else => .{},
    };
}

/// Splits a captured transcript report into styled spans over its text.
pub fn spans(arena: Allocator, text: []const u8) ![]const tui.Span {
    var out: std.ArrayList(tui.Span) = .empty;
    var style: tui.Style = .{};
    var rest = text;
    while (std.mem.findScalar(u8, rest, ink_byte)) |at| {
        if (at > 0) try out.append(arena, .{ .text = rest[0..at], .style = style });
        if (at + 1 >= rest.len) return out.items;
        style = inkStyle(rest[at + 1]);
        rest = rest[at + 2 ..];
    }
    if (rest.len > 0) try out.append(arena, .{ .text = rest, .style = style });
    return out.items;
}

pub const Tokens = struct {
    input: ?u64 = null,
    cache_read: ?u64 = null,
    cache_write: ?u64 = null,
    output: ?u64 = null,
    reasoning: ?u64 = null,
    total: ?u64 = null,

    /// Merges one cumulative usage object. Streams may repeat or revise
    /// counts, so present fields replace older values rather than adding
    /// to them; malformed fields don't erase a valid earlier count.
    pub fn update(t: *Tokens, value: ?std.json.Value) void {
        const v = value orelse return;
        if (v != .object) return;
        const o = v.object;
        if (first(o, &.{ "input_tokens", "prompt_tokens" })) |n| t.input = n;
        if (nested(o, &.{ "input_tokens_details", "prompt_tokens_details" }, &.{ "cached_tokens", "cache_read_tokens" }) orelse
            first(o, &.{ "cache_read_input_tokens", "prompt_cache_hit_tokens", "cached_input_tokens", "cached_tokens" })) |n| t.cache_read = n;
        if (nested(o, &.{ "input_tokens_details", "prompt_tokens_details" }, &.{ "cache_write_tokens", "cache_creation_tokens" }) orelse
            first(o, &.{ "cache_creation_input_tokens", "cache_write_input_tokens", "cache_creation_tokens", "cache_write_tokens" })) |n| t.cache_write = n;
        if (first(o, &.{ "output_tokens", "completion_tokens" })) |n| t.output = n;
        if (nested(o, &.{ "output_tokens_details", "completion_tokens_details" }, &.{"reasoning_tokens"}) orelse
            first(o, &.{"reasoning_tokens"})) |n| t.reasoning = n;
        if (first(o, &.{"total_tokens"})) |n| t.total = n;
        // OpenCode also names the tokens it billed for, which is where
        // a translated model's cache and reasoning counts turn up when
        // the ordinary fields don't carry them. Its input excludes the
        // cache, unlike chat completions, so the cache joins it here.
        const billed = if (o.get("opencode")) |opencode|
            if (opencode == .object) opencode.object.get("tokens") else null
        else
            null;
        if (billed) |tokens| if (tokens == .object) {
            const b = tokens.object;
            if (t.cache_read == null) t.cache_read = first(b, &.{"cache_read"});
            if (t.cache_write == null) if (first(b, &.{"cache_write_5m"}) != null or first(b, &.{"cache_write_1h"}) != null) {
                t.cache_write = (first(b, &.{"cache_write_5m"}) orelse 0) +| (first(b, &.{"cache_write_1h"}) orelse 0);
            };
            if (t.input == null) if (first(b, &.{"input"})) |n| {
                t.input = n +| (t.cache_read orelse 0) +| (t.cache_write orelse 0);
            };
            if (t.output == null) t.output = first(b, &.{"output"});
            if (t.reasoning == null) t.reasoning = first(b, &.{"reasoning"});
        };
    }

    /// Anthropic reports uncached input separately from its cache counts,
    /// unlike chat completions and Responses. Call once, after the stream
    /// has completed, to put all three protocols on the same footing.
    pub fn finish(t: *Tokens, anthropic: bool) void {
        if (anthropic and t.input != null)
            t.input = t.input.? +| (t.cache_read orelse 0) +| (t.cache_write orelse 0);
        if ((anthropic or t.total == null) and t.input != null and t.output != null)
            t.total = t.input.? +| t.output.?;
    }

    fn values(t: Tokens) [6]?u64 {
        return .{ t.input, t.cache_read, t.cache_write, t.output, t.reasoning, t.total };
    }
};

fn count(value: ?std.json.Value) ?u64 {
    return switch (value orelse return null) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        .number_string => |s| std.fmt.parseInt(u64, s, 10) catch null,
        else => null,
    };
}

fn first(o: std.json.ObjectMap, names: []const []const u8) ?u64 {
    for (names) |name| if (count(o.get(name))) |n| return n;
    return null;
}

fn nested(o: std.json.ObjectMap, parents: []const []const u8, names: []const []const u8) ?u64 {
    for (parents) |parent| {
        const value = o.get(parent) orelse continue;
        if (value == .object) if (first(value.object, names)) |n| return n;
    }
    return null;
}

const field_names = [_][]const u8{ "input", "cache_read", "cache_write", "output", "reasoning", "total" };
const headers = [_][]const u8{ "requests", "input", "cache read", "cache write", "output", "reasoning", "total" };
const max_record = 1024 * 1024;
const day_ms = 24 * 60 * 60 * 1000;

const Aggregate = struct {
    requests: u64 = 0,
    unreported: u64 = 0,
    tokens: [6]u128 = @splat(0),
    reported: [6]u64 = @splat(0),

    fn add(a: *Aggregate, tokens: Tokens) void {
        a.requests += 1;
        var any = false;
        for (tokens.values(), 0..) |value, i| if (value) |n| {
            any = true;
            a.tokens[i] += n;
            a.reported[i] += 1;
        };
        if (!any) a.unreported += 1;
    }

    fn incomplete(a: *const Aggregate) bool {
        for (a.reported) |n| if (n < a.requests) return true;
        return false;
    }
};

const Model = struct {
    provider: []const u8,
    model: []const u8,
    /// Modes bill differently, so each gets its own row, and a level
    /// is worth comparing against the one below it.
    mode: []const u8,
    thinking: []const u8,
    served: []const u8,
    all: Aggregate = .{},

    fn label(m: *const Model, arena: Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.print(arena, "{s}/{s}", .{ m.provider, m.model });
        var parts: std.ArrayList([]const u8) = .empty;
        if (m.mode.len > 0) try parts.append(arena, m.mode);
        if (m.thinking.len > 0) try parts.append(arena, try std.fmt.allocPrint(arena, "{s} thinking", .{m.thinking}));
        if (m.served.len > 0) try parts.append(arena, try std.fmt.allocPrint(arena, "served {s}", .{m.served}));
        if (parts.items.len > 0) {
            try out.appendSlice(arena, " [");
            for (parts.items, 0..) |part, i| {
                if (i > 0) try out.appendSlice(arena, ", ");
                try out.appendSlice(arena, part);
            }
            try out.append(arena, ']');
        }
        return clean(arena, out.items);
    }
};

const Record = struct {
    version: u64 = 0,
    timestamp_ms: i64 = 0,
    provider: []const u8 = "",
    model: []const u8 = "",
    mode: []const u8 = "",
    thinking: []const u8 = "",
    served: []const u8 = "",
    tokens: Tokens = .{},
};

const Report = struct {
    last_day: Aggregate = .{},
    last_week: Aggregate = .{},
    all: Aggregate = .{},
    /// Fourteen rolling 24-hour periods, oldest first. The rightmost ends
    /// now; calling these calendar days would lie about the timezone.
    days: [14]Aggregate = @splat(.{}),
    models: std.ArrayList(Model) = .empty,
    skipped: u64 = 0,
    unreadable: u64 = 0,

    fn add(r: *Report, arena: Allocator, now: i64, record: Record) !void {
        r.all.add(record.tokens);
        if (record.timestamp_ms >= now - 7 * day_ms) r.last_week.add(record.tokens);
        if (record.timestamp_ms >= now - day_ms) r.last_day.add(record.tokens);
        if (dayIndex(now, record.timestamp_ms)) |i| r.days[i].add(record.tokens);
        for (r.models.items) |*m| {
            if (std.mem.eql(u8, m.provider, record.provider) and std.mem.eql(u8, m.model, record.model) and
                std.mem.eql(u8, m.mode, record.mode) and std.mem.eql(u8, m.thinking, record.thinking) and std.mem.eql(u8, m.served, record.served))
            {
                m.all.add(record.tokens);
                return;
            }
        }
        try r.models.append(arena, .{
            .provider = try arena.dupe(u8, record.provider),
            .model = try arena.dupe(u8, record.model),
            .mode = try arena.dupe(u8, record.mode),
            .thinking = try arena.dupe(u8, record.thinking),
            .served = try arena.dupe(u8, record.served),
        });
        r.models.items[r.models.items.len - 1].all.add(record.tokens);
    }
};

fn dayIndex(now: i64, timestamp: i64) ?usize {
    const age = now - timestamp;
    if (age <= 0) return 13;
    if (age > 14 * day_ms) return null;
    return 13 - @as(usize, @intCast(@divTrunc(age - 1, day_ms)));
}

pub const Format = union(enum) { text, json, transcript: usize };

/// Reads only the small usage log, never credentials or tool traces, so the
/// command works offline and a broken auth file can't hide the report.
pub fn run(gpa: Allocator, arena: Allocator, io: Io, out: *Io.Writer, err: *Io.Writer, path: []const u8, format: Format) !u8 {
    return runInner(gpa, arena, io, out, err, path, format, null);
}

/// Like `run` with `.json`, also embedding provider plan limits.
pub fn runJsonWithPlans(gpa: Allocator, arena: Allocator, io: Io, out: *Io.Writer, err: *Io.Writer, path: []const u8, extra_plans: []const plans.Plan) !u8 {
    return runInner(gpa, arena, io, out, err, path, .json, extra_plans);
}

fn runInner(gpa: Allocator, arena: Allocator, io: Io, out: *Io.Writer, err: *Io.Writer, path: []const u8, format: Format, extra_plans: ?[]const plans.Plan) !u8 {
    const indent = if (std.meta.activeTag(format) == .transcript) "  " else "";
    var report: Report = .{};
    const now = Io.Clock.real.now(io).toMilliseconds();
    if (Io.Dir.openDirAbsolute(io, path, .{ .iterate = true })) |dir| {
        defer dir.close(io);
        readDir(gpa, arena, io, dir, now, &report) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => {
                try err.print("{s}cinnamon: usage history couldn't be read ({t}): {s}\n", .{ indent, e, path });
                try err.flush();
                return 1;
            },
        };
    } else |e| switch (e) {
        error.FileNotFound => {},
        else => {
            try err.print("{s}cinnamon: usage history couldn't be read ({t}): {s}\n", .{ indent, e, path });
            try err.flush();
            return 1;
        },
    }

    std.mem.sort(Model, report.models.items, {}, modelLess);
    switch (format) {
        .text => try writeText(arena, out, path, &report),
        .json => try writeJson(out, now, &report, extra_plans),
        .transcript => |width| try writeTranscript(arena, out, path, &report, width),
    }
    try out.flush();
    return 0;
}

fn modelLess(_: void, a: Model, b: Model) bool {
    if (a.all.tokens[5] != b.all.tokens[5]) return a.all.tokens[5] > b.all.tokens[5];
    if (!std.mem.eql(u8, a.provider, b.provider)) return std.mem.lessThan(u8, a.provider, b.provider);
    if (!std.mem.eql(u8, a.model, b.model)) return std.mem.lessThan(u8, a.model, b.model);
    if (!std.mem.eql(u8, a.mode, b.mode)) return std.mem.lessThan(u8, a.mode, b.mode);
    if (!std.mem.eql(u8, a.thinking, b.thinking)) return std.mem.lessThan(u8, a.thinking, b.thinking);
    return std.mem.lessThan(u8, a.served, b.served);
}

fn readDir(gpa: Allocator, arena: Allocator, io: Io, dir: Io.Dir, now: i64, report: *Report) !void {
    var line: Io.Writer.Allocating = .init(gpa);
    defer line.deinit();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
        if (entry.kind != .file and entry.kind != .unknown) continue;
        const file = dir.openFile(io, entry.name, .{}) catch {
            report.unreadable += 1;
            continue;
        };
        defer file.close(io);
        var buf: [8192]u8 = undefined;
        var reader = file.readerStreaming(io, &buf);
        while (true) {
            line.writer.end = 0;
            _ = reader.interface.streamDelimiterLimit(&line.writer, '\n', .limited(max_record)) catch |e| switch (e) {
                error.StreamTooLong => {
                    report.skipped += 1;
                    _ = reader.interface.discardDelimiterInclusive('\n') catch |d| switch (d) {
                        error.EndOfStream => break,
                        else => {
                            report.unreadable += 1;
                            break;
                        },
                    };
                    continue;
                },
                error.WriteFailed => return error.OutOfMemory,
                else => {
                    report.unreadable += 1;
                    break;
                },
            };
            const delimited = reader.interface.seek < reader.interface.end;
            if (delimited) reader.interface.toss(1);
            const text = std.mem.trim(u8, line.writer.buffered(), " \t\r");
            if (text.len > 0) {
                _ = scratch.reset(.retain_capacity);
                // A live agent can be mid-line when usage runs. Skip that
                // partial record, and say so in the report, rather than
                // refusing to show everything that is complete.
                const record = std.json.parseFromSliceLeaky(Record, scratch.allocator(), text, .{
                    .ignore_unknown_fields = true,
                }) catch {
                    report.skipped += 1;
                    if (!delimited) break;
                    continue;
                };
                if (record.version != 1 or record.timestamp_ms <= 0 or record.provider.len == 0 or record.model.len == 0) {
                    report.skipped += 1;
                } else try report.add(arena, now, record);
            }
            if (!delimited) break;
        }
    }
}

const Row = struct { label: []const u8, all: *const Aggregate };

fn writeText(arena: Allocator, w: *Io.Writer, path: []const u8, report: *const Report) !void {
    if (report.all.requests == 0) {
        try w.writeAll(
            \\No usage recorded yet.
            \\
            \\cinnamon records provider-reported token counts after completed model
            \\responses. Complete a model response first; earlier work isn't
            \\backfilled, and
            \\CINNAMON_TRACE=0 or trace off in settings disables recording.
            \\
        );
        try notes(arena, w, path, report, false);
        return;
    }

    try w.writeAll("Token usage recorded by cinnamon\n\n");
    try table(arena, w, "", &.{
        .{ .label = "last 24 hours", .all = &report.last_day },
        .{ .label = "last 7 days", .all = &report.last_week },
        .{ .label = "all time", .all = &report.all },
    });

    const rows = try arena.alloc(Row, report.models.items.len);
    for (report.models.items, rows) |*m, *row| row.* = .{
        .label = try m.label(arena),
        .all = &m.all,
    };
    try w.writeAll("\nBy provider and model, all time\n\n");
    try table(arena, w, "provider/model", rows);
    try w.writeByte('\n');
    try notes(arena, w, path, report, true);
}

/// The transcript gets the shape of recent use first, then the exact model
/// figures the shell table would spread past the conversation measure.
fn writeTranscript(arena: Allocator, w: *Io.Writer, path: []const u8, report: *const Report, width: usize) !void {
    // Ink marks only: the transcript canvas wraps this report and
    // deliberately doesn't parse ANSI.
    try w.writeAll(title_ink ++ "  Token usage" ++ plain_ink ++ "\n");
    if (report.all.requests == 0) {
        try w.writeAll(
            \\
            \\  No usage recorded yet. Complete a model response first;
            \\  earlier work isn't backfilled, and turning tracing off
            \\  disables recording.
            \\
        );
    } else {
        try w.print("\n  " ++ bold_ink ++ "{s}" ++ plain_ink ++ " last 24h · " ++ bold_ink ++ "{s}" ++ plain_ink ++ " last 7d · " ++ bold_ink ++ "{s}" ++ plain_ink ++ " all time · {s} request{s}\n\n", .{
            try figure(arena, &report.last_day, 5),
            try figure(arena, &report.last_week, 5),
            try figure(arena, &report.all, 5),
            try commas(arena, report.all.requests),
            if (report.all.requests == 1) "" else "s",
        });
        try w.writeAll("  " ++ input_ink ++ "▆▆" ++ plain_ink ++ " uncached input  " ++ cache_ink ++ "▆▆" ++ plain_ink ++ " cache read  " ++ output_ink ++ "▆▆" ++ plain_ink ++ " output\n\n");
        try chart(arena, w, report, width);
        try w.writeAll(title_ink ++ "\n  By provider and model, all time\n" ++ plain_ink);
        try w.writeByte('\n');
        var max: u128 = 0;
        for (report.models.items) |m| max = @max(max, m.all.tokens[5]);
        for (report.models.items, 0..) |*m, i| {
            if (i > 0) try w.writeByte('\n');
            const label = try m.label(arena);
            try transcriptModel(arena, w, label, &m.all, max, width);
        }
        try w.writeAll(dim_ink ++ "\n  Cache sits inside input; reasoning inside output.\n");
        if (report.all.incomplete())
            try w.writeAll("  + means a count wasn't reported for every request.\n");
        if (report.all.unreported > 0)
            try w.print("  {d} of {d} requests reported no token counts.\n", .{ report.all.unreported, report.all.requests });
    }
    try w.writeAll(dim_ink);
    if (report.skipped > 0)
        try w.print("  Skipped {d} incomplete or malformed record(s).\n", .{report.skipped});
    if (report.unreadable > 0)
        try w.print("  Couldn't read {d} usage file(s).\n", .{report.unreadable});
    try w.print("  Local history, not remaining provider quota:\n  {s}\n" ++ plain_ink, .{try clean(arena, path)});
}

/// What the next request would carry, in bytes of content by source.
/// JSON framing is left out; the token total accounts for it by scale.
pub const Context = struct {
    pub const Part = enum { system, project, tools, user, assistant, calls, results };
    const labels = [_][]const u8{ "System prompt", "AGENTS.md", "Tool definitions", "User messages", "Replies", "Tool calls", "Tool results" };

    bytes: [labels.len]u64 = @splat(0),
    /// Scaled from the last reported input count, or null before one.
    tokens: ?u64 = null,
    /// The model's limit, where the provider lists one.
    window: ?u64 = null,

    pub fn add(c: *Context, part: Part, n: usize) void {
        c.bytes[@backingInt(part)] += n;
    }
};

const grid_rows = 10;
const legend_cols = 33;
const tile = "▆▆";

/// Whole squares for each part and, last, for free space. Everything
/// present keeps at least one; the largest entry absorbs the rounding.
fn squares(weights: [8]u64, cells: usize) [8]usize {
    var sum: u128 = 0;
    for (weights) |n| sum += n;
    var out: [8]usize = @splat(0);
    if (sum == 0) return out;
    var used: usize = 0;
    var largest: usize = 0;
    for (weights, 0..) |n, i| {
        if (n == 0) continue;
        out[i] = @max(1, @as(usize, @intCast(@as(u128, n) * cells / sum)));
        used += out[i];
        if (n > weights[largest]) largest = i;
    }
    // Too few squares to give everything one: later parts lose theirs.
    var i = weights.len;
    while (used > cells) {
        i -= 1;
        const drop = @min(out[i] -| @intFromBool(i == largest), used - cells);
        out[i] -= drop;
        used -= drop;
    }
    out[largest] = out[largest] + cells - used;
    return out;
}

/// `/context` for a session agy runs: its own count, since what fills the
/// window isn't ours to see.
pub fn writeAgy(arena: Allocator, w: *Io.Writer, used: u64, window: ?u64) !void {
    try w.writeAll(title_ink ++ "  Context window" ++ plain_ink);
    if (used == 0)
        try w.writeAll("  reported after the next reply\n")
    else if (window) |whole|
        try w.print("  {s} of {s} tokens · {s} used\n", .{ try compact(arena, used), try compact(arena, whole), try percent(arena, used, @max(1, whole)) })
    else
        try w.print("  {s} tokens used\n", .{try compact(arena, used)});
    try w.writeAll(dim_ink ++ "  Antigravity manages it and doesn't say what fills it.\n" ++ plain_ink);
}

const meter_cells = 10;

/// What providers say is left of their plans, for `/usage`.
pub fn writePlans(arena: Allocator, w: *Io.Writer, list: []const plans.Plan, now_ms: i64) !void {
    return writePlansInner(arena, w, list, now_ms, true, null);
}

/// Like `writePlans`, also marking providers whose refresh is still in flight.
pub fn writePlansLive(arena: Allocator, w: *Io.Writer, list: []const plans.Plan, now_ms: i64, pending: ?[]const bool) !void {
    return writePlansInner(arena, w, list, now_ms, true, pending);
}

/// Plain-text plan limits for `cmn usage --plans` (no transcript ink bytes).
pub fn writePlansText(arena: Allocator, w: *Io.Writer, list: []const plans.Plan, now_ms: i64) !void {
    return writePlansInner(arena, w, list, now_ms, false, null);
}

fn writePlansInner(arena: Allocator, w: *Io.Writer, list: []const plans.Plan, now_ms: i64, styled: bool, pending: ?[]const bool) !void {
    const pad: []const u8 = if (styled) "  " else "";
    const title_on = if (styled) title_ink else "";
    const bold_on = if (styled) bold_ink else "";
    const dim_on = if (styled) dim_ink else "";
    const off = if (styled) plain_ink else "";
    try w.print("{s}{s}Plan limits{s}\n", .{ title_on, pad, off });
    if (list.len == 0)
        try w.print("{s}{s}No provider you're signed in to reports any.{s}\n", .{ dim_on, pad, off });
    for (list, 0..) |plan, i| {
        const is_pending = if (pending) |flags| i < flags.len and flags[i] else false;
        const def = @import("../provider/auth.zig").find(plan.provider);
        try w.print("\n{s}{s}{s}{s}", .{ pad, bold_on, if (def) |d| d.name else try clean(arena, plan.provider), off });
        if (plan.note.len > 0) try w.print(" · {s}", .{try clean(arena, plan.note)});
        if (plan.at > 0 and now_ms - plan.at >= std.time.ms_per_min) {
            try w.print("{s} · checked {s} ago{s}{s}", .{ dim_on, try duration(arena, @divFloor(now_ms - plan.at, 1000)), if (is_pending) " · refreshing…" else "", off });
        } else if (plan.at > 0) {
            try w.print("{s} · cached{s}{s}", .{ dim_on, if (is_pending) " · refreshing…" else "", off });
        } else if (is_pending) {
            try w.print("{s} · checking…{s}", .{ dim_on, off });
        }
        try w.writeByte('\n');
        var group: []const u8 = "";
        for (plan.windows) |window| {
            if (!std.mem.eql(u8, group, window.group)) {
                group = window.group;
                try w.print("{s}  {s}\n", .{ pad, try clean(arena, group) });
            }
            const name = try clean(arena, window.name);
            const remaining = 100 - @min(100, window.used);
            const full = (@as(usize, remaining) * meter_cells + 50) / 100;
            try w.print("{s}  {s}", .{ pad, name });
            try w.splatByteAll(' ', 18 -| name.len);
            if (styled) {
                try w.writeAll(if (remaining <= 20) output_ink else cache_ink);
                try w.splatBytesAll("▆", full);
                try w.writeAll(free_ink);
                try w.splatBytesAll("▆", meter_cells - full);
                try w.writeAll(plain_ink);
            } else {
                try w.splatBytesAll("#", full);
                try w.splatBytesAll("-", meter_cells - full);
            }
            try right(w, try std.fmt.allocPrint(arena, "{d}%", .{remaining}), 5);
            try w.print(" left{s}", .{dim_on});
            const until = window.resets_at - @divFloor(now_ms, 1000);
            if (window.resets_at > 0 and until <= 0)
                try w.writeAll(" · has reset since")
            else if (window.resets_at > 0)
                try w.print(" · resets in {s}", .{try duration(arena, until)})
            else if (window.refresh.len > 0)
                try w.print(" · refreshes in {s}", .{try clean(arena, window.refresh)});
            try w.print("{s}\n", .{off});
        }
        if (!is_pending and plan.problem.len > 0)
            try w.print("{s}{s}  Couldn't check: {s}{s}\n", .{ dim_on, pad, try clean(arena, plan.problem), off });
    }
    try w.writeByte('\n');
}

/// "2d 3h", "3h 12m" or "5m", never less than a minute.
fn duration(arena: Allocator, seconds: i64) ![]const u8 {
    const minutes: u64 = @intCast(@max(1, @divFloor(seconds, 60)));
    if (minutes < 60) return std.fmt.allocPrint(arena, "{d}m", .{minutes});
    if (minutes < 24 * 60) return std.fmt.allocPrint(arena, "{d}h {d}m", .{ minutes / 60, minutes % 60 });
    return std.fmt.allocPrint(arena, "{d}d {d}h", .{ minutes / (24 * 60), minutes / 60 % 24 });
}

test "plans show what's left, when it resets and what failed" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const now = 1_000_000_000;
    var out: Io.Writer.Allocating = .init(arena);
    try writePlans(arena, &out.writer, &.{
        .{ .provider = "claude", .at = now - 7 * std.time.ms_per_min, .problem = "HTTP 429", .windows = &.{
            .{ .name = "5-hour", .used = 12, .resets_at = 1_000_000 + 3 * 3600 + 720 },
            .{ .name = "A name longer than its column", .used = 100, .resets_at = 5 },
        } },
        .{ .provider = "antigravity", .at = now, .windows = &.{.{ .group = "Gemini", .name = "Weekly", .used = 60, .refresh = "3 days" }} },
    }, now);
    var text: std.ArrayList(u8) = .empty;
    for (try spans(arena, out.written())) |part| try text.appendSlice(arena, part.text);
    for ([_][]const u8{
        "Claude Pro/Max · checked 7m ago",
        "88% left · resets in 3h 12m",
        "0% left · has reset since",
        "Couldn't check: HTTP 429",
        "Antigravity (Google plan) · cached",
        "    Gemini\n",
        "40% left · refreshes in 3 days",
    }) |wanted| try std.testing.expect(std.mem.find(u8, text.items, wanted) != null);
}

test "live plans show checking and refreshing status without premature errors" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const now = 1_000_000_000;
    var out: Io.Writer.Allocating = .init(arena);
    try writePlansLive(arena, &out.writer, &.{
        .{ .provider = "claude", .at = now - 10 * std.time.ms_per_min, .problem = "HTTP 429", .windows = &.{
            .{ .name = "5-hour", .used = 20 },
        } },
        .{ .provider = "opencode-go", .at = 0, .problem = "didn't answer in time" },
    }, now, &.{ true, true });
    var text: std.ArrayList(u8) = .empty;
    for (try spans(arena, out.written())) |part| try text.appendSlice(arena, part.text);
    try std.testing.expect(std.mem.find(u8, text.items, "Claude Pro/Max · checked 10m ago · refreshing…") != null);
    try std.testing.expect(std.mem.find(u8, text.items, "80% left") != null);
    try std.testing.expect(std.mem.find(u8, text.items, "OpenCode Go · checking…") != null);
    try std.testing.expect(std.mem.find(u8, text.items, "Couldn't check:") == null);
}

/// The live conversation, for `/context`: the context window as one grid of
/// equal squares beside its legend. Providers count the whole request,
/// never its parts, so the split is marked as an estimate.
pub fn writeContext(arena: Allocator, w: *Io.Writer, c: Context, width: usize) !void {
    var sum: u64 = 0;
    for (c.bytes) |n| sum += n;
    if (sum == 0) return;
    const total = c.tokens orelse (sum + 3) / 4;
    // An estimate can pass the limit; the grid is then simply full.
    const whole = @max(total, c.window orelse 0);

    var weights: [8]u64 = @splat(0);
    for (c.bytes, weights[0..7]) |n, *weight|
        weight.* = if (n == 0) 0 else @max(1, @as(u64, @intCast(@as(u128, total) * n / sum)));
    weights[7] = whole - total;

    // Three columns a tile, less the last gap, with margins around both.
    const beside = width >= 7 + 3 * 10 + legend_cols;
    const cols: usize = @min(20, @max(1, if (beside) (width - 4 - legend_cols) / 3 else (width -| 1) / 3));
    const counts = squares(weights, cols * grid_rows);

    try w.writeAll(title_ink ++ "  Context window" ++ plain_ink);
    if (c.window) |window|
        try w.print("  ~{s} of {s} tokens · {s} used\n\n", .{ try compact(arena, total), try compact(arena, window), try percent(arena, total, window) })
    else
        try w.print("  ~{s} tokens used · limit unknown\n\n", .{try compact(arena, total)});

    var part: usize = 0;
    var left_in_part = counts[0];
    var legend: usize = 0;
    for (0..grid_rows) |_| {
        try w.writeByte(' ');
        for (0..cols) |_| {
            while (left_in_part == 0) {
                part += 1;
                left_in_part = counts[part];
            }
            left_in_part -= 1;
            try w.writeByte(' ');
            try square(w, part);
        }
        if (beside) {
            while (legend < 8 and weights[legend] == 0) legend += 1;
            if (legend < 8) {
                try w.writeAll("   ");
                try legendRow(arena, w, legend, weights[legend], whole);
                legend += 1;
            }
        }
        try w.writeByte('\n');
    }
    if (!beside) {
        try w.writeByte('\n');
        for (weights, 0..) |n, i| if (n > 0) {
            try w.writeAll("  ");
            try legendRow(arena, w, i, n, whole);
            try w.writeByte('\n');
        };
    }

    try w.print(dim_ink ++ "\n  Each square is about {s} tokens; anything present gets at least one.\n", .{try compact(arena, @max(1, whole / (cols * grid_rows)))});
    try w.writeAll(if (c.tokens != null)
        "  Estimated by size from the last reported input count.\n"
    else
        "  Estimated at 4 bytes per token until a count is reported.\n");
    if (c.window == null)
        try w.writeAll("  No limit found for this model, so the grid shows only what's used.\n");
    try w.writeAll(plain_ink);
}

/// The same split as a Markdown list, for clients without a terminal's
/// width or colours.
pub fn writeContextList(arena: Allocator, w: *Io.Writer, c: Context) !void {
    var sum: u64 = 0;
    for (c.bytes) |n| sum += n;
    if (sum == 0) return;
    const total = c.tokens orelse (sum + 3) / 4;
    if (c.window) |window|
        try w.print("**Context:** ~{s} of {s} tokens, {s} used\n\n", .{ try compact(arena, total), try compact(arena, window), try percent(arena, total, @max(1, window)) })
    else
        try w.print("**Context:** ~{s} tokens used\n\n", .{try compact(arena, total)});
    for (c.bytes, Context.labels) |n, label| if (n > 0)
        try w.print("- {s}: ~{s}\n", .{ label, try compact(arena, @intCast(@as(u128, total) * n / sum)) });
    try w.writeByte('\n');
}

/// Recorded totals as a list, beside `writeContextList`.
pub fn writeTotals(gpa: Allocator, arena: Allocator, io: Io, w: *Io.Writer, path: []const u8) !void {
    var report: Report = .{};
    var dir = Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    readDir(gpa, arena, io, dir, Io.Clock.real.now(io).toMilliseconds(), &report) catch |err| return if (err == error.OutOfMemory) err else {};
    if (report.all.requests == 0) return;
    try w.writeAll("**Recorded on this machine**\n\n");
    for ([_][]const u8{ "Last 24 hours", "Last 7 days", "All time" }, [_]*const Aggregate{ &report.last_day, &report.last_week, &report.all }) |label, a| {
        const tokens = std.math.cast(u64, a.tokens[5]) orelse std.math.maxInt(u64);
        try w.print("- {s}: {s} tokens in {d} requests\n", .{ label, try compact(arena, tokens), a.requests });
    }
}

fn square(w: *Io.Writer, part: usize) !void {
    if (part == 7) return w.writeAll(free_ink ++ tile ++ plain_ink);
    try w.print("{s}{s}{s}", .{ partInk(part), tile, plain_ink });
}

fn legendRow(arena: Allocator, w: *Io.Writer, part: usize, tokens: u64, whole: u64) !void {
    try square(w, part);
    try w.writeByte(' ');
    try left(w, if (part == 7) "Free space" else Context.labels[part], 17);
    try right(w, try std.fmt.allocPrint(arena, "~{s}", .{try compact(arena, tokens)}), 7);
    try right(w, try percent(arena, tokens, whole), 6);
}

fn percent(arena: Allocator, value: u64, whole: u64) ![]const u8 {
    const n = (@as(u128, value) * 100 + whole / 2) / whole;
    return if (n == 0 and value > 0) "<1%" else std.fmt.allocPrint(arena, "{d}%", .{n});
}

const chart_rows = 7;

fn chart(arena: Allocator, w: *Io.Writer, report: *const Report, width: usize) !void {
    var max: u128 = 0;
    for (report.days) |day| max = @max(max, day.tokens[5]);
    const slot: usize = @min(4, @max(2, (width -| 9) / report.days.len));
    const chart_width = report.days.len * slot - 1;
    const partial = [_][]const u8{ "", "▁", "▂", "▃", "▄", "▅", "▆", "▇" };

    var row: usize = chart_rows;
    while (row > 0) {
        row -= 1;
        const label = if (row == chart_rows - 1) try compact(arena, max) else "";
        try w.writeAll(dim_ink ++ "  ");
        try right(w, label, 5);
        try w.writeByte(' ');
        try w.writeAll(if (row == chart_rows - 1) "┤" else "│");
        for (report.days, 0..) |day, i| {
            const units = scaled(day.tokens[5], max, chart_rows * 8);
            const cell = @min(8, units -| row * 8);
            const glyph = if (cell == 8) "█" else if (cell > 0) partial[cell] else if (row == 0 and day.requests > 0)
                if (day.reported[5] == 0) "?" else "·"
            else
                " ";
            try w.writeAll(dayInk(&day, row, (units + 7) / 8));
            if (cell > 0) {
                for (0..slot - 1) |_| try w.writeAll(glyph);
            } else {
                try w.writeAll(glyph);
                try w.splatByteAll(' ', slot - 2);
            }
            if (i + 1 < report.days.len) try w.writeByte(' ');
        }
        try w.writeAll(plain_ink ++ "\n");
    }

    try w.writeAll(dim_ink ++ "      0 ┼");
    for (0..chart_width) |_| try w.writeAll("─");
    try w.writeByte('\n');

    const labels = try arena.alloc(u8, chart_width);
    @memset(labels, ' ');
    place(labels, 0, "-13d");
    place(labels, 6 * slot -| 1, "-7d");
    place(labels, chart_width -| 3, "now");
    try w.writeAll("         ");
    try w.writeAll(std.mem.trimEnd(u8, labels, " "));
    try w.writeAll("\n  Each column covers 24 hours; the rightmost ends now.\n");
    for (report.days) |day| if (day.requests > 0 and day.reported[5] == 0) {
        try w.writeAll("  ? marks requests whose provider reported no total.\n");
        break;
    };
    try w.writeAll(plain_ink);
}

/// Which kind of token a chart row stands for: uncached input at the
/// bottom, then cache reads, then output.
fn dayInk(day: *const Aggregate, row: usize, rows: usize) []const u8 {
    if (day.reported[0] == 0 or day.reported[3] == 0) return dim_ink;
    const output = share(day.tokens[3], day.tokens[5], rows);
    const cached = @min(rows - output, share(day.tokens[1], day.tokens[5], rows));
    if (row >= rows - output) return output_ink;
    return if (row >= rows - output - cached) cache_ink else input_ink;
}

fn place(line: []u8, at: usize, text: []const u8) void {
    const start = @min(at, line.len -| text.len);
    @memcpy(line[start..][0..@min(text.len, line.len - start)], text[0..@min(text.len, line.len - start)]);
}

fn scaled(value: u128, max: u128, units: usize) usize {
    if (value == 0 or max == 0) return 0;
    const ratio = @as(f64, @floatFromInt(value)) / @as(f64, @floatFromInt(max));
    return @max(1, @as(usize, @intFromFloat(@ceil(ratio * @as(f64, @floatFromInt(units))))));
}

fn compact(arena: Allocator, value: u128) ![]const u8 {
    var buf: [48]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    writeCompact(&w, value) catch unreachable;
    return arena.dupe(u8, w.buffered());
}

pub fn writeCompact(w: *Io.Writer, value: u128) Io.Writer.Error!void {
    if (value < 1000) return w.print("{d}", .{value});
    var divisor: u128 = 1000;
    var suffix: u8 = 'k';
    for ("kmbt") |c| {
        suffix = c;
        if (value < divisor * 1000 or c == 't') break;
        divisor *= 1000;
    }
    const tenths = (value * 10 + divisor / 2) / divisor;
    if (tenths % 10 == 0 or tenths >= 100)
        return w.print("{d}{c}", .{ (tenths + 5) / 10, suffix });
    return w.print("{d}.{d}{c}", .{ tenths / 10, tenths % 10, suffix });
}

fn transcriptModel(arena: Allocator, w: *Io.Writer, label: []const u8, a: *const Aggregate, max: u128, width: usize) !void {
    try w.print("  " ++ bold_ink ++ "{s}" ++ plain_ink ++ " · {s} request{s}", .{
        label,
        try commas(arena, a.requests),
        if (a.requests == 1) "" else "s",
    });
    if (a.reported[5] > 0) try w.print(" · {s} tokens", .{try figure(arena, a, 5)});
    try w.writeByte('\n');
    if (a.reported[5] > 0 and max > 0) {
        const cells: usize = @min(32, @max(8, width -| 8));
        const full = scaled(a.tokens[5], max, cells);
        // Without both halves there's nothing honest to split.
        const split = a.reported[0] > 0 and a.reported[3] > 0;
        const output = if (split) @min(full, share(a.tokens[3], a.tokens[5], full)) else 0;
        const cached = if (split) @min(full - output, share(a.tokens[1], a.tokens[5], full)) else 0;
        try w.writeAll("  ");
        try w.writeAll(if (split) input_ink else dim_ink);
        for (0..full - output - cached) |_| try w.writeAll("▆");
        try w.writeAll(cache_ink);
        for (0..cached) |_| try w.writeAll("▆");
        try w.writeAll(output_ink);
        for (0..output) |_| try w.writeAll("▆");
        try w.writeAll(plain_ink ++ "\n");
    }
    if (a.unreported == a.requests) {
        try w.writeAll("      No token counts reported.\n");
        return;
    }
    try transcriptFields(arena, w, a, &.{ 0, 1, 2 });
    try transcriptFields(arena, w, a, &.{ 3, 4 });
}

/// Rounded to nearest, but a reported use keeps a cell when there's room.
fn share(value: u128, total: u128, cells: usize) usize {
    if (value == 0 or total == 0) return 0;
    const n: usize = @intCast((@min(value, total) * cells + total / 2) / total);
    return if (cells >= 3) @max(1, n) else n;
}

fn transcriptFields(arena: Allocator, w: *Io.Writer, a: *const Aggregate, fields: []const usize) !void {
    var first_field = true;
    for (fields) |i| {
        if (a.reported[i] == 0) continue;
        try w.writeAll(if (first_field) "      " else " · ");
        first_field = false;
        const ink = switch (i) {
            0 => input_ink,
            1, 2 => cache_ink,
            else => output_ink,
        };
        try w.print("{s}{s}" ++ plain_ink ++ " {s}", .{ ink, try figure(arena, a, i), headers[i + 1] });
    }
    if (!first_field) try w.writeByte('\n');
}

fn notes(arena: Allocator, w: *Io.Writer, path: []const u8, report: *const Report, have_data: bool) !void {
    if (have_data) {
        try w.writeAll("Cache reads and writes are included in input; reasoning is included in output.\n");
        if (report.all.incomplete())
            try w.writeAll("+ means some requests didn't report that count, so the figure is a lower bound. - means none did.\n");
        if (report.all.unreported > 0)
            try w.print("{d} of {d} requests reported no token counts at all.\n", .{ report.all.unreported, report.all.requests });
    }
    if (report.skipped > 0)
        try w.print("Skipped {d} incomplete or malformed record(s).\n", .{report.skipped});
    if (report.unreadable > 0)
        try w.print("Couldn't read {d} usage file(s).\n", .{report.unreadable});
    try w.print("Local history: {s}\nThis is cinnamon's recorded token use, not a provider's remaining quota.\n", .{try clean(arena, path)});
}

fn table(arena: Allocator, w: *Io.Writer, label_header: []const u8, rows: []const Row) !void {
    var label_width = label_header.len;
    const cells = try arena.alloc([7][]const u8, rows.len);
    var widths: [7]usize = undefined;
    for (headers, 0..) |h, i| widths[i] = h.len;
    for (rows, cells) |row, *cell| {
        label_width = @max(label_width, row.label.len);
        cell[0] = try commas(arena, row.all.requests);
        for (0..6) |i| cell[i + 1] = try figure(arena, row.all, i);
        for (cell.*, 0..) |text, i| widths[i] = @max(widths[i], text.len);
    }

    try left(w, label_header, label_width);
    for (headers, widths) |h, width| {
        try w.writeAll("  ");
        try right(w, h, width);
    }
    try w.writeByte('\n');
    for (rows, cells) |row, cell| {
        try left(w, row.label, label_width);
        for (cell, widths) |text, width| {
            try w.writeAll("  ");
            try right(w, text, width);
        }
        try w.writeByte('\n');
    }
}

fn left(w: *Io.Writer, text: []const u8, width: usize) !void {
    try w.writeAll(text);
    try w.splatByteAll(' ', width - text.len);
}

fn right(w: *Io.Writer, text: []const u8, width: usize) !void {
    try w.splatByteAll(' ', width - text.len);
    try w.writeAll(text);
}

fn figure(arena: Allocator, a: *const Aggregate, i: usize) ![]const u8 {
    if (a.reported[i] == 0) return "-";
    const text = try commas(arena, a.tokens[i]);
    return if (a.reported[i] < a.requests) std.mem.concat(arena, u8, &.{ text, "+" }) else text;
}

fn commas(arena: Allocator, value: u128) ![]const u8 {
    const plain = try std.fmt.allocPrint(arena, "{d}", .{value});
    if (plain.len <= 3) return plain;
    var out: std.ArrayList(u8) = .empty;
    for (plain, 0..) |c, i| {
        if (i > 0 and (plain.len - i) % 3 == 0) try out.append(arena, ',');
        try out.append(arena, c);
    }
    return out.items;
}

/// Model names come from a local file. Don't let one repaint the terminal.
fn clean(arena: Allocator, text: []const u8) ![]const u8 {
    const copy = try arena.dupe(u8, text);
    for (copy) |*c| if (c.* < 0x20 or c.* == 0x7f) {
        c.* = '?';
    };
    return copy;
}

fn writeJson(w: *Io.Writer, now: i64, report: *const Report, extra_plans: ?[]const plans.Plan) !void {
    try w.print("{{\"version\":1,\"generated_at_ms\":{d},\"periods\":{{", .{now});
    for ([_][]const u8{ "last_24_hours", "last_7_days", "all_time" }, [_]*const Aggregate{ &report.last_day, &report.last_week, &report.all }, 0..) |name, a, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("\"{s}\":{{", .{name});
        try aggregateJson(w, a);
        try w.writeByte('}');
    }
    try w.writeAll("},\"models\":[");
    for (report.models.items, 0..) |m, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"provider\":");
        try json.string(w, m.provider);
        try json.field(w, "model", m.model);
        if (m.mode.len > 0) try json.field(w, "mode", m.mode);
        if (m.thinking.len > 0) try json.field(w, "thinking", m.thinking);
        if (m.served.len > 0) try json.field(w, "served", m.served);
        try w.writeByte(',');
        try aggregateJson(w, &m.all);
        try w.writeByte('}');
    }
    try w.print("],\"skipped_records\":{d},\"unreadable_files\":{d}", .{ report.skipped, report.unreadable });
    if (extra_plans) |list| {
        try w.writeAll(",\"plans\":");
        try std.json.Stringify.value(list, .{}, w);
    }
    try w.writeAll("}\n");
}

fn aggregateJson(w: *Io.Writer, a: *const Aggregate) !void {
    try w.print("\"requests\":{d},\"unreported_requests\":{d},\"tokens\":{{", .{ a.requests, a.unreported });
    for (field_names, 0..) |name, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("\"{s}\":", .{name});
        if (a.reported[i] == 0) try w.writeAll("null") else try w.print("{d}", .{a.tokens[i]});
    }
    try w.writeAll("},\"reported_requests\":{");
    for (field_names, 0..) |name, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("\"{s}\":{d}", .{ name, a.reported[i] });
    }
    try w.writeByte('}');
}

fn testTokens(arena: Allocator, texts: []const []const u8, anthropic: bool) !Tokens {
    var tokens: Tokens = .{};
    for (texts) |text|
        tokens.update(try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}));
    tokens.finish(anthropic);
    return tokens;
}

test "cumulative chat and Responses counts replace, and subsets aren't added twice" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const chat = try testTokens(arena, &.{
        \\{"prompt_tokens":10,"completion_tokens":2,"total_tokens":12}
        ,
        \\{"prompt_tokens":100,"prompt_tokens_details":{"cached_tokens":40,"cache_write_tokens":5},"completion_tokens":30,"completion_tokens_details":{"reasoning_tokens":7},"total_tokens":130}
        ,
        \\{"prompt_tokens":-1,"completion_tokens":"30"}
        ,
    }, false);
    try std.testing.expectEqual(Tokens{ .input = 100, .cache_read = 40, .cache_write = 5, .output = 30, .reasoning = 7, .total = 130 }, chat);

    const responses = try testTokens(arena, &.{
        \\{"input_tokens":80,"input_tokens_details":{"cached_tokens":60},"output_tokens":20,"output_tokens_details":{"reasoning_tokens":9},"total_tokens":100}
    }, false);
    try std.testing.expectEqual(@as(?u64, 100), responses.total);
    try std.testing.expectEqual(@as(?u64, null), responses.cache_write);

    // OpenCode's billed counts fill in what a translated model left
    // out, and its input needs the cache put back.
    const go = try testTokens(arena, &.{
        \\{"prompt_tokens":9200,"completion_tokens":300,"cost":0,"opencode":{"billing_source":"go","list_cost":0.00412,"tokens":{"input":1200,"output":300,"reasoning":120,"cache_read":8000,"cache_write_5m":0,"cache_write_1h":0}}}
    }, false);
    try std.testing.expectEqual(Tokens{ .input = 9200, .cache_read = 8000, .cache_write = 0, .output = 300, .reasoning = 120, .total = 9500 }, go);
    const bare = try testTokens(arena, &.{
        \\{"opencode":{"tokens":{"input":1200,"output":300,"reasoning":120,"cache_read":8000,"cache_write_5m":10,"cache_write_1h":5}}}
    }, false);
    try std.testing.expectEqual(Tokens{ .input = 9215, .cache_read = 8000, .cache_write = 15, .output = 300, .reasoning = 120, .total = 9515 }, bare);
}

test "Anthropic start and delta merge, then cache joins input" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const tokens = try testTokens(arena_state.allocator(), &.{
        \\{"input_tokens":10,"cache_creation_input_tokens":5,"cache_read_input_tokens":40,"output_tokens":1}
        ,
        \\{"output_tokens":30}
        ,
    }, true);
    try std.testing.expectEqual(Tokens{ .input = 55, .cache_read = 40, .cache_write = 5, .output = 30, .total = 85 }, tokens);
}

test "chart periods end now and tiny reported use stays visible" {
    const now = 100 * day_ms;
    try std.testing.expectEqual(@as(?usize, 13), dayIndex(now, now));
    try std.testing.expectEqual(@as(?usize, 13), dayIndex(now, now - day_ms));
    try std.testing.expectEqual(@as(?usize, 12), dayIndex(now, now - day_ms - 1));
    try std.testing.expectEqual(@as(?usize, 0), dayIndex(now, now - 14 * day_ms));
    try std.testing.expectEqual(@as(?usize, null), dayIndex(now, now - 14 * day_ms - 1));
    try std.testing.expectEqual(@as(usize, 1), scaled(1, 1_000_000, 56));
    try std.testing.expectEqual(@as(usize, 56), scaled(1_000_000, 1_000_000, 56));
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings("13k", try compact(arena_state.allocator(), 13_023));
    try std.testing.expectEqualStrings("1.3m", try compact(arena_state.allocator(), 1_250_000));
}

test "missing counts stay missing in an aggregate" {
    var a: Aggregate = .{};
    a.add(.{ .input = 3, .output = 2, .total = 5 });
    a.add(.{});
    try std.testing.expectEqual(@as(u64, 2), a.requests);
    try std.testing.expectEqual(@as(u64, 1), a.unreported);
    try std.testing.expectEqual(@as(u64, 1), a.reported[0]);
    try std.testing.expectEqual(@as(u64, 0), a.reported[1]);
}

test "context grid is always full, fits the width and keeps small parts" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]?u64{ null, 5_000, 10_000, 200_000, 1_000_000 }) |window| {
        for ([_]usize{ 1, 10, 20, 40, 69, 70, 79, 104 }) |width| {
            var c: Context = .{ .tokens = 10_000, .window = window };
            c.add(.system, 1);
            c.add(.results, 999);
            var out: Io.Writer.Allocating = .init(arena);
            try writeContext(arena, &out.writer, c, width);
            var plain: std.ArrayList(u8) = .empty;
            for (try spans(arena, out.written())) |span| try plain.appendSlice(arena, span.text);
            const text = plain.items;
            try std.testing.expect(std.mem.findScalar(u8, text, ink_byte) == null);
            try std.testing.expect(std.mem.find(u8, text, "User messages") == null);
            const free = window != null and window.? > 10_000;
            try std.testing.expectEqual(free, std.mem.find(u8, text, "Free space") != null);
            // The grid plus one legend square for each part present.
            const cols: usize = @min(20, @max(1, if (width >= 70) (width - 37) / 3 else (width - 1) / 3));
            try std.testing.expectEqual(cols * grid_rows + 2 + @intFromBool(free), std.mem.count(u8, text, tile));
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| if (std.mem.find(u8, line, tile) != null)
                try std.testing.expect(try std.unicode.utf8CountCodepoints(line) <= @max(width, 35));
        }
    }
    const counts = squares(.{ 1, 1, 1, 1, 1, 1, 1, 1_000_000 }, 100);
    try std.testing.expectEqual([8]usize{ 1, 1, 1, 1, 1, 1, 1, 93 }, counts);
    try std.testing.expectEqual([8]usize{ 1, 1, 0, 0, 0, 0, 0, 1 }, squares(.{ 1, 1, 1, 1, 1, 1, 1, 9 }, 3));
}

test "usage JSON embeds plans only when requested" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var report: Report = .{};
    try report.add(arena, 1000, .{
        .version = 1,
        .timestamp_ms = 1000,
        .provider = "custom",
        .model = "mock-1",
        .tokens = .{ .input = 10, .output = 5, .total = 15 },
    });

    var plain: Io.Writer.Allocating = .init(arena);
    try writeJson(&plain.writer, 1000, &report, null);
    const plain_val = try std.json.parseFromSliceLeaky(std.json.Value, arena, plain.written(), .{});
    try std.testing.expect(plain_val.object.get("periods") != null);
    try std.testing.expect(plain_val.object.get("plans") == null);

    var with_plans: Io.Writer.Allocating = .init(arena);
    try writeJson(&with_plans.writer, 1000, &report, &.{
        .{ .provider = "claude", .windows = &.{.{ .name = "5-hour", .used = 25 }} },
    });
    const plans_val = try std.json.parseFromSliceLeaky(std.json.Value, arena, with_plans.written(), .{});
    try std.testing.expect(plans_val.object.get("periods") != null);
    try std.testing.expectEqual(@as(usize, 1), plans_val.object.get("plans").?.array.items.len);
}
