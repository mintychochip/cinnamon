//! `m.find`: the `quant` experiment's source search, ported from
//! github.com/mintychochip/quant at 15683d9 rather than reinvented.
//! Quant is Go and cinnamon links nothing beyond the Zig standard library,
//! so the algorithms travel without the language: exact cosine search
//! over a bounded heap (`index.go`, `vector.go`), hashed TF-IDF vectors
//! in two banks of buckets (`search/embedding.go`), window chunking
//! (`search/source.go`), and the scoped in-memory snapshot that ties
//! them together (`search/memory.go`). The parity test below pins the
//! scores the Go original prints for the same fixture.
//!
//! The snapshot is the right half of quant for a coding agent, and the
//! rest stays behind on purpose. A tool worker lives for one script
//! function, so the e-means partitions would train on every call to
//! save part of a scan that costs less than the training would; quant's
//! own in-memory path already builds a flat index for the same reason. Its disk snapshot
//! amortizes the build instead, but an agent edits between searches,
//! and a hit quoting the file as it used to be is worse than a rebuild
//! that costs tens of milliseconds. Product quantization isn't used by
//! quant's source search at all. All queries in one call therefore
//! share one build of the current tree, which is where the latency goes.
//!
//! Two deviations are worth naming. Quant splits Go files at
//! declarations with `go/parser`; without one, Go gets the same windows
//! as everything else. And the standard library has no Unicode tables,
//! so the tokenizer classifies ASCII and Latin-1 exactly and treats
//! other non-space codepoints as lowercase letters, where Go would
//! find case boundaries and digits. Vectors capture lexical similarity,
//! not learned semantics, exactly as quant's own package comment says:
//! synonyms don't match, and hash collisions in 510 buckets mean a
//! nonsense query still gets low-scoring hits.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const tools = @import("tools.zig");

pub const usage = "m.find [-k N] 'QUERY' ['QUERY' ...]";

// Quant's constants, unchanged. Two banks of buckets make a collision in
// one bank only a partial match, and the last coordinate is reserved for
// chunks with no words in either text or path.
const bank_size = 255;
const dimensions = 2 * bank_size + 1;
const max_file_bytes: usize = 1 << 20;
const max_chunk_bytes: usize = 4096;
const max_chunk_lines: usize = 60;

// cinnamon's bounds, which quant leaves to its caller. The file count
// matches m.grep's; the byte and chunk caps keep the vectors of a huge
// or line-dense tree from dwarfing the worker, and hitting any of them
// says so in the output rather than quietly searching a prefix.
const max_files: usize = 4000;
const max_total_bytes: usize = 64 * 1024 * 1024;
const max_chunks: usize = 32768;
const max_queries: usize = 8;
const max_k: usize = 20;
const default_k: usize = 6;
const max_output_bytes: usize = 24 * 1024;
const max_name_bytes: usize = 80;
const max_git_list_bytes = 16 * 1024 * 1024;
const max_git_error_bytes = 64 * 1024;
const git_wait_s = 10;

// -- The vector index (quant's index.go and vector.go, flat) ----------------

/// An immutable flat snapshot. Items are held in canonical ID order,
/// independent of input order, and the vectors themselves aren't
/// copied: they belong to the arena and must not change underneath it.
pub const Index = struct {
    dim: usize,
    ids: []const []const u8,
    data: []const []const f32,
    scales: []const f64,

    pub const Item = struct { id: []const u8, vector: []const f32 };
    pub const Match = struct { id: []const u8, score: f64 };

    pub fn init(arena: Allocator, items: []const Item) !Index {
        if (items.len == 0) return error.EmptyCorpus;
        const dim = items[0].vector.len;
        if (dim != 0 and items.len > std.math.maxInt(usize) / dim) return error.Dimension;
        const order = try arena.alloc(usize, items.len);
        for (order, 0..) |*at, i| at.* = i;
        std.mem.sort(usize, order, items, struct {
            fn less(all: []const Item, a: usize, b: usize) bool {
                return std.mem.lessThan(u8, all[a].id, all[b].id);
            }
        }.less);
        const ids = try arena.alloc([]const u8, items.len);
        const data = try arena.alloc([]const f32, items.len);
        const scales = try arena.alloc(f64, items.len);
        for (order, 0..) |pos, i| {
            const item = items[pos];
            if (item.id.len == 0 or (i > 0 and std.mem.eql(u8, ids[i - 1], item.id)))
                return error.DuplicateId;
            if (item.vector.len != dim) return error.Dimension;
            scales[i] = try inverseNorm(item.vector);
            data[i] = item.vector;
            ids[i] = item.id;
        }
        return .{ .dim = dim, .ids = ids, .data = data, .scales = scales };
    }

    /// The best k matches by cosine similarity, ties broken by ascending
    /// ID. The scan is exact, and a bounded heap keeps only the winners.
    pub fn search(idx: Index, arena: Allocator, query: []const f32, wanted: usize) ![]Match {
        if (wanted == 0) return error.InvalidK;
        if (query.len != idx.dim) return error.Dimension;
        const scale = try inverseNorm(query);
        const k = @min(wanted, idx.ids.len);
        var hits: std.ArrayList(Match) = .empty;
        for (idx.ids, 0..) |id, i| {
            const m: Match = .{
                .id = id,
                .score = clampCosine(dot(query, idx.data[i]) * scale * idx.scales[i]),
            };
            if (hits.items.len < k) {
                try hits.append(arena, m);
                if (hits.items.len == k) {
                    var j = k / 2;
                    while (j > 0) {
                        j -= 1;
                        siftDown(hits.items, j);
                    }
                }
            } else if (rank(m, hits.items[0]) < 0) {
                hits.items[0] = m;
                siftDown(hits.items, 0);
            }
        }
        std.mem.sort(Match, hits.items, {}, struct {
            fn less(_: void, a: Match, b: Match) bool {
                return rank(a, b) < 0;
            }
        }.less);
        return hits.items;
    }
};

