//! One-shot bounded pre-edit context bundle for `m.context [--blame] PATH [SYMBOL]`.
//!
//! Combines risk/test classification, recent Git history (and optional bounded
//! blame around a symbol), AST/outline highlights, cross-file callers, and
//! related test discovery into a single compact response so edits start with
//! the facts that matter without spending multiple discovery turns.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const tools = @import("tools.zig");
const inspect = @import("inspect.zig");
const context_tools = @import("context_tools.zig");
const attempts = @import("attempts.zig");
const stakes = @import("../core/stakes.zig");
const optional_tool = @import("../core/optional_tool.zig");

const Str = []const u8;

const max_file_bytes = 2 * 1024 * 1024;
const max_test_file_bytes = 256 * 1024;
const max_files_scanned = 2500;
const max_test_files_read = 256;
const max_walk_depth = 16;

const max_history_lines = 5;
const max_history_bytes = 1024;
const max_blame_radius = 3;
const max_blame_bytes = 1024;
const max_symbol_lines = 16;
const max_symbol_bytes = 2500;
const max_outline_items = 25;
const max_outline_bytes = 2000;
const max_caller_lines = 20;
const max_caller_per_file = 4;
const max_callers_bytes = 2400;
const max_test_lines = 12;
const max_tests_bytes = 1200;
const max_line_len = 160;
const max_total_bytes = 12 * 1024;

const usage = "usage: m.context [--blame] PATH [SYMBOL]";

const Options = struct {
    blame: bool = false,
    path: Str,
    symbol: ?Str = null,
};

const ValidatedPath = struct {
    rel: Str,
    size: u64,
};

pub fn run(arena: Allocator, io: Io, env: *const std.process.Environ.Map, args: []const Str) error{OutOfMemory}!tools.Result {
    return tools.asResult(arena, runImpl(arena, io, env, args));
}

fn runImpl(arena: Allocator, io: Io, env: *const std.process.Environ.Map, args: []const Str) !tools.Result {
    const opts = switch (parseArgs(arena, args)) {
        .ok => |o| o,
        .err => |msg| return .{ .ok = false, .text = msg },
    };
    const file = switch (try validateFile(arena, io, opts.path)) {
        .ok => |f| f,
        .err => |msg| return .{ .ok = false, .text = msg },
    };
    return buildBundle(arena, io, env, ".", file, opts);
}

const ParseResult = union(enum) {
    ok: Options,
    err: Str,
};

fn parseArgs(arena: Allocator, args: []const Str) ParseResult {
    var blame = false;
    var positional: [2]Str = undefined;
    var count: usize = 0;
    var only_pos = false;
    for (args) |arg| {
        if (!only_pos and std.mem.eql(u8, arg, "--")) {
            only_pos = true;
            continue;
        }
        if (!only_pos and std.mem.eql(u8, arg, "--blame")) {
            blame = true;
            continue;
        }
        if (!only_pos and std.mem.startsWith(u8, arg, "-")) {
            return .{ .err = std.fmt.allocPrint(arena, "unknown option \"{s}\"; {s}", .{ arg, usage }) catch usage };
        }
        if (count >= positional.len) return .{ .err = usage };
        positional[count] = arg;
        count += 1;
    }
    if (count == 0) return .{ .err = usage };
    const path = positional[0];
    if (path.len == 0 or path.len > 512 or hasControl(path)) {
        return .{ .err = "m.context: invalid path" };
    }
    const symbol: ?Str = if (count == 2) blk: {
        const sym = positional[1];
        if (sym.len == 0 or sym.len > 256 or hasControl(sym)) {
            return .{ .err = "m.context: invalid symbol" };
        }
        break :blk sym;
    } else null;
    return .{ .ok = .{ .blame = blame, .path = path, .symbol = symbol } };
}

fn hasControl(s: Str) bool {
    for (s) |c| {
        if (c == 0 or c == '\n' or c == '\r' or c == '\t') return true;
    }
    return false;
}

const ValidateResult = union(enum) {
    ok: ValidatedPath,
    err: Str,
};

