//! CAD and 3D model files as pictures: STEP, IGES, STL, OBJ, PLY, OFF,
//! AMF, 3MF, glTF, DXF, Blockbench, Minecraft and VOX.
//!
//! The format comes from the bytes, never the name, because `.stp` is
//! also SystemTap's and `.obj` a linker's. Each parser fills the one
//! `Mesh`, which draws itself; see `cad/mesh.zig` for the view.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dxf = @import("cad/dxf.zig");
const gltf = @import("cad/gltf.zig");
const iges = @import("cad/iges.zig");
const mesh = @import("cad/mesh.zig");
const meshes = @import("cad/meshes.zig");
const step = @import("cad/step.zig");
const threemf = @import("cad/threemf.zig");

const fbx = @import("cad/fbx.zig");
const dae = @import("cad/dae.zig");
const usd = @import("cad/usd.zig");
pub const rhino = @import("cad/rhino.zig");
pub const pick = @import("cad/pick.zig");
const bbmodel = @import("cad/bbmodel.zig");
const minecraft = @import("cad/minecraft.zig");
const vox = @import("cad/vox.zig");
pub const inspection = @import("cad/inspect.zig");
pub const validate = @import("cad/validate.zig").validate;
pub const measure = @import("cad/measure.zig");
pub const ring = @import("cad/ring.zig");
pub const Options = mesh.Options;
pub const Texture = mesh.Texture;
pub const Pose = @import("cad/catalog.zig").Pose;
pub const Catalog = @import("cad/catalog.zig").Catalog;
pub const revision = @import("cad/revision.zig");
pub const section = @import("cad/section.zig");
pub const manipulate = @import("cad/manipulate.zig");
pub const Handles = @import("cad/handles.zig");
pub const Edit = @import("cad/edit.zig").Edit;
pub const Decoder = *const fn (Allocator, []const u8) Error!Texture;
pub const Error = mesh.Error;
pub const Raster = mesh.Raster;
pub const View = mesh.View;
pub const isStep = step.sniff;
/// Where a glTF finds the buffers it keeps in files beside it.
pub const Files = gltf.Files;

/// Models run larger than photos, and parse in a single pass.
pub const max_bytes = 64 << 20;

pub const Format = union(enum) {
    step,
    gltf,
    threemf,
    dxf,
    iges,
    fbx,
    rhino,
    dae,
    usd,
    bbmodel,
    minecraft,
    vox,
    mesh: meshes.Kind,

    pub fn name(f: Format) []const u8 {
        return switch (f) {
            .mesh => |kind| @tagName(kind),
            .threemf => "3mf",
            .rhino => "3dm",
            else => @tagName(f),
        };
    }

    // Report the units of the parsed coordinates, not an assumption about
    // the exporter. In particular OBJ and STL do not specify a scale.
    pub fn units(f: Format) ?[]const u8 {
        return switch (f) {
            .step, .iges => "mm",
            .gltf, .usd, .dae => "m",
            .vox => "voxel",
            else => null,
        };
    }
};

fn joinAsset(a: Allocator, base: []const u8, rel: []const u8) ![]u8 {
    // Keep POSIX `/` when joining pack/glTF-style paths on Windows.
    if (std.mem.indexOfScalar(u8, base, '\\') == null and std.mem.indexOfScalar(u8, rel, '\\') == null) {
        if (base.len == 0) return a.dupe(u8, rel);
        if (std.mem.endsWith(u8, base, "/")) return std.fmt.allocPrint(a, "{s}{s}", .{ base, rel });
        return std.fmt.allocPrint(a, "{s}/{s}", .{ base, rel });
    }
    return std.fs.path.join(a, &.{ base, rel });
}

/// Resolve Minecraft resources relative to the enclosing assets tree only
/// when the model itself lives in assets/<namespace>/models/.... Never
/// search arbitrary ancestors or treat resource identifiers as URLs.
pub fn assetPath(a: Allocator, dir: []const u8, name: []const u8) ![]u8 {
    if (std.mem.startsWith(u8, name, "assets/")) {
        var base = dir;
        while (base.len != 0) {
            if (std.mem.eql(u8, std.fs.path.basename(base), "models")) {
                if (std.fs.path.dirname(base)) |ns| {
                    if (std.fs.path.dirname(ns)) |assets| {
                        if (std.mem.eql(u8, std.fs.path.basename(assets), "assets"))
                            return joinAsset(a, assets, name["assets/".len..]);
                    }
                }
            }
            const parent = std.fs.path.dirname(base) orelse break;
            if (parent.len >= base.len) break;
            base = parent;
        }
    }
    return joinAsset(a, dir, name);
}

