//! Build the offline model-picker percentiles from Artificial Analysis V2.
//! Run from the repo root: zig run scripts/model_radar.zig
//! Its tests need no network or key: zig test scripts/model_radar.zig
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const api = "https://artificialanalysis.ai/api/v2/language/models/free";
const board = "https://artificialanalysis.ai/leaderboards/models";
const output = "src/ui/model_radar.tsv";

/// Intelligence, speed, cost and latency.
const Row = struct { slug: []const u8, values: [4]?f64 };

fn field(value: Value, name: []const u8) Value {
    return if (value == .object) value.object.get(name) orelse .null else .null;
}

fn number(value: Value) ?f64 {
    const n: f64 = switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => return null,
    };
    return if (std.math.isFinite(n) and n >= 0) n else null;
}

fn slugOf(value: Value) ![]const u8 {
    const slug = field(value, "slug");
    return if (slug == .string) slug.string else error.MissingSlug;
}

/// Adds one page of the free API. Returns whether another follows.
fn readPage(a: Allocator, rows: *std.ArrayList(Row), text: []const u8, page: i64) !bool {
    const result = try std.json.parseFromSliceLeaky(Value, a, text, .{});
    const pagination = field(result, "pagination");
    const data = field(result, "data");
    const at = field(pagination, "page");
    const more = field(pagination, "has_more");
    if (at != .integer or at.integer != page or more != .bool or data != .array or data.array.items.len == 0)
        return error.IncompleteResponse;
    for (data.array.items) |row| {
        const perf = field(row, "performance_v3");
        const cost = field(field(row, "artificial_analysis_intelligence_index_cost"), "cost_per_task");
        try rows.append(a, .{ .slug = try slugOf(row), .values = .{
            number(field(field(row, "evaluations"), "artificial_analysis_intelligence_index")),
            number(field(perf, "mean_output_tokens_per_second")),
            number(field(cost, "total_cost")),
            number(field(perf, "mean_time_to_first_token_seconds")),
        } });
    }
    return more.bool;
}

/// The leaderboard streams its initialModels array across Next.js chunks.
/// Decode data only, never evaluate scripts from the page.
fn readBoard(a: Allocator, html: []const u8) ![]const Row {
    var payload: std.ArrayList(u8) = .empty;
    var rest = html;
    while (std.mem.cut(u8, rest, "self.__next_f.push(")) |found| {
        rest = found[1];
        if (!std.mem.startsWith(u8, rest, "[1,")) continue;
        const end = std.mem.find(u8, rest, "])</script>") orelse break;
        const chunk = try std.json.parseFromSliceLeaky(Value, a, rest[0 .. end + 1], .{});
        if (chunk != .array or chunk.array.items.len < 2 or chunk.array.items[1] != .string) return error.UnexpectedChunk;
        try payload.appendSlice(a, chunk.array.items[1].string);
        rest = rest[end..];
    }
    const tail = (std.mem.cut(u8, payload.items, "\"initialModels\":") orelse return error.LeaderboardDataNotFound)[1];
    // More of the page follows the array, so read one value rather than a document.
    var scanner = std.json.Scanner.initCompleteInput(a, tail);
    const models = try Value.jsonParse(a, &scanner, .{ .max_value_len = tail.len, .allocate = .alloc_always });
    if (models != .array) return error.LeaderboardDataNotFound;
    var rows: std.ArrayList(Row) = .empty;
    for (models.array.items) |row| try rows.append(a, .{ .slug = try slugOf(field(row, "release")), .values = .{
        number(field(row, "intelligenceIndex")),
        number(field(row, "outputSpeed")),
        number(field(row, "intelligenceIndexCostPerTask")),
        number(field(row, "timeToFirstToken")),
    } });
    return rows.items;
}

/// Half to even, so a tie on .5 doesn't drift upward.
fn percent(below: usize, ties: usize, others: usize) usize {
    const top = 100 * (2 * below + ties - 1);
    const bottom = 2 * others;
    const whole = top / bottom;
    return switch (std.math.order(2 * (top % bottom), bottom)) {
        .lt => whole,
        .gt => whole + 1,
        .eq => whole + whole % 2,
    };
}

