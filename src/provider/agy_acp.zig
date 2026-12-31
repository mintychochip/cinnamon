//! An interactive Antigravity session over the Agent Client Protocol: one
//! `agy acp` process kept for the whole session, JSON-RPC on its stdin and
//! stdout. It's the interface Google documents for third-party clients, and
//! cinnamon is only that client: agy runs its own loop, tools and sign-in, and
//! what it asks permission for is the user's to answer. `antigravity.zig`
//! has the terms this follows.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const linux = @import("platform").linux;
const posix = std.posix;
const tui = @import("tui");
const interrupt = @import("../core/interrupt.zig");
const json = @import("../core/json.zig");
const Output = @import("../ui/output.zig").Output;
const image = @import("../ui/image.zig");
const change = @import("../tools/change.zig");
const stopTree = @import("../tools/tools.zig").killTree;
const antigravity = @import("antigravity.zig");
const thinking = @import("thinking.zig");
const muse = @import("muse.zig");
const member = muse.member;
const string = muse.string;
const count = antigravity.count;

fn launch(approval: antigravity.Approval) []const []const u8 {
    return if (approval == .full) &.{ "acp", antigravity.approve_all } else &.{"acp"};
}

const initialize = "{\"protocolVersion\":1,\"clientCapabilities\":{},\"clientInfo\":{\"name\":\"cinnamon\",\"title\":\"Cinnamon\",\"version\":\"1\"}}";

/// How long agy gets to wind a cancelled turn down.
const grace_ms = 4000;
const poll_ms = 50;

