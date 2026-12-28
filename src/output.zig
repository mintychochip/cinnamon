const std = @import("std");
const json = @import("json.zig");
const linux = std.os.linux;
const tui = @import("tui");
const Writer = std.Io.Writer;

pub const Event = union(enum) {
    text: []const u8,
    reasoning: []const u8,
    tool_start: struct { id: []const u8, name: []const u8, arguments: []const u8, display: []const u8, diagram: []const u8 = "" },
    tool_end: struct { id: []const u8, name: []const u8, ok: bool, output: []const u8 },
    agent_start: struct { id: []const u8 = "", depth: u8, label: []const u8 },
    agent_end: struct { id: []const u8 = "", depth: u8, ok: bool, elapsed_ms: u64, label: []const u8 },
    usage: struct { model: []const u8, input: ?u64 = null, output: ?u64 = null, total: ?u64 = null },
    notice: []const u8,
    @"error": []const u8,
    /// The agent finished a prompt.
    done,
};

pub const Output = struct {
    mode: Mode,
    out: *Writer,
    err: *Writer,
    allocator: std.mem.Allocator,
    /// A subagent's latest assistant text. A tool call clears it, so only
    /// the final answer reaches the parent's context.
    answer: std.ArrayList(u8) = .empty,
    at_line_start: bool = true,
    /// The prompt editor, when a turn should keep its composer under the
    /// live rows. Interactive sets it; headless modes never see one.
    composer: ?*tui.Editor = null,
    /// HTTP status of a provider error when known; emitted on JSON error events.
    provider_status: ?u16 = null,
    /// Lazily allocated transcript state; headless modes never touch it.
    tty: Tty = .{},

    pub const Mode = enum { text, json, tty, agent };

    pub fn emit(o: *Output, event: Event) Writer.Error!void {
        switch (o.mode) {
            .text => try o.emitText(event),
            .json => try emitJson(o.out, event, o.provider_status),
            .tty => try o.emitTty(event),
            .agent => try o.emitAgent(event),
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
        if (o.mode == .tty) {
            o.emit(.{ .notice = text }) catch {};
        } else {
            o.err.print("mcode: {s}\n", .{text}) catch {};
            o.err.flush() catch {};
        }
    }

    pub fn deinit(o: *Output) void {
        o.answer.deinit(o.allocator);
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
                try o.err.print("[{s}] ", .{t.name});
                try printable(o.err, firstLine(t.display, 160));
                try o.err.writeByte('\n');
            },
            .tool_end => |t| if (!t.ok) {
                try o.err.print("[{s} failed] ", .{t.name});
                try printable(o.err, failureLine(t.output, 200));
                try o.err.writeByte('\n');
            },
            .agent_start => |t| {
                try o.endLine();
                try indent(o.err, t.depth);
                try o.err.writeAll("[subagent] ");
                try printable(o.err, firstLine(t.label, 100));
                try o.err.writeByte('\n');
            },
            .agent_end => |t| {
                try o.endLine();
                try indent(o.err, t.depth);
                try o.err.print("[subagent {s} ", .{if (t.ok) "done" else "failed"});
                try duration(o.err, t.elapsed_ms);
                try o.err.writeAll("] ");
                try printable(o.err, firstLine(t.label, 100));
                try o.err.writeByte('\n');
            },
            .notice => |m| {
                try o.endLine();
                try o.err.print("mcode: {s}\n", .{m});
            },
            .@"error" => |m| {
                try o.endLine();
                try o.err.writeAll("mcode: ");
                try printable(o.err, m);
                try o.err.writeByte('\n');
            },
            .done => try o.endLine(),
        }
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
                forward("tool\t{d}\t{s}\n", .{ linux.getpid(), firstLine(t.display, 512) });
            },
            .tool_end => forward("tool\t{d}\t\n", .{linux.getpid()}),
            .agent_start => |t| forward("start\t{d}\t{d}\t{s}\n", .{ linux.getpid(), t.depth, firstLine(std.mem.trim(u8, t.label, " \t\r\n"), 512) }),
            .agent_end => |t| forward("end\t{d}\t{d}\t{d}\n", .{ linux.getpid(), @intFromBool(t.ok), t.elapsed_ms }),
            .notice => |m| o.answer.print(o.allocator, "\n[{s}]", .{m}) catch return error.WriteFailed,
            .@"error" => |m| {
                try o.err.writeAll("mcode: ");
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
        var buf: [1024]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, fmt, args) catch return;
        _ = linux.write(3, line.ptr, line.len);
    }

    pub fn childProgress(ctx: *anyopaque, line: []const u8) Writer.Error!void {
        const o: *Output = @ptrCast(@alignCast(ctx));
        if (o.mode == .agent) return forward("{s}\n", .{line});
        var fields = std.mem.splitScalar(u8, line, '\t');
        const kind = fields.first();
        const id = fields.next() orelse return;
        _ = std.fmt.parseInt(u32, id, 10) catch return;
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

    /// A designed transcript, not a log. Replies sit under a cyan ● at a
    /// 104-column measure with breathing room before activity, and one diffed
    /// Region holds whatever is still live: the
    /// unterminated source line of a stream, or the running tools, with the
    /// composer under them for the whole turn. Finished lines commit
    /// through the Canvas into scrollback, which is also what keeps hostile
    /// model bytes from ever reaching the terminal as instructions. JSON
    /// and headless modes above still carry the full events.
    ///
    /// Between events, socket and child waits can also refresh the draft.
    fn emitTty(o: *Output, event: Event) Writer.Error!void {
        if (event == .done) return o.finishTurn();
        try o.prepare();
        switch (event) {
            .text => |raw| {
                o.tty.phase = if (o.tty.request != null) .writing else null;
                try o.ttyText(raw);
            },
            .reasoning => |t| if (t.len > 0 and o.tty.active == 0 and o.tty.phase != .thinking) {
                try o.flushPendingEnding(false);
                o.tty.phase = .thinking;
            },
            .usage => {},
            .tool_start => |t| {
                o.tty.phase = null;
                try o.flushPending();
                const repeated = t.id.len > 0 and o.findActivity(.tool, t.id) != null;
                if (!repeated and t.diagram.len != 0) {
                    const cols = o.transcriptCols();
                    if (o.markdownOf().mermaidBlock(contentCols(cols), t.diagram) catch return error.WriteFailed) |block| {
                        var placed = block;
                        placed.blank_before = o.tty.last == .text;
                        try o.commitBlock(cols, placed);
                    }
                }
                o.endTextBlock();
                o.armActivityBlank();
                // A repeated start for one id refreshes its row instead of
                // stacking a second copy of the same call.
                const entry = if (t.id.len > 0) o.findActivity(.tool, t.id) orelse try o.addActivity() else try o.addActivity();
                try o.fillActivity(entry, .tool, 2, 0, t.id, if (t.name.len == 0) "tool" else t.name, t.display);
                try o.renderActivities();
            },
            .tool_end => |t| try o.toolEnd(t.id, t.name, t.ok, t.output),
            .agent_start => |t| {
                try o.flushPending();
                o.endTextBlock();
                o.armActivityBlank();
                const entry = try o.addActivity();
                try o.fillActivity(entry, .agent, 2 + @as(usize, t.depth) * 2, t.depth, t.id, "subagent", t.label);
                try o.renderActivities();
            },
            .agent_end => |t| try o.agentEnd(t.id, t.depth, t.ok, t.elapsed_ms, t.label),
            .notice => |m| try o.message(m, .{ .glyph = "!", .style = .{ .fg = .yellow, .bold = true } }),
            .@"error" => |m| try o.message(m, .{ .glyph = "✗", .style = .{ .fg = .red, .bold = true } }),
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
        try o.prepare();
        try o.showLive();
        try o.out.flush();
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
        o.tty.phase = null;
        o.tty.request = null;
        o.tty.started = null;
        try o.prepare();
        try o.flushPending();
        o.dropLive();
        o.tty.active = 0;
        o.tty.activity_blank = false;
        if (o.tty.last != .none) {
            // The blank the region was lending the composer becomes
            // scrollback's, in the same flush that puts the composer back
            // under it. `readLine` then owns a region holding the prompt
            // alone, exactly as if it had drawn it fresh.
            try o.regionOf().erase(o.out);
            try o.out.writeByte('\n');
            o.regionOf().advance(1);
            o.tty.presented = null;
        }
        o.tty.last = .none;
        o.endTextBlock();
        try o.showLive();
    }

    pub fn beginRequest(o: *Output) Writer.Error!void {
        // Don't prepare here: polling stdin would surface typeahead and
        // Ctrl-C before the provider has even opened the socket.
        o.tty.now = tui.session.milliseconds();
        o.tty.phase = .waiting;
        o.tty.request = .{ .start = o.tty.now };
        try o.showLive();
    }

    /// Usage is cumulative, not a token per SSE event. Freeze the sample
    /// at receipt so a following shell wait doesn't depress the rate.
    pub fn modelProgress(o: *Output, preparing: bool, tokens: ?u64) Writer.Error!void {
        const request = &o.tty.request.?;
        const changed = tokens != null and tokens.? != request.tokens;
        if (!changed and (!preparing or o.tty.phase == .preparing)) return;
        try o.prepare();
        if (preparing) o.tty.phase = .preparing;
        if (changed) {
            request.tokens = tokens.?;
            request.elapsed = o.tty.now - request.start;
        }
        try o.showLive();
    }

    /// Reserve the last poll slot for the composer. A local command or
    /// EOF stops watching stdin until readLine can handle it.
    pub fn poll(o: *Output, fds: []std.posix.pollfd, timeout_ms: i32) !void {
        const ed = o.composer.?;
        const input = &fds[fds.len - 1];
        input.* = .{ .fd = if (ed.queued == null) ed.input_fd else -1, .events = std.posix.POLL.IN, .revents = 0 };
        // Bound the existing wait, never the tool deadline. Check the
        // clock even on readable fds: a noisy child may never time out.
        const next = o.tty.nextFrame();
        const left: i32 = @intCast(@max(0, next - tui.session.milliseconds()));
        _ = try std.posix.poll(fds, if (timeout_ms < 0) left else @min(left, timeout_ms));
        if (input.revents != 0 or tui.session.milliseconds() >= next) {
            const cols = o.transcriptCols();
            try o.prepare();
            if (o.tty.active > 0) try o.renderActivities() else if (cols != o.transcriptCols() and o.tty.pending.items.len > 0) try o.renderPartial();
            try o.showLive();
        }
    }

    /// Commit guidance only between model replies, never in the middle
    /// of a Markdown line or a tool group. Consume before polling again.
    pub fn takeSteering(o: *Output) Writer.Error![]const []const u8 {
        const ed = o.composer orelse return &.{};
        try o.prepare();
        const lines = ed.pending.items;
        if (lines.len == 0) return &.{};
        for (lines) |line| try o.message(line, .{ .glyph = "›", .style = ed.prompt.style });
        ed.pending.items.len = 0;
        try o.showLive();
        try o.out.flush();
        return lines;
    }

    /// The size this event works at, whatever typeahead is waiting, and a
    /// clean screen when the terminal moved under the region. Reflowed
    /// rows aren't reachable by counting, and the region may be as tall as
    /// the screen, so a size change that reaches the frame clears here
    /// exactly as the editor clears on a resize at the prompt. A width
    /// change past the 104-column measure reflows nothing and clears
    /// nothing.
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
        // otherwise pad the next region for the old screen. Width keeps
        // the lenient policy above: past the measure it reflows nothing.
        const stale = if (region.anchor) |a| a.screen != @max(1, o.tty.screen.rows) else false;
        const dirty = if (o.composer) |ed| ed.screen_dirty else false;
        if (!moved and !dirty and !stale) return;
        if (o.composer) |ed| {
            ed.clearScreenAt(o.tty.screen) catch return error.WriteFailed;
        } else {
            try region.erase(o.out);
            try o.out.writeAll("\x1b[H\x1b[2J");
            region.reset();
            region.anchorAt(o.tty.screen.rows, o.tty.screen.rows);
        }
        o.tty.presented = null;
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
        return @min(104, o.tty.screen.usable());
    }

    fn beginFrame(o: *Output, cols: usize, rows: usize) Writer.Error!tui.View {
        return o.canvasOf().begin(.{ .cols = cols, .rows = rows }) catch error.WriteFailed;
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
        const height = @max(1, o.tty.screen.rows);
        const region = o.regionOf();
        const ed = if (o.tty.composer_shown) o.composer else null;
        var text_buf: [512]u8 = undefined;
        var metrics_buf: [80]u8 = undefined;
        // Without a composer the activity rows already are the indicator.
        const work = if (ed != null or o.tty.phase != null) o.status(&text_buf, &metrics_buf, o.transcriptCols()) else null;
        if (ed == null and o.tty.live_rows == 0 and work == null) {
            try region.erase(o.out);
            o.tty.presented = null;
            return;
        }
        // The composer reserves first, short one row for the live tail, so
        // a stream can't squeeze the frame off a screen that can hold it.
        // The phase rides in its footer at no height; a modal or the plain
        // prompt has no footer, so it falls back to a live row, recomposing
        // a row shorter when the draft alone filled the screen.
        var fallback: usize = @intFromBool(ed == null and work != null);
        const draft = if (ed) |e| draft: {
            const chrome = e.chrome;
            defer e.chrome = chrome;
            e.status = work;
            defer e.status = null;
            if (e.accept != null) if (e.chrome) |*c| {
                c.footer_right = if (e.pending.items.len > 0 or e.queued != null) "Queued · Ctrl-C cancels" else "Enter steers · Ctrl-C cancels";
            };
            var d = e.composeDraft(.{ .cols = o.tty.screen.cols, .rows = @max(1, height - @min(o.tty.live_rows, 1)) }) catch return error.WriteFailed;
            if (work != null and !d.status_shown) {
                fallback = 1;
                if (d.rows >= height and height > 1)
                    d = e.composeDraft(.{ .cols = o.tty.screen.cols, .rows = height - 1 }) catch return error.WriteFailed;
            }
            break :draft d;
        } else null;
        const live_rows = o.tty.live_rows + fallback;
        var room = height - if (draft) |d| d.rows else 0;
        // One blank before the composer once the turn has said anything,
        // live or committed, unless it would hide a live row. The frame
        // separates well enough when the screen gets that tight.
        const blank: usize = @intFromBool(draft != null and (live_rows > 0 or o.tty.last != .none) and room > live_rows);
        room -= blank;
        const shown = @min(live_rows, room);
        const pad = if (draft) |d| region.padding(shown + blank + d.rows) else 0;

        const w = region.begin();
        if (shown > 0) {
            const status_row: usize = @min(fallback, shown);
            if (shown > status_row) {
                try w.writeAll(tailRows(o.tty.live_frame.?.written(), o.tty.live_rows, shown - status_row));
                if (status_row > 0) try w.writeByte('\n');
            }
            if (status_row > 0) {
                const cols = o.transcriptCols();
                const view = try o.beginFrame(cols, 1);
                const x = @min(2, cols -| 1);
                const s = work.?;
                const reserved = if (s.metrics.len > 0) tui.textWidth(s.metrics) + 2 else 0;
                const used = tui.drawPreview(view.sub(x, 0, cols -| x -| reserved, 1), s.text, .{ .fg = .cyan }) catch return error.WriteFailed;
                if (s.metrics.len > 0) _ = view.text(x + used + 2, 0, s.metrics, dim_style) catch return error.WriteFailed;
                try o.canvasOf().write(w);
            }
        }
        // Separators in one place: blank and padding rows, plus the break
        // after the live rows when a draft follows them.
        if (draft != null) for (0..blank + pad + @intFromBool(shown > 0)) |_| try w.writeByte('\n');
        const cursor: tui.Position = if (draft) |d| cursor: {
            ed.?.writeDraft(w) catch return error.WriteFailed;
            break :cursor .{ .row = shown + blank + pad + d.cursor.row, .col = d.cursor.col };
        } else .{ .row = shown - 1, .col = lastRowCols(w.buffered()) };
        region.present(o.out, cursor) catch return error.WriteFailed;
        o.tty.presented = .{ .cols = o.transcriptCols(), .rows = o.tty.screen.rows };
    }

    /// Commit the composed frame to scrollback. Erasing the live rows and
    /// the composer, writing the final rows, and whatever `showLive` puts
    /// back under them land in the same flush, so a finished line settles
    /// in place rather than flickering, and a chunk of complete lines
    /// still costs one write.
    fn commitFrame(o: *Output) Writer.Error!void {
        try o.regionOf().erase(o.out);
        o.tty.presented = null;
        o.dropLive();
        try o.canvasOf().write(o.out);
        try o.out.writeByte('\n');
        // The canvas stops at the usable width, so nothing wrapped and
        // the row count is exact however tall the commit was.
        o.regionOf().advance(o.canvasOf().rows);
    }

    // -- Assistant text -------------------------------------------------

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
        if (rest.len == 0) return;
        pending.appendSlice(o.allocator, rest) catch return error.WriteFailed;
        try o.renderPartial();
    }

    fn markdownOf(o: *Output) *tui.Markdown {
        if (o.tty.markdown == null) o.tty.markdown = tui.Markdown.init(o.allocator);
        return &o.tty.markdown.?;
    }

    fn renderPartial(o: *Output) Writer.Error!void {
        const cols = o.transcriptCols();
        const block = o.markdownOf().push(contentCols(cols), o.tty.pending.items, true) catch return error.WriteFailed;
        if (block) |b| {
            try o.setLive(try o.drawBlock(cols, b), .text);
        } else if (o.tty.live == .text) o.dropLive();
    }

    fn flushPending(o: *Output) Writer.Error!void {
        return o.flushPendingEnding(true);
    }

    fn flushPendingEnding(o: *Output, ending: bool) Writer.Error!void {
        if (o.tty.pending.items.len > 0) {
            try o.commitTextLine(o.tty.pending.items);
            o.tty.pending.clearRetainingCapacity();
        }
        if (!ending) return;
        if (o.tty.markdown) |*md| {
            const cols = o.transcriptCols();
            if (md.finish(contentCols(cols)) catch return error.WriteFailed) |block| try o.commitBlock(cols, block);
        }
    }

    fn commitTextLine(o: *Output, line: []const u8) Writer.Error!void {
        const cols = o.transcriptCols();
        const block = o.markdownOf().push(contentCols(cols), line, false) catch return error.WriteFailed;
        if (block) |b| {
            try o.commitBlock(cols, b);
        } else if (o.tty.live == .text) o.dropLive();
    }

    fn commitBlock(o: *Output, cols: usize, block: tui.markdown.Block) Writer.Error!void {
        _ = try o.drawBlock(cols, block);
        try o.commitFrame();
        o.tty.last = .text;
        o.tty.gutter = false;
    }

    fn contentCols(cols: usize) usize {
        return @max(1, cols -| 2);
    }

    fn drawBlock(o: *Output, cols: usize, block: tui.markdown.Block) Writer.Error!usize {
        const top: usize = @intFromBool(block.blank_before or (o.tty.gutter and o.tty.last == .activity));
        const view = try o.beginFrame(cols, top + block.rows);
        if (o.tty.gutter and cols > 2) _ = view.text(0, top, "●", .{ .fg = .cyan, .bold = true }) catch return error.WriteFailed;
        const width = contentCols(cols);
        block.draw(view.sub(cols - width, top, width, block.rows)) catch return error.WriteFailed;
        return view.rows;
    }

    // -- Activity -------------------------------------------------------

    /// Elapsed, and the provider's rate when a sample exists and the
    /// width can hold both without crowding out what they describe.
    fn metrics(o: *Output, buf: []u8, cols: usize, start: i64, show_rate: bool) []const u8 {
        if (o.tty.started == null or cols < 32) return "";
        var w = Writer.fixed(buf);
        const seconds = @divTrunc(o.tty.now - start, 1000);
        if (seconds >= 60) w.print("{d}m {d:0>2}s", .{ @divTrunc(seconds, 60), @mod(seconds, 60) }) catch unreachable else w.print("{d}s", .{seconds}) catch unreachable;
        if (show_rate and cols >= 54) if (o.tty.request) |r| {
            if (r.tokens > 0 and r.elapsed > 0) {
                const rate = @as(f64, @floatFromInt(r.tokens)) * 1000 / @as(f64, @floatFromInt(r.elapsed));
                w.print(" · {d:.1} tok/s", .{rate}) catch unreachable;
            }
        };
        return w.buffered();
    }

    /// Leave the action readable before spending cells on timing.
    fn drawMetrics(o: *Output, view: tui.View, row: usize, start: i64, show_rate: bool) Writer.Error!usize {
        var buf: [80]u8 = undefined;
        const text = o.metrics(&buf, view.cols, start, show_rate);
        if (text.len == 0) return view.cols;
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
    fn status(o: *Output, text_buf: []u8, metrics_buf: []u8, cols: usize) ?tui.Status {
        var start = o.tty.requestStart();
        const text = if (o.tty.phase) |phase|
            std.fmt.bufPrint(text_buf, "{s} {s}", .{ o.tty.frame(), phase.label() }) catch unreachable
        else if (o.tty.active > 0) running: {
            const entry = &o.tty.activities.items[o.tty.active - 1];
            start = entry.started;
            const step = std.mem.trim(u8, entry.step.items, " \t\r\n");
            const detail = std.mem.trim(u8, entry.detail.items, " \t\r\n");
            const name = std.mem.trim(u8, entry.name.items, " \t\r\n");
            const what = if (step.len > 0) step else if (detail.len > 0) detail else name;
            var end = @min(what.len, text_buf.len - 16);
            while (end > 0 and end < what.len and what[end] & 0xc0 == 0x80) end -= 1;
            break :running std.fmt.bufPrint(text_buf, "{s} Running {s}", .{ o.tty.frame(), what[0..end] }) catch unreachable;
        } else return null;
        return .{ .text = text, .metrics = o.metrics(metrics_buf, cols, start, true) };
    }

    fn addActivity(o: *Output) Writer.Error!*Activity {
        const t = &o.tty;
        if (t.active == t.activities.items.len) t.activities.append(o.allocator, .{}) catch return error.WriteFailed;
        const entry = &t.activities.items[t.active];
        t.active += 1;
        return entry;
    }

    fn fillActivity(o: *Output, entry: *Activity, kind: Activity.Kind, x: usize, depth: u8, id: []const u8, name: []const u8, detail: []const u8) Writer.Error!void {
        entry.kind = kind;
        entry.indent = x;
        entry.depth = depth;
        entry.started = o.tty.now;
        entry.step.clearRetainingCapacity();
        // Event slices die with the call that produced them, and a tool
        // outlives that call, so its row owns copies in reused buffers.
        try o.setBuffer(&entry.id, id);
        try o.setBuffer(&entry.name, name);
        try o.setBuffer(&entry.detail, detail);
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
        const cols = o.transcriptCols();
        const top: usize = @intFromBool(o.tty.activity_blank);
        const view = try o.beginFrame(cols, top + o.tty.active);
        for (o.tty.activities.items[0..o.tty.active], 0..) |*entry, row| {
            const end = try o.drawMetrics(view, top + row, entry.started, entry.kind == .tool);
            try drawActivity(view, end, top + row, entry, o.tty.frame(), .{ .fg = .cyan }, "", o.tty.started != null);
        }
        try o.setLive(top + o.tty.active, .activity);
    }

    /// Commit one finished row, spending any blank the group was owed.
    /// Whatever commits first carries it, including a subagent that
    /// finishes before its parent tool.
    fn commitActivity(o: *Output, cols: usize, entry: *const Activity, ok: bool, suffix: []const u8) Writer.Error!void {
        const top: usize = @intFromBool(o.tty.activity_blank);
        o.tty.activity_blank = false;
        const view = try o.beginFrame(cols, top + 1);
        try drawActivity(view, cols, top, entry, if (ok) "✓" else "✗", if (ok) .{ .fg = .green } else .{ .fg = .red }, suffix, false);
        try o.commitFrame();
    }

    fn toolEnd(o: *Output, id: []const u8, name: []const u8, ok: bool, output: []const u8) Writer.Error!void {
        try o.flushPending();
        o.endTextBlock();
        o.armActivityBlank();
        // The script owns its child rows. A timeout or signal can kill
        // the entire process group before it can send its final reports.
        while (o.tty.active > 0 and o.tty.activities.items[o.tty.active - 1].kind == .agent) o.tty.active -= 1;
        const trimmed = std.mem.trim(u8, output, " \t\r\n");
        const interrupted = !ok and (std.mem.endsWith(u8, trimmed, "[interrupted by the user]") or
            std.mem.endsWith(u8, trimmed, "[interrupted by the user before it ran]"));
        var at: ?usize = null;
        for (o.tty.activities.items[0..o.tty.active], 0..) |*entry, i| {
            if (entry.kind != .tool) continue;
            if (id.len > 0 and std.mem.eql(u8, entry.id.items, id)) {
                at = i;
                break;
            }
            at = i; // the latest tool, when ids don't settle it
        }
        // The interrupted notice follows immediately and says it better,
        // including for calls that never ran and so never started a row.
        if (interrupted) {
            if (at) |i| _ = o.takeActivity(i);
            return o.renderActivities();
        }
        const entry = if (at) |i| o.takeActivity(i) else spare: {
            if (o.tty.active == o.tty.activities.items.len) o.tty.activities.append(o.allocator, .{}) catch return error.WriteFailed;
            const slot = &o.tty.activities.items[o.tty.active];
            try o.fillActivity(slot, .tool, 2, 0, id, if (name.len == 0) "tool" else name, "");
            break :spare slot;
        };
        const cols = o.transcriptCols();
        try o.commitActivity(cols, entry, ok, "");
        if (!ok) try o.failureTail(cols, entry.indent, trimmed);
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
            try o.fillActivity(slot, .agent, 2 + @as(usize, depth) * 2, depth, "", "subagent", label);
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
    fn failureTail(o: *Output, cols: usize, wanted_indent: usize, trimmed: []const u8) Writer.Error!void {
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
        if (count == 0) return;
        const shown = tail[0..@min(count, tail.len)];
        const rail = @min(wanted_indent, cols / 4) + 2;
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
        if (total == 0) return;
        const view = try o.beginFrame(cols, total);
        var row: usize = 0;
        for (shown, 0..) |line, i| {
            const spans = failureSpans(line, i == 0 and count > shown.len);
            for (0..rows[i]) |r| {
                if (rail < cols) _ = view.text(rail, row + r, "│", .{ .fg = .red, .dim = true }) catch return error.WriteFailed;
            }
            _ = tui.drawSpans(view.sub(x, row, cols - x, rows[i]), spans.slice(), spans.options()) catch return error.WriteFailed;
            if (full[i] > rows[i]) _ = view.text(cols - 1, row + rows[i] - 1, "…", dim_style) catch return error.WriteFailed;
            row += rows[i];
        }
        try o.commitFrame();
    }

    /// Notices and errors wrap at the measure like prose, gutter-aligned
    /// under their marker, without Markdown: a provider's message is
    /// data, and its underscores aren't emphasis.
    fn message(o: *Output, text: []const u8, icon: Icon) Writer.Error!void {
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
            const width = contentCols(cols);
            const rows = tui.measureSpans(width, &.{.{ .text = line }}, .{});
            if (rows == 0) continue;
            const top: usize = @intFromBool(if (first) o.tty.last != .none else blank);
            const view = try o.beginFrame(cols, top + rows);
            if (first and cols > 2) _ = view.text(0, top, icon.glyph, icon.style) catch return error.WriteFailed;
            _ = tui.drawText(view.sub(cols - width, top, width, rows), line, .{}) catch return error.WriteFailed;
            try o.commitFrame();
            first = false;
            blank = false;
        }
        if (first) return;
        o.tty.last = .activity;
        try o.renderActivities();
    }
};

