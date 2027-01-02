//! Antigravity models, through the installed `agy` command. Google serves
//! the plan to its own client, so that client does the work, unmodified:
//! it holds the sign-in, runs its own tools under its own permission
//! settings and keeps its own conversation. sairen sends prompts and shows
//! what happens.
//!
//! Google's terms (https://antigravity.google/terms, read December 2026)
//! draw the line this has to stay behind. Allowed: the unmodified harness
//! through its supported interfaces, naming a third-party interface over
//! ACP, headless mode, and being another harness's subagent. Not allowed:
//! using agy's credentials outside it, modifying or bypassing it, serving
//! it as a raw model to an outside agent loop, or sharing an account. So
//! nothing here may read agy's sign-in, turn its tools off, answer its
//! tool calls from sairen's loop, or replace its prompt.
//!
//! What agy may do without asking is the user's `agy-approval` setting,
//! passed on through agy's own flag and modes. A session with a user in it
//! goes through `agy_acp.zig`, where agy can ask. Everything else runs
//! headless, here, where agy 1.6.7 runs ordinary commands whatever it's set to.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("platform");
const Output = @import("../ui/output.zig").Output;
const inbox = @import("../agent/inbox.zig");
const json = @import("../core/json.zig");
const mcp_serve = @import("../tools/mcp/serve.zig");
const script = @import("../tools/script.zig");
const acp_retry = @import("acp_retry.zig");
const muse = @import("muse.zig");
const Level = @import("thinking.zig").Level;
const encodeLevels = @import("thinking.zig").encode;
const member = muse.member;
const string = muse.string;
const Result = muse.Result;

pub const id = "antigravity";

/// What agy runs without asking: what its own settings allow, what its
/// reviewer finds safe, or everything, as sairen's own tools do.
pub const Approval = enum { ask, auto, full };

/// agy's own switch for `full`. It only works at launch.
pub const approve_all = "--dangerously-skip-permissions";

pub const not_installed = "the agy command isn't installed; get the Antigravity CLI from https://antigravity.google, then run cin login antigravity";

/// `agy` with its output captured, or null if it isn't installed.
fn capture(arena: Allocator, io: Io, args: []const []const u8) !?std.process.RunResult {
    return muse.captureCommand(arena, io, try std.mem.concat(arena, []const u8, &.{ &.{ "env", "agy" }, args }));
}

/// Null if `agy` isn't installed.
pub fn signedIn(arena: Allocator, io: Io) !?bool {
    const result = try capture(arena, io, &.{ "login", "--status" }) orelse return null;
    return result.term.success();
}

/// Runs Google's own sign-in on this terminal.
pub fn login(io: Io, manual: bool) !bool {
    const argv: []const []const u8 = &.{ "env", "agy", "login", "--no-browser" };
    var child = try std.process.spawn(io, .{ .argv = if (manual) argv else argv[0..3] });
    return (try child.wait(io)).success();
}

pub const Models = union(enum) { missing, failed: []const u8, listed: []const u8 };

/// One model a line, with its levels after a tab when asked for.
pub fn models(arena: Allocator, io: Io, levels: bool) !Models {
    const result = try capture(arena, io, &.{"models"}) orelse return .missing;
    if (!result.term.success()) return .{ .failed = std.mem.trim(u8, result.stderr, " \r\n") };
    return .{ .listed = try collapse(arena, result.stdout, levels) };
}

/// One of the plan's limits. Gemini models share a set and the others
/// share another, so one being spent says nothing about the other.
pub const Limit = struct {
    group: []const u8,
    name: []const u8,
    others: bool,
    /// Percent used, rounded up so a nearly spent limit doesn't look open.
    used: u8,
    /// "3 days, 2 hours", when agy says.
    refresh: []const u8 = "",
    /// ISO-8601 UTC reset timestamp from agy, when present.
    reset_time: []const u8 = "",
};

/// Whether a model spends the limits Gemini models don't.
pub fn spendsOthers(model: []const u8) bool {
    return !std.mem.startsWith(u8, model, "gemini");
}

/// What `agy usage` reports, or nothing when it can't in time.
pub fn limits(arena: Allocator, io: Io, seconds: i64) []const Limit {
    const result = muse.captureWithin(arena, io, &.{ "env", "agy", "usage", "--json" }, seconds) catch return &.{};
    return parseLimits(arena, (result orelse return &.{}).stdout) catch &.{};
}

