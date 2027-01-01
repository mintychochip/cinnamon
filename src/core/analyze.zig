//! Offline trace report. Select IDs first: an older record in an arbitrary
//! agent file may belong to a task that only becomes recent in another file.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Trace = @import("trace.zig");
const Str = []const u8;

pub const max_tasks = 1000;
const max_line = 1024 * 1024;
const max_id = 256;
pub const Kind = enum { requests, traces };

// Never retain trace contents. Only the decoded length of output is used.
const Record = struct {
    version: u32 = 1,
    task_id: ?Str = null,
    run_id: ?Str = null,
    started_ms: u64,
    elapsed_ms: u64,
    depth: u8 = 0,
    parent_id: ?Str = null,
    ok: bool,
    prompt_cache_routed: ?bool = null,
    first_content_ms: ?u64 = null,
    stable_prefix_bytes: ?usize = null,
    trigger: ?Str = null,
    tokens: struct { input: ?u64 = null, cache_read: ?u64 = null } = .{},
    output: Str = "",
    edited_files: []const Str = &.{},
    checks: []const Str = &.{},
    plan_done: ?bool = null,
};

const Route = struct {
    attempts: u64 = 0,
    first_content_samples: u64 = 0,
    first_content_ms: ?f64 = null,
    cache_read_tokens: u64 = 0,
    cache_input_tokens: u64 = 0,
    cache_pct: ?f64 = null,

    fn text(s: Route, out: *Io.Writer, label: Str) !void {
        if (s.attempts == 0) return;
        try out.print("    {s}: attempts {d}; on success, ", .{ label, s.attempts });
        try writeMetrics(s, out);
        try out.writeByte('\n');
    }
};

const Stats = struct {
    routed: Route = .{},
    unrouted: Route = .{},
    requests: u64 = 0,
    request_ms: u64 = 0,
    request_failures: u64 = 0,
    tools: u64 = 0,
    tool_ms: u64 = 0,
    tool_failures: u64 = 0,
    output_bytes: u64 = 0,
    // Correlate only paired observations; a shared wire prefix is not a
    // promise that the provider can cache those bytes as prompt tokens.
    shared_prefix_reports: u64 = 0,
    shared_prefix_zero_reads: u64 = 0,
    prefix_samples: u64 = 0,
    mean_stable_prefix_bytes: ?f64 = null,
    first_content_samples: u64 = 0,
    first_content_ms: ?f64 = null,
    input_tokens: u64 = 0,
    cache_read_tokens: u64 = 0,
    // Only compare requests that reported both counts.
    cache_input_tokens: u64 = 0,
    cache_pct: ?f64 = null,

    fn add(s: *Stats, kind: Kind, r: Record) void {
        if (kind == .traces) {
            s.tools += 1;
            s.tool_ms +|= r.elapsed_ms;
            if (!r.ok) s.tool_failures += 1;
            s.output_bytes +|= r.output.len;
            return;
        }
        s.requests += 1;
        s.request_ms +|= r.elapsed_ms;
        if (!r.ok) s.request_failures += 1;
        if (r.stable_prefix_bytes) |bytes| {
            s.prefix_samples += 1;
            const mean = s.mean_stable_prefix_bytes orelse 0;
            s.mean_stable_prefix_bytes = mean + (@as(f64, @floatFromInt(bytes)) - mean) / @as(f64, @floatFromInt(s.prefix_samples));
        }
        // Missing routing metadata on older traces is not an unrouted attempt.
        if (r.prompt_cache_routed) |routed| {
            const route = if (routed) &s.routed else &s.unrouted;
            route.attempts += 1;
            if (r.ok) _ = addMetrics(route, r);
        }
        s.input_tokens +|= r.tokens.input orelse 0;
        if (addMetrics(s, r) and (r.stable_prefix_bytes orelse 0) >= 8192) {
            s.shared_prefix_reports += 1;
            if (r.tokens.cache_read.? == 0) s.shared_prefix_zero_reads += 1;
        }
    }

    fn text(s: Stats, out: *Io.Writer, label: Str) !void {
        try out.print("  {s}: {d} requests {d} ms ({d} failed), {d} tools {d} ms ({d} failed), {d} output bytes\n", .{
            label, s.requests, s.request_ms, s.request_failures, s.tools, s.tool_ms, s.tool_failures, s.output_bytes,
        });
        try out.writeAll("    ");
        try writeMetrics(s, out);
        if (s.mean_stable_prefix_bytes) |n| try out.print(", mean shared prefix {d:.0} bytes", .{n});
        if (s.shared_prefix_reports > 0) try out.print(", zero cache reads on {d}/{d} shared prefixes >=8 KiB", .{ s.shared_prefix_zero_reads, s.shared_prefix_reports });
        try out.writeByte('\n');
        try s.routed.text(out, "routed");
        try s.unrouted.text(out, "unrouted");
    }
};

