//! Muse Code subscriptions, through the installed `muse` command. Meta only
//! honors the subscription inside its own client, so that client does the
//! work: it runs its own tools and keeps its own session, and sairen sends
//! prompts and shows what happens.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("platform");
const posix = platform.posix;
const linux = platform.linux;
const tui = @import("tui");
const interrupt = @import("../core/interrupt.zig");
const Tokens = @import("../core/usage.zig").Tokens;
const thinking = @import("thinking.zig");
const Output = @import("../ui/output.zig").Output;
const stopTree = @import("../tools/tools.zig").killTree;
const inbox = @import("../agent/inbox.zig");
const json = @import("../core/json.zig");
const diff = @import("muse_diff.zig");
const acp_retry = @import("acp_retry.zig");
const script = @import("../tools/script.zig");

pub const id = "muse-code";
const capture_wait_s = 30;
const max_capture_bytes = 1024 * 1024;
const max_error_bytes = 64 * 1024;
const poll_ms = 50;

/// An API key outranks the account sign-in, and would be billed instead.
const command = [_][]const u8{ "env", "-u", "META_API_KEY", "muse" };

pub fn newSession(io: Io) [36]u8 {
    var b: [16]u8 = undefined;
    io.random(&b);
    b[6] = b[6] & 0x0f | 0x40;
    b[8] = b[8] & 0x3f | 0x80;
    const hex = std.fmt.bytesToHex(b, .lower);
    var out: [36]u8 = undefined;
    _ = std.fmt.bufPrint(&out, "{s}-{s}-{s}-{s}-{s}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] }) catch unreachable;
    return out;
}

/// `muse` with its output captured, or null if it isn't installed.
pub fn capture(arena: Allocator, io: Io, args: []const []const u8) !?std.process.RunResult {
    return captureCommand(arena, io, try std.mem.concat(arena, []const u8, &.{ &command, args }));
}

/// Any client run through `env`, or null if it isn't installed.
pub fn captureCommand(arena: Allocator, io: Io, argv: []const []const u8) !?std.process.RunResult {
    return captureWithin(arena, io, argv, capture_wait_s);
}

pub fn captureWithin(arena: Allocator, io: Io, argv: []const []const u8, seconds: i64) !?std.process.RunResult {
    const result = try std.process.run(arena, io, .{
        .argv = argv,
        .stdout_limit = .limited(max_capture_bytes),
        .stderr_limit = .limited(max_capture_bytes),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(seconds), .clock = .awake } },
    });
    // What `env` reports for a command it can't find.
    return if (result.term == .exited and result.term.exited == 127) null else result;
}

/// Runs Meta's own sign-in on this terminal.
pub fn login(io: Io) !bool {
    var child = try std.process.spawn(io, .{ .argv = &(command ++ .{"login"}) });
    return (try child.wait(io)).success();
}

pub const Turn = struct {
    session: []const u8,
    model: []const u8,
    prompt: []const u8,
    images: []const []const u8 = &.{},
    /// A subagent stays in its parent's group, which is how it's stopped.
    own_group: bool,
    /// Who this agent is to the inbox; empty without one.
    agent_id: []const u8 = "",
    /// Where Muse keeps its session logs, for showing what its file tools
    /// wrote; null shows no diffs.
    sessions: ?[]const u8 = null,
    /// Muse's own spelling of a thinking level; null leaves the turn
    /// to the tier the user saved in Muse itself.
    effort: ?[]const u8 = null,
    /// Idle silence watchdog in ms; 0 disables.
    stall_ms: u32 = acp_retry.default_stall_ms,
};