// -- Transcript state ---------------------------------------------------

const dim_style: tui.Style = .{ .dim = true };
const Live = enum { none, text, activity };
const Phase = enum {
    waiting,
    thinking,
    writing,
    preparing,

    fn label(p: Phase) []const u8 {
        return switch (p) {
            .waiting => "Waiting for model",
            .thinking => "thinking…",
            .writing => "Writing response",
            .preparing => "Preparing tool call",
        };
    }
};
const Icon = struct { glyph: []const u8, style: tui.Style };

const Activity = struct {
    const Kind = enum { tool, agent };
    kind: Kind = .tool,
    indent: usize = 2,
    depth: u8 = 0,
    started: i64 = 0,
    step: std.ArrayList(u8) = .empty,
    id: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
    detail: std.ArrayList(u8) = .empty,
};

const Tty = struct {
    started: ?i64 = null,
    now: i64 = 0,
    phase: ?Phase = null,
    request: ?struct { start: i64, tokens: u64 = 0, elapsed: i64 = 0 } = null,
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
    pending: std.ArrayList(u8) = .empty,
    /// Running tools and subagents first, spare buffers after them.
    activities: std.ArrayList(Activity) = .empty,
    active: usize = 0,

    const frame_ms = 120;
    // A three-dot braille arc circling the cell clockwise.
    const frames = [_][]const u8{ "⠋", "⠙", "⠸", "⢰", "⣠", "⣄", "⡆", "⠇" };

    fn frame(t: *const Tty) []const u8 {
        const elapsed = t.now - (t.started orelse t.now);
        return frames[@intCast(@mod(@divTrunc(elapsed, frame_ms), frames.len))];
    }

    fn nextFrame(t: *const Tty) i64 {
        return t.now + frame_ms - @mod(t.now - t.started.?, frame_ms);
    }

    fn requestStart(t: *const Tty) i64 {
        return if (t.request) |r| r.start else t.started orelse t.now;
    }

    fn deinit(t: *Tty, allocator: std.mem.Allocator) void {
        if (t.canvas) |*c| c.deinit();
        if (t.region) |*r| r.deinit();
        if (t.live_frame) |*f| f.deinit();
        t.pending.deinit(allocator);
        if (t.markdown) |*md| md.deinit();
        for (t.activities.items) |*entry| {
            entry.id.deinit(allocator);
            entry.name.deinit(allocator);
            entry.detail.deinit(allocator);
            entry.step.deinit(allocator);
        }
        t.activities.deinit(allocator);
    }
};

