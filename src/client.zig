const std = @import("std");
const attachment = @import("attachment.zig");
const bracketed_paste = @import("bracketed_paste.zig");
const kitty_keyboard = @import("kitty_keyboard.zig");
const protocol = @import("protocol.zig");
const transport = @import("transport.zig");

const c = @import("c");

const stdin_fd = 0;
const stdout_fd = 1;
const max_pending_output_bytes = protocol.max_payload_bytes;
const input_read_bytes = 4096;
const terminal_drain_ms = 250;
const terminal_cleanup_ms = 100;
const blocked_socket_check_ms = 50;
const socket_end_events = c.POLLHUP | c.POLLERR | c.POLLNVAL;
const KeyboardMode = enum { disabled, awaiting_query, writing_query, waiting, writing_push, pushed };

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
        while (!(try outgoing.flush(&connection, allocator))) {
            transport.waitReady(connection.fd(), c.POLLOUT, until) catch |err| return if (err == error.PollTimeout) error.ControlTimeout else err;
        }
    } else try flushBlocking(&outgoing, &connection);
    return receiveControlResponse(&connection, allocator, text_response, deadline orelse monotonicMilliseconds() + 5_000);
}

fn receiveControlResponse(connection: *transport.Connection, allocator: std.mem.Allocator, text_response: bool, deadline: u64) ![]u8 {
    var received: std.ArrayListUnmanaged(u8) = .empty;
    defer received.deinit(allocator);
    var response: std.ArrayListUnmanaged(u8) = .empty;
    defer response.deinit(allocator);
    while (true) {
        const message = connection.waitFrame(&received, allocator, deadline) catch |err| return if (err == error.PollTimeout) error.ControlTimeout else err;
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
                .run_not_settled => error.RunNotSettled,
                .invalid_report => error.InvalidReport,
                .no_live_parent => error.NoLiveParent,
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
    }
}

pub const monotonicMilliseconds = transport.monotonicMilliseconds;

pub fn requestDelete(socket_path: [*:0]const u8) !void {
    // Deletion does not acquire a presentation slot or resize panes. Tiny
    // synthetic attach geometry can invalidate a multi-pane layout.
    _ = try requestControl(socket_path, .{ .version_ = protocol.Control.version, .operation = @backingInt(protocol.Control.Operation.session_delete), .direction = 0 }, "");
}

