//! The one shape every CAD format becomes, and the renderer that turns
//! it into pixels. A parser adds points, triangles and lines; nothing
//! here knows which file they came from.
//!
//! The view is orthographic, from the front right and above with Z up,
//! which is how CAD programs open a part. Geometry with no depth is a
//! drawing, so it's seen straight on instead. Triangles go through a
//! z-buffer at twice the final size and average down. Corners share a
//! normal only across shallow angles, so a tessellated cylinder looks
//! round while a box keeps its edges. A parser that knows the model's
//! real edges adds them as lines; otherwise sharp and open edges are
//! found from the triangles.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ InvalidCad, UnsupportedCad, CadTooLarge, OutOfMemory };

pub const Vec = [3]f64;
pub const Color = [3]u8;

/// Tightly packed straight-alpha RGBA, first row at the top.
pub const Texture = struct { width: usize, height: usize, rgba: []u8 };
const preview = @import("material.zig");
pub const Material = preview.Material;
const Mapping = struct { texture_id: u32, uv: [3][2]f64 };
const max_textures = 256;
const max_texture_pixels = 16 * 1024 * 1024; // shared across the mesh

pub const max_points = 4_000_000;
pub const max_triangles = 2_000_000;
pub const max_lines = 2_000_000;
/// Pixels touched before a render gives up, counted at sample size.
const max_work: u64 = 1 << 29;

const steel: Color = .{ 150, 172, 200 };
const edge_dark: Color = .{ 34, 42, 54 };
/// Lines with no surface behind them, legible on dark and light alike.
const wire: Color = .{ 96, 150, 214 };
const crease = 0.82; // cosine of about 35 degrees
const samples = 2; // per pixel, each way

pub const Triangle = struct { v: [3]u32, color: ?Color = null, owner: ?u32 = null, material_id: ?u32 = null };
pub const Assets = struct {
    ctx: *anyopaque,
    load: *const fn (*anyopaque, Allocator, []const u8) ?[]u8,
};
pub const Line = struct { v: [2]u32, color: ?Color = null };

pub const View = enum { auto, iso, front, right, top, quad };
pub const quad_views = [_]View{ .iso, .front, .right, .top };

pub const Options = struct {
    view: View = .auto,
    mode: enum { solid, wireframe, xray, uv, material } = .solid,
    // Relative to the preset, in degrees. Pan is in viewport percentages.
    yaw: f64 = 0,
    pitch: f64 = 0,
    zoom: f64 = 1,
    pan_x: f64 = 0,
    pan_y: f64 = 0,

    pub fn valid(o: Options) bool {
        return o.zoom >= 0.1 and o.zoom <= 32 and @abs(o.pan_x) <= 1600 and @abs(o.pan_y) <= 1600 and
            @abs(o.yaw) <= 360 and @abs(o.pitch) <= 360;
    }
};

/// Straight-alpha RGBA, rows top to bottom.
pub const Raster = struct { width: usize, height: usize, rgba: []u8, skipped_faces: usize = 0 };

