//! Batch scene evaluation. All slices borrow from the job arena or input bytes.
const std = @import("std");
pub const mesh = @import("mesh.zig");
pub const transform = @import("transform.zig");
pub const formats = @import("formats.zig");
pub const render = @import("render.zig");
pub const pathtrace = @import("pathtrace.zig");
pub const compositor = @import("compositor.zig");
pub const sequencer = @import("sequencer.zig");
pub const dynamics = @import("dynamics.zig");
const runtime = @import("scene.zig");
const geometry = @import("geometry.zig");
const Vec = mesh.Vec;
const Id = []const u8;
const Allocator = std.mem.Allocator;

const Request = struct {
    id: Id,
    frame: i32 = 1,
    outputs: []const enum { mesh, world_matrix, world_bounds, counts, normals, uvs, attributes, area, volume },
};
const Export = struct { file: Id, template: ?Id = null, name: ?Id = null, ids: ?[]const Id = null, collection: ?Id = null, frame: i32 = 1 };
const Render = struct { file: Id, ids: ?[]const Id = null, collection: ?Id = null, frame: i32 = 1, camera: ?Id = null, options: render.Options = .{}, pathtrace: ?pathtrace.Options = null, compositor: ?compositor.Options = null };
const Case = struct {
    version: u32,
    operations: []const std.json.Value,
    inspect: []const Request,
    exports: []const Export = &.{},
    renders: []const Render = &.{},
    sequences: []const sequencer.Options = &.{},
    bodies: []const dynamics.Body = &.{},
    physics: dynamics.Options = .{},
};
const Result = struct {
    id: Id,
    frame: i32,
    mesh: ?mesh.Mesh = null,
    world_matrix: ?mesh.Matrix = null,
    world_bounds: ?[2]Vec = null,
    counts: ?struct { vertices: usize, edges: usize, faces: usize } = null,
    normals: ?[]const Vec = null,
    uvs: ?[]const mesh.UV = null,
    attributes: ?[]const mesh.Attribute = null,
    area: ?f64 = null,
    volume: ?f64 = null,
};
pub const Artifact = struct { version: u32 = 1, results: []const Result };
pub const File = struct { name: Id, bytes: []const u8 };
pub const Job = struct { artifact: Artifact, files: []const File };

fn inspect(scene: *runtime.Scene, req: Request) !Result {
    const obj = try scene.get(req.id);
    const m = try obj.evaluated(scene, req.frame, 0);
    const world = try obj.world(req.frame);
    var result: Result = .{ .id = req.id, .frame = req.frame };
    for (req.outputs) |output| switch (output) {
        .mesh => result.mesh = m,
        .world_matrix => result.world_matrix = world,
        .world_bounds => result.world_bounds = try transform.bounds(world, m.vertices),
        .counts => result.counts = .{ .vertices = m.vertices.len, .faces = m.faces.len, .edges = m.edges.len },
        .normals => result.normals = try m.normals(scene.arena),
        .uvs => result.uvs = m.uvs orelse &.{},
        .attributes => result.attributes = m.attributes orelse &.{},
        .area, .volume => {
            const stats = geometry.measure(m);
            if (output == .area) result.area = stats.area else result.volume = stats.volume;
        },
    };
    return result;
}

fn exportFile(scene: *runtime.Scene, req: Export) !File {
    try runtime.filename(req.file);
    const native = std.mem.endsWith(u8, req.file, ".blend");
    if (!native and (req.name != null or req.template != null)) return error.UnknownField;
    const fmt = if (native) null else try runtime.format(req.file);
    const ids = try scene.select(req.ids, req.collection, false);
    const a = scene.arena;
    const parts = try a.alloc(mesh.Mesh, ids.len);
    var count: usize = 0;
    for (ids) |id| {
        const obj = try scene.get(id);
        const local = try obj.evaluated(scene, req.frame, 0);
        if (local.vertices.len == 0) continue;
        parts[count] = try transform.transformed(a, local, try obj.world(req.frame));
        count += 1;
    }
    const merged = try geometry.join(a, parts[0..count]);
    if (native) {
        const name = req.template orelse return error.MissingTemplate;
        try runtime.filename(name);
        if (!std.mem.endsWith(u8, name, ".blend")) return error.InvalidTemplate;
        const input = scene.input orelse return error.InputDirectoryRequired;
        const template = try input.directory.readFileAlloc(input.io, name, a, .limited(128 << 20));
        return .{ .name = req.file, .bytes = try @import("blend.zig").encode(a, template, req.name, merged) };
    }
    return .{ .name = req.file, .bytes = try formats.encode(a, fmt.?, merged) };
}