test "Minecraft pack assets use the namespace root, not a path substring" {
    const a = std.testing.allocator;
    const file = "assets/pack/textures/apple.png";
    const pack = try assetPath(a, "/tmp/pack/assets/fruit/models/item", file);
    defer a.free(pack);
    try std.testing.expectEqualStrings("/tmp/pack/assets/pack/textures/apple.png", pack);
    const other = try assetPath(a, "myassets/a/models", file);
    defer a.free(other);
    try std.testing.expectEqualStrings("myassets/a/models/assets/pack/textures/apple.png", other);
}

pub const detect = sniff;

fn sniff(bytes: []const u8) ?Format {
    if (step.sniff(bytes)) return .step;
    if (rhino.sniff(bytes)) return .rhino;
    if (fbx.sniff(bytes)) return .fbx;
    if (dae.sniff(bytes)) return .dae;
    if (usd.sniff(bytes)) return .usd;
    if (vox.sniff(bytes)) return .vox;
    if (gltf.sniff(bytes)) return .gltf;
    if (bbmodel.sniff(bytes)) return .bbmodel;
    if (minecraft.sniff(bytes)) return .minecraft;
    if (threemf.sniff(bytes)) return .threemf;
    if (dxf.sniff(bytes)) return .dxf;
    if (iges.sniff(bytes)) return .iges;
    return if (meshes.sniff(bytes)) |kind| .{ .mesh = kind } else null;
}

/// Live exports must include the closing record before we replace a good preview.
pub fn completeStep(bytes: []const u8) bool {
    return step.sniff(bytes) and std.mem.endsWith(u8, std.mem.trimEnd(u8, bytes, " \t\r\n"), "END-ISO-10303-21;");
}

pub fn recognized(bytes: []const u8) bool {
    return sniff(bytes) != null;
}

/// The model in `bytes`, drawn within the given size. The caller owns
/// the pixels.
pub fn render(gpa: Allocator, bytes: []const u8, files: ?Files, max_width: usize, max_height: usize) Error!Raster {
    return renderView(gpa, bytes, files, max_width, max_height, .auto);
}

pub fn renderView(gpa: Allocator, bytes: []const u8, files: ?Files, max_width: usize, max_height: usize, view: View) Error!Raster {
    return renderOptions(gpa, bytes, files, max_width, max_height, .{ .view = view });
}

pub fn renderOptions(gpa: Allocator, bytes: []const u8, files: ?Files, max_width: usize, max_height: usize, options: Options) Error!Raster {
    var scene = try load(gpa, bytes, files);
    defer scene.deinit();
    return scene.geometry.renderOptions(gpa, max_width, max_height, options);
}

/// Shared read-only preview, not an editable substitute for the original.
/// Source bytes are borrowed; the scene owns its tessellation.
pub const Scene = struct {
    source: []const u8,
    format: Format,
    geometry: mesh.Mesh,

    pub fn deinit(s: *Scene) void {
        s.geometry.deinit();
    }
};

pub fn load(gpa: Allocator, bytes: []const u8, files: ?Files) Error!Scene {
    return loadWith(gpa, bytes, files, .{}, null);
}

