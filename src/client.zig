const std = @import("std");
const attachment = @import("attachment.zig");
const bracketed_paste = @import("bracketed_paste.zig");
const protocol = @import("protocol.zig");
const transport = @import("transport.zig");

const c = @import("c");

const stdin_fd = 0;
const stdout_fd = 1;
const max_pending_output_bytes = protocol.max_payload_bytes;
const input_read_bytes = 4096;

/// Attaches the calling terminal to an already-running daemon. This owns only
/// terminal presentation and framing; session state and pane processes remain
/// exclusively in the daemon.
pub fn requestSplit(socket_path: [*:0]const u8, direction: protocol.Control.Direction) !protocol.ControlResult {
    return requestControl(socket_path, protocol.Control.split(direction), "");
}

pub fn requestControl(socket_path: [*:0]const u8, request: protocol.Control, payload: []const u8) !protocol.ControlResult {
    return sendControl(socket_path, request, payload, null);
}

/// Reuse the identical request ID, sequence witness and payload after an
/// uncertain response. This never automatically retries terminal input.
pub fn requestControlRetry(socket_path: [*:0]const u8, request: protocol.Control, payload: []const u8, retry: @import("request_receipt.zig").Request) !protocol.ControlResult {
    return sendControl(socket_path, request, payload, retry);
}

fn sendControl(socket_path: [*:0]const u8, request: protocol.Control, payload: []const u8, retry: ?@import("request_receipt.zig").Request) !protocol.ControlResult {
    const bytes = try requestControlBytes(socket_path, request, payload, retry, false, null, std.heap.c_allocator);
    defer std.heap.c_allocator.free(bytes);
    if (bytes.len != @sizeOf(protocol.ControlResult)) return error.ControlRejected;
    const result = std.mem.bytesAsValue(protocol.ControlResult, bytes).*;
    if (result.version_ != protocol.Control.version or result.operation != request.operation) return error.IncompatibleProtocol;
    return result;
}

pub fn requestInspect(socket_path: [*:0]const u8, allocator: std.mem.Allocator) ![]u8 {
    return requestList(socket_path, .session_inspect, null, allocator);
}

pub fn requestWindowList(socket_path: [*:0]const u8, window_id: ?u16, allocator: std.mem.Allocator) ![]u8 {
    return requestList(socket_path, .window_list, window_id, allocator);
}

pub fn requestPaneList(socket_path: [*:0]const u8, window_id: ?u16, allocator: std.mem.Allocator) ![]u8 {
    return requestList(socket_path, .pane_list, window_id, allocator);
}

fn requestList(socket_path: [*:0]const u8, operation: protocol.Control.Operation, window_id: ?u16, allocator: std.mem.Allocator) ![]u8 {
    const request = protocol.Control{ .version_ = protocol.Control.version, .operation = @backingInt(operation), .direction = 0, .window_id = window_id orelse std.math.maxInt(u16) };
    return requestText(socket_path, request, "", allocator);
}

pub fn requestText(socket_path: [*:0]const u8, request: protocol.Control, payload: []const u8, allocator: std.mem.Allocator) ![]u8 {
    return requestControlBytes(socket_path, request, payload, null, true, null, allocator);
}

pub fn requestTextUntil(socket_path: [*:0]const u8, request: protocol.Control, payload: []const u8, deadline: u64, allocator: std.mem.Allocator) ![]u8 {
    return requestControlBytes(socket_path, request, payload, null, true, deadline, allocator);
}

