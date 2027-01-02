//! `cin acp`: an agent another program drives over the Agent Client
//! Protocol, such as Paseo or Zed. JSON-RPC, one message per line, on stdin
//! and stdout. One process holds one conversation at a time.
//!
//! sairen is single-threaded and a turn blocks, so a forked child reads
//! stdin. It signals a cancel before passing the line on: by the time the
//! line is read here the signal has landed, so a cancel can neither be lost
//! nor hit a later turn.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = Io.Writer;
const Value = std.json.Value;

const platform = @import("platform");
const linux = platform.linux;
const posix = platform.posix;
const tui = @import("tui");

const config_file = @import("../config/config.zig");
const plugins = @import("../config/plugins.zig");
const Job = @import("../config/settings_job.zig").Job;
const interrupt = @import("../core/interrupt.zig");
const json = @import("../core/json.zig");
const Trace = @import("../core/trace.zig");
const usage_mod = @import("../core/usage.zig");
const auth = @import("../provider/auth.zig");
const modes = @import("../provider/modes.zig");
const plans = @import("../provider/plans.zig");
const thinking = @import("../provider/thinking.zig");
const change = @import("../tools/change.zig");
const sandbox = @import("../tools/sandbox.zig");
const tools = @import("../tools/tools.zig");
const ask = @import("../ui/ask.zig");
const image = @import("../ui/image.zig");
const interactive = @import("../ui/interactive.zig");
const model_name = @import("../ui/model_name.zig");
const output = @import("../ui/output.zig");
const reload = @import("../ui/reload.zig");
const sessions = @import("../ui/sessions.zig");
const undo = @import("../ui/undo.zig");
const Agent = @import("agent.zig").Agent;
const compaction = @import("compact.zig");
const goal_mod = @import("goal.zig");
const orientation = @import("orientation.zig");

const max_line = 64 * 1024 * 1024;
const catalog_fresh_ms = 10 * std.time.ms_per_min;
const catalog_wait_ms = 12_000;
const catalog_poll_ms = 10;
const max_catalog_bytes = 4 * 1024 * 1024;

const code = struct {
    const parse = -32700;
    const method = -32601;
    const params = -32602;
    const internal = -32603;
    const missing = -32002;
};

// -- Reading stdin ------------------------------------------------------------

fn canceled(_: posix.SIG) callconv(.c) void {
    interrupt.cancel();
}

/// Forks the reader and returns where its lines arrive. Has to run before
/// anything else is started, and leaves /dev/null as stdin for the tools.
pub fn startReader() !Io.File {
    if (comptime platform.is_windows) {
        // Forks a reader and hands back one end of a pipe: Windows has neither.
        return error.OperationNotSupported;
    } else {
    const act: posix.Sigaction = .{ .handler = .{ .handler = canceled }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.USR1, &act, null);
    var fds: [2]i32 = undefined;
    if (posix.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;
    const parent = linux.getpid();
    const rc = linux.fork();
    if (posix.errno(rc) != .SUCCESS) return error.ForkFailed;
    if (rc == 0) {
        _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(posix.SIG.KILL), 0, 0, 0);
        _ = linux.close(fds[0]);
        if (linux.getppid() == parent) forward(parent, fds[1]) catch {};
        // The client is gone or the line was unusable: end the turn, and
        // the closed pipe then ends the server.
        if (linux.getppid() == parent) _ = linux.kill(parent, .USR1);
        linux.exit_group(0);
    }
    _ = linux.close(fds[1]);
    const none = linux.open("/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (posix.errno(none) == .SUCCESS) {
        _ = linux.dup2(@intCast(none), 0);
        _ = linux.close(@intCast(none));
    }
    return .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    }
}

fn forward(parent: i32, to: i32) !void {
    const gpa = std.heap.page_allocator;
    var line: std.ArrayList(u8) = .empty;
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = try posix.read(0, &buf);
        if (n == 0) return;
        var rest: []const u8 = buf[0..n];
        while (std.mem.findScalar(u8, rest, '\n')) |at| {
            try line.appendSlice(gpa, rest[0 .. at + 1]);
            rest = rest[at + 1 ..];
            if (stops(line.items)) _ = linux.kill(parent, .USR1);
            // The agent is busy running the script that asked.
            if (answers(line.items)) {
                line.clearRetainingCapacity();
                continue;
            }
            try writeAll(to, line.items);
            line.clearRetainingCapacity();
        }
        if (line.items.len + rest.len > max_line) return error.LineTooLong;
        try line.appendSlice(gpa, rest);
    }
}

fn writeAll(fd: i32, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len > 0) {
        const rc = linux.write(fd, rest.ptr, rest.len);
        switch (posix.errno(rc)) {
            .SUCCESS => rest = rest[rc..],
            .INTR => {},
            else => return error.WriteFailed,
        }
    }
}

/// Whether a message ends the running turn. These are always short.
fn stops(line: []const u8) bool {
    if (line.len > 4096) return false;
    var buf: [16 * 1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buf);
    const head = std.json.parseFromSliceLeaky(struct { method: []const u8 = "" }, fixed.allocator(), line, .{ .ignore_unknown_fields = true }) catch return false;
    return isStop(head.method);
}

const ask_dir = "/tmp/sairen-ask-";

/// The answer to a question goes straight to the script waiting for it.
/// The request's id names the script's reply path, so nothing is kept here.
fn answers(line: []const u8) bool {
    if (line.len > 8192) return false;
    var buf: [32 * 1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buf);
    const Reply = struct {
        id: Value = .null,
        method: ?[]const u8 = null,
        result: ?struct { outcome: ?struct { optionId: ?[]const u8 = null } = null } = null,
    };
    const got = std.json.parseFromSliceLeaky(Reply, fixed.allocator(), line, .{ .ignore_unknown_fields = true }) catch return false;
    if (got.method != null or got.id != .string) return false;
    var path_buf: [80]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, ask_dir ++ "{s}/answer", .{std.mem.cutPrefix(u8, got.id.string, "ask-") orelse return false}) catch return false;
    if (!ask.replyPathOk(path)) return false;
    var reply_buf: [512]u8 = undefined;
    const chosen = if (got.result) |r| if (r.outcome) |o| o.optionId else null else null;
    const text = std.mem.cutPrefix(u8, chosen orelse "", "choose:") orelse "";
    const usable = text.len > 0 and std.mem.findAny(u8, text, "\r\n") == null;
    ask.sendReply(path, if (usable) std.fmt.bufPrint(&reply_buf, "ok\t{s}\n", .{text}) catch "cancel\n" else "cancel\n");
    return true;
}

fn isStop(method: []const u8) bool {
    return eql(method, "session/cancel") or eql(method, "session/close");
}

// -- The server ---------------------------------------------------------------

const max_cards = 100;
const max_steps = 4096;

/// A subagent a running script started, shown as its own row.
const Child = struct {
    pid: u32,
    number: usize,
    about: []const u8 = "",
    steps: std.ArrayList(u8) = .empty,
};

const Model = struct { provider: []const u8, name: []const u8, levels: ?[]const thinking.Level };

