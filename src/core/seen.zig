//! Files the model read through sairen's own tools, and what changed
//! in them since. Another agent or an editor can move a file under the
//! model; the next request it was going to make anyway then carries a
//! diff of the lines it read, rather than spending a turn rereading.
//!
//! Only native reads (and a whole file the model wrote) start tracking,
//! because a `cat` inside a script isn't something sairen can honestly
//! claim to know about. The worker that ran the tool reports a digest of
//! the file as it then was, and the agent keeps a baseline only when the
//! bytes it reads back match that digest: scripts can write to the
//! progress pipe too, and a forged report mustn't talk the agent, which
//! isn't sandboxed, into quoting a file the script couldn't see.
//! Baselines live in memory for one conversation. Nothing here writes to
//! disk, and a resumed, compacted or model-switched conversation starts
//! without them, since the model no longer holds the reads either.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const change_mod = @import("../tools/change.zig");
const secrets = @import("../ui/secrets.zig");
const Seen = @This();
const Str = []const u8;

/// The most recently used files, so checking them stays a handful of
/// stats however long a session runs.
const max_files = 48;
/// A baseline past this isn't kept; the file still earns a reread note.
const max_baseline = 512 * 1024;
const max_kept = 8 * 1024 * 1024;
const max_ranges = 16;
/// Diff bytes for one file, and for one request. Past either, rereading
/// the part that matters is cheaper than carrying the change.
const max_diff = 4 * 1024;
const max_note = 12 * 1024;
const context = 3;
/// Line pairs the exact diff will consider before it looks for an anchor
/// line to split on instead.
const max_table = 4 * 1024 * 1024;

/// Lines the model saw, 0-based and half open.
const Range = struct { from: usize, to: usize };

const Entry = struct {
    path: []u8,
    /// The baseline, or null when no bytes may be quoted back: the file
    /// is large, binary, an env file, or holds a value secrets hides.
    text: ?[]u8 = null,
    digest: ?[64]u8 = null,
    stat: Io.File.Stat,
    whole: bool = false,
    ranges: [max_ranges]Range = undefined,
    count: usize = 0,
};

gpa: ?Allocator = null,
io: ?Io = null,
entries: std.ArrayList(Entry) = .empty,
/// Changes found before a tool call. They can't ride the history there,
/// between a call and its result, so they wait for the next note.
pending: std.ArrayList(u8) = .empty,

pub fn clear(s: *Seen) void {
    const gpa = s.gpa orelse return;
    for (s.entries.items) |entry| {
        gpa.free(entry.path);
        if (entry.text) |text| gpa.free(text);
    }
    s.entries.clearRetainingCapacity();
    s.pending.clearRetainingCapacity();
}

pub fn deinit(s: *Seen) void {
    const gpa = s.gpa orelse return;
    s.clear();
    s.entries.deinit(gpa);
    s.pending.deinit(gpa);
}

// -- What the script's worker sends -------------------------------------------

fn digestOf(bytes: Str) [64]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}

/// `seen`, pid, depth, kind, first and last line read, the digest of the
/// whole file (or `-` when it's too large to keep), then the canonical
/// path in base64, since a path may hold the tabs that separate fields.
/// Null for anything that isn't a plain regular file worth following.
pub fn report(arena: Allocator, io: Io, change: change_mod.Change, depth: u8) !?Str {
    const dir = Io.Dir.cwd();
    const stat = dir.statFile(io, change.path, .{}) catch return null;
    if (stat.kind != .file) return null;
    const path = dir.realPathFileAlloc(io, change.path, arena) catch return null;
    if (path.len > 2000 or !std.unicode.utf8ValidateSlice(path) or
        std.mem.findScalar(u8, path, 0) != null) return null;
    var digest: Str = "-";
    if (stat.size <= max_baseline) {
        const bytes = dir.readFileAlloc(io, change.path, arena, .limited(max_baseline)) catch return null;
        // A write knows exactly what it put there. Anything else means
        // the file already moved, and claiming it would swallow that.
        if (change.kind == .write and !std.mem.eql(u8, bytes, change.new)) return null;
        digest = try arena.dupe(u8, &digestOf(bytes));
    }
    const encoder = std.base64.standard.Encoder;
    const encoded = try arena.alloc(u8, encoder.calcSize(path.len));
    const line = try std.fmt.allocPrint(arena, "seen\t{d}\t{d}\t{t}\t{d}\t{d}\t{s}\t{s}", .{
        @import("platform").linux.getpid(),
        depth,
        change.kind,
        if (change.kind == .read) change.line else 0,
        if (change.kind == .read) change.end else 0,
        digest,
        encoder.encode(encoded, path),
    });
    return if (line.len <= 3500) line else null;
}