fn requestControlBytes(socket_path: [*:0]const u8, request: protocol.Control, payload: []const u8, retry: ?@import("request_receipt.zig").Request, text_response: bool, deadline: ?u64, allocator: std.mem.Allocator) ![]u8 {
    var connection = if (deadline != null) try transport.Connection.connectNonblocking(socket_path) else try transport.Connection.connect(socket_path);
    defer connection.deinit();
    if (!connection.isSameUser()) return error.ForeignSession;
    var outgoing: transport.FrameQueue = .{};
    defer outgoing.deinit(allocator);
    var body: std.ArrayListUnmanaged(u8) = .empty;
    defer body.deinit(allocator);
    if (retry) |value| {
        const envelope = protocol.RetryControl{ .control = request, .request = value };
        try body.appendSlice(allocator, std.mem.asBytes(&envelope));
    } else try body.appendSlice(allocator, std.mem.asBytes(&request));
    try body.appendSlice(allocator, payload);
    try outgoing.enqueue(allocator, if (retry != null) .control_retry else .control, body.items);
    if (deadline) |until| {
        while (!(try outgoing.flush(&connection, allocator))) try pollControl(connection.fd(), c.POLLOUT, until);
    } else try flushBlocking(&outgoing, &connection);
    return receiveControlResponse(&connection, allocator, text_response, deadline orelse monotonicMilliseconds() + 5_000);
}

fn pollControl(fd: c_int, flags: c_short, deadline: u64) !void {
    var poll_fd = [_]c.pollfd{.{ .fd = fd, .events = flags, .revents = 0 }};
    const remaining = deadline -| monotonicMilliseconds();
    if (remaining == 0 or c.poll(&poll_fd, 1, @intCast(@min(remaining, std.math.maxInt(c_int)))) <= 0) return error.ControlTimeout;
}

fn receiveControlResponse(connection: *transport.Connection, allocator: std.mem.Allocator, text_response: bool, deadline: u64) ![]u8 {
    var received: std.ArrayListUnmanaged(u8) = .empty;
    defer received.deinit(allocator);
    var response: std.ArrayListUnmanaged(u8) = .empty;
    defer response.deinit(allocator);
    while (true) {
        if (try protocol.decode(&received)) |message| {
            if (message.tag == .control_error) {
                if (message.payload.len != @sizeOf(protocol.ControlError)) return error.ControlRejected;
                const code = std.enums.fromInt(protocol.ControlError.Code, message.payload[0]) orelse return error.ControlRejected;
                return switch (code) {
                    .operation_failed => error.ControlOperationFailed,
                    .invalid_command => error.InvalidControlCommand,
                    .window_not_found => error.ControlWindowNotFound,
                    .pane_not_found => error.ControlPaneNotFound,
                    .invalid_resize => error.ControlInvalidResize,
                    .spawn_failed => error.ControlSpawnFailed,
                    .request_conflict => error.RequestConflict,
                    .request_expired => error.RequestExpired,
                    .request_unsupported => error.RequestUnsupported,
                    .journal_full => error.JournalLimitReached,
                    .needs_recovery => error.JournalNeedsRecovery,
                    .not_a_run => error.NotARun,
                    .capture_failed => error.CaptureFailed,
                };
            }
            if (message.tag == .control_end) {
                if (message.payload.len != 0) return error.ControlRejected;
                return allocator.dupe(u8, response.items);
            }
            if (message.tag != .control_result) return error.ControlRejected;
            if (!text_response) return allocator.dupe(u8, message.payload);
            if (message.payload.len > 4 * 1024 * 1024 -| response.items.len) return error.ControlResponseTooLarge;
            try response.appendSlice(allocator, message.payload);
            protocol.consume(&received, message);
            continue;
        }
        // Decode has bounded the incomplete frame. One read may finish it
        // and also contain the beginning of the next frame; consume completed
        // frames before reading again instead of capping the coalesced bytes.
        try pollControl(connection.fd(), c.POLLIN, deadline);
        _ = try connection.readInto(&received, allocator);
    }
}

pub fn monotonicMilliseconds() u64 {
    var value: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &value) != 0) return 0;
    return @as(u64, @intCast(value.sec)) * 1000 + @as(u64, @intCast(value.nsec)) / 1_000_000;
}

pub fn requestDelete(socket_path: [*:0]const u8) !void {
    // Deletion does not acquire a presentation slot or resize panes. Tiny
    // synthetic attach geometry can invalidate a multi-pane layout.
    _ = try requestControl(socket_path, .{ .version_ = protocol.Control.version, .operation = @backingInt(protocol.Control.Operation.session_delete), .direction = 0 }, "");
}

