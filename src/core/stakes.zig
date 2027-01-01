//! What one turn's edits put at stake: a changed test may no longer check
//! what it did, and a large or sensitive change deserves a second reader.
//! Like `unchecked.zig`, it only adds a note to a result the model reads
//! anyway. It never starts an agent, since that spends the user's money.
const std = @import("std");
const attempts = @import("../tools/attempts.zig");
const change_mod = @import("../tools/change.zig");
const Unchecked = @import("unchecked.zig");
const Stakes = @This();
const Str = []const u8;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

/// Changed code lines in a turn that are worth a second reader. Routine
/// fixes stay well below it, and it's still small enough to review closely
/// in one pass; attention drops off past a few hundred lines.
const large = 150;

const Path = struct {
    buf: [160]u8 = undefined,
    len: usize = 0,

    fn set(p: *Path, text: Str) void {
        p.len = if (text.len <= p.buf.len and std.unicode.utf8ValidateSlice(text)) text.len else 0;
        @memcpy(p.buf[0..p.len], text[0..p.len]);
    }
};

/// The project's folder, whose own name says nothing about a file in it.
cwd: Str = "",
/// Code that isn't a test changed.
code: bool = false,
lines: usize = 0,
risky: ?Path = null,
/// An existing test file had lines changed or removed.
tested: ?Path = null,
/// Hashes of the files this turn created.
created: [64]u64 = undefined,
count: usize = 0,
reviewed: bool = false,
tests_noted: bool = false,
review_noted: bool = false,

// -- What the script's worker sends -------------------------------------------

/// `touched`, pid, depth, whether it's a new file, lines removed and added,
/// path. The report for the terminal can't say: a write leaves out what it
/// replaced, and a patch gives one block for all of its hunks.
pub fn report(arena: Allocator, change: change_mod.Change, depth: u8) !Str {
    const removed, const added = if (change.before == .unknown) .{ 0, 0 } else try differ(arena, change.old, change.new);
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "touched\t{d}\t{d}\t{d}\t{d}\t{d}\t", .{ @import("platform").linux.getpid(), depth, @intFromBool(change.before == .missing), removed, added });
    try change_mod.appendField(&out, arena, change.path, 300);
    return out.items;
}

/// Lines only the old text has, and only the new one. Moved and blank lines
/// don't count, and added lines never look like changes to their neighbours.
fn differ(arena: Allocator, old: Str, new: Str) !struct { usize, usize } {
    var left: std.array_hash_map.String(usize) = .empty;
    var removed: usize = 0;
    var added: usize = 0;
    var olds = std.mem.splitScalar(u8, old, '\n');
    while (olds.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \t\r");
        if (line.len == 0) continue;
        const slot = try left.getOrPut(arena, line);
        if (!slot.found_existing) slot.value_ptr.* = 0;
        slot.value_ptr.* += 1;
        removed += 1;
    }
    var news = std.mem.splitScalar(u8, new, '\n');
    while (news.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (left.getPtr(line)) |n| if (n.* > 0) {
            n.* -= 1;
            removed -= 1;
            continue;
        };
        added += 1;
    }
    return .{ removed, added };
}

// -- What the agent makes of it -----------------------------------------------

/// Anything that isn't well formed is ignored; scripts can write here too.
pub fn observe(s: *Stakes, arena: Allocator, line: Str, own: u8) void {
    var fields = std.mem.splitScalar(u8, line, '\t');
    const kind = fields.first();
    if (eql(u8, kind, "merged")) return s.touched(arena, fields.rest(), false, null) catch {};
    const about = eql(u8, kind, "about");
    if (!about and !eql(u8, kind, "touched")) return;
    _ = fields.next() orelse return;
    const next = fields.next() orelse return;
    if (about) {
        if (eql(u8, next, "review")) s.reviewed = true;
        return;
    }
    if ((std.fmt.parseInt(u8, next, 10) catch return) != own) return;
    const new = eql(u8, fields.next() orelse return, "1");
    const removed = std.fmt.parseInt(u32, fields.next() orelse return, 10) catch return;
    const added = std.fmt.parseInt(u32, fields.next() orelse return, 10) catch return;
    s.touched(arena, fields.rest(), new, .{ removed, added }) catch {};
}

/// A background review reports to its own terminal, so its launch counts.
pub fn launching(s: *Stakes, script: Str) void {
    if (std.mem.find(u8, script, "--async") == null) return;
    for ([_]Str{ "--role review", "--role=review" }) |flag| if (std.mem.find(u8, script, flag) != null) {
        s.reviewed = true;
    };
}

