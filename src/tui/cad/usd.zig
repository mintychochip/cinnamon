//! Static USDA and binary crate polygon cages, standalone or in stored USDZ packages.
//! Only single package-local references, not general USD composition.
const usdz = @import("usdz.zig");
const std = @import("std");
const meshes = @import("meshes.zig");
const mesh = @import("mesh.zig");
const Error = mesh.Error;
const Transform = meshes.Transform;
const Text = []const u8;

fn eq(a: Text, b: Text) bool {
    return std.mem.eql(u8, a, b);
}

pub fn sniff(bytes: Text) bool {
    return ascii(bytes) or (bytes.len >= 24 and std.mem.startsWith(u8, bytes, "PXR-USDC")) or usdz.sniff(bytes);
}

fn ascii(bytes: Text) bool {
    const text = std.mem.trimStart(u8, std.mem.cutPrefix(u8, bytes, "\xef\xbb\xbf") orelse bytes, " \t\r\n");
    return std.mem.startsWith(u8, text, "#usda") and text.len > 5 and std.ascii.isWhitespace(text[5]);
}

// Tokens borrow the input. Keep strings, paths and asset names opaque so
// braces or a fake prim in a documentation string cannot introduce geometry.
const Lexer = struct {
    rest: Text,

    fn next(l: *Lexer) Error!Text {
        while (true) {
            const s = std.mem.trimStart(u8, l.rest, " \t\r\n,;");
            if (s.len == 0) return "";
            if (s[0] == '#' or std.mem.startsWith(u8, s, "//")) {
                l.rest = s[std.mem.findAny(u8, s, "\r\n") orelse s.len ..];
                continue;
            }
            if (std.mem.startsWith(u8, s, "/*")) {
                const end = std.mem.find(u8, s[2..], "*/") orelse return error.InvalidCad;
                l.rest = s[end + 4 ..];
                continue;
            }
            var n: usize = 1;
            switch (s[0]) {
                '(', ')', '[', ']', '{', '}', '=' => {},
                '"', '\'', '<', '@' => {
                    if (s[0] != '<' and s.len >= 3 and s[1] == s[0] and s[2] == s[0]) n = 3;
                    const end = if (s[0] == '<') ">" else s[0..n];
                    while (!std.mem.startsWith(u8, s[n..], end)) : (n += 1) {
                        if (n == s.len) return error.InvalidCad;
                        if (s[n] == '\\' and n + 1 < s.len) n += 1;
                    }
                    n += end.len;
                },
                else => n = 1 + (std.mem.findAny(u8, s[1..], " \t\r\n,;()[]{}=#\"'@</") orelse s.len - 1),
            }
            l.rest = s[n..];
            return s[0..n];
        }
    }

    fn expect(l: *Lexer, token: Text) Error!void {
        if (!eq(try l.next(), token)) return error.InvalidCad;
    }

    /// Skip a balanced value, returning a cursor just inside it.
    fn group(l: *Lexer, open: Text, depth: usize) Error!Lexer {
        if (depth >= 64) return error.CadTooLarge;
        const inner = l.*;
        const end: Text = switch (open[0]) {
            '(' => ")",
            '[' => "]",
            '{' => "}",
            else => return error.InvalidCad,
        };
        while (true) {
            const t = try l.next();
            if (eq(t, end)) return inner;
            if (t.len == 0) return error.InvalidCad;
            switch (t[0]) {
                '(', '[', '{' => _ = try l.group(t, depth + 1),
                ')', ']', '}' => return error.InvalidCad,
                else => {},
            }
        }
    }

    fn number(l: *Lexer) Error!f64 {
        const token = try l.next();
        if (token.len > 128) return error.InvalidCad;
        const x = try meshes.number(token);
        if (!std.math.isFinite(x)) return error.InvalidCad;
        return x;
    }

    fn tuple(l: *Lexer, comptime n: usize) Error![n]f64 {
        try l.expect("(");
        var v: [n]f64 = undefined;
        for (&v) |*x| x.* = try l.number();
        try l.expect(")");
        return v;
    }
};

fn unquote(t: Text) Error!Text {
    if (t.len < 2 or (t[0] != '"' and t[0] != '\'')) return error.InvalidCad;
    return t[1 .. t.len - 1];
}

