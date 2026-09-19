const std = @import("std");
const attachment = @import("attachment.zig");
const config_mod = @import("config.zig");
const protocol = @import("protocol.zig");
const transport = @import("transport.zig");

const c = @cImport({
    @cDefine("_FORTIFY_SOURCE", "0");
    @cInclude("fcntl.h");
    @cInclude("poll.h");
    @cInclude("sys/ioctl.h");
    @cInclude("termios.h");
    @cInclude("unistd.h");
});

const stdin_fd = 0;
const stdout_fd = 1;
const max_pending_output_bytes: usize = 64 * 1024;

const InputFilter = struct {
    prefix: u8,
    pending: bool = false,

    /// Returns true only for the client-owned detach chord. Every other byte,
    /// including a literal/double prefix, is forwarded unchanged to the mux.
    fn filter(self: *InputFilter, source: []const u8, destination: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator) !bool {
        for (source) |byte| {
            if (self.pending) {
                self.pending = false;
                if (byte == 'd') return true;
                try destination.append(allocator, self.prefix);
                try destination.append(allocator, byte);
                continue;
            }
            if (byte == self.prefix) {
                self.pending = true;
            } else {
                try destination.append(allocator, byte);
            }
        }
        return false;
    }

    fn flushPending(self: *InputFilter, destination: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator) !void {
        if (!self.pending) return;
        self.pending = false;
        try destination.append(allocator, self.prefix);
    }
};

/// Attaches the calling terminal to an already-running daemon. This owns only
/// terminal presentation and framing; session state and pane processes remain
/// exclusively in the daemon.
pub fn requestDelete(socket_path: [*:0]const u8) !void {
    var connection = try transport.Connection.connect(socket_path);
    defer connection.deinit();
    if (!connection.isSameUser()) return error.ForeignSession;
    // Delete is an authenticated command on the same attach transport. It has
    // no terminal presentation requirement, so a tiny valid geometry suffices.
    try sendAttach(&connection, .{ .columns = 3, .rows = 1 });
    var received: std.ArrayListUnmanaged(u8) = .empty;
    defer received.deinit(std.heap.c_allocator);
    try awaitAccepted(&connection, &received);
    try send(&connection, .delete, "");
    try awaitAccepted(&connection, &received);
}

pub fn run(socket_path: [*:0]const u8) !void {
    var connection = try transport.Connection.connect(socket_path);
    defer connection.deinit();
    if (!connection.isSameUser()) return error.ForeignSession;

    var size = try terminalSize(stdin_fd);
    try sendAttach(&connection, size);
    var received: std.ArrayListUnmanaged(u8) = .empty;
    defer received.deinit(std.heap.c_allocator);
    try awaitAccepted(&connection, &received);

    var saved: c.termios = undefined;
    if (c.tcgetattr(stdin_fd, &saved) == -1) return error.TerminalSetupFailed;
    var raw = saved;
    c.cfmakeraw(&raw);
    if (c.tcsetattr(stdin_fd, c.TCSAFLUSH, &raw) == -1) return error.TerminalSetupFailed;
    defer _ = c.tcsetattr(stdin_fd, c.TCSAFLUSH, &saved);
    try writeAll(stdout_fd, "\x1b[?1049h\x1b[?25l\x1b[2J");
    defer writeAll(stdout_fd, "\x1b[0m\x1b[?25h\x1b[?1049l") catch {};

    const stdout_flags = c.fcntl(stdout_fd, c.F_GETFL);
    if (stdout_flags < 0 or c.fcntl(stdout_fd, c.F_SETFL, stdout_flags | c.O_NONBLOCK) < 0) return error.TerminalSetupFailed;
    defer _ = c.fcntl(stdout_fd, c.F_SETFL, stdout_flags);

    var pending_output: std.ArrayListUnmanaged(u8) = .empty;
    defer pending_output.deinit(std.heap.c_allocator);
    var output_start: usize = 0;
    var input_filter = InputFilter{ .prefix = config_mod.load().prefix };
    while (true) {
        var fds: [3]c.pollfd = undefined;
        var count: usize = 0;
        const input_index = count;
        fds[count] = .{ .fd = stdin_fd, .events = c.POLLIN, .revents = 0 };
        count += 1;
        const socket_index = count;
        fds[count] = .{ .fd = connection.fd(), .events = c.POLLIN, .revents = 0 };
        count += 1;
        const output_index: ?usize = if (output_start < pending_output.items.len) index: {
            fds[count] = .{ .fd = stdout_fd, .events = c.POLLOUT, .revents = 0 };
            count += 1;
            break :index count - 1;
        } else null;
        if (c.poll(&fds, @intCast(count), -1) < 0) continue;

        if ((fds[socket_index].revents & (c.POLLIN | c.POLLHUP | c.POLLERR | c.POLLNVAL)) != 0) {
            _ = connection.readInto(&received, std.heap.c_allocator) catch break;
        }
        // The attach acknowledgement and first full redraw can be delivered
        // by one kernel read; process both without dropping the latter.
        while (try protocol.decode(&received)) |message| {
            if (message.tag == .output) {
                if (message.payload.len > max_pending_output_bytes -| (pending_output.items.len - output_start)) return error.ClientBackpressure;
                try pending_output.appendSlice(std.heap.c_allocator, message.payload);
            }
            protocol.consume(&received, message);
        }
        if (output_index) |index| if ((fds[index].revents & c.POLLOUT) != 0) {
            const written = c.write(stdout_fd, pending_output.items[output_start..].ptr, pending_output.items.len - output_start);
            if (written > 0) output_start += @intCast(written);
            if (output_start == pending_output.items.len) {
                pending_output.clearRetainingCapacity();
                output_start = 0;
            }
        };
        if ((fds[input_index].revents & (c.POLLIN | c.POLLHUP | c.POLLERR | c.POLLNVAL)) != 0) {
            var input: [4096]u8 = undefined;
            const read = c.read(stdin_fd, &input, input.len);
            if (read <= 0) break;
            var forwarded: std.ArrayListUnmanaged(u8) = .empty;
            defer forwarded.deinit(std.heap.c_allocator);
            if (try input_filter.filter(input[0..@intCast(read)], &forwarded, std.heap.c_allocator)) {
                try send(&connection, .detach, "");
                return;
            }
            if (forwarded.items.len != 0) try send(&connection, .input, forwarded.items);
        }
        const current_size = terminalSize(stdin_fd) catch size;
        if (current_size.columns != size.columns or current_size.rows != size.rows) {
            try sendResize(&connection, current_size);
            size = current_size;
        }
    }
    // EOF and all client-side failures are a detach boundary. The daemon owns
    // the session and intentionally treats its peer close as the same action.
    var final_input: std.ArrayListUnmanaged(u8) = .empty;
    defer final_input.deinit(std.heap.c_allocator);
    input_filter.flushPending(&final_input, std.heap.c_allocator) catch {};
    if (final_input.items.len != 0) send(&connection, .input, final_input.items) catch {};
    send(&connection, .detach, "") catch {};
}

