//! Planning the model chooses, rather than a mode the user enters.
//!
//! The model can put `m.plan` at the top of the first script that changes
//! anything whenever it judges the work complex, risky or ambiguous
//! enough to need an approach first. cinnamon also suggests one, locally and
//! without a request of its own, when a prompt looks multi-part or risky
//! and again when repeated failures say the work was harder than it
//! looked. The suggestion rides text the model is about to read anyway,
//! and the call stays the model's: routine work never has to plan.
//!
//! The agent loop reads the plan out of the script before the script runs.
//! A valid one is shown and its steps become the task list, so nothing in
//! the script can execute ahead of it; an invalid one runs nothing at
//! all. Keeping the work in the same script after the plan is the point.
//! A separate planning turn would add a round trip without adding any
//! evidence for the model to choose from, since exploration already
//! happened and the script carries the same decisions. When a plan turns
//! up a choice only the user can make, `m.ask` after it in the same script
//! is still the way to stop and ask.
//!
//! This isn't a sandbox and doesn't pretend to be one. Nothing forces the
//! model to plan, and Bash can still change files during what it meant as
//! exploration. The gate covers the plan itself: once the model offers
//! one, cinnamon checks its shape and puts it in front of the user before it
//! lets the script that carries it run.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_steps = 12;
pub const max_bytes = 8 * 1024;
const max_scanned_prompt = 16 * 1024;

pub const Step = struct {
    title: []const u8,
    detail: []const u8 = "",
    /// The earlier steps this one waits for, bit 0 being step 1.
    after: u16 = 0,
};

/// What a step waits for when it doesn't say: the one above it.
pub fn chained(index: usize) u16 {
    return if (index == 0) 0 else bit(index - 1);
}

pub fn bit(index: usize) u16 {
    return @as(u16, 1) << @intCast(index);
}

pub const Waits = struct { text: []const u8, after: ?u16 = null, bad: bool = false };

/// Splits `Release frontend [after 2,3]` into its text and the steps it
/// waits for; `[after none]` waits for nothing. Only earlier steps count,
/// so a list always reads top to bottom and can't wait in a circle.
pub fn waits(raw: []const u8, index: usize) Waits {
    const text = std.mem.trim(u8, raw, " \t");
    if (!std.mem.endsWith(u8, text, "]")) return .{ .text = raw };
    const open = std.mem.findScalarLast(u8, text, '[') orelse return .{ .text = raw };
    const body = text[open + 1 .. text.len - 1];
    if (!std.mem.startsWith(u8, body, "after ")) return .{ .text = raw };
    const rest = std.mem.trimEnd(u8, text[0..open], " \t");
    const names = std.mem.trim(u8, body["after ".len..], " \t");
    if (std.mem.eql(u8, names, "none")) return .{ .text = rest, .after = 0 };
    var after: u16 = 0;
    var numbers = std.mem.tokenizeAny(u8, names, ", \t");
    while (numbers.next()) |number| {
        const n = std.fmt.parseInt(usize, number, 10) catch return .{ .text = rest, .bad = true };
        if (n < 1 or n > index or n > max_steps) return .{ .text = rest, .bad = true };
        after |= bit(n - 1);
    }
    return .{ .text = rest, .after = after, .bad = after == 0 };
}

/// `after 2, 3` for a step that doesn't simply follow the one above.
pub fn waitsLabel(buf: *[64]u8, after: u16, index: usize) ?[]const u8 {
    if (after == chained(index)) return null;
    if (after == 0) return "after none";
    var w = std.Io.Writer.fixed(buf);
    w.writeAll("after ") catch unreachable;
    var first = true;
    for (0..max_steps) |i| if (after & bit(i) != 0) {
        w.print("{s}{d}", .{ if (first) "" else ", ", i + 1 }) catch unreachable;
        first = false;
    };
    return w.buffered();
}

