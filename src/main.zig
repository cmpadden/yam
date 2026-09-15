const std = @import("std");

extern fn zmux_run_pty_loop(shell: [*:0]const u8) c_int;

/// Start two PTY-backed shells. zmux parses each stream with libghostty and
/// composes the panes, shared separator, focus state, and temporary pane labels.
pub fn main(init: std.process.Init) !void {
    if (!try std.Io.File.stdin().isTty(init.io)) {
        std.debug.print("zmux: standard input must be a terminal\n", .{});
        return error.NotATerminal;
    }

    const shell = std.process.Environ.getPosix(init.minimal.environ, "SHELL") orelse "/bin/sh";
    const status = zmux_run_pty_loop(shell.ptr);
    if (status != 0) std.process.exit(@intCast(status));
}