const Op = struct {
    name: Text,
    value: Lexer,

    fn matrix(op: Op, inverse: bool) Error!Transform {
        var l = op.value;
        var out = meshes.identity;
        const kind = std.mem.sliceTo(op.name[8..], ':');
        if (eq(kind, "translate")) {
            out[9..12].* = mesh.mul(try l.tuple(3), if (inverse) -1 else 1);
        } else if (eq(kind, "scale")) {
            for (try l.tuple(3), 0..) |x, i| out[4 * i] = if (inverse) 1 / x else x;
        } else if (eq(kind, "orient")) {
            // USD writes quaternions real component first. Normalize with
            // a scaled norm to avoid overflow for large finite components.
            var q = try l.tuple(4);
            var largest: f64 = 0;
            for (q) |v| largest = @max(largest, @abs(v));
            if (largest == 0) return error.InvalidCad;
            var norm: f64 = 0;
            for (&q) |*v| {
                v.* /= largest;
                norm += v.* * v.*;
            }
            const s = 2 / norm;
            const w = if (inverse) -q[0] else q[0];
            for (0..3) |i| {
                const j = (i + 1) % 3;
                const k = (i + 2) % 3;
                const x = q[1 + i];
                const y = q[1 + j];
                const z = q[1 + k];
                out[i * 3 + i] = 1 - s * (y * y + z * z);
                out[i * 3 + j] = s * (x * y + w * z);
                out[i * 3 + k] = s * (x * z - w * y);
            }
        } else if (eq(kind, "transform") and !inverse) {
            try l.expect("(");
            for (0..4) |i| {
                const row = try l.tuple(4);
                if (row[3] != @as(f64, if (i == 3) 1 else 0)) return error.UnsupportedCad;
                out[i * 3 ..][0..3].* = row[0..3].*;
            }
            try l.expect(")");
        } else if (std.mem.cutPrefix(u8, kind, "rotate")) |axes| {
            if (axes.len != 1 and axes.len != 3) return error.UnsupportedCad;
            const angles = if (axes.len == 3) try l.tuple(3) else @as(mesh.Vec, @splat(try l.number()));
            for (axes, 0..) |_, i| {
                const axis = axes[if (inverse) axes.len - 1 - i else i];
                const a = std.mem.findScalar(u8, "XYZ", axis) orelse return error.UnsupportedCad;
                const r = std.math.degreesToRadians(if (inverse) -angles[a] else angles[a]);
                const j = (a + 1) % 3;
                const k = (a + 2) % 3;
                var step = meshes.identity;
                step[j * 4] = @cos(r);
                step[k * 4] = @cos(r);
                step[j * 3 + k] = @sin(r);
                step[k * 3 + j] = -@sin(r);
                out = meshes.compose(out, step);
            }
        } else return error.UnsupportedCad;
        return out;
    }
};

const Reference = struct {
    asset: Text,
    target: ?Text,

    fn read(l: *Lexer) Error!?Reference {
        var result: ?Reference = null;
        while (true) {
            const t = try l.next();
            if (eq(t, ")")) return result;
            if (t.len == 0) return error.InvalidCad;
            if (eq(t, "references")) {
                if (result != null) return error.UnsupportedCad;
                try l.expect("=");
                var asset = try l.next();
                const list = eq(asset, "[");
                if (list) asset = try l.next();
                if (asset.len < 3 or asset[0] != '@') return error.UnsupportedCad;
                var probe = l.*;
                const path = try probe.next();
                const target = if (std.mem.startsWith(u8, path, "</")) blk: {
                    l.* = probe;
                    break :blk path[2 .. path.len - 1];
                } else null;
                if (list and !eq(try l.next(), "]")) return error.UnsupportedCad;
                result = .{ .asset = asset[1 .. asset.len - 1], .target = target };
            } else if (std.mem.findScalar(u8, "[{(", t[0]) != null) _ = try l.group(t, 0);
        }
    }
};

