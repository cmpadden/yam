const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const ghostty = b.dependency("ghostty", .{ .target = target, .optimize = optimize });

    const zmux = b.addExecutable(.{
        .name = "zmux",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    zmux.root_module.addCSourceFile(.{ .file = b.path("src/pty_loop.c"), .flags = &.{} });
    zmux.root_module.addIncludePath(ghostty.path("include"));
    zmux.root_module.addCMacro("GHOSTTY_STATIC", "");
    zmux.root_module.linkLibrary(ghostty.artifact("ghostty-vt-static"));
    b.installArtifact(zmux);

    const run = b.addRunArtifact(zmux);
    run.step.dependOn(b.getInstallStep());
    if (b.args) |args| run.addArgs(args);
    const run_step = b.step("run", "Run zmux");
    run_step.dependOn(&run.step);
}