/// What one turn produced. Lives in the caller's arena.
pub const Result = struct {
    /// Text since the last tool call.
    text: std.ArrayList(u8) = .empty,
    tokens: Tokens = .{},
    tool_calls: usize = 0,
    /// The chosen model is among those the usage report names.
    model_used: bool = false,
    completed: bool = false,
    /// The conversation a client named itself; Muse is told its own.
    session: ?[]const u8 = null,
    /// The client no longer has the conversation it was asked to resume.
    lost: bool = false,
    /// Input tokens of the last request alone, where it's reported.
    context: ?u64 = null,
    /// How much the model can hold, where the client says.
    window: ?u64 = null,
    failure: ?[]const u8 = null,
    /// Failure occurred before any output/tool side effects and can be retried
    /// on a fresh process or request.
    retryable: bool = false,
    /// Static short label for the retry countdown footer.
    retry_reason: ?[]const u8 = null,
    /// Optional delay requested by the upstream error, in milliseconds.
    retry_after_ms: ?u64 = null,
    /// The level the client settled on, where it names one (agy over
    /// ACP does; Muse doesn't).
    settled_thinking: ?thinking.Level = null,
    /// The main model's reasoning tokens for this turn alone. `tokens`
    /// is the bill and can include other models and subagents, which
    /// the footer shouldn't credit to the model the user chose.
    reasoning_tokens: ?u64 = null,
};

pub fn run(arena: Allocator, io: Io, turn: Turn, out: *Output, result: *Result) !void {
    // A prompt can be larger than argv allows, and `muse` wants a real file.
    const file: platform.Handoff = try .init(arena, io, "sairen-muse", turn.prompt);
    defer file.deinit(io);

    var argv: std.ArrayList([]const u8) = .empty;
    // Its shell reaches the inbox through these two. The id is written even
    // when empty, or it would speak as whoever started us, and the binary
    // comes through /proc so a rebuild mid-session can't swap it out.
    try argv.appendSlice(arena, &.{ "env", "-u", "META_API_KEY" });
    try argv.append(arena, try std.fmt.allocPrint(arena, inbox.id_variable ++ "={s}", .{turn.agent_id}));
    try argv.append(arena, try std.fmt.allocPrint(arena, inbox.exe_variable ++ "={s}", .{try platform.exePath(arena)}));
    try argv.append(arena, "muse");
    try argv.appendSlice(arena, &.{ "exec", "--json", "--session-id", turn.session, "--model", turn.model, "--prompt-file", file.path });
    if (turn.effort) |effort| try argv.appendSlice(arena, &.{ "--reasoning-effort", effort });
    for (turn.images) |picture| try argv.appendSlice(arena, &.{ "--image", picture });
    var stream: Stream = .{ .arena = arena, .model = turn.model, .out = out, .result = result, .io = io, .turn = turn };
    const ended = try drive(arena, io, argv.items, null, turn.own_group, out, &stream, turn.stall_ms);
    if (result.completed) return;
    if (ended.stalled) {
        const secs = @max(@as(u32, 1), (turn.stall_ms + 999) / 1000);
        result.failure = try std.fmt.allocPrint(arena, "muse stopped responding: no activity for {d}s", .{secs});
        if (result.tool_calls == 0 and result.text.items.len == 0) {
            result.retryable = true;
            result.retry_reason = "Client stalled";
        }
    } else if (ended.missing()) {
        result.failure = "the muse command isn't installed; get Muse Code from Meta, then run cin login muse-code";
    } else if (result.failure == null) {
        result.failure = ended.reason() orelse "muse stopped before the turn was complete";
    }
}

/// How a client's process finished.
pub const Ended = struct {
    term: std.process.Child.Term,
    errors: []const u8,
    stalled: bool = false,

    /// What `env` reports for a command it can't find.
    pub fn missing(e: Ended) bool {
        return e.term == .exited and e.term.exited == 127;
    }

    /// The last thing it said on stderr.
    pub fn reason(e: Ended) ?[]const u8 {
        const text = std.mem.trim(u8, e.errors, " \r\n");
        const last = if (std.mem.findScalarLast(u8, text, '\n')) |i| text[i + 1 ..] else text;
        return if (last.len > 0) last else null;
    }
};

