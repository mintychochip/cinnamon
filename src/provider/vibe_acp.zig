//! Mistral Vibe over the Agent Client Protocol: one `vibe-acp` process kept
//! alive across turns, speaking JSON-RPC 2.0 NDJSON on stdin and stdout.
//!
//! Vibe holds its own Mistral AI Studio login, prompt, tools and session state.
//! Following the OMP `mistral-vibe` extension:
//! - Model discovery reads `session.configOptions[id="model"]` (with `_meta.thinking_levels`).
//! - Model and thinking are configured via `session/set_config_option` (`configId` `"model"` / `"thinking"`).
//! - `usage_update` reports live `used` context size and *cumulative* session
//!   counters in `_meta` (`promptTokens`, `completionTokens`, `cachedTokens`);
//!   each turn bills only the delta against the baseline taken before `session/prompt`.
//! - `session/request_permission` honors `MISTRAL_VIBE_APPROVAL` (`allow` | `deny` | `ask`).

const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const linux = @import("platform").linux;
const tui = @import("tui");
const interrupt = @import("../core/interrupt.zig");
const json = @import("../core/json.zig");
const Output = @import("../ui/output.zig").Output;
const image = @import("../ui/image.zig");
const change = @import("../tools/change.zig");
const memguard = @import("../tools/memguard.zig");
const mcp_serve = @import("../tools/mcp/serve.zig");
const stopTree = @import("../tools/tools.zig").killTree;
const antigravity = @import("antigravity.zig");
const acp_retry = @import("acp_retry.zig");
const thinking = @import("thinking.zig");
const muse = @import("muse.zig");
const member = muse.member;
const string = muse.string;
const count = antigravity.count;

pub const id = "mistral-vibe";
pub const not_installed = "the vibe-acp command isn't installed; install Mistral Vibe, then run cin login mistral-vibe";

const initialize = "{\"protocolVersion\":1,\"clientCapabilities\":{},\"clientInfo\":{\"name\":\"cinnamon\",\"title\":\"Cinnamon\",\"version\":\"0.0.1\"}}";
const grace_ms = 4000;
const poll_ms = 50;
const discovery_wait_ms = 10_000;
const default_window: u64 = 400_000;

pub const Turn = struct {
    conversation: ?[]const u8 = null,
    model: []const u8,
    prompt: []const u8,
    images: []const []const u8 = &.{},
    level: thinking.Level = .auto,
    env: ?*const std.process.Environ.Map = null,
    /// Idle silence watchdog in ms; 0 disables.
    stall_ms: u32 = acp_retry.default_stall_ms,
};

pub const Stats = struct {
    used: u64 = 0,
    size: u64 = 0,
    prompt: u64 = 0,
    completion: u64 = 0,
    cached: u64 = 0,
};

/// Resolves the `vibe-acp` executable name from `MISTRAL_VIBE_ACP` or default.
pub fn command(env: ?*const std.process.Environ.Map) []const u8 {
    if (env) |m| {
        if (m.get("MISTRAL_VIBE_ACP")) |val| {
            const trimmed = std.mem.trim(u8, val, " \t\r\n");
            if (trimmed.len > 0) return trimmed;
        }
    }
    return "vibe-acp";
}

/// Runs `vibe --setup` on this terminal for interactive Mistral sign-in.
pub fn login(io: Io) !bool {
    var child = try std.process.spawn(io, .{ .argv = &.{ "env", "vibe", "--setup" } });
    return (try child.wait(io)).success();
}

pub const Models = union(enum) { missing, failed: []const u8, listed: []const u8 };

/// Queries `vibe-acp` for its live model list via `initialize` + `session/new`.
pub fn models(gpa: Allocator, arena: Allocator, io: Io, env: *const std.process.Environ.Map, levels: bool) !Models {
    const exe = command(env);
    var child = std.process.spawn(io, .{
        .argv = &.{ "env", exe },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = if (comptime platform.is_windows) null else 0,
    }) catch return .missing;
    defer {
        // Cleared as they close: `wait` closes what the child still holds,
        // and closing a pipe twice is a use-after-free the runtime traps.
        if (child.stdin) |f| {
            f.close(io);
            child.stdin = null;
        }
        if (child.stdout) |f| {
            f.close(io);
            child.stdout = null;
        }
        if (comptime platform.is_windows) child.kill(io) else {
            _ = linux.kill(child.id.?, .TERM);
            _ = child.wait(io) catch {};
        }
    }
    const cwd = std.process.currentPathAlloc(io, arena) catch ".";
    const init_msg = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":" ++ initialize ++ "}\n";
    var new_msg: Io.Writer.Allocating = .init(arena);
    try new_msg.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{\"cwd\":");
    try json.string(&new_msg.writer, cwd);
    try new_msg.writer.writeAll(",\"mcpServers\":[]}}\n");

    child.stdin.?.writeStreamingAll(io, init_msg) catch return .missing;
    const init_reply = readReply(gpa, arena, platform.fdOfHandle(child.stdout.?.handle), 1, discovery_wait_ms) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{ .failed = "vibe-acp didn't answer initialize" },
    } orelse return .missing;
    if (member(init_reply, "error") != null) return .{ .failed = "vibe-acp refused initialize" };

    child.stdin.?.writeStreamingAll(io, new_msg.written()) catch return .{ .failed = "vibe-acp closed before session/new" };
    const sess_reply = readReply(gpa, arena, platform.fdOfHandle(child.stdout.?.handle), 2, discovery_wait_ms) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{ .failed = "vibe-acp didn't answer session/new" },
    } orelse return .{ .failed = "vibe-acp closed before listing models" };
    if (member(sess_reply, "error")) |e| {
        return .{ .failed = string(e, "message") orelse "vibe-acp refused session/new" };
    }
    const res = member(sess_reply, "result") orelse return .{ .failed = "vibe-acp returned no session result" };
    const listed = try parseModelOptions(arena, res, levels);
    if (listed.len == 0) return .{ .listed = fallbackListing(levels) };
    return .{ .listed = listed };
}

