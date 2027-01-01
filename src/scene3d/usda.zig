//! One static polygon mesh in a self-contained USDA layer. Arena-owned decode.
const std = @import("std");
const mesh = @import("mesh.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Str = []const u8;

fn vectors(w: *Writer, values: anytype) !void {
    try w.writeByte('[');
    for (values, 0..) |v, i| {
        if (i != 0) try w.writeAll(", ");
        try w.writeByte('(');
        for (v, 0..) |x, j| {
            const f: f32 = @floatCast(x);
            if (!std.math.isFinite(f)) return error.NumberOutOfRange;
            if (j != 0) try w.writeAll(", ");
            try w.print("{d}", .{f});
        }
        try w.writeByte(')');
    }
    try w.writeByte(']');
}

pub fn encode(a: Allocator, m: mesh.Mesh) ![]const u8 {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    _ = try mesh.validate(scratch.allocator(), m);
    if (m.faces.len == 0) return error.EmptyMesh;
    var out = Writer.Allocating.init(a);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll(
        \\#usda 1.0
        \\(
        \\    defaultPrim = "Geometry"
        \\    metersPerUnit = 1
        \\    upAxis = "Z"
        \\)
        \\def Mesh "Geometry"
        \\{
        \\    uniform token orientation = "rightHanded"
        \\    uniform token subdivisionScheme = "none"
        \\    point3f[] points =
    );
    try w.writeByte(' ');
    try vectors(w, m.vertices);
    try w.writeAll("\n    int[] faceVertexCounts = [");
    for (m.faces, 0..) |face, i| {
        if (i != 0) try w.writeAll(", ");
        try w.print("{d}", .{face.len});
    }
    try w.writeAll("]\n    int[] faceVertexIndices = [");
    for (m.faces, 0..) |face, i| for (face, 0..) |id, j| {
        if (i != 0 or j != 0) try w.writeAll(", ");
        try w.print("{d}", .{id});
    };
    try w.writeAll("]\n");
    if (m.uvs) |uv| {
        try w.writeAll("    texCoord2f[] primvars:st = ");
        try vectors(w, uv);
        try w.writeAll(" (\n        interpolation = \"faceVarying\"\n    )\n");
    }
    try w.writeAll("}\n");
    return out.toOwnedSlice();
}

fn eq(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}

const Parser = struct {
    a: Allocator,
    rest: Str,
    token: Str = "",
    points: ?[]mesh.Vec = null,
    counts: ?[]u32 = null,
    indices: ?[]u32 = null,
    uv: ?[]mesh.UV = null,
    left: ?bool = null,
    scheme: bool = false,

    fn advance(p: *Parser) !void {
        while (true) {
            p.rest = std.mem.trimStart(u8, p.rest, " \t\r\n");
            if (p.rest.len == 0 or p.rest[0] != '#') break;
            p.rest = p.rest[std.mem.indexOfScalar(u8, p.rest, '\n') orelse p.rest.len ..];
        }
        const s = p.rest;
        if (s.len == 0) {
            p.token = "";
            return;
        }
        var n: usize = 1;
        if (s[0] == '"') {
            while (n < s.len and s[n] != '"') : (n += 1) {
                if (s[n] == '\n') return error.InvalidString;
                if (s[n] == '\\') n += 1;
            }
            if (n >= s.len) return error.InvalidString;
            n += 1;
        } else {
            n = @max(1, std.mem.indexOfAny(u8, s, " \t\r\n#\"(){}[]=,;") orelse s.len);
        }
        p.token = s[0..n];
        p.rest = s[n..];
    }

    fn take(p: *Parser) !Str {
        const t = p.token;
        if (t.len == 0) return error.TruncatedUsda;
        try p.advance();
        return t;
    }

    fn eat(p: *Parser, t: Str) !bool {
        if (!eq(p.token, t)) return false;
        try p.advance();
        return true;
    }

    fn expect(p: *Parser, t: Str) !void {
        if (!try p.eat(t)) return error.InvalidUsda;
    }

    fn string(p: *Parser) !Str {
        const t = try p.take();
        if (t[0] != '"') return error.InvalidString;
        return t[1 .. t.len - 1];
    }

    fn number(p: *Parser) !f64 {
        const t = try p.take();
        if (std.mem.indexOfNone(u8, t, "0123456789+-.eE") != null) return error.InvalidNumber;
        const v = try std.fmt.parseFloat(f32, t);
        if (!std.math.isFinite(v)) return error.InvalidNumber;
        return v;
    }

    fn array(p: *Parser, comptime T: type, limit: usize) ![]T {
        var items: std.ArrayList(T) = .empty;
        try p.expect("[");
        while (!try p.eat("]")) {
            if (items.items.len >= limit) return error.MeshTooLarge;
            var v: T = undefined;
            if (T == u32) {
                const t = try p.take();
                if (std.mem.indexOfNone(u8, t, "0123456789") != null) return error.InvalidIndex;
                v = try std.fmt.parseInt(u32, t, 10);
            } else {
                try p.expect("(");
                for (&v, 0..) |*x, i| {
                    if (i != 0) try p.expect(",");
                    x.* = try p.number();
                }
                try p.expect(")");
            }
            try items.append(p.a, v);
            if (!try p.eat(",")) {
                try p.expect("]");
                break;
            }
        }
        return items.items;
    }

    fn layer(p: *Parser) !void {
        if (!try p.eat("(")) return;
        while (!try p.eat(")")) {
            const name = try p.take();
            try p.expect("=");
            if (eq(name, "doc") or eq(name, "defaultPrim")) {
                _ = try p.string();
            } else if (eq(name, "metersPerUnit")) {
                if (try p.number() != 1) return error.UnsupportedUnits;
            } else if (eq(name, "upAxis")) {
                if (!eq(try p.string(), "Z")) return error.UnsupportedAxis;
            } else return error.UnsupportedLayer;
            _ = try p.eat(";");
        }
    }

    fn primMetadata(p: *Parser) !void {
        if (!try p.eat("(")) return;
        while (!try p.eat(")")) {
            if (try p.eat("active")) {
                try p.expect("=");
                try p.expect("true");
            } else if (try p.eat("customData")) {
                // The generated root marker is the only accepted dictionary.
                for ([_]Str{ "=", "{", "dictionary", "Blender", "=", "{", "bool", "generated", "=", "1", "}", "}" }) |t| try p.expect(t);
            } else return error.UnsupportedPrimMetadata;
            _ = try p.eat(";");
        }
    }

    fn property(p: *Parser, is_mesh: bool) !void {
        if (try p.eat("custom")) {
            try p.expect("string");
            if (!try p.eat("userProperties:blender:object_name")) try p.expect("userProperties:blender:data_name");
            try p.expect("=");
            _ = try p.string();
            return;
        }
        _ = try p.eat("uniform");
        const ty = try p.take();
        const list = try p.eat("[");
        if (list) try p.expect("]");
        const name = try p.take();
        if (std.mem.startsWith(u8, name, "xformOp")) return error.UnsupportedTransform;
        if (std.mem.endsWith(u8, name, ".timeSamples")) return error.UnsupportedAnimation;
        if (!is_mesh) return error.UnsupportedProperty;
        try p.expect("=");
        if (!list and eq(ty, "token")) {
            const value = try p.string();
            if (eq(name, "orientation") and p.left == null) {
                p.left = if (eq(value, "leftHanded")) true else if (eq(value, "rightHanded")) false else return error.InvalidOrientation;
            } else if (eq(name, "subdivisionScheme") and !p.scheme) {
                if (!eq(value, "none")) return error.UnsupportedSubdivision;
                p.scheme = true;
            } else return error.UnsupportedProperty;
            return;
        }
        if (!list) return error.UnsupportedProperty;
        if (eq(ty, "point3f") and eq(name, "points") and p.points == null) {
            p.points = try p.array(mesh.Vec, 4_000_000);
        } else if (eq(ty, "int") and eq(name, "faceVertexCounts") and p.counts == null) {
            p.counts = try p.array(u32, 4_000_000);
        } else if (eq(ty, "int") and eq(name, "faceVertexIndices") and p.indices == null) {
            p.indices = try p.array(u32, 16_000_000);
        } else if (eq(ty, "texCoord2f") and eq(name, "primvars:st") and p.uv == null) {
            p.uv = try p.array(mesh.UV, 16_000_000);
            try p.faceVarying();
        } else if (eq(ty, "normal3f") and eq(name, "normals")) {
            _ = try p.array(mesh.Vec, 16_000_000);
            try p.faceVarying();
        } else if (eq(ty, "float3") and eq(name, "extent")) {
            if ((try p.array(mesh.Vec, 2)).len != 2) return error.InvalidExtent;
        } else return error.UnsupportedProperty;
    }

    fn faceVarying(p: *Parser) !void {
        for ([_]Str{ "(", "interpolation", "=", "\"faceVarying\"", ")" }) |t| try p.expect(t);
    }

    fn prim(p: *Parser, depth: usize) !void {
        if (depth > 32) return error.TooDeep;
        try p.expect("def");
        const is_mesh = try p.eat("Mesh");
        if (!is_mesh) try p.expect("Xform");
        if ((try p.string()).len == 0) return error.InvalidName;
        try p.primMetadata();
        try p.expect("{");
        var child = false;
        while (!try p.eat("}")) {
            if (eq(p.token, "def")) {
                if (child or is_mesh) return error.UnsupportedHierarchy;
                try p.prim(depth + 1);
                child = true;
            } else {
                try p.property(is_mesh);
                _ = try p.eat(";");
            }
        }
        if (!is_mesh and !child) return error.EmptyMesh;
    }
};

pub fn decode(a: Allocator, bytes: Str) !mesh.Mesh {
    const end = std.mem.indexOfScalar(u8, bytes, '\n') orelse return error.InvalidHeader;
    if (!eq(std.mem.trimEnd(u8, bytes[0..end], " \t\r"), "#usda 1.0")) return error.InvalidHeader;
    var p: Parser = .{ .a = a, .rest = bytes[end + 1 ..] };
    try p.advance();
    try p.layer();
    try p.prim(0);
    if (p.token.len != 0) return error.UnsupportedHierarchy;
    const points = p.points orelse return error.MissingPoints;
    const counts = p.counts orelse return error.MissingFaces;
    const indices = p.indices orelse return error.MissingIndices;
    if (counts.len == 0) return error.EmptyMesh;
    if (p.uv) |uv| if (uv.len != indices.len) return error.InvalidUV;
    const faces = try a.alloc(mesh.Face, counts.len);
    var start: usize = 0;
    for (counts, faces) |count, *face| {
        if (count < 3 or count > indices.len - start) return error.InvalidFace;
        const end_index = start + count;
        if (p.left orelse false) {
            std.mem.reverse(u32, indices[start..end_index]);
            if (p.uv) |uv| std.mem.reverse(mesh.UV, uv[start..end_index]);
        }
        face.* = indices[start..end_index];
        start = end_index;
    }
    if (start != indices.len) return error.InvalidFace;
    return mesh.validate(a, .{ .vertices = points, .faces = faces, .uvs = p.uv });
}

const sample =
    \\#usda 1.0
    \\def Mesh "Tile" {
    \\    point3f[] points = [(0,0,0),(2,0,0),(2,1,0),(0,1,0),(1,-1,1)]
    \\    int[] faceVertexCounts = [4,3]
    \\    int[] faceVertexIndices = [3,2,1,0,4,0,1]
;

test "left-handed faces and seams convert together and round trip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const input = try decode(a, sample ++
        \\
        \\    uniform token orientation = "leftHanded"
        \\    texCoord2f[] primvars:st = [(0,1),(1,1),(1,0),(0,0),(.5,-1),(1,0),(0,0)] (interpolation = "faceVarying")
        \\}
    );
    const bytes = try encode(std.testing.allocator, input);
    defer std.testing.allocator.free(bytes);
    const result = try decode(a, bytes);
    try std.testing.expectEqualSlices(mesh.Vec, input.vertices, result.vertices);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3 }, result.faces[0]);
    try std.testing.expectEqualSlices(u32, &.{ 1, 0, 4 }, result.faces[1]);
    try std.testing.expectEqual(mesh.UV{ 0.5, -1 }, result.uvs.?[6]);
    try std.testing.expectEqual(mesh.UV{ 0, 0 }, result.uvs.?[0]);
    try std.testing.expect((try decode(a, sample ++ "\n}")).uvs == null);
}

