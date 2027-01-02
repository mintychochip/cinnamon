//! Interactive sairen session: local commands and agent turns.

const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const linux = @import("platform").linux;
const tui = @import("tui");

const Agent = @import("../agent/agent.zig").Agent;
const goal_mod = @import("../agent/goal.zig");
const Goal = goal_mod.Goal;
const inbox = @import("../agent/inbox.zig");
const Settings = @import("../config/settings.zig").Settings;
const Job = @import("../config/settings_job.zig").Job;
const interrupt = @import("../core/interrupt.zig");
const usage = @import("../core/usage.zig");
const Auth = @import("../provider/auth.zig").Auth;
const modes = @import("../provider/modes.zig");
const plans = @import("../provider/plans.zig");
const thinking = @import("../provider/thinking.zig");
const sandbox = @import("../tools/sandbox.zig");
const tools = @import("../tools/tools.zig");
const btw_mod = @import("btw.zig");
const celestial = @import("celestial.zig");
const classifier_mod = @import("classifier.zig");
const image = @import("image.zig");
const logos = @import("logos.zig");
const marker_margin = @import("output.zig").marker_margin;
const model_name = @import("model_name.zig");
const notify = @import("notify.zig");
const Project = @import("project.zig").Project;
const reload = @import("reload.zig");
const Review = @import("review.zig").Review;
const secrets = @import("secrets.zig");
const sessions = @import("sessions.zig");
const SettingsOverlay = @import("settings_overlay.zig").Overlay;
const theme = @import("theme.zig");
const Typing = @import("typing.zig");
const undo_mod = @import("undo.zig");

const window_job_ms = 10_000;
const window_wait_ms = 1500; // how long a command holds up for the answer
const window_poll_ms = 10;
const renewal_poll_ms = 100;

const prompt: tui.Prompt = .{ .text = "› ", .style = .{ .fg = .green, .bold = true } };
const command_style: tui.Style = .{ .fg = tui.colors.command };
const dim: tui.Style = .{ .dim = true };

pub const Command = enum { new, @"resume", undo, diff, review, compact, shake, handoff, clear, goal, eval, verify, autoresearch, todo, pin, unpin, modeling, model, mode, wpm, thinking, context, usage, workspace, btw, login, settings, theme, extensions, christmas, pet, reload, help, exit };
const commands = [_]struct { action: Command, description: []const u8 }{
    .{ .action = .new, .description = "Start a fresh conversation" },
    .{ .action = .@"resume", .description = "Reopen a saved conversation" },
    .{ .action = .undo, .description = "Undo the last turn's file changes" },
    .{ .action = .diff, .description = "Show files changed this session" },
    .{ .action = .review, .description = "Read and apply what subagents left in layers" },
    .{ .action = .shake, .description = "Trim old tool output without a model request" },
    .{ .action = .handoff, .description = "Continue in a fresh conversation: /handoff [next task]" },
    .{ .action = .compact, .description = "Summarize older context or choose a method: /compact auto" },
    .{ .action = .clear, .description = "Clear screen, keep context" },
    .{ .action = .goal, .description = "Work until done; --verify checks or --review coverage" },
    .{ .action = .eval, .description = "Show current or last goal checks" },
    .{ .action = .verify, .description = "Check the last task or /verify TEXT without fixing it" },
    .{ .action = .autoresearch, .description = "Improve metrics by experiments" },
    .{ .action = .todo, .description = "Hide or show the task panel" },
    .{ .action = .pin, .description = "Pin CAD, image or video: /pin PATH or stream URL" },
    .{ .action = .modeling, .description = "Live CAD: [view] PATH · tree, select, clips, play, section, diff" },
    .{ .action = .unpin, .description = "Remove the live preview and stop playback" },
    .{ .action = .model, .description = "Pick a model and edit model roles" },
    .{ .action = .wpm, .description = "Reply speed: " ++ Typing.range },
    .{ .action = .mode, .description = "Show or switch inference mode" },
    .{ .action = .thinking, .description = "Show or switch thinking level (Shift-Tab)" },
    .{ .action = .context, .description = "Show what fills the context window" },
    .{ .action = .usage, .description = "Show plan limits" },
    .{ .action = .workspace, .description = "Show live sessions and which need attention" },
    .{ .action = .btw, .description = "Ask a side agent a quick question in a panel" },
    .{ .action = .login, .description = "Sign in to a provider" },
    .{ .action = .settings, .description = "Logins, theme and token stats" },
    .{ .action = .theme, .description = "Pick, switch, build, or vibe up a theme: /theme [id|description]" },
    .{ .action = .extensions, .description = "List loaded plugins, tools, commands and errors" },
    .{ .action = .christmas, .description = "Toggle snowfall and the snowball" },
    .{ .action = .pet, .description = "Show or hide the pixel pet" },
    .{ .action = .reload, .description = "Restart into the build on disk" },
    .{ .action = .help, .description = "List commands" },
    .{ .action = .exit, .description = "Exit cinnamon (also /quit)" },
};

const choices = blk: {
    // ./ aliases still parse, but the dropdown belongs to local paths.
    var items: [commands.len + 1]tui.Choice = undefined;
    for (commands, 0..) |cmd, i| {
        items[i] = .{ .text = "/" ++ @tagName(cmd.action), .description = cmd.description };
    }
    items[commands.len] = .{ .text = "/quit", .description = "Exit cinnamon" };
    break :blk items;
};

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
        // Permanent rows settle the live banner above them first.
        try p.out.commitSplash();
        const size = try p.ed.syncedScreen();
        const cols = size.usable();
        const rows = tui.measureSpans(cols, spans, .{ .wrap = wrap });
        if (rows == 0) return;
        const view = try p.canvas.begin(.{ .cols = cols, .rows = rows });
        _ = try tui.drawSpans(view, spans, .{ .wrap = wrap });
        try p.canvas.write(p.w);
        try p.w.writeByte('\n');
        p.ed.committed(rows);
        try p.out.recordSpans(spans, wrap);
    }
};

/// Names a plugin command can't take.
pub fn reserved(name: []const u8) bool {
    return std.mem.eql(u8, name, "quit") or std.meta.stringToEnum(Command, name) != null;
}

const subcommands = [_]tui.Choice{
    .{ .text = "/autoresearch pause", .description = "Wait for the current turn, then pause" },
    .{ .text = "/autoresearch resume", .description = "Continue the paused autoresearch" },
    .{ .text = "/autoresearch clear", .description = "Drop the active autoresearch" },
    .{ .text = "/goal --verify", .description = "Require a passing m.verify before finishing" },
    .{ .text = "/goal --review", .description = "Require per-requirement checks and review" },
    .{ .text = "/goal pause", .description = "Wait for the current turn, then pause" },
    .{ .text = "/goal resume", .description = "Continue the paused goal" },
    .{ .text = "/goal clear", .description = "Drop the active goal" },
    .{ .text = "/compact auto", .description = "Pick shake, summary or handoff from usage" },
    .{ .text = "/model llm", .description = "Open the LLM model picker" },
    .{ .text = "/model decision", .description = "Pick the decision model" },
    .{ .text = "/model roles", .description = "Open model roles" },
    .{ .text = "/settings themes", .description = "Open the theme picker" },
    .{ .text = "/theme custom", .description = "Switch to your custom theme" },
    .{ .text = "/theme terminal", .description = "Use your terminal's own colours" },
    .{ .text = "/settings roles", .description = "Open model roles" },
    .{ .text = "/settings decision", .description = "Pick the decision model" },
    .{ .text = "/settings compaction", .description = "Open compaction settings" },
    .{ .text = "/settings isolation", .description = "Open subagent isolation settings" },
    .{ .text = "/settings skills", .description = "Open skills settings" },
    .{ .text = "/settings antigravity", .description = "Open Antigravity approval settings" },
    .{ .text = "/settings christmas", .description = "Open Christmas mode settings" },
    .{ .text = "/mode none", .description = "Leave the provider default" },
    .{ .text = "/mode standard", .description = "Request standard capacity explicitly" },
    .{ .text = "/modeling auto", .description = "Open or switch to auto view" },
    .{ .text = "/modeling iso", .description = "Open or switch to isometric view" },
    .{ .text = "/modeling front", .description = "Open or switch to front view" },
    .{ .text = "/modeling right", .description = "Open or switch to right view" },
    .{ .text = "/modeling top", .description = "Open or switch to top view" },
    .{ .text = "/modeling quad", .description = "Open or switch to four-view layout" },
    .{ .text = "/modeling tree", .description = "List model hierarchy" },
    .{ .text = "/modeling select", .description = "Select a part by name" },
    .{ .text = "/modeling all", .description = "Show the whole model again" },
    .{ .text = "/modeling clips", .description = "List animation clips" },
    .{ .text = "/modeling play", .description = "Play animation" },
    .{ .text = "/modeling pause", .description = "Pause animation" },
    .{ .text = "/modeling time", .description = "Seek animation to seconds" },
    .{ .text = "/modeling stop", .description = "Stop animation" },
    .{ .text = "/modeling texture", .description = "Override Bedrock texture or off" },
    .{ .text = "/modeling section", .description = "Cut a section plane" },
    .{ .text = "/modeling dimensions", .description = "Show model dimensions" },
    .{ .text = "/modeling diff", .description = "Compare against another model" },
    .{ .text = "/modeling compare", .description = "Compare against a saved revision" },
    .{ .text = "/modeling history", .description = "List saved revisions" },
    .{ .text = "/modeling normal", .description = "Return to normal view" },
    .{ .text = "/modeling move", .description = "Move the model by X Y Z" },
    .{ .text = "/modeling rotate", .description = "Rotate the model by X Y Z" },
    .{ .text = "/modeling scale", .description = "Scale the model by X Y Z" },
    .{ .text = "/modeling explode", .description = "Explode parts by factor (0-100)" },
    .{ .text = "/modeling gizmo", .description = "Toggle move/rotate/scale gizmo" },
    .{ .text = "/modeling export", .description = "Export posed geometry to a new file" },
    .{ .text = "/modeling restore", .description = "Save a revision to a new file" },
    .{ .text = "/modeling fit", .description = "Frame the whole model" },
    .{ .text = "/modeling solid", .description = "Switch to solid shading" },
    .{ .text = "/modeling wireframe", .description = "Switch to wireframe shading" },
    .{ .text = "/modeling xray", .description = "Switch to X-ray shading" },
    .{ .text = "/modeling uv", .description = "Show UV layout" },
    .{ .text = "/modeling material", .description = "Show material colors" },
    .{ .text = "/modeling orbit", .description = "Set camera yaw and pitch" },
    .{ .text = "/modeling zoom", .description = "Set camera zoom factor" },
    .{ .text = "/modeling pan", .description = "Pan camera view" },
    .{ .text = "/modeling reset", .description = "Reset transforms and view" },
};

/// The completion menu, with nested subcommands and plugin commands after the built-in ones.
fn allChoices(arena: Allocator, extra: []const @import("../config/plugins.zig").Command) ![]const tui.Choice {
    var all: std.ArrayList(tui.Choice) = .empty;
    try all.appendSlice(arena, &choices);
    try all.appendSlice(arena, &subcommands);
    for (extra) |cmd| {
        try all.append(arena, .{ .text = try std.mem.concat(arena, u8, &.{ "/", cmd.name }), .description = cmd.description });
    }
    return all.items;
}

pub const CommandInput = union(enum) { known: Command, unknown: []const u8 };

/// Reserve command-shaped names on a single line, including typos, so an
/// unknown command doesn't cost a model turn. Paths with another slash or
/// an extension and pasted blocks containing commands are still prompts;
/// only `/goal`, `/autoresearch` and `/btw` take text that may run over several lines.
pub fn command(text: []const u8) ?CommandInput {
    const rest = if (std.mem.startsWith(u8, text, "./"))
        text[2..]
    else if (std.mem.startsWith(u8, text, "/"))
        text[1..]
    else
        return null;
    const name = rest[0 .. std.mem.findAny(u8, rest, " \t\n") orelse rest.len];
    if (std.mem.findScalar(u8, rest, '\n') != null and !std.mem.eql(u8, name, "goal") and !std.mem.eql(u8, name, "autoresearch") and !std.mem.eql(u8, name, "btw")) return null;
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

fn localPin(out: *@import("output.zig").Output, ed: *tui.Editor, text: []const u8) !bool {
    const input = command(text) orelse return false;
    if (input != .known or (input.known != .pin and input.known != .unpin and input.known != .modeling)) return false;
    const end = std.mem.findAny(u8, text, " \t") orelse text.len;
    const path = std.mem.trim(u8, text[end..], " \t");
    if (input.known == .modeling) {
        const split = std.mem.findAny(u8, path, " \t") orelse path.len;
        const name = path[0..split];
        if (std.mem.eql(u8, name, "export")) {
            ed.notice_bad = true;
            ed.notice = "Usage: /modeling export NEW.obj|NEW.stl|NEW.glb|NEW.gltf|NEW.usda";
            const dest = std.mem.trimStart(u8, path[split..], " \t");
            const io = out.pin_io orelse return true;
            if (!out.pin.cad_active or !@import("pin.zig").Pin.validPath(dest) or std.mem.find(u8, dest, "://") != null) return true;
            out.pin.exportPose(out.allocator, io, dest) catch |err| {
                ed.notice = switch (err) {
                    error.PathAlreadyExists => "Destination exists · export needs a new file",
                    error.UnsupportedFormat => "Choose an OBJ, STL, GLB, glTF or USDA destination",
                    error.FileChanged, error.PartialPreview => "Preview incomplete or changed · wait for a good refresh",
                    else => "Could not export preview geometry",
                };
                return true;
            };
            ed.notice = "Exported posed triangles only · original unchanged";
            ed.notice_bad = false;
            return true;
        }
        if (std.mem.eql(u8, name, "restore")) {
            ed.notice_bad = true;
            ed.notice = "Usage: /modeling restore REVISION NEW_PATH";
            const args = std.mem.trimStart(u8, path[split..], " \t");
            const sep = std.mem.findAny(u8, args, " \t") orelse return true;
            const id = std.fmt.parseInt(usize, args[0..sep], 10) catch return true;
            const dest = std.mem.trimStart(u8, args[sep..], " \t");
            const io = out.pin_io orelse return true;
            if (dest.len == 0 or !@import("pin.zig").Pin.validPath(dest) or std.mem.find(u8, dest, "://") != null) return true;
            out.pin.model.history.restore(io, id, dest) catch |err| {
                ed.notice = switch (err) {
                    error.RevisionNotFound => "Revision not retained · /modeling history lists available numbers",
                    error.PathAlreadyExists => "Destination exists · restore needs a new file",
                    else => "Could not write revision to new file",
                };
                return true;
            };
            ed.notice = "Revision saved to a new file · original unchanged";
            ed.notice_bad = false;
            return true;
        }
        if (std.meta.stringToEnum(@import("model_view.zig").Command, name)) |cmd| {
            if (!out.pin.cad_active) {
                ed.notice = "Open a model first: /modeling PATH";
                ed.notice_bad = true;
            } else if (try out.pin.model.command(out.allocator, cmd, std.mem.trim(u8, path[split..], " \t"))) |problem| {
                ed.notice = problem;
                ed.notice_bad = true;
            } else out.pin.invalidate();
            return true;
        }
        if (std.meta.stringToEnum(@import("pin.zig").Pin.Control, name)) |control| {
            if (!out.pin.adjust(control, path[split..])) {
                ed.notice = if (out.pin.path == null or out.pin.player.source != .image)
                    "Open a model first: /modeling PATH"
                else switch (control) {
                    .orbit => "Usage: /modeling orbit YAW PITCH (degrees, -360 to 360)",
                    .zoom => "Usage: /modeling zoom FACTOR (0.1 to 32)",
                    .pan => "Usage: /modeling pan X Y (% right and up, ±1600 total)",
                    else => "Usage: /modeling fit|solid|wireframe|xray|uv|material",
                };
                ed.notice_bad = true;
            }
            return true;
        }
        const view = std.meta.stringToEnum(tui.cad.View, name);
        const file = if (view != null) std.mem.trimStart(u8, path[split..], " \t") else path;
        if (file.len > 0 and @import("video.zig").Player.init(file).source == .image and try out.pinFile(file)) {
            out.pin.selectView(view orelse .auto);
        } else if (file.len == 0 and view != null and out.pin.path != null and out.pin.player.source == .image) {
            out.pin.selectView(view.?);
        } else {
            ed.notice = "Usage: /modeling [auto|iso|front|right|top|quad] PATH";
            ed.notice_bad = path.len != 0;
        }
    } else if (input.known == .unpin and path.len == 0) {
        try out.unpin();
    } else if (input.known != .pin or !try out.pinFile(path)) {
        ed.notice = if (input.known == .pin) "Usage: /pin PATH or /pin https://… (video stream)" else "Usage: /unpin";
        ed.notice_bad = true;
    }
    return true;
}

/// `.` alone picks the conversation back up without typing a prompt.
pub fn continues(text: []const u8) bool {
    return std.mem.eql(u8, text, ".");
}

/// `!` hands the rest of the draft, newlines included, to Bash.
pub fn shellCommand(text: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, "!")) return null;
    return std.mem.trim(u8, text[1..], " \t\n");
}

