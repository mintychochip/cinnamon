//! `cin trace list`, `cin trace replay`, and `cin trace capture`: one run as a
//! timeline, the places it lost time, and a redacted JSON fixture export. It
//! reads the same logs as analyze.zig and never calls a model. Default replay
//! output is built from known action shapes, so a command, search pattern or
//! task the parser can't vouch for is reduced to a program name; `--full` is
//! the only way to see bodies.
const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Trace = @import("trace.zig");
const analyze = @import("analyze.zig");
const script = @import("../tools/script.zig");
const actions = @import("../tools/actions.zig");
const secrets = @import("../ui/secrets.zig");
const Str = []const u8;
const none: u64 = std.math.maxInt(u64);
const to_end: usize = std.math.maxInt(usize);

/// Scripts and output kept for one run. Beyond it steps stay, bodies go.
const max_bodies = 64 * 1024 * 1024;
const max_line = 4 * 1024 * 1024;
/// A pause shorter than this isn't worth a person's attention.
const idle_ms = 10 * std.time.ms_per_s;
/// A failure that's repaired much later is no longer one detour.
const max_retry_scripts = 8;
const text_findings = 20;
/// Output is bounded at 50 KB, so one this long may have lost its start.
const cut_output = 48 * 1024;

const Record = struct {
    version: u32 = 1,
    id: Str = "",
    run_id: ?Str = null,
    task_id: ?Str = null,
    trigger: ?Str = null,
    turn: u64 = 0,
    started_ms: u64,
    elapsed_ms: u64,
    depth: u8 = 0,
    parent_id: ?Str = null,
    cwd: ?Str = null,
    provider: Str = "",
    model: Str = "",
    ok: bool,
    request: u64 = 0,
    attempt: u64 = 1,
    status: ?u16 = null,
    first_content_ms: ?u64 = null,
    tokens: struct { input: ?u64 = null, output: ?u64 = null, cache_read: ?u64 = null } = .{},
    name: Str = "",
    arguments: Str = "",
    output: Str = "",
    edited_files: []const Str = &.{},
    checks: []const Str = &.{},

    fn root(r: Record) bool {
        return r.depth == 0 and r.parent_id == null;
    }
    fn key(r: Record) Str {
        return r.task_id orelse r.run_id orelse "";
    }
    fn agent(r: Record) Str {
        const colon = std.mem.findScalarLast(u8, r.id, ':') orelse return if (r.id.len > 0) r.id else r.run_id orelse "";
        return r.id[0..colon];
    }
};

/// Everything but the bodies, which is all that choosing a run needs.
const Head = struct {
    version: u32 = 1,
    id: Str = "",
    run_id: ?Str = null,
    task_id: ?Str = null,
    trigger: ?Str = null,
    started_ms: u64,
    elapsed_ms: u64,
    depth: u8 = 0,
    parent_id: ?Str = null,
    cwd: ?Str = null,
    provider: Str = "",
    model: Str = "",
    ok: bool,
};

const Run = struct {
    id: Str,
    process_id: Str = "",
    directory: ?Str = null,
    trigger: ?Str = null,
    provider: Str = "",
    model: Str = "",
    started_ms: u64 = none,
    ended_ms: u64 = 0,
    requests: u64 = 0,
    scripts: u64 = 0,
    failed_scripts: u64 = 0,
    subagents: usize = 0,

    fn newer(_: void, a: Run, b: Run) bool {
        if (a.ended_ms != b.ended_ms) return a.ended_ms > b.ended_ms;
        return std.mem.lessThan(u8, a.id, b.id);
    }
};

const Index = struct {
    arena: Allocator,
    runs: std.StringArrayHashMapUnmanaged(Run) = .empty,
    agents: std.StringHashMapUnmanaged(void) = .empty,
    skipped_records: usize = 0,
    unreadable_files: usize = 0,

    pub fn skipped(s: *Index, _: Str) void {
        s.skipped_records += 1;
    }
    pub fn unreadable(s: *Index) void {
        s.unreadable_files += 1;
    }
    pub fn line(s: *Index, scratch: Allocator, kind: analyze.Kind, text: Str) !void {
        const h = std.json.parseFromSliceLeaky(Head, scratch, text, .{ .ignore_unknown_fields = true }) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            return s.skipped(text);
        };
        const id = h.task_id orelse h.run_id orelse "";
        if (h.version != 1 or id.len == 0) return s.skipped(text);
        const a = s.arena;
        const entry = try s.runs.getOrPut(a, id);
        if (!entry.found_existing) {
            const kept = try a.dupe(u8, id);
            entry.key_ptr.* = kept;
            entry.value_ptr.* = .{ .id = kept, .process_id = try a.dupe(u8, h.run_id orelse "") };
        }
        const r = entry.value_ptr;
        r.started_ms = @min(r.started_ms, h.started_ms);
        r.ended_ms = @max(r.ended_ms, h.started_ms +| h.elapsed_ms);
        if (h.depth != 0 or h.parent_id != null) {
            const colon = std.mem.findScalarLast(u8, h.id, ':') orelse return;
            const agent = try std.mem.concat(scratch, u8, &.{ id, "\x00", h.id[0..colon] });
            if (!s.agents.contains(agent)) {
                try s.agents.put(a, try a.dupe(u8, agent), {});
                r.subagents += 1;
            }
            return;
        }
        if (kind == .requests) r.requests += 1 else {
            r.scripts += 1;
            if (!h.ok) r.failed_scripts += 1;
        }
        if (r.directory == null) if (h.cwd) |dir| {
            r.directory = try a.dupe(u8, dir);
        };
        if (r.trigger == null) if (h.trigger) |t| {
            r.trigger = try a.dupe(u8, t);
        };
        if (r.model.len == 0 and h.model.len > 0) {
            r.provider = try a.dupe(u8, h.provider);
            r.model = try a.dupe(u8, h.model);
        }
    }
};

/// One thing a script did, as far as its text proves it.
const Act = struct {
    kind: enum { read, search, list, edit, other },
    path: Str = "",
    pattern: Str = "",
    from: usize = 1,
    to: usize = to_end,
    /// False for a tail, whose lines depend on the file's length.
    ranged: bool = true,
};

const Script = struct {
    acts: []const Act = &.{},
    /// Every action was understood, so nothing else can have happened.
    complete: bool = false,
    /// Something in it may have changed files it doesn't name.
    may_write: bool = false,
    /// The model may not have seen all that was read.
    filtered: bool = false,
    summary: Str = "",
};

const Step = struct {
    kind: enum { model, script },
    agent: Str,
    /// Position in its own agent, which is how a finding names it.
    n: usize = 0,
    id: Str,
    ids: []const Str,
    parent: ?Str,
    depth: u8,
    root: bool,
    task: Str,
    turn: u64,
    start: u64,
    end: u64,
    /// Time in flight. A model turn's wait between attempts isn't.
    busy_ms: u64,
    ok: bool,
    provider: Str,
    model: Str,

    request: u64 = 0,
    attempt: u64 = 1,
    failed_attempts: u64 = 0,
    /// From the first attempt to the start of the one that settled it.
    retry_ms: u64 = 0,
    status: ?u16 = null,
    first_content_ms: ?u64 = null,
    input: ?u64 = null,
    output_tokens: ?u64 = null,
    cache_read: ?u64 = null,

    parsed: Script = .{},
    exit: Str = "",
    body: Str = "",
    output: Str = "",
    dropped: bool = false,
    edits: bool = false,
    hashes: bool = false,
    edited_files: []const Str = &.{},
    checks: []const Str = &.{},

    fn before(_: void, a: Step, b: Step) bool {
        if (a.start != b.start) return a.start < b.start;
        if (a.end != b.end) return a.end < b.end;
        return a.kind == .model and b.kind == .script;
    }
};

const Agent = struct {
    id: Str,
    parent: ?Str,
    steps: []Step,
    start: u64,
    end: u64,
    model_ms: u64 = 0,
    script_ms: u64 = 0,
    turns: usize = 0,
    scripts: usize = 0,
    failed: usize = 0,
    root: bool,
    shown: bool = false,

    fn earlier(_: void, a: Agent, b: Agent) bool {
        if (a.root != b.root) return a.root;
        if (a.start != b.start) return a.start < b.start;
        return std.mem.lessThan(u8, a.id, b.id);
    }
};

const Finding = struct {
    kind: Kind,
    basis: enum { recorded, estimate },
    agent: Str,
    steps: []const usize,
    event_ids: []const Str,
    time_ms: ?u64,
    message: Str,
    evidence: Str,

    const Kind = enum { batchable_scripts, repeated_read, failed_edit, failed_script, model_retry, idle_gap, turn_wait };

    /// Waiting for a person isn't loss, however long it took.
    fn worse(_: void, a: Finding, b: Finding) bool {
        if ((a.kind == .turn_wait) != (b.kind == .turn_wait)) return b.kind == .turn_wait;
        return (a.time_ms orelse 0) > (b.time_ms orelse 0);
    }
};

const Load = struct {
    arena: Allocator,
    wanted: Str,
    /// `wanted` names the process, so every task it ran belongs.
    process: bool,
    /// Load every record in the source (used when capturing a single file).
    any: bool = false,
    directory: ?Str,
    trigger: ?Str = null,
    steps: std.ArrayList(Step) = .empty,
    bodies: usize = 0,
    dropped: usize = 0,
    damaged: usize = 0,
    unreadable_files: usize = 0,

    /// A cut line still names its run early on, so the damage can be
    /// reported against the right one.
    pub fn skipped(s: *Load, text: Str) void {
        if (s.any or std.mem.find(u8, text, s.wanted) != null) s.damaged += 1;
    }
    pub fn unreadable(s: *Load) void {
        s.unreadable_files += 1;
    }
    pub fn line(s: *Load, scratch: Allocator, kind: analyze.Kind, text: Str) !void {
        if (!s.any and std.mem.find(u8, text, s.wanted) == null) return;
        const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        const seen = std.json.parseFromSliceLeaky(Record, scratch, text, options) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            return s.skipped(text);
        };
        const mine = s.any or std.mem.eql(u8, seen.key(), s.wanted) or (s.process and std.mem.eql(u8, seen.run_id orelse "", s.wanted));
        if (!mine) return;
        if (seen.version != 1) {
            s.damaged += 1;
            return;
        }
        const a = s.arena;
        if (s.directory == null) if (seen.cwd) |dir| {
            s.directory = try a.dupe(u8, dir);
        };
        if (s.trigger == null) if (seen.trigger) |trig| {
            s.trigger = try a.dupe(u8, trig);
        };
        var kept = seen;
        const size = seen.arguments.len + seen.output.len;
        const drop = s.bodies +| size > max_bodies;
        if (drop) {
            kept.arguments = "";
            kept.output = "";
            s.dropped += 1;
        } else s.bodies += size;
        const r = try copy(a, kept);
        var step: Step = .{
            .kind = if (kind == .requests) .model else .script,
            .agent = r.agent(),
            .id = r.id,
            .ids = try a.dupe(Str, &.{r.id}),
            .parent = r.parent_id,
            .depth = r.depth,
            .root = r.root(),
            .task = r.key(),
            .turn = r.turn,
            .start = r.started_ms,
            .end = r.started_ms +| r.elapsed_ms,
            .busy_ms = r.elapsed_ms,
            .ok = r.ok,
            .provider = r.provider,
            .model = r.model,
            .request = r.request,
            .attempt = r.attempt,
            .failed_attempts = @intFromBool(!r.ok),
            .status = r.status,
            .first_content_ms = r.first_content_ms,
            .input = r.tokens.input,
            .output_tokens = r.tokens.output,
            .cache_read = r.tokens.cache_read,
            .output = r.output,
            .dropped = drop,
            .edited_files = r.edited_files,
            .checks = r.checks,
        };
        if (kind == .traces) {
            const Args = struct { script: ?Str = null, query: ?Str = null, path: ?Str = null };
            if (std.json.parseFromSliceLeaky(Args, a, seen.arguments, .{ .ignore_unknown_fields = true, .allocate = .alloc_always })) |args| {
                if (args.script) |body| {
                    step.parsed = try parseScript(a, r.cwd orelse s.directory orelse "", body);
                    step.edits = for ([_]Str{ "m.edit", "m.patch", "m.replace" }) |name| {
                        if (std.mem.find(u8, body, name) != null) break true;
                    } else false;
                    step.hashes = std.mem.find(u8, body, "--hash") != null;
                    if (!drop) step.body = body;
                } else {
                    step.parsed.summary = if (std.mem.eql(u8, r.name, "search")) "look up a script function" else if (args.path) |path| try std.fmt.allocPrint(a, "{s} {s}", .{ r.name, path }) else r.name;
                    if (!drop) step.body = r.arguments;
                }
            } else |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                step.parsed.summary = "malformed call";
                step.body = r.arguments;
            }
            if (!r.ok) step.exit = try exitNote(a, seen.output);
        }
        try s.steps.append(a, step);
    }
};