/// Checks that `vibe-acp` is installed and completes the ACP `initialize` handshake.
pub fn probe(gpa: Allocator, arena: Allocator, io: Io, env: *const std.process.Environ.Map) bool {
    const exe = command(env);
    var child = std.process.spawn(io, .{
        .argv = &.{ "env", exe },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = if (comptime platform.is_windows) null else 0,
    }) catch return false;
    defer {
        if (child.stdin) |f| {
            f.close(io);
            child.stdin = null;
        }
        if (child.stdout) |f| {
            f.close(io);
            child.stdout = null;
        }
        if (comptime platform.is_windows) child.kill(io) else {
            _ = linux.kill(child.id.?, .TERM);
            _ = child.wait(io) catch {};
        }
    }
    child.stdin.?.writeStreamingAll(io, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":" ++ initialize ++ "}\n") catch return false;
    const reply = (readReply(gpa, arena, platform.fdOfHandle(child.stdout.?.handle), 1, 5000) catch return false) orelse return false;
    return member(reply, "error") == null;
}

fn readReply(gpa: Allocator, arena: Allocator, fd: posix.fd_t, want_id: i64, timeout_ms: i64) !?Value {
    const start = tui.session.milliseconds();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    while (tui.session.milliseconds() - start < timeout_ms) {
        while (std.mem.findScalar(u8, buf.items, '\n')) |end| {
            const line = try arena.dupe(u8, buf.items[0..end]);
            buf.replaceRangeAssumeCapacity(0, end + 1, &.{});
            const root = std.json.parseFromSliceLeaky(Value, arena, line, .{}) catch continue;
            const rid = member(root, "id") orelse continue;
            if (rid == .integer and rid.integer == want_id) return root;
        }
        const left = @max(1, timeout_ms - (tui.session.milliseconds() - start));
        var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        if ((try posix.poll(&fds, @intCast(@min(left, 200)))) == 0) continue;
        if (fds[0].revents == 0) continue;
        var chunk: [8192]u8 = undefined;
        const n = try posix.read(fd, &chunk);
        if (n == 0) return null;
        try buf.appendSlice(gpa, chunk[0..n]);
    }
    return error.Timeout;
}

fn fallbackListing(levels: bool) []const u8 {
    return if (levels)
        "mistral-large-4-0\tlow,medium,high\n" ++
            "zai-glm-5-3\tlow,high,max\n" ++
            "zai-glm-5-3-flash\tlow,high,max\n" ++
            "deepseek-v4-1-flash-1017\toff,low,high,max\n"
    else
        "mistral-large-4-0\nzai-glm-5-3\nzai-glm-5-3-flash\ndeepseek-v4-1-flash-1017\n";
}

/// Extracts `value` (and optional `_meta.thinking_levels`) from `session.configOptions[id="model"]`.
pub fn parseModelOptions(arena: Allocator, session_result: Value, levels: bool) ![]const u8 {
    const opts = member(session_result, "configOptions") orelse return "";
    if (opts != .array) return "";
    var out: std.ArrayList(u8) = .empty;
    for (opts.array.items) |opt| {
        if (!eql(string(opt, "id") orelse "", "model")) continue;
        const values = member(opt, "options") orelse continue;
        if (values != .array) continue;
        for (values.array.items) |item| {
            const val = string(item, "value") orelse continue;
            try out.appendSlice(arena, val);
            if (levels) {
                try out.append(arena, '\t');
                var wrote = false;
                if (member(item, "_meta")) |meta| {
                    if (member(meta, "thinking_levels")) |arr| if (arr == .array) {
                        for (arr.array.items) |lv| {
                            if (lv != .string) continue;
                            if (wrote) try out.append(arena, ',');
                            try out.appendSlice(arena, lv.string);
                            wrote = true;
                        }
                    };
                }
                if (!wrote) try out.append(arena, '-');
            }
            try out.append(arena, '\n');
        }
    }
    return out.items;
}

