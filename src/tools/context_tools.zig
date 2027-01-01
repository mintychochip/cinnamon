//! Context-saving native script tools for experimental harnesses (`sread`, `scontext`, `sread_tool`):
//! - `m.read` selective modes: numbered lines (`LINE|` or `LINE#hhhh|`), `--outline`,
//!   `--symbol NAME`, `--match PAT [-C N] [-i]`, and `--ranges A-B,C-D`
//! - `m.grep`: bounded recursive repo search skipping noise/binary dirs, exiting 0
//! - `m.patch`: optimistic line editor. The default requires an anchor for every
//!   replaced/deleted line; the experimental harness can still check just endpoints.
//!   Hunks must not overlap, and replacement is atomic per file.

const std = @import("std");
const platform = @import("platform");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const tools = @import("tools.zig");

const max_file_bytes = 4 * 1024 * 1024;
const max_grep_file_bytes = 2 * 1024 * 1024;
const max_output_bytes = 24 * 1024;
const max_symbol_lines = 200;
const max_outline_items = 150;
const max_match_lines = 200;
const max_grep_per_file = 8;
const max_grep_total = 60;
const max_grep_line_len = 200;
const max_grep_files_scanned = 4000;
const max_clean_file_bytes = 2 * 1024 * 1024;

/// Compact 4-hex-char (16-bit) FNV-1a hash of a line (ignoring trailing CR) for
/// stale-line detection in `m.patch`.
pub fn lineHash(line: []const u8) [4]u8 {
    const clean = std.mem.trimEnd(u8, line, "\r");
    var h: u32 = 2166136261;
    for (clean) |b| {
        h ^= b;
        h *%= 16777619;
    }
    const folded: u16 = @truncate((h >> 16) ^ h);
    const hex = "0123456789abcdef";
    return .{
        hex[(folded >> 12) & 0x0f],
        hex[(folded >> 8) & 0x0f],
        hex[(folded >> 4) & 0x0f],
        hex[folded & 0x0f],
    };
}

fn splitLines(arena: Allocator, text: []const u8) ![]const []const u8 {
    return splitLinesMode(arena, text, true);
}

fn splitLinesMode(arena: Allocator, text: []const u8, trim_cr: bool) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    if (text.len == 0) return list.items;
    var pos: usize = 0;
    while (pos < text.len) {
        const nl = std.mem.findScalarPos(u8, text, pos, '\n') orelse text.len;
        try list.append(arena, if (trim_cr) std.mem.trimEnd(u8, text[pos..nl], "\r") else text[pos..nl]);
        if (nl == text.len) break;
        pos = nl + 1;
    }
    return list.items;
}

fn appendNumberedLine(out: *std.ArrayList(u8), arena: Allocator, line_no: usize, text: []const u8, with_hash: bool) !void {
    if (with_hash) {
        const h = lineHash(text);
        try out.print(arena, "{d}#{s}| {s}\n", .{ line_no, &h, text });
    } else {
        try out.print(arena, "{d}| {s}\n", .{ line_no, text });
    }
}

// -- Selective m.read -------------------------------------------------------

const ReadMode = enum { lines, outline, symbol, match, ranges };

pub fn runRead(arena: Allocator, io: Io, args: []const []const u8) error{OutOfMemory}!tools.Result {
    return tools.asResult(arena, runReadImpl(arena, io, args));
}

fn runReadImpl(arena: Allocator, io: Io, args: []const []const u8) !tools.Result {
    var mode: ReadMode = .lines;
    var with_hash = false;
    var raw = false;
    var ignore_case = false;
    var context_lines: usize = 3;
    var query: []const u8 = "";
    var ranges_spec: []const u8 = "";
    var positional: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--hash")) {
            with_hash = true;
        } else if (std.mem.eql(u8, a, "--raw")) {
            raw = true;
        } else if (std.mem.eql(u8, a, "-n") or std.mem.eql(u8, a, "--number")) {
            raw = false;
        } else if (std.mem.eql(u8, a, "-i")) {
            ignore_case = true;
        } else if (std.mem.eql(u8, a, "--outline")) {
            mode = .outline;
        } else if (std.mem.eql(u8, a, "--symbol")) {
            i += 1;
            if (i >= args.len) return tools.failure(arena, "--symbol requires a name", .{});
            mode = .symbol;
            query = args[i];
        } else if (std.mem.eql(u8, a, "--match")) {
            i += 1;
            if (i >= args.len) return tools.failure(arena, "--match requires a pattern", .{});
            mode = .match;
            query = args[i];
        } else if (std.mem.eql(u8, a, "--ranges")) {
            i += 1;
            if (i >= args.len) return tools.failure(arena, "--ranges requires START-END[,...]", .{});
            mode = .ranges;
            ranges_spec = args[i];
        } else if (std.mem.eql(u8, a, "-C") or std.mem.eql(u8, a, "--context")) {
            i += 1;
            if (i >= args.len) return tools.failure(arena, "-C requires a non-negative integer", .{});
            context_lines = std.fmt.parseInt(usize, args[i], 10) catch
                return tools.failure(arena, "invalid -C value \"{s}\"", .{args[i]});
        } else if (std.mem.eql(u8, a, "--")) {
            i += 1;
            while (i < args.len) : (i += 1) try positional.append(arena, args[i]);
            break;
        } else {
            try positional.append(arena, a);
        }
    }

    if (positional.items.len == 0)
        return tools.failure(arena, "usage: m.read [--outline|--symbol NAME|--match PAT [-C N]|--ranges A-B,C-D] PATH [OFFSET [LIMIT]]", .{});

    return switch (mode) {
        .lines => readLines(arena, io, positional.items, raw, with_hash),
        .outline => readOutline(arena, io, positional.items),
        .symbol => readSymbol(arena, io, positional.items, query, with_hash),
        .match => readMatch(arena, io, positional.items, query, context_lines, ignore_case, with_hash),
        .ranges => readRanges(arena, io, positional.items[0], ranges_spec, with_hash),
    };
}

fn readLines(arena: Allocator, io: Io, pos: []const []const u8, raw: bool, with_hash: bool) !tools.Result {
    if (pos.len > 3) return tools.failure(arena, "usage: m.read PATH [OFFSET [LIMIT]]", .{});
    const path = pos[0];
    var offset: usize = 1;
    var limit: usize = 2000;
    if (pos.len >= 2) {
        offset = std.fmt.parseInt(usize, pos[1], 10) catch
            return tools.failure(arena, "offset must be a non-negative integer, not \"{s}\"", .{pos[1]});
        if (offset == 0) offset = 1;
    }
    if (pos.len == 3) {
        limit = @min(std.fmt.parseInt(usize, pos[2], 10) catch
            return tools.failure(arena, "limit must be a non-negative integer, not \"{s}\"", .{pos[2]}), 2000);
    }

    const text = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file_bytes));
    const lines = try splitLines(arena, text);
    if (lines.len == 0) {
        if (offset > 1) return tools.failure(arena, "offset {d} is past the end of the file (0 lines)", .{offset});
        return .{ .ok = true, .text = "" };
    }
    if (offset > lines.len)
        return tools.failure(arena, "offset {d} is past the end of {s} ({d} lines)", .{ offset, path, lines.len });

    const end_idx = @min(lines.len, offset - 1 +| limit);
    var out: std.ArrayList(u8) = .empty;
    if (!raw) try out.print(arena, "=== {s} ({d} lines) ===\n", .{ path, lines.len });

    var shown_end = offset - 1;
    for (offset - 1..end_idx) |idx| {
        const before = out.items.len;
        if (raw) {
            try out.appendSlice(arena, lines[idx]);
            try out.append(arena, '\n');
        } else {
            try appendNumberedLine(&out, arena, idx + 1, lines[idx], with_hash);
        }
        if (out.items.len > tools.max_bytes) {
            out.shrinkRetainingCapacity(before);
            break;
        }
        shown_end = idx + 1;
    }
    if (shown_end < lines.len) {
        try out.print(arena, "[more follows ({d}/{d} lines); continue with offset={d}]\n", .{ shown_end, lines.len, shown_end + 1 });
    }
    return .{
        .ok = true,
        .text = out.items,
        .change = if (with_hash and shown_end >= offset) .{ .kind = .read, .path = path, .line = offset, .end = shown_end } else null,
    };
}

