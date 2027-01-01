//! Authored objects are immutable during evaluation. A stack can depend on
//! another object's evaluated geometry, including at a different transform.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const anim = @import("animation.zig");
const armature = @import("armature.zig");
const boolean = @import("boolean.zig");
const cloth = @import("cloth.zig");
const constraints = @import("constraints.zig");
const curve = @import("curve.zig");
const deform = @import("deform.zig");
const dynamics = @import("dynamics.zig");
const edit = @import("edit.zig");
const formats = @import("formats.zig");
const generate = @import("generate.zig");
const geometry = @import("geometry.zig");
const lattice = @import("lattice.zig");
const liquid = @import("liquid.zig");
const mesh = @import("mesh.zig");
const Vec = mesh.Vec;
const Matrix = mesh.Matrix;
const Mesh = mesh.Mesh;
const modifiers = @import("modifiers.zig");
const nla = @import("nla.zig");
const nodes = @import("nodes.zig");
const particles = @import("particles.zig");
const pathtrace = @import("pathtrace.zig");
const primitives = @import("primitives.zig");
const sculpt = @import("sculpt.zig");
const shrinkwrap = @import("shrinkwrap.zig");
const strokes = @import("strokes.zig");
const topology = @import("topology.zig");
const tr = @import("transform.zig");

const Id = []const u8;
const Op = enum {
    empty,
    duplicate,
    collection,
    visibility,
    cube,
    plane,
    grid,
    sphere,
    cylinder,
    cone,
    torus,
    circle,
    icosphere,
    curve,
    text,
    field,
    topology,
    uv,
    paint,
    nodes,
    mesh,
    import,
    transform,
    parent,
    keyframe,
    constraint,
    fcurve,
    nla,
    shape_key,
    strokes,
    sculpt,
    cloth,
    deform,
    liquid,
    particles,
    generate,
    lattice,
    armature,
    material,
    extrude,
    inset,
    bevel,
    subdivide,
    merge,
    delete,
    mirror,
    weld,
    array,
    solidify,
    triangulate,
    subdivision,
    boolean,
    shrinkwrap,
    instances,
};
/// Several operations share a Zig options struct, but not their wire fields.
fn checkOptions(op: Op, raw: Value) !void {
    const allowed: []const Id = switch (op) {
        .cube, .plane => &.{"size"},
        .grid => &.{ "size", "x_segments", "y_segments" },
        .sphere => &.{ "radius", "segments", "rings" },
        .circle => &.{ "radius", "segments", "fill" },
        .icosphere => &.{ "radius", "subdivisions" },
        .cylinder => &.{ "radius", "depth", "segments" },
        .cone => &.{ "radius", "radius2", "depth", "segments" },
        .torus => &.{ "radius", "minor_radius", "segments", "rings" },
        .extrude => &.{ "face", "distance" },
        .inset => &.{ "face", "distance", "even" },
        .bevel => &.{"distance"},
        .subdivide => &.{},
        .merge => &.{"vertices"},
        .delete => &.{ "vertices", "faces" },
        .array => &.{ "offset", "count" },
        .mirror => &.{"axis"},
        .weld => &.{"distance"},
        .solidify => &.{"thickness"},
        .triangulate => &.{ "quad_method", "min_vertices" },
        .subdivision => &.{"levels"},
        else => return,
    };
    for (raw.object.keys()) |key| {
        if (std.mem.eql(u8, key, "id") or std.mem.eql(u8, key, "op")) continue;
        for (allowed) |field| {
            if (std.mem.eql(u8, key, field)) break;
        } else return error.UnknownField;
    }
}

const Step = struct {
    operation: usize,
    action: union(enum) {
        modifier: modifiers.Options,
        strokes: strokes.Options,
        sculpt: sculpt.Options,
        cloth: cloth.Options,
        deform: deform.Options,
        liquid: liquid.Options,
        particles: particles.Options,
        generate: generate.Options,
        lattice: lattice.Options,
        armature: armature.Options,
        nodes: nodes.Options,
        boolean: struct { other: *Object, mode: boolean.Mode },
        shrinkwrap: struct { target: *Object, options: shrinkwrap.Options },
        instances: *Object,
    },
};
const Patch = struct {
    location: ?Vec = null,
    scale: ?Vec = null,
    rotation: ?Vec = null,
    quaternion: ?[4]f64 = null,
    matrix: ?Matrix = null,
};

