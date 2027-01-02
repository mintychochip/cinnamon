const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Writer = std.Io.Writer;

const linux = @import("platform").linux;
const tui = @import("tui");

const inbox = @import("../agent/inbox.zig");
const plan_mod = @import("../agent/plan.zig");
const StatsDisplay = @import("../config/settings.zig").StatsDisplay;
const json = @import("../core/json.zig");
const writeCompact = @import("../core/usage.zig").writeCompact;
const thinking = @import("../provider/thinking.zig");
const actions = @import("../tools/actions.zig");
const change = @import("../tools/change.zig");
const lsp = @import("../tools/lsp.zig");
const ask = @import("ask.zig");
const banner_art = @import("banner.zig");
const Browsing = @import("browsing.zig");
const classifier_mod = @import("classifier.zig");
const image_files = @import("image.zig");
const line_diff = @import("line_diff.zig");
const logos = @import("logos.zig");
const Notifier = @import("notify.zig").Notifier;
const Pin = @import("pin.zig").Pin;
const pulse = @import("pulse.zig");
const theme = @import("theme.zig");
const watch = @import("watch.zig");

pub const Event = union(enum) {
    text: []const u8,
    reasoning: []const u8,
    tool_start: struct { id: []const u8, name: []const u8, arguments: []const u8, display: []const u8, diagram: []const u8 = "" },
    /// `shell` is what a labelled shell call ran, as actions. Setting it
    /// asks for the title, actions and output row.
    tool_end: struct { id: []const u8, name: []const u8, ok: bool, output: []const u8, shell: ?[]const u8 = null },
    agent_start: struct { id: []const u8 = "", depth: u8, label: []const u8 },
    agent_end: struct { id: []const u8 = "", depth: u8, ok: bool, elapsed_ms: u64, label: []const u8 },
    usage: struct { model: []const u8, input: ?u64 = null, output: ?u64 = null, total: ?u64 = null },
    /// A plan the model offered at the top of a script, shown before the
    /// script that carries it can run. Revision counts this turn's plans.
    plan: struct { plan: *const plan_mod.Plan, revision: usize },
    notice: []const u8,
    @"error": []const u8,
    /// The agent finished a prompt.
    done,
};

pub const Focus = struct {
    pub const State = inbox.State;

    fn mark(state: State) []const u8 {
        return switch (state) {
            .idle => "○",
            .running => "◉",
            .waiting => "?",
            .finished => "✓",
            .interrupted => "■",
            .failed => "✗",
            .paused => "Ⅱ",
        };
    }

    // Exclude spinner frames, retries and raw tool commands. Repainting a
    // prompt should never cost a filesystem write or reset the status age.
    pub fn publish(f: *Focus, state: State, list: *const TodoList) void {
        const box = f.registry orelse return;
        var buf: [512]u8 = undefined;
        const label = if (f.len == 0) "New session" else f.buf[0..f.len];
        const subtitle = f.detail(state, list, null, &buf);
        const hash = std.hash.Wyhash.hash(std.hash.Wyhash.hash(@backingInt(state), label), subtitle);
        if (f.published == hash) return;
        f.published = hash;
        box.setStatus(state, label, subtitle) catch {};
    }

    registry: ?*const inbox.Inbox = null,
    published: ?u64 = null,
    buf: [200]u8 = undefined,
    len: usize = 0,
    state: State = .idle,
    tabs: bool = false,
    pushed: bool = false,
    sent: ?State = null,
    latest: [200]u8 = undefined,
    latest_len: usize = 0,
    completed: usize = 0,
    calls: usize = 0,

    pub fn prompt(f: *Focus, text: []const u8) void {
        f.latest_len = sanitizeTodoLabel(&f.latest, text);
        f.completed = 0;
        f.calls = 0;
    }

    fn detail(f: *const Focus, state: State, list: *const TodoList, work: ?tui.Status, buf: *[512]u8) []const u8 {
        switch (state) {
            .waiting => return "Waiting for your reply",
            .interrupted => return "Interrupted · send a prompt to continue",
            .failed => return "Turn failed · see the error above",
            .paused => return "Paused",
            else => {},
        }
        if (list.count > 0 and !list.done) {
            const i = list.focus();
            const step = list.items[i].slice();
            if (list.branched()) return std.fmt.bufPrint(buf, "{d}/{d} done · {s}", .{ list.doneCount(), list.count, step }) catch unreachable;
            return std.fmt.bufPrint(buf, "Step {d}/{d} · {s}", .{ i + 1, list.count, step }) catch unreachable;
        }
        const finished = if (list.done) list.count else f.completed;
        if (finished > 0) return std.fmt.bufPrint(buf, "{d}/{d} steps complete", .{ finished, finished }) catch unreachable;
        const latest = f.latest[0..f.latest_len];
        if (latest.len > 0 and !std.mem.eql(u8, latest, f.buf[0..f.len])) {
            return std.fmt.bufPrint(buf, "{s} · {s}", .{ if (state == .running) "Now" else "Last request", latest }) catch unreachable;
        }
        if (state == .running) return if (work) |w| w.text[w.spinner_bytes..] else "Working…";
        if (state == .idle) return "Ready to continue";
        if (f.calls > 0) return std.fmt.bufPrint(buf, "Turn finished · {d} tool call{s}", .{ f.calls, if (f.calls == 1) "" else "s" }) catch unreachable;
        return "Turn finished";
    }

    pub fn name(f: *Focus, text: []const u8) void {
        f.len = sanitizeTodoLabel(&f.buf, text);
        f.sent = null;
    }

    pub fn title(f: *Focus, w: *Writer, state: State) Writer.Error!void {
        if (!f.tabs or f.sent == state) return;
        if (!f.pushed) {
            try w.writeAll("\x1b[22;2t");
            f.pushed = true;
        }
        try w.print("\x1b]2;{s} {s}\x1b\\", .{ mark(state), if (f.len == 0) "Cinnamon" else f.buf[0..f.len] });
        f.sent = state;
    }

    pub fn restore(f: *Focus, w: *Writer) Writer.Error!void {
        if (f.pushed) {
            try w.writeAll("\x1b[23;2t");
            try w.flush();
        }
        f.* = .{};
    }

    fn draw(f: *const Focus, view: tui.View, state: State, subtitle: []const u8) Writer.Error!void {
        const x = Gutter.marker(view.cols, 0);
        const used = view.text(x, 0, mark(state), .{ .fg = switch (state) {
            .finished => .green,
            .failed => .red,
            .waiting, .interrupted, .paused => .yellow,
            else => tui.colors.accent,
        } }) catch return error.WriteFailed;
        const left = x + used + 1;
        _ = tui.drawPreview(view.sub(left, 0, view.cols -| left, 1), f.buf[0..f.len], .{ .bold = true }) catch return error.WriteFailed;
        if (view.rows > 1) _ = tui.drawPreview(view.sub(left, 1, view.cols -| left, 1), subtitle, dim_style) catch return error.WriteFailed;
    }
};

pub const Output = struct {
    focus: Focus = .{},
    mode: Mode,
    out: *Writer,
    err: *Writer,
    allocator: std.mem.Allocator,
    /// A subagent's latest assistant text. A tool call clears it, so only
    /// the final answer reaches the parent's context.
    answer: std.ArrayList(u8) = .empty,
    /// Last in-progress tool display a subagent forwarded to its parent.
    preview_step: std.ArrayList(u8) = .empty,
    at_line_start: bool = true,
    /// The prompt editor, when a turn should keep its composer under the
    /// live rows. Interactive sets it; headless modes never see one.
    composer: ?*tui.Editor = null,
    /// Questions a running script asked with `m.ask`, one on screen at a
    /// time. Only an interactive parent ever fills this.
    questions: ask.Queue = .{},
    /// Tells a user who looked away. Interactive only.
    notifier: ?*Notifier = null,
    /// The model's context limit, looked up in the background once a
    /// reply makes the composer's meter worth a percentage. Never blocks.
    window: ?TokensSource = null,
    /// The conversation's size in tokens, for that meter. Null when
    /// there isn't a connected session to measure.
    context: ?TokensSource = null,
    /// Work beside a turn that has to be looked after now and then. It runs
    /// when `poll` wakes up anyway, so it mustn't wait or print.
    background: ?struct { ctx: *anyopaque, run: *const fn (*anyopaque) void } = null,
    acp: ?Acp = null,
    /// HTTP status of a provider error when known; emitted on JSON error events.
    provider_status: ?u16 = null,
    /// When true in `.json` mode (`--serve`), buffers text/usage and emits a
    /// single `{"type":"turn",...}` JSONL line on `.done` (one flush per turn).
    buffer_json: bool = false,
    /// Skips the playback tail on the next `.done`, for a goal turn that
    /// another turn follows, so the loop doesn't wait on typing.
    flush_tail: bool = false,
    buffered_model: []const u8 = "",
    buffered_input: ?u64 = null,
    buffered_output: ?u64 = null,
    buffered_total: ?u64 = null,
    /// Lazily allocated transcript state; headless modes never touch it.
    tty: Tty = .{},
    /// Language servers that colour file cards. Interactive only.
    servers: ?*lsp.Pool = null,
    /// Optional separate headless classifier loop for `execute` calls.
    classifier: ?*classifier_mod.Classifier = null,
    /// For keeping what a write card folds away. Null leaves cards that
    /// can't be unfolded, as does a file that has already moved on.
    io: ?std.Io = null,
    file_links: ?@import("file_links.zig") = null,
    /// How much colour the terminal claimed, `NO_COLOR` included.
    shading: Shading = .none,
    /// Pictures the transcript can show. Interactive sets it; every
    /// other mode keeps image Markdown exactly as it arrived.
    pictures: ?*tui.Pictures = null,
    /// The terminal's background once it has said, which replies sit one
    /// step off. Without one they stay plain.
    background_color: ?*const ?[3]u8 = null,
    /// Provider logos for subagent rows, where the terminal draws them.
    icons: ?*logos.Icons = null,
    /// Where clipboard pastes live, so a prompt can show its own.
    images_dir: ?[]const u8 = null,
    /// Kept separate from the transcript image cache and mouse-only IO.
    pin: Pin = .{},
    pin_io: ?std.Io = null,
    pin_graphic: ?u24 = null,
    pin_mouse: @import("pin_mouse.zig") = .{},
    /// This turn's evidence for how hard the provider actually thought,
    /// for the footer's icon when the user left the level on auto. The
    /// counts are the largest single request's, never a turn total: a
    /// long tool loop at low effort isn't a maximum-effort decision.
    /// Bytes arrive live with reasoning events; tokens and an explicit
    /// level come from finished replies, or earlier when a stream names
    /// its effort up front. Silent requests never reach here.
    reasoning_bytes: usize = 0,
    reasoning_tokens: u64 = 0,
    current_reasoning_bytes: usize = 0,
    /// The level the provider said it used. Never `.auto`: that's the
    /// absence of an answer, not one.
    settled_thinking: ?thinking.Level = null,

    pub const Shading = theme.Shading;
    pub const Mode = enum { text, json, tty, agent, acp };
    /// Another program's client, which draws events itself.
    pub const Acp = struct {
        ctx: *anyopaque,
        event: *const fn (*anyopaque, Event) Writer.Error!void,
        /// The task list changed.
        todo: *const fn (*anyopaque) Writer.Error!void,
        /// A line a running script reported: a file change, a subagent, a question.
        progress: *const fn (*anyopaque, []const u8) Writer.Error!void,
        /// Whether a script is waiting for the user, which isn't run time.
        asking: *const fn (*anyopaque) bool,
    };
    pub const TokensSource = struct { ctx: *anyopaque, get: *const fn (*anyopaque) ?u64 };

    pub fn beginThinking(o: *Output) void {
        o.reasoning_bytes = 0;
        o.reasoning_tokens = 0;
        o.current_reasoning_bytes = 0;
        o.settled_thinking = null;
    }

    /// An effort a stream named, possibly before its reasoning arrives.
    /// Tokens here would be premature, so callers pass null.
    pub fn noteThinking(o: *Output, level: ?thinking.Level, tokens: ?u64) void {
        if (tokens) |n| o.reasoning_tokens = @max(o.reasoning_tokens, n);
        if (level) |l| if (l != .auto) {
            // One request that didn't think can't erase another that
            // did, whichever order the tool loop ran them in.
            if (l != .off or (o.reasoning_bytes == 0 and o.reasoning_tokens == 0))
                o.settled_thinking = l;
        };
    }

    /// Thinking a provider won't show still has a size: an empty block
    /// and its encrypted signature are evidence, even with no text.
    pub fn noteReasoningBytes(o: *Output, bytes: usize) void {
        // A later request that thinks outranks an earlier one that didn't.
        if (bytes > 0 and o.settled_thinking == .off) o.settled_thinking = null;
        o.current_reasoning_bytes +|= bytes;
        o.reasoning_bytes = @max(o.reasoning_bytes, o.current_reasoning_bytes);
    }
    /// One request is over. Its reasoning keeps only the largest
    /// request's evidence, and the next request starts its own count.
    pub fn finishThinking(o: *Output, level: ?thinking.Level, tokens: ?u64) void {
        o.noteThinking(level, tokens);
        o.current_reasoning_bytes = 0;
    }

    pub fn emit(o: *Output, event: Event) Writer.Error!void {
        // Before the mode's own handling, which may fold a reasoning
        // chunk into a phase that's already showing and drop the text.
        if (event == .reasoning) o.noteReasoningBytes(event.reasoning.len);
        switch (o.mode) {
            .text => try o.emitText(event),
            .json => {
                if (o.buffer_json) {
                    switch (event) {
                        .text => |t| {
                            o.answer.appendSlice(o.allocator, t) catch return error.WriteFailed;
                            return;
                        },
                        .reasoning => return,
                        .usage => |u| {
                            o.buffered_model = u.model;
                            o.buffered_input = u.input;
                            o.buffered_output = u.output;
                            o.buffered_total = u.total;
                            return;
                        },
                        .done => {
                            try emitBufferedTurn(o);
                            o.answer.clearRetainingCapacity();
                            o.buffered_model = "";
                            o.buffered_input = null;
                            o.buffered_output = null;
                            o.buffered_total = null;
                            try o.out.flush();
                            return;
                        },
                        .@"error" => {
                            o.answer.clearRetainingCapacity();
                            o.buffered_model = "";
                            o.buffered_input = null;
                            o.buffered_output = null;
                            o.buffered_total = null;
                            try emitJson(o.out, event, o.provider_status);
                        },
                        else => try emitJson(o.out, event, o.provider_status),
                    }
                } else try emitJson(o.out, event, o.provider_status);
            },
            .tty => try o.emitTty(event),
            .agent => try o.emitAgent(event),
            .acp => if (o.acp) |client| {
                if (event == .plan) {
                    o.seedPlanTodo(event.plan.plan);
                    try client.todo(client.ctx);
                } else try client.event(client.ctx, event);
            },
        }
        try o.out.flush();
        try o.err.flush();
    }

    /// Observational warnings, such as a state directory that won't take
    /// a trace. The TUI commits them through the transcript, since raw
    /// stderr would land at the composer cursor and move the real screen
    /// away from the anchor; every other mode keeps the old stderr line,
    /// so answers and JSON never carry it.
    pub fn warn(o: *Output, comptime fmt: []const u8, args: anytype) void {
        var buf: [256]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, fmt, args) catch return;
        if (o.mode == .tty or o.mode == .acp) {
            o.emit(.{ .notice = text }) catch {};
        } else {
            o.err.print("cinnamon: {s}\n", .{text}) catch {};
            o.err.flush() catch {};
        }
    }

    pub fn deinit(o: *Output) void {
        o.answer.deinit(o.allocator);
        o.preview_step.deinit(o.allocator);
        o.pin.clear(o.allocator);
        o.questions.deinit();
        o.tty.deinit(o.allocator);
    }

    /// Answer on stdout, everything else on stderr.
    fn emitText(o: *Output, event: Event) Writer.Error!void {
        switch (event) {
            .text => |t| {
                try o.out.writeAll(t);
                if (t.len > 0) o.at_line_start = t[t.len - 1] == '\n';
            },
            .reasoning, .usage => {},
            .tool_start => |t| {
                try o.endLine();
                try o.textDiagram(t.diagram);
                try o.err.writeAll("[");
                try o.writeLabel(t.name);
                try o.err.writeAll("]");
                if (t.display.len > 0 and !std.mem.eql(u8, t.display, t.name)) {
                    try o.err.writeAll(" ");
                    try printable(o.err, firstLine(t.display, 160));
                }
                try o.err.writeByte('\n');
            },
            .tool_end => |t| if (!t.ok) {
                try o.err.writeAll("[");
                try o.writeLabel(t.name);
                try o.err.writeAll(" failed] ");
                try printable(o.err, failureLine(t.output, 200));
                try o.err.writeByte('\n');
            },
            .agent_start => |t| {
                try o.endLine();
                try indent(o.err, t.depth);
                try o.err.writeAll("[Subagent] ");
                try printable(o.err, firstLine(t.label, 100));
                try o.err.writeByte('\n');
            },
            .agent_end => |t| {
                try o.endLine();
                try indent(o.err, t.depth);
                try o.err.print("[Subagent {s} ", .{if (t.ok) "done" else "failed"});
                try duration(o.err, t.elapsed_ms);
                try o.err.writeAll("] ");
                try printable(o.err, firstLine(t.label, 100));
                try o.err.writeByte('\n');
            },
            .plan => |p| {
                try o.endLine();
                const shown = plan_mod.render(o.allocator, p.plan, p.revision) catch return error.WriteFailed;
                defer o.allocator.free(shown);
                try printable(o.err, shown);
                try o.err.writeByte('\n');
            },
            .notice => |m| {
                try o.endLine();
                try o.err.print("cinnamon: {s}\n", .{m});
            },
            .@"error" => |m| {
                try o.endLine();
                try o.err.writeAll("cinnamon: ");
                try printable(o.err, m);
                try o.err.writeByte('\n');
            },
            .done => try o.endLine(),
        }
    }

    /// A tool label for the headless log. The event keeps the machine
    /// name, since JSON and the model still need that spelling.
    fn writeLabel(o: *Output, name: []const u8) Writer.Error!void {
        const copy = o.allocator.dupe(u8, name) catch return error.WriteFailed;
        defer o.allocator.free(copy);
        try printable(o.err, toolLabel(copy));
    }

    /// Headless stdout stays the answer alone, so an execute diagram joins
    /// the tool line on stderr. Unsupported charts stay readable source.
    fn textDiagram(o: *Output, source: []const u8) Writer.Error!void {
        if (std.mem.trim(u8, source, " \t\r\n").len == 0) return;
        if (source.len <= tui.mermaid.max_bytes) {
            var chart = tui.Mermaid.init(o.allocator);
            defer chart.deinit();
            if (chart.render(source, tui.size().usable()) catch return error.WriteFailed) |_| {
                chart.writeText(o.err) catch return error.WriteFailed;
                try o.err.writeByte('\n');
                return;
            }
        }
        try o.err.writeAll("[mmd]\n");
        try printable(o.err, source[0..@min(source.len, tui.mermaid.max_bytes)]);
        if (source.len > tui.mermaid.max_bytes) try o.err.writeAll("\n…");
        try o.err.writeByte('\n');
    }

    /// The parent script wants a result, not a transcript: reasoning, tool
    /// activity and the text before a tool call all stay in the child.
    fn emitAgent(o: *Output, event: Event) Writer.Error!void {
        switch (event) {
            .text => |t| o.answer.appendSlice(o.allocator, t) catch return error.WriteFailed,
            .reasoning, .usage => {},
            .tool_start => |t| {
                o.answer.clearRetainingCapacity();
                o.preview_step.clearRetainingCapacity();
                watch.send("tool", watch.clip(t.display, 400));
                forward("tool\t{d}\t{s}\n", .{ linux.getpid(), firstLine(t.display, 512) });
            },
            .tool_end => {
                o.preview_step.clearRetainingCapacity();
                forward("tool\t{d}\t\n", .{linux.getpid()});
            },
            .agent_start => |t| forward("start\t{d}\t{d}\t{s}\n", .{ linux.getpid(), t.depth, firstLine(std.mem.trim(u8, t.label, " \t\r\n"), 512) }),
            .agent_end => |t| {
                forward("end\t{d}\t{d}\t{d}\n", .{ linux.getpid(), @intFromBool(t.ok), t.elapsed_ms });
                watch.send("end", .{ .ok = t.ok });
            },
            // A subagent has no user to show its plan to, and its parent
            // wants the answer rather than the approach that led there.
            .plan => {},
            .notice => |m| o.answer.print(o.allocator, "\n[{s}]", .{m}) catch return error.WriteFailed,
            .@"error" => |m| {
                try o.err.writeAll("cinnamon: ");
                try printable(o.err, m);
                try o.err.writeByte('\n');
            },
            .done => {
                try o.out.writeAll(if (o.answer.items.len == 0) "[subagent returned no answer]" else o.answer.items);
                if (o.answer.items.len == 0 or o.answer.items[o.answer.items.len - 1] != '\n') try o.out.writeByte('\n');
            },
        }
    }

    // One write smaller than PIPE_BUF keeps parallel reports atomic. The
    // script owns fd 3; neither the answer nor its stderr carries progress.
    fn forward(comptime fmt: []const u8, args: anytype) void {
        var buf: [4096]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, fmt, args) catch return;
        _ = linux.write(3, line.ptr, line.len);
    }

    /// Puts a subagent's row up while its model is still being picked. The
    /// agent's own start finds the row there and changes nothing.
    pub fn agentChoosing(depth: u8, task: []const u8) void {
        forward("start\t{d}\t{d}\t{s}\n", .{ linux.getpid(), depth, firstLine(std.mem.trim(u8, task, " \t\r\n"), 512) });
        forward("tool\t{d}\tpicking a model\n", .{linux.getpid()});
    }

    /// A subagent's context size after a reply, for its progress row.
    pub fn contextUsed(o: *Output, tokens: u64) void {
        if (o.mode != .agent) return;
        forward("context\t{d}\t{d}\n", .{ linux.getpid(), tokens });
        watch.send("context", tokens);
    }

    /// What a subagent runs as, for its row: role, provider and the model's
    /// readable name. The watch page gets the full label.
    pub fn agentAbout(o: *Output, role: []const u8, provider: []const u8, model: []const u8, full: []const u8) void {
        if (o.mode != .agent) return;
        watch.send("model", watch.clip(full, 200));
        var buf: [1024]u8 = undefined;
        var w = Writer.fixed(&buf);
        for ([_][]const u8{ role, provider, model }, [_]usize{ 32, 64, 80 }, 0..) |text, max, i| {
            if (i > 0) w.writeByte('\t') catch return;
            // Fields are tab-separated on one line, so whitespace folds.
            var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
            var used: usize = 0;
            while (words.next()) |word| {
                const part = firstLine(word, max -| (used + 1));
                if (used > 0) w.writeByte(' ') catch return;
                w.writeAll(part) catch return;
                used += part.len + 1;
                if (part.len < word.len) {
                    w.writeAll("…") catch return;
                    break;
                }
            }
        }
        forward("about\t{d}\t{s}\n", .{ linux.getpid(), w.buffered() });
        forward("tool\t{d}\t\n", .{linux.getpid()});
    }

    /// A question from a client sairen drives, answered in this process;
    /// `questions.takeLocal` has the answer. False without a user to ask.
    pub fn askUser(o: *Output, question: []const u8, options: []const []const u8, how: @FieldType(Output, "questions").How) Writer.Error!bool {
        if (o.mode != .tty or o.composer == null) return false;
        o.questions.askLocal(o.allocator, question, options, how) catch return error.WriteFailed;
        try o.prepare();
        try o.showLive();
        if (o.questions.waiting.items.len == 0)
            if (o.notifier) |n| n.question() catch return error.WriteFailed;
        try o.out.flush();
        return true;
    }

    pub fn childProgress(ctx: *anyopaque, line: []const u8) Writer.Error!void {
        const o: *Output = @ptrCast(@alignCast(ctx));
        if (o.mode == .agent) {
            // A subagent has no user: its own task list, questions and
            // STEP pins stop here instead of taking over the parent.
            if (std.mem.startsWith(u8, line, "todo\t") or std.mem.startsWith(u8, line, "ask\t") or std.mem.startsWith(u8, line, "pin\t") or std.mem.startsWith(u8, line, "handoff\t") or std.mem.startsWith(u8, line, "web\t")) return;
            return forward("{s}\n", .{line});
        }
        var fields = std.mem.splitScalar(u8, line, '\t');
        const kind = fields.first();
        const id = fields.next() orelse return;
        _ = std.fmt.parseInt(u32, id, 10) catch return;
        if (o.mode == .acp) {
            if (!std.mem.eql(u8, "todo", kind)) return if (o.acp) |client| client.progress(client.ctx, line) else {};
            const action = fields.next() orelse return;
            if (o.applyTodo(action, fields.rest())) if (o.acp) |client| try client.todo(client.ctx);
            return;
        }
        if (std.meta.stringToEnum(change.Kind, kind) != null) return o.fileChange(line);
        if (std.mem.eql(u8, "web", kind)) {
            if (o.mode != .tty or WebReport.parse(fields.rest()) == null) return;
            // They settle with the running script's row, under the search
            // that found them.
            for (o.tty.activities.items[0..o.tty.active]) |*entry| {
                if (entry.kind != .tool or entry.preview != null) continue;
                if (entry.results.items.len + fields.rest().len > 64 * 1024) return;
                entry.results.print(o.allocator, "{s}\n", .{fields.rest()}) catch return error.WriteFailed;
                return;
            }
            return;
        }
        if (std.mem.eql(u8, "browser", kind)) {
            if (o.mode != .tty or o.tty.started == null) return;
            if (!o.tty.browsing.apply(line[kind.len + 1 ..], tui.session.milliseconds())) return;
            try o.prepare();
            try o.showLive();
            try o.out.flush();
            return;
        }
        if (std.mem.eql(u8, "handoff", kind)) {
            // The link is for the user alone: it's shown here and is no
            // part of what the model reads.
            if (o.mode != .tty or o.composer == null or o.findActivity(.agent, id) != null) return;
            const handoff = @import("../browser/handoff.zig").Notice.parse(fields.rest()) orelse return;
            var buf: [1024]u8 = undefined;
            try o.emit(.{ .notice = std.fmt.bufPrint(&buf, "Your turn on {s}: take the tab over here. {s}", .{ handoff.site, @TypeOf(handoff).how }) catch return });
            try o.emit(.{ .notice = handoff.link });
            if (o.notifier) |n| n.question() catch return error.WriteFailed;
            return;
        }
        if (std.mem.eql(u8, "ask", kind)) {
            if (o.mode != .tty or o.composer == null or o.findActivity(.agent, id) != null) return;
            if (!o.questions.enqueue(o.allocator, fields.rest())) return;
            try o.prepare();
            try o.showLive();
            // One behind another shows up only once that has an answer.
            if (o.questions.active() and o.questions.waiting.items.len == 0)
                if (o.notifier) |n| n.question() catch return error.WriteFailed;
            try o.out.flush();
            return;
        }
        if (std.mem.eql(u8, "pin", kind)) {
            if (o.mode != .tty or o.composer == null or o.findActivity(.agent, id) != null) return;
            const path = fields.rest();
            if (path.len == 0) try o.unpin() else {
                if (!std.fs.path.isAbsolute(path)) return;
                var host: [std.fs.max_path_bytes]u8 = undefined;
                if (!(o.pinFile(@import("../tools/sandbox.zig").hostPath(path, &host)) catch return error.WriteFailed)) return;
            }
            try o.prepare();
            try o.showLive();
            try o.out.flush();
            return;
        }
        if (std.mem.eql(u8, "todo", kind)) {
            if (o.mode != .tty or o.findActivity(.agent, id) != null) return;
            const action = fields.next() orelse return;
            if (!o.applyTodo(action, fields.rest())) return;
            try o.prepare();
            try o.showLive();
            return;
        }
        if (std.mem.eql(u8, "start", kind)) {
            const depth = std.fmt.parseInt(u8, fields.next() orelse return, 10) catch return;
            // Scripts can write to this pipe too. Bound live state as well
            // as line length, and ignore duplicate or unmatched reports.
            if (depth == 0 or depth > 2 or o.tty.active >= 64 or o.findActivity(.agent, id) != null) return;
            return o.emit(.{ .agent_start = .{ .id = id, .depth = depth, .label = fields.rest() } });
        }
        const entry = o.findActivity(.agent, id) orelse return;
        if (std.mem.eql(u8, "tool", kind)) {
            try o.setBuffer(&entry.step, fields.rest());
            try o.prepare();
            try o.renderActivities();
            try o.showLive();
        } else if (std.mem.eql(u8, "about", kind)) {
            const role = fields.next() orelse return;
            const provider = fields.next() orelse return;
            try o.setBuffer(&entry.model, fields.rest());
            if (o.icons) |icons| if (icons.get(provider) catch return error.WriteFailed) |icon| {
                entry.logo = icon;
                try o.out.writeAll(icon.setup.items);
            };
            if (role.len > 0) {
                try o.setBuffer(&entry.name, "Subagent (");
                const start = entry.name.items.len;
                entry.name.appendSlice(o.allocator, role) catch return error.WriteFailed;
                entry.name.shrinkRetainingCapacity(start + titleCase(entry.name.items[start..]).len);
                entry.name.append(o.allocator, ')') catch return error.WriteFailed;
            }
            try o.prepare();
            try o.renderActivities();
            try o.showLive();
        } else if (std.mem.eql(u8, "context", kind)) {
            entry.context = std.fmt.parseInt(u64, fields.rest(), 10) catch return;
            try o.prepare();
            try o.renderActivities();
            try o.showLive();
        } else if (std.mem.eql(u8, "end", kind)) {
            const ok = std.fmt.parseInt(u1, fields.next() orelse return, 10) catch return;
            const ms = std.fmt.parseInt(u64, fields.rest(), 10) catch return;
            try o.emit(.{ .agent_end = .{ .id = id, .depth = entry.depth, .ok = ok == 1, .elapsed_ms = ms, .label = entry.detail.items } });
        }
    }

    fn endLine(o: *Output) Writer.Error!void {
        if (o.at_line_start) return;
        try o.out.writeByte('\n');
        try o.out.flush();
        o.at_line_start = true;
    }

    /// A designed transcript, not a log. Replies sit under a cyan ● across
    /// the terminal's width, with breathing room before activity, and one diffed
    /// Region holds whatever is still live: the
    /// unterminated source line of a stream, or the running tools, with the
    /// composer under them for the whole turn. Finished lines commit
    /// through the Canvas into scrollback, which is also what keeps hostile
    /// model bytes from ever reaching the terminal as instructions. JSON
    /// and headless modes above still carry the full events.
    ///
    /// Between events, socket and child waits can also refresh the draft.
    fn emitTty(o: *Output, event: Event) Writer.Error!void {
        if (event == .done) {
            const flush_tail = o.flush_tail;
            o.flush_tail = false;
            // Only a successful final reply gets a short playback tail.
            // Tool boundaries, goal turns with more to come, interruptions and queued input drain immediately.
            const end = tui.session.milliseconds() + 1200;
            // No turn is left to steer once this one is done. A prompt
            // sent while the answer finishes typing out is the next one.
            if (o.composer) |ed| ed.accept = null;
            if (!flush_tail) if (o.composer) |ed| while (o.tty.typing.pending() and ed.queued == null and ed.pending.items.len == 0 and !@import("../core/interrupt.zig").requested()) {
                const left = end - tui.session.milliseconds();
                if (left <= 0) break;
                var fds: [1]posix.pollfd = undefined;
                o.poll(&fds, @intCast(left)) catch return error.WriteFailed;
                if (fds[0].revents != 0) break;
            };
            return o.finishTurn();
        }
        try o.prepare();
        switch (event) {
            .text => |raw| {
                // Provisional rows yield to newer prose; a later call
                // delta puts its row back after committing that text.
                o.dropPreviews();
                if (o.tty.active == 0) o.tty.phase = if (o.tty.request != null) .writing else null;
                if (o.composer != null and o.tty.started != null and o.tty.typing.wpm != 0) {
                    o.tty.typing.push(o.allocator, raw) catch return error.WriteFailed;
                    try o.advanceTyping(false);
                } else try o.ttyText(raw);
            },
            .reasoning => |t| if (t.len > 0 and o.tty.active == 0 and o.tty.phase != .thinking) {
                try o.flushPendingEnding(false);
                o.tty.phase = .thinking;
            },
            .usage => {},
            .tool_start => |t| {
                o.tty.phase = null;
                try o.flushPending();
                const existing = if (t.id.len > 0) o.findActivity(.tool, t.id) else o.firstPreview();
                const repeated = existing != null and existing.?.preview == null;
                if (!repeated and t.diagram.len != 0) {
                    const cols = o.transcriptCols();
                    if (o.markdownOf().mermaidBlock(contentCols(cols), t.diagram) catch return error.WriteFailed) |block| {
                        var placed = block;
                        placed.blank_before = o.tty.last == .text;
                        placed.section = true;
                        try o.commitBlock(cols, placed, t.diagram);
                    }
                }
                o.endTextBlock();
                o.armActivityBlank();
                // A repeated start, or the parsed preview it completes,
                // refreshes its row instead of stacking a second copy.
                const entry = existing orelse try o.addActivity();
                try o.fillActivity(entry, .tool, 0, t.id, if (t.name.len == 0) "tool" else t.name, t.display);
                const late_args = repeated and entry.raw_args.items.len == 0 and t.arguments.len > 0;
                if ((!repeated or late_args) and isShellTool(t.name)) o.beginInspect(entry, t.display, t.arguments);
                try o.renderActivities();
            },
            .tool_end => |t| try o.toolEnd(t.id, t.name, t.ok, t.output, t.shell),
            .agent_start => |t| {
                try o.flushPending();
                o.endTextBlock();
                o.armActivityBlank();
                const entry = try o.addActivity();
                try o.fillActivity(entry, .agent, t.depth, t.id, "subagent", t.label);
                try o.renderActivities();
            },
            .agent_end => |t| try o.agentEnd(t.id, t.depth, t.ok, t.elapsed_ms, t.label),
            .plan => |p| {
                if (o.focus.state == .running) o.focus.name(p.plan.goal);
                o.seedPlanTodo(p.plan);
                try o.showPlan(p.plan, p.revision);
            },
            .notice => |m| try o.message(m, .{ .glyph = "!", .style = .{ .fg = .yellow, .bold = true } }, .plain, false),
            .@"error" => |m| try o.message(m, .{ .glyph = "✗", .style = .{ .fg = .red, .bold = true } }, .plain, false),
            .done => unreachable,
        }
        try o.showLive();
    }

    /// Put the composer up before the turn has anything to say, so it
    /// doesn't vanish between Enter and the first event. The caller has
    /// already written whatever blank separates it from the prompt.
    pub fn beginTurn(o: *Output) Writer.Error!void {
        if (o.mode != .tty) return;
        o.tty.composer_shown = o.composer != null;
        o.tty.started = tui.session.milliseconds();
        o.tty.browsing = .{};
        o.clearPinnedAgents();
        o.clearStats();
        try o.prepare();
        try o.showLive();
        try o.out.flush();
    }

    const max_pinned_agents = 64;

    /// Record a subagent launched by an external harness (such as `agy`)
    /// whose tool call returns immediately while the agent keeps working.
    pub fn pinAgent(o: *Output, id: []const u8, role: []const u8, label: []const u8) Writer.Error!void {
        if (o.mode != .tty or o.tty.started == null) return;
        var role_buf: [80]u8 = undefined;
        var label_buf: [160]u8 = undefined;
        const clean_role = role_buf[0..sanitizeTodoLabel(&role_buf, role)];
        const clean_label = label_buf[0..sanitizeTodoLabel(&label_buf, label)];
        if (id.len > 0) for (o.tty.pinned_agents.items) |*p| {
            if (!std.mem.eql(u8, p.id.items, id)) continue;
            var changed = false;
            if (p.role.items.len == 0 and clean_role.len > 0) {
                p.role.appendSlice(o.allocator, clean_role) catch return error.WriteFailed;
                changed = true;
            }
            if (p.label.items.len == 0 and clean_label.len > 0) {
                p.label.appendSlice(o.allocator, clean_label) catch return error.WriteFailed;
                changed = true;
            }
            if (changed) {
                try o.showLive();
                try o.out.flush();
            }
            return;
        };
        if (o.tty.pinned_agents.items.len >= max_pinned_agents) return;
        var item: PinnedAgent = .{ .started = if (o.tty.now != 0) o.tty.now else tui.session.milliseconds() };
        errdefer item.deinit(o.allocator);
        item.id.appendSlice(o.allocator, id) catch return error.WriteFailed;
        item.role.appendSlice(o.allocator, clean_role) catch return error.WriteFailed;
        item.label.appendSlice(o.allocator, clean_label) catch return error.WriteFailed;
        o.tty.pinned_agents.append(o.allocator, item) catch return error.WriteFailed;
        try o.showLive();
        try o.out.flush();
    }

    /// Remove pinned external subagents for a failed launch tool call.
    pub fn unpinAgent(o: *Output, id: []const u8) void {
        if (id.len == 0) return;
        var i = o.tty.pinned_agents.items.len;
        while (i > 0) {
            i -= 1;
            const cur = o.tty.pinned_agents.items[i].id.items;
            const match = std.mem.eql(u8, cur, id) or (std.mem.startsWith(u8, cur, id) and cur.len > id.len and cur[id.len] == ':');
            if (match) {
                var removed = o.tty.pinned_agents.orderedRemove(i);
                removed.deinit(o.allocator);
            }
        }
    }

    fn clearPinnedAgents(o: *Output) void {
        for (o.tty.pinned_agents.items) |*p| p.deinit(o.allocator);
        o.tty.pinned_agents.clearRetainingCapacity();
    }

    fn pinnedAgentCount(o: *const Output) usize {
        var count = o.tty.pinned_agents.items.len;
        for (o.tty.activities.items[0..o.tty.active]) |*entry| {
            if (entry.kind == .agent) count += 1;
        }
        return count;
    }

    fn collectAgents(o: *const Output, buf: []AgentRow) usize {
        var n: usize = 0;
        for (o.tty.activities.items[0..o.tty.active]) |*entry| {
            if (entry.kind != .agent or n >= buf.len) continue;
            buf[n] = .{
                .name = std.mem.trim(u8, entry.name.items, " \t\r\n"),
                .detail = std.mem.trim(u8, entry.detail.items, " \t\r\n"),
                .step = std.mem.trim(u8, entry.step.items, " \t\r\n"),
                .model = std.mem.trim(u8, entry.model.items, " \t\r\n"),
                .started = entry.started,
                .context = entry.context,
                .logo = entry.logo,
            };
            n += 1;
        }
        for (o.tty.pinned_agents.items) |*p| {
            if (n >= buf.len) break;
            buf[n] = .{
                .name = if (p.role.items.len > 0) p.role.items else "Subagent",
                .detail = p.label.items,
                .started = p.started,
            };
            n += 1;
        }
        return n;
    }

    /// A `!` command the user typed: a live row while it runs, outside any
    /// turn, so the task panel and turn clock stay out of it.
    pub fn beginCommand(o: *Output, command: []const u8) Writer.Error!void {
        o.tty.composer_shown = o.composer != null;
        const first = command[0 .. std.mem.findScalar(u8, command, '\n') orelse command.len];
        try o.emit(.{ .tool_start = .{ .id = "", .name = "bash", .arguments = "", .display = first, .diagram = "" } });
    }

    /// Unlike a tool's, this output is what the user asked to see, so all
    /// of it reaches scrollback. One frame per line keeps the canvas small.
    pub fn endCommand(o: *Output, output: []const u8) Writer.Error!void {
        try o.prepare();
        o.tty.active = 0;
        const cols = o.transcriptCols();
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, output, "\r\n"), '\n');
        while (lines.next()) |line| {
            try o.record(.{ .message = .{ .text = line, .icon = null, .top = 0, .class = .plain } });
            try o.drawMessage(cols, line, null, 0, .plain, false);
            try o.commitFrame();
        }
        o.tty.last = .activity;
        try o.finishTurn();
        try o.out.flush();
    }

    pub fn pinFile(o: *Output, path: []const u8) !bool {
        if (o.pin_io == null or !Pin.validPath(path)) return false;
        if (o.pin.path) |old| if (o.pin.player.source == .image and std.mem.eql(u8, old, path)) return true;
        try o.pin.set(o.allocator, path);
        o.pin_mouse = .{};
        try o.deletePinGraphic();
        return true;
    }

    fn deletePinGraphic(o: *Output) Writer.Error!void {
        const id = o.pin_graphic orelse return;
        try o.out.print("\x1b_Ga=d,d=I,q=2,i={d}\x1b\\", .{id});
        o.pin_graphic = null;
    }

    pub fn unpin(o: *Output) Writer.Error!void {
        o.pin_mouse = .{};
        o.pin.clear(o.allocator);
        if (o.pin_graphic != null) {
            try o.deletePinGraphic();
            try o.out.flush();
        }
    }

    pub fn idlePanel(o: *Output) tui.Editor.IdlePanel {
        const hooks = struct {
            fn mouse(ctx: *anyopaque, event: ?tui.Mouse) bool {
                const out: *Output = @ptrCast(@alignCast(ctx));
                return out.pin_mouse.handle(&out.pin, event);
            }
            fn interval(ctx: *anyopaque) i32 {
                const out: *Output = @ptrCast(@alignCast(ctx));
                const pin_wait = out.pin.interval();
                if (out.classifier) |c| if (c.inFlight()) {
                    return if (pin_wait < 0) 100 else @min(pin_wait, 100);
                };
                return pin_wait;
            }
            fn visible(ctx: *anyopaque) bool {
                const out: *Output = @ptrCast(@alignCast(ctx));
                return out.focus.len > 0;
            }
            fn draw(ctx: *anyopaque, screen: tui.Size) anyerror!void {
                const out: *Output = @ptrCast(@alignCast(ctx));
                out.tty.screen = screen;
                out.tty.now = tui.session.milliseconds();
                out.tty.composer_shown = true;
                try out.commitSplash();
                out.pumpClassifier() catch {};
                try out.showLive();
            }
        };
        return .{ .ctx = o, .interval = hooks.interval, .visible = hooks.visible, .draw = hooks.draw, .mouse = hooks.mouse };
    }

    pub fn toggleTodo(o: *Output) bool {
        o.tty.todo.visible = !o.tty.todo.visible;
        return o.tty.todo.visible;
    }

    pub fn clearTodo(o: *Output) void {
        o.tty.todo.clear();
        o.syncProgress();
    }

    /// The composer's progress line follows the list itself, not the
    /// panel: hiding the panel with `/todo` keeps the line, and a list
    /// left unfinished keeps it at the idle prompt. There's no line
    /// without a list, since a bare request has no honest percentage.
    fn syncProgress(o: *Output) void {
        const ed = o.composer orelse return;
        const list = &o.tty.todo;
        ed.progress = if (list.count == 0) null else .{ .done = list.doneCount(), .total = list.count };
    }

    pub fn todoDone(o: *const Output) bool {
        return o.tty.todo.done;
    }

    pub fn todoCount(o: *const Output) usize {
        return o.tty.todo.count;
    }

    /// The plan's steps are the task list, so the model tracks them with
    /// `m.todo N` instead of writing the same list twice. A panel the
    /// user hid stays hidden, and the progress line still follows.
    fn seedPlanTodo(o: *Output, plan: *const plan_mod.Plan) void {
        const list = &o.tty.todo;
        var next: [max_todos]TodoItem = undefined;
        var count: usize = 0;
        for (plan.items()) |step| {
            if (count >= max_todos) break;
            const len = sanitizeTodoLabel(&next[count].buf, step.title);
            if (len == 0) continue;
            next[count].len = len;
            next[count].after = step.after;
            count += 1;
        }
        if (count == 0) return;
        list.load(next, count);
        list.touched = true;
        list.idle = 0;
        o.syncProgress();
    }

    /// Tick off what a finished goal left open.
    pub fn finishTodo(o: *Output) void {
        _ = o.applyTodo("done", "");
    }

    /// Called once per round of tool calls. A list that has sat still for 2
    /// rounds, then 4, 8 and so on, earns a line on a result the model is
    /// about to read anyway, so keeping it current never costs a turn.
    pub fn todoNudge(o: *Output, arena: std.mem.Allocator) std.mem.Allocator.Error!?[]const u8 {
        const list = &o.tty.todo;
        if (list.count == 0 or list.done) return null;
        if (list.touched) {
            list.touched = false;
            list.idle = 0;
            return null;
        }
        list.idle += 1;
        if (list.idle < 2 or !std.math.isPowerOfTwo(list.idle)) return null;
        const at = list.focus();
        if (list.branched()) return try std.fmt.allocPrint(arena, "\n[cinnamon: the task list still shows {d}/{d} done, with \"{s}\" {s}. If that changed, put m.todo N, m.todo done N or m.todo done in your next script; don't spend a turn only on this.]", .{
            list.doneCount(), list.count, list.items[at].slice(), if (list.active != 0) "in progress" else "ready to start",
        });
        return try std.fmt.allocPrint(arena, "\n[cinnamon: the task list still shows {d}/{d}, \"{s}\". If that step is finished, put m.todo N or m.todo done in your next script; don't spend a turn only on this.]", .{
            at + 1, list.count, list.items[at].slice(),
        });
    }

    fn applyTodo(o: *Output, action: []const u8, rest: []const u8) bool {
        const changed = o.changeTodo(action, rest);
        if (changed) {
            o.tty.todo.touched = true;
            o.syncProgress();
        }
        return changed;
    }

    fn changeTodo(o: *Output, action: []const u8, rest: []const u8) bool {
        const list = &o.tty.todo;
        if (std.mem.eql(u8, "set", action)) {
            var next: [max_todos]TodoItem = undefined;
            var count: usize = 0;
            var items = std.mem.splitScalar(u8, rest, '\t');
            while (items.next()) |raw| {
                if (count >= max_todos) break;
                const step = plan_mod.waits(raw, count);
                const len = sanitizeTodoLabel(&next[count].buf, step.text);
                if (len == 0) continue;
                next[count].len = len;
                next[count].after = if (step.bad) plan_mod.chained(count) else step.after orelse plan_mod.chained(count);
                count += 1;
            }
            if (count == 0) return false;
            list.load(next, count);
            return true;
        }
        if (std.mem.eql(u8, "add", action)) {
            if (rest.len == 0) return false;
            var next: [max_todos]TodoItem = undefined;
            var count: usize = 0;
            var items = std.mem.splitScalar(u8, rest, '\t');
            while (items.next()) |raw| {
                const idx = list.count + count;
                if (idx >= max_todos) return false;
                const step = plan_mod.waits(raw, idx);
                if (step.bad) return false;
                const len = sanitizeTodoLabel(&next[count].buf, step.text);
                if (len == 0) return false;
                next[count].len = len;
                next[count].after = step.after orelse plan_mod.chained(idx);
                count += 1;
            }
            if (count == 0) return false;
            return list.add(next, count);
        }
        if (std.mem.eql(u8, "remove", action)) {
            if (list.count == 0 or rest.len == 0) return false;
            var removed: u16 = 0;
            var numbers = std.mem.splitScalar(u8, rest, '\t');
            while (numbers.next()) |number| {
                const n = std.fmt.parseInt(usize, number, 10) catch return false;
                if (n < 1 or n > list.count) return false;
                removed |= plan_mod.bit(n - 1);
            }
            return list.remove(removed);
        }
        const finishing = std.mem.eql(u8, "finish", action);
        if (finishing or std.mem.eql(u8, "at", action)) {
            // Nothing changes unless every number is one of the steps.
            var numbers = std.mem.splitScalar(u8, rest, '\t');
            while (numbers.next()) |number| {
                const n = std.fmt.parseInt(usize, number, 10) catch return false;
                if (n < 1 or n > list.count) return false;
            }
            numbers.reset();
            while (numbers.next()) |number| {
                const i = (std.fmt.parseInt(usize, number, 10) catch unreachable) - 1;
                if (finishing) list.finish(i) else list.start(i);
            }
            return true;
        }
        if (std.mem.eql(u8, "done", action)) {
            if (list.count == 0 or rest.len != 0) return false;
            list.finishAll();
            return true;
        }
        return false;
    }

    /// Also ends interrupted and failed interactive turns, which never emit
    /// `done`. A successful turn has already reset the state, so calling
    /// this again only picks up typeahead that arrived since, and an empty
    /// turn (nothing but thinking) prints nothing at all. The composer
    /// stays where it is, now simply the next prompt.
    pub fn finishTurn(o: *Output) Writer.Error!void {
        if (o.mode != .tty) return;
        // A submission arriving after the last model boundary belongs
        // to readLine, not to the turn that just ended.
        if (o.composer) |ed| ed.accept = null;
        const was_active = o.tty.started != null;
        o.tty.phase = null;
        o.tty.request = null;
        o.tty.started = null;
        try o.prepare();
        try o.flushPending();
        o.dropLive();
        o.tty.active = 0;
        o.tty.activity_blank = false;
        o.clearPinnedAgents();
        if (was_active) {
            try o.commitBrowsing();
            try o.commitTodo();
        }
        if (o.tty.last != .none) {
            try o.record(.blank);
            _ = try o.beginFrame(o.transcriptCols(), 1);
            try o.commitFrame();
        }
        o.tty.last = .none;
        o.endTextBlock();
        try o.showLive();
    }

    /// What the turn did in the browser, as one line in place of the panel.
    fn commitBrowsing(o: *Output) Writer.Error!void {
        var buf: [512]u8 = undefined;
        const settled = o.tty.browsing.settle(&buf);
        o.tty.browsing = .{};
        const s = settled orelse return;
        const entry = try o.appendActivity();
        o.tty.active -= 1;
        try o.fillActivity(entry, .tool, 0, "", "browser", s.text);
        o.armActivityBlank();
        try o.commitActivity(o.transcriptCols(), entry, s.ok, "");
        o.tty.last = .activity;
    }

    fn commitTodo(o: *Output) Writer.Error!void {
        const list = &o.tty.todo;
        if (list.count == 0) return;
        if (list.visible) {
            const top: usize = @intFromBool(o.tty.last != .none);
            try o.record(.{ .todo = .{ .list = list, .top = top } });
            try o.drawTodo(o.transcriptCols(), list, top);
            try o.commitFrame();
            o.tty.last = .activity;
        }
        if (list.done) {
            o.focus.completed = list.count;
            list.clear();
        }
        o.syncProgress();
    }

    /// Prepare just the current frame before laying out any rows. Repeated
    /// placements (including parallel tasks) share the same terminal image.
    fn runningMark(o: *Output, motion: pulse.Motion) Writer.Error!RunningMark {
        const spinner: RunningMark = .{ .glyph = o.tty.frame(), .style = .{ .fg = tui.colors.running } };
        const store = o.pictures orelse return spinner;
        if (!store.graphics) return spinner;
        const elapsed = o.tty.now - o.tty.frameStart();
        const picture = (o.tty.motions.frame(o.allocator, motion, elapsed) catch return error.WriteFailed) orelse return spinner;
        if (!picture.resident) {
            const view = try o.beginFrame(Gutter.step, 1);
            picture.draw(view) catch return error.WriteFailed;
            try o.out.writeAll(o.canvasOf().setups.items);
            try o.landed();
        }
        return .{ .picture = picture };
    }

    /// The spinning wireframe globe for an active browser call: cyan when
    /// reading/looking, orange when acting. Null falls back to `◉` / `◎`.
    fn browsingMark(o: *Output, now: i64) Writer.Error!?*tui.Picture {
        const active = o.tty.browsing.activeCall() orelse return null;
        const frames = if (active.looks) &Browsing.read_frames else &Browsing.act_frames;
        const mark = try o.animatedMark(frames, Browsing.globeAt(now - active.since), .{});
        return mark.picture;
    }

    /// Uploads every frame of an SVG sequence once before showing the active
    /// one, and re-uploads after a clear.
    fn animatedMark(o: *Output, frames: []const []const u8, now: usize, fallback: RunningMark) Writer.Error!RunningMark {
        const store = o.pictures orelse return fallback;
        if (!store.graphics) return fallback;
        const view = try o.beginFrame(Gutter.step, 1);
        var shown: ?*tui.Picture = null;
        for (frames, 0..) |source, i| {
            const picture = (store.icon(source) catch return error.WriteFailed) orelse return fallback;
            if (!picture.resident) picture.draw(view) catch return error.WriteFailed;
            if (i == now) shown = picture;
        }
        if (o.canvasOf().uploads.items.len > 0) {
            try o.out.writeAll(o.canvasOf().setups.items);
            try o.landed();
        }
        return .{ .picture = shown };
    }

    fn drawTodo(o: *Output, cols: usize, list: *const TodoList, top: usize) Writer.Error!void {
        const rows = if (list.done) 1 else 1 + list.count;
        const view = try o.beginFrame(cols, top + rows);
        try drawTodoPanel(view.sub(0, top, cols, rows), list, rows, .{});
    }

    /// A turn's live row while the sign-in is renewed, before any request.
    pub fn beginRenewal(o: *Output) Writer.Error!void {
        try o.beginTurn();
        o.tty.now = tui.session.milliseconds();
        o.tty.phase = .renewing;
        try o.showLive();
        try o.out.flush();
    }

    pub fn beginRequest(o: *Output) Writer.Error!void {
        // Don't prepare here: polling stdin would surface typeahead and
        // Ctrl-C before the provider has even opened the socket.
        o.tty.now = tui.session.milliseconds();
        o.tty.phase = .waiting;
        o.tty.request = .{ .start = o.tty.now };
        try o.showLive();
    }

    /// Show a wait before a refused request is resent. Subagents report on
    /// their progress row: their stderr would end up in the parent's context.
    pub fn beginRetry(o: *Output, status_code: u16, until: i64, delay_ms: u64, attempt: u8, limit: u8) Writer.Error!void {
        const reason = if (status_code == 429) "Rate limited" else "Provider overloaded";
        try o.beginRetryReason(reason, status_code, until, delay_ms, attempt, limit);
    }

    /// Show a retry countdown with a static reason label and optional HTTP code.
    pub fn beginRetryReason(o: *Output, reason: []const u8, status_code: ?u16, until: i64, delay_ms: u64, attempt: u8, limit: u8) Writer.Error!void {
        const seconds = (delay_ms + 999) / 1000;
        switch (o.mode) {
            .tty => {
                o.tty.now = tui.session.milliseconds();
                o.tty.retry = .{ .reason = reason, .until = until };
                o.tty.phase = .retrying;
                try o.showLive();
                try o.out.flush();
            },
            .agent => forward("tool\t{d}\t{s}, retrying in {d}s\n", .{ linux.getpid(), reason, seconds }),
            .text, .json, .acp => if (status_code) |code|
                o.warn("{s} (HTTP {d}), retrying in {d}s ({d}/{d})", .{ reason, code, seconds, attempt, limit })
            else
                o.warn("{s}, retrying in {d}s ({d}/{d})", .{ reason, seconds, attempt, limit }),
        }
    }

    pub fn endRetry(o: *Output) void {
        if (o.mode == .agent) forward("tool\t{d}\t\n", .{linux.getpid()});
    }

    /// One tool call as its arguments arrive. The terminal row stays
    /// provisional until the completed call actually starts; a subagent
    /// forwards the same parsed display as its current step.
    pub fn updateToolPreview(o: *Output, index: usize, id: []const u8, name: []const u8, display: []const u8) Writer.Error!void {
        if (o.mode == .agent) {
            if (display.len == 0 or std.mem.eql(u8, o.preview_step.items, display)) return;
            try o.setBuffer(&o.preview_step, display);
            forward("tool\t{d}\t{s}\n", .{ linux.getpid(), firstLine(display, 512) });
            return;
        }
        if (o.mode != .tty) return;
        try o.prepare();
        const phase_changed = o.tty.phase != .preparing;
        o.tty.phase = .preparing;
        try o.flushPending();
        o.endTextBlock();
        o.armActivityBlank();
        var changed = phase_changed;
        const entry = for (o.tty.activities.items[0..o.tty.active]) |*one| {
            if (one.preview == index) break one;
        } else created: {
            changed = true;
            const row = try o.appendActivity();
            try o.fillActivity(row, .tool, 0, id, if (name.len == 0) "tool" else name, display);
            row.preview = index;
            break :created row;
        };
        if (!std.mem.eql(u8, entry.id.items, id)) {
            try o.setBuffer(&entry.id, id);
            changed = true;
        }
        if (try o.setActivityName(entry, .tool, if (name.len == 0) "tool" else name)) changed = true;
        const detail = if (std.mem.eql(u8, display, name)) "" else display;
        if (!std.mem.eql(u8, entry.detail.items, detail)) {
            try o.setBuffer(&entry.detail, detail);
            changed = true;
        }
        if (changed or o.tty.live != .activity) {
            try o.renderActivities();
            try o.showLive();
            try o.out.flush();
        }
    }

    fn firstPreview(o: *Output) ?*Activity {
        for (o.tty.activities.items[0..o.tty.active]) |*entry| if (entry.preview != null) return entry;
        return null;
    }

    fn dropPreviews(o: *Output) void {
        var removed = false;
        var i: usize = 0;
        while (i < o.tty.active) {
            if (o.tty.activities.items[i].preview == null) {
                i += 1;
                continue;
            }
            _ = o.takeActivity(i);
            removed = true;
        }
        if (removed and o.tty.active == 0) o.dropLive();
    }

    /// Usage is cumulative, not a token per SSE event. Each sample is
    /// frozen at receipt so a following shell wait doesn't depress the
    /// rate, and the rate runs from the first output token so the wait
    /// for a reply isn't counted as slow generation.
    pub fn modelProgress(o: *Output, preparing: bool, tokens: ?u64) Writer.Error!void {
        const request = &o.tty.request.?;
        const changed = tokens != null and tokens != request.stats.output;
        if (!changed and (!preparing or o.tty.phase == .preparing)) return;
        try o.prepare();
        if (preparing) o.tty.phase = .preparing;
        if (changed) o.noteOutput(tokens);
        try o.showLive();
    }

    /// Streamed output arrives before the provider reports its count.
    /// Record the estimate without drawing: the text or reasoning event
    /// that carried it draws the live rows itself.
    pub fn modelOutput(o: *Output, tokens: ?u64) void {
        o.noteOutput(tokens);
    }

    fn noteOutput(o: *Output, tokens: ?u64) void {
        const request = if (o.tty.request) |*r| r else return;
        const n = tokens orelse return;
        if (request.done or n == request.stats.output) return;
        const now = tui.session.milliseconds();
        if (request.first_output == null) request.first_output = now;
        request.last_output = now;
        request.stats.output = n;
        request.stats.rate_tokens = n;
        request.stats.elapsed = now - request.first_output.?;
    }

    /// Whether an interactive session is showing token stats. Headless
    /// modes have no composer, so they never ask a provider for usage
    /// on its account.
    pub fn showsStats(o: *const Output) bool {
        const stats = o.tty.stats;
        return o.composer != null and stats.enabled and (stats.context or stats.input or stats.output or stats.rate);
    }

    pub fn setStats(o: *Output, display: StatsDisplay) void {
        std.debug.assert(o.mode == .tty);
        if (std.meta.eql(o.tty.stats, display)) return;
        o.tty.stats = display;
        o.refreshNote();
        // The journal stores samples, not their formatted text. Repaint
        // the visible file headers with the new preferences.
        if (o.composer) |ed| if (ed.transcript != null) {
            ed.screen_dirty = true;
        };
    }

    pub fn clearStats(o: *Output) void {
        o.tty.turn_usage = .{};
        o.refreshNote();
    }

    /// Count a completed request once, even if it executes several tools.
    /// The provider's own count replaces the streamed estimate, and the
    /// footer accumulates across requests until the next user turn.
    pub fn modelDone(o: *Output, input: ?u64, output: ?u64) void {
        const request = &o.tty.request.?;
        if (request.done) return;
        request.done = true;
        request.stats.input = input;
        if (output) |n| {
            request.stats.output = n;
            request.stats.rate_tokens = n;
        }
        // The span from first output to last is the generation. A reply
        // that came in one burst has no span; the whole request is then
        // the only time it took.
        if (request.first_output) |first| {
            if (request.last_output > first) request.stats.elapsed = request.last_output - first;
        }
        if (request.stats.elapsed == 0)
            request.stats.elapsed = @max(1, tui.session.milliseconds() - request.start);
        o.tty.turn_usage.add(request.stats);
        o.tty.replied = true;
        o.refreshNote();
    }

    fn refreshNote(o: *Output) void {
        const ed = o.composer orelse return;
        const chrome = if (ed.chrome) |*c| c else return;
        var w = Writer.fixed(&o.tty.note_buf);
        const display = o.tty.stats;
        const usage = o.tty.turn_usage;
        var full: []const u8 = "";
        var compact: []const u8 = "";
        var minimal: []const u8 = "";
        if (display.enabled and display.footer and usage.shown(display)) {
            w.writeAll("Total ") catch unreachable;
            const after_prefix = w.end;
            usage.write(&w, display) catch unreachable;
            const after_full = w.end;
            if (display.rate and usage.hasRate() and (display.input and usage.input != null or display.output and usage.output != null)) {
                const rate_start = w.end;
                w.print("{d:.1} tok/s", .{@as(f64, @floatFromInt(usage.rate_tokens)) * 1000 / @as(f64, @floatFromInt(usage.elapsed))}) catch unreachable;
                minimal = o.tty.note_buf[rate_start..w.end];
            }
            full = o.tty.note_buf[0..after_full];
            compact = o.tty.note_buf[after_prefix..after_full];
        }
        chrome.footer_note = full;
        chrome.footer_note_compact = compact;
        chrome.footer_note_minimal = minimal;
        o.refreshContext();
    }

    /// How full the context is, for the composer frame's bottom edge.
    /// Cheap enough to ask on every prompt — the size is arithmetic
    /// over a buffer length, and the limit is a non-blocking poll of a
    /// lookup that may already have finished — so `!` output, a reload
    /// and a fresh conversation all show up without anyone tracking
    /// them. There's no bar until a limit is known, since a bare edge
    /// is more honest than a share nobody can compute, and stats off
    /// leaves it bare too.
    pub fn refreshContext(o: *Output) void {
        const ed = o.composer orelse return;
        ed.context = null;
        // Only start looking up the limit after a reply. This also
        // lets enabling the meter later start it without another turn.
        if (!o.tty.stats.enabled or !o.tty.stats.context or !o.tty.replied) return;
        const tokens = if (o.context) |source| source.get(source.ctx) else null;
        const window = if (o.window) |source| source.get(source.ctx) else null;
        if (tokens) |used| if (window) |total| if (used > 0 and total > 0) {
            ed.context = .{ .used = used, .total = total };
        };
    }

    /// Reserve the last poll slot for the composer. A local command or
    /// EOF stops watching stdin until readLine can handle it.
    pub fn poll(o: *Output, fds: []posix.pollfd, timeout_ms: i32) !void {
        const ed = o.composer.?;
        const input = &fds[fds.len - 1];
        input.* = .{ .fd = if (ed.queued == null or ed.modalActive()) ed.input_fd else -1, .events = posix.POLL.IN, .revents = 0 };
        // Bound the existing wait, never the tool deadline. Check the
        // clock even on readable fds: a noisy child may never time out.
        const next = o.tty.nextFrame();
        const left: i32 = @intCast(@max(0, next - tui.session.milliseconds()));
        _ = try posix.poll(fds, if (timeout_ms < 0) left else @min(left, timeout_ms));
        if (o.background) |b| b.run(b.ctx);
        o.pumpClassifier() catch {};
        if (input.revents != 0 or tui.session.milliseconds() >= next) {
            const cols = o.transcriptCols();
            try o.prepare();
            try o.advanceTyping(false);
            if (o.tty.active > 0) {
                // Border-only frames reuse the last composed tool rows.
                if (o.tty.live != .activity or o.tty.now >= o.tty.activity_due) try o.renderActivities();
            } else if (cols != o.transcriptCols() and o.tty.pending.items.len > 0) try o.renderPartial();
            try o.showLive();
            try o.out.flush();
        }
    }

    /// Commit guidance only between model replies, never in the middle
    /// of a Markdown line or a tool group. Consume before polling again.
    pub fn takeSteering(o: *Output) Writer.Error![]const []const u8 {
        const ed = o.composer orelse return &.{};
        try o.prepare();
        const lines = ed.pending.items;
        if (lines.len == 0) return &.{};
        for (lines) |line| {
            const shown = tui.withImageIcons(o.allocator, line) catch return error.WriteFailed;
            defer o.allocator.free(shown);
            try o.message(shown, .{ .glyph = tui.prompt_rail, .style = o.railStyle() }, .user, false);
            try o.showPasted(line);
        }
        ed.pending.items.len = 0;
        try o.showLive();
        try o.out.flush();
        return lines;
    }

    /// A message from another agent, on its way into the conversation.
    /// `answered` says a finished reply stands before it. The model gets
    /// all of it; the transcript gets one summary row, because a notice
    /// that restates the whole message buries the work it interrupted.
    pub fn mail(o: *Output, from: []const u8, text: []const u8, answered: bool) Writer.Error!void {
        var buf: [96]u8 = undefined;
        const head = std.fmt.bufPrint(&buf, "Message from {s}", .{from}) catch "Message from another agent";
        switch (o.mode) {
            .tty => {
                const shown = mailLine(o.allocator, from, text) catch return error.WriteFailed;
                defer o.allocator.free(shown);
                try o.prepare();
                try o.message(shown, .{ .glyph = "📬", .style = .{ .fg = .cyan } }, .plain, true);
                try o.showLive();
                try o.out.flush();
            },
            // The parent gets both replies as one answer.
            .agent => if (answered) try o.emit(.{ .text = "\n\n" }),
            .text, .json, .acp => try o.emit(.{ .notice = head }),
        }
    }

    /// Discard queued steering without sending it, matching the interrupted
    /// turn contract when a turn stops early on a truncated tool call.
    pub fn dropSteering(o: *Output) Writer.Error!void {
        const ed = o.composer orelse return;
        try o.prepare();
        if (!(ed.dropPending() catch return error.WriteFailed)) return;
        try o.emit(.{ .notice = "Queued guidance not sent. Press Up to recall it." });
    }

    /// The size this event works at, whatever typeahead is waiting, and a
    /// clean screen when the terminal moved under the region. Reflowed
    /// rows aren't reachable by counting, and the region may be as tall as
    /// the screen, so a size change that reaches the frame clears here
    /// exactly as the editor clears on a resize at the prompt.
    fn prepare(o: *Output) Writer.Error!void {
        o.tty.screen = o.tty.screen_override orelse tui.size();
        o.tty.now = tui.session.milliseconds();
        if (o.tty.composer_shown) if (o.composer) |ed| ed.pollInput() catch return error.WriteFailed;
        const region = o.regionOf();
        const moved = if (o.tty.presented) |p|
            region.height > 0 and (p.cols != o.transcriptCols() or p.rows != o.tty.screen.rows)
        else
            false;
        // Height is checked against the anchor whether or not a region is
        // up, since a height-only resize in the gap between turns would
        // otherwise pad the next region for the old screen.
        const stale = if (region.anchor) |a| a.screen != @max(1, o.tty.screen.rows) else false;
        const dirty = if (o.composer) |ed| ed.screen_dirty else false;
        if (moved or dirty or stale) {
            if (o.composer) |ed| {
                ed.resized(o.tty.screen) catch return error.WriteFailed;
            } else {
                try region.erase(o.out);
                try o.out.writeAll("\x1b[H\x1b[2J");
                region.reset();
                region.anchorAt(o.tty.screen.rows, o.tty.screen.rows);
            }
            o.tty.presented = null;
            // Rows composed for the old width would wrap under the region.
            if (o.tty.live == .activity) {
                try o.renderActivities();
            } else if (o.tty.live == .text) try o.renderPartial();
        }
        if (o.composer) |ed| {
            if (ed.modalActive()) ed.clearSelection() catch return error.WriteFailed;
            if (!ed.holdingView() and (ed.transcript_pending or ed.browsing)) try o.follow();
        }
        // Work is about to become permanent, so the banner settles
        // above it first. A prompt submitted from the composer has
        // already done this in `leave`; this catches turns nobody
        // typed here, like a first prompt from the command line or mail.
        try o.commitSplash();
        // A hung-up terminal can't answer anything; its workers hear that
        // now instead of waiting on a question nobody can see.
        if (o.composer) |ed| if (ed.queued == .eof and o.questions.active())
            o.questions.dropAll("the terminal closed before the question was answered");
        while (o.questions.settled.items.len > 0) {
            const note = o.questions.settled.orderedRemove(0);
            defer o.allocator.free(note);
            try o.message(note, .{ .glyph = "💬", .style = .{ .fg = .cyan, .bold = true } }, .plain, false);
        }
    }

    fn endTextBlock(o: *Output) void {
        o.tty.gutter = true;
        if (o.tty.markdown) |*md| md.reset();
    }

    /// Narration earns one blank before the activity group that follows
    /// it. The blank belongs to the group's frame rather than to
    /// scrollback, so an interrupted tool takes it along and the notice
    /// supplies its own; tools inside the group stay tight.
    fn armActivityBlank(o: *Output) void {
        if (o.tty.last == .text) o.tty.activity_blank = true;
    }

    // -- Live region ----------------------------------------------------
    // Every buffer below is reused across chunks and turns, so steady
    // state streaming allocates only when a line outgrows its capacity.

    fn canvasOf(o: *Output) *tui.Canvas {
        if (o.tty.canvas == null) o.tty.canvas = tui.Canvas.init(o.allocator);
        return &o.tty.canvas.?;
    }

    /// The editor's region when there is a composer, because that's the
    /// one `readLine` takes over; Output's own otherwise.
    fn regionOf(o: *Output) *tui.Region {
        if (o.composer) |ed| return ed.region();
        if (o.tty.region == null) o.tty.region = tui.Region.init(o.allocator);
        return &o.tty.region.?;
    }

    fn transcriptCols(o: *const Output) usize {
        return o.tty.screen.usable();
    }

    fn beginFrame(o: *Output, cols: usize, rows: usize) Writer.Error!tui.View {
        return o.canvasOf().begin(.{ .cols = cols, .rows = rows }) catch error.WriteFailed;
    }

    /// The composer's frame colour, which a prompt's rail keeps once
    /// the frame itself is gone.
    fn railStyle(o: *const Output) tui.Style {
        if (o.composer) |ed| if (ed.chrome) |c| return c.border_style;
        return .{ .fg = tui.colors.accent };
    }

    /// The rail down a prompt's left edge. Only a diff's added and
    /// removed lines get a background. A spinner, a check mark, a
    /// red rail, a `📬` icon and the syntax colours already say
    /// what every other row is. Backgrounds under them made the whole
    /// session look highlighted, worse still when the terminal's
    /// background wasn't the theme's base and every tint stood farther
    /// off it than drawn, and the prompt's own slab painted the full
    /// width behind even a two-word sentence.
    fn drawRail(o: *Output, view: tui.View, top: usize, rows: usize) Writer.Error!void {
        for (top..top + rows) |y| _ = view.text(0, y, tui.prompt_rail, o.railStyle()) catch return error.WriteFailed;
    }

    /// Forget the live rows without touching the terminal. Whatever ends
    /// the event settles the region, so a commit and the composer coming
    /// back under it land in one flush.
    fn dropLive(o: *Output) void {
        o.tty.live = .none;
        o.tty.live_rows = 0;
    }

    /// Keep the composed frame as the live rows. The canvas goes on to
    /// commit other things, and typeahead alone may need these rows drawn
    /// again under nothing new, so they can't live in the canvas.
    fn setLive(o: *Output, rows: usize, live: Live) Writer.Error!void {
        if (o.tty.live_frame == null) o.tty.live_frame = .init(o.allocator);
        const frame = &o.tty.live_frame.?;
        frame.writer.end = 0;
        o.canvasOf().write(&frame.writer) catch return error.WriteFailed;
        o.tty.live_rows = rows;
        o.tty.live = live;
    }

    /// Present the live rows with the composer at the bottom of the
    /// screen, the cursor resting in the draft. Budgeting runs against
    /// the screen, not the span, so content taller than the span scrolls
    /// transcript into scrollback the way it always did; what's left of
    /// the span becomes padding between the transcript and the composer,
    /// inside the region, where commits erase it before anything
    /// permanent lands. The lot never exceeds the screen, since the
    /// terminal clamps cursor-up at its edge: a tall stream or activity
    /// group shows its tail, the draft keeps its viewport, and the blank
    /// between them goes before either does.
    fn showLive(o: *Output) Writer.Error!void {
        const focus_state: Focus.State = if (o.questions.active()) .waiting else o.focus.state;
        o.focus.publish(focus_state, &o.tty.todo);
        try o.focus.title(o.out, focus_state);
        if (o.composer) |ed| if (ed.holdingView()) return;
        const height = @max(1, o.tty.screen.rows);
        const region = o.regionOf();
        const ed = if (o.tty.composer_shown) o.composer else null;
        o.tty.pulsing = false;
        var text_buf: [512]u8 = undefined;
        var metrics_buf: [80]u8 = undefined;
        var queue_buf: [64]u8 = undefined;
        // Without a composer the activity rows already are the indicator.
        var motion: pulse.Motion = .running;
        var work = if (ed != null or o.tty.phase != null) o.status(&text_buf, &metrics_buf, o.transcriptCols(), &motion) else null;
        if (ed != null and o.tty.screen.cols >= 17 and !ed.?.modalActive()) if (work) |*w| {
            w.mark = (try o.runningMark(motion)).picture;
        };
        const has_todo = o.tty.todo.count > 0 and o.tty.todo.visible and o.tty.started != null;
        const agent_count = if (ed != null and o.tty.started != null) o.pinnedAgentCount() else 0;
        const has_agents = agent_count > 0;
        const browsing = if (o.tty.started != null) o.tty.browsing.rows() else 0;
        if (ed == null and o.tty.live_rows == 0 and work == null and !has_todo and !has_agents and browsing == 0) {
            o.pin_mouse = .{};
            try region.erase(o.out);
            o.tty.presented = null;
            return;
        }
        // The composer reserves first, short one row for the live tail, so
        // a stream can't squeeze the frame off a screen that can hold it.
        // The phase rides in its frame at no height; a modal or the plain
        // prompt has no frame, so it falls back to a live row, recomposing
        // a row shorter when the draft alone filled the screen.
        var fallback: usize = @intFromBool(ed == null and work != null);
        const draft = if (ed) |e| draft: {
            const chrome = e.chrome;
            defer e.chrome = chrome;
            e.status = work;
            defer e.status = null;
            if (e.chrome) |*c| {
                if (e.accept != null) {
                    c.footer_right = if (e.queueing() != null)
                        "Enter queues · Esc cancels"
                    else if (e.later.items.len > 0)
                        std.fmt.bufPrint(&queue_buf, "{d} queued · Esc cancels", .{e.later.items.len}) catch unreachable
                    else if (e.pending.items.len > 0 or e.queued != null)
                        "Queued · Esc cancels"
                    else
                        "Enter steers · -> queues · Esc cancels";
                } else if (o.tty.hovered_model) {
                    c.footer_right = "Click 3D model to orbit · drag/scroll once opened";
                }
            }
            var d = e.composeDraft(.{ .cols = o.tty.screen.cols, .rows = @max(1, height - @min(o.tty.live_rows, 1)) }) catch return error.WriteFailed;
            if (work != null and !d.status_shown) {
                fallback = 1;
                if (d.rows >= height and height > 1)
                    d = e.composeDraft(.{ .cols = o.tty.screen.cols, .rows = height - 1 }) catch return error.WriteFailed;
            }
            o.tty.pulsing = e.pulse_shown;
            break :draft d;
        } else null;
        const live_rows = o.tty.live_rows + fallback;
        const room = height - if (draft) |d| d.rows else 0;
        // The composer and one live row get space first; when tasks are shown,
        // keep at least the compact 1-line summary before letting extra live
        // rows consume the whole screen.
        // One blank before the composer once the turn has said anything,
        // live or committed, unless it would hide a live row or the compact
        // task line. The frame separates well enough when the screen gets tight.
        const can_pin = if (ed) |e| !e.modalActive() else false;
        const graphics = if (o.pictures) |pictures| pictures.graphics else false;
        if (can_pin) if (o.pin_io) |io| o.pin.refresh(o.allocator, io, o.tty.now, graphics);
        // The browser panel outranks every live row but the last, and folds
        // to one row before it goes.
        const min_reserved: usize = @as(usize, @intFromBool(live_rows > 0)) + @intFromBool(has_todo) + @intFromBool(has_agents);
        const web_rows = @min(browsing, room -| min_reserved);
        const pin_rows = if (can_pin) o.pin.rows(o.transcriptCols(), height, room -| web_rows -| min_reserved -| 1, graphics) else 0;
        const hovered_inspect: ?*const Journal.Entry = if (can_pin) o.findInspectEntry(o.tty.hovered_inspect) else null;
        const inspect_room = room -| web_rows -| pin_rows -| min_reserved -| 1;
        const inspect_rows: usize = if (hovered_inspect) |entry| inspectPeekRows(o.transcriptCols(), inspect_room, &entry.item.activity.entry, entry.item.activity.ok, entry.item.activity.fold.open) else 0;
        const show_focus = can_pin and o.focus.len > 0 and o.transcriptCols() >= 12;
        const spaced = draft != null and (show_focus or live_rows > 0 or has_todo or has_agents or o.tty.last != .none or pin_rows > 0 or web_rows > 0 or inspect_rows > 0);
        const layout = o.responsiveLayout(o.transcriptCols());
        // The focus subtitle doubles as the compact task panel.
        const expanded = layout.expand_tasks and !o.tty.todo.done;
        const task_panel = has_todo and (expanded or !show_focus);
        const full = if (task_panel) (if (expanded) 1 + o.tty.todo.count else 1) else 0;
        const agent_full = if (has_agents) (if (layout.expand_agents) 1 + @min(agent_count, layout.max_agent_rows) else 1) else 0;
        const panel_room = room -| pin_rows -| web_rows -| inspect_rows;
        var given: [4]usize = undefined;
        // Keep the title when space is tight. Reserve the subtitle before
        // expanding live output so a stream can't hide the current step.
        tui.layout.allocate(panel_room, &.{
            .{ .want = live_rows, .min = @intFromBool(live_rows > 0), .priority = 3 },
            .{ .want = agent_full, .min = @intFromBool(has_agents), .priority = 2 },
            .{ .want = full, .min = @intFromBool(task_panel), .priority = 1 },
            .{ .want = if (show_focus) 2 else @intFromBool(spaced), .min = @intFromBool(task_panel or show_focus), .priority = if (show_focus) 4 else 0 },
        }, &given);
        const shown = given[0];
        const agent_rows = given[1];
        const blank = given[3];
        var left = panel_room -| blank -| shown -| agent_rows;
        var todo_rows: usize = 0;
        var todo_gap: usize = 0;
        if (task_panel and left > 0) {
            if (shown > 0 and (left >= full + 1 or left >= 3)) {
                todo_gap = 1;
                left -= 1;
            }
            todo_rows = @min(full, left);
            left -= todo_rows;
        } else if (web_rows > 0 and shown > 0 and left > 0) todo_gap = 1;
        const seated = todo_rows > 0 or agent_rows > 0 or pin_rows > 0 or web_rows > 0 or inspect_rows > 0;
        const above = shown + web_rows + agent_rows + todo_rows + pin_rows + inspect_rows;
        const content = above + todo_gap + blank + if (draft) |d| d.rows else 0;
        if (draft != null and ed.?.gappedFor(o.tty.screen, content)) {
            ed.?.resized(o.tty.screen) catch return error.WriteFailed;
            ed.?.sendIcons() catch return error.WriteFailed;
            o.tty.presented = null;
        }
        const panel = if (ed) |e| e.overlayFrame() else false;
        const pad = if (draft != null and !panel) region.padding(content) + todo_gap else todo_gap;
        // The browser, agents, tasks and image pin sit on the composer, below
        // the padding. Without any of them, padding stays under the live rows.
        const lead = if (seated) pad else 0;
        const tail = blank + (if (seated) 0 else pad);

        const w = if (panel)
            ed.?.beginPanel(o.tty.screen, above + lead) catch return error.WriteFailed
        else
            region.begin();
        if (shown > 0) {
            const status_row: usize = @min(fallback, shown);
            if (shown > status_row) {
                try w.writeAll(tailRows(o.tty.live_frame.?.written(), o.tty.live_rows, shown - status_row));
                if (status_row > 0) try w.writeByte('\n');
            }
            if (status_row > 0) {
                const cols = o.transcriptCols();
                const view = try o.beginFrame(cols, 1);
                const x: usize = Gutter.marker(cols, 0);
                const s = work.?;
                const reserved = if (s.metrics.len > 0) tui.textWidth(s.metrics) + 2 else 0;
                const used = tui.drawPreview(view.sub(x, 0, cols -| x -| reserved, 1), s.text, .{}) catch return error.WriteFailed;
                if (s.metrics.len > 0) _ = view.text(x + used + 2, 0, s.metrics, dim_style) catch return error.WriteFailed;
                try o.canvasOf().write(w);
            }
        }
        var seated_drawn = false;
        if (inspect_rows > 0) {
            if (shown > 0) try w.writeByte('\n');
            for (0..lead) |_| try w.writeByte('\n');
            seated_drawn = true;
            const cols = o.transcriptCols();
            const view = try o.beginFrame(cols, inspect_rows);
            const a = &hovered_inspect.?.item.activity;
            try drawInspectPeek(view, cols, &a.entry, a.ok, a.fold.open);
            try o.canvasOf().write(w);
        }
        if (agent_rows > 0) {
            if (shown > 0 or seated_drawn) try w.writeByte('\n');
            if (!seated_drawn) for (0..lead) |_| try w.writeByte('\n');
            seated_drawn = true;
            const mark = try o.runningMark(if (agent_count > 1) .collaborating else .delegating);
            var rows_buf: [max_pinned_agents]AgentRow = undefined;
            const n = o.collectAgents(&rows_buf);
            const window = for (rows_buf[0..n]) |r| {
                if (r.context > 0) break if (o.window) |source| source.get(source.ctx) else null;
            } else null;
            const cols = o.transcriptCols();
            const view = try o.beginFrame(cols, agent_rows);
            try drawAgentsPanel(view, rows_buf[0..n], agent_rows, mark, o.tty.now, o.tty.started, window);
            try o.canvasOf().write(w);
        }
        if (web_rows > 0) {
            if (shown > 0 or seated_drawn) try w.writeByte('\n');
            if (!seated_drawn) for (0..lead) |_| try w.writeByte('\n');
            seated_drawn = true;
            const cols = o.transcriptCols();
            const now_ms = if (o.tty.now != 0) o.tty.now else tui.session.milliseconds();
            const mark = try o.browsingMark(now_ms);
            const view = try o.beginFrame(cols, web_rows);
            o.tty.browsing.draw(view, Gutter.marker(cols, 0), web_rows, now_ms, mark) catch return error.WriteFailed;
            try o.canvasOf().write(w);
        }
        if (todo_rows > 0) {
            if (shown > 0 or seated_drawn) try w.writeByte('\n');
            if (!seated_drawn) for (0..lead) |_| try w.writeByte('\n');
            seated_drawn = true;
            const list = &o.tty.todo;
            var marks: TodoMarks = .{};
            if (list.done) {
                marks.completed = (try o.runningMark(.done)).picture;
            } else if (todo_rows > 1) {
                var remaining = todo_rows - 1;
                for (list.items[0..list.count], 0..) |*item, i| {
                    if (remaining == 0) break;
                    if (list.state(i) != .active) continue;
                    marks.items[i] = try o.runningMark(pulse.label(item.slice()) orelse .thinking);
                    remaining -= 1;
                }
            }
            const view = try o.beginFrame(o.transcriptCols(), todo_rows);
            try drawTodoPanel(view, list, todo_rows, marks);
            try o.canvasOf().write(w);
        }
        if (pin_rows > 0) {
            if (shown > 0 or seated_drawn) try w.writeByte('\n');
            if (!seated_drawn) for (0..lead) |_| try w.writeByte('\n');
            const pixels = o.pin.frame(o.allocator, o.canvasOf(), o.transcriptCols(), pin_rows) catch return error.WriteFailed;
            // Graphics setup is not a row. Do not feed escape payloads to
            // the region diff: only the placeholder cells belong there.
            if (o.pin.setup_pending) {
                const id = o.pin.picture.?.id;
                if (o.pin_graphic != id) try o.deletePinGraphic();
                try o.out.writeAll(o.pin.setups.items);
                o.pin_graphic = id;
                o.pin.setup_pending = false;
            }
            try w.writeAll(pixels);
        }
        const body = above + lead;
        if (draft != null and !panel) {
            const focus_rows = if (show_focus) blank else 0;
            for (0..tail - focus_rows + @intFromBool(above > 0)) |_| try w.writeByte('\n');
            if (focus_rows > 0) {
                var detail_buf: [512]u8 = undefined;
                const subtitle = o.focus.detail(focus_state, &o.tty.todo, work, &detail_buf);
                try o.focus.draw(try o.beginFrame(o.transcriptCols(), focus_rows), focus_state, subtitle);
                try o.canvasOf().write(w);
                try w.writeByte('\n');
            }
        }
        const cursor: tui.Position = if (draft) |d| cursor: {
            if (panel) break :cursor ed.?.panelCursor(d.cursor);
            ed.?.writeDraft(w) catch return error.WriteFailed;
            break :cursor .{ .row = body + tail + d.cursor.row, .col = d.cursor.col };
        } else .{ .row = body -| 1, .col = lastRowCols(w.buffered()) };
        region.present(o.out, cursor) catch return error.WriteFailed;
        // The pin sits directly above the gap and draft, even when live
        // rows or padding shift the top of the region.
        if (pin_rows > 0 and o.pin.cad_active and o.pin.picture != null) {
            o.pin_mouse.place(o.transcriptCols(), room - tail - pin_rows, o.pin.frameSize(pin_rows));
        } else o.pin_mouse = .{};
        o.tty.presented = .{ .cols = o.transcriptCols(), .rows = o.tty.screen.rows };
    }

    /// Commit the composed frame to scrollback. Erasing the live rows and
    /// the composer, writing the final rows, and whatever `showLive` puts
    /// back under them land in the same flush, so a finished line settles
    /// in place rather than flickering, and a chunk of complete lines
    /// still costs one write.
    fn commitFrame(o: *Output) Writer.Error!void {
        if (o.composer) |ed| if (ed.holdingView()) {
            // Keep the physical region and cursor untouched. The journal
            // already owns this frame; only its distance from the tail changes.
            o.dropLive();
            o.tty.scroll_rows += o.canvasOf().rows;
            o.tty.deferred_rows += o.canvasOf().rows;
            o.tty.deferred_entries += 1;
            ed.transcript_pending = true;
            return;
        };
        try o.regionOf().erase(o.out);
        o.tty.presented = null;
        o.dropLive();
        try o.canvasOf().write(o.out);
        try o.landed();
        try o.out.writeByte('\n');
        // The canvas stops at the usable width, so nothing wrapped and
        // the row count is exact however tall the commit was.
        o.regionOf().advance(o.canvasOf().rows);
    }

    // -- Assistant text -------------------------------------------------

    fn advanceTyping(o: *Output, flush: bool) Writer.Error!void {
        if (!o.tty.typing.pending()) return;
        const part = o.tty.typing.take(o.tty.now, flush);
        if (part.len != 0) try o.ttyText(part);
    }

    fn ttyText(o: *Output, raw: []const u8) Writer.Error!void {
        var rest = raw;
        const pending = &o.tty.pending;
        while (std.mem.findScalar(u8, rest, '\n')) |at| {
            if (pending.items.len == 0) {
                try o.commitTextLine(rest[0..at]);
            } else {
                pending.appendSlice(o.allocator, rest[0..at]) catch return error.WriteFailed;
                try o.commitTextLine(pending.items);
                pending.clearRetainingCapacity();
            }
            rest = rest[at + 1 ..];
        }
        // A table commits whole, so its rows stay live until then.
        if (rest.len == 0 and o.markdownOf().held == null) {
            if (o.tty.typing.pending() and o.markdownOf().fence == null) {
                const cols = o.transcriptCols();
                const view = try o.beginFrame(cols, 1);
                const x = cols - contentCols(cols);
                if (o.replyShade()) |shade| {
                    _ = view.text(x, 0, "█", caret_style) catch return error.WriteFailed;
                    shadeRows(view, 0, shade);
                    try o.setLive(1, .text);
                } else {
                    try o.setLive(1, .text);
                    try o.drawCaret(x);
                }
            }
            return;
        }
        pending.appendSlice(o.allocator, rest) catch return error.WriteFailed;
        try o.renderPartial();
    }

    fn markdownOf(o: *Output) *tui.Markdown {
        if (o.tty.markdown == null) o.tty.markdown = tui.Markdown.init(o.allocator);
        o.tty.markdown.?.pictures = o.pictures;
        o.tty.markdown.?.notes = o.tableNotes(false);
        o.tty.markdown.?.panel_controls = o.hasMouse();
        return &o.tty.markdown.?;
    }

    fn hasMouse(o: *const Output) bool {
        const ed = o.composer orelse return false;
        return ed.term.options.mouse;
    }

    /// Notes fold only where a click can open them.
    fn tableNotes(o: *const Output, open: bool) tui.markdown.Notes {
        if (!o.hasMouse()) return .in_place;
        return if (open) .open else .folded;
    }

    // Outside Markdown and OSC 8 targets, never in the journal.
    fn drawCaret(o: *Output, gap: usize) Writer.Error!void {
        const w = &o.tty.live_frame.?.writer;
        try w.splatByteAll(32, gap);
        try caret_style.start(w);
        try w.writeAll("█\x1b[0m");
    }

    fn renderPartial(o: *Output) Writer.Error!void {
        const cols = o.transcriptCols();
        try o.commitTable(cols, o.tty.pending.items, true);
        const block = o.markdownOf().push(contentCols(cols), o.tty.pending.items, true) catch return error.WriteFailed;
        if (block) |original| {
            var b = original;
            const caret = o.tty.typing.wpm != 0 and o.tty.started != null and b.spans.len != 0 and !b.rule;
            const line = o.tty.pending.items;
            const spaces = line.len - std.mem.trimEnd(u8, line, " ").len;
            // A bare space before an unfinished Markdown marker survives
            // in the span but is trimmed by the canvas instead.
            const last = if (caret) b.spans[b.spans.len - 1] else tui.Span{ .text = "" };
            const trailing = last.text.len - std.mem.trimEnd(u8, last.text, " ").len;
            const tail = if (caret and b.wrap == .words) o.tty.typing.wordTail(cols) else 0;
            if (tail != 0 and spaces == 0 and trailing == 0) {
                b.word_tail = tail;
                b.rows = tui.measureSpans(contentCols(cols) - b.x, b.spans, .{ .wrap = b.wrap, .hanging = b.hanging, .word_tail = tail });
            }
            // Measured before its shade, which would fill the last row.
            const plain = try o.layBlock(cols, b, o.blockTop(b), o.tty.gutter, 0);
            if (!caret) if (o.blockShade(b)) |shade| shadeRows(plain, shadeTop(b, o.blockTop(b), o.tty.gutter), shade);
            try o.setLive(plain.rows, .text);
            if (caret) {
                const frame = &o.tty.live_frame.?;
                const used = lastRowCols(frame.written());
                // Markdown strips trailing prose spaces. Restore only those
                // missing from the live spans, not spaces already drawn.
                var gap = if (std.meta.eql(last.style, tui.Style{})) @max(spaces, trailing) else spaces -| trailing;
                const wraps = used + gap >= cols or ((spaces != 0 or trailing != 0) and used + gap + tail > cols);
                if (wraps) gap = @min(cols - 1, cols - contentCols(cols) + b.x + b.hanging);
                // A shaded row fills its width, so the caret goes in the
                // canvas with the words rather than after them.
                if (o.blockShade(b)) |shade| {
                    const top = o.blockTop(b);
                    const view = try o.layBlock(cols, b, top, o.tty.gutter, @intFromBool(wraps));
                    _ = view.text(if (wraps) gap else used + gap, view.rows - 1, "█", caret_style) catch return error.WriteFailed;
                    shadeRows(view, shadeTop(b, top, o.tty.gutter), shade);
                    try o.setLive(view.rows, .text);
                    return;
                }
                if (wraps) {
                    try frame.writer.writeByte('\n');
                    o.tty.live_rows += 1;
                }
                try o.drawCaret(gap);
            }
        } else if (o.tty.live == .text) o.dropLive();
    }

    fn flushPending(o: *Output) Writer.Error!void {
        return o.flushPendingEnding(true);
    }

    fn flushPendingEnding(o: *Output, ending: bool) Writer.Error!void {
        try o.advanceTyping(true);
        if (o.tty.pending.items.len > 0) {
            try o.commitTextLine(o.tty.pending.items);
            o.tty.pending.clearRetainingCapacity();
        }
        if (!ending) {
            if (o.markdownOf().held != null) try o.renderPartial();
            return;
        }
        if (o.tty.markdown) |*md| {
            const cols = o.transcriptCols();
            if (md.finish(contentCols(cols)) catch return error.WriteFailed) |block| try o.commitBlock(cols, block, md.source.items);
        }
    }

    fn commitTextLine(o: *Output, line: []const u8) Writer.Error!void {
        const cols = o.transcriptCols();
        try o.commitTable(cols, line, false);
        const block = o.markdownOf().push(contentCols(cols), line, false) catch return error.WriteFailed;
        if (block) |b| {
            try o.commitBlock(cols, b, o.markdownOf().source.items);
        } else if (o.tty.live == .text) o.dropLive();
    }

    /// Settle a held table once `line` shows it has ended.
    fn commitTable(o: *Output, cols: usize, line: []const u8, provisional: bool) Writer.Error!void {
        const md = o.markdownOf();
        const block = md.before(contentCols(cols), line, provisional) catch return error.WriteFailed;
        if (block) |b| try o.commitBlock(cols, b, md.source.items);
    }

    fn commitBlock(o: *Output, cols: usize, original: tui.markdown.Block, source: []const u8) Writer.Error!void {
        var scratch = std.heap.ArenaAllocator.init(o.allocator);
        defer scratch.deinit();
        var block = original;
        try o.attachLinks(scratch.allocator(), &block);
        try o.record(.{ .block = .{ .block = block, .source = source, .top = o.blockTop(block), .gutter = o.tty.gutter } });
        _ = try o.drawBlock(cols, block);
        try o.commitFrame();
        o.tty.last = .text;
        o.tty.gutter = false;
    }

    /// A table keeps its cells in the grid rather than in the block's
    /// spans, so resolving only the spans left every link in one dead.
    fn attachLinks(o: *Output, arena: std.mem.Allocator, block: *tui.markdown.Block) Writer.Error!void {
        const links = o.file_links orelse return;
        block.spans = links.attach(arena, block.spans) catch return error.WriteFailed;
        if (block.table) |grid| grid.spans = links.attach(arena, grid.spans) catch return error.WriteFailed;
    }

    fn responsiveLayout(o: *const Output, cols: usize) tui.responsive.Layout {
        const rows = if (o.tty.screen.rows > 0) o.tty.screen.rows else std.math.maxInt(usize);
        return tui.responsive.Layout.ofSize(.{ .cols = cols, .rows = rows });
    }

    fn contentCols(cols: usize) usize {
        return @max(1, cols -| Gutter.body(cols, 0));
    }

    fn drawBlock(o: *Output, cols: usize, block: tui.markdown.Block) Writer.Error!usize {
        return o.drawBlockAt(cols, block, o.blockTop(block), o.tty.gutter);
    }

    fn blockTop(o: *const Output, block: tui.markdown.Block) usize {
        return @intFromBool(block.blank_before or (o.tty.gutter and o.tty.last == .activity));
    }

    fn drawBlockAt(o: *Output, cols: usize, block: tui.markdown.Block, top: usize, gutter: bool) Writer.Error!usize {
        const view = try o.layBlock(cols, block, top, gutter, 0);
        if (o.blockShade(block)) |shade| shadeRows(view, shadeTop(block, top, gutter), shade);
        return view.rows;
    }

    const caret_style: tui.Style = .{ .fg = tui.colors.caret };

    fn replyShade(o: *const Output) ?tui.Shade {
        const known = o.background_color orelse return null;
        return theme.replyShade(known.* orelse return null);
    }

    /// Pictures and rules stand between shaded rows on the terminal's own
    /// background.
    fn blockShade(o: *const Output, block: tui.markdown.Block) ?tui.Shade {
        if (block.picture != null or block.image != null or block.rule) return null;
        return o.replyShade();
    }

    /// The gap above a new section stays clear, which is what separates
    /// it; a blank row inside one is shaded with it.
    fn shadeTop(block: tui.markdown.Block, top: usize, gutter: bool) usize {
        return if (block.section or gutter) top else 0;
    }

    /// Starts a cell left of the text, clear of the gutter's marker.
    fn shadeRows(view: tui.View, top: usize, shade: tui.Shade) void {
        const x = view.cols -| contentCols(view.cols) -| 1;
        view.sub(x, top, view.cols, view.rows).tint(shade);
    }

    /// Draws a block without its shade, over `spare` empty rows.
    fn layBlock(o: *Output, cols: usize, block: tui.markdown.Block, top: usize, gutter: bool, spare: usize) Writer.Error!tui.View {
        const view = try o.beginFrame(cols, top + block.rows + spare);
        const marker = Gutter.marker(cols, 0);
        if (block.timeline != .none and cols > 2) {
            const first = if (block.timeline == .start) top else 0;
            for (first..view.rows) |y| {
                const node = y == top and block.timeline != .body;
                _ = view.text(marker, y, if (node) "●" else "│", if (node) .{ .fg = .cyan } else dim_style) catch return error.WriteFailed;
            }
        }
        if (gutter and cols > 2) _ = view.text(marker, top, "●", .{ .fg = tui.colors.accent, .bold = true }) catch return error.WriteFailed;
        const width = contentCols(cols);
        block.draw(view.sub(cols - width, top, width, block.rows)) catch return error.WriteFailed;
        return view;
    }

    // -- Activity -------------------------------------------------------

    const Show = enum { time, rate, all };

    /// Elapsed, and the provider's rate when a sample exists and the
    /// width can hold both without crowding out what they describe.
    fn metrics(o: *Output, buf: []u8, cols: usize, start: i64, show: Show) []const u8 {
        if (o.tty.started == null or cols < 32) return "";
        var w = Writer.fixed(buf);
        const seconds = @divTrunc(o.tty.now - start, 1000);
        if (seconds >= 60) w.print("{d}m {d:0>2}s", .{ @divTrunc(seconds, 60), @mod(seconds, 60) }) catch unreachable else w.print("{d}s", .{seconds}) catch unreachable;
        if (o.tty.stats.enabled and show != .time and cols >= 54) if (o.tty.request) |r| {
            // Counts wait for a width that still fits the shortcuts.
            var display = o.tty.stats;
            if (show != .all or cols < 90) {
                display.input = false;
                display.output = false;
            }
            if (r.stats.shown(display)) {
                w.writeAll(" · ") catch unreachable;
                r.stats.write(&w, display) catch unreachable;
            }
        };
        return w.buffered();
    }

    /// Leave the action readable before spending cells on timing.
    fn drawMetrics(o: *Output, view: tui.View, row: usize, entry: *const Activity, window: ?u64) Writer.Error!usize {
        if (entry.preview != null) return view.cols;
        var time_buf: [80]u8 = undefined;
        const timing = o.metrics(&time_buf, view.cols, entry.started, if (entry.kind == .tool) .rate else .time);
        if (timing.len == 0) return view.cols;
        var buf: [128]u8 = undefined;
        var w = Writer.fixed(&buf);
        if (entry.context > 0 and view.cols >= 54) {
            writeContext(&w, entry.context, window) catch unreachable;
            w.writeAll(" · ") catch unreachable;
        }
        w.writeAll(timing) catch unreachable;
        const text = w.buffered();
        const x = view.cols -| tui.textWidth(text);
        if (x < 24) return view.cols;
        _ = view.text(x, row, text, dim_style) catch return error.WriteFailed;
        return x - 2;
    }

    /// The main loading indicator: the model phase while one runs, then
    /// the newest activity once tools take over. Activity rows keep their
    /// own spinner and task either way, so parallel subagents stay
    /// tellable apart; this names what the turn is waiting on now. The
    /// command is byte-capped before the canvas clips it to cells.
    fn status(o: *Output, text_buf: []u8, metrics_buf: []u8, cols: usize, motion: *pulse.Motion) ?tui.Status {
        var start = o.tty.requestStart();
        if (o.tty.phase) |phase| motion.* = switch (phase) {
            .waiting, .renewing => .waiting,
            .thinking => .thinking,
            .writing => .typing,
            .preparing => if (o.firstPreview()) |entry| entry.motion() else .planning,
            .retrying => .retrying,
        };
        const text = if (o.tty.phase == .retrying)
            std.fmt.bufPrint(text_buf, "{s} {s}, retrying in {d}s", .{
                o.tty.frame(), o.tty.retry.reason, @divTrunc(@max(0, o.tty.retry.until - o.tty.now) + 999, 1000),
            }) catch unreachable
        else if (o.tty.phase) |phase|
            std.fmt.bufPrint(text_buf, "{s} {s}", .{ o.tty.frame(), phase.label() }) catch unreachable
        else if (o.tty.active > 0) running: {
            const entry = for (0..o.tty.active) |n| {
                const one = &o.tty.activities.items[o.tty.active - 1 - n];
                if (one.preview == null) break one;
            } else break :running std.fmt.bufPrint(text_buf, "{s} Preparing tool call", .{o.tty.frame()}) catch unreachable;
            motion.* = if (o.tty.browsing.activeCall() != null) .browsing else entry.motion();
            start = entry.started;
            const step = std.mem.trim(u8, entry.step.items, " \t\r\n");
            const detail = std.mem.trim(u8, entry.detail.items, " \t\r\n");
            const name = std.mem.trim(u8, entry.name.items, " \t\r\n");
            const what = if (step.len > 0) step else if (detail.len > 0) detail else name;
            var end = @min(what.len, text_buf.len - 16);
            while (end > 0 and end < what.len and what[end] & 0xc0 == 0x80) end -= 1;
            break :running std.fmt.bufPrint(text_buf, "{s} Running {s}", .{ o.tty.frame(), what[0..end] }) catch unreachable;
        } else return null;
        return .{
            .text = text,
            .spinner_bytes = o.tty.frame().len + 1,
            .tick = @intCast(@divTrunc(@max(0, o.tty.now - o.tty.frameStart()), tui.Status.tick_ms)),
            .metrics = o.metrics(metrics_buf, cols, start, .all),
        };
    }

    fn appendActivity(o: *Output) Writer.Error!*Activity {
        const t = &o.tty;
        if (t.active == t.activities.items.len) t.activities.append(o.allocator, .{}) catch return error.WriteFailed;
        const entry = &t.activities.items[t.active];
        t.active += 1;
        return entry;
    }

    /// Running work sits before parsed calls that haven't started, so a
    /// script's children stay under the script rather than under the queue.
    fn addActivity(o: *Output) Writer.Error!*Activity {
        _ = try o.appendActivity();
        const t = &o.tty;
        const at = for (t.activities.items[0 .. t.active - 1], 0..) |*entry, i| {
            if (entry.preview != null) break i;
        } else return &t.activities.items[t.active - 1];
        const spare = t.activities.items[t.active - 1];
        var i = t.active - 1;
        while (i > at) : (i -= 1) t.activities.items[i] = t.activities.items[i - 1];
        t.activities.items[at] = spare;
        return &t.activities.items[at];
    }

    fn fillActivity(o: *Output, entry: *Activity, kind: Activity.Kind, depth: u8, id: []const u8, name: []const u8, detail: []const u8) Writer.Error!void {
        entry.kind = kind;
        entry.depth = depth;
        entry.started = o.tty.now;
        entry.took = null;
        entry.context = 0;
        entry.step.clearRetainingCapacity();
        entry.model.clearRetainingCapacity();
        entry.results.clearRetainingCapacity();
        entry.classify_id = 0;
        entry.classify_state = .none;
        entry.raw_args.clearRetainingCapacity();
        entry.raw_output.clearRetainingCapacity();
        entry.classification.clearRetainingCapacity();
        entry.outcome.clearRetainingCapacity();
        entry.logo = null;
        entry.preview = null;
        // Event slices die with the call that produced them, and a tool
        // outlives that call, so its row owns copies in reused buffers.
        try o.setBuffer(&entry.id, id);
        _ = try o.setActivityName(entry, kind, name);
        try o.setBuffer(&entry.detail, if (kind == .tool and std.mem.eql(u8, detail, name)) "" else detail);
    }

    /// The label a person reads, refreshed when a streamed name grows.
    /// True when it changed.
    fn setActivityName(o: *Output, entry: *Activity, kind: Activity.Kind, name: []const u8) Writer.Error!bool {
        const copy = o.allocator.dupe(u8, name) catch return error.WriteFailed;
        defer o.allocator.free(copy);
        const label = if (kind == .tool) toolLabel(copy) else titleCase(copy);
        if (std.mem.eql(u8, entry.name.items, label)) return false;
        try o.setBuffer(&entry.name, label);
        return true;
    }

    fn setBuffer(o: *Output, buffer: *std.ArrayList(u8), text: []const u8) Writer.Error!void {
        buffer.clearRetainingCapacity();
        buffer.appendSlice(o.allocator, text) catch return error.WriteFailed;
    }

    fn findActivity(o: *Output, kind: Activity.Kind, id: []const u8) ?*Activity {
        for (o.tty.activities.items[0..o.tty.active]) |*entry| {
            if (entry.kind == kind and std.mem.eql(u8, entry.id.items, id)) return entry;
        }
        return null;
    }

    /// Remove a running entry, parking its buffers in the spare slot the
    /// caller still reads the finished row from.
    fn takeActivity(o: *Output, at: usize) *Activity {
        const t = &o.tty;
        const removed = t.activities.items[at];
        var i = at;
        while (i + 1 < t.active) : (i += 1) t.activities.items[i] = t.activities.items[i + 1];
        t.active -= 1;
        t.activities.items[t.active] = removed;
        return &t.activities.items[t.active];
    }

    fn renderActivities(o: *Output) Writer.Error!void {
        if (o.tty.active == 0) return o.dropLive();
        const dock_agents = o.composer != null and o.tty.started != null;
        const cols = o.transcriptCols();
        const top: usize = @intFromBool(o.tty.activity_blank);
        const window = for (o.tty.activities.items[0..o.tty.active]) |*entry| {
            if (entry.kind == .agent and dock_agents) continue;
            if (entry.context > 0) break if (o.window) |source| source.get(source.ctx) else null;
        } else null;
        var rows: usize = 0;
        for (o.tty.activities.items[0..o.tty.active]) |*entry| {
            if (entry.kind == .agent and dock_agents) continue;
            rows += activityRows(cols, entry);
        }
        if (rows == 0) return o.dropLive();
        rows += top;
        const view = try o.beginFrame(cols, rows);
        var row = top;
        for (o.tty.activities.items[0..o.tty.active]) |*entry| {
            if (entry.kind == .agent and dock_agents) continue;
            const end = try o.drawMetrics(view, row, entry, window);
            const queued = entry.preview != null and o.tty.phase == null;
            try drawActivity(view, end, row, entry, if (queued) "○" else o.tty.frame(), if (queued) dim_style else .{ .fg = tui.colors.running }, tool_style, "", o.tty.started != null and entry.preview == null);
            row += activityRows(cols, entry);
        }
        try o.setLive(rows, .activity);
        o.tty.activity_due = o.tty.nextTick(Tty.frame_ms);
    }

    /// Commit one finished row, spending any blank the group was owed.
    /// Whatever commits first carries it, including a subagent that
    /// finishes before its parent tool. Long details wrap with a hanging
    /// indent so settled tool rows show the whole summarized command.
    fn commitActivity(o: *Output, cols: usize, entry: *const Activity, ok: bool, suffix: []const u8) Writer.Error!void {
        if (try o.coalesceActivityRead(entry, ok, suffix)) return;
        const top: usize = @intFromBool(o.tty.activity_blank);
        o.tty.activity_blank = false;
        try o.record(.{ .activity = .{ .entry = entry.*, .ok = ok, .suffix = suffix, .top = top } });
        try o.drawCommittedFold(cols, entry, ok, suffix, top, .{});
        try o.commitFrame();
    }

    /// Collapse an adjacent successful `Read` activity row for the same file
    /// (from external harnesses such as agy, vibe, muse, or MCP) into the
    /// previous settled row.
    fn coalesceActivityRead(o: *Output, entry: *const Activity, ok: bool, suffix: []const u8) Writer.Error!bool {
        if (o.tty.last != .activity or !ok or suffix.len != 0) return false;
        if (entry.kind != .tool or entry.results.items.len != 0 or entry.classify_id != 0) return false;
        if (!std.mem.eql(u8, std.mem.trim(u8, entry.name.items, " \t\r\n"), "Read")) return false;
        const path = readDisplayPath(std.mem.trim(u8, entry.detail.items, " \t\r\n"));
        if (path.len == 0) return false;
        const entries = o.tty.journal.entries.items;
        if (entries.len == 0) return false;
        const idx = entries.len - 1;
        if (entries[idx].item != .activity) return false;
        const prev = &entries[idx].item.activity;
        if (!prev.ok or prev.suffix.len != 0) return false;
        if (prev.entry.kind != .tool or prev.entry.depth != entry.depth) return false;
        if (prev.entry.results.items.len != 0 or prev.entry.classify_id != 0) return false;
        if (!std.mem.eql(u8, std.mem.trim(u8, prev.entry.name.items, " \t\r\n"), "Read")) return false;
        const prev_trimmed = std.mem.trim(u8, prev.entry.detail.items, " \t\r\n");
        const prev_path = readDisplayPath(prev_trimmed);
        if (!std.mem.eql(u8, prev_path, path)) return false;
        if (prev_path.len < prev.entry.detail.items.len) {
            const start = @intFromPtr(prev_path.ptr) - @intFromPtr(prev.entry.detail.items.ptr);
            if (start > 0) std.mem.copyForwards(u8, prev.entry.detail.items[0..prev_path.len], prev_path);
            prev.entry.detail.shrinkRetainingCapacity(prev_path.len);
        }
        prev.reads += 1;
        prev.entry.took = null;
        o.tty.activity_blank = false;
        o.tty.last = .activity;
        try o.renderActivities();
        try o.refreshJournalEntry(o.transcriptCols(), idx);
        return true;
    }

    fn allocInspectId(o: *Output) u64 {
        if (o.classifier) |c| return c.allocId();
        const id = o.tty.next_inspect_id;
        o.tty.next_inspect_id += 1;
        return id;
    }

    fn beginInspect(o: *Output, entry: *Activity, summary: []const u8, raw_args: []const u8) void {
        var scratch: std.heap.ArenaAllocator = .init(o.allocator);
        defer scratch.deinit();
        const script = classifier_mod.extractScript(scratch.allocator(), raw_args);
        const id = o.allocInspectId();
        entry.classify_id = id;
        if (script.len > 0) o.setBuffer(&entry.raw_args, classifier_mod.clipHead(script, max_inspect_bytes)) catch {};
        if (o.classifier) |c| if (c.active()) {
            entry.classify_state = .pending_start;
            c.enqueueStart(id, summary, raw_args);
        };
    }

    fn finishInspect(o: *Output, entry: *Activity, ok: bool, output: []const u8) void {
        if (entry.kind != .tool or !isShellLabel(std.mem.trim(u8, entry.name.items, " \t\r\n"))) return;
        if (entry.classify_id == 0) entry.classify_id = o.allocInspectId();
        const clean = o.allocator.dupe(u8, output) catch return;
        defer o.allocator.free(clean);
        const stripped = std.mem.trim(u8, withoutEscapes(clean), " \t\r\n");
        if (stripped.len > 0) o.setBuffer(&entry.raw_output, classifier_mod.clipTail(stripped, max_inspect_bytes)) catch {};
        if (o.classifier) |c| if (c.active()) {
            entry.classify_state = .pending_end;
            c.enqueueEnd(entry.classify_id, ok, entry.took, entry.detail.items, entry.classification.items, entry.raw_args.items, stripped);
        };
    }

    fn findInspectEntry(o: *const Output, maybe_id: ?u64) ?*const Journal.Entry {
        const id = maybe_id orelse return null;
        if (id == 0) return null;
        const entries = o.tty.journal.entries.items;
        var i = entries.len;
        while (i > 0) {
            i -= 1;
            const entry = &entries[i];
            if (entry.item == .activity and entry.item.activity.entry.classify_id == id) return entry;
        }
        return null;
    }

    /// Drains completed headless classifications and updates running or
    /// settled `Execute` rows without blocking the terminal loop.
    pub fn pumpClassifier(o: *Output) Writer.Error!void {
        const c = o.classifier orelse return;
        if (c.takeWarning()) |warning| {
            o.warn("{s}", .{warning});
        }
        var scratch: std.heap.ArenaAllocator = .init(o.allocator);
        defer scratch.deinit();
        var results: std.ArrayList(classifier_mod.Result) = .empty;
        c.poll(scratch.allocator(), &results);
        if (results.items.len == 0) return;

        var live_dirty = false;
        const cols = o.transcriptCols();
        for (results.items) |res| {
            var updated_live = false;
            for (o.tty.activities.items[0..o.tty.active]) |*entry| {
                if (entry.classify_id != res.id) continue;
                // Don't let a late `start` reply clobber a completed `end`.
                if (res.phase == .start and entry.classify_state == .done) {
                    updated_live = true;
                    break;
                }
                if (res.label.len > 0) try o.setBuffer(&entry.classification, res.label);
                if (res.outcome.len > 0) try o.setBuffer(&entry.outcome, res.outcome);
                entry.classify_state = if (!res.ok) .failed else if (res.phase == .end) .done else .classified;
                updated_live = true;
                live_dirty = true;
                break;
            }
            if (updated_live) continue;
            const entries = o.tty.journal.entries.items;
            var idx: usize = entries.len;
            while (idx > 0) {
                idx -= 1;
                if (entries[idx].item != .activity) continue;
                const a = &entries[idx].item.activity;
                if (a.entry.classify_id != res.id) continue;
                if (res.phase == .start and a.entry.classify_state == .done) break;
                const before_cap = entries[idx].arena.queryCapacity();
                const ea = entries[idx].arena.allocator();
                if (res.label.len > 0) {
                    const copy = ea.dupe(u8, res.label) catch break;
                    a.entry.classification = .fromOwnedSlice(copy);
                }
                if (res.outcome.len > 0) {
                    const copy = ea.dupe(u8, res.outcome) catch break;
                    a.entry.outcome = .fromOwnedSlice(copy);
                }
                a.entry.classify_state = if (!res.ok) .failed else if (res.phase == .end) .done else .classified;
                const after_cap = entries[idx].arena.queryCapacity();
                if (after_cap > before_cap) o.tty.journal.retained +|= after_cap - before_cap;
                try o.refreshJournalEntry(cols, idx);
                break;
            }
        }
        if (live_dirty) {
            try o.renderActivities();
            try o.showLive();
            try o.out.flush();
        }
    }

    fn refreshJournalEntry(o: *Output, cols: usize, at: usize) Writer.Error!void {
        const entries = o.tty.journal.entries.items;
        const was = try o.rowsOf(cols, &entries[at]);
        entries[at].rows = null;
        if (o.composer == null and o.tty.region == null) return;
        const region = o.regionOf();
        const anchor = region.anchor orelse return;
        const visible = anchor.screen - anchor.span;
        const now = try o.rowsOf(cols, &entries[at]);
        o.tty.presented = null;
        if (o.tty.scroll_rows != 0) {
            if (at + o.tty.deferred_entries >= entries.len) {
                o.tty.deferred_rows = o.tty.deferred_rows -| was + now;
            }
            o.paintWindow(visible -| o.tty.scroll_rows, o.tty.scroll_rows) catch return error.WriteFailed;
            return;
        }
        var up = was;
        for (entries[at + 1 ..]) |*entry| up += try o.rowsOf(cols, entry);
        if (up > visible) return;
        if (was == now) {
            const bytes = o.itemBytes(cols, entries[at].item) catch return error.WriteFailed;
            var row: usize = 0;
            while (row < now) : (row += 1) {
                const line = tailRows(bytes, now, now - row);
                const end = std.mem.findScalar(u8, line, '\n') orelse line.len;
                region.patch(o.out, up - row, line[0..end]) catch return error.WriteFailed;
            }
            o.tty.painted_rows = 0;
            try o.showLive();
            try o.out.flush();
            return;
        }
        region.rewind(o.out, up) catch return error.WriteFailed;
        const bytes = o.itemBytes(cols, entries[at].item) catch return error.WriteFailed;
        try o.out.writeAll(bytes);
        region.advance(now);
        for (entries[at + 1 ..]) |*entry| {
            const count = try o.rowsOf(cols, entry);
            if (count == 0) continue;
            const more = o.itemBytes(cols, entry.item) catch return error.WriteFailed;
            try o.out.writeAll(more);
            region.advance(count);
        }
        try o.showLive();
        try o.out.flush();
    }

    /// A finished shell call: its title, what ran, and the start of what
    /// came back.
    fn commitShell(o: *Output, cols: usize, entry: *const Activity, ran: []const u8, output: []const u8) Writer.Error!void {
        const detail = std.mem.trim(u8, entry.detail.items, " \t\r\n");
        const summary = std.mem.trim(u8, ran, " \t\r\n");
        // Without a label the row's detail already is the actions.
        const title = if (std.mem.eql(u8, detail, summary)) "" else detail;
        if (title.len == 0 and summary.len == 0) return o.commitActivity(cols, entry, true, "");
        const clean = o.allocator.dupe(u8, output) catch return error.WriteFailed;
        defer o.allocator.free(clean);
        const shell: Journal.Shell = .of(title, summary, withoutEscapes(clean), entry.depth, @intFromBool(o.tty.activity_blank));
        o.tty.activity_blank = false;
        try o.record(.{ .shell = shell });
        try o.drawShell(cols, shell);
        try o.commitFrame();
    }

    fn drawShell(o: *Output, cols: usize, shell: Journal.Shell) Writer.Error!void {
        const x = Gutter.body(cols, shell.depth);
        const room = cols -| x;
        const title = [_]tui.Span{.{ .text = shell.title, .style = .{ .bold = true } }};
        const title_rows = tui.measureSpans(room, &title, .{ .wrap = .words });
        var wrapped: [2][]const u8 = undefined;
        const ran = wrapped[0..wrapActivityDetail(shell.actions, room, 0, &wrapped)];
        const shown = shell.shown();
        const unkept = if (shell.fold.open) shell.total - shell.kept else 0;
        const view = try o.beginFrame(cols, shell.top + title_rows + ran.len + shown + @intFromBool(unkept > 0) + @intFromBool(shell.folds()));
        _ = view.text(Gutter.marker(cols, shell.depth), shell.top, "✓", dim_style) catch return error.WriteFailed;
        _ = tui.drawSpans(view.sub(x, shell.top, room, title_rows), &title, .{ .wrap = .words }) catch return error.WriteFailed;
        var row = shell.top + title_rows;
        const plain: Activity = .{};
        for (ran) |line| {
            _ = drawDetail(view.sub(x, row, room, 1), &plain, shell.actions, line) catch return error.WriteFailed;
            row += 1;
        }
        const text_x = @min(x + Gutter.step, cols -| 1);
        var lines: Journal.Shell.Lines = .{ .rest = shell.output };
        for (0..shown) |_| {
            const line = lines.next() orelse break;
            _ = view.text(x, row, if (row + 1 == view.rows) "└" else "│", dim_style) catch return error.WriteFailed;
            _ = tui.drawPreview(view.sub(text_x, row, cols -| text_x, 1), line, dim_style) catch return error.WriteFailed;
            row += 1;
        }
        var buf: [80]u8 = undefined;
        if (unkept > 0) {
            _ = view.text(x, row, "│", dim_style) catch return error.WriteFailed;
            const note = std.fmt.bufPrint(&buf, "… {d} more line{s} not kept", .{ unkept, if (unkept == 1) "" else "s" }) catch unreachable;
            _ = view.text(text_x, row, note, dim_style) catch return error.WriteFailed;
            row += 1;
        }
        if (shell.folds()) {
            _ = view.text(x, row, "└", dim_style) catch return error.WriteFailed;
            const more = if (shell.fold.open) "▴ show less" else std.fmt.bufPrint(&buf, "+{d} lines{s}", .{
                shell.total - shown,
                if (shell.fold.hover) " · click to expand" else "",
            }) catch unreachable;
            const style: tui.Style = if (shell.fold.hover) .{ .fg = .cyan, .underline = true } else dim_style;
            _ = view.text(text_x, row, more, style) catch return error.WriteFailed;
        }
    }

    fn drawCommitted(o: *Output, cols: usize, entry: *const Activity, ok: bool, suffix: []const u8, top: usize) Writer.Error!void {
        return o.drawCommittedFold(cols, entry, ok, suffix, top, .{});
    }

    fn drawInspectActivity(o: *Output, cols: usize, entry: *const Activity, ok: bool, suffix: []const u8, top: usize, fold: Fold) Writer.Error!void {
        const icon = if (ok) "✓" else "✗";
        const icon_style: tui.Style = if (ok) dim_style else .{ .fg = .red, .bold = true };
        const verb_style: tui.Style = if (fold.hover) .{ .fg = .cyan, .bold = true } else if (ok) tool_style else failed_style;
        const x = Gutter.marker(cols, entry.depth);
        const text_x = @min(x + Gutter.step + verb_cols, cols -| 1);
        const detail = std.mem.trim(u8, entry.detail.items, " \t\r\n");
        const label = std.mem.trim(u8, entry.classification.items, " \t\r\n");
        const outcome = std.mem.trim(u8, entry.outcome.items, " \t\r\n");
        const header_text = if (label.len > 0) label else detail;
        var took_buf: [32]u8 = undefined;
        const took = if (entry.took) |ms| text: {
            var w = Writer.fixed(&took_buf);
            duration(&w, ms) catch unreachable;
            break :text w.buffered();
        } else "";
        const hint = if (fold.hover and !fold.open) " · click to expand" else "";

        if (!fold.open) {
            const verb = std.mem.trim(u8, entry.name.items, " \t\r\n");
            const verb_label = if (verb.len > 0) verb else "Execute";
            const has_outcome = outcome.len > 0;
            const rows = top + 1 + @intFromBool(has_outcome);
            const view = try o.beginFrame(cols, rows);
            _ = view.text(x, top, icon, icon_style) catch return error.WriteFailed;
            const name_room = @min(verb_cols, cols -| (x + Gutter.step));
            _ = tui.drawPreview(view.sub(x + Gutter.step, top, name_room, 1), verb_label, verb_style) catch return error.WriteFailed;
            const reserve_took = if (took.len > 0 and cols >= text_x + took.len + 12) took.len + 2 else 0;
            const room = (cols - reserve_took) -| text_x;
            const hint_w = if (hint.len > 0 and room > tui.textWidth(hint) + 4) tui.textWidth(hint) else 0;
            var used: usize = 0;
            if (room > hint_w) {
                const header_style: tui.Style = if (label.len > 0) .{} else dim_style;
                used = if (label.len > 0)
                    tui.drawPreview(view.sub(text_x, top, room - hint_w, 1), header_text, header_style) catch return error.WriteFailed
                else
                    drawDetail(view.sub(text_x, top, room - hint_w, 1), entry, detail, header_text) catch return error.WriteFailed;
                if (hint_w > 0) {
                    used += view.text(text_x + used, top, hint, .{ .fg = .cyan, .underline = true }) catch return error.WriteFailed;
                }
            }
            if (suffix.len > 0 and text_x + used + tui.textWidth(suffix) <= cols - reserve_took) {
                used += view.text(text_x + used, top, suffix, dim_style) catch return error.WriteFailed;
            }
            if (reserve_took > 0) drawNote(view, top, text_x + used, noteEdge(cols), took) catch return error.WriteFailed;
            if (has_outcome) {
                const row = top + 1;
                const prefix = "└ ";
                const px = @min(x + Gutter.step, cols -| 1);
                const out_style: tui.Style = if (ok) dim_style else .{ .fg = .red };
                const p_used = view.text(px, row, prefix, dim_style) catch return error.WriteFailed;
                _ = tui.drawPreview(view.sub(px + p_used, row, cols -| (px + p_used), 1), outcome, out_style) catch return error.WriteFailed;
            }
            return;
        }

        // Expanded inline view: full classification, outcome, summary, script, and output tail.
        const max_script_lines = 40;
        const max_output_lines = 12;
        const body_x = @min(x + Gutter.step, cols -| 1);
        const body_room = cols -| body_x;
        const content_x = @min(body_x + 2, cols -| 1);
        const content_room = cols -| content_x;

        var total_rows: usize = top + 1; // header
        if (outcome.len > 0) total_rows += 1;
        if (label.len > 0 and detail.len > 0 and !std.mem.eql(u8, label, detail)) total_rows += 1;

        var script_count: usize = 0;
        var script_more: usize = 0;
        const script_text = std.mem.trim(u8, entry.raw_args.items, " \t\r\n");
        if (script_text.len > 0) {
            total_rows += 1; // "script" heading
            var it = std.mem.splitScalar(u8, script_text, '\n');
            while (it.next()) |_| {
                if (script_count < max_script_lines) script_count += 1 else script_more += 1;
            }
            total_rows += script_count + @intFromBool(script_more > 0);
        }

        var output_count: usize = 0;
        var output_more: usize = 0;
        const out_text = std.mem.trim(u8, entry.raw_output.items, " \t\r\n");
        if (out_text.len > 0) {
            total_rows += 1; // "output" heading
            var it = std.mem.splitScalar(u8, out_text, '\n');
            while (it.next()) |_| {
                if (output_count < max_output_lines) output_count += 1 else output_more += 1;
            }
            total_rows += output_count + @intFromBool(output_more > 0);
        }
        total_rows += 1; // collapse footer

        const view = try o.beginFrame(cols, total_rows);
        const verb = std.mem.trim(u8, entry.name.items, " \t\r\n");
        const verb_label = if (verb.len > 0) verb else "Execute";
        _ = view.text(x, top, icon, icon_style) catch return error.WriteFailed;
        const name_room = @min(verb_cols, cols -| (x + Gutter.step));
        _ = tui.drawPreview(view.sub(x + Gutter.step, top, name_room, 1), verb_label, verb_style) catch return error.WriteFailed;
        const reserve_took = if (took.len > 0 and cols >= text_x + took.len + 12) took.len + 2 else 0;
        const room = (cols - reserve_took) -| text_x;
        var used: usize = 0;
        if (room > 0) {
            used = tui.drawPreview(view.sub(text_x, top, room, 1), header_text, .{ .bold = true }) catch return error.WriteFailed;
        }
        if (reserve_took > 0) drawNote(view, top, text_x + used, noteEdge(cols), took) catch return error.WriteFailed;

        var row = top + 1;
        if (outcome.len > 0) {
            _ = view.text(body_x, row, "│", dim_style) catch return error.WriteFailed;
            const out_label = "outcome: ";
            const ol_w = view.text(content_x, row, out_label, dim_style) catch return error.WriteFailed;
            _ = tui.drawPreview(view.sub(content_x + ol_w, row, content_room -| ol_w, 1), outcome, if (ok) .{} else failed_style) catch return error.WriteFailed;
            row += 1;
        }
        if (label.len > 0 and detail.len > 0 and !std.mem.eql(u8, label, detail)) {
            _ = view.text(body_x, row, "│", dim_style) catch return error.WriteFailed;
            const sum_label = "summary: ";
            const sl_w = view.text(content_x, row, sum_label, dim_style) catch return error.WriteFailed;
            _ = drawDetail(view.sub(content_x + sl_w, row, content_room -| sl_w, 1), entry, detail, detail) catch return error.WriteFailed;
            row += 1;
        }
        if (script_text.len > 0) {
            _ = view.text(body_x, row, "│", dim_style) catch return error.WriteFailed;
            _ = view.text(content_x, row, "script", dim_style) catch return error.WriteFailed;
            row += 1;
            var it = std.mem.splitScalar(u8, script_text, '\n');
            for (0..script_count) |_| {
                const line = std.mem.trimEnd(u8, it.next() orelse "", "\r");
                _ = view.text(body_x, row, "│", dim_style) catch return error.WriteFailed;
                _ = tui.drawPreview(view.sub(content_x, row, content_room, 1), line, .{}) catch return error.WriteFailed;
                row += 1;
            }
            if (script_more > 0) {
                var buf: [48]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "… +{d} more line{s}", .{ script_more, if (script_more == 1) "" else "s" }) catch unreachable;
                _ = view.text(body_x, row, "│", dim_style) catch return error.WriteFailed;
                _ = view.text(content_x, row, msg, dim_style) catch return error.WriteFailed;
                row += 1;
            }
        }
        if (out_text.len > 0) {
            _ = view.text(body_x, row, "│", dim_style) catch return error.WriteFailed;
            _ = view.text(content_x, row, "output", dim_style) catch return error.WriteFailed;
            row += 1;
            var it = std.mem.splitScalar(u8, out_text, '\n');
            // Skip ahead so the tail is shown when output exceeds the cap.
            for (0..output_more) |_| _ = it.next();
            for (0..output_count) |_| {
                const line = std.mem.trimEnd(u8, it.next() orelse "", "\r");
                _ = view.text(body_x, row, "│", dim_style) catch return error.WriteFailed;
                _ = tui.drawPreview(view.sub(content_x, row, content_room, 1), line, dim_style) catch return error.WriteFailed;
                row += 1;
            }
            if (output_more > 0) {
                var buf: [48]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "… {d} earlier line{s} hidden", .{ output_more, if (output_more == 1) "" else "s" }) catch unreachable;
                _ = view.text(body_x, row, "│", dim_style) catch return error.WriteFailed;
                _ = view.text(content_x, row, msg, dim_style) catch return error.WriteFailed;
                row += 1;
            }
        }
        _ = view.text(body_x, row, "└", dim_style) catch return error.WriteFailed;
        const close_style: tui.Style = if (fold.hover) .{ .fg = .cyan, .underline = true } else dim_style;
        _ = tui.drawPreview(view.sub(content_x, row, body_room -| 2, 1), "▴ show less", close_style) catch return error.WriteFailed;
    }

    fn inspectPeekRows(cols: usize, room: usize, entry: *const Activity, ok: bool, is_open: bool) usize {
        _ = ok;
        _ = is_open;
        if (cols < 24 or room < 3) return 0;
        var wanted: usize = 2; // top border + bottom border
        if (std.mem.trim(u8, entry.outcome.items, " \t\r\n").len > 0) wanted += 1;
        const script = std.mem.trim(u8, entry.raw_args.items, " \t\r\n");
        const detail = std.mem.trim(u8, entry.detail.items, " \t\r\n");
        const src = if (script.len > 0) script else detail;
        if (src.len > 0) {
            var count: usize = 0;
            var it = std.mem.splitScalar(u8, src, '\n');
            while (it.next() != null and count < 4) count += 1;
            wanted += count;
        }
        if (std.mem.trim(u8, entry.raw_output.items, " \t\r\n").len > 0) wanted += 1;
        return @min(@min(wanted, 9), room);
    }

    fn drawInspectPeek(view: tui.View, cols: usize, entry: *const Activity, ok: bool, is_open: bool) Writer.Error!void {
        const rows = view.rows;
        if (rows < 3 or cols < 24) return;
        const x = Gutter.marker(cols, 0);
        const room = cols -| x;
        const inner_x = @min(x + 2, cols -| 1);
        const inner_room = cols -| inner_x;
        const border_style: tui.Style = .{ .fg = .cyan };
        const label = std.mem.trim(u8, entry.classification.items, " \t\r\n");
        const detail = std.mem.trim(u8, entry.detail.items, " \t\r\n");
        const outcome = std.mem.trim(u8, entry.outcome.items, " \t\r\n");
        const script = std.mem.trim(u8, entry.raw_args.items, " \t\r\n");
        const out_text = std.mem.trim(u8, entry.raw_output.items, " \t\r\n");

        // Top border: ┌ Execute/Bash · <status> · <classification|summary|classifying…>
        const verb = std.mem.trim(u8, entry.name.items, " \t\r\n");
        const verb_label = if (verb.len > 0) verb else "Execute";
        var used = view.text(x, 0, "┌ ", border_style) catch return error.WriteFailed;
        used += view.text(x + used, 0, if (ok) "✓ " else "✗ ", if (ok) .{ .fg = .cyan, .bold = true } else failed_style) catch return error.WriteFailed;
        used += view.text(x + used, 0, verb_label, if (ok) .{ .fg = .cyan, .bold = true } else failed_style) catch return error.WriteFailed;
        if (entry.took) |ms| {
            var buf: [32]u8 = undefined;
            var w = Writer.fixed(&buf);
            duration(&w, ms) catch unreachable;
            if (room > used + 3 + w.buffered().len) {
                used += view.text(x + used, 0, " · ", dim_style) catch return error.WriteFailed;
                used += view.text(x + used, 0, w.buffered(), dim_style) catch return error.WriteFailed;
            }
        }
        const title = if (label.len > 0) label else if (entry.classify_state == .pending_start) "classifying…" else detail;
        if (title.len > 0 and room > used + 4) {
            used += view.text(x + used, 0, " · ", dim_style) catch return error.WriteFailed;
            _ = tui.drawPreview(view.sub(x + used, 0, room - used, 1), title, .{}) catch return error.WriteFailed;
        }

        var row: usize = 1;
        const limit = rows - 1;
        if (row < limit and outcome.len > 0) {
            _ = view.text(x, row, "│", border_style) catch return error.WriteFailed;
            const lw = view.text(inner_x, row, "outcome: ", dim_style) catch return error.WriteFailed;
            _ = tui.drawPreview(view.sub(inner_x + lw, row, inner_room -| lw, 1), outcome, if (ok) .{} else failed_style) catch return error.WriteFailed;
            row += 1;
        }
        const src = if (script.len > 0) script else detail;
        if (row < limit and src.len > 0) {
            const reserve_out: usize = @intFromBool(out_text.len > 0 and row + 1 < limit);
            var it = std.mem.splitScalar(u8, src, '\n');
            while (row + reserve_out < limit) {
                const raw_line = it.next() orelse break;
                const line = std.mem.trimEnd(u8, raw_line, "\r");
                _ = view.text(x, row, "│", border_style) catch return error.WriteFailed;
                _ = tui.drawPreview(view.sub(inner_x, row, inner_room, 1), line, dim_style) catch return error.WriteFailed;
                row += 1;
            }
        }
        if (row < limit and out_text.len > 0) {
            const start = if (std.mem.findScalarLast(u8, out_text, '\n')) |nl| nl + 1 else 0;
            const tail = std.mem.trimEnd(u8, out_text[start..], "\r");
            _ = view.text(x, row, "│", border_style) catch return error.WriteFailed;
            const lw = view.text(inner_x, row, "out: ", dim_style) catch return error.WriteFailed;
            _ = tui.drawPreview(view.sub(inner_x + lw, row, inner_room -| lw, 1), tail, if (ok) dim_style else failed_style) catch return error.WriteFailed;
            row += 1;
        }
        while (row < limit) : (row += 1) {
            _ = view.text(x, row, "│", border_style) catch return error.WriteFailed;
        }
        _ = view.text(x, limit, "└ ", border_style) catch return error.WriteFailed;
        _ = tui.drawPreview(view.sub(inner_x, limit, inner_room, 1), if (is_open) "click row to collapse" else "click row to expand inline", dim_style) catch return error.WriteFailed;
    }

    fn drawCommittedFold(o: *Output, cols: usize, entry: *const Activity, ok: bool, suffix: []const u8, top: usize, fold: Fold) Writer.Error!void {
        if (hasInspectState(entry, fold)) {
            return o.drawInspectActivity(cols, entry, ok, suffix, top, fold);
        }
        const layout = o.responsiveLayout(cols);
        const icon = if (ok) "✓" else "✗";
        const style: tui.Style = if (ok) dim_style else .{ .fg = .red, .bold = true };
        const verb_style = if (ok) tool_style else failed_style;
        const x = Gutter.marker(cols, entry.depth);
        const raw = std.mem.trim(u8, entry.name.items, " \t\r\n");
        const name_width = @min(nameRoom(entry, cols), @min(tui.textWidth(raw), cols -| (x + Gutter.step)));
        const detail = std.mem.trim(u8, entry.detail.items, " \t\r\n");
        const detail_x = x + Gutter.step + name_width + 2;
        const suffix_width = tui.textWidth(suffix);
        const looks_x = x + Gutter.step + verb_cols;
        var took_buf: [32]u8 = undefined;
        const took = if (entry.took) |ms| text: {
            var w = Writer.fixed(&took_buf);
            duration(&w, ms) catch unreachable;
            break :text w.buffered();
        } else "";
        if (!layout.expand_scripts and suffix.len == 0 and entry.kind != .agent and entry.results.items.len == 0 and (isLooking(entry, detail) or (std.mem.eql(u8, raw, "Execute") and std.mem.find(u8, detail, actions.separator) != null))) {
            const view = try o.beginFrame(cols, top + 1);
            try drawCompactActivity(view, cols, top, entry, icon, style, verb_style, detail, took);
            return;
        }
        if (layout.expand_scripts and suffix.len == 0 and cols >= looks_x + 12 and (entry.results.items.len > 0 or isLooking(entry, detail))) {
            var looks: [16]ActionLine = undefined;
            const room = cols - looks_x;
            var shown = actionLines(detail, room, &looks);
            // The time belongs to what ran, not to what was only read.
            const ran = took.len > 0 and room >= took.len + 24 and for (shown) |line| {
                if (std.mem.eql(u8, line.label, "Execute")) break true;
            } else false;
            if (ran) shown = actionLines(detail, room - took.len - 2, &looks);
            var timed = !ran;
            var reports: [16]WebReport = undefined;
            const found = WebReport.all(entry.results.items, &reports);
            // A script that searches a lot keeps each one short.
            const limit: usize = if (found.len > 2) 3 else 5;
            var rows = shown.len;
            for (found) |report| rows += report.rows(limit);
            for (shown) |*line| line.report = WebReport.claim(found, line.query);
            // A hidden or computed query gets a line of its own.
            for (found) |report| rows += @intFromBool(!report.claimed);
            const view = try o.beginFrame(cols, top + rows);
            _ = view.text(x, top, icon, style) catch return error.WriteFailed;
            var row = top;
            var note_buf: [32]u8 = undefined;
            for (shown, 0..) |line, i| {
                _ = view.text(x + Gutter.step, row, line.label, if (i == 0) verb_style else tool_style) catch return error.WriteFailed;
                const place = view.sub(looks_x, row, room, 1);
                var used = if (line.text.len > 0) drawDetail(place, entry, detail, line.text) catch return error.WriteFailed else 0;
                if (line.note.len > 0 and line.note[0] != '+') {
                    drawNote(place, 0, used, noteEdge(cols) - looks_x, line.note) catch return error.WriteFailed;
                } else {
                    used += place.text(used, 0, line.gap(), dim_style) catch return error.WriteFailed;
                    used += place.text(used, 0, line.note, dim_style) catch return error.WriteFailed;
                }
                if (!timed and std.mem.eql(u8, line.label, "Execute")) {
                    drawNote(place, 0, used, noteEdge(cols) - looks_x, took) catch return error.WriteFailed;
                    timed = true;
                }
                row += 1;
                const report = line.report orelse continue;
                if (line.note.len == 0) report.drawCount(place, used, noteEdge(cols) - looks_x, &note_buf) catch return error.WriteFailed;
                row = report.draw(view, looks_x, row, limit) catch return error.WriteFailed;
            }
            var labelled = false;
            for (found) |report| {
                if (report.claimed) continue;
                if (!labelled) _ = view.text(x + Gutter.step, row, actions.Look.Kind.label(.web), tool_style) catch return error.WriteFailed;
                labelled = true;
                const place = view.sub(looks_x, row, room, 1);
                var quoted_buf: [400]u8 = undefined;
                const quoted = std.fmt.bufPrint(&quoted_buf, "\"{s}\"", .{firstLine(report.query, 360)}) catch unreachable;
                const used = drawDetail(place, entry, quoted, quoted) catch return error.WriteFailed;
                report.drawCount(place, used, noteEdge(cols) - looks_x, &note_buf) catch return error.WriteFailed;
                row = report.draw(view, looks_x, row + 1, limit) catch return error.WriteFailed;
            }
            return;
        }
        const whole = if (cols > detail_x) cols - detail_x else 0;
        const reserve = if (took.len > 0 and detail.len > 0 and whole >= took.len + 24) took.len + 2 else 0;
        const room = whole - reserve;
        // A subagent's task is a whole prompt, so only its start shows.
        const fits_one = entry.kind == .agent or detail.len == 0 or room == 0 or
            (std.mem.findScalar(u8, detail, '\n') == null and
                tui.textWidth(detail) + (if (suffix.len > 0) suffix_width else 0) <= room);
        if (fits_one or room < 12) {
            const view = try o.beginFrame(cols, top + activityRows(cols, entry));
            try drawActivity(view, cols - reserve, top, entry, icon, style, verb_style, suffix, false);
            if (reserve > 0) drawNote(view, top, detail_x + tui.textWidth(detail), noteEdge(cols), took) catch return error.WriteFailed;
            return;
        }
        var lines: [16][]const u8 = undefined;
        const count = wrapActivityDetail(detail, room, suffix_width, &lines);
        const view = try o.beginFrame(cols, top + count);
        _ = view.text(x, top, icon, style) catch return error.WriteFailed;
        _ = tui.drawPreview(view.sub(x + Gutter.step, top, @min(nameRoom(entry, cols), cols -| (x + Gutter.step)), 1), raw, verb_style) catch return error.WriteFailed;
        if (reserve > 0) drawNote(view, top, detail_x + @min(room, tui.textWidth(lines[0])), noteEdge(cols), took) catch return error.WriteFailed;
        for (lines[0..count], 0..) |line, i| {
            const is_last = i + 1 == count;
            if (is_last and suffix.len > 0 and room > suffix_width + 4) {
                const used = drawDetail(view.sub(detail_x, top + i, room - suffix_width, 1), entry, detail, line) catch return error.WriteFailed;
                _ = view.text(detail_x + used, top + i, suffix, dim_style) catch return error.WriteFailed;
            } else {
                _ = drawDetail(view.sub(detail_x, top + i, room, 1), entry, detail, line) catch return error.WriteFailed;
            }
        }
    }

    /// A file a running script just read or changed, settled above its row.
    fn fileChange(o: *Output, line: []const u8) Writer.Error!void {
        if (o.mode != .tty or o.tty.active == 0) return;
        var report = change.Report.parse(line) orelse return;
        // A loop over the whole tree shouldn't bury the conversation.
        if (o.tty.changes > max_changes) return;
        // These are the top-level model's counts, not the cost of the
        // file operation or of a delegated agent's request.
        const usage: ResponseStats = if (report.depth == 0)
            if (o.tty.request) |request| if (request.done) request.stats else .{} else .{}
        else
            .{};
        try o.prepare();
        try o.flushPending();
        o.endTextBlock();
        o.armActivityBlank();
        if (try o.coalesceRead(&report, usage)) {
            if (o.tty.changes == 0) o.tty.changes = 1;
            return;
        }
        o.tty.changes += 1;
        const elided = o.tty.changes > max_changes;
        var scratch: std.heap.ArenaAllocator = .init(o.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const full = if (elided) null else o.wholeWrite(a, &report);
        var full_marks: []const u8 = "";
        if (!elided) if (o.servers) |servers| {
            if (full) |*f| {
                full_marks = servers.marks(a, f);
                report.marks = report.endMarks(a, full_marks) catch return error.WriteFailed;
            } else report.marks = servers.marks(a, &report);
        };
        // A diff stands apart from the rows around it; bare reads stack.
        const diff = !elided and report.lines.len > 0;
        const top: usize = @intFromBool(o.tty.activity_blank or (diff and o.tty.last == .activity));
        o.tty.activity_blank = diff;
        const text = if (elided) "" else line;
        const shown_usage: ResponseStats = if (elided) .{} else usage;
        try o.record(.{ .change = .{
            .text = text,
            .marks = report.marks,
            .top = top,
            .full = if (full) |f| f.lines else "",
            .full_marks = full_marks,
            .usage = shown_usage,
        } });
        try o.drawChange(o.transcriptCols(), if (elided) null else report, top, .{}, shown_usage, 1);
        try o.commitFrame();
        o.tty.last = .activity;
        try o.renderActivities();
        try o.showLive();
        try o.out.flush();
    }

    /// Collapse an adjacent read of the same file into the last settled row.
    fn coalesceRead(o: *Output, report: *const change.Report, usage: ResponseStats) Writer.Error!bool {
        if (o.tty.last != .activity or report.kind != .read) return false;
        const entries = o.tty.journal.entries.items;
        if (entries.len == 0) return false;
        const idx = entries.len - 1;
        if (entries[idx].item != .change) return false;
        const c = &entries[idx].item.change;
        if (c.text.len == 0) return false;
        const prev = change.Report.parse(c.text) orelse return false;
        if (prev.kind != .read or prev.depth != report.depth or !std.mem.eql(u8, prev.path, report.path)) return false;
        c.reads += 1;
        if (usage.shown(o.tty.stats)) c.usage = usage;
        o.tty.activity_blank = false;
        o.tty.last = .activity;
        try o.renderActivities();
        try o.refreshJournalEntry(o.transcriptCols(), idx);
        return true;
    }

    /// One card of `/diff`, between turns. `full` has every line of a card
    /// that can unfold.
    pub fn diffCard(o: *Output, line: []const u8, full: []const u8) Writer.Error!void {
        const report = change.Report.parse(line) orelse return;
        try o.commitSplash();
        o.tty.screen = o.tty.screen_override orelse tui.size();
        try o.record(.{ .change = .{ .text = line, .marks = "", .top = 0, .full = full } });
        try o.drawChange(o.transcriptCols(), report, 0, .{}, .{}, 1);
        try o.commitFrame();
    }

    /// Read now, because the script can change the file again at any time.
    fn wholeWrite(o: *Output, arena: std.mem.Allocator, report: *const change.Report) ?change.Report {
        const io = o.io orelse return null;
        if (report.kind != .write or report.hidden() == 0) return null;
        const dir = std.Io.Dir.cwd();
        // Opening a pipe would hang.
        const stat = dir.statFile(io, report.path, .{}) catch return null;
        if (stat.kind != .file) return null;
        const text = dir.readFileAlloc(io, report.path, arena, .limited(change.max_report_file_bytes)) catch return null;
        return report.whole(arena, text) catch null;
    }

    // Wait only for the launcher. The opener itself can live as long as
    // the browser. The URL is a positional argument, never shell source.
    fn openLink(io: std.Io, url: []const u8) void {
        var select: [Pin.max_path + 16]u8 = undefined;
        var child = std.process.spawn(io, .{
            .argv = if (comptime platform.is_windows) argv: {
                if (webLink(url)) break :argv platform.open_argv ++ [_][]const u8{url};
                // Opening a program or a script would run it, and the model
                // writes these links, so show where the file is instead.
                var path_buf: [Pin.max_path]u8 = undefined;
                const path = localLinkPath(&path_buf, url) orelse return;
                const arg = std.fmt.bufPrint(&select, "/select,{s}", .{path}) catch return;
                std.mem.replaceScalar(u8, arg["/select,".len..], '/', '\\');
                break :argv &.{ "explorer.exe", arg };
            } else &.{ "/bin/sh", "-c", comptime platform.open_argv[0] ++ " \"$1\" &", "open-link", url },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch return;
        _ = child.wait(io) catch return;
    }

    fn webLink(url: []const u8) bool {
        for ([_][]const u8{ "https://", "http://", "mailto:" }) |scheme| if (std.ascii.startsWithIgnoreCase(url, scheme)) return true;
        return false;
    }

    /// Decode a local path or `file://` URL into `buf`, returning null for
    /// remote URLs, malformed paths, or paths outside `Pin.max_path`.
    fn localLinkPath(buf: *[Pin.max_path]u8, url: []const u8) ?[]const u8 {
        const raw = if (std.mem.startsWith(u8, url, "file://")) blk: {
            var rest = url["file://".len..];
            if (std.mem.startsWith(u8, rest, "localhost/")) rest = rest["localhost".len..];
            if (!std.mem.startsWith(u8, rest, "/")) return null;
            if (comptime platform.is_windows) {
                if (rest.len >= 3 and std.ascii.isAlphabetic(rest[1]) and rest[2] == ':') rest = rest[1..];
            }
            if (rest.len > buf.len) return null;
            @memcpy(buf[0..rest.len], rest);
            break :blk std.Uri.percentDecodeInPlace(buf[0..rest.len]);
        } else blk: {
            if (std.mem.find(u8, url, "://") != null) return null;
            break :blk url;
        };
        return if (Pin.validPath(raw)) raw else null;
    }

    fn pinIfCadLink(o: *Output, url: []const u8) !bool {
        const io = o.pin_io orelse return false;
        var buf: [Pin.max_path]u8 = undefined;
        const path = localLinkPath(&buf, url) orelse return false;
        const cwd = std.Io.Dir.cwd();
        const stat = cwd.statFile(io, path, .{}) catch return false;
        if (stat.kind != .file) return false;
        const file = cwd.openFile(io, path, .{}) catch return false;
        defer file.close(io);
        var head: [64 * 1024]u8 = undefined;
        const n = file.readPositionalAll(io, &head, 0) catch return false;
        if (n == 0 or tui.cad.detect(head[0..n]) == null) return false;
        return o.pinFile(path);
    }

    // -- Folds ----------------------------------------------------------

    /// Hover highlights a fold control; clicking toggles the hidden rows.
    /// Hovering an inspectable `Execute` row also shows a live peek card
    /// above the composer until the pointer leaves.
    fn pointer(o: *Output, screen: tui.Size, event: tui.Transcript.Pointer) !void {
        // Convert the visible row to its distance from the journal tail.
        const offset = o.tty.scroll_rows;
        var p = event;
        p.visible += offset;
        if (p.above) |*above| above.* += offset;
        o.tty.screen = o.tty.screen_override orelse screen;
        const cols = o.transcriptCols();
        const entries = o.tty.journal.entries.items;
        var hit: ?usize = null;
        var selection: ?tui.markdown.panels.Selection = null;
        var on_link = false;
        var next_inspect: ?u64 = null;
        var next_model = false;
        var clicked_model: ?[]const u8 = null;
        var below: usize = 0;
        var i = entries.len;
        while (i > 0 and below < p.visible) {
            i -= 1;
            const rows = try o.rowsOf(cols, &entries[i]);
            defer below += rows;
            if (below + rows <= offset) continue;
            if (entries[i].item == .block) {
                const b = entries[i].item.block;
                if (b.block.picture != null and b.block.model_path.len != 0) {
                    if (p.above) |above| if (above > below and above <= below + rows) {
                        next_model = true;
                        on_link = true;
                        if (p.click) clicked_model = b.block.model_path;
                    };
                }
            }
            if (entries[i].item == .block or entries[i].item == .activity) {
                const row = if (p.above) |above| if (above > below and above <= below + rows) rows - (above - below) else null else null;
                if (entries[i].item == .block and entries[i].item.block.block.panels_layout != null) {
                    if (try o.panelHit(&entries[i], cols, rows, below, row, p)) |next| {
                        on_link = true;
                        if (p.click and !std.meta.eql(next, entries[i].item.block.selection)) {
                            selection = next;
                            hit = i;
                        }
                    }
                    continue;
                }
                if (try o.linkHit(&entries[i], cols, rows, below, row, p)) on_link = true;
            }
            const Control = struct { state: *Fold, header: usize, row: usize, any_row: bool = false, inspect_id: u64 = 0 };
            const control: Control = switch (entries[i].item) {
                .activity => |*a| blk: {
                    if (!isInspectable(&a.entry)) continue;
                    break :blk .{ .state = &a.fold, .header = a.top, .row = if (a.fold.open) rows - 1 else a.top, .any_row = true, .inspect_id = a.entry.classify_id };
                },
                .change => |*c| blk: {
                    if (c.full.len == 0) continue;
                    break :blk .{ .state = &c.fold, .header = c.top, .row = foldRow(c, rows) };
                },
                .plan_row => |*r| blk: {
                    if (r.detail.len == 0) continue;
                    break :blk .{ .state = &r.fold, .header = r.top, .row = r.top };
                },
                .shell => |*c| blk: {
                    if (!c.folds()) continue;
                    break :blk .{ .state = &c.fold, .header = c.top, .row = rows - 1 };
                },
                .block => |*b| blk: {
                    if (b.block.notes == null) continue;
                    break :blk .{ .state = &b.fold, .header = rows - 1, .row = rows - 1 };
                },
                else => continue,
            };
            const over = if (p.above) |above| above > below and above <= below + rows and
                (control.any_row or rows - (above - below) == control.header or rows - (above - below) == control.row) else false;
            if (over) {
                hit = i;
                if (control.inspect_id != 0) next_inspect = control.inspect_id;
            }
            if (over == control.state.hover) continue;
            control.state.hover = over;
            const above = below + rows - control.row;
            if (above <= offset or above > p.visible or (over and p.click)) continue;
            const bytes = try o.itemBytes(cols, entries[i].item);
            const line = tailRows(bytes, rows, rows - control.row);
            o.tty.painted_rows = 0;
            try o.regionOf().patch(o.out, above - offset, line[0..std.mem.findScalar(u8, line, '\n').?]);
        }
        if (o.composer) |ed| try ed.term.linkPointer(on_link);
        if (p.click) if (hit) |at| try o.activateControl(cols, at, p.visible, selection);
        var pinned = false;
        if (clicked_model) |path| pinned = try o.pinFile(path);
        const inspect_changed = next_inspect != o.tty.hovered_inspect;
        const model_changed = next_model != o.tty.hovered_model;
        if (pinned or inspect_changed or model_changed) {
            o.tty.hovered_inspect = next_inspect;
            o.tty.hovered_model = next_model;
            if (pinned or o.composer != null) {
                try o.showLive();
                try o.out.flush();
            }
        }
    }

    const LinkRun = struct { row: usize, start: usize, end: usize };

    fn panelHit(o: *Output, entry: *Journal.Entry, cols: usize, rows: usize, below: usize, row: ?usize, p: tui.Transcript.Pointer) !?tui.markdown.panels.Selection {
        const b = &entry.item.block;
        const left = cols -| contentCols(cols);
        const col = p.click_col orelse p.hover_col;
        const inside = row != null and row.? >= b.top and col != null and col.? >= left and col.? < cols and o.hasMouse();
        if (!inside and entry.hover == null) return null;
        if (inside and !p.click) if (entry.hover) |run| {
            if (row.? == run.row and col.? >= run.start and col.? < run.end) return b.selection;
        };
        // Hit the very layout that produced the cells, including wide glyphs.
        try o.drawItem(cols, entry.item);
        const layout = &o.tty.replay.?.panel_layout;
        const target = if (inside) layout.hit(col.? - left, row.? - b.top, b.selection) else null;
        var next: ?LinkRun = null;
        if (target) |tab| {
            const run: LinkRun = .{ .row = row.?, .start = left + tab.start, .end = left + tab.end };
            const cells = o.canvasOf().cells.items[run.row * cols ..];
            for (cells[run.start..run.end]) |*cell| {
                cell.style = .{ .fg = .cyan, .bold = true, .reverse = true, .underline = cell.style.reverse };
            }
            next = run;
        }
        try o.patchHover(entry, rows, below, p.visible, next);
        return if (target) |tab| tab.selection else null;
    }

    // Keep coordinates rather than borrowing URLs from the replay canvas.
    fn linkHit(o: *Output, entry: *Journal.Entry, cols: usize, rows: usize, below: usize, row: ?usize, p: tui.Transcript.Pointer) !bool {
        const col = p.click_col orelse p.hover_col;
        const old = entry.hover;
        const inside = row != null and col != null and col.? < cols;
        if (!inside and old == null) return false;
        if (!p.click and inside) if (old) |run| {
            if (row.? == run.row and col.? >= run.start and col.? < run.end) return true;
        };
        switch (entry.item) {
            .block => |b| if (b.block.table == null) {
                for (b.block.spans) |span| {
                    if (span.style.link_url.len != 0) break;
                } else return false;
            },
            .activity => |a| if (a.entry.results.items.len == 0) return false,
            else => return false,
        }
        try o.drawItem(cols, entry.item);
        const frame = o.canvasOf();
        var next: ?LinkRun = null;
        var pinned_link = false;
        if (inside and row.? < frame.rows and col.? < frame.cols) {
            const cells = frame.cells.items[row.? * frame.cols ..][0..frame.cols];
            const url = cells[col.?].style.link_url;
            if (url.len != 0) {
                if (p.click_col != null) {
                    if (try o.pinIfCadLink(url)) {
                        pinned_link = true;
                    } else if (o.io) |io| openLink(io, url);
                }
                var start = col.?;
                var end = start + 1;
                while (start > 0 and std.mem.eql(u8, cells[start - 1].style.link_url, url)) start -= 1;
                while (end < cells.len and std.mem.eql(u8, cells[end].style.link_url, url)) end += 1;
                next = .{ .row = row.?, .start = start, .end = end };
                for (cells[start..end]) |*cell| cell.style.reverse = true;
            }
        }
        try o.patchHover(entry, rows, below, p.visible, next);
        if (pinned_link) {
            try o.showLive();
            try o.out.flush();
        }
        return next != null;
    }

    fn patchHover(o: *Output, entry: *Journal.Entry, rows: usize, below: usize, visible: usize, next: ?LinkRun) !void {
        const old = entry.hover;
        if (!std.meta.eql(old, next)) {
            const bytes = try o.frameBytes();
            for ([_]?LinkRun{ old, next }, 0..) |maybe, i| {
                const run = maybe orelse continue;
                if (i == 0 and next != null and next.?.row == run.row) continue;
                if (run.row >= rows) continue;
                const above = below + rows - run.row;
                if (above <= o.tty.scroll_rows or above > visible) continue;
                const line = tailRows(bytes, rows, rows - run.row);
                o.tty.painted_rows = 0;
                try o.regionOf().patch(o.out, above - o.tty.scroll_rows, line[0..std.mem.findScalar(u8, line, '\n').?]);
            }
            entry.hover = next;
        }
    }

    fn foldRow(c: *const Journal.Change, rows: usize) usize {
        return if (c.fold.open) rows - 1 else c.top + 1 + change.Report.parse(c.text).?.gap();
    }

    /// Writes the card again from its first row that differs, and what
    /// came after it. What no longer fits scrolls up as output does, so
    /// an open card can be read in scrollback from the top.
    fn activateControl(o: *Output, cols: usize, at: usize, visible: usize, selection: ?tui.markdown.panels.Selection) !void {
        const entries = o.tty.journal.entries.items;
        const state, const first = switch (entries[at].item) {
            .activity => |*a| .{ &a.fold, a.top },
            .change => |*c| .{ &c.fold, c.top + 1 + change.Report.parse(c.text).?.gap() },
            .plan_row => |*r| .{ &r.fold, r.top },
            .shell => |*c| .{ &c.fold, c.top },
            // Columns change width with their notes, so all of it redraws.
            .block => |*b| .{ &b.fold, b.top },
            else => unreachable,
        };
        const was = try o.rowsOf(cols, &entries[at]);
        var up = was - first;
        for (entries[at + 1 ..]) |*entry| up += try o.rowsOf(cols, entry);
        if (selection) |next| {
            entries[at].hover = null;
            entries[at].item.block.selection = next;
        } else state.* = .{ .open = !state.open };
        entries[at].rows = null;
        o.tty.presented = null;
        if (o.tty.scroll_rows != 0) {
            // A card that arrived while browsing counts among the held rows.
            if (at + o.tty.deferred_entries >= entries.len)
                o.tty.deferred_rows = o.tty.deferred_rows - was + try o.rowsOf(cols, &entries[at]);
            try o.paintWindow(visible - o.tty.scroll_rows, o.tty.scroll_rows);
            // Folding can leave nothing to scroll, and that ends browsing.
            if (o.tty.scroll_rows == 0) try o.follow();
            return;
        }
        // Its start has scrolled out of reach, so lay the screen out anew.
        if (up > visible) return o.composer.?.resized(o.tty.screen);
        const region = o.regionOf();
        try region.rewind(o.out, up);
        const rows = try o.rowsOf(cols, &entries[at]);
        try o.out.writeAll(tailRows(try o.itemBytes(cols, entries[at].item), rows, rows - first));
        region.advance(rows - first);
        for (entries[at + 1 ..]) |*entry| {
            const count = try o.rowsOf(cols, entry);
            if (count == 0) continue;
            try o.out.writeAll(try o.itemBytes(cols, entry.item));
            region.advance(count);
        }
    }

    fn rowsOf(o: *Output, cols: usize, entry: *Journal.Entry) !usize {
        if (entry.rows) |r| if (r.cols == cols) return r.rows;
        // Walking past a photo must not sample its pixels or copy its upload.
        if (entry.item == .block) {
            const b = entry.item.block;
            if (tui.markdown.pictureRows(b.block, contentCols(cols))) |rows| return b.top + rows;
        }
        try o.drawItem(cols, entry.item);
        entry.hover = null;
        entry.rows = .{ .cols = cols, .rows = o.canvasOf().rows };
        return entry.rows.?.rows;
    }

    /// Newline-terminated rows, valid until the next call or page.
    fn itemBytes(o: *Output, cols: usize, item: Journal.Item) ![]const u8 {
        try o.drawItem(cols, item);
        return o.frameBytes();
    }

    fn frameBytes(o: *Output) ![]const u8 {
        if (o.tty.page == null) o.tty.page = .init(o.allocator);
        const page = &o.tty.page.?;
        page.writer.end = 0;
        try o.canvasOf().write(&page.writer);
        try page.writer.writeByte('\n');
        return page.written();
    }

    /// A header, then removed and added lines with their numbers. Null
    /// stands for the reports past the limit.
    fn drawChange(o: *Output, cols: usize, wanted: ?change.Report, top: usize, fold: Fold, usage: ResponseStats, reads: usize) Writer.Error!void {
        const r = wanted orelse {
            const view = try o.beginFrame(cols, top + 1);
            _ = view.text(@min(4, cols -| 1), top, "… more files, not shown", dim_style) catch return error.WriteFailed;
            return;
        };
        const layout = o.responsiveLayout(cols);
        const x = Gutter.body(cols, r.depth);
        const hidden = r.hidden();
        const show_body = layout.show_diff_body;
        const total_lines = r.count();
        const cap = if (!show_body) 0 else if (fold.open) total_lines else @min(total_lines, layout.max_diff_rows);
        const extra_hidden = if (show_body) total_lines - cap else 0;
        const show_gap_after = extra_hidden > 0 or (hidden > 0 and cap <= r.gap());
        const show_gap_inline = hidden > 0 and r.gap() < cap and extra_hidden == 0;
        const body_rows = if (show_body) cap + @intFromBool(show_gap_inline) + @intFromBool(fold.open or show_gap_after) else 0;
        const view = try o.beginFrame(cols, top + 1 + body_rows);

        // A file row reads like any other tool's: same mark, same columns.
        if (cols > Gutter.step) _ = view.text(Gutter.marker(cols, r.depth), top, "✓", dim_style) catch return error.WriteFailed;
        const verb = switch (r.kind) {
            .read => "Read ",
            .write => "Write ",
            .edit => "Edit ",
        };
        var col = x + (view.text(x, top, verb, tool_style) catch return error.WriteFailed);
        if (layout.verb_pad and cols >= x + verb_cols + 12) col = x + verb_cols;
        var buf: [64]u8 = undefined;
        var removed_buf: [16]u8 = undefined;
        // An edit's line numbers are already beside its lines.
        const where = switch (r.kind) {
            .read => if (reads > 1)
                std.fmt.bufPrint(&buf, " · {d} reads", .{reads}) catch unreachable
            else if (r.end < r.line)
                " (empty)"
            else
                std.fmt.bufPrint(&buf, ":{d}-{d}", .{ r.line, r.end }) catch unreachable,
            .write => std.fmt.bufPrint(&buf, "  {d} line{s}", .{ r.added, if (r.added == 1) "" else "s" }) catch unreachable,
            .edit => if (r.added == 0) " " else std.fmt.bufPrint(&buf, "  +{d}", .{r.added}) catch unreachable,
        };
        const removed = if (r.kind != .edit or r.removed == 0) "" else std.fmt.bufPrint(&removed_buf, " -{d}", .{r.removed}) catch unreachable;
        const counts = tui.textWidth(where) + removed.len;
        const base = std.fs.path.basename(r.path);
        const owner = if (r.depth == 0) "" else if (!layout.tier.isNarrow())
            "  subagent"
        else if (cols >= col + tui.textWidth(base) + counts + "  sub".len + 2)
            "  sub"
        else
            "";
        col += try drawPath(view, col, top, cols -| (col + counts + owner.len), r.path);
        var edge = noteEdge(cols);
        const display = o.tty.stats;
        if (display.enabled and display.headers and usage.shown(display)) {
            var label_buf: [128]u8 = undefined;
            var label = Writer.fixed(&label_buf);
            usage.write(&label, display) catch unreachable;
            const right = cols -| tui.textWidth(label.buffered());
            if (right >= col + owner.len + counts + 2) {
                _ = view.text(right, top, label.buffered(), dim_style) catch return error.WriteFailed;
                edge = @min(edge, right - 2);
            }
        }
        // A read's lines are part of what was read, so they stay with the path.
        if (r.kind == .read) col += view.text(col, top, where, dim_style) catch return error.WriteFailed;
        col += view.text(col, top, owner, dim_style) catch return error.WriteFailed;
        if (r.kind != .read) {
            col = @max(col, edge -| counts);
            col += view.text(col, top, where, if (r.kind == .edit) .{ .fg = .green } else dim_style) catch return error.WriteFailed;
            _ = view.text(col, top, removed, .{ .fg = .red }) catch return error.WriteFailed;
        }
        if (!show_body) return;

        var it = r.iterator();
        var row = top + 1;
        var old = r.line;
        var new = r.line;
        const lang: tui.highlight.Lang = .fromName(base);
        // Each side is its own text, so what one leaves open stays there.
        var old_state: tui.highlight.State = .{};
        var new_state: tui.highlight.State = .{};
        var marks = r.marks;
        var max_num = r.line + hidden;
        {
            var num_it = r.iterator();
            while (num_it.next()) |row_text| {
                if (row_text.len > 0 and row_text[0] == '@')
                    max_num += std.fmt.parseInt(u32, row_text[1..], 10) catch 0
                else
                    max_num += 1;
            }
        }
        const num_w = tui.responsive.pick(usize, cols, .{
            .wide = @max(5, tui.responsive.digitWidth(max_num)),
            .narrow = tui.responsive.digitWidth(max_num),
        });
        const BlockIter = struct {
            first: ?[]const u8,
            it: change.Report.Iterator,
            pub fn next(self: *@This()) ?[]const u8 {
                const line = if (self.first) |f| blk: {
                    self.first = null;
                    break :blk f;
                } else self.it.next() orelse return null;
                if (line.len == 0 or (line[0] != '-' and line[0] != '+')) return null;
                return line;
            }
        };
        var pairs: line_diff.Pairs = .{};
        var in_block = false;
        var minus_idx: usize = 0;
        var plus_idx: usize = 0;
        var index: usize = 0;
        while (it.next()) |text| : ({
            row += 1;
            index += 1;
        }) {
            if (index >= cap) break;
            if (show_gap_inline and index == r.gap()) {
                try drawGap(view, x, row, r.kind, hidden, fold);
                row += 1;
                new += hidden;
                // Whatever the hidden lines opened or closed is unknown.
                new_state = .{};
                in_block = false;
            }
            const sign = text[0];
            if (sign == '@') {
                const skip = std.fmt.parseInt(u32, text[1..], 10) catch 0;
                try drawHunkGap(view, x, row, cols, skip);
                old += skip;
                new += skip;
                old_state = .{};
                new_state = .{};
                in_block = false;
                continue;
            }
            if (sign == ' ') {
                in_block = false;
                const label = formatLineNumber(&buf, new, num_w);
                old += 1;
                new += 1;
                const at = x + (view.text(x, row, label, dim_style) catch return error.WriteFailed);
                _ = view.text(at, row, " ", dim_style) catch return error.WriteFailed;
                const from = at + 2;
                const room = cols -| from;
                old_state = try drawSource(view, from, row, room, text[1..], 0, if (lang == .plain) dim_style else .{}, lang, old_state);
                new_state = old_state;
                continue;
            }
            if (!in_block) {
                pairs = if (r.kind == .edit) .of(BlockIter{ .first = text, .it = it }, cols -| (x + num_w + 3)) else .{};
                minus_idx = 0;
                plus_idx = 0;
                in_block = true;
            }
            const number = if (sign == '-') &old else &new;
            const span = pairs.get(sign, if (sign == '-') minus_idx else plus_idx);
            if (sign == '-') minus_idx += 1 else plus_idx += 1;
            const label = formatLineNumber(&buf, number.*, num_w);
            number.* += 1;
            const style: tui.Style = .{ .fg = if (sign == '-') .red else .green };
            if (x > 0) _ = view.text(x - 1, row, "▎", style) catch return error.WriteFailed;
            const at = x + (view.text(x, row, label, dim_style) catch return error.WriteFailed);
            _ = view.text(at, row, text[0..1], style) catch return error.WriteFailed;
            // The sign says which side a line is on; its code keeps its colours.
            const state = if (sign == '-') &old_state else &new_state;
            const shade = if (sign == '-') theme.diffShade(.removed) else theme.diffShade(.added);
            const from = at + 2 + @intFromBool(span.skip > 0);
            const room = cols -| from;
            if (span.skip > 0) _ = view.text(at + 2, row, "…", dim_style) catch return error.WriteFailed;
            state.* = try drawSource(view, from, row, room, text[1..], span.skip, if (lang == .plain and shade == null) style else .{}, lang, state.*);
            if (sign == '+' and marks.len >= text.len - 1) {
                paintMarks(view, from, row, room, text[1..], marks[0 .. text.len - 1], span.skip);
                marks = marks[text.len - 1 ..];
            }
            if (span.to > span.from) {
                const before = tui.textWidth(text[1..][span.skip..span.from]);
                const width = @min(tui.textWidth(text[1..][span.from..span.to]), room -| before);
                if (theme.wordShade(if (sign == '-') .removed else .added)) |s|
                    view.sub(from + before, row, width, 1).tint(s)
                else
                    view.paint(from + before, row, width, .{ .bold = true });
            }
            // Last, so it only fills in what the syntax left alone.
            if (shade) |s| view.sub(x, row, cols -| x, 1).tint(s);
        }
        if (fold.open or show_gap_after) try drawGap(view, x, row, r.kind, hidden + extra_hidden, fold);
    }

    fn drawHunkGap(view: tui.View, x: usize, row: usize, cols: usize, skip: usize) Writer.Error!void {
        var buf: [64]u8 = undefined;
        const label = std.fmt.bufPrint(&buf, "… {d} line{s}", .{ skip, if (skip == 1) "" else "s" }) catch return;
        const at = @min(x + 6, cols -| 1);
        _ = try clipped(view, at, row, cols -| at, label, dim_style);
    }

    fn drawGap(view: tui.View, x: usize, row: usize, kind: change.Kind, hidden: usize, fold: Fold) Writer.Error!void {
        var buf: [96]u8 = undefined;
        const more = if (fold.open) "▴ show less" else std.fmt.bufPrint(&buf, "{s} {d} more {s}line{s}{s}", .{
            if (fold.hover) "▾" else "…",
            hidden,
            if (kind == .write) "" else "changed ",
            if (hidden == 1) "" else "s",
            if (fold.hover) " · click to expand" else "",
        }) catch unreachable;
        const style: tui.Style = if (fold.hover) .{ .fg = .cyan, .underline = true } else dim_style;
        _ = view.text(@min(x + 6, view.cols -| 1), row, more, style) catch return error.WriteFailed;
    }

    /// The file name stands out from its directory, and leading
    /// directories go first when the row is too narrow.
    fn drawPath(view: tui.View, x: usize, y: usize, room: usize, path: []const u8) Writer.Error!usize {
        const name = if (std.mem.findScalarLast(u8, path, '/')) |i| i + 1 else 0;
        const name_style: tui.Style = .{ .fg = tui.colors.path };
        var from: usize = 0;
        while (from < name and tui.textWidth(path[from..]) + @as(usize, if (from > 0) 2 else 0) > room)
            from = 1 + (std.mem.findScalarPos(u8, path, from, '/') orelse unreachable);
        var used: usize = 0;
        if (from > 0 and tui.textWidth(path[from..]) + 2 <= room)
            used += view.text(x, y, "…/", dim_style) catch return error.WriteFailed;
        used += view.text(x + used, y, path[from..name], dim_style) catch return error.WriteFailed;
        return used + try clipped(view, x + used, y, room - used, path[name..], name_style);
    }

    /// One row of source with its syntax coloured. Returns what the line
    /// leaves open, even when the row was too narrow to show all of it.
    /// `skip` bytes stay off the left, but still count towards the syntax.
    fn drawSource(view: tui.View, x: usize, y: usize, room: usize, text: []const u8, skip: usize, style: tui.Style, lang: tui.highlight.Lang, state: tui.highlight.State) Writer.Error!tui.highlight.State {
        const used = try clipped(view, x, y, room, text[skip..], style);
        const shown = if (tui.textWidth(text[skip..]) > room) used -| 1 else used;
        var tokens: tui.highlight.Tokens = .{ .text = text, .lang = lang, .state = state };
        var col: usize = 0;
        var end: usize = 0;
        while (tokens.next()) |token| {
            const start = @max(end, skip);
            end += token.text.len;
            if (end <= skip) continue;
            const width = tui.textWidth(text[start..end]);
            if (col < shown and !std.meta.eql(token.style, tui.Style{}))
                view.paint(x + col, y, @min(width, shown - col), token.style);
            col += width;
        }
        return tokens.state;
    }

    /// A server's colours over the highlighter's, which stay wherever the
    /// server had nothing to say.
    fn paintMarks(view: tui.View, x: usize, y: usize, room: usize, text: []const u8, marks: []const u8, skip: usize) void {
        const shown = if (tui.textWidth(text[skip..]) > room) room -| 1 else room;
        var from: usize = skip;
        var col: usize = 0;
        while (from < text.len and col < shown) {
            var end = from + 1;
            while (end < text.len and marks[end] == marks[from]) end += 1;
            const width = tui.textWidth(text[from..end]);
            view.paint(x + col, y, @min(width, shown - col), lsp.styleOf(marks[from]));
            col += width;
            from = end;
        }
    }

    /// One row of source as written, indentation included.
    fn clipped(view: tui.View, x: usize, y: usize, room: usize, text: []const u8, style: tui.Style) Writer.Error!usize {
        if (room == 0) return 0;
        if (tui.textWidth(text) <= room) return view.text(x, y, text, style) catch return error.WriteFailed;
        const used = view.sub(x, y, room - 1, 1).text(0, 0, text, style) catch return error.WriteFailed;
        return used + (view.text(x + used, y, "…", dim_style) catch return error.WriteFailed);
    }

    fn findScore(line: []const u8) ?f64 {
        if (!std.mem.startsWith(u8, line, "  ")) return null;
        const end = std.mem.findScalarPos(u8, line, 2, ' ') orelse return null;
        if (end != 6 and end != 7) return null;
        const value = std.fmt.parseFloat(f64, line[2..end]) catch return null;
        return if (value >= 0 and value <= 1) value else null;
    }

    // Average percentile for ties. Interpolate within each quartile so
    // neighboring ranks shade smoothly from coral through gold to green.
    fn findTint(scores: []const f64, score: f64) tui.Color {
        if (scores.len < 2) return .cyan;
        var rank: usize = 0;
        for (scores) |s| {
            if (s < score) rank += 2 else if (s == score) rank += 1;
        }
        const stops = theme.scoreStops();
        const scale = scores.len - 1;
        const pos = (rank -| 1) * 2;
        const index: usize = @min(pos / scale, stops.len - 2);
        const mix = @min(pos - index * scale, scale);
        var rgb: [3]u8 = undefined;
        for (&rgb, stops[index], stops[index + 1]) |*channel, a, b|
            channel.* = @intCast((a * (scale - mix) + b * mix) / scale);
        return .{ .rgb = rgb };
    }

    // Stretch just this displayed query across the track. Leave one
    // colored cell for the weakest hit, even in a tightly packed group.
    fn findFill(scores: []const f64, score: f64, width: usize) usize {
        var low = score;
        var high = score;
        for (scores) |s| {
            low = @min(low, s);
            high = @max(high, s);
        }
        if (high == low) return width;
        const fraction = (score - low) / (high - low);
        return 1 + @as(usize, @intFromFloat(@round(fraction * @as(f64, @floatFromInt(width - 1)))));
    }

    // Keep meters in the transcript, not in the tool response or trace.
    fn findDetails(o: *Output, cols: usize, output: []const u8) Writer.Error!void {
        const track = "───────";
        var lines = std.mem.splitScalar(u8, output, '\n');
        var scores: [20]f64 = undefined; // m.find caps each query at 20 hits.
        var n: usize = 0;
        var first = true;
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "Find \"")) {
                var ahead = lines;
                n = 0;
                while (n < scores.len) : (n += 1)
                    scores[n] = findScore(ahead.next() orelse break) orelse break;
                if (first) {
                    first = false;
                    continue; // The activity already names the first query.
                }
            }
            if (std.mem.startsWith(u8, line, "[quant: ")) break;
            var row: [5]tui.Span = undefined;
            row[0] = .{ .text = "      " };
            var count: usize = 2;
            if (std.mem.startsWith(u8, line, "Find \"") or std.mem.startsWith(u8, line, "  [no hits]") or std.mem.startsWith(u8, line, "[")) {
                row[1] = .{ .text = line, .style = dim_style };
            } else {
                const score = findScore(line) orelse continue;
                const end = std.mem.findScalarPos(u8, line, 2, ' ').?;
                const tint = findTint(scores[0..n], score);
                const filled = findFill(scores[0..n], score, track.len / "─".len);
                const cut = filled * "─".len;
                row[1] = .{ .text = track[0..cut], .style = .{ .fg = tint, .bold = true } };
                row[2] = .{ .text = track[cut..], .style = dim_style };
                row[3] = .{ .text = line[1..end], .style = .{ .fg = tint } };
                row[4] = .{ .text = line[end..] };
                count = 5;
            }
            const item: Journal.Item = .{ .spans = .{ .spans = row[0..count], .wrap = .words } };
            try o.record(item);
            try o.drawItem(cols, item);
            try o.commitFrame();
        }
    }

    fn toolEnd(o: *Output, id: []const u8, name: []const u8, ok: bool, output: []const u8, shell: ?[]const u8) Writer.Error!void {
        // Direct file tools draw their own Read/Edit/Write row as a change
        // report, so a second generic tool row would only repeat it.
        const own_row = ok and o.tty.changes > 0 and isDirectFileTool(name);
        o.tty.changes = 0;
        o.tty.browsing.stop();
        try o.flushPending();
        o.endTextBlock();
        o.armActivityBlank();
        const trimmed = std.mem.trim(u8, output, " \t\r\n");
        const interrupted = !ok and (std.mem.endsWith(u8, trimmed, "[interrupted by the user]") or
            std.mem.endsWith(u8, trimmed, "[interrupted by the user before it ran]"));
        var at: ?usize = null;
        var preview_at: ?usize = null;
        for (o.tty.activities.items[0..o.tty.active], 0..) |*entry, i| {
            if (entry.kind != .tool) continue;
            if (id.len > 0 and std.mem.eql(u8, entry.id.items, id)) {
                at = i;
                preview_at = null;
                break;
            }
            if (entry.preview == null) at = i else if (preview_at == null) preview_at = i;
        }
        at = at orelse preview_at;
        // The script owns the child rows under it. A timeout or signal
        // can kill the group before it can send its final reports.
        if (at) |i| while (i + 1 < o.tty.active and o.tty.activities.items[i + 1].kind == .agent) {
            _ = o.takeActivity(i + 1);
        };
        // The interrupted notice follows immediately and says it better,
        // including for calls that never ran and so never started a row.
        if (interrupted) {
            if (at) |i| _ = o.takeActivity(i);
            return o.renderActivities();
        }
        const entry = if (at) |i| o.takeActivity(i) else spare: {
            if (o.tty.active == o.tty.activities.items.len) o.tty.activities.append(o.allocator, .{}) catch return error.WriteFailed;
            const slot = &o.tty.activities.items[o.tty.active];
            try o.fillActivity(slot, .tool, 0, id, if (name.len == 0) "tool" else name, "");
            break :spare slot;
        };
        const cols = o.transcriptCols();
        if (at != null and o.tty.started != null) {
            const ms = o.tty.now - entry.started;
            if (ms >= std.time.ms_per_s) entry.took = @intCast(ms);
        }
        o.finishInspect(entry, ok, trimmed);
        // With a classifier, a shell call reads as its class, the label and
        // one outcome line; the output it printed stays in the fold. Without
        // one there is no label, so the row keeps what ran and what came back.
        const classified = if (o.classifier) |c| c.active() else false;
        if (own_row) {} else if (ok and shell != null and !classified) try o.commitShell(cols, entry, shell.?, output) else try o.commitActivity(cols, entry, ok, "");
        if (!ok) try o.failureTail(cols, entry.depth, trimmed);
        if (ok and std.mem.startsWith(u8, entry.detail.items, "Find \"") and
            std.mem.startsWith(u8, trimmed, "Find \"") and std.mem.find(u8, trimmed, "\n[quant: ") != null)
            try o.findDetails(cols, trimmed);
        o.tty.last = .activity;
        try o.renderActivities();
    }

    fn agentEnd(o: *Output, id: []const u8, depth: u8, ok: bool, elapsed_ms: u64, label: []const u8) Writer.Error!void {
        try o.flushPending();
        o.endTextBlock();
        o.armActivityBlank();
        var at: ?usize = null;
        for (o.tty.activities.items[0..o.tty.active], 0..) |*entry, i| {
            if (entry.kind != .agent) continue;
            if (id.len > 0) {
                if (!std.mem.eql(u8, entry.id.items, id)) continue;
                at = i;
                break;
            }
            if (entry.depth == depth and std.mem.eql(u8, entry.detail.items, label)) {
                at = i;
                break;
            }
            if (entry.depth == depth) at = i;
        }
        const entry = if (at) |i| o.takeActivity(i) else spare: {
            if (o.tty.active == o.tty.activities.items.len) o.tty.activities.append(o.allocator, .{}) catch return error.WriteFailed;
            const slot = &o.tty.activities.items[o.tty.active];
            try o.fillActivity(slot, .agent, depth, "", "subagent", label);
            break :spare slot;
        };
        var buf: [32]u8 = undefined;
        var suffix = Writer.fixed(&buf);
        suffix.writeAll(" · ") catch unreachable;
        duration(&suffix, elapsed_ms) catch unreachable;
        try o.commitActivity(o.transcriptCols(), entry, ok, suffix.buffered());
        o.tty.last = .activity;
        try o.renderActivities();
    }

    /// The end of a failure, where the diagnostic and exit status live.
    /// Successful output belongs to the model; this stays because the
    /// user may need to act on it even when the model recovers. Lines
    /// wrap rather than clip, since a narrow terminal is exactly where
    /// the diagnostic matters, but each caps at three rows so one huge
    /// line can't flood the transcript.
    fn failureTail(o: *Output, cols: usize, depth: u8, trimmed: []const u8) Writer.Error!void {
        if (!try o.drawFailure(cols, depth, trimmed)) return;
        // One line past the three shown keeps the elision mark.
        var start = trimmed.len;
        var seen: usize = 0;
        while (seen < 4 and start > 0) {
            const at = std.mem.findScalarLast(u8, trimmed[0..start], '\n');
            const line = trimmed[if (at) |a| a + 1 else 0..start];
            seen += @intFromBool(std.mem.trim(u8, line, " \t\r").len > 0);
            start = at orelse 0;
        }
        try o.record(.{ .failure = .{ .depth = depth, .text = trimmed[start..] } });
        try o.commitFrame();
    }

    /// False when there is nothing to show.
    fn drawFailure(o: *Output, cols: usize, depth: u8, trimmed: []const u8) Writer.Error!bool {
        var count: usize = 0;
        var tail: [3][]const u8 = undefined;
        var lines = std.mem.splitScalar(u8, trimmed, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            if (count >= tail.len) {
                for (1..tail.len) |i| tail[i - 1] = tail[i];
                tail[tail.len - 1] = line;
            } else tail[count] = line;
            count += 1;
        }
        if (count == 0) return false;
        const shown = tail[0..@min(count, tail.len)];
        const rail = Gutter.body(cols, depth);
        const x = @min(rail + 2, cols -| 1);
        // The ellipsis that says earlier lines went away rides in the
        // first line's spans, so its continuation hangs under the text.
        var rows: [3]usize = undefined;
        var full: [3]usize = undefined;
        var total: usize = 0;
        for (shown, 0..) |line, i| {
            const spans = failureSpans(line, i == 0 and count > shown.len);
            full[i] = tui.measureSpans(cols - x, spans.slice(), spans.options());
            rows[i] = @min(full[i], 3);
            total += rows[i];
        }
        if (total == 0) return false;
        const view = try o.beginFrame(cols, total);
        var row: usize = 0;
        for (shown, 0..) |line, i| {
            const spans = failureSpans(line, i == 0 and count > shown.len);
            for (0..rows[i]) |r| {
                if (rail < cols) _ = view.text(rail, row + r, "┃", failed_style) catch return error.WriteFailed;
            }
            _ = tui.drawSpans(view.sub(x, row, cols - x, rows[i]), spans.slice(), spans.options()) catch return error.WriteFailed;
            if (full[i] > rows[i]) _ = view.text(cols - 1, row + rows[i] - 1, "…", dim_style) catch return error.WriteFailed;
            row += rows[i];
        }
        return true;
    }

    /// Notices and errors wrap at the measure like prose, gutter-aligned
    /// under their marker, without Markdown: a provider's message is
    /// data, and its underscores aren't emphasis. A clipped message takes
    /// one row a line instead; the journal keeps the whole line, so a
    /// resize clips it at the width the terminal has then.
    fn message(o: *Output, text: []const u8, icon: Icon, class: Class, clip: bool) Writer.Error!void {
        try o.flushPending();
        o.endTextBlock();
        o.tty.phase = null;
        // The message supplies its own blank, so one owed to an
        // interrupted tool doesn't stack a second underneath it.
        o.tty.activity_blank = false;
        const cols = o.transcriptCols();
        var first = true;
        var blank = false;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) {
                blank = !first;
                continue;
            }
            if (tui.measureSpans(contentCols(cols), &.{.{ .text = line }}, .{}) == 0) continue;
            const top: usize = @intFromBool(if (first) o.tty.last != .none else blank);
            const shown: ?Icon = if (first) icon else null;
            try o.record(.{ .message = .{ .text = line, .icon = shown, .top = top, .class = class, .clip = clip } });
            try o.drawMessage(cols, line, shown, top, class, clip);
            try o.commitFrame();
            first = false;
            blank = false;
        }
        if (first) return;
        o.tty.last = .activity;
        try o.renderActivities();
    }

    fn drawMessage(o: *Output, cols: usize, raw_line: []const u8, icon: ?Icon, top: usize, class: Class, clip: bool) Writer.Error!void {
        var mail_buf: [512]u8 = undefined;
        const is_mail = if (icon) |i| std.mem.eql(u8, i.glyph, "📬") else false;
        const line = if (is_mail) formatMailRow(&mail_buf, raw_line, tui.responsive.Layout.of(cols).mail_sender_max) else raw_line;
        // Most markers are one glyph in the gutter, but an icon like
        // `📬` is wider, and the text starts after whatever the
        // marker actually took rather than under it.
        const marker = if (cols > 2) if (icon) |i| tui.textWidth(i.glyph) else 0 else 0;
        const left = if (class == .user) 0 else Gutter.marker(cols, 0);
        const x = @min(left + @max(Gutter.step, marker + 1), cols -| 1);
        const width = cols - x;
        const rows = if (clip) 1 else @max(1, tui.measureSpans(width, &.{.{ .text = line }}, .{}));
        const view = try o.beginFrame(cols, top + rows);
        if (icon) |i| if (cols > 2) {
            _ = view.text(left, top, i.glyph, i.style) catch return error.WriteFailed;
        };
        const at = view.sub(x, top, width, rows);
        if (clip) {
            _ = tui.drawPreview(at, line, .{}) catch return error.WriteFailed;
        } else if (class == .user) {
            var spans: std.ArrayList(tui.Span) = .empty;
            defer spans.deinit(o.allocator);
            var tokens: tui.highlight.Tokens = .{ .text = line, .lang = .prose };
            // One quiet colour throughout, file names aside, so who is
            // talking shows at a glance and no word is singled out.
            while (tokens.next()) |token| spans.append(o.allocator, .{
                .text = token.text,
                .style = if (token.style.fg == .default and !token.style.dim) tui.highlight.prompt_style else token.style,
            }) catch return error.WriteFailed;
            _ = tui.drawSpans(at, spans.items, .{}) catch return error.WriteFailed;
        } else _ = tui.drawText(at, line, .{}) catch return error.WriteFailed;
        // The rail continues down wrapped rows and the blank between
        // two paragraphs, so the prompt reads as one block.
        if (class == .user and cols > 2 and x > 0) {
            const from = if (icon == null) 0 else top;
            try o.drawRail(view, from, top + rows - from);
        }
    }

    /// A plan has a shape a notice doesn't: the goal leads, each step's
    /// title can unfold its quieter detail, and wrapped lines stay clear
    /// of the numbers and labels. Headless output keeps `plan_mod.render`.
    fn showPlan(o: *Output, plan: *const plan_mod.Plan, revision: usize) Writer.Error!void {
        try o.flushPending();
        o.endTextBlock();
        o.tty.phase = null;
        o.tty.activity_blank = false;
        const bold: tui.Style = .{ .bold = true };
        const violet: tui.Style = .{ .fg = tui.colors.accent, .bold = true };
        const heading = if (revision > 1) "Revised plan" else "Plan";
        var steps: [32]u8 = undefined;
        try o.planRow(.{
            .node = violet,
            .rail = .start,
            .marker = heading,
            .marker_style = violet,
            .text = std.fmt.bufPrint(&steps, "· {d} steps", .{plan.count}) catch unreachable,
            .style = dim_style,
            .indent = heading.len + 1,
            .top = @intFromBool(o.tty.last != .none),
        });
        try o.planRow(.{ .rail = .middle, .text = plan.goal, .style = bold });
        try o.planRow(.{ .rail = .middle, .text = plan.approach, .style = dim_style });
        for (plan.items(), 1..) |step, n| {
            var number: [20]u8 = undefined;
            var label_buf: [64]u8 = undefined;
            const label = plan_mod.waitsLabel(&label_buf, step.after, n - 1);
            const title = if (label) |l|
                std.fmt.allocPrint(o.allocator, "{s} · {s}", .{ step.title, if (step.after == 0) "any time" else l }) catch return error.WriteFailed
            else
                step.title;
            defer if (label != null) o.allocator.free(title);
            try o.planRow(.{
                .node = .{ .fg = .cyan },
                .rail = .middle,
                .marker = std.fmt.bufPrint(&number, "{d}.", .{n}) catch unreachable,
                .marker_style = bold,
                .text = title,
                .style = bold,
                .indent = if (plan.count >= 10) 4 else 3,
                .top = @intFromBool(n == 1),
                .detail = step.detail,
            });
        }
        const risky = plan.risks.len > 0;
        const green: tui.Style = .{ .fg = .green };
        const yellow: tui.Style = .{ .fg = .yellow };
        try o.planRow(.{ .node = green, .rail = if (risky) .middle else .end, .marker = "Verify", .marker_style = green, .text = plan.verify, .indent = 8, .top = 1 });
        if (risky)
            try o.planRow(.{ .node = yellow, .rail = .end, .marker = "Risks", .marker_style = yellow, .text = plan.risks, .indent = 8 });
        // No closing rule, so the work that follows starts after a blank.
        o.tty.activity_blank = true;
        o.tty.last = .activity;
        try o.renderActivities();
    }

    fn planRow(o: *Output, row: PlanRow) Writer.Error!void {
        try o.record(.{ .plan_row = row });
        try o.drawPlanRow(o.transcriptCols(), row);
        try o.commitFrame();
    }

    fn drawPlanRow(o: *Output, cols: usize, row: PlanRow) Writer.Error!void {
        const gutter = Gutter.marker(cols, 0);
        const body = Gutter.body(cols, 0);
        // Too narrow for a column beside the marker: the marker takes a
        // row of its own and the text gets the whole width under it.
        const narrow = row.indent > 0 and cols < body + row.indent + 12;
        const x = if (narrow) body else body + row.indent;
        const stacked = @intFromBool(narrow and row.marker.len > 0);
        const fold_style: tui.Style = if (row.fold.hover) .{ .fg = .cyan, .bold = true } else dim_style;
        const text = [_]tui.Span{
            .{ .text = row.text, .style = row.style },
            .{ .text = if (row.detail.len == 0) "" else if (row.fold.open) " ▾" else " ▸", .style = fold_style },
        };
        const rows = @max(1, tui.measureSpans(cols - x, &text, .{}));
        const detail_rows = if (row.fold.open) tui.measureSpans(cols - x, &.{.{ .text = row.detail }}, .{}) else 0;
        const end = row.top + stacked + rows + detail_rows;
        const view = try o.beginFrame(cols, end);
        // The rail carries through gaps, wrapped text and open details.
        if (cols > 2) for (0..end) |y| {
            const node = if (y == row.top) row.node else null;
            const railed = if (y <= row.top) row.rail == .middle or row.rail == .end else row.rail == .start or row.rail == .middle;
            if (node) |style| {
                _ = view.text(gutter, y, "●", style) catch return error.WriteFailed;
            } else if (railed) _ = view.text(gutter, y, "│", dim_style) catch return error.WriteFailed;
        };
        if (row.marker.len > 0) _ = view.text(body, row.top, row.marker, row.marker_style) catch return error.WriteFailed;
        _ = tui.drawSpans(view.sub(x, row.top + stacked, cols - x, rows), &text, .{}) catch return error.WriteFailed;
        if (detail_rows > 0)
            _ = tui.drawText(view.sub(x, row.top + stacked + rows, cols - x, detail_rows), row.detail, .{ .style = dim_style }) catch return error.WriteFailed;
    }

    // -- Resize ---------------------------------------------------------
    // Committed rows are hard-wrapped, so the terminal can't reflow them
    // well. What they were drawn from is kept and drawn again instead.

    /// The pictures a prompt pasted, under it and smaller than a
    /// reply's: enough to know what you sent, without the screenshot
    /// taking the screen the answer is about to need.
    fn showPasted(o: *Output, text: []const u8) Writer.Error!void {
        const store = o.pictures orelse return;
        const dir = o.images_dir orelse return;
        var markers: image_files.Markers = .{ .text = text };
        var shown = false;
        while (markers.next()) |name| {
            const path = std.fs.path.join(o.allocator, &.{ dir, name }) catch return error.WriteFailed;
            defer o.allocator.free(path);
            const loaded = (store.file(path) catch return error.WriteFailed) orelse continue;
            const shown_picture = switch (loaded) {
                .picture => |p| p,
                // A paste is never SVG, and the file it named has
                // changed under us if this somehow is.
                .svg => |source| {
                    store.gpa.free(source);
                    continue;
                },
            };
            const cols = o.transcriptCols();
            const block: tui.markdown.Block = .{
                .x = 0,
                .rows = shown_picture.fit(contentCols(cols), 14).rows,
                .picture = shown_picture,
                .max_rows = 14,
            };
            try o.record(.{ .block = .{ .block = block, .source = "", .top = 0, .gutter = false } });
            _ = try o.drawBlockAt(cols, block, 0, false);
            try o.commitFrame();
            shown = true;
        }
        // Committing dropped the live rows; running work still has some.
        if (shown and o.tty.active > 0) try o.renderActivities();
    }

    pub fn transcript(o: *Output) tui.Transcript {
        const hooks = struct {
            fn of(ctx: *anyopaque) *Output {
                return @ptrCast(@alignCast(ctx));
            }
            fn compose(ctx: *anyopaque, screen: tui.Size) anyerror!tui.Transcript.Page {
                return of(ctx).composePage(screen);
            }
            fn prompt(ctx: *anyopaque, text: []const u8) anyerror!void {
                const out = of(ctx);
                const shown = try tui.withImageIcons(out.allocator, text);
                defer out.allocator.free(shown);
                try out.record(.{ .prompt = shown });
                // The editor has just put the prompt in scrollback and
                // reset its region, so the pictures it carried can
                // commit underneath it the way any other rows do.
                out.tty.screen = out.tty.screen_override orelse tui.size();
                try out.showPasted(text);
                try out.out.flush();
            }
            fn blank(ctx: *anyopaque) anyerror!void {
                try of(ctx).record(.blank);
            }
            fn pointer(ctx: *anyopaque, screen: tui.Size, p: tui.Transcript.Pointer) anyerror!void {
                return of(ctx).pointer(screen, p);
            }
            fn scroll(ctx: *anyopaque, screen: tui.Size, visible: usize, direction: tui.Transcript.Scroll) anyerror!void {
                return of(ctx).scroll(screen, visible, direction);
            }
            fn snapshot(ctx: *anyopaque, screen: tui.Size, visible: usize, wheel: ?tui.Transcript.Scroll, start: ?usize) anyerror!tui.Transcript.Snapshot {
                const out = of(ctx);
                out.tty.screen = screen;
                // Commits held during the drag move the tail, not the anchor.
                const held = out.tty.deferred_rows;
                const initial = start orelse (out.tty.scroll_rows -| held);
                if (wheel) |direction| {
                    const target = switch (direction) {
                        .up => |steps| out.tty.scroll_rows + 3 * steps,
                        .down => |steps| @max(held, out.tty.scroll_rows -| 3 * steps),
                        .live => unreachable,
                    };
                    try out.paintWindow(visible, target);
                    out.composer.?.browsing = out.tty.scroll_rows > held;
                }
                const offset = out.tty.scroll_rows;
                defer out.tty.scroll_rows = offset;
                const current = offset -| held;
                const bottom = @min(initial, current);
                const budget = visible + (@max(initial, current) - bottom);
                return .{ .page = try out.windowPage(budget, bottom + held, .snapshot), .start = initial, .current = current };
            }
            fn forget(ctx: *anyopaque) void {
                const out = of(ctx);
                out.resetWindow();
                out.forgetUploads();
                out.tty.journal.clear(out.allocator);
                out.tty.hovered_inspect = null;
                out.tty.hovered_model = false;
                out.pin.setup_pending = out.pin.setups.items.len > 0;
            }
        };
        return .{ .ctx = o, .compose = hooks.compose, .prompt = hooks.prompt, .blank = hooks.blank, .forget = hooks.forget, .pointer = hooks.pointer, .scroll = hooks.scroll, .snapshot = hooks.snapshot };
    }

    pub fn recordSpans(o: *Output, spans: []const tui.Span, wrap: tui.Wrap) Writer.Error!void {
        try o.record(.{ .spans = .{ .spans = spans, .wrap = wrap } });
    }

    /// Marks a fresh session. Only Christmas mode draws anything: its
    /// welcome waits in the editor's live region until work starts, and
    /// the journal then keeps a one-line greeting, so a resize or a theme
    /// preview draws it again.
    pub fn banner(o: *Output) Writer.Error!void {
        if (o.mode != .tty) return;
        o.tty.splash_live = true;
    }

    pub fn splash(o: *Output) tui.Splash {
        const hooks = struct {
            fn of(ctx: *anyopaque) *Output {
                return @ptrCast(@alignCast(ctx));
            }
            fn active(ctx: *anyopaque) bool {
                const out = of(ctx);
                return out.tty.splash_live and out.snowing();
            }
            fn rows(_: *anyopaque, _: usize) usize {
                return banner_art.rows;
            }
            fn draw(_: *anyopaque, view: tui.View, _: i64) anyerror!void {
                try banner_art.welcome(view);
            }
            fn commit(ctx: *anyopaque) anyerror!void {
                try of(ctx).commitSplash();
            }
        };
        // The banner is still, so it asks for no wakeups.
        return .{ .ctx = o, .active = hooks.active, .rows = hooks.rows, .draw = hooks.draw, .commit = hooks.commit, .interval_ms = 0 };
    }

    /// Settle the live banner into scrollback. The caller flushes, once it
    /// has drawn what goes under it.
    pub fn commitSplash(o: *Output) Writer.Error!void {
        if (!o.tty.splash_live) return;
        o.tty.splash_live = false;
        if (!o.snowing()) return;
        o.tty.screen = o.tty.screen_override orelse if (o.composer) |ed|
            ed.syncedScreen() catch return error.WriteFailed
        else
            tui.size();
        try o.record(.banner);
        try o.drawBanner(o.transcriptCols());
        try o.commitFrame();
    }

    fn snowing(o: *const Output) bool {
        return if (o.composer) |ed| ed.snow != null else false;
    }

    fn drawBanner(o: *Output, cols: usize) Writer.Error!void {
        const view = try o.beginFrame(cols, banner_art.rows);
        banner_art.drawChristmas(view) catch return error.WriteFailed;
    }

    fn record(o: *Output, item: Journal.Item) Writer.Error!void {
        if (o.composer == null) return;
        o.tty.journal.append(o.allocator, item) catch return error.WriteFailed;
    }

    /// Pixels to count on the terminal keeping. Kitty and Ghostty both
    /// allow 320 MB a screen and drop the oldest images past it, so this
    /// stays short of that, leaving room for the pin and the logos.
    const resident_bytes = 256 * 1000 * 1000;

    /// The frame's uploads are on their way to the terminal, which keeps
    /// them until a clear or until newer ones crowd them out. Sending
    /// megabytes again for each picture scrolled past is what made
    /// scrolling through screenshots crawl.
    fn landed(o: *Output) Writer.Error!void {
        const list = &o.tty.resident;
        for (o.canvasOf().uploads.items) |p| {
            if (p.resident) continue;
            list.append(o.allocator, p) catch return error.WriteFailed;
            p.resident = true;
        }
        var total: usize = 0;
        var keep = list.items.len;
        while (keep > 0) : (keep -= 1) {
            total += list.items[keep - 1].raster.rgba.len;
            if (total > resident_bytes) break;
        }
        if (keep == 0) return;
        for (list.items[0..keep]) |p| p.resident = false;
        list.replaceRangeAssumeCapacity(0, keep, &.{});
        // Logos aren't counted, and may be older than what just went.
        if (o.icons) |icons| for (icons.known.items) |icon| {
            icon.resident = false;
        };
    }

    /// A clear may have deleted every image on the screen.
    pub fn forgetUploads(o: *Output) void {
        for (o.tty.resident.items) |p| p.resident = false;
        o.tty.resident.clearRetainingCapacity();
        if (o.icons) |icons| for (icons.known.items) |icon| {
            icon.resident = false;
        };
    }

    fn resetWindow(o: *Output) void {
        for (o.tty.journal.entries.items) |*entry| entry.dropPicture(o.allocator);
        o.tty.scroll_rows = 0;
        o.tty.painted_rows = 0;
        o.tty.deferred_entries = 0;
        o.tty.deferred_rows = 0;
        if (o.composer) |ed| {
            ed.browsing = false;
            ed.transcript_pending = false;
        }
    }

    fn follow(o: *Output) Writer.Error!void {
        const region = o.regionOf();
        const items = o.tty.journal.entries.items;
        const count = @min(items.len, o.tty.deferred_entries);
        // Restore the old tail before appending the held entries, so the
        // terminal gets each row in scrollback once, even after wheel-down.
        if (region.anchor) |a| {
            if (o.tty.scroll_rows != o.tty.deferred_rows)
                try o.paintWindow(a.screen - a.span, o.tty.deferred_rows);
            // Too few rows are left to show the old tail alone, so adding
            // the held ones would repeat them. Lay the screen out anew.
            if (o.tty.scroll_rows != o.tty.deferred_rows) {
                o.resetWindow();
                return o.composer.?.resized(o.tty.screen) catch error.WriteFailed;
            }
        }
        o.resetWindow();
        if (count == 0) return;
        try region.erase(o.out);
        o.tty.presented = null;
        for (items[items.len - count ..]) |entry| {
            try o.drawItem(o.transcriptCols(), entry.item);
            try o.canvasOf().write(o.out);
            try o.landed();
            try o.out.writeByte('\n');
            region.advance(o.canvasOf().rows);
        }
    }

    fn scroll(o: *Output, screen: tui.Size, visible: usize, direction: tui.Transcript.Scroll) Writer.Error!void {
        const old = o.tty.scroll_rows;
        const target = switch (direction) {
            .up => |steps| old + 3 * steps,
            .down => |steps| old -| 3 * steps,
            .live => 0,
        };
        if (old == target and o.tty.deferred_entries == 0) return;
        o.tty.screen = screen;
        if (target == 0) return o.follow();
        if (visible == 0) return;
        try o.paintWindow(visible, target);
        o.composer.?.browsing = o.tty.scroll_rows != 0;
    }

    // Replace only permanent rows. Never feed a newline at the bottom of
    // the terminal: that would shift the live region into scrollback.
    // Rows still on screen are shifted by the terminal, inside margins
    // that stop above the live region. Inserting and deleting lines never
    // touches scrollback, unlike scrolling the same margins would.
    fn paintWindow(o: *Output, visible: usize, target: usize) Writer.Error!void {
        if (visible == 0) return;
        // Held commits move this along with the tail, so it always says
        // where the rows on screen are.
        const from = o.tty.scroll_rows;
        const page = try o.windowPage(visible, target, .scroll);
        const to = o.tty.scroll_rows;
        const setups = if (page.rows > 0) o.tty.page_setups.items else "";
        try o.out.writeAll(setups);
        try o.out.writeAll("\x1b[H");

        const known = o.tty.painted_rows == visible;
        const shift = if (to > from) to - from else from - to;
        const shifted = known and shift > 0 and shift < visible;
        if (shifted) try o.out.print("\x1b[1;{d}r\x1b[{d}{c}\x1b[r", .{ visible, shift, @as(u8, if (to > from) 'L' else 'M') });

        if (o.tty.painted == null) o.tty.painted = .init(o.allocator);
        if (o.tty.painting == null) o.tty.painting = .init(o.allocator);
        const next = &o.tty.painting.?;
        next.writer.end = 0;
        var before = std.mem.splitScalar(u8, o.tty.painted.?.written(), '\n');
        if (shifted and to < from) for (0..shift) |_| {
            _ = before.next();
        };
        var lines = std.mem.splitScalar(u8, page.bytes[setups.len..], '\n');
        for (0..visible) |row| {
            const line = if (row >= visible - page.rows) lines.next() orelse "" else "";
            if (row > 0) try next.writer.writeByte('\n');
            try next.writer.writeAll(line);
            const old: ?[]const u8 = if (!known)
                null
            else if (shifted and to > from and row < shift)
                "" // just inserted
            else
                before.next() orelse ""; // or just deleted into
            if (old) |bytes| if (std.mem.eql(u8, bytes, line)) continue;
            try o.out.print("\x1b[{d};1H\x1b[K{s}", .{ row + 1, line });
        }
        std.mem.swap(Writer.Allocating, &o.tty.painted.?, next);
        o.tty.painted_rows = visible;

        const cursor = o.regionOf().cursor;
        try o.out.print("\x1b[{d};1H", .{visible + 1});
        if (cursor.row > 0) try o.out.print("\x1b[{d}B", .{cursor.row});
        if (cursor.col > 0) try o.out.print("\x1b[{d}C", .{cursor.col});
        try o.out.flush();
    }

    /// The newest rows that fit above the composer and whatever is live.
    fn composePage(o: *Output, screen: tui.Size) Writer.Error!tui.Transcript.Page {
        o.resetWindow();
        o.forgetUploads();
        o.tty.screen = screen;
        o.pin.setup_pending = o.pin.setups.items.len > 0;
        const cols = o.transcriptCols();
        var reserve = o.composer.?.reservedRows();
        if (o.tty.started != null) {
            reserve += o.tty.live_rows + 1;
            if (o.tty.todo.visible and o.tty.todo.count > 0)
                reserve += if (o.responsiveLayout(cols).expand_tasks) o.tty.todo.count + 2 else 2;
        }
        if (!o.composer.?.modalActive()) {
            const room = screen.rows -| reserve;
            const pin_rows = o.pin.rows(cols, screen.rows, room -| 1, if (o.pictures) |pictures| pictures.graphics else false);
            if (pin_rows > 0) reserve += pin_rows + 1;
        }
        const budget = @max(1, screen.rows) -| reserve;
        return o.windowPage(budget, 0, .rebuild);
    }

    fn windowPage(o: *Output, budget: usize, target: usize, mode: enum { scroll, rebuild, snapshot }) Writer.Error!tui.Transcript.Page {
        const cols = o.transcriptCols();
        const items = o.tty.journal.entries.items;
        try o.composer.?.term.linkPointer(false);
        o.tty.hovered_inspect = null;
        o.tty.hovered_model = false;
        for (items) |*entry| {
            entry.hover = null;
            switch (entry.item) {
                .activity => |*a| a.fold.hover = false,
                .change => |*c| c.fold.hover = false,
                .plan_row => |*r| r.fold.hover = false,
                .shell => |*c| c.fold.hover = false,
                .block => |*b| b.fold.hover = false,
                else => {},
            }
        }
        var first = items.len;
        var rows: usize = 0;
        while (first > 0 and rows < budget + target) {
            first -= 1;
            rows += try o.rowsOf(cols, &items[first]);
        }
        // Clamp to the oldest retained row. Skip whole entries below the
        // bottom edge; only the last entry can be partly clipped there.
        o.tty.scroll_rows = @min(target, rows -| budget);
        var clip = o.tty.scroll_rows;
        var last = items.len;
        while (last > first and clip != 0) {
            const n = try o.rowsOf(cols, &items[last - 1]);
            if (n > clip) break;
            last -= 1;
            clip -= n;
            rows -= n;
        }
        if (o.tty.page == null) o.tty.page = .init(o.allocator);
        const page = &o.tty.page.?;
        page.writer.end = 0;
        o.tty.page_setups.clearRetainingCapacity();
        // Only scrolling preserves virtual image placements. A full repaint
        // clears them; selection snapshots never establish terminal state.
        if (mode == .scroll) {
            for (items[0..first]) |*entry| entry.dropPicture(o.allocator);
            for (items[last..]) |*entry| entry.dropPicture(o.allocator);
        }
        for (items[first..last]) |*entry| {
            if (mode == .scroll) if (entry.picture_rows) |cached| {
                if (cached.cols == cols) {
                    try page.writer.writeAll(cached.bytes);
                    continue;
                }
                entry.dropPicture(o.allocator);
            };
            const start = page.writer.end;
            try o.drawItem(cols, entry.item);
            if (o.canvasOf().rows == 0) continue;
            // Graphics transmissions travel beside the rows rather
            // than on them. A page can clip the top of a picture, and
            // the rows left behind still need the image the clear
            // deleted — at the size this width laid out, which is why
            // the placement is rebuilt here instead of kept.
            o.canvasOf().takeSetups(o.allocator, &o.tty.page_setups) catch return error.WriteFailed;
            if (mode != .snapshot) try o.landed();
            o.canvasOf().write(&page.writer) catch return error.WriteFailed;
            try page.writer.writeByte('\n');
            if (mode == .scroll and entry.item == .block) {
                const block = entry.item.block.block;
                if (block.picture != null or block.image != null) {
                    // Cache rows only, never the much larger graphics setup.
                    entry.picture_rows = .{ .cols = cols, .bytes = o.allocator.dupe(u8, page.written()[start..]) catch continue };
                }
            }
        }
        // Subagent rows share a logo per provider, so each goes out once.
        if (o.icons) |icons| for (icons.known.items) |icon| {
            if (icon.resident) continue;
            const used = for (items[first..last]) |entry| {
                if (entry.item == .activity and entry.item.activity.entry.logo == icon) break true;
            } else for (o.tty.activities.items[0..o.tty.active]) |*entry| {
                if (entry.logo == icon) break true;
            } else false;
            if (!used) continue;
            o.tty.page_setups.appendSlice(o.allocator, icon.setup.items) catch return error.WriteFailed;
            if (mode != .snapshot) icon.resident = true;
        };
        const shown = @min(rows - clip, budget);
        if (shown == 0) return .{ .bytes = "", .rows = 0, .full = rows > budget or first > 0 };
        const window = tailRows(page.written(), rows, shown + clip);
        const tail = if (clip == 0) window else window[0 .. window.len - tailRows(window, shown + clip, clip).len];
        if (o.tty.page_setups.items.len == 0)
            return .{ .bytes = tail, .rows = shown, .full = rows > budget or first > 0 };
        if (o.tty.page_all == null) o.tty.page_all = .init(o.allocator);
        const all = &o.tty.page_all.?;
        all.writer.end = 0;
        try all.writer.writeAll(o.tty.page_setups.items);
        try all.writer.writeAll(tail);
        return .{ .bytes = all.written(), .rows = shown, .full = rows > budget or first > 0 };
    }

    fn drawItem(o: *Output, cols: usize, item: Journal.Item) Writer.Error!void {
        switch (item) {
            .blank => _ = try o.beginFrame(cols, 1),
            .banner => try o.drawBanner(cols),
            .prompt => |text| {
                const p = o.composer.?.prompt;
                const wanted = tui.textWidth(p.text);
                const x = if (wanted < cols) wanted else 0;
                const rows = @max(1, tui.measureSpans(cols - x, &.{.{ .text = text }}, .{}));
                const view = try o.beginFrame(cols, rows);
                _ = tui.drawText(view.sub(x, 0, cols - x, rows), text, .{}) catch return error.WriteFailed;
                if (x > 0) try o.drawRail(view, 0, rows);
            },
            .spans => |s| {
                const view = try o.beginFrame(cols, tui.measureSpans(cols, s.spans, .{ .wrap = s.wrap }));
                _ = tui.drawSpans(view, s.spans, .{ .wrap = s.wrap }) catch return error.WriteFailed;
            },
            .block => |b| {
                // Its own parser: the stream's may be halfway through a fence.
                if (o.tty.replay == null) o.tty.replay = tui.Markdown.init(o.allocator);
                const md = &o.tty.replay.?;
                md.pictures = o.pictures;
                const width = contentCols(cols);
                var scratch = std.heap.ArenaAllocator.init(o.allocator);
                defer scratch.deinit();
                var block = b.block;
                if (block.picture) |shown| {
                    // The decoded picture outlives the stream, so a
                    // resize only refits it; nothing reads or decodes
                    // the file again.
                    block.rows = shown.fit(width, block.max_rows).rows + @intFromBool(block.caption.len > 0);
                } else if (block.image != null) {
                    block.image = &md.image;
                    const limit = if (block.max_rows > 0) block.max_rows else md.svg_rows;
                    block.rows = (md.image.render(b.source, .{ .cols = width, .rows = limit }) catch return error.WriteFailed) +
                        @intFromBool(block.caption.len > 0);
                } else if (block.chart != null) {
                    block = (md.mermaidBlock(width, b.source) catch return error.WriteFailed) orelse return error.WriteFailed;
                } else if (block.panels_layout != null) {
                    block = (md.panelBlock(width, b.source, if (o.hasMouse()) b.selection else null) catch return error.WriteFailed) orelse return error.WriteFailed;
                } else if (block.bar_chart != null) {
                    block = (md.barBlock(width, b.source) catch return error.WriteFailed) orelse return error.WriteFailed;
                } else if (block.table != null) {
                    md.notes = o.tableNotes(b.fold.open);
                    md.note_hover = b.fold.hover;
                    block = (md.tableBlock(width, b.source, block.x, block.bars) catch return error.WriteFailed) orelse return error.WriteFailed;
                    // The canvas owns each target it draws, so the
                    // scratch spans only have to last this draw. Other
                    // blocks kept their resolved spans in the journal.
                    try o.attachLinks(scratch.allocator(), &block);
                } else if (!block.rule) {
                    block.x = @min(block.x, width - 1);
                    block.rows = tui.measureSpans(width - block.x, block.spans, .{ .wrap = block.wrap, .hanging = block.hanging });
                }
                block.timeline = b.block.timeline;
                block.section = b.block.section;
                _ = try o.drawBlockAt(cols, block, b.top, b.gutter);
            },
            .activity => |a| {
                var read_buf: [32]u8 = undefined;
                const suffix = if (a.reads > 1)
                    std.fmt.bufPrint(&read_buf, " · {d} reads", .{a.reads}) catch unreachable
                else
                    a.suffix;
                try o.drawCommittedFold(cols, &a.entry, a.ok, suffix, a.top, a.fold);
            },
            .shell => |shell| try o.drawShell(cols, shell),
            .change => |c| {
                var report = change.Report.parse(c.text);
                if (report) |*r| {
                    r.marks = if (c.fold.open) c.full_marks else c.marks;
                    if (c.fold.open) r.lines = c.full;
                }
                try o.drawChange(cols, report, c.top, c.fold, c.usage, c.reads);
            },
            .failure => |f| if (!try o.drawFailure(cols, f.depth, f.text)) {
                _ = try o.beginFrame(cols, 0);
            },
            .message => |m| try o.drawMessage(cols, m.text, m.icon, m.top, m.class, m.clip),
            .plan_row => |row| try o.drawPlanRow(cols, row),
            .todo => |t| try o.drawTodo(cols, t.list, t.top),
        }
    }
};

/// What recent permanent rows were drawn from, newest last. Bounded to a
/// few screens: older rows belong to the terminal's scrollback.
const Journal = struct {
    entries: std.ArrayList(Entry) = .empty,

    // Folded writes retain both the full text and its highlighting. Count
    // arena capacity, not just rows, so a few large cards cost more than
    // hundreds of small ones. Always keep the newest item for redraw.
    retained: usize = 0,
    const max_bytes = 8 * 1024 * 1024;
    const max_entries = 512;
    const Entry = struct {
        arena: std.heap.ArenaAllocator,
        item: Item,
        hover: ?Output.LinkRun = null,
        /// Its height at a width, once something has asked.
        rows: ?struct { cols: usize, rows: usize } = null,
        picture_rows: ?struct { cols: usize, bytes: []u8 } = null,

        fn dropPicture(entry: *Entry, gpa: std.mem.Allocator) void {
            if (entry.picture_rows) |cached| gpa.free(cached.bytes);
            entry.picture_rows = null;
        }

        fn deinit(entry: *Entry, gpa: std.mem.Allocator) void {
            entry.dropPicture(gpa);
            entry.arena.deinit();
        }
    };
    /// `text` is the report as it arrived; empty for the elision mark.
    /// `full` has a folded write's every line, when they could be kept.
    const Change = struct {
        text: []const u8,
        marks: []const u8,
        top: usize,
        full: []const u8 = "",
        full_marks: []const u8 = "",
        fold: Fold = .{},
        usage: ResponseStats = .{},
        reads: usize = 1,
    };
    /// A settled shell call. Blank output lines are neither counted nor
    /// drawn, and a long output keeps only its start.
    const Shell = struct {
        title: []const u8,
        actions: []const u8,
        output: []const u8,
        /// Lines in `output`, and in all that was printed.
        kept: usize,
        total: usize,
        depth: u8,
        top: usize,
        fold: Fold = .{},

        const max_lines = 200;
        const max_output = 32 * 1024;
        const preview_lines = 2;

        const Lines = struct {
            rest: []const u8,

            fn next(lines: *Lines) ?[]const u8 {
                while (lines.rest.len > 0) {
                    const end = std.mem.findScalar(u8, lines.rest, '\n') orelse lines.rest.len;
                    const line = std.mem.trimEnd(u8, lines.rest[0..end], " \t\r");
                    lines.rest = lines.rest[@min(end + 1, lines.rest.len)..];
                    if (std.mem.trim(u8, line, " \t\r").len > 0 and tui.textWidth(line) > 0) return line;
                }
                return null;
            }
        };

        fn of(title: []const u8, ran: []const u8, output: []const u8, depth: u8, top: usize) Shell {
            var shell: Shell = .{ .title = title, .actions = ran, .output = "", .kept = 0, .total = 0, .depth = depth, .top = top };
            var lines: Lines = .{ .rest = output };
            while (lines.next()) |line| {
                shell.total += 1;
                if (shell.kept + 1 != shell.total or shell.kept == max_lines) continue;
                var end = @intFromPtr(line.ptr) - @intFromPtr(output.ptr) + line.len;
                if (end > max_output) {
                    // One enormous first line still has a start to show.
                    if (shell.kept > 0) continue;
                    end = max_output;
                    while (end > 0 and output[end] & 0xC0 == 0x80) end -= 1;
                    var start: Lines = .{ .rest = output[0..end] };
                    if (start.next() == null) continue;
                }
                shell.output = output[0..end];
                shell.kept += 1;
            }
            return shell;
        }

        /// A fold that hides one line would take the row it saves.
        fn folds(shell: Shell) bool {
            return shell.total > preview_lines + 1;
        }

        fn shown(shell: Shell) usize {
            return if (shell.fold.open or !shell.folds()) shell.kept else @min(shell.kept, preview_lines);
        }
    };
    const Item = union(enum) {
        blank,
        banner,
        prompt: []const u8,
        spans: struct { spans: []const tui.Span, wrap: tui.Wrap },
        /// `source` matters only to a drawn image, chart or table.
        block: struct { block: tui.markdown.Block, source: []const u8, top: usize, gutter: bool, fold: Fold = .{}, selection: tui.markdown.panels.Selection = .{} },
        activity: struct { entry: Activity, ok: bool, suffix: []const u8, top: usize, fold: Fold = .{}, reads: usize = 1 },
        shell: Shell,
        change: Change,
        failure: struct { depth: u8, text: []const u8 },
        message: struct { text: []const u8, icon: ?Icon, top: usize, class: Class, clip: bool = false },
        plan_row: PlanRow,
        todo: struct { list: *const TodoList, top: usize },
    };

    fn append(j: *Journal, gpa: std.mem.Allocator, item: Item) !void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const owned = try own(arena.allocator(), item);
        const cost = arena.queryCapacity();
        const available = max_bytes -| cost;
        const batch: usize = if (cost > max_bytes)
            j.entries.items.len
        else if (j.entries.items.len == max_entries)
            max_entries / 4
        else
            0;
        var drop: usize = 0;
        while (drop < batch or j.retained > available) : (drop += 1) {
            const entry = &j.entries.items[drop];
            j.retained -= entry.arena.queryCapacity();
            entry.deinit(gpa);
        }
        if (drop > 0) {
            j.entries.replaceRangeAssumeCapacity(0, drop, &.{});
        } else {
            try j.entries.ensureUnusedCapacity(gpa, 1);
        }
        j.retained += cost;
        j.entries.appendAssumeCapacity(.{ .arena = arena, .item = owned });
    }

    fn own(a: std.mem.Allocator, item: Item) !Item {
        var copy = item;
        switch (copy) {
            .blank, .banner => {},
            .prompt => |*text| text.* = try a.dupe(u8, text.*),
            .spans => |*s| s.spans = try ownSpans(a, s.spans),
            .block => |*b| {
                const drawn = b.block.image != null or b.block.chart != null or b.block.bar_chart != null or b.block.panels_layout != null or b.block.table != null;
                b.source = if (drawn) try a.dupe(u8, b.source) else "";
                b.block.caption = try a.dupe(u8, b.block.caption);
                b.block.model_path = try a.dupe(u8, b.block.model_path);
                b.block.spans = if (drawn or b.block.picture != null) &.{} else try ownSpans(a, b.block.spans);
            },
            .activity => |*v| {
                const name = try a.dupe(u8, v.entry.name.items);
                const detail = try a.dupe(u8, v.entry.detail.items);
                const model = try a.dupe(u8, v.entry.model.items);
                const results = try a.dupe(u8, v.entry.results.items);
                const raw_args = try a.dupe(u8, v.entry.raw_args.items);
                const raw_output = try a.dupe(u8, v.entry.raw_output.items);
                const classification = try a.dupe(u8, v.entry.classification.items);
                const outcome = try a.dupe(u8, v.entry.outcome.items);
                v.entry = .{
                    .kind = v.entry.kind,
                    .depth = v.entry.depth,
                    .logo = v.entry.logo,
                    .took = v.entry.took,
                    .classify_id = v.entry.classify_id,
                    .classify_state = v.entry.classify_state,
                };
                v.entry.name = .fromOwnedSlice(name);
                v.entry.detail = .fromOwnedSlice(detail);
                v.entry.model = .fromOwnedSlice(model);
                v.entry.results = .fromOwnedSlice(results);
                v.entry.raw_args = .fromOwnedSlice(raw_args);
                v.entry.raw_output = .fromOwnedSlice(raw_output);
                v.entry.classification = .fromOwnedSlice(classification);
                v.entry.outcome = .fromOwnedSlice(outcome);
                v.suffix = try a.dupe(u8, v.suffix);
            },
            .shell => |*c| {
                c.title = try a.dupe(u8, c.title);
                c.actions = try a.dupe(u8, c.actions);
                c.output = try a.dupe(u8, c.output);
            },
            .change => |*c| {
                c.text = try a.dupe(u8, c.text);
                c.marks = try a.dupe(u8, c.marks);
                c.full = try a.dupe(u8, c.full);
                c.full_marks = try a.dupe(u8, c.full_marks);
            },
            .failure => |*f| f.text = try a.dupe(u8, f.text),
            .message => |*m| m.text = try a.dupe(u8, m.text),
            .plan_row => |*row| {
                row.marker = try a.dupe(u8, row.marker);
                row.text = try a.dupe(u8, row.text);
                row.detail = try a.dupe(u8, row.detail);
            },
            .todo => |*t| {
                const list = try a.create(TodoList);
                list.* = t.list.*;
                t.list = list;
            },
        }
        return copy;
    }

    fn ownSpans(a: std.mem.Allocator, spans: []const tui.Span) ![]const tui.Span {
        const copy = try a.dupe(tui.Span, spans);
        var last_url: []const u8 = "";
        for (copy) |*span| {
            span.text = try a.dupe(u8, span.text);
            const url = span.style.link_url;
            if (url.len == 0) continue;
            if (!std.mem.eql(u8, last_url, url)) last_url = try a.dupe(u8, url);
            span.style.link_url = last_url;
        }
        return copy;
    }

    fn clear(j: *Journal, gpa: std.mem.Allocator) void {
        for (j.entries.items) |*entry| entry.deinit(gpa);
        j.entries.clearAndFree(gpa);
        j.retained = 0;
    }
};

test "journal bounds folded writes by capacity and keeps the newest rows" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var j: Journal = .{};
    defer j.clear(gpa);
    const data = try gpa.alloc(u8, 128 * 1024);
    defer gpa.free(data);
    for (0..64) |i| {
        @memset(data, @intCast(i));
        try j.append(gpa, .{ .change = .{ .text = "card", .marks = "", .top = 0, .full = data, .full_marks = data } });
        try testing.expect(j.retained <= Journal.max_bytes);
    }
    const entries = j.entries.items;
    try testing.expect(entries.len > 0 and entries.len < 64);
    var capacity: usize = 0;
    for (entries, 64 - entries.len..) |entry, i| {
        try testing.expectEqual(i, entry.item.change.full[0]);
        capacity += entry.arena.queryCapacity();
    }
    try testing.expectEqual(capacity, j.retained);
    j.clear(gpa);
    try testing.expectEqual(0, j.retained);
    for (0..Journal.max_entries + 1) |_| try j.append(gpa, .blank);
    try testing.expectEqual(Journal.max_entries * 3 / 4 + 1, j.entries.items.len);
}

// -- Transcript state ---------------------------------------------------

const dim_style: tui.Style = .{ .dim = true };
const Live = enum { none, text, activity };
const Phase = enum {
    renewing,
    waiting,
    thinking,
    writing,
    preparing,
    retrying,

    fn label(p: Phase) []const u8 {
        return switch (p) {
            .renewing => "Renewing sign-in",
            .waiting => "Waiting for model",
            .thinking => "thinking…",
            .writing => "Writing response",
            .preparing => "Preparing tool call",
            .retrying => "Retrying",
        };
    }
};
pub const marker_margin = "  ";

/// Transcript markers share one vertical column. Each nested level adds
/// one marker cell and its trailing space; leave room for text on tiny screens.
const Gutter = struct {
    const step = 2;

    fn marker(cols: usize, depth: u8) usize {
        const layout = tui.responsive.Layout.of(cols);
        return @min(layout.margin + @as(usize, depth) * layout.depth_step, cols / 4);
    }

    fn body(cols: usize, depth: u8) usize {
        return @min(marker(cols, depth) + step, cols -| 1);
    }
};

const Icon = struct { glyph: []const u8, style: tui.Style };
/// One part of a plan: a marker, and text that wraps in its own column.
const PlanRow = struct {
    marker: []const u8 = "",
    marker_style: tui.Style = .{},
    text: []const u8 = "",
    style: tui.Style = .{},
    indent: usize = 0,
    top: usize = 0,
    /// The bullet in the gutter, and where the row sits on its rail.
    node: ?tui.Style = null,
    rail: enum { none, start, middle, end } = .none,
    detail: []const u8 = "",
    fold: Fold = .{},
};

/// Whether a message is the user's own words. Those keep a rail, so
/// a session's turns are findable in scrollback; notices, mail,
/// questions and `!` output need only their marker.
const Class = enum { plain, user };

/// How a card with hidden lines shows right now.
const Fold = struct { open: bool = false, hover: bool = false };

/// File reports shown for one tool call.
const max_changes = 100;
const max_todos = 12;
const max_todo_bytes = 120;

const TodoItem = struct {
    buf: [max_todo_bytes]u8 = undefined,
    len: usize = 0,
    /// The earlier items this one waits for, one bit each.
    after: u16 = 0,

    fn slice(self: *const TodoItem) []const u8 {
        return self.buf[0..self.len];
    }
};

const TodoList = struct {
    items: [max_todos]TodoItem = undefined,
    count: usize = 0,
    /// Items finished and in progress, one bit each.
    finished: u16 = 0,
    active: u16 = 0,
    done: bool = false,
    visible: bool = true,
    /// Updated during this round of tool calls, and rounds since then.
    touched: bool = false,
    idle: usize = 0,

    const State = enum { done, active, ready, waiting };

    fn load(self: *TodoList, items: [max_todos]TodoItem, count: usize) void {
        self.items = items;
        self.count = count;
        self.finished = 0;
        self.active = 1; // the first item can't wait for anything
        self.done = false;
    }

    fn add(self: *TodoList, items: [max_todos]TodoItem, count: usize) bool {
        if (count == 0 or self.count + count > max_todos) return false;
        if (self.count == 0) {
            self.load(items, count);
            return true;
        }
        @memcpy(self.items[self.count .. self.count + count], items[0..count]);
        self.count += count;
        self.done = false;
        return true;
    }

    fn remove(self: *TodoList, removed: u16) bool {
        if (removed == 0 or self.count == 0) return false;
        var keep_map: [max_todos]?usize = @splat(null);
        var new_count: usize = 0;
        var new_items: [max_todos]TodoItem = undefined;
        var new_finished: u16 = 0;
        var new_active: u16 = 0;
        var raw_after: [max_todos]u16 = @splat(0);
        for (0..self.count) |i| {
            const mine = plan_mod.bit(i);
            if (removed & mine != 0) continue;
            const ni = new_count;
            keep_map[i] = ni;
            new_items[ni] = self.items[i];
            if (self.finished & mine != 0) new_finished |= plan_mod.bit(ni);
            if (self.active & mine != 0) new_active |= plan_mod.bit(ni);
            const anc = self.before(i);
            for (0..i) |k| {
                if (anc & plan_mod.bit(k) != 0) {
                    if (keep_map[k]) |nk| raw_after[ni] |= plan_mod.bit(nk);
                }
            }
            new_count += 1;
        }
        if (new_count == 0) {
            self.clear();
            return true;
        }
        // Transitive reduction keeps straight chains unbranched after a
        // middle item is removed and drops redundant ancestor bits.
        var new_anc: [max_todos]u16 = @splat(0);
        for (0..new_count) |ni| {
            var a = raw_after[ni];
            var j = ni;
            while (j > 0) {
                j -= 1;
                if (a & plan_mod.bit(j) != 0) a |= new_anc[j];
            }
            new_anc[ni] = a;
            var reduced = raw_after[ni];
            for (0..ni) |k| {
                const kb = plan_mod.bit(k);
                if (raw_after[ni] & kb == 0) continue;
                for (0..ni) |m| {
                    if (m == k) continue;
                    if (raw_after[ni] & plan_mod.bit(m) != 0 and new_anc[m] & kb != 0) {
                        reduced &= ~kb;
                        break;
                    }
                }
            }
            new_items[ni].after = reduced;
        }
        self.items = new_items;
        self.count = new_count;
        self.finished = new_finished;
        self.active = new_active & ~new_finished;
        self.done = self.doneCount() == self.count;
        return true;
    }

    pub fn state(self: *const TodoList, i: usize) State {
        const mine = plan_mod.bit(i);
        if (self.done or self.finished & mine != 0) return .done;
        if (self.active & mine != 0) return .active;
        return if (self.items[i].after & ~self.finished == 0) .ready else .waiting;
    }

    /// Whatever a started item waited for must be finished, and whatever
    /// waits for it isn't yet. Items on other branches keep their state,
    /// and in a plain list there are none, so one item is ever current.
    fn start(self: *TodoList, i: usize) void {
        const mine = plan_mod.bit(i);
        var later = mine;
        for (i + 1..self.count) |j| {
            if (self.items[j].after & later != 0) later |= plan_mod.bit(j);
        }
        self.finished = (self.finished | self.before(i)) & ~later;
        self.active = (self.active & ~(later | self.finished)) | mine;
        self.done = false;
    }

    fn finish(self: *TodoList, i: usize) void {
        self.finished |= self.before(i) | plan_mod.bit(i);
        self.active &= ~self.finished;
        self.done = self.doneCount() == self.count;
    }

    fn finishAll(self: *TodoList) void {
        for (0..self.count) |i| self.finish(i);
    }

    /// Everything item `i` waits for, directly or not.
    fn before(self: *const TodoList, i: usize) u16 {
        var all = self.items[i].after;
        var j = i;
        while (j > 0) {
            j -= 1;
            if (all & plan_mod.bit(j) != 0) all |= self.items[j].after;
        }
        return all;
    }

    /// The item to name when there's only room for one.
    fn focus(self: *const TodoList) usize {
        for ([_]State{ .active, .ready }) |wanted| {
            for (0..self.count) |i| if (self.state(i) == wanted) return i;
        }
        return self.count -| 1;
    }

    /// Whether any item does more than follow the one above it.
    fn branched(self: *const TodoList) bool {
        for (self.items[0..self.count], 0..) |*item, i| {
            if (item.after != plan_mod.chained(i)) return true;
        }
        return false;
    }

    fn doneCount(self: *const TodoList) usize {
        return @popCount(self.finished);
    }

    fn clear(self: *TodoList) void {
        self.count = 0;
        self.finished = 0;
        self.active = 0;
        self.done = false;
    }
};

const max_inspect_bytes = 8 * 1024;
const ClassifyState = enum { none, pending_start, classified, pending_end, done, failed };

const Activity = struct {
    const Kind = enum { tool, agent };
    kind: Kind = .tool,
    depth: u8 = 0,
    started: i64 = 0,
    /// Call index while its arguments are still arriving, or while the
    /// parsed call waits behind work that started first.
    preview: ?usize = null,
    /// Tokens in a subagent's context after its latest reply.
    context: u64 = 0,
    step: std.ArrayList(u8) = .empty,
    id: std.ArrayList(u8) = .empty,
    /// The row label, already title-cased. Events and JSON keep the
    /// machine name, so comparisons here use the label's spelling.
    name: std.ArrayList(u8) = .empty,
    detail: std.ArrayList(u8) = .empty,
    /// What a subagent runs on, once it has said.
    model: std.ArrayList(u8) = .empty,
    logo: ?*const logos.Icon = null,
    /// What a script's web searches found, a `WebReport` to a line.
    results: std.ArrayList(u8) = .empty,
    /// How long a finished command ran, once that is worth saying.
    took: ?u64 = null,
    /// Correlation ID for hover inspection and async headless classification.
    classify_id: u64 = 0,
    classify_state: ClassifyState = .none,
    raw_args: std.ArrayList(u8) = .empty,
    raw_output: std.ArrayList(u8) = .empty,
    classification: std.ArrayList(u8) = .empty,
    outcome: std.ArrayList(u8) = .empty,

    fn motion(entry: *const Activity) pulse.Motion {
        if (entry.kind == .agent) return pulse.label(entry.step.items) orelse .collaborating;
        // Native tools take precedence over the filename in their detail.
        return pulse.label(entry.name.items) orelse pulse.label(entry.detail.items) orelse .running;
    }
};

/// Strip a trailing `:line` or `:start-end` (`-` or en-dash `–`) range from
/// a read tool's display path.
fn readDisplayPath(detail: []const u8) []const u8 {
    const colon = std.mem.findScalarLast(u8, detail, ':') orelse return detail;
    if (colon == 0) return detail;
    const range = detail[colon + 1 ..];
    if (range.len == 0) return detail;
    var i: usize = 0;
    while (i < range.len and std.ascii.isDigit(range[i])) i += 1;
    if (i == 0) return detail;
    if (i == range.len) return detail[0..colon];
    if (range[i] == '-') {
        i += 1;
    } else if (std.mem.startsWith(u8, range[i..], "–")) {
        i += "–".len;
    } else {
        return detail;
    }
    const end_start = i;
    while (i < range.len and std.ascii.isDigit(range[i])) i += 1;
    if (i == end_start or i != range.len) return detail;
    return detail[0..colon];
}

/// The structured file tools, whose result carries the change report the
/// transcript draws as their row.
fn isDirectFileTool(raw: []const u8) bool {
    return std.mem.eql(u8, raw, "read") or std.mem.eql(u8, raw, "write") or
        std.mem.eql(u8, raw, "edit") or std.mem.eql(u8, raw, "patch");
}

fn isShellTool(raw: []const u8) bool {
    return std.mem.eql(u8, raw, "execute") or
        std.mem.eql(u8, raw, "bash") or
        std.mem.eql(u8, raw, "shell") or
        std.mem.eql(u8, raw, "run_command");
}

fn isShellLabel(label: []const u8) bool {
    return std.mem.eql(u8, label, "Execute") or
        std.mem.eql(u8, label, "Bash") or
        std.mem.eql(u8, label, "Shell") or
        std.mem.eql(u8, label, "Run Command");
}

fn isFileLabel(label: []const u8) bool {
    return std.mem.eql(u8, label, "Read") or
        std.mem.eql(u8, label, "Edit") or
        std.mem.eql(u8, label, "Write") or
        std.mem.eql(u8, label, "Patch") or
        std.mem.eql(u8, label, "Delete") or
        std.mem.eql(u8, label, "List") or
        std.mem.eql(u8, label, "List Dir") or
        std.mem.eql(u8, label, "View");
}

fn isInspectable(entry: *const Activity) bool {
    if (entry.kind != .tool or entry.classify_id == 0) return false;
    if (!isShellLabel(std.mem.trim(u8, entry.name.items, " \t\r\n"))) return false;
    return entry.raw_args.items.len > 0 or entry.classification.items.len > 0 or
        entry.outcome.items.len > 0 or entry.raw_output.items.len > 0 or entry.detail.items.len > 0;
}

fn hasInspectState(entry: *const Activity, fold: Fold) bool {
    return entry.classification.items.len > 0 or entry.outcome.items.len > 0 or fold.open or fold.hover;
}

/// The verbs share a column as wide as the longest, so what they acted on
/// lines up whichever tool it was.
const verb_cols = "Execute".len + 2;

/// Counts and times line up on the right, but not so far off in a wide
/// terminal that the eye loses the row they belong to.
fn noteEdge(cols: usize) usize {
    return @min(cols, 100);
}

/// A dim note at `edge`, or two cells after a row that runs past it.
fn drawNote(view: tui.View, row: usize, used: usize, edge: usize, text: []const u8) !void {
    const at = if (used == 0) 0 else @max(used + 2, @min(edge, view.cols) -| tui.textWidth(text));
    if (at < view.cols) _ = try view.text(at, row, text, dim_style);
}

/// A tool's name reads like the words beside it, in the terminal's own text.
const tool_style: tui.Style = .{};
const failed_style: tui.Style = .{ .fg = .red };

/// A machine name as the label a person reads: `bash` becomes `Bash`.
/// It rewrites the buffer in
/// place and returns the label, which is shorter when separators collapse.
/// Interior casing survives, since `Skill` and `readFile` already say how
/// they want to look, and a few initialisms title case alone would mangle
/// keep their capitals.
fn titleCase(name: []u8) []u8 {
    const separators = "_- \t\r\n";
    var out: usize = 0;
    var i: usize = 0;
    while (i < name.len) {
        while (i < name.len and std.mem.findScalar(u8, separators, name[i]) != null) i += 1;
        if (i == name.len) break;
        if (out > 0) {
            name[out] = ' ';
            out += 1;
        }
        const start = out;
        while (i < name.len and std.mem.findScalar(u8, separators, name[i]) == null) : (i += 1) {
            name[out] = name[i];
            out += 1;
        }
        const word = name[start..out];
        if (std.ascii.eqlIgnoreCase(word, "api") or std.ascii.eqlIgnoreCase(word, "lsp") or std.ascii.eqlIgnoreCase(word, "mcp")) {
            for (word) |*c| c.* = std.ascii.toUpper(c.*);
        } else word[0] = std.ascii.toUpper(word[0]);
    }
    return name[0..out];
}

/// A tool's label. The action is the whole point of a file tool, and the
/// path beside it already says what it acted on, so `read_file`,
/// `edit_file`, `write_file` and `patch_file` settle as Read, Edit, Write
/// and Patch. Names where the second word carries real meaning, such as
/// Bash Input or Web Search, keep both, and a subagent's role never comes
/// through here.
fn toolLabel(name: []u8) []u8 {
    const label = titleCase(name);
    if (std.mem.eql(u8, label, "Read Code")) return label[0.."Read".len];
    if (label.len > " File".len and std.mem.endsWith(u8, label, " File")) return label[0 .. label.len - " File".len];
    return label;
}

/// A role name shares the column with "Subagent".
fn nameRoom(entry: *const Activity, cols: usize) usize {
    return if (entry.kind == .agent) @max(16, @min(41, cols / 3)) else 16;
}

/// A role's own colour, so agents doing different work tell apart at a
/// glance. Roles nobody planned for still keep one colour each.
fn roleStyle(role: []const u8) tui.Style {
    const known = [_]struct { []const u8, tui.Color }{
        .{ "task", .blue },
        .{ "scout", .cyan },
        .{ "review", .yellow },
        .{ "designer", .magenta },
    };
    for (known) |k| if (std.ascii.eqlIgnoreCase(role, k[0])) return .{ .fg = k[1], .bold = true };
    const others = [_]tui.Color{ tui.colors.running, tui.colors.heading, tui.colors.path, tui.colors.accent, .green };
    var sum: usize = 0;
    for (role) |c| sum = sum *% 31 +% std.ascii.toLower(c);
    return .{ .fg = others[sum % others.len], .bold = true };
}

/// A subagent's task sits on a line of its own when the width has room.
fn activityRows(cols: usize, entry: *const Activity) usize {
    if (!tui.responsive.Layout.of(cols).show_subagent_detail) return 1;
    return if (entry.kind == .agent and std.mem.trim(u8, entry.detail.items, " \t\r\n").len > 0) 2 else 1;
}

/// The model a subagent runs on, behind its provider's logo on wide panes.
/// Returns the cells used, or none where it doesn't fit whole.
fn drawModel(view: tui.View, entry: *const Activity, show_logo: bool) !usize {
    const model = entry.model.items;
    const logo: usize = if (show_logo and entry.logo != null) 3 else 0;
    const width = logo + tui.textWidth(model);
    if (model.len == 0 or view.cols < 2 + width) return 0;
    if (show_logo) if (entry.logo) |icon| {
        _ = try tui.drawSpans(view.sub(2, 0, 2, 1), &icon.spans, .{ .wrap = .none });
    };
    return 2 + logo + try view.text(2 + logo, 0, model, .{});
}

/// Share of the model's context window, or plain tokens when the
/// provider doesn't list a limit.
fn writeContext(w: *Writer, tokens: u64, window: ?u64) Writer.Error!void {
    if (window) |limit| if (limit > 0) {
        const share = @as(f64, @floatFromInt(tokens)) * 100 / @as(f64, @floatFromInt(limit));
        return if (share < 1) w.writeAll("ctx <1%") else w.print("ctx {d:.0}%", .{share});
    };
    try w.writeAll("ctx ");
    try writeCompact(w, tokens);
}

test "driving a browser shows above the composer until the turn settles it" {
    const testing = std.testing;
    var out_buf: [262144]u8 = undefined;
    var err_buf: [256]u8 = undefined;
    var plain_buf: [16384]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator, .composer = &ed };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 80, .rows = 24 };

    try o.beginTurn();
    try o.emit(.{ .tool_start = .{ .id = "t1", .name = "execute", .arguments = "{}", .display = "browser open shop.test" } });
    try Output.childProgress(&o, "browser\t10\t0\tstart\topen\t\tshop.test");
    try expectPlain(plainText(liveFrame(&ed), &plain_buf), "◉ Browser  opening shop.test");
    try Output.childProgress(&o, "browser\t10\t0\tdone\topen\t7\tshop.test\t1\tshop.test/cart\tMy\x1b[2J Shop\t");
    try Output.childProgress(&o, "todo\t10\tset\tFirst\tSecond");
    try Output.childProgress(&o, "browser\t11\t1\tstart\tclick\t\t\"Buy\"");
    try testing.expect(std.mem.find(u8, liveFrame(&ed), "\x1b[2J") == null);
    const both = plainText(liveFrame(&ed), &plain_buf);
    try expectPlain(both, "Browser (subagent)  clicking \"Buy\"");
    try expectPlain(both, "    shop.test/cart · My[2J Shop");
    try testing.expect(std.mem.find(u8, both, "Browser").? < std.mem.find(u8, both, "Tasks 0/2").?);

    // Every size fits the screen, and a short one keeps one row of it.
    for ([_]u16{ 1, 2, 5, 12, 31, 40, 60, 81 }) |cols| for (1..16) |rows| {
        o.tty.screen_override = .{ .cols = cols, .rows = @intCast(rows) };
        try o.prepare();
        try o.showLive();
        try testing.expect(ed.region().height <= rows);
        if (cols == 81 and rows == 7) try expectPlain(plainText(liveFrame(&ed), &plain_buf), "clicking \"Buy\" · shop.test/cart");
        out.end = 0;
    };
    o.tty.screen_override = .{ .cols = 80, .rows = 24 };

    // A killed script can't report, and the tab outlives it all the same.
    try o.emit(.{ .tool_end = .{ .id = "t1", .name = "execute", .ok = false, .output = "[timed out after 1s and was killed]" } });
    try o.beginRequest();
    const held = plainText(liveFrame(&ed), &plain_buf);
    try expectPlain(held, "stopped clicking \"Buy\"");
    try expectPlain(held, "shop.test/cart");
    out.end = 0;
    try o.finishTurn();
    try expectPlain(plainText(out.buffered(), &plain_buf), "✓ Browser  shop.test/cart · 1 step · tab still connected");
    try testing.expect(std.mem.find(u8, liveFrame(&ed), "clicking") == null);
    out.end = 0;
    try o.beginTurn();
    try o.finishTurn();
    try testing.expect(std.mem.find(u8, out.buffered(), "Browser") == null);
}

test "subagent context shows a percent, or tokens without a limit" {
    var buf: [64]u8 = undefined;
    for ([_]struct { u64, ?u64, []const u8 }{
        .{ 34_000, 200_000, "ctx 17%" },
        .{ 500, 200_000, "ctx <1%" },
        .{ 34_000, null, "ctx 34k" },
    }) |case| {
        var w = Writer.fixed(&buf);
        try writeContext(&w, case[0], case[1]);
        try std.testing.expectEqualStrings(case[2], w.buffered());
    }
}

/// One in-flight model request. `start` is when it was sent; the
/// output timestamps bound the generation the rate divides by.
const Request = struct {
    start: i64,
    /// When the first output arrived, and when the latest did. Their
    /// span is the generation time.
    first_output: ?i64 = null,
    last_output: i64 = 0,
    stats: ResponseStats = .{},
    done: bool = false,
};

/// One response's tokens. `output` is the provider's count once it has
/// reported one, and the streamed estimate before that. `rate_tokens`
/// over `elapsed` is output tokens per second of generation, from the
/// first output token to the last, so the wait before a reply doesn't
/// read as slow generation.
const ResponseStats = struct {
    input: ?u64 = null,
    output: ?u64 = null,
    rate_tokens: u64 = 0,
    elapsed: i64 = 0,

    fn hasRate(s: ResponseStats) bool {
        return s.rate_tokens > 0 and s.elapsed > 0;
    }

    fn shown(s: ResponseStats, display: StatsDisplay) bool {
        return (display.input and s.input != null) or (display.output and s.output != null) or (display.rate and s.hasRate());
    }

    fn write(s: ResponseStats, w: *Writer, display: StatsDisplay) Writer.Error!void {
        const start = w.end;
        if (display.input) if (s.input) |n| {
            try w.writeAll("↑");
            try writeCompact(w, n);
        };
        if (display.output) if (s.output) |n| {
            try w.writeAll(if (w.end > start) " ↓" else "↓");
            try writeCompact(w, n);
        };
        if (display.rate and s.hasRate()) {
            if (w.end > start) try w.writeAll(" · ");
            try w.print("{d:.1} tok/s", .{@as(f64, @floatFromInt(s.rate_tokens)) * 1000 / @as(f64, @floatFromInt(s.elapsed))});
        }
    }

    fn add(t: *ResponseStats, sample: ResponseStats) void {
        if (sample.input) |n| t.input = (t.input orelse 0) +| n;
        if (sample.output) |n| {
            t.output = (t.output orelse 0) +| n;
            // Only timed samples belong in either half of the rate.
            if (sample.elapsed > 0) {
                t.rate_tokens +|= n;
                t.elapsed +|= sample.elapsed;
            }
        }
    }
};

const Tty = struct {
    /// File reports from the running tool so far.
    changes: usize = 0,
    started: ?i64 = null,
    now: i64 = 0,
    phase: ?Phase = null,
    /// Read only while the phase is `.retrying`.
    retry: struct { reason: []const u8 = "", until: i64 = 0 } = .{},
    request: ?Request = null,
    /// Only the interactive session turns this on.
    stats: StatsDisplay = .{ .enabled = false },
    turn_usage: ResponseStats = .{},
    /// Backs the composer's `footer_note` and its shorter responsive forms.
    note_buf: [256]u8 = undefined,
    /// A reply makes the context meter eligible to look up a limit.
    replied: bool = false,
    canvas: ?tui.Canvas = null,
    region: ?tui.Region = null,
    live: Live = .none,
    /// The live rows as last composed, newline-separated, so an event
    /// that only brings typeahead can draw them again.
    live_frame: ?Writer.Allocating = null,
    live_rows: usize = 0,
    /// A turn put the composer up. It stays up as the next prompt, but
    /// nothing polls or draws it before the first turn.
    composer_shown: bool = false,
    /// The session is fresh, so Christmas mode shows its welcome in the
    /// live region until work settles it into the journal.
    splash_live: bool = false,
    /// The size the current event works at, taken once in `prepare`, so a
    /// resize partway through is the next event's to clean up.
    screen: tui.Size = .{ .cols = 80, .rows = 24 },
    /// Frame width and screen height the region was last presented at.
    /// Null while the region holds nothing.
    presented: ?tui.Size = null,
    /// Tests stand a size in for the terminal here, and move it under a
    /// live region to watch the resize policy.
    screen_override: ?tui.Size = null,
    /// What scrollback last kept this turn, so blocks get separated.
    /// Reasoning isn't here: it only borrows a row while the model thinks.
    last: enum { none, text, activity } = .none,
    /// The next assistant line opens a block and earns the ●.
    gutter: bool = true,
    /// One blank owed before the next activity group, held in its frame.
    activity_blank: bool = false,
    markdown: ?tui.Markdown = null,
    typing: @import("typing.zig") = .{},
    pending: std.ArrayList(u8) = .empty,
    /// Running tools and subagents first, spare buffers after them.
    activities: std.ArrayList(Activity) = .empty,
    active: usize = 0,
    /// Subagents launched by an external harness whose launch call already
    /// returned while they keep working in the background.
    pinned_agents: std.ArrayList(PinnedAgent) = .empty,
    todo: TodoList = .{},
    /// The browser this turn is driving, if it is.
    browsing: Browsing = .{},
    journal: Journal = .{},
    scroll_rows: usize = 0,
    deferred_entries: usize = 0,
    deferred_rows: usize = 0,
    /// Storage for the page and the parser a resize redraws with.
    page: ?Writer.Allocating = null,
    page_all: ?Writer.Allocating = null,
    page_setups: std.ArrayList(u8) = .empty,
    /// The rows `paintWindow` last left on screen, for the next one to
    /// shift. Zero rows once anything else has drawn over them.
    painted: ?Writer.Allocating = null,
    painting: ?Writer.Allocating = null,
    painted_rows: usize = 0,
    /// Pictures the terminal still holds, oldest upload first.
    resident: std.ArrayList(*tui.Picture) = .empty,
    replay: ?tui.Markdown = null,

    motions: pulse.Cache = .{},
    pulsing: bool = false,
    activity_due: i64 = 0,
    hovered_inspect: ?u64 = null,
    hovered_model: bool = false,
    next_inspect_id: u64 = 1,

    const frame_ms = 120;
    // A three-dot braille arc circling the cell clockwise.
    const frames = [_][]const u8{ "⠋", "⠙", "⠸", "⢰", "⣠", "⣄", "⡆", "⠇" };

    /// What the spinner counts from. A `!` command runs outside any turn,
    /// so its own row's start stands in for the turn's.
    fn frameStart(t: *const Tty) i64 {
        return t.started orelse if (t.active > 0) t.activities.items[0].started else t.now;
    }

    fn frame(t: *const Tty) []const u8 {
        const elapsed = t.now - t.frameStart();
        return frames[@intCast(@mod(@divTrunc(elapsed, frame_ms), frames.len))];
    }

    fn nextTick(t: *const Tty, interval: i64) i64 {
        return t.now + interval - @mod(t.now - t.frameStart(), interval);
    }

    fn nextFrame(t: *const Tty) i64 {
        const step: i64 = if (t.pulsing)
            tui.Status.tick_ms
        else if (t.browsing.waiting > 0)
            Browsing.globe_step_ms
        else
            frame_ms;
        const tick = t.nextTick(step);
        return if (t.typing.pending()) @min(tick, t.typing.due) else tick;
    }

    fn requestStart(t: *const Tty) i64 {
        return if (t.request) |r| r.start else t.started orelse t.now;
    }

    fn deinit(t: *Tty, allocator: std.mem.Allocator) void {
        if (t.canvas) |*c| c.deinit();
        if (t.region) |*r| r.deinit();
        if (t.live_frame) |*f| f.deinit();
        if (t.page) |*p| p.deinit();
        if (t.page_all) |*p| p.deinit();
        t.page_setups.deinit(allocator);
        t.resident.deinit(allocator);
        t.motions.deinit(allocator);
        if (t.painted) |*p| p.deinit();
        if (t.painting) |*p| p.deinit();
        if (t.replay) |*md| md.deinit();
        t.journal.clear(allocator);
        t.typing.queue.deinit(allocator);
        t.pending.deinit(allocator);
        if (t.markdown) |*md| md.deinit();
        for (t.activities.items) |*entry| {
            entry.id.deinit(allocator);
            entry.name.deinit(allocator);
            entry.detail.deinit(allocator);
            entry.step.deinit(allocator);
            entry.model.deinit(allocator);
            entry.results.deinit(allocator);
            entry.raw_args.deinit(allocator);
            entry.raw_output.deinit(allocator);
            entry.classification.deinit(allocator);
            entry.outcome.deinit(allocator);
        }
        t.activities.deinit(allocator);
        for (t.pinned_agents.items) |*p| p.deinit(allocator);
        t.pinned_agents.deinit(allocator);
    }
};

/// The transcript's width at the real terminal, for tests deciding
/// whether they can pin line breaks. Output itself measures the size it
/// took for the event.
fn transcriptCols() usize {
    return tui.size().usable();
}

/// The last `shown` rows of a newline-separated frame.
fn tailRows(frame: []const u8, rows: usize, shown: usize) []const u8 {
    if (shown >= rows) return frame;
    var skip = rows - shown;
    var i: usize = 0;
    while (skip > 0) : (skip -= 1) i = std.mem.findScalarPos(u8, frame, i, '\n').? + 1;
    return frame[i..];
}

/// Canvas closes every OSC 8 sequence with ST, even on wrapped rows.
fn afterLink(bytes: []const u8, at: usize) ?usize {
    if (!std.mem.startsWith(u8, bytes[at..], "\x1b]8;;")) return null;
    const end = std.mem.find(u8, bytes[at + 5 ..], "\x1b\\") orelse return null;
    return at + 5 + end + 2;
}

/// Cells in the frame's last row, skipping the style sequences the
/// Canvas itself wrote.
fn lastRowCols(frame: []const u8) usize {
    const row = if (std.mem.findScalarLast(u8, frame, '\n')) |at| frame[at + 1 ..] else frame;
    var cols: usize = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < row.len) {
        if (row[i] != 0x1b) {
            i += 1;
            continue;
        }
        cols += tui.textWidth(row[start..i]);
        if (afterLink(row, i)) |end| {
            i = end;
            start = end;
            continue;
        }
        i += 1;
        if (i < row.len and row[i] == '[') {
            i += 1;
            while (i < row.len and (row[i] < 0x40 or row[i] > 0x7e)) i += 1;
            if (i < row.len) i += 1;
        }
        start = i;
    }
    return cols + tui.textWidth(row[start..]);
}

/// Splits a settled tool detail into wrapped lines of at most `room` cells,
/// preferring ` · ` job boundaries and falling back to spaces. Reserves
/// `suffix_w` cells on the last line when possible so suffixes don't clip it.
/// A newline is a hard boundary first, because `drawPreview` stops at one:
/// wrapping across it would hand each row a chunk whose tail the row then
/// silently dropped, which is how a heredoc turned into loose fragments.
/// The last row keeps whatever's left, newlines included, so the drawing
/// side can say with an ellipsis that more followed.
fn wrapActivityDetail(detail: []const u8, room: usize, suffix_w: usize, out: [][]const u8) usize {
    if (detail.len == 0 or room == 0 or out.len == 0) return 0;
    var count: usize = 0;
    var rest = std.mem.trim(u8, detail, " \t\r\n");
    while (rest.len > 0 and count < out.len) {
        rest = std.mem.trimStart(u8, rest, " \t\r\n");
        if (rest.len == 0) break;
        if (count + 1 == out.len) {
            out[count] = rest;
            count += 1;
            break;
        }
        const end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        const physical = std.mem.trimEnd(u8, rest[0..end], " \t\r");
        const more = end < rest.len;
        const last_room = if (!more and suffix_w > 0 and room > suffix_w + 4) room - suffix_w else room;
        if (tui.textWidth(physical) <= last_room) {
            out[count] = physical;
            count += 1;
            rest = if (more) rest[end + 1 ..] else "";
            continue;
        }
        var cut: usize = 0;
        var sep_cut: ?usize = null;
        var space_cut: ?usize = null;
        var width: usize = 0;
        var i: usize = 0;
        while (i < physical.len) {
            if (i > 0 and std.mem.startsWith(u8, physical[i..], " · ")) {
                const sep_w = tui.textWidth(" · ");
                if (width <= room) sep_cut = i;
                if (width + sep_w > room) break;
            }
            const cp_len = std.unicode.utf8ByteSequenceLength(physical[i]) catch 1;
            const step = @min(cp_len, physical.len - i);
            const ch_w = tui.textWidth(physical[i .. i + step]);
            if (width + ch_w > room) break;
            if (physical[i] == ' ') space_cut = i;
            width += ch_w;
            i += step;
            cut = i;
        }
        const split = sep_cut orelse space_cut orelse @max(cut, 1);
        out[count] = std.mem.trimEnd(u8, physical[0..split], " ");
        count += 1;
        rest = if (sep_cut != null and split == sep_cut.? and std.mem.startsWith(u8, rest[split..], " · "))
            rest[split + " · ".len ..]
        else
            rest[split..];
    }
    return count;
}

/// Output without its terminal escapes, in place. Drawing drops only the
/// escape byte, which would leave `[31m` behind as text.
fn withoutEscapes(text: []u8) []u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != 0x1b) {
            text[n] = text[i];
            n += 1;
            i += 1;
            continue;
        }
        i += 1;
        if (i == text.len) break;
        switch (text[i]) {
            '[' => {
                i += 1;
                while (i < text.len and text[i] >= 0x20 and text[i] < 0x40) i += 1;
                if (i < text.len and text[i] >= 0x40 and text[i] <= 0x7e) i += 1;
            },
            // A title or link runs to BEL or ST. One left open ends with
            // its line, so it can't swallow the rest of the output.
            ']', 'P', '_', '^', 'X' => {
                while (i < text.len and text[i] != 0x07 and text[i] != 0x1b and text[i] != '\n') i += 1;
                if (i < text.len and text[i] == 0x07) i += 1 else if (i + 1 < text.len and text[i] == 0x1b and text[i + 1] == '\\') i += 2;
            },
            else => {
                while (i < text.len and text[i] >= 0x20 and text[i] < 0x30) i += 1;
                if (i < text.len and text[i] >= 0x30 and text[i] <= 0x7e) i += 1;
            },
        }
    }
    return text[0..n];
}

/// One line of an activity's detail. Tokens come from the whole detail, so
/// a wrapped line doesn't take its first word for a command.
fn drawDetail(view: tui.View, entry: *const Activity, detail: []const u8, line: []const u8) !usize {
    const first = line[0 .. std.mem.findScalar(u8, line, '\n') orelse line.len];
    var used = try tui.drawPreview(view, line, .{});
    const shown = if (tui.textWidth(first) > view.cols) used -| 1 else used;
    // A row that stops at a newline still has the rest behind it, and
    // saying so beats looking like the whole command.
    if (first.len < line.len and view.cols > 0 and tui.textWidth(first) <= view.cols) {
        const at = @min(used, view.cols - 1);
        _ = try view.text(at, 0, "…", dim_style);
        used = @max(used, at + 1);
    }
    const name = std.mem.trim(u8, entry.name.items, " \t\r\n");
    // Only shell tools lead with a command; file tools name paths and
    // everything else is writing.
    const lang: tui.highlight.Lang = if (entry.kind == .tool and (name.len == 0 or isShellLabel(name)))
        .action
    else if (entry.kind == .tool and isFileLabel(name))
        .path
    else
        .prose;
    const from = @intFromPtr(line.ptr) - @intFromPtr(detail.ptr);
    var tokens: tui.highlight.Tokens = .{ .text = detail, .lang = lang };
    var x: usize = 0;
    while (tokens.next()) |token| {
        const start = @max(tokens.i - token.text.len, from);
        const end = @min(tokens.i, from + line.len);
        if (start >= end) continue;
        if (x >= shown) break;
        const width = tui.textWidth(detail[start..end]);
        view.paint(x, 0, @min(width, shown - x), token.style);
        x += width;
    }
    return used;
}

/// Whether a script's row has a read, search or listing to label.
fn isLooking(entry: *const Activity, detail: []const u8) bool {
    if (entry.kind != .tool or !std.mem.eql(u8, std.mem.trim(u8, entry.name.items, " \t\r\n"), "Execute")) return false;
    var it: actions.Iterator = .{ .text = detail };
    while (it.next()) |item| if (actions.look(item) != null) return true;
    return false;
}

/// A script that does nothing but look, in one line.
const Glance = struct {
    first: actions.Look,
    others: usize = 0,

    fn of(detail: []const u8) ?Glance {
        var it: actions.Iterator = .{ .text = detail };
        var glance: Glance = .{ .first = actions.look(it.next() orelse return null) orelse return null };
        while (it.next()) |item| {
            if (actions.isCount(item)) {
                glance.others += std.fmt.parseInt(usize, item[1 .. item.len - " more".len], 10) catch return null;
            } else if (actions.look(item) != null) glance.others += 1 else return null;
        }
        return glance;
    }
};

/// One line of a settled script row that has something to look at.
const ActionLine = struct {
    /// Only on the first line of its section.
    label: []const u8 = "",
    /// Always a slice of the row's detail, so highlighting keeps its place.
    text: []const u8 = "",
    note: []const u8 = "",
    /// What a web search looked for, on the last line of its action.
    query: []const u8 = "",
    report: ?*const WebReport = null,

    fn gap(line: ActionLine) []const u8 {
        if (line.text.len == 0 or line.note.len == 0) return "";
        return if (line.note[0] == '+') actions.separator else "  ";
    }
};

/// What one `m.web_search` found. The line comes over a pipe the script can
/// write to, so nothing in it is trusted to be well formed.
const WebReport = struct {
    total: usize,
    query: []const u8,
    /// Titles and URLs, alternating.
    sources: []const u8,
    claimed: bool = false,

    fn parse(line: []const u8) ?WebReport {
        var fields = std.mem.splitScalar(u8, line, '\t');
        const total = std.fmt.parseInt(u16, fields.first(), 10) catch return null;
        const query = fields.next() orelse return null;
        if (query.len == 0) return null;
        return .{ .total = total, .query = query, .sources = fields.rest() };
    }

    fn all(text: []const u8, out: *[16]WebReport) []WebReport {
        var n: usize = 0;
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (n == out.len) break;
            out[n] = parse(line) orelse continue;
            n += 1;
        }
        return out[0..n];
    }

    /// The report for the query a row shows, which may be clipped.
    fn claim(reports: []WebReport, query: []const u8) ?*const WebReport {
        if (query.len == 0) return null;
        for (reports) |*report| {
            if (report.claimed) continue;
            const same = if (std.mem.cutSuffix(u8, query, "…")) |start| std.mem.startsWith(u8, report.query, start) else std.mem.eql(u8, report.query, query);
            if (!same) continue;
            report.claimed = true;
            return report;
        }
        return null;
    }

    const Source = struct { title: []const u8, url: []const u8, site: []const u8 };
    const Sources = struct {
        fields: std.mem.SplitIterator(u8, .scalar),

        fn next(it: *Sources) ?Source {
            while (it.fields.next()) |title| {
                const url = it.fields.next() orelse return null;
                const rest = std.mem.cutPrefix(u8, url, "https://") orelse std.mem.cutPrefix(u8, url, "http://") orelse continue;
                for (url) |c| {
                    if (c <= ' ' or c == 0x7f) break;
                } else {
                    const host = rest[0 .. std.mem.findAny(u8, rest, "/?#") orelse rest.len];
                    if (host.len == 0) continue;
                    const bare = title.len == 0 or std.mem.eql(u8, title, url);
                    return .{ .title = if (bare) rest else title, .url = url, .site = std.mem.cutPrefix(u8, host, "www.") orelse host };
                }
            }
            return null;
        }
    };

    fn iterator(r: WebReport) Sources {
        return .{ .fields = std.mem.splitScalar(u8, r.sources, '\t') };
    }

    fn listed(r: WebReport, limit: usize) usize {
        var it = r.iterator();
        var n: usize = 0;
        while (n < limit and it.next() != null) n += 1;
        return n;
    }

    fn rows(r: WebReport, limit: usize) usize {
        const n = r.listed(limit);
        return n + @intFromBool(n > 0 and r.total > n);
    }

    fn drawCount(r: *const WebReport, place: tui.View, used: usize, edge: usize, buf: *[32]u8) !void {
        const count = if (r.total == 0) "no sources" else std.fmt.bufPrint(buf, "{d} source{s}", .{ r.total, if (r.total == 1) "" else "s" }) catch unreachable;
        if (used + 2 + count.len <= place.cols) try drawNote(place, 0, used, edge, count);
    }

    /// A title to a line with its site beside it. Returns the next row.
    fn draw(r: *const WebReport, view: tui.View, left: usize, top: usize, limit: usize) !usize {
        const x = left + 2;
        const room = view.cols - x;
        const n = r.listed(limit);
        var it = r.iterator();
        var row = top;
        while (row - top < n) : (row += 1) {
            const source = it.next().?;
            const site_width = tui.textWidth(source.site);
            const beside = room >= site_width + 2 + 16;
            const used = try tui.drawPreview(view.sub(x, row, if (beside) room - site_width - 2 else room, 1), source.title, .{ .fg = .cyan, .link_url = source.url });
            if (beside) _ = try view.text(x + used + 2, row, source.site, dim_style);
        }
        if (n > 0 and r.total > n) {
            var buf: [32]u8 = undefined;
            _ = try view.text(x, row, std.fmt.bufPrint(&buf, "+{d} more", .{r.total - n}) catch unreachable, dim_style);
            row += 1;
        }
        return row;
    }
};

/// Splits a script's summary into Read, Search, Web and List sections with an
/// action to a line. Everything else wraps together under Execute.
fn actionLines(detail: []const u8, room: usize, out: *[16]ActionLine) []ActionLine {
    var n: usize = 0;
    var section: []const u8 = "";
    var it: actions.Iterator = .{ .text = detail };
    while (n < out.len) {
        const start = it.at;
        const item = it.next() orelse break;
        var label: []const u8 = "Execute";
        var text = item;
        var note: []const u8 = "";
        var query: []const u8 = "";
        if (actions.look(item)) |found| {
            label = found.kind.label();
            if (found.kind == .web) query = std.mem.trim(u8, found.text, "\"");
            text = found.text;
            if (std.mem.endsWith(u8, text, ")")) if (std.mem.findLast(u8, text, " (")) |at| {
                note = text[at + 2 .. text.len - 1];
                text = text[0..at];
            };
        } else if (n > 0 and actions.isCount(item)) {
            const line = &out[n - 1];
            const used = tui.textWidth(line.text) + tui.textWidth(line.gap()) + tui.textWidth(line.note);
            // The count shares the last line when it fits there.
            if (line.note.len == 0 and used + tui.textWidth(actions.separator) + item.len <= room) {
                line.note = item;
            } else {
                out[n] = .{ .note = item };
                n += 1;
            }
            continue;
        } else {
            while (true) {
                const before = it.at;
                const next = it.next() orelse break;
                if (actions.look(next) != null) {
                    it.at = before;
                    break;
                }
                text = detail[start .. @intFromPtr(next.ptr) - @intFromPtr(detail.ptr) + next.len];
            }
        }
        const first = n;
        var wrapped: [16][]const u8 = undefined;
        for (wrapped[0..wrapActivityDetail(text, room, 0, wrapped[0 .. out.len - n])]) |line| {
            out[n] = .{ .text = line };
            n += 1;
        }
        if (n > first and !std.mem.eql(u8, section, label)) out[first].label = label;
        section = label;
        if (n > first) out[n - 1].query = query;
        if (note.len > 0 and n > first) {
            if (tui.textWidth(out[n - 1].text) + 2 + tui.textWidth(note) <= room) {
                out[n - 1].note = note;
            } else if (n < out.len) {
                out[n] = .{ .note = note };
                n += 1;
            }
        }
    }
    return out[0..n];
}

/// Formats a right-aligned line number and trailing space in `width + 1` bytes.
fn formatLineNumber(buf: []u8, num: u64, width: usize) []const u8 {
    var digits_buf: [24]u8 = undefined;
    const digits = std.fmt.bufPrint(&digits_buf, "{d}", .{num}) catch unreachable;
    const pad = width -| digits.len;
    const total = @min(buf.len, pad + digits.len + 1);
    @memset(buf[0..@min(pad, total)], ' ');
    if (pad < total) {
        const copy = @min(digits.len, total - pad);
        @memcpy(buf[pad .. pad + copy], digits[0..copy]);
        if (pad + copy < total) buf[pad + copy] = ' ';
    }
    return buf[0..total];
}

/// Shortens or drops a `📬 SENDER > summary` prefix according to `sender_max`
/// while leaving the raw line untouched in the journal for wider redraws.
fn formatMailRow(buf: []u8, line: []const u8, sender_max: usize) []const u8 {
    if (sender_max == std.math.maxInt(usize)) return line;
    const sep = std.mem.find(u8, line, " > ") orelse return line;
    const sender = line[0..sep];
    const body = line[sep + 3 ..];
    if (sender_max == 0) return body;
    if (tui.textWidth(sender) <= sender_max) return line;
    var w = Writer.fixed(buf);
    var kept: usize = 0;
    var i: usize = 0;
    const budget = sender_max -| 1;
    while (i < sender.len) {
        const cp_len = std.unicode.utf8ByteSequenceLength(sender[i]) catch 1;
        const step = @min(cp_len, sender.len - i);
        const ch_w = tui.textWidth(sender[i .. i + step]);
        if (kept + ch_w > budget) break;
        w.writeAll(sender[i .. i + step]) catch return line;
        kept += ch_w;
        i += step;
    }
    w.writeAll("… > ") catch return line;
    w.writeAll(body) catch return w.buffered();
    return w.buffered();
}

/// One compact settled row for scripts on narrow panes: shows the first action
/// (reusing `Glance` when look-only) plus `+N more` and right-aligned `took`.
fn drawCompactActivity(view: tui.View, cols: usize, row: usize, entry: *const Activity, icon: []const u8, style: tui.Style, verb_style: tui.Style, detail: []const u8, took: []const u8) Writer.Error!void {
    const x = Gutter.marker(cols, entry.depth);
    _ = view.text(x, row, icon, style) catch return error.WriteFailed;
    var cursor = x + Gutter.step;
    if (cursor >= cols) return;
    const raw = std.mem.trim(u8, entry.name.items, " \t\r\n");
    const glance = Glance.of(detail);
    var it: actions.Iterator = .{ .text = detail };
    const first_item = it.next() orelse detail;
    var others: usize = if (glance) |g| g.others else 0;
    if (glance == null) while (it.next()) |item| {
        if (actions.isCount(item)) {
            others += std.fmt.parseInt(usize, item[1 .. item.len - " more".len], 10) catch 1;
        } else others += 1;
    };
    const label = if (glance) |g| g.first.kind.label() else raw;
    const text = if (glance) |g| g.first.text else first_item;
    const name_room = @min(nameRoom(entry, cols), cols - cursor);
    cursor += tui.drawPreview(view.sub(cursor, row, name_room, 1), label, verb_style) catch return error.WriteFailed;
    if (cursor >= cols) return;
    cursor += 1;
    var more_buf: [24]u8 = undefined;
    const more = if (others > 0) std.fmt.bufPrint(&more_buf, " · +{d} more", .{others}) catch "" else "";
    const reserve_took = if (took.len > 0 and cols >= cursor + took.len + 12) took.len + 2 else 0;
    const room = (cols - reserve_took) -| cursor;
    if (room > 0) {
        const more_w = if (more.len > 0 and room > tui.textWidth(more) + 6) tui.textWidth(more) else 0;
        const used = drawDetail(view.sub(cursor, row, room - more_w, 1), entry, detail, text) catch return error.WriteFailed;
        cursor += used;
        if (more_w > 0) cursor += view.text(cursor, row, more, dim_style) catch return error.WriteFailed;
    }
    if (reserve_took > 0) drawNote(view, row, cursor, noteEdge(cols), took) catch return error.WriteFailed;
}

/// One activity row that fits in cells however long or hostile the
/// model's tool name and summary are, with the suffix kept when there's
/// room for it to mean anything.
fn drawActivity(view: tui.View, cols: usize, row: usize, entry: *const Activity, icon: []const u8, style: tui.Style, verb_style: tui.Style, suffix: []const u8, running: bool) Writer.Error!void {
    const layout = tui.responsive.Layout.of(cols);
    const x = Gutter.marker(cols, entry.depth);
    _ = view.text(x, row, icon, style) catch return error.WriteFailed;
    var cursor = x + Gutter.step;
    if (cursor >= cols) return;
    const raw = std.mem.trim(u8, entry.name.items, " \t\r\n");
    const classified = std.mem.trim(u8, entry.classification.items, " \t\r\n");
    const whole = if (classified.len > 0) classified else std.mem.trim(u8, entry.detail.items, " \t\r\n");
    // A live row has one line, so it names the first thing looked at and
    // counts the rest until the settled row lists them.
    const glance: ?Glance = if (classified.len == 0 and isShellLabel(raw)) Glance.of(whole) else null;
    const name = if (glance) |g| (if (running) g.first.kind.running() else g.first.kind.label()) else if (running and std.mem.eql(u8, raw, "Execute")) "Running" else raw;
    // The command is the news and the tool name is furniture, so the
    // emphasis follows the detail.
    const name_room = @min(nameRoom(entry, cols), cols - cursor);
    const role_at = if (entry.kind == .agent) std.mem.findScalar(u8, name, '(') orelse name.len else name.len;
    if (entry.kind == .agent and !layout.subagent_chrome and role_at < name.len) {
        const role = std.mem.trim(u8, name[role_at..], "()");
        cursor += tui.drawPreview(view.sub(cursor, row, name_room, 1), role, roleStyle(role)) catch return error.WriteFailed;
    } else {
        cursor += tui.drawPreview(view.sub(cursor, row, name_room, 1), name[0..role_at], verb_style) catch return error.WriteFailed;
        if (role_at < name.len and name_room > role_at)
            cursor += tui.drawPreview(view.sub(cursor, row, name_room - role_at, 1), name[role_at..], roleStyle(std.mem.trim(u8, name[role_at..], "()"))) catch return error.WriteFailed;
    }
    const detail = if (glance) |g| g.first.text else whole;
    if (entry.kind == .agent) {
        const room = (cols - cursor) -| tui.textWidth(suffix);
        cursor += drawModel(view.sub(cursor, row, room, 1), entry, layout.subagent_chrome) catch return error.WriteFailed;
        if (running and entry.step.items.len > 0 and cols > cursor + 6) {
            cursor += view.text(cursor, row, " · ", dim_style) catch return error.WriteFailed;
            _ = tui.drawPreview(view.sub(cursor, row, cols - cursor, 1), entry.step.items, dim_style) catch return error.WriteFailed;
        } else _ = view.text(cursor, row, suffix, dim_style) catch return error.WriteFailed;
        if (layout.show_subagent_detail)
            _ = drawDetail(view.sub(x + Gutter.step, row + 1, view.cols, 1), entry, detail, detail) catch return error.WriteFailed;
        return;
    }
    if (detail.len > 0 and cols > cursor + 2) {
        cursor += 2;
        const suffix_width = tui.textWidth(suffix);
        const room = cols - cursor;
        if (running and entry.step.items.len > 0 and room >= 24) {
            const width = @min(tui.textWidth(detail), room / 2);
            _ = drawDetail(view.sub(cursor, row, width, 1), entry, whole, detail) catch return error.WriteFailed;
            _ = view.text(cursor + width, row, " · ", dim_style) catch return error.WriteFailed;
            _ = tui.drawPreview(view.sub(cursor + width + 3, row, room - width - 3, 1), entry.step.items, dim_style) catch return error.WriteFailed;
        } else if (suffix.len > 0 and room > suffix_width + 4) {
            cursor += drawDetail(view.sub(cursor, row, room - suffix_width, 1), entry, whole, detail) catch return error.WriteFailed;
            _ = view.text(cursor, row, suffix, dim_style) catch return error.WriteFailed;
        } else {
            cursor += drawDetail(view.sub(cursor, row, room, 1), entry, whole, detail) catch return error.WriteFailed;
            if (glance) |g| if (g.others > 0) {
                var buf: [32]u8 = undefined;
                const count = std.fmt.bufPrint(&buf, " · +{d} more", .{g.others}) catch unreachable;
                if (cursor + tui.textWidth(count) <= cols) _ = view.text(cursor, row, count, dim_style) catch return error.WriteFailed;
            };
        }
    } else if (suffix.len > 0 and cursor < cols) {
        _ = view.text(cursor, row, suffix, dim_style) catch return error.WriteFailed;
    }
}

const FailureSpans = struct {
    buf: [64]tui.Span = undefined,
    len: usize = 0,
    hanging: usize = 0,

    fn slice(self: *const FailureSpans) []const tui.Span {
        return self.buf[0..self.len];
    }
    fn options(self: *const FailureSpans) tui.TextOptions {
        return .{ .wrap = .words, .hanging = self.hanging };
    }
};

/// A failure's line with its locations and severities coloured.
fn failureSpans(line: []const u8, elided: bool) FailureSpans {
    var spans: FailureSpans = .{};
    if (elided) {
        spans.buf[0] = .{ .text = "… ", .style = dim_style };
        spans.len = 1;
        spans.hanging = 2;
    }
    const first = spans.len;
    var tokens: tui.highlight.Tokens = .{ .text = line, .lang = .trace };
    while (tokens.next()) |token| {
        const start = tokens.i - token.text.len;
        if (spans.len > first and std.meta.eql(spans.buf[spans.len - 1].style, token.style)) {
            const last = &spans.buf[spans.len - 1];
            last.text = line[start - last.text.len .. tokens.i];
        } else if (spans.len + 1 == spans.buf.len) {
            // A line this busy ends plain rather than short.
            spans.buf[spans.len] = .{ .text = line[start..] };
            spans.len += 1;
            break;
        } else {
            spans.buf[spans.len] = .{ .text = token.text, .style = token.style };
            spans.len += 1;
        }
    }
    return spans;
}

test "failure lines keep every byte, however many colours they need" {
    const testing = std.testing;
    const busy = comptime blk: {
        var text: []const u8 = "";
        for (0..40) |_| text = text ++ "a.zig:1: error: 'x' ";
        break :blk text;
    };
    for ([_][]const u8{ busy, "error: \x1b[31mred\x1b[0m", "plain" }) |line| {
        for ([_]bool{ false, true }) |elided| {
            const spans = failureSpans(line, elided);
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(testing.allocator);
            for (spans.slice()[@intFromBool(elided)..]) |span| try text.appendSlice(testing.allocator, span.text);
            try testing.expectEqualStrings(line, text.items);
        }
    }
}

fn emitBufferedTurn(o: *Output) Writer.Error!void {
    const w = o.out;
    try w.writeAll("{\"type\":\"turn\"");
    try json.field(w, "text", o.answer.items);
    if (o.buffered_model.len > 0) try json.field(w, "model", o.buffered_model);
    if (o.buffered_input) |v| try w.print(",\"input\":{d}", .{v});
    if (o.buffered_output) |v| try w.print(",\"output\":{d}", .{v});
    if (o.buffered_total) |v| try w.print(",\"total\":{d}", .{v});
    try w.writeAll("}\n");
}

fn emitJson(w: *Writer, event: Event, provider_status: ?u16) Writer.Error!void {
    try w.print("{{\"type\":\"{t}\"", .{event});
    switch (event) {
        .text, .reasoning => |t| try json.field(w, "text", t),
        .tool_start => |t| {
            try json.field(w, "id", t.id);
            try json.field(w, "name", t.name);
            try json.field(w, "arguments", t.arguments);
            try json.field(w, "display", t.display);
        },
        .tool_end => |t| {
            try json.field(w, "id", t.id);
            try json.field(w, "name", t.name);
            try w.print(",\"ok\":{}", .{t.ok});
            try json.field(w, "output", t.output);
        },
        .agent_start => |t| {
            try w.print(",\"depth\":{d}", .{t.depth});
            try json.field(w, "label", t.label);
        },
        .agent_end => |t| {
            try w.print(",\"depth\":{d},\"ok\":{},\"elapsed_ms\":{d}", .{ t.depth, t.ok, t.elapsed_ms });
            try json.field(w, "label", t.label);
        },
        .usage => |u| {
            try json.field(w, "model", u.model);
            if (u.input) |v| try w.print(",\"input\":{d}", .{v});
            if (u.output) |v| try w.print(",\"output\":{d}", .{v});
            if (u.total) |v| try w.print(",\"total\":{d}", .{v});
        },
        .plan => |p| {
            try w.print(",\"revision\":{d}", .{p.revision});
            try json.field(w, "goal", p.plan.goal);
            try json.field(w, "approach", p.plan.approach);
            try w.writeAll(",\"steps\":[");
            for (p.plan.items(), 0..) |step, i| {
                if (i > 0) try w.writeByte(',');
                try w.writeAll("{\"title\":");
                try json.string(w, step.title);
                if (step.detail.len > 0) try json.field(w, "detail", step.detail);
                try w.writeAll(",\"after\":[");
                var first = true;
                for (0..plan_mod.max_steps) |n| if (step.after & plan_mod.bit(n) != 0) {
                    try w.print("{s}{d}", .{ if (first) "" else ",", n + 1 });
                    first = false;
                };
                try w.writeByte(']');
                try w.writeByte('}');
            }
            try w.writeByte(']');
            try json.field(w, "verify", p.plan.verify);
            if (p.plan.risks.len > 0) try json.field(w, "risks", p.plan.risks);
        },
        .notice => |m| try json.field(w, "message", m),
        .@"error" => |m| {
            try json.field(w, "message", m);
            if (provider_status) |status| try w.print(",\"status\":{d}", .{status});
        },
        .done => {},
    }
    try w.writeAll("}\n");
}

fn indent(w: *Writer, depth: u8) Writer.Error!void {
    for (0..depth) |_| try w.writeAll("  ");
}

fn duration(w: *Writer, ms: u64) Writer.Error!void {
    if (ms < 1000) return w.print("{d}ms", .{ms});
    try w.print("{d}.{d}s", .{ ms / 1000, (ms % 1000) / 100 });
}

/// `LEXER_SPLIT > Token.kind is now Token.tag …` after the `📬` icon,
/// from the opening line senders are asked to lead with. No model
/// summarises anything here: that round trip would cost more than the row
/// is worth, and a message that doesn't lead with its point still opens
/// with something true. The ellipsis only says a body followed; a line
/// that's merely too long for the terminal gets its own when the row is
/// drawn.
fn mailLine(allocator: std.mem.Allocator, from: []const u8, text: []const u8) ![]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var summary: []const u8 = "";
    while (lines.next()) |raw| {
        summary = std.mem.trim(u8, raw, " \t\r");
        if (summary.len > 0) break;
    }
    const name = try inboxName(allocator, from);
    defer allocator.free(name);
    // Senders often sign the opening line too, and the row has already
    // said who it is: `STAGING_RELEASE > staging-release: your jars …`
    // spends its width saying one name twice.
    summary = withoutSender(withoutSender(summary, firstLine(from, 80)), name);
    if (summary.len == 0) return allocator.dupe(u8, name);
    var more = false;
    while (lines.next()) |raw| {
        if (std.mem.trim(u8, raw, " \t\r").len > 0) more = true;
    }
    // The ellipsis replaces the sentence's own period rather than joining it.
    const shown = if (more) std.mem.cutSuffix(u8, summary, ".") orelse summary else summary;
    return std.fmt.allocPrint(allocator, "{s} > {s}{s}", .{ name, shown, if (more) " …" else "" });
}

/// An agent's slug as the row's label: `staging-release` becomes
/// `STAGING_RELEASE`, which reads as a name at a glance in a way a
/// hyphenated word inside a sentence doesn't. Anything that isn't a
/// letter or a digit becomes a separator, so a name off the socket can't
/// smuggle punctuation into the label, and mail from a shell says so
/// instead of repeating the tag beside it.
fn inboxName(allocator: std.mem.Allocator, from: []const u8) ![]const u8 {
    if (std.mem.eql(u8, from, "cin inbox")) return allocator.dupe(u8, "SHELL");
    const raw = firstLine(from, 80);
    if (raw.len == 0) return allocator.dupe(u8, "AGENT");
    const out = try allocator.alloc(u8, raw.len);
    for (raw, out) |c, *shown|
        shown.* = if (std.ascii.isAlphanumeric(c)) std.ascii.toUpper(c) else '_';
    return out;
}

fn withoutSender(summary: []const u8, name: []const u8) []const u8 {
    if (name.len == 0 or summary.len <= name.len) return summary;
    if (!std.ascii.eqlIgnoreCase(summary[0..name.len], name)) return summary;
    const rest = std.mem.trimStart(u8, summary[name.len..], " \t");
    if (rest.len == 0 or (rest[0] != ':' and rest[0] != '>')) return summary;
    return std.mem.trim(u8, rest[1..], " \t");
}

fn firstLine(s: []const u8, max: usize) []const u8 {
    const line = s[0 .. std.mem.findScalar(u8, s, '\n') orelse s.len];
    if (line.len <= max) return line;
    var end = max;
    while (end > 0 and line[end] & 0xC0 == 0x80) end -= 1;
    return line[0..end];
}

/// The diagnostic before the runner's exit marker. The first line of a
/// parallel batch is usually useful output, not the reason it failed.
fn failureLine(s: []const u8, max: usize) []const u8 {
    var last: []const u8 = "";
    var previous: []const u8 = "";
    var lines = std.mem.splitScalar(u8, s, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        previous = last;
        last = line;
    }
    const marker = std.mem.startsWith(u8, last, "[exited ") or
        std.mem.startsWith(u8, last, "[timed out ") or
        std.mem.startsWith(u8, last, "[interrupted ");
    return firstLine(if (marker and previous.len != 0) previous else last, max);
}

/// Model and tool output must not be able to drive the terminal.
fn printable(w: *Writer, s: []const u8) Writer.Error!void {
    var start: usize = 0;
    for (s, 0..) |c, i| {
        // 0xC2 0x80..0x9F are the C1 controls in UTF-8.
        const control = (c < 0x20 and c != '\n' and c != '\t') or c == 0x7f or
            (c == 0xC2 and i + 1 < s.len and s[i + 1] < 0xA0);
        if (!control) continue;
        try w.writeAll(s[start..i]);
        start = i + 1;
    }
    try w.writeAll(s[start..]);
}

/// The rendered bytes with the renderer's own CSI sequences gone, so
/// tests read the transcript a user sees rather than pinning escapes.
/// Live rows and their committed copies both appear, in order.
fn plainText(rendered: []const u8, buf: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < rendered.len) {
        if (afterLink(rendered, i)) |end| {
            i = end;
            continue;
        }
        if (rendered[i] == 0x1b and i + 1 < rendered.len and rendered[i + 1] == '[') {
            i += 2;
            while (i < rendered.len and (rendered[i] < 0x40 or rendered[i] > 0x7e)) i += 1;
            if (i < rendered.len) i += 1;
            continue;
        }
        if (rendered[i] != '\r') {
            buf[n] = rendered[i];
            n += 1;
        }
        i += 1;
    }
    return buf[0..n];
}

/// What stands beside a task in progress. Scrollback gets the still one.
const RunningMark = struct {
    glyph: []const u8 = "▸",
    style: tui.Style = .{ .fg = .cyan, .bold = true },
    picture: ?*tui.Picture = null,
};

const PinnedAgent = struct {
    id: std.ArrayList(u8) = .empty,
    role: std.ArrayList(u8) = .empty,
    label: std.ArrayList(u8) = .empty,
    started: i64 = 0,

    fn deinit(p: *PinnedAgent, allocator: std.mem.Allocator) void {
        p.id.deinit(allocator);
        p.role.deinit(allocator);
        p.label.deinit(allocator);
    }
};

const AgentRow = struct {
    name: []const u8,
    detail: []const u8,
    step: []const u8 = "",
    model: []const u8 = "",
    started: i64 = 0,
    context: u64 = 0,
    logo: ?*const logos.Icon = null,
};

fn writeElapsedShort(w: *Writer, now: i64, start: i64) void {
    const seconds = @divTrunc(@max(0, now - start), 1000);
    if (seconds >= 60)
        w.print("{d}m {d:0>2}s", .{ @divTrunc(seconds, 60), @mod(seconds, 60) }) catch unreachable
    else
        w.print("{d}s", .{seconds}) catch unreachable;
}

fn formatAgentName(buf: []u8, raw_name: []const u8, compact: bool) []const u8 {
    const trimmed = std.mem.trim(u8, raw_name, " \t\r\n");
    if (trimmed.len == 0) return "Subagent";
    if (std.mem.eql(u8, trimmed, "subagent")) return "Subagent";
    if (compact) if (std.mem.cutPrefix(u8, trimmed, "Subagent (")) |rest| {
        return std.mem.trimEnd(u8, rest, ")");
    };
    const end = @min(trimmed.len, buf.len);
    @memcpy(buf[0..end], trimmed[0..end]);
    return buf[0..end];
}

fn drawAgentsPanel(view: tui.View, agents: []const AgentRow, rows: usize, mark: RunningMark, now: i64, turn_started: ?i64, window: ?u64) Writer.Error!void {
    if (rows == 0 or agents.len == 0) return;
    const cols = view.cols;
    const x: usize = Gutter.marker(cols, 0);
    const width = cols -| x;
    if (width == 0) return;
    if (rows == 1) {
        var cursor: usize = x;
        if (mark.picture) |p| {
            if (width >= Gutter.step) {
                p.drawHeld(view.sub(cursor, 0, Gutter.step, 1), .{ .cols = Gutter.step, .rows = 1 }) catch return error.WriteFailed;
                cursor += Gutter.step;
            }
        } else {
            _ = view.text(cursor, 0, mark.glyph, mark.style) catch return error.WriteFailed;
            cursor += Gutter.step;
        }
        if (cursor >= cols) return;
        var count_buf: [32]u8 = undefined;
        const hdr = if (agents.len == 1)
            "1 agent"
        else
            std.fmt.bufPrint(&count_buf, "{d} agents", .{agents.len}) catch unreachable;
        const used = tui.drawPreview(view.sub(cursor, 0, cols - cursor, 1), hdr, .{ .bold = true }) catch return error.WriteFailed;
        cursor += used;
        if (cols <= cursor + 4) return;
        cursor += view.text(cursor, 0, " · ", dim_style) catch return error.WriteFailed;
        if (agents.len == 1) {
            var name_buf: [80]u8 = undefined;
            const role = formatAgentName(&name_buf, agents[0].name, true);
            const sub = if (agents[0].step.len > 0) agents[0].step else agents[0].detail;
            const r_used = tui.drawPreview(view.sub(cursor, 0, cols - cursor, 1), role, roleStyle(role)) catch return error.WriteFailed;
            cursor += r_used;
            if (sub.len > 0 and cols > cursor + 4) {
                cursor += view.text(cursor, 0, " · ", dim_style) catch return error.WriteFailed;
                _ = tui.drawPreview(view.sub(cursor, 0, cols - cursor, 1), sub, dim_style) catch return error.WriteFailed;
            }
            return;
        }
        // Multiple agents: fit as many short labels as possible, then "+N".
        var shown: usize = 0;
        for (agents) |a| {
            const left = cols - cursor;
            const sep: []const u8 = if (shown == 0) "" else ", ";
            var name_buf: [80]u8 = undefined;
            const raw_label = if (!std.mem.eql(u8, a.name, "subagent") and !std.mem.eql(u8, a.name, "Subagent"))
                formatAgentName(&name_buf, a.name, true)
            else if (a.detail.len > 0)
                a.detail
            else
                "Subagent";
            const rem = agents.len - shown - 1;
            var more_buf: [12]u8 = undefined;
            const tail = if (rem > 0) std.fmt.bufPrint(&more_buf, " +{d}", .{rem}) catch unreachable else "";
            const need_min = sep.len + @min(tui.textWidth(raw_label), 6) + tail.len;
            if (left < need_min) break;
            const room_for_label = left - sep.len - tail.len;
            if (sep.len > 0) cursor += view.text(cursor, 0, sep, dim_style) catch return error.WriteFailed;
            const took = tui.drawPreview(view.sub(cursor, 0, @min(room_for_label, 18), 1), raw_label, dim_style) catch return error.WriteFailed;
            cursor += took;
            shown += 1;
            if (shown < agents.len and cols - cursor <= 5) break;
        }
        if (shown < agents.len and cols > cursor + 2) {
            var more_buf: [12]u8 = undefined;
            const tail = std.fmt.bufPrint(&more_buf, " +{d}", .{agents.len - shown}) catch unreachable;
            if (cols - cursor >= tail.len) _ = view.text(cursor, 0, tail, dim_style) catch return error.WriteFailed;
        }
        return;
    }

    const body = @min(rows - 1, agents.len);
    const hidden = agents.len - body;
    var hdr_buf: [96]u8 = undefined;
    var hw = Writer.fixed(&hdr_buf);
    hw.print("Agents · {d} running", .{agents.len}) catch unreachable;
    if (hidden > 0) hw.print(" · +{d} more", .{hidden}) catch unreachable;
    _ = tui.drawPreview(view.sub(x, 0, width, 1), hw.buffered(), dim_style) catch return error.WriteFailed;
    if (turn_started) |ts| if (cols >= 40) {
        var tbuf: [32]u8 = undefined;
        var tw = Writer.fixed(&tbuf);
        writeElapsedShort(&tw, now, ts);
        const t = tw.buffered();
        const tx = cols -| tui.textWidth(t);
        if (tx > x + tui.textWidth(hw.buffered()) + 2)
            _ = view.text(tx, 0, t, dim_style) catch return error.WriteFailed;
    };

    for (agents[0..body], 0..) |a, i| {
        const row = i + 1;
        var right = cols;
        if (cols >= 36) {
            var mbuf: [96]u8 = undefined;
            var mw = Writer.fixed(&mbuf);
            if (a.context > 0 and cols >= 54) {
                writeContext(&mw, a.context, window) catch unreachable;
                mw.writeAll(" · ") catch unreachable;
            }
            writeElapsedShort(&mw, now, a.started);
            const mtext = mw.buffered();
            const mx = cols -| tui.textWidth(mtext);
            if (mx >= x + 20) {
                _ = view.text(mx, row, mtext, dim_style) catch return error.WriteFailed;
                right = mx - 2;
            }
        }
        var cursor = x;
        if (mark.picture) |p| {
            if (right >= cursor + Gutter.step) p.drawHeld(view.sub(cursor, row, Gutter.step, 1), .{ .cols = Gutter.step, .rows = 1 }) catch return error.WriteFailed;
        } else {
            _ = view.text(cursor, row, mark.glyph, mark.style) catch return error.WriteFailed;
        }
        cursor += Gutter.step;
        if (cursor >= right) continue;
        var name_buf: [80]u8 = undefined;
        const name = formatAgentName(&name_buf, a.name, false);
        const role_at = std.mem.findScalar(u8, name, '(') orelse name.len;
        const name_room = @min(tui.textWidth(name), right - cursor);
        if (role_at < name.len) {
            cursor += tui.drawPreview(view.sub(cursor, row, name_room, 1), name[0..role_at], tool_style) catch return error.WriteFailed;
            if (right > cursor)
                cursor += tui.drawPreview(view.sub(cursor, row, right - cursor, 1), name[role_at..], roleStyle(std.mem.trim(u8, name[role_at..], "()"))) catch return error.WriteFailed;
        } else {
            const styled = if (std.mem.eql(u8, name, "Subagent")) tool_style else roleStyle(name);
            cursor += tui.drawPreview(view.sub(cursor, row, name_room, 1), name, styled) catch return error.WriteFailed;
        }
        if (a.model.len > 0 and right > cursor + 4) {
            cursor += view.text(cursor, row, "  ", dim_style) catch return error.WriteFailed;
            cursor += tui.drawPreview(view.sub(cursor, row, @min(tui.textWidth(a.model), right - cursor), 1), a.model, dim_style) catch return error.WriteFailed;
        }
        if (a.detail.len > 0 and right > cursor + 4) {
            cursor += view.text(cursor, row, "  ", dim_style) catch return error.WriteFailed;
            const detail_room = if (a.step.len > 0) @min(tui.textWidth(a.detail), (right - cursor) / 2) else right - cursor;
            cursor += tui.drawPreview(view.sub(cursor, row, detail_room, 1), a.detail, .{}) catch return error.WriteFailed;
        }
        if (a.step.len > 0 and right > cursor + 5) {
            cursor += view.text(cursor, row, " · ", dim_style) catch return error.WriteFailed;
            _ = tui.drawPreview(view.sub(cursor, row, right - cursor, 1), a.step, dim_style) catch return error.WriteFailed;
        }
    }
}

const TodoMarks = struct {
    items: [max_todos]RunningMark = @splat(.{}),
    completed: ?*tui.Picture = null,
};

fn drawTodoPanel(view: tui.View, list: *const TodoList, rows: usize, marks: TodoMarks) Writer.Error!void {
    if (rows == 0 or list.count == 0) return;
    const cols = view.cols;
    const x: usize = Gutter.marker(cols, 0);
    const width = cols -| x;
    if (width == 0) return;
    var hdr_buf: [64]u8 = undefined;
    if (rows == 1) {
        if (list.done) {
            const label = std.fmt.bufPrint(&hdr_buf, "{d} {s}", .{ list.count, if (list.count == 1) "task" else "tasks" }) catch unreachable;
            if (marks.completed != null and width >= Gutter.step) {
                marks.completed.?.drawHeld(view.sub(x, 0, Gutter.step, 1), .{ .cols = Gutter.step, .rows = 1 }) catch return error.WriteFailed;
            } else _ = view.text(x, 0, "✓", .{ .fg = .green }) catch return error.WriteFailed;
            if (width > Gutter.step) _ = tui.drawPreview(view.sub(x + Gutter.step, 0, width - Gutter.step, 1), label, dim_style) catch return error.WriteFailed;
            return;
        }
        const hdr = std.fmt.bufPrint(&hdr_buf, "Tasks {d}/{d}", .{ list.doneCount(), list.count }) catch unreachable;
        const used = tui.drawPreview(view.sub(x, 0, width, 1), hdr, dim_style) catch return error.WriteFailed;
        if (width > used + 3) {
            _ = view.text(x + used, 0, " · ", dim_style) catch return error.WriteFailed;
            const more = @popCount(list.active) -| 1;
            var more_buf: [8]u8 = undefined;
            const tail = if (more > 0) std.fmt.bufPrint(&more_buf, " +{d}", .{more}) catch unreachable else "";
            const room = width - used - 3;
            const named = tui.drawPreview(view.sub(x + used + 3, 0, @max(1, room -| tail.len), 1), list.items[list.focus()].slice(), .{}) catch return error.WriteFailed;
            if (more > 0 and room > named + tail.len) _ = view.text(x + used + 3 + named, 0, tail, dim_style) catch return error.WriteFailed;
        }
        return;
    }
    const running: usize = @popCount(list.active);
    var hdr = Writer.fixed(&hdr_buf);
    hdr.print("Tasks {d}/{d}", .{ list.doneCount(), list.count }) catch unreachable;
    if (running > 1) hdr.print(" · {d} running", .{running}) catch unreachable;
    _ = tui.drawPreview(view.sub(x, 0, width, 1), hdr.buffered(), dim_style) catch return error.WriteFailed;
    // What waits for what stays out of the panel: it's there to show what
    // is being worked on, so running tasks get the rows first when the
    // list doesn't fit, then whatever surrounds the current one.
    const body = @min(rows - 1, list.count);
    const start = @min(list.focus() -| body / 2, list.count - body);
    var picked: u16 = 0;
    var left = body;
    for (0..list.count) |i| if (left > 0 and list.state(i) == .active) {
        picked |= plan_mod.bit(i);
        left -= 1;
    };
    for (start..start + body) |i| if (left > 0 and picked & plan_mod.bit(i) == 0) {
        picked |= plan_mod.bit(i);
        left -= 1;
    };
    var row: usize = 0;
    for (0..list.count) |i| {
        if (picked & plan_mod.bit(i) == 0) continue;
        row += 1;
        const mark = marks.items[i];
        const glyph, const gstyle: tui.Style, const tstyle: tui.Style = switch (list.state(i)) {
            .done => .{ "✓", .{ .fg = .green }, dim_style },
            .active => .{ mark.glyph, mark.style, .{ .bold = true } },
            .ready, .waiting => .{ "·", dim_style, dim_style },
        };
        const picture = if (list.state(i) == .active and width >= Gutter.step) mark.picture else null;
        if (picture) |p|
            p.drawHeld(view.sub(x, row, Gutter.step, 1), .{ .cols = Gutter.step, .rows = 1 }) catch return error.WriteFailed
        else
            _ = view.text(x, row, glyph, gstyle) catch return error.WriteFailed;
        if (width <= Gutter.step) continue;
        _ = tui.drawPreview(view.sub(x + Gutter.step, row, width - Gutter.step, 1), list.items[i].slice(), tstyle) catch return error.WriteFailed;
    }
}

/// Strip ANSI escapes, control bytes, invalid UTF-8, and common leading
/// list markers (`- `, `* `, `• `, `1. `, `[ ] `) from script-supplied task
/// labels so fd 3 updates stay readable and can never steer the terminal.
fn sanitizeTodoLabel(dst: []u8, raw: []const u8) usize {
    const trimmed = stripTodoPrefix(std.mem.trim(u8, raw, " \t\r\n"));
    var i: usize = 0;
    var out: usize = 0;
    var pending_space = false;
    while (i < trimmed.len) {
        const c = trimmed[i];
        if (c == 0x1b) {
            i += 1;
            if (i < trimmed.len and trimmed[i] == '[') {
                i += 1;
                while (i < trimmed.len and (trimmed[i] < 0x40 or trimmed[i] > 0x7e)) i += 1;
                if (i < trimmed.len) i += 1;
            } else if (i < trimmed.len and trimmed[i] == ']') {
                i += 1;
                while (i < trimmed.len) : (i += 1) {
                    if (trimmed[i] == 0x07) {
                        i += 1;
                        break;
                    }
                    if (trimmed[i] == 0x1b and i + 1 < trimmed.len and trimmed[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                }
            }
            continue;
        }
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            if (out > 0) pending_space = true;
            i += 1;
            continue;
        }
        if (c < 0x20 or c == 0x7f) {
            i += 1;
            continue;
        }
        if (c == 0xC2 and i + 1 < trimmed.len and trimmed[i + 1] >= 0x80 and trimmed[i + 1] <= 0x9F) {
            i += 2;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(c) catch {
            i += 1;
            continue;
        };
        if (i + seq_len > trimmed.len) break;
        _ = std.unicode.utf8Decode(trimmed[i .. i + seq_len]) catch {
            i += 1;
            continue;
        };
        const need = seq_len + @intFromBool(pending_space);
        if (out + need > dst.len) break;
        if (pending_space) {
            dst[out] = ' ';
            out += 1;
            pending_space = false;
        }
        @memcpy(dst[out .. out + seq_len], trimmed[i .. i + seq_len]);
        out += seq_len;
        i += seq_len;
    }
    return out;
}

fn stripTodoPrefix(input: []const u8) []const u8 {
    var s = input;
    while (s.len > 0) {
        s = std.mem.trimStart(u8, s, " \t");
        if (s.len >= 2 and (s[0] == '-' or s[0] == '*' or s[0] == '+') and (s[1] == ' ' or s[1] == '\t')) {
            s = s[2..];
            continue;
        }
        if (std.mem.startsWith(u8, s, "• ")) {
            s = s["• ".len..];
            continue;
        }
        if (s.len >= 4 and s[0] == '[' and (s[1] == ' ' or s[1] == 'x' or s[1] == 'X') and s[2] == ']' and (s[3] == ' ' or s[3] == '\t')) {
            s = s[4..];
            continue;
        }
        var d: usize = 0;
        while (d < s.len and d < 3 and std.ascii.isDigit(s[d])) : (d += 1) {}
        if (d > 0 and d + 1 < s.len and (s[d] == '.' or s[d] == ')') and (s[d + 1] == ' ' or s[d + 1] == '\t')) {
            s = s[d + 2 ..];
            continue;
        }
        break;
    }
    return std.mem.trim(u8, s, " \t");
}

fn expectPlain(rendered: []const u8, wanted: []const u8) !void {
    if (std.mem.find(u8, rendered, wanted) == null) {
        std.debug.print("missing \"{s}\" in:\n{s}\n", .{ wanted, rendered });
        return error.TestUnexpectedResult;
    }
}

test "todo updates validate untrusted input, ignore subagents, and settle cleanly" {
    const testing = std.testing;
    var out_buf: [32768]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var plain_buf: [32768]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 80, .rows = 24 };

    try o.beginTurn();
    // Valid list, ANSI/C1/control bytes and markdown bullets stripped, UTF-8 kept intact.
    try Output.childProgress(&o, "todo\t100\tset\t- [ ] Read \x1b[31mauth\x1b[0m\x07\t2. Add token café\t* Run tests");
    try testing.expectEqual(@as(usize, 3), o.tty.todo.count);
    try testing.expectEqualStrings("Read auth", o.tty.todo.items[0].slice());
    try testing.expectEqualStrings("Add token café", o.tty.todo.items[1].slice());
    try testing.expectEqualStrings("Run tests", o.tty.todo.items[2].slice());
    try testing.expect(std.mem.find(u8, plainText(out.buffered(), &plain_buf), "Tasks 0/3") != null);

    // Malformed / empty / out-of-range / subagent updates cannot corrupt state.
    try Output.childProgress(&o, "todo\t100\tset\t\x1b[31m\x07");
    try Output.childProgress(&o, "todo\t100\tat\t0");
    try Output.childProgress(&o, "todo\t100\tat\t4");
    try Output.childProgress(&o, "todo\t100\tdone\textra");
    try Output.childProgress(&o, "todo\t100\tbogus\tfoo");
    try Output.childProgress(&o, "start\t200\t1\tchild task");
    try Output.childProgress(&o, "todo\t200\tset\tHijacked");
    try testing.expectEqual(@as(usize, 3), o.tty.todo.count);
    try testing.expectEqual(@as(usize, 0), o.tty.todo.focus());
    try testing.expectEqualStrings("Read auth", o.tty.todo.items[0].slice());

    // Cap >12 items at 12 and truncate long UTF-8 labels cleanly.
    var over: [200]u8 = undefined;
    @memset(&over, 'a');
    var line_buf: [2048]u8 = undefined;
    var lw = Writer.fixed(&line_buf);
    try lw.writeAll("todo\t100\tset\t");
    try lw.writeAll(&over);
    for (1..15) |i| try lw.print("\titem{d}", .{i});
    try Output.childProgress(&o, lw.buffered());
    try testing.expectEqual(@as(usize, max_todos), o.tty.todo.count);
    try testing.expectEqual(@as(usize, max_todo_bytes), o.tty.todo.items[0].len);

    // Advance, leave unfinished at turn end -> printed in full exactly once
    // even when finishTurn runs a second time (emit(.done) + defer finishTurn),
    // and retained for the next turn.
    try Output.childProgress(&o, "todo\t100\tset\tOne\tTwo\tThree");
    try Output.childProgress(&o, "todo\t100\tat\t3");
    out.end = 0;
    try o.emit(.done);
    try o.finishTurn();
    const unfinished = plainText(out.buffered(), &plain_buf);
    try expectPlain(unfinished, "Tasks 2/3");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, unfinished, "Tasks 2/3"));
    try expectPlain(unfinished, "✓ One");
    try expectPlain(unfinished, "✓ Two");
    try expectPlain(unfinished, "▸ Three");
    try testing.expectEqual(@as(usize, 3), o.tty.todo.count);

    // Next turn brings it back; finishing settles to a single line and clears.
    out.end = 0;
    try o.beginTurn();
    try expectPlain(plainText(out.buffered(), &plain_buf), "Tasks 2/3");
    try Output.childProgress(&o, "todo\t100\tdone");
    out.end = 0;
    try o.finishTurn();
    const settled = plainText(out.buffered(), &plain_buf);
    try expectPlain(settled, "✓ 3 tasks");
    try testing.expect(std.mem.find(u8, settled, "One") == null);
    try testing.expectEqual(@as(usize, 0), o.tty.todo.count);

    // Agent mode drops todo frames instead of forwarding them to the parent.
    var agent_out_buf: [256]u8 = undefined;
    var agent_err_buf: [64]u8 = undefined;
    var ao_out = Writer.fixed(&agent_out_buf);
    var ao_err = Writer.fixed(&agent_err_buf);
    var ao: Output = .{ .mode = .agent, .out = &ao_out, .err = &ao_err, .allocator = testing.allocator };
    defer ao.deinit();
    try Output.childProgress(&ao, "todo\t999\tset\tSneaky");
    try testing.expectEqual(@as(usize, 0), ao.tty.todo.count);
}

test "OSC 8 hyperlinks take no cursor columns" {
    const row = "\x1b]8;;https://example.org\x1b\\Google\x1b]8;;\x1b\\!";
    try std.testing.expectEqual(7, lastRowCols(row));
    var buf: [7]u8 = undefined;
    try std.testing.expectEqualStrings("Google!", plainText(row, &buf));
}

test "local links open folders and table cells, and dead links lose their underline" {
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try dir.dir.createDirPath(t.io, "src/example-dir");
    try dir.dir.createDirPath(t.io, "src/table-dir");
    try dir.dir.writeFile(t.io, .{ .sub_path = "src/table-test.zig", .data = "" });
    const root = try dir.dir.realPathFileAlloc(t.io, ".", a);
    var out: Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out.writer, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{ .mode = .tty, .out = &out.writer, .err = &out.writer, .allocator = t.allocator, .composer = &ed };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 110, .rows = 24 };
    o.file_links = @import("file_links.zig").init(t.io, root, try std.fs.path.join(a, &.{ root, "zig-out/bin/cin" }));
    const root_uri = if (comptime platform.is_windows) try std.mem.replaceOwned(u8, a, root, "\\", "/") else root;
    const text = try std.fmt.allocPrint(a, "- [src/]({s}/src) and [folder](src/example-dir) and [gone](~/src/no-file.zig) and <mailto:a@example.org>\n\n| Place | What |\n|---|---|\n| [table folder](~/src/table-dir) | [table file](~/src/table-test.zig) |\n", .{root_uri});
    try o.emit(.{ .text = text });
    try o.emit(.done);
    // The bullet's folders and both table cells reach the terminal as
    // real targets, not just as underlined words.
    const file_scheme = if (comptime platform.is_windows) "file:///" else "file://";
    for ([_][]const u8{ "src", "src/example-dir", "src/table-dir", "src/table-test.zig" }) |name| {
        const osc = try std.fmt.allocPrint(a, "\x1b]8;;{s}{s}/{s}\x1b\\", .{ file_scheme, root_uri, name });
        try t.expect(std.mem.find(u8, out.written(), osc) != null);
    }
    for ([_][]const u8{ "gone", "a@example.org" }) |label| {
        var found: ?tui.Span = null;
        for (o.tty.journal.entries.items) |entry| {
            if (entry.item != .block) continue;
            for (entry.item.block.block.spans) |span| if (std.mem.eql(u8, span.text, label)) {
                found = span;
            };
        }
        try t.expect(!found.?.style.underline);
        try t.expectEqualStrings("", found.?.style.link_url);
    }
    // A table is parsed again at each width, so its links have to be
    // resolved on that path too, where hover and click look for them.
    const entry = for (o.tty.journal.entries.items) |*one| {
        if (one.item == .block and one.item.block.block.table != null) break one;
    } else return error.TestUnexpectedResult;
    const bytes = try o.itemBytes(70, entry.item);
    for ([_][]const u8{ "src/table-dir", "src/table-test.zig" }) |name| {
        const osc = try std.fmt.allocPrint(a, "\x1b]8;;{s}{s}/{s}\x1b\\", .{ file_scheme, root_uri, name });
        try t.expect(std.mem.find(u8, bytes, osc) != null);
    }
    const frame = o.canvasOf();
    var at: ?struct { row: usize, col: usize } = null;
    for (frame.cells.items, 0..) |cell, i| if (std.mem.endsWith(u8, cell.style.link_url, "/src/table-dir")) {
        at = .{ .row = i / frame.cols, .col = i % frame.cols };
        break;
    };
    try t.expect(try o.linkHit(entry, 70, frame.rows, 0, at.?.row, .{ .above = frame.rows - at.?.row, .visible = 20, .hover_col = at.?.col }));
}

test "hover highlights web links once and restores the text pointer on leave" {
    const t = std.testing;
    var buf: [8192]u8 = undefined;
    var out = Writer.fixed(&buf);
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out, &fds);
    defer freeComposer(&ed, fds);
    ed.mouse(true);
    try ed.term.enableMouse();
    var o: Output = .{ .mode = .tty, .out = &out, .err = &out, .allocator = t.allocator, .composer = &ed };
    defer o.deinit();
    var md = tui.Markdown.init(t.allocator);
    defer md.deinit();
    const screen: tui.Size = .{ .cols = 60, .rows = 24 };
    const block = (try md.push(60, "https://example.org", false)).?;
    try o.record(.{ .block = .{ .block = block, .source = "", .top = 0, .gutter = false } });
    try o.pointer(screen, .{ .above = 1, .visible = 20, .hover_col = 7 });
    try t.expect(std.mem.find(u8, out.buffered(), "\x1b]22;pointer") != null);
    try t.expect(std.mem.find(u8, out.buffered(), "4;7;") != null);
    const n = out.end;
    try o.pointer(screen, .{ .above = 1, .visible = 20, .hover_col = 8 });
    try t.expectEqual(n, out.end);
    try o.pointer(screen, .{ .above = 1, .visible = 20, .hover_col = 45 });
    try t.expect(std.mem.find(u8, out.buffered()[n..], "\x1b]22;text") != null);
    try t.expect(std.mem.find(u8, out.buffered()[n..], "4;7;") == null);
}

test "scrolling uploads a picture once, until a clear or the budget drops it" {
    const t = std.testing;
    var out: Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out.writer, &fds);
    defer freeComposer(&ed, fds);
    var pic: tui.Picture = .{ .gpa = t.allocator, .graphics = true, .id = 1234, .raster = .{
        .width = 16,
        .height = 32,
        .rgba = try t.allocator.alloc(u8, 16 * 32 * 4),
    } };
    defer pic.deinit();
    @memset(pic.raster.rgba, 255);
    var o: Output = .{ .mode = .tty, .out = &out.writer, .err = &out.writer, .allocator = t.allocator, .composer = &ed };
    defer o.deinit();
    o.tty.screen = .{ .cols = 40, .rows = 10 };
    for (0..8) |_| try o.record(.blank);
    try o.record(.{ .block = .{ .block = .{ .x = 0, .picture = &pic, .rows = 16, .max_rows = 16 }, .source = "", .top = 1, .gutter = false } });
    const entry = &o.tty.journal.entries.items[8];
    try t.expectEqual(17, try o.rowsOf(40, entry));
    try t.expect(pic.transmission == null);
    const upload = "\x1b_Ga=t";
    try o.paintWindow(5, 3);
    try t.expect(std.mem.find(u8, out.written(), upload) != null);
    out.writer.end = 0;
    try o.paintWindow(5, 6);
    try t.expect(std.mem.find(u8, out.written(), upload) == null);
    try t.expect(std.mem.find(u8, out.written(), "\u{10eeee}") != null);
    try o.paintWindow(5, 18);
    try t.expect(entry.picture_rows == null);
    out.writer.end = 0;
    try o.paintWindow(5, 6);
    try t.expect(std.mem.find(u8, out.written(), upload) == null);
    try t.expect(std.mem.find(u8, out.written(), "\x1b_Ga=p") != null);
    const rebuilt = try o.composePage(o.tty.screen);
    try t.expect(entry.picture_rows == null);
    try t.expect(std.mem.find(u8, rebuilt.bytes, upload) != null);

    // The rebuilt page went out, so scrolling over it sends no pixels.
    out.writer.end = 0;
    try o.paintWindow(5, 6);
    try t.expect(std.mem.find(u8, out.written(), upload) == null);

    // Newer pictures crowd out the oldest, as they do in the terminal.
    var big: tui.Picture = .{ .gpa = t.allocator, .graphics = true, .id = 1235, .raster = pic.raster };
    big.raster.rgba.len = Output.resident_bytes; // counted, never read
    try o.canvasOf().uploads.append(t.allocator, &big);
    try o.landed();
    try t.expect(big.resident and !pic.resident);
    o.forgetUploads();
    try t.expect(!big.resident and o.tty.resident.items.len == 0);

    // A frame held back while browsing never reached the terminal.
    ed.browsing = true;
    try o.commitBlock(40, .{ .x = 0, .picture = &pic, .rows = 16, .max_rows = 16 }, "");
    try t.expect(!pic.resident);
    ed.browsing = false;
    try o.follow();
    try t.expect(pic.resident);
}

test "wheel scroll keeps pointer coordinates aligned across wrapped rows" {
    const t = std.testing;
    var buf: [16384]u8 = undefined;
    var out = Writer.fixed(&buf);
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out, &fds);
    defer freeComposer(&ed, fds);
    ed.mouse(true);
    try ed.term.enableMouse();
    var o: Output = .{ .mode = .tty, .out = &out, .err = &out, .allocator = t.allocator, .composer = &ed };
    defer o.deinit();
    var md = tui.Markdown.init(t.allocator);
    defer md.deinit();
    const screen: tui.Size = .{ .cols = 32, .rows = 8 };
    ed.term.region.anchorAt(8, 5);
    const url = "https://example.org/abcdefghijklmnopqrstuvwxyz";
    const block = (try md.push(27, url, false)).?;
    try o.record(.{ .block = .{ .block = block, .source = "", .top = 0, .gutter = false } });
    for (0..4) |_| try o.record(.blank);
    try o.scroll(screen, 3, .{ .up = 1 });
    try t.expectEqual(3, o.tty.scroll_rows);
    try t.expect(std.mem.find(u8, out.buffered(), url) != null);
    try o.pointer(screen, .{ .above = 2, .visible = 3, .hover_col = 6 });
    try t.expect(ed.term.link_pointer and ed.term.mouse_on);
    try o.scroll(screen, 3, .{ .down = 1 });
    try t.expect(!ed.term.link_pointer and ed.term.mouse_on);
    try o.pointer(screen, .{ .above = 2, .visible = 3, .hover_col = 6 });
    try t.expect(!ed.term.link_pointer);
    try o.scroll(screen, 3, .{ .up = 1 });
    const before = out.end;
    try o.record(.blank);
    _ = try o.beginFrame(o.transcriptCols(), 1);
    try o.commitFrame();
    try o.showLive();
    try t.expectEqual(before, out.end);
    try t.expectEqual(4, o.tty.scroll_rows);
    try o.pointer(screen, .{ .above = 2, .visible = 3, .hover_col = 6 });
    try t.expect(ed.term.link_pointer);
    try o.scroll(screen, 3, .live);
    try t.expectEqual(0, o.tty.scroll_rows);
    try t.expect(!ed.holdingView() and !ed.transcript_pending);
    try t.expectEqual(4, ed.term.region.anchor.?.span);

    // A drag at the live tail also holds both the composer and commits.
    ed.term.lendMouse(5000);
    const held = out.end;
    try o.message("held output", .{ .glyph = "!", .style = .{} }, .plain, false);
    try o.showLive();
    try t.expectEqual(held, out.end);
    try ed.term.reclaimMouse();
    try o.scroll(screen, 4, .{ .down = 1 });
    try t.expect(std.mem.find(u8, out.buffered()[held..], "held output") != null);
    try t.expect(!ed.transcript_pending);

    for (0..16) |_| try o.record(.blank);
    const start = out.end;
    try o.scroll(screen, 4, .{ .up = 4 });
    try t.expectEqual(12, o.tty.scroll_rows);
    try t.expectEqual(1, std.mem.count(u8, out.buffered()[start..], "\x1b[H"));
    try o.scroll(screen, 4, .{ .down = 3 });
    try t.expectEqual(3, o.tty.scroll_rows);
}

test "folding a card in the scrolled view ends browsing when nothing is left to scroll" {
    const t = std.testing;
    var buf: [65536]u8 = undefined;
    var out = Writer.fixed(&buf);
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &out, .allocator = t.allocator, .composer = &ed };
    defer o.deinit();
    const screen: tui.Size = .{ .cols = 60, .rows = 14 };
    o.tty.screen = screen;
    ed.term.region.anchorAt(14, 4);
    const cols = o.transcriptCols();
    const row: PlanRow = .{ .marker = "1.", .text = "Count", .indent = 3, .detail = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10" };
    try o.planRow(row);
    for (0..3) |_| try o.record(.blank);
    const card = &o.tty.journal.entries.items[0];
    card.item.plan_row.fold.open = true;
    card.rows = null;
    const above = 3 + try o.rowsOf(cols, card) - card.item.plan_row.top;
    try o.scroll(screen, 10, .{ .up = 2 });
    try t.expect(o.tty.scroll_rows > 0 and ed.holdingView());
    try o.pointer(screen, .{ .above = above - o.tty.scroll_rows, .visible = 10, .click = true });
    try t.expect(!o.tty.journal.entries.items[0].item.plan_row.fold.open);
    try t.expectEqual(0, o.tty.scroll_rows);
    try t.expect(!ed.holdingView());

    // One that arrived while browsing changes how many rows are held.
    for (0..20) |_| try o.record(.blank);
    try o.scroll(screen, 10, .{ .up = 1 });
    for (0..4) |_| try o.planRow(row);
    const held = o.tty.deferred_rows;
    try t.expectEqual(4, o.tty.deferred_entries);
    try t.expectEqual(4, held);
    try o.scroll(screen, 10, .{ .down = 2 });
    try o.pointer(screen, .{ .above = held - o.tty.scroll_rows, .visible = 10, .click = true });
    try t.expectEqual(held + 10, o.tty.deferred_rows);
    try o.scroll(screen, 10, .live);
    try t.expect(!ed.holdingView() and o.tty.deferred_entries == 0);
}

test "plan step details unfold by click and stay folded after resize" {
    const testing = std.testing;
    var out_buf: [8192]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &out, .allocator = testing.allocator, .composer = &ed };
    defer o.deinit();
    const screen: tui.Size = .{ .cols = 60, .rows = 24 };
    o.tty.screen = screen;
    try o.planRow(.{ .node = .{}, .rail = .start, .marker = "1.", .text = "Update the renderer", .indent = 3, .detail = "Keep the full description available on demand.\nThen check redraw." });
    try o.planRow(.{ .node = .{}, .rail = .end, .marker = "Verify", .text = "zig build test", .indent = 8 });

    const collapsed = try o.composePage(screen);
    try testing.expectEqual(@as(usize, 2), collapsed.rows);
    try testing.expect(std.mem.indexOf(u8, collapsed.bytes, "full description") == null);

    try o.pointer(screen, .{ .above = 2, .visible = 20, .click = true });
    const expanded = try o.composePage(screen);
    try testing.expectEqual(@as(usize, 4), expanded.rows);
    try expectPlain(expanded.bytes, "full description");
    var plain: [8192]u8 = undefined;
    try expectPlain(plainText(expanded.bytes, &plain), "  │    Then check redraw.\n");

    try o.pointer(screen, .{ .above = expanded.rows, .visible = 20, .click = true });
    const resized = try o.composePage(.{ .cols = 40, .rows = 24 });
    try testing.expectEqual(@as(usize, 2), resized.rows);
    try testing.expect(std.mem.indexOf(u8, resized.bytes, "full description") == null);
    try expectPlain(resized.bytes, "zig build test");
}

test "a shell row shows its title, actions and output, and unfolds by click" {
    const testing = std.testing;
    var out_buf: [32768]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &out, .allocator = testing.allocator, .composer = &ed };
    defer o.deinit();
    const screen: tui.Size = .{ .cols = 60, .rows = 24 };
    o.tty.screen = screen;
    const ran = "search \"linux\" in src · git status";
    const printed_text = "one\n\x1b[0m\n  \x1b[31mtwo\x1b[0m\n\x1b]8;;http://a.b\x1b\\three\x1b]8;;\x07\nfour\n";
    var entry: Activity = .{};
    defer entry.detail.deinit(testing.allocator);
    try entry.detail.appendSlice(testing.allocator, "Audit linux usage");
    try o.commitShell(o.transcriptCols(), &entry, ran, printed_text);
    const call = o.tty.journal.entries.items[0].item.shell;
    try testing.expectEqual(@as(usize, 4), call.total);
    try testing.expectEqualStrings("one\n\n  two\nthree\nfour", call.output);

    var plain: [8192]u8 = undefined;
    const folded = try o.composePage(screen);
    try testing.expectEqual(@as(usize, 5), folded.rows);
    try expectPlain(plainText(folded.bytes, &plain), "  ✓ Audit linux usage\n    search \"linux\" in src · git status\n    │ one\n    │   two\n    └ +2 lines");

    try o.pointer(screen, .{ .above = 1, .visible = 20, .click = true });
    const open = try o.composePage(screen);
    try testing.expectEqual(@as(usize, 7), open.rows);
    try expectPlain(plainText(open.bytes, &plain), "    │ four\n    └ ▴ show less");
    // The title is a control too, and the row still fits a narrow pane.
    try o.pointer(screen, .{ .above = 7, .visible = 20, .click = true });
    try testing.expectEqual(@as(usize, 5), (try o.composePage(screen)).rows);
    for (1..30) |cols| try o.drawShell(cols, call);

    // Nothing printed, nothing drawn; three lines need no fold.
    try testing.expectEqual(@as(usize, 0), Journal.Shell.of("t", "a", " \n\n", 0, 0).total);
    try testing.expect(!Journal.Shell.of("t", "a", "1\n2\n3\n", 0, 0).folds());
    var printed: std.ArrayList(u8) = .empty;
    defer printed.deinit(testing.allocator);
    for (0..500) |_| try printed.appendSlice(testing.allocator, "x\n");
    const long = Journal.Shell.of("t", "a", printed.items, 0, 0);
    try testing.expectEqual(@as(usize, Journal.Shell.max_lines), long.kept);
    try testing.expectEqual(@as(usize, 500), long.total);
    // An odd start puts the byte limit inside a character.
    printed.clearRetainingCapacity();
    try printed.append(testing.allocator, 'x');
    for (0..Journal.Shell.max_output) |_| try printed.appendSlice(testing.allocator, "é");
    const wide = Journal.Shell.of("t", "a", printed.items, 0, 0);
    try testing.expectEqual(@as(usize, 1), wide.kept);
    try testing.expect(std.unicode.utf8ValidateSlice(wide.output));
}

test "a plan shows in every mode and its steps become the tasks" {
    const testing = std.testing;
    var plan = plan_mod.leading(
        \\m.plan <<'PLAN'
        \\goal: refresh tokens without logging anyone out
        \\approach: rotate on the provider path that owns credentials
        \\1. Rotate in the provider — src/provider/auth.zig checks expiry
        \\2. Keep old sessions working — read the previous shape
        \\verify: zig build test
        \\risks: a racing refresh could spend the token twice
        \\PLAN
        \\zig build test
    ).plan;

    var out_buf: [32768]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var plain_buf: [32768]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 80, .rows = 24 };
    try o.beginTurn();
    try o.emit(.{ .plan = .{ .plan = &plan, .revision = 1 } });
    const shown = plainText(out.buffered(), &plain_buf);
    for ([_][]const u8{
        "  ● Plan · 2 steps\n  │ refresh tokens without logging anyone out\n",
        "\n  │ rotate on the provider path that owns credentials\n  │\n",
        "\n  ● 1. Rotate in the provider ▸\n  ● 2. Keep old sessions working ▸\n  │\n",
        "\n  ● Verify  zig build test\n",
        "\n  ● Risks   a racing refresh could spend the token twice\n",
    }) |wanted| try expectPlain(shown, wanted);
    for ([_]usize{ 1, 2, 8, 9, 20, 50 }) |cols| {
        try o.drawPlanRow(cols, .{ .node = .{}, .rail = .end, .marker = "Verify", .text = plan.verify, .indent = 8, .top = 1 });
        try o.drawPlanRow(cols, .{ .node = .{}, .rail = .start, .marker = "Plan", .text = "· 2 steps", .indent = 5 });
    }
    try testing.expect(std.mem.find(u8, shown, "checks expiry") == null);
    try expectPlain(shown, "Tasks 0/2");
    // Titles only, since a row can't hold the detail, and `m.todo N`
    // tracks them from there without the model writing the list twice.
    try testing.expectEqualStrings("Rotate in the provider", o.tty.todo.items[0].slice());
    try Output.childProgress(&o, "todo\t100\tat\t2");
    try testing.expectEqual(@as(usize, 1), o.tty.todo.focus());

    // Headless stdout stays the answer, JSON carries the structure, and a
    // subagent's plan never reaches its parent.
    var text_out_buf: [256]u8 = undefined;
    var text_err_buf: [1024]u8 = undefined;
    var text_out = Writer.fixed(&text_out_buf);
    var text_err = Writer.fixed(&text_err_buf);
    var text: Output = .{ .mode = .text, .out = &text_out, .err = &text_err, .allocator = testing.allocator };
    defer text.deinit();
    try text.emit(.{ .plan = .{ .plan = &plan, .revision = 2 } });
    try testing.expectEqual(@as(usize, 0), text_out.buffered().len);
    try testing.expect(std.mem.find(u8, text_err.buffered(), "Revised plan — refresh tokens") != null);

    var json_buf: [1024]u8 = undefined;
    var json_err_buf: [64]u8 = undefined;
    var json_out = Writer.fixed(&json_buf);
    var json_err = Writer.fixed(&json_err_buf);
    var machine: Output = .{ .mode = .json, .out = &json_out, .err = &json_err, .allocator = testing.allocator };
    defer machine.deinit();
    try machine.emit(.{ .plan = .{ .plan = &plan, .revision = 2 } });
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json_out.buffered(), .{});
    defer parsed.deinit();
    const event = parsed.value.object;
    try testing.expectEqualStrings("plan", event.get("type").?.string);
    try testing.expectEqual(@as(i64, 2), event.get("revision").?.integer);
    try testing.expectEqualStrings("Rotate in the provider", event.get("steps").?.array.items[0].object.get("title").?.string);
    try testing.expect(event.get("risks") != null);

    var agent_buf: [256]u8 = undefined;
    var agent_out = Writer.fixed(&agent_buf);
    var child: Output = .{ .mode = .agent, .out = &agent_out, .err = &json_err, .allocator = testing.allocator };
    defer child.deinit();
    try child.emit(.{ .plan = .{ .plan = &plan, .revision = 1 } });
    try testing.expectEqual(@as(usize, 0), child.tty.todo.count);
    try testing.expectEqual(@as(usize, 0), child.answer.items.len);
}

test "activity details highlight commands and files, wrapped or clipped" {
    const testing = std.testing;
    var surface = tui.Canvas.init(testing.allocator);
    defer surface.deinit();
    const entry: Activity = .{};
    const detail = "cat src/a.zig src/b.zig";
    const view = try surface.begin(.{ .cols = 14, .rows = 2 });
    _ = try drawDetail(view.sub(0, 0, 14, 1), &entry, detail, detail[0..13]);
    _ = try drawDetail(view.sub(0, 1, 7, 1), &entry, detail, detail[14..]);
    var buf: [256]u8 = undefined;
    var out: Writer = .fixed(&buf);
    try surface.write(&out);
    for ([_][]const u8{ "\x1b[1;32mcat", "\x1b[38;5;75ma.zig", "\x1b[38;5;75mb.\x1b[0m…" }) |wanted| {
        try testing.expect(std.mem.find(u8, out.buffered(), wanted) != null);
    }

    // Direct Read and Edit rows dim the folder and line range and keep the
    // file name in the path colour rather than taking it for a shell command.
    for ([_][]const u8{ "Read", "Edit" }) |verb| {
        var file_entry: Activity = .{};
        defer file_entry.name.deinit(testing.allocator);
        try file_entry.name.appendSlice(testing.allocator, verb);
        const target = "src/tui/panels.zig:1-800";
        const file_view = try surface.begin(.{ .cols = 30, .rows = 1 });
        _ = try drawDetail(file_view, &file_entry, target, target);
        out = .fixed(&buf);
        try surface.write(&out);
        try testing.expect(std.mem.find(u8, out.buffered(), "\x1b[1;32m") == null);
        for ([_][]const u8{ "\x1b[2msrc/tui/", "\x1b[38;5;75mpanels.zig", "\x1b[2m:1-800" }) |wanted| {
            try testing.expect(std.mem.find(u8, out.buffered(), wanted) != null);
        }
    }
}

test "wrapActivityDetail shows more than 3 jobs and reserves suffix room" {
    const testing = std.testing;
    var lines: [16][]const u8 = undefined;
    const detail = "git ls-files | head -100 · cat README.md | head -50 · grep -rn foo src/ · zig build test";
    const count = wrapActivityDetail(detail, 32, 0, &lines);
    try testing.expect(count >= 4);
    try testing.expectEqualStrings("git ls-files | head -100", lines[0]);
    try testing.expectEqualStrings("cat README.md | head -50", lines[1]);
    try testing.expectEqualStrings("grep -rn foo src/", lines[2]);
    try testing.expectEqualStrings("zig build test", lines[3]);

    // When the final job plus suffix exceeds room, wrapping splits it before
    // the suffix would clip it.
    var s_lines: [16][]const u8 = undefined;
    const s_count = wrapActivityDetail("agent task alpha beta", 24, 8, &s_lines);
    try testing.expect(s_count == 2);

    // A heredoc keeps its own lines. Wrapping across the newlines used
    // to hand each row a chunk that drawing then cut at the first one,
    // so most of the command vanished without a mark.
    var h_lines: [16][]const u8 = undefined;
    const heredoc = "python3 - << 'PY'\nimport re\n    print(re.findall('inbox', text))\nPY";
    try testing.expectEqual(@as(usize, 4), wrapActivityDetail(heredoc, 60, 0, &h_lines));
    try testing.expectEqualStrings("python3 - << 'PY'", h_lines[0]);
    try testing.expectEqualStrings("import re", h_lines[1]);
    try testing.expectEqualStrings("print(re.findall('inbox', text))", h_lines[2]);
    try testing.expectEqualStrings("PY", h_lines[3]);
    // A long line inside one still wraps, without swallowing the next.
    const long = "open\n" ++ "alpha beta gamma delta epsilon\n" ++ "PY";
    const l_count = wrapActivityDetail(long, 12, 0, &h_lines);
    try testing.expectEqualStrings("open", h_lines[0]);
    try testing.expectEqualStrings("PY", h_lines[l_count - 1]);
    for (h_lines[0..l_count]) |line| try testing.expect(std.mem.findScalar(u8, line, '\n') == null);
    // Past the row budget the last row keeps the remainder, and drawing
    // it says there's more instead of stopping mid-command.
    var few: [2][]const u8 = undefined;
    try testing.expectEqual(@as(usize, 2), wrapActivityDetail("one\ntwo\nthree", 20, 0, &few));
    try testing.expectEqualStrings("two\nthree", few[1]);
    var surface = tui.Canvas.init(testing.allocator);
    defer surface.deinit();
    const entry: Activity = .{};
    _ = try drawDetail(try surface.begin(.{ .cols = 10, .rows = 1 }), &entry, "one\ntwo\nthree", few[1]);
    var buf: [128]u8 = undefined;
    var out: Writer = .fixed(&buf);
    try surface.write(&out);
    try testing.expect(std.mem.find(u8, out.buffered(), "two") != null);
    try testing.expect(std.mem.find(u8, out.buffered(), "…") != null);
    try testing.expect(std.mem.find(u8, out.buffered(), "three") == null);
}

test "the composer's progress line follows the task list to 100% and back to nothing" {
    const testing = std.testing;
    var out_buf: [65536]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var plain_buf: [65536]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator, .composer = &ed };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 80, .rows = 24 };

    // No list, no invented percentage for a bare request.
    try o.beginTurn();
    try testing.expect(std.mem.find(u8, plainText(liveFrame(&ed), &plain_buf), "%") == null);
    const rows = ed.frame.rows;
    try Output.childProgress(&o, "todo\t10\tset\tFirst\tSecond\tThird");
    try expectPlain(plainText(liveFrame(&ed), &plain_buf), " 0/3 · 0% ─");
    try Output.childProgress(&o, "todo\t10\tat\t3");
    const working = plainText(liveFrame(&ed), &plain_buf);
    try expectPlain(working, "━━━━");
    try expectPlain(working, " 2/3 · 67% ─");
    // The line is the frame's edge, so the composer didn't grow for it.
    try testing.expectEqual(rows, ed.frame.rows);

    // Hiding the panel is a reason to keep the line, not to drop it.
    try testing.expect(!o.toggleTodo());
    try o.showLive();
    const hidden = plainText(liveFrame(&ed), &plain_buf);
    try testing.expect(std.mem.find(u8, hidden, "Tasks 2/3") == null);
    try expectPlain(hidden, " 2/3 · 67% ─");

    // Left unfinished, the list and its line stay at the idle prompt.
    try o.finishTurn();
    try expectPlain(plainText(liveFrame(&ed), &plain_buf), " 2/3 · 67% ─");

    // Finishing it fills the line for the rest of the turn, then the
    // settled list leaves the next prompt plain again.
    try o.beginTurn();
    try Output.childProgress(&o, "todo\t10\tdone");
    const done = plainText(liveFrame(&ed), &plain_buf);
    try expectPlain(done, "━━━━");
    try expectPlain(done, " 3/3 · 100% ─");
    try testing.expect(std.mem.find(u8, liveFrame(&ed), "\x1b[1;32m") != null);
    try o.finishTurn();
    try testing.expectEqual(@as(?tui.Editor.Progress, null), ed.progress);
    try testing.expect(std.mem.find(u8, plainText(liveFrame(&ed), &plain_buf), "%") == null);

    // `/new` clears a list nobody finished, line included.
    try testing.expect(o.applyTodo("set", "One\tTwo"));
    try testing.expect(ed.progress != null);
    o.clearTodo();
    try testing.expectEqual(@as(?tui.Editor.Progress, null), ed.progress);
}

test "a task list branches when its items name what they wait for" {
    const testing = std.testing;
    var surface = tui.Canvas.init(testing.allocator);
    defer surface.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var plain_buf: [8192]u8 = undefined;
    var o: Output = .{ .mode = .tty, .out = &out.writer, .err = &out.writer, .allocator = testing.allocator };
    defer o.deinit();
    const list = &o.tty.todo;
    const Panel = struct {
        fn expect(s: *tui.Canvas, l: *const TodoList, buf: []u8, rows: usize, wanted: []const u8) !void {
            try drawTodoPanel(try s.begin(.{ .cols = 72, .rows = rows }), l, rows, .{});
            var w: Writer.Allocating = .init(testing.allocator);
            defer w.deinit();
            try s.write(&w.writer);
            var got: Writer.Allocating = .init(testing.allocator);
            defer got.deinit();
            var lines = std.mem.splitScalar(u8, plainText(w.written(), buf), '\n');
            while (lines.next()) |line| try got.writer.print("{s}\n", .{std.mem.trim(u8, line, " ")});
            try testing.expectEqualStrings(wanted, std.mem.trimEnd(u8, got.written(), "\n"));
        }
    };

    try testing.expect(o.applyTodo("set", "Bridge checkout\tVerify bridge\tRelease Core\tRelease frontend [after 2]\tVerify production [after 3 4]"));
    try testing.expect(o.applyTodo("at", "3\t4"));
    try Panel.expect(&surface, list, &plain_buf, 6,
        \\Tasks 2/5 · 2 running
        \\✓ Bridge checkout
        \\✓ Verify bridge
        \\▸ Release Core
        \\▸ Release frontend
        \\· Verify production
    );
    try Panel.expect(&surface, list, &plain_buf, 1, "Tasks 2/5 · Release Core +1");
    try testing.expect(o.applyTodo("finish", "4"));
    try Panel.expect(&surface, list, &plain_buf, 6,
        \\Tasks 3/5
        \\✓ Bridge checkout
        \\✓ Verify bridge
        \\▸ Release Core
        \\✓ Release frontend
        \\· Verify production
    );
    try testing.expect(o.applyTodo("finish", "3"));
    try testing.expect(list.state(4) == .ready and list.focus() == 4);
    try Panel.expect(&surface, list, &plain_buf, 1, "Tasks 4/5 · Verify production");
    // Going back reopens what waited for the step, and only that.
    try testing.expect(o.applyTodo("at", "3"));
    try testing.expect(list.state(3) == .done and list.state(4) == .waiting);
    // One bad number changes nothing.
    try testing.expect(!o.applyTodo("finish", "3\t6"));
    try testing.expect(list.state(2) == .active);
    try testing.expect(o.applyTodo("finish", "5"));
    try testing.expect(list.done and list.doneCount() == 5);

    // A plain list keeps one current item, whichever way it moves.
    try testing.expect(o.applyTodo("set", "One\tTwo\tThree"));
    try testing.expect(!list.branched());
    try testing.expect(o.applyTodo("at", "3"));
    try testing.expect(o.applyTodo("at", "2"));
    try Panel.expect(&surface, list, &plain_buf, 4, "Tasks 1/3\n✓ One\n▸ Two\n· Three");

    // Running tasks keep their rows when the list doesn't fit.
    try testing.expect(o.applyTodo("set", "One\tTwo\tThree\tFour [after none]\tFive\tSix [after none]"));
    try testing.expect(o.applyTodo("at", "1\t4\t6"));
    try Panel.expect(&surface, list, &plain_buf, 5,
        \\Tasks 0/6 · 3 running
        \\▸ One
        \\· Two
        \\▸ Four
        \\▸ Six
    );
    // Every width draws, down to a sliver.
    for (1..40) |cols| try drawTodoPanel(try surface.begin(.{ .cols = cols, .rows = 5 }), list, 5, .{});
}

test "todo add and remove preserve state, shift dependencies, and validate atomically" {
    const testing = std.testing;
    var out_buf: [8192]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator };
    defer o.deinit();
    const list = &o.tty.todo;

    // Adding to an empty list loads it and makes item 1 active.
    try testing.expect(o.applyTodo("add", "First\tSecond"));
    try testing.expectEqual(@as(usize, 2), list.count);
    try testing.expect(list.state(0) == .active and list.state(1) == .waiting);

    // Finish item 1 and start item 2; add preserves existing state and chains by default.
    try testing.expect(o.applyTodo("at", "2"));
    try testing.expect(o.applyTodo("add", "- Third\tFourth [after 1]"));
    try testing.expectEqual(@as(usize, 4), list.count);
    try testing.expect(list.state(0) == .done and list.state(1) == .active);
    try testing.expectEqualStrings("Third", list.items[2].slice());
    try testing.expectEqual(plan_mod.bit(1), list.items[2].after);
    try testing.expectEqual(plan_mod.bit(0), list.items[3].after);
    try testing.expect(list.state(3) == .ready);

    // Adding to a finished list reopens it without marking the new item active.
    try testing.expect(o.applyTodo("done", ""));
    try testing.expect(list.done);
    try testing.expect(o.applyTodo("add", "Follow-up"));
    try testing.expect(!list.done);
    try testing.expectEqual(@as(usize, 5), list.count);
    try testing.expect(list.state(4) == .ready and list.active == 0);

    // Invalid add (bad [after], empty/ANSI-only label, >12 total) changes nothing.
    try testing.expect(!o.applyTodo("add", "Bad [after 6]"));
    try testing.expect(!o.applyTodo("add", "Ok\t\x1b[31m\x07"));
    try testing.expect(!o.applyTodo("add", "a\tb\tc\td\te\tf\tg\th"));
    try testing.expectEqual(@as(usize, 5), list.count);
    try testing.expect(!o.applyTodo("remove", ""));
    try testing.expect(!o.applyTodo("remove", "0"));
    try testing.expect(!o.applyTodo("remove", "2\t6"));
    try testing.expectEqual(@as(usize, 5), list.count);

    // Removing the middle of a straight chain keeps it unbranched.
    try testing.expect(o.applyTodo("set", "A\tB\tC\tD"));
    try testing.expect(o.applyTodo("at", "3"));
    try testing.expect(o.applyTodo("remove", "2"));
    try testing.expectEqual(@as(usize, 3), list.count);
    try testing.expect(!list.branched());
    try testing.expectEqualStrings("A", list.items[0].slice());
    try testing.expectEqualStrings("C", list.items[1].slice());
    try testing.expectEqualStrings("D", list.items[2].slice());
    try testing.expect(list.state(0) == .done and list.state(1) == .active and list.state(2) == .waiting);

    // Removing one branch in a DAG drops redundant transitive ancestor bits.
    try testing.expect(o.applyTodo("set", "Bridge\tCore\tFrontend [after 1]\tVerify [after 2 3]"));
    try testing.expect(o.applyTodo("at", "2\t3"));
    try testing.expect(o.applyTodo("remove", "3"));
    try testing.expectEqual(@as(usize, 3), list.count);
    try testing.expect(!list.branched());
    try testing.expect(list.state(0) == .done and list.state(1) == .active and list.state(2) == .waiting);

    // Explicit [after none] stays independent when an earlier root is removed.
    try testing.expect(o.applyTodo("set", "Root\tParallel [after none]\tAfterRoot [after 1]"));
    try testing.expect(o.applyTodo("remove", "1"));
    try testing.expectEqual(@as(usize, 2), list.count);
    try testing.expectEqual(@as(u16, 0), list.items[0].after);
    try testing.expectEqual(@as(u16, 0), list.items[1].after);

    // Removing the last unfinished task marks the list done; removing all clears it.
    try testing.expect(o.applyTodo("set", "One\tTwo"));
    try testing.expect(o.applyTodo("at", "2"));
    try testing.expect(o.applyTodo("remove", "2\t2"));
    try testing.expect(list.done and list.count == 1);
    try testing.expect(o.applyTodo("remove", "1"));
    try testing.expectEqual(@as(usize, 0), list.count);
    try testing.expect(!list.done and list.active == 0 and list.finished == 0);
    try testing.expect(!o.applyTodo("remove", "1"));
}

test "running tasks animate from pictures the terminal already holds" {
    const testing = std.testing;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out.writer, &fds);
    defer freeComposer(&ed, fds);
    var pictures = tui.Pictures.init(testing.allocator, true);
    defer pictures.deinit();
    var o: Output = .{ .mode = .tty, .out = &out.writer, .err = &out.writer, .allocator = testing.allocator, .composer = &ed, .pictures = &pictures };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 80, .rows = 24 };
    try o.beginTurn();
    try Output.childProgress(&o, "todo\t10\tset\tFirst\tSecond [after none]\tThird");
    try Output.childProgress(&o, "todo\t10\tat\t1\t2");
    try o.showLive();
    const upload = "\x1b_Ga=t";
    const placeholder = "\u{10eeee}";
    try testing.expectEqual(1, std.mem.count(u8, out.written(), upload));
    // Two tasks sharing an animation upload only the visible frame.
    // Both use two cells, with no escapes among the rows.
    try testing.expectEqual(4, std.mem.count(u8, liveFrame(&ed), placeholder));
    try testing.expect(std.mem.find(u8, liveFrame(&ed), "\x1b_G") == null);

    // Only a new frame needs pixels; returning to a held frame costs none.
    const first = o.tty.now;
    var sent = out.written().len;
    o.tty.now += pulse.step_ms;
    try o.showLive();
    try testing.expectEqual(1, std.mem.count(u8, out.written()[sent..], upload));
    sent = out.written().len;
    o.tty.now = first;
    try o.showLive();
    try testing.expectEqual(4, std.mem.count(u8, out.written()[sent..], placeholder));
    try testing.expect(std.mem.find(u8, out.written()[sent..], "\x1b_G") == null);
    try testing.expect(std.mem.find(u8, out.written()[sent..], "Third") == null);

    // A clear takes the pictures with it, so they go up again.
    o.forgetUploads();
    sent = out.written().len;
    try o.showLive();
    try testing.expectEqual(1, std.mem.count(u8, out.written()[sent..], upload));

    // Parallel branches get their own marks, independent of the model phase.
    try testing.expect(o.applyTodo("set", "Read source\tRun tests [after none]"));
    try testing.expect(o.applyTodo("at", "1\t2"));
    sent = out.written().len;
    try o.showLive();
    try testing.expectEqual(2, std.mem.count(u8, out.written()[sent..], upload));
    try testing.expectEqual(4, std.mem.count(u8, liveFrame(&ed), placeholder));

    // The model's own phase wears them too, before its name in the frame.
    try testing.expect(!o.toggleTodo());
    for ([_]Phase{ .waiting, .thinking, .retrying }) |phase| {
        o.tty.phase = phase;
        try o.showLive();
        try testing.expectEqual(2, std.mem.count(u8, liveFrame(&ed), placeholder));
        try testing.expect(std.mem.find(u8, liveFrame(&ed), "\x1b_G") == null);
        try testing.expect(std.mem.find(u8, liveFrame(&ed), if (phase == .retrying) "retrying in" else phase.label()) != null);
    }
    o.tty.phase = null;
    try testing.expect(o.toggleTodo());

    // What settles into scrollback stands still.
    sent = out.written().len;
    try o.commitTodo();
    try testing.expect(std.mem.find(u8, out.written()[sent..], "▸") != null);

    // Completion animates only in the live panel. Scrollback keeps a check.
    o.finishTodo();
    try o.showLive();
    try testing.expectEqual(2, std.mem.count(u8, liveFrame(&ed), placeholder));
    sent = out.written().len;
    try o.commitTodo();
    try testing.expect(std.mem.find(u8, out.written()[sent..], "✓") != null);
    try testing.expect(std.mem.find(u8, out.written()[sent..], placeholder) == null);
}

test "browser globe uploads read and act frames once and falls back when idle" {
    const testing = std.testing;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out.writer, &fds);
    defer freeComposer(&ed, fds);
    var pictures = tui.Pictures.init(testing.allocator, true);
    defer pictures.deinit();
    var o: Output = .{ .mode = .tty, .out = &out.writer, .err = &out.writer, .allocator = testing.allocator, .composer = &ed, .pictures = &pictures };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 80, .rows = 24 };
    try o.beginTurn();

    // Reading uploads cyan globe frames once and places a 2-cell placeholder.
    try Output.childProgress(&o, "browser\t1\t0\tstart\tread\t\t");
    const upload = "\x1b_Ga=t";
    const placeholder = "\u{10eeee}";
    try testing.expectEqual(Browsing.read_frames.len, std.mem.count(u8, out.written(), upload));
    try testing.expectEqual(2, std.mem.count(u8, liveFrame(&ed), placeholder));

    const sent = out.written().len;
    o.tty.now += Browsing.globe_step_ms;
    try o.showLive();
    try testing.expectEqual(2, std.mem.count(u8, out.written()[sent..], placeholder));
    try testing.expect(std.mem.find(u8, out.written()[sent..], "\x1b_G") == null);

    // Acting uploads the orange globe frame set.
    try Output.childProgress(&o, "browser\t1\t0\tdone\tread\t1\t\t1\texample.test\tExample\t");
    try Output.childProgress(&o, "browser\t2\t0\tstart\tclick\t1\t\"Go\"");
    try testing.expectEqual(Browsing.read_frames.len + Browsing.act_frames.len, std.mem.count(u8, out.written(), upload));
    try testing.expectEqual(2, std.mem.count(u8, liveFrame(&ed), placeholder));

    // A failed call restores the static `✗` glyph without a globe placeholder.
    try Output.childProgress(&o, "browser\t2\t0\tdone\tclick\t1\t\"Go\"\t0\t\t\tdisabled");
    try testing.expectEqual(0, std.mem.count(u8, liveFrame(&ed), placeholder));
    try testing.expect(std.mem.find(u8, liveFrame(&ed), "✗") != null);
}

test "todo panel respects row budgets across normal, short, tiny, resized, and hidden states" {
    const testing = std.testing;
    var out_buf: [65536]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var plain_buf: [65536]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator, .composer = &ed };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 80, .rows = 24 };

    try o.beginTurn();
    try o.emit(.{ .tool_start = .{ .id = "t1", .name = "execute", .arguments = "{}", .display = "zig build test" } });
    try Output.childProgress(&o, "todo\t10\tset\tFirst\tSecond\tThird");
    try Output.childProgress(&o, "todo\t10\tat\t3");
    const normal = plainText(liveFrame(&ed), &plain_buf);
    try expectPlain(normal, "zig build test");
    try expectPlain(normal, "Tasks 2/3");
    try expectPlain(normal, "⠋ Third");
    try expectPlain(normal, "Ask…");

    // Short screen (draft=4 with chrome, live=1, left=1 -> height=6): compacts to one Tasks X/Y · label line.
    o.tty.screen_override = .{ .cols = 80, .rows = 6 };
    try o.prepare();
    try o.showLive();
    const compact = plainText(liveFrame(&ed), &plain_buf);
    try expectPlain(compact, "zig build test");
    try expectPlain(compact, "Tasks 2/3 · Third");
    try expectPlain(compact, "Ask…");

    // Tiny screen (draft=4 with chrome, live=1 -> height=5): live row and composer win, todo drops out.
    o.tty.screen_override = .{ .cols = 80, .rows = 5 };
    try o.prepare();
    try o.showLive();
    const tiny = plainText(liveFrame(&ed), &plain_buf);
    try expectPlain(tiny, "zig build test");
    try expectPlain(tiny, "Ask…");
    try testing.expect(std.mem.find(u8, tiny, "Tasks 2/3") == null);

    // Hidden via /todo toggle suppresses live panel without clearing state.
    o.tty.screen_override = .{ .cols = 80, .rows = 24 };
    try testing.expect(!o.toggleTodo());
    try o.prepare();
    try o.showLive();
    const hidden = plainText(liveFrame(&ed), &plain_buf);
    try testing.expect(std.mem.find(u8, hidden, "Tasks 2/3") == null);
    try testing.expectEqual(@as(usize, 3), o.todoCount());

    // Long list windows around the current item.
    try testing.expect(o.toggleTodo());
    try Output.childProgress(&o, "todo\t10\tset\tT1\tT2\tT3\tT4\tT5\tT6\tT7\tT8\tT9\tT10\tT11\tT12");
    try Output.childProgress(&o, "todo\t10\tat\t8");
    o.tty.screen_override = .{ .cols = 80, .rows = 10 };
    try o.prepare();
    try o.showLive();
    const windowed = plainText(liveFrame(&ed), &plain_buf);
    try expectPlain(windowed, "Tasks 7/12");
    try expectPlain(windowed, "⠋ T8");
    try expectPlain(windowed, "Ask…");

    // Many live rows on a 24-row screen still keep the compact task line.
    o.tty.screen_override = .{ .cols = 80, .rows = 24 };
    var idx_buf: [16]u8 = undefined;
    for (0..24) |i| {
        const id = std.fmt.bufPrint(&idx_buf, "m{d}", .{i}) catch unreachable;
        try o.emit(.{ .tool_start = .{ .id = id, .name = "execute", .arguments = "{}", .display = "work" } });
    }
    try o.showLive();
    const crowded = plainText(liveFrame(&ed), &plain_buf);
    try testing.expect(ed.region().height <= 24);
    try expectPlain(crowded, "work");
    try expectPlain(crowded, "Tasks 7/12 · T8");
    try expectPlain(crowded, "Ask…");

    // A list that sits still earns a nudge, less often each time.
    {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        try testing.expect(o.applyTodo("set", "First\tSecond"));
        for ([_]bool{ false, false, true, false, true, false, false, false, true }) |wanted|
            try testing.expectEqual(wanted, try o.todoNudge(a) != null);
        try testing.expect(o.applyTodo("at", "2"));
        try testing.expect(try o.todoNudge(a) == null);
        try testing.expect(try o.todoNudge(a) == null);
        try testing.expect(std.mem.find(u8, (try o.todoNudge(a)).?, "2/2, \"Second\"") != null);
        o.finishTodo();
        try testing.expect(o.tty.todo.done);
        for (0..4) |_| try testing.expect(try o.todoNudge(a) == null);
    }
    // clearTodo resets state for /new.
    o.clearTodo();
    try testing.expectEqual(@as(usize, 0), o.todoCount());
}

test "tool labels title-case everywhere a person reads them" {
    const testing = std.testing;
    for ([_][2][]const u8{
        .{ "bash", "Bash" },
        .{ "execute", "Execute" },
        .{ "search", "Search" },
        .{ "read_file", "Read" },
        .{ "edit_file", "Edit" },
        .{ "write_file", "Write" },
        .{ "delete_file", "Delete" },
        .{ "file", "File" },
        .{ "file_search", "File Search" },
        .{ "bash_input", "Bash Input" },
        .{ "web_search", "Web Search" },
        .{ "read_code", "Read" },
        .{ "patch_file", "Patch" },
        .{ "subagent review", "Subagent Review" },
        .{ "mcp__lsp--api", "MCP LSP API" },
        // Casing somebody already chose survives.
        .{ "Skill", "Skill" },
        .{ "readFile", "ReadFile" },
        .{ "  bash  ", "Bash" },
        .{ "", "" },
    }) |case| {
        var buf: [64]u8 = undefined;
        @memcpy(buf[0..case[0].len], case[0]);
        try testing.expectEqualStrings(case[1], toolLabel(buf[0..case[0].len]));
    }

    var out_buf: [32768]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var plain_buf: [32768]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 80, .rows = 24 };

    // A `!` command, an ordinary tool, and a settled row long enough to
    // wrap, which draws its name away from the one-line path.
    try o.beginCommand("git status");
    try o.endCommand("clean\n");
    try o.emit(.{ .tool_start = .{ .id = "1", .name = "search", .arguments = "{}", .display = "editing a file" } });
    try o.emit(.{ .tool_end = .{ .id = "1", .name = "search", .ok = true, .output = "noise" } });
    try o.emit(.{ .tool_start = .{ .id = "2", .name = "read_file", .arguments = "{}", .display = "src/ui/output.zig and enough detail that the settled row wraps onto a second line here" } });
    try o.emit(.{ .tool_end = .{ .id = "2", .name = "read_file", .ok = true, .output = "noise" } });
    try o.emit(.done);
    const rendered = plainText(out.buffered(), &plain_buf);
    try expectPlain(rendered, "Bash  git status");
    try expectPlain(rendered, "✓ Search  editing a file");
    try expectPlain(rendered, "✓ Read  src/ui/output.zig");
    for ([_][]const u8{ "read_file", "Read File", "✓ search", "bash  git" }) |raw|
        try testing.expectEqual(@as(?usize, null), std.mem.find(u8, rendered, raw));

    // The headless log reads the same way, failures and subagents included.
    out = Writer.fixed(&out_buf);
    err = Writer.fixed(&err_buf);
    o.mode = .text;
    try o.emit(.{ .tool_start = .{ .id = "3", .name = "bash", .arguments = "{}", .display = "zig build" } });
    try o.emit(.{ .tool_end = .{ .id = "3", .name = "read_file", .ok = false, .output = "nope\n[exited with code 1]" } });
    // Muse reports some tools with no detail beyond their machine name,
    // which isn't detail at all once the label has said it.
    try o.emit(.{ .tool_start = .{ .id = "5", .name = "edit_file", .arguments = "", .display = "edit_file" } });
    try o.emit(.{ .agent_start = .{ .depth = 1, .label = "inspect parser" } });
    try o.emit(.{ .agent_end = .{ .depth = 1, .ok = true, .elapsed_ms = 1200, .label = "inspect parser" } });
    try testing.expectEqualStrings("[Bash] zig build\n[Read failed] nope\n[Edit]\n  [Subagent] inspect parser\n  [Subagent done 1.2s] inspect parser\n", err.buffered());

    // JSON is for machines, so its name doesn't move.
    out = Writer.fixed(&out_buf);
    o.mode = .json;
    try o.emit(.{ .tool_start = .{ .id = "4", .name = "read_file", .arguments = "{}", .display = "src/a.zig" } });
    try testing.expect(std.mem.find(u8, out.buffered(), "\"name\":\"read_file\"") != null);
}

test "quant meters interpolate by percentile and share colors for ties" {
    const scores = [_]f64{ 0.35, 0.34, 0.33, 0.32, 0.31, 0.30, 0.29, 0.28, 0.27 };
    try std.testing.expectEqual([3]u8{ 48, 205, 139 }, Output.findTint(&scores, 0.35).rgb);
    try std.testing.expectEqual([3]u8{ 95, 208, 121 }, Output.findTint(&scores, 0.34).rgb);
    try std.testing.expectEqual([3]u8{ 239, 82, 92 }, Output.findTint(&scores, 0.27).rgb);
    try std.testing.expectEqual([3]u8{ 245, 206, 88 }, Output.findTint(&.{ 0.2, 0.2 }, 0.2).rgb);
}

test "quant meter length uses only the displayed query range" {
    const scores = [_]f64{ 0.35, 0.34, 0.33 };
    try std.testing.expectEqual(7, Output.findFill(&scores, 0.35, 7));
    try std.testing.expectEqual(4, Output.findFill(&scores, 0.34, 7));
    try std.testing.expectEqual(1, Output.findFill(&scores, 0.33, 7));
    try std.testing.expectEqual(7, Output.findFill(scores[1..], 0.34, 7));
    try std.testing.expectEqual(7, Output.findFill(&.{ 0.2, 0.2 }, 0.2, 7));
}

test "quant terminal details show thin meters under Find" {
    var buf: [16384]u8 = undefined;
    var plain: [16384]u8 = undefined;
    var out = Writer.fixed(&buf);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &out, .allocator = std.testing.allocator };
    defer o.deinit();
    try o.emit(.{ .tool_start = .{ .id = "1", .name = "execute", .arguments = "{}", .display = "Find \"token\"" } });
    try o.emit(.{ .tool_end = .{ .id = "1", .name = "execute", .ok = true, .output = "Find \"token\"\n  0.46   auth.zig:1  token\n  0.342  app.zig:2  token\n[quant: 2 chunks from 2 files]\n" } });
    const rendered = plainText(out.buffered(), &plain);
    try expectPlain(rendered, "─────── 0.46   auth.zig:1");
    try expectPlain(rendered, "─────── 0.342  app.zig:2");
}

test "the terminal keeps the conversation and failure tails, not machinery" {
    const testing = std.testing;
    var out_buf: [16384]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var plain_buf: [16384]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator };
    defer o.deinit();

    try o.emit(.{ .reasoning = "secret chain of thought" });
    try o.emit(.{ .reasoning = " still secret" });
    try o.emit(.{ .text = "\n\nLooking." });
    try o.emit(.{ .tool_start = .{ .id = "1", .name = "execute", .arguments = "{}", .display = "ls src …" } });
    try o.emit(.{ .agent_start = .{ .depth = 1, .label = "inspect parser" } });
    try o.emit(.{ .agent_end = .{ .depth = 1, .ok = true, .elapsed_ms = 1200, .label = "inspect parser" } });
    try o.emit(.{ .tool_end = .{ .id = "1", .name = "execute", .ok = true, .output = "successful noise\n" } });
    try o.emit(.{ .reasoning = "more secret" });
    try o.emit(.{ .tool_start = .{ .id = "2", .name = "execute", .arguments = "{}", .display = "zig build" } });
    try o.emit(.{ .tool_end = .{ .id = "2", .name = "execute", .ok = false, .output = "old one\nold two\nsrc/a.zig:1: error: nope\n  const x = y;\n[exited with code 3]" } });
    try o.emit(.{ .text = "Fixed." });
    try o.emit(.done);

    const rendered = plainText(out.buffered(), &plain_buf);
    for ([_][]const u8{ "secret", "successful noise", "old one", "old two" }) |hidden| {
        try testing.expectEqual(@as(?usize, null), std.mem.find(u8, rendered, hidden));
    }
    try expectPlain(rendered, "  ⠋ thinking…");
    try expectPlain(rendered, "  ● Looking.\n");
    try expectPlain(rendered, "  ⠋ Execute  ls src …");
    try expectPlain(rendered, "    ⠋ Subagent\n      inspect parser");
    try expectPlain(rendered, "    ✓ Subagent · 1.2s\n      inspect parser\n");
    try expectPlain(rendered, "  ✓ Execute  ls src …\n");
    // The reply first appears live, then commits in the same place.
    try expectPlain(rendered, "  ✗ Execute  zig build\n    ┃ … src/a.zig:1: error: nope\n    ┃ const x = y;\n    ┃ [exited with code 3]\n\n  ● Fixed.");
    try testing.expect(std.mem.endsWith(u8, rendered, "  ● Fixed.\n\n"));
}

test "interrupted turns defer to the notice and machine events stay complete" {
    const testing = std.testing;
    var out_buf: [16384]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var plain_buf: [16384]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator };
    defer o.deinit();

    try o.emit(.done);
    try testing.expectEqualStrings("", out.buffered());
    try o.emit(.{ .reasoning = "working" });
    try o.finishTurn();
    // Nothing but thinking is still an empty turn.
    try testing.expect(std.mem.find(u8, plainText(out.buffered(), &plain_buf), "\n") == null);

    out = Writer.fixed(&out_buf);
    try o.emit(.{ .text = "Working" });
    try o.emit(.{ .tool_start = .{ .id = "1", .name = "execute", .arguments = "{}", .display = "zig build" } });
    try o.emit(.{ .tool_end = .{ .id = "1", .name = "execute", .ok = false, .output = "half a log\n[interrupted by the user]" } });
    // Calls that never ran never started a row, either.
    try o.emit(.{ .tool_end = .{ .id = "2", .name = "execute", .ok = false, .output = "[interrupted by the user before it ran]" } });
    try o.emit(.{ .notice = "interrupted" });
    try o.finishTurn();
    const rendered = plainText(out.buffered(), &plain_buf);
    try expectPlain(rendered, "  ● Working\n");
    try expectPlain(rendered, "  ⠋ Execute  zig build");
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, rendered, "✗ Execute"));
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, rendered, "[interrupted by"));
    try testing.expect(std.mem.endsWith(u8, rendered, "\n  ! interrupted\n\n"));
    // The blank owed to the tool left with it; the notice brought one.
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, rendered, "\n\n! interrupted"));

    out = Writer.fixed(&out_buf);
    o.mode = .json;
    try o.emit(.{ .reasoning = "full reasoning" });
    try o.emit(.{ .tool_end = .{ .id = "1", .name = "execute", .ok = true, .output = "full output\n" } });
    try testing.expect(std.mem.find(u8, out.buffered(), "full reasoning") != null);
    try testing.expect(std.mem.find(u8, out.buffered(), "full output") != null);
}

test "replies sit on a soft shade once the terminal says its background" {
    const testing = std.testing;
    var buf: [32768]u8 = undefined;
    var out = Writer.fixed(&buf);
    theme.setShading(.rgb);
    defer theme.setShading(.indexed);
    var terminal_color: ?[3]u8 = null;
    var o: Output = .{ .mode = .tty, .out = &out, .err = &out, .allocator = testing.allocator, .background_color = &terminal_color };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 40, .rows = 24 };
    const bg = "48;2;23;29;30";
    try o.emit(.{ .text = "Plain.\n" });
    try testing.expect(std.mem.find(u8, out.buffered(), "48;2;") == null);
    terminal_color = .{ 16, 20, 21 };
    try o.emit(.{ .text = "Intro.\n\nMore.\n## Next\nBody.\n\n---\nLast" });
    // The live row is shaded before it settles, so it doesn't flash.
    try testing.expect(std.mem.find(u8, o.tty.live_frame.?.written(), bg) != null);
    try o.emit(.done);

    var md = tui.Markdown.init(testing.allocator);
    defer md.deinit();
    var shaded: std.ArrayList(u8) = .empty;
    defer shaded.deinit(testing.allocator);
    var lines = std.mem.splitScalar(u8, "Intro.\n\nMore.\n## Next\nBody.\n\n---\nLast", '\n');
    while (lines.next()) |line| if (try md.push(Output.contentCols(40), line, false)) |block| {
        const rows = try o.drawBlockAt(40, block, @intFromBool(block.blank_before), false);
        var it = std.mem.splitScalar(u8, try o.frameBytes(), '\n');
        for (0..rows) |_| try shaded.append(testing.allocator, if (std.mem.find(u8, it.next().?, bg) != null) '#' else '.');
    };
    // Intro, its gap, More | clear gap, Next, Body | gap, rule | Last.
    try testing.expectEqualStrings("###.##..#", shaded.items);
}

test "numbered reply headings connect through paragraphs, bullets and code" {
    const testing = std.testing;
    var buf: [16384]u8 = undefined;
    var plain: [16384]u8 = undefined;
    var out = Writer.fixed(&buf);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &out, .allocator = testing.allocator };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 60, .rows = 24 };
    try o.emit(.{ .text = "Intro\n\n### 26. Flight recorder\n\nRecord events.\n\n- Commands\n\n" });
    try o.emit(.{ .text = "### 27. Assertions\n\n```text\nNo libc\n```\n\n### 28. Cost\n\n## Summary\nDone." });
    try o.emit(.done);
    const shown = plainText(out.buffered(), &plain);
    try expectPlain(shown, "  ● 26. Flight recorder\n  │ Record events.\n  │\n  │ • Commands\n  │\n  ● 27. Assertions\n  │ │ text\n  │ │ No libc\n  │\n  ● 28. Cost\n    Summary\n    Done.");
}

test "assistant Markdown renders as blocks, not markers" {
    const testing = std.testing;
    if (transcriptCols() < 60) return;
    var out_buf: [16384]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var plain_buf: [16384]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator };
    defer o.deinit();

    try o.emit(.{ .text =
        \\# Title
        \\
        \\
        \\
        \\Some **bold** and `code` and [docs](https://x.test) and \*literal\*.
        \\Identifiers like plain_snake_case stay literal, ~~old~~ doesn't.
        \\
        \\
        \\
        \\## Details ##
        \\- [x] shipped
        \\- [ ] next
        \\  - nested
        \\1. first
        \\> quoted **words**
        \\---
        \\```zig
        \\const x = 1;
        \\
        \\
        \\const y = 2;
        \\```
        \\| a | b |
        \\|---|---|
        \\| 1 | 2 |
        \\
        \\    indented = true
        \\
        \\
    });
    try o.emit(.{ .text = "\n\x1b[31mhostile\x1b]8;;https://evil\x07 text\n\x1b[2J" });
    try o.emit(.done);

    // The Canvas dropped the escapes, so none of them reached the wire.
    try testing.expect(std.mem.find(u8, out.buffered(), "\x1b]8;;https://x.test\x1b\\") != null);
    try testing.expect(std.mem.find(u8, out.buffered(), "\x1b]8;;https://evil") == null);
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, out.buffered(), "\x1b[2J"));
    try testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, out.buffered(), 0x07));
    const rendered = plainText(out.buffered(), &plain_buf);
    // A heading binds to its section however many blanks the model sent
    // after it, while three blanks elsewhere make one paragraph break.
    try expectPlain(rendered, "  ● Title\n    Some bold and code and docs (https://x.test) and *literal*.\n");
    try expectPlain(rendered, "    Identifiers like plain_snake_case stay literal, o\u{336}l\u{336}d\u{336} doesn't.\n\n    Details\n    ✓ shipped\n    ○ next\n      ◦ nested\n  ● 1. first\n  │ │ quoted words\n    ──────");
    try expectPlain(rendered, "    │ zig\n    │ const x = 1;\n\n    │ const y = 2;\n    a  b\n    ━  ━\n    1  2\n\n    │ indented = true\n");
    try expectPlain(rendered, "hostile");
}

test "prose and lists wrap on words at the measure" {
    const testing = std.testing;
    // Stdout isn't a terminal under the test runner, so size() falls
    // back to 80 and the usable measure is 79. Anything else is a
    // developer running the binary directly; don't pin breaks there.
    if (transcriptCols() != 79) return;
    var out_buf: [16384]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var plain_buf: [16384]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator };
    defer o.deinit();

    try o.emit(.{ .text = "Word wrapping should keep every complete word together when a long assistant line reaches the edge of the terminal\n" ++
        "- an item with enough words that its continuation has to line up under the text rather than the marker itself\n" });
    try o.emit(.{ .@"error" = "The provider refused the request because the configured endpoint did not answer in time" });
    try o.emit(.done);

    const rendered = plainText(out.buffered(), &plain_buf);
    try expectPlain(rendered, "  ● Word wrapping should keep every complete word together when a long\n    assistant line reaches the edge of the terminal\n");
    try expectPlain(rendered, "    • an item with enough words that its continuation has to line up under the\n      text rather than the marker itself\n");
    try expectPlain(rendered, "\n  ✗ The provider refused the request because the configured endpoint did not\n    answer in time\n\n");
}

test "activity gets room after narration and failure tails wrap" {
    const testing = std.testing;
    if (transcriptCols() != 79) return;
    var out_buf: [16384]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var plain_buf: [16384]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator };
    defer o.deinit();

    // A tool-first turn owes no blank to anybody.
    try o.emit(.{ .tool_start = .{ .id = "1", .name = "execute", .arguments = "{}", .display = "zig build" } });
    try o.emit(.{ .tool_end = .{ .id = "1", .name = "execute", .ok = false, .output = "src/renderer.zig:123: error: the compiler diagnostic is much longer than a narrow terminal can show\n[exited with code 3]" } });
    try o.emit(.done);
    try o.emit(.{ .text = "Trying again.\n" });
    try o.emit(.{ .tool_start = .{ .id = "2", .name = "execute", .arguments = "{}", .display = "one" } });
    try o.emit(.{ .tool_end = .{ .id = "2", .name = "execute", .ok = true, .output = "noise" } });
    try o.emit(.{ .tool_start = .{ .id = "3", .name = "execute", .arguments = "{}", .display = "two" } });
    try o.emit(.{ .tool_end = .{ .id = "3", .name = "execute", .ok = false, .output = "word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word \n[exited with code 3]" } });
    try o.emit(.done);

    const rendered = plainText(out.buffered(), &plain_buf);
    try testing.expect(std.mem.startsWith(u8, rendered, "  ⠋ Execute  zig build"));
    try expectPlain(rendered, "  ✗ Execute  zig build\n    ┃ src/renderer.zig:123: error: the compiler diagnostic is much longer than\n    ┃ a narrow terminal can show\n    ┃ [exited with code 3]\n\n");
    // One blank after narration, then tools stay tight among themselves.
    try expectPlain(rendered, "  ● Trying again.\n\n  ⠋ Execute  one");
    try expectPlain(rendered, "  ✓ Execute  one\n  ⠋ Execute  two");
    // Wrapped diagnostic and exit status, plus the huge line capped at
    // three rows and its exit status: seven railed rows and no flood.
    try testing.expectEqual(@as(usize, 7), std.mem.count(u8, rendered, "┃"));
}

test "the unterminated line stays live and commits when the turn moves on" {
    const testing = std.testing;
    var out_buf: [16384]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var plain_buf: [16384]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator };
    defer o.deinit();

    try o.emit(.{ .reasoning = "thinking" });
    try o.emit(.{ .text = "partial-" });
    try testing.expect(std.mem.find(u8, out.buffered(), "partial-") != null);
    // Markers still streaming in style what follows instead of showing.
    try o.emit(.{ .text = "done and **bol" });
    var rendered = plainText(out.buffered(), &plain_buf);
    try expectPlain(rendered, "partial-done and bol");
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, rendered, "**"));
    try o.emit(.{ .text = "d**\nNext" });
    try o.emit(.{ .tool_start = .{ .id = "1", .name = "execute", .arguments = "{}", .display = "ls" } });
    try o.emit(.{ .tool_end = .{ .id = "1", .name = "execute", .ok = true, .output = "noise" } });
    // A tool flushes the pending line, and done flushes the tail.
    try o.emit(.{ .text = "tail without newline **unclosed" });
    try o.emit(.done);

    rendered = plainText(out.buffered(), &plain_buf);
    try expectPlain(rendered, "  ● partial-done and bold\n    Next");
    try expectPlain(rendered, "    Next\n\n  ⠋ Execute  ls");
    try expectPlain(rendered, "  ✓ Execute  ls\n");
    // Once committed, an unclosed marker reads literally again.
    try expectPlain(rendered, "\n  ● tail without newline **unclosed\n\n");
}

test "streamed SVG diagrams commit through the transcript" {
    const testing = std.testing;
    if (transcriptCols() < 60) return;
    var out_buf: [32768]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var plain_buf: [32768]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator };
    defer o.deinit();

    // Chunks split the opener, the source, and the closing fence.
    try o.emit(.{ .text = "Before the diagram.\n\n```sv" });
    try o.emit(.{ .text = "g\n<!DOCTYPE svg PUBLIC \"-//W3C//EN\" \"http://example.com/x.dtd\">\n<svg viewBox=\"0 0 10 10\"><rect width=\"10\"" });
    try o.emit(.{ .text = " height=\"10\" fill=\"#ff0000\"/></svg>\n``" });
    try o.emit(.{ .text = "`\n\nPlain text after it.\n\n```svg\n<svg viewBox=\"0 0 1 1\">" });
    try o.emit(.done);

    const rendered = plainText(out.buffered(), &plain_buf);
    try testing.expect(std.mem.find(u8, out.buffered(), "255;0;0") != null);
    const before = std.mem.find(u8, rendered, "  ● Before the diagram.").?;
    const diagram = std.mem.find(u8, rendered, "█").?;
    const after = std.mem.find(u8, rendered, "Plain text after it.").?;
    try testing.expect(before < diagram and diagram < after);
    // The unfinished diagram wasn't swallowed; done flushed it as code.
    try expectPlain(rendered, "│ svg\n    │ <svg viewBox=\"0 0 1 1\">");
}

test "panel clicks switch views and retain the tab across a wider journal replay" {
    const t = std.testing;
    var out_buf: [32768]u8 = undefined;
    var plain_buf: [32768]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out, &fds);
    defer freeComposer(&ed, fds);
    ed.term.options.mouse = true;
    var o: Output = .{ .mode = .tty, .out = &out, .err = &out, .allocator = t.allocator, .composer = &ed };
    defer o.deinit();
    const screen: tui.Size = .{ .cols = 50, .rows = 24 };
    o.tty.screen = screen;
    const cols = screen.usable();
    const left = cols - Output.contentCols(cols);
    const md = o.markdownOf();
    for ([_][]const u8{ "```panels", "# 7d", "## chart: CPU", "sample: 12", "## RAM", "first", "# 30d", "## chart: CPU", "sample: 42", "## RAM", "second", "extra" }) |line| {
        try t.expect(try md.push(45, line, false) == null);
    }
    const block = (try md.push(45, "```", false)).?;
    try o.record(.{ .block = .{ .block = block, .source = md.source.items, .top = 1, .gutter = false } });
    try o.planRow(.{ .text = "After it" });
    const initial = try o.composePage(screen);
    try expectPlain(plainText(initial.bytes, &plain_buf), "sample");
    try t.expectEqual(5, initial.rows);
    out.end = 0;
    try o.pointer(screen, .{ .above = 3, .visible = 20, .hover_col = left + 7 });
    try expectPlain(plainText(out.buffered(), &plain_buf), "RAM");
    const tab_cells = o.canvasOf().cells.items[2 * cols + left ..];
    for (tab_cells[6..11]) |cell| try t.expect(cell.style.reverse and cell.style.fg == .cyan);
    try t.expect(!tab_cells[5].style.reverse);
    const hover = out.end;
    try o.pointer(screen, .{ .above = 3, .visible = 20, .hover_col = left + 8 });
    try t.expectEqual(hover, out.end);
    try o.pointer(screen, .{ .above = null, .visible = 20 });
    try expectPlain(plainText(out.buffered()[hover..], &plain_buf), "RAM");
    try o.pointer(screen, .{ .above = 3, .visible = 20, .click = true, .click_col = left + 7 });
    try expectPlain(plainText(out.buffered(), &plain_buf), "first");
    out.end = 0;
    try o.pointer(screen, .{ .above = 4, .visible = 20, .click = true, .click_col = left + 6 });
    const painted = plainText(out.buffered(), &plain_buf);
    try expectPlain(painted, "second");
    try expectPlain(painted, "After it");
    const wide = plainText((try o.composePage(.{ .cols = 100, .rows = 24 })).bytes, &plain_buf);
    try expectPlain(wide, "42");
    try expectPlain(wide, "second");
    const narrow = plainText((try o.composePage(screen)).bytes, &plain_buf);
    try expectPlain(narrow, "extra");
    try t.expect(std.mem.find(u8, narrow, "sample") == null);
}

test "a streamed bar chart commits and its journal copy redraws narrower" {
    const testing = std.testing;
    var out_buf: [32768]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var plain_buf: [32768]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 81, .rows = 24 };

    try o.emit(.{ .text = "Results.\n\n```cha" });
    try o.emit(.{ .text = "rt\ntitle: Parse time\nunit: ms\nbetter: lower\nbaseline: 142.0 ±3.1\nsimd scan: 98.2 ±1.5 kept\narena reuse: 141.0 dropped\n``" });
    try o.emit(.{ .text = "`\n\nAfter it." });
    try o.emit(.done);
    const rendered = plainText(out.buffered(), &plain_buf);
    try expectPlain(rendered, "Parse time  lower is better");
    try expectPlain(rendered, "-30.8%");
    try testing.expect(std.mem.find(u8, rendered, "better: lower") == null);
    try testing.expect(std.mem.find(u8, rendered, "dropped").? < std.mem.find(u8, rendered, "After it.").?);

    // The journal owns the source, so a chart outlives the stream.
    var owned: std.heap.ArenaAllocator = .init(testing.allocator);
    defer owned.deinit();
    var md = tui.Markdown.init(testing.allocator);
    defer md.deinit();
    for ([_][]const u8{ "```chart", "a: 1", "b: 2" }) |line| _ = try md.push(60, line, false);
    const block = (try md.push(60, "```", false)).?;
    const item = try Journal.own(owned.allocator(), .{ .block = .{ .block = block, .source = md.source.items, .top = 0, .gutter = false } });
    try testing.expectEqualStrings("a: 1\nb: 2\n", item.block.source);
    try testing.expectEqual(@as(usize, 2), (try md.barBlock(30, item.block.source)).?.rows);
}

test "a streamed table stays live, commits once and redraws narrower" {
    const testing = std.testing;
    var out_buf: [32768]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var plain_buf: [32768]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 81, .rows = 24 };

    try o.emit(.{ .text = "Parity:\n| Capability | sairen |\n|---|:-" });
    try o.emit(.{ .text = "--:|\n| Nested isolation | ✅ |\n" });
    try testing.expectEqual(Live.text, o.tty.live);
    try testing.expectEqual(@as(usize, 3), o.tty.live_rows);
    try o.emit(.{ .text = "| Three-way merge | ❌ |\nAfter it." });
    try testing.expect(o.markdownOf().held == null);
    try o.emit(.done);
    const rendered = plainText(out.buffered(), &plain_buf);
    try expectPlain(rendered, "Three-way merge     ✗");

    // The journal keeps the source, so a resize lays it out again.
    var md = tui.Markdown.init(testing.allocator);
    defer md.deinit();
    for ([_][]const u8{ "| Capability | sairen |", "|---|---|", "| Nested agent isolation | ✅ |" }) |line| _ = try md.push(60, line, false);
    const block = (try md.finish(60)).?;
    var owned: std.heap.ArenaAllocator = .init(testing.allocator);
    defer owned.deinit();
    const item = try Journal.own(owned.allocator(), .{ .block = .{ .block = block, .source = md.source.items, .top = 0, .gutter = false } });
    try o.drawItem(62, item);
    try testing.expectEqual(@as(usize, 3), o.canvasOf().rows);
    try o.drawItem(24, item);
    // Tiny panes shed the outer margin, giving the table two extra columns.
    try testing.expectEqual(@as(usize, 4), o.canvasOf().rows);
}

test "comparison notes unfold by click, redraw what follows and stay open on resize" {
    const testing = std.testing;
    var out_buf: [32768]u8 = undefined;
    var plain_buf: [32768]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out, &fds);
    defer freeComposer(&ed, fds);
    ed.term.options.mouse = true;
    var o: Output = .{ .mode = .tty, .out = &out, .err = &out, .allocator = testing.allocator, .composer = &ed };
    defer o.deinit();
    const screen: tui.Size = .{ .cols = 60, .rows = 24 };
    o.tty.screen = screen;
    const source = "| Field | A | B |\n|---|---|---|\n| Portable | ✓ | ◐ source only |\n";
    var md = tui.Markdown.init(testing.allocator);
    defer md.deinit();
    md.notes = .folded;
    const block = (try md.tableBlock(50, source, 0, .{ null, null })).?;
    try o.record(.{ .block = .{ .block = block, .source = source, .top = 0, .gutter = false } });
    try o.planRow(.{ .text = "After it" });

    // Header, rule, one row and the control, then the row below.
    const folded = try o.composePage(screen);
    try testing.expectEqual(@as(usize, 5), folded.rows);
    try expectPlain(plainText(folded.bytes, &plain_buf), "▸ 1 note");
    try testing.expect(std.mem.find(u8, folded.bytes, "source only") == null);

    try o.pointer(screen, .{ .above = 2, .visible = 20 });
    try expectPlain(plainText(try o.itemBytes(60, o.tty.journal.entries.items[0].item), &plain_buf), "click to show");
    out.end = 0;
    try o.pointer(screen, .{ .above = 2, .visible = 20, .click = true });
    const painted = plainText(out.buffered(), &plain_buf);
    try expectPlain(painted, "◐ source only");
    try expectPlain(painted, "After it");
    const resized = try o.composePage(.{ .cols = 40, .rows = 24 });
    try expectPlain(plainText(resized.bytes, &plain_buf), "▾ 1 note");
    try expectPlain(plainText(resized.bytes, &plain_buf), "◐ source only");

    try o.pointer(.{ .cols = 40, .rows = 24 }, .{ .above = 2, .visible = 20, .click = true });
    const again = try o.composePage(screen);
    try testing.expect(std.mem.find(u8, again.bytes, "source only") == null);

    // Without the mouse nothing could open them, so they stay in place.
    ed.term.options.mouse = false;
    try testing.expectEqual(tui.markdown.Notes.in_place, o.tableNotes(false));
}

test "an execute Mermaid detail commits above its tool row" {
    const testing = std.testing;
    var out_buf: [32768]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var plain_buf: [32768]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 81, .rows = 24 };

    try o.emit(.{ .text = "The harness compares both sides." });
    try o.emit(.{ .tool_start = .{
        .id = "1",
        .name = "execute",
        .arguments = "{}",
        .display = "zig build test",
        .diagram = "flowchart LR\n driver -->|input| oracle[oracle (real Minestom, JVM)] -->|answer| compare\n driver -->|input| subject[subject (the Zig port)] -->|answer| compare",
    } });
    try o.emit(.{ .tool_end = .{ .id = "1", .name = "execute", .ok = true, .output = "noise" } });
    try o.emit(.done);

    const rendered = plainText(out.buffered(), &plain_buf);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered, "│ driver ├"));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, rendered, "answer"));
    try testing.expect(std.mem.find(u8, rendered, "compare │").? < std.mem.find(u8, rendered, "Execute  zig build test").?);

    // Headless keeps the same fallback on stderr, never in the answer.
    out = Writer.fixed(&out_buf);
    err = Writer.fixed(&err_buf);
    var plain: Output = .{ .mode = .text, .out = &out, .err = &err, .allocator = testing.allocator };
    defer plain.deinit();
    try plain.emit(.{ .tool_start = .{ .id = "2", .name = "execute", .arguments = "{}", .display = "true", .diagram = "flowchart LR\n A --> B\n B --> A" } });
    try testing.expectEqual(@as(usize, 0), out.buffered().len);
    try testing.expect(std.mem.find(u8, err.buffered(), "[mmd]\nflowchart LR") != null);
}

test "headless failures name the diagnostic, not the first useful line" {
    try std.testing.expectEqualStrings(
        "[m.parallel failed: job 5 exit 128]",
        failureLine("./.gitignore\nlots of output\n[m.parallel failed: job 5 exit 128]\n[exited with code 1]", 200),
    );
}

/// An editor on a pipe instead of a terminal, framed the way interactive
/// frames it. The caller keeps the pipe's write end for typeahead.
fn testComposer(w: *Writer, fds: *[2]posix.fd_t) tui.Editor {
    _ = linux.pipe(fds);
    var ed: tui.Editor = .{
        .gpa = std.testing.allocator,
        .w = w,
        .prompt = .{ .text = "› " },
        .term = .{ .gpa = std.testing.allocator, .w = w, .original = undefined, .options = .{}, .region = .init(std.testing.allocator) },
        .frame = tui.Canvas.init(std.testing.allocator),
        .input_fd = fds[0],
    };
    ed.chrome = .{ .placeholder = "Ask…", .footer_left = "model", .footer_right = "help", .border_style = .{}, .footer_style = .{}, .placeholder_style = .{} };
    return ed;
}

fn freeComposer(ed: *tui.Editor, fds: [2]posix.fd_t) void {
    _ = linux.close(fds[0]);
    _ = linux.close(fds[1]);
    ed.deinitHistory();
    ed.draft.deinit(std.testing.allocator);
    ed.rows.deinit(std.testing.allocator);
    ed.text.deinit(std.testing.allocator);
    ed.submitted.deinit(std.testing.allocator);
    ed.frame.deinit();
    ed.term.decoder.deinit(std.testing.allocator);
    ed.term.region.deinit();
}

/// The region's current frame, which is what the screen shows below
/// scrollback right now.
fn liveFrame(ed: *tui.Editor) []const u8 {
    return ed.region().previous.written();
}

test "a ! command polls and animates outside a turn" {
    const testing = std.testing;
    var out_buf: [32768]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator, .composer = &ed };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 80, .rows = 24 };

    try o.beginCommand("sleep 30");
    try testing.expectEqual(@as(?i64, null), o.tty.started);
    const next = o.tty.nextFrame();
    // The framed border moves at its own rate; the spinner below doesn't.
    try testing.expectEqual(o.tty.now + tui.Status.tick_ms, next);
    var poll_fds: [1]posix.pollfd = undefined;
    try o.poll(&poll_fds, -1);
    try testing.expect(o.tty.now >= next);
    // The row's own clock moves the spinner on, with no turn to time it.
    o.tty.activities.items[0].started = o.tty.now - Tty.frame_ms;
    try testing.expectEqualStrings("⠙", o.tty.frame());
}

test "parsed calls stream as provisional rows, then queue behind running work" {
    const testing = std.testing;
    var out_buf: [32768]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator, .composer = &ed };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 81, .rows = 14 };

    try o.beginTurn();
    try o.beginRequest();
    try o.emit(.{ .text = "Looking." });
    try o.updateToolPreview(0, "", "exe", "");
    try testing.expectEqualStrings("Exe", o.tty.activities.items[0].name.items);
    try o.updateToolPreview(0, "", "execute", "read src/a.zig");
    try testing.expectEqualStrings("Execute", o.tty.activities.items[0].name.items);
    try expectPlain(liveFrame(&ed), "Preparing tool call");
    try expectPlain(liveFrame(&ed), "Read");
    try expectPlain(liveFrame(&ed), "a.zig");
    try o.updateToolPreview(1, "", "execute", "git status");
    try o.emit(.{ .tool_start = .{ .id = "", .name = "execute", .arguments = "{}", .display = "read src/a.zig" } });
    try o.emit(.{ .agent_start = .{ .id = "child", .depth = 1, .label = "inspect child" } });
    // The border names the work that's running, the child sits under
    // it, and the second parsed call waits with a hollow marker.
    try testing.expectEqual(@as(usize, 3), o.tty.active);
    try testing.expect(o.tty.activities.items[0].preview == null);
    try testing.expect(o.tty.activities.items[1].kind == .agent);
    try testing.expectEqual(@as(?usize, 1), o.tty.activities.items[2].preview);
    try expectPlain(liveFrame(&ed), "○");
    try expectPlain(liveFrame(&ed), "status");

    // Without ids the end still belongs to the running call, and its
    // orphaned child goes with it rather than the queued preview.
    try o.emit(.{ .tool_end = .{ .id = "", .name = "execute", .ok = true, .output = "ok" } });
    try testing.expectEqual(@as(usize, 1), o.tty.active);
    try testing.expectEqual(@as(?usize, 1), o.tty.activities.items[0].preview);
    try o.emit(.{ .text = "Newer prose" });
    try testing.expectEqual(@as(usize, 0), o.tty.active);
    try expectPlain(liveFrame(&ed), "Newer prose");
}

test "a search result redraws at every width and its title is a link" {
    const testing = std.testing;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out.writer, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{ .out = &out.writer, .err = &out.writer, .mode = .tty, .allocator = testing.allocator, .composer = &ed };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 72, .rows = 24 };
    try o.emit(.{ .tool_start = .{ .id = "1", .name = "execute", .arguments = "{}", .display = "web_search \"zig 0.16\"" } });
    try Output.childProgress(&o, "web\t7\t1\tzig 0.16\tRelease Notes\thttps://ziglang.org/download/");
    try o.emit(.{ .tool_end = .{ .id = "1", .name = "execute", .ok = true, .output = "noise" } });
    const entry = for (o.tty.journal.entries.items) |*one| {
        if (one.item == .activity) break one;
    } else return error.TestUnexpectedResult;
    for (1..100) |cols| try o.drawItem(cols, entry.item);
    const cols = o.transcriptCols();
    const rows = try o.rowsOf(cols, entry);
    const over = try o.linkHit(entry, cols, rows, 0, rows - 1, .{ .above = 1, .visible = 20, .hover_col = 16 });
    try testing.expect(over);
    try testing.expect(!try o.linkHit(entry, cols, rows, 0, rows - 2, .{ .above = 2, .visible = 20, .hover_col = 16 }));
}

test "a web search settles with the sources it found" {
    const testing = std.testing;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var plain_buf: [32768]u8 = undefined;
    var o: Output = .{ .out = &out.writer, .err = &out.writer, .mode = .tty, .allocator = testing.allocator };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 72, .rows = 24 };
    try o.emit(.{ .tool_start = .{ .id = "1", .name = "execute", .arguments = "{}", .display = "web_search \"zig 0.16\" · zig build" } });
    try Output.childProgress(&o, "web\t7\t7\tzig 0.16\tRelease Notes\thttps://www.ziglang.org/download/\tBad\tjavascript:alert(1)\t\thttps://lwn.net/Articles/1/");
    // The script computed this query, so its row couldn't name it.
    try Output.childProgress(&o, "web\t8\t0\tzig async");
    try Output.childProgress(&o, "web\t9\tnonsense");
    try o.emit(.{ .tool_end = .{ .id = "1", .name = "execute", .ok = true, .output = "noise" } });
    const rendered = plainText(out.written(), &plain_buf);
    try expectPlain(rendered, "  ✓ Web      \"zig 0.16\"                                       7 sources\n" ++
        "               Release Notes  ziglang.org\n" ++
        "               lwn.net/Articles/1/  lwn.net\n" ++
        "               +5 more\n" ++
        "    Execute  zig build\n" ++
        "    Web      \"zig async\"                                     no sources\n");
    try testing.expect(std.mem.find(u8, out.written(), "\x1b]8;;https://www.ziglang.org/download/") != null);
    try testing.expect(std.mem.find(u8, out.written(), "javascript") == null);
    // The next row starts clean.
    try o.emit(.{ .tool_start = .{ .id = "2", .name = "execute", .arguments = "{}", .display = "web_search \"zig 0.16\"" } });
    try o.emit(.{ .tool_end = .{ .id = "2", .name = "execute", .ok = true, .output = "noise" } });
    try testing.expect(std.mem.endsWith(u8, plainText(out.written(), &plain_buf), "✓ Web      \"zig 0.16\"\n"));
}

test "a script that only looks says Read and Search, not Execute" {
    const testing = std.testing;
    const detail = "read src/ui/output.zig (5 parts, 702 lines) · read src/tools/tools.zig:335–560 · search \"a · b\" in tests/e2e.py · +9 more · git status · zig build test";
    var buf: [16]ActionLine = undefined;
    const wanted = [_]ActionLine{
        .{ .label = "Read", .text = "src/ui/output.zig", .note = "5 parts, 702 lines" },
        .{ .text = "src/tools/tools.zig:335–560" },
        .{ .label = "Search", .text = "\"a · b\" in tests/e2e.py", .note = "+9 more" },
        .{ .label = "Execute", .text = "git status · zig build test" },
    };
    const lines = actionLines(detail, 48, &buf);
    try testing.expectEqual(wanted.len, lines.len);
    for (wanted, lines) |want, line| {
        try testing.expectEqualStrings(want.label, line.label);
        try testing.expectEqualStrings(want.text, line.text);
        try testing.expectEqualStrings(want.note, line.note);
    }
    // A narrow pane moves the size and the count to lines of their own.
    try testing.expectEqualStrings("5 parts, 702 lines", actionLines(detail, 27, &buf)[1].note);

    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var o: Output = .{ .out = &out.writer, .err = &out.writer, .mode = .tty, .allocator = testing.allocator };
    defer o.deinit();
    try o.emit(.{ .tool_start = .{ .id = "1", .name = "execute", .arguments = "{}", .display = "read src/a.zig (2 parts, 80 lines) · read b.zig:1–9 · search \"todo\" in tests · +3 more" } });
    try o.emit(.{ .tool_end = .{ .id = "1", .name = "execute", .ok = true, .output = "noise" } });
    try o.emit(.{ .tool_start = .{ .id = "2", .name = "execute", .arguments = "{}", .display = "read c.zig · zig build test" } });
    try o.emit(.{ .tool_end = .{ .id = "2", .name = "execute", .ok = true, .output = "noise" } });
    var plain_buf: [32768]u8 = undefined;
    const rendered = plainText(out.written(), &plain_buf);
    try expectPlain(rendered, "⠋ Read  src/a.zig (2 parts, 80 lines) · +5 more");
    try expectPlain(rendered, "  ✓ Read     src/a.zig                                        2 parts, 80 lines\n             b.zig:1–9\n    Search   \"todo\" in tests · +3 more\n");
    try expectPlain(rendered, "  ✓ Read     c.zig\n    Execute  zig build test\n");
}

test "silent work names its phase, tasks and current child command" {
    const testing = std.testing;
    var out_buf: [32768]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator, .composer = &ed };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 81, .rows = 12 };
    o.setStats(.{});

    try o.beginTurn();
    try o.beginRequest();
    try expectPlain(liveFrame(&ed), "Waiting for model");
    // Time, not event count, chooses the next frame.
    o.tty.started = o.tty.now - Tty.frame_ms;
    try o.modelProgress(true, null);
    try expectPlain(liveFrame(&ed), "Preparing tool call");
    o.tty.request.?.start = o.tty.now - 5000;
    o.tty.request.?.first_output = o.tty.now - 1000;
    try o.modelProgress(false, 80);
    try expectPlain(liveFrame(&ed), "tok/s");
    try o.emit(.{ .text = "Working" });
    try expectPlain(liveFrame(&ed), "Writing response");
    try o.emit(.{ .tool_start = .{ .id = "1", .name = "execute", .arguments = "{}", .display = "paced NVIDIA experiment" } });
    try expectPlain(liveFrame(&ed), "Running");
    try expectPlain(liveFrame(&ed), "paced NVIDIA experiment");
    try expectPlain(liveFrame(&ed), "tok/s");

    // Text arriving while a tool runs must not replace its status line.
    try o.emit(.{ .text = "Still running" });
    try expectPlain(liveFrame(&ed), "Running");
    try expectPlain(liveFrame(&ed), "paced NVIDIA experiment");
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, liveFrame(&ed), "Writing response"));
    try o.emit(.{ .text = "\n" });

    // Identical tasks still finish independently: the child pid is the id.
    try Output.childProgress(&o, "start\t101\t1\tinspect parser");
    try Output.childProgress(&o, "start\t102\t1\tinspect parser");
    try Output.childProgress(&o, "tool\t101\tzig build test");
    try Output.childProgress(&o, "tool\t999\tunknown child");
    try expectPlain(liveFrame(&ed), "inspect parser");
    try expectPlain(liveFrame(&ed), "zig build test");
    try Output.childProgress(&o, "end\t101\t1\t1200");
    try testing.expectEqual(@as(usize, 2), o.tty.active);
    try expectPlain(liveFrame(&ed), "inspect parser");
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, liveFrame(&ed), "zig build test"));

    // A narrow screen keeps the task and composer, dropping metrics first.
    o.tty.screen_override = .{ .cols = 31, .rows = 12 };
    try Output.childProgress(&o, "tool\t102\tsleep 30");
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, liveFrame(&ed), "tok/s"));
    try expectPlain(liveFrame(&ed), "Ask…");
    try testing.expect(ed.region().height <= 12);

    // Killing the script group can also kill its final child reports.
    try o.emit(.{ .tool_end = .{ .id = "1", .name = "execute", .ok = false, .output = "[interrupted by the user]" } });
    try o.emit(.{ .notice = "interrupted" });
    try o.finishTurn();
    try testing.expectEqual(@as(usize, 0), o.tty.active);
    for ([_][]const u8{ "Running", "Subagent", "Waiting" }) |stale|
        try testing.expectEqual(@as(?usize, null), std.mem.find(u8, liveFrame(&ed), stale));

    try o.beginTurn();
    try o.beginRequest();
    try o.emit(.{ .@"error" = "provider failed" });
    try o.finishTurn();
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, liveFrame(&ed), "Waiting"));
}

test "focus remains above the idle draft and titles change only on transitions" {
    const testing = std.testing;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out.writer, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{ .mode = .tty, .out = &out.writer, .err = &out.writer, .allocator = testing.allocator, .composer = &ed };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 41, .rows = 12 };
    const panel = o.idlePanel();
    o.focus.tabs = true;
    o.focus.name("Fix\x1b]2;bogus\x07 the\xc2\x9c parser");
    o.focus.state = .running;
    try o.beginTurn();
    try o.showLive();
    try expectPlain(liveFrame(&ed), "◉");
    try expectPlain(liveFrame(&ed), "Fix the parser");
    try testing.expectEqual(1, std.mem.count(u8, out.written(), "\x1b]2;◉ Fix the parser\x1b\\"));
    try testing.expect(std.mem.find(u8, out.written(), "bogus") == null);
    try Output.childProgress(&o, "todo\t10\tset\tReproduce\tCheck reload");
    try Output.childProgress(&o, "todo\t10\tat\t2");
    try expectPlain(liveFrame(&ed), "2/2 · Check reload");
    o.finishTodo();
    o.focus.state = .finished;
    try o.finishTurn();
    try expectPlain(liveFrame(&ed), "2/2 steps complete");
    try testing.expect(panel.visible.?(panel.ctx));
    try testing.expect(panel.interval(panel.ctx) < 0);
    try panel.draw(panel.ctx, o.tty.screen_override.?);
    try expectPlain(liveFrame(&ed), "✓");
    try expectPlain(liveFrame(&ed), "2/2 steps complete");
    try expectPlain(liveFrame(&ed), "Fix the parser");
    try expectPlain(liveFrame(&ed), "Ask…");
    try testing.expectEqual(1, std.mem.count(u8, out.written(), "\x1b]2;✓ Fix the parser\x1b\\"));
    try o.focus.restore(&out.writer);
    try testing.expect(std.mem.endsWith(u8, out.written(), "\x1b[23;2t"));
    try testing.expect(!panel.visible.?(panel.ctx));
}

test "the composer stays under the whole turn and catches typeahead" {
    const testing = std.testing;
    var out_buf: [16384]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator, .composer = &ed };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 41, .rows = 12 };

    // Up before the turn says anything, cursor in the draft.
    try o.beginTurn();
    try expectPlain(liveFrame(&ed), "╭");
    try expectPlain(liveFrame(&ed), "Ask…");
    try testing.expectEqual(@as(usize, 4), ed.region().height);
    try testing.expectEqual(tui.Position{ .row = 1, .col = 4 }, ed.region().cursor);

    try o.emit(.{ .reasoning = "secret" });
    // The phase rides in the composer frame, so reasoning alone adds
    // no rows and nothing above the frame moves.
    try testing.expect(std.mem.find(u8, liveFrame(&ed), "╭").? < std.mem.findScalar(u8, liveFrame(&ed), '\n').?);
    try testing.expect(std.mem.find(u8, liveFrame(&ed), "thinking…").? < std.mem.find(u8, liveFrame(&ed), "╰").?);
    try testing.expectEqual(@as(usize, 4), ed.region().height);
    // Typeahead shows on the next event even when that event changes
    // nothing itself, which is most reasoning chunks.
    const typed: []const u8 = "queued draft";
    _ = linux.write(fds[1], typed.ptr, typed.len);
    try o.emit(.{ .reasoning = "more secret" });
    try expectPlain(liveFrame(&ed), "thinking…");
    try expectPlain(liveFrame(&ed), "› queued draft");
    try testing.expectEqual(tui.Position{ .row = 1, .col = 16 }, ed.region().cursor);

    // Streaming, then a running tool: the live rows change, the composer
    // and its draft don't go anywhere.
    try o.emit(.{ .text = "Working on **it" });
    try testing.expect(std.mem.find(u8, liveFrame(&ed), "Working on").? < std.mem.find(u8, liveFrame(&ed), "\n\n").?);
    try expectPlain(liveFrame(&ed), "queued draft");
    try o.emit(.{ .tool_start = .{ .id = "1", .name = "execute", .arguments = "{}", .display = "zig build" } });
    // The finished line committed to scrollback, out of the region.
    try testing.expect(std.mem.find(u8, out.buffered(), "Working on") != null);
    try testing.expect(std.mem.startsWith(u8, liveFrame(&ed), "\n"));
    try testing.expect(std.mem.find(u8, liveFrame(&ed), " build").? < std.mem.find(u8, liveFrame(&ed), "\n\n").?);
    try expectPlain(liveFrame(&ed), "queued draft");

    // Nothing live at all is a blank and the composer, not a bare screen.
    try o.emit(.{ .tool_end = .{ .id = "1", .name = "execute", .ok = true, .output = "noise" } });
    try testing.expect(std.mem.startsWith(u8, liveFrame(&ed), "\n╭"));
    try o.emit(.{ .text = "Done.\n" });
    try testing.expect(std.mem.startsWith(u8, liveFrame(&ed), "\n╭"));

    // Done makes the blank scrollback's and leaves the prompt alone in
    // the region readLine takes over, draft and cursor intact.
    try o.emit(.done);
    try testing.expect(std.mem.startsWith(u8, liveFrame(&ed), "╭"));
    try testing.expectEqual(@as(usize, 4), ed.region().height);
    try testing.expectEqualStrings("queued draft", ed.text.items);
    try testing.expectEqual(tui.Position{ .row = 1, .col = 16 }, ed.region().cursor);
}

test "live rows and the composer fit the screen, resized or tiny" {
    const testing = std.testing;
    var out_buf: [32768]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator, .composer = &ed };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 61, .rows = 8 };
    try o.beginTurn();

    // A pending line taller than the screen shows its tail. The region
    // can still reach its own top, composer included.
    const words = "bravo charlie delta echo foxtrot golf hotel india juliett kilo lima mike ";
    try o.emit(.{ .text = "alpha " ++ words ++ words ++ words ++ words ++ words ++ words ++ "zulu" });
    try testing.expectEqual(@as(usize, 8), ed.region().height);
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, liveFrame(&ed), "alpha"));
    try expectPlain(liveFrame(&ed), "zulu");
    try expectPlain(liveFrame(&ed), "Ask…");

    // Wide to narrow mid-stream: the next event clears the way the editor
    // does at the prompt, instead of counting rows the terminal reflowed.
    o.tty.screen_override = .{ .cols = 31, .rows = 8 };
    out = Writer.fixed(&out_buf);
    try o.emit(.{ .text = " tail" });
    try testing.expect(std.mem.find(u8, out.buffered(), "\x1b[H\x1b[2J") != null);
    try testing.expectEqual(@as(usize, 30), o.tty.presented.?.cols);
    try testing.expect(ed.region().height <= 8);
    try expectPlain(liveFrame(&ed), "tail");
    try expectPlain(liveFrame(&ed), "╭────────────────────────────╮");
    // Settled at the new width, more text clears nothing.
    out = Writer.fixed(&out_buf);
    try o.emit(.{ .text = "\nAfter resize.\n" });
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, out.buffered(), "\x1b[2J"));
    try testing.expect(std.mem.find(u8, out.buffered(), "After resize.") != null);
    try expectPlain(liveFrame(&ed), "Ask…");

    // A growing activity group keeps its tail the same way.
    o.tty.screen_override = .{ .cols = 41, .rows = 8 };
    for ([_][]const u8{ "one", "two", "three", "four", "five", "six" }, 0..) |name, i| {
        var id: [1]u8 = .{'1' + @as(u8, @intCast(i))};
        try o.emit(.{ .tool_start = .{ .id = &id, .name = "execute", .arguments = "{}", .display = name } });
    }
    try testing.expectEqual(@as(usize, 8), ed.region().height);
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, liveFrame(&ed), "one"));
    try expectPlain(liveFrame(&ed), "six");
    try expectPlain(liveFrame(&ed), "Ask…");

    // Too short to frame is the plain prompt under the live row, and a
    // one-row screen still leaves somewhere to type.
    try o.emit(.done);
    o.tty.screen_override = .{ .cols = 21, .rows = 3 };
    try o.beginTurn();
    try o.emit(.{ .reasoning = "secret" });
    try testing.expectEqual(@as(usize, 3), ed.region().height);
    try expectPlain(liveFrame(&ed), "thinking…");
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, liveFrame(&ed), "╭"));
    o.tty.screen_override = .{ .cols = 21, .rows = 1 };
    try o.emit(.{ .reasoning = "still" });
    try testing.expectEqual(@as(usize, 1), ed.region().height);
    try expectPlain(liveFrame(&ed), "›");
}

const TestModal = struct {
    open: bool = false,
    fn submit(_: *anyopaque, _: []const u8) !bool {
        return false;
    }
    fn active(ctx: *anyopaque) bool {
        return @as(*TestModal, @ptrCast(@alignCast(ctx))).open;
    }
    fn polling(_: *anyopaque) bool {
        return false;
    }
    fn event(_: *anyopaque, _: tui.Event) !void {}
    fn render(_: *anyopaque, canvas: *tui.Canvas, size: tui.Size) !tui.Position {
        const view = try canvas.begin(.{ .cols = size.cols, .rows = @min(size.rows, 12) });
        _ = try view.text(0, 0, "Settings", .{});
        return .{ .row = 0, .col = 0 };
    }
};

fn lastRow(frame: []const u8) []const u8 {
    return if (std.mem.findScalarLast(u8, frame, '\n')) |at| frame[at + 1 ..] else frame;
}

test "a modal can center itself between transcript rows above live output" {
    const Center = struct {
        fn placement(_: *anyopaque) tui.Modal.Placement {
            return .center;
        }
    };
    var buf: [8192]u8 = undefined;
    var out = Writer.fixed(&buf);
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &out, .allocator = std.testing.allocator, .composer = &ed };
    defer o.deinit();
    ed.transcript = o.transcript();
    var modal: TestModal = .{ .open = true };
    ed.modal = .{ .ctx = &modal, .submit = TestModal.submit, .active = TestModal.active, .placement = Center.placement, .polling = TestModal.polling, .event = TestModal.event, .render = TestModal.render };
    const screen: tui.Size = .{ .cols = 60, .rows = 18 };
    o.tty.screen = screen;
    for ([_][]const u8{ "first", "second", "third", "fourth" }) |text| try o.record(.{ .prompt = text });
    const draft = try ed.composeDraft(screen);
    const w = try ed.beginPanel(screen, 2);
    try w.writeAll("live\nstatus");
    const cursor = ed.panelCursor(draft.cursor);
    try ed.region().present(&out, cursor);
    try std.testing.expectEqual(@as(usize, 2), cursor.row);
    try std.testing.expectEqual(screen.rows, ed.region().height);
    var lines = std.mem.splitScalar(u8, liveFrame(&ed), '\n');
    for ([_][]const u8{ "first", "second", "Settings" }) |text| try expectPlain(lines.next().?, text);
    for (1..draft.rows) |_| _ = lines.next();
    for ([_][]const u8{ "third", "fourth", "live", "status" }) |text| try expectPlain(lines.next().?, text);
}

test "the composer holds the bottom through streaming, tools, menu and modal" {
    const testing = std.testing;
    var out_buf: [65536]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out, &fds);
    defer freeComposer(&ed, fds);
    var modal: TestModal = .{};
    ed.modal = .{ .ctx = &modal, .submit = TestModal.submit, .active = TestModal.active, .polling = TestModal.polling, .event = TestModal.event, .render = TestModal.render };
    ed.setChoices(&.{.{ .text = "/help", .description = "List commands" }});
    ed.accept = struct {
        fn yes(_: []const u8) bool {
            return true;
        }
    }.yes;
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator, .composer = &ed };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 81, .rows = 12 };
    // Banner and prompt already spent two rows of the screen.
    ed.region().anchorAt(12, 10);

    try o.beginTurn();
    try testing.expectEqual(@as(usize, 10), ed.region().height);
    try o.beginRequest();
    try testing.expectEqual(@as(usize, 10), ed.region().height);
    try testing.expect(std.mem.find(u8, liveFrame(&ed), "Waiting for model") != null);
    try testing.expect(std.mem.find(u8, lastRow(liveFrame(&ed)), "Enter steers") != null);

    // Streaming eats padding, not composer's rows; the commit then
    // shrinks the span by exactly what it wrote.
    try o.emit(.{ .text = "Working on it" });
    try testing.expectEqual(@as(usize, 10), ed.region().height);
    try testing.expect(std.mem.find(u8, liveFrame(&ed), "Writing response") != null);
    try o.emit(.{ .text = "\n" });
    try testing.expectEqual(@as(usize, 9), ed.region().anchor.?.span);
    try testing.expectEqual(@as(usize, 9), ed.region().height);

    try o.emit(.{ .tool_start = .{ .id = "1", .name = "execute", .arguments = "{}", .display = "zig build test --summary all" } });
    try testing.expectEqual(@as(usize, 9), ed.region().height);
    try testing.expect(std.mem.find(u8, liveFrame(&ed), "Running zig build") != null);
    try Output.childProgress(&o, "start\t101\t1\tinspect parser");
    try Output.childProgress(&o, "tool\t101\tgrep -rn region src");
    try testing.expectEqual(@as(usize, 9), ed.region().height);
    // The frame names the newest command; the subagent keeps its own
    // spinner, task and command above.
    try testing.expect(std.mem.find(u8, liveFrame(&ed), "Running grep") != null);
    try expectPlain(liveFrame(&ed), "Subagent");
    try expectPlain(liveFrame(&ed), "inspect parser");

    // A menu opening and closing doesn't move the bottom row. This one
    // takes a row from the transcript, and the region keeps it after.
    try ed.text.appendSlice(testing.allocator, "/");
    ed.cursor = 1;
    try o.emit(.{ .reasoning = "x" });
    try testing.expectEqual(@as(usize, 10), ed.region().height);
    try expectPlain(liveFrame(&ed), "/help");
    ed.text.clearRetainingCapacity();
    ed.cursor = 0;
    try o.emit(.{ .reasoning = "x" });
    try testing.expectEqual(@as(usize, 10), ed.region().height);

    // The modal outgrows the span and scrolls transcript away, its
    // status on a fallback row; closing it restores the padding against
    // the larger span instead of leaving a gap underneath.
    modal.open = true;
    try o.emit(.{ .reasoning = "x" });
    try testing.expectEqual(@as(usize, 12), ed.region().height);
    try expectPlain(liveFrame(&ed), "Settings");
    try expectPlain(liveFrame(&ed), "Running grep");
    modal.open = false;
    try o.emit(.{ .reasoning = "x" });
    try testing.expectEqual(@as(usize, 12), ed.region().height);
    try testing.expect(std.mem.find(u8, liveFrame(&ed), "Running grep") != null);

    // A storage warning commits through the transcript rather than
    // landing on stderr at the composer cursor, so the span shrinks by
    // the blank and notice and the composer stays on the bottom row.
    o.warn("tool trace not saved ({t})", .{error.AccessDenied});
    try testing.expectEqualStrings("", err.buffered());
    try expectPlain(out.buffered(), "tool trace not saved (AccessDenied)");
    try testing.expectEqual(@as(usize, 10), ed.region().anchor.?.span);
    try testing.expectEqual(ed.region().anchor.?.span, ed.region().height);
    try testing.expect(std.mem.find(u8, liveFrame(&ed), "Running grep") != null);

    try o.finishTurn();
    // A height-only resize with no region up still clears and re-anchors.
    try ed.region().erase(&out);
    o.tty.presented = null;
    o.tty.screen_override = .{ .cols = 81, .rows = 8 };
    out = Writer.fixed(&out_buf);
    try o.beginTurn();
    try testing.expect(std.mem.find(u8, out.buffered(), "\x1b[H\x1b[2J") != null);
    try testing.expectEqual(@as(usize, 8), ed.region().height);
    try testing.expectEqual(@as(usize, 8), ed.region().anchor.?.span);
}

test "storage warnings stay on stderr outside the terminal" {
    const testing = std.testing;
    for ([_]Output.Mode{ .text, .json, .agent }) |mode| {
        var out_buf: [256]u8 = undefined;
        var err_buf: [256]u8 = undefined;
        var out = Writer.fixed(&out_buf);
        var err = Writer.fixed(&err_buf);
        var o: Output = .{ .mode = mode, .out = &out, .err = &err, .allocator = testing.allocator };
        defer o.deinit();
        o.warn("usage not saved ({t})", .{error.AccessDenied});
        try testing.expectEqualStrings("", out.buffered());
        try testing.expectEqualStrings("cinnamon: usage not saved (AccessDenied)\n", err.buffered());
    }
}

test "stats stay by the composer after a turn, only while turned on" {
    const testing = std.testing;
    var out_buf: [32768]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator, .composer = &ed };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 81, .rows = 12 };
    const Fake = struct {
        tokens: u64 = 68_000,
        asks: usize = 0,
        fn context(ctx: *anyopaque) ?u64 {
            const f: *@This() = @ptrCast(@alignCast(ctx));
            return f.tokens;
        }
        fn window(ctx: *anyopaque) ?u64 {
            const f: *@This() = @ptrCast(@alignCast(ctx));
            f.asks += 1;
            return 200_000;
        }
    };
    var fake: Fake = .{};
    o.context = .{ .ctx = &fake, .get = Fake.context };
    o.window = .{ .ctx = &fake, .get = Fake.window };
    try testing.expect(!o.showsStats());
    o.setStats(.{});
    try testing.expect(o.showsStats());
    // Before a reply nobody has asked the provider for a limit yet,
    // so the frame's edge stays bare.
    try testing.expectEqual(@as(?tui.Editor.Fill, null), ed.context);
    try testing.expectEqual(@as(usize, 0), fake.asks);

    try o.beginTurn();
    try o.beginRequest();
    o.tty.request.?.start = o.tty.now - 5000;
    try o.modelProgress(false, 80);
    o.tty.request.?.stats.elapsed = 1000;
    o.modelDone(12_300, 80);
    try testing.expectEqualStrings("Total ↑12k ↓80 · 80.0 tok/s", ed.chrome.?.footer_note);
    o.modelDone(12_300, 80); // The same response must not be counted twice.
    try o.beginRequest();
    try o.modelProgress(false, 160);
    o.tty.request.?.stats.elapsed = 3000;
    o.modelDone(2400, 160);
    try o.emit(.{ .text = "Done." });
    try o.finishTurn();
    try expectPlain(liveFrame(&ed), "model  Total ↑15k ↓240 · 60.0 tok/s");
    // The reply earned the lookup, so the edge has a share to draw,
    // while the footer keeps only the model and its stats.
    try testing.expect(fake.asks > 0);
    try testing.expectEqual(@as(?tui.Editor.Fill, .{ .used = 68_000, .total = 200_000 }), ed.context);
    try testing.expect(std.mem.find(u8, liveFrame(&ed), "━") != null);
    try testing.expect(std.mem.find(u8, lastRow(liveFrame(&ed)), "ctx") == null);

    // It's refreshed on demand rather than tracked, which is how growth
    // nobody reported — `!` output, say — reaches it.
    fake.tokens = 150_000;
    o.refreshContext();
    try testing.expectEqual(@as(?tui.Editor.Fill, .{ .used = 150_000, .total = 200_000 }), ed.context);

    o.setStats(.{ .enabled = false });
    try testing.expectEqualStrings("", ed.chrome.?.footer_note);
    try testing.expectEqual(@as(?tui.Editor.Fill, null), ed.context);
    o.setStats(.{});
    try testing.expect(ed.chrome.?.footer_note.len > 0);
    try testing.expect(ed.context != null);
    o.setStats(.{ .input = false, .rate = false, .context = false });
    try testing.expectEqualStrings("Total ↓240", ed.chrome.?.footer_note);
    try testing.expectEqual(@as(?tui.Editor.Fill, null), ed.context);
    o.setStats(.{ .footer = false });
    try testing.expectEqualStrings("", ed.chrome.?.footer_note);
    try testing.expect(ed.context != null);
    o.setStats(.{});
    try o.beginTurn();
    try testing.expectEqualStrings("", ed.chrome.?.footer_note);
    try o.finishTurn();
    // The context meter always re-measures the conversation.
    fake.tokens = 7_500;
    o.clearStats();
    try testing.expectEqualStrings("", ed.chrome.?.footer_note);
    try testing.expectEqual(@as(?tui.Editor.Fill, .{ .used = 7_500, .total = 200_000 }), ed.context);

    // No composer, as in every headless mode, means no stats at all.
    o.composer = null;
    try testing.expect(!o.showsStats());
    o.composer = &ed;
}

test "the rate measures generation, not the wait before the first token" {
    const testing = std.testing;
    var out_buf: [32768]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator, .composer = &ed };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 81, .rows = 12 };
    o.setStats(.{});

    try o.beginTurn();
    try o.beginRequest();
    // Five seconds of waiting, then forty tokens over two seconds.
    o.tty.request.?.start = o.tty.now - 5000;
    try o.modelProgress(false, 10);
    o.tty.request.?.first_output = o.tty.now - 2000;
    try o.modelProgress(false, 40);
    try expectPlain(liveFrame(&ed), "20.0 tok/s");
    // The provider's count replaces the estimate and keeps the window.
    o.modelDone(900, 60);
    try testing.expectEqualStrings("Total ↑900 ↓60 · 30.0 tok/s", ed.chrome.?.footer_note);
}

test "a narrow frame keeps timing and leaves the footer for the model" {
    const testing = std.testing;
    var out_buf: [32768]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out, &fds);
    defer freeComposer(&ed, fds);
    ed.accept = struct {
        fn yes(_: []const u8) bool {
            return true;
        }
    }.yes;
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator, .composer = &ed };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 41, .rows = 12 };
    ed.region().anchorAt(12, 12);
    try o.beginTurn();
    try o.emit(.{ .tool_start = .{ .id = "1", .name = "execute", .arguments = "{}", .display = "a very long command that cannot possibly fit here" } });
    o.tty.activities.items[0].started = o.tty.now - 3000;
    try o.emit(.{ .reasoning = "x" });
    const frame = liveFrame(&ed);
    try expectPlain(frame, "Running");
    try expectPlain(frame, "…");
    try expectPlain(frame, "3s");
    try expectPlain(lastRow(frame), "model");
    try testing.expect(std.mem.find(u8, lastRow(frame), "Running") == null);
}

test "only diffs paint backgrounds, and prompts keep a rail" {
    const testing = std.testing;
    try testing.expectEqual(Output.Shading.none, Output.Shading.detect("1", "truecolor"));
    try testing.expectEqual(Output.Shading.rgb, Output.Shading.detect("", "truecolor"));
    try testing.expectEqual(Output.Shading.indexed, Output.Shading.detect(null, null));
    const saved = theme.shading();
    defer theme.setShading(saved);
    for ([_]Output.Shading{ .rgb, .indexed, .none }) |shading| {
        theme.setShading(shading);
        var out: Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var o: Output = .{ .mode = .tty, .out = &out.writer, .err = &out.writer, .allocator = testing.allocator, .shading = shading };
        defer o.deinit();
        o.tty.screen_override = .{ .cols = 80, .rows = 24 };
        // One of everything the transcript can put on screen. Their
        // icons, rails and syntax colours are still there; backgrounds
        // belong to a diff's lines alone, at either colour depth.
        try o.emit(.{ .text = "Plain reply.\n\n" });
        try o.emit(.{ .tool_start = .{ .id = "a", .name = "execute", .arguments = "", .display = "zig build test" } });
        try testing.expect(std.mem.find(u8, out.written(), "48;") == null);
        try Output.childProgress(&o, "edit\t7\t0\t12\t0\tsrc/a.zig\t1\t1\t-    old\t+    new");
        try testing.expectEqual(shading != .none, std.mem.find(u8, out.written(), "48;") != null);
        out.clearRetainingCapacity();
        try o.emit(.{ .tool_end = .{ .id = "a", .name = "execute", .ok = true, .output = "" } });
        try o.emit(.{ .tool_start = .{ .id = "b", .name = "execute", .arguments = "", .display = "no" } });
        try o.emit(.{ .tool_end = .{ .id = "b", .name = "execute", .ok = false, .output = "src/a.zig:1: error: bad\n[exited with code 1]" } });
        try o.emit(.{ .agent_start = .{ .depth = 1, .label = "inspect parser" } });
        try o.emit(.{ .agent_end = .{ .depth = 1, .ok = true, .elapsed_ms = 1200, .label = "inspect parser" } });
        try o.emit(.{ .notice = "careful" });
        try o.emit(.{ .@"error" = "the provider went away" });
        try o.message("Which release? stable", .{ .glyph = "💬", .style = .{ .fg = .cyan, .bold = true } }, .plain, false);
        try o.mail("staging-release", "Your jars work is done.\n\nDetails follow.", false);
        try o.beginCommand("echo shell");
        try o.endCommand("shell\n");
        // A prompt with a second paragraph is still one block, held
        // together by its rail rather than by paint behind it.
        try o.message("fix the shading\n\nand keep the progress line", .{ .glyph = tui.prompt_rail, .style = o.railStyle() }, .user, false);
        var plain: [16384]u8 = undefined;
        const seen = plainText(out.written(), &plain);
        try expectPlain(seen, "💬 Which release? stable");
        try expectPlain(seen, "▎ fix the shading");
        try expectPlain(seen, "▎ and keep the progress line");
        try testing.expect(std.mem.find(u8, out.written(), "\x1b[38;5;246mfix the shading") != null or theme.current() != null);
        try testing.expect(std.mem.find(u8, out.written(), "48;2;") == null);
        try testing.expect(std.mem.find(u8, out.written(), "48;5;") == null);
        try testing.expect(std.mem.find(u8, out.written(), "\x1b[7m") == null);
    }
}

test "a subagent shows its role, logo and model, with its task below" {
    const testing = std.testing;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var plain: [16384]u8 = undefined;
    var icons: logos.Icons = .{ .gpa = testing.allocator };
    defer icons.deinit();
    var o: Output = .{ .mode = .tty, .out = &out.writer, .err = &out.writer, .allocator = testing.allocator };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 81, .rows = 24 };
    const task = "Add path completion to the composer, " ++ @as([300]u8, @splat('w'));
    try o.emit(.{ .tool_start = .{ .id = "a", .name = "execute", .arguments = "", .display = "delegate" } });
    try Output.childProgress(&o, "about\t101\ttask\tchatgpt\tm");
    try Output.childProgress(&o, "start\t101\t1\t" ++ task);
    try Output.childProgress(&o, "about\t101\ttask\tchatgpt\tGPT-6 Luna\x1b[2J");
    try testing.expect(std.mem.find(u8, out.written(), "\x1b[2J") == null);
    try expectPlain(plainText(out.written(), &plain), "Subagent (Task)  GPT-6 Luna[2J");
    out.clearRetainingCapacity();
    try Output.childProgress(&o, "end\t101\t1\t1200");
    const seen = plainText(out.written(), &plain);
    try expectPlain(seen, "✓ Subagent (Task)  GPT-6 Luna[2J · 1.2s\n      Add path completion");
    try expectPlain(seen, "w…\n");

    // With a logo the image goes out once, and the row holds its cells.
    o.icons = &icons;
    try Output.childProgress(&o, "start\t102\t1\tcheck the diff");
    out.clearRetainingCapacity();
    try Output.childProgress(&o, "about\t102\t\tchatgpt\tGPT-6 Luna");
    const icon = (try icons.get("chatgpt")).?;
    try testing.expectEqual(1, std.mem.count(u8, out.written(), icon.setup.items));
    const entry = o.findActivity(.agent, "102").?;
    try testing.expect(entry.logo == icon);
    for ([_]usize{ 1, 8, 20, 40, 81, 200 }) |cols| {
        const layout = tui.responsive.Layout.of(cols);
        try o.drawCommitted(cols, entry, true, " · 1.2s", 0);
        try testing.expectEqual(if (layout.show_subagent_detail) @as(usize, 2) else 1, o.canvasOf().rows);
        out.clearRetainingCapacity();
        try o.canvasOf().write(&out.writer);
        try testing.expectEqual(layout.subagent_chrome, std.mem.find(u8, out.written(), icon.spans[0].text) != null);
    }
    // An unknown provider still names its model, and other roles their name.
    try Output.childProgress(&o, "start\t103\t1\tcheck");
    try Output.childProgress(&o, "about\t103\treview\tcustom\tlocal-1");
    try expectPlain(plainText(out.written(), &plain), "Subagent (Review)  local-1");
    try testing.expect(!std.meta.eql(roleStyle("Review"), roleStyle("Task")));
    try testing.expect(std.meta.eql(roleStyle("my-role"), roleStyle("My-Role")));
    try testing.expect(o.findActivity(.agent, "103").?.logo == null);
}

test "docked agents panel expands on desktop and compacts on narrow/short panes" {
    const testing = std.testing;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out.writer, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{ .mode = .tty, .out = &out.writer, .err = &err.writer, .allocator = testing.allocator, .composer = &ed };
    defer o.deinit();
    var plain: [16384]u8 = undefined;

    // Desktop wide+tall: native and external subagents both stay docked even
    // after assistant text arrives ("Waiting for results.").
    o.tty.screen_override = .{ .cols = 81, .rows = 24 };
    ed.region().anchorAt(24, 24);
    try o.beginTurn();
    try o.pinAgent("step-1:0", "7A Bulletin", "port bulletin_board.zig");
    try o.pinAgent("step-1:1", "7B NPC Life", "port citizen_brain.zig");
    try o.pinAgent("step-1:2", "7C Colosseum", "port colosseum_live.zig");
    try o.pinAgent("step-1:3", "7D UI Cmds", "port commands.zig");
    try Output.childProgress(&o, "start\t201\t1\tinspect parser");
    try Output.childProgress(&o, "tool\t201\tgrep region src");
    try o.emit(.{ .text = "Waiting for results.\n" });
    const wide = plainText(liveFrame(&ed), &plain);
    try expectPlain(wide, "Agents · 5 running");
    try expectPlain(wide, "7A Bulletin");
    try expectPlain(wide, "7D UI Cmds");
    try expectPlain(wide, "inspect parser");
    try expectPlain(wide, "grep region src");
    try testing.expect(ed.region().height <= 24);

    // Short wide pane caps visible rows at 3 and reports overflow.
    o.tty.screen_override = .{ .cols = 81, .rows = 14 };
    ed.region().anchorAt(14, 14);
    try o.prepare();
    try o.showLive();
    const short = plainText(liveFrame(&ed), &plain);
    try expectPlain(short, "Agents · 5 running · +2 more");
    try testing.expect(ed.region().height <= 14);

    // Mobile narrow pane folds to a single compact summary line.
    o.tty.screen_override = .{ .cols = 50, .rows = 24 };
    ed.region().anchorAt(24, 24);
    try o.prepare();
    try o.showLive();
    const narrow = plainText(liveFrame(&ed), &plain);
    try expectPlain(narrow, "5 agents · ");
    try testing.expect(std.mem.find(u8, narrow, "Agents · 5 running") == null);
    try testing.expect(ed.region().height <= 24);

    // Unpinning a failed launch removes batched ids (step-1:0..3) and leaves native.
    o.unpinAgent("step-1");
    try testing.expectEqual(@as(usize, 1), o.pinnedAgentCount());
    try testing.expectEqual(@as(usize, 0), o.tty.pinned_agents.items.len);

    // Cramped pane keeps compact single row even at wide width.
    o.tty.screen_override = .{ .cols = 81, .rows = 8 };
    ed.region().anchorAt(8, 8);
    try o.prepare();
    try o.showLive();
    const cramped = plainText(liveFrame(&ed), &plain);
    try expectPlain(cramped, "1 agent · ");
    try testing.expect(std.mem.find(u8, cramped, "Agents · 1 running") == null);
    try testing.expect(ed.region().height <= 8);

    // Direct width sweep verifies no clipping/underflow down to 1 column.
    var surface = tui.Canvas.init(testing.allocator);
    defer surface.deinit();
    const sample = [_]AgentRow{
        .{ .name = "7A Bulletin", .detail = "port social", .started = 0 },
        .{ .name = "Subagent (Task)", .detail = "inspect parser", .step = "rg foo", .model = "GPT-6", .context = 12_000, .started = 0 },
    };
    for (1..40) |cols| {
        try drawAgentsPanel(try surface.begin(.{ .cols = cols, .rows = 1 }), &sample, 1, .{}, 65_000, 0, 100_000);
        try drawAgentsPanel(try surface.begin(.{ .cols = cols, .rows = 3 }), &sample, 3, .{}, 65_000, 0, 100_000);
    }

    // Re-pinning an id fills empty role/label fields without duplicating or
    // overwriting an existing role. (One native subagent is still active.)
    try o.pinAgent("step-late", "", "");
    try o.pinAgent("step-late", "Late Role", "Late Task");
    try o.pinAgent("step-late", "Ignored Role", "Ignored Task");
    try testing.expectEqual(@as(usize, 1), o.tty.pinned_agents.items.len);
    try testing.expectEqual(@as(usize, 2), o.pinnedAgentCount());
    try testing.expectEqualStrings("Late Role", o.tty.pinned_agents.items[0].role.items);
    try testing.expectEqualStrings("Late Task", o.tty.pinned_agents.items[0].label.items);
    o.unpinAgent("step-late");
    try testing.expectEqual(@as(usize, 1), o.pinnedAgentCount());

    // Ending the turn clears both native and pinned agents.
    try o.pinAgent("step-2", "7E Cleanup", "cleanup");
    try o.finishTurn();
    try testing.expectEqual(@as(usize, 0), o.pinnedAgentCount());
    try testing.expect(std.mem.find(u8, liveFrame(&ed), "7E Cleanup") == null);
}

test "every tool row shares one mark, one verb style and one right edge" {
    const testing = std.testing;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var plain: [16384]u8 = undefined;
    var o: Output = .{ .mode = .tty, .out = &out.writer, .err = &out.writer, .allocator = testing.allocator };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 80, .rows = 24 };
    const pad = struct {
        fn row(comptime left: []const u8, comptime right: []const u8, comptime cols: usize) []const u8 {
            // The mark is three bytes and one cell.
            const gap: [cols + 2 - left.len - right.len]u8 = @splat(' ');
            return left ++ gap ++ right;
        }
    }.row;

    for ([_][]const u8{ "edit", "write", "read" }, [_][]const u8{ "Edit     ", "Write    ", "Read     " }) |kind, verb| {
        var buf: [64]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "{s}\t7\t0\t1\t3\ta.txt\t0\t1\t+x", .{kind});
        try o.drawChange(80, change.Report.parse(line) orelse continue, 0, .{}, .{}, 1);
        const styled = try o.frameBytes();
        try testing.expect(std.mem.find(u8, styled, "●") == null);
        var want: [32]u8 = undefined;
        try expectPlain(plainText(styled, &plain), try std.fmt.bufPrint(&want, "  ✓ {s}a.txt", .{verb}));
    }

    var entry: Activity = .{ .took = 3800 };
    defer entry.name.deinit(testing.allocator);
    defer entry.detail.deinit(testing.allocator);
    try entry.name.appendSlice(testing.allocator, "Execute");
    try entry.detail.appendSlice(testing.allocator, "zig build test");
    try o.drawCommitted(80, &entry, true, "", 0);
    try expectPlain(plainText(try o.frameBytes(), &plain), pad("  ✓ Execute  zig build test", "3.8s", 80));
    // A wide terminal doesn't pull the time away from its command.
    try o.drawCommitted(160, &entry, true, "", 0);
    try expectPlain(plainText(try o.frameBytes(), &plain), pad("  ✓ Execute  zig build test", "3.8s", 100));
    // Only a failure colours the verb, which is never dim.
    try testing.expect(std.mem.find(u8, try o.frameBytes(), "\x1b[2mExecute") == null);
    try testing.expect(std.mem.find(u8, try o.frameBytes(), "\x1b[31m") == null);
    try o.drawCommitted(80, &entry, false, "", 0);
    try testing.expect(std.mem.find(u8, try o.frameBytes(), "\x1b[31mExecute") != null);

    // The time goes on what ran, and a long command wraps short of it.
    entry.detail.clearRetainingCapacity();
    try entry.detail.appendSlice(testing.allocator, "read a.zig · zig build test");
    try o.drawCommitted(80, &entry, true, "", 0);
    try expectPlain(plainText(try o.frameBytes(), &plain), "a.zig\n" ++ comptime pad("    Execute  zig build test", "3.8s", 78));
    entry.detail.clearRetainingCapacity();
    try entry.detail.appendSlice(testing.allocator, "echo");
    for (0..40) |_| try entry.detail.appendSlice(testing.allocator, " word");
    for ([_]usize{ 1, 2, 8, 20, 44, 80 }) |cols| {
        try o.drawCommitted(cols, &entry, true, "", 0);
        var rows = std.mem.splitScalar(u8, plainText(try o.frameBytes(), &plain), '\n');
        const first = rows.next().?;
        try testing.expectEqual(cols >= 44, std.mem.endsWith(u8, first, "  3.8s"));
    }
}

test "a direct file tool shows its change row once, not a second tool row" {
    const testing = std.testing;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var plain: [16384]u8 = undefined;
    var o: Output = .{ .mode = .tty, .out = &out.writer, .err = &out.writer, .allocator = testing.allocator };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 80, .rows = 24 };

    // The change report is the read's row, so settling prints no second one.
    try o.emit(.{ .tool_start = .{ .id = "r1", .name = "read", .arguments = "", .display = "/home/jlo/dev/mcode/src/ui/output.zig:4760–4879" } });
    out.clearRetainingCapacity();
    try Output.childProgress(&o, "read\t7\t0\t4760\t4879\t/home/jlo/dev/mcode/src/ui/output.zig\t0\t0");
    try expectPlain(plainText(out.written(), &plain), "✓ Read     /home/jlo/dev/mcode/src/ui/output.zig:4760-4879");
    out.clearRetainingCapacity();
    try o.emit(.{ .tool_end = .{ .id = "r1", .name = "read", .ok = true, .output = "noise" } });
    try testing.expect(std.mem.find(u8, plainText(out.written(), &plain), "✓ Read") == null);

    try o.emit(.{ .tool_start = .{ .id = "e1", .name = "edit", .arguments = "", .display = "src/a.zig" } });
    out.clearRetainingCapacity();
    try Output.childProgress(&o, "edit\t7\t0\t3\t0\tsrc/a.zig\t1\t1\t-old\t+new");
    try expectPlain(plainText(out.written(), &plain), "✓ Edit     src/a.zig");
    out.clearRetainingCapacity();
    try o.emit(.{ .tool_end = .{ .id = "e1", .name = "edit", .ok = true, .output = "noise" } });
    try testing.expect(std.mem.find(u8, plainText(out.written(), &plain), "✓ Edit") == null);

    // A call with no change row still reports its own row, failure included.
    try o.emit(.{ .tool_start = .{ .id = "e2", .name = "edit", .arguments = "", .display = "src/a.zig" } });
    out.clearRetainingCapacity();
    try o.emit(.{ .tool_end = .{ .id = "e2", .name = "edit", .ok = false, .output = "error: old text not found" } });
    try expectPlain(plainText(out.written(), &plain), "✗ Edit");
}

test "adjacent reads of one file settle as a single counted row" {
    const testing = std.testing;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var plain: [32768]u8 = undefined;
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out.writer, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{
        .mode = .tty,
        .out = &out.writer,
        .err = &out.writer,
        .allocator = testing.allocator,
        .composer = &ed,
    };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 80, .rows = 24 };
    ed.region().anchor = .{ .screen = 24, .span = 4 };
    try o.beginTurn();

    const ranges = [_][2]usize{ .{ 123, 382 }, .{ 1478, 1597 }, .{ 1798, 1907 }, .{ 2753, 2822 }, .{ 3206, 3365 } };
    for (ranges, 0..) |range, i| {
        var id_buf: [16]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buf, "r{d}", .{i});
        var display_buf: [128]u8 = undefined;
        const display = try std.fmt.bufPrint(&display_buf, "src/ui/settings_overlay.zig:{d}-{d}", .{ range[0], range[1] });
        try o.emit(.{ .tool_start = .{ .id = id, .name = "read", .arguments = "", .display = display } });
        var report_buf: [160]u8 = undefined;
        const report = try std.fmt.bufPrint(&report_buf, "read\t7\t0\t{d}\t{d}\tsrc/ui/settings_overlay.zig\t0\t0", .{ range[0], range[1] });
        try Output.childProgress(&o, report);
        try o.emit(.{ .tool_end = .{ .id = id, .name = "read", .ok = true, .output = "file contents" } });
    }

    // One journal entry represents all five reads and updates the row in place.
    try testing.expectEqual(@as(usize, 1), o.tty.journal.entries.items.len);
    const grouped = o.tty.journal.entries.items[0].item;
    try testing.expectEqual(@as(usize, 5), grouped.change.reads);
    const rendered = plainText(try o.itemBytes(80, grouped), &plain);
    try expectPlain(rendered, "✓ Read     src/ui/settings_overlay.zig · 5 reads");
    try testing.expect(std.mem.find(u8, rendered, ":123-382") == null);
    try expectPlain(plainText(out.written(), &plain), "✓ Read     src/ui/settings_overlay.zig · 5 reads");
    // A narrow pane trims the directory prefix while keeping the filename and count.
    const narrow = plainText(try o.itemBytes(44, grouped), &plain);
    try expectPlain(narrow, "settings_overlay.zig · 5 reads");

    // A lone read of another file starts a new row and keeps its precise range.
    try o.emit(.{ .tool_start = .{ .id = "single", .name = "read", .arguments = "", .display = "src/a.zig:1-9" } });
    try Output.childProgress(&o, "read\t7\t0\t1\t9\tsrc/a.zig\t0\t0");
    try o.emit(.{ .tool_end = .{ .id = "single", .name = "read", .ok = true, .output = "file contents" } });
    try testing.expectEqual(@as(usize, 2), o.tty.journal.entries.items.len);
    try testing.expectEqual(@as(usize, 1), o.tty.journal.entries.items[1].item.change.reads);
    try expectPlain(plainText(try o.itemBytes(80, o.tty.journal.entries.items[1].item), &plain), "✓ Read     src/a.zig:1-9");

    // A subagent read of the same file keeps its own row.
    try o.emit(.{ .tool_start = .{ .id = "sub", .name = "execute", .arguments = "", .display = "child" } });
    try Output.childProgress(&o, "read\t7\t1\t10\t20\tsrc/a.zig\t0\t0");
    try o.emit(.{ .tool_end = .{ .id = "sub", .name = "execute", .ok = true, .output = "" } });
    // Execute adds its own settled activity row after the subagent read.
    try testing.expectEqual(@as(usize, 4), o.tty.journal.entries.items.len);
    try testing.expectEqual(@as(usize, 1), o.tty.journal.entries.items[2].item.change.reads);
    try testing.expectEqual(@as(u8, 1), change.Report.parse(o.tty.journal.entries.items[2].item.change.text).?.depth);

    // Adjacent reads inside one script stay collapsed even past max_changes.
    try o.emit(.{ .tool_start = .{ .id = "many", .name = "execute", .arguments = "", .display = "scan" } });
    for (0..max_changes + 5) |i| {
        var report_buf: [128]u8 = undefined;
        const report = try std.fmt.bufPrint(&report_buf, "read\t7\t0\t{d}\t{d}\tsrc/scan.zig\t0\t0", .{ i + 1, i + 10 });
        try Output.childProgress(&o, report);
    }
    try o.emit(.{ .tool_end = .{ .id = "many", .name = "execute", .ok = true, .output = "" } });
    var found_scan: ?usize = null;
    for (o.tty.journal.entries.items) |entry| {
        if (entry.item != .change) continue;
        const parsed = change.Report.parse(entry.item.change.text) orelse continue;
        if (std.mem.eql(u8, parsed.path, "src/scan.zig")) found_scan = entry.item.change.reads;
    }
    try testing.expectEqual(@as(?usize, max_changes + 5), found_scan);

    // Prose and turn boundaries both stop coalescing.
    try o.emit(.{ .text = "Checking again.\n" });
    try o.emit(.{ .tool_start = .{ .id = "after-text", .name = "read", .arguments = "", .display = "src/scan.zig:1-5" } });
    try Output.childProgress(&o, "read\t7\t0\t1\t5\tsrc/scan.zig\t0\t0");
    try o.emit(.{ .tool_end = .{ .id = "after-text", .name = "read", .ok = true, .output = "" } });
    try testing.expectEqual(@as(usize, 1), o.tty.journal.entries.items[o.tty.journal.entries.items.len - 1].item.change.reads);

    try o.emit(.done);
    try o.beginTurn();
    try o.emit(.{ .tool_start = .{ .id = "next-turn", .name = "read", .arguments = "", .display = "src/scan.zig:6-10" } });
    try Output.childProgress(&o, "read\t7\t0\t6\t10\tsrc/scan.zig\t0\t0");
    try o.emit(.{ .tool_end = .{ .id = "next-turn", .name = "read", .ok = true, .output = "" } });
    try testing.expectEqual(@as(usize, 1), o.tty.journal.entries.items[o.tty.journal.entries.items.len - 1].item.change.reads);
}

test "adjacent external read_file calls settle as a single counted row" {
    const testing = std.testing;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var plain: [32768]u8 = undefined;
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out.writer, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{
        .mode = .tty,
        .out = &out.writer,
        .err = &out.writer,
        .allocator = testing.allocator,
        .composer = &ed,
    };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 80, .rows = 24 };
    ed.region().anchor = .{ .screen = 24, .span = 4 };
    try o.beginTurn();

    const displays = [_][]const u8{
        "src/ui/settings_overlay.zig:123-382",
        "src/ui/settings_overlay.zig:1478–1597",
        "src/ui/settings_overlay.zig:1798",
        "src/ui/settings_overlay.zig",
    };
    for (displays, 0..) |display, i| {
        var id_buf: [16]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buf, "rf{d}", .{i});
        try o.emit(.{ .tool_start = .{ .id = id, .name = "read_file", .arguments = "", .display = display } });
        try o.emit(.{ .tool_end = .{ .id = id, .name = "read_file", .ok = true, .output = "file contents" } });
    }

    try testing.expectEqual(@as(usize, 1), o.tty.journal.entries.items.len);
    const grouped = o.tty.journal.entries.items[0].item;
    try testing.expectEqual(@as(usize, 4), grouped.activity.reads);
    const rendered = plainText(try o.itemBytes(80, grouped), &plain);
    try expectPlain(rendered, "✓ Read  src/ui/settings_overlay.zig · 4 reads");
    try testing.expect(std.mem.find(u8, rendered, ":123-382") == null);
    try expectPlain(plainText(out.written(), &plain), "✓ Read  src/ui/settings_overlay.zig · 4 reads");

    // Failed reads and other files do not merge into the counted row.
    try o.emit(.{ .tool_start = .{ .id = "rf-err", .name = "read_file", .arguments = "", .display = "src/ui/settings_overlay.zig:1-5" } });
    try o.emit(.{ .tool_end = .{ .id = "rf-err", .name = "read_file", .ok = false, .output = "not found" } });
    try testing.expectEqual(@as(usize, 3), o.tty.journal.entries.items.len); // read, failed read, failure tail
    try testing.expectEqual(@as(usize, 1), o.tty.journal.entries.items[1].item.activity.reads);

    try testing.expectEqualStrings("src/a.zig", readDisplayPath("src/a.zig:10-20"));
    try testing.expectEqualStrings("src/a.zig", readDisplayPath("src/a.zig:10–20"));
    try testing.expectEqualStrings("src/a.zig", readDisplayPath("src/a.zig:10"));
    try testing.expectEqualStrings("src/a.zig:meta", readDisplayPath("src/a.zig:meta"));
    try testing.expectEqualStrings(":10-20", readDisplayPath(":10-20"));
}

test "file headers right align request stats and leave them off narrow or delegated rows" {
    const testing = std.testing;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out.writer, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{ .mode = .tty, .out = &out.writer, .err = &out.writer, .allocator = testing.allocator, .composer = &ed };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 81, .rows = 24 };
    var plain: [4096]u8 = undefined;
    try o.beginTurn();
    try o.beginRequest();
    try o.modelProgress(false, 86);
    o.tty.request.?.stats.elapsed = 2000;
    o.modelDone(31_000, 86);
    try o.emit(.{ .tool_start = .{ .id = "a", .name = "execute", .arguments = "", .display = "edit" } });
    const label = "↑31k ↓86 · 43.0 tok/s";
    const edit = "edit\t7\t0\t12\t0\tsrc/a.zig\t1\t1\t-old\t+new";
    out.clearRetainingCapacity();
    // Capture even with the display off so toggles work on replay.
    try Output.childProgress(&o, edit);
    try testing.expect(std.mem.find(u8, out.written(), label) == null);
    const item = o.tty.journal.entries.items[o.tty.journal.entries.items.len - 1].item;
    o.setStats(.{});
    const wide = plainText(try o.itemBytes(80, item), &plain);
    const header = wide[item.change.top..std.mem.findScalarPos(u8, wide, item.change.top, '\n').?];
    try testing.expect(std.mem.startsWith(u8, header, "  ✓ Edit     src/a.zig  "));
    try testing.expect(std.mem.endsWith(u8, header, "  +1 -1  " ++ label));
    try testing.expectEqual(@as(usize, 80), tui.textWidth(header));
    const narrow = plainText(try o.itemBytes(29, item), &plain);
    try expectPlain(narrow, "✓ Edit src/a.zig");
    try expectPlain(narrow, "+1 -1");
    try testing.expect(std.mem.find(u8, narrow, "old") == null);
    try testing.expect(std.mem.find(u8, narrow, label) == null);
    o.setStats(.{ .headers = false });
    try testing.expect(std.mem.find(u8, plainText(try o.itemBytes(80, item), &plain), label) == null);
    o.setStats(.{ .input = false, .output = false });
    const only_rate = plainText(try o.itemBytes(80, item), &plain);
    try expectPlain(only_rate, "43.0 tok/s");
    try testing.expect(std.mem.find(u8, only_rate, " · ") == null);
    o.setStats(.{});
    try Output.childProgress(&o, "edit\t7\t1\t12\t0\tsrc/b.zig\t1\t1\t-old\t+new");
    const delegated = o.tty.journal.entries.items[o.tty.journal.entries.items.len - 1].item;
    try testing.expect(!delegated.change.usage.shown(.{}));
}

test "file changes settle inline, bounded, and redraw at another width" {
    const testing = std.testing;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var plain: [16384]u8 = undefined;
    var o: Output = .{ .mode = .tty, .out = &out.writer, .err = &out.writer, .allocator = testing.allocator };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 80, .rows = 24 };
    const edit = "edit\t7\t0\t12\t0\tsrc/a.zig\t1\t5\t-    old\t+    new\x1b[2J";
    // Nothing is running, so nobody legitimate sent it.
    try Output.childProgress(&o, edit);
    try testing.expectEqual(0, out.written().len);

    try o.emit(.{ .tool_start = .{ .id = "a", .name = "execute", .arguments = "", .display = "edit" } });
    out.clearRetainingCapacity();
    try Output.childProgress(&o, edit);
    try testing.expect(std.mem.find(u8, out.written(), "\x1b[2J") == null);
    const seen = plainText(out.written(), &plain);
    for ([_][]const u8{ "  ✓ Edit     src/a.zig                                                    +5 -1", "12 -     old", "12 +     new", "… 4 more changed lines" }) |wanted|
        try expectPlain(seen, wanted);
    for ([_]usize{ 1, 2, 8, 20 }) |cols| try o.drawChange(cols, change.Report.parse(edit), 1, .{}, .{}, 1);

    // Removed lines sit on red and added ones on green.
    try testing.expect(std.mem.find(u8, out.written(), "48;5;52") != null);
    try testing.expect(std.mem.find(u8, out.written(), "48;5;22") != null);

    // A replaced line shades the words that changed, and a narrow row
    // moves along to show them.
    for ([_]usize{ 80, 44 }) |cols| {
        o.tty.screen_override = .{ .cols = cols, .rows = 24 };
        out.clearRetainingCapacity();
        try Output.childProgress(&o, "edit\t7\t0\t12\t0\tsrc/a.zig\t1\t1\t-const page = try o.windowPage(visible, top);\t+const page = try o.windowPage(visible, top, .scroll);");
        try testing.expect(std.mem.find(u8, out.written(), "48;5;28") != null);
        try testing.expect(std.mem.find(u8, out.written(), "48;5;88") == null);
        const row = plainText(out.written(), &plain);
        try expectPlain(row, "top, .scroll);");
        try testing.expectEqual(cols == 44, std.mem.find(u8, row, "12 + …") != null);
    }
    o.tty.screen_override = .{ .cols = 80, .rows = 24 };

    // Code keeps its syntax colours over the highlight.
    out.clearRetainingCapacity();
    try Output.childProgress(&o, "write\t7\t0\t1\t0\tsrc/b.zig\t0\t1\t+const x = 1;");
    try testing.expect(std.mem.find(u8, out.written(), "\x1b[35") != null);
    try expectPlain(plainText(out.written(), &plain), "1 + const x = 1;");
    out.clearRetainingCapacity();
    try Output.childProgress(&o, "write\t7\t0\t1\t0\tnotes.unknown\t0\t1\t+const x = 1;");
    try testing.expect(std.mem.find(u8, out.written(), "\x1b[35") == null);

    // A long write shows both ends, with the last lines' own numbers.
    out.clearRetainingCapacity();
    const long = "write\t7\t0\t1\t0\tsrc/c.zig\t0\t18\t+a\t+b\t+c\t+x\t+y\t+z";
    try Output.childProgress(&o, long);
    const ends = plainText(out.written(), &plain);
    for ([_][]const u8{ "  ✓ Write    src/c.zig                                                 18 lines", "3 + c", "… 12 more lines", "16 + x", "18 + z" }) |wanted|
        try expectPlain(ends, wanted);
    for ([_]usize{ 1, 2, 8, 20 }) |cols| try o.drawChange(cols, change.Report.parse(long), 1, .{ .hover = true }, .{}, 1);

    // The next diff gets a gap, and a narrow row keeps the file name.
    o.tty.screen_override = .{ .cols = 34, .rows = 24 };
    out.clearRetainingCapacity();
    try Output.childProgress(&o, "edit\t7\t0\t3\t0\tvery/long/directory/names/b.zig\t0\t1\t+x");
    try testing.expect(o.tty.activity_blank);
    const tiny_edit = plainText(out.written(), &plain);
    try expectPlain(tiny_edit, "\n✓ Edit ");
    try expectPlain(tiny_edit, "b.zig");
    try expectPlain(tiny_edit, "+1");
    try testing.expect(std.mem.find(u8, tiny_edit, "+x") == null);

    for (0..max_changes + 20) |_| try Output.childProgress(&o, "read\t7\t0\t1\t9\tb.txt\t0\t0");
    try testing.expectEqual(max_changes + 1, o.tty.changes);
    try o.emit(.{ .tool_end = .{ .id = "a", .name = "execute", .ok = true, .output = "" } });
    try testing.expectEqual(0, o.tty.changes);
}

test "multi-hunk edits draw context rows, accent bars, and folded gaps" {
    const testing = std.testing;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var plain: [16384]u8 = undefined;
    var o: Output = .{ .mode = .tty, .out = &out.writer, .err = &out.writer, .allocator = testing.allocator };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 64, .rows = 24 };
    try o.emit(.{ .tool_start = .{ .id = "h", .name = "execute", .arguments = "", .display = "edit" } });
    out.clearRetainingCapacity();
    const multi = "edit\t7\t0\t402\t0\tsrc/a.zig\t2\t2\t-old1\t+new1\t keep1\t@194\t keep5\t-old2\t+new2";
    try Output.childProgress(&o, multi);
    const seen = plainText(out.written(), &plain);
    for ([_][]const u8{ "▎", "402 - old1", "402 + new1", "403   keep1", "… 194 lines", "598   keep5", "599 - old2", "599 + new2" }) |wanted|
        try expectPlain(seen, wanted);
    for ([_]usize{ 1, 8, 24 }) |cols| try o.drawChange(cols, change.Report.parse(multi), 1, .{}, .{}, 1);
}

test "mail shows one 📬 NAME row, and a resize clips it at the new width" {
    const testing = std.testing;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var plain: [16384]u8 = undefined;
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out.writer, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{ .mode = .tty, .out = &out.writer, .err = &out.writer, .allocator = testing.allocator, .composer = &ed };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 34, .rows = 24 };

    // The opening line is the summary the sender was asked for. Everything
    // after it still reaches the model, but none of it takes transcript rows.
    try o.mail("lexer-split", "Token.kind is now Token.tag; rebase before you build.\n\nThe parser and its tests moved with it, so a build against the old name will fail in several places.", false);
    const tiny_mail = plainText(out.written(), &plain);
    try testing.expect(std.mem.find(u8, tiny_mail, "parser") == null);
    try testing.expect(std.mem.find(u8, tiny_mail, "LEXER_SPLIT") == null);
    try expectPlain(tiny_mail, "📬 Token.kind is now");

    // The journal keeps the summary, not the cells a narrow terminal had
    // room for, so widening brings the rest of that line back.
    var page = try o.composePage(.{ .cols = 81, .rows = 24 });
    try expectPlain(plainText(page.bytes, &plain), "📬 LEXER_SPLIT > Token.kind is now Token.tag; rebase before you build …\n");
    try testing.expectEqual(@as(usize, 1), page.rows);

    // A message that's already one short line needs no ellipsis, and one
    // long line clips at the edge like a tool detail does.
    o.tty.screen_override = .{ .cols = 81, .rows = 24 };
    try o.mail("cin inbox", "ping 11\n", false);
    // A sender who signed the opening line doesn't get named twice.
    try o.mail("staging-release", "staging-release: Your jars work is done.\n\nThe basket shipped with it.", false);
    try o.mail("theme-preview", "Cycling the theme repaints the real session behind the settings panel, with \x1b[2J enough trailing detail to fall off the edge", false);
    try testing.expect(std.mem.find(u8, out.written(), "\x1b[2J") == null);
    page = try o.composePage(.{ .cols = 81, .rows = 24 });
    const seen = plainText(page.bytes, &plain);
    try expectPlain(seen, "📬 SHELL > ping 11\n");
    try expectPlain(seen, "📬 STAGING_RELEASE > Your jars work is done …\n");
    try testing.expect(std.mem.find(u8, seen, "staging-release:") == null);
    try testing.expect(std.mem.find(u8, seen, "✉") == null);
    try testing.expect(std.mem.find(u8, seen, "…\n") != null);
    try testing.expect(std.mem.find(u8, seen, "fall off the edge") == null);
    // Four mail rows, with the blank each later one earns.
    try testing.expectEqual(@as(usize, 7), page.rows);
}

test "a streamed code fence keeps its language icon through a redraw" {
    const testing = std.testing;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out.writer, &fds);
    defer freeComposer(&ed, fds);
    var pictures = tui.Pictures.init(testing.allocator, true);
    defer pictures.deinit();
    var o: Output = .{ .mode = .tty, .out = &out.writer, .err = &out.writer, .allocator = testing.allocator, .composer = &ed, .pictures = &pictures };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 80, .rows = 24 };
    try o.beginTurn();
    try o.emit(.{ .text = "```ba" });
    try o.emit(.{ .text = "sh\nzig build\n```\n" });
    const placeholder = "\u{10eeee}";
    try testing.expect(std.mem.find(u8, out.written(), placeholder) != null);
    try testing.expectEqual(1, pictures.icons.items.len);
    const page = try o.composePage(.{ .cols = 50, .rows = 24 });
    try testing.expect(std.mem.find(u8, page.bytes, placeholder) != null);
    try testing.expect(std.mem.find(u8, page.bytes, "\x1b_Ga=t") != null);
    try testing.expect(std.mem.find(u8, page.bytes, "bash") == null);
}

test "SGR wheel and drag reach the visible CAD pin without lending the mouse" {
    const t = std.testing;
    const screen = tui.size();
    if (screen.rows < 15 or screen.cols < 24) return error.SkipZigTest;
    var out: Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out.writer, &fds);
    defer freeComposer(&ed, fds);
    ed.mouse(true);
    try ed.term.enableMouse();
    var o: Output = .{ .mode = .tty, .out = &out.writer, .err = &out.writer, .allocator = t.allocator, .composer = &ed };
    defer o.deinit();
    ed.transcript = o.transcript();
    ed.idle_panel = o.idlePanel();
    ed.term.region.anchorAt(screen.rows, screen.rows);
    try o.pin.set(t.allocator, "part.obj");
    o.pin.cad_active = true;
    const rgba = try t.allocator.alloc(u8, 80 * 40 * 4);
    @memset(rgba, 255);
    o.pin.picture = .{ .gpa = t.allocator, .graphics = false, .id = 0, .raster = .{ .width = 80, .height = 40, .rgba = rgba } };
    try ed.idle_panel.?.draw(&o, screen);
    const x = screen.usable() / 2 + 1;
    const y = screen.rows - ed.frame.rows - 1;
    var bytes: [256]u8 = undefined;
    const input = try std.fmt.bufPrint(&bytes, "\x1b[<64;{0d};{1d}M\x1b[<2;{0d};{1d}M\x1b[<34;{2d};{1d}M\x1b[<2;{2d};{1d}m", .{ x, y, x + 1 });
    _ = linux.write(fds[1], input.ptr, input.len);
    try ed.pollInput();
    try t.expect(ed.term.mouse_on and !ed.holdingView());
    try t.expect(o.pin.options.zoom > 1 and o.pin.options.pan_x > 0);
}

test "SGR drag stays highlighted across streaming commits and copies the original scrolled row" {
    const t = std.testing;
    var buf: [16384]u8 = undefined;
    var out = Writer.fixed(&buf);
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out, &fds);
    defer freeComposer(&ed, fds);
    defer ed.clearSelection() catch unreachable;
    ed.mouse(true);
    try ed.term.enableMouse();
    var o: Output = .{ .mode = .tty, .out = &out, .err = &out, .allocator = t.allocator, .composer = &ed };
    defer o.deinit();
    ed.transcript = o.transcript();
    const screen = tui.size();
    if (screen.rows < 4 or screen.cols < 10) return error.SkipZigTest;
    ed.term.region.anchorAt(screen.rows, screen.rows - 2);
    for ([_][]const u8{ "old", "mid", "end", "abcdef" }) |line|
        try o.recordSpans(&.{.{ .text = line }}, .words);
    for (0..4) |_| try o.record(.blank);
    const across = "\x1b[<64;1;1M\x1b[<0;2;1M\x1b[<32;4;1M\x1b[<64;1;1M\x1b[<0;1;1m";
    _ = linux.write(fds[1], across.ptr, across.len);
    try ed.pollInput();
    try t.expect(std.mem.find(u8, out.buffered(), "\x1b[0;7mold") != null);
    try t.expect(std.mem.find(u8, out.buffered(), "\x1b]52;c;b2xkCm1pZAplbmQKYWI=\x1b\\") != null);
    const drag = "\x1b[<65;1;1M\x1b[<0;2;1M\x1b[<64;2;1M\x1b[<65;4;1M";
    _ = linux.write(fds[1], drag.ptr, drag.len);
    try ed.pollInput();
    try t.expect(ed.term.mouse_on and ed.holdingView());
    try t.expect(std.mem.find(u8, out.buffered(), "\x1b[0;7mbcd") != null);
    const before = out.end;
    try o.message("new output", .{ .glyph = "!", .style = .{} }, .plain, false);
    try o.showLive();
    try t.expectEqual(before, out.end);
    const release = "\x1b[<0;4;1m";
    _ = linux.write(fds[1], release.ptr, release.len);
    try ed.pollInput();
    try t.expect(std.mem.find(u8, out.buffered()[before..], "\x1b]52;c;YmNk\x1b\\") != null);
    const copied = out.end;
    const hover = "\x1b[<35;8;2M";
    _ = linux.write(fds[1], hover.ptr, hover.len);
    try ed.pollInput();
    try t.expect(ed.selection != null and ed.pressed == null);
    try t.expectEqual(copied, out.end);
    // Still scrolled up from the wheel, until a key returns to the bottom.
    const typed = "x";
    _ = linux.write(fds[1], typed.ptr, typed.len);
    try ed.pollInput();
    try t.expect(!ed.holdingView());
    try t.expect(std.mem.find(u8, out.buffered()[before..], "new output") != null);
    // At the bottom, a finished highlight holds new output until dismissed.
    ed.term.region.anchorAt(screen.rows, screen.rows - 2);
    try o.recordSpans(&.{.{ .text = "abcdef" }}, .words);
    try o.record(.blank);
    const again = "\x1b[<0;2;1M\x1b[<32;4;1M\x1b[<0;4;1m";
    _ = linux.write(fds[1], again.ptr, again.len);
    try ed.pollInput();
    try t.expect(ed.holdingView() and ed.selection != null);
    const released = out.end;
    try o.message("later output", .{ .glyph = "!", .style = .{} }, .plain, false);
    try o.showLive();
    try t.expectEqual(released, out.end);
    const click = "\x1b[<0;1;2M\x1b[<0;1;2m";
    _ = linux.write(fds[1], click.ptr, click.len);
    try ed.pollInput();
    try o.prepare();
    try o.showLive();
    try t.expect(!ed.holdingView() and ed.selection == null);
    try t.expect(std.mem.find(u8, out.buffered()[released..], "later output") != null);
    try t.expect(std.mem.find(u8, out.buffered()[before..], "new output") != null);
}

/// Just enough terminal to replay `paintWindow`: whole rows of bytes.
const TestScreen = struct {
    rows: [12][]const u8 = @splat(""),
    row: usize = 0,
    bottom: usize = 12,

    fn feed(s: *TestScreen, bytes: []const u8) !void {
        var i: usize = 0;
        while (i < bytes.len) {
            if (std.mem.startsWith(u8, bytes[i..], "\x1b_G")) {
                i = std.mem.findPos(u8, bytes, i, "\x1b\\").? + 2;
                continue;
            }
            try std.testing.expect(std.mem.startsWith(u8, bytes[i..], "\x1b["));
            var end = i + 2;
            while (bytes[end] < 0x40) end += 1;
            var params = std.mem.splitScalar(u8, bytes[i + 2 .. end], ';');
            const first = std.fmt.parseInt(usize, params.next().?, 10) catch 1;
            i = end + 1;
            switch (bytes[end]) {
                'H' => s.row = first - 1,
                'r' => {
                    s.bottom = if (params.next()) |n| try std.fmt.parseInt(usize, n, 10) else 12;
                    s.row = 0;
                },
                'L' => {
                    std.mem.copyBackwards([]const u8, s.rows[s.row + first .. s.bottom], s.rows[s.row .. s.bottom - first]);
                    @memset(s.rows[s.row..][0..first], "");
                },
                'M' => {
                    std.mem.copyForwards([]const u8, s.rows[s.row .. s.bottom - first], s.rows[s.row + first .. s.bottom]);
                    @memset(s.rows[s.bottom - first .. s.bottom], "");
                },
                'K' => {
                    // The row runs to the next cursor address.
                    var stop = i;
                    while (stop < bytes.len) : (stop += 1) {
                        if (!std.mem.startsWith(u8, bytes[stop..], "\x1b[")) continue;
                        var at = stop + 2;
                        while (bytes[at] < 0x40) at += 1;
                        if (bytes[at] == 'H') break;
                    }
                    s.rows[s.row] = bytes[i..stop];
                    i = stop;
                },
                'B', 'C' => {},
                else => return error.UnexpectedSequence,
            }
        }
    }
};

test "shifted scrolling leaves the same screen as painting it whole" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var out: Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out.writer, &fds);
    defer freeComposer(&ed, fds);
    var pic: tui.Picture = .{ .gpa = t.allocator, .graphics = true, .id = 1234, .raster = .{
        .width = 160,
        .height = 160,
        .rgba = try t.allocator.alloc(u8, 160 * 160 * 4),
    } };
    defer pic.deinit();
    @memset(pic.raster.rgba, 255);
    var o: Output = .{ .mode = .tty, .out = &out.writer, .err = &out.writer, .allocator = t.allocator, .composer = &ed };
    defer o.deinit();
    o.tty.screen = .{ .cols = 40, .rows = 12 };
    for (0..30) |n| {
        const text = try std.fmt.allocPrint(arena.allocator(), "row {d}", .{n / 2});
        try o.record(.{ .spans = .{ .spans = &.{.{ .text = text, .style = .{ .bold = n % 3 == 0 } }}, .wrap = .words } });
        if (n % 4 == 0) try o.record(.blank);
        if (n % 10 == 5) try o.record(.{ .block = .{ .block = .{ .x = 0, .picture = &pic, .rows = 10, .max_rows = 10 }, .source = "", .top = 1, .gutter = false } });
    }
    var shifted: TestScreen = .{};
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    ed.browsing = true;
    for (0..400) |step| {
        // Past the oldest row now and then, where the window clamps.
        const visible: usize = if (step % 50 < 40) 9 else 7;
        const at = o.tty.scroll_rows;
        const by = random.uintLessThan(usize, 12);
        const target = @max(1, if (random.boolean()) at + by else at -| by);
        out.writer.end = 0;
        try o.paintWindow(visible, target);
        try shifted.feed(try arena.allocator().dupe(u8, out.written()));

        o.tty.painted_rows = 0;
        out.writer.end = 0;
        try o.paintWindow(visible, target);
        var whole: TestScreen = .{};
        try whole.feed(try arena.allocator().dupe(u8, out.written()));
        for (shifted.rows[0..visible], whole.rows[0..visible]) |a, b| try t.expectEqualStrings(b, a);

        if (step % 60 == 30) {
            // Output held back while browsing moves the tail, not the view.
            try o.record(.blank);
            _ = try o.beginFrame(40, 1);
            try o.commitFrame();
        }
    }
}

test "thinking evidence keeps the largest request, not the turn total" {
    const testing = std.testing;
    var buf: [4096]u8 = undefined;
    var written = Writer.fixed(&buf);
    var o: Output = .{ .mode = .tty, .out = &written, .err = &written, .allocator = testing.allocator };
    defer o.deinit();
    // The second chunk folds into a phase that's already thinking, so
    // the transcript drops its text; the byte count still earns it.
    try o.emit(.{ .reasoning = "first " });
    try o.emit(.{ .reasoning = "thought" });
    try testing.expectEqual(13, o.reasoning_bytes);
    o.finishThinking(null, 40);
    // A long tool loop of small requests must not escalate into max.
    for (0..20) |_| {
        try o.emit(.{ .reasoning = "small" });
        o.finishThinking(null, 2);
    }
    try testing.expectEqual(13, o.reasoning_bytes);
    try testing.expectEqual(40, o.reasoning_tokens);
    try o.emit(.{ .reasoning = "a considerably longer single request" });
    o.finishThinking(.high, 9);
    o.noteThinking(.auto, null);
    try testing.expectEqual(36, o.reasoning_bytes);
    try testing.expectEqual(40, o.reasoning_tokens);
    try testing.expectEqual(thinking.Level.high, o.settled_thinking.?);
    // Think, then no-think: the later plain request keeps the evidence.
    o.beginThinking();
    try o.emit(.{ .reasoning = "thought about it" });
    o.finishThinking(null, null);
    o.finishThinking(.off, null);
    try testing.expect(o.settled_thinking == null and o.reasoning_bytes > 0);
    // And the reverse: a plain request first settles off, until one thinks.
    o.beginThinking();
    o.finishThinking(.off, null);
    try testing.expectEqual(thinking.Level.off, o.settled_thinking.?);
    try o.emit(.{ .reasoning = "now it thinks" });
    try testing.expect(o.settled_thinking == null and o.reasoning_bytes > 0);
    o.beginThinking();
    try testing.expect(o.reasoning_bytes == 0 and o.reasoning_tokens == 0 and o.settled_thinking == null);
}

test "responsive layout sheds chrome on narrow and tiny panes and restores it wide" {
    const testing = std.testing;
    var num_buf: [16]u8 = undefined;
    try testing.expectEqualStrings("5 ", formatLineNumber(&num_buf, 5, 1));
    try testing.expectEqualStrings("71 ", formatLineNumber(&num_buf, 71, 2));
    try testing.expectEqualStrings("   71 ", formatLineNumber(&num_buf, 71, 5));

    var mail_buf: [128]u8 = undefined;
    const raw_mail = "WHAT_STATUS_THING > I am working on terminal layout";
    try testing.expectEqualStrings(raw_mail, formatMailRow(&mail_buf, raw_mail, std.math.maxInt(usize)));
    try testing.expectEqualStrings("WHAT_STAT… > I am working on terminal layout", formatMailRow(&mail_buf, raw_mail, 10));
    try testing.expectEqualStrings("I am working on terminal layout", formatMailRow(&mail_buf, raw_mail, 0));

    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out.writer, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{ .mode = .tty, .out = &out.writer, .err = &out.writer, .allocator = testing.allocator, .composer = &ed };
    defer o.deinit();
    o.setStats(.{});
    try o.beginTurn();
    try o.beginRequest();
    try o.modelProgress(false, 80);
    o.tty.request.?.stats.elapsed = 1000;
    o.modelDone(12_000, 80);
    try testing.expectEqualStrings("Total ↑12k ↓80 · 80.0 tok/s", ed.chrome.?.footer_note);
    try testing.expectEqualStrings("↑12k ↓80 · 80.0 tok/s", ed.chrome.?.footer_note_compact);
    try testing.expectEqualStrings("80.0 tok/s", ed.chrome.?.footer_note_minimal);

    var entry: Activity = .{ .took = 58_400 };
    defer entry.name.deinit(testing.allocator);
    defer entry.detail.deinit(testing.allocator);
    try entry.name.appendSlice(testing.allocator, "Execute");
    try entry.detail.appendSlice(testing.allocator, "m.vfs run Pt3Tm1APr8 bash -c 'cat a.py' · m.vfs diff Pt3Tm1APr8 · +3 more · git status build.zig");
    var plain: [4096]u8 = undefined;
    try o.drawCommitted(56, &entry, true, "", 0);
    try testing.expectEqual(@as(usize, 1), o.canvasOf().rows);
    const narrow_script = plainText(try o.frameBytes(), &plain);
    try expectPlain(narrow_script, "+5 more");
    try expectPlain(narrow_script, "58.4s");

    var sub: Activity = .{ .kind = .agent };
    defer sub.name.deinit(testing.allocator);
    defer sub.detail.deinit(testing.allocator);
    defer sub.model.deinit(testing.allocator);
    try sub.name.appendSlice(testing.allocator, "Subagent (Task)");
    try sub.detail.appendSlice(testing.allocator, "Implement tests/scene3d/oracle/capture.py");
    try sub.model.appendSlice(testing.allocator, "GPT-6 Luna");
    try o.drawCommitted(56, &sub, true, " · 94.6s", 0);
    const narrow_sub = plainText(try o.frameBytes(), &plain);
    try testing.expect(std.mem.find(u8, narrow_sub, "Subagent") == null);
    try expectPlain(narrow_sub, "Task");
    try expectPlain(narrow_sub, "Implement tests/scene3d");
    try o.drawCommitted(36, &sub, true, " · 94.6s", 0);
    const tiny_sub = plainText(try o.frameBytes(), &plain);
    try testing.expect(std.mem.find(u8, tiny_sub, "Implement") == null);
    try expectPlain(tiny_sub, "Task");

    // Short panes cap diff lines; cramped panes fold to header only.
    const report = change.Report.parse("write\t7\t0\t1\t0\tsrc/c.zig\t0\t5\t+a\t+b\t+c\t+d\t+e").?;
    o.tty.screen = .{ .cols = 80, .rows = 12 };
    try o.drawChange(80, report, 0, .{}, .{}, 1);
    try testing.expectEqual(@as(usize, 5), o.canvasOf().rows);
    const short_diff = plainText(try o.frameBytes(), &plain);
    try expectPlain(short_diff, "3 + c");
    try expectPlain(short_diff, "… 2 more lines");
    try testing.expect(std.mem.find(u8, short_diff, "4 + d") == null);

    o.tty.screen = .{ .cols = 80, .rows = 8 };
    try o.drawChange(80, report, 0, .{}, .{}, 1);
    try testing.expectEqual(@as(usize, 1), o.canvasOf().rows);
}

test "classified execute row renders initial label, outcome, hover peek, and inline fold" {
    const testing = std.testing;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var o: Output = .{ .mode = .tty, .out = &out.writer, .err = &out.writer, .allocator = testing.allocator };
    defer o.deinit();

    var entry: Activity = .{ .took = 1100, .classify_id = 7, .classify_state = .done };
    defer entry.name.deinit(testing.allocator);
    defer entry.detail.deinit(testing.allocator);
    defer entry.raw_args.deinit(testing.allocator);
    defer entry.raw_output.deinit(testing.allocator);
    defer entry.classification.deinit(testing.allocator);
    defer entry.outcome.deinit(testing.allocator);
    try entry.name.appendSlice(testing.allocator, "Execute");
    try entry.detail.appendSlice(testing.allocator, "m.vfs run PRF7m6xj09 bash -c 'tar czf -' · +2 more");
    try entry.raw_args.appendSlice(testing.allocator, "m.vfs run PRF7m6xj09 bash -c 'tar czf - src/scene3d/f*.zig'\nm.verify integrated zig build scene3d test-scene3d");
    try entry.raw_output.appendSlice(testing.allocator, "... test-scene3d transitive failure\n+- run python3 failure\n[exited with code 1]");
    try entry.classification.appendSlice(testing.allocator, "Sync scene3d sources and run test-scene3d");
    try entry.outcome.appendSlice(testing.allocator, "test-scene3d failed in python3 step");

    var plain: [4096]u8 = undefined;
    // Collapsed with classification + outcome.
    try o.drawCommittedFold(80, &entry, false, "", 0, .{});
    const collapsed = plainText(try o.frameBytes(), &plain);
    try expectPlain(collapsed, "Execute");
    try expectPlain(collapsed, "Sync scene3d sources and run test-scene3d");
    try expectPlain(collapsed, "1.1s");
    try expectPlain(collapsed, "└ test-scene3d failed in python3 step");

    // Hover hint on collapsed row.
    try o.drawCommittedFold(80, &entry, false, "", 0, .{ .hover = true });
    const hovered = plainText(try o.frameBytes(), &plain);
    try expectPlain(hovered, "click to expand");

    // Expanded inline fold shows summary, outcome, script, output, and collapse hint.
    try o.drawCommittedFold(80, &entry, false, "", 0, .{ .open = true });
    const expanded = plainText(try o.frameBytes(), &plain);
    try expectPlain(expanded, "outcome: test-scene3d failed in python3 step");
    try expectPlain(expanded, "summary: m.vfs run PRF7m6xj09");
    try expectPlain(expanded, "script");
    try expectPlain(expanded, "m.verify integrated zig build scene3d test-scene3d");
    try expectPlain(expanded, "output");
    try expectPlain(expanded, "[exited with code 1]");
    try expectPlain(expanded, "show less");

    // Hover peek card at narrow 50 columns.
    const peek_rows = Output.inspectPeekRows(50, 12, &entry, false, false);
    try testing.expect(peek_rows >= 5 and peek_rows <= 9);
    const view = try o.beginFrame(50, peek_rows);
    try Output.drawInspectPeek(view, 50, &entry, false, false);
    const peek = plainText(try o.frameBytes(), &plain);
    try expectPlain(peek, "┌ ✗ Execute");
    try expectPlain(peek, "outcome: test-scene3d failed");
    try expectPlain(peek, "click row to expand inline");
}

test "pumpClassifier updates settled execute entry from headless JSONL loop" {
    const testing = std.testing;
    _ = classifier_mod;
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const mock = [_][]const u8{
        if (comptime platform.is_windows) platform.bash(testing.io) else "/bin/sh",
        "-c",
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *"PHASE: start"*) printf '%s\n' '{"type":"turn","text":"{\"label\":\"Sync scene3d tests\"}"}' ;;
        \\    *"PHASE: end"*) printf '%s\n' '{"type":"turn","text":"{\"label\":\"Sync scene3d tests\",\"outcome\":\"build.zig fmt passed\"}"}' ;;
        \\  esac
        \\done
        ,
    };
    var classifier = classifier_mod.Classifier.init(testing.allocator, testing.io, &env, .{ .enabled = true, .command = &mock });
    defer classifier.deinit();

    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out.writer, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{
        .mode = .tty,
        .out = &out.writer,
        .err = &out.writer,
        .allocator = testing.allocator,
        .composer = &ed,
        .classifier = &classifier,
    };
    defer o.deinit();
    ed.region().anchor = .{ .screen = 24, .span = 4 };
    try o.beginTurn();

    try o.emit(.{ .tool_start = .{
        .id = "t1",
        .name = "execute",
        .arguments = "{\"script\":\"m.verify build-file zig fmt --check build.zig\"}",
        .display = "m.verify build-file zig fmt --check build.zig",
    } });
    try testing.expectEqual(@as(usize, 1), o.tty.active);
    const cid = o.tty.activities.items[0].classify_id;
    try testing.expect(cid != 0);

    // Wait for initial classification while still running.
    var tries: usize = 0;
    while (o.tty.activities.items[0].classification.items.len == 0 and tries < 200) : (tries += 1) {
        try o.pumpClassifier();
        if (o.tty.activities.items[0].classification.items.len == 0) try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    try testing.expectEqualStrings("Sync scene3d tests", o.tty.activities.items[0].classification.items);

    // Finish the tool; end classification arrives into the settled journal entry.
    try o.emit(.{ .tool_end = .{ .id = "t1", .name = "execute", .ok = true, .output = "all clean\n" } });
    try testing.expect(o.tty.journal.entries.items.len >= 1);
    const settled = &o.tty.journal.entries.items[o.tty.journal.entries.items.len - 1];
    try testing.expectEqual(cid, settled.item.activity.entry.classify_id);

    tries = 0;
    while (settled.item.activity.entry.outcome.items.len == 0 and tries < 200) : (tries += 1) {
        try o.pumpClassifier();
        if (settled.item.activity.entry.outcome.items.len == 0) try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    try testing.expectEqualStrings("Sync scene3d tests", settled.item.activity.entry.classification.items);
    try testing.expectEqualStrings("build.zig fmt passed", settled.item.activity.entry.outcome.items);
    try testing.expectEqualStrings("all clean", settled.item.activity.entry.raw_output.items);
    // In interactive mode (o.composer != null, o.tty.region == null), both the
    // settled outcome redraw and the hover peek card must actually render.
    try testing.expect(o.tty.region == null);
    try testing.expect(std.mem.find(u8, out.written(), "build.zig fmt passed") != null);

    // Hover sets hovered_inspect and renders peek card, click toggles inline fold, leave clears peek.
    const before_hover = out.written().len;
    const screen: tui.Size = .{ .cols = 80, .rows = 24 };
    try o.pointer(screen, .{ .above = 1, .visible = 20, .hover_col = 4 });
    try testing.expectEqual(@as(?u64, cid), o.tty.hovered_inspect);
    try testing.expect(settled.item.activity.fold.hover);
    try testing.expect(std.mem.find(u8, out.written()[before_hover..], "click row to expand inline") != null);
    try o.pointer(screen, .{ .above = 1, .visible = 20, .click = true, .click_col = 4 });
    try testing.expect(settled.item.activity.fold.open);
    try o.pointer(screen, .{ .above = null, .visible = 20, .hover_col = null });
    try testing.expectEqual(@as(?u64, null), o.tty.hovered_inspect);
    try testing.expect(!settled.item.activity.fold.hover);
}

test "bash rows from antigravity or muse are inspectable and keep their Bash verb" {
    const testing = std.testing;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out.writer, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{
        .mode = .tty,
        .out = &out.writer,
        .err = &out.writer,
        .allocator = testing.allocator,
        .composer = &ed,
    };
    defer o.deinit();
    ed.region().anchor = .{ .screen = 24, .span = 4 };
    try o.beginTurn();

    try o.emit(.{ .tool_start = .{
        .id = "step-1",
        .name = "bash",
        .arguments = "{\"CommandLine\":\"ls src/agent; git log -n 5\"}",
        .display = "list src/agent · git log",
    } });
    try o.emit(.{ .tool_end = .{
        .id = "step-1",
        .name = "bash",
        .ok = true,
        .output = "agent.zig\n187bf69 Add headless execute classifier loop\n",
    } });
    const settled = &o.tty.journal.entries.items[o.tty.journal.entries.items.len - 1];
    try testing.expect(isInspectable(&settled.item.activity.entry));
    try testing.expectEqualStrings("ls src/agent; git log -n 5", settled.item.activity.entry.raw_args.items);

    var plain: [4096]u8 = undefined;
    try o.drawCommittedFold(60, &settled.item.activity.entry, true, "", 0, .{ .hover = true });
    const hovered = plainText(try o.frameBytes(), &plain);
    try expectPlain(hovered, "Bash");
    try expectPlain(hovered, "click to expand");

    const view = try o.beginFrame(60, 6);
    try Output.drawInspectPeek(view, 60, &settled.item.activity.entry, true, false);
    const peek = plainText(try o.frameBytes(), &plain);
    try expectPlain(peek, "┌ ✓ Bash");
    try expectPlain(peek, "ls src/agent; git log -n 5");
}

test "clicking an inline CAD model pins it, non-CAD image does not" {
    const testing = std.testing;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out.writer, &fds);
    defer freeComposer(&ed, fds);
    ed.chrome = .{ .placeholder = "Ask…", .footer_left = "model", .footer_right = "help", .border_style = .{}, .footer_style = .{}, .placeholder_style = .{} };
    var pic: tui.Picture = .{
        .gpa = testing.allocator,
        .graphics = false,
        .is_cad = true,
        .id = 0,
        .raster = .{ .width = 16, .height = 16, .rgba = try testing.allocator.alloc(u8, 16 * 16 * 4) },
    };
    defer pic.deinit();
    @memset(pic.raster.rgba, 255);
    var o: Output = .{
        .mode = .tty,
        .out = &out.writer,
        .err = &out.writer,
        .allocator = testing.allocator,
        .composer = &ed,
        .pin_io = testing.io,
    };
    defer o.deinit();
    ed.region().anchor = .{ .screen = 24, .span = 4 };
    o.tty.composer_shown = true;

    const screen: tui.Size = .{ .cols = 80, .rows = 24 };
    // Non-CAD image block (empty model_path) must not hover-hint or pin on click.
    var img: tui.Picture = .{
        .gpa = testing.allocator,
        .graphics = false,
        .id = 0,
        .raster = .{ .width = 16, .height = 16, .rgba = try testing.allocator.alloc(u8, 16 * 16 * 4) },
    };
    defer img.deinit();
    @memset(img.raster.rgba, 255);
    try o.record(.{ .block = .{ .block = .{ .x = 0, .picture = &img, .rows = 4, .max_rows = 4 }, .source = "", .top = 0, .gutter = false } });
    try o.pointer(screen, .{ .above = 2, .visible = 20, .hover_col = 4 });
    try testing.expect(!o.tty.hovered_model);
    try o.pointer(screen, .{ .above = 2, .visible = 20, .click = true, .click_col = 4 });
    try testing.expectEqual(@as(?[]const u8, null), o.pin.path);

    // Inline CAD model block (non-empty model_path) shows hover hint and pins on click.
    const model_path = "/tmp/test-inline-model.obj";
    try o.record(.{ .block = .{ .block = .{ .x = 0, .picture = &pic, .model_path = model_path, .rows = 4, .max_rows = 4 }, .source = "", .top = 0, .gutter = false } });
    const before_hover = out.written().len;
    try o.pointer(screen, .{ .above = 2, .visible = 20, .hover_col = 4 });
    try testing.expect(o.tty.hovered_model);
    try testing.expect(std.mem.find(u8, out.written()[before_hover..], "Click 3D model to orbit") != null);
    try o.pointer(screen, .{ .above = 2, .visible = 20, .click = true, .click_col = 4 });
    try testing.expect(o.pin.path != null);
    try testing.expectEqualStrings(model_path, o.pin.path.?);
    try o.pointer(screen, .{ .above = null, .visible = 20, .hover_col = null });
    try testing.expect(!o.tty.hovered_model);
}

test "clicking a file link to a CAD model pins it instead of spawning openLink" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "part.obj", .data = "v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n" });
    const abs_path = try tmp.dir.realPathFileAlloc(testing.io, "part.obj", testing.allocator);
    defer testing.allocator.free(abs_path);
    const abs_url = if (comptime platform.is_windows) try std.mem.replaceOwned(u8, testing.allocator, abs_path, "\\", "/") else abs_path;
    defer if (comptime platform.is_windows) testing.allocator.free(abs_url);
    const file_url = try std.fmt.allocPrint(testing.allocator, "{s}{s}", .{ if (comptime platform.is_windows) "file:///" else "file://", abs_url });
    defer testing.allocator.free(file_url);

    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out.writer, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{
        .mode = .tty,
        .out = &out.writer,
        .err = &out.writer,
        .allocator = testing.allocator,
        .composer = &ed,
        .pin_io = testing.io,
    };
    defer o.deinit();
    ed.region().anchor = .{ .screen = 24, .span = 4 };
    const spans = [_]tui.Span{.{ .text = "part.obj", .style = .{ .link_url = file_url, .underline = true } }};
    try o.record(.{ .block = .{ .block = .{ .x = 0, .rows = 1, .spans = &spans }, .source = "", .top = 0, .gutter = false } });
    const entry = &o.tty.journal.entries.items[0];
    try o.drawItem(60, entry.item);
    const frame = o.canvasOf();
    var at_col: ?usize = null;
    for (frame.cells.items, 0..) |cell, idx| {
        if (std.mem.eql(u8, cell.style.link_url, file_url)) {
            at_col = idx % frame.cols;
            break;
        }
    }
    try testing.expect(at_col != null);
    try testing.expect(try o.linkHit(entry, 60, frame.rows, 0, 0, .{ .above = frame.rows, .visible = 20, .click = true, .click_col = at_col.? }));
    try testing.expect(o.pin.path != null);
    try testing.expectEqualStrings(if (comptime platform.is_windows) abs_url else abs_path, o.pin.path.?);
}

test "showLive repaints the transcript when a tall recalled prompt shrinks" {
    const testing = std.testing;
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out.writer, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{ .mode = .tty, .out = &out.writer, .err = &out.writer, .allocator = testing.allocator, .composer = &ed };
    defer o.deinit();
    ed.transcript = o.transcript();
    const screen: tui.Size = .{ .cols = 50, .rows = 24 };
    o.tty.screen_override = screen;
    o.tty.screen = screen;
    o.tty.composer_shown = true;
    o.tty.started = 1;
    ed.region().anchorAt(screen.rows, 5);
    for (0..20) |i| {
        var line_buf: [32]u8 = undefined;
        const line = try std.fmt.bufPrint(&line_buf, "history-{d}", .{i});
        try o.recordSpans(&.{.{ .text = line }}, .words);
    }
    var items: [max_todos]TodoItem = undefined;
    for (0..4) |i| {
        const text = "Implement in parallel";
        items[i] = .{ .len = text.len };
        @memcpy(items[i].buf[0..text.len], text);
    }
    o.tty.todo.load(items, 4);

    // Expand the draft to fill the narrow screen (simulating Up to a huge prompt).
    for (0..30) |_| try ed.text.appendSlice(testing.allocator, "line\n");
    ed.cursor = ed.text.items.len;
    try o.showLive();
    try testing.expect(ed.region().displaced >= 8);

    // Shrink back down (simulating Down to the empty draft): showLive must
    // repaint the transcript instead of leaving a tall blank gap above Tasks,
    // and narrow composePage must only reserve the compact task line.
    out.writer.end = 0;
    ed.text.clearRetainingCapacity();
    ed.cursor = 0;
    try o.showLive();
    try testing.expectEqual(@as(usize, 0), ed.region().displaced);
    try testing.expect(std.mem.find(u8, out.written(), "history-19") != null);
    try testing.expect(ed.region().padding(5) <= 2);
}

test "a classified shell call reads as its class and one outcome line" {
    const testing = std.testing;
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const mock = [_][]const u8{
        if (comptime platform.is_windows) platform.bash(testing.io) else "/bin/sh",
        "-c",
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *"PHASE: start"*) printf '%s\n' '{"type":"turn","text":"{\"label\":\"Running docs build check\"}"}' ;;
        \\    *"PHASE: end"*) printf '%s\n' '{"type":"turn","text":"{\"label\":\"Running docs build check\",\"outcome\":\"Docs build check passed with exit 0\"}"}' ;;
        \\  esac
        \\done
        ,
    };
    var classifier = classifier_mod.Classifier.init(testing.allocator, testing.io, &env, .{ .enabled = true, .command = &mock });
    defer classifier.deinit();

    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var fds: [2]posix.fd_t = undefined;
    var ed = testComposer(&out.writer, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{
        .mode = .tty,
        .out = &out.writer,
        .err = &out.writer,
        .allocator = testing.allocator,
        .composer = &ed,
        .classifier = &classifier,
    };
    defer o.deinit();
    ed.region().anchor = .{ .screen = 24, .span = 4 };
    try o.beginTurn();

    try o.emit(.{ .tool_start = .{
        .id = "t1",
        .name = "execute",
        .arguments = "{\"script\":\"zig build docs\"}",
        .display = "zig build docs",
    } });
    var tries: usize = 0;
    while (o.tty.activities.items[0].classification.items.len == 0 and tries < 1000) : (tries += 1) {
        try o.pumpClassifier();
        if (o.tty.activities.items[0].classification.items.len == 0) try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    try testing.expectEqualStrings("Running docs build check", o.tty.activities.items[0].classification.items);

    // A shell call that printed output takes the classified row rather than
    // the shell row, so the label and its outcome are what the person reads.
    try o.emit(.{ .tool_end = .{ .id = "t1", .name = "execute", .ok = true, .output = "docs ok\n", .shell = "zig build docs" } });
    const at = o.tty.journal.entries.items.len - 1;
    try testing.expect(o.tty.journal.entries.items[at].item == .activity);
    tries = 0;
    while (o.tty.journal.entries.items[at].item.activity.entry.outcome.items.len == 0 and tries < 1000) : (tries += 1) {
        try o.pumpClassifier();
        const entry = &o.tty.journal.entries.items[at].item.activity.entry;
        if (entry.outcome.items.len == 0) try testing.io.sleep(.fromMilliseconds(10), .awake);
    }

    var plain: [4096]u8 = undefined;
    const row = plainText(try o.itemBytes(60, o.tty.journal.entries.items[at].item), &plain);
    try expectPlain(row, "✓ Execute");
    try expectPlain(row, "Running docs build check");
    try expectPlain(row, "└ Docs build check passed with exit 0");
    try testing.expect(std.mem.find(u8, row, "│") == null);
    try testing.expect(std.mem.find(u8, row, "docs ok") == null);
}