fn readOutline(arena: Allocator, io: Io, paths: []const []const u8) !tools.Result {
    var out: std.ArrayList(u8) = .empty;
    for (paths) |path| {
        const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file_bytes)) catch |err| {
            try out.print(arena, "=== {s}: error ({t}) ===\n", .{ path, err });
            continue;
        };
        const lines = try splitLines(arena, text);
        try out.print(arena, "=== {s} ({d} lines, {d} bytes) ===\n", .{ path, lines.len, text.len });
        var shown: usize = 0;
        var extra: usize = 0;
        const is_md = std.ascii.endsWithIgnoreCase(path, ".md") or std.ascii.endsWithIgnoreCase(path, ".markdown");
        var in_fence = false;
        for (lines, 0..) |line, idx| {
            if (is_md) {
                const tr = std.mem.trimStart(u8, line, " \t");
                if (std.mem.startsWith(u8, tr, "```") or std.mem.startsWith(u8, tr, "~~~")) in_fence = !in_fence;
                if (in_fence or !isMarkdownHeading(line)) continue;
            } else {
                if (!isDeclaration(line)) continue;
            }
            if (shown < max_outline_items and out.items.len < max_output_bytes) {
                const clipped = clipLine(line, 160);
                try out.print(arena, "  {d}: {s}\n", .{ idx + 1, clipped });
                shown += 1;
            } else {
                extra += 1;
            }
        }
        if (shown == 0) {
            // Fallback: show first 5 non-empty lines for data/config files
            var head: usize = 0;
            for (lines, 0..) |line, idx| {
                if (std.mem.trim(u8, line, " \t").len == 0) continue;
                try out.print(arena, "  {d}: {s}\n", .{ idx + 1, clipLine(line, 120) });
                head += 1;
                if (head >= 5) break;
            }
        } else if (extra > 0) {
            try out.print(arena, "  ... (+{d} more declarations)\n", .{extra});
        }
    }
    return .{ .ok = true, .text = out.items };
}

fn readSymbol(arena: Allocator, io: Io, paths: []const []const u8, name: []const u8, with_hash: bool) !tools.Result {
    if (name.len == 0) return tools.failure(arena, "--symbol name cannot be empty", .{});
    var out: std.ArrayList(u8) = .empty;
    var found_any = false;

    for (paths) |path| {
        const text = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file_bytes));
        const lines = try splitLines(arena, text);

        // Pass 1: exact identifier match on a declaration line; Pass 2: substring match on declaration line
        var matches: std.ArrayList(usize) = .empty;
        for (lines, 0..) |line, idx| {
            if (isDeclaration(line) and hasIdent(line, name)) try matches.append(arena, idx);
        }
        if (matches.items.len == 0) {
            for (lines, 0..) |line, idx| {
                if (isDeclaration(line) and std.mem.find(u8, line, name) != null) try matches.append(arena, idx);
            }
        }
        if (matches.items.len == 0) continue;

        found_any = true;
        try out.print(arena, "=== {s} ({d} lines) ===\n", .{ path, lines.len });
        var last_end: usize = 0;
        for (matches.items, 0..) |start_idx, mi| {
            if (mi > 0 and start_idx < last_end) continue; // already inside previous block
            if (mi > 0) try out.appendSlice(arena, "  ---\n");
            const block_end = findBlockEnd(lines, start_idx);
            const capped_end = @min(block_end, start_idx + max_symbol_lines);
            for (start_idx..capped_end) |idx| {
                if (out.items.len > max_output_bytes) {
                    try out.print(arena, "[output cap reached at line {d}]\n", .{idx + 1});
                    return .{ .ok = true, .text = out.items };
                }
                try appendNumberedLine(&out, arena, idx + 1, lines[idx], with_hash);
            }
            if (capped_end < block_end) {
                try out.print(arena, "[symbol truncated at {d} lines; continue with m.read {s} {d} {d}]\n", .{
                    max_symbol_lines, path, capped_end + 1, block_end - capped_end,
                });
            }
            last_end = block_end;
        }
    }

    if (!found_any) {
        // Give a compact hint of symbols in the first file so the model doesn't guess blindly.
        var msg: std.ArrayList(u8) = .empty;
        try msg.print(arena, "error: symbol \"{s}\" not found", .{name});
        if (paths.len == 1) {
            if (Io.Dir.cwd().readFileAlloc(io, paths[0], arena, .limited(max_file_bytes))) |text| {
                const lines = try splitLines(arena, text);
                var count: usize = 0;
                for (lines, 0..) |line, idx| {
                    if (!isDeclaration(line)) continue;
                    if (count == 0) try msg.print(arena, " in {s}. Symbols:\n", .{paths[0]});
                    if (count < 20) try msg.print(arena, "  {d}: {s}\n", .{ idx + 1, clipLine(line, 120) });
                    count += 1;
                }
                if (count > 20) try msg.print(arena, "  ... (+{d} more)\n", .{count - 20});
            } else |_| {}
        }
        return .{ .ok = false, .text = msg.items };
    }
    return .{ .ok = true, .text = out.items };
}

const Range = struct { start: usize, end: usize }; // 0-based inclusive..exclusive

fn lineMatchesPattern(line: []const u8, pattern: []const u8, ignore_case: bool) bool {
    var alts = std.mem.splitScalar(u8, pattern, '|');
    while (alts.next()) |alt| {
        if (alt.len == 0) continue;
        const hit = if (ignore_case)
            std.ascii.findIgnoreCase(line, alt) != null
        else
            std.mem.find(u8, line, alt) != null;
        if (hit) return true;
    }
    return false;
}

fn readMatch(arena: Allocator, io: Io, paths: []const []const u8, pattern: []const u8, ctx: usize, ignore_case: bool, with_hash: bool) !tools.Result {
    if (pattern.len == 0) return tools.failure(arena, "--match pattern cannot be empty", .{});
    var out: std.ArrayList(u8) = .empty;
    var total_lines_emitted: usize = 0;
    var total_matches: usize = 0;
    var omitted_matches: usize = 0;

    for (paths) |path| {
        const text = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file_bytes));
        const lines = try splitLines(arena, text);
        var ranges: std.ArrayList(Range) = .empty;
        var file_matches: usize = 0;
        for (lines, 0..) |line, idx| {
            if (!lineMatchesPattern(line, pattern, ignore_case)) continue;
            file_matches += 1;
            total_matches += 1;
            const s = idx -| ctx;
            const e = @min(lines.len, idx + ctx + 1);
            if (ranges.items.len > 0 and s <= ranges.items[ranges.items.len - 1].end) {
                ranges.items[ranges.items.len - 1].end = @max(ranges.items[ranges.items.len - 1].end, e);
            } else {
                try ranges.append(arena, .{ .start = s, .end = e });
            }
        }
        if (file_matches == 0) continue;
        try out.print(arena, "=== {s} ({d} matches, {d} lines) ===\n", .{ path, file_matches, lines.len });
        for (ranges.items, 0..) |r, ri| {
            if (ri > 0) try out.appendSlice(arena, "  ---\n");
            for (r.start..r.end) |idx| {
                if (total_lines_emitted >= max_match_lines or out.items.len >= max_output_bytes) {
                    omitted_matches += 1;
                    break;
                }
                try appendNumberedLine(&out, arena, idx + 1, lines[idx], with_hash);
                total_lines_emitted += 1;
            }
            if (omitted_matches > 0) break;
        }
        if (omitted_matches > 0) {
            try out.print(arena, "[output limit reached; narrow pattern or path]\n", .{});
            break;
        }
    }
    if (total_matches == 0) return .{ .ok = true, .text = "[no matches]" };
    return .{ .ok = true, .text = out.items };
}