fn parseLimits(arena: Allocator, text: []const u8) ![]const Limit {
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    const command = member(root, "command") orelse return &.{};
    const groups = member(member(command, "data") orelse return &.{}, "groups") orelse return &.{};
    if (groups != .array) return &.{};
    var out: std.ArrayList(Limit) = .empty;
    for (groups.array.items) |group| {
        const buckets = member(group, "buckets") orelse continue;
        if (buckets != .array) continue;
        for (buckets.array.items) |bucket| {
            const left: f64 = switch (member(bucket, "remaining_fraction") orelse continue) {
                .float => |n| n,
                .integer => |n| @floatFromInt(n),
                else => continue,
            };
            const about = string(bucket, "description") orelse "";
            const mark = "refresh in ";
            try out.append(arena, .{
                .group = string(group, "name") orelse "Models",
                .name = std.mem.cutSuffix(u8, string(bucket, "name") orelse "Limit", " Remaining") orelse string(bucket, "name") orelse "Limit",
                .others = !std.mem.startsWith(u8, string(bucket, "id") orelse "", "gemini"),
                .used = @intFromFloat(@ceil(std.math.clamp(1 - left, 0, 1) * 100)),
                .refresh = if (std.mem.find(u8, about, mark)) |at| std.mem.trimEnd(u8, about[at + mark.len ..], ". ") else "",
                .reset_time = string(bucket, "reset_time") orelse "",
            });
        }
    }
    return out.items;
}

const depths = [_]Level{ .low, .medium, .high, .xhigh, .max };

/// agy lists a model once per level, as `gemini-4-carbon-low`, and takes
/// the level as `--effort` too. sairen already has a control for that.
pub fn splitLevel(model: []const u8) struct { []const u8, ?Level } {
    const dash = std.mem.findScalarLast(u8, model, '-') orelse return .{ model, null };
    for (depths) |level| if (std.mem.eql(u8, model[dash + 1 ..], @tagName(level))) return .{ model[0..dash], level };
    return .{ model, null };
}

fn collapse(arena: Allocator, listing: []const u8, levels: bool) error{OutOfMemory}![]const u8 {
    var found: std.StringArrayHashMapUnmanaged(std.EnumSet(Level)) = .empty;
    var lines = std.mem.tokenizeAny(u8, listing, "\r\n");
    while (lines.next()) |line| {
        // Anything without a name column is progress text.
        const tab = std.mem.findScalar(u8, line, '\t') orelse continue;
        const base, const level = splitLevel(line[0..tab]);
        const entry = try found.getOrPut(arena, base);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        if (level) |l| entry.value_ptr.insert(l);
    }
    var out: std.ArrayList(u8) = .empty;
    for (found.keys(), found.values()) |model, set| {
        try out.appendSlice(arena, model);
        if (levels) {
            var offered: std.ArrayList(Level) = .empty;
            for (depths) |level| if (set.contains(level)) try offered.append(arena, level);
            try out.print(arena, "\t{s}", .{try encodeLevels(arena, offered.items)});
        }
        try out.append(arena, '\n');
    }
    return out.items;
}

pub const Turn = struct {
    /// Null starts a conversation; agy names it in its first event.
    conversation: ?[]const u8,
    model: []const u8,
    prompt: []const u8,
    images: []const []const u8 = &.{},
    /// A subagent stays in its parent's group, which is how it's stopped.
    own_group: bool,
    /// Who this agent is to the inbox; empty without one.
    agent_id: []const u8 = "",
    level: Level = .auto,
    approval: Approval = .full,
    /// Idle silence watchdog in ms; 0 disables.
    stall_ms: u32 = acp_retry.default_stall_ms,

    /// sairen's own binary and this agent's name, for agy's shell to reach
    /// the inbox with, then `agy` itself.
    pub fn command(turn: Turn, arena: Allocator, args: []const []const u8) error{OutOfMemory}![]const []const u8 {
        return std.mem.concat(arena, []const u8, &.{ &.{
            "env",
            try std.fmt.allocPrint(arena, inbox.id_variable ++ "={s}", .{turn.agent_id}),
            try std.fmt.allocPrint(arena, inbox.exe_variable ++ "={s}", .{try platform.exePath(arena)}),
            "agy",
        }, args });
    }
};