/// Slices into `source`, which is the heredoc exactly as the model wrote
/// it. Owning a plan therefore means owning that one copy.
pub const Plan = struct {
    source: []const u8,
    goal: []const u8,
    approach: []const u8,
    verify: []const u8,
    risks: []const u8 = "",
    steps: [max_steps]Step = undefined,
    count: usize = 0,

    pub fn items(p: *const Plan) []const Step {
        return p.steps[0..p.count];
    }
};

pub const Result = union(enum) {
    none,
    invalid: []const u8,
    plan: Plan,
};

const shape = " Use goal:, approach:, 2-12 numbered steps like '1. Short title — what changes and where', verify:, and risks: when something could go wrong.";

/// The plan at the top of a script, if it has one. Only the first
/// statement counts, allowing blank lines and comments ahead of it.
/// Searching the whole script would mistake a plan quoted inside a
/// heredoc — documentation or a test about `m.plan` itself — for the
/// real thing, and the shell function rejects a plan anywhere else.
pub fn leading(script: []const u8) Result {
    var lines: Lines = .{ .text = script };
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        if (!isPlanCommand(trimmed)) return .none;
        const heredoc = parseHeredoc(trimmed) orelse
            return .{ .invalid = "m.plan needs a quoted heredoc and no arguments, as in m.plan <<'PLAN' … PLAN; nothing in this script ran." };
        const start = lines.at;
        while (lines.next()) |body_line| {
            const closed = if (heredoc.strip_tabs)
                std.mem.trimStart(u8, std.mem.trimEnd(u8, body_line, "\r"), "\t")
            else
                std.mem.trimEnd(u8, body_line, "\r");
            if (std.mem.eql(u8, closed, heredoc.delimiter)) {
                const end = lines.at - (body_line.len + @intFromBool(lines.at > 0 and lines.at <= script.len and script[lines.at - 1] == '\n'));
                return parse(script[start..end]);
            }
        }
        return .{ .invalid = "the m.plan heredoc never closes, so nothing in this script ran." };
    }
    return .none;
}

fn isPlanCommand(line: []const u8) bool {
    if (!std.mem.startsWith(u8, line, "m.plan")) return false;
    if (line.len == "m.plan".len) return true;
    const next = line["m.plan".len];
    return next == ' ' or next == '\t' or next == '<';
}

fn parseHeredoc(line: []const u8) ?struct { delimiter: []const u8, strip_tabs: bool } {
    var rest = std.mem.trimStart(u8, line["m.plan".len..], " \t");
    if (!std.mem.startsWith(u8, rest, "<<")) return null;
    rest = rest[2..];
    var strip_tabs = false;
    if (rest.len > 0 and rest[0] == '-') {
        strip_tabs = true;
        rest = rest[1..];
    }
    rest = std.mem.trimStart(u8, rest, " \t");
    // Quoted, so a verify line naming a command can't run it through
    // substitution while Bash reads the plan.
    if (rest.len < 2 or (rest[0] != '\'' and rest[0] != '"')) return null;
    const quote = rest[0];
    const end = std.mem.findScalarPos(u8, rest, 1, quote) orelse return null;
    if (end == 1) return null;
    const after = std.mem.trim(u8, rest[end + 1 ..], " \t");
    if (after.len > 0 and after[0] != '#') return null;
    return .{ .delimiter = rest[1..end], .strip_tabs = strip_tabs };
}

const Lines = struct {
    text: []const u8,
    at: usize = 0,

    fn next(l: *Lines) ?[]const u8 {
        if (l.at > l.text.len) return null;
        if (l.at == l.text.len) {
            l.at += 1;
            return null;
        }
        const end = std.mem.findScalarPos(u8, l.text, l.at, '\n') orelse l.text.len;
        const line = l.text[l.at..end];
        l.at = if (end < l.text.len) end + 1 else l.text.len;
        return line;
    }
};

const Field = enum { goal, approach, verify, risks, step };

