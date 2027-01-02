const std = @import("std");
const Io = std.Io;

const platform = @import("platform");
const tui = @import("tui");

const acp = @import("agent/acp.zig");
const Agent = @import("agent/agent.zig").Agent;
const inbox_mod = @import("agent/inbox.zig");
const browser = @import("browser/browser.zig");
const browser_install = @import("browser/browser_install.zig");
const pick = @import("config/pick.zig");
const plugins_mod = @import("config/plugins.zig");
const settings_mod = @import("config/settings.zig");
const Settings = settings_mod.Settings;
const analyze = @import("core/analyze.zig");
const interrupt = @import("core/interrupt.zig");
const replay = @import("core/replay.zig");
const snapshot = @import("core/snapshot.zig");
const spending = @import("core/spending.zig");
const Trace = @import("core/trace.zig");
const usage_mod = @import("core/usage.zig");
const auth = @import("provider/auth.zig");
const modes = @import("provider/modes.zig");
const provider_mod = @import("provider/provider.zig");
const thinking = @import("provider/thinking.zig");
const decide = @import("tools/decide.zig");
const lsp = @import("tools/lsp.zig");
const mcp = @import("tools/mcp/root.zig");
const sandbox = @import("tools/sandbox.zig");
const script = @import("tools/script.zig");
const term = @import("tools/term.zig");
const btw = @import("ui/btw.zig");
const session = @import("ui/interactive.zig");
const login = @import("ui/login.zig");
const Output = @import("ui/output.zig").Output;
const reload = @import("ui/reload.zig");
const secrets = @import("ui/secrets.zig");
const sessions = @import("ui/sessions.zig");
const theme = @import("ui/theme.zig");
const watch = @import("ui/watch.zig");

const max_window_query = 64 * 1024;
const max_system_file = 1024 * 1024;
const max_piped_prompt = 16 * 1024 * 1024;
const max_serve_line = 16 * 1024 * 1024;
const turn_keep_bytes = 64 * 1024; // capacity kept between served turns

pub const panic = std.debug.FullPanic(interrupt.panic);

const usage =
    \\usage: cin [options] [prompt...]
    \\       cin login [provider] [--manual] [--model NAME]  (--manual prints URL without opening browser)
    \\       cin login <provider> --api-key - | --api-key-env VAR
    \\       cin logout <provider> | providers | models [provider]
    \\       cin usage [--tokens] [--plans] [--json]
    \\       cin trace analyze [--last N] [--json]
    \\       cin trace list [--all] [--last N] [--json]
    \\       cin trace replay [RUN] [--full] [--json]
    \\       cin trace capture [--redact] [--raw] [--out PATH] <RUN|PATH>
    \\       cin modes [provider] | thinking [provider]
    \\       cin extensions | plugins
    \\       cin acp [--provider ID] [--model NAME] [--thinking LEVEL]
    \\       cin watch [--no-open]
    \\       cin browser install | uninstall
    \\       cin lsp [install [language...]]
    \\       cin lsp rename [--apply] PATH LINE COLUMN NEW_NAME
    \\       cin mcp [list [SERVER]] | remove NAME
    \\       cin mcp add NAME [options] URL | -- COMMAND [ARG...]
    \\       cin mcp serve [--allow-agent] [--todo-file PATH] [--goal-file PATH]