/// The parsed strings can point into the line buffer, so own them all.
fn copy(a: Allocator, r: Record) !Record {
    var out = r;
    inline for (@typeInfo(Record).@"struct".field_names) |name| {
        const value = &@field(out, name);
        switch (@TypeOf(value.*)) {
            Str => value.* = try a.dupe(u8, value.*),
            ?Str => if (value.*) |text| {
                value.* = try a.dupe(u8, text);
            },
            []const Str => {
                const list = try a.alloc(Str, value.len);
                for (list, value.*) |*to, from| to.* = try a.dupe(u8, from);
                value.* = list;
            },
            else => {},
        }
    }
    return out;
}

/// Why a script failed, from the bracketed line sairen itself appends.
fn exitNote(a: Allocator, output: Str) !Str {
    const text = std.mem.trimEnd(u8, output, " \r\n");
    const last = if (std.mem.findScalarLast(u8, text, '\n')) |at| text[at + 1 ..] else text;
    if (std.mem.cutPrefix(u8, last, "[exited with code ")) |rest| {
        const code = std.fmt.parseInt(u16, std.mem.trimEnd(u8, rest, "]"), 10) catch return "failed";
        return std.fmt.allocPrint(a, "exit {d}", .{code});
    }
    const notes = [_][2]Str{ .{ "[timed out after ", "timed out" }, .{ "[interrupted", "interrupted" }, .{ "[not run", "not run" }, .{ "[terminated with signal", "killed by a signal" }, .{ "error: invalid arguments", "malformed call" } };
    for (notes) |known| if (std.mem.startsWith(u8, last, known[0])) return known[1];
    return "failed";
}

/// A path the script spelled out. Anything the shell would expand is
/// unknown here, and so is one the summarizer clipped.
fn literalPath(a: Allocator, base: Str, text: Str) !?Str {
    if (text.len == 0 or text[0] == '~' or text[0] == '-') return null;
    if (std.mem.findAny(u8, text, "$`*?{}[]\"'<>|&;() \n") != null or std.mem.find(u8, text, "…") != null) return null;
    return try std.fs.path.resolvePosix(a, &.{ base, text });
}

fn parseScript(a: Allocator, cwd: Str, text: Str) !Script {
    const found = try script.scriptActions(a, text);
    var acts: std.ArrayList(Act) = .empty;
    var words: std.ArrayList(Str) = .empty;
    var out: Script = .{ .complete = !found.hidden, .may_write = found.hidden, .filtered = found.filtered };
    var base = cwd;
    for (found.items.items, 0..) |item, i| {
        // Later ones may sit in a parallel job, where they reach no further.
        if (std.mem.cutPrefix(u8, item, "cd ")) |dir| {
            if (i == 0 and std.mem.startsWith(u8, std.mem.trimStart(u8, text, " \t\r\n"), "cd ")) {
                if (try literalPath(a, base, dir)) |path| {
                    base = path;
                    continue;
                }
            }
            out.complete = false;
            continue;
        }
        const known = acts.items.len;
        const verb = try parseItem(a, base, item, &acts);
        if (verb.len == 0) {
            acts.shrinkRetainingCapacity(known);
            try acts.append(a, .{ .kind = .other });
            out.complete = false;
            const name = try program(a, item);
            // `cat a > b` and `find … | xargs rm` begin like a look.
            const more = std.mem.find(u8, item, " → ") != null or std.mem.find(u8, item, ", then ") != null or std.mem.find(u8, item, " | ") != null;
            if (more or !harmless(name)) out.may_write = true;
            try note(a, &words, if (more) try std.fmt.allocPrint(a, "{s} into something else", .{name}) else name);
            continue;
        }
        for (acts.items[known..]) |act| {
            if (act.kind == .other) {
                out.complete = false;
                if (!harmless(verb)) out.may_write = true;
            }
            try note(a, &words, if (act.kind == .other or std.mem.eql(u8, act.path, base))
                verb
            else
                try std.fmt.allocPrint(a, "{s} {s}", .{ verb, relative(cwd, act.path) }));
        }
    }
    if (acts.items.len == 0) out.complete = false;
    out.acts = acts.items;
    out.summary = if (words.items.len == 0) "plan, task list or setup" else try joined(a, words.items);
    return out;
}

fn note(a: Allocator, words: *std.ArrayList(Str), text: Str) !void {
    for (words.items) |word| if (std.mem.eql(u8, word, text)) return;
    try words.append(a, text);
}

fn joined(a: Allocator, words: []const Str) !Str {
    var out: std.ArrayList(u8) = .empty;
    for (words, 0..) |word, i| {
        if (i > 0 and out.items.len + word.len > 140) {
            try out.print(a, " · +{d} more", .{words.len - i});
            break;
        }
        if (i > 0) try out.appendSlice(a, " · ");
        try out.appendSlice(a, word);
    }
    return out.items;
}

fn relative(base: Str, path: Str) Str {
    if (base.len > 1 and std.mem.startsWith(u8, path, base) and path.len > base.len + 1 and path[base.len] == '/') return path[base.len + 1 ..];
    return path;
}

/// Reads one summary item into what it touched and returns its verb, or
/// nothing when the item isn't one of the shapes the summarizer proves.
fn parseItem(a: Allocator, base: Str, item: Str, acts: *std.ArrayList(Act)) !Str {
    for ([_][2]Str{ .{ "edit ", "edit" }, .{ "write ", "write" }, .{ "patch ", "patch" }, .{ "replace ", "replace" }, .{ "append to ", "append to" } }) |verb| {
        const path = std.mem.cutPrefix(u8, item, verb[0]) orelse continue;
        try acts.append(a, if (try literalPath(a, base, path)) |p| .{ .kind = .edit, .path = p } else .{ .kind = .other });
        return verb[1];
    }
    for ([_]Str{ " → ", " | ", ", then ", "\n" }) |more| if (std.mem.find(u8, item, more) != null) return "";
    for ([_]Str{ "git status", "git diff", "git log", "git show", "git ls-files", "git rev-parse", "git blame" }) |verb| {
        const rest = std.mem.cutPrefix(u8, item, verb) orelse continue;
        // The summarizer drops the flags of a git command that only reads.
        if ((rest.len > 0 and rest[0] != ' ') or std.mem.find(u8, rest, " -") != null) continue;
        try acts.append(a, .{ .kind = .list, .path = base });
        return verb;
    }
    for ([_]Str{ "count lines in ", "count " }) |verb| if (std.mem.cutPrefix(u8, item, verb)) |rest| {
        try addPaths(a, base, rest, .list, acts);
        return "count lines in";
    };
    const look = actions.look(item) orelse return "";
    const quoted = std.mem.findScalar(u8, look.text, '"');
    if (look.kind == .search or std.mem.startsWith(u8, look.text, "excluding \"")) {
        const text = std.mem.cutSuffix(u8, look.text, " (count)") orelse look.text;
        const start = quoted orelse {
            // `find files in src`
            if (std.mem.find(u8, text, " in ")) |at| try addPaths(a, base, text[at + 4 ..], .list, acts) else try acts.append(a, .{ .kind = .list, .path = base });
            return "find files in";
        };
        const marker = std.mem.findLast(u8, text, "\" in ");
        const stop = marker orelse std.mem.findScalarLast(u8, text, '"').?;
        if (stop <= start) return "";
        const pattern = text[start + 1 .. stop];
        const from = acts.items.len;
        if (marker) |at| try addPaths(a, base, text[at + 5 ..], .search, acts) else try acts.append(a, .{ .kind = .search, .path = base });
        for (acts.items[from..]) |*act| act.pattern = pattern;
        return if (std.mem.startsWith(u8, item, "find ")) "find files in" else "search";
    }
    const text = std.mem.cutSuffix(u8, look.text, " (count)") orelse look.text;
    if (look.kind == .list and std.mem.eql(u8, text, "files")) {
        try acts.append(a, .{ .kind = .list, .path = base });
        return "list files";
    }
    // `list agents` asks the inbox, not the disk.
    if (look.kind == .list and std.mem.eql(u8, text, "agents")) return "";
    try addPaths(a, base, text, if (look.kind == .read) .read else .list, acts);
    return if (look.kind == .read) "read" else "list";
}

fn addPaths(a: Allocator, base: Str, text: Str, kind: @FieldType(Act, "kind"), acts: *std.ArrayList(Act)) !void {
    var names = text;
    // "+2 more" names nothing, so the action as a whole is not understood.
    if (std.mem.findScalarLast(u8, text, '+')) |at| if (at > 0 and actions.isCount(text[at..])) {
        names = std.mem.trimEnd(u8, text[0..at], " ");
        try acts.append(a, .{ .kind = .other });
    };
    var parts = std.mem.splitSequence(u8, names, ", ");
    while (parts.next()) |part| {
        var act: Act = .{ .kind = kind };
        var name = part;
        if (kind == .read) {
            if (std.mem.find(u8, part, " (last ")) |at| {
                name = part[0..at];
                act.ranged = false;
            } else if (std.mem.findScalarLast(u8, part, ':')) |at| {
                if (range(part[at + 1 ..])) |r| {
                    name = part[0..at];
                    act.from = r[0];
                    act.to = r[1];
                } else if (std.mem.find(u8, part[at..], "–") != null) {
                    name = part[0..at];
                    act.ranged = false;
                }
            }
        }
        act.path = try literalPath(a, base, name) orelse {
            try acts.append(a, .{ .kind = .other });
            continue;
        };
        try acts.append(a, act);
    }
}

fn range(text: Str) ?[2]usize {
    const dash = std.mem.find(u8, text, "–");
    const from = std.fmt.parseInt(usize, text[0 .. dash orelse text.len], 10) catch return null;
    const last = if (dash) |at| text[at + "–".len ..] else text;
    const to = if (std.mem.eql(u8, last, "end")) to_end else std.fmt.parseInt(usize, last, 10) catch return null;
    return .{ from, @max(from, to) };
}

/// A command's name when it's a familiar one. Its words can hold a token
/// or a task, so only a subcommand that is itself a plain word follows.
fn program(a: Allocator, item: Str) !Str {
    if (std.mem.startsWith(u8, item, "agent")) {
        const label = item[0 .. std.mem.findScalar(u8, item, ':') orelse item.len];
        return if (std.mem.eql(u8, label, "agent") or (std.mem.startsWith(u8, label, "agent (") and label[label.len - 1] == ')')) label else "agent";
    }
    for ([_][2]Str{ .{ "web_search", "web search" }, .{ "browser ", "browser" }, .{ "message ", "message an agent" }, .{ "list agents", "list agents" }, .{ "wait for mail", "wait for mail" }, .{ "run the test suite", "run the test suite" }, .{ "run the likely tests only", "run the likely tests only" }, .{ "ask ", "ask a question" }, .{ "stop for judgment", "stop for judgment" } }) |known|
        if (std.mem.startsWith(u8, item, known[0])) return known[1];
    var words = std.mem.tokenizeAny(u8, item, " \t");
    const first = words.next() orelse return "command";
    const name = std.fs.path.basenamePosix(first);
    const second = words.next() orelse "";
    for ([_]Str{ "git", "zig", "cargo", "go", "npm", "pnpm", "yarn", "bun", "docker", "kubectl", "gh", "make" }) |tool| if (std.mem.eql(u8, name, tool)) {
        const plain = second.len > 0 and second.len <= 16 and for (second) |c| {
            if (!std.ascii.isLower(c) and c != '-') break false;
        } else true;
        return if (plain and second[0] != '-') std.fmt.allocPrint(a, "{s} {s}", .{ tool, second }) else tool;
    };
    for ([_]Str{
        "python", "python3", "node",   "deno",     "ruby",    "perl",     "bash",      "sh",      "pytest",  "cmake", "ninja",     "gcc",
        "clang",  "cc",      "tsc",    "npx",      "uv",      "pip",      "java",      "mvn",     "gradle",  "curl",  "wget",      "tar",
        "rm",     "mv",      "cp",     "mkdir",    "touch",   "chmod",    "ln",        "sed",     "awk",     "jq",    "diff",      "cmp",
        "test",   "sleep",   "kill",   "read",     "echo",    "printf",   "cin",       "patch",   "timeout", "psql",  "sqlite3",   "ssh",
        "m.vfs",  "m.batch", "m.term", "m.verify", "m.guide", "m.rename", "m.inspect", "m.tradeoff", "m.context", "m.patch", "m.grep",  "m.lsp", "m.browser", "m.agent",
    }) |tool| if (std.mem.eql(u8, name, tool)) return tool;
    return "command";
}