const Prim = struct {
    parent: ?usize,
    name: Text,
    path: Text = "",
    selected: bool = false,
    reset: bool = false,
    authored_transform: bool = false,
    reference: ?Reference = null,
    end: usize = 0,
    at: Transform = meshes.identity,
    points: ?Lexer = null,
    counts: ?Lexer = null,
    indices: ?Lexer = null,

    fn transform(p: *Prim, ops: []const Op, order: ?Lexer) Error!void {
        // USD lists the outermost operation first. Without an explicit
        // order, accept declaration order for simple hand-written layers.
        var names = order orelse {
            for (ops) |op| p.at = meshes.compose(try op.matrix(false), p.at);
            return;
        };
        var n: usize = 0;
        while (true) : (n += 1) {
            const t = try names.next();
            if (eq(t, "]")) break;
            if (n >= 64) return error.CadTooLarge;
            const name = try unquote(t);
            if (eq(name, "!resetXformStack!")) {
                p.reset = true;
                p.at = meshes.identity;
                continue;
            }
            const inverse = std.mem.cutPrefix(u8, name, "!invert!");
            for (ops) |op| {
                if (!eq(op.name, inverse orelse name)) continue;
                p.at = meshes.compose(try op.matrix(inverse != null), p.at);
                break;
            } else return error.UnsupportedCad;
        }
    }
};

const Reader = struct {
    arena: std.mem.Allocator,
    prims: std.ArrayList(Prim) = .empty,
    meters: f64 = 0.01,
    y_up: bool = true,
    default: ?Text = null,

    fn metadata(r: *Reader, l: *Lexer) Error!void {
        while (true) {
            const t = try l.next();
            if (t.len == 0) return error.InvalidCad;
            if (eq(t, ")")) return;
            if (eq(t, "defaultPrim")) {
                try l.expect("=");
                r.default = try unquote(try l.next());
            } else if (eq(t, "upAxis")) {
                try l.expect("=");
                const axis = try unquote(try l.next());
                r.y_up = eq(axis, "Y");
                if (!r.y_up and !eq(axis, "Z")) return error.InvalidCad;
            } else if (eq(t, "metersPerUnit")) {
                try l.expect("=");
                r.meters = try l.number();
                if (r.meters <= 0) return error.InvalidCad;
            } else if (t[0] == '{' or t[0] == '[' or t[0] == '(') _ = try l.group(t, 0);
        }
    }

    fn scope(r: *Reader, l: *Lexer, parent: ?usize, is_mesh: bool, name: Text, reference: ?Reference, depth: usize) Error!void {
        if (depth > 64 or r.prims.items.len >= 100_000) return error.CadTooLarge;
        // Reserve a slot before visiting children. Parent properties can
        // follow the children, so resolve world transforms in a second pass.
        const id = r.prims.items.len;
        try r.prims.append(r.arena, .{ .parent = parent, .name = name, .reference = reference });
        var ops: [32]Op = undefined;
        var used: usize = 0;
        var order: ?Lexer = null;
        while (true) {
            const t = try l.next();
            if (t.len == 0 or eq(t, "}")) {
                if ((t.len == 0) != (depth == 0)) return error.InvalidCad;
                break;
            }
            if (eq(t, "def") or eq(t, "over") or eq(t, "class")) {
                const kind = try l.next();
                if (kind.len == 0) return error.InvalidCad;
                const child = try unquote(if (kind[0] == '"' or kind[0] == '\'') kind else try l.next());
                if (child.len == 0 or std.mem.findScalar(u8, child, '/') != null) return error.InvalidCad;
                var open = try l.next();
                var ref: ?Reference = null;
                if (eq(open, "(")) {
                    ref = try Reference.read(l);
                    open = try l.next();
                }
                if (!eq(open, "{")) return error.InvalidCad;
                if (eq(t, "def")) try r.scope(l, id, eq(kind, "Mesh"), child, ref, depth + 1) else _ = try l.group(open, 0);
            } else if (eq(t, "(") and depth == 0) {
                try r.metadata(l);
            } else if (t[0] == '[' or t[0] == '(' or t[0] == '{') {
                _ = try l.group(t, 0);
            } else if (is_mesh and (eq(t, "points") or eq(t, "faceVertexCounts") or eq(t, "faceVertexIndices")) or eq(t, "xformOpOrder")) {
                try l.expect("=");
                try l.expect("[");
                const array = try l.group("[", 0);
                const p = &r.prims.items[id];
                if (eq(t, "points")) {
                    p.points = array;
                } else if (eq(t, "faceVertexCounts")) {
                    p.counts = array;
                } else if (eq(t, "faceVertexIndices")) {
                    p.indices = array;
                } else order = array;
            } else if (std.mem.startsWith(u8, t, "xformOp:") and !std.mem.containsAtLeast(u8, t, 1, ".")) {
                if (used == ops.len or t.len > 256) return error.CadTooLarge;
                try l.expect("=");
                ops[used] = .{ .name = t, .value = l.* };
                used += 1;
            }
        }
        const p = &r.prims.items[id];
        p.end = r.prims.items.len;
        p.authored_transform = order != null or used != 0;
        try p.transform(ops[0..used], order);
    }
};