pub const Mesh = struct {
    gpa: Allocator,
    skipped_faces: usize = 0,
    pose: @import("catalog.zig").Pose = .{},
    gizmo_start: ?usize = null,
    catalog: @import("catalog.zig").Catalog = .{},
    assets: ?Assets = null,
    asset_bytes: usize = 0,
    asset_requests: usize = 0,
    points: std.ArrayList(Vec) = .empty,
    triangles: std.ArrayList(Triangle) = .empty,
    lines: std.ArrayList(Line) = .empty,
    textures: std.ArrayList(Texture) = .empty,
    decode_texture: ?*const fn (Allocator, []const u8) Error!Texture = null,
    texture_pixels: usize = 0,
    materials: std.ArrayList(Material) = .empty,
    material_uv: std.AutoArrayHashMapUnmanaged(u32, [3][2]f64) = .empty,
    mappings: std.AutoArrayHashMapUnmanaged(u32, Mapping) = .empty,

    pub fn init(gpa: Allocator) Mesh {
        return .{ .gpa = gpa };
    }

    pub fn deinit(m: *Mesh) void {
        m.catalog.deinit(m.gpa);
        m.points.deinit(m.gpa);
        m.triangles.deinit(m.gpa);
        m.lines.deinit(m.gpa);
        m.mappings.deinit(m.gpa);
        m.material_uv.deinit(m.gpa);
        m.materials.deinit(m.gpa);
        for (m.textures.items) |texture| m.gpa.free(texture.rgba);
        m.textures.deinit(m.gpa);
    }

    /// No decoder means the parser can fall back to face colors. The decoder
    /// must limit allocation before decoding and hand us an owned slice.
    pub fn addTexture(m: *Mesh, bytes: []const u8) Error!?u32 {
        const decode = m.decode_texture orelse return null;
        if (m.textures.items.len >= max_textures or m.texture_pixels >= max_texture_pixels) return error.CadTooLarge;
        const texture = try decode(m.gpa, bytes);
        errdefer m.gpa.free(texture.rgba);
        if (texture.width == 0 or texture.height == 0) return error.InvalidCad;
        if (texture.width > (max_texture_pixels - m.texture_pixels) / texture.height) return error.CadTooLarge;
        const pixels = texture.width * texture.height;
        if (texture.rgba.len != pixels * 4) return error.InvalidCad;
        try m.textures.append(m.gpa, texture);
        m.texture_pixels += pixels;
        return @intCast(m.textures.items.len - 1);
    }

    /// Normalized top-left UVs in triangle corner order. Replaces any prior mapping.
    pub fn mapTexture(m: *Mesh, triangle_index: usize, texture_id: u32, uv: [3][2]f64) Error!void {
        if (triangle_index >= m.triangles.items.len or texture_id >= m.textures.items.len) return error.InvalidCad;
        try validateUv(uv);
        try m.mappings.put(m.gpa, @intCast(triangle_index), .{ .texture_id = texture_id, .uv = uv });
    }

    fn validateUv(uv: [3][2]f64) Error!void {
        for (uv) |pair| for (pair) |c| {
            if (!std.math.isFinite(c) or @abs(c) > 1e6) return error.InvalidCad;
        };
    }

    /// Normal and packed roughness (G) / metallic (B) maps share these
    /// coordinates, or reuse mapTexture coordinates when omitted.
    pub fn mapMaterial(m: *Mesh, triangle_index: usize, mat: Material, uv: ?[3][2]f64) Error!void {
        if (triangle_index >= m.triangles.items.len) return error.InvalidCad;
        try mat.validate(m.textures.items.len);
        if (uv) |coords| try validateUv(coords);
        const face = &m.triangles.items[triangle_index];
        const key: u32 = @intCast(triangle_index);
        // Adjacent triangles usually belong to one primitive.
        if (m.materials.items.len == 0 or !std.meta.eql(m.materials.items[m.materials.items.len - 1], mat)) {
            if (m.materials.items.len >= max_triangles) return error.CadTooLarge;
            try m.materials.append(m.gpa, mat);
        }
        if (uv) |coords| {
            try m.material_uv.put(m.gpa, key, coords);
        } else if (face.material_id != null) _ = m.material_uv.swapRemove(key);
        face.material_id = @intCast(m.materials.items.len - 1);
    }

    fn surfaceMaterial(m: *const Mesh, face: u32) Material {
        return if (m.triangles.items[face].material_id) |id| m.materials.items[id] else .{};
    }

    pub fn visibleAt(m: *const Mesh, face: u32, wb: f64, wc: f64, options: Options) bool {
        if (options.mode == .uv or options.mode == .wireframe) return true;
        const mat: Material = if (options.mode == .material) m.surfaceMaterial(face) else .{};
        const alpha = if (m.mappings.getPtr(face)) |map| sample(m.textures.items[map.texture_id], map.uv, wb, wc, false)[3] else 255;
        return mat.opacity(alpha) != 0;
    }

    pub fn asset(m: *Mesh, name: []const u8) Error!?[]u8 {
        const files = m.assets orelse return null;
        if (name.len == 0 or name.len > 4096 or name[0] == '/') return null;
        for (name) |c| if (c < 32 or c == 127 or c == ':' or c == '\\') return null;
        var parts = std.mem.splitScalar(u8, name, '/');
        while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return null;
        m.asset_requests += 1;
        if (m.asset_requests > 1024) return error.CadTooLarge;
        const bytes = files.load(files.ctx, m.gpa, name) orelse return null;
        m.asset_bytes += bytes.len;
        if (m.asset_bytes > 128 << 20) {
            m.gpa.free(bytes);
            return error.CadTooLarge;
        }
        return bytes;
    }

    /// Adds a point and returns its index. Points needn't be shared:
    /// rendering joins the ones that coincide.
    pub fn point(m: *Mesh, p: Vec) Error!u32 {
        for (p) |c| if (!std.math.isFinite(c) or @abs(c) > 1e15) return error.InvalidCad;
        if (m.points.items.len >= max_points) return error.CadTooLarge;
        try m.points.append(m.gpa, p);
        return @intCast(m.points.items.len - 1);
    }

    /// Winding doesn't matter; surfaces are lit from both sides.
    pub fn triangle(m: *Mesh, v: [3]u32, color: ?Color) Error!void {
        for (v) |i| if (i >= m.points.items.len) return error.InvalidCad;
        if (m.triangles.items.len >= max_triangles) return error.CadTooLarge;
        try m.triangles.append(m.gpa, .{ .v = v, .color = color, .owner = m.catalog.current });
    }

    pub fn line(m: *Mesh, v: [2]u32, color: ?Color) Error!void {
        for (v) |i| if (i >= m.points.items.len) return error.InvalidCad;
        if (m.lines.items.len >= max_lines) return error.CadTooLarge;
        try m.lines.append(m.gpa, .{ .v = v, .color = color });
    }

    /// The model drawn as large as fits, cropped to its outline, on a
    /// transparent background. The caller owns the pixels.
    pub fn render(m: *const Mesh, gpa: Allocator, max_width: usize, max_height: usize) Error!Raster {
        return m.renderView(gpa, max_width, max_height, .auto);
    }

    pub fn renderView(m: *const Mesh, gpa: Allocator, max_width: usize, max_height: usize, camera: View) Error!Raster {
        return m.renderOptions(gpa, max_width, max_height, .{ .view = camera });
    }

    pub fn renderOptions(m: *const Mesh, gpa: Allocator, max_width: usize, max_height: usize, options: Options) Error!Raster {
        if (!options.valid()) return error.InvalidCad;
        if (options.view == .quad) return m.quad(gpa, max_width, max_height, options);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        var r: Renderer = .{ .mesh = m, .arena = arena_state.allocator() };
        return r.run(gpa, max_width, max_height, options);
    }

    fn quad(m: *const Mesh, gpa: Allocator, width: usize, height: usize, options: Options) Error!Raster {
        const w = width / 2;
        const h = height / 2;
        if (w == 0 or h == 0) return error.InvalidCad;
        if (w > max_work / 4 / h) return error.CadTooLarge;
        const rgba = try gpa.alloc(u8, w * h * 16);
        errdefer gpa.free(rgba);
        @memset(rgba, 0);
        for (quad_views, 0..) |camera, i| {
            var tile_options = options;
            tile_options.view = camera;
            const tile = try m.renderOptions(gpa, w, h, tile_options);
            defer gpa.free(tile.rgba);
            const x = i % 2 * w + (w - tile.width) / 2;
            const y = i / 2 * h + (h - tile.height) / 2;
            const stride = tile.width * 4;
            for (0..tile.height) |row| {
                const dest = ((y + row) * 2 * w + x) * 4;
                @memcpy(rgba[dest..][0..stride], tile.rgba[row * stride ..][0..stride]);
            }
        }
        return .{ .width = 2 * w, .height = 2 * h, .rgba = rgba, .skipped_faces = m.skipped_faces };
    }
};