/// The prompt frame's measure at the real terminal, for tests deciding
/// whether they can pin line breaks. Output itself measures the size it
/// took for the event.
fn transcriptCols() usize {
    return @min(104, tui.size().usable());
}

/// The last `shown` rows of a newline-separated frame.
fn tailRows(frame: []const u8, rows: usize, shown: usize) []const u8 {
    if (shown >= rows) return frame;
    var skip = rows - shown;
    var i: usize = 0;
    while (skip > 0) : (skip -= 1) i = std.mem.findScalarPos(u8, frame, i, '\n').? + 1;
    return frame[i..];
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

/// One activity row that fits in cells however long or hostile the
/// model's tool name and summary are, with the suffix kept when there's
/// room for it to mean anything.
fn drawActivity(view: tui.View, cols: usize, row: usize, entry: *const Activity, icon: []const u8, style: tui.Style, suffix: []const u8, running: bool) Writer.Error!void {
    const x = @min(entry.indent, cols / 4);
    _ = view.text(x, row, icon, style) catch return error.WriteFailed;
    var cursor = x + 2;
    if (cursor >= cols) return;
    const raw = std.mem.trim(u8, entry.name.items, " \t\r\n");
    const name = if (running and std.mem.eql(u8, raw, "execute")) "Running" else raw;
    // The command is the news and the tool name is furniture, so the
    // emphasis follows the detail.
    cursor += tui.drawPreview(view.sub(cursor, row, @min(16, cols - cursor), 1), name, dim_style) catch return error.WriteFailed;
    const detail = std.mem.trim(u8, entry.detail.items, " \t\r\n");
    if (detail.len > 0 and cols > cursor + 2) {
        cursor += 2;
        const room = cols - cursor;
        const suffix_width = tui.textWidth(suffix);
        if (running and entry.step.items.len > 0 and room >= 24) {
            const width = @min(tui.textWidth(detail), room / 2);
            _ = tui.drawPreview(view.sub(cursor, row, width, 1), detail, .{}) catch return error.WriteFailed;
            _ = view.text(cursor + width, row, " · ", dim_style) catch return error.WriteFailed;
            _ = tui.drawPreview(view.sub(cursor + width + 3, row, room - width - 3, 1), entry.step.items, dim_style) catch return error.WriteFailed;
        } else if (suffix.len > 0 and room > suffix_width + 4) {
            cursor += tui.drawPreview(view.sub(cursor, row, room - suffix_width, 1), detail, .{}) catch return error.WriteFailed;
            _ = view.text(cursor, row, suffix, dim_style) catch return error.WriteFailed;
        } else _ = tui.drawPreview(view.sub(cursor, row, room, 1), detail, .{}) catch return error.WriteFailed;
    } else if (suffix.len > 0 and cursor < cols) {
        _ = view.text(cursor, row, suffix, dim_style) catch return error.WriteFailed;
    }
}

const FailureSpans = struct {
    buf: [2]tui.Span,
    len: usize,
    hanging: usize,

    fn slice(self: *const FailureSpans) []const tui.Span {
        return self.buf[0..self.len];
    }
    fn options(self: *const FailureSpans) tui.TextOptions {
        return .{ .wrap = .words, .hanging = self.hanging };
    }
};

fn failureSpans(line: []const u8, elided: bool) FailureSpans {
    if (!elided) return .{ .buf = .{ .{ .text = line }, .{ .text = "" } }, .len = 1, .hanging = 0 };
    return .{ .buf = .{ .{ .text = "… ", .style = dim_style }, .{ .text = line } }, .len = 2, .hanging = 2 };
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

fn expectPlain(rendered: []const u8, wanted: []const u8) !void {
    if (std.mem.find(u8, rendered, wanted) == null) {
        std.debug.print("missing \"{s}\" in:\n{s}\n", .{ wanted, rendered });
        return error.TestUnexpectedResult;
    }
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
    try expectPlain(rendered, "● Looking.\n");
    try expectPlain(rendered, "  ⠋ execute  ls src …");
    try expectPlain(rendered, "    ⠋ subagent  inspect parser");
    try expectPlain(rendered, "    ✓ subagent  inspect parser · 1.2s\n");
    try expectPlain(rendered, "  ✓ execute  ls src …\n");
    // The reply first appears live, then commits in the same place.
    try expectPlain(rendered, "  ✗ execute  zig build\n    │ … src/a.zig:1: error: nope\n    │ const x = y;\n    │ [exited with code 3]\n\n● Fixed.");
    try testing.expect(std.mem.endsWith(u8, rendered, "● Fixed.\n\n"));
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
    try expectPlain(rendered, "● Working\n");
    try expectPlain(rendered, "  ⠋ execute  zig build");
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, rendered, "✗ execute"));
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, rendered, "[interrupted by"));
    try testing.expect(std.mem.endsWith(u8, rendered, "\n! interrupted\n\n"));
    // The blank owed to the tool left with it; the notice brought one.
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, rendered, "\n\n! interrupted"));

    out = Writer.fixed(&out_buf);
    o.mode = .json;
    try o.emit(.{ .reasoning = "full reasoning" });
    try o.emit(.{ .tool_end = .{ .id = "1", .name = "execute", .ok = true, .output = "full output\n" } });
    try testing.expect(std.mem.find(u8, out.buffered(), "full reasoning") != null);
    try testing.expect(std.mem.find(u8, out.buffered(), "full output") != null);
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
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, out.buffered(), "\x1b]8"));
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, out.buffered(), "\x1b[2J"));
    try testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, out.buffered(), 0x07));
    const rendered = plainText(out.buffered(), &plain_buf);
    // A heading binds to its section however many blanks the model sent
    // after it, while three blanks elsewhere make one paragraph break.
    try expectPlain(rendered, "● Title\n  Some bold and code and docs (https://x.test) and *literal*.\n");
    try expectPlain(rendered, "  Identifiers like plain_snake_case stay literal, o\u{336}l\u{336}d\u{336} doesn't.\n\n  Details\n  ✓ shipped\n  ○ next\n    ◦ nested\n  1. first\n  │ quoted words\n  ──────");
    try expectPlain(rendered, "  │ zig\n  │ const x = 1;\n\n  │ const y = 2;\n  | a | b |\n  |---|---|\n  | 1 | 2 |\n\n  │ indented = true\n");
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
    try expectPlain(rendered, "● Word wrapping should keep every complete word together when a long assistant\n  line reaches the edge of the terminal\n");
    try expectPlain(rendered, "  • an item with enough words that its continuation has to line up under the\n    text rather than the marker itself\n");
    try expectPlain(rendered, "\n✗ The provider refused the request because the configured endpoint did not\n  answer in time\n\n");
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
    try testing.expect(std.mem.startsWith(u8, rendered, "  ⠋ execute  zig build"));
    try expectPlain(rendered, "  ✗ execute  zig build\n    │ src/renderer.zig:123: error: the compiler diagnostic is much longer than\n    │ a narrow terminal can show\n    │ [exited with code 3]\n\n");
    // One blank after narration, then tools stay tight among themselves.
    try expectPlain(rendered, "● Trying again.\n\n  ⠋ execute  one");
    try expectPlain(rendered, "  ✓ execute  one\n  ⠋ execute  two");
    // Wrapped diagnostic and exit status, plus the huge line capped at
    // three rows and its exit status: seven railed rows and no flood.
    try testing.expectEqual(@as(usize, 7), std.mem.count(u8, rendered, "│"));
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
    try expectPlain(rendered, "● partial-done and bold\n  Next");
    try expectPlain(rendered, "  Next\n\n  ⠋ execute  ls");
    try expectPlain(rendered, "  ✓ execute  ls\n");
    // Once committed, an unclosed marker reads literally again.
    try expectPlain(rendered, "\n● tail without newline **unclosed\n\n");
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
    const before = std.mem.find(u8, rendered, "● Before the diagram.").?;
    const diagram = std.mem.find(u8, rendered, "█").?;
    const after = std.mem.find(u8, rendered, "Plain text after it.").?;
    try testing.expect(before < diagram and diagram < after);
    // The unfinished diagram wasn't swallowed; done flushed it as code.
    try expectPlain(rendered, "│ svg\n  │ <svg viewBox=\"0 0 1 1\">");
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
    try testing.expect(std.mem.find(u8, rendered, "compare │").? < std.mem.find(u8, rendered, "execute  zig build test").?);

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
fn testComposer(w: *Writer, fds: *[2]std.posix.fd_t) tui.Editor {
    _ = linux.pipe(fds);
    var ed: tui.Editor = .{
        .gpa = std.testing.allocator,
        .w = w,
        .prompt = .{ .text = "› " },
        .term = .{ .gpa = std.testing.allocator, .w = w, .original = undefined, .options = .{}, .region = .init(std.testing.allocator) },
        .frame = tui.Canvas.init(std.testing.allocator),
        .input_fd = fds[0],
    };
    ed.chrome = .{ .placeholder = "Ask…", .footer_left = "model", .footer_right = "help", .border_style = .{}, .footer_style = .{}, .placeholder_style = .{}, .max_cols = 104 };
    return ed;
}

