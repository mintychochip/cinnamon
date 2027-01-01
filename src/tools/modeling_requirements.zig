//! Compare explicit requirements with the loaded preview, without inferring
//! physical units for unlabelled formats or converting between units.
const std = @import("std");
const cad = @import("tui").cad;
const Value = std.json.Value;
const Str = []const u8;
const Vec = [3]f64;
const axes = .{ "x", "y", "z" };
const ring_fields = @typeInfo(cad.ring.Report).@"struct".field_names;
const invalid = error.InvalidRequirements;

const Spec = struct {
    units: ?Str = null,
    tolerance: f64 = 0,
    extent: ?Vec = null,
    bounds: ?[2]Vec = null,
    ring: ?[ring_fields.len]?f64 = null,
    closed: ?bool = null,
};

fn number(value: Value) !f64 {
    const n: f64 = switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => return invalid,
    };
    if (!std.math.isFinite(n)) return invalid;
    return n;
}

fn vector(value: Value) !Vec {
    if (value != .array or value.array.items.len != 3) return invalid;
    var v: Vec = undefined;
    for (&v, value.array.items) |*c, item| c.* = try number(item);
    return v;
}

fn parse(a: std.mem.Allocator, bytes: Str) !Spec {
    // Use Value to distinguish actual JSON numbers from numeric strings.
    const root = try std.json.parseFromSliceLeaky(Value, a, bytes, .{});
    if (root != .object) return invalid;
    const obj = root.object;
    for (obj.keys()) |key| if (std.meta.stringToEnum(std.meta.FieldEnum(Spec), key) == null) return invalid;
    if (obj.count() == 0 or (obj.count() == 1 and obj.contains("tolerance"))) return invalid;
    var spec: Spec = .{};
    if (obj.get("units")) |v| {
        if (v != .string or std.mem.trim(u8, v.string, " \t\r\n").len == 0) return invalid;
        spec.units = v.string;
    }
    if (obj.get("tolerance")) |v| {
        spec.tolerance = try number(v);
        if (spec.tolerance < 0) return invalid;
    }
    if (obj.get("extent")) |v| {
        const extent = try vector(v);
        for (extent) |c| if (c < 0) return invalid;
        spec.extent = extent;
    }
    if (obj.get("bounds")) |v| {
        if (v != .array or v.array.items.len != 2) return invalid;
        const lo = try vector(v.array.items[0]);
        const hi = try vector(v.array.items[1]);
        for (lo, hi) |min, max| if (min > max) return invalid;
        spec.bounds = .{ lo, hi };
    }
    if (obj.get("ring")) |v| {
        if (v != .object or v.object.count() == 0) return invalid;
        var dimensions: [ring_fields.len]?f64 = @splat(null);
        var count: usize = 0;
        inline for (ring_fields, 0..) |field, i| {
            if (v.object.get(field)) |item| {
                const n = try number(item);
                if (n <= 0) return invalid;
                dimensions[i] = n;
                count += 1;
            }
        }
        if (count != v.object.count()) return invalid;
        spec.ring = dimensions;
    }
    if (obj.get("closed")) |v| spec.closed = if (v == .bool) v.bool else return invalid;
    return spec;
}

const Check = struct {
    field: Str,
    expected: Value,
    actual: Value,
    passed: bool,
};

const Checks = struct {
    items: [2 + 3 + 6 + ring_fields.len]Check = undefined,
    len: usize = 0,
    tolerance: f64,
    passed: bool,

    fn add(self: *Checks, field: Str, expected: Value, actual: Value, passed: bool) void {
        self.items[self.len] = .{ .field = field, .expected = expected, .actual = actual, .passed = passed };
        self.len += 1;
        self.passed = self.passed and passed;
    }

    fn dimension(self: *Checks, field: Str, expected: f64, actual: ?f64) void {
        const known = actual != null and std.math.isFinite(actual.?);
        self.add(field, .{ .float = expected }, if (known) .{ .float = actual.? } else .null, known and @abs(expected - actual.?) <= self.tolerance);
    }
};