pub fn run(arena: Allocator, io: Io, turn: Turn, out: *Output, result: *Result) !void {
    // A prompt can be larger than argv allows, and a file can't fill up
    // the way a pipe can while agy is still starting.
    const prompt: platform.Handoff = try .init(arena, io, "sairen-agy", try message(arena, turn));
    defer prompt.deinit(io);

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, try turn.command(arena, &.{ "--input-format=stream-json", "--output-format=stream-json", "--disable-slash-commands" }));
    switch (turn.approval) {
        .ask => {},
        .auto => try argv.append(arena, "--mode=auto"),
        .full => try argv.append(arena, approve_all),
    }
    // A model that names its level refuses a different `--effort`.
    const model = if (turn.level == .auto) turn.model else splitLevel(turn.model)[0];
    try argv.append(arena, try std.fmt.allocPrint(arena, "--model={s}", .{model}));
    if (turn.level != .auto) try argv.append(arena, try std.fmt.allocPrint(arena, "--effort={t}", .{turn.level}));
    if (turn.conversation) |name| try argv.append(arena, try std.fmt.allocPrint(arena, "--conversation={s}", .{name}));

    var stream: Stream = .{ .arena = arena, .out = out, .result = result };
    const stdin: Io.File = .{ .handle = platform.fileHandle(prompt.fd), .flags = .{ .nonblocking = false } };
    const ended = try muse.drive(arena, io, argv.items, stdin, turn.own_group, out, &stream, turn.stall_ms);
    if (result.completed) return;
    if (ended.stalled) {
        const secs = @max(@as(u32, 1), (turn.stall_ms + 999) / 1000);
        result.failure = try std.fmt.allocPrint(arena, "agy stopped responding: no activity for {d}s", .{secs});
        if (result.tool_calls == 0 and result.text.items.len == 0) {
            result.retryable = true;
            result.retry_reason = "Client stalled";
        }
    } else if (ended.missing()) {
        result.failure = not_installed;
    } else if (result.failure == null) {
        result.failure = ended.reason() orelse "agy stopped before the turn was complete";
    } else if (turn.conversation != null) {
        const why = result.failure.?;
        result.lost = std.mem.startsWith(u8, why, "conversation ") and std.mem.endsWith(u8, why, " not found");
    }
}

/// The one line of input. Images go by path, since agy's own file tool
/// can look at them and its input format documents only text.
fn message(arena: Allocator, turn: Turn) error{OutOfMemory}![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, turn.prompt);
    if (turn.images.len > 0) try text.appendSlice(arena, "\n\nThe attached images, in order; look at them with your file tool:");
    for (turn.images) |file| try text.print(arena, "\n{s}", .{file});
    var line: Io.Writer.Allocating = .init(arena);
    const w = &line.writer;
    w.writeAll("{\"event\":\"user\",\"message\":{\"role\":\"user\",\"content\":") catch return error.OutOfMemory;
    json.string(w, text.items) catch return error.OutOfMemory;
    w.writeAll("}}\n") catch return error.OutOfMemory;
    return line.written();
}