fn readRanges(arena: Allocator, io: Io, path: []const u8, spec: []const u8, with_hash: bool) !tools.Result {
    const text = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file_bytes));
    const lines = try splitLines(arena, text);
    if (lines.len == 0) return .{ .ok = true, .text = "" };

    var parsed: std.ArrayList(Range) = .empty;
    var parts = std.mem.tokenizeScalar(u8, spec, ',');
    while (parts.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        if (trimmed.len == 0) continue;
        if (std.mem.findScalar(u8, trimmed, '-')) |dash| {
            const s1 = std.fmt.parseInt(usize, trimmed[0..dash], 10) catch
                return tools.failure(arena, "invalid range \"{s}\"", .{trimmed});
            const e1 = std.fmt.parseInt(usize, trimmed[dash + 1 ..], 10) catch
                return tools.failure(arena, "invalid range \"{s}\"", .{trimmed});
            if (s1 == 0 or e1 < s1) return tools.failure(arena, "invalid range \"{s}\" (1-based START-END)", .{trimmed});
            if (s1 > lines.len) continue;
            try parsed.append(arena, .{ .start = s1 - 1, .end = @min(lines.len, e1) });
        } else {
            const s1 = std.fmt.parseInt(usize, trimmed, 10) catch
                return tools.failure(arena, "invalid line number \"{s}\"", .{trimmed});
            if (s1 == 0) return tools.failure(arena, "line numbers are 1-based", .{});
            if (s1 > lines.len) continue;
            try parsed.append(arena, .{ .start = s1 - 1, .end = s1 });
        }
    }
    if (parsed.items.len == 0)
        return tools.failure(arena, "no valid ranges in \"{s}\" for {s} ({d} lines)", .{ spec, path, lines.len });

    std.mem.sort(Range, parsed.items, {}, struct {
        fn less(_: void, a: Range, b: Range) bool {
            return a.start < b.start;
        }
    }.less);

    var merged: std.ArrayList(Range) = .empty;
    for (parsed.items) |r| {
        if (merged.items.len > 0 and r.start <= merged.items[merged.items.len - 1].end) {
            merged.items[merged.items.len - 1].end = @max(merged.items[merged.items.len - 1].end, r.end);
        } else {
            try merged.append(arena, r);
        }
    }

    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "=== {s} ({d} lines) ===\n", .{ path, lines.len });
    for (merged.items, 0..) |r, ri| {
        if (ri > 0) try out.appendSlice(arena, "  ---\n");
        for (r.start..r.end) |idx| {
            if (out.items.len > tools.max_bytes) {
                try out.print(arena, "[output cap reached at line {d}]\n", .{idx + 1});
                return .{ .ok = true, .text = out.items };
            }
            try appendNumberedLine(&out, arena, idx + 1, lines[idx], with_hash);
        }
    }
    return .{ .ok = true, .text = out.items };
}

// -- Bounded m.grep ---------------------------------------------------------

pub fn runGrep(arena: Allocator, io: Io, args: []const []const u8) error{OutOfMemory}!tools.Result {
    return tools.asResult(arena, runGrepImpl(arena, io, args));
}

fn runGrepImpl(arena: Allocator, io: Io, args: []const []const u8) !tools.Result {
    var ignore_case = false;
    var files_only = false;
    var ctx: usize = 0;
    var ext_filter: ?[]const u8 = null;
    var positional: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-i")) {
            ignore_case = true;
        } else if (std.mem.eql(u8, a, "--files") or std.mem.eql(u8, a, "-l")) {
            files_only = true;
        } else if (std.mem.eql(u8, a, "-C")) {
            i += 1;
            if (i >= args.len) return tools.failure(arena, "-C requires a non-negative integer", .{});
            ctx = std.fmt.parseInt(usize, args[i], 10) catch
                return tools.failure(arena, "invalid -C value \"{s}\"", .{args[i]});
        } else if (std.mem.eql(u8, a, "--ext")) {
            i += 1;
            if (i >= args.len) return tools.failure(arena, "--ext requires an extension (e.g. py, zig)", .{});
            ext_filter = std.mem.trimStart(u8, args[i], ".");
        } else if (std.mem.eql(u8, a, "--")) {
            i += 1;
            while (i < args.len) : (i += 1) try positional.append(arena, args[i]);
            break;
        } else {
            try positional.append(arena, a);
        }
    }
    if (positional.items.len == 0)
        return tools.failure(arena, "usage: m.grep [-i] [-C N] [--files] [--ext EXT] PATTERN [PATH...]", .{});

    const pattern = positional.items[0];
    if (pattern.len == 0) return tools.failure(arena, "m.grep pattern cannot be empty", .{});
    const roots: []const []const u8 = if (positional.items.len > 1) positional.items[1..] else &.{"."};

    var files: std.ArrayList([]const u8) = .empty;
    for (roots) |root| try collectSearchFiles(arena, io, root, ext_filter, &files);
    std.mem.sort([]const u8, files.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);

    var out: std.ArrayList(u8) = .empty;
    var total_shown: usize = 0;
    var total_matches: usize = 0;
    var matching_files: usize = 0;
    var hidden_files: usize = 0;

    for (files.items) |path| {
        const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_grep_file_bytes)) catch continue;
        if (looksBinary(text)) continue;
        const lines = try splitLines(arena, text);

        var hits: std.ArrayList(usize) = .empty;
        for (lines, 0..) |line, idx| {
            if (lineMatchesPattern(line, pattern, ignore_case)) try hits.append(arena, idx);
        }
        if (hits.items.len == 0) continue;
        matching_files += 1;
        total_matches += hits.items.len;

        if (files_only) {
            if (out.items.len < max_output_bytes) {
                try out.print(arena, "{s} ({d})\n", .{ path, hits.items.len });
            } else {
                hidden_files += 1;
            }
            continue;
        }

        if (total_shown >= max_grep_total or out.items.len >= max_output_bytes) {
            hidden_files += 1;
            continue;
        }

        const take = @min(hits.items.len, @min(max_grep_per_file, max_grep_total - total_shown));
        if (ctx == 0) {
            for (hits.items[0..take]) |idx| {
                try out.print(arena, "{s}:{d}: {s}\n", .{ path, idx + 1, clipLine(lines[idx], max_grep_line_len) });
                total_shown += 1;
            }
        } else {
            var ranges: std.ArrayList(Range) = .empty;
            for (hits.items[0..take]) |idx| {
                const s = idx -| ctx;
                const e = @min(lines.len, idx + ctx + 1);
                if (ranges.items.len > 0 and s <= ranges.items[ranges.items.len - 1].end) {
                    ranges.items[ranges.items.len - 1].end = @max(ranges.items[ranges.items.len - 1].end, e);
                } else {
                    try ranges.append(arena, .{ .start = s, .end = e });
                }
                total_shown += 1;
            }
            try out.print(arena, "=== {s} ===\n", .{path});
            for (ranges.items, 0..) |r, ri| {
                if (ri > 0) try out.appendSlice(arena, "  ---\n");
                for (r.start..r.end) |idx| {
                    try out.print(arena, "{d}| {s}\n", .{ idx + 1, clipLine(lines[idx], max_grep_line_len) });
                }
            }
        }
        if (hits.items.len > take) {
            try out.print(arena, "  ... (+{d} more in {s})\n", .{ hits.items.len - take, path });
        }
    }

    if (matching_files == 0) return .{ .ok = true, .text = "[no matches]" };
    if (hidden_files > 0) {
        try out.print(arena, "[showing {d} of {d} matches; +{d} more files omitted — narrow PATH or PATTERN]\n", .{
            total_shown, total_matches, hidden_files,
        });
    }
    return .{ .ok = true, .text = out.items };
}