/// One field a line, with long values allowed to continue on the next
/// line. The shape is deliberately forgiving about labels, bullets and
/// numbering: rejecting a sound plan over punctuation would spend the
/// turn planning is supposed to save. What it won't forgive is a missing
/// approach, too few steps to be a plan, or no way to check the result,
/// since those are the parts that make it more than a task list.
pub fn parse(source: []const u8) Result {
    if (source.len > max_bytes) return .{ .invalid = "the plan is longer than 8 KB, so nothing in this script ran. Say the approach and the steps more briefly." };
    if (!std.unicode.utf8ValidateSlice(source)) return .{ .invalid = "the plan isn't valid UTF-8, so nothing in this script ran." };
    for (source) |c| {
        if ((c < 0x20 and c != '\n' and c != '\t' and c != '\r') or c == 0x7f)
            return .{ .invalid = "the plan carries control bytes, so nothing in this script ran." };
    }

    var plan: Plan = .{ .source = source, .goal = "", .approach = "", .verify = "" };
    var last: ?Field = null;
    var lines: Lines = .{ .text = source };
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(line, "steps:") or std.ascii.eqlIgnoreCase(line, "plan:")) continue;
        if (fieldOf(line)) |found| {
            switch (found.field) {
                .goal => plan.goal = found.value,
                .approach => plan.approach = found.value,
                .verify => plan.verify = found.value,
                .risks => plan.risks = found.value,
                .step => unreachable,
            }
            last = found.field;
            continue;
        }
        if (stepText(line)) |text| {
            if (plan.count == max_steps)
                return .{ .invalid = "the plan has more than 12 steps, so nothing in this script ran. Group the small ones; the steps become the task list." };
            plan.steps[plan.count] = splitStep(text);
            plan.count += 1;
            last = .step;
            continue;
        }
        // A wrapped line joins whatever came before it, and a plan that
        // opens with a bare sentence meant that as its goal.
        if (last) |field| {
            switch (field) {
                .goal => plan.goal = joined(source, plan.goal, line),
                .approach => plan.approach = joined(source, plan.approach, line),
                .verify => plan.verify = joined(source, plan.verify, line),
                .risks => plan.risks = joined(source, plan.risks, line),
                .step => {
                    const step = &plan.steps[plan.count - 1];
                    if (step.detail.len == 0) step.detail = line else step.detail = joined(source, step.detail, line);
                },
            }
        } else {
            plan.goal = line;
            last = .goal;
        }
    }

    if (plan.goal.len == 0) return .{ .invalid = "the plan doesn't say what it's for, so nothing in this script ran." ++ shape };
    if (plan.approach.len == 0) return .{ .invalid = "the plan has no approach, so nothing in this script ran. Say how you'll do it and why that way, not only the steps." ++ shape };
    if (plan.count < 2) return .{ .invalid = "the plan needs at least two steps, so nothing in this script ran. Work with one step doesn't need a plan." ++ shape };
    for (plan.steps[0..plan.count], 0..) |*step, i| {
        const title = waits(step.title, i);
        const detail = waits(step.detail, i);
        if (title.bad or detail.bad) return .{ .invalid = "[after …] on a plan step takes the numbers of earlier steps, as in [after 1,3], or [after none], so nothing in this script ran." };
        step.title = title.text;
        step.detail = detail.text;
        step.after = title.after orelse detail.after orelse chained(i);
        if (step.title.len == 0) return .{ .invalid = "a plan step has no title, so nothing in this script ran." ++ shape };
    }
    if (plan.verify.len == 0) return .{ .invalid = "the plan doesn't say how you'll check the result, so nothing in this script ran." ++ shape };
    return .{ .plan = plan };
}

/// A value and its continuation, which sit next to each other in the
/// source with only the line break between them.
fn joined(source: []const u8, value: []const u8, line: []const u8) []const u8 {
    if (value.len == 0) return line;
    const from = @intFromPtr(value.ptr) - @intFromPtr(source.ptr);
    const to = @intFromPtr(line.ptr) - @intFromPtr(source.ptr) + line.len;
    return source[from..to];
}

