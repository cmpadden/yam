const std = @import("std");
const ansi = @import("ansi.zig");
const compositor = @import("compositor.zig");
const config_mod = @import("config.zig");
const frame = @import("frame.zig");
const layout = @import("layout.zig");
const pane_mod = @import("pane.zig");
const session_mod = @import("session.zig");
const window_mod = @import("window.zig");

const c = @cImport({
    @cInclude("poll.h");
    @cInclude("sys/ioctl.h");
    @cInclude("termios.h");
    @cInclude("unistd.h");
});

const stdin_fd = 0;
const stdout_fd = 1;

const Size = struct { columns: u16, rows: u16 };
const PollTarget = struct { window: session_mod.WindowId, pane: layout.PaneId };
const CloseTarget = PollTarget;

pub fn run(shell: [*:0]const u8) !void {
    const allocator = std.heap.c_allocator;
    const config = config_mod.load();
    var saved: c.termios = undefined;
    if (c.tcgetattr(stdin_fd, &saved) == -1) return error.TerminalSetupFailed;
    var raw = saved;
    c.cfmakeraw(&raw);
    if (c.tcsetattr(stdin_fd, c.TCSAFLUSH, &raw) == -1) return error.TerminalSetupFailed;
    defer _ = c.tcsetattr(stdin_fd, c.TCSAFLUSH, &saved);
    try writeAll("\x1b[?1049h\x1b[?25l\x1b[2J");
    defer writeAll("\x1b[0m\x1b[?25h\x1b[?1049l") catch {};

    var size = try terminalSize();
    var session = session_mod.Session.init(allocator);
    defer session.deinit();
    const first_window = try createWindow(&session, shell, size, "main");
    session.active_window = first_window;

    var desired = try frame.Frame.init(allocator, size.columns, size.rows);
    defer desired.deinit();
    var presented = try frame.Frame.init(allocator, size.columns, size.rows);
    defer presented.deinit();
    var separators: std.ArrayListUnmanaged(layout.Separator) = .empty;
    defer separators.deinit(allocator);
    var output: ansi.Buffer = .empty;
    defer output.deinit(allocator);

    try relayoutAll(&session, size, &separators);
    try render(&session, allocator, &desired, &presented, &separators, &output, config.pane_active_border, null, false, 0, true);

    var prefix_pending = false;
    var renaming = false;
    var scrolling = false;
    var scroll_offset: u64 = 0;
    var rename_buffer: [window_mod.NameMax]u8 = undefined;
    var rename_length: usize = 0;
    var running = true;

    while (running and session.openCount() != 0) {
        var poll_fds: std.ArrayListUnmanaged(c.pollfd) = .empty;
        defer poll_fds.deinit(allocator);
        var targets: std.ArrayListUnmanaged(?PollTarget) = .empty;
        defer targets.deinit(allocator);
        try poll_fds.append(allocator, .{ .fd = stdin_fd, .events = c.POLLIN, .revents = 0 });
        try targets.append(allocator, null);
        for (&session.windows, 0..) |*maybe_window, window_index| {
            if (maybe_window.*) |*window| {
                var iterator = window.panes.iterator();
                while (iterator.next()) |entry| {
                    const handle = entry.value_ptr.handle orelse continue;
                    try poll_fds.append(allocator, .{ .fd = handle.fd(), .events = c.POLLIN, .revents = 0 });
                    try targets.append(allocator, .{ .window = @intCast(window_index), .pane = entry.key_ptr.* });
                }
            }
        }

        const poll_result = c.poll(poll_fds.items.ptr, @intCast(poll_fds.items.len), 25);
        if (poll_result < 0) continue;
        var redraw = false;
        var layout_changed = false;

        if ((poll_fds.items[0].revents & c.POLLIN) != 0) {
            var input: [4096]u8 = undefined;
            const count = c.read(stdin_fd, &input, input.len);
            if (count <= 0) break;
            for (input[0..@intCast(count)]) |byte| {
                if (renaming) {
                    if (byte == '\r' or byte == '\n') {
                        setWindowName(session.active(), rename_buffer[0..rename_length]);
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
                    switch (byte) {
                        0x15 => scroll_offset = handle.scroll(-@as(i64, @intCast(@max(1, pane.rect.height / 2)))), // Ctrl-u
                        0x04 => scroll_offset = handle.scroll(@intCast(@max(1, pane.rect.height / 2))), // Ctrl-d
                        'k' => scroll_offset = handle.scroll(-1),
                        'j' => scroll_offset = handle.scroll(1),
                        'q', 0x1b, '\r', '\n' => {
                            handle.scrollBottom();
                            scrolling = false;
                        },
                        else => {},
                    }
                    redraw = true;
                    continue;
                }
                if (!prefix_pending) {
                    if (byte == config.prefix) {
                        prefix_pending = true;
                    } else {
                        try writeFocused(&session, &.{byte});
                    }
                    continue;
                }
                prefix_pending = false;
                if (byte == config.prefix) {
                    try writeFocused(&session, &.{byte});
                } else switch (byte) {
                    'd' => running = false,
                    'c' => {
                        var name: [32]u8 = undefined;
                        const value = try std.fmt.bufPrint(&name, "window-{d}", .{session.openCount()});
                        const id = createWindow(&session, shell, size, value) catch continue;
                        session.active_window = id;
                        layout_changed = true;
                    },
                    'n' => {
                        session.nextWindow(1);
                        layout_changed = true;
                    },
                    'p' => {
                        session.nextWindow(-1);
                        layout_changed = true;
                    },
                    ',' => {
                        renaming = true;
                        rename_length = 0;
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
                        layout_changed = true;
                    },
                    'o' => {
                        session.active().focusNext();
                        redraw = true;
                    },
                    'h' => {
                        session.active().focusDirection(.left);
                        redraw = true;
                    },
                    'j' => {
                        session.active().focusDirection(.down);
                        redraw = true;
                    },
                    'k' => {
                        session.active().focusDirection(.up);
                        redraw = true;
                    },
                    'l' => {
                        session.active().focusDirection(.right);
                        redraw = true;
                    },
                    'x' => {
                        const window = session.active();
                        if (window.focused_pane) |pane| _ = window.removePane(pane);
                        layout_changed = true;
                    },
                    else => {},
                }
                if (!running) break;
            }
        }

        for (poll_fds.items[1..], targets.items[1..]) |poll_fd, maybe_target| {
            if (poll_fd.revents == 0) continue;
            const target = maybe_target.?;
            const window = &(session.windows[target.window] orelse continue);
            const pane = window.panes.getPtr(target.pane) orelse continue;
            const handle = pane.handle orelse continue;
            while (true) switch (handle.drain()) {
                .bytes => {
                    if (target.window == session.active_window) redraw = true;
                },
                .would_block => break,
                .eof, .failed => break,
            };
        }

        var closed: std.ArrayListUnmanaged(CloseTarget) = .empty;
        defer closed.deinit(allocator);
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
            _ = window.removePane(target.pane);
            layout_changed = true;
        }
        for (&session.windows, 0..) |*maybe_window, index| {
            if (maybe_window.*) |*window| {
                if (window.paneCount() == 0) session.closeWindow(@intCast(index));
            }
        }
        if (session.openCount() == 0) break;

        const new_size = terminalSize() catch size;
        if (new_size.columns != size.columns or new_size.rows != size.rows) {
            size = new_size;
            desired.deinit();
            presented.deinit();
            desired = try frame.Frame.init(allocator, size.columns, size.rows);
            presented = try frame.Frame.init(allocator, size.columns, size.rows);
            layout_changed = true;
        }
        if (layout_changed) {
            try relayoutAll(&session, size, &separators);
            redraw = true;
        }
        if (redraw) try render(
            &session,
            allocator,
            &desired,
            &presented,
            &separators,
            &output,
            config.pane_active_border,
            if (renaming) rename_buffer[0..rename_length] else null,
            scrolling,
            scroll_offset,
            layout_changed,
        );
    }
}