/// The process and what it already knows. Outlives turns, so it owns its
/// memory through the agent's allocator.
pub const Link = struct {
    child: ?std.process.Child = null,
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

    /// Lets agy end by itself, which closing its input does. Nothing waits:
    /// this runs when cinnamon exits or moves to another provider.
    pub fn close(l: *Link, gpa: Allocator, io: Io) void {
        if (l.child) |*child| {
            if (child.stdin) |file| file.close(io);
            if (child.stdout) |file| file.close(io);
            _ = linux.kill(child.id.?, .TERM);
            l.child = null;
        }
        l.forget(gpa);
    }

    fn forget(l: *Link, gpa: Allocator) void {
        l.line.clearAndFree(gpa);
        for ([_]*?[]u8{ &l.attached, &l.model, &l.level }) |slot| set(gpa, slot, null) catch unreachable;
    }

    /// Kills whatever is left and says how it ended.
    fn stop(l: *Link, gpa: Allocator, arena: Allocator, io: Io) ?std.process.Child.Term {
        l.forget(gpa);
        var child = l.child orelse return null;
        l.child = null;
        interrupt.clearChild();
        stopTree(arena, io, child.id.?);
        return child.wait(io) catch null;
    }

    fn set(gpa: Allocator, slot: *?[]u8, value: ?[]const u8) error{OutOfMemory}!void {
        const copy = if (value) |v| try gpa.dupe(u8, v) else null;
        if (slot.*) |old| gpa.free(old);
        slot.* = copy;
    }

    /// agy went away between turns, as after an update.
    fn hungUp(l: *const Link) bool {
        const child = l.child orelse return false;
        var fds = [_]posix.pollfd{.{ .fd = child.stdout.?.handle, .events = 0, .revents = 0 }};
        _ = posix.poll(&fds, 0) catch return true;
        return fds[0].revents & (posix.POLL.HUP | posix.POLL.ERR) != 0;
    }

    pub fn run(l: *Link, gpa: Allocator, arena: Allocator, io: Io, turn: antigravity.Turn, out: *Output, result: *muse.Result) !void {
        const cwd = try std.process.currentPathAlloc(io, arena);
        var t: Exchange = .{ .link = l, .gpa = gpa, .arena = arena, .io = io, .out = out, .result = result, .cwd = cwd };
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
        if (l.child == null) {
            l.child = try std.process.spawn(io, .{
                .argv = try turn.command(arena, launch(turn.approval)),
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .ignore,
                .pgid = 0,
            });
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
    active: std.StringHashMapUnmanaged(void) = .empty,
    /// Unanswered permission requests; the first is on screen.
    requests: std.ArrayList(Request) = .empty,
    asked: bool = false,
    cancelled_at: ?i64 = null,

    const Request = struct { id: Value, call: ?Value, options: []const Value };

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
        try w.writeAll(",\"mcpServers\":[]}");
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

    fn send(t: *Exchange, message: []const u8) !void {
        const child = &(t.link.child orelse return);
        // A closed pipe shows up as the end of its output, with a reason.
        child.stdin.?.writeStreamingAll(t.io, message) catch {};
    }

    /// Sends a request and handles everything that arrives before its
    /// answer. Null when agy refused or is gone, with the reason kept.
    fn call(t: *Exchange, method: []const u8, params: []const u8) !?Value {
        const l = t.link;
        l.next_id += 1;
        const id = l.next_id;
        try t.send(try std.fmt.allocPrint(t.arena, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}\n", .{ id, method, params }));
        while (true) {
            while (std.mem.findScalar(u8, l.line.items, '\n')) |end| {
                const text = try t.arena.dupe(u8, l.line.items[0..end]);
                l.line.replaceRangeAssumeCapacity(0, end + 1, &.{});
                const root = std.json.parseFromSliceLeaky(Value, t.arena, text, .{}) catch |err| switch (err) {
                    error.OutOfMemory => |e| return e,
                    else => continue,
                };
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
                        "Antigravity isn't signed in; run cmn login antigravity"
                    else
                        why[0 .. std.mem.findAny(u8, why, "\r\n") orelse why.len];
                    return null;
                }
                return member(root, "result") orelse .{ .object = .empty };
            }
            try t.askNext();
            if (interrupt.requested()) try t.cancel();
            if (!try t.read()) {
                const term = l.stop(t.gpa, t.arena, t.io);
                t.result.failure = if (term != null and term.? == .exited and term.?.exited == 127)
                    antigravity.not_installed
                else
                    "agy stopped before the turn was complete; its log is under ~/.gemini/antigravity-cli/log";
                return null;
            }
        }
    }

    /// False at the end of agy's output.
    fn read(t: *Exchange) !bool {
        const child = &(t.link.child orelse return false);
        var fds = [_]posix.pollfd{
            .{ .fd = child.stdout.?.handle, .events = posix.POLL.IN, .revents = 0 },
            undefined, // composer
        };
        if (t.out.composer != null) try t.out.poll(&fds, poll_ms) else _ = try posix.poll(fds[0..1], poll_ms);
        if (fds[0].revents == 0) return true;
        var buf: [16 * 1024]u8 = undefined;
        const n = try posix.read(fds[0].fd, &buf);
        try t.link.line.appendSlice(t.gpa, buf[0..n]);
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
            // A second Ctrl-C exits cinnamon, and mustn't leave this behind.
            interrupt.killChildNext(t.link.child.?.id.?);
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
        // Nothing else was offered, so nothing else can be asked for.
        try t.send(try std.fmt.allocPrint(t.arena, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32601,\"message\":\"not supported\"}}}}\n", .{
            try std.json.Stringify.valueAlloc(t.arena, id, .{}),
        }));
    }

    /// Puts the next permission request to the user, and passes an answer
    /// back. Only a choice the user made ever allows anything.
    fn askNext(t: *Exchange) !void {
        while (t.requests.items.len > 0) {
            const r = t.requests.items[0];
            if (!t.asked) {
                const names = try t.arena.alloc([]const u8, r.options.len);
                for (names, r.options) |*name, o| name.* = try oneLine(t.arena, string(o, "name") orelse string(o, "optionId") orelse "?", 80);
                t.asked = names.len > 0 and try t.out.askUser(try t.question(r.call), names, denial(r.options) orelse 0);
            }
            const said = if (t.asked) t.out.questions.takeLocal() orelse return else .dismissed;
            const at: ?usize = switch (said) {
                .chosen => |i| i,
                .dismissed => denial(r.options),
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
            try t.out.emit(.{ .reasoning = string(member(u, "content") orelse return, "text") orelse return });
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
        const done = eql(status, "completed") or eql(status, "failed");
        const raw = string(u, "name") orelse string(u, "kind") orelse "tool";
        const name = antigravity.label(raw);
        const params = member(u, "rawInput");
        if (!(try t.active.getOrPut(t.arena, id)).found_existing) {
            t.result.tool_calls += 1;
            t.result.text.clearRetainingCapacity();
            try t.out.emit(.{ .tool_start = .{
                .id = id,
                .name = name,
                .arguments = if (params) |p| try std.json.Stringify.valueAlloc(t.arena, p, .{}) else "",
                .display = try antigravity.detail(t.arena, t.cwd, params) orelse string(u, "title") orelse name,
            } });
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