// Returns whether the request reported a valid cache read/input pair.
fn addMetrics(s: anytype, r: Record) bool {
    if (r.first_content_ms) |ms| {
        s.first_content_samples += 1;
        const mean = s.first_content_ms orelse 0;
        s.first_content_ms = mean + (@as(f64, @floatFromInt(ms)) - mean) / @as(f64, @floatFromInt(s.first_content_samples));
    }
    const input = r.tokens.input orelse return false;
    const cached = r.tokens.cache_read orelse return false;
    if (input == 0 or cached > input) return false;
    s.cache_read_tokens +|= cached;
    s.cache_input_tokens +|= input;
    s.cache_pct = 100 * @as(f64, @floatFromInt(s.cache_read_tokens)) / @as(f64, @floatFromInt(s.cache_input_tokens));
    return true;
}

fn writeMetrics(s: anytype, out: *Io.Writer) !void {
    try out.writeAll("mean first content ");
    if (s.first_content_ms) |n| try out.print("{d:.1} ms", .{n}) else try out.writeAll("n/a");
    try out.print(", cache read/input {d}/{d} (", .{ s.cache_read_tokens, s.cache_input_tokens });
    if (s.cache_pct) |n| try out.print("{d:.1}%", .{n}) else try out.writeAll("n/a");
    try out.writeAll(")");
}

const Task = struct {
    task_id: Str,
    trigger: ?Str = null,
    started_ms: u64 = std.math.maxInt(u64),
    last_activity_ms: u64,
    wall_ms: u64 = 0,
    root: Stats = .{},
    children: Stats = .{},
    edited_files: []const Str = &.{},
    checks: []const Str = &.{},
    plan_done: ?bool = null,
    metadata_truncated: bool = false,
    root_edited_files: []const Str = &.{},
    child_edited_files: []const Str = &.{},
    first_root_edit_ms: ?u64 = null,

    fn newer(_: void, a: Task, b: Task) bool {
        if (a.last_activity_ms != b.last_activity_ms) return a.last_activity_ms > b.last_activity_ms;
        return std.mem.lessThan(u8, a.task_id, b.task_id);
    }

    fn merge(t: *Task, arena: Allocator, dest: *[]const Str, values: []const Str) !void {
        for (values) |value| {
            if (value.len == 0) continue;
            for (dest.*) |item| {
                if (std.mem.eql(u8, item, value)) break;
            } else {
                if (dest.len >= 32 or value.len > 512) {
                    t.metadata_truncated = true;
                    continue;
                }
                const list = try arena.alloc(Str, dest.len + 1);
                @memcpy(list[0..dest.len], dest.*);
                list[dest.len] = try arena.dupe(u8, value);
                dest.* = list;
            }
        }
    }

    fn add(t: *Task, arena: Allocator, kind: Kind, r: Record) !void {
        const child = r.depth != 0 or r.parent_id != null;
        // Children run inside root tools. Only root spans define wall time.
        if (child) {
            t.children.add(kind, r);
        } else {
            const previous_end = if (t.started_ms == std.math.maxInt(u64)) 0 else t.started_ms +| t.wall_ms;
            const end = @max(previous_end, r.started_ms +| r.elapsed_ms);
            t.started_ms = @min(t.started_ms, r.started_ms);
            t.wall_ms = end - t.started_ms;
            if (t.trigger == null) if (r.trigger) |v| {
                if (v.len <= 32) t.trigger = try arena.dupe(u8, v);
            };
            t.root.add(kind, r);
        }
        if (kind == .traces) {
            try t.merge(arena, &t.edited_files, r.edited_files);
            try t.merge(arena, if (child) &t.child_edited_files else &t.root_edited_files, r.edited_files);
            // Each task has one root. Its execution file is in script order.
            if (!child and r.edited_files.len > 0 and t.first_root_edit_ms == null) {
                t.first_root_edit_ms = (r.started_ms +| r.elapsed_ms) -| t.started_ms;
            }
            try t.merge(arena, &t.checks, r.checks);
            if (!child) if (r.plan_done) |done| {
                t.plan_done = done;
            };
        }
    }
};

