const std = @import("std");
const package_version = @import("build.zig.zon").version;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const version = b.option([]const u8, "version", "Version string embedded in yam") orelse package_version;
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", version);
    const ghostty = b.dependency("ghostty", .{ .target = target, .optimize = optimize });

    const yam = b.addExecutable(.{
        .name = "yam",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    yam.root_module.addOptions("build_options", build_options);
    yam.root_module.addCSourceFiles(.{
        .root = b.path("src"),
        .files = &.{ "pane_bridge.c", "transport_bridge.c", "vt_snapshot.c" },
    });
    yam.root_module.addIncludePath(b.path("src"));
    yam.root_module.addIncludePath(ghostty.path("include"));
    yam.root_module.addCMacro("GHOSTTY_STATIC", "");
    yam.root_module.linkLibrary(ghostty.artifact("ghostty-vt-static"));
    b.installArtifact(yam);

    const run = b.addRunArtifact(yam);
    run.step.dependOn(b.getInstallStep());
    if (b.args) |args| run.addArgs(args);
    const run_step = b.step("run", "Run yam");
    run_step.dependOn(&run.step);

    // Benchmarks intentionally use ReleaseFast regardless of the selected
    // development build mode, so measurements represent the shipped hot path.
    const benchmark = b.addExecutable(.{
        .name = "yam-benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/benchmark.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .link_libc = true,
        }),
    });
    benchmark.root_module.addCSourceFiles(.{
        .root = b.path("src"),
        .files = &.{ "pane_bridge.c", "transport_bridge.c", "vt_snapshot.c" },
    });
    benchmark.root_module.addIncludePath(b.path("src"));
    benchmark.root_module.addIncludePath(ghostty.path("include"));
    benchmark.root_module.addCMacro("GHOSTTY_STATIC", "");
    benchmark.root_module.linkLibrary(ghostty.artifact("ghostty-vt-static"));
    const run_benchmark = b.addRunArtifact(benchmark);
    const benchmark_step = b.step("benchmark", "Run common-path performance benchmarks");
    benchmark_step.dependOn(&run_benchmark.step);

    const frame_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    frame_tests.root_module.addOptions("build_options", build_options);
    frame_tests.root_module.addCSourceFiles(.{
        .root = b.path("src"),
        .files = &.{ "pane_bridge.c", "transport_bridge.c", "vt_snapshot.c" },
    });
    frame_tests.root_module.addIncludePath(b.path("src"));
    frame_tests.root_module.addIncludePath(ghostty.path("include"));
    frame_tests.root_module.addCMacro("GHOSTTY_STATIC", "");
    frame_tests.root_module.addCMacro("YAM_TESTING", "1");
    frame_tests.root_module.linkLibrary(ghostty.artifact("ghostty-vt-static"));
    const run_frame_tests = b.addRunArtifact(frame_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_frame_tests.step);
}
