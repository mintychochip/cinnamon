//! In-memory snapshots owned by one live pin. Record only after a successful
//! local load. External resources referenced by the source are not captured.
const std = @import("std");
const platform = @import("platform");
const posix = platform.posix;
const Allocator = std.mem.Allocator;

pub const History = struct {
    pub const max_count = 16;
    pub const max_file_bytes = 64 << 20; // cad.max_bytes
    pub const max_bytes = 2 * max_file_bytes;

    pub const Summary = struct {
        count: usize,
        earliest: usize,
        latest: usize,
        bytes: usize,
    };

    entries: [max_count][]const u8 = undefined,
    len: usize = 0,
    last: usize = 0,
    total: usize = 0,

    pub fn deinit(h: *History, gpa: Allocator) void {
        for (h.entries[0..h.len]) |bytes| gpa.free(bytes);
        h.* = .{};
    }

    pub fn count(h: *const History) usize {
        return h.len;
    }

    /// Both endpoints are zero when empty, otherwise inclusive and one-based.
    pub fn earliest(h: *const History) usize {
        return if (h.len == 0) 0 else h.last - h.len + 1;
    }

    pub fn latest(h: *const History) usize {
        return h.last;
    }

    pub fn summary(h: *const History) Summary {
        return .{ .count = h.len, .earliest = h.earliest(), .latest = h.last, .bytes = h.total };
    }

    /// Borrowed until eviction or deinit. Never renumber surviving revisions.
    pub fn get(h: *const History, number: usize) ?[]const u8 {
        if (number == 0 or number > h.last or number < h.earliest()) return null;
        return h.entries[number - h.earliest()];
    }

    /// Repeated loads are free; reverting to an older version is a new edit.
    pub fn record(h: *History, gpa: Allocator, bytes: []const u8) !void {
        if (bytes.len > max_file_bytes) return error.RevisionTooLarge;
        try h.append(gpa, bytes, max_bytes);
    }

    fn append(h: *History, gpa: Allocator, bytes: []const u8, budget: usize) !void {
        if (h.get(h.last)) |current| if (std.mem.eql(u8, current, bytes)) return;
        if (h.last == std.math.maxInt(usize)) return error.RevisionOverflow;
        // Copy before evicting: allocation failure cannot lose a good version,
        // and the input may itself be borrowed from the oldest revision.
        const copy = try gpa.dupe(u8, bytes);
        var drop: usize = 0;
        while (h.len - drop == max_count or h.total + bytes.len > budget) : (drop += 1) {
            const old = h.entries[drop];
            h.total -= old.len;
            gpa.free(old);
        }
        if (drop != 0) {
            std.mem.copyForwards([]const u8, &h.entries, h.entries[drop..h.len]);
            h.len -= drop;
        }
        h.entries[h.len] = copy;
        h.len += 1;
        h.last += 1;
        h.total += copy.len;
    }

    /// Only this explicit action writes to disk. Never replace a file or link.
    pub fn restore(h: *const History, io: std.Io, number: usize, new_path: []const u8) !void {
        const bytes = h.get(number) orelse return error.RevisionNotFound;
        if (new_path.len == 0 or std.mem.findScalar(u8, new_path, 0) != null) return error.InvalidPath;
        const file = try std.Io.Dir.cwd().createFile(io, new_path, .{
            .exclusive = true,
            .permissions = @fromBackingInt(@as(posix.mode_t, 0o600)),
        });
        defer file.close(io);
        try file.writeStreamingAll(io, bytes);
        try file.sync(io);
    }
};

const t = std.testing;

test "owned binary revisions skip consecutive duplicates but retain reverts" {
    var h: History = .{};
    defer h.deinit(t.allocator);
    try t.expectEqual(0, h.earliest());
    try t.expectEqual(0, h.latest());
    try t.expect(h.get(0) == null);
    var input = [_]u8{ 0, 255 };
    try h.record(t.allocator, &input);
    input[0] = 1;
    try h.record(t.allocator, "\x00\xff");
    try h.record(t.allocator, &input);
    try h.record(t.allocator, h.get(1).?);
    try t.expectEqual(History.Summary{ .count = 3, .earliest = 1, .latest = 3, .bytes = 6 }, h.summary());
    try t.expectEqualStrings("\x00\xff", h.get(3).?);
    try t.expect(h.get(4) == null);
}

test "count and byte eviction retain stable IDs and allocation failure is atomic" {
    var h: History = .{};
    defer h.deinit(t.allocator);
    for (0..History.max_count + 2) |i| try h.record(t.allocator, &.{@intCast(i)});
    try t.expectEqual(History.max_count, h.count());
    try t.expect(h.get(2) == null);
    try t.expectEqualStrings("\x02", h.get(3).?);
    const before = h.summary();
    try t.expectError(error.OutOfMemory, h.record(t.failing_allocator, "new"));
    try t.expectEqual(before, h.summary());
    try h.append(t.allocator, "new", 5);
    try t.expectEqual(3, h.count());
    try t.expectEqual(History.max_count + 1, h.earliest());
    try t.expectEqualStrings("new", h.get(History.max_count + 3).?);
    try t.expectEqual(5, h.summary().bytes);
}

test "restore only creates a new file for an existing revision" {
    var h: History = .{};
    defer h.deinit(t.allocator);
    try h.record(t.allocator, "a\x00b");
    try h.record(t.allocator, "changed");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = ".zig-cache/tmp/" ++ tmp.sub_path ++ "/copy";
    try t.expectError(error.RevisionNotFound, h.restore(t.io, 0, path));
    try h.restore(t.io, 1, path);
    try t.expectError(error.PathAlreadyExists, h.restore(t.io, 2, path));
    const contents = try tmp.dir.readFileAlloc(t.io, "copy", t.allocator, .limited(32));
    defer t.allocator.free(contents);
    try t.expectEqualStrings("a\x00b", contents);
}
