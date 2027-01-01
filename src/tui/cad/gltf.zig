//! glTF 2.0, as one .glb or as JSON with its buffers in data: URIs or
//! files beside it. The scene's nodes are walked and every primitive's
//! triangles or lines are added where its node puts them, turned from
//! glTF's Y-up to the Z-up everything else here uses.
//!
//! Accessors are decoded once each and kept, under one ceiling, since
//! a few bytes of JSON can ask for the same megabytes any number of
//! times. A node is drawn once however many parents claim it.

const std = @import("std");
pub const mesh = @import("mesh.zig");
const meshes = @import("meshes.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Mesh = mesh.Mesh;
const Error = mesh.Error;
const Vec = mesh.Vec;
const Color = mesh.Color;

/// Gives the bytes of a file named relative to the model, allocated
/// with the allocator it's handed, or null when there's no such file.
/// It's only asked for names that stay inside the model's directory.
pub const Files = struct {
    ctx: *anyopaque,
    load: *const fn (*anyopaque, Allocator, []const u8) ?[]u8,
};

/// Values one file's JSON may hold, which cost far more than its text.
const max_values = 3_000_000;
/// Numbers decoded from accessors, over the whole file.
const max_decoded = 48_000_000;
/// Bytes of buffers, which can all name one large file.
const max_loaded = 512 << 20;
/// Primitives visited, which can be many without drawing anything.
const max_visits = 4_000_000;
const max_targets = 64;
const max_sets = 8;
const Transform = meshes.Transform;

pub fn sniff(bytes: []const u8) bool {
    if (std.mem.startsWith(u8, bytes, "glTF")) return true;
    const text = std.mem.trimStart(u8, bytes[0..@min(bytes.len, 1024)], " \t\r\n\xef\xbb\xbf");
    if (text.len == 0 or text[0] != '{') return false;
    for ([_][]const u8{ "\"asset\"", "\"accessors\"", "\"meshes\"" }) |key|
        if (std.mem.find(u8, bytes, key) == null) return false;
    return true;
}

/// Reads a .glb or .gltf into `m`, which has to be empty.
pub fn parse(m: *Mesh, bytes: []const u8, files: ?Files) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
    defer arena_state.deinit();
    var r: Reader = .{ .m = m, .arena = arena_state.allocator(), .files = files };
    var json = std.mem.cutPrefix(u8, bytes, "\xef\xbb\xbf") orelse bytes;
    if (std.mem.startsWith(u8, bytes, "glTF")) json = try r.unpack(bytes);
    try countValues(json);
    r.root = std.json.parseFromSliceLeaky(Value, r.arena, json, .{ .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidCad,
    };
    try r.run();
}

fn countValues(json: []const u8) Error!void {
    var n: usize = 0;
    var quoted = false;
    var i: usize = 0;
    while (i < json.len) : (i += 1) switch (json[i]) {
        '"' => quoted = !quoted,
        '\\' => i += 1,
        ',', '[', '{', ':' => n += @intFromBool(!quoted),
        else => {},
    };
    if (n > max_values) return error.CadTooLarge;
}

/// An accessor's numbers, `width` to an element.
const Numbers = struct {
    items: []const f32,
    width: usize,
    component: Component = .f32,
    normalized: bool = false,

    fn float(n: Numbers) bool {
        return n.component == .f32 and !n.normalized;
    }

    fn vec(n: Numbers, i: usize) Vec {
        const c = n.items[i * 3 ..][0..3];
        return .{ c[0], c[1], c[2] };
    }

    fn count(n: Numbers) usize {
        return n.items.len / n.width;
    }
};

/// Where one accessor, or one half of a sparse one, keeps its numbers.
const Source = struct { bytes: []const u8, stride: usize, component: Component };

const Component = enum(u32) {
    i8 = 5120,
    u8 = 5121,
    i16 = 5122,
    u16 = 5123,
    u32 = 5125,
    f32 = 5126,

    fn size(c: Component) usize {
        return switch (c) {
            .i8, .u8 => 1,
            .i16, .u16 => 2,
            .u32, .f32 => 4,
        };
    }

    fn read(c: Component, bytes: []const u8, normalized: bool) f32 {
        const value: f32, const full: f32 = switch (c) {
            .i8 => .{ @floatFromInt(@as(i8, @bitCast(bytes[0]))), 127 },
            .u8 => .{ @floatFromInt(bytes[0]), 255 },
            .i16 => .{ @floatFromInt(std.mem.readInt(i16, bytes[0..2], .little)), 32767 },
            .u16 => .{ @floatFromInt(std.mem.readInt(u16, bytes[0..2], .little)), 65535 },
            .u32 => .{ @floatFromInt(std.mem.readInt(u32, bytes[0..4], .little)), 4294967296 },
            .f32 => return @bitCast(std.mem.readInt(u32, bytes[0..4], .little)),
        };
        return if (normalized) @max(-1, value / full) else value;
    }
};

const Reader = struct {
    m: *Mesh,
    arena: Allocator,
    files: ?Files,
    root: Value = .null,
    binary: ?[]const u8 = null,
    buffers: std.AutoHashMapUnmanaged(usize, []const u8) = .empty,
    accessors: std.AutoHashMapUnmanaged(usize, Numbers) = .empty,
    /// The first point of each POSITION accessor, for each mesh drawn,
    /// as exporters often cut one vertex list into many primitives.
    placed: std.AutoHashMapUnmanaged([2]usize, u32) = .empty,
    images: std.AutoHashMapUnmanaged(usize, ?u32) = .empty,
    image_bytes: usize = 0,
    poses: std.AutoHashMapUnmanaged(usize, Pose) = .empty,
    worlds: std.AutoHashMapUnmanaged(usize, Transform) = .empty,
    palettes: std.AutoHashMapUnmanaged(usize, []const Transform) = .empty,
    joint_count: usize = 0,
    work: usize = 64_000_000,
    drawn: usize = 0,
    loaded: usize = 0,
    requests: usize = 0,
    decoded: usize = 0,
    visits: usize = 0,
    clouds: bool = false,

    /// Finds the JSON chunk, and keeps the binary one.
    fn unpack(r: *Reader, bytes: []const u8) Error![]const u8 {
        if (bytes.len < 20) return error.InvalidCad;
        if (std.mem.readInt(u32, bytes[4..8], .little) != 2) return error.UnsupportedCad;
        const total = std.mem.readInt(u32, bytes[8..12], .little);
        if (total > bytes.len or total < 20) return error.InvalidCad;
        var json: ?[]const u8 = null;
        var rest = bytes[12..total];
        while (rest.len >= 8) {
            const len = std.mem.readInt(u32, rest[0..4], .little);
            const kind = rest[4..8];
            if (len > rest.len - 8) return error.InvalidCad;
            const body = rest[8..][0..len];
            rest = rest[8 + @as(usize, len) ..];
            if (json == null and std.mem.eql(u8, kind, "JSON")) json = body;
            if (r.binary == null and std.mem.eql(u8, kind, "BIN\x00")) r.binary = body;
        }
        return json orelse error.InvalidCad;
    }

    fn run(r: *Reader) Error!void {
        const asset = field(r.root, "asset") orelse return error.InvalidCad;
        if (field(asset, "version")) |v| {
            if (v != .string) return error.InvalidCad;
            if (!std.mem.startsWith(u8, v.string, "2")) return error.UnsupportedCad;
        }
        // Y-up to Z-up, by where each axis goes.
        const up: meshes.Transform = .{ 1, 0, 0, 0, 0, 1, 0, -1, 0, 0, 0, 0 };
        const nodes = list(r.root, "nodes");
        try r.animations();
        const Step = struct { node: usize, at: meshes.Transform, parent: ?[]const u8 = null, selected: bool = false };
        var steps: std.ArrayList(Step) = .empty;
        const seen = try r.arena.alloc(bool, nodes.len);
        @memset(seen, false);

        const scenes = list(r.root, "scenes");
        const chosen = try whole(r.root, "scene") orelse 0;
        if (scenes.len > 0) {
            if (chosen >= scenes.len) return error.InvalidCad;
            for (list(scenes[chosen], "nodes")) |n| try steps.append(r.arena, .{ .node = try toIndex(n), .at = up });
        } else {
            for (nodes) |n| for (list(n, "children")) |c| {
                const i = try toIndex(c);
                if (i >= nodes.len) return error.InvalidCad;
                seen[i] = true;
            };
            for (seen, 0..) |child, i| if (!child) try steps.append(r.arena, .{ .node = i, .at = up });
            @memset(seen, false);
        }
        const Draw = struct { node: usize, index: usize, owner: ?u32 };
        var draws: std.ArrayList(Draw) = .empty;
        while (steps.pop()) |step| {
            if (step.node >= nodes.len) return error.InvalidCad;
            if (seen[step.node]) continue;
            seen[step.node] = true;
            const node = nodes[step.node];
            const id = try std.fmt.allocPrint(r.arena, "node:{d}", .{step.node});
            const index = try whole(node, "mesh");
            const label = stringField(node, "name") orelse if (index) |i| stringField(try r.item("meshes", i), "name") orelse id else id;
            try r.m.catalog.node(r.m.gpa, id, label, step.parent);
            const selected = step.selected or r.matches(id, label);
            const at = meshes.compose(try local(node, r.poses.get(step.node) orelse .{}), step.at);
            try r.worlds.put(r.arena, step.node, at);
            if (selected) if (index) |i| try draws.append(r.arena, .{ .node = step.node, .index = i, .owner = r.m.catalog.current });
            for (list(node, "children")) |c| try steps.append(r.arena, .{ .node = try toIndex(c), .at = at, .parent = id, .selected = selected });
        }
        // Joints can live in another branch (even outside selection),
        // visited after the mesh. Only emit geometry once all worlds exist.
        for (draws.items) |draw| {
            r.m.catalog.current = draw.owner;
            try r.drawMesh(draw.index, r.worlds.get(draw.node).?, draw.node);
        }
        // A library of meshes nobody placed is still worth a look.
        if (nodes.len == 0) for (list(r.root, "meshes"), 0..) |entry, i| {
            const id = try std.fmt.allocPrint(r.arena, "mesh:{d}", .{i});
            const name = stringField(entry, "name") orelse id;
            try r.m.catalog.node(r.m.gpa, id, name, null);
            if (r.matches(id, name)) try r.drawMesh(i, up, null);
        };
        if (r.m.triangles.items.len == 0 and r.m.lines.items.len == 0)
            return if (r.clouds) error.UnsupportedCad else error.InvalidCad;
    }

    fn matches(r: *Reader, id: []const u8, name: []const u8) bool {
        const selected = r.m.pose.select orelse return true;
        return std.mem.eql(u8, selected, id) or std.mem.eql(u8, selected, name);
    }

    fn animations(r: *Reader) Error!void {
        const requested = r.m.pose.animation;
        var found = false;
        for (list(r.root, "animations"), 0..) |clip, i| {
            const name = stringField(clip, "name") orelse try std.fmt.allocPrint(r.arena, "animation:{d}", .{i});
            const active = !found and requested != null and std.mem.eql(u8, requested.?, name);
            const samplers = list(clip, "samplers");
            var seconds: f64 = 0;
            for (samplers) |sampler| {
                const input = (whole(sampler, "input") catch null) orelse continue;
                const a = r.item("accessors", input) catch continue;
                const max = list(a, "max");
                // glTF requires a time bound, but some exporters omit it.
                const end: f64 = if (max.len == 1) real(max[0]) catch continue else blk: {
                    const times = r.accessor(input) catch |err| switch (err) {
                        error.CadTooLarge, error.OutOfMemory => return err,
                        else => continue,
                    };
                    if (times.width != 1) continue;
                    break :blk times.items[times.count() - 1];
                };
                if (std.math.isFinite(end)) seconds = @max(seconds, end);
            }
            try r.m.catalog.clip(r.m.gpa, name, seconds);
            if (!active) continue;
            found = true;
            for (list(clip, "channels")) |channel| {
                const target = field(channel, "target") orelse continue;
                const node = try whole(target, "node") orelse continue;
                if (node >= list(r.root, "nodes").len) return error.InvalidCad;
                const path = stringField(target, "path") orelse continue;
                const rotation = std.mem.eql(u8, path, "rotation");
                const scale = std.mem.eql(u8, path, "scale");
                const weights = std.mem.eql(u8, path, "weights");
                if (!weights and !rotation and !scale and !std.mem.eql(u8, path, "translation")) continue;
                const index = try whole(channel, "sampler") orelse return error.InvalidCad;
                if (index >= samplers.len) return error.InvalidCad;
                const sampler = samplers[index];
                const times = try r.accessor(try whole(sampler, "input") orelse return error.InvalidCad);
                const values = try r.accessor(try whole(sampler, "output") orelse return error.InvalidCad);
                if (!values.float() and !((weights or rotation) and values.normalized and values.component != .u32 and values.component != .f32)) return error.InvalidCad;
                const mode = stringField(sampler, "interpolation") orelse "LINEAR";
                const entry = try r.poses.getOrPut(r.arena, node);
                if (!entry.found_existing) entry.value_ptr.* = .{};
                try r.spend(times.items.len);
                if (weights) {
                    if (values.width != 1 or entry.value_ptr.weights != null) return error.InvalidCad;
                    const n = try r.item("nodes", node);
                    const model = try r.item("meshes", try whole(n, "mesh") orelse return error.InvalidCad);
                    const count = try targetCount(model);
                    if (count == 0) return error.InvalidCad;
                    const out = try r.arena.alloc(f64, count);
                    try sampleInto(times, values, mode, r.m.pose.seconds, out, false);
                    entry.value_ptr.weights = out;
                    continue;
                }
                if (values.width != @as(usize, if (rotation) 4 else 3)) return error.InvalidCad;
                const value = try sample(times, values, mode, r.m.pose.seconds);
                if (rotation) entry.value_ptr.rotation = value else if (scale) entry.value_ptr.scale = value[0..3].* else entry.value_ptr.move = value[0..3].*;
            }
        }
        if (requested != null and !found) return error.InvalidCad;
    }

    fn spend(r: *Reader, n: usize) Error!void {
        if (n > r.work) return error.CadTooLarge;
        r.work -= n;
    }

    fn palette(r: *Reader, index: usize) Error![]const Transform {
        if (r.palettes.get(index)) |cached| return cached;
        const skin = try r.item("skins", index);
        const joints = list(skin, "joints");
        if (joints.len == 0) return error.InvalidCad;
        if (joints.len > 65536 or joints.len > 262144 - r.joint_count) return error.CadTooLarge;
        r.joint_count += joints.len;
        if (try whole(skin, "skeleton")) |root| if (!r.worlds.contains(root)) return error.InvalidCad;
        const inverse = if (try whole(skin, "inverseBindMatrices")) |i| try r.accessor(i) else null;
        if (inverse) |a| if (a.width != 16 or !a.float() or a.count() < joints.len) return error.InvalidCad;
        const result = try r.arena.alloc(Transform, joints.len);
        var seen: std.AutoHashMapUnmanaged(usize, void) = .empty;
        defer seen.deinit(r.m.gpa);
        for (joints, result, 0..) |joint, *out, i| {
            const node = try toIndex(joint);
            if ((try seen.getOrPut(r.m.gpa, node)).found_existing) return error.InvalidCad;
            out.* = r.worlds.get(node) orelse return error.InvalidCad;
            if (inverse) |a| {
                const data = a.items[i * 16 ..][0..16];
                var bind: Transform = undefined;
                for (0..4) |col| {
                    if (data[col * 4 + 3] != @as(f32, if (col == 3) 1 else 0)) return error.InvalidCad;
                    for (0..3) |k| bind[col * 3 + k] = data[col * 4 + k];
                }
                out.* = meshes.compose(bind, out.*);
            }
            for (out.*) |c| if (!std.math.isFinite(c)) return error.InvalidCad;
        }
        try r.palettes.put(r.arena, index, result);
        return result;
    }

    fn targetCount(model: Value) Error!usize {
        const primitives = list(model, "primitives");
        if (primitives.len == 0) return error.InvalidCad;
        const n = list(primitives[0], "targets").len;
        return if (n <= max_targets) n else error.CadTooLarge;
    }

    fn drawMesh(r: *Reader, i: usize, at: Transform, node_index: ?usize) Error!void {
        const model = try r.item("meshes", i);
        const n = try targetCount(model);
        var storage: [max_targets]f64 = @splat(0);
        var weights: []const f64 = storage[0..n];
        _ = try floats(model, "weights", storage[0..n]);
        var joints: []const Transform = &.{};
        if (node_index) |id| {
            const node = try r.item("nodes", id);
            _ = try floats(node, "weights", storage[0..n]);
            if (r.poses.get(id)) |pose| weights = pose.weights orelse weights;
            if (try whole(node, "skin")) |skin| joints = try r.palette(skin);
        }
        r.drawn += 1;
        for (list(model, "primitives")) |p| try r.primitive(p, at, weights, joints);
    }

    const Set = struct { indices: Numbers, weights: Numbers };

    fn influences(r: *Reader, attributes: Value, count: usize, sets: *[max_sets]Set) Error![]const Set {
        try r.spend(attributes.object.keys().len);
        var pairs: usize = 0;
        for (attributes.object.keys()) |key| {
            if (std.mem.startsWith(u8, key, "JOINTS_") or std.mem.startsWith(u8, key, "WEIGHTS_")) pairs += 1;
        }
        if (pairs == 0 or pairs % 2 != 0) return error.InvalidCad;
        if (pairs > 2 * max_sets) return error.CadTooLarge;
        for (sets[0 .. pairs / 2], 0..) |*set, i| {
            var buf: [32]u8 = undefined;
            const j = try r.accessor(try whole(attributes, std.fmt.bufPrint(&buf, "JOINTS_{d}", .{i}) catch unreachable) orelse return error.InvalidCad);
            const w = try r.accessor(try whole(attributes, std.fmt.bufPrint(&buf, "WEIGHTS_{d}", .{i}) catch unreachable) orelse return error.InvalidCad);
            if (j.width != 4 or w.width != 4 or j.count() != count or w.count() != count) return error.InvalidCad;
            if (j.normalized or (j.component != .u8 and j.component != .u16)) return error.InvalidCad;
            if (!w.float() and !(w.normalized and (w.component == .u8 or w.component == .u16))) return error.InvalidCad;
            set.* = .{ .indices = j, .weights = w };
        }
        return sets[0 .. pairs / 2];
    }

    fn skinPoint(point: Vec, i: usize, sets: []const Set, joints: []const Transform) Error!Vec {
        // world(joint) * inverseBind maps directly to scene coordinates;
        // the skin node's transform cancels, even for a singular node.
        var sum: Vec = @splat(0);
        var total: f64 = 0;
        for (sets) |set| for (i * 4..i * 4 + 4) |k| {
            const index: usize = @intFromFloat(set.indices.items[k]); // unsigned byte/short
            const weight: f64 = set.weights.items[k];
            if (index >= joints.len or !(weight >= 0 and weight <= 1)) return error.InvalidCad;
            if (weight == 0) continue;
            total += weight;
            sum = mesh.add(sum, mesh.mul(meshes.apply(joints[index], point), weight));
        };
        if (total == 0) return error.InvalidCad;
        return mesh.mul(sum, 1 / total);
    }

    fn primitive(r: *Reader, p: Value, at: Transform, weights: []const f64, joints: []const Transform) Error!void {
        r.visits += 1;
        if (r.visits > max_visits) return error.CadTooLarge;
        const mode = try whole(p, "mode") orelse 4;
        if (mode > 6) return error.InvalidCad;
        if (mode == 0) {
            r.clouds = true;
            return;
        }
        const attributes = field(p, "attributes") orelse return error.InvalidCad;
        const place = try whole(attributes, "POSITION") orelse return;
        const order = try whole(p, "indices");
        // A compressed primitive may carry plain data as well, for
        // readers like this one.
        if (field(p, "extensions")) |e| if (field(e, "KHR_draco_mesh_compression") != null) {
            for ([_]?usize{ place, order }) |a| if (a) |i| {
                if (field(try r.item("accessors", i), "bufferView") == null) return error.UnsupportedCad;
            };
        };
        const positions = try r.accessor(place);
        if (positions.width != 3) return error.InvalidCad;
        const count = positions.count();
        const targets = list(p, "targets");
        if (field(p, "targets")) |v| if (v != .array or targets.len == 0) return error.InvalidCad;
        if (targets.len != weights.len) return error.InvalidCad;
        // Sharing POSITION does not imply sharing deltas or influences.
        const rigid = joints.len == 0 and targets.len == 0;
        const key = [2]usize{ r.drawn, place };
        const cached = if (rigid) r.placed.get(key) else null;
        const base: u32 = cached orelse @intCast(r.m.points.items.len);
        if (cached == null) {
            if (rigid) try r.placed.put(r.arena, key, base);
            var storage: [max_sets]Set = undefined;
            const sets = if (joints.len > 0) try r.influences(attributes, count, &storage) else &.{};
            try r.spend(count * (targets.len + 4 * sets.len));
            var deltas: [max_targets]?Numbers = undefined;
            for (targets, 0..) |target, k| {
                if (target != .object) return error.InvalidCad;
                deltas[k] = if (try whole(target, "POSITION")) |id| try r.accessor(id) else null;
                if (deltas[k]) |d| if (d.width != 3 or !d.float() or d.count() != count) return error.InvalidCad;
            }
            for (0..count) |i| {
                var point = positions.vec(i);
                for (deltas[0..targets.len], weights) |delta, w| {
                    if (delta) |d| point = mesh.add(point, mesh.mul(d.vec(i), w));
                }
                _ = try r.m.point(if (joints.len == 0) meshes.apply(at, point) else try skinPoint(point, i, sets, joints));
            }
        }
        var paint: Paint = .{ .base = base, .count = count, .factor = null };
        try r.material(p, attributes, mode >= 4, &paint);
        if (try whole(attributes, "COLOR_0")) |i| {
            const colors = try r.accessor(i);
            if ((colors.width != 3 and colors.width != 4) or colors.count() < count) return error.InvalidCad;
            paint.colors = colors;
        }
        if (order) |i| {
            paint.order = try r.accessor(i);
            if (paint.order.?.width != 1) return error.InvalidCad;
        }
        const n = if (paint.order) |o| o.count() else count;
        switch (mode) {
            1 => for (0..n / 2) |i| try paint.line(r.m, .{ i * 2, i * 2 + 1 }),
            2, 3 => {
                for (1..n) |i| try paint.line(r.m, .{ i - 1, i });
                if (mode == 2 and n > 2) try paint.line(r.m, .{ n - 1, 0 });
            },
            4 => for (0..n / 3) |i| try paint.triangle(r.m, .{ i * 3, i * 3 + 1, i * 3 + 2 }),
            5 => for (2..@max(2, n)) |i| try paint.triangle(r.m, .{ i - 2, i - 1 + i % 2, i - i % 2 }),
            else => for (2..@max(2, n)) |i| try paint.triangle(r.m, .{ 0, i - 1, i }),
        }
    }

    /// Turns places in a primitive's order into coloured geometry.
    const Paint = struct {
        base: u32,
        count: usize,
        factor: ?Vec,
        colors: ?Numbers = null,
        texture: ?Mapping = null,
        surface: ?mesh.Material = null,
        detail: ?Numbers = null,
        order: ?Numbers = null,

        fn vertex(p: Paint, i: usize) Error!u32 {
            // Indices past 2^24 lose bits as floats, but no mesh this
            // reads has that many points.
            const at = if (p.order) |o| meshes.index(o.items[i]) orelse return error.InvalidCad else @as(u32, @intCast(i));
            return if (at < p.count) at else error.InvalidCad;
        }

        fn color(p: Paint, v: []const u32) ?Color {
            const colors = p.colors orelse return if (p.factor) |f| srgb(f) else null;
            var sum: Vec = @splat(0);
            for (v) |i| for (&sum, colors.items[i * colors.width ..][0..3]) |*s, c| {
                s.* += c;
            };
            for (&sum, p.factor orelse .{ 1, 1, 1 }) |*s, f| s.* *= f / @as(f64, @floatFromInt(v.len));
            return srgb(sum);
        }

        fn line(p: Paint, m: *Mesh, at: [2]usize) Error!void {
            const v = [2]u32{ try p.vertex(at[0]), try p.vertex(at[1]) };
            try m.line(.{ p.base + v[0], p.base + v[1] }, p.color(&v));
        }

        fn triangle(p: Paint, m: *Mesh, at: [3]usize) Error!void {
            const v = [3]u32{ try p.vertex(at[0]), try p.vertex(at[1]), try p.vertex(at[2]) };
            const index = m.triangles.items.len;
            try m.triangle(.{ p.base + v[0], p.base + v[1], p.base + v[2] }, p.color(&v));
            if (p.texture) |tex| {
                if (coordinates(tex.coords, v)) |uv| try m.mapTexture(index, tex.id, uv);
            }
            if (p.surface) |mat| {
                const uv = if (p.detail) |coords| coordinates(coords, v) else null;
                try m.mapMaterial(index, mat, uv);
            }
        }

        fn coordinates(coords: Numbers, v: [3]u32) ?[3][2]f64 {
            var uv: [3][2]f64 = undefined;
            for (&uv, v) |*pair, vertex_index| {
                for (pair, coords.items[2 * vertex_index ..][0..2]) |*out, value| {
                    if (!std.math.isFinite(value) or @abs(value) > 1e6) return null;
                    out.* = value;
                }
            }
            return uv;
        }
    };

    const Mapping = struct { id: u32, coords: Numbers };

    fn material(r: *Reader, p: Value, attributes: Value, surface: bool, paint: *Paint) Error!void {
        const m = try r.item("materials", try whole(p, "material") orelse return);
        const pbr = field(m, "pbrMetallicRoughness") orelse Value.null;
        var out: [4]f64 = @splat(1);
        if (try floats(pbr, "baseColorFactor", &out)) paint.factor = out[0..3].*;
        if (!surface) return;
        const mode = stringField(m, "alphaMode") orelse "OPAQUE";
        var mat: mesh.Material = .{
            .metallic = if (field(pbr, "metallicFactor")) |v| try real(v) else 1,
            .roughness = if (field(pbr, "roughnessFactor")) |v| try real(v) else 1,
            .alpha = out[3],
            .alpha_mode = if (std.mem.eql(u8, mode, "MASK")) .mask else if (std.mem.eql(u8, mode, "BLEND")) .blend else .@"opaque",
            .alpha_cutoff = if (field(m, "alphaCutoff")) |v| try real(v) else 0.5,
        };
        if (r.m.decode_texture != null) {
            paint.texture = try r.optionalMapping(field(pbr, "baseColorTexture"), attributes, paint.count);
            const normal = field(m, "normalTexture");
            if (try r.optionalMapping(normal, attributes, paint.count)) |map| {
                mat.normal_texture = map.id;
                if (field(normal.?, "scale")) |v| mat.normal_scale = try real(v);
                paint.detail = map.coords;
            }
            if (try r.optionalMapping(field(pbr, "metallicRoughnessTexture"), attributes, paint.count)) |map| {
                // The preview has one shared detail UV channel. Prefer the
                // normal map when the packed map uses different coordinates.
                if (paint.detail == null or paint.detail.?.items.ptr == map.coords.items.ptr) {
                    mat.metallic_roughness_texture = map.id;
                    paint.detail = map.coords;
                }
            }
            if (paint.texture) |base| {
                if (paint.detail != null and paint.detail.?.items.ptr == base.coords.items.ptr) paint.detail = null;
            }
        }
        paint.surface = mat;
    }

    fn optionalMapping(r: *Reader, info: ?Value, attributes: Value, count: usize) Error!?Mapping {
        // Leave the base colour visible for missing images and unusable UVs.
        return r.mapping(info orelse return null, attributes, count) catch |err| switch (err) {
            error.OutOfMemory, error.CadTooLarge => return err,
            else => null,
        };
    }

    fn mapping(r: *Reader, info: Value, attributes: Value, count: usize) Error!?Mapping {
        var key: [32]u8 = undefined;
        const name = std.fmt.bufPrint(&key, "TEXCOORD_{d}", .{try whole(info, "texCoord") orelse 0}) catch unreachable;
        const coords = try r.accessor(try whole(attributes, name) orelse return null);
        if (coords.width != 2 or coords.count() < count) return null;
        const tex = try r.item("textures", try whole(info, "index") orelse return null);
        const i = try whole(tex, "source") orelse return null;
        const image = try r.item("images", i);
        if (!r.images.contains(i)) {
            if (r.images.count() >= 256) return null;
            // Cache failures too: many primitives can use the same image.
            try r.images.put(r.arena, i, null);
            const bytes = if (field(image, "uri")) |uri| blk: {
                if (uri != .string) return null;
                break :blk try r.resolve(uri.string, true);
            } else try r.viewBytes(try r.item("bufferViews", try whole(image, "bufferView") orelse return null));
            if (bytes.len > (128 << 20) - r.image_bytes) return null;
            r.image_bytes += bytes.len;
            r.images.getPtr(i).?.* = r.m.addTexture(bytes) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => null,
            };
        }
        return .{ .id = r.images.get(i).? orelse return null, .coords = coords };
    }

    fn item(r: *Reader, name: []const u8, i: usize) Error!Value {
        const all = list(r.root, name);
        return if (i < all.len) all[i] else error.InvalidCad;
    }

    fn accessor(r: *Reader, i: usize) Error!Numbers {
        if (r.accessors.get(i)) |n| return n;
        const a = try r.item("accessors", i);
        const kind = field(a, "type") orelse return error.InvalidCad;
        if (kind != .string) return error.InvalidCad;
        const width: usize = if (std.mem.eql(u8, kind.string, "SCALAR"))
            1
        else if (std.mem.eql(u8, kind.string, "VEC2"))
            2
        else if (std.mem.eql(u8, kind.string, "VEC3"))
            3
        else if (std.mem.eql(u8, kind.string, "VEC4"))
            4
        else if (std.mem.eql(u8, kind.string, "MAT4"))
            16
        else
            return error.InvalidCad;
        const count = try whole(a, "count") orelse return error.InvalidCad;
        if (count == 0) return error.InvalidCad;
        if (count > (max_decoded - r.decoded) / width) return error.CadTooLarge;
        const normalized = if (field(a, "normalized")) |v| switch (v) {
            .bool => v.bool,
            else => return error.InvalidCad,
        } else false;
        const component = try componentOf(a);

        // Checked against the bytes before anything is allocated. Only
        // a sparse accessor can leave its data out, meaning zeros.
        const source: ?Source = if (field(a, "bufferView") != null) try r.stored(a, component, width, count) else null;
        const sparse = field(a, "sparse");
        if (source == null and sparse == null) return error.InvalidCad;
        r.decoded += count * width;
        const items = try r.arena.alloc(f32, count * width);
        @memset(items, 0);
        if (source) |s| for (0..count) |row| decode(s, row, items[row * width ..][0..width], normalized);
        if (sparse) |s| {
            const n = try whole(s, "count") orelse return error.InvalidCad;
            if (n > count) return error.InvalidCad;
            const where = field(s, "indices") orelse return error.InvalidCad;
            const from = try r.stored(where, try componentOf(where), 1, n);
            const to = try r.stored(field(s, "values") orelse return error.InvalidCad, component, width, n);
            for (0..n) |row| {
                var at: [1]f32 = undefined;
                decode(from, row, &at, false);
                const target = meshes.index(at[0]) orelse return error.InvalidCad;
                if (target >= count) return error.InvalidCad;
                decode(to, row, items[target * width ..][0..width], normalized);
            }
        }
        const out: Numbers = .{ .items = items, .width = width, .component = component, .normalized = normalized };
        try r.accessors.put(r.arena, i, out);
        return out;
    }

    fn decode(s: Source, row: usize, out: []f32, normalized: bool) void {
        const size = s.component.size();
        for (out, 0..) |*o, k| o.* = s.component.read(s.bytes[row * s.stride + k * size ..][0..size], normalized);
    }

    fn componentOf(v: Value) Error!Component {
        const n = try whole(v, "componentType") orelse return error.InvalidCad;
        return std.enums.fromInt(Component, n) orelse error.InvalidCad;
    }

    /// The bytes behind an accessor or part of a sparse one, known to
    /// be enough for `count` elements.
    fn stored(r: *Reader, v: Value, component: Component, width: usize, count: usize) Error!Source {
        const view = try r.item("bufferViews", try whole(v, "bufferView") orelse return error.InvalidCad);
        const bytes = try cut(try r.viewBytes(view), try whole(v, "byteOffset") orelse 0);
        const size = component.size() * width;
        const stride = try whole(view, "byteStride") orelse size;
        if (stride < size or stride > 4096) return error.InvalidCad;
        if (count > 0 and (bytes.len < size or (bytes.len - size) / stride < count - 1)) return error.InvalidCad;
        return .{ .bytes = bytes, .stride = stride, .component = component };
    }

    fn viewBytes(r: *Reader, view: Value) Error![]const u8 {
        if (field(view, "extensions")) |e| for ([_][]const u8{ "EXT_meshopt_compression", "KHR_meshopt_compression" }) |name| {
            if (field(e, name) != null) return error.UnsupportedCad;
        };
        var bytes = try r.buffer(try whole(view, "buffer") orelse return error.InvalidCad);
        bytes = try cut(bytes, try whole(view, "byteOffset") orelse 0);
        const len = try whole(view, "byteLength") orelse return error.InvalidCad;
        if (len > bytes.len) return error.InvalidCad;
        return bytes[0..len];
    }

    fn cut(bytes: []const u8, at: usize) Error![]const u8 {
        return if (at <= bytes.len) bytes[at..] else error.InvalidCad;
    }

    fn buffer(r: *Reader, i: usize) Error![]const u8 {
        if (r.buffers.get(i)) |b| return b;
        const b = try r.item("buffers", i);
        const len = try whole(b, "byteLength") orelse return error.InvalidCad;
        const all = if (field(b, "uri")) |uri| blk: {
            if (uri != .string) return error.InvalidCad;
            break :blk try r.resolve(uri.string, false);
        } else if (i == 0 and r.binary != null) r.binary.? else return error.InvalidCad;
        if (len > all.len) return error.InvalidCad;
        if (field(b, "uri") == null) try r.charge(all.len);
        try r.buffers.put(r.arena, i, all[0..len]);
        return all[0..len];
    }

    fn charge(r: *Reader, len: usize) Error!void {
        if (len > max_loaded - r.loaded) return error.CadTooLarge;
        r.loaded += len;
    }

    fn resolve(r: *Reader, uri: []const u8, image: bool) Error![]const u8 {
        // Failed optional accessors may retry the same missing buffer.
        r.requests += 1;
        if (r.requests > 4096) return error.CadTooLarge;
        if (std.ascii.startsWithIgnoreCase(uri, "data:")) {
            const head, const body = std.mem.cutScalar(u8, uri, ',') orelse return error.InvalidCad;
            if (!std.ascii.endsWithIgnoreCase(head, ";base64")) return error.UnsupportedCad;
            const text = std.mem.trimEnd(u8, body, "=");
            const decoder = std.base64.standard_no_pad.Decoder;
            const size = decoder.calcSizeForSlice(text) catch return error.InvalidCad;
            if (image and size > (128 << 20) - r.image_bytes) return error.UnsupportedCad;
            try r.charge(size);
            const out = try r.arena.alloc(u8, size);
            decoder.decode(out, text) catch return error.InvalidCad;
            return out;
        }
        if (uri.len > 4096) return error.UnsupportedCad;
        const path = std.Uri.percentDecodeInPlace(try r.arena.dupe(u8, uri));
        if (!isSibling(path)) return error.UnsupportedCad;
        // Keep geometry on the original Files budget; an external .bin
        // need not fit into the smaller sidecar image budget.
        if (r.m.assets == null or (!image and r.files != null)) {
            const files = r.files orelse return error.UnsupportedCad;
            const bytes = files.load(files.ctx, r.arena, path) orelse return error.InvalidCad;
            try r.charge(bytes.len);
            return bytes;
        }
        const bytes = try r.m.asset(path) orelse return error.UnsupportedCad;
        defer r.m.gpa.free(bytes);
        try r.charge(bytes.len);
        return try r.arena.dupe(u8, bytes);
    }
};

