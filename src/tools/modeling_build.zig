const std = @import("std");
const scene = @import("../scene3d/root.zig");
const Io = std.Io;

pub fn build(gpa: std.mem.Allocator, io: Io, out: *Io.Writer, input: []const u8, new_dir: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = Io.Dir.cwd();
    const bytes = try cwd.readFileAlloc(io, input, a, .limited(16 * 1024 * 1024));
    var source = try cwd.openDir(io, std.fs.path.dirname(input) orelse ".", .{});
    defer source.close(io);
    var operation: ?usize = null;
    // run validates every export/render basename and rejects duplicate outputs.
    const job = try scene.run(a, bytes, &operation, .{ .io = io, .directory = source });
    const result = try std.json.Stringify.valueAlloc(a, job.artifact, .{ .emit_null_optional_fields = false });

    try cwd.createDir(io, new_dir, .default_dir);
    var dir = try cwd.openDir(io, new_dir, .{ .follow_symlinks = false });
    defer dir.close(io);
    for (job.files) |file| {
        try dir.writeFile(io, .{ .sub_path = file.name, .data = file.bytes, .flags = .{ .exclusive = true } });
    }
    try dir.writeFile(io, .{ .sub_path = "result.json", .data = result, .flags = .{ .exclusive = true } });
    try out.writeAll(result);
}

test "modeling build rejects traversal before creating a directory and never reuses one" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const io = t.io;
    const input = ".zig-cache/tmp/" ++ tmp.sub_path ++ "/job.json";
    const dest = ".zig-cache/tmp/" ++ tmp.sub_path ++ "/out";
    var buf: [256]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try tmp.dir.writeFile(io, .{ .sub_path = "job.json", .data =
        \\{"version":1,"operations":[],"inspect":[],"renders":[{"file":"../bad.png"}]}
    });
    try t.expectError(error.InvalidFileName, build(t.allocator, io, &out, input, dest));
    try tmp.dir.writeFile(io, .{ .sub_path = "job.json", .data =
        \\{"version":1,"operations":[{"op":"cube","id":"a"}],"inspect":[{"id":"a","outputs":["counts"]}],"exports":[{"file":"cube.obj"}]}
    });
    try build(t.allocator, io, &out, input, dest);
    try t.expectError(error.PathAlreadyExists, build(t.allocator, io, &out, input, dest));
    try tmp.dir.access(io, "out/cube.obj", .{});
    const result = try tmp.dir.readFileAlloc(io, "out/result.json", t.allocator, .limited(buf.len));
    defer t.allocator.free(result);
    try t.expectEqualStrings(result, out.buffered());
}