/// Reads `--output-format=stream-json`: one event per line.
const Stream = struct {
    arena: Allocator,
    out: *Output,
    result: *Result,
    line: std.ArrayList(u8) = .empty,
    cwd: []const u8 = "",
    /// Running tools, by step.
    active: std.AutoHashMapUnmanaged(i64, void) = .empty,

    pub fn isBusy(s: *const Stream) bool {
        return s.active.count() > 0;
    }

    pub fn feed(s: *Stream, bytes: []const u8) !void {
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
        // Kept for the turn: the conversation and failures point into it.
        const root = std.json.parseFromSliceLeaky(std.json.Value, s.arena, text, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return, // Not an event.
        };
        const kind = string(root, "event") orelse return;
        const body = member(root, kind) orelse return;
        const r = s.result;
        if (eql(kind, "init")) {
            r.session = string(root, "conversation_id") orelse r.session;
            s.cwd = string(body, "cwd") orelse "";
        } else if (eql(kind, "step_update")) {
            // A subagent's steps are numbered on their own, and its text
            // isn't the answer. Its usage still belongs on the bill, but
            // not in the main model's reasoning count.
            const mine = if (r.session) |session| if (string(body, "conversation_id")) |theirs| eql(session, theirs) else true else true;
            if (member(body, "usage")) |u| s.usage(u, mine);
            if (!mine) return;
            const step = string(body, "step_type") orelse return;
            if (eql(step, "tool") or eql(step, "subagent")) return s.tool(body);
            if (!eql(step, "agent_response")) return;
            const delta = string(body, "text_delta") orelse return;
            // Every reply ends in a newline of its own.
            if (std.mem.trim(u8, delta, "\r\n").len == 0 and eql(string(body, "state") orelse "", "DONE")) return;
            try s.say(delta);
        } else if (eql(kind, "result")) {
            r.completed = eql(string(body, "status") orelse "", "SUCCESS");
            if (r.completed) {
                // Not every reply is streamed.
                const reply = std.mem.trimEnd(u8, string(body, "response") orelse "", "\r\n");
                if (r.text.items.len == 0 and reply.len > 0) try s.say(reply);
                return;
            }
            const why = std.mem.trim(u8, string(body, "error") orelse "", " \r\n");
            // An unknown model's error goes on to list every known one.
            if (why.len > 0) r.failure = why[0 .. std.mem.findAny(u8, why, "\r\n") orelse why.len];
        }
    }

    fn say(s: *Stream, text: []const u8) !void {
        try s.result.text.appendSlice(s.arena, text);
        try s.out.emit(.{ .text = text });
    }

    fn tool(s: *Stream, body: std.json.Value) !void {
        const index = member(body, "step_index") orelse return;
        if (index != .integer) return;
        const info = member(body, "tool_info") orelse body;
        const raw = string(body, "tool_name") orelse string(info, "name") orelse "tool";
        const name = label(raw);
        const call = try std.fmt.allocPrint(s.arena, "step-{d}", .{index.integer});
        const params = member(info, "parameters") orelse firstSubagent(body);
        if (!(try s.active.getOrPut(s.arena, index.integer)).found_existing) {
            s.result.tool_calls += 1;
            s.result.text.clearRetainingCapacity();
            try s.out.emit(.{ .tool_start = .{
                .id = call,
                .name = name,
                .arguments = if (params) |p| try std.json.Stringify.valueAlloc(s.arena, p, .{}) else "",
                .display = try detail(s.arena, s.cwd, params) orelse name,
            } });
        }
        const state = string(body, "state") orelse "";
        const is_subagent = eql(string(body, "step_type") orelse "", "subagent") or eql(raw, "invoke_subagent");
        if (is_subagent and (eql(state, "ACTIVE") or eql(state, "DONE") or state.len == 0)) try s.pinSubagents(call, body, params);
        if (eql(state, "ACTIVE")) return;
        _ = s.active.remove(index.integer);
        var ok = eql(state, "DONE");
        var output = string(info, "output") orelse "";
        if (member(info, "error")) |e| output = string(e, "message") orelse output;
        if (eql(raw, "run_command")) output = try shellOutput(s.arena, output, null, &ok);
        if (!ok) s.out.unpinAgent(call);
        try s.out.emit(.{ .tool_end = .{ .id = call, .name = name, .ok = ok, .output = output } });
        if (s.active.count() == 0 and s.out.composer != null) try s.out.beginRequest();
    }

    fn pinSubagents(s: *Stream, call: []const u8, body: std.json.Value, params: ?std.json.Value) !void {
        if (member(body, "subagent_info")) |sub_info| if (member(sub_info, "subagents")) |all| {
            if (all == .array and all.array.items.len > 0) {
                for (all.array.items, 0..) |sub, i| {
                    const agent_id = try std.fmt.allocPrint(s.arena, "{s}:{d}", .{ call, i });
                    const role = string(sub, "role") orelse string(sub, "Role") orelse "";
                    const task = string(sub, "initial_prompt") orelse string(sub, "prompt") orelse string(sub, "Prompt") orelse "";
                    try s.out.pinAgent(agent_id, role, task);
                }
                return;
            }
        };
        const p = params orelse return;
        const role = string(p, "Role") orelse string(p, "role") orelse "";
        const task = string(p, "Prompt") orelse string(p, "prompt") orelse string(p, "initial_prompt") orelse "";
        try s.out.pinAgent(call, role, task);
    }

    /// Per request; the closing total covers the whole conversation once
    /// it's resumed. agy counts cached input apart from the rest.
    fn usage(s: *Stream, u: std.json.Value, mine: bool) void {
        const t = &s.result.tokens;
        const cached = count(u, "cache_read_tokens");
        const input = count(u, "input_tokens") +| cached;
        t.input = (t.input orelse 0) +| input;
        t.cache_read = (t.cache_read orelse 0) +| cached;
        t.output = (t.output orelse 0) +| count(u, "output_tokens");
        t.reasoning = (t.reasoning orelse 0) +| count(u, "thinking_tokens");
        if (mine and member(u, "thinking_tokens") != null)
            s.result.reasoning_tokens = (s.result.reasoning_tokens orelse 0) +| count(u, "thinking_tokens");
        t.total = t.input.? +| t.output.?;
        s.result.context = input;
    }
};

