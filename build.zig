const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const tui = b.addModule("tui", .{
        .root_source_file = b.path("src/tui.zig"),
        .target = target,
        .optimize = optimize,
    });
    const imports: []const std.Build.Module.Import = &.{.{ .name = "tui", .module = tui }};

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .imports = imports,
        .target = target,
        .optimize = optimize,
        .strip = optimize != .debug,
        .single_threaded = true,
    });
    const exe = b.addExecutable(.{ .name = "mcode", .root_module = mod });
    b.installArtifact(exe);

    const vfs_mod = b.createModule(.{ .root_source_file = b.path("src/mcode_vfs.zig"), .target = target, .optimize = optimize });
    const vfs_exe = b.addExecutable(.{ .name = "mcode-vfs", .root_module = vfs_mod });
    b.installArtifact(vfs_exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run mcode").dependOn(&run.step);

    const tests = b.addTest(.{
        .name = "mcode-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .imports = imports,
            .target = target,
            .optimize = .debug,
            .single_threaded = true,
        }),
    });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    const tui_tests = b.addTest(.{ .name = "tui-test", .root_module = tui });
    test_step.dependOn(&b.addRunArtifact(tui_tests).step);
}