/// Whether a decoded path stays in the model's own directory: no
/// scheme or drive, no root, nothing that climbs.
fn isSibling(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/') return false;
    for (path) |c| if (c < ' ' or c == ':' or c == '\\' or c == 0x7f) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| if (std.mem.eql(u8, part, "..")) return false;
    return true;
}

const Pose = struct { move: ?Vec = null, scale: ?Vec = null, rotation: ?[4]f64 = null, weights: ?[]const f64 = null };

/// Find the bracketing keys once per channel. Outside the interval,
/// hold the first or last value (including single-key tracks).
fn sample(times: Numbers, values: Numbers, mode: []const u8, t: f64) Error![4]f64 {
    if (values.width > 4) return error.InvalidCad;
    var out: [4]f64 = @splat(0);
    try sampleInto(times, values, mode, t, out[0..values.width], values.width == 4);
    return out;
}

fn sampleInto(times: Numbers, values: Numbers, mode: []const u8, t: f64, out: []f64, rotation: bool) Error!void {
    const cubic = std.mem.eql(u8, mode, "CUBICSPLINE");
    const step = std.mem.eql(u8, mode, "STEP");
    if (!cubic and !step and !std.mem.eql(u8, mode, "LINEAR")) return error.UnsupportedCad;
    const stride: usize = if (cubic) 3 else 1;
    const keys = times.items;
    const width = out.len;
    if (times.width != 1 or !times.float() or values.items.len != keys.len * stride * width or !std.math.isFinite(t)) return error.InvalidCad;
    for (keys, 0..) |key, i| {
        if (!std.math.isFinite(key) or key < 0 or (i > 0 and keys[i - 1] >= key)) return error.InvalidCad;
    }
    var lo: usize = 0;
    var hi = keys.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (keys[mid] <= t) lo = mid + 1 else hi = mid;
    }
    const left = lo -| 1;
    const right = if (step or lo == keys.len) left else lo;
    const dt = @as(f64, keys[right]) - keys[left];
    if (left != right and !(dt > 0)) return error.InvalidCad;
    const u = if (left == right) 0 else (t - keys[left]) / dt;

    const a = (left * stride + stride / 2) * width;
    const b = (right * stride + stride / 2) * width;
    const data = values.items;
    var x = 1 - u;
    var y = u;
    if (rotation and !cubic) {
        // Quaternion SLERP along the shortest arc. Nearly parallel
        // keys use normalized linear interpolation instead.
        var dot: f64 = 0;
        for (0..4) |k| dot += @as(f64, data[a + k]) * data[b + k];
        if (@abs(dot) < 0.9995) {
            const angle = std.math.acos(@abs(dot));
            x = @sin(x * angle) / @sin(angle);
            y = @sin(y * angle) / @sin(angle);
        }
        if (dot < 0) y = -y;
    }
    for (0..width) |k| {
        // Cubic outputs are triples of in-tangent, value, out-tangent.
        out[k] = if (cubic)
            x * x * ((1 + 2 * u) * data[a + k] + dt * u * data[a + width + k]) + u * u * ((1 + 2 * x) * data[b + k] - dt * x * data[b - width + k])
        else
            x * data[a + k] + y * data[b + k];
        if (!std.math.isFinite(out[k])) return error.InvalidCad;
    }
    if (rotation) {
        var norm: f64 = 0;
        for (out) |c| norm += c * c;
        if (norm == 0) return error.InvalidCad;
        for (out) |*c| c.* /= @sqrt(norm);
    }
}