const Report = struct {
    id: Str,
    directory: ?Str,
    trigger: ?Str,
    started: u64,
    ended: u64,
    steps: []const Step = &.{},
    agents: []Agent,
    findings: []const Finding,
    wall_ms: u64 = 0,
    model_ms: u64 = 0,
    script_ms: u64 = 0,
    wait_ms: u64 = 0,
    other_ms: u64 = 0,
    sub_model_ms: u64 = 0,
    sub_script_ms: u64 = 0,
    turns: usize = 0,
    attempts: u64 = 0,
    scripts: usize = 0,
    failed: usize = 0,
    subagents: usize = 0,
    damaged: usize,
    dropped: usize,
    unreadable: usize,
};

/// HTTP attempts for one request become one model turn.
fn turns(a: Allocator, all: []Step) ![]Step {
    std.mem.sort(Step, all, {}, Step.before);
    var out: std.ArrayList(Step) = .empty;
    for (all) |step| {
        if (step.kind == .model and step.request != 0) if (out.items.len > 0) {
            const last = &out.items[out.items.len - 1];
            if (last.kind == .model and last.request == step.request and last.attempt < step.attempt and std.mem.eql(u8, last.task, step.task)) {
                var merged = step;
                merged.start = last.start;
                merged.end = @max(last.end, step.end);
                merged.busy_ms = last.busy_ms +| step.busy_ms;
                merged.failed_attempts += last.failed_attempts;
                merged.retry_ms = step.start -| last.start;
                merged.ids = try std.mem.concat(a, Str, &.{ last.ids, step.ids });
                last.* = merged;
                continue;
            }
        };
        try out.append(a, step);
    }
    for (out.items, 1..) |*step, n| step.n = n;
    return out.items;
}

fn build(a: Allocator, load: *Load, chosen: Run) !Report {
    var groups: std.StringArrayHashMapUnmanaged(std.ArrayList(Step)) = .empty;
    for (load.steps.items) |step| {
        const entry = try groups.getOrPut(a, step.agent);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(a, step);
    }
    var agents: std.ArrayList(Agent) = .empty;
    var findings: std.ArrayList(Finding) = .empty;
    for (groups.keys(), groups.values()) |id, steps| {
        const own = try turns(a, steps.items);
        var agent: Agent = .{ .id = id, .parent = own[0].parent, .steps = own, .start = own[0].start, .end = 0, .root = own[0].root };
        for (own) |step| {
            agent.end = @max(agent.end, step.end);
            if (step.kind == .model) {
                agent.turns += 1;
                agent.model_ms +|= step.busy_ms;
            } else {
                agent.scripts += 1;
                agent.script_ms +|= step.busy_ms;
                if (!step.ok) agent.failed += 1;
            }
        }
        try agents.append(a, agent);
        try findBatches(a, own, &findings);
        try findRepeats(a, own, &findings);
        try findFailures(a, own, &findings);
    }
    std.mem.sort(Agent, agents.items, {}, Agent.earlier);
    var report: Report = .{
        .id = load.wanted,
        .directory = chosen.directory,
        .trigger = chosen.trigger,
        .started = none,
        .ended = 0,
        .agents = agents.items,
        .findings = &.{},
        .damaged = load.damaged,
        .dropped = load.dropped,
        .unreadable = load.unreadable_files,
    };
    var root: std.ArrayList(Step) = .empty;
    for (agents.items) |agent| {
        if (!agent.root) {
            report.subagents += 1;
            report.sub_model_ms +|= agent.model_ms;
            report.sub_script_ms +|= agent.script_ms;
            continue;
        }
        report.model_ms +|= agent.model_ms;
        report.script_ms +|= agent.script_ms;
        report.turns += agent.turns;
        report.scripts += agent.scripts;
        report.failed += agent.failed;
        for (agent.steps) |step| report.attempts += if (step.kind == .model) step.ids.len else 0;
        try root.appendSlice(a, agent.steps);
    }
    // Only root spans make wall time; children run inside them or beside.
    std.mem.sort(Step, root.items, {}, Step.before);
    var covered: u64 = 0;
    for (root.items, 0..) |step, i| {
        if (i == 0) report.started = step.start;
        if (i > 0 and step.start > report.ended) {
            const gap = step.start - report.ended;
            const waited = newTurn(root.items[i - 1], step);
            if (waited) report.wait_ms +|= gap;
            if (gap >= idle_ms) try findings.append(a, try idle(a, root.items[i - 1], step, gap, waited, agents.items));
        }
        covered +|= step.end -| @max(step.start, report.ended);
        report.ended = @max(report.ended, step.end);
    }
    if (root.items.len == 0) {
        for (agents.items) |agent| {
            report.started = @min(report.started, agent.start);
            report.ended = @max(report.ended, agent.end);
        }
    } else {
        report.wall_ms = report.ended - report.started;
        report.other_ms = report.wall_ms -| covered -| report.wait_ms;
        for (root.items) |step| if (step.kind == .model) {
            // The backoff between attempts is covered but nobody's work.
            report.other_ms +|= (step.end - step.start) -| step.busy_ms;
        };
    }
    std.mem.sort(Finding, findings.items, {}, Finding.worse);
    report.steps = root.items;
    report.findings = findings.items;
    return report;
}

fn newTurn(a: Step, b: Step) bool {
    return a.turn != b.turn or !std.mem.eql(u8, a.task, b.task);
}

fn idle(a: Allocator, last: Step, next: Step, gap: u64, waited: bool, agents: []const Agent) !Finding {
    var busy: usize = 0;
    for (agents) |agent| {
        if (!agent.root and agent.start < next.start and agent.end > last.end) busy += 1;
    }
    const why: Str = if (waited)
        "the turn number changed, so this was probably a wait for the next prompt, message or goal turn"
    else if (busy > 0)
        try std.fmt.allocPrint(a, "{d} subagents have records in it, so it may be background work", .{busy})
    else if (last.kind == .model and next.kind == .model)
        "two model turns with no script between them; it may be a finished turn in a trace too old to number them"
    else
        "timestamps only; compaction, a suspended machine or unrecorded work would look the same";
    return .{
        .kind = if (waited) .turn_wait else .idle_gap,
        .basis = if (waited) .estimate else .recorded,
        .agent = next.agent,
        .steps = try a.dupe(usize, &.{ last.n, next.n }),
        .event_ids = try a.dupe(Str, &.{ last.id, next.id }),
        .time_ms = gap,
        .message = if (waited) "waited between turns" else "nothing recorded between these steps",
        .evidence = why,
    };
}

fn inside(dir: Str, path: Str) bool {
    if (!std.mem.startsWith(u8, path, dir)) return false;
    return path.len == dir.len or dir.len == 0 or dir[dir.len - 1] == '/' or path[dir.len] == '/';
}

/// Whether `b` could have been written before `a` returned. Every doubt
/// answers no: the claim is that a turn was avoidable.
fn independent(a: Step, b: Step) bool {
    if (!a.parsed.complete or !b.parsed.complete or a.dropped or b.dropped) return false;
    var a_looks = false;
    for (a.parsed.acts) |act| {
        if (act.kind != .edit) a_looks = true;
    }
    for (b.parsed.acts) |y| {
        if (y.kind == .edit and a_looks) return false;
        for (a.parsed.acts) |x| {
            if ((x.kind == .edit or y.kind == .edit) and (inside(x.path, y.path) or inside(y.path, x.path))) return false;
            // A second look into the same file was led by the first: it's
            // paging, or the lines a search just pointed at.
            const file = x.kind == .read or y.kind == .read or std.fs.path.extension(y.path).len > 0;
            if (file and std.mem.eql(u8, x.path, y.path)) return false;
        }
        const name = std.fs.path.basenamePosix(y.path);
        const stem = std.fs.path.stem(name);
        const known = for (a.parsed.acts) |x| {
            if (std.mem.eql(u8, x.path, y.path)) break true;
        } else false;
        if (!known and name.len > 0 and std.ascii.findIgnoreCase(a.output, if (stem.len >= 3) stem else name) != null) return false;
        var words = std.mem.tokenizeAny(u8, y.pattern, " \t|\\()[]{}+*?.^$\"'/:,;=<>-");
        while (words.next()) |word| {
            if (word.len >= 3 and std.ascii.findIgnoreCase(a.output, word) != null) return false;
        }
    }
    return true;
}

fn findBatches(a: Allocator, steps: []const Step, out: *std.ArrayList(Finding)) !void {
    var group: std.ArrayList(Step) = .empty;
    var saved: u64 = 0;
    var between: usize = 0;
    var turn_ms: u64 = 0;
    for (steps) |step| {
        if (step.kind == .model) {
            between += 1;
            turn_ms = step.busy_ms;
            continue;
        }
        const joins = group.items.len > 0 and between <= 1 and step.ok and !newTurn(group.items[0], step) and for (group.items) |earlier| {
            if (!independent(earlier, step)) break false;
        } else true;
        if (!joins) {
            try flushBatch(a, group.items, saved, out);
            group.clearRetainingCapacity();
            saved = 0;
        } else if (between == 1) saved +|= turn_ms;
        between = 0;
        if (step.ok and step.parsed.complete) try group.append(a, step);
    }
    try flushBatch(a, group.items, saved, out);
}

fn flushBatch(a: Allocator, group: []const Step, saved: u64, out: *std.ArrayList(Finding)) !void {
    if (group.len < 2 or saved == 0) return;
    const numbers = try a.alloc(usize, group.len);
    const ids = try a.alloc(Str, group.len);
    for (group, numbers, ids) |step, *n, *id| {
        n.* = step.n;
        id.* = step.id;
    }
    try out.append(a, .{
        .kind = .batchable_scripts,
        .basis = .estimate,
        .agent = group[0].agent,
        .steps = numbers,
        .event_ids = ids,
        .time_ms = saved,
        .message = "these scripts look independent and could have run as one",
        .evidence = "all succeeded, touched separate paths, and no later path or search word appears in earlier output; the time is the model turns between them, and the model's reasons aren't recorded",
    });
}

const Seen = struct { act: Act, step: *const Step, commands: usize };

fn findRepeats(a: Allocator, steps: []const Step, out: *std.ArrayList(Finding)) !void {
    var seen: std.ArrayList(Seen) = .empty;
    var commands: usize = 0;
    var turn_ms: u64 = 0;
    for (steps, 0..) |*step, i| {
        if (i > 0 and !std.mem.eql(u8, steps[i - 1].task, step.task)) seen.clearRetainingCapacity();
        if (step.kind == .model) {
            turn_ms = step.busy_ms;
            continue;
        }
        const from = seen.items.len;
        var repeats: usize = 0;
        var first: ?Seen = null;
        var names: std.ArrayList(Str) = .empty;
        for (step.parsed.acts) |act| switch (act.kind) {
            .edit => forget(&seen, act.path),
            .search, .list => {},
            .other => {
                // Could be a formatter, a checkout or `cat > file`.
                commands += 1;
            },
            .read => {
                if (!act.ranged) continue;
                const earlier = for (seen.items[0..@min(from, seen.items.len)]) |old| {
                    if (old.step != step and std.mem.eql(u8, old.act.path, act.path) and old.act.from <= act.from and old.act.to >= act.to and
                        (old.step.hashes or !step.hashes)) break old;
                } else {
                    // Only what surely reached the model whole.
                    const cut = step.parsed.filtered or step.output.len >= cut_output or std.mem.find(u8, step.output, "[more follows; ") != null;
                    if (step.ok and !step.dropped and !cut) try seen.append(a, .{ .act = act, .step = step, .commands = commands });
                    continue;
                };
                repeats += 1;
                if (first == null) first = earlier;
                try note(a, &names, std.fs.path.basenamePosix(act.path));
            },
        };
        // One that might have written anywhere ends every earlier claim.
        if (step.parsed.may_write) seen.clearRetainingCapacity();
        for (step.edited_files) |path| forgetName(&seen, path);
        const old = first orelse continue;
        // The read itself is cheap; only a turn spent on nothing else counts.
        const only = step.parsed.complete and repeats == step.parsed.acts.len;
        const unsure = commands - old.commands;
        try out.append(a, .{
            .kind = .repeated_read,
            .basis = .estimate,
            .agent = step.agent,
            .steps = try a.dupe(usize, &.{ old.step.n, step.n }),
            .event_ids = try a.dupe(Str, &.{ old.step.id, step.id }),
            .time_ms = if (only) turn_ms +| step.busy_ms else null,
            .message = try std.fmt.allocPrint(a, "read lines already read, with no recorded change: {s}", .{try joined(a, names.items)}),
            .evidence = if (unsure > 0)
                try std.fmt.allocPrint(a, "the earlier read covers the same lines and no edit was recorded between; {d} commands ran whose writes aren't recorded", .{unsure})
            else
                "the earlier read covers the same lines and only reads, searches or edits elsewhere came between",
        });
    }
}