fn snapshot(a: Allocator, rows: []const Row) ![]const u8 {
    // Keep one complete configuration per release: highest intelligence,
    // then throughput, then lower cost and latency. Never mix configurations.
    var models: std.array_hash_map.String([4]f64) = .empty;
    rows: for (rows) |row| {
        var values: [4]f64 = undefined;
        for (&values, row.values, [_]f64{ 1, 1, -1, -1 }) |*v, given, sign| v.* = sign * (given orelse continue :rows);
        const key = try std.ascii.allocLowerString(a, row.slug);
        std.mem.replaceScalar(u8, key, '.', '-');
        if (key.len == 0) continue;
        for (key) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') continue :rows;
        const slot = try models.getOrPut(a, key);
        if (slot.found_existing) {
            const better = for (values, slot.value_ptr.*) |new, old| {
                if (new != old) break new > old;
            } else false;
            if (!better) continue;
        }
        slot.value_ptr.* = values;
    }
    if (models.count() < 2) return error.NotEnoughModels;
    const keys = try a.dupe([]const u8, models.keys());
    std.mem.sort([]const u8, keys, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    var out: std.ArrayList(u8) = .empty;
    for (keys) |key| {
        try out.appendSlice(a, key);
        for (models.get(key).?, 0..) |value, axis| {
            // Ties share the midpoint of the occupied ranks.
            var below: usize = 0;
            var ties: usize = 0;
            for (models.values()) |other| {
                below += @intFromBool(other[axis] < value);
                ties += @intFromBool(other[axis] == value);
            }
            try out.print(a, "\t{d}", .{percent(below, ties, models.count() - 1)});
        }
        try out.append(a, '\n');
    }
    return out.items;
}

fn get(a: Allocator, io: std.Io, url: []const u8, key: ?[]const u8) ![]const u8 {
    var client: std.http.Client = .{ .allocator = a, .io = io };
    defer client.deinit();
    var body: std.Io.Writer.Allocating = .init(a);
    const secret = [_]std.http.Header{.{ .name = "x-api-key", .value = key orelse "" }};
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &body.writer,
        .privileged_headers = if (key != null) &secret else &.{},
    });
    if (result.status != .ok) {
        std.debug.print("model radar: HTTP {d} from {s}\n", .{ @backingInt(result.status), url });
        return error.HttpStatus;
    }
    return body.written();
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const stdout = std.Io.File.stdout();
    const key = init.environ_map.get("AA_API_KEY") orelse "";
    var rows: std.ArrayList(Row) = .empty;
    if (key.len > 0) {
        try stdout.writeStreamingAll(io, "Source: Artificial Analysis API\n");
        var page: i64 = 1;
        while (try readPage(a, &rows, try get(a, io, try std.fmt.allocPrint(a, "{s}?page={d}", .{ api, page }), key), page)) page += 1;
    } else {
        try stdout.writeStreamingAll(io, "Source: Artificial Analysis public leaderboard\n");
        try rows.appendSlice(a, try readBoard(a, try get(a, io, board, null)));
    }
    const data = try snapshot(a, rows.items);
    const count = std.mem.countScalar(u8, data, '\n');
    if (count < 10) return error.LeaderboardTooSmall;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = output, .data = data });
    try stdout.writeStreamingAll(io, try std.fmt.allocPrint(a, "Ranked {d} models\n", .{count}));
}

const t = std.testing;

test "ranks one complete configuration per model, in any order" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var rows = [_]Row{
        .{ .slug = "A.1", .values = .{ 20, 100, 1, 3 } },
        .{ .slug = "a-1", .values = .{ 19, 999, 0, 0 } },
        .{ .slug = "b", .values = .{ 10, 100, 2, 1 } },
        .{ .slug = "c", .values = .{ 15, 50, 3, 2 } },
        .{ .slug = "partial", .values = .{ 1, null, 1, 1 } },
    };
    const expected = "a-1\t100\t75\t100\t0\nb\t0\t75\t50\t100\nc\t50\t0\t0\t50\n";
    try t.expectEqualStrings(expected, try snapshot(arena.allocator(), &rows));
    std.mem.reverse(Row, &rows);
    try t.expectEqualStrings(expected, try snapshot(arena.allocator(), &rows));
    try t.expectError(error.NotEnoughModels, snapshot(arena.allocator(), &.{}));
}

test "reads the public leaderboard across chunks" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var payload: std.ArrayList(u8) = .empty;
    try payload.appendSlice(a, "{\"initialModels\": [");
    for (0..11) |i| try payload.print(a, "{s}{{\"release\":{{\"slug\":\"m-{d}\"}},\"intelligenceIndex\":{d},\"outputSpeed\":10,\"intelligenceIndexCostPerTask\":{d},\"timeToFirstToken\":1}}", .{ if (i > 0) "," else "", i, i, i });
    try payload.appendSlice(a, "]}");
    var html: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ payload.items[0..40], payload.items[40..] }) |part|
        try html.print(a, "<script>self.__next_f.push([1, {s}])</script>", .{try std.json.Stringify.valueAlloc(a, part, .{})});
    const data = try snapshot(a, try readBoard(a, html.items));
    try t.expect(std.mem.find(u8, data, "m-0\t0\t50\t100\t50\n") != null);
    try t.expectError(error.LeaderboardDataNotFound, readBoard(a, "<html>missing data</html>"));
}

test "reads pages of the free API" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const page =
        \\{{"data":[{{"slug":"m-{d}","evaluations":{{"artificial_analysis_intelligence_index":32}},
        \\"performance_v3":{{"mean_output_tokens_per_second":62,"mean_time_to_first_token_seconds":3.45}},
        \\"artificial_analysis_intelligence_index_cost":{{"cost_per_task":{{"total_cost":5.01}}}}}}],
        \\"pagination":{{"page":{d},"has_more":{}}}}}
    ;
    var rows: std.ArrayList(Row) = .empty;
    try t.expect(try readPage(a, &rows, try std.fmt.allocPrint(a, page, .{ 1, 1, true }), 1));
    try t.expect(!try readPage(a, &rows, try std.fmt.allocPrint(a, page, .{ 2, 2, false }), 2));
    try t.expectError(error.IncompleteResponse, readPage(a, &rows, try std.fmt.allocPrint(a, page, .{ 2, 2, false }), 3));
    try t.expectEqual(2, rows.items.len);
    for (rows.items, [_][]const u8{ "m-1", "m-2" }) |row, slug| {
        try t.expectEqualStrings(slug, row.slug);
        try t.expectEqual([4]?f64{ 32, 62, 5.01, 3.45 }, row.values);
    }
}
