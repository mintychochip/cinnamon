//! The model-visible seam: two tools, however many things a script can do.
//!
//! `execute` runs one Bash script with the native file tools inlined as
//! functions, so independent work batches into a single turn instead of a
//! round trip per call. `search` returns the usage and schema of whatever
//! matches a query, which keeps those details out of the prompt until a
//! vague task actually needs them. The prompt carries only the signatures in
//! the catalog below, and the catalog is also what `search` ranks, so the two
//! can't drift apart.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const auth = @import("auth.zig");
const tools = @import("tools.zig");
const Output = @import("output.zig").Output;

const definitions = [_]tools.Definition{
    .{ .name = "execute", .description = "Run one Bash script in the working directory, with the native functions and scheduling helpers from the system prompt inlined. Put independent jobs in m.parallel rather than spending a turn on each. Returns the script's output, last 50KB.", .parameters =
    \\{"type":"object","properties":{"script":{"type":"string"},"timeout":{"type":"integer","description":"Seconds, default 120"},"mmd":{"type":"string","description":"Optional Mermaid flowchart detail to draw for the user above this call, only when branches or dependencies need a diagram; it doesn't run"}},"required":["script"]}
    },
    .{ .name = "search", .description = "Find what a script can do, by name or by describing the job. Only needed when the prompt's signatures don't settle the choice. Returns usage, an example and arguments; runs nothing.", .parameters =
    \\{"type":"object","properties":{"query":{"type":"string"}},"required":["query"]}
    },
};

/// The request's `tools` field, in each protocol's shape.
pub fn schemas(comptime protocol: @import("auth.zig").Protocol) []const u8 {
    return tools.renderSchemas(protocol, &definitions);
}

const Entry = struct {
    name: []const u8,
    contract: []const u8,
    description: []const u8,
    usage: []const u8,
    example: []const u8,
    concepts: []const u8,
    arguments: []const u8 = "",
};

/// The native tools from tools.zig, a subagent, and the two scheduling
/// helpers. Adding a capability means adding a row here, not a schema to
/// every request.
const catalog = blk: {
    var entries: [tools.natives.len + 3]Entry = undefined;
    for (tools.natives, 0..) |native, i| entries[i] = .{
        .name = native.tool.name,
        .description = native.tool.description,
        .usage = native.usage,
        .contract = native.contract,
        .example = native.example,
        .concepts = native.concepts,
        // Bash commands take their own arguments; the timeout belongs to execute.
        .arguments = if (std.mem.eql(u8, native.tool.name, "bash")) "" else native.tool.parameters,
    };
    entries[tools.natives.len] = .{
        .name = "agent",
        .description = "Run a fresh copy of mcode on the task in stdin, or in the argument if you give one. It uses the same provider and model, starts with the system prompt and AGENTS.md rather than this conversation, and returns only its final answer. Give it the whole task, including the files and what done means. It shares execute's timeout, so raise that for substantial work, and subagents stop two levels deep.",
        .usage = "m.agent <<'TASK' … TASK",
        .contract = "fresh agent, shared workspace and timeout, final answer only; depth limit 2",
        .example = "m.parallel <<'JOBS'\nm.agent <<'TASK'\nReview src/auth.zig for credential leaks. Report file and line for each.\nTASK\n---\nm.agent <<'TASK'\nReview src/tools.zig for unbounded output. Report file and line for each.\nTASK\nJOBS",
        .concepts = "delegate delegation subagent worker spawn child separate fresh context investigate research review task tasks agent agents hand off",
    };
    entries[tools.natives.len + 1] = .{
        .name = "parallel",
        .description = "Run jobs at the same time, separated by a line containing only ---. Output returns in the order the jobs were written, each job keeping only its last 50KB, and the script stops after the block if any job failed, so work that depends on a job belongs after it and never inside a sibling. Jobs see variables set earlier but can't pass any back.",
        .usage = "m.parallel <<'JOBS' … jobs separated by a --- line … JOBS",
        .contract = "independent jobs inherit variables, cannot set yours; ordered output, join fails if any fail",
        .example = "m.parallel <<'JOBS'\nm.edit a.txt 'old a' 'new a'\n---\nm.edit b.txt 'old b' 'new b'\n---\ngit status --short\nJOBS",
        .concepts = "simultaneously concurrent concurrency together batch batched multiple several independent independently jobs faster latency speed asynchronous same time",
    };
    entries[tools.natives.len + 2] = .{
        .name = "guide",
        .description = "Stop the script here and return stdin to the model, because what comes next depends on reading it. Nothing after it runs. Top level only, since a subshell can only stop itself.",
        .usage = "m.guide [LABEL] <<<\"$evidence\"",
        .contract = "top level only; return stdin to the model and end this script, not a resumable pause",
        .example = "out=$(zig build test 2>&1) || m.guide 'tests failed' <<<\"$out\"",
        .concepts = "decide decision judgment pause stop review conditional branch unknown unsure evidence depends result first before continuing",
    };
    break :blk entries;
};

