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
    apply_transform,
    clear_transform,
    join,
    origin,
    remove,
    separate,
    convert,
    make_single_user,
    parent,
    parent_clear,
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
        .extrude => &.{ "face", "faces", "region", "distance" },
        .inset => &.{ "face", "faces", "region", "distance", "even" },
        .bevel => &.{"distance"},
        .subdivide => &.{},
        .merge => &.{"vertices"},
        .delete => &.{ "vertices", "faces" },
        .array => &.{ "offset", "count" },
        .mirror => &.{"axis"},
        .weld => &.{"distance"},
        .solidify => &.{"thickness"},
        .triangulate => &.{ "quad_method", "ngon_method", "min_vertices" },
        .subdivision => &.{"levels"},
        .apply_transform, .clear_transform => &.{ "location", "rotation", "scale" },
        .join => &.{"objects"},
        .origin => &.{ "mode", "point" },
        .remove => &.{},
        .convert => &.{} ,
        .make_single_user => &.{},
        .parent_clear => &.{"mode"},
        .separate => &.{"ids"},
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
const OriginOptions = struct {
    mode: enum { geometry, geometry_to_origin, surface_mass, volume_mass, cursor },
    point: ?Vec = null,
};
const ParentClearOptions = struct {
    mode: enum { clear, keep_transform, clear_inverse },
};
const ApplyOptions = struct {
    location: bool = true,
    rotation: bool = true,
    scale: bool = true,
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

    /// Bake selected transform components into the authored mesh (and
    /// shape keys), resetting them on the object. Direct children keep
    /// their world placement through an adjusted local matrix.
    fn applyTransform(self: *Scene, obj: *Object, opts: ApplyOptions) !void {
        const a = self.arena;
        if (obj.transform.matrix != null) return error.MixedTransform;
        if (obj.keys.items.len != 0 or obj.strips != null or obj.drivers.items.len != 0 or obj.constraints.items.len != 0)
            return error.AnimatedTransform;
        if (obj.body != null) return error.ConflictingBodyTransform;
        var it = self.objects.valueIterator();
        while (it.next()) |entry| {
            if (entry.* != obj and entry.*.data == obj.data) return error.SharedData;
        }
        var next = obj.transform;
        if (opts.location) next.location = .{ 0, 0, 0 };
        if (opts.rotation) {
            next.rotation = .{ 0, 0, 0 };
            next.quaternion = null;
        }
        if (opts.scale) next.scale = .{ 1, 1, 1 };
        const old = try tr.local(obj.transform);
        const new = try tr.local(next);
        const delta = tr.mul(try tr.inverse(new), old);
        // Children are compensated before the parent basis changes.
        it = self.objects.valueIterator();
        while (it.next()) |entry| {
            const child = entry.*;
            if (child.parent != obj) continue;
            if (child.keys.items.len != 0 or child.strips != null or child.drivers.items.len != 0 or child.constraints.items.len != 0)
                return error.AnimatedTransform;
            const compensated = tr.mul(tr.mul(try tr.inverse(new), old), try tr.local(child.transform));
            child.transform = .{ .matrix = compensated };
            child.world_cache = null;
            child.cached = null;
        }
        obj.data.base = try tr.transformed(a, obj.data.base, delta);
        for (obj.data.shapes.items) |*shape| {
            const verts = try a.alloc(Vec, shape.vertices.len);
            for (verts, shape.vertices) |*dst, src| dst.* = tr.point(delta, src);
            shape.vertices = verts;
        }
        obj.transform = next;
        obj.world_cache = null;
        obj.cached = null;
    }

    /// Reset selected transform components to identity without touching
    /// the authored mesh; children follow the new world placement.
    /// Keyed channels still override the cleared basis when sampled.
    fn clearTransform(self: *Scene, obj: *Object, opts: ApplyOptions) !void {
        if (obj.transform.matrix != null) return error.MixedTransform;
        if (obj.body != null) return error.ConflictingBodyTransform;
        if (opts.location) obj.transform.location = .{ 0, 0, 0 };
        if (opts.rotation) {
            obj.transform.rotation = .{ 0, 0, 0 };
            if (obj.transform.quaternion != null) obj.transform.quaternion = .{ 1, 0, 0, 0 };
        }
        if (opts.scale) obj.transform.scale = .{ 1, 1, 1 };
        _ = try tr.local(obj.transform);
        self.invalidateWorlds(obj);
    }

    /// Join other objects' authored meshes into the target at frame 1,
    /// in listed order, then remove them. Their evaluation steps are
    /// discarded with them (Blender does not apply them); the target's
    /// steps stay. Attributes union by name and domain with zero fill.
    fn join(self: *Scene, target: *Object, ids: []const Id) !void {
        const a = self.arena;
        if (ids.len == 0) return error.InvalidSelection;
        var others: std.ArrayList(*Object) = .empty;
        for (ids) |id| {
            const obj = try self.get(id);
            if (obj == target) return error.InvalidSelection;
            for (others.items) |seen| if (seen == obj) return error.InvalidSelection;
            try others.append(a, obj);
        }
        const joined = others.items;
        for (joined) |obj| {
            if (obj.body != null or target.body != null) return error.ConflictingBodyTransform;
            if (obj.data.shapes.items.len != 0 or target.data.shapes.items.len != 0) return error.JoinShapeKeys;
            if (!std.meta.eql(obj.surface, target.surface)) return error.JoinMaterialMismatch;
        }
        // Nothing that stays may reference an object being removed.
        var it = self.objects.valueIterator();
        while (it.next()) |entry| {
            const obj = entry.*;
            var stays = obj == target;
            for (joined) |other| if (obj == other) {
                stays = false;
            };
            if (!stays and obj != target) {
                var is_joined = false;
                for (joined) |other| if (obj == other) {
                    is_joined = true;
                };
                if (!is_joined) stays = true;
            }
            if (!stays) continue;
            for (joined) |other| {
                if (obj.parent == other) return error.JoinReferenced;
                for (obj.constraints.items) |c| if (c.target == other) return error.JoinReferenced;
                for (obj.steps.items) |step| {
                    const refs = switch (step.action) {
                        .boolean => |params| params.other == other,
                        .shrinkwrap => |params| params.target == other,
                        .instances => |points| points == other,
                        else => false,
                    };
                    if (refs) return error.JoinReferenced;
                }
            }
        }
        const parts = try a.alloc(Mesh, joined.len + 1);
        parts[0] = target.data.base;
        const target_world = try target.world(1);
        const inverse = try tr.inverse(target_world);
        for (joined, parts[1..]) |obj, *part| {
            part.* = try tr.transformed(a, obj.data.base, tr.mul(inverse, try obj.world(1)));
        }
        var vertex_count: usize = 0;
        var face_count: usize = 0;
        var corner_count: usize = 0;
        var edge_count: usize = 0;
        var any_uv = false;
        for (parts) |part| {
            vertex_count += part.vertices.len;
            face_count += part.faces.len;
            edge_count += part.edges.len;
            for (part.faces) |f| corner_count += f.len;
            any_uv = any_uv or part.uvs != null;
        }
        const vertices = try a.alloc(Vec, vertex_count);
        const faces = try a.alloc(mesh.Face, face_count);
        const edges = try a.alloc(mesh.Edge, edge_count);
        const uvs = if (any_uv) try a.alloc(mesh.UV, corner_count) else null;
        if (uvs) |values| for (values) |*v| {
            v.* = .{ 0, 0 };
        };
        const Accum = struct { name: []const u8, domain: @TypeOf(@as(mesh.Attribute, undefined).domain), values: []f64 };
        var names: std.ArrayList(Accum) = .empty;
        for (parts) |part| if (part.attributes) |attrs| for (attrs) |attr| {
            var found = false;
            for (names.items) |old| if (old.domain == attr.domain and std.mem.eql(u8, old.name, attr.name)) {
                found = true;
            };
            if (!found) {
                const values = try a.alloc(f64, switch (attr.domain) {
                    .point => vertex_count,
                    .face => face_count,
                    .corner => corner_count,
                });
                @memset(values, 0);
                try names.append(a, .{ .name = attr.name, .domain = attr.domain, .values = values });
            }
        };
        var vo: usize = 0;
        var fo: usize = 0;
        var co: usize = 0;
        var eo: usize = 0;
        for (parts) |part| {
            @memcpy(vertices[vo..][0..part.vertices.len], part.vertices);
            for (part.faces, 0..) |f, fi| {
                const out = try a.alloc(u32, f.len);
                for (f, out) |old, *new| new.* = old + @as(u32, @intCast(vo));
                faces[fo + fi] = out;
            }
            for (part.edges, 0..) |e, ei| edges[eo + ei] = .{ e[0] + @as(u32, @intCast(vo)), e[1] + @as(u32, @intCast(vo)) };
            var part_corners: usize = 0;
            for (part.faces) |f| part_corners += f.len;
            if (uvs != null and part.uvs != null) @memcpy(uvs.?[co..][0..part_corners], part.uvs.?);
            if (part.attributes) |attrs| for (attrs) |attr| {
                for (names.items) |*out| {
                    if (out.domain != attr.domain or !std.mem.eql(u8, out.name, attr.name)) continue;
                    const offset = switch (attr.domain) {
                        .point => vo,
                        .face => fo,
                        .corner => co,
                    };
                    @memcpy(out.values[offset..][0..attr.values.len], attr.values);
                }
            };
            vo += part.vertices.len;
            fo += part.faces.len;
            co += part_corners;
            eo += part.edges.len;
        }
        var merged: Mesh = .{ .vertices = vertices, .faces = faces, .edges = edges, .uvs = uvs };
        if (names.items.len != 0) {
            const attrs = try a.alloc(mesh.Attribute, names.items.len);
            for (names.items, attrs) |accum, *attr| attr.* = .{ .name = accum.name, .domain = accum.domain, .values = accum.values };
            merged.attributes = attrs;
        }
        merged = try mesh.validate(a, merged);
        // Detach if another object shares the target data block.
        it = self.objects.valueIterator();
        var shared = false;
        while (it.next()) |entry| {
            if (entry.* != target and entry.*.data == target.data) shared = true;
        }
        if (shared) {
            const fresh = try a.create(Data);
            fresh.* = .{ .base = merged };
            target.data = fresh;
        } else target.data.base = merged;
        target.cached = null;
        for (ids) |id| {
            _ = self.objects.remove(id);
            for (self.order.items, 0..) |name, i| if (std.mem.eql(u8, name, id)) {
                _ = self.order.orderedRemove(i);
                break;
            };
        }
        var keys: std.ArrayList(Id) = .empty;
        var key_it = self.collections.keyIterator();
        while (key_it.next()) |key| try keys.append(a, key.*);
        for (keys.items) |name| {
            const members = self.collections.get(name).?;
            var kept: std.ArrayList(Id) = .empty;
            for (members) |member| {
                var removed = false;
                for (ids) |id| if (std.mem.eql(u8, member, id)) {
                    removed = true;
                };
                if (!removed) try kept.append(a, member);
            }
            try self.collections.put(a, name, kept.items);
        }
    }

    fn centerOf(m: Mesh, mode: @TypeOf(@as(OriginOptions, undefined).mode)) !Vec {
        switch (mode) {
            .geometry, .geometry_to_origin => {
                var sum: Vec = .{ 0, 0, 0 };
                for (m.vertices) |v| for (0..3) |j| {
                    sum[j] += v[j];
                };
                const n: f64 = @floatFromInt(m.vertices.len);
                return .{ sum[0] / n, sum[1] / n, sum[2] / n };
            },
            .surface_mass, .volume_mass => {
                var total: f64 = 0;
                var accum: Vec = .{ 0, 0, 0 };
                for (m.faces) |f| {
                    if (f.len < 3) continue;
                    const a = m.vertices[f[0]];
                    for (1..f.len - 1) |i| {
                        const b = m.vertices[f[i]];
                        const c = m.vertices[f[i + 1]];
                        const u = [3]f64{ b[0] - a[0], b[1] - a[1], b[2] - a[2] };
                        const v = [3]f64{ c[0] - a[0], c[1] - a[1], c[2] - a[2] };
                        const cr = [3]f64{ u[1] * v[2] - u[2] * v[1], u[2] * v[0] - u[0] * v[2], u[0] * v[1] - u[1] * v[0] };
                        if (mode == .surface_mass) {
                            const area = 0.5 * @sqrt(cr[0] * cr[0] + cr[1] * cr[1] + cr[2] * cr[2]);
                            total += area;
                            for (0..3) |j| accum[j] += area * (a[j] + b[j] + c[j]) / 3;
                        } else {
                            const vol = (a[0] * (b[1] * c[2] - b[2] * c[1]) +
                                a[1] * (b[2] * c[0] - b[0] * c[2]) +
                                a[2] * (b[0] * c[1] - b[1] * c[0])) / 6;
                            total += vol;
                            for (0..3) |j| accum[j] += vol * (a[j] + b[j] + c[j]) / 4;
                        }
                    }
                }
                if (total == 0) return if (mode == .surface_mass) error.ZeroArea else error.ZeroVolume;
                return .{ accum[0] / total, accum[1] / total, accum[2] / total };
            },
            .cursor => unreachable,
        }
    }

    fn invalidateWorlds(self: *Scene, root: *Object) void {
        var it = self.objects.valueIterator();
        while (it.next()) |entry| {
            var cursor: ?*Object = entry.*;
            while (cursor) |o| : (cursor = o.parent) {
                if (o == root) {
                    entry.*.world_cache = null;
                    entry.*.cached = null;
                    break;
                }
            }
        }
    }

    fn parentClear(self: *Scene, obj: *Object, opts: ParentClearOptions) !void {
        // No parent: every mode is a no-op. This transform model has
        // no parent-inverse slot (direct parenting composes the
        // parent's world with the authored local transform), so
        // clearing the inverse is also a no-op that keeps the parent.
        if (obj.parent == null or opts.mode == .clear_inverse) return;
        if (opts.mode == .keep_transform) {
            if (obj.body != null) return error.ConflictingBodyTransform;
            if (obj.keys.items.len != 0 or obj.strips != null or obj.drivers.items.len != 0 or obj.constraints.items.len != 0)
                return error.AnimatedTransform;
            obj.transform = try tr.decompose(try obj.world(1), obj.transform);
        }
        obj.parent = null;
        self.invalidateWorlds(obj);
    }

    /// Give the object its own copy of shared mesh data; a sole user
    /// is left untouched. Only the authored mesh (base and shape
    /// keys) is unlinked, matching the reference's obdata category.
    fn makeSingleUser(self: *Scene, obj: *Object) !void {
        var it = self.objects.valueIterator();
        while (it.next()) |entry| {
            if (entry.* != obj and entry.*.data == obj.data) break;
        } else return;
        const fresh = try self.arena.create(Data);
        fresh.* = .{ .base = obj.data.base, .shapes = try obj.data.shapes.clone(self.arena) };
        obj.data = fresh;
    }

    fn setOrigin(self: *Scene, obj: *Object, opts: OriginOptions) !void {
        const a = self.arena;
        if (obj.transform.matrix != null) return error.MixedTransform;
        if (obj.keys.items.len != 0 or obj.strips != null or obj.drivers.items.len != 0 or obj.constraints.items.len != 0)
            return error.AnimatedTransform;
        if (obj.body != null) return error.ConflictingBodyTransform;
        if (opts.mode != .cursor and obj.data.base.vertices.len == 0) return;
        const center = if (opts.mode == .cursor)
            (opts.point orelse return error.MissingPoint)
        else
            try centerOf(obj.data.base, opts.mode);
        // Detach shared data before rewriting the base mesh.
        var shared_it = self.objects.valueIterator();
        var shared = false;
        while (shared_it.next()) |entry| if (entry.* != obj and entry.*.data == obj.data) {
            shared = true;
        };
        if (shared) {
            const fresh = try a.create(Data);
            fresh.* = .{ .base = obj.data.base, .shapes = try obj.data.shapes.clone(a) };
            obj.data = fresh;
        }
        if (opts.mode == .geometry_to_origin) {
            const shift = try tr.local(.{ .location = .{ -center[0], -center[1], -center[2] } });
            obj.data.base = try tr.transformed(a, obj.data.base, shift);
            for (obj.data.shapes.items) |*shape| {
                const verts = try a.alloc(Vec, shape.vertices.len);
                for (verts, shape.vertices) |*dst, src| dst.* = tr.point(shift, src);
                shape.vertices = verts;
            }
            obj.cached = null;
            return;
        }
        const goal = if (opts.mode == .cursor) center else tr.point(try obj.world(1), center);
        const parent_world = if (obj.parent) |p| try p.world(1) else try tr.local(.{});
        var next = obj.transform;
        next.location = tr.point(try tr.inverse(parent_world), goal);
        const old = try tr.local(obj.transform);
        const new = try tr.local(next);
        const delta = tr.mul(try tr.inverse(new), old);
        var it = self.objects.valueIterator();
        while (it.next()) |entry| {
            const child = entry.*;
            if (child.parent != obj) continue;
            if (child.keys.items.len != 0 or child.strips != null or child.drivers.items.len != 0 or child.constraints.items.len != 0)
                return error.AnimatedTransform;
            child.transform = .{ .matrix = tr.mul(delta, try tr.local(child.transform)) };
            child.world_cache = null;
            child.cached = null;
        }
        obj.data.base = try tr.transformed(a, obj.data.base, delta);
        for (obj.data.shapes.items) |*shape| {
            const verts = try a.alloc(Vec, shape.vertices.len);
            for (verts, shape.vertices) |*dst, src| dst.* = tr.point(delta, src);
            shape.vertices = verts;
        }
        obj.transform = next;
        obj.world_cache = null;
        obj.cached = null;
    }

    fn eraseObjects(self: *Scene, ids: []const Id) !void {
        const a = self.arena;
        for (ids) |id| {
            _ = self.objects.remove(id);
            for (self.order.items, 0..) |name, i| if (std.mem.eql(u8, name, id)) {
                _ = self.order.orderedRemove(i);
                break;
            };
        }
        var keys: std.ArrayList(Id) = .empty;
        var key_it = self.collections.keyIterator();
        while (key_it.next()) |key| try keys.append(a, key.*);
        for (keys.items) |name| {
            const members = self.collections.get(name).?;
            var kept: std.ArrayList(Id) = .empty;
            for (members) |member| {
                var removed = false;
                for (ids) |id| if (std.mem.eql(u8, member, id)) {
                    removed = true;
                };
                if (!removed) try kept.append(a, member);
            }
            try self.collections.put(a, name, kept.items);
        }
    }

    fn removeObject(self: *Scene, id: Id, obj: *Object) !void {
        var it = self.objects.valueIterator();
        while (it.next()) |entry| {
            const other = entry.*;
            if (other == obj) continue;
            for (other.constraints.items) |c| if (c.target == obj) return error.ObjectReferenced;
            for (other.steps.items) |step| {
                const refs = switch (step.action) {
                    .boolean => |params| params.other == obj,
                    .shrinkwrap => |params| params.target == obj,
                    .instances => |points| points == obj,
                    else => false,
                };
                if (refs) return error.ObjectReferenced;
            }
        }
        // Like Blender's delete, children become roots and keep their
        // authored local transform (their world placement changes).
        it = self.objects.valueIterator();
        while (it.next()) |entry| {
            const child = entry.*;
            if (child.parent != obj) continue;
            child.parent = null;
            child.world_cache = null;
            child.cached = null;
        }
        try self.eraseObjects(&.{id});
    }

    fn separate(self: *Scene, id: Id, obj: *Object, ids: []const Id) !void {
        const a = self.arena;
        if (obj.data.shapes.items.len != 0) return error.SeparateShapeKeys;
        if (obj.body != null) return error.ConflictingBodyTransform;
        const base = try mesh.validate(a, obj.data.base);
        const none = std.math.maxInt(u32);
        const parent = try a.alloc(u32, base.vertices.len);
        for (parent, 0..) |*p, i| p.* = @intCast(i);
        const find = struct {
            fn root(parents: []u32, x: u32) u32 {
                var r = x;
                while (parents[r] != r) r = parents[r];
                var c = x;
                while (parents[c] != r) {
                    const next = parents[c];
                    parents[c] = r;
                    c = next;
                }
                return r;
            }
        }.root;
        for (base.edges) |e| {
            const ra = find(parent, e[0]);
            const rb = find(parent, e[1]);
            if (ra != rb) parent[@max(ra, rb)] = @min(ra, rb);
        }
        var roots: std.ArrayList(u32) = .empty;
        for (0..base.vertices.len) |i| {
            const r = find(parent, @intCast(i));
            if (std.mem.indexOfScalar(u32, roots.items, r) == null) try roots.append(a, r);
        }
        std.mem.sort(u32, roots.items, {}, std.sort.asc(u32));
        if (ids.len + 1 != roots.items.len) return error.PartCountMismatch;
        if (roots.items.len == 1) return;
        const offsets = try a.alloc(u32, base.faces.len + 1);
        offsets[0] = 0;
        for (base.faces, 0..) |f, i| offsets[i + 1] = offsets[i] + @as(u32, @intCast(f.len));
        const parts = try a.alloc(Mesh, roots.items.len);
        for (roots.items, parts) |root, *part| {
            const remap = try a.alloc(u32, base.vertices.len);
            @memset(remap, none);
            var verts: std.ArrayList(Vec) = .empty;
            for (base.vertices, 0..) |v, i| if (find(parent, @intCast(i)) == root) {
                remap[i] = @intCast(verts.items.len);
                try verts.append(a, v);
            };
            var faces: std.ArrayList(mesh.Face) = .empty;
            var corners: std.ArrayList(u32) = .empty;
            const Attrs = struct { point: ?usize = null };
            _ = Attrs;
            for (base.faces, 0..) |f, fi| {
                if (find(parent, f[0]) != root) continue;
                const out = try a.alloc(u32, f.len);
                for (f, out) |old, *new| new.* = remap[old];
                try faces.append(a, out);
                for (0..f.len) |j| try corners.append(a, offsets[fi] + @as(u32, @intCast(j)));
            }
            var edges: std.ArrayList(mesh.Edge) = .empty;
            for (base.edges) |e| if (find(parent, e[0]) == root) {
                try edges.append(a, .{ remap[e[0]], remap[e[1]] });
            };
            var out_mesh: Mesh = .{ .vertices = verts.items, .faces = faces.items, .edges = edges.items };
            if (base.uvs) |uvs| {
                const values = try a.alloc(mesh.UV, corners.items.len);
                for (corners.items, values) |src, *dst| dst.* = uvs[src];
                out_mesh.uvs = values;
            }
            if (base.attributes) |attrs| {
                const out_attrs = try a.alloc(mesh.Attribute, attrs.len);
                for (attrs, out_attrs) |attr, *out| {
                    const values = try a.alloc(f64, switch (attr.domain) {
                        .point => verts.items.len,
                        .face => faces.items.len,
                        .corner => corners.items.len,
                    });
                    switch (attr.domain) {
                        .point => for (base.vertices, 0..) |_, i| if (remap[i] != none) {
                            values[remap[i]] = attr.values[i];
                        },
                        .face => {
                            var slot: usize = 0;
                            for (base.faces, 0..) |f, fi| if (find(parent, f[0]) == root) {
                                values[slot] = attr.values[fi];
                                slot += 1;
                            };
                        },
                        .corner => for (corners.items, values) |src, *dst| {
                            dst.* = attr.values[src];
                        },
                    }
                    out.* = .{ .name = attr.name, .domain = attr.domain, .values = values };
                }
                out_mesh.attributes = out_attrs;
            }
            part.* = try mesh.validate(a, out_mesh);
        }
        // Detach shared data, then hand each extra part a duplicated object.
        var shared_it = self.objects.valueIterator();
        var shared = false;
        while (shared_it.next()) |entry| if (entry.* != obj and entry.*.data == obj.data) {
            shared = true;
        };
        if (shared) {
            const fresh = try a.create(Data);
            fresh.* = .{ .base = parts[0] };
            obj.data = fresh;
        } else obj.data.base = parts[0];
        obj.cached = null;
        for (ids, parts[1..]) |new_id, part| {
            try self.duplicate(new_id, id, false);
            const copy = try self.get(new_id);
            copy.data.base = part;
            copy.cached = null;
        }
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
            .join => {
                const opts = try decode(struct { objects: []const Id }, a, body);
                try self.join(try self.get(id), opts.objects);
            },
            .origin => {
                const opts = try decode(OriginOptions, a, body);
                try self.setOrigin(try self.get(id), opts);
            },
            .remove => {
                _ = try decode(struct {}, a, body);
                try self.removeObject(id, try self.get(id));
            },
            .separate => {
                const opts = try decode(struct { ids: []const Id = &.{} }, a, body);
                try self.separate(id, try self.get(id), opts.ids);
            },
            .convert => {
                _ = try decode(struct {}, a, body);
                const obj = try self.get(id);
                if (obj.body != null) return error.ConflictingBodyTransform;
                const baked = try obj.evaluated(self, 1, 0);
                const fresh = try a.create(Data);
                fresh.* = .{ .base = baked };
                obj.data = fresh;
                obj.steps.clearRetainingCapacity();
                obj.cached = null;
            },
            .make_single_user => {
                _ = try decode(struct {}, a, body);
                try self.makeSingleUser(try self.get(id));
            },
            .transform => try (try self.get(id)).patch(try decode(Patch, a, body)),
            .apply_transform => {
                const opts = try decode(ApplyOptions, a, body);
                try self.applyTransform(try self.get(id), opts);
            },
            .clear_transform => {
                const opts = try decode(ApplyOptions, a, body);
                try self.clearTransform(try self.get(id), opts);
            },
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
            .parent_clear => {
                const opts = try decode(ParentClearOptions, a, body);
                try self.parentClear(try self.get(id), opts);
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