/// Persistent `vibe-acp` connection owned by `Agent` (outlives individual turns).
pub const Link = struct {
    child: ?std.process.Child = null,
    mem: memguard.Guard = .{},
    line: std.ArrayList(u8) = .empty,
    next_id: i64 = 0,
    attached: ?[]u8 = null,
    model: ?[]u8 = null,
    level: ?[]u8 = null,
    stats: Stats = .{},
    bridge: ?mcp_serve.Bridge = null,

    pub fn close(l: *Link, gpa: Allocator, io: Io) void {
        if (l.child) |*child| {
            if (child.stdin) |file| file.close(io);
            if (child.stdout) |file| file.close(io);
            _ = linux.kill(child.id.?, .TERM);
            l.child = null;
        }
        _ = l.mem.finish(io);
        l.forget(gpa, io);
    }

    fn forget(l: *Link, gpa: Allocator, io: Io) void {
        l.line.clearAndFree(gpa);
        l.stats = .{};
        if (l.bridge) |*b| {
            b.deinit(gpa, io);
            l.bridge = null;
        }
        for ([_]*?[]u8{ &l.attached, &l.model, &l.level }) |slot| set(gpa, slot, null) catch unreachable;
    }

    fn stop(l: *Link, gpa: Allocator, arena: Allocator, io: Io) ?std.process.Child.Term {
        l.forget(gpa, io);
        var child = l.child orelse {
            _ = l.mem.finish(io);
            return null;
        };
        l.child = null;
        interrupt.clearChild();
        l.mem.killCgroup(io);
        stopTree(arena, io, platform.fdOfHandle(child.id.?));
        const term = child.wait(io) catch null;
        _ = l.mem.finish(io);
        return term;
    }

    fn set(gpa: Allocator, slot: *?[]u8, value: ?[]const u8) error{OutOfMemory}!void {
        const copy = if (value) |v| try gpa.dupe(u8, v) else null;
        if (slot.*) |old| gpa.free(old);
        slot.* = copy;
    }

    fn hungUp(l: *const Link) bool {
        const child = l.child orelse return false;
        var fds = [_]posix.pollfd{.{ .fd = platform.fdOfHandle(child.stdout.?.handle), .events = 0, .revents = 0 }};
        _ = posix.poll(&fds, 0) catch return true;
        return fds[0].revents & (posix.POLL.HUP | posix.POLL.ERR) != 0;
    }

    pub fn run(l: *Link, gpa: Allocator, arena: Allocator, io: Io, turn: Turn, out: *Output, result: *muse.Result) !void {
        const cwd = try std.process.currentPathAlloc(io, arena);
        var t: Exchange = .{
            .link = l,
            .gpa = gpa,
            .arena = arena,
            .io = io,
            .out = out,
            .result = result,
            .cwd = cwd,
            .env = turn.env,
            .stall_ms = turn.stall_ms,
        };
        var settled = false;
        defer {
            out.questions.dropAll("the turn ended before the question was answered");
            if (!settled) _ = l.stop(gpa, arena, io);
            interrupt.clearChild();
        }
        if (l.hungUp()) _ = l.stop(gpa, arena, io);
        t.reused_process = l.child != null;
        if (l.child == null) {
            if (l.bridge == null) l.bridge = mcp_serve.Bridge.init(gpa, io) catch null;
            const exe = command(turn.env);
            var mem = memguard.beginManaged(io, turn.env, "acp", null, false, null);
            errdefer _ = mem.finish(io);
            l.child = try std.process.spawn(io, .{
                .argv = try mem.wrapArgv(arena, &.{ "env", exe }),
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .ignore,
                .pgid = if (comptime platform.is_windows) null else 0,
            });
            l.mem = mem;
            _ = try t.call("initialize", initialize) orelse return;
        }

        const session = try t.open(turn.conversation) orelse {
            settled = l.child != null;
            return;
        };
        result.session = session;
        if (!try t.configure(session, turn)) {
            settled = l.child != null;
            return;
        }

        t.session = session;
        const baseline = l.stats;
        const reply = try t.call("session/prompt", try buildPrompt(arena, io, session, turn)) orelse {
            settled = l.child != null;
            if (interrupt.requested()) return error.Interrupted;
            return;
        };
        settled = true;
        if (l.bridge) |*b| b.syncTodos(gpa, arena, io, out);
        applyDeltaUsage(baseline, l.stats, result);
        if (interrupt.requested()) return error.Interrupted;
        const why = string(reply, "stopReason") orelse "end_turn";
        if (eql(why, "refusal")) {
            result.failure = "the model refused this request";
        } else if (eql(why, "cancelled")) {
            result.failure = "vibe-acp cancelled the turn";
        } else {
            if (!eql(why, "end_turn")) out.warn("vibe-acp stopped early ({s})", .{why});
            result.completed = true;
        }
    }
};

/// Computes per-turn token usage from cumulative `vibe-acp` `_meta` counters.
/// Matches Sairen's `usage.zig` convention: `input` includes `cache_read`.
pub fn applyDeltaUsage(baseline: Stats, current: Stats, result: *muse.Result) void {
    if (current.used > 0) result.context = current.used;
    result.window = if (current.size > 0) current.size else default_window;
    const cache_read = current.cached -| baseline.cached;
    const prompt_delta = current.prompt -| baseline.prompt;
    const output_delta = current.completion -| baseline.completion;
    if (prompt_delta == 0 and output_delta == 0 and cache_read == 0) return;
    const input = @max(prompt_delta, cache_read);
    const k = &result.tokens;
    k.cache_read = cache_read;
    k.cache_write = 0;
    k.input = input;
    k.output = output_delta;
    k.total = input +| output_delta;
}