fn validateFile(arena: Allocator, io: Io, raw_path: Str) !ValidateResult {
    const stat = Io.Dir.cwd().statFile(io, raw_path, .{ .follow_symlinks = false }) catch |err| {
        return .{ .err = try std.fmt.allocPrint(arena, "m.context: cannot access \"{s}\": {t}", .{ raw_path, err }) };
    };
    if (stat.kind != .file) {
        return .{ .err = try std.fmt.allocPrint(arena, "m.context: not a regular file: \"{s}\"", .{raw_path}) };
    }
    const real_root = Io.Dir.cwd().realPathFileAlloc(io, ".", arena) catch |err| {
        return .{ .err = try std.fmt.allocPrint(arena, "m.context: cannot resolve project root: {t}", .{err}) };
    };
    const real_path = Io.Dir.cwd().realPathFileAlloc(io, raw_path, arena) catch |err| {
        return .{ .err = try std.fmt.allocPrint(arena, "m.context: cannot resolve \"{s}\": {t}", .{ raw_path, err }) };
    };
    const rel = isWithinRoot(real_root, real_path) orelse {
        return .{ .err = try std.fmt.allocPrint(arena, "m.context: path is outside the project: \"{s}\"", .{raw_path}) };
    };
    if (hasControl(rel)) {
        return .{ .err = "m.context: invalid characters in resolved path" };
    }
    return .{ .ok = .{ .rel = rel, .size = stat.size } };
}

/// Returns `path` relative to `root`, or null if `path` is equal to `root` or
/// outside it (guarding against sibling-prefix collisions such as /app vs /app2).
fn isWithinRoot(root_raw: Str, path: Str) ?Str {
    const root = if (root_raw.len > 1) std.mem.trimEnd(u8, root_raw, "/\\") else root_raw;
    if (root.len == 0 or path.len == 0) return null;
    if (comptime !@import("platform").is_windows) {
        if (path[0] != '/') return null;
    }
    if (std.mem.eql(u8, root, "/")) {
        const rest = std.mem.trimStart(u8, path, "/");
        return if (rest.len > 0) rest else null;
    }
    if (path.len <= root.len or !std.mem.startsWith(u8, path, root)) return null;
    if (path[root.len] != '/' and path[root.len] != '\\') return null;
    const rest = std.mem.trimStart(u8, path[root.len + 1 ..], "/");
    return if (rest.len > 0) rest else null;
}