// -- What the agent keeps -----------------------------------------------------

/// Anything that isn't well formed, or doesn't hash to the digest the
/// worker reported, is ignored.
pub fn observe(s: *Seen, line: Str, own: u8) void {
    s.observed(line, own) catch {};
}

fn observed(s: *Seen, line: Str, own: u8) !void {
    const gpa = s.gpa orelse return;
    const io = s.io orelse return;
    var fields = std.mem.splitScalar(u8, line, '\t');
    if (!std.mem.eql(u8, fields.first(), "seen")) return;
    _ = std.fmt.parseInt(u32, fields.next() orelse return, 10) catch return;
    if ((std.fmt.parseInt(u8, fields.next() orelse return, 10) catch return) != own) return;
    const kind = std.meta.stringToEnum(change_mod.Kind, fields.next() orelse return) orelse return;
    const first = std.fmt.parseInt(usize, fields.next() orelse return, 10) catch return;
    const last = std.fmt.parseInt(usize, fields.next() orelse return, 10) catch return;
    const wanted = fields.next() orelse return;
    const encoded = fields.next() orelse return;
    if (fields.next() != null or first > 10_000_000 or last > 10_000_000) return;
    if (kind == .read and (first == 0 or last + 1 < first or last -| first > 10_000)) return;

    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const decoder = std.base64.standard.Decoder;
    const path = try arena.alloc(u8, decoder.calcSizeForSlice(encoded) catch return);
    decoder.decode(path, encoded) catch return;
    if (!std.fs.path.isAbsolute(path) or path.len > 2000 or
        !std.unicode.utf8ValidateSlice(path) or std.mem.findScalar(u8, path, 0) != null) return;

    var at: ?usize = null;
    for (s.entries.items, 0..) |entry, i| if (std.mem.eql(u8, entry.path, path)) {
        at = i;
    };
    // An edit alone doesn't start tracking: the model may never have read
    // the rest of the file, and a rename doesn't even show it the change.
    if (kind == .edit and at == null) return;

    const dir = Io.Dir.cwd();
    const stat = dir.statFile(io, path, .{}) catch return;
    if (stat.kind != .file) return;
    var bytes: ?Str = null;
    var digest: ?[64]u8 = null;
    if (std.mem.eql(u8, wanted, "-")) {
        if (stat.size <= max_baseline) return;
    } else {
        if (wanted.len != 64 or stat.size > max_baseline) return;
        bytes = dir.readFileAlloc(io, path, arena, .limited(max_baseline)) catch return;
        digest = digestOf(bytes.?);
        if (!std.mem.eql(u8, &digest.?, wanted)) return;
    }

    if (at) |i| {
        // Most recently used last, which is also the eviction order.
        const entry = s.entries.orderedRemove(i);
        try s.entries.append(gpa, entry);
    } else {
        if (s.entries.items.len == max_files) s.drop(0);
        try s.entries.append(gpa, .{ .path = try gpa.dupe(u8, path), .stat = stat });
    }
    const entry = &s.entries.items[s.entries.items.len - 1];
    entry.stat = stat;
    entry.digest = digest;
    const quotable = bytes != null and !secrets.envFile(path) and isText(bytes.?) and !hidden(arena, bytes.?);
    switch (kind) {
        .read, .write => {
            s.setText(entry, if (quotable) bytes else null);
            if (kind == .write) {
                entry.whole = true;
                entry.count = 0;
            } else if (bytes != null and first == 1 and last >= lineCount(bytes.?)) {
                entry.whole = true;
                entry.count = 0;
            } else if (last >= first) {
                addRange(entry, .{ .from = first - 1, .to = last });
            }
        },
        .edit => {
            // The model's own edit moves the baseline instead of coming
            // back as a diff. Its lines join what the model has seen, and
            // the ranges around them move with the change.
            if (entry.text) |old| if (quotable) {
                if (differ(arena, old, bytes.?)) |d| {
                    shiftRanges(entry, d.runs);
                    for (d.runs) |run| if (run.new_len > 0)
                        addRange(entry, .{ .from = run.new, .to = run.new + run.new_len });
                } else |_| {}
            };
            if (entry.text != null) s.setText(entry, if (quotable) bytes else null);
        },
    }
    while (s.kept() > max_kept and s.entries.items.len > 1) s.drop(0);
}

