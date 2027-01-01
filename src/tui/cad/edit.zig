//! The same non-destructive pose edits apply to the live viewer, offline
//! renderer, inspection and geometry exports. Handles are never exported.
const std = @import("std");
const mesh = @import("mesh.zig");
const ops = @import("manipulate.zig");

pub const Edit = struct {
    pub const Kind = enum { move, rotate, scale, explode };
    transform: ops.Transform = .{},
    separation: f64 = 0,

    pub fn identity(e: Edit) bool {
        return std.meta.eql(e, Edit{});
    }

    pub fn set(e: *Edit, kind: Kind, args: []const u8) bool {
        var it = std.mem.tokenizeAny(u8, args, " \t,");
        var xyz: mesh.Vec = undefined;
        const count: usize = if (kind == .explode) 1 else 3;
        for (xyz[0..count]) |*c| {
            c.* = std.fmt.parseFloat(f64, it.next() orelse return false) catch return false;
            if (!(@abs(c.*) <= 1e9)) return false;
            if (kind == .scale and (c.* < 1e-6 or c.* > 1e6)) return false;
        }
        if (it.next() != null) return false;
        switch (kind) {
            .move => e.transform.translate = xyz,
            .scale => e.transform.scale = xyz,
            .rotate => e.transform.rotate = xyz,
            .explode => {
                if (xyz[0] < 0 or xyz[0] > 100) return false;
                e.separation = xyz[0];
            },
        }
        return true;
    }

    pub fn apply(e: Edit, m: *mesh.Mesh) mesh.Error!void {
        if (e.separation != 0) try ops.explode(m, e.separation);
        if (!std.meta.eql(e.transform, ops.Transform{})) try ops.apply(m, e.transform);
    }
};

test "model edits share CLI and terminal parsing and reject partial edits" {
    var e: Edit = .{};
    try std.testing.expect(e.set(.move, "0,1,-2"));
    try std.testing.expect(e.set(.rotate, "30 0 0"));
    const valid = e;
    for ([_][]const u8{ "0 0 0", "1 nan 2", "1 2", "1 2 3 4" }) |s| try std.testing.expect(!e.set(.scale, s));
    try std.testing.expect(!e.set(.explode, "-0.1"));
    try std.testing.expectEqual(valid, e);
}