fn buildBundle(
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    search_root: Str,
    file: ValidatedPath,
    opts: Options,
) !tools.Result {
    const raw_text: ?Str = if (file.size <= max_file_bytes)
        Io.Dir.cwd().readFileAlloc(io, file.rel, arena, .limited(max_file_bytes)) catch null
    else
        null;
    const binary = if (raw_text) |txt| looksBinary(txt) else false;
    const line_count: ?usize = if (raw_text) |txt| if (!binary) countLines(txt) else null else null;
    const risky = stakes.isRisky(file.rel);
    const is_test = try attempts.isTestPath(arena, file.rel);
    const is_zig = std.ascii.endsWithIgnoreCase(file.rel, ".zig");

    var out: std.ArrayList(u8) = .empty;
    if (opts.symbol) |sym| {
        try out.print(arena, "=== {s} :: {s} ===\n", .{ file.rel, sym });
    } else {
        try out.print(arena, "=== {s} ===\n", .{file.rel});
    }

    // [risk]
    try out.appendSlice(arena, "[risk]\n");
    if (line_count) |n| {
        try out.print(arena, "lines: {d} | size: {d} B | risky: {s} | test: {s}\n", .{
            n,
            file.size,
            if (risky) "yes" else "no",
            if (is_test) "yes" else "no",
        });
    } else if (binary) {
        try out.print(arena, "size: {d} B | binary: yes | risky: {s} | test: {s}\n", .{
            file.size,
            if (risky) "yes" else "no",
            if (is_test) "yes" else "no",
        });
    } else {
        try out.print(arena, "lines: (>2 MiB) | size: {d} B | risky: {s} | test: {s}\n", .{
            file.size,
            if (risky) "yes" else "no",
            if (is_test) "yes" else "no",
        });
    }

    var blame_line: ?usize = null;
    var symbol_section: std.ArrayList(u8) = .empty;
    if (opts.symbol) |sym| {
        if (binary) {
            try symbol_section.appendSlice(arena, "(binary file)\n");
        } else if (is_zig) {
            const res = try inspect.run(arena, io, &.{ sym, file.rel });
            blame_line = parseInspectAnchorLine(res.text, file.rel);
            try appendCappedText(&symbol_section, arena, res.text, max_symbol_bytes);
        } else if (raw_text) |txt| {
            blame_line = try collectNonZigSymbol(&symbol_section, arena, file.rel, txt, sym);
        } else {
            try symbol_section.appendSlice(arena, "(file too large to scan declarations)\n");
        }
    }

    // [history]
    try out.appendSlice(arena, "[history]\n");
    const git_env = safeGitEnv(arena, env) catch null;
    if (git_env) |*ge| {
        if (gitRun(arena, io, ge, &.{ "log", "-n", "5", "--oneline", "--", file.rel }, 8192)) |log_out| {
            const trimmed = std.mem.trim(u8, log_out, " \t\r\n");
            if (trimmed.len == 0) {
                try out.appendSlice(arena, "(no commits)\n");
            } else {
                var written: usize = 0;
                const history_start = out.items.len;
                var lines = std.mem.splitScalar(u8, trimmed, '\n');
                while (lines.next()) |line| {
                    if (written >= max_history_lines) break;
                    if (!try appendLineCapped(&out, arena, line, history_start, max_history_bytes)) break;
                    written += 1;
                }
            }
        } else {
            try out.appendSlice(arena, "(git history unavailable)\n");
        }

        if (opts.blame and !binary) if (opts.symbol != null) if (blame_line) |line_no| {
            const max_line = line_count orelse line_no;
            const lo = @max(@as(usize, 1), line_no -| max_blame_radius);
            const hi = @min(@max(max_line, lo), line_no + max_blame_radius);
            const range = try std.fmt.allocPrint(arena, "{d},{d}", .{ lo, hi });
            if (gitRun(arena, io, ge, &.{ "blame", "-L", range, "--date=short", "--", file.rel }, 8192)) |blame_out| {
                const btrim = std.mem.trim(u8, blame_out, "\r\n");
                if (btrim.len > 0) {
                    try out.print(arena, "blame L{d}-{d}:\n", .{ lo, hi });
                    var bwritten: usize = 0;
                    const blame_start = out.items.len;
                    var blines = std.mem.splitScalar(u8, btrim, '\n');
                    while (blines.next()) |line| {
                        if (bwritten >= max_blame_radius * 2 + 1) break;
                        const clean = std.mem.trimEnd(u8, line, "\r");
                        if (!try appendLineCapped(&out, arena, clean, blame_start, max_blame_bytes)) break;
                        bwritten += 1;
                    }
                }
            }
        };
    } else {
        try out.appendSlice(arena, "(git history unavailable)\n");
    }

    // [symbol] + [callers], or [outline]
    if (opts.symbol) |sym| {
        if (out.items.len < max_total_bytes) {
            try out.appendSlice(arena, "[symbol]\n");
            try appendCappedText(&out, arena, symbol_section.items, @min(max_symbol_bytes, max_total_bytes - out.items.len));
        }
        if (out.items.len < max_total_bytes) {
            try out.appendSlice(arena, "[callers]\n");
            const grep_res = try context_tools.runGrep(arena, io, &.{ sym, search_root });
            try formatCallers(&out, arena, grep_res.text, file.rel, sym, @min(max_callers_bytes, max_total_bytes - out.items.len));
        }
    } else if (!binary and out.items.len < max_total_bytes) {
        try out.appendSlice(arena, "[outline]\n");
        const outline = try context_tools.runRead(arena, io, &.{ "--outline", file.rel });
        try formatOutline(&out, arena, outline.text, @min(max_outline_bytes, max_total_bytes - out.items.len));
    }

    // [tests]
    if (out.items.len < max_total_bytes) {
        try out.appendSlice(arena, "[tests]\n");
        const inline_tests: usize = if (is_zig and !binary)
            if (raw_text) |txt| countInlineZigTests(txt) else 0
        else
            0;
        if (inline_tests > 0) {
            try out.print(arena, "inline: {d} test block(s) in {s}\n", .{ inline_tests, file.rel });
        }
        const related = try collectRelatedTests(arena, io, search_root, file.rel, opts.symbol);
        if (related.len == 0) {
            if (inline_tests == 0) try out.appendSlice(arena, "(no related test files found)\n");
        } else {
            var written: usize = 0;
            const tests_start = out.items.len;
            const tests_cap = @min(max_tests_bytes, max_total_bytes - out.items.len);
            for (related) |item| {
                if (written >= max_test_lines or out.items.len - tests_start >= tests_cap) {
                    try out.print(arena, "... (+{d} more related tests)\n", .{related.len - written});
                    break;
                }
                try out.print(arena, "{s} ({s})\n", .{ item.path, item.reason });
                written += 1;
            }
        }
    }

    return .{ .ok = true, .text = out.items };
}

fn safeGitEnv(arena: Allocator, env: *const std.process.Environ.Map) !std.process.Environ.Map {
    var git_env = try env.clone(arena);
    for ([_][2]Str{
        .{ "LC_ALL", "C" },
        .{ "GIT_OPTIONAL_LOCKS", "0" },
        .{ "GIT_TERMINAL_PROMPT", "0" },
        .{ "GIT_NO_LAZY_FETCH", "1" },
    }) |pair| try git_env.put(pair[0], pair[1]);
    return git_env;
}

fn gitRun(arena: Allocator, io: Io, git_env: *const std.process.Environ.Map, args: []const Str, limit: usize) ?Str {
    const argv = std.mem.concat(arena, Str, &.{ &.{ "git", "--no-optional-locks", "-c", "core.fsmonitor=false" }, args }) catch return null;
    const result = optional_tool.run(arena, io, .{
        .argv = argv,
        .environ_map = git_env,
        .stdout_limit = .limited(limit),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } },
    }) catch return null;
    if (!result.term.success()) return null;
    return result.stdout;
}