fn kept(s: *const Seen) usize {
    var total: usize = 0;
    for (s.entries.items) |entry| if (entry.text) |text| {
        total += text.len;
    };
    return total;
}

fn drop(s: *Seen, at: usize) void {
    const entry = s.entries.orderedRemove(at);
    s.gpa.?.free(entry.path);
    if (entry.text) |text| s.gpa.?.free(text);
}

fn setText(s: *Seen, entry: *Entry, bytes: ?Str) void {
    if (entry.text) |old| s.gpa.?.free(old);
    entry.text = if (bytes) |text| s.gpa.?.dupe(u8, text) catch null else null;
}

fn isText(bytes: Str) bool {
    return std.mem.findScalar(u8, bytes, 0) == null and std.unicode.utf8ValidateSlice(bytes);
}

/// Whether quoting these bytes would say more than the read did. The read
/// path scrubs known values, so a baseline that holds one stays unquoted.
fn hidden(arena: Allocator, bytes: Str) bool {
    const clean = secrets.scrub(arena, bytes) catch return true;
    return !std.mem.eql(u8, clean, bytes);
}

fn lineCount(bytes: Str) usize {
    if (bytes.len == 0) return 0;
    return std.mem.countScalar(u8, bytes, '\n') + @intFromBool(!std.mem.endsWith(u8, bytes, "\n"));
}

fn normalize(entry: *Entry, ranges: []Range) void {
    std.mem.sort(Range, ranges, {}, struct {
        fn less(_: void, a: Range, b: Range) bool {
            return a.from < b.from;
        }
    }.less);
    var count: usize = 0;
    for (ranges) |range| {
        if (range.from >= range.to) continue;
        if (count > 0 and range.from <= ranges[count - 1].to) {
            ranges[count - 1].to = @max(ranges[count - 1].to, range.to);
        } else {
            ranges[count] = range;
            count += 1;
        }
    }
    // Past the limit the narrowest read goes, rather than a wider one
    // the model is more likely to be relying on.
    while (count > max_ranges) {
        var narrow: usize = 0;
        for (ranges[0..count], 0..) |range, i|
            if (range.to - range.from < ranges[narrow].to - ranges[narrow].from) {
                narrow = i;
            };
        std.mem.copyForwards(Range, ranges[narrow .. count - 1], ranges[narrow + 1 .. count]);
        count -= 1;
    }
    @memcpy(entry.ranges[0..count], ranges[0..count]);
    entry.count = count;
}