pub fn loadWith(gpa: Allocator, bytes: []const u8, files: ?Files, pose: Pose, decoder: ?Decoder) Error!Scene {
    if (bytes.len > max_bytes) return error.CadTooLarge;
    if (!(pose.seconds >= 0 and std.math.isFinite(pose.seconds))) return error.InvalidCad;
    const format = sniff(bytes) orelse return error.UnsupportedCad;
    if (pose.texture != null and format != .minecraft) return error.UnsupportedCad;
    var m: mesh.Mesh = .init(gpa);
    errdefer m.deinit();
    m.pose = pose;
    m.decode_texture = decoder;
    if (files) |f| m.assets = .{ .ctx = f.ctx, .load = f.load };
    switch (format) {
        .rhino => try rhino.parse(&m, bytes),
        .fbx => try fbx.parse(&m, bytes),
        .dae => try dae.parse(&m, bytes),
        .usd => try usd.parse(&m, bytes),
        .bbmodel => try bbmodel.parse(&m, bytes),
        .minecraft => try minecraft.parse(&m, bytes),
        .vox => try vox.parse(&m, bytes),
        .step => try step.parse(&m, bytes),
        .gltf => try gltf.parse(&m, bytes, files),
        .threemf => try threemf.parse(&m, bytes),
        .dxf => try dxf.parse(&m, bytes),
        .iges => try iges.parse(&m, bytes),
        .mesh => |kind| try meshes.parse(&m, bytes, kind),
    }
    // The loader context and pose strings may belong to a temporary caller.
    m.assets = null;
    m.pose = .{};
    if (m.triangles.items.len == 0 and m.lines.items.len == 0) return error.InvalidCad;
    if (pose.texture != null and m.mappings.count() == 0) return error.UnsupportedCad;
    if (pose.select != null and m.catalog.nodes.items.len == 0) return error.UnsupportedCad;
    if (pose.animation) |wanted| {
        for (m.catalog.clips.items) |clip| {
            if (std.mem.eql(u8, clip.name, wanted)) break;
        } else return error.UnsupportedCad;
    }
    return .{ .format = format, .source = bytes, .geometry = m };
}

test "quad centers the four selectable views in reading order" {
    const gpa = std.testing.allocator;
    const obj = "v 0 0 0\nv 4 0 1\nv 0 2 0\nf 1 2 3\n";
    const quad = try renderView(gpa, obj, null, 161, 121, .quad);
    defer gpa.free(quad.rgba);
    try std.testing.expectEqual(0, quad.skipped_faces);
    for ([_]View{ .iso, .front, .right, .top }, 0..) |view, i| {
        const tile = try renderView(gpa, obj, null, 80, 60, view);
        defer gpa.free(tile.rgba);
        switch (view) {
            .front => try std.testing.expectEqual(23, tile.height),
            .right, .top => try std.testing.expectEqual(42, tile.height),
            else => {},
        }
        const x = i % 2 * 80 + (80 - tile.width) / 2;
        const y = i / 2 * 60 + (60 - tile.height) / 2;
        for (0..tile.height) |row| {
            const start = ((y + row) * quad.width + x) * 4;
            const stride = 4 * tile.width;
            try std.testing.expectEqualSlices(u8, tile.rgba[row * stride ..][0..stride], quad.rgba[start..][0..stride]);
        }
    }
}

test "a missing STEP face counts once even in quad" {
    const bytes =
        \\ISO-10303-21;
        \\HEADER;ENDSEC;DATA;
        \\#1=CARTESIAN_POINT('',(0.,0.,0.));
        \\#2=AXIS2_PLACEMENT_3D('',#1,$,$);
        \\#3=SPHERICAL_SURFACE('',#2,2.);
        \\#4=ADVANCED_FACE('',(),#3,.T.);
        \\#5=CLOSED_SHELL('',(#4,#99));
        \\#6=MANIFOLD_SOLID_BREP('',#5);
        \\ENDSEC;END-ISO-10303-21;
    ;
    const raster = try renderView(std.testing.allocator, bytes, null, 80, 80, .quad);
    defer std.testing.allocator.free(raster.rgba);
    try std.testing.expectEqual(1, raster.skipped_faces);
}

test {
    _ = .{ dxf, gltf, iges, mesh, meshes, step, threemf, bbmodel, minecraft, vox, inspection, validate, measure, ring, revision, section, manipulate, Edit, Handles, pick, fbx, dae, usd, rhino };
}

test "format detection respects free-form binary STL header" {
    var bytes: [134]u8 = @splat(0);
    @memcpy(bytes[0..10], "VOX export");
    bytes[80] = 1;
    const format = sniff(&bytes) orelse return error.InvalidCad;
    try std.testing.expectEqualStrings("stl", format.name());
}
