const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const plugins_mod = @import("../config/plugins.zig");
const Compaction = @import("../config/settings.zig").Compaction;
const Skills = @import("../config/settings.zig").Skills;
const interrupt = @import("../core/interrupt.zig");
const json = @import("../core/json.zig");
const spending = @import("../core/spending.zig");
const Budget = spending.Budget;
const Trace = @import("../core/trace.zig");
const Context = @import("../core/usage.zig").Context;
const agy_acp = @import("../provider/agy_acp.zig");
const antigravity = @import("../provider/antigravity.zig");
const Config = @import("../provider/auth.zig").Config;
const limits = @import("../provider/limits.zig");
const modes = @import("../provider/modes.zig");
const muse = @import("../provider/muse.zig");
const provider_mod = @import("../provider/provider.zig");
const Provider = provider_mod.Provider;
const Reply = provider_mod.Reply;
const thinking = @import("../provider/thinking.zig");
const vibe_acp = @import("../provider/vibe_acp.zig");
const script = @import("../tools/script.zig");
const tools = @import("../tools/tools.zig");
const image = @import("../ui/image.zig");
const Output = @import("../ui/output.zig").Output;
const secrets = @import("../ui/secrets.zig");
const compaction = @import("compact.zig");
const explore = @import("explore.zig");
const goal = @import("goal.zig");
const inbox_mod = @import("inbox.zig");
const Inbox = inbox_mod.Inbox;
const plan_mod = @import("plan.zig");
const rules_mod = @import("rules.zig");
const skills_mod = @import("skills.zig");

/// Capacity kept between requests; anything larger is freed.
const scratch_keep_bytes = 64 * 1024;
const body_keep_bytes = 64 * 1024;

const preamble =
    \\You are cinnamon, a coding agent working in the user's terminal.
    \\Look at the relevant code before changing it. Prefer edit over write for existing files. Check your work when a quick check exists. For a bug fix, reproduce it with a failing test first when practical, then fix it and run that same test.
    \\Let the request set how far you go. Do what it needs without asking, but before anything that reaches beyond the local work or is hard to undo, have the user's go-ahead for that step; approval covers what it was given for, not later work. Otherwise finish locally, show the result and offer the next step.
    \\When the scope is unclear, first say in your own words what you think the user wants and where you will stop, then carry on with that reading. Ask instead only when a wrong guess would be costly or hard to undo.
;
const tail = "\nBe concise. Say what you did and anything that failed." ++
    " When a reply runs past a sentence or two, bold the one short phrase the user should see if they read nothing else, usually the outcome or what needs their attention, and no other prose.";
