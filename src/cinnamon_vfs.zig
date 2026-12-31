const std = @import("std");
const vfs = @import("tools/vfs.zig");
const Io = std.Io;
const sys = @import("sys");

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    var args = init.minimal.args.iterate();
    _ = args.skip();
    const first = args.next() orelse "";
    if (first.len == 0 or std.mem.eql(u8, first, "--help") or std.mem.eql(u8, first, "-h")) {
        var buf: [256]u8 = undefined;
        var help = Io.File.stdout().writerStreaming(init.io, &buf);
        try help.interface.writeAll("Usage: cinnamon-vfs create [--snapshot|--source] | list | inspect ID | run ID COMMAND... | diff ID [-p] | merge ID [--apply] PATH... | destroy ID\n");
        try help.interface.flush();
        return if (first.len == 0) 2 else 0;
    }
    var rest: std.ArrayList([]const u8) = .empty;
    while (args.next()) |arg| try rest.append(arena, arg);
    var ob: [4096]u8 = undefined;
    var eb: [1024]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(init.io, &ob);
    var stderr = Io.File.stderr().writerStreaming(init.io, &eb);
    if (std.mem.eql(u8, first, "--cinnamon-tool")) {
        if (rest.items.len < 2 or !std.mem.eql(u8, rest.items[0], "vfs")) return 2;
        return vfs.run(arena, init.io, init.environ_map, &stdout.interface, &stderr.interface, rest.items[1..]);
    }
    if (!sys.is_linux) {
        try stderr.interface.writeAll("cinnamon-vfs: private live views need Linux Bubblewrap\n");
        try stderr.interface.flush();
        return 1;
    }
    const script = try std.mem.concat(arena, u8, &.{ "__cinnamon_exe=/proc/$PPID/exe\n", @embedFile("tools/vfs.bash"), "\nm.vfs \"$@\"\n" });
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ "bash", "-o", "pipefail", "-c", script, "cinnamon-vfs", first });
    try argv.appendSlice(arena, rest.items);
    var child = try std.process.spawn(init.io, .{ .argv = argv.items, .environ_map = init.environ_map });
    return switch (try child.wait(init.io)) {
        .exited => |code| code,
        else => 1,
    };
}
