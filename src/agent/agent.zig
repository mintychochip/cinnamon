const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const interrupt = @import("../core/interrupt.zig");
const json = @import("../core/json.zig");
const image = @import("../ui/image.zig");
const script = @import("../tools/script.zig");
const goal = @import("goal.zig");
const plan_mod = @import("plan.zig");
const inbox_mod = @import("inbox.zig");
const Inbox = inbox_mod.Inbox;
const plugins_mod = @import("../config/plugins.zig");
const explore = @import("explore.zig");
const tools = @import("../tools/tools.zig");
const Trace = @import("../core/trace.zig");
const Output = @import("../ui/output.zig").Output;
const provider_mod = @import("../provider/provider.zig");
const Context = @import("../core/usage.zig").Context;
const Provider = provider_mod.Provider;
const Reply = provider_mod.Reply;
const Config = @import("../provider/auth.zig").Config;
const modes = @import("../provider/modes.zig");
const thinking = @import("../provider/thinking.zig");
const limits = @import("../provider/limits.zig");
const muse = @import("../provider/muse.zig");

const preamble =
    \\You are mcode, a coding agent working in the user's terminal.
    \\Look at the relevant code before changing it. Prefer m.edit over m.write for existing files. Check your work when a quick check exists.
;
const tail = "\nBe concise. Say what you did and anything that failed.";
const system_prompt = preamble ++ script.prompt ++ tail;
const decision_system_prompt = preamble ++ script.decision_prompt ++ tail;
const edit_system_prompt = preamble ++ script.edit_prompt ++ tail;
const verify_system_prompt = preamble ++ script.verify_prompt ++ tail;
const sread_system_prompt = preamble ++ script.sread_prompt ++ tail;
const scontext_system_prompt = preamble ++ script.scontext_prompt ++ tail;
const sread_tool_system_prompt = preamble ++ script.sread_tool_prompt ++ tail;
const sread_slim_system_prompt = preamble ++ script.sread_slim_prompt ++ tail;
const quant_system_prompt = preamble ++ script.quant_prompt ++ tail;