pub const Renderer = struct {
    mesh: *const Mesh,
    arena: Allocator,
    view: []Vec = &.{},
    weld: []u32 = &.{},
    normals: []Vec = &.{},
    width: usize = 0,
    height: usize = 0,
    depth: []f32 = &.{},
    pixels: [][4]u8 = &.{},
    bias: f64 = 0,
    /// Flat, so its lines stand on the terminal background even where
    /// arrowheads and hatches add triangles.
    drawing: bool = false,
    work: u64 = 0,

    fn run(r: *Renderer, gpa: Allocator, max_width: usize, max_height: usize, options: Options) Error!Raster {
        const m = r.mesh;
        if (m.triangles.items.len == 0 and m.lines.items.len == 0) return error.InvalidCad;
        const minimum: usize = if (options.view == .auto) 16 else 1;
        const w = @max(max_width, minimum);
        const h = @max(max_height, minimum);
        if (w > max_work / (samples * samples) / h) return error.CadTooLarge;
        try r.project(w * samples, h * samples, options);

        r.depth = try r.arena.alloc(f32, r.width * r.height);
        @memset(r.depth, -std.math.inf(f32));
        r.pixels = try r.arena.alloc([4]u8, r.width * r.height);
        @memset(r.pixels, @splat(0));

        const surfaces = m.triangles.items.len > 0;
        if (surfaces and options.mode != .wireframe) {
            try r.weldPoints();
            try r.faceNormals();
            try r.fillAll(options);
            if (options.mode == .xray) {
                // Keep the shaded silhouette but expose even the rear edges.
                for (r.pixels) |*px| if (px[3] != 0) {
                    px[3] = 96;
                };
                @memset(r.depth, -std.math.inf(f32));
            }
        }
        const ink = if (surfaces and !r.drawing and options.mode == .solid) edge_dark else wire;
        const line_count = m.gizmo_start orelse m.lines.items.len;
        for (m.lines.items[0..line_count]) |l| try r.stroke(l.v, l.color orelse ink);
        if (options.mode == .wireframe) {
            for (m.triangles.items) |t| for (0..3) |k| try r.stroke(.{ t.v[k], t.v[(k + 1) % 3] }, wire);
        } else if (surfaces and options.mode != .material and line_count == 0) try r.featureEdges(ink);
        if (m.gizmo_start) |start| {
            @memset(r.depth, -std.math.inf(f32));
            for (m.lines.items[start..]) |l| try r.stroke(l.v, l.color orelse ink);
        }
        return r.resolve(gpa);
    }

    /// Points in sample space: x right, y down, z towards the viewer.
    pub fn project(r: *Renderer, w: usize, h: usize, options: Options) Error!void {
        const camera = options.view;
        const m = r.mesh;
        const used = try r.arena.alloc(bool, m.points.items.len);
        @memset(used, false);
        for (m.triangles.items) |t| for (t.v) |i| {
            used[i] = true;
        };
        for (m.lines.items) |l| for (l.v) |i| {
            used[i] = true;
        };
        const box = bounds(m.points.items, used);
        const extent = sub(box[1], box[0]);
        const longest = @max(extent[0], @max(extent[1], extent[2]));
        // The floor keeps a denormal-sized model from scaling to infinity.
        if (longest <= 1e-60) return error.InvalidCad;
        r.drawing = extent[2] <= longest * 1e-6;
        const selected: View = if (camera != .auto)
            camera
        else if (r.drawing)
            .top
        else if (extent[1] <= longest * 1e-6)
            .front
        else if (extent[0] <= longest * 1e-6)
            .right
        else
            .iso;
        const base: Vec = switch (selected) {
            .top => .{ 0, 0, 1 },
            .front => .{ 0, -1, 0 },
            .right => .{ 1, 0, 0 },
            .iso => unit(.{ 1, -1.4, 1.05 }),
            .auto, .quad => unreachable,
        };
        const axis: Vec = if (base[2] == 1) .{ 1, 0, 0 } else unit(cross(.{ 0, 0, 1 }, base));
        // Rotate in the preset frame so even top has a well-defined yaw.
        const yaw = std.math.degreesToRadians(options.yaw);
        const pitch = std.math.degreesToRadians(options.pitch);
        const horizontal = add(mul(base, @cos(yaw)), mul(axis, @sin(yaw)));
        const right = sub(mul(axis, @cos(yaw)), mul(base, @sin(yaw)));
        const toward = add(mul(horizontal, @cos(pitch)), mul(cross(base, axis), @sin(pitch)));
        const up = cross(toward, right);

        r.view = try r.arena.alloc(Vec, m.points.items.len);
        for (r.view, m.points.items) |*v, p| {
            // Subtracting the corner first keeps survey coordinates,
            // which sit millions of units out, from losing precision.
            const q = sub(p, box[0]);
            v.* = .{ dot(q, right), -dot(q, up), dot(q, toward) };
        }
        const seen = bounds(r.view, used);
        const pad = @min(2 * samples, float(@min(w, h)) / 4);
        const span = sub(seen[1], seen[0]);
        const scale = @min(
            (float(w) - 2 * pad) / @max(span[0], longest * 1e-9),
            (float(h) - 2 * pad) / @max(span[1], longest * 1e-9),
        ) * options.zoom;
        // A cropped raster would be centered and enlarged again by letterbox.
        const viewport = options.zoom != 1 or options.pan_x != 0 or options.pan_y != 0;
        const x = if (viewport) (float(w) - span[0] * scale) / 2 + float(w) * options.pan_x / 100 else pad;
        const y = if (viewport) (float(h) - span[1] * scale) / 2 - float(h) * options.pan_y / 100 else pad;
        for (r.view) |*v| v.* = .{
            (v[0] - seen[0][0]) * scale + x,
            (v[1] - seen[0][1]) * scale + y,
            (v[2] - seen[0][2]) * scale,
        };
        r.width = if (viewport) w else sampleSize(span[0] * scale + 2 * pad, w);
        r.height = if (viewport) h else sampleSize(span[1] * scale + 2 * pad, h);
        // Enough to lift an edge off the faces it borders, and too
        // little to pull one through a thin wall.
        r.bias = 1.5 * samples;
    }

    fn sampleSize(wanted: f64, limit: usize) usize {
        const n: usize = @intFromFloat(@ceil(wanted / samples));
        return @min(limit, @max(1, n) * samples);
    }

    /// Coincident points under one index, so formats that repeat each
    /// corner still shade smoothly and still have shared edges.
    fn weldPoints(r: *Renderer) Error!void {
        r.weld = try r.arena.alloc(u32, r.view.len);
        var seen: std.AutoHashMapUnmanaged([3]i64, u32) = .empty;
        for (r.view, r.weld, 0..) |v, *to, i| {
            var key: [3]i64 = undefined;
            // An unused point can sit anywhere, so clamp it.
            for (&key, v) |*k, c| k.* = @intFromFloat(std.math.clamp(@round(c * 128), -1e15, 1e15));
            const got = try seen.getOrPut(r.arena, key);
            if (!got.found_existing) got.value_ptr.* = @intCast(i);
            to.* = got.value_ptr.*;
        }
    }

    fn faceNormals(r: *Renderer) Error!void {
        const all = r.mesh.triangles.items;
        r.normals = try r.arena.alloc(Vec, all.len);
        for (r.normals, all) |*n, t| {
            const c = cross(sub(r.view[t.v[1]], r.view[t.v[0]]), sub(r.view[t.v[2]], r.view[t.v[0]]));
            // Kept at twice the triangle's area, which is the weight
            // it should have in its corners' normals.
            n.* = c;
        }
    }

    const Layer = struct {
        face: u32,
        z: f64,

        fn behind(_: void, a: Layer, b: Layer) bool {
            return a.z < b.z;
        }
    };

    fn fillAll(r: *Renderer, options: Options) Error!void {
        const all = r.mesh.triangles.items;
        const start = try r.arena.alloc(u32, r.view.len + 1);
        @memset(start, 0);
        for (all) |t| for (t.v) |i| {
            start[r.weld[i] + 1] += 1;
        };
        for (start[1..], 0..) |*s, i| s.* += start[i];
        const faces = try r.arena.alloc(u32, all.len * 3);
        const next = try r.arena.dupe(u32, start[0..r.view.len]);
        for (all, 0..) |t, f| for (t.v) |i| {
            const w = r.weld[i];
            faces[next[w]] = @intCast(f);
            next[w] += 1;
        };
        // Draw opaque surfaces first. Approximate back-to-front ordering
        // by centroid to avoid per-sample fragment lists on large meshes.
        var layers: std.ArrayList(Layer) = .empty;
        for (all, 0..) |t, i| {
            const f: u32 = @intCast(i);
            if (options.mode == .material and r.mesh.surfaceMaterial(f).alpha_mode == .blend) {
                try layers.append(r.arena, .{ .face = f, .z = r.view[t.v[0]][2] + r.view[t.v[1]][2] + r.view[t.v[2]][2] });
            } else try r.fillFace(f, start, faces, options);
        }
        std.mem.sortUnstable(Layer, layers.items, {}, Layer.behind);
        for (layers.items) |layer| try r.fillFace(layer.face, start, faces, options);
    }

    fn fillFace(r: *Renderer, f: u32, start: []const u32, faces: []const u32, options: Options) Error!void {
        const t = r.mesh.triangles.items[f];
        const own = unit(r.normals[f]);
        var corners: [3]Vec = @splat(own);
        for (&corners, t.v) |*corner, i| {
            const around = faces[start[r.weld[i]]..start[r.weld[i] + 1]];
            // The hub of a huge fan would cost its square, and is
            // flat or a cone's tip anyway.
            if (around.len > 64) continue;
            var sum: Vec = @splat(0);
            for (around) |g| {
                const n = r.normals[g];
                const d = dot(own, unit(n));
                if (@abs(d) < crease) continue;
                sum = add(sum, mul(n, std.math.sign(d)));
            }
            if (dot(sum, sum) > 0) corner.* = unit(sum);
        }
        const mapping = if (r.mesh.mappings.count() == 0) null else r.mesh.mappings.getPtr(@intCast(f));
        const v = t.v;
        const material = options.mode == .material;
        const mat: Material = if (material) r.mesh.surfaceMaterial(f) else .{};
        const uv = if (mat.normal_texture != null or mat.metallic_roughness_texture != null)
            r.mesh.material_uv.getPtr(f) orelse if (mapping) |map| &map.uv else null
        else
            null;
        const a = r.view[v[0]];
        const b = r.view[v[1]];
        const c = r.view[v[2]];
        const area = (b[0] - a[0]) * (c[1] - a[1]) - (c[0] - a[0]) * (b[1] - a[1]);
        if (@abs(area) < 1e-9) return;
        // Half-open scanlines and spans prevent a shared edge blending twice.
        const blend = mat.alpha_mode == .blend;
        const frame = if (uv != null and mat.normal_texture != null) preview.Frame.init(a, b, c, uv.?.*) else null;
        const top = @max(0, @min(a[1], @min(b[1], c[1])));
        const bottom = @min(float(r.height) - 0.5, @max(a[1], @max(b[1], c[1])));
        if (bottom < top) return;
        var y: usize = @intFromFloat(@floor(top));
        const last: usize = @intFromFloat(@floor(bottom));
        while (y <= last) : (y += 1) {
            const cy = float(y) + 0.5;
            var x0 = std.math.inf(f64);
            var x1 = -std.math.inf(f64);
            for ([_][2]Vec{ .{ a, b }, .{ b, c }, .{ c, a } }) |e| {
                const lo = @min(e[0][1], e[1][1]);
                const hi = @max(e[0][1], e[1][1]);
                if (cy < lo or cy > hi or hi == lo or (blend and cy == hi)) continue;
                const x = e[0][0] + (cy - e[0][1]) / (e[1][1] - e[0][1]) * (e[1][0] - e[0][0]);
                x0 = @min(x0, x);
                x1 = @max(x1, x);
            }
            r.work += 1;
            if (r.work > max_work) return error.CadTooLarge;
            if (x1 < x0) continue;
            const from = @max(0, @ceil(x0 - 0.5));
            const to = @min(float(r.width) - 1, if (blend) @ceil(x1 - 0.5) - 1 else @floor(x1 - 0.5));
            if (to < from) continue;
            var x: usize = @intFromFloat(from);
            const end: usize = @intFromFloat(to);
            r.work += end - x + 1;
            if (r.work > max_work) return error.CadTooLarge;
            while (x <= end) : (x += 1) {
                const cx = float(x) + 0.5;
                const wb = ((cx - a[0]) * (c[1] - a[1]) - (c[0] - a[0]) * (cy - a[1])) / area;
                const wc = ((b[0] - a[0]) * (cy - a[1]) - (cx - a[0]) * (b[1] - a[1])) / area;
                const wa = 1 - wb - wc;
                const z: f32 = @floatCast(wa * a[2] + wb * b[2] + wc * c[2]);
                const at = y * r.width + x;
                if (z <= r.depth[at]) continue;
                var surface = t.color orelse steel;
                var alpha: u8 = 255;
                if (mapping) |map| {
                    const pixel = sample(r.mesh.textures.items[map.texture_id], map.uv, wb, wc, options.mode == .uv);
                    alpha = pixel[3];
                    surface = pixel[0..3].*;
                    if (material and t.material_id != null) {
                        if (t.color) |tint| for (&surface, tint) |*s, factor| {
                            s.* = @intCast(@as(u16, s.*) * factor / 255);
                        };
                    }
                }
                alpha = if (material) mat.opacity(alpha) else if (alpha < 128) 0 else 255;
                if (alpha == 0) continue;
                var normal = add(add(mul(corners[0], wa), mul(corners[1], wb)), mul(corners[2], wc));
                if (!blend) r.depth[at] = z;
                if (!material) {
                    r.pixels[at] = shade(normal, surface);
                    continue;
                }
                var metallic = mat.metallic;
                var roughness = mat.roughness;
                if (uv) |coords| {
                    if (mat.metallic_roughness_texture) |id| {
                        const mr = sample(r.mesh.textures.items[id], coords.*, wb, wc, false);
                        roughness *= preview.channel(mr[1]);
                        metallic *= preview.channel(mr[2]);
                    }
                    if (frame) |basis| {
                        const pixel = sample(r.mesh.textures.items[mat.normal_texture.?], coords.*, wb, wc, false);
                        normal = basis.perturb(normal, pixel, mat.normal_scale);
                    }
                }
                const src = preview.shade(normal, surface, metallic, roughness, alpha);
                r.pixels[at] = preview.over(src, r.pixels[at]);
            }
        }
    }

    /// Sharp and open edges, for formats that carry only triangles.
    fn featureEdges(r: *Renderer, color: Color) Error!void {
        const Edge = struct { face: u32, seen: u32 };
        var edges: std.AutoArrayHashMapUnmanaged([2]u32, Edge) = .empty;
        for (r.mesh.triangles.items, 0..) |t, f| {
            if (dot(r.normals[f], r.normals[f]) < 1e-18) continue;
            for (0..3) |k| {
                const p = r.weld[t.v[k]];
                const q = r.weld[t.v[(k + 1) % 3]];
                if (p == q) continue;
                const got = try edges.getOrPut(r.arena, .{ @min(p, q), @max(p, q) });
                if (!got.found_existing) {
                    got.value_ptr.* = .{ .face = @intCast(f), .seen = 1 };
                    continue;
                }
                const e = got.value_ptr;
                // 2 marks a smooth pair and 3 a sharp one.
                if (e.seen == 3) continue;
                const d = dot(unit(r.normals[e.face]), unit(r.normals[f]));
                e.seen = if (@abs(d) < crease) 3 else 2;
            }
        }
        for (edges.keys(), edges.values()) |key, e| if (e.seen != 2) try r.stroke(key, color);
    }

    fn stroke(r: *Renderer, v: [2]u32, color: Color) Error!void {
        const a = r.view[v[0]];
        const b = r.view[v[1]];
        // Clip the centerline against a one-sample halo for the 3x3 brush.
        const delta = sub(b, a);
        var first: f64 = 0;
        var last: f64 = 1;
        for ([_]usize{ r.width, r.height }, 0..) |size, k| {
            if (delta[k] == 0) {
                if (a[k] < -1 or a[k] >= float(size) + 1) return;
                continue;
            }
            const lo = (-1 - a[k]) / delta[k];
            const hi = (float(size) + 1 - a[k]) / delta[k];
            first = @max(first, @min(lo, hi));
            last = @min(last, @max(lo, hi));
            if (first > last) return;
        }
        const length = (last - first) * @max(@abs(delta[0]), @abs(delta[1]));
        const steps: usize = @intFromFloat(@ceil(@max(1, length)));
        r.work += (steps + 1) * 9;
        if (r.work > max_work) return error.CadTooLarge;
        for (0..steps + 1) |i| {
            const t = first + (last - first) * float(i) / float(steps);
            const p = add(mul(a, 1 - t), mul(b, t));
            if (p[0] < -1 or p[1] < -1 or p[0] >= float(r.width) + 1 or p[1] >= float(r.height) + 1) continue;
            const z: f32 = @floatCast(p[2] + r.bias);
            const cx: usize = @intFromFloat(@floor(p[0]) + 1);
            const cy: usize = @intFromFloat(@floor(p[1]) + 1);
            for (cy -| 2..@min(r.height, cy + 1)) |y| for (cx -| 2..@min(r.width, cx + 1)) |x| {
                const at = y * r.width + x;
                if (z < r.depth[at]) continue;
                r.depth[at] = z;
                r.pixels[at] = .{ color[0], color[1], color[2], 255 };
            };
        }
    }

    fn resolve(r: *Renderer, gpa: Allocator) Error!Raster {
        const w = r.width / samples;
        const h = r.height / samples;
        const rgba = try gpa.alloc(u8, w * h * 4);
        for (0..h) |y| for (0..w) |x| {
            var sums: [3]u32 = @splat(0);
            var covered: u32 = 0;
            for (0..samples) |dy| for (0..samples) |dx| {
                const px = r.pixels[(y * samples + dy) * r.width + x * samples + dx];
                if (px[3] == 0) continue;
                covered += px[3];
                for (&sums, px[0..3]) |*s, c| s.* += @as(u32, c) * px[3];
            };
            const out = rgba[(y * w + x) * 4 ..][0..4];
            out.* = @splat(0);
            if (covered == 0) continue;
            for (out[0..3], sums) |*o, s| o.* = @intCast(s / covered);
            out[3] = @intCast(covered / (samples * samples));
        };
        return .{ .width = w, .height = h, .rgba = rgba, .skipped_faces = r.mesh.skipped_faces };
    }
};

