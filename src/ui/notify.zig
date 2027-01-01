//! One desktop notification when a session needs its user and they've
//! looked away. It goes through the terminal, so it costs no process and
//! still arrives over SSH. Only the interactive session makes a Notifier;
//! headless modes and subagents have none to call.

const std = @import("std");
const platform = @import("platform");
const Writer = std.Io.Writer;
const Environ = std.process.Environ;
const tui = @import("tui");
const goal_mod = @import("../agent/goal.zig");
const Goal = goal_mod.Goal;

/// Shorter work than this ends before anyone has settled into something else.
const min_ms = 10 * std.time.ms_per_s;
const max_project = 40;

/// How a turn ended. `going` is a goal's turn with another due after it.
pub const Outcome = enum {
    finished,
    failed,
    going,
    done,
    blocked,
    paused,

    /// Read right after `Goal.settle`; `told` is whether it had news, and
    /// `failed` whether the turn ended without an answer.
    pub fn of(goal: *const Goal, told: bool, failed: bool) Outcome {
        // An objective that ordinary chat follows pauses after every turn.
        // That isn't news about it, so the turn counts as any other.
        if (told and !goal.following) switch (goal.state) {
            .none => return .done,
            .blocked => return .blocked,
            .paused => return .paused,
            .active => {},
        };
        if (failed) return .failed;
        return if (goal.state == .active) .going else .finished;
    }
};

pub const Notifier = struct {
    ed: *tui.Editor,
    w: *Writer,
    channel: Channel,
    /// The working directory.
    cwd: []const u8,
    on: bool = false,
    /// When work began that hasn't come back to the user yet. Queued
    /// prompts and a goal's turns run on from each other, so they count as
    /// one stretch with one notification at its end.
    since: ?i64 = null,
    until: i64 = 0,
    outcome: Outcome = .finished,
    kind: goal_mod.Kind = .goal,
    io: ?std.Io = null,

    /// Off also stops asking the terminal for focus reports.
    pub fn set(n: *Notifier, on: bool) !void {
        if (n.on == on) return;
        n.on = on;
        try n.ed.term.trackFocus(on);
    }

    pub fn began(n: *Notifier) void {
        if (n.since == null) n.since = tui.session.milliseconds();
    }

    pub fn ended(n: *Notifier, outcome: Outcome, kind: goal_mod.Kind) void {
        n.until = tui.session.milliseconds();
        n.outcome = outcome;
        n.kind = kind;
    }

    /// The user stopped the work, so they know.
    pub fn forget(n: *Notifier) void {
        n.since = null;
    }

    /// Call when the session is about to wait for a prompt. Deciding here
    /// rather than at the end of a turn is what leaves out turns that
    /// another one follows, whatever starts it.
    pub fn idle(n: *Notifier, goal: *const Goal) !void {
        const since = n.since orelse return;
        const elapsed = n.until - since;
        const due = n.on and elapsed >= min_ms;
        // The latest focus report, or another prompt, may still be unread.
        if (due) try n.ed.pollInput();
        if (n.ed.queued != null or n.ed.later.items.len > 0) return;
        n.since = null;
        if (!due) return;
        // `/goal pause` and `/goal clear` can land after the turn did.
        const outcome = if (n.outcome != .going) n.outcome else if (goal.state == .paused) Outcome.paused else .finished;
        var buf: [96]u8 = undefined;
        try n.send(finished(&buf, outcome, n.kind, elapsed));
    }

    /// Questions don't wait for the ten seconds: the script is stuck.
    pub fn question(n: *Notifier) !void {
        if (n.on) try n.send("cinnamon has a question");
    }

    fn send(n: *Notifier, text: []const u8) !void {
        // Null is a terminal that never reported focus, so we can't tell
        // whether the user is looking and stay quiet.
        if (n.ed.term.focused orelse true) return;
        try write(n.w, n.channel, std.fs.path.basename(n.cwd), text);
        try n.w.flush();
        if (platform.is_macos and n.channel == .osc9_bell) if (n.io) |io| desktop(io, std.fs.path.basename(n.cwd), text);
    }
};