/// What a row says beside the tool's name: the command, or the first
/// thing it was pointed at, relative to the project when inside it.
pub fn detail(arena: Allocator, cwd: []const u8, params: ?std.json.Value) !?[]const u8 {
    const p = params orelse return null;
    if (string(p, "CommandLine")) |command| return try script.summarizeShell(arena, command);
    if (string(p, "script")) |body| return try script.summarizeShell(arena, body);
    for ([_][]const u8{ "Query", "query", "Path", "AbsolutePath", "TargetFile", "DirectoryPath", "SearchPath", "Url", "url", "objective", "action", "Description", "description", "Prompt", "prompt", "initial_prompt" }) |field| {
        const value = string(p, field) orelse continue;
        const text = try muse.cleanLabel(arena, within(cwd, value)) orelse continue;
        const first = count(p, "StartLine");
        if (first == 0) return text;
        const last = count(p, "EndLine");
        return if (last > first) try std.fmt.allocPrint(arena, "{s}:{d}-{d}", .{ text, first, last }) else try std.fmt.allocPrint(arena, "{s}:{d}", .{ text, first });
    }
    // `kill` and "<conversation>/task-8", where only the end is telling.
    if (string(p, "Action")) |action| if (string(p, "TaskId")) |task|
        return muse.cleanLabel(arena, try std.fmt.allocPrint(arena, "{s} {s}", .{ action, std.fs.path.basename(task) }));
    if (member(p, "questions")) |asked| if (asked == .array and asked.array.items.len > 0)
        if (string(asked.array.items[0], "question")) |text| return muse.cleanLabel(arena, text);
    if (string(p, "toolSummary")) |summary| if (try muse.cleanLabel(arena, summary)) |text| return text;
    // A tool this doesn't know says more with an argument than without.
    if (p == .object) for (p.object.values()) |value| {
        if (value == .string) if (try muse.cleanLabel(arena, within(cwd, value.string))) |text| return text;
    };
    return null;
}

/// Headless agy reports a subagent as a step of its own kind, with what it
/// was asked in place of parameters.
fn firstSubagent(body: std.json.Value) ?std.json.Value {
    const all = member(member(body, "subagent_info") orelse return null, "subagents") orelse return null;
    return if (all == .array and all.array.items.len > 0) all.array.items[0] else null;
}

pub fn within(cwd: []const u8, path: []const u8) []const u8 {
    if (cwd.len == 0) return path;
    const rest = std.mem.cutPrefix(u8, path, cwd) orelse return path;
    if (rest.len == 0) return ".";
    return std.mem.cutPrefix(u8, rest, "/") orelse path;
}

pub fn count(v: std.json.Value, name: []const u8) u64 {
    const found = member(v, name) orelse return 0;
    return if (found == .integer and found.integer >= 0) @intCast(found.integer) else 0;
}

/// The names sairen's rows already know; the rest read well as they are.
pub fn label(tool: []const u8) []const u8 {
    if (mcp_serve.normalizeToolName(tool)) |canonical| return canonical;
    const names = [_][2][]const u8{
        .{ "run_command", "bash" },
        .{ "multi_replace_file_content", "edit_file" },
        .{ "search_web", "web_search" },
    };
    for (names) |pair| if (eql(tool, pair[0])) return pair[1];
    return tool;
}