/// What the composer footer says about the connection. Where the
/// terminal can draw it, the provider's logo stands in for its name
/// and the model reads as a name rather than an ID; everywhere else —
/// another terminal, tmux, a custom endpoint, signed out — the footer
/// keeps the exact `provider/model`. `/model` always shows that exact
/// form in its picker, and the parsed name is cached by the label it came from, so a
/// prompt doesn't re-parse or re-rasterize anything.
const Footer = struct {
    icon: ?logos.Icon,
    body: ?celestial.Icon,
    known: ?[]const u8 = null,
    text: []const u8 = "",
    shown: ?tui.Icon = null,
    detail: []const u8 = "",
    detail_icon: ?tui.Icon = null,
    agent: ?*Agent = null,
    level: ?thinking.Level = null,
    settled: ?thinking.Level = null,
    mode: []const u8 = "",
    detail_buf: [64]u8 = undefined,
    phase_ms: f64 = 0,
    last_ms: ?i64 = null,
    last_icon_ms: ?i64 = null,
    shown_level: ?thinking.Level = null,

    fn init(gpa: Allocator, env: *const std.process.Environ.Map) Footer {
        const graphics = logos.graphics(env);
        return .{
            .icon = if (graphics) logos.Icon.init(gpa) else null,
            .body = if (graphics) celestial.Icon.init(gpa) else null,
        };
    }

    fn deinit(f: *Footer) void {
        if (f.icon) |*icon| icon.deinit();
        if (f.body) |*body| body.deinit();
    }

    fn apply(f: *Footer, ed: *tui.Editor, connection: *Connection, agent: *Agent) !void {
        const chrome = if (ed.chrome) |*c| c else return;
        f.agent = agent;
        ed.footer_animation = .{ .ctx = f, .interval_ms = if (f.body != null) 160 else 0, .update = animate };
        if (connection.problem != null) {
            chrome.footer_left = try sandbox.footer(connection.auth.arena, connection.label);
            chrome.footer_icon = null;
            chrome.footer_detail = "";
            chrome.footer_detail_icon = null;
            f.known = null;
            return;
        }
        if (f.known == null or f.known.?.ptr != connection.label.ptr) {
            f.known = connection.label;
            f.shown = null;
            f.detail = "";
            f.detail_icon = null;
            f.level = null;
            f.settled = null;
            f.mode = "";
            const arena = connection.auth.arena;
            // A logo earns the model's display name; a custom endpoint
            // keeps its exact ID and still gets the celestial body.
            var name: ?[]const u8 = null;
            if (agent.out.classifier) |c| {
                c.setActiveModel(agent.config.id, agent.config.model);
                c.setActiveEndpoint(agent.config.base_url, @tagName(agent.config.protocol));
                c.warm();
            }
            if (f.icon) |*icon| if (try icon.show(agent.config.id)) |shown| {
                f.shown = shown;
                name = try model_name.display(arena, agent.config.model);
            };
            const base = name orelse try std.fmt.allocPrint(arena, "{s}/{s}", .{ agent.config.id, agent.config.model });
            const level = agent.thinkingLevel();
            if (agent.config.thinkingLevels().len == 0) {
                f.text = try sandbox.footer(arena, try suffix(arena, base, &agent.config, level));
            } else {
                // The level travels separately so its body can sit
                // beside the word and the pair can outlive clipping.
                f.text = try sandbox.footer(arena, base);
                f.level = level;
                f.mode = if (agent.config.mode == .none) "" else @tagName(agent.config.mode);
                f.writeDetail(level);
                if (f.body) |*body| f.detail_icon = try body.show(level, f.frame());
            }
        }
        chrome.footer_left = f.text;
        chrome.footer_icon = f.shown;
        chrome.footer_detail = f.detail;
        chrome.footer_detail_icon = f.detail_icon;
    }

    fn frame(f: *const Footer) i64 {
        return @intFromFloat(@floor(f.phase_ms / 160));
    }

    fn writeDetail(f: *Footer, shown: thinking.Level) void {
        _ = f.level orelse return;
        // Once Auto settles, the word itself becomes that level.
        f.detail = if (f.mode.len > 0)
            std.fmt.bufPrint(&f.detail_buf, "{t} · {s}", .{ shown, f.mode }) catch @tagName(shown)
        else
            @tagName(shown);
    }

    fn animate(ctx: *anyopaque, chrome: *tui.Chrome, now: i64) anyerror!void {
        const f: *Footer = @ptrCast(@alignCast(ctx));
        const agent = f.agent orelse return;
        const chosen = f.level orelse return;
        if (f.last_ms) |last| {
            const dt: f64 = @floatFromInt(@min(500, @max(0, now - last)));
            // The prototype's clock was tuned for a closeup; at two
            // cells it needs to run well over twice as fast before the
            // motion reads at all. A turn hurries the same clock.
            f.phase_ms += dt * if (agent.in_turn) @as(f64, 6.5) else 2.6;
        }
        f.last_ms = now;
        var shown = chosen;
        if (chosen == .auto) {
            if (agent.in_turn and agent.out.reasoning_bytes == 0 and agent.out.reasoning_tokens == 0 and agent.out.settled_thinking == null)
                f.settled = null;
            if (settledLevel(agent.config.thinkingLevels(), agent.out.settled_thinking, agent.out.reasoning_bytes, agent.out.reasoning_tokens)) |level|
                f.settled = level;
            if (f.settled) |level| shown = level;
        }
        f.writeDetail(shown);
        chrome.footer_detail = f.detail;
        // The turn clock runs faster, but the wire doesn't: one image
        // per 160ms of real time however often output redraws. A level
        // settling is worth showing at once.
        if (f.body) |*body| if (f.shown_level != shown or f.last_icon_ms == null or now - f.last_icon_ms.? >= 160) {
            f.shown_level = shown;
            f.last_icon_ms = now;
            f.detail_icon = try body.show(shown, f.frame());
            chrome.footer_detail_icon = f.detail_icon;
        };
    }
};

/// What provider Auto settled into. An effort the provider echoes
/// wins outright; otherwise the reasoning it actually streamed maps
/// to the nearest level this model offers, and no evidence leaves
/// the nebula alone rather than guessing.
fn settledLevel(offered: []const thinking.Level, explicit: ?thinking.Level, bytes: usize, tokens: u64) ?thinking.Level {
    if (explicit) |level| return level;
    const volume = @max(tokens, bytes / 4);
    if (volume == 0) return null;
    const wanted: thinking.Level = if (volume < 150)
        .minimal
    else if (volume < 600)
        .low
    else if (volume < 2000)
        .medium
    else if (volume < 6000)
        .high
    else if (volume < 14000)
        .xhigh
    else
        .max;
    var best: ?thinking.Level = null;
    for (offered) |level| {
        if (level == .off or level == .auto) continue;
        if (best == null or @abs(@as(i16, @backingInt(level)) - @backingInt(wanted)) <
            @abs(@as(i16, @backingInt(best.?)) - @backingInt(wanted))) best = level;
    }
    return best;
}

test "provider Auto settles from echoed effort first, then streamed reasoning" {
    const levels = [_]thinking.Level{ .off, .low, .medium, .high, .xhigh, .max };
    try std.testing.expectEqual(@as(?thinking.Level, null), settledLevel(&levels, null, 0, 0));
    try std.testing.expectEqual(@as(?thinking.Level, .low), settledLevel(&levels, null, 400, 0));
    try std.testing.expectEqual(@as(?thinking.Level, .high), settledLevel(&levels, null, 0, 3000));
    try std.testing.expectEqual(@as(?thinking.Level, .medium), settledLevel(&levels, .medium, 999999, 999999));
    try std.testing.expectEqual(@as(?thinking.Level, .on), settledLevel(&.{ .off, .on }, null, 100000, 0));
}

/// What Shift-Tab and `/thinking LEVEL` leave behind. A provider that
/// keys its cache on the whole request loses it to a level chosen
/// mid-session, and the switch is the one moment that cost is worth a
/// word; a run already in flight says when the level lands instead.
fn switchNotice(buf: []u8, level: thinking.Level, next_turn: bool, clears: bool) []const u8 {
    return std.fmt.bufPrint(buf, "Thinking: {t}{s} · {s}", .{
        level,
        if (next_turn) "" else " from the next turn",
        if (clears) "discards the cached prompt · Shift-Tab cycles" else "Shift-Tab cycles, /model saves it",
    }) catch "Thinking changed";
}

test "the thinking notice mentions the cache only where a switch costs one" {
    var buf: [192]u8 = undefined;
    try std.testing.expectEqualStrings("Thinking: high · Shift-Tab cycles, /model saves it", switchNotice(&buf, .high, true, false));
    try std.testing.expectEqualStrings("Thinking: high · discards the cached prompt · Shift-Tab cycles", switchNotice(&buf, .high, true, true));
    try std.testing.expectEqualStrings("Thinking: auto from the next turn · discards the cached prompt · Shift-Tab cycles", switchNotice(&buf, .auto, false, true));
}

/// Warms the shared plan-limit cache in the background when a session opens
/// so `/usage` usually reads fresh data instantly without waiting on providers.
const PlanWarm = struct {
    gpa: Allocator,
    io: std.Io,
    loader: ?plans.Loader = null,

    fn start(self: *PlanWarm, connection: *Connection, agent: *Agent) void {
        if (self.loader != null or connection.problem != null) return;
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const ids = plans.signedIn(scratch.allocator(), &connection.auth.store, connection.auth.env, agent.config.id) catch return;
        if (ids.len == 0) return;
        var loader = plans.Loader.start(self.gpa, self.io, connection.auth.env, ids) catch return;
        if (loader.done) {
            loader.deinit(self.gpa, self.io);
            return;
        }
        self.loader = loader;
    }

    fn tick(self: *PlanWarm) void {
        const loader = &(self.loader orelse return);
        _ = loader.poll(self.gpa, self.io) catch {
            loader.deinit(self.gpa, self.io);
            self.loader = null;
            return;
        };
        if (loader.done) {
            loader.deinit(self.gpa, self.io);
            self.loader = null;
        }
    }

    fn takeMatching(self: *PlanWarm, ids: []const []const u8) ?plans.Loader {
        const loader = self.loader orelse return null;
        if (!sameIds(loader.ids, ids)) return null;
        self.loader = null;
        return loader;
    }

    fn deinit(self: *PlanWarm) void {
        if (self.loader) |*loader| {
            loader.deinit(self.gpa, self.io);
            self.loader = null;
        }
    }
};

/// Warms the kept model catalog in the background when a session opens,
/// so the first `/model` answers from it instead of waiting on every
/// provider. The child writes the cache itself and exits at once when it
/// is still fresh; asking also renews expiring sign-ins along the way.
const CatalogWarm = struct {
    gpa: Allocator,
    io: std.Io,
    job: ?Job = null,

    fn start(self: *CatalogWarm, connection: *Connection) void {
        if (self.job != null) return;
        self.job = Job.start(self.gpa, self.io, connection.auth.env, &.{"--sairen-catalog"}) catch return;
        self.job.?.closeInput(self.io);
    }

    fn tick(self: *CatalogWarm) void {
        const job = &(self.job orelse return);
        const done = job.poll(self.gpa, self.io) catch {
            job.deinit(self.gpa, self.io);
            self.job = null;
            return;
        };
        if (done != null) {
            job.deinit(self.gpa, self.io);
            self.job = null;
        }
    }

    /// Not killed: it may be renewing a sign-in, and letting it finish is
    /// also what lands the kept catalog for the next session.
    fn deinit(self: *CatalogWarm) void {
        if (self.job) |*job| job.abandon(self.gpa, self.io);
        self.job = null;
    }
};

