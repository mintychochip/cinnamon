//! Interactive mcode session: local commands and agent turns.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tui = @import("tui");
const Writer = std.Io.Writer;
const interrupt = @import("../core/interrupt.zig");
const tools = @import("../tools/tools.zig");
const reload = @import("reload.zig");
const Project = @import("project.zig").Project;
const modes = @import("../provider/modes.zig");
const goal_mod = @import("../agent/goal.zig");
const Goal = goal_mod.Goal;
const inbox = @import("../agent/inbox.zig");
const Agent = @import("../agent/agent.zig").Agent;
const Auth = @import("../provider/auth.zig").Auth;
const Settings = @import("../config/settings.zig").Settings;
const SettingsOverlay = @import("settings_overlay.zig").Overlay;
const theme = @import("theme.zig");
const usage = @import("../core/usage.zig");
const image = @import("image.zig");
const logos = @import("logos.zig");
const model_name = @import("model_name.zig");
const Job = @import("../config/settings_job.zig").Job;

const prompt: tui.Prompt = .{ .text = "› ", .style = .{ .fg = .green, .bold = true } };
const command_style: tui.Style = .{ .fg = .{ .indexed = 79 } };
const dim: tui.Style = .{ .dim = true };

const Command = enum { new, clear, goal, autoresearch, todo, model, mode, usage, login, settings, reload, help, exit };
const commands = [_]struct { action: Command, description: []const u8 }{
    .{ .action = .new, .description = "Start a fresh conversation" },
    .{ .action = .clear, .description = "Clear screen, keep context" },
    .{ .action = .goal, .description = "Work until a goal is met" },
    .{ .action = .autoresearch, .description = "Improve a metric by experiments" },
    .{ .action = .todo, .description = "Hide or show the task panel" },
    .{ .action = .model, .description = "Show provider and model" },
    .{ .action = .mode, .description = "Show or switch inference mode" },
    .{ .action = .usage, .description = "Show context and tokens" },
    .{ .action = .login, .description = "Sign in to a provider" },
    .{ .action = .settings, .description = "Log in to providers and choose a model" },
    .{ .action = .reload, .description = "Restart into the build on disk" },
    .{ .action = .help, .description = "List commands" },
    .{ .action = .exit, .description = "Exit mcode (also /quit)" },
};

const choices = blk: {
    var items: [(commands.len + 1) * 2 + 1]tui.Choice = undefined;
    // An exact match closes the menu, so Enter on `.` submits it instead
    // of completing the first `./` command.
    items[items.len - 1] = .{ .text = ".", .description = "Continue" };
    for (.{ "/", "./" }, 0..) |prefix, i| {
        const base = i * (commands.len + 1);
        for (commands, 0..) |cmd, j| {
            items[base + j] = .{
                .text = prefix ++ @tagName(cmd.action),
                .description = cmd.description,
            };
        }
        items[base + commands.len] = .{ .text = prefix ++ "quit", .description = "Exit mcode" };
    }
    break :blk items;
};

/// The transcript's measure. The prompt frame, replies and activity all
/// stop here, so a wide terminal doesn't stretch the conversation out.
const max_cols = 104;

/// Permanent rows between prompts. The composer's anchor only means
/// anything if every write outside its region advances by a known number
/// of physical rows, so command output goes through a canvas like the
/// transcript does: help and usage wrap, arbitrary names clip to their
/// row, and the canvas stops at the usable width either way.
const Printer = struct {
    ed: *tui.Editor,
    out: *@import("output.zig").Output,
    w: *Writer,
    canvas: tui.Canvas,

    fn commit(p: *Printer, spans: []const tui.Span, wrap: tui.Wrap) !void {
        const size = try p.ed.syncedScreen();
        const cols = @min(max_cols, size.usable());
        const rows = tui.measureSpans(cols, spans, .{ .wrap = wrap });
        if (rows == 0) return;
        const view = try p.canvas.begin(.{ .cols = cols, .rows = rows });
        _ = try tui.drawSpans(view, spans, .{ .wrap = wrap });
        try p.canvas.write(p.w);
        try p.w.writeByte('\n');
        p.ed.committed(rows);
        try p.out.recordSpans(spans, wrap);
    }

    /// Just the name: the prompt footer carries the model and shortcuts,
    /// and repeating them here made both places look like debug metadata.
    fn banner(p: *Printer) !void {
        try p.commit(&.{.{ .text = "◆ mcode\n\n", .style = .{ .fg = .{ .indexed = 212 }, .bold = true } }}, .none);
        try p.w.flush();
    }
};

/// Names a plugin command can't take.
pub fn reserved(name: []const u8) bool {
    return std.mem.eql(u8, name, "quit") or std.meta.stringToEnum(Command, name) != null;
}

/// The completion menu, with plugin commands after the built-in ones.
fn allChoices(arena: Allocator, extra: []const @import("../config/plugins.zig").Command) ![]const tui.Choice {
    var all: std.ArrayList(tui.Choice) = .empty;
    try all.appendSlice(arena, &choices);
    for ([_][]const u8{ "/", "./" }) |prefix| for (extra) |cmd| {
        try all.append(arena, .{ .text = try std.mem.concat(arena, u8, &.{ prefix, cmd.name }), .description = cmd.description });
    };
    return all.items;
}

const CommandInput = union(enum) { known: Command, unknown: []const u8 };

