//! State retained between saves of one pinned CAD file. No references to the
//! editor's command buffer or to a discarded parser arena survive a refresh.
const std = @import("std");
const tui = @import("tui");
const cad = tui.cad;
const model_file = @import("../core/model_file.zig");
const A = std.mem.Allocator;
const Str = []const u8;
const Self = @This();

pub const Command = enum { select, all, tree, clips, play, pause, time, stop, texture, section, dimensions, diff, compare, history, normal, move, rotate, scale, explode, reset, gizmo };
const Display = enum { normal, dimensions, section, diff, compare };
pub const Tool = enum { off, move, rotate, scale };
const Listing = enum { none, tree, clips, history };

catalog: cad.Catalog = .{},
pose: cad.Pose = .{},
edit: cad.Edit = .{},
tool: Tool = .off,
handles: cad.Handles = .{},
last_edit: cad.Edit.Kind = .move,
display: Display = .normal,
listing: Listing = .none,
history: @import("../core/model_revisions.zig").History = .{},
revision: ?usize = null,
axis: cad.section.Axis = .z,
at: ?f64 = null,
baseline: ?Str = null,
playing: bool = false,
last_tick: ?i64 = null,
duration: f64 = 0,
looping: bool = true,
start: usize = 0,
bedrock: bool = false,
thumbnail: bool = false,
units: ?Str = null,

pub fn deinit(v: *Self, a: A) void {
    v.history.deinit(a);
    v.catalog.deinit(a);
    for ([_]?Str{ v.pose.select, v.pose.animation, v.pose.texture, v.baseline }) |name| if (name) |s| a.free(s);
}

fn replace(a: A, slot: *?Str, text: ?Str) !void {
    const copy = if (text) |s| try a.dupe(u8, s) else null;
    if (slot.*) |old| a.free(old);
    slot.* = copy;
}

fn number(s: Str) ?f64 {
    const n = std.fmt.parseFloat(f64, s) catch return null;
    return if (std.math.isFinite(n)) n else null;
}