pub const Server = struct {
    gpa: Allocator,
    /// Lives as long as the process: provider configs borrow from it.
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    /// Why the sandbox couldn't move to a session's directory.
    refused: []const u8 = "",
    auth: *auth.Auth,
    agent: *Agent,
    w: *Writer,
    version: []const u8,
    store: sessions.Store,
    /// What this process was launched on, custom endpoint included.
    launch: auth.Auth.Choice,
    launch_id: []const u8,
    /// Keeps tool ids apart from those of an earlier process.
    run_id: [4]u8 = undefined,
    turn: usize = 0,
    /// Rows a script added itself: file changes and subagents.
    rows: usize = 0,
    cards: usize = 0,
    children: std.ArrayList(Child) = .empty,
    children_arena: std.heap.ArenaAllocator,
    goal: goal_mod.Goal,
    /// What `/undo` and `/diff` know; one per session, for its directory.
    history: ?undo.History = null,
    in: ?*Io.Reader = null,
    confirms: usize = 0,
    /// A cancel was read while waiting for an answer.
    stop_read: bool = false,
    /// Where the script waiting for an answer listens.
    asked: [80]u8 = undefined,
    asked_len: usize = 0,
    models: []const Model = &.{},
    catalog: ?Job = null,
    window: ?u64 = null,
    window_job: ?Job = null,
    window_tried: bool = false,

    pub fn deinit(s: *Server) void {
        if (s.catalog) |*job| job.deinit(s.gpa, s.io);
        s.dropWindow();
        s.children_arena.deinit();
        s.agent.archive = null;
        s.agent.before_tools = null;
        if (s.history) |*h| h.deinit();
        s.goal.deinit();
        s.store.deinit();
    }

    pub fn run(s: *Server, in: Io.File) !u8 {
        var raw: [2]u8 = undefined;
        s.io.random(&raw);
        s.run_id = std.fmt.bytesToHex(raw, .lower);
        s.agent.out.acp = .{ .ctx = s, .event = onEvent, .todo = onTodo, .progress = onProgress, .asking = isAsking };
        defer s.agent.out.acp = null;
        s.agent.out.window = .{ .ctx = s, .get = windowNow };
        defer s.agent.out.window = null;
        s.agent.archive = .{ .ctx = s, .run = archive };
        s.agent.review_env = s.env;

        var buf: [64 * 1024]u8 = undefined;
        var reader = in.readerStreaming(s.io, &buf);
        s.in = &reader.interface;
        defer s.in = null;
        var line: Writer.Allocating = .init(s.gpa);
        defer line.deinit();
        while (true) {
            line.writer.end = 0;
            // Nothing is running, so a signal just ends the process.
            interrupt.idle.store(true, .seq_cst);
            _ = reader.interface.streamDelimiterLimit(&line.writer, '\n', .limited(max_line)) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
                else => return 0,
            };
            interrupt.idle.store(false, .seq_cst);
            // The reader only passes on whole lines.
            if (reader.interface.seek >= reader.interface.end) return 0;
            reader.interface.toss(1);
            const text = std.mem.trim(u8, line.writer.buffered(), " \t\r");
            if (text.len == 0) continue;
            var scratch: std.heap.ArenaAllocator = .init(s.gpa);
            defer scratch.deinit();
            if (!try s.message(scratch.allocator(), text)) return 130;
        }
    }

    /// False when a signal, rather than the client, ended the turn.
    fn message(s: *Server, arena: Allocator, text: []const u8) !bool {
        const root = std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch {
            try s.fail(.null, code.parse, "that line isn't JSON");
            return true;
        };
        if (root != .object) return true;
        const method = str(root, "method") orelse return true; // a response
        const params = root.object.get("params") orelse Value.null;
        // Its signal has landed by now and has done its work.
        if (isStop(method)) interrupt.reset();
        const id = root.object.get("id") orelse return true; // a notification
        if (eql(method, "initialize")) {
            try s.initialize(id);
        } else if (eql(method, "authenticate")) {
            try s.reply(id, "{}");
        } else if (eql(method, "session/new")) {
            try s.newSession(arena, id, params);
        } else if (eql(method, "session/load")) {
            try s.loadSession(arena, id, params);
        } else if (eql(method, "session/prompt")) {
            if (try s.wrongSession(id, params)) return true;
            return s.prompt(arena, id, params);
        } else if (eql(method, "session/set_config_option")) {
            if (try s.wrongSession(id, params)) return true;
            try s.setOption(id, params);
        } else if (eql(method, "session/close")) {
            if (try s.wrongSession(id, params)) return true;
            s.agent.newConversation();
            s.store.reset();
            try s.reply(id, "{}");
        } else try s.fail(id, code.method, "cinnamon doesn't support that method");
        return true;
    }

    fn initialize(s: *Server, id: Value) !void {
        try s.open(id);
        try s.w.writeAll("{\"protocolVersion\":1,\"agentCapabilities\":{\"loadSession\":true," ++
            "\"promptCapabilities\":{\"image\":true,\"audio\":false,\"embeddedContext\":true}," ++
            "\"mcpCapabilities\":{\"http\":false,\"sse\":false},\"sessionCapabilities\":{\"close\":{}}}," ++
            "\"agentInfo\":{\"name\":\"cinnamon\",\"title\":\"Cinnamon\"");
        try json.field(s.w, "version", s.version);
        try s.w.writeAll("},\"authMethods\":[]}");
        try s.close();
    }

    fn wrongSession(s: *Server, id: Value, params: Value) !bool {
        const wanted = str(params, "sessionId") orelse "";
        if (s.store.id) |own| if (eql(&own, wanted)) return false;
        try s.fail(id, code.missing, "that session isn't open in this process");
        return true;
    }

    /// Moves to the session's directory, where its instructions, project
    /// summary and tools belong.
    fn enter(s: *Server, dir: []const u8) !void {
        if (!std.fs.path.isAbsolute(dir)) return error.NotAbsolute;
        try std.process.setCurrentPath(s.io, dir);
        if (try sandbox.relocate(s.arena, s.io, s.env)) |why| {
            s.refused = why;
            return error.NoSandbox;
        }
        const cwd = try std.process.currentPathAlloc(s.io, s.arena);
        if (eql(cwd, s.store.cwd)) return;
        s.store.cwd = cwd;
        s.agent.orientation = orientation.build(s.arena, s.io, s.env) catch "";
        s.agent.plugins = try plugins.load(s.arena, s.io, s.env);
        // Writes the system prompt again.
        try s.agent.connect(s.agent.config);
    }

    fn entered(s: *Server, arena: Allocator, id: Value, params: Value) !bool {
        const dir = str(params, "cwd") orelse {
            try s.fail(id, code.params, "cwd is missing");
            return false;
        };
        s.enter(dir) catch |err| {
            if (err == error.OutOfMemory) return err;
            try s.fail(id, code.params, if (err == error.NoSandbox)
                try std.fmt.allocPrint(arena, "can't work in {s}, because the sandbox can't start there: {s}", .{ dir, s.refused })
            else
                try std.fmt.allocPrint(arena, "can't work in {s} ({t})", .{ dir, err }));
            return false;
        };
        return true;
    }

    fn newSession(s: *Server, arena: Allocator, id: Value, params: Value) !void {
        s.store.reset();
        s.agent.newConversation();
        if (!try s.entered(arena, id, params)) return;
        s.fresh();
        const name = s.store.begin();
        try s.loadModels();
        try s.open(id);
        try s.w.writeAll("{\"sessionId\":");
        try json.string(s.w, &name);
        try s.w.writeAll(",\"configOptions\":");
        try s.writeOptions(arena);
        try s.w.writeByte('}');
        try s.close();
        try s.announce();
    }

    fn loadSession(s: *Server, arena: Allocator, id: Value, params: Value) !void {
        const wanted = str(params, "sessionId") orelse "";
        if (wanted.len != @sizeOf(sessions.Id)) return s.fail(id, code.missing, "no such session");
        s.store.reset();
        s.agent.newConversation();
        if (!try s.entered(arena, id, params)) return;
        s.fresh();
        const state = s.store.openForSwitch(arena, s.arena, wanted[0..@sizeOf(sessions.Id)].*) catch |err| return switch (err) {
            error.OutOfMemory => err,
            error.InUse => s.fail(id, code.internal, "that session is open in another sairen"),
            error.FileNotFound => s.fail(id, code.missing, "that session was never saved, or was cleaned up after 30 days"),
            else => s.fail(id, code.internal, "that session can't be read, or belongs to another directory"),
        };
        s.revive(state) catch |err| {
            s.store.reset();
            return switch (err) {
                error.OutOfMemory, error.WriteFailed => |e| e,
                error.Auth => s.fail(id, code.internal, s.auth.message),
                else => s.fail(id, code.internal, "that session can't be continued on its model"),
            };
        };
        try s.loadModels();
        try s.replay(arena, state.history);
        try s.open(id);
        try s.w.writeAll("{\"configOptions\":");
        try s.writeOptions(arena);
        try s.w.writeByte('}');
        try s.close();
        try s.announce();
    }

    fn revive(s: *Server, state: reload.State) !void {
        try s.agent.connect(try s.auth.resolve(state.pinned.?));
        s.forgetWindow();
        try s.agent.restore(state.history, state.next_id);
        if (s.agent.empty()) return;
        s.agent.recent_edits = state.recent_edits;
        s.agent.publishEdits();
        try s.goal.restore(state.evidence_goal);
    }

    fn fresh(s: *Server) void {
        s.agent.out.clearTodo();
        s.goal.clear();
        s.agent.before_tools = null;
        if (s.history) |*h| h.deinit();
        // The first snapshot comes with the first prompt: clients open
        // sessions just to list models.
        s.history = .init(s.gpa, s.io, s.env, s.agent.out);
        s.agent.before_tools = .{ .ctx = &s.history.?, .run = undo.History.wait };
    }

    fn announce(s: *Server) !void {
        try s.update("available_commands_update");
        try s.w.writeAll(",\"availableCommands\":[");
        for (offered, 0..) |c, i| {
            if (i > 0) try s.w.writeByte(',');
            try s.writeCommand(@tagName(c.command), c.about, c.hint);
        }
        for (s.agent.plugins.commands) |c| {
            try s.w.writeByte(',');
            try s.writeCommand(c.name, c.description, if (std.mem.find(u8, c.prompt, "$ARGUMENTS") != null) "arguments" else "");
        }
        try s.w.writeByte(']');
        try s.updated();
    }

    fn writeCommand(s: *Server, name: []const u8, about: []const u8, hint: []const u8) !void {
        try s.w.writeAll("{\"name\":");
        try json.string(s.w, name);
        try json.field(s.w, "description", about);
        if (hint.len > 0) {
            try s.w.writeAll(",\"input\":{\"hint\":");
            try json.string(s.w, hint);
            try s.w.writeByte('}');
        }
        try s.w.writeByte('}');
    }

    // -- Turns ------------------------------------------------------------

    fn prompt(s: *Server, arena: Allocator, id: Value, params: Value) !bool {
        const text = s.promptText(arena, params) catch |err| {
            const why = switch (err) {
                error.OutOfMemory => return err,
                error.NoPrompt => "the prompt is empty",
                error.NoImage => "that image isn't a PNG, JPEG, WebP or GIF",
                error.TooWide, error.StreamTooLong => "that image is over 3.75 MB or 8000 pixels on a side",
                else => "the prompt couldn't be read",
            };
            try s.fail(id, code.params, why);
            return true;
        };
        s.agent.mail_rounds = 0;
        if (s.agent.out.todoDone()) s.agent.out.clearTodo();
        if (s.agent.takeRulesNote()) |note| s.agent.out.warn("{s}", .{note[0..@min(note.len, 240)]});
        s.takeTurn(arena, text) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => return err,
            error.Interrupted => {
                s.keep(text);
                // Only a cancel resets by its own line; a real signal means stop.
                if (!interrupt.byKey()) return false;
                if (s.stop_read) interrupt.reset();
                s.stop_read = false;
                try s.reply(id, "{\"stopReason\":\"cancelled\"}");
                return true;
            },
            else => {
                s.keep(text);
                try s.fail(id, code.internal, switch (err) {
                    error.Provider => s.agent.provider.message,
                    error.Auth => s.auth.message,
                    error.TooShort => "the conversation is too short to gain from compacting",
                    else => try std.fmt.allocPrint(arena, "the turn failed ({t})", .{err}),
                });
                return true;
            },
        };
        s.keep(text);
        try s.usage();
        try s.reply(id, "{\"stopReason\":\"end_turn\"}");
        return true;
    }

    fn takeTurn(s: *Server, arena: Allocator, text: []const u8) !void {
        if (interrupt.requested()) return error.Interrupted;
        try s.renew();
        s.lookUpWindow();
        if (interactive.shellCommand(text)) |cmd| return s.shell(arena, cmd);
        var sent = text;
        if (interactive.continues(text)) {
            if (s.goal.waiting()) {
                s.goal.@"resume"();
                return s.pursue();
            }
            if (s.agent.empty()) return s.say("Nothing to continue yet.");
            sent = "continue";
        } else if (interactive.command(text)) |input| switch (input) {
            .known => |c| {
                const at = std.mem.findAny(u8, text, " \t\n") orelse text.len;
                try s.runCommand(arena, c, std.mem.trim(u8, text[at..], " \t\r\n"));
                return s.pursue();
            },
            .unknown => |name| if (try s.agent.plugins.expand(arena, text)) |expanded| {
                sent = expanded;
            } else if (!std.mem.startsWith(u8, text, "./"))
                return s.sayf(arena, "Unknown command: {s}. /help lists them.", .{name}),
        };
        // The answer a blocked goal was waiting for.
        if (s.goal.state == .blocked) s.goal.activate();
        try s.turnOf(arena, sent, sent, .user);
        try s.pursue();
    }

    /// Turns sairen starts by itself, until the goal is settled. They all
    /// belong to the prompt that set it off, so a cancel pauses the goal.
    fn pursue(s: *Server) !void {
        while (s.goal.state == .active) {
            var state: std.heap.ArenaAllocator = .init(s.gpa);
            defer state.deinit();
            const arena = state.allocator();
            if (interrupt.requested()) {
                s.goal.state = .paused;
                return error.Interrupted;
            }
            try s.renew();
            if (s.agent.empty()) s.store.entitle(s.goal.objective);
            const text = try s.goal.message(arena);
            const typed = try arena.dupe(u8, if (s.goal.sent) "" else s.goal.objective);
            s.goal.turns += 1;
            s.goal.leg += 1;
            try s.turnOf(arena, text, typed, .goal);
            s.goal.sent = true;
            s.keep(s.goal.objective);
        }
    }

    const Origin = enum { user, goal, verify };

    fn turnOf(s: *Server, arena: Allocator, text: []const u8, typed: []const u8, origin: Origin) !void {
        const agent = s.agent;
        s.turn += 1;
        const history = &s.history.?;
        history.turnBegin();
        defer history.turnEnd();
        const tools_before = agent.tool_calls;
        if (origin == .goal and s.goal.turns > 1)
            try agent.out.emit(.{ .notice = try std.fmt.allocPrint(arena, "{s}: turn {d}", .{ s.goal.kind.title(), s.goal.turns }) });
        const prompt_text = if (origin == .user) try s.goal.userPrompt(arena, s.io, s.env, text) else text;
        var verification: @import("../core/completion.zig") = .{};
        if (origin == .verify) {
            agent.verification = &verification;
        } else {
            if (s.goal.state == .active) if (s.goal.checks) |*checks| checks.capture(s.io);
            agent.current_goal = if (s.goal.state != .none) &s.goal else null;
            if (agent.budget) |b| b.enterGoal(&s.goal);
        }
        defer {
            if (agent.budget) |b| b.leaveGoal();
            agent.current_goal = null;
            agent.verification = null;
        }
        if (agent.trace) |t| t.beginTask(s.io, @tagName(origin), origin == .goal and s.goal.turns > 1);
        const failed: ?anyerror = if (agent.autoCompact(false)) |_| (if (agent.runTyped(prompt_text, typed)) |_| null else |err| err) else |err| err;
        const answer = if (failed != null or interrupt.requested()) null else agent.answer;
        if (origin == .verify) {
            if (verification.edited) s.goal.invalidateChecks();
            if (answer != null) try s.sayf(arena, "\n\n{s}{s}", .{ if (verification.edited) "Verification: edits observed during review." else "Verification checks:", try verification.summary(arena) });
        } else if (s.goal.settle(answer, agent.tool_calls != tools_before)) |news| try s.sayf(arena, "\n\n{s}", .{news});
        if (failed) |err| return err;
    }

    // -- Commands ---------------------------------------------------------

    /// Every command the terminal has gets an answer here, so a new one
    /// can't reach the model as text by being forgotten.
    fn runCommand(s: *Server, arena: Allocator, c: interactive.Command, args: []const u8) !void {
        const agent = s.agent;
        switch (c) {
            .compact, .shake => {
                if (agent.empty()) return s.say("Nothing to compact yet.");
                if (agent.usesAgy() or eql(agent.config.id, @import("../provider/muse.zig").id)) return s.say("This provider's own client manages its context.");
                if (c == .shake) {
                    if (!try agent.shake(null)) return s.say("No older tool output to trim.");
                } else (if (eql(args, "auto")) agent.compactAutoNow() else agent.compact(args, false)) catch |err| switch (err) {
                    error.TooShort => return s.say("The conversation is too short to gain from compacting."),
                    else => |e| return e,
                };
                try s.sayf(arena, "Done. The conversation is now about {d}k tokens.", .{(agent.contextTokens() + 500) / 1000});
            },
            .handoff => {
                if (agent.empty()) return s.say("Nothing to hand off yet.");
                if (agent.usesAgy() or eql(agent.config.id, @import("../provider/muse.zig").id)) return s.say("This provider's own client manages its context.");
                if (!try s.store.fork(s.saved(), "")) return s.say("Handoff needs session saving, so the original isn't lost.");
                try agent.handoff(args);
                const next = if (args.len > 0) args else "continue";
                try s.turnOf(arena, next, next, .user);
            },
            .new => {
                const kept = !agent.empty() and try s.store.fork(s.saved(), "");
                agent.newConversation();
                s.goal.clear();
                agent.out.clearTodo();
                try s.say(if (kept) "Started fresh. The earlier conversation is saved: run cin here and use /resume." else "Started fresh.");
            },
            .diff => try s.showRows(arena, try s.history.?.diff(arena)),
            .undo => {
                const history = &s.history.?;
                const rows = try history.ask(arena);
                if (rows.len > 0) return s.showRows(arena, rows);
                var files: std.ArrayList(u8) = .empty;
                const plan = history.confirm.plan;
                for (plan.items[0..@min(plan.items.len, 30)]) |item| try files.print(arena, "{s}\n", .{item.path});
                if (plan.items.len > 30) try files.print(arena, "… and {d} more\n", .{plan.items.len - 30});
                const title = try std.fmt.allocPrint(arena, "Undo the last turn's changes to {d} file{s}?", .{ plan.items.len, if (plan.items.len == 1) "" else "s" });
                history.confirm.open = false;
                if (!try s.confirm(title, files.items, "Undo", "Keep them")) return s.say("Nothing was undone.");
                var note: []const u8 = "";
                try s.showRows(arena, try history.apply(arena, &note));
                if (note.len == 0) return;
                s.goal.invalidateChecks();
                if (!agent.empty()) try agent.addContext(note);
            },
            .goal, .autoresearch => try s.setGoal(arena, if (c == .goal) .goal else .autoresearch, args),
            .eval => {
                if ((s.goal.state == .none and s.goal.evaluation.count == 0) or s.goal.kind != .goal) return s.say("No current goal. Start one with /goal TEXT.");
                s.goal.evaluation.validate(s.io);
                try s.sayf(arena, "{s}{s}", .{ if (s.goal.state == .none) "Last goal checks" else "Goal checks", try s.goal.evaluationSummary(arena) });
            },
            .verify => {
                if (args.len == 0 and agent.empty() and s.goal.state == .none) return s.say("Usage: /verify WHAT TO CHECK");
                const scope = if (args.len > 0) args else if (s.goal.state != .none) s.goal.objective else "the most recent task in this conversation";
                try s.turnOf(arena, try std.mem.concat(arena, u8, &.{ interactive.verify_prompt, scope }), args, .verify);
            },
            .model => {
                if (args.len == 0) return s.sayf(arena, "Model: {s}/{s}. Pick another in the model menu, or type /model PROVIDER/NAME.", .{ agent.config.id, agent.config.chosenModel() });
                var wanted = args;
                for (s.models) |m| if (eql(m.name, args)) {
                    wanted = try std.mem.concat(arena, u8, &.{ m.provider, "/", m.name });
                    break;
                };
                const moved = s.setModel(wanted) catch |err| switch (err) {
                    error.Unknown => return s.say("Usage: /model PROVIDER/NAME"),
                    error.Auth => return s.say(s.auth.message),
                    else => |e| return e,
                };
                if (!moved) return s.say("That provider can't read this conversation. /new, then switch.");
                try s.optionsChanged(arena);
                try s.sayf(arena, "Model: {s}/{s}", .{ agent.config.id, agent.config.chosenModel() });
            },
            .thinking => {
                const levels = try thinking.list(arena, agent.config.thinkingLevels());
                if (args.len == 0) return s.sayf(arena, "Thinking: {t}. Offered here: {s}.", .{ agent.thinkingLevel(), levels });
                _ = s.setThinking(args) catch |err| switch (err) {
                    error.Unknown => return s.sayf(arena, "Usage: /thinking LEVEL. Offered here: {s}.", .{levels}),
                    error.Auth => return s.say(s.auth.message),
                    else => |e| return e,
                };
                try s.optionsChanged(arena);
                try s.sayf(arena, "Thinking: {t}", .{agent.thinkingLevel()});
            },
            .mode => {
                const offers = try modes.list(arena, agent.config.id, agent.config.protocol == .anthropic);
                if (args.len == 0) return s.sayf(arena, "Mode: {s}. {s} offers: {s}", .{ agent.config.mode.name(), agent.config.id, offers });
                const mode = modes.Mode.parse(args) orelse return s.sayf(arena, "Usage: /mode NAME. Offered here: {s}; none turns it off.", .{offers});
                // Configs borrow a named mode for as long as they're used.
                const owned = modes.Mode.parse(try s.arena.dupe(u8, mode.name())).?;
                agent.setMode(s.auth.withMode(agent.config, owned) catch |err| switch (err) {
                    error.Auth => return s.say(s.auth.message),
                    else => |e| return e,
                }) catch |err| return err;
                try s.sayf(arena, "Mode: {s}", .{agent.config.mode.name()});
            },
            .btw => {
                if (args.len == 0) return s.say("Usage: /btw QUESTION");
                const answer = try @import("../ui/btw.zig").askSync(arena, s.gpa, s.io, s.env, s.agent, @import("../ui/reload.zig").pin(&agent.config), args);
                try s.say(answer);
            },
            .context => try s.showContext(arena),
            .usage => try s.showUsage(arena),
            .workspace => try s.say("Open /workspace in a cin terminal to see live sessions."),
            .extensions => {
                var listing: Writer.Allocating = .init(arena);
                if (agent.plugins.path.len == 0) return s.say("Plugins are disabled for this session.");
                _ = try plugins.report(agent.plugins, &listing.writer, &listing.writer);
                try s.sayf(arena, "````text\n{s}\n````", .{std.mem.trimEnd(u8, listing.written(), "\n")});
            },
            .todo => {
                if (agent.out.todoCount() == 0) return s.say("No tasks.");
                try onTodo(s);
            },
            .help => {
                var text: std.ArrayList(u8) = .empty;
                for (offered) |o| try text.print(arena, "- `/{t}{s}{s}` {s}\n", .{ o.command, if (o.hint.len > 0) " " else "", o.hint, o.about });
                for (agent.plugins.commands) |p| try text.print(arena, "- `/{s}` {s} (plugin)\n", .{ p.name, p.description });
                try text.appendSlice(arena, "- `!command` Run a command yourself and share its output with the model\n- `.` Continue\n");
                try s.say(text.items);
            },
            .review => try s.say("Review subagent layers from a terminal: run cin in this directory and use /review."),
            .@"resume" => try s.say("Each saved conversation is its own agent here. To reopen one from the terminal, run cin in this directory and use /resume."),
            .login => try s.say("Sign in from a terminal on this machine with `cin login`. New agents use it right away."),
            .settings => try s.say("Change settings from a terminal on this machine: `cin settings`, or /settings inside cinnamon. New agents pick them up."),
            .reload => try s.say("Reload the agent from your client to restart it on the installed cinnamon."),
            .clear, .pin, .unpin, .modeling, .wpm, .theme, .christmas, .pet => try s.sayf(arena, "/{t} changes the terminal's screen, so it does nothing here.", .{c}),
            .exit => try s.say("Archive or stop the agent from your client."),
        }
    }

    fn setGoal(s: *Server, arena: Allocator, kind: goal_mod.Kind, args: []const u8) !void {
        const goal = &s.goal;
        const title = goal.kind.title();
        switch (goal_mod.parse(args)) {
            .set => |objective| {
                const flag = "--verify";
                const required = kind == .goal and std.mem.startsWith(u8, objective, flag) and
                    (objective.len == flag.len or std.ascii.isWhitespace(objective[flag.len]));
                const target = if (required) std.mem.trimStart(u8, objective[flag.len..], " \t\n") else objective;
                if (target.len == 0) return s.say("Usage: /goal --verify OBJECTIVE");
                try goal.set(kind, target);
                goal.evaluation.required = required;
                goal.enableEvidence(s.env);
                if (goal.checks == null) goal.evaluation.capture(s.io, goal.objective);
            },
            .status => switch (goal.state) {
                .none => try s.sayf(arena, "Nothing running. /{t} followed by what you want starts it.", .{kind}),
                else => {
                    const checks = if (goal.checks) |*list| try list.summary(arena) else "";
                    try s.sayf(arena, "{s} {t}: {s}{s}{s}{s}{s}", .{ title, goal.state, goal.objective, goal.updates, try goal.policy.status(arena), checks, if (s.agent.budget) |b| b.goalStatus(goal) else "" });
                },
            },
            .pause => {
                if (goal.state == .none) return s.say("Nothing to pause.");
                goal.state = .paused;
                goal.following = false;
                try s.sayf(arena, "{s} paused. /{t} resume continues it.", .{ title, goal.kind });
            },
            .@"resume" => if (goal.waiting()) goal.@"resume"() else try s.say("Nothing to resume."),
            .clear => {
                const had = goal.state != .none;
                goal.clear();
                try s.say(if (had) "Cleared." else "Nothing to clear.");
            },
        }
    }

    fn shell(s: *Server, arena: Allocator, cmd: []const u8) !void {
        if (cmd.len == 0) return s.say("Usage: !command");
        // Its changes aren't the last turn's.
        s.history.?.close();
        s.turn += 1;
        var buf: [160]u8 = undefined;
        const id = s.toolId(&buf, "shell");
        try s.toolStart(id, "execute", try std.json.Stringify.valueAlloc(arena, .{ .script = cmd }, .{}), cmd);
        const result = try tools.asResult(arena, tools.shell(arena, s.io, "", cmd, std.math.maxInt(u31), true, .{ .compact = true, .memguard = true }));
        try s.agent.addContext(try std.fmt.allocPrint(arena, "I ran this command in the terminal:\n{s}\n\nOutput:\n{s}", .{ cmd, result.text }));
        try s.toolEnd(id, result.ok, result.text);
        if (interrupt.requested()) return error.Interrupted;
    }

    fn showContext(s: *Server, arena: Allocator) !void {
        var out: Writer.Allocating = .init(arena);
        if (s.agent.usesAgy()) {
            try usage_mod.writeAgy(arena, &out.writer, s.agent.agy_context, s.agent.agy_window);
            return s.sayReport(arena, out.written(), "");
        }
        var context = try s.agent.contextUse(arena);
        context.window = windowNow(s);
        try usage_mod.writeContextList(arena, &out.writer, context);
        try s.say(if (out.written().len > 0) out.written() else "Nothing in the context yet.");
    }

    fn showUsage(s: *Server, arena: Allocator) !void {
        const ids = try plans.signedIn(arena, &s.auth.store, s.env, s.agent.config.id);
        var limits: Writer.Allocating = .init(arena);
        try usage_mod.writePlans(arena, &limits.writer, try plans.load(s.gpa, arena, s.io, s.env, ids), plans.clock(s.io));
        try s.sayReport(arena, limits.written(), "");
    }

    /// A terminal report as preformatted text, then any Markdown.
    fn sayReport(s: *Server, arena: Allocator, report: []const u8, after: []const u8) !void {
        const text = try plainSpans(arena, try usage_mod.spans(arena, report));
        try s.sayf(arena, "````text\n{s}\n````\n\n{s}", .{ std.mem.trim(u8, text, "\n"), after });
    }

    fn showRows(s: *Server, arena: Allocator, rows: []const undo.Row) !void {
        var text: std.ArrayList(u8) = .empty;
        for (rows) |row| switch (row) {
            .line => |spans| try text.print(arena, "{s}  \n", .{std.mem.trim(u8, try plainSpans(arena, spans), " \n")}),
            .card => |shown| {
                var report = change.Report.parse(shown.text) orelse continue;
                if (shown.full.len > 0) report.lines = shown.full;
                try text.print(arena, "\n`{s}` +{d} -{d}\n````diff\n", .{ report.path, report.added, report.removed });
                var lines = report.iterator();
                while (lines.next()) |line| try text.print(arena, "{s}\n", .{line});
                try text.appendSlice(arena, "````\n");
            },
        };
        try s.say(text.items);
    }

    /// Asks the user something sairen itself needs to know, between turns.
    fn confirm(s: *Server, title: []const u8, detail: []const u8, yes: []const u8, no: []const u8) !bool {
        s.confirms += 1;
        const w = s.w;
        var id_buf: [32]u8 = undefined;
        const id = std.fmt.bufPrint(&id_buf, "confirm-{d}", .{s.confirms}) catch unreachable;
        try w.print("{{\"jsonrpc\":\"2.0\",\"id\":\"{s}\",\"method\":\"session/request_permission\",\"params\":{{\"sessionId\":", .{id});
        try json.string(w, if (s.store.id) |*own| own else "");
        try w.print(",\"toolCall\":{{\"toolCallId\":\"{s}-{s}\"", .{ &s.run_id, id });
        try json.field(w, "title", title);
        try w.writeAll(",\"kind\":\"other\",\"status\":\"pending\",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\"");
        try json.field(w, "text", detail);
        // Never "always": every undo is its own decision.
        try w.writeAll("}}]},\"options\":[{\"optionId\":\"yes\",\"kind\":\"allow_once\"");
        try json.field(w, "name", yes);
        try w.writeAll("},{\"optionId\":\"no\",\"kind\":\"reject_once\"");
        try json.field(w, "name", no);
        try w.writeAll("}]}}\n");
        try w.flush();
        // The prompt that asked still borrows the main line buffer.
        var line: Writer.Allocating = .init(s.gpa);
        defer line.deinit();
        while (true) {
            line.writer.end = 0;
            _ = s.in.?.streamDelimiterLimit(&line.writer, '\n', .limited(max_line)) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else false;
            if (s.in.?.seek >= s.in.?.end) return false;
            s.in.?.toss(1);
            var scratch: std.heap.ArenaAllocator = .init(s.gpa);
            defer scratch.deinit();
            const got = std.json.parseFromSliceLeaky(Value, scratch.allocator(), line.written(), .{}) catch continue;
            if (str(got, "method")) |method| {
                if (isStop(method)) {
                    s.stop_read = true;
                    return error.Interrupted;
                }
                if (get(got, "id")) |other| try s.fail(other, code.internal, "a question is waiting for an answer");
                continue;
            }
            if (!eql(str(got, "id") orelse "", id)) continue;
            const outcome = get(get(got, "result") orelse .null, "outcome") orelse .null;
            return eql(str(outcome, "optionId") orelse "", "yes");
        }
    }

    fn optionsChanged(s: *Server, arena: Allocator) !void {
        try s.update("config_option_update");
        try s.w.writeAll(",\"configOptions\":");
        try s.writeOptions(arena);
        try s.updated();
    }

    /// Something sairen says itself; the model never sees it.
    fn say(s: *Server, text: []const u8) !void {
        try s.chunk("agent_message_chunk", text);
    }

    fn sayf(s: *Server, arena: Allocator, comptime fmt: []const u8, args: anytype) !void {
        try s.say(try std.fmt.allocPrint(arena, fmt, args));
    }

    fn saved(s: *Server) reload.State {
        return .{
            .pinned = reload.pin(&s.agent.config),
            .history = s.agent.history(),
            .next_id = s.agent.next_id,
            .recent_edits = s.agent.recent_edits,
            .evidence_goal = s.goal.snapshot(),
        };
    }

    /// Before compacting. The client's session keeps its id.
    fn archive(ctx: *anyopaque) bool {
        const s: *Server = @ptrCast(@alignCast(ctx));
        return s.store.fork(s.saved(), " (before compacting)") catch |err| {
            s.agent.out.warn("the full conversation couldn't be saved ({t})", .{err});
            return false;
        };
    }

    /// An access token outlives a terminal session but not an agent that's
    /// left open for days, so an expired one is replaced between turns.
    fn renew(s: *Server) !void {
        if (!s.agent.config.oauth) return;
        const config = try s.auth.resolve(reload.pin(&s.agent.config));
        const old = s.agent.config.headers;
        const same = config.headers.len == old.len and for (config.headers, old) |a, b| {
            if (!eql(a.name, b.name) or !eql(a.value, b.value)) break false;
        } else true;
        if (!same) _ = try s.agent.setThinking(config);
    }

    fn keep(s: *Server, text: []const u8) void {
        if (s.agent.empty()) return;
        if (s.store.title_len == 0) s.store.entitle(text);
        s.store.save(s.saved()) catch |err| {
            if (!s.store.warned) s.agent.out.warn("the conversation couldn't be saved ({t}), so it can't be resumed", .{err});
            s.store.warned = true;
        };
    }

    fn promptText(s: *Server, arena: Allocator, params: Value) ![]const u8 {
        const blocks = get(params, "prompt") orelse return error.NoPrompt;
        if (blocks != .array) return error.NoPrompt;
        var out: Writer.Allocating = .init(arena);
        const w = &out.writer;
        for (blocks.array.items) |block| {
            const kind = str(block, "type") orelse continue;
            if (w.end > 0) try w.writeAll("\n\n");
            if (eql(kind, "text")) {
                try w.writeAll(str(block, "text") orelse "");
            } else if (eql(kind, "image")) {
                const data = str(block, "data") orelse return error.NoImage;
                const decoder = std.base64.standard.Decoder;
                const bytes = try arena.alloc(u8, decoder.calcSizeForSlice(data) catch return error.NoImage);
                decoder.decode(bytes, data) catch return error.NoImage;
                if (bytes.len > image.max_bytes) return error.StreamTooLong;
                var marker: [image.marker_len]u8 = undefined;
                try w.writeAll(try image.keep(arena, s.io, s.agent.images_dir orelse return error.NoStateDirectory, bytes, &marker));
            } else if (eql(kind, "resource_link")) {
                try w.print("{s}: {s}", .{ str(block, "title") orelse str(block, "name") orelse "Attached", str(block, "uri") orelse "" });
            } else if (eql(kind, "resource")) {
                const resource = get(block, "resource") orelse continue;
                try w.print("Attached {s}:\n{s}", .{ str(resource, "uri") orelse "text", str(resource, "text") orelse "[binary, not included]" });
            }
        }
        const text = std.mem.trim(u8, out.written(), " \t\r\n");
        return if (text.len == 0) error.NoPrompt else text;
    }

    // -- Model and thinking -----------------------------------------------

    fn setOption(s: *Server, id: Value, params: Value) !void {
        var scratch: std.heap.ArenaAllocator = .init(s.gpa);
        defer scratch.deinit();
        const option = str(params, "configId") orelse "";
        const value = str(params, "value") orelse return s.fail(id, code.params, "value is missing");
        const moved = (if (eql(option, "model")) s.setModel(value) else if (eql(option, "thinking")) s.setThinking(value) else return s.fail(id, code.params, "no such option")) catch |err| return switch (err) {
            error.OutOfMemory, error.WriteFailed => |e| e,
            error.Auth => s.fail(id, code.params, s.auth.message),
            error.Unknown => s.fail(id, code.params, "no such value"),
            else => s.fail(id, code.internal, "the change couldn't be applied"),
        };
        if (!moved) return s.fail(id, code.params, "that provider can't read this conversation; start a new agent to use it");
        try s.open(id);
        try s.w.writeAll("{\"configOptions\":");
        try s.writeOptions(scratch.allocator());
        try s.w.writeByte('}');
        try s.close();
    }

    fn setModel(s: *Server, value: []const u8) !bool {
        const now = &s.agent.config;
        const slash = std.mem.findScalar(u8, value, '/') orelse return error.Unknown;
        const provider = value[0..slash];
        const name = value[slash + 1 ..];
        if (name.len == 0) return error.Unknown;
        if (eql(provider, now.id) and eql(name, now.chosenModel())) return true;
        const level = now.thinking;
        var choice: auth.Auth.Choice = if (eql(provider, now.id))
            reload.pin(now)
        else if (eql(provider, s.launch_id))
            s.launch
        else
            .{ .provider = try s.arena.dupe(u8, provider), .mode = .none };
        choice.model = try s.arena.dupe(u8, name);
        choice.thinking = .auto;
        choice.thinking_levels = for (s.models) |m| {
            if (eql(m.provider, provider) and eql(m.name, name)) break m.levels;
        } else null;
        var config = try s.auth.resolve(choice);
        // Keep the level when the new model has it too.
        if (level != .auto and thinking.supports(config.thinkingLevels(), level)) {
            choice.thinking = level;
            config = try s.auth.resolve(choice);
        }
        _ = try s.agent.switchModel(config);
        s.forgetWindow();
        return true;
    }

    fn setThinking(s: *Server, value: []const u8) !bool {
        const level = thinking.Level.parse(value) orelse return error.Unknown;
        if (!thinking.supports(s.agent.config.thinkingLevels(), level)) return error.Unknown;
        var choice = reload.pin(&s.agent.config);
        choice.thinking = level;
        _ = try s.agent.setThinking(try s.auth.resolve(choice));
        return true;
    }

    fn writeOptions(s: *Server, arena: Allocator) !void {
        const w = s.w;
        const config = &s.agent.config;
        const current = config.chosenModel();
        try w.writeAll("[{\"id\":\"model\",\"name\":\"Model\",\"category\":\"model\",\"type\":\"select\",\"currentValue\":");
        try json.string(w, try std.mem.concat(arena, u8, &.{ config.id, "/", current }));
        try w.writeAll(",\"options\":[");
        const listed = for (s.models) |m| {
            if (eql(m.provider, config.id) and eql(m.name, current)) break true;
        } else false;
        if (!listed) try s.writeModel(arena, .{ .provider = config.id, .name = current, .levels = config.thinkingLevels() });
        for (s.models, 0..) |m, i| {
            if (i > 0 or !listed) try w.writeByte(',');
            try s.writeModel(arena, m);
        }
        try w.writeAll("]},{\"id\":\"thinking\",\"name\":\"Thinking\",\"category\":\"thought_level\",\"type\":\"select\",\"currentValue\":");
        try json.string(w, @tagName(s.agent.thinkingLevel()));
        try w.writeAll(",\"options\":[{\"value\":\"auto\",\"name\":\"Auto\"}");
        for (config.thinkingLevels()) |level| {
            if (level == .auto) continue;
            try w.writeAll(",{\"value\":");
            try json.string(w, @tagName(level));
            const name = try arena.dupe(u8, @tagName(level));
            name[0] = std.ascii.toUpper(name[0]);
            try json.field(w, "name", name);
            try w.writeByte('}');
        }
        try w.writeAll("]}]");
    }

    fn writeModel(s: *Server, arena: Allocator, m: Model) !void {
        const w = s.w;
        try w.writeAll("{\"value\":");
        try json.string(w, try std.mem.concat(arena, u8, &.{ m.provider, "/", m.name }));
        try json.field(w, "name", try model_name.display(arena, m.name));
        try json.field(w, "description", try std.fmt.allocPrint(arena, "{s} · {s}", .{ m.provider, m.name }));
        // Each model's own levels, for clients that read them.
        if (m.levels) |levels| {
            try w.writeAll(",\"_meta\":{\"thinking_levels\":[");
            if (levels.len > 0) try w.writeAll("\"auto\"");
            for (levels) |level| if (level != .auto) try w.print(",\"{t}\"", .{level});
            try w.writeAll("]}");
        }
        try w.writeByte('}');
    }

    /// Asking every provider takes seconds, so the last answer is used at
    /// once and replaced behind it when it's getting old.
    fn loadModels(s: *Server) !void {
        const path = std.fmt.allocPrint(s.arena, "{s}/models.tsv", .{Trace.statePath(s.arena, s.env, "acp") catch return}) catch return;
        try s.pollCatalog(path);
        if (s.catalog != null) return;
        const now = Io.Clock.real.now(s.io).toMilliseconds();
        var age: i64 = std.math.maxInt(i64);
        if (Io.Dir.cwd().statFile(s.io, path, .{})) |stat| age = now -| stat.mtime.toMilliseconds() else |_| {}
        if (s.models.len == 0) if (Io.Dir.cwd().readFileAlloc(s.io, path, s.arena, .limited(max_catalog_bytes))) |text| {
            s.models = try parseModels(s.arena, text);
        } else |_| {};
        if (s.models.len > 0 and age >= 0 and age < catalog_fresh_ms) return;
        s.catalog = Job.start(s.gpa, s.io, s.env, &.{"--sairen-catalog"}) catch return;
        s.catalog.?.closeInput(s.io);
        if (s.models.len > 0) return;
        const deadline = now + catalog_wait_ms;
        while (s.catalog != null and Io.Clock.real.now(s.io).toMilliseconds() < deadline and !interrupt.requested()) {
            try s.pollCatalog(path);
            var none: [0]posix.pollfd = .{};
            _ = posix.poll(&none, catalog_poll_ms) catch {};
        }
    }

    fn pollCatalog(s: *Server, path: []const u8) !void {
        const job = if (s.catalog) |*job| job else return;
        const ok = (job.poll(s.gpa, s.io) catch false) orelse return;
        if (ok) {
            const text = try s.arena.dupe(u8, job.output.items);
            const found = try parseModels(s.arena, text);
            if (found.len > 0) {
                s.models = found;
                config_file.save(s.io, path, text) catch {};
            }
        }
        job.deinit(s.gpa, s.io);
        s.catalog = null;
    }

    // -- Context window ---------------------------------------------------

    fn dropWindow(s: *Server) void {
        if (s.window_job) |*job| job.deinit(s.gpa, s.io);
        s.window_job = null;
    }

    fn forgetWindow(s: *Server) void {
        s.dropWindow();
        s.window = null;
        s.window_tried = false;
    }

    fn lookUpWindow(s: *Server) void {
        if (s.window_tried or s.agent.config.models_url.len == 0) return;
        s.window_tried = true;
        s.startWindow() catch s.dropWindow();
    }

    fn startWindow(s: *Server) !void {
        // Credentials go through the pipe, never argv or the environment.
        var line: Writer.Allocating = .init(s.gpa);
        defer line.deinit();
        try std.json.Stringify.value(auth.WindowQuery.from(s.agent.config), .{}, &line.writer);
        s.window_job = try Job.start(s.gpa, s.io, s.env, &.{"--sairen-window"});
        try s.window_job.?.answer(s.io, line.written());
    }

    fn windowNow(ctx: *anyopaque) ?u64 {
        const s: *Server = @ptrCast(@alignCast(ctx));
        if (s.window_job) |*job| {
            const ok = (job.poll(s.gpa, s.io) catch false) orelse return s.window;
            if (ok) {
                var lines = std.mem.splitScalar(u8, job.output.items, '\n');
                s.window = std.fmt.parseInt(u64, std.mem.trim(u8, lines.first(), " \r"), 10) catch null;
            }
            s.dropWindow();
        }
        return if (s.agent.agy_window) |n| n else s.window;
    }

    fn usage(s: *Server) !void {
        const size = windowNow(s) orelse return;
        try s.update("usage_update");
        try s.w.print(",\"used\":{d},\"size\":{d}", .{ s.agent.contextTokens(), size });
        try s.updated();
    }

    // -- Updates ----------------------------------------------------------

    fn onEvent(ctx: *anyopaque, event: output.Event) Writer.Error!void {
        const s: *Server = @ptrCast(@alignCast(ctx));
        // Before a session there's nobody to tell.
        if (s.store.id == null) return;
        switch (event) {
            .text => |t| try s.chunk("agent_message_chunk", t),
            .reasoning => |t| try s.chunk("agent_thought_chunk", t),
            .notice => |t| {
                var buf: [512]u8 = undefined;
                try s.chunk("agent_thought_chunk", std.fmt.bufPrint(&buf, "\n[{s}]\n", .{t}) catch t);
            },
            .tool_start => |t| {
                var id: [160]u8 = undefined;
                s.cards = 0;
                try s.toolStart(s.toolId(&id, t.id), t.name, t.arguments, t.display);
            },
            .tool_end => |t| {
                var id: [160]u8 = undefined;
                try s.dropChildren();
                try s.toolEnd(s.toolId(&id, t.id), t.ok, t.output);
                try s.usage();
            },
            // The response to the prompt says how the turn ended.
            .agent_start, .agent_end, .usage, .plan, .@"error", .done => {},
        }
    }

    /// Some providers number calls from zero in every reply.
    fn toolId(s: *Server, buf: []u8, id: []const u8) []const u8 {
        return std.fmt.bufPrint(buf, "{s}-{d}-{s}", .{ &s.run_id, s.turn, id }) catch id;
    }

    fn chunk(s: *Server, comptime kind: []const u8, text: []const u8) Writer.Error!void {
        if (text.len == 0) return;
        try s.update(kind);
        try s.w.writeAll(",\"content\":{\"type\":\"text\"");
        try json.field(s.w, "text", text);
        try s.w.writeByte('}');
        try s.updated();
    }

    fn toolStart(s: *Server, id: []const u8, name: []const u8, arguments: []const u8, display: []const u8) Writer.Error!void {
        var scratch: std.heap.ArenaAllocator = .init(s.gpa);
        defer scratch.deinit();
        const args: ?Value = std.json.parseFromSliceLeaky(Value, scratch.allocator(), arguments, .{}) catch null;
        const script = if (args) |v| str(v, "script") else null;
        const w = s.w;
        try s.update("tool_call");
        try json.field(w, "toolCallId", id);
        try json.field(w, "title", if (display.len > 0) display else name);
        try json.field(w, "kind", if (script != null) "execute" else if (eql(name, "search")) "search" else "other");
        try w.writeAll(",\"status\":\"in_progress\"");
        if (script) |text| {
            try w.writeAll(",\"rawInput\":{\"command\":");
            try json.string(w, text);
            try w.writeByte('}');
        } else if (args) |v| {
            // Written again, since the model's own spacing may hold newlines.
            try w.writeAll(",\"rawInput\":");
            std.json.Stringify.value(v, .{}, w) catch return error.WriteFailed;
        }
        try s.updated();
    }

    fn toolEnd(s: *Server, id: []const u8, ok: bool, text: []const u8) Writer.Error!void {
        const w = s.w;
        try s.update("tool_call_update");
        try json.field(w, "toolCallId", id);
        try json.field(w, "status", if (ok) "completed" else "failed");
        try w.writeAll(",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\"");
        try json.field(w, "text", text);
        try w.writeAll("}}]");
        if (!ok) {
            try w.writeAll(",\"rawOutput\":{\"message\":");
            // A script's error is at its end.
            try json.string(w, text[text.len -| 2000..]);
            try w.writeByte('}');
        }
        try s.updated();
    }

    // -- What a script reports --------------------------------------------

    /// Scripts can write to this pipe too, so every field is checked.
    fn onProgress(ctx: *anyopaque, line: []const u8) Writer.Error!void {
        const s: *Server = @ptrCast(@alignCast(ctx));
        if (s.store.id == null) return;
        if (change.Report.parse(line)) |report| return s.card(report);
        var fields = std.mem.splitScalar(u8, line, '\t');
        const kind = fields.first();
        const pid = std.fmt.parseInt(u32, fields.next() orelse return, 10) catch return;
        if (eql(kind, "ask")) return s.question(fields.rest());
        if (eql(kind, "handoff")) {
            for (s.children.items) |child| if (child.pid == pid) return;
            const handoff = @import("../browser/handoff.zig").Notice.parse(fields.rest()) orelse return;
            var buf: [1024]u8 = undefined;
            return s.chunk("agent_message_chunk", std.fmt.bufPrint(&buf, "\n\nYour turn on {s}: take the tab over at {s}\n\n{s}\n\n", .{ handoff.site, handoff.link, @TypeOf(handoff).how }) catch return);
        }
        const a = s.children_arena.allocator();
        if (eql(kind, "start")) {
            for (s.children.items) |child| if (child.pid == pid) return;
            if (s.children.items.len >= 64) return;
            _ = fields.next() orelse return;
            s.rows += 1;
            const child: Child = .{ .pid = pid, .number = s.rows };
            s.children.append(a, child) catch return error.WriteFailed;
            try s.update("tool_call");
            try s.rowId(child.number);
            const title = std.fmt.allocPrint(a, "Subagent: {s}", .{fields.rest()}) catch return error.WriteFailed;
            try json.field(s.w, "title", title);
            try s.w.writeAll(",\"kind\":\"other\",\"status\":\"in_progress\"");
            return s.updated();
        }
        const at = for (s.children.items, 0..) |child, i| {
            if (child.pid == pid) break i;
        } else return;
        const child = &s.children.items[at];
        if (eql(kind, "about")) {
            _ = fields.next() orelse return; // its role
            _ = fields.next() orelse return; // its provider
            child.about = a.dupe(u8, fields.rest()) catch return error.WriteFailed;
        } else if (eql(kind, "tool")) {
            const step = std.mem.trim(u8, fields.rest(), " ");
            if (step.len == 0 or child.steps.items.len + step.len > max_steps) return;
            // A step arrives again and again while its script is written.
            if (std.mem.endsWith(u8, child.steps.items, step)) return;
            const last = if (std.mem.findScalarLast(u8, child.steps.items, '\n')) |n| n + 1 else 0;
            const old = child.steps.items[last..];
            if (old.len > 2 and std.mem.startsWith(u8, step, old[2..])) {
                child.steps.shrinkRetainingCapacity(last);
            } else if (child.steps.items.len > 0) child.steps.append(a, '\n') catch return error.WriteFailed;
            child.steps.print(a, "- {s}", .{step}) catch return error.WriteFailed;
            try s.childRow(child, "in_progress", null);
        } else if (eql(kind, "end")) {
            const ok = eql(fields.next() orelse return, "1");
            const ms = std.fmt.parseInt(u64, fields.next() orelse return, 10) catch return;
            try s.childRow(child, if (ok) "completed" else "failed", ms);
            _ = s.children.orderedRemove(at);
        }
    }

    fn childRow(s: *Server, child: *const Child, status: []const u8, ms: ?u64) Writer.Error!void {
        const a = s.children_arena.allocator();
        var text: std.ArrayList(u8) = .empty;
        if (child.about.len > 0) text.appendSlice(a, child.about) catch return error.WriteFailed;
        if (ms) |n| text.print(a, "{s}{d}.{d}s", .{ if (text.items.len > 0) " · " else "", n / 1000, n % 1000 / 100 }) catch return error.WriteFailed;
        if (child.steps.items.len > 0) text.print(a, "{s}{s}", .{ if (text.items.len > 0) "\n" else "", child.steps.items }) catch return error.WriteFailed;
        try s.update("tool_call_update");
        try s.rowId(child.number);
        try json.field(s.w, "status", status);
        try s.w.writeAll(",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\"");
        try json.field(s.w, "text", text.items);
        try s.w.writeAll("}}]");
        if (eql(status, "failed")) try s.w.writeAll(",\"rawOutput\":{\"message\":\"the subagent failed\"}");
        try s.updated();
    }

    /// A script that's over took its subagents along.
    fn dropChildren(s: *Server) Writer.Error!void {
        for (s.children.items) |*child| try s.childRow(child, "failed", null);
        s.children = .empty;
        _ = s.children_arena.reset(.free_all);
        s.asked_len = 0;
    }

    fn rowId(s: *Server, number: usize) Writer.Error!void {
        try s.w.print(",\"toolCallId\":\"{s}-row-{d}\"", .{ &s.run_id, number });
    }

    /// One changed file. Reads already show in the script.
    fn card(s: *Server, report: change.Report) Writer.Error!void {
        if (report.kind == .read or s.cards >= max_cards) return;
        s.cards += 1;
        s.rows += 1;
        var scratch: std.heap.ArenaAllocator = .init(s.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        // A long write is reported by its ends; the file has the rest.
        const full = s.wholeFile(a, &report) orelse report;
        const path = std.fs.path.resolve(a, &.{ s.store.cwd, report.path }) catch return error.WriteFailed;
        var old: std.ArrayList(u8) = .empty;
        var new: std.ArrayList(u8) = .empty;
        const gap = full.gap();
        var rows = full.iterator();
        var i: usize = 0;
        while (rows.next()) |row| : (i += 1) {
            if (i == gap and full.hidden() > 0) new.print(a, "… {d} more lines\n", .{full.hidden()}) catch return error.WriteFailed;
            if (row[0] == '@') {
                const skip = std.fmt.parseInt(u32, row[1..], 10) catch 0;
                old.print(a, "… {d} unchanged lines\n", .{skip}) catch return error.WriteFailed;
                new.print(a, "… {d} unchanged lines\n", .{skip}) catch return error.WriteFailed;
                continue;
            }
            if (row[0] == ' ') {
                old.print(a, "{s}\n", .{row[1..]}) catch return error.WriteFailed;
                new.print(a, "{s}\n", .{row[1..]}) catch return error.WriteFailed;
                continue;
            }
            const side = if (row[0] == '-') &old else &new;
            side.print(a, "{s}\n", .{row[1..]}) catch return error.WriteFailed;
        }
        if (i == gap and full.hidden() > 0) new.print(a, "… {d} more changed lines\n", .{full.hidden()}) catch return error.WriteFailed;
        const w = s.w;
        try s.update("tool_call");
        try s.rowId(s.rows);
        const verb = if (report.kind == .write) "Write" else "Edit";
        try json.field(w, "title", std.fmt.allocPrint(a, "{s} {s}", .{ verb, report.path }) catch return error.WriteFailed);
        try w.writeAll(",\"kind\":\"edit\",\"status\":\"completed\",\"locations\":[{\"path\":");
        try json.string(w, path);
        try w.print(",\"line\":{d}}}],\"content\":[{{\"type\":\"diff\"", .{report.line});
        try json.field(w, "path", path);
        if (report.kind == .write and report.removed == 0) try w.writeAll(",\"oldText\":null") else try json.field(w, "oldText", old.items);
        try json.field(w, "newText", new.items);
        try w.writeAll("}]");
        try s.updated();
    }

    fn wholeFile(s: *Server, a: Allocator, report: *const change.Report) ?change.Report {
        if (report.kind != .write or report.hidden() == 0) return null;
        const dir = Io.Dir.cwd();
        // Opening a pipe would hang.
        const stat = dir.statFile(s.io, report.path, .{}) catch return null;
        if (stat.kind != .file) return null;
        const text = dir.readFileAlloc(s.io, report.path, a, .limited(change.max_report_file_bytes)) catch return null;
        return report.whole(a, text) catch null;
    }

    /// `m.ask`, as a permission request whose choices are the answers. The
    /// stdin reader passes the reply on; see `answers`.
    fn question(s: *Server, rest: []const u8) Writer.Error!void {
        const q = ask.Shown.parse(rest) orelse return;
        if (q.count == 0) return ask.sendReply(q.path, "error\tthis client can only show choices; ask again with 2 to 6 choices, or ask in your final answer\n");
        if (q.path.len > s.asked.len) return;
        @memcpy(s.asked[0..q.path.len], q.path);
        s.asked_len = q.path.len;
        const id = q.path[ask_dir.len .. q.path.len - "/answer".len];
        const w = s.w;
        try w.print("{{\"jsonrpc\":\"2.0\",\"id\":\"ask-{s}\",\"method\":\"session/request_permission\",\"params\":{{\"sessionId\":", .{id});
        try json.string(w, if (s.store.id) |*own| own else "");
        try w.print(",\"toolCall\":{{\"toolCallId\":\"ask-{s}\"", .{id});
        try json.field(w, "title", q.question);
        try w.writeAll(",\"kind\":\"other\",\"status\":\"pending\",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\"");
        try json.field(w, "text", q.question);
        try w.writeAll("}}]},\"options\":[");
        for (q.options[0..q.count]) |option| {
            var buf: [256]u8 = undefined;
            try w.writeAll("{\"kind\":\"allow_once\"");
            try json.field(w, "optionId", std.fmt.bufPrint(&buf, "choose:{s}", .{option}) catch return);
            try json.field(w, "name", option);
            try w.writeAll("},");
        }
        try w.writeAll("{\"kind\":\"reject_once\",\"optionId\":\"skip\",\"name\":\"Skip\"}]}}\n");
        try w.flush();
    }

    /// The script removes its reply path once it has an answer.
    fn isAsking(ctx: *anyopaque) bool {
        const s: *Server = @ptrCast(@alignCast(ctx));
        if (s.asked_len == 0) return false;
        Io.Dir.cwd().access(s.io, s.asked[0..s.asked_len], .{}) catch {
            s.asked_len = 0;
            return false;
        };
        return true;
    }

    fn onTodo(ctx: *anyopaque) Writer.Error!void {
        const s: *Server = @ptrCast(@alignCast(ctx));
        if (s.store.id == null) return;
        const list = &s.agent.out.tty.todo;
        try s.update("plan");
        try s.w.writeAll(",\"entries\":[");
        for (list.items[0..list.count], 0..) |*item, i| {
            if (i > 0) try s.w.writeByte(',');
            try s.w.writeAll("{\"content\":");
            try json.string(s.w, item.buf[0..item.len]);
            try json.field(s.w, "priority", "medium");
            try json.field(s.w, "status", switch (list.state(i)) {
                .done => "completed",
                .active => "in_progress",
                .ready, .waiting => "pending",
            });
            try s.w.writeByte('}');
        }
        try s.w.writeByte(']');
        try s.updated();
    }

    /// Sends a saved conversation again. History is kept as each protocol
    /// writes it, so this reads all three.
    fn replay(s: *Server, arena: Allocator, history: []const u8) !void {
        if (history.len == 0) return;
        const text = try std.mem.concat(arena, u8, &.{ "[", std.mem.trimStart(u8, history, ","), "]" });
        const items = std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch return;
        for (items.array.items) |item| {
            const kind = str(item, "type") orelse "";
            if (eql(kind, "function_call")) {
                try s.oldCall(arena, str(item, "call_id"), str(item, "name"), str(item, "arguments") orelse "");
                continue;
            }
            if (eql(kind, "function_call_output")) {
                try s.oldResult(arena, str(item, "call_id"), true, try plain(arena, get(item, "output")));
                continue;
            }
            const role = str(item, "role") orelse continue;
            const content = get(item, "content");
            if (eql(role, "tool")) {
                try s.oldResult(arena, str(item, "tool_call_id"), true, try plain(arena, content));
                continue;
            }
            if (eql(role, "user")) {
                const said = asTyped(try plain(arena, content));
                if (said.len > 0) try s.chunk("user_message_chunk", said);
            } else if (eql(role, "assistant")) try s.chunk("agent_message_chunk", try plain(arena, content));
            if (content) |c| if (c == .array) for (c.array.items) |block| {
                const part = str(block, "type") orelse continue;
                if (eql(part, "tool_use")) {
                    const input = try std.json.Stringify.valueAlloc(arena, get(block, "input") orelse Value.null, .{});
                    try s.oldCall(arena, str(block, "id"), str(block, "name"), input);
                } else if (eql(part, "tool_result")) {
                    const failed = if (get(block, "is_error")) |v| v == .bool and v.bool else false;
                    try s.oldResult(arena, str(block, "tool_use_id"), !failed, try plain(arena, get(block, "content")));
                }
            };
            if (get(item, "tool_calls")) |calls| if (calls == .array) for (calls.array.items) |call| {
                const function = get(call, "function") orelse continue;
                try s.oldCall(arena, str(call, "id"), str(function, "name"), str(function, "arguments") orelse "");
            };
        }
    }

    fn oldCall(s: *Server, arena: Allocator, id: ?[]const u8, name: ?[]const u8, arguments: []const u8) !void {
        const script = @import("../tools/script.zig");
        const shown = name orelse "tool";
        const display = script.previewDisplay(arena, shown, arguments, s.agent.harness) catch "";
        try s.toolStart(try std.fmt.allocPrint(arena, "old-{s}", .{id orelse ""}), shown, arguments, display);
    }

    fn oldResult(s: *Server, arena: Allocator, id: ?[]const u8, ok: bool, text: []const u8) !void {
        try s.toolEnd(try std.fmt.allocPrint(arena, "old-{s}", .{id orelse ""}), ok, text);
    }

    // -- Messages ---------------------------------------------------------

    fn update(s: *Server, comptime kind: []const u8) Writer.Error!void {
        try s.w.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":");
        try json.string(s.w, if (s.store.id) |*id| id else "");
        try s.w.writeAll(",\"update\":{\"sessionUpdate\":\"" ++ kind ++ "\"");
    }

    fn updated(s: *Server) Writer.Error!void {
        try s.w.writeAll("}}}\n");
        try s.w.flush();
    }

    fn open(s: *Server, id: Value) !void {
        try s.w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
        try std.json.Stringify.value(id, .{}, s.w);
        try s.w.writeAll(",\"result\":");
    }

    fn close(s: *Server) !void {
        try s.w.writeAll("}\n");
        try s.w.flush();
    }

    fn reply(s: *Server, id: Value, result: []const u8) !void {
        try s.open(id);
        try s.w.writeAll(result);
        try s.close();
    }

    fn fail(s: *Server, id: Value, number: i32, why: []const u8) !void {
        try s.w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
        try std.json.Stringify.value(id, .{}, s.w);
        try s.w.print(",\"error\":{{\"code\":{d}", .{number});
        try json.field(s.w, "message", if (why.len > 0) why else "the request failed");
        try s.w.writeByte('}');
        try s.close();
    }
};