/// Reserve command-shaped names on a single line, including typos, so an
/// unknown command doesn't cost a model turn. Paths with another slash or
/// an extension and pasted blocks containing commands are still prompts;
/// only `/goal` and `/autoresearch` take text that may run over several lines.
fn command(text: []const u8) ?CommandInput {
    const rest = if (std.mem.startsWith(u8, text, "./"))
        text[2..]
    else if (std.mem.startsWith(u8, text, "/"))
        text[1..]
    else
        return null;
    const name = rest[0 .. std.mem.findAny(u8, rest, " \t\n") orelse rest.len];
    if (std.mem.findScalar(u8, rest, '\n') != null and !std.mem.eql(u8, name, "goal") and !std.mem.eql(u8, name, "autoresearch")) return null;
    if (name.len == 0 or !std.ascii.isAlphabetic(name[0])) return null;
    for (name[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return null;
    }
    if (std.mem.eql(u8, name, "quit")) return .{ .known = .exit };
    for (commands) |cmd| {
        if (std.mem.eql(u8, name, @tagName(cmd.action))) return .{ .known = cmd.action };
    }
    return .{ .unknown = text[0 .. text.len - rest.len + name.len] };
}

/// `.` alone picks the conversation back up without typing a prompt.
fn continues(text: []const u8) bool {
    return std.mem.eql(u8, text, ".");
}

/// `!` hands the rest of the draft, newlines included, to Bash.
fn shellCommand(text: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, "!")) return null;
    return std.mem.trim(u8, text[1..], " \t\n");
}

/// What the composer footer says about the connection. Where the
/// terminal can draw it, the provider's logo stands in for its name
/// and the model reads as a name rather than an ID; everywhere else —
/// another terminal, tmux, a custom endpoint, signed out — the footer
/// keeps the exact `provider/model`. `/model` always prints that exact
/// form, and the parsed name is cached by the label it came from, so a
/// prompt doesn't re-parse or re-rasterize anything.
const Footer = struct {
    icon: ?logos.Icon,
    known: ?[]const u8 = null,
    text: []const u8 = "",
    shown: ?tui.Icon = null,

    fn init(gpa: Allocator, env: *const std.process.Environ.Map) Footer {
        return .{ .icon = if (logos.graphics(env)) logos.Icon.init(gpa) else null };
    }

    fn deinit(f: *Footer) void {
        if (f.icon) |*icon| icon.deinit();
    }

    fn apply(f: *Footer, ed: *tui.Editor, connection: *Connection, agent: *Agent) !void {
        const chrome = if (ed.chrome) |*c| c else return;
        if (connection.problem != null) {
            chrome.footer_left = connection.label;
            chrome.footer_icon = null;
            f.known = null;
            return;
        }
        if (f.known == null or f.known.?.ptr != connection.label.ptr) {
            f.known = connection.label;
            f.text = connection.label;
            f.shown = null;
            if (f.icon) |*icon| if (try icon.show(agent.config.id)) |shown| {
                f.shown = shown;
                const arena = connection.auth.arena;
                const name = try model_name.display(arena, agent.config.model);
                f.text = if (agent.config.mode == .none)
                    name
                else
                    try std.fmt.allocPrint(arena, "{s} · {t}", .{ name, agent.config.mode });
            };
        }
        chrome.footer_left = f.text;
        chrome.footer_icon = f.shown;
    }
};

const ModalRouter = struct {
    settings: tui.Modal,
    overlay: *SettingsOverlay,
    connection: *Connection,
    agent: *Agent,
    ed: *tui.Editor,
    out: *@import("output.zig").Output,
    footer: *Footer,

    fn modal(self: *ModalRouter) tui.Modal {
        return .{ .ctx = self, .submit = submit, .active = active, .polling = polling, .event = event, .render = render };
    }

    fn cast(ctx: *anyopaque) *ModalRouter {
        return @ptrCast(@alignCast(ctx));
    }

    fn active(ctx: *anyopaque) bool {
        const self = cast(ctx);
        return self.settings.active(self.settings.ctx) or self.out.questions.active();
    }

    fn polling(ctx: *anyopaque) bool {
        const s = cast(ctx).settings;
        return s.polling(s.ctx);
    }

    fn submit(ctx: *anyopaque, text: []const u8) anyerror!bool {
        const self = cast(ctx);
        if (self.ed.accept != null) {
            const trimmed = std.mem.trim(u8, text, " \t\n");
            if (std.mem.eql(u8, trimmed, "/todo") or std.mem.eql(u8, trimmed, "./todo")) {
                _ = self.out.toggleTodo();
                return true;
            }
        }
        const before = theme.current();
        const claimed = try self.settings.submit(self.settings.ctx, text);
        try self.themeMoved(before);
        return claimed;
    }

    /// A theme preview has to reach the session behind the panel, not
    /// just the sample beside the list: the question the picker answers
    /// is how this terminal is going to look. The resize path replays
    /// the journal, and rows resolve their colours when they're
    /// written, so marking the screen dirty brings the visible
    /// transcript back in whatever scheme is in force now. That covers
    /// an arrow in the list and Esc putting the saved scheme back
    /// alike, while closing after a preview repaints once more because
    /// the panel's rows are free again and the page can hold more of
    /// the transcript. Older scrollback belongs to the terminal and
    /// keeps the colours it was printed with.
    fn themeMoved(self: *ModalRouter, before: ?*const theme.Theme) !void {
        const closing = self.overlay.theme_changed and !self.overlay.open;
        if (closing) self.overlay.theme_changed = false;
        if (theme.current() == before and !closing) return;
        // The submitted prompt's shade was captured at startup.
        if (self.ed.chrome) |*chrome| chrome.sent = self.out.shadeOf(.user);
        // Compose what's about to sit under the transcript first. The
        // page reserves the frame's rows, so a stale panel height would
        // leave a blank gap where the freed rows should have brought
        // older transcript back.
        _ = try self.ed.composeDraft(tui.size());
        self.ed.screen_dirty = true;
    }

    // Settings keeps the keyboard until it closes; a question that arrived
    // behind it waits, with its script's timeout paused, rather than
    // stealing input halfway through a login.
    fn event(ctx: *anyopaque, ev: tui.Event) anyerror!void {
        const self = cast(ctx);
        const s = self.settings;
        if (s.active(s.ctx)) {
            const before = theme.current();
            try s.event(s.ctx, ev);
            // Display only, so unlike a model it applies right away.
            if (!self.overlay.broken) self.out.setStats(self.overlay.saved.statsEnabled());
            try self.themeMoved(before);
            return self.settingsChanged();
        }
        return self.out.questions.handle(ev);
    }

    /// Only a session that hasn't sent a prompt moves to the new choice;
    /// a conversation under way keeps its provider and model.
    fn settingsChanged(self: *ModalRouter) !void {
        const o = self.overlay;
        if (!o.changed) return;
        o.changed = false;
        if (!o.signed_out) return;
        const connected = try self.connection.connect(self.agent, o.saved);
        try self.footer.apply(self.ed, self.connection, self.agent);
        if (!connected and !o.open) try o.reopen(self.connection.problem.?);
    }

    fn render(ctx: *anyopaque, canvas: *tui.Canvas, size: tui.Size) anyerror!tui.Position {
        const self = cast(ctx);
        const s = self.settings;
        if (s.active(s.ctx)) return s.render(s.ctx, canvas, size);
        return self.out.questions.draw(canvas, size);
    }
};