fn rank(a: Index.Match, b: Index.Match) i8 {
    if (a.score != b.score) return if (a.score > b.score) -1 else 1;
    return switch (std.mem.order(u8, a.id, b.id)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

/// Keep the worst retained match at the root of a bounded heap.
fn siftDown(hits: []Index.Match, start: usize) void {
    var i = start;
    while (i < hits.len / 2) {
        var child = 2 * i + 1;
        if (child + 1 < hits.len and rank(hits[child + 1], hits[child]) > 0) child += 1;
        if (rank(hits[i], hits[child]) >= 0) return;
        std.mem.swap(Index.Match, &hits[i], &hits[child]);
        i = child;
    }
}

// Internal callers have already checked shape and finiteness.
fn dot(a: []const f32, b: []const f32) f64 {
    var s: f64 = 0;
    for (a, b) |x, y| s += @as(f64, x) * @as(f64, y);
    return s;
}

fn inverseNorm(v: []const f32) !f64 {
    if (v.len == 0) return error.Dimension;
    const s = dot(v, v);
    if (std.math.isNan(s) or std.math.isInf(s)) return error.NonFinite;
    if (s == 0) return error.Zero;
    return 1 / @sqrt(s);
}

fn clampCosine(s: f64) f64 {
    return @max(-1, @min(1, s));
}

// -- Hashed TF-IDF (quant's search/embedding.go) -----------------------------

const Class = enum { other, lower, upper, digit };
const Rune = struct { cp: u21, len: usize, class: Class };

fn decode(text: []const u8, at: usize) Rune {
    const bad: Rune = .{ .cp = 0xFFFD, .len = 1, .class = .other };
    const len = std.unicode.utf8ByteSequenceLength(text[at]) catch return bad;
    if (at + len > text.len) return bad;
    const cp = std.unicode.utf8Decode(text[at .. at + len]) catch return bad;
    return .{ .cp = cp, .len = len, .class = classify(cp) };
}

fn classify(cp: u21) Class {
    if (cp < 128) {
        const c: u8 = @intCast(cp);
        if (std.ascii.isLower(c)) return .lower;
        if (std.ascii.isUpper(c)) return .upper;
        if (std.ascii.isDigit(c)) return .digit;
        return .other;
    }
    if (isSpace(cp)) return .other;
    if (cp >= 0xC0 and cp <= 0xDE and cp != 0xD7) return .upper;
    // Punctuation, symbols and pictures, roughly: Go's tables would draw
    // finer lines inside these blocks, and identifiers rarely go there.
    if (cp == 0xD7 or cp == 0xF7 or (cp >= 0x2000 and cp <= 0x2BFF) or
        (cp >= 0x3000 and cp <= 0x303F) or cp >= 0x1F000) return .other;
    return .lower;
}

/// The codepoints Go's `unicode.IsSpace` accepts.
fn isSpace(cp: u21) bool {
    return switch (cp) {
        '\t', '\n', 0x0B, 0x0C, '\r', ' ', 0x85, 0xA0, 0x1680, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => true,
        0x2000...0x200A => true,
        else => false,
    };
}

fn lower(cp: u21) u21 {
    if (cp < 128) return std.ascii.toLower(@intCast(cp));
    if (cp >= 0xC0 and cp <= 0xDE and cp != 0xD7) return cp + 32;
    return cp;
}

/// Quant's term splitting: punctuation, transitions between letters and
/// digits, and both kinds of case boundary in names such as
/// parseHTTPResponse.
const Terms = struct {
    text: []const u8,
    at: usize = 0,
    start: ?usize = null,
    prev: Class = .other,

    fn next(t: *Terms) ?[]const u8 {
        while (t.at < t.text.len) {
            const i = t.at;
            const r = decode(t.text, i);
            t.at = i + r.len;
            if (r.class == .other) {
                if (t.start) |s| {
                    t.start = null;
                    return t.text[s..i];
                }
                continue;
            }
            if (t.start == null) {
                t.start = i;
            } else if (wordBoundary(t.prev, r, t.text[t.at..])) {
                const s = t.start.?;
                t.start = i;
                t.prev = r.class;
                return t.text[s..i];
            }
            t.prev = r.class;
        }
        if (t.start) |s| {
            t.start = null;
            return t.text[s..];
        }
        return null;
    }
};

fn wordBoundary(prev: Class, r: Rune, tail: []const u8) bool {
    if ((prev == .digit) != (r.class == .digit)) return true;
    if (r.class != .upper) return false;
    if (prev == .lower) return true;
    if (tail.len == 0) return false;
    return prev == .upper and decode(tail, 0).class == .lower;
}

fn countTerms(row: []f32, text: []const u8, weight: f32) bool {
    var found = false;
    var terms: Terms = .{ .text = text };
    while (terms.next()) |term| {
        // FNV-1a over the lowercased term, as in Go, folded a codepoint
        // at a time so the common case allocates nothing.
        var h = std.hash.Fnv1a_32.init();
        var at: usize = 0;
        while (at < term.len) {
            const r = decode(term, at);
            at += r.len;
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(lower(r.cp), &buf) catch continue;
            h.update(buf[0..n]);
        }
        const sum = h.final();
        row[@intCast((sum & 0xffff) % bank_size)] += weight;
        row[bank_size + @as(usize, @intCast((sum >> 16) % bank_size))] += weight;
        found = true;
    }
    return found;
}

// The cosine index handles length normalization.
fn weightRow(idf: []const f32, row: []f32) void {
    for (row, idf) |*count, w|
        if (count.* > 0) {
            count.* = @as(f32, @floatCast(@sqrt(@as(f64, count.*)))) * w;
        };
}

const Chunk = struct { path: []const u8, line: usize, text: []const u8 };

const Fitted = struct { idf: []f32, rows: [][]f32 };

fn fit(arena: Allocator, chunks: []const Chunk) !Fitted {
    var documents: [dimensions]usize = @splat(0);
    const rows = try arena.alloc([]f32, chunks.len);
    const data = try arena.alloc(f32, chunks.len * dimensions);
    @memset(data, 0);
    for (chunks, 0..) |c, i| {
        const row = data[i * dimensions .. (i + 1) * dimensions];
        rows[i] = row;
        const body = countTerms(row, c.text, 1);
        // Square-root TF makes a path occurrence worth a quarter of a
        // body hit.
        const path = countTerms(row, c.path, 1.0 / 16.0);
        if (!body and !path) row[dimensions - 1] = 1;
        for (row, 0..) |count, j| {
            if (count > 0) documents[j] += 1;
        }
    }
    const idf = try arena.alloc(f32, dimensions);
    for (documents, 0..) |n, j|
        idf[j] = @floatCast(1 + @log((1 + @as(f64, @floatFromInt(chunks.len))) /
            (1 + @as(f64, @floatFromInt(n)))));
    for (rows) |row| weightRow(idf, row);
    return .{ .idf = idf, .rows = rows };
}

// -- Chunking and the snapshot (quant's source.go and memory.go) -------------

fn appendWindows(arena: Allocator, chunks: *std.ArrayList(Chunk), file: []const u8, first_line: usize, whole: []const u8, truncated: *bool) !void {
    var line = first_line;
    var data = whole;
    while (data.len > 0) {
        if (chunks.items.len >= max_chunks) {
            truncated.* = true;
            return;
        }
        const limit = @min(data.len, max_chunk_bytes);
        var end: usize = 0;
        var lines: usize = 0;
        while (end < limit and lines < max_chunk_lines) {
            const n = std.mem.findScalar(u8, data[end..limit], '\n') orelse {
                if (limit == data.len) {
                    end = limit;
                } else if (end == 0) {
                    // A single oversized line can span several windows.
                    end = limit;
                    while (data[end] & 0xC0 == 0x80) end -= 1;
                }
                break;
            };
            end += n + 1;
            lines += 1;
        }
        if (!allSpace(data[0..end]))
            try chunks.append(arena, .{ .path = file, .line = line, .text = data[0..end] });
        line += lines;
        data = data[end..];
    }
}

fn allSpace(text: []const u8) bool {
    var at: usize = 0;
    while (at < text.len) {
        const r = decode(text, at);
        if (!isSpace(r.cp)) return false;
        at += r.len;
    }
    return true;
}

/// One file the caller selected and read, as quant's `NewIndex` takes
/// the file list and the reads from its caller.
pub const File = struct { path: []const u8, data: []const u8 };
pub const Hit = struct { path: []const u8, line: usize, text: []const u8, score: f64 };

/// An immutable in-memory source index over just the supplied files, in
/// order. Empty, oversized, binary and invalid UTF-8 files are skipped.
pub const Snapshot = struct {
    chunks: []const Chunk,
    idf: []const f32,
    index: Index,
    truncated: bool,

    pub fn init(arena: Allocator, files: []const File) !Snapshot {
        var chunks: std.ArrayList(Chunk) = .empty;
        var truncated = false;
        for (files) |file| {
            if (file.data.len <= max_file_bytes and std.mem.findScalar(u8, file.data, 0) == null and
                std.unicode.utf8ValidateSlice(file.data))
                try appendWindows(arena, &chunks, file.path, 1, file.data, &truncated);
        }
        if (chunks.items.len == 0) return error.NoSource;
        const fitted = try fit(arena, chunks.items);
        const items = try arena.alloc(Index.Item, chunks.items.len);
        for (fitted.rows, 0..) |row, i| {
            // Ascending IDs preserve source order for equal scores.
            const id = try arena.alloc(u8, 8);
            std.mem.writeInt(u64, id[0..8], i, .big);
            items[i] = .{ .id = id, .vector = row };
        }
        return .{
            .chunks = chunks.items,
            .idf = fitted.idf,
            .index = try Index.init(arena, items),
            .truncated = truncated,
        };
    }

    /// Up to limit positive-similarity hits, without workspace boosts.
    pub fn search(s: Snapshot, arena: Allocator, text: []const u8, limit: usize) ![]Hit {
        const query = try arena.alloc(f32, dimensions);
        @memset(query, 0);
        if (!countTerms(query, text, 1)) return error.EmptyQuery;
        weightRow(s.idf, query);
        const matches = try s.index.search(arena, query, limit);
        var hits: std.ArrayList(Hit) = .empty;
        for (matches) |m| {
            if (m.score <= 0) break;
            const c = s.chunks[@intCast(std.mem.readInt(u64, m.id[0..8], .big))];
            try hits.append(arena, .{ .path = c.path, .line = c.line, .text = c.text, .score = m.score });
        }
        return hits.items;
    }

    fn fileCount(s: Snapshot) usize {
        var count: usize = 0;
        for (s.chunks, 0..) |c, i| {
            if (i == 0 or !std.mem.eql(u8, c.path, s.chunks[i - 1].path)) count += 1;
        }
        return count;
    }
};

// -- Which files cinnamon feeds it ----------------------------------------------
//
// The in-memory path leaves the choice to the caller, so this caller
// makes the same choice quant's disk path makes, and for the measured
// reason: without Git, cinnamon's own ignored benchmark results were most
// of the 3,900 files indexed and most of the top hits. In a repository
// Git therefore says which paths exist, ignored ones stay out, and a
// Git failure is an error rather than a silent crawl. The walk still
// goes through the real tree, as quant's does, because a tracked
// directory could have been replaced with a symlink since; hidden
// paths, noise directories and secret-looking names stay out too, since
// a search that ranks a credential file into the transcript unasked is
// a different thing from the model choosing to read it.

const Corpus = struct { files: []File, truncated: bool };
const Allowed = std.StringHashMapUnmanaged(void);

fn collect(arena: Allocator, io: Io, root: []const u8) !Corpus {
    var paths: std.ArrayList([]const u8) = .empty;
    var truncated = false;
    var allowed = try gitFiles(arena, io, root);
    try walk(arena, io, root, "", if (allowed) |*set| set else null, &paths, &truncated);
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);

    var files: std.ArrayList(File) = .empty;
    var total: usize = 0;
    for (paths.items) |path| {
        const full = if (std.mem.eql(u8, root, ".")) path else try std.fmt.allocPrint(arena, "{s}/{s}", .{ std.mem.trimEnd(u8, root, "/"), path });
        // Oversized, vanished and unreadable files are skipped the way
        // m.grep skips them; the snapshot drops binary and invalid text.
        const data = Io.Dir.cwd().readFileAlloc(io, full, arena, .limited(max_file_bytes)) catch continue;
        if (total + data.len > max_total_bytes) {
            truncated = true;
            break;
        }
        total += data.len;
        try files.append(arena, .{ .path = path, .data = data });
    }
    return .{ .files = files.items, .truncated = truncated };
}

/// Tracked and untracked-but-not-ignored paths under root, parent
/// directories included so the walk can prune ignored trees, or null
/// outside a repository. A plain directory needs no Git executable.
fn gitFiles(arena: Allocator, io: Io, root: []const u8) !?Allowed {
    const abs = if (std.fs.path.isAbsolute(root))
        root
    else
        try std.fs.path.resolve(arena, &.{ try std.process.currentPathAlloc(io, arena), root });
    var dir: []const u8 = abs;
    const in_repo = while (true) {
        _ = Io.Dir.cwd().statFile(io, try std.fs.path.join(arena, &.{ dir, ".git" }), .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => {
                dir = std.fs.path.dirname(dir) orelse break false;
                continue;
            },
            else => return err,
        };
        break true;
    };
    if (!in_repo) return null;
    const result = std.process.run(arena, io, .{
        .argv = &.{ "git", "-C", abs, "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", "." },
        .stdout_limit = .limited(max_git_list_bytes),
        .stderr_limit = .limited(max_git_error_bytes),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(git_wait_s), .clock = .awake } },
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return error.GitMissing,
        else => return error.GitFailed,
    };
    if (!result.term.success()) return error.GitFailed;
    var allowed: Allowed = .empty;
    var names = std.mem.splitScalar(u8, result.stdout, 0);
    while (names.next()) |name| {
        if (name.len == 0) continue;
        var path: ?[]const u8 = name;
        while (path) |p| {
            if ((try allowed.getOrPut(arena, p)).found_existing) break;
            path = std.fs.path.dirname(p);
        }
    }
    // A directory Git has nothing to say about — an ignored results
    // tree the script deliberately cd'd into, an empty repository — is
    // a plain directory for this purpose. Quant's disk path would call
    // it unindexable, which only teaches the model to stop calling.
    if (allowed.count() == 0) return null;
    return allowed;
}