fn addRange(entry: *Entry, range: Range) void {
    if (entry.whole) return;
    var ranges: [max_ranges + 1]Range = undefined;
    @memcpy(ranges[0..entry.count], entry.ranges[0..entry.count]);
    ranges[entry.count] = range;
    normalize(entry, ranges[0 .. entry.count + 1]);
}

// -- Checking, before a request that's happening anyway ------------------------

/// Note what's changed now, for a note the history can't take yet.
pub fn stash(s: *Seen, cwd: Str) void {
    const gpa = s.gpa orelse return;
    if (s.entries.items.len == 0) return;
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const found = s.collect(state.allocator(), cwd) catch return;
    s.pending.appendSlice(gpa, found) catch {};
}

/// The note for the next request, or null when nothing changed. It costs
/// no turn of its own, and an unchanged session pays one stat per file.
pub fn note(s: *Seen, arena: Allocator, cwd: Str) !?Str {
    const found = if (s.entries.items.len == 0) "" else try s.collect(arena, cwd);
    if (s.pending.items.len == 0 and found.len == 0) return null;
    const text = try std.mem.concat(arena, u8, &.{
        "[cinnamon: files changed on disk since you read them. Trust this over what you read earlier; a diff below covers only the lines you read, with a little context.]\n",
        s.pending.items,
        found,
    });
    s.pending.clearRetainingCapacity();
    return text;
}

fn shown(cwd: Str, path: Str) Str {
    if (cwd.len > 1 and std.mem.startsWith(u8, path, cwd) and path.len > cwd.len and (path[cwd.len] == '/' or path[cwd.len] == '\\'))
        return path[cwd.len + 1 ..];
    return path;
}

fn reread(out: *std.ArrayList(u8), arena: Allocator, path: Str, why: Str) !void {
    try out.print(arena, "{f} changed{s}; reread the parts you need before relying on it.\n", .{ std.json.fmt(path, .{}), why });
}

fn sameStat(a: Io.File.Stat, b: Io.File.Stat) bool {
    return a.inode == b.inode and a.size == b.size and
        a.mtime.nanoseconds == b.mtime.nanoseconds and a.ctime.nanoseconds == b.ctime.nanoseconds;
}