/// A matrix is exclusive of TRS in glTF.
fn local(node: Value, pose: Pose) Error!meshes.Transform {
    var matrix: [16]f64 = undefined;
    if (try floats(node, "matrix", &matrix)) {
        var out: meshes.Transform = undefined;
        for (0..4) |c| out[c * 3 ..][0..3].* = matrix[c * 4 ..][0..3].*;
        return out;
    }
    var move: Vec = @splat(0);
    var q: [4]f64 = .{ 0, 0, 0, 1 };
    var scale: Vec = @splat(1);
    _ = try floats(node, "translation", &move);
    _ = try floats(node, "rotation", &q);
    _ = try floats(node, "scale", &scale);
    move = pose.move orelse move;
    scale = pose.scale orelse scale;
    const x, const y, const z, const w = pose.rotation orelse q;
    const turn = [3]Vec{
        .{ 1 - 2 * (y * y + z * z), 2 * (x * y + z * w), 2 * (x * z - y * w) },
        .{ 2 * (x * y - z * w), 1 - 2 * (x * x + z * z), 2 * (y * z + x * w) },
        .{ 2 * (x * z + y * w), 2 * (y * z - x * w), 1 - 2 * (x * x + y * y) },
    };
    var out: meshes.Transform = undefined;
    for (turn, scale, 0..) |axis, s, k| out[k * 3 ..][0..3].* = mesh.mul(axis, s);
    out[9..12].* = move;
    return out;
}

