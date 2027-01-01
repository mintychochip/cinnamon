//! Live marks are selected locally from the same labels the terminal shows.
//! No inspection of model reasoning, file contents, or raw tool arguments.
const std = @import("std");

const tui = @import("tui");

const art = @import("motion_art.zig");
pub const Motion = art.Motion;

pub const step_ms = 40;

/// One stable slot per requested frame. Rasterizing on demand avoids a burst
/// of uploads on every change of activity. No frames are allocated for plain
/// terminals; even a full set of loops is bounded by the artwork's lengths.
pub const Cache = struct {
    loops: [std.enums.values(Motion).len][]?tui.Picture = @splat(&.{}),

    pub fn deinit(self: *Cache, gpa: std.mem.Allocator) void {
        for (self.loops) |loop| {
            for (loop) |*slot| if (slot.*) |*p| p.deinit();
            gpa.free(loop);
        }
    }

    pub fn frame(self: *Cache, gpa: std.mem.Allocator, motion: Motion, elapsed: i64) !?*tui.Picture {
        const loop = &self.loops[@backingInt(motion)];
        if (loop.len == 0) {
            loop.* = try gpa.alloc(?tui.Picture, art.count(motion));
            @memset(loop.*, null);
        }
        const i = @as(usize, @intCast(@max(0, elapsed))) / step_ms % loop.len;
        const slot = &loop.*[i];
        if (slot.* == null) {
            var buf: [2048]u8 = undefined;
            var w = std.Io.Writer.fixed(&buf);
            try art.draw(&w, motion, i);
            slot.* = try tui.Pictures.renderIcon(gpa, w.buffered(), 32);
        }
        return if (slot.*) |*picture| picture else null;
    }
};

const verbs = std.StaticStringMap(Motion).initComptime(.{
    .{ "think", .thinking },         .{ "consider", .pondering },        .{ "ponder", .pondering },
    .{ "brainstorm", .idea },        .{ "design", .idea },               .{ "plan", .planning },
    .{ "todo", .planning },          .{ "compare", .comparing },         .{ "diff", .comparing },
    .{ "decide", .deciding },        .{ "choose", .deciding },           .{ "investigate", .investigating },
    .{ "find", .investigating },     .{ "search", .investigating },      .{ "grep", .investigating },
    .{ "rg", .investigating },       .{ "read", .reading },              .{ "cat", .reading },
    .{ "scan", .scanning },          .{ "list", .scanning },             .{ "ls", .scanning },
    .{ "explore", .scanning },       .{ "browse", .browsing },           .{ "browser", .browsing },
    .{ "web_search", .browsing },    .{ "inspect", .inspecting },        .{ "examine", .inspecting },
    .{ "trace", .tracing },          .{ "log", .tracing },               .{ "code", .coding },
    .{ "write", .coding },           .{ "implement", .coding },          .{ "add", .coding },
    .{ "edit", .editing },           .{ "patch", .editing },             .{ "update", .editing },
    .{ "change", .editing },         .{ "type", .typing },               .{ "draft", .typing },
    .{ "document", .typing },        .{ "run", .running },               .{ "build", .building },
    .{ "compile", .building },       .{ "make", .building },             .{ "refactor", .refactoring },
    .{ "rename", .refactoring },     .{ "move", .refactoring },          .{ "test", .testing },
    .{ "tests", .testing },          .{ "pytest", .testing },            .{ "debug", .debugging },
    .{ "fix", .debugging },          .{ "reproduce", .debugging },       .{ "review", .reviewing },
    .{ "audit", .reviewing },        .{ "check", .verifying },           .{ "verify", .verifying },
    .{ "validate", .verifying },     .{ "retry", .retrying },            .{ "wait", .waiting },
    .{ "ask", .waiting },            .{ "delegate", .delegating },       .{ "agent", .delegating },
    .{ "batch", .delegating },       .{ "collaborate", .collaborating }, .{ "inbox", .collaborating },
    .{ "parallel", .collaborating }, .{ "merge", .merging },             .{ "integrate", .merging },
    .{ "save", .saving },            .{ "commit", .saving },             .{ "polish", .polishing },
    .{ "format", .polishing },       .{ "fmt", .polishing },             .{ "finish", .polishing },
    .{ "considering", .thinking },   .{ "weighing", .pondering },        .{ "brainstorming", .idea },
    .{ "mapping", .planning },       .{ "choosing", .deciding },         .{ "searching", .investigating },
    .{ "listing", .scanning },       .{ "web", .browsing },              .{ "following", .tracing },
    .{ "writing", .coding },         .{ "updating", .editing },          .{ "drafting", .typing },
    .{ "moving", .refactoring },     .{ "isolating", .debugging },       .{ "checking", .verifying },
    .{ "assigning", .delegating },   .{ "combining", .merging },         .{ "finishing", .polishing },
});

/// Prefer the leading verb over incidental words in paths or prose. Look
/// through common command wrappers such as `zig build test` and `m.verify`.
pub fn label(text: []const u8) ?Motion {
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n:()");
    var fallback: ?Motion = null;
    for (0..5) |_| {
        const raw = words.next() orelse break;
        var buf: [24]u8 = undefined;
        if (raw.len > buf.len) break;
        const lower = std.ascii.lowerString(&buf, raw);
        const word = std.mem.cutPrefix(u8, lower, "m.") orelse lower;
        if (std.mem.eql(u8, word, "git") or std.mem.eql(u8, word, "zig") or std.mem.eql(u8, word, "cargo") or
            std.mem.eql(u8, word, "npm") or std.mem.eql(u8, word, "go") or std.mem.eql(u8, word, "vfs")) continue;
        const action = std.meta.stringToEnum(Motion, word) orelse verbs.get(word) orelse break;
        if (action != .running and action != .building) return action;
        fallback = action;
    }
    return fallback;
}

test "all gallery actions are selectable and cache distinct, reusable frames" {
    const t = std.testing;
    var cache: Cache = .{};
    defer cache.deinit(t.allocator);
    try t.expectEqual(30, std.enums.values(Motion).len);
    for (std.enums.values(Motion)) |motion| {
        try t.expectEqual(motion, label(@tagName(motion)).?);
        const first = (try cache.frame(t.allocator, motion, 0)).?;
        const period: i64 = @intCast(art.count(motion) * step_ms);
        const later = (try cache.frame(t.allocator, motion, @divTrunc(period, 4))).?;
        try t.expect(!std.mem.eql(u8, first.raster.rgba, later.raster.rgba));
        try t.expectEqual(first, (try cache.frame(t.allocator, motion, period)).?);
    }
    try t.expectEqual(Motion.testing, label("zig build test").?);
    try t.expectEqual(Motion.verifying, label("m.verify build zig build").?);
    try t.expectEqual(Motion.reading, label("Read tests/e2e.py").?);
    try t.expectEqual(Motion.comparing, label("git diff").?);
    try t.expect(label("some/test/file") == null);
}
