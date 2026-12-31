//! A separate headless `cinnamon --serve` loop that classifies `execute`
//! calls as they start and summarizes what happened when they finish.
//!
//! All communication runs over non-blocking JSONL pipes polled alongside
//! the terminal, so the main agent loop never waits on classification and
//! never adds these calls to its own conversation context.

const std = @import("std");
const posix = std.posix;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = std.Io.Writer;
const json = @import("../core/json.zig");

pub const Phase = enum { start, end };

pub const Result = struct {
    id: u64,
    phase: Phase,
    label: []const u8 = "",
    outcome: []const u8 = "",
    ok: bool = false,
};

pub const Config = struct {
    enabled: bool = false,
    provider: []const u8 = "",
    model: []const u8 = "",
    /// Set by tests to drive a mock JSONL server instead of `ownExe()`.
    command: ?[]const []const u8 = null,

    pub fn fromEnv(env: *const std.process.Environ.Map) Config {
        return fromSettings(false, "", "", env);
    }

    pub fn fromSettings(saved_on: bool, saved_provider: []const u8, saved_model: []const u8, env: *const std.process.Environ.Map) Config {
        const flag = env.get("CINNAMON_CLASSIFY") orelse "";
        const env_provider = env.get("CINNAMON_CLASSIFY_PROVIDER") orelse "";
        const env_model = env.get("CINNAMON_CLASSIFY_MODEL") orelse "";
        const off = std.mem.eql(u8, flag, "0") or std.ascii.eqlIgnoreCase(flag, "off") or std.ascii.eqlIgnoreCase(flag, "false");
        const on = std.mem.eql(u8, flag, "1") or std.ascii.eqlIgnoreCase(flag, "on") or std.ascii.eqlIgnoreCase(flag, "true");
        return .{
            .enabled = if (off) false else if (on) true else if (env_provider.len > 0 or env_model.len > 0) true else saved_on,
            .provider = if (env_provider.len > 0) env_provider else saved_provider,
            .model = if (env_model.len > 0) env_model else saved_model,
        };
    }
};

const system_prompt =
    "You classify shell tool calls for a terminal UI. Reply with strict JSON only, no markdown fences.\n" ++
    "- For PHASE: start, return {\"label\":\"<3-8 word plain phrase of what the command does>\"}\n" ++
    "- For PHASE: end, return {\"label\":\"<3-8 word plain phrase>\",\"outcome\":\"<3-10 word plain phrase of what happened>\"}\n" ++
    "Be concrete and brief. Never repeat secrets, API keys, or tokens.";

const max_queue = 32;
const max_label_bytes = 120;
const max_outcome_bytes = 160;
const max_script_start = 2400;
const max_script_end = 1400;
const max_output_end = 1800;
const max_line_bytes = 64 * 1024;
const max_failures = 3;

const Request = struct {
    id: u64,
    phase: Phase,
    payload: []u8,
};

