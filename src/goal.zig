//! `/goal`: keep starting turns until the model says the goal is met.
//!
//! The verdict is the last line of an ordinary reply, so deciding whether
//! to go on never costs a request of its own.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Turns before a goal stops to check in; `/goal resume` grants as many again.
pub const max_turns = 50;
/// Turns in a row without a tool call or a verdict.
const max_stalled = 2;

pub const Verdict = enum { done, blocked };

pub const Request = union(enum) { status, pause, @"resume", clear, set: []const u8 };

/// What follows `/goal`. Only a lone word is a subcommand, so "clear the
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

pub const Goal = struct {
    gpa: Allocator,
    /// Owned; empty when there is no goal.
    objective: []u8 = &.{},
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

    pub fn set(g: *Goal, objective: []const u8) !void {
        const copy = try g.gpa.dupe(u8, objective);
        g.clear();
        g.objective = copy;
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

    /// Takes in a finished turn and returns what to tell the user. A null
    /// answer is a turn that was interrupted, refused or cut off.
    pub fn settle(g: *Goal, answer: ?[]const u8, worked: bool) ?[]const u8 {
        if (g.state == .none) return null;
        const text = answer orelse {
            if (g.state != .active) return null;
            g.state = .paused;
            return "Goal paused. /goal resume continues it.";
        };
        if (verdict(text)) |v| switch (v) {
            .done => {
                const turns = g.turns;
                g.clear();
                return std.fmt.bufPrint(&g.note, "Goal done in {d} turn{s}.", .{ turns, if (turns == 1) "" else "s" }) catch unreachable;
            },
            .blocked => {
                g.state = .blocked;
                return "Goal blocked. Your next prompt continues it.";
            },
        };
        if (g.state != .active) return null;
        g.stalled = if (worked) 0 else g.stalled + 1;
        if (g.stalled >= max_stalled) {
            g.state = .paused;
            return "Goal paused: no tool calls for two turns. /goal resume continues it.";
        }
        if (g.leg >= max_turns) {
            g.state = .paused;
            return std.fmt.bufPrint(&g.note, "Goal paused after {d} turns. /goal resume continues it.", .{g.leg}) catch unreachable;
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
    try g.set("ship it");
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
