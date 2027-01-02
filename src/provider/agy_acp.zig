//! An interactive Antigravity session over the Agent Client Protocol: one
//! `agy acp` process kept for the whole session, JSON-RPC on its stdin and
//! stdout. It's the interface Google documents for third-party clients, and
//! sairen is only that client: agy runs its own loop, tools and sign-in, and
//! what it asks permission for is the user's to answer. `antigravity.zig`
//! has the terms this follows.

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

fn launch(approval: antigravity.Approval) []const []const u8 {
    return if (approval == .full) &.{ "acp", antigravity.approve_all } else &.{"acp"};
}

/// Without `elicitation`, agy writes its questions out as chat.
const initialize = "{\"protocolVersion\":1,\"clientCapabilities\":{\"elicitation\":{\"form\":{}}},\"clientInfo\":{\"name\":\"cinnamon\",\"title\":\"Cinnamon\",\"version\":\"1\"}}";

/// How long agy gets to wind a cancelled turn down.
const grace_ms = 4000;
const poll_ms = 50;

/// The process and what it already knows. Outlives turns, so it owns its
/// memory through the agent's allocator.
pub const Link = struct {
    child: ?std.process.Child = null,
    mem: memguard.Guard = .{},
    /// Bytes after the last whole line.
    line: std.ArrayList(u8) = .empty,
    next_id: i64 = 0,
    /// The conversation this process has open.
    attached: ?[]u8 = null,
    model: ?[]u8 = null,
    /// The model's own thinking level, to return to on `auto`.
    level: ?[]u8 = null,
    /// Whether this process was started approving everything.
    unasked: bool = false,
    /// Stdio `cin mcp serve` temp paths synced into Output todos.
    bridge: ?mcp_serve.Bridge = null,

    /// Lets agy end by itself, which closing its input does. Nothing waits:
    /// this runs when sairen exits or moves to another provider.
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
        if (l.bridge) |*b| {
            b.deinit(gpa, io);
            l.bridge = null;
        }
        for ([_]*?[]u8{ &l.attached, &l.model, &l.level }) |slot| set(gpa, slot, null) catch unreachable;
    }

    /// Kills whatever is left and says how it ended.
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

    /// agy went away between turns, as after an update.
    fn hungUp(l: *const Link) bool {
        const child = l.child orelse return false;
        var fds = [_]posix.pollfd{.{ .fd = platform.fdOfHandle(child.stdout.?.handle), .events = 0, .revents = 0 }};
        _ = posix.poll(&fds, 0) catch return true;
        return fds[0].revents & (posix.POLL.HUP | posix.POLL.ERR) != 0;
    }

    pub fn run(l: *Link, gpa: Allocator, arena: Allocator, io: Io, turn: antigravity.Turn, out: *Output, result: *muse.Result) !void {
        const cwd = try std.process.currentPathAlloc(io, arena);
        var t: Exchange = .{ .link = l, .gpa = gpa, .arena = arena, .io = io, .out = out, .result = result, .cwd = cwd, .stall_ms = turn.stall_ms };
        // A turn that ends any other way leaves a process in an unknown state.
        var settled = false;
        defer {
            out.questions.dropAll("the turn ended before the question was answered");
            if (!settled) _ = l.stop(gpa, arena, io);
            interrupt.clearChild();
        }
        // The conversation resumes in the new process.
        const unasked = turn.approval == .full;
        if (l.hungUp() or l.child != null and l.unasked != unasked) _ = l.stop(gpa, arena, io);
        t.reused_process = l.child != null;
        if (l.child == null) {
            if (l.bridge == null) l.bridge = mcp_serve.Bridge.init(gpa, io) catch null;
            var mem = memguard.beginManaged(io, null, "acp", null, false, null);
            errdefer _ = mem.finish(io);
            const base_argv = try turn.command(arena, launch(turn.approval));
            l.child = try std.process.spawn(io, .{
                .argv = try mem.wrapArgv(arena, base_argv),
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .ignore,
                .pgid = if (comptime platform.is_windows) null else 0,
            });
            l.mem = mem;
            l.unasked = unasked;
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
        const reply = try t.call("session/prompt", try prompt(arena, io, session, turn)) orelse {
            settled = l.child != null;
            if (interrupt.requested()) return error.Interrupted;
            return;
        };
        settled = true;
        if (l.bridge) |*b| b.syncTodos(gpa, arena, io, out);
        if (member(reply, "usage")) |u| t.usage(u);
        if (interrupt.requested()) return error.Interrupted;
        const why = string(reply, "stopReason") orelse "end_turn";
        if (eql(why, "refusal")) {
            result.failure = "the model refused this request";
        } else if (eql(why, "cancelled")) {
            result.failure = "agy cancelled the turn";
        } else {
            if (!eql(why, "end_turn")) out.warn("agy stopped early ({s})", .{why});
            result.completed = true;
        }
    }
};