fn collect(s: *Seen, arena: Allocator, cwd: Str) !Str {
    const io = s.io orelse return "";
    var out: std.ArrayList(u8) = .empty;
    var budget = max_note -| s.pending.items.len;
    var learned = false;
    var at: usize = 0;
    next: while (at < s.entries.items.len) {
        const entry = &s.entries.items[at];
        const path = shown(cwd, entry.path);
        const dir = Io.Dir.cwd();
        const stat = dir.statFile(io, entry.path, .{}) catch |err| {
            if (err == error.FileNotFound) {
                try out.print(arena, "{f} was deleted since you read it.\n", .{std.json.fmt(path, .{})});
            } else try reread(&out, arena, path, " and can't be read now");
            s.drop(at);
            continue :next;
        };
        if (stat.kind != .file) {
            try reread(&out, arena, path, " and isn't a regular file now");
            s.drop(at);
            continue :next;
        }
        at += 1;
        if (sameStat(stat, entry.stat)) continue;
        entry.stat = stat;
        if (stat.size > max_baseline) {
            entry.digest = null;
            s.setText(entry, null);
            try reread(&out, arena, path, " and is too large to diff");
            continue;
        }
        const bytes = dir.readFileAlloc(io, entry.path, arena, .limited(max_baseline)) catch {
            s.setText(entry, null);
            entry.digest = null;
            try reread(&out, arena, path, " and can't be read now");
            continue;
        };
        const digest = digestOf(bytes);
        if (entry.digest) |was| if (std.mem.eql(u8, &was, &digest)) continue;
        entry.digest = digest;
        const old = entry.text orelse {
            try reread(&out, arena, path, "");
            continue;
        };
        if (!isText(bytes)) {
            s.setText(entry, null);
            try reread(&out, arena, path, " and isn't plain text now");
            continue;
        }
        // Values may have arrived since the read, in this file or in an
        // env file that names them.
        if (!learned) {
            learned = true;
            secrets.learn(arena, "") catch {};
        }
        if (hidden(arena, old) or hidden(arena, bytes)) {
            s.setText(entry, null);
            try reread(&out, arena, path, "");
            continue;
        }
        const d = try differ(arena, old, bytes);
        if (d.runs.len == 0) {
            try out.print(arena, "{f} changed only in its final newline.\n", .{std.json.fmt(path, .{})});
            s.setText(entry, bytes);
            continue;
        }
        const seen_runs = try arena.alloc(bool, d.runs.len);
        var mine: usize = 0;
        for (d.runs, seen_runs) |run, *flag| {
            flag.* = entry.whole or touches(entry.ranges[0..entry.count], run);
            mine += @intFromBool(flag.*);
        }
        if (mine == 0) {
            shiftRanges(entry, d.runs);
            s.setText(entry, bytes);
            try out.print(arena, "{f} changed outside the lines you read, so its line numbers may have moved; reread before editing it.\n", .{std.json.fmt(path, .{})});
            continue;
        }
        // Before the baseline moves: the diff's lines borrow it.
        const diff = try render(arena, d, seen_runs);
        shiftRanges(entry, d.runs);
        s.setText(entry, bytes);
        if (diff.len > max_diff or diff.len > budget) {
            try reread(&out, arena, path, " too much to show as a diff");
            continue;
        }
        budget -= diff.len;
        try out.print(arena, "{f} changed:\n{s}", .{ std.json.fmt(path, .{}), diff });
        if (mine < d.runs.len)
            try out.print(arena, "{f} also changed outside the lines you read.\n", .{std.json.fmt(path, .{})});
    }
    return out.items;
}

fn touches(ranges: []const Range, run: Run) bool {
    for (ranges) |range| {
        if (run.old_len == 0) {
            if (range.from <= run.old and run.old <= range.to) return true;
        } else if (run.old < range.to and range.from < run.old + run.old_len) return true;
    }
    return false;
}

/// Where an old line position sits after the change. A range keeps the
/// lines a change put in it, so its start doesn't step over an insertion
/// there and its end does.
fn mapped(at: usize, runs: []const Run, side: enum { start, end }) usize {
    var delta: isize = 0;
    for (runs) |run| {
        if (run.old_len == 0) {
            if (run.old < at or (run.old == at and side == .end)) delta += @intCast(run.new_len);
            continue;
        }
        if (run.old + run.old_len <= at) {
            delta += @as(isize, @intCast(run.new_len)) - @as(isize, @intCast(run.old_len));
            continue;
        }
        if (run.old < at or (run.old == at and side == .start))
            return if (side == .start) run.new else run.new + run.new_len;
        break;
    }
    return @intCast(@as(isize, @intCast(at)) + delta);
}

fn shiftRanges(entry: *Entry, runs: []const Run) void {
    if (entry.whole) return;
    var ranges: [max_ranges]Range = undefined;
    for (entry.ranges[0..entry.count], ranges[0..entry.count]) |range, *moved|
        moved.* = .{ .from = mapped(range.from, runs, .start), .to = mapped(range.to, runs, .end) };
    normalize(entry, ranges[0..entry.count]);
}

// -- The line diff --------------------------------------------------------------
// The tree's other diffs don't fit: `/diff` asks Git, which needs a
// repository and a file on disk, and ui/line_diff.zig only marks which
// words of a replaced line changed. This one works on two texts in
// memory. Shared ends go first, since most changes are small, and a
// middle too large for the exact table splits on a line that appears
// once in each text, which code has plenty of. A middle with no such
// line comes back as one replacement, and the caps above turn that into
// a reread note rather than a guess.

const Run = struct { old: usize, old_len: usize, new: usize, new_len: usize };
const Diff = struct { old: []Str, new: []Str, runs: []Run };

