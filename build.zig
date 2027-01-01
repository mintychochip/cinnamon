const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // What differs between Linux and macOS. A module because both roots use it.
    const platform = b.createModule(.{ .root_source_file = b.path("src/core/platform.zig"), .target = target, .optimize = optimize });
    const tui = b.addModule("tui", .{
        .root_source_file = b.path("src/tui.zig"),
        .imports = &.{.{ .name = "platform", .module = platform }},
        .target = target,
        .optimize = optimize,
    });
    const imports: []const std.Build.Module.Import = &.{ .{ .name = "tui", .module = tui }, .{ .name = "platform", .module = platform } };

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .imports = imports,
        .target = target,
        .optimize = optimize,
        .strip = optimize != .debug,
        .single_threaded = true,
    });
    const exe = b.addExecutable(.{ .name = "cinnamon", .root_module = mod });
    const installed = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&installed.step);
    // The name people type.
    const short = b.addSystemCommand(&.{ "ln", "-sfn", "cinnamon", "cmn" });
    short.setCwd(.{ .relative = .{ .base = .install_prefix, .sub_path = "bin" } });
    short.step.dependOn(&installed.step);
    b.getInstallStep().dependOn(&short.step);

    // Bubblewrap and OverlayFS are Linux's.
    if (target.result.os.tag == .linux) {
        const vfs_mod = b.createModule(.{ .root_source_file = b.path("src/cinnamon_vfs.zig"), .imports = imports, .target = target, .optimize = optimize });
        const vfs_exe = b.addExecutable(.{ .name = "cinnamon-vfs", .root_module = vfs_mod });
        b.installArtifact(vfs_exe);
    }

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run cinnamon").dependOn(&run.step);

    // Explicit opt-in: browser tests need local Chromium, not the Zig toolchain alone.
    const browser_suite = b.addSystemCommand(&.{ "python3", "-B", "-m", "cinnamon_e2e.suite" });
    browser_suite.setCwd(b.path("tests"));
    b.step("test-browser", "Run trusted Chromium E2E workflows").dependOn(&browser_suite.step);

    const browser_ab = b.addSystemCommand(&.{ "python3", "-B", "-m", "cinnamon_e2e.benchmark", "--min-speedup", "1.3" });
    browser_ab.setCwd(b.path("tests"));
    b.step("test-browser-ab", "Check trusted E2E latency against Playwright").dependOn(&browser_ab.step);

    const docs = b.addRunArtifact(b.addExecutable(.{
        .name = "docs",
        .root_module = b.createModule(.{ .root_source_file = b.path("docs/build.zig"), .target = b.graph.host }),
    }));
    docs.setCwd(b.path("."));
    docs.addPassthruArgs();
    docs.has_side_effects = true;
    b.step("docs", "Build the docs site into zig-out/docs").dependOn(&docs.step);

    const tests = b.addTest(.{
        .name = "cinnamon-test",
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
    const scene = b.addExecutable(.{
        .name = "scene3d",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/scene3d/main.zig"), .target = target, .optimize = optimize }),
    });
    b.step("scene3d", "Install the headless scene CLI").dependOn(&b.addInstallArtifact(scene, .{}).step);
    const scene_module = b.createModule(.{ .root_source_file = b.path("src/scene3d/root.zig"), .target = target });
    const scene_tests = b.addRunArtifact(b.addTest(.{ .root_module = scene_module }));
    test_step.dependOn(&scene_tests.step);
    inline for (.{ false, true }) |live| {
        const step = if (live) b.step("test-scene3d-live", "Compare scenes with local Blender") else b.step("test-scene3d", "Replay frozen Blender artifacts");
        step.dependOn(&scene_tests.step);
        inline for (.{ "suite", "workflow", "profiles" }) |name| {
            const check = b.addSystemCommand(&.{ "python3", "-B", "tests/scene3d/" ++ name ++ ".py" });
            check.addArtifactArg(scene);
            if (live) check.addArg("--live");
            step.dependOn(&check.step);
        }
        if (live) {
            inline for (.{ "silhouette", "deform", "blend_roundtrip", "usda", "ply", "constraints", "linked", "mesh_edits" }) |name| {
                const check = b.addSystemCommand(&.{ "python3", "-B", "tests/scene3d/" ++ name ++ ".py" });
                check.addArtifactArg(scene);
                step.dependOn(&check.step);
            }
            const report = b.addSystemCommand(&.{ "python3", "-B", "tests/scene3d/parity.py" });
            report.addArtifactArg(scene);
            report.addArg("--live-passed");
            report.step.dependOn(step);
            b.step("scene3d-parity", "Run live checks and index Blender behaviors without probes").dependOn(&report.step);
        }
    }
    const tui_tests = b.addTest(.{ .name = "tui-test", .root_module = tui });
    test_step.dependOn(&b.addRunArtifact(tui_tests).step);
    const radar = b.createModule(.{ .root_source_file = b.path("scripts/model_radar.zig"), .target = b.graph.host });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "model-radar-test", .root_module = radar })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "platform-test", .root_module = platform })).step);

    addMacosCheck(b);
}

/// Compiles the program and its tests for both kinds of Mac, tests included
/// because Zig only checks code something uses. Runs nothing, so it says
/// that the port builds and not that it works.
fn addMacosCheck(b: *std.Build) void {
    const step = b.step("check-macos", "Cross-compile everything for macOS, without running it");
    const audit = b.addSystemCommand(&.{ "python3", "-B", "scripts/check_platform.py" });
    audit.setCwd(b.path("."));
    audit.has_side_effects = true;
    step.dependOn(&audit.step);
    for ([_]std.Target.Cpu.Arch{ .aarch64, .x86_64 }) |arch| {
        const target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .macos });
        const platform = b.createModule(.{ .root_source_file = b.path("src/core/platform.zig"), .target = target, .optimize = .debug });
        const tui = b.createModule(.{ .root_source_file = b.path("src/tui.zig"), .target = target, .optimize = .debug, .imports = &.{.{ .name = "platform", .module = platform }} });
        const root = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .imports = &.{ .{ .name = "tui", .module = tui }, .{ .name = "platform", .module = platform } },
            .target = target,
            .optimize = .debug,
            .single_threaded = true,
        });
        step.dependOn(&b.addExecutable(.{ .name = "cinnamon", .root_module = root }).step);
        for ([_]*std.Build.Module{ root, tui, platform }, [_][]const u8{ "cinnamon-test", "tui-test", "platform-test" }) |module, name|
            step.dependOn(&b.addTest(.{ .name = name, .root_module = module }).step);
    }
}