const Report = struct {
    tasks: []Task,
    skipped: usize = 0,
    unreadable: usize = 0,

    fn write(r: Report, out: *Io.Writer, as_json: bool) !void {
        if (as_json) {
            try std.json.Stringify.value(r, .{}, out);
            try out.writeByte('\n');
        } else {
            if (r.tasks.len == 0) try out.writeAll("No trace activity recorded.\n");
            for (r.tasks) |t| {
                try out.writeAll("Task ");
                try std.json.Stringify.value(t.task_id, .{}, out);
                if (t.trigger) |v| {
                    try out.writeByte(' ');
                    try std.json.Stringify.value(v, .{}, out);
                }
                try out.print("  wall {d} ms\n", .{t.wall_ms});
                try t.root.text(out, "root");
                if (t.children.requests + t.children.tools > 0) try t.children.text(out, "children (separate)");
                if (t.first_root_edit_ms) |ms| try out.print("  first root edit script finished: {d} ms\n", .{ms});
                inline for (.{ "root_edited_files", "child_edited_files", "checks" }) |field| if (@field(t, field).len > 0) {
                    try out.writeAll("  " ++ field ++ ": ");
                    try std.json.Stringify.value(@field(t, field), .{}, out);
                    try out.writeByte('\n');
                };
                if (t.plan_done) |done| try out.print("  plan_done: {}\n", .{done});
                if (t.metadata_truncated) try out.writeAll("  metadata truncated\n");
            }
            if (r.skipped + r.unreadable > 0) try out.print("Skipped {d} records; {d} unreadable files.\n", .{ r.skipped, r.unreadable });
        }
        try out.flush();
    }
};

const Scan = struct {
    arena: Allocator,
    slots: []Task,
    ids: [][max_id]u8,
    report: Report,
    selecting: bool = true,

    fn record(s: *Scan, kind: Kind, r: Record) !void {
        const id = r.task_id orelse r.run_id orelse "";
        if (r.version != 1 or id.len == 0 or id.len > max_id) {
            s.report.skipped += 1;
            return;
        }
        const candidate: Task = .{ .task_id = id, .last_activity_ms = r.started_ms +| r.elapsed_ms };
        var oldest: usize = 0;
        for (s.report.tasks, 0..) |*t, i| {
            if (std.mem.eql(u8, id, t.task_id)) {
                t.last_activity_ms = @max(t.last_activity_ms, candidate.last_activity_ms);
                if (!s.selecting) try t.add(s.arena, kind, r);
                return;
            }
            if (s.selecting and Task.newer({}, s.slots[oldest], t.*)) oldest = i;
        }
        if (!s.selecting) return;
        var i = s.report.tasks.len;
        if (i < s.slots.len) {
            s.report.tasks = s.slots[0 .. i + 1];
        } else {
            if (!Task.newer({}, candidate, s.slots[oldest])) return;
            i = oldest;
        }
        @memcpy(s.ids[i][0..id.len], id);
        s.slots[i] = candidate;
        s.slots[i].task_id = s.ids[i][0..id.len];
    }

    pub fn skipped(s: *Scan, _: Str) void {
        s.report.skipped += 1;
    }

    pub fn unreadable(s: *Scan) void {
        s.report.unreadable += 1;
    }

    pub fn line(s: *Scan, scratch: Allocator, kind: Kind, text: Str) !void {
        const r = std.json.parseFromSliceLeaky(Record, scratch, text, .{ .ignore_unknown_fields = true }) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            s.report.skipped += 1;
            return;
        };
        try s.record(kind, r);
    }
};

/// Every line of every log in `path`. The sink sees one at a time and hears
/// about what couldn't be read, so no caller holds a history in memory.
pub fn eachLine(gpa: Allocator, io: Io, path: Str, kind: Kind, buf: []u8, sink: anytype) !void {
    const dir = Io.Dir.openDirAbsolute(io, path, .{ .iterate = true, .follow_symlinks = false }) catch |e| switch (e) {
        error.FileNotFound => return,
        else => return e,
    };
    defer dir.close(io);
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".jsonl") or (entry.kind != .file and entry.kind != .unknown)) continue;
        const file = dir.openFile(io, entry.name, .{ .follow_symlinks = false }) catch {
            sink.unreadable();
            continue;
        };
        defer file.close(io);
        var reader = file.readerStreaming(io, buf);
        while (true) {
            const line = reader.interface.takeDelimiter('\n') catch |e| switch (e) {
                error.StreamTooLong => {
                    sink.skipped(reader.interface.buffered());
                    _ = reader.interface.discardDelimiterInclusive('\n') catch |d| {
                        if (d != error.EndOfStream) sink.unreadable();
                        break;
                    };
                    continue;
                },
                error.ReadFailed => {
                    sink.unreadable();
                    break;
                },
            } orelse break;
            if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
            _ = scratch.reset(.retain_capacity);
            try sink.line(scratch.allocator(), kind, line);
        }
    }
}

