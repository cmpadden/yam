const std = @import("std");
const ansi = @import("ansi.zig");
const attachment_mod = @import("attachment.zig");
const compositor = @import("compositor.zig");
const config_mod = @import("config.zig");
const frame = @import("frame.zig");
const layout = @import("layout.zig");
const modal = @import("modal.zig");
const pane_mod = @import("pane.zig");
const output_queue = @import("output_queue.zig");
const session_mod = @import("session.zig");
const server_mod = @import("server.zig");
const window_mod = @import("window.zig");

const c = @cImport({
    @cInclude("fcntl.h");
    @cInclude("poll.h");
    @cInclude("sys/ioctl.h");
    @cInclude("termios.h");
    @cInclude("time.h");
    @cInclude("unistd.h");
});

const stdin_fd = 0;
const stdout_fd = 1;
const render_interval_ms: u64 = 8; // load ceiling: 125 Hz, never an idle tick

/// Geometry supplied by the terminal client at attach time. The session loop
/// deliberately does not query the outer terminal itself.
pub const Size = attachment_mod.Size;

/// The server-side session loop only owns PTYs, terminal state, layout, and
/// rendered bytes. A terminal client owns raw mode, alternate-screen state,
/// and the source of these streams. Keeping that boundary explicit lets the
/// current in-process client use stdio while a later Unix-socket client uses
/// the exact same loop.
pub const DisconnectPolicy = enum {
    /// Preserve today's single-process behavior: an outer-terminal disconnect
    /// ends the in-process session.
    stop_session,
    /// A daemon keeps PTYs and terminal state alive after its client goes
    /// away. The upcoming listener will attach a replacement client.
    retain_session,
};

pub const Attachment = attachment_mod.Attachment;

pub const SessionIo = struct {
    attachment: Attachment,
    disconnect_policy: DisconnectPolicy = .stop_session,
};

const PollTarget = struct { window: session_mod.WindowId, pane: layout.PaneId };
const CloseTarget = PollTarget;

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
        .disconnect_policy = .stop_session,
    });
}