fn walk(arena: Allocator, io: Io, dir_path: []const u8, prefix: []const u8, allowed: ?*const Allowed, paths: *std.ArrayList([]const u8), truncated: *bool) !void {
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
        // The root has to open; an unreadable subdirectory just stays out.
        if (prefix.len == 0) return err;
        return;
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (paths.items.len >= max_files) {
            truncated.* = true;
            return;
        }
        const name = entry.name;
        if (name.len == 0) continue;
        if (name[0] == '.' and !std.mem.eql(u8, name, ".github")) continue;
        if (std.ascii.findIgnoreCase(name, "secret") != null or
            std.ascii.findIgnoreCase(name, "credential") != null) continue;
        const rel = if (prefix.len == 0)
            try arena.dupe(u8, name)
        else
            try std.fmt.allocPrint(arena, "{s}/{s}", .{ prefix, name });
        if (allowed) |set| if (!set.contains(rel)) continue;
        var kind = entry.kind;
        if (kind == .unknown) {
            const full = if (std.mem.eql(u8, dir_path, ".")) rel else try std.fmt.allocPrint(arena, "{s}/{s}", .{ std.mem.trimEnd(u8, dir_path, "/"), name });
            kind = (Io.Dir.cwd().statFile(io, full, .{ .follow_symlinks = false }) catch continue).kind;
        }
        switch (kind) {
            .directory => {
                if (isNoiseDir(name)) continue;
                const full = if (std.mem.eql(u8, dir_path, ".")) rel else try std.fmt.allocPrint(arena, "{s}/{s}", .{ std.mem.trimEnd(u8, dir_path, "/"), name });
                try walk(arena, io, full, rel, allowed, paths, truncated);
            },
            .file => if (sourceName(name)) try paths.append(arena, rel),
            else => {},
        }
    }
}

