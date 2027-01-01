//! Local geometry nodes. Geometry is immutable and evaluated once; point fields
//! are programs evaluated in the input domain of each geometry consumer.
const std = @import("std");
const mesh = @import("mesh.zig");
const geometry = @import("geometry.zig");
const primitives = @import("primitives.zig");
const tr = @import("transform.zig");
const Mesh = mesh.Mesh;
const Vec = mesh.Vec;
const Id = []const u8;
const Allocator = std.mem.Allocator;
const limit = 256;

pub const Options = struct {
    nodes: []const Node,
    output: Id,
    fps: f64 = 24,
};

const Op = enum {
    input,
    primitive,
    transform,
    join,
    set_position,
    offset,
    store_attribute,
    instance_on_points,
    position,
    index,
    frame,
    time,
    scalar,
    vector,
    attribute,
    random,
    x,
    y,
    z,
    combine,
    length,
    normalize,
    dot,
    cross,
    add,
    subtract,
    multiply,
    divide,
    min,
    max,
    less,
    greater,
    select,
    sin,
    cos,
    abs,
    floor,
    fract,

    fn geometryOp(op: Op) bool {
        return switch (op) {
            .input, .primitive, .transform, .join, .set_position, .offset, .store_attribute, .instance_on_points => true,
            else => false,
        };
    }
};

pub const Node = struct {
    id: Id,
    op: Op,
    inputs: []const Id = &.{},
    value: ?f64 = null,
    vector: ?Vec = null,
    seed: ?u32 = null,
    name: ?Id = null,
    transform: ?tr.Transform = null,
    primitive: ?primitives.Options = null,

    fn check(n: Node) !void {
        const count = n.inputs.len;
        const valid = switch (n.op) {
            .join => count > 0,
            .set_position, .offset, .instance_on_points => count == 2 or count == 3,
            .combine, .select => count == 3,
            .store_attribute, .dot, .cross, .add, .subtract, .multiply, .divide, .min, .max, .less, .greater => count == 2,
            .transform, .x, .y, .z, .length, .normalize, .sin, .cos, .abs, .floor, .fract => count == 1,
            else => count == 0,
        };
        if (!valid or count > limit) return error.InvalidSockets;
        if ((n.op == .scalar) != (n.value != null) or (n.op == .vector) != (n.vector != null) or
            (n.op == .transform) != (n.transform != null) or (n.op == .primitive) != (n.primitive != null) or
            (n.op == .attribute or n.op == .store_attribute) != (n.name != null) or
            (n.op != .random and n.seed != null)) return error.InvalidNode;
        if (n.name) |name| if (name.len == 0) return error.InvalidAttribute;
    }
};

const Kind = enum { geometry, scalar, vector };
const Slot = struct {
    node: Node,
    inputs: []usize,
    kind: Kind = undefined,
    needed: bool = false,
    result: Mesh = undefined,
};

fn infer(slots: []const Slot, s: Slot) !Kind {
    const op = s.node.op;
    var kind: Kind = .scalar;
    for (s.inputs, 0..) |id, i| {
        const k = slots[id].kind;
        const geo = op.geometryOp() and (i == 0 or op == .join or (op == .instance_on_points and i == 1));
        if (geo != (k == .geometry)) return error.SocketType;
        if (k == .vector) {
            switch (op) {
                .combine, .store_attribute => return error.SocketType,
                .select => if (i == 0) return error.SocketType,
                .set_position, .offset => if (i == 2) return error.SocketType,
                else => {},
            }
            kind = .vector;
        }
    }
    if (op.geometryOp()) return .geometry;
    return switch (op) {
        .position, .vector, .combine, .normalize, .cross => .vector,
        .x, .y, .z, .length, .dot => .scalar,
        else => kind,
    };
}