const Offer = struct { command: interactive.Command, about: []const u8, hint: []const u8 = "" };
/// What clients list. Commands about the terminal itself are left out.
const offered = [_]Offer{
    .{ .command = .goal, .about = "Keep working until it's done", .hint = "[--verify] what you want | pause | resume | clear" },
    .{ .command = .autoresearch, .about = "Improve metrics by experiments", .hint = "what to improve | pause | resume | clear" },
    .{ .command = .verify, .about = "Check the last task without fixing it", .hint = "[what to check]" },
    .{ .command = .eval, .about = "Show the goal's checks" },
    .{ .command = .diff, .about = "Show files changed this session" },
    .{ .command = .undo, .about = "Undo the last turn's file changes, after asking" },
    .{ .command = .compact, .about = "Summarize older context to free up space", .hint = "[what to keep | auto]" },
    .{ .command = .shake, .about = "Trim old tool output without a model request" },
    .{ .command = .handoff, .about = "Continue from a short summary", .hint = "[next task]" },
    .{ .command = .new, .about = "Start fresh in this agent, keeping a saved copy" },
    .{ .command = .context, .about = "Show what fills the context window" },
    .{ .command = .usage, .about = "Show plan limits" },
    .{ .command = .model, .about = "Show or switch the model", .hint = "[provider/name]" },
    .{ .command = .thinking, .about = "Show or switch the thinking level", .hint = "[level]" },
    .{ .command = .mode, .about = "Show or switch the inference mode", .hint = "[name | none]" },
    .{ .command = .todo, .about = "Show the task list" },
    .{ .command = .extensions, .about = "List plugins, their tools and commands" },
    .{ .command = .help, .about = "List commands" },
};