/// The provider behind the session. It can be missing at startup, for
/// example when a refresh token was revoked. /login then connects it, and
/// each prompt tries again in case the sign-in came from another terminal.
pub const Connection = struct {
    auth: *Auth,
    choice: Auth.Choice,
    /// Why there is no working provider; null once connected.
    problem: ?[]const u8,
    label: []const u8,
    /// The model's context limit, looked up once for each connection.
    window: ?u64 = null,
    window_known: bool = false,
    /// The same lookup in the background, for subagent rows. One attempt
    /// per connection, so a failing endpoint isn't asked every frame.
    window_job: ?Job = null,
    window_tried: bool = false,
    window_deadline: i64 = 0,
    /// A reloaded conversation waiting for its own provider to work again.
    /// Until then nothing else connects, or the history would be dropped
    /// without a word; `/new` lets go of it.
    carried: ?reload.State = null,

    /// Asks the provider's model list the first time `/usage` needs it. A
    /// child does the request, so a silent endpoint costs a bounded wait
    /// rather than the session; a failed lookup is tried again next time.
    fn contextWindow(c: *Connection, gpa: Allocator, agent: *Agent) ?u64 {
        if (c.window_known or c.problem != null) return c.window;
        c.lookUpWindow(gpa, agent) catch {};
        return c.window;
    }

    fn pollWindow(c: *Connection, gpa: Allocator, agent: *Agent) ?u64 {
        if (c.window_known or c.problem != null) return c.window;
        if (!c.window_tried) {
            c.window_tried = true;
            c.window_deadline = tui.session.milliseconds() + 10_000;
            c.window_job = c.startWindowJob(gpa, agent) catch null;
        }
        if (c.window_job) |*job| {
            const finished = job.poll(gpa, agent.io) catch false;
            if (finished) |ok| {
                if (ok) c.keepWindow(job);
                c.dropWindowJob(gpa, agent);
            } else if (tui.session.milliseconds() >= c.window_deadline) c.dropWindowJob(gpa, agent);
        }
        return c.window;
    }

    fn dropWindowJob(c: *Connection, gpa: Allocator, agent: *Agent) void {
        if (c.window_job) |*job| job.deinit(gpa, agent.io);
        c.window_job = null;
    }

    fn keepWindow(c: *Connection, job: *const Job) void {
        c.window = std.fmt.parseInt(u64, std.mem.trim(u8, job.output.items, " \n"), 10) catch null;
        c.window_known = true;
    }

    fn startWindowJob(c: *Connection, gpa: Allocator, agent: *Agent) !Job {
        // Credentials go through the pipe, never argv or the environment.
        var line: Writer.Allocating = .init(gpa);
        defer line.deinit();
        try std.json.Stringify.value(@import("../provider/auth.zig").WindowQuery.from(agent.config), .{}, &line.writer);
        var job = try Job.start(gpa, agent.io, c.auth.env, &.{"--mcode-window"});
        errdefer job.deinit(gpa, agent.io);
        try job.answer(agent.io, line.written());
        return job;
    }

    fn lookUpWindow(c: *Connection, gpa: Allocator, agent: *Agent) !void {
        var job = try c.startWindowJob(gpa, agent);
        defer job.deinit(gpa, agent.io);
        const deadline = tui.session.milliseconds() + 1500;
        while (tui.session.milliseconds() < deadline and !interrupt.requested()) {
            if (try job.poll(gpa, agent.io)) |ok| {
                if (!ok) return;
                c.keepWindow(&job);
                return;
            }
            var none: [0]std.posix.pollfd = .{};
            _ = try std.posix.poll(&none, 10);
        }
    }

    fn connect(c: *Connection, agent: *Agent, saved: *Settings) !bool {
        saved.load() catch {
            c.problem = saved.message;
            return false;
        };
        c.auth.store.load(c.auth.arena, c.auth.io) catch {
            c.problem = "the credential file couldn't be read; fix or remove it";
            return false;
        };
        const config = c.auth.resolve(if (c.carried) |s| s.pinned.? else saved.choose(c.choice)) catch |err| switch (err) {
            error.Auth => {
                c.problem = c.auth.message;
                return false;
            },
            else => |e| return e,
        };
        agent.connect(config) catch |err| switch (err) {
            error.UnexpectedCharacter, error.InvalidFormat, error.InvalidPort => {
                c.problem = "the provider's endpoint isn't a valid URL";
                return false;
            },
            else => |e| return e,
        };
        if (c.carried) |s| try agent.restore(s.history, s.next_id);
        c.carried = null;
        c.label = try label(c.auth.arena, &config);
        c.problem = null;
        c.window = null;
        c.window_known = false;
        c.dropWindowJob(agent.gpa, agent);
        c.window_tried = false;
        return true;
    }

    fn explain(c: *const Connection, printer: *Printer) !void {
        try printer.commit(&.{
            .{ .text = "✗ ", .style = .{ .fg = .red } },
            .{ .text = c.problem.? },
        }, .words);
        try printer.commit(&.{.{ .text = "  Type /login to sign in, then send your prompt. Up recalls the last one.", .style = dim }}, .words);
        try printer.ed.blankLine();
        try printer.w.flush();
    }
};