fn linesOf(arena: Allocator, text: Str) ![]Str {
    if (text.len == 0) return &.{};
    const body = if (std.mem.endsWith(u8, text, "\n")) text[0 .. text.len - 1] else text;
    var lines: std.ArrayList(Str) = .empty;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |line| try lines.append(arena, line);
    return lines.items;
}

fn differ(arena: Allocator, old: Str, new: Str) !Diff {
    const olds = try linesOf(arena, old);
    const news = try linesOf(arena, new);
    var runs: std.ArrayList(Run) = .empty;
    try emit(arena, &runs, olds, news, 0, olds.len, 0, news.len);
    return .{ .old = olds, .new = news, .runs = runs.items };
}

fn emit(arena: Allocator, runs: *std.ArrayList(Run), old: []Str, new: []Str, o0: usize, o1: usize, n0: usize, n1: usize) !void {
    var a = o0;
    var b = n0;
    var ae = o1;
    var be = n1;
    while (a < ae and b < be and std.mem.eql(u8, old[a], new[b])) {
        a += 1;
        b += 1;
    }
    while (ae > a and be > b and std.mem.eql(u8, old[ae - 1], new[be - 1])) {
        ae -= 1;
        be -= 1;
    }
    if (a == ae or b == be) {
        if (a != ae or b != be) try runs.append(arena, .{ .old = a, .old_len = ae - a, .new = b, .new_len = be - b });
        return;
    }
    if ((ae - a) * (be - b) <= max_table) return exact(arena, runs, old, new, a, ae, b, be);
    if (try anchor(arena, old, new, a, ae, b, be)) |at| {
        try emit(arena, runs, old, new, a, at.old, b, at.new);
        return emit(arena, runs, old, new, at.old + 1, ae, at.new + 1, be);
    }
    try runs.append(arena, .{ .old = a, .old_len = ae - a, .new = b, .new_len = be - b });
}

/// A line unique to each side, nearest the middle, so the recursion
/// stays shallow.
const Anchor = struct { old: usize, new: usize };

fn anchor(arena: Allocator, old: []Str, new: []Str, a: usize, ae: usize, b: usize, be: usize) !?Anchor {
    const olds = try unique(arena, old, a, ae);
    const news = try unique(arena, new, b, be);
    var best: ?Anchor = null;
    const middle = (a + ae) / 2;
    for (a..ae) |i| {
        const hash = std.hash.Wyhash.hash(0, old[i]);
        if ((olds.get(hash) orelse null) != i) continue;
        const j = (news.get(hash) orelse null) orelse continue;
        if (!std.mem.eql(u8, old[i], new[j])) continue;
        if (best == null or (i -| middle) + (middle -| i) < (best.?.old -| middle) + (middle -| best.?.old))
            best = .{ .old = i, .new = j };
    }
    return best;
}

fn unique(arena: Allocator, lines: []Str, from: usize, to: usize) !std.AutoHashMapUnmanaged(u64, ?usize) {
    var map: std.AutoHashMapUnmanaged(u64, ?usize) = .empty;
    for (from..to) |i| {
        const slot = try map.getOrPut(arena, std.hash.Wyhash.hash(0, lines[i]));
        slot.value_ptr.* = if (slot.found_existing) null else i;
    }
    return map;
}

