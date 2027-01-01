//! Offline evidence about the same tessellation shown by the terminal. Never
//! rewrite a design file, including when a preview destination aliases it.
const std = @import("std");
const cad = @import("tui").cad;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const files_mod = @import("../core/model_file.zig");
pub const usage =
    \\cin modeling tree|check|validate|ring PATH | build JOB NEW_DIR
    \\       cin modeling band INNER_DIAMETER WALL WIDTH NEW.step | verify PATH SPEC.json
    \\       cin modeling diff BEFORE AFTER [NEW.ppm] | dimensions PATH NEW.ppm
    \\       cin modeling section PATH x|y|z [AT] NEW.ppm | slice PATH x|y|z [AT]
    \\       cin modeling export PATH NEW.obj|NEW.stl|NEW.gltf|NEW.glb|NEW.usda [pose]
    \\       cin modeling inspect PATH [pose] | render PATH NEW.ppm [pose]
    \\         pose: [--select NAME] [--clip NAME --time SECONDS] [--texture RELATIVE_FILE]
    \\         pose edits: [--move X,Y,Z] [--rotate X,Y,Z] [--scale X,Y,Z] [--explode FACTOR]
    \\         render only: [--mode solid|wireframe|xray|uv|material] [--view iso|auto|front|right|top|quad]
;

const Action = enum { inspect, check, validate, ring, tree, diff, render, section, slice, dimensions, build, band, verify, @"export" };
const Flag = enum { select, clip, time, texture, mode, view, move, rotate, scale, explode };
const Command = struct {
    action: Action,
    paths: []const Str,
    pose: cad.Pose = .{},
    edit: cad.Edit = .{},
    options: cad.Options = .{ .view = .quad },
    axis: cad.section.Axis = .z,
    at: ?f64 = null,
};

fn number(text: Str) ?f64 {
    const n = std.fmt.parseFloat(f64, text) catch return null;
    return if (std.math.isFinite(n)) n else null;
}

fn parse(args: []const Str) ?Command {
    if (args.len < 2) return null;
    const action = std.meta.stringToEnum(Action, args[0]) orelse return null;
    const rest = args[1..];
    const count: usize = switch (action) {
        .inspect, .check, .validate, .ring, .tree => 1,
        .build, .verify, .@"export", .render, .dimensions => 2,
        .band => 4,
        .slice => if (rest.len == 3) 3 else 2,
        .diff => if (rest.len == 3) 3 else 2,
        .section => if (rest.len == 4) 4 else 3,
    };
    if (rest.len < count) return null;
    for (rest[0..count]) |arg| if (arg.len == 0 or std.mem.startsWith(u8, arg, "--")) return null;
    var cmd: Command = .{ .action = action, .paths = rest[0..count] };
    if (action == .section or action == .slice) {
        cmd.axis = std.meta.stringToEnum(cad.section.Axis, rest[1]) orelse return null;
        if (count == (if (action == .section) @as(usize, 4) else 3)) cmd.at = number(rest[2]) orelse return null;
    }
    if (action != .inspect and action != .render and action != .@"export") return if (rest.len == count) cmd else null;
    var seen: std.enums.EnumSet(Flag) = .empty;
    var i = count;
    while (i < rest.len) : (i += 2) {
        if (i + 1 == rest.len or !std.mem.startsWith(u8, rest[i], "--")) return null;
        const flag = std.meta.stringToEnum(Flag, rest[i][2..]) orelse return null;
        const value = rest[i + 1];
        if (seen.contains(flag) or value.len == 0 or std.mem.startsWith(u8, value, "--")) return null;
        seen.insert(flag);
        switch (flag) {
            .select => cmd.pose.select = value,
            .clip => cmd.pose.animation = value,
            .time => cmd.pose.seconds = number(value) orelse return null,
            .texture => {
                if (value.len > 4096 or value[0] == '/') return null;
                for (value) |c| if (c < 32 or c == 127 or c == ':' or c == '\\') return null;
                var parts = std.mem.splitScalar(u8, value, '/');
                while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return null;
                cmd.pose.texture = value;
            },
            inline .move, .rotate, .scale, .explode => |op| if (!cmd.edit.set(@field(cad.Edit.Kind, @tagName(op)), value)) return null,
            .mode => cmd.options.mode = std.meta.stringToEnum(@TypeOf(cmd.options.mode), value) orelse return null,
            .view => cmd.options.view = std.meta.stringToEnum(cad.View, value) orelse return null,
        }
    }
    if (action != .render and (seen.contains(.mode) or seen.contains(.view))) return null;
    if (seen.contains(.time) != seen.contains(.clip) or cmd.pose.seconds < 0) return null;
    return cmd;
}