pub const Agent = struct {
    gpa: Allocator,
    io: Io,
    provider: *Provider,
    out: *Output,
    /// Serialized request without the closing `suffix`. Each conversation
    /// appends to the same system and tool prefix.
    body: Io.Writer.Allocating,
    prefix_len: usize,
    /// Bytes of AGENTS.md inside the system prompt.
    project_len: usize = 0,
    /// The last reported input count and the body size it covered.
    measured: ?struct { tokens: u64, bytes: usize } = null,
    /// Holds one model reply and its tool results.
    scratch: std.heap.ArenaAllocator,
    config: Config,
    depth: u8,
    /// Set by main when tracing is enabled; null costs the loop nothing.
    trace: ?*Trace = null,
    /// Set only when a chat endpoint rejects the optional usage field and
    /// the same request then succeeds without it.
    stream_options_rejected: bool = false,
    /// One notice per mode when the provider serves another tier.
    tier_noticed: bool = false,
    /// Tool-free constrained mode: sends no tool schemas, never executes any
    /// tool calls, and skips AGENTS.md / cwd context when used with a caller
    /// system prompt.
    no_tools: bool = false,
    /// Request JSON-object output on protocols that support it (chat).
    json_object: bool = false,
    /// Optional output token cap (used for structured-JSON parity).
    max_tokens: ?u32 = null,
    /// The cap sent when the user set none. It starts from the provider's
    /// row in limits.zig, then follows what the endpoint cuts off or refuses.
    cap: ?u32 = null,
    /// What `cap` was before a cutoff raised it.
    cap_floor: ?u32 = null,
    /// A level chosen while a turn was running. It waits for the next
    /// one, because a tool loop's history is signed against the
    /// thinking that produced it and several providers won't be
    /// switched under their own reasoning.
    pending_thinking: ?Config = null,
    in_turn: bool = false,
    /// Replaces mcode's built-in system prompt, cwd, and AGENTS.md.
    custom_system: ?[]const u8 = null,
    harness: script.Harness = .a,
    explored: bool = false,
    next_id: usize = 0,
    stats_dir: ?[]const u8,
    stats_id: [16]u8,
    model_requests: usize = 0,
    tool_calls: usize = 0,
    execute_calls: usize = 0,
    search_calls: usize = 0,
    tool_failures: usize = 0,

    images_dir: ?[]const u8 = null,
    muse_sessions: ?[]const u8 = null,
    /// The settings roles, as system prompt text; empty without any.
    roles: []const u8 = "",
    /// How to use a terminal or browser, when this machine has them.
    drivers: []const u8 = "",
    plugins: plugins_mod.Set = .{},
    role: Role = .{},
    system_len: usize = 0,
    /// The reply that ended the last run normally, valid until the next
    /// request; null when the run was interrupted, refused or cut off.
    answer: ?[]const u8 = null,
    /// A goal is set, so a verdict in the answer settles the task list too.
    in_goal: bool = false,
    /// The plan the model offered for this work, if it offered one, and
    /// how this turn is going against it.
    planning: plan_mod.Session = .{},
    /// Where other agents' messages arrive; null when it couldn't be opened.
    inbox: ?*const Inbox = null,
    /// Turns in a row that a message started rather than the user.
    mail_rounds: usize = 0,

    pub const Options = struct {
        harness: script.Harness = .a,
        stats_dir: ?[]const u8 = null,
        trace: ?*Trace = null,
        stream_options_rejected: bool = false,
        no_tools: bool = false,
        json_object: bool = false,
        max_tokens: ?u32 = null,
        /// Replaces mcode's built-in system prompt, cwd, and AGENTS.md.
        system_prompt: ?[]const u8 = null,
        /// Where pasted images live; null leaves their markers as text.
        images_dir: ?[]const u8 = null,
        muse_sessions: ?[]const u8 = null,
        roles: []const u8 = "",
        /// How to use a terminal or browser, when this machine has them.
        drivers: []const u8 = "",
        plugins: plugins_mod.Set = .{},
        role: Role = .{},
        inbox: ?*const Inbox = null,
    };

    /// What a subagent was launched as; the name is empty without a role.
    pub const Role = struct { name: []const u8 = "", prompt: []const u8 = "", model: []const u8 = "" };

    const suffix = "]}";

    pub fn init(gpa: Allocator, io: Io, provider: *Provider, out: *Output, config: Config, depth: u8, options: Options) !Agent {
        var id: [8]u8 = undefined;
        if (options.stats_dir != null) io.random(&id) else id = @splat(0);
        var a: Agent = .{
            .gpa = gpa,
            .io = io,
            .provider = provider,
            .out = out,
            .body = .init(gpa),
            .prefix_len = 0,
            .scratch = .init(gpa),
            .config = config,
            .depth = depth,
            .stats_dir = options.stats_dir,
            .trace = options.trace,
            .stream_options_rejected = options.stream_options_rejected,
            .no_tools = options.no_tools,
            .json_object = options.json_object,
            .max_tokens = options.max_tokens,
            .cap = limits.initial(config.id, config.protocol, config.model),
            .custom_system = options.system_prompt,
            .images_dir = options.images_dir,
            .muse_sessions = options.muse_sessions,
            .roles = options.roles,
            .drivers = options.drivers,
            .plugins = options.plugins,
            .role = options.role,
            .inbox = options.inbox,
            .harness = options.harness,
            .stats_id = std.fmt.bytesToHex(id, .lower),
        };
        errdefer a.deinit();
        try a.writeSystem();
        if (a.max_tokens != null and limits.field(config.id, config.protocol) == null)
            out.warn("{s} doesn't accept an output cap, so --max-tokens has no effect", .{config.id});
        return a;
    }

    /// Switches to another provider and starts an empty conversation, since
    /// the serialized history is specific to one protocol and model.
    pub fn connect(a: *Agent, config: Config) !void {
        try a.provider.configure(config);
        a.config = config;
        a.pending_thinking = null;
        a.cap = limits.initial(config.id, config.protocol, config.model);
        a.cap_floor = null;
        a.tier_noticed = false;
        a.measured = null;
        a.body.writer.end = 0;
        a.next_id = 0;
        a.explored = false;
        a.planning.clear(a.gpa);
        try a.writeSystem();
    }

    /// Moves the session to another model, keeping the conversation. False,
    /// with nothing changed, when the new one couldn't read the history:
    /// each protocol writes its own, and Muse Code keeps its own session.
    pub fn switchModel(a: *Agent, config: Config) !bool {
        if (a.empty()) {
            try a.connect(config);
            return true;
        }
        const muse_moves = (a.usesMuse() or std.mem.eql(u8, config.id, muse.id)) and !std.mem.eql(u8, config.id, a.config.id);
        if (config.protocol != a.config.protocol or muse_moves) return false;
        // Reasoning is signed to whoever produced it. Another provider
        // gets the conversation without it, rather than fields it never
        // sent and may refuse outright.
        const kept = if (std.mem.eql(u8, config.id, a.config.id))
            try a.gpa.dupe(u8, a.history())
        else
            stripReasoning(a.gpa, a.history()) catch try a.gpa.dupe(u8, a.history());
        defer a.gpa.free(kept);
        const next_id = a.next_id;
        try a.connect(config);
        try a.restore(kept, next_id);
        return true;
    }

    /// Puts changed roles in the system prompt. Only between conversations:
    /// rewriting it under one would throw away the provider's cache.
    pub fn setRoles(a: *Agent, roles: []const u8) !bool {
        if (a.body.writer.end != a.prefix_len) return false;
        a.roles = roles;
        a.body.writer.end = 0;
        try a.writeSystem();
        return true;
    }

    /// Same provider and conversation in another inference mode. The body
    /// opens with the model, which a mode may swap for a variant.
    pub fn setMode(a: *Agent, config: Config) !void {
        const w = &a.body.writer;
        if (!std.mem.eql(u8, a.config.model, config.model)) {
            var old: Io.Writer.Allocating = .init(a.gpa);
            defer old.deinit();
            try json.string(&old.writer, a.config.model);
            const from = "{\"model\":".len + old.written().len;
            const rest = try a.gpa.dupe(u8, w.buffered()[from..]);
            defer a.gpa.free(rest);
            const rest_prefix = a.prefix_len - from;
            w.end = "{\"model\":".len;
            try json.string(w, config.model);
            a.prefix_len = w.end + rest_prefix;
            try w.writeAll(rest);
        }
        try a.provider.configure(config);
        a.config = config;
        a.tier_noticed = false;
        // A level waiting for the next turn was chosen against the old
        // mode, and applying it whole would quietly undo this switch.
        if (a.pending_thinking) |*pending| {
            pending.mode = config.mode;
            pending.mode_fields = config.mode_fields;
            pending.mode_expect = config.mode_expect;
            pending.model = config.model;
            pending.base_model = config.base_model;
        }
    }

    /// Same provider, model and conversation at another thinking level.
    /// Idle it applies at once; during a turn it waits for the next one,
    /// and the return says which happened so the composer can say so.
    pub fn setThinking(a: *Agent, config: Config) !bool {
        if (a.in_turn) {
            a.pending_thinking = config;
            return false;
        }
        try a.provider.configure(config);
        a.config = config;
        a.pending_thinking = null;
        return true;
    }

    /// The level the next turn will run at, which is what a footer or a
    /// panel should show while a change is waiting.
    pub fn thinkingLevel(a: *const Agent) thinking.Level {
        return if (a.pending_thinking) |c| c.thinking else a.config.thinking;
    }

    fn writeSystem(a: *Agent) !void {
        defer _ = a.scratch.reset(.free_all);
        const arena = a.scratch.allocator();
        a.project_len = 0;
        const system = if (a.custom_system) |custom| custom else if (a.no_tools) "You are a concise assistant. No tools are available." else sys: {
            const cwd = try std.process.currentPathAlloc(a.io, arena);
            const project: []const u8 = Io.Dir.cwd().readFileAlloc(a.io, "AGENTS.md", arena, .limited(256 * 1024)) catch |err| switch (err) {
                error.FileNotFound => "",
                else => |e| return e,
            };
            a.project_len = project.len;
            const role = if (a.depth == 0) "" else try std.fmt.allocPrint(arena, "\nYou are a subagent at depth {d} of {d}. The prompt is your complete task and there is no user to ask, so finish it with the tools and return a self-contained answer for your parent: what you found or changed, the files involved, and anything that failed.", .{ a.depth, script.max_depth });
            const selected = switch (a.harness) {
                .b => decision_system_prompt,
                .edit => edit_system_prompt,
                .verify => verify_system_prompt,
                .sread => sread_system_prompt,
                .scontext => scontext_system_prompt,
                .sread_tool => sread_tool_system_prompt,
                .sread_slim => sread_slim_system_prompt,
                .quant => quant_system_prompt,
                .a, .explore, .cache, .compact, .web_vector, .web_decide => system_prompt,
            };
            // Muse Code has its own prompt and tools, so mcode's would only
            // describe things it can't call. The transcript is still
            // mcode's, though, and nothing in Muse's prompt knows it draws
            // Mermaid; left alone, it hand-draws the diagram in text.
            const own = !a.usesMuse();
            break :sys try std.mem.concat(arena, u8, &.{
                if (own) selected else "",
                if (own and a.depth == 0 and a.out.mode == .tty) script.ask_prompt else "",
                if (own and a.depth < script.max_depth) a.roles else "",
                if (own) a.drivers else "",
                if (!own and a.inbox != null) inbox_mod.shell_prompt else "",
                if (!own) "\n" ++ script.mermaid_prompt else "",
                if (own) try a.plugins.prompt(arena) else "",
                role,
                if (a.role.prompt.len > 0) "\n\nInstructions the user wrote for your role, " else "",
                if (a.role.prompt.len > 0) a.role.name else "",
                if (a.role.prompt.len > 0) ":\n" else "",
                a.role.prompt,
                if (a.role.prompt.len > 0) "\n" else "",
                "\nWorking directory: ",
                cwd,
                if (project.len > 0) "\n\nProject instructions (AGENTS.md):\n" else "",
                project,
            });
        };
        a.system_len = system.len;
        try a.writePrefix(system);
    }

    /// Rewrites the request prefix with a new system prompt while keeping the
    /// Provider's HTTP/TLS connection pool alive.
    pub fn resetSystem(a: *Agent, system: []const u8) !void {
        a.body.writer.end = 0;
        a.next_id = 0;
        a.explored = false;
        a.project_len = 0;
        a.planning.clear(a.gpa);
        try a.writePrefix(system);
    }

    fn writePrefix(a: *Agent, system: []const u8) !void {
        const w = &a.body.writer;
        try w.writeAll("{\"model\":");
        try json.string(w, a.config.model);
        switch (a.config.protocol) {
            .chat => {
                try w.writeAll(",\"stream\":true");
                if (a.json_object) try w.writeAll(",\"response_format\":{\"type\":\"json_object\"}");
                if (!a.no_tools and !a.usesMuse()) {
                    try w.writeAll(",\"tools\":");
                    try w.writeAll(script.schemasFor(.chat, a.harness));
                }
                try w.writeAll(",\"messages\":[{\"role\":\"system\",\"content\":");
                try json.string(w, system);
                try w.writeByte('}');
            },
            .anthropic => {
                try w.writeAll(",\"stream\":true,\"system\":");
                if (a.config.oauth) {
                    // Claude subscription tokens expect the Claude Code identity first.
                    try w.writeAll("[{\"type\":\"text\",\"text\":\"You are Claude Code, Anthropic's official CLI for Claude.\"},{\"type\":\"text\",\"text\":");
                    try json.string(w, system);
                    try w.writeAll(",\"cache_control\":{\"type\":\"ephemeral\"}}]");
                } else try json.string(w, system);
                if (!a.no_tools) {
                    try w.writeAll(",\"tools\":");
                    try w.writeAll(script.schemasFor(.anthropic, a.harness));
                }
                try w.writeAll(",\"messages\":[");
            },
            .responses => {
                try w.writeAll(",\"store\":false,\"stream\":true");
                if (!a.no_tools) {
                    try w.writeAll(",\"tool_choice\":\"auto\",\"parallel_tool_calls\":true,\"tools\":");
                    try w.writeAll(script.schemasFor(.responses, a.harness));
                }
                try w.writeAll(",\"input\":[{\"type\":\"message\",\"role\":\"developer\",\"content\":[{\"type\":\"input_text\",\"text\":");
                try json.string(w, system);
                try w.writeAll("}]}");
            },
        }
        a.prefix_len = w.end;
    }

    pub fn deinit(a: *Agent) void {
        a.planning.deinit(a.gpa);
        a.body.deinit();
        a.scratch.deinit();
    }

    pub fn newConversation(a: *Agent) void {
        a.body.writer.end = a.prefix_len;
        a.next_id = 0;
        a.explored = false;
        a.planning.clear(a.gpa);
    }

    /// Serialized conversation items after the system and tool prefix.
    pub fn history(a: *Agent) []const u8 {
        return a.body.writer.buffered()[a.prefix_len..];
    }

    /// Puts saved history from the same protocol behind this prefix.
    pub fn restore(a: *Agent, saved: []const u8, next_id: usize) !void {
        a.newConversation();
        if (saved.len == 0) return;
        const w = &a.body.writer;
        // Same rule as `separator`: only an empty array takes a bare item.
        if ((w.buffered()[w.end - 1] == '[') == (saved[0] == ',')) return error.HistoryMismatch;
        try w.writeAll(saved);
        a.next_id = next_id;
        a.explored = true;
    }

    pub fn empty(a: *const Agent) bool {
        return a.body.writer.end == a.prefix_len;
    }

    /// Adds to the conversation without a request; the next prompt carries it.
    pub fn addContext(a: *Agent, text: []const u8) !void {
        try a.message("user", text);
    }

    /// Runs until an answer has neither tool calls nor pending guidance.
    /// History is left in a state the next prompt can follow.
    pub fn run(a: *Agent, prompt: []const u8) !void {
        return a.runTyped(prompt, prompt);
    }

    /// `run`, with images attached only for the markers in `typed`.
    pub fn runTyped(a: *Agent, prompt: []const u8, typed: []const u8) !void {
        if (a.pending_thinking) |config| {
            try a.provider.configure(config);
            a.config = config;
            a.pending_thinking = null;
        }
        a.in_turn = true;
        defer a.in_turn = false;
        a.answer = null;
        a.planning.beginTurn();
        const before_prompt = a.body.writer.end;
        // A planning suggestion judged here, from the prompt alone, so it
        // costs no request. Only the agent with the user gets one: a
        // subagent's task was already scoped by its parent, though it
        // can still plan that task on its own judgment. Muse Code and a
        // caller-written system prompt don't know `m.plan` at all.
        const suggestion: []const u8 = if (a.depth == 0 and !a.no_tools and a.custom_system == null and !a.usesMuse())
            a.planning.suggestionFor(prompt) orelse ""
        else
            "";
        const add_snapshot = a.harness == .explore and !a.explored and !a.usesMuse();
        if (add_snapshot) {
            _ = a.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
            const arena = a.scratch.allocator();
            const snapshot = try explore.snapshot(arena, a.io, Io.Dir.cwd());
            _ = try a.userMessage(try std.mem.concat(arena, u8, &.{ prompt, suggestion, "\n\n", snapshot }), typed);
            a.explored = true;
        } else if (suggestion.len > 0) {
            const joined = try std.mem.concat(a.gpa, u8, &.{ prompt, suggestion });
            defer a.gpa.free(joined);
            _ = try a.userMessage(joined, typed);
        } else _ = try a.userMessage(prompt, if (a.usesMuse()) "" else typed);
        const after_prompt = a.body.writer.end;
        // Steering that brought images, until a request carrying it works.
        var steered: ?struct { from: usize, to: usize } = null;
        var recovering_truncated_calls = false;
        defer a.writeStats();
        if (a.inbox) |box| box.setWorking(true, typed, before_prompt == a.prefix_len) catch |err| a.out.warn("inbox name not updated ({t})", .{err});
        defer if (a.inbox) |box| box.setWorking(false, "", false) catch {};
        // The child process itself owns this lifecycle, so provider
        // failures and nested children report through the same fd 3.
        const child = a.out.mode == .agent;
        const child_started = Io.Clock.awake.now(a.io).nanoseconds;
        var child_ok = false;
        if (child) {
            a.out.emit(.{ .agent_start = .{ .depth = a.depth, .label = prompt } }) catch {};
            var buf: [96]u8 = undefined;
            const system = std.fmt.bufPrint(&buf, "mcode built-in{s}{s}, {d:.1} KB", .{
                if (a.role.prompt.len > 0) " + role prompt" else "",
                if (a.project_len > 0) " + AGENTS.md" else "",
                @as(f64, @floatFromInt(a.system_len)) / 1024,
            }) catch unreachable;
            a.out.agentAbout(a.role.name, a.role.model, system, a.role.prompt);
        }
        defer if (child) a.out.emit(.{ .agent_end = .{
            .depth = a.depth,
            .ok = child_ok,
            .elapsed_ms = @intCast(@max(0, @divTrunc(Io.Clock.awake.now(a.io).nanoseconds - child_started, std.time.ns_per_ms))),
            .label = prompt,
        } }) catch {};

        // Mail that's already waiting rides this turn's first request,
        // rather than starting another turn once this one ends. That covers
        // what the round limit held back, and what a queued task or a goal
        // that only talked left behind.
        _ = a.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const waiting = try a.takeMail(a.scratch.allocator(), false);
        for (waiting) |text| try a.message("user", text);

        if (a.usesMuse()) {
            // Mail can't be read twice, so a Muse turn that fails before
            // doing anything keeps it in the history and resends it.
            try a.runMuse(typed, if (waiting.len > 0) a.body.writer.end else before_prompt);
            child_ok = true;
            return;
        }

        while (true) {
            _ = a.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
            const arena = a.scratch.allocator();
            var reply: Reply = .{};
            a.request(arena, &reply) catch |err| {
                if (err == error.Interrupted) {
                    const note = try std.mem.concat(arena, u8, &.{ reply.text.items, "\n[interrupted by the user]" });
                    try a.message("assistant", note);
                } else if (a.body.writer.end == after_prompt) {
                    // Nothing was done yet, so the prompt can simply be resent.
                    a.body.writer.end = before_prompt;
                    if (add_snapshot) a.explored = false;
                } else if (steered) |s| {
                    // A model that can't take images would refuse every
                    // later request too, so a rejected one can't stay.
                    const status = a.provider.status orelse 0;
                    if (err == error.Provider and status >= 400 and status < 500 and a.body.writer.end == s.to)
                        a.body.writer.end = s.from;
                }
                return err;
            };
            steered = null;
            a.tool_calls += reply.calls.items.len;
            for (reply.calls.items) |*c| {
                if (std.mem.eql(u8, c.name.items, "execute")) a.execute_calls += 1;
                if (std.mem.eql(u8, c.name.items, "search")) a.search_calls += 1;
            }
            try a.assistant(arena, &reply);
            if (reply.truncated) {
                try a.out.emit(.{ .notice = "the reply was cut off at the model's output limit" });
                if (a.max_tokens == null) if (limits.afterCutoff(a.config.id, a.config.protocol, a.config.model, reply.tokens.output)) |cap| {
                    if (a.cap == null or a.cap.? < cap) {
                        a.cap_floor = a.cap;
                        a.cap = cap;
                    }
                };
            }

            if (a.no_tools) {
                if (a.out.mode == .json) try a.out.emit(.{ .usage = .{
                    .model = a.config.model,
                    .input = reply.tokens.input,
                    .output = reply.tokens.output,
                    .total = reply.tokens.total orelse if (reply.tokens.input != null and reply.tokens.output != null)
                        reply.tokens.input.? + reply.tokens.output.?
                    else
                        null,
                } });
                try a.out.emit(.done);
                child_ok = true;
                return;
            }
            // Every recorded call needs a result, or the next request is invalid.
            // Results are gathered first: Anthropic wants them in one message.
            const truncated_calls = reply.truncated and reply.calls.items.len > 0;
            var results: std.ArrayList(tools.Result) = .empty;
            var failed_scripts: usize = 0;
            for (reply.calls.items) |*c| {
                const started: ?Trace.Started = if (a.trace != null) Trace.begin(a.io) else null;
                const span_id = if (a.trace) |t| t.spanId(arena) catch null else null;
                const result: tools.Result = if (interrupt.requested())
                    .{ .ok = false, .text = "[interrupted by the user before it ran]" }
                else if (truncated_calls)
                    .{ .ok = false, .text = "[not run: the reply hit the model's output limit before this tool call finished; retry with a much smaller call and split large changes across separate calls]" }
                else result: {
                    const call = try script.parseFor(arena, c.name.items, c.arguments.items, a.harness);
                    const display = try call.display(arena);
                    var plan_accepted = false;
                    // The plan is read out of the script here, before the
                    // script runs, which is what makes it a plan rather
                    // than a description of work already underway. A
                    // sound one reaches the user and the task list first;
                    // a thin one runs nothing that followed it.
                    if (call.scriptText()) |text| switch (plan_mod.leading(text)) {
                        .none => {},
                        .invalid => |why| {
                            try a.out.emit(.{ .tool_start = .{ .id = c.id.items, .name = c.name.items, .arguments = c.arguments.items, .display = display, .diagram = call.diagram() } });
                            break :result .{ .ok = false, .text = try std.fmt.allocPrint(arena, "error: {s}", .{why}) };
                        },
                        .plan => |plan| {
                            const revision = try a.planning.accept(a.gpa, plan);
                            plan_accepted = true;
                            if (a.planning.current) |*kept| try a.out.emit(.{ .plan = .{ .plan = kept, .revision = revision } });
                        },
                    };
                    try a.out.emit(.{ .tool_start = .{ .id = c.id.items, .name = c.name.items, .arguments = c.arguments.items, .display = display, .diagram = call.diagram() } });
                    break :result try call.run(.{
                        .id = a.config.id,
                        .protocol = a.config.protocol,
                        .base_url = a.config.base_url,
                        .model = a.config.chosenModel(),
                        .mode = a.config.mode,
                        .thinking = a.config.thinking,
                        .depth = a.depth,
                        .agent_id = if (a.inbox) |box| box.id else "",
                        .output = a.out,
                        .trace_run = if (span_id != null) a.trace.?.runId() else null,
                        .trace_parent = span_id,
                        .stream_options_rejected = a.stream_options_rejected,
                        .harness = a.harness,
                        .plugins = a.plugins,
                        .plan_accepted = plan_accepted,
                    }, arena, a.io);
                };
                if (!result.ok) {
                    a.tool_failures += 1;
                    if (!truncated_calls and std.mem.eql(u8, c.name.items, "execute")) failed_scripts += 1;
                }
                // Persistence is observational: a broken state directory gets
                // one warning, and the recorded result still goes to the
                // model untouched.
                if (a.trace) |t| t.record(arena, a.io, started.?, &a.config, a.depth, c, result) catch |err|
                    a.out.warn("tool trace not saved ({t})", .{err});
                try results.append(arena, result);
                try a.out.emit(.{ .tool_end = .{ .id = c.id.items, .name = c.name.items, .ok = result.ok, .output = result.text } });
            }
            // Only the model needs the nudge: the terminal and trace already
            // have the result as it was.
            if (results.items.len != 0 and !interrupt.requested()) {
                const last = &results.items[results.items.len - 1];
                if (try a.out.todoNudge(arena)) |nudge|
                    last.text = try std.mem.concat(arena, u8, &.{ last.text, nudge });
                // Repeated failures suggest planning, or replanning, on
                // a result the model has to read anyway.
                if (failed_scripts > 0) {
                    if (a.planning.noteFailures(failed_scripts)) |nudge|
                        last.text = try std.mem.concat(arena, u8, &.{ last.text, nudge });
                }
            }
            if (results.items.len != 0) try a.toolResults(&reply, results.items);
            if (interrupt.requested()) return error.Interrupted;
            // Send the error results back once, so the model can replace a
            // call that never ran without losing the turn. A second
            // consecutive cutoff means it didn't get smaller, so stop there
            // rather than paying for a blind loop.
            if (truncated_calls and recovering_truncated_calls) {
                try a.out.dropSteering();
                try a.out.emit(.done);
                return;
            }
            recovering_truncated_calls = truncated_calls;

            // Keep every tool result adjacent to its call. Multiple
            // submissions share the next request, even after a final answer.
            const guidance = try a.out.takeSteering();
            const mail = try a.takeMail(arena, results.items.len == 0);
            if (results.items.len == 0 and guidance.len == 0 and mail.len == 0) {
                a.answer = reply.text.items;
                // Before `done`, which prints the list.
                if (a.in_goal and goal.verdict(reply.text.items) == .done) a.out.finishTodo();
                try a.out.emit(.done);
                child_ok = true;
                return;
            }
            for (mail) |letter| try a.message("user", letter);
            const from = a.body.writer.end;
            var images = false;
            for (guidance) |line| {
                if (try a.userMessage(line, line)) images = true;
            }
            if (images) steered = .{ .from = from, .to = a.body.writer.end };
        }
    }

    /// Messages for the next request. After a final answer an interactive
    /// session leaves them for its prompt loop, so that whatever the user
    /// queued goes first; a headless run would exit without reading them.
    fn takeMail(a: *Agent, arena: Allocator, answered: bool) ![]const []const u8 {
        const box = a.inbox orelse return &.{};
        if (answered and (a.out.composer != null or a.mail_rounds >= inbox_mod.max_rounds)) return &.{};
        const messages = try box.receive(arena);
        if (answered and messages.len > 0) a.mail_rounds += 1;
        const texts = try arena.alloc([]const u8, messages.len);
        for (messages, texts, 0..) |m, *text, i| {
            text.* = try m.prompt(arena, a.inboxCommand());
            try a.out.mail(m.sender(), m.text, answered and i == 0);
        }
        return texts;
    }

    /// Muse Code runs its own tools, so it gets the inbox as a shell
    /// command rather than one of mcode's functions.
    pub fn inboxCommand(a: *const Agent) []const u8 {
        return if (a.usesMuse()) inbox_mod.shell_command else "m.inbox";
    }

    fn usesMuse(a: *const Agent) bool {
        return std.mem.eql(u8, a.config.id, muse.id);
    }

    const session_mark = "muse session ";

    const Pasted = struct { bytes: []u8, kind: image.Kind };

    /// The picture behind a marker, or null after a warning when there
    /// isn't one worth sending. A marker is plain text, so one quoted
    /// in code or a pasted transcript can name a file that never existed
    /// here, and a real file can go away before the prompt goes out.
    /// Neither should cost the whole turn.
    fn pastedImage(a: *Agent, dir: []const u8, name: []const u8) !?Pasted {
        const bytes = image.load(a.gpa, a.io, dir, name) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            a.out.warn("image {s} not sent ({t})", .{ name, err });
            return null;
        };
        const kind = image.sniff(bytes) orelse {
            a.gpa.free(bytes);
            a.out.warn("image {s} not sent (not a supported image)", .{name});
            return null;
        };
        return .{ .bytes = bytes, .kind = kind };
    }

    /// Image paths for `muse --image`. Muse refuses the whole turn over
    /// a file it can't read, so only markers that pass the same check
    /// the other providers use go on its command line. It reads the
    /// file itself; loading it here is just the check, and it's cheap
    /// next to the turn a bad path would waste.
    fn museImages(a: *Agent, arena: Allocator, text: []const u8) ![]const []const u8 {
        var images: std.ArrayList([]const u8) = .empty;
        const dir = a.images_dir orelse return images.items;
        var markers: image.Markers = .{ .text = text };
        while (markers.next()) |name| {
            const pasted = (try a.pastedImage(dir, name)) orelse continue;
            a.gpa.free(pasted.bytes);
            try images.append(arena, try std.fs.path.join(arena, &.{ dir, name }));
        }
        return images.items;
    }

    /// A turn for Muse Code, which runs its own tools and remembers its own
    /// conversation. The history here only mirrors it, and holds the session
    /// id so that `/reload` finds the conversation again.
    fn runMuse(a: *Agent, typed: []const u8, rewind: usize) !void {
        a.provider.status = null;
        if (a.no_tools) {
            a.body.writer.end = rewind;
            return a.provider.fail("muse-code always has its own tools, so it can't be used without them; choose another provider, such as muse", .{});
        }
        var start = rewind;
        var shown = typed;
        while (true) {
            // `shown` can point into the last round's arena.
            const text = try a.gpa.dupe(u8, shown);
            defer a.gpa.free(text);
            _ = a.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
            const arena = a.scratch.allocator();
            const images = try a.museImages(arena, text);
            const session, const prompt = try a.unsentMuse(arena);
            a.model_requests += 1;
            if (a.out.composer != null) try a.out.beginRequest();
            var result: muse.Result = .{};
            muse.run(arena, a.io, .{
                .session = session,
                .model = a.config.model,
                .prompt = prompt,
                .images = images,
                .own_group = a.depth == 0,
                .sessions = a.muse_sessions,
                .effort = thinking.museEffort(a.config.thinking),
                .agent_id = if (a.inbox) |box| box.id else "",
            }, a.out, &result) catch |err| switch (err) {
                error.Interrupted => {
                    try a.message("assistant", try std.mem.concat(arena, u8, &.{ result.text.items, "\n[interrupted by the user]" }));
                    return err;
                },
                error.OutOfMemory, error.WriteFailed => |e| return e,
                else => result.failure = try std.fmt.allocPrint(arena, "couldn't run muse ({t})", .{err}),
            };
            a.tool_calls += result.tool_calls;
            if (result.tokens.input != null) if (a.trace) |t| t.recordUsage(arena, a.io, &a.config, result.tokens, null) catch |err|
                a.out.warn("usage not saved ({t})", .{err});
            if (!result.completed) {
                // Without work behind it, the prompt can simply be resent.
                if (result.tool_calls == 0) a.body.writer.end = start else try a.message("assistant", try std.mem.concat(arena, u8, &.{ result.text.items, "\n[stopped by an error]" }));
                return a.provider.fail("{s}", .{result.failure orelse "muse stopped without an answer"});
            }
            try a.message("assistant", result.text.items);
            if (!result.model_used) a.out.warn("muse didn't report using {s}; mcode models muse-code lists its models", .{a.config.model});
            if (a.out.composer != null) {
                try a.out.modelProgress(false, result.tokens.output);
                a.out.modelDone(result.tokens.input);
            }
            // It can't be steered mid-turn, so guidance is the next turn,
            // and waiting mail rides along with it. Without guidance a
            // session leaves mail for its prompt loop, which keeps the
            // draft; a headless run reads it here or not at all.
            const guidance = try a.out.takeSteering();
            const mail = try a.takeMail(arena, guidance.len == 0);
            if (guidance.len == 0 and mail.len == 0) {
                a.answer = result.text.items;
                return a.out.emit(.done);
            }
            start = a.body.writer.end;
            for (mail) |letter| try a.message("user", letter);
            for (guidance) |line| try a.message("user", line);
            if (mail.len > 0) start = a.body.writer.end;
            shown = try std.mem.join(arena, "\n", guidance);
        }
    }

    /// The session and everything the user said that it hasn't seen. A new
    /// session starts with the instructions Muse Code wouldn't know about.
    fn unsentMuse(a: *Agent, arena: Allocator) !struct { []const u8, []const u8 } {
        const body = try std.mem.concat(arena, u8, &.{ a.body.writer.buffered(), suffix });
        const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
        const items = root.object.get("messages").?.array.items;
        var session: ?[]const u8 = null;
        var parts: std.ArrayList([]const u8) = .empty;
        for (items[1..]) |item| {
            const text = item.object.get("content").?.string;
            switch (item.object.get("role").?.string[0]) {
                's' => session = std.mem.cutPrefix(u8, text, session_mark) orelse session,
                'a' => parts.clearRetainingCapacity(),
                else => try parts.append(arena, text),
            }
        }
        if (session == null) {
            session = try arena.dupe(u8, &muse.newSession(a.io));
            try a.message("system", try std.mem.concat(arena, u8, &.{ session_mark, session.? }));
            try parts.insert(arena, 0, std.mem.trim(u8, items[0].object.get("content").?.string, "\n"));
        }
        return .{ session.?, try std.mem.join(arena, "\n\n", parts.items) };
    }

    const RequestTrace = struct {
        agent: *Agent,
        arena: Allocator,
        request: usize,
        attempt: usize = 0,

        fn record(context: *anyopaque, timing: provider_mod.RequestTiming) void {
            const self: *RequestTrace = @ptrCast(@alignCast(context));
            self.attempt += 1;
            const a = self.agent;
            a.trace.?.recordRequest(self.arena, a.io, &a.config, a.depth, self.request, self.attempt, timing) catch |err|
                a.out.warn("request trace not saved ({t})", .{err});
        }
    };

    fn request(a: *Agent, arena: Allocator, reply: *Reply) !void {
        const w = &a.body.writer;
        const end = w.end;
        const inject_cache = a.config.protocol == .anthropic and
            std.mem.endsWith(u8, w.buffered(), "}]}");
        defer {
            w.end = end;
            if (inject_cache) @memcpy(w.buffer[end - 3 .. end], "}]}");
        }
        a.model_requests += 1;
        var request_trace: RequestTrace = .{ .agent = a, .arena = arena, .request = a.model_requests };
        const sink: ?provider_mod.TimingSink = if (a.trace != null)
            .{ .context = &request_trace, .record = RequestTrace.record }
        else
            null;
        // Usage is optional, so it stays out of the cached conversation
        // prefix. Strict chat endpoints can reject unknown fields with a
        // generic 400 or 422; retry that validation failure once without
        // it, rather than maintaining a provider allowlist that custom and
        // local endpoints wouldn't fit anyway.
        var ask_usage = a.config.protocol == .chat and (a.trace != null or a.out.showsStats() or (a.no_tools and a.out.mode == .json)) and !a.stream_options_rejected;
        const asked_usage = ask_usage;
        var cap = a.cap;
        if (inject_cache) {
            w.end = end - 3;
            try w.writeAll(",\"cache_control\":{\"type\":\"ephemeral\"}}]}]");
        } else try w.writeByte(']');
        // Mode and thinking fields and the cap follow the conversation,
        // so changing any of them leaves the cached prefix alone.
        const fields = w.end;
        while (true) {
            w.end = fields;
            if (limits.field(a.config.id, a.config.protocol)) |name| if (a.max_tokens orelse cap) |n|
                try w.print(",\"{t}\":{d}", .{ name, n });
            if (ask_usage) try w.writeAll(",\"stream_options\":{\"include_usage\":true}");
            try w.writeAll(a.config.mode_fields);
            try w.writeAll(a.config.thinking_fields);
            try w.writeByte('}');
            a.provider.stream(arena, w.buffered(), reply, a.out, sink) catch |err| {
                if (err != error.Provider) return err;
                const status = a.provider.status orelse 0;
                // A cap the user chose is never changed behind their back.
                const ours: ?u32 = if (a.max_tokens == null) cap else null;
                if (ours) |n| if (status >= 400 and status < 500 and status != 429 and limits.blames(a.provider.message)) {
                    const next = limits.lower(n, a.cap_floor);
                    // Anthropic can't go without one.
                    if (next == null and a.config.protocol == .anthropic) return err;
                    cap = next;
                    continue;
                };
                const invalid = status == 400 or status == 422;
                if (ask_usage and invalid) {
                    ask_usage = false;
                    continue;
                }
                // A cap can also be refused without being named, or count
                // toward a request size limit.
                if (ours != null and ours != a.cap_floor and a.config.protocol != .anthropic and (invalid or status == 413)) {
                    cap = a.cap_floor;
                    continue;
                }
                return err;
            };
            break;
        }
        // Only a request that worked teaches anything: a context-length 400
        // fails every way and shouldn't change the rest of the session.
        if (asked_usage and !ask_usage) a.stream_options_rejected = true;
        if (cap != a.cap) {
            a.cap = cap;
            a.cap_floor = null;
        }
        if (a.config.mode_expect) |wanted| if (reply.tier) |served| if (!a.tier_noticed and !modes.matches(wanted, served)) {
            a.tier_noticed = true;
            a.out.warn("asked for {t} mode, but the provider reported {s}", .{ a.config.mode, served });
        };
        if (reply.tokens.input) |n| if (n > 0) {
            a.measured = .{ .tokens = n, .bytes = end };
            a.out.contextUsed(n +| (reply.tokens.output orelse 0));
        };
        if (a.trace) |t| t.recordUsage(arena, a.io, &a.config, reply.tokens, reply.tier) catch |err|
            a.out.warn("usage not saved ({t})", .{err});
    }

    /// Opt-in experiment counts, one file per agent process. This isn't a
    /// second trace format: no prompts or output, only enough for a runner
    /// to include child agents instead of guessing from tool traces.
    fn writeStats(a: *Agent) void {
        const dir = a.stats_dir orelse return;
        if (dir.len == 0) return;
        Io.Dir.cwd().createDirPath(a.io, dir) catch return;
        const path = std.fmt.allocPrint(a.gpa, "{s}/{s}.json", .{ dir, a.stats_id }) catch return;
        defer a.gpa.free(path);
        const body = std.fmt.allocPrint(a.gpa, "{{\"depth\":{d},\"model_requests\":{d},\"tool_calls\":{d},\"execute_calls\":{d},\"search_calls\":{d},\"tool_failures\":{d}}}\n", .{ a.depth, a.model_requests, a.tool_calls, a.execute_calls, a.search_calls, a.tool_failures }) catch return;
        defer a.gpa.free(body);
        Io.Dir.cwd().writeFile(a.io, .{ .sub_path = path, .data = body }) catch {};
    }

    /// The conversation's size in tokens, cheap enough for the composer's
    /// footer: the last reported input count scaled by how the body has
    /// grown since, or four bytes per token until a count arrives.
    /// `contextUse` splits the same total by source, but parsing the
    /// request back for a number that redraws isn't worth it.
    pub fn contextTokens(a: *const Agent) u64 {
        if (a.measured) |m| {
            const scale = @as(f64, @floatFromInt(m.tokens)) / @as(f64, @floatFromInt(m.bytes));
            return @intFromFloat(@round(scale * @as(f64, @floatFromInt(a.body.writer.end))));
        }
        return (@as(u64, @intCast(a.body.writer.end)) + 3) / 4;
    }

    /// Sizes the conversation by source. It reads the serialized request
    /// back only when asked, so turns carry no bookkeeping for it.
    pub fn contextUse(a: *Agent, arena: Allocator) !Context {
        var c: Context = .{};
        const body = try std.mem.concat(arena, u8, &.{ a.body.writer.buffered(), suffix });
        const root = (try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{ .duplicate_field_behavior = .use_last })).object;
        if (root.get("tools")) |v| c.add(.tools, try jsonLen(arena, v));
        if (root.get("system")) |v| try addContent(arena, &c, .system, v);
        const items = root.get("messages") orelse root.get("input").?;
        for (items.array.items) |item| {
            const o = item.object;
            if (o.get("role")) |role| {
                const part: Context.Part = switch (role.string[0]) {
                    's', 'd' => .system,
                    't' => .results,
                    'a' => .assistant,
                    else => .user,
                };
                if (o.get("content")) |v| try addContent(arena, &c, part, v);
                // Reasoning the provider wanted back is context too,
                // and at max it can be most of it.
                for ([_][]const u8{ "reasoning_content", "reasoning", "reasoning_details" }) |name|
                    if (o.get(name)) |v| c.add(.assistant, try jsonLen(arena, v));
                if (o.get("tool_calls")) |calls| for (calls.array.items) |call| {
                    const f = call.object.get("function").?.object;
                    c.add(.calls, f.get("name").?.string.len + f.get("arguments").?.string.len);
                };
            } else if (o.get("output")) |v| {
                c.add(.results, v.string.len);
            } else if (o.get("type")) |t| if (t == .string and std.mem.eql(u8, t.string, "reasoning")) {
                c.add(.assistant, try jsonLen(arena, item));
            } else c.add(.calls, o.get("name").?.string.len + o.get("arguments").?.string.len) else c.add(.calls, o.get("name").?.string.len + o.get("arguments").?.string.len);
        }
        // AGENTS.md travels inside the system prompt; show it apart.
        const system = &c.bytes[@backingInt(Context.Part.system)];
        const project = @min(a.project_len, system.*);
        system.* -= project;
        c.add(.project, project);
        if (a.measured != null) c.tokens = a.contextTokens();
        return c;
    }

    fn addContent(arena: Allocator, c: *Context, part: Context.Part, value: std.json.Value) !void {
        switch (value) {
            .string => |s| c.add(part, s.len),
            .array => |blocks| for (blocks.items) |block| {
                const o = block.object;
                if (o.get("text")) |v| if (v == .string) c.add(part, v.string.len);
                if (o.get("thinking")) |v| switch (v) {
                    .string => |s| c.add(part, s.len),
                    .array => try addContent(arena, c, part, v),
                    else => {},
                };
                if (o.get("signature")) |v| if (v == .string) c.add(part, v.string.len);
                if (o.get("data")) |v| if (v == .string and o.get("type") != null) c.add(part, v.string.len);
                if (o.get("content")) |v| if (v == .string) c.add(.results, v.string.len);
                if (o.get("input")) |v| c.add(.calls, o.get("name").?.string.len + try jsonLen(arena, v));
            },
            else => {}, // A chat turn with only tool calls has null content.
        }
    }

    fn jsonLen(arena: Allocator, value: std.json.Value) !usize {
        var out: Io.Writer.Allocating = .init(arena);
        try std.json.Stringify.value(value, .{}, &out.writer);
        return out.written().len;
    }

    /// Comma between history items, based on what the buffer ends with, so
    /// rolling the buffer back never desynchronizes a counter.
    fn separator(a: *Agent) !void {
        const w = &a.body.writer;
        if (w.buffered()[w.end - 1] != '[') try w.writeByte(',');
    }

    fn message(a: *Agent, comptime role: []const u8, content: []const u8) !void {
        const w = &a.body.writer;
        const text = if (content.len > 0) content else "[no response]";
        try a.separator();
        switch (a.config.protocol) {
            .chat => {
                try w.writeAll("{\"role\":\"" ++ role ++ "\",\"content\":");
                try json.string(w, text);
                try w.writeByte('}');
            },
            .anthropic => {
                if (comptime std.mem.eql(u8, role, "user")) {
                    try w.writeAll("{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":");
                    try json.string(w, text);
                    try w.writeAll("}]}");
                    return;
                }
                try w.writeAll("{\"role\":\"" ++ role ++ "\",\"content\":");
                try json.string(w, text);
                try w.writeByte('}');
            },
            .responses => {
                const kind = if (comptime std.mem.eql(u8, role, "assistant")) "output_text" else "input_text";
                try w.writeAll("{\"type\":\"message\",\"role\":\"" ++ role ++ "\",\"content\":[{\"type\":\"" ++ kind ++ "\",\"text\":");
                try json.string(w, text);
                try w.writeAll("}]}");
            },
        }
    }

    /// A user message with the images `typed` marks, ahead of the text so
    /// the item still ends in a text block for the cache breakpoint. Only
    /// what the user typed is searched, not context added around it. True
    /// when an image went in.
    fn userMessage(a: *Agent, content: []const u8, typed: []const u8) !bool {
        const w = &a.body.writer;
        const start = w.end;
        errdefer w.end = start;
        var attached = false;
        if (a.images_dir) |dir| {
            var markers: image.Markers = .{ .text = typed };
            while (markers.next()) |name| {
                const pasted = (try a.pastedImage(dir, name)) orelse continue;
                defer a.gpa.free(pasted.bytes);
                const bytes = pasted.bytes;
                const kind = pasted.kind;
                if (attached) {
                    try w.writeByte(',');
                } else {
                    try a.separator();
                    try w.writeAll(if (a.config.protocol == .responses) "{\"type\":\"message\",\"role\":\"user\",\"content\":[" else "{\"role\":\"user\",\"content\":[");
                }
                attached = true;
                switch (a.config.protocol) {
                    .chat => try w.print("{{\"type\":\"image_url\",\"image_url\":{{\"url\":\"data:{s};base64,", .{kind.mime()}),
                    .anthropic => try w.print("{{\"type\":\"image\",\"source\":{{\"type\":\"base64\",\"media_type\":\"{s}\",\"data\":\"", .{kind.mime()}),
                    .responses => try w.print("{{\"type\":\"input_image\",\"image_url\":\"data:{s};base64,", .{kind.mime()}),
                }
                try std.base64.standard.Encoder.encodeWriter(w, bytes);
                try w.writeAll(if (a.config.protocol == .responses) "\"}" else "\"}}");
            }
        }
        if (!attached) {
            try a.message("user", content);
            return false;
        }
        try w.writeAll(if (a.config.protocol == .responses) ",{\"type\":\"input_text\",\"text\":" else ",{\"type\":\"text\",\"text\":");
        try json.string(w, content);
        try w.writeAll("}]}");
        return true;
    }

    /// The reply in the history, reasoning included where the provider
    /// wants it back. That includes turns without tool calls: DeepSeek
    /// refuses a later tool request whose earlier turns lost theirs.
    fn assistant(a: *Agent, arena: Allocator, reply: *Reply) !void {
        const carried = switch (a.config.protocol) {
            .chat => thinking.replay(a.config.id) != .none and
                (reply.reasoning.items.len > 0 or reply.reasoning_details.items.len > 0),
            .anthropic, .responses => for (reply.segments.items) |seg| {
                if (seg.kind == .thinking or seg.kind == .redacted or seg.kind == .reasoning) break true;
            } else false,
        };
        if (reply.calls.items.len == 0 and !carried) return a.message("assistant", reply.text.items);
        const w = &a.body.writer;
        for (reply.calls.items) |*c| if (c.id.items.len == 0) {
            try c.id.print(arena, "call_{d}", .{a.next_id});
            a.next_id += 1;
        };
        switch (a.config.protocol) {
            .chat => {
                try a.separator();
                try w.writeAll("{\"role\":\"assistant\",\"content\":");
                const replay = thinking.replay(a.config.id);
                if (replay == .chunks and reply.reasoning.items.len > 0) {
                    // Mistral wants the whole content list back, thinking
                    // chunk first, rather than a field beside it.
                    try w.writeAll("[{\"type\":\"thinking\",\"thinking\":[{\"type\":\"text\",\"text\":");
                    try json.string(w, reply.reasoning.items);
                    try w.writeAll("}]}");
                    if (reply.text.items.len > 0) {
                        try w.writeAll(",{\"type\":\"text\",\"text\":");
                        try json.string(w, reply.text.items);
                        try w.writeByte('}');
                    }
                    try w.writeByte(']');
                } else if (reply.text.items.len > 0)
                    try json.string(w, reply.text.items)
                else if (reply.calls.items.len > 0)
                    try w.writeAll("null")
                else
                    try json.string(w, "[no response]");
                if (replay == .details and reply.reasoning_details.items.len > 0) {
                    try w.writeAll(",\"reasoning_details\":[");
                    for (reply.reasoning_details.items, 0..) |*detail, i| {
                        if (i > 0) try w.writeByte(',');
                        try w.writeAll("{\"type\":");
                        try json.string(w, if (detail.kind.len > 0) detail.kind else "reasoning.text");
                        if (detail.id) |v| {
                            try w.writeAll(",\"id\":");
                            try json.string(w, v);
                        }
                        if (detail.format) |v| {
                            try w.writeAll(",\"format\":");
                            try json.string(w, v);
                        }
                        if (detail.index) |n| try w.print(",\"index\":{d}", .{n});
                        for ([_][]const u8{ "text", "summary", "data" }, [_][]const u8{ detail.text.items, detail.summary.items, detail.data.items }) |name, value| {
                            if (value.len == 0) continue;
                            try w.print(",\"{s}\":", .{name});
                            try json.string(w, value);
                        }
                        if (detail.signature) |v| {
                            try w.writeAll(",\"signature\":");
                            try json.string(w, v);
                        }
                        try w.writeByte('}');
                    }
                    try w.writeByte(']');
                }
                // Gateways that sign their details don't need the plain
                // text beside them; Novita and Venice send both in their
                // own examples, so both go back there.
                const plain = replay == .text or
                    (replay == .details and (reply.reasoning_details.items.len == 0 or
                        std.mem.eql(u8, a.config.id, "novita") or std.mem.eql(u8, a.config.id, "venice")));
                if (plain and reply.reasoning.items.len > 0) {
                    try w.print(",\"{s}\":", .{reply.reasoning_key});
                    try json.string(w, reply.reasoning.items);
                }
                if (reply.calls.items.len > 0) {
                    try w.writeAll(",\"tool_calls\":[");
                    for (reply.calls.items, 0..) |*c, i| {
                        if (i > 0) try w.writeByte(',');
                        try w.writeAll("{\"type\":\"function\",\"id\":");
                        try json.string(w, c.id.items);
                        try w.writeAll(",\"function\":{\"name\":");
                        try json.string(w, c.name.items);
                        try w.writeAll(",\"arguments\":");
                        try json.string(w, try safeArguments(arena, c.arguments.items));
                        try w.writeByte('}');
                        // Gemini's thought signature, exactly where it came.
                        if (c.extra.len > 0) {
                            try w.writeAll(",\"extra_content\":");
                            try w.writeAll(c.extra);
                        }
                        try w.writeByte('}');
                    }
                    try w.writeByte(']');
                }
                try w.writeByte('}');
            },
            .anthropic => {
                try a.separator();
                try w.writeAll("{\"role\":\"assistant\",\"content\":[");
                var first = true;
                const open = struct {
                    fn block(writer: *Io.Writer, state: *bool) !void {
                        if (!state.*) try writer.writeByte(',');
                        state.* = false;
                    }
                }.block;
                // The whole array, in order, signatures and all. A
                // thinking block whose text is empty is complete rather
                // than missing, and one without a signature can't go
                // back at all, so only that one is left out.
                if (reply.segments.items.len > 0) {
                    for (reply.segments.items) |*seg| switch (seg.kind) {
                        .thinking => {
                            if (seg.signature.items.len == 0) continue;
                            try open(w, &first);
                            try w.writeAll("{\"type\":\"thinking\",\"thinking\":");
                            try json.string(w, seg.text.items);
                            try w.writeAll(",\"signature\":");
                            try json.string(w, seg.signature.items);
                            try w.writeByte('}');
                        },
                        .redacted => {
                            if (seg.text.items.len == 0) continue;
                            try open(w, &first);
                            try w.writeAll("{\"type\":\"redacted_thinking\",\"data\":");
                            try json.string(w, seg.text.items);
                            try w.writeByte('}');
                        },
                        .text => {
                            if (seg.text.items.len == 0) continue;
                            try open(w, &first);
                            try w.writeAll("{\"type\":\"text\",\"text\":");
                            try json.string(w, seg.text.items);
                            try w.writeByte('}');
                        },
                        .call => {
                            if (!seg.started) continue;
                            const c = &reply.calls.items[seg.call];
                            try open(w, &first);
                            try w.writeAll("{\"type\":\"tool_use\",\"id\":");
                            try json.string(w, c.id.items);
                            try w.writeAll(",\"name\":");
                            try json.string(w, c.name.items);
                            try w.writeAll(",\"input\":");
                            try w.writeAll(try safeArguments(arena, c.arguments.items));
                            try w.writeByte('}');
                        },
                        .reasoning => {},
                    };
                } else {
                    // A reply assembled by hand, in tests, has no blocks.
                    if (reply.text.items.len > 0) {
                        try open(w, &first);
                        try w.writeAll("{\"type\":\"text\",\"text\":");
                        try json.string(w, reply.text.items);
                        try w.writeByte('}');
                    }
                    for (reply.calls.items) |*c| {
                        try open(w, &first);
                        try w.writeAll("{\"type\":\"tool_use\",\"id\":");
                        try json.string(w, c.id.items);
                        try w.writeAll(",\"name\":");
                        try json.string(w, c.name.items);
                        try w.writeAll(",\"input\":");
                        try w.writeAll(try safeArguments(arena, c.arguments.items));
                        try w.writeByte('}');
                    }
                }
                if (first) try w.writeAll("{\"type\":\"text\",\"text\":\"[no response]\"}");
                try w.writeAll("]}");
            },
            .responses => {
                // Items in the order they arrived, reasoning included:
                // with store:false the encrypted item is the only copy,
                // and a call without the reasoning that led to it makes
                // the model start that step again.
                var wrote = false;
                if (reply.segments.items.len > 0) {
                    for (reply.segments.items) |*seg| switch (seg.kind) {
                        .reasoning => {
                            if (seg.text.items.len == 0) continue;
                            try a.separator();
                            try w.writeAll(seg.text.items);
                            wrote = true;
                        },
                        .text => {
                            if (seg.text.items.len == 0) continue;
                            try a.message("assistant", seg.text.items);
                            wrote = true;
                        },
                        .call => {
                            if (!seg.started) continue;
                            const c = &reply.calls.items[seg.call];
                            try a.separator();
                            try w.writeAll("{\"type\":\"function_call\",\"call_id\":");
                            try json.string(w, c.id.items);
                            try w.writeAll(",\"name\":");
                            try json.string(w, c.name.items);
                            try w.writeAll(",\"arguments\":");
                            try json.string(w, try safeArguments(arena, c.arguments.items));
                            try w.writeByte('}');
                            wrote = true;
                        },
                        .thinking, .redacted => {},
                    };
                } else {
                    if (reply.text.items.len > 0) {
                        try a.message("assistant", reply.text.items);
                        wrote = true;
                    }
                    for (reply.calls.items) |*c| {
                        try a.separator();
                        try w.writeAll("{\"type\":\"function_call\",\"call_id\":");
                        try json.string(w, c.id.items);
                        try w.writeAll(",\"name\":");
                        try json.string(w, c.name.items);
                        try w.writeAll(",\"arguments\":");
                        try json.string(w, try safeArguments(arena, c.arguments.items));
                        try w.writeByte('}');
                        wrote = true;
                    }
                }
                if (!wrote) try a.message("assistant", reply.text.items);
            },
        }
    }

    fn toolResults(a: *Agent, reply: *Reply, results: []const tools.Result) !void {
        const w = &a.body.writer;
        switch (a.config.protocol) {
            .chat => for (reply.calls.items, results) |*c, result| {
                try a.separator();
                try w.writeAll("{\"role\":\"tool\",\"tool_call_id\":");
                try json.string(w, c.id.items);
                try w.writeAll(",\"content\":");
                try json.string(w, result.text);
                try w.writeByte('}');
            },
            .anthropic => {
                try a.separator();
                try w.writeAll("{\"role\":\"user\",\"content\":[");
                for (reply.calls.items, results, 0..) |*c, result, i| {
                    if (i > 0) try w.writeByte(',');
                    try w.writeAll("{\"type\":\"tool_result\",\"tool_use_id\":");
                    try json.string(w, c.id.items);
                    try w.print(",\"is_error\":{},\"content\":", .{!result.ok});
                    try json.string(w, result.text);
                    try w.writeByte('}');
                }
                try w.writeAll("]}");
            },
            .responses => for (reply.calls.items, results) |*c, result| {
                try a.separator();
                try w.writeAll("{\"type\":\"function_call_output\",\"call_id\":");
                try json.string(w, c.id.items);
                try w.writeAll(",\"output\":");
                try json.string(w, result.text);
                try w.writeByte('}');
            },
        }
    }
};