const WindowPoll = struct {
    gpa: Allocator,
    connection: *Connection,
    agent: *Agent,

    fn get(ctx: *anyopaque) ?u64 {
        const p: *WindowPoll = @ptrCast(@alignCast(ctx));
        return p.connection.pollWindow(p.gpa, p.agent);
    }
};

pub fn run(gpa: Allocator, agent: *Agent, w: *Writer, connection: *Connection, first: []const u8, saved: *Settings, usage_path: ?[]const u8, carried: ?reload.State) !void {
    var ed = try tui.Editor.init(gpa, w, prompt);
    // The overlay lives in the editor, so it opens from the same input
    // poll that runs during a turn. Work behind it never waits.
    var settings: SettingsOverlay = .{ .gpa = gpa, .saved = saved, .signed_out = connection.problem != null };
    defer settings.deinit();
    var footer = Footer.init(gpa, connection.auth.env);
    defer footer.deinit();
    var router: ModalRouter = .{ .settings = settings.modal(), .overlay = &settings, .connection = connection, .agent = agent, .ed = &ed, .out = agent.out, .footer = &footer };
    ed.modal = router.modal();
    var clipboard: image.Clipboard = .{ .gpa = gpa, .io = agent.io, .env = connection.auth.env, .dir = agent.images_dir };
    ed.images = clipboard.source();
    // Pictures for the transcript, in real pixels where the footer
    // logo already earns them and half-blocks everywhere else. The
    // store outlives every turn, because the journal's blocks point
    // into it when a resize lays the page out again.
    var files: image.Files = .{ .io = agent.io, .home = connection.auth.env.get("HOME") };
    var pictures = tui.Pictures.init(gpa, logos.graphics(connection.auth.env));
    pictures.loader = files.source();
    defer pictures.deinit();
    agent.out.pictures = &pictures;
    agent.out.images_dir = agent.images_dir;
    // Expanded prompts live here too, since `.` may resend one much later.
    var plugin_arena: std.heap.ArenaAllocator = .init(gpa);
    defer plugin_arena.deinit();
    ed.setChoices(try allChoices(plugin_arena.allocator(), agent.plugins.commands));
    var project_arena: std.heap.ArenaAllocator = .init(gpa);
    defer project_arena.deinit();
    var project = try Project.init(project_arena.allocator(), agent.io, connection.auth.env.get("HOME"));
    ed.chrome = .{
        .placeholder = "Ask mcode…",
        .project = project.path,
        .branch = project.branch(),
        .border_style = .{ .fg = .{ .indexed = 141 } },
        .footer_left = connection.label,
        .footer_right = "/help · double Ctrl-C exits",
        .max_cols = max_cols,
        .shell_style = .{ .fg = .{ .indexed = 212 } },
        .queue_style = .{ .fg = .{ .indexed = 221 }, .bold = true },
        .sent = agent.out.shadeOf(.user),
    };
    try footer.apply(&ed, connection, agent);
    interrupt.editor = &ed;
    agent.out.composer = &ed;
    ed.transcript = agent.out.transcript();
    var window_poll: WindowPoll = .{ .gpa = gpa, .connection = connection, .agent = agent };
    agent.out.window = .{ .ctx = &window_poll, .get = WindowPoll.get };
    agent.out.setStats(saved.statsEnabled());
    interrupt.idle.store(true, .seq_cst);
    defer {
        agent.out.composer = null;
        agent.out.pictures = null;
        agent.out.window = null;
        connection.dropWindowJob(gpa, agent);
        ed.deinit();
        interrupt.editor = null;
        interrupt.idle.store(false, .seq_cst);
    }
    var printer: Printer = .{ .ed = &ed, .out = agent.out, .w = w, .canvas = tui.Canvas.init(gpa) };
    defer printer.canvas.deinit();
    var exe_arena: std.heap.ArenaAllocator = .init(gpa);
    defer exe_arena.deinit();
    // Read now: once a rebuild replaces the file, Linux only has a guess.
    const exe = try reload.installedPath(exe_arena.allocator(), agent.io);
    try ed.beginOutput();
    if (carried != null) {
        // Clearing loses what's on screen in some terminals, so the old
        // transcript scrolls into history first.
        const rows = @max(1, tui.size().rows);
        try w.print("\x1b[{d};1H", .{rows});
        try w.splatByteAll('\n', rows);
    }
    try ed.clearScreen();
    try printer.banner();
    for (agent.plugins.problems) |problem| try printer.commit(&.{ .{ .text = "  " }, .{ .text = "✗ ", .style = .{ .fg = .red } }, .{ .text = problem } }, .words);
    if (agent.plugins.problems.len > 0) try ed.blankLine();
    try w.flush();

    // A prompt that failed before any reply was rolled back out of the
    // history, so `.` has to send it again rather than say "continue".
    // It borrows from the editor's history or the command line.
    var unsent: ?[]const u8 = null;
    var goal: Goal = .{ .gpa = gpa };
    defer goal.deinit();
    const idle_footer = ed.chrome.?.footer_right;
    if (carried) |state| {
        for (state.inputs) |line| try ed.remember(line);
        try ed.deferred.appendSlice(gpa, state.typed);
        unsent = state.unsent;
        var note: []const u8 = "  Reloaded. The conversation continues.";
        if (connection.problem != null) {
            if (state.pinned != null) connection.carried = state;
        } else agent.restore(state.history, state.next_id) catch |err| switch (err) {
            error.HistoryMismatch => note = "  Reloaded, but this build couldn't read the conversation, so it starts empty.",
            else => |e| return e,
        };
        try printer.commit(&.{.{ .text = note, .style = dim }}, .words);
        try ed.blankLine();
        try w.flush();
    }
    if (connection.problem != null) {
        if (first.len > 0) {
            try ed.remember(first);
            unsent = first;
        }
        try connection.explain(&printer);
    } else if (first.len > 0) {
        if (!try turn(agent, &ed, &goal, first)) unsent = first;
    }
    while (true) {
        // The last turn or a `!` command may have switched branches.
        ed.chrome.?.branch = project.branch();
        // A Ctrl-C in a turn's tail may cancel nothing; it still counts.
        if (interrupt.requested()) {
            interrupt.reset();
            ed.noteCtrlC();
            if (goal.state == .active) goal.state = .paused;
            if (try ed.dropPending()) {
                try ed.region().erase(w);
                try printer.commit(&.{.{ .text = "  Queued tasks not sent. Press Up to recall them.", .style = dim }}, .words);
                try ed.blankLine();
            }
        }
        if (goal.state == .active) {
            // Whatever was typed ahead goes first, so `/goal pause` or
            // another prompt never waits behind more than one turn.
            interrupt.idle.store(false, .seq_cst);
            defer interrupt.idle.store(true, .seq_cst);
            try ed.beginOutput();
            try ed.pollInput();
            if (interrupt.requested()) continue;
            if (ed.queued == null and ed.later.items.len == 0) {
                if (connection.problem != null and !try connection.connect(agent, saved)) {
                    goal.state = .paused;
                    try ed.region().erase(w);
                    try connection.explain(&printer);
                    continue;
                }
                settings.signed_out = false;
                try footer.apply(&ed, connection, agent);
                try goalTurn(gpa, agent, &ed, &goal);
                continue;
            }
        }
        ed.chrome.?.footer_right = switch (goal.state) {
            .none, .active => idle_footer,
            .paused => if (goal.kind == .goal) "Goal paused · /goal resume" else "Autoresearch paused · /autoresearch resume",
            .blocked => if (goal.kind == .goal) "Goal blocked · reply to continue" else "Autoresearch blocked · reply to continue",
        };
        ed.wake = -1;
        if (connection.problem == null and agent.mail_rounds < inbox.max_rounds) if (agent.inbox) |box| {
            ed.wake = box.fd;
            // What the user typed ahead goes first.
            if (ed.queued == null and ed.later.items.len == 0) {
                var arena: std.heap.ArenaAllocator = .init(gpa);
                defer arena.deinit();
                const messages = try box.receive(arena.allocator());
                if (messages.len > 0) {
                    const text = try mailPrompt(plugin_arena.allocator(), messages, agent.inboxCommand());
                    unsent = if (try turnTyped(agent, &ed, &goal, text, "", .{ .mail = messages })) null else text;
                    agent.mail_rounds += 1;
                    if (agent.mail_rounds == inbox.max_rounds) {
                        try printer.commit(&.{.{ .text = std.fmt.comptimePrint("  Other agents started the last {d} turns. New messages wait until your next prompt.", .{inbox.max_rounds}), .style = dim }}, .words);
                        try ed.blankLine();
                        try w.flush();
                    }
                    continue;
                }
            }
        };
        const line = try ed.readLine() orelse return;
        if (settings.roles_changed and try agent.setRoles(try saved.rolesPrompt())) settings.roles_changed = false;
        const text = std.mem.trim(u8, line, " \t\n");
        if (text.len == 0) continue;
        const local = command(text);
        const expanded = if (local != null and local.? == .unknown) try agent.plugins.expand(plugin_arena.allocator(), text) else null;
        if (if (expanded == null) local else null) |input| {
            var cleared = false;
            if (input == .unknown) {
                try printer.commit(&.{
                    .{ .text = "  " },
                    .{ .text = "✗", .style = .{ .fg = .red } },
                    .{ .text = " Unknown command: " },
                    .{ .text = input.unknown },
                }, .none);
                try printer.commit(&.{.{ .text = "    Type /help to list commands.", .style = dim }}, .words);
            } else if (input.known == .settings or input.known == .login) {
                // The editor normally claims these at Enter, before they can
                // reach scrollback. This keeps any other route an overlay.
                try settings.openText(text);
                cleared = true;
            } else if (input.known == .mode) {
                try switchMode(connection, agent, saved, &printer, text);
                try footer.apply(&ed, connection, agent);
            } else if (input.known == .goal or input.known == .autoresearch) {
                // One loop with two sets of instructions, so either name
                // controls whichever is running.
                const kind: goal_mod.Kind = if (input.known == .goal) .goal else .autoresearch;
                const title = goal.kind.title();
                const name = @tagName(goal.kind);
                var note_buf: [96]u8 = undefined;
                const waiting = goal.waiting();
                const note: []const u8 = switch (goal_mod.parse(text[std.mem.findScalar(u8, text, '/').? + 1 + @tagName(kind).len ..])) {
                    .set => |objective| note: {
                        try goal.set(kind, objective);
                        try ed.remember(line);
                        unsent = null;
                        break :note "";
                    },
                    .status => switch (goal.state) {
                        .none => switch (kind) {
                            .goal => "  No goal. /goal followed by what you want done starts one.",
                            .autoresearch => "  No autoresearch. /autoresearch followed by what to improve starts it.",
                        },
                        .active => std.fmt.bufPrint(&note_buf, "  {s} active:\n", .{title}) catch unreachable,
                        .paused => std.fmt.bufPrint(&note_buf, "  {s} paused; /{s} resume continues it:\n", .{ title, name }) catch unreachable,
                        .blocked => std.fmt.bufPrint(&note_buf, "  {s} blocked; your next prompt continues it:\n", .{title}) catch unreachable,
                    },
                    .pause => note: {
                        if (goal.state == .none) break :note "  Nothing to pause.";
                        goal.state = .paused;
                        break :note std.fmt.bufPrint(&note_buf, "  {s} paused. /{s} resume continues it.", .{ title, name }) catch unreachable;
                    },
                    .@"resume" => note: {
                        if (waiting) goal.activate();
                        break :note if (goal.state == .none) "  Nothing to resume." else "";
                    },
                    .clear => note: {
                        const had = goal.state != .none;
                        goal.clear();
                        break :note if (had) std.fmt.bufPrint(&note_buf, "  {s} cleared.", .{title}) catch unreachable else "  Nothing to clear.";
                    },
                };
                const show = std.mem.endsWith(u8, note, "\n");
                if (note.len > 0) try printer.commit(&.{ .{ .text = note, .style = dim }, .{ .text = if (show) goal.objective else "" } }, .words);
            } else if (std.mem.findAny(u8, text, " \t") != null) {
                try printer.commit(&.{ .{ .text = "  Usage: /" }, .{ .text = @tagName(input.known) } }, .none);
            } else switch (input.known) {
                .settings, .login, .mode, .goal, .autoresearch => unreachable,
                .new => {
                    agent.newConversation();
                    unsent = null;
                    goal.clear();
                    connection.carried = null;
                    agent.out.clearTodo();
                    agent.out.clearStats();
                    try ed.clearScreen();
                    try printer.banner();
                    cleared = true;
                },
                .clear => {
                    try ed.clearScreen();
                    cleared = true;
                },
                .todo => {
                    const shown = agent.out.toggleTodo();
                    const note = if (shown)
                        (if (agent.out.todoCount() == 0) "  Task panel shown (no active tasks)." else "  Task panel shown.")
                    else
                        "  Task panel hidden.";
                    try printer.commit(&.{.{ .text = note, .style = dim }}, .none);
                },
                .model => {
                    if (connection.problem != null and try connection.connect(agent, saved))
                        try footer.apply(&ed, connection, agent);
                    try printer.commit(&.{ .{ .text = "  " }, .{ .text = connection.label } }, .none);
                },
                .usage => {
                    // Captured, then wrapped as one canvas: the report
                    // shapes itself to the width, but its error lines and
                    // paths don't, and the anchor needs the row count.
                    var arena: std.heap.ArenaAllocator = .init(gpa);
                    defer arena.deinit();
                    const size = try ed.syncedScreen();
                    var captured: Writer.Allocating = .init(gpa);
                    defer captured.deinit();
                    const width = @min(max_cols, size.usable());
                    var context = try agent.contextUse(arena.allocator());
                    context.window = connection.contextWindow(gpa, agent);
                    try usage.writeContext(arena.allocator(), &captured.writer, context, width);
                    if (usage_path) |path| {
                        _ = try usage.run(gpa, arena.allocator(), agent.io, &captured.writer, &captured.writer, path, .{ .transcript = width });
                    } else try captured.writer.writeAll("  No state directory; set HOME or an absolute XDG_STATE_HOME.");
                    try printer.commit(try usage.spans(arena.allocator(), captured.written()), .words);
                },
                .help => {
                    var names: [commands.len][20]u8 = undefined;
                    var spans: [2 + commands.len * 2 + 1]tui.Span = undefined;
                    spans[0] = .{ .text = "\n" };
                    spans[1] = .{ .text = "  Commands\n", .style = .{ .fg = .{ .indexed = 212 }, .bold = true } };
                    for (choices[0..commands.len], 0..) |item, i| {
                        // One long name runs past the column rather than
                        // widening it, which would wrap narrow terminals.
                        spans[2 + i * 2] = .{ .text = std.fmt.bufPrint(&names[i], "{s}  {s:<10} ", .{ if (i > 0) "\n" else "", item.text }) catch unreachable, .style = command_style };
                        spans[3 + i * 2] = .{ .text = item.description };
                    }
                    spans[spans.len - 1] = .{ .text = "\n\n  /goal TEXT keeps starting turns until the goal is met; /goal shows it, and\n  /goal pause, resume or clear controls it. Ctrl-C pauses it right away.\n  /autoresearch TEXT runs the same way, keeping only changes that measure better.\n  /todo toggles the task panel, even while mcode works.\n  /login and /settings open over the composer, even while mcode works; Esc steps back.\n  . continues; !command runs in Bash and shares its output with the model.\n  While mcode works, Enter steers it; start a prompt with -> to queue it as the next task, and Backspace at its start to undo that.\n  Alt-Enter adds a line; Ctrl-V pastes an image.\n  Double Ctrl-C exits.\n  You can also use ./, as in ./new", .style = dim };
                    try printer.commit(&spans, .words);
                    if (agent.plugins.commands.len > 0) {
                        try printer.commit(&.{.{ .text = "\n  From plugins", .style = .{ .fg = .{ .indexed = 212 }, .bold = true } }}, .words);
                        for (agent.plugins.commands) |cmd| try printer.commit(&.{ .{ .text = "  /", .style = command_style }, .{ .text = cmd.name, .style = command_style }, .{ .text = "  " }, .{ .text = cmd.description } }, .words);
                    }
                },
                .reload => {
                    var arena: std.heap.ArenaAllocator = .init(gpa);
                    defer arena.deinit();
                    const why = try restart(arena.allocator(), agent, &ed, connection, exe, unsent);
                    try printer.commit(&.{ .{ .text = "  " }, .{ .text = "✗", .style = .{ .fg = .red } }, .{ .text = " Not reloaded: " }, .{ .text = why } }, .words);
                },
                .exit => return,
            }
            if (!cleared) try ed.blankLine();
            try w.flush();
            continue;
        }
        if (shellCommand(text)) |cmd| {
            if (cmd.len == 0) {
                try printer.commit(&.{.{ .text = "  Usage: !command" }}, .none);
                try ed.blankLine();
                try w.flush();
                continue;
            }
            try ed.remember(line);
            try runShell(gpa, agent, &ed, cmd);
            continue;
        }
        const sent = if (continues(text)) unsent orelse resume_text: {
            if (goal.waiting()) {
                goal.activate();
                try ed.blankLine();
                continue;
            }
            if (agent.empty()) {
                try printer.commit(&.{.{ .text = "  Nothing to continue yet.", .style = dim }}, .none);
                try ed.blankLine();
                try w.flush();
                continue;
            }
            break :resume_text "continue";
        } else prompt_text: {
            try ed.remember(line);
            break :prompt_text expanded orelse ed.history.items[ed.history.items.len - 1];
        };
        unsent = sent;
        agent.mail_rounds = 0;
        try ed.blankLine();
        if (connection.problem != null and !try connection.connect(agent, saved)) {
            try connection.explain(&printer);
            continue;
        }
        settings.signed_out = false;
        try footer.apply(&ed, connection, agent);
        // The answer a blocked goal was waiting for.
        if (goal.state == .blocked) goal.activate();
        if (try turn(agent, &ed, &goal, sent)) unsent = null;
    }
}