pub const Classifier = struct {
    gpa: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    config: Config,
    /// Updated when the interactive session switches provider/model.
    active_provider: []const u8 = "",
    active_model: []const u8 = "",
    child: ?std.process.Child = null,
    spawn_provider: std.ArrayList(u8) = .empty,
    spawn_model: std.ArrayList(u8) = .empty,
    stdout_buf: std.ArrayList(u8) = .empty,
    stderr_buf: std.ArrayList(u8) = .empty,
    stdout_closed: bool = false,
    stderr_closed: bool = false,
    queue: std.ArrayList(Request) = .empty,
    inflight: ?struct { id: u64, phase: Phase } = null,
    system_sent: bool = false,
    failures: usize = 0,
    disabled: bool = false,
    next_id: u64 = 1,

    pub fn init(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, config: Config) Classifier {
        return .{
            .gpa = gpa,
            .io = io,
            .env = env,
            .config = config,
        };
    }

    pub fn deinit(c: *Classifier) void {
        c.stopChild();
        for (c.queue.items) |req| c.gpa.free(req.payload);
        c.queue.deinit(c.gpa);
        c.stdout_buf.deinit(c.gpa);
        c.stderr_buf.deinit(c.gpa);
        c.spawn_provider.deinit(c.gpa);
        c.spawn_model.deinit(c.gpa);
    }

    pub fn active(c: *const Classifier) bool {
        return c.config.enabled and !c.disabled;
    }

    pub fn inFlight(c: *const Classifier) bool {
        return c.inflight != null or c.queue.items.len > 0;
    }

    /// Reserve a correlation ID for an `execute` call even if the
    /// classifier is currently disabled, so the UI entry has a stable ID.
    pub fn allocId(c: *Classifier) u64 {
        const id = c.next_id;
        c.next_id += 1;
        return id;
    }

    pub fn setActiveModel(c: *Classifier, provider: []const u8, model: []const u8) void {
        c.active_provider = provider;
        c.active_model = model;
    }

    pub fn enqueueStart(c: *Classifier, id: u64, summary: []const u8, raw_args: []const u8) void {
        if (!c.active()) return;
        const payload = buildStartRequest(c.gpa, summary, raw_args) catch return;
        c.enqueue(id, .start, payload);
    }

    pub fn enqueueEnd(c: *Classifier, id: u64, ok: bool, elapsed_ms: ?u64, summary: []const u8, label: []const u8, raw_args: []const u8, output: []const u8) void {
        if (!c.active()) return;
        const payload = buildEndRequest(c.gpa, ok, elapsed_ms, summary, label, raw_args, output) catch return;
        c.enqueue(id, .end, payload);
    }

    fn enqueue(c: *Classifier, id: u64, phase: Phase, payload: []u8) void {
        // If an un-sent start request for this call is still queued when
        // the call already finished, drop the stale start.
        if (phase == .end) {
            var i: usize = 0;
            while (i < c.queue.items.len) {
                if (c.queue.items[i].id == id and c.queue.items[i].phase == .start) {
                    c.gpa.free(c.queue.items[i].payload);
                    _ = c.queue.orderedRemove(i);
                } else i += 1;
            }
        }
        // Keep the queue bounded by dropping the oldest queued request.
        if (c.queue.items.len >= max_queue) {
            c.gpa.free(c.queue.items[0].payload);
            _ = c.queue.orderedRemove(0);
        }
        c.queue.append(c.gpa, .{ .id = id, .phase = phase, .payload = payload }) catch {
            c.gpa.free(payload);
            return;
        };
        c.pumpSend();
    }

    /// Non-blocking poll: drains any completed replies into `out`,
    /// handles child exit, and dispatches the next queued request.
    /// Caller owns `label` and `outcome` slices in `out` when allocated
    /// via `arena`.
    pub fn poll(c: *Classifier, arena: Allocator, out: *std.ArrayList(Result)) void {
        if (!c.active() and c.child == null) return;
        if (c.child != null) {
            c.readAvailable();
            while (c.takeLine()) |line| {
                defer c.gpa.free(line);
                if (c.handleLine(arena, line)) |res| {
                    out.append(arena, res) catch {};
                }
            }
            if (c.stdout_closed) {
                c.stopChild();
                if (c.inflight) |req| {
                    c.inflight = null;
                    c.noteFailure();
                    out.append(arena, .{ .id = req.id, .phase = req.phase, .ok = false }) catch {};
                }
            }
        }
        c.pumpSend();
    }

    fn desiredProvider(c: *const Classifier) []const u8 {
        if (c.config.provider.len > 0) return c.config.provider;
        return c.active_provider;
    }

    fn desiredModel(c: *const Classifier) []const u8 {
        if (c.config.model.len > 0) return c.config.model;
        return c.active_model;
    }

    fn ensureChild(c: *Classifier) bool {
        if (!c.active()) return false;
        const want_provider = c.desiredProvider();
        const want_model = c.desiredModel();
        if (c.child != null) {
            // Restart only between requests when the user switched models.
            if (c.inflight == null and
                c.config.command == null and
                (!std.mem.eql(u8, c.spawn_provider.items, want_provider) or
                    !std.mem.eql(u8, c.spawn_model.items, want_model)))
            {
                c.stopChild();
            } else return true;
        }

        var child_env = c.env.clone(c.gpa) catch return false;
        defer child_env.deinit();
        child_env.put("CINNAMON_TRACE", "0") catch {};
        child_env.put("CINNAMON_CLASSIFY", "0") catch {};

        var argv_buf: [16][]const u8 = undefined;
        const argv: []const []const u8 = if (c.config.command) |cmd| cmd else blk: {
            var n: usize = 0;
            argv_buf[n] = @import("platform").ownExe();
            n += 1;
            argv_buf[n] = "--serve";
            n += 1;
            argv_buf[n] = "--json-object";
            n += 1;
            argv_buf[n] = "--max-tokens";
            n += 1;
            argv_buf[n] = "96";
            n += 1;
            if (want_provider.len > 0) {
                argv_buf[n] = "--provider";
                n += 1;
                argv_buf[n] = want_provider;
                n += 1;
            }
            if (want_model.len > 0) {
                argv_buf[n] = "--model";
                n += 1;
                argv_buf[n] = want_model;
                n += 1;
            }
            break :blk argv_buf[0..n];
        };

        c.child = std.process.spawn(c.io, .{
            .argv = argv,
            .environ_map = &child_env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = 0,
        }) catch {
            c.noteFailure();
            return false;
        };
        c.stdout_closed = false;
        c.stderr_closed = false;
        c.system_sent = false;
        c.stdout_buf.clearRetainingCapacity();
        c.stderr_buf.clearRetainingCapacity();
        c.spawn_provider.clearRetainingCapacity();
        c.spawn_provider.appendSlice(c.gpa, want_provider) catch {};
        c.spawn_model.clearRetainingCapacity();
        c.spawn_model.appendSlice(c.gpa, want_model) catch {};
        return true;
    }

    fn stopChild(c: *Classifier) void {
        if (c.child) |*child| {
            child.kill(c.io);
            c.child = null;
        }
        c.stdout_closed = true;
        c.stderr_closed = true;
        c.system_sent = false;
        c.stdout_buf.clearRetainingCapacity();
        c.stderr_buf.clearRetainingCapacity();
    }

    fn noteFailure(c: *Classifier) void {
        c.failures += 1;
        if (c.failures >= max_failures) c.disabled = true;
    }

    fn pumpSend(c: *Classifier) void {
        if (c.inflight != null or c.queue.items.len == 0) return;
        if (!c.ensureChild()) {
            // Drain queued items when permanently disabled.
            if (c.disabled) {
                for (c.queue.items) |req| c.gpa.free(req.payload);
                c.queue.clearRetainingCapacity();
            }
            return;
        }
        const req = c.queue.orderedRemove(0);
        defer c.gpa.free(req.payload);
        var line: Writer.Allocating = .init(c.gpa);
        defer line.deinit();
        const w = &line.writer;
        w.writeAll("{\"reset\":true") catch return;
        if (!c.system_sent) json.field(w, "system", system_prompt) catch return;
        json.field(w, "prompt", req.payload) catch return;
        w.writeAll("}\n") catch return;

        const stdin = c.child.?.stdin orelse {
            c.stopChild();
            c.noteFailure();
            return;
        };
        stdin.writeStreamingAll(c.io, line.written()) catch {
            c.stopChild();
            c.noteFailure();
            return;
        };
        c.system_sent = true;
        c.inflight = .{ .id = req.id, .phase = req.phase };
    }

    fn readAvailable(c: *Classifier) void {
        const child = &(c.child orelse return);
        var fds: [2]posix.pollfd = .{
            .{ .fd = if (!c.stdout_closed and child.stdout != null) child.stdout.?.handle else -1, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = if (!c.stderr_closed and child.stderr != null) child.stderr.?.handle else -1, .events = posix.POLL.IN, .revents = 0 },
        };
        if (fds[0].fd < 0 and fds[1].fd < 0) return;
        // Loop while data is immediately readable so a full reply arrives in one poll.
        while (true) {
            fds[0].revents = 0;
            fds[1].revents = 0;
            const ready = posix.poll(&fds, 0) catch return;
            if (ready == 0) return;
            var progressed = false;
            if (fds[0].revents != 0) {
                var buf: [4096]u8 = undefined;
                const n = posix.read(fds[0].fd, &buf) catch 0;
                if (n == 0) {
                    c.stdout_closed = true;
                    fds[0].fd = -1;
                } else {
                    progressed = true;
                    if (c.stdout_buf.items.len + n <= max_line_bytes) {
                        c.stdout_buf.appendSlice(c.gpa, buf[0..n]) catch {};
                    } else {
                        c.stdout_buf.clearRetainingCapacity();
                    }
                }
            }
            if (fds[1].revents != 0) {
                var buf: [1024]u8 = undefined;
                const n = posix.read(fds[1].fd, &buf) catch 0;
                if (n == 0) {
                    c.stderr_closed = true;
                    fds[1].fd = -1;
                } else {
                    progressed = true;
                    // Discard stderr after a small cap so the pipe never blocks the child.
                    if (c.stderr_buf.items.len < 4096) {
                        const keep = @min(n, 4096 - c.stderr_buf.items.len);
                        c.stderr_buf.appendSlice(c.gpa, buf[0..keep]) catch {};
                    }
                }
            }
            if (!progressed) return;
        }
    }

    fn takeLine(c: *Classifier) ?[]u8 {
        const nl = std.mem.findScalar(u8, c.stdout_buf.items, '\n') orelse return null;
        const line = c.gpa.dupe(u8, c.stdout_buf.items[0..nl]) catch return null;
        c.stdout_buf.replaceRangeAssumeCapacity(0, nl + 1, &.{});
        return line;
    }

    fn handleLine(c: *Classifier, arena: Allocator, raw: []const u8) ?Result {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) return null;
        const ServeEvent = struct {
            type: []const u8 = "",
            text: []const u8 = "",
        };
        const ev = std.json.parseFromSliceLeaky(ServeEvent, arena, line, .{ .ignore_unknown_fields = true }) catch return null;
        if (std.mem.eql(u8, ev.type, "turn")) {
            const req = c.inflight orelse return null;
            c.inflight = null;
            c.failures = 0;
            const parsed = parseReply(arena, ev.text);
            return .{
                .id = req.id,
                .phase = req.phase,
                .label = parsed.label,
                .outcome = parsed.outcome,
                .ok = parsed.label.len > 0 or parsed.outcome.len > 0,
            };
        }
        if (std.mem.eql(u8, ev.type, "error")) {
            const req = c.inflight orelse return null;
            c.inflight = null;
            c.noteFailure();
            return .{ .id = req.id, .phase = req.phase, .ok = false };
        }
        return null;
    }
};

