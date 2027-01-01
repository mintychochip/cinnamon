//! Static OpenUSD crate mesh reader (0.7+). Read only the column tables and
//! values needed by polygon cages. Do not treat a time-sampled or composed
//! mesh like a baked pose. No implicit external layers or plugin evaluation.
const std = @import("std");
const mesh = @import("mesh.zig");
const meshes = @import("meshes.zig");
const A = std.mem.Allocator;
const Error = mesh.Error;
const Bytes = []const u8;
const eq = std.mem.eql;

const Reader = struct {
    rest: Bytes,

    fn take(r: *Reader, n: usize) Error!Bytes {
        if (n > r.rest.len) return error.InvalidCad;
        defer r.rest = r.rest[n..];
        return r.rest[0..n];
    }

    fn read(r: *Reader, comptime T: type) Error!T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }

    fn size(r: *Reader, max: usize) Error!usize {
        const n = try r.read(u64);
        return if (n <= max) @intCast(n) else error.CadTooLarge;
    }

    fn length(r: *Reader, n: u8) Error!usize {
        var total: usize = n;
        if (n == 15) while (true) {
            const extra = try r.read(u8);
            total += extra;
            if (extra < 255) break;
        };
        return total;
    }

    /// Crate fast-compression frame. The nonzero chunk-count variant is
    /// for blocks larger than this reader's resource ceiling.
    fn block(r: *Reader, a: A, capacity: usize) Error!Bytes {
        const n = try r.size(r.rest.len);
        var b = Reader{ .rest = try r.take(n) };
        if (try b.read(u8) != 0) return error.UnsupportedCad;
        const output = try a.alloc(u8, capacity);
        var used: usize = 0;
        while (b.rest.len > 0) {
            const code = try b.read(u8);
            const plain = try b.length(code >> 4);
            if (plain > output.len - used) return error.InvalidCad;
            @memcpy(output[used..][0..plain], try b.take(plain));
            used += plain;
            if (b.rest.len == 0) break;
            const back = try b.read(u16);
            if (back == 0 or back > used) return error.InvalidCad;
            const count = 4 + try b.length(code & 15);
            if (count > output.len - used) return error.InvalidCad;
            for (0..count) |_| {
                output[used] = output[used - back];
                used += 1;
            }
        }
        return output[0..used];
    }

    /// Each two-bit code selects the most common delta or a signed value
    /// of 1, 2, or 4 bytes. Prefix sums are modulo 2^32 (including -1).
    fn column(r: *Reader, a: A, count: usize) Error![]u32 {
        const codes_len = (count + 3) / 4;
        var packed_values = Reader{ .rest = try r.block(a, 4 + codes_len + count * 4) };
        const common = try packed_values.read(i32);
        const codes = try packed_values.take(codes_len);
        const values = try a.alloc(u32, count);
        var prev: u32 = 0;
        for (values, 0..) |*value, i| {
            const code: u2 = @truncate(codes[i / 4] >> @intCast(2 * (i % 4)));
            const diff: i32 = switch (code) {
                0 => common,
                1 => try packed_values.read(i8),
                2 => try packed_values.read(i16),
                3 => try packed_values.read(i32),
            };
            prev +%= @bitCast(diff);
            value.* = prev;
        }
        if (packed_values.rest.len != 0) return error.InvalidCad;
        return values;
    }
};

const Value = struct {
    bits: u64,

    fn kind(v: Value) u8 {
        return @truncate(v.bits >> 48);
    }
    fn payload(v: Value) usize {
        return @intCast(v.bits & 0xffffffffffff);
    }
    fn flag(v: Value, bit: u6) bool {
        return v.bits & (@as(u64, 1) << bit) != 0;
    }
    fn data(v: Value, bytes: Bytes) Error!Reader {
        const at = v.payload();
        if (v.flag(62) or at < 24 or at >= bytes.len) return error.InvalidCad;
        return .{ .rest = bytes[at..] };
    }
    fn token(v: Value, tokens: []const Bytes) Error!Bytes {
        if (v.kind() != 11 or !v.flag(62) or v.payload() >= tokens.len) return error.InvalidCad;
        return tokens[v.payload()];
    }
};

const Prim = struct {
    path: Bytes = "",
    name: Bytes = "",
    parent: usize = 0,
    property: bool = false,
    geometry: bool = false,
    selected: bool = false,
    points: ?Value = null,
    counts: ?Value = null,
    indices: ?Value = null,
};