pub fn verify(gpa: std.mem.Allocator, io: std.Io, out: *std.Io.Writer, scene: *const cad.Scene, spec_path: Str) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, spec_path, a, .limited(64 * 1024));
    const spec = try parse(a, bytes);
    const m = &scene.geometry;
    const report = try cad.inspection.inspect(gpa, m);
    const units = scene.format.units();
    var checks: Checks = .{ .tolerance = spec.tolerance, .passed = m.skipped_faces == 0 };
    if (spec.units) |expected| {
        checks.add("units", .{ .string = expected }, if (units) |u| .{ .string = u } else .null, units != null and std.mem.eql(u8, units.?, expected));
    }
    if (spec.extent) |v| {
        inline for (axes, 0..) |axis, i| checks.dimension("extent." ++ axis, v[i], report.extent[i]);
    }
    if (spec.bounds) |bounds| {
        inline for (.{ "min", "max" }, 0..) |side, j| {
            inline for (axes, 0..) |axis, i| checks.dimension("bounds." ++ side ++ "." ++ axis, bounds[j][i], report.bounds[j][i]);
        }
    }
    if (spec.ring) |dimensions| {
        const ring: ?cad.ring.Report = cad.ring.measure(gpa, m) catch |err| switch (err) {
            error.UnsupportedCad => null,
            else => return err,
        };
        inline for (ring_fields, 0..) |field, i| {
            if (dimensions[i]) |n| checks.dimension("ring." ++ field, n, if (ring) |r| @field(r, field) else null);
        }
    }
    if (spec.closed) |expected| {
        const closed = report.volume != null;
        checks.add("closed", .{ .bool = expected }, .{ .bool = closed }, expected == closed);
    }
    try std.json.Stringify.value(.{
        .passed = checks.passed,
        .tolerance = spec.tolerance,
        .units = units,
        .skipped_faces = m.skipped_faces,
        .checks = checks.items[0..checks.len],
        .limitations = [_]Str{
            "Preview tessellation only; skipped faces fail verification. Bounds include referenced lines. No unit conversion.",
            "Closed means the mesh inspection volume check passed, not proof of a solid or absence of self-intersections.",
            "Ring estimates require a straight Z-aligned circular band. Null measurements are unavailable and fail their checks.",
        },
    }, .{}, out);
    return if (checks.passed) 0 else 1;
}

test "modeling requirements reject malformed or vacuous checks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]Str{
        "{}",                       "{\"tolerance\":1}",               "{\"units\":\"\"}",                   "{\"closed\":null}",        "{\"units\":\"m\",\"extra\":0}",
        "{\"ring\":{}}",            "{\"ring\":{\"radius\":3}}",       "{\"ring\":{\"axial_width\":-1}}",    "{\"extent\":[0,1e999,0]}", "{\"extent\":[0,-1,0]}",
        "{\"extent\":[0,\"1\",0]}", "{\"bounds\":[[0,0,0],[-1,0,0]]}", "{\"closed\":true,\"tolerance\":-1}",
    }) |bad| try std.testing.expectError(invalid, parse(arena.allocator(), bad));
}

test "modeling requirements check signed bounds, tolerance, units and unavailable ring" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = ".zig-cache/tmp/" ++ tmp.sub_path ++ "/spec.json";
    var scene: cad.Scene = .{ .source = "", .format = .step, .geometry = .init(t.allocator) };
    defer scene.deinit();
    const m = &scene.geometry;
    try m.line(.{ try m.point(.{ -1, 0, 0 }), try m.point(.{ 2, 1, 0 }) }, null);
    var buf: [4096]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "spec.json", .data =
        \\{"units":"mm","tolerance":0.25,"extent":[3.25,1,0],"bounds":[[-1,0,0],[2,1,0]],"closed":false}
    });
    try t.expectEqual(0, try verify(t.allocator, t.io, &out, &scene, path));
    try t.expect(std.mem.endsWith(u8, out.buffered(), "}"));
    out = .fixed(&buf);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "spec.json", .data =
        \\{"units":"m","ring":{"inner_diameter":2},"closed":true}
    });
    try t.expectEqual(1, try verify(t.allocator, t.io, &out, &scene, path));
    const result = try std.json.parseFromSlice(Value, t.allocator, out.buffered(), .{});
    defer result.deinit();
    const checks = result.value.object.get("checks").?.array.items;
    try t.expectEqual(3, checks.len);
    for (checks) |check| try t.expect(!check.object.get("passed").?.bool);
    try t.expect(checks[1].object.get("actual").? == .null);
}