/// Runs a client that does a whole turn by itself, feeding its stdout to
/// `stream` while the composer stays live and Ctrl-C still works.
pub fn drive(arena: Allocator, io: Io, argv: []const []const u8, stdin: ?Io.File, own_group: bool, out: *Output, stream: anytype, stall_ms: u32) !Ended {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = @import("../ui/secrets.zig").environment(),
        .stdin = if (stdin) |file| .{ .file = file } else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = if (comptime platform.is_windows) null else if (own_group) 0 else null,
    });
    const pid = child.id.?;
    defer interrupt.clearChild();
    var reaped = false;
    errdefer if (!reaped) {
        stopTree(arena, io, platform.fdOfHandle(pid));
        child.kill(io);
    };

    var errors: std.ArrayList(u8) = .empty;
    var fds = [_]posix.pollfd{
        .{ .fd = platform.fdOfHandle(child.stdout.?.handle), .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = platform.fdOfHandle(child.stderr.?.handle), .events = posix.POLL.IN, .revents = 0 },
        undefined, // composer
    };
    // It stops its own tools on SIGINT, so it gets a moment to do that.
    var stopping: ?i64 = null;
    var last_activity = tui.session.milliseconds();
    var stalled = false;
    while (fds[0].fd >= 0 or fds[1].fd >= 0) {
        if (interrupt.requested()) {
            const now = tui.session.milliseconds();
            if (stopping == null) {
                stopping = now;
                _ = linux.kill(platform.fdOfHandle(pid), .INT);
                // A second Ctrl-C exits sairen, and mustn't leave this behind.
                if (own_group) interrupt.killChildNext(platform.fdOfHandle(pid));
            } else if (now - stopping.? > 4000) {
                stopTree(arena, io, platform.fdOfHandle(pid));
                break;
            }
        }
        if (stream.isBusy()) {
            last_activity = tui.session.milliseconds();
        } else if (stall_ms != 0 and stopping == null and tui.session.milliseconds() - last_activity > stall_ms) {
            stalled = true;
            stopTree(arena, io, platform.fdOfHandle(pid));
            break;
        }
        if (out.composer != null) try out.poll(&fds, poll_ms) else _ = try posix.poll(fds[0..2], poll_ms);
        var buf: [16 * 1024]u8 = undefined;
        if (fds[0].fd >= 0 and fds[0].revents != 0) {
            const n = try posix.read(fds[0].fd, &buf);
            if (n == 0) fds[0].fd = -1 else {
                last_activity = tui.session.milliseconds();
                try stream.feed(buf[0..n]);
            }
        }
        if (fds[1].fd >= 0 and fds[1].revents != 0) {
            const n = try posix.read(fds[1].fd, &buf);
            if (n == 0) fds[1].fd = -1 else last_activity = tui.session.milliseconds();
            // Only the end can explain a failure.
            if (errors.items.len > max_error_bytes) errors.clearRetainingCapacity();
            try errors.appendSlice(arena, buf[0..n]);
        }
    }
    interrupt.clearChild();
    const term = try child.wait(io);
    reaped = true;
    if (interrupt.requested()) return error.Interrupted;
    return .{ .term = term, .errors = errors.items, .stalled = stalled };
}

