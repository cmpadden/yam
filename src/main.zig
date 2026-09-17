const std = @import("std");
const client = @import("client.zig");
const daemon = @import("daemon.zig");
const registry = @import("registry.zig");

const c = @cImport({
    @cInclude("fcntl.h");
    @cInclude("unistd.h");
});

/// Starts one detached server and attaches this terminal as its first client.
/// Discovery/selection is intentionally deferred to the registry CLI step;
/// this establishes the independent process boundary first.
pub fn main(init: std.process.Init) !void {
    if (!try std.Io.File.stdin().isTty(init.io)) {
        std.debug.print("yam: standard input must be a terminal\n", .{});
        return error.NotATerminal;
    }
    const shell = std.process.Environ.getPosix(init.minimal.environ, "SHELL") orelse "/bin/sh";
    const sessions = try registry.discover(std.heap.c_allocator);
    defer std.heap.c_allocator.free(sessions);
    var live: ?registry.Record = null;
    for (sessions) |session| switch (session.liveness) {
        .live => {
            if (live != null) return error.MultipleSessions;
            live = session.record;
        },
        .indeterminate => {},
        .stale => unreachable,
    };
    if (live) |record| {
        const paths = try registry.Paths.init(record.id);
        return client.run(paths.socketPath().ptr);
    }
    try createAndAttach(shell.ptr);
}

fn createAndAttach(shell: [*:0]const u8) !void {
    var value = try daemon.Daemon.create(std.heap.c_allocator, .{ .columns = 80, .rows = 24 });
    const pid = c.fork();
    if (pid < 0) {
        value.deinit();
        return error.DaemonForkFailed;
    }
    if (pid == 0) {
        // A daemon must not retain the invoking terminal's standard streams.
        // Its pane PTYs and listener are independently owned.
        _ = c.setsid();
        const null_fd = c.open("/dev/null", c.O_RDWR);
        if (null_fd >= 0) {
            _ = c.dup2(null_fd, 0);
            _ = c.dup2(null_fd, 1);
            _ = c.dup2(null_fd, 2);
            if (null_fd > 2) _ = c.close(null_fd);
        }
        value.run(shell) catch {};
        value.deinit();
        c._exit(0);
    }
    // Do not deinitialize this inherited copy: Listener.deinit unlinks the
    // child's authoritative socket. Parent exit closes only its descriptor.
    try client.run(value.paths.socketPath().ptr);
}
