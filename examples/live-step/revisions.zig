//! Replace one STEP file with successive drafts of a small model. No CAD dependencies.
//!
//!     zig run examples/live-step/revisions.zig -- bracket|enclosure|knob PATH [--delay SECONDS]
const std = @import("std");
const Allocator = std.mem.Allocator;

const Body = struct { points: []const [2]f64, z: f64, h: f64 };
const Draft = struct { label: []const u8, bodies: []const Body };

fn box(comptime x: f64, comptime y: f64, comptime z: f64, comptime w: f64, comptime d: f64, comptime h: f64) Body {
    return .{ .points = &.{ .{ x, y }, .{ x + w, y }, .{ x + w, y + d }, .{ x, y + d } }, .z = z, .h = h };
}

fn cylinder(a: Allocator, x: f64, y: f64, z: f64, radius: f64, h: f64) !Body {
    const points = try a.alloc([2]f64, 24);
    for (points, 0..) |*p, i| {
        const angle = @as(f64, @floatFromInt(i)) * std.math.pi / 12.0;
        p.* = .{ x + radius * @cos(angle), y + radius * @sin(angle) };
    }
    return .{ .points = points, .z = z, .h = h };
}

fn drafts(a: Allocator, model: []const u8) !?[]const Draft {
    const plate = box(0, 0, 0, 60, 38, 6);
    const upright = box(0, 0, 6, 60, 6, 28);
    const shell = [_]Body{
        box(0, 0, 0, 58, 44, 4), box(0, 0, 4, 58, 3, 16),  box(0, 41, 4, 58, 3, 16),
        box(0, 3, 4, 3, 38, 16), box(55, 3, 4, 3, 38, 16),
    };
    if (std.mem.eql(u8, model, "bracket")) return try a.dupe(Draft, &.{
        .{ .label = "Blank", .bodies = try a.dupe(Body, &.{plate}) },
        .{ .label = "Upright", .bodies = try a.dupe(Body, &.{ plate, upright }) },
        .{ .label = "Stiffened", .bodies = try a.dupe(Body, &.{ plate, upright, box(4, 6, 6, 5, 22, 14), box(51, 6, 6, 5, 22, 14) }) },
    });
    if (std.mem.eql(u8, model, "enclosure")) return try a.dupe(Draft, &.{
        .{ .label = "Floor", .bodies = try a.dupe(Body, shell[0..1]) },
        .{ .label = "Open shell", .bodies = try a.dupe(Body, &shell) },
        .{ .label = "Lid fitted", .bodies = try a.dupe(Body, &(shell ++ [_]Body{box(-2, -2, 20, 62, 48, 3)})) },
    });
    if (std.mem.eql(u8, model, "knob")) {
        const flange = try cylinder(a, 0, 0, 0, 21, 4);
        const stem = try cylinder(a, 0, 0, 4, 13, 13);
        return try a.dupe(Draft, &.{
            .{ .label = "Hub", .bodies = try a.dupe(Body, &.{try cylinder(a, 0, 0, 0, 13, 11)}) },
            .{ .label = "Flange", .bodies = try a.dupe(Body, &.{ flange, stem }) },
            .{ .label = "Grip added", .bodies = try a.dupe(Body, &.{ flange, stem, box(-17, -5, 17, 34, 10, 6) }) },
        });
    }
    return null;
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

    fn refs(s: *Step, ids: []const usize) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (ids, 0..) |id, i| try out.print(s.a, "{s}#{d}", .{ if (i > 0) "," else "", id });
        return out.items;
    }
};

/// Write each extrusion as a faceted BREP shell; millimetre coordinates.
fn step(a: Allocator, bodies: []const Body) ![]const u8 {
    var s: Step = .{ .a = a };
    try s.text.appendSlice(a,
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION(('Cinnamon live STEP demo'),'2;1');
        \\FILE_NAME('demo.step','2025-01-01T00:00:00',(''),(''),'Cinnamon','Cinnamon','');
        \\FILE_SCHEMA(('AUTOMOTIVE_DESIGN'));
        \\ENDSEC;
        \\DATA;
        \\
    );
    var solids: std.ArrayList(usize) = .empty;
    for (bodies) |body| {
        const n = body.points.len;
        const rings = [2][]usize{ try a.alloc(usize, n), try a.alloc(usize, n) };
        for (rings, [_]f64{ body.z, body.z + body.h }) |ring, z| for (ring, body.points) |*id, p| {
            id.* = try s.add("CARTESIAN_POINT('',({d:.6},{d:.6},{d:.6}))", .{ p[0], p[1], z });
        };
        const bottom, const top = rings;
        const flipped = try a.dupe(usize, bottom);
        std.mem.reverse(usize, flipped);
        var polygons: std.ArrayList([]const usize) = .empty;
        try polygons.appendSlice(a, &.{ flipped, top });
        for (0..n) |i| {
            const j = (i + 1) % n;
            try polygons.append(a, try a.dupe(usize, &.{ bottom[i], bottom[j], top[j], top[i] }));
        }
        var faces: std.ArrayList(usize) = .empty;
        for (polygons.items) |points| {
            const loop = try s.add("POLY_LOOP('',({s}))", .{try s.refs(points)});
            const bound = try s.add("FACE_OUTER_BOUND('',#{d},.T.)", .{loop});
            try faces.append(a, try s.add("FACE('',(#{d}))", .{bound}));
        }
        const shell = try s.add("CLOSED_SHELL('',({s}))", .{try s.refs(faces.items)});
        try solids.append(a, try s.add("FACETED_BREP('',#{d})", .{shell}));
    }
    const context = try s.add("(GEOMETRIC_REPRESENTATION_CONTEXT(3) REPRESENTATION_CONTEXT('',''))", .{});
    _ = try s.add("FACETED_BREP_SHAPE_REPRESENTATION('',({s}),#{d})", .{ try s.refs(solids.items), context });
    try s.text.appendSlice(a, "ENDSEC;\nEND-ISO-10303-21;\n");
    return s.text.items;
}

fn usage() noreturn {
    std.debug.print("usage: revisions bracket|enclosure|knob PATH [--delay SECONDS]\n", .{});
    std.process.exit(2);
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    var delay: f64 = 1.5;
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
    const path = names.items[1];
    for (try drafts(a, names.items[0]) orelse usage(), 0..) |draft, n| {
        if (n > 0) try io.sleep(.fromMilliseconds(@trunc(delay * 1000)), .awake);
        var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, try step(a, draft.bodies));
        try file.replace(io);
        try std.Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(a, "{s}: {s}\n", .{ path, draft.label }));
    }
}