fn collectNonZigSymbol(out: *std.ArrayList(u8), arena: Allocator, rel_path: Str, text: Str, symbol: Str) !?usize {
    var decl_line: ?usize = null;
    var first_match: ?usize = null;
    var shown: usize = 0;
    var extra: usize = 0;
    const start_len = out.items.len;
    const check_ident = isIdentifier(symbol);

    var line_no: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        line_no += 1;
        const line = std.mem.trimEnd(u8, raw, "\r");
        const matched = if (check_ident) hasIdent(line, symbol) else std.mem.find(u8, line, symbol) != null;
        if (!matched) continue;
        if (first_match == null) first_match = line_no;
        if (!context_tools.isDeclaration(line)) continue;
        if (decl_line == null) decl_line = line_no;
        if (shown < max_symbol_lines and out.items.len - start_len < max_symbol_bytes) {
            try out.print(arena, "{s}:{d}: {s}\n", .{ rel_path, line_no, clipUtf8(std.mem.trim(u8, line, " \t"), max_line_len) });
            shown += 1;
        } else {
            extra += 1;
        }
    }
    if (shown == 0) {
        if (first_match) |ln| {
            try out.print(arena, "(no declaration; first mention at {s}:{d})\n", .{ rel_path, ln });
        } else {
            try out.print(arena, "(no matches in {s})\n", .{rel_path});
        }
    } else if (extra > 0) {
        try out.print(arena, "... (+{d} more declarations omitted)\n", .{extra});
    }
    return decl_line orelse first_match;
}

/// Picks the best 1-based line number from `inspect.run` output to anchor `--blame`.
fn parseInspectAnchorLine(text: Str, rel_path: Str) ?usize {
    var section: Str = "";
    var best_decl: ?usize = null;
    var best_member: ?usize = null;
    var best_other: ?usize = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len >= 3 and line[0] == '[' and line[line.len - 1] == ']') {
            section = line[1 .. line.len - 1];
            continue;
        }
        const after_path = std.mem.cutPrefix(u8, line, rel_path) orelse continue;
        const after_colon = std.mem.cutPrefix(u8, after_path, ":") orelse continue;
        const end_digits = std.mem.findScalar(u8, after_colon, ':') orelse continue;
        const ln = std.fmt.parseInt(usize, after_colon[0..end_digits], 10) catch continue;
        if (ln == 0) continue;
        if (std.mem.eql(u8, section, "declaration")) {
            if (best_decl == null) best_decl = ln;
        } else if (std.mem.eql(u8, section, "member")) {
            if (best_member == null) best_member = ln;
        } else if (!std.mem.eql(u8, section, "diagnostic")) {
            if (best_other == null) best_other = ln;
        }
    }
    return best_decl orelse best_member orelse best_other;
}

fn formatOutline(out: *std.ArrayList(u8), arena: Allocator, raw: Str, budget: usize) !void {
    const start_len = out.items.len;
    var shown: usize = 0;
    var extra: usize = 0;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (trimmed.len == 0 or std.mem.startsWith(u8, trimmed, "=== ")) continue;
        if (shown < max_outline_items and out.items.len - start_len < budget) {
            try out.print(arena, "{s}\n", .{clipUtf8(trimmed, max_line_len)});
            shown += 1;
        } else {
            extra += 1;
        }
    }
    if (shown == 0) {
        try out.appendSlice(arena, "(no outline entries)\n");
    } else if (extra > 0) {
        try out.print(arena, "... (+{d} more omitted)\n", .{extra});
    }
}

