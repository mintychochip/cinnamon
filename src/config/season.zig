//! Local calendar for seasonal defaults, without starting a subprocess.
const std = @import("std");
const Io = std.Io;
const zone_memory_bytes = 64 * 1024;
const max_zone_bytes = 16 * 1024;

pub fn december(io: Io, env: *const std.process.Environ.Map) bool {
    const seconds: i64 = @intCast(@divFloor(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
    return decemberAt(seconds, localOffset(io, env.get("TZ"), seconds) catch 0);
}

fn decemberAt(seconds: i64, offset: i32) bool {
    const local: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, seconds +| offset)) };
    return local.getEpochDay().calculateYearDay().calculateMonthDay().month == .dec;
}

fn localOffset(io: Io, zone: ?[]const u8, seconds: i64) !i32 {
    var storage: [zone_memory_bytes]u8 = undefined;
    var memory = std.heap.FixedBufferAllocator.init(&storage);
    const alloc = memory.allocator();
    const path = if (zone) |tz| blk: {
        const name = if (std.mem.startsWith(u8, tz, ":")) tz[1..] else tz;
        if (name.len == 0) return 0; // An empty TZ explicitly means UTC.
        if (std.fs.path.isAbsolute(name)) break :blk name;
        break :blk try std.fmt.allocPrint(alloc, "/usr/share/zoneinfo/{s}", .{name});
    } else "/etc/localtime";
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(max_zone_bytes));
    var reader: Io.Reader = .fixed(bytes);
    var tz = try std.tz.Tz.parse(alloc, &reader);
    defer tz.deinit();
    for (0..tz.transitions.len) |i| {
        const transition = tz.transitions[tz.transitions.len - 1 - i];
        if (transition.ts <= seconds) return transition.timetype.offset;
    }
    return tz.timetypes[0].offset;
}

test "December starts and ends at local midnight" {
    const november_end = 1796083199; // 2026-11-30 23:59:59 UTC
    const december_end = 1798761599; // 2026-12-31 23:59:59 UTC
    const expect = std.testing.expect;
    try expect(!decemberAt(november_end, 0));
    try expect(decemberAt(november_end + 1, 0));
    try expect(decemberAt(november_end, 3600));
    try expect(!decemberAt(november_end + 1, -3600));
    try expect(decemberAt(december_end, 0));
    try expect(!decemberAt(december_end + 1, 0));
    try expect(!decemberAt(december_end, 3600));
    try expect(decemberAt(december_end + 1, -3600));
}