/// For macOS's own Terminal and others that show none themselves. The text
/// travels as arguments, so no directory's name can become AppleScript.
fn desktop(io: std.Io, project: []const u8, text: []const u8) void {
    // Over SSH it would show up on the wrong Mac.
    if (std.c.getenv("SSH_CONNECTION") != null) return;
    var name_buf: [max_project * 4 + 3]u8 = undefined;
    const name = clean(&name_buf, project);
    var child = std.process.spawn(io, .{
        .argv = &.{ "/usr/bin/osascript", "-e", "on run {body, heading}", "-e", "display notification body with title heading", "-e", "end run", text, if (name.len > 0) name else "cinnamon" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return;
    _ = child.wait(io) catch {};
}

fn finished(buf: []u8, outcome: Outcome, kind: goal_mod.Kind, elapsed_ms: i64) []const u8 {
    var w: Writer = .fixed(buf);
    w.writeAll("cinnamon: ") catch unreachable;
    switch (outcome) {
        .finished, .going => w.writeAll("finished in ") catch unreachable,
        .failed => w.writeAll("failed after ") catch unreachable,
        .done => w.print("{t} done in ", .{kind}) catch unreachable,
        .blocked, .paused => w.print("{t} {t} after ", .{ kind, outcome }) catch unreachable,
    }
    const seconds: u64 = @intCast(@divTrunc(@max(0, elapsed_ms), std.time.ms_per_s));
    if (seconds >= 3600) {
        w.print("{d}h {d:0>2}m", .{ seconds / 3600, seconds % 3600 / 60 }) catch unreachable;
    } else if (seconds >= 60) {
        w.print("{d}m {d:0>2}s", .{ seconds / 60, seconds % 60 }) catch unreachable;
    } else w.print("{d}s", .{seconds}) catch unreachable;
    return w.buffered();
}

/// What reaches the user from this terminal. There's no portable way to ask,
/// so it goes by what the environment says about it.
///
/// OSC 9 is iTerm2's, and kitty, Ghostty, WezTerm and Warp took it up. OSC
/// 777 is urxvt's and has a title of its own; foot, VTE and Konsole builds
/// know it. Several terminals show both, so only one is ever sent. A
/// terminal that knows neither ignores it, and there a BEL still marks the
/// tab or window urgent. The BEL is left out where the notification is sure
/// to show, since it would only be a second alert.
pub const Channel = enum {
    osc9,
    osc777,
    osc9_bell,
    osc777_bell,
    /// tmux drops OSC 9 unless it's wrapped, and drops the wrapped one too
    /// unless `allow-passthrough` is on. It won't say which, so the BEL goes
    /// along: tmux flags the window and passes the bell on.
    tmux,
    bell,

    pub fn detect(env: *const Environ.Map) Channel {
        const term = env.get("TERM") orelse "";
        if (env.get("TMUX") != null or std.mem.startsWith(u8, term, "tmux")) return .tmux;
        if (env.get("STY") != null or std.mem.startsWith(u8, term, "screen")) return .bell;
        // TERM comes first: it survives SSH, and the variables below leak
        // into a terminal started from another one.
        const terms = [_]struct { []const u8, Channel }{
            .{ "kitty", .osc9 },  .{ "ghostty", .osc9 }, .{ "wezterm", .osc9 },
            .{ "foot", .osc777 }, .{ "rxvt", .osc777 },  .{ "alacritty", .bell },
            .{ "linux", .bell },
        };
        for (terms) |known| if (std.mem.find(u8, term, known[0]) != null) return known[1];
        const program = env.get("TERM_PROGRAM") orelse "";
        for ([_][]const u8{ "iTerm.app", "WezTerm", "ghostty", "WarpTerminal" }) |name|
            if (std.mem.eql(u8, program, name)) return .osc9;
        if (std.mem.eql(u8, env.get("LC_TERMINAL") orelse "", "iTerm2")) return .osc9;
        // Only some builds of these two show OSC 777.
        if (env.get("VTE_VERSION") != null or env.get("KONSOLE_VERSION") != null) return .osc777_bell;
        return .osc9_bell;
    }
};

/// Sequences end in ST, not BEL, which would ring in a terminal that
/// doesn't recognise them.
fn write(w: *Writer, channel: Channel, project: []const u8, text: []const u8) !void {
    var name_buf: [max_project * 4 + 3]u8 = undefined;
    const name = clean(&name_buf, project);
    const gap = if (name.len > 0) " · " else "";
    switch (channel) {
        .osc9, .osc9_bell => try w.print("\x1b]9;{s}{s}{s}\x1b\\", .{ text, gap, name }),
        .osc777, .osc777_bell => try w.print("\x1b]777;notify;{s};{s}\x1b\\", .{ if (name.len > 0) name else "cinnamon", text }),
        // Every Esc inside the wrapper is doubled.
        .tmux => try w.print("\x1bPtmux;\x1b\x1b]9;{s}{s}{s}\x1b\x1b\\\x1b\\", .{ text, gap, name }),
        .bell => {},
    }
    switch (channel) {
        .osc9, .osc777 => {},
        else => try w.writeByte(0x07),
    }
}

/// A directory can be called anything, including the end of an escape
/// sequence and the start of another. Control characters and bad UTF-8 go,
/// and so does `;`, which separates OSC 777's fields.
fn clean(buf: *[max_project * 4 + 3]u8, text: []const u8) []const u8 {
    var len: usize = 0;
    var count: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const size = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const bytes = text[i..@min(text.len, i + size)];
        i += bytes.len;
        const cp = std.unicode.utf8Decode(if (bytes.len == size) bytes else continue) catch continue;
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f) or cp == ';') continue;
        if (count == max_project) {
            @memcpy(buf[len..][0.."…".len], "…");
            return buf[0 .. len + "…".len];
        }
        @memcpy(buf[len..][0..bytes.len], bytes);
        len += bytes.len;
        count += 1;
    }
    return buf[0..len];
}