fn integer(t: Text) Error!u32 {
    if (t.len > 16) return error.InvalidCad;
    return std.fmt.parseInt(u32, t, 10) catch error.InvalidCad;
}

const Stage = struct {
    arena: std.mem.Allocator,
    package: ?usdz.Package,
    cutter: meshes.Cutter,
    face: std.ArrayList(u32) = .empty,
    stack: [32]Text = undefined,
    budget: usize = 256 << 20,
    remaining: usize = 100_000,
    meters: f64 = 0.01,
    y_up: bool = true,

    fn visit(s: *Stage, m: *mesh.Mesh, file: Text, bytes: Text, host: ?Prim, outer: Transform, depth: usize) Error!Transform {
        if (depth >= s.stack.len or bytes.len > s.budget) return error.CadTooLarge;
        for (s.stack[0..depth]) |ancestor| if (eq(file, ancestor)) return error.InvalidCad;
        s.stack[depth] = file;
        s.budget -= bytes.len;
        if (std.mem.startsWith(u8, bytes, "PXR-USDC")) return error.UnsupportedCad;
        if (!ascii(bytes)) return error.InvalidCad;
        var r: Reader = .{ .arena = s.arena };
        var l: Lexer = .{ .rest = std.mem.cutPrefix(u8, bytes, "\xef\xbb\xbf") orelse bytes };
        try r.scope(&l, null, false, "", null, 0);
        const prims = r.prims.items;
        if (prims.len > s.remaining) return error.CadTooLarge;
        s.remaining -= prims.len;
        var first: usize = 1;
        var end = prims.len;
        if (host) |instance| {
            // A reference grafts one root prim onto its host, not a new
            // stage. Stage units and up axis remain those of the root file.
            const target = instance.reference.?.target orelse r.default;
            if (target) |name| {
                if (std.mem.findScalar(u8, name, '/') != null) return error.UnsupportedCad;
                while (first < end and !eq(prims[first].name, name)) first = prims[first].end;
                if (first == end) return error.InvalidCad;
            } else if (first == end or prims[first].end != end) return error.UnsupportedCad;
            const root = &prims[first];
            end = root.end;
            root.path = instance.path;
            root.selected = instance.selected;
            if (instance.authored_transform) {
                root.at = instance.at;
                root.reset = instance.reset;
                root.authored_transform = true;
            }
            prims[0].at = outer;
        } else {
            s.meters = r.meters;
            s.y_up = r.y_up;
        }
        for (prims[first..end]) |*p| {
            const parent = prims[p.parent.?];
            if (p.path.len == 0) {
                if (parent.path.len + p.name.len >= 8192) return error.CadTooLarge;
                p.path = try std.fmt.allocPrint(s.arena, "{s}/{s}", .{ parent.path, p.name });
                if (m.catalog.ids.contains(p.path)) return error.InvalidCad;
                try m.catalog.node(m.gpa, p.path, p.name, if (parent.path.len == 0) null else parent.path);
                p.selected = parent.selected or m.pose.select == null or eq(m.pose.select.?, p.path) or eq(m.pose.select.?, p.name);
            } else m.catalog.use(p.path);
            if (p.reference) |ref| {
                if (p.points != null or p.counts != null or p.indices != null) return error.UnsupportedCad;
                const pkg = s.package orelse return error.UnsupportedCad;
                const path = try pkg.resolve(file, ref.asset);
                p.at = try s.visit(m, path, pkg.files.get(path).?, p.*, parent.at, depth + 1);
            } else {
                if (!p.reset) p.at = meshes.compose(p.at, parent.at);
                if (p.selected and (p.points != null or p.counts != null or p.indices != null)) try s.draw(m, p);
            }
        }
        return if (host != null) prims[first].at else meshes.identity;
    }

    fn draw(r: *Stage, m: *mesh.Mesh, p: *const Prim) Error!void {
        const face = &r.face;
        const cutter = &r.cutter;
        var points = p.points orelse return error.InvalidCad;
        var counts = p.counts orelse return error.InvalidCad;
        var indices = p.indices orelse return error.InvalidCad;
        const base: u32 = @intCast(m.points.items.len);
        while (true) {
            var probe = points;
            if (eq(try probe.next(), "]")) break;
            const v = meshes.apply(p.at, try points.tuple(3));
            const up = if (r.y_up) mesh.Vec{ v[0], -v[2], v[1] } else v;
            _ = try m.point(mesh.mul(up, r.meters));
        }
        while (true) {
            const t = try counts.next();
            if (eq(t, "]")) break;
            const n = try integer(t);
            if (n < 3) return error.InvalidCad;
            if (n > mesh.max_triangles + 2) return error.CadTooLarge;
            face.clearRetainingCapacity();
            for (0..n) |_| {
                const index = try integer(try indices.next());
                if (index >= m.points.items.len - base) return error.InvalidCad;
                try face.append(r.arena, base + index);
            }
            try cutter.polygon(m, face.items, null);
        }
        try indices.expect("]");
    }
};