fn isNoiseDir(name: []const u8) bool {
    for ([_][]const u8{
        "vendor",   "node_modules", "dist",        "build",   "out",     "target",
        "coverage", "venv",         "__pycache__", "zig-out", "zig-pkg", "deps",
    }) |skip| if (std.ascii.eqlIgnoreCase(name, skip)) return true;
    return false;
}

/// Quant's allowlist, plus the Zig files it never had to search and a
/// few siblings of entries already there.
fn sourceName(name: []const u8) bool {
    if (std.ascii.findIgnoreCase(name, ".env.") != null or
        std.ascii.startsWithIgnoreCase(name, "service-account")) return false;
    for ([_][]const u8{ "makefile", "dockerfile", "readme", "license", "go.mod", "justfile", "gemfile", "rakefile" }) |known|
        if (std.ascii.eqlIgnoreCase(name, known)) return true;
    const at = std.mem.findScalarLast(u8, name, '.') orelse return false;
    if (at == 0) return false;
    for ([_][]const u8{
        "zig",  "zon",   "go",   "rs",   "c",     "h",     "cc",   "cpp",    "cxx",     "hpp", "hxx",
        "cs",   "java",  "kt",   "kts",  "scala", "swift", "m",    "mm",     "py",      "pyi", "rb",
        "php",  "lua",   "sh",   "bash", "zsh",   "fish",  "sql",  "proto",  "graphql", "js",  "jsx",
        "mjs",  "cjs",   "ts",   "tsx",  "mts",   "cts",   "vue",  "svelte", "html",    "css", "scss",
        "hs",   "ml",    "clj",  "ex",   "exs",   "erl",   "dart", "jl",     "nim",     "nix", "sv",
        "json", "jsonc", "toml", "yml",  "yaml",  "xml",   "ini",  "cfg",    "md",      "mdx", "rst",
        "txt",  "adoc",
    }) |ext| if (std.ascii.eqlIgnoreCase(name[at + 1 ..], ext)) return true;
    return false;
}

