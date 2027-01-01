//! STEP files: ISO 10303-21 text holding AP203, AP214 or AP242
//! geometry. Solids, shells and faces go to `brep.zig`; this file
//! reads the syntax, finds what a model consists of, and places it.
//!
//! A statement is parsed the first time something refers to it. Most
//! of a file is parameter-space curves and product data this never
//! asks for, so indexing the statements and stopping there is what
//! keeps large files quick.
//!
//! Products don't own geometry directly. A shape representation lists
//! items and has its own units, plain relationships say that two
//! representations are the same shape, and relationships with a
//! transformation, or mapped items, put one inside another. So the
//! representations are grouped, linked into a graph and walked from
//! whatever nothing else contains. Lengths come out in millimetres.

const std = @import("std");
const brep = @import("brep.zig");
pub const mesh = @import("mesh.zig");
const Allocator = std.mem.Allocator;
const Vec = mesh.Vec;
const Color = mesh.Color;
const Error = mesh.Error;
const Affine = brep.Affine;
const Frame = brep.Frame;
const Curve = brep.Curve;
const Surface = brep.Surface;
const Box = brep.Box;

const max_nesting = 32;
const max_placements = 100_000;

/// `.stp` is SystemTap's extension too, so only the magic words count.
pub fn sniff(bytes: []const u8) bool {
    var s: Scanner = .{ .bytes = bytes[0..@min(bytes.len, 4096)] };
    if (std.mem.startsWith(u8, s.bytes, "\xef\xbb\xbf")) s.i = 3;
    s.space();
    return std.mem.startsWith(u8, s.bytes[s.i..], "ISO-10303-21");
}

pub fn parse(m: *mesh.Mesh, bytes: []const u8) Error!void {
    if (!sniff(bytes)) return error.InvalidCad;
    var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
    defer arena_state.deinit();
    var model: Model = .{ .arena = arena_state.allocator(), .bytes = bytes, .out = m };
    defer m.catalog.use(null);
    try model.index();
    try model.link();
    try model.walk();
    try model.select();
    try model.draw(m);
}

const Value = union(enum) {
    /// `$` or `*`.
    none,
    number: f64,
    ref: u64,
    /// `.T.` and other enumerations, without the dots.
    word: []const u8,
    string: []const u8,
    list: []const Value,
    /// A value with its type spelled out, as in LENGTH_MEASURE(25.4).
    typed: *const Part,
};

const Part = struct { name: []const u8, args: []const Value };

/// One part normally. A combined instance has one for each type.
const Entity = struct {
    parts: []const Part,

    fn part(e: Entity, name: []const u8) ?[]const Value {
        for (e.parts) |p| if (std.mem.eql(u8, p.name, name)) return p.args;
        return null;
    }

    fn is(e: Entity, name: []const u8) bool {
        return e.part(name) != null;
    }

    /// Attribute `i` declared by type `name`. In a simple instance the
    /// `before` attributes it inherits come first.
    fn get(e: Entity, name: []const u8, before: usize, i: usize) Value {
        const args, const at = if (e.parts.len == 1) .{ e.parts[0].args, before + i } else .{ e.part(name) orelse return .none, i };
        return if (at < args.len) args[at] else .none;
    }

    fn arg(e: Entity, i: usize) Value {
        return e.get("", 0, i);
    }
};

const Scanner = struct {
    bytes: []const u8,
    i: usize = 0,

    /// Past white space and comments.
    fn space(s: *Scanner) void {
        while (s.i < s.bytes.len) switch (s.bytes[s.i]) {
            0...' ' => s.i += 1,
            '/' => {
                if (!std.mem.startsWith(u8, s.bytes[s.i..], "/*")) return;
                const end = std.mem.indexOfPos(u8, s.bytes, s.i + 2, "*/") orelse s.bytes.len - 2;
                s.i = end + 2;
            },
            else => return,
        };
    }

    fn peek(s: *Scanner) u8 {
        s.space();
        return if (s.i < s.bytes.len) s.bytes[s.i] else 0;
    }

    fn take(s: *Scanner, c: u8) bool {
        if (s.peek() != c) return false;
        s.i += 1;
        return true;
    }

    fn string(s: *Scanner) []const u8 {
        // A doubled quote reads as two strings touching, which finds
        // the same end.
        const from = s.i + 1;
        s.i = from;
        while (s.i < s.bytes.len) : (s.i += 1) {
            if (s.bytes[s.i] != '\'') continue;
            if (s.i + 1 < s.bytes.len and s.bytes[s.i + 1] == '\'') s.i += 1 else break;
        }
        const out = s.bytes[from..@min(s.i, s.bytes.len)];
        s.i = @min(s.i + 1, s.bytes.len);
        return out;
    }

    /// Past the semicolon that ends a statement.
    fn statement(s: *Scanner) void {
        while (s.i < s.bytes.len) switch (s.bytes[s.i]) {
            ';' => {
                s.i += 1;
                return;
            },
            '\'' => _ = s.string(),
            '/' => {
                const at = s.i;
                s.space();
                if (s.i == at) s.i += 1;
            },
            else => s.i += 1,
        };
    }

    fn word(s: *Scanner) []const u8 {
        const from = s.i;
        while (s.i < s.bytes.len) : (s.i += 1) switch (s.bytes[s.i]) {
            'A'...'Z', 'a'...'z', '0'...'9', '_', '-', '!' => {},
            else => break,
        };
        return s.bytes[from..s.i];
    }

    fn integer(s: *Scanner) ?u64 {
        const from = s.i;
        while (s.i < s.bytes.len and std.ascii.isDigit(s.bytes[s.i])) s.i += 1;
        return std.fmt.parseInt(u64, s.bytes[from..s.i], 10) catch null;
    }

    fn entity(s: *Scanner, a: Allocator) Error!Entity {
        var parts: std.ArrayList(Part) = .empty;
        if (s.take('(')) {
            while (!s.take(')')) try parts.append(a, try s.part(a, 0));
        } else try parts.append(a, try s.part(a, 0));
        if (parts.items.len == 0) return error.InvalidCad;
        return .{ .parts = parts.items };
    }

    fn part(s: *Scanner, a: Allocator, depth: usize) Error!Part {
        s.space();
        const name = s.word();
        if (name.len == 0 or !s.take('(')) return error.InvalidCad;
        return .{ .name = name, .args = try s.list(a, depth) };
    }

    /// Values up to the closing bracket, the opening one being gone.
    fn list(s: *Scanner, a: Allocator, depth: usize) Error![]const Value {
        if (depth > max_nesting) return error.InvalidCad;
        // Most lists are short, and an arena can't take back growth.
        var few: [16]Value = undefined;
        var n: usize = 0;
        var many: std.ArrayList(Value) = .empty;
        if (s.take(')')) return &.{};
        while (true) {
            if (n == few.len) {
                try many.appendSlice(a, &few);
                n = 0;
            }
            few[n] = try s.value(a, depth);
            n += 1;
            if (s.take(',')) continue;
            if (s.take(')')) break;
            return error.InvalidCad;
        }
        if (many.items.len == 0) return a.dupe(Value, few[0..n]);
        try many.appendSlice(a, few[0..n]);
        return many.items;
    }

    fn value(s: *Scanner, a: Allocator, depth: usize) Error!Value {
        switch (s.peek()) {
            '$', '*' => {
                s.i += 1;
                return .none;
            },
            '#' => {
                s.i += 1;
                return .{ .ref = s.integer() orelse return error.InvalidCad };
            },
            '\'' => return .{ .string = s.string() },
            '"' => {
                const end = std.mem.indexOfScalarPos(u8, s.bytes, s.i + 1, '"') orelse return error.InvalidCad;
                s.i = end + 1;
                return .none;
            },
            '(' => {
                s.i += 1;
                return .{ .list = try s.list(a, depth + 1) };
            },
            '.' => {
                s.i += 1;
                const name = s.word();
                if (!s.take('.')) return error.InvalidCad;
                return .{ .word = name };
            },
            '0'...'9', '+', '-' => {
                const from = s.i;
                while (s.i < s.bytes.len) : (s.i += 1) switch (s.bytes[s.i]) {
                    '0'...'9', '+', '-', '.', 'E', 'e' => {},
                    else => break,
                };
                const x = std.fmt.parseFloat(f64, s.bytes[from..s.i]) catch return error.InvalidCad;
                // Sentinels for infinity shouldn't become one in use.
                return .{ .number = std.math.clamp(x, -1e15, 1e15) };
            },
            else => {
                const p = try a.create(Part);
                p.* = try s.part(a, depth + 1);
                return .{ .typed = p };
            },
        }
    }
};

/// Conversions from a representation's units: to millimetres and to
/// radians.
const Units = struct { length: f64 = 1, angle: f64 = 1 };

const Placement = struct { owner: u32, item: u64, class: Class, units: Units, at: Affine, color: ?Color };

/// What an item can be drawn from, best last. Only the best class a
/// model has is drawn: the others repeat it or are construction.
const Class = enum { none, wire, facets, exact };

const Child = struct { relation: u64, rep: u64, at: Affine, color: ?Color };

const Str = []const u8;

fn label(v: Value) ?Str {
    if (v != .string or v.string.len > 8192) return null;
    const text = std.mem.trim(u8, v.string, " \t\r\n");
    return if (text.len > 0 and std.unicode.utf8ValidateSlice(text)) text else null;
}

/// An occurrence, not a definition. Only publish branches that lead to
/// geometry: files also contain empty presentation and reference frames.
const Branch = struct {
    parent: ?*Branch,
    entity: u64,
    name: ?Str,
    index: ?u32 = null,

    fn publish(b: *Branch, m: *Model) Error!u32 {
        if (b.index) |i| return i;
        const parent = if (b.parent) |p| try p.publish(m) else null;
        const index = try m.node(parent, b.entity, b.name);
        b.index = index;
        return index;
    }
};