fn sameIds(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

const BackgroundTasks = struct {
    history: *undo_mod.History,
    plans: *PlanWarm,
    catalog: *CatalogWarm,

    fn tick(ctx: *anyopaque) void {
        const self: *BackgroundTasks = @ptrCast(@alignCast(ctx));
        undo_mod.History.tick(self.history);
        self.plans.tick();
        self.catalog.tick();
    }
};

/// Non-interrupting read-only panel shown over the composer while a turn
/// runs (for `/usage`, `./usage`, `/context`, `./context`), so checking limits
/// or context never blocks queued prompts, pauses `/goal`, or interrupts work.
const InfoPanel = struct {
    placement: tui.Modal.Placement = .top,
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    open: bool = false,
    title: []const u8 = "",
    text: []const u8 = "",
    spans: []const tui.Span = &.{},
    scroll: usize = 0,
    total_rows: usize = 0,
    page: usize = 1,
    loader: ?plans.Loader = null,
    io: ?std.Io = null,
    registry: ?*const inbox.Inbox = null,
    workspace: ?@import("workspace.zig").Snapshot = null,
    show_ids: bool = false,
    next_refresh: i64 = 0,

    fn init(gpa: Allocator) InfoPanel {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    fn deinit(p: *InfoPanel) void {
        p.stopLoader();
        p.arena.deinit();
    }

    fn stopLoader(p: *InfoPanel) void {
        if (p.loader) |*loader| {
            loader.deinit(p.gpa, p.io.?);
            p.loader = null;
        }
    }

    fn close(p: *InfoPanel) void {
        p.stopLoader();
        p.registry = null;
        p.workspace = null;
        p.show_ids = false;
        p.placement = .top;
        p.open = false;
        p.scroll = 0;
        p.spans = &.{};
        p.text = "";
        _ = p.arena.reset(.free_all);
    }

    fn polling(p: *const InfoPanel) bool {
        return p.open and (p.registry != null or (p.loader != null and !p.loader.?.done));
    }

    fn openWorkspace(p: *InfoPanel, box: ?*const inbox.Inbox) !void {
        p.close();
        p.title = "Workspace";
        p.registry = box;
        p.placement = .center;
        p.open = true;
        if (box == null) {
            p.spans = &.{.{ .text = "Session inbox unavailable in this terminal.", .style = dim }};
            return;
        }
        p.next_refresh = 0;
        try p.poll();
    }

    fn refreshWorkspace(p: *InfoPanel, box: *const inbox.Inbox) !void {
        p.spans = &.{.{ .text = "Could not read live sessions. Retrying…", .style = dim }};
        p.title = "Workspace";
        p.workspace = null;
        _ = p.arena.reset(.retain_capacity);
        const arena = p.arena.allocator();
        const rows = box.sessions(arena) catch return;
        const now = std.Io.Clock.real.now(box.io).toMilliseconds();
        p.workspace = try .init(arena, rows, box.id, now);
        p.title = try std.fmt.allocPrint(arena, "Workspace · {d} live", .{rows.len});
    }

    fn openUsage(p: *InfoPanel, connection: *Connection, agent: *Agent, warm: *PlanWarm) !void {
        p.close();
        p.title = "Usage";
        p.io = agent.io;
        const arena = p.arena.allocator();
        const ids = try plans.signedIn(arena, &connection.auth.store, connection.auth.env, agent.config.id);
        var loader = warm.takeMatching(ids) orelse try plans.Loader.start(p.gpa, agent.io, connection.auth.env, ids);
        _ = loader.poll(p.gpa, agent.io) catch {};
        p.loader = loader;
        try p.renderPlans();
        if (p.loader.?.done) p.stopLoader();
        p.open = true;
    }

    fn renderPlans(p: *InfoPanel) !void {
        const loader = &(p.loader orelse return);
        var scratch: std.heap.ArenaAllocator = .init(p.gpa);
        defer scratch.deinit();
        var captured: Writer.Allocating = .init(p.gpa);
        defer captured.deinit();
        const pending = try loader.pendingFlags(scratch.allocator());
        try usage.writePlansLive(scratch.allocator(), &captured.writer, loader.plans, plans.clock(p.io.?), pending);
        _ = p.arena.reset(.retain_capacity);
        p.text = try p.arena.allocator().dupe(u8, std.mem.trim(u8, captured.written(), "\n"));
        p.spans = try usage.spans(p.arena.allocator(), p.text);
    }

    fn openContext(p: *InfoPanel, connection: *Connection, agent: *Agent, width: usize) !void {
        p.close();
        p.title = "Context";
        var scratch: std.heap.ArenaAllocator = .init(p.gpa);
        defer scratch.deinit();
        var captured: Writer.Allocating = .init(p.gpa);
        defer captured.deinit();
        if (agent.usesAgy() or agent.usesVibe()) {
            try usage.writeAgy(scratch.allocator(), &captured.writer, agent.agy_context, agent.agy_window);
        } else {
            var context = try agent.contextUse(scratch.allocator());
            context.window = connection.pollWindow(p.gpa, agent);
            try usage.writeContext(scratch.allocator(), &captured.writer, context, width);
        }
        p.text = try p.arena.allocator().dupe(u8, std.mem.trim(u8, captured.written(), "\n"));
        p.spans = try usage.spans(p.arena.allocator(), p.text);
        p.open = true;
    }

    fn openEval(p: *InfoPanel, goal: *Goal, agent: *Agent) !void {
        p.close();
        p.title = "Eval";
        const arena = p.arena.allocator();
        if ((goal.state == .none and goal.evaluation.count == 0) or goal.kind != .goal) {
            p.spans = try arena.dupe(tui.Span, &.{.{ .text = "  No current goal. Start one with /goal TEXT.", .style = dim }});
        } else {
            goal.evaluation.validate(agent.io);
            const details = try goal.evaluationSummary(p.gpa);
            defer p.gpa.free(details);
            const owned = try arena.dupe(u8, std.mem.trimEnd(u8, details, "\n"));
            p.spans = try arena.dupe(tui.Span, &.{
                .{ .text = if (goal.state == .none) "  Last goal checks" else "  Goal checks", .style = command_style },
                .{ .text = owned },
            });
        }
        p.open = true;
    }

    fn openExtensions(p: *InfoPanel, agent: *Agent) !void {
        p.close();
        p.title = "Extensions";
        const arena = p.arena.allocator();
        const set = agent.plugins;
        if (set.path.len == 0) {
            p.spans = try arena.dupe(tui.Span, &.{.{ .text = "  Plugins are disabled for this session.", .style = dim }});
        } else {
            var listing: Writer.Allocating = .init(p.gpa);
            defer listing.deinit();
            _ = try @import("../config/plugins.zig").report(set, &listing.writer, &listing.writer);
            var out: std.ArrayList(tui.Span) = .empty;
            if (set.plugins.len > 0 or set.problems.len > 0) {
                try out.append(arena, .{ .text = "  " });
                try out.append(arena, .{ .text = set.path, .style = dim });
                try out.append(arena, .{ .text = "\n" });
            }
            try out.append(arena, .{ .text = try arena.dupe(u8, std.mem.trimEnd(u8, listing.written(), "\n")) });
            try out.append(arena, .{ .text = "\n  Use /reload to pick up changes.", .style = dim });
            p.spans = out.items;
        }
        p.open = true;
    }

    fn openHelp(p: *InfoPanel, agent: *Agent) !void {
        p.close();
        p.title = "Help";
        const arena = p.arena.allocator();
        var out: std.ArrayList(tui.Span) = .empty;
        for (choices[0..commands.len], 0..) |item, i| {
            try out.append(arena, .{
                .text = try std.fmt.allocPrint(arena, "{s}  {s:<10} ", .{ if (i > 0) "\n" else "", item.text }),
                .style = command_style,
            });
            try out.append(arena, .{ .text = item.description });
        }
        try out.append(arena, .{ .text = help_notes, .style = dim });
        if (agent.plugins.commands.len > 0) {
            try out.append(arena, .{ .text = "\n\n  From plugins", .style = .{ .fg = tui.colors.heading, .bold = true } });
            for (agent.plugins.commands) |cmd| {
                try out.append(arena, .{ .text = "\n  /", .style = command_style });
                try out.append(arena, .{ .text = cmd.name, .style = command_style });
                try out.append(arena, .{ .text = "  " });
                try out.append(arena, .{ .text = cmd.description });
            }
        }
        p.spans = out.items;
        p.open = true;
    }

    fn poll(p: *InfoPanel) !void {
        if (!p.open) return;
        if (p.registry) |box| {
            const now = tui.session.milliseconds();
            if (now < p.next_refresh) return;
            p.next_refresh = now + 1000;
            return p.refreshWorkspace(box);
        }
        const loader = &(p.loader orelse return);
        if (try loader.poll(p.gpa, p.io.?)) {
            try p.renderPlans();
            if (loader.done) p.stopLoader();
        }
    }

    fn handle(p: *InfoPanel, ev: tui.Event) void {
        switch (ev) {
            .timeout => p.poll() catch {},
            .mouse => |m| if (m.action == .press) switch (m.button) {
                .wheel_up => p.scroll -|= 3,
                .wheel_down => p.scroll = @min(p.scroll + 3, p.total_rows -| p.page),
                else => {},
            },
            .key => |key| switch (key.code) {
                .escape, .enter => p.close(),
                .up => p.scroll -|= 1,
                .down => p.scroll = @min(p.scroll + 1, p.total_rows -| p.page),
                .page_up => p.scroll -|= @max(1, p.page),
                .page_down => p.scroll = @min(p.scroll + @max(1, p.page), p.total_rows -| p.page),
                .home => p.scroll = 0,
                .end => p.scroll = p.total_rows -| p.page,
                .character => if (key.ctrl and key.char == 'c')
                    p.close()
                else if (!key.ctrl and !key.alt) switch (key.char) {
                    'q' => p.close(),
                    'i' => if (p.workspace != null) {
                        p.show_ids = !p.show_ids;
                    },
                    'k' => p.scroll -|= 1,
                    'j' => p.scroll = @min(p.scroll + 1, p.total_rows -| p.page),
                    else => {},
                },
                else => {},
            },
            else => {},
        }
    }

    fn draw(p: *InfoPanel, canvas: *tui.Canvas, size: tui.Size) !tui.Position {
        const cols = @max(1, size.cols);
        const dim_style: tui.Style = .{ .dim = true };
        const border_style: tui.Style = .{ .fg = tui.colors.accent };
        if (size.rows < 5 or cols < 24) {
            p.page = 1;
            const frame = try canvas.begin(.{ .cols = cols, .rows = 1 });
            _ = try tui.drawPreview(frame, if (p.loader != null and p.polling()) "Usage · refreshing… (Esc close)" else p.title, .{ .bold = true });
            return .{ .row = 0, .col = 0 };
        }
        const panel_width = if (p.workspace != null) @min(cols, 104) else cols;
        const width = panel_width - 6;
        p.total_rows = @max(1, if (p.workspace) |ws| ws.lines.len else tui.measureSpans(width, p.spans, .{ .wrap = .words }));
        const gap: usize = @intFromBool(p.workspace != null and size.rows >= 14 and size.rows >= p.total_rows + 6);
        const max_body = if (p.workspace != null) size.rows - 4 - 2 * gap else @max(1, @min(size.rows -| 4, @max(4, size.rows / 2)));
        p.page = @min(p.total_rows, max_body);
        p.scroll = @min(p.scroll, p.total_rows -| p.page);
        const frame = try canvas.begin(.{ .cols = cols, .rows = p.page + 4 + 2 * gap });
        const panel = frame.sub((cols - panel_width) / 2, 0, panel_width, frame.rows);
        const inner = try (tui.Panel{ .border = .rounded, .style = border_style }).draw(panel);
        const content = inner.sub(2, 0, width, inner.rows);
        const header = content.sub(0, 0, width, 1);
        const used = try header.text(0, 0, p.title, .{ .bold = true });
        if (p.loader != null and p.polling() and width > used + 14) {
            _ = try header.text(used, 0, " · refreshing…", dim_style);
        }
        const body = content.sub(0, 1 + gap, width, p.page);
        const footer = content.sub(0, inner.rows - 1, width, 1);
        if (p.workspace) |ws| {
            try ws.draw(body, p.scroll, p.show_ids);
            const hints = if (width < 34) "i IDs · Esc close" else if (p.show_ids) "i Hide IDs    Esc Close" else "i Show IDs    Esc Close";
            _ = try tui.drawPreview(footer, hints, dim_style);
            if (p.total_rows > p.page and width >= 34) {
                var buf: [64]u8 = undefined;
                const pos = try std.fmt.bufPrint(&buf, "↑↓ {d}–{d}/{d}", .{ p.scroll + 1, p.scroll + p.page, p.total_rows });
                const x = width -| tui.textWidth(pos);
                if (x > hints.len) _ = try footer.text(x, 0, pos, dim_style);
            }
        } else {
            _ = try tui.drawSpansAt(body, p.spans, .{ .wrap = .words }, p.scroll);
            _ = try tui.drawPreview(footer, if (p.total_rows > p.page) "↑↓ scroll · Esc close" else "Esc close", dim_style);
        }
        return .{ .row = 0, .col = 0 };
    }
};

const help_notes = "\n\n  /goal TEXT keeps starting turns until the goal is met; /goal shows it, and\n  /goal pause, resume or clear controls it. Esc pauses it right away.\n  /autoresearch TEXT runs the same way, keeping wins and saving tradeoff versions.\n  /handoff [next task] continues in a fresh conversation with a summary.\n  /shake trims older tool output locally, keeping the last two batches.\n  /compact auto chooses a trim, summary or handoff brief.\n  /compact summarizes older context now; add what to keep after it.\n  /undo puts back files the last turn changed, after asking; again goes further back.\n  /todo toggles the task panel, even while cinnamon works.\n  /model, /login and /settings open over the composer, even while cinnamon works.\n  /btw QUESTION asks a side agent about this session, in a panel.\n  Typing filters models in /model (Tab for roles) and searches settings in /settings.\n  . continues; !command runs in Bash and shares its output with the model.\n  While cinnamon works, Enter steers it; start a prompt with -> to queue it as the next task, and Backspace at its start to undo that.\n  Shift-Tab cycles thinking (Alt-T too, Alt-Shift-T goes back); /model saves a level.\n  Ctrl-G on an empty prompt searches commands; Enter inserts one.\n  Alt-Enter adds a line; " ++ (if (@import("platform").is_windows) "Alt-V" else "Ctrl-V") ++ " pastes an image.\n  Esc or Ctrl-C stops the current turn; double Ctrl-C exits.\n  Type ./ or ../ for paths; use arrows and Tab to complete, Esc to dismiss.";

const ModalRouter = struct {
    settings: tui.Modal,
    overlay: *SettingsOverlay,
    connection: *Connection,
    agent: *Agent,
    goal: *Goal,
    ed: *tui.Editor,
    out: *@import("output.zig").Output,
    footer: *Footer,
    picker: *sessions.Picker,
    undo: *undo_mod.Confirm,
    review: *Review,
    info: *InfoPanel,
    side: *btw_mod.Panel,
    plans: *PlanWarm,

    fn modal(self: *ModalRouter) tui.Modal {
        return .{ .ctx = self, .submit = submit, .queue_submit = queueSubmit, .active = active, .placement = placement, .polling = polling, .event = event, .render = render };
    }

    fn cast(ctx: *anyopaque) *ModalRouter {
        return @ptrCast(@alignCast(ctx));
    }

    // Focus order is independent of where the visible widget wants to sit.
    const Layer = union(enum) {
        settings: tui.Modal,
        picker: *sessions.Picker,
        undo: *undo_mod.Confirm,
        review: *Review,
        info: *InfoPanel,
        btw: *btw_mod.Panel,
        question: *@import("ask.zig").Queue,
    };

    fn front(self: *ModalRouter) ?Layer {
        if (self.settings.active(self.settings.ctx)) return .{ .settings = self.settings };
        if (self.picker.open) return .{ .picker = self.picker };
        if (self.undo.open) return .{ .undo = self.undo };
        if (self.review.open) return .{ .review = self.review };
        if (self.side.open) return .{ .btw = self.side };
        if (self.info.open) return .{ .info = self.info };
        if (self.out.questions.active()) return .{ .question = &self.out.questions };
        return null;
    }

    fn active(ctx: *anyopaque) bool {
        return cast(ctx).front() != null;
    }

    fn placement(ctx: *anyopaque) tui.Modal.Placement {
        return switch (cast(ctx).front().?) {
            .settings => |s| s.placement(s.ctx),
            inline else => |widget| widget.placement,
        };
    }

    fn polling(ctx: *anyopaque) bool {
        const self = cast(ctx);
        const s = self.settings;
        return s.polling(s.ctx) or self.review.polling() or self.info.polling() or self.side.polling();
    }

    fn claimInfo(self: *ModalRouter, trimmed: []const u8) !bool {
        const input = command(trimmed) orelse return false;
        if (input != .known) return false;
        // `/btw` takes the rest of the line as its question, and opens as a
        // panel whether or not a turn is running.
        if (input.known == .btw) {
            const name_end = std.mem.findAny(u8, trimmed, " \t\n") orelse trimmed.len;
            const question = std.mem.trim(u8, trimmed[name_end..], " \t\n");
            try self.side.ask(
                self.agent,
                self.connection.auth.env,
                if (self.connection.problem == null) reload.pin(&self.agent.config) else self.connection.kept,
                self.connection.label,
                question,
            );
            return true;
        }
        // Usage and workspace always open panels. Other idle reports stay in the transcript.
        if (self.ed.accept == null and input.known != .usage and input.known != .workspace) return false;
        if (std.mem.findAny(u8, trimmed, " \t") != null) return false;
        switch (input.known) {
            .workspace => {
                try self.info.openWorkspace(self.agent.inbox);
                return true;
            },
            .usage => {
                try self.info.openUsage(self.connection, self.agent, self.plans);
                return true;
            },
            .context => {
                const cols = tui.size().usable();
                try self.info.openContext(self.connection, self.agent, cols -| 6);
                return true;
            },
            .eval => {
                try self.info.openEval(self.goal, self.agent);
                return true;
            },
            .extensions => {
                try self.info.openExtensions(self.agent);
                return true;
            },
            .help => {
                try self.info.openHelp(self.agent);
                return true;
            },
            else => return false,
        }
    }

    fn queueSubmit(ctx: *anyopaque, text: []const u8) anyerror!bool {
        // Side overlays and toggles (`/settings`, `/model`, `/login`, `/todo`,
        // `/pin`, `/usage`, `/context`, `/help`, `/eval`, `/extensions`, ...)
        // run immediately without interrupting the active prompt or blocking
        // queued tasks; mutating commands like `/new` still return false here.
        return submit(ctx, text);
    }

    fn submit(ctx: *anyopaque, text: []const u8) anyerror!bool {
        const self = cast(ctx);
        const trimmed = std.mem.trim(u8, text, " \t\n");
        // Toggling the welcome should not itself dismiss the welcome.
        if (self.out.tty.splash_live and
            (std.mem.eql(u8, trimmed, "/christmas") or std.mem.eql(u8, trimmed, "./christmas")))
        {
            self.ed.christmas(self.ed.snow == null);
            return true;
        }
        // Like a pin, he can come and go mid-turn without a transcript row.
        if (std.mem.eql(u8, trimmed, "/pet") or std.mem.eql(u8, trimmed, "./pet")) {
            togglePet(self.ed, self.overlay.saved, self.overlay.broken);
            return true;
        }
        if (try localPin(self.out, self.ed, trimmed)) return true;
        if (self.ed.accept != null) {
            if (std.mem.eql(u8, trimmed, "/todo") or std.mem.eql(u8, trimmed, "./todo")) {
                _ = self.out.toggleTodo();
                return true;
            }
        }
        if (try self.claimInfo(trimmed)) return true;
        if (std.mem.eql(u8, trimmed, "/theme") or std.mem.eql(u8, trimmed, "./theme")) {
            _ = theme.setTerminalBackground(self.ed.term.background);
            self.overlay.signed_out = self.connection.problem != null;
            self.overlay.active_label = self.connection.label;
            const before = theme.current();
            try self.overlay.openText("/settings theme");
            try self.themeMoved(before);
            return true;
        }
        // A deferred renewal can fail after the overlay was initialized.
        // A reconnect should close the picker just like a signed-out start.
        self.overlay.signed_out = self.connection.problem != null;
        self.overlay.active_label = self.connection.label;
        const before = theme.current();
        const previous = self.overlay.saved.christmas;
        const claimed = try self.settings.submit(self.settings.ctx, text);
        if (claimed and !self.overlay.broken and previous != self.overlay.saved.christmas)
            self.ed.christmas(self.overlay.saved.christmasEnabled());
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
        const layer = self.front() orelse return;
        if (layer == .settings) {
            const s = layer.settings;
            const before = theme.current();
            try s.event(s.ctx, ev);
            if (self.overlay.christmas_changed) {
                self.overlay.christmas_changed = false;
                self.ed.christmas(self.overlay.saved.christmasEnabled());
            }
            // Display only, so unlike a model it applies right away.
            if (!self.overlay.broken) {
                self.out.setStats(self.overlay.saved.statsDisplay());
                if (self.out.notifier) |n| try n.set(self.overlay.saved.notifyEnabled());
                if (self.agent.out.classifier) |c| {
                    c.applySettings(
                        self.connection.auth.env,
                        self.overlay.saved.classifyEnabled(),
                        self.overlay.saved.classifyProvider(),
                        self.overlay.saved.classifyModel(),
                    );
                    c.setTaskRole(self.overlay.saved.findRole("task") catch null);
                }
            }
            try self.themeMoved(before);
            try self.settingsChanged();
            // Reconnecting reads AGENTS.md again, and what it has to say
            // about that belongs in the transcript behind the panel.
            if (!s.active(s.ctx) and (self.agent.rulesNoteWaiting() or self.overlay.pending_prompt != null)) self.ed.term.woken = true;
            return;
        }
        switch (layer) {
            .settings => unreachable,
            .picker => |picker| {
                try picker.handle(ev);
                if (picker.chosen != null) self.ed.term.woken = true;
            },
            .undo => |undo| {
                undo.handle(ev);
                if (undo.chosen) self.ed.term.woken = true;
            },
            .review => |review| {
                try review.handle(ev);
                if (review.chosen) self.ed.term.woken = true;
            },
            .info => |info| info.handle(ev),
            .btw => |side| side.handle(ev),
            .question => |question| try question.handle(ev),
        }
    }

    /// A picked model moves the session, at once when it's idle and before
    /// the next prompt otherwise. A login alone only connects a session
    /// that had no provider.
    fn settingsChanged(self: *ModalRouter) !void {
        const o = self.overlay;
        if (!o.changed) return;
        o.changed = false;
        if (o.picked) {
            o.picked = false;
            self.connection.pending = true;
            if (!interrupt.idle.load(.seq_cst)) return o.note(" · from the next prompt");
            switch (try self.connection.switchPicked(self.agent, o.saved)) {
                .none => {},
                .switched => {
                    try o.note(" · in use now");
                    var buf: [160]u8 = undefined;
                    try o.note(switchNote(&buf, self.connection.moved));
                },
                .failed => {
                    try o.note(" · this session couldn't switch to it");
                    if (self.connection.problem) |why| if (!o.open) try o.reopen(why);
                },
            }
            o.active_label = self.connection.label;
            return self.footer.apply(self.ed, self.connection, self.agent);
        }
        if (!o.signed_out) return;
        const connected = try self.connection.connect(self.agent, o.saved);
        o.active_label = self.connection.label;
        try self.footer.apply(self.ed, self.connection, self.agent);
        if (!connected and !o.open) try o.reopen(self.connection.problem.?);
    }

    fn render(ctx: *anyopaque, canvas: *tui.Canvas, size: tui.Size) anyerror!tui.Position {
        return switch (cast(ctx).front().?) {
            .settings => |s| s.render(s.ctx, canvas, size),
            inline else => |widget| widget.draw(canvas, size),
        };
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
    /// A model picked in `/model` that the session hasn't moved to yet.
    pending: bool = false,
    /// What the last switch did to the conversation.
    moved: Agent.Switch = .{},
    /// The access token has expired. The session opened anyway, and a child
    /// renews it while nothing has been sent yet.
    stale: bool = false,
    renewal: ?Job = null,
    /// How that child ended, until `ready` acts on it.
    renewed: ?bool = null,
    /// The provider a conversation was on when its renewal failed.
    kept: ?Auth.Choice = null,

    fn startRenewal(c: *Connection, gpa: Allocator, agent: *Agent) void {
        c.renewal = Job.start(gpa, agent.io, c.auth.env, &.{ "--sairen-renew", agent.config.id }) catch return;
        c.renewal.?.closeInput(agent.io);
    }

    /// Not killed: the old refresh token may be spent already, and the
    /// child is what saves the one that replaces it.
    fn dropRenewal(c: *Connection, agent: *Agent) void {
        if (c.renewal) |*job| job.abandon(agent.gpa, agent.io);
        c.renewal = null;
        c.renewed = null;
    }

    /// Null while the renewal still runs.
    fn pollRenewal(c: *Connection, agent: *Agent) ?bool {
        if (c.renewed == null) if (c.renewal) |*job| {
            c.renewed = job.poll(agent.gpa, agent.io) catch false;
        };
        return c.renewed;
    }

    /// Puts the renewed token in place. The conversation doesn't move.
    fn takeRenewed(c: *Connection, agent: *Agent) !bool {
        c.dropRenewal(agent);
        c.auth.store.load(c.auth.arena, c.auth.io) catch return c.renewalFailed(agent, "the credential file couldn't be read; fix or remove it");
        const config = c.auth.resolve(reload.pin(&agent.config)) catch |err| switch (err) {
            error.Auth => return c.renewalFailed(agent, c.auth.message),
            else => |e| return e,
        };
        _ = try agent.setThinking(config);
        c.stale = false;
        return true;
    }

    fn renewalFailed(c: *Connection, agent: *Agent, why: []const u8) bool {
        c.stale = false;
        c.problem = why;
        c.label = "not signed in";
        c.kept = if (agent.empty()) null else reload.pin(&agent.config);
        return false;
    }

    /// Everything that sends a request asks here first. False means don't
    /// send, and `explain` says why.
    fn ready(c: *Connection, agent: *Agent, saved: *Settings, ed: *tui.Editor) !bool {
        if (c.problem != null) return c.connect(agent, saved);
        if (!c.stale) return true;
        if (c.renewal == null) c.startRenewal(agent.gpa, agent);
        if (c.renewal == null) return c.renewalFailed(agent, "the sign-in expired and couldn't be renewed");
        if (c.pollRenewal(agent) == null) {
            interrupt.reset();
            interrupt.idle.store(false, .seq_cst);
            defer interrupt.idle.store(true, .seq_cst);
            try ed.beginOutput();
            ed.interrupt = interrupt.cancel;
            defer ed.interrupt = null;
            defer agent.out.finishTurn() catch {};
            try agent.out.beginRenewal();
            while (c.pollRenewal(agent) == null) {
                if (interrupt.requested()) return false;
                // The renewal prints nothing to stdout, so the pipe wakes this
                // when it ends. The second slot is the composer's.
                var fds: [2]posix.pollfd = @splat(.{ .fd = platform.fdOfHandle(c.renewal.?.child.stdout.?.handle), .events = posix.POLL.IN, .revents = 0 });
                try agent.out.poll(&fds, renewal_poll_ms);
            }
        }
        if (c.renewed.?) return c.takeRenewed(agent);
        const said = std.mem.trim(u8, c.renewal.?.errors.items, " \r\n");
        const why = if (said.len > 0) try c.auth.arena.dupe(u8, said) else "the sign-in couldn't be renewed in time; send the prompt again to retry";
        c.dropRenewal(agent);
        return c.renewalFailed(agent, why);
    }

    /// For lookups that can do without: true until the token is good.
    fn renewing(c: *Connection, agent: *Agent) bool {
        if (!c.stale) return false;
        if (agent.in_turn or !(c.pollRenewal(agent) orelse false)) return true;
        return !(c.takeRenewed(agent) catch false);
    }

    /// Moves to the saved selection. It was picked here, so it outranks
    /// the flags and variables the session was launched with.
    fn switchPicked(c: *Connection, agent: *Agent, saved: *Settings) !enum { none, switched, failed } {
        if (!c.pending) return .none;
        saved.load() catch return .failed;
        c.auth.store.load(c.auth.arena, c.auth.io) catch return .failed;
        const choice: Auth.Choice = .{
            .provider = saved.provider,
            .base_url = saved.base_url,
            .model = saved.model,
            .protocol = if (saved.base_url != null) saved.protocol else null,
            .mode = saved.mode,
            .thinking = saved.thinking,
            .thinking_levels = saved.thinking_levels,
        };
        if (c.problem != null) {
            c.pending = false;
            c.kept = null;
            c.choice = choice;
            return if (try c.connect(agent, saved)) .switched else .failed;
        }
        // Another model can be picked while the renewal is still running.
        c.auth.defer_renewal = c.stale;
        defer c.auth.defer_renewal = false;
        const config = c.auth.resolve(choice) catch |err| switch (err) {
            error.Auth => {
                c.pending = false;
                return .failed;
            },
            else => |e| return e,
        };
        c.moved = agent.switchModel(config) catch |err| switch (err) {
            error.UnexpectedCharacter, error.InvalidFormat, error.InvalidPort => {
                c.pending = false;
                return .failed;
            },
            else => |e| return e,
        };
        c.stale = c.auth.stale;
        if (!c.stale) c.dropRenewal(agent);
        c.pending = false;
        c.choice = choice;
        c.label = try label(c.auth.arena, &config);
        c.window = null;
        c.window_known = false;
        c.dropWindowJob(agent.gpa, agent);
        c.window_tried = false;
        return .switched;
    }

    /// Asks the provider's model list the first time `/context` needs it. A
    /// child does the request, so a silent endpoint costs a bounded wait
    /// rather than the session; a failed lookup is tried again next time.
    fn contextWindow(c: *Connection, gpa: Allocator, agent: *Agent) ?u64 {
        if (agent.usesAgy() or agent.usesVibe()) return agent.agy_window;
        if (c.window_known or c.problem != null or c.renewing(agent)) return c.window;
        c.lookUpWindow(gpa, agent) catch {};
        return c.window;
    }

    fn pollWindow(c: *Connection, gpa: Allocator, agent: *Agent) ?u64 {
        if (agent.usesAgy() or agent.usesVibe()) return agent.agy_window;
        if (c.window_known or c.problem != null or c.renewing(agent)) return c.window;
        if (!c.window_tried) {
            c.window_tried = true;
            c.window_deadline = tui.session.milliseconds() + window_job_ms;
            c.window_job = c.startWindowJob(gpa, agent) catch null;
        }
        if (c.window_job) |*job| {
            const finished = job.poll(gpa, agent.io) catch false;
            if (finished) |ok| {
                if (ok) c.keepWindow(job, agent);
                c.dropWindowJob(gpa, agent);
            } else if (tui.session.milliseconds() >= c.window_deadline) c.dropWindowJob(gpa, agent);
        }
        return c.window;
    }

    fn dropWindowJob(c: *Connection, gpa: Allocator, agent: *Agent) void {
        if (c.window_job) |*job| job.deinit(gpa, agent.io);
        c.window_job = null;
    }

    fn keepWindow(c: *Connection, job: *const Job, agent: *Agent) void {
        var lines = std.mem.splitScalar(u8, job.output.items, '\n');
        c.window = std.fmt.parseInt(u64, std.mem.trim(u8, lines.next() orelse "", " "), 10) catch null;
        c.window_known = true;
        // The same catalog reply may have named this model's thinking
        // levels. The cycle takes them over at once, since they're the
        // only list that can't be out of date.
        const published = thinking.decode(c.auth.arena, std.mem.trim(u8, lines.next() orelse "", " \r")) catch null;
        if (published) |levels| {
            agent.config.thinking_levels = levels;
            if (agent.pending_thinking) |*pending| pending.thinking_levels = levels;
        }
    }

    fn startWindowJob(c: *Connection, gpa: Allocator, agent: *Agent) !Job {
        // Credentials go through the pipe, never argv or the environment.
        var line: Writer.Allocating = .init(gpa);
        defer line.deinit();
        try std.json.Stringify.value(@import("../provider/auth.zig").WindowQuery.from(agent.config), .{}, &line.writer);
        var job = try Job.start(gpa, agent.io, c.auth.env, &.{"--sairen-window"});
        errdefer job.deinit(gpa, agent.io);
        try job.answer(agent.io, line.written());
        return job;
    }

    fn lookUpWindow(c: *Connection, gpa: Allocator, agent: *Agent) !void {
        // The composer's meter may already have this running. Waiting on
        // that child keeps `/context` to the one request it always made,
        // rather than asking the same endpoint twice at once.
        if (c.window_job == null) {
            c.window_tried = true;
            c.window_deadline = tui.session.milliseconds() + window_job_ms;
            c.window_job = try c.startWindowJob(gpa, agent);
        }
        const deadline = tui.session.milliseconds() + window_wait_ms;
        while (tui.session.milliseconds() < deadline and !interrupt.requested()) {
            if (try c.window_job.?.poll(gpa, agent.io)) |ok| {
                if (ok) c.keepWindow(&c.window_job.?, agent);
                c.dropWindowJob(gpa, agent);
                return;
            }
            var none: [0]posix.pollfd = .{};
            _ = try posix.poll(&none, window_poll_ms);
        }
        // A silent endpoint keeps its child: the meter's poll collects it
        // if it ever answers, and drops it at its own deadline.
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
        const config = c.auth.resolve(if (c.carried) |s| s.pinned.? else c.kept orelse saved.choose(c.choice)) catch |err| switch (err) {
            error.Auth => {
                c.problem = c.auth.message;
                return false;
            },
            else => |e| return e,
        };
        // A conversation whose sign-in died partway is still here.
        c.moved = (if (c.carried != null) fresh: {
            agent.connect(config) catch |err| break :fresh err;
            break :fresh Agent.Switch{};
        } else agent.switchModel(config)) catch |err| switch (err) {
            error.UnexpectedCharacter, error.InvalidFormat, error.InvalidPort => {
                c.problem = "the provider's endpoint isn't a valid URL";
                return false;
            },
            else => |e| return e,
        };
        if (c.carried) |s| try restoreConversation(agent, s);
        c.carried = null;
        c.kept = null;
        c.stale = false;
        c.dropRenewal(agent);
        c.label = try label(c.auth.arena, &config);
        c.problem = null;
        c.window = null;
        c.window_known = false;
        c.dropWindowJob(agent.gpa, agent);
        c.window_tried = false;
        return true;
    }

    fn explain(c: *const Connection, printer: *Printer) !void {
        if (c.problem == null) {
            try printer.commit(&.{.{ .text = "  Not sent: the sign-in is still being renewed. Send . to try again.", .style = dim }}, .words);
            try printer.ed.blankLine();
            return printer.w.flush();
        }
        try printer.commit(&.{
            .{ .text = marker_margin },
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

    /// Signed out there isn't a conversation to measure, so the meter
    /// stays off rather than sizing a placeholder.
    fn context(ctx: *anyopaque) ?u64 {
        const p: *WindowPoll = @ptrCast(@alignCast(ctx));
        return if (p.connection.problem != null) null else p.agent.contextTokens();
    }
};

/// Remembered for next time, unless the settings file can't be trusted.
fn togglePet(ed: *tui.Editor, saved: *Settings, broken: bool) void {
    const on = ed.pet == null;
    ed.showPet(on);
    ed.notice_bad = false;
    ed.notice = if (!on) "Pet hidden" else if (ed.term.options.mouse) "Pet on · click him to say hi" else "Pet on";
    const kept = if (broken) false else if (saved.setText(.pet, if (on) "on" else "off")) |_| true else |_| false;
    if (!kept) {
        ed.notice_bad = true;
        ed.notice = "Pet changed for this session only; settings couldn't be saved";
    }
}

pub fn run(gpa: Allocator, agent: *Agent, w: *Writer, connection: *Connection, first: []const u8, saved: *Settings, carried: ?reload.State, store: *sessions.Store, continued: bool) !void {
    var ed = try tui.Editor.init(gpa, w, prompt);
    ed.christmas(saved.christmasEnabled());
    ed.showPet(saved.petEnabled());
    // The overlay lives in the editor, so it opens from the same input
    // poll that runs during a turn. Work behind it never waits.
    var settings: SettingsOverlay = .{ .gpa = gpa, .saved = saved, .signed_out = connection.problem != null, .active_label = connection.label, .graphics = logos.graphics(connection.auth.env) };
    defer settings.deinit();
    var footer = Footer.init(gpa, connection.auth.env);
    defer footer.deinit();
    var goal: Goal = .{ .gpa = gpa };
    defer goal.deinit();
    var archiver: Archiver = .{ .store = store, .agent = agent, .ed = &ed, .goal = &goal };
    agent.archive = .{ .ctx = &archiver, .run = Archiver.run };
    defer agent.archive = null;
    // A signed-out resume needs its decoded history until login or replacement.
    var pending_resume: std.heap.ArenaAllocator = .init(gpa);
    defer pending_resume.deinit();
    var picker: sessions.Picker = .{ .arena = .init(gpa) };
    defer picker.deinit();
    var history: undo_mod.History = .init(gpa, agent.io, connection.auth.env, agent.out);
    defer history.deinit();
    var classifier = classifier_mod.Classifier.init(gpa, agent.io, connection.auth.env, classifier_mod.Config.fromSettings(
        saved.classifyEnabled(),
        saved.classifyProvider(),
        saved.classifyModel(),
        connection.auth.env,
    ));
    defer classifier.deinit();
    classifier.setActiveModel(agent.config.id, agent.config.model);
    classifier.setActiveEndpoint(agent.config.base_url, @tagName(agent.config.protocol));
    classifier.setTaskRole(saved.findRole("task") catch null);
    classifier.warm();
    agent.out.classifier = &classifier;
    defer agent.out.classifier = null;
    agent.before_tools = .{ .ctx = &history, .run = undo_mod.History.wait };
    defer agent.before_tools = null;
    var plan_warm: PlanWarm = .{ .gpa = gpa, .io = agent.io };
    defer plan_warm.deinit();
    var catalog_warm: CatalogWarm = .{ .gpa = gpa, .io = agent.io };
    defer catalog_warm.deinit();
    var background: BackgroundTasks = .{ .history = &history, .plans = &plan_warm, .catalog = &catalog_warm };
    agent.out.background = .{ .ctx = &background, .run = BackgroundTasks.tick };
    defer agent.out.background = null;
    history.begin();
    plan_warm.start(connection, agent);
    catalog_warm.start(connection);
    var layers: Review = .init(gpa, agent.io, connection.auth.env);
    defer layers.deinit();
    if (agent.inbox) |box| layers.me = box.id;
    var info: InfoPanel = .init(gpa);
    defer info.deinit();
    var side_panel: btw_mod.Panel = .init(gpa);
    defer side_panel.deinit();
    var router: ModalRouter = .{ .settings = settings.modal(), .overlay = &settings, .connection = connection, .agent = agent, .goal = &goal, .ed = &ed, .out = agent.out, .footer = &footer, .picker = &picker, .undo = &history.confirm, .review = &layers, .info = &info, .side = &side_panel, .plans = &plan_warm };
    ed.modal = router.modal();
    var thinking_cycle: ThinkingCycle = .{ .connection = connection, .agent = agent, .ed = &ed, .footer = &footer };
    ed.cycle = .{ .ctx = &thinking_cycle, .run = ThinkingCycle.run };
    var clipboard: image.Clipboard = .{ .gpa = gpa, .io = agent.io, .env = connection.auth.env, .dir = agent.images_dir };
    ed.images = clipboard.source();
    var hidden: secrets.Store = .{ .gpa = gpa, .io = agent.io, .base = connection.auth.env, .setting = &saved.secrets };
    defer hidden.deinit();
    secrets.active = &hidden;
    ed.secrets = hidden.filter();
    // Pictures for the transcript, in real pixels where the footer
    // logo already earns them and half-blocks everywhere else. The
    // store outlives every turn, because the journal's blocks point
    // into it when a resize lays the page out again.
    var files: image.Files = .{ .io = agent.io, .home = connection.auth.env.get("HOME") };
    var pictures = tui.Pictures.init(gpa, logos.graphics(connection.auth.env));
    pictures.loader = files.source();
    defer pictures.deinit();
    agent.out.pictures = &pictures;
    var icons: logos.Icons = .{ .gpa = gpa };
    defer icons.deinit();
    if (logos.graphics(connection.auth.env)) agent.out.icons = &icons;
    agent.out.images_dir = agent.images_dir;
    // Expanded prompts live here too, since `.` may resend one much later.
    var plugin_arena: std.heap.ArenaAllocator = .init(gpa);
    defer plugin_arena.deinit();
    ed.path_io = agent.io;
    ed.setChoices(try allChoices(plugin_arena.allocator(), agent.plugins.commands));
    var project_arena: std.heap.ArenaAllocator = .init(gpa);
    defer project_arena.deinit();
    var project = try Project.init(project_arena.allocator(), agent.io, connection.auth.env.get("HOME"));
    ed.chrome = .{
        .placeholder = "Ask cinnamon…",
        .project = project.path,
        .branch = project.branch(),
        .border_style = .{ .fg = tui.colors.accent },
        .footer_left = connection.label,
        .shell_style = .{ .fg = tui.colors.heading },
        .queue_style = .{ .fg = tui.colors.queued, .bold = true },
    };
    try footer.apply(&ed, connection, agent);
    if (connection.stale) connection.startRenewal(gpa, agent);
    interrupt.editor = &ed;
    agent.out.composer = &ed;
    agent.out.focus.registry = agent.inbox;
    if (carried == null) agent.out.focus.publish(.idle, &agent.out.tty.todo);
    agent.out.focus.tabs = !std.mem.eql(u8, connection.auth.env.get("SAIREN_TITLE") orelse "", "0");
    defer agent.out.focus.restore(w) catch {};
    // A step off the terminal's own background is too fine for 256 colours.
    if (theme.shading() == .rgb) {
        ed.term.options.background = true;
        agent.out.background_color = &ed.term.background;
    }
    agent.out.tty.typing.wpm = Typing.parse(connection.auth.env.get("SAIREN_WPM") orelse "") orelse Typing.default_wpm;
    ed.transcript = agent.out.transcript();
    ed.splash = agent.out.splash();
    ed.idle_panel = agent.out.idlePanel();
    agent.out.pin_io = agent.io;
    // Writes unfold on a click. Costs the terminal's wheel and selection
    // until one of them is used, so it can be turned off.
    if (!std.mem.eql(u8, connection.auth.env.get("SAIREN_MOUSE") orelse "", "0")) {
        ed.mouse(true);
        agent.out.io = agent.io;
    }
    var window_poll: WindowPoll = .{ .gpa = gpa, .connection = connection, .agent = agent };
    agent.compact_setting = &saved.compaction;
    defer agent.compact_setting = null;
    agent.out.window = .{ .ctx = &window_poll, .get = WindowPoll.get };
    agent.out.context = .{ .ctx = &window_poll, .get = WindowPoll.context };
    agent.out.setStats(saved.statsDisplay());
    var notifier: notify.Notifier = .{ .ed = &ed, .w = w, .channel = .detect(connection.auth.env), .cwd = project.cwd, .io = agent.io };
    try notifier.set(saved.notifyEnabled());
    agent.out.notifier = &notifier;
    interrupt.idle.store(true, .seq_cst);
    defer {
        agent.out.unpin() catch {};
        agent.out.pin_io = null;
        agent.out.composer = null;
        agent.out.background_color = null;
        agent.out.notifier = null;
        agent.out.forgetUploads();
        agent.out.pictures = null;
        agent.out.icons = null;
        agent.out.window = null;
        agent.out.context = null;
        connection.dropWindowJob(gpa, agent);
        connection.dropRenewal(agent);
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
    agent.out.file_links = .init(agent.io, connection.auth.env.get("HOME"), exe);
    const started_as = buildStamp(agent.io, exe);
    defer agent.out.file_links = null;
    try ed.beginOutput();
    if (carried != null and !continued) {
        // Clearing loses what's on screen in some terminals, so the old
        // transcript scrolls into history first.
        const rows = @max(1, tui.size().rows);
        try w.print("\x1b[{d};1H", .{rows});
        try w.splatByteAll('\n', rows);
    }
    try ed.clearScreen();
    try agent.out.banner();
    for (agent.plugins.problems) |problem| try printer.commit(&.{ .{ .text = marker_margin }, .{ .text = "✗ ", .style = .{ .fg = .red } }, .{ .text = problem } }, .words);
    if (agent.plugins.problems.len > 0 and !agent.rulesNoteWaiting()) try ed.blankLine();
    try tellRules(agent, &printer);
    try w.flush();

    // A prompt that failed before any reply was rolled back out of the
    // history, so `.` has to send it again rather than say "continue".
    // It borrows from the editor's history or the command line.
    var unsent: ?[]const u8 = null;
    agent.review_env = connection.auth.env;
    if (carried) |state| {
        // Not from a saved session: those hold none, and one that did could
        // set any variable it liked.
        if (!continued) for (state.secrets) |secret| {
            _ = try hidden.add(secret);
        };
        if (!continued) for (state.located) |item| try hidden.hide(item.spec, item.value);
        for (state.inputs) |line| try ed.remember(line);
        try ed.deferred.appendSlice(gpa, state.typed);
        unsent = state.unsent;
        try goal.restore(state.evidence_goal);
        var note_buf: [256]u8 = undefined;
        var note: []const u8 = if (continued) resumedNote(&note_buf, store) else reloadedNote(
            &note_buf,
            connection.auth.env.get(reload.from_build),
            if (started_as) |stamp| stamp[1] else null,
            std.Io.Timestamp.now(agent.io, .real).nanoseconds,
            state.history.len == 0,
        );
        if (connection.problem != null) {
            if (state.pinned != null) connection.carried = state;
            if (connection.carried) |*kept| {
                kept.secrets = &.{};
                kept.located = &.{};
            }
        } else restoreConversation(agent, state) catch |err| switch (err) {
            error.HistoryMismatch => {
                // What's saved stays as it was; this is another conversation.
                store.reset();
                goal.clear();
                note = "  This build couldn't read the conversation, so it starts empty.";
            },
            else => |e| return e,
        };
        try printer.commit(&.{.{ .text = note, .style = dim }}, .words);
        restoreFocus(agent, store, &goal, state.inputs);
        try goalRestored(&goal, &printer);
        try ed.blankLine();
        try w.flush();
    }
    if (connection.problem != null) {
        if (first.len > 0) {
            try ed.remember(first);
            unsent = first;
        }
        try connection.explain(&printer);
    } else if (first.len > 0 and !try connection.ready(agent, saved, &ed)) {
        try ed.remember(first);
        unsent = first;
        try footer.apply(&ed, connection, agent);
        try connection.explain(&printer);
    } else if (first.len > 0) {
        if (agent.empty()) store.entitle(first);
        if (!try turn(agent, &ed, &goal, &history, first)) unsent = first;
    }
    while (true) {
        if (connection.carried == null) _ = pending_resume.reset(.free_all);
        try keep(store, agent, connection, &ed, &printer, &goal);
        if (history.confirm.chosen) try undoNow(gpa, &history, agent, &goal, &printer);
        if (layers.chosen) try reviewNow(gpa, &layers, &history, agent, &goal, &printer);
        if (history.notice()) |why| {
            try printer.commit(&.{ .{ .text = "  /undo may miss changes: ", .style = dim }, .{ .text = why, .style = dim } }, .words);
            try ed.blankLine();
            try w.flush();
        }
        if (picker.chosen) |id| {
            picker.chosen = null;
            if (try reopen(&pending_resume, store, id, agent, connection, saved, &ed, &printer, &goal)) |state| {
                unsent = state.unsent;
                try footer.apply(&ed, connection, agent);
            }
        }
        // A pick made during the last turn lands here, and says so if it
        // couldn't.
        var switch_buf: [192]u8 = undefined;
        const switched_note: ?[]const u8 = switch (try connection.switchPicked(agent, saved)) {
            .none => null,
            .switched => switched: {
                try footer.apply(&ed, connection, agent);
                if (!connection.moved.cold) break :switched null;
                var buf: [160]u8 = undefined;
                break :switched std.fmt.bufPrint(&switch_buf, "  Model switched{s}", .{switchNote(&buf, connection.moved)}) catch unreachable;
            },
            .failed => "  Couldn't switch to the model you picked; /model tries again.",
        };
        if (switched_note) |text| {
            try printer.commit(&.{.{ .text = text, .style = dim }}, .words);
            try ed.blankLine();
            try w.flush();
        }
        try tellRules(agent, &printer);
        if (theme.setTerminalBackground(ed.term.background)) {
            if (saved.theme) |id| if (std.mem.eql(u8, id, theme.custom_id) and !settings.open) {
                _ = try ed.composeDraft(tui.size());
                ed.screen_dirty = true;
            };
        }
        if (!settings.open) {
            var theme_err: [256]u8 = undefined;
            switch (theme.refreshCustom(gpa, agent.io, connection.auth.env, &theme_err)) {
                .loaded => {
                    if (saved.theme) |id| if (std.mem.eql(u8, id, theme.custom_id)) {
                        _ = try ed.composeDraft(tui.size());
                        ed.screen_dirty = true;
                    };
                },
                .removed => {
                    if (saved.theme) |id| if (std.mem.eql(u8, id, theme.custom_id)) {
                        _ = try ed.composeDraft(tui.size());
                        ed.screen_dirty = true;
                    };
                },
                .invalid => |msg| {
                    try printer.commit(&.{ .{ .text = marker_margin }, .{ .text = "! ", .style = .{ .fg = .yellow } }, .{ .text = msg } }, .words);
                    try ed.blankLine();
                    try w.flush();
                },
                .unchanged => {},
            }
        }
        // The last turn or a `!` command may have switched branches.
        ed.chrome.?.branch = project.branch();
        // A Ctrl-C in a turn's tail may cancel nothing; it still counts.
        if (interrupt.requested()) {
            if (!interrupt.byKey()) ed.noteCtrlC();
            interrupt.reset();
            notifier.forget();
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
                if (!try connection.ready(agent, saved, &ed)) {
                    goal.state = .paused;
                    try ed.region().erase(w);
                    try footer.apply(&ed, connection, agent);
                    try connection.explain(&printer);
                    continue;
                }
                settings.signed_out = false;
                try footer.apply(&ed, connection, agent);
                if (agent.empty()) store.entitle(goal.objective);
                try goalTurn(gpa, agent, &ed, &goal, &history);
                continue;
            }
        }
        // The meter isn't tracked as the conversation grows, so this is
        // where a turn, `!` output or a reload reaches it.
        agent.out.refreshContext();
        ed.chrome.?.footer_right = switch (goal.state) {
            .none, .active => "",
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
                    const mail = try mailPrompt(plugin_arena.allocator(), messages, agent.inboxCommand());
                    const text = try agent.recent_edits.mail(plugin_arena.allocator(), mail);
                    if (!try connection.ready(agent, saved, &ed)) {
                        unsent = text;
                        try footer.apply(&ed, connection, agent);
                        try connection.explain(&printer);
                        continue;
                    }
                    unsent = if (try turnTyped(agent, &ed, &goal, &history, text, "", .{ .mail = messages })) null else text;
                    agent.mail_rounds += 1;
                    if (agent.mail_rounds == inbox.max_rounds) {
                        try printer.commit(&.{.{ .text = std.fmt.comptimePrint("  Messages started the last {d} turns. New messages wait until your next prompt.", .{inbox.max_rounds}), .style = dim }}, .words);
                        try ed.blankLine();
                        try w.flush();
                    }
                    continue;
                }
            }
        };
        try notifier.idle(&goal);
        const line = try ed.readLine() orelse return;
        if (try connection.switchPicked(agent, saved) == .switched) try footer.apply(&ed, connection, agent);
        agent.isolation = saved.isolation orelse .auto;
        _ = try agent.setSkills(saved.skillsChoice());
        if (settings.roles_changed and try agent.setRoles(try saved.rolesPrompt())) settings.roles_changed = false;
        if (settings.takePendingPrompt()) |setup_prompt| {
            defer gpa.free(setup_prompt);
            if (!try connection.ready(agent, saved, &ed)) {
                try footer.apply(&ed, connection, agent);
                try connection.explain(&printer);
                continue;
            }
            if (agent.empty()) store.entitle(setup_prompt);
            if (!try turnTyped(agent, &ed, &goal, &history, setup_prompt, setup_prompt, .user)) try ed.remember(setup_prompt);
            continue;
        }
        const text = std.mem.trim(u8, line, " \t\n");
        if (text.len == 0) continue;
        const local = command(text);
        const expanded = if (local != null and local.? == .unknown) try agent.plugins.expand(plugin_arena.allocator(), text) else null;
        // Keep explicit ./ command aliases, but other relative paths are prompts.
        const relative_path = local != null and local.? == .unknown and std.mem.startsWith(u8, text, "./");
        const verifying = local != null and local.? == .known and local.?.known == .verify;
        const theming = local != null and local.? == .known and local.?.known == .theme;
        if (if (!verifying and !theming and expanded == null and !relative_path) local else null) |input| {
            var cleared = false;
            if (input == .unknown) {
                try printer.commit(&.{
                    .{ .text = marker_margin },
                    .{ .text = "✗", .style = .{ .fg = .red } },
                    .{ .text = " Unknown command: " },
                    .{ .text = input.unknown },
                }, .none);
                try printer.commit(&.{.{ .text = "    Type /help to list commands.", .style = dim }}, .words);
            } else if (try localPin(agent.out, &ed, text)) {
                cleared = true;
            } else if (input.known == .settings or input.known == .login or input.known == .model) {
                // The editor normally claims these at Enter, before they can
                // reach scrollback. This keeps any other route an overlay.
                settings.signed_out = connection.problem != null;
                settings.active_label = connection.label;
                try settings.openText(text);
                cleared = true;
            } else if (input.known == .wpm) {
                const speed = &agent.out.tty.typing.wpm;
                var words = std.mem.tokenizeAny(u8, text, " \t");
                _ = words.next();
                const value = if (words.next()) |arg| Typing.parse(arg) else speed.*;
                var buf: [64]u8 = undefined;
                const note = if (value == null or words.next() != null) "  Usage: /wpm · " ++ Typing.range else blk: {
                    speed.* = value.?;
                    if (speed.* == 0) break :blk "  Reply speed: instant";
                    break :blk std.fmt.bufPrint(&buf, "  Reply speed: {d} WPM", .{speed.*}) catch unreachable;
                };
                try printer.commit(&.{.{ .text = note, .style = dim }}, .words);
            } else if (input.known == .mode) {
                try switchMode(connection, agent, saved, &printer, text);
                try footer.apply(&ed, connection, agent);
            } else if (input.known == .thinking) {
                try switchThinking(connection, agent, saved, &printer, text);
                try footer.apply(&ed, connection, agent);
            } else if (input.known == .shake or input.known == .compact or input.known == .handoff) {
                const start = std.mem.findAny(u8, text, " \t") orelse text.len;
                const focus = std.mem.trim(u8, text[start..], " \t");
                // Trimming is local; the other two ask the model.
                if (input.known != .shake and connection.problem == null and !agent.empty() and !try connection.ready(agent, saved, &ed)) {
                    try footer.apply(&ed, connection, agent);
                    try connection.explain(&printer);
                    continue;
                }
                const ready = try compactNow(agent, &ed, connection, &printer, input.known, focus, store, &goal);
                if (ready and input.known == .handoff) {
                    try ed.remember(if (focus.len == 0) "continue" else focus);
                    const sent = ed.history.items[ed.history.items.len - 1];
                    const prefix = "Handoff: ";
                    const topic = if (focus.len == 0) store.title() else sent;
                    const title = try std.mem.concat(gpa, u8, &.{ if (std.mem.startsWith(u8, topic, prefix)) "" else prefix, topic });
                    defer gpa.free(title);
                    store.reset();
                    store.entitle(title);
                    agent.out.focus.name(title);
                    agent.mail_rounds = 0;
                    unsent = sent;
                    if (try turn(agent, &ed, &goal, &history, sent)) unsent = null;
                }
                cleared = true;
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
                        const flag = objective[0 .. std.mem.findAny(u8, objective, " \t\n") orelse objective.len];
                        const required = kind == .goal and std.mem.eql(u8, flag, "--verify");
                        const review = kind == .goal and std.mem.eql(u8, flag, "--review");
                        const target = if (required or review) std.mem.trimStart(u8, objective[flag.len..], " \t\n") else objective;
                        if (target.len == 0) break :note if (review) "  Usage: /goal --review OBJECTIVE" else "  Usage: /goal --verify OBJECTIVE";
                        try goal.set(kind, target);
                        goal.evaluation.required = required;
                        if (review) goal.enableReview() else goal.enableEvidence(connection.auth.env);
                        if (goal.checks == null) goal.evaluation.capture(agent.io, goal.objective);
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
                        agent.out.focus.state = .paused;
                        goal.following = false;
                        break :note std.fmt.bufPrint(&note_buf, "  {s} paused. /{s} resume continues it.", .{ title, name }) catch unreachable;
                    },
                    .@"resume" => note: {
                        if (waiting) goal.@"resume"();
                        break :note if (goal.state == .none) "  Nothing to resume." else "";
                    },
                    .clear => note: {
                        const had = goal.state != .none;
                        goal.clear();
                        if (had) restoreFocus(agent, store, &goal, &.{});
                        break :note if (had) std.fmt.bufPrint(&note_buf, "  {s} cleared.", .{title}) catch unreachable else "  Nothing to clear.";
                    },
                };
                const show = std.mem.endsWith(u8, note, "\n");
                if (note.len > 0) {
                    var arena: std.heap.ArenaAllocator = .init(gpa);
                    defer arena.deinit();
                    const details = if (show and goal.checks != null) try goal.checks.?.summary(arena.allocator()) else "";
                    const clarified = if (show) try goal.clarificationStatus(arena.allocator()) else "";
                    try printer.commit(&.{ .{ .text = note, .style = dim }, .{ .text = if (show) goal.objective else "" }, .{ .text = if (show) goal.updates else "" }, .{ .text = clarified, .style = dim }, .{ .text = if (show) try goal.policy.status(arena.allocator()) else "", .style = dim }, .{ .text = details }, .{ .text = if (show) if (agent.budget) |b| b.goalStatus(&goal) else "" else "", .style = dim } }, .words);
                }
            } else if (std.mem.findAny(u8, text, " \t") != null) {
                try printer.commit(&.{ .{ .text = "  Usage: /" }, .{ .text = @tagName(input.known) } }, .none);
            } else switch (input.known) {
                .settings, .login, .model, .mode, .wpm, .thinking, .compact, .shake, .handoff, .goal, .verify, .theme, .autoresearch, .pin, .unpin, .modeling, .btw => unreachable,
                .@"resume" => if (picker.show(store)) |any| {
                    if (!any) try printer.commit(&.{.{ .text = "  No other saved conversations from this directory.", .style = dim }}, .words);
                } else |err| {
                    if (err == error.OutOfMemory) return err;
                    var why: [128]u8 = undefined;
                    try printer.commit(&.{ .{ .text = marker_margin }, .{ .text = "✗", .style = .{ .fg = .red } }, .{ .text = std.fmt.bufPrint(&why, " The saved conversations couldn't be listed ({t}).", .{err}) catch unreachable } }, .words);
                },
                .undo, .diff => {
                    var arena: std.heap.ArenaAllocator = .init(gpa);
                    defer arena.deinit();
                    const rows = if (input.known == .undo) try history.ask(arena.allocator()) else try history.diff(arena.allocator());
                    try showRows(&printer, rows);
                    cleared = rows.len == 0;
                },
                .review => {
                    var arena: std.heap.ArenaAllocator = .init(gpa);
                    defer arena.deinit();
                    layers.undoable = history.hopeful();
                    const rows = try layers.show(arena.allocator());
                    try showRows(&printer, rows);
                    cleared = rows.len == 0;
                },
                .new => {
                    store.reset();
                    agent.newConversation();
                    unsent = null;
                    goal.clear();
                    restoreFocus(agent, store, &goal, &.{});
                    connection.carried = null;
                    if (try connection.switchPicked(agent, saved) == .switched) try footer.apply(&ed, connection, agent);
                    agent.out.clearTodo();
                    agent.out.clearStats();
                    try ed.clearScreen();
                    // A rebuild since this process started takes over here.
                    const built = buildStamp(agent.io, exe);
                    if (built != null and !std.meta.eql(built, started_as)) {
                        var arena: std.heap.ArenaAllocator = .init(gpa);
                        defer arena.deinit();
                        const why = try restart(arena.allocator(), agent, &ed, connection, &goal, &history, exe, started_as, null, "");
                        try agent.out.banner();
                        try printer.commit(&.{ .{ .text = marker_margin }, .{ .text = "✗", .style = .{ .fg = .red } }, .{ .text = " Still on the old build: " }, .{ .text = why } }, .words);
                        cleared = false;
                    } else {
                        try agent.out.banner();
                        cleared = true;
                    }
                },
                .clear => {
                    try ed.clearScreen();
                    cleared = true;
                },
                .christmas => {
                    ed.christmas(ed.snow == null);
                    const note = if (ed.snow == null)
                        "  Christmas mode off."
                    else if (ed.term.options.mouse)
                        "  Christmas mode on. Hover over the snowbank to pack it, then drag the snowball."
                    else
                        "  Christmas mode on. Mouse reporting is off, so the snow will just pile up.";
                    try printer.commit(&.{.{ .text = note, .style = dim }}, .words);
                },
                .pet => togglePet(&ed, saved, settings.broken),
                .todo => {
                    const shown = agent.out.toggleTodo();
                    const note = if (shown)
                        (if (agent.out.todoCount() == 0) "  Task panel shown (no active tasks)." else "  Task panel shown.")
                    else
                        "  Task panel hidden.";
                    try printer.commit(&.{.{ .text = note, .style = dim }}, .none);
                },
                .workspace => try info.openWorkspace(agent.inbox),
                .context, .usage => {
                    // Captured, then wrapped as one canvas: the report
                    // shapes itself to the width, but its error lines and
                    // paths don't, and the anchor needs the row count.
                    var arena: std.heap.ArenaAllocator = .init(gpa);
                    defer arena.deinit();
                    const size = try ed.syncedScreen();
                    var captured: Writer.Allocating = .init(gpa);
                    defer captured.deinit();
                    const width = size.usable();
                    if (input.known == .usage) {
                        const ids = try plans.signedIn(arena.allocator(), &connection.auth.store, connection.auth.env, agent.config.id);
                        var loader = plan_warm.takeMatching(ids) orelse try plans.Loader.start(gpa, agent.io, connection.auth.env, ids);
                        defer loader.deinit(gpa, agent.io);
                        try loader.wait(gpa, agent.io);
                        const pending = try loader.pendingFlags(arena.allocator());
                        try usage.writePlansLive(arena.allocator(), &captured.writer, loader.plans, plans.clock(agent.io), pending);
                    } else if (agent.usesAgy() or agent.usesVibe()) {
                        try usage.writeAgy(arena.allocator(), &captured.writer, agent.agy_context, agent.agy_window);
                    } else {
                        var context = try agent.contextUse(arena.allocator());
                        context.window = connection.contextWindow(gpa, agent);
                        try usage.writeContext(arena.allocator(), &captured.writer, context, width);
                    }
                    try printer.commit(try usage.spans(arena.allocator(), captured.written()), .words);
                },
                .eval => {
                    if ((goal.state == .none and goal.evaluation.count == 0) or goal.kind != .goal) {
                        try printer.commit(&.{.{ .text = "  No current goal. Start one with /goal TEXT.", .style = dim }}, .words);
                    } else {
                        goal.evaluation.validate(agent.io);
                        const details = try goal.evaluationSummary(gpa);
                        defer gpa.free(details);
                        try printer.commit(&.{ .{ .text = if (goal.state == .none) "  Last goal checks" else "  Goal checks", .style = command_style }, .{ .text = details } }, .words);
                    }
                },
                .extensions => {
                    const set = agent.plugins;
                    try printer.commit(&.{.{ .text = "  Extensions", .style = .{ .fg = tui.colors.heading, .bold = true } }}, .words);
                    if (set.path.len == 0) {
                        try printer.commit(&.{.{ .text = "  Plugins are disabled for this session.", .style = dim }}, .words);
                    } else {
                        var listing: Writer.Allocating = .init(gpa);
                        defer listing.deinit();
                        _ = try @import("../config/plugins.zig").report(set, &listing.writer, &listing.writer);
                        if (set.plugins.len > 0 or set.problems.len > 0)
                            try printer.commit(&.{ .{ .text = "  " }, .{ .text = set.path, .style = dim } }, .words);
                        try printer.commit(&.{.{ .text = std.mem.trimEnd(u8, listing.written(), "\n") }}, .words);
                        try printer.commit(&.{.{ .text = "  Use /reload to pick up changes.", .style = dim }}, .words);
                    }
                },
                .help => {
                    var names: [commands.len][20]u8 = undefined;
                    var spans: [2 + commands.len * 2 + 1]tui.Span = undefined;
                    spans[0] = .{ .text = "\n" };
                    spans[1] = .{ .text = "  Commands\n", .style = .{ .fg = tui.colors.heading, .bold = true } };
                    for (choices[0..commands.len], 0..) |item, i| {
                        // One long name runs past the column rather than
                        // widening it, which would wrap narrow terminals.
                        spans[2 + i * 2] = .{ .text = std.fmt.bufPrint(&names[i], "{s}  {s:<10} ", .{ if (i > 0) "\n" else "", item.text }) catch unreachable, .style = command_style };
                        spans[3 + i * 2] = .{ .text = item.description };
                    }
                    spans[spans.len - 1] = .{ .text = help_notes, .style = dim };
                    try printer.commit(&spans, .words);
                    if (agent.plugins.commands.len > 0) {
                        try printer.commit(&.{.{ .text = "\n  From plugins", .style = .{ .fg = tui.colors.heading, .bold = true } }}, .words);
                        for (agent.plugins.commands) |cmd| try printer.commit(&.{ .{ .text = "  /", .style = command_style }, .{ .text = cmd.name, .style = command_style }, .{ .text = "  " }, .{ .text = cmd.description } }, .words);
                    }
                },
                .reload => {
                    var arena: std.heap.ArenaAllocator = .init(gpa);
                    defer arena.deinit();
                    const why = try restart(arena.allocator(), agent, &ed, connection, &goal, &history, exe, started_as, unsent, if (store.id) |*id| id else "");
                    try printer.commit(&.{ .{ .text = marker_margin }, .{ .text = "✗", .style = .{ .fg = .red } }, .{ .text = " Not reloaded: " }, .{ .text = why } }, .words);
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
            if (agent.empty()) store.entitle(text);
            try runShell(gpa, agent, &ed, &history, cmd);
            continue;
        }
        const sent = if (continues(text)) unsent orelse resume_text: {
            if (goal.waiting()) {
                goal.@"resume"();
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
        if (!verifying and !theming) unsent = sent;
        agent.mail_rounds = 0;
        if (theming) {
            const start = std.mem.findAny(u8, sent, " \t") orelse sent.len;
            const arg = std.mem.trim(u8, sent[start..], " \t");
            if (arg.len == 0) {
                settings.signed_out = connection.problem != null;
                settings.active_label = connection.label;
                try settings.openText("/settings theme");
                continue;
            }
            if (std.mem.findAny(u8, arg, " \t") == null and theme.known(arg)) {
                var theme_err: [256]u8 = undefined;
                if (std.mem.eql(u8, arg, theme.custom_id) and theme.custom() == null) {
                    _ = theme.loadCustom(gpa, agent.io, connection.auth.env, &theme_err);
                }
                if (std.mem.eql(u8, arg, theme.custom_id) and theme.custom() == null) {
                    const tpath = try theme.path(plugin_arena.allocator(), connection.auth.env);
                    try printer.commit(&.{
                        .{ .text = "  No custom theme at ", .style = dim },
                        .{ .text = tpath },
                        .{ .text = " yet. Run /theme to build one or /theme <description> to vibe one up.", .style = dim },
                    }, .words);
                    try ed.blankLine();
                    try w.flush();
                    continue;
                }
                _ = saved.setText(.theme, arg) catch {
                    try printer.commit(&.{ .{ .text = marker_margin }, .{ .text = "✗ ", .style = .{ .fg = .red } }, .{ .text = saved.message } }, .words);
                    try ed.blankLine();
                    try w.flush();
                    continue;
                };
                theme.use(theme.find(arg));
                _ = try ed.composeDraft(tui.size());
                ed.screen_dirty = true;
                try printer.commit(&.{ .{ .text = "  Theme ", .style = dim }, .{ .text = theme.nameOf(arg) } }, .words);
                try ed.blankLine();
                try w.flush();
                continue;
            }
            unsent = sent;
        }
        try ed.blankLine();
        if (!try connection.ready(agent, saved, &ed)) {
            try footer.apply(&ed, connection, agent);
            try connection.explain(&printer);
            continue;
        }
        settings.signed_out = false;
        try footer.apply(&ed, connection, agent);
        try tellRules(agent, &printer);
        if (theming) {
            _ = theme.setTerminalBackground(ed.term.background);
            const start = std.mem.findAny(u8, sent, " \t") orelse sent.len;
            const vibe = std.mem.trim(u8, sent[start..], " \t");
            const tpath = try theme.path(plugin_arena.allocator(), connection.auth.env);
            const request = try themeVibePromptFor(
                plugin_arena.allocator(),
                tpath,
                vibe,
                theme.terminalBackground(),
                theme.parseColorFgBg(connection.auth.env.get("COLORFGBG")),
            );
            if (agent.empty()) store.entitle(sent);
            if (try turnTyped(agent, &ed, &goal, &history, request, sent, .user)) {
                unsent = null;
                var theme_err: [256]u8 = undefined;
                switch (theme.refreshCustom(gpa, agent.io, connection.auth.env, &theme_err)) {
                    .loaded => |t| {
                        _ = saved.setText(.theme, theme.custom_id) catch {};
                        theme.use(t);
                        _ = try ed.composeDraft(tui.size());
                        ed.screen_dirty = true;
                        const term_bg = theme.terminalBackground();
                        const report = theme.wcagEffective(t, term_bg);
                        var note_buf: [160]u8 = undefined;
                        if (term_bg) |tbg| if (theme.polarityMismatch(t.base, tbg)) {
                            var tbg_hex: [7]u8 = undefined;
                            const note = std.fmt.bufPrint(&note_buf, " · {t} theme on {t} terminal {s}", .{
                                theme.polarityOf(t.base),
                                theme.polarityOf(tbg),
                                theme.formatHex(tbg, &tbg_hex),
                            }) catch "";
                            try printer.commit(&.{ .{ .text = "  Theme ", .style = dim }, .{ .text = t.name }, .{ .text = " applied", .style = dim }, .{ .text = note, .style = .{ .fg = .yellow } } }, .words);
                            try ed.blankLine();
                            try w.flush();
                            continue;
                        };
                        const note = if (report.passesAA())
                            std.fmt.bufPrint(&note_buf, " · WCAG {s} (min {d:.1}:1)", .{ report.grade(), report.worstRatio() }) catch ""
                        else
                            std.fmt.bufPrint(&note_buf, " · WCAG fail: {s} {d:.1}:1 (need 4.5)", .{ report.worstName(), report.worstRatio() }) catch "";
                        try printer.commit(&.{ .{ .text = "  Theme ", .style = dim }, .{ .text = t.name }, .{ .text = " applied", .style = dim }, .{ .text = note, .style = if (report.passesAA()) dim else .{ .fg = .yellow } } }, .words);
                        try ed.blankLine();
                        try w.flush();
                    },
                    .invalid => |msg| {
                        try printer.commit(&.{ .{ .text = marker_margin }, .{ .text = "✗ ", .style = .{ .fg = .red } }, .{ .text = msg } }, .words);
                        try ed.blankLine();
                        try w.flush();
                    },
                    .unchanged => {},
                    .removed => {},
                }
            }
            continue;
        }
        if (verifying) {
            const start = std.mem.findAny(u8, sent, " \t") orelse sent.len;
            const focus = std.mem.trim(u8, sent[start..], " \t");
            if (focus.len == 0 and agent.empty() and goal.state == .none) {
                try printer.commit(&.{.{ .text = "  Usage: /verify WHAT TO CHECK", .style = dim }}, .words);
                try w.flush();
                continue;
            }
            const request = try std.mem.concat(gpa, u8, &.{
                verify_prompt,
                if (focus.len > 0) focus else if (goal.state != .none) goal.objective else "the most recent task in this conversation",
            });
            defer gpa.free(request);
            if (agent.empty()) store.entitle(sent);
            _ = try turnTyped(agent, &ed, &goal, &history, request, sent, .verify);
            continue;
        }
        // The answer a blocked goal was waiting for.
        if (goal.state == .blocked) goal.activate();
        if (agent.empty()) store.entitle(sent);
        if (try turn(agent, &ed, &goal, &history, sent)) unsent = null;
    }
}

/// AGENTS.md is read whenever the session connects, so this comes up at
/// the start and after a reconnect.
fn tellRules(agent: *Agent, printer: *Printer) !void {
    const note = agent.takeRulesNote() orelse return;
    try printer.commit(&.{ .{ .text = marker_margin }, .{ .text = "! ", .style = .{ .fg = .yellow } }, .{ .text = note } }, .words);
    try printer.ed.blankLine();
    try printer.w.flush();
}

/// Saves the conversation if the last turn added to it. A full disk
/// shouldn't end the session, so a failure is said once.
fn keep(store: *sessions.Store, agent: *Agent, connection: *Connection, ed: *tui.Editor, printer: *Printer, goal: *const Goal) !void {
    if (connection.problem != null or agent.empty()) return;
    store.save(snapshot(agent, ed, goal)) catch |err| {
        if (store.warned) return;
        store.warned = true;
        var buf: [128]u8 = undefined;
        try printer.commit(&.{.{ .text = std.fmt.bufPrint(&buf, "  This conversation couldn't be saved ({t}), so it can't be resumed later.", .{err}) catch unreachable, .style = dim }}, .words);
        try ed.blankLine();
        try printer.w.flush();
    };
}

fn restoreConversation(agent: *Agent, state: reload.State) !void {
    try agent.restore(state.history, state.next_id);
    if (!agent.empty()) {
        agent.recent_edits = state.recent_edits;
        agent.publishEdits();
    }
}

test "recent edits follow only a successful, nonempty history restore" {
    const testing = std.testing;
    var agent: Agent = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .provider = undefined,
        .out = undefined,
        .config = undefined,
        .depth = 0,
        .prompt_cache_routing = false,
        .stats_dir = null,
        .stats_id = @splat(0),
        .body = .init(testing.allocator),
        .prefix_len = 1,
        .scratch = .init(testing.allocator),
    };
    defer agent.deinit();
    try agent.body.writer.writeAll("[");
    var state: reload.State = .{ .history = "{}" };
    state.recent_edits.remember(&.{"a.zig"}, 1);
    try restoreConversation(&agent, state);
    try testing.expectEqual(1, agent.recent_edits.count);
    try restoreConversation(&agent, .{ .history = "{}" });
    try testing.expectEqual(0, agent.recent_edits.count);
    try restoreConversation(&agent, state);
    state.history = ",{}";
    try testing.expectError(error.HistoryMismatch, restoreConversation(&agent, state));
    try testing.expectEqual(0, agent.recent_edits.count);
    state.history = "";
    try restoreConversation(&agent, state);
    try testing.expectEqual(0, agent.recent_edits.count);
}

fn goalRestored(goal: *const Goal, printer: *Printer) !void {
    if (goal.checks != null) try printer.commit(&.{.{ .text = "  Evidence goal restored paused. Previous passes need fresh checks. /goal shows requirements; /goal resume continues.", .style = dim }}, .words);
}

fn snapshot(agent: *Agent, ed: *const tui.Editor, goal: *const Goal) reload.State {
    var pinned = reload.pin(&agent.config);
    pinned.thinking = agent.thinkingLevel();
    const inputs = ed.history.items;
    return .{
        .pinned = pinned,
        .history = agent.history(),
        .next_id = agent.next_id,
        .recent_edits = agent.recent_edits,
        .inputs = inputs[inputs.len -| 200..],
        .evidence_goal = goal.snapshot(),
    };
}

fn showRows(printer: *Printer, rows: []const undo_mod.Row) !void {
    for (rows) |row| switch (row) {
        .line => |spans| try printer.commit(spans, .words),
        .card => |card| try printer.out.diffCard(card.text, card.full),
    };
}

/// Enter in `/undo`. The note waits in the conversation for the next
/// prompt, so it costs no turn.
fn undoNow(gpa: Allocator, history: *undo_mod.History, agent: *Agent, goal: *Goal, printer: *Printer) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    // A signal at an idle prompt exits, which here would be partway.
    interrupt.idle.store(false, .seq_cst);
    defer interrupt.idle.store(true, .seq_cst);
    var note: []const u8 = "";
    try showRows(printer, try history.apply(arena.allocator(), &note));
    // Evidence was gathered on the files as they were.
    if (note.len > 0) goal.invalidateChecks();
    if (note.len > 0 and !agent.empty()) try agent.addContext(note);
    try printer.ed.blankLine();
    try printer.w.flush();
}

/// Enter in `/review`. It's recorded the way a turn is, so `/undo` covers it,
/// and the note waits for the next prompt.
fn reviewNow(gpa: Allocator, review: *Review, history: *undo_mod.History, agent: *Agent, goal: *Goal, printer: *Printer) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    interrupt.reset();
    interrupt.idle.store(false, .seq_cst);
    defer interrupt.idle.store(true, .seq_cst);
    const a = arena.allocator();
    var note: []const u8 = "";
    var changed: std.ArrayList([]const u8) = .empty;
    // The one before has to be recorded first, to tell the two apart.
    history.close();
    const earlier = history.recorded;
    {
        history.turnBegin();
        defer history.turnEnd();
        undo_mod.History.wait(history);
        try showRows(printer, try review.apply(a, &note, &changed));
    }
    // Said only once it's known to be true.
    if (changed.items.len > 0) {
        const missing = try history.uncovered(a, earlier, changed.items);
        const text = if (missing.len == 0) "/undo takes this back." else if (missing.len == changed.items.len) "/undo can't take this back." else text: {
            var list: std.ArrayList(u8) = .empty;
            for (missing[0..@min(missing.len, 20)], 0..) |path, i| try list.print(a, "{s}{s}", .{ if (i > 0) ", " else "", try @import("../core/snapshot.zig").shown(a, path) });
            break :text try std.fmt.allocPrint(a, "/undo takes this back, except {d}: {s}", .{ missing.len, list.items });
        };
        try showRows(printer, try @import("review.zig").message(a, text));
    }
    if (note.len > 0) goal.invalidateChecks();
    if (note.len > 0 and !agent.empty()) try agent.addContext(note);
    try printer.ed.blankLine();
    try printer.w.flush();
}

/// Compaction can happen in the middle of a turn, so the agent asks.
const Archiver = struct {
    store: *sessions.Store,
    agent: *Agent,
    ed: *tui.Editor,
    goal: *const Goal,

    fn run(ctx: *anyopaque) bool {
        const self: *Archiver = @ptrCast(@alignCast(ctx));
        return self.store.archive(snapshot(self.agent, self.ed, self.goal)) catch |err| {
            self.agent.out.warn("the full conversation couldn't be saved ({t})", .{err});
            return false;
        };
    }
};

/// Runs like a turn so Esc stops it and typing ahead works. Return true
/// only when the requested context change succeeded.
fn compactNow(agent: *Agent, ed: *tui.Editor, connection: *Connection, printer: *Printer, action: Command, focus: []const u8, store: *sessions.Store, goal: *const Goal) !bool {
    const refusal: ?[]const u8 = if (connection.problem != null or agent.empty())
        if (action == .handoff) "  Nothing to hand off yet." else "  Nothing to compact yet."
    else if (action == .handoff and (!store.saving or store.dir == null))
        "  Handoff needs session saving so the original can be resumed."
    else if (std.mem.eql(u8, agent.config.id, @import("../provider/muse.zig").id))
        "  Muse Code manages its own context."
    else if (std.mem.eql(u8, agent.config.id, @import("../provider/antigravity.zig").id))
        "  Antigravity manages its own context."
    else
        null;
    try ed.blankLine();
    if (refusal) |text| {
        try printer.commit(&.{.{ .text = text, .style = dim }}, .words);
        try ed.blankLine();
        try printer.w.flush();
        return false;
    }
    interrupt.reset();
    interrupt.idle.store(false, .seq_cst);
    defer interrupt.idle.store(true, .seq_cst);
    defer agent.out.finishTurn() catch {};
    // `focus` borrows from the submitted line, which typing doesn't touch.
    try ed.beginOutput();
    ed.interrupt = interrupt.cancel;
    defer ed.interrupt = null;
    try agent.out.beginTurn();
    if (action == .shake) {
        if (try agent.shake(null)) return true;
        try agent.out.emit(.{ .notice = "no large older tool results to trim" });
        return false;
    }
    if (action == .handoff) {
        store.save(snapshot(agent, ed, goal)) catch |err| {
            agent.out.warn("handoff canceled: could not save the original ({t})", .{err});
            return false;
        };
    }
    const result = if (action == .handoff)
        agent.handoff(focus)
    else if (std.mem.eql(u8, focus, "auto"))
        agent.compactAutoNow()
    else
        agent.compact(focus, false);
    result catch |err| {
        switch (err) {
            error.Interrupted => try agent.out.emit(.{ .notice = "interrupted; the conversation is unchanged" }),
            error.Provider => try agent.out.emit(.{ .@"error" = agent.provider.message }),
            error.TooShort => try agent.out.emit(.{ .notice = "the conversation is too short to gain from compacting" }),
            else => |e| return e,
        }
        return false;
    };
    return true;
}

fn restoreFocus(agent: *Agent, store: *const sessions.Store, goal: *const Goal, inputs: []const []const u8) void {
    const task = &agent.out.focus;
    var latest: []const u8 = "";
    var i = inputs.len;
    while (i > 0) {
        i -= 1;
        if (steerable(inputs[i])) {
            latest = inputs[i];
            break;
        }
    }
    task.prompt(latest);
    task.name(if (goal.state != .none) goal.objective else if (store.title_len > 0) store.title() else if (!agent.empty()) latest else "");
    task.state = switch (goal.state) {
        .blocked => .waiting,
        .paused => .paused,
        else => .idle,
    };
    task.publish(task.state, &agent.out.tty.todo);
    task.title(agent.out.out, task.state) catch {};
}

fn resumedNote(buf: []u8, store: *const sessions.Store) []const u8 {
    return std.fmt.bufPrint(buf, "  Resumed: {s}", .{store.title()}) catch unreachable;
}

/// Moves this session to a saved conversation. Null leaves it where it was.
fn reopen(pending: *std.heap.ArenaAllocator, store: *sessions.Store, id: sessions.Id, agent: *Agent, connection: *Connection, saved: *Settings, ed: *tui.Editor, printer: *Printer, goal: *Goal) !?struct { unsent: ?[]const u8 } {
    var scratch: std.heap.ArenaAllocator = .init(agent.gpa);
    defer scratch.deinit();
    const state = store.openForSwitch(scratch.allocator(), connection.auth.arena, id) catch |err| {
        if (err == error.OutOfMemory) return err;
        const why = if (err == error.InUse) "it's open in another terminal" else "its file couldn't be read";
        try printer.commit(&.{ .{ .text = marker_margin }, .{ .text = "✗", .style = .{ .fg = .red } }, .{ .text = " Not resumed: " }, .{ .text = why } }, .words);
        try ed.blankLine();
        try printer.w.flush();
        return null;
    };
    agent.newConversation();
    agent.out.clearTodo();
    agent.out.clearStats();
    try ed.clearScreen();
    try agent.out.banner();
    for (state.inputs) |line| try ed.remember(line);
    connection.pending = false;
    connection.carried = state;
    try goal.restore(state.evidence_goal);
    var buf: [256]u8 = undefined;
    var note = resumedNote(&buf, store);
    const connected = connection.connect(agent, saved) catch |err| switch (err) {
        error.HistoryMismatch => empty: {
            note = "  This build couldn't read the conversation, so it starts empty.";
            store.reset();
            goal.clear();
            connection.carried = null;
            break :empty try connection.connect(agent, saved);
        },
        else => |e| return e,
    };
    try printer.commit(&.{.{ .text = note, .style = dim }}, .words);
    restoreFocus(agent, store, goal, state.inputs);
    try goalRestored(goal, printer);
    try ed.blankLine();
    if (!connected) try connection.explain(printer);
    try printer.w.flush();
    // remember and restore copy their input. Only a pending login borrows it.
    _ = pending.reset(.free_all);
    if (connection.carried != null) std.mem.swap(std.heap.ArenaAllocator, pending, &scratch);
    return .{ .unsent = state.unsent };
}

const BuildStamp = struct { std.Io.File.INode, i96, u64 };

/// What to say after a reload: whether the build changed, and how old the
/// one now running is. A sender that didn't name its build predates this.
fn reloadedNote(buf: []u8, from: ?[]const u8, built: ?i96, now: i96, empty: bool) []const u8 {
    const same = if (from) |text| if (built) |at| (std.fmt.parseInt(i96, text, 10) catch null) == at else false else false;
    var age_buf: [48]u8 = undefined;
    const age = if (built) |at| age: {
        const minutes: u64 = @intCast(@max(0, @divFloor(now - at, std.time.ns_per_min)));
        break :age if (minutes == 0)
            " installed just now"
        else if (minutes < 120)
            std.fmt.bufPrint(&age_buf, " installed {d} min ago", .{minutes}) catch unreachable
        else if (minutes < 48 * 60)
            std.fmt.bufPrint(&age_buf, " installed {d} h ago", .{minutes / 60}) catch unreachable
        else
            std.fmt.bufPrint(&age_buf, " installed {d} days ago", .{minutes / (24 * 60)}) catch unreachable;
    } else "";
    const rest = if (empty) "New conversation." else "The conversation continues.";
    return std.fmt.bufPrint(buf, "  {s}{s}. {s}", .{ if (same) "Reloaded · same build," else "Updated · now on the build", age, rest }) catch unreachable;
}

test "a reload says whether the build changed" {
    var buf: [256]u8 = undefined;
    const minute = std.time.ns_per_min;
    try std.testing.expectEqualStrings("  Updated · now on the build installed 3 min ago. New conversation.", reloadedNote(&buf, "1", 2, 2 + 3 * minute, true));
    try std.testing.expectEqualStrings("  Reloaded · same build, installed just now. The conversation continues.", reloadedNote(&buf, "2", 2, 3, false));
    try std.testing.expectEqualStrings("  Updated · now on the build installed 2 h ago. The conversation continues.", reloadedNote(&buf, null, 0, 125 * minute, false));
}

/// Which build is on disk. Null when it can't be read, such as halfway
/// through an install.
fn buildStamp(io: std.Io, exe: []const u8) ?BuildStamp {
    const stat = std.Io.Dir.cwd().statFile(io, exe, .{}) catch return null;
    return .{ stat.inode, stat.mtime.nanoseconds, stat.size };
}

/// What a switch did to the conversation, to follow "switched".
fn switchNote(buf: []u8, moved: Agent.Switch) []const u8 {
    if (!moved.cold) return "";
    const how = if (moved.as_text) " · conversation carried over as text" else "";
    if (moved.freed < 500) return std.fmt.bufPrint(buf, " · prompt cache starts over{s}", .{how}) catch unreachable;
    return std.fmt.bufPrint(buf, " · prompt cache starts over{s} · ~{d}k fewer tokens", .{ how, (moved.freed + 500) / 1000 }) catch unreachable;
}

/// Hands the session to the binary on disk. Returning at all means it
/// didn't happen, with the reason; the session carries on as it was.
fn restart(arena: Allocator, agent: *Agent, ed: *tui.Editor, connection: *Connection, goal: *const Goal, history: *undo_mod.History, exe: []const u8, started_as: ?BuildStamp, unsent: ?[]const u8, session: []const u8) ![]const u8 {
    // Ctrl-C at an idle prompt exits; here it would take the session along.
    interrupt.idle.store(false, .seq_cst);
    defer interrupt.idle.store(true, .seq_cst);
    if (try reload.refusal(arena, agent.io, exe)) |why| return why;
    var state: reload.State = connection.carried orelse .{
        .pinned = if (connection.problem == null) reload.pin(&agent.config) else connection.kept,
        .history = agent.history(),
        .next_id = agent.next_id,
        .recent_edits = agent.recent_edits,
    };
    if (state.pinned) |*pinned| pinned.thinking = agent.thinkingLevel();
    if (secrets.active) |hidden| {
        state.secrets = hidden.items.items;
        state.located = hidden.located.items;
    }
    state.inputs = ed.history.items;
    state.unsent = unsent;
    state.session = session;
    state.evidence_goal = goal.snapshot();
    state.typed = try std.mem.concat(arena, u8, &.{ ed.term.bytes[ed.term.head..ed.term.tail], ed.deferred.items[ed.deferred_at..] });
    const fd = try reload.store(arena, agent.io, state);
    defer _ = linux.close(fd);
    connection.dropWindowJob(agent.gpa, agent);
    if (agent.out.servers) |servers| servers.stop();
    history.stop();
    // The next process captures these settings as the ones to restore.
    ed.term.stop();
    ed.restore();
    var env = try connection.auth.env.clone(arena);
    if (started_as) |stamp| try env.put(reload.from_build, try std.fmt.allocPrint(arena, "{d}", .{stamp[1]})) else _ = env.swapRemove(reload.from_build);
    reload.exec(arena, agent.io, exe, fd, connection.choice, &env) catch |err| {
        @import("platform").dropStash(agent.io, fd);
        try ed.beginOutput();
        return std.fmt.allocPrint(arena, "{s} doesn't start ({t})", .{ exe, err });
    };
    unreachable;
}

pub fn label(arena: Allocator, config: *const @import("../provider/auth.zig").Config) ![]const u8 {
    return labelLevel(arena, config, config.thinking);
}

fn labelLevel(arena: Allocator, config: *const @import("../provider/auth.zig").Config, level: thinking.Level) ![]const u8 {
    return suffix(arena, try std.fmt.allocPrint(arena, "{s}/{s}", .{ config.id, config.model }), config, level);
}

/// The level always shows where there is one to choose, auto included:
/// a key that cycles something invisible isn't much use, and auto means
/// different things on different providers.
fn suffix(arena: Allocator, name: []const u8, config: *const @import("../provider/auth.zig").Config, level: thinking.Level) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, name);
    if (config.thinkingLevels().len > 0) try out.print(arena, " · {t}", .{level});
    if (config.mode != .none) try out.print(arena, " · {s}", .{config.mode.name()});
    return out.items;
}

/// Shift-Tab in the composer. The draft doesn't move, the footer says
/// where the level landed, and a turn already running keeps the level
/// it started with.
const ThinkingCycle = struct {
    connection: *Connection,
    agent: *Agent,
    ed: *tui.Editor,
    footer: *Footer,
    notice_buf: [192]u8 = undefined,

    fn run(ctx: *anyopaque, back: bool) ?[]const u8 {
        const self: *ThinkingCycle = @ptrCast(@alignCast(ctx));
        const c = self.connection;
        if (c.problem != null) return "Sign in first; thinking belongs to a model";
        const levels = self.agent.config.thinkingLevels();
        if (levels.len == 0)
            return std.fmt.bufPrint(&self.notice_buf, "{s} documents no thinking control for {s}", .{ self.agent.config.id, self.agent.config.chosenModel() }) catch "No thinking control here";
        const level = thinking.cycle(levels, self.agent.thinkingLevel(), back);
        const next = c.auth.withThinking(self.agent.config, level) catch return c.auth.message;
        const now = self.agent.setThinking(next) catch return "Couldn't switch thinking";
        c.choice.thinking = level;
        c.label = labelLevel(c.auth.arena, &self.agent.config, level) catch c.label;
        self.footer.apply(self.ed, c, self.agent) catch {};
        const config = &self.agent.config;
        return switchNotice(&self.notice_buf, level, now, thinking.clearsCache(config.id, config.wire(), config.chosenModel()));
    }
};

/// `/thinking` reports, `/thinking LEVEL` switches this session, and
/// Shift-Tab does the same thing without leaving the draft.
fn switchThinking(c: *Connection, agent: *Agent, saved: *Settings, printer: *Printer, text: []const u8) !void {
    if (c.problem != null and !try c.connect(agent, saved)) return c.explain(printer);
    const arena = c.auth.arena;
    const config = &agent.config;
    var words = std.mem.tokenizeAny(u8, text, " \t");
    _ = words.next();
    const levels = config.thinkingLevels();
    const offers = try thinking.list(arena, levels);
    const word = words.next() orelse {
        const note = if (levels.len == 0)
            try std.fmt.allocPrint(arena, "  {s} documents no thinking control for {s}.", .{ config.id, config.chosenModel() })
        else
            try std.fmt.allocPrint(arena, "  Thinking: {t}. {s}/{s} offers: {s}. Shift-Tab cycles it in the composer; /model saves a level.", .{ agent.thinkingLevel(), config.id, config.chosenModel(), offers });
        return printer.commit(&.{.{ .text = note }}, .words);
    };
    const wanted = thinking.Level.parse(word);
    if (wanted == null or words.next() != null) {
        const note = try std.fmt.allocPrint(arena, "  Usage: /thinking [level] · offered here: {s}", .{offers});
        return printer.commit(&.{.{ .text = note }}, .words);
    }
    const next = c.auth.withThinking(config.*, wanted.?) catch |err| switch (err) {
        error.Auth => return printer.commit(&.{ .{ .text = marker_margin }, .{ .text = "✗ ", .style = .{ .fg = .red } }, .{ .text = c.auth.message } }, .words),
        else => |e| return e,
    };
    _ = try agent.setThinking(next);
    c.choice.thinking = next.thinking;
    c.label = try labelLevel(arena, &agent.config, next.thinking);
    const clears = thinking.clearsCache(config.id, config.wire(), config.chosenModel());
    const note = try std.fmt.allocPrint(arena, "  {s}{s}", .{
        c.label,
        if (clears) " · discards the cached prompt" else "",
    });
    try printer.commit(&.{.{ .text = note }}, .none);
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
        const note = try std.fmt.allocPrint(arena, "  Mode: {s}. {s} offers: {s}", .{ config.mode.name(), config.id, offers });
        return printer.commit(&.{.{ .text = note }}, .words);
    };
    const wanted = modes.Mode.parse(word);
    if (wanted == null or words.next() != null) {
        const note = try std.fmt.allocPrint(arena, "  Usage: /mode [name] · offered here: {s}; none turns it off", .{offers});
        return printer.commit(&.{.{ .text = note }}, .words);
    }
    const next = c.auth.withMode(config.*, wanted.?) catch |err| switch (err) {
        error.Auth => return printer.commit(&.{ .{ .text = marker_margin }, .{ .text = "✗ ", .style = .{ .fg = .red } }, .{ .text = c.auth.message } }, .words),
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
fn runShell(gpa: Allocator, agent: *Agent, ed: *tui.Editor, history: *undo_mod.History, cmd: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    interrupt.reset();
    interrupt.idle.store(false, .seq_cst);
    defer interrupt.idle.store(true, .seq_cst);
    try ed.beginOutput();
    const footer = ed.chrome.?.footer_right;
    ed.chrome.?.footer_right = "Esc cancels";
    ed.interrupt = interrupt.cancel;
    defer ed.interrupt = null;
    defer ed.chrome.?.footer_right = footer;
    history.close();
    try agent.out.beginCommand(cmd);
    const result = try tools.asResult(arena, tools.shell(arena, agent.io, "", try secrets.reveal(arena, cmd), std.math.maxInt(u31), true, .{ .output = agent.out, .compact = true, .memguard = true }));
    try agent.addContext(try std.fmt.allocPrint(arena, "I ran this command in the terminal:\n{s}\n\nOutput:\n{s}", .{ cmd, result.text }));
    ed.chrome.?.footer_right = footer;
    try agent.out.endCommand(result.text);
}

/// One turn sairen starts by itself. Images in the goal go along until a
/// request carrying them works, not again with every turn.
fn goalTurn(gpa: Allocator, agent: *Agent, ed: *tui.Editor, goal: *Goal, history: *undo_mod.History) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const text = try goal.message(arena.allocator());
    const typed = try arena.allocator().dupe(u8, if (goal.sent) "" else goal.objective);
    goal.turns += 1;
    goal.leg += 1;
    if (try turnTyped(agent, ed, goal, history, text, typed, .goal)) goal.sent = true;
}

fn mailPrompt(arena: Allocator, messages: []const inbox.Message, how: []const u8) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    for (messages) |m| try parts.append(arena, try m.prompt(arena, how));
    return std.mem.join(arena, "\n\n", parts.items);
}