/// A command's step is done even when the command failed, and only the
/// text says so: "Command exited with code 3.\n\nCommand output:\nhi\r\n".
/// A slow command puts its duration ahead of that, and a long one a notice
/// about the file with all of its output. `exit` is the code when agy also
/// gives it as a number, for wording this doesn't know.
pub fn shellOutput(arena: Allocator, text: []const u8, exit: ?i64, ok: *bool) error{OutOfMemory}![]const u8 {
    var rest = text;
    var full: ?[]const u8 = null;
    if (std.mem.startsWith(u8, rest, "The tool's output was truncated")) {
        const mark = "output truncated:\n";
        if (std.mem.find(u8, rest, mark)) |at| {
            const notice = rest[0..at];
            const scheme = "file://";
            if (std.mem.find(u8, notice, scheme)) |from| {
                const path = notice[from + scheme.len ..];
                full = std.mem.trimEnd(u8, path[0 .. std.mem.findAny(u8, path, " \r\n") orelse path.len], ".");
            }
            rest = rest[at + mark.len ..];
        }
    }
    if (std.mem.startsWith(u8, rest, "Duration: ")) if (std.mem.findScalar(u8, rest, '\n')) |end| {
        rest = rest[end + 1 ..];
    };
    var code = exit;
    var known = true;
    if (std.mem.cutPrefix(u8, rest, "Command exited with code ")) |after| {
        const dot = std.mem.findScalar(u8, after, '.') orelse after.len;
        code = std.fmt.parseInt(i64, after[0..dot], 10) catch code;
    } else if (std.mem.startsWith(u8, rest, "Command was terminated")) {
        code = -1;
    } else known = false;

    const mark = "Command output:\n";
    const body = if (!known) text else if (std.mem.find(u8, rest, mark)) |at| rest[at + mark.len ..] else "";
    var out: std.ArrayList(u8) = .empty;
    for (body) |c| if (c != '\r') try out.append(arena, c);
    const failed = if (code) |c| c != 0 else false;
    if (failed) ok.* = false;
    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n' and (failed or known and full != null)) try out.append(arena, '\n');
    if (known) if (full) |path| try out.print(arena, "[full output in {s}]{s}", .{ path, if (failed) "\n" else "" });
    if (failed) if (code.? < 0) try out.appendSlice(arena, "[stopped]") else try out.print(arena, "[exited with code {d}]", .{code.?});
    return out.items;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "agy's model list becomes one row per model" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const listing = "Fetching available models...\ngemini-4-neon-high\tGemini Neon (High)\ngemini-4-neon-low\tGemini Neon (Low)\n" ++
        "gemini-pro-orchestrator\tOrchestrator\ngemini-4-neon-xhigh\tGemini Neon (XHigh)\n";
    try testing.expectEqualStrings("gemini-4-neon\ngemini-pro-orchestrator\n", try collapse(arena_state.allocator(), listing, false));
    try testing.expectEqualStrings("gemini-4-neon\tlow,high,xhigh\ngemini-pro-orchestrator\t-\n", try collapse(arena_state.allocator(), listing, true));
}

test "agy's plan limits keep Gemini and the rest apart" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // As `agy usage --json` wrote it, shortened.
    const all = try parseLimits(arena,
        \\{"command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[
        \\{"id":"gemini-weekly","name":"Weekly Limit Remaining","description":"You have used some of your weekly limit, it will fully refresh in 3 days, 2 hours.","remaining_fraction":0.9885,"reset_time":"2027-01-03T01:03:29Z"},
        \\{"id":"gemini-5h","name":"Five Hour Limit Remaining","remaining_fraction":1}]},
        \\{"name":"Claude and GPT models","buckets":[{"id":"3p-weekly","name":"Weekly Limit Remaining","remaining_fraction":0.05}]}]}}}
    );
    try testing.expectEqual(3, all.len);
    try testing.expectEqualStrings("Weekly Limit", all[0].name);
    try testing.expectEqualStrings("3 days, 2 hours", all[0].refresh);
    try testing.expectEqualStrings("2027-01-03T01:03:29Z", all[0].reset_time);
    try testing.expect(!all[0].others and all[all.len - 1].others);
    try testing.expectEqual(95, all[all.len - 1].used);
    try testing.expect(spendsOthers("claude-opus-5-5") and !spendsOthers("gemini-4-carbon"));
}

