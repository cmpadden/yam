const std = @import("std");
const builtin = @import("builtin");
const package_version = @import("build.zig.zon").version;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const version = b.option([]const u8, "version", "Version string embedded in yam") orelse package_version;
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", version);
    const ghostty = b.dependency("ghostty", .{ .target = target, .optimize = optimize });
    const libc_file = appleSdkLibcFile(b, target, ghostty);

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
    if (libc_file) |file| yam.setLibCFile(file);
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
    if (libc_file) |file| benchmark.setLibCFile(file);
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
    if (libc_file) |file| frame_tests.setLibCFile(file);
    // Separate process fixture uses production storage paths and never forks
    // from the multithreaded unit-test runner. Python supplies SIGKILL/reaping.
    const crash_fixture = b.addExecutable(.{
        .name = "yam-crash-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/crash_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    crash_fixture.root_module.addCSourceFiles(.{
        .root = b.path("src"),
        .files = &.{ "pane_bridge.c", "transport_bridge.c", "vt_snapshot.c" },
    });
    crash_fixture.root_module.addIncludePath(b.path("src"));
    crash_fixture.root_module.addIncludePath(ghostty.path("include"));
    crash_fixture.root_module.addCMacro("GHOSTTY_STATIC", "");
    crash_fixture.root_module.addCMacro("YAM_CRASH_TEST", "1");
    crash_fixture.root_module.linkLibrary(ghostty.artifact("ghostty-vt-static"));
    if (libc_file) |file| crash_fixture.setLibCFile(file);
    const crash_run = b.addSystemCommand(&.{"python3"});
    crash_run.addFileArg(b.path("scripts/durable-crash.py"));
    crash_run.addArtifactArg(crash_fixture);
    crash_run.addArtifactArg(yam);
    const crash_step = b.step("test-crash", "Kill a session owner and recover committed mux state");
    crash_step.dependOn(&crash_run.step);

    const run_frame_tests = b.addRunArtifact(frame_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_frame_tests.step);
}

/// Zig 0.16's bundled float.h lacks the Xcode 27 protocol for requesting
/// INFINITY and NAN. Use Ghostty's compatibility math.h as the libc include
/// directory, matching Ghostty's own Apple SDK configuration.
fn appleSdkLibcFile(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    ghostty: *std.Build.Dependency,
) ?std.Build.LazyPath {
    if (builtin.os.tag != .macos or !target.result.os.tag.isDarwin()) return null;

    var libc = std.zig.LibCInstallation.findNative(b.allocator, b.graph.io, .{
        .environ_map = &b.graph.environ_map,
        .target = &target.result,
        .verbose = false,
    }) catch @panic("unable to find the Apple SDK");
    libc.include_dir = ghostty.path("pkg/apple-sdk/include").getPath(b);

    var stream: std.Io.Writer.Allocating = .init(b.allocator);
    defer stream.deinit();
    libc.render(&stream.writer) catch @panic("unable to render Apple libc configuration");
    return b.addWriteFiles().add("libc.txt", stream.written());
}