/// Reads `muse exec --json`: one event per line, most of them bookkeeping.
const Stream = struct {
    arena: Allocator,
    model: []const u8,
    out: *Output,
    result: *Result,
    /// Both null in tests that only read events.
    io: ?Io = null,
    turn: ?Turn = null,
    log: ?[]const u8 = null,
    line: std.ArrayList(u8) = .empty,
    active: usize = 0,
    /// Tool tasks by id, since only the proposal names the tool.
    tools: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub fn isBusy(s: *const Stream) bool {
        return s.active > 0;
    }

    fn feed(s: *Stream, bytes: []const u8) !void {
        var rest = bytes;
        while (std.mem.findScalar(u8, rest, '\n')) |i| {
            try s.line.appendSlice(s.arena, rest[0..i]);
            try s.event(s.line.items);
            s.line.clearRetainingCapacity();
            rest = rest[i + 1 ..];
        }
        try s.line.appendSlice(s.arena, rest);
    }

    fn event(s: *Stream, text: []const u8) !void {
        // Kept for the turn: tool names and failures point into it.
        const root = std.json.parseFromSliceLeaky(std.json.Value, s.arena, text, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return, // Not an event.
        };
        const kind = string(root, "payload_type") orelse return;
        const payload = member(root, "payload") orelse return;
        const r = s.result;
        if (eql(kind, "run.output.delta")) {
            const delta = string(payload, "text") orelse return;
            try r.text.appendSlice(s.arena, delta);
            try s.out.emit(.{ .text = delta });
        } else if (eql(kind, "task.lifecycle.proposed")) {
            const e = member(payload, "event") orelse return;
            const name = std.mem.cutPrefix(u8, string(e, "task_kind") orelse return, "tool.") orelse return;
            try s.tools.put(s.arena, string(e, "task_id") orelse return, label(name));
        } else if (eql(kind, "task.lifecycle.started")) {
            const e = member(payload, "event") orelse return;
            const name = s.tools.get(string(e, "task_id") orelse return) orelse return;
            const call = string(member(e, "background_target") orelse return, "tool_call_id") orelse return;
            r.tool_calls += 1;
            r.text.clearRetainingCapacity();
            s.active += 1;
            // No arguments yet, so the terminal row is just the tool and
            // its spinner; a subagent's step still names what it's doing.
            if (s.live()) try s.start(call, name, "", if (s.out.mode == .tty) "" else name);
        } else if (eql(kind, "tool.result")) {
            const facts = member(payload, "correlation_facts") orelse payload;
            const tool = string(facts, "tool_name") orelse "tool";
            const name = label(tool);
            const call = string(payload, "call_id") orelse return;
            const body = string(payload, "text") orelse "";
            const shell = std.json.parseFromSliceLeaky(std.json.Value, s.arena, body, .{}) catch null;
            const code = if (shell) |v| member(v, "exit_code") else null;
            const exited = code == null or code.? != .integer or code.?.integer == 0;
            const ok = exited and eql(string(facts, "outcome") orelse "success", "success");
            // What ran is only reported with its result, label included,
            // so a live row stays generic while the shell works and gets
            // its real name as it settles. A log line waited for it.
            const ran = if (shell) |v| string(v, "command") else null;
            var arguments: []const u8 = "";
            const detail: ?[]const u8 = if (eql(tool, "read_skill"))
                skillName(body)
            else if (ran) |command_text| blk: {
                arguments = try shellArguments(s.arena, shell.?, command_text);
                break :blk try shellDisplay(s.arena, shell.?, command_text, ok);
            } else if (member(payload, "edit_facts")) |v| string(v, "path") else null;
            if (!s.live() or (detail != null and s.out.mode == .tty)) try s.start(call, name, arguments, detail orelse name);
            if (ok and s.live() and (eql(tool, "edit_file") or eql(tool, "write_file"))) try s.changes(call, body);
            try s.out.emit(.{ .tool_end = .{
                .id = call,
                .name = name,
                .ok = ok,
                .output = if (shell) |v| string(v, "output") orelse body else body,
                .shell = if (ran) |command_text| try script.summarizeShell(s.arena, command_text) else null,
            } });
            s.active -|= 1;
            if (s.active == 0 and s.out.composer != null) try s.out.beginRequest();
        } else if (eql(kind, "run.usage")) {
            try s.usage(payload);
        } else if (std.mem.cutPrefix(u8, kind, "run.terminal.")) |ending| {
            r.completed = eql(ending, "completed");
            // Not every reply is streamed.
            if (r.completed and r.text.items.len == 0) if (string(payload, "text")) |t| if (t.len > 0) {
                try r.text.appendSlice(s.arena, t);
                try s.out.emit(.{ .text = t });
            };
            if (!r.completed) r.failure = string(payload, "reason") orelse string(payload, "text") orelse ending;
        }
    }

    /// What a file tool wrote, settled above its row like `m.edit`.
    fn changes(s: *Stream, call: []const u8, body: []const u8) !void {
        const io = s.io orelse return;
        const turn = s.turn orelse return;
        if (s.log == null) s.log = diff.findLog(s.arena, io, turn.sessions orelse return, turn.session);
        const depth = @intFromBool(!turn.own_group);
        for (diff.reports(s.arena, io, s.log orelse return, call, body, depth)) |report|
            try Output.childProgress(s.out, report);
    }

    fn live(s: *const Stream) bool {
        return s.out.mode == .tty or s.out.mode == .agent;
    }

    fn start(s: *Stream, call: []const u8, name: []const u8, arguments: []const u8, display: []const u8) !void {
        try s.out.emit(.{ .tool_start = .{ .id = call, .name = name, .arguments = arguments, .display = display } });
    }

    fn usage(s: *Stream, payload: std.json.Value) !void {
        const models = member(payload, "models") orelse return;
        if (models != .array) return;
        const t = &s.result.tokens;
        for (models.array.items) |m| {
            const mine = eql(string(m, "model") orelse "", s.model);
            if (mine) s.result.model_used = true;
            add(&t.input, m, "input_tokens");
            add(&t.cache_read, m, "cached_tokens");
            add(&t.output, m, "output_tokens");
            add(&t.reasoning, m, "reasoning_tokens");
            // A lone entry is the main model whatever alias Muse
            // reports it under; beside others, only the chosen one is.
            if (mine or models.array.items.len == 1) add(&s.result.reasoning_tokens, m, "reasoning_tokens");
        }
        t.finish(false);
    }

    fn add(total: *?u64, m: std.json.Value, name: []const u8) void {
        const v = member(m, name) orelse return;
        if (v == .integer and v.integer >= 0) total.* = (total.* orelse 0) +| @as(u64, @intCast(v.integer));
    }
};