fn renderImage(scene: *runtime.Scene, req: Render) !sequencer.Image {
    try runtime.filename(req.file);
    if (!std.mem.endsWith(u8, req.file, ".png")) return error.InvalidFormat;
    const ids = try scene.select(req.ids, req.collection, true);
    var camera = req.options;
    if (req.camera) |name| {
        const pose = try (try scene.get(name)).world(req.frame);
        for (0..3) |i| {
            camera.eye[i] = pose[i][3];
            camera.target[i] = pose[i][3] - pose[i][2];
            camera.up[i] = pose[i][1];
        }
    }
    const a = scene.arena;
    const pixels = if (req.pathtrace) |options| blk: {
        const instances = try a.alloc(pathtrace.Instance, ids.len);
        for (ids, instances) |id, *instance| {
            const obj = try scene.get(id);
            instance.* = .{ .mesh = try obj.evaluated(scene, req.frame, 0), .matrix = try obj.world(req.frame), .color = obj.color, .material = obj.surface };
        }
        break :blk try pathtrace.pixels(a, instances, camera, options);
    } else blk: {
        const instances = try a.alloc(render.Instance, ids.len);
        for (ids, instances) |id, *instance| {
            const obj = try scene.get(id);
            instance.* = .{ .mesh = try obj.evaluated(scene, req.frame, 0), .matrix = try obj.world(req.frame), .color = obj.color };
        }
        break :blk try render.pixels(a, instances, camera);
    };
    const w = camera.width;
    const h = camera.height;
    const final = if (req.compositor) |options| try compositor.apply(a, pixels, w, h, options) else pixels;
    return .{ .name = req.file, .width = w, .height = h, .pixels = final };
}

/// Compute all requested files before the CLI writes any of them. On operation
/// failure index identifies the zero-based operation, including deferred steps.
pub fn run(arena: Allocator, input: []const u8, index: *?usize, source: ?runtime.Input) !Job {
    index.* = null;
    const case = try std.json.parseFromSliceLeaky(Case, arena, input, .{});
    if (case.version != 1) return error.UnsupportedVersion;
    var scene: runtime.Scene = .{ .arena = arena, .index = index, .input = source };
    for (case.operations, 0..) |op, i| try scene.apply(op, i);
    index.* = null;
    var simulation = runtime.Simulation{ .arena = arena, .bodies = case.bodies, .options = case.physics };
    try simulation.bind(&scene);
    const results = try arena.alloc(Result, case.inspect.len);
    for (case.inspect, results) |req, *r| r.* = try inspect(&scene, req);
    var names: std.StringHashMapUnmanaged(void) = .empty;
    const frames = try arena.alloc(sequencer.Image, case.renders.len);
    const files = try arena.alloc(File, case.exports.len + case.renders.len + case.sequences.len);
    for (case.exports, 0..) |req, i| {
        if ((try names.getOrPut(arena, req.file)).found_existing) return error.DuplicateOutput;
        files[i] = try exportFile(&scene, req);
    }
    for (case.renders, frames, case.exports.len..) |req, *frame, i| {
        if ((try names.getOrPut(arena, req.file)).found_existing) return error.DuplicateOutput;
        frame.* = try renderImage(&scene, req);
        files[i] = .{ .name = req.file, .bytes = try render.encodeRgb(arena, frame.width, frame.height, frame.pixels) };
    }
    for (case.sequences, case.exports.len + case.renders.len..) |req, i| {
        try runtime.filename(req.file);
        if (!std.mem.endsWith(u8, req.file, ".png")) return error.InvalidFormat;
        if ((try names.getOrPut(arena, req.file)).found_existing) return error.DuplicateOutput;
        const pixels = try sequencer.compose(arena, frames, req);
        files[i] = .{ .name = req.file, .bytes = try render.encodeRgb(arena, req.width, req.height, pixels) };
    }
    // Validate deferred actions even on objects that were not inspected.
    for (scene.order.items) |id| {
        const obj = try scene.get(id);
        if (obj.world_cache == null) _ = try obj.world(1);
        if (obj.cached == null) _ = try obj.evaluated(&scene, 1, 0);
    }
    return .{ .artifact = .{ .results = results }, .files = files };
}

pub fn evaluate(arena: Allocator, input: []const u8, index: *?usize) !Artifact {
    return (try run(arena, input, index, null)).artifact;
}

test "empty controller does not invalidate UV exports" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var index: ?usize = null;
    const job = try run(arena.allocator(),
        \\{"version":1,"operations":[{"op":"empty","id":"cam"},{"op":"plane","id":"p"},
        \\{"op":"uv","id":"p","mode":"planar"}],"inspect":[],"exports":[{"file":"p.obj"}]}
    , &index, null);
    try std.testing.expect(std.mem.find(u8, job.files[0].bytes, "vt ") != null);
}