/// A merge doesn't say how many lines it changed, so it has no counts.
fn touched(s: *Stakes, arena: Allocator, raw: Str, new: bool, counts: ?struct { u32, u32 }) !void {
    if (raw.len == 0) return;
    const path = try s.inProject(arena, raw);
    // A project under /tmp isn't scratch, but a file there outside it is.
    const inside = s.cwd.len > 0 and std.mem.startsWith(u8, raw, s.cwd);
    if (!Unchecked.matters(if (inside) path else raw)) return;
    const hash = std.hash.Wyhash.hash(0, path);
    const mine = std.mem.findScalar(u64, s.created[0..s.count], hash) != null;
    if (new and !mine and s.count < s.created.len) {
        s.created[s.count] = hash;
        s.count += 1;
    }
    const removed, const added = counts orelse .{ 0, 0 };
    if (counts != null and removed + added == 0) return;
    if (try attempts.isTestPath(arena, path)) {
        if (removed == 0 or new or mine) return;
        s.tested = .{};
        s.tested.?.set(path);
        return;
    }
    s.code = true;
    // A line replaced by another is one changed line, not two.
    if (!isData(path)) s.lines +|= @max(removed, added);
    if (s.risky == null and isRisky(path)) {
        s.risky = .{};
        s.risky.?.set(path);
    }
}

/// The path without the folders it shares with the project's own, so
/// a checkout under ~/tests or ~/auth doesn't colour every file in it.
fn inProject(s: *const Stakes, arena: Allocator, raw: Str) !Str {
    const path = try std.fs.path.resolvePosix(arena, &.{ s.cwd, raw });
    var at: usize = 0;
    for (path, 0..) |c, i| {
        if (c == '/' and (i == s.cwd.len or i < s.cwd.len and s.cwd[i] == '/')) at = i + 1;
        if (i >= s.cwd.len or s.cwd[i] != c) break;
    }
    return path[at..];
}

/// Often generated, and long without being hard to get right.
fn isData(path: Str) bool {
    const ext = std.fs.path.extension(path);
    for ([_]Str{ ".json", ".jsonl", ".lock", ".sum", ".csv", ".tsv" }) |data| if (std.ascii.eqlIgnoreCase(ext, data)) return true;
    return false;
}

/// Whole words only: `author.zig` is not about auth. Words with a common
/// harmless meaning, such as token, lock and session, are left out.
pub fn isRisky(path: Str) bool {
    const words = [_]Str{
        "auth",      "authn",     "authz",      "authentication", "authorization", "oauth",      "oauth2",
        "login",     "password",  "passwords",  "permission",     "permissions",   "acl",        "rbac",
        "secret",    "secrets",   "credential", "credentials",    "security",      "crypto",     "encryption",
        "payment",   "payments",  "billing",    "refund",         "refunds",       "migration",  "migrations",
        "migrate",   "delete",    "deletion",   "purge",          "concurrency",   "concurrent", "mutex",
        "semaphore", "threading",
    };
    var from: usize = 0;
    for (0..path.len + 1) |i| {
        const edge = i == path.len or !std.ascii.isAlphanumeric(path[i]);
        const hump = !edge and i > from and std.ascii.isUpper(path[i]) and std.ascii.isLower(path[i - 1]);
        if (!edge and !hump) continue;
        for (words) |word| if (std.ascii.eqlIgnoreCase(path[from..i], word)) return true;
        from = if (edge) i + 1 else i;
    }
    return false;
}

const May = struct {
    /// The code is checked, and this agent may suggest a review of it.
    review: bool,
    /// The user can turn the review role off.
    role: bool = true,
};

/// At most one note: each is said once a turn, a changed test first.
pub fn note(s: *Stakes, arena: Allocator, may: May) !?Str {
    if (!s.tests_noted and s.code) if (s.tested) |path| {
        s.tests_noted = true;
        return try std.fmt.allocPrint(arena, "\n[cinnamon: besides code, this turn changed or removed lines in an existing test file{f}. Confirm that the request calls for the test change and that it doesn't weaken the check, and mention it in your answer.]", .{named(&path)});
    };
    if (!may.review or s.review_noted or s.reviewed or !s.code) return null;
    if (s.lines < large and s.risky == null) return null;
    s.review_noted = true;
    var why: std.ArrayList(u8) = .empty;
    if (s.risky) |path| {
        try why.print(arena, "touched a sensitive area{f}", .{named(&path)});
    } else try why.print(arena, "changed about {d} lines of code", .{s.lines});
    return try std.fmt.allocPrint(arena, "\n[cinnamon: this turn {s}, and its checks pass. Consider a review with fresh eyes before you finish: m.agent{s} with the original request and the diff, asking only for bugs it can reproduce. This is optional; skip it when the change is simple.]", .{ why.items, if (may.role) " --role review" else "" });
}

fn named(path: *const Path) std.fmt.Alt(*const Path, writeName) {
    return .{ .data = path };
}

fn writeName(path: *const Path, w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (path.len > 0) try w.print(", {f}", .{std.json.fmt(path.buf[0..path.len], .{})});
}

const t = std.testing;

fn sees(s: *Stakes, a: Allocator, new: bool, removed: usize, added: usize, path: Str) !void {
    s.observe(a, try std.fmt.allocPrint(a, "touched\t1\t0\t{d}\t{d}\t{d}\t{s}", .{ @intFromBool(new), removed, added, path }), 0);
}