fn forget(seen: *std.ArrayList(Seen), path: Str) void {
    var i: usize = 0;
    while (i < seen.items.len) {
        if (inside(path, seen.items[i].act.path)) _ = seen.orderedRemove(i) else i += 1;
    }
}

/// An edit reported by path alone may be relative to another directory.
fn forgetName(seen: *std.ArrayList(Seen), path: Str) void {
    const name = std.fs.path.basenamePosix(path);
    var i: usize = 0;
    while (i < seen.items.len) {
        if (std.mem.eql(u8, name, std.fs.path.basenamePosix(seen.items[i].act.path))) _ = seen.orderedRemove(i) else i += 1;
    }
}

/// Not known to rewrite source as a matter of course. The finding still
/// says such commands ran.
fn harmless(name: Str) bool {
    for ([_]Str{ "read", "search", "list", "list files", "find files in", "count lines in", "git status", "git diff", "git log", "git show", "git ls-files", "git rev-parse", "git blame", "zig build", "zig test", "cargo test", "cargo build", "cargo check", "go test", "go build", "go vet", "pytest", "m.inspect", "m.context", "m.grep", "web search", "echo", "printf", "sleep", "test", "diff", "cmp", "jq" }) |known|
        if (std.mem.eql(u8, name, known)) return true;
    return false;
}

/// The file a native edit refused to touch, from its own message.
fn refusedEdit(step: Step) ?Str {
    if (!step.edits) return null;
    var lines = std.mem.splitScalar(u8, step.output, '\n');
    while (lines.next()) |text| for ([_][2]Str{
        .{ "error: old was not found in ", ";," },
        .{ "error: old occurs more than once in ", ";" },
        .{ "error: anchor mismatch in ", " " },
    }) |shape| {
        const rest = std.mem.cutPrefix(u8, text, shape[0]) orelse continue;
        const path = rest[0 .. std.mem.findAny(u8, rest, shape[1]) orelse rest.len];
        if (path.len > 0) return path;
    };
    return null;
}

fn undotted(path: Str) Str {
    return std.mem.cutPrefix(u8, path, "./") orelse path;
}

fn touches(step: Step, path: Str) bool {
    const wanted = undotted(path);
    for (step.parsed.acts) |act| {
        if (act.kind == .edit and (std.mem.eql(u8, act.path, path) or (std.mem.endsWith(u8, act.path, wanted) and (act.path.len == wanted.len or act.path[act.path.len - wanted.len - 1] == '/')))) return true;
    }
    for (step.edited_files) |file| if (std.mem.eql(u8, undotted(file), wanted)) return true;
    return false;
}

fn findFailures(a: Allocator, steps: []const Step, out: *std.ArrayList(Finding)) !void {
    const counted = try a.alloc(bool, steps.len);
    @memset(counted, false);
    for (steps, 0..) |step, i| {
        if (step.kind == .model) {
            if (step.failed_attempts == 0) continue;
            const status: Str = if (step.ok or step.status == null) "" else try std.fmt.allocPrint(a, ", last status {d}", .{step.status.?});
            try out.append(a, .{
                .kind = .model_retry,
                .basis = .recorded,
                .agent = step.agent,
                .steps = try a.dupe(usize, &.{step.n}),
                .event_ids = step.ids,
                .time_ms = if (step.ok) step.retry_ms else step.end - step.start,
                .message = try std.fmt.allocPrint(a, "{d} of {d} attempts at this model turn failed", .{ step.failed_attempts, step.ids.len }),
                .evidence = try std.fmt.allocPrint(a, "request log: attempts and waits before the one that worked{s}", .{status}),
            });
            continue;
        }
        if (counted[i]) continue;
        if (refusedEdit(step)) |path| {
            var numbers: std.ArrayList(usize) = .empty;
            var ids: std.ArrayList(Str) = .empty;
            try numbers.append(a, step.n);
            try ids.append(a, step.id);
            var repaired: ?u64 = null;
            var scripts: usize = 0;
            for (steps[i + 1 ..], i + 1..) |next, j| {
                if (newTurn(step, next) or scripts == max_retry_scripts) break;
                if (next.kind == .model) continue;
                scripts += 1;
                if (!touches(next, path)) continue;
                try numbers.append(a, next.n);
                try ids.append(a, next.id);
                const again = refusedEdit(next);
                if (again != null and std.mem.eql(u8, undotted(again.?), undotted(path))) {
                    counted[j] = true;
                    continue;
                }
                if (next.ok) {
                    repaired = next.end -| step.end;
                    break;
                }
            }
            try out.append(a, .{
                .kind = .failed_edit,
                .basis = if (repaired != null) .estimate else .recorded,
                .agent = step.agent,
                .steps = numbers.items,
                .event_ids = ids.items,
                .time_ms = repaired,
                .message = try std.fmt.allocPrint(a, "an edit to {s} didn't match{s}", .{
                    path,
                    if (repaired != null) ", then a later script changed it" else if (numbers.items.len > 1) " and the retries failed too" else "; no retry found",
                }),
                .evidence = if (repaired != null)
                    "the edit's own error, then the next successful script to edit that path; the time between them includes any other work"
                else
                    "the edit's own error message",
            });
            continue;
        }
        if (step.ok) continue;
        const probe = step.parsed.complete and std.mem.eql(u8, step.exit, "exit 1");
        try out.append(a, .{
            .kind = .failed_script,
            .basis = .recorded,
            .agent = step.agent,
            .steps = try a.dupe(usize, &.{step.n}),
            .event_ids = try a.dupe(Str, &.{step.id}),
            .time_ms = step.busy_ms,
            .message = try std.fmt.allocPrint(a, "script failed ({s}): {s}", .{ step.exit, step.parsed.summary }),
            .evidence = if (probe) "the tool result; it only looked at files, so this may be a search that found nothing" else "the tool result",
        });
    }
}

/// Paths and model names come from files anyone can write, so nothing in
/// them reaches the terminal as a control sequence.
fn clean(out: *Io.Writer, text: Str, lines: bool) !void {
    const view = std.unicode.Utf8View.init(text) catch {
        for (text) |c| try out.writeByte(if ((c < 0x20 and !(lines and (c == '\n' or c == '\t'))) or c >= 0x7f) '?' else c);
        return;
    };
    var it = view.iterator();
    while (it.nextCodepointSlice()) |raw| {
        const cp = std.unicode.utf8Decode(raw) catch unreachable;
        const keep = lines and (cp == '\n' or cp == '\t');
        const control = cp < 0x20 or (cp >= 0x7f and cp <= 0x9f) or cp == 0x2028 or cp == 0x2029 or (cp >= 0x202a and cp <= 0x202e) or (cp >= 0x2066 and cp <= 0x2069);
        try out.writeAll(if (control and !keep) "?" else raw);
    }
}

fn duration(buf: *[32]u8, ms: u64) Str {
    const s = ms / 1000;
    return (if (ms < 1000)
        std.fmt.bufPrint(buf, "{d}ms", .{ms})
    else if (s < 60)
        std.fmt.bufPrint(buf, "{d}.{d}s", .{ s, ms % 1000 / 100 })
    else if (s < 3600)
        std.fmt.bufPrint(buf, "{d}m{d:0>2}s", .{ s / 60, s % 60 })
    else
        std.fmt.bufPrint(buf, "{d}h{d:0>2}m", .{ s / 3600, s / 60 % 60 })) catch unreachable;
}

fn short(id: Str) Str {
    return if (id.len == 32) id[0..12] else id;
}

fn percent(part: u64, whole: u64) u64 {
    return if (whole == 0) 0 else @intCast(@as(u128, part) * 100 / whole);
}

fn date(out: *Io.Writer, ms: u64) !void {
    const seconds: std.time.epoch.EpochSeconds = .{ .secs = ms / 1000 };
    // The calendar counts years in 16 bits; a damaged stamp can exceed it.
    if (seconds.secs > 253402300799) return out.writeAll("unknown date");
    const day = seconds.getEpochDay().calculateYearDay();
    const month = day.calculateMonthDay();
    const time = seconds.getDaySeconds();
    try out.print("{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} UTC", .{
        day.year, @backingInt(month.month), month.day_index + 1, time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(),
    });
}

const Text = struct {
    out: *Io.Writer,
    report: *const Report,
    full: bool,

    fn write(t: Text) !void {
        const out = t.out;
        const r = t.report;
        var buf: [32]u8 = undefined;
        try out.writeAll("Run ");
        try clean(out, short(r.id), false);
        if (r.trigger) |trigger| {
            try out.writeAll(" · ");
            try clean(out, trigger, false);
        }
        if (r.directory) |dir| {
            try out.writeAll(" · ");
            try clean(out, dir, false);
        }
        try out.writeAll(" · ");
        try date(out, r.started);
        try out.print("\nWall {s}: ", .{duration(&buf, r.wall_ms)});
        try out.print("model {s} ({d}%), ", .{ duration(&buf, r.model_ms), percent(r.model_ms, r.wall_ms) });
        try out.print("scripts {s} ({d}%)", .{ duration(&buf, r.script_ms), percent(r.script_ms, r.wall_ms) });
        if (r.wait_ms > 0) try out.print(", between turns {s}", .{duration(&buf, r.wait_ms)});
        try out.print(", other {s}\n{d} model turns", .{ duration(&buf, r.other_ms), r.turns });
        if (r.attempts > r.turns) try out.print(" ({d} attempts)", .{r.attempts});
        try out.print(", {d} scripts ({d} failed), {d} subagents", .{ r.scripts, r.failed, r.subagents });
        if (r.subagents > 0) {
            try out.print("; theirs, not added above: model {s}", .{duration(&buf, r.sub_model_ms)});
            try out.print(", scripts {s}", .{duration(&buf, r.sub_script_ms)});
        }
        try out.writeAll("\n\n");
        var ended = r.started;
        for (r.steps, 0..) |step, i| {
            if (step.start > ended and i > 0) {
                const gap = step.start - ended;
                const waited = newTurn(r.steps[i - 1], step);
                if (waited or gap >= idle_ms) try out.print("        -- {s} {s}\n", .{ duration(&buf, gap), if (waited) "until the next turn" else "with nothing recorded" });
            }
            ended = @max(ended, step.end);
            try t.writeStep(step, 0);
        }
        var orphans = false;
        for (r.agents) |*agent| if (!agent.root and !agent.shown) {
            if (!orphans) try out.writeAll("  Subagents whose spawning script isn't in this trace:\n");
            orphans = true;
            try t.writeAgent(agent, 0);
        };
        try t.writeFindings();
        if (r.damaged > 0) try out.print("\n{d} damaged or unsupported records in this run were skipped, so parts may be missing.\n", .{r.damaged});
        if (r.unreadable > 0) try out.print("\n{d} log files couldn't be read.\n", .{r.unreadable});
        if (r.dropped > 0) try out.print("\n{d} script bodies past 64 MiB weren't kept or examined.\n", .{r.dropped});
    }

    fn writeStep(t: Text, s: Step, depth: usize) Io.Writer.Error!void {
        const out = t.out;
        var buf: [32]u8 = undefined;
        try out.splatByteAll(' ', depth * 4);
        try out.print("  +{s:<7}", .{duration(&buf, s.start -| t.report.started)});
        try out.print(" #{d:<3} {s:<6} {s:<7}", .{ s.n, @tagName(s.kind), duration(&buf, s.busy_ms) });
        if (s.kind == .model) {
            if (s.input) |n| try out.print(" {d} in", .{n});
            if (s.input != null and s.cache_read != null and s.cache_read.? <= s.input.?) try out.print(" ({d}% cached)", .{percent(s.cache_read.?, s.input.?)});
            if (s.output_tokens) |n| try out.print(" {d} out", .{n});
            if (s.first_content_ms) |ms| try out.print(" · first content {s}", .{duration(&buf, ms)});
            if (s.ids.len > 1) try out.print(" · {d} attempts", .{s.ids.len});
            if (!s.ok) {
                try out.writeAll(" · failed");
                if (s.status) |status| try out.print(" ({d})", .{status});
            }
            return out.writeByte('\n');
        }
        try out.writeByte(' ');
        if (!s.ok and !std.mem.eql(u8, s.exit, s.parsed.summary)) try out.print("{s} · ", .{s.exit});
        try clean(out, s.parsed.summary, false);
        try out.writeByte('\n');
        if (t.full) {
            try t.writeBody("script", s.body, depth);
            try t.writeBody("output", s.output, depth);
        }
        for (t.report.agents) |*agent| {
            if (agent.root or agent.shown or s.id.len == 0) continue;
            if (std.mem.eql(u8, agent.parent orelse "", s.id)) try t.writeAgent(agent, depth + 1);
        }
    }

    fn writeAgent(t: Text, s: *Agent, depth: usize) Io.Writer.Error!void {
        // Marked first: a damaged parent ID can name its own child.
        s.shown = true;
        const out = t.out;
        var buf: [32]u8 = undefined;
        try out.splatByteAll(' ', depth * 4);
        try out.print("  +{s:<7} agent ", .{duration(&buf, s.start -| t.report.started)});
        try clean(out, short(s.id), false);
        try out.print(" {s}: ", .{duration(&buf, s.end - s.start)});
        try out.print("{d} model turns {s}", .{ s.turns, duration(&buf, s.model_ms) });
        try out.print(", {d} scripts {s}", .{ s.scripts, duration(&buf, s.script_ms) });
        if (s.failed > 0) try out.print(" ({d} failed)", .{s.failed});
        try out.writeByte('\n');
        if (t.full) {
            for (s.steps) |one| try t.writeStep(one, depth + 1);
            return;
        }
        for (s.steps) |one| if (one.kind == .script and one.id.len > 0) for (t.report.agents) |*nested| {
            if (!nested.root and !nested.shown and std.mem.eql(u8, nested.parent orelse "", one.id)) try t.writeAgent(nested, depth + 1);
        };
    }

    fn writeBody(t: Text, label: Str, text: Str, depth: usize) !void {
        const trimmed = std.mem.trimEnd(u8, text, "\r\n");
        if (trimmed.len == 0) return;
        var lines = std.mem.splitScalar(u8, trimmed, '\n');
        while (lines.next()) |one| {
            try t.out.splatByteAll(' ', depth * 4 + 8);
            try t.out.print("{s}| ", .{label});
            try clean(t.out, std.mem.trimEnd(u8, one, "\r"), true);
            try t.out.writeByte('\n');
        }
    }

    fn writeFindings(t: Text) !void {
        const all = t.report.findings;
        const out = t.out;
        if (all.len == 0) return out.writeAll("\nNo lost time found by these checks.\n");
        try out.writeAll("\nWhere time may have been lost (entries can overlap, so don't add them up)\n");
        var brief: usize = 0;
        var shown: usize = 0;
        var left: usize = 0;
        for (all) |f| {
            // The timeline marks these already, and there can be dozens.
            if (f.kind == .failed_script and f.time_ms.? < 1000) {
                brief += 1;
                continue;
            }
            if (shown == text_findings) {
                left += 1;
                continue;
            }
            shown += 1;
            var buf: [32]u8 = undefined;
            try out.print("  {s:<8} {s:<7} ", .{ @tagName(f.basis), if (f.time_ms) |ms| duration(&buf, ms) else "-" });
            for (t.report.agents) |one| if (!one.root and std.mem.eql(u8, one.id, f.agent)) {
                try out.writeAll("agent ");
                try clean(out, short(f.agent), false);
                try out.writeByte(' ');
                break;
            };
            for (f.steps, 0..) |n, i| {
                if (i == 8) {
                    try out.print("+{d} more ", .{f.steps.len - i});
                    break;
                }
                try out.print("#{d} ", .{n});
            }
            try clean(out, f.message, false);
            try out.writeAll("\n           evidence: ");
            try clean(out, f.evidence, false);
            try out.writeByte('\n');
        }
        if (brief > 0) try out.print("  recorded <1s     {d} more scripts failed in under a second each\n           evidence: the tool results; the timeline or --json shows which\n", .{brief});
        if (left > 0) try out.print("  +{d} more; --json lists them all\n", .{left});
    }
};