// -- m.find ------------------------------------------------------------------

/// Every query shares one index build, because building is the expensive
/// half and the questions a script can already state shouldn't each pay
/// for it. The tree is the current directory, so `cd` is how a script
/// narrows a big one.
pub fn run(arena: Allocator, io: Io, args: []const []const u8) error{OutOfMemory}!tools.Result {
    return runAt(arena, io, ".", args);
}

fn runAt(arena: Allocator, io: Io, root: []const u8, args: []const []const u8) error{OutOfMemory}!tools.Result {
    var k: usize = default_k;
    var queries: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) {
            i += 1;
            while (i < args.len) : (i += 1) try queries.append(arena, args[i]);
            break;
        } else if (std.mem.eql(u8, a, "-k")) {
            i += 1;
            if (i >= args.len) return tools.failure(arena, "-k requires a count from 1 to {d}", .{max_k});
            k = parseK(args[i]) orelse return tools.failure(arena, "-k must be a count from 1 to {d}, not \"{s}\"", .{ max_k, args[i] });
        } else if (std.mem.startsWith(u8, a, "-k") and a.len > 2) {
            k = parseK(a[2..]) orelse return tools.failure(arena, "-k must be a count from 1 to {d}, not \"{s}\"", .{ max_k, a[2..] });
        } else if (a.len > 1 and a[0] == '-') {
            return tools.failure(arena, "unknown m.find option \"{s}\"; usage: {s}", .{ a, usage });
        } else {
            try queries.append(arena, a);
        }
    }
    if (queries.items.len == 0)
        return tools.failure(arena, "usage: {s}", .{usage});
    if (queries.items.len > max_queries)
        return tools.failure(arena, "m.find takes at most {d} queries in one call, not {d}", .{ max_queries, queries.items.len });
    // A query with no words fails before the tree is read, not after.
    for (queries.items) |query| {
        var terms: Terms = .{ .text = query };
        if (terms.next() == null)
            return tools.failure(arena, "m.find query must contain a letter or digit: \"{s}\"", .{query});
    }

    const corpus = collect(arena, io, root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Quant's stance, kept: ignored files shouldn't enter quietly
        // just because the listing that excludes them didn't run.
        error.GitMissing => return tools.failure(arena, "m.find needs git in a repository, to keep ignored files out, and git isn't on PATH", .{}),
        error.GitFailed => return tools.failure(arena, "m.find couldn't list this repository's files with git; fix that, or search from a plain directory", .{}),
        else => return tools.failure(arena, "m.find can't read the current directory: {t}", .{err}),
    };
    const snapshot = Snapshot.init(arena, corpus.files) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoSource => return tools.failure(arena, "m.find found no indexable source files here; cd into the tree you mean to search", .{}),
        else => return tools.failure(arena, "m.find couldn't build its index: {t}", .{err}),
    };

    var out: std.ArrayList(u8) = .empty;
    const truncated = corpus.truncated or snapshot.truncated;
    var omitted: usize = 0;
    for (queries.items) |query| {
        const hits = snapshot.search(arena, query, k) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return tools.failure(arena, "m.find couldn't search: {t}", .{err}),
        };
        var head: std.ArrayList(u8) = .empty;
        try head.print(arena, "Find \"{f}\"\n", .{std.zig.fmtString(query)});
        if (hits.len == 0) try head.appendSlice(arena, "  [no hits]\n");
        if (out.items.len + head.items.len > max_output_bytes - 192) {
            omitted += hits.len;
            continue;
        }
        try out.appendSlice(arena, head.items);
        const query_terms = try termList(arena, query);
        for (hits, 0..) |hit, idx| {
            var shown: std.ArrayList(u8) = .empty;
            try appendHit(arena, &shown, hit, query_terms, needsThirdDigit(hits, idx));
            if (out.items.len + shown.items.len > max_output_bytes - 192) {
                omitted += 1;
                continue;
            }
            try out.appendSlice(arena, shown.items);
        }
    }
    if (omitted > 0)
        try out.print(arena, "[{d} hits omitted for size; ask fewer queries or lower -k]\n", .{omitted});
    try out.print(arena, "[quant: {d} chunks from {d} files{s}]\n", .{
        snapshot.chunks.len,
        snapshot.fileCount(),
        if (truncated) "; the corpus was truncated, so cd to narrow the tree" else "",
    });
    return .{ .ok = true, .text = out.items };
}

fn parseK(text: []const u8) ?usize {
    const k = std.fmt.parseInt(usize, text, 10) catch return null;
    return if (k >= 1 and k <= max_k) k else null;
}

fn termList(arena: Allocator, text: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var terms: Terms = .{ .text = text };
    while (terms.next()) |term| try list.append(arena, term);
    return list.items;
}

fn needsThirdDigit(hits: []const Hit, i: usize) bool {
    // Compare the actual formatted values so halfway
    // cases round exactly as they do in the displayed result.
    var buf: [16]u8 = undefined;
    const score = hits[i].score;
    const short = std.fmt.bufPrint(&buf, "{d:.2}", .{score}) catch unreachable;
    for (hits) |other| {
        if (score == other.score) continue;
        var tmp: [16]u8 = undefined;
        const neighbor = std.fmt.bufPrint(&tmp, "{d:.2}", .{other.score}) catch unreachable;
        if (std.mem.eql(u8, short, neighbor)) return true;
    }
    return false;
}

