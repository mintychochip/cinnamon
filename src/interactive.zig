//! Interactive mcode session: local commands and agent turns.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tui = @import("tui");
const Writer = std.Io.Writer;
const interrupt = @import("interrupt.zig");
const Agent = @import("agent.zig").Agent;
const Settings = @import("settings.zig").Settings;
const SettingsOverlay = @import("settings_overlay.zig").Overlay;
const usage = @import("usage.zig");

const prompt: tui.Prompt = .{ .text = "› ", .style = .{ .fg = .green, .bold = true } };
const cyan: tui.Style = .{ .fg = .cyan };
const dim: tui.Style = .{ .dim = true };

const Command = enum { new, clear, model, usage, settings, help, exit };
const commands = [_]struct { action: Command, description: []const u8 }{
    .{ .action = .new, .description = "Start a fresh conversation" },
    .{ .action = .clear, .description = "Clear screen, keep context" },
    .{ .action = .model, .description = "Show provider and model" },
    .{ .action = .usage, .description = "Show recorded token usage" },
    .{ .action = .settings, .description = "Log in to providers and choose a model" },
    .{ .action = .help, .description = "List commands" },
    .{ .action = .exit, .description = "Exit mcode (also /quit)" },
};

const choices = blk: {
    var items: [(commands.len + 1) * 2]tui.Choice = undefined;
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
    }

    /// Just the name: the prompt footer carries the model and shortcuts,
    /// and repeating them here made both places look like debug metadata.
    fn banner(p: *Printer) !void {
        try p.commit(&.{.{ .text = "◆ mcode\n\n", .style = .{ .fg = .cyan, .bold = true } }}, .none);
        try p.w.flush();
    }
};

const CommandInput = union(enum) { known: Command, unknown: []const u8 };