pub fn parse(m: *mesh.Mesh, bytes: Text) Error!void {
    if (bytes.len > 256 << 20) return error.CadTooLarge;
    var arena = std.heap.ArenaAllocator.init(m.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var stage: Stage = .{ .arena = a, .cutter = .{ .arena = a }, .package = if (usdz.sniff(bytes)) try usdz.Package.open(a, bytes) else null };
    const before = m.triangles.items.len;
    const root = if (stage.package) |pkg| pkg.root else "";
    const layer = if (stage.package) |pkg| pkg.files.get(root).? else bytes;
    if (std.mem.startsWith(u8, layer, "PXR-USDC")) {
        try @import("usdc.zig").parse(a, layer, m);
    } else _ = try stage.visit(m, root, layer, null, meshes.identity, 0);
    if (m.triangles.items.len == before) return error.UnsupportedCad;
}

const testing = std.testing;
const quad =
    \\def Mesh "Q" {
    \\    int[] faceVertexIndices = [0,1,2,3]
    \\    point3f[] points = [(1,0,0), (2,0,0), (2,1,0), (1,1,0)]
    \\    int[] faceVertexCounts = [4]
    \\}
;

test "default centimeters and Y up, nested prims and ordered transforms" {
    try testing.expect(!sniff("PXR-USDC"));
    try testing.expect(!sniff("#usdata"));
    var m = mesh.Mesh.init(testing.allocator);
    defer m.deinit();
    try parse(&m, "\xef\xbb\xbf#usda 1.0\n def Xform \"A\" {\n" ++ quad ++
        \\ # }
        \\ double xformOp:rotateZ = 90
        \\ double3 xformOp:translate = (100,0,0)
        \\ uniform token[] xformOpOrder = ["xformOp:translate", "xformOp:rotateZ"]
        \\}
    ++ "\n" ++ quad);
    try testing.expectEqual(4, m.triangles.items.len);
    try testing.expectEqual(mesh.Vec{ 1, 0, 0.01 }, m.points.items[0]);
    try testing.expectEqual(mesh.Vec{ 0.01, 0, 0 }, m.points.items[4]);
    try testing.expectEqual(4, m.triangles.items[2].v[0]);
}