const system_prompt = preamble ++ script.prompt ++ tail;
const decision_system_prompt = preamble ++ script.decision_prompt ++ tail;
const edit_system_prompt = preamble ++ script.edit_prompt ++ tail;
const verify_system_prompt = preamble ++ script.verify_prompt ++ tail;
const sread_system_prompt = preamble ++ script.sread_prompt ++ tail;
const scontext_system_prompt = preamble ++ script.scontext_prompt ++ tail;
const sread_tool_system_prompt = preamble ++ script.sread_tool_prompt ++ tail;
const sread_native_system_prompt = preamble ++ script.sread_native_prompt ++ tail;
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
    /// True while `provider.stream` holds `body` with its closing `]}`
    /// already appended, so mid-turn `/context` doesn't close it twice.
    body_closed: bool = false,
    prefix_len: usize,
    prompt_cache_routing: bool,
    /// Which conversation requests belong to, for a provider that
    /// routes or caches by one: OpenAI's prompt cache key, and the
    /// session header OpenCode Go requires. It dies with the
    /// conversation, so a new one in the same session gets its own,
    /// and it never reaches saved history or a trace.
    conversation_id: ?[32]u8 = null,
    prompt_cache_rejected: bool = false,
    /// Bytes of AGENTS.md inside the system prompt, from every directory.
    project_len: usize = 0,
    /// What the system prompt says about this directory. A session outlives
    /// a bad edit to AGENTS.md, so it keeps the last version it could read.
    project: ?Project = null,
    /// Decides whether AGENTS.md in a folder further up may be read.
    trust: ?rules_mod.Trust = null,
    /// Which skills the system prompt lists.
    skills: Skills = .off,
    /// Where personal skills live; listed only when `skills` is `all`.
    skills_dirs: []const []const u8 = &.{},
    /// Says which AGENTS.md files aren't in the prompt and why, or that an
    /// earlier version is; empty when there's nothing to say. `takeRulesNote`
    /// gives each one out once.
    rules_note: []const u8 = "",
    rules_told: bool = false,
    /// The last reported input count and the body size it covered.
    measured: ?struct { tokens: u64, bytes: usize } = null,
    /// Holds one model reply and its tool results.
    scratch: std.heap.ArenaAllocator,
    config: Config,
    depth: u8,
    /// Set by main when tracing is enabled; null costs the loop nothing.
    trace: ?*Trace = null,
    /// Set by main when a token or cost limit applies.
    budget: ?*Budget = null,
    /// Set by main; asks only once a request has stalled.
    hedge: ?HedgeSource = null,
    hedge_warned: bool = false,
    /// The fallback that answered the last request, when one did. Tool
    /// traces and usage name it; nothing about the primary is learned.
    answered_by: ?Config = null,
    recent_edits: @import("../core/evidence.zig").Recent = .{},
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
    /// Replaces sairen's built-in system prompt, cwd, and AGENTS.md.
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
    /// The `agy` an interactive Antigravity session keeps running.
    agy: agy_acp.Link = .{},
    /// The `vibe-acp` a Mistral Vibe session keeps running.
    vibe: vibe_acp.Link = .{},
    /// What agy last said its context holds, and can hold. Its history is
    /// its own, so the size of ours says nothing about either.
    agy_context: u64 = 0,
    agy_window: ?u64 = null,
    isolation: @import("../config/settings.zig").Isolation = .auto,
    /// The settings roles, as system prompt text; empty without any.
    roles: []const u8 = "",
    /// How to use a terminal or browser, when this machine has them.
    drivers: []const u8 = "",
    orientation: []const u8 = "",
    plugins: plugins_mod.Set = .{},
    role: Role = .{},
    system_len: usize = 0,
    /// The reply that ended the last run normally, valid until the next
    /// request; null when the run was interrupted, refused or cut off.
    answer: ?[]const u8 = null,
    /// A goal is set, so a verdict in the answer settles the task list too.
    current_goal: ?*goal.Goal = null,
    verification: ?*@import("../core/completion.zig") = null,
    review_env: ?*const std.process.Environ.Map = null,
    /// The plan the model offered for this work, if it offered one, and
    /// how this turn is going against it.
    planning: plan_mod.Session = .{},
    /// Code this turn changed that no check has passed on since.
    unchecked: @import("../core/unchecked.zig") = .{},
    /// Whether this turn's edits changed a test or deserve a review.
    stakes: @import("../core/stakes.zig") = .{},
    /// Functions this turn added that the project may already have.
    similar: @import("../core/similar.zig") = .{},
    /// Files read through sairen's own tools, for diffs when they move.
    seen: @import("../core/seen.zig") = .{},
    /// Where other agents' messages arrive; null when it couldn't be opened.
    inbox: ?*const Inbox = null,
    /// Turns in a row that a message started rather than the user.
    mail_rounds: usize = 0,
    /// Told before compaction replaces the history, to save the full one.
    /// True when it did.
    archive: ?struct { ctx: *anyopaque, run: *const fn (*anyopaque) bool } = null,
    /// Runs before anything that could change files, on every tool call.
    before_tools: ?struct { ctx: *anyopaque, run: *const fn (*anyopaque) void } = null,
    /// No automatic compaction below this many tokens: the last one failed
    /// or freed too little, and trying every step would only cost more.
    compact_from: u64 = 0,
    /// Borrowed while the settings overlay is live, including during a turn.
    compact_setting: ?*const ?Compaction = null,
    /// Borrowed the same way; read as each Antigravity turn starts.
    agy_approval: ?*const ?antigravity.Approval = null,
    last_method: Compaction = .auto,
    /// Nobody is there to clear up a full context: a -p or --json run, or
    /// a subagent. A refused request is then compacted and sent once more.
    headless: bool = false,
    /// The size of a request the provider refused as too long. It bounds
    /// the window when nothing lists one.
    refused_at: ?u64 = null,

    pub const Options = struct {
        harness: script.Harness = .a,
        prompt_cache_routing: bool = true,
        stats_dir: ?[]const u8 = null,
        trace: ?*Trace = null,
        stream_options_rejected: bool = false,
        no_tools: bool = false,
        json_object: bool = false,
        max_tokens: ?u32 = null,
        /// Replaces sairen's built-in system prompt, cwd, and AGENTS.md.
        system_prompt: ?[]const u8 = null,
        /// Where pasted images live; null leaves their markers as text.
        images_dir: ?[]const u8 = null,
        muse_sessions: ?[]const u8 = null,
        isolation: @import("../config/settings.zig").Isolation = .auto,
        roles: []const u8 = "",
        /// How to use a terminal or browser, when this machine has them.
        drivers: []const u8 = "",
        orientation: []const u8 = "",
        plugins: plugins_mod.Set = .{},
        role: Role = .{},
        inbox: ?*const Inbox = null,
        trust: ?rules_mod.Trust = null,
        skills: Skills = .off,
        skills_dirs: []const []const u8 = &.{},
    };

    /// What a subagent was launched as; the name is empty without a role.
    pub const Role = struct { name: []const u8 = "", prompt: []const u8 = "", model: []const u8 = "", shown: []const u8 = "" };

    const Project = struct { arena: std.heap.ArenaAllocator, cwd: []const u8, rules: rules_mod.Rules, skills: []const u8 };

    const suffix = "]}";

    /// `error.BadRules` is already explained on stderr.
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
            .prompt_cache_routing = options.prompt_cache_routing,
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
            .orientation = options.orientation,
            .images_dir = options.images_dir,
            .muse_sessions = options.muse_sessions,
            .isolation = options.isolation,
            .roles = options.roles,
            .drivers = options.drivers,
            .plugins = options.plugins,
            .role = options.role,
            .inbox = options.inbox,
            .trust = options.trust,
            .skills = options.skills,
            .skills_dirs = options.skills_dirs,
            .harness = options.harness,
            .stats_id = std.fmt.bytesToHex(id, .lower),
            .seen = .{ .gpa = gpa, .io = io },
        };
        errdefer a.deinit();
        try a.loadProject();
        try a.writeSystem();
        if (a.max_tokens != null and limits.field(config.id, config.protocol) == null)
            out.warn("{s} doesn't accept an output cap, so --max-tokens has no effect", .{config.id});
        return a;
    }

    /// Switches to another provider and starts an empty conversation, since
    /// the serialized history is specific to one protocol and model.
    pub fn connect(a: *Agent, config: Config) !void {
        // Before anything is reset, so a failure leaves the session whole.
        try a.loadProject();
        try a.provider.configure(config);
        a.config = config;
        if (!a.usesAgy()) a.agy.close(a.gpa, a.io);
        if (!a.usesVibe()) a.vibe.close(a.gpa, a.io);
        a.agy_context = 0;
        a.agy_window = null;
        a.conversation_id = null;
        a.prompt_cache_rejected = false;
        a.pending_thinking = null;
        a.cap = limits.initial(config.id, config.protocol, config.model);
        a.cap_floor = null;
        a.tier_noticed = false;
        a.measured = null;
        a.compact_from = 0;
        a.body.writer.end = 0;
        a.next_id = 0;
        a.explored = false;
        a.recent_edits = .{};
        a.publishEdits();
        a.planning.clear(a.gpa);
        a.seen.clear();
        try a.writeSystem();
    }

    /// What a model switch did to the conversation.
    pub const Switch = struct {
        /// The model or route changed under a conversation, so the
        /// provider's prompt cache starts over.
        cold: bool = false,
        /// The new API can't read the old history, so it went over as text.
        as_text: bool = false,
        /// Estimated tokens no longer sent.
        freed: u64 = 0,
    };

    /// Moves the session to another model, keeping the conversation. The new
    /// model has nothing cached, so this is the cheap moment to trim old tool
    /// output. Each protocol writes its own history, and Muse Code and agy
    /// keep their own sessions; between those it goes over as text.
    pub fn switchModel(a: *Agent, config: Config) !Switch {
        if (a.empty()) {
            try a.connect(config);
            return .{};
        }
        // Compatible histories can move between endpoints; routing IDs cannot.
        const same_route = std.mem.eql(u8, config.id, a.config.id) and config.oauth == a.config.oauth and
            std.mem.eql(u8, config.endpoint, a.config.endpoint);
        const same_model = std.mem.eql(u8, config.model, a.config.model);
        const client_moves = (a.usesClient() or isClient(config.id)) and !std.mem.eql(u8, config.id, a.config.id);
        var moved: Switch = .{
            .cold = !same_route or !same_model,
            .as_text = config.protocol != a.config.protocol or client_moves,
        };
        var state: std.heap.ArenaAllocator = .init(a.gpa);
        defer state.deinit();
        const arena = state.allocator();
        var kept: []const u8 = try arena.dupe(u8, a.history());
        const before = a.tokensForBytes(kept.len);
        if (moved.as_text) {
            kept = try compaction.transcript(arena, kept);
        } else if (moved.cold) {
            // Reasoning is signed to the model that produced it. Another
            // gets the conversation without it, rather than fields it never
            // sent and may refuse outright. A client keeps its own history.
            if (!a.usesClient()) {
                if (stripReasoning(arena, kept)) |stripped| kept = stripped else |_| {}
                if (try compaction.shake(arena, kept)) |trimmed| kept = trimmed;
            }
        }
        moved.freed = before -| a.tokensForBytes(kept.len);
        // Saved first, so /resume still has what gets cut.
        if (moved.cold or moved.as_text) if (a.archive) |hook| {
            _ = hook.run(hook.ctx);
        };
        const next_id = a.next_id;
        const recent = a.recent_edits;
        const conversation = if (same_route) a.conversation_id else null;
        try a.connect(config);
        if (moved.as_text) {
            try a.addContext(kept);
            a.next_id = next_id;
        } else try a.restore(kept, next_id);
        a.conversation_id = conversation;
        a.recent_edits = recent;
        a.publishEdits();
        return moved;
    }

    /// Puts changed roles in the system prompt. Only between conversations:
    /// rewriting it under one would throw away the provider's cache.
    pub fn setRoles(a: *Agent, roles: []const u8) !bool {
        if (a.body.writer.end != a.prefix_len) return false;
        try a.loadProject();
        a.roles = roles;
        a.body.writer.end = 0;
        try a.writeSystem();
        return true;
    }

    /// Like `setRoles`: false while there's a conversation, so a change
    /// waits for the next one.
    pub fn setSkills(a: *Agent, choice: Skills) !bool {
        if (a.skills == choice) return true;
        if (a.body.writer.end != a.prefix_len) return false;
        const before = a.skills;
        a.skills = choice;
        a.loadProject() catch |err| {
            a.skills = before;
            return err;
        };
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

    /// Reads AGENTS.md again. Only the first time can it fail for want of a
    /// readable file: later there's a conversation to lose.
    fn loadProject(a: *Agent) !void {
        if (a.custom_system != null or a.no_tools) return;
        var arena_state: std.heap.ArenaAllocator = .init(a.gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        var failed: []const u8 = "the working directory";
        const cwd, const rules = readProject(a.io, arena, a.trust, &failed) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const why = rules_mod.reason(err);
            if (a.project == null) {
                try a.out.err.print("cinnamon: can't read {s}: {s}\n", .{ failed, why });
                try a.out.err.flush();
                return error.BadRules;
            }
            try a.setRulesNote(try std.fmt.allocPrint(arena, "Can't read {s} ({s}), so this session keeps the instructions it had.", .{ failed, why }));
            arena_state.deinit();
            return;
        };
        var notes: std.ArrayList([]const u8) = .empty;
        if (rules.left_out.len > 0)
            try notes.append(arena, try std.fmt.allocPrint(arena, "Left out, too much with the nearer instruction files: {s}", .{try std.mem.join(arena, ", ", rules.left_out)}));
        if (rules.unread.len > 0)
            try notes.append(arena, try std.fmt.allocPrint(arena, "Left out, can't be read: {s}", .{try std.mem.join(arena, ", ", rules.unread)}));
        if (rules.untrusted.len > 0)
            try notes.append(arena, try std.fmt.allocPrint(arena, "Left out, folder not trusted: {s} (to use it, run cin settings trust add in its folder, then start cinnamon again)", .{try std.mem.join(arena, ", ", rules.untrusted)}));
        const skills: skills_mod.Set = if (a.skills == .off) .{} else try skills_mod.load(arena, a.io, cwd, if (a.skills == .all) a.skills_dirs else &.{}, a.trust, a.role.name);
        if (skills.skipped.len > 0)
            try notes.append(arena, try std.fmt.allocPrint(arena, "Skills left out: {s}", .{try std.mem.join(arena, ", ", skills.skipped)}));
        try a.setRulesNote(try std.mem.join(arena, ". ", notes.items));
        if (a.project) |*old| old.arena.deinit();
        a.project = .{ .arena = arena_state, .cwd = cwd, .rules = rules, .skills = skills.text };
    }

    fn readProject(io: Io, arena: Allocator, trust: ?rules_mod.Trust, failed: *[]const u8) !struct { []const u8, rules_mod.Rules } {
        const cwd = try std.process.currentPathAlloc(io, arena);
        return .{ cwd, try rules_mod.load(arena, io, Io.Dir.cwd(), cwd, trust, failed) };
    }

    /// The same trouble on every reconnect is worth saying once.
    fn setRulesNote(a: *Agent, text: []const u8) !void {
        if (std.mem.eql(u8, a.rules_note, text)) return;
        const copy = try a.gpa.dupe(u8, text);
        a.gpa.free(a.rules_note);
        a.rules_note = copy;
        a.rules_told = false;
    }

    pub fn rulesNoteWaiting(a: *const Agent) bool {
        return a.rules_note.len > 0 and !a.rules_told;
    }

    /// Valid until AGENTS.md is read again.
    pub fn takeRulesNote(a: *Agent) ?[]const u8 {
        if (!a.rulesNoteWaiting()) return null;
        a.rules_told = true;
        return a.rules_note;
    }

    fn writeSystem(a: *Agent) !void {
        defer _ = a.scratch.reset(.free_all);
        const arena = a.scratch.allocator();
        a.project_len = 0;
        const system = if (a.custom_system) |custom| custom else if (a.no_tools) "You are a concise assistant. No tools are available." else sys: {
            const project = &a.project.?;
            a.project_len = project.rules.text.len;
            const role = if (a.depth == 0) "" else try std.fmt.allocPrint(arena, "\nYou are a subagent at depth {d} of {d}. The prompt is your complete task and there is no user to ask, so finish it with the tools and return a self-contained answer for your parent: what you found or changed, the files involved, and anything that failed.", .{ a.depth, script.max_depth });
            const selected = switch (a.harness) {
                .b => decision_system_prompt,
                .edit => edit_system_prompt,
                .verify => verify_system_prompt,
                .sread => sread_system_prompt,
                .scontext => scontext_system_prompt,
                .sread_tool => sread_tool_system_prompt,
                .sread_native => sread_native_system_prompt,
                .sread_slim => sread_slim_system_prompt,
                .quant => quant_system_prompt,
                .a, .explore, .cache, .compact, .web_full, .web_vector, .web_decide => system_prompt,
            };
            // Muse Code has its own prompt and tools, so sairen's would only
            // describe things it can't call. The transcript is still
            // sairen's, though, and nothing in Muse's prompt knows it draws
            // Mermaid; left alone, it hand-draws the diagram in text.
            const own = !a.usesClient();
            break :sys try std.mem.concat(arena, u8, &.{
                if (own) selected else "",
                if (own and a.depth == 0 and a.out.mode == .tty) script.interactive_prompt else "",
                if (own and a.depth == 0 and a.out.mode == .acp) script.acp_prompt else "",
                if (own and a.depth < script.max_depth) a.roles else "",
                if (own) a.drivers else "",
                // agy would tack this onto commands the user has to approve,
                // and its allow rules wouldn't match them any more. A message
                // that arrives still says how to answer it.
                if (!own and !a.usesAgy() and a.inbox != null) inbox_mod.shell_prompt else "",
                if (!own) "\n" ++ script.mermaid_prompt else "",
                if (own) try a.plugins.prompt(arena) else "",
                if (own) try @import("../tools/mcp/root.zig").prompt(arena, a.io) else "",
                role,
                if (a.role.prompt.len > 0) "\n\nInstructions the user wrote for your role, " else "",
                if (a.role.prompt.len > 0) a.role.name else "",
                if (a.role.prompt.len > 0) ":\n" else "",
                a.role.prompt,
                if (a.role.prompt.len > 0) "\n" else "",
                "\nWorking directory: ",
                project.cwd,
                if (own and a.orientation.len > 0) "\n" else "",
                if (own) a.orientation else "",
                if (own) project.skills else "",
                project.rules.heading,
                project.rules.text,
            });
        };
        a.system_len = system.len;
        try a.writePrefix(system);
    }

    /// Rewrites the request prefix with a new system prompt while keeping the
    /// Provider's HTTP/TLS connection pool alive.
    pub fn resetSystem(a: *Agent, system: []const u8) !void {
        a.conversation_id = null;
        a.body.writer.end = 0;
        a.next_id = 0;
        a.explored = false;
        a.project_len = 0;
        a.planning.clear(a.gpa);
        try a.writePrefix(system);
    }

    fn cacheApiSystem(cfg: Config) bool {
        return cfg.protocol == .anthropic and !cfg.oauth and std.mem.eql(u8, cfg.id, "anthropic") and
            std.mem.eql(u8, cfg.endpoint, "https://api.anthropic.com/v1/messages");
    }

    fn writeAnthropicPrefix(a: *const Agent, w: *Io.Writer, cfg: Config, system: []const u8) !void {
        try w.writeAll(",\"stream\":true,\"system\":");
        if (cfg.oauth or cacheApiSystem(cfg)) {
            try w.writeByte('[');
            // Only subscription tokens expect the Claude Code identity first.
            if (cfg.oauth) try w.writeAll("{\"type\":\"text\",\"text\":\"You are Claude Code, Anthropic's official CLI for Claude.\"},");
            try w.writeAll("{\"type\":\"text\",\"text\":");
            try json.string(w, system);
            try w.writeAll(",\"cache_control\":{\"type\":\"ephemeral\"}}]");
        } else try json.string(w, system);
        if (!a.no_tools) {
            try w.writeAll(",\"tools\":");
            try w.writeAll(script.schemasFor(.anthropic, a.harness));
        }
        try w.writeAll(",\"messages\":[");
    }

    fn writePrefix(a: *Agent, system: []const u8) !void {
        const w = &a.body.writer;
        try w.writeAll("{\"model\":");
        try json.string(w, a.config.model);
        switch (a.config.protocol) {
            .chat => {
                try w.writeAll(",\"stream\":true");
                if (a.json_object) try w.writeAll(",\"response_format\":{\"type\":\"json_object\"}");
                if (!a.no_tools and !a.usesClient()) {
                    try w.writeAll(",\"tools\":");
                    try w.writeAll(script.schemasFor(.chat, a.harness));
                }
                try w.writeAll(",\"messages\":[{\"role\":\"system\",\"content\":");
                try json.string(w, system);
                try w.writeByte('}');
            },
            .anthropic => try a.writeAnthropicPrefix(w, a.config, system),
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
        a.clearAnswer();
        a.trimBody();
    }

    fn saveAnswer(a: *Agent, text: []const u8) !void {
        std.debug.assert(a.answer == null);
        a.answer = try a.gpa.dupe(u8, text);
    }

    fn clearAnswer(a: *Agent) void {
        if (a.answer) |answer| a.gpa.free(answer);
        a.answer = null;
    }

    pub fn deinit(a: *Agent) void {
        a.clearAnswer();
        a.agy.close(a.gpa, a.io);
        a.vibe.close(a.gpa, a.io);
        a.gpa.free(a.rules_note);
        if (a.project) |*project| project.arena.deinit();
        a.planning.deinit(a.gpa);
        a.seen.deinit();
        a.body.deinit();
        a.scratch.deinit();
    }

    // Keep normal writer growth slack. Only return large, mostly unused
    // buffers, and only once any rollback or borrowed input is finished.
    fn trimBody(a: *Agent) void {
        const w = &a.body.writer;
        if (w.buffer.len <= body_keep_bytes or w.end > w.buffer.len / 2) return;
        var bytes = a.body.toArrayList();
        bytes.shrinkAndFree(a.gpa, bytes.items.len);
        a.body = .fromArrayList(a.gpa, &bytes);
    }

    pub fn publishEdits(a: *const Agent) void {
        if (a.trace != null) if (a.inbox) |box| box.setRecent(&a.recent_edits) catch {};
    }

    pub fn newConversation(a: *Agent) void {
        a.agy_context = 0;
        a.clearConversation();
        a.clearAnswer();
        a.trimBody();
    }

    fn clearConversation(a: *Agent) void {
        a.conversation_id = null;
        a.body.writer.end = a.prefix_len;
        a.compact_from = 0;
        a.next_id = 0;
        a.explored = false;
        a.recent_edits = .{};
        a.publishEdits();
        a.planning.clear(a.gpa);
        // A resumed conversation lands here too: no baselines survive,
        // because none were ever written down.
        a.seen.clear();
    }

    /// Serialized conversation items after the system and tool prefix.
    pub fn history(a: *Agent) []const u8 {
        return a.body.writer.buffered()[a.prefix_len..];
    }

    /// Puts saved history from the same protocol behind this prefix.
    pub fn restore(a: *Agent, saved: []const u8, next_id: usize) !void {
        a.clearConversation();
        defer a.clearAnswer();
        defer a.trimBody();
        if (saved.len == 0) return;
        const w = &a.body.writer;
        // Same rule as `separator`: only an empty array takes a bare item.
        if ((w.buffered()[w.end - 1] == '[') == (saved[0] == ',')) return error.HistoryMismatch;
        // A caller can restore a slice of this very history. In that case
        // capacity already suffices, but the source and destination overlap.
        try a.body.ensureUnusedCapacity(saved.len);
        @memmove(try w.writableSlice(saved.len), saved);
        a.next_id = next_id;
        a.explored = true;
    }

    pub fn empty(a: *const Agent) bool {
        return a.body.writer.end == a.prefix_len;
    }

    /// Adds to the conversation without a request; the next prompt carries it.
    pub fn addContext(a: *Agent, text: []const u8) !void {
        const marked = try std.mem.concat(a.gpa, u8, &.{ compaction.context_mark, text });
        defer a.gpa.free(marked);
        try a.message("user", marked);
    }

    /// Runs until an answer has neither tool calls nor pending guidance.
    /// History is left in a state the next prompt can follow.
    pub fn run(a: *Agent, prompt: []const u8) !void {
        if (a.trace) |t| t.beginTask(a.io, "user", false);
        return a.runTyped(prompt, prompt);
    }

    fn goalSteering(a: *Agent, arena: Allocator, text: []const u8) ![]const u8 {
        const g = a.current_goal orelse return text;
        return g.steer(arena, a.io, a.review_env orelse return text, text);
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
        // Goal settlement reads the owned answer after this returns; the
        // rest of the last round can go even on errors and interrupts.
        defer _ = a.scratch.reset(.free_all);
        // The caller may be feeding the previous answer back as the prompt.
        const previous = a.answer;
        a.answer = null;
        defer if (previous) |text| a.gpa.free(text);
        a.planning.beginTurn();
        a.unchecked = .{};
        a.stakes = .{};
        a.similar.beginTurn();
        // Once a user turn, before its first request. A subagent shares
        // the output and mustn't clear the main turn's evidence.
        if (a.depth == 0) a.out.beginThinking();
        const before_prompt = a.body.writer.end;
        // A planning suggestion judged here, from the prompt alone, so it
        // costs no request. Only the agent with the user gets one: a
        // subagent's task was already scoped by its parent, though it
        // can still plan that task on its own judgment. Muse Code and a
        // caller-written system prompt don't know `m.plan` at all.
        const suggestion: []const u8 = if (a.depth == 0 and !a.no_tools and a.custom_system == null and !a.usesClient())
            a.planning.suggestionFor(prompt) orelse ""
        else
            "";
        const add_snapshot = a.harness == .explore and !a.explored and !a.usesClient();
        if (add_snapshot) {
            _ = a.scratch.reset(.{ .retain_with_limit = scratch_keep_bytes });
            const arena = a.scratch.allocator();
            const snapshot = try explore.snapshot(arena, a.io, Io.Dir.cwd());
            _ = try a.userMessage(try std.mem.concat(arena, u8, &.{ prompt, suggestion, "\n\n", snapshot }), typed);
            a.explored = true;
        } else if (suggestion.len > 0) {
            const joined = try std.mem.concat(a.gpa, u8, &.{ prompt, suggestion });
            defer a.gpa.free(joined);
            _ = try a.userMessage(joined, typed);
        } else _ = try a.userMessage(prompt, if (a.usesClient()) "" else typed);
        var after_prompt = a.body.writer.end;
        // Steering that brought images, until a request carrying it works.
        var steered: ?struct { from: usize, to: usize } = null;
        var recovering_truncated_calls = false;
        var recovering_overflow = false;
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
            a.out.agentAbout(a.role.name, a.config.id, a.role.shown, a.role.model);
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
        _ = a.scratch.reset(.{ .retain_with_limit = scratch_keep_bytes });
        const waiting = try a.takeMail(a.scratch.allocator(), false);
        for (waiting) |text| try a.message("user", text);
        // An editor or another agent may have moved a file since the last
        // turn. Like mail, a note here outlives a failed first request,
        // since the baseline has already moved with it.
        try a.seenNote(a.scratch.allocator());

        if (a.usesClient()) {
            // It runs its own tools, whenever it likes.
            if (a.before_tools) |hook| hook.run(hook.ctx);
            // Mail can't be read twice, so a Muse turn that fails before
            // doing anything keeps it in the history and resends it.
            try a.runClient(typed, if (waiting.len > 0) a.body.writer.end else before_prompt);
            child_ok = true;
            return;
        }

        while (true) {
            _ = a.scratch.reset(.{ .retain_with_limit = scratch_keep_bytes });
            const arena = a.scratch.allocator();
            var reply: Reply = .{};
            a.request(arena, &reply) catch |err| {
                // A prompt that doesn't fit on its own can't be helped, and
                // neither can a request that was just made smaller.
                if (err == error.Provider and !recovering_overflow and a.body.writer.end != after_prompt and try a.recoverOverflow()) {
                    recovering_overflow = true;
                    after_prompt = std.math.maxInt(usize);
                    steered = null;
                    continue;
                }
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
            recovering_overflow = false;
            a.tool_calls += reply.calls.items.len;
            for (reply.calls.items) |*c| {
                if (std.mem.eql(u8, c.name.items, "execute")) a.execute_calls += 1;
                if (std.mem.eql(u8, c.name.items, "search")) a.search_calls += 1;
            }
            try a.assistant(arena, &reply);
            if (reply.truncated) {
                try a.out.emit(.{ .notice = "the reply was cut off at the model's output limit" });
                if (a.max_tokens == null and a.answered_by == null) if (limits.afterCutoff(a.config.id, a.config.protocol, a.config.model, reply.tokens.output)) |cap| {
                    if (a.cap == null or a.cap.? < cap) {
                        a.cap_floor = a.cap;
                        a.cap = cap;
                    }
                };
            }

            if (a.no_tools) {
                if (a.out.mode == .json) try a.out.emit(.{ .usage = .{
                    .model = (a.answered_by orelse a.config).model,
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
            var checklist_closed = false;
            var clarified_checked = false;
            var pending_clarify: ?goal.PendingClarify = null;
            defer if (pending_clarify) |*p| if (a.current_goal) |g| g.cancelClarify(a.io, p);
            if (reply.calls.items.len > 0 and !interrupt.requested()) if (a.current_goal) |g| {
                clarified_checked = true;
                var immediate: ?[]const u8 = null;
                pending_clarify = g.beginClarify(a.io, a.review_env, reply.text.items, &immediate);
                if (immediate) |note| try a.out.emit(.{ .notice = note });
            };
            if (reply.calls.items.len > 0) if (a.before_tools) |hook| hook.run(hook.ctx);
            if (reply.calls.items.len > 0) if (a.out.servers) |servers| servers.beforeTools(arena);
            // Collected now, or an edit below would move a baseline over
            // somebody else's change and swallow it. The history can't
            // take the note between a call and its result, so it waits.
            if (reply.calls.items.len > 0 and !a.no_tools)
                a.seen.stash(if (a.project) |p| p.cwd else "");
            for (reply.calls.items) |*c| {
                var list_was_done = a.out.todoDone();
                // Each time, since compaction can reload the project.
                a.stakes.cwd = if (a.project) |p| p.cwd else "";
                var evidence: @import("../core/evidence.zig") = .{ .arena = arena, .depth = a.depth, .evaluation = a.verification, .unchecked = &a.unchecked, .stakes = &a.stakes, .similar = &a.similar, .seen = &a.seen };
                if (a.current_goal) |g| {
                    if (g.state == .active and g.kind == .goal) {
                        if (g.checks) |*checks| evidence.goal_checks = checks else evidence.evaluation = &g.evaluation;
                    }
                }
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
                    if (call.scriptText()) |text| a.stakes.launching(text);
                    if (call.scriptText()) |text| switch (plan_mod.leading(text)) {
                        .none => {},
                        .invalid => |why| {
                            try a.out.emit(.{ .tool_start = .{ .id = c.id.items, .name = c.name.items, .arguments = c.arguments.items, .display = display, .diagram = call.diagram() } });
                            break :result .{ .ok = false, .text = try std.fmt.allocPrint(arena, "error: {s}", .{why}) };
                        },
                        .plan => |plan| {
                            const revision = try a.planning.accept(a.gpa, plan);
                            plan_accepted = true;
                            evidence.plan_done = false;
                            list_was_done = false;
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
                        .inbox_dir = if (a.inbox) |box| box.dir else "",
                        .output = a.out,
                        .trace_run = if (span_id != null) a.trace.?.runId() else null,
                        .trace_parent = span_id,
                        .trace_task = if (a.trace) |t| if (t.task_active) &t.task_id else null else null,
                        .evidence = &evidence,
                        .goal_policy = if (a.current_goal) |g| if (g.state == .active) g.policy else .{} else .{},
                        .spending = if (a.budget) |b| b.childIds() else "",
                        .isolation = a.isolation,
                        .stream_options_rejected = a.stream_options_rejected,
                        .harness = a.harness,
                        .plugins = a.plugins,
                        .plan_accepted = plan_accepted,
                    }, arena, a.io);
                };
                if (a.current_goal) |g| {
                    if (g.state != .active and evidence.edited_files.items.len > 0) g.invalidateChecks();
                }
                if (!result.ok) {
                    if (evidence.goal_checks) |checks| checks.invalidate();
                    a.tool_failures += 1;
                    if (!truncated_calls and std.mem.eql(u8, c.name.items, "execute")) failed_scripts += 1;
                }
                // Persistence is observational: a broken state directory gets
                // one warning, and the recorded result still goes to the
                // model untouched.
                if (a.trace) |t| t.record(arena, a.io, started.?, &(a.answered_by orelse a.config), a.depth, c, result, &evidence) catch |err|
                    a.out.warn("tool trace not saved ({t})", .{err});
                if (a.trace) |t| if (evidence.edited_files.items.len > 0) {
                    a.recent_edits.remember(evidence.edited_files.items, t.turn);
                    a.publishEdits();
                };
                if (evidence.plan_done) |done| checklist_closed = done;
                // The last open step can also be finished by its number.
                if (!list_was_done and a.out.todoDone()) checklist_closed = true;
                try results.append(arena, result);
                try a.out.emit(.{ .tool_end = .{ .id = c.id.items, .name = c.name.items, .ok = result.ok, .output = result.text } });
                if (a.out.servers) |servers| if (!interrupt.requested()) {
                    const kept = &results.items[results.items.len - 1];
                    if (@import("../tools/sandbox.zig").active == null) if (servers.applySafeFixes(arena, evidence.edited_files.items)) |fixes| {
                        kept.text = try std.mem.concat(arena, u8, &.{ kept.text, fixes });
                    };
                    if (servers.newErrors(arena, evidence.edited_files.items)) |errors| {
                        kept.text = try std.mem.concat(arena, u8, &.{ kept.text, errors });
                    }
                };
            }
            // Only the model needs the nudge: the terminal and trace already
            // have the result as it was.
            if (results.items.len != 0 and !interrupt.requested()) {
                const last = &results.items[results.items.len - 1];
                if (checklist_closed and a.planning.plans_this_turn > 0) if (a.planning.current) |plan| {
                    if (plan.verify.len <= 512) last.text = try std.mem.concat(arena, u8, &.{ last.text, "\n[cinnamon: compare the actual result with the original request before claiming completion. Report any gaps. Planned verification: ", plan.verify, "]" });
                };
                // A failed script already has the model's attention, and an
                // active goal or a check-only turn has its own gate.
                const gated = a.verification != null or (if (a.current_goal) |g| g.state == .active and g.kind == .goal else false);
                if (last.ok and !gated) if (try a.unchecked.note(arena)) |nudge| {
                    last.text = try std.mem.concat(arena, u8, &.{ last.text, nudge });
                };
                if (last.ok) if (try a.stakes.note(arena, .{
                    .review = !gated and a.depth == 0 and !a.unchecked.dirty,
                    .role = std.mem.find(u8, a.roles, "\n  review — ") != null,
                })) |nudge| {
                    last.text = try std.mem.concat(arena, u8, &.{ last.text, nudge });
                };
                if (last.ok) if (a.similar.note(arena, a.io)) |nudge| {
                    last.text = try std.mem.concat(arena, u8, &.{ last.text, nudge });
                };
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
            if (pending_clarify) |*p| {
                if (a.current_goal) |g| {
                    const note = g.finishClarify(a.io, p);
                    pending_clarify = null;
                    if (note) |text| try a.out.emit(.{ .notice = text });
                }
            }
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
            if (!clarified_checked and results.items.len == 0 and !interrupt.requested()) if (a.current_goal) |g| {
                if (g.tryClarify(a.io, a.review_env, reply.text.items)) |note|
                    try a.out.emit(.{ .notice = note });
            };
            if (results.items.len == 0 and guidance.len == 0 and mail.len == 0) {
                try a.saveAnswer(reply.text.items);
                // Before `done`, which prints the list.
                if (a.current_goal) |g| {
                    g.checkCompletion(a.io, a.review_env, reply.text.items);
                    const done = g.accepts(reply.text.items);
                    if (done and !interrupt.requested()) a.out.finishTodo();
                    if (g.state == .active and !g.following and !done) a.out.flush_tail = true;
                }
                try a.out.emit(.done);
                child_ok = true;
                return;
            }
            for (mail) |letter| try a.message("user", letter);
            const from = a.body.writer.end;
            var images = false;
            for (guidance) |line| {
                if (try a.userMessage(try a.goalSteering(arena, line), line)) images = true;
            }
            if (images) steered = .{ .from = from, .to = a.body.writer.end };
            // One turn can fill the window by itself, so this is checked
            // here as well as between turns.
            if (try a.autoCompact(true)) {
                after_prompt = std.math.maxInt(usize);
                steered = null;
            }
            try a.seenNote(arena);
        }
    }

    /// Compacts when the context is nearly full, and says so. True when the
    /// history changed. It needs a known window.
    pub fn autoCompact(a: *Agent, working: bool) !bool {
        if (a.usesClient() or a.no_tools or a.empty()) return false;
        const method = if (a.compact_setting) |setting| setting.* orelse Compaction.auto else Compaction.auto;
        if (a.last_method != method) {
            a.compact_from = 0;
            a.last_method = method;
        }
        if (method == .off) return false;
        // The next request says why; a summary can't be paid for either.
        if (a.budget) |b| if (b.spent()) return false;
        const window = a.knownWindow() orelse return false;
        const tokens = a.contextTokens();
        if (!compaction.due(tokens, window) or tokens < a.compact_from) return false;
        // Past the limit the summary request would be refused as well.
        const result = if (a.headless and tokens >= window) a.reclaim(method, window, false) else switch (method) {
            .auto => a.routeCompaction(working, window),
            .compact => a.compact("", working),
            .handoff => a.summarize("", working, .brief, null),
            .shake => return a.shake(null),
            .off => unreachable,
        };
        result catch |err| {
            a.compact_from = tokens +| tokens / 20;
            switch (err) {
                error.Provider => a.out.warn("couldn't compact: {s}", .{a.provider.message[0..@min(a.provider.message.len, 180)]}),
                error.TooShort => a.out.warn("compacting wouldn't free enough space{s}", .{if (a.headless) "" else "; /new starts fresh"}),
                else => |e| return e,
            }
            return false;
        };
        const after = a.contextTokens();
        if (compaction.due(after, window)) a.compact_from = after +| after / 5;
        return true;
    }

    fn knownWindow(a: *const Agent) ?u64 {
        const listed = if (a.out.window) |source| source.get(source.ctx) else null;
        const refused = a.refused_at orelse return listed;
        return @min(listed orelse refused, refused);
    }

    /// After a request the provider refused as too long. True when the
    /// history got smaller and is worth sending again; otherwise the
    /// refusal is still the provider's message.
    fn recoverOverflow(a: *Agent) !bool {
        if (!a.headless or a.no_tools or !a.provider.too_long) return false;
        const method = if (a.compact_setting) |setting| setting.* orelse Compaction.auto else Compaction.auto;
        if (method == .off) return false;
        a.refused_at = a.contextTokens();
        const limit = a.knownWindow().?;
        a.refused_at = limit;
        var buf: [1024]u8 = undefined;
        const message_len = a.provider.message.len;
        @memcpy(buf[0..message_len], a.provider.message);
        const status = a.provider.status;
        a.out.warn("the conversation no longer fits the model; making room to try once more", .{});
        if (a.reclaim(method, limit, true)) return true else |err| switch (err) {
            error.Provider => a.out.warn("couldn't compact: {s}", .{a.provider.message[0..@min(a.provider.message.len, 180)]}),
            error.TooShort => a.out.warn("compacting wouldn't free enough space", .{}),
            else => |e| return e,
        }
        a.provider.status = status;
        a.provider.fail("{s}", .{buf[0..message_len]}) catch {};
        return false;
    }

    /// Makes room in a conversation that's already past the limit, which a
    /// summary request on top would only exceed further. Tool output goes
    /// first, the newest included, and the model summarizes what's left if
    /// that wasn't enough. On an error the history is as it was. The real
    /// limit can be far below a `refused` size, and there's one retry, so
    /// that case doesn't settle for trimming only the older output.
    fn reclaim(a: *Agent, method: Compaction, limit: u64, refused: bool) !void {
        const target = compaction.route(0, limit).shake_limit.?;
        if (!refused and (method == .auto or method == .shake) and try a.shake(target)) return;
        var arena_state: std.heap.ArenaAllocator = .init(a.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const w = &a.body.writer;
        const old = try arena.dupe(u8, a.history());
        errdefer {
            w.end = a.prefix_len + old.len;
            @memcpy(w.buffer[a.prefix_len..w.end], old);
        }
        const before = a.contextTokens();
        const trimmed = try compaction.shakeAll(arena, old);
        if (method == .shake and trimmed == null) return error.TooShort;
        if (trimmed) |text| {
            w.end = a.prefix_len + text.len;
            @memcpy(w.buffer[a.prefix_len..w.end], text);
            a.seen.clear();
        }
        const freed = before -| a.contextTokens();
        if (method != .shake and (method != .auto or trimmed == null or a.contextTokens() > target)) {
            if (a.summarize("", true, if (method == .handoff) .brief else .normal, old.len)) return else |err| {
                // Little but tool output was there, so that was all of it.
                if (err != error.TooShort or trimmed == null) return err;
            }
        }
        a.compact_from = 0;
        var buf: [96]u8 = undefined;
        try a.compactNotice(std.fmt.bufPrint(&buf, "trimmed tool output; freed about {d} tokens", .{freed}) catch unreachable);
    }

    /// A subagent's notices join its answer, and its parent has no use for
    /// this one. Its stderr is shown if it fails.
    fn compactNotice(a: *Agent, text: []const u8) !void {
        if (a.out.mode == .agent) a.out.warn("{s}", .{text}) else try a.out.emit(.{ .notice = text });
    }

    /// Explicit auto bypasses the background trigger and retry cooldown.
    pub fn compactAutoNow(a: *Agent) !void {
        const window = if (a.out.window) |source| source.get(source.ctx) orelse 0 else 0;
        try a.routeCompaction(false, window);
    }

    fn routeCompaction(a: *Agent, working: bool, window: u64) !void {
        const route = compaction.route(a.contextTokens(), window);
        if (try a.shake(route.shake_limit)) return;
        if (a.history().len < compaction.min_history) return error.TooShort;
        try a.compactNotice(if (route.handoff)
            "auto: using a handoff summary without recent turns"
        else
            "auto: compacting the conversation");
        try a.summarize("", working, if (route.handoff) .brief else .normal, null);
    }

    /// Trim old tool output locally. A manual shake has no token target.
    pub fn shake(a: *Agent, target: ?u64) !bool {
        var state: std.heap.ArenaAllocator = .init(a.gpa);
        defer state.deinit();
        const trimmed = try compaction.shake(state.allocator(), a.history()) orelse return false;
        const after = a.tokensForBytes(a.prefix_len + trimmed.len);
        if (target) |limit| if (after > limit) return false;
        const freed = a.contextTokens() -| after;
        const saved = if (a.archive) |hook| hook.run(hook.ctx) else false;
        var buf: [160]u8 = undefined;
        try a.compactNotice(std.fmt.bufPrint(&buf, "trimmed older tool output; freed about {d} tokens{s}", .{
            freed, if (saved) "; /resume has the full conversation" else "",
        }) catch unreachable);
        const w = &a.body.writer;
        w.end = a.prefix_len + trimmed.len;
        @memcpy(w.buffer[a.prefix_len..w.end], trimmed);
        a.compact_from = 0;
        // The reads the baselines describe may be among what was trimmed.
        a.seen.clear();
        a.trimBody();
        return true;
    }

    /// Replaces older history with the model's summary of it. On any error
    /// the conversation is as it was. `working` means a turn is waiting on
    /// the next request, rather than on the user.
    pub fn compact(a: *Agent, focus: []const u8, working: bool) !void {
        return a.summarize(focus, working, .normal, null);
    }

    /// The session loop saves the original before asking for a handoff.
    /// Unlike compaction this works even on short conversations.
    pub fn handoff(a: *Agent, next: []const u8) !void {
        return a.summarize(next, false, .fresh, null);
    }

    // Brief borrows the handoff format but keeps compaction safeguards,
    // including archiving, checking savings and continuing the active turn.
    const SummaryMode = enum { normal, brief, fresh };

    /// `untrimmed` is the history's length before tool output was trimmed,
    /// which decides how much of a long task is kept.
    fn summarize(a: *Agent, focus: []const u8, working: bool, mode: SummaryMode, untrimmed: ?usize) !void {
        const fresh = mode == .fresh;
        const w = &a.body.writer;
        if (a.empty() or (!fresh and a.history().len < compaction.min_history)) return error.TooShort;
        var arena_state: std.heap.ArenaAllocator = .init(a.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const before = a.contextTokens();
        const end = w.end;
        var reply: Reply = .{ .silent = true };
        {
            // Asked on top of the conversation, so the cached prefix pays
            // for most of it.
            defer w.end = end;
            try a.message("user", if (mode != .normal) try compaction.handoffPrompt(arena, focus) else try compaction.prompt(arena, focus));
            try a.request(arena, &reply);
        }
        if (reply.truncated) return a.provider.fail("the summary was cut off", .{});
        if (reply.calls.items.len > 0 or std.mem.trim(u8, reply.text.items, " \t\r\n").len == 0)
            return a.provider.fail("the model didn't write a summary", .{});
        const old = try arena.dupe(u8, a.history());
        const kept = if (mode != .normal) try compaction.cutWithBudget(arena, old, 0) else try compaction.cut(arena, old);
        const carried = if (a.headless and kept.oversized.len > 0) try compaction.clip(arena, kept.oversized, untrimmed orelse old.len) else kept.request;
        if (!fresh and reply.text.items.len + carried.len + kept.tail.len + compaction.overhead >= old.len) return error.TooShort;
        const saved = if (fresh) false else if (a.archive) |hook| hook.run(hook.ctx) else false;

        errdefer {
            w.end = end;
            @memcpy(w.buffer[a.prefix_len..end], old);
        }
        const waiting = working and kept.tail.len == 0;
        const opening = try compaction.opening(arena, reply.text.items, carried, waiting);
        w.end = a.prefix_len;
        try a.message("user", opening);
        // Some chat templates insist that roles alternate. Endpoints that
        // want reasoning back would refuse an answer that has none.
        // Quotes inside strings are escaped, so these only match real fields.
        const reasons = a.config.protocol == .chat and thinking.replay(a.config.id) != .none and
            (std.mem.find(u8, old, "\"reasoning") != null or std.mem.find(u8, old, "\"type\":\"thinking\"") != null);
        if (!waiting and !reasons)
            try a.message("assistant", compaction.acknowledgement);
        if (kept.tail.len > 0) {
            try a.separator();
            try w.writeAll(kept.tail);
        }
        // The opening already says to read what's needed again.
        a.seen.clear();
        if (fresh) {
            try a.out.emit(.{ .notice = "handoff ready; continuing in a fresh conversation. /resume has the original" });
            a.conversation_id = null;
            a.measured = null;
            a.compact_from = 0;
            a.trimBody();
            return;
        }
        a.compact_from = 0;
        var buf: [160]u8 = undefined;
        try a.compactNotice(std.fmt.bufPrint(&buf, "compacted from about {d}k to {d}k tokens{s}", .{
            (before + 500) / 1000,
            (a.contextTokens() + 500) / 1000,
            if (saved) "; /resume has the full conversation" else "",
        }) catch unreachable);
        // The errdefer above needs room for the original until emit succeeds.
        a.trimBody();
    }

    /// What changed in files the model read, as context on a request
    /// that was happening anyway, the way mail rides one. Checked after
    /// compaction, which drops the baselines along with the reads.
    fn seenNote(a: *Agent, arena: Allocator) !void {
        if (a.no_tools or a.usesClient()) return;
        const cwd = if (a.project) |p| p.cwd else "";
        if (try a.seen.note(arena, cwd)) |text|
            try a.message("user", try std.mem.concat(arena, u8, &.{ compaction.context_mark, text }));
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
            if (i == 0) text.* = try a.recent_edits.mail(arena, text.*);
            try a.out.mail(m.sender(), m.text, answered and i == 0);
        }
        return texts;
    }

    /// Muse Code runs its own tools, so it gets the inbox as a shell
    /// command rather than one of sairen's functions.
    pub fn inboxCommand(a: *const Agent) []const u8 {
        return if (a.usesClient()) inbox_mod.shell_command else "m.inbox";
    }

    /// Muse Code and Antigravity run whole turns in their own clients,
    /// with their own prompt, tools and conversation.
    fn usesClient(a: *const Agent) bool {
        return isClient(a.config.id);
    }

    fn isClient(id: []const u8) bool {
        return std.mem.eql(u8, id, muse.id) or std.mem.eql(u8, id, antigravity.id) or std.mem.eql(u8, id, vibe_acp.id);
    }

    pub fn usesAgy(a: *const Agent) bool {
        return std.mem.eql(u8, a.config.id, antigravity.id);
    }

    pub fn usesVibe(a: *const Agent) bool {
        return std.mem.eql(u8, a.config.id, vibe_acp.id);
    }

    fn sessionMark(a: *const Agent) []const u8 {
        if (a.usesAgy()) return "antigravity conversation ";
        if (a.usesVibe()) return "mistral-vibe session ";
        return "muse session ";
    }

    /// agy names a conversation once it starts, and only then can the
    /// history say where it lives.
    fn keepSession(a: *Agent, arena: Allocator, known: ?[]const u8, started: ?[]const u8) !void {
        if (known != null) return;
        try a.message("system", try std.mem.concat(arena, u8, &.{ a.sessionMark(), started orelse return }));
    }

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

    /// Image paths for a client, as in `muse --image`. Muse refuses the whole turn over
    /// a file it can't read, so only markers that pass the same check
    /// the other providers use go on its command line. It reads the
    /// file itself; loading it here is just the check, and it's cheap
    /// next to the turn a bad path would waste.
    fn clientImages(a: *Agent, arena: Allocator, text: []const u8) ![]const []const u8 {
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

    /// A turn for a client that runs its own tools and remembers its own
    /// conversation. The history here only mirrors it, and holds the session
    /// id so that `/reload` finds the conversation again.
    fn runClient(a: *Agent, typed: []const u8, rewind: usize) !void {
        a.provider.status = null;
        if (a.no_tools) {
            a.body.writer.end = rewind;
            const alt = if (a.usesAgy()) "google" else if (a.usesVibe()) "mistral" else "muse";
            return a.provider.fail("{s} always has its own tools, so it can't be used without them; choose another provider, such as {s}", .{ a.config.id, alt });
        }
        var start = rewind;
        var shown = typed;
        while (true) {
            if (a.budget) |b| if (b.refusal(&a.config)) |why| {
                a.body.writer.end = start;
                return a.provider.fail("{s}", .{why});
            };
            // `shown` can point into the last round's arena.
            const text = try a.gpa.dupe(u8, shown);
            defer a.gpa.free(text);
            _ = a.scratch.reset(.{ .retain_with_limit = scratch_keep_bytes });
            const arena = a.scratch.allocator();
            const images = try a.clientImages(arena, text);
            var session, var prompt = try a.unsentPrompt(arena, false);
            a.model_requests += 1;
            if (a.out.composer != null) try a.out.beginRequest();
            var result: muse.Result = .{};
            var attempt: u8 = 0;
            var waited: u64 = 0;
            var recovered_lost = false;
            while (true) {
                a.askClient(arena, session, prompt, images, &result) catch |err| switch (err) {
                    error.Interrupted => {
                        try a.keepSession(arena, session, result.session);
                        try a.message("assistant", try std.mem.concat(arena, u8, &.{ result.text.items, "\n[interrupted by the user]" }));
                        return err;
                    },
                    error.OutOfMemory, error.WriteFailed => |e| return e,
                    else => result.failure = try std.fmt.allocPrint(arena, "couldn't run {s} ({t})", .{ if (a.usesAgy()) "agy" else if (a.usesVibe()) "vibe-acp" else "muse", err }),
                };
                if (result.completed) break;
                if (result.lost and !recovered_lost) {
                    recovered_lost = true;
                    try a.out.emit(.{ .notice = if (a.usesVibe()) "vibe-acp no longer has this session, so it starts a new one without the earlier context" else "agy no longer has this conversation, so it starts a new one without the earlier context" });
                    session, prompt = try a.unsentPrompt(arena, true);
                    result = .{};
                    continue;
                }
                if (result.retryable and attempt < a.provider.retries and result.tool_calls == 0 and result.text.items.len == 0) {
                    var random: [2]u8 = undefined;
                    a.io.random(&random);
                    const delay = provider_mod.retryDelay(attempt, result.retry_after_ms, std.mem.readInt(u16, &random, .little));
                    if (waited +| delay <= provider_mod.Provider.max_wait_ms) {
                        waited += delay;
                        attempt += 1;
                        a.provider.waitToRetryReason(result.retry_reason orelse "Client stalled", null, delay, attempt, a.out) catch |err| switch (err) {
                            error.Interrupted => {
                                try a.message("assistant", "\n[interrupted by the user]");
                                return err;
                            },
                            else => return err,
                        };
                        if (a.out.composer != null) try a.out.beginRequest();
                        result = .{};
                        continue;
                    }
                }
                break;
            }
            try a.keepSession(arena, session, result.session);
            a.tool_calls += result.tool_calls;
            if (result.context) |used| a.agy_context = used;
            if (result.window) |size| a.agy_window = size;
            if (result.tokens.input != null) if (a.trace) |t| t.recordUsage(arena, a.io, &a.config, result.tokens, null) catch |err|
                a.out.warn("usage not saved ({t})", .{err});
            if (!result.completed) {
                // Without work behind it, the prompt can simply be resent.
                if (result.tool_calls == 0) a.body.writer.end = start else try a.message("assistant", try std.mem.concat(arena, u8, &.{ result.text.items, "\n[stopped by an error]" }));
                return a.provider.fail("{s}", .{result.failure orelse "the client stopped without an answer"});
            }
            try a.message("assistant", result.text.items);
            // One client turn's final count, once. A client doesn't
            // split its tool loop into requests, so this is the finest
            // evidence it offers; guidance counts as its own request.
            a.out.finishThinking(result.settled_thinking, result.reasoning_tokens);
            if (!a.usesAgy() and !a.usesVibe() and !result.model_used) a.out.warn("muse didn't report using {s}; cin models muse-code lists its models", .{a.config.model});
            if (a.out.composer != null) a.out.modelDone(result.context orelse result.tokens.input, result.tokens.output);
            // It can't be steered mid-turn, so guidance is the next turn,
            // and waiting mail rides along with it. Without guidance a
            // session leaves mail for its prompt loop, which keeps the
            // draft; a headless run reads it here or not at all.
            const guidance = try a.out.takeSteering();
            const mail = try a.takeMail(arena, guidance.len == 0);
            if (guidance.len == 0 and mail.len == 0) {
                try a.saveAnswer(result.text.items);
                if (a.current_goal) |g| {
                    if (!interrupt.requested()) if (g.tryClarify(a.io, a.review_env, result.text.items)) |note|
                        try a.out.emit(.{ .notice = note });
                    g.checkCompletion(a.io, a.review_env, result.text.items);
                }
                return a.out.emit(.done);
            }
            start = a.body.writer.end;
            for (mail) |letter| try a.message("user", letter);
            for (guidance) |line| try a.message("user", try a.goalSteering(arena, line));
            if (mail.len > 0) start = a.body.writer.end;
            shown = try std.mem.join(arena, "\n", guidance);
        }
    }

    fn askClient(a: *Agent, arena: Allocator, session: ?[]const u8, prompt: []const u8, images: []const []const u8, result: *muse.Result) !void {
        if (@import("../tools/sandbox.zig").active != null) {
            result.failure = "this client runs its own commands, which cinnamon can't sandbox; choose another provider or start with --no-sandbox";
            return;
        }
        const agent_id = if (a.inbox) |box| box.id else "";
        const stall_ms = a.provider.acpStallMs();
        if (a.usesVibe()) return a.vibe.run(a.gpa, arena, a.io, .{
            .conversation = session,
            .model = a.config.model,
            .prompt = prompt,
            .images = images,
            .level = a.config.thinking,
            .env = a.review_env,
            .stall_ms = stall_ms,
        }, a.out, result);
        if (!a.usesAgy()) return muse.run(arena, a.io, .{
            .session = session.?,
            .model = a.config.model,
            .prompt = prompt,
            .images = images,
            .own_group = a.depth == 0,
            .sessions = a.muse_sessions,
            .effort = thinking.museEffort(a.config.thinking),
            .agent_id = agent_id,
            .stall_ms = stall_ms,
        }, a.out, result);
        const turn: antigravity.Turn = .{
            .conversation = session,
            .model = a.config.model,
            .prompt = prompt,
            .images = images,
            .own_group = a.depth == 0,
            .agent_id = agent_id,
            .level = a.config.thinking,
            .approval = if (a.agy_approval) |setting| setting.* orelse .full else .full,
            .stall_ms = stall_ms,
        };
        // agy asks permission over ACP, which takes someone to answer.
        if (a.depth == 0 and a.out.mode == .tty and a.out.composer != null)
            return a.agy.run(a.gpa, arena, a.io, turn, a.out, result);
        return antigravity.run(arena, a.io, turn, a.out, result);
    }

    /// The session and everything the user said that it hasn't seen. A new
    /// session starts with the instructions the client wouldn't know about,
    /// and has no name yet when the client is the one that picks it.
    fn unsentPrompt(a: *Agent, arena: Allocator, afresh: bool) !struct { ?[]const u8, []const u8 } {
        const raw = a.body.writer.buffered();
        const body = if (a.body_closed) raw else try std.mem.concat(arena, u8, &.{ raw, suffix });
        const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
        const items = root.object.get("messages").?.array.items;
        var session: ?[]const u8 = null;
        var parts: std.ArrayList([]const u8) = .empty;
        for (items[1..]) |item| {
            const text = item.object.get("content").?.string;
            switch (item.object.get("role").?.string[0]) {
                's' => session = std.mem.cutPrefix(u8, text, a.sessionMark()) orelse session,
                // Stopped before there was a session, so nothing was heard.
                'a' => if (session != null) parts.clearRetainingCapacity(),
                else => try parts.append(arena, text),
            }
        }
        if (afresh) session = null;
        if (session == null) {
            if (!a.usesAgy() and !a.usesVibe()) {
                session = try arena.dupe(u8, &muse.newSession(a.io));
                try a.message("system", try std.mem.concat(arena, u8, &.{ a.sessionMark(), session.? }));
            }
            try parts.insert(arena, 0, std.mem.trim(u8, items[0].object.get("content").?.string, "\n"));
        }
        return .{ session, try std.mem.join(arena, "\n\n", parts.items) };
    }

    const RequestTrace = struct {
        agent: *Agent,
        arena: Allocator,
        request: usize,
        attempt: usize = 0,
        routed: bool = false,
        hedge: ?*HedgeState = null,

        fn record(context: *anyopaque, timing: provider_mod.RequestTiming) void {
            const self: *RequestTrace = @ptrCast(@alignCast(context));
            self.attempt += 1;
            const a = self.agent;
            const config = if (timing.fallback) self.hedge.?.config.? else a.config;
            a.trace.?.recordRequest(self.arena, a.io, &config, a.depth, self.request, self.attempt, timing, if (timing.fallback) a.cacheHint(config) != .none else self.routed) catch |err|
                a.out.warn("request trace not saved ({t})", .{err});
        }
    };

    /// Parses changed call prefixes with this agent's harness, at most
    /// every 80 ms. Summarizing is linear in the script, so doing it for
    /// every token of a long call would cost real CPU; the socket wait
    /// flushes a trailing update, so coalescing can't leave it stale.
    const CallPreview = struct {
        agent: *Agent,
        reply: *Reply,
        pending: std.ArrayList(bool) = .empty,
        shown_at: i64 = 0,

        fn update(context: *anyopaque, index: usize, call: *const provider_mod.Call) anyerror!void {
            _ = call;
            const self: *CallPreview = @ptrCast(@alignCast(context));
            while (self.pending.items.len <= index) try self.pending.append(self.agent.gpa, false);
            self.pending.items[index] = true;
            try self.show(false);
        }

        fn flush(context: *anyopaque, force: bool) anyerror!void {
            const self: *CallPreview = @ptrCast(@alignCast(context));
            try self.show(force);
        }

        fn show(self: *CallPreview, force: bool) !void {
            if (std.mem.indexOfScalar(bool, self.pending.items, true) == null) return;
            const a = self.agent;
            const now: i64 = @intCast(@divTrunc(Io.Clock.awake.now(a.io).nanoseconds, std.time.ns_per_ms));
            if (!force and self.shown_at != 0 and now - self.shown_at < 80) return;
            self.shown_at = now;
            for (self.pending.items, 0..) |*pending, index| {
                if (!pending.*) continue;
                pending.* = false;
                const call = &self.reply.calls.items[index];
                var scratch: std.heap.ArenaAllocator = .init(a.gpa);
                defer scratch.deinit();
                const display = try script.previewDisplay(scratch.allocator(), call.name.items, call.arguments.items, a.harness);
                if (call.name.items.len == 0 and display.len == 0) continue;
                try a.out.updateToolPreview(index, call.id.items, call.name.items, display);
            }
        }
    };

    /// This conversation's identity, made on the first request that
    /// needs one and kept until the conversation ends.
    fn conversationId(a: *Agent) [32]u8 {
        if (a.conversation_id == null) {
            var bytes: [16]u8 = undefined;
            a.io.random(&bytes);
            a.conversation_id = std.fmt.bytesToHex(bytes, .lower);
        }
        return a.conversation_id.?;
    }

    const CacheHint = enum { none, key, ephemeral };

    // Match the actual destination, not just the provider selected before
    // a base URL override. OpenAI compatibility alone says nothing about caching.
    fn cacheHint(a: *const Agent, cfg: Config) CacheHint {
        if (!a.prompt_cache_routing) return .none;
        const eq = std.mem.eql;
        if (a.prompt_cache_rejected and eq(u8, cfg.endpoint, a.config.endpoint)) return .none;
        if (cfg.oauth) {
            if (cfg.protocol == .responses and eq(u8, cfg.id, "chatgpt") and
                eq(u8, cfg.endpoint, "https://chatgpt.com/backend-api/codex/responses")) return .key;
            return .none;
        }
        if (cfg.protocol == .responses) {
            if (eq(u8, cfg.id, "openai") and eq(u8, cfg.endpoint, "https://api.openai.com/v1/responses")) return .key;
            return .none;
        }
        if (cfg.protocol != .chat) return .none;
        if (eq(u8, cfg.id, "openrouter") and eq(u8, cfg.endpoint, "https://openrouter.ai/api/v1/chat/completions"))
            return if (std.mem.startsWith(u8, cfg.model, "anthropic/claude-")) .ephemeral else .key;
        inline for (.{ "openai", "mistral", "fireworks", "fireworks-nexus", "together" }) |id| {
            const def = comptime @import("../provider/auth.zig").find(id).?;
            if (eq(u8, cfg.id, id) and eq(u8, cfg.endpoint, def.base_url ++ "/chat/completions")) return .key;
        }
        return .none;
    }

    // Request-only: never persist the routing key in saved history.
    fn writeCacheHint(a: *Agent, w: *Io.Writer, hint: CacheHint) !void {
        if (hint == .none) return;
        try w.print(",\"prompt_cache_key\":\"{s}\"", .{a.conversationId()});
        if (hint == .ephemeral) try w.writeAll(",\"cache_control\":{\"type\":\"ephemeral\"}");
    }

    fn writePromptCacheKey(a: *Agent, w: *Io.Writer) !void {
        try a.writeCacheHint(w, a.cacheHint(a.config));
    }

    /// Where a fallback model comes from. Main owns the settings and the
    /// credentials; the agent only asks, and only once a request has
    /// already stalled, so resolving a sign-in never delays a fast one.
    pub const HedgeSource = struct {
        context: *anyopaque,
        after_ms: *const fn (*anyopaque) ?u64,
        resolve: *const fn (*anyopaque, *const Config, *?[]const u8) ?Config,
    };

    /// One request's hedge: whether a fallback can take it, what to send
    /// that fallback, and what the losing request cost.
    const HedgeState = struct {
        agent: *Agent,
        arena: Allocator,
        /// Where the conversation ends in the agent's buffer, before the
        /// closing bracket and the fields that belong to the primary.
        end: usize,
        inject_cache: bool,
        silent: bool,
        hedge: provider_mod.Hedge,
        config: ?Config = null,
        body: []const u8 = "",
        answered: bool = false,
        winner: ?spending.Spent = null,
        losers: usize = 0,
        loser_tokens: u64 = 0,
        loser_about: bool = false,
        loser_cost: ?u64 = null,
        loser_about_cost: bool = false,

        fn prepare(context: *anyopaque, arena: Allocator) anyerror!?provider_mod.Hedge.Prepared {
            const self: *HedgeState = @ptrCast(@alignCast(context));
            const a = self.agent;
            if (self.config == null) {
                var reason: ?[]const u8 = null;
                var config = a.hedge.?.resolve(a.hedge.?.context, &a.config, &reason) orelse {
                    a.noHedge(reason orelse "the fallback role couldn't be resolved");
                    return null;
                };
                // The conversation is serialized for one protocol, and a
                // reply has to go back into that same history. Moving it
                // between protocols is what /model does between turns, as
                // text, which isn't something to do quietly mid-request.
                if (isClient(config.id)) {
                    a.noHedge("the fallback runs its own client, so cinnamon can't race it");
                    return null;
                }
                if (config.protocol != a.config.protocol) {
                    a.noHedge("the fallback speaks another protocol, and this conversation is written for one");
                    return null;
                }
                if (config.protocol == .anthropic and config.oauth != a.config.oauth) {
                    a.noHedge("the fallback signs in another way, and the system prompt names who is asking");
                    return null;
                }
                // A subagent already running on the fallback has nowhere
                // faster to go, and racing itself would only cost twice.
                if (std.mem.eql(u8, config.endpoint, a.config.endpoint) and std.mem.eql(u8, config.model, a.config.model))
                    return null;
                // The fallback is answering this conversation, so a
                // provider that routes by one hears about the same one
                // rather than a fresh conversation per race.
                if (config.session_header != null) config.session = a.conversationId();
                self.body = a.hedgeBody(arena, config, self.end, self.inject_cache, self.silent) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    a.noHedge("this conversation couldn't be rewritten for another model");
                    return null;
                };
                self.config = config;
            }
            // Checked at the threshold rather than with the primary,
            // because other agents may have spent the limit meanwhile.
            // An unpriced fallback under a cost limit declines here too.
            if (a.budget) |b| if (b.active()) if (b.refusal(&self.config.?)) |why| {
                a.noHedge(why);
                return null;
            };
            return .{ .config = self.config.?, .body = self.body };
        }

        fn lost(context: *anyopaque, fallback: bool, reply: *const Reply, body: []const u8) void {
            const self: *HedgeState = @ptrCast(@alignCast(context));
            const a = self.agent;
            const config = if (fallback) self.config.? else a.config;
            const used = if (a.budget) |b| b.record(&config, reply, body, false) else spending.measure(&config, reply, body, false);
            self.losers += 1;
            self.loser_tokens +|= used.tokens;
            self.loser_about = self.loser_about or used.about;
            if (used.cost) |cost| {
                if (self.losers == 1 or self.loser_cost != null)
                    self.loser_cost = (self.loser_cost orelse 0) +| cost;
                self.loser_about_cost = self.loser_about_cost or used.about_cost;
            } else self.loser_cost = null;
            // Reported counts belong in the usage log even for a request
            // that was cancelled, since the provider may charge for them.
            var tokens = reply.tokens;
            if (config.protocol == .anthropic) tokens.finish(true);
            const reported = tokens.input != null or tokens.output != null or tokens.total != null or
                tokens.cache_read != null or tokens.cache_write != null;
            if (reported) if (a.trace) |t| t.recordUsage(self.arena, a.io, &config, tokens, reply.tier) catch {};
        }

        fn winnerConfig(self: *const HedgeState) Config {
            return if (self.hedge.fallback_won) self.config.? else self.agent.config;
        }

        fn notice(self: *HedgeState) void {
            if (self.hedge.races == 0) return;
            const a = self.agent;
            var text: Io.Writer.Allocating = .init(self.arena);
            const w = &text.writer;
            w.writeAll("hedged after ") catch return;
            if (self.hedge.after_ms % 1000 == 0)
                w.print("{d}s", .{self.hedge.after_ms / 1000}) catch return
            else
                w.print("{d}ms", .{self.hedge.after_ms}) catch return;
            w.writeAll(" without a first token") catch return;
            if (self.hedge.races > 1) w.print(", {d} times", .{self.hedge.races}) catch return;
            w.writeAll(": ") catch return;
            if (self.answered) {
                const config = self.winnerConfig();
                w.print("{s}/{s} answered first", .{ config.id, config.model }) catch return;
                if (self.winner) |used| w.print(" using {s}{d} tokens", .{ if (used.about) "about " else "", used.tokens }) catch return;
            } else w.writeAll("neither model finished") catch return;
            if (self.losers > 0) {
                w.print("; the cancelled request used {s}{d} tokens", .{
                    if (self.loser_about) "about " else "", self.loser_tokens,
                }) catch return;
                if (self.loser_cost) |cost|
                    w.print(" ({s}${d:.4})", .{ if (self.loser_about_cost) "about " else "", @as(f64, @floatFromInt(cost)) / 1e9 }) catch return;
            } else w.writeAll("; nothing else was charged for") catch return;
            a.out.emit(.{ .notice = text.written() }) catch {};
        }
    };

    fn noHedge(a: *Agent, why: []const u8) void {
        if (a.hedge_warned) return;
        a.hedge_warned = true;
        a.out.warn("hedging is on, but {s}", .{why});
    }

    /// This conversation as another model of the same protocol may read
    /// it. Built only once a request has stalled, because stripping the
    /// reasoning that's signed to the primary means parsing the history,
    /// and a prompt request shouldn't pay for insurance it didn't use.
    fn hedgeBody(a: *Agent, arena: Allocator, config: Config, end: usize, inject_cache: bool, silent: bool) ![]const u8 {
        const body = a.body.writer.buffered();
        var named: Io.Writer.Allocating = .init(arena);
        try json.string(&named.writer, a.config.model);
        const from = "{\"model\":".len + named.written().len;
        // The cache mark went into the agent's own buffer in place, over
        // the conversation's last three bytes, so the copy puts them back.
        var sent = try arena.dupe(u8, body[a.prefix_len..end]);
        if (inject_cache) @memcpy(sent[sent.len - 3 ..], "}]}");
        const kept = try stripReasoning(arena, sent);
        var out: Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        try w.writeAll("{\"model\":");
        try json.string(w, config.model);
        if (cacheApiSystem(a.config) != cacheApiSystem(config)) {
            // A proxy may accept only a plain system string. Re-encode the
            // prefix for the destination without touching conversation history.
            const prefix = try std.mem.concat(arena, u8, &.{ body[0..a.prefix_len], "]}" });
            const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, prefix, .{});
            const system = root.object.get("system").?;
            const text = if (system == .string) system.string else system.array.items[0].object.get("text").?.string;
            try a.writeAnthropicPrefix(w, config, text);
        } else try w.writeAll(body[from..a.prefix_len]);
        if (config.protocol == .anthropic and std.mem.endsWith(u8, kept, "}]}")) {
            try w.writeAll(kept[0 .. kept.len - 3]);
            try w.writeAll(",\"cache_control\":{\"type\":\"ephemeral\"}}]}]");
        } else {
            try w.writeAll(kept);
            try w.writeByte(']');
        }
        try a.writeCacheHint(w, a.cacheHint(config));
        // The fallback's own cap, mode and thinking, never the primary's:
        // each belongs to one model. A cap the user chose still holds.
        if (limits.field(config.id, config.protocol)) |name| if (a.max_tokens orelse limits.initial(config.id, config.protocol, config.model)) |n|
            try w.print(",\"{t}\":{d}", .{ name, n });
        const ask_usage = config.protocol == .chat and (a.trace != null or (a.budget != null and a.budget.?.active()) or a.out.showsStats() or (a.out.composer != null and !silent and config.thinking == .auto) or (a.no_tools and a.out.mode == .json));
        if (ask_usage) try w.writeAll(",\"stream_options\":{\"include_usage\":true}");
        try w.writeAll(config.mode_fields);
        try w.writeAll(config.thinking_fields);
        try w.writeByte('}');
        return secrets.scrubRequest(arena, out.written());
    }

    fn request(a: *Agent, arena: Allocator, reply: *Reply) !void {
        // Compaction and tool turns belong to the conversation they
        // serve, so every request here names the same one.
        if (a.config.session_header != null) a.provider.setSession(a.conversationId());
        if (a.budget) |b| if (b.refusal(&a.config)) |why| {
            a.provider.status = null;
            return a.provider.fail("{s}", .{why});
        };
        const w = &a.body.writer;
        const end = w.end;
        const inject_cache = a.config.protocol == .anthropic and
            std.mem.endsWith(u8, w.buffered(), "}]}");
        defer {
            w.end = end;
            if (inject_cache) @memcpy(w.buffer[end - 3 .. end], "}]}");
        }
        a.model_requests += 1;
        a.answered_by = null;
        var hedge_state: ?HedgeState = null;
        if (a.hedge) |source| if (!a.usesClient()) if (source.after_ms(source.context)) |after| {
            hedge_state = .{
                .agent = a,
                .arena = arena,
                .end = end,
                .inject_cache = inject_cache,
                .silent = reply.silent,
                .hedge = .{ .after_ms = after, .context = undefined, .prepare = HedgeState.prepare, .lost = HedgeState.lost },
            };
            hedge_state.?.hedge.context = &hedge_state.?;
        };
        defer if (hedge_state) |*st| st.notice();
        var request_trace: RequestTrace = .{ .agent = a, .arena = arena, .request = a.model_requests, .hedge = if (hedge_state) |*st| st else null };
        const sink: ?provider_mod.TimingSink = if (a.trace != null)
            .{ .context = &request_trace, .record = RequestTrace.record }
        else
            null;
        // Headless and JSON keep completed events only; a terminal and a
        // subagent's parent can both show the call while it arrives.
        var preview: CallPreview = .{ .agent = a, .reply = reply };
        defer preview.pending.deinit(a.gpa);
        const calls: ?provider_mod.CallHook = if (!reply.silent and !a.no_tools and
            (a.out.mode == .agent or (a.out.mode == .tty and a.out.composer != null)))
            .{ .context = &preview, .update = CallPreview.update, .flush = CallPreview.flush }
        else
            null;
        // Usage is optional, so it stays out of the cached conversation
        // prefix. Strict chat endpoints can reject unknown fields with a
        // generic 400 or 422; retry that validation failure once without
        // it, rather than maintaining a provider allowlist that custom and
        // local endpoints wouldn't fit anyway.
        // The footer also needs it on auto, stats shown or not: reasoning
        // tokens may be the only evidence of the level a provider chose.
        // The thinking fields themselves stay exactly as auto left them.
        var ask_usage = a.config.protocol == .chat and (a.trace != null or (a.budget != null and a.budget.?.active()) or a.out.showsStats() or (a.out.composer != null and !reply.silent and a.config.thinking == .auto) or (a.no_tools and a.out.mode == .json)) and !a.stream_options_rejected;
        const asked_usage = ask_usage;
        var cap = a.cap;
        if (inject_cache) {
            w.end = end - 3;
            try w.writeAll(",\"cache_control\":{\"type\":\"ephemeral\"}}]}]");
        } else try w.writeByte(']');
        var omit_key = false;
        // Mode and thinking fields and the cap follow the conversation,
        // so changing any of them leaves the cached prefix alone.
        const fields = w.end;
        while (true) {
            w.end = fields;
            const hint = if (omit_key) CacheHint.none else a.cacheHint(a.config);
            try a.writeCacheHint(w, hint);
            request_trace.routed = hint != .none;
            if (limits.field(a.config.id, a.config.protocol)) |name| if (a.max_tokens orelse cap) |n|
                try w.print(",\"{t}\":{d}", .{ name, n });
            if (ask_usage) try w.writeAll(",\"stream_options\":{\"include_usage\":true}");
            try w.writeAll(a.config.mode_fields);
            try w.writeAll(a.config.thinking_fields);
            try w.writeByte('}');
            if (hedge_state) |*st| st.hedge.fallback_won = false;
            a.body_closed = true;
            defer a.body_closed = false;
            a.provider.stream(arena, try secrets.scrubRequest(arena, w.buffered()), reply, a.out, sink, calls, if (hedge_state) |*st| &st.hedge else null) catch |err| {
                if (a.budget) |b| if (a.provider.status == 200 or (a.provider.status == null and a.provider.sent)) {
                    const config = if (hedge_state) |*st| st.winnerConfig() else a.config;
                    const sent = if (hedge_state) |*st| if (st.hedge.fallback_won) st.body else w.buffered() else w.buffered();
                    _ = b.record(&config, reply, sent, false);
                };
                if (err != error.Provider) return err;
                const status = a.provider.status orelse 0;
                // Retry only a pre-stream validation refusal naming this field.
                // Do not drop usage or alter the output cap on its behalf.
                if (hint != .none and a.provider.cache_key_refused) {
                    omit_key = true;
                    continue;
                }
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
        const fallback_won = if (hedge_state) |*st| st.hedge.fallback_won else false;
        const winner = if (hedge_state) |*st| st.winnerConfig() else a.config;
        if (hedge_state) |*st| st.answered = true;
        if (fallback_won) a.answered_by = winner;
        if (a.budget) |b| {
            const used = b.record(&winner, reply, if (fallback_won) hedge_state.?.body else w.buffered(), true);
            if (hedge_state) |*st| st.winner = used;
        } else if (hedge_state) |*st| if (st.hedge.races > 0) {
            st.winner = spending.measure(&winner, reply, if (fallback_won) st.body else w.buffered(), true);
        };
        // Only a request that worked teaches anything: a context-length 400
        // fails every way and shouldn't change the rest of the session. A
        // fallback's success teaches nothing about the primary either.
        if (omit_key and !fallback_won) {
            a.prompt_cache_rejected = true;
            a.out.warn("provider rejected the prompt cache hint; continuing without it", .{});
        }
        if (asked_usage and !ask_usage and !fallback_won) a.stream_options_rejected = true;
        if (cap != a.cap and !fallback_won) {
            a.cap = cap;
            a.cap_floor = null;
        }
        if (winner.mode_expect) |wanted| if (reply.tier) |served| if (!a.tier_noticed and !modes.matches(winner.id, wanted, served)) {
            a.tier_noticed = true;
            a.out.warn("asked for {s} mode, but the provider reported {s}", .{ winner.mode.name(), served });
        };
        if (reply.tokens.input) |n| if (n > 0) {
            if (!fallback_won) a.measured = .{ .tokens = n, .bytes = end };
            a.out.contextUsed(n +| (reply.tokens.output orelse 0));
        };
        // The stream's usage objects are cumulative and `Reply` kept the
        // last, so this request closes exactly once here. Silent work
        // (compaction) isn't the user's turn, even mid-turn.
        if (!reply.silent) {
            // Anthropic always marks thinking with a block, even when
            // it omits the text, so no block means Auto chose not to
            // think. Other protocols can hide reasoning entirely.
            const thought = for (reply.segments.items) |seg| {
                if (seg.kind == .thinking or seg.kind == .redacted) break true;
            } else false;
            const settled: ?thinking.Level = reply.settled_thinking orelse
                if (a.config.protocol == .anthropic and !thought) .off else null;
            a.out.finishThinking(settled, reply.tokens.reasoning);
        }
        if (a.trace) |t| t.recordUsage(arena, a.io, &winner, reply.tokens, reply.tier) catch |err|
            a.out.warn("usage not saved ({t})", .{err});
        if (fallback_won) {
            // The fallback's reasoning is signed to it, and the next
            // request goes back to the primary. Its text and calls stay;
            // the thinking that produced them can't.
            reply.reasoning.clearRetainingCapacity();
            reply.reasoning_details.clearRetainingCapacity();
            for (reply.calls.items) |*c| c.extra = "";
            for (reply.segments.items) |*seg| switch (seg.kind) {
                .thinking, .redacted, .reasoning => {
                    seg.text.clearRetainingCapacity();
                    seg.signature.clearRetainingCapacity();
                },
                else => {},
            };
        }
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
        if (a.usesAgy()) return a.agy_context;
        return a.tokensForBytes(a.body.writer.end);
    }

    fn tokensForBytes(a: *const Agent, bytes: usize) u64 {
        if (a.measured) |m| {
            const scale = @as(f64, @floatFromInt(m.tokens)) / @as(f64, @floatFromInt(m.bytes));
            return @intFromFloat(@round(scale * @as(f64, @floatFromInt(bytes))));
        }
        return (@as(u64, @intCast(bytes)) + 3) / 4;
    }

    /// Sizes the conversation by source. It reads the serialized request
    /// back only when asked, so turns carry no bookkeeping for it.
    pub fn contextUse(a: *Agent, arena: Allocator) !Context {
        var c: Context = .{};
        const raw = a.body.writer.buffered();
        const body = if (a.body_closed) raw else try std.mem.concat(arena, u8, &.{ raw, suffix });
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
        // Clean here as well as in the request, so saved sessions are too.
        var clean: std.heap.ArenaAllocator = .init(a.gpa);
        defer clean.deinit();
        const text = if (content.len > 0) try secrets.scrub(clean.allocator(), content) else "[no response]";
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
                try a.imageBlock(kind, bytes);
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

    fn imageBlock(a: *Agent, kind: image.Kind, bytes: []const u8) !void {
        const w = &a.body.writer;
        switch (a.config.protocol) {
            .chat => try w.print("{{\"type\":\"image_url\",\"image_url\":{{\"url\":\"data:{s};base64,", .{kind.mime()}),
            .anthropic => try w.print("{{\"type\":\"image\",\"source\":{{\"type\":\"base64\",\"media_type\":\"{s}\",\"data\":\"", .{kind.mime()}),
            .responses => try w.print("{{\"type\":\"input_image\",\"image_url\":\"data:{s};base64,", .{kind.mime()}),
        }
        try std.base64.standard.Encoder.encodeWriter(w, bytes);
        try w.writeAll(if (a.config.protocol == .responses) "\"}" else "\"}}");
    }

    /// A result's text, followed by its picture where the protocol takes
    /// one there.
    fn resultContent(a: *Agent, result: tools.Result) !void {
        const w = &a.body.writer;
        const bytes = result.image orelse return json.string(w, result.text);
        const kind = image.sniff(bytes) orelse return json.string(w, result.text);
        try w.writeAll(if (a.config.protocol == .responses) "[{\"type\":\"input_text\",\"text\":" else "[{\"type\":\"text\",\"text\":");
        try json.string(w, result.text);
        try w.writeAll("},");
        try a.imageBlock(kind, bytes);
        try w.writeByte(']');
    }

    fn toolResults(a: *Agent, reply: *Reply, results: []const tools.Result) !void {
        const w = &a.body.writer;
        switch (a.config.protocol) {
            .chat => {
                var pictured = false;
                for (reply.calls.items, results) |*c, result| {
                    try a.separator();
                    try w.writeAll("{\"role\":\"tool\",\"tool_call_id\":");
                    try json.string(w, c.id.items);
                    try w.writeAll(",\"content\":");
                    try json.string(w, result.text);
                    try w.writeByte('}');
                    if (result.image != null) pictured = true;
                }
                // Tool messages here hold text only, so pictures follow them.
                if (!pictured) return;
                try a.separator();
                try w.writeAll("{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":");
                try json.string(w, compaction.image_note);
                try w.writeByte('}');
                for (results) |result| {
                    const bytes = result.image orelse continue;
                    const kind = image.sniff(bytes) orelse continue;
                    try w.writeByte(',');
                    try a.imageBlock(kind, bytes);
                }
                try w.writeAll("]}");
            },
            .anthropic => {
                try a.separator();
                try w.writeAll("{\"role\":\"user\",\"content\":[");
                for (reply.calls.items, results, 0..) |*c, result, i| {
                    if (i > 0) try w.writeByte(',');
                    try w.writeAll("{\"type\":\"tool_result\",\"tool_use_id\":");
                    try json.string(w, c.id.items);
                    try w.print(",\"is_error\":{},\"content\":", .{!result.ok});
                    try a.resultContent(result);
                    try w.writeByte('}');
                }
                try w.writeAll("]}");
            },
            .responses => for (reply.calls.items, results) |*c, result| {
                try a.separator();
                try w.writeAll("{\"type\":\"function_call_output\",\"call_id\":");
                try json.string(w, c.id.items);
                try w.writeAll(",\"output\":");
                try a.resultContent(result);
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
        .user_agent = "sairen-test",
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

    // The API key path caches the system without the subscription identity.
    var api_cfg = oauth_cfg;
    api_cfg.id = "anthropic";
    api_cfg.oauth = false;
    var api_agent = try Agent.init(testing.allocator, testing.io, &dummy_provider, &out, api_cfg, 0, .{ .harness = .a });
    defer api_agent.deinit();
    try api_agent.message("user", "hello");
    const aw = &api_agent.body.writer;
    const aend = aw.end;
    aw.end = aend - 3;
    try aw.writeAll(",\"cache_control\":{\"type\":\"ephemeral\"}}]}]}");
    try testing.expect(try std.json.validate(testing.allocator, aw.buffered()));
    try testing.expectEqual(3, std.mem.count(u8, aw.buffered(), "\"cache_control\""));
    try testing.expect(std.mem.find(u8, aw.buffered(), "You are Claude Code") == null);
    var proxy = api_cfg;
    proxy.endpoint = "https://proxy.invalid/messages";
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = try api_agent.hedgeBody(arena.allocator(), proxy, aend, true, true);
    try testing.expect(try std.json.validate(testing.allocator, body));
    try testing.expect(std.mem.find(u8, body, "\"system\":\"") != null);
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

test "automatic shake only commits when it buys headroom, without a model request" {
    const testing = std.testing;
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var buf: [128]u8 = undefined;
    var sink: Io.Writer.Discarding = .init(&buf);
    var window: u64 = 100000;
    var out: Output = .{ .mode = .text, .out = &sink.writer, .err = &sink.writer, .allocator = testing.allocator, .window = .{ .ctx = &window, .get = struct {
        fn get(ctx: *anyopaque) ?u64 {
            return @as(*u64, @ptrCast(@alignCast(ctx))).*;
        }
    }.get } };
    var provider: Provider = undefined;
    const large = try arena.alloc(u8, 100000);
    @memset(large, 120);
    for ([_]@FieldType(Config, "protocol"){ .chat, .anthropic, .responses }) |protocol| {
        var a = try Agent.init(testing.allocator, testing.io, &provider, &out, .{
            .id = "test",
            .model = "mock",
            .endpoint = "",
            .models_url = "",
            .base_url = "",
            .protocol = protocol,
            .oauth = false,
            .headers = &.{},
            .user_agent = "test",
        }, 0, .{});
        defer a.deinit();
        try a.message("user", "keep me");
        for (0..3) |i| {
            var reply: Reply = .{};
            try reply.calls.append(arena, .{});
            try reply.calls.items[0].name.appendSlice(arena, "execute");
            try reply.calls.items[0].arguments.appendSlice(arena, "{}");
            try a.assistant(arena, &reply);
            try a.toolResults(&reply, &.{.{ .ok = true, .text = if (i == 0) large else "recent" }});
        }
        a.measured = .{ .tokens = 82000, .bytes = a.body.writer.end };
        const old = try arena.dupe(u8, a.history());
        try testing.expect(!try a.shake(1));
        try testing.expectEqualStrings(old, a.history());
        var setting: ?Compaction = .off;
        a.compact_setting = &setting;
        try testing.expect(!try a.autoCompact(true));
        try testing.expectEqualStrings(old, a.history());
        setting = .auto;
        try testing.expect(try a.autoCompact(true));
        try testing.expect(a.contextTokens() <= 70000);
        try testing.expectEqual(2, std.mem.count(u8, a.history(), "recent"));
        setting = .shake;
        a.measured = .{ .tokens = 97000, .bytes = a.body.writer.end };
        try testing.expect(!try a.autoCompact(true));
        try testing.expectEqual(0, a.model_requests);
        _ = try a.contextUse(arena);
    }
}

test "added context never becomes the request a compaction carries" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sink_buf: [64]u8 = undefined;
    var sink: Io.Writer.Discarding = .init(&sink_buf);
    var out: Output = .{ .mode = .text, .out = &sink.writer, .err = &sink.writer, .allocator = testing.allocator };
    var dummy_provider: Provider = undefined;
    const filler: [400]u8 = comptime @splat('x');
    for ([_]@FieldType(Config, "protocol"){ .chat, .anthropic, .responses }) |protocol| {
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
        }, 0, .{});
        defer a.deinit();
        try a.message("user", "fix the parser");
        try a.message("assistant", "On it.");
        try a.addContext("I ran this command in the terminal:\nls\n\nOutput:\n" ++ filler);
        for ([_]inbox_mod.Message{ .{ .text = "hi" }, .{ .job = "build", .text = "ended" }, .{ .id = "ab", .name = "scout", .text = "found it" } }) |mail|
            try a.message("user", try mail.prompt(arena, "m.inbox"));
        try a.message("assistant", &filler);
        try testing.expectEqualStrings("fix the parser", (try compaction.cut(arena, a.history())).request);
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
    const images = try a.clientImages(arena, "see [Image 0123456789abcdef.png] [Image " ++ real ++
        "] [Image " ++ corrupt ++ "] [Image " ++ real ++ "]");
    const path = try std.fs.path.join(arena, &.{ dir, real });
    try testing.expectEqual(2, images.len);
    for (images) |given| try testing.expectEqualStrings(path, given);
    try testing.expect(std.mem.find(u8, written.written(), "image 0123456789abcdef.png not sent (FileNotFound)") != null);
    try testing.expect(std.mem.find(u8, written.written(), "image " ++ corrupt ++ " not sent (not a supported image)") != null);
}

test "idle agent releases scratch and oversized body without losing live bytes" {
    const testing = std.testing;
    var sink_buf: [64]u8 = undefined;
    var sink: Io.Writer.Discarding = .init(&sink_buf);
    var out: Output = .{ .mode = .text, .out = &sink.writer, .err = &sink.writer, .allocator = testing.allocator };
    var provider: Provider = undefined;
    var a = try Agent.init(testing.allocator, testing.io, &provider, &out, .{
        .id = muse.id,
        .model = "mock",
        .endpoint = "",
        .models_url = "",
        .base_url = "",
        .protocol = .chat,
        .oauth = false,
        .headers = &.{},
        .user_agent = "test",
    }, 0, .{ .no_tools = true });
    defer a.deinit();
    const prefix = try testing.allocator.dupe(u8, a.body.written());
    defer testing.allocator.free(prefix);
    try a.saveAnswer(try a.scratch.allocator().dupe(u8, "final verdict"));
    _ = a.scratch.reset(.free_all);
    try testing.expectEqualStrings("final verdict", a.answer.?);

    // Muse rejects no-tools locally, without a network request or process.
    _ = try a.scratch.allocator().alloc(u8, 256 * 1024);
    try testing.expectError(error.Provider, a.run(a.answer.?));
    try testing.expectEqual(0, a.scratch.queryCapacity());
    try testing.expect(a.answer == null);
    try a.addContext("keep me");
    const saved = try testing.allocator.dupe(u8, a.history());
    defer testing.allocator.free(saved);
    try a.body.ensureUnusedCapacity(256 * 1024);
    try a.restore(a.history(), 7);
    try testing.expectEqualStrings(saved, a.history());
    try testing.expectEqual(a.body.writer.end, a.body.writer.buffer.len);
    try a.body.writer.splatByteAll(32, 256 * 1024);
    a.newConversation();
    try testing.expectEqualStrings(prefix, a.body.written());
    try testing.expectEqual(prefix.len, a.body.writer.buffer.len);
    try a.addContext("keep me");
    try testing.expectEqualStrings(saved, a.history());
}

test "prompt cache routing defaults on, stable per conversation and restricted to official endpoints" {
    const testing = std.testing;
    var provider: Provider = undefined;
    var out: Output = undefined;
    const chat = "https://api.openai.com/v1/chat/completions";
    const responses = "https://api.openai.com/v1/responses";
    var a = try Agent.init(testing.allocator, testing.io, &provider, &out, .{
        .id = "openai",
        .model = "one",
        .endpoint = chat,
        .models_url = "",
        .base_url = "https://api.openai.com/v1",
        .protocol = .chat,
        .headers = &.{},
    }, 0, .{ .system_prompt = "test", .no_tools = true });
    defer a.deinit();
    var buf: [128]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try testing.expect(a.prompt_cache_routing);
    inline for (.{ "mistral", "together", "fireworks", "fireworks-nexus", "openrouter" }) |id| {
        var cfg = a.config;
        cfg.id = id;
        cfg.endpoint = comptime @import("../provider/auth.zig").find(id).?.base_url ++ "/chat/completions";
        if (comptime std.mem.eql(u8, id, "openrouter")) {
            try testing.expect(a.cacheHint(cfg) == .key);
            cfg.model = "anthropic/claude-sonnet-4.6";
            try a.writeCacheHint(&w, a.cacheHint(cfg));
            try testing.expect(std.mem.find(u8, w.buffered(), "\"cache_control\":{\"type\":\"ephemeral\"}") != null);
            w.end = 0;
            try testing.expect(a.cacheHint(cfg) == .ephemeral);
        } else try testing.expect(a.cacheHint(cfg) == .key);
        cfg.endpoint = "https://proxy.invalid/chat/completions";
        try testing.expect(a.cacheHint(cfg) == .none);
    }
    a.prompt_cache_routing = false;
    try a.writePromptCacheKey(&w);
    try testing.expectEqual(0, w.end);
    a.prompt_cache_routing = true;
    try a.message("user", "first");
    try a.writePromptCacheKey(&w);
    const first = a.conversation_id.?;
    const expected = ",\"prompt_cache_key\":\"" ++ first ++ "\"";
    try testing.expectEqualStrings(expected, w.buffered());
    w.end = 0;
    try a.message("user", "second");
    try a.writePromptCacheKey(&w);
    try testing.expectEqualStrings(expected, w.buffered());
    w.end = 0;
    a.newConversation();
    try a.message("user", "first");
    try a.writePromptCacheKey(&w);
    try testing.expect(!std.mem.eql(u8, expected, w.buffered()));
    w.end = 0;
    for ([_][]const u8{ "http://api.openai.com/v1/chat/completions", chat ++ "/extra", "https://api.openai.com.example/v1/chat/completions", responses }) |endpoint| {
        a.config.endpoint = endpoint;
        try a.writePromptCacheKey(&w);
    }
    a.config.endpoint = responses;
    a.config.protocol = .responses;
    for ([_][]const u8{ "custom", "chatgpt" }) |id| {
        a.config.id = id;
        try a.writePromptCacheKey(&w);
    }
    a.config.id = "openai";
    a.config.oauth = true;
    try a.writePromptCacheKey(&w);
    try testing.expectEqual(0, w.end);
    a.config.oauth = false;
    try a.writePromptCacheKey(&w);
    try testing.expectEqual(expected.len, w.end);
    w.end = 0;
    const codex = "https://chatgpt.com/backend-api/codex/responses";
    a.config.id = "chatgpt";
    a.config.endpoint = codex;
    try a.writePromptCacheKey(&w); // missing OAuth
    a.config.oauth = true;
    a.config.protocol = .chat;
    try a.writePromptCacheKey(&w);
    a.config.protocol = .responses;
    a.config.endpoint = codex ++ "?proxy=1";
    try a.writePromptCacheKey(&w);
    a.config.endpoint = codex;
    a.config.id = "custom";
    try a.writePromptCacheKey(&w);
    try testing.expectEqual(0, w.end);
    a.config.id = "chatgpt";
    try a.writePromptCacheKey(&w);
    try testing.expectEqual(expected.len, w.end);
    try testing.expect(std.mem.find(u8, a.history(), &a.conversation_id.?) == null);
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
    a.recent_edits.remember(&.{"example.zig"}, 1);
    config.model = "two";
    try testing.expect((try a.switchModel(config)).cold);
    try testing.expect(std.mem.startsWith(u8, a.body.writer.buffered(), "{\"model\":\"two\""));
    try testing.expect(std.mem.find(u8, a.history(), "remember me") != null);
    try testing.expectEqual(1, a.recent_edits.count);
    config.protocol = .anthropic;
    config.model = "three";
    try testing.expect((try a.switchModel(config)).as_text);
    try testing.expectEqualStrings("three", a.config.model);
    try testing.expect(std.mem.find(u8, a.history(), "remember me") != null);
    var parsed: std.heap.ArenaAllocator = .init(testing.allocator);
    defer parsed.deinit();
    // The new request is whole JSON in either direction.
    _ = try a.contextUse(parsed.allocator());
    config.protocol = .responses;
    try testing.expect((try a.switchModel(config)).as_text);
    _ = try a.contextUse(parsed.allocator());
    config.protocol = .anthropic;
    _ = try a.switchModel(config);
    try testing.expect(!(try a.switchModel(config)).cold);
    a.newConversation();
    config.model = "four";
    try testing.expect(!(try a.switchModel(config)).cold);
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
    _ = try a.switchModel(config);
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
    // Muse Code skips sairen's prompt, and its own tells it to draw with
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
    // Not the rest of sairen's prompt: those tools aren't Muse's to call.
    try testing.expect(std.mem.find(u8, system, "execute's optional mmd") == null);
    try testing.expect(std.mem.find(u8, system, "m.parallel") == null);
}

test "ChatGPT cache refusal retries unkeyed once and records only routing flags" {
    if (@import("platform").is_windows) return error.SkipZigTest; // mock python3 loopback helper uses POSIX line endings/port
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    // The agent sees the production config. Only the transport is pointed at
    // loopback; there is no way for a custom endpoint to opt itself in.
    const config: Config = .{
        .id = "chatgpt",
        .model = "mock",
        .protocol = .responses,
        .oauth = true,
        .base_url = "https://chatgpt.com/backend-api",
        .models_url = "",
        .headers = &.{},
        .endpoint = "https://chatgpt.com/backend-api/codex/responses",
    };
    var mock = try std.process.spawn(t.io, .{ .stdout = .pipe, .argv = &.{
        "python3", "-I", "-c",
        \\import http.server, json
        \\class Handler(http.server.BaseHTTPRequestHandler):
        \\    def log_message(self,*args): pass
        \\    def do_POST(self):
        \\        data = json.loads(self.rfile.read(int(self.headers['content-length'])))
        \\        key = data.pop('prompt_cache_key', None)
        \\        if server.count == 0:
        \\            assert len(key) == 32
        \\            server.initial = data
        \\            self.send_response(422)
        \\            payload = b'{"error":{"param":"prompt_cache_key","message":"Unknown field"}}'
        \\        else:
        \\            assert key is None
        \\            if server.count == 1: assert data == server.initial
        \\            self.send_response(200)
        \\            payload = b'data: {"type":"response.completed"}\n\n'
        \\        server.count += 1
        \\        self.send_header('Content-Length',str(len(payload)))
        \\        self.end_headers()
        \\        self.wfile.write(payload)
        \\server = http.server.HTTPServer(('127.0.0.1',0),Handler)
        \\server.count = 0
        \\print(server.server_port,flush=True)
        \\while server.count < 3: server.handle_request()
    } });
    defer mock.kill(t.io);
    var port_buf: [64]u8 = undefined;
    var ports = mock.stdout.?.readerStreaming(t.io, &port_buf);
    const port = (try ports.interface.takeDelimiter('\n')) orelse return error.NoMockPort;
    var local = config;
    local.endpoint = try std.fmt.allocPrint(arena, "http://127.0.0.1:{s}/", .{port});
    var provider = try Provider.init(t.allocator, arena, t.io, local);
    defer provider.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(arena);
    try env.put("XDG_STATE_HOME", try tmp.dir.realPathFileAlloc(t.io, ".", arena));
    var trace = Trace.init(t.io, &env, false).?;
    defer trace.deinit(t.io);
    var discard_buf: [512]u8 = undefined;
    var discard: Io.Writer.Discarding = .init(&discard_buf);
    var out: Output = .{ .mode = .text, .out = &discard.writer, .err = &discard.writer, .allocator = arena };
    var a = try Agent.init(t.allocator, t.io, &provider, &out, config, 0, .{ .no_tools = true, .prompt_cache_routing = true, .trace = &trace });
    defer a.deinit();
    for ([_][]const u8{ "one", "two" }) |text| {
        try a.message("user", text);
        var reply: Reply = .{};
        try a.request(arena, &reply);
        try t.expect(a.prompt_cache_rejected);
    }
    const record = try tmp.dir.readFileAlloc(t.io, "sairen/requests/" ++ trace.agent_id ++ ".jsonl", arena, .limited(16384));
    try t.expectEqual(1, std.mem.count(u8, record, "\"prompt_cache_routed\":true"));
    try t.expectEqual(2, std.mem.count(u8, record, "\"prompt_cache_routed\":false"));
    try t.expect(std.mem.find(u8, record, &a.conversation_id.?) == null);

    const first = a.conversation_id.?;
    var next = config;
    next.model = "other";
    _ = try a.switchModel(next);
    try t.expectEqualStrings(&first, &a.conversation_id.?);
    next.id = "openai";
    next.oauth = false;
    next.endpoint = "https://api.openai.com/v1/responses";
    _ = try a.switchModel(next);
    try t.expect(a.conversation_id == null);
    try t.expect(!a.prompt_cache_rejected);
}

test "a pictured tool result is valid JSON in every protocol" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sink_buf: [64]u8 = undefined;
    var sink: Io.Writer.Discarding = .init(&sink_buf);
    var out: Output = .{ .mode = .text, .out = &sink.writer, .err = &sink.writer, .allocator = testing.allocator };
    var dummy_provider: Provider = undefined;
    for ([_]@FieldType(Config, "protocol"){ .chat, .anthropic, .responses }) |protocol| {
        var a = try Agent.init(testing.allocator, testing.io, &dummy_provider, &out, .{
            .id = "t", .model = "m", .endpoint = "http://localhost", .models_url = "", .base_url = "", .protocol = protocol, .headers = &.{}, .user_agent = "t",
        }, 0, .{});
        defer a.deinit();
        var reply: Reply = .{};
        var call: @TypeOf(reply.calls.items[0]) = .{};
        try call.id.appendSlice(arena, "1");
        try reply.calls.append(arena, call);
        const start = a.body.writer.end;
        try a.toolResults(&reply, &.{.{ .ok = true, .text = "shot.png", .image = "\x89PNG\r\n\x1a\nxx" }});
        const written = std.mem.trimStart(u8, a.body.writer.buffered()[start..], ",");
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, try std.mem.concat(arena, u8, &.{ "[", written, "]" }), .{});
        try testing.expectEqual(@as(usize, if (protocol == .chat) 2 else 1), parsed.array.items.len);
        try testing.expect(std.mem.find(u8, written, "iVBORw0KGgp4eA==") != null);
    }
}