const Model = struct {
    arena: Allocator,
    bytes: []const u8,
    offsets: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    parsed: std.AutoHashMapUnmanaged(u64, Entity) = .empty,
    colors: std.AutoHashMapUnmanaged(u64, Color) = .empty,
    lists: std.EnumArray(List, std.ArrayList(u64)) = .initFill(.empty),
    /// Union-find over representations that are one shape.
    same: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    members: std.AutoHashMapUnmanaged(u64, std.ArrayList(u64)) = .empty,
    children: std.AutoHashMapUnmanaged(u64, std.ArrayList(Child)) = .empty,
    contained: std.AutoHashMapUnmanaged(u64, void) = .empty,
    walking: std.AutoHashMapUnmanaged(u64, void) = .empty,
    placements: std.ArrayList(Placement) = .empty,
    out: *mesh.Mesh,
    names: std.AutoHashMapUnmanaged(u64, Str) = .empty,
    steps: usize = 0,
    work: u64 = 0,

    const List = enum { rep, definition, dependent, relation, style, override, mapped, exact, facets, wire };

    const kinds = std.StaticStringMap(List).initComptime(.{
        .{ "SHAPE_DEFINITION_REPRESENTATION", .definition },
        .{ "CONTEXT_DEPENDENT_SHAPE_REPRESENTATION", .dependent },
        .{ "SHAPE_REPRESENTATION_RELATIONSHIP", .relation },
        .{ "REPRESENTATION_RELATIONSHIP", .relation },
        .{ "REPRESENTATION_RELATIONSHIP_WITH_TRANSFORMATION", .relation },
        .{ "STYLED_ITEM", .style },
        .{ "OVER_RIDING_STYLED_ITEM", .override },
        .{ "MAPPED_ITEM", .mapped },
        .{ "MANIFOLD_SOLID_BREP", .exact },
        .{ "BREP_WITH_VOIDS", .exact },
        .{ "FACETED_BREP", .exact },
        .{ "SHELL_BASED_SURFACE_MODEL", .exact },
        .{ "FACE_BASED_SURFACE_MODEL", .exact },
        .{ "TESSELLATED_SOLID", .facets },
        .{ "TESSELLATED_SHELL", .facets },
        .{ "GEOMETRIC_CURVE_SET", .wire },
    });

    fn index(m: *Model) Error!void {
        var s: Scanner = .{ .bytes = m.bytes };
        while (s.peek() != 0) {
            if (s.bytes[s.i] == '#') {
                s.i += 1;
                if (s.integer()) |id| if (s.take('=')) {
                    s.space();
                    try m.offsets.put(m.arena, id, s.i);
                    if (s.peek() == '(') {
                        const from = s.i;
                        // Which types a combined instance has takes
                        // parsing it, and a broken one is just skipped.
                        if (m.entity(id)) |e| {
                            for (e.parts) |p| if (kinds.get(p.name)) |kind| {
                                try m.lists.getPtr(kind).append(m.arena, id);
                                break;
                            };
                        } else |err| if (err == error.OutOfMemory) return err;
                        s.i = from;
                    } else {
                        const name = s.word();
                        if (kinds.get(name)) |kind|
                            try m.lists.getPtr(kind).append(m.arena, id)
                        else if (std.mem.endsWith(u8, name, "SHAPE_REPRESENTATION"))
                            try m.lists.getPtr(.rep).append(m.arena, id);
                    }
                };
            } else if (s.bytes[s.i] == ';') {
                s.i += 1;
                continue;
            }
            s.statement();
        }
        if (m.offsets.count() == 0) return error.InvalidCad;
    }

    fn entity(m: *Model, id: u64) Error!Entity {
        if (m.parsed.get(id)) |e| return e;
        var s: Scanner = .{ .bytes = m.bytes, .i = m.offsets.get(id) orelse return error.InvalidCad };
        const e = try s.entity(m.arena);
        try m.parsed.put(m.arena, id, e);
        return e;
    }

    fn follow(m: *Model, v: Value) Error!Entity {
        return if (v == .ref) m.entity(v.ref) else error.InvalidCad;
    }

    // Structure

    fn root(m: *Model, id: u64) u64 {
        var at = id;
        while (m.same.get(at)) |up| {
            if (up == at) break;
            // Halving the path keeps long chains cheap.
            const over = m.same.get(up) orelse up;
            m.same.putAssumeCapacity(at, over);
            at = up;
        }
        return at;
    }

    fn unite(m: *Model, a: u64, b: u64) Error!void {
        try m.same.ensureUnusedCapacity(m.arena, 2);
        for ([2]u64{ a, b }) |id| if (!m.same.contains(id)) m.same.putAssumeCapacity(id, id);
        m.same.putAssumeCapacity(m.root(a), m.root(b));
    }

    /// Everything `parse` learns before drawing, tolerating statements
    /// that don't make sense: they only lose what they describe.
    fn link(m: *Model) Error!void {
        var defined: std.AutoHashMapUnmanaged(u64, u64) = .empty;
        for (m.lists.get(.definition).items) |id| {
            const product, const rep = m.definition(id) catch |err| if (soft(err)) continue else return err;
            const got = try defined.getOrPut(m.arena, product);
            if (got.found_existing) try m.unite(got.value_ptr.*, rep) else got.value_ptr.* = rep;
        }
        var placing: std.AutoHashMapUnmanaged(u64, void) = .empty;
        for (m.lists.get(.dependent).items) |id| {
            const e = m.entity(id) catch |err| if (soft(err)) continue else return err;
            if (e.arg(0) == .ref) try placing.put(m.arena, e.arg(0).ref, {});
        }
        for (m.lists.get(.relation).items) |id| {
            const e = m.entity(id) catch |err| if (soft(err)) continue else return err;
            if (placing.contains(id) or e.is("REPRESENTATION_RELATIONSHIP_WITH_TRANSFORMATION")) continue;
            const pair = related(e) orelse continue;
            if (try m.isShape(pair[0]) and try m.isShape(pair[1])) try m.unite(pair[0], pair[1]);
        }
        // Use the final equivalence classes: a product often points to
        // an empty representation linked to a separate BREP representation.
        for (m.lists.get(.definition).items) |id| {
            const product, const rep = m.definition(id) catch |err| if (soft(err)) continue else return err;
            const name = m.productName(product) catch |err| if (soft(err)) continue else return err;
            if (name) |n| try m.names.put(m.arena, m.root(rep), n);
        }
        for (m.lists.get(.dependent).items) |id| m.nest(id, &defined) catch |err| if (!soft(err)) return err;
        for (m.lists.get(.relation).items) |id| {
            if (placing.contains(id)) continue;
            m.place(id, false) catch |err| if (!soft(err)) return err;
        }
        for (m.lists.get(.mapped).items) |id| {
            const rep = m.mappedRep(m.entity(id) catch |err| if (soft(err)) continue else return err) catch |err| if (soft(err)) continue else return err;
            try m.contained.put(m.arena, m.root(rep), {});
        }
        for (m.lists.get(.rep).items) |id| {
            const got = try m.members.getOrPutValue(m.arena, m.root(id), .empty);
            try got.value_ptr.append(m.arena, id);
        }
        for ([2]List{ .style, .override }) |list| for (m.lists.get(list).items) |id| {
            const e = m.entity(id) catch |err| if (soft(err)) continue else return err;
            const styles = e.get("STYLED_ITEM", 1, 0);
            const target = e.get("STYLED_ITEM", 1, 1);
            if (target != .ref) continue;
            var budget: usize = 400;
            // A curve style beside a surface style is for its edges.
            const color = (try m.colorIn(styles, true, 0, &budget)) orelse (try m.colorIn(styles, false, 0, &budget)) orelse continue;
            try m.colors.put(m.arena, target.ref, color);
        };
    }

    fn definition(m: *Model, id: u64) Error!struct { u64, u64 } {
        const e = try m.entity(id);
        const described = try m.follow(e.arg(0));
        const product = described.arg(2);
        const rep = e.arg(1);
        if (product != .ref or rep != .ref) return error.InvalidCad;
        return .{ product.ref, rep.ref };
    }

    fn productName(m: *Model, id: u64) Error!?Str {
        const def = try m.entity(id);
        const formation = try m.follow(def.get("PRODUCT_DEFINITION", 0, 2));
        const product = try m.follow(formation.get("PRODUCT_DEFINITION_FORMATION", 0, 2));
        if (!product.is("PRODUCT")) return null;
        return label(product.get("PRODUCT", 0, 1)) orelse label(product.get("PRODUCT", 0, 0));
    }

    fn isShape(m: *Model, id: u64) Error!bool {
        const e = m.entity(id) catch |err| return if (soft(err)) false else err;
        for (e.parts) |p| if (std.mem.endsWith(u8, p.name, "SHAPE_REPRESENTATION")) return true;
        return false;
    }

    fn related(e: Entity) ?[2]u64 {
        const a = e.get("REPRESENTATION_RELATIONSHIP", 0, 2);
        const b = e.get("REPRESENTATION_RELATIONSHIP", 0, 3);
        return if (a == .ref and b == .ref) .{ a.ref, b.ref } else null;
    }

    /// A component of an assembly. The usage says which side is inside
    /// the other, since files disagree about the order.
    fn nest(m: *Model, id: u64, defined: *std.AutoHashMapUnmanaged(u64, u64)) Error!void {
        const e = try m.entity(id);
        if (e.arg(0) != .ref) return error.InvalidCad;
        const pair = related(try m.entity(e.arg(0).ref)) orelse return error.InvalidCad;
        var second = false;
        if (m.follow(e.arg(1))) |described| {
            if (m.follow(described.arg(2))) |usage| {
                const parent = usage.get("PRODUCT_DEFINITION_RELATIONSHIP", 0, 3);
                const child = usage.get("PRODUCT_DEFINITION_RELATIONSHIP", 0, 4);
                const inner = if (child == .ref) defined.get(child.ref) else null;
                const outer = if (parent == .ref) defined.get(parent.ref) else null;
                if (inner) |r| second = m.root(r) == m.root(pair[1]) and m.root(r) != m.root(pair[0]);
                if (outer) |r| second = second or (m.root(r) == m.root(pair[0]) and m.root(r) != m.root(pair[1]));
            } else |err| if (!soft(err)) return err;
        } else |err| if (!soft(err)) return err;
        try m.place(e.arg(0).ref, second);
    }

    fn place(m: *Model, id: u64, second: bool) Error!void {
        const e = try m.entity(id);
        const pair = related(e) orelse return error.InvalidCad;
        if (!try m.isShape(pair[0]) or !try m.isShape(pair[1])) return;
        const child = pair[@intFromBool(second)];
        const parent = pair[@intFromBool(!second)];
        if (m.root(child) == m.root(parent)) return;
        var at: Affine = .{};
        if (e.part("REPRESENTATION_RELATIONSHIP_WITH_TRANSFORMATION")) |args| {
            const op = try m.follow(args[if (args.len == 0) return error.InvalidCad else args.len - 1]);
            if (op.is("ITEM_DEFINED_TRANSFORMATION")) {
                // The first item belongs to the first representation.
                const inner = op.arg(if (second) 3 else 2);
                const outer = op.arg(if (second) 2 else 3);
                at = (try m.pose(outer, (try m.units(parent)).length)).after(.intoFrame(try m.placementOf(inner, (try m.units(child)).length)));
            } else at = try m.pose(args[args.len - 1], (try m.units(parent)).length);
        } else if (!e.is("SHAPE_REPRESENTATION_RELATIONSHIP") and !e.is("REPRESENTATION_RELATIONSHIP")) return;
        const got = try m.children.getOrPutValue(m.arena, m.root(parent), .empty);
        try got.value_ptr.append(m.arena, .{ .relation = id, .rep = child, .at = at, .color = m.colors.get(id) });
        try m.contained.put(m.arena, m.root(child), {});
    }

    fn mappedRep(m: *Model, e: Entity) Error!u64 {
        const map = try m.follow(e.get("MAPPED_ITEM", 1, 0));
        const rep = map.arg(1);
        return if (rep == .ref) rep.ref else error.InvalidCad;
    }

    fn placementOf(m: *Model, v: Value, scale: f64) Error!Frame {
        const e = try m.follow(v);
        if (!e.is("AXIS2_PLACEMENT_3D")) return error.UnsupportedCad;
        var f = try m.axes(e);
        f.o = mesh.mul(f.o, scale);
        return f;
    }

    /// Where a transformation's target puts things, scaling included.
    fn pose(m: *Model, v: Value, scale: f64) Error!Affine {
        const e = try m.follow(v);
        if (e.is("AXIS2_PLACEMENT_3D")) return .outOf(try m.placementOf(v, scale));
        for (e.parts) |p| if (std.mem.startsWith(u8, p.name, "CARTESIAN_TRANSFORMATION_OPERATOR")) {
            const base = e.part("CARTESIAN_TRANSFORMATION_OPERATOR");
            const args = base orelse p.args;
            const at = if (base != null) args.len -| 4 else args.len -| 5;
            if (args.len < at + 4) return error.InvalidCad;
            const third = if (base != null) e.get("CARTESIAN_TRANSFORMATION_OPERATOR_3D", 0, 0) else if (at + 4 < args.len) args[at + 4] else .none;
            const x: ?Vec = if (args[at] == .ref) try m.triple(args[at]) else null;
            const y: ?Vec = if (args[at + 1] == .ref) try m.triple(args[at + 1]) else null;
            const z: ?Vec = if (third == .ref) try m.triple(third) else if (x != null and y != null) mesh.cross(x.?, y.?) else null;
            var f: Frame = .init(mesh.mul(try m.triple(args[at + 2]), scale), z, x);
            if (y) |want| if (mesh.dot(f.y, want) < 0) {
                f.y = mesh.mul(f.y, -1);
            };
            const k = if (number(args[at + 3])) |n| (if (n > 0) n else 1) else 1;
            return Affine.outOf(f).after(.scaling(k));
        };
        return error.UnsupportedCad;
    }

    fn units(m: *Model, rep: u64) Error!Units {
        var out: Units = .{};
        const e = try m.entity(rep);
        const context = m.follow(e.get("REPRESENTATION", 0, 2)) catch |err| return if (soft(err)) out else err;
        const args = context.part("GLOBAL_UNIT_ASSIGNED_CONTEXT") orelse return out;
        const list = args[if (args.len == 0) return out else args.len - 1];
        if (list != .list) return out;
        for (list.list[0..@min(list.list.len, 16)]) |v| {
            const kind, const factor = m.unit(v, 0) catch |err| if (soft(err)) continue else return err;
            if (!(factor > 1e-9 and factor < 1e9)) continue;
            switch (kind) {
                .length => out.length = factor,
                .angle => out.angle = factor,
                .other => {},
            }
        }
        return out;
    }

    const Kind = enum { length, angle, other };

    fn unit(m: *Model, v: Value, depth: usize) Error!struct { Kind, f64 } {
        if (depth > 4) return error.InvalidCad;
        const e = try m.follow(v);
        const kind: Kind = if (e.is("LENGTH_UNIT")) .length else if (e.is("PLANE_ANGLE_UNIT")) .angle else .other;
        if (e.part("SI_UNIT")) |args| {
            const metric: f64 = if (kind == .length) 1000 else 1;
            // The type alone names its base unit; this checks for it.
            const name = args[if (args.len == 0) return error.InvalidCad else args.len - 1];
            if (kind == .other and name == .word) {
                if (std.mem.eql(u8, name.word, "METRE")) return .{ .length, 1000 * prefix(args) };
                if (std.mem.eql(u8, name.word, "RADIAN")) return .{ .angle, prefix(args) };
            }
            return .{ kind, metric * prefix(args) };
        }
        const args = e.part("CONVERSION_BASED_UNIT") orelse return error.UnsupportedCad;
        const measure = try m.follow(if (args.len > 0) args[args.len - 1] else .none);
        var factor: ?f64 = null;
        var base: Value = .none;
        for (measure.parts) |p| for (p.args) |x| {
            if (number(x)) |n| factor = n;
            if (x == .ref) base = x;
        };
        const under = try m.unit(base, depth + 1);
        return .{ if (kind == .other) under[0] else kind, (factor orelse return error.InvalidCad) * under[1] };
    }

    fn prefix(args: []const Value) f64 {
        const names = std.StaticStringMap(f64).initComptime(.{
            .{ "EXA", 1e18 },   .{ "PETA", 1e15 },  .{ "TERA", 1e12 }, .{ "GIGA", 1e9 },   .{ "MEGA", 1e6 },
            .{ "KILO", 1e3 },   .{ "HECTO", 1e2 },  .{ "DECA", 1e1 },  .{ "DECI", 1e-1 },  .{ "CENTI", 1e-2 },
            .{ "MILLI", 1e-3 }, .{ "MICRO", 1e-6 }, .{ "NANO", 1e-9 }, .{ "PICO", 1e-12 },
        });
        return if (args.len > 1 and args[args.len - 2] == .word) names.get(args[args.len - 2].word) orelse 1 else 1;
    }

    /// The first colour among the styles `v` leads to.
    fn colorIn(m: *Model, v: Value, faces: bool, depth: usize, budget: *usize) Error!?Color {
        if (depth > 40 or budget.* == 0) return null;
        budget.* -= 1;
        switch (v) {
            .list => |l| for (l) |x| if (try m.colorIn(x, faces, depth + 1, budget)) |c| return c,
            .typed => |p| return m.colorIn(.{ .list = p.args }, faces, depth + 1, budget),
            .ref => |id| {
                const e = m.entity(id) catch |err| return if (soft(err)) null else err;
                if (faces and (e.is("CURVE_STYLE") or e.is("POINT_STYLE") or e.is("SURFACE_STYLE_BOUNDARY") or e.is("SURFACE_STYLE_PARAMETER_LINE"))) return null;
                if (e.part("COLOUR_RGB") != null) {
                    var out: Color = undefined;
                    for (&out, 0..) |*o, i| o.* = @intFromFloat(@round(255 * std.math.clamp(number(e.get("COLOUR_RGB", 1, i)) orelse 0, 0, 1)));
                    return out;
                }
                if (e.is("DRAUGHTING_PRE_DEFINED_COLOUR") or e.is("PRE_DEFINED_COLOUR")) {
                    const names = std.StaticStringMap(Color).initComptime(.{
                        .{ "red", .{ 255, 0, 0 } },      .{ "green", .{ 0, 255, 0 } },     .{ "blue", .{ 0, 0, 255 } },
                        .{ "yellow", .{ 255, 255, 0 } }, .{ "magenta", .{ 255, 0, 255 } }, .{ "cyan", .{ 0, 255, 255 } },
                        .{ "black", .{ 0, 0, 0 } },      .{ "white", .{ 255, 255, 255 } },
                    });
                    for (e.parts) |p| for (p.args) |x| if (x == .string) if (names.get(x.string)) |c| return c;
                    return null;
                }
                for (e.parts) |p| if (try m.colorIn(.{ .list = p.args }, faces, depth + 1, budget)) |c| return c;
            },
            else => {},
        }
        return null;
    }

    fn walk(m: *Model) Error!void {
        for (m.lists.get(.rep).items) |id| {
            if (m.root(id) != id or m.contained.contains(id)) continue;
            try m.visit(id, .{}, null, 0, null, id);
        }
        // Without usable product structure, whatever geometry there is
        // still shows, in place.
        if (m.placements.items.len == 0) {
            for (m.lists.get(.rep).items) |id| {
                if (m.root(id) == id) try m.visit(id, .{}, null, 0, null, id);
            }
        }
        if (m.placements.items.len == 0) for ([_]List{ .exact, .facets, .wire }) |list| {
            for (m.lists.get(list).items) |id| try m.item(.{ .ref = id }, .{}, .{}, null, 0, null);
        };
        if (m.placements.items.len == 0) return error.InvalidCad;
    }

    fn visit(m: *Model, rep: u64, at: Affine, inherited: ?Color, depth: usize, parent: ?*Branch, entity_id: u64) Error!void {
        const group = m.root(rep);
        if (depth > max_nesting or m.walking.contains(group)) return;
        try m.walking.put(m.arena, group, {});
        defer _ = m.walking.remove(group);
        try m.step();
        const alone = [1]u64{rep};
        const reps: []const u64 = if (m.members.get(group)) |l| l.items else &alone;
        var branch: Branch = .{ .parent = parent, .entity = entity_id, .name = m.names.get(group) };
        for (reps) |id| {
            const e = m.entity(id) catch |err| if (soft(err)) continue else return err;
            if (branch.name == null) branch.name = label(e.get("REPRESENTATION", 0, 0));
            const items = e.get("REPRESENTATION", 0, 1);
            if (items != .list) continue;
            const u = try m.units(id);
            const color = m.colors.get(id) orelse inherited;
            for (items.list) |v| try m.item(v, u, at, color, depth, &branch);
        }
        if (m.children.get(group)) |l| for (l.items) |c| try m.visit(c.rep, at.after(c.at), c.color orelse inherited, depth + 1, &branch, c.relation);
    }

    fn step(m: *Model) Error!void {
        return m.charge(1);
    }

    /// Honest files take work in proportion to their size, even though
    /// a small one can ask for any amount by reusing what it has.
    fn charge(m: *Model, n: usize) Error!void {
        m.steps += n;
        if (m.steps > 2_000_000 + m.bytes.len) return error.CadTooLarge;
    }

    fn item(m: *Model, v: Value, u: Units, at: Affine, inherited: ?Color, depth: usize, branch: ?*Branch) Error!void {
        try m.step();
        if (v != .ref) return;
        const e = m.entity(v.ref) catch |err| return if (soft(err)) {} else err;
        const color = m.colors.get(v.ref) orelse inherited;
        if (e.is("MAPPED_ITEM")) {
            const rep = m.mappedRep(e) catch |err| return if (soft(err)) {} else err;
            const local = m.mapping(e, rep, u) catch |err| if (soft(err)) Affine{} else return err;
            return m.visit(rep, at.after(local), color, depth + 1, branch, v.ref);
        }
        const class = try m.classOf(e, 0);
        if (class == .none) return;
        if (m.placements.items.len >= max_placements) return error.CadTooLarge;
        const name = label(e.get("REPRESENTATION_ITEM", 0, 0));
        const owner = if (branch) |b| try b.publish(m) else try m.node(null, v.ref, name);
        try m.placements.append(m.arena, .{ .owner = owner, .item = v.ref, .class = class, .units = u, .at = at, .color = color });
    }

    /// Root representation (or loose item), then each relationship or
    /// mapped item on the path. Reusing a subassembly reuses its internal
    /// entity numbers, but not the path leading to them.
    fn node(m: *Model, parent: ?u32, entity_id: u64, name: ?Str) Error!u32 {
        const c = &m.out.catalog;
        const up = if (parent) |i| c.nodes.items[i].id else null;
        const id = if (up) |path| try std.fmt.allocPrint(m.arena, "{s}/{d}", .{ path, entity_id }) else try std.fmt.allocPrint(m.arena, "step:{d}", .{entity_id});
        const raw = name orelse id;
        const text = if (std.mem.indexOf(u8, raw, "''") != null) try std.mem.replaceOwned(u8, m.arena, raw, "''", "'") else raw;
        try c.node(m.out.gpa, id, text, up);
        return c.current.?;
    }

    fn select(m: *Model) Error!void {
        const c = &m.out.catalog;
        // A multi-body representation also exposes its individual items.
        const first = try m.arena.alloc(?u64, c.nodes.items.len);
        @memset(first, null);
        const multiple = try m.arena.alloc(bool, first.len);
        @memset(multiple, false);
        for (m.placements.items) |p| {
            if (first[p.owner]) |id| multiple[p.owner] = multiple[p.owner] or id != p.item;
            first[p.owner] = p.item;
        }
        for (m.placements.items) |*p| {
            const n = c.nodes.items[p.owner];
            if (!multiple[p.owner] and !std.mem.eql(u8, n.name, n.id)) continue;
            const name = label((try m.entity(p.item)).get("REPRESENTATION_ITEM", 0, 0));
            // Keep a named solid under an anonymous representation. Do not
            // give the parent its first solid’s name: that would select siblings.
            if (multiple[p.owner] or name != null) p.owner = try m.node(p.owner, p.item, name);
        }

        const selected = try m.arena.alloc(bool, c.nodes.items.len);
        if (m.out.pose.select) |wanted| {
            const exact = c.ids.get(wanted);
            for (c.nodes.items, 0..) |n, i| {
                const inherited = if (n.parent) |up| selected[c.ids.get(up).?] else false;
                selected[i] = inherited or (if (exact) |idx| i == idx else std.mem.eql(u8, n.name, wanted));
            }
        } else @memset(selected, true);

        // Keep the original coincident-item suppression, but only after
        // selection so even a coincident instance can be isolated.
        var placed: std.AutoHashMapUnmanaged(struct { u64, [13]u64 }, void) = .empty;
        var kept: usize = 0;
        for (m.placements.items) |p| {
            if (!selected[p.owner]) continue;
            const at = p.at;
            const bits: [13]u64 = @bitCast([_]f64{p.units.length} ++ at.x ++ at.y ++ at.z ++ at.o);
            if ((try placed.getOrPut(m.arena, .{ p.item, bits })).found_existing) continue;
            m.placements.items[kept] = p;
            kept += 1;
        }
        m.placements.items.len = kept;
        if (kept == 0) return error.InvalidCad;
    }

    fn mapping(m: *Model, e: Entity, rep: u64, u: Units) Error!Affine {
        const map = try m.follow(e.get("MAPPED_ITEM", 1, 0));
        const to = try m.pose(e.get("MAPPED_ITEM", 1, 1), u.length);
        return to.after(.intoFrame(try m.placementOf(map.arg(0), (try m.units(rep)).length)));
    }

    fn classOf(m: *Model, e: Entity, depth: usize) Error!Class {
        const names = std.StaticStringMap(Class).initComptime(.{
            .{ "MANIFOLD_SOLID_BREP", .exact },               .{ "BREP_WITH_VOIDS", .exact },
            .{ "FACETED_BREP", .exact },                      .{ "SHELL_BASED_SURFACE_MODEL", .exact },
            .{ "FACE_BASED_SURFACE_MODEL", .exact },          .{ "CLOSED_SHELL", .exact },
            .{ "OPEN_SHELL", .exact },                        .{ "ORIENTED_CLOSED_SHELL", .exact },
            .{ "ORIENTED_OPEN_SHELL", .exact },               .{ "CONNECTED_FACE_SET", .exact },
            .{ "ADVANCED_FACE", .exact },                     .{ "FACE_SURFACE", .exact },
            .{ "RECTANGULAR_TRIMMED_SURFACE", .exact },       .{ "CURVE_BOUNDED_SURFACE", .exact },
            .{ "B_SPLINE_SURFACE", .exact },                  .{ "B_SPLINE_SURFACE_WITH_KNOTS", .exact },
            .{ "TESSELLATED_SOLID", .facets },                .{ "TESSELLATED_SHELL", .facets },
            .{ "TESSELLATED_GEOMETRIC_SET", .facets },        .{ "TRIANGULATED_FACE", .facets },
            .{ "COMPLEX_TRIANGULATED_FACE", .facets },        .{ "TRIANGULATED_SURFACE_SET", .facets },
            .{ "COMPLEX_TRIANGULATED_SURFACE_SET", .facets }, .{ "EDGE_BASED_WIREFRAME_MODEL", .wire },
            .{ "SHELL_BASED_WIREFRAME_MODEL", .wire },        .{ "TESSELLATED_CURVE_SET", .wire },
            .{ "TRIMMED_CURVE", .wire },                      .{ "COMPOSITE_CURVE", .wire },
            .{ "POLYLINE", .wire },                           .{ "CIRCLE", .wire },
            .{ "ELLIPSE", .wire },                            .{ "B_SPLINE_CURVE", .wire },
            .{ "B_SPLINE_CURVE_WITH_KNOTS", .wire },
        });
        for (e.parts) |p| if (names.get(p.name)) |c| return c;
        if (depth == 0 and (e.is("GEOMETRIC_SET") or e.is("GEOMETRIC_CURVE_SET"))) {
            var best: Class = .none;
            const list = e.arg(1);
            if (list == .list) for (list.list) |v| {
                const member = m.follow(v) catch |err| if (soft(err)) continue else return err;
                const c = try m.classOf(member, 1);
                if (@backingInt(c) > @backingInt(best)) best = c;
            };
            return best;
        }
        return .none;
    }

    // Drawing

    fn draw(m: *Model, out: *mesh.Mesh) Error!void {
        var best: Class = .none;
        for (m.placements.items) |p| if (@backingInt(p.class) > @backingInt(best)) {
            best = p.class;
        };
        // Representations of the same item differ only in angle units,
        // and then never within one file worth mentioning.
        var shapes: std.AutoArrayHashMapUnmanaged(u64, Shape) = .empty;
        var whole: Box = .{};
        for (m.placements.items) |p| {
            if (p.class != best) continue;
            const got = try shapes.getOrPut(m.arena, p.item);
            if (!got.found_existing) {
                got.value_ptr.* = .{ .m = m, .units = p.units };
                try got.value_ptr.read(p.item);
            }
            const box = got.value_ptr.box;
            if (box.empty()) continue;
            const at = p.at.after(.scaling(p.units.length));
            for (0..8) |i| whole.include(at.apply(.{ box.lo_hi[i & 1][0], box.lo_hi[i >> 1 & 1][1], box.lo_hi[i >> 2][2] }));
        }
        // Many copies of a detailed part can pass the renderer's limit
        // where coarser facets, which nobody would see, stay under it.
        const fit = for ([_]f64{ 1, 8 }) |coarse| {
            var total: usize = 0;
            for (shapes.values()) |*s| {
                const size = s.box.size();
                var tol: brep.Tolerance = .of(size, whole.size() / @max(1e-300, s.units.length));
                tol.chord *= coarse;
                tol.fine *= coarse;
                try s.build(tol);
            }
            for (m.placements.items) |p| if (p.class == best) {
                const b = &shapes.getPtr(p.item).?.b;
                total += @max(b.triangles.items.len, b.lines.items.len);
            };
            if (total <= mesh.max_triangles) break true;
        } else false;
        if (!fit) return error.CadTooLarge;

        var faces: usize = 0;
        var failed: usize = 0;
        for (shapes.values()) |s| {
            faces += s.b.faces;
            failed += s.b.failed;
        }
        if (faces > 0 and failed * 2 > faces) return error.InvalidCad;

        var drawn = false;
        for (m.placements.items) |p| {
            if (p.class != best) continue;
            // Edges keep the renderer's own colour unless they're all
            // there is.
            out.catalog.current = p.owner;
            const lines = if (best == .wire) p.color else null;
            if (try shapes.getPtr(p.item).?.b.emit(out, p.at.after(.scaling(p.units.length)), p.color, lines)) drawn = true;
        }
        if (!drawn) return error.InvalidCad;
        out.skipped_faces = failed;
    }

    // Geometry

    fn triple(m: *Model, v: Value) Error!Vec {
        const e = try m.follow(v);
        // Points and directions keep their numbers in the only list.
        for (e.parts) |p| for (p.args) |x| if (x == .list) return coordinates(x);
        return error.InvalidCad;
    }

    fn axes(m: *Model, e: Entity) Error!Frame {
        const z: ?Vec = if (e.arg(2) == .ref) try m.triple(e.arg(2)) else null;
        const x: ?Vec = if (e.arg(3) == .ref) try m.triple(e.arg(3)) else null;
        return .init(try m.triple(e.arg(1)), z, x);
    }

    fn triples(m: *Model, v: Value) Error![]Vec {
        if (v != .list) return error.InvalidCad;
        try m.charge(v.list.len);
        const out = try m.arena.alloc(Vec, v.list.len);
        for (out, v.list) |*o, x| o.* = try m.triple(x);
        return out;
    }

    fn curve(m: *Model, v: Value, u: Units, depth: usize) Error!Curve {
        if (depth > 12) return error.InvalidCad;
        try m.step();
        const e = try m.follow(v);
        const a = m.arena;
        if (e.is("LINE")) {
            const along = try m.follow(e.arg(2));
            const d = mesh.mul(mesh.unit(try m.triple(along.arg(1))), number(along.arg(2)) orelse 1);
            if (!(mesh.dot(d, d) > 0)) return error.InvalidCad;
            return .{ .line = .{ .o = try m.triple(e.arg(1)), .d = d } };
        }
        if (e.is("CIRCLE") or e.is("ELLIPSE") or e.is("HYPERBOLA") or e.is("PARABOLA")) {
            const f = try m.axes(try m.follow(e.arg(1)));
            const p = try positive(e.arg(2));
            if (e.is("PARABOLA")) return .{ .parabola = .{ .f = f, .a = p, .b = p } };
            const q = if (e.is("CIRCLE")) p else try positive(e.arg(3));
            const c: brep.Conic = .{ .f = f, .a = p, .b = q };
            return if (e.is("HYPERBOLA")) .{ .hyperbola = c } else .{ .ellipse = c };
        }
        for (e.parts) |p| if (std.mem.eql(u8, p.name, "SURFACE_CURVE") or std.mem.eql(u8, p.name, "SEAM_CURVE") or
            std.mem.eql(u8, p.name, "INTERSECTION_CURVE") or std.mem.eql(u8, p.name, "BOUNDED_SURFACE_CURVE"))
            return m.curve(e.get("SURFACE_CURVE", 1, 0), u, depth + 1);
        if (e.is("POLYLINE")) return .poly(try m.triples(e.get("POLYLINE", 1, 0)));
        if (e.is("TRIMMED_CURVE")) {
            const under = try m.curve(e.get("TRIMMED_CURVE", 1, 0), u, depth + 1);
            const forward = truth(e.get("TRIMMED_CURVE", 1, 3));
            var t: [2]f64 = undefined;
            for (&t, 1..) |*o, i| o.* = try m.trim(under, e.get("TRIMMED_CURVE", 1, i), u);
            if (under == .ellipse) {
                if (forward) {
                    t[1] = t[0] + @mod(t[1] - t[0], std.math.tau);
                    if (t[1] - t[0] < 1e-9) t[1] = t[0] + std.math.tau;
                } else {
                    t[0] = t[1] + @mod(t[0] - t[1], std.math.tau);
                    if (t[0] - t[1] < 1e-9) t[0] = t[1] + std.math.tau;
                }
            }
            if (t[0] == t[1]) return error.InvalidCad;
            return .trim(a, under, t[0], t[1]);
        }
        for (e.parts) |p| if (std.mem.indexOf(u8, p.name, "COMPOSITE_CURVE") != null or std.mem.endsWith(u8, p.name, "BOUNDARY_CURVE")) {
            const list = e.get("COMPOSITE_CURVE", 1, 0);
            if (list != .list or list.list.len == 0) return error.InvalidCad;
            const pieces = try a.alloc(Curve.Piece, list.list.len);
            for (pieces, list.list) |*o, x| {
                const s = try m.follow(x);
                o.* = .{ .curve = try m.curve(s.get("COMPOSITE_CURVE_SEGMENT", 0, 2), u, depth + 1), .back = !truth(s.get("COMPOSITE_CURVE_SEGMENT", 0, 1)) };
            }
            return .join(pieces);
        };
        if (e.is("CURVE_REPLICA")) {
            const under = try m.curve(e.arg(1), u, depth + 1);
            return under.moved(a, try m.pose(e.arg(2), 1));
        }
        const simple = e.parts.len == 1;
        const uneven = e.part("B_SPLINE_CURVE_WITH_KNOTS");
        if (!simple and !e.is("B_SPLINE_CURVE")) return error.UnsupportedCad;
        if (simple and uneven == null and spacingOf(e) == null) return error.UnsupportedCad;
        const degree = brep.count(number(e.get("B_SPLINE_CURVE", 1, 0)) orelse 0, 1000);
        const points = try m.triples(e.get("B_SPLINE_CURVE", 1, 1));
        const knots = if (uneven != null)
            try m.expand(e.get("B_SPLINE_CURVE_WITH_KNOTS", 6, 0), e.get("B_SPLINE_CURVE_WITH_KNOTS", 6, 1), points.len, degree)
        else
            try m.implied(spacingOf(e) orelse .uniform, points.len, degree);
        const weights = if (e.part("RATIONAL_B_SPLINE_CURVE")) |w| try m.numbers(if (w.len > 0) w[0] else .none) else null;
        return .{ .spline = try .init(a, degree, knots, points, weights) };
    }

    fn trim(m: *Model, c: Curve, v: Value, u: Units) Error!f64 {
        if (v != .list) return error.InvalidCad;
        for (v.list) |x| if (number(x)) |n| return if (c == .ellipse) n * u.angle else n;
        for (v.list) |x| if (x == .ref) return c.locate(m.arena, try m.triple(x));
        return error.InvalidCad;
    }

    fn numbers(m: *Model, v: Value) Error![]f64 {
        if (v != .list) return error.InvalidCad;
        const out = try m.arena.alloc(f64, v.list.len);
        for (out, v.list) |*o, x| o.* = number(x) orelse return error.InvalidCad;
        return out;
    }

    const Spacing = enum { uniform, quasi, bezier };

    fn spacingOf(e: Entity) ?Spacing {
        for (e.parts) |p| {
            if (std.mem.startsWith(u8, p.name, "QUASI_UNIFORM_")) return .quasi;
            if (std.mem.startsWith(u8, p.name, "UNIFORM_")) return .uniform;
            if (std.mem.startsWith(u8, p.name, "BEZIER_")) return .bezier;
        }
        return null;
    }

    /// Knots written out from the distinct values and their repeats.
    fn expand(m: *Model, repeats: Value, values: Value, points: usize, degree: usize) Error![]f64 {
        const times = try m.numbers(repeats);
        const knots = try m.numbers(values);
        if (times.len != knots.len) return error.InvalidCad;
        const want = points + degree + 1;
        const out = try m.arena.alloc(f64, want);
        var n: usize = 0;
        for (times, knots) |t, k| {
            const r = brep.count(t, want + 1);
            if (r > want - n) return error.InvalidCad;
            @memset(out[n..][0..r], k);
            n += r;
        }
        return if (n == want) out else error.InvalidCad;
    }

    fn implied(m: *Model, spacing: Spacing, points: usize, degree: usize) Error![]f64 {
        if (degree == 0 or points <= degree) return error.InvalidCad;
        const out = try m.arena.alloc(f64, points + degree + 1);
        for (out, 0..) |*k, i| k.* = @floatFromInt(switch (spacing) {
            .uniform => i,
            .quasi => std.math.clamp(i, degree, points) - degree,
            .bezier => if (i == 0) 0 else @min((i - 1) / degree, (points - 1) / degree),
        });
        return out;
    }

    fn surface(m: *Model, v: Value, u: Units, depth: usize) Error!Surface {
        if (depth > 8) return error.InvalidCad;
        try m.step();
        const e = try m.follow(v);
        const a = m.arena;
        const Quadric = enum { PLANE, CYLINDRICAL_SURFACE, CONICAL_SURFACE, SPHERICAL_SURFACE, TOROIDAL_SURFACE, DEGENERATE_TOROIDAL_SURFACE };
        if (std.meta.stringToEnum(Quadric, e.parts[0].name)) |kind| {
            const f = try m.axes(try m.follow(e.arg(1)));
            switch (kind) {
                .PLANE => return .plane(f),
                .CYLINDRICAL_SURFACE => return .cylinder(f, try positive(e.arg(2))),
                .SPHERICAL_SURFACE => return .sphere(f, try positive(e.arg(2))),
                .TOROIDAL_SURFACE, .DEGENERATE_TOROIDAL_SURFACE => return .torus(f, try positive(e.arg(2)), try positive(e.arg(3))),
                .CONICAL_SURFACE => {
                    const angle = (number(e.arg(3)) orelse return error.InvalidCad) * u.angle;
                    if (!(@abs(angle) < 1.5707)) return error.InvalidCad;
                    return .cone(f, @max(0, number(e.arg(2)) orelse 0), @tan(angle));
                },
            }
        }
        if (e.is("SURFACE_OF_LINEAR_EXTRUSION")) {
            const along = try m.follow(e.arg(2));
            const s: Surface = try .extrude(a, try m.curve(e.arg(1), u, depth + 1), mesh.unit(try m.triple(along.arg(1))));
            return s.simplify(a);
        }
        if (e.is("SURFACE_OF_REVOLUTION")) {
            const axis = try m.follow(e.arg(2));
            const z: ?Vec = if (axis.arg(2) == .ref) try m.triple(axis.arg(2)) else null;
            const s: Surface = try .revolve(a, try m.curve(e.arg(1), u, depth + 1), .init(try m.triple(axis.arg(1)), z, null));
            return s.simplify(a);
        }
        if (e.is("OFFSET_SURFACE")) return .offset(a, try m.surface(e.arg(1), u, depth + 1), number(e.arg(2)) orelse 0);
        if (e.is("RECTANGULAR_TRIMMED_SURFACE") or e.is("CURVE_BOUNDED_SURFACE")) return m.surface(e.arg(1), u, depth + 1);
        if (e.is("SURFACE_REPLICA")) return (try m.surface(e.arg(1), u, depth + 1)).moved(a, try m.pose(e.arg(2), 1));
        const uneven = e.is("B_SPLINE_SURFACE_WITH_KNOTS");
        if (e.parts.len > 1 and !e.is("B_SPLINE_SURFACE")) return error.UnsupportedCad;
        if (e.parts.len == 1 and !uneven and spacingOf(e) == null) return error.UnsupportedCad;
        const name = "B_SPLINE_SURFACE";
        const degree = [2]usize{ brep.count(number(e.get(name, 1, 0)) orelse 0, 1000), brep.count(number(e.get(name, 1, 1)) orelse 0, 1000) };
        const rows = e.get(name, 1, 2);
        if (rows != .list or rows.list.len == 0 or rows.list[0] != .list) return error.InvalidCad;
        const n = [2]usize{ rows.list.len, rows.list[0].list.len };
        var points: std.ArrayList(Vec) = .empty;
        for (rows.list) |row| {
            if (row != .list or row.list.len != n[1]) return error.InvalidCad;
            try m.charge(row.list.len);
            for (row.list) |p| try points.append(a, try m.triple(p));
        }
        var weights: ?[]const f64 = null;
        if (e.part("RATIONAL_B_SPLINE_SURFACE")) |args| {
            if (args.len == 0 or args[0] != .list) return error.InvalidCad;
            var all: std.ArrayList(f64) = .empty;
            for (args[0].list) |row| try all.appendSlice(a, try m.numbers(row));
            weights = all.items;
        }
        var knots: [2][]const f64 = undefined;
        for (&knots, 0..) |*k, i| k.* = if (uneven)
            try m.expand(e.get("B_SPLINE_SURFACE_WITH_KNOTS", 8, i), e.get("B_SPLINE_SURFACE_WITH_KNOTS", 8, i + 2), n[i], degree[i])
        else
            try m.implied(spacingOf(e) orelse .uniform, n[i], degree[i]);
        return .spline(a, try .init(a, degree, knots, n, points.items, weights));
    }
};