/// Pulls the `script` (or `command`) string out of tool call JSON arguments,
/// falling back to the raw trimmed text when not valid JSON.
pub fn extractScript(arena: Allocator, raw_args: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw_args, " \t\r\n");
    if (trimmed.len == 0) return "";
    if (trimmed[0] != '{') return trimmed;
    const Args = struct {
        script: ?[]const u8 = null,
        command: ?[]const u8 = null,
        query: ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSliceLeaky(Args, arena, trimmed, .{ .ignore_unknown_fields = true }) catch return trimmed;
    if (parsed.script) |s| return std.mem.trim(u8, s, " \t\r\n");
    if (parsed.command) |s| return std.mem.trim(u8, s, " \t\r\n");
    if (parsed.query) |s| return std.mem.trim(u8, s, " \t\r\n");
    return trimmed;
}

pub fn buildStartRequest(gpa: Allocator, summary: []const u8, raw_args: []const u8) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const script = extractScript(arena.allocator(), raw_args);
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("PHASE: start\nTOOL: execute\n");
    if (summary.len > 0) try w.print("SUMMARY: {s}\n", .{clipHead(summary, 320)});
    if (script.len > 0) try w.print("SCRIPT:\n{s}", .{clipHead(script, max_script_start)});
    return out.toOwnedSlice();
}