pub fn run(socket_path: [*:0]const u8, attach_notice: ?[]const u8) !void {
    var connection = try transport.Connection.connect(socket_path);
    defer connection.deinit();
    if (!connection.isSameUser()) return error.ForeignSession;

    const graphics_mode = attachment.graphicsMode();
    var size = try attachment.terminalSize(stdin_fd, graphics_mode);
    var graphics_used = size.cell_width != 0;
    var outgoing = transport.FrameQueue{};
    defer outgoing.deinit(std.heap.c_allocator);
    try sendAttach(&outgoing, size);
    try flushBlocking(&outgoing, &connection);
    var received: std.ArrayListUnmanaged(u8) = .empty;
    defer received.deinit(std.heap.c_allocator);
    try awaitAccepted(&connection, &received);

    var saved: c.termios = undefined;
    if (c.tcgetattr(stdin_fd, &saved) == -1) return error.TerminalSetupFailed;
    var raw = saved;
    c.cfmakeraw(&raw);
    if (c.tcsetattr(stdin_fd, c.TCSAFLUSH, &raw) == -1) return error.TerminalSetupFailed;
    defer _ = c.tcsetattr(stdin_fd, c.TCSAFLUSH, &saved);
    try writeAll(stdout_fd, "\x1b[?1049h\x1b[?25l\x1b[2J" ++ bracketed_paste.disable);
    defer {
        if (graphics_used) writeAll(stdout_fd, @import("kitty_output.zig").cleanup()) catch {};
        writeAll(stdout_fd, "\x1b[?2026l" ++ bracketed_paste.disable ++ @import("terminal_appearance.zig").unsubscribe ++ "\x1b[0m\x1b[0 q\x1b[?25h\x1b[?1049l") catch {};
    }
    if (attach_notice) |notice| try showAttachNotice(notice, size.columns, connection.fd());

    const stdout_flags = c.fcntl(stdout_fd, c.F_GETFL);
    if (stdout_flags < 0 or c.fcntl(stdout_fd, c.F_SETFL, stdout_flags | c.O_NONBLOCK) < 0) return error.TerminalSetupFailed;
    defer _ = c.fcntl(stdout_fd, c.F_SETFL, stdout_flags);

    const resize_fd = c.yam_resize_watch_start();
    if (resize_fd < 0) return error.ResizeWatchSetupFailed;
    defer c.yam_resize_watch_stop();

    var pending_output: std.ArrayListUnmanaged(u8) = .empty;
    defer pending_output.deinit(std.heap.c_allocator);
    var output_start: usize = 0;
    var server_disconnected = false;
    while (true) {
        var notifications: [256]u8 = undefined;
        const resize_notified = c.read(resize_fd, &notifications, notifications.len) > 0;
        if (attachment.terminalSize(stdin_fd, graphics_mode)) |current_size| {
            // Even if a rapid shrink/grow ends at the original dimensions,
            // the outer terminal may no longer match the daemon's diff base.
            if (resize_notified or !std.meta.eql(current_size, size)) {
                try sendResize(&outgoing, current_size);
                graphics_used = graphics_used or current_size.cell_width != 0;
                size = current_size;
            }
        } else |_| {} // Transient invalid geometry during a drag; retry on notification.

        // Leave a complete frame buffered until stdout makes room. Reading
        // ahead could cut a large clipboard or graphics transaction in half.
        const output_blocked = try stageTerminalOutput(std.heap.c_allocator, &received, &pending_output, &output_start);
        var fds: [4]c.pollfd = undefined;
        fds[0] = .{ .fd = resize_fd, .events = c.POLLIN, .revents = 0 };
        var count: usize = 1;
        const input_index = count;
        // A paste can fill the socket queue faster than the daemon drains it.
        // Wait for space rather than disconnecting mid-paste; reserve a resize frame.
        const input_frame_space = input_read_bytes + 2 * protocol.Header.bytes_len + @sizeOf(protocol.Resize);
        const input_fd: c_int = if (transport.FrameQueue.max_pending_bytes - outgoing.pending() >= input_frame_space) stdin_fd else -1;
        fds[count] = .{ .fd = input_fd, .events = c.POLLIN, .revents = 0 };
        count += 1;
        const socket_index = count;
        const socket_read: c_short = if (output_blocked) 0 else c.POLLIN;
        const socket_write: c_short = if (outgoing.pending() != 0) c.POLLOUT else 0;
        fds[count] = .{ .fd = connection.fd(), .events = socket_read | socket_write, .revents = 0 };
        count += 1;
        const output_index: ?usize = if (output_start < pending_output.items.len) index: {
            fds[count] = .{ .fd = stdout_fd, .events = c.POLLOUT, .revents = 0 };
            count += 1;
            break :index count - 1;
        } else null;
        if (c.poll(&fds, @intCast(count), -1) < 0) {
            if (c.yam_errno_is_eintr()) continue;
            return error.ClientPollFailed;
        }

        const socket_events = fds[socket_index].revents;
        if ((socket_events & (c.POLLHUP | c.POLLERR | c.POLLNVAL)) != 0) {
            server_disconnected = true;
            break;
        }
        if ((socket_events & c.POLLOUT) != 0) _ = try outgoing.flush(&connection, std.heap.c_allocator);
        if ((socket_events & c.POLLIN) != 0) {
            _ = connection.readInto(&received, std.heap.c_allocator) catch {
                server_disconnected = true;
                break;
            };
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
            var input: [input_read_bytes]u8 = undefined;
            const read = c.read(stdin_fd, &input, input.len);
            if (read <= 0) break;
            // Prefix and modal bindings belong to the server so configured
            // bindings, literal prefixes, and future commands have one
            // interpretation regardless of how the client disconnects.
            try send(&outgoing, .input, input[0..@intCast(read)]);
        }
    }
    // EOF and client-side failures are a detach boundary. A server-initiated
    // detach already closed the socket; writing back can raise SIGPIPE before
    // the terminal restoration defers run.
    if (!server_disconnected) {
        send(&outgoing, .detach, "") catch {};
        flushBlocking(&outgoing, &connection) catch {};
    }
}