fn fieldOf(raw: []const u8) ?struct { field: Field, value: []const u8 } {
    // Markdown habits included: `- **Goal:** …` still names its field.
    var line = std.mem.trimStart(u8, raw, " \t");
    if (std.mem.startsWith(u8, line, "- ") or std.mem.startsWith(u8, line, "* ")) line = std.mem.trimStart(u8, line[2..], " \t");
    line = std.mem.trimStart(u8, line, "*# ");
    const labels = [_]struct { []const u8, Field }{
        .{ "goal", .goal },
        .{ "outcome", .goal },
        .{ "approach", .approach },
        .{ "how", .approach },
        .{ "verify", .verify },
        .{ "verification", .verify },
        .{ "check", .verify },
        .{ "checks", .verify },
        .{ "risks", .risks },
        .{ "risk", .risks },
        .{ "open questions", .risks },
    };
    for (labels) |label| {
        if (line.len <= label[0].len) continue;
        if (!std.ascii.eqlIgnoreCase(line[0..label[0].len], label[0])) continue;
        var rest = std.mem.trimStart(u8, line[label[0].len..], "* ");
        if (rest.len == 0 or rest[0] != ':') continue;
        rest = std.mem.trim(u8, rest[1..], " \t*");
        return .{ .field = label[1], .value = rest };
    }
    return null;
}

fn stepText(line: []const u8) ?[]const u8 {
    var digits: usize = 0;
    while (digits < line.len and digits < 2 and std.ascii.isDigit(line[digits])) : (digits += 1) {}
    if (digits > 0 and digits < line.len and (line[digits] == '.' or line[digits] == ')')) {
        const rest = std.mem.trimStart(u8, line[digits + 1 ..], " \t");
        if (rest.len > 0) return unwrapped(rest);
    }
    for ([_][]const u8{ "- [ ] ", "- ", "* ", "• ", "[ ] " }) |mark| {
        if (std.mem.startsWith(u8, line, mark)) return unwrapped(std.mem.trim(u8, line[mark.len..], " \t"));
    }
    return null;
}

fn unwrapped(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t*");
}

/// `Short title — what changes and where`. The title is what the task
/// panel can show on one row, so the split belongs to the model rather
/// than to a truncation here.
fn splitStep(text: []const u8) Step {
    for ([_][]const u8{ " — ", " – ", " -- ", " - " }) |separator| {
        if (std.mem.find(u8, text, separator)) |at| {
            const title = std.mem.trim(u8, text[0..at], " \t*");
            const detail = std.mem.trim(u8, text[at + separator.len ..], " \t");
            if (title.len > 0 and detail.len > 0) return .{ .title = title, .detail = detail };
        }
    }
    return .{ .title = text };
}

/// The plan as people read it. The terminal, headless stderr and a test
/// all get the same text, so the modes can't drift into different plans.
pub fn render(arena: Allocator, plan: *const Plan, revision: usize) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{s} — {s}\nApproach: {s}\n", .{
        if (revision > 1) "Revised plan" else "Plan",
        plan.goal,
        plan.approach,
    });
    for (plan.items(), 1..) |step, n| {
        try out.print(arena, "{d}. {s}", .{ n, step.title });
        var buf: [64]u8 = undefined;
        if (waitsLabel(&buf, step.after, n - 1)) |label| try out.print(arena, " [{s}]", .{label});
        if (step.detail.len > 0) try out.print(arena, " — {s}", .{step.detail});
        try out.append(arena, '\n');
    }
    try out.print(arena, "Verify: {s}", .{plan.verify});
    if (plan.risks.len > 0) try out.print(arena, "\nRisks: {s}", .{plan.risks});
    return out.toOwnedSlice(arena);
}