fn texel(coord: f64, size: usize) usize {
    // A tiny negative coordinate can round up to exactly 1 after wrapping.
    const wrapped = coord - @floor(coord);
    return @min(size - 1, @as(usize, @intFromFloat(wrapped * float(size))));
}

fn sample(texture: Texture, uv: [3][2]f64, wb: f64, wc: f64, checker: bool) [4]u8 {
    // Wrap only after interpolation so a triangle can span several repeats.
    var coord: [2]f64 = undefined;
    for (&coord, uv[0], uv[1], uv[2]) |*out, a, b, c| out.* = a + wb * (b - a) + wc * (c - a);
    if (checker) {
        const odd = (texel(coord[0], 8) + texel(coord[1], 8)) % 2 != 0;
        return if (odd) .{ 60, 85, 110, 255 } else .{ 230, 230, 230, 255 };
    }
    const x = texel(coord[0], texture.width);
    const y = texel(coord[1], texture.height);
    const pixel = texture.rgba[(y * texture.width + x) * 4 ..][0..4];
    return pixel.*;
}

/// Lit from above the viewer's right shoulder, with the surface turned
/// to face them, since many files don't wind their triangles the same way.
fn shade(normal: Vec, color: Color) [4]u8 {
    var n = unit(normal);
    if (n[2] < 0) n = mul(n, -1);
    // Sample space has y down, so light from above is negative y.
    const key = comptime unit(.{ 0.35, -0.8, 0.5 });
    const light = 0.36 + 0.56 * @max(0, dot(n, key)) + 0.16 * n[2];
    var out: [4]u8 = .{ 0, 0, 0, 255 };
    for (out[0..3], color) |*o, c| o.* = @intFromFloat(@min(255, @as(f64, @floatFromInt(c)) * light * 1.12));
    return out;
}