pub fn buildEndRequest(gpa: Allocator, ok: bool, elapsed_ms: ?u64, summary: []const u8, label: []const u8, raw_args: []const u8, output: []const u8) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const script = extractScript(arena.allocator(), raw_args);
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    try w.print("PHASE: end\nTOOL: execute\nSTATUS: {s}\n", .{if (ok) "ok" else "failed"});
    if (elapsed_ms) |ms| try w.print("DURATION: {d}ms\n", .{ms});
    if (summary.len > 0) try w.print("SUMMARY: {s}\n", .{clipHead(summary, 320)});
    if (label.len > 0) try w.print("LABEL: {s}\n", .{clipHead(label, max_label_bytes)});
    if (script.len > 0) try w.print("SCRIPT:\n{s}\n", .{clipHead(script, max_script_end)});
    if (output.len > 0) try w.print("OUTPUT:\n{s}", .{clipTail(output, max_output_end)});
    return out.toOwnedSlice();
}

pub const ParsedReply = struct {
    label: []const u8 = "",
    outcome: []const u8 = "",
};

/// Parses strict JSON, markdown-fenced JSON, or a bare short line.
pub fn parseReply(arena: Allocator, text: []const u8) ParsedReply {
    var body = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.startsWith(u8, body, "```")) {
        if (std.mem.findScalar(u8, body, '\n')) |nl| {
            body = body[nl + 1 ..];
            if (std.mem.findLast(u8, body, "```")) |close| {
                body = std.mem.trim(u8, body[0..close], " \t\r\n");
            }
        }
    }
    const Reply = struct {
        label: ?[]const u8 = null,
        outcome: ?[]const u8 = null,
    };
    if (std.mem.findScalar(u8, body, '{')) |start| {
        if (std.mem.findScalarLast(u8, body, '}')) |end| {
            if (end >= start) {
                if (std.json.parseFromSliceLeaky(Reply, arena, body[start .. end + 1], .{ .ignore_unknown_fields = true })) |r| {
                    return .{
                        .label = sanitize(arena, r.label orelse "", max_label_bytes),
                        .outcome = sanitize(arena, r.outcome orelse "", max_outcome_bytes),
                    };
                } else |_| {}
            }
        }
    }
    return .{ .label = sanitize(arena, body, max_label_bytes) };
}