fn writeJson(r: *const Report, out: *Io.Writer, full: bool) !void {
    var w: std.json.Stringify = .{ .writer = out, .options = .{ .emit_null_optional_fields = false } };
    try w.beginObject();
    inline for (.{
        .{ "version", @as(u32, 1) },                .{ "id", r.id },                   .{ "directory", r.directory },
        .{ "trigger", r.trigger },                  .{ "started_ms", r.started },      .{ "wall_ms", r.wall_ms },
        .{ "model_ms", r.model_ms },                .{ "script_ms", r.script_ms },     .{ "between_turns_ms", r.wait_ms },
        .{ "other_ms", r.other_ms },                .{ "model_turns", r.turns },       .{ "attempts", r.attempts },
        .{ "scripts", r.scripts },                  .{ "failed_scripts", r.failed },   .{ "subagent_model_ms", r.sub_model_ms },
        .{ "subagent_script_ms", r.sub_script_ms }, .{ "skipped_records", r.damaged }, .{ "unreadable_files", r.unreadable },
        .{ "omitted_bodies", r.dropped },
    }) |field| {
        try w.objectField(field[0]);
        try w.write(field[1]);
    }
    try w.objectField("agents");
    try w.beginArray();
    for (r.agents) |agent| {
        try w.beginObject();
        inline for (.{
            .{ "id", agent.id },             .{ "root", agent.root },           .{ "parent_id", agent.parent },
            .{ "model_ms", agent.model_ms }, .{ "script_ms", agent.script_ms }, .{ "failed_scripts", agent.failed },
        }) |field| {
            try w.objectField(field[0]);
            try w.write(field[1]);
        }
        try w.objectField("steps");
        try w.beginArray();
        for (agent.steps) |s| {
            try w.write(.{
                .step = s.n,
                .kind = s.kind,
                .event_ids = s.ids,
                .task_id = s.task,
                .turn = s.turn,
                .started_ms = s.start,
                .elapsed_ms = s.busy_ms,
                .ok = s.ok,
                .provider = s.provider,
                .model = s.model,
                .status = s.status,
                .first_content_ms = s.first_content_ms,
                .input_tokens = s.input,
                .cache_read_tokens = s.cache_read,
                .output_tokens = s.output_tokens,
                .summary = @as(?Str, if (s.kind == .script) s.parsed.summary else null),
                .failure = @as(?Str, if (s.exit.len > 0) s.exit else null),
                .edited_files = @as(?[]const Str, if (s.edited_files.len > 0) s.edited_files else null),
                .checks = @as(?[]const Str, if (s.checks.len > 0) s.checks else null),
                .script = @as(?Str, if (full and s.kind == .script) s.body else null),
                .output = @as(?Str, if (full and s.kind == .script) s.output else null),
            });
        }
        try w.endArray();
        try w.endObject();
    }
    try w.endArray();
    try w.objectField("findings");
    try w.write(r.findings);
    try w.endObject();
    try out.writeByte('\n');
}

const fixture_format = "sairen.trace.fixture.v1";
const fixture_note =
    "Cinnamon traces record requests, timing, token counts, scripts, and tool outputs " ++
    "(not system prompts or assistant prose). This fixture replays tool timelines and " ++
    "regression checks rather than full chat prompts.";

const Replacement = struct { start: usize, end: usize, with: Str };

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

fn isBoundaryBefore(text: Str, i: usize) bool {
    return i == 0 or (!std.ascii.isAlphanumeric(text[i - 1]) and text[i - 1] != '_');
}

fn isAlreadyRedacted(val: Str) bool {
    return std.mem.startsWith(u8, val, "[REDACTED");
}

fn isEnvPlaceholder(val: Str) bool {
    if (val.len < 2) return false;
    if (val[0] == '$') return true;
    if (val[0] == '{' and val[val.len - 1] == '}') return true;
    if (val[0] == '<' and val[val.len - 1] == '>') return true;
    return false;
}

fn isLiteralKeyword(val: Str) bool {
    for ([_]Str{ "true", "false", "null", "none", "undefined" }) |kw| {
        if (std.ascii.eqlIgnoreCase(val, kw)) return true;
    }
    return false;
}

fn isTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "-._~+/=", c) != null;
}

fn hasDigit(s: Str) bool {
    for (s) |c| if (std.ascii.isDigit(c)) return true;
    return false;
}

fn hasUpper(s: Str) bool {
    for (s) |c| if (std.ascii.isUpper(c)) return true;
    return false;
}

fn isAllUpperAlpha(s: Str) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isUpper(c)) return false;
    return true;
}

fn isSecretKeyName(raw: Str) bool {
    var buf: [64]u8 = undefined;
    var len: usize = 0;
    for (raw) |c| {
        if (c == '_' or c == '-') continue;
        if (len == buf.len) return false;
        buf[len] = std.ascii.toLower(c);
        len += 1;
    }
    const norm = buf[0..len];
    if (norm.len == 0) return false;
    for ([_]Str{ "pwd", "oldpwd", "tokens", "maxtokens", "inputtokens", "outputtokens", "cachereadtokens", "cachecreationtokens", "totaltokens" }) |skip| {
        if (std.mem.eql(u8, norm, skip)) return false;
    }
    if (std.mem.find(u8, norm, "public") != null or std.mem.find(u8, norm, "publishable") != null) return false;
    if (std.mem.eql(u8, norm, "authorization")) return true;
    for ([_]Str{
        "password",      "passwd",     "pwd",        "apikey",
        "accesskey",     "privatekey", "secretkey",  "secret",
        "authkey",       "token",      "credential", "signingkey",
        "encryptionkey",
    }) |suffix| {
        if (std.mem.endsWith(u8, norm, suffix)) return true;
    }
    return false;
}

fn matchPem(text: Str, i: usize) ?Replacement {
    if (!std.mem.startsWith(u8, text[i..], "-----BEGIN ")) return null;
    const header_end = std.mem.findPos(u8, text, i + 11, "-----") orelse return null;
    if (std.mem.find(u8, text[i..header_end], "PRIVATE KEY") == null) return null;
    if (std.mem.findScalar(u8, text[i..header_end], '\n') != null) return null;
    const footer = std.mem.findPos(u8, text, header_end, "-----END ") orelse
        return .{ .start = i, .end = text.len, .with = "[REDACTED:private_key]" };
    const end = std.mem.findPos(u8, text, footer + 9, "-----") orelse
        return .{ .start = i, .end = text.len, .with = "[REDACTED:private_key]" };
    return .{ .start = i, .end = end + 5, .with = "[REDACTED:private_key]" };
}

fn matchUrlUserinfo(text: Str, i: usize) ?Replacement {
    if (!std.mem.startsWith(u8, text[i..], "://")) return null;
    var at = i + 3;
    var colon: ?usize = null;
    while (at < text.len) : (at += 1) {
        const c = text[at];
        if (c == '@') break;
        if (std.mem.findScalar(u8, "/?# \t\r\n\"'<>", c) != null) return null;
        if (c == ':' and colon == null) colon = at;
    }
    if (at >= text.len or text[at] != '@') return null;
    const col = colon orelse return null;
    if (col == i + 3 or at <= col + 1) return null;
    const pass = text[col + 1 .. at];
    if (isAlreadyRedacted(pass) or isEnvPlaceholder(pass)) return null;
    return .{ .start = col + 1, .end = at, .with = "[REDACTED]" };
}

fn matchAuthorization(text: Str, i: usize) ?Replacement {
    if (!isBoundaryBefore(text, i)) return null;
    const hdr = "authorization";
    if (!std.ascii.startsWithIgnoreCase(text[i..], hdr)) return null;
    var p = i + hdr.len;
    while (p < text.len and (text[p] == ' ' or text[p] == '\t')) p += 1;
    if (p >= text.len or text[p] != ':') return null;
    p += 1;
    while (p < text.len and (text[p] == ' ' or text[p] == '\t')) p += 1;
    if (p >= text.len) return null;
    if (std.ascii.startsWithIgnoreCase(text[p..], "bearer") and p + 6 < text.len and (text[p + 6] == ' ' or text[p + 6] == '\t')) {
        p += 6;
        while (p < text.len and (text[p] == ' ' or text[p] == '\t')) p += 1;
    }
    var end = p;
    while (end < text.len and std.mem.findScalar(u8, "\r\n'\",;]}", text[end]) == null) end += 1;
    while (end > p and (text[end - 1] == ' ' or text[end - 1] == '\t')) end -= 1;
    if (end <= p) return null;
    const val = text[p..end];
    if (isAlreadyRedacted(val) or isEnvPlaceholder(val)) return null;
    return .{ .start = p, .end = end, .with = "[REDACTED]" };
}