fn bounds(points: []const Vec, used: []const bool) [2]Vec {
    var lo: Vec = @splat(std.math.inf(f64));
    var hi: Vec = @splat(-std.math.inf(f64));
    for (points, used) |p, u| if (u) for (0..3) |k| {
        lo[k] = @min(lo[k], p[k]);
        hi[k] = @max(hi[k], p[k]);
    };
    return .{ lo, hi };
}

fn float(n: usize) f64 {
    return @floatFromInt(n);
}

pub fn add(a: Vec, b: Vec) Vec {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

pub fn sub(a: Vec, b: Vec) Vec {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

pub fn mul(a: Vec, s: f64) Vec {
    return .{ a[0] * s, a[1] * s, a[2] * s };
}

pub fn dot(a: Vec, b: Vec) f64 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

pub fn cross(a: Vec, b: Vec) Vec {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

/// `a` at length one, or zero when it has no direction.
pub fn unit(a: Vec) Vec {
    const len = @sqrt(dot(a, a));
    return if (len > 0) mul(a, 1 / len) else @splat(0);
}

fn testDecode(gpa: Allocator, bytes: []const u8) Error!Texture {
    return .{ .width = 2, .height = 2, .rgba = try gpa.dupe(u8, bytes) };
}

test "texture limits and UV validation reject malformed inputs" {
    var m = Mesh.init(std.testing.allocator);
    defer m.deinit();
    try std.testing.expect(try m.addTexture("") == null);
    m.decode_texture = testDecode;
    try std.testing.expectError(error.InvalidCad, m.addTexture("short"));
    const pixels: [16]u8 = @splat(255);
    m.texture_pixels = max_texture_pixels - 3;
    try std.testing.expectError(error.CadTooLarge, m.addTexture(&pixels));
    m.texture_pixels = 0;
    for (0..max_textures) |i| try std.testing.expectEqual(i, (try m.addTexture(&pixels)).?);
    try std.testing.expectError(error.CadTooLarge, m.addTexture(&pixels));
    const v = try m.point(.{ 0, 0, 0 });
    try m.triangle(.{ v, v, v }, null);
    var uv: [3][2]f64 = @splat(.{ 0, 0 });
    try std.testing.expectError(error.InvalidCad, m.mapTexture(1, 0, uv));
    try std.testing.expectError(error.InvalidCad, m.mapTexture(0, max_textures, uv));
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -1e7 }) |bad| {
        uv[2][1] = bad;
        try std.testing.expectError(error.InvalidCad, m.mapTexture(0, 0, uv));
    }
    try std.testing.expectEqual(0, m.mappings.count());
    try std.testing.expectError(error.InvalidCad, m.mapMaterial(0, .{}, uv));
    try std.testing.expectError(error.InvalidCad, m.mapMaterial(0, .{ .normal_texture = max_textures }, null));
    try std.testing.expectError(error.InvalidCad, m.mapMaterial(0, .{ .metallic = std.math.nan(f64) }, null));
    try m.mapMaterial(0, .{}, null);
}

test "top-left texture repeats, cuts out before depth writes and supports UV inspection" {
    const gpa = std.testing.allocator;
    var m = Mesh.init(gpa);
    defer m.deinit();
    m.decode_texture = testDecode;
    const id = (try m.addTexture(&.{ 255, 0, 0, 128, 0, 255, 0, 255, 0, 0, 255, 255, 0, 0, 0, 127 })).?;
    for ([_]f64{ 1, 0 }) |z| {
        try m.triangle(.{ try m.point(.{ 0, 1, z }), try m.point(.{ 1, 1, z }), try m.point(.{ 0, 0, z }) }, .{ 255, 255, 0 });
    }
    try m.mapTexture(0, id, .{ .{ -1, 1 }, .{ 1, 1 }, .{ -1, 3 } });
    // At 68 px with 2 px padding, each texel spans 16 px.
    const r = try m.renderView(gpa, 68, 68, .top);
    defer gpa.free(r.rgba);
    const colors = [_]Color{ .{ 255, 0, 0 }, .{ 0, 255, 0 }, .{ 0, 0, 255 }, .{ 255, 255, 0 }, .{ 255, 0, 0 } };
    for (colors, [_]usize{ 10, 26, 10, 26, 42 }, [_]usize{ 10, 10, 26, 26, 10 }) |color, x, y| {
        try std.testing.expectEqual(shade(.{ 0, 0, 1 }, color), r.rgba[(y * r.width + x) * 4 ..][0..4].*);
    }
    const checker = try m.renderOptions(gpa, 68, 68, .{ .view = .top, .mode = .uv });
    defer gpa.free(checker.rgba);
    const at = (26 * checker.width + 26) * 4;
    try std.testing.expect(checker.rgba[at] > checker.rgba[at + 16]);
}

fn testBox(m: *Mesh) !void {
    for (0..8) |i| _ = try m.point(.{ @floatFromInt(i & 1), @floatFromInt(i >> 1 & 1), @floatFromInt(i >> 2) });
    for ([_][4]u32{ .{ 0, 1, 3, 2 }, .{ 4, 5, 7, 6 }, .{ 0, 1, 5, 4 }, .{ 2, 3, 7, 6 }, .{ 0, 2, 6, 4 }, .{ 1, 3, 7, 5 } }) |q| {
        try m.triangle(.{ q[0], q[1], q[2] }, null);
        try m.triangle(.{ q[0], q[2], q[3] }, null);
    }
}

test "a box shows three faces, dark edges and a clear background" {
    const gpa = std.testing.allocator;
    var m: Mesh = .init(gpa);
    defer m.deinit();
    try testBox(&m);
    const r = try m.render(gpa, 200, 160);
    defer gpa.free(r.rgba);
    try std.testing.expect(r.width <= 200 and r.height == 160);
    try std.testing.expectEqual(@as(u8, 0), r.rgba[3]);
    var counts: std.AutoHashMapUnmanaged([4]u8, usize) = .empty;
    defer counts.deinit(gpa);
    for (0..r.width * r.height) |i| {
        const got = try counts.getOrPutValue(gpa, r.rgba[i * 4 ..][0..4].*, 0);
        got.value_ptr.* += 1;
    }
    var faces: usize = 0;
    var it = counts.iterator();
    while (it.next()) |e| if (e.key_ptr[3] == 255 and e.value_ptr.* > 2000) {
        faces += 1;
    };
    try std.testing.expectEqual(@as(usize, 3), faces);
    try std.testing.expect(counts.get(.{ edge_dark[0], edge_dark[1], edge_dark[2], 255 }).? > 100);
}

test "a flat drawing is seen straight on, even far from the origin" {
    const gpa = std.testing.allocator;
    var m: Mesh = .init(gpa);
    defer m.deinit();
    const at = 5_000_000.0;
    const c = [_]u32{
        try m.point(.{ at, at, 0 }),           try m.point(.{ at + 40, at, 0 }),
        try m.point(.{ at + 40, at + 20, 0 }), try m.point(.{ at, at + 20, 0 }),
    };
    for (0..4) |i| try m.line(.{ c[i], c[(i + 1) % 4] }, .{ 255, 0, 0 });
    const r = try m.render(gpa, 200, 200);
    defer gpa.free(r.rgba);
    try std.testing.expect(r.width == 200 and r.height > 95 and r.height < 105);
    try std.testing.expectEqual(@as(u8, 0), r.rgba[(r.height / 2 * r.width + r.width / 2) * 4 + 3]);
    try std.testing.expectEqual(@as(u8, 255), r.rgba[(r.height / 2 * r.width + 2) * 4]);
}

test "bad geometry is an error rather than a crash" {
    const gpa = std.testing.allocator;
    var m: Mesh = .init(gpa);
    defer m.deinit();
    try std.testing.expectError(error.InvalidCad, m.render(gpa, 100, 100));
    try std.testing.expectError(error.InvalidCad, m.point(.{ std.math.nan(f64), 0, 0 }));
    const p = try m.point(.{ 1, 1, 1 });
    try std.testing.expectError(error.InvalidCad, m.triangle(.{ p, p, 9 }, null));
    try m.triangle(.{ p, p, p }, null);
    try std.testing.expectError(error.InvalidCad, m.render(gpa, 100, 100));
}

test "orbit rotates in preset coordinates, including top" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var m: Mesh = .init(gpa);
    try testBox(&m);
    var r: Renderer = .{ .mesh = &m, .arena = gpa };
    try r.project(200, 200, .{ .view = .front, .yaw = 90 });
    const right = r.view;
    try r.project(200, 200, .{ .view = .right });
    for (r.view, right) |a, b| for (a, b) |x, y| try std.testing.expectApproxEqAbs(x, y, 1e-8);
    try r.project(200, 200, .{ .view = .top, .pitch = -90 });
    try std.testing.expect(r.view[0][1] > r.view[4][1]); // +Z is up in front view
}

