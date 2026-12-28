const std = @import("std");
const Io = std.Io;
const auth = @import("auth.zig");
const interrupt = @import("interrupt.zig");
const login = @import("login.zig");
const provider_mod = @import("provider.zig");
const script = @import("script.zig");
const Trace = @import("trace.zig");
const usage_mod = @import("usage.zig");
const settings_mod = @import("settings.zig");
const Settings = settings_mod.Settings;
const Agent = @import("agent.zig").Agent;
const Output = @import("output.zig").Output;
const session = @import("interactive.zig");

const usage =
    \\usage: mcode [options] [prompt...]
    \\       mcode login [provider] [--manual] [--model NAME]
    \\       mcode login <provider> --api-key - | --api-key-env VAR
    \\       mcode logout <provider> | providers | models [provider]
    \\       mcode usage [--json]
    \\       mcode settings [list] | get <key> | set <key> <value> | unset <key>
    \\
    \\Opens an interactive session, or answers one prompt and exits when -p or
    \\--json is given or when stdin or stdout is not a terminal.
    \\
    \\  -p, --print            answer on stdout, tool activity on stderr
    \\      --json             one JSON event per line on stdout
    \\      --no-tools         disable all tools and AGENTS.md context (single turn)
    \\      --system-file PATH replace the system prompt from PATH (implies --no-tools)
    \\      --json-object      request JSON object output where supported
    \\      --serve            persistent headless JSONL mode on stdin/stdout (implies --no-tools --json)
    \\      --provider ID      claude, chatgpt, copilot, groq, … (mcode providers)
    \\  -m, --model NAME       model to use (MCODE_MODEL)
    \\      --base-url URL     custom endpoint (MCODE_BASE_URL, key in MCODE_API_KEY)
    \\      --protocol P       chat, anthropic or responses, for a custom endpoint
    \\  -V, --version          show version and exit
    \\  -h, --help             show this help
    \\
    \\Run mcode providers for sign-in methods and key variables. Claude,
    \\ChatGPT, Copilot and OpenRouter support account sign-in. Hosted providers
    \\have default models. For local servers, choose a model; keys are optional.
    \\Signing in makes a provider the default. mcode settings saves provider,
    \\model, custom endpoint, protocol, and tracing defaults; flags and
    \\environment variables win for one run, and credentials aren't settings.
    \\mcode usage reports provider-reported token counts recorded locally; it
    \\doesn't show a provider's remaining quota. MCODE_TRACE=0 or trace off
    \\in settings turns recording off.
    \\
    \\Commands the model runs are not sandboxed and are not confirmed.
    \\
    \\exit status: 0 done, 1 failed, 2 usage, 130 interrupted
    \\
;

const version_string = "mcode 0.0.1\n";

const Options = struct {
    print: bool = false,
    json: bool = false,
    /// Spawned by m.agent: one task in, the final answer out.
    agent: bool = false,
    no_tools: bool = false,
    json_object: bool = false,
    serve: bool = false,
    system_file: ?[]const u8 = null,
    version: bool = false,
    help: bool = false,
    choice: auth.Auth.Choice = .{},
    prompt: []const u8 = "",
};

