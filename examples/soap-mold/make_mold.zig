//! Build a one-piece rounded soap mold as a faceted STEP solid (millimetres).
//!
//!     zig run examples/soap-mold/make_mold.zig -- blank|cavity|finished|replay PATH [--delay SECONDS]
const std = @import("std");
const Allocator = std.mem.Allocator;
const Vec = @Vector(3, f64);

/// Width, depth, corner radius, elevation: traversed from the base, up the
/// outside, across the rim, then down and into the cavity floor.
const Section = [4]f64;
const outside = [_]Section{ .{ 92, 64, 10, 0 }, .{ 96, 68, 12, 2 }, .{ 96, 68, 12, 28 } };
const cavity = [_]Section{ .{ 76, 48, 10, 28 }, .{ 72.5, 44.5, 8.25, 7 }, .{ 70.5, 42.5, 7.25, 5 } };
const rimmed = [_]Section{
    .{ 88, 60, 10, 0 },  .{ 90, 62, 11, 1 },  .{ 90, 62, 11, 22 },
    .{ 92, 64, 12, 24 }, .{ 96, 68, 14, 26 }, .{ 96, 68, 14, 28 },
};
const Stage = struct { name: []const u8, profile: []const Section };
const stages = [_]Stage{
    .{ .name = "blank", .profile = &outside },
    .{ .name = "cavity", .profile = &(outside ++ cavity) },
    .{ .name = "finished", .profile = &(rimmed ++ [_]Section{ .{ 78, 50, 11, 28 }, .{ 76, 48, 10, 27 } } ++ cavity[1..].*) },
};
const ring_len = 36;

const Mesh = struct { vertices: []const Vec, faces: []const [3]usize };

fn surface(a: Allocator, profile: []const Section) !Mesh {
    var vertices: std.ArrayList(Vec) = .empty;
    for (profile) |section| {
        const w, const d, const r, const z = section;
        for ([_][2]f64{ .{ 1, 1 }, .{ -1, 1 }, .{ -1, -1 }, .{ 1, -1 } }, 0..) |sign, quarter| for (0..9) |i| {
            const angle = (@as(f64, @floatFromInt(quarter)) + @as(f64, @floatFromInt(i)) / 8.0) * std.math.pi / 2.0;
            try vertices.append(a, .{ sign[0] * (w / 2 - r) + r * @cos(angle), sign[1] * (d / 2 - r) + r * @sin(angle), z });
        };
    }
    var faces: std.ArrayList([3]usize) = .empty;
    for (1..ring_len - 1) |i| try faces.append(a, .{ 0, i + 1, i });
    for (0..profile.len - 1) |ring| for (0..ring_len) |i| {
        const p = ring * ring_len + i;
        const q = ring * ring_len + (i + 1) % ring_len;
        try faces.append(a, .{ p, q, q + ring_len });
        try faces.append(a, .{ p, q + ring_len, p + ring_len });
    };
    const floor = (profile.len - 1) * ring_len;
    for (1..ring_len - 1) |i| try faces.append(a, .{ floor, floor + i, floor + i + 1 });
    return .{ .vertices = vertices.items, .faces = faces.items };
}