fn sanitize(arena: Allocator, raw: []const u8, max_bytes: usize) []const u8 {
    var buf: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var pending_space = false;
    while (i < raw.len and buf.items.len < max_bytes) {
        const ch = raw[i];
        // Skip CSI / OSC ANSI escapes if any slipped in.
        if (ch == 0x1b and i + 1 < raw.len) {
            i += 2;
            if (raw[i - 1] == '[') {
                while (i < raw.len and (raw[i] < 0x40 or raw[i] > 0x7e)) i += 1;
                if (i < raw.len) i += 1;
            } else if (raw[i - 1] == ']') {
                while (i < raw.len and raw[i] != 0x07) {
                    if (raw[i] == 0x1b and i + 1 < raw.len and raw[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                    i += 1;
                }
                if (i < raw.len and raw[i] == 0x07) i += 1;
            }
            continue;
        }
        if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') {
            pending_space = buf.items.len > 0;
            i += 1;
            continue;
        }
        if (ch < 0x20 or ch == 0x7f) {
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(ch) catch 1;
        if (i + seq_len > raw.len) break;
        const extra = @as(usize, @intFromBool(pending_space)) + seq_len;
        if (buf.items.len + extra > max_bytes) break;
        if (pending_space) buf.append(arena, ' ') catch return "";
        pending_space = false;
        buf.appendSlice(arena, raw[i .. i + seq_len]) catch return "";
        i += seq_len;
    }
    return buf.items;
}

pub fn clipHead(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var end = max_bytes;
    while (end > 0 and s[end] & 0xC0 == 0x80) end -= 1;
    return s[0..end];
}

pub fn clipTail(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var start = s.len - max_bytes;
    while (start < s.len and s[start] & 0xC0 == 0x80) start += 1;
    return s[start..];
}

const testing = std.testing;

test "parseReply handles strict JSON, fenced JSON, ANSI, and bare text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const strict = parseReply(a, "{\"label\":\"Sync scene3d tests\",\"outcome\":\"build.zig fmt passed\"}");
    try testing.expectEqualStrings("Sync scene3d tests", strict.label);
    try testing.expectEqualStrings("build.zig fmt passed", strict.outcome);

    const fenced = parseReply(a, "```json\n{\"label\":\"Run\\n\\u001b[31mtests\\u001b[0m\",\"outcome\":\"1 failed\"}\n```");
    try testing.expectEqualStrings("Run tests", fenced.label);
    try testing.expectEqualStrings("1 failed", fenced.outcome);

    const bare = parseReply(a, "  Check formatting\n\n");
    try testing.expectEqualStrings("Check formatting", bare.label);
    try testing.expectEqualStrings("", bare.outcome);
}

test "extractScript unwraps JSON execute arguments" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings("zig build test", extractScript(a, "{\"script\":\"zig build test\\n\"}"));
    try testing.expectEqualStrings("ls -la", extractScript(a, "{\"command\":\"ls -la\"}"));
    try testing.expectEqualStrings("raw text", extractScript(a, "raw text"));
}