const commands = [_][]const u8{ "login", "logout", "providers", "models" };

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    var out_buf: [4096]u8 = undefined;
    var err_buf: [512]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &out_buf);
    var stderr = Io.File.stderr().writerStreaming(io, &err_buf);
    const out = &stdout.interface;
    const err = &stderr.interface;

    // The experiment arm travels in the environment, so tool workers and
    // child agents can't drift into the other arm halfway through a run.
    const harness_name = init.environ_map.get("MCODE_HARNESS") orelse "a";
    const harness = std.meta.stringToEnum(script.Harness, harness_name) orelse
        return usageError(err, "MCODE_HARNESS must be a, b, explore, edit, or verify, not {s}", .{harness_name});

    var args = init.minimal.args.iterate();
    _ = args.skip();
    const first = args.next();
    // A script's m.read and friends, before auth gets a chance to slow them down.
    if (first) |word| if (eql(word, "--mcode-tool")) {
        var rest: std.ArrayList([]const u8) = .empty;
        while (args.next()) |arg| try rest.append(arena, arg);
        return script.worker(arena, io, out, err, rest.items, harness);
    };

    // Usage is a local report. It shouldn't load credentials or read stdin.
    if (first) |word| if (eql(word, "usage")) {
        var as_json = false;
        while (args.next()) |arg| {
            if (eql(arg, "--json")) as_json = true else return usageError(err, "unexpected argument {s}", .{arg});
        }
        const path = Trace.statePath(arena, init.environ_map, "usage") catch |e| switch (e) {
            error.NoStateDirectory => {
                try err.writeAll("mcode: no state directory; set HOME or an absolute XDG_STATE_HOME\n");
                try err.flush();
                return 1;
            },
            else => return e,
        };
        return usage_mod.run(init.gpa, arena, io, out, err, path, if (as_json) .json else .text);
    };

    // Settings are local too, and they have to stay reachable when the
    // credential file is the thing that's broken.
    var saved = try Settings.init(arena, io, init.environ_map);
    if (first) |word| if (eql(word, "settings")) {
        var rest: std.ArrayList([]const u8) = .empty;
        while (args.next()) |arg| try rest.append(arena, arg);
        return settings_mod.run(&saved, rest.items, out, err);
    };

    var a = auth.Auth.init(init.gpa, arena, io, init.environ_map) catch |e| switch (e) {
        error.InvalidAuthFile => {
            try err.writeAll("mcode: the credential file isn't valid JSON; fix or remove it\n");
            try err.flush();
            return 1;
        },
        else => return e,
    };
    defer a.deinit();

    if (first) |word| for (commands) |command| if (eql(word, command)) {
        var ui: login.Ui = .{ .out = out, .err = err, .io = io, .arena = arena };
        const options = parseLogin(&args, err) catch |e| switch (e) {
            error.Usage => return 2,
            else => return e,
        };
        // Login and logout update the saved selection too, so a broken
        // defaults file surfaces before an OAuth flow starts.
        if (!try loadSettings(&saved, err)) return 1;
        return login.run(&a, &ui, command, options, &saved) catch |e| switch (e) {
            error.Auth => {
                try err.print("mcode: {s}\n", .{a.message});
                try err.flush();
                return 1;
            },
            else => return e,
        };
    };

    const options = parseArgs(arena, first, &args, err) catch |e| switch (e) {
        error.Usage => return 2,
        else => return e,
    };
    if (options.version) {
        try out.writeAll(version_string);
        try out.flush();
        return 0;
    }
    if (options.help) {
        try out.writeAll(usage);
        try out.flush();
        return 0;
    }
    if (!try loadSettings(&saved, err)) return 1;

    const stdin_tty = try Io.File.stdin().isTty(io);
    const interactive = !options.print and !options.json and !options.agent and !options.no_tools and !options.serve and stdin_tty and try Io.File.stdout().isTty(io);
    var system_prompt: ?[]const u8 = null;
    if (options.system_file) |sf| {
        system_prompt = Io.Dir.cwd().readFileAlloc(io, sf, arena, .limited(1024 * 1024)) catch |e| {
            try err.print("mcode: cannot read system file {s}: {t}\n", .{ sf, e });
            try err.flush();
            return 1;
        };
    }
    var prompt = options.prompt;
    if (!interactive and !options.serve) {
        if (!stdin_tty) {
            var in_buf: [4096]u8 = undefined;
            var stdin = Io.File.stdin().readerStreaming(io, &in_buf);
            const piped = try stdin.interface.allocRemaining(arena, .limited(16 * 1024 * 1024));
            const separator = if (prompt.len > 0 and piped.len > 0) "\n\n" else "";
            prompt = try std.mem.concat(arena, u8, &.{ prompt, separator, piped });
        }
        if (std.mem.trim(u8, prompt, " \t\r\n").len == 0) return usageError(err, "no prompt given", .{});
    }

    const config = a.resolve(saved.choose(options.choice)) catch |e| switch (e) {
        error.Auth => {
            try err.print("mcode: {s}\n", .{a.message});
            try err.flush();
            return 1;
        },
        else => return e,
    };
    var provider = provider_mod.Provider.init(init.gpa, arena, io, config) catch
        return usageError(err, "invalid endpoint: {s}", .{config.endpoint});
    defer provider.deinit();
    var output: Output = .{
        .mode = if (interactive) .tty else if (options.agent) .agent else if (options.json or options.serve) .json else .text,
        .out = out,
        .err = err,
        .allocator = arena,
    };
    defer output.deinit();
    const depth = if (init.environ_map.get("MCODE_AGENT_DEPTH")) |text|
        std.fmt.parseInt(u8, text, 10) catch 0
    else
        0;
    var trace = if (saved.traceEnabled()) Trace.init(io, init.environ_map, options.agent) else null;
    defer if (trace) |*t| t.deinit(io);
    var agent: Agent = try .init(init.gpa, io, &provider, &output, config, depth, .{
        .harness = harness,
        .stats_dir = init.environ_map.get("MCODE_STATS_DIR"),
        .trace = if (trace) |*t| t else null,
        // Internal child state, like trace correlation: a root invocation
        // must probe the endpoint it actually resolved.
        .stream_options_rejected = options.agent and eql(init.environ_map.get("MCODE_STREAM_OPTIONS_REJECTED") orelse "", "1"),
        .no_tools = options.no_tools or options.serve or system_prompt != null,
        .json_object = options.json_object,
        .system_prompt = system_prompt,
    });
    defer agent.deinit();

    interrupt.install();
    if (interactive) {
        const label = try std.fmt.allocPrint(arena, "{s}/{s}", .{ config.id, config.model });
        const usage_path: ?[]const u8 = Trace.statePath(arena, init.environ_map, "usage") catch |e| switch (e) {
            error.NoStateDirectory => null,
            else => return e,
        };
        try session.run(init.gpa, &agent, out, label, prompt, &saved, usage_path);
        return 0;
    }
    if (options.serve) {
        return serveLoop(init.gpa, io, &agent, &provider, &output, system_prompt);
    }
    agent.run(prompt) catch |e| switch (e) {
        error.Interrupted => {
            try output.emit(.{ .@"error" = "interrupted" });
            return 130;
        },
        error.Provider => {
            output.provider_status = provider.status;
            try output.emit(.{ .@"error" = provider.message });
            return 1;
        },
        else => return e,
    };
    return 0;
}