/// What a row calls a tool. A skill's row is about the skill, the way a
/// file card says "Read" rather than naming the function behind it.
fn label(tool: []const u8) []const u8 {
    return if (eql(tool, "read_skill")) "Skill" else tool;
}

/// The skill a `read_skill` result loaded, from the header Muse puts on
/// every one of them, errors included:
/// `<read-skill-result name="impeccable" status="ok">`. The arguments
/// never cross the wire, so this is the only place the name appears.
fn skillName(body: []const u8) ?[]const u8 {
    const rest = std.mem.cutPrefix(u8, body, "<read-skill-result name=\"") orelse return null;
    const end = std.mem.findAny(u8, rest, "\"\r\n") orelse return null;
    return if (end == 0 or rest[end] != '"') null else rest[0..end];
}

/// What a Bash row says. Muse's shell result carries the model's own
/// short label beside the command (`"description":"Inspect footer
/// metrics"`), and that label is the one thing in the event written for
/// a person, so it wins whenever it's usable. A failure also names what
/// ran, since a label alone can't be debugged, and a missing label falls
/// back to the same action summary a native script gets rather than to
/// the raw shell, heredocs and section markers included.
fn shellDisplay(arena: Allocator, shell: std.json.Value, command_text: []const u8, ok: bool) error{OutOfMemory}![]const u8 {
    const shown = if (string(shell, "description")) |text| try cleanLabel(arena, text) else null;
    if (shown) |text| {
        if (ok) return text;
        const summary = try script.summarizeShell(arena, command_text);
        return if (summary.len == 0) text else std.fmt.allocPrint(arena, "{s} · {s}", .{ text, summary });
    }
    return script.summarizeShell(arena, command_text);
}

/// The exact command and label, in the arguments every other tool already
/// carries. The row may paraphrase, but a JSON reader still gets what ran.
fn shellArguments(arena: Allocator, shell: std.json.Value, command_text: []const u8) error{OutOfMemory}![]const u8 {
    var written: Io.Writer.Allocating = .init(arena);
    written.writer.writeAll("{\"command\":") catch return error.OutOfMemory;
    json.string(&written.writer, command_text) catch return error.OutOfMemory;
    if (string(shell, "description")) |text| json.field(&written.writer, "description", text) catch return error.OutOfMemory;
    written.writer.writeAll("}") catch return error.OutOfMemory;
    return written.written();
}