/// One item in its own units: read first, so that its size and the
/// model's can set the tolerance, and then built.
const Shape = struct {
    m: *Model,
    units: Units,
    box: Box = .{},
    faces: std.ArrayList(Face) = .empty,
    edges: std.AutoArrayHashMapUnmanaged(Key, Edge) = .empty,
    surfaces: std.AutoHashMapUnmanaged(u64, ?Surface) = .empty,
    wires: std.ArrayList(struct { curve: Curve, color: ?Color }) = .empty,
    patches: std.ArrayList(struct { surface: Surface, color: ?Color }) = .empty,
    facets: std.ArrayList(Facets) = .empty,
    b: brep.Builder = undefined,

    /// An edge entity, or two points of a polygon.
    const Key = [2]u64;
    const Edge = struct {
        ends: [2]Vec,
        /// Entities of the vertices, which neighbouring edges share.
        ids: [2]u64,
        curve: Curve,
        forward: bool,
        built: u32 = undefined,
    };
    const Face = struct {
        surface: ?Surface,
        loops: []const []const brep.Use,
        sense: bool,
        outward: bool,
        color: ?Color,
    };
    const Facets = struct { points: []const Vec, triangles: []const [3]u32, lines: []const [2]u32, color: ?Color };

    fn read(s: *Shape, id: u64) Error!void {
        s.top(.{ .ref = id }, 0) catch |err| if (!soft(err)) return err;
    }

    fn top(s: *Shape, v: Value, depth: usize) Error!void {
        const m = s.m;
        const e = try m.follow(v);
        const color = m.colors.get(v.ref);
        if (e.is("MANIFOLD_SOLID_BREP") or e.is("BREP_WITH_VOIDS") or e.is("FACETED_BREP")) {
            try s.shell(e.get("MANIFOLD_SOLID_BREP", 1, 0), true, color, 0);
            const voids = e.get("BREP_WITH_VOIDS", 2, 0);
            if (voids == .list) for (voids.list) |x| try s.shell(x, true, color, 0);
            return;
        }
        if (e.is("SHELL_BASED_SURFACE_MODEL") or e.is("FACE_BASED_SURFACE_MODEL")) {
            const list = e.arg(1);
            if (list == .list) for (list.list) |x| try s.shell(x, true, color, 0);
            return;
        }
        if (e.is("GEOMETRIC_SET") or e.is("GEOMETRIC_CURVE_SET") or e.is("TESSELLATED_GEOMETRIC_SET")) {
            const list = e.get("TESSELLATED_GEOMETRIC_SET", 1, 0);
            if (depth < 4 and list == .list) for (list.list) |x| {
                try m.step();
                if (x == .ref) s.top(x, depth + 1) catch |err| if (!soft(err)) return err;
            };
            return;
        }
        if (e.is("ADVANCED_FACE") or e.is("FACE_SURFACE")) return s.face(v, true, null, 0);
        if (std.mem.endsWith(u8, e.parts[0].name, "SHELL") and !std.mem.startsWith(u8, e.parts[0].name, "TESS") or e.is("CONNECTED_FACE_SET")) return s.shell(v, true, null, 0);
        if (e.is("TESSELLATED_SOLID") or e.is("TESSELLATED_SHELL")) {
            const list = e.arg(1);
            if (list == .list) for (list.list) |x| {
                try m.step();
                if (x == .ref) s.facet(x, color) catch |err| if (!soft(err)) return err;
            };
            return;
        }
        for (e.parts) |p| if (std.mem.indexOf(u8, p.name, "TRIANGULATED") != null or std.mem.eql(u8, p.name, "TESSELLATED_CURVE_SET")) return s.facet(v, color);
        if (e.is("EDGE_BASED_WIREFRAME_MODEL") or e.is("SHELL_BASED_WIREFRAME_MODEL")) return s.frame(e.arg(1), color, 0);
        if (e.is("RECTANGULAR_TRIMMED_SURFACE") or e.is("B_SPLINE_SURFACE") or e.is("B_SPLINE_SURFACE_WITH_KNOTS")) return s.patch(v, color);
        if (e.is("CURVE_BOUNDED_SURFACE")) return s.bounded(v, e, color);
        const c = try m.curve(v, s.units, 0);
        if (c == .line) return;
        try s.wires.append(m.arena, .{ .curve = c, .color = color });
        const r = c.range();
        for (0..17) |i| s.box.include(c.at(r[0] + (r[1] - r[0]) * @as(f64, @floatFromInt(i)) / 16));
    }

    fn shell(s: *Shape, v: Value, outward: bool, inherited: ?Color, depth: usize) Error!void {
        const m = s.m;
        const e = m.follow(v) catch |err| return if (soft(err)) {} else err;
        const color = m.colors.get(v.ref) orelse inherited;
        if (e.is("ORIENTED_CLOSED_SHELL") or e.is("ORIENTED_OPEN_SHELL")) {
            if (depth > 4) return;
            return s.shell(e.arg(2), outward == truth(e.arg(3)), color, depth + 1);
        }
        const list = e.get("CONNECTED_FACE_SET", 1, 0);
        if (list != .list) return;
        for (list.list) |x| {
            try m.step();
            const before = s.faces.items.len;
            s.face(x, outward, color, 0) catch |err| if (!soft(err)) return err;
            // A face that can't be read still counts as one missing.
            if (s.faces.items.len == before) try s.faces.append(m.arena, .{ .surface = null, .loops = &.{}, .sense = true, .outward = true, .color = null });
        }
    }

    fn face(s: *Shape, v: Value, outward: bool, inherited: ?Color, depth: usize) Error!void {
        const m = s.m;
        const e = try m.follow(v);
        const color = m.colors.get(v.ref) orelse inherited;
        if (e.is("ORIENTED_FACE")) {
            if (depth > 4) return error.InvalidCad;
            return s.face(e.arg(2), outward == truth(e.arg(3)), color, depth + 1);
        }
        const bounds = e.get("FACE", 1, 0);
        if (bounds != .list) return error.InvalidCad;
        const under = e.get("FACE_SURFACE", 2, 0);
        const sense = if (e.is("SUBFACE") or under != .ref) true else truth(e.get("FACE_SURFACE", 2, 1));
        var loops: std.ArrayList([]const brep.Use) = .empty;
        var polygon: []const Vec = &.{};
        for (bounds.list) |x| {
            const b = try m.follow(x);
            const loop = try m.follow(b.get("FACE_BOUND", 1, 0));
            const back = !truth(b.get("FACE_BOUND", 1, 1));
            if (loop.is("VERTEX_LOOP")) continue;
            var uses: std.ArrayList(brep.Use) = .empty;
            if (loop.is("POLY_LOOP")) {
                const list = loop.get("POLY_LOOP", 1, 0);
                const points = try m.triples(list);
                if (polygon.len == 0) polygon = points;
                for (points, 0..) |p, i| {
                    const j = (i + 1) % points.len;
                    const ids = [2]u64{ list.list[i].ref, list.list[j].ref };
                    if (ids[0] == ids[1]) continue;
                    const flip = ids[0] > ids[1];
                    const key: Key = if (flip) .{ ids[1], ids[0] } else ids;
                    const got = try s.edges.getOrPut(m.arena, key);
                    if (!got.found_existing) {
                        const a = if (flip) points[j] else p;
                        const c = if (flip) p else points[j];
                        got.value_ptr.* = .{ .ends = .{ a, c }, .ids = key, .curve = .{ .line = .{ .o = a, .d = mesh.sub(c, a) } }, .forward = true };
                        s.box.include(p);
                        s.box.include(points[j]);
                    }
                    try uses.append(m.arena, .{ .edge = @intCast(got.index), .back = flip });
                }
            } else {
                const list = loop.get("PATH", 1, 0);
                if (list != .list) return error.InvalidCad;
                for (list.list) |o| {
                    try m.step();
                    var one = o;
                    var flip = false;
                    var oriented = try m.follow(o);
                    var turns: usize = 0;
                    while (oriented.is("ORIENTED_EDGE")) : (turns += 1) {
                        if (turns > 4) return error.InvalidCad;
                        if (!truth(oriented.get("ORIENTED_EDGE", 3, 1))) flip = !flip;
                        one = oriented.get("ORIENTED_EDGE", 3, 0);
                        oriented = try m.follow(one);
                    }
                    try uses.append(m.arena, .{ .edge = try s.edge(one.ref, oriented), .back = flip });
                }
            }
            if (back) {
                std.mem.reverse(brep.Use, uses.items);
                for (uses.items) |*use| use.back = !use.back;
            }
            try loops.append(m.arena, uses.items);
        }
        const found: ?Surface = if (under == .ref) known: {
            const got = try s.surfaces.getOrPut(m.arena, under.ref);
            if (!got.found_existing) {
                got.value_ptr.* = null;
                got.value_ptr.* = m.surface(under, s.units, 0) catch |err| if (soft(err)) null else return err;
            }
            break :known got.value_ptr.*;
        } else flat(polygon);
        if (found) |f| if (loops.items.len == 0) switch (f.kind) {
            .sphere => |q| s.around(q.f, q.r),
            .torus => |q| s.around(q.f, q.major + q.minor),
            else => if (std.math.isFinite(f.u.hi - f.u.lo + f.v.hi - f.v.lo)) s.spread(f),
        };
        try s.faces.append(m.arena, .{ .surface = found, .loops = loops.items, .sense = sense, .outward = outward == sense, .color = color });
    }

    fn around(s: *Shape, f: Frame, r: f64) void {
        s.box.include(mesh.add(f.o, @splat(r)));
        s.box.include(mesh.sub(f.o, @splat(r)));
    }

    fn edge(s: *Shape, id: u64, e: Entity) Error!u32 {
        const m = s.m;
        const got = try s.edges.getOrPut(m.arena, .{ id, 0 });
        if (got.found_existing) return @intCast(got.index);
        errdefer _ = s.edges.pop();
        const ids = [2]Value{ e.get("EDGE", 1, 0), e.get("EDGE", 1, 1) };
        var ends: [2]Vec = undefined;
        for (&ends, ids) |*p, v| p.* = try m.triple((try m.follow(v)).get("VERTEX_POINT", 1, 0));
        const straight: Curve = .{ .line = .{ .o = ends[0], .d = mesh.sub(ends[1], ends[0]) } };
        // The vertices still place an edge whose curve is unreadable.
        const c = m.curve(e.get("EDGE_CURVE", 3, 0), s.units, 0) catch |err| if (soft(err)) straight else return err;
        for (ends) |p| s.box.include(p);
        const r = c.range();
        if (c == .ellipse) {
            const t0 = try c.locate(m.arena, ends[0]);
            var d = @mod(try c.locate(m.arena, ends[1]) - t0, std.math.tau);
            if (!truth(e.get("EDGE_CURVE", 3, 1))) d -= std.math.tau;
            if (ids[0].ref == ids[1].ref) d = std.math.tau;
            for (1..8) |i| s.box.include(c.at(t0 + d * @as(f64, @floatFromInt(i)) / 8));
        } else if (ids[0].ref == ids[1].ref) {
            for (0..9) |i| s.box.include(c.at(r[0] + (r[1] - r[0]) * @as(f64, @floatFromInt(i)) / 8));
        }
        got.value_ptr.* = .{ .ends = ends, .ids = .{ ids[0].ref, ids[1].ref }, .curve = c, .forward = truth(e.get("EDGE_CURVE", 3, 1)) };
        return @intCast(got.index);
    }

    /// A polygon's plane by Newell's method, which corners that aren't
    /// quite flat don't upset.
    fn flat(p: []const Vec) ?Surface {
        if (p.len < 3) return null;
        var n: Vec = @splat(0);
        for (p, 0..) |a, i| n = mesh.add(n, mesh.cross(mesh.sub(a, p[0]), mesh.sub(p[(i + 1) % p.len], p[0])));
        if (!(mesh.dot(n, n) > 0)) return null;
        return .plane(.init(p[0], n, mesh.sub(p[1], p[0])));
    }

    /// A surface cut only along its own parameters.
    fn patch(s: *Shape, v: Value, color: ?Color) Error!void {
        const m = s.m;
        const e = try m.follow(v);
        var f = try m.surface(v, s.units, 0);
        if (e.is("RECTANGULAR_TRIMMED_SURFACE")) {
            var t: [4]f64 = undefined;
            for (&t, 2..) |*x, i| x.* = number(e.arg(i)) orelse return error.InvalidCad;
            const angular: [2]bool = switch (f.kind) {
                .cylinder, .cone, .revolution => .{ true, false },
                .sphere, .torus => .{ true, true },
                .plane, .extrusion => .{ false, false },
                .spline, .ruled, .offset => .{ false, false },
            };
            if (f.flip) return error.UnsupportedCad;
            for ([2]*brep.Axis{ &f.u, &f.v }, 0..) |axis, k| {
                const unit: f64 = if (angular[k]) s.units.angle else 1;
                var lo = t[k * 2] * unit;
                var hi = t[k * 2 + 1] * unit;
                if (lo > hi) std.mem.swap(f64, &lo, &hi);
                if (!(hi > lo)) return error.InvalidCad;
                const full = axis.periodic and hi - lo > (axis.hi - axis.lo) * (1 - 1e-9);
                if (!axis.periodic) {
                    if (lo > axis.lo) f.pole[0] = f.pole[0] and k == 0;
                    if (hi < axis.hi) f.pole[1] = f.pole[1] and k == 0;
                }
                axis.* = .{ .lo = lo, .hi = hi, .periodic = full };
            }
        }
        try s.patches.append(m.arena, .{ .surface = f, .color = color });
        s.spread(f);
    }

    fn spread(s: *Shape, f: Surface) void {
        for (0..9) |i| for (0..9) |j| {
            const x = f.u.lo + (f.u.hi - f.u.lo) * @as(f64, @floatFromInt(i)) / 8;
            const y = f.v.lo + (f.v.hi - f.v.lo) * @as(f64, @floatFromInt(j)) / 8;
            s.box.include(f.at(x, y));
        };
    }

    fn bounded(s: *Shape, v: Value, e: Entity, color: ?Color) Error!void {
        const m = s.m;
        const list = e.arg(2);
        if (list != .list) return error.InvalidCad;
        const f = try m.surface(v, s.units, 0);
        var loops: std.ArrayList([]const brep.Use) = .empty;
        for (list.list) |x| {
            const c = try m.curve(x, s.units, 0);
            const r = c.range();
            const p = c.at(r[0]);
            for (0..17) |i| s.box.include(c.at(r[0] + (r[1] - r[0]) * @as(f64, @floatFromInt(i)) / 16));
            const got = try s.edges.getOrPut(m.arena, .{ x.ref, 0 });
            if (!got.found_existing) got.value_ptr.* = .{ .ends = .{ p, p }, .ids = .{ x.ref, x.ref }, .curve = c, .forward = true };
            try loops.append(m.arena, try m.arena.dupe(brep.Use, &.{.{ .edge = @intCast(got.index) }}));
        }
        try s.faces.append(m.arena, .{ .surface = f, .loops = loops.items, .sense = true, .outward = true, .color = color });
    }

    /// Wireframe models nest sets of edges in various ways.
    fn frame(s: *Shape, v: Value, color: ?Color, depth: usize) Error!void {
        const m = s.m;
        try m.step();
        if (depth > 6) return;
        if (v == .list) {
            for (v.list) |x| try s.frame(x, color, depth);
            return;
        }
        if (v != .ref) return;
        const e = m.follow(v) catch |err| return if (soft(err)) {} else err;
        if (e.is("ORIENTED_EDGE")) return s.frame(e.get("ORIENTED_EDGE", 3, 0), color, depth + 1);
        if (e.is("EDGE_CURVE")) {
            _ = s.edge(v.ref, e) catch |err| if (!soft(err)) return err;
            return;
        }
        for (e.parts) |p| if (std.mem.endsWith(u8, p.name, "SET") or std.mem.endsWith(u8, p.name, "SHELL") or std.mem.endsWith(u8, p.name, "LOOP"))
            for (p.args) |x| if (x == .list) try s.frame(x, color, depth + 1);
    }

    fn facet(s: *Shape, v: Value, inherited: ?Color) Error!void {
        const m = s.m;
        const e = try m.follow(v);
        if (e.parts.len != 1) return error.UnsupportedCad;
        const color = m.colors.get(v.ref) orelse inherited;
        const all = (try m.follow(e.arg(1))).arg(2);
        if (all != .list) return error.InvalidCad;
        const points = try m.arena.alloc(Vec, all.list.len);
        for (points, all.list) |*p, x| {
            p.* = try coordinates(x);
            s.box.include(p.*);
        }
        const name = e.parts[0].name;
        var triangles: std.ArrayList([3]u32) = .empty;
        var lines: std.ArrayList([2]u32) = .empty;
        if (std.mem.eql(u8, name, "TESSELLATED_CURVE_SET")) {
            const sets = e.arg(2);
            if (sets == .list) for (sets.list) |set| if (set == .list and set.list.len > 0) for (set.list[0 .. set.list.len - 1], set.list[1..]) |x, y|
                try lines.append(m.arena, .{ try corner(x, &.{}, points.len), try corner(y, &.{}, points.len) });
        } else {
            // A face has a link to its exact geometry that a set lacks.
            const at: usize = if (std.mem.endsWith(u8, name, "_FACE")) 5 else 4;
            const map = if (e.arg(at) == .list) e.arg(at).list else &.{};
            const lists = e.arg(at + 1);
            if (lists != .list) return error.InvalidCad;
            const complex = std.mem.startsWith(u8, name, "COMPLEX_");
            for (lists.list) |l| {
                if (l != .list or l.list.len < 3) return error.InvalidCad;
                const n = if (complex) l.list.len else 3;
                for (2..n) |i| try triangles.append(m.arena, .{
                    try corner(l.list[if (i % 2 == 0) i - 2 else i - 1], map, points.len),
                    try corner(l.list[if (i % 2 == 0) i - 1 else i - 2], map, points.len),
                    try corner(l.list[i], map, points.len),
                });
            }
            if (complex and e.arg(at + 2) == .list) for (e.arg(at + 2).list) |l| {
                if (l != .list or l.list.len < 3) return error.InvalidCad;
                for (2..l.list.len) |i| try triangles.append(m.arena, .{
                    try corner(l.list[0], map, points.len),
                    try corner(l.list[i - 1], map, points.len),
                    try corner(l.list[i], map, points.len),
                });
            };
        }
        try s.facets.append(m.arena, .{ .points = points, .triangles = triangles.items, .lines = lines.items, .color = color });
    }

    /// A one-based index, through the face's own list when it has one.
    fn corner(v: Value, map: []const Value, points: usize) Error!u32 {
        var i = brep.count(number(v) orelse 0, mesh.max_points + 1);
        if (map.len > 0) {
            if (i == 0 or i > map.len) return error.InvalidCad;
            i = brep.count(number(map[i - 1]) orelse 0, mesh.max_points + 1);
        }
        if (i == 0 or i > points or i > mesh.max_points) return error.InvalidCad;
        return @intCast(i - 1);
    }

    fn build(s: *Shape, tol: brep.Tolerance) Error!void {
        const a = s.m.arena;
        s.b = .init(a, tol, &s.m.work);
        const b = &s.b;
        defer b.scratch.deinit();
        var vertices: std.AutoHashMapUnmanaged(u64, u32) = .empty;
        for (s.edges.values()) |*e| {
            var ids: [2]u32 = undefined;
            for (&ids, e.ids, e.ends) |*id, key, p| {
                const got = try vertices.getOrPut(a, key);
                if (!got.found_existing) got.value_ptr.* = try b.point(p);
                id.* = got.value_ptr.*;
            }
            _ = b.scratch.reset(.retain_capacity);
            const samples = try brep.sampleEdge(b.scratch.allocator(), e.curve, e.ends[0], e.ends[1], e.forward, ids[0] == ids[1], tol);
            e.built = b.sampled(samples, ids[0], ids[1]) catch |err| switch (err) {
                error.InvalidCad => try b.edge(try a.dupe(u32, &ids)),
                else => |x| return x,
            };
        }
        for (s.faces.items) |f| {
            // Edges are built in the order they were read, so a use's
            // number already means the same thing to the builder.
            if (f.surface) |surface| try b.face(surface, f.loops, f.sense, f.outward, f.color) else b.skip();
        }
        for (s.patches.items) |p| {
            const loops = b.border(p.surface) catch |err| if (soft(err)) {
                b.skip();
                continue;
            } else return err;
            var whole = p.surface;
            switch (whole.kind) {
                // The loops hold the trims now, so the seams can go
                // back to where the surface has them.
                .cylinder => |c| whole = .cylinder(c.f, c.r),
                .cone => |c| whole = .cone(c.f, c.r, c.slope),
                .sphere => |c| whole = .sphere(c.f, c.r),
                .torus => |c| whole = .torus(c.f, c.major, c.minor),
                else => {},
            }
            try b.face(whole, loops, true, true, p.color);
        }
        for (s.wires.items) |w| b.wire(w.curve, w.color) catch |err| if (!soft(err)) return err;
        if (s.faces.items.len == 0 and s.patches.items.len == 0) for (s.edges.values()) |e| {
            b.edges.items[e.built].used = true;
        };
        for (s.facets.items) |f| {
            const base: u32 = @intCast(b.points.items.len);
            for (f.points) |p| _ = try b.point(p);
            for (f.triangles) |t| try b.triangle(.{ base + t[0], base + t[1], base + t[2] }, f.color);
            for (f.lines) |l| try b.strip(&.{ base + l[0], base + l[1] }, f.color);
        }
        try b.outline();
    }
};