/// Servers parse arguments again, so malformed JSON must not go back.
/// The history without anything only its producer could read: signed
/// thinking blocks, encrypted reasoning items, reasoning fields and
/// thought signatures. Text and tool calls stay, with Mistral's chunk
/// list flattened back into the answer it carried.
fn stripReasoning(gpa: Allocator, history: []const u8) ![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const comma = history.len > 0 and history[0] == ',';
    const items_text = if (comma) history[1..] else history;
    if (items_text.len == 0) return gpa.dupe(u8, history);
    const wrapped = try std.mem.concat(arena, u8, &.{ "[", items_text, "]" });
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, wrapped, .{ .duplicate_field_behavior = .use_last });
    var kept: std.ArrayList(std.json.Value) = .empty;
    for (root.array.items) |item| {
        if (item != .object) {
            try kept.append(arena, item);
            continue;
        }
        var object = item.object;
        if (object.get("type")) |t| if (t == .string and std.mem.eql(u8, t.string, "reasoning")) continue;
        for ([_][]const u8{ "reasoning_content", "reasoning", "reasoning_details" }) |name| _ = object.orderedRemove(name);
        if (object.get("tool_calls")) |calls| if (calls == .array) for (calls.array.items) |*call| {
            if (call.* == .object) _ = call.object.orderedRemove("extra_content");
        };
        if (object.get("content")) |content| if (content == .array) {
            var blocks: std.ArrayList(std.json.Value) = .empty;
            var thinking_chunks = false;
            var text: std.ArrayList(u8) = .empty;
            for (content.array.items) |block| {
                if (block != .object) {
                    try blocks.append(arena, block);
                    continue;
                }
                const kind = if (block.object.get("type")) |t| if (t == .string) t.string else "" else "";
                if (std.mem.eql(u8, kind, "thinking") or std.mem.eql(u8, kind, "redacted_thinking")) {
                    thinking_chunks = thinking_chunks or block.object.get("thinking") != null and block.object.get("thinking").? == .array;
                    continue;
                }
                if (std.mem.eql(u8, kind, "text")) if (block.object.get("text")) |t| if (t == .string) try text.appendSlice(arena, t.string);
                try blocks.append(arena, block);
            }
            if (thinking_chunks) {
                // It was a Mistral content list, not an Anthropic one.
                if (text.items.len > 0)
                    try object.put(arena, "content", .{ .string = text.items })
                else
                    try object.put(arena, "content", .null);
            } else if (blocks.items.len == 0 and object.get("role") != null) {
                var one: std.json.ObjectMap = .empty;
                try one.put(arena, "type", .{ .string = "text" });
                try one.put(arena, "text", .{ .string = "[no response]" });
                try blocks.append(arena, .{ .object = one });
                var array: std.json.Array = .init(arena);
                try array.appendSlice(blocks.items);
                try object.put(arena, "content", .{ .array = array });
            } else {
                var array: std.json.Array = .init(arena);
                try array.appendSlice(blocks.items);
                try object.put(arena, "content", .{ .array = array });
            }
        };
        try kept.append(arena, .{ .object = object });
    }
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    for (kept.items, 0..) |item, i| {
        if (i > 0 or comma) try out.writer.writeByte(',');
        try std.json.Stringify.value(item, .{}, &out.writer);
    }
    return out.toOwnedSlice();
}