fn formatCallers(
    out: *std.ArrayList(u8),
    arena: Allocator,
    raw_grep: Str,
    rel_path: Str,
    symbol: Str,
    budget: usize,
) !void {
    const trimmed = std.mem.trim(u8, raw_grep, " \t\r\n");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "[no matches]")) {
        try out.appendSlice(arena, "(no cross-file callers found)\n");
        return;
    }

    const start_len = out.items.len;
    const filter_ident = isIdentifier(symbol);
    var shown: usize = 0;
    var omitted: usize = 0;
    var truncated_upstream = false;
    var per_file: std.array_hash_map.String(usize) = .empty;

    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "  ... (+") or std.mem.startsWith(u8, line, "[showing ")) {
            truncated_upstream = true;
            continue;
        }
        const parsed = parseGrepLine(line) orelse continue;
        const norm_path = trimDotSlash(parsed.path);
        if (std.mem.eql(u8, norm_path, rel_path)) continue;
        if (filter_ident and !hasIdent(parsed.snippet, symbol)) continue;

        const slot = try per_file.getOrPut(arena, norm_path);
        if (!slot.found_existing) slot.value_ptr.* = 0;
        if (slot.value_ptr.* >= max_caller_per_file or shown >= max_caller_lines or out.items.len - start_len >= budget) {
            omitted += 1;
            continue;
        }
        slot.value_ptr.* += 1;
        try out.print(arena, "{s}:{s}: {s}\n", .{ norm_path, parsed.line_no, clipUtf8(std.mem.trimStart(u8, parsed.snippet, " \t"), max_line_len) });
        shown += 1;
    }

    if (shown == 0) {
        try out.appendSlice(arena, "(no cross-file callers found)\n");
        return;
    }
    if (omitted > 0 or truncated_upstream) {
        if (omitted > 0 and truncated_upstream) {
            try out.print(arena, "... (+{d} more shown refs omitted; grep hit repo cap)\n", .{omitted});
        } else if (omitted > 0) {
            try out.print(arena, "... (+{d} more omitted)\n", .{omitted});
        } else {
            try out.appendSlice(arena, "... (grep hit repo cap)\n");
        }
    }
}

const GrepLine = struct { path: Str, line_no: Str, snippet: Str };

fn parseGrepLine(line: Str) ?GrepLine {
    const colon1 = std.mem.findScalar(u8, line, ':') orelse return null;
    if (colon1 == 0) return null;
    const rest = line[colon1 + 1 ..];
    const colon2 = std.mem.findScalar(u8, rest, ':') orelse return null;
    if (colon2 == 0) return null;
    const digits = rest[0..colon2];
    for (digits) |c| if (!std.ascii.isDigit(c)) return null;
    const after = std.mem.cutPrefix(u8, rest[colon2 + 1 ..], " ") orelse rest[colon2 + 1 ..];
    return .{ .path = line[0..colon1], .line_no = digits, .snippet = after };
}

const RelatedTest = struct {
    rank: u8,
    path: Str,
    reason: Str,

    fn less(_: void, a: RelatedTest, b: RelatedTest) bool {
        if (a.rank != b.rank) return a.rank < b.rank;
        return std.mem.lessThan(u8, a.path, b.path);
    }
};

fn collectRelatedTests(
    arena: Allocator,
    io: Io,
    search_root: Str,
    rel_path: Str,
    symbol: ?Str,
) ![]const RelatedTest {
    const target_base = std.fs.path.basenamePosix(rel_path);
    const target_stem = fileStem(rel_path);
    const sym_ident = if (symbol) |s| isIdentifier(s) else false;

    var candidates: std.ArrayList(Str) = .empty;
    var scanned: usize = 0;
    try walkFiles(arena, io, search_root, 0, &scanned, &candidates);

    var found: std.ArrayList(RelatedTest) = .empty;
    var reads_used: usize = 0;
    for (candidates.items) |cand| {
        const norm = trimDotSlash(cand);
        if (std.mem.eql(u8, norm, rel_path)) continue;
        if (!(try attempts.isTestPath(arena, norm))) continue;

        const cand_stem = fileStem(norm);
        if (stemMatches(cand_stem, target_stem)) {
            try found.append(arena, .{ .rank = 0, .path = norm, .reason = "stem" });
            continue;
        }
        if (reads_used >= max_test_files_read) continue;
        const stat = Io.Dir.cwd().statFile(io, cand, .{ .follow_symlinks = false }) catch continue;
        if (stat.kind != .file or stat.size > max_test_file_bytes) continue;
        const text = Io.Dir.cwd().readFileAlloc(io, cand, arena, .limited(max_test_file_bytes)) catch continue;
        reads_used += 1;
        if (looksBinary(text)) continue;

        if (std.mem.find(u8, text, target_base) != null) {
            try found.append(arena, .{ .rank = 1, .path = norm, .reason = "mentions file" });
        } else if (symbol) |sym| {
            const hit = if (sym_ident) hasIdent(text, sym) else std.mem.find(u8, text, sym) != null;
            if (hit) {
                try found.append(arena, .{ .rank = 2, .path = norm, .reason = "mentions symbol" });
            } else if (target_stem.len >= 4 and hasIdent(text, target_stem)) {
                try found.append(arena, .{ .rank = 3, .path = norm, .reason = "mentions stem" });
            }
        } else if (target_stem.len >= 4 and hasIdent(text, target_stem)) {
            try found.append(arena, .{ .rank = 3, .path = norm, .reason = "mentions stem" });
        }
    }

    std.mem.sort(RelatedTest, found.items, {}, RelatedTest.less);
    return found.items;
}

