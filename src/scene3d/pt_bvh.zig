//! World-space two-sided triangles, binned surface-area BVH and bounded traversal.
const std = @import("std");
const mesh = @import("mesh.zig");
const triangulation = @import("triangulation.zig");
const Allocator = std.mem.Allocator;
pub const V = @Vector(3, f64);
pub fn scale(x: f64) V {
    return @splat(x);
}
pub fn dot(x: V, y: V) f64 {
    return @reduce(.Add, x * y);
}
pub fn cross(x: V, y: V) V {
    return .{ x[1] * y[2] - x[2] * y[1], x[2] * y[0] - x[0] * y[2], x[0] * y[1] - x[1] * y[0] };
}
pub fn unit(x: V) V {
    return x / scale(@sqrt(dot(x, x)));
}
pub const Ray = struct { origin: V, dir: V };
pub const Hit = struct { t: f64, normal: V, index: usize, uv: V };
const Triangle = struct {
    p: V,
    u: V,
    v: V,
    index: usize,
    corners: ?*const [3]mesh.UV,
    fn centroidSum(t: Triangle) mesh.Vec {
        return t.p * scale(3) + t.u + t.v;
    }
    fn intersect(tri: *const Triangle, r: Ray, limit: f64) ?Hit {
        const h = cross(r.dir, tri.v);
        const det = dot(tri.u, h);
        if (det == 0) return null;
        const s = r.origin - tri.p;
        const u = dot(s, h) / det;
        if (!(u >= 0 and u <= 1)) return null;
        const q = cross(s, tri.u);
        const v = dot(r.dir, q) / det;
        if (!(v >= 0 and u + v <= 1)) return null;
        const t = dot(tri.v, q) / det;
        if (!(t > 0 and t < limit)) return null;
        const normal = unit(cross(tri.u, tri.v));
        var uv = scale(0);
        if (tri.corners) |c| {
            inline for (0..2) |i| uv[i] = (1 - u - v) * c[0][i] + u * c[1][i] + v * c[2][i];
        }
        return .{ .t = t, .uv = uv, .normal = if (det > 0) normal else -normal, .index = tri.index };
    }
};
const Node = struct {
    lo: V,
    hi: V,
    children: ?*[2]Node = null,
    leaf: []const Triangle = &.{},
    axis: usize = 0,

    const Box = struct {
        lo: V = @splat(std.math.inf(f64)),
        hi: V = @splat(-std.math.inf(f64)),
        count: usize = 0,

        fn include(box: *Box, t: Triangle) void {
            box.lo = @min(box.lo, t.p, t.p + t.u, t.p + t.v);
            box.hi = @max(box.hi, t.p, t.p + t.u, t.p + t.v);
            box.count += 1;
        }
        fn merge(box: *Box, other: Box) void {
            box.lo = @min(box.lo, other.lo);
            box.hi = @max(box.hi, other.hi);
            box.count += other.count;
        }
        fn cost(box: Box) f64 {
            if (box.count == 0) return 0;
            const d = box.hi - box.lo;
            return @as(f64, @floatFromInt(box.count)) * (d[0] * d[1] + d[1] * d[2] + d[0] * d[2]);
        }
    };
    const bins = 12;
    const Split = struct {
        axis: usize,
        start: f64,
        span: f64,
        count: usize = 0,
        fn bin(s: Split, t: Triangle) usize {
            const value = (t.centroidSum()[s.axis] - s.start) / s.span;
            return @intFromFloat(std.math.clamp(value * bins, 0, bins - 1));
        }
    };

    fn build(a: Allocator, tris: []Triangle, depth: usize) Allocator.Error!Node {
        var box: Box = .{};
        var min: V = @splat(std.math.inf(f64));
        var max: V = -min;
        for (tris) |t| {
            box.include(t);
            min = @min(min, @as(V, t.centroidSum()));
            max = @max(max, @as(V, t.centroidSum()));
        }
        if (tris.len <= 5) return .{ .lo = box.lo, .hi = box.hi, .leaf = tris };
        var best: ?Split = null;
        var cost = std.math.inf(f64);
        // Keep large ground planes and thin shells out of unrelated leaves.
        // Below the depth cap a balanced fallback bounds stack usage even on
        // coincident centroids and pathological partitions.
        if (depth < 36) for (0..3) |axis| {
            const split = Split{ .axis = axis, .start = @as(mesh.Vec, min)[axis], .span = @as(mesh.Vec, max - min)[axis] };
            if (split.span <= 0) continue;
            var boxes: [bins]Box = @splat(.{});
            for (tris) |t| boxes[split.bin(t)].include(t);
            var suffix: [bins]Box = undefined;
            var right: Box = .{};
            for (0..bins) |k| {
                const j = bins - k - 1;
                right.merge(boxes[j]);
                suffix[j] = right;
            }
            var left: Box = .{};
            for (1..bins) |j| {
                left.merge(boxes[j - 1]);
                if (left.count == 0 or suffix[j].count == 0) continue;
                const score = left.cost() + suffix[j].cost();
                if (score < cost) {
                    cost = score;
                    best = split;
                    best.?.count = j;
                }
            }
        };
        var mid: usize = 0;
        if (best) |split| {
            for (tris, 0..) |t, i| if (split.bin(t) < split.count) {
                std.mem.swap(Triangle, &tris[i], &tris[mid]);
                mid += 1;
            };
        }
        if (mid == 0 or mid == tris.len) mid = tris.len / 2;
        const children = try a.create([2]Node);
        children.* = .{ try build(a, tris[0..mid], depth + 1), try build(a, tris[mid..], depth + 1) };
        return .{ .lo = box.lo, .hi = box.hi, .children = children, .axis = if (best) |split| split.axis else 0 };
    }
    fn overlaps(n: *const Node, r: Ray, limit: f64) bool {
        var near: f64 = 0;
        var far = limit;
        inline for (0..3) |i| {
            if (r.dir[i] == 0) {
                if (r.origin[i] < n.lo[i] or r.origin[i] > n.hi[i]) return false;
            } else {
                const x = (n.lo[i] - r.origin[i]) / r.dir[i];
                const y = (n.hi[i] - r.origin[i]) / r.dir[i];
                near = @max(near, @min(x, y));
                far = @min(far, @max(x, y));
                if (near > far) return false;
            }
        }
        return true;
    }
    fn visit(n: *const Node, r: Ray, limit: f64, any: bool, budget: *usize) error{RenderTooComplex}!?Hit {
        if (budget.* == 0) return error.RenderTooComplex;
        budget.* -= 1;
        if (!n.overlaps(r, limit)) return null;
        if (n.children) |pair| {
            const first: usize = @intFromBool(@as(mesh.Vec, r.dir)[n.axis] < 0);
            const hit = try pair[first].visit(r, limit, any, budget);
            if (any and hit != null) return hit;
            return try pair[1 - first].visit(r, if (hit) |h| h.t else limit, any, budget) orelse hit;
        }
        var best: ?Hit = null;
        for (n.leaf) |*tri| {
            if (budget.* == 0) return error.RenderTooComplex;
            budget.* -= 1;
            if (tri.intersect(r, if (best) |h| h.t else limit)) |h| {
                if (any) return h;
                best = h;
            }
        }
        return best;
    }
};
pub const Tree = struct {
    root: ?Node,
    budget: usize = 1_000_000_000,
    pub fn trace(tree: *Tree, r: Ray, shadow: bool) !?Hit {
        const root = &(tree.root orelse return null);
        return root.visit(r, std.math.inf(f64), shadow, &tree.budget);
    }
    /// Arena-owned; preflight indices before handing them to triangulation.
    pub fn init(a: Allocator, instances: anytype) !Tree {
        var count: usize = 0;
        var vertices: usize = 0;
        var work: usize = 100_000_000;
        for (instances) |inst| {
            try inst.material.validate();
            if (!std.mem.eql(f64, &inst.matrix[3], &.{ 0, 0, 0, 1 })) return error.InvalidMatrix;
            for (inst.matrix) |row| for (row) |x| if (!(@abs(x) <= 1e12)) return error.InvalidMatrix;
            if (inst.mesh.vertices.len > 1_000_000 - vertices) return error.RenderTooComplex;
            vertices += inst.mesh.vertices.len;
            for (inst.mesh.faces) |face| {
                if (face.len < 3) return error.InvalidFace;
                if (face.len > 4096 or face.len - 2 > 500_000 - count) return error.RenderTooComplex;
                count += face.len - 2;
                if (face.len * face.len > work) return error.RenderTooComplex;
                work -= face.len * face.len;
                for (face) |i| if (i >= inst.mesh.vertices.len) return error.InvalidFace;
            }
        }
        const tris = try a.alloc(Triangle, count);
        var offset: usize = 0;
        for (instances, 0..) |inst, index| {
            const world = try a.alloc(mesh.Vec, inst.mesh.vertices.len);
            for (inst.mesh.vertices, world) |v, *p| {
                for (v) |x| if (!(@abs(x) <= 1e12)) return error.InvalidCoordinate;
                for (inst.matrix[0..3], 0..) |row, i| {
                    p[i] = dot(row[0..3].*, v) + row[3];
                    if (!(@abs(p[i]) <= 1e12)) return error.InvalidCoordinate;
                }
            }
            var len: usize = 0;
            for (inst.mesh.faces) |f| len += f.len - 2;
            const uvs = if (inst.material.shader != null) inst.mesh.uvs else null;
            if (uvs) |coords| {
                if (coords.len != len + 2 * inst.mesh.faces.len) return error.InvalidUV;
                for (coords) |uv| for (uv) |x| if (!(@abs(x) <= 1e12)) return error.InvalidUV;
            }
            const m = try triangulation.triangulate(a, .{ .vertices = inst.mesh.vertices, .faces = inst.mesh.faces, .uvs = uvs }, @intCast(len));
            for (m.faces, 0..) |f, i| {
                const p: V = world[f[0]];
                const u = @as(V, world[f[1]]) - p;
                const v = @as(V, world[f[2]]) - p;
                if (!(dot(cross(u, v), cross(u, v)) > 0)) return error.DegenerateFace;
                tris[offset] = .{ .p = p, .u = u, .v = v, .index = index, .corners = if (m.uvs) |coords| coords[i * 3 ..][0..3] else null };
                offset += 1;
            }
        }
        return .{ .root = if (count == 0) null else try Node.build(a, tris, 0) };
    }
};