/// Returns true when the next frame must wait for pending terminal output.
fn stageTerminalOutput(allocator: std.mem.Allocator, received: *std.ArrayListUnmanaged(u8), pending: *std.ArrayListUnmanaged(u8), start: *usize) !bool {
    while (try protocol.decode(received)) |message| {
        if (message.tag == .output) {
            const unread = pending.items[start.*..];
            if (message.payload.len > max_pending_output_bytes - unread.len) return true;
            if (message.payload.len > max_pending_output_bytes - pending.items.len) {
                std.mem.copyForwards(u8, pending.items[0..unread.len], unread);
                pending.items.len = unread.len;
                start.* = 0;
            }
            try pending.appendSlice(allocator, message.payload);
        }
        protocol.consume(received, message);
    }
    return false;
}

test "client backpressures consecutive clipboard frames until stdout drains" {
    const allocator = std.testing.allocator;
    var received: std.ArrayListUnmanaged(u8) = .empty;
    defer received.deinit(allocator);
    var pending: std.ArrayListUnmanaged(u8) = .empty;
    defer pending.deinit(allocator);
    var start: usize = 0;
    const first = try allocator.alloc(u8, max_pending_output_bytes);
    defer allocator.free(first);
    @memset(first, 'A');
    @memcpy(first[0..7], "\x1b]52;c;");
    try protocol.encodeBytes(.output, first, &received, allocator);
    try protocol.encodeBytes(.output, "BBBB\x07", &received, allocator);

    try std.testing.expect(try stageTerminalOutput(allocator, &received, &pending, &start));
    try std.testing.expectEqualSlices(u8, first, pending.items);
    try std.testing.expectEqualStrings("BBBB\x07", (try protocol.decode(&received)).?.payload);
    // A short write leaves the first frame's suffix pending. The next frame
    // can follow it without exceeding the bound or splitting the transaction.
    start = 8;
    try std.testing.expect(!try stageTerminalOutput(allocator, &received, &pending, &start));
    try std.testing.expectEqual(@as(usize, 0), start);
    try std.testing.expectEqualSlices(u8, first[8..], pending.items[0 .. first.len - 8]);
    try std.testing.expectEqualStrings("BBBB\x07", pending.items[first.len - 8 ..]);
    try std.testing.expectEqual(@as(usize, 0), received.items.len);
}

