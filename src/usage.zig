//! Provider-reported token counts and the `mcode usage` report.
//!
//! Input includes cache reads and writes, and output includes reasoning
//! where the provider reports those subsets. A missing count stays null:
//! it isn't evidence that a request used zero tokens.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("json.zig");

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
    all: Aggregate = .{},
};

const Record = struct {
    version: u64 = 0,
    timestamp_ms: i64 = 0,
    provider: []const u8 = "",
    model: []const u8 = "",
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
            if (std.mem.eql(u8, m.provider, record.provider) and std.mem.eql(u8, m.model, record.model)) {
                m.all.add(record.tokens);
                return;
            }
        }
        try r.models.append(arena, .{
            .provider = try arena.dupe(u8, record.provider),
            .model = try arena.dupe(u8, record.model),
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
    const indent = if (std.meta.activeTag(format) == .transcript) "  " else "";
    var report: Report = .{};
    const now = Io.Clock.real.now(io).toMilliseconds();
    if (Io.Dir.openDirAbsolute(io, path, .{ .iterate = true })) |dir| {
        defer dir.close(io);
        readDir(gpa, arena, io, dir, now, &report) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => {
                try err.print("{s}mcode: usage history couldn't be read ({t}): {s}\n", .{ indent, e, path });
                try err.flush();
                return 1;
            },
        };
    } else |e| switch (e) {
        error.FileNotFound => {},
        else => {
            try err.print("{s}mcode: usage history couldn't be read ({t}): {s}\n", .{ indent, e, path });
            try err.flush();
            return 1;
        },
    }

    std.mem.sort(Model, report.models.items, {}, modelLess);
    switch (format) {
        .text => try writeText(arena, out, path, &report),
        .json => try writeJson(out, now, &report),
        .transcript => |width| try writeTranscript(arena, out, path, &report, width),
    }
    try out.flush();
    return 0;
}

fn modelLess(_: void, a: Model, b: Model) bool {
    if (a.all.tokens[5] != b.all.tokens[5]) return a.all.tokens[5] > b.all.tokens[5];
    if (!std.mem.eql(u8, a.provider, b.provider)) return std.mem.lessThan(u8, a.provider, b.provider);
    return std.mem.lessThan(u8, a.model, b.model);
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
            \\mcode records provider-reported token counts after completed model
            \\responses. Complete a model response first; earlier work isn't
            \\backfilled, and
            \\MCODE_TRACE=0 or trace off in settings disables recording.
            \\
        );
        try notes(arena, w, path, report, false);
        return;
    }

    try w.writeAll("Token usage recorded by mcode\n\n");
    try table(arena, w, "", &.{
        .{ .label = "last 24 hours", .all = &report.last_day },
        .{ .label = "last 7 days", .all = &report.last_week },
        .{ .label = "all time", .all = &report.all },
    });

    const rows = try arena.alloc(Row, report.models.items.len);
    for (report.models.items, rows) |*m, *row| row.* = .{
        .label = try clean(arena, try std.fmt.allocPrint(arena, "{s}/{s}", .{ m.provider, m.model })),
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
    // Plain cells only: the transcript canvas wraps this report and
    // deliberately doesn't parse ANSI.
    try w.writeAll("  Token usage");
    try w.writeByte('\n');
    if (report.all.requests == 0) {
        try w.writeAll(
            \\
            \\  No usage recorded yet. Complete a model response first;
            \\  earlier work isn't backfilled, and turning tracing off
            \\  disables recording.
            \\
        );
    } else {
        try w.print("\n  {s} last 24h · {s} last 7d · {s} all time · {s} request{s}\n\n", .{
            try figure(arena, &report.last_day, 5),
            try figure(arena, &report.last_week, 5),
            try figure(arena, &report.all, 5),
            try commas(arena, report.all.requests),
            if (report.all.requests == 1) "" else "s",
        });
        try chart(arena, w, report, width);
        try w.writeAll("\n  By provider and model, all time\n\n");
        var max: u128 = 0;
        for (report.models.items) |m| max = @max(max, m.all.tokens[5]);
        for (report.models.items, 0..) |*m, i| {
            if (i > 0) try w.writeByte('\n');
            const label = try clean(arena, try std.fmt.allocPrint(arena, "{s}/{s}", .{ m.provider, m.model }));
            try transcriptModel(arena, w, label, &m.all, max, width);
        }
        try w.writeAll("\n  Cache sits inside input; reasoning inside output.\n");
        if (report.all.incomplete())
            try w.writeAll("  + means a count wasn't reported for every request.\n");
        if (report.all.unreported > 0)
            try w.print("  {d} of {d} requests reported no token counts.\n", .{ report.all.unreported, report.all.requests });
    }
    if (report.skipped > 0)
        try w.print("  Skipped {d} incomplete or malformed record(s).\n", .{report.skipped});
    if (report.unreadable > 0)
        try w.print("  Couldn't read {d} usage file(s).\n", .{report.unreadable});
    try w.print("  Local history, not remaining provider quota:\n  {s}\n", .{try clean(arena, path)});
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
        try w.writeAll("  ");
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
            if (cell > 0) {
                for (0..slot - 1) |_| try w.writeAll(glyph);
            } else {
                try w.writeAll(glyph);
                try w.splatByteAll(' ', slot - 2);
            }
            if (i + 1 < report.days.len) try w.writeByte(' ');
        }
        try w.writeByte('\n');
    }

    try w.writeAll("      0 ┼");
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
    if (value < 1000) return std.fmt.allocPrint(arena, "{d}", .{value});
    var divisor: u128 = 1000;
    var suffix: u8 = 'k';
    for ("kmbt") |c| {
        suffix = c;
        if (value < divisor * 1000 or c == 't') break;
        divisor *= 1000;
    }
    const tenths = (value * 10 + divisor / 2) / divisor;
    if (tenths % 10 == 0 or tenths >= 100)
        return std.fmt.allocPrint(arena, "{d}{c}", .{ (tenths + 5) / 10, suffix });
    return std.fmt.allocPrint(arena, "{d}.{d}{c}", .{ tenths / 10, tenths % 10, suffix });
}