/// Errors that cost a statement rather than the file.
fn soft(err: Error) bool {
    return err == error.InvalidCad or err == error.UnsupportedCad;
}

fn number(v: Value) ?f64 {
    return switch (v) {
        .number => |n| n,
        .typed => |p| if (p.args.len == 1 and p.args[0] == .number) p.args[0].number else null,
        else => null,
    };
}

fn positive(v: Value) Error!f64 {
    const n = number(v) orelse return error.InvalidCad;
    return if (n > 0) n else error.InvalidCad;
}

/// Orientation flags, which default to true when left out.
fn truth(v: Value) bool {
    return !(v == .word and std.mem.eql(u8, v.word, "F"));
}

fn coordinates(v: Value) Error!Vec {
    if (v != .list or v.list.len == 0) return error.InvalidCad;
    var out: Vec = @splat(0);
    for (out[0..@min(3, v.list.len)], v.list[0..@min(3, v.list.len)]) |*o, x| o.* = number(x) orelse return error.InvalidCad;
    return out;
}

const test_head = "ISO-10303-21;\nHEADER;FILE_NAME('a;b''c');ENDSEC;\nDATA;\n";
const test_axes =
    \\#1=CARTESIAN_POINT('',(0.,0.,0.));#2=DIRECTION('',(0.,0.,1.));#3=DIRECTION('',(1.,0.,0.));
    \\#4=AXIS2_PLACEMENT_3D('',#1,#2,#3);
    \\
