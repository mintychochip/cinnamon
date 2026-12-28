const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const interrupt = @import("interrupt.zig");
const json = @import("json.zig");
const script = @import("script.zig");
const explore = @import("explore.zig");
const tools = @import("tools.zig");
const Trace = @import("trace.zig");
const Output = @import("output.zig").Output;
const provider_mod = @import("provider.zig");
const Provider = provider_mod.Provider;
const Reply = provider_mod.Reply;
const Config = @import("auth.zig").Config;

const preamble =
    \\You are mcode, a coding agent working in the user's terminal.
    \\Look at the relevant code before changing it. Prefer m.edit over m.write for existing files. Check your work when a quick check exists.
;
const tail = "\nBe concise. Say what you did and anything that failed.";
const system_prompt = preamble ++ script.prompt ++ tail;
const decision_system_prompt = preamble ++ script.decision_prompt ++ tail;
const edit_system_prompt = preamble ++ script.edit_prompt ++ tail;
const verify_system_prompt = preamble ++ script.verify_prompt ++ tail;

pub const Agent = struct {
    gpa: Allocator,
    io: Io,
    provider: *Provider,
    out: *Output,
    /// Serialized request without the closing `suffix`. Each conversation
    /// appends to the same system and tool prefix.
    body: Io.Writer.Allocating,
    prefix_len: usize,
    /// Holds one model reply and its tool results.
    scratch: std.heap.ArenaAllocator,
    config: Config,
    depth: u8,
    /// Set by main when tracing is enabled; null costs the loop nothing.
    trace: ?*Trace = null,
    /// Set only when a chat endpoint rejects the optional usage field and
    /// the same request then succeeds without it.
    stream_options_rejected: bool = false,
    /// Tool-free constrained mode: sends no tool schemas, never executes any
    /// tool calls, and skips AGENTS.md / cwd context when used with a caller
    /// system prompt.
    no_tools: bool = false,
    /// Request JSON-object output on protocols that support it (chat).
    json_object: bool = false,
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

    pub const Options = struct {
        harness: script.Harness = .a,
        stats_dir: ?[]const u8 = null,
        trace: ?*Trace = null,
        stream_options_rejected: bool = false,
        no_tools: bool = false,
        json_object: bool = false,
        /// Replaces mcode's built-in system prompt, cwd, and AGENTS.md.
        system_prompt: ?[]const u8 = null,
    };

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
            .harness = options.harness,
            .stats_id = std.fmt.bytesToHex(id, .lower),
        };
        errdefer a.deinit();
        const arena = a.scratch.allocator();
        const system = if (options.system_prompt) |custom| custom else if (options.no_tools) "You are a concise assistant. No tools are available." else sys: {
            const cwd = try std.process.currentPathAlloc(io, arena);
            const project: []const u8 = Io.Dir.cwd().readFileAlloc(io, "AGENTS.md", arena, .limited(256 * 1024)) catch |err| switch (err) {
                error.FileNotFound => "",
                else => |e| return e,
            };
            const role = if (depth == 0) "" else try std.fmt.allocPrint(arena, "\nYou are a subagent at depth {d} of {d}. The prompt is your complete task and there is no user to ask, so finish it with the tools and return a self-contained answer for your parent: what you found or changed, the files involved, and anything that failed.", .{ depth, script.max_depth });
            const selected = switch (options.harness) {
                .b => decision_system_prompt,
                .edit => edit_system_prompt,
                .verify => verify_system_prompt,
                .a, .explore => system_prompt,
            };
            break :sys try std.mem.concat(arena, u8, &.{
                selected,                                                               role,    "\nWorking directory: ", cwd,
                if (project.len > 0) "\n\nProject instructions (AGENTS.md):\n" else "", project,
            });
        };
        try a.writePrefix(system);
        _ = a.scratch.reset(.free_all);
        return a;
    }

    /// Rewrites the request prefix with a new system prompt while keeping the
    /// Provider's HTTP/TLS connection pool alive.
    pub fn resetSystem(a: *Agent, system: []const u8) !void {
        a.body.writer.end = 0;
        a.next_id = 0;
        a.explored = false;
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
                if (!a.no_tools) {
                    try w.writeAll(",\"tools\":");
                    try w.writeAll(script.schemas(.chat));
                }
                try w.writeAll(",\"messages\":[{\"role\":\"system\",\"content\":");
                try json.string(w, system);
                try w.writeByte('}');
            },
            .anthropic => {
                try w.writeAll(",\"max_tokens\":16384,\"stream\":true,\"system\":");
                if (a.config.oauth) {
                    // Claude subscription tokens expect the Claude Code identity first.
                    try w.writeAll("[{\"type\":\"text\",\"text\":\"You are Claude Code, Anthropic's official CLI for Claude.\"},{\"type\":\"text\",\"text\":");
                    try json.string(w, system);
                    try w.writeAll("}]");
                } else try json.string(w, system);
                if (!a.no_tools) {
                    try w.writeAll(",\"tools\":");
                    try w.writeAll(script.schemas(.anthropic));
                }
                try w.writeAll(",\"messages\":[");
            },
            .responses => {
                try w.writeAll(",\"store\":false,\"stream\":true");
                if (!a.no_tools) {
                    try w.writeAll(",\"tool_choice\":\"auto\",\"parallel_tool_calls\":true,\"tools\":");
                    try w.writeAll(script.schemas(.responses));
                }
                try w.writeAll(",\"input\":[{\"type\":\"message\",\"role\":\"developer\",\"content\":[{\"type\":\"input_text\",\"text\":");
                try json.string(w, system);
                try w.writeAll("}]}");
            },
        }
        a.prefix_len = w.end;
    }

    pub fn deinit(a: *Agent) void {
        a.body.deinit();
        a.scratch.deinit();
    }

    pub fn newConversation(a: *Agent) void {
        a.body.writer.end = a.prefix_len;
        a.next_id = 0;
        a.explored = false;
    }

    /// Runs until an answer has neither tool calls nor pending guidance.
    /// History is left in a state the next prompt can follow.
    pub fn run(a: *Agent, prompt: []const u8) !void {
        const before_prompt = a.body.writer.end;
        const add_snapshot = a.harness == .explore and !a.explored;
        if (add_snapshot) {
            _ = a.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
            const arena = a.scratch.allocator();
            const snapshot = try explore.snapshot(arena, a.io, Io.Dir.cwd());
            try a.message("user", try std.mem.concat(arena, u8, &.{ prompt, "\n\n", snapshot }));
            a.explored = true;
        } else try a.message("user", prompt);
        const after_prompt = a.body.writer.end;
        defer a.writeStats();
        // The child process itself owns this lifecycle, so provider
        // failures and nested children report through the same fd 3.
        const child = a.out.mode == .agent;
        const child_started = Io.Clock.awake.now(a.io).nanoseconds;
        var child_ok = false;
        if (child) a.out.emit(.{ .agent_start = .{ .depth = a.depth, .label = prompt } }) catch {};
        defer if (child) a.out.emit(.{ .agent_end = .{
            .depth = a.depth,
            .ok = child_ok,
            .elapsed_ms = @intCast(@max(0, @divTrunc(Io.Clock.awake.now(a.io).nanoseconds - child_started, std.time.ns_per_ms))),
            .label = prompt,
        } }) catch {};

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
                }
                return err;
            };
            a.tool_calls += reply.calls.items.len;
            for (reply.calls.items) |*c| {
                if (std.mem.eql(u8, c.name.items, "execute")) a.execute_calls += 1;
                if (std.mem.eql(u8, c.name.items, "search")) a.search_calls += 1;
            }
            try a.assistant(arena, &reply);
            if (reply.truncated) try a.out.emit(.{ .notice = "the reply was cut off at the model's output limit" });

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
            var results: std.ArrayList(tools.Result) = .empty;
            for (reply.calls.items) |*c| {
                const started: ?Trace.Started = if (a.trace != null) Trace.begin(a.io) else null;
                const span_id = if (a.trace) |t| t.spanId(arena) catch null else null;
                const result: tools.Result = if (interrupt.requested())
                    .{ .ok = false, .text = "[interrupted by the user before it ran]" }
                else result: {
                    const call = try script.parse(arena, c.name.items, c.arguments.items);
                    try a.out.emit(.{ .tool_start = .{ .id = c.id.items, .name = c.name.items, .arguments = c.arguments.items, .display = try call.display(arena), .diagram = call.diagram() } });
                    break :result try call.run(.{
                        .id = a.config.id,
                        .protocol = a.config.protocol,
                        .base_url = a.config.base_url,
                        .model = a.config.model,
                        .depth = a.depth,
                        .output = a.out,
                        .trace_run = if (span_id != null) a.trace.?.runId() else null,
                        .trace_parent = span_id,
                        .stream_options_rejected = a.stream_options_rejected,
                        .harness = a.harness,
                    }, arena, a.io);
                };
                if (!result.ok) a.tool_failures += 1;
                // Persistence is observational: a broken state directory gets
                // one warning, and the recorded result still goes to the
                // model untouched.
                if (a.trace) |t| t.record(arena, a.io, started.?, &a.config, a.depth, c, result) catch |err|
                    a.out.warn("tool trace not saved ({t})", .{err});
                try results.append(arena, result);
                try a.out.emit(.{ .tool_end = .{ .id = c.id.items, .name = c.name.items, .ok = result.ok, .output = result.text } });
            }
            if (results.items.len != 0) try a.toolResults(&reply, results.items);
            if (interrupt.requested()) return error.Interrupted;

            // Keep every tool result adjacent to its call. Multiple
            // submissions share the next request, even after a final answer.
            const guidance = try a.out.takeSteering();
            if (results.items.len == 0 and guidance.len == 0) {
                try a.out.emit(.done);
                child_ok = true;
                return;
            }
            for (guidance) |line| try a.message("user", line);
        }
    }

    fn request(a: *Agent, arena: Allocator, reply: *Reply) !void {
        const w = &a.body.writer;
        const end = w.end;
        defer w.end = end;
        a.model_requests += 1;
        // Usage is optional, so it stays out of the cached conversation
        // prefix. Strict chat endpoints can reject unknown fields with a
        // generic 400 or 422; retry that validation failure once without
        // it, rather than maintaining a provider allowlist that custom and
        // local endpoints wouldn't fit anyway.
        const ask_usage = a.config.protocol == .chat and (a.trace != null or (a.no_tools and a.out.mode == .json)) and !a.stream_options_rejected;
        try w.writeAll(if (ask_usage) "],\"stream_options\":{\"include_usage\":true}}" else suffix);
        a.provider.stream(arena, w.buffered(), reply, a.out) catch |err| {
            const status = a.provider.status orelse 0;
            if (!ask_usage or err != error.Provider or (status != 400 and status != 422)) return err;
            w.end = end;
            try w.writeAll(suffix);
            try a.provider.stream(arena, w.buffered(), reply, a.out);
            // A context-length 400 fails both ways and shouldn't disable
            // usage for the rest of an interactive session.
            a.stream_options_rejected = true;
        };
        if (a.trace) |t| t.recordUsage(arena, a.io, &a.config, reply.tokens) catch |err|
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
            .chat, .anthropic => {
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

    fn assistant(a: *Agent, arena: Allocator, reply: *Reply) !void {
        if (reply.calls.items.len == 0) return a.message("assistant", reply.text.items);
        const w = &a.body.writer;
        for (reply.calls.items) |*c| if (c.id.items.len == 0) {
            try c.id.print(arena, "call_{d}", .{a.next_id});
            a.next_id += 1;
        };
        switch (a.config.protocol) {
            .chat => {
                try a.separator();
                try w.writeAll("{\"role\":\"assistant\",\"content\":");
                if (reply.text.items.len > 0) try json.string(w, reply.text.items) else try w.writeAll("null");
                try w.writeAll(",\"tool_calls\":[");
                for (reply.calls.items, 0..) |*c, i| {
                    if (i > 0) try w.writeByte(',');
                    try w.writeAll("{\"type\":\"function\",\"id\":");
                    try json.string(w, c.id.items);
                    try w.writeAll(",\"function\":{\"name\":");
                    try json.string(w, c.name.items);
                    try w.writeAll(",\"arguments\":");
                    try json.string(w, try safeArguments(arena, c.arguments.items));
                    try w.writeAll("}}");
                }
                try w.writeAll("]}");
            },
            .anthropic => {
                try a.separator();
                try w.writeAll("{\"role\":\"assistant\",\"content\":[");
                var first = true;
                if (reply.text.items.len > 0) {
                    first = false;
                    try w.writeAll("{\"type\":\"text\",\"text\":");
                    try json.string(w, reply.text.items);
                    try w.writeByte('}');
                }
                for (reply.calls.items) |*c| {
                    if (!first) try w.writeByte(',');
                    first = false;
                    try w.writeAll("{\"type\":\"tool_use\",\"id\":");
                    try json.string(w, c.id.items);
                    try w.writeAll(",\"name\":");
                    try json.string(w, c.name.items);
                    try w.writeAll(",\"input\":");
                    try w.writeAll(try safeArguments(arena, c.arguments.items));
                    try w.writeByte('}');
                }
                try w.writeAll("]}");
            },
            .responses => {
                if (reply.text.items.len > 0) try a.message("assistant", reply.text.items);
                for (reply.calls.items) |*c| {
                    try a.separator();
                    try w.writeAll("{\"type\":\"function_call\",\"call_id\":");
                    try json.string(w, c.id.items);
                    try w.writeAll(",\"name\":");
                    try json.string(w, c.name.items);
                    try w.writeAll(",\"arguments\":");
                    try json.string(w, try safeArguments(arena, c.arguments.items));
                    try w.writeByte('}');
                }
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
fn safeArguments(arena: Allocator, arguments: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, arguments, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] != '{') return "{}";
    return if (try std.json.validate(arena, trimmed)) trimmed else "{}";
}