/// The signatures the model starts with, generated from the catalog so it
/// rarely has a reason to search.
const intro = "\nWork through execute; call search only when unsure what a script can do. execute is one fail-fast Bash script, with pipefail, containing:\n";
const failures = " Discovery probes can legitimately miss: put || true on grep, git log, ls and other optional checks, so useful parallel output isn't reported as a failed script. Don't mask edits or tests.";
const diagrams = "\nDiagrams draw as terminal characters. Put a ```mermaid fence in a reply, or the same source in execute's optional mmd detail when it belongs with that call. Use flowchart LR or TD, A[label], A{choice}, and A -->|label| B chains; keep labels short and graphs acyclic, because subgraphs, cycles and styling stay as source. A diagram has to earn its place over prose.";
pub const prompt = blk: {
    var text: []const u8 = intro;
    for (catalog) |entry| text = text ++ "  " ++ entry.usage ++ "\n";
    break :blk text ++
        "Batch independent reads, edits and commands into one m.parallel: the jobs start together, their output returns in the order written, and a failed job stops the script, so dependent work belongs after the block. Jobs see earlier variables but can't pass any back. Use m.agent for sizable independent tasks that deserve fresh context, several at once in m.parallel; give each the complete task and raise execute's timeout when the work needs it. It returns only the final answer, two levels deep at most, so simple reads and commands stay in this script. Capture output you don't need to see and print only what decides the next step. When a result needs your judgment, stop there — out=$(cmd 2>&1) || m.guide <<<\"$out\" — instead of guessing the rest." ++ failures ++ diagrams;
};

pub const decision_prompt = blk: {
    var text: []const u8 = intro;
    for (catalog) |entry| text = text ++ "  " ++ entry.usage ++ " — " ++ entry.contract ++ "\n";
    break :blk text ++
        \\Before writing a script, identify the next decision that needs new evidence. Run everything you can specify up to that point in one execute. Use m.parallel for independent work; put dependent commands after the join. Pass data and branch on status locally. Don't guess an edit before understanding the code. Discover project checks from the repo and include relevant verification after edits. Earlier writes survive failure.
        \\Return only evidence for the next decision or final answer. For example: out=$(cmd 2>&1) || m.guide 'check failed' <<<"$out"
        \\Keep simple work local. Give m.agent only sizable independent tasks with complete context and enough timeout.
    ++ failures ++ diagrams;
};

/// One experiment at a time. `b` is the earlier bundled prompt; the three
/// named candidates keep A's prompt apart from the interface they expose.
pub const Harness = enum { a, b, explore, edit, verify };

pub const edit_prompt = prompt ++
    \\
    \\For a multiline edit, prefer m.replace with the old and new text in one heredoc:
    \\m.replace PATH <<'EDIT'
    \\exact old text
    \\=== mcode new ===
    \\replacement text
    \\EDIT
    \\The old text must occur exactly once. The separator is a line by itself; m.replace treats the surrounding blocks as lines, so m.edit remains available when a trailing newline matters.
;
pub const verify_prompt = prompt ++
    \\
    \\After edits, run m.check in the same script when the project has a conventional test suite. It runs that suite from the original working directory and returns its exit status; don't build a temporary verification script merely to rerun checks the project already owns.
;

pub const max_depth = 2;

/// What a subagent needs to land on the same provider and model. The
/// credential isn't here: the child resolves it itself, from the store or
/// the environment it inherited.
pub const Context = struct {
    id: []const u8 = "custom",
    protocol: auth.Protocol = .chat,
    base_url: []const u8 = "",
    model: []const u8 = "",
    depth: u8 = 0,
    /// Trace correlation for subagents this script starts; IDs only.
    trace_run: ?[]const u8 = null,
    trace_parent: ?[]const u8 = null,
    /// The parent already learned this from the endpoint its children share.
    stream_options_rejected: bool = false,
    harness: Harness = .a,
    output: ?*Output = null,
};

/// A decoded tool call. The caller can show `display` before running it
/// without parsing the model's JSON twice. Malformed and unknown calls
/// already hold their result, because failures belong to the model too.
pub const Invocation = union(enum) {
    execute: ExecuteArgs,
    search: SearchArgs,
    invalid: tools.Result,

    /// One bounded line: the script's first real command, or the query.
    /// An ellipsis says more follows; the terminal clips further by cells.
    pub fn display(call: Invocation, arena: Allocator) error{OutOfMemory}![]const u8 {
        return switch (call) {
            .execute => |args| summarize(arena, args.script, true),
            .search => |args| summarize(arena, args.query, false),
            .invalid => "",
        };
    }

    pub fn diagram(call: Invocation) []const u8 {
        return switch (call) {
            .execute => |args| args.mmd orelse "",
            .search, .invalid => "",
        };
    }

    pub fn run(call: Invocation, context: Context, arena: Allocator, io: Io) error{OutOfMemory}!tools.Result {
        return switch (call) {
            .execute => |args| tools.asResult(arena, execute(context, arena, io, args)),
            .search => |args| tools.asResult(arena, search(context, arena, io, args)),
            .invalid => |result| result,
        };
    }
};