// A scalar is represented by a splat, so vector math and scalar broadcasting
// share an implementation. Only the live instructions run for each point.
const Program = struct {
    code: []const usize,
    values: []Vec,
    attrs: [][]const f64,

    fn compile(a: Allocator, slots: []const Slot, order: []const usize, consumer: Slot, m: Mesh) !Program {
        var live: [limit]bool = @splat(false);
        for (consumer.inputs) |id| if (slots[id].kind != .geometry) {
            live[id] = true;
        };
        const code = try a.alloc(usize, order.len);
        const attrs = try a.alloc([]const f64, slots.len);
        var start = code.len;
        var i = order.len;
        while (i > 0) {
            i -= 1;
            const id = order[i];
            if (!live[id]) continue;
            const s = slots[id];
            if (s.node.op == .attribute) {
                const attr = find(m, s.node.name.?) orelse return error.MissingAttribute;
                if (attr.domain != .point) return error.InvalidAttribute;
                attrs[id] = attr.values;
            }
            for (s.inputs) |dep| live[dep] = true;
            start -= 1;
            code[start] = id;
        }
        return .{ .code = code[start..], .values = try a.alloc(Vec, slots.len), .attrs = attrs };
    }

    fn run(p: Program, slots: []const Slot, v: Vec, index: usize, frame: i32, fps: f64) !void {
        for (p.code) |id| {
            const s = &slots[id];
            const n = &s.node;
            var args: [3]Vec = undefined;
            for (s.inputs, 0..) |dep, j| args[j] = p.values[dep];
            const out: Vec = switch (n.op) {
                .position => v,
                .index => @splat(@floatFromInt(index)),
                .frame => @splat(@floatFromInt(frame)),
                .time => @splat(@as(f64, @floatFromInt(frame)) / fps),
                .scalar => @splat(n.value.?),
                .vector => n.vector.?,
                .attribute => @splat(p.attrs[id][index]),
                .random => blk: {
                    // Fixed 32-bit avalanche hash, independent of traversal order.
                    var h: u32 = @as(u32, @intCast(index)) +% ((n.seed orelse 0) *% 0x9e3779b9) +% 1;
                    h = (h ^ (h >> 16)) *% 0x7feb352d;
                    h = (h ^ (h >> 15)) *% 0x846ca68b;
                    break :blk @splat(@as(f64, @floatFromInt(h ^ (h >> 16))) / 4294967296.0);
                },
                .x => @splat(args[0][0]),
                .y => @splat(args[0][1]),
                .z => @splat(args[0][2]),
                .combine => .{ args[0][0], args[1][0], args[2][0] },
                .select => if (args[0][0] != 0) args[1] else args[2],
                .length => @splat(@sqrt(dot(args[0], args[0]))),
                .dot => @splat(dot(args[0], args[1])),
                else => try components(n.op, args),
            };
            try finite(out);
            p.values[id] = out;
        }
    }
};

fn finite(v: Vec) !void {
    for (v) |x| if (!std.math.isFinite(x) or @abs(x) > 1e50) return error.InvalidField;
}

fn dot(a: Vec, b: Vec) f64 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn components(op: Op, args: [3]Vec) !Vec {
    var out: Vec = undefined;
    for (&out, 0..) |*dst, i| {
        const a = args[0][i];
        const j = (i + 1) % 3;
        const k = (i + 2) % 3;
        dst.* = switch (op) {
            .sin => @sin(a),
            .cos => @cos(a),
            .abs => @abs(a),
            .floor => @floor(a),
            .fract => a - @floor(a),
            .normalize => if (dot(args[0], args[0]) == 0) 0 else a / @sqrt(dot(args[0], args[0])),
            .cross => args[0][j] * args[1][k] - args[0][k] * args[1][j],
            .add => a + args[1][i],
            .subtract => a - args[1][i],
            .multiply => a * args[1][i],
            .divide => if (args[1][i] == 0) return error.DivisionByZero else a / args[1][i],
            .min => @min(a, args[1][i]),
            .max => @max(a, args[1][i]),
            .less => if (a < args[1][i]) 1 else 0,
            .greater => if (a > args[1][i]) 1 else 0,
            else => unreachable,
        };
    }
    return out;
}