/// Reserve command-shaped names on a single line, including typos, so an
/// unknown command doesn't cost a model turn. Paths with another slash or
/// an extension and pasted blocks containing commands are still prompts.
fn command(text: []const u8) ?CommandInput {
    const rest = if (std.mem.startsWith(u8, text, "./"))
        text[2..]
    else if (std.mem.startsWith(u8, text, "/"))
        text[1..]
    else
        return null;
    if (std.mem.findScalar(u8, rest, '\n') != null) return null;
    const name = rest[0 .. std.mem.findAny(u8, rest, " \t") orelse rest.len];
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

pub fn run(gpa: Allocator, agent: *Agent, w: *Writer, model: []const u8, first: []const u8, saved: *Settings, usage_path: ?[]const u8) !void {
    var ed = try tui.Editor.init(gpa, w, prompt);
    // The overlay lives in the editor, so it opens from the same input
    // poll that runs during a turn. Work behind it never waits.
    var settings: SettingsOverlay = .{ .gpa = gpa, .saved = saved };
    defer settings.deinit();
    ed.modal = settings.modal();
    ed.setChoices(&choices);
    ed.chrome = .{
        .placeholder = "Ask mcode…",
        .border_style = .{ .fg = .cyan, .dim = true },
        .footer_left = model,
        .footer_right = "/help · double Ctrl-C exits",
        .max_cols = max_cols,
    };
    interrupt.editor = &ed;
    agent.out.composer = &ed;
    interrupt.idle.store(true, .seq_cst);
    defer {
        agent.out.composer = null;
        ed.deinit();
        interrupt.editor = null;
        interrupt.idle.store(false, .seq_cst);
    }
    var printer: Printer = .{ .ed = &ed, .w = w, .canvas = tui.Canvas.init(gpa) };
    defer printer.canvas.deinit();
    try ed.beginOutput();
    try ed.clearScreen();
    try printer.banner();

    if (first.len > 0) try turn(agent, &ed, first);
    while (true) {
        // A Ctrl-C in a turn's tail may cancel nothing; it still counts.
        if (interrupt.requested()) {
            interrupt.reset();
            ed.noteCtrlC();
        }
        const line = try ed.readLine() orelse return;
        const text = std.mem.trim(u8, line, " \t\n");
        if (text.len == 0) continue;
        if (command(text)) |input| {
            var cleared = false;
            if (input == .unknown) {
                try printer.commit(&.{
                    .{ .text = "  " },
                    .{ .text = "✗", .style = .{ .fg = .red } },
                    .{ .text = " Unknown command: " },
                    .{ .text = input.unknown },
                }, .none);
                try printer.commit(&.{.{ .text = "    Type /help to list commands.", .style = dim }}, .words);
            } else if (input.known == .settings) {
                // The editor normally claims this at Enter, before it can
                // reach scrollback. This keeps any other route an overlay.
                try settings.openText(text);
                cleared = true;
            } else if (std.mem.findAny(u8, text, " \t") != null) {
                try printer.commit(&.{ .{ .text = "  Usage: /" }, .{ .text = @tagName(input.known) } }, .none);
            } else switch (input.known) {
                .settings => unreachable,
                .new => {
                    agent.newConversation();
                    try ed.clearScreen();
                    try printer.banner();
                    cleared = true;
                },
                .clear => {
                    try ed.clearScreen();
                    cleared = true;
                },
                .model => try printer.commit(&.{ .{ .text = "  " }, .{ .text = model } }, .none),
                .usage => if (usage_path) |path| {
                    // Captured, then wrapped as one canvas: the report
                    // shapes itself to the width, but its error lines and
                    // paths don't, and the anchor needs the row count.
                    var arena: std.heap.ArenaAllocator = .init(gpa);
                    defer arena.deinit();
                    const size = try ed.syncedScreen();
                    var captured: Writer.Allocating = .init(gpa);
                    defer captured.deinit();
                    _ = try usage.run(gpa, arena.allocator(), agent.io, &captured.writer, &captured.writer, path, .{ .transcript = @min(max_cols, size.usable()) });
                    try printer.commit(&.{.{ .text = captured.written() }}, .words);
                } else try printer.commit(&.{.{ .text = "  No state directory; set HOME or an absolute XDG_STATE_HOME." }}, .words),
                .help => {
                    var names: [commands.len][16]u8 = undefined;
                    var spans: [2 + commands.len * 2 + 1]tui.Span = undefined;
                    spans[0] = .{ .text = "\n" };
                    spans[1] = .{ .text = "  Commands\n", .style = .{ .fg = .cyan, .bold = true } };
                    for (choices[0..commands.len], 0..) |item, i| {
                        spans[2 + i * 2] = .{ .text = std.fmt.bufPrint(&names[i], "{s}  {s:<11}", .{ if (i > 0) "\n" else "", item.text }) catch unreachable, .style = cyan };
                        spans[3 + i * 2] = .{ .text = item.description };
                    }
                    spans[spans.len - 1] = .{ .text = "\n\n  /settings opens over the composer, even while mcode works; Esc closes it.\n  Alt-Enter adds a line.\n  Double Ctrl-C exits.\n  You can also use ./, as in ./new", .style = dim };
                    try printer.commit(&spans, .words);
                },
                .exit => return,
            }
            if (!cleared) try ed.blankLine();
            try w.flush();
            continue;
        }
        try ed.remember(line);
        try ed.blankLine();
        try turn(agent, &ed, line);
    }
}

fn steerable(text: []const u8) bool {
    return command(text) == null;
}

fn turn(agent: *Agent, ed: *tui.Editor, text: []const u8) !void {
    interrupt.reset();
    interrupt.idle.store(false, .seq_cst);
    defer interrupt.idle.store(true, .seq_cst);
    defer agent.out.finishTurn() catch {};
    try ed.beginOutput();
    ed.accept = steerable;
    defer ed.accept = null;
    try agent.out.beginTurn();
    agent.run(text) catch |err| {
        ed.accept = null;
        switch (err) {
            error.Interrupted => try agent.out.emit(.{ .notice = "interrupted" }),
            error.Provider => try agent.out.emit(.{ .@"error" = agent.provider.message }),
            else => |e| return e,
        }
        if (ed.pending.items.len > 0) {
            ed.pending.clearRetainingCapacity();
            try agent.out.emit(.{ .notice = "Queued guidance not sent. Press Up to recall it." });
        }
    };
}

test "slash commands reserve command-shaped single-line names" {
    const testing = std.testing;
    try testing.expectEqual(Command.new, command("/new").?.known);
    try testing.expectEqual(Command.new, command("./new").?.known);
    try testing.expectEqual(Command.clear, command("/clear").?.known);
    try testing.expectEqual(Command.model, command("./model").?.known);
    try testing.expectEqual(Command.usage, command("/usage").?.known);
    try testing.expectEqual(Command.usage, command("./usage --json").?.known);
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