pub fn parse(arena: Allocator, name: []const u8, arguments: []const u8) error{OutOfMemory}!Invocation {
    if (std.mem.eql(u8, name, "execute")) {
        return switch (try decode(ExecuteArgs, arena, arguments)) {
            .ok => |args| .{ .execute = args },
            .invalid => |result| .{ .invalid = result },
        };
    }
    if (std.mem.eql(u8, name, "search")) {
        return switch (try decode(SearchArgs, arena, arguments)) {
            .ok => |args| .{ .search = args },
            .invalid => |result| .{ .invalid = result },
        };
    }
    return .{ .invalid = try tools.failure(arena, "unknown tool \"{s}\"; use execute, or search when unsure what a script can do", .{name}) };
}

fn decode(comptime Args: type, arena: Allocator, arguments: []const u8) error{OutOfMemory}!union(enum) { ok: Args, invalid: tools.Result } {
    const args = std.json.parseFromSliceLeaky(Args, arena, arguments, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return .{ .invalid = try tools.failure(arena, "invalid arguments: {t}", .{err}) },
    };
    return .{ .ok = args };
}

fn summarize(arena: Allocator, text: []const u8, skip_comments: bool) error{OutOfMemory}![]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or (skip_comments and line[0] == '#')) continue;
        var more = false;
        while (lines.next()) |rest| {
            if (std.mem.trim(u8, rest, " \t\r").len > 0) {
                more = true;
                break;
            }
        }
        var end = @min(line.len, 512);
        while (end > 0 and end < line.len and line[end] & 0xC0 == 0x80) end -= 1;
        if (!more and end == line.len) return line;
        return std.mem.concat(arena, u8, &.{ line[0..end], " …" });
    }
    return "";
}

const ExecuteArgs = struct { script: []const u8, timeout: ?u31 = null, mmd: ?[]const u8 = null };

fn execute(context: Context, arena: Allocator, io: Io, args: ExecuteArgs) !tools.Result {
    // The native functions call this binary back, so a script runs the same
    // read, write and edit the direct tools used to — exact-once edits and
    // all. So does m.agent, which is the whole harness again rather than a
    // second loop to keep in step with the first.
    const exe = try std.process.executablePathAlloc(io, arena);
    return executeWith(context, arena, io, exe, args.script, args.timeout);
}

fn executeWith(context: Context, arena: Allocator, io: Io, exe: []const u8, script: []const u8, timeout: ?u31) !tools.Result {
    const helper = switch (context.harness) {
        .edit => "m.replace() { \"$__mcode_exe\" --mcode-tool replace \"$@\"; }\n",
        .verify => check_body,
        else => "",
    };
    const prelude = try std.mem.concat(arena, u8, &.{ try header(arena, context, exe), prelude_body, helper });
    // Headless output keeps its old contract entirely. The TUI consumes
    // child reports, while a child forwards reports from its own script.
    return tools.shell(arena, io, prelude, script, timeout, context.depth == 0, if (context.output) |out| if (out.mode == .tty or out.mode == .agent) .{
        .progress = .{ .ctx = out, .line = Output.childProgress },
        .output = if (out.composer != null) out else null,
    } else null else null);
}

/// Everything the prelude can't know on its own, as shell words. A catalog
/// provider keeps its id and resolved base; a custom endpoint has no id
/// worth passing, so it travels as a base and a protocol instead.
fn header(arena: Allocator, context: Context, exe: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "readonly __mcode_exe=");
    try appendQuoted(arena, &out, exe);
    if (context.trace_run) |run_id| {
        try out.appendSlice(arena, "\nreadonly MCODE_TRACE_RUN=");
        try appendQuoted(arena, &out, run_id);
        try out.appendSlice(arena, "\nreadonly MCODE_TRACE_PARENT=");
        try appendQuoted(arena, &out, context.trace_parent.?);
        try out.appendSlice(arena, "\nexport MCODE_TRACE_RUN MCODE_TRACE_PARENT");
    }
    // Always write the parent's answer, including 0, so a stale inherited
    // value can't suppress usage on an endpoint that accepts the field.
    try out.print(arena, "\nreadonly MCODE_STREAM_OPTIONS_REJECTED={d}\nexport MCODE_STREAM_OPTIONS_REJECTED", .{@intFromBool(context.stream_options_rejected)});
    try out.print(arena, "\nreadonly __mcode_limit={d}\nreadonly __mcode_depth={d}\nreadonly __mcode_max_depth={d}\nreadonly -a __mcode_agent_args=(", .{ tools.max_bytes, context.depth, max_depth });
    if (std.mem.eql(u8, context.id, "custom")) {
        try appendArgs(arena, &out, &.{ "--base-url", context.base_url, "--protocol", @tagName(context.protocol) });
    } else {
        try appendArgs(arena, &out, &.{ "--provider", context.id });
        if (context.base_url.len > 0) try appendArgs(arena, &out, &.{ "--base-url", context.base_url });
    }
    try appendArgs(arena, &out, &.{ "--model", context.model });
    try out.appendSlice(arena, ")\n");
    return out.items;
}