/// One bounded line, or null when there's no label in there. The text
/// comes from another client, so controls and newlines don't survive it.
pub fn cleanLabel(arena: Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var pending_space = false;
    for (text) |c| {
        if (c <= ' ' or c == 0x7f) {
            pending_space = out.items.len > 0;
            continue;
        }
        if (pending_space) try out.append(arena, ' ');
        pending_space = false;
        try out.append(arena, c);
    }
    if (out.items.len == 0) return null;
    if (out.items.len <= 96) return out.items;
    var end: usize = 96;
    while (end > 0 and out.items[end] & 0xC0 == 0x80) end -= 1;
    return try std.mem.concat(arena, u8, &.{ std.mem.trimEnd(u8, out.items[0..end], " "), "…" });
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn member(v: std.json.Value, name: []const u8) ?std.json.Value {
    if (v != .object) return null;
    const found = v.object.get(name) orelse return null;
    return if (found == .null) null else found;
}

pub fn string(v: std.json.Value, name: []const u8) ?[]const u8 {
    const found = member(v, name) orelse return null;
    return if (found == .string) found.string else null;
}

test "a recorded turn yields its tools, answer and usage at every split point" {
    const testing = std.testing;
    const turn =
        \\{"payload_type":"run.output.delta","payload":{"text":"Looking."}}
        \\{"payload_type":"task.lifecycle.proposed","payload":{"event":{"task_id":"t0","task_kind":"model.meta.response"}}}
        \\{"payload_type":"task.lifecycle.started","payload":{"event":{"task_id":"t0"}}}
        \\{"payload_type":"task.lifecycle.proposed","payload":{"event":{"task_id":"t1","task_kind":"tool.bash"}}}
        \\{"payload_type":"task.lifecycle.started","payload":{"event":{"task_id":"t1","background_target":{"tool_call_id":"c1"}}}}
        \\{"payload_type":"tool.result","payload":{"call_id":"c1","text":"{\"command\":\"false\",\"exit_code\":1,\"output\":\"nope\\n\"}","correlation_facts":{"tool_name":"bash","outcome":"success"}}}
        \\not json
        \\{"payload_type":"run.output.delta","payload":{"text":"4"}}
        \\{"payload_type":"run.output.delta","payload":{"text":"1"}}
        \\{"payload_type":"run.usage","payload":{"models":[{"model":"m","input_tokens":10,"cached_tokens":4,"output_tokens":3,"reasoning_tokens":1},{"model":"n","input_tokens":5,"output_tokens":2,"reasoning_tokens":6}]}}
        \\{"payload_type":"run.terminal.completed","payload":{"terminal":"completed","text":"41","reason":null}}
        \\
    ;
    for ([_]usize{ 1, 7, 64, turn.len }) |step| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var written: Io.Writer.Allocating = .init(arena);
        var out: Output = .{ .mode = .json, .out = &written.writer, .err = &written.writer, .allocator = arena };
        var result: Result = .{};
        var s: Stream = .{ .arena = arena, .model = "m", .out = &out, .result = &result };
        var at: usize = 0;
        while (at < turn.len) : (at += step) try s.feed(turn[at..@min(turn.len, at + step)]);
        try testing.expect(result.completed and result.model_used);
        try testing.expectEqualStrings("41", result.text.items);
        try testing.expectEqual(1, result.tool_calls);
        try testing.expectEqual(15, result.tokens.input.?);
        try testing.expectEqual(4, result.tokens.cache_read.?);
        try testing.expectEqual(20, result.tokens.total.?);
        // The bill carries the other model's reasoning; the footer doesn't.
        try testing.expectEqual(7, result.tokens.reasoning.?);
        try testing.expectEqual(1, result.reasoning_tokens.?);
        try testing.expect(std.mem.find(u8, written.written(), "\"name\":\"bash\",\"ok\":false,\"output\":\"nope\\n\"") != null);
    }
}

test "an unstreamed answer is shown and a failed run says why" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var written: Io.Writer.Allocating = .init(arena);
    var out: Output = .{ .mode = .json, .out = &written.writer, .err = &written.writer, .allocator = arena };
    var whole: Result = .{};
    var s: Stream = .{ .arena = arena, .model = "m", .out = &out, .result = &whole };
    try s.feed("{\"payload_type\":\"run.terminal.completed\",\"payload\":{\"text\":\"Hi\"}}\n");
    try testing.expectEqualStrings("Hi", whole.text.items);
    var failed: Result = .{};
    s.result = &failed;
    try s.feed("{\"payload_type\":\"run.terminal.failed\",\"payload\":{\"text\":null,\"reason\":\"out of quota\"}}\n");
    try testing.expect(!failed.completed);
    try testing.expectEqualStrings("out of quota", failed.failure.?);
}