const Data = struct {
    base: Mesh,
    shapes: std.ArrayList(anim.Shape) = .empty,
};

pub const Object = struct {
    data: *Data,
    hidden: bool = false,
    transform: tr.Transform = .{},
    parent: ?*Object = null,
    constraints: std.ArrayList(struct { options: constraints.Options, target: ?*Object }) = .empty,
    strips: ?nla.Options = null,
    drivers: std.ArrayList(anim.Driver) = .empty,
    world_cache: ?struct { frame: i32, value: Matrix } = null,
    resolving: bool = false,
    surface: pathtrace.Material = .{},
    body: ?struct { sim: *Simulation, index: usize } = null,
    color: [3]u8 = .{ 160, 178, 205 },
    keys: std.ArrayList(tr.Key) = .empty,
    keyed_quaternion: ?bool = null,
    steps: std.ArrayList(Step) = .empty,
    cached: ?struct { frame: i32, value: Mesh } = null,
    visiting: bool = false,

    fn patch(self: *Object, p: Patch) !void {
        const t = &self.transform;
        if (p.matrix) |matrix| {
            if (p.rotation != null or p.quaternion != null or p.scale != null or p.location != null or self.keys.items.len != 0) return error.MixedTransform;
            t.* = .{ .matrix = matrix };
        } else {
            if (t.matrix != null or (p.rotation != null and p.quaternion != null)) return error.MixedTransform;
            if (p.location) |v| t.location = v;
            if (p.scale) |v| t.scale = v;
            if (p.rotation) |v| {
                t.rotation = v;
                t.quaternion = null;
            }
            if (p.quaternion) |v| t.quaternion = v;
        }
        _ = try tr.local(t.*);
    }

    pub fn world(self: *Object, frame: i32) !Matrix {
        return self.resolve(frame, 0);
    }

    fn resolve(self: *Object, frame: i32, depth: usize) anyerror!Matrix {
        if (self.world_cache) |cache| if (cache.frame == frame) return cache.value;
        if (self.body) |body| return (try body.sim.poses(frame))[body.index];
        if (self.resolving) return error.ConstraintCycle;
        if (depth >= 128) return error.GraphTooDeep;
        self.resolving = true;
        defer self.resolving = false;
        var sampled = try tr.sample(self.transform, self.keys.items, frame);
        if (self.strips) |opts| sampled = try nla.sample(sampled, opts, frame);
        for (self.drivers.items) |driver| try driver.apply(&sampled, frame);
        var m = try tr.local(sampled);
        if (self.parent) |parent| m = tr.mul(try parent.resolve(frame, depth + 1), m);
        for (self.constraints.items) |c| {
            const target = if (c.target) |t| try t.resolve(frame, depth + 1) else null;
            m = try constraints.apply(m, target, c.options);
        }
        for (m) |row| for (row) |x| if (!std.math.isFinite(x)) return error.NonFinite;
        self.world_cache = .{ .frame = frame, .value = m };
        return m;
    }

    pub fn evaluated(self: *Object, scene: *Scene, frame: i32, depth: usize) anyerror!Mesh {
        if (self.cached) |cache| if (cache.frame == frame) return cache.value;
        if (self.visiting) return error.GeometryCycle;
        if (depth >= 64) return error.GraphTooDeep;
        self.visiting = true;
        defer self.visiting = false;
        const a = scene.arena;
        var out = try anim.morph(a, self.data.base, self.data.shapes.items, frame);
        for (self.steps.items) |step| {
            scene.index.* = step.operation;
            out = switch (step.action) {
                .strokes => |params| try strokes.apply(a, out, params, frame),
                .sculpt => |params| try sculpt.apply(a, out, params, frame),
                .cloth => |params| try cloth.apply(a, out, params, frame),
                .deform => |params| try deform.apply(a, out, params, frame),
                .nodes => |params| try nodes.apply(a, out, params, frame),
                .liquid => |params| try liquid.apply(a, out, params, frame),
                .particles => |params| try particles.apply(a, out, params, frame),
                .generate => |params| try generate.apply(a, out, params, frame),
                .lattice => |params| try lattice.apply(a, out, params, frame),
                .armature => |params| try armature.apply(a, out, params, frame),
                .modifier => |params| try modifiers.apply(a, out, params),
                .shrinkwrap => |params| blk: {
                    const target = try params.target.evaluated(scene, frame, depth + 1);
                    scene.index.* = step.operation;
                    const relative = tr.mul(try tr.inverse(try params.target.world(frame)), try self.world(frame));
                    break :blk try shrinkwrap.apply(a, out, target, relative, params.options);
                },
                .boolean => |params| blk: {
                    const other = try params.other.evaluated(scene, frame, depth + 1);
                    scene.index.* = step.operation;
                    const relative = tr.mul(try tr.inverse(try self.world(frame)), try params.other.world(frame));
                    break :blk try boolean.apply(a, out, try tr.transformed(a, other, relative), params.mode);
                },
                .instances => |points| blk: {
                    const positions = try points.evaluated(scene, frame, depth + 1);
                    scene.index.* = step.operation;
                    break :blk try geometry.instances(a, out, positions.vertices);
                },
            };
            scene.index.* = null;
        }
        self.cached = .{ .frame = frame, .value = out };
        return out;
    }
};