fn collectSearchFiles(arena: Allocator, io: Io, path: []const u8, ext_filter: ?[]const u8, out: *std.ArrayList([]const u8)) !void {
    if (out.items.len >= max_grep_files_scanned) return;
    const stat = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return;
    switch (stat.kind) {
        .file => {
            if (matchesExt(path, ext_filter)) try out.append(arena, try arena.dupe(u8, path));
        },
        .directory => {
            var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch return;
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch null) |entry| {
                if (out.items.len >= max_grep_files_scanned) return;
                if (entry.name.len == 0 or entry.name[0] == '.') continue;
                const child = if (std.mem.eql(u8, path, "."))
                    try arena.dupe(u8, entry.name)
                else
                    try std.fmt.allocPrint(arena, "{s}/{s}", .{ std.mem.trimEnd(u8, path, "/"), entry.name });
                switch (entry.kind) {
                    .directory => {
                        if (isNoiseDir(entry.name)) continue;
                        try collectSearchFiles(arena, io, child, ext_filter, out);
                    },
                    .file => {
                        if (matchesExt(entry.name, ext_filter)) try out.append(arena, child);
                    },
                    else => {},
                }
            }
        },
        else => {},
    }
}

fn matchesExt(name: []const u8, ext_filter: ?[]const u8) bool {
    const want = ext_filter orelse return true;
    const dot = std.mem.findScalarLast(u8, name, '.') orelse return false;
    return std.ascii.eqlIgnoreCase(name[dot + 1 ..], want);
}

fn isNoiseDir(name: []const u8) bool {
    for ([_][]const u8{
        "node_modules", "zig-cache", "zig-out", "target", "dist", "build",
        "__pycache__",  "venv",      ".venv",   "vendor", ".git", "coverage",
    }) |skip| if (std.mem.eql(u8, name, skip)) return true;
    return false;
}

fn looksBinary(bytes: []const u8) bool {
    const sample = bytes[0..@min(bytes.len, 4096)];
    return std.mem.findScalar(u8, sample, 0) != null;
}

// -- Hash-anchored m.patch --------------------------------------------------

const HunkKind = enum { replace, insert_after, delete };

const Anchor = struct {
    line: usize, // 1-based (0 allowed only for insert_after)
    hash: ?[4]u8, // null allowed only when line == 0 (prepend)
};

const Hunk = struct {
    kind: HunkKind,
    start: Anchor,
    end: Anchor,
    middle: []const Anchor = &.{},
    body: []const []const u8,
    move_after: ?Anchor = null,
    moved: bool = false,
};

pub fn runPatch(arena: Allocator, io: Io, args: []const []const u8, content: []const u8) error{OutOfMemory}!tools.Result {
    return runPatchMode(arena, io, args, content, false);
}

pub fn runPatchMode(arena: Allocator, io: Io, args: []const []const u8, content: []const u8, check_every_line: bool) error{OutOfMemory}!tools.Result {
    return tools.asResult(arena, runPatchImpl(arena, io, args, content, check_every_line));
}