fn srgb(linear: Vec) Color {
    var out: Color = undefined;
    for (&out, linear) |*o, v| {
        const x = if (v > 0) @min(1, v) else 0;
        const c = if (x <= 0.0031308) x * 12.92 else 1.055 * std.math.pow(f64, x, 1.0 / 2.4) - 0.055;
        o.* = @intFromFloat(@round(c * 255));
    }
    return out;
}

// JSON, where anything can be missing or the wrong kind of value.

fn field(v: Value, name: []const u8) ?Value {
    return if (v == .object) v.object.get(name) else null;
}

fn stringField(v: Value, name: []const u8) ?[]const u8 {
    const value = field(v, name) orelse return null;
    return if (value == .string and value.string.len > 0) value.string else null;
}

fn list(v: Value, name: []const u8) []const Value {
    const got = field(v, name) orelse return &.{};
    return if (got == .array) got.array.items else &.{};
}

fn real(v: Value) Error!f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => error.InvalidCad,
    };
}

fn toIndex(v: Value) Error!usize {
    return meshes.index(try real(v)) orelse error.InvalidCad;
}

fn whole(v: Value, name: []const u8) Error!?usize {
    return try toIndex(field(v, name) orelse return null);
}

/// Fills `out` from an array of exactly its length. False, with `out`
/// as it was, when there's no such field.
fn floats(v: Value, name: []const u8, out: []f64) Error!bool {
    const value = field(v, name) orelse return false;
    if (value != .array) return error.InvalidCad;
    const items = value.array.items;
    if (items.len != out.len) return error.InvalidCad;
    for (out, items) |*o, i| {
        o.* = try real(i);
        if (!std.math.isFinite(o.*)) return error.InvalidCad;
    }
    return true;
}