pub fn run(socket_path: [*:0]const u8, attach_notice: ?[]const u8) !void {
    const graphics_mode = attachment.graphicsMode();
    var size = try attachment.terminalSize(stdin_fd, graphics_mode);
    var graphics_used = size.cell_width != 0;
    var outgoing = transport.FrameQueue{};
    defer outgoing.deinit(std.heap.c_allocator);
    var received: std.ArrayListUnmanaged(u8) = .empty;
    defer received.deinit(std.heap.c_allocator);
    var attach_tag: protocol.Tag = if (attachment.kittyKeyboard()) .attach_kitty_confirmed else .attach;
    var connection = attachAttempt(socket_path, &outgoing, &received, size, attach_tag) catch |err| fallback: {
        // An older daemon rejects the unknown tag before attaching. Retry only
        // an explicit rejection, not an uncertain or partially accepted attach.
        if (err != error.AttachRejected or attach_tag != .attach_kitty_confirmed) return err;
        attach_tag = .attach_kitty;
        received.clearRetainingCapacity();
        break :fallback try attachAttempt(socket_path, &outgoing, &received, size, attach_tag);
    };
    defer connection.deinit();
    var keyboard: KeyboardMode = switch (attach_tag) {
        .attach_kitty_confirmed => .awaiting_query,
        .attach_kitty => .waiting,
        else => .disabled,
    };

    // This foreground client does not spawn children. Make EPIPE an ordinary
    // stdout error so terminal restoration runs even for a broken pipe.
    var saved_pipe: std.posix.Sigaction = undefined;
    std.posix.sigaction(.PIPE, &.{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 }, &saved_pipe);
    defer std.posix.sigaction(.PIPE, &saved_pipe, null);

    const stdout_flags = c.fcntl(stdout_fd, c.F_GETFL);
    if (stdout_flags < 0 or c.fcntl(stdout_fd, c.F_SETFL, stdout_flags | c.O_NONBLOCK) < 0) return error.TerminalSetupFailed;
    defer _ = c.fcntl(stdout_fd, c.F_SETFL, stdout_flags);

    var saved: c.termios = undefined;
    if (c.tcgetattr(stdin_fd, &saved) == -1) return error.TerminalSetupFailed;
    var raw = saved;
    c.cfmakeraw(&raw);
    if (c.tcflush(stdin_fd, c.TCIFLUSH) < 0 or c.tcsetattr(stdin_fd, c.TCSANOW, &raw) < 0) return error.TerminalSetupFailed;
    defer {
        // TCSAFLUSH may wait for blocked terminal output. Restore attributes
        // immediately, independently of whether escape cleanup got through.
        while (c.tcsetattr(stdin_fd, c.TCSANOW, &saved) < 0 and c.yam_errno_is_eintr()) {}
        // Flush after restoring: Darwin sets PENDIN when switching back to
        // canonical mode, and TCIFLUSH then clears it without draining output.
        _ = c.tcflush(stdin_fd, c.TCIFLUSH);
    }
    defer cleanupTerminal(keyboard, graphics_used);
    const setup_deadline = monotonicMilliseconds() + 5_000;
    const socket_fd = connection.fd();
    if (!try writeTerminal("\x1b[?1049h\x1b[?25l\x1b[2J" ++ bracketed_paste.disable, setup_deadline, socket_fd)) return;
    if (attach_notice) |notice| if (!try showAttachNotice(notice, size.columns, socket_fd, setup_deadline)) return;
    // Enabling DEC 1004 can immediately produce a focus event. Don't let
    // that synthetic input dismiss the attach notice.
    if (!try writeTerminal(@import("terminal_appearance.zig").focus_subscribe, setup_deadline, socket_fd)) return;

    const resize_fd = c.yam_resize_watch_start();
    if (resize_fd < 0) return error.ResizeWatchSetupFailed;
    defer c.yam_resize_watch_stop();

    var pending_output: std.ArrayListUnmanaged(u8) = .empty;
    defer pending_output.deinit(std.heap.c_allocator);
    var output_start: usize = 0;
    var socket_state: union(enum) { open, draining: u64, closed: u64 } = .open;
    var resize_notified = false;
    var pending_resize: ?attachment.Size = null;
    while (true) {
        if (socket_state == .open) {
            var notifications: [256]u8 = undefined;
            if (c.read(resize_fd, &notifications, notifications.len) > 0) resize_notified = true;
            if (attachment.terminalSize(stdin_fd, graphics_mode)) |current_size| {
                // A shrink/grow can invalidate the diff base even if the
                // sampled size returns to the original dimensions.
                if (resize_notified or !std.meta.eql(current_size, size)) pending_resize = current_size;
                resize_notified = false;
                graphics_used = graphics_used or current_size.cell_width != 0;
                size = current_size;
            } else |_| {} // Keep the invalidation until geometry is valid again.
            // A resize is a single replaceable value until older frames have
            // left the queue. Never replace a partially transmitted frame.
            if (pending_resize != null and outgoing.pending() == 0) {
                try sendResize(&outgoing, pending_resize.?);
                pending_resize = null;
            }
        }

        // Leave a complete frame buffered until stdout makes room. Reading
        // ahead could cut a large clipboard or graphics transaction in half.
        const output_blocked = try stageTerminalOutput(std.heap.c_allocator, &received, &pending_output, &output_start, &keyboard);
        if (socket_state == .closed and output_start == pending_output.items.len) break;
        // Darwin poll can suppress HUP when no events were requested. Request
        // POLLIN in a non-waiting probe while staging can't accept reads;
        // waiting on POLLIN here would spin on the unread suffix.
        if (output_blocked and socket_state == .open and socketEnded(socket_fd)) socket_state = .{ .draining = monotonicMilliseconds() + terminal_drain_ms };
        const remaining = switch (socket_state) {
            .open => null,
            .draining, .closed => |deadline| deadline -| monotonicMilliseconds(),
        };
        if (remaining == 0) break;
        var fds: [4]c.pollfd = undefined;
        fds[0] = .{ .fd = resize_fd, .events = c.POLLIN, .revents = 0 };
        var count: usize = 1;
        const input_index = count;
        // A paste can fill the socket queue faster than the daemon drains it.
        // Wait for space rather than disconnecting mid-paste. A pending resize
        // follows input already read, but precedes further reads from the TTY.
        // Reserve one confirmation: the peer can't request the push until it
        // consumed the query confirmation, so two can never contend for space.
        const input_frame_space = input_read_bytes + protocol.Header.bytes_len +
            @as(usize, if (attach_tag == .attach_kitty_confirmed) protocol.Header.bytes_len else 0);
        const input_fd: c_int = if (socket_state == .open and pending_resize == null and transport.FrameQueue.max_pending_bytes - outgoing.pending() >= input_frame_space) stdin_fd else -1;
        fds[count] = .{ .fd = input_fd, .events = c.POLLIN, .revents = 0 };
        count += 1;
        const socket_index = count;
        const socket_read: c_short = if (output_blocked or socket_state == .closed) 0 else c.POLLIN;
        const socket_write: c_short = if (socket_state == .open and outgoing.pending() != 0) c.POLLOUT else 0;
        const socket_interest = socket_read | socket_write;
        fds[count] = .{ .fd = if (socket_interest != 0) connection.fd() else -1, .events = socket_interest, .revents = 0 };
        count += 1;
        const output_index: ?usize = if (output_start < pending_output.items.len) index: {
            fds[count] = .{ .fd = stdout_fd, .events = c.POLLOUT, .revents = 0 };
            count += 1;
            break :index count - 1;
        } else null;
        const timeout: c_int = if (remaining) |ms| @intCast(ms) else if (socket_read == 0) blocked_socket_check_ms else -1;
        if (c.poll(&fds, @intCast(count), timeout) < 0) {
            if (c.yam_errno_is_eintr()) continue;
            return error.ClientPollFailed;
        }

        if (output_index) |index| {
            try flushTerminalOutput(stdout_fd, fds[index].revents, &pending_output, &output_start);
            if (pending_output.items.len == 0 and (keyboard == .writing_query or keyboard == .writing_push)) {
                keyboard = if (keyboard == .writing_query) .waiting else .pushed;
                // A reply or newly enhanced key can become readable as soon
                // as the write completes. Its input frame must follow the ACK.
                if (socket_state == .open and attach_tag == .attach_kitty_confirmed) try send(&outgoing, .kitty_written, "");
            }
        }

        const socket_events = fds[socket_index].revents;
        if (socket_state == .open and (socket_events & socket_end_events) != 0) socket_state = .{ .draining = monotonicMilliseconds() + terminal_drain_ms };
        if (socket_read != 0 and (socket_events & transport.read_poll_events) != 0) {
            _ = connection.readInto(&received, std.heap.c_allocator) catch |err| switch (err) {
                error.PeerClosed => closed: {
                    if (received.items.len != 0) return error.TruncatedFrame;
                    socket_state = .{ .closed = if (socket_state == .draining) socket_state.draining else monotonicMilliseconds() + terminal_drain_ms };
                    break :closed false;
                },
                else => return err,
            };
        }
        if (socket_state == .open and (socket_events & c.POLLOUT) != 0) _ = try outgoing.flush(&connection, std.heap.c_allocator);
        if (socket_state == .open and (fds[input_index].revents & transport.read_poll_events) != 0) {
            var input: [input_read_bytes]u8 = undefined;
            const read = c.read(stdin_fd, &input, input.len);
            if (read <= 0) break;
            // Prefix and modal bindings belong to the server so configured
            // bindings, literal prefixes, and future commands have one
            // interpretation regardless of how the client disconnects.
            try send(&outgoing, .input, input[0..@intCast(read)]);
        }
    }
    // Only a local EOF needs an explicit detach; closure handles failures.
    if (socket_state == .open) {
        send(&outgoing, .detach, "") catch {};
        flushUntil(&outgoing, &connection, monotonicMilliseconds() + terminal_drain_ms) catch {};
    }
}

