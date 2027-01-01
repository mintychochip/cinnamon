//! Hit regions for the visible axes of a temporary, posed model. Coordinates
//! are fractions of the full pin, including its letterbox and quad margins.
const std = @import("std");
const mesh = @import("mesh.zig");
const manip = @import("manipulate.zig");
const Allocator = std.mem.Allocator;
const Self = @This();

pub const Handle = struct {
    axis: usize,
    x: f64,
    y: f64,
    dx: f64,
    dy: f64,
    span: f64,

    pub fn along(h: Handle, dx: f64, dy: f64) f64 {
        return (dx * h.dx + dy * h.dy) / (h.dx * h.dx + h.dy * h.dy);
    }
};

items: [12]Handle = undefined,
len: usize = 0,

pub fn hit(self: *const Self, x: f64, y: f64) ?Handle {
    var best: ?Handle = null;
    var min: f64 = 0.056 * 0.056;
    for (self.items[0..self.len]) |h| {
        const t = std.math.clamp(h.along(x - h.x, y - h.y), -0.37, 0.0);
        const dx = x - h.x - t * h.dx;
        const dy = y - h.y - t * h.dy;
        const distance = dx * dx + dy * dy;
        if (distance < min) {
            min = distance;
            best = h;
        }
    }
    return best;
}

fn f(n: usize) f64 {
    return @floatFromInt(n);
}

pub fn append(gpa: Allocator, m: *mesh.Mesh, options: mesh.Options, width: usize, height: usize) mesh.Error!Self {
    const start = m.lines.items.len;
    try manip.gizmo(m);
    const quad = options.view == .quad;
    const w = if (quad) width / 2 else width;
    const h = if (quad) height / 2 else height;
    if (w == 0 or h == 0) return error.InvalidCad;
    var result: Self = .{};
    for (0..@as(usize, if (quad) 4 else 1)) |i| {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var camera = options;
        if (quad) camera.view = mesh.quad_views[i];
        var r: mesh.Renderer = .{ .mesh = m, .arena = arena.allocator() };
        try r.project(2 * w, 2 * h, camera);
        const rw = r.width / 2;
        const rh = r.height / 2;
        const dw = if (quad) rw else @max(1, @min(width, rw * height / rh));
        const dh = if (quad) rh else @max(1, @min(height, rh * width / rw));
        const ox = f(i % 2 * w + (w - dw) / 2);
        const oy = f(i / 2 * h + (h - dh) / 2);
        const sx = f(dw) / f(r.width);
        const sy = f(dh) / f(r.height);
        for (0..3) |axis| {
            const line = m.lines.items[start + axis * manip.lines_per_axis].v;
            const a = r.view[line[0]];
            const b = r.view[line[1]];
            const dx = (b[0] - a[0]) * sx / f(width);
            const dy = (b[1] - a[1]) * sy / f(height);
            if (dx * dx + dy * dy < 0.003) continue;
            const x = ox + b[0] * sx;
            const y = oy + b[1] * sy;
            if (x < ox or y < oy or x >= ox + f(dw) or y >= oy + f(dh)) continue;
            result.items[result.len] = .{ .axis = axis, .x = x / f(width), .y = y / f(height), .dx = dx, .dy = dy, .span = m.points.items[line[1]][axis] - m.points.items[line[0]][axis] };
            result.len += 1;
        }
    }
    return result;
}

test "dragging the projected arrow tip is normalized in a letterbox or quad" {
    for ([_]mesh.View{ .iso, .top, .quad }) |view| {
        var m = mesh.Mesh.init(std.testing.allocator);
        defer m.deinit();
        try m.line(.{ try m.point(.{ 0, 0, 0 }), try m.point(.{ 2, 3, 4 }) }, null);
        const handles = try append(m.gpa, &m, .{ .view = view }, 640, 320);
        try std.testing.expect(handles.len >= 2);
        for (handles.items[0..handles.len]) |h| {
            const chosen = handles.hit(h.x, h.y) orelse return error.MissingAxis;
            try std.testing.expectEqual(h.axis, chosen.axis);
            try std.testing.expectApproxEqAbs(1.0, chosen.along(h.dx, h.dy), 0.0001);
        }
    }
}