;
/// A ball of radius 2 with a colour, as shape representation 20.
const test_ball = test_axes ++
    \\#10=SPHERICAL_SURFACE('',#4,2.);#11=ADVANCED_FACE('',(),#10,.T.);#12=CLOSED_SHELL('',(#11));
    \\#13=MANIFOLD_SOLID_BREP('it''s; /* here */',#12);/* a comment; with #13=NOTHING(); */
    \\#14=STYLED_ITEM('',(#15),#13);#15=PRESENTATION_STYLE_ASSIGNMENT((#16));#16=SURFACE_STYLE_USAGE(.BOTH.,#17);
    \\#17=SURFACE_SIDE_STYLE('',(#18));#18=SURFACE_STYLE_FILL_AREA(#19);#19=FILL_AREA_STYLE('',(#21));
    \\#21=FILL_AREA_STYLE_COLOUR('',#22);#22=COLOUR_RGB('',1.,0.5,0.);
    \\#20=ADVANCED_BREP_SHAPE_REPRESENTATION('',(#4,#13),#30);
    \\#30=(GEOMETRIC_REPRESENTATION_CONTEXT(3)GLOBAL_UNIT_ASSIGNED_CONTEXT((#31,#32))REPRESENTATION_CONTEXT('',''));
    \\
;
const test_mm = "#31=(LENGTH_UNIT()NAMED_UNIT(*)SI_UNIT(.MILLI.,.METRE.));#32=(NAMED_UNIT(*)PLANE_ANGLE_UNIT()SI_UNIT($,.RADIAN.));\n";
const test_tail = "ENDSEC;\nEND-ISO-10303-21;\n";

