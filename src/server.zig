const std = @import("std");
const attachment = @import("attachment.zig");
const ansi = @import("ansi.zig");
const compositor = @import("compositor.zig");
const frame = @import("frame.zig");
const layout = @import("layout.zig");
const modal = @import("modal.zig");
const output_queue = @import("output_queue.zig");
const protocol = @import("protocol.zig");
const session_mod = @import("session.zig");
const transport = @import("transport.zig");
const journal = @import("journal.zig");
const window_mod = @import("window.zig");

const c = @cImport({
    @cInclude("poll.h");
    @cInclude("time.h");
});

const handshake_timeout_ms: u64 = 5_000;
const render_interval_ms: u64 = 8;

pub const PollTarget = struct { window: session_mod.WindowId, pane: layout.PaneId };
pub const CloseTarget = PollTarget;

/// The durable side of the daemon/client boundary. A Server owns session state
/// and the currently attached client slot independently. The runtime renderer
/// is intentionally still separate while its stack-local state is migrated
/// here; no caller may own a Session and attachment independently.
pub const Presentation = struct {
    desired: frame.Frame,
    presented: frame.Frame,
    separators: std.ArrayListUnmanaged(layout.Separator) = .empty,
    render_bytes: ansi.Buffer = .empty,
    output: output_queue.Queue = .{},
    frame_dirty: bool = false,
    last_render_ms: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, size: attachment.Size) !Presentation {
        return .{
            .desired = try frame.Frame.init(allocator, size.columns, size.rows),
            .presented = try frame.Frame.init(allocator, size.columns, size.rows),
        };
    }

    pub fn deinit(self: *Presentation, allocator: std.mem.Allocator) void {
        self.desired.deinit();
        self.presented.deinit();
        self.separators.deinit(allocator);
        self.render_bytes.deinit(allocator);
        self.output.deinit(allocator);
        self.* = undefined;
    }

    pub fn resize(self: *Presentation, allocator: std.mem.Allocator, size: attachment.Size) !void {
        self.desired.deinit();
        self.presented.deinit();
        self.desired = try frame.Frame.init(allocator, size.columns, size.rows);
        errdefer self.desired.deinit();
        self.presented = try frame.Frame.init(allocator, size.columns, size.rows);
        self.frame_dirty = true;
    }
};

/// Transient mux UI belongs to the session server, not a terminal client.
/// It survives a client replacement only where that is meaningful; a future
/// attach transport may explicitly reset modal interaction state.
pub const UiState = struct {
    prefix_pending: bool = false,
    renaming: bool = false,
    scrolling: bool = false,
    scroll_offset: u64 = 0,
    rename_buffer: [window_mod.NameMax]u8 = undefined,
    rename_length: usize = 0,
    picker: ?modal.Picker = null,

    pub fn deinit(self: *UiState) void {
        if (self.picker) |*value| value.deinit();
        self.* = undefined;
    }

    pub fn resetForAttach(self: *UiState) void {
        if (self.picker) |*value| value.deinit();
        self.picker = null;
        self.prefix_pending = false;
        self.renaming = false;
        self.scrolling = false;
        self.scroll_offset = 0;
        self.rename_length = 0;
    }
};

/// A connection accepted by the listener but not yet allowed to mutate the
/// session. It owns the socket until it is promoted to `socket_client` after a
/// complete valid attach handshake.
pub const PendingAttachment = struct {
    connection: transport.Connection,
    received: std.ArrayListUnmanaged(u8) = .empty,
    accepted_at_ms: u64,

    pub fn deinit(self: *PendingAttachment, allocator: std.mem.Allocator) void {
        self.connection.deinit();
        self.received.deinit(allocator);
        self.* = undefined;
    }
};