pub fn command(v: *Self, a: A, cmd: Command, arg: Str) !?Str {
    switch (cmd) {
        .normal, .dimensions, .all, .stop, .pause, .reset => if (arg.len != 0) return "This modeling command takes no arguments",
        else => {},
    }
    switch (cmd) {
        .normal => v.display = .normal,
        .reset => {
            v.edit = .{};
            v.tool = .off;
            v.display = .normal;
        },
        .gizmo => {
            v.tool = if (arg.len == 0) (if (v.tool == .off) .move else .off) else std.meta.stringToEnum(Tool, arg) orelse return "Usage: /modeling gizmo move|rotate|scale|off";
            v.display = .normal;
        },
        inline .move, .rotate, .scale, .explode => |op| {
            const kind = @field(cad.Edit.Kind, @tagName(op));
            if (!v.edit.set(kind, arg)) return if (op == .explode) "Usage: /modeling explode FACTOR (0–100)" else "Usage: /modeling " ++ @tagName(op) ++ " X Y Z";
            v.last_edit = kind;
        },
        .dimensions => v.display = .dimensions,
        .tree, .clips => {
            const wanted: Listing = if (cmd == .tree) .tree else .clips;
            const index = if (arg.len == 0) 1 else std.fmt.parseInt(usize, arg, 10) catch return "Use a starting row such as /modeling tree 4";
            const count = if (cmd == .tree) v.catalog.nodes.items.len else v.catalog.clips.items.len;
            if (index == 0 or index > @max(1, count)) return "Starting row is outside the list";
            v.start = index - 1;
            v.listing = if (v.listing == wanted and arg.len == 0) .none else wanted;
            return null;
        },
        .select => {
            for (v.catalog.nodes.items) |node| {
                if (std.mem.eql(u8, node.id, arg) or std.mem.eql(u8, node.name, arg)) break;
            } else return "Unknown object · /modeling tree lists names";
            try replace(a, &v.pose.select, arg);
        },
        .all => try replace(a, &v.pose.select, null),
        .texture => {
            if (arg.len == 0) return "Usage: /modeling texture RELATIVE_PATH or off";
            if (!v.bedrock and !std.mem.eql(u8, arg, "off")) return "Texture overrides are only for Bedrock geometry";
            try replace(a, &v.pose.texture, if (std.mem.eql(u8, arg, "off")) null else arg);
        },
        .play => {
            const name = if (arg.len != 0) arg else v.pose.animation orelse if (v.catalog.clips.items.len > 0) v.catalog.clips.items[0].name else return "No animation clips";
            for (v.catalog.clips.items) |clip| {
                if (!std.mem.eql(u8, clip.name, name)) continue;
                try replace(a, &v.pose.animation, name);
                v.duration = clip.seconds;
                v.looping = clip.looping;
                if (arg.len > 0 or v.pose.seconds >= v.duration) v.pose.seconds = 0;
                v.playing = true;
                break;
            } else return "Unknown animation · /modeling clips lists names";
        },
        .time => {
            if (v.pose.animation == null) return "Choose a clip with /modeling play NAME first";
            const t = number(arg) orelse return "Usage: /modeling time SECONDS";
            if (t < 0 or t > 86400) return "Time must be between 0 and 86400 seconds";
            v.pose.seconds = t;
            v.playing = false;
        },
        .pause => v.playing = false,
        .stop => {
            v.playing = false;
            try replace(a, &v.pose.animation, null);
            v.pose.seconds = 0;
        },
        .section => {
            var words = std.mem.tokenizeAny(u8, arg, " \t");
            const usage = "Usage: /modeling section x|y|z [COORDINATE]";
            const axis = std.meta.stringToEnum(cad.section.Axis, words.next() orelse return usage) orelse return usage;
            const at = if (words.next()) |s| number(s) orelse return usage else null;
            if (words.next() != null) return usage;
            v.display = .section;
            v.axis = axis;
            v.at = at;
        },
        .history => {
            if (arg.len != 0) return "Usage: /modeling history";
            v.listing = if (v.listing == .history) .none else .history;
            return null;
        },
        .compare => {
            const id = std.fmt.parseInt(usize, arg, 10) catch return "Usage: /modeling compare REVISION";
            if (v.history.get(id) == null) return "Revision not retained · /modeling history lists available numbers";
            v.revision = id;
            v.display = .compare;
        },
        .diff => {
            if (arg.len == 0 or std.mem.find(u8, arg, "://") != null) return "Usage: /modeling diff LOCAL_BASELINE_PATH";
            try replace(a, &v.baseline, arg);
            v.display = .diff;
        },
    }
    v.last_tick = null;
    v.listing = .none;
    return null;
}

pub fn drag(v: *Self, h: cad.Handles.Handle, dx: f64, dy: f64) void {
    const t = &v.edit.transform;
    const distance = h.along(dx, dy);
    const axis = h.axis;
    switch (v.tool) {
        .off => return,
        .move => t.translate[axis] = std.math.clamp(t.translate[axis] + distance * h.span, -1e9, 1e9),
        .rotate => t.rotate[axis] = @rem(t.rotate[axis] + distance * 90, 360),
        .scale => t.scale[axis] = std.math.clamp(t.scale[axis] * @exp2(distance), 1e-6, 1e6),
    }
}

pub fn advance(v: *Self, now: i64) void {
    if (v.last_tick) |last| {
        v.pose.seconds += @as(f64, @floatFromInt(@max(now - last, 0))) / 1000;
        if (v.pose.seconds >= v.duration) {
            if (v.looping and v.duration > 0) {
                v.pose.seconds = @mod(v.pose.seconds, v.duration);
            } else {
                v.pose.seconds = v.duration;
                v.playing = false;
            }
        }
    }
    v.last_tick = now;
}