fn flushTerminalOutput(fd: c_int, events: c_short, pending: *std.ArrayListUnmanaged(u8), start: *usize) !void {
    if ((events & (c.POLLHUP | c.POLLERR | c.POLLNVAL)) != 0) return error.TerminalWriteFailed;
    if ((events & c.POLLOUT) == 0) return;
    const bytes = pending.items[start.*..];
    const written = c.yam_fd_write_nonblocking(fd, bytes.ptr, bytes.len);
    if (written < 0) return error.TerminalWriteFailed;
    start.* += @intCast(written);
    if (start.* == pending.items.len) {
        pending.clearRetainingCapacity();
        start.* = 0;
    }
}

/// Returns true when the next frame must wait for pending terminal output.
fn stageTerminalOutput(allocator: std.mem.Allocator, received: *std.ArrayListUnmanaged(u8), pending: *std.ArrayListUnmanaged(u8), start: *usize, keyboard: *KeyboardMode) !bool {
    // Isolate each write-confirmed command at its exact stream position,
    // after previous output and before staging the next output frame.
    if (keyboard.* == .writing_query or keyboard.* == .writing_push) return true;
    while (try protocol.decode(received)) |message| {
        if (message.tag == .kitty_query or message.tag == .kitty_keyboard) {
            const query = message.tag == .kitty_query;
            if (keyboard.* != (if (query) KeyboardMode.awaiting_query else .waiting) or message.payload.len != 0) return error.InvalidMessage;
            if (pending.items.len != start.*) return true;
            try pending.appendSlice(allocator, if (query) kitty_keyboard.query else kitty_keyboard.push);
            keyboard.* = if (query) .writing_query else .writing_push;
            protocol.consume(received, message);
            return true;
        }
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

test "stdout retries EAGAIN but reports poll and write failures" {
    const allocator = std.testing.allocator;
    var fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.pipe(&fds));
    defer _ = c.close(fds[0]);
    defer _ = c.close(fds[1]);
    try std.testing.expectEqual(@as(c_int, 0), c.fcntl(fds[1], c.F_SETFL, @as(c_int, c.O_NONBLOCK)));
    const filler: [4096]u8 = @splat(0);
    while (c.yam_fd_write_nonblocking(fds[1], &filler, filler.len) > 0) {}
    // A pipe can refuse PIPE_BUF bytes despite having room for a short write.
    while (c.yam_fd_write_nonblocking(fds[1], &filler, 1) > 0) {}
    var pending: std.ArrayListUnmanaged(u8) = .empty;
    defer pending.deinit(allocator);
    try pending.appendSlice(allocator, "stdout");
    var start: usize = 0;
    try flushTerminalOutput(fds[1], c.POLLOUT, &pending, &start);
    try std.testing.expectEqual(@as(usize, 0), start);
    try std.testing.expectEqualStrings("stdout", pending.items);
    try std.testing.expectError(error.TerminalWriteFailed, flushTerminalOutput(fds[1], c.POLLHUP | c.POLLOUT, &pending, &start));
    try std.testing.expectError(error.TerminalWriteFailed, flushTerminalOutput(-1, c.POLLOUT, &pending, &start));
    try std.testing.expectEqual(@as(usize, 0), start);
}

test "attach accepts fragmented ack and preserves following output" {
    const allocator = std.testing.allocator;
    var endpoint = try @import("test_socket.zig").Path.create();
    defer endpoint.deinit();
    const path = &endpoint.socket;
    var listener = try transport.Listener.create(path);
    defer listener.deinit();
    var connection = try transport.Connection.connect(path);
    defer connection.deinit();
    var peer = listener.accept() orelse return error.TestExpectedConnection;
    defer peer.deinit();
    var frames: std.ArrayListUnmanaged(u8) = .empty;
    defer frames.deinit(allocator);
    try protocol.encodeBytes(.accepted, "", &frames, allocator);
    try protocol.encodeBytes(.output, "redraw", &frames, allocator);
    try std.testing.expectEqual(@as(usize, 2), try peer.write(frames.items[0..2]));
    const writer = try std.Thread.spawn(.{}, struct {
        fn write(socket: *transport.Connection, rest: []const u8) !void {
            _ = c.usleep(20_000);
            try std.testing.expectEqual(rest.len, try socket.write(rest));
        }
    }.write, .{ &peer, frames.items[2..] });
    defer writer.join();
    var received: std.ArrayListUnmanaged(u8) = .empty;
    defer received.deinit(std.heap.c_allocator);
    try awaitAccepted(&connection, &received, monotonicMilliseconds() + 1_000);
    const output = (try protocol.decode(&received)).?;
    try std.testing.expectEqual(protocol.Tag.output, output.tag);
    try std.testing.expectEqualStrings("redraw", output.payload);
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

    var keyboard: KeyboardMode = .disabled;
    try std.testing.expect(try stageTerminalOutput(allocator, &received, &pending, &start, &keyboard));
    try std.testing.expectEqualSlices(u8, first, pending.items);
    try std.testing.expectEqualStrings("BBBB\x07", (try protocol.decode(&received)).?.payload);
    // A short write leaves the first frame's suffix pending. The next frame
    // can follow it without exceeding the bound or splitting the transaction.
    start = 8;
    try std.testing.expect(!try stageTerminalOutput(allocator, &received, &pending, &start, &keyboard));
    try std.testing.expectEqual(@as(usize, 0), start);
    try std.testing.expectEqualSlices(u8, first[8..], pending.items[0 .. first.len - 8]);
    try std.testing.expectEqualStrings("BBBB\x07", pending.items[first.len - 8 ..]);
    try std.testing.expectEqual(@as(usize, 0), received.items.len);
}

test "client stages a Kitty mode push alone and only for an opted-in attachment" {
    const allocator = std.testing.allocator;
    var received: std.ArrayListUnmanaged(u8) = .empty;
    defer received.deinit(allocator);
    var pending: std.ArrayListUnmanaged(u8) = .empty;
    defer pending.deinit(allocator);
    var start: usize = 0;
    try protocol.encodeBytes(.output, "before", &received, allocator);
    try protocol.encodeBytes(.kitty_keyboard, "", &received, allocator);
    try protocol.encodeBytes(.output, "after", &received, allocator);
    var keyboard: KeyboardMode = .waiting;
    try std.testing.expect(try stageTerminalOutput(allocator, &received, &pending, &start, &keyboard));
    try std.testing.expectEqualStrings("before", pending.items);
    try std.testing.expectEqual(KeyboardMode.waiting, keyboard);
    pending.clearRetainingCapacity();
    keyboard = .disabled;
    try std.testing.expectError(error.InvalidMessage, stageTerminalOutput(allocator, &received, &pending, &start, &keyboard));
    keyboard = .waiting;
    try std.testing.expect(try stageTerminalOutput(allocator, &received, &pending, &start, &keyboard));
    try std.testing.expectEqualStrings(kitty_keyboard.push, pending.items);
    try std.testing.expectEqual(KeyboardMode.writing_push, keyboard);
    try std.testing.expect(try stageTerminalOutput(allocator, &received, &pending, &start, &keyboard));
    try std.testing.expectEqualStrings("after", (try protocol.decode(&received)).?.payload);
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
fn showAttachNotice(text: []const u8, columns: u16, socket_fd: c_int, deadline: u64) !bool {
    if (!try writeTerminal("\x1b[H\x1b[7m", deadline, socket_fd)) return false;
    if (!try writeTerminal(text[0..@min(text.len, columns)], deadline, socket_fd)) return false;
    if (!try writeTerminal("\x1b[0m", deadline, socket_fd)) return false;
    const dismiss = monotonicMilliseconds() + 1_500;
    var input = c.pollfd{ .fd = stdin_fd, .events = c.POLLIN, .revents = 0 };
    while (true) {
        if (socketEnded(socket_fd)) break;
        const remaining = dismiss -| monotonicMilliseconds();
        if (remaining == 0 or c.poll(&input, 1, @intCast(@min(remaining, blocked_socket_check_ms))) != 0) break;
    }
    return writeTerminal("\x1b[H\x1b[2J", deadline, socket_fd);
}

fn attachAttempt(socket_path: [*:0]const u8, outgoing: *transport.FrameQueue, received: *std.ArrayListUnmanaged(u8), size: attachment.Size, tag: protocol.Tag) !transport.Connection {
    var connection = try transport.Connection.connect(socket_path);
    errdefer connection.deinit();
    if (!connection.isSameUser()) return error.ForeignSession;
    const attach = protocol.Attach.fromSize(size);
    try send(outgoing, tag, std.mem.asBytes(&attach));
    try flushBlocking(outgoing, &connection);
    try awaitAccepted(&connection, received, monotonicMilliseconds() + 5_000);
    return connection;
}

fn sendResize(outgoing: *transport.FrameQueue, size: attachment.Size) !void {
    var resize = protocol.Resize.fromSize(size);
    try outgoing.enqueue(std.heap.c_allocator, .resize, std.mem.asBytes(&resize));
}

fn send(outgoing: *transport.FrameQueue, tag: protocol.Tag, payload: []const u8) !void {
    try outgoing.enqueue(std.heap.c_allocator, tag, payload);
}

fn flushBlocking(outgoing: *transport.FrameQueue, connection: *transport.Connection) !void {
    return flushUntil(outgoing, connection, monotonicMilliseconds() + 5_000);
}

fn flushUntil(outgoing: *transport.FrameQueue, connection: *transport.Connection, deadline: u64) !void {
    while (!(try outgoing.flush(connection, std.heap.c_allocator))) {
        transport.waitReady(connection.fd(), c.POLLOUT, deadline) catch |err| return if (err == error.PollTimeout) error.TransportBackpressure else err;
    }
}

fn awaitAccepted(connection: *transport.Connection, received: *std.ArrayListUnmanaged(u8), deadline: u64) !void {
    const message = connection.waitFrame(received, std.heap.c_allocator, deadline) catch |err| return if (err == error.PollTimeout) error.HandshakeTimeout else err;
    if (message.tag == .rejected and message.payload.len == 0) return error.AttachRejected;
    if (message.tag != .accepted or message.payload.len != 0) return error.InvalidMessage;
    protocol.consume(received, message);
}

fn socketEnded(fd: c_int) bool {
    var probe = c.pollfd{ .fd = fd, .events = c.POLLIN, .revents = 0 };
    return c.poll(&probe, 1, 0) > 0 and (probe.revents & socket_end_events) != 0;
}

/// For startup only, stop if the socket closes while stdout is unavailable.
/// Cleanup owns a single short deadline and has no dependency on the peer.
fn writeTerminal(bytes: []const u8, deadline: u64, socket_fd: ?c_int) !bool {
    var remaining = bytes;
    var output = c.pollfd{ .fd = stdout_fd, .events = c.POLLOUT, .revents = 0 };
    while (remaining.len != 0) {
        const time_left = deadline -| monotonicMilliseconds();
        if (time_left == 0) return error.TerminalWriteTimeout;
        const count = c.yam_fd_write_nonblocking(stdout_fd, remaining.ptr, remaining.len);
        if (count < 0) return error.TerminalWriteFailed;
        if (count > 0) {
            remaining = remaining[@intCast(count)..];
            continue;
        }
        if (socket_fd) |fd| if (socketEnded(fd)) return false;
        const interval = if (socket_fd != null) @min(time_left, blocked_socket_check_ms) else time_left;
        const result = c.poll(&output, 1, @intCast(interval));
        if (result < 0 and c.yam_errno_is_eintr()) continue;
        if (result < 0 or (output.revents & socket_end_events) != 0) return error.TerminalWriteFailed;
    }
    return true;
}

fn cleanupTerminal(keyboard: KeyboardMode, graphics_used: bool) void {
    const terminal_appearance = @import("terminal_appearance.zig");
    const deadline = monotonicMilliseconds() + terminal_cleanup_ms;
    // The keyboard stack is per screen. Undo only our completed push, before
    // returning to the main screen. If stdout stays blocked the sequence may
    // be lost, but termios restoration does not depend on it.
    if (keyboard == .pushed) _ = writeTerminal(kitty_keyboard.pop, deadline, null) catch false;
    if (graphics_used) _ = writeTerminal(@import("kitty_output.zig").cleanup(), deadline, null) catch false;
    _ = writeTerminal("\x1b[?2026l" ++ @import("ansi.zig").clear_progress ++ bracketed_paste.disable ++ terminal_appearance.focus_unsubscribe ++ terminal_appearance.unsubscribe ++ "\x1b[0m\x1b[0 q\x1b[?25h\x1b[?1049l", deadline, null) catch false;
}