/// Run durable session state against a client-provided byte transport. This is
/// intentionally free of termios, alternate-screen, and direct stdio setup:
/// those belong to the attaching client, not to the eventual daemon.
pub fn runSession(shell: [*:0]const u8, io: SessionIo) !void {
    const allocator = std.heap.c_allocator;
    const config = config_mod.load();
    // Server is the durable owner of both session state and its one optional
    // terminal client. The socket listener will call its attach/detach API.
    var server = try server_mod.Server.init(allocator, io.attachment);
    defer server.deinit();
    const session = &server.session;
    const attachment = &server.attachment;
    var size = server.size;
    const first_window = try createWindow(session, shell, size, "main");
    try session.selectWindow(first_window);
    try session.record(.client_attached, .{}, .none);

    try server.relayout();
    try server.render(config.pane_active_border, null, false, 0, null, true);
    var frame_dirty = false;
    var last_render_ms = monotonicMilliseconds();

    var prefix_pending = false;
    var renaming = false;
    var scrolling = false;
    var scroll_offset: u64 = 0;
    var rename_buffer: [window_mod.NameMax]u8 = undefined;
    var rename_length: usize = 0;
    var picker: ?modal.Picker = null;
    defer if (picker) |*value| value.deinit();
    var running = true;
    // Reused on every event-loop turn; idle polling must not allocate.
    var poll_fds: std.ArrayListUnmanaged(c.pollfd) = .empty;
    defer poll_fds.deinit(allocator);
    var targets: std.ArrayListUnmanaged(?PollTarget) = .empty;
    defer targets.deinit(allocator);
    var closed: std.ArrayListUnmanaged(CloseTarget) = .empty;
    defer closed.deinit(allocator);

    while (running and session.openCount() != 0) {
        poll_fds.clearRetainingCapacity();
        targets.clearRetainingCapacity();
        const input_poll_index: ?usize = if (attachment.value) |client| index: {
            try poll_fds.append(allocator, .{ .fd = client.input_fd, .events = c.POLLIN, .revents = 0 });
            try targets.append(allocator, null);
            break :index poll_fds.items.len - 1;
        } else null;
        const stdout_poll_index: ?usize = if (attachment.value != null and server.presentation.output.pending() != 0) index: {
            try poll_fds.append(allocator, .{ .fd = attachment.value.?.output_fd, .events = c.POLLOUT, .revents = 0 });
            try targets.append(allocator, null);
            break :index poll_fds.items.len - 1;
        } else null;
        for (&session.windows, 0..) |*maybe_window, window_index| {
            if (maybe_window.*) |*window| {
                var iterator = window.panes.iterator();
                while (iterator.next()) |entry| {
                    const handle = entry.value_ptr.handle orelse continue;
                    const events: c_short = @intCast(c.POLLIN | if (entry.value_ptr.inputPending()) c.POLLOUT else 0);
                    try poll_fds.append(allocator, .{ .fd = handle.fd(), .events = events, .revents = 0 });
                    try targets.append(allocator, .{ .window = @intCast(window_index), .pane = entry.key_ptr.* });
                }
            }
        }

        const poll_result = c.poll(poll_fds.items.ptr, @intCast(poll_fds.items.len), pollTimeout(frame_dirty, server.presentation.output.pending(), last_render_ms));
        if (poll_result < 0) continue;
        var redraw = false;
        var layout_changed = false;

        if (stdout_poll_index) |index| {
            if (attachment.value) |client| {
                if ((poll_fds.items[index].revents & c.POLLOUT) != 0) _ = server.presentation.output.flush(allocator, client.output_fd) catch {};
            }
        }

        if (input_poll_index) |input_index| {
            if ((poll_fds.items[input_index].revents & (c.POLLIN | c.POLLHUP | c.POLLERR | c.POLLNVAL)) != 0) {
                var input: [4096]u8 = undefined;
                const client = attachment.value orelse unreachable;
                const count = c.read(client.input_fd, &input, input.len);
                if (count <= 0) {
                    if (io.disconnect_policy == .stop_session) {
                        try session.record(.client_detached, .{}, .none);
                        break;
                    }
                    try server.detach();
                    continue;
                }
                for (input[0..@intCast(count)]) |byte| {
                    if (picker) |*value| {
                        switch (byte) {
                            'q', 0x1b, 0x07 => {
                                value.deinit();
                                picker = null;
                            },
                            '\r', '\n' => if (value.selectedId()) |id| {
                                try session.selectWindow(id);
                                value.deinit();
                                picker = null;
                                layout_changed = true;
                            },
                            0x7f, 0x08 => value.backspace(session),
                            0x0e => value.move(1), // Ctrl-n
                            0x10 => value.move(-1), // Ctrl-p
                            else => if (byte >= 0x20 and byte < 0x7f) value.append(byte, session) catch {},
                        }
                        redraw = true;
                        continue;
                    }
                    if (renaming) {
                        if (byte == '\r' or byte == '\n') {
                            try setWindowName(session, rename_buffer[0..rename_length]);
                            renaming = false;
                        } else if (byte == 0x1b or byte == 0x03) {
                            // Escape and Ctrl-c cancel rename mode without changing
                            // the existing window name.
                            renaming = false;
                        } else if ((byte == 0x7f or byte == 0x08) and rename_length > 0) {
                            rename_length -= 1;
                        } else if (byte >= 0x20 and byte < 0x7f and rename_length < rename_buffer.len - 1) {
                            rename_buffer[rename_length] = byte;
                            rename_length += 1;
                        }
                        redraw = true;
                        continue;
                    }
                    if (scrolling) {
                        const window = session.active();
                        const pane = window.panes.get(window.focused_pane orelse continue) orelse continue;
                        const handle = pane.handle orelse continue;
                        const previous_offset = scroll_offset;
                        switch (byte) {
                            0x15 => scroll_offset = handle.scroll(-@as(i64, @intCast(@max(1, pane.rect.height / 2)))), // Ctrl-u
                            0x04 => scroll_offset = handle.scroll(@intCast(@max(1, pane.rect.height / 2))), // Ctrl-d
                            'k' => scroll_offset = handle.scroll(-1),
                            'j' => scroll_offset = handle.scroll(1),
                            'q', 0x1b, '\r', '\n' => {
                                handle.scrollBottom();
                                scroll_offset = 0;
                                scrolling = false;
                            },
                            else => {},
                        }
                        if (scroll_offset != previous_offset) try session.record(.pane_scrolled, .{ .window = session.active_window, .pane = window.focused_pane }, .{ .scroll_offset = scroll_offset });
                        redraw = true;
                        continue;
                    }
                    if (!prefix_pending) {
                        if (byte == config.prefix) {
                            prefix_pending = true;
                        } else {
                            try writeFocused(session, &.{byte});
                        }
                        continue;
                    }
                    prefix_pending = false;
                    if (byte == config.prefix) {
                        try writeFocused(session, &.{byte});
                    } else switch (byte) {
                        'd' => {
                            if (io.disconnect_policy == .stop_session) {
                                try session.record(.client_detached, .{}, .none);
                                running = false;
                            } else {
                                try server.detach();
                            }
                        },
                        'c' => {
                            var name: [32]u8 = undefined;
                            const value = try std.fmt.bufPrint(&name, "window-{d}", .{session.openCount()});
                            const id = createWindow(session, shell, size, value) catch continue;
                            try session.selectWindow(id);
                            layout_changed = true;
                        },
                        'n' => {
                            try session.nextWindow(1);
                            layout_changed = true;
                        },
                        'p' => {
                            try session.nextWindow(-1);
                            layout_changed = true;
                        },
                        ',' => {
                            renaming = true;
                            rename_length = 0;
                            redraw = true;
                        },
                        'w' => {
                            picker = modal.Picker.init(allocator, session);
                            redraw = true;
                        },
                        '[' => {
                            const window = session.active();
                            const pane = window.panes.get(window.focused_pane orelse continue) orelse continue;
                            const handle = pane.handle orelse continue;
                            scroll_offset = if (handle.scrollbar()) |scrollbar| scrollbar.offset else 0;
                            scrolling = true;
                            redraw = true;
                        },
                        'v', 's' => {
                            const window = session.active();
                            const pane = window.splitFocused(if (byte == 'v') .vertical else .horizontal) catch continue;
                            const handle = pane_mod.Handle.spawn(shell, 1, 1) catch {
                                _ = window.removePane(pane);
                                continue;
                            };
                            window.attachHandle(pane, handle) catch {
                                var owned = handle;
                                owned.deinit();
                                _ = window.removePane(pane);
                                continue;
                            };
                            try session.record(.pane_split, .{ .window = session.active_window, .pane = pane }, .{ .split = if (byte == 'v') .vertical else .horizontal });
                            layout_changed = true;
                        },
                        'o' => {
                            const window = session.active();
                            const previous = window.focused_pane;
                            window.focusNext();
                            if (window.focused_pane) |pane| if (pane != previous) try session.record(.pane_focused, .{ .window = session.active_window, .pane = pane }, .none);
                            redraw = true;
                        },
                        'h', 'j', 'k', 'l' => {
                            const window = session.active();
                            const previous = window.focused_pane;
                            const direction: window_mod.Direction = switch (byte) {
                                'h' => .left,
                                'j' => .down,
                                'k' => .up,
                                'l' => .right,
                                else => unreachable,
                            };
                            window.focusDirection(direction);
                            if (window.focused_pane) |pane| if (pane != previous) try session.record(.pane_focused, .{ .window = session.active_window, .pane = pane }, .none);
                            redraw = true;
                        },
                        'x' => {
                            const window = session.active();
                            if (window.focused_pane) |pane| {
                                if (window.removePane(pane)) try session.record(.pane_closed, .{ .window = session.active_window, .pane = pane }, .none);
                            }
                            layout_changed = true;
                        },
                        else => {},
                    }
                    if (!running or !attachment.attached()) break;
                }
            }
        }

        // Avoid a busy pane monopolizing the event loop. Remaining PTY bytes
        // stay readable and are picked up by the next poll turn.
        var drain_budget: usize = 256 * 1024;
        for (poll_fds.items, targets.items) |poll_fd, maybe_target| {
            if (poll_fd.revents == 0 or drain_budget == 0) continue;
            const target = maybe_target orelse continue;
            const window = &(session.windows[target.window] orelse continue);
            const pane = window.panes.getPtr(target.pane) orelse continue;
            const handle = pane.handle orelse continue;
            if ((poll_fd.revents & c.POLLOUT) != 0) _ = pane.flushInput() catch {};
            // One bounded VT write per pane per poll turn gives stdin and
            // other panes a scheduling point even while a command floods us.
            switch (handle.drain()) {
                .bytes => |count| {
                    drain_budget -= @min(count, drain_budget);
                    if (target.window == session.active_window) redraw = true;
                },
                .would_block, .eof, .failed => {},
            }
        }

        closed.clearRetainingCapacity();
        for (&session.windows, 0..) |*maybe_window, window_index| {
            if (maybe_window.*) |*window| {
                var iterator = window.panes.iterator();
                while (iterator.next()) |entry| {
                    if (entry.value_ptr.handle) |handle| {
                        if (handle.exited()) try closed.append(allocator, .{ .window = @intCast(window_index), .pane = entry.key_ptr.* });
                    }
                }
            }
        }
        for (closed.items) |target| {
            const window = &(session.windows[target.window] orelse continue);
            if (scrolling and target.window == session.active_window and window.focused_pane == target.pane) scrolling = false;
            if (window.removePane(target.pane)) {
                try session.record(.pane_process_exited, .{ .window = target.window, .pane = target.pane }, .none);
                try session.record(.pane_closed, .{ .window = target.window, .pane = target.pane }, .none);
            }
            layout_changed = true;
        }
        for (&session.windows, 0..) |*maybe_window, index| {
            if (maybe_window.*) |*window| {
                if (window.paneCount() == 0) try session.closeWindow(@intCast(index));
            }
        }
        if (session.openCount() == 0) break;

        const new_size = if (attachment.value) |client| terminalSize(client.resize_fd) catch size else size;
        if (new_size.columns != size.columns or new_size.rows != size.rows) {
            size = new_size;
            server.size = size;
            try server.presentation.resize(allocator, size);
            try session.record(.resized, .{}, .{ .resize = .{ .columns = size.columns, .rows = size.rows } });
            layout_changed = true;
        }
        if (layout_changed) {
            try server.relayout();
            redraw = true;
        }
        // A detached daemon keeps draining PTYs but has no outer terminal to
        // present to. Discard presentation dirtiness so it cannot turn into a
        // render-interval busy loop or a stale output queue.
        frame_dirty = attachment.attached() and (frame_dirty or redraw);
        const now = monotonicMilliseconds();
        // Present immediately after idle, then coalesce continuous changes into
        // at most one complete transaction per interval. This is a rate ceiling
        // under load, not a fixed-rate renderer.
        // The terminal stream is ordered and cannot retract bytes already
        // accepted by the kernel. Keep only one complete transaction in
        // flight; while it drains, retain the newest semantic frame instead
        // of queueing stale intermediate scroll states.
        if (attachment.attached() and frame_dirty and server.presentation.output.pending() == 0 and
            (last_render_ms == 0 or now -| last_render_ms >= render_interval_ms))
        {
            try server.render(
                config.pane_active_border,
                if (renaming) rename_buffer[0..rename_length] else null,
                scrolling,
                scroll_offset,
                picker,
                layout_changed or attachment.takeRedraw(),
            );
            frame_dirty = false;
            last_render_ms = now;
        }
    }
    // A client detach is distinct from deletion. The current in-process
    // wrapper still tears down its in-memory state after returning, but it
    // must not forge a deletion event; the daemon will retain it. Explicit
    // deletion and last-window shutdown emit this event.
    if (session.openCount() == 0) try session.record(.session_deleted, .{}, .none);
}