fn prompt(arena: Allocator, io: Io, session: []const u8, turn: antigravity.Turn) ![]const u8 {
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

/// One turn's worth of talking to agy.
const Exchange = struct {
    link: *Link,
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    out: *Output,
    result: *muse.Result,
    cwd: []const u8,
    /// Set once the prompt is on its way; before that, updates are only
    /// about reopening the conversation.
    session: ?[]const u8 = null,
    code: i64 = 0,
    active: std.StringHashMapUnmanaged(bool) = .empty,
    /// Unanswered permission requests and questions; the first is on screen.
    requests: std.ArrayList(Request) = .empty,
    asked: bool = false,
    cancelled_at: ?i64 = null,
    /// Idle silence watchdog for `session/prompt` (0 disables); setup RPCs
    /// use `acp_retry.setupTimeoutMs(stall_ms)`.
    stall_ms: u32 = acp_retry.default_stall_ms,
    last_activity: i64 = 0,
    reused_process: bool = false,
    emitted_reasoning: bool = false,

    const Request = struct { id: Value, call: ?Value = null, options: []const Value = &.{}, form: ?Form = null };

    fn canRetry(t: *const Exchange) bool {
        if (t.result.tool_calls > 0 or t.result.text.items.len > 0) return false;
        if (t.emitted_reasoning and t.out.mode != .tty) return false;
        return true;
    }

    /// The conversation to prompt, or null with a failure or `lost` set.
    fn open(t: *Exchange, wanted: ?[]const u8) !?[]const u8 {
        const l = t.link;
        if (wanted) |name| {
            if (l.attached) |open_now| if (eql(open_now, name)) return name;
            _ = try t.call("session/resume", try t.place(name)) orelse {
                // Two spellings of a conversation agy can't find.
                if (l.child != null and (t.code == -32002 or t.code == -32603)) t.result.lost = true;
                return null;
            };
            try Link.set(t.gpa, &l.attached, name);
            try Link.set(t.gpa, &l.model, null);
            return name;
        }
        const reply = try t.call("session/new", try t.place(null)) orelse return null;
        const name = string(reply, "sessionId") orelse {
            t.result.failure = "agy didn't name the new conversation";
            return null;
        };
        try Link.set(t.gpa, &l.attached, name);
        try Link.set(t.gpa, &l.model, null);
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

    /// The model, then its thinking level. agy checks both, so what it says
    /// about an unknown one is the error to show.
    fn configure(t: *Exchange, session: []const u8, turn: antigravity.Turn) !bool {
        const l = t.link;
        // A resumed conversation can come back in either mode, so say which.
        switch (turn.approval) {
            .ask => _ = try t.option(session, "mode", "default") orelse return false,
            .auto => _ = try t.option(session, "mode", "auto") orelse return false,
            .full => {},
        }
        const model, const named = antigravity.splitLevel(turn.model);
        const reply = try t.option(session, "model", model) orelse return false;
        const now = currentLevel(reply);
        if (l.model == null or !eql(l.model.?, model)) {
            try Link.set(t.gpa, &l.model, model);
            try Link.set(t.gpa, &l.level, now);
        }
        const wanted = if (turn.level != .auto) @tagName(turn.level) else if (named) |level| @tagName(level) else l.level orelse return true;
        const settled = if (now) |level| eql(level, wanted) else false;
        if (!settled and try t.option(session, "thought_level", wanted) == null) return false;
        // agy confirmed the level, auto's own default included, so the
        // footer can name it before the prompt even goes out.
        if (thinking.Level.parse(wanted)) |level| if (level != .auto) {
            t.result.settled_thinking = level;
            t.out.noteThinking(level, null);
        };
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

    /// Sends a request and handles everything that arrives before its
    /// answer. Null when agy refused, stalled, or is gone, with the reason kept.
    fn call(t: *Exchange, method: []const u8, params: []const u8) !?Value {
        const l = t.link;
        l.next_id += 1;
        const id = l.next_id;
        const deadline_ms = if (t.session != null) t.stall_ms else acp_retry.setupTimeoutMs(t.stall_ms);
        t.last_activity = tui.session.milliseconds();
        const msg = try std.fmt.allocPrint(t.arena, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}\n", .{ id, method, params });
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
                if (answered != .integer or answered.integer != id) continue;
                if (member(root, "error")) |e| {
                    t.code = if (member(e, "code")) |c| (if (c == .integer) c.integer else 0) else 0;
                    const why = std.mem.trim(u8, string(e, "message") orelse "agy refused the request", " \r\n");
                    t.result.failure = if (t.code == -32000)
                        "Antigravity isn't signed in; run cin login antigravity"
                    else
                        why[0 .. std.mem.findAny(u8, why, "\r\n") orelse why.len];
                    const is_resume = eql(method, "session/resume");
                    if (!(is_resume and (t.code == -32002 or t.code == -32603)) and t.canRetry()) {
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
            antigravity.not_installed
        else
            "agy stopped before the turn was complete; its log is under ~/.gemini/antigravity-cli/log";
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
        t.result.failure = try std.fmt.allocPrint(t.arena, "agy stopped responding: no activity for {d}s", .{secs});
        if (t.canRetry()) {
            t.result.retryable = true;
            t.result.retry_reason = "ACP stalled";
        }
    }

    /// False at the end of agy's output.
    fn read(t: *Exchange) !bool {
        const child = &(t.link.child orelse return false);
        var fds = [_]posix.pollfd{
            .{ .fd = platform.fdOfHandle(child.stdout.?.handle), .events = posix.POLL.IN, .revents = 0 },
            undefined, // composer
        };
        if (t.out.composer != null) try t.out.poll(&fds, poll_ms) else _ = try posix.poll(fds[0..1], poll_ms);
        if (t.link.bridge) |*b| b.syncTodos(t.gpa, t.arena, t.io, t.out);
        if (fds[0].revents == 0) return true;
        var buf: [16 * 1024]u8 = undefined;
        const n = try posix.read(fds[0].fd, &buf);
        if (n > 0) {
            t.last_activity = tui.session.milliseconds();
            try t.link.line.appendSlice(t.gpa, buf[0..n]);
        }
        return n > 0;
    }

    /// Ctrl-C and Esc end the turn, not the process, unless agy takes too
    /// long or hasn't been given a prompt yet.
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
            // A second Ctrl-C exits sairen, and mustn't leave this behind.
            interrupt.killChildNext(platform.fdOfHandle(t.link.child.?.id.?));
            return;
        };
        if (now - since > grace_ms) return error.Interrupted;
    }

    fn receive(t: *Exchange, method: []const u8, root: Value) !void {
        const params = member(root, "params") orelse Value{ .object = .empty };
        if (eql(method, "session/update")) return t.update(params);
        const id = member(root, "id") orelse return;
        if (eql(method, "session/request_permission")) {
            const options = member(params, "options") orelse Value{ .null = {} };
            const request: Request = .{ .id = id, .call = member(params, "toolCall"), .options = if (options == .array) options.array.items else &.{} };
            if (t.cancelled_at != null) return t.answer(request, null);
            return t.requests.append(t.arena, request);
        }
        if (eql(method, "elicitation/create")) if (try Form.parse(t.arena, params)) |form| {
            const request: Request = .{ .id = id, .form = form };
            if (t.cancelled_at != null) return t.answer(request, null);
            return t.requests.append(t.arena, request);
        };
        // Nothing else was offered, so nothing else can be asked for. agy
        // puts a question refused here in its reply instead.
        try t.refuse(id);
    }

    fn refuse(t: *Exchange, id: Value) !void {
        try t.send(try std.fmt.allocPrint(t.arena, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32601,\"message\":\"not supported\"}}}}\n", .{
            try std.json.Stringify.valueAlloc(t.arena, id, .{}),
        }));
    }

    /// Puts the next request to the user, and passes an answer back. Only a choice the user made ever allows anything.
    fn askNext(t: *Exchange) !void {
        while (t.requests.items.len > 0) {
            const r = t.requests.items[0];
            if (r.form != null) {
                if (!try t.askForm(&t.requests.items[0])) return;
                _ = t.requests.orderedRemove(0);
                continue;
            }
            if (!t.asked) {
                const names = try t.arena.alloc([]const u8, r.options.len);
                for (names, r.options) |*name, o| name.* = try oneLine(t.arena, string(o, "name") orelse string(o, "optionId") orelse "?", 80);
                t.asked = names.len > 0 and try t.out.askUser(try t.question(r.call), names, .{ .start = denial(r.options) orelse 0, .fixed = true });
            }
            const said = if (t.asked) t.out.questions.takeLocal() orelse return else .dismissed;
            const at: ?usize = switch (said) {
                .chosen => |i| i,
                .picked, .typed, .dismissed => denial(r.options),
            };
            try t.answer(r, if (at) |i| string(r.options[i], "optionId") else null);
            _ = t.requests.orderedRemove(0);
            t.asked = false;
        }
    }

    /// One question at a time, like an `m.ask` batch. False while one is
    /// still up.
    fn askForm(t: *Exchange, r: *Request) !bool {
        const form = &r.form.?;
        while (form.next < form.fields.len) {
            const f = form.fields[form.next];
            if (!t.asked) {
                t.asked = try t.out.askUser(f.question, f.names, .{ .fixed = f.typed == null, .skip = form.fields.len > 1, .multi = f.multi });
                if (!t.asked) {
                    try t.refuse(r.id);
                    return true;
                }
            }
            const said = t.out.questions.takeLocal() orelse return false;
            t.asked = false;
            form.next += 1;
            switch (said) {
                .chosen => |i| try form.answers.append(t.arena, .{ .text = .{ f.key, f.values[i] } }),
                .picked => |p| {
                    if (p.indices.len > 0) {
                        const vals = try t.arena.alloc([]const u8, p.indices.len);
                        for (p.indices, vals) |i, *v| v.* = f.values[i];
                        try form.answers.append(t.arena, .{ .list = .{ .key = f.key, .values = vals } });
                    }
                    if (p.other.len > 0) if (f.typed) |key|
                        try form.answers.append(t.arena, .{ .text = .{ key, try t.arena.dupe(u8, p.other) } });
                },
                .typed => |text| if (f.typed) |key| try form.answers.append(t.arena, .{ .text = .{ key, try t.arena.dupe(u8, text) } }),
                .dismissed => {},
            }
        }
        try t.answer(r.*, null);
        return true;
    }

    /// Without an option or answers, the user chose nothing.
    fn answer(t: *Exchange, r: Request, option_id: ?[]const u8) !void {
        var written: Io.Writer.Allocating = .init(t.arena);
        const w = &written.writer;
        if (r.form) |form| {
            try w.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":", .{try std.json.Stringify.valueAlloc(t.arena, r.id, .{})});
            try form.write(w, t.cancelled_at != null);
            try w.writeAll("}\n");
            return t.send(written.written());
        }
        try w.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"outcome\":{{\"outcome\":", .{try std.json.Stringify.valueAlloc(t.arena, r.id, .{})});
        if (option_id) |name| {
            try w.writeAll("\"selected\"");
            try json.field(w, "optionId", name);
        } else try w.writeAll("\"cancelled\"");
        try w.writeAll("}}}\n");
        try t.send(written.written());
    }

    /// The command whole, since that's what is being approved.
    fn question(t: *Exchange, asked: ?Value) ![]const u8 {
        const wanted = asked orelse return "Antigravity asks for permission to continue. Allow it?";
        const params = member(wanted, "rawInput");
        if (params) |p| if (string(p, "CommandLine")) |command|
            return std.fmt.allocPrint(t.arena, "Let Antigravity run this command?  {s}", .{try oneLine(t.arena, command, 1200)});
        const about = try antigravity.detail(t.arena, t.cwd, params) orelse string(wanted, "title") orelse "";
        return std.fmt.allocPrint(t.arena, "Let Antigravity use {s}?  {s}", .{
            try oneLine(t.arena, string(wanted, "name") orelse "a tool", 80), try oneLine(t.arena, about, 300),
        });
    }

    fn update(t: *Exchange, params: Value) !void {
        const session = t.session orelse return;
        // A subagent's session isn't the answer.
        if (string(params, "sessionId")) |theirs| if (!eql(session, theirs)) return;
        const u = member(params, "update") orelse return;
        const kind = string(u, "sessionUpdate") orelse return;
        const r = t.result;
        if (eql(kind, "agent_message_chunk")) {
            const text = string(member(u, "content") orelse return, "text") orelse return;
            try r.text.appendSlice(t.arena, text);
            try t.out.emit(.{ .text = text });
        } else if (eql(kind, "agent_thought_chunk")) {
            const text = string(member(u, "content") orelse return, "text") orelse return;
            if (text.len > 0) t.emitted_reasoning = true;
            try t.out.emit(.{ .reasoning = text });
        } else if (eql(kind, "tool_call") or eql(kind, "tool_call_update")) {
            try t.tool(u);
        } else if (eql(kind, "usage_update")) {
            const used = count(u, "used");
            if (used > 0) r.context = used;
            const size = count(u, "size");
            if (size > 0) r.window = size;
        }
    }

    fn tool(t: *Exchange, u: Value) !void {
        const id = string(u, "toolCallId") orelse return;
        const status = string(u, "status") orelse "";
        const done = eql(status, "completed") or eql(status, "failed") or eql(status, "cancelled") or eql(status, "error");
        const raw = string(u, "name") orelse string(u, "kind") orelse "tool";
        const name = antigravity.label(raw);
        const params = member(u, "rawInput");
        const has_args = params != null;
        const entry = try t.active.getOrPut(t.arena, id);
        if (!entry.found_existing) {
            entry.value_ptr.* = has_args;
            t.result.tool_calls += 1;
            t.result.text.clearRetainingCapacity();
            try t.out.emit(.{ .tool_start = .{
                .id = id,
                .name = name,
                .arguments = if (params) |p| try std.json.Stringify.valueAlloc(t.arena, p, .{}) else "",
                .display = try antigravity.detail(t.arena, t.cwd, params) orelse string(u, "title") orelse name,
            } });
        } else if (!entry.value_ptr.* and has_args) {
            entry.value_ptr.* = true;
            try t.out.emit(.{ .tool_start = .{
                .id = id,
                .name = name,
                .arguments = try std.json.Stringify.valueAlloc(t.arena, params.?, .{}),
                .display = try antigravity.detail(t.arena, t.cwd, params) orelse string(u, "title") orelse name,
            } });
        }
        if (eql(raw, "invoke_subagent") and !(done and !eql(status, "completed"))) {
            const role = if (params) |p| string(p, "Role") orelse string(p, "role") orelse "" else "";
            const task = if (params) |p| string(p, "Prompt") orelse string(p, "prompt") orelse string(u, "title") orelse "" else string(u, "title") orelse "";
            try t.out.pinAgent(id, role, task);
        }
        if (!done) return;
        _ = t.active.remove(id);
        var ok = eql(status, "completed");
        var output: []const u8 = "";
        const content = member(u, "content") orelse Value{ .null = {} };
        if (content == .array) for (content.array.items) |part| {
            if (eql(string(part, "type") orelse "", "diff")) {
                if (ok) try t.changed(part);
            } else if (member(part, "content")) |c| output = string(c, "text") orelse output;
        };
        const reported = member(u, "rawOutput");
        if (reported) |r| if (output.len == 0 and !eql(raw, "edit_file") and !eql(raw, "write_file")) {
            output = if (r == .string) r.string else string(r, "output") orelse "";
        };
        if (eql(raw, "run_command")) {
            const code = if (reported) |r| member(r, "exit_code") else null;
            output = try antigravity.shellOutput(t.arena, output, if (code) |c| (if (c == .integer) c.integer else null) else null, &ok);
        }
        if (!ok) t.out.unpinAgent(id);
        try t.out.emit(.{ .tool_end = .{ .id = id, .name = name, .ok = ok, .output = output } });
        if (t.active.count() == 0 and t.out.composer != null) try t.out.beginRequest();
    }

    /// What a file tool wrote, drawn like `m.edit`'s own changes.
    fn changed(t: *Exchange, part: Value) !void {
        const path = antigravity.within(t.cwd, string(part, "path") orelse return);
        const new = string(part, "newText") orelse return;
        const old = string(part, "oldText") orelse "";
        if (eql(old, new)) return;
        try Output.childProgress(t.out, try change.encode(t.arena, .{ .kind = if (old.len == 0) .write else .edit, .path = path, .old = old, .new = new }, 0));
    }

    /// The whole turn's; agy counts cached input apart from the rest.
    fn usage(t: *Exchange, u: Value) void {
        const k = &t.result.tokens;
        k.cache_read = count(u, "cachedReadTokens");
        k.cache_write = count(u, "cachedWriteTokens");
        k.input = count(u, "inputTokens") +| k.cache_read.? +| k.cache_write.?;
        k.output = count(u, "outputTokens");
        k.reasoning = count(u, "thoughtTokens");
        if (member(u, "thoughtTokens") != null) t.result.reasoning_tokens = k.reasoning;
        k.total = k.input.? +| k.output.?;
    }
};

/// What agy's `ask_question` sends: each question a choice (`q1`) or array of
/// choices, beside an optional `q1_other` for an answer in the user's own words.
const Form = struct {
    fields: []const Field,
    next: usize = 0,
    answers: std.ArrayList(Answer) = .empty,

    const Answer = union(enum) {
        text: [2][]const u8,
        list: struct { key: []const u8, values: []const []const u8 },
    };

    const Field = struct {
        key: []const u8,
        question: []const u8,
        names: []const []const u8,
        values: []const []const u8,
        /// Where a typed answer goes, if one is taken.
        typed: ?[]const u8,
        multi: bool = false,
    };

    fn parseChoices(arena: Allocator, node: Value) error{OutOfMemory}!?struct { names: []const []const u8, values: []const []const u8 } {
        const list = member(node, "oneOf") orelse member(node, "anyOf") orelse {
            const plain = member(node, "enum") orelse return null;
            if (plain != .array or plain.array.items.len == 0) return null;
            const names = try arena.alloc([]const u8, plain.array.items.len);
            const values = try arena.alloc([]const u8, names.len);
            for (plain.array.items, names, values) |choice, *name, *value| {
                if (choice != .string) return null;
                value.* = choice.string;
                name.* = try oneLine(arena, choice.string, 300);
            }
            return .{ .names = names, .values = values };
        };
        if (list != .array or list.array.items.len == 0) return null;
        const names = try arena.alloc([]const u8, list.array.items.len);
        const values = try arena.alloc([]const u8, names.len);
        for (list.array.items, names, values) |choice, *name, *value| {
            value.* = string(choice, "const") orelse return null;
            name.* = try oneLine(arena, string(choice, "title") orelse value.*, 300);
        }
        return .{ .names = names, .values = values };
    }

    /// Null for a form the composer can't show whole.
    fn parse(arena: Allocator, params: Value) error{OutOfMemory}!?Form {
        if (!eql(string(params, "mode") orelse "", "form")) return null;
        const properties = member(member(params, "requestedSchema") orelse return null, "properties") orelse return null;
        if (properties != .object) return null;
        const all = &properties.object;
        var fields: std.ArrayList(Field) = .empty;
        for (all.keys(), all.values()) |key, p| {
            const kind = string(p, "type") orelse return null;
            if (std.mem.cutSuffix(u8, key, "_other")) |base| if (all.contains(base)) continue;
            const title = string(p, "title") orelse key;
            const other = try std.fmt.allocPrint(arena, "{s}_other", .{key});
            if (eql(kind, "array")) {
                const items = member(p, "items") orelse return null;
                const parsed = try parseChoices(arena, items) orelse return null;
                try fields.append(arena, .{ .key = key, .question = title, .names = parsed.names, .values = parsed.values, .typed = if (all.contains(other)) other else null, .multi = true });
                continue;
            }
            if (!eql(kind, "string")) return null;
            const parsed = try parseChoices(arena, p) orelse {
                if (member(p, "oneOf") != null or member(p, "anyOf") != null or member(p, "enum") != null) return null;
                try fields.append(arena, .{ .key = key, .question = title, .names = &.{}, .values = &.{}, .typed = key });
                continue;
            };
            try fields.append(arena, .{ .key = key, .question = title, .names = parsed.names, .values = parsed.values, .typed = if (all.contains(other)) other else null });
        }
        const total = fields.items.len;
        if (total == 0) return null;
        const about = string(params, "message") orelse "";
        for (fields.items, 1..) |*f, n| {
            // agy's own message only repeats the question or counts them.
            const lead = if (n > 1 or eql(about, f.question) or std.mem.startsWith(u8, about, "The agent has ")) "" else about;
            const text = try oneLine(arena, try std.mem.concat(arena, u8, &.{ lead, if (lead.len > 0) "  " else "", f.question }), 1200);
            f.question = if (total > 1) try std.fmt.allocPrint(arena, "{d} of {d} — {s}", .{ n, total, text }) else text;
        }
        return .{ .fields = fields.items };
    }

    fn write(form: Form, w: *Io.Writer, cancelled: bool) !void {
        if (cancelled or form.answers.items.len == 0) return w.writeAll("{\"action\":\"cancel\"}");
        try w.writeAll("{\"action\":\"accept\",\"content\":{");
        for (form.answers.items, 0..) |item, i| {
            if (i > 0) try w.writeByte(',');
            switch (item) {
                .text => |pair| {
                    try json.string(w, pair[0]);
                    try w.writeByte(':');
                    try json.string(w, pair[1]);
                },
                .list => |list| {
                    try json.string(w, list.key);
                    try w.writeAll(":[");
                    for (list.values, 0..) |v, j| {
                        if (j > 0) try w.writeByte(',');
                        try json.string(w, v);
                    }
                    try w.writeByte(']');
                },
            }
        }
        try w.writeAll("}}");
    }
};

/// The way out that allows nothing.
fn denial(options: []const Value) ?usize {
    for (options, 0..) |o, i| if (std.mem.startsWith(u8, string(o, "kind") orelse "", "reject")) return i;
    return null;
}

fn currentLevel(reply: Value) ?[]const u8 {
    const options = member(reply, "configOptions") orelse return null;
    if (options != .array) return null;
    for (options.array.items) |o| if (eql(string(o, "id") orelse "", "thought_level")) return string(o, "currentValue");
    return null;
}

/// Text from agy as one printable line. Line breaks stay visible, and so
/// does a cut: this is what the user decides on.
fn oneLine(arena: Allocator, text: []const u8, limit: usize) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    var i: usize = 0;
    while (i < trimmed.len) {
        if (out.items.len >= limit) {
            try out.print(arena, "… [{d} more bytes not shown]", .{trimmed.len - i});
            break;
        }
        const len = std.unicode.utf8ByteSequenceLength(trimmed[i]) catch 1;
        const end = @min(trimmed.len, i + len);
        const cp = std.unicode.utf8Decode(trimmed[i..end]) catch 0xFFFD;
        switch (cp) {
            '\n' => try out.appendSlice(arena, " ⏎ "),
            '\r' => {},
            '\t' => try out.append(arena, ' '),
            // Controls, and the marks that reorder or hide what follows.
            0...8, 0xb, 0xc, 0xe...0x1f, 0x7f...0x9f, 0x200b...0x200f, 0x202a...0x202e, 0x2060...0x2069, 0xfeff, 0xfffd => try out.append(arena, '?'),
            else => try out.appendSlice(arena, trimmed[i..end]),
        }
        i = end;
    }
    return out.items;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "only full approval starts agy with its prompts off" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const turn: antigravity.Turn = .{ .conversation = null, .model = "m", .prompt = "hi", .own_group = true };
    const argv = try turn.command(arena_state.allocator(), launch(.full));
    try testing.expectEqualStrings("agy", argv[argv.len - 3]);
    try testing.expectEqualStrings("acp", argv[argv.len - 2]);
    try testing.expectEqualStrings("--dangerously-skip-permissions", argv[argv.len - 1]);
    for ([_]antigravity.Approval{ .ask, .auto }) |approval| {
        try testing.expectEqual(1, launch(approval).len);
        try testing.expectEqualStrings("acp", launch(approval)[0]);
    }
    // No replacement prompt or tool bridge is claimed either.
    try testing.expect(std.mem.find(u8, initialize, "_meta") == null);
}