test "an agy turn becomes rows, an answer and usage" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var written: Io.Writer.Allocating = .init(arena);
    var out: Output = .{ .mode = .json, .out = &written.writer, .err = &written.writer, .allocator = arena };
    var result: Result = .{};
    var stream: Stream = .{ .arena = arena, .out = &out, .result = &result };
    // As agy 1.6.6 wrote them, shortened, and split mid-line on the way in.
    const events =
        \\{"event":"init","conversation_id":"c-1","init":{"model":"m","cwd":"/work"}}
        \\{"event":"step_update","step_update":{"conversation_id":"c-1","step_index":1,"state":"DONE","step_type":"agent_response","text_delta":"Looking.","usage":{"input_tokens":100,"output_tokens":7,"thinking_tokens":5,"cache_read_tokens":0,"total_tokens":107}}}
        \\{"event":"step_update","step_update":{"conversation_id":"c-1","step_index":2,"state":"ACTIVE","step_type":"tool","tool_name":"read_file","tool_info":{"name":"read_file","parameters":{"Path":"/work/src/a.txt"}}}}
        \\{"event":"step_update","step_update":{"conversation_id":"c-1","step_index":2,"state":"ERROR","step_type":"tool","tool_name":"read_file","tool_info":{"name":"read_file","parameters":{"Path":"/work/src/a.txt"},"error":{"type":"TOOL_ERROR","message":"file does not exist"}}}}
        \\{"event":"step_update","step_update":{"conversation_id":"c-1","step_index":3,"state":"ACTIVE","step_type":"tool","tool_name":"run_command","tool_info":{"name":"run_command","parameters":{"CommandLine":"echo hi; exit 3"}}}}
        \\{"event":"step_update","step_update":{"conversation_id":"c-1","step_index":3,"state":"DONE","step_type":"tool","tool_name":"run_command","tool_info":{"name":"run_command","parameters":{"CommandLine":"echo hi; exit 3"},"output":"Command exited with code 3.\n\nCommand output:\nhi\r\n"}}}
        \\{"event":"step_update","step_update":{"conversation_id":"c-2","step_index":2,"state":"DONE","step_type":"agent_response","text_delta":"a subagent talking","usage":{"input_tokens":0,"output_tokens":0,"thinking_tokens":7,"cache_read_tokens":0}}}
        \\{"event":"step_update","step_update":{"conversation_id":"c-1","step_index":4,"state":"ACTIVE","step_type":"agent_response","text_delta":"All done"}}
        \\{"event":"step_update","step_update":{"conversation_id":"c-1","step_index":4,"state":"DONE","step_type":"agent_response","text_delta":"\n","usage":{"input_tokens":20,"output_tokens":3,"thinking_tokens":0,"cache_read_tokens":90,"total_tokens":23}}}
        \\{"event":"result","result":{"conversation_id":"c-1","status":"SUCCESS","response":"All done\n","num_turns":1}}
        \\
    ;
    try stream.feed(events[0..150]);
    try stream.feed(events[150..]);
    try testing.expect(result.completed);
    try testing.expectEqualStrings("c-1", result.session.?);
    try testing.expectEqualStrings("All done", result.text.items);
    try testing.expectEqual(2, result.tool_calls);
    try testing.expectEqual(210, result.tokens.input.?);
    try testing.expectEqual(90, result.tokens.cache_read.?);
    try testing.expectEqual(10, result.tokens.output.?);
    // The subagent's thinking is on the bill, not in the main count.
    try testing.expectEqual(12, result.tokens.reasoning.?);
    try testing.expectEqual(5, result.reasoning_tokens.?);
    try testing.expectEqual(110, result.context.?);
    const shown = written.written();
    for ([_][]const u8{ "\"display\":\"src/a.txt\"", "file does not exist", "\"name\":\"bash\"", "hi\\n[exited with code 3]" }) |wanted|
        try testing.expect(std.mem.find(u8, shown, wanted) != null);
    try testing.expect(std.mem.find(u8, shown, "subagent talking") == null);
    try testing.expect(std.mem.find(u8, shown, "\"ok\":true") == null);
}

test "a failed agy command shows as failed, however agy words it" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const notice = "The tool's output was truncated due to being too long. You can find the full output in a file at file:///h/steps/6/output.txt.\n\nHere is a preview with the middle of the output truncated:\n";
    // As agy 1.6.7 wrote them, shortened.
    const cases = [_]struct { []const u8, ?i64, bool, []const u8 }{
        .{ "Command exited with code 0.\n\nCommand output:\na\r\nb\r\n", 0, true, "a\nb\n" },
        .{ "Command exited with code 0.\n\nNo output from the command.", null, true, "" },
        .{ "Command exited with code 137.\n\nNo output from the command.", null, false, "[exited with code 137]" },
        .{ "Duration: 3s\nCommand exited with code 0.\n\nCommand output:\ndone\r\n", null, true, "done\n" },
        .{ "Duration: 1m3s\nCommand exited with code 2.\n\nCommand output:\nno\r\n", null, false, "no\n[exited with code 2]" },
        .{ notice ++ "Command exited with code 1.\n\nCommand output:\n1\r\n<truncated 7 of 9 bytes from the middle of the output>\n9", null, false, "1\n<truncated 7 of 9 bytes from the middle of the output>\n9\n[full output in /h/steps/6/output.txt]\n[exited with code 1]" },
        .{ notice ++ "Command exited with code 0.\n\nCommand output:\n1\r\n", null, true, "1\n[full output in /h/steps/6/output.txt]" },
        .{ "Command was terminated by signal or canceled.\n\nNo output from the command.", null, false, "[stopped]" },
        // Wording from some later agy keeps its text, and the number decides.
        .{ "Finished: 4", 4, false, "Finished: 4\n[exited with code 4]" },
        .{ "Finished", null, true, "Finished" },
        // What a command prints can't pass for agy's own words.
        .{ "Command exited with code 0.\n\nCommand output:\nCommand exited with code 9.\n", null, true, "Command exited with code 9.\n" },
    };
    for (cases) |case| {
        var ok = true;
        try testing.expectEqualStrings(case[3], try shellOutput(arena, case[0], case[1], &ok));
        try testing.expectEqual(case[2], ok);
    }
}