fn plainSpans(arena: Allocator, spans: []const tui.Span) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (spans) |span| try out.appendSlice(arena, span.text);
    return out.items;
}

fn parseModels(arena: Allocator, text: []const u8) ![]const Model {
    var found: std.ArrayList(Model) = .empty;
    // The catalog prints its kept copy before the fresh lines, so a model
    // can arrive twice; the first line for it wins, as in the picker.
    var seen: std.StringHashMap(void) = .init(arena);
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '\t');
        const provider = fields.first();
        const name = fields.next() orelse continue;
        if (provider.len == 0 or name.len == 0) continue;
        if (seen.contains(line[0 .. provider.len + 1 + name.len])) continue;
        try seen.put(line[0 .. provider.len + 1 + name.len], {});
        try found.append(arena, .{ .provider = provider, .name = name, .levels = try thinking.decode(arena, fields.next() orelse "") });
    }
    return found.items;
}

/// A saved prompt without what sairen put around it.
fn asTyped(text: []const u8) []const u8 {
    if (compaction.added(text)) return "";
    const end = std.mem.find(u8, text, "\n\n[cinnamon: ") orelse std.mem.find(u8, text, "\n\n[sairen: ") orelse text.len;
    return text[0..end];
}

fn plain(arena: Allocator, content: ?Value) ![]const u8 {
    const value = content orelse return "";
    if (value == .string) return value.string;
    if (value != .array) return "";
    var out: std.ArrayList(u8) = .empty;
    for (value.array.items) |block| {
        const kind = str(block, "type") orelse continue;
        if (eql(kind, "text") or eql(kind, "input_text") or eql(kind, "output_text"))
            try out.appendSlice(arena, str(block, "text") orelse "");
    }
    return out.items;
}

