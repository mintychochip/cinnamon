//! `/goal`: keep starting turns until the model says the goal is met.
//!
//! The verdict is the last line of an ordinary reply, so deciding whether
//! to go on never costs a request of its own. `/autoresearch` is the same
//! loop with instructions for running experiments against a measurement.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Turns before a goal stops to check in; `/goal resume` grants as many again.
pub const max_turns = 50;
/// Turns in a row without a tool call or a verdict.
const max_stalled = 2;

pub const Verdict = enum { done, blocked };

pub const Kind = enum {
    goal,
    autoresearch,

    pub fn title(k: Kind) []const u8 {
        return switch (k) {
            .goal => "Goal",
            .autoresearch => "Autoresearch",
        };
    }
};

pub const Request = union(enum) { status, pause, @"resume", clear, set: []const u8 };

/// What follows `/goal` or `/autoresearch`. Only a lone word is a subcommand, so "clear the
/// build warnings" is still a goal.
pub fn parse(rest: []const u8) Request {
    const text = std.mem.trim(u8, rest, " \t\n");
    if (text.len == 0) return .status;
    if (std.mem.eql(u8, text, "pause")) return .pause;
    if (std.mem.eql(u8, text, "resume")) return .@"resume";
    if (std.mem.eql(u8, text, "clear")) return .clear;
    return .{ .set = text };
}

/// Reads the last non-blank line, allowing for Markdown emphasis.
pub fn verdict(answer: []const u8) ?Verdict {
    const text = std.mem.trim(u8, answer, " \t\r\n");
    const start = if (std.mem.findScalarLast(u8, text, '\n')) |i| i + 1 else 0;
    const line = std.mem.trim(u8, text[start..], " \t*_`.");
    if (std.ascii.eqlIgnoreCase(line, "GOAL: DONE")) return .done;
    if (std.ascii.eqlIgnoreCase(line, "GOAL: BLOCKED")) return .blocked;
    return null;
}