test "a skill row names the skill Muse read" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var written: Io.Writer.Allocating = .init(arena);
    var out: Output = .{ .mode = .json, .out = &written.writer, .err = &written.writer, .allocator = arena };
    var result: Result = .{};
    var s: Stream = .{ .arena = arena, .model = "m", .out = &out, .result = &result };
    // As recorded from `muse exec --json`: the proposal and the start
    // carry no arguments, and the start doesn't even name the call, so
    // the result's header is the only place the skill appears.
    try s.feed(
        \\{"payload_type":"task.lifecycle.proposed","payload":{"event":{"task_id":"t1","task_kind":"tool.read_skill"}}}
        \\{"payload_type":"task.lifecycle.started","payload":{"event":{"task_id":"t1","span_id":"x"}}}
        \\{"payload_type":"tool.result","payload":{"call_id":"c1","text":"<read-skill-result name=\"impeccable\" status=\"ok\">\n<metadata>","correlation_facts":{"tool_name":"read_skill","outcome":"success"}}}
        \\{"payload_type":"tool.result","payload":{"call_id":"c2","text":"<read-skill-result name=\"bundled:table-fit\" status=\"ok\">\n<metadata>","correlation_facts":{"tool_name":"read_skill","outcome":"success"}}}
        \\{"payload_type":"tool.result","payload":{"call_id":"c3","text":"<read-skill-result name=\"no-such-skill\" status=\"error\">\n<metadata>","correlation_facts":{"tool_name":"read_skill","outcome":"success"}}}
        \\{"payload_type":"tool.result","payload":{"call_id":"c4","text":"something else entirely","correlation_facts":{"tool_name":"read_skill","outcome":"success"}}}
        \\{"payload_type":"tool.result","payload":{"call_id":"c5","text":"<read-skill-result name=\"impeccable\" status=\"ok\">","correlation_facts":{"tool_name":"read_file","outcome":"success"}}}
        \\
    );
    for ([_][]const u8{
        "\"name\":\"Skill\",\"arguments\":\"\",\"display\":\"impeccable\"",
        "\"name\":\"Skill\",\"arguments\":\"\",\"display\":\"bundled:table-fit\"",
        "\"name\":\"Skill\",\"arguments\":\"\",\"display\":\"no-such-skill\"",
        // A result this can't read still gets a row, and another tool
        // printing the same header doesn't become a skill.
        "\"name\":\"Skill\",\"arguments\":\"\",\"display\":\"Skill\"",
        "\"name\":\"read_file\",\"arguments\":\"\",\"display\":\"read_file\"",
    }) |wanted| try testing.expect(std.mem.find(u8, written.written(), wanted) != null);

    // The same events on a terminal, where no row existed before the
    // result arrived. A successful tool's output never reaches the
    // transcript, so the name can only have come from the row.
    var screen: Io.Writer.Allocating = .init(arena);
    var tty: Output = .{ .mode = .tty, .out = &screen.writer, .err = &screen.writer, .allocator = arena };
    defer tty.deinit();
    s.out = &tty;
    try s.feed(
        \\{"payload_type":"task.lifecycle.proposed","payload":{"event":{"task_id":"t9","task_kind":"tool.read_skill"}}}
        \\{"payload_type":"task.lifecycle.started","payload":{"event":{"task_id":"t9","span_id":"x"}}}
        \\{"payload_type":"tool.result","payload":{"call_id":"c9","text":"<read-skill-result name=\"impeccable\" status=\"ok\">\n<metadata>","correlation_facts":{"tool_name":"read_skill","outcome":"success"}}}
        \\
    );
    try testing.expect(std.mem.find(u8, screen.written(), "Skill") != null);
    try testing.expect(std.mem.find(u8, screen.written(), "impeccable") != null);
    try testing.expect(std.mem.find(u8, screen.written(), "read_skill") == null);
}