fn walkFiles(
    arena: Allocator,
    io: Io,
    path: Str,
    depth: usize,
    scanned: *usize,
    out: *std.ArrayList(Str),
) !void {
    if (depth > max_walk_depth or scanned.* >= max_files_scanned) return;
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (scanned.* >= max_files_scanned) return;
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        const child = if (std.mem.eql(u8, path, "."))
            try arena.dupe(u8, entry.name)
        else
            try std.fmt.allocPrint(arena, "{s}/{s}", .{ std.mem.trimEnd(u8, path, "/"), entry.name });
        switch (entry.kind) {
            .directory => {
                if (isNoiseDir(entry.name)) continue;
                try walkFiles(arena, io, child, depth + 1, scanned, out);
            },
            .file => {
                scanned.* += 1;
                try out.append(arena, child);
            },
            else => {},
        }
    }
}

fn isNoiseDir(name: Str) bool {
    for ([_]Str{
        "node_modules", "zig-cache", "zig-out", "target", "dist", "build",
        "__pycache__",  "venv",      ".venv",   "vendor", ".git", "coverage",
    }) |skip| if (std.mem.eql(u8, name, skip)) return true;
    return false;
}

fn stemMatches(cand_stem: Str, target_stem: Str) bool {
    if (target_stem.len < 2 or cand_stem.len < target_stem.len) return false;
    var pos: usize = 0;
    while (std.ascii.findIgnoreCase(cand_stem[pos..], target_stem)) |rel_at| {
        const at = pos + rel_at;
        const right = at + target_stem.len;
        const left_ok = at == 0 or !std.ascii.isAlphanumeric(cand_stem[at - 1]);
        const right_ok = right == cand_stem.len or !std.ascii.isAlphanumeric(cand_stem[right]);
        if (left_ok and right_ok) return true;
        pos = at + 1;
        if (pos >= cand_stem.len) break;
    }
    return false;
}

fn fileStem(path: Str) Str {
    const base = std.fs.path.basenamePosix(path);
    const dot = std.mem.findScalarLast(u8, base, '.') orelse return base;
    return if (dot == 0) base else base[0..dot];
}

fn trimDotSlash(path: Str) Str {
    return std.mem.cutPrefix(u8, path, "./") orelse path;
}

fn countLines(text: Str) usize {
    if (text.len == 0) return 0;
    const nl = std.mem.countScalar(u8, text, '\n');
    return if (text[text.len - 1] == '\n') nl else nl + 1;
}

fn countInlineZigTests(text: Str) usize {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const trimmed = std.mem.trimStart(u8, raw, " \t");
        if (std.mem.startsWith(u8, trimmed, "test \"") or std.mem.startsWith(u8, trimmed, "test {")) {
            count += 1;
        }
    }
    return count;
}

fn looksBinary(bytes: Str) bool {
    const sample = bytes[0..@min(bytes.len, 4096)];
    return std.mem.findScalar(u8, sample, 0) != null;
}

fn isIdentifier(s: Str) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!isIdentChar(c)) return false;
    return true;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn hasIdent(line: Str, name: Str) bool {
    if (name.len == 0) return false;
    var pos: usize = 0;
    while (std.mem.findPos(u8, line, pos, name)) |at| {
        const left_ok = at == 0 or !isIdentChar(line[at - 1]);
        const right_pos = at + name.len;
        const right_ok = right_pos == line.len or !isIdentChar(line[right_pos]);
        if (left_ok and right_ok) return true;
        pos = at + 1;
    }
    return false;
}

fn clipUtf8(s: Str, limit: usize) Str {
    if (s.len <= limit) return s;
    var end = limit;
    while (end > 0 and s[end] & 0xc0 == 0x80) end -= 1;
    return s[0..end];
}

fn appendLineCapped(out: *std.ArrayList(u8), arena: Allocator, line: Str, section_start: usize, section_limit: usize) !bool {
    const clipped = clipUtf8(std.mem.trimEnd(u8, line, "\r"), max_line_len);
    if (out.items.len - section_start + clipped.len + 1 > section_limit) return false;
    try out.appendSlice(arena, clipped);
    try out.append(arena, '\n');
    return true;
}

fn appendCappedText(out: *std.ArrayList(u8), arena: Allocator, text: Str, limit: usize) !void {
    const trimmed = std.mem.trimEnd(u8, text, "\r\n");
    if (trimmed.len == 0) return;
    if (trimmed.len + 1 <= limit) {
        try out.appendSlice(arena, trimmed);
        try out.append(arena, '\n');
        return;
    }
    const room = limit -| 32;
    try out.appendSlice(arena, clipUtf8(trimmed, room));
    try out.appendSlice(arena, "\n... (truncated)\n");
}

// -- Tests ------------------------------------------------------------------

const testing = std.testing;