pub fn run(gpa: Allocator, io: Io, out: *Io.Writer, err: *Io.Writer, args: []const Str) !u8 {
    const cmd = parse(args) orelse {
        try err.writeAll("usage: " ++ usage ++ "\n");
        try err.flush();
        return 2;
    };
    const status = execute(gpa, io, out, cmd) catch |e| {
        try err.print("modeling {s}: {t}\n", .{ args[0], e });
        try err.flush();
        return 1;
    };
    try out.writeByte('\n');
    try out.flush();
    return status;
}

const Summary = struct {
    format: Str,
    units: ?Str,
    skipped_faces: usize,
    textures: usize,
    mapped_triangles: usize,
    objects: usize,
    animations: usize,
    mesh: cad.inspection.Report,
};

fn inspect(gpa: Allocator, scene: *const cad.Scene) !Summary {
    const m = &scene.geometry;
    return .{
        .format = scene.format.name(),
        .units = scene.format.units(),
        .skipped_faces = m.skipped_faces,
        .textures = m.textures.items.len,
        .mapped_triangles = m.mappings.count(),
        .objects = m.catalog.nodes.items.len,
        .animations = m.catalog.clips.items.len,
        .mesh = try cad.inspection.inspect(gpa, m),
    };
}

fn execute(gpa: Allocator, io: Io, out: *Io.Writer, cmd: Command) !u8 {
    const args = cmd.paths;
    if (cmd.action == .band) {
        var dimensions: [3]f64 = undefined;
        for (&dimensions, args[0..3]) |*dim, s| dim.* = number(s) orelse return error.InvalidDimensions;
        try @import("modeling_ring.zig").build(gpa, io, out, dimensions[0], dimensions[1], dimensions[2], args[3]);
        return 0;
    }
    if (cmd.action == .build) {
        try @import("modeling_build.zig").build(gpa, io, out, args[0], args[1]);
        return 0;
    }
    var scene = files_mod.load(gpa, io, args[0], cmd.pose) catch |e| {
        // A saved thumbnail cannot honor geometry, pose or camera flags.
        if (e != error.UnsupportedCad or cmd.action != .render or cmd.pose.select != null or cmd.pose.animation != null or cmd.pose.texture != null or !cmd.edit.identity() or cmd.options.mode != .solid or cmd.options.view != .quad) return e;
        const bytes = try files_mod.read(gpa, io, args[0]);
        defer gpa.free(bytes);
        if (!cad.rhino.sniff(bytes)) return e;
        try image(gpa, io, out, args[1], try cad.rhino.preview(gpa, bytes));
        return 0;
    };
    defer files_mod.release(gpa, &scene);
    const m = &scene.geometry;
    try cmd.edit.apply(m);
    switch (cmd.action) {
        .build, .band => unreachable,
        .verify => return @import("modeling_requirements.zig").verify(gpa, io, out, &scene, args[1]),
        .@"export" => {
            try @import("modeling_export.zig").exportMesh(gpa, io, &scene, args[1]);
            try std.json.Stringify.value(.{ .triangles = m.triangles.items.len, .geometry_only = true }, .{}, out);
        },
        .slice => {
            const measurement = try cad.section.measure(gpa, m, cmd.axis, cmd.at);
            try std.json.Stringify.value(.{ .units = scene.format.units(), .section = measurement }, .{}, out);
        },
        .tree => try std.json.Stringify.value(.{ .nodes = m.catalog.nodes.items, .clips = m.catalog.clips.items }, .{}, out),
        .inspect, .check => {
            const report = try inspect(gpa, &scene);
            try std.json.Stringify.value(report, .{}, out);
            if (cmd.action == .check and report.mesh.volume == null) return 1;
        },
        .validate => {
            const report = try cad.validate(gpa, m);
            try std.json.Stringify.value(report, .{}, out);
            return if (report.passed) 0 else 1;
        },
        .ring => {
            if (m.skipped_faces != 0) return error.PartialPreview;
            const ring = try cad.ring.measure(gpa, m);
            try std.json.Stringify.value(.{ .units = scene.format.units(), .estimate = ring }, .{}, out);
        },
        .diff => {
            var other = try files_mod.load(gpa, io, args[1], .{});
            defer files_mod.release(gpa, &other);
            const before = try inspect(gpa, &scene);
            const after = try inspect(gpa, &other);
            var change = try cad.revision.compare(gpa, m, &other.geometry);
            defer change.geometry.deinit();
            if (args.len == 3) {
                const raster = try change.geometry.renderView(gpa, 960, 640, .quad);
                defer gpa.free(raster.rgba);
                try ppm(io, args[2], raster);
            }
            const same_units = before.units != null and after.units != null and std.mem.eql(u8, before.units.?, after.units.?);
            var delta: [3]f64 = undefined;
            for (&delta, before.mesh.extent, after.mesh.extent) |*d, a, b| d.* = b - a;
            try std.json.Stringify.value(.{
                .added = change.added,
                .removed = change.removed,
                .unchanged = change.unchanged,
                .same_geometry_fingerprint = std.mem.eql(u8, &before.mesh.fingerprint, &after.mesh.fingerprint),
                .same_known_units = same_units,
                .extent_delta = if (same_units) @as(?[3]f64, delta) else null,
                .before = before,
                .after = after,
            }, .{}, out);
        },
        .render => try image(gpa, io, out, args[1], try m.renderOptions(gpa, 960, 640, cmd.options)),
        .dimensions => try image(gpa, io, out, args[1], try cad.section.dimensions(gpa, m, 960, 640)),
        .section => try image(gpa, io, out, args[args.len - 1], try cad.section.render(gpa, m, cmd.axis, cmd.at, 960, 640)),
    }
    return 0;
}