pub const Server = struct {
    allocator: std.mem.Allocator,
    session: session_mod.Session,
    attachment: attachment.Slot,
    /// A socket attachment owns its accepted connection here. Stdio clients
    /// leave this null because their descriptors are owned by the wrapper.
    socket_client: ?transport.Connection = null,
    /// Bound the unauthenticated/pre-attach surface to a single socket. A
    /// second candidate is rejected by the listener without disturbing an
    /// already attached client or this in-progress handshake.
    pending_attachment: ?PendingAttachment = null,
    /// Incremental bytes received from the active framed socket client.
    active_received: std.ArrayListUnmanaged(u8) = .empty,
    /// Set only by an authenticated active-client delete request. The daemon
    /// loop observes this after acknowledging the request, then removes its
    /// registry/socket and exits.
    delete_requested: bool = false,
    presentation: Presentation,
    ui: UiState = .{},
    /// The daemon loop's lifecycle and render cadence survive attachment
    /// replacement. Runtime supplies terminal setup only.
    running: bool = true,
    last_render_ms: u64 = 0,
    /// Reused each server tick. Poll ownership belongs to the durable server,
    /// even though socket-listener registration is added in the next slice.
    poll_fds: std.ArrayListUnmanaged(c.pollfd) = .empty,
    poll_targets: std.ArrayListUnmanaged(?PollTarget) = .empty,
    closed_panes: std.ArrayListUnmanaged(CloseTarget) = .empty,
    /// Session geometry is retained while detached. An attachment replacement
    /// updates it before the runtime recomputes pane rectangles and emits its
    /// mandatory full redraw.
    size: attachment.Size,

    pub fn init(allocator: std.mem.Allocator, initial_attachment: attachment.Attachment) !Server {
        var value = try initDetached(allocator, initial_attachment.size);
        value.attachment = attachment.Slot.init(initial_attachment);
        return value;
    }

    /// A daemon is allowed to start before its first terminal client connects.
    /// It still needs a nonzero retained geometry to create the initial PTY;
    /// the first attach replaces it and forces a complete redraw.
    pub fn initDetached(allocator: std.mem.Allocator, size: attachment.Size) !Server {
        if (size.columns < 3 or size.rows == 0) return error.InvalidTerminalSize;
        var value: Server = .{
            .allocator = allocator,
            .session = try session_mod.Session.init(allocator),
            .attachment = .{ .value = null },
            .presentation = try Presentation.init(allocator, size),
            .size = size,
        };
        errdefer value.session.deinit();
        return value;
    }

    pub fn deinit(self: *Server) void {
        if (self.pending_attachment) |*pending| pending.deinit(self.allocator);
        if (self.socket_client) |*client| client.deinit();
        self.ui.deinit();
        self.poll_fds.deinit(self.allocator);
        self.poll_targets.deinit(self.allocator);
        self.active_received.deinit(self.allocator);
        self.closed_panes.deinit(self.allocator);
        self.presentation.deinit(self.allocator);
        self.session.deinit();
        self.* = undefined;
    }

    /// Replaces the sole client while retaining all session-owned PTYs, panes,
    /// layouts, and libghostty state. The caller applies the new geometry and
    /// uses `takeRedraw` before presenting any ANSI bytes.
    pub fn attach(self: *Server, client: attachment.Attachment) !void {
        if (self.attachment.attached()) return error.SessionAlreadyAttached;
        const size_changed = client.size.columns != self.size.columns or client.size.rows != self.size.rows;
        self.attachment.attach(client, &self.presentation.output);
        self.ui.resetForAttach();
        self.size = client.size;
        try self.presentation.resize(self.allocator, client.size);
        try self.relayout();
        if (size_changed) try self.session.record(.resized, .{}, .{ .resize = .{ .columns = self.size.columns, .rows = self.size.rows } });
        try self.session.record(.client_attached, .{}, .none);
    }

    pub fn detach(self: *Server) !void {
        if (!self.attachment.attached()) return;
        if (self.socket_client) |*client| client.deinit();
        self.socket_client = null;
        self.active_received.clearRetainingCapacity();
        self.attachment.detach(&self.presentation.output);
        try self.session.record(.client_detached, .{}, .none);
    }

    /// Applies the transport policy at a client boundary. A daemon preserves
    /// session/PTY state on disconnect; the legacy in-process wrapper stops
    /// only its own loop after the detach event has been recorded.
    pub fn clientDisconnected(self: *Server, retain_session: bool) !void {
        if (retain_session) {
            try self.detach();
        } else {
            if (self.attachment.attached()) try self.session.record(.client_detached, .{}, .none);
            self.stop();
        }
    }

    /// Takes ownership of an accepted Unix connection after its attach
    /// handshake has been validated by the transport dispatcher.
    pub fn attachSocket(self: *Server, connection: transport.Connection, size: attachment.Size) !void {
        var owned = connection;
        errdefer owned.deinit();
        if (self.attachment.attached()) return error.SessionAlreadyAttached;
        try self.attach(.{
            .input_fd = owned.fd(),
            .output_fd = owned.fd(),
            .resize_fd = owned.fd(),
            .size = size,
        });
        self.socket_client = owned;
    }

    /// Accepts at most one prospective socket client. The server, rather than
    /// a CLI/listener wrapper, enforces the single active/pending policy.
    /// Returns false when no connection is waiting; rejected excess clients
    /// are closed immediately without disturbing the active attachment.
    pub fn acceptPending(self: *Server, listener: *transport.Listener) !bool {
        var connection = listener.accept() orelse return false;
        if (!connection.isSameUser() or self.attachment.attached() or self.pending_attachment != null) {
            connection.deinit();
            return false;
        }
        try self.beginHandshake(connection);
        return true;
    }

    /// Takes ownership of one prospective connection. The listener must not
    /// call this while a client is attached or another handshake is pending.
    pub fn beginHandshake(self: *Server, connection: transport.Connection) !void {
        if (self.attachment.attached()) return error.SessionAlreadyAttached;
        if (self.pending_attachment != null) return error.HandshakeInProgress;
        self.pending_attachment = .{ .connection = connection, .accepted_at_ms = monotonicMilliseconds() };
    }

    /// Receives the mandatory attach envelope incrementally and atomically
    /// promotes its socket only after validation. `false` means more bytes are
    /// needed; every error closes the candidate and leaves the session intact.
    pub fn advanceHandshake(self: *Server) !bool {
        const pending = &(self.pending_attachment orelse return error.NoPendingHandshake);
        _ = pending.connection.readInto(&pending.received, self.allocator) catch |err| {
            self.abortPendingHandshake();
            return err;
        };
        const message = protocol.decode(&pending.received) catch |err| {
            self.abortPendingHandshake();
            return err;
        } orelse return false;
        var owned = self.pending_attachment.?;
        self.pending_attachment = null;
        defer owned.received.deinit(self.allocator);
        if (message.tag == .ping and message.payload.len == 0) {
            var reply: std.ArrayListUnmanaged(u8) = .empty;
            defer reply.deinit(self.allocator);
            try protocol.encodeBytes(.accepted, "", &reply, self.allocator);
            _ = try owned.connection.write(reply.items);
            owned.connection.deinit();
            return false;
        }
        errdefer owned.connection.deinit();
        try self.attachHandshake(owned.connection, message);
        return true;
    }

    pub fn abortPendingHandshake(self: *Server) void {
        if (self.pending_attachment) |*pending| pending.deinit(self.allocator);
        self.pending_attachment = null;
    }

    /// Returns true only when it discarded an incomplete attach that exceeded
    /// the bounded pre-authentication lifetime.
    pub fn expirePendingHandshake(self: *Server, now_ms: u64) bool {
        const pending = self.pending_attachment orelse return false;
        if (now_ms -| pending.accepted_at_ms < handshake_timeout_ms) return false;
        self.abortPendingHandshake();
        return true;
    }

    /// Validates the mandatory first message before taking ownership of an
    /// accepted connection. Callers keep the connection on validation errors.
    pub fn attachHandshake(self: *Server, connection: transport.Connection, message: protocol.Decoded) !void {
        if (message.tag != .attach or message.payload.len != @sizeOf(protocol.Attach)) return error.InvalidAttach;
        const hello = std.mem.bytesAsValue(protocol.Attach, message.payload).*;
        if (!hello.valid()) return error.IncompatibleProtocol;
        try self.attachSocket(connection, .{ .columns = hello.columns_le, .rows = hello.rows_le });
        try self.queueAccepted();
    }

    /// Reads a prospective client's first envelope without transferring socket
    /// ownership. The listener retains it until this returns a complete,
    /// validated attach message, which prevents partial handshakes from
    /// becoming live session attachments.
    pub fn readAttach(self: *Server, connection: *transport.Connection, buffered: *std.ArrayListUnmanaged(u8)) !bool {
        _ = self;
        _ = try connection.readInto(buffered, std.heap.c_allocator);
        const message = try protocol.decode(buffered) orelse return false;
        defer protocol.consume(buffered, message);
        if (message.tag != .attach or message.payload.len != @sizeOf(protocol.Attach)) return error.InvalidAttach;
        const hello = std.mem.bytesAsValue(protocol.Attach, message.payload).*;
        if (!hello.valid()) return error.IncompatibleProtocol;
        return true;
    }

    /// Reads and dispatches complete frames from the active socket client.
    /// Raw `.input` payloads are returned to the caller because mux prefix/UI
    /// dispatch remains part of the ongoing server-loop migration.
    pub fn advanceSocket(self: *Server) !?[]const u8 {
        const client = &(self.socket_client orelse return error.NoSocketClient);
        _ = client.readInto(&self.active_received, self.allocator) catch {
            // A client crash, EOF, or protocol transport failure is a detach,
            // never a reason to tear down the daemon-owned session/PTYs.
            try self.detach();
            return null;
        };
        const message = protocol.decode(&self.active_received) catch {
            // Do not retain an active connection after malformed framing. A
            // later same-UID client can attach to the unaffected session.
            try self.detach();
            return null;
        } orelse return null;
        switch (message.tag) {
            .input => return message.payload,
            .resize => {
                if (message.payload.len != @sizeOf(protocol.Resize)) return error.InvalidResize;
                const resize_message = std.mem.bytesAsValue(protocol.Resize, message.payload).*;
                if (!resize_message.valid()) return error.InvalidResize;
                _ = try self.resize(.{ .columns = resize_message.columns_le, .rows = resize_message.rows_le });
                try self.queueAccepted();
            },
            .detach => {
                if (message.payload.len != 0) return error.InvalidMessage;
                protocol.consume(&self.active_received, message);
                // Deliberately no acknowledgement: detach immediately closes
                // the client transport after accepting the request.
                try self.detach();
                return null;
            },
            .ping => {
                if (message.payload.len != 0) return error.InvalidMessage;
                try self.queueAccepted();
            },
            .delete => {
                if (message.payload.len != 0) return error.InvalidMessage;
                try self.requestDelete();
                try self.queueAccepted();
            },
            else => return error.UnexpectedMessage,
        }
        protocol.consume(&self.active_received, message);
        return null;
    }

    /// Closes all windows, which destroys their panes and terminates pane
    /// process groups through the existing Pane deinitializer. The listener
    /// performs final socket/registry cleanup after observing this flag.
    fn requestDelete(self: *Server) !void {
        if (self.delete_requested) return;
        while (self.session.order_len != 0) try self.session.closeWindow(self.session.order[0]);
        try self.session.record(.session_deleted, .{}, .none);
        self.delete_requested = true;
    }

    pub fn shouldStop(self: *const Server) bool {
        return !self.running or self.delete_requested or self.session.openCount() == 0;
    }

    pub fn stop(self: *Server) void {
        self.running = false;
    }

    /// Returns the bounded polling delay for the next daemon tick. Rendering
    /// is event-driven; this is a ceiling under sustained PTY input, not an
    /// idle redraw timer.
    pub fn pollTimeout(self: *const Server) c_int {
        const now_ms = monotonicMilliseconds();
        if (self.presentation.output.pending() != 0) return 25;
        if (!self.presentation.frame_dirty) return 25;
        const elapsed = now_ms -| self.last_render_ms;
        if (elapsed >= render_interval_ms) return 0;
        return @intCast(render_interval_ms - elapsed);
    }

    pub fn presentationDue(self: *const Server) bool {
        const now_ms = monotonicMilliseconds();
        return self.attachment.attached() and self.presentation.frame_dirty and
            self.presentation.output.pending() == 0 and
            (self.last_render_ms == 0 or now_ms -| self.last_render_ms >= render_interval_ms);
    }

    pub fn markPresentedNow(self: *Server) void {
        self.presentation.frame_dirty = false;
        self.last_render_ms = monotonicMilliseconds();
    }

    fn queueAccepted(self: *Server) !void {
        try protocol.encodeBytes(.accepted, "", &self.presentation.output.bytes, self.allocator);
    }

    pub fn consumeSocketInput(self: *Server, input: []const u8) void {
        const message = protocol.Decoded{ .tag = .input, .payload = input };
        protocol.consume(&self.active_received, message);
    }

    /// Applies an attached client's current geometry. Socket resize messages
    /// and the in-process SIGWINCH polling path share this state transition.
    /// Returns whether a layout/render invalidation was required.
    pub fn resize(self: *Server, size: attachment.Size) !bool {
        if (size.columns == self.size.columns and size.rows == self.size.rows) return false;
        self.size = size;
        try self.presentation.resize(self.allocator, size);
        try self.session.record(.resized, .{}, .{ .resize = .{ .columns = size.columns, .rows = size.rows } });
        try self.relayout();
        return true;
    }

    pub fn resetPollSet(self: *Server) void {
        self.poll_fds.clearRetainingCapacity();
        self.poll_targets.clearRetainingCapacity();
    }

    pub fn resetClosedPanes(self: *Server) void {
        self.closed_panes.clearRetainingCapacity();
    }

    /// Applies retained server geometry to all panes. This is server work even
    /// while detached; only ANSI presentation belongs to an attachment.
    pub fn relayout(self: *Server) !void {
        for (&self.session.windows, 0..) |*maybe_window, index| {
            if (maybe_window.*) |*window| {
                var scratch: std.ArrayListUnmanaged(layout.Separator) = .empty;
                defer scratch.deinit(self.allocator);
                const separators = if (index == self.session.active_window) &self.presentation.separators else &scratch;
                try window.computeRects(.{ .x = 0, .y = 0, .width = self.size.columns, .height = self.size.rows }, separators);
                var iterator = window.panes.valueIterator();
                while (iterator.next()) |pane| {
                    if (pane.handle) |handle| try handle.resize(pane.rect.width, pane.rect.height);
                }
            }
        }
    }

    /// Builds one complete client presentation from durable session state.
    /// Callers use this for the first attach and after geometry changes.
    pub fn render(self: *Server, separator_color: u8, rename: ?[]const u8, scrolling: bool, scroll_offset: u64, picker: ?modal.Picker, full: bool) !void {
        var picker_items: [session_mod.MaxWindows]compositor.PickerItem = undefined;
        var picker_view: ?compositor.PickerView = null;
        if (picker) |value| {
            for (value.matches[0..value.match_count], 0..) |id, index| {
                picker_items[index] = .{ .id = id, .name = self.session.windows[id].?.nameSlice(), .selected = index == value.selected };
            }
            picker_view = .{ .query = value.query.items, .items = picker_items[0..value.match_count] };
        }
        try compositor.compose(self.allocator, self.session.active(), self.presentation.separators.items, separator_color, rename, null, picker_view, &self.presentation.desired);
        if (scrolling) {
            const window = self.session.active();
            if (window.panes.get(window.focused_pane orelse return)) |pane| {
                if (pane.handle) |handle| {
                    if (handle.scrollbar()) |scrollbar| try compositor.composeScroll(.{
                        .offset = scroll_offset,
                        .maximum = scrollbar.total -| scrollbar.visible_rows,
                    }, &self.presentation.desired);
                }
            }
        }
        self.presentation.render_bytes.clearRetainingCapacity();
        if (full) try ansi.fullRedraw(self.allocator, &self.presentation.desired, &self.presentation.render_bytes) else try ansi.present(self.allocator, &self.presentation.presented, &self.presentation.desired, &self.presentation.render_bytes);
        try queueTitle(self.session.active(), &self.presentation.render_bytes);
        if (rename) |name| {
            var sequence: [48]u8 = undefined;
            const bytes = try std.fmt.bufPrint(&sequence, "\x1b[?25h\x1b[{d};{d}H", .{
                self.presentation.desired.height,
                compositor.renameCursorX(name.len, self.presentation.desired.width) + 1,
            });
            try self.presentation.render_bytes.appendSlice(self.allocator, bytes);
        } else if (scrolling) {
            try self.presentation.render_bytes.appendSlice(self.allocator, "\x1b[?25l");
        } else try queueCursor(&self.session, &self.presentation.render_bytes);
        // The in-process terminal attachment receives ANSI directly. Socket
        // clients receive the same transaction inside one protocol frame so
        // control messages and presentation bytes never share an ambiguous
        // stream.
        if (self.socket_client != null) {
            try protocol.encodeBytes(.output, self.presentation.render_bytes.items, &self.presentation.output.bytes, self.allocator);
        } else {
            try self.presentation.output.append(self.allocator, self.presentation.render_bytes.items);
        }
        std.mem.swap(frame.Frame, &self.presentation.desired, &self.presentation.presented);
    }
};