const Tmp = struct {
    dir: testing.TmpDir,
    arena: std.heap.ArenaAllocator,

    fn init() Tmp {
        return .{ .dir = testing.tmpDir(.{}), .arena = .init(testing.allocator) };
    }
    fn deinit(t: *Tmp) void {
        t.dir.cleanup();
        t.arena.deinit();
    }
    fn path(t: *Tmp, rel: Str) !Str {
        return std.fmt.allocPrint(t.arena.allocator(), ".zig-cache/tmp/{s}/{s}", .{ t.dir.sub_path, rel });
    }
};

test "isWithinRoot rejects escapes and sibling prefixes" {
    try testing.expectEqualStrings("src/a.zig", isWithinRoot("/home/me/app", "/home/me/app/src/a.zig").?);
    try testing.expectEqualStrings("src/a.zig", isWithinRoot("/home/me/app/", "/home/me/app/src/a.zig").?);
    try testing.expectEqualStrings("etc/hosts", isWithinRoot("/", "/etc/hosts").?);
    try testing.expect(isWithinRoot("/home/me/app", "/home/me/app") == null);
    try testing.expect(isWithinRoot("/home/me/app", "/home/me/app2/src/a.zig") == null);
    try testing.expect(isWithinRoot("/home/me/app", "/etc/passwd") == null);
    try testing.expect(isWithinRoot("/home/me/app", "relative.zig") == null);
}

test "parseArgs handles --blame, -- separator, and invalid input" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const simple = parseArgs(a, &.{"src/a.zig"}).ok;
    try testing.expect(!simple.blame);
    try testing.expectEqualStrings("src/a.zig", simple.path);
    try testing.expect(simple.symbol == null);

    const with_sym = parseArgs(a, &.{ "--blame", "src/a.zig", "myFn" }).ok;
    try testing.expect(with_sym.blame);
    try testing.expectEqualStrings("src/a.zig", with_sym.path);
    try testing.expectEqualStrings("myFn", with_sym.symbol.?);

    const after_sep = parseArgs(a, &.{ "--", "-weird.zig", "sym" }).ok;
    try testing.expectEqualStrings("-weird.zig", after_sep.path);
    try testing.expectEqualStrings("sym", after_sep.symbol.?);

    try testing.expect(parseArgs(a, &.{}) == .err);
    try testing.expect(parseArgs(a, &.{"--unknown", "a.zig"}) == .err);
    try testing.expect(parseArgs(a, &.{ "a.zig", "" }) == .err);
    try testing.expect(parseArgs(a, &.{ "a.zig", "b", "c" }) == .err);
    try testing.expect(parseArgs(a, &.{"a\nb.zig"}) == .err);
}

test "run rejects missing files, directories, symlinks, and paths outside project" {
    var t: Tmp = .init();
    defer t.deinit();
    const a = t.arena.allocator();
    var env = std.process.Environ.Map.init(a);

    try t.dir.dir.writeFile(testing.io, .{ .sub_path = "real.zig", .data = "pub fn ok() void {}\n" });
    try t.dir.dir.createDirPath(testing.io, "sub");
    try t.dir.dir.symLink(testing.io, "real.zig", "link.zig", .{});

    const missing = try run(a, testing.io, &env, &.{try t.path("nope.zig")});
    try testing.expect(!missing.ok);

    const dir_res = try run(a, testing.io, &env, &.{try t.path("sub")});
    try testing.expect(!dir_res.ok);

    const link_res = try run(a, testing.io, &env, &.{try t.path("link.zig")});
    try testing.expect(!link_res.ok);

    const outside_abs = try run(a, testing.io, &env, &.{"/etc/hosts"});
    try testing.expect(!outside_abs.ok);

    const outside_rel = try run(a, testing.io, &env, &.{"../../../etc/hosts"});
    try testing.expect(!outside_rel.ok);
}

test "countLines, stemMatches, and clipUtf8 behave cleanly" {
    try testing.expectEqual(@as(usize, 0), countLines(""));
    try testing.expectEqual(@as(usize, 1), countLines("abc"));
    try testing.expectEqual(@as(usize, 1), countLines("abc\n"));
    try testing.expectEqual(@as(usize, 3), countLines("a\nb\nc"));
    try testing.expectEqual(@as(usize, 2), countLines("a\nb\n"));

    try testing.expect(stemMatches("test_stakes", "stakes"));
    try testing.expect(stemMatches("stakes_test", "stakes"));
    try testing.expect(stemMatches("StakesTest", "stakes") == false);
    try testing.expect(!stemMatches("validation_test", "io"));
    try testing.expect(stemMatches("pre_edit_test", "pre_edit"));

    const utf8 = "aé";
    try testing.expectEqualStrings("a", clipUtf8(utf8, 2));
    try testing.expectEqualStrings("aé", clipUtf8(utf8, 3));
}