/// What one agent remembers about planning. The plan outlives the turn
/// that made it, because a goal's next turn or the user's "keep going"
/// continues the same work; the counts don't, since they're about how
/// this turn is going.
pub const Session = struct {
    current: ?Plan = null,
    owned: []u8 = &.{},
    plans_this_turn: usize = 0,
    failures: usize = 0,
    nudged: bool = false,
    suggested: ?u64 = null,

    pub fn deinit(s: *Session, gpa: Allocator) void {
        gpa.free(s.owned);
        s.* = .{};
    }

    pub fn clear(s: *Session, gpa: Allocator) void {
        s.deinit(gpa);
    }

    pub fn beginTurn(s: *Session) void {
        s.plans_this_turn = 0;
        s.failures = 0;
        s.nudged = false;
    }

    /// Takes a validated plan whose slices point into a script that's
    /// about to be dropped, and answers which plan of this turn it is.
    pub fn accept(s: *Session, gpa: Allocator, plan: Plan) Allocator.Error!usize {
        const source = try gpa.dupe(u8, plan.source);
        const kept = switch (parse(source)) {
            .plan => |value| value,
            .none, .invalid => unreachable, // the same text just parsed
        };
        gpa.free(s.owned);
        s.owned = source;
        s.current = kept;
        s.plans_this_turn += 1;
        // A fresh approach earns a fresh warning if it starts failing too.
        s.failures = 0;
        s.nudged = false;
        return s.plans_this_turn;
    }

    /// A suggestion for this prompt, once. A goal restates itself every
    /// turn, and hearing the same suggestion restated with it would only
    /// teach the model to skip it.
    pub fn suggestionFor(s: *Session, prompt: []const u8) ?[]const u8 {
        const reason = suggest(prompt) orelse return null;
        const hash = std.hash.Wyhash.hash(0, prompt);
        if (s.suggested == hash) return null;
        s.suggested = hash;
        return suggestion(reason);
    }

    /// The mid-turn suggestion, once per stretch of failing scripts. Two
    /// failures is where "the next step is obvious" stops being a safe
    /// bet, and the note rides a tool result the model already has to
    /// read, so it costs no turn either way.
    pub fn noteFailures(s: *Session, count: usize) ?[]const u8 {
        s.failures += count;
        if (s.failures < 2 or s.nudged) return null;
        s.nudged = true;
        return if (s.plans_this_turn > 0)
            "\n[cinnamon: scripts have failed twice since the plan. If the evidence changed the approach, put a revised m.plan first in the next script that changes anything instead of drifting from the old one; ignore this if the next step is obvious.]"
        else
            "\n[cinnamon: two scripts have failed without a plan, so this may be harder than it looked. If the next step isn't obvious, stop and read what you're missing, then put m.plan first in the next script that changes anything.]";
    }
};

pub const Reason = enum { asked, complex, risky };

pub fn suggestion(reason: Reason) []const u8 {
    const tail = " Explore read-only first if you need facts, then put m.plan first in the first script that changes anything, with the work itself after it in that same script. Skip it if exploration shows the change is smaller than the prompt made it look.]";
    return switch (reason) {
        .asked => "\n\n[cinnamon: the user asked for a plan before execution." ++ tail,
        .complex => "\n\n[cinnamon: this looks multi-part enough that a plan may help, though the call is yours." ++ tail,
        .risky => "\n\n[cinnamon: this touches something risky enough that a plan may help, though the call is yours." ++ tail,
    };
}