fn runPatchImpl(arena: Allocator, io: Io, args: []const []const u8, content: []const u8, check_every_line: bool) !tools.Result {
    if (args.len != 1)
        return tools.failure(arena, "usage: m.patch PATH <<'PATCH'\\n@ LINE#hhhh[,LINE#hhhh...]\\nreplacement...\\nPATCH", .{});
    const path = args[0];

    const hunks = parsePatch(arena, content) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.EmptyPatch => return tools.failure(arena, "m.patch received no @ hunks", .{}),
        error.MissingHash => return tools.failure(arena, "every line anchor >= 1 requires a #hhhh hash from m.read (e.g. @ 42#a3f1 or @ 42#a3f1-48#0e2b)", .{}),
        error.BadHeader => return tools.failure(arena, "invalid @ hunk header; copy actual line numbers and hashes, e.g. @ 12#a3f1, @ 12#a3f1-16#0e2b, @ +12#a3f1, @ +0, or @ -12#a3f1 (no body)", .{}),
        error.DeleteHasBody => return tools.failure(arena, "delete hunk (@ -...) must not include replacement lines", .{}),
    };

    const existing_stat = try Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
    if (existing_stat.kind != .file) return tools.failure(arena, "m.patch needs a regular file: {s}", .{path});
    const raw_file = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file_bytes));
    const trailing_nl = raw_file.len == 0 or raw_file[raw_file.len - 1] == '\n';
    const lines = try splitLinesMode(arena, raw_file, false);
    const first_lf = std.mem.findScalar(u8, raw_file, '\n') orelse 0;
    const crlf = first_lf > 0 and raw_file[first_lf - 1] == '\r';

    // Lower each move to a paired removal and insertion against the same
    // original file, so normal overlap and stale-anchor checks cover both.
    var expanded: std.ArrayList(Hunk) = .empty;
    for (hunks) |h| {
        try expanded.append(arena, h);
        if (h.move_after) |dest| {
            if (h.start.line > h.end.line or h.end.line > lines.len)
                return tools.failure(arena, "invalid move range in {s}", .{path});
            try expanded.append(arena, .{
                .kind = .insert_after,
                .start = dest,
                .end = dest,
                .body = lines[h.start.line - 1 .. h.end.line],
                .moved = true,
            });
        }
    }
    const sorted = expanded.items;
    for (sorted) |h| {
        if (h.kind == .insert_after and h.start.line == 0) continue;
        if (h.start.line == 0 or h.start.line > lines.len)
            return tools.failure(arena, "line {d} is out of range for {s} ({d} lines)", .{ h.start.line, path, lines.len });
        if (h.end.line < h.start.line or h.end.line > lines.len)
            return tools.failure(arena, "range {d}-{d} is out of range for {s} ({d} lines)", .{ h.start.line, h.end.line, path, lines.len });
        if (check_every_line and h.move_after == null and h.end.line - h.start.line > h.middle.len + 1)
            return tools.failure(arena, "every changed line needs its own LINE#hhhh anchor; list lines {d}-{d} separated by commas", .{ h.start.line, h.end.line });
        if (try checkAnchor(arena, path, lines, h.start)) |err_res| return err_res;
        for (h.middle) |middle| if (try checkAnchor(arena, path, lines, middle)) |err_res| return err_res;
        if (h.end.line != h.start.line or !std.meta.eql(h.end.hash, h.start.hash)) {
            if (try checkAnchor(arena, path, lines, h.end)) |err_res| return err_res;
        }
    }

    // Sort by line position and reject overlapping hunks.
    std.mem.sort(Hunk, sorted, {}, struct {
        fn less(_: void, a: Hunk, b: Hunk) bool {
            if (a.start.line != b.start.line) return a.start.line < b.start.line;
            // insert_after goes after a replace/delete ending on the same line? Better: reject same-line conflict.
            return @backingInt(a.kind) < @backingInt(b.kind);
        }
    }.less);

    for (1..sorted.len) |idx| {
        const prev = sorted[idx - 1];
        const curr = sorted[idx];
        const prev_limit = if (prev.kind == .insert_after) prev.start.line else prev.end.line;
        if (curr.kind == .insert_after and prev.kind == .insert_after) {
            if (curr.start.line == prev.start.line)
                return tools.failure(arena, "duplicate insert_after hunk at line {d}", .{curr.start.line});
        } else if (curr.start.line <= prev_limit) {
            return tools.failure(arena, "overlapping hunks around line {d}", .{curr.start.line});
        }
    }

    // Build updated file in one pass.
    const OutputLine = struct { text: []const u8, original: bool = true };
    var out_lines: std.ArrayList(OutputLine) = .empty;
    var cursor: usize = 1; // 1-based next original line to copy
    var added: usize = 0;
    var removed: usize = 0;

    for (sorted) |h| {
        if (h.kind == .insert_after) {
            while (cursor <= h.start.line) : (cursor += 1) {
                try out_lines.append(arena, .{ .text = lines[cursor - 1] });
            }
            for (h.body) |b| {
                try out_lines.append(arena, .{ .text = b, .original = h.moved });
                added += 1;
            }
        } else {
            while (cursor < h.start.line) : (cursor += 1) {
                try out_lines.append(arena, .{ .text = lines[cursor - 1] });
            }
            removed += (h.end.line - h.start.line + 1);
            cursor = h.end.line + 1;
            if (h.kind == .replace) {
                for (h.body) |b| {
                    try out_lines.append(arena, .{ .text = b, .original = false });
                    added += 1;
                }
            }
        }
    }
    while (cursor <= lines.len) : (cursor += 1) {
        try out_lines.append(arena, .{ .text = lines[cursor - 1] });
    }

    var buf: std.ArrayList(u8) = .empty;
    for (out_lines.items, 0..) |l, idx| {
        const newline = idx + 1 < out_lines.items.len or trailing_nl;
        // If a deletion leaves an earlier CRLF line at EOF in a file
        // without a final newline, drop that line ending altogether.
        const strip_cr = !newline and l.original and std.mem.endsWith(u8, l.text, "\r") and l.text.ptr != lines[lines.len - 1].ptr;
        try buf.appendSlice(arena, if (strip_cr) l.text[0 .. l.text.len - 1] else l.text);
        if (newline) {
            const new_ending = !l.original or (!trailing_nl and l.text.ptr == lines[lines.len - 1].ptr);
            if (new_ending and crlf) try buf.append(arena, '\r');
            try buf.append(arena, '\n');
        }
    }
    if (std.mem.eql(u8, raw_file, buf.items)) return .{ .ok = true, .text = try std.fmt.allocPrint(arena, "no changes to {s}", .{path}) };
    var atomic = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true, .permissions = if (comptime platform.is_windows) .default_file else platform.withMode(0o600) });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, buf.items);
    try atomic.file.setPermissions(io, existing_stat.permissions);
    const current_stat = try Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
    if (current_stat.kind != .file or current_stat.inode != existing_stat.inode or
        current_stat.ctime.nanoseconds != existing_stat.ctime.nanoseconds or
        !std.mem.eql(u8, raw_file, try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file_bytes))))
        return tools.failure(arena, "{s} changed while preparing the patch; reread and retry", .{path});
    // Report the smallest contiguous changed block in the transcript.
    var first: usize = 0;
    while (first < @min(raw_file.len, buf.items.len) and raw_file[first] == buf.items[first]) : (first += 1) {}
    var suffix: usize = 0;
    while (suffix < @min(raw_file.len, buf.items.len) - first and raw_file[raw_file.len - 1 - suffix] == buf.items[buf.items.len - 1 - suffix]) : (suffix += 1) {}
    const result: tools.Result = .{
        .ok = true,
        .change = @import("change.zig").ofEdit(path, raw_file, buf.items, first, raw_file.len - first - suffix, buf.items.len - first - suffix),
        .text = try std.fmt.allocPrint(arena, "patched {s} ({d} hunk{s}, +{d}/-{d} lines, now {d} lines)", .{
            path,
            hunks.len,
            if (hunks.len == 1) "" else "s",
            added,
            removed,
            out_lines.items.len,
        }),
    };
    try atomic.replace(io);
    return result;
}

fn checkAnchor(arena: Allocator, path: []const u8, lines: []const []const u8, anchor: Anchor) !?tools.Result {
    const want = anchor.hash orelse
        return try tools.failure(arena, "missing #hhhh hash on anchor at line {d} in {s}; file unchanged", .{ anchor.line, path });
    const actual = lineHash(lines[anchor.line - 1]);
    if (std.mem.eql(u8, &want, &actual)) return null;

    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "error: anchor mismatch in {s} at line {d} (expected #{s}, actual #{s}); file unchanged.\nCurrent context:\n", .{
        path, anchor.line, &want, &actual,
    });
    const lo = (anchor.line - 1) -| 2;
    const hi = @min(lines.len, anchor.line + 2);
    for (lo..hi) |idx| try appendNumberedLine(&out, arena, idx + 1, std.mem.trimEnd(u8, lines[idx], "\r"), true);
    return .{ .ok = false, .text = out.items };
}

fn parsePatch(arena: Allocator, content: []const u8) ![]Hunk {
    const lines = try splitLines(arena, content);
    var hunks: std.ArrayList(Hunk) = .empty;
    var cur: ?struct { header: HunkHeader, body: std.ArrayList([]const u8) } = null;

    for (lines) |line| {
        if (std.mem.startsWith(u8, line, "@ ")) {
            if (cur) |*c| {
                if (c.header.kind == .delete and c.body.items.len > 0) return error.DeleteHasBody;
                try hunks.append(arena, .{ .kind = c.header.kind, .start = c.header.start, .end = c.header.end, .middle = c.header.middle, .body = c.body.items });
            }
            if (std.mem.startsWith(u8, line, "@ move ")) {
                const spec = line[7..];
                const after = std.mem.find(u8, spec, " after ") orelse return error.BadHeader;
                const dash = std.mem.findScalar(u8, spec[0..after], '-') orelse return error.BadHeader;
                try hunks.append(arena, .{
                    .kind = .delete,
                    .start = try parseAnchor(spec[0..dash], false),
                    .end = try parseAnchor(spec[dash + 1 .. after], false),
                    .move_after = try parseAnchor(spec[after + 7 ..], true),
                    .body = &.{},
                });
                cur = null;
                continue;
            }
            const header = try parseHunkHeader(arena, std.mem.trim(u8, line[2..], " \t"));
            cur = .{ .header = header, .body = .empty };
        } else if (cur) |*c| {
            try c.body.append(arena, line);
        } else if (std.mem.trim(u8, line, " \t").len > 0) {
            return error.BadHeader;
        }
    }
    if (cur) |*c| {
        if (c.header.kind == .delete and c.body.items.len > 0) return error.DeleteHasBody;
        try hunks.append(arena, .{ .kind = c.header.kind, .start = c.header.start, .end = c.header.end, .middle = c.header.middle, .body = c.body.items });
    }
    if (hunks.items.len == 0) return error.EmptyPatch;
    return hunks.items;
}

const HunkHeader = struct { kind: HunkKind, start: Anchor, end: Anchor, middle: []const Anchor = &.{} };