test "Z up, stage scale and affine matrix" {
    var m = mesh.Mesh.init(testing.allocator);
    defer m.deinit();
    try parse(&m,
        \\#usda 1.0
        \\(upAxis = "Z" metersPerUnit = 2)
        \\def Xform "X" (documentation = "{ }") {
        \\ matrix4d xformOp:transform = ((2,0,0,0),(0,2,0,0),(0,0,2,0),(1,2,3,1))
    ++ "\n" ++ quad ++ "}");
    try testing.expectEqual(mesh.Vec{ 6, 4, 6 }, m.points.items[0]);
}

test "reject bad topology, missing delimiters and excessive nesting" {
    const prefix = "#usda 1.0\ndef Mesh \"X\" { point3f[] points = [(0,0,0),(1,0,0),(0,1,0)] int[] faceVertexCounts = [3] int[] faceVertexIndices = ";
    for ([_]Text{ "[0,1]}", "[0,1,2,3]}", "[0,1,3]}", "[0,1,2]", "[0,1,2}" }) |suffix| {
        var m = mesh.Mesh.init(testing.allocator);
        defer m.deinit();
        var buf: [512]u8 = undefined;
        try testing.expectError(error.InvalidCad, parse(&m, try std.fmt.bufPrint(&buf, "{s}{s}", .{ prefix, suffix })));
    }
    var m = mesh.Mesh.init(testing.allocator);
    defer m.deinit();
    try testing.expectError(error.CadTooLarge, parse(&m, prefix ++ @as([70]u8, @splat('['))));
}

test "reset parent, orient and scale about an inverse pivot" {
    var m = mesh.Mesh.init(testing.allocator);
    defer m.deinit();
    try parse(&m,
        \\#usda 1.0
        \\(metersPerUnit = 1 upAxis = "Z")
        \\def Xform "A" {
        \\ double3 xformOp:translate = (100,0,0)
        \\ def Xform "B" {
        \\  quatf xformOp:orient = (1,0,0,1)
        \\  double3 xformOp:translate:pivot = (1,0,0)
        \\  float3 xformOp:scale = (2,2,2)
        \\  uniform token[] xformOpOrder = ["!resetXformStack!", "xformOp:orient", "xformOp:translate:pivot", "xformOp:scale", "!invert!xformOp:translate:pivot"]
    ++ "\n" ++ quad ++ "}}");
    try testing.expectEqual(mesh.Vec{ 0, 3, 0 }, m.points.items[1]);
    try testing.expectEqualStrings("/A", m.catalog.nodes.items[1].parent.?);
}

const Fixture = struct {
    name: Text,
    data: Text,

    fn put(comptime T: type, bytes: []u8, at: usize, value: usize) void {
        std.mem.writeInt(T, bytes[at..][0..@sizeOf(T)], @intCast(value), .little);
    }

    // Local data is 64-byte aligned; directory order is deliberately reversed.
    fn pack(buf: []u8, files: []const Fixture) []u8 {
        @memset(buf, 0);
        var offsets: [8]usize = undefined;
        var pos: usize = 0;
        for (files, 0..) |f, i| {
            offsets[i] = pos;
            const h = buf[pos..];
            @memcpy(h[0..4], "PK\x03\x04");
            put(u16, h, 4, 20);
            put(u32, h, 14, std.hash.Crc32.hash(f.data));
            put(u32, h, 18, f.data.len);
            put(u32, h, 22, f.data.len);
            put(u16, h, 26, f.name.len);
            @memcpy(h[30..][0..f.name.len], f.name);
            pos += 30 + f.name.len;
            const pad = std.mem.alignForward(usize, pos + 4, 64) - pos;
            put(u16, h, 28, pad);
            put(u16, buf, pos, 0x1986);
            put(u16, buf, pos + 2, pad - 4);
            pos += pad;
            @memcpy(buf[pos..][0..f.data.len], f.data);
            pos += f.data.len;
        }
        const first = pos;
        for (0..files.len) |i| {
            const index = files.len - i - 1;
            const name = files[index].name;
            const h = buf[pos..];
            @memcpy(h[0..4], "PK\x01\x02");
            @memcpy(h[6..30], buf[offsets[index]..][4..28]);
            put(u32, h, 42, offsets[index]);
            @memcpy(h[46..][0..name.len], name);
            pos += 46 + name.len;
        }
        const tail = buf[pos..];
        @memcpy(tail[0..4], "PK\x05\x06");
        put(u16, tail, 8, files.len);
        put(u16, tail, 10, files.len);
        put(u32, tail, 12, pos - first);
        put(u32, tail, 16, first);
        return buf[0 .. pos + 22];
    }
};

test "USDZ root, relative references, subtree selection, stage units and mesh prim ownership" {
    const stage =
        \\#usda 1.0
        \\(metersPerUnit = 1 upAxis = "Z")
        \\def Xform "Assembly" {
        \\    def "Left" (prepend references = @./parts/part.usd@) {}
        \\    def "Right" (references = [@parts/part.usd@</Q>]) {}
        \\    double3 xformOp:translate = (10,0,0)
        \\}
    ;
    const part = "#usda 1.0\n(defaultPrim = \"Model\")\n" ++ quad ++ "\ndef Xform \"Model\" { double3 xformOp:translate = (2,0,0)\n" ++ quad ++ "}";
    var buf: [4096]u8 = undefined;
    const bytes = Fixture.pack(&buf, &.{
        .{ .name = "root.usda", .data = stage },
        .{ .name = "parts/part.usd", .data = part },
        .{ .name = "unused.usda", .data = "#usda 1.0\n" ++ quad },
    });
    try testing.expect(sniff(bytes));
    for ([_]?Text{ null, "Left", "/Assembly/Left/Q" }) |selection| {
        var m = mesh.Mesh.init(testing.allocator);
        defer m.deinit();
        m.pose.select = selection;
        try parse(&m, bytes);
        try testing.expectEqual(4, m.catalog.nodes.items.len);
        try testing.expectEqual(@as(usize, if (selection == null) 4 else 2), m.triangles.items.len);
        const owner = m.catalog.nodes.items[m.triangles.items[0].owner.?];
        try testing.expectEqualStrings("/Assembly/Left/Q", owner.id);
        try testing.expectEqualStrings("/Assembly/Left", owner.parent.?);
        try testing.expectEqual(mesh.Vec{ 13, 0, 0 }, m.points.items[0]);
        if (selection == null) {
            try testing.expectEqualStrings("/Assembly/Right", m.catalog.nodes.items[m.triangles.items[2].owner.?].id);
            try testing.expectEqual(mesh.Vec{ 11, 0, 0 }, m.points.items[4]);
        }
    }
}

test "USDZ rejects corruption, unsupported crates, traversal, cycles and ambiguous names" {
    var buf: [4096]u8 = undefined;
    const root: Fixture = .{ .name = "main.usd", .data = "#usda 1.0\n" ++ quad };
    const bytes = Fixture.pack(&buf, &.{root});
    var m = mesh.Mesh.init(testing.allocator);
    defer m.deinit();
    try parse(&m, bytes);
    try testing.expectError(error.InvalidCad, parse(&m, bytes[0 .. bytes.len - 1]));
    for ([_]usize{ 30, 64, 18, bytes.len - 6 }) |at| {
        bytes[at] ^= 1;
        try testing.expectError(error.InvalidCad, parse(&m, bytes));
        bytes[at] ^= 1;
    }
    try testing.expectError(error.InvalidCad, parse(&m, Fixture.pack(&buf, &.{ root, root })));
    try testing.expectError(error.InvalidCad, parse(&m, Fixture.pack(&buf, &.{ root, .{ .name = "../escape", .data = "" } })));
    try testing.expectError(error.UnsupportedCad, parse(&m, Fixture.pack(&buf, &.{.{ .name = "main.usdc", .data = "PXR-USDC" }})));
    try testing.expectError(error.UnsupportedCad, parse(&m, "PXR-USDC"));
    inline for (.{ "main.usd", "../main.usd", "/main.usd", "missing.usd" }) |asset| {
        var scene = mesh.Mesh.init(testing.allocator);
        defer scene.deinit();
        const data = "#usda 1.0\ndef \"P\" (references = @" ++ asset ++ "@) {}";
        try testing.expectError(error.InvalidCad, parse(&scene, Fixture.pack(&buf, &.{.{ .name = "main.usd", .data = data }})));
    }
    try testing.expect(!sniff(Fixture.pack(&buf, &.{ .{ .name = "model.model", .data = "" }, root })));
}