fn safeArguments(arena: Allocator, arguments: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, arguments, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] != '{') return "{}";
    return if (try std.json.validate(arena, trimmed)) trimmed else "{}";
}

test "default Anthropic arm emits valid JSON with bounded cache_control breakpoints" {
    const testing = std.testing;
    var sink_buf: [64]u8 = undefined;
    var sink: Io.Writer.Discarding = .init(&sink_buf);
    var out: Output = .{ .mode = .text, .out = &sink.writer, .err = &sink.writer, .allocator = testing.allocator };
    var dummy_provider: Provider = undefined;

    const oauth_cfg: Config = .{
        .id = "claude",
        .model = "claude-sonnet-5-6",
        .endpoint = "https://api.anthropic.com/v1/messages",
        .models_url = "https://api.anthropic.com/v1/models",
        .base_url = "https://api.anthropic.com",
        .protocol = .anthropic,
        .oauth = true,
        .headers = &.{},
        .user_agent = "mcode-test",
    };

    var a_agent = try Agent.init(testing.allocator, testing.io, &dummy_provider, &out, oauth_cfg, 0, .{ .harness = .a });
    defer a_agent.deinit();
    try a_agent.message("user", "hello");
    const w = &a_agent.body.writer;
    const end = w.end;
    try testing.expect(std.mem.endsWith(u8, w.buffered(), "}]}"));
    w.end = end - 3;
    try w.writeAll(",\"cache_control\":{\"type\":\"ephemeral\"}}]}]}");
    try testing.expect(try std.json.validate(testing.allocator, w.buffered()));
    // Count cache_control occurrences: system + last tool + rolling user block = 3 (<= 4 Anthropic limit).
    var count: usize = 0;
    var pos: usize = 0;
    while (std.mem.findPos(u8, w.buffered(), pos, "\"cache_control\"")) |at| {
        count += 1;
        pos = at + 1;
    }
    try testing.expectEqual(@as(usize, 3), count);
    // Restoring buffer leaves exact original suffix.
    w.end = end;
    @memcpy(w.buffer[end - 3 .. end], "}]}");
    try testing.expect(std.mem.endsWith(u8, w.buffered(), "}]}"));

    // Non-OAuth API key keeps system as a plain string while still caching tools + rolling turn.
    var api_cfg = oauth_cfg;
    api_cfg.oauth = false;
    var api_agent = try Agent.init(testing.allocator, testing.io, &dummy_provider, &out, api_cfg, 0, .{ .harness = .a });
    defer api_agent.deinit();
    try api_agent.message("user", "hello");
    const aw = &api_agent.body.writer;
    const aend = aw.end;
    aw.end = aend - 3;
    try aw.writeAll(",\"cache_control\":{\"type\":\"ephemeral\"}}]}]}");
    try testing.expect(try std.json.validate(testing.allocator, aw.buffered()));
    try testing.expect(std.mem.find(u8, aw.buffered(), "\"system\":\"") != null);
}