fn buildPrompt(arena: Allocator, io: Io, session: []const u8, turn: Turn) ![]const u8 {
    var written: Io.Writer.Allocating = .init(arena);
    const w = &written.writer;
    try w.writeAll("{\"sessionId\":");
    try json.string(w, session);
    try w.writeAll(",\"prompt\":[{\"type\":\"text\",\"text\":");
    try json.string(w, turn.prompt);
    try w.writeByte('}');
    for (turn.images) |path| {
        const bytes = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(image.max_bytes + 1));
        const kind = image.sniff(bytes) orelse continue;
        try w.print(",{{\"type\":\"image\",\"mimeType\":\"{s}\",\"data\":\"", .{kind.mime()});
        try std.base64.standard.Encoder.encodeWriter(w, bytes);
        try w.writeAll("\"}");
    }
    try w.writeAll("]}");
    return written.written();
}

const Exchange = struct {
    link: *Link,
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    out: *Output,
    result: *muse.Result,
    cwd: []const u8,
    env: ?*const std.process.Environ.Map = null,
    session: ?[]const u8 = null,
    code: i64 = 0,
    active: std.StringHashMapUnmanaged(bool) = .empty,
    requests: std.ArrayList(Request) = .empty,
    asked: bool = false,
    cancelled_at: ?i64 = null,
    stall_ms: u32 = acp_retry.default_stall_ms,
    last_activity: i64 = 0,
    reused_process: bool = false,
    emitted_reasoning: bool = false,

    const Request = struct { id: Value, call: ?Value = null, options: []const Value = &.{} };

    fn canRetry(t: *const Exchange) bool {
        if (t.result.tool_calls > 0 or t.result.text.items.len > 0) return false;
        if (t.emitted_reasoning and t.out.mode != .tty) return false;
        return true;
    }

    fn open(t: *Exchange, wanted: ?[]const u8) !?[]const u8 {
        const l = t.link;
        if (wanted) |name| {
            if (l.attached) |open_now| if (eql(open_now, name)) return name;
            _ = try t.call("session/load", try t.place(name)) orelse {
                if (l.child != null and (t.code == -32002 or t.code == -32603)) t.result.lost = true;
                return null;
            };
            try Link.set(t.gpa, &l.attached, name);
            try Link.set(t.gpa, &l.model, null);
            return name;
        }
        const reply = try t.call("session/new", try t.place(null)) orelse return null;
        const name = string(reply, "sessionId") orelse {
            t.result.failure = "vibe-acp didn't name the new session";
            return null;
        };
        try Link.set(t.gpa, &l.attached, name);
        try Link.set(t.gpa, &l.model, null);
        l.stats = .{};
        return name;
    }

    fn place(t: *Exchange, session: ?[]const u8) ![]const u8 {
        var written: Io.Writer.Allocating = .init(t.arena);
        const w = &written.writer;
        try w.writeAll("{\"cwd\":");
        try json.string(w, t.cwd);
        if (session) |name| try json.field(w, "sessionId", name);
        if (t.link.bridge) |*b| try b.writeMcpServers(t.arena, w) else try w.writeAll(",\"mcpServers\":[]");
        try w.writeByte('}');
        return written.written();
    }

    fn configure(t: *Exchange, session: []const u8, turn: Turn) !bool {
        const l = t.link;
        if (l.model == null or !eql(l.model.?, turn.model)) {
            _ = try t.option(session, "model", turn.model) orelse return false;
            try Link.set(t.gpa, &l.model, turn.model);
            try Link.set(t.gpa, &l.level, null);
        }
        if (turn.level != .auto) {
            const want = @tagName(turn.level);
            if (l.level == null or !eql(l.level.?, want)) {
                // Models without the requested depth shouldn't abort the turn if Vibe rejects it?
                // Surface the error honestly so the user sees which depth is supported.
                if (try t.option(session, "thinking", want) == null) return false;
                try Link.set(t.gpa, &l.level, want);
            }
            t.result.settled_thinking = turn.level;
            t.out.noteThinking(turn.level, null);
        }
        return true;
    }

    fn option(t: *Exchange, session: []const u8, name: []const u8, value: []const u8) !?Value {
        var written: Io.Writer.Allocating = .init(t.arena);
        const w = &written.writer;
        try w.writeAll("{\"sessionId\":");
        try json.string(w, session);
        try json.field(w, "configId", name);
        try json.field(w, "value", value);
        try w.writeByte('}');
        return t.call("session/set_config_option", written.written());
    }

    fn pollTick(ctx: *anyopaque) void {
        const t: *Exchange = @ptrCast(@alignCast(ctx));
        if (t.link.bridge) |*b| b.syncTodos(t.gpa, t.arena, t.io, t.out);
    }

    fn send(t: *Exchange, message: []const u8) !void {
        const child = &(t.link.child orelse return);
        _ = acp_retry.sendPipe(t.gpa, t.io, child, &t.link.line, t.out, message, 1000, false, .{ .ctx = t, .tick = pollTick }) catch {};
    }

    fn sendRequest(t: *Exchange, message: []const u8, deadline_ms: u32) !acp_retry.SendStatus {
        const child = &(t.link.child orelse return .closed);
        return acp_retry.sendPipe(t.gpa, t.io, child, &t.link.line, t.out, message, deadline_ms, true, .{ .ctx = t, .tick = pollTick });
    }

    fn call(t: *Exchange, method: []const u8, params: []const u8) !?Value {
        const l = t.link;
        l.next_id += 1;
        const req_id = l.next_id;
        const deadline_ms = if (t.session != null) t.stall_ms else acp_retry.setupTimeoutMs(t.stall_ms);
        t.last_activity = tui.session.milliseconds();
        const msg = try std.fmt.allocPrint(t.arena, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}\n", .{ req_id, method, params });
        switch (try t.sendRequest(msg, deadline_ms)) {
            .ok => {},
            .stalled => {
                try t.abortStall(deadline_ms);
                return null;
            },
            .closed => {
                t.handleClosed();
                return null;
            },
        }
        t.last_activity = tui.session.milliseconds();
        while (true) {
            while (std.mem.findScalar(u8, l.line.items, '\n')) |end| {
                const text = try t.arena.dupe(u8, l.line.items[0..end]);
                l.line.replaceRangeAssumeCapacity(0, end + 1, &.{});
                const root = std.json.parseFromSliceLeaky(Value, t.arena, text, .{}) catch |err| switch (err) {
                    error.OutOfMemory => |e| return e,
                    else => continue,
                };
                t.last_activity = tui.session.milliseconds();
                if (string(root, "method")) |name| {
                    try t.receive(name, root);
                    continue;
                }
                const answered = member(root, "id") orelse continue;
                if (answered != .integer or answered.integer != req_id) continue;
                if (member(root, "error")) |e| {
                    t.code = if (member(e, "code")) |c| (if (c == .integer) c.integer else 0) else 0;
                    const why = std.mem.trim(u8, string(e, "message") orelse "vibe-acp refused the request", " \r\n");
                    t.result.failure = if (t.code == -32000)
                        "Mistral Vibe isn't signed in; run cin login mistral-vibe"
                    else
                        why[0 .. std.mem.findAny(u8, why, "\r\n") orelse why.len];
                    const is_load = eql(method, "session/load");
                    if (!(is_load and (t.code == -32002 or t.code == -32603)) and t.canRetry()) {
                        if (acp_retry.classifyError(t.code, why)) |reason| {
                            t.result.retryable = true;
                            t.result.retry_reason = reason;
                            t.result.retry_after_ms = acp_retry.retryAfterMs(why);
                            _ = l.stop(t.gpa, t.arena, t.io);
                        }
                    }
                    return null;
                }
                return member(root, "result") orelse .{ .object = .empty };
            }
            try t.askNext();
            if (interrupt.requested()) try t.cancel();
            if (t.active.count() > 0 or t.requests.items.len > 0 or t.asked) {
                t.last_activity = tui.session.milliseconds();
            } else if (deadline_ms != 0 and t.cancelled_at == null and tui.session.milliseconds() - t.last_activity > deadline_ms) {
                try t.abortStall(deadline_ms);
                return null;
            }
            if (!try t.read()) {
                t.handleClosed();
                return null;
            }
        }
    }

    fn handleClosed(t: *Exchange) void {
        const term = t.link.stop(t.gpa, t.arena, t.io);
        const missing = term != null and term.? == .exited and term.?.exited == 127;
        t.result.failure = if (missing)
            not_installed
        else
            "vibe-acp stopped before the turn completed";
        if (!missing and t.session == null and t.reused_process and t.canRetry()) {
            t.result.retryable = true;
            t.result.retry_reason = "ACP restarted";
        }
    }

    fn abortStall(t: *Exchange, deadline_ms: u32) !void {
        if (t.session) |session| {
            var written: Io.Writer.Allocating = .init(t.arena);
            const w = &written.writer;
            try w.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"sessionId\":");
            try json.string(w, session);
            try w.writeAll("}}\n");
            try t.send(written.written());
            const until = tui.session.milliseconds() + acp_retry.cancelGraceMs(deadline_ms);
            while (!interrupt.requested() and tui.session.milliseconds() < until) {
                if (!try t.read()) break;
                if (std.mem.findScalar(u8, t.link.line.items, '\n') != null) break;
            }
        }
        _ = t.link.stop(t.gpa, t.arena, t.io);
        const secs = @max(@as(u32, 1), (deadline_ms + 999) / 1000);
        t.result.failure = try std.fmt.allocPrint(t.arena, "vibe-acp stopped responding: no activity for {d}s", .{secs});
        if (t.canRetry()) {
            t.result.retryable = true;
            t.result.retry_reason = "ACP stalled";
        }
    }

    fn read(t: *Exchange) !bool {
        const child = &(t.link.child orelse return false);
        var fds = [_]posix.pollfd{
            .{ .fd = platform.fdOfHandle(child.stdout.?.handle), .events = posix.POLL.IN, .revents = 0 },
            undefined,
        };
        if (t.out.composer != null) try t.out.poll(&fds, poll_ms) else _ = try posix.poll(fds[0..1], poll_ms);
        if (t.link.bridge) |*b| b.syncTodos(t.gpa, t.arena, t.io, t.out);
        if (fds[0].revents == 0) return true;
        var chunk: [16 * 1024]u8 = undefined;
        const n = try posix.read(fds[0].fd, &chunk);
        if (n > 0) {
            t.last_activity = tui.session.milliseconds();
            try t.link.line.appendSlice(t.gpa, chunk[0..n]);
        }
        return n > 0;
    }

    fn cancel(t: *Exchange) !void {
        const session = t.session orelse return error.Interrupted;
        const now = tui.session.milliseconds();
        const since = t.cancelled_at orelse {
            t.cancelled_at = now;
            var written: Io.Writer.Allocating = .init(t.arena);
            const w = &written.writer;
            try w.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"sessionId\":");
            try json.string(w, session);
            try w.writeAll("}}\n");
            try t.send(written.written());
            for (t.requests.items) |r| try t.answer(r, null);
            t.requests.clearRetainingCapacity();
            t.asked = false;
            t.out.questions.dropAll("the turn was cancelled");
            interrupt.killChildNext(platform.fdOfHandle(t.link.child.?.id.?));
            return;
        };
        if (now - since > grace_ms) return error.Interrupted;
    }

    fn approvalMode(t: *const Exchange) enum { allow, ask, deny } {
        if (t.env) |env| {
            const raw = env.get("MISTRAL_VIBE_APPROVAL") orelse "";
            if (eql(raw, "deny")) return .deny;
            if (eql(raw, "ask")) return .ask;
        }
        return .allow;
    }

    fn receive(t: *Exchange, method: []const u8, root: Value) !void {
        const params = member(root, "params") orelse Value{ .object = .empty };
        if (eql(method, "session/update")) return t.update(params);
        const req_id = member(root, "id") orelse return;
        if (eql(method, "session/request_permission")) {
            const options_val = member(params, "options") orelse Value{ .null = {} };
            const options = if (options_val == .array) options_val.array.items else &.{};
            const request: Request = .{ .id = req_id, .call = member(params, "toolCall"), .options = options };
            if (t.cancelled_at != null) return t.answer(request, null);
            switch (t.approvalMode()) {
                .allow => return t.answer(request, pickAllow(options)),
                .deny => return t.answer(request, null),
                .ask => return t.requests.append(t.arena, request),
            }
        }
        try t.send(try std.fmt.allocPrint(t.arena, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32601,\"message\":\"not supported\"}}}}\n", .{
            try std.json.Stringify.valueAlloc(t.arena, req_id, .{}),
        }));
    }

    fn askNext(t: *Exchange) !void {
        while (t.requests.items.len > 0) {
            const r = t.requests.items[0];
            if (!t.asked) {
                const names = try t.arena.alloc([]const u8, r.options.len);
                for (names, r.options) |*name, o| name.* = string(o, "name") orelse string(o, "optionId") orelse "?";
                const title = if (r.call) |c| string(c, "title") orelse "Vibe tool request" else "Vibe tool request";
                const prompt_text = try std.fmt.allocPrint(t.arena, "Allow Mistral Vibe?  {s}", .{title});
                t.asked = names.len > 0 and try t.out.askUser(prompt_text, names, .{ .start = pickDenyIndex(r.options) orelse 0, .fixed = true });
            }
            const said = if (t.asked) t.out.questions.takeLocal() orelse return else .dismissed;
            const at: ?usize = switch (said) {
                .chosen => |i| i,
                .picked, .typed, .dismissed => pickDenyIndex(r.options),
            };
            try t.answer(r, if (at) |i| string(r.options[i], "optionId") else null);
            _ = t.requests.orderedRemove(0);
            t.asked = false;
        }
    }

    fn answer(t: *Exchange, r: Request, option_id: ?[]const u8) !void {
        var written: Io.Writer.Allocating = .init(t.arena);
        const w = &written.writer;
        try w.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"outcome\":{{\"outcome\":", .{try std.json.Stringify.valueAlloc(t.arena, r.id, .{})});
        if (option_id) |name| {
            try w.writeAll("\"selected\"");
            try json.field(w, "optionId", name);
        } else try w.writeAll("\"cancelled\"");
        try w.writeAll("}}}\n");
        try t.send(written.written());
    }

    fn update(t: *Exchange, params: Value) !void {
        const session = t.session orelse return;
        if (string(params, "sessionId")) |theirs| if (!eql(session, theirs)) return;
        const u = member(params, "update") orelse return;
        const kind = string(u, "sessionUpdate") orelse return;
        if (eql(kind, "agent_message_chunk")) {
            const text = string(member(u, "content") orelse return, "text") orelse return;
            try t.result.text.appendSlice(t.arena, text);
            try t.out.emit(.{ .text = text });
        } else if (eql(kind, "agent_thought_chunk")) {
            const text = string(member(u, "content") orelse return, "text") orelse return;
            if (text.len > 0) t.emitted_reasoning = true;
            try t.out.emit(.{ .reasoning = text });
        } else if (eql(kind, "tool_call") or eql(kind, "tool_call_update")) {
            try t.tool(u);
        } else if (eql(kind, "usage_update")) {
            const used = count(u, "used");
            if (used > 0) t.link.stats.used = used;
            const size = count(u, "size");
            if (size > 0) t.link.stats.size = size;
            if (member(u, "_meta")) |meta| {
                if (member(meta, "promptTokens") != null) t.link.stats.prompt = count(meta, "promptTokens");
                if (member(meta, "completionTokens") != null) t.link.stats.completion = count(meta, "completionTokens");
                if (member(meta, "cachedTokens") != null) t.link.stats.cached = count(meta, "cachedTokens");
            }
        }
    }

    fn tool(t: *Exchange, u: Value) !void {
        const call_id = string(u, "toolCallId") orelse return;
        const status = string(u, "status") orelse "";
        const done = eql(status, "completed") or eql(status, "failed") or eql(status, "cancelled") or eql(status, "error");
        const raw = string(u, "name") orelse string(u, "kind") orelse "tool";
        const name = label(raw);
        const params = member(u, "rawInput");
        const has_args = params != null;
        const entry = try t.active.getOrPut(t.arena, call_id);
        if (!entry.found_existing) {
            entry.value_ptr.* = has_args;
            t.result.tool_calls += 1;
            t.result.text.clearRetainingCapacity();
            const display = try antigravity.detail(t.arena, t.cwd, params) orelse string(u, "title") orelse name;
            try t.out.emit(.{ .tool_start = .{
                .id = call_id,
                .name = name,
                .arguments = if (params) |p| try std.json.Stringify.valueAlloc(t.arena, p, .{}) else "",
                .display = display,
            } });
        } else if (!entry.value_ptr.* and has_args) {
            entry.value_ptr.* = true;
            const display = try antigravity.detail(t.arena, t.cwd, params) orelse string(u, "title") orelse name;
            try t.out.emit(.{ .tool_start = .{
                .id = call_id,
                .name = name,
                .arguments = try std.json.Stringify.valueAlloc(t.arena, params.?, .{}),
                .display = display,
            } });
        }
        if (!done) return;
        _ = t.active.remove(call_id);
        const ok = eql(status, "completed");
        var output: []const u8 = "";
        const content = member(u, "content") orelse Value{ .null = {} };
        if (content == .array) for (content.array.items) |part| {
            if (eql(string(part, "type") orelse "", "diff")) {
                if (ok) try t.changed(part);
            } else if (member(part, "content")) |c| output = string(c, "text") orelse output;
        };
        if (output.len == 0) if (member(u, "rawOutput")) |r| {
            output = if (r == .string) r.string else string(r, "output") orelse "";
        };
        try t.out.emit(.{ .tool_end = .{ .id = call_id, .name = name, .ok = ok, .output = output } });
        if (t.active.count() == 0 and t.out.composer != null) try t.out.beginRequest();
    }

    fn changed(t: *Exchange, part: Value) !void {
        const path = antigravity.within(t.cwd, string(part, "path") orelse return);
        const new = string(part, "newText") orelse return;
        const old = string(part, "oldText") orelse "";
        if (eql(old, new)) return;
        try Output.childProgress(t.out, try change.encode(t.arena, .{ .kind = if (old.len == 0) .write else .edit, .path = path, .old = old, .new = new }, 0));
    }
};