fn matchBearer(text: Str, i: usize) ?Replacement {
    if (!isBoundaryBefore(text, i)) return null;
    const word = "bearer";
    if (!std.ascii.startsWithIgnoreCase(text[i..], word)) return null;
    var p = i + word.len;
    if (p >= text.len or (text[p] != ' ' and text[p] != '\t')) return null;
    while (p < text.len and (text[p] == ' ' or text[p] == '\t')) p += 1;
    var end = p;
    while (end < text.len and isTokenChar(text[end])) end += 1;
    while (end > p and text[end - 1] == '.') end -= 1;
    if (end <= p) return null;
    const tok = text[p..end];
    if (isAlreadyRedacted(tok) or isEnvPlaceholder(tok)) return null;
    const has_sym = std.mem.findAny(u8, tok, "_-./+=~") != null;
    const looks_secret = hasDigit(tok) or has_sym or tok.len >= 12 or (tok.len >= 5 and isAllUpperAlpha(tok));
    if (!looks_secret) return null;
    return .{ .start = p, .end = end, .with = "[REDACTED]" };
}

fn matchPrefix(text: Str, i: usize) ?Replacement {
    if (i > 0 and isWordChar(text[i - 1])) return null;
    const Prefix = struct { p: Str, min: usize = 6, dots: bool = false, mixed: bool = false };
    const prefixes = [_]Prefix{
        .{ .p = "sk-ant-", .min = 6 },
        .{ .p = "sk-or-", .min = 6 },
        .{ .p = "sk-proj-", .min = 6 },
        .{ .p = "github_pat_", .min = 6 },
        .{ .p = "sk_live_", .min = 6 },
        .{ .p = "sk_test_", .min = 6 },
        .{ .p = "rk_live_", .min = 6 },
        .{ .p = "rk_test_", .min = 6 },
        .{ .p = "whsec_", .min = 6 },
        .{ .p = "glpat-", .min = 6 },
        .{ .p = "nvapi-", .min = 6 },
        .{ .p = "dop_v1_", .min = 6 },
        .{ .p = "shpat_", .min = 6 },
        .{ .p = "tskey-", .min = 6 },
        .{ .p = "AGE-SECRET-KEY-1", .min = 6 },
        .{ .p = "ghp_", .min = 6 },
        .{ .p = "gho_", .min = 6 },
        .{ .p = "ghu_", .min = 6 },
        .{ .p = "ghs_", .min = 6 },
        .{ .p = "ghr_", .min = 6 },
        .{ .p = "gsk_", .min = 6 },
        .{ .p = "xai-", .min = 6 },
        .{ .p = "hf_", .min = 6 },
        .{ .p = "AIza", .min = 10 },
        .{ .p = "ya29.", .min = 6, .dots = true },
        .{ .p = "xoxb-", .min = 6 },
        .{ .p = "xoxp-", .min = 6 },
        .{ .p = "xoxa-", .min = 6 },
        .{ .p = "xapp-", .min = 6 },
        .{ .p = "npm_", .min = 6 },
        .{ .p = "pypi-", .min = 6 },
        .{ .p = "SG.", .min = 10, .dots = true },
        .{ .p = "sk-", .min = 8, .mixed = true },
    };
    for (prefixes) |spec| {
        if (!std.mem.startsWith(u8, text[i..], spec.p)) continue;
        const start = i + spec.p.len;
        var end = start;
        while (end < text.len and (isWordChar(text[end]) or (spec.dots and text[end] == '.'))) end += 1;
        while (spec.dots and end > start and text[end - 1] == '.') end -= 1;
        const rest = text[start..end];
        if (rest.len < spec.min) continue;
        if (spec.mixed and !hasDigit(rest) and !hasUpper(rest)) continue;
        return .{ .start = i, .end = end, .with = "[REDACTED]" };
    }
    if (std.mem.startsWith(u8, text[i..], "AKIA") or std.mem.startsWith(u8, text[i..], "ASIA")) {
        var end = i;
        while (end < text.len and (std.ascii.isUpper(text[end]) or std.ascii.isDigit(text[end]))) end += 1;
        if (end - i >= 16 and end - i <= 24 and (end == text.len or !isWordChar(text[end])))
            return .{ .start = i, .end = end, .with = "[REDACTED]" };
    }
    if (std.mem.startsWith(u8, text[i..], "eyJ")) {
        var h = i;
        while (h < text.len and isWordChar(text[h])) h += 1;
        if (h - i >= 8 and h < text.len and text[h] == '.') {
            var b = h + 1;
            while (b < text.len and isWordChar(text[b])) b += 1;
            if (b - (h + 1) >= 8 and b < text.len and text[b] == '.') {
                var s = b + 1;
                while (s < text.len and isWordChar(text[s])) s += 1;
                if (s - (b + 1) >= 8) return .{ .start = i, .end = s, .with = "[REDACTED]" };
            }
        }
    }
    return null;
}

fn matchAssignment(text: Str, i: usize) ?Replacement {
    const sep = text[i];
    if (sep != '=' and sep != ':') return null;
    if (sep == ':' and std.mem.startsWith(u8, text[i..], "://")) return null;
    var name_end = i;
    while (name_end > 0 and (text[name_end - 1] == ' ' or text[name_end - 1] == '\t')) name_end -= 1;
    if (name_end > 0 and (text[name_end - 1] == '"' or text[name_end - 1] == '\'')) name_end -= 1;
    var name_start = name_end;
    while (name_start > 0 and isWordChar(text[name_start - 1])) name_start -= 1;
    if (name_start == name_end or !isSecretKeyName(text[name_start..name_end])) return null;

    var p = i + 1;
    while (p < text.len and (text[p] == ' ' or text[p] == '\t')) p += 1;
    if (p >= text.len or text[p] == '\r' or text[p] == '\n') return null;
    if (text[p] == '"' or text[p] == '\'') {
        const q = text[p];
        const v_start = p + 1;
        var v_end = v_start;
        while (v_end < text.len and text[v_end] != q and text[v_end] != '\n' and text[v_end] != '\r') {
            if (text[v_end] == '\\' and v_end + 1 < text.len) v_end += 2 else v_end += 1;
        }
        if (v_end <= v_start or v_end >= text.len or text[v_end] != q) return null;
        const val = text[v_start..v_end];
        if (isAlreadyRedacted(val) or isEnvPlaceholder(val) or isLiteralKeyword(val)) return null;
        return .{ .start = v_start, .end = v_end, .with = "[REDACTED]" };
    }
    var v_end = p;
    while (v_end < text.len and std.mem.findScalar(u8, " \t\r\n\"',;()[]}&|<>", text[v_end]) == null) v_end += 1;
    if (v_end <= p) return null;
    // Skip code expressions like `token = getToken()` or `api_key = os.environ["X"]`.
    if (v_end < text.len and (text[v_end] == '(' or text[v_end] == '[')) return null;
    const val = text[p..v_end];
    if (isAlreadyRedacted(val) or isEnvPlaceholder(val) or isLiteralKeyword(val)) return null;
    if (std.mem.startsWith(u8, val, "process.env.") or std.mem.startsWith(u8, val, "os.environ")) return null;
    return .{ .start = p, .end = v_end, .with = "[REDACTED]" };
}

fn matchHomePath(text: Str, i: usize) ?Replacement {
    if (text[i] != '/') return null;
    if (i > 0 and (std.ascii.isAlphanumeric(text[i - 1]) or text[i - 1] == '_' or text[i - 1] == '-' or text[i - 1] == '.')) return null;
    const prefix: Str = if (std.mem.startsWith(u8, text[i..], "/home/"))
        "/home/"
    else if (std.mem.startsWith(u8, text[i..], "/Users/"))
        "/Users/"
    else
        return null;
    var end = i + prefix.len;
    while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '.' or text[end] == '_' or text[end] == '-')) end += 1;
    const user = text[i + prefix.len .. end];
    if (user.len == 0 or std.mem.eql(u8, user, ".") or std.mem.eql(u8, user, "..")) return null;
    if (end < text.len and std.mem.findScalar(u8, "/ \t\r\n'\":;,)]}>&|", text[end]) == null) return null;
    return .{ .start = i, .end = end, .with = "$HOME" };
}

fn redactPatterns(a: Allocator, text: Str) !Str {
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const hit = matchPem(text, i) orelse
            matchUrlUserinfo(text, i) orelse
            matchAuthorization(text, i) orelse
            matchBearer(text, i) orelse
            matchPrefix(text, i) orelse
            matchHomePath(text, i) orelse
            matchAssignment(text, i);
        if (hit) |rep| {
            if (rep.start >= copied and rep.end > i) {
                try out.appendSlice(a, text[copied..rep.start]);
                try out.appendSlice(a, rep.with);
                copied = rep.end;
                i = rep.end;
                continue;
            }
        }
        i += 1;
    }
    if (copied == 0) return text;
    try out.appendSlice(a, text[copied..]);
    return out.items;
}

fn redactText(a: Allocator, text: Str, enabled: bool) !Str {
    if (!enabled or text.len == 0) return text;
    const scrubbed = try secrets.scrub(a, text);
    return redactPatterns(a, scrubbed);
}

fn appendUniqueRedacted(a: Allocator, list: *std.ArrayList(Str), items: []const Str, redacted: bool) !void {
    for (items) |item| {
        const clean_item = try redactText(a, item, redacted);
        for (list.items) |existing| {
            if (std.mem.eql(u8, existing, clean_item)) break;
        } else try list.append(a, clean_item);
    }
}

fn writeFixtureSteps(a: Allocator, w: *std.json.Stringify, steps: []const Step, started: u64, redacted: bool) !void {
    try w.beginArray();
    for (steps) |s| {
        try w.beginObject();
        try w.objectField("step");
        try w.write(s.n);
        try w.objectField("kind");
        try w.write(s.kind);
        try w.objectField("turn");
        try w.write(s.turn);
        try w.objectField("event_ids");
        try w.write(s.ids);
        try w.objectField("started_ms");
        try w.write(s.start);
        try w.objectField("offset_ms");
        try w.write(if (started == none) @as(u64, 0) else s.start -| started);
        try w.objectField("elapsed_ms");
        try w.write(s.busy_ms);
        try w.objectField("ok");
        try w.write(s.ok);
        if (s.provider.len > 0) {
            try w.objectField("provider");
            try w.write(s.provider);
        }
        if (s.model.len > 0) {
            try w.objectField("model");
            try w.write(s.model);
        }
        if (s.status) |st| {
            try w.objectField("status");
            try w.write(st);
        }
        if (s.first_content_ms) |fc| {
            try w.objectField("first_content_ms");
            try w.write(fc);
        }
        if (s.ids.len > 1) {
            try w.objectField("attempts");
            try w.write(s.ids.len);
        }
        if (s.input != null or s.cache_read != null or s.output_tokens != null) {
            try w.objectField("tokens");
            try w.write(.{ .input = s.input, .cache_read = s.cache_read, .output = s.output_tokens });
        }
        if (s.kind == .script) {
            try w.objectField("summary");
            try w.write(try redactText(a, s.parsed.summary, redacted));
            if (!s.dropped and s.body.len > 0) {
                try w.objectField("script");
                try w.write(try redactText(a, s.body, redacted));
            }
            if (!s.dropped and s.output.len > 0) {
                try w.objectField("output");
                try w.write(try redactText(a, s.output, redacted));
            }
            if (s.exit.len > 0) {
                try w.objectField("failure");
                try w.write(try redactText(a, s.exit, redacted));
            }
        } else if (!s.ok) {
            const msg = if (s.status) |st|
                try std.fmt.allocPrint(a, "status {d}", .{st})
            else
                "request failed";
            try w.objectField("failure");
            try w.write(msg);
        }
        if (s.edited_files.len > 0) {
            var edited: std.ArrayList(Str) = .empty;
            try appendUniqueRedacted(a, &edited, s.edited_files, redacted);
            try w.objectField("edited_files");
            try w.write(edited.items);
        }
        if (s.checks.len > 0) {
            var checks: std.ArrayList(Str) = .empty;
            try appendUniqueRedacted(a, &checks, s.checks, redacted);
            try w.objectField("checks");
            try w.write(checks.items);
        }
        try w.endObject();
    }
    try w.endArray();
}