pub const verify_prompt = "Verification only. Inspect the current implementation and run targeted, non-destructive m.verify LABEL COMMAND checks. Do not edit files, fix issues or change settings. Treat earlier completion claims as unverified. Report findings, failing checks and anything not exercised. Do not emit a goal verdict.\nScope: ";

pub fn themeVibePrompt(allocator: Allocator, file_path: []const u8, vibe: []const u8) ![]u8 {
    return themeVibePromptFor(allocator, file_path, vibe, null, null);
}

pub fn themeVibePromptFor(
    allocator: Allocator,
    file_path: []const u8,
    vibe: []const u8,
    term_bg: ?u24,
    env_polarity: ?theme.Polarity,
) ![]u8 {
    var bg_buf: [160]u8 = undefined;
    const bg_line: []const u8 = if (term_bg) |bg| blk: {
        var hex: [7]u8 = undefined;
        break :blk std.fmt.bufPrint(
            &bg_buf,
            "- Detected terminal background: `{s}` ({t}). Match this polarity unless asked otherwise, and ensure WCAG AA (>= 4.5:1) against BOTH `{s}` and `base`.\n",
            .{ theme.formatHex(bg, &hex), theme.polarityOf(bg), theme.formatHex(bg, &hex) },
        ) catch "";
    } else if (env_polarity) |pol|
        std.fmt.bufPrint(
            &bg_buf,
            "- Detected terminal polarity: {t} (from COLORFGBG). Match this polarity unless asked otherwise.\n",
            .{pol},
        ) catch ""
    else
        "- Match `base` to dark or light based on the description (or ask if unsure).\n";

    return std.fmt.allocPrint(
        allocator,
        \\Create or update the user's custom Cinnamon theme by writing JSON to `{s}`.
        \\Use the `write` tool (not bash — the config directory is read-only inside the sandbox).
        \\
        \\Format:
        \\- Required: `"name"` (short name), `"base"` (`#rrggbb` background), `"accent"` (`#rrggbb` main highlight).
        \\- Optional: `"about"` (short subtitle) and any explicit `#rrggbb` overrides among `surface`, `text`, `muted`, `red`, `orange`, `yellow`, `green`, `teal`, `cyan`, `blue`, `lavender`, `purple`, `pink`. Any omitted colour is derived automatically from `base` and `accent` to meet WCAG AA contrast.
        \\{s}- WCAG AA requirement: keep `text`, `muted`, and every explicit foreground hue at >= 4.5:1 contrast ratio (aim for >= 7:1 for `text`).
        \\- Cinnamon validates and applies `{s}` automatically as soon as this turn finishes. Briefly list the name, key hex colours, and contrast check.
        \\
        \\Requested vibe: {s}
    ,
        .{ file_path, bg_line, file_path, vibe },
    );
}