pub fn render(v: *Self, a: A, io: std.Io, bytes: Str, files: cad.Files, options: cad.Options, click: ?[2]f64, w: usize, h: usize) !cad.Raster {
    var scene = try cad.loadWith(a, bytes, files, v.pose, tui.picture.decodeTexture);
    defer scene.deinit();
    const m = &scene.geometry;
    try v.edit.apply(m);
    if (click) |xy| if (v.display == .normal and v.tool == .off) {
        const hit = try cad.pick.hit(a, m, options, w, h, xy[0], xy[1]);
        const id = if (hit) |index| m.catalog.nodes.items[index].id else null;
        // A second click in the isolated view returns to the whole scene.
        if (v.pose.select != null or id != null) {
            var pose = v.pose;
            pose.select = if (v.pose.select != null) null else id;
            const next = try cad.loadWith(a, bytes, files, pose, tui.picture.decodeTexture);
            var owned = next;
            errdefer owned.deinit();
            try v.edit.apply(&owned.geometry);
            try replace(a, &v.pose.select, pose.select);
            scene.deinit();
            scene = owned;
        }
    };
    const handles = if (v.tool != .off and v.display == .normal) try cad.Handles.append(a, m, options, w, h) else cad.Handles{};
    const raster = switch (v.display) {
        .normal => try m.renderOptions(a, w, h, options),
        .section => try cad.section.render(a, m, v.axis, v.at, w, h),
        .dimensions => try cad.section.dimensions(a, m, w, h),
        .diff, .compare => blk: {
            // Revisions contain the main file only. Resolve materials and
            // buffers beside it, never relative to the terminal cwd.
            var before = if (v.display == .compare)
                try cad.loadWith(a, v.history.get(v.revision.?) orelse return error.RevisionNotFound, files, v.pose, tui.picture.decodeTexture)
            else
                try model_file.load(a, io, v.baseline.?, v.pose);
            defer if (v.display == .compare) before.deinit() else model_file.release(a, &before);
            var change = try cad.revision.compare(a, &before.geometry, m);
            defer change.geometry.deinit();
            break :blk try change.geometry.renderOptions(a, w, h, options);
        },
    };
    v.handles = handles;
    v.units = scene.format.units();
    v.bedrock = scene.format == .minecraft and m.catalog.nodes.items.len != 0;
    if (v.pose.animation) |name| for (m.catalog.clips.items) |clip| {
        if (std.mem.eql(u8, clip.name, name)) {
            v.duration = clip.seconds;
            v.looping = clip.looping;
            break;
        }
    };
    v.catalog.deinit(a);
    v.catalog = m.catalog;
    m.catalog = .{};
    return raster;
}

pub fn rows(v: *const Self, height: usize) usize {
    const count = switch (v.listing) {
        .history => 1,
        .tree => @max(1, v.catalog.nodes.items.len -| v.start),
        .clips => @max(1, v.catalog.clips.items.len -| v.start),
        .none => @as(usize, @intFromBool(v.thumbnail or v.display != .normal or v.pose.select != null or v.pose.animation != null or v.tool != .off or !v.edit.identity())),
    };
    return @min(count, height / 2);
}

pub fn label(v: *const Self, buf: []u8, offset: usize) Str {
    const row = v.start + offset;
    const fmt = std.fmt.bufPrint;
    if (v.thumbnail) return "Rhino · saved thumbnail only (may be out of date)";
    if (v.listing == .history) {
        const summary = v.history.summary();
        if (summary.count == 0) return "No complete revisions retained";
        return fmt(buf, "Revisions {d}–{d} · {d} bytes · source only", .{ summary.earliest, summary.latest, summary.bytes }) catch "Revisions";
    }
    if (v.listing == .tree) {
        if (row >= v.catalog.nodes.items.len) return "No named objects";
        const n = v.catalog.nodes.items[row];
        return fmt(buf, "{d}/{d} {s} · {s}{s}{s}", .{ row + 1, v.catalog.nodes.items.len, n.id, n.name, if (n.parent != null) " ← " else "", n.parent orelse "" }) catch n.name;
    }
    if (v.listing == .clips) {
        if (row >= v.catalog.clips.items.len) return "No animation clips";
        const clip = v.catalog.clips.items[row];
        return fmt(buf, "{d}/{d} {s} · {d:.2}s", .{ row + 1, v.catalog.clips.items.len, clip.name, clip.seconds }) catch clip.name;
    }
    if (v.display == .compare) return fmt(buf, "Revision {d} · green added · red removed", .{v.revision.?}) catch "Revision";
    if (v.display == .diff) return "Changes · green added · red removed · raw coordinates";
    if (v.display != .normal) return fmt(buf, "{t} · {s}", .{ v.display, v.units orelse "model units" }) catch "";
    if (v.tool != .off or !v.edit.identity()) {
        const t = v.edit.transform;
        const which: cad.Edit.Kind = switch (v.tool) {
            .off => v.last_edit,
            .move => .move,
            .rotate => .rotate,
            .scale => .scale,
        };
        const values = switch (which) {
            .move => t.translate,
            .rotate => t.rotate,
            .scale => t.scale,
            .explode => return fmt(buf, "Exploded · {d:.2}", .{v.edit.separation}) catch "Exploded",
        };
        return fmt(buf, "{t} · X {d:.2} Y {d:.2} Z {d:.2}", .{ which, values[0], values[1], values[2] }) catch "Transform";
    }
    if (v.pose.animation) |name| return fmt(buf, "{s} · {s} · {d:.2}s", .{ if (v.playing) "Playing" else "Paused", name, v.pose.seconds }) catch name;
    return fmt(buf, "Selected · {s}", .{v.pose.select orelse ""}) catch "Selected";
}