test "instance on expired emitter yields empty geometry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var index: ?usize = null;
    const artifact = try evaluate(arena.allocator(),
        \\{"version":1,"operations":[{"op":"plane","id":"source"},{"op":"particles","id":"source","count":1,"lifetime":2},
        \\{"op":"cube","id":"x"},{"op":"instances","id":"x","points":"source"}],
        \\"inspect":[{"id":"x","frame":1,"outputs":["counts"]},{"id":"x","frame":49,"outputs":["counts"]}]}
    , &index);
    try std.testing.expectEqual(8, artifact.results[0].counts.?.vertices);
    try std.testing.expectEqual(0, artifact.results[1].counts.?.vertices);
}

test "mixed rotation channels are rejected before sampling" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var index: ?usize = null;
    try std.testing.expectError(error.MixedTransform, evaluate(arena.allocator(),
        \\{"version":1,"operations":[{"op":"empty","id":"x"},{"op":"keyframe","id":"x","frame":1,"rotation":[0,0,1]},
        \\{"op":"keyframe","id":"x","frame":2,"quaternion":[1,0,0,0]}],"inspect":[]}
    , &index));
}

test "cycle in procedural inputs fails even when uninspected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var index: ?usize = null;
    try std.testing.expectError(error.GeometryCycle, evaluate(arena.allocator(),
        \\{"version":1,"operations":[{"op":"cube","id":"a"},{"op":"cube","id":"b"},
        \\{"op":"instances","id":"a","points":"b"},{"op":"instances","id":"b","points":"a"}],"inspect":[]}
    , &index));
    try std.testing.expectEqual(@as(?usize, 3), index);
}

test "boolean dependencies use sampled relative transforms when seeking" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var index: ?usize = null;
    const artifact = try evaluate(arena.allocator(),
        \\{"version":1,"operations":[{"op":"cube","id":"a"},{"op":"cube","id":"b"},
        \\{"op":"boolean","id":"a","other":"b","mode":"intersection"},
        \\{"op":"keyframe","id":"b","frame":1,"location":[0,0,0]},
        \\{"op":"keyframe","id":"b","frame":3,"location":[2,0,0]}],"inspect":[
        \\{"id":"a","frame":2,"outputs":["volume"]},{"id":"a","frame":1,"outputs":["volume"]},
        \\{"id":"a","frame":2,"outputs":["volume"]}]}
    , &index);
    for (artifact.results, [_]f64{ 4, 8, 4 }) |r, expected| try std.testing.expectApproxEqAbs(expected, r.volume.?, 1e-8);
}

test "negative standalone extrusion has outward winding for subsequent booleans" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var index: ?usize = null;
    const artifact = try evaluate(arena.allocator(),
        \\{"version":1,"operations":[{"op":"plane","id":"x"},{"op":"extrude","id":"x","distance":-1},
        \\{"op":"cube","id":"y"},{"op":"boolean","id":"x","other":"y","mode":"intersection"}],
        \\"inspect":[{"id":"x","outputs":["volume"]}]}
    , &index);
    try std.testing.expectApproxEqAbs(4.0, artifact.results[0].volume.?, 1e-8);
}

test "operation tags cannot be enum ordinals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var index: ?usize = null;
    try std.testing.expectError(error.InvalidOperation, evaluate(arena.allocator(),
        \\{"version":1,"operations":[{"op":0,"id":"x"}],"inspect":[]}
    , &index));
}

test "parent cycles fail at the operation that closes the loop" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var index: ?usize = null;
    try std.testing.expectError(error.ParentCycle, evaluate(arena.allocator(),
        \\{"version":1,"operations":[{"op":"cube","id":"a"},{"op":"cube","id":"b"},
        \\{"op":"parent","id":"a","parent":"b"},{"op":"parent","id":"b","parent":"a"}],"inspect":[]}
    , &index));
    try std.testing.expectEqual(@as(?usize, 3), index);
}

test "partial transforms preserve location and only requested outputs are populated" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var index: ?usize = null;
    const artifact = try evaluate(arena.allocator(),
        \\{"version":1,"operations":[{"op":"cube","id":"a"},{"op":"transform","id":"a","location":[2,0,0]},
        \\{"op":"transform","id":"a","scale":[-3,0,1]}],"inspect":[{"id":"a","frame":2,"outputs":["world_bounds"]}]}
    , &index);
    const r = artifact.results[0];
    try std.testing.expect(r.mesh == null and r.world_matrix == null);
    try std.testing.expectEqual([2]Vec{ .{ -1, 0, -1 }, .{ 5, 0, 1 } }, r.world_bounds.?);
}