test "client frames prefix bytes without interpreting bindings" {
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    try protocol.encodeBytes(.input, "\x01d\x01\x01", &bytes, std.testing.allocator);
    const message = (try protocol.decode(&bytes)).?;
    try std.testing.expectEqual(protocol.Tag.input, message.tag);
    try std.testing.expectEqualStrings("\x01d\x01\x01", message.payload);
}

/// Show a client-owned message before the daemon's first redraw. An input
/// event dismisses it without consuming the input or altering pane geometry.
fn showAttachNotice(text: []const u8, columns: u16, socket_fd: c_int) !void {
    try writeAll(stdout_fd, "\x1b[H\x1b[7m");
    try writeAll(stdout_fd, text[0..@min(text.len, columns)]);
    try writeAll(stdout_fd, "\x1b[0m");
    var fds = [_]c.pollfd{
        .{ .fd = stdin_fd, .events = c.POLLIN, .revents = 0 },
        .{ .fd = socket_fd, .events = 0, .revents = 0 }, // Wake on disconnect, not on redraw data.
    };
    _ = c.poll(&fds, fds.len, 1_500);
    try writeAll(stdout_fd, "\x1b[H\x1b[2J");
}

fn sendAttach(outgoing: *transport.FrameQueue, size: attachment.Size) !void {
    var attach = protocol.Attach.fromSize(size);
    try outgoing.enqueue(std.heap.c_allocator, .attach, std.mem.asBytes(&attach));
}

fn sendResize(outgoing: *transport.FrameQueue, size: attachment.Size) !void {
    var resize = protocol.Resize.fromSize(size);
    try outgoing.enqueue(std.heap.c_allocator, .resize, std.mem.asBytes(&resize));
}

fn send(outgoing: *transport.FrameQueue, tag: protocol.Tag, payload: []const u8) !void {
    try outgoing.enqueue(std.heap.c_allocator, tag, payload);
}

fn flushBlocking(outgoing: *transport.FrameQueue, connection: *transport.Connection) !void {
    while (!(try outgoing.flush(connection, std.heap.c_allocator))) {
        var fds = [_]c.pollfd{.{ .fd = connection.fd(), .events = c.POLLOUT, .revents = 0 }};
        if (c.poll(&fds, 1, 5_000) <= 0) return error.TransportBackpressure;
    }
}

fn awaitAccepted(connection: *transport.Connection, received: *std.ArrayListUnmanaged(u8)) !void {
    var fds = [_]c.pollfd{.{ .fd = connection.fd(), .events = c.POLLIN, .revents = 0 }};
    if (c.poll(&fds, 1, 5_000) <= 0) return error.HandshakeTimeout;
    _ = try connection.readInto(received, std.heap.c_allocator);
    const message = try protocol.decode(received) orelse return error.IncompleteHandshake;
    if (message.tag != .accepted or message.payload.len != 0) return error.AttachRejected;
    protocol.consume(received, message);
}

fn writeAll(fd: c_int, bytes: []const u8) !void {
    var remaining = bytes;
    while (remaining.len != 0) {
        const count = c.write(fd, remaining.ptr, remaining.len);
        if (count <= 0) return error.TerminalWriteFailed;
        remaining = remaining[@intCast(count)..];
    }
}