++ "\n       " ++ @import("tools/modeling.zig").usage ++ "\n" ++
    \\       cin terminal [name]
    \\       cin inbox [list] | owners PATH | send NAME|ID [TEXT] | send-owner PATH [TEXT]
    \\       cin settings [list] | get <key> | set <key> <value> | unset <key>
    \\       cin settings trust [list|add|remove]
    \\       cin settings role [list] | set <name> [<model>] [options] | unset <name> | reset <name>
    \\       cin theme [check] [--bg #RRGGBB]
    \\
    \\Opens an interactive session, or answers one prompt and exits when -p or
    \\--json is given or when stdin or stdout is not a terminal.
    \\
    \\  -c, --continue         reopen the last conversation from this directory
    \\  -p, --print            answer on stdout, tool activity on stderr
    \\      --json             one JSON event per line on stdout
    \\      --no-tools         disable all tools and AGENTS.md context (single turn)
    \\      --system-file PATH replace the system prompt from PATH (implies --no-tools)
    \\      --sandbox          commands can write only in the project and a private /tmp,
    \\                         and Git repositories are read-only: commit outside it;
    \\                         new files and repositories they leave in the project
    \\                         can still run something outside it later
    \\      --no-sandbox       ignore a saved sandbox setting for this run
    \\      --sandbox-network on|off
    \\                         network for sandboxed commands (on by default)
    \\      --json-object      request JSON object output where supported
    \\      --max-tokens N     cap output tokens (e.g. 4096)
    \\      --limit-tokens N   stop a -p, --json or goal run after N tokens (500k, 2m)
    \\      --limit-cost USD   the same in dollars, where the model's price is known
    \\      --no-thinking      the same as --thinking off
    \\      --serve            persistent headless JSONL mode on stdin/stdout (implies --no-tools --json)
    \\      --provider ID      claude, chatgpt, copilot, groq, … (cin providers)
    \\  -m, --model NAME       model to use (SAIREN_MODEL)
    \\      --mode MODE        none, standard, or a provider mode
    \\                         (cin modes [provider], SAIREN_MODE)
    \\      --thinking LEVEL   auto, off, low, medium, high, xhigh, max and the
    \\                         rest, as the model offers them (cin thinking)
    \\      --base-url URL     custom endpoint (SAIREN_BASE_URL, key in SAIREN_API_KEY)
    \\      --protocol P       chat, anthropic or responses, for a custom endpoint
    \\  -V, --version          show version and exit
    \\  -h, --help             show this help
    \\
    \\Run cin providers for sign-in methods and key variables. Claude,
    \\ChatGPT, Copilot and OpenRouter support account sign-in. Hosted providers
    \\have default models. For local servers, choose a model; keys are optional.
    \\Signing in makes a provider the default. cin settings saves provider,
    \\model, endpoint, protocol, isolation and tracing defaults; flags and
    \\environment variables win for one run, and credentials aren't settings.
    \\cin usage shows remaining plan limits, like /usage in a session.
    \\--tokens or --json shows local token history; add --plans to include limits.
    \\SAIREN_TRACE=0 or trace off in settings turns recording off. Trace analysis shows the 20 most recently
    \\active tasks by default; use --last N to select up to 1000. Trace replay
    \\shows a timeline of the latest run in this directory, or of RUN from cin
    \\trace list, and where it lost time. --full adds scripts and their output,
    \\which can hold secrets. Trace capture exports a run or JSONL trace file
    \\as a redacted JSON fixture (pass --raw to skip redaction, --out PATH to
    \\write atomically).
    \\
    \\Commands the model runs are not confirmed, and not sandboxed without
    \\--sandbox or cin settings set sandbox on.
    \\
    \\exit status: 0 done, 1 failed, 2 usage, 3 spending limit, 130 interrupted
    \\
;

const version_string = "cinnamon 1.0.1\n";

const Options = struct {
    print: bool = false,
    json: bool = false,
    /// Spawned by m.agent: one task in, the final answer out.
    agent: bool = false,
    /// The settings role m.agent was asked for.
    role: ?[]const u8 = null,
    /// A model, and perhaps its provider, m.agent was given for one run.
    agent_model: ?[]const u8 = null,
    agent_provider: ?[]const u8 = null,
    /// A thinking level m.agent was given for one run, over any role's.
    agent_thinking: ?thinking.Level = null,
    no_tools: bool = false,
    json_object: bool = false,
    sandbox: ?bool = null,
    sandbox_network: ?sandbox.Network = null,
    max_tokens: ?u32 = null,
    limit: spending.Cap = .{},
    serve: bool = false,
    /// Driven by another program over the Agent Client Protocol.
    acp: bool = false,
    system_file: ?[]const u8 = null,
    version: bool = false,
    help: bool = false,
    choice: auth.Auth.Choice = .{},
    prompt: []const u8 = "",
    /// Set by `/reload`: a descriptor holding the session, or `check`.
    reload: ?[]const u8 = null,
    /// Reopen the latest saved conversation from this directory.
    resume_last: bool = false,
    /// A descriptor holding one `/btw` side question, for the child that answers it.
    btw: ?[]const u8 = null,
};

const commands = [_][]const u8{ "login", "logout", "providers", "models" };

const renewal_ms = 60_000;

pub fn main(init: std.process.Init) !u8 {
    platform.start();
    try platform.setHome(init.environ_map);
    defer platform.finish();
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
    const harness_name = init.environ_map.get("SAIREN_HARNESS") orelse "a";
    const harness = std.meta.stringToEnum(script.Harness, harness_name) orelse
        return usageError(err, "SAIREN_HARNESS must be a, b, explore, edit, or verify (experimental: sread, scontext, cache, compact, sread_native, sread_tool, sread_slim, quant, web_full, web_vector, web_decide), not {s}", .{harness_name});

    if (init.environ_map.get("SAIREN_SKILLS")) |name| if (std.meta.stringToEnum(settings_mod.Skills, name) == null)
        return usageError(err, "SAIREN_SKILLS must be project, all, or off, not {s}", .{name});

    // Windows has no argv on the stack to read; its arguments come from the process block.
    var args = if (comptime platform.is_windows)
        try std.process.Args.Iterator.initAllocator(init.minimal.args, arena)
    else
        init.minimal.args.iterate();
    _ = args.skip();
    var first = args.next();
    // Forks, so it comes before anything is opened or started.
    const acp_input: ?Io.File = if (first != null and eql(first.?, "acp")) input: {
        first = null;
        break :input try acp.startReader();
    } else null;
    // A script's m.read and friends, before auth gets a chance to slow them down.
    if (first) |word| if (eql(word, "--sairen-tool")) {
        var rest: std.ArrayList([]const u8) = .empty;
        while (args.next()) |arg| try rest.append(arena, arg);
        return script.worker(init.gpa, arena, io, init.environ_map, out, err, rest.items, harness);
    };

    if (first) |word| if (eql(word, "--sairen-snapshot")) {
        var rest: std.ArrayList([]const u8) = .empty;
        while (args.next()) |arg| try rest.append(arena, arg);
        return snapshot.worker(arena, io, init.environ_map, out, rest.items);
    };

    if (first) |word| if (eql(word, "--sairen-browser-host"))
        return browser.host(init.gpa, arena, io, args.next() orelse return 2);

    if (first) |word| if (eql(word, "--sairen-browser-handoff"))
        return @import("browser/handoff.zig").serve(init.gpa, arena, io);

    if (first) |word| if (eql(word, "browser"))
        return browser_install.run(arena, io, init.environ_map, out, err, args.next() orelse "");
    if (first) |word| if (eql(word, "modeling")) {
        var rest: std.ArrayList([]const u8) = .empty;
        while (args.next()) |arg| try rest.append(arena, arg);
        return @import("tools/modeling.zig").run(init.gpa, io, out, err, rest.items);
    };
    if (first) |word| if (eql(word, "lsp")) {
        var rest: std.ArrayList([]const u8) = .empty;
        while (args.next()) |arg| try rest.append(arena, arg);
        if (rest.items.len > 0 and eql(rest.items[0], "rename"))
            return lsp.runRename(init.gpa, arena, io, init.environ_map, out, err, rest.items[1..]);
        return lsp.run(arena, io, init.environ_map, out, err, rest.items);
    };
    if (first) |word| if (eql(word, "mcp")) {
        var rest: std.ArrayList([]const u8) = .empty;
        while (args.next()) |arg| try rest.append(arena, arg);
        return mcp.cli(init.gpa, arena, io, init.environ_map, out, err, rest.items);
    };
    if (first) |word| if (eql(word, "terminal")) return term.attach(arena, io, init.environ_map, args.next() orelse "shared") catch |e| {
        const why = switch (e) {
            error.FileNotFound => "tmux isn't installed",
            error.InvalidName => "a terminal name is 1 to 32 letters, digits, - or _",
            else => @errorName(e),
        };
        try err.print("cinnamon: can't open the terminal: {s}\n", .{why});
        try err.flush();
        return 1;
    };

    if (first) |word| if (eql(word, "inbox")) {
        var rest: std.ArrayList([]const u8) = .empty;
        try rest.append(arena, "inbox");
        while (args.next()) |arg| try rest.append(arena, arg);
        return script.worker(init.gpa, arena, io, init.environ_map, out, err, rest.items, harness);
    };

    // Local reports do not load credentials or read stdin.
    if (first) |word| if (eql(word, "trace")) {
        const report = args.next() orelse "";
        if (eql(report, "replay") or eql(report, "list") or eql(report, "capture")) {
            var rest: std.ArrayList([]const u8) = .empty;
            try rest.append(arena, report);
            while (args.next()) |arg| try rest.append(arena, arg);
            return replay.run(init.gpa, arena, io, init.environ_map, out, err, rest.items);
        }
        if (!eql(report, "analyze")) return usageError(err, "expected trace replay, trace list, trace capture or trace analyze", .{});
        var last: usize = 20;
        var as_json = false;
        while (args.next()) |arg| {
            if (eql(arg, "--json")) {
                as_json = true;
            } else if (eql(arg, "--last")) {
                last = std.fmt.parseInt(usize, args.next() orelse "", 10) catch 0;
                if (last == 0 or last > analyze.max_tasks) return usageError(err, "--last needs a number from 1 to {d}", .{analyze.max_tasks});
            } else return usageError(err, "unexpected argument {s}", .{arg});
        }
        return analyze.run(init.gpa, arena, io, init.environ_map, out, err, last, as_json);
    };
    if (first) |word| if (eql(word, "usage")) {
        var as_json = false;
        var tokens = false;
        var with_plans = false;
        while (args.next()) |arg| {
            if (eql(arg, "--json")) as_json = true else if (eql(arg, "--tokens")) tokens = true else if (eql(arg, "--plans")) with_plans = true else return usageError(err, "unexpected argument {s}", .{arg});
        }
        const path = if (tokens or as_json) Trace.statePath(arena, init.environ_map, "usage") catch |e| switch (e) {
            error.NoStateDirectory => {
                try err.writeAll("cinnamon: no state directory; set HOME or an absolute XDG_STATE_HOME\n");
                try err.flush();
                return 1;
            },
            else => return e,
        } else null;
        if (with_plans or path == null) {
            const plans_mod = @import("provider/plans.zig");
            var plan_auth = try auth.Auth.init(init.gpa, arena, io, init.environ_map);
            defer plan_auth.deinit();
            var saved_settings = try Settings.init(arena, io, init.environ_map);
            saved_settings.load() catch {};
            const current = saved_settings.provider orelse "";
            const ids = try plans_mod.signedIn(arena, &plan_auth.store, init.environ_map, current);
            const list = try plans_mod.load(init.gpa, arena, io, init.environ_map, ids);
            if (as_json) return usage_mod.runJsonWithPlans(init.gpa, arena, io, out, err, path.?, list);
            try usage_mod.writePlansText(arena, out, list, plans_mod.clock(io));
            try out.flush();
        }
        return usage_mod.run(init.gpa, arena, io, out, err, path orelse return 0, if (as_json) .json else .text);
    };

    if (first) |word| if (eql(word, "modes")) {
        const id: ?[]const u8 = args.next();
        if (args.next()) |arg| return usageError(err, "unexpected argument {s}", .{arg});
        if (id) |wanted| if (auth.find(wanted) == null) return usageError(err, "unknown provider {s}", .{wanted});
        try modes.report(arena, out, id);
        return 0;
    };

    if (first) |word| if (eql(word, "thinking")) {
        const id: ?[]const u8 = args.next();
        if (args.next()) |arg| return usageError(err, "unexpected argument {s}", .{arg});
        if (id) |wanted| if (auth.find(wanted) == null) return usageError(err, "unknown provider {s}", .{wanted});
        var defaults: [auth.catalog.len][]const u8 = undefined;
        for (&auth.catalog, &defaults) |*d, *model| model.* = d.default_model orelse "";
        try thinking.report(arena, out, id, &defaults);
        return 0;
    };

    if (first) |word| if (eql(word, "plugins") or eql(word, "extensions")) {
        if (args.next()) |arg| return usageError(err, "unexpected argument {s}", .{arg});
        return plugins_mod.report(try plugins_mod.load(arena, io, init.environ_map), out, err);
    };

    // Settings are local too, and they have to stay reachable when the
    // credential file is the thing that's broken.
    var saved = try Settings.init(arena, io, init.environ_map);
    if (first) |word| if (eql(word, "watch")) {
        var open = true;
        while (args.next()) |arg| {
            if (eql(arg, "--no-open")) open = false else return usageError(err, "unexpected argument {s}", .{arg});
        }
        if (!try loadSettings(&saved, err)) return 1;
        return watch.run(init.gpa, arena, io, &saved, open, out, err);
    };
    if (first) |word| if (eql(word, "settings")) {
        var rest: std.ArrayList([]const u8) = .empty;
        while (args.next()) |arg| try rest.append(arena, arg);
        return settings_mod.run(&saved, rest.items, out, err);
    };
    if (first) |word| if (eql(word, "theme")) {
        var checking = false;
        var bg_opt: ?u24 = null;
        while (args.next()) |arg| {
            if (eql(arg, "check") and !checking) {
                checking = true;
            } else if (eql(arg, "--bg")) {
                const raw = args.next() orelse return usageError(err, "--bg needs a hex colour like #1e1e2e", .{});
                bg_opt = theme.parseHex(raw) orelse return usageError(err, "invalid --bg hex colour {s}", .{raw});
            } else {
                return usageError(err, "unexpected argument {s}", .{arg});
            }
        }
        return runTheme(arena, io, init.environ_map, checking, bg_opt, out, err);
    };

    var a = auth.Auth.init(init.gpa, arena, io, init.environ_map) catch |e| switch (e) {
        error.InvalidAuthFile => {
            try err.writeAll("cinnamon: the credential file isn't valid JSON; fix or remove it\n");
            try err.flush();
            return 1;
        },
        else => return e,
    };
    defer a.deinit();

    // `/context` asks for the model's context limit in a child it can abandon.
    if (first) |word| if (eql(word, "--sairen-window")) {
        var in_buf: [4096]u8 = undefined;
        var in = Io.File.stdin().readerStreaming(io, &in_buf);
        const text = try in.interface.allocRemaining(arena, .limited(max_window_query));
        const query = try std.json.parseFromSliceLeaky(auth.WindowQuery, arena, text, .{});
        if (query.timeout_ms > 0) @import("agent/window.zig").confine(query.parent, query.timeout_ms);
        const models = a.fetchJson(query.url, .{ .headers = query.headers, .user_agent = query.user_agent }) catch return 1;
        const window = auth.contextWindow(models, query.model) orelse auth.contextWindow(models, query.base_model);
        if (window) |n| try out.print("{d}\n", .{n});
        // The same reply may name the model's thinking levels, which
        // is the only list that can't go stale. A blank first line
        // keeps the two answers apart when there's no window.
        if (auth.modelEntry(models, query.base_model) orelse auth.modelEntry(models, query.model)) |item| {
            if (try thinking.metadata(arena, query.provider, item)) |levels| {
                if (window == null) try out.writeAll("\n");
                try out.print("{s}\n", .{try thinking.encode(arena, levels)});
            }
        }
        try out.flush();
        return 0;
    };

    if (first) |word| if (eql(word, "--sairen-price")) {
        var in_buf: [4096]u8 = undefined;
        var in = Io.File.stdin().readerStreaming(io, &in_buf);
        const query = try std.json.parseFromSliceLeaky(auth.WindowQuery, arena, try in.interface.allocRemaining(arena, .limited(max_window_query)), .{});
        const models = a.fetchJson(query.url, .{ .headers = query.headers, .user_agent = query.user_agent }) catch return 1;
        return spending.printPrice(out, models, query.model);
    };

    if (first) |word| if (eql(word, "--sairen-catalog")) {
        if (!try loadSettings(&saved, err)) return 1;
        return pick.printCatalog(init.gpa, &a, &saved, out, err);
    };

    if (first) |word| if (eql(word, "--sairen-goal-adjust")) {
        if (!try loadSettings(&saved, err)) return 1;
        return decide.printGoalAdjustment(&a, &saved, out);
    };

    if (first) |word| if (eql(word, "--sairen-goal-clarify")) {
        if (!try loadSettings(&saved, err)) return 1;
        return decide.printGoalClarification(&a, &saved, out);
    };

    if (first) |word| if (eql(word, "--sairen-goal-review") or eql(word, "--sairen-goal-checks")) {
        if (!try loadSettings(&saved, err)) return 1;
        return decide.printGoalReview(&a, &saved, out, eql(word, "--sairen-goal-checks"));
    };

    if (first) |word| if (eql(word, "--sairen-kind")) {
        if (!try loadSettings(&saved, err)) return 1;
        return decide.printKind(&a, &saved, out);
    };

    // A session that opened with an expired sign-in renews it here, so the
    // composer never waits on the network. The limit is there because a
    // silent server would otherwise hold the credential lock for good.
    if (first) |word| if (eql(word, "--sairen-renew")) {
        @import("agent/window.zig").limitTime(renewal_ms);
        const def = auth.find(args.next() orelse return 2) orelse return 2;
        _ = a.resolveDefinition(def, "placeholder", null) catch |e| switch (e) {
            error.Auth => {
                try err.writeAll(a.message);
                try err.flush();
                return 1;
            },
            else => return e,
        };
        return 0;
    };

    // A subscription's use, asked for by a picker that can stop waiting.
    if (first) |word| if (eql(word, "--sairen-plan")) return @import("provider/plans.zig").print(&a, args.next() orelse return 2, out);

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
                try err.print("cinnamon: {s}\n", .{a.message});
                try err.flush();
                return 1;
            },
            else => return e,
        };
    };

    var options = parseArgs(arena, first, &args, err) catch |e| switch (e) {
        error.Usage => return 2,
        else => return e,
    };
    options.acp = acp_input != null;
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
    // A subagent's parent has already checked.
    if (!options.no_tools and !options.agent and options.reload == null) if (try platform.bashProblem(arena, io)) |problem| {
        try err.print("{s}\n", .{problem});
        try err.flush();
        return 1;
    };
    if (!try loadSettings(&saved, err)) return 1;
    // The flags carry the parent's selection; the role goes over it.
    var moved = false;
    var role_prompt: []const u8 = "";
    var role_note: []const u8 = "";
    var undecided: ?settings_mod.Role = null;
    if (options.role) |name| {
        if (!options.agent) return usageError(err, "--sairen-role is internal; use m.agent --role", .{});
        // Default is the parent's own selection, which the flags already
        // carried here, so naming it changes nothing.
        if (!eql(name, settings_mod.default_role)) {
            const role = saved.findRole(name) catch |e| switch (e) {
                error.Settings => {
                    try err.print("cinnamon: {s}\n", .{saved.message});
                    try err.flush();
                    return 1;
                },
                else => return e,
            };
            role_prompt = role.prompt orelse "";
            if (options.agent_model != null) {
                // Named for this run, so only the role's instructions and, unless
                // that was named too, its provider still apply.
                if (options.agent_provider == null) options.agent_provider = role.provider;
            } else if (role.auto()) {
                undecided = role;
            } else {
                moved = settings_mod.movesEndpoint(role, options.choice);
                options.choice = settings_mod.roleChoice(role, options.choice);
            }
        }
    }
    if (options.agent_model orelse options.agent_provider) |_| {
        if (!options.agent) return usageError(err, "--sairen-model is internal; use --model", .{});
        const model = options.agent_model orelse "";
        if (model.len == 0) {
            try err.writeAll("cinnamon: m.agent --provider needs --model NAME; list them with \"$__sairen_exe\" models ID\n");
            try err.flush();
            return 1;
        }
        const named: settings_mod.Role = .{ .name = "", .model = model, .provider = options.agent_provider };
        moved = settings_mod.movesEndpoint(named, options.choice);
        options.choice = settings_mod.roleChoice(named, options.choice);
    }
    // Asked after the credential and settings files have loaded, so a
    // broken one is reported while the old process still has the session.
    var carried: ?reload.State = null;
    if (options.reload) |arg| {
        if (eql(arg, "check")) {
            try out.writeAll(reload.handshake);
            try out.flush();
            return 0;
        }
        const fd = std.fmt.parseInt(i32, arg, 10) catch return usageError(err, "--sairen-reload is internal; use /reload", .{});
        carried = reload.load(arena, io, fd) catch return usageError(err, "--sairen-reload is internal; use /reload", .{});
    }
    // A `/btw` side question from an open session: one headless turn over the
    // conversation as text, with no tools and the session's own model.
    var side: ?btw.Payload = null;
    if (options.btw) |arg| {
        const fd = std.fmt.parseInt(i32, arg, 10) catch return usageError(err, "--sairen-btw is internal; use /btw", .{});
        side = btw.load(arena, io, fd) catch return usageError(err, "--sairen-btw is internal; use /btw", .{});
        options.no_tools = true;
        if (side.?.pinned) |pinned| options.choice = pinned;
    }

    // Before any prompt is read, so a sandbox that can't start costs nothing.
    // An editor's `!` commands run even without tools.
    if (!options.no_tools or options.acp) if (try startSandbox(arena, io, init.environ_map, &options, &saved)) |why| {
        sandbox.finish(io);
        try err.print("cinnamon: no commands can run, because the sandbox can't start: {s}\n", .{why});
        try err.flush();
        return 1;
    };
    @import("tools/memguard.zig").setProcessEnv(init.environ_map);
    defer {
        @import("tools/memguard.zig").finishSession(io);
        sandbox.finish(io);
    }

    const stdin_tty = try Io.File.stdin().isTty(io);
    const interactive = !options.print and !options.json and !options.agent and !options.no_tools and !options.serve and !options.acp and stdin_tty and try Io.File.stdout().isTty(io);
    var frames: tui.Frames = .init(init.gpa, out);
    defer frames.deinit();
    const screen = if (interactive) &frames.writer else out;
    var store: sessions.Store = .{
        .gpa = init.gpa,
        .io = io,
        .dir = if (!interactive) null else Trace.statePath(arena, init.environ_map, "sessions") catch |e| switch (e) {
            error.NoStateDirectory => null,
            else => return e,
        },
        .cwd = if (interactive) try std.process.currentPathAlloc(io, arena) else "",
    };
    defer store.deinit();
    const shading = theme.Shading.detect(init.environ_map.get("NO_COLOR"), init.environ_map.get("COLORTERM"));
    if (interactive) {
        theme.setShading(shading);
        theme.use(if (saved.theme) |id| theme.find(id) else null);
    }
    if (interactive and !saved.trusts(store.cwd)) {
        if (!try @import("ui/trust.zig").confirm(init.gpa, screen, store.cwd)) return 1;
        saved.setTrust(store.cwd, true) catch |e| {
            try err.print("cinnamon: {s}\n", .{if (e == error.Settings) saved.message else @errorName(e)});
            try err.flush();
            return 1;
        };
    }
    if (options.resume_last) {
        if (!interactive) return usageError(err, "--continue needs an interactive session", .{});
        const c = options.choice;
        if (c.provider != null or c.model != null or c.base_url != null or c.protocol != null or c.mode != null or c.thinking != null)
            return usageError(err, "--continue keeps the conversation's own model; change it with /model once it's open", .{});
        const latest = store.openLatest(arena) catch |e| {
            if (e == error.OutOfMemory) return e;
            try err.print("cinnamon: can't list the saved conversations in {s} ({t})\n", .{ store.dir.?, e });
            try err.flush();
            return 1;
        };
        carried = latest orelse {
            try err.writeAll("cinnamon: no saved conversation to continue in this directory\n");
            try err.flush();
            return 1;
        };
    } else if (interactive) if (carried) |state| store.rejoin(state.session);
    var system_prompt: ?[]const u8 = null;
    if (side != null) system_prompt = btw.system_prompt;
    if (options.system_file) |sf| {
        system_prompt = Io.Dir.cwd().readFileAlloc(io, sf, arena, .limited(max_system_file)) catch |e| {
            try err.print("cinnamon: cannot read system file {s}: {t}\n", .{ sf, e });
            try err.flush();
            return 1;
        };
    }
    var prompt = if (side) |payload| try btw.prompt(arena, payload) else options.prompt;
    if (!interactive and !options.serve and !options.acp) {
        if (!stdin_tty) {
            var in_buf: [4096]u8 = undefined;
            var stdin = Io.File.stdin().readerStreaming(io, &in_buf);
            const piped = try stdin.interface.allocRemaining(arena, .limited(max_piped_prompt));
            const separator = if (prompt.len > 0 and piped.len > 0) "\n\n" else "";
            prompt = try std.mem.concat(arena, u8, &.{ prompt, separator, piped });
        }
        if (std.mem.trim(u8, prompt, " \t\r\n").len == 0) return usageError(err, "no prompt given", .{});
    }

    if (options.agent) {
        watch.init(arena, init.environ_map);
        watch.send("start", .{ .role = options.role orelse "", .task = watch.clip(prompt, 600), .auto = undecided != null });
    }
    if (undecided) |role| {
        // The first launch of a role can take a few seconds to decide, so
        // its row goes up before that.
        Output.agentChoosing(std.fmt.parseInt(u8, init.environ_map.get("SAIREN_AGENT_DEPTH") orelse "1", 10) catch 1, prompt);
        const outcome = try pick.run(init.gpa, &a, &saved, role, options.choice);
        role_note = outcome.note;
        if (outcome.role) |ready| {
            moved = settings_mod.movesEndpoint(ready, options.choice);
            options.choice = settings_mod.roleChoice(ready, options.choice);
        }
    }

    if (options.agent_thinking) |level| {
        if (!options.agent) return usageError(err, "--sairen-thinking is internal; use m.agent --thinking", .{});
        options.choice.thinking = level;
    }

    // An expired sign-in is something /login fixes, so an interactive
    // session opens anyway and connects once there's a working provider.
    var problem: ?[]const u8 = null;
    a.defer_renewal = interactive;
    const config = a.resolve(if (carried != null and carried.?.pinned != null) carried.?.pinned.? else saved.choose(options.choice)) catch |e| switch (e) {
        error.Auth => if (interactive and !a.mode_rejected and !a.thinking_rejected and (carried != null or fixableInside(options.choice, init.environ_map))) signed_out: {
            problem = a.message;
            break :signed_out auth.Config.signed_out;
        } else {
            try err.print("cinnamon: {s}\n", .{a.message});
            if (a.mode_rejected and options.choice.mode == null and init.environ_map.get("SAIREN_MODE") == null)
                try err.writeAll("The mode is saved; clear it with cin settings unset mode.\n");
            if (a.thinking_rejected and options.choice.thinking == null and init.environ_map.get("SAIREN_THINKING") == null)
                try err.writeAll("The level is saved; clear it with cin settings unset thinking.\n");
            try err.flush();
            return 1;
        },
        else => return e,
    };
    a.defer_renewal = false;
    var provider = provider_mod.Provider.init(init.gpa, arena, io, config) catch
        return usageError(err, "invalid endpoint: {s}", .{config.endpoint});
    defer provider.deinit();
    var output: Output = .{
        .mode = if (interactive) .tty else if (options.acp) .acp else if (options.agent) .agent else if (options.json or options.serve) .json else .text,
        .buffer_json = options.serve,
        .out = screen,
        .err = err,
        // Output frees per-change scratch and evicted transcript entries out of order.
        .allocator = init.gpa,
    };
    defer output.deinit();
    var servers: lsp.Pool = .{ .gpa = init.gpa, .io = io, .env = init.environ_map };
    defer servers.stop();
    // Language servers run the project's build code, and outside the sandbox.
    if (interactive and sandbox.active == null and !eql(init.environ_map.get("SAIREN_LSP") orelse "", "0")) output.servers = &servers;
    output.shading = shading;
    if (init.environ_map.get("SAIREN_RETRIES")) |text|
        provider.retries = std.fmt.parseInt(u8, text, 10) catch
            return usageError(err, "SAIREN_RETRIES must be a number from 0 to 255, not {s}", .{text});
    if (init.environ_map.get("SAIREN_STALL_MS")) |text| {
        provider.stall_ms = std.fmt.parseInt(u32, text, 10) catch
            return usageError(err, "SAIREN_STALL_MS must be a number of milliseconds, not {s}", .{text});
        provider.stall_ms_set = true;
    }
    const depth = if (init.environ_map.get("SAIREN_AGENT_DEPTH")) |text|
        std.fmt.parseInt(u8, text, 10) catch 0
    else
        0;
    var trace = if (saved.traceEnabled()) Trace.init(io, init.environ_map, options.agent) else null;
    defer if (trace) |*t| t.deinit(io);
    // A run inside another keeps that one's limits and can only add to them.
    const nested = options.agent or spending.Budget.inherited(init.environ_map).len > 0;
    const session_like = interactive or options.acp;
    if (session_like) spending.launch = options.limit;
    var budget = spending.Budget.init(init.gpa, io, init.environ_map, if (nested) options.limit else options.limit.over(saved.spendingCap()), session_like);
    defer if (budget) |*b| b.deinit();
    const no_tools = options.no_tools or options.serve or system_prompt != null;
    const plugins: plugins_mod.Set = if (no_tools) .{} else try plugins_mod.load(arena, io, init.environ_map);
    // A session shows these itself, and a subagent's parent already has.
    if (!interactive and !options.agent) try plugins_mod.warn(plugins, err);
    if (!no_tools) mcp.active = .{ .env = init.environ_map, .trust = saved.trust() };
    // Messages are an extra: without a state directory the agent still works.
    var inbox: ?inbox_mod.Inbox = if (no_tools) null else inbox_mod.Inbox.open(init.gpa, arena, io, init.environ_map, options.agent, options.reload != null) catch null;
    defer if (inbox) |*box| box.deinit();
    var agent = Agent.init(init.gpa, io, &provider, &output, config, depth, .{
        .harness = harness,
        .stats_dir = init.environ_map.get("SAIREN_STATS_DIR"),
        .prompt_cache_routing = !eql(init.environ_map.get("SAIREN_PROMPT_CACHE_KEY") orelse "1", "0"),
        .trace = if (trace) |*t| t else null,
        // Internal child state, like trace correlation: a root invocation
        // must probe the endpoint it actually resolved, and so must a role
        // that left its parent's.
        .stream_options_rejected = options.agent and !moved and eql(init.environ_map.get("SAIREN_STREAM_OPTIONS_REJECTED") orelse "", "1"),
        .no_tools = no_tools,
        .json_object = options.json_object,
        .max_tokens = options.max_tokens,
        .system_prompt = system_prompt,
        .orientation = if (no_tools) "" else @import("agent/orientation.zig").build(arena, io, init.environ_map) catch "",
        .isolation = saved.isolation orelse .auto,
        .roles = try saved.rolesPrompt(),
        .plugins = plugins,
        .drivers = if (sandbox.network) |net|
            try std.mem.concat(arena, u8, &.{ try script.driversPrompt(arena, harness, false, false, net == .on and decide.resolve(&saved) != null, false), sandbox.prompt(net) })
        else
            try script.driversPrompt(arena, harness, term.available(io, init.environ_map), browser_install.installed(arena, io, init.environ_map), decide.resolve(&saved) != null, inbox != null),
        .inbox = if (inbox) |*box| box else null,
        .trust = saved.trust(),
        .skills = saved.skillsChoice(),
        .skills_dirs = if (init.environ_map.get("SAIREN_SKILLS_DIR")) |dir|
            (if (dir.len > 0) try arena.dupe([]const u8, &.{dir}) else &.{})
        else if (init.environ_map.get("HOME")) |home| try @import("agent/skills.zig").personalFolders(arena, home) else &.{},
        .role = .{
            .name = options.role orelse "",
            .prompt = role_prompt,
            .model = if (!options.agent) "" else if (role_note.len == 0) try session.label(arena, &config) else try std.fmt.allocPrint(arena, "{s} ({s})", .{ try session.label(arena, &config), role_note }),
            // The row says when a role had to settle for its parent's model.
            .shown = if (!options.agent) "" else try std.mem.concat(arena, u8, &.{
                try @import("ui/model_name.zig").display(arena, config.model),
                if (std.mem.startsWith(u8, role_note, "parent's model")) " (parent's model)" else "",
            }),
        },
        .muse_sessions = try @import("provider/muse_diff.zig").sessionsDir(arena, init.environ_map),
        .images_dir = Trace.statePath(arena, init.environ_map, "images") catch |e| switch (e) {
            error.NoStateDirectory => null,
            else => return e,
        },
    }) catch |e| switch (e) {
        error.BadRules => return 1,
        else => return e,
    };
    defer agent.deinit();
    if (budget) |*b| agent.budget = b;
    var hedge_resolver: HedgeResolver = .{ .gpa = init.gpa, .io = io, .auth = &a, .saved = &saved };
    defer hedge_resolver.deinit();
    agent.hedge = .{ .context = &hedge_resolver, .after_ms = HedgeResolver.afterMs, .resolve = HedgeResolver.resolve };
    if (!interactive and !options.agent) if (agent.takeRulesNote()) |note| {
        try err.print("cinnamon: {s}\n", .{note});
        try err.flush();
    };

    agent.agy_approval = &saved.agy_approval;
    var inherited: secrets.Store = .{ .gpa = init.gpa, .io = io, .base = init.environ_map, .setting = &saved.secrets };
    defer inherited.deinit();
    // The interactive session puts its own store in place of this one.
    secrets.active = &inherited;
    if (options.agent) try inherited.adopt();

    interrupt.install();
    if (interactive) {
        var connection: session.Connection = .{
            .auth = &a,
            .choice = options.choice,
            .problem = problem,
            .stale = problem == null and a.stale,
            .label = if (problem != null) "not signed in" else try session.label(arena, &config),
        };
        // Someone who turned local recording off doesn't expect this either.
        store.saving = trace != null;
        try session.run(init.gpa, &agent, screen, &connection, prompt, &saved, carried, &store, options.resume_last);
        return 0;
    }
    if (acp_input) |input| {
        var server: acp.Server = .{
            .gpa = init.gpa,
            .arena = arena,
            .io = io,
            .env = init.environ_map,
            .auth = &a,
            .agent = &agent,
            .w = out,
            .version = std.mem.trim(u8, version_string["cinnamon ".len..], "\n"),
            .launch = reload.pin(&config),
            .children_arena = .init(init.gpa),
            .goal = .{ .gpa = init.gpa },
            .launch_id = config.id,
            .store = .{
                .gpa = init.gpa,
                .io = io,
                .dir = Trace.statePath(arena, init.environ_map, "sessions") catch |e| switch (e) {
                    error.NoStateDirectory => null,
                    else => return e,
                },
                .cwd = try std.process.currentPathAlloc(io, arena),
                .saving = trace != null,
            },
        };
        defer server.deinit();
        return server.run(input);
    }
    if (options.serve) {
        return serveLoop(init.gpa, io, &agent, &provider, &output, system_prompt);
    }
    var window: @import("agent/window.zig").Lookup = .{ .agent = &agent, .env = init.environ_map };
    defer window.deinit();
    output.window = window.source();
    agent.headless = true;
    agent.compact_setting = &saved.compaction;
    agent.run(prompt) catch |e| switch (e) {
        error.Interrupted => {
            try output.emit(.{ .@"error" = "interrupted" });
            return 130;
        },
        error.Provider => {
            output.provider_status = provider.status;
            try output.emit(.{ .@"error" = provider.message });
            return if (limitReached(&agent)) spending.exit_status else 1;
        },
        else => return e,
    };
    return 0;
}