test "context attributes content to its source in every protocol" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sink_buf: [64]u8 = undefined;
    var sink: Io.Writer.Discarding = .init(&sink_buf);
    var out: Output = .{ .mode = .text, .out = &sink.writer, .err = &sink.writer, .allocator = testing.allocator };
    var dummy_provider: Provider = undefined;
    for ([_]@FieldType(Config, "protocol"){ .chat, .anthropic, .responses }) |protocol| {
        for ([_]bool{ false, true }) |oauth| {
            var a = try Agent.init(testing.allocator, testing.io, &dummy_provider, &out, .{
                .id = "test",
                .model = "mock",
                .endpoint = "",
                .models_url = "",
                .base_url = "",
                .protocol = protocol,
                .oauth = oauth,
                .headers = &.{},
                .user_agent = "test",
            }, 0, .{});
            defer a.deinit();
            const fresh = try a.contextUse(arena);
            try testing.expectEqual(@as(?u64, null), fresh.tokens);
            for (fresh.bytes[3..]) |n| try testing.expectEqual(@as(u64, 0), n);
            try testing.expectEqual(@as(u64, a.project_len), fresh.bytes[1]);

            try a.message("user", "hello\n");
            for ([_][]const u8{ "", "ok" }) |text| {
                var reply: Reply = .{};
                try reply.text.appendSlice(arena, text);
                try reply.calls.append(arena, .{});
                try reply.calls.items[0].name.appendSlice(arena, "execute");
                try reply.calls.items[0].arguments.appendSlice(arena, "{\"script\":\"ls\"}");
                try a.assistant(arena, &reply);
                try a.toolResults(&reply, &.{.{ .ok = true, .text = "a\nb" }});
            }
            try a.message("assistant", "done");
            a.measured = .{ .tokens = 500, .bytes = a.body.writer.end };
            const c = try a.contextUse(arena);
            try testing.expectEqualSlices(u64, fresh.bytes[0..3], c.bytes[0..3]);
            try testing.expectEqualSlices(u64, &.{ 6, 6, 44, 6 }, c.bytes[3..]);
            try testing.expectEqual(@as(?u64, 500), c.tokens);
        }
    }
}

