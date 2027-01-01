//! What `src/core/similar.zig` would say if each function in a tree had just
//! been added: every note it would make, for judging by hand, and the time.
//!
//!   zig build-exe -OReleaseSmall --dep similar -Mroot=bench/similar.zig \
//!     -Msimilar=src/core/similar.zig -femit-bin=/tmp/similar
//!   cd TREE && /tmp/similar zig|python|script|go|rust
const std = @import("std");
const similar = @import("similar");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const cwd = try std.process.currentPathAlloc(init.io, a);
    const began: std.Io.Timestamp = .now(init.io, .awake);
    var p: similar.Project = .{ .a = a, .language = std.meta.stringToEnum(@FieldType(similar.Project, "language"), args[1]).? };
    const clock: similar.Clock = .start(init.io, 60_000);
    try p.load(init.io, std.Io.Dir.cwd(), cwd, clock);
    const loaded = began.untilNow(init.io, .awake).nanoseconds;
    var tried: usize = 0;
    var flagged: usize = 0;
    var describing: i96 = 0;
    for (p.functions.items, 0..) |f, i| {
        if (p.usable(i)) tried += 1;
        const m = try p.best(i, &.{}, clock) orelse continue;
        flagged += 1;
        const g = p.functions.items[m.at];
        const start: std.Io.Timestamp = .now(init.io, .awake);
        const text = try p.describe(m, clock);
        describing += start.untilNow(init.io, .awake).nanoseconds;
        std.debug.print("{s}\n", .{text[1..]});
        std.debug.print("{s}:{d} {s} -> {s}:{d} {s}\n   score {d:.2} name {d:.2} core {d}{s} anchors {d:.2}/{d} shape {d:.2} tokens {d}/{d}\n", .{
            p.files.items[f.file].path, f.line,            f.name,            p.files.items[g.file].path,   g.line,         g.name,
            m.score,                    m.like.name,       m.like.shared,     if (m.like.same) "=" else "", m.like.anchors, m.like.common,
            m.like.shape,               f.features.tokens, g.features.tokens,
        });
    }
    std.debug.print("a note takes {d} us\n", .{@divTrunc(describing, 1000 * @as(i96, @intCast(@max(1, flagged))))});
    const total = began.untilNow(init.io, .awake).nanoseconds;
    std.debug.print("{d} files, {d} functions, {d} eligible, {d} flagged; load {d} ms, then {d} us per function\n", .{
        p.files.items.len,            p.functions.items.len,                                                                tried, flagged,
        @divTrunc(loaded, 1_000_000), @divTrunc(total - loaded, 1000 * @as(i96, @intCast(@max(1, p.functions.items.len)))),
    });
}