test "pan and zoom use a fixed viewport and clip strokes on all sides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var m: Mesh = .init(gpa);
    try m.line(.{ try m.point(.{ 0, 0, 0 }), try m.point(.{ 1, 0, 0 }) }, null);
    const r = try m.renderOptions(gpa, 100, 80, .{ .zoom = 0.5, .pan_x = 25, .pan_y = 25 });
    try std.testing.expect(r.width == 100 and r.height == 80);
    try std.testing.expect(r.rgba[(20 * 100 + 75) * 4 + 3] != 0);
    try std.testing.expect(r.rgba[(20 * 100 + 30) * 4 + 3] == 0);
    const crossing = try m.renderOptions(gpa, 100, 80, .{ .zoom = 32 });
    for (0..100) |x| try std.testing.expect(crossing.rgba[(40 * 100 + x) * 4 + 3] != 0);
    for ([_]Options{ .{ .pan_x = 110 }, .{ .pan_x = -110 }, .{ .pan_y = 110 }, .{ .pan_y = -110 } }) |opts| {
        const offscreen = try m.renderOptions(gpa, 100, 80, opts);
        try std.testing.expect(std.mem.allEqual(u8, offscreen.rgba, 0));
    }
    try std.testing.expectError(error.InvalidCad, m.renderOptions(gpa, 100, 80, .{ .zoom = std.math.nan(f64) }));
    try std.testing.expectError(error.CadTooLarge, m.render(gpa, std.math.maxInt(usize), 80));
}