pub fn filename(name: Id) !void {
    if (name.len == 0 or name[0] == '.' or std.mem.findAny(u8, name, "/\\:\x00") != null) return error.InvalidFileName;
}
pub fn format(name: Id) !formats.Format {
    try filename(name);
    const ext = std.fs.path.extension(name);
    if (ext.len < 2) return error.InvalidFormat;
    return std.meta.stringToEnum(formats.Format, ext[1..]) orelse error.InvalidFormat;
}

// One deterministic simulation per requested frame, shared by all bodies.
pub const Simulation = struct {
    arena: Allocator,
    bodies: []const dynamics.Body,
    options: dynamics.Options,
    cache: ?struct { frame: i32, poses: []const Matrix } = null,

    pub fn bind(self: *Simulation, scene: *Scene) !void {
        for (self.bodies, 0..) |body, i| {
            const obj = try scene.get(body.id);
            if (obj.body != null) return error.DuplicateBody;
            if (obj.parent != null or obj.strips != null or obj.keys.items.len != 0 or obj.constraints.items.len != 0 or obj.drivers.items.len != 0 or !std.meta.eql(obj.transform, tr.Transform{})) return error.ConflictingBodyTransform;
            obj.body = .{ .sim = self, .index = i };
        }
    }
    fn poses(self: *Simulation, frame: i32) ![]const Matrix {
        if (self.cache) |cache| if (cache.frame == frame) return cache.poses;
        const values = try dynamics.simulate(self.arena, self.bodies, self.options, frame);
        self.cache = .{ .frame = frame, .poses = values };
        return values;
    }
};