/// The fallback role, resolved against whatever model is running when a
/// request stalls. Resolving it then rather than at startup means a role
/// without a provider follows /model to the new endpoint, and a prompt
/// request pays nothing at all for the feature.
///
/// Resolving may not touch the network, though: this runs inside a
/// request that has already stalled, and renewing an expired OAuth
/// token waits on the credential lock and then a token server, neither
/// with a timeout. Deferred renewal covers only the session's own
/// provider at startup, so the fallback needs its own check here. A
/// stale fallback isn't raced at all; the same --sairen-renew child
/// an interactive session uses renews it in the background, and a
/// later request reloads the credentials and finds it good.
const HedgeResolver = struct {
    gpa: std.mem.Allocator,
    io: Io,
    auth: *auth.Auth,
    saved: *Settings,
    /// The renewal child, while one runs. Never killed, here or at exit:
    /// the old refresh token may already be spent, and the child is what
    /// saves the one that replaces it.
    renewal: ?@import("config/settings_job.zig").Job = null,

    fn deinit(self: *HedgeResolver) void {
        if (self.renewal) |*job| job.abandon(self.gpa, self.io);
        self.renewal = null;
    }

    fn reapRenewal(self: *HedgeResolver) void {
        if (self.renewal) |*job| {
            if ((job.poll(self.gpa, self.io) catch false) == null) return;
            job.abandon(self.gpa, self.io);
            self.renewal = null;
        }
    }

    fn afterMs(context: *anyopaque) ?u64 {
        const self: *HedgeResolver = @ptrCast(@alignCast(context));
        return self.saved.hedgeAfter();
    }

    fn resolve(context: *anyopaque, primary: *const auth.Config, reason: *?[]const u8) ?auth.Config {
        const self: *HedgeResolver = @ptrCast(@alignCast(context));
        const name = self.saved.hedge_role orelse return null;
        const role = self.saved.findRole(name) catch {
            reason.* = self.saved.message;
            return null;
        };
        if (role.auto()) {
            reason.* = "the fallback role picks its model when it's launched, so it can't be raced; give it a model first";
            return null;
        }
        // A conversation the session hasn't connected yet has no endpoint
        // for a role without a provider to inherit.
        if (primary.id.len == 0) return null;
        self.reapRenewal();
        // One local file, read again so a token the renewal child or
        // another session refreshed is the one that gets raced.
        self.auth.store.load(self.auth.arena, self.io) catch {
            reason.* = "the credential file couldn't be read";
            return null;
        };
        const deferred = self.auth.defer_renewal;
        const was_stale = self.auth.stale;
        self.auth.defer_renewal = true;
        const config = self.auth.resolve(settings_mod.roleChoice(role, reload.pin(primary))) catch {
            self.auth.defer_renewal = deferred;
            self.auth.stale = was_stale;
            reason.* = self.auth.message;
            return null;
        };
        const stale = self.auth.stale;
        self.auth.defer_renewal = deferred;
        self.auth.stale = was_stale;
        if (!stale) return config;
        const renewable = if (self.auth.store.get(config.id)) |c| c.refresh != null else false;
        if (!renewable) {
            reason.* = std.fmt.allocPrint(self.auth.arena, "the fallback's {s} sign-in has expired; run cin login {s}", .{ config.id, config.id }) catch "the fallback sign-in has expired";
            return null;
        }
        if (self.renewal == null) {
            self.renewal = @import("config/settings_job.zig").Job.start(self.gpa, self.io, self.auth.env, &.{ "--sairen-renew", config.id }) catch null;
            if (self.renewal) |*job| job.closeInput(self.io);
        }
        reason.* = "the fallback sign-in has expired, so cinnamon is renewing it in a child and won't race it until that's done";
        return null;
    }
};