const Measured = struct { area: f64 = 0, lo: Vec = @splat(1e30), hi: Vec = @splat(-1e30), triangles: usize = 0, lines: usize = 0, color: ?Color = null };

fn testParse(comptime body: []const u8) !Measured {
    var m: mesh.Mesh = .init(std.testing.allocator);
    defer m.deinit();
    try parse(&m, test_head ++ body ++ test_tail);
    var out: Measured = .{ .triangles = m.triangles.items.len, .lines = m.lines.items.len };
    const p = m.points.items;
    for (m.triangles.items) |t| {
        out.area += brep.length(mesh.cross(mesh.sub(p[t.v[1]], p[t.v[0]]), mesh.sub(p[t.v[2]], p[t.v[0]]))) / 2;
        out.color = t.color;
    }
    for (p) |q| for (0..3) |k| {
        out.lo[k] = @min(out.lo[k], q[k]);
        out.hi[k] = @max(out.hi[k], q[k]);
    };
    return out;
}

const near = std.testing.expectApproxEqRel;

test "sniff wants the magic words, not the extension" {
    try std.testing.expect(sniff("\xef\xbb\xbf/* made by hand */\nISO-10303-21;\nHEADER;"));
    try std.testing.expect(!sniff("probe kernel.function(\"x\") { /* ISO-10303-21 */ }"));
    try std.testing.expect(!sniff(""));
    try std.testing.expect(!sniff("/*"));
}

