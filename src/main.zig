const std = @import("std");
const runtime = @import("runtime.zig");

/// Start a Zig-owned session. C remains the narrow PTY/libghostty bridge;
/// windows, split trees, pane lifecycle, composition, and rendering live here.
pub fn main(init: std.process.Init) !void {
    if (!try std.Io.File.stdin().isTty(init.io)) {
        std.debug.print("yam: standard input must be a terminal\n", .{});
        return error.NotATerminal;
    }

    const shell = std.process.Environ.getPosix(init.minimal.environ, "SHELL") orelse "/bin/sh";
    try runtime.run(shell.ptr);
}