/// Hands the session to the binary on disk. Returning at all means it
/// didn't happen, with the reason; the session carries on as it was.
fn restart(arena: Allocator, agent: *Agent, ed: *tui.Editor, connection: *Connection, exe: []const u8, unsent: ?[]const u8) ![]const u8 {
    // Ctrl-C at an idle prompt exits; here it would take the session along.
    interrupt.idle.store(false, .seq_cst);
    defer interrupt.idle.store(true, .seq_cst);
    if (try reload.refusal(arena, agent.io, exe)) |why| return why;
    var state: reload.State = connection.carried orelse .{
        .pinned = if (connection.problem == null) reload.pin(&agent.config) else null,
        .history = agent.history(),
        .next_id = agent.next_id,
    };
    state.inputs = ed.history.items;
    state.unsent = unsent;
    state.typed = try std.mem.concat(arena, u8, &.{ ed.term.bytes[ed.term.head..ed.term.tail], ed.deferred.items[ed.deferred_at..] });
    const fd = try reload.store(arena, agent.io, state);
    defer _ = std.os.linux.close(fd);
    connection.dropWindowJob(agent.gpa, agent);
    if (agent.out.servers) |servers| servers.stop();
    // The next process captures these settings as the ones to restore.
    ed.term.stop();
    ed.restore();
    reload.exec(arena, agent.io, exe, fd, connection.choice) catch |err| {
        try ed.beginOutput();
        return std.fmt.allocPrint(arena, "{s} doesn't start ({t})", .{ exe, err });
    };
    unreachable;
}

