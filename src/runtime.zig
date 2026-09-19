const std = @import("std");
const attachment = @import("attachment.zig");
const server_mod = @import("server.zig");

const c = @cImport({
    @cDefine("_FORTIFY_SOURCE", "0");
    @cInclude("fcntl.h");
    @cInclude("sys/ioctl.h");
    @cInclude("termios.h");
    @cInclude("unistd.h");
});

const stdin_fd = 0;
const stdout_fd = 1;

/// Geometry supplied by the terminal client at attach time. The server retains
/// it after the client disconnects and applies replacements on later attach.
pub const Size = attachment.Size;
pub const Attachment = attachment.Attachment;
pub const DisconnectPolicy = server_mod.DisconnectPolicy;

pub const SessionIo = struct {
    attachment: Attachment,
    disconnect_policy: DisconnectPolicy = .stop_session,
};

/// The in-process terminal wrapper. All session-loop ownership, including
/// input, output, PTY polling, UI dispatch, and rendering, belongs to Server.
pub fn run(shell: [*:0]const u8) !void {
    var saved: c.termios = undefined;
    if (c.tcgetattr(stdin_fd, &saved) == -1) return error.TerminalSetupFailed;
    var raw = saved;
    c.cfmakeraw(&raw);
    if (c.tcsetattr(stdin_fd, c.TCSAFLUSH, &raw) == -1) return error.TerminalSetupFailed;
    defer _ = c.tcsetattr(stdin_fd, c.TCSAFLUSH, &saved);
    try writeAll(stdout_fd, "\x1b[?1049h\x1b[?25l\x1b[2J");
    const stdout_flags = c.fcntl(stdout_fd, c.F_GETFL);
    if (stdout_flags < 0 or c.fcntl(stdout_fd, c.F_SETFL, stdout_flags | c.O_NONBLOCK) < 0) return error.TerminalSetupFailed;
    defer _ = c.fcntl(stdout_fd, c.F_SETFL, stdout_flags);
    defer writeAll(stdout_fd, "\x1b[0m\x1b[?25h\x1b[?1049l") catch {};

    try runSession(shell, .{
        .attachment = .{
            .input_fd = stdin_fd,
            .output_fd = stdout_fd,
            .resize_fd = stdin_fd,
            .size = try terminalSize(stdin_fd),
        },
    });
}

/// Compatibility entry point for an in-process terminal client. This performs
/// no terminal manipulation and hands the entire live loop to Server.
pub fn runSession(shell: [*:0]const u8, io: SessionIo) !void {
    var server = try server_mod.Server.init(std.heap.c_allocator, io.attachment);
    defer server.deinit();
    try server.run(shell, io.disconnect_policy);
}

fn terminalSize(fd: c_int) !Size {
    var value: c.winsize = undefined;
    if (c.ioctl(fd, c.TIOCGWINSZ, &value) == -1 or value.ws_col < 3 or value.ws_row < 1) return error.InvalidTerminalSize;
    return .{ .columns = value.ws_col, .rows = value.ws_row };
}

fn writeAll(fd: c_int, bytes: []const u8) !void {
    var remaining = bytes;
    while (remaining.len != 0) {
        const count = c.write(fd, remaining.ptr, remaining.len);
        if (count <= 0) return error.TerminalWriteFailed;
        remaining = remaining[@intCast(count)..];
    }
}