fn parseHunkHeader(arena: Allocator, spec: []const u8) !HunkHeader {
    if (spec.len == 0) return error.BadHeader;
    var kind: HunkKind = .replace;
    var rest = spec;
    if (rest[0] == '+') {
        kind = .insert_after;
        rest = rest[1..];
        const a = try parseAnchor(rest, true);
        return .{ .kind = kind, .start = a, .end = a };
    }
    if (rest[0] == '-') {
        kind = .delete;
        rest = rest[1..];
    }
    if (std.mem.findScalar(u8, rest, ',') != null) {
        var anchors: std.ArrayList(Anchor) = .empty;
        var items = std.mem.splitScalar(u8, rest, ',');
        while (items.next()) |item| {
            const anchor = try parseAnchor(item, false);
            if (anchors.items.len > 0 and anchor.line - 1 != anchors.items[anchors.items.len - 1].line)
                return error.BadHeader;
            try anchors.append(arena, anchor);
        }
        const list = anchors.items;
        return .{ .kind = kind, .start = list[0], .end = list[list.len - 1], .middle = list[1 .. list.len - 1] };
    }
    if (std.mem.findScalar(u8, rest, '-')) |dash| {
        const s = try parseAnchor(rest[0..dash], false);
        const e = try parseAnchor(rest[dash + 1 ..], false);
        return .{ .kind = kind, .start = s, .end = e };
    }
    const a = try parseAnchor(rest, false);
    return .{ .kind = kind, .start = a, .end = a };
}

fn parseAnchor(text: []const u8, allow_zero: bool) !Anchor {
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len == 0) return error.BadHeader;
    if (std.mem.findScalar(u8, trimmed, '#')) |hash_pos| {
        const line_no = std.fmt.parseInt(usize, trimmed[0..hash_pos], 10) catch return error.BadHeader;
        if (line_no == 0) return error.BadHeader;
        const hex = trimmed[hash_pos + 1 ..];
        if (hex.len != 4) return error.BadHeader;
        var out: [4]u8 = undefined;
        for (hex, 0..) |c, idx| {
            if (!std.ascii.isHex(c)) return error.BadHeader;
            out[idx] = std.ascii.toLower(c);
        }
        return .{ .line = line_no, .hash = out };
    }
    const line_no = std.fmt.parseInt(usize, trimmed, 10) catch return error.BadHeader;
    if (allow_zero and line_no == 0) return .{ .line = 0, .hash = null };
    return error.MissingHash;
}

// -- Structural helpers (declarations & block boundaries) -------------------

fn isMarkdownHeading(line: []const u8) bool {
    const tr = std.mem.trimStart(u8, line, " ");
    if (line.len - tr.len > 3) return false;
    var n: usize = 0;
    while (n < tr.len and tr[n] == '#') n += 1;
    return n >= 1 and n <= 6 and n < tr.len and (tr[n] == ' ' or tr[n] == '\t');
}

pub fn isDeclaration(line: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    const indent = line.len - trimmed.len;
    if (trimmed.len == 0 or std.mem.startsWith(u8, trimmed, "//") or trimmed[0] == '#' or trimmed[0] == '*') return false;
    if (indent <= 8) for ([_][]const u8{
        "pub fn ",    "fn ",             "pub async fn ", "async fn ",       "def ",  "async def ",
        "defp ",      "class ",          "test \"",       "test {",          "func ", "fun ",
        "function ",  "local function ", "sub ",          "describe(",       "it(",   "test(",
        "pub const ", "const ",          "export ",       "async function ",
    }) |prefix| {
        if (std.mem.startsWith(u8, trimmed, prefix)) {
            if (std.mem.eql(u8, prefix, "const ") or std.mem.eql(u8, prefix, "pub const ")) {
                if (indent > 4) return false;
                for ([_][]const u8{ "= struct", "= enum", "= union", "= opaque", "= error", "=>", "= function" }) |needle|
                    if (std.mem.find(u8, trimmed, needle) != null) return true;
                return false;
            }
            return true;
        }
    };
    if (indent != 0) return false;
    for ([_][]const u8{
        "pub var ",   "pub struct ", "pub enum ", "pub trait ",  "pub mod ",   "pub type ",
        "type ",      "struct ",     "enum ",     "union ",      "interface ", "trait ",
        "impl ",      "mod ",        "object ",   "data class ", "sealed ",    "abstract ",
        "namespace ", "defmodule ",  "module ",   "protocol ",   "extension ", "record ",
        "declare ",   "typedef ",    "public ",   "package ",
    }) |prefix| if (std.mem.startsWith(u8, trimmed, prefix)) return true;
    return false;
}

fn hasIdent(line: []const u8, name: []const u8) bool {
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

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn indentWidth(line: []const u8) usize {
    var w: usize = 0;
    for (line) |c| {
        if (c == ' ') w += 1 else if (c == '\t') w += 4 else break;
    }
    return w;
}

fn findBlockEnd(lines: []const []const u8, start: usize) usize {
    const first = std.mem.trimEnd(u8, lines[start], " \t");
    // Indentation-based block (Python def/class/async def, etc.)
    const trimmed_first = std.mem.trimStart(u8, first, " \t");
    const is_indent_lang = std.mem.startsWith(u8, trimmed_first, "def ") or
        std.mem.startsWith(u8, trimmed_first, "async def ") or
        std.mem.startsWith(u8, trimmed_first, "class ");

    if (is_indent_lang) {
        const base_indent = indentWidth(lines[start]);
        var idx = start + 1;
        // Skip multiline signature until line ending with ':'
        var saw_colon = std.mem.endsWith(u8, first, ":");
        while (!saw_colon and idx < lines.len) : (idx += 1) {
            const t = std.mem.trimEnd(u8, lines[idx], " \t");
            if (std.mem.endsWith(u8, t, ":")) saw_colon = true;
        }
        var last_nonblank = idx;
        while (idx < lines.len) : (idx += 1) {
            const tr = std.mem.trim(u8, lines[idx], " \t");
            if (tr.len == 0) continue;
            if (indentWidth(lines[idx]) <= base_indent) break;
            last_nonblank = idx + 1;
        }
        return @max(start + 1, last_nonblank);
    }

    // Brace-delimited block (Zig, Rust, Go, JS/TS, C/C++, Java)
    var depth: isize = 0;
    var opened = false;
    var idx = start;
    while (idx < lines.len) : (idx += 1) {
        const delta = braceDelta(lines[idx]);
        if (delta.opens > 0) opened = true;
        depth += delta.net;
        if (opened and depth <= 0) return idx + 1;
        // Single-line declaration with no braces (e.g. type alias or forward decl)
        if (!opened and idx >= start + 3) return idx;
        if (!opened and std.mem.endsWith(u8, std.mem.trimEnd(u8, lines[idx], " \t"), ";")) return idx + 1;
    }
    return lines.len;
}

fn braceDelta(line: []const u8) struct { opens: usize, net: isize } {
    var opens: usize = 0;
    var net: isize = 0;
    var quote: u8 = 0;
    var escaped = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (escaped) {
            escaped = false;
            continue;
        }
        if (quote != 0) {
            if (c == '\\') escaped = true else if (c == quote) quote = 0;
            continue;
        }
        if (c == '/' and i + 1 < line.len and line[i + 1] == '/') break;
        if (c == '"' or c == '\'' or c == '`') {
            quote = c;
            continue;
        }
        if (c == '{') {
            opens += 1;
            net += 1;
        } else if (c == '}') {
            net -= 1;
        }
    }
    return .{ .opens = opens, .net = net };
}

fn clipLine(line: []const u8, max_len: usize) []const u8 {
    if (line.len <= max_len) return line;
    var end = max_len;
    while (end > 0 and line[end] & 0xC0 == 0x80) end -= 1;
    return line[0..end];
}