test "only a changed line in an existing test file is noted, and only beside code" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Stakes = .{ .cwd = "/home/me/tests/app" };
    // New tests, later edits to them, and added cases are all fine.
    try sees(&s, a, false, 1, 1, "src/a.py");
    try sees(&s, a, true, 0, 9, "tests/new.py");
    try sees(&s, a, false, 3, 1, "/home/me/tests/app/./tests/new.py");
    try sees(&s, a, false, 0, 5, "tests/old.py");
    try sees(&s, a, false, 4, 4, "tests/README.md");
    try t.expect(try s.note(a, .{ .review = true }) == null);

    try sees(&s, a, false, 1, 0, "tests/old.py");
    s.lines = large;
    try t.expect(std.mem.find(u8, (try s.note(a, .{ .review = true })).?, "file, \"tests/old.py\".") != null);
    try t.expect(std.mem.find(u8, (try s.note(a, .{ .review = true })).?, "--role review") != null);
    try sees(&s, a, false, 1, 0, "tests/old.py");
    try t.expect(try s.note(a, .{ .review = true }) == null);

    // A test change on its own is the work itself.
    s = .{};
    try sees(&s, a, false, 2, 2, "tests/old.py");
    try t.expect(try s.note(a, .{ .review = true }) == null);
}

test "a review is suggested once, for large or sensitive code that is checked" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Stakes = .{};
    try sees(&s, a, true, 0, 900, "package-lock.json");
    try sees(&s, a, true, 0, 900, "tests/a_test.go");
    try sees(&s, a, false, 100, 100, "src/a.go");
    try sees(&s, a, false, 0, 49, "src/b.go");
    try t.expect(try s.note(a, .{ .review = true }) == null);
    try sees(&s, a, false, 1, 0, "src/b.go");
    try t.expect(try s.note(a, .{ .review = false }) == null);
    try t.expect(std.mem.find(u8, (try s.note(a, .{ .review = true, .role = false })).?, "about 150 lines of code, and its checks pass. Consider a review with fresh eyes before you finish: m.agent with") != null);
    try t.expect(try s.note(a, .{ .review = true }) == null);

    s = .{};
    s.observe(a, "merged\tdb/migrations/1.sql", 0);
    try t.expect(try s.note(a, .{ .review = true }) != null);

    for ([_]Str{ "about\t9\treview\tp\tm", "" }) |line| {
        s = .{ .lines = large, .code = true };
        s.observe(a, line, 0);
        if (line.len == 0) s.launching("m.agent --async r --role=review <<< x");
        try t.expect(try s.note(a, .{ .review = true }) == null);
    }
    // Another agent's edits, forged lines and other roles change nothing.
    s = .{};
    for ([_]Str{ "touched\t1\t1\t0\t9\t900\ta.go", "touched\t1\t0\t0\t-1\t900\ta.go", "touched\t1", "touched\t1\t0\t0\t9\t9\t", "about\t1\tscout", "" }) |line| s.observe(a, line, 0);
    s.launching("m.agent --async r --role scout");
    try t.expect(!s.code and !s.reviewed);
}

test "sensitive words match whole, below the project" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    for ([_]Str{ "src/auth.zig", "userAuth.ts", "AuthService.java", "db/migrations/01.sql", "api/delete_user.py", "lib/OAuth2.rb" }) |path| try t.expect(isRisky(path));
    for ([_]Str{ "author.zig", "authors/list.py", "undeleted.c", "tokenizer.py", "lock.zig", "src/session.zig", "" }) |path| try t.expect(!isRisky(path));
    const s: Stakes = .{ .cwd = "/home/auth/app" };
    for ([_][2]Str{ .{ "a.c", "a.c" }, .{ "/home/auth/app/x/a.c", "x/a.c" }, .{ "../lib/a.c", "lib/a.c" }, .{ "/home/auth/apple/a.c", "apple/a.c" }, .{ "/etc/a", "etc/a" } }) |case|
        try t.expectEqualStrings(case[1], try s.inProject(arena.allocator(), case[0]));
}

test "a report counts what differs, not the block it spans" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { Str, Str, usize, usize }{
        .{ "a\nb\nc\n", "a\nx\nb\ny\nc", 0, 2 },
        .{ "a\nb", "a\nB", 1, 1 },
        .{ "a\n\na", "a", 1, 0 },
        .{ "", "a\n\nb\n", 0, 2 },
    }) |case| {
        const removed, const added = try differ(a, case[0], case[1]);
        try t.expectEqual(case[2], removed);
        try t.expectEqual(case[3], added);
    }
    const line = try report(a, .{ .kind = .write, .path = "a\tb\n", .new = "x", .before = .missing }, 1);
    try t.expect(std.mem.endsWith(u8, line, "\t1\t1\t0\t1\ta    b"));
}

test "a note keeps a hostile path quoted and bounded" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Stakes = .{};
    try sees(&s, a, false, 1, 1, "auth/\"]\x1b.c");
    try t.expect(std.mem.find(u8, (try s.note(a, .{ .review = true })).?, "\"auth/\\\"]\\u001b.c\"") != null);
    for ([_]Str{ "auth/" ++ @as([200]u8, @splat('x')), "auth/\xff" }) |path| {
        s = .{};
        try sees(&s, a, false, 1, 1, path);
        try t.expect(std.mem.find(u8, (try s.note(a, .{ .review = true })).?, "sensitive area, and") != null);
    }
}