fn freeComposer(ed: *tui.Editor, fds: [2]std.posix.fd_t) void {
    _ = linux.close(fds[0]);
    _ = linux.close(fds[1]);
    for (ed.history.items) |h| std.testing.allocator.free(h);
    ed.history.deinit(std.testing.allocator);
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

test "silent work names its phase, tasks and current child command" {
    const testing = std.testing;
    var out_buf: [32768]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var fds: [2]std.posix.fd_t = undefined;
    var ed = testComposer(&out, &fds);
    defer freeComposer(&ed, fds);
    var o: Output = .{ .mode = .tty, .out = &out, .err = &err, .allocator = testing.allocator, .composer = &ed };
    defer o.deinit();
    o.tty.screen_override = .{ .cols = 81, .rows = 12 };

    try o.beginTurn();
    try o.beginRequest();
    try expectPlain(liveFrame(&ed), "⠋ Waiting for model");
    // Time, not event count, chooses the next frame.
    o.tty.started = o.tty.now - Tty.frame_ms;
    try o.modelProgress(true, null);
    try expectPlain(liveFrame(&ed), "⠙ Preparing tool call");
    o.tty.request.?.start = o.tty.now - 1000;
    try o.modelProgress(false, 80);
    try expectPlain(liveFrame(&ed), "tok/s");
    try o.emit(.{ .text = "Working" });
    try expectPlain(liveFrame(&ed), "Writing response");
    try o.emit(.{ .tool_start = .{ .id = "1", .name = "execute", .arguments = "{}", .display = "paced NVIDIA experiment" } });
    try expectPlain(liveFrame(&ed), "Running");
    try expectPlain(liveFrame(&ed), "paced NVIDIA experiment");
    try expectPlain(liveFrame(&ed), "tok/s");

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
    for ([_][]const u8{ "Running", "subagent", "Waiting" }) |stale|
        try testing.expectEqual(@as(?usize, null), std.mem.find(u8, liveFrame(&ed), stale));

    try o.beginTurn();
    try o.beginRequest();
    try o.emit(.{ .@"error" = "provider failed" });
    try o.finishTurn();
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, liveFrame(&ed), "Waiting"));
}