fn collect(gpa: Allocator, arena: Allocator, io: Io, env: *const std.process.Environ.Map, last: usize) !Report {
    const slots = try arena.alloc(Task, last);
    var s: Scan = .{ .arena = arena, .slots = slots, .ids = try arena.alloc([max_id]u8, last), .report = .{ .tasks = slots[0..0] } };
    const buf = try gpa.alloc(u8, max_line);
    defer gpa.free(buf);
    const requests = try Trace.statePath(arena, env, "requests");
    const traces = try Trace.statePath(arena, env, "traces");
    for ([_]bool{ true, false }) |selecting| {
        s.selecting = selecting;
        s.report.skipped = 0;
        s.report.unreadable = 0;
        try eachLine(gpa, io, requests, .requests, buf, &s);
        try eachLine(gpa, io, traces, .traces, buf, &s);
    }
    for (s.report.tasks) |*t| {
        if (t.started_ms == std.math.maxInt(u64)) t.started_ms = t.last_activity_ms;
    }
    std.mem.sort(Task, s.report.tasks, {}, Task.newer);
    return s.report;
}

pub fn run(gpa: Allocator, arena: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Io.Writer, err: *Io.Writer, last: usize, as_json: bool) !u8 {
    const report = collect(gpa, arena, io, env, last) catch |e| {
        try err.print("cinnamon: cannot read trace history ({t})\n", .{e});
        try err.flush();
        return 1;
    };
    try report.write(out, as_json);
    return 0;
}

test "trace analyze selects across logs, isolates children and never prints payloads" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var mem = std.heap.ArenaAllocator.init(testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("XDG_STATE_HOME", try tmp.dir.realPathFileAlloc(io, ".", a));
    try tmp.dir.createDirPath(io, "cinnamon/requests");
    try tmp.dir.createDirPath(io, "cinnamon/traces");
    try tmp.dir.writeFile(io, .{ .sub_path = "cinnamon/requests/a.jsonl", .data =
        \\{"run_id":"r","task_id":"new","started_ms":1,"elapsed_ms":40,"ok":true,"first_content_ms":20,"tokens":{"input":100,"cache_read":30}}
        \\{"run_id":"r","task_id":"other","started_ms":100,"elapsed_ms":20,"ok":true}
        \\{"run_id":"legacy","started_ms":200,"elapsed_ms":10,"ok":true}
        \\{"run_id":"r","task_id":"new","started_ms":50,"elapsed_ms":10,"ok":false}
        \\{"run_id":"r","task_id":"new","started_ms":61,"elapsed_ms":100,"depth":1,"ok":false}
        \\bad json
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "cinnamon/traces/b.jsonl", .data =
        \\{"task_id":"new","started_ms":61,"elapsed_ms":200,"ok":false,"arguments":"SECRET","output":"SECRET\n","edited_files":["a","a"],"checks":["test"],"plan_done":true}
        \\{"task_id":"new","started_ms":80,"elapsed_ms":99,"parent_id":"p","ok":true,"output":"child"}
        \\{"task_id":
    });
    const report = try collect(testing.allocator, a, io, &env, 2);
    try testing.expectEqual(2, report.tasks.len);
    try testing.expectEqual(2, report.skipped);
    try testing.expectEqualStrings("legacy", report.tasks[1].task_id);
    const t = report.tasks[0];
    try testing.expectEqualStrings("new", t.task_id);
    try testing.expectEqual(260, t.wall_ms);
    try testing.expectEqual(2, t.root.requests);
    try testing.expectEqual(50, t.root.request_ms);
    try testing.expectEqual(1, t.root.request_failures);
    try testing.expectEqual(1, t.root.tool_failures);
    try testing.expectEqual(7, t.root.output_bytes);
    try testing.expectEqual(30, t.root.cache_pct.?);
    try testing.expectEqual(20, t.root.first_content_ms.?);
    try testing.expectEqual(100, t.children.request_ms);
    try testing.expectEqual(99, t.children.tool_ms);
    try testing.expectEqual(1, t.edited_files.len);
    try testing.expectEqualStrings("test", t.checks[0]);
    try testing.expect(t.plan_done.?);
    for ([_]bool{ true, false }) |as_json| {
        var out: Io.Writer.Allocating = .init(a);
        try report.write(&out.writer, as_json);
        try testing.expect(std.mem.find(u8, out.written(), "SECRET") == null);
        if (as_json) _ = try std.json.parseFromSliceLeaky(std.json.Value, a, out.written(), .{});
    }
}

test "trace analyze weights cache by reported input and first content by sample" {
    var s: Stats = .{};
    s.add(.requests, .{ .started_ms = 0, .elapsed_ms = 20, .ok = true, .tokens = .{ .input = 100, .cache_read = 80 }, .first_content_ms = 0 });
    s.add(.requests, .{ .started_ms = 20, .elapsed_ms = 20, .ok = true, .tokens = .{ .input = 300, .cache_read = 0 }, .first_content_ms = 20 });
    s.add(.requests, .{ .started_ms = 40, .elapsed_ms = 20, .ok = true, .tokens = .{ .input = 100 } });
    try std.testing.expectEqual(20, s.cache_pct.?);
    try std.testing.expectEqual(10, s.first_content_ms.?);
    try std.testing.expectEqual(500, s.input_tokens);
}

test "paired cache samples and root-only first edit timing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var task: Task = .{ .task_id = "t", .last_activity_ms = 90 };
    try task.add(a, .requests, .{ .started_ms = 10, .elapsed_ms = 10, .ok = true, .stable_prefix_bytes = 8192, .tokens = .{ .input = 3000, .cache_read = 0 } });
    try task.add(a, .requests, .{ .started_ms = 20, .elapsed_ms = 10, .ok = true, .stable_prefix_bytes = 8192, .tokens = .{ .input = 3100 } });
    try task.add(a, .traces, .{ .started_ms = 35, .elapsed_ms = 10, .ok = true, .depth = 1, .edited_files = &.{"private"} });
    try task.add(a, .traces, .{ .started_ms = 30, .elapsed_ms = 60, .ok = true, .edited_files = &.{"local"} });
    try std.testing.expectEqual(1, task.root.shared_prefix_reports);
    try std.testing.expectEqual(1, task.root.shared_prefix_zero_reads);
    try std.testing.expectEqual(80, task.first_root_edit_ms.?);
    try std.testing.expectEqualStrings("private", task.child_edited_files[0]);
    try std.testing.expectEqualStrings("local", task.root_edited_files[0]);
}