const Table = enum { TOKENS, FIELDS, FIELDSETS, PATHS, SPECS };
const Tables = std.EnumArray(Table, Reader);
fn directory(bytes: Bytes) Error!Tables {
    if (bytes.len < 24 or bytes[8] != 0 or bytes[9] < 7 or bytes[9] > 12) return error.UnsupportedCad;
    var r = Reader{ .rest = bytes[16..] };
    const offset = try r.size(bytes.len);
    r.rest = bytes[offset..];
    var tables = Tables.initFill(.{ .rest = "" });
    for (0..try r.size(128)) |_| {
        const label = std.mem.sliceTo(try r.take(16), 0);
        const begin = try r.size(bytes.len);
        const size = try r.size(bytes.len);
        if (size > bytes.len - begin) return error.InvalidCad;
        const key = std.meta.stringToEnum(Table, label) orelse continue;
        if (tables.get(key).rest.len != 0) return error.InvalidCad;
        tables.set(key, .{ .rest = bytes[begin..][0..size] });
    }
    return tables;
}

fn tokenTable(a: A, r: *Reader) Error![]Bytes {
    const n = try r.size(250_000);
    const len = try r.size(16 << 20);
    var list = try r.block(a, len);
    if (list.len != len) return error.InvalidCad;
    const result = try a.alloc(Bytes, n);
    for (result) |*t| {
        const end = std.mem.findScalar(u8, list, 0) orelse return error.InvalidCad;
        if (end > 8192) return error.CadTooLarge;
        t.* = list[0..end];
        list = list[end + 1 ..];
    }
    return result;
}

