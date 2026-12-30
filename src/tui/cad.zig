//! CAD and 3D model files as pictures: STEP, IGES, STL, OBJ, PLY, OFF,
//! AMF, 3MF, glTF and DXF, read with the standard library alone.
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

pub const Error = mesh.Error;
pub const Raster = mesh.Raster;
/// Where a glTF finds the buffers it keeps in files beside it.
pub const Files = gltf.Files;

/// Models run larger than photos, and parse in a single pass.
pub const max_bytes = 64 << 20;

const Format = union(enum) { step, gltf, threemf, dxf, iges, mesh: meshes.Kind };

fn sniff(bytes: []const u8) ?Format {
    if (step.sniff(bytes)) return .step;
    if (gltf.sniff(bytes)) return .gltf;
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
    if (bytes.len > max_bytes) return error.CadTooLarge;
    var m: mesh.Mesh = .init(gpa);
    defer m.deinit();
    switch (sniff(bytes) orelse return error.UnsupportedCad) {
        .step => try step.parse(&m, bytes),
        .gltf => try gltf.parse(&m, bytes, files),
        .threemf => try threemf.parse(&m, bytes),
        .dxf => try dxf.parse(&m, bytes),
        .iges => try iges.parse(&m, bytes),
        .mesh => |kind| try meshes.parse(&m, bytes, kind),
    }
    return m.render(gpa, max_width, max_height);
}

test {
    _ = .{ dxf, gltf, iges, mesh, meshes, step, threemf };
}