fn transcriptModel(arena: Allocator, w: *Io.Writer, label: []const u8, a: *const Aggregate, max: u128, width: usize) !void {
    try w.print("  {s} · {s} request{s}", .{
        label,
        try commas(arena, a.requests),
        if (a.requests == 1) "" else "s",
    });
    if (a.reported[5] > 0) try w.print(" · {s} tokens", .{try figure(arena, a, 5)});
    try w.writeByte('\n');
    if (a.reported[5] > 0 and max > 0) {
        const cells: usize = @min(32, @max(8, width -| 8));
        const units = scaled(a.tokens[5], max, cells * 8);
        const partial = [_][]const u8{ "", "▏", "▎", "▍", "▌", "▋", "▊", "▉" };
        try w.writeAll("  ");
        for (0..units / 8) |_| try w.writeAll("█");
        if (units % 8 > 0) try w.writeAll(partial[units % 8]);
        try w.writeByte('\n');
    }
    if (a.unreported == a.requests) {
        try w.writeAll("      No token counts reported.\n");
        return;
    }
    try transcriptFields(arena, w, a, &.{ 0, 1, 2 });
    try transcriptFields(arena, w, a, &.{ 3, 4 });
}

fn transcriptFields(arena: Allocator, w: *Io.Writer, a: *const Aggregate, fields: []const usize) !void {
    var first_field = true;
    for (fields) |i| {
        if (a.reported[i] == 0) continue;
        try w.writeAll(if (first_field) "      " else " · ");
        first_field = false;
        try w.print("{s} {s}", .{ try figure(arena, a, i), headers[i + 1] });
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
    try w.print("Local history: {s}\nThis is mcode's recorded token use, not a provider's remaining quota.\n", .{try clean(arena, path)});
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

fn writeJson(w: *Io.Writer, now: i64, report: *const Report) !void {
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
        try w.writeByte(',');
        try aggregateJson(w, &m.all);
        try w.writeByte('}');
    }
    try w.print("],\"skipped_records\":{d},\"unreadable_files\":{d}}}\n", .{ report.skipped, report.unreadable });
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