fn label(raw: []const u8) []const u8 {
    if (mcp_serve.normalizeToolName(raw)) |canonical| return canonical;
    if (eql(raw, "bash") or eql(raw, "shell") or eql(raw, "execute") or eql(raw, "run_command")) return "bash";
    if (eql(raw, "read_file") or eql(raw, "read")) return "read_file";
    if (eql(raw, "write_file") or eql(raw, "write")) return "write_file";
    if (eql(raw, "edit_file") or eql(raw, "search_replace") or eql(raw, "patch")) return "edit_file";
    if (eql(raw, "grep") or eql(raw, "search")) return "search";
    return raw;
}

fn pickAllow(options: []const Value) ?[]const u8 {
    for ([_][]const u8{ "allow_always", "allow_once" }) |want| {
        for (options) |o| {
            if (eql(string(o, "kind") orelse "", want)) return string(o, "optionId");
        }
    }
    return null;
}

fn pickDenyIndex(options: []const Value) ?usize {
    for (options, 0..) |o, i| {
        const kind = string(o, "kind") orelse "";
        if (eql(kind, "reject_once") or eql(kind, "reject_always")) return i;
    }
    return null;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const testing = std.testing;

test "parseModelOptions extracts model ids and thinking levels" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const raw =
        \\{"configOptions":[
        \\  {"id":"mode","options":[{"value":"accept-edits"}]},
        \\  {"id":"model","options":[
        \\    {"value":"mistral-large-4-0","name":"Mistral Large 4","_meta":{"thinking_levels":["low","medium","high"]}},
        \\    {"value":"deepseek-v4-1-flash-1017","name":"DeepSeek","_meta":{"thinking_levels":["off","low","high","max"]}}
        \\  ]}
        \\]}
    ;
    const val = try std.json.parseFromSliceLeaky(Value, arena, raw, .{});
    try testing.expectEqualStrings("mistral-large-4-0\ndeepseek-v4-1-flash-1017\n", try parseModelOptions(arena, val, false));
    try testing.expectEqualStrings("mistral-large-4-0\tlow,medium,high\ndeepseek-v4-1-flash-1017\toff,low,high,max\n", try parseModelOptions(arena, val, true));
}