test "click isolates a named cube, reset, animation scrub and resume across refreshes" {
    const gpa = std.testing.allocator;
    var v: Self = .{};
    defer v.deinit(gpa);
    const model =
        \\{"meta":{"format_version":"5.0"},"elements":[
        \\ {"uuid":"a","name":"tip","from":[0,0,0],"to":[1,1,1]},
        \\ {"uuid":"b","name":"base","from":[2,0,0],"to":[3,1,1]}],
        \\ "groups":[{"uuid":"g","name":"arm","origin":[0,0,0]}],
        \\ "outliner":[{"uuid":"g","children":["a"]},"b"],
        \\ "animations":[{"name":"wave","loop":"loop","length":2,"animators":{"g":{"keyframes":[
        \\ {"channel":"position","time":0,"data_points":[{"x":0}]},
        \\ {"channel":"position","time":2,"data_points":[{"x":1}]}]}}}]}
    ;
    var files: model_file.Buffers = .{ .io = std.testing.io, .dir = "" };
    const loader: cad.Files = .{ .ctx = &files, .load = model_file.Buffers.loadBuffer };
    const first = try v.render(gpa, std.testing.io, model, loader, .{ .view = .front }, .{ 0.16, 0.5 }, 160, 80);
    defer gpa.free(first.rgba);
    try std.testing.expectEqualStrings("a", v.pose.select.?);
    try std.testing.expect(try v.command(gpa, .all, "") == null);
    try std.testing.expect(try v.command(gpa, .play, "wave") == null);
    v.advance(100);
    v.advance(600);
    try std.testing.expectEqual(0.5, v.pose.seconds);
    const next = try v.render(gpa, std.testing.io, model, loader, .{ .view = .front }, null, 160, 80);
    defer gpa.free(next.rgba);
    try std.testing.expect(try v.command(gpa, .time, "1.25") == null);
    try std.testing.expect(!v.playing and v.pose.seconds == 1.25);
    try std.testing.expect(try v.command(gpa, .play, "") == null);
    try std.testing.expectEqualStrings("wave", v.pose.animation.?);
    try std.testing.expect(try v.command(gpa, .section, "z nan") != null);
    try std.testing.expect(try v.command(gpa, .stop, "") == null);
    try std.testing.expect(v.pose.animation == null and !v.playing);
}

test "hold last frame on a one-shot clip and refresh looping duration on save" {
    const a = std.testing.allocator;
    var v: Self = .{};
    defer v.deinit(a);
    const once =
        \\{"meta":{"format_version":"4.10"},"elements":[{"name":"base","uuid":"b","from":[0,0,0],"to":[1,1,1]}],
        \\ "animations":[{"name":"walk","length":1,"loop":"once","animators":{}}]}
    ;
    const loop =
        \\{"meta":{"format_version":"4.10"},"elements":[{"name":"base","uuid":"b","from":[0,0,0],"to":[1,1,1]}],
        \\ "animations":[{"name":"walk","length":3,"loop":"loop","animators":{}}]}
    ;
    var files: model_file.Buffers = .{ .io = std.testing.io, .dir = "" };
    const loader: cad.Files = .{ .ctx = &files, .load = model_file.Buffers.loadBuffer };
    const first = try v.render(a, std.testing.io, once, loader, .{}, null, 64, 32);
    defer a.free(first.rgba);
    try std.testing.expect(try v.command(a, .play, "walk") == null);
    v.advance(10);
    v.advance(1200);
    try std.testing.expect(!v.playing and v.pose.seconds == 1);
    const next = try v.render(a, std.testing.io, loop, loader, .{}, null, 64, 32);
    defer a.free(next.rgba);
    try std.testing.expectEqual(3, v.duration);
}
