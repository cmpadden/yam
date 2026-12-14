const std = @import("std");
const translate_c = @import("translate_c");
const package_version = @import("build.zig.zon").version;

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const version = b.option([]const u8, "version", "Version string embedded in yam") orelse package_version;
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", version);
    const ghostty = b.dependency("ghostty", .{
        .target = target,
        .optimize = optimize,
        .@"vt-features" = "-kitty_graphics,-glyph_protocol,-color",
    });
    const ghostty_vt = ghostty.artifact("ghostty-vt-static");

    const c_headers = [_]translate_c.Options.IncludeFile{
        .{ .path = "errno.h", .type = .system },
        .{ .path = "fcntl.h", .type = .system },
        .{ .path = "poll.h", .type = .system },
        .{ .path = "stdio.h", .type = .system },
        .{ .path = "stdlib.h", .type = .system },
        .{ .path = "sys/ioctl.h", .type = .system },
        .{ .path = "sys/stat.h", .type = .system },
        .{ .path = "termios.h", .type = .system },
        .{ .path = "time.h", .type = .system },
        .{ .path = "unistd.h", .type = .system },
        .{ .path = "ghostty/vt.h", .type = .system },
        .{ .path = "pane_bridge.h", .type = .user },
        .{ .path = "transport_bridge.h", .type = .user },
    };
    const c_mod = (try translate_c.init(b, .{
        .source = .{ .includes = .{ .generated_name = "yam_c.h", .files = &c_headers } },
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .include_paths = &.{ b.path("src"), ghostty.path("include") },
        .extra_args = &.{ "-D_FORTIFY_SOURCE=0", "-DGHOSTTY_STATIC" },
    })).mod;
    const c_mod_release_fast = (try translate_c.init(b, .{
        .source = .{ .includes = .{ .generated_name = "yam_c_bench.h", .files = &c_headers } },
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = true,
        .include_paths = &.{ b.path("src"), ghostty.path("include") },
        .extra_args = &.{ "-D_FORTIFY_SOURCE=0", "-DGHOSTTY_STATIC" },
    })).mod;

    const yam = b.addExecutable(.{
        .name = "yam",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const yam_version_macro = b.fmt("\"{s}\"", .{version});
    yam.root_module.addOptions("build_options", build_options);
    yam.root_module.addImport("c", c_mod);
    yam.root_module.addCSourceFiles(.{
        .root = b.path("src"),
        .files = &.{ "pane_bridge.c", "transport_bridge.c" },
    });
    yam.root_module.addIncludePath(b.path("src"));
    yam.root_module.addIncludePath(ghostty.path("include"));
    yam.root_module.addCMacro("GHOSTTY_STATIC", "");
    yam.root_module.addCMacro("YAM_VERSION", yam_version_macro);
    yam.root_module.linkLibrary(ghostty_vt);
    b.installArtifact(yam);

    const run = b.addRunArtifact(yam);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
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
    benchmark.root_module.addImport("c", c_mod_release_fast);
    benchmark.root_module.addCSourceFiles(.{
        .root = b.path("src"),
        .files = &.{ "pane_bridge.c", "transport_bridge.c" },
    });
    benchmark.root_module.addIncludePath(b.path("src"));
    benchmark.root_module.addIncludePath(ghostty.path("include"));
    benchmark.root_module.addCMacro("GHOSTTY_STATIC", "");
    benchmark.root_module.addCMacro("YAM_VERSION", yam_version_macro);
    benchmark.root_module.linkLibrary(ghostty_vt);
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
    frame_tests.root_module.addImport("c", c_mod);
    frame_tests.root_module.addCSourceFiles(.{
        .root = b.path("src"),
        .files = &.{ "pane_bridge.c", "transport_bridge.c" },
    });
    frame_tests.root_module.addIncludePath(b.path("src"));
    frame_tests.root_module.addIncludePath(ghostty.path("include"));
    frame_tests.root_module.addCMacro("GHOSTTY_STATIC", "");
    frame_tests.root_module.addCMacro("YAM_VERSION", yam_version_macro);
    frame_tests.root_module.addCMacro("YAM_TESTING", "1");
    frame_tests.root_module.linkLibrary(ghostty_vt);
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
    crash_fixture.root_module.addImport("c", c_mod);
    crash_fixture.root_module.addCSourceFiles(.{
        .root = b.path("src"),
        .files = &.{ "pane_bridge.c", "transport_bridge.c" },
    });
    crash_fixture.root_module.addIncludePath(b.path("src"));
    crash_fixture.root_module.addIncludePath(ghostty.path("include"));
    crash_fixture.root_module.addCMacro("GHOSTTY_STATIC", "");
    crash_fixture.root_module.addCMacro("YAM_VERSION", yam_version_macro);
    crash_fixture.root_module.addCMacro("YAM_CRASH_TEST", "1");
    crash_fixture.root_module.linkLibrary(ghostty_vt);
    const crash_run = b.addSystemCommand(&.{"python3"});
    crash_run.addFileArg(b.path("scripts/durable-crash.py"));
    crash_run.addArtifactArg(crash_fixture);
    crash_run.addArtifactArg(yam);
    const crash_step = b.step("test-crash", "Kill a session owner and recover committed mux state");
    crash_step.dependOn(&crash_run.step);

    const run_frame_tests = b.addRunArtifact(frame_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_frame_tests.step);

    const verify_exe = b.addExecutable(.{
        .name = "yam-verify",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/verify_cli.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .link_libc = true,
        }),
    });
    verify_exe.root_module.addImport("c", c_mod_release_fast);
    verify_exe.root_module.addCSourceFiles(.{
        .root = b.path("src"),
        .files = &.{ "pane_bridge.c", "transport_bridge.c" },
    });
    verify_exe.root_module.addIncludePath(b.path("src"));
    verify_exe.root_module.addIncludePath(ghostty.path("include"));
    verify_exe.root_module.addCMacro("GHOSTTY_STATIC", "");
    verify_exe.root_module.addCMacro("YAM_VERSION", yam_version_macro);
    verify_exe.root_module.linkLibrary(ghostty_vt);
    const run_verify = b.addRunArtifact(verify_exe);
    run_verify.addPassthruArgs();
    const verify_step = b.step("verify", "Run seeded deterministic simulation verification");
    verify_step.dependOn(&run_verify.step);
}