/// Whether a prompt is worth suggesting a plan for. This is a word list
/// on purpose: asking a decision model would put a request in front of
/// every first turn, and the cost of guessing wrong here is one sentence
/// the model can ignore or a plan it makes on its own judgment anyway.
/// Change intent comes first, so explaining a migration doesn't get told
/// to plan one, and asking for a plan alone gets a plan in the reply
/// rather than a nudge toward executing it.
pub fn suggest(raw: []const u8) ?Reason {
    const text = raw[0..@min(raw.len, max_scanned_prompt)];
    if (hasAny(text, &.{
        "just a plan",           "only a plan",            "plan only",         "don't implement",
        "dont implement",
        "don’t implement",
        "do not implement",      "without implementing",   "don't code",        "dont code",
        "don’t code",
        "no code",               "don't make changes",     "dont make changes",
        "don’t make changes",
        "don't change anything", "do not change anything",
    })) return null;
    if (hasAny(text, &.{
        "plan first",             "plan before",            "planning first", "make a plan",
        "develop a plan",         "write a plan",           "plan of action", "plan this out",
        "plan it out",            "think it through first", "design before",  "before execution",
        "before you start, plan", "start with a plan",
    })) return .asked;
    if (!hasAny(text, &.{
        "add",     "implement", "build",     "create",   "develop",   "refactor",
        "migrate", "redesign",  "rewrite",   "port",     "integrate", "fix",
        "change",  "update",    "remove",    "replace",  "support",   "move",
        "split",   "merge",     "introduce", "convert",  "upgrade",   "optimize",
        "improve", "extend",    "rework",    "overhaul", "set up",    "wire",
        "make",
    })) return null;

    var score: usize = 0;
    // One of these is enough on its own: the work is the approach.
    if (hasAny(text, &.{
        "refactor", "migrate",      "migration",    "redesign",   "rewrite",    "rework",
        "overhaul", "architecture", "from scratch", "greenfield", "end-to-end", "end to end",
    })) score += 3;
    const risk = countAny(text, &.{
        "auth",         "authentication",      "authorization",        "security",      "schema",      "database",
        "breaking",     "backward compatible", "backwards compatible", "compatibility", "data loss",   "concurrency",
        "concurrent",   "protocol",            "encryption",           "credentials",   "permissions", "sandbox",
        "irreversible",
    });
    if (risk > 0) score += 2;
    if (risk > 2) score += 1;
    score += @min(3, countAny(text, &.{
        "across",   "throughout", "multiple",  "several",    "entire",      "whole",
        "full",     "complete",   "system",    "feature",    "integration", "pipeline",
        "workflow", "multi-step", "multistep", "everywhere", "various",
    }));
    // Work that names its own surfaces is work with seams between them.
    const surfaces = countAny(text, &.{
        "tests",    "docs",   "documentation", "readme",   "ui",      "tui",     "cli", "api",
        "settings", "config", "providers",     "terminal", "browser", "storage",
    });
    if (surfaces >= 3) score += 2 else if (surfaces == 2) score += 1;
    const listed = listedItems(text);
    if (listed >= 3) score += 2 else if (listed == 2) score += 1;
    const paths = pathMentions(text);
    if (paths >= 6) score += 2 else if (paths >= 3) score += 1;
    if (raw.len > 1600) score += 2 else if (raw.len > 700) score += 1;
    if (hasAny(text, &.{ "somehow", "figure out", "decide how", "best way", "not sure how" })) score += 1;

    if (score < 3) return null;
    return if (risk > 0) .risky else .complex;
}

fn hasAny(text: []const u8, phrases: []const []const u8) bool {
    for (phrases) |phrase| if (has(text, phrase)) return true;
    return false;
}

fn countAny(text: []const u8, phrases: []const []const u8) usize {
    var count: usize = 0;
    for (phrases) |phrase| count += @intFromBool(has(text, phrase));
    return count;
}

/// A phrase on word boundaries, so `auth` doesn't fire on "author" and
/// `ui` doesn't fire on "build".
fn has(text: []const u8, phrase: []const u8) bool {
    if (phrase.len == 0 or phrase.len > text.len) return false;
    var at: usize = 0;
    while (at + phrase.len <= text.len) : (at += 1) {
        if (!std.ascii.eqlIgnoreCase(text[at .. at + phrase.len], phrase)) continue;
        const before = at == 0 or !std.ascii.isAlphanumeric(text[at - 1]);
        const end = at + phrase.len;
        const after = end == text.len or !std.ascii.isAlphanumeric(text[end]);
        if (before and after) return true;
    }
    return false;
}

fn listedItems(text: []const u8) usize {
    var count: usize = 0;
    var lines: Lines = .{ .text = text };
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len > 2 and stepText(line) != null) count += 1;
    }
    return count;
}

fn pathMentions(text: []const u8) usize {
    var count: usize = 0;
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n,;:()[]{}\"'`");
    while (words.next()) |word| {
        if (std.mem.findScalar(u8, word, '/') != null and std.mem.findScalar(u8, word, '.') != null) count += 1;
    }
    return count;
}