fn createWindow(session: *session_mod.Session, shell: [*:0]const u8, size: Size, name: []const u8) !session_mod.WindowId {
    const id = try session.createWindow(name);
    errdefer session.closeWindow(id) catch {};
    const window = &(session.windows[id].?);
    const pane = window.focused_pane.?;
    const handle = try pane_mod.Handle.spawn(shell, size.columns, size.rows);
    errdefer {
        var owned = handle;
        owned.deinit();
    }
    try window.attachHandle(pane, handle);
    return id;
}

fn relayoutAll(session: *session_mod.Session, size: Size, active_separators: *std.ArrayListUnmanaged(layout.Separator)) !void {
    for (&session.windows, 0..) |*maybe_window, index| {
        if (maybe_window.*) |*window| {
            var scratch: std.ArrayListUnmanaged(layout.Separator) = .empty;
            defer scratch.deinit(session.allocator);
            const separators = if (index == session.active_window) active_separators else &scratch;
            try window.computeRects(.{ .x = 0, .y = 0, .width = size.columns, .height = size.rows }, separators);
            var iterator = window.panes.valueIterator();
            while (iterator.next()) |pane| {
                if (pane.handle) |handle| try handle.resize(pane.rect.width, pane.rect.height);
            }
        }
    }
}

fn render(session: *session_mod.Session, allocator: std.mem.Allocator, desired: *frame.Frame, presented: *frame.Frame, separators: *const std.ArrayListUnmanaged(layout.Separator), render_bytes: *ansi.Buffer, output: *output_queue.Queue, separator_color: u8, rename: ?[]const u8, scrolling: bool, scroll_offset: u64, picker: ?modal.Picker, full: bool) !void {
    // Snapshotting updates libghostty's viewport-derived render state. Read the
    // scrollbar afterward so the overlay reflects the movement just applied.
    var picker_items: [session_mod.MaxWindows]compositor.PickerItem = undefined;
    var picker_view: ?compositor.PickerView = null;
    if (picker) |value| {
        for (value.matches[0..value.match_count], 0..) |id, index| {
            picker_items[index] = .{ .id = id, .name = session.windows[id].?.nameSlice(), .selected = index == value.selected };
        }
        picker_view = .{ .query = value.query.items, .items = picker_items[0..value.match_count] };
    }
    try compositor.compose(allocator, session.active(), separators.items, separator_color, rename, null, picker_view, desired);
    if (scrolling) {
        const window = session.active();
        if (window.panes.get(window.focused_pane orelse return)) |pane| {
            if (pane.handle) |handle| {
                if (handle.scrollbar()) |scrollbar| try compositor.composeScroll(.{
                    .offset = scroll_offset,
                    .maximum = scrollbar.total -| scrollbar.visible_rows,
                }, desired);
            }
        }
    }
    render_bytes.clearRetainingCapacity();
    if (full) try ansi.fullRedraw(allocator, desired, render_bytes) else try ansi.present(allocator, presented, desired, render_bytes);
    try queueTitle(session.active(), render_bytes);
    if (rename) |name| {
        var sequence: [48]u8 = undefined;
        const bytes = try std.fmt.bufPrint(&sequence, "\x1b[?25h\x1b[{d};{d}H", .{
            desired.height,
            compositor.renameCursorX(name.len, desired.width) + 1,
        });
        try render_bytes.appendSlice(allocator, bytes);
    } else if (scrolling) {
        try render_bytes.appendSlice(allocator, "\x1b[?25l");
    } else try queueCursor(session, render_bytes);
    try output.append(allocator, render_bytes.items);
    std.mem.swap(frame.Frame, desired, presented);
}