fn writeFixtureJson(a: Allocator, r: *const Report, out: *Io.Writer, redacted: bool) !void {
    var total_input: u64 = 0;
    var total_cache_read: u64 = 0;
    var total_output: u64 = 0;
    var failed_model: usize = 0;
    var edited_files: std.ArrayList(Str) = .empty;
    var checks: std.ArrayList(Str) = .empty;
    for (r.steps) |s| {
        total_input +|= s.input orelse 0;
        total_cache_read +|= s.cache_read orelse 0;
        total_output +|= s.output_tokens orelse 0;
        if (s.kind == .model and !s.ok) failed_model += 1;
        try appendUniqueRedacted(a, &edited_files, s.edited_files, redacted);
        try appendUniqueRedacted(a, &checks, s.checks, redacted);
    }

    var w: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2, .emit_null_optional_fields = false } };
    try w.beginObject();
    try w.objectField("format");
    try w.write(fixture_format);
    try w.objectField("redacted");
    try w.write(redacted);
    try w.objectField("note");
    try w.write(fixture_note);

    try w.objectField("source");
    try w.beginObject();
    try w.objectField("id");
    try w.write(try redactText(a, r.id, redacted));
    if (r.trigger) |trig| {
        try w.objectField("trigger");
        try w.write(trig);
    }
    if (r.directory) |dir| {
        try w.objectField("directory");
        try w.write(try redactText(a, dir, redacted));
    }
    if (r.started != none) {
        try w.objectField("started_ms");
        try w.write(r.started);
    }
    try w.objectField("skipped_records");
    try w.write(r.damaged);
    try w.objectField("unreadable_files");
    try w.write(r.unreadable);
    try w.objectField("omitted_bodies");
    try w.write(r.dropped);
    try w.endObject();

    try w.objectField("summary");
    try w.beginObject();
    try w.objectField("turns");
    try w.write(r.turns);
    try w.objectField("scripts");
    try w.write(r.scripts);
    try w.objectField("steps");
    try w.write(r.steps.len);
    try w.objectField("attempts");
    try w.write(r.attempts);
    try w.objectField("subagents");
    try w.write(r.subagents);
    try w.objectField("wall_ms");
    try w.write(r.wall_ms);
    try w.objectField("model_ms");
    try w.write(r.model_ms);
    try w.objectField("script_ms");
    try w.write(r.script_ms);
    try w.objectField("between_turns_ms");
    try w.write(r.wait_ms);
    try w.objectField("other_ms");
    try w.write(r.other_ms);
    try w.objectField("failures");
    try w.write(r.failed + failed_model);
    try w.objectField("failed_scripts");
    try w.write(r.failed);
    try w.objectField("failed_model_turns");
    try w.write(failed_model);
    try w.objectField("total_tokens");
    try w.write(.{ .input = total_input, .cache_read = total_cache_read, .output = total_output });
    try w.objectField("edited_files");
    try w.write(edited_files.items);
    try w.objectField("checks");
    try w.write(checks.items);
    try w.endObject();

    try w.objectField("turns");
    try writeFixtureSteps(a, &w, r.steps, r.started, redacted);

    if (r.subagents > 0) {
        try w.objectField("subagents");
        try w.beginArray();
        for (r.agents) |agent| {
            if (agent.root) continue;
            try w.beginObject();
            try w.objectField("id");
            try w.write(agent.id);
            if (agent.parent) |p| {
                try w.objectField("parent_id");
                try w.write(p);
            }
            try w.objectField("model_ms");
            try w.write(agent.model_ms);
            try w.objectField("script_ms");
            try w.write(agent.script_ms);
            try w.objectField("failed_scripts");
            try w.write(agent.failed);
            try w.objectField("steps");
            try writeFixtureSteps(a, &w, agent.steps, r.started, redacted);
            try w.endObject();
        }
        try w.endArray();
    }

    try w.endObject();
    try out.writeByte('\n');
}

fn writeAtomic(io: Io, path: Str, bytes: Str) !void {
    const base = std.fs.path.basename(path);
    if (path.len == 0 or base.len == 0 or path[path.len - 1] == '/' or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, ".."))
        return error.InvalidOutputPath;
    const dir_path = std.fs.path.dirname(path) orelse ".";
    const dir = Io.Dir.cwd().openDir(io, dir_path, .{}) catch |err| switch (err) {
        error.FileNotFound => try Io.Dir.cwd().createDirPathOpen(io, dir_path, .{}),
        else => return err,
    };
    defer dir.close(io);
    const private: Io.File.Permissions = @fromBackingInt(@as(posix.mode_t, 0o600));
    var tmp = try dir.createFileAtomic(io, base, .{ .replace = true, .permissions = private });
    defer tmp.deinit(io);
    try tmp.file.writeStreamingAll(io, bytes);
    try tmp.replace(io);
}

fn classifyLine(scratch: Allocator, line: Str) analyze.Kind {
    const Probe = struct {
        request: u64 = 0,
        name: Str = "",
        arguments: Str = "",
    };
    const p = std.json.parseFromSliceLeaky(Probe, scratch, line, .{ .ignore_unknown_fields = true }) catch return .traces;
    if (p.request != 0 and p.name.len == 0) return .requests;
    if (p.name.len == 0 and p.arguments.len == 0) return .requests;
    return .traces;
}

const Mode = enum { list, replay, capture };

const Options = struct {
    all: bool = false,
    json: bool = false,
    full: bool = false,
    redact: bool = true,
    saw_redact: bool = false,
    saw_raw: bool = false,
    out_path: ?Str = null,
    last: usize = 20,
    run: ?Str = null,
};

const Cli = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    out: *Io.Writer,
    err: *Io.Writer,
    requests: Str = "",
    traces: Str = "",

    fn fail(c: Cli, code: u8, comptime fmt: Str, args: anytype) !u8 {
        try c.err.print("cinnamon: " ++ fmt ++ "\n", args);
        try c.err.flush();
        return code;
    }

    fn read(c: Cli, sink: anytype) !void {
        const buf = try c.gpa.alloc(u8, max_line);
        defer c.gpa.free(buf);
        try analyze.eachLine(c.gpa, c.io, c.requests, .requests, buf, sink);
        try analyze.eachLine(c.gpa, c.io, c.traces, .traces, buf, sink);
    }

    fn loadFile(c: Cli, path: Str) !struct { load: *Load, run: Run } {
        const file = try Io.Dir.cwd().openFile(c.io, path, .{});
        defer file.close(c.io);
        const st = try file.stat(c.io);
        if (st.kind == .directory) return error.IsDir;
        const load = try c.arena.create(Load);
        load.* = .{
            .arena = c.arena,
            .wanted = "",
            .process = false,
            .any = true,
            .directory = null,
        };
        const buf = try c.gpa.alloc(u8, max_line);
        defer c.gpa.free(buf);
        var scratch: std.heap.ArenaAllocator = .init(c.gpa);
        defer scratch.deinit();
        var reader = file.readerStreaming(c.io, buf);
        while (true) {
            const raw = reader.interface.takeDelimiter('\n') catch |e| switch (e) {
                error.StreamTooLong => {
                    load.skipped(reader.interface.buffered());
                    _ = reader.interface.discardDelimiterInclusive('\n') catch |d| {
                        if (d != error.EndOfStream) load.unreadable();
                        break;
                    };
                    continue;
                },
                error.ReadFailed => {
                    load.unreadable();
                    break;
                },
            } orelse break;
            if (std.mem.trim(u8, raw, " \t\r").len == 0) continue;
            _ = scratch.reset(.retain_capacity);
            const kind = classifyLine(scratch.allocator(), raw);
            try load.line(scratch.allocator(), kind, raw);
        }
        if (load.steps.items.len == 0) return error.EmptyTrace;
        const first_task = for (load.steps.items) |step| {
            if (step.task.len > 0) break step.task;
        } else std.fs.path.stem(path);
        load.wanted = first_task;
        return .{
            .load = load,
            .run = .{
                .id = first_task,
                .directory = load.directory,
                .trigger = load.trigger,
            },
        };
    }

    fn emitFixture(c: Cli, report: *const Report, options: Options) !u8 {
        if (options.out_path) |out_path| {
            var buf: Io.Writer.Allocating = .init(c.gpa);
            defer buf.deinit();
            try writeFixtureJson(c.arena, report, &buf.writer, options.redact);
            writeAtomic(c.io, out_path, buf.written()) catch |e|
                return c.fail(1, "cannot write fixture to {s} ({t})", .{ out_path, e });
            return 0;
        }
        try writeFixtureJson(c.arena, report, c.out, options.redact);
        try c.out.flush();
        return 0;
    }

    fn list(c: Cli, index: *const Index, runs: []const Run, here: Str, options: Options) !void {
        var shown: std.ArrayList(Run) = .empty;
        var elsewhere: usize = 0;
        for (runs) |r| {
            if (!options.all and !std.mem.eql(u8, r.directory orelse "", here)) {
                if (r.directory == null) elsewhere += 1;
                continue;
            }
            if (shown.items.len < options.last) try shown.append(c.arena, r);
        }
        if (options.json) {
            try std.json.Stringify.value(.{ .version = 1, .runs = shown.items, .without_directory = elsewhere, .skipped_records = index.skipped_records, .unreadable_files = index.unreadable_files }, .{}, c.out);
            return c.out.writeByte('\n');
        }
        const now: u64 = @intCast(@max(0, Io.Clock.real.now(c.io).toMilliseconds()));
        for (shown.items) |r| {
            var buf: [32]u8 = undefined;
            try clean(c.out, short(r.id), false);
            try c.out.print("  {s} ago", .{duration(&buf, now -| r.ended_ms)});
            try c.out.print("  took {s}", .{duration(&buf, r.ended_ms - r.started_ms)});
            try c.out.print("  {d} requests, {d} scripts", .{ r.requests, r.scripts });
            if (r.failed_scripts > 0) try c.out.print(" ({d} failed)", .{r.failed_scripts});
            if (r.subagents > 0) try c.out.print(", {d} subagents", .{r.subagents});
            if (r.trigger) |trigger| {
                try c.out.writeAll("  ");
                try clean(c.out, trigger, false);
            }
            if (r.model.len > 0) {
                try c.out.writeAll("  ");
                try clean(c.out, r.model, false);
            }
            if (options.all) {
                try c.out.writeAll("  ");
                try clean(c.out, r.directory orelse "(directory not recorded)", false);
            }
            try c.out.writeByte('\n');
        }
        if (shown.items.len == 0) try c.out.writeAll(if (options.all) "No runs recorded.\n" else "No runs recorded for this directory.\n");
        if (elsewhere > 0) try c.out.print("{d} older runs don't name their directory; cin trace list --all includes them.\n", .{elsewhere});
        if (index.skipped_records + index.unreadable_files > 0) try c.out.print("Skipped {d} records; {d} unreadable files.\n", .{ index.skipped_records, index.unreadable_files });
    }
};

const Choice = struct { run: Run, process: bool = false };

/// A task ID, a process's run ID, or the start of either.
fn choose(runs: []const Run, wanted: Str, matches: *usize) ?Choice {
    for (runs) |r| if (std.mem.eql(u8, r.id, wanted)) {
        matches.* = 1;
        return .{ .run = r };
    };
    var found: ?Choice = null;
    matches.* = 0;
    for (runs) |r| if (std.mem.startsWith(u8, r.id, wanted)) {
        found = .{ .run = r };
        matches.* += 1;
    };
    for (runs, 0..) |r, i| {
        if (std.mem.eql(u8, r.process_id, r.id) or !std.mem.startsWith(u8, r.process_id, wanted)) continue;
        const again = for (runs[0..i]) |other| {
            if (std.mem.eql(u8, other.process_id, r.process_id)) break true;
        } else false;
        if (again) continue;
        found = .{ .run = r, .process = true };
        matches.* += 1;
    }
    return if (matches.* == 1) found else null;
}