/// Water-filling multi-job formatter for `m.parallel`: strips ANSI/CR from
/// every job file, keeps small jobs completely intact, and folds only the
/// oversized jobs down to the exact water-level so total output stays <= limit.
pub fn runWaterfill(arena: Allocator, io: Io, args: []const []const u8) error{OutOfMemory}!tools.Result {
    return tools.asResult(arena, runWaterfillImpl(arena, io, args));
}

fn runWaterfillImpl(arena: Allocator, io: Io, args: []const []const u8) !tools.Result {
    if (args.len < 2) return tools.failure(arena, "usage: waterfill LIMIT FILE...", .{});
    const limit = @max(std.fmt.parseInt(usize, args[0], 10) catch tools.max_bytes, 1024);
    const paths = args[1..];

    const cleaned = try arena.alloc([]const u8, paths.len);
    var total: usize = 0;
    for (paths, 0..) |p, idx| {
        const raw = Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(max_clean_file_bytes)) catch "";
        var sanitizer: tools.CompactOutput = .{ .arena = arena, .limit = max_clean_file_bytes };
        try sanitizer.feed(raw);
        const res = try sanitizer.finish();
        cleaned[idx] = res.items;
        total += res.items.len;
    }

    // Reserve 1 byte per job for possible separating newlines so the final
    // joined output strictly stays <= `limit`.
    const effective_limit = limit -| paths.len;
    const caps = try arena.alloc(usize, paths.len);
    if (total <= effective_limit) {
        for (cleaned, 0..) |c, idx| caps[idx] = c.len;
    } else {
        const order = try arena.alloc(usize, paths.len);
        for (0..paths.len) |idx| order[idx] = idx;
        std.mem.sort(usize, order, cleaned, struct {
            fn less(ctx: []const []const u8, a: usize, b: usize) bool {
                return ctx[a].len < ctx[b].len;
            }
        }.less);

        var remaining = effective_limit;
        for (order, 0..) |job_idx, pos| {
            const left = paths.len - pos;
            const fair = remaining / left;
            if (cleaned[job_idx].len <= fair) {
                caps[job_idx] = cleaned[job_idx].len;
                remaining -|= cleaned[job_idx].len;
            } else {
                // Every remaining job is >= fair; divide remaining evenly.
                for (order[pos..]) |rest_idx| caps[rest_idx] = fair;
                break;
            }
        }
    }

    var out: std.ArrayList(u8) = .empty;
    for (cleaned, caps) |data, cap| {
        if (data.len <= cap) {
            try out.appendSlice(arena, data);
        } else if (cap < 192) {
            try out.appendSlice(arena, clipLine(data, cap));
        } else {
            var folder: tools.CompactOutput = .{ .arena = arena, .limit = cap };
            try folder.feed(data);
            const folded = try folder.finish();
            try out.appendSlice(arena, folded.items);
        }
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n' and out.items.len < limit) {
            try out.append(arena, '\n');
        }
    }
    return .{ .ok = true, .text = out.items };
}

// -- Tests ------------------------------------------------------------------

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
    fn path(t: *Tmp, rel: []const u8) ![]const u8 {
        return std.fmt.allocPrint(t.arena.allocator(), ".zig-cache/tmp/{s}/{s}", .{ t.dir.sub_path, rel });
    }
};

test "selective read: outline, symbol, match, ranges, and hashed numbering" {
    var t: Tmp = .init();
    defer t.deinit();
    const a = t.arena.allocator();
    const py_path = try t.path("mod.py");
    const sample =
        \\"""Module doc."""
        \\
        \\class Ledger:
        \\    def alpha(self, x):
        \\        return x + 1
        \\
        \\    def beta(self, y):
        \\        # needle here
        \\        z = y * 2
        \\        return z
        \\
        \\def gamma():
        \\    return 42
        \\
    ;
    try t.dir.dir.writeFile(testing.io, .{ .sub_path = "mod.py", .data = sample });

    const outline = try runRead(a, testing.io, &.{ "--outline", py_path });
    try testing.expect(outline.ok);
    try testing.expect(std.mem.find(u8, outline.text, "3: class Ledger:") != null);
    try testing.expect(std.mem.find(u8, outline.text, "7:     def beta(self, y):") != null);
    try testing.expect(std.mem.find(u8, outline.text, "12: def gamma():") != null);

    const sym = try runRead(a, testing.io, &.{ "--hash", "--symbol", "beta", py_path });
    try testing.expect(sym.ok);
    try testing.expect(std.mem.find(u8, sym.text, "def beta") != null);
    try testing.expect(std.mem.find(u8, sym.text, "return z") != null);
    try testing.expect(std.mem.find(u8, sym.text, "def gamma") == null);
    try testing.expect(std.mem.find(u8, sym.text, "def alpha") == null);

    const match = try runRead(a, testing.io, &.{ "--match", "needle", "-C", "1", py_path });
    try testing.expect(match.ok);
    try testing.expect(std.mem.find(u8, match.text, "7|     def beta") != null);
    try testing.expect(std.mem.find(u8, match.text, "9|         z = y * 2") != null);
    try testing.expect(std.mem.find(u8, match.text, "gamma") == null);

    const ranges = try runRead(a, testing.io, &.{ "--ranges", "1-3,12-13", py_path });
    try testing.expect(ranges.ok);
    try testing.expect(std.mem.find(u8, ranges.text, "1| ") != null);
    try testing.expect(std.mem.find(u8, ranges.text, "  ---") != null);
    try testing.expect(std.mem.find(u8, ranges.text, "12| def gamma():") != null);
}

test "m.patch validates hashes, rejects stale edits with fresh context, and applies multi-hunk updates" {
    var t: Tmp = .init();
    defer t.deinit();
    const a = t.arena.allocator();
    const path = try t.path("code.py");
    const initial = "a = 1\nb = 2\nc = 3\nd = 4\ne = 5\n";
    try t.dir.dir.writeFile(testing.io, .{ .sub_path = "code.py", .data = initial });

    const h2 = lineHash("b = 2");
    const h3 = lineHash("c = 3");
    const h5 = lineHash("e = 5");

    // Unhashed anchor >= 1 is rejected and leaves file untouched.
    const unhashed = try runPatch(a, testing.io, &.{path}, "@ 2\nb = 99\n");
    try testing.expect(!unhashed.ok);
    try testing.expect(std.mem.find(u8, unhashed.text, "requires a #hhhh hash") != null);

    // Wrong hash fails cleanly and leaves file untouched.
    const bad = try runPatch(a, testing.io, &.{path}, "@ 2#0000\nb = 99\n");
    try testing.expect(!bad.ok or std.mem.eql(u8, &h2, "0000"));
    if (!bad.ok) try testing.expect(std.mem.find(u8, bad.text, "Current context:") != null);

    const patch = try std.fmt.allocPrint(a, "@ 2#{s}-3#{s}\nb = 20\n@ +5#{s}\nf = 6\n", .{ &h2, &h3, &h5 });
    const ok = try runPatch(a, testing.io, &.{path}, patch);
    try testing.expect(ok.ok);
    const updated = try Io.Dir.cwd().readFileAlloc(testing.io, path, a, .limited(4096));
    try testing.expectEqualStrings("a = 1\nb = 20\nd = 4\ne = 5\nf = 6\n", updated);

    // @ +0 prepend without hash is still allowed.
    const prepend = try runPatch(a, testing.io, &.{path}, "@ +0\n# header\n");
    try testing.expect(prepend.ok);
    const with_hdr = try Io.Dir.cwd().readFileAlloc(testing.io, path, a, .limited(4096));
    try testing.expect(std.mem.startsWith(u8, with_hdr, "# header\na = 1\n"));
}