const testing = std.testing;

fn testParse(json: []const u8, files: ?Files) !Mesh {
    try testing.expect(sniff(json));
    var m: Mesh = .init(testing.allocator);
    errdefer m.deinit();
    try parse(&m, json, files);
    return m;
}

fn testFails(expected: Error, bytes: []const u8, files: ?Files) !void {
    var m: Mesh = .init(testing.allocator);
    defer m.deinit();
    try testing.expectError(expected, parse(&m, bytes, files));
}

fn testLoad(_: *anyopaque, gpa: Allocator, name: []const u8) ?[]u8 {
    if (!std.mem.eql(u8, name, "sub/a b.bin")) return null;
    return gpa.dupe(u8, &test_bytes) catch null;
}

/// Four corners of a unit square as floats padded to 16 bytes, then
/// 0 1 2 3 as shorts, then four normalized colours, then one float
/// corner to replace another with.
const test_bytes = blk: {
    @setEvalBranchQuota(10000);
    var out: [64 + 8 + 16 + 12]u8 = @splat(0);
    const one = [4]u8{ 0, 0, 0x80, 0x3f };
    for (0..4) |i| {
        if (i & 1 != 0) out[i * 16 ..][0..4].* = one;
        if (i & 2 != 0) out[i * 16 + 4 ..][0..4].* = one;
        out[64 + i * 2] = i;
        out[72 + i * 4 ..][0..4].* = .{ 255, 0, 0, 255 };
    }
    out[88..92].* = .{ 0, 0, 0, 0x40 };
    break :blk out;
};