fn appendArgs(arena: Allocator, out: *std.ArrayList(u8), args: []const []const u8) !void {
    for (args) |arg| {
        if (out.items[out.items.len - 1] != '(') try out.append(arena, ' ');
        try appendQuoted(arena, out, arg);
    }
}

fn appendQuoted(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    try out.append(arena, '\'');
    for (text) |c| {
        if (c == '\'') try out.appendSlice(arena, "'\\''") else try out.append(arena, c);
    }
    try out.append(arena, '\'');
}

/// Fail-fast is the ordering rule, and it costs no syntax: statements run in
/// order, a `m.parallel` block is a join, and a failure anywhere ends the
/// script before dependent work can see half a result. Guessing which shell
/// commands are independent would be wrong often enough to matter — `git
/// add` beside `git commit`, two edits to one file — so the model declares
/// independence and the runner only has to honor it. A job's capture goes
/// through `tail` on its way to disk, with one byte of headroom so truncation
/// can say so; the script-wide tail in tools.zig is a second bound, not the
/// one keeping a verbose build off the disk.
///
/// An ERR trap does the failing instead of `set -e`, because pipefail turns
/// the ordinary end of `find . | head` into exit 141: `head` got its prefix
/// and closed the pipe, which is the requested result, not half of one. The
/// trap keeps `set -e`'s exemptions for conditions and `||`, inherits into
/// functions and subshells through `-E`, and still stops on the real error
/// in a pipeline. It also lets statements after the pipeline run, which a
/// 141 exemption in the join alone couldn't do. The EXIT trap covers a job
/// or script whose last statement is that pipeline, where 141 would
/// otherwise remain the result even though execution rightly continued.
const prelude_body =
    \\__mcode_fail_fast() { set -Euo pipefail; trap '__mcode_status=$?; (( __mcode_status == 141 )) || exit "$__mcode_status"' ERR; trap '__mcode_status=$?; if (( __mcode_status == 141 )); then exit 0; fi' EXIT; }
    \\__mcode_fail_fast
    \\shopt -s lastpipe
    \\m.read() { "$__mcode_exe" --mcode-tool read "$@"; }
    \\m.write() { "$__mcode_exe" --mcode-tool write "$@"; }
    \\m.edit() { "$__mcode_exe" --mcode-tool edit "$@"; }
    \\m.agent() {
    \\  if (( __mcode_depth >= __mcode_max_depth )); then
    \\    printf 'error: subagents stop at depth %d; do this work here or return it to your parent\n' "$__mcode_max_depth" >&2
    \\    return 1
    \\  fi
    \\  local err status=0
    \\  err=$(mktemp) || return 1
    \\  if (( $# )); then
    \\    MCODE_AGENT_DEPTH=$((__mcode_depth + 1)) "$__mcode_exe" --mcode-agent "${__mcode_agent_args[@]}" -p -- "$*" 2>"$err" || status=$?
    \\  else
    \\    MCODE_AGENT_DEPTH=$((__mcode_depth + 1)) "$__mcode_exe" --mcode-agent "${__mcode_agent_args[@]}" -p 2>"$err" || status=$?
    \\  fi
    \\  if (( status != 0 )); then tail -c 8192 "$err" >&2; fi
    \\  rm -f "$err"
    \\  return "$status"
    \\}
    \\m.parallel() {
    \\  local -a jobs=() pids=() codes=()
    \\  local job= line dir i size status=0
    \\  while IFS= read -r line || [[ -n $line ]]; do
    \\    if [[ $line == --- ]]; then jobs+=("$job"); job=
    \\    else job+="$line"$'\n'
    \\    fi
    \\  done
    \\  jobs+=("$job")
    \\  dir=$(mktemp -d) || return 1
    \\  for i in "${!jobs[@]}"; do
    \\    ( __mcode_fail_fast; eval "${jobs[i]}" ) </dev/null 2>&1 | tail -c "$((__mcode_limit + 1))" >"$dir/$i" &
    \\    pids[i]=$!
    \\  done
    \\  for i in "${!jobs[@]}"; do
    \\    if wait "${pids[i]}"; then codes[i]=0; else codes[i]=$?; status=1; fi
    \\  done
    \\  for i in "${!jobs[@]}"; do
    \\    size=$(stat -c %s "$dir/$i")
    \\    if (( size > __mcode_limit )); then
    \\      printf '[job %d output truncated; showing its last %d bytes]\n' "$((i + 1))" "$__mcode_limit"
    \\      tail -c "$__mcode_limit" "$dir/$i"
    \\    else cat "$dir/$i"
    \\    fi
    \\    if [[ -s $dir/$i && -n $(tail -c 1 "$dir/$i") ]]; then echo; fi
    \\    if (( codes[i] != 0 )); then printf '[job %d failed: exit %d]\n' "$((i + 1))" "${codes[i]}" >&2; fi
    \\  done
    \\  # The transcript keeps only a failure's tail, and an early job's marker
    \\  # can sit thousands of useful lines above it. Repeat the verdict last.
    \\  if (( status != 0 )); then
    \\    local summary=
    \\    for i in "${!jobs[@]}"; do
    \\      if (( codes[i] != 0 )); then summary+=" job $((i + 1)) exit ${codes[i]},"; fi
    \\    done
    \\    printf '[m.parallel failed:%s]\n' "${summary%,}" >&2
    \\  fi
    \\  rm -rf "$dir"
    \\  return "$status"
    \\}
    \\m.guide() {
    \\  if (( BASH_SUBSHELL != 0 )); then printf 'error: m.guide only works at the top level of a script\n' >&2; return 2; fi
    \\  if (( $# )); then printf '[guide: %s]\n' "$*"; else printf '[guide]\n'; fi
    \\  cat
    \\  exit 0
    \\}
    \\
;

const check_body =
    \\readonly __mcode_project=$PWD
    \\m.check() (
    \\  if (( $# )); then printf 'error: usage: m.check\n' >&2; exit 1; fi
    \\  cd "$__mcode_project" || exit 1
    \\  if [[ -f build.zig ]]; then printf '$ zig build test\n'; zig build test
    \\  elif [[ -f Cargo.toml ]]; then printf '$ cargo test\n'; cargo test
    \\  elif [[ -f go.mod ]]; then printf '$ go test ./...\n'; go test ./...
    \\  elif compgen -G 'tests/test_*.py' >/dev/null || compgen -G 'tests/*_test.py' >/dev/null; then printf '$ python3 -m unittest discover -s tests -v\n'; python3 -m unittest discover -s tests -v
    \\  elif compgen -G 'test_*.py' >/dev/null || compgen -G '*_test.py' >/dev/null; then printf '$ python3 -m unittest discover -v\n'; python3 -m unittest discover -v
    \\  else printf 'error: m.check found no conventional test suite here; run the project command directly\n' >&2; exit 1
    \\  fi
    \\)
    \\
;

/// The other end of `m.read` and friends, reached through a hidden argument
/// rather than auth or a model, so a script's functions stay cheap.
pub fn worker(arena: Allocator, io: Io, out: *Io.Writer, err: *Io.Writer, args: []const []const u8, harness: Harness) !u8 {
    if (args.len == 0) {
        try err.writeAll("error: --mcode-tool needs a tool name\n");
        try err.flush();
        return 1;
    }
    var content: []const u8 = "";
    if ((std.mem.eql(u8, args[0], "write") or std.mem.eql(u8, args[0], "replace")) and args.len == 2) {
        var buf: [4096]u8 = undefined;
        var stdin = Io.File.stdin().readerStreaming(io, &buf);
        content = stdin.interface.allocRemaining(arena, .limited(16 * 1024 * 1024)) catch |e| {
            try err.print("error: reading file content: {t}\n", .{e});
            try err.flush();
            return 1;
        };
    }
    const result = if (std.mem.eql(u8, args[0], "replace"))
        try replace(arena, io, args[1..], content, harness)
    else
        try tools.runNative(arena, io, args[0], args[1..], content, harness == .b);
    // Failures go to stderr, where a command substitution won't swallow them.
    const w = if (result.ok) out else err;
    try w.writeAll(result.text);
    // A file comes back exactly as it is; messages get their own line.
    if (result.text.len > 0 and result.text[result.text.len - 1] != '\n' and
        (!result.ok or !std.mem.eql(u8, args[0], "read"))) try w.writeByte('\n');
    try w.flush();
    return if (result.ok) 0 else 1;
}

fn replace(arena: Allocator, io: Io, args: []const []const u8, content: []const u8, harness: Harness) error{OutOfMemory}!tools.Result {
    if (harness != .edit)
        return tools.failure(arena, "m.replace is only available in the edit experiment", .{});
    if (args.len != 1)
        return tools.failure(arena, "usage: m.replace PATH <<'EDIT' … === mcode new === … EDIT", .{});
    const marker = "\n=== mcode new ===\n";
    const at = std.mem.find(u8, content, marker) orelse
        return tools.failure(arena, "m.replace needs a line containing only === mcode new === between the old and new text", .{});
    var new = content[at + marker.len ..];
    if (std.mem.endsWith(u8, new, "\n")) new = new[0 .. new.len - 1];
    return tools.runNative(arena, io, "edit", &.{ args[0], content[0..at], new }, "", false);
}

const SearchArgs = struct { query: []const u8 };

/// Hybrid without an embedding model, which a std-only binary isn't going to
/// grow: exact and prefix matches over names, usage and descriptions carry
/// the lexical half, and each entry's concept words carry the meaning half,
/// so "fix a typo" still finds `edit`. A handful of entries make a scan the
/// whole index.
fn search(_: Context, arena: Allocator, _: Io, args: SearchArgs) !tools.Result {
    const query = try std.ascii.allocLowerString(arena, args.query);
    var scores: [catalog.len]usize = @splat(0);
    var tokens = std.mem.tokenizeAny(u8, query, delimiters);
    while (tokens.next()) |token| {
        if (token.len < 2 or isStopword(token)) continue;
        for (catalog, 0..) |entry, i| scores[i] += scoreToken(token, entry);
    }

    var best: usize = 0;
    for (scores) |score| best = @max(best, score);
    if (best == 0) return .{ .ok = true, .text = try std.fmt.allocPrint(arena, "nothing in the script catalog matches \"{s}\". It covers files, ordinary Bash, subagents, running jobs in parallel and stopping for a decision; anything else is a command you run directly in execute.", .{args.query}) };

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "Use these inside an execute script:\n");
    var shown: [catalog.len]bool = @splat(false);
    var count: usize = 0;
    while (count < 3) : (count += 1) {
        var pick: ?usize = null;
        for (scores, 0..) |score, i| {
            if (shown[i] or score == 0) continue;
            if (pick == null or score > scores[pick.?]) pick = i;
        }
        const i = pick orelse break;
        if (scores[i] < @max(4, best / 4)) break;
        shown[i] = true;
        const entry = catalog[i];
        try out.print(arena, "\n{s}\n{s}\nExample:\n{s}\n", .{ entry.usage, entry.description, entry.example });
        if (entry.arguments.len > 0) try out.print(arena, "Arguments: {s}\n", .{entry.arguments});
    }
    return .{ .ok = true, .text = out.items };
}

const delimiters = " \t\r\n.,;:!?()[]{}<>\"'`/\\|@#$%^&*+=~_-";

fn isStopword(token: []const u8) bool {
    const words = [_][]const u8{
        "a",    "an",   "the",   "to",    "of",  "in",    "on",     "for",
        "and",  "or",   "with",  "at",    "is",  "it",    "this",   "that",
        "i",    "me",   "my",    "how",   "do",  "does",  "can",    "need",
        "want", "some", "thing", "way",   "use", "using", "should", "would",
        "what", "when", "where", "which", "get", "into",  "from",   "be",
    };
    for (words) |word| if (std.mem.eql(u8, token, word)) return true;
    return false;
}

fn scoreToken(token: []const u8, entry: Entry) usize {
    if (std.ascii.eqlIgnoreCase(token, entry.name)) return 100;
    var score: usize = 0;
    if (std.ascii.eqlIgnoreCase(stem(token), stem(entry.name))) {
        score += 60;
    } else if (token.len >= 3 and std.ascii.startsWithIgnoreCase(entry.name, token)) score += 30;
    score += fieldScore(token, entry.concepts, 12);
    score += fieldScore(token, entry.usage, 6);
    score += fieldScore(token, entry.description, 4);
    score += fieldScore(token, entry.example, 2);
    return score;
}

/// Best match in one field, so repeating a word can't outvote a name.
fn fieldScore(token: []const u8, text: []const u8, weight: usize) usize {
    var best: usize = 0;
    var words = std.mem.tokenizeAny(u8, text, delimiters);
    while (words.next()) |word| {
        if (std.ascii.eqlIgnoreCase(stem(token), stem(word))) return weight;
        if (token.len >= 3 and std.ascii.startsWithIgnoreCase(word, token)) best = weight / 2;
    }
    return best;
}

/// Enough morphology for "editing", "edits" and "edited" to meet.
fn stem(word: []const u8) []const u8 {
    const suffixes = [_][]const u8{ "ing", "ed", "es", "s" };
    for (suffixes) |suffix| {
        if (word.len > suffix.len + 2 and std.ascii.endsWithIgnoreCase(word, suffix))
            return word[0 .. word.len - suffix.len];
    }
    return word;
}

const testing = std.testing;

const TestArena = struct {
    arena: std.heap.ArenaAllocator,
    fn init() TestArena {
        return .{ .arena = .init(testing.allocator) };
    }
    fn allocator(t: *TestArena) Allocator {
        return t.arena.allocator();
    }
};

test "the model sees execute and search, in every protocol's shape" {
    inline for (.{ .chat, .anthropic, .responses }) |protocol| {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, schemas(protocol), .{});
        defer parsed.deinit();
        try testing.expectEqual(2, parsed.value.array.items.len);
        try testing.expect(std.mem.find(u8, schemas(protocol), "\"mmd\"") != null);
        // Names only: descriptions are free to mention the script functions.
        for (parsed.value.array.items, [_][]const u8{ "execute", "search" }) |tool, name| {
            const object = if (tool.object.get("function")) |f| f.object else tool.object;
            try testing.expectEqualStrings(name, object.get("name").?.string);
        }
    }
    // The signatures come instead, in the prompt.
    for (catalog) |entry| try testing.expect(std.mem.find(u8, prompt, entry.usage) != null);
    for (catalog) |entry| {
        try testing.expect(std.mem.find(u8, decision_prompt, entry.usage) != null);
        try testing.expect(std.mem.find(u8, decision_prompt, entry.contract) != null);
    }
    try testing.expect(std.mem.find(u8, decision_prompt, "next decision") != null);
    try testing.expect(std.mem.find(u8, prompt, "next decision") == null);
    for ([_][]const u8{ prompt, decision_prompt }) |text| {
        try testing.expect(std.mem.find(u8, text, "execute's optional mmd") != null);
        try testing.expect(std.mem.find(u8, text, "Discovery probes can legitimately miss") != null);
    }
}

test "search ranks an exact name, a paraphrase, and nothing at all" {
    var t: TestArena = .init();
    defer t.arena.deinit();
    const a = t.allocator();

    const exact = try search(.{}, a, testing.io, .{ .query = "edit" });
    try testing.expect(std.mem.find(u8, exact.text, "m.edit PATH OLD NEW") != null);
    try testing.expect(std.mem.find(u8, exact.text, "m.read") == null);
    // The schema the prompt doesn't carry arrives here.
    try testing.expect(std.mem.find(u8, exact.text, "\"required\":[\"path\",\"old\",\"new\"]") != null);

    const vague = try search(.{}, a, testing.io, .{ .query = "fix a typo in a sentence" });
    const edit_at = std.mem.find(u8, vague.text, "m.edit PATH") orelse return error.NoEdit;
    if (std.mem.find(u8, vague.text, "m.parallel")) |other| try testing.expect(edit_at < other);

    const together = try search(.{}, a, testing.io, .{ .query = "run several independent jobs at the same time" });
    const parallel_at = std.mem.find(u8, together.text, "m.parallel <<") orelse return error.NoParallel;
    if (std.mem.find(u8, together.text, "m.read PATH")) |other| try testing.expect(parallel_at < other);

    const delegate = try search(.{}, a, testing.io, .{ .query = "delegate a separate investigation to another agent" });
    try testing.expect(std.mem.find(u8, delegate.text, "m.agent <<'TASK'") != null);

    const unrelated = try search(.{}, a, testing.io, .{ .query = "weather in Tokyo tomorrow" });
    try testing.expect(unrelated.ok);
    try testing.expect(std.mem.startsWith(u8, unrelated.text, "nothing in the script catalog"));
}

test "parallel jobs overlap, and their output keeps the written order" {
    var t: TestArena = .init();
    defer t.arena.deinit();
    const start = Io.Clock.awake.now(testing.io).nanoseconds;
    const r = try executeWith(.{}, t.allocator(), testing.io, "/bin/false",
        \\m.parallel <<'JOBS'
        \\sleep 0.4; echo first
        \\---
        \\sleep 0.4; echo second
        \\---
        \\sleep 0.4; echo third
        \\JOBS
        \\echo after
    , null);
    const elapsed_ms = @divTrunc(Io.Clock.awake.now(testing.io).nanoseconds - start, std.time.ns_per_ms);
    try testing.expect(r.ok);
    try testing.expectEqualStrings("first\nsecond\nthird\nafter\n", r.text);
    // In sequence these sleeps alone take 1.2s.
    try testing.expect(elapsed_ms < 1000);
}

test "a failed job stops the script before dependent work" {
    var t: TestArena = .init();
    defer t.arena.deinit();
    const r = try executeWith(.{}, t.allocator(), testing.io, "/bin/false",
        \\m.parallel <<'JOBS'
        \\echo boom; exit 3
        \\---
        \\echo other job still finished
        \\JOBS
        \\echo downstream
    , null);
    try testing.expect(!r.ok);
    try testing.expect(std.mem.find(u8, r.text, "boom") != null);
    try testing.expect(std.mem.find(u8, r.text, "other job still finished") != null);
    try testing.expect(std.mem.find(u8, r.text, "[job 1 failed: exit 3]") != null);
    // The verdict also lands last, where the transcript's failure tail can
    // see it even when a later job printed plenty of useful output.
    try testing.expect(std.mem.endsWith(u8, r.text, "[m.parallel failed: job 1 exit 3]\n[exited with code 1]"));
    try testing.expect(std.mem.find(u8, r.text, "downstream") == null);
}

test "head closing a pipe doesn't fail the script or skip what follows" {
    var t: TestArena = .init();
    defer t.arena.deinit();
    const r = try executeWith(.{}, t.allocator(), testing.io, "/bin/false",
        \\m.parallel <<'JOBS'
        \\seq 1 100000 | head -3
        \\---
        \\seq 1 100000 | head -2; echo job-after
        \\JOBS
        \\seq 1 100000 | head -1
    , null);
    try testing.expect(r.ok);
    try testing.expectEqualStrings("1\n2\n3\n1\n2\njob-after\n1\n", r.text);

    // Pipefail still means something: the real error upstream of a
    // successful tail stops the script.
    const failed = try executeWith(.{}, t.allocator(), testing.io, "/bin/false", "false | tail -1; echo should-not-run", null);
    try testing.expect(!failed.ok);
    try testing.expect(std.mem.find(u8, failed.text, "should-not-run") == null);
}

test "a verbose parallel job keeps only a bounded tail" {
    var t: TestArena = .init();
    defer t.arena.deinit();
    const r = try executeWith(.{}, t.allocator(), testing.io, "/bin/false",
        \\m.parallel <<'JOBS'
        \\printf START; head -c 1000000 /dev/zero | tr '\0' x; printf '\nEND\n'
        \\JOBS
    , null);
    try testing.expect(r.ok);
    try testing.expect(r.text.len <= tools.max_bytes + 100);
    try testing.expect(std.mem.find(u8, r.text, "START") == null);
    try testing.expect(std.mem.endsWith(u8, r.text, "\nEND\n"));
    try testing.expect(std.mem.find(u8, r.text, "truncated") != null or
        std.mem.find(u8, r.text, "showing the last") != null);
}

test "guide returns the evidence that decides the next step, and no more" {
    var t: TestArena = .init();
    defer t.arena.deinit();
    const r = try executeWith(.{}, t.allocator(), testing.io, "/bin/false",
        \\noise=$(printf 'chatter\nmore chatter\n')
        \\out=$(echo 'test failed: expected 4, got 5'; exit 1) || m.guide 'tests failed' <<<"$out"
        \\echo downstream $noise
    , null);
    try testing.expect(r.ok);
    try testing.expectEqualStrings("[guide: tests failed]\ntest failed: expected 4, got 5\n", r.text);
}

test "a subagent inherits the provider, and depth is a hard stop" {
    var t: TestArena = .init();
    defer t.arena.deinit();
    const a = t.allocator();
    const custom = try header(a, .{ .protocol = .responses, .base_url = "http://x/v1", .model = "m'1", .depth = 1 }, "/bin/mcode");
    try testing.expect(std.mem.find(u8, custom, "__mcode_depth=1") != null);
    try testing.expect(std.mem.find(u8, custom, "('--base-url' 'http://x/v1' '--protocol' 'responses' '--model' 'm'\\''1')") != null);
    const catalog_header = try header(a, .{ .id = "groq", .base_url = "https://api.groq.com/openai/v1", .model = "gpt" }, "/bin/mcode");
    try testing.expect(std.mem.find(u8, catalog_header, "('--provider' 'groq' '--base-url' 'https://api.groq.com/openai/v1' '--model' 'gpt')") != null);

    const r = try executeWith(.{ .depth = max_depth }, a, testing.io, "/bin/false",
        \\m.agent <<'TASK'
        \\go deeper
        \\TASK
    , null);
    try testing.expect(!r.ok);
    try testing.expect(std.mem.find(u8, r.text, "subagents stop at depth 2") != null);
}

test "a script can't recurse into the model-visible tools" {
    var t: TestArena = .init();
    defer t.arena.deinit();
    for ([_][]const u8{ "execute", "search", "bash", "nope" }) |name| {
        const r = try tools.runNative(t.allocator(), testing.io, name, &.{}, "", false);
        try testing.expect(!r.ok);
    }
    const usage = try tools.runNative(t.allocator(), testing.io, "edit", &.{"only-a-path"}, "", false);
    try testing.expectEqualStrings("error: usage: m.edit PATH OLD NEW", usage.text);
}

test "a decoded call displays its command or query, never raw JSON" {
    var t: TestArena = .init();
    defer t.arena.deinit();
    const a = t.allocator();

    const call = try parse(a, "execute", "{\"script\":\"# inspect\\n\\nls \\\"a b\\\" && grep -rn ctrl src\\nzig build test\",\"timeout\":30,\"mmd\":\"flowchart LR\\n A --> B\"}");
    try testing.expectEqualStrings("ls \"a b\" && grep -rn ctrl src …", try call.display(a));
    try testing.expectEqualStrings("flowchart LR\n A --> B", call.diagram());
    const query = try parse(a, "search", "{\"query\":\"edit a file\"}");
    try testing.expectEqualStrings("edit a file", try query.display(a));

    // Malformed and unknown calls still produce the result the model and
    // trace recorder need, even though they have nothing worth displaying.
    for ([_][]const u8{ "execute", "nope" }) |name| {
        const invalid = try parse(a, name, "not json");
        try testing.expectEqualStrings("", try invalid.display(a));
        try testing.expect(!(try invalid.run(.{}, a, testing.io)).ok);
    }
}