fn find(m: Mesh, name: Id) ?mesh.Attribute {
    for (m.attributes orelse &.{}) |attr| if (std.mem.eql(u8, attr.name, name)) return attr;
    return null;
}

fn store(a: Allocator, m: Mesh, name: Id, values: []const f64) !Mesh {
    const old = m.attributes orelse &.{};
    const attrs = try a.alloc(mesh.Attribute, old.len + 1);
    @memcpy(attrs[0..old.len], old);
    var result = m;
    result.attributes = attrs;
    for (attrs[0..old.len]) |*attr| {
        if (!std.mem.eql(u8, attr.name, name)) continue;
        if (attr.domain != .point) return error.InvalidAttribute;
        attr.values = values;
        result.attributes = attrs[0..old.len];
        return result;
    }
    attrs[old.len] = .{ .name = name, .domain = .point, .values = values };
    return result;
}

// Bound aggregate intermediate allocations, including fan-out and attributes.
const Budget = struct {
    remaining: usize = 16_000_000,
    work: usize = 64_000_000,

    fn charge(b: *Budget, count: usize) !void {
        if (count > b.remaining) return error.MeshTooLarge;
        b.remaining -= count;
    }

    fn copies(b: *Budget, m: Mesh, count: usize) !void {
        var size = m.vertices.len + m.edges.len + m.faces.len;
        for (m.faces) |face| size += face.len;
        for (m.attributes orelse &.{}) |attr| size += attr.values.len + 1;
        if (size *| count > b.remaining) return error.MeshTooLarge;
        try b.charge(size * count);
    }
};

fn evaluate(a: Allocator, input: Mesh, slots: []const Slot, order: []const usize, s: Slot, frame: i32, fps: f64, budget: *Budget) !Mesh {
    const n = s.node;
    const ids = s.inputs;
    switch (n.op) {
        .input => return input,
        .primitive => {
            const result = try primitives.create(a, n.primitive.?);
            try budget.copies(result, 1);
            return result;
        },
        .join => {
            const parts = try a.alloc(Mesh, ids.len);
            var face_count: usize = 0;
            for (ids, parts) |id, *part| {
                part.* = slots[id].result;
                face_count += part.faces.len;
                if (face_count > 4_000_000) return error.MeshTooLarge;
                try budget.copies(part.*, 1);
            }
            return geometry.join(a, parts);
        },
        else => {},
    }
    const m = slots[ids[0]].result;
    if (n.op == .transform) {
        try budget.copies(m, 1);
        return tr.transformed(a, m, try tr.local(n.transform.?));
    }
    const program = try Program.compile(a, slots, order, s, m);
    const work = program.code.len * m.vertices.len;
    if (work > budget.work) return error.FieldTooLarge;
    budget.work -= work;
    if (n.op == .instance_on_points) {
        const source = slots[ids[1]].result;
        try budget.copies(source, m.vertices.len);
        const realized = try geometry.instances(a, source, m.vertices);
        if (ids.len == 2) return realized;
        try budget.charge(realized.vertices.len);
        const verts = try a.alloc(Vec, realized.vertices.len);
        for (m.vertices, 0..) |p, i| {
            try program.run(slots, p, i, frame, fps);
            const scale = program.values[ids[2]];
            for (scale) |x| if (x < 0) return error.InvalidScale;
            for (source.vertices, 0..) |v, j| {
                const dst = &verts[i * source.vertices.len + j];
                for (0..3) |k| dst[k] = p[k] + v[k] * scale[k];
                try finite(dst.*);
            }
        }
        var result = realized;
        result.vertices = verts;
        return result;
    }
    try budget.charge(m.vertices.len);
    if (n.op == .store_attribute) {
        const values = try a.alloc(f64, m.vertices.len);
        for (m.vertices, 0..) |p, i| {
            try program.run(slots, p, i, frame, fps);
            values[i] = program.values[ids[1]][0];
        }
        return store(a, m, n.name.?, values);
    }
    const verts = try a.dupe(Vec, m.vertices);
    for (verts, 0..) |*p, i| {
        try program.run(slots, p.*, i, frame, fps);
        if (ids.len == 3 and program.values[ids[2]][0] == 0) continue;
        const value = program.values[ids[1]];
        for (0..3) |k| p[k] = if (n.op == .offset) p[k] + value[k] else value[k];
        try finite(p.*);
    }
    var result = m;
    result.vertices = verts;
    return result;
}