test "quad propagates zoom and display mode to each tile" {
    const gpa = std.testing.allocator;
    var m: Mesh = .init(gpa);
    defer m.deinit();
    try testBox(&m);
    for ([_]Options{ .{ .mode = .solid }, .{ .mode = .wireframe }, .{ .mode = .xray } }, [_]u8{ 255, 0, 96 }) |opts, alpha| {
        var quad = opts;
        quad.view = .quad;
        quad.zoom = 2;
        const r = try m.renderOptions(gpa, 128, 128, quad);
        defer gpa.free(r.rgba);
        for (1..4) |i| {
            const x = i % 2 * 64 + 15;
            const y = i / 2 * 64 + 32;
            try std.testing.expectEqual(alpha, r.rgba[(y * 128 + x) * 4 + 3]);
        }
    }
}

test "wireframe keeps triangle edges when a mesh also contains lines" {
    const gpa = std.testing.allocator;
    var m = Mesh.init(gpa);
    defer m.deinit();
    _ = try m.point(.{ 0, 0, 0 });
    _ = try m.point(.{ 1, 0, 0 });
    _ = try m.point(.{ 0, 1, 0 });
    try m.triangle(.{ 0, 1, 2 }, null);
    try m.line(.{ 0, 1 }, null);
    const r = try m.renderOptions(gpa, 64, 64, .{ .mode = .wireframe });
    defer gpa.free(r.rgba);
    try std.testing.expect(!std.mem.allEqual(u8, r.rgba[0 .. r.rgba.len / 2], 0));
}