const test_tail =
    \\ "asset":{"version":"2.0"},"scene":0,"scenes":[{"nodes":[0]}],
    \\ "materials":[{"pbrMetallicRoughness":{"baseColorFactor":[0.5,1,1,1]}}],
    \\ "bufferViews":[{"buffer":0,"byteLength":64,"byteStride":16},{"buffer":0,"byteOffset":64,"byteLength":8},
    \\  {"buffer":0,"byteOffset":72,"byteLength":16},{"buffer":0,"byteOffset":88,"byteLength":12}],
    \\ "accessors":[{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3"},
    \\  {"bufferView":1,"componentType":5123,"count":4,"type":"SCALAR"},
    \\  {"bufferView":2,"componentType":5121,"normalized":true,"count":4,"type":"VEC4"},
    \\  {"bufferView":0,"componentType":5126,"count":4,"type":"VEC3","sparse":{"count":1,
    \\   "indices":{"bufferView":1,"byteOffset":2,"componentType":5123},"values":{"bufferView":3}}}],
;

/// One node over a mesh of `primitives`, reading `test_bytes`.
fn testModel(comptime node: []const u8, comptime primitives: []const u8) []const u8 {
    return "{\"buffers\":[{\"byteLength\":100,\"uri\":\"sub/a%20b.bin\"}]," ++ test_tail ++
        "\"nodes\":[" ++ node ++ "],\"meshes\":[{\"primitives\":[" ++ primitives ++ "]}]}";
}

const test_files: Files = .{ .ctx = undefined, .load = testLoad };

test "strides, strips and colours, turned Z-up through the node tree" {
    var m = try testParse(testModel(
        \\{"children":[1],"translation":[0,10,0]},{"mesh":0,"scale":[2,2,2],"rotation":[0,0.7071067811865476,0,0.7071067811865476]}
    ,
        \\{"attributes":{"POSITION":0,"COLOR_0":2},"indices":1,"material":0,"mode":5}
    ), test_files);
    defer m.deinit();
    try testing.expectEqual(@as(usize, 2), m.triangles.items.len);
    try testing.expectEqual([3]u32{ 1, 3, 2 }, m.triangles.items[1].v);
    try testing.expectEqual(Color{ 188, 0, 0 }, m.triangles.items[0].color.?);
    // (1,0,0) doubled, a quarter turn about Y to (0,0,-2), up ten,
    // and then Y becomes Z and Z becomes -Y.
    for (m.points.items[1], [_]f64{ 0, 2, 10 }) |got, want| try testing.expectApproxEqAbs(want, got, 1e-9);
}

test "every primitive mode counts right, and shared corners are added once" {
    var m = try testParse(testModel(
        \\{"mesh":0,"matrix":[1,0,0,0,0,1,0,0,0,0,1,0,0,0,7,1]}
    ,
        \\{"attributes":{"POSITION":0},"mode":0},{"attributes":{"POSITION":0},"mode":1},{"attributes":{"POSITION":0},"mode":2},
        \\{"attributes":{"POSITION":0},"mode":3},{"attributes":{"POSITION":0},"mode":4},{"attributes":{"POSITION":0},"mode":6}
    ), test_files);
    defer m.deinit();
    try testing.expectEqual(@as(usize, 2 + 4 + 3), m.lines.items.len);
    try testing.expectEqual(@as(usize, 1 + 2), m.triangles.items.len);
    try testing.expectEqual(@as(usize, 4), m.points.items.len);
    try testing.expectEqual(Vec{ 1, -7, 0 }, m.points.items[1]);
    try testing.expectEqual(null, m.triangles.items[0].color);
}

test "a sparse accessor replaces corners" {
    var m = try testParse(testModel("{\"mesh\":0}", "{\"attributes\":{\"POSITION\":3}}"), test_files);
    defer m.deinit();
    try testing.expectEqual(Vec{ 2, 0, 0 }, m.points.items[1]);
    try testing.expectEqual(Vec{ 0, 0, 1 }, m.points.items[2]);
}

test "GLB and data URIs carry their own bytes" {
    const gpa = testing.allocator;
    const rest = test_tail ++ "\"nodes\":[{\"mesh\":0}],\"meshes\":[{\"primitives\":[{\"attributes\":{\"POSITION\":0}}]}]}";
    var text: [std.base64.standard.Encoder.calcSize(test_bytes.len)]u8 = undefined;
    const uri = std.base64.standard.Encoder.encode(&text, &test_bytes);
    const json = try std.mem.concat(gpa, u8, &.{ "{\"buffers\":[{\"byteLength\":100,\"uri\":\"data:application/octet-stream;base64,", uri, "\"}],", rest });
    defer gpa.free(json);
    var m = try testParse(json, null);
    defer m.deinit();
    try testing.expectEqual(@as(usize, 1), m.triangles.items.len);

    const inner = "{\"buffers\":[{\"byteLength\":100}]," ++ rest;
    var glb: std.ArrayList(u8) = .empty;
    defer glb.deinit(gpa);
    for ([_][]const u8{ "glTF", &word(2), &word(28 + inner.len + test_bytes.len), &word(inner.len), "JSON", inner, &word(test_bytes.len), "BIN\x00", &test_bytes }) |part|
        try glb.appendSlice(gpa, part);
    var n = try testParse(glb.items, null);
    defer n.deinit();
    try testing.expectEqualSlices(Vec, m.points.items, n.points.items);
    for (0..glb.items.len) |end| try testFails(error.InvalidCad, glb.items[0..end], null);
}

fn word(n: usize) [4]u8 {
    return std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(n)));
}