const Stage = struct {
    prims: []Prim,
    order: []u32,
    y_up: bool = true,
    meters: f64 = 0.01,
    budget: usize = 6_000_000,

    fn paths(a: A, r: *Reader, tokens: []const Bytes) Error!Stage {
        const n = try r.size(100_000);
        if (n == 0 or try r.size(n) != n) return error.InvalidCad;
        const ids = try r.column(a, n);
        const names = try r.column(a, n);
        const jumps = try r.column(a, n);
        const prims = try a.alloc(Prim, n);
        @memset(prims, .{});
        var stack: [64]struct { parent: u32, end: usize } = undefined;
        var depth: usize = 0;
        var remaining: usize = 8 << 20;
        for (ids, 0..) |id, i| {
            if (id >= n or prims[id].path.len != 0) return error.InvalidCad;
            while (depth > 0 and i == stack[depth - 1].end) depth -= 1;
            const p = &prims[id];
            if (i == 0) {
                p.path = "/";
            } else {
                if (depth == 0) return error.InvalidCad;
                p.parent = stack[depth - 1].parent;
                const owner = prims[p.parent];
                const index: i32 = @bitCast(names[i]);
                if (@abs(index) >= tokens.len or owner.property) return error.InvalidCad;
                p.property = index < 0;
                p.name = tokens[@abs(index)];
                if (p.name.len == 0 or !std.unicode.utf8ValidateSlice(p.name) or std.mem.findScalar(u8, p.name, '/') != null) return error.InvalidCad;
                if (owner.path.len + p.name.len + 1 > @min(8192, remaining)) return error.CadTooLarge;
                p.path = try std.mem.concat(a, u8, &.{ owner.path, if (p.property) "." else if (owner.path.len == 1) "" else "/", p.name });
                remaining -= p.path.len;
            }
            const jump: i32 = @bitCast(jumps[i]);
            const boundary = if (depth == 0) n else stack[depth - 1].end;
            if (jump < -2) return error.InvalidCad;
            if (jump == -1 or jump > 0) {
                const end = if (jump == -1) boundary else i + @as(usize, @intCast(jump));
                if (end <= i + 1 or end > boundary) return error.InvalidCad;
                if (depth == stack.len) return error.CadTooLarge;
                stack[depth] = .{ .parent = id, .end = end };
                depth += 1;
            }
        }
        return .{ .prims = prims, .order = ids };
    }

    fn fields(s: *Stage, a: A, bytes: Bytes, tables: *Tables, tokens: []const Bytes) Error!void {
        const f = tables.getPtr(.FIELDS);
        const count = try f.size(250_000);
        const keys = try f.column(a, count);
        const reps = try f.block(a, count * 8);
        if (reps.len != count * 8) return error.InvalidCad;
        const sets = tables.getPtr(.FIELDSETS);
        const set = try sets.column(a, try sets.size(1_000_000));
        const specs = tables.getPtr(.SPECS);
        const n = try specs.size(100_000);
        const ids = try specs.column(a, n);
        const starts = try specs.column(a, n);
        _ = try specs.column(a, n);
        var work: usize = 2_000_000;
        for (ids, starts) |id, start| {
            if (id >= s.prims.len or start >= set.len) return error.InvalidCad;
            const p = &s.prims[id];
            if (std.mem.startsWith(u8, p.name, "xformOp:") or eq(u8, p.name, "xformOpOrder")) return error.UnsupportedCad;
            for (set[start..]) |field| {
                if (field == 0xffffffff) break;
                if (field >= keys.len or keys[field] >= tokens.len) return error.InvalidCad;
                if (work == 0) return error.CadTooLarge;
                work -= 1;
                const name = tokens[keys[field]];
                const v = Value{ .bits = std.mem.readInt(u64, reps[field * 8 ..][0..8], .little) };
                if (eq(u8, name, "references") or eq(u8, name, "payload") or eq(u8, name, "timeSamples")) return error.UnsupportedCad;
                if (eq(u8, name, "upAxis")) {
                    const up = try v.token(tokens);
                    s.y_up = eq(u8, up, "Y");
                    if (!s.y_up and !eq(u8, up, "Z")) return error.InvalidCad;
                } else if (eq(u8, name, "metersPerUnit")) {
                    if (v.kind() != 9) return error.UnsupportedCad;
                    if (v.flag(62)) {
                        s.meters = @as(f32, @bitCast(@as(u32, @truncate(v.bits))));
                    } else {
                        var data = try v.data(bytes);
                        s.meters = @bitCast(try data.read(u64));
                    }
                    if (!(s.meters > 0 and std.math.isFinite(s.meters))) return error.InvalidCad;
                } else if (eq(u8, name, "typeName") and !p.property) {
                    p.geometry = eq(u8, try v.token(tokens), "Mesh");
                } else if (p.property and eq(u8, name, "default")) {
                    const owner = &s.prims[p.parent];
                    if (eq(u8, p.name, "points")) owner.points = v;
                    if (eq(u8, p.name, "faceVertexCounts")) owner.counts = v;
                    if (eq(u8, p.name, "faceVertexIndices")) owner.indices = v;
                }
            } else return error.InvalidCad;
        }
    }

    fn ints(s: *Stage, a: A, bytes: Bytes, rep: ?Value) Error![]u32 {
        const v = rep orelse return error.InvalidCad;
        if (v.kind() != 3 or !v.flag(63)) return error.UnsupportedCad;
        var r = try v.data(bytes);
        const n = try r.size(s.budget);
        s.budget -= n;
        if (v.flag(61) and n >= 16) return r.column(a, n);
        const values = try a.alloc(u32, n);
        for (values) |*i| i.* = try r.read(u32);
        return values;
    }

    fn draw(s: *Stage, a: A, bytes: Bytes, m: *mesh.Mesh) Error!void {
        var cutter = meshes.Cutter{ .arena = a };
        for (s.order[1..]) |id| {
            const p = &s.prims[id];
            if (p.property) continue;
            const parent = s.prims[p.parent];
            try m.catalog.node(m.gpa, p.path, p.name, if (parent.path.len == 1) null else parent.path);
            p.selected = parent.selected or m.pose.select == null or eq(u8, m.pose.select.?, p.path) or eq(u8, m.pose.select.?, p.name);
            if (!p.selected or !p.geometry) continue;
            const v = p.points orelse return error.InvalidCad;
            if (v.kind() != 24 or !v.flag(63) or v.flag(61)) return error.UnsupportedCad;
            var coords = try v.data(bytes);
            const base: u32 = @intCast(m.points.items.len);
            const n = try coords.size(mesh.max_points - base);
            for (0..n) |_| {
                var xyz: mesh.Vec = undefined;
                for (&xyz) |*c| c.* = @as(f32, @bitCast(try coords.read(u32)));
                const p3 = if (s.y_up) mesh.Vec{ xyz[0], -xyz[2], xyz[1] } else xyz;
                _ = try m.point(mesh.mul(p3, s.meters));
            }
            const counts = try s.ints(a, bytes, p.counts);
            const indices = try s.ints(a, bytes, p.indices);
            for (indices) |*index| {
                if (index.* >= n) return error.InvalidCad;
                index.* += base;
            }
            var at: usize = 0;
            for (counts) |count| {
                if (count < 3 or count > indices.len - at) return error.InvalidCad;
                try cutter.polygon(m, indices[at..][0..count], null);
                at += count;
            }
            if (at != indices.len) return error.InvalidCad;
        }
    }
};

pub fn parse(a: A, bytes: Bytes, m: *mesh.Mesh) Error!void {
    var tables = try directory(bytes);
    const tokens = try tokenTable(a, tables.getPtr(.TOKENS));
    var stage = try Stage.paths(a, tables.getPtr(.PATHS), tokens);
    try stage.fields(a, bytes, &tables, tokens);
    try stage.draw(a, bytes, m);
}

test "crate fast compression repeats overlapping back references and bounds output" {
    const input = "\x06\x00\x00\x00\x00\x00\x00\x00\x00\x22ab\x02\x00";
    var r = Reader{ .rest = input };
    const a = std.testing.allocator;
    const out = try r.block(a, 8);
    defer a.free(out);
    try std.testing.expectEqualStrings("abababab", out);
    var bad = Reader{ .rest = input };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidCad, bad.block(arena.allocator(), 7));
}