pub fn run(gpa: Allocator, arena: Allocator, io: Io, env: *const std.process.Environ.Map, out: *Io.Writer, err: *Io.Writer, args: []const Str) !u8 {
    var c: Cli = .{ .gpa = gpa, .arena = arena, .io = io, .out = out, .err = err };
    const mode: Mode = if (std.mem.eql(u8, args[0], "list"))
        .list
    else if (std.mem.eql(u8, args[0], "capture"))
        .capture
    else
        .replay;
    var options: Options = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (mode != .capture and std.mem.eql(u8, arg, "--json")) {
            options.json = true;
        } else if (mode == .list and std.mem.eql(u8, arg, "--all")) {
            options.all = true;
        } else if (mode == .list and std.mem.eql(u8, arg, "--last")) {
            i += 1;
            options.last = std.fmt.parseInt(usize, if (i < args.len) args[i] else "", 10) catch 0;
            if (options.last == 0 or options.last > analyze.max_tasks) return c.fail(2, "--last needs a number from 1 to {d}", .{analyze.max_tasks});
        } else if (mode == .replay and std.mem.eql(u8, arg, "--full")) {
            options.full = true;
        } else if (mode == .capture and std.mem.eql(u8, arg, "--redact")) {
            if (options.saw_raw) return c.fail(2, "--redact and --raw cannot be used together", .{});
            options.saw_redact = true;
            options.redact = true;
        } else if (mode == .capture and std.mem.eql(u8, arg, "--raw")) {
            if (options.saw_redact) return c.fail(2, "--redact and --raw cannot be used together", .{});
            options.saw_raw = true;
            options.redact = false;
        } else if (mode == .capture and std.mem.eql(u8, arg, "--out")) {
            i += 1;
            const path = if (i < args.len) args[i] else "";
            if (path.len == 0) return c.fail(2, "--out needs a file path", .{});
            options.out_path = path;
        } else if (mode != .list and options.run == null and arg.len > 0 and arg[0] != '-') {
            options.run = arg;
        } else return c.fail(2, "unexpected argument {s}\nTry cin --help.", .{arg});
    }
    if (mode == .capture) {
        const target = options.run orelse return c.fail(2, "capture needs a trace ID or JSONL file path\nTry cin --help.", .{});
        if (c.loadFile(target)) |loaded| {
            const report = try build(arena, loaded.load, loaded.run);
            return c.emitFixture(&report, options);
        } else |e| switch (e) {
            error.FileNotFound => if (std.mem.findScalar(u8, target, '/') != null or std.mem.endsWith(u8, target, ".jsonl"))
                return c.fail(1, "trace file not found: {s}", .{target}),
            error.IsDir => return c.fail(1, "expected a trace ID or JSONL file, not directory: {s}", .{target}),
            error.EmptyTrace => return c.fail(1, "no valid trace records in {s}", .{target}),
            error.OutOfMemory => return error.OutOfMemory,
            else => return c.fail(1, "cannot read trace file {s} ({t})", .{ target, e }),
        }
    }
    c.requests = Trace.statePath(arena, env, "requests") catch return c.fail(1, "no state directory; set HOME or an absolute XDG_STATE_HOME", .{});
    c.traces = try Trace.statePath(arena, env, "traces");
    const here = std.process.currentPathAlloc(io, arena) catch "";

    var index: Index = .{ .arena = arena };
    c.read(&index) catch |e| return if (e == error.OutOfMemory) e else c.fail(1, "cannot read trace history ({t})", .{e});
    const runs = index.runs.values();
    std.mem.sort(Run, runs, {}, Run.newer);
    if (mode == .list) {
        try c.list(&index, runs, here, options);
        try out.flush();
        return 0;
    }

    var matches: usize = 0;
    const choice: Choice = if (options.run) |wanted|
        choose(runs, wanted, &matches) orelse
            return if (matches > 1)
                c.fail(1, "{d} runs start with {s}; use more of the ID", .{ matches, wanted })
            else
                c.fail(1, "no recorded run {s}; cin trace list --all shows them", .{wanted})
    else for (runs) |r| {
        if (std.mem.eql(u8, r.directory orelse "", here)) break .{ .run = r };
    } else return c.fail(1, "no recorded run names this directory; cin trace list --all shows every run, including older ones without a directory", .{});

    var load: Load = .{
        .arena = arena,
        .wanted = if (choice.process) choice.run.process_id else choice.run.id,
        .process = choice.process,
        .directory = choice.run.directory,
        .trigger = choice.run.trigger,
    };
    c.read(&load) catch |e| return if (e == error.OutOfMemory) e else c.fail(1, "cannot read trace history ({t})", .{e});
    if (load.steps.items.len == 0) return c.fail(1, "that run's records are gone", .{});
    const report = try build(arena, &load, choice.run);
    if (mode == .capture) return c.emitFixture(&report, options);
    if (options.json) try writeJson(&report, out, options.full) else {
        const text: Text = .{ .out = out, .report = &report, .full = options.full };
        try text.write();
    }
    try out.flush();
    return 0;
}

test "a script's actions are only claimed when all of it is understood" {
    const testing = std.testing;
    var mem = std.heap.ArenaAllocator.init(testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    const plain = try parseScript(a, "/w", "cd /w/sub && sed -n '1,20p' a.zig b.zig; grep -rn 'SECRET' src");
    try testing.expect(plain.complete);
    try testing.expectEqualStrings("/w/sub/a.zig", plain.acts[0].path);
    try testing.expectEqual(20, plain.acts[1].to);
    try testing.expectEqualStrings("SECRET", plain.acts[2].pattern);
    try testing.expectEqualStrings("read sub/a.zig · read sub/b.zig · search sub/src", plain.summary);
    // A native call can hide a second command behind its own summary.
    for ([_]Str{ "m.read a && rm b", "m.read a > b", "x=$(m.read a && rm b)", "cat \"$f\"", "cat a b c d", "rm a", "cat a; cd b; cat c", "ls *.zig" }) |text|
        try testing.expect(!(try parseScript(a, "/w", text)).complete);
    for ([_]Str{ "curl -H 'Bearer SECRET' x", "SECRET=1 ./SECRET", "m.agent 'SECRET task'", "m.web_search SECRET", "git commit -m SECRET", "python3 -c 'print(\"SECRET\")'", "cat \"$(SECRET)\"", "echo SECRET", "grep SECRET a" }) |text| {
        const parsed = try parseScript(a, "/w", text);
        try testing.expect(std.mem.find(u8, parsed.summary, "SECRET") == null);
        try testing.expect(parsed.summary.len > 0);
    }
}

test "control characters never reach the terminal" {
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try clean(&out.writer, "a\x1b[31mb\n\u{202e}é", false);
    try std.testing.expectEqualStrings("a?[31mb??é", out.written());
}

test "capture redaction scrubs tokens, headers, assignments, URL credentials, and home paths" {
    const testing = std.testing;
    var mem = std.heap.ArenaAllocator.init(testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();

    const cases = [_]struct { in: Str, absent: []const Str, present: []const Str }{
        .{
            .in = "key=sk-ant-api03-Ab12Cd34Ef56Gh78Ij90Kl gh=ghp_Ab12Cd34Ef56 o=gho_Zy98Xw76Vu54",
            .absent = &.{ "Ab12Cd34", "Zy98Xw76" },
            .present = &.{"[REDACTED]"},
        },
        .{
            .in = "aws=AKIAIOSFODNN7EXAMPLE",
            .absent = &.{"AKIAIOSFODNN7EXAMPLE"},
            .present = &.{"[REDACTED]"},
        },
        .{
            .in = "curl -H 'Authorization: Bearer tok_1234567890abcdef' https://api.example.com",
            .absent = &.{"tok_1234567890abcdef"},
            .present = &.{"Authorization: Bearer [REDACTED]"},
        },
        .{
            .in = "curl -H 'Authorization: Basic dXNlcjpwYXNz' host",
            .absent = &.{"dXNlcjpwYXNz"},
            .present = &.{"Authorization: [REDACTED]"},
        },
        .{
            .in = "Bearer SECRET",
            .absent = &.{"SECRET"},
            .present = &.{"Bearer [REDACTED]"},
        },
        .{
            .in = "api_key=myplainvalue123 TOKEN=xyz987 SECRET=shhh123 PASSWORD='hunter2!'",
            .absent = &.{ "myplainvalue123", "xyz987", "shhh123", "hunter2!" },
            .present = &.{ "api_key=[REDACTED]", "TOKEN=[REDACTED]", "SECRET=[REDACTED]", "PASSWORD='[REDACTED]'" },
        },
        .{
            .in = "postgres://admin:s3cr3tp4ss@db.internal:5432/app?api_key=sk-proj-Ab12Cd34Ef56",
            .absent = &.{ "s3cr3tp4ss", "Ab12Cd34Ef56" },
            .present = &.{ "postgres://admin:[REDACTED]@db.internal:5432/app", "api_key=[REDACTED]" },
        },
        .{
            .in = "-----BEGIN RSA PRIVATE KEY-----\nMIIEpAIBAAKCAQEA\n-----END RSA PRIVATE KEY-----",
            .absent = &.{"MIIEpAIBAAKCAQEA"},
            .present = &.{"[REDACTED:private_key]"},
        },
        .{
            .in = "cat /home/alice/project/src/main.zig && ls /Users/bob.smith/.config /home/alice",
            .absent = &.{ "/home/alice", "/Users/bob.smith" },
            .present = &.{ "$HOME/project/src/main.zig", "$HOME/.config", " $HOME" },
        },
        .{
            .in = "max_tokens=4096 api_key=os.environ['K'] token = getToken() password=$DB_PASS sk-learn-contrib-pkg Bearer token authentication",
            .absent = &.{},
            .present = &.{ "max_tokens=4096", "os.environ", "getToken()", "$DB_PASS", "sk-learn-contrib-pkg", "Bearer token authentication" },
        },
    };
    for (cases) |c| {
        const got = try redactText(a, c.in, true);
        for (c.absent) |bad| try testing.expect(std.mem.find(u8, got, bad) == null);
        for (c.present) |want| try testing.expect(std.mem.find(u8, got, want) != null);
    }
    const raw = "TOKEN=keepme /home/alice/proj";
    try testing.expectEqualStrings(raw, try redactText(a, raw, false));
}

test "capture fixture JSON has required schema and redacts bodies" {
    const testing = std.testing;
    var mem = std.heap.ArenaAllocator.init(testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    var steps = [_]Step{
        .{
            .kind = .model,
            .agent = "agent1",
            .n = 1,
            .id = "agent1:r1",
            .ids = &.{"agent1:r1"},
            .parent = null,
            .depth = 0,
            .root = true,
            .task = "run1",
            .turn = 1,
            .start = 1000,
            .end = 1500,
            .busy_ms = 500,
            .ok = true,
            .provider = "custom",
            .model = "mock-1",
            .input = 200,
            .cache_read = 50,
            .output_tokens = 25,
        },
        .{
            .kind = .script,
            .agent = "agent1",
            .n = 2,
            .id = "agent1:1",
            .ids = &.{"agent1:1"},
            .parent = null,
            .depth = 0,
            .root = true,
            .task = "run1",
            .turn = 1,
            .start = 1500,
            .end = 1600,
            .busy_ms = 100,
            .ok = false,
            .provider = "custom",
            .model = "mock-1",
            .parsed = .{ .summary = "curl" },
            .exit = "exit 7",
            .body = "curl -H 'Authorization: Bearer tok_supersecret123' /home/alice/app",
            .output = "PASSWORD=mysecretpw\n[exited with code 7]",
            .edited_files = &.{"/home/alice/app/a.zig"},
            .checks = &.{"zig build test"},
        },
    };
    var agents = [_]Agent{.{
        .id = "agent1",
        .parent = null,
        .steps = &steps,
        .start = 1000,
        .end = 1600,
        .model_ms = 500,
        .script_ms = 100,
        .turns = 1,
        .scripts = 1,
        .failed = 1,
        .root = true,
    }};
    const report: Report = .{
        .id = "run1",
        .directory = "/home/alice/app",
        .trigger = "user",
        .started = 1000,
        .ended = 1600,
        .steps = &steps,
        .agents = &agents,
        .findings = &.{},
        .wall_ms = 600,
        .model_ms = 500,
        .script_ms = 100,
        .turns = 1,
        .attempts = 1,
        .scripts = 1,
        .failed = 1,
        .damaged = 0,
        .dropped = 0,
        .unreadable = 0,
    };
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeFixtureJson(a, &report, &out.writer, true);
    const json_text = out.written();
    for ([_]Str{ "tok_supersecret123", "mysecretpw", "/home/alice" }) |bad|
        try testing.expect(std.mem.find(u8, json_text, bad) == null);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, json_text, .{});
    const root = parsed.object;
    try testing.expectEqualStrings("sairen.trace.fixture.v1", root.get("format").?.string);
    try testing.expect(root.get("redacted").?.bool);
    try testing.expect(std.mem.find(u8, root.get("note").?.string, "not system prompts") != null);
    try testing.expectEqualStrings("$HOME/app", root.get("source").?.object.get("directory").?.string);
    const summary = root.get("summary").?.object;
    try testing.expectEqual(@as(i64, 1), summary.get("turns").?.integer);
    try testing.expectEqual(@as(i64, 1), summary.get("failures").?.integer);
    try testing.expectEqual(@as(i64, 600), summary.get("wall_ms").?.integer);
    try testing.expectEqual(@as(i64, 200), summary.get("total_tokens").?.object.get("input").?.integer);
    try testing.expectEqualStrings("$HOME/app/a.zig", summary.get("edited_files").?.array.items[0].string);
    try testing.expectEqualStrings("zig build test", summary.get("checks").?.array.items[0].string);
    const turns_arr = root.get("turns").?.array.items;
    try testing.expectEqual(@as(usize, 2), turns_arr.len);
    try testing.expectEqualStrings("exit 7", turns_arr[1].object.get("failure").?.string);
    try testing.expect(std.mem.find(u8, turns_arr[1].object.get("script").?.string, "Authorization: Bearer [REDACTED]") != null);
    try testing.expect(std.mem.find(u8, turns_arr[1].object.get("output").?.string, "PASSWORD=[REDACTED]") != null);
}