test "buffers stay beside the model" {
    for ([_][]const u8{ "", "/etc/passwd", "../a.bin", "a/../../b", "file:///a", "http://x/a", "C:\\a", "a\\b", "..", "a\x00" }) |path|
        try testing.expect(!isSibling(path));
    for ([_][]const u8{ "a.bin", "sub/a..b.bin", "./a" }) |path| try testing.expect(isSibling(path));
    // Percent escapes are undone before the check, not after it.
    const good = comptime testModel("{\"mesh\":0}", "{\"attributes\":{\"POSITION\":0}}");
    var bad: [good.len]u8 = undefined;
    _ = std.mem.replace(u8, good, "sub/a%20b", "%2e%2e%2f", &bad);
    try testFails(error.UnsupportedCad, &bad, test_files);
    try testFails(error.UnsupportedCad, good, null);
}

test "nodes in a circle end, and compressed or missing data is refused" {
    var m = try testParse(testModel("{\"mesh\":0,\"children\":[0,0]}", "{\"attributes\":{\"POSITION\":0}}"), test_files);
    defer m.deinit();
    try testing.expectEqual(@as(usize, 1), m.triangles.items.len);
    inline for (.{
        .{ "{\"attributes\":{\"POSITION\":0},\"mode\":0}", error.UnsupportedCad },
        .{ "{\"attributes\":{\"POSITION\":9}}", error.InvalidCad },
        .{ "{\"attributes\":{\"POSITION\":0},\"indices\":0}", error.InvalidCad },
        .{ "{\"attributes\":{\"POSITION\":-1}}", error.InvalidCad },
        .{ "{}", error.InvalidCad },
    }) |case| try testFails(case[1], testModel("{\"mesh\":0}", case[0]), test_files);
    const draco = "{\"asset\":{\"version\":\"2.0\"},\"accessors\":[{\"componentType\":5126,\"count\":3,\"type\":\"VEC3\"}],\"meshes\":[{\"primitives\":[" ++
        "{\"attributes\":{\"POSITION\":0},\"extensions\":{\"KHR_draco_mesh_compression\":{}}}]}]}";
    try testFails(error.UnsupportedCad, draco, null);
}

// The host supplies the PNG/JPEG decoder. Check the exact byte range
// handed to it independently of the image codec.
fn testDecoder(gpa: Allocator, bytes: []const u8) Error!mesh.Texture {
    if (!std.mem.eql(u8, bytes, &.{ 255, 0, 0, 255 })) return error.InvalidCad;
    return .{ .width = 1, .height = 1, .rgba = try gpa.dupe(u8, bytes) };
}

fn testAssets(ctx: *anyopaque, gpa: Allocator, name: []const u8) ?[]u8 {
    if (std.mem.eql(u8, name, "my image.jpg")) return gpa.dupe(u8, &.{ 255, 0, 0, 255 }) catch null;
    return testLoad(ctx, gpa, name);
}

test "base colour textures: buffer view, data URI, adjacent image and fallback" {
    const head =
        \\{"asset":{"version":"2.0"},"buffers":[{"byteLength":100,"uri":"sub/a%20b.bin"}],
        \\"bufferViews":[{"buffer":0,"byteLength":64,"byteStride":16},
        \\ {"buffer":0,"byteOffset":64,"byteLength":8},{"buffer":0,"byteOffset":72,"byteLength":4}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3"},
        \\ {"bufferView":1,"componentType":5123,"count":4,"type":"SCALAR"},
        \\ {"bufferView":1,"componentType":5121,"count":4,"type":"VEC2","normalized":true}],
        \\"materials":[{"pbrMetallicRoughness":{"baseColorFactor":[1,0,0,0.8],"baseColorTexture":{"index":0,"texCoord":1},
        \\ "metallicFactor":0.3,"roughnessFactor":0.25,"metallicRoughnessTexture":{"index":0,"texCoord":1}},
        \\ "alphaMode":"BLEND","normalTexture":{"index":0,"texCoord":1,"scale":0.7}}],
        \\"meshes":[{"primitives":[{"attributes":{"POSITION":0,"TEXCOORD_1":2},"indices":1,"mode":5,"material":0}]}],
        \\"textures":[{"source":0}],"nodes":[{"mesh":0},{"mesh":0}],"images":[{
    ;
    inline for (.{
        "\"bufferView\":2,\"mimeType\":\"image/png\"",
        "\"uri\":\"data:image/png;base64,/wAA/w==\"",
        "\"uri\":\"my%20image.jpg\"",
        "\"uri\":\"%2e%2e/file.jpg\"",
        "\"uri\":\"missing.jpg\"",
        "\"bufferView\":1",
    }, 0..) |source, i| {
        var m: Mesh = .init(testing.allocator);
        defer m.deinit();
        m.decode_texture = testDecoder;
        m.assets = .{ .ctx = undefined, .load = testAssets };
        try parse(&m, head ++ source ++ "}]}", null);
        try testing.expectEqual(Color{ 255, 0, 0 }, m.triangles.items[0].color.?);
        const mat = m.materials.items[m.triangles.items[0].material_id.?];
        try testing.expect(mat.alpha_mode == .blend and mat.alpha == 0.8);
        try testing.expect(mat.metallic == 0.3 and mat.roughness == 0.25);
        if (i < 3) {
            try testing.expect(mat.normal_texture == 0 and mat.normal_scale == 0.7);
            try testing.expectEqual(0, mat.metallic_roughness_texture.?);
            try testing.expectEqual(1, m.textures.items.len);
            try testing.expectEqual(4, m.mappings.count());
            const uv = m.mappings.get(1).?.uv;
            for (uv, [_]f64{ 1, 3, 2 }) |pair, value| {
                try testing.expectApproxEqAbs(value / 255, pair[0], 1e-8);
                try testing.expectEqual(0, pair[1]);
            }
        } else try testing.expectEqual(0, m.mappings.count());
    }
}

test "named subtree selection preserves animated ancestors and catalog ownership" {
    const json =
        \\{"asset":{"version":"2.0"},"buffers":[{"byteLength":100,"uri":"sub/a%20b.bin"}],
        \\"bufferViews":[{"buffer":0,"byteLength":64,"byteStride":16}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3"},
        \\ {"bufferView":0,"componentType":5126,"count":2,"type":"SCALAR"},
        \\ {"bufferView":0,"componentType":5126,"count":2,"type":"VEC3"}],
        \\"animations":[{"name":"move","samplers":[{"input":1,"output":2}],
        \\ "channels":[{"sampler":0,"target":{"node":0,"path":"translation"}}]}],
        \\"nodes":[{"name":"group","children":[1]},{"mesh":0,"translation":[0,2,0]},{"mesh":0}],
        \\"meshes":[{"name":"tile","primitives":[{"attributes":{"POSITION":0}}]}]}
    ;
    for ([_][]const u8{ "group", "node:1" }) |name| {
        var m: Mesh = .init(testing.allocator);
        defer m.deinit();
        m.pose = .{ .select = name, .animation = "move", .seconds = 0.25 };
        try parse(&m, json, test_files);
        try testing.expectEqual(3, m.catalog.nodes.items.len);
        try testing.expectEqual(1, m.catalog.clips.items[0].seconds);
        try testing.expectEqual(1, m.triangles.items.len);
        const child = m.catalog.nodes.items[m.triangles.items[0].owner.?];
        try testing.expectEqualStrings("node:0", child.parent.?);
        try testing.expectEqualStrings("tile", child.name);
        try testing.expectEqual(Vec{ 0.25, 0, 2 }, m.points.items[0]);
    }
}

test "animation holds endpoints, steps, slerps and scales cubic tangents by duration" {
    const times: Numbers = .{ .width = 1, .items = &.{ 0, 2 } };
    const turns: Numbers = .{ .width = 4, .items = &.{ 0, 0, 0, 1, 0, 0, 1, 0 } };
    try testing.expectEqual(1, (try sample(times, turns, "STEP", 1))[3]);
    try testing.expectEqual(1, (try sample(times, turns, "LINEAR", 3))[2]);
    try testing.expectApproxEqAbs(@sin(std.math.pi / 8.0), (try sample(times, turns, "LINEAR", 0.5))[2], 1e-9);
    const cubic: Numbers = .{ .width = 3, .items = &.{ 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0 } };
    try testing.expectEqual(0.75, (try sample(times, cubic, "CUBICSPLINE", 1))[0]);
}

// Mesh is visited before the rig, whose two joints start at x=2 and x=5.
// The mesh node's own transform must not be applied to a skinned point.
const rig_json =
    \\{"asset":{"version":"2.0"},"buffers":[{"byteLength":256,"uri":"rig.bin"}],
    \\"bufferViews":[{"buffer":0,"byteLength":256}],
    \\"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"},
    \\ {"bufferView":0,"byteOffset":36,"componentType":5121,"count":3,"type":"VEC4"},
    \\ {"bufferView":0,"byteOffset":48,"componentType":5121,"normalized":true,"count":3,"type":"VEC4"},
    \\ {"bufferView":0,"byteOffset":60,"componentType":5126,"count":2,"type":"MAT4"},
    \\ {"bufferView":0,"byteOffset":188,"componentType":5126,"count":3,"type":"VEC3"},
    \\ {"bufferView":0,"byteOffset":224,"componentType":5126,"count":2,"type":"SCALAR"},
    \\ {"bufferView":0,"byteOffset":232,"componentType":5126,"count":2,"type":"VEC3"}],
    \\"nodes":[{"translation":[2,0,0],"children":[1]},{"translation":[3,0,0]},
    \\ {"name":"cloth","mesh":0,"skin":0,"translation":[100,0,0],"weights":[0]}],
    \\"skins":[{"joints":[0,1],"inverseBindMatrices":3}],
    \\"meshes":[{"weights":[1],"primitives":[{"attributes":{"POSITION":0,"JOINTS_0":1,"WEIGHTS_0":2},"targets":[{"POSITION":4}]}]}],
    \\"animations":[{"name":"bend","samplers":[{"input":5,"output":6},{"input":5,"output":5}],
    \\ "channels":[{"sampler":0,"target":{"node":1,"path":"scale"}},{"sampler":1,"target":{"node":2,"path":"weights"}}]}]}
;

fn rigLoad(_: *anyopaque, gpa: Allocator, _: []const u8) ?[]u8 {
    var bytes = gpa.alloc(u8, 256) catch return null;
    @memset(bytes, 0);
    bytes[36..48].* = .{ 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0 };
    bytes[48..60].* = .{ 255, 0, 0, 0, 255, 0, 0, 0, 170, 85, 0, 0 };
    const values = [_]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, -2, 0, 0, 1 } ++
        [_]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, -5, 0, 0, 1 } ++
        [_]f32{ 0, 0, 0, 2, 0, 0, 0, 0, 0 } ++ // target deltas
        [_]f32{ 0, 1, 1, 1, 1, 3, 1, 1 }; // times/weights and joint scale
    for (values, 0..) |value, i| std.mem.writeInt(u32, bytes[60 + 4 * i ..][0..4], @bitCast(value), .little);
    bytes[12..16].* = word(@as(u32, @bitCast(@as(f32, 6))));
    bytes[28..32].* = word(@as(u32, @bitCast(@as(f32, 1))));
    return bytes;
}