pub const Input = struct { io: std.Io, directory: std.Io.Dir };
pub const Scene = struct {
    arena: Allocator,
    index: *?usize,
    input: ?Input,
    objects: std.StringHashMapUnmanaged(*Object) = .empty,
    order: std.ArrayList(Id) = .empty,
    textures: std.StringHashMapUnmanaged(@import("texture.zig").Image) = .empty,
    collections: std.StringHashMapUnmanaged([]const Id) = .empty,

    pub fn select(self: *Scene, ids: ?[]const Id, collection: ?Id, rendering: bool) ![]const Id {
        if (ids != null and collection != null) return error.AmbiguousSelection;
        const list = if (collection) |name| self.collections.get(name) orelse return error.MissingCollection else ids orelse self.order.items;
        var selected: std.ArrayList(Id) = .empty;
        for (list) |id| {
            const obj = try self.get(id);
            if (rendering and obj.hidden) continue;
            try selected.append(self.arena, id);
        }
        return selected.items;
    }

    fn prepareSurface(self: *Scene, material: *pathtrace.Material) !void {
        if (material.shader) |*graph| {
            if (graph.nodes.len > 64) return error.InvalidShader;
            const shader = @import("shader.zig");
            const program = try self.arena.dupe(shader.Node, graph.nodes);
            for (program) |*node| {
                if (node.resolved != null) return error.InvalidShader;
                if (node.op != .image) continue;
                const file = node.file orelse return error.MissingTexture;
                try filename(file);
                if (!std.mem.endsWith(u8, file, ".png")) return error.InvalidFormat;
                const entry = try self.textures.getOrPut(self.arena, file);
                if (!entry.found_existing) {
                    const input = self.input orelse return error.InputDirectoryRequired;
                    const bytes = try input.directory.readFileAlloc(input.io, file, self.arena, .limited(64 << 20));
                    entry.value_ptr.* = try @import("texture.zig").decode(self.arena, bytes);
                }
                node.resolved = entry.value_ptr.*;
            }
            graph.nodes = program;
        }
        try material.validate();
    }

    fn duplicate(self: *Scene, id: Id, source: Id, linked: bool) !void {
        const original = try self.get(source);
        try self.add(id, original.data.base);
        const copy = try self.get(id);
        const storage = copy.data;
        copy.* = original.*;
        // Evaluation has not started. Duplicate mutable lists but share immutable
        // arrays, and optionally share the entire authored mesh data block.
        copy.steps = try original.steps.clone(self.arena);
        copy.keys = try original.keys.clone(self.arena);
        copy.drivers = try original.drivers.clone(self.arena);
        copy.constraints = try original.constraints.clone(self.arena);
        if (!linked) {
            copy.data = storage;
            copy.data.shapes = try original.data.shapes.clone(self.arena);
        }
    }

    pub fn get(self: *Scene, id: Id) !*Object {
        return self.objects.get(id) orelse error.MissingId;
    }

    fn add(self: *Scene, id: Id, source: Mesh) !void {
        if (self.objects.contains(id)) return error.DuplicateId;
        const obj = try self.arena.create(Object);
        obj.* = .{ .data = try self.arena.create(Data) };
        obj.data.* = .{ .base = source };
        try self.objects.put(self.arena, id, obj);
        try self.order.append(self.arena, id);
    }

    pub fn apply(self: *Scene, raw: Value, i: usize) !void {
        self.index.* = i;
        if (raw != .object or (raw.object.get("op") orelse return error.InvalidOperation) != .string) return error.InvalidOperation;
        const header = try std.json.parseFromValueLeaky(struct { op: Id, id: Id }, self.arena, raw, .{ .ignore_unknown_fields = true });
        const id = header.id;
        if (id.len == 0) return error.InvalidOperation;
        const op = std.meta.stringToEnum(Op, header.op) orelse return error.InvalidOperation;
        const a = self.arena;
        try checkOptions(op, raw);
        switch (op) {
            .cube, .plane, .grid, .sphere, .cylinder, .cone, .torus, .circle, .icosphere => return self.add(id, try primitives.create(a, try decode(primitives.Options, a, raw))),
            // Edit the authored mesh. Modifiers always evaluate above it, even
            // when a modifier was registered earlier in the operation list.
            .extrude, .inset, .bevel, .subdivide, .merge, .delete => {
                const obj = try self.get(id);
                if (obj.data.shapes.items.len != 0) return error.ShapeTopologyLocked;
                obj.data.base = try edit.apply(a, obj.data.base, try decode(edit.Options, a, raw));
                return;
            },
            .mirror, .weld, .array, .solidify, .triangulate, .subdivision => return (try self.get(id)).steps.append(a, .{ .operation = i, .action = .{ .modifier = try decode(modifiers.Options, a, raw) } }),
            else => {},
        }
        var body = raw;
        _ = body.object.swapRemove("id");
        _ = body.object.swapRemove("op");
        switch (op) {
            .empty => {
                _ = try decode(struct {}, a, body);
                try self.add(id, .{ .vertices = &.{}, .faces = &.{} });
            },
            .duplicate => {
                const opts = try decode(struct { source: Id, linked: bool = false }, a, body);
                try self.duplicate(id, opts.source, opts.linked);
            },
            .collection => {
                if (self.collections.contains(id)) return error.DuplicateCollection;
                const opts = try decode(struct { ids: []const Id = &.{}, children: []const Id = &.{} }, a, body);
                var seen: std.StringHashMapUnmanaged(void) = .empty;
                var members: std.ArrayList(Id) = .empty;
                for (opts.ids) |name| {
                    _ = try self.get(name);
                    if (!(try seen.getOrPut(a, name)).found_existing) try members.append(a, name);
                }
                for (opts.children) |child| {
                    const items = self.collections.get(child) orelse return error.MissingCollection;
                    for (items) |name| if (!(try seen.getOrPut(a, name)).found_existing) {
                        try members.append(a, name);
                    };
                }
                try self.collections.put(a, id, members.items);
            },
            .visibility => {
                const opts = try decode(struct { hidden: bool }, a, body);
                (try self.get(id)).hidden = opts.hidden;
            },
            .text => {
                const text = @import("text.zig");
                const opts = try decode(text.Options, a, body);
                try filename(opts.file);
                const input = self.input orelse return error.InputDirectoryRequired;
                const font = try input.directory.readFileAlloc(input.io, opts.file, a, .limited(32 << 20));
                try self.add(id, try text.create(a, font, opts));
            },
            .field => try self.add(id, try @import("field.zig").create(a, try decode(@import("field.zig").Options, a, body))),
            .curve => try self.add(id, try curve.create(a, try decode(curve.Options, a, body))),
            .paint => {
                const paint = @import("paint.zig");
                const obj = try self.get(id);
                obj.data.base = try paint.apply(a, obj.data.base, try decode(paint.Options, a, body));
            },
            .uv => {
                const uv = @import("uv.zig");
                const obj = try self.get(id);
                obj.data.base = try uv.apply(a, obj.data.base, try decode(uv.Options, a, body));
            },
            .topology => {
                const obj = try self.get(id);
                if (obj.data.shapes.items.len != 0) return error.ShapeTopologyLocked;
                obj.data.base = try topology.apply(a, obj.data.base, try decode(topology.Options, a, body));
            },
            .mesh => try self.add(id, try mesh.validate(a, try decode(Mesh, a, body))),
            .import => {
                const args = try decode(struct { file: Id, name: ?Id = null }, a, body);
                try filename(args.file);
                const native = std.mem.endsWith(u8, args.file, ".blend");
                if (!native and args.name != null) return error.UnknownField;
                const fmt = if (native) null else try format(args.file);
                const input = self.input orelse return error.InputDirectoryRequired;
                const bytes = try input.directory.readFileAlloc(input.io, args.file, a, .limited(128 << 20));
                const decoded = if (native)
                    try @import("blend.zig").decode(a, bytes, args.name)
                else if (fmt == .gltf)
                    try @import("fmt_gltf.zig").decodeScene(a, bytes, .{ .io = input.io, .dir = input.directory })
                else
                    try formats.decode(a, fmt.?, bytes);
                try self.add(id, decoded);
            },
            .transform => try (try self.get(id)).patch(try decode(Patch, a, body)),
            .keyframe => {
                const obj = try self.get(id);
                if (obj.transform.matrix != null) return error.MixedTransform;
                const key = try decode(tr.Key, a, body);
                if (key.location == null and key.scale == null and key.rotation == null and key.quaternion == null) return error.EmptyKeyframe;
                if (key.rotation != null and key.quaternion != null) return error.MixedTransform;
                if (key.rotation != null or key.quaternion != null) {
                    const is_quaternion = key.quaternion != null;
                    if (obj.keyed_quaternion) |prev| if (prev != is_quaternion) return error.MixedTransform;
                    obj.keyed_quaternion = is_quaternion;
                }
                _ = try tr.sample(obj.transform, &.{key}, key.frame);
                try obj.keys.append(a, key);
            },
            .constraint => {
                const obj = try self.get(id);
                const options = try decode(constraints.Options, a, body);
                try options.validate();
                const target = if (options.target) |ref| try self.get(ref) else null;
                try obj.constraints.append(a, .{ .options = options, .target = target });
            },
            .nla => {
                const obj = try self.get(id);
                if (obj.strips != null) return error.DuplicateNla;
                const opts = try decode(nla.Options, a, body);
                _ = try nla.sample(obj.transform, opts, 1);
                obj.strips = opts;
            },
            .fcurve => {
                const obj = try self.get(id);
                const driver = try decode(anim.Driver, a, body);
                var t = obj.transform;
                try driver.apply(&t, 1);
                try obj.drivers.append(a, driver);
            },
            .shape_key => {
                const obj = try self.get(id);
                const shape = try decode(anim.Shape, a, body);
                if (shape.vertices.len != obj.data.base.vertices.len) return error.InvalidShapeCount;
                try shape.strength.validate();
                try obj.data.shapes.append(a, shape);
            },
            .strokes => try (try self.get(id)).steps.append(a, .{ .operation = i, .action = .{ .strokes = try decode(strokes.Options, a, body) } }),
            .sculpt => try (try self.get(id)).steps.append(a, .{ .operation = i, .action = .{ .sculpt = try decode(sculpt.Options, a, body) } }),
            .cloth => try (try self.get(id)).steps.append(a, .{ .operation = i, .action = .{ .cloth = try decode(cloth.Options, a, body) } }),
            .deform => try (try self.get(id)).steps.append(a, .{ .operation = i, .action = .{ .deform = try decode(deform.Options, a, body) } }),
            .nodes => try (try self.get(id)).steps.append(a, .{ .operation = i, .action = .{ .nodes = try decode(nodes.Options, a, body) } }),
            .liquid => try (try self.get(id)).steps.append(a, .{ .operation = i, .action = .{ .liquid = try decode(liquid.Options, a, body) } }),
            .particles => try (try self.get(id)).steps.append(a, .{ .operation = i, .action = .{ .particles = try decode(particles.Options, a, body) } }),
            .generate => try (try self.get(id)).steps.append(a, .{ .operation = i, .action = .{ .generate = try decode(generate.Options, a, body) } }),
            .lattice => try (try self.get(id)).steps.append(a, .{ .operation = i, .action = .{ .lattice = try decode(lattice.Options, a, body) } }),
            .armature => try (try self.get(id)).steps.append(a, .{ .operation = i, .action = .{ .armature = try decode(armature.Options, a, body) } }),
            .material => {
                var args = try decode(struct { color: [3]u8, surface: pathtrace.Material = .{} }, a, body);
                try self.prepareSurface(&args.surface);
                const obj = try self.get(id);
                obj.color = args.color;
                obj.surface = args.surface;
            },
            .parent => {
                const args = try decode(struct { parent: Id }, a, body);
                const obj = try self.get(id);
                const p = try self.get(args.parent);
                var ancestor: ?*const Object = p;
                while (ancestor) |other| : (ancestor = other.parent) if (other == obj) return error.ParentCycle;
                obj.parent = p;
            },
            .instances => {
                const args = try decode(struct { points: Id }, a, body);
                try (try self.get(id)).steps.append(a, .{ .operation = i, .action = .{ .instances = try self.get(args.points) } });
            },
            .shrinkwrap => {
                const options = try decode(shrinkwrap.Options, a, body);
                const target = try self.get(options.target);
                try (try self.get(id)).steps.append(a, .{ .operation = i, .action = .{ .shrinkwrap = .{ .target = target, .options = options } } });
            },
            .boolean => {
                const args = try decode(struct { other: Id, mode: Id }, a, body);
                const mode: boolean.Mode = if (std.mem.eql(u8, args.mode, "union")) .union_ else std.meta.stringToEnum(boolean.Mode, args.mode) orelse return error.InvalidBoolean;
                try (try self.get(id)).steps.append(a, .{ .operation = i, .action = .{ .boolean = .{ .other = try self.get(args.other), .mode = mode } } });
            },
            else => unreachable,
        }
    }
};

fn decode(comptime T: type, a: Allocator, v: Value) !T {
    return std.json.parseFromValueLeaky(T, a, v, .{});
}
