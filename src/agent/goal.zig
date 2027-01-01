//! `/goal`: keep starting turns until the model says the goal is met.
//!
//! The verdict is the last line of an ordinary reply, so deciding whether
//! to go on normally costs no request. Optional review checks only a
//! proposed completion against the original goal. `/autoresearch` is the same
//! loop with instructions for running experiments against a measurement.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Job = @import("../config/settings_job.zig").Job;
const Digest = @import("../core/artifact.zig").Digest;
const Evaluation = @import("../core/completion.zig");
const criteria = @import("../core/criteria.zig");
const Checks = @import("../core/goal_checks.zig");
const gates = @import("../core/goal_gates.zig");
const interrupt = @import("../core/interrupt.zig");
const criteria_lead = @import("compact.zig").criteria_lead;

const Review = enum { off, complete, partial, unavailable, missing, local_gap };
/// Turns before a goal stops to check in; `/goal resume` grants as many again.
pub const max_turns = 50;
/// Turns in a row without a tool call or a verdict.
const max_stalled = 2;
const review_wait_ms = 2000;

pub const PendingClarify = struct {
    job: Job,
    proposed: []u8,
    started: std.Io.Timestamp,
};

pub const Verdict = enum { done, blocked };
pub const Clarification = enum { none, accepted, rejected, unavailable };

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

/// Extracts an optional inline self-clarification block:
///   GOAL: DEFINE
///   <concrete goal>
///   END GOAL
pub fn parseDefinition(answer: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, answer, '\n');
    var start: ?usize = null;
    var offset: usize = 0;
    while (lines.next()) |raw| {
        const line_end = offset + raw.len;
        const next_offset = if (line_end < answer.len) line_end + 1 else line_end;
        const trimmed = std.mem.trim(u8, raw, " \t\r*_`.");
        if (start == null) {
            if (std.ascii.eqlIgnoreCase(trimmed, "GOAL: DEFINE")) start = next_offset;
        } else if (std.ascii.eqlIgnoreCase(trimmed, "END GOAL")) {
            const body = std.mem.trim(u8, answer[start.?..offset], " \t\r\n");
            if (body.len == 0 or body.len > 1024) return null;
            return body;
        }
        offset = next_offset;
    }
    return null;
}