/// Restated every turn like a goal. The log and commits hold the state, so
/// the work can be picked up from a conversation that never saw it.
const research_rules =
    \\
    \\
    \\Set up once:
    \\- If an autoresearch/* branch already has a log for this objective, continue from it.
    \\- Otherwise make a new autoresearch/NAME branch in its own git worktree, and work only there. Leave the user's checkout and uncommitted changes alone; if the objective depends on those changes, copy them into the worktree and commit them first. Without git, work in a copy of the directory and save each best version.
    \\- Choose one metric, whether lower or higher is better, the exact command that measures it, and the checks that must keep passing. Use the user's choices where they gave them.
    \\- Measure the unchanged code several times to get a baseline and its noise. Record all of this at the top of autoresearch.md in the worktree and commit it.
    \\
    \\For each experiment:
    \\1. Pick one idea the log hasn't tried, and make only that change.
    \\2. Run the checks and the measurement in one script, with a timeout that fits.
    \\3. Keep it only if the checks pass and the gain is larger than the noise; repeat close results. Otherwise restore the changed files.
    \\4. Add a line to autoresearch.md with the idea, the result, kept or dropped, and why. Commit the log, along with the change if you kept it.
    \\
    \\Never change the measurement, its inputs or the checks to get a better number. Run experiments that share a machine's resources one at a time. Failed ideas are normal: when you run out, reread the log and the code, combine near misses, or try something bolder.
    \\
    \\After keeping a change, put a ```chart fence with the baseline and the results so far in the text before your next tool call, so it costs no extra turn. Set better: and use each result's noise and kept or dropped as its note. Include the final chart when you finish.
    \\
    \\Keep going without stopping to report progress or to ask permission for the next experiment. When you do finish, give the baseline, the best result, what was kept, and the branch. End that reply with one of these alone on its last line:
    \\GOAL: DONE only when the objective's own target or limit is reached and checked. Without one, keep experimenting.
    \\GOAL: BLOCKED when only the user can unblock it; say what you need first.
;

pub const Goal = struct {
    gpa: Allocator,
    /// Owned; empty when there is no goal.
    objective: []u8 = &.{},
    kind: Kind = .goal,
    /// Blocked waits for the user's next prompt, which picks it up again.
    state: enum { none, active, paused, blocked } = .none,
    /// Whether a goal message, with any images, is in the conversation.
    sent: bool = false,
    turns: usize = 0,
    /// Turns since the goal was set or resumed.
    leg: usize = 0,
    stalled: usize = 0,
    note: [160]u8 = undefined,

    pub fn deinit(g: *Goal) void {
        g.clear();
    }

    pub fn clear(g: *Goal) void {
        g.gpa.free(g.objective);
        g.* = .{ .gpa = g.gpa };
    }

    pub fn set(g: *Goal, kind: Kind, objective: []const u8) !void {
        const copy = try g.gpa.dupe(u8, objective);
        g.clear();
        g.objective = copy;
        g.kind = kind;
        g.state = .active;
    }

    pub fn activate(g: *Goal) void {
        g.state = .active;
        g.leg = 0;
        g.stalled = 0;
    }

    pub fn waiting(g: *const Goal) bool {
        return g.state == .paused or g.state == .blocked;
    }

    /// The next turn's message. It always restates the goal, so a first
    /// request that failed and left no history can simply be resumed.
    pub fn message(g: *const Goal, arena: Allocator) ![]const u8 {
        if (g.kind == .autoresearch) return std.mem.concat(arena, u8, &.{
            if (g.sent) "Autoresearch is still on. Check the log, then run the next experiment." else "Autoresearch mode is on. Improve the objective below by running experiments, one after another.",
            "\n\nObjective:\n",
            g.objective,
            research_rules,
        });
        return std.mem.concat(arena, u8, &.{
            if (g.sent) "The goal isn't marked finished. Continue with the next unfinished step." else "Goal mode is on. Work until this goal is met.",
            "\n\nGoal:\n",
            g.objective,
            "\n\nKeep going without stopping to report progress or to ask permission for the next step. " ++
                "Before you finish, check every part of the goal against real evidence, such as a test run or the changed files. " ++
                "End your final reply with one of these alone on its last line:\n" ++
                "GOAL: DONE when the whole goal is met and checked.\n" ++
                "GOAL: BLOCKED when only the user can unblock it; say what you need first.",
        });
    }

    fn say(g: *Goal, comptime fmt: []const u8, args: anytype) []const u8 {
        return std.fmt.bufPrint(&g.note, fmt, args) catch unreachable;
    }

    /// Takes in a finished turn and returns what to tell the user. A null
    /// answer is a turn that was interrupted, refused or cut off.
    pub fn settle(g: *Goal, answer: ?[]const u8, worked: bool) ?[]const u8 {
        if (g.state == .none) return null;
        // Taken now, since finishing clears the goal.
        const title = g.kind.title();
        const name = @tagName(g.kind);
        const text = answer orelse {
            if (g.state != .active) return null;
            g.state = .paused;
            return g.say("{s} paused. /{s} resume continues it.", .{ title, name });
        };
        if (verdict(text)) |v| switch (v) {
            .done => {
                const turns = g.turns;
                g.clear();
                return g.say("{s} done in {d} turn{s}.", .{ title, turns, if (turns == 1) "" else "s" });
            },
            .blocked => {
                g.state = .blocked;
                return g.say("{s} blocked. Your next prompt continues it.", .{title});
            },
        };
        if (g.state != .active) return null;
        g.stalled = if (worked) 0 else g.stalled + 1;
        if (g.stalled >= max_stalled) {
            g.state = .paused;
            return g.say("{s} paused: no tool calls for two turns. /{s} resume continues it.", .{ title, name });
        }
        if (g.leg >= max_turns) {
            g.state = .paused;
            return g.say("{s} paused after {d} turns. /{s} resume continues it.", .{ title, g.leg, name });
        }
        return null;
    }
};

test "goal arguments and verdicts" {
    const t = std.testing;
    try t.expectEqual(Request.status, parse("  "));
    try t.expectEqual(Request.pause, parse(" pause "));
    try t.expectEqual(Request.@"resume", parse(" resume"));
    try t.expectEqual(Request.clear, parse(" clear"));
    try t.expectEqualStrings("clear the warnings\nand test", parse(" clear the warnings\nand test\n").set);

    try t.expectEqual(Verdict.done, verdict("All tests pass.\n\nGOAL: DONE\n").?);
    try t.expectEqual(Verdict.done, verdict("**Goal: done.**").?);
    try t.expectEqual(Verdict.blocked, verdict("I need a key.\r\nGOAL: BLOCKED").?);
    for ([_][]const u8{ "", "GOAL: DONE\nexcept the docs", "not yet GOAL: DONE", "GOAL: DONE soon" }) |text|
        try t.expect(verdict(text) == null);
}

test "a goal runs until a verdict, an interruption or a stall" {
    const t = std.testing;
    var g: Goal = .{ .gpa = t.allocator };
    defer g.deinit();
    try t.expect(g.settle(null, false) == null);
    try g.set(.goal, "ship it");
    try t.expect(g.settle("working", true) == null and g.state == .active);
    try t.expect(g.settle("hm", false) == null);
    try t.expect(g.settle("hm", false) != null and g.state == .paused);
    // An aside while paused neither resumes nor pauses it again.
    try t.expect(g.settle("an aside", false) == null and g.settle(null, false) == null);
    g.activate();
    try t.expect(g.settle(null, true) != null and g.state == .paused);
    g.activate();
    g.leg = max_turns;
    try t.expect(g.settle("more", true) != null and g.state == .paused);
    g.activate();
    try t.expect(g.settle("Need a key.\nGOAL: BLOCKED", true) != null and g.state == .blocked);
    g.turns = 3;
    try t.expectEqualStrings("Goal done in 3 turns.", g.settle("GOAL: DONE", true).?);
    try t.expect(g.state == .none and g.objective.len == 0);
}

test "autoresearch shares the loop but not the wording" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var g: Goal = .{ .gpa = t.allocator };
    defer g.deinit();
    try g.set(.autoresearch, "make parsing faster");
    const first = try g.message(arena.allocator());
    try t.expect(std.mem.find(u8, first, "Autoresearch mode is on.") != null);
    try t.expect(std.mem.find(u8, first, "make parsing faster") != null);
    g.sent = true;
    const next = try g.message(arena.allocator());
    try t.expect(std.mem.find(u8, next, "run the next experiment") != null);
    try t.expect(std.mem.find(u8, next, "make parsing faster") != null);
    try t.expectEqualStrings("Autoresearch paused. /autoresearch resume continues it.", g.settle(null, true).?);
    g.activate();
    g.leg = max_turns;
    try t.expectEqualStrings("Autoresearch paused after 50 turns. /autoresearch resume continues it.", g.settle("more", true).?);
    g.activate();
    g.turns = 1;
    try t.expectEqualStrings("Autoresearch done in 1 turn.", g.settle("GOAL: DONE", true).?);
    // The next plain goal doesn't inherit the kind.
    try g.set(.goal, "ship it");
    try t.expect(std.mem.find(u8, try g.message(arena.allocator()), "Goal mode is on.") != null);
}