test "quant only expands scores that collide at two decimals" {
    var hits: [5]Hit = undefined;
    for (&hits, [_]f64{ 0.461, 0.344, 0.341, 0.21, 0.21 }) |*h, score|
        h.* = .{ .score = score, .path = "", .text = "", .line = 1 };
    for ([_]bool{ false, true, true, false, false }, 0..) |want, i|
        try std.testing.expectEqual(want, needsThirdDigit(&hits, i));
}

/// Label the chunk with the identifier matching the most query terms.
/// Prefer calls/declarations on ties. A path-only or collision hit has no
/// matching name, so leave it at the chunk start rather than inventing one.
fn appendHit(arena: Allocator, out: *std.ArrayList(u8), hit: Hit, query_terms: []const []const u8, precise: bool) !void {
    var name: []const u8 = "-";
    var line = hit.line;
    var best: usize = 0;
    var lines = std.mem.splitScalar(u8, hit.text, '\n');
    var number = hit.line;
    while (lines.next()) |text| : (number += 1) {
        var at: usize = 0;
        while (at < text.len) {
            const start = at;
            while (at < text.len) {
                const r = decode(text, at);
                if (r.class == .other and text[at] != '_') break;
                at += r.len;
            }
            const word = text[start..at];
            const callable = at < text.len and text[at] == '(';
            if (at < text.len) at += decode(text, at).len;
            if (word.len == 0 or word.len > max_name_bytes) continue;
            var score: usize = 0;
            for (query_terms) |want| {
                var terms: Terms = .{ .text = word };
                while (terms.next()) |term| {
                    if (sameTerm(term, want)) {
                        score += 2;
                        break;
                    }
                }
            }
            if (score == 0) continue;
            if (callable) score += 1;
            if (score > best) {
                best = score;
                name = word;
                line = number;
            }
        }
    }
    if (precise) try out.print(arena, "  {d:.3}  ", .{hit.score}) else try out.print(arena, "  {d:.2}   ", .{hit.score});
    try out.print(arena, "{s}:{d}  {s}\n", .{ hit.path, line, name });
}

fn sameTerm(a: []const u8, b: []const u8) bool {
    var x: usize = 0;
    var y: usize = 0;
    while (x < a.len and y < b.len) {
        const r = decode(a, x);
        const s = decode(b, y);
        if (lower(r.cp) != lower(s.cp)) return false;
        x += r.len;
        y += s.len;
    }
    return x == a.len and y == b.len;
}

const testing = std.testing;

const TestArena = struct {
    arena: std.heap.ArenaAllocator,
    fn init() TestArena {
        return .{ .arena = .init(testing.allocator) };
    }
    fn deinit(t: *TestArena) void {
        t.arena.deinit();
    }
    fn allocator(t: *TestArena) Allocator {
        return t.arena.allocator();
    }
};

test "the flat index ranks by cosine, breaks ties by ID, and rejects bad shapes" {
    var t: TestArena = .init();
    defer t.deinit();
    const a = t.allocator();
    const idx = try Index.init(a, &.{
        .{ .id = "b", .vector = &.{ 1, 0 } },
        .{ .id = "a", .vector = &.{ 1, 0 } },
        .{ .id = "c", .vector = &.{ 0, 1 } },
        .{ .id = "d", .vector = &.{ -1, 0 } },
    });
    // The Go original's answers for the same index and query.
    for ([_]struct { k: usize, ids: []const u8 }{
        .{ .k = 1, .ids = "a" },
        .{ .k = 2, .ids = "ab" },
        .{ .k = 4, .ids = "abcd" },
        .{ .k = 9, .ids = "abcd" },
    }) |case| {
        const matches = try idx.search(a, &.{ 1, 0 }, case.k);
        try testing.expectEqual(case.ids.len, matches.len);
        for (matches, case.ids) |m, id| try testing.expectEqualStrings(&.{id}, m.id);
    }
    const all = try idx.search(a, &.{ 1, 0 }, 4);
    try testing.expectEqual(@as(f64, 1), all[0].score);
    try testing.expectEqual(@as(f64, 0), all[2].score);
    try testing.expectEqual(@as(f64, -1), all[3].score);

    try testing.expectError(error.EmptyCorpus, Index.init(a, &.{}));
    try testing.expectError(error.DuplicateId, Index.init(a, &.{
        .{ .id = "a", .vector = &.{1} },
        .{ .id = "a", .vector = &.{1} },
    }));
    try testing.expectError(error.DuplicateId, Index.init(a, &.{.{ .id = "", .vector = &.{1} }}));
    try testing.expectError(error.Dimension, Index.init(a, &.{
        .{ .id = "a", .vector = &.{ 1, 0 } },
        .{ .id = "b", .vector = &.{1} },
    }));
    try testing.expectError(error.Zero, Index.init(a, &.{.{ .id = "a", .vector = &.{ 0, 0 } }}));
    try testing.expectError(error.NonFinite, Index.init(a, &.{.{ .id = "a", .vector = &.{std.math.nan(f32)} }}));
    try testing.expectError(error.InvalidK, idx.search(a, &.{ 1, 0 }, 0));
    try testing.expectError(error.Dimension, idx.search(a, &.{1}, 1));
    try testing.expectError(error.Zero, idx.search(a, &.{ 0, 0 }, 1));
}