const example =
    \\m.plan <<'PLAN'
    \\goal: refresh tokens without logging anyone out
    \\approach: rotate on the provider path that already owns credentials,
    \\  so the UI never sees a half-written session
    \\1. Rotate in the provider — src/provider/auth.zig owns the expiry check
    \\2. Keep old sessions working — read the previous shape for one release
    \\3. Show the state — the footer names a refresh in progress
    \\verify: zig build test, plus the e2e refresh case
    \\risks: a refresh racing a second request could spend the token twice
    \\PLAN
    \\m.edit src/provider/auth.zig old new
    \\
;

test "a leading plan parses, keeps its continuation, and splits task titles" {
    const t = std.testing;
    const plan = leading(example).plan;
    try t.expectEqualStrings("refresh tokens without logging anyone out", plan.goal);
    try t.expect(std.mem.find(u8, plan.approach, "half-written session") != null);
    try t.expectEqual(@as(usize, 3), plan.count);
    try t.expectEqualStrings("Rotate in the provider", plan.steps[0].title);
    try t.expectEqualStrings("src/provider/auth.zig owns the expiry check", plan.steps[0].detail);
    try t.expectEqualStrings("zig build test, plus the e2e refresh case", plan.verify);
    try t.expect(std.mem.find(u8, plan.risks, "twice") != null);

    // Comments and blank lines may lead; markdown and bullets still parse.
    const loose = leading(
        \\# the work itself
        \\
        \\m.plan <<-"END"
        \\**Goal:** ship it
        \\Approach: the obvious way
        \\- First thing - in a.zig
        \\* Second thing
        \\Verification: run the tests
        \\END
    ).plan;
    try t.expectEqualStrings("ship it", loose.goal);
    try t.expectEqualStrings("First thing", loose.steps[0].title);
    try t.expectEqual(@as(usize, 2), loose.count);

    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const shown = try render(arena.allocator(), &plan, 2);
    try t.expect(std.mem.startsWith(u8, shown, "Revised plan — refresh tokens"));
    try t.expect(std.mem.find(u8, shown, "\n2. Keep old sessions working — ") != null);
    try t.expect(std.mem.find(u8, shown, "\nVerify: zig build test") != null);
}

test "plan steps follow the one above unless they name what they wait for" {
    const t = std.testing;
    const head = "goal: x\napproach: y\nverify: z\n";
    const plan = parse(head ++ "1. Bridge\n2. Core — build it [after none]\n3. Frontend [after 1] — ship it\n4. Check [after 2, 3]\n5. Tell people").plan;
    for ([_]u16{ 0, 0, 0b1, 0b110, 0b1000 }, plan.items()) |wanted, step| try t.expectEqual(wanted, step.after);
    try t.expectEqualStrings("build it", plan.steps[1].detail);
    try t.expectEqualStrings("Frontend", plan.steps[2].title);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const shown = try render(arena.allocator(), &plan, 1);
    try t.expect(std.mem.find(u8, shown, "4. Check [after 2, 3]\n5. Tell people\n") != null);
    // Itself, a later step, step zero, words and nothing at all.
    for ([_][]const u8{ "2", "3", "0", "review", "" }) |bad| {
        var buf: [128]u8 = undefined;
        const source = try std.fmt.bufPrint(&buf, "{s}1. One\n2. Two [after {s}]\n3. Three", .{ head, bad });
        try t.expect(parse(source) == .invalid);
    }
}