fn queueTitle(window: *const window_mod.Window, output: *ansi.Buffer) !void {
    try output.appendSlice(std.heap.c_allocator, "\x1b]2;yam: ");
    try output.appendSlice(std.heap.c_allocator, window.nameSlice());
    try output.appendSlice(std.heap.c_allocator, "\x1b\\");
}

fn queueCursor(session: *session_mod.Session, output: *ansi.Buffer) !void {
    const window = session.active();
    const pane = window.panes.get(window.focused_pane orelse return) orelse return;
    const handle = pane.handle orelse return;
    const cursor = handle.cursor() orelse return;
    if (!cursor.visible or pane.rect.width == 0 or pane.rect.height == 0) {
        try output.appendSlice(std.heap.c_allocator, "\x1b[?25l");
        return;
    }
    const x = pane.rect.x + @min(cursor.x, pane.rect.width - 1);
    const y = pane.rect.y + @min(cursor.y, pane.rect.height - 1);
    var sequence: [48]u8 = undefined;
    const bytes = try std.fmt.bufPrint(&sequence, "\x1b[?25h\x1b[{d};{d}H", .{ y + 1, x + 1 });
    try output.appendSlice(std.heap.c_allocator, bytes);
}

fn writeFocused(session: *session_mod.Session, bytes: []const u8) !void {
    const window = session.active();
    const pane_id = window.focused_pane orelse return;
    const pane = window.panes.getPtr(pane_id) orelse return;
    try pane.queueInput(bytes);
    try session.record(.pane_input_accepted, .{ .window = session.active_window, .pane = pane_id }, .{ .bytes = bytes.len });
    _ = try pane.flushInput();
}

fn setWindowName(session: *session_mod.Session, name: []const u8) !void {
    const window = session.active();
    @memset(&window.name, 0);
    const length = @min(name.len, window.name.len - 1);
    @memcpy(window.name[0..length], name[0..length]);
    try session.record(.window_renamed, .{ .window = session.active_window }, .{ .window_name = .fromSlice(window.nameSlice()) });
}

fn monotonicMilliseconds() u64 {
    var value: c.timespec = undefined;
    if (c.clock_gettime(c.CLOCK_MONOTONIC, &value) != 0) return 0;
    return @as(u64, @intCast(value.tv_sec)) * 1000 + @as(u64, @intCast(value.tv_nsec)) / 1_000_000;
}

fn pollTimeout(frame_dirty: bool, queued_output: usize, last_render_ms: u64) c_int {
    if (queued_output != 0) return 25; // POLLOUT normally wakes immediately.
    if (!frame_dirty) return 25; // Resize and child-exit fallback polling.
    const elapsed = monotonicMilliseconds() -| last_render_ms;
    if (elapsed >= render_interval_ms) return 0;
    return @intCast(render_interval_ms - elapsed);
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