/// Longest common subsequence over hashed lines, walked back into runs.
fn exact(arena: Allocator, runs: *std.ArrayList(Run), old: []Str, new: []Str, a: usize, ae: usize, b: usize, be: usize) !void {
    const n = ae - a;
    const m = be - b;
    const hashes = try arena.alloc(u64, n + m);
    for (old[a..ae], hashes[0..n]) |line, *hash| hash.* = std.hash.Wyhash.hash(0, line);
    for (new[b..be], hashes[n..]) |line, *hash| hash.* = std.hash.Wyhash.hash(0, line);
    const same = struct {
        fn f(h: []u64, olds: []Str, news: []Str, a0: usize, b0: usize, n0: usize, i: usize, j: usize) bool {
            return h[i] == h[n0 + j] and std.mem.eql(u8, olds[a0 + i], news[b0 + j]);
        }
    }.f;
    const table = try arena.alloc(u32, (n + 1) * (m + 1));
    @memset(table, 0);
    const at = struct {
        fn f(w: usize, i: usize, j: usize) usize {
            return i * w + j;
        }
    }.f;
    for (0..n) |i| for (0..m) |j| {
        table[at(m + 1, i + 1, j + 1)] = if (same(hashes, old, new, a, b, n, i, j))
            table[at(m + 1, i, j)] + 1
        else
            @max(table[at(m + 1, i, j + 1)], table[at(m + 1, i + 1, j)]);
    };
    var steps: std.ArrayList(enum { keep, drop, add }) = .empty;
    var i = n;
    var j = m;
    while (i > 0 or j > 0) {
        if (i > 0 and j > 0 and same(hashes, old, new, a, b, n, i - 1, j - 1)) {
            try steps.append(arena, .keep);
            i -= 1;
            j -= 1;
        } else if (j > 0 and (i == 0 or table[at(m + 1, i, j - 1)] >= table[at(m + 1, i - 1, j)])) {
            try steps.append(arena, .add);
            j -= 1;
        } else {
            try steps.append(arena, .drop);
            i -= 1;
        }
    }
    var o = a;
    var p = b;
    var k = steps.items.len;
    while (k > 0) {
        if (steps.items[k - 1] == .keep) {
            o += 1;
            p += 1;
            k -= 1;
            continue;
        }
        var run: Run = .{ .old = o, .old_len = 0, .new = p, .new_len = 0 };
        while (k > 0 and steps.items[k - 1] != .keep) : (k -= 1) switch (steps.items[k - 1]) {
            .drop => run.old_len += 1,
            .add => run.new_len += 1,
            .keep => unreachable,
        };
        o += run.old_len;
        p += run.new_len;
        try runs.append(arena, run);
    }
}

/// Unified hunks for the runs flagged as seen. Context never crosses a
/// run that wasn't seen, so an unseen change can't slip in as context.
fn render(arena: Allocator, d: Diff, seen_runs: []const bool) !Str {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < d.runs.len) {
        if (!seen_runs[i]) {
            i += 1;
            continue;
        }
        var j = i;
        while (j + 1 < d.runs.len and seen_runs[j + 1] and
            d.runs[j + 1].old - (d.runs[j].old + d.runs[j].old_len) <= 2 * context) j += 1;
        const first = d.runs[i];
        const last = d.runs[j];
        const before = @min(context, first.old - if (i > 0) d.runs[i - 1].old + d.runs[i - 1].old_len else 0);
        const after = @min(context, (if (j + 1 < d.runs.len) d.runs[j + 1].old else d.old.len) - (last.old + last.old_len));
        const old_from = first.old - before;
        const new_from = first.new - before;
        const old_len = last.old + last.old_len + after - old_from;
        const new_len = last.new + last.new_len + after - new_from;
        try out.print(arena, "@@ -{d},{d} +{d},{d} @@\n", .{
            if (old_len == 0) old_from else old_from + 1, old_len,
            if (new_len == 0) new_from else new_from + 1, new_len,
        });
        for (i..j + 1) |k| {
            const run = d.runs[k];
            const from = if (k == i) old_from else d.runs[k - 1].old + d.runs[k - 1].old_len;
            for (d.old[from..run.old]) |line| try appendLine(&out, arena, ' ', line);
            for (d.old[run.old .. run.old + run.old_len]) |line| try appendLine(&out, arena, '-', line);
            for (d.new[run.new .. run.new + run.new_len]) |line| try appendLine(&out, arena, '+', line);
        }
        for (d.old[last.old + last.old_len .. last.old + last.old_len + after]) |line|
            try appendLine(&out, arena, ' ', line);
        i = j + 1;
    }
    return out.items;
}