const ServeRequest = struct {
    prompt: []const u8,
    system: ?[]const u8 = null,
    reset: bool = false,
};

/// Persistent headless JSONL server: keeps the Agent buffer and Provider's
/// HTTP/TLS connection pool alive across turns until stdin hits EOF.
fn serveLoop(gpa: std.mem.Allocator, io: Io, agent: *Agent, provider: *provider_mod.Provider, output: *Output, initial_system: ?[]const u8) !u8 {
    const max_line = 16 * 1024 * 1024;
    var in_buf: [8192]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(io, &in_buf);
    var line: Io.Writer.Allocating = .init(gpa);
    defer line.deinit();
    var last_system: std.ArrayList(u8) = .empty;
    defer last_system.deinit(gpa);
    if (initial_system) |s| try last_system.appendSlice(gpa, s);
    var turn_arena: std.heap.ArenaAllocator = .init(gpa);
    defer turn_arena.deinit();

    while (true) {
        line.writer.end = 0;
        _ = stdin.interface.streamDelimiterLimit(&line.writer, '\n', .limited(max_line)) catch |e| switch (e) {
            error.StreamTooLong => {
                _ = stdin.interface.discardDelimiterInclusive('\n') catch {};
                try output.emit(.{ .@"error" = "request line exceeded 16MB limit" });
                continue;
            },
            error.WriteFailed => return error.OutOfMemory,
            else => break,
        };
        const delimited = stdin.interface.seek < stdin.interface.end;
        if (delimited) stdin.interface.toss(1);
        const raw = std.mem.trim(u8, line.writer.buffered(), " \t\r");
        if (raw.len == 0) {
            if (!delimited) break;
            continue;
        }
        _ = turn_arena.reset(.{ .retain_with_limit = 64 * 1024 });
        const req = std.json.parseFromSliceLeaky(ServeRequest, turn_arena.allocator(), raw, .{ .ignore_unknown_fields = true }) catch {
            try output.emit(.{ .@"error" = "invalid serve request JSON" });
            continue;
        };
        if (req.system) |sys| {
            if (last_system.items.len == 0 or !eql(last_system.items, sys)) {
                try agent.resetSystem(sys);
                last_system.clearRetainingCapacity();
                try last_system.appendSlice(gpa, sys);
            } else if (req.reset) {
                agent.newConversation();
            }
        } else if (req.reset) {
            agent.newConversation();
        }
        output.provider_status = null;
        agent.run(req.prompt) catch |e| switch (e) {
            error.Interrupted => {
                try output.emit(.{ .@"error" = "interrupted" });
                return 130;
            },
            error.Provider => {
                output.provider_status = provider.status;
                try output.emit(.{ .@"error" = provider.message });
                output.provider_status = null;
                continue;
            },
            else => return e,
        };
        if (!delimited) break;
    }
    return 0;
}

fn loadSettings(saved: *Settings, err: *Io.Writer) !bool {
    saved.load() catch |e| switch (e) {
        error.Settings => {
            try err.print("mcode: {s}\n", .{saved.message});
            try err.flush();
            return false;
        },
        else => return e,
    };
    return true;
}