test "pasted images go out ahead of the text in every protocol" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const name = "0123456789abcdef.png";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "\x89PNG\r\n\x1a\n" });
    const dir = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var sink_buf: [64]u8 = undefined;
    var sink: Io.Writer.Discarding = .init(&sink_buf);
    var out: Output = .{ .mode = .text, .out = &sink.writer, .err = &sink.writer, .allocator = testing.allocator };
    var dummy_provider: Provider = undefined;
    for ([_]@FieldType(Config, "protocol"){ .chat, .anthropic, .responses }, [_][]const u8{
        "{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,iVBORw0KGgo=\"}},{\"type\":\"text\",",
        "{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"iVBORw0KGgo=\"}},{\"type\":\"text\",",
        "{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,iVBORw0KGgo=\"},{\"type\":\"input_text\",",
    }) |protocol, wanted| {
        var a = try Agent.init(testing.allocator, testing.io, &dummy_provider, &out, .{
            .id = "test",
            .model = "mock",
            .endpoint = "",
            .models_url = "",
            .base_url = "",
            .protocol = protocol,
            .oauth = false,
            .headers = &.{},
            .user_agent = "test",
        }, 0, .{ .images_dir = dir });
        defer a.deinit();
        const text = "look [Image " ++ name ++ "]";
        try testing.expect(try a.userMessage(text, text));
        try testing.expect(std.mem.find(u8, a.history(), wanted) != null);
        try testing.expect(std.mem.endsWith(u8, a.history(), "}]}"));
        const c = try a.contextUse(arena);
        try testing.expectEqual(@as(u64, text.len), c.bytes[3]);
        // Context around the prompt can't pull an image in.
        try testing.expect(!try a.userMessage(text, "look"));
    }
}

