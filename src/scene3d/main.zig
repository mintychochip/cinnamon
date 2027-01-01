const std = @import("std");

const scene = @import("root.zig");

pub fn main(init: std.process.Init) u8 {
    var operation: ?usize = null;
    run(init, &operation) catch |err| {
        std.debug.print("{f}\n", .{std.json.fmt(.{ .@"error" = @errorName(err), .operation = operation }, .{})});
        return 1;
    };
    return 0;
}

fn run(init: std.process.Init, operation: *?usize) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 5 or !std.mem.eql(u8, args[1], "run") or !std.mem.eql(u8, args[3], "--out")) return error.ExpectedRunCaseOutDir;
    const cwd = std.Io.Dir.cwd();
    const input = try cwd.readFileAlloc(init.io, args[2], arena, .limited(16 * 1024 * 1024));
    var source = try cwd.openDir(init.io, std.fs.path.dirname(args[2]) orelse ".", .{});
    defer source.close(init.io);
    const job = try scene.run(arena, input, operation, .{ .io = init.io, .directory = source });
    const data = try std.json.Stringify.valueAlloc(arena, job.artifact, .{ .emit_null_optional_fields = false, .whitespace = .indent_2 });
    var out = try cwd.createDirPathOpen(init.io, args[4], .{});
    defer out.close(init.io);
    for (job.files) |file| try out.writeFile(init.io, .{ .sub_path = file.name, .data = file.bytes, .flags = .{ .exclusive = true } });
    try out.writeFile(init.io, .{ .sub_path = "result.json", .data = data, .flags = .{ .exclusive = true } });
}