pub fn label(arena: Allocator, config: *const @import("../provider/auth.zig").Config) ![]const u8 {
    if (config.mode == .none) return std.fmt.allocPrint(arena, "{s}/{s}", .{ config.id, config.model });
    return std.fmt.allocPrint(arena, "{s}/{s} · {t}", .{ config.id, config.model, config.mode });
}

/// `/mode` reports, `/mode NAME` switches this session from the next
/// request on, keeping the conversation.
fn switchMode(c: *Connection, agent: *Agent, saved: *Settings, printer: *Printer, text: []const u8) !void {
    if (c.problem != null and !try c.connect(agent, saved)) return c.explain(printer);
    const arena = c.auth.arena;
    const config = &agent.config;
    var words = std.mem.tokenizeAny(u8, text, " \t");
    _ = words.next();
    const offers = try modes.list(arena, config.id, config.protocol == .anthropic);
    const word = words.next() orelse {
        const note = try std.fmt.allocPrint(arena, "  Mode: {t}. {s} offers: {s}", .{ config.mode, config.id, offers });
        return printer.commit(&.{.{ .text = note }}, .words);
    };
    const wanted = modes.Mode.parse(word);
    if (wanted == null or words.next() != null) {
        const note = try std.fmt.allocPrint(arena, "  Usage: /mode [name] · offered here: {s}; none turns it off", .{offers});
        return printer.commit(&.{.{ .text = note }}, .words);
    }
    const next = c.auth.withMode(config.*, wanted.?) catch |err| switch (err) {
        error.Auth => return printer.commit(&.{ .{ .text = "  " }, .{ .text = "✗ ", .style = .{ .fg = .red } }, .{ .text = c.auth.message } }, .words),
        else => |e| return e,
    };
    try agent.setMode(next);
    c.choice.mode = next.mode;
    c.label = try label(arena, &next);
    try printer.commit(&.{ .{ .text = "  " }, .{ .text = c.label } }, .none);
}