pub fn apply(a: Allocator, m: mesh.Mesh, o: Options, frame: i32) !mesh.Mesh {
    if (o.nodes.len == 0 or o.nodes.len > limit) return error.InvalidNodeCount;
    if (!(o.fps > 0) or !std.math.isFinite(o.fps)) return error.InvalidFps;
    var names: std.StringHashMapUnmanaged(usize) = .empty;
    const slots = try a.alloc(Slot, o.nodes.len);
    for (o.nodes, slots, 0..) |n, *s, i| {
        if (n.id.len == 0 or n.id.len > 128) return error.InvalidNodeId;
        const entry = try names.getOrPut(a, n.id);
        if (entry.found_existing) return error.DuplicateNode;
        entry.value_ptr.* = i;
        try n.check();
        s.* = .{ .node = n, .inputs = try a.alloc(usize, n.inputs.len) };
    }
    const output = names.get(o.output) orelse return error.UnknownNode;
    for (slots) |s| for (s.node.inputs, s.inputs) |name, *id| {
        id.* = names.get(name) orelse return error.UnknownNode;
    };
    // Bounded iterative sort also rejects disconnected cycles, without recursion.
    var sorted: [limit]bool = @splat(false);
    const order = try a.alloc(usize, slots.len);
    var len: usize = 0;
    while (len < slots.len) {
        const before = len;
        for (slots, 0..) |*s, id| {
            if (sorted[id]) continue;
            for (s.inputs) |dep| {
                if (!sorted[dep]) break;
            } else {
                s.kind = try infer(slots, s.*);
                sorted[id] = true;
                order[len] = id;
                len += 1;
            }
        }
        if (before == len) return error.NodeCycle;
    }
    if (slots[output].kind != .geometry) return error.SocketType;
    slots[output].needed = true;
    while (len > 0) {
        len -= 1;
        const s = slots[order[len]];
        if (s.needed) for (s.inputs) |dep| {
            slots[dep].needed = true;
        };
    }
    var budget: Budget = .{};
    for (order, 0..) |id, i| {
        const s = &slots[id];
        if (s.needed and s.kind == .geometry) s.result = try evaluate(a, m, slots, order[0..i], s.*, frame, o.fps, &budget);
    }
    return slots[output].result;
}

test "out-of-order DAG rebinds shared fields and preserves captured values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const input = try mesh.init(a, &.{ .{ 1, 2, 3 }, .{ 4, 5, 6 } }, &.{});
    const result = try apply(a, input, .{ .output = "end", .nodes = &.{
        .{ .id = "end", .op = .set_position, .inputs = &.{ "moved", "xyz", "i" } },
        .{ .id = "p", .op = .position },
        .{ .id = "x", .op = .x, .inputs = &.{"p"} },
        .{ .id = "i", .op = .index },
        .{ .id = "t", .op = .time },
        .{ .id = "xyz", .op = .combine, .inputs = &.{ "x", "old", "t" } },
        .{ .id = "moved", .op = .offset, .inputs = &.{ "saved", "p" } },
        .{ .id = "old", .op = .attribute, .name = "old_x" },
        .{ .id = "saved", .op = .store_attribute, .inputs = &.{ "in", "x" }, .name = "old_x" },
        .{ .id = "in", .op = .input },
    } }, 12);
    try std.testing.expectEqual(Vec{ 2, 4, 6 }, result.vertices[0]);
    try std.testing.expectEqual(Vec{ 8, 4, 0.5 }, result.vertices[1]);
    try std.testing.expectEqualSlices(f64, &.{ 1, 4 }, result.attributes.?[0].values);
    try std.testing.expect(input.attributes == null);
    try std.testing.expectEqual(Vec{ 4, 5, 6 }, input.vertices[1]);
}