test "trace analyze separates routed attempts and successful measurements by scope" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var task: Task = .{ .task_id = "t", .last_activity_ms = 100 };
    const requests =
        \\{"started_ms":0,"elapsed_ms":20,"ok":true,"prompt_cache_routed":true,"first_content_ms":10,"tokens":{"input":100,"cache_read":80}}
        \\{"started_ms":20,"elapsed_ms":20,"ok":false,"prompt_cache_routed":true,"first_content_ms":19,"tokens":{"input":500,"cache_read":500}}
        \\{"started_ms":40,"elapsed_ms":20,"ok":true,"prompt_cache_routed":true,"first_content_ms":0,"tokens":{"input":300,"cache_read":0}}
        \\{"started_ms":60,"elapsed_ms":10,"ok":true,"prompt_cache_routed":false,"first_content_ms":9,"tokens":{"input":100}}
        \\{"started_ms":70,"elapsed_ms":10,"ok":true,"first_content_ms":1,"tokens":{"input":100,"cache_read":90}}
        \\{"started_ms":80,"elapsed_ms":10,"ok":true,"depth":1,"prompt_cache_routed":false,"tokens":{"input":50,"cache_read":25}}
    ;
    var lines = std.mem.tokenizeScalar(u8, requests, '\n');
    while (lines.next()) |line| try task.add(a, .requests, try std.json.parseFromSliceLeaky(Record, a, line, .{}));
    try testing.expectEqual(5, task.root.requests);
    try testing.expectEqual(3, task.root.routed.attempts);
    try testing.expectEqual(2, task.root.routed.first_content_samples);
    try testing.expectEqual(5, task.root.routed.first_content_ms.?);
    try testing.expectEqual(80, task.root.routed.cache_read_tokens);
    try testing.expectEqual(400, task.root.routed.cache_input_tokens);
    try testing.expectEqual(20, task.root.routed.cache_pct.?);
    try testing.expectEqual(1, task.root.unrouted.attempts);
    try testing.expectEqual(9, task.root.unrouted.first_content_ms.?);
    try testing.expect(task.root.unrouted.cache_pct == null);
    try testing.expectEqual(0, task.children.routed.attempts);
    try testing.expectEqual(1, task.children.unrouted.attempts);
    try testing.expectEqual(50, task.children.unrouted.cache_pct.?);
    var out: Io.Writer.Allocating = .init(a);
    try task.children.text(&out.writer, "children");
    try testing.expect(std.mem.find(u8, out.written(), "    routed:") == null);
    try testing.expect(std.mem.find(u8, out.written(), "    unrouted:") != null);
}