fn steerable(text: []const u8) bool {
    return command(text) == null and !continues(text) and shellCommand(text) == null;
}

/// Runs the user's own command. The output goes to the transcript and into
/// the conversation, so the next prompt can refer to it, but no model turn
/// is spent here. There's no timeout: the user is watching, and Ctrl-C
/// takes the whole process group.
fn runShell(gpa: Allocator, agent: *Agent, ed: *tui.Editor, cmd: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    interrupt.reset();
    interrupt.idle.store(false, .seq_cst);
    defer interrupt.idle.store(true, .seq_cst);
    try ed.beginOutput();
    const footer = ed.chrome.?.footer_right;
    ed.chrome.?.footer_right = "Ctrl-C cancels";
    defer ed.chrome.?.footer_right = footer;
    try agent.out.beginCommand(cmd);
    const result = try tools.asResult(arena, tools.shell(arena, agent.io, "", cmd, std.math.maxInt(u31), true, .{ .output = agent.out, .compact = true }));
    try agent.addContext(try std.fmt.allocPrint(arena, "I ran this command in the terminal:\n{s}\n\nOutput:\n{s}", .{ cmd, result.text }));
    ed.chrome.?.footer_right = footer;
    try agent.out.endCommand(result.text);
}

/// One turn mcode starts by itself. Images in the goal go along until a
/// request carrying them works, not again with every turn.
fn goalTurn(gpa: Allocator, agent: *Agent, ed: *tui.Editor, goal: *Goal) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const text = try goal.message(arena.allocator());
    const typed = try arena.allocator().dupe(u8, if (goal.sent) "" else goal.objective);
    goal.turns += 1;
    goal.leg += 1;
    if (try turnTyped(agent, ed, goal, text, typed, .goal)) goal.sent = true;
}