test "bundle formatting for Zig file with symbol, callers, risk, and tests" {
    var t: Tmp = .init();
    defer t.deinit();
    const a = t.arena.allocator();
    var env = std.process.Environ.Map.init(a);

    try t.dir.dir.writeFile(testing.io, .{ .sub_path = "auth_core.zig", .data =
        \\pub fn checkGate(x: u8) bool {
        \\    return x > 0;
        \\}
        \\test "gate works" {
        \\    _ = checkGate(1);
        \\}
    });
    try t.dir.dir.writeFile(testing.io, .{ .sub_path = "caller.zig", .data =
        \\const auth = @import("auth_core.zig");
        \\pub fn go() bool {
        \\    return auth.checkGate(2);
        \\}
        \\pub fn ignoreSubstring() void {
        \\    const checkGateExtra = 1;
        \\    _ = checkGateExtra;
        \\}
    });
    try t.dir.dir.writeFile(testing.io, .{ .sub_path = "test_auth_core.py", .data = "assert True\n" });
    try t.dir.dir.writeFile(testing.io, .{ .sub_path = "extra_test.py", .data = "def test_x():\n    return 'checkGate'\n" });

    const root = try t.path("");
    const target = try t.path("auth_core.zig");
    const file = (try validateFile(a, testing.io, target)).ok;
    const res = try buildBundle(a, testing.io, &env, std.mem.trimEnd(u8, root, "/"), file, .{
        .blame = true,
        .path = target,
        .symbol = "checkGate",
    });
    try testing.expect(res.ok);
    for ([_]Str{
        "[risk]",
        "lines: 6 |",
        "risky: yes | test: no",
        "[history]",
        "[symbol]",
        "[declaration]",
        "auth_core.zig:1:8",
        "[callers]",
        "caller.zig:3:",
        "[tests]",
        "inline: 1 test block(s)",
        "test_auth_core.py (stem)",
        "extra_test.py (mentions symbol)",
    }) |expected| {
        try testing.expect(std.mem.find(u8, res.text, expected) != null);
    }
    try testing.expect(std.mem.find(u8, res.text, "checkGateExtra") == null);
    try testing.expect(res.text.len <= max_total_bytes + 128);
}

test "bundle formatting for non-Zig file with and without symbol" {
    var t: Tmp = .init();
    defer t.deinit();
    const a = t.arena.allocator();
    var env = std.process.Environ.Map.init(a);

    try t.dir.dir.writeFile(testing.io, .{ .sub_path = "test_worker.py", .data =
        \\def compute(x):
        \\    return x + 1
        \\
        \\def other():
        \\    return compute(2)
    });
    try t.dir.dir.writeFile(testing.io, .{ .sub_path = "app.py", .data = "from test_worker import compute\ncompute(3)\ncompute_all(4)\n" });

    const root = std.mem.trimEnd(u8, try t.path(""), "/");
    const target = try t.path("test_worker.py");
    const file = (try validateFile(a, testing.io, target)).ok;

    const with_sym = try buildBundle(a, testing.io, &env, root, file, .{ .path = target, .symbol = "compute" });
    try testing.expect(with_sym.ok);
    try testing.expect(std.mem.find(u8, with_sym.text, "risky: no | test: yes") != null);
    try testing.expect(std.mem.find(u8, with_sym.text, "[symbol]") != null);
    try testing.expect(std.mem.find(u8, with_sym.text, "test_worker.py:1: def compute(x):") != null);
    try testing.expect(std.mem.find(u8, with_sym.text, "app.py:2: compute(3)") != null);
    try testing.expect(std.mem.find(u8, with_sym.text, "compute_all") == null);

    const no_sym = try buildBundle(a, testing.io, &env, root, file, .{ .path = target });
    try testing.expect(no_sym.ok);
    try testing.expect(std.mem.find(u8, no_sym.text, "[outline]") != null);
    try testing.expect(std.mem.find(u8, no_sym.text, "def compute(x):") != null);
    try testing.expect(std.mem.find(u8, no_sym.text, "[symbol]") == null);
    try testing.expect(std.mem.find(u8, no_sym.text, "[callers]") == null);
}

test "parseInspectAnchorLine prefers declarations over references" {
    const out =
        \\[reference]
        \\src/a.zig:40:5: foo
        \\[member]
        \\src/a.zig:20:5: foo: u8
        \\[declaration]
        \\src/a.zig:10:8: pub fn foo() void
    ;
    try testing.expectEqual(@as(?usize, 10), parseInspectAnchorLine(out, "src/a.zig"));
    try testing.expectEqual(@as(?usize, null), parseInspectAnchorLine(out, "src/other.zig"));
}