fn get(value: Value, name: []const u8) ?Value {
    return if (value == .object) value.object.get(name) else null;
}

fn str(value: Value, name: []const u8) ?[]const u8 {
    const found = get(value, name) orelse return null;
    return if (found == .string) found.string else null;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "only a real cancel or close stops a turn" {
    const t = std.testing;
    try t.expect(stops("{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"sessionId\":\"a\"}}\n"));
    try t.expect(stops("{\"params\":{\"sessionId\":\"a\"},\"id\":3,\"method\":\"session/close\"}\n"));
    try t.expect(!stops("{\"id\":1,\"method\":\"session/prompt\",\"params\":{\"prompt\":[{\"type\":\"text\",\"text\":\"session/cancel\"}]}}\n"));
    try t.expect(!stops("session/cancel"));
}

test "only an answer to a question is taken from the client" {
    if (platform.is_windows) return error.SkipZigTest; // the server refuses to start there
    const t = std.testing;
    const id = "0123456789abcdef0123456789abcdef";
    try t.expect(answers("{\"id\":\"ask-" ++ id ++ "\",\"result\":{\"outcome\":{\"outcome\":\"cancelled\"}}}"));
    try t.expect(!answers("{\"id\":\"ask-../../etc\",\"result\":{}}"));
    try t.expect(!answers("{\"id\":\"ask-" ++ id ++ "\",\"method\":\"session/prompt\"}"));
    try t.expect(!answers("{\"id\":4,\"result\":{}}"));
}

test "catalog lines keep each model's levels" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const found = try parseModels(state.allocator(), "claude\topus\tlow,high\nnvidia\ta/b\t\nx\ty\t-\nbroken\nclaude\topus\tmax\n");
    try std.testing.expectEqual(3, found.len);
    try std.testing.expectEqual(2, found[0].levels.?.len);
    try std.testing.expectEqualStrings("a/b", found[1].name);
    try std.testing.expect(found[1].levels == null);
    try std.testing.expectEqual(0, found[2].levels.?.len);
}