test "the snapshot reproduces the Go original's ranking and scores" {
    var t: TestArena = .init();
    defer t.deinit();
    const a = t.allocator();
    // Quant's identifier fixture, with .py names so Go's declaration
    // chunking isn't part of what's compared. Scores are what
    // search.NewIndex and Snapshot.Search printed at 15683d9.
    const snapshot = try Snapshot.init(a, &.{
        .{ .path = "net/client.py", .data = "func parseHTTPResponse() error { return nil }" },
        .{ .path = "net/server.py", .data = "func write_http_response() error { return nil }" },
        .{ .path = "parse/http/response.py", .data = "func openConnection() error { return nil }" },
        .{ .path = "auth/session.py", .data = "def refresh_session_token(credential):\n    return rotate(credential)\n" },
        .{ .path = "auth/logs.py", .data = "def rotate_logs():\n    return archive()\n" },
    });
    try testing.expectEqual(@as(usize, 5), snapshot.chunks.len);
    for ([_]struct { query: []const u8, hits: []const struct { path: []const u8, score: f64 } }{
        .{ .query = "how to parse an http response", .hits = &.{
            .{ .path = "net/client.py", .score = 0.3285163841 },
            .{ .path = "net/server.py", .score = 0.1808734190 },
            .{ .path = "parse/http/response.py", .score = 0.0770011698 },
        } },
        .{ .query = "write HTTP response", .hits = &.{
            .{ .path = "net/server.py", .score = 0.7272289551 },
            .{ .path = "net/client.py", .score = 0.3619396558 },
            .{ .path = "parse/http/response.py", .score = 0.0848352723 },
        } },
        .{ .query = "open_connection", .hits = &.{
            .{ .path = "parse/http/response.py", .score = 0.7368558533 },
        } },
        .{ .query = "refresh session token", .hits = &.{
            .{ .path = "auth/session.py", .score = 0.6787416656 },
        } },
        .{ .query = "rotate credential", .hits = &.{
            .{ .path = "auth/session.py", .score = 0.6234420179 },
            .{ .path = "auth/logs.py", .score = 0.2653007755 },
        } },
    }) |case| {
        const hits = try snapshot.search(a, case.query, 5);
        try testing.expectEqual(case.hits.len, hits.len);
        for (hits, case.hits) |hit, want| {
            try testing.expectEqualStrings(want.path, hit.path);
            try testing.expectEqual(@as(usize, 1), hit.line);
            try testing.expectApproxEqAbs(want.score, hit.score, 1e-7);
        }
    }
    for ([_][]const u8{ "", " \n\t", "___::()!", "\xff" }) |query|
        try testing.expectError(error.EmptyQuery, snapshot.search(a, query, 3));
}

test "terms split identifiers the way quant splits them" {
    var t: TestArena = .init();
    defer t.deinit();
    const a = t.allocator();
    for ([_]struct { text: []const u8, terms: []const []const u8 }{
        .{ .text = "parseHTTPResponse", .terms = &.{ "parse", "HTTP", "Response" } },
        .{ .text = "decodeUTF8_ÜberGröße", .terms = &.{ "decode", "UTF", "8", "Über", "Größe" } },
        .{ .text = "write_http2-response!", .terms = &.{ "write", "http", "2", "response" } },
        .{ .text = "ABCd ABc a1B", .terms = &.{ "AB", "Cd", "A", "Bc", "a", "1", "B" } },
        .{ .text = "___::()!", .terms = &.{} },
    }) |case| {
        const terms = try termList(a, case.text);
        try testing.expectEqual(case.terms.len, terms.len);
        for (terms, case.terms) |term, want| try testing.expectEqualStrings(want, term);
    }
    // A query in words reaches the identifier, and a symbol-only chunk
    // keeps its reserved coordinate instead of matching everything.
    const snapshot = try Snapshot.init(a, &.{
        .{ .path = "codec.py", .data = "decodeUTF8_ÜberGröße" },
        .{ .path = "---", .data = "{}" },
    });
    const hits = try snapshot.search(a, "decode utf 8 über größe", 2);
    try testing.expectEqual(@as(usize, 1), hits.len);
    try testing.expectEqualStrings("codec.py", hits[0].path);
}

test "windows hold sixty lines or four kilobytes, whatever the line does" {
    var t: TestArena = .init();
    defer t.deinit();
    const a = t.allocator();
    var long: std.ArrayList(u8) = .empty;
    for (1..131) |i| try long.print(a, "line{d} token\n", .{i});
    const snapshot = try Snapshot.init(a, &.{.{ .path = "long.py", .data = long.items }});
    // The Go original's chunks for the same file, best hit first.
    try testing.expectEqual(@as(usize, 3), snapshot.chunks.len);
    const hits = try snapshot.search(a, "line61", 3);
    try testing.expectEqual(@as(usize, 3), hits.len);
    try testing.expectEqual(@as(usize, 61), hits[0].line);
    try testing.expectEqual(@as(usize, 801), hits[0].text.len);
    try testing.expectApproxEqAbs(@as(f64, 0.3285916144), hits[0].score, 1e-7);
    try testing.expectEqual(@as(usize, 121), hits[1].line);
    try testing.expectEqual(@as(usize, 1), hits[2].line);

    // One enormous line spans windows on codepoint boundaries, and
    // whitespace, binary, invalid and empty files never enter.
    var huge: std.ArrayList(u8) = .empty;
    for (0..3000) |_| try huge.appendSlice(a, "é");
    const mixed = try Snapshot.init(a, &.{
        .{ .path = "huge.py", .data = huge.items },
        .{ .path = "blank.py", .data = "  \n\n\t\n" },
        .{ .path = "bin.py", .data = "x\x00y" },
        .{ .path = "bad.py", .data = "x\xffy" },
        .{ .path = "empty.py", .data = "" },
    });
    try testing.expectEqual(@as(usize, 2), mixed.chunks.len);
    for (mixed.chunks) |c| {
        try testing.expect(c.text.len <= max_chunk_bytes);
        try testing.expect(std.unicode.utf8ValidateSlice(c.text));
        try testing.expectEqual(@as(usize, 1), c.line);
    }
    try testing.expectError(error.NoSource, Snapshot.init(a, &.{.{ .path = "x.py", .data = " \n" }}));
}

