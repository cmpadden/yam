const std = @import("std");
const translate_c = @import("translate_c");
const package_version = @import("build.zig.zon").version;

fn wuffsDeclarations(b: *std.Build, ghostty: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) !*std.Build.Module {
    const wuffs = ghostty.import_table.get("wuffs") orelse return error.MissingGhosttyWuffs;
    const translated = wuffs.import_table.get("wuffs_c") orelse return error.MissingGhosttyWuffs;
    // Use the same Zig wrapper and generated declarations. Only libghostty's
    // archive supplies the C implementation; importing its build module as-is
    // would also compile that C implementation into the executable.
    const declarations = b.createModule(.{
        .root_source_file = translated.root_source_file,
        .target = target,
        .optimize = optimize,
    });
    for (translated.import_table.keys(), translated.import_table.values()) |name, dependency| {
        declarations.addImport(name, dependency);
    }
    const wrapper = b.createModule(.{
        .root_source_file = wuffs.root_source_file,
        .target = target,
        .optimize = optimize,
    });
    wrapper.addImport("wuffs_c", declarations);
    return wrapper;
}

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const version = b.option([]const u8, "version", "Version string embedded in yam") orelse package_version;
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", version);
    const ghostty = b.dependency("ghostty", .{
        .target = target,
        .optimize = optimize,
        .@"vt-features" = "-glyph_protocol,-color",
    });
    const ghostty_vt = ghostty.artifact("ghostty-vt-static");
    const wuffs = try wuffsDeclarations(b, ghostty_vt.root_module, target, optimize);

    const yam_c_source =
        \\#undef _FORTIFY_SOURCE
        \\#define _FORTIFY_SOURCE 0
        \\#define GHOSTTY_STATIC
        \\#include <errno.h>
        \\#include <fcntl.h>
        \\#include <poll.h>
        \\#include <stdio.h>
        \\#include <stdlib.h>
        \\#include <sys/ioctl.h>
        \\#include <sys/stat.h>
        \\#include <termios.h>
        \\#include <time.h>
        \\#include <unistd.h>
        \\#include <ghostty/vt.h>
        \\#include "pane_bridge.h"
        \\#include "transport_bridge.h"
        \\
    ;
    const yam_c_h = b.addWriteFiles().add("yam_c.h", yam_c_source);
    const c_mod = (try translate_c.init(b, .{
        .source = .{ .file = yam_c_h },
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .include_paths = &.{ b.path("src"), ghostty.path("include") },
    })).mod;
    const c_mod_release_fast = (try translate_c.init(b, .{
        .source = .{ .file = yam_c_h },
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = true,
        .include_paths = &.{ b.path("src"), ghostty.path("include") },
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
    const skill_path = b.path(".agents/skills/yam/SKILL.md");
    const agent_skill = b.createModule(.{ .root_source_file = skill_path });
    const yam_version_macro = b.fmt("\"{s}\"", .{version});
    yam.root_module.addImport("yam_agent_skill", agent_skill);
    yam.root_module.addOptions("build_options", build_options);
    yam.root_module.addImport("c", c_mod);
    yam.root_module.addImport("wuffs", wuffs);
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
    benchmark.root_module.addOptions("build_options", build_options);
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
    frame_tests.root_module.addImport("yam_agent_skill", agent_skill);
    frame_tests.root_module.addOptions("build_options", build_options);
    frame_tests.root_module.addImport("c", c_mod);
    frame_tests.root_module.addImport("wuffs", wuffs);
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
    crash_fixture.root_module.addOptions("build_options", build_options);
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

    const graphics_run = b.addSystemCommand(&.{"python3"});
    graphics_run.addFileArg(b.path("scripts/kitty-graphics.py"));
    graphics_run.addArtifactArg(yam);
    b.step("test-graphics", "Verify Kitty graphics through a live PTY and daemon").dependOn(&graphics_run.step);

    const appearance_test = b.addSystemCommand(&.{"python3"});
    appearance_test.addFileArg(b.path("scripts/terminal-appearance.py"));
    appearance_test.addArtifactArg(yam);
    b.step("test-appearance", "Verify terminal appearance through a live PTY and daemon").dependOn(&appearance_test.step);

    const client_backpressure_test = b.addSystemCommand(&.{"python3"});
    client_backpressure_test.addFileArg(b.path("scripts/client-backpressure.py"));
    client_backpressure_test.addArtifactArg(yam);
    b.step("test-client-backpressure", "Verify client shutdown and input ordering under backpressure").dependOn(&client_backpressure_test.step);

    const terminal_keys_test = b.addSystemCommand(&.{"python3"});
    terminal_keys_test.addFileArg(b.path("scripts/terminal-keys-pty.py"));
    terminal_keys_test.addArtifactArg(yam);
    terminal_keys_test.addFileInput(b.path("scripts/terminal-keys.py"));
    b.step("test-terminal-keys", "Verify Kitty keyboard input and fallback through a live PTY").dependOn(&terminal_keys_test.step);

    const pane_run_test = b.addSystemCommand(&.{"python3"});
    pane_run_test.addFileArg(b.path("scripts/pane-run.py"));
    pane_run_test.addArtifactArg(yam);
    b.step("test-pane-run", "Verify launch, wait, and capture through a live PTY and daemon").dependOn(&pane_run_test.step);

    const skill_test = b.addSystemCommand(&.{"python3"});
    skill_test.addFileArg(b.path("scripts/agent-skills.py"));
    skill_test.addArtifactArg(yam);
    skill_test.addFileArg(skill_path);
    b.step("test-agent-skills", "Verify embedded skill exports and isolated CLI installs").dependOn(&skill_test.step);

    const run_frame_tests = b.addRunArtifact(frame_tests);
    // Discovery scans the whole runtime registry, including fixed metadata
    // fixtures. Keep it beside the checkout-local test durability state, not
    // in the user's registry. A relative path also keeps sockets short.
    run_frame_tests.setCwd(b.path("."));
    run_frame_tests.setEnvironmentVariable("XDG_RUNTIME_DIR", ".zig-cache");
    const test_step = b.step("test", "Run unit tests and CLI help checks");
    test_step.dependOn(&run_frame_tests.step);

    for ([_][]const u8{ "sessions", "session", "window", "pane", "skills", "config" }) |group| {
        const group_help = b.addRunArtifact(yam);
        group_help.addArg(group);
        group_help.expectStdOutMatch(b.fmt("\n  yam {s} ", .{group}));
        group_help.expectStdErrEqual("");
        test_step.dependOn(&group_help.step);
    }

    const unknown_command = b.addRunArtifact(yam);
    unknown_command.addArg("sesions");
    unknown_command.expectExitCode(1);
    unknown_command.expectStdOutEqual("");
    unknown_command.expectStdErrMatch("yam: unknown command \"sesions\"\n\nyam — yet another multiplexer");
    test_step.dependOn(&unknown_command.step);

    const unknown_subcommand = b.addRunArtifact(yam);
    unknown_subcommand.addArgs(&.{ "session", "typo", "name" });
    unknown_subcommand.expectExitCode(1);
    unknown_subcommand.expectStdOutEqual("");
    unknown_subcommand.expectStdErrMatch("yam: unknown subcommand \"typo\" for \"yam session\"\n\nyam session  ");
    unknown_subcommand.expectStdErrMatch("  yam session create [name]");
    test_step.dependOn(&unknown_subcommand.step);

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
