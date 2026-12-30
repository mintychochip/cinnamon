//! Muse Code subscriptions, through the installed `muse` command. Meta only
//! honors the subscription inside its own client, so that client does the
//! work: it runs its own tools and keeps its own session, and mcode sends
//! prompts and shows what happens.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = std.os.linux;
const posix = std.posix;
const tui = @import("tui");
const interrupt = @import("../core/interrupt.zig");
const Tokens = @import("../core/usage.zig").Tokens;
const Output = @import("../ui/output.zig").Output;
const stopTree = @import("../tools/tools.zig").killTree;
const inbox = @import("../agent/inbox.zig");

pub const id = "muse-code";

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
    const result = try std.process.run(arena, io, .{
        .argv = try std.mem.concat(arena, []const u8, &.{ &command, args }),
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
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
    failure: ?[]const u8 = null,
};

pub fn run(arena: Allocator, io: Io, turn: Turn, out: *Output, result: *Result) !void {
    // A prompt can be larger than argv allows, and `muse` wants a real file.
    const fd = try posix.memfd_create("mcode-muse", linux.MFD.CLOEXEC);
    defer _ = linux.close(fd);
    const path = try std.fmt.allocPrint(arena, "/proc/{d}/fd/{d}", .{ linux.getpid(), fd });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = turn.prompt });

    var argv: std.ArrayList([]const u8) = .empty;
    // Its shell reaches the inbox through these two. The id is written even
    // when empty, or it would speak as whoever started us, and the binary
    // comes through /proc so a rebuild mid-session can't swap it out.
    try argv.appendSlice(arena, &.{ "env", "-u", "META_API_KEY" });
    try argv.append(arena, try std.fmt.allocPrint(arena, inbox.id_variable ++ "={s}", .{turn.agent_id}));
    try argv.append(arena, try std.fmt.allocPrint(arena, inbox.exe_variable ++ "=/proc/{d}/exe", .{linux.getpid()}));
    try argv.append(arena, "muse");
    try argv.appendSlice(arena, &.{ "exec", "--json", "--session-id", turn.session, "--model", turn.model, "--prompt-file", path });
    for (turn.images) |file| try argv.appendSlice(arena, &.{ "--image", file });
    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = if (turn.own_group) 0 else null,
    });
    const pid = child.id.?;
    defer interrupt.clearChild();
    var reaped = false;
    errdefer if (!reaped) {
        stopTree(arena, io, pid);
        child.kill(io);
    };

    var stream: Stream = .{ .arena = arena, .model = turn.model, .out = out, .result = result };
    var errors: std.ArrayList(u8) = .empty;
    var fds = [_]posix.pollfd{
        .{ .fd = child.stdout.?.handle, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = child.stderr.?.handle, .events = posix.POLL.IN, .revents = 0 },
        undefined, // composer
    };
    // `muse` stops its own tools on SIGINT, so it gets a moment to do that.
    var stopping: ?i64 = null;
    while (fds[0].fd >= 0 or fds[1].fd >= 0) {
        if (interrupt.requested()) {
            const now = tui.session.milliseconds();
            if (stopping == null) {
                stopping = now;
                _ = linux.kill(pid, .INT);
                // A second Ctrl-C exits mcode, and mustn't leave this behind.
                if (turn.own_group) interrupt.killChildNext(pid);
            } else if (now - stopping.? > 4000) {
                stopTree(arena, io, pid);
                break;
            }
        }
        if (out.composer != null) try out.poll(&fds, 50) else _ = try posix.poll(fds[0..2], 50);
        var buf: [16 * 1024]u8 = undefined;
        if (fds[0].fd >= 0 and fds[0].revents != 0) {
            const n = try posix.read(fds[0].fd, &buf);
            if (n == 0) fds[0].fd = -1 else try stream.feed(buf[0..n]);
        }
        if (fds[1].fd >= 0 and fds[1].revents != 0) {
            const n = try posix.read(fds[1].fd, &buf);
            if (n == 0) fds[1].fd = -1;
            // Only the end can explain a failure.
            if (errors.items.len > 64 * 1024) errors.clearRetainingCapacity();
            try errors.appendSlice(arena, buf[0..n]);
        }
    }
    interrupt.clearChild();
    const term = try child.wait(io);
    reaped = true;
    if (interrupt.requested()) return error.Interrupted;
    if (result.completed) return;
    if (term == .exited and term.exited == 127) {
        result.failure = "the muse command isn't installed; get Muse Code from Meta, then run mcode login muse-code";
    } else if (result.failure == null) {
        const text = std.mem.trim(u8, errors.items, " \r\n");
        const last = if (std.mem.findScalarLast(u8, text, '\n')) |i| text[i + 1 ..] else text;
        result.failure = if (last.len > 0) last else "muse stopped before the turn was complete";
    }
}