test "an approval shows the whole command and hides nothing in it" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("echo hi ⏎ rm -rf x", try oneLine(arena, "echo hi\r\nrm -rf x\n", 100));
    try testing.expectEqualStrings("a?b?c", try oneLine(arena, "a\x1bb\u{202e}c", 100));
    try testing.expectEqualStrings("abcd… [4 more bytes not shown]", try oneLine(arena, "abcdefgh", 4));
    const options = try std.json.parseFromSliceLeaky(Value, arena, "[{\"optionId\":\"allow\",\"kind\":\"allow_once\"},{\"optionId\":\"deny\",\"kind\":\"reject_once\"}]", .{});
    try testing.expectEqual(1, denial(options.array.items).?);
    try testing.expect(denial(options.array.items[0..1]) == null);
}

test "agy's questions become choices with room for another answer" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // As agy 1.6.7 wrote it, shortened.
    var form = (try Form.parse(arena, try std.json.parseFromSliceLeaky(Value, arena,
        \\{"sessionId":"s","mode":"form","message":"The agent has 2 questions.","requestedSchema":{"type":"object","properties":{
        \\"q1":{"type":"string","title":"Which color?","oneOf":[{"const":"1","title":"(Recommended) Blue"},{"const":"2","title":"Green"}]},
        \\"q1_other":{"type":"string","title":"Other"},
        \\"q2":{"type":"string","title":"Which size?","oneOf":[{"const":"1","title":"Small"},{"const":"2","title":"Large"}]}}}}
    , .{}))).?;
    try testing.expectEqual(2, form.fields.len);
    try testing.expectEqualStrings("1 of 2 — Which color?", form.fields[0].question);
    try testing.expectEqualStrings("(Recommended) Blue", form.fields[0].names[0]);
    try testing.expectEqualStrings("q1_other", form.fields[0].typed.?);
    try testing.expect(form.fields[1].typed == null);
    var written: Io.Writer.Allocating = .init(arena);
    try form.write(&written.writer, false);
    try form.answers.append(arena, .{ .text = .{ "q1_other", "a \"b\"" } });
    try form.write(&written.writer, false);
    try form.write(&written.writer, true);
    try testing.expectEqualStrings("{\"action\":\"cancel\"}{\"action\":\"accept\",\"content\":{\"q1_other\":\"a \\\"b\\\"\"}}{\"action\":\"cancel\"}", written.written());
    // Multi-select forms write arrays of values alongside optional other text.
    var multi = (try Form.parse(arena, try std.json.parseFromSliceLeaky(Value, arena,
        \\{"mode":"form","message":"Sizes?","requestedSchema":{"type":"object","properties":{
        \\"q1":{"type":"array","title":"Sizes?","items":{"anyOf":[{"const":"1","title":"S"},{"const":"2","title":"L"}]}},
        \\"q1_other":{"type":"string","title":"Other"}}}}
    , .{}))).?;
    try testing.expect(multi.fields[0].multi);
    try testing.expectEqualStrings("q1_other", multi.fields[0].typed.?);
    try multi.answers.append(arena, .{ .list = .{ .key = "q1", .values = &.{ "1", "2" } } });
    try multi.answers.append(arena, .{ .text = .{ "q1_other", "XL" } });
    var multi_out: Io.Writer.Allocating = .init(arena);
    try multi.write(&multi_out.writer, false);
    try testing.expectEqualStrings("{\"action\":\"accept\",\"content\":{\"q1\":[\"1\",\"2\"],\"q1_other\":\"XL\"}}", multi_out.written());
    // Unsupported types still fall back to chat.
    try testing.expect(try Form.parse(arena, try std.json.parseFromSliceLeaky(Value, arena,
        \\{"mode":"form","message":"Count?","requestedSchema":{"type":"object","properties":{"q1":{"type":"integer","title":"Count?"}}}}
    , .{})) == null);
}