test "what a notification says" {
    const t = std.testing;
    var buf: [96]u8 = undefined;
    try t.expectEqualStrings("cinnamon: finished in 2m 10s", finished(&buf, .finished, .goal, 130_900));
    try t.expectEqualStrings("cinnamon: failed after 12s", finished(&buf, .failed, .goal, 12_000));
    try t.expectEqualStrings("cinnamon: goal done in 1h 02m", finished(&buf, .done, .goal, 3_725_000));
    try t.expectEqualStrings("cinnamon: autoresearch paused after 1m 05s", finished(&buf, .paused, .autoresearch, 65_000));
}

test "a goal's outcome follows its verdict, and a plain turn's its error" {
    const t = std.testing;
    var g: Goal = .{ .gpa = t.allocator };
    defer g.deinit();
    try t.expectEqual(Outcome.finished, Outcome.of(&g, false, false));
    try t.expectEqual(Outcome.failed, Outcome.of(&g, false, true));
    try g.set(.goal, "ship it");
    try t.expectEqual(Outcome.going, Outcome.of(&g, g.settle("working", true) != null, false));
    try t.expectEqual(Outcome.blocked, Outcome.of(&g, g.settle("GOAL: BLOCKED", true) != null, false));
    g.activate();
    try t.expectEqual(Outcome.paused, Outcome.of(&g, g.settle(null, true) != null, true));
    // An aside while it's paused is a turn of its own.
    try t.expectEqual(Outcome.finished, Outcome.of(&g, g.settle("an aside", true) != null, false));
    // One that ordinary chat follows is paused after each turn.
    g.following = true;
    g.state = .active;
    try t.expectEqual(Outcome.finished, Outcome.of(&g, g.settle("so far", true) != null, false));
    g.state = .active;
    try t.expectEqual(Outcome.failed, Outcome.of(&g, g.settle(null, true) != null, true));
    g.activate();
    try t.expectEqual(Outcome.done, Outcome.of(&g, g.settle("GOAL: DONE", true) != null, false));
}

test "each terminal gets the sequence it knows, and nothing can break out of it" {
    const t = std.testing;
    const cases = [_]struct { []const [2][]const u8, Channel }{
        .{ &.{.{ "TERM", "xterm-kitty" }}, .osc9 },
        .{ &.{ .{ "TERM", "foot" }, .{ "VTE_VERSION", "7600" } }, .osc777 },
        .{ &.{.{ "TERM", "rxvt-unicode-256color" }}, .osc777 },
        .{ &.{ .{ "TERM", "xterm-256color" }, .{ "TERM_PROGRAM", "iTerm.app" } }, .osc9 },
        .{ &.{ .{ "TERM", "xterm-256color" }, .{ "VTE_VERSION", "7600" } }, .osc777_bell },
        .{ &.{.{ "TERM", "xterm-256color" }}, .osc9_bell },
        .{ &.{.{ "TERM", "alacritty" }}, .bell },
        .{ &.{ .{ "TERM", "xterm-kitty" }, .{ "TMUX", "/tmp/t,1,1" } }, .tmux },
        .{ &.{.{ "TERM", "screen.xterm-256color" }}, .bell },
        .{ &.{}, .osc9_bell },
    };
    for (cases) |case| {
        var env: Environ.Map = .init(t.allocator);
        defer env.deinit();
        for (case[0]) |pair| try env.put(pair[0], pair[1]);
        try t.expectEqual(case[1], Channel.detect(&env));
    }

    var buf: [512]u8 = undefined;
    const sent = struct {
        fn sent(out: []u8, channel: Channel, project: []const u8) ![]const u8 {
            var w: Writer = .fixed(out);
            try write(&w, channel, project, "hi");
            return w.buffered();
        }
    }.sent;
    try t.expectEqualStrings("\x1b]9;hi · app\x1b\\", try sent(&buf, .osc9, "app"));
    try t.expectEqualStrings("\x1b]9;hi\x1b\\\x07", try sent(&buf, .osc9_bell, ""));
    try t.expectEqualStrings("\x1b]777;notify;app;hi\x1b\\", try sent(&buf, .osc777, "app"));
    try t.expectEqualStrings("\x1b]777;notify;app;hi\x1b\\\x07", try sent(&buf, .osc777_bell, "app"));
    try t.expectEqualStrings("\x1bPtmux;\x1b\x1b]9;hi · app\x1b\x1b\\\x1b\\\x07", try sent(&buf, .tmux, "app"));
    try t.expectEqualStrings("\x07", try sent(&buf, .bell, "app"));
    // C0, C1 (raw and as UTF-8), DEL, the separator and a cut-off character.
    try t.expectEqualStrings("\x1b]777;notify;a]0nameé;hi\x1b\\", try sent(&buf, .osc777, "a\x1b]0;na\x07m\xc2\x9ce\x9c\x7fé\xe2\x82"));
    const long: [60][2]u8 = @splat("é".*);
    const cut = try sent(&buf, .osc9, @ptrCast(&long));
    try t.expectEqual(@as(usize, max_project), std.mem.count(u8, cut, "é"));
    try t.expect(std.mem.endsWith(u8, cut, "é…\x1b\\"));
}