/// Reads `muse exec --json`: one event per line, most of them bookkeeping.
const Stream = struct {
    arena: Allocator,
    model: []const u8,
    out: *Output,
    result: *Result,
    line: std.ArrayList(u8) = .empty,
    active: usize = 0,
    /// Tool tasks by id, since only the proposal names the tool.
    tools: std.StringHashMapUnmanaged([]const u8) = .empty,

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
            if (s.live()) try s.start(call, name, name);
        } else if (eql(kind, "tool.result")) {
            const facts = member(payload, "correlation_facts") orelse payload;
            const tool = string(facts, "tool_name") orelse "tool";
            const name = label(tool);
            const call = string(payload, "call_id") orelse return;
            const body = string(payload, "text") orelse "";
            const shell = std.json.parseFromSliceLeaky(std.json.Value, s.arena, body, .{}) catch null;
            // What ran is only reported with its result. A live row gets its
            // real label now; a log line waited for it.
            const detail = if (eql(tool, "read_skill")) skillName(body) else if (shell) |v| string(v, "command") else if (member(payload, "edit_facts")) |v| string(v, "path") else null;
            if (!s.live() or (detail != null and s.out.mode == .tty)) try s.start(call, name, detail orelse name);
            const code = if (shell) |v| member(v, "exit_code") else null;
            const exited = code == null or code.? != .integer or code.?.integer == 0;
            try s.out.emit(.{ .tool_end = .{
                .id = call,
                .name = name,
                .ok = exited and eql(string(facts, "outcome") orelse "success", "success"),
                .output = if (shell) |v| string(v, "output") orelse body else body,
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

    fn live(s: *const Stream) bool {
        return s.out.mode == .tty or s.out.mode == .agent;
    }

    fn start(s: *Stream, call: []const u8, name: []const u8, display: []const u8) !void {
        try s.out.emit(.{ .tool_start = .{ .id = call, .name = name, .arguments = "", .display = display } });
    }

    fn usage(s: *Stream, payload: std.json.Value) !void {
        const models = member(payload, "models") orelse return;
        if (models != .array) return;
        const t = &s.result.tokens;
        for (models.array.items) |m| {
            if (eql(string(m, "model") orelse "", s.model)) s.result.model_used = true;
            add(&t.input, m, "input_tokens");
            add(&t.cache_read, m, "cached_tokens");
            add(&t.output, m, "output_tokens");
            add(&t.reasoning, m, "reasoning_tokens");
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

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn member(v: std.json.Value, name: []const u8) ?std.json.Value {
    if (v != .object) return null;
    const found = v.object.get(name) orelse return null;
    return if (found == .null) null else found;
}

fn string(v: std.json.Value, name: []const u8) ?[]const u8 {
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
        \\{"payload_type":"run.usage","payload":{"models":[{"model":"m","input_tokens":10,"cached_tokens":4,"output_tokens":3,"reasoning_tokens":1},{"model":"n","input_tokens":5,"output_tokens":2}]}}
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