test "only the first statement can plan, and a thin plan runs nothing" {
    const t = std.testing;
    // Work first, a plan quoted in a heredoc, and a different command
    // with a similar name are all ordinary scripts.
    for ([_][]const u8{
        "m.edit a.zig old new\n" ++ example,
        "cat > docs.md <<'DOC'\n" ++ example ++ "DOC\n",
        "m.planning --help\n",
        "printf 'm.plan <<'\\''PLAN'\\''\\n'\n",
        "",
    }) |script| try t.expect(leading(script) == .none);

    const bad = [_]struct { []const u8, []const u8 }{
        .{ "m.plan <<'PLAN'\ngoal: x\n1. One\n2. Two\nverify: tests\nPLAN\ntouch ran\n", "no approach" },
        .{ "m.plan <<'PLAN'\ngoal: x\napproach: y\n1. Only\nverify: tests\nPLAN\n", "at least two steps" },
        .{ "m.plan <<'PLAN'\ngoal: x\napproach: y\n1. One\n2. Two\nPLAN\n", "check the result" },
        .{ "m.plan <<PLAN\ngoal: x\nPLAN\n", "quoted heredoc" },
        .{ "m.plan soon <<'PLAN'\ngoal: x\nPLAN\n", "quoted heredoc" },
        .{ "m.plan <<'PLAN'\ngoal: x\n", "never closes" },
        .{ "m.plan <<'PLAN'\ngoal: \x1b[31mx\napproach: y\n1. One\n2. Two\nverify: t\nPLAN\n", "control bytes" },
    };
    for (bad) |case| {
        const result = leading(case[0]);
        try t.expect(result == .invalid);
        try t.expect(std.mem.find(u8, result.invalid, case[1]) != null);
        try t.expect(std.mem.find(u8, result.invalid, "nothing in this script ran") != null);
    }

    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(t.allocator);
    try many.appendSlice(t.allocator, "m.plan <<'PLAN'\ngoal: x\napproach: y\n");
    for (1..14) |n| try many.print(t.allocator, "{d}. Step {d}\n", .{ n, n });
    try many.appendSlice(t.allocator, "verify: t\nPLAN\n");
    try t.expect(std.mem.find(u8, leading(many.items).invalid, "more than 12 steps") != null);
}

test "suggestions follow the work, not questions or a plan alone" {
    const t = std.testing;
    try t.expectEqual(Reason.asked, suggest("plan first, then add the export").?);
    try t.expectEqual(Reason.asked, suggest("develop a plan of action before execution for this").?);
    try t.expectEqual(Reason.complex, suggest("refactor the parser").?);
    try t.expectEqual(Reason.complex, suggest("implement dark mode across settings, the TUI, docs and tests").?);
    try t.expectEqual(Reason.risky, suggest("migrate the database schema and keep backward compatibility").?);
    try t.expect(suggest(
        \\Add an export feature:
        \\- a settings row for the format
        \\- the CLI flag and its docs
        \\- tests for both formats
    ) != null);
    try t.expect(suggest("build a complete plugin system from scratch") != null);

    for ([_][]const u8{
        "fix the typo in the README",
        "explain how the agent loop and its tools work",
        "why does the parser reject this file?",
        "rename foo to bar in src/a.zig",
        "add dark mode",
        "fix the auth refresh bug",
        "run the tests",
        "what does the author of build.zig mean by this?",
        "just give me a plan for splitting the parser, don't implement it",
        "review the migration in this diff for real bugs",
        "",
    }) |prompt| try t.expect(suggest(prompt) == null);
}

test "a session keeps the plan and suggests each way once" {
    const t = std.testing;
    var s: Session = .{};
    defer s.deinit(t.allocator);
    try t.expect(s.suggestionFor("refactor the parser") != null);
    // A goal restating itself doesn't restate the suggestion with it.
    try t.expect(s.suggestionFor("refactor the parser") == null);
    try t.expect(s.suggestionFor("rewrite the lexer") != null);

    try t.expect(s.noteFailures(1) == null);
    try t.expect(std.mem.find(u8, s.noteFailures(1).?, "without a plan") != null);
    try t.expect(s.noteFailures(3) == null);

    try t.expectEqual(@as(usize, 1), try s.accept(t.allocator, leading(example).plan));
    try t.expectEqualStrings("Rotate in the provider", s.current.?.steps[0].title);
    try t.expect(s.noteFailures(1) == null);
    try t.expect(std.mem.find(u8, s.noteFailures(1).?, "revised m.plan") != null);
    try t.expectEqual(@as(usize, 2), try s.accept(t.allocator, leading(example).plan));

    // The next turn continues the same plan with fresh counts.
    s.beginTurn();
    try t.expect(s.current != null and s.plans_this_turn == 0);
    try t.expectEqual(@as(usize, 1), try s.accept(t.allocator, leading(example).plan));
    s.clear(t.allocator);
    try t.expect(s.current == null);
}