test "a solid keeps its colour, and its strings and comments their semicolons" {
    const ball = try testParse(test_ball ++ test_mm);
    try near(@as(f64, 16 * std.math.pi), ball.area, 0.01);
    try std.testing.expectEqual(Color{ 255, 128, 0 }, ball.color.?);
    // The same ball in inches.
    const inches = try testParse(test_ball ++ "#31=(CONVERSION_BASED_UNIT('INCH',#33)LENGTH_UNIT()NAMED_UNIT(#9));" ++
        "#33=LENGTH_MEASURE_WITH_UNIT(LENGTH_MEASURE(25.4),#34);#34=(LENGTH_UNIT()NAMED_UNIT(*)SI_UNIT(.MILLI.,.METRE.));");
    try near(@as(f64, 50.8), inches.hi[2], 1e-3);
}

test "assemblies nest, mix units and stop at cycles" {
    // Inside a metre-based parent whose placement is 1 along x, both
    // directly and mapped at twice the size.
    const nested = test_ball ++ test_mm ++
        \\#40=SHAPE_REPRESENTATION('',(#4,#41,#50),#60);#41=AXIS2_PLACEMENT_3D('',#42,$,$);#42=CARTESIAN_POINT('',(1.,0.,0.));
        \\#43=(REPRESENTATION_RELATIONSHIP('','',#20,#40)REPRESENTATION_RELATIONSHIP_WITH_TRANSFORMATION(#44)SHAPE_REPRESENTATION_RELATIONSHIP());
        \\#44=ITEM_DEFINED_TRANSFORMATION('','',#4,#41);
        \\#50=MAPPED_ITEM('',#51,#52);#51=REPRESENTATION_MAP(#4,#20);
        \\#52=CARTESIAN_TRANSFORMATION_OPERATOR_3D('',$,'',$,$,#53,2.,$);#53=CARTESIAN_POINT('',(0.,1.,0.));
        \\#60=(GEOMETRIC_REPRESENTATION_CONTEXT(3)GLOBAL_UNIT_ASSIGNED_CONTEXT((#61))REPRESENTATION_CONTEXT('',''));
        \\#61=(LENGTH_UNIT()NAMED_UNIT(*)SI_UNIT($,.METRE.));
        \\
    ;
    const two = try testParse(nested);
    try near(@as(f64, 16 * std.math.pi * 5), two.area, 0.01);
    try near(@as(f64, 1002), two.hi[0], 1e-3);
    try near(@as(f64, 1004), two.hi[1], 1e-3);
    const cycle = try testParse(test_ball ++ test_mm ++ "#70=REPRESENTATION_MAP(#4,#71);#71=SHAPE_REPRESENTATION('',(#13,#72),#30);#72=MAPPED_ITEM('',#70,#4);");
    try near(@as(f64, 16 * std.math.pi), cycle.area, 0.01);
}