const rig_files: Files = .{ .ctx = undefined, .load = rigLoad };

test "skin bind pose, then morph before animated joint scaling outside selection" {
    var bind = try testParse(rig_json, rig_files);
    defer bind.deinit();
    try testing.expectEqualSlices(Vec, &.{ .{ 0, 0, 0 }, .{ 6, 0, 0 }, .{ 0, 0, 1 } }, bind.points.items);
    var posed: Mesh = .init(testing.allocator);
    defer posed.deinit();
    posed.pose = .{ .select = "cloth", .animation = "bend", .seconds = 0.5 };
    try parse(&posed, rig_json, rig_files);
    try testing.expectEqualStrings("cloth", posed.catalog.nodes.items[posed.triangles.items[0].owner.?].name);
    try testing.expectEqual(Vec{ 9, 0, 0 }, posed.points.items[1]); // (6 + 1 - 5) * 2 + 5
    try testing.expectApproxEqAbs(-5.0 / 3.0, posed.points.items[2][0], 1e-6);
}

test "mesh morph defaults and primitive-specific targets do not alias shared positions" {
    const json = testModel(
        \\{"mesh":0}
    ,
        \\{"attributes":{"POSITION":0},"targets":[{"POSITION":0}]},{"attributes":{"POSITION":0},"targets":[{"POSITION":3}]}
    );
    const with_weights = try std.mem.replaceOwned(u8, testing.allocator, json, "\"primitives\":", "\"weights\":[0.5],\"primitives\":");
    defer testing.allocator.free(with_weights);
    var m = try testParse(with_weights, test_files);
    defer m.deinit();
    try testing.expectEqual(8, m.points.items.len);
    try testing.expectEqual(Vec{ 1.5, 0, 0 }, m.points.items[1]);
    try testing.expectEqual(Vec{ 2, 0, 0 }, m.points.items[5]);
}

test "flattened four-target channels are not quaternions; cubic tangents are grouped by key" {
    const times: Numbers = .{ .width = 1, .items = &.{ 0, 2 } };
    const values: Numbers = .{ .width = 1, .items = &.{ 1, 2, 3, 4, 3, 4, 5, 6 } };
    var out: [4]f64 = undefined;
    try sampleInto(times, values, "LINEAR", 1, &out, false);
    try testing.expectEqual([4]f64{ 2, 3, 4, 5 }, out);
    try sampleInto(times, values, "STEP", 1, &out, false);
    try testing.expectEqual([4]f64{ 1, 2, 3, 4 }, out);
    const cubic: Numbers = .{ .width = 1, .items = &.{ 0, 0, 0, 0, 2, 4, 0, 0, 1, 2, 0, 0 } };
    try sampleInto(times, cubic, "CUBICSPLINE", 1, out[0..2], false);
    try testing.expectEqual([2]f64{ 1, 2 }, out[0..2].*);
    try testing.expectError(error.InvalidCad, sampleInto(times, values, "LINEAR", 1, out[0..2], false));
    try testing.expectError(error.InvalidCad, sampleInto(.{ .width = 1, .items = &.{ 0, 0 } }, values, "STEP", 1, &out, false));
}

test "missing inverse bind matrices default to identity" {
    const text = try std.mem.replaceOwned(u8, testing.allocator, rig_json, ",\"inverseBindMatrices\":3", "");
    defer testing.allocator.free(text);
    var m = try testParse(text, rig_files);
    defer m.deinit();
    try testing.expectEqual(Vec{ 11, 0, 0 }, m.points.items[1]);
}

test "refuse bad joint references, skin formats and mismatched target and animation counts" {
    const cases = [_][2][]const u8{
        .{ "[0,1]", "[0,9]" },                              .{ "[0,1]", "[0,0]" },                                                 .{ "[0,1]", "[0]" },
        .{ "\"MAT4\"", "\"VEC4\"" },                        .{ "\"count\":2,\"type\":\"MAT4\"", "\"count\":1,\"type\":\"MAT4\"" }, .{ "\"JOINTS_0\":1", "\"JOINTS_0\":2" },
        .{ "\"normalized\":true", "\"normalized\":false" }, .{ "\"WEIGHTS_0\":2", "\"WEIGHTS_1\":2" },                             .{ "\"POSITION\":4", "\"POSITION\":6" },
        .{ "\"weights\":[0]", "\"weights\":[0,0]" },        .{ "\"output\":5", "\"output\":6" },
    };
    for (cases) |case| {
        const text = try std.mem.replaceOwned(u8, testing.allocator, rig_json, case[0], case[1]);
        defer testing.allocator.free(text);
        var m: Mesh = .init(testing.allocator);
        defer m.deinit();
        m.pose.animation = "bend";
        try testing.expectError(error.InvalidCad, parse(&m, text, rig_files));
    }
}

test "skin blends across influence sets and rejects nonfinite or empty influences" {
    const joints = [_]Transform{
        .{ 1, 0, 0, 0, 1, 0, 0, 0, 1, 2, 0, 0 },
        .{ 1, 0, 0, 0, 1, 0, 0, 0, 1, 6, 0, 0 },
    };
    var sets = [_]Reader.Set{
        .{ .indices = .{ .items = &.{ 0, 0, 0, 0 }, .width = 4, .component = .u16 }, .weights = .{ .items = &.{ 0.25, 0, 0, 0 }, .width = 4 } },
        .{ .indices = .{ .items = &.{ 1, 0, 0, 0 }, .width = 4, .component = .u16 }, .weights = .{ .items = &.{ 0.75, 0, 0, 0 }, .width = 4 } },
    };
    try testing.expectEqual(Vec{ 5, 0, 0 }, try Reader.skinPoint(.{ 0, 0, 0 }, 0, &sets, &joints));
    for ([_]f32{ 0, -1, std.math.nan(f32) }) |bad| {
        sets[0].weights.items = &.{ bad, 0, 0, 0 };
        try testing.expectError(error.InvalidCad, Reader.skinPoint(.{ 0, 0, 0 }, 0, sets[0..1], &joints));
    }
}