fn monotonicMilliseconds() u64 {
    var value: c.timespec = undefined;
    if (c.clock_gettime(c.CLOCK_MONOTONIC, &value) != 0) return 0;
    return @as(u64, @intCast(value.tv_sec)) * 1000 + @as(u64, @intCast(value.tv_nsec)) / 1_000_000;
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

test "detached server accepts its first client" {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();

    try std.testing.expect(!server.attachment.attached());
    try server.attach(.{
        .input_fd = 3,
        .output_fd = 4,
        .resize_fd = 3,
        .size = .{ .columns = 120, .rows = 40 },
    });
    try std.testing.expect(server.attachment.attached());
    try std.testing.expect(server.attachment.takeRedraw());
    try std.testing.expectEqual(journal.Kind.resized, server.session.journal.events.items[1].kind);
    try std.testing.expectEqual(journal.Kind.client_attached, server.session.journal.events.items[2].kind);
}

test "server accepts only one pending socket handshake" {
    const path = "/tmp/yam-server-pending-test.sock";
    var listener = try transport.Listener.create(path);
    defer listener.deinit();
    var first = try transport.Connection.connect(path);
    defer first.deinit();
    var second = try transport.Connection.connect(path);
    defer second.deinit();
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    var accepted = false;
    for (0..100) |_| {
        accepted = try server.acceptPending(&listener);
        if (accepted) break;
    }
    try std.testing.expect(accepted);
    try std.testing.expect(server.pending_attachment != null);
    try std.testing.expect(!try server.acceptPending(&listener));
    try std.testing.expect(server.pending_attachment != null);
}

test "server expires an incomplete pending handshake" {
    const path = "/tmp/yam-server-expired-pending-test.sock";
    var listener = try transport.Listener.create(path);
    defer listener.deinit();
    var client = try transport.Connection.connect(path);
    defer client.deinit();
    var incoming: ?transport.Connection = null;
    for (0..100) |_| if (listener.accept()) |connection| {
        incoming = connection;
        break;
    };
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    try server.beginHandshake(incoming orelse return error.TestExpectedConnection);
    const accepted_at = server.pending_attachment.?.accepted_at_ms;
    try std.testing.expect(!server.expirePendingHandshake(accepted_at + handshake_timeout_ms - 1));
    try std.testing.expect(server.expirePendingHandshake(accepted_at + handshake_timeout_ms));
    try std.testing.expect(server.pending_attachment == null);
}

test "server promotes a complete framed socket attach" {
    const path = "/tmp/yam-server-handshake-test.sock";
    var listener = try transport.Listener.create(path);
    defer listener.deinit();
    var client = try transport.Connection.connect(path);
    defer client.deinit();
    var incoming: ?transport.Connection = null;
    for (0..100) |_| {
        if (listener.accept()) |connection| {
            incoming = connection;
            break;
        }
    }
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    try server.beginHandshake(incoming orelse return error.TestExpectedConnection);
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    try protocol.encodeFixed(protocol.Attach, .attach, protocol.Attach.init(120, 40), &bytes, std.testing.allocator);
    _ = try client.write(bytes.items);
    var attached = false;
    for (0..100) |_| {
        attached = try server.advanceHandshake();
        if (attached) break;
    }
    try std.testing.expect(attached);
    try std.testing.expect(server.pending_attachment == null);
    try std.testing.expect(server.socket_client != null);
    try std.testing.expectEqual(@as(u16, 120), server.size.columns);
    const accepted = (try protocol.decode(&server.presentation.output.bytes)).?;
    try std.testing.expectEqual(protocol.Tag.accepted, accepted.tag);
}

test "server dispatches framed socket resize and detach" {
    const path = "/tmp/yam-server-command-test.sock";
    var listener = try transport.Listener.create(path);
    defer listener.deinit();
    var client = try transport.Connection.connect(path);
    defer client.deinit();
    var incoming: ?transport.Connection = null;
    for (0..100) |_| if (listener.accept()) |connection| {
        incoming = connection;
        break;
    };
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    try server.attachSocket(incoming orelse return error.TestExpectedConnection, .{ .columns = 80, .rows = 24 });
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    try protocol.encodeFixed(protocol.Resize, .resize, .{ .columns_le = 100, .rows_le = 30 }, &bytes, std.testing.allocator);
    _ = try client.write(bytes.items);
    for (0..100) |_| {
        _ = try server.advanceSocket();
        if (server.size.columns == 100) break;
    }
    try std.testing.expectEqual(@as(u16, 100), server.size.columns);
    bytes.clearRetainingCapacity();
    try protocol.encodeBytes(.detach, "", &bytes, std.testing.allocator);
    _ = try client.write(bytes.items);
    for (0..100) |_| {
        _ = try server.advanceSocket();
        if (!server.attachment.attached()) break;
    }
    try std.testing.expect(!server.attachment.attached());
}

test "active socket EOF detaches without deleting session state" {
    const path = "/tmp/yam-server-eof-test.sock";
    var listener = try transport.Listener.create(path);
    defer listener.deinit();
    var client = try transport.Connection.connect(path);
    var incoming: ?transport.Connection = null;
    for (0..100) |_| if (listener.accept()) |connection| {
        incoming = connection;
        break;
    };
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    _ = try server.session.createWindow("main");
    try server.attachSocket(incoming orelse return error.TestExpectedConnection, .{ .columns = 80, .rows = 24 });
    client.deinit();
    _ = try server.advanceSocket();
    try std.testing.expect(!server.attachment.attached());
    try std.testing.expectEqual(@as(usize, 1), server.session.openCount());
}

test "server dispatches a framed delete request" {
    const path = "/tmp/yam-server-delete-test.sock";
    var listener = try transport.Listener.create(path);
    defer listener.deinit();
    var client = try transport.Connection.connect(path);
    defer client.deinit();
    var incoming: ?transport.Connection = null;
    for (0..100) |_| if (listener.accept()) |connection| {
        incoming = connection;
        break;
    };
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    _ = try server.session.createWindow("main");
    try server.attachSocket(incoming orelse return error.TestExpectedConnection, .{ .columns = 80, .rows = 24 });
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    try protocol.encodeBytes(.delete, "", &bytes, std.testing.allocator);
    _ = try client.write(bytes.items);
    for (0..100) |_| {
        _ = try server.advanceSocket();
        if (server.shouldStop()) break;
    }
    try std.testing.expect(server.shouldStop());
    try std.testing.expectEqual(@as(usize, 0), server.session.openCount());
}

test "server owns a validated accepted socket attachment" {
    const path = "/tmp/yam-server-attachment-test.sock";
    var listener = try transport.Listener.create(path);
    defer listener.deinit();
    var client = try transport.Connection.connect(path);
    defer client.deinit();
    var incoming: ?transport.Connection = null;
    for (0..100) |_| {
        if (listener.accept()) |connection| {
            incoming = connection;
            break;
        }
    }
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    try server.attachSocket(incoming orelse return error.TestExpectedConnection, .{ .columns = 120, .rows = 40 });
    try std.testing.expect(server.socket_client != null);
    try std.testing.expect(server.attachment.value.?.input_fd >= 0);
    try std.testing.expect(server.attachment.value.?.input_fd != client.fd());
    try server.detach();
    try std.testing.expect(server.socket_client == null);
}

test "server retains session state while replacing its sole attachment" {
    var server = try Server.init(std.testing.allocator, .{
        .input_fd = 1,
        .output_fd = 2,
        .resize_fd = 1,
        .size = .{ .columns = 80, .rows = 24 },
    });
    defer server.deinit();
    _ = try server.session.createWindow("main");

    try server.detach();
    try std.testing.expect(!server.attachment.attached());
    try server.attach(.{
        .input_fd = 3,
        .output_fd = 4,
        .resize_fd = 3,
        .size = .{ .columns = 120, .rows = 40 },
    });
    try std.testing.expectEqual(@as(usize, 1), server.session.openCount());
    try std.testing.expect(server.attachment.takeRedraw());
    try std.testing.expectEqual(@as(c_int, 4), server.attachment.value.?.output_fd);
    try std.testing.expectEqual(@as(u16, 120), server.size.columns);
    try std.testing.expectEqual(@as(u16, 40), server.size.rows);
}