test "ACP updates become rows, diffs, an answer and usage" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var written: Io.Writer.Allocating = .init(arena);
    var out: Output = .{ .mode = .json, .out = &written.writer, .err = &written.writer, .allocator = arena };
    var result: muse.Result = .{};
    var link: Link = .{};
    var t: Exchange = .{ .link = &link, .gpa = testing.allocator, .arena = arena, .io = testing.io, .out = &out, .result = &result, .cwd = "/w", .session = "s" };
    // As agy 1.6.6 wrote them, shortened.
    const lines =
        \\{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Looking."}}}
        \\{"sessionId":"s","update":{"sessionUpdate":"tool_call","toolCallId":"c1","name":"run_command","status":"in_progress","title":"echo hi; exit 3","rawInput":{"CommandLine":"echo hi; exit 3"}}}
        \\{"sessionId":"s","update":{"sessionUpdate":"tool_call_update","toolCallId":"c1","name":"run_command","status":"pending","rawInput":{"CommandLine":"echo hi; exit 3"}}}
        \\{"sessionId":"s","update":{"sessionUpdate":"tool_call_update","toolCallId":"c1","name":"run_command","status":"completed","rawInput":{"CommandLine":"echo hi; exit 3"},"content":[{"type":"content","content":{"type":"text","text":"Command exited with code 3.\n\nCommand output:\nhi\r\n"}}]}}
        \\{"sessionId":"other","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"a subagent"}}}
        \\{"sessionId":"s","update":{"sessionUpdate":"tool_call","toolCallId":"c2","name":"edit_file","status":"in_progress","rawInput":{"Path":"/w/n.txt"}}}
        \\{"sessionId":"s","update":{"sessionUpdate":"tool_call_update","toolCallId":"c2","name":"edit_file","status":"completed","rawInput":{"Path":"/w/n.txt"},"content":[{"type":"diff","path":"/w/n.txt","oldText":"a\nb\n","newText":"a\nc\n"}]}}
        \\{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":18933,"size":1048576}}
        \\{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Done."}}}
    ;
    var it = std.mem.splitScalar(u8, lines, '\n');
    while (it.next()) |line| try t.update(try std.json.parseFromSliceLeaky(Value, arena, line, .{}));
    t.usage(try std.json.parseFromSliceLeaky(Value, arena, "{\"inputTokens\":10,\"outputTokens\":4,\"cachedReadTokens\":30,\"thoughtTokens\":2,\"totalTokens\":44}", .{}));
    try testing.expectEqualStrings("Done.", result.text.items);
    try testing.expectEqual(2, result.tool_calls);
    try testing.expectEqual(18933, result.context.?);
    try testing.expectEqual(1048576, result.window.?);
    try testing.expectEqual(40, result.tokens.input.?);
    try testing.expectEqual(44, result.tokens.total.?);
    try testing.expectEqual(2, result.reasoning_tokens.?);
    const shown = written.written();
    for ([_][]const u8{ "hi\\n[exited with code 3]", "\"display\":\"n.txt\"" }) |wanted|
        try testing.expect(std.mem.find(u8, shown, wanted) != null);
    try testing.expect(std.mem.find(u8, shown, "a subagent") == null);
    try testing.expectEqual(1, std.mem.count(u8, shown, "\"id\":\"c1\",\"name\":\"bash\",\"arguments\""));
}

test "ACP invoke_subagent pins on late updates and unpins on nameless failure" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var written: Io.Writer.Allocating = .init(testing.allocator);
    defer written.deinit();
    var out: Output = .{ .mode = .tty, .out = &written.writer, .err = &written.writer, .allocator = testing.allocator };
    defer out.deinit();
    out.tty.screen_override = .{ .cols = 80, .rows = 24 };
    out.tty.started = 1;
    var result: muse.Result = .{};
    var link: Link = .{};
    var t: Exchange = .{ .link = &link, .gpa = testing.allocator, .arena = arena, .io = testing.io, .out = &out, .result = &result, .cwd = "/w", .session = "s" };

    // First event lacks rawInput; update supplies Role/Prompt; failure omits name.
    const updates =
        \\{"sessionId":"s","update":{"sessionUpdate":"tool_call","toolCallId":"sub1","name":"invoke_subagent","status":"pending"}}
        \\{"sessionId":"s","update":{"sessionUpdate":"tool_call_update","toolCallId":"sub1","name":"invoke_subagent","status":"in_progress","rawInput":{"Role":"Core Researcher","Prompt":"Survey src/core"}}}
        \\{"sessionId":"s","update":{"sessionUpdate":"tool_call","toolCallId":"sub2","name":"invoke_subagent","status":"completed","rawInput":{"Role":"Docs Researcher","Prompt":"Survey docs/"}}}
    ;
    var it = std.mem.splitScalar(u8, updates, '\n');
    while (it.next()) |line| try t.update(try std.json.parseFromSliceLeaky(Value, arena, line, .{}));
    try testing.expectEqual(@as(usize, 2), out.tty.pinned_agents.items.len);
    try testing.expectEqualStrings("Core Researcher", out.tty.pinned_agents.items[0].role.items);
    try testing.expectEqualStrings("Survey src/core", out.tty.pinned_agents.items[0].label.items);
    try testing.expectEqualStrings("Docs Researcher", out.tty.pinned_agents.items[1].role.items);

    try t.update(try std.json.parseFromSliceLeaky(Value, arena,
        \\{"sessionId":"s","update":{"sessionUpdate":"tool_call_update","toolCallId":"sub1","status":"failed"}}
    , .{}));
    try testing.expectEqual(@as(usize, 1), out.tty.pinned_agents.items.len);
    try testing.expectEqualStrings("sub2", out.tty.pinned_agents.items[0].id.items);
}