test "every agy tool says what it was pointed at" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "{\"Path\":\"/w/a.txt\"}", "a.txt" },
        .{ "{\"EndLine\":3,\"Path\":\"/w/a.txt\",\"StartLine\":2}", "a.txt:2-3" },
        .{ "{\"Action\":\"kill\",\"TaskId\":\"8e7d-c6/task-8\"}", "kill task-8" },
        .{ "{\"Action\":\"list\"}", "list" },
        .{ "{\"Role\":\"Reader\",\"Prompt\":\"Read it\"}", "Read it" },
        .{ "{\"N\":1,\"Selector\":\"#go\",\"toolSummary\":\"Press Go\"}", "Press Go" },
        .{ "{\"N\":1,\"Selector\":\"#go\"}", "#go" },
        .{ "{\"questions\":[{\"question\":\"Which color?\"}]}", "Which color?" },
        .{ "{\"script\":\"echo hi\"}", "echo hi" },
    }) |case| try testing.expectEqualStrings(case[1], (try detail(arena, "/w", try std.json.parseFromSliceLeaky(std.json.Value, arena, case[0], .{}))).?);
    try testing.expectEqualStrings("execute", label("mcp__sairen__execute"));
    try testing.expectEqualStrings("execute", label("sairen_execute"));
    try testing.expectEqualStrings("goal", label("mcp__sairen__goal"));
    try testing.expect(try detail(arena, "/w", try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"N\":1}", .{})) == null);

    var written: Io.Writer.Allocating = .init(arena);
    var out: Output = .{ .mode = .json, .out = &written.writer, .err = &written.writer, .allocator = arena };
    var result: Result = .{};
    var stream: Stream = .{ .arena = arena, .out = &out, .result = &result };
    for ([_][]const u8{ "ACTIVE", "DONE" }) |state| try stream.feed(try std.fmt.allocPrint(arena,
        \\{{"event":"step_update","step_update":{{"step_index":19,"state":"{s}","step_type":"subagent","tool_name":"invoke_subagent","subagent_info":{{"subagents":[{{"role":"Code Reader","initial_prompt":"Read a.py"}}]}}}}}}
        \\
    , .{state}));
    try testing.expectEqual(1, result.tool_calls);
    try testing.expect(std.mem.find(u8, written.written(), "\"display\":\"Read a.py\"") != null);
}

test "an agy failure keeps its first line, and a prompt survives quoting" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var written: Io.Writer.Allocating = .init(arena);
    var out: Output = .{ .mode = .json, .out = &written.writer, .err = &written.writer, .allocator = arena };
    var result: Result = .{};
    var stream: Stream = .{ .arena = arena, .out = &out, .result = &result };
    try stream.feed("{\"event\":\"result\",\"result\":{\"status\":\"ERROR\",\"error\":\"model nope is not recognized\\nAvailable models:\\n  Gemini\"}}\n");
    try testing.expect(!result.completed);
    try testing.expectEqualStrings("model nope is not recognized", result.failure.?);
    const line = try message(arena, .{ .conversation = null, .model = "m", .prompt = "say \"hi\"\nnow", .images = &.{"/tmp/a.png"}, .own_group = true });
    try testing.expectEqual(1, std.mem.countScalar(u8, line, '\n'));
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{});
    const content = string(member(root, "message").?, "content").?;
    try testing.expect(std.mem.startsWith(u8, content, "say \"hi\"\nnow\n\n") and std.mem.endsWith(u8, content, "\n/tmp/a.png"));
}
