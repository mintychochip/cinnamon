//! Zig 0.17.1 Threaded.processSpawnPosix returns pre-exec errors without
//! waiting for the child or closing its pipes. Exec env first so a missing
//! optional tool is an ordinary child exit, with no extra fork or shell.
const std = @import("std");
const platform = @import("platform");

pub fn argv(gpa: std.mem.Allocator, io: std.Io, args: []const []const u8) ![]const []const u8 {
    // There it's CreateProcess that fails, before there's anything to clean up.
    if (platform.is_windows) return gpa.dupe([]const u8, args);
    const env = "/usr/bin/env";
    try std.Io.Dir.cwd().access(io, env, .{ .execute = true });
    return std.mem.concat(gpa, []const u8, &.{ &.{env}, args });
}

pub fn run(gpa: std.mem.Allocator, io: std.Io, options: std.process.RunOptions) !std.process.RunResult {
    var wrapped = options;
    wrapped.argv = try argv(gpa, io, options.argv);
    defer gpa.free(wrapped.argv);
    const result = try std.process.run(gpa, io, wrapped);
    if (result.term == .exited and result.term.exited == 127) {
        gpa.free(result.stdout);
        gpa.free(result.stderr);
        return error.FileNotFound;
    }
    return result;
}