fn mailPrompt(arena: Allocator, messages: []const inbox.Message, how: []const u8) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    for (messages) |m| try parts.append(arena, try m.prompt(arena, how));
    return std.mem.join(arena, "\n\n", parts.items);
}

/// What started a turn.
const Origin = union(enum) { user, goal, mail: []const inbox.Message };

fn turn(agent: *Agent, ed: *tui.Editor, goal: *Goal, text: []const u8) !bool {
    return turnTyped(agent, ed, goal, text, text, .user);
}

/// False when the prompt never made it into the history.
fn turnTyped(agent: *Agent, ed: *tui.Editor, goal: *Goal, text: []const u8, typed: []const u8, origin: Origin) !bool {
    const tools_before = agent.tool_calls;
    const before = agent.body.writer.end;
    interrupt.reset();
    interrupt.idle.store(false, .seq_cst);
    defer interrupt.idle.store(true, .seq_cst);
    defer agent.out.finishTurn() catch {};
    try ed.beginOutput();
    ed.accept = steerable;
    defer ed.accept = null;
    try agent.out.beginTurn();
    if (origin == .mail) for (origin.mail) |m| try agent.out.mail(m.sender(), m.text, false);
    if (origin == .goal and goal.turns > 1) {
        var buf: [48]u8 = undefined;
        try agent.out.emit(.{ .notice = std.fmt.bufPrint(&buf, "{s}: turn {d}", .{ goal.kind.title(), goal.turns }) catch unreachable });
    }
    agent.in_goal = goal.state != .none;
    agent.runTyped(text, typed) catch |err| {
        ed.accept = null;
        switch (err) {
            error.Interrupted => try agent.out.emit(.{ .notice = "interrupted" }),
            error.Provider => try agent.out.emit(.{ .@"error" = agent.provider.message }),
            else => |e| return e,
        }
        if (try ed.dropPending()) {
            try agent.out.emit(.{ .notice = "Queued guidance not sent. Press Up to recall it." });
        }
    };
    const answer = if (interrupt.requested()) null else agent.answer;
    if (goal.settle(answer, agent.tool_calls != tools_before)) |note| try agent.out.emit(.{ .notice = note });
    return agent.body.writer.end != before;
}

test "a lone dot continues and a bang runs Bash, neither steers" {
    const testing = std.testing;
    try testing.expect(continues("."));
    for ([_][]const u8{ "", "..", "./", ". go", ".gitignore" }) |text| try testing.expect(!continues(text));
    try testing.expectEqualStrings("ls -la", shellCommand("! ls -la").?);
    try testing.expectEqualStrings("echo a\necho b", shellCommand("!echo a\necho b").?);
    try testing.expectEqualStrings("", shellCommand("!").?);
    try testing.expectEqual(@as(?[]const u8, null), shellCommand("wow!"));
    for ([_][]const u8{ ".", "!ls", "/new", "/goal pause", "/goal fix it\nand test" }) |text| try testing.expect(!steerable(text));
    try testing.expect(steerable("use .gitignore!"));
}

test "slash commands reserve command-shaped single-line names" {
    const testing = std.testing;
    try testing.expectEqual(Command.new, command("/new").?.known);
    try testing.expectEqual(Command.new, command("./new").?.known);
    try testing.expectEqual(Command.clear, command("/clear").?.known);
    try testing.expectEqual(Command.goal, command("/goal").?.known);
    try testing.expectEqual(Command.goal, command("./goal\nfix it\nand test").?.known);
    try testing.expectEqual(Command.autoresearch, command("/autoresearch make it\nfaster").?.known);
    try testing.expectEqual(Command.todo, command("/todo").?.known);
    try testing.expectEqual(Command.todo, command("./todo").?.known);
    try testing.expectEqual(Command.model, command("./model").?.known);
    try testing.expectEqual(Command.mode, command("/mode flex").?.known);
    try testing.expectEqual(Command.usage, command("/usage").?.known);
    try testing.expectEqual(Command.usage, command("./usage --json").?.known);
    try testing.expectEqual(Command.login, command("/login").?.known);
    try testing.expectEqual(Command.login, command("./login groq").?.known);
    try testing.expectEqual(Command.settings, command("/settings").?.known);
    try testing.expectEqual(Command.settings, command("./settings set model mock-1").?.known);
    try testing.expectEqual(Command.help, command("/help").?.known);
    try testing.expectEqual(Command.exit, command("/exit").?.known);
    try testing.expectEqual(Command.exit, command("./quit").?.known);
    // Known names with arguments reach the usage message, not the model.
    try testing.expectEqual(Command.new, command("/new please").?.known);
    try testing.expectEqual(Command.help, command("./help\tme").?.known);
    // Typos stay local too, with or without arguments.
    try testing.expectEqualStrings("/comamnd", command("/comamnd").?.unknown);
    try testing.expectEqualStrings("./wat", command("./wat please").?.unknown);
    try testing.expectEqualStrings("/help-me", command("/help-me").?.unknown);
    for ([_][]const u8{
        "",      "/",            "./",           "/tmp/file",     "./README.md",  "/new?", "//new",
        "/ new", "explain /new", "/new\nplease", "./new\nplease", "/wat\nplease",
    }) |text| {
        try testing.expectEqual(@as(?CommandInput, null), command(text));
    }
}
