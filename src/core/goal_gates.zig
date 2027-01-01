//! A follow-up can change several independent tool rules and add a deliverable.
//! Only the user's own words become requirements. Model picks select fixed rules.
const std = @import("std");

const Str = []const u8;

pub const rules = [_]struct {
    key: Str,
    subject: Str,
    block: []const Str,
    restore: []const Str,
    helpers: []const Str,
    instruction: Str,
}{
    .{
        .key = "questions",
        .subject = "asking the user questions or interrupting for decisions (including 'do not talk to me again')",
        .block = &.{ "do not talk to me again", "don't talk to me again", "do not ask me again", "don't ask me again", "don't use m.ask", "do not use m.ask", "no more questions" },
        .restore = &.{"you can ask me again"},
        .helpers = &.{"m.ask"},
        .instruction = "\nDo not use m.ask or ask follow-up questions. Make safe local choices. If approval is required, stop with GOAL: BLOCKED; silence is not consent.",
    },
    .{
        .key = "delegation",
        .subject = "delegating work to subagents",
        .block = &.{ "no subagents", "do not delegate", "don't delegate", "don't use subagents" },
        .restore = &.{ "you can delegate again", "allow subagents" },
        .helpers = &.{ "m.agent", "m.batch" },
        .instruction = "\nWork directly without subagents, m.agent or m.batch.",
    },
    .{
        .key = "web_search",
        .subject = "using web search",
        .block = &.{ "no web searches", "no web search", "don't search the web", "do not search the web" },
        .restore = &.{ "allow web search", "you can search the web again" },
        .helpers = &.{"m.web_search"},
        .instruction = "\nDo not search the web or use m.web_search.",
    },
};

pub const Action = enum { keep, block, restore };
pub const Change = struct {
    actions: [rules.len]Action = @splat(.keep),
    semantic: bool = false,

    pub fn empty(c: Change) bool {
        for (c.actions) |action| if (action != .keep) return false;
        return !c.semantic;
    }
};

pub const Policy = struct {
    // Named fields keep saved policies stable when the registry changes.
    questions: bool = false,
    delegation: bool = false,
    web_search: bool = false,
    semantic: bool = false,

    pub fn apply(p: *Policy, change: Change) void {
        inline for (rules, change.actions) |rule, action| {
            if (action != .keep) @field(p, rule.key) = action == .block;
        }
        p.semantic = p.semantic or change.semantic;
    }

    pub fn status(p: Policy, arena: std.mem.Allocator) !Str {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(arena);
        inline for (rules) |rule| {
            if (@field(p, rule.key)) {
                for (rule.helpers) |helper| {
                    try out.appendSlice(arena, if (out.items.len == 0) "\nBlocked helpers: " else ", ");
                    try out.appendSlice(arena, helper);
                }
            }
        }
        if (p.semantic) try out.appendSlice(arena, "\nSemantic review: updated requirements");
        return out.toOwnedSlice(arena);
    }

    pub fn instructions(p: Policy, arena: std.mem.Allocator) !Str {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(arena);
        inline for (rules) |rule| {
            if (@field(p, rule.key)) try out.appendSlice(arena, rule.instruction);
        }
        if (p.semantic) try out.appendSlice(arena, "\nBefore GOAL: DONE, report evidence for the updated requirements. A decision model checks coverage; omit secrets.");
        return out.toOwnedSlice(arena);
    }
};

fn matches(line: Str, phrases: []const Str) bool {
    for (phrases) |phrase| if (std.ascii.eqlIgnoreCase(line, phrase)) return true;
    return false;
}

/// Only whole clauses count. Mixed or ambiguous messages go to the classifier
/// intact, not through a substring search that might match a quoted example.
pub fn local(text: Str) ?Change {
    var change: Change = .{};
    var parts = std.mem.tokenizeAny(u8, text, ";\n");
    while (parts.next()) |part| {
        const line = std.mem.trim(u8, part, " \r\t.!");
        if (line.len == 0) continue;
        for (rules, 0..) |rule, i| {
            if (matches(line, rule.block)) {
                change.actions[i] = .block;
            } else if (matches(line, rule.restore)) {
                change.actions[i] = .restore;
            } else continue;
            break;
        } else return null;
    }
    return change;
}