fn cross(a: Vec, b: Vec) Vec {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

fn dot(a: Vec, b: Vec) f64 {
    return @reduce(.Add, a * b);
}

fn unit(v: Vec) Vec {
    return v / @as(Vec, @splat(@sqrt(dot(v, v))));
}

/// The volume, once every edge is shared by two faces in opposite directions.
fn check(a: Allocator, mesh: Mesh) !f64 {
    var edges: std.array_hash_map.Auto([2]usize, void) = .empty;
    var volume: f64 = 0;
    for (mesh.faces) |f| {
        for (0..3) |i| if ((try edges.getOrPut(a, .{ f[i], f[(i + 1) % 3] })).found_existing) return error.RepeatedEdge;
        volume += dot(mesh.vertices[f[0]], cross(mesh.vertices[f[1]], mesh.vertices[f[2]])) / 6;
    }
    for (edges.keys()) |e| if (!edges.contains(.{ e[1], e[0] })) return error.OpenEdge;
    if (mesh.vertices.len + mesh.faces.len != edges.count() / 2 + 2) return error.NotASphere;
    if (volume <= 0) return error.InsideOut;
    return volume;
}

const Step = struct {
    a: Allocator,
    text: std.ArrayList(u8) = .empty,
    count: usize = 0,

    fn add(s: *Step, comptime fmt: []const u8, args: anytype) !usize {
        s.count += 1;
        try s.text.print(s.a, "#{d}=", .{s.count});
        try s.text.print(s.a, fmt, args);
        try s.text.appendSlice(s.a, ";\n");
        return s.count;
    }
};

fn step(a: Allocator, mesh: Mesh) ![]const u8 {
    var s: Step = .{ .a = a };
    try s.text.appendSlice(a,
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION(('Faceted one-piece soap mold'),'2;1');
        \\FILE_NAME('soap-mold.step','2025-01-01T00:00:00',(''),(''),'Cinnamon','Cinnamon','');
        \\FILE_SCHEMA(('AUTOMOTIVE_DESIGN'));
        \\ENDSEC;
        \\DATA;
        \\
    );
    const points = try a.alloc(usize, mesh.vertices.len);
    for (points, mesh.vertices) |*p, v| p.* = try s.add("CARTESIAN_POINT('',({d:.9},{d:.9},{d:.9}))", .{ v[0], v[1], v[2] });
    var faces: std.ArrayList(u8) = .empty;
    for (mesh.faces, 0..) |f, i| {
        const along = mesh.vertices[f[1]] - mesh.vertices[f[0]];
        const normal = cross(along, mesh.vertices[f[2]] - mesh.vertices[f[0]]);
        if (@sqrt(dot(normal, normal)) <= 1e-6) return error.DegenerateTriangle;
        const nv = unit(normal);
        const uv = unit(along);
        const n = try s.add("DIRECTION('',({d:.9},{d:.9},{d:.9}))", .{ nv[0], nv[1], nv[2] });
        const u = try s.add("DIRECTION('',({d:.9},{d:.9},{d:.9}))", .{ uv[0], uv[1], uv[2] });
        const axis = try s.add("AXIS2_PLACEMENT_3D('',#{d},#{d},#{d})", .{ points[f[0]], n, u });
        const plane = try s.add("PLANE('',#{d})", .{axis});
        const loop = try s.add("POLY_LOOP('',(#{d},#{d},#{d}))", .{ points[f[0]], points[f[1]], points[f[2]] });
        const bound = try s.add("FACE_OUTER_BOUND('',#{d},.T.)", .{loop});
        const face = try s.add("FACE_SURFACE('',(#{d}),#{d},.T.)", .{ bound, plane });
        try faces.print(a, "{s}#{d}", .{ if (i > 0) "," else "", face });
    }
    const shell = try s.add("CLOSED_SHELL('',({s}))", .{faces.items});
    const solid = try s.add("FACETED_BREP('Soap mold',#{d})", .{shell});
    const length = try s.add("(LENGTH_UNIT()NAMED_UNIT(*)SI_UNIT(.MILLI.,.METRE.))", .{});
    const angle = try s.add("(NAMED_UNIT(*)PLANE_ANGLE_UNIT()SI_UNIT($,.RADIAN.))", .{});
    const steradian = try s.add("(NAMED_UNIT(*)SI_UNIT($,.STERADIAN.)SOLID_ANGLE_UNIT())", .{});
    const context = try s.add("(GEOMETRIC_REPRESENTATION_CONTEXT(3)GLOBAL_UNIT_ASSIGNED_CONTEXT((#{d},#{d},#{d}))REPRESENTATION_CONTEXT('','3D'))", .{ length, angle, steradian });
    const shape = try s.add("FACETED_BREP_SHAPE_REPRESENTATION('Soap mold',(#{d}),#{d})", .{ solid, context });
    const application = try s.add("APPLICATION_CONTEXT('core data for automotive mechanical design processes')", .{});
    _ = try s.add("APPLICATION_PROTOCOL_DEFINITION('international standard','automotive_design',2000,#{d})", .{application});
    const product_context = try s.add("PRODUCT_CONTEXT('',#{d},'mechanical')", .{application});
    const product = try s.add("PRODUCT('soap-mold','Soap mold','',(#{d}))", .{product_context});
    const formation = try s.add("PRODUCT_DEFINITION_FORMATION('1','',#{d})", .{product});
    const design = try s.add("PRODUCT_DEFINITION_CONTEXT('part definition',#{d},'design')", .{application});
    const part = try s.add("PRODUCT_DEFINITION('design','',#{d},#{d})", .{ formation, design });
    const definition = try s.add("PRODUCT_DEFINITION_SHAPE('','',#{d})", .{part});
    _ = try s.add("SHAPE_DEFINITION_REPRESENTATION(#{d},#{d})", .{ definition, shape });
    const color = try s.add("COLOUR_RGB('Sea glass',0.28,0.69,0.64)", .{});
    const fill_color = try s.add("FILL_AREA_STYLE_COLOUR('',#{d})", .{color});
    const fill_area = try s.add("FILL_AREA_STYLE('',(#{d}))", .{fill_color});
    const surface_fill = try s.add("SURFACE_STYLE_FILL_AREA(#{d})", .{fill_area});
    const side = try s.add("SURFACE_SIDE_STYLE('',(#{d}))", .{surface_fill});
    const style = try s.add("SURFACE_STYLE_USAGE(.BOTH.,#{d})", .{side});
    const assignment = try s.add("PRESENTATION_STYLE_ASSIGNMENT((#{d}))", .{style});
    const styled = try s.add("STYLED_ITEM('',(#{d}),#{d})", .{ assignment, solid });
    _ = try s.add("MECHANICAL_DESIGN_GEOMETRIC_PRESENTATION_REPRESENTATION('',(#{d}),#{d})", .{ styled, context });
    try s.text.appendSlice(a, "ENDSEC;\nEND-ISO-10303-21;\n");
    return s.text.items;
}

fn usage() noreturn {
    std.debug.print("usage: make_mold blank|cavity|finished|replay PATH [--delay SECONDS]\n", .{});
    std.process.exit(2);
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    var delay: f64 = 2.5;
    var names: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--delay")) {
            i += 1;
            if (i == args.len) usage();
            delay = std.fmt.parseFloat(f64, args[i]) catch usage();
            if (!(delay >= 0 and delay < 1e6)) usage();
        } else try names.append(a, args[i]);
    }
    if (names.items.len != 2) usage();
    const replay = std.mem.eql(u8, names.items[0], "replay");
    var saved: usize = 0;
    for (stages) |stage| {
        if (!replay and !std.mem.eql(u8, stage.name, names.items[0])) continue;
        if (saved > 0) try io.sleep(.fromMilliseconds(@trunc(delay * 1000)), .awake);
        saved += 1;
        const mesh = try surface(a, stage.profile);
        const volume = try check(a, mesh);
        var file = try std.Io.Dir.cwd().createFileAtomic(io, names.items[1], .{ .replace = true });
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, try step(a, mesh));
        try file.replace(io);
        try std.Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(a, "{s}: {d} faces; closed, consistently oriented shell; {d:.1} cm³ of material\n", .{ stage.name, mesh.faces.len, volume / 1000 }));
    }
    if (saved == 0) usage();
}