fn image(gpa: Allocator, io: Io, out: *Io.Writer, path: Str, raster: cad.Raster) !void {
    defer gpa.free(raster.rgba);
    try ppm(io, path, raster);
    try std.json.Stringify.value(.{ .width = raster.width, .height = raster.height, .skipped_faces = raster.skipped_faces }, .{}, out);
}

test "modeling trailing flags and optional section coordinate" {
    const expect = std.testing.expect;
    const cmd = parse(&.{ "render", "a", "b", "--time", "0.5", "--mode", "uv", "--clip", "walk", "--view", "iso", "--select", "arm", "--texture", "near/a.png" }).?;
    try expect(cmd.options.view == .iso and cmd.options.mode == .uv and cmd.pose.seconds == 0.5);
    try expect(parse(&.{ "section", "a", "x", "-1.5", "b" }).?.at == -1.5);
    try expect(parse(&.{ "section", "a", "z", "b" }).?.at == null);
    try expect(parse(&.{ "section", "a", "y", "inf", "b" }) == null);
    try expect(parse(&.{ "inspect", "a", "--view", "iso" }) == null);
    try expect(parse(&.{ "inspect", "a", "--texture", "near/../secret" }) == null);
    try expect(parse(&.{ "inspect", "a", "--clip", "x", "--time", "nan" }) == null);
    try expect(parse(&.{ "inspect", "a", "--time", "0" }) == null);
    try expect(parse(&.{ "render", "a", "b", "--mode", "uv", "--mode", "solid" }) == null);
    try expect(parse(&.{ "render", "a", "--view", "iso" }) == null);
}

fn ppm(io: Io, path: Str, raster: cad.Raster) !void {
    const file = try Io.Dir.cwd().createFile(io, path, .{ .exclusive = true });
    defer file.close(io);
    var buf: [16384]u8 = undefined;
    var writer = file.writerStreaming(io, &buf);
    const w = &writer.interface;
    try w.print("P6\n{d} {d}\n255\n", .{ raster.width, raster.height });
    for (0..raster.width * raster.height) |i| {
        const rgba = raster.rgba[4 * i ..][0..4];
        const alpha: u32 = rgba[3];
        for (rgba[0..3], [_]u32{ 18, 24, 32 }) |channel, bg| {
            try w.writeByte(@intCast((channel * alpha + bg * (255 - alpha) + 127) / 255));
        }
    }
    try w.flush();
}
