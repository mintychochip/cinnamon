//! Whether code changed after the last check that passed, within one turn.
//! It only decides if a tool result the model reads anyway carries a note,
//! so a wrong guess costs a sentence and never a request.
const std = @import("std");
const Unchecked = @This();
const Str = []const u8;

const Running = struct { label: [64]u8, len: usize, edits: usize };

path: [160]u8 = undefined,
len: usize = 0,
dirty: bool = false,
noted: bool = false,
edits: usize = 0,
/// Checks that have started, with the edit count each one saw.
running: [8]Running = undefined,
count: usize = 0,

/// Prose, pictures and scratch files have no check worth asking for.
pub fn matters(path: Str) bool {
    if (std.mem.startsWith(u8, path, "/tmp/")) return false;
    const ext = std.fs.path.extension(path);
    for ([_]Str{ ".md", ".markdown", ".txt", ".rst", ".adoc", ".svg", ".png", ".jpg", ".jpeg", ".gif", ".webp", ".pdf", ".log" }) |skip|
        if (std.ascii.eqlIgnoreCase(ext, skip)) return false;
    return true;
}

pub fn edited(u: *Unchecked, path: Str) void {
    if (!matters(path)) return;
    u.edits += 1;
    u.dirty = true;
    u.len = if (path.len <= u.path.len and std.unicode.utf8ValidateSlice(path)) path.len else 0;
    @memcpy(u.path[0..u.len], path[0..u.len]);
}

pub fn started(u: *Unchecked, label: Str) void {
    if (label.len > 64) return;
    const slot = for (u.running[0..u.count]) |*r| {
        if (std.mem.eql(u8, r.label[0..r.len], label)) break r;
    } else slot: {
        if (u.count == u.running.len) return;
        u.count += 1;
        break :slot &u.running[u.count - 1];
    };
    slot.len = label.len;
    slot.edits = u.edits;
    @memcpy(slot.label[0..label.len], label);
}

/// A failure, a no-op or a subset leaves the edits unchecked, and so does
/// a pass that an edit overlapped: it may not have seen that edit. A subset
/// ran only the tests a static mapping picked, so it settles nothing here.
pub fn finished(u: *Unchecked, label: Str, status: u8, kind: Str) void {
    const at = for (u.running[0..u.count], 0..) |*r, i| {
        if (std.mem.eql(u8, r.label[0..r.len], label)) break i;
    } else return;
    const saw = u.running[at].edits;
    u.count -= 1;
    u.running[at] = u.running[u.count];
    if (status != 0 or std.mem.eql(u8, kind, "trivial") or std.mem.eql(u8, kind, "subset") or saw != u.edits) return;
    u.dirty = false;
    u.noted = false;
}

/// Said once, then not again until a check passes and code changes after it.
pub fn note(u: *Unchecked, arena: std.mem.Allocator) !?Str {
    if (!u.dirty or u.noted) return null;
    u.noted = true;
    const path: Str = if (u.len > 0) u.path[0..u.len] else "code";
    return try std.fmt.allocPrint(arena, "\n[cinnamon: {f} changed and no m.verify has passed since. A subset check doesn't settle this. Run the relevant check with m.verify in the same script as your next edit, or before you finish. If nothing useful can check it, say so.]", .{std.json.fmt(path, .{})});
}

test "only a check that started after the last edit settles it" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var u: Unchecked = .{};
    u.edited("README.md");
    try t.expect(try u.note(a) == null);

    // Edit and check in one script: nothing to say.
    u.edited("src/a.zig");
    u.started("unit");
    u.finished("unit", 0, "check");
    try t.expect(try u.note(a) == null);

    // An edit after the pass is noted once.
    u.edited("src/b.zig");
    try t.expect(std.mem.find(u8, (try u.note(a)).?, "\"src/b.zig\"") != null);
    u.edited("src/c.zig");
    try t.expect(try u.note(a) == null);

    // Neither a failure, a no-op, a subset nor an overlapped pass settles it.
    u.started("unit");
    u.finished("unit", 1, "check");
    u.started("check-subset");
    u.finished("check-subset", 0, "subset");
    u.started("unit");
    u.finished("unit", 0, "trivial");
    u.started("unit");
    u.edited("src/d.zig");
    u.finished("unit", 0, "check");
    try t.expect(u.dirty);
    u.started("unit");
    u.finished("unit", 0, "check");
    try t.expect(!u.dirty);
    u.edited("src/e.zig");
    try t.expect(try u.note(a) != null);
}