/// What started a turn.
const Origin = union(enum) { user, goal, verify, mail: []const inbox.Message };

fn turn(agent: *Agent, ed: *tui.Editor, goal: *Goal, history: *undo_mod.History, text: []const u8) !bool {
    return turnTyped(agent, ed, goal, history, text, text, .user);
}

/// False when the prompt never made it into the history.
fn turnTyped(agent: *Agent, ed: *tui.Editor, goal: *Goal, history: *undo_mod.History, text: []const u8, typed: []const u8, origin: Origin) !bool {
    history.turnBegin();
    defer history.turnEnd();
    const tools_before = agent.tool_calls;
    var before = agent.body.writer.end;
    interrupt.reset();
    if (agent.out.notifier) |n| n.began();
    interrupt.idle.store(false, .seq_cst);
    defer interrupt.idle.store(true, .seq_cst);
    defer agent.out.finishTurn() catch {};
    try ed.beginOutput();
    ed.accept = steerable;
    defer ed.accept = null;
    ed.interrupt = interrupt.cancel;
    defer ed.interrupt = null;
    const task = &agent.out.focus;
    if (origin == .goal) {
        task.name(goal.objective);
    } else if (task.len == 0 and origin != .mail) {
        task.name(typed);
    }
    task.prompt(if (origin == .user or origin == .verify) typed else "");
    task.state = .running;
    try agent.out.beginTurn();
    if (origin == .mail) for (origin.mail) |m| try agent.out.mail(m.sender(), m.text, false);
    if (origin == .goal and goal.turns > 1) {
        var buf: [48]u8 = undefined;
        try agent.out.emit(.{ .notice = std.fmt.bufPrint(&buf, "{s}: turn {d}", .{ goal.kind.title(), goal.turns }) catch unreachable });
    }
    var prompt_storage = std.heap.ArenaAllocator.init(agent.gpa);
    defer prompt_storage.deinit();
    const prompt_text = if (origin == .user and agent.review_env != null)
        try goal.userPrompt(prompt_storage.allocator(), agent.io, agent.review_env.?, text)
    else
        text;
    var verification: @import("../core/completion.zig") = .{};
    if (origin == .verify) {
        agent.verification = &verification;
    } else {
        if (goal.state == .active) if (goal.checks) |*checks| checks.capture(agent.io);
        agent.current_goal = if (goal.state != .none) goal else null;
        if (agent.budget) |b| b.enterGoal(goal);
    }
    defer {
        if (agent.budget) |b| b.leaveGoal();
        agent.current_goal = null;
        agent.verification = null;
    }
    (sent: {
        if (agent.trace) |t| t.beginTask(agent.io, @tagName(origin), origin == .goal and goal.turns > 1);
        // Before the prompt goes in, so it's never part of the summary.
        if (agent.autoCompact(false) catch |err| break :sent err) before = agent.body.writer.end;
        break :sent agent.runTyped(prompt_text, typed);
    }) catch |err| {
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
    const kind = goal.kind; // finishing clears it
    if (origin == .verify and verification.edited) goal.invalidateChecks();
    const note = if (origin == .verify) verify: {
        if (answer == null) break :verify null;
        const arena = prompt_storage.allocator();
        break :verify try std.mem.concat(arena, u8, &.{
            if (verification.edited) "Verification: edits observed during review." else "Verification checks:",
            try verification.summary(arena),
        });
    } else goal.settle(answer, agent.tool_calls != tools_before);
    if (note) |news| try agent.out.emit(.{ .notice = news });
    task.calls = agent.tool_calls -| tools_before;
    const outcome = notify.Outcome.of(goal, note != null, answer == null);
    task.state = if (interrupt.requested()) .interrupted else switch (outcome) {
        .finished, .done => .finished,
        .failed => .failed,
        .going => .running,
        .blocked => .waiting,
        .paused => .paused,
    };
    if (agent.out.notifier) |n| if (interrupt.requested()) n.forget() else n.ended(outcome, kind);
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
    for ([_][]const u8{ ".", "!ls", "/new", "/compact", "/shake", "/handoff next task", "/undo", "/diff", "/review", "/goal pause", "/goal fix it\nand test" }) |text| try testing.expect(!steerable(text));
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
    try testing.expectEqual(Command.context, command("./context").?.known);
    try testing.expectEqual(Command.usage, command("/usage").?.known);
    try testing.expectEqual(Command.btw, command("/btw what changed?").?.known);
    try testing.expectEqual(Command.btw, command("./btw why\nand how").?.known);
    try testing.expectEqual(Command.usage, command("./usage --json").?.known);
    try testing.expectEqual(Command.login, command("/login").?.known);
    try testing.expectEqual(Command.login, command("./login groq").?.known);
    try testing.expectEqual(Command.settings, command("/settings").?.known);
    try testing.expectEqual(Command.settings, command("./settings set model mock-1").?.known);
    try testing.expectEqual(Command.theme, command("/theme").?.known);
    try testing.expectEqual(Command.theme, command("./theme dracula").?.known);
    try testing.expectEqual(Command.theme, command("/theme cozy rainy midnight").?.known);
    try testing.expectEqual(Command.extensions, command("./extensions").?.known);
    try testing.expectEqual(Command.extensions, command("/extensions").?.known);
    try testing.expect(reserved("extensions"));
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

test "InfoPanel scrolls, handles tiny frames, and closes on Esc/Enter/q/Ctrl-C" {
    const testing = std.testing;
    var panel: InfoPanel = .init(testing.allocator);
    defer panel.deinit();
    var canvas = tui.Canvas.init(testing.allocator);
    defer canvas.deinit();

    const long = "line1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\nline10";
    panel.title = "Usage";
    panel.text = try panel.arena.allocator().dupe(u8, long);
    panel.spans = try usage.spans(panel.arena.allocator(), panel.text);
    panel.open = true;

    _ = try panel.draw(&canvas, .{ .cols = 40, .rows = 10 });
    try testing.expectEqual(@as(usize, 10), panel.total_rows);
    try testing.expectEqual(@as(usize, 5), panel.page);
    panel.handle(.{ .key = .{ .code = .down } });
    try testing.expectEqual(@as(usize, 1), panel.scroll);
    panel.handle(.{ .key = .{ .code = .page_down } });
    try testing.expectEqual(@as(usize, 5), panel.scroll);
    panel.handle(.{ .key = .{ .code = .down } });
    try testing.expectEqual(@as(usize, 5), panel.scroll);
    panel.handle(.{ .mouse = .{ .action = .press, .button = .wheel_up, .col = 2, .row = 2 } });
    try testing.expectEqual(@as(usize, 2), panel.scroll);
    panel.handle(.{ .key = .{ .code = .home } });
    try testing.expectEqual(@as(usize, 0), panel.scroll);

    // Tiny terminal doesn't underflow or crash.
    _ = try panel.draw(&canvas, .{ .cols = 10, .rows = 2 });
    try testing.expect(panel.open);

    panel.handle(.{ .key = .{ .code = .escape } });
    try testing.expect(!panel.open);

    inline for (.{
        tui.Event{ .key = .{ .code = .enter } },
        tui.Event{ .key = .{ .code = .character, .char = 'q' } },
        tui.Event{ .key = .{ .code = .character, .char = 'c', .ctrl = true } },
    }) |ev| {
        panel.open = true;
        panel.handle(ev);
        try testing.expect(!panel.open);
    }
}

test "nested subcommands belong to known commands with no duplicates" {
    const testing = std.testing;
    for (subcommands, 0..) |item, i| {
        try testing.expect(std.mem.startsWith(u8, item.text, "/"));
        const space = std.mem.findScalar(u8, item.text, ' ') orelse return error.MissingSpace;
        try testing.expect(std.mem.findScalarPos(u8, item.text, space + 1, ' ') == null);
        try testing.expect(space + 1 < item.text.len);
        const parent = command(item.text[0..space]) orelse return error.UnknownParent;
        try testing.expect(parent == .known);
        try testing.expect(item.description.len > 0);
        for (subcommands[i + 1 ..]) |other| {
            try testing.expect(!std.mem.eql(u8, item.text, other.text));
        }
    }
    inline for (.{ tui.cad.View, @import("pin.zig").Pin.Control, @import("model_view.zig").Command }) |Enum| {
        inline for (std.enums.values(Enum)) |val| {
            const wanted = "/modeling " ++ @tagName(val);
            var found = false;
            for (subcommands) |item| {
                if (std.mem.eql(u8, item.text, wanted)) found = true;
            }
            try testing.expect(found);
        }
    }
}
