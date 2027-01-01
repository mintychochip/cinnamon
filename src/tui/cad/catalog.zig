//! Names outlive the adapter's parsing arena. Node indices associate each
//! emitted triangle with its source object without retaining the JSON DOM.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Error = error{ OutOfMemory, CadTooLarge, InvalidCad };

pub const Pose = struct {
    select: ?Str = null,
    animation: ?Str = null,
    seconds: f64 = 0,
    texture: ?Str = null,
};

pub const Catalog = struct {
    pub const Node = struct { id: Str, name: Str, parent: ?Str };
    pub const Clip = struct { name: Str, seconds: f64, looping: bool = true };
    nodes: std.ArrayList(Node) = .empty,
    clips: std.ArrayList(Clip) = .empty,
    ids: std.StringHashMapUnmanaged(u32) = .empty,
    current: ?u32 = null,
    bytes: usize = 0,

    fn copy(c: *Catalog, a: Allocator, text: Str) Error!Str {
        if (text.len > 8192 or c.bytes + text.len > 8 << 20) return error.CadTooLarge;
        c.bytes += text.len;
        return a.dupe(u8, text);
    }

    pub fn node(c: *Catalog, a: Allocator, id: Str, name: Str, parent: ?Str) Error!void {
        if (c.ids.get(id)) |existing| {
            c.current = existing;
            return;
        }
        if (c.nodes.items.len >= 100_000) return error.CadTooLarge;
        try c.nodes.ensureUnusedCapacity(a, 1);
        const key = try c.copy(a, id);
        errdefer a.free(key);
        const label = try c.copy(a, name);
        errdefer a.free(label);
        const owner = if (parent) |p| try c.copy(a, p) else null;
        errdefer if (owner) |p| a.free(p);
        const index: u32 = @intCast(c.nodes.items.len);
        try c.ids.put(a, key, index);
        c.nodes.appendAssumeCapacity(.{ .id = key, .name = label, .parent = owner });
        c.current = index;
    }

    pub fn use(c: *Catalog, id: ?Str) void {
        c.current = if (id) |key| c.ids.get(key) else null;
    }

    pub fn clip(c: *Catalog, a: Allocator, name: Str, seconds: f64) Error!void {
        if (c.clips.items.len >= 4096) return error.CadTooLarge;
        if (!(seconds >= 0 and std.math.isFinite(seconds))) return error.InvalidCad;
        try c.clips.ensureUnusedCapacity(a, 1);
        c.clips.appendAssumeCapacity(.{ .name = try c.copy(a, name), .seconds = seconds });
    }

    pub fn deinit(c: *Catalog, a: Allocator) void {
        c.ids.deinit(a);
        for (c.nodes.items) |n| {
            a.free(n.id);
            a.free(n.name);
            if (n.parent) |p| a.free(p);
        }
        c.nodes.deinit(a);
        for (c.clips.items) |item| a.free(item.name);
        c.clips.deinit(a);
    }
};

test "catalog owns names and tracks repeated visits" {
    const a = std.testing.allocator;
    var c: Catalog = .{};
    defer c.deinit(a);
    try c.node(a, "0", "base", null);
    try c.node(a, "1", "arm", "0");
    try c.node(a, "0", "base", null);
    try c.clip(a, "wave", 1);
    try std.testing.expect(c.nodes.items.len == 2 and c.current.? == 0);
    c.use("1");
    try std.testing.expect(c.current.? == 1);
}