test "muse only gets pasted images that can be read" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const real = "1111111111111111.png";
    const corrupt = "2222222222222222.png";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = real, .data = "\x89PNG\r\n\x1a\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = corrupt, .data = "not a picture" });
    const dir = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var written: Io.Writer.Allocating = .init(arena);
    var out: Output = .{ .mode = .text, .out = &written.writer, .err = &written.writer, .allocator = testing.allocator };
    var dummy_provider: Provider = undefined;
    var a = try Agent.init(testing.allocator, testing.io, &dummy_provider, &out, .{
        .id = "test",
        .model = "mock",
        .endpoint = "",
        .models_url = "",
        .base_url = "",
        .protocol = .chat,
        .oauth = false,
        .headers = &.{},
        .user_agent = "test",
    }, 0, .{ .images_dir = dir });
    defer a.deinit();
    // The missing one is the marker this module's own docs use as an
    // example, quoted back in a pasted transcript. Real markers keep
    // their order and their repeats; the rest warn and drop out, the
    // way they already did for every other provider.
    const images = try a.museImages(arena, "see [Image 0123456789abcdef.png] [Image " ++ real ++
        "] [Image " ++ corrupt ++ "] [Image " ++ real ++ "]");
    const path = try std.fs.path.join(arena, &.{ dir, real });
    try testing.expectEqual(2, images.len);
    for (images) |given| try testing.expectEqualStrings(path, given);
    try testing.expect(std.mem.find(u8, written.written(), "image 0123456789abcdef.png not sent (FileNotFound)") != null);
    try testing.expect(std.mem.find(u8, written.written(), "image " ++ corrupt ++ " not sent (not a supported image)") != null);
}