/// Restated every turn like a goal. The log and commits hold the state, so
/// the work can be picked up from a conversation that never saw it.
const research_rules =
    \\
    \\
    \\Set up once:
    \\- If an autoresearch/* branch already has a log for this objective, continue from it. Run `m.tradeoff --history autoresearch.metrics` and reconcile pending (no measurement) or measured (no recorded outcome) trials against the worktree and log before starting another. Legacy rows have no recorded parents.
    \\- Otherwise make a new autoresearch/NAME branch in its own git worktree, and work only there. Leave the user's checkout and uncommitted changes alone; if the objective depends on those changes, copy them into the worktree and commit them first. Without git, work in a copy of the directory and save each best version.
    \\- Choose the metrics that matter: one if the objective is single-minded, more when it implies a tradeoff (such as speed vs memory or accuracy vs size). For each, note lower or higher is better, unit, exact command, and any hard limit or priority the user gave. List the checks that must keep passing.
    \\- Measure the unchanged code several times to get each metric's baseline and noise. Record all of this at the top of autoresearch.md in the worktree and keep a structured metric log in autoresearch.metrics (lines of `metric NAME lower|higher [UNIT] [min=X] [max=X] [weight=W]`, then `baseline VAL[±NOISE]...`), then commit both.
    \\
    \\For a finite design space, freeze `#axis NAME VALUE VALUE ...` lines (baseline choices first; ≤12 axes, product ≤4096), `#point baseline 0`, `#budget N` (total full attempts incl baseline, ≤128), and `#policy grid` for exhaustive runs (surrogate for limited budgets, population for crossover) in autoresearch.metrics. IDs start at 0, last axis varies fastest. Run `m.tradeoff --search autoresearch.metrics` with setup and after each result. Reconcile PENDING first. Try next_id/config; append `#point NAME ID` with #trial unless promoting an existing proxy (reuse its name and point). End this search at EXHAUSTED, BUDGET, SCREENED or optional `#patience N` PLATEAU; report coverage, not global optimality.
    \\Freeze at least one blind spot as `#require CHECK DESCRIPTION` when possible. Record independent `#challenge NAME CHECK pass|fail` for baseline and each measured trial before charting. Use --search validated, not charts alone; missing or failed required checks block promotion. Keep close archive alternatives for retest; optional `#sample NAME VAL...` rows require equal aligned repeats for all eligible measurements. Only with a representative cheap proxy, screen a frozen batch before #trial with `#fidelity lower FRACTION` and `#proxy NAME SCORE` (+ #point for each if using axes); only run promoted names at full fidelity, never rank proxies as measurements.
    \\
    \\For each experiment:
    \\1. Pick one untried idea. Before editing, append `#trial NAME PARENT[,PARENT...] IDEA` to autoresearch.metrics with a fresh name and actual earlier measured parent names (e.g. baseline). Preserve that line on rollback. If checks fail, append `#result NAME failed REASON` instead of a measurement, restore code and log the failure.
    \\2. Run the checks and all measurements in one script, with a timeout that fits. Append the new row (`NAME VAL[±NOISE]... [ref=...] [note=...]`) to autoresearch.metrics and run `m.tradeoff --charts autoresearch.metrics` (add `--current NAME` for the current best row if the branch head moved) to get the deterministic keep/frontier/drop verdict, Pareto frontier, tradeoff choices and chart blocks.
    \\3. Repeat close results, then act on the verdict:
    \\   - Keep on autoresearch/NAME if checks pass and it wins cleanly or leads the user's weighted objective.
    \\   - Frontier if checks pass and it wins on one metric while regressing another without being dominated: commit it on a side branch autoresearch/NAME-expN (or a saved copy) and switch back to autoresearch/NAME, updating its ref= in autoresearch.metrics.
    \\   - Drop otherwise, and restore the changed files.
    \\4. After measurement append `#result NAME kept|frontier|dropped [DETAIL]` (choose one status) to autoresearch.metrics. Add a line to autoresearch.md with the idea, each metric, status (kept, frontier + branch, or dropped), and the tradeoff in plain words; note any earlier frontier version it now dominates. Commit the logs, along with the change if you kept it.
    \\
    \\Never change the measurements, their inputs or the checks to get better numbers. Run experiments that share a machine's resources one at a time. Failed ideas are normal: when you run out, reread the log and the code, combine frontier ideas or near misses, or try something bolder.
    \\
    \\After keeping a change or saving a frontier version, paste the ```chart fences from `m.tradeoff --charts` (baseline first, one per metric) in the text before your next tool call, so it costs no extra turn. Include the final charts when you finish.
    \\
    \\Keep going without stopping to report progress or to ask permission for the next experiment. When you finish, run `m.tradeoff --charts autoresearch.metrics` and recommend only a retained --search validated version (if none, say so): explain why it best fits the objective, give baselines and gains, and list the branch and kept commits. If tradeoffs produced other worthwhile frontier versions, lay them out as concrete choices ("if you prioritize X / can accept Y, use REF — you get ..., costing ...") and call out any knee or diminishing return. If the objective leaves the winner genuinely open, state which preference would flip your pick. End that reply with one of these alone on its last line:
    \\GOAL: DONE only when the objective's own target or limit is reached and checked. Without one, finish after checking and reporting a declared finite search's stopping condition and validated results, otherwise keep experimenting.
    \\GOAL: BLOCKED when only the user can unblock it; say what you need first.
;

/// Session metadata deliberately excludes expanded commands, verdicts and
/// automatic execution state. The criteria are rebuilt from the original text.
pub const Saved = struct {
    objective: []const u8,
    updates: []const u8 = "",
    clarified: []const u8 = "",
    policy: gates.Policy = .{},
    no_ask: bool = false, // legacy snapshots
    status: [Checks.limit]Checks.Status = @splat(.missing),
    natural: bool = false,
    semantic: bool = false,
    initial: [Checks.limit]?Digest = @splat(null),
};

pub const Goal = struct {
    gpa: Allocator,
    /// Owned; empty when there is no goal.
    objective: []u8 = &.{},
    // Check criteria and file targets borrow objective. Keep it stable.
    updates: []u8 = &.{},
    /// Owned; aligned self-clarification proposed by the model. Never replaces objective.
    clarified: []u8 = &.{},
    clarification: Clarification = .none,
    policy: gates.Policy = .{},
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
    review: Review = .off,
    evaluation: Evaluation = .{},
    checks: ?Checks = null,
    // In ordinary chat, never schedule another turn on the user's behalf.
    natural: bool = false,
    following: bool = false,
    /// The spending total in use is this goal's, not an earlier one's.
    budgeted: bool = false,
    /// The user asked to go on, which a reached spending limit allows once.
    resumed: bool = false,

    pub fn deinit(g: *Goal) void {
        g.clear();
    }

    pub fn clear(g: *Goal) void {
        g.gpa.free(g.objective);
        g.gpa.free(g.updates);
        g.gpa.free(g.clarified);
        g.* = .{ .gpa = g.gpa };
    }

    pub fn set(g: *Goal, kind: Kind, objective: []const u8) !void {
        const copy = try g.gpa.dupe(u8, objective);
        g.clear();
        g.objective = copy;
        g.kind = kind;
        g.state = .active;
    }

    pub fn invalidateChecks(g: *Goal) void {
        if (g.checks) |*checks| checks.invalidate();
        g.evaluation.invalidate();
    }

    pub fn evaluationSummary(g: *const Goal, arena: Allocator) ![]const u8 {
        if (g.checks) |*checks| return checks.summary(arena);
        return g.evaluation.summary(arena);
    }

    pub fn enableReview(g: *Goal) void {
        g.checks = Checks.init(g.objective);
        g.checks.?.semantic = true;
    }

    pub fn enableEvidence(g: *Goal, env: *const std.process.Environ.Map) void {
        if (g.kind == .goal and std.mem.eql(u8, env.get("SAIREN_GOAL_REVIEW") orelse "", "evidence"))
            g.checks = Checks.init(g.objective);
    }

    pub fn snapshot(g: *const Goal) ?Saved {
        const checks = if (g.checks) |*c| c else return null;
        var saved: Saved = .{ .objective = g.objective, .updates = g.updates, .clarified = g.clarified, .policy = g.policy, .natural = g.natural, .semantic = checks.semantic };
        for (checks.items[0..checks.count], 0..) |item, i| {
            saved.status[i] = item.status;
            saved.initial[i] = item.initial;
        }
        return saved;
    }

    pub fn restore(g: *Goal, saved: ?Saved) !void {
        const data = saved orelse return g.clear();
        // A snapshot can borrow both slices from this same goal.
        const updates = try g.gpa.dupe(u8, data.updates);
        errdefer g.gpa.free(updates);
        const clarified = try g.gpa.dupe(u8, data.clarified);
        errdefer g.gpa.free(clarified);
        try g.set(.goal, data.objective);
        g.updates = updates;
        g.clarified = clarified;
        g.clarification = if (clarified.len > 0) .accepted else .none;
        g.policy = data.policy;
        if (data.no_ask) g.policy.questions = true;
        g.state = .paused;
        g.natural = data.natural;
        g.checks = Checks.parse(g.objective, g.natural);
        const checks = &g.checks.?;
        checks.semantic = data.semantic;
        for (checks.items[0..checks.count], 0..) |*item, i| {
            item.status = data.status[i];
            item.initial = data.initial[i];
        }
        // The working tree could have changed while the session was closed.
        checks.invalidate();
    }

    pub fn userPrompt(g: *Goal, arena: Allocator, io: std.Io, env: *const std.process.Environ.Map, text: []const u8) ![]const u8 {
        if (g.state == .active and !g.following) return g.steer(arena, io, env, text);
        return g.chat(arena, env, text);
    }

    /// A passive objective rides a normal request. It never substitutes the
    /// earlier objective for the latest user instruction or starts a loop.
    pub fn chat(g: *Goal, arena: Allocator, env: *const std.process.Environ.Map, text: []const u8) ![]const u8 {
        if (g.state == .none) {
            if (!std.mem.eql(u8, env.get("SAIREN_GOAL_REVIEW") orelse "", "evidence") or
                text.len > 4096 or !criteria.actionable(text)) return text;
            const parsed = Checks.parse(text, true);
            if (parsed.count == 0 or parsed.overflow) return text;
            try g.set(.goal, text);
            g.natural = true;
            g.following = true;
            g.checks = Checks.parse(g.objective, true);
        }
        if (!g.following) return text;
        g.state = .active;
        g.turns += 1;
        const details = try g.checks.?.summary(arena);
        defer arena.free(details);
        return std.mem.concat(arena, u8, &.{
            text,
            criteria_lead ++ " Follow the current request; don't resume unrelated work or treat a milestone as the whole objective.",
            details,
            "\nWhen working on this objective, use m.verify goalN COMMAND [ARGS...] with each exact label and a meaningful check after the last edit. Batch checks, avoid secrets. Only if all criteria are met, report the evidence and end with GOAL: DONE on its own line. Otherwise state remaining gaps; no extra turn is required.]",
        });
    }

    pub fn activate(g: *Goal) void {
        g.following = false;
        g.state = .active;
        g.leg = 0;
        g.stalled = 0;
    }

    /// The user's own `/goal resume` or `.`, not an answer it waited for.
    pub fn @"resume"(g: *Goal) void {
        g.activate();
        g.resumed = true;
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
        const show = g.checks != null or g.evaluation.required or g.evaluation.count > 0;
        const details = if (show) try g.evaluationSummary(arena) else "";
        defer if (show) arena.free(details);
        const instructions = try g.policy.instructions(arena);
        defer arena.free(instructions);
        const clarified_note = if (g.clarified.len > 0)
            try std.mem.concat(arena, u8, &.{ "\nClarified goal (aligned with original):\n", g.clarified })
        else switch (g.clarification) {
            .rejected => try arena.dupe(u8, "\nYour last GOAL: DEFINE clarification was not aligned with the original goal. Keep working against the original goal and updates."),
            .unavailable => try arena.dupe(u8, "\nGoal clarification review was unavailable. Keep working against the original goal and updates."),
            .none => if (!g.sent) try arena.dupe(u8, "\nAfter exploring, you may optionally state a single concrete, aligned goal definition once (no extra turn needed):\nGOAL: DEFINE\n<concrete goal>\nEND GOAL") else "",
            .accepted => "",
        };
        defer if (clarified_note.len > 0) arena.free(clarified_note);
        return std.mem.concat(arena, u8, &.{
            if (g.sent) "The goal isn't marked finished. Continue with the next unfinished step." else "Goal mode is on. Work until this goal is met.",
            if (g.review == .partial or g.review == .unavailable) "\nThe last completion was not accepted. Check for omissions and briefly state the result for each requirement." else "",
            "\n\nGoal:\n",
            g.objective,
            g.updates,
            clarified_note,
            instructions,
            details,
            if (g.checks != null and g.checks.?.semantic) "\nIndependent review: exercise the actual requested behavior, not just prerequisites. Briefly report the observed outcome and any gaps for each criterion. The commands and report go to a local reviewer; omit secrets." else "",
            if (g.checks == null) "\nUse m.verify LABEL COMMAND [ARGS...] for relevant checks. Reuse the same label to resolve a failure. Check after the last edit. Separate unverified claims from observed outcomes." else "",
            if (g.checks != null) "\nFor each criterion run m.verify goalN COMMAND [ARGS...] with its exact label above and a meaningful check after the last edit. Batch checks together. Do not include secrets in commands. An exit code alone is not proof. If more than 8 criteria, ask the user to split the goal and mark blocked." else "",
            "\n\nKeep going without stopping to report progress or to ask permission for the next step. " ++
                "Before you finish, check every part of the goal against real evidence, such as a test run or the changed files. " ++
                "End your final reply with one of these alone on its last line:\n" ++
                "GOAL: DONE when the whole goal is met and checked.\n" ++
                "GOAL: BLOCKED when only the user can unblock it; say what you need first.",
        });
    }

    fn classify(g: *Goal, arena: Allocator, io: std.Io, env: *const std.process.Environ.Map, text: []const u8) !gates.Change {
        if (gates.local(text)) |change| return change;
        if (text.len + g.objective.len + g.updates.len > 4095) return .{};
        const state = try std.json.Stringify.valueAlloc(arena, .{ .goal = g.objective, .updates = g.updates, .latest = text }, .{});
        const result = try g.decision(arena, io, env, "--sairen-goal-adjust", state);
        return std.json.parseFromSliceLeaky(gates.Change, arena, result, .{});
    }

    pub fn steer(g: *Goal, arena: Allocator, io: std.Io, env: *const std.process.Environ.Map, text: []const u8) ![]const u8 {
        if (g.kind != .goal or g.state != .active or g.following) return text;
        const change = g.classify(arena, io, env, text) catch return text;
        if (change.empty()) return text;
        const next = try std.mem.concat(g.gpa, u8, &.{ g.updates, if (g.updates.len == 0) "\nGoal updates (latest wins on conflicts):\n" else "\n", text });
        g.gpa.free(g.updates);
        g.updates = next;
        g.policy.apply(change);
        if (change.semantic) {
            g.gpa.free(g.clarified);
            g.clarified = &.{};
            g.clarification = .none;
            g.invalidateChecks();
        }
        const instructions = try g.policy.instructions(arena);
        defer arena.free(instructions);
        return std.mem.concat(arena, u8, &.{ text, "\n[This updates the ongoing goal. Satisfy the original goal and all updates; later corrections take precedence.", instructions, "]" });
    }

    pub fn clarificationStatus(g: *const Goal, arena: Allocator) ![]const u8 {
        if (g.clarified.len > 0)
            return std.mem.concat(arena, u8, &.{ "\nClarified goal (aligned):\n", g.clarified });
        return switch (g.clarification) {
            .rejected => "\nClarification: rejected (kept original goal)",
            .unavailable => "\nClarification: unavailable (kept original goal)",
            .none, .accepted => "",
        };
    }

    /// Starts an inline GOAL: DEFINE ... END GOAL alignment check so it can
    /// overlap with tool calls in the same assistant reply. Never replaces
    /// `objective` and fails closed when unavailable or misaligned.
    pub fn beginClarify(g: *Goal, io: std.Io, env: ?*const std.process.Environ.Map, answer: []const u8, immediate: *?[]const u8) ?PendingClarify {
        immediate.* = null;
        if (g.kind != .goal or g.state != .active or g.following or g.clarified.len > 0) return null;
        const proposed = parseDefinition(answer) orelse return null;
        const unavail = "Goal clarification unavailable; keeping the original goal.";
        const vars = env orelse {
            g.clarification = .unavailable;
            immediate.* = unavail;
            return null;
        };
        // With no decider there is nobody to ask, so don't start a worker.
        if (vars.get("SAIREN_DECIDER")) |decider| if (std.mem.eql(u8, decider, "off")) {
            g.clarification = .unavailable;
            immediate.* = unavail;
            return null;
        };
        var storage = std.heap.ArenaAllocator.init(g.gpa);
        defer storage.deinit();
        const arena = storage.allocator();
        const state = std.json.Stringify.valueAlloc(arena, .{ .objective = g.objective, .updates = g.updates, .proposed = proposed }, .{}) catch {
            g.clarification = .unavailable;
            immediate.* = unavail;
            return null;
        };
        if (state.len > 4095) {
            g.clarification = .unavailable;
            immediate.* = "Goal clarification skipped: input too long.";
            return null;
        }
        const proposed_copy = g.gpa.dupe(u8, proposed) catch {
            g.clarification = .unavailable;
            immediate.* = unavail;
            return null;
        };
        var job = Job.start(g.gpa, io, vars, &.{"--sairen-goal-clarify"}) catch {
            g.gpa.free(proposed_copy);
            g.clarification = .unavailable;
            immediate.* = unavail;
            return null;
        };
        job.answer(io, state) catch {
            job.deinit(g.gpa, io);
            g.gpa.free(proposed_copy);
            g.clarification = .unavailable;
            immediate.* = unavail;
            return null;
        };
        return .{ .job = job, .proposed = proposed_copy, .started = std.Io.Clock.awake.now(io) };
    }

    pub fn cancelClarify(g: *Goal, io: std.Io, pending: *PendingClarify) void {
        pending.job.deinit(g.gpa, io);
        g.gpa.free(pending.proposed);
    }

    pub fn finishClarify(g: *Goal, io: std.Io, pending: *PendingClarify) ?[]const u8 {
        defer pending.job.deinit(g.gpa, io);
        defer g.gpa.free(pending.proposed);
        if (g.kind != .goal or g.state != .active or g.following or g.clarified.len > 0) return null;
        const unavail = "Goal clarification unavailable; keeping the original goal.";
        while (!interrupt.requested() and pending.started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() < review_wait_ms) {
            const done = pending.job.poll(g.gpa, io) catch {
                g.clarification = .unavailable;
                return unavail;
            };
            if (done) |ok| {
                if (!ok) {
                    g.clarification = .unavailable;
                    return unavail;
                }
                const result = std.mem.trimEnd(u8, pending.job.output.items, "\n");
                if (std.mem.eql(u8, result, "aligned")) {
                    g.clarified = pending.proposed;
                    pending.proposed = &.{};
                    g.clarification = .accepted;
                    return "Goal clarified and aligned.";
                }
                if (std.mem.eql(u8, result, "misaligned")) {
                    g.clarification = .rejected;
                    return "Goal clarification rejected: not aligned with the original goal.";
                }
                g.clarification = .unavailable;
                return unavail;
            }
            io.sleep(.fromMilliseconds(5), .awake) catch {
                g.clarification = .unavailable;
                return unavail;
            };
        }
        g.clarification = .unavailable;
        return unavail;
    }

    /// Checks an inline GOAL: DEFINE ... END GOAL block against the original
    /// user objective and updates using the decision worker. Never replaces
    /// `objective` and fails closed when unavailable or misaligned.
    pub fn tryClarify(g: *Goal, io: std.Io, env: ?*const std.process.Environ.Map, answer: []const u8) ?[]const u8 {
        var immediate: ?[]const u8 = null;
        var pending = g.beginClarify(io, env, answer, &immediate) orelse return immediate;
        return g.finishClarify(io, &pending);
    }

    fn say(g: *Goal, comptime fmt: []const u8, args: anytype) []const u8 {
        return std.fmt.bufPrint(&g.note, fmt, args) catch unreachable;
    }

    /// Run before the final task list is printed, so both the list and
    /// the goal use the same decision. Never retry or spend a chat turn.
    pub fn checkCompletion(g: *Goal, io: std.Io, env: ?*const std.process.Environ.Map, answer: []const u8) void {
        g.review = .off;
        if (g.kind != .goal or g.state != .active or verdict(answer) != .done) return;
        const report_only = if (env) |vars| std.mem.eql(u8, vars.get("SAIREN_GOAL_REVIEW") orelse "", "1") else false;
        // Preserve the opt-in report-only comparison arm unless the user
        // explicitly requested verification for this goal.
        g.evaluation.validate(io);
        if (g.checks == null and (!report_only or g.evaluation.required) and g.evaluation.gap() != null) {
            g.review = .local_gap;
            return;
        }
        const vars = env orelse return;
        if (g.checks) |*checks| {
            checks.feedback = null;
            checks.validate(io);
            if (checks.count == 0 or checks.overflow or checks.missing() != null) {
                g.review = .missing;
                return;
            }
        } else if (!report_only and !g.policy.semantic) return;
        g.review = g.ask(io, vars, answer) catch .unavailable;
        // A concurrent write during model review must not inherit approval.
        if (g.review == .complete and g.evaluation.target != null) {
            g.evaluation.validate(io);
            if (g.evaluation.gap() != null) g.review = .local_gap;
        }
        if (g.review == .complete) if (g.checks) |*checks| {
            if (!checks.allDirect() or g.policy.semantic) checks.validate(io);
            if (checks.missing() != null) g.review = .missing;
        };
    }

    fn ask(g: *Goal, io: std.Io, env: *const std.process.Environ.Map, answer: []const u8) !Review {
        const text = std.mem.trimEnd(u8, answer, " \t\r\n");
        const end = std.mem.findScalarLast(u8, text, '\n') orelse return .partial;
        const report = std.mem.trim(u8, text[0..end], " \t\r\n");
        if (report.len == 0) return .partial;
        if (g.checks) |*checks| if (checks.allDirect() and !g.policy.semantic) return .complete;
        // One pipe write plus newline, never a clipped objective or report.
        var buf: [4095]u8 = undefined;
        var storage = std.heap.ArenaAllocator.init(g.gpa);
        defer storage.deinit();
        const state = if (g.checks) |*checks| blk: {
            const updates = if (g.policy.semantic) g.updates else "";
            const with_clarified = try checks.payloadWith(storage.allocator(), report, updates, g.clarified);
            // Advisory refinement must never push an otherwise reviewable payload over the pipe cap.
            break :blk if (with_clarified.len <= buf.len or g.clarified.len == 0)
                with_clarified
            else
                try checks.payloadWith(storage.allocator(), report, updates, "");
        } else blk: {
            if (g.clarified.len > 0) {
                if (std.fmt.bufPrint(&buf, "Original objective: {s}{s}\nAligned clarification (advisory, does not replace original): {s}\nFinal report: {s}", .{ g.objective, g.updates, g.clarified, report })) |s|
                    break :blk s
                else |_| {}
            }
            break :blk try std.fmt.bufPrint(&buf, "Original objective: {s}{s}\nFinal report: {s}", .{ g.objective, g.updates, report });
        };
        if (state.len > buf.len) return .unavailable;
        // A restored goal can outlive the environment that enabled it.
        // Never route expanded checks through the report-only worker.
        const result = try g.decision(storage.allocator(), io, env, if (g.checks != null) "--sairen-goal-checks" else "--sairen-goal-review", state);
        if (std.mem.eql(u8, result, "complete")) return .complete;
        if (std.mem.eql(u8, result, "partial")) return .partial;
        if (g.checks) |*checks| if (checks.semantic) {
            const split = std.mem.findScalar(u8, result, ' ') orelse return .unavailable;
            const n = std.fmt.parseInt(usize, result[split + 1 ..], 10) catch return .unavailable;
            if (n == 0 or n > checks.count) return .unavailable;
            const reason = std.meta.stringToEnum(Checks.Feedback.Reason, result[0..split]) orelse return .unavailable;
            checks.feedback = .{ .index = n, .reason = reason };
            return .partial;
        };
        return .unavailable;
    }

    fn decision(g: *Goal, arena: Allocator, io: std.Io, env: *const std.process.Environ.Map, flag: []const u8, state: []const u8) ![]const u8 {
        if (state.len > 4095) return error.InputTooLong;
        var job = try Job.start(g.gpa, io, env, &.{flag});
        defer job.deinit(g.gpa, io);
        try job.answer(io, state);
        const start = std.Io.Clock.awake.now(io);
        while (!interrupt.requested() and start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() < review_wait_ms) {
            if (try job.poll(g.gpa, io)) |ok| {
                if (!ok) return error.Unavailable;
                return arena.dupe(u8, std.mem.trimEnd(u8, job.output.items, "\n"));
            }
            try io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.Unavailable;
    }

    pub fn accepts(g: *const Goal, answer: []const u8) bool {
        if (g.state == .paused or verdict(answer) != .done) return false;
        return g.review == .complete or (g.checks == null and g.review == .off and g.evaluation.gap() == null);
    }

    /// Takes in a finished turn and returns what to tell the user. A null
    /// answer is a turn that was interrupted, refused or cut off.
    pub fn settle(g: *Goal, answer: ?[]const u8, worked: bool) ?[]const u8 {
        if (g.state == .none or g.state == .paused or (g.checks != null and g.state != .active)) return null;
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
                if (!g.accepts(text)) {
                    g.state = .paused;
                    if (g.review == .local_gap) return switch (g.evaluation.gap().?) {
                        .failure => |label| g.say("Goal paused: {s} failed. /eval shows checks; /goal resume to retry.", .{label}),
                        .missing => "Goal paused: no passing verification. /goal resume to run a meaningful m.verify check.",
                        .stale => "Goal paused: verification predates an edit. /goal resume to recheck.",
                        .overflow => "Goal paused: too many checks. Start a new goal with at most 32 labels.",
                    };
                    if (g.review == .missing) {
                        const checks = &g.checks.?;
                        if (checks.overflow or checks.count == 0) return "Goal paused: evidence needs 1-8 criteria. Set a new /goal.";
                        const n = checks.missing().?;
                        return g.say("Goal paused: evidence for goal{d} is {t}. /goal shows all checks; /goal resume continues.", .{ n, checks.items[n - 1].status });
                    }
                    if (g.checks) |checks| if (checks.feedback) |f|
                        return g.say("Goal paused: goal{d}: {s}. /eval shows details; /goal resume continues.", .{ f.index, f.text() });
                    return if (g.review == .partial)
                        "Goal paused: review found insufficient evidence for the full objective. /goal resume to address gaps."
                    else
                        "Goal paused: completion review unavailable or input too long. /goal resume to retry.";
                }
                const turns = g.turns;
                // Retain only local labels and outcomes for /eval, not the objective.
                g.evaluation.target = null;
                g.evaluation.initial = null;
                const evaluation = g.evaluation;
                g.clear();
                g.evaluation = evaluation;
                return g.say("{s} done in {d} turn{s}.", .{ title, turns, if (turns == 1) "" else "s" });
            },
            .blocked => {
                g.state = if (g.following) .paused else .blocked;
                return g.say("{s} blocked. Your next prompt continues it.", .{title});
            },
        };
        if (g.state != .active) return null;
        if (g.following) {
            g.state = .paused;
            return "Objective still open. /goal shows the checks; /goal clear drops it.";
        }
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
    try t.expect(std.mem.find(u8, first, "m.tradeoff --search") != null);
    try t.expect(std.mem.find(u8, first, "#point") != null);
    try t.expect(std.mem.find(u8, first, "Frontier") != null);
    try t.expect(std.mem.find(u8, first, "autoresearch/NAME-expN") != null);
    try t.expect(std.mem.find(u8, first, "if you prioritize X") != null);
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
    const plain = try g.message(arena.allocator());
    try t.expect(std.mem.find(u8, plain, "Goal mode is on.") != null);
    try t.expect(std.mem.find(u8, plain, "Frontier") == null);
}

test "a disputed completion preserves the objective and cannot finish tasks" {
    var g: Goal = .{ .gpa = std.testing.allocator };
    defer g.deinit();
    try g.set(.goal, "diff and merge");
    const reply = "Diff works.\nGOAL: DONE";
    for ([_]Review{ .partial, .unavailable }) |review| {
        g.review = review;
        try std.testing.expect(!g.accepts(reply));
        try std.testing.expect(g.settle(reply, true) != null and g.state == .paused);
        try std.testing.expectEqualStrings("diff and merge", g.objective);
        g.activate();
    }
    g.review = .complete;
    try std.testing.expect(g.accepts(reply));
    try std.testing.expect(g.settle(reply, true) != null and g.state == .none);
}

test "a report cannot satisfy missing checks; resume preserves labels and replacement clears them" {
    var g: Goal = .{ .gpa = std.testing.allocator };
    defer g.deinit();
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("SAIREN_GOAL_REVIEW", "evidence");
    try g.set(.goal, "Review diff; merge safely");
    g.enableEvidence(&env);
    g.checks.?.record("goal1", 0, "diff-test");
    const answer = "All tests pass.\nGOAL: DONE";
    g.checkCompletion(std.testing.io, &env, answer);
    try std.testing.expect(!g.accepts(answer));
    try std.testing.expect(std.mem.find(u8, g.settle(answer, true).?, "goal2") != null);
    g.activate();
    const msg = try g.message(std.testing.allocator);
    defer std.testing.allocator.free(msg);
    try std.testing.expect(std.mem.find(u8, msg, "goal1 [passed]") != null);
    try g.set(.goal, "different goal");
    g.enableEvidence(&env);
    try std.testing.expectEqual(@as(?usize, 1), g.checks.?.missing());
}

test "tool-only amendments preserve evidence and need no semantic verdict" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    var env: std.process.Environ.Map = .init(storage.allocator());
    var g: Goal = .{ .gpa = t.allocator };
    defer g.deinit();
    try g.set(.goal, "Test parser");
    g.evaluation.required = true;
    g.evaluation.observe("parser", 0, "");
    _ = try g.steer(storage.allocator(), t.io, &env, "No web search; no subagents; allow web search");
    try t.expect(g.policy.delegation and !g.policy.web_search and !g.policy.semantic);
    try t.expect(gates.local("Explain 'no subagents'") == null);
    const answer = "Test passed.\nGOAL: DONE";
    g.checkCompletion(t.io, &env, answer);
    try t.expect(g.review == .off and g.accepts(answer));
}

test "question policy survives goal turns and restore but not replacement" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var env: std.process.Environ.Map = .init(arena);
    var g: Goal = .{ .gpa = t.allocator };
    defer g.deinit();
    try g.set(.goal, "Check parser");
    g.enableReview();
    _ = try g.steer(arena, t.io, &env, "Do not talk to me again!; no subagents; no web search");
    try g.restore(g.snapshot());
    try t.expect(g.policy.questions and g.policy.delegation and g.policy.web_search);
    _ = try g.userPrompt(arena, t.io, &env, "You can ask me again");
    try t.expect(g.policy.questions); // paused aside
    g.activate();
    const msg = try g.message(arena);
    try t.expect(std.mem.find(u8, msg, "Do not use m.ask") != null);
    try t.expectEqualStrings("Check parser", g.checks.?.items[0].criterion);
    _ = try g.userPrompt(arena, t.io, &env, "You can ask me again");
    try t.expect(!g.policy.questions and g.policy.delegation and g.policy.web_search);
    _ = try g.steer(arena, t.io, &env, "No more questions");
    try g.set(.goal, "Another task");
    try t.expect(!g.policy.questions and !g.policy.delegation and !g.policy.web_search and g.updates.len == 0);
}

test "saved goal owns restored text, drops commands and never restores a pass" {
    var g: Goal = .{ .gpa = std.testing.allocator };
    defer g.deinit();
    try g.set(.goal, "diff;merge");
    g.enableReview();
    g.checks.?.record("goal1", 0, "private-expanded-argument");
    g.checks.?.record("goal2", 1, "different-command");
    const encoded = try std.json.Stringify.valueAlloc(g.gpa, g.snapshot(), .{});
    defer g.gpa.free(encoded);
    try std.testing.expect(std.mem.find(u8, encoded, "private-expanded-argument") == null);
    try g.restore(g.snapshot());
    try std.testing.expect(g.state == .paused);
    try std.testing.expect(g.checks.?.semantic);
    try std.testing.expectEqualStrings("diff", g.checks.?.items[0].criterion);
    try std.testing.expect(g.checks.?.items[0].status == .stale);
    try std.testing.expect(g.checks.?.items[1].status == .failed);
    try g.restore(null);
    try std.testing.expect(g.state == .none and g.snapshot() == null);
}

test "ordinary chat holds the original scope without automatic turns and keeps baselines across restore" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var env: std.process.Environ.Map = .init(a);
    var g: Goal = .{ .gpa = t.allocator };
    defer g.deinit();
    const request = "Create alpha.txt and write beta.txt";
    try t.expectEqualStrings(request, try g.chat(a, &env, request));
    try t.expect(g.state == .none);
    try env.put("SAIREN_GOAL_REVIEW", "evidence");
    _ = try g.chat(a, &env, request);
    g.checks.?.capture(t.io);
    try t.expect(g.settle("All done!", false) != null and g.state == .paused);
    const follow = try g.chat(a, &env, "Are the tests passing?");
    // What a compaction carries is what the user said, without the checks.
    const compact = @import("compact.zig");
    const long: [400]u8 = comptime @splat('x');
    const Message = struct { role: []const u8, content: []const u8 };
    const history = try std.json.Stringify.valueAlloc(a, [_]Message{
        .{ .role = "user", .content = follow },
        .{ .role = "assistant", .content = &long },
        .{ .role = "user", .content = try g.chat(a, &env, "continue") },
        .{ .role = "assistant", .content = &long },
    }, .{});
    try t.expectEqualStrings("Are the tests passing?", (try compact.cut(a, history[1 .. history.len - 1])).request);
    try t.expect(std.mem.find(u8, follow, "goal2 [missing]: write beta.txt") != null);
    try t.expectEqualStrings(request, g.objective);
    const bytes = try std.json.Stringify.valueAlloc(a, g.snapshot(), .{});
    try g.restore(try std.json.parseFromSliceLeaky(Saved, a, bytes, .{}));
    try t.expect(g.state == .paused and !g.following);
    try t.expect(g.checks.?.count == 2 and g.checks.?.items[1].initial != null);
    try t.expectEqualStrings("another prompt", try g.chat(a, &env, "another prompt"));
}

test "inline goal definition parses cleanly, persists, and resets on semantic steering" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const reply = "Explored the parser.\n**GOAL: DEFINE**\nFix empty-input panic in parse() and verify with unit tests.\n**END GOAL**\nRunning edits.";
    try t.expectEqualStrings("Fix empty-input panic in parse() and verify with unit tests.", parseDefinition(reply).?);
    try t.expect(parseDefinition("GOAL: DEFINE\n\nEND GOAL") == null);
    try t.expect(parseDefinition("GOAL: DEFINE\nunterminated") == null);
    try t.expect(parseDefinition("ordinary reply") == null);

    var g: Goal = .{ .gpa = t.allocator };
    defer g.deinit();
    try g.set(.goal, "fix parser");
    const first_msg = try g.message(a);
    try t.expect(std.mem.find(u8, first_msg, "GOAL: DEFINE") != null);

    // No env fails closed without overwriting objective.
    try t.expectEqualStrings("Goal clarification unavailable; keeping the original goal.", g.tryClarify(t.io, null, reply).?);
    var off = std.process.Environ.Map.init(t.allocator);
    defer off.deinit();
    try off.put("SAIREN_DECIDER", "off");
    var immediate: ?[]const u8 = null;
    try t.expect(g.beginClarify(t.io, &off, reply, &immediate) == null);
    try t.expectEqualStrings("Goal clarification unavailable; keeping the original goal.", immediate.?);
    try t.expectEqual(Clarification.unavailable, g.clarification);
    try t.expectEqualStrings("fix parser", g.objective);
    const after_unavail = try g.message(a);
    try t.expect(std.mem.find(u8, after_unavail, "unavailable") != null);

    // Restoring a saved clarified goal keeps objective intact.
    g.enableReview();
    g.clarified = try g.gpa.dupe(u8, "Fix empty-input panic in parse().");
    g.clarification = .accepted;
    const encoded = try std.json.Stringify.valueAlloc(a, g.snapshot(), .{});
    const decoded = try std.json.parseFromSliceLeaky(Saved, a, encoded, .{});
    try g.restore(decoded);
    try t.expectEqualStrings("fix parser", g.objective);
    try t.expectEqualStrings("Fix empty-input panic in parse().", g.clarified);
    try t.expectEqual(Clarification.accepted, g.clarification);
    const clarified_msg = try g.message(a);
    try t.expect(std.mem.find(u8, clarified_msg, "Clarified goal (aligned with original):") != null);
    try t.expect(std.mem.find(u8, clarified_msg, "GOAL: DEFINE") == null);
}