test "JSON sockets, per-point scale, transform and join preserve topology" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json =
        \\{"output":"all","nodes":[
        \\  {"id":"points","op":"input"},
        \\  {"id":"cube","op":"primitive","primitive":{"op":"cube","id":"c"}},
        \\  {"id":"one","op":"scalar","value":1},
        \\  {"id":"i","op":"index"},
        \\  {"id":"s","op":"add","inputs":["i","one"]},
        \\  {"id":"copies","op":"instance_on_points","inputs":["points","cube","s"]},
        \\  {"id":"top","op":"transform","inputs":["copies"],"transform":{"location":[0,0,10]}},
        \\  {"id":"all","op":"join","inputs":["copies","top"]}
        \\]}
    ;
    const raw = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    const opts = try std.json.parseFromValueLeaky(Options, a, raw, .{});
    const points = try mesh.init(a, &.{ .{ 0, 0, 0 }, .{ 5, 0, 0 } }, &.{});
    const result = try apply(a, points, opts, 1);
    try std.testing.expectEqual(32, result.vertices.len);
    try std.testing.expectEqual(24, result.faces.len);
    try std.testing.expectEqual(Vec{ 3, -2, 8 }, result.vertices[24]);
    try std.testing.expectEqual(24, result.faces[18][0]);
}

test "reject cycles, bad fields and excessive fanout before realization" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try mesh.init(a, &.{.{ 0, 0, 0 }}, &.{});
    const input: Node = .{ .id = "in", .op = .input };
    try std.testing.expectError(error.NodeCycle, apply(a, m, .{ .output = "in", .nodes = &.{
        input,
        .{ .id = "a", .op = .sin, .inputs = &.{"b"} },
        .{ .id = "b", .op = .cos, .inputs = &.{"a"} },
    } }, 1));
    try std.testing.expectError(error.SocketType, apply(a, m, .{ .output = "out", .nodes = &.{
        input,
        .{ .id = "out", .op = .offset, .inputs = &.{ "in", "in" } },
    } }, 1));
    try std.testing.expectError(error.UnknownNode, apply(a, m, .{ .output = "out", .nodes = &.{input} }, 1));
    try std.testing.expectError(error.DuplicateNode, apply(a, m, .{ .output = "in", .nodes = &.{ input, input } }, 1));
    try std.testing.expectError(error.MeshTooLarge, apply(a, m, .{ .output = "out", .nodes = &.{
        .{ .id = "g", .op = .primitive, .primitive = .{ .op = "grid", .id = "g", .x_segments = 50, .y_segments = 50 } },
        .{ .id = "out", .op = .instance_on_points, .inputs = &.{ "g", "g" } },
    } }, 1));
}

test "wave profile realizes animated tiles with frame-stable random scales" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "tests/scene3d/profiles/nodes.json", a, .limited(65536));
    const raw = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
    const ops = raw.object.get("operations").?.array.items;
    const grid = try primitives.create(a, try std.json.parseFromValueLeaky(primitives.Options, a, ops[0], .{}));
    var body = ops[1];
    _ = body.object.swapRemove("op");
    _ = body.object.swapRemove("id");
    const options = try std.json.parseFromValueLeaky(Options, a, body, .{});
    const first = try apply(a, grid, options, 0);
    const later = try apply(a, grid, options, 24);
    try std.testing.expectEqual(648, first.vertices.len);
    try std.testing.expectEqual(486, first.faces.len);
    const center = 40 * 8;
    try std.testing.expectEqual(first.vertices[center][0], later.vertices[center][0]);
    try std.testing.expectApproxEqAbs(-0.45 * @sin(1.0), later.vertices[center][2] - first.vertices[center][2], 1e-12);
}