test "switching models keeps a conversation the new one can read" {
    const testing = std.testing;
    var sink_buf: [64]u8 = undefined;
    var sink: Io.Writer.Discarding = .init(&sink_buf);
    var out: Output = .{ .mode = .text, .out = &sink.writer, .err = &sink.writer, .allocator = testing.allocator };
    var provider: Provider = undefined;
    var config: Config = .{
        .id = "test",
        .model = "one",
        .endpoint = "http://localhost/v1/chat/completions",
        .models_url = "",
        .base_url = "",
        .protocol = .chat,
        .oauth = false,
        .headers = &.{},
        .user_agent = "test",
    };
    var a = try Agent.init(testing.allocator, testing.io, &provider, &out, config, 0, .{});
    defer a.deinit();
    try a.message("user", "remember me");
    config.model = "two";
    try testing.expect(try a.switchModel(config));
    try testing.expect(std.mem.startsWith(u8, a.body.writer.buffered(), "{\"model\":\"two\""));
    try testing.expect(std.mem.find(u8, a.history(), "remember me") != null);
    config.protocol = .anthropic;
    config.model = "three";
    try testing.expect(!try a.switchModel(config));
    try testing.expectEqualStrings("two", a.config.model);
    a.newConversation();
    try testing.expect(try a.switchModel(config));
    try testing.expectEqualStrings("three", a.config.model);
}

test "reasoning goes back in each provider's form, and leaves with its provider" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sink_buf: [64]u8 = undefined;
    var sink: Io.Writer.Discarding = .init(&sink_buf);
    var out: Output = .{ .mode = .text, .out = &sink.writer, .err = &sink.writer, .allocator = arena };
    var provider: Provider = undefined;

    // Anthropic: the whole content array, in order, with the empty
    // signed thinking that used to be dropped on the floor.
    var config: Config = .{
        .id = "claude",
        .model = "claude-opus-5-6",
        .endpoint = "http://localhost/v1/messages",
        .models_url = "",
        .base_url = "",
        .protocol = .anthropic,
        .oauth = false,
        .headers = &.{},
        .user_agent = "test",
        .thinking = .xhigh,
    };
    var a = try Agent.init(testing.allocator, testing.io, &provider, &out, config, 0, .{});
    defer a.deinit();
    try a.message("user", "go");
    var reply: Reply = .{};
    try reply.segments.append(arena, .{ .kind = .thinking });
    try reply.segments.items[0].signature.appendSlice(arena, "sig-1");
    try reply.segments.append(arena, .{ .kind = .text });
    try reply.segments.items[1].text.appendSlice(arena, "looking");
    try reply.text.appendSlice(arena, "looking");
    try reply.calls.append(arena, .{});
    try reply.calls.items[0].id.appendSlice(arena, "call-1");
    try reply.calls.items[0].name.appendSlice(arena, "execute");
    try reply.calls.items[0].arguments.appendSlice(arena, "{}");
    try reply.segments.append(arena, .{ .kind = .call, .started = true });
    try a.assistant(arena, &reply);
    const held = a.history();
    try testing.expect(std.mem.find(u8, held, "{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"sig-1\"}") != null);
    try testing.expect(std.mem.find(u8, held, "sig-1").? < std.mem.find(u8, held, "looking").?);
    try testing.expect(std.mem.find(u8, held, "looking").? < std.mem.find(u8, held, "tool_use").?);
    _ = try a.contextUse(arena);

    // Another provider gets the conversation without it.
    config.id = "custom";
    config.model = "other";
    try testing.expect(try a.switchModel(config));
    try testing.expect(std.mem.find(u8, a.history(), "sig-1") == null);
    try testing.expect(std.mem.find(u8, a.history(), "looking") != null);
    try testing.expect(std.mem.find(u8, a.history(), "tool_use") != null);

    // Chat: DeepSeek wants reasoning_content even on a turn that called
    // nothing, OpenAI documents no way to carry it, and Gemini signs
    // the call itself.
    var chat = config;
    chat.protocol = .chat;
    chat.id = "deepseek";
    chat.model = "deepseek-flash";
    var b = try Agent.init(testing.allocator, testing.io, &provider, &out, chat, 0, .{});
    defer b.deinit();
    try b.message("user", "go");
    var plain: Reply = .{};
    try plain.reasoning.appendSlice(arena, "because");
    try plain.text.appendSlice(arena, "done");
    try b.assistant(arena, &plain);
    try testing.expect(std.mem.find(u8, b.history(), "\"reasoning_content\":\"because\"") != null);
    b.config.id = "openai";
    var again: Reply = .{};
    try again.reasoning.appendSlice(arena, "secret");
    try again.text.appendSlice(arena, "done");
    try b.assistant(arena, &again);
    try testing.expect(std.mem.find(u8, b.history(), "secret") == null);

    // Responses: the encrypted item returns beside the call it led to.
    var responses = config;
    responses.protocol = .responses;
    responses.id = "chatgpt";
    responses.model = "gpt-5.6-sol";
    var c = try Agent.init(testing.allocator, testing.io, &provider, &out, responses, 0, .{});
    defer c.deinit();
    try c.message("user", "go");
    var items: Reply = .{};
    try items.segments.append(arena, .{ .kind = .reasoning });
    try items.segments.items[0].text.appendSlice(arena, "{\"type\":\"reasoning\",\"id\":\"rs_1\",\"encrypted_content\":\"blob\"}");
    try items.calls.append(arena, .{});
    try items.calls.items[0].id.appendSlice(arena, "call-1");
    try items.calls.items[0].name.appendSlice(arena, "execute");
    try items.calls.items[0].arguments.appendSlice(arena, "{}");
    try items.segments.append(arena, .{ .kind = .call, .started = true });
    try c.assistant(arena, &items);
    try testing.expect(std.mem.find(u8, c.history(), "encrypted_content") != null);
    try testing.expect(std.mem.find(u8, c.history(), "blob").? < std.mem.find(u8, c.history(), "function_call").?);
    _ = try c.contextUse(arena);
}

test "a muse agent learns the transcript draws mermaid" {
    const testing = std.testing;
    var sink_buf: [64]u8 = undefined;
    var sink: Io.Writer.Discarding = .init(&sink_buf);
    var out: Output = .{ .mode = .text, .out = &sink.writer, .err = &sink.writer, .allocator = testing.allocator };
    var dummy_provider: Provider = undefined;
    // Muse Code skips mcode's prompt, and its own tells it to draw with
    // text characters. Without this piece it hand-draws the architecture
    // in a text fence, which is exactly what the user kept seeing.
    var a = try Agent.init(testing.allocator, testing.io, &dummy_provider, &out, .{
        .id = muse.id,
        .model = "mock",
        .endpoint = "",
        .models_url = "",
        .base_url = "",
        .protocol = .chat,
        .oauth = false,
        .headers = &.{},
        .user_agent = "test",
    }, 0, .{});
    defer a.deinit();
    const system = a.body.writer.buffered();
    try testing.expect(std.mem.find(u8, system, "```mmd works too") != null);
    try testing.expect(std.mem.find(u8, system, "Don't hand-draw") != null);
    // Not the rest of mcode's prompt: those tools aren't Muse's to call.
    try testing.expect(std.mem.find(u8, system, "execute's optional mmd") == null);
    try testing.expect(std.mem.find(u8, system, "m.parallel") == null);
}