test "cone angles follow the file's unit" {
    // A cone of radius 3 whose 45 degree sides meet 3 above.
    const cone = test_axes ++
        \\#5=CARTESIAN_POINT('',(3.,0.,0.));#6=VERTEX_POINT('',#5);#7=CIRCLE('',#4,3.);#8=EDGE_CURVE('',#6,#6,#7,.T.);
        \\#9=ORIENTED_EDGE('',*,*,#8,.T.);#10=EDGE_LOOP('',(#9));#11=FACE_BOUND('',#10,.T.);
        \\#12=DIRECTION('',(0.,0.,-1.));#13=AXIS2_PLACEMENT_3D('',#1,#12,#3);#14=CONICAL_SURFACE('',#13,3.,45.);
        \\#15=ADVANCED_FACE('',(#11),#14,.T.);#16=OPEN_SHELL('',(#15));#17=SHELL_BASED_SURFACE_MODEL('',(#16));
        \\#20=MANIFOLD_SURFACE_SHAPE_REPRESENTATION('',(#17),#30);
        \\#30=(GEOMETRIC_REPRESENTATION_CONTEXT(3)GLOBAL_UNIT_ASSIGNED_CONTEXT((#32))REPRESENTATION_CONTEXT('',''));
        \\#32=(CONVERSION_BASED_UNIT('DEGREE',#33)NAMED_UNIT(#99)PLANE_ANGLE_UNIT());
        \\#33=PLANE_ANGLE_MEASURE_WITH_UNIT(PLANE_ANGLE_MEASURE(1.745329252E-2),#34);#34=(NAMED_UNIT(*)PLANE_ANGLE_UNIT()SI_UNIT($,.RADIAN.));
        \\
    ;
    const got = try testParse(cone);
    try near(@as(f64, 9 * std.math.pi * std.math.sqrt2), got.area, 0.01);
    try near(@as(f64, 3), got.hi[2], 1e-6);
}

test "facets, polygons and wires" {
    // Exact geometry is absent, so the facets are what there is.
    const strip = try testParse(test_axes ++
        \\#5=COORDINATES_LIST('',4,((0.,0.,0.),(1.,0.,0.),(0.,1.,0.),(1.,1.,0.)));
        \\#6=COMPLEX_TRIANGULATED_FACE('',#5,4,((0.,0.,1.)),$,(1,2,3,4),((1,2,3,4)),());#7=TESSELLATED_SHELL('',(#6),$);
        \\#8=TESSELLATED_SHAPE_REPRESENTATION('',(#7),$);
        \\
    );
    try std.testing.expectEqual(@as(usize, 2), strip.triangles);
    try near(@as(f64, 1), strip.area, 1e-12);

    const tetrahedron = try testParse(
        \\#1=CARTESIAN_POINT('',(0.,0.,0.));#2=CARTESIAN_POINT('',(1.,0.,0.));#3=CARTESIAN_POINT('',(0.,1.,0.));#4=CARTESIAN_POINT('',(0.,0.,1.));
        \\#11=POLY_LOOP('',(#1,#3,#2));#12=POLY_LOOP('',(#1,#2,#4));#13=POLY_LOOP('',(#2,#3,#4));#14=POLY_LOOP('',(#3,#1,#4));
        \\#21=FACE_OUTER_BOUND('',#11,.T.);#22=FACE_OUTER_BOUND('',#12,.T.);#23=FACE_OUTER_BOUND('',#13,.T.);#24=FACE_OUTER_BOUND('',#14,.T.);
        \\#31=FACE('',(#21));#32=FACE('',(#22));#33=FACE('',(#23));#34=FACE('',(#24));
        \\#40=CLOSED_SHELL('',(#31,#32,#33,#34));#41=FACETED_BREP('',#40);#42=FACETED_BREP_SHAPE_REPRESENTATION('',(#41),$);
        \\
    );
    try std.testing.expectEqual(@as(usize, 4), tetrahedron.triangles);
    try std.testing.expectEqual(@as(usize, 6), tetrahedron.lines);

    const arc = try testParse(test_axes ++
        \\#5=CIRCLE('',#4,2.);#6=TRIMMED_CURVE('',#5,(PARAMETER_VALUE(0.)),(PARAMETER_VALUE(3.14159265)),.T.,.PARAMETER.);
        \\#7=GEOMETRIC_CURVE_SET('',(#6));#8=GEOMETRICALLY_BOUNDED_WIREFRAME_SHAPE_REPRESENTATION('',(#7),$);
        \\
    );
    try std.testing.expect(arc.lines > 10 and arc.triangles == 0);
    try std.testing.expect(arc.hi[1] > 1.99 and arc.lo[1] > -1e-6);
}

test "a surface trimmed along its own parameters" {
    const quarter = try testParse(test_axes ++
        \\#5=CYLINDRICAL_SURFACE('',#4,2.);#6=RECTANGULAR_TRIMMED_SURFACE('',#5,0.,1.5707963268,1.,6.,.T.,.T.);
        \\#7=GEOMETRIC_SET('',(#6));#8=GEOMETRICALLY_BOUNDED_SURFACE_SHAPE_REPRESENTATION('',(#7),$);
        \\
    );
    try near(@as(f64, 5 * std.math.pi), quarter.area, 0.01);
    try near(@as(f64, 6), quarter.hi[2], 1e-9);
}

test "broken files are errors, not crashes" {
    const whole = test_head ++ test_ball ++ test_mm ++ test_tail;
    var random: std.Random.DefaultPrng = .init(3);
    const r = random.random();
    for (0..600) |i| {
        var bytes: [whole.len]u8 = whole.*;
        const n = if (i % 3 == 0) r.uintLessThan(usize, whole.len) else whole.len;
        for (0..r.uintLessThan(usize, 5)) |_| bytes[r.uintLessThan(usize, whole.len)] = "0123456789(),.#$*'E-;"[r.uintLessThan(usize, 21)];
        var m: mesh.Mesh = .init(std.testing.allocator);
        defer m.deinit();
        parse(&m, bytes[0..n]) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {},
        };
    }
    var m: mesh.Mesh = .init(std.testing.allocator);
    defer m.deinit();
    try std.testing.expectError(error.InvalidCad, parse(&m, test_head ++ test_axes ++ test_tail));
    const deep: [1000]u8 = @splat('(');
    try std.testing.expectError(error.InvalidCad, parse(&m, test_head ++ "#1=(A" ++ deep ++ test_tail));
}

test "STEP product occurrences have independent owners under repeated assemblies" {
    const file = test_head ++ test_ball ++ test_mm ++
        \\#40=SHAPE_REPRESENTATION('Pair',(#50,#51),#30);
        \\#41=AXIS2_PLACEMENT_3D('',#42,$,$);#42=CARTESIAN_POINT('',(10.,0.,0.));
        \\#50=MAPPED_ITEM('',#52,#4);#51=MAPPED_ITEM('',#52,#41);#52=REPRESENTATION_MAP(#4,#60);
        \\#60=SHAPE_REPRESENTATION('Socket',(#4),#30);
        \\#61=(REPRESENTATION_RELATIONSHIP('','',#20,#60)REPRESENTATION_RELATIONSHIP_WITH_TRANSFORMATION(#62)SHAPE_REPRESENTATION_RELATIONSHIP());
        \\#62=ITEM_DEFINED_TRANSFORMATION('','',#4,#41);
        \\#70=PRODUCT('A','Ball''s head','',());#71=PRODUCT_DEFINITION_FORMATION_WITH_SPECIFIED_SOURCE('','',#70,.MADE.);
        \\#72=PRODUCT_DEFINITION('design','',#71,$);#73=PRODUCT_DEFINITION_SHAPE('','',#72);
        \\#74=SHAPE_DEFINITION_REPRESENTATION(#73,#20);
        \\#75=NEXT_ASSEMBLY_USAGE_OCCURRENCE('1','','',#76,#72,$);#77=PRODUCT_DEFINITION_SHAPE('','',#75);
        \\#78=CONTEXT_DEPENDENT_SHAPE_REPRESENTATION(#61,#77);
    ++ test_tail;
    const t = std.testing;
    for ([_]?[]const u8{ null, "Ball's head", "step:40/51", "step:40/51/61", "missing" }, 0..) |sel, i| {
        var m: mesh.Mesh = .init(t.allocator);
        defer m.deinit();
        m.pose.select = sel;
        if (i == 4) {
            try t.expectError(error.InvalidCad, parse(&m, file));
            continue;
        }
        try parse(&m, file);
        const nodes = m.catalog.nodes.items;
        try t.expectEqual(5, nodes.len);
        try t.expectEqualStrings("Pair", nodes[0].name);
        try t.expectEqualStrings("Socket", nodes[3].name);
        try t.expectEqualStrings("step:40/51", nodes[4].parent.?);
        try t.expectEqualStrings("Ball's head", nodes[4].name);
        var first = false;
        var second = false;
        for (m.triangles.items) |tri| {
            const x = m.points.items[tri.v[0]][0];
            first = first or x < 15;
            second = second or x > 15;
            try t.expectEqualStrings(if (x < 15) "step:40/50/61" else "step:40/51/61", nodes[tri.owner.?].id);
        }
        try t.expect(first == (i < 2) and second);
    }
}

test "STEP loose solids and individual bodies of an anonymous representation" {
    const solids = test_head ++ test_axes ++
        \\#10=SPHERICAL_SURFACE('',#4,2.);#11=ADVANCED_FACE('',(),#10,.T.);#12=CLOSED_SHELL('',(#11));
        \\#13=MANIFOLD_SOLID_BREP('First',#12);#14=MANIFOLD_SOLID_BREP('Second',#12);
    ;
    const t = std.testing;
    inline for (.{ true, false }) |loose| {
        var m: mesh.Mesh = .init(t.allocator);
        defer m.deinit();
        m.pose.select = "First";
        try parse(&m, solids ++ (if (loose) "" else "#20=ADVANCED_BREP_SHAPE_REPRESENTATION('',(#4,#13,#14),$);") ++ test_tail);
        try t.expectEqual(if (loose) 2 else 3, m.catalog.nodes.items.len);
        try t.expect(m.triangles.items.len != 0);
        for (m.triangles.items) |tri| try t.expectEqualStrings(if (loose) "step:13" else "step:20/13", m.catalog.nodes.items[tri.owner.?].id);
    }
}

test "STEP coincident mapped items remain selectable even when their geometry is deduplicated" {
    const file = test_head ++ test_ball ++ test_mm ++
        \\#40=SHAPE_REPRESENTATION('Pair',(#50,#51),#30);
        \\#50=MAPPED_ITEM('',#52,#4);#51=MAPPED_ITEM('',#52,#4);#52=REPRESENTATION_MAP(#4,#20);
        \\#70=PRODUCT('Ball',' ','',());#71=PRODUCT_DEFINITION_FORMATION('','',#70);
        \\#72=PRODUCT_DEFINITION('design','',#71,$);#73=PRODUCT_DEFINITION_SHAPE('','',#72);
        \\#74=SHAPE_DEFINITION_REPRESENTATION(#73,#80);#80=SHAPE_REPRESENTATION('',(#4),#30);
        \\#81=SHAPE_REPRESENTATION_RELATIONSHIP('','',#80,#20);
    ++ test_tail;
    const t = std.testing;
    var count: usize = 0;
    for ([_]?Str{ null, "step:40/51" }) |sel| {
        var m: mesh.Mesh = .init(t.allocator);
        defer m.deinit();
        m.pose.select = sel;
        try parse(&m, file);
        try t.expectEqual(3, m.catalog.nodes.items.len);
        try t.expectEqualStrings("Ball", m.catalog.nodes.items[2].name);
        if (sel == null) count = m.triangles.items.len;
        try t.expectEqual(count, m.triangles.items.len);
        for (m.triangles.items) |tri| try t.expectEqualStrings(sel orelse "step:40/50", m.catalog.nodes.items[tri.owner.?].id);
    }
}