test "m.find answers every query from one build and keeps secrets out" {
    var dir = testing.tmpDir(.{});
    defer dir.cleanup();
    var t: TestArena = .init();
    defer t.deinit();
    const a = t.allocator();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{dir.sub_path});
    for ([_][]const u8{ "src", "node_modules/pkg", ".github" }) |name|
        try dir.dir.createDirPath(testing.io, name);
    const write = struct {
        fn file(d: Io.Dir, path: []const u8, data: []const u8) !void {
            try d.writeFile(testing.io, .{ .sub_path = path, .data = data });
        }
    }.file;
    // The relevant line sits deep in its chunk, past a closing brace,
    // so the compact label has to go and find it.
    var auth: std.ArrayList(u8) = .empty;
    try auth.appendSlice(a, "}\n");
    for (0..30) |i| try auth.print(a, "const filler_{d} = {d};\n", .{ i, i });
    try auth.appendSlice(a, "fn refreshSessionToken(credential: Credential) !void {\n    rotate(credential);\n}\n");
    try write(dir.dir, "src/auth.zig", auth.items);
    try write(dir.dir, "src/logs.zig", "fn rotateLogs() void {\n    archive();\n}\n");
    try write(dir.dir, "README.md", "Install the binary and run the suite.\n");
    try write(dir.dir, ".github/ci.yml", "run: zig build test\n");
    try write(dir.dir, "node_modules/pkg/index.js", "refreshSessionToken credential rotate\n");
    try write(dir.dir, "credentials.json", "{\"refresh\": \"hunter2\"}\n");
    try write(dir.dir, "app.secret.py", "hunter2 refresh session token\n");
    try write(dir.dir, ".env", "TOKEN=hunter2\n");
    try write(dir.dir, "logo.svg", "<svg>refresh session token</svg>\n");

    const r = try runAt(a, testing.io, root, &.{ "-k", "3", "refresh session token credential", "rotate logs archive" });
    try testing.expect(r.ok);
    try testing.expect(std.mem.startsWith(u8, r.text, "Find "));
    try testing.expect(std.mem.find(u8, r.text, "Find \"refresh session token credential\"\n  0.") != null);
    try testing.expect(std.mem.find(u8, r.text, "  src/auth.zig:32  refreshSessionToken\n") != null);
    try testing.expect(std.mem.find(u8, r.text, "Find \"rotate logs archive\"\n  0.") != null);
    try testing.expect(std.mem.find(u8, r.text, "  src/logs.zig:1  rotateLogs\n") != null);
    try testing.expect(std.mem.find(u8, r.text, "fn refreshSessionToken") == null);
    try testing.expect(std.mem.find(u8, r.text, "hunter2") == null);
    try testing.expect(std.mem.find(u8, r.text, "node_modules") == null);
    try testing.expect(std.mem.find(u8, r.text, "logo.svg") == null);

    // Bad calls fail with what to fix, and a query that starts with a
    // dash still gets through after --.
    for ([_][]const []const u8{
        &.{},
        &.{ "-k", "0", "token" },
        &.{ "-k21", "token" },
        &.{ "-k", "many", "token" },
        &.{ "--probes", "4", "token" },
        &.{"___"},
        &.{ "1", "2", "3", "4", "5", "6", "7", "8", "9" },
    }) |args| {
        const bad = try runAt(a, testing.io, root, args);
        try testing.expect(!bad.ok);
    }
    try testing.expect((try runAt(a, testing.io, root, &.{ "--", "-refresh" })).ok);

    var empty = testing.tmpDir(.{});
    defer empty.cleanup();
    const bare = try runAt(a, testing.io, try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{empty.sub_path}), &.{"token"});
    try testing.expect(!bare.ok);
    try testing.expect(std.mem.find(u8, bare.text, "no indexable source files") != null);
}

test "in a repository, Git keeps ignored trees out of the corpus" {
    var dir = testing.tmpDir(.{});
    defer dir.cleanup();
    var t: TestArena = .init();
    defer t.deinit();
    const a = t.allocator();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{dir.sub_path});
    const init = std.process.run(a, testing.io, .{
        .argv = &.{ "git", "init", "-q", root },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch return error.SkipZigTest;
    if (!init.term.success()) return error.SkipZigTest;

    for ([_][]const u8{ "src", "results/run-1" }) |name|
        try dir.dir.createDirPath(testing.io, name);
    const write = struct {
        fn file(d: Io.Dir, path: []const u8, data: []const u8) !void {
            try d.writeFile(testing.io, .{ .sub_path = path, .data = data });
        }
    }.file;
    try write(dir.dir, ".gitignore", "results/\n");
    try write(dir.dir, "src/auth.py", "def refresh_session_token(credential):\n    return rotate(credential)\n");
    // Untracked but not ignored: the model just wrote it, so it counts.
    try write(dir.dir, "src/fresh.py", "def expire_session():\n    pass\n");
    // The ignored copy says the query back word for word, and would win
    // easily if the walk didn't ask Git.
    try write(dir.dir, "results/run-1/auth.py", "refresh session token credential rotate\nrefresh session token credential rotate\nrefresh session token credential rotate\nrefresh session token credential rotate\nrefresh session token credential rotate\nrefresh session token credential rotate\nrefresh session token credential rotate\nrefresh session token credential rotate\n");

    const r = try runAt(a, testing.io, root, &.{ "-k", "5", "refresh session token credential" });
    try testing.expect(r.ok);
    try testing.expect(std.mem.find(u8, r.text, "from 2 files") != null);
    try testing.expect(std.mem.find(u8, r.text, "src/auth.py:1  refresh_session_token") != null);
    try testing.expect(std.mem.find(u8, r.text, "results/") == null);

    // The same respect from a subdirectory, where .git isn't in sight.
    const sub = try runAt(a, testing.io, try std.fmt.allocPrint(a, "{s}/src", .{root}), &.{"refresh session token"});
    try testing.expect(sub.ok);
    try testing.expect(std.mem.find(u8, sub.text, "auth.py:1  refresh_session_token") != null);

    // A tree Git has nothing to say about still searches when the script
    // cd'd into it on purpose.
    const ignored = try runAt(a, testing.io, try std.fmt.allocPrint(a, "{s}/results", .{root}), &.{"refresh session token"});
    try testing.expect(ignored.ok);
    try testing.expect(std.mem.find(u8, ignored.text, "run-1/auth.py:1  refresh") != null);
}