fn previewPixel(m: *Mesh) ![4]u8 {
    const r = try m.renderOptions(m.gpa, 68, 68, .{ .view = .top, .mode = .material });
    defer m.gpa.free(r.rgba);
    return r.rgba[(12 * r.width + 12) * 4 ..][0..4].*;
}

test "material maps alter reflections and the tangent normal" {
    var m = Mesh.init(std.testing.allocator);
    defer m.deinit();
    try m.triangle(.{ try m.point(.{ 0, 1, 0 }), try m.point(.{ 1, 1, 0 }), try m.point(.{ 0, 0, 0 }) }, steel);
    m.decode_texture = testDecode;
    const id = (try m.addTexture(&.{ 128, 0, 255, 255, 128, 0, 255, 255, 128, 0, 255, 255, 128, 0, 255, 255 })).?;
    const uv = [3][2]f64{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 } };
    try m.mapMaterial(0, .{ .metallic = 1, .roughness = 1 }, null);
    const matte = try previewPixel(&m);
    try m.mapMaterial(0, .{ .metallic = 1, .roughness = 1, .metallic_roughness_texture = id }, uv);
    const smooth = try previewPixel(&m);
    try std.testing.expect(!std.meta.eql(matte, smooth));
    try std.testing.expectEqual(preview.shade(.{ 0, 0, 1 }, steel, 1, 0, 255), smooth);
    try m.mapMaterial(0, .{ .metallic = 1, .roughness = 0, .normal_texture = id }, uv);
    try std.testing.expect(!std.meta.eql(smooth, try previewPixel(&m)));
}

test "translucent quad covers its diagonal once and blends over later opaque geometry" {
    var m = Mesh.init(std.testing.allocator);
    defer m.deinit();
    for ([_]Vec{ .{ 0, 1, 1 }, .{ 1, 1, 1 }, .{ 1, 0, 1 }, .{ 0, 0, 1 } }) |p| _ = try m.point(p);
    try m.triangle(.{ 0, 1, 2 }, .{ 255, 0, 0 });
    try m.triangle(.{ 0, 2, 3 }, .{ 255, 0, 0 });
    for (0..2) |i| try m.mapMaterial(i, .{ .alpha = 0.5, .alpha_mode = .blend }, null);
    const front = try previewPixel(&m);
    try std.testing.expectEqual(128, front[3]);
    try m.triangle(.{ try m.point(.{ 0, 1, 0 }), try m.point(.{ 1, 1, 0 }), try m.point(.{ 0, 0, 0 }) }, .{ 0, 0, 255 });
    const result = try previewPixel(&m);
    try std.testing.expect(result[3] == 255 and result[0] < front[0] and result[2] > front[2]);
}