test "applyDeltaUsage bills only the per-turn delta from cumulative vibe-acp counters" {
    var result: muse.Result = .{};
    const base: Stats = .{ .used = 1000, .size = 400_000, .prompt = 500, .completion = 50, .cached = 300 };
    const after: Stats = .{ .used = 2400, .size = 400_000, .prompt = 1200, .completion = 130, .cached = 800 };
    applyDeltaUsage(base, after, &result);
    try testing.expectEqual(@as(?u64, 2400), result.context);
    try testing.expectEqual(@as(?u64, 400_000), result.window);
    try testing.expectEqual(@as(?u64, 700), result.tokens.input);
    try testing.expectEqual(@as(?u64, 500), result.tokens.cache_read);
    try testing.expectEqual(@as(?u64, 80), result.tokens.output);
    try testing.expectEqual(@as(?u64, 780), result.tokens.total);
}

test "vibe ACP updates emit text, reasoning, tool rows, and track cumulative usage" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out_buf: Io.Writer.Allocating = .init(testing.allocator);
    defer out_buf.deinit();
    var err_buf: Io.Writer.Allocating = .init(testing.allocator);
    defer err_buf.deinit();
    var out: Output = .{ .mode = .json, .out = &out_buf.writer, .err = &err_buf.writer, .allocator = testing.allocator };
    defer out.deinit();
    var link: Link = .{};
    var result: muse.Result = .{};
    var t: Exchange = .{
        .link = &link,
        .gpa = testing.allocator,
        .arena = arena,
        .io = testing.io,
        .out = &out,
        .result = &result,
        .cwd = "/repo",
        .session = "s1",
    };

    const msgs = [_][]const u8{
        \\{"sessionId":"s1","update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"thinking"}}}
        ,
        \\{"sessionId":"s1","update":{"sessionUpdate":"tool_call","toolCallId":"c1","name":"shell","status":"in_progress","rawInput":{"command":"ls src"}}}
        ,
        \\{"sessionId":"s1","update":{"sessionUpdate":"tool_call_update","toolCallId":"c1","name":"shell","status":"completed","rawOutput":"main.zig\n"}}
        ,
        \\{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Done."}}}
        ,
        \\{"sessionId":"s1","update":{"sessionUpdate":"usage_update","used":512,"size":1048576,"_meta":{"promptTokens":400,"completionTokens":20,"cachedTokens":150}}}
        ,
        \\{"sessionId":"s2","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"ignored subagent"}}}
        ,
    };
    for (msgs) |m| try t.update(try std.json.parseFromSliceLeaky(Value, arena, m, .{}));
    try testing.expectEqualStrings("Done.", result.text.items);
    try testing.expectEqual(@as(usize, 1), result.tool_calls);
    try testing.expectEqual(@as(u64, 512), link.stats.used);
    try testing.expectEqual(@as(u64, 1_048_576), link.stats.size);
    try testing.expectEqual(@as(u64, 400), link.stats.prompt);
    try testing.expectEqual(@as(u64, 20), link.stats.completion);
    try testing.expectEqual(@as(u64, 150), link.stats.cached);
    try testing.expect(std.mem.find(u8, out_buf.written(), "\"name\":\"bash\"") != null);
    try testing.expect(std.mem.find(u8, out_buf.written(), "ignored subagent") == null);
}

test "pickAllow prefers allow_always over allow_once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const val = try std.json.parseFromSliceLeaky(Value, arena_state.allocator(),
        \\[{"kind":"allow_once","optionId":"once"},{"kind":"allow_always","optionId":"always"},{"kind":"reject_once","optionId":"deny"}]
    , .{});
    try testing.expectEqualStrings("always", pickAllow(val.array.items).?);
    try testing.expectEqual(@as(?usize, 2), pickDenyIndex(val.array.items));
}

test "vibe normalizes cinnamon MCP tool names for classification" {
    try testing.expectEqualStrings("execute", label("sairen_execute"));
    try testing.expectEqualStrings("execute", label("mcp__sairen__execute"));
    try testing.expectEqualStrings("search", label("sairen_search"));
    try testing.expectEqualStrings("todo", label("sairen_todo"));
    try testing.expectEqualStrings("goal", label("sairen_goal"));
}