test "a Bash row wears the label Muse sent, and keeps the command in its arguments" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var written: Io.Writer.Allocating = .init(arena);
    var out: Output = .{ .mode = .json, .out = &written.writer, .err = &written.writer, .allocator = arena };
    var result: Result = .{};
    var s: Stream = .{ .arena = arena, .model = "m", .out = &out, .result = &result };
    // As recorded from `muse exec --json`, which puts the model's own
    // short label beside the command it ran.
    try s.feed(
        \\{"payload_type":"tool.result","payload":{"call_id":"c1","text":"{\"command\":\"sed -n '1,20p' src/a.zig; echo ===X; grep -rn metrics src | head -n 60\",\"description\":\"Inspect footer metrics\",\"exit_code\":0,\"output\":\"ok\"}","correlation_facts":{"tool_name":"bash","outcome":"success"}}}
        \\{"payload_type":"tool.result","payload":{"call_id":"c2","text":"{\"command\":\"git -C ../quant status --short --branch\",\"description\":\"Check quant repo\",\"exit_code\":128,\"output\":\"fatal: not a git repository\"}","correlation_facts":{"tool_name":"bash","outcome":"success"}}}
        \\{"payload_type":"tool.result","payload":{"call_id":"c3","text":"{\"command\":\"sed -n '1,20p' src/a.zig; echo ===X; grep -rn metrics src | head -n 60\",\"exit_code\":0,\"output\":\"ok\"}","correlation_facts":{"tool_name":"bash","outcome":"success"}}}
        \\{"payload_type":"tool.result","payload":{"call_id":"c4","text":"{\"command\":\"cat data.txt\",\"description\":\"  \\n  \",\"exit_code\":0,\"output\":\"41\"}","correlation_facts":{"tool_name":"bash","outcome":"success"}}}
        \\{"payload_type":"tool.result","payload":{"call_id":"c5","text":"{\"command\":\"cat data.txt\",\"description\":\"Inspect\\nmetrics   closely\",\"exit_code\":0,\"output\":\"41\"}","correlation_facts":{"tool_name":"bash","outcome":"success"}}}
        \\
    );
    for ([_][]const u8{
        // The label is the row, while the exact command and label stay
        // in the arguments a JSON reader already gets for other tools.
        "\"display\":\"Inspect footer metrics\"",
        "sed -n '1,20p' src/a.zig; echo ===X; grep -rn metrics src | head -n 60",
        // A failure also says what ran, since the label alone can't be
        // debugged, and it says it in actions rather than shell.
        "\"display\":\"Check quant repo · git status in ../quant\"",
        // Without a usable label, the command is summarized the same
        // way a native script is, instead of landing in the row raw.
        "\"display\":\"read src/a.zig:1–20 · search \\\"metrics\\\" in src\"",
        "\"display\":\"read data.txt\"",
        "\"display\":\"Inspect metrics closely\"",
    }) |wanted| try testing.expect(std.mem.find(u8, written.written(), wanted) != null);

    // The transcript gets the label, the actions and the output, not the
    // shell behind them.
    var screen: Io.Writer.Allocating = .init(arena);
    var tty: Output = .{ .mode = .tty, .out = &screen.writer, .err = &screen.writer, .allocator = arena };
    defer tty.deinit();
    s.out = &tty;
    try s.feed(
        \\{"payload_type":"tool.result","payload":{"call_id":"c9","text":"{\"command\":\"sed -n '2002,2145p' src/tui.zig; echo ===STATS; grep -rn metrics src | head -n 60\",\"description\":\"Inspect footer metrics\",\"exit_code\":0,\"output\":\"ok\"}","correlation_facts":{"tool_name":"bash","outcome":"success"}}}
        \\
    );
    for ([_][]const u8{ "Inspect footer metrics", "tui.zig", "└" }) |shown|
        try testing.expect(std.mem.find(u8, screen.written(), shown) != null);
    try testing.expect(std.mem.find(u8, screen.written(), "sed -n") == null);
    try testing.expect(std.mem.find(u8, screen.written(), "===STATS") == null);
}