test "move patch reuses original lines and validates both ends and destination" {
    var t: Tmp = .init();
    defer t.deinit();
    const a = t.arena.allocator();
    const path = try t.path("move.txt");
    const initial = "one\r\ntwo\r\nthree\r\nfour";
    try t.dir.dir.writeFile(testing.io, .{ .sub_path = "move.txt", .data = initial });
    const move = try std.fmt.allocPrint(a, "@ move 1#{s}-3#{s} after 4#{s}\n", .{ &lineHash("one"), &lineHash("three"), &lineHash("four") });
    for ([_][]const u8{
        try std.fmt.allocPrint(a, "@ move 1#{s}-3#{s} after 4#{s}", .{ &lineHash("one"), &lineHash("two"), &lineHash("four") }),
        try std.fmt.allocPrint(a, "@ move 1#{s}-3#{s} after 4#{s}", .{ &lineHash("one"), &lineHash("three"), &lineHash("two") }),
        try std.fmt.allocPrint(a, "@ move 1#{s}-3#{s} after 2#{s}", .{ &lineHash("one"), &lineHash("three"), &lineHash("two") }),
        try std.mem.concat(a, u8, &.{ move, "unexpected body\n" }),
    }) |bad| {
        try testing.expect(!(try runPatchMode(a, testing.io, &.{path}, bad, true)).ok);
        try testing.expectEqualStrings(initial, try Io.Dir.cwd().readFileAlloc(testing.io, path, a, .limited(4096)));
    }
    try testing.expect((try runPatchMode(a, testing.io, &.{path}, move, true)).ok);
    try testing.expectEqualStrings("four\r\none\r\ntwo\r\nthree", try Io.Dir.cwd().readFileAlloc(testing.io, path, a, .limited(4096)));
    const back = try std.fmt.allocPrint(a, "@ move 2#{s}-4#{s} after 0", .{ &lineHash("one"), &lineHash("three") });
    try testing.expect((try runPatchMode(a, testing.io, &.{path}, back, true)).ok);
    try testing.expectEqualStrings(initial, try Io.Dir.cwd().readFileAlloc(testing.io, path, a, .limited(4096)));
}

test "checked patches verify interior lines and preserve line endings" {
    var t: Tmp = .init();
    defer t.deinit();
    const a = t.arena.allocator();
    const path = try t.path("code.txt");
    const initial = "first\r\nsecond\r\nthird\nlast";
    try t.dir.dir.writeFile(testing.io, .{ .sub_path = "code.txt", .data = initial });

    const h1 = lineHash("first");
    const h2 = lineHash("second");
    const h3 = lineHash("third");
    const range = try std.fmt.allocPrint(a, "@ 1#{s}-3#{s}\nreplacement\n", .{ &h1, &h3 });
    const missing = try runPatchMode(a, testing.io, &.{path}, range, true);
    try testing.expect(!missing.ok);
    try testing.expect(std.mem.find(u8, missing.text, "every changed line") != null);

    const patch = try std.fmt.allocPrint(a, "@ 1#{s},2#{s},3#{s}\nreplacement\n", .{ &h1, &h2, &h3 });
    const changed = "first\r\nupdated\r\nthird\nlast";
    try t.dir.dir.writeFile(testing.io, .{ .sub_path = "code.txt", .data = changed });
    const stale = try runPatchMode(a, testing.io, &.{path}, patch, true);
    try testing.expect(!stale.ok);
    try testing.expect(std.mem.find(u8, stale.text, "anchor mismatch") != null);
    try testing.expectEqualStrings(changed, try Io.Dir.cwd().readFileAlloc(testing.io, path, a, .limited(4096)));

    try t.dir.dir.writeFile(testing.io, .{ .sub_path = "code.txt", .data = initial });
    const applied = try runPatchMode(a, testing.io, &.{path}, patch, true);
    try testing.expect(applied.ok and applied.change != null);
    try testing.expectEqualStrings("replacement\r\nlast", try Io.Dir.cwd().readFileAlloc(testing.io, path, a, .limited(4096)));
}

test "m.grep skips noise dirs, bounds output, and exits ok on zero matches" {
    var t: Tmp = .init();
    defer t.deinit();
    const a = t.arena.allocator();
    const root = try t.path("");
    try t.dir.dir.createDirPath(testing.io, "node_modules");
    try t.dir.dir.writeFile(testing.io, .{ .sub_path = "node_modules/x.js", .data = "TARGET_TOKEN\n" });
    try t.dir.dir.writeFile(testing.io, .{ .sub_path = "app.py", .data = "def run():\n    return TARGET_TOKEN\n" });

    const found = try runGrep(a, testing.io, &.{ "TARGET_TOKEN", root });
    try testing.expect(found.ok);
    try testing.expect(std.mem.find(u8, found.text, "app.py:2:") != null);
    try testing.expect(std.mem.find(u8, found.text, "node_modules") == null);

    const miss = try runGrep(a, testing.io, &.{ "NO_SUCH_THING_XYZ", root });
    try testing.expect(miss.ok);
    try testing.expectEqualStrings("[no matches]", miss.text);
}

test "waterfill preserves small/medium jobs intact and folds only oversized jobs" {
    var t: Tmp = .init();
    defer t.deinit();
    const a = t.arena.allocator();
    const p1 = try t.path("j1");
    const p2 = try t.path("j2");
    const p3 = try t.path("j3");
    try t.dir.dir.writeFile(testing.io, .{ .sub_path = "j1", .data = "SMALL_JOB_OK\n" });
    var med: std.ArrayList(u8) = .empty;
    for (0..30) |i| try med.print(a, "MED_LINE_{d:02} aaaaaaaaaaaaaaaa\n", .{i});
    try t.dir.dir.writeFile(testing.io, .{ .sub_path = "j2", .data = med.items });
    var huge: std.ArrayList(u8) = .empty;
    try huge.appendSlice(a, "HUGE_START\n");
    for (0..400) |i| try huge.print(a, "HUGE_MID_{d:03} bbbbbbbbbbbbbbbbbbbbbbbb\n", .{i});
    try huge.appendSlice(a, "HUGE_END\n");
    try t.dir.dir.writeFile(testing.io, .{ .sub_path = "j3", .data = huge.items });

    // Limit = 4096: j1 (~13B) + j2 (~900B) both stay 100% intact; j3 (~15KB) folds to ~3180B.
    const r = try runWaterfill(a, testing.io, &.{ "4096", p1, p2, p3 });
    try testing.expect(r.ok);
    try testing.expect(std.mem.find(u8, r.text, "SMALL_JOB_OK\n") != null);
    try testing.expect(std.mem.find(u8, r.text, "MED_LINE_00") != null);
    try testing.expect(std.mem.find(u8, r.text, "MED_LINE_29") != null);
    try testing.expect(std.mem.find(u8, r.text, "HUGE_START\n") != null);
    try testing.expect(std.mem.find(u8, r.text, "HUGE_END\n") != null);
    // Strictly within the 4096-byte budget (markers + newlines included).
    try testing.expect(r.text.len <= 4096);

    // Many jobs where fair share < 256 still stays strictly within limit.
    var many_args: std.ArrayList([]const u8) = .empty;
    try many_args.append(a, "2048");
    const big_line: [300]u8 = @splat('x');
    for (0..30) |i| {
        const name = try std.fmt.allocPrint(a, "m{d}", .{i});
        try t.dir.dir.writeFile(testing.io, .{ .sub_path = name, .data = &big_line });
        try many_args.append(a, try t.path(name));
    }
    const r_many = try runWaterfill(a, testing.io, many_args.items);
    try testing.expect(r_many.ok);
    try testing.expect(r_many.text.len <= 2048);
}