fn limitReached(agent: *const Agent) bool {
    return if (agent.budget) |b| b.stopped else false;
}

/// Why the sandbox that was asked for can't start, or null.
fn startSandbox(arena: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, options: *const Options, saved: *const Settings) !?[]const u8 {
    sandbox.asked = .{ .on = options.sandbox, .network = options.sandbox_network };
    // A subagent or a sairen in a script has its parent's, whatever it asks for.
    if (sandbox.inside(io)) |net| {
        sandbox.network = net;
        return if (net == .on and options.sandbox_network == .off) "this already runs in a sandbox with the network on, which can't be narrowed from inside" else null;
    }
    if (!(options.sandbox orelse saved.sandbox orelse false))
        return if (options.sandbox_network == .off) "--sandbox-network off needs --sandbox" else null;
    return sandbox.start(arena, io, env, options.sandbox_network orelse if (saved.sandbox_network orelse true) .on else .off);
}

/// Signing in can't repair a launch that names an unknown provider or a
/// custom endpoint without a model; those are still errors in the shell.
fn fixableInside(launch: auth.Auth.Choice, env: *const std.process.Environ.Map) bool {
    if (launch.provider orelse env.get("SAIREN_PROVIDER")) |id| return auth.find(id) != null;
    return launch.base_url == null and env.get("SAIREN_BASE_URL") == null;
}