fn appendLine(out: *std.ArrayList(u8), arena: Allocator, sign: u8, line: Str) !void {
    try out.append(arena, sign);
    try out.appendSlice(arena, std.mem.trimEnd(u8, line, "\r"));
    try out.append(arena, '\n');
}

test "the diff finds small changes, however far apart they sit" {
    const t = std.testing;
    var state: std.heap.ArenaAllocator = .init(t.allocator);
    defer state.deinit();
    const a = state.allocator();

    const d = try differ(a, "one\ntwo\nthree\nfour\n", "one\n2\nthree\nfour\nfive\n");
    try t.expectEqual(2, d.runs.len);
    try t.expectEqual(Run{ .old = 1, .old_len = 1, .new = 1, .new_len = 1 }, d.runs[0]);
    try t.expectEqual(Run{ .old = 4, .old_len = 0, .new = 4, .new_len = 1 }, d.runs[1]);
    const text = try render(a, d, &.{ true, false });
    try t.expect(std.mem.find(u8, text, "-two\n+2\n") != null);
    try t.expect(std.mem.find(u8, text, "five") == null);
    // A deletion and a file that only lost its final newline.
    try t.expectEqual(1, (try differ(a, "x\ny\nz\n", "x\nz\n")).runs.len);
    try t.expectEqual(0, (try differ(a, "x\ny\n", "x\ny")).runs.len);

    // Thousands of unchanged lines between two edits don't turn them
    // into one huge replacement.
    var old: std.ArrayList(u8) = .empty;
    var new: std.ArrayList(u8) = .empty;
    for (0..4000) |i| {
        try old.print(a, "line {d}\n", .{i});
        try new.print(a, "{s} {d}\n", .{ if (i == 10 or i == 3990) "changed" else "line", i });
    }
    const far = try differ(a, old.items, new.items);
    try t.expectEqual(2, far.runs.len);
    try t.expectEqual(10, far.runs[0].old);
    try t.expectEqual(3990, far.runs[1].old);
}

test "only a report that hashes to the file starts tracking it" {
    const t = std.testing;
    var state: std.heap.ArenaAllocator = .init(t.allocator);
    defer state.deinit();
    const a = state.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.txt", .data = "one\ntwo\nthree\n" });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const path = try std.fs.path.join(a, &.{ root, "a.txt" });

    var s: Seen = .{ .gpa = t.allocator, .io = t.io };
    defer s.deinit();
    // A script writing to the progress pipe doesn't know the digest.
    const encoder = std.base64.standard.Encoder;
    const encoded = try a.alloc(u8, encoder.calcSize(path.len));
    const zeros: [64]u8 = @splat('0');
    s.observe(try std.fmt.allocPrint(a, "seen\t1\t0\tread\t1\t3\t{s}\t{s}", .{
        &zeros, encoder.encode(encoded, path),
    }), 0);
    s.observe("seen\t1\t0\tread\t1\t3", 0);
    s.observe("nonsense", 0);
    try t.expectEqual(0, s.entries.items.len);

    s.observe((try report(a, t.io, .{ .kind = .read, .path = path, .line = 1, .end = 3 }, 0)).?, 0);
    try t.expectEqual(1, s.entries.items.len);
    try t.expect(try s.note(a, root) == null);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.txt", .data = "one\n2\nthree\n" });
    const text = (try s.note(a, root)).?;
    try t.expect(std.mem.find(u8, text, "\"a.txt\" changed:\n@@ -1,3 +1,3 @@\n one\n-two\n+2\n three\n") != null);
    // Said once: the baseline moved with the note.
    try t.expect(try s.note(a, root) == null);
}