test "build requests include phase, status, summary, and clipped tail" {
    const start = try buildStartRequest(testing.allocator, "zig build", "{\"script\":\"zig build test\"}");
    defer testing.allocator.free(start);
    try testing.expect(std.mem.find(u8, start, "PHASE: start") != null);
    try testing.expect(std.mem.find(u8, start, "SUMMARY: zig build") != null);
    try testing.expect(std.mem.find(u8, start, "zig build test") != null);

    const end = try buildEndRequest(testing.allocator, false, 1100, "m.verify scene3d", "Run scene3d tests", "{\"script\":\"zig build test-scene3d\"}", "line1\n+- run python3 failure");
    defer testing.allocator.free(end);
    try testing.expect(std.mem.find(u8, end, "STATUS: failed") != null);
    try testing.expect(std.mem.find(u8, end, "DURATION: 1100ms") != null);
    try testing.expect(std.mem.find(u8, end, "LABEL: Run scene3d tests") != null);
    try testing.expect(std.mem.find(u8, end, "+- run python3 failure") != null);
}

test "enqueueEnd supersedes queued start for the same call id" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    // Keep disabled so no child spawns; test queue logic directly.
    var c = Classifier.init(testing.allocator, testing.io, &env, .{ .enabled = false });
    defer c.deinit();
    c.inflight = .{ .id = 1, .phase = .start };
    c.config.enabled = true;
    c.enqueueStart(2, "cmd", "{\"script\":\"echo hi\"}");
    try testing.expectEqual(@as(usize, 1), c.queue.items.len);
    try testing.expectEqual(Phase.start, c.queue.items[0].phase);
    c.enqueueEnd(2, true, 500, "cmd", "", "{\"script\":\"echo hi\"}", "hi");
    try testing.expectEqual(@as(usize, 1), c.queue.items.len);
    try testing.expectEqual(Phase.end, c.queue.items[0].phase);
}

test "Config.fromSettings respects saved values and env overrides" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();

    const saved_on = Config.fromSettings(true, "groq", "fast-m", &env);
    try testing.expect(saved_on.enabled);
    try testing.expectEqualStrings("groq", saved_on.provider);
    try testing.expectEqualStrings("fast-m", saved_on.model);

    try env.put("CINNAMON_CLASSIFY", "0");
    const env_off = Config.fromSettings(true, "groq", "fast-m", &env);
    try testing.expect(!env_off.enabled);

    _ = env.swapRemove("CINNAMON_CLASSIFY");
    try env.put("CINNAMON_CLASSIFY_MODEL", "override-m");
    const env_model = Config.fromSettings(false, "", "", &env);
    try testing.expect(env_model.enabled);
    try testing.expectEqualStrings("override-m", env_model.model);
}

test "persistent classifier communicates with a mock --serve JSONL subprocess" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const mock = [_][]const u8{
        "/bin/sh",
        "-c",
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *"PHASE: start"*) printf '%s\n' '{"type":"turn","text":"{\"label\":\"Sync scene3d tests\"}"}' ;;
        \\    *"PHASE: end"*) printf '%s\n' '{"type":"turn","text":"{\"label\":\"Sync scene3d tests\",\"outcome\":\"test-scene3d failed in python3\"}"}' ;;
        \\  esac
        \\done
        ,
    };
    var c = Classifier.init(testing.allocator, testing.io, &env, .{ .enabled = true, .command = &mock });
    defer c.deinit();

    const id = c.allocId();
    c.enqueueStart(id, "m.vfs run ...", "{\"script\":\"m.vfs run foo zig build\"}");

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var results: std.ArrayList(Result) = .empty;
    var tries: usize = 0;
    while (results.items.len == 0 and tries < 200) : (tries += 1) {
        c.poll(arena.allocator(), &results);
        if (results.items.len == 0) try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    try testing.expectEqual(@as(usize, 1), results.items.len);
    try testing.expect(results.items[0].ok);
    try testing.expectEqual(id, results.items[0].id);
    try testing.expectEqual(Phase.start, results.items[0].phase);
    try testing.expectEqualStrings("Sync scene3d tests", results.items[0].label);

    results.clearRetainingCapacity();
    c.enqueueEnd(id, false, 1100, "m.verify scene3d", "Sync scene3d tests", "{\"script\":\"zig build test-scene3d\"}", "run python3 failure");
    tries = 0;
    while (results.items.len == 0 and tries < 200) : (tries += 1) {
        c.poll(arena.allocator(), &results);
        if (results.items.len == 0) try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    try testing.expectEqual(@as(usize, 1), results.items.len);
    try testing.expect(results.items[0].ok);
    try testing.expectEqual(Phase.end, results.items[0].phase);
    try testing.expectEqualStrings("test-scene3d failed in python3", results.items[0].outcome);
}