const ServeRequest = struct {
    prompt: []const u8,
    system: ?[]const u8 = null,
    reset: bool = false,
};

/// Persistent headless JSONL server: keeps the Agent buffer and Provider's
/// HTTP/TLS connection pool alive across turns until stdin hits EOF.
fn serveLoop(gpa: std.mem.Allocator, io: Io, agent: *Agent, provider: *provider_mod.Provider, output: *Output, initial_system: ?[]const u8) !u8 {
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
        _ = stdin.interface.streamDelimiterLimit(&line.writer, '\n', .limited(max_serve_line)) catch |e| switch (e) {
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
        _ = turn_arena.reset(.{ .retain_with_limit = turn_keep_bytes });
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
                if (limitReached(agent)) return spending.exit_status;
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
            try err.print("cinnamon: {s}\n", .{saved.message});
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
        } else if (eql(arg, "--sandbox")) {
            options.sandbox = true;
        } else if (eql(arg, "--no-sandbox")) {
            options.sandbox = false;
        } else if (eql(arg, "--sandbox-network")) {
            const value = it.next() orelse return missing(err, arg);
            options.sandbox_network = std.meta.stringToEnum(sandbox.Network, value) orelse {
                _ = try usageError(err, "--sandbox-network takes on or off, not {s}", .{value});
                return error.Usage;
            };
        } else if (eql(arg, "--json-object")) {
            options.json_object = true;
        } else if (eql(arg, "--max-tokens")) {
            const raw = it.next() orelse return missing(err, arg);
            options.max_tokens = std.fmt.parseInt(u32, raw, 10) catch {
                _ = try usageError(err, "invalid --max-tokens value {s}", .{raw});
                return error.Usage;
            };
        } else if (eql(arg, "--limit-tokens")) {
            const raw = it.next() orelse return missing(err, arg);
            options.limit.tokens = spending.parseTokens(raw) orelse {
                _ = try usageError(err, "invalid --limit-tokens value {s}; use a number such as 500000, 500k or 2m, or none", .{raw});
                return error.Usage;
            };
        } else if (eql(arg, "--limit-cost")) {
            const raw = it.next() orelse return missing(err, arg);
            options.limit.cost = spending.parseCost(raw) orelse {
                _ = try usageError(err, "invalid --limit-cost value {s}; use US dollars such as 2.50, or none", .{raw});
                return error.Usage;
            };
        } else if (eql(arg, "--no-thinking")) {
            options.choice.thinking = .off;
        } else if (eql(arg, "--serve")) {
            options.serve = true;
            options.json = true;
            options.no_tools = true;
        } else if (eql(arg, "--system-file")) {
            options.system_file = it.next() orelse return missing(err, arg);
            options.no_tools = true;
        } else if (eql(arg, "-c") or eql(arg, "--continue")) {
            options.resume_last = true;
        } else if (eql(arg, "--sairen-reload")) {
            options.reload = it.next() orelse return missing(err, arg);
        } else if (eql(arg, "--sairen-btw")) {
            options.btw = it.next() orelse return missing(err, arg);
        } else if (eql(arg, "--sairen-agent")) {
            options.agent = true;
        } else if (eql(arg, "--sairen-role")) {
            options.role = it.next() orelse return missing(err, arg);
        } else if (eql(arg, "--sairen-model")) {
            options.agent_model = it.next() orelse return missing(err, arg);
        } else if (eql(arg, "--sairen-provider")) {
            options.agent_provider = it.next() orelse return missing(err, arg);
        } else if (eql(arg, "--sairen-thinking")) {
            const value = it.next() orelse return missing(err, arg);
            options.agent_thinking = thinking.Level.parse(value) orelse {
                _ = try usageError(err, "unknown thinking level {s}; use " ++ thinking.names, .{value});
                return error.Usage;
            };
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
        } else if (eql(arg, "--mode")) {
            const value = it.next() orelse return missing(err, arg);
            options.choice.mode = modes.Mode.parse(value) orelse {
                _ = try usageError(err, "unknown mode {s}; use " ++ modes.names, .{value});
                return error.Usage;
            };
        } else if (eql(arg, "--thinking") or eql(arg, "--effort")) {
            const value = it.next() orelse return missing(err, arg);
            options.choice.thinking = thinking.Level.parse(value) orelse {
                _ = try usageError(err, "unknown thinking level {s}; use " ++ thinking.names, .{value});
                return error.Usage;
            };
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
        } else if (eql(arg, "--sairen-levels")) {
            options.levels = true;
        } else if (eql(arg, "--sairen-decision")) {
            options.decision = true;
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
    try err.print("cinnamon: " ++ fmt ++ "\nTry cin --help.\n", args);
    try err.flush();
    return 2;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn runTheme(arena: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, checking: bool, bg_opt: ?u24, out: *Io.Writer, err: *Io.Writer) !u8 {
    if (bg_opt) |bg| {
        _ = theme.setTerminalBackground(.{ @intCast(bg >> 16), @truncate(bg >> 8), @truncate(bg) });
    }
    const file_path = try theme.path(arena, env);
    var err_buf: [256]u8 = undefined;
    switch (theme.loadCustomAt(arena, io, file_path, &err_buf)) {
        .loaded => |t| {
            const report = theme.wcagEffective(t, bg_opt);
            const mismatch = if (bg_opt) |bg| theme.polarityMismatch(t.base, bg) else false;
            var hex: [7]u8 = undefined;
            if (checking) {
                if (mismatch) {
                    try err.print("cinnamon: polarity mismatch: {t} theme ({s}) on {t} terminal {s}\n", .{
                        theme.polarityOf(t.base),
                        t.name,
                        theme.polarityOf(bg_opt.?),
                        theme.formatHex(bg_opt.?, &hex),
                    });
                    try err.flush();
                    return 2;
                }
                if (!report.passesAA()) {
                    try err.print("cinnamon: WCAG AA failed for {s}: {s} is {d:.2}:1 (need 4.5:1)\n", .{
                        t.name,
                        report.worstName(),
                        report.worstRatio(),
                    });
                    try err.flush();
                    return 2;
                }
                try out.print("ok: {s} · WCAG {s} (min {d:.2}:1, {s})\n", .{ t.name, report.grade(), report.worstRatio(), file_path });
            } else {
                try out.print("{s} ({s})\n", .{ t.name, theme.custom_id });
                try out.print("  about:    {s}\n", .{t.about});
                try out.print("  file:     {s}\n", .{file_path});
                if (bg_opt) |bg| try out.print("  term bg:  {s} ({t}{s})\n", .{ theme.formatHex(bg, &hex), theme.polarityOf(bg), if (mismatch) ", mismatch!" else "" });
                try out.print("  wcag:     {s} (text {d:.2}:1, muted {d:.2}:1, min hue {s} {d:.2}:1)\n", .{
                    report.grade(),
                    report.text,
                    report.muted,
                    report.min_hue_name,
                    report.min_hue,
                });
                const pairs = [_]struct { []const u8, u24 }{
                    .{ "base", t.base },
                    .{ "surface", t.surface },
                    .{ "text", t.text },
                    .{ "muted", t.muted },
                    .{ "red", t.red },
                    .{ "orange", t.orange },
                    .{ "yellow", t.yellow },
                    .{ "green", t.green },
                    .{ "teal", t.teal },
                    .{ "cyan", t.cyan },
                    .{ "blue", t.blue },
                    .{ "lavender", t.lavender },
                    .{ "purple", t.purple },
                    .{ "pink", t.pink },
                };
                for (pairs) |pair| {
                    if (std.mem.eql(u8, pair[0], "base") or std.mem.eql(u8, pair[0], "surface")) {
                        try out.print("  {s:<9} {s}\n", .{ pair[0], theme.formatHex(pair[1], &hex) });
                    } else {
                        const r_base = theme.contrastRatio(pair[1], t.base);
                        const ratio = if (bg_opt) |bg| (if (!mismatch) @min(r_base, theme.contrastRatio(pair[1], bg)) else r_base) else r_base;
                        try out.print("  {s:<9} {s}  {d:>5.2}:1\n", .{ pair[0], theme.formatHex(pair[1], &hex), ratio });
                    }
                }
            }
            try out.flush();
            return 0;
        },
        .missing => {
            if (checking) {
                try err.print("cinnamon: no custom theme at {s}\n", .{file_path});
                try err.flush();
                return 2;
            }
            try out.print("No custom theme yet.\nFile: {s}\nRun /theme in cinnamon to build or vibe up your own.\n", .{file_path});
            try out.flush();
            return 0;
        },
        .invalid => |msg| {
            try err.print("cinnamon: {s} ({s})\n", .{ msg, file_path });
            try err.flush();
            return 2;
        },
    }
}

test "panics go through the handler that restores the terminal" {
    try std.testing.expect(panic == std.debug.FullPanic(interrupt.panic));
}

test {
    _ = interrupt;
    _ = @import("core/json.zig");
    _ = @import("agent/goal.zig");
    _ = @import("agent/rules.zig");
    _ = @import("agent/skills.zig");
    _ = @import("agent/plan.zig");
    _ = @import("agent/compact.zig");
    _ = @import("agent/window.zig");
    _ = @import("provider/overflow.zig");
    _ = @import("provider/vibe_acp.zig");
    _ = inbox_mod;
    _ = @import("ui/project.zig");
    _ = secrets;
    _ = @import("ui/output.zig");
    _ = @import("ui/browsing.zig");
    _ = @import("ui/pulse.zig");
    _ = @import("provider/limits.zig");
    _ = @import("provider/plans.zig");
    _ = @import("provider/muse.zig");
    _ = @import("provider/acp_retry.zig");
    _ = @import("provider/antigravity.zig");
    _ = @import("provider/agy_acp.zig");
    _ = @import("tools/secret.zig");
    _ = @import("provider/muse_diff.zig");
    _ = @import("ui/image.zig");
    _ = @import("ui/logos.zig");
    _ = @import("ui/model_name.zig");
    _ = @import("ui/notify.zig");
    _ = @import("provider/sse.zig");
    _ = @import("tools/tools.zig");
    _ = @import("tools/change.zig");
    _ = @import("core/similar.zig");
    _ = @import("tools/term.zig");
    _ = @import("tools/job.zig");
    _ = @import("tools/modeling.zig");
    _ = @import("tools/modeling_build.zig");
    _ = @import("tools/modeling_export.zig");
    _ = @import("tools/modeling_requirements.zig");
    _ = @import("tools/modeling_ring.zig");
    _ = @import("core/model_revisions.zig");
    _ = @import("ui/model_view.zig");
    _ = sandbox;
    _ = @import("tools/memguard.zig");
    _ = lsp;
    _ = @import("tools/lsp_diagnostics.zig");
    _ = mcp;
    _ = @import("browser/browser_install.zig");
    _ = @import("browser/handoff.zig");
    _ = script;
    _ = provider_mod;
    _ = auth;
    _ = session;
    _ = reload;
    _ = sessions;
    _ = modes;
    _ = thinking;
    _ = pick;
    _ = decide;
    _ = watch;
    _ = snapshot;
    _ = acp;
    _ = @import("ui/undo.zig");
    _ = @import("ui/review.zig");
    _ = usage_mod;
    _ = analyze;
    _ = replay;
    _ = spending;
    _ = settings_mod;
    _ = @import("ui/settings_overlay.zig");
    _ = @import("tools/web_search.zig");
    _ = @import("tools/context_tools.zig");
    _ = @import("tools/quant.zig");
    _ = @import("agent/agent.zig");
}