test "the composer stays under the whole turn and catches typeahead" {
    const testing = std.testing;
    var out_buf: [16384]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var fds: [2]std.posix.fd_t = undefined;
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
    // The spinner rides in the composer footer, so reasoning alone adds
    // no rows and nothing above the frame moves.
    try testing.expect(std.mem.startsWith(u8, liveFrame(&ed), "╭"));
    try testing.expect(std.mem.find(u8, liveFrame(&ed), "⠋ thinking…").? > std.mem.find(u8, liveFrame(&ed), "╰").?);
    try testing.expectEqual(@as(usize, 4), ed.region().height);
    // Typeahead shows on the next event even when that event changes
    // nothing itself, which is most reasoning chunks.
    const typed: []const u8 = "queued draft";
    _ = linux.write(fds[1], typed.ptr, typed.len);
    try o.emit(.{ .reasoning = "more secret" });
    try expectPlain(liveFrame(&ed), "⠋ thinking…");
    try expectPlain(liveFrame(&ed), "│ › queued draft");
    try testing.expectEqual(tui.Position{ .row = 1, .col = 16 }, ed.region().cursor);

    // Streaming, then a running tool: the live rows change, the composer
    // and its draft don't go anywhere.
    try o.emit(.{ .text = "Working on **it" });
    try testing.expect(std.mem.find(u8, liveFrame(&ed), "Working on").? < std.mem.find(u8, liveFrame(&ed), "\n\n╭").?);
    try expectPlain(liveFrame(&ed), "queued draft");
    try o.emit(.{ .tool_start = .{ .id = "1", .name = "execute", .arguments = "{}", .display = "zig build" } });
    // The finished line committed to scrollback, out of the region.
    try testing.expect(std.mem.find(u8, out.buffered(), "Working on") != null);
    try testing.expect(std.mem.startsWith(u8, liveFrame(&ed), "\n"));
    try testing.expect(std.mem.find(u8, liveFrame(&ed), "zig build").? < std.mem.find(u8, liveFrame(&ed), "\n\n╭").?);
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
    var fds: [2]std.posix.fd_t = undefined;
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

test "the composer holds the bottom through streaming, tools, menu and modal" {
    const testing = std.testing;
    var out_buf: [65536]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var fds: [2]std.posix.fd_t = undefined;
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
    try testing.expect(std.mem.find(u8, lastRow(liveFrame(&ed)), "Waiting for model") != null);
    try testing.expect(std.mem.find(u8, lastRow(liveFrame(&ed)), "Enter steers") != null);

    // Streaming eats padding, not composer's rows; the commit then
    // shrinks the span by exactly what it wrote.
    try o.emit(.{ .text = "Working on it" });
    try testing.expectEqual(@as(usize, 10), ed.region().height);
    try testing.expect(std.mem.find(u8, lastRow(liveFrame(&ed)), "Writing response") != null);
    try o.emit(.{ .text = "\n" });
    try testing.expectEqual(@as(usize, 9), ed.region().anchor.?.span);
    try testing.expectEqual(@as(usize, 9), ed.region().height);

    try o.emit(.{ .tool_start = .{ .id = "1", .name = "execute", .arguments = "{}", .display = "zig build test --summary all" } });
    try testing.expectEqual(@as(usize, 9), ed.region().height);
    try testing.expect(std.mem.find(u8, lastRow(liveFrame(&ed)), "Running zig build") != null);
    try Output.childProgress(&o, "start\t101\t1\tinspect parser");
    try Output.childProgress(&o, "tool\t101\tgrep -rn region src");
    try testing.expectEqual(@as(usize, 9), ed.region().height);
    // The footer names the newest command; the subagent keeps its own
    // spinner, task and command above.
    try testing.expect(std.mem.find(u8, lastRow(liveFrame(&ed)), "Running grep") != null);
    try expectPlain(liveFrame(&ed), "subagent");
    try expectPlain(liveFrame(&ed), "inspect parser");

    // A menu opening and closing doesn't move the bottom row.
    try ed.text.appendSlice(testing.allocator, "/");
    ed.cursor = 1;
    try o.emit(.{ .reasoning = "x" });
    try testing.expectEqual(@as(usize, 9), ed.region().height);
    try expectPlain(liveFrame(&ed), "/help");
    ed.text.clearRetainingCapacity();
    ed.cursor = 0;
    try o.emit(.{ .reasoning = "x" });
    try testing.expectEqual(@as(usize, 9), ed.region().height);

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
    try testing.expect(std.mem.find(u8, lastRow(liveFrame(&ed)), "Running grep") != null);

    // A storage warning commits through the transcript rather than
    // landing on stderr at the composer cursor, so the span shrinks by
    // the blank and notice and the composer stays on the bottom row.
    o.warn("tool trace not saved ({t})", .{error.AccessDenied});
    try testing.expectEqualStrings("", err.buffered());
    try expectPlain(out.buffered(), "tool trace not saved (AccessDenied)");
    try testing.expectEqual(@as(usize, 10), ed.region().anchor.?.span);
    try testing.expectEqual(ed.region().anchor.?.span, ed.region().height);
    try testing.expect(std.mem.find(u8, lastRow(liveFrame(&ed)), "Running grep") != null);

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
        try testing.expectEqualStrings("mcode: usage not saved (AccessDenied)\n", err.buffered());
    }
}

test "a narrow footer keeps the whole metrics and drops shortcuts" {
    const testing = std.testing;
    var out_buf: [32768]u8 = undefined;
    var err_buf: [64]u8 = undefined;
    var out = Writer.fixed(&out_buf);
    var err = Writer.fixed(&err_buf);
    var fds: [2]std.posix.fd_t = undefined;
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
    const footer = lastRow(liveFrame(&ed));
    try testing.expect(std.mem.find(u8, footer, "Running") != null);
    try testing.expect(std.mem.find(u8, footer, "…") != null);
    try testing.expect(std.mem.find(u8, footer, "3s") != null);
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, footer, "Ctrl-C"));
}