test "reject unsupported scene operations and malformed geometry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.UnsupportedTransform, decode(a, sample ++ "\n double3 xformOp:translate = (1,2,3) }"));
    try std.testing.expectError(error.UnsupportedAnimation, decode(a, sample ++ "\n point3f[] points.timeSamples = {} }"));
    try std.testing.expectError(error.UnsupportedHierarchy, decode(a, sample ++ "\n}\ndef Mesh \"Another\" {}"));
    try std.testing.expectError(error.InvalidUV, decode(a, sample ++ "\n texCoord2f[] primvars:st = [] (interpolation = \"faceVarying\") }"));
    try std.testing.expectError(error.InvalidFace, decode(a, "#usda 1.0\ndef Mesh \"Bad\" { point3f[] points = [] int[] faceVertexCounts = [4294967295] int[] faceVertexIndices = [0] }"));
    try std.testing.expectError(error.InvalidFace, decode(a, "#usda 1.0\ndef Mesh \"Bad\" { point3f[] points = [(0,0,0)] int[] faceVertexCounts = [3] int[] faceVertexIndices = [0,1,2] }"));
    try std.testing.expectError(error.UnsupportedTransform, decode(a, "#usda 1.0\ndef Xform \"Parent\" { uniform token[] xformOpOrder = [] }"));
    try std.testing.expectError(error.TruncatedUsda, decode(a, sample));
}