fn createWindow(session: *session_mod.Session, shell: [*:0]const u8, size: Size, name: []const u8) !session_mod.WindowId {
    const id = try session.createWindow(name);
    errdefer session.closeWindow(id);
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

fn render(session: *session_mod.Session, allocator: std.mem.Allocator, desired: *frame.Frame, presented: *frame.Frame, separators: *const std.ArrayListUnmanaged(layout.Separator), output: *ansi.Buffer, separator_color: u8, rename: ?[]const u8, scrolling: bool, scroll_offset: u64, full: bool) !void {
    // Snapshotting updates libghostty's viewport-derived render state. Read the
    // scrollbar afterward so the overlay reflects the movement just applied.
    try compositor.compose(allocator, session.active(), separators.items, separator_color, rename, null, desired);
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
    output.clearRetainingCapacity();
    if (full) try ansi.fullRedraw(allocator, desired, output) else try ansi.present(allocator, presented, desired, output);
    try writeAll(output.items);
    try presentTitle(session.active());
    if (rename) |name| {
        var sequence: [48]u8 = undefined;
        const bytes = try std.fmt.bufPrint(&sequence, "\x1b[?25h\x1b[{d};{d}H", .{
            desired.height,
            compositor.renameCursorX(name.len, desired.width) + 1,
        });
        try writeAll(bytes);
    } else if (scrolling) {
        try writeAll("\x1b[?25l");
    } else try presentCursor(session);
    std.mem.swap(frame.Frame, desired, presented);
}

fn presentTitle(window: *const window_mod.Window) !void {
    try writeAll("\x1b]2;yam: ");
    try writeAll(window.nameSlice());
    try writeAll("\x1b\\");
}

fn presentCursor(session: *session_mod.Session) !void {
    const window = session.active();
    const pane = window.panes.get(window.focused_pane orelse return) orelse return;
    const handle = pane.handle orelse return;
    const cursor = handle.cursor() orelse return;
    if (!cursor.visible or pane.rect.width == 0 or pane.rect.height == 0) {
        try writeAll("\x1b[?25l");
        return;
    }
    const x = pane.rect.x + @min(cursor.x, pane.rect.width - 1);
    const y = pane.rect.y + @min(cursor.y, pane.rect.height - 1);
    var sequence: [48]u8 = undefined;
    const bytes = try std.fmt.bufPrint(&sequence, "\x1b[?25h\x1b[{d};{d}H", .{ y + 1, x + 1 });
    try writeAll(bytes);
}

fn writeFocused(session: *session_mod.Session, bytes: []const u8) !void {
    const window = session.active();
    const pane = window.panes.get(window.focused_pane orelse return) orelse return;
    const handle = pane.handle orelse return;
    _ = try handle.write(bytes);
}

fn setWindowName(window: *window_mod.Window, name: []const u8) void {
    @memset(&window.name, 0);
    const length = @min(name.len, window.name.len - 1);
    @memcpy(window.name[0..length], name[0..length]);
}

fn terminalSize() !Size {
    var value: c.winsize = undefined;
    if (c.ioctl(stdin_fd, c.TIOCGWINSZ, &value) == -1 or value.ws_col < 3 or value.ws_row < 1) return error.InvalidTerminalSize;
    return .{ .columns = value.ws_col, .rows = value.ws_row };
}

fn writeAll(bytes: []const u8) !void {
    var remaining = bytes;
    while (remaining.len != 0) {
        const count = c.write(stdout_fd, remaining.ptr, remaining.len);
        if (count <= 0) return error.TerminalWriteFailed;
        remaining = remaining[@intCast(count)..];
    }
}