test "client input filter reserves only the detach chord" {
    var filter = InputFilter{ .prefix = 0x01 };
    var forwarded: std.ArrayListUnmanaged(u8) = .empty;
    defer forwarded.deinit(std.testing.allocator);
    try std.testing.expect(!try filter.filter("a\x01v\x01\x01", &forwarded, std.testing.allocator));
    try std.testing.expectEqualStrings("a\x01v\x01\x01", forwarded.items);
    forwarded.clearRetainingCapacity();
    try std.testing.expect(try filter.filter("\x01d", &forwarded, std.testing.allocator));
    try std.testing.expectEqual(@as(usize, 0), forwarded.items.len);
}

test "client input filter retains a trailing prefix until the next read" {
    var filter = InputFilter{ .prefix = 0x01 };
    var forwarded: std.ArrayListUnmanaged(u8) = .empty;
    defer forwarded.deinit(std.testing.allocator);
    try std.testing.expect(!try filter.filter("\x01", &forwarded, std.testing.allocator));
    try std.testing.expectEqual(@as(usize, 0), forwarded.items.len);
    try std.testing.expect(!try filter.filter("v", &forwarded, std.testing.allocator));
    try std.testing.expectEqualStrings("\x01v", forwarded.items);
}

fn sendAttach(connection: *transport.Connection, size: attachment.Size) !void {
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(std.heap.c_allocator);
    try protocol.encodeFixed(protocol.Attach, .attach, protocol.Attach.init(size.columns, size.rows), &bytes, std.heap.c_allocator);
    if (try connection.write(bytes.items) != bytes.items.len) return error.TransportBackpressure;
}

fn sendResize(connection: *transport.Connection, size: attachment.Size) !void {
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(std.heap.c_allocator);
    try protocol.encodeFixed(protocol.Resize, .resize, .{ .columns_le = size.columns, .rows_le = size.rows }, &bytes, std.heap.c_allocator);
    if (try connection.write(bytes.items) != bytes.items.len) return error.TransportBackpressure;
}

fn send(connection: *transport.Connection, tag: protocol.Tag, payload: []const u8) !void {
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(std.heap.c_allocator);
    try protocol.encodeBytes(tag, payload, &bytes, std.heap.c_allocator);
    if (try connection.write(bytes.items) != bytes.items.len) return error.TransportBackpressure;
}

fn awaitAccepted(connection: *transport.Connection, received: *std.ArrayListUnmanaged(u8)) !void {
    var fds = [_]c.pollfd{.{ .fd = connection.fd(), .events = c.POLLIN, .revents = 0 }};
    if (c.poll(&fds, 1, 5_000) <= 0) return error.HandshakeTimeout;
    _ = try connection.readInto(received, std.heap.c_allocator);
    const message = try protocol.decode(received) orelse return error.IncompleteHandshake;
    if (message.tag != .accepted or message.payload.len != 0) return error.AttachRejected;
    protocol.consume(received, message);
}

fn terminalSize(fd: c_int) !attachment.Size {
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