fn parseArgs(arena: std.mem.Allocator, first: ?[:0]const u8, it: *std.process.Args.Iterator, err: *Io.Writer) !Options {
    var options: Options = .{};
    var prompt: std.ArrayList(u8) = .empty;
    var only_prompt = false;
    var pending = first;
    while (pending orelse it.next()) |arg| {
        pending = null;
        if (only_prompt or arg.len < 2 or arg[0] != '-') {
            if (prompt.items.len > 0) try prompt.append(arena, ' ');
            try prompt.appendSlice(arena, arg);
        } else if (eql(arg, "--")) {
            only_prompt = true;
        } else if (eql(arg, "-p") or eql(arg, "--print")) {
            options.print = true;
        } else if (eql(arg, "--json")) {
            options.json = true;
        } else if (eql(arg, "--no-tools")) {
            options.no_tools = true;
        } else if (eql(arg, "--json-object")) {
            options.json_object = true;
        } else if (eql(arg, "--serve")) {
            options.serve = true;
            options.json = true;
            options.no_tools = true;
        } else if (eql(arg, "--system-file")) {
            options.system_file = it.next() orelse return missing(err, arg);
            options.no_tools = true;
        } else if (eql(arg, "--mcode-agent")) {
            options.agent = true;
        } else if (eql(arg, "-V") or eql(arg, "--version")) {
            options.version = true;
        } else if (eql(arg, "-h") or eql(arg, "--help")) {
            options.help = true;
        } else if (eql(arg, "-m") or eql(arg, "--model")) {
            options.choice.model = it.next() orelse return missing(err, arg);
        } else if (eql(arg, "--provider")) {
            options.choice.provider = it.next() orelse return missing(err, arg);
        } else if (eql(arg, "--base-url")) {
            options.choice.base_url = it.next() orelse return missing(err, arg);
        } else if (eql(arg, "--protocol")) {
            const value = it.next() orelse return missing(err, arg);
            options.choice.protocol = std.meta.stringToEnum(auth.Protocol, value) orelse {
                _ = try usageError(err, "unknown protocol {s}; use chat, anthropic or responses", .{value});
                return error.Usage;
            };
        } else {
            _ = try usageError(err, "unknown option {s}", .{arg});
            return error.Usage;
        }
    }
    options.prompt = prompt.items;
    return options;
}

fn parseLogin(it: *std.process.Args.Iterator, err: *Io.Writer) !login.Options {
    var options: login.Options = .{};
    while (it.next()) |arg| {
        if (eql(arg, "--manual") or eql(arg, "--no-browser")) {
            options.manual = true;
        } else if (eql(arg, "--model") or eql(arg, "-m")) {
            options.model = it.next() orelse return missingLogin(err, arg);
        } else if (eql(arg, "--base-url")) {
            options.base_url = it.next() orelse return missingLogin(err, arg);
        } else if (eql(arg, "--api-key-env")) {
            options.api_key_env = it.next() orelse return missingLogin(err, arg);
        } else if (eql(arg, "--api-key")) {
            const value = it.next() orelse return missingLogin(err, arg);
            if (!eql(value, "-")) {
                _ = try usageError(err, "keys don't belong in argv; use --api-key - or --api-key-env VAR", .{});
                return error.Usage;
            }
            options.api_key_stdin = true;
        } else if (arg.len > 0 and arg[0] == '-') {
            _ = try usageError(err, "unknown option {s}", .{arg});
            return error.Usage;
        } else if (options.id == null) {
            options.id = arg;
        } else {
            _ = try usageError(err, "unexpected argument {s}", .{arg});
            return error.Usage;
        }
    }
    return options;
}

fn missing(err: *Io.Writer, arg: []const u8) !Options {
    _ = try usageError(err, "{s} needs a value", .{arg});
    return error.Usage;
}

fn missingLogin(err: *Io.Writer, arg: []const u8) !login.Options {
    _ = try usageError(err, "{s} needs a value", .{arg});
    return error.Usage;
}

fn usageError(err: *Io.Writer, comptime fmt: []const u8, args: anytype) !u8 {
    try err.print("mcode: " ++ fmt ++ "\nTry mcode --help.\n", args);
    try err.flush();
    return 2;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test {
    _ = @import("json.zig");
    _ = @import("sse.zig");
    _ = @import("tools.zig");
    _ = script;
    _ = provider_mod;
    _ = auth;
    _ = session;
    _ = usage_mod;
    _ = settings_mod;
}
