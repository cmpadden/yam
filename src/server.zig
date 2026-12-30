const std = @import("std");
const Size = @import("geometry.zig").Size;
const bracketed_paste = @import("bracketed_paste.zig");
const config_mod = @import("config.zig");
const copy_mode = @import("copy_mode.zig");
const layout = @import("layout.zig");
const modal = @import("modal.zig");
const output_queue = @import("output_queue.zig");
const test_socket = @import("test_socket.zig");
const pane_runtime = @import("pane_runtime.zig");
const pane_run = @import("pane_run.zig");
const delegation = @import("delegation.zig");
const pane_mod = @import("pane.zig");
const pane_label = @import("pane_label.zig");
const presentation_mod = @import("presentation.zig");
const protocol = @import("protocol.zig");
const session_mod = @import("session.zig");
const transport = @import("transport.zig");
const journal = @import("journal.zig");
const window_mod = @import("window.zig");

const terminal_appearance = @import("terminal_appearance.zig");
const kitty_keyboard = @import("kitty_keyboard.zig");
const c = @import("c");

const handshake_timeout_ms: u64 = 5_000;
const snapshot_notice_timeout_ms: u64 = 2_000;
const repeat_time_ms: u64 = 500;
const max_pane_labels = pane_label.keys.len;

pub const Presentation = presentation_mod.Presentation;

pub const RepeatTable = enum { resize };

pub const RepeatState = struct {
    table: RepeatTable,
    deadline_ms: u64,
};

/// Transient mux UI belongs to the session server, not a terminal client.
/// Attaching a new client resets interaction state.
pub const UiState = struct {
    mode: modal.State = .normal,
    repeat: ?RepeatState = null,
    /// Retain the requested width even when the current layout hides the rail.
    sidebar_width: ?u16 = null,
    snapshot_notice_saved: bool = false,
    snapshot_notice_until_ms: ?u64 = null,
    notification_buffer: [228]u8 = @splat(0),
    notification_len: usize = 0,
    notification_until_ms: ?u64 = null,
    pending_bell: bool = false,

    pub fn deinit(self: *UiState) void {
        self.mode.deinit();
        self.* = undefined;
    }

    fn copyOwner(self: *const UiState) ?pane_mod.LiveRef {
        return if (self.mode == .copy) self.mode.copy.owner else null;
    }

    pub fn repeatActive(self: *const UiState, now_ms: u64) bool {
        return if (self.repeat) |value| now_ms < value.deadline_ms else false;
    }

    pub fn startRepeat(self: *UiState, table: RepeatTable, now_ms: u64) void {
        self.repeat = .{ .table = table, .deadline_ms = now_ms + repeat_time_ms };
    }

    pub fn refreshRepeat(self: *UiState, now_ms: u64) void {
        self.repeat.?.deadline_ms = now_ms + repeat_time_ms;
    }

    pub fn clearRepeat(self: *UiState) void {
        self.repeat = null;
    }

    pub fn labelsActive(self: *const UiState) bool {
        return self.mode == .labels;
    }

    pub fn clearLabels(self: *UiState) void {
        if (self.mode == .labels) self.mode = .normal;
    }

    pub fn labelPane(self: *const UiState, key: u8) ?layout.PaneId {
        if (self.mode != .labels) return null;
        for (self.mode.labels.slice()) |label| if (label.key == key) return label.pane;
        return null;
    }

    pub fn resetForAttach(self: *UiState) void {
        std.debug.assert(self.mode != .copy); // The server resets the live viewport first.
        self.mode.deinit();
        self.snapshot_notice_until_ms = null;
        self.notification_len = 0;
        self.notification_until_ms = null;
        self.pending_bell = false;
        self.clearRepeat();
    }
};

/// A completed control reply retains its socket until its bounded queue has
/// flushed, so a partial nonblocking write cannot truncate a successful reply.
pub const PendingControl = struct {
    connection: transport.Connection,
    output: transport.FrameQueue = .{},
    response: std.ArrayListUnmanaged(u8) = .empty,
    response_start: usize = 0,
    end_queued: bool = false,
    text_response: bool = false,

    pub fn deinit(self: *PendingControl, allocator: std.mem.Allocator) void {
        self.output.deinit(allocator);
        self.response.deinit(allocator);
        self.connection.deinit();
        self.* = undefined;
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

/// Errors the event loop deliberately tolerates rather than propagates: a
/// failed peer handshake or a dropped pane write must not take down the
/// session. The loop records the most recent failure and surfaces it in the
/// session-details modal.
pub const Diagnostics = struct {
    pub const Failure = pane_runtime.Failure;

    /// Listener accept or handshake advancement failed.
    handshake: Failure = .{},
    /// A pane's queued PTY input could not be flushed.
    pane_input: Failure = .{},
    /// A new window or split could not get a process; the tree was rolled
    /// back and the session kept running.
    spawn: Failure = .{},

    pub fn any(self: *const Diagnostics) bool {
        return self.handshake.count != 0 or self.pane_input.count != 0 or self.spawn.count != 0;
    }
};

/// Independent projections of committed session state. Attachment changes
/// only invalidate discovery; mux edits can invalidate the checkpoint too.
pub const Publication = struct {
    checkpoint: bool = false,
    registry: bool = false,
};

pub const Server = struct {
    allocator: std.mem.Allocator,
    session: session_mod.Session,
    diagnostics: Diagnostics = .{},
    /// The sole live terminal attachment owns its accepted connection here.
    socket_client: ?transport.Connection = null,
    /// Bound the unauthenticated/pre-attach surface to a single socket. A
    /// second candidate is rejected by the listener without disturbing an
    /// already attached client or this in-progress handshake.
    pending_attachment: ?PendingAttachment = null,
    pending_control: ?PendingControl = null,
    /// Incremental bytes received from the active framed socket client.
    active_received: std.ArrayListUnmanaged(u8) = .empty,
    /// Set by an authenticated delete request (from either the active client
    /// or a control connection). The daemon exits once the requester's reply
    /// has flushed and then removes its registry/socket.
    delete_requested: bool = false,
    /// True only when `.delete` arrived over the active attachment and its
    /// `.accepted` reply is queued in `presentation.output`. Control-initiated
    /// `.session_delete` replies via `pending_control` and must never block
    /// shutdown waiting for an unread terminal attachment buffer to drain.
    delete_ack_on_attachment: bool = false,
    /// Daemon-only observer for derived state; the server does not own the files.
    lifecycle_context: ?*anyopaque = null,
    lifecycle_callback: ?*const fn (*anyopaque, Publication) bool = null,
    lifecycle_retry_callback: ?*const fn (*anyopaque) void = null,
    /// Presentation cache of the timestamp in the last published checkpoint.
    last_snapshotted_at: i64 = 0,
    presentation: Presentation,
    terminal_input: bracketed_paste.Decoder = .{},
    outer_focus: ?terminal_appearance.Focus = null,
    /// Owner of the last gain accepted by a pane FIFO, until loss is queued
    /// or the pane stops accepting focus reports. Desired focus is derived.
    queued_focus: ?pane_mod.LiveRef = null,
    appearance_input: terminal_appearance.Decoder = .{},
    appearance_probe: terminal_appearance.Probe = .{},
    key_codec: ?kitty_keyboard.Codec = null,
    // Keep the last applied defaults while detached, until the next client
    // has had a chance to report its own colors. This is never journaled.
    appearance: terminal_appearance.Appearance = .{},
    paste_target: ?pane_mod.LiveRef = null,
    ui: UiState = .{},
    running: bool = true,
    poll: pane_runtime.Poll = .{},
    pane_exits: pane_runtime.Exits = .{},
    /// Last committed client geometry, also used to lay out panes while detached.
    size: Size,
    /// Stable durable identity exported to every pane process as YAM_SESSION.
    session_id: ?[transport.SessionId.length + 1]u8 = null,
    /// Launch defaults are initialized for the daemon run and reused by
    /// control requests, so a script observes the same spawn policy as a
    /// prefix binding.
    launch_shell: ?[*:0]const u8 = null,
    launch_command: ?[*:0]const u8 = null,

    /// A daemon is allowed to start before its first terminal client connects.
    /// It still needs a nonzero retained geometry to create the initial PTY;
    /// the first attach replaces it and forces a complete redraw.
    pub fn initDetached(allocator: std.mem.Allocator, size: Size) !Server {
        return initDetachedWithSession(allocator, size, try session_mod.Session.init(allocator));
    }

    pub fn initDetachedForRestore(allocator: std.mem.Allocator, size: Size) !Server {
        return initDetachedWithSession(allocator, size, session_mod.Session.initForRestore(allocator));
    }

    fn initDetachedWithSession(allocator: std.mem.Allocator, size: Size, session: session_mod.Session) !Server {
        var owned_session = session;
        errdefer owned_session.deinit();
        if (size.columns < 3 or size.rows == 0) return error.InvalidTerminalSize;
        return .{
            .allocator = allocator,
            .session = owned_session,
            .presentation = try Presentation.init(allocator, size),
            .size = size,
        };
    }

    pub fn setSessionId(self: *Server, id: transport.SessionId) void {
        var value: [transport.SessionId.length + 1]u8 = undefined;
        @memcpy(value[0..transport.SessionId.length], id.slice());
        value[transport.SessionId.length] = 0;
        self.session_id = value;
    }

    fn sessionId(self: *const Server) ?[*:0]const u8 {
        if (self.session_id) |*value| return value[0..transport.SessionId.length :0].ptr;
        return null;
    }

    fn sessionIdSlice(self: *const Server) []const u8 {
        if (self.session_id) |*value| return value[0..transport.SessionId.length];
        return "unknown";
    }

    pub fn deinit(self: *Server) void {
        if (self.pending_attachment) |*pending| pending.deinit(self.allocator);
        if (self.pending_control) |*pending| pending.deinit(self.allocator);
        if (self.socket_client) |*client| client.deinit();
        self.ui.deinit();
        self.poll.deinit(self.allocator);
        self.active_received.deinit(self.allocator);
        self.pane_exits.deinit(self.allocator);
        self.terminal_input.deinit(self.allocator);
        if (self.key_codec) |*codec| codec.deinit();
        self.presentation.deinit(self.allocator);
        self.session.deinit();
        self.* = undefined;
    }

    pub fn attached(self: *const Server) bool {
        return self.socket_client != null;
    }

    /// Takes ownership of a validated candidate, even if promotion fails.
    fn attachSocket(self: *Server, connection: transport.Connection, size: Size) !void {
        var owned = connection;
        errdefer owned.deinit();
        if (self.attached()) return error.SessionAlreadyAttached;

        // Stage the first reply before committing geometry or journal facts.
        // A detached server cannot flush it, and failed promotion discards it.
        errdefer self.presentation.output.clear();
        try self.queueAccepted();
        try self.transitionGeometry(size, .attach);

        self.socket_client = owned;
        self.appearance_probe.queued = .initial;
        self.cancelCopyMode();
        self.ui.resetForAttach();
        self.presentation.title = null;
        self.presentation.frame_dirty = true;
        self.presentation.full_redraw_pending = true;
    }

    pub fn detach(self: *Server) !void {
        const client = if (self.socket_client) |*value| value else return;
        try self.setSidebar(null);
        self.cancelCopyMode();
        self.outer_focus = null;
        self.reconcileTerminalFocus();
        client.deinit();
        self.socket_client = null;
        self.active_received.clearRetainingCapacity();
        self.terminal_input.reset();
        self.appearance_input = .{};
        self.appearance_probe = .{};
        self.paste_target = null;
        self.presentation.resetAttachment();
        // Discovery follows the actual attachment even if bookkeeping fails.
        defer _ = self.notifyLifecycle(.{ .registry = true });
        try self.recordClientEvent(.client_detached, .{}, .none);
    }

    /// Client/presentation bookkeeping is not replayed. At capacity the
    /// transport and view still work without appending these events.
    fn recordClientEvent(self: *Server, kind: journal.Kind, target: journal.Target, detail: journal.Event.Detail) !void {
        try self.recordClientEvents(&.{.{ .kind = kind, .target = target, .detail = detail }});
    }

    fn recordClientEvents(self: *Server, facts: []const journal.Log.Fact) !void {
        for (facts) |fact| std.debug.assert(fact.kind == .client_attached or fact.kind == .client_detached or fact.kind == .resized or fact.kind == .pane_scrolled);
        _ = self.session.journal.appendBatch(facts) catch |err| switch (err) {
            error.JournalLimitReached => return, // Observable through journal_full.
            else => return err,
        };
    }

    /// Installs a daemon-owned observer after Daemon has reached its stable
    /// address.
    pub fn observeLifecycle(self: *Server, context: *anyopaque, callback: *const fn (*anyopaque, Publication) bool, retry_callback: *const fn (*anyopaque) void) void {
        self.lifecycle_context = context;
        self.lifecycle_callback = callback;
        self.lifecycle_retry_callback = retry_callback;
    }

    pub fn noteCheckpoint(self: *Server, saved_at: i64) void {
        if (self.last_snapshotted_at == saved_at) return;
        self.last_snapshotted_at = saved_at;
        if (self.ui.sidebar_width != null) {
            self.presentation.sidebar_dirty = true;
            self.presentation.frame_dirty = true;
        }
    }

    fn notifyLifecycle(self: *const Server, publication: Publication) bool {
        const context = self.lifecycle_context orelse return false;
        const callback = self.lifecycle_callback orelse return false;
        return callback(context, publication);
    }

    /// Accepts at most one prospective socket client. The server, rather than
    /// a CLI/listener wrapper, enforces the single active/pending policy.
    /// Returns false when no connection is waiting; rejected excess clients
    /// are closed immediately without disturbing the active attachment.
    pub fn acceptPending(self: *Server, listener: *transport.Listener) !bool {
        var connection = listener.accept() orelse return false;
        if (!connection.isSameUser()) {
            connection.deinit();
            return false;
        }
        // A live session still accepts one short pending connection so the
        // registry can prove liveness with `.ping`; only an attach is rejected
        // during promotion when a terminal client already owns the session.
        if (self.pending_attachment != null) {
            reject(&connection, self.allocator);
            connection.deinit();
            return false;
        }
        try self.beginHandshake(connection);
        return true;
    }

    /// Takes ownership of one prospective connection on success, even if a
    /// different client is already attached.
    pub fn beginHandshake(self: *Server, connection: transport.Connection) !void {
        if (self.pending_attachment != null) return error.HandshakeInProgress;
        self.pending_attachment = .{ .connection = connection, .accepted_at_ms = monotonicMilliseconds() };
    }

    /// Receives the mandatory attach envelope incrementally and atomically
    /// promotes its socket only after validation. `false` means more bytes are
    /// needed; every error closes the candidate and leaves the session intact.
    pub fn advanceHandshake(self: *Server) !bool {
        const pending = if (self.pending_attachment) |*value| value else return error.NoPendingHandshake;
        const message = pending.connection.nextFrame(&pending.received, self.allocator) catch |err| {
            if (err == error.InvalidMessage) reject(&pending.connection, self.allocator);
            self.abortPendingHandshake();
            return err;
        } orelse return false;
        var owned = self.pending_attachment.?;
        self.pending_attachment = null;
        defer owned.received.deinit(self.allocator);
        if (message.tag == .ping and message.payload.len == 0) {
            defer owned.connection.deinit();
            var reply: std.ArrayListUnmanaged(u8) = .empty;
            defer reply.deinit(self.allocator);
            try protocol.encodeBytes(.accepted, "", &reply, self.allocator);
            _ = try owned.connection.write(reply.items);
            return false;
        }
        if (message.tag == .ping) {
            reject(&owned.connection, self.allocator);
            owned.connection.deinit();
            return error.InvalidMessage;
        }
        if ((message.tag == .control or message.tag == .control_retry) and message.payload.len >= @sizeOf(protocol.Control)) {
            const header_size: usize = if (message.tag == .control_retry) @sizeOf(protocol.RetryControl) else @sizeOf(protocol.Control);
            if (message.payload.len < header_size) {
                reject(&owned.connection, self.allocator);
                owned.connection.deinit();
                return error.InvalidControl;
            }
            const retry = if (message.tag == .control_retry) std.mem.bytesAsValue(protocol.RetryControl, message.payload[0..header_size]).*.request else null;
            const request = std.mem.bytesAsValue(protocol.Control, message.payload[0..@sizeOf(protocol.Control)]).*;
            if (!request.valid() or self.controlShell() == null) {
                reject(&owned.connection, self.allocator);
                owned.connection.deinit();
                return error.InvalidControl;
            }
            if (self.pending_control != null) {
                reject(&owned.connection, self.allocator);
                owned.connection.deinit();
                return error.ControlBusy;
            }
            var control = PendingControl{ .connection = owned.connection };
            errdefer control.deinit(self.allocator);
            self.handleControl(&control, request, message.payload[header_size..], retry) catch |err| {
                const code = controlErrorCode(err) orelse return err;
                const response = protocol.ControlError{ .code = @backingInt(code) };
                try control.output.enqueue(self.allocator, .control_error, std.mem.asBytes(&response));
            };
            if (control.text_response) {
                if (control.response.items.len != 0) {
                    const end = @min(control.response.items.len, protocol.max_payload_bytes);
                    try control.output.enqueue(self.allocator, .control_result, control.response.items[0..end]);
                    control.response_start = end;
                }
            } else if (control.output.pending() == 0) {
                const result = protocol.ControlResult{ .operation = request.operation, .window_id = self.session.active_window, .pane_id = if (self.session.openCount() == 0) std.math.maxInt(u32) else self.session.active().focused_pane orelse std.math.maxInt(u32) };
                try control.output.enqueue(self.allocator, .control_result, std.mem.asBytes(&result));
            }
            self.pending_control = control;
            return false;
        }
        const delivery: ?kitty_keyboard.Negotiation.Delivery = switch (message.tag) {
            .attach_kitty => .legacy,
            .attach_kitty_confirmed => .confirmed,
            else => null,
        };
        if ((message.tag != .attach and delivery == null) or message.payload.len != @sizeOf(protocol.Attach) or !std.mem.bytesAsValue(protocol.Attach, message.payload).*.valid()) {
            reject(&owned.connection, self.allocator);
            owned.connection.deinit();
            return error.InvalidAttach;
        }
        const hello = std.mem.bytesAsValue(protocol.Attach, message.payload).*;
        try self.attachSocket(owned.connection, hello.geometry.size());
        if (delivery) |value| self.presentation.keyboard = .{ .want_probe = value };
        protocol.consume(&owned.received, message);
        std.mem.swap(std.ArrayListUnmanaged(u8), &owned.received, &self.active_received);
        _ = self.notifyLifecycle(.{ .registry = true });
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

    /// Reads and dispatches one complete frame from the active socket client.
    /// The caller dispatches and consumes `.input` after observing pane modes.
    pub fn advanceSocket(self: *Server) !?[]const u8 {
        const client = if (self.socket_client) |*value| value else return error.NoSocketClient;
        const message = client.nextFrame(&self.active_received, self.allocator) catch {
            // A client crash, EOF, or malformed frame detaches the client,
            // never the daemon-owned session/PTYs.
            try self.detach();
            return null;
        } orelse return null;
        switch (message.tag) {
            .input => return message.payload,
            .kitty_written => {
                if (message.payload.len != 0) {
                    try self.detach();
                    return null;
                }
                self.presentation.keyboard = self.presentation.keyboard.written(monotonicMilliseconds()) orelse {
                    try self.detach();
                    return null;
                };
            },
            .resize => {
                if (message.payload.len != @sizeOf(protocol.Resize)) {
                    try self.detach();
                    return null;
                }
                const resize_message = std.mem.bytesAsValue(protocol.Resize, message.payload).*;
                if (!resize_message.valid()) {
                    try self.detach();
                    return null;
                }
                const geometry_changed = self.resize(resize_message.size()) catch {
                    try self.detach();
                    return null;
                };
                if (!geometry_changed) {
                    // A coalesced resize can return to the same dimensions
                    // without preserving the contents of the outer terminal.
                    self.presentation.frame_dirty = true;
                    self.presentation.full_redraw_pending = true;
                }
                // The client does not wait for an acknowledgement. A resize
                // must not compete with a redraw for bounded output space.
            },
            .detach => {
                if (message.payload.len != 0) {
                    try self.detach();
                    return null;
                }
                protocol.consume(&self.active_received, message);
                // Deliberately no acknowledgement: detach immediately closes
                // the client transport after accepting the request.
                try self.detach();
                return null;
            },
            .ping => {
                if (message.payload.len != 0) {
                    try self.detach();
                    return null;
                }
                try self.queueAccepted();
            },
            .delete => {
                if (message.payload.len != 0) {
                    try self.detach();
                    return null;
                }
                try self.requestDelete();
                self.delete_ack_on_attachment = true;
                try self.queueAccepted();
            },
            else => {
                try self.detach();
                return null;
            },
        }
        protocol.consume(&self.active_received, message);
        return null;
    }

    /// Closes all windows, which destroys their panes and terminates pane
    /// process groups through the existing Pane deinitializer. The listener
    /// performs final socket/registry cleanup after observing this flag.
    fn controlShell(self: *const Server) ?[*:0]const u8 {
        return self.launch_shell;
    }

    /// Executes a bounded daemon control request without acquiring a terminal
    /// attachment. State changes use the same split operation and journal path
    /// as their interactive binding counterparts.
    fn resolveLivePane(self: *const Server, ref: pane_mod.LiveRef, scope: enum { running, retained }) ?pane_runtime.Location {
        for (&self.session.windows, 0..) |*maybe_window, index| {
            const window = if (maybe_window.*) |*value| value else continue;
            var panes = window.panes.iterator();
            while (panes.next()) |entry| {
                const handle = entry.value_ptr.handle orelse continue;
                const running = handle.pid() > 0 and (if (entry.value_ptr.run) |execution| execution.exit == null else true);
                if ((scope == .retained or running) and std.meta.eql(ref, handle.live_ref))
                    return .{ .window = @intCast(index), .pane = entry.key_ptr.* };
            }
        }
        return null;
    }

    fn handleControl(self: *Server, control: *PendingControl, request: protocol.Control, payload: []const u8, retry: ?@import("request_receipt.zig").Request) !void {
        const output = &control.output;
        const operation = request.operationValue() orelse return error.InvalidControl;
        if (operation == .window_report or operation == .window_reports) {
            if (retry != null) return error.RequestUnsupported;
            return self.workerReports(control, request, operation, payload);
        }
        if (operation == .pane_run or operation == .window_run) {
            if (retry != null) return error.RequestUnsupported;
            return self.launchRun(control, request, operation, payload);
        }
        if (operation == .pane_run_status or operation == .pane_capture) {
            if (retry != null) return error.RequestUnsupported;
            return self.inspectPaneRef(control, request, operation, payload);
        }
        if (operation == .pane_resolve) {
            if (retry != null) return error.RequestUnsupported;
            if (request.window_id != std.math.maxInt(u16) or request.pane_id != std.math.maxInt(u32)) return error.InvalidControl;
            const ref = pane_mod.LiveRef.parse(payload) catch return error.InvalidControl;
            const target = self.resolveLivePane(ref, .running) orelse return error.PaneNotFound;
            const result = protocol.ControlResult{ .operation = request.operation, .window_id = target.window, .pane_id = target.pane };
            try output.enqueue(self.allocator, .control_result, std.mem.asBytes(&result));
            return;
        }
        const shell = self.controlShell() orelse return error.ControlUnavailable;
        const digest = if (retry != null) requestDigest(request, payload) else null;
        if (retry) |key| {
            if (!operation.retrySupported()) return error.RequestUnsupported;
            if (key.base_sequence == 0 or key.base_sequence > self.session.journal.next_sequence or std.mem.allEqual(u8, &key.id, 0)) return error.InvalidControl;
            if (try self.session.journal.requests.lookup(key, digest.?)) |outcome| {
                const result = protocol.ControlResult{ .operation = outcome.operation, .window_id = outcome.window_id, .pane_id = outcome.pane_id };
                try output.enqueue(self.allocator, .control_result, std.mem.asBytes(&result));
                return;
            }
        }
        if (operation == .session_delete) {
            if (payload.len != 0) return error.InvalidControl;
            const window_id = self.session.active_window;
            try self.requestDelete();
            const result = protocol.ControlResult{ .operation = request.operation, .window_id = window_id, .pane_id = std.math.maxInt(u32) };
            try output.enqueue(self.allocator, .control_result, std.mem.asBytes(&result));
            return;
        }
        if (operation == .window_list or operation == .pane_list or operation == .session_inspect) {
            if (payload.len != 0) return error.InvalidControl;
            control.text_response = true;
            var reply: std.ArrayListUnmanaged(u8) = .empty;
            defer reply.deinit(self.allocator);
            const only_window = if (request.window_id == std.math.maxInt(u16)) null else request.window_id;
            if (only_window) |id| if (id >= self.session.windows.len or self.session.windows[id] == null) return error.WindowNotFound;
            if (operation == .session_inspect) {
                var bytes: [512]u8 = undefined;
                try reply.appendSlice(self.allocator, try std.fmt.bufPrint(&bytes, "session_id={s}\nwindows={d}\nactive_window={d}\nattached={d}\njournal_recovered_tail_bytes={d}\njournal_needs_recovery={d}\njournal_full={d}\njournal_next_sequence={d}\nrequest_sequence_floor={d}\njournal_max_bytes={d}\n", .{ self.sessionIdSlice(), self.session.openCount(), self.session.active_window, @intFromBool(self.attached()), self.session.journal.recovered_tail_bytes, @intFromBool(self.session.journal.append_failed), @intFromBool(self.session.journal.limit_reached), self.session.journal.next_sequence, self.session.journal.requests.floor, @import("durability.zig").max_journal_bytes }));
            } else if (operation == .pane_list) {
                const start: usize = if (only_window) |id| windowPosition(&self.session, id) orelse return error.WindowNotFound else 0;
                const end: usize = if (only_window != null) start + 1 else self.session.order_len;
                for (start..end) |position| {
                    const id = self.session.order[position];
                    const window = self.session.windows[id].?;
                    var pane_ids: [256]layout.PaneId = undefined;
                    var pane_count: usize = 0;
                    var panes = window.panes.keyIterator();
                    while (panes.next()) |pane_id| {
                        pane_ids[pane_count] = pane_id.*;
                        pane_count += 1;
                    }
                    std.mem.sort(layout.PaneId, pane_ids[0..pane_count], {}, comptime std.sort.asc(layout.PaneId));
                    for (pane_ids[0..pane_count]) |pane_id| {
                        var line: [96]u8 = undefined;
                        try reply.appendSlice(self.allocator, try std.fmt.bufPrint(&line, "pane_id={d}\twindow_id={d}\tfocused={d}\n", .{ pane_id, id, @intFromBool(window.focused_pane == pane_id) }));
                    }
                }
            } else {
                const start: usize = if (only_window) |id| windowPosition(&self.session, id) orelse return error.WindowNotFound else 0;
                const end: usize = if (only_window != null) start + 1 else self.session.order_len;
                for (start..end) |position| {
                    const id = self.session.order[position];
                    const window = self.session.windows[id].?;
                    var line: [128]u8 = undefined;
                    try reply.appendSlice(self.allocator, try std.fmt.bufPrint(&line, "window_id={d}\tname={s}\tpanes={d}\tfocused={d}", .{ id, window.nameSlice(), window.paneCount(), @intFromBool(id == self.session.active_window) }));
                    if (window.delegation) |*link| {
                        try reply.appendSlice(self.allocator, try std.fmt.bufPrint(&line, "\tparent_window_id={d}", .{link.parent_window}));
                    }
                    try reply.append(self.allocator, '\n');
                    var pane_ids: [256]layout.PaneId = undefined;
                    var pane_count: usize = 0;
                    var panes = window.panes.keyIterator();
                    while (panes.next()) |pane_id| {
                        pane_ids[pane_count] = pane_id.*;
                        pane_count += 1;
                    }
                    std.mem.sort(layout.PaneId, pane_ids[0..pane_count], {}, comptime std.sort.asc(layout.PaneId));
                    for (pane_ids[0..pane_count]) |pane_id| {
                        try reply.appendSlice(self.allocator, try std.fmt.bufPrint(&line, "  pane_id={d}\twindow_id={d}\tfocused={d}\n", .{ pane_id, id, @intFromBool(window.focused_pane == pane_id) }));
                    }
                }
            }
            try control.response.appendSlice(self.allocator, reply.items);
            return;
        }
        const reap_target: ?pane_runtime.Location = if (operation == .pane_reap) reap: {
            if (request.window_id != std.math.maxInt(u16) or request.pane_id != std.math.maxInt(u32) or request.direction != 0) return error.InvalidControl;
            const ref = pane_mod.LiveRef.parse(payload) catch return error.InvalidControl;
            const target = self.resolveLivePane(ref, .retained) orelse return error.PaneNotFound;
            const pane = self.session.windows[target.window].?.panes.get(target.pane).?;
            const execution = pane.run orelse return error.NotARun;
            if (!execution.settled()) return error.RunNotSettled;
            break :reap target;
        } else null;
        const targeted_window = if (reap_target) |target| target.window else if (request.window_id == std.math.maxInt(u16)) self.session.active_window else request.window_id;
        if (targeted_window >= self.session.windows.len or self.session.windows[targeted_window] == null) return error.WindowNotFound;
        const original_active_window = self.session.active_window;
        const original_window_count = self.session.order_len;
        var split_command_buffer: [config_mod.Config.MaxLaunchText + 1]u8 = @splat(0);
        var split_cwd_buffer: [config_mod.Config.MaxLaunchText + 1]u8 = @splat(0);
        const intent: Intent = switch (operation) {
            .split => value: {
                const target = try self.resolvePaneTarget(targeted_window, request.pane_id);
                const direction: layout.SplitDirection = switch (request.directionValue() orelse return error.InvalidControl) {
                    .horizontal => .horizontal,
                    .vertical => .vertical,
                };
                const separator = std.mem.indexOfScalar(u8, payload, 0);
                const command_bytes = if (separator) |index| payload[0..index] else payload;
                const cwd_bytes = if (separator) |index| payload[index + 1 ..] else "";
                if (command_bytes.len > config_mod.Config.MaxLaunchText or cwd_bytes.len > config_mod.Config.MaxLaunchText) return error.InvalidControl;
                @memcpy(split_command_buffer[0..command_bytes.len], command_bytes);
                @memcpy(split_cwd_buffer[0..cwd_bytes.len], cwd_bytes);
                const command: ?[*:0]const u8 = if (command_bytes.len == 0) null else split_command_buffer[0..command_bytes.len :0].ptr;
                const cwd: ?[*:0]const u8 = if (cwd_bytes.len == 0) null else split_cwd_buffer[0..cwd_bytes.len :0].ptr;
                break :value .{ .split = .{ .target = target, .direction = direction, .shell = .{ .path = shell, .command = command orelse self.launch_command }, .cwd = cwd } };
            },
            .window_create => if (payload.len == 0 or payload.len >= window_mod.NameMax) return error.InvalidControl else .{ .window_create = .{ .name = payload, .shell = .{ .path = shell, .command = self.launch_command } } },
            .window_select => value: {
                if (payload.len != 2) return error.InvalidControl;
                const id = std.mem.readInt(u16, payload[0..2], .little);
                if (id >= self.session.windows.len or self.session.windows[id] == null) return error.WindowNotFound;
                break :value .{ .window_select = id };
            },
            .window_rename => if (payload.len == 0 or payload.len >= window_mod.NameMax) return error.InvalidControl else .{ .window_rename = .{ .window = targeted_window, .name = payload } },
            .window_close => if (payload.len != 0) return error.InvalidControl else .{ .window_close = targeted_window },
            .pane_send_keys => value: {
                const target = try self.resolvePaneTarget(targeted_window, request.pane_id);
                if (payload.len == 0) return error.InvalidControl;
                break :value .{ .pane_send_keys = .{ .target = target, .bytes = payload } };
            },
            .pane_focus => value: {
                if (request.pane_id == std.math.maxInt(layout.PaneId)) return error.PaneNotFound;
                const target = try self.resolvePaneTarget(targeted_window, request.pane_id);
                if (payload.len != 0) return error.InvalidControl;
                break :value .{ .pane_focus = target };
            },
            .pane_resize => value: {
                const target = try self.resolvePaneTarget(targeted_window, request.pane_id);
                if (payload.len != 3) return error.InvalidControl;
                const direction = std.enums.fromInt(protocol.Control.ResizeDirection, payload[0]) orelse return error.InvalidControl;
                const amount = std.mem.readInt(u16, payload[1..3], .little);
                if (amount == 0) return error.InvalidControl;
                break :value .{ .pane_resize = .{ .target = target, .direction = switch (direction) {
                    .left => .left,
                    .right => .right,
                    .up => .up,
                    .down => .down,
                }, .amount = amount } };
            },
            .pane_close => if (payload.len != 0) return error.InvalidControl else .{ .pane_close = try self.resolvePaneTarget(targeted_window, request.pane_id) },
            .pane_reap => .{ .pane_close = .{ .window = targeted_window, .pane = reap_target.?.pane } },
            .session_detach => if (payload.len != 0) return error.InvalidControl else .session_detach,
            .window_list, .pane_list, .session_inspect, .session_delete, .pane_resolve, .pane_run, .pane_run_status, .pane_capture, .window_run, .window_report, .window_reports => unreachable,
        };
        const retry_outcome = if (retry != null) try self.retryOutcome(request, intent) else null;
        if (retry) |key| try self.session.journal.beginRequest(.{ .request = key, .digest = digest.?, .outcome = retry_outcome.? });
        defer self.session.journal.pending_receipt = null;
        const result_value = try self.executeIntent(intent);
        // A no-op can still need a durable receipt, but it does not invalidate
        // the checkpoint: receipts are recovered from the journal itself.
        if (retry != null) try self.session.journal.finishRequest();
        const effects = result_value.effects;
        const registry_changed = self.session.order_len != original_window_count;
        if (effects.checkpoint or registry_changed) {
            _ = self.notifyLifecycle(.{ .checkpoint = effects.checkpoint, .registry = registry_changed });
        }
        // Dismiss instead of rebinding keys while the client may still see
        // the old overlay. The next activation uses the new layout.
        if (self.session.active_window != original_active_window or
            (effects.labels_changed and targeted_window == original_active_window)) self.ui.clearLabels();
        if (effects.view != .none and self.session.order_len != 0) {
            if (effects.view == .layout) {
                try self.relayout();
            } else {
                _ = self.reconcileInputFocus();
            }
            if (self.attached()) {
                self.presentation.frame_dirty = true;
                if (effects.view == .layout) {
                    self.presentation.full_redraw_pending = true;
                } else {
                    self.presentation.sidebar_dirty = self.ui.sidebar_width != null;
                }
            }
        }
        const result = protocol.ControlResult{ .operation = request.operation, .window_id = if (retry_outcome) |value| value.window_id else result_value.window_id, .pane_id = if (retry_outcome) |value| value.pane_id else result_value.pane_id orelse std.math.maxInt(layout.PaneId) };
        try output.enqueue(self.allocator, .control_result, std.mem.asBytes(&result));
        if (self.session.order_len == 0) self.stop();
    }

    fn launchRun(self: *Server, control: *PendingControl, request: protocol.Control, operation: protocol.Control.Operation, payload: []const u8) !void {
        if (request.window_id != std.math.maxInt(u16) or request.pane_id != std.math.maxInt(u32)) return error.InvalidControl;
        const new_window = operation == .window_run;
        const launch = pane_run.Request.decode(payload, if (new_window) .window else .split) catch return error.InvalidControl;
        const source = self.resolveLivePane(launch.source, .running) orelse return error.PaneNotFound;
        if (self.sessionId() == null) return error.InvalidControl;
        const handle = if (new_window) handle: {
            if (request.direction != 0) return error.InvalidControl;
            break :handle try self.launchWindowRun(control, source, &launch);
        } else handle: {
            const direction: layout.SplitDirection = switch (request.directionValue() orelse return error.InvalidControl) {
                .horizontal => .horizontal,
                .vertical => .vertical,
            };
            const pane = try self.splitPaneWithLaunch(source.window, source.pane, direction, .{ .direct = .{ .argv = launch.argv(), .control = control } }, if (launch.cwd) |cwd| cwd.ptr else null);
            break :handle self.session.windows[source.window].?.panes.get(pane).?.handle.?;
        };
        self.ui.clearLabels();
        if (new_window and self.ui.mode == .picker and self.ui.mode.picker == .windows) {
            self.ui.mode.picker.windows.refresh(&self.session);
        }
        self.presentation.frame_dirty = self.attached();
        self.presentation.full_redraw_pending = self.attached();
        _ = self.notifyLifecycle(.{ .checkpoint = true, .registry = new_window });
        // Once committed, the returned reference is useful even if the child
        // died before release. Its actual waitpid outcome remains observable.
        handle.start() catch |err| self.diagnostics.spawn.record(err);
    }

    fn launchWindowRun(self: *Server, control: *PendingControl, source: pane_runtime.Location, launch: *const pane_run.Request) !pane_mod.Handle {
        const session = &self.session;
        try session.journal.checkAppendAllowed(false);
        const id = try session.availableWindow();
        var window = window_mod.Window.init(session.allocator, launch.window_name.?);
        errdefer window.deinit();
        window.delegation = .{ .parent_window = source.window, .parent_pane = launch.source };
        const pane = try window.createInitialPane();
        const bounds = self.paneBounds();
        var inherited_cwd_buf: [std.posix.PATH_MAX]u8 = undefined;
        const cwd = if (launch.cwd) |path| path.ptr else paneCwd(&session.windows[source.window].?, source.pane, &inherited_cwd_buf);
        const handle = try pane_mod.Handle.spawnWith(.{ .argv = launch.argv() }, cwd, bounds.width, bounds.height, self.sessionId());
        const entry = window.panes.getPtr(pane).?;
        entry.handle = handle;
        entry.run = .{};
        handle.setAppearance(self.appearance);
        var separators: std.ArrayListUnmanaged(layout.Separator) = .empty;
        defer separators.deinit(self.allocator);
        try layoutWindow(&window, bounds, self.size, &separators);
        try self.runAddress(control, id, pane, handle.live_ref);
        errdefer {
            control.response.clearRetainingCapacity();
            control.text_response = false;
        }
        // Only the window is durable. Commit before releasing the child;
        // the existing active window and its pane geometry are untouched.
        try session.installWindow(id, window, false);
        return handle;
    }

    fn runAddress(self: *Server, control: *PendingControl, window: u16, pane: layout.PaneId, ref: pane_mod.LiveRef) !void {
        try self.controlJson(control, pane_mod.Address{ .session_id = self.sessionIdSlice(), .window_id = window, .pane_id = pane, .pane_ref = &ref.bytes });
    }

    fn workerReports(self: *Server, control: *PendingControl, request: protocol.Control, operation: protocol.Control.Operation, payload: []const u8) !void {
        if (request.window_id != std.math.maxInt(u16) or request.pane_id != std.math.maxInt(u32) or request.direction != 0) return error.InvalidControl;
        if (operation == .window_report) {
            const submission = try delegation.Submission.decode(payload);
            const worker = self.resolveLivePane(submission.worker, .running) orelse return error.PaneNotFound;
            const window = &self.session.windows[worker.window].?;
            const link = if (window.delegation) |*link| link else return error.NoLiveParent;
            const parent = self.resolveLivePane(link.parent_pane, .running) orelse return error.NoLiveParent;
            if (parent.window != link.parent_window) return error.NoLiveParent;
            const result: protocol.ControlResult = .{ .operation = request.operation, .window_id = worker.window, .pane_id = worker.pane };
            try control.output.enqueue(self.allocator, .control_result, std.mem.asBytes(&result));
            link.latest = submission.report;
            if (self.attached()) {
                self.presentation.frame_dirty = true;
                self.presentation.sidebar_dirty = self.ui.sidebar_width != null;
            }
            return;
        }

        const ref = pane_mod.LiveRef.parse(payload) catch return error.InvalidControl;
        const parent = self.resolveLivePane(ref, .running) orelse return error.PaneNotFound;
        const Item = struct { window_id: u16, name: []const u8, kind: delegation.Report.Kind, text: []const u8 };
        var items: [session_mod.MaxWindows]Item = undefined;
        var count: usize = 0;
        for (self.session.order[0..self.session.order_len]) |id| {
            const window = &self.session.windows[id].?;
            const link = if (window.delegation) |*link| link else continue;
            if (link.parent_window != parent.window or !std.meta.eql(ref, link.parent_pane)) continue;
            const report = if (link.latest) |*report| report else continue;
            items[count] = .{ .window_id = id, .name = window.nameSlice(), .kind = report.kind, .text = report.text() };
            count += 1;
        }
        try self.controlJson(control, items[0..count]);
    }

    fn inspectPaneRef(self: *Server, control: *PendingControl, request: protocol.Control, operation: protocol.Control.Operation, payload: []const u8) !void {
        if (request.window_id != std.math.maxInt(u16) or request.pane_id != std.math.maxInt(u32) or request.direction != 0) return error.InvalidControl;
        const capture = if (operation == .pane_capture) try pane_run.CaptureRequest.decode(payload) else null;
        const ref = if (capture) |value| value.ref else pane_mod.LiveRef.parse(payload) catch return error.InvalidControl;
        const target = self.resolveLivePane(ref, .retained) orelse return error.PaneNotFound;
        const pane = self.session.windows[target.window].?.panes.get(target.pane).?;
        if (capture) |value| {
            var buf: [pane_mod.Handle.max_capture_bytes]u8 = undefined;
            return self.controlJson(control, try pane.handle.?.captureTail(value.lines, &buf));
        }
        return self.controlJson(control, pane.run orelse return error.NotARun);
    }

    fn controlJson(self: *Server, control: *PendingControl, value: anytype) !void {
        const bytes = try std.json.Stringify.valueAlloc(self.allocator, value, .{});
        defer self.allocator.free(bytes);
        try control.response.ensureUnusedCapacity(self.allocator, bytes.len + 1);
        control.response.appendSliceAssumeCapacity(bytes);
        control.response.appendAssumeCapacity('\n');
        control.text_response = true;
    }

    fn requestDelete(self: *Server) !void {
        if (self.delete_requested) return;
        try self.session.delete(self.beforePaneDestroy());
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
        if (self.activeFrameReady()) return 0;
        const now_ms = monotonicMilliseconds();
        var timeout_ms = self.presentation.pollDelay(now_ms);
        if (self.ui.snapshot_notice_until_ms) |until_ms| timeout_ms = @min(timeout_ms, until_ms -| now_ms);
        if (self.ui.notification_until_ms) |until_ms| timeout_ms = @min(timeout_ms, until_ms -| now_ms);
        if (self.ui.repeat) |value| timeout_ms = @min(timeout_ms, value.deadline_ms -| now_ms);
        if (self.terminal_input.deadline) |deadline| timeout_ms = @min(timeout_ms, deadline -| now_ms);
        if (self.appearance_input.deadline) |deadline| timeout_ms = @min(timeout_ms, deadline -| now_ms);
        if (self.appearance_probe.deadline) |deadline| timeout_ms = @min(timeout_ms, deadline -| now_ms);
        const active = if (self.session.windows[self.session.active_window]) |*window| window else null;
        if (pane_runtime.renderHoldDeadline(active)) |deadline| timeout_ms = @min(timeout_ms, deadline -| now_ms);
        return @intCast(timeout_ms);
    }

    fn activeFrameReady(self: *const Server) bool {
        if (self.socket_client == null) return false;
        // Malformed buffered headers are also work: reject them promptly.
        return (protocol.decode(&self.active_received) catch return true) != null;
    }

    pub fn expireRepeat(self: *Server, now_ms: u64) void {
        if (!self.ui.repeatActive(now_ms)) self.ui.clearRepeat();
    }

    pub fn expireSnapshotNotice(self: *Server, now_ms: u64) bool {
        const until_ms = self.ui.snapshot_notice_until_ms orelse return false;
        if (now_ms < until_ms) return false;
        self.ui.snapshot_notice_until_ms = null;
        return true;
    }

    pub fn expireNotification(self: *Server, now_ms: u64) bool {
        const until_ms = self.ui.notification_until_ms orelse return false;
        if (now_ms < until_ms) return false;
        self.ui.notification_until_ms = null;
        self.ui.notification_len = 0;
        return true;
    }

    fn closesPaneMap(config: *const config_mod.Config, byte: u8) bool {
        return config.matches(.pane_labels, byte) or config.matches(.pane_label_cancel, byte);
    }

    fn activatePaneLabels(self: *Server, config: *const config_mod.Config) void {
        var ids: [max_pane_labels]layout.PaneId = undefined;
        const window = self.session.active();
        const panes = window.tree.panesInLayoutOrder(&ids);
        self.ui.clearLabels();
        std.debug.assert(self.ui.mode == .normal);
        var labels: modal.Labels = .{};
        var index: usize = 0;
        for (pane_label.keys) |key| {
            if (index == panes.len) break;
            if (closesPaneMap(config, key)) continue;
            const id = panes[index];
            index += 1;
            if (window.zoomed and id != window.focused_pane) continue;
            labels.entries[labels.len] = .{ .key = key, .pane = id };
            labels.len += 1;
        }
        if (labels.len != 0) self.ui.mode = .{ .labels = labels };
    }

    fn queueAccepted(self: *Server) !void {
        try self.queueProtocol(.accepted, "");
    }

    fn queueProtocol(self: *Server, tag: protocol.Tag, payload: []const u8) !void {
        try self.presentation.queueProtocol(self.allocator, tag, payload);
    }

    fn queueOutputChunk(self: *Server) !void {
        if (!self.attached()) return;
        try self.presentation.queueOutputChunk(self.allocator, &self.appearance_probe, monotonicMilliseconds());
    }

    fn queueClipboard(self: *Server, text: []const u8) !void {
        if (!self.attached()) return;
        if (try self.presentation.prepareClipboard(self.allocator, text)) try self.queueOutputChunk();
    }

    pub fn consumeSocketInput(self: *Server, input: []const u8) void {
        const message = protocol.Decoded{ .tag = .input, .payload = input };
        protocol.consume(&self.active_received, message);
    }

    /// Applies framed geometry and reports whether it changed.
    pub fn resize(self: *Server, size: Size) !bool {
        if (std.meta.eql(size, self.size)) return false;
        try self.transitionGeometry(size, .resize);
        self.ui.clearRepeat();
        self.ui.clearLabels();
        return true;
    }

    /// Prepare PTY/layout changes, record resize and any accompanying attach
    /// together, then commit retained geometry and presentation storage.
    fn transitionGeometry(self: *Server, size: Size, reason: enum { attach, resize }) !void {
        var prepared: ?Presentation.PreparedResize = if (!std.meta.eql(size, self.size)) try self.prepareResize(size) else null;
        defer if (prepared) |*value| value.deinit(self.allocator);
        var facts: [2]journal.Log.Fact = undefined;
        var count: usize = 0;
        if (size.columns != self.size.columns or size.rows != self.size.rows) {
            facts[count] = .{ .kind = .resized, .detail = .{ .resize = .{ .columns = size.columns, .rows = size.rows } } };
            count += 1;
        }
        if (reason == .attach) {
            facts[count] = .{ .kind = .client_attached };
            count += 1;
        }
        if (count != 0) self.recordClientEvents(facts[0..count]) catch |err| {
            if (prepared != null) try self.rollbackRelayout();
            return err;
        };
        if (prepared) |*value| {
            self.presentation.commitResize(self.allocator, value);
            prepared = null;
            self.size = size;
            self.clampCopyCursorToFocusedPane();
        }
    }

    fn prepareResize(self: *Server, size: Size) !Presentation.PreparedResize {
        if (size.columns < 3 or size.rows == 0) return error.InvalidTerminalSize;
        var prepared = try Presentation.prepareResize(self.allocator, size);
        errdefer prepared.deinit(self.allocator);
        try self.prepareRelayout(self.paneBoundsAt(size, self.ui.sidebar_width), size, &prepared.separators);
        return prepared;
    }

    fn setSidebar(self: *Server, width: ?u16) !void {
        if (self.ui.sidebar_width == width) return;
        const next = self.paneBoundsAt(self.size, width);
        if (next.width != self.paneBounds().width) {
            var separators: std.ArrayListUnmanaged(layout.Separator) = .empty;
            defer separators.deinit(self.allocator);
            try self.prepareRelayout(next, self.size, &separators);
            std.mem.swap(@TypeOf(separators), &self.presentation.separators, &separators);
            self.ui.clearLabels();
            self.presentation.frame_dirty = true;
            self.presentation.full_redraw_pending = true;
        }
        self.ui.sidebar_width = width;
    }

    fn togglePaneZoom(self: *Server) !void {
        const window = self.session.active();
        if (window.paneCount() < 2 or window.focused_pane == null) return;
        var separators: std.ArrayListUnmanaged(layout.Separator) = .empty;
        defer separators.deinit(self.allocator);
        const previous = window.zoomed;
        window.zoomed = !previous;
        self.relayoutAt(self.paneBounds(), self.size, &separators) catch |err| {
            window.zoomed = previous;
            try self.rollbackRelayout();
            return err;
        };
        std.mem.swap(@TypeOf(separators), &self.presentation.separators, &separators);
        self.ui.clearLabels();
        self.clampCopyCursorToFocusedPane();
        self.presentation.full_redraw_pending = true;
        self.presentation.frame_dirty = true;
    }

    /// Outer frame dimensions are retained separately. A rail is optional
    /// chrome, so it must never make any of the session's windows unlayoutable.
    fn paneBoundsAt(self: *const Server, size: Size, sidebar_width: ?u16) layout.Rect {
        return presentation_mod.paneBounds(&self.session, size, sidebar_width, null);
    }

    fn paneBounds(self: *const Server) layout.Rect {
        return self.paneBoundsAt(self.size, self.ui.sidebar_width);
    }

    pub fn validateRetainedLayout(self: *const Server) !void {
        const bounds = self.paneBounds();
        for (&self.session.windows) |*entry| {
            if (entry.*) |*window| if (!window.tree.fits(bounds)) return error.TerminalTooSmall;
        }
    }

    fn prepareRelayout(self: *Server, bounds: layout.Rect, size: Size, separators: *std.ArrayListUnmanaged(layout.Separator)) !void {
        self.relayoutAt(bounds, size, separators) catch |err| {
            try self.rollbackRelayout();
            return err;
        };
    }

    fn rollbackRelayout(self: *Server) !void {
        self.relayoutAt(self.paneBounds(), self.size, &self.presentation.separators) catch {
            self.stop();
            return error.RelayoutRollbackFailed;
        };
    }

    /// Applies retained server geometry to all panes. This is server work even
    /// while detached; only ANSI presentation belongs to an attachment.
    pub fn relayout(self: *Server) !void {
        _ = self.reconcileInputFocus();
        try self.relayoutAt(self.paneBounds(), self.size, &self.presentation.separators);
        self.clampCopyCursorToFocusedPane();
    }

    fn clampCopyCursorToFocusedPane(self: *Server) void {
        if (self.ui.mode != .copy or self.session.openCount() == 0) return;
        const rect = self.session.active().focusedRect() orelse return;
        self.ui.mode.copy.clampCursor(rect.width, rect.height);
    }

    fn relayoutAt(self: *Server, bounds: layout.Rect, size: Size, active_separators: *std.ArrayListUnmanaged(layout.Separator)) !void {
        for (&self.session.windows, 0..) |*maybe_window, index| {
            if (maybe_window.*) |*window| {
                var scratch: std.ArrayListUnmanaged(layout.Separator) = .empty;
                defer scratch.deinit(self.allocator);
                const separators = if (index == self.session.active_window) active_separators else &scratch;
                try layoutWindow(window, bounds, size, separators);
            }
        }
    }

    pub const RenderOptions = presentation_mod.RenderOptions;

    fn renderOptions(config: *const config_mod.Config, session: *session_mod.Session, ui: *const UiState, full: bool) RenderOptions {
        var options = RenderOptions.fromConfig(config, full);
        switch (ui.mode) {
            .rename => |*name| options.rename = name.slice(),
            .copy => |*state| {
                if (std.meta.eql(ui.copyOwner(), focusedRef(session))) {
                    options.copy = .{ .state = state, .cursor = presentation_mod.copyCursor(session.active(), state.cursor) };
                }
            },
            .picker => |picker| options.picker = picker,
            .details => options.session_details = true,
            .normal, .prefix, .labels => {},
        }
        return options;
    }

    pub fn render(self: *Server, options: RenderOptions) !void {
        const now_ms = monotonicMilliseconds();
        try self.presentation.render(self.allocator, &self.session, self.size, options, .{
            .sidebar_width = self.ui.sidebar_width,
            .last_snapshotted_at = self.last_snapshotted_at,
            .labels = if (self.ui.labelsActive()) &self.ui.mode.labels else null,
            .notice = if (self.ui.snapshot_notice_until_ms != null)
                if (self.ui.snapshot_notice_saved) "Session snapshot saved" else "Session snapshot failed"
            else if (self.ui.notification_until_ms != null and self.ui.notification_len != 0)
                self.ui.notification_buffer[0..self.ui.notification_len]
            else
                null,
            .diagnostics = if (self.diagnostics.any()) .{
                .handshake_failures = self.diagnostics.handshake.count,
                .handshake_error = self.diagnostics.handshake.last_error,
                .pane_input_failures = self.diagnostics.pane_input.count,
                .pane_input_error = self.diagnostics.pane_input.last_error,
                .spawn_failures = self.diagnostics.spawn.count,
                .spawn_error = self.diagnostics.spawn.last_error,
            } else null,
            .enable_paste = self.bracketedPasteTarget(now_ms) != null,
            .bell = self.ui.pending_bell,
        }, now_ms);
        self.ui.pending_bell = false;
    }

    /// Polls the Unix listener, framed clients, and pane PTYs in one loop.
    pub fn run(self: *Server, shell: [*:0]const u8, listener: *transport.Listener, stop_requested: ?*const std.atomic.Value(bool)) !void {
        const config = config_mod.load();
        const context = InputContext{
            .config = &config,
            .shell = config.shell(shell),
            .command = config.command(),
        };
        self.launch_shell = context.shell;
        self.launch_command = context.command;
        defer {
            self.launch_shell = null;
            self.launch_command = null;
        }
        const session = &self.session;
        if (session.openCount() == 0) {
            const first_window = try createWindow(session, context.shell, context.command, self.size, "main", self.sessionId());
            try session.selectWindow(first_window);
            _ = self.notifyLifecycle(.{ .checkpoint = true, .registry = true });
        }
        // A recovered checkpoint restores yam's tree and panes, but never the
        // former processes. Give each restored pane a fresh shell before it
        // enters the ordinary PTY poll loop.
        try pane_runtime.spawnMissingPanes(&session.windows, context.shell, self.sessionId(), self.appearance);
        try self.relayout();
        // A delete response is the sole terminal acknowledgement that must
        // outlive deletion itself; keep polling until the requester's bounded
        // reply has been accepted by its socket kernel buffer.
        while ((stop_requested == null or !stop_requested.?.load(.acquire)) and (!self.shouldStop() or (self.delete_ack_on_attachment and self.presentation.output.pending() != 0) or self.pending_control != null)) {
            const poll_set = try self.buildPollSet(listener);
            const poll_fds = &self.poll.fds;

            const poll_result = self.poll.wait(self.pollTimeout());
            if (poll_result < 0) continue;
            if (self.lifecycle_context) |ctx| if (self.lifecycle_retry_callback) |callback| callback(ctx);
            const now_ms = monotonicMilliseconds();
            if (poll_result == 0 and !self.activeFrameReady() and self.presentation.output.pending() == 0) pane_runtime.stepIdleCompression(&session.windows, now_ms);
            self.expireRepeat(now_ms);
            var effects = InputEffects{ .redraw = self.expireSnapshotNotice(now_ms) or self.expireNotification(now_ms) };
            if (pane_runtime.expireRenderHolds(if (session.windows[session.active_window]) |*window| window else null, now_ms)) effects.redraw = true;

            self.serviceListener(listener, poll_set);
            const original_window_count = session.order_len;
            // Observe ready pane mode changes before routing a framed paste.
            if (self.drainPanes(now_ms)) effects.redraw = true;
            self.reconcileTerminalFocus();

            if (poll_set.attachment) |index| {
                // One frame per turn bounds socket work under load. A complete
                // suffix schedules a fresh nonblocking poll for the next turn.
                // A control request serviced above may already have detached
                // the socket from this poll snapshot.
                if (self.attached() and ((poll_fds.items[index].revents & transport.read_poll_events) != 0 or self.activeFrameReady())) {
                    if (try self.advanceSocket()) |input| {
                        try self.handleTerminalInput(&context, input, now_ms, &effects);
                        // Prefix detach clears the active receive buffer.
                        if (self.attached()) self.consumeSocketInput(input);
                    }
                }
            }

            if (self.terminal_input.expireKeys(now_ms)) |keys| {
                try self.handleInput(&context, self.appearance_input.flush(), &effects);
                if (self.attached()) try self.handleInput(&context, keys, &effects);
            }
            if (self.appearance_input.deadline) |deadline| {
                if (now_ms >= deadline) try self.handleInput(&context, self.appearance_input.flush(), &effects);
            }
            if (self.appearance_probe.take(now_ms)) |appearance| self.applyAppearance(appearance);

            // Input owns EOF so buffered frames survive POLLHUP. Only write
            // for a still-current socket after processing input.
            if (poll_set.attachment) |index| {
                const events = poll_fds.items[index].revents;
                if (self.socket_client) |*client| {
                    if ((events & (c.POLLHUP | c.POLLERR | c.POLLNVAL)) == 0 and (events & c.POLLOUT) != 0) {
                        _ = self.presentation.output.flush(client) catch {
                            try self.detach();
                        };
                    }
                }
            }

            if (try self.drainPaneEffects(now_ms, config.command_notification)) effects.redraw = true;
            try self.reapExitedPanes(now_ms, &effects);
            self.reconcileTerminalFocus();
            if (session.openCount() == 0 and !self.delete_requested and self.pending_control == null) break;
            if (effects.layout_changed) {
                self.ui.clearLabels();
                _ = self.notifyLifecycle(.{ .checkpoint = true, .registry = session.order_len != original_window_count });
            }
            if (effects.snapshot_requested) {
                self.ui.snapshot_notice_saved = self.notifyLifecycle(.{ .checkpoint = true });
                self.ui.snapshot_notice_until_ms = monotonicMilliseconds() + snapshot_notice_timeout_ms;
                effects.redraw = true;
            }

            // Framed resize already commits its relayout. Independent tree
            // mutations still need relayout before composing a frame.
            if (effects.layout_changed) {
                try self.relayout();
                effects.redraw = true;
                self.presentation.full_redraw_pending = true;
            }
            // A detached daemon keeps draining PTYs but has no outer terminal to
            // present to. Discard presentation dirtiness so it cannot turn into a
            // render-interval busy loop or a stale output queue.
            self.presentation.invalidate(self.attached(), effects.redraw, self.bracketedPasteTarget(now_ms) != null);
            try self.queueOutputChunk();

            const present_at_ms = monotonicMilliseconds();
            const present_frame = session.openCount() != 0 and self.presentation.due(self.attached(), present_at_ms);
            // Give progress a turn before preparing the next frame without
            // making a steady stream of reports postpone that frame.
            if (self.attached()) try self.presentation.queueProgress(self.allocator, focusedHandle(session), present_at_ms);
            if (present_frame) {
                const options = renderOptions(&config, session, &self.ui, self.presentation.full_redraw_pending);
                try self.render(options);
                self.presentation.full_redraw_pending = false;
                self.presentation.markPresented(monotonicMilliseconds());
                try self.queueOutputChunk();
            }
        }
        if (session.openCount() == 0 and !self.delete_requested) try session.record(.session_deleted, .{}, .none);
    }

    /// Non-pane descriptor indices for one loop turn. Pane readiness is
    /// matched against the live pane identities in the poll snapshot.
    const PollSet = struct {
        listener: ?usize,
        pending: ?usize,
        control: ?usize,
        attachment: ?usize,
    };

    fn buildPollSet(self: *Server, listener: *transport.Listener) !PollSet {
        const allocator = self.allocator;
        self.poll.reset();
        // Do not accept another connection while a handshake or control reply
        // is in flight: let concurrent peers wait in the kernel listen backlog
        // for a fraction of a millisecond instead of rejecting with ControlBusy.
        const listener_index: ?usize = if (self.pending_attachment == null and self.pending_control == null)
            try self.poll.register(allocator, listener.fd(), c.POLLIN)
        else
            null;
        const pending_index: ?usize = if (self.pending_attachment) |pending|
            try self.poll.register(allocator, pending.connection.fd(), c.POLLIN)
        else
            null;
        const control_index: ?usize = if (self.pending_control) |pending|
            try self.poll.register(allocator, pending.connection.fd(), c.POLLOUT)
        else
            null;
        const attachment_poll: ?usize = if (self.socket_client) |client| poll: {
            const events: c_short = @intCast(c.POLLIN | if (self.presentation.output.pending() != 0) c.POLLOUT else 0);
            break :poll try self.poll.register(allocator, client.fd(), events);
        } else null;
        try self.poll.registerPanes(allocator, &self.session.windows, self.ui.copyOwner());
        return .{ .listener = listener_index, .pending = pending_index, .control = control_index, .attachment = attachment_poll };
    }

    /// Accepts a new candidate, advances an in-progress handshake, and expires
    /// a stalled one. Failures are tolerated and recorded in diagnostics.
    fn serviceListener(self: *Server, listener: *transport.Listener, poll_set: PollSet) void {
        const poll_fds = self.poll.fds.items;
        if (poll_set.listener) |index| {
            if ((poll_fds[index].revents & c.POLLIN) != 0) {
                _ = self.acceptPending(listener) catch |err| self.diagnostics.handshake.record(err);
            }
        }
        if (poll_set.pending) |index| {
            if ((poll_fds[index].revents & transport.read_poll_events) != 0) {
                _ = self.advanceHandshake() catch |err| self.diagnostics.handshake.record(err);
            }
        }
        if (poll_set.control) |index| {
            const events = poll_fds[index].revents;
            if ((events & (c.POLLHUP | c.POLLERR | c.POLLNVAL)) != 0) {
                if (self.pending_control) |*pending| pending.deinit(self.allocator);
                self.pending_control = null;
            } else if ((events & c.POLLOUT) != 0) {
                if (self.pending_control) |*pending| {
                    const flushed = pending.output.flush(&pending.connection, self.allocator) catch false;
                    if (flushed and pending.response_start < pending.response.items.len) {
                        const end = @min(pending.response.items.len, pending.response_start + protocol.max_payload_bytes);
                        pending.output.enqueue(self.allocator, .control_result, pending.response.items[pending.response_start..end]) catch {
                            pending.deinit(self.allocator);
                            self.pending_control = null;
                            return;
                        };
                        pending.response_start = end;
                    } else if (flushed and pending.text_response and !pending.end_queued) {
                        pending.output.enqueue(self.allocator, .control_end, "") catch {
                            pending.deinit(self.allocator);
                            self.pending_control = null;
                            return;
                        };
                        pending.end_queued = true;
                    } else if (flushed) {
                        pending.deinit(self.allocator);
                        self.pending_control = null;
                    }
                }
            }
        }
        _ = self.expirePendingHandshake(monotonicMilliseconds());
    }

    fn drainPanes(self: *Server, now_ms: u64) bool {
        const window_picker_open = self.ui.mode == .picker and self.ui.mode.picker == .windows;
        const show_activity = self.attached() and (window_picker_open or
            (self.session.openCount() != 0 and self.ui.sidebar_width != null and
                !self.session.active().zoomed and self.paneBounds().x != 0));
        const result = self.poll.drain(&self.session.windows, self.session.active_window, show_activity, self.paste_target, now_ms);
        self.diagnostics.pane_input.merge(result.input_failures);
        if (result.paste_target_closed) self.paste_target = null;
        return result.redraw;
    }

    fn stageCommandCompletion(self: *Server, completion: pane_mod.CommandCompletion, window_id: session_mod.WindowId, pane_id: layout.PaneId, config: config_mod.CommandNotification, now_ms: u64) void {
        if (config.min_duration_ms == 0 or completion.duration_ms < config.min_duration_ms) return;
        if (config.failures_only and (completion.exit_code orelse 0) == 0) return;
        // Focus is only known for the outer terminal. Being the nonfocused
        // pane (or in another yam window) is not enough to send a desktop alert.
        if (!self.attached() or self.outer_focus != .unfocused) return;

        // Shell command lines, error messages, and titles are not trusted or
        // needed. Format only yam's numeric IDs and the parsed timing/status.
        const title = "yam: Command finished";
        var note: pane_mod.Notification = .{ .title_len = title.len };
        @memcpy(note.title[0..title.len], title);
        const body = if (completion.exit_code) |code|
            std.fmt.bufPrint(&note.body, "Window ID {d}, pane {d}: {d} ms (exit {d})", .{ window_id, pane_id, completion.duration_ms, code }) catch unreachable
        else
            std.fmt.bufPrint(&note.body, "Window ID {d}, pane {d}: {d} ms (exit status unknown)", .{ window_id, pane_id, completion.duration_ms }) catch unreachable;
        note.body_len = body.len;
        self.presentation.stageDesktopNotification(note, now_ms);
    }

    /// Consume edge-triggered pane effects captured by libghostty callbacks.
    fn drainPaneEffects(self: *Server, now_ms: u64, command_notification: config_mod.CommandNotification) !bool {
        var redraw = false;
        var clip_buf: [64 * 1024]u8 = undefined;
        for (&self.session.windows, 0..) |*maybe_window, window_id| {
            if (maybe_window.*) |*window| {
                var panes = window.panes.iterator();
                while (panes.next()) |pane| {
                    const handle = pane.value_ptr.handle orelse continue;
                    if (handle.takeCommandCompletion()) |completion| {
                        self.stageCommandCompletion(completion, @intCast(window_id), pane.key_ptr.*, command_notification, now_ms);
                    }
                    if (handle.takeReplyError()) |err| self.diagnostics.pane_input.record(err);
                    if (handle.takeBell()) {
                        self.ui.pending_bell = true;
                        redraw = true;
                    }
                    if (handle.takeNotification()) |note| {
                        if (self.attached() and self.outer_focus == .unfocused) self.presentation.stageDesktopNotification(note, now_ms);
                        const formatted = if (note.title_len != 0 and note.body_len != 0)
                            std.fmt.bufPrint(&self.ui.notification_buffer, "{s}: {s}", .{ note.titleSlice(), note.bodySlice() }) catch note.bodySlice()
                        else if (note.body_len != 0)
                            std.fmt.bufPrint(&self.ui.notification_buffer, "{s}", .{note.bodySlice()}) catch ""
                        else
                            std.fmt.bufPrint(&self.ui.notification_buffer, "{s}", .{note.titleSlice()}) catch "";
                        self.ui.notification_len = formatted.len;
                        if (self.ui.notification_len != 0) {
                            self.ui.notification_until_ms = now_ms + 3_000;
                            redraw = true;
                        }
                    }
                    if (handle.takeClipboard(&clip_buf)) |copied| {
                        const history = &self.session.paste_history;
                        const had_entries = history.len != 0;
                        if (try history.push(self.allocator, copied)) {
                            if (self.ui.mode == .picker and self.ui.mode.picker == .pastes) {
                                const picker = &self.ui.mode.picker;
                                // Preserve selection as new entries arrive; never
                                // substitute a different paste if it was evicted.
                                if (had_entries) if (picker.pastes) |index| {
                                    picker.pastes = if (index + 1 < history.len) index + 1 else null;
                                };
                                redraw = true;
                            }
                        }
                    }
                }
            }
        }
        return redraw;
    }

    fn reapExitedPanes(self: *Server, now_ms: u64, effects: *InputEffects) !void {
        const session = &self.session;
        const exits = try self.pane_exits.observe(self.allocator, &session.windows);
        for (exits) |event| {
            if (self.invalidatePaneInput(event.handle) or event.kind == .retained) effects.redraw = true;
        }
        for (exits) |event| {
            if (event.kind != .close) continue;
            const target = event.kind.close;
            const window = &session.windows[target.window].?;
            session.closePane(target.window, target.pane, true, self.beforePaneDestroy()) catch |err| switch (err) {
                error.JournalLimitReached => {
                    // The process is already gone. Keep its terminal and the
                    // committed layout, but release the PTY and stop polling
                    // or accepting input for this pane. Only delete can use
                    // the remaining journal reserve.
                    const pane = window.panes.getPtr(target.pane).?;
                    pane_runtime.retirePty(pane);
                    self.showNotice("Pane exited; session history is full, so the pane was retained", now_ms, effects);
                    continue;
                },
                else => return err,
            };
            effects.layout_changed = true;
        }
    }

    // ------------------------------------------------------------------
    // Client input
    //
    // Input is dispatched through exactly one active mode per byte, in the
    // order below. Every mode handler owns its byte completely: it either
    // consumes it or forwards it to the focused pane, and reports what the
    // loop must do afterward through `InputEffects`.
    // ------------------------------------------------------------------

    /// Run-scoped values every input handler needs. `config` is loaded once
    /// per `run`, never per byte or per frame.
    pub const InputContext = struct {
        config: *const config_mod.Config,
        shell: [*:0]const u8,
        command: ?[*:0]const u8,
    };

    /// What the loop must do after a batch of input. Handlers only ever set
    /// flags; the loop decides when to relayout and present.
    pub const InputEffects = struct {
        redraw: bool = false,
        layout_changed: bool = false,
        snapshot_requested: bool = false,
    };

    const PaneTarget = struct {
        window: session_mod.WindowId,
        pane: layout.PaneId,

        fn result(self: PaneTarget, effects: MutationEffects) IntentResult {
            return .{ .window_id = self.window, .pane_id = self.pane, .effects = effects };
        }
    };

    fn resolvePaneTarget(self: *const Server, window: session_mod.WindowId, requested_pane: layout.PaneId) !PaneTarget {
        const target = &self.session.windows[window].?;
        const pane = if (requested_pane == std.math.maxInt(layout.PaneId)) target.focused_pane orelse return error.PaneNotFound else requested_pane;
        if (!target.panes.contains(pane)) return error.PaneNotFound;
        return .{ .window = window, .pane = pane };
    }

    fn focusedTarget(self: *const Server) ?PaneTarget {
        const id = self.session.active_window;
        const window = &(self.session.windows[id] orelse return null);
        return .{ .window = id, .pane = window.focused_pane orelse return null };
    }

    const ShellLaunch = @FieldType(pane_mod.Handle.Launch, "shell");

    /// Input and control resolve selection once, before executing a mutation.
    /// Neither transport nor terminal presentation is part of the intent.
    const Intent = union(enum) {
        split: struct { target: PaneTarget, direction: layout.SplitDirection, shell: ShellLaunch, cwd: ?[*:0]const u8 = null },
        window_create: struct { name: []const u8, shell: ShellLaunch },
        window_select: session_mod.WindowId,
        window_rename: struct { window: session_mod.WindowId, name: []const u8 },
        window_close: session_mod.WindowId,
        pane_send_keys: struct { target: PaneTarget, bytes: []const u8 },
        pane_focus: PaneTarget,
        pane_close: PaneTarget,
        pane_resize: struct { target: PaneTarget, direction: window_mod.Direction, amount: u16 },
        session_detach,
    };

    const MutationEffects = struct {
        view: enum { none, damage, layout } = .none,
        checkpoint: bool = false,
        labels_changed: bool = false,

        const redraw: MutationEffects = .{ .view = .damage, .checkpoint = true };
        const layout: MutationEffects = .{ .view = .layout, .checkpoint = true };
        const redraw_and_labels: MutationEffects = .{ .view = .damage, .checkpoint = true, .labels_changed = true };
        const layout_and_labels: MutationEffects = .{ .view = .layout, .checkpoint = true, .labels_changed = true };
    };

    const IntentResult = struct { window_id: session_mod.WindowId, pane_id: ?layout.PaneId, effects: MutationEffects };

    /// Predict the reply before the first fact commits so the receipt shares
    /// its transaction. A retry returns this reply even if selection changed
    /// or the target no longer exists.
    fn retryOutcome(self: *const Server, request: protocol.Control, intent: Intent) !@import("request_receipt.zig").Outcome {
        const reply: struct { window: session_mod.WindowId, pane: ?layout.PaneId } = switch (intent) {
            .split => |split| .{ .window = split.target.window, .pane = self.session.windows[split.target.window].?.tree.next_pane_id },
            .window_create => .{ .window = try self.session.availableWindow(), .pane = 0 },
            .window_select => |id| .{ .window = id, .pane = self.session.windows[id].?.focused_pane orelse return error.PaneNotFound },
            .window_rename => |rename| .{ .window = rename.window, .pane = self.session.windows[rename.window].?.focused_pane orelse return error.PaneNotFound },
            .pane_focus => |target| .{ .window = target.window, .pane = target.pane },
            .pane_resize => |change| .{ .window = change.target.window, .pane = change.target.pane },
            .pane_close => |target| .{ .window = target.window, .pane = null },
            .window_close => |id| .{ .window = id, .pane = null },
            else => return error.RequestUnsupported,
        };
        return .{ .operation = request.operation, .window_id = reply.window, .pane_id = reply.pane orelse std.math.maxInt(layout.PaneId) };
    }

    fn executeIntent(self: *Server, intent: Intent) !IntentResult {
        const session = &self.session;
        const result: IntentResult = switch (intent) {
            .split => |split| result: {
                const pane = self.splitPaneWithLaunch(split.target.window, split.target.pane, split.direction, .{ .shell = split.shell }, split.cwd) catch |err| switch (err) {
                    error.SpawnFailed, error.RandomFailed, error.RenderCacheInitFailed => {
                        self.diagnostics.spawn.record(err);
                        return error.SplitLaunchFailed;
                    },
                    else => return err,
                };
                break :result (PaneTarget{ .window = split.target.window, .pane = pane }).result(.layout_and_labels);
            },
            .window_create => |create| result: {
                const bounds = self.paneBounds();
                const id = try createWindow(session, create.shell.path, create.shell.command, .{ .columns = bounds.width, .rows = bounds.height }, create.name, self.sessionId());
                var panes = session.windows[id].?.panes.valueIterator();
                while (panes.next()) |pane| if (pane.handle) |handle| handle.setAppearance(self.appearance);
                break :result self.windowResult(id, .layout);
            },
            .window_select => |id| result: {
                const previous = session.active_window;
                try session.selectWindow(id);
                break :result self.windowResult(id, if (previous != id) .layout else .{});
            },
            .window_rename => |rename| result: {
                try session.renameWindow(rename.window, rename.name);
                break :result self.windowResult(rename.window, .redraw);
            },
            .window_close => |id| result: {
                try session.closeWindow(id, self.beforePaneDestroy());
                break :result self.windowResult(session.active_window, .layout_and_labels);
            },
            .pane_send_keys => |send| result: {
                try writePane(session, send.target, send.bytes);
                // PTY output, not accepted input, damages the frame.
                break :result send.target.result(.{});
            },
            .pane_focus => |target| result: {
                const window = &session.windows[target.window].?;
                const switched = session.active_window != target.window;
                const changed = switched or window.focused_pane != target.pane;
                try session.focusPane(target.window, target.pane);
                break :result target.result(if (!changed) .{} else if (switched or window.zoomed) .layout_and_labels else .redraw_and_labels);
            },
            .pane_resize => |change| result: {
                const target = change.target;
                if (!try session.resizePane(target.window, target.pane, change.direction, self.paneBounds(), change.amount)) return error.InvalidResize;
                break :result target.result(.layout);
            },
            .pane_close => |target| result: {
                try session.closePane(target.window, target.pane, false, self.beforePaneDestroy());
                // Legacy (non-retry) close replies report the surviving selection.
                break :result self.windowResult(session.active_window, .layout_and_labels);
            },
            .session_detach => result: {
                try self.detach(); // Publishes the attachment change itself.
                break :result self.windowResult(session.active_window, .{});
            },
        };
        // Reconcile before a later key in this input batch reaches the new
        // pane. Ordinary input never needs to re-query terminal modes.
        switch (intent) {
            .split, .window_create, .window_select, .window_close, .pane_focus, .pane_close => self.reconcileTerminalFocus(),
            else => {},
        }
        return result;
    }

    fn windowResult(self: *const Server, id: session_mod.WindowId, effects: MutationEffects) IntentResult {
        const pane = if (self.session.windows[id]) |*window| window.focused_pane else null;
        return .{ .window_id = id, .pane_id = pane, .effects = effects };
    }

    fn executeInteractiveIntent(self: *Server, intent: Intent, effects: *InputEffects) !void {
        const mutation = (try self.executeIntent(intent)).effects;
        // The interactive loop publishes checkpoints with its relayout batch.
        effects.layout_changed = effects.layout_changed or mutation.checkpoint or mutation.view == .layout;
        effects.redraw = effects.redraw or mutation.view == .damage;
    }

    fn cancelCopyMode(self: *Server) void {
        const owner = self.ui.copyOwner() orelse return;
        const handle = if (self.resolveLivePane(owner, .retained)) |target|
            self.session.windows[target.window].?.panes.get(target.pane).?.handle.?
        else
            null;
        self.exitCopyMode(handle);
    }

    fn exitCopyMode(self: *Server, handle: ?pane_mod.Handle) void {
        self.ui.mode.copy.exit(handle);
        self.ui.mode = .normal;
    }

    fn reconcileTerminalFocus(self: *Server) void {
        const desired = if (self.outer_focus == .focused) focusReportingHandle(focusedHandle(&self.session)) else null;
        const owner = if (desired) |handle| handle.live_ref else null;
        if (std.meta.eql(self.queued_focus, owner)) return;
        if (self.queued_focus) |previous| {
            if (self.resolveLivePane(previous, .running)) |target| {
                const old = self.session.windows[target.window].?.panes.get(target.pane).?.handle;
                // A blocked loss must not be overtaken by a gain. Poll drains
                // the FIFO before retrying against the latest desired focus.
                if (focusReportingHandle(old)) |handle| if (!self.queueTerminalFocus(handle, false)) return;
            }
            // A closed pane or one that opted out no longer needs a loss.
            self.queued_focus = null;
        }
        if (desired) |handle| {
            if (self.queueTerminalFocus(handle, true)) self.queued_focus = handle.live_ref;
        }
    }

    fn focusReportingHandle(handle: ?pane_mod.Handle) ?pane_mod.Handle {
        const h = handle orelse return null;
        return if (h.fd() >= 0 and h.pid() > 0 and h.reportsFocus()) h else null;
    }

    fn queueTerminalFocus(self: *Server, handle: pane_mod.Handle, gained: bool) bool {
        var buffer: [8]u8 = undefined;
        const bytes = @import("vt_encode.zig").encodeFocus(gained, &buffer) catch |err| {
            self.diagnostics.pane_input.record(err);
            return false;
        };
        handle.input.prepare(bytes.len) catch |err| {
            if (err != error.PaneInputBackpressure) self.diagnostics.pane_input.record(err);
            return false;
        };
        handle.input.appendPrepared(bytes);
        return true;
    }

    /// Copy and paste belong to the committed focus, not to command targets.
    fn reconcileInputFocus(self: *Server) bool {
        const owner = self.ui.copyOwner();
        if (owner == null and self.paste_target == null) return false;
        const focused = focusedRef(&self.session);
        // Keep decoding through the closing marker even after canceling the
        // destination. The old paste body must never become ordinary keys.
        if (self.paste_target != null and !std.meta.eql(self.paste_target, focused)) self.paste_target = null;
        if (owner == null or std.meta.eql(owner, focused)) return false;
        self.cancelCopyMode();
        return true;
    }

    fn invalidatePaneInput(self: *Server, handle: pane_mod.Handle) bool {
        const ref: ?pane_mod.LiveRef = handle.live_ref;
        if (std.meta.eql(self.paste_target, ref)) self.paste_target = null;
        if (!std.meta.eql(self.ui.copyOwner(), ref)) return false;
        self.exitCopyMode(handle);
        return true;
    }

    fn beforePaneDestroy(self: *Server) session_mod.BeforePaneDestroy {
        return .{ .context = self, .run = struct {
            fn run(context: *anyopaque, pane: *const window_mod.Pane) void {
                const server: *Server = @ptrCast(@alignCast(context));
                if (pane.handle) |handle| _ = server.invalidatePaneInput(handle);
            }
        }.run };
    }

    fn bracketedPasteTarget(self: *const Server, now_ms: u64) ?pane_mod.LiveRef {
        const ui = &self.ui;
        if (ui.mode != .normal or ui.repeatActive(now_ms)) return null;
        const window = &(self.session.windows[self.session.active_window] orelse return null);
        const pane = window.panes.get(window.focused_pane orelse return null) orelse return null;
        const handle = pane.handle orelse return null;
        if (pane.run) |execution| if (execution.exit != null) return null;
        return if (handle.fd() >= 0 and handle.bracketedPaste()) handle.live_ref else null;
    }

    fn handleTerminalInput(self: *Server, context: *const InputContext, bytes: []const u8, now_ms: u64, effects: *InputEffects) !void {
        var input = bytes;
        const max_paste_bytes = window_mod.Pane.max_input_bytes - bracketed_paste.frame_bytes;
        while (try self.terminal_input.next(self.allocator, max_paste_bytes, &input, now_ms)) |event| {
            switch (event) {
                .keys => |keys| try self.handleTerminalKeys(context, keys, now_ms, effects),
                .begin => {
                    try self.handleInput(context, self.appearance_input.flush(), effects);
                    if (self.shouldStop() or !self.attached()) break;
                    self.paste_target = self.bracketedPasteTarget(now_ms);
                    if (self.ui.mode == .prefix) self.ui.mode = .normal;
                },
                .paste => |text| {
                    const target = self.paste_target;
                    self.paste_target = null;
                    // Terminal output is asynchronous. Never turn a paste the
                    // outer terminal trusted into unframed input if focus or
                    // the pane's mode changed before delivery.
                    if (target != null and std.meta.eql(target, self.bracketedPasteTarget(now_ms))) {
                        try self.pasteFocused(text, now_ms, effects);
                    } else {
                        self.showNotice("Bracketed paste no longer available in this pane", now_ms, effects);
                    }
                },
                .discarded => {
                    self.paste_target = null;
                    self.showNotice("Incomplete or oversized terminal paste discarded", now_ms, effects);
                },
            }
            if (self.shouldStop() or !self.attached()) break;
        }
    }

    fn handleTerminalKeys(self: *Server, context: *const InputContext, keys: []const u8, now_ms: u64, effects: *InputEffects) !void {
        var input = keys;
        while (self.appearance_input.next(&input, now_ms, self.presentation.keyboard.input())) |event| {
            switch (event) {
                .keys => |ordinary| try self.handleInput(context, ordinary, effects),
                .report => |report| self.appearance_probe.receive(report),
                .keyboard_report => {
                    self.presentation.keyboard = self.presentation.keyboard.reported(now_ms);
                    if (self.presentation.keyboard == .want_push and self.key_codec == null) {
                        self.key_codec = kitty_keyboard.Codec.init() catch |err| {
                            self.diagnostics.pane_input.record(err);
                            self.presentation.keyboard = .off;
                            continue;
                        };
                    }
                },
                .key => |key| try self.handleEnhancedKey(context, key.value, key.bytes, now_ms, effects),
                .focus => |focus| {
                    self.outer_focus = focus;
                    if (focus != .unfocused) self.presentation.pending_desktop_notification = null;
                    self.reconcileTerminalFocus();
                },
            }
            if (self.shouldStop() or !self.attached()) break;
        }
    }

    fn handleEnhancedKey(self: *Server, context: *const InputContext, key: kitty_keyboard.Key, raw: []const u8, now_ms: u64, effects: *InputEffects) !void {
        const codec = &self.key_codec.?;
        var legacy_buffer: [64]u8 = undefined;
        const legacy = codec.encode(key, null, &legacy_buffer) catch |err| {
            self.diagnostics.pane_input.record(err);
            return self.handleInput(context, raw, effects);
        };
        if (self.reconcileInputFocus()) effects.redraw = true;
        const literal_prefix = self.ui.mode == .prefix and legacy.len == 1 and legacy[0] == context.config.prefix;
        if (literal_prefix) {
            self.ui.mode = .normal;
        } else if (self.ui.mode != .normal) {
            // A structured key is one event, not a series of modal commands.
            if (legacy.len == 1) return self.handleInput(context, legacy, effects);
            if (self.ui.mode == .prefix) self.ui.mode = .normal;
            return;
        } else if (legacy.len == 1) {
            const consumed = self.handleRepeatByte(context.config, legacy[0], now_ms, effects) catch |err| {
                try self.reportInteractiveFailure(err, now_ms, effects);
                return;
            };
            if (consumed) return;
            if (legacy[0] == context.config.prefix) {
                self.ui.mode = .prefix;
                return;
            }
        } else self.ui.clearRepeat();

        const handle = focusedHandle(&self.session) orelse return;
        var pane_buffer: [64]u8 = undefined;
        const encoded = codec.encode(key, handle.terminal(), &pane_buffer) catch |err| fallback: {
            self.diagnostics.pane_input.record(err);
            break :fallback legacy;
        };
        try self.writeInteractive(if (encoded.len != 0) encoded else raw, now_ms, effects);
    }

    fn applyAppearance(self: *Server, appearance: terminal_appearance.Appearance) void {
        if (std.meta.eql(self.appearance, appearance)) return;
        self.appearance = appearance;
        for (&self.session.windows) |*maybe_window| if (maybe_window.*) |*window| {
            var panes = window.panes.valueIterator();
            while (panes.next()) |pane| {
                const handle = pane.handle orelse continue;
                handle.setAppearance(appearance);
                if (handle.fd() < 0) continue;
                var buffer: [32]u8 = undefined;
                const report = handle.colorSchemeReport(&buffer) catch |err| {
                    self.diagnostics.pane_input.record(err);
                    continue;
                };
                if (report) |bytes| pane.queueInput(bytes) catch |err| self.diagnostics.pane_input.record(err);
            }
        };
    }

    fn pasteFocused(self: *Server, text: []const u8, now_ms: u64, effects: *InputEffects) !void {
        const target = self.focusedTarget() orelse return;
        const pane = self.session.windows[target.window].?.panes.get(target.pane) orelse return;
        const handle = pane.handle orelse return;
        const encoded = try handle.encodePaste(self.allocator, text);
        defer self.allocator.free(encoded);
        self.executeInteractiveIntent(.{ .pane_send_keys = .{ .target = target, .bytes = encoded } }, effects) catch |err| switch (err) {
            // Don't send a partial paste or terminate the session for a full queue.
            error.PaneInputBackpressure => self.showNotice("Paste exceeds available pane input space", now_ms, effects),
            else => try self.reportInteractiveFailure(err, now_ms, effects),
        };
    }

    fn writeInteractive(self: *Server, bytes: []const u8, now_ms: u64, effects: *InputEffects) !void {
        const target = self.focusedTarget() orelse return;
        self.executeInteractiveIntent(.{ .pane_send_keys = .{ .target = target, .bytes = bytes } }, effects) catch |err| switch (err) {
            error.PaneInputBackpressure => self.showNotice("Pane input queue full; input discarded", now_ms, effects),
            else => try self.reportInteractiveFailure(err, now_ms, effects),
        };
    }

    fn reportInteractiveFailure(self: *Server, err: anyerror, now_ms: u64, effects: *InputEffects) !void {
        switch (err) {
            error.RunInputClosed => self.showNotice("This pane no longer accepts input", now_ms, effects),
            error.JournalLimitReached => self.showNotice("Session history full; start a new session or delete this one", now_ms, effects),
            else => return err,
        }
    }

    fn showNotice(self: *Server, message: []const u8, now_ms: u64, effects: *InputEffects) void {
        @memcpy(self.ui.notification_buffer[0..message.len], message);
        self.ui.notification_len = message.len;
        self.ui.notification_until_ms = now_ms + 3_000;
        effects.redraw = true;
    }

    /// Dispatches one client read. Stops early when the client detached or the
    /// server was asked to stop, leaving the rest of the batch unread.
    pub fn handleInput(self: *Server, context: *const InputContext, input: []const u8, effects: *InputEffects) !void {
        const config = context.config;
        if (self.reconcileInputFocus()) effects.redraw = true;
        var byte_index: usize = 0;
        while (byte_index < input.len) {
            defer if (self.reconcileInputFocus()) {
                effects.redraw = true;
            };
            const byte = input[byte_index];
            byte_index += 1;
            const now_ms = monotonicMilliseconds();
            switch (self.ui.mode) {
                .labels => self.handleLabelByte(config, byte, effects) catch |err| try self.reportInteractiveFailure(err, now_ms, effects),
                .picker => self.handlePickerByte(config, byte, now_ms, effects) catch |err| try self.reportInteractiveFailure(err, now_ms, effects),
                .details => self.handleSessionDetailsByte(config, byte, effects),
                .rename => self.handleRenameByte(config, byte, effects) catch |err| try self.reportInteractiveFailure(err, now_ms, effects),
                .copy => try self.handleCopyModeByte(config, byte, effects),
                .prefix => {
                    self.ui.mode = .normal;
                    self.handlePrefixCommand(context, byte, now_ms, effects) catch |err| try self.reportInteractiveFailure(err, now_ms, effects);
                    if (self.shouldStop() or !self.attached()) break;
                },
                .normal => {
                    const consumed = self.handleRepeatByte(config, byte, now_ms, effects) catch |err| consumed: {
                        try self.reportInteractiveFailure(err, now_ms, effects);
                        break :consumed true;
                    };
                    if (consumed) continue;
                    if (byte == config.prefix) {
                        self.ui.mode = .prefix;
                    } else {
                        // Queue the longest ordinary run together, rather than
                        // attempting a PTY write for each byte.
                        const start = byte_index - 1;
                        byte_index = ordinaryInputEnd(input, byte_index, config.prefix);
                        try self.writeInteractive(input[start..byte_index], now_ms, effects);
                    }
                },
            }
        }
    }

    /// Unmapped keys leave the map open and never reach the shell.
    fn handleLabelByte(self: *Server, config: *const config_mod.Config, byte: u8, effects: *InputEffects) !void {
        const session = &self.session;
        const selected = self.ui.labelPane(byte);
        if (selected == null and !closesPaneMap(config, byte)) return;
        self.ui.clearLabels();
        if (selected) |pane_id| {
            if (session.active().panes.contains(pane_id)) {
                try self.executeInteractiveIntent(.{ .pane_focus = .{ .window = session.active_window, .pane = pane_id } }, effects);
            }
        }
        effects.redraw = true;
    }

    fn handlePickerByte(self: *Server, config: *const config_mod.Config, byte: u8, now_ms: u64, effects: *InputEffects) !void {
        const session = &self.session;
        const picker = &self.ui.mode.picker;
        const delta: i32 = if (config.matches(.picker_next, byte)) 1 else if (config.matches(.picker_previous, byte)) -1 else 0;
        effects.redraw = true;
        if (config.matches(.picker_cancel, byte)) {
            self.ui.mode.deinit();
        } else if (config.matches(.picker_select, byte)) {
            switch (picker.*) {
                .windows => |*windows| {
                    windows.refresh(session);
                    if (windows.selectedId()) |id| {
                        self.ui.mode.deinit();
                        try self.executeInteractiveIntent(.{ .window_select = id }, effects);
                    }
                },
                .pastes => |selected| {
                    const index = selected orelse return;
                    const entries = session.paste_history.items();
                    if (index >= entries.len) return;
                    self.ui.mode.deinit();
                    try self.pasteFocused(entries[index], now_ms, effects);
                },
                .layouts => |index| {
                    if (session.active().paneCount() < 2) return;
                    const bounds = self.paneBoundsAt(self.size, null);
                    self.ui.mode.deinit();
                    session.applyLayout(layout.Preset.all[index], bounds) catch |err| switch (err) {
                        error.TerminalTooSmall => {
                            self.showNotice("Layout does not fit this terminal", now_ms, effects);
                            return;
                        },
                        else => return err,
                    };
                    effects.layout_changed = true;
                },
            }
        } else switch (picker.*) {
            .windows => |*windows| {
                if (config.matches(.picker_backspace, byte)) {
                    windows.backspace(session);
                } else if (delta != 0) {
                    windows.move(delta);
                } else if (isPrintable(byte)) try windows.append(byte, session);
            },
            .pastes => |*index| if (delta != 0) {
                index.* = if (index.*) |i| modal.moveSelection(i, session.paste_history.len, delta) else 0;
            },
            .layouts => |*index| index.* = modal.moveSelection(index.*, layout.Preset.all.len, delta),
        }
    }

    fn handleSessionDetailsByte(self: *Server, config: *const config_mod.Config, byte: u8, effects: *InputEffects) void {
        if (byte == config.prefix or config.matches(.session_details, byte) or config.matches(.picker_cancel, byte)) self.ui.mode = .normal;
        effects.redraw = true;
    }

    fn handleRenameByte(self: *Server, config: *const config_mod.Config, byte: u8, effects: *InputEffects) !void {
        const name = &self.ui.mode.rename;
        if (config.matches(.rename_accept, byte)) {
            // Dismiss the modal so a rejected commit's notice can be shown.
            const accepted = name.*;
            self.ui.mode = .normal;
            try self.executeInteractiveIntent(.{ .window_rename = .{ .window = self.session.active_window, .name = accepted.slice() } }, effects);
        } else if (config.matches(.rename_cancel, byte)) {
            self.ui.mode = .normal;
        } else if (config.matches(.rename_backspace, byte) and name.len > 0) {
            name.len -= 1;
        } else if (isPrintable(byte) and name.len < name.bytes.len - 1) {
            name.bytes[name.len] = byte;
            name.len += 1;
        }
        effects.redraw = true;
    }

    fn handleCopyModeByte(self: *Server, config: *const config_mod.Config, byte: u8, effects: *InputEffects) !void {
        const window = self.session.active();
        const pane_id = window.focused_pane orelse return;
        const pane = window.panes.get(pane_id) orelse return;
        const handle = pane.handle orelse return;
        const rect = window.focusedRect() orelse return;
        const state = &self.ui.mode.copy;
        const previous_offset = handle.scrollOffset();
        switch (try copy_mode.handleByte(state, handle, rect.width, rect.height, &config.bindings, byte, self.allocator)) {
            .stay => {},
            .exit => self.exitCopyMode(handle),
            .yank => |copied| {
                defer self.allocator.free(copied);
                _ = try self.session.paste_history.push(self.allocator, copied);
                try self.queueClipboard(copied);
                self.exitCopyMode(handle);
            },
        }
        const offset = handle.scrollOffset();
        if (offset != previous_offset) try self.recordClientEvent(.pane_scrolled, .{ .window = self.session.active_window, .pane = pane_id }, .{ .scroll_offset = offset });
        effects.redraw = true;
    }

    /// A repeat table lets the key that follows a prefix command be pressed
    /// again without the prefix. Returns true when the byte was consumed.
    fn handleRepeatByte(self: *Server, config: *const config_mod.Config, byte: u8, now_ms: u64, effects: *InputEffects) !bool {
        if (!self.ui.repeatActive(now_ms)) return false;
        if (self.ui.repeat.?.table == .resize) {
            if (resizeDirection(config, byte)) |direction| {
                try self.resizeInteractive(direction, config.pane_resize_step, effects);
                self.ui.refreshRepeat(now_ms);
                return true;
            }
        }
        self.ui.clearRepeat();
        return false;
    }

    /// The byte following the prefix key.
    fn handlePrefixCommand(self: *Server, context: *const InputContext, byte: u8, now_ms: u64, effects: *InputEffects) !void {
        const config = context.config;
        const session = &self.session;
        const ui = &self.ui;
        if (byte == config.prefix) {
            try self.writeInteractive(&.{byte}, now_ms, effects);
        } else if (config.matches(.detach, byte)) {
            try self.detach();
        } else if (config.matches(.new_window, byte)) {
            var name: [32]u8 = undefined;
            const value = try std.fmt.bufPrint(&name, "window-{d}", .{session.openCount()});
            self.executeInteractiveIntent(.{ .window_create = .{ .name = value, .shell = .{ .path = context.shell, .command = context.command } } }, effects) catch |err| {
                if (err == error.JournalLimitReached) return err;
                self.diagnostics.spawn.record(err);
            };
        } else if (config.matches(.next_window, byte)) {
            try session.nextWindow(1);
            effects.layout_changed = true;
        } else if (config.matches(.previous_window, byte)) {
            try session.nextWindow(-1);
            effects.layout_changed = true;
        } else if (config.matches(.rename_window, byte)) {
            ui.mode = .{ .rename = .{} };
            effects.redraw = true;
        } else if (config.matches(.picker, byte)) {
            ui.mode = .{ .picker = .{ .windows = modal.Picker.init(self.allocator, session) } };
            effects.redraw = true;
        } else if (config.matches(.paste_history, byte)) {
            ui.mode = .{ .picker = .{ .pastes = 0 } };
            effects.redraw = true;
        } else if (config.matches(.layout_picker, byte)) {
            ui.mode = .{ .picker = .{ .layouts = 0 } };
            effects.redraw = true;
        } else if (config.matches(.toggle_sidebar, byte)) {
            try self.setSidebar(if (ui.sidebar_width == null) config.sidebar_width else null);
        } else if (config.matches(.toggle_zoom, byte)) {
            try self.togglePaneZoom();
        } else if (config.matches(.session_details, byte)) {
            ui.mode = .details;
            effects.redraw = true;
        } else if (config.matches(.session_snapshot, byte)) {
            effects.snapshot_requested = true;
        } else if (config.matches(.pane_labels, byte)) {
            self.activatePaneLabels(config);
            effects.redraw = ui.labelsActive();
        } else if (config.matches(.scroll_mode, byte)) {
            const window = session.active();
            const pane = window.panes.get(window.focused_pane orelse return) orelse return;
            const handle = pane.handle orelse return;
            const rect = window.focusedRect() orelse return;
            ui.mode = .{ .copy = copy_mode.State.enter(handle, rect.width, rect.height) };
            effects.redraw = true;
        } else if (config.matches(.paste, byte)) {
            const latest = session.paste_history.latest();
            if (latest.len != 0) try self.pasteFocused(latest, now_ms, effects);
        } else if (config.spawnBinding(byte)) |binding| {
            try self.splitInteractive(binding.direction, .{ .path = context.shell, .command = binding.commandPtr() }, binding.cwdPtr(), now_ms, effects);
        } else if (config.matches(.split_vertical, byte) or config.matches(.split_horizontal, byte)) {
            const direction: layout.SplitDirection = if (config.matches(.split_vertical, byte)) .vertical else .horizontal;
            self.splitInteractive(direction, .{ .path = context.shell, .command = context.command }, null, now_ms, effects) catch |err| {
                if (err == error.JournalLimitReached) return err;
                self.diagnostics.spawn.record(err);
            };
        } else if (config.matches(.focus_next, byte)) {
            try self.focusInteractive(session.active().nextPane(), effects);
        } else if (config.matches(.focus_left, byte) or config.matches(.focus_down, byte) or config.matches(.focus_up, byte) or config.matches(.focus_right, byte)) {
            const direction: window_mod.Direction = if (config.matches(.focus_left, byte)) .left else if (config.matches(.focus_down, byte)) .down else if (config.matches(.focus_up, byte)) .up else .right;
            try self.focusInteractive(session.active().paneInDirection(direction), effects);
        } else if (resizeDirection(config, byte)) |direction| {
            try self.resizeInteractive(direction, config.pane_resize_step, effects);
            ui.startRepeat(.resize, now_ms);
        } else if (config.matches(.close_pane, byte)) {
            if (self.focusedTarget()) |target| try self.executeInteractiveIntent(.{ .pane_close = target }, effects);
        }
    }

    fn focusInteractive(self: *Server, pane: ?layout.PaneId, effects: *InputEffects) !void {
        if (pane) |id| try self.executeInteractiveIntent(.{ .pane_focus = .{ .window = self.session.active_window, .pane = id } }, effects);
        effects.redraw = true;
    }

    fn resizeInteractive(self: *Server, direction: window_mod.Direction, amount: u16, effects: *InputEffects) !void {
        const target = self.focusedTarget() orelse return;
        self.executeInteractiveIntent(.{ .pane_resize = .{ .target = target, .direction = direction, .amount = amount } }, effects) catch |err| switch (err) {
            error.InvalidResize => {}, // At a layout edge: keep the repeat binding active.
            else => return err,
        };
    }

    fn splitInteractive(self: *Server, direction: layout.SplitDirection, shell: ShellLaunch, cwd: ?[*:0]const u8, now_ms: u64, effects: *InputEffects) !void {
        const target = self.focusedTarget() orelse {
            self.diagnostics.spawn.record(error.NoFocusedPane);
            return;
        };
        self.executeInteractiveIntent(.{ .split = .{ .target = target, .direction = direction, .shell = shell, .cwd = cwd } }, effects) catch |err| switch (err) {
            error.InvalidResize => self.showNotice("Terminal is too small for this split", now_ms, effects),
            error.SplitLaunchFailed => {}, // The launch failure was recorded by the executor.
            else => return err,
        };
    }

    const SplitLaunch = union(enum) {
        shell: ShellLaunch,
        direct: struct { argv: @FieldType(pane_mod.Handle.Launch, "argv"), control: *PendingControl },
    };

    fn splitPaneWithLaunch(self: *Server, window_id: u16, split_source: layout.PaneId, direction: layout.SplitDirection, launch: SplitLaunch, cwd: ?[*:0]const u8) !layout.PaneId {
        const session = &self.session;
        try session.journal.checkAppendAllowed(false);
        const window = &session.windows[window_id].?;
        const direct = launch == .direct;
        const focus = if (direct) window.focused_pane orelse return error.PaneNotFound else null;
        var candidate = try window.tree.cloneLive(session.allocator);
        defer candidate.deinit();
        const pane = try candidate.splitPane(split_source, direction);
        _ = try @import("mux_geometry.zig").capture(&candidate);
        // The sidebar can disappear after a split; the full frame is the
        // layout limit. Reject before spawning or recording the candidate.
        if (!candidate.fits(self.paneBoundsAt(self.size, null))) return error.InvalidResize;
        // Reserve the pane registry before committing; installation afterwards
        // performs no allocation. Candidate IDs never leak into the live tree.
        try window.panes.ensureUnusedCapacity(session.allocator, 1);
        var inherited_cwd_buf: [std.posix.PATH_MAX]u8 = undefined;
        const effective_cwd = cwd orelse paneCwd(window, split_source, &inherited_cwd_buf);
        var handle = try pane_mod.Handle.spawnWith(switch (launch) {
            .shell => |shell| .{ .shell = shell },
            .direct => |execution| .{ .argv = execution.argv },
        }, effective_cwd, 1, 1, self.sessionId());
        errdefer handle.deinit();
        handle.setAppearance(self.appearance);
        // Replay of a split selects its new pane. Restore the former focus
        // in the same transaction for direct runs, without changing live focus.
        const facts = [_]journal.Log.Fact{
            .{ .kind = .pane_split, .target = .{ .window = window_id, .pane = pane }, .detail = .{ .split = if (direction == .vertical) .vertical else .horizontal }, .split_source = split_source },
            .{ .kind = .pane_focused, .target = .{ .window = window_id, .pane = focus } },
        };
        if (launch == .shell) {
            _ = try session.journal.appendBatch(facts[0..1]);
            std.mem.swap(layout.Tree, &window.tree, &candidate);
            window.panes.putAssumeCapacity(pane, .{ .open = true, .handle = handle });
            window.focused_pane = pane;
            window.zoomed = false;
            return pane;
        }

        const control = launch.direct.control;
        try self.runAddress(control, window_id, pane, handle.live_ref);
        errdefer {
            control.response.clearRetainingCapacity();
            control.text_response = false;
        }

        // Preview this layout within the control turn, without publishing a
        // frame or releasing the child. Roll back the tree and live geometry
        // on either a PTY resize or journal failure. Like attachment resize,
        // this can restore dimensions but cannot undo an emitted SIGWINCH.
        const was_zoomed = window.zoomed;
        std.mem.swap(layout.Tree, &window.tree, &candidate);
        window.panes.putAssumeCapacity(pane, .{ .open = true, .handle = handle, .run = .{} });
        window.zoomed = false;
        var separators: std.ArrayListUnmanaged(layout.Separator) = .empty;
        defer separators.deinit(self.allocator);
        self.commitRunLayout(&separators, &facts) catch |err| {
            window.zoomed = was_zoomed;
            var staged = window.panes.fetchRemove(pane).?.value;
            staged.handle = null; // still owned by handle's errdefer
            staged.deinit();
            std.mem.swap(layout.Tree, &window.tree, &candidate);
            try self.rollbackRelayout();
            return err;
        };
        std.mem.swap(std.ArrayListUnmanaged(layout.Separator), &self.presentation.separators, &separators);
        self.clampCopyCursorToFocusedPane();
        return pane;
    }

    fn commitRunLayout(self: *Server, separators: *std.ArrayListUnmanaged(layout.Separator), facts: []const journal.Log.Fact) !void {
        try self.relayoutAt(self.paneBounds(), self.size, separators);
        _ = try self.session.journal.appendBatch(facts);
    }
};

fn paneCwd(window: *const window_mod.Window, pane: layout.PaneId, buf: *[std.posix.PATH_MAX]u8) ?[*:0]const u8 {
    const source = window.panes.get(pane) orelse return null;
    const handle = source.handle orelse return null;
    // Shell integration is optional, and its last report can be stale.
    if (handle.processCwd(buf)) |path| {
        if (c.access(path.ptr, c.X_OK) == 0) return path.ptr;
    }
    const reported = handle.pwd(buf) orelse return null;
    return if (c.access(reported.ptr, c.X_OK) == 0) reported.ptr else null;
}

fn layoutWindow(window: *window_mod.Window, bounds: layout.Rect, size: Size, separators: *std.ArrayListUnmanaged(layout.Separator)) !void {
    try window.computeRects(bounds, separators);
    window.viewport = .{ .x = 0, .y = 0, .width = size.columns, .height = size.rows };
    var iterator = window.panes.iterator();
    while (iterator.next()) |entry| {
        const pane = entry.value_ptr;
        const rect = window.visibleRect(entry.key_ptr.*, pane.rect) orelse pane.rect;
        try pane.resizeHandle(.{
            .columns = rect.width,
            .rows = rect.height,
            .cell_width = size.cell_width,
            .cell_height = size.cell_height,
        });
    }
}

fn createWindow(session: *session_mod.Session, shell: [*:0]const u8, command: ?[*:0]const u8, size: Size, name: []const u8, session_id: ?[*:0]const u8) !session_mod.WindowId {
    try session.journal.checkAppendAllowed(false);
    const id = try session.availableWindow();
    var window = window_mod.Window.init(session.allocator, name);
    errdefer window.deinit();
    const pane = try window.createInitialPane();
    var handle = try pane_mod.Handle.spawnInSession(shell, command, null, size.columns, size.rows, session_id);
    window.attachHandle(pane, handle) catch |err| {
        handle.deinit();
        return err;
    };
    try session.installWindow(id, window, true);
    return id;
}

fn requestDigest(request: protocol.Control, payload: []const u8) [32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    // Hash values, never padding from the local extern wire struct.
    hash.update(&.{ request.version_, request.operation, request.direction });
    var window: [2]u8 = undefined;
    var pane: [4]u8 = undefined;
    std.mem.writeInt(u16, &window, request.window_id, .little);
    std.mem.writeInt(u32, &pane, request.pane_id, .little);
    hash.update(&window);
    hash.update(&pane);
    hash.update(payload);
    return hash.finalResult();
}

fn controlErrorCode(err: anyerror) ?protocol.ControlError.Code {
    return switch (err) {
        error.InvalidControl, error.InvalidCommand, error.InvalidCharacter, error.Overflow, error.InvalidJournal, error.InvalidSessionName => .invalid_command,
        error.WindowNotFound => .window_not_found,
        error.PaneNotFound => .pane_not_found,
        error.NotARun => .not_a_run,
        error.RunNotSettled => .run_not_settled,
        error.InvalidReport => .invalid_report,
        error.NoLiveParent => .no_live_parent,
        error.CaptureFailed => .capture_failed,
        error.InvalidResize => .invalid_resize,
        error.SpawnFailed, error.RandomFailed, error.RenderCacheInitFailed, error.SplitLaunchFailed => .spawn_failed,
        error.TooManyWindows, error.TooManyNodes, error.PaneIdentityExhausted, error.PaneInputBackpressure, error.RunInputClosed, error.InvalidMuxGeometry, error.ResizeFailed => .operation_failed,
        error.RequestConflict => .request_conflict,
        error.RequestExpired => .request_expired,
        error.RequestUnsupported => .request_unsupported,
        error.JournalLimitReached => .journal_full,
        error.JournalNeedsRecovery, error.JournalAppendFailed, error.JournalSyncFailed => .needs_recovery,
        error.InvalidRequestReceipt => .invalid_command,
        else => null,
    };
}

fn windowPosition(session: *const session_mod.Session, id: session_mod.WindowId) ?usize {
    for (session.order[0..session.order_len], 0..) |candidate, index| if (candidate == id) return index;
    return null;
}

fn focusedHandle(session: *const session_mod.Session) ?pane_mod.Handle {
    const window = if (session.windows[session.active_window]) |*window| window else return null;
    const pane = window.panes.get(window.focused_pane orelse return null) orelse return null;
    return pane.handle;
}

fn focusedRef(session: *const session_mod.Session) ?pane_mod.LiveRef {
    return if (focusedHandle(session)) |handle| handle.live_ref else null;
}

fn resizeDirection(config: *const config_mod.Config, byte: u8) ?window_mod.Direction {
    if (config.matches(.resize_left, byte)) return .left;
    if (config.matches(.resize_down, byte)) return .down;
    if (config.matches(.resize_up, byte)) return .up;
    if (config.matches(.resize_right, byte)) return .right;
    return null;
}

fn isPrintable(byte: u8) bool {
    return byte >= 0x20 and byte < 0x7f;
}

fn ordinaryInputEnd(input: []const u8, start: usize, prefix: u8) usize {
    return std.mem.indexOfScalarPos(u8, input, start, prefix) orelse input.len;
}

fn writePane(session: *session_mod.Session, target: Server.PaneTarget, bytes: []const u8) !void {
    const window = &session.windows[target.window].?;
    const pane = window.panes.getPtr(target.pane) orelse return error.PaneNotFound;
    // Input is a live PTY effect, not a durable fact. Capacity doesn't affect
    // delivery, but an uncertain write still fences this session's writer.
    if (session.journal.append_failed) return error.JournalNeedsRecovery;
    try pane.queueInput(bytes);
    const handle = pane.handle.?;
    // A failed write cannot make progress on a later POLLOUT. Its caller
    // reports the error; discard the undeliverable remainder here.
    _ = handle.flushInput() catch |err| {
        handle.input.discard();
        return err;
    };
}

fn terminalSize(fd: c_int) !Size {
    return @import("attachment.zig").terminalSize(fd, .disabled);
}

/// Rejections are terminal: one bounded envelope is attempted and the socket
/// is then closed, so a non-reading peer cannot retain server memory or work.
fn reject(connection: *transport.Connection, allocator: std.mem.Allocator) void {
    var message: std.ArrayListUnmanaged(u8) = .empty;
    defer message.deinit(allocator);
    protocol.encodeBytes(.rejected, "", &message, allocator) catch return;
    _ = connection.write(message.items) catch {};
}

fn monotonicMilliseconds() u64 {
    var value: c.timespec = undefined;
    if (c.clock_gettime(c.CLOCK_MONOTONIC, &value) != 0) return 0;
    return @as(u64, @intCast(value.tv_sec)) * 1000 + @as(u64, @intCast(value.tv_nsec)) / 1_000_000;
}

test "prefix and repeat resize bindings use the configured step" {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    const id = try server.session.createWindow("main");
    try server.session.selectWindow(id);
    const window = server.session.active();
    _ = try window.splitFocused(.horizontal);
    try server.relayout();
    const initial = window.panes.get(0).?.rect.width;
    var config: config_mod.Config = .{};
    config_mod.parseLine(&config, "pane-resize-step = 3");
    const context = Server.InputContext{ .config = &config, .shell = "/bin/sh", .command = null };
    var effects: Server.InputEffects = .{};
    const key = config.binding(.resize_right).keys[0];
    try server.handleInput(&context, &.{ config.prefix, key }, &effects);
    try std.testing.expect(effects.layout_changed);
    try server.relayout();
    try std.testing.expectEqual(initial + 3, window.panes.get(0).?.rect.width);

    effects = .{};
    try std.testing.expect(try server.handleRepeatByte(&config, key, server.ui.repeat.?.deadline_ms - 1, &effects));
    try std.testing.expect(effects.layout_changed);
    try server.relayout();
    try std.testing.expectEqual(initial + 6, window.panes.get(0).?.rect.width);
}

test "render emits the configured terminal title only when the payload changes" {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    try server.session.setName("work");
    const id = try server.session.createWindow("logs");
    try server.session.selectWindow(id);
    var config: config_mod.Config = .{};
    config_mod.parseLine(&config, "terminal-title-format = #{session_name}:#{window_index} #{window_name}");
    const options = Server.RenderOptions.fromConfig(&config, false);
    try server.render(options);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, server.presentation.render_bytes.items, "\x1b]2;work:0 logs\x1b\\"));
    server.presentation.render_bytes.clearRetainingCapacity();
    try server.render(options);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, server.presentation.render_bytes.items, "\x1b]2;"));
    server.presentation.render_bytes.clearRetainingCapacity();

    try server.session.renameWindow(server.session.active_window, "build");
    try server.render(options);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, server.presentation.render_bytes.items, "\x1b]2;work:0 build\x1b\\"));
    try std.testing.expectEqualStrings("work:0 build", server.presentation.title.?.slice());
}

test "repeatable resize bindings refresh and expire after 500 ms" {
    var ui = UiState{};
    ui.startRepeat(.resize, 100);
    try std.testing.expect(ui.repeatActive(599));
    ui.refreshRepeat(599);
    try std.testing.expect(ui.repeatActive(1_098));
    try std.testing.expect(!ui.repeatActive(1_099));
}

test "pane map runs top to bottom and waits for selection or cancellation" {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    const window_id = try server.session.createWindow("main");
    try server.session.selectWindow(window_id);
    const window = server.session.active();
    const first = window.focused_pane.?;
    const second = try window.splitFocused(.vertical);

    const config: config_mod.Config = .{};
    var effects: Server.InputEffects = .{};
    window.focused_pane = first;
    server.activatePaneLabels(&config);
    try std.testing.expectEqual(@as(usize, 2), server.ui.mode.labels.len);
    try std.testing.expectEqual(first, server.ui.labelPane('0').?);
    try std.testing.expectEqual(second, server.ui.labelPane('1').?);
    try server.handleLabelByte(&config, 'x', &effects);
    try std.testing.expect(server.ui.labelsActive());
    try std.testing.expect(!effects.redraw);
    try server.handleLabelByte(&config, '1', &effects);
    try std.testing.expectEqual(second, window.focused_pane.?);
    try std.testing.expect(!server.ui.labelsActive());
    try std.testing.expect(effects.redraw);

    for ([_]u8{ 'q', 0x1b }) |key| {
        effects = .{};
        server.activatePaneLabels(&config);
        try server.handleLabelByte(&config, key, &effects);
        try std.testing.expectEqual(second, window.focused_pane.?);
        try std.testing.expect(!server.ui.labelsActive());
        try std.testing.expect(effects.redraw);
    }

    var custom = config;
    custom.bindings[@backingInt(config_mod.Action.pane_labels)] = config_mod.Binding.init("0");
    server.activatePaneLabels(&custom);
    try std.testing.expectEqual(@as(?layout.PaneId, null), server.ui.labelPane('0'));
    try std.testing.expectEqual(first, server.ui.labelPane('1').?);
    try server.handleLabelByte(&custom, '0', &effects);
    try std.testing.expect(!server.ui.labelsActive());
    try std.testing.expectEqual(second, window.focused_pane.?);
}

test "pane labels run left to right after a split collapses" {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    const window_id = try server.session.createWindow("main");
    try server.session.selectWindow(window_id);
    const window = server.session.active();
    const left = window.focused_pane.?;
    const right = try window.splitFocused(.horizontal);
    window.focused_pane = left;
    const middle = try window.splitFocused(.horizontal);

    const config: config_mod.Config = .{};
    server.activatePaneLabels(&config);
    try std.testing.expectEqual(left, server.ui.labelPane('0').?);
    try std.testing.expectEqual(middle, server.ui.labelPane('1').?);
    try std.testing.expectEqual(right, server.ui.labelPane('2').?);

    try server.session.closePane(window_id, left, false, server.beforePaneDestroy());
    server.activatePaneLabels(&config);
    try std.testing.expectEqual(middle, server.ui.labelPane('0').?);
    try std.testing.expectEqual(right, server.ui.labelPane('1').?);
    try std.testing.expectEqual(@as(?layout.PaneId, null), server.ui.labelPane('2'));
}

test "ordinary pane input is batched up to the next prefix" {
    try std.testing.expectEqual(@as(usize, 7), ordinaryInputEnd("echo hi\x01c", 1, 0x01));
    try std.testing.expectEqual(@as(usize, 7), ordinaryInputEnd("payload", 1, 0x01));
    try std.testing.expectEqual(@as(usize, 1), ordinaryInputEnd("x\x01c", 1, 0x01));
}

test "the attachment uses one poll entry and requests writes only with queued output" {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    var peer = try test_socket.attach(&server, server.size);
    defer peer.deinit();
    var endpoint = try test_socket.Path.create();
    defer endpoint.deinit();
    var listener = try transport.Listener.create(&endpoint.socket);
    defer listener.deinit();

    const attached = (try server.buildPollSet(&listener)).attachment.?;
    try std.testing.expectEqual(@as(usize, 2), server.poll.fds.items.len);
    try std.testing.expectEqual(server.socket_client.?.fd(), server.poll.fds.items[attached].fd);
    try std.testing.expectEqual(@as(c_short, c.POLLIN | c.POLLOUT), server.poll.fds.items[attached].events);

    server.presentation.output.clear();
    const idle = (try server.buildPollSet(&listener)).attachment.?;
    try std.testing.expectEqual(@as(c_short, c.POLLIN), server.poll.fds.items[idle].events);

    try server.detach();
    try std.testing.expect((try server.buildPollSet(&listener)).attachment == null);
}

test "socket presentation streams large output without interleaving clipboard or color probes" {
    var endpoint = try test_socket.Path.create();
    defer endpoint.deinit();
    const path = &endpoint.socket;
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
    const acceptance = (try protocol.decode(&server.presentation.output.bytes)).?;
    try std.testing.expectEqual(protocol.Tag.accepted, acceptance.tag);
    server.presentation.output.clear();
    try server.queueOutputChunk();
    const startup = (try protocol.decode(&server.presentation.output.bytes)).?;
    try std.testing.expectEqualStrings(terminal_appearance.subscribe ++ terminal_appearance.query_colors, startup.payload);
    server.presentation.output.bytes.clearRetainingCapacity();
    const payload = try std.testing.allocator.alloc(u8, protocol.max_payload_bytes + 7);
    defer std.testing.allocator.free(payload);
    @memset(payload, 'x');
    try server.presentation.render_bytes.appendSlice(std.testing.allocator, payload);

    try server.queueOutputChunk();
    try std.testing.expectEqual(output_queue.max_pending_bytes, server.presentation.output.pending());
    const first = (try protocol.decode(&server.presentation.output.bytes)).?;
    try std.testing.expectEqual(protocol.Tag.output, first.tag);
    try std.testing.expectEqual(protocol.max_payload_bytes, first.payload.len);
    try server.queueClipboard("yam");
    server.appearance_probe.queued = .refresh;
    try std.testing.expectEqual(output_queue.max_pending_bytes, server.presentation.output.pending());
    server.presentation.output.bytes.clearRetainingCapacity();
    server.presentation.output.start = 0;

    try server.queueOutputChunk();
    const second = (try protocol.decode(&server.presentation.output.bytes)).?;
    try std.testing.expectEqualStrings("xxxxxxx", second.payload);
    try std.testing.expectEqual(@as(usize, 0), server.presentation.render_bytes.items.len);
    server.presentation.output.bytes.clearRetainingCapacity();
    try server.queueOutputChunk();
    const probe = (try protocol.decode(&server.presentation.output.bytes)).?;
    try std.testing.expectEqualStrings(terminal_appearance.query_colors, probe.payload);
    server.presentation.output.bytes.clearRetainingCapacity();
    try server.queueOutputChunk();
    const clipboard = (try protocol.decode(&server.presentation.output.bytes)).?;
    try std.testing.expectEqualStrings("\x1b]52;c;eWFt\x07", clipboard.payload);
}

test "focused progress refreshes, coalesces behind output, and does not revive stale reports" {
    const Step = struct {
        fn report(handle: pane_mod.Handle, bytes: []const u8) void {
            c.ghostty_terminal_vt_write(@ptrCast(handle.terminal()), bytes.ptr, bytes.len);
        }
        fn expect(server: *Server, now_ms: u64, expected: ?[]const u8) !void {
            const presentation = &server.presentation;
            try presentation.queueProgress(server.allocator, focusedHandle(&server.session), now_ms);
            if (expected) |payload| {
                const frame = (try protocol.decode(&presentation.output.bytes)).?;
                try std.testing.expectEqual(protocol.Tag.output, frame.tag);
                try std.testing.expectEqualStrings(payload, frame.payload);
                presentation.output.clear();
            } else try std.testing.expectEqual(@as(usize, 0), presentation.output.pending());
        }
    };
    const allocator = std.testing.allocator;
    var server = try Server.initDetached(allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    const id = try server.session.createWindow("main");
    try server.session.selectWindow(id);
    const window = server.session.active();
    const left = window.focused_pane.?;
    const right = try window.splitFocused(.horizontal);
    const a = try pane_mod.Handle.spawn("/bin/sh", 20, 10);
    try window.attachHandle(left, a);
    const b = try pane_mod.Handle.spawn("/bin/sh", 20, 10);
    try window.attachHandle(right, b);
    window.focused_pane = left;

    Step.report(a, "\x1b]9;4;1;50\x07");
    try Step.expect(&server, 1, "\x1b]9;4;1;50\x1b\\");
    Step.report(b, "\x1b]9;4;2\x07");
    try Step.expect(&server, 2, null);
    Step.report(a, "\x1b]9;4;1;50\x07");
    try Step.expect(&server, 3, "\x1b]9;4;1;50\x1b\\");
    window.focused_pane = right;
    try Step.expect(&server, 4, "\x1b]9;4;2\x1b\\");
    window.focused_pane = left;
    try Step.expect(&server, 5, "\x1b]9;4;1;50\x1b\\");

    try server.presentation.render_bytes.appendSlice(allocator, "frame transaction");
    Step.report(a, "\x1b]9;4;1;60\x07");
    try Step.expect(&server, 6, null);
    Step.report(a, "\x1b]9;4;4;70\x07");
    try Step.expect(&server, 7, null);
    var probe: terminal_appearance.Probe = .{};
    try server.presentation.queueOutputChunk(allocator, &probe, 7);
    Step.report(a, "\x1b]9;4;3\x07");
    try Step.expect(&server, 8, "frame transaction");
    try Step.expect(&server, 9, "\x1b]9;4;3\x1b\\");
    Step.report(a, "\x1b]9;4;0\x07");
    try Step.expect(&server, 10, @import("ansi.zig").clear_progress);
    Step.report(a, "\x1b]9;4;1;\x07");
    try Step.expect(&server, 11, "\x1b]9;4;1;\x1b\\");
    Step.report(a, "\x1bc");
    try Step.expect(&server, 12, @import("ansi.zig").clear_progress);

    window.focused_pane = right;
    try Step.expect(&server, 14_998, "\x1b]9;4;2\x1b\\");
    server.presentation.resetAttachment();
    try Step.expect(&server, 14_999, "\x1b]9;4;2\x1b\\");
    try Step.expect(&server, 15_000, @import("ansi.zig").clear_progress);
    server.presentation.resetAttachment();
    try Step.expect(&server, 15_001, null);
}

test "server relayout applies split geometry to both pane PTYs" {
    const shell = "/bin/sh";
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    const window_id = try createWindow(&server.session, shell.ptr, null, server.size, "main", null);
    try server.session.selectWindow(window_id);
    const window = server.session.active();
    const new_pane = try window.splitFocused(.vertical);
    const handle = try pane_mod.Handle.spawn(shell.ptr, 1, 1);
    try window.attachHandle(new_pane, handle);

    try server.relayout();
    const added = window.panes.get(new_pane) orelse unreachable;
    try std.testing.expectEqual(@as(u16, 80), added.rect.width);
    try std.testing.expect(added.rect.height > 1);
}

test "prefix zoom fills the terminal and restores the split view" {
    const shell = "/bin/sh";
    var server = try testInputServer(shell);
    defer server.deinit();
    const config: config_mod.Config = .{};
    const context = Server.InputContext{ .config = &config, .shell = shell, .command = null };
    const toggle = &.{ config.prefix, 'z' };
    var effects: Server.InputEffects = .{};
    const window = server.session.active();
    try server.handleInput(&context, toggle, &effects);
    try std.testing.expect(!window.zoomed);

    try testSplit(&server, shell, .horizontal, null);
    try server.setSidebar(24);
    const focused = window.focused_pane.?;
    const left = window.panes.get(0).?;
    const right = window.panes.get(focused).?;
    const ratios = try @import("mux_geometry.zig").capture(&window.tree);
    const journal_count = server.session.journal.events.items.len;
    c.ghostty_terminal_vt_write(@ptrCast(left.handle.?.terminal()), "L", 1);
    c.ghostty_terminal_vt_write(@ptrCast(right.handle.?.terminal()), "R", 1);
    try server.render(Server.RenderOptions.fromConfig(&config, true));

    server.presentation.full_redraw_pending = false;
    try server.handleInput(&context, toggle, &effects);
    try std.testing.expect(window.zoomed);
    try std.testing.expect(server.presentation.full_redraw_pending);
    try std.testing.expect(!effects.layout_changed);
    try std.testing.expectEqual(journal_count, server.session.journal.events.items.len);
    try std.testing.expectEqual(server.size, try terminalSize(right.handle.?.fd()));
    try std.testing.expectEqual(left.rect.width, (try terminalSize(left.handle.?.fd())).columns);
    try server.render(Server.RenderOptions.fromConfig(&config, true));
    const target = &server.presentation.desired;
    try std.testing.expectEqualStrings("R", target.grapheme(target.cell(0, 0).*, 0));
    for ([_]u16{ 23, left.rect.x, left.rect.right(), right.rect.x }) |x| {
        try std.testing.expectEqualStrings("", target.grapheme(target.cell(x, 0).*, 0));
    }

    try std.testing.expect(try server.resize(.{ .columns = 100, .rows = 30 }));
    try std.testing.expectEqual(server.size, try terminalSize(right.handle.?.fd()));
    try server.handleInput(&context, toggle, &effects);
    try std.testing.expect(!window.zoomed);
    try std.testing.expectEqual(focused, window.focused_pane.?);
    try std.testing.expectEqualDeep(ratios, try @import("mux_geometry.zig").capture(&window.tree));
    const restored_left = window.panes.get(0).?.rect;
    const restored_right = window.panes.get(focused).?.rect;
    try std.testing.expectEqual(restored_right.width, (try terminalSize(right.handle.?.fd())).columns);
    try server.render(Server.RenderOptions.fromConfig(&config, true));
    try std.testing.expectEqualStrings("L", target.grapheme(target.cell(restored_left.x, 0).*, 0));
    try std.testing.expectEqualStrings("│", target.grapheme(target.cell(restored_left.right(), 0).*, 0));
    try std.testing.expectEqualStrings("R", target.grapheme(target.cell(restored_right.x, 0).*, 0));
    try std.testing.expectEqualStrings("│", target.grapheme(target.cell(23, 0).*, 0));
}

test "sidebar toggle resizes PTYs without changing split ratios or journaling" {
    const shell = "/bin/sh";
    var server = try testInputServer(shell);
    defer server.deinit();
    const first = server.session.active_window;
    const second = try createWindow(&server.session, shell, null, server.size, "logs", null);
    try server.session.selectWindow(first);
    const window = server.session.active();
    try testSplit(&server, shell, .horizontal, null);
    try server.relayout();
    var config: config_mod.Config = .{};
    config_mod.parseLine(&config, "sidebar-width = 34");
    config_mod.parseLine(&config, "theme-pane-active-border = colour240");
    const context = Server.InputContext{ .config = &config, .shell = shell, .command = null };
    const journal_count = server.session.journal.events.items.len;
    const focus = window.focused_pane.?;
    const ratios = try @import("mux_geometry.zig").capture(&window.tree);
    const original = window.panes.get(focus).?.rect;
    const toggle = &.{ config.prefix, 't' };
    var effects = Server.InputEffects{};

    try server.handleInput(&context, toggle, &effects);
    try std.testing.expectEqual(@as(?u16, 34), server.ui.sidebar_width);
    try std.testing.expect(server.presentation.full_redraw_pending);
    try std.testing.expect(!effects.layout_changed);
    const reduced = server.paneBounds();
    try std.testing.expectEqual(@as(u16, 34), reduced.x);
    try std.testing.expectEqual(server.size.columns - 34, reduced.width);
    var panes = window.panes.valueIterator();
    while (panes.next()) |pane| {
        try std.testing.expectEqual(pane.rect.width, (try terminalSize(pane.handle.?.fd())).columns);
        try std.testing.expect(pane.rect.x >= reduced.x and pane.rect.right() <= reduced.right());
    }
    const inactive = server.session.windows[second].?.panes.get(0).?;
    try std.testing.expectEqual(reduced.width, (try terminalSize(inactive.handle.?.fd())).columns);
    try std.testing.expectEqual(focus, window.focused_pane.?);
    try std.testing.expectEqual(first, server.session.active_window);

    try server.render(Server.RenderOptions.fromConfig(&config, true));
    const target = &server.presentation.desired;
    try std.testing.expectEqual(@as(usize, server.size.columns), target.width);
    const divider = target.cell(reduced.x - 1, 0).*;
    try std.testing.expectEqualStrings("│", target.grapheme(divider, 0));
    const split = server.presentation.separators.items[0].rect;
    const split_cell = target.cell(split.x, split.y).*;
    try std.testing.expectEqualStrings("│", target.grapheme(split_cell, split.y));
    try std.testing.expectEqualDeep(split_cell.style, divider.style);
    try std.testing.expectEqualStrings("›", target.grapheme(target.cell(0, 0).*, 0));
    try std.testing.expectEqualStrings("0", target.grapheme(target.cell(2, 0).*, 0));
    try std.testing.expect(!target.cell(2, 0).style.inverse);

    try server.handleInput(&context, toggle, &effects);
    try std.testing.expect(server.ui.sidebar_width == null);
    try std.testing.expectEqual(server.size.columns, server.paneBounds().width);
    try std.testing.expectEqualDeep(original, window.panes.get(focus).?.rect);
    try std.testing.expectEqualDeep(ratios, try @import("mux_geometry.zig").capture(&window.tree));
    try std.testing.expectEqual(journal_count, server.session.journal.events.items.len);

    try server.handleInput(&context, toggle, &effects);
    try server.detach();
    try std.testing.expect(server.ui.sidebar_width == null);
    try std.testing.expectEqual(server.size.columns, (try terminalSize(inactive.handle.?.fd())).columns);
}

test "sidebar format uses the pane count and focus of each window" {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    const main = try server.session.createWindow("main");
    const logs = try server.session.createWindow("logs");
    _ = try server.session.windows[logs].?.splitFocused(.horizontal);
    try server.session.selectWindow(main);
    try server.setSidebar(config_mod.Config.default_sidebar_width);
    var config: config_mod.Config = .{};
    config_mod.parseLine(&config, "sidebar-format = #{window_name} [#{pane_count}] p#{active_pane_id}");
    try server.render(Server.RenderOptions.fromConfig(&config, true));

    const target = &server.presentation.desired;
    for ([_][]const u8{ "main [1] p0", "logs [2] p1" }, 0..) |text, y| {
        for (text, 2..) |byte, x| try std.testing.expectEqualStrings(&.{byte}, target.grapheme(target.cell(x, y).*, y));
    }
    try std.testing.expectEqualStrings("›", target.grapheme(target.cell(0, 0).*, 0));
    try std.testing.expectEqualStrings("", target.grapheme(target.cell(0, 1).*, 1));
    try std.testing.expect(!target.cell(2, 0).style.inverse);
}

test "checkpoint publication updates the sidebar footer in an incremental frame" {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    _ = try server.session.createWindow("main");
    try server.setSidebar(config_mod.Config.default_sidebar_width);
    const config: config_mod.Config = .{};
    try server.render(Server.RenderOptions.fromConfig(&config, true));
    server.presentation.markPresented(1);
    server.presentation.full_redraw_pending = false;

    const y = server.size.rows - 1;
    const target = &server.presentation.desired;
    try std.testing.expectEqualStrings("", target.grapheme(target.cell(1, y).*, y));
    server.noteCheckpoint(1_700_000_000);
    try std.testing.expect(server.presentation.frame_dirty and !server.presentation.full_redraw_pending);
    try server.render(Server.RenderOptions.fromConfig(&config, false));
    for ("Saved 2023-11-14 22:13:20Z", 1..) |byte, x| {
        try std.testing.expectEqualStrings(&.{byte}, target.grapheme(target.cell(x, y).*, y));
    }
    try std.testing.expectEqualStrings("│", target.grapheme(target.cell(config.sidebar_width - 1, y).*, y));
    try std.testing.expectEqualStrings("›", target.grapheme(target.cell(0, 0).*, 0));
}

test "control rename updates sidebar with an incremental frame and no relayout" {
    var server = try testInputServer("/bin/sh");
    defer server.deinit();
    try server.setSidebar(config_mod.Config.default_sidebar_width);
    var config: config_mod.Config = .{};
    config_mod.parseLine(&config, "sidebar-format = #{window_name}");
    try server.render(Server.RenderOptions.fromConfig(&config, true));
    server.presentation.full_redraw_pending = false;
    server.presentation.frame_dirty = false;
    server.session.active().viewport.width = 0;

    try testControl(&server, .window_rename, server.session.active_window, 0, "renamed");
    try std.testing.expectEqual(@as(u16, 0), server.session.active().viewport.width);
    try std.testing.expect(server.presentation.frame_dirty and !server.presentation.full_redraw_pending);
    try server.render(Server.RenderOptions.fromConfig(&config, false));
    const target = &server.presentation.desired;
    for ("renamed", 2..) |byte, x| try std.testing.expectEqualStrings(&.{byte}, target.grapheme(target.cell(x, 0).*, 0));
}

test "window activity comes from unfocused panes and damages sidebar rows on report-only updates" {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    const main = try server.session.createWindow("main");
    const work = try server.session.createWindow("work");
    const window = &server.session.windows[work].?;
    const right = try window.splitFocused(.horizontal);
    const left_handle = try pane_mod.Handle.spawn("/bin/sh", 20, 10);
    try window.attachHandle(0, left_handle);
    const right_handle = try pane_mod.Handle.spawn("/bin/sh", 20, 10);
    try window.attachHandle(right, right_handle);
    try server.session.selectWindow(main);
    try server.setSidebar(config_mod.Config.default_sidebar_width);
    const config: config_mod.Config = .{};
    try server.render(Server.RenderOptions.fromConfig(&config, true));

    const cases = [_]struct { handle: pane_mod.Handle, report: []const u8, glyph: []const u8 }{
        .{ .handle = right_handle, .report = "\x1b]7501;state=working\x07", .glyph = "~" },
        .{ .handle = left_handle, .report = "\x1b]7501;state=blocked\x07", .glyph = "!" },
        .{ .handle = left_handle, .report = "\x1b]133;A\x07", .glyph = "~" },
        .{ .handle = right_handle, .report = "\x1b]7501;state=done\x07", .glyph = "+" },
        .{ .handle = right_handle, .report = "\x1b]7501;state=clear\x07", .glyph = "" },
    };
    for (cases) |case| {
        c.ghostty_terminal_vt_write(@ptrCast(case.handle.terminal()), case.report.ptr, case.report.len);
        try server.render(Server.RenderOptions.fromConfig(&config, false));
        const target = &server.presentation.desired;
        const activity_x = config_mod.Config.default_sidebar_width - 3;
        try std.testing.expectEqualStrings(case.glyph, target.grapheme(target.cell(activity_x, 1).*, 1));
    }
    try std.testing.expectEqual(main, server.session.active_window);
    try std.testing.expectEqual(right, window.focused_pane.?);
}

test "sidebar auto-hides when an inactive window cannot fit and returns on resize" {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 114, .rows = 24 });
    defer server.deinit();
    const first = try server.session.createWindow("main");
    const nested = try server.session.createWindow("nested");
    const window = &server.session.windows[nested].?;
    for (0..5) |_| {
        window.focused_pane = 0;
        _ = try window.splitFocused(.horizontal);
    }
    try server.session.selectWindow(first);
    try server.relayout();
    try server.setSidebar(34);
    try std.testing.expectEqual(@as(u16, 80), server.paneBounds().width);

    try std.testing.expect(try server.resize(.{ .columns = 80, .rows = 24 }));
    try std.testing.expectEqual(@as(?u16, 34), server.ui.sidebar_width);
    try std.testing.expectEqual(@as(u16, 80), server.paneBounds().width);
    try std.testing.expectEqual(@as(u16, 0), server.session.active().panes.get(0).?.rect.x);

    try std.testing.expect(try server.resize(.{ .columns = 114, .rows = 24 }));
    try std.testing.expectEqual(@as(u16, 80), server.paneBounds().width);
    try std.testing.expectEqual(@as(u16, 34), server.session.active().panes.get(0).?.rect.x);
    try std.testing.expectEqual(@as(usize, 114), server.presentation.desired.width);
}

test "failed attach preparation leaves the server detached at its retained size" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var server = try Server.initDetached(failing.allocator(), .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    const original_cells = server.presentation.desired.cells.ptr;
    // Allow the acceptance envelope and its queue storage, then fail the
    // first geometry allocation.
    var pair = try test_socket.Pair.open();
    defer pair.client.deinit();
    failing.fail_index = failing.alloc_index + 2;

    try std.testing.expectError(error.OutOfMemory, server.attachSocket(pair.incoming, .{ .columns = 120, .rows = 40 }));
    try std.testing.expectEqual(@as(usize, 0), server.presentation.output.pending());
    try std.testing.expect(!server.attached());
    try std.testing.expectEqual(Size{ .columns = 80, .rows = 24 }, server.size);
    try std.testing.expectEqual(original_cells, server.presentation.desired.cells.ptr);
}

test "failed split commit preserves live tree focus and pane identities" {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    _ = try server.session.createWindow("work");
    const tree = &server.session.active().tree;
    const before = try std.testing.allocator.dupe(layout.Node, tree.nodes.items);
    defer std.testing.allocator.free(before);
    const next = tree.next_pane_id;
    const focus = server.session.active().focused_pane;
    try std.testing.expectError(error.JournalAppendFailed, server.session.journal.enableDurability("/nonexistent/yam/events.log"));
    try std.testing.expectError(error.JournalNeedsRecovery, testSplit(&server, "/bin/sh", .vertical, null));
    try std.testing.expectEqualDeep(before, tree.nodes.items);
    try std.testing.expectEqual(next, tree.next_pane_id);
    try std.testing.expectEqual(focus, server.session.active().focused_pane);
    try std.testing.expectEqual(@as(usize, 1), server.session.active().paneCount());
}

test "failed direct split restores zoom, geometry, and identity without publishing the reply" {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    server.setSessionId(try transport.SessionId.generate());
    const window_id = try server.session.createWindow("work");
    const window = &server.session.windows[window_id].?;
    const second = try window.splitFocused(.horizontal);
    const handle = try pane_mod.Handle.spawnInSession("/bin/sh", null, null, 1, 1, server.sessionId());
    try window.attachHandle(second, handle);
    window.zoomed = true;
    try server.relayout();
    const old_rect = window.panes.get(second).?.rect;
    const old_size = try terminalSize(handle.fd());
    const next = window.tree.next_pane_id;
    const before = server.session.journal.events.items.len;

    var control: PendingControl = .{ .connection = undefined };
    defer control.response.deinit(server.allocator);
    try std.testing.expectError(error.JournalAppendFailed, server.session.journal.enableDurability("/nonexistent/yam/events.log"));
    const argv = [_:null]?[*:0]const u8{"/bin/true"};
    try std.testing.expectError(error.JournalNeedsRecovery, server.splitPaneWithLaunch(window_id, second, .vertical, .{ .direct = .{ .argv = &argv, .control = &control } }, null));
    try std.testing.expectEqual(@as(usize, 2), window.paneCount());
    try std.testing.expectEqual(next, window.tree.next_pane_id);
    try std.testing.expectEqual(second, window.focused_pane.?);
    try std.testing.expect(window.zoomed);
    try std.testing.expectEqualDeep(old_rect, window.panes.get(second).?.rect);
    try std.testing.expectEqualDeep(old_size, try terminalSize(handle.fd()));
    try std.testing.expectEqual(before, server.session.journal.events.items.len);
    try std.testing.expect(!control.text_response and control.response.items.len == 0);
}

test "a direct split unzooms its window without taking focus" {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    server.setSessionId(try transport.SessionId.generate());
    const window_id = try server.session.createWindow("work");
    const window = &server.session.windows[window_id].?;
    const focus = try window.splitFocused(.horizontal);
    window.zoomed = true;
    var control: PendingControl = .{ .connection = undefined };
    defer control.response.deinit(server.allocator);
    const argv = [_:null]?[*:0]const u8{"/bin/true"};
    const id = try server.splitPaneWithLaunch(window_id, 0, .vertical, .{ .direct = .{ .argv = &argv, .control = &control } }, null);
    try std.testing.expectEqual(focus, window.focused_pane.?);
    try std.testing.expect(!window.zoomed);
    try std.testing.expect(window.visibleRect(id, window.panes.get(id).?.rect) != null);
    const events = server.session.journal.events.items;
    try std.testing.expectEqual(journal.Kind.pane_split, events[events.len - 2].kind);
    try std.testing.expectEqual(focus, events[events.len - 1].target.pane.?);
}

test "runtime window creation failure does not publish compensating lifecycle events" {
    var session = try session_mod.Session.init(std.testing.allocator);
    defer session.deinit();
    const paths = try @import("durability.zig").Paths.init(try transport.SessionId.generate());
    defer @import("durability.zig").removeSession(paths.eventsPath().ptr);
    try session.journal.enableDurability(paths.eventsPath());
    @import("durability.zig").injectTestFailure(.partial_append);
    defer @import("durability.zig").injectTestFailure(.none);
    try std.testing.expectError(error.JournalAppendFailed, createWindow(&session, "/bin/sh", null, .{ .columns = 80, .rows = 24 }, "work", null));
    try std.testing.expectEqual(@as(usize, 0), session.openCount());
    try std.testing.expectEqual(@as(usize, 1), session.journal.events.items.len);
    try std.testing.expectEqual(journal.Kind.session_created, session.journal.events.items[0].kind);
    const recovered = try @import("durability.zig").recoverEventSequence(paths.eventsPath().ptr);
    try std.testing.expectEqual(@as(u64, 1), recovered.sequence);
}

test "an uncertain journal append fences interactive input, paste, and send-keys" {
    const durability = @import("durability.zig");
    var server = try testInputServer("/bin/sh");
    defer server.deinit();
    const paths = try durability.Paths.init(try transport.SessionId.generate());
    defer durability.removeSession(paths.eventsPath().ptr);
    try server.session.journal.enableDurability(paths.eventsPath());
    const sequence = server.session.journal.next_sequence;
    durability.injectTestFailure(.partial_append);
    defer durability.injectTestFailure(.none);
    const id = server.session.active_window;
    try std.testing.expectError(error.JournalAppendFailed, server.session.renameWindow(id, "uncertain"));
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = "/bin/sh", .command = null };
    var effects: Server.InputEffects = .{};
    try std.testing.expectError(error.JournalNeedsRecovery, server.handleInput(&context, "key", &effects));
    try std.testing.expectError(error.JournalNeedsRecovery, server.pasteFocused("paste", 0, &effects));
    try std.testing.expectError(error.JournalNeedsRecovery, testControl(&server, .pane_send_keys, id, 0, "send"));
    try std.testing.expect(!server.session.active().panes.get(0).?.inputPending());
    try std.testing.expectEqual(sequence, server.session.journal.next_sequence);
}

test "failed rename commit preserves the prior window name" {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    _ = try server.session.createWindow("before");
    try std.testing.expectError(error.JournalAppendFailed, server.session.journal.enableDurability("/nonexistent/yam/events.log"));
    try std.testing.expectError(error.JournalNeedsRecovery, server.session.renameWindow(server.session.active_window, "after"));
    try std.testing.expectEqualStrings("before", server.session.active().nameSlice());
}

test "failed attach journal write rolls back geometry and closes the candidate" {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    const id = try createWindow(&server.session, "/bin/sh", null, server.size, "main", null);
    try server.session.selectWindow(id);
    try server.relayout();
    const pane = server.session.active().panes.getPtr(0).?;
    const original_rect = pane.rect;
    const original_pty_size = try terminalSize(pane.handle.?.fd());
    const original_size = server.size;
    const original_cells = server.presentation.desired.cells.ptr;
    const original_sequence = server.session.journal.next_sequence;

    const durability = @import("durability.zig");
    const paths = try durability.Paths.init(try transport.SessionId.generate());
    defer durability.removeSession(paths.eventsPath().ptr);
    try server.session.journal.enableDurability(paths.eventsPath());
    var pair = try test_socket.Pair.open();
    defer pair.client.deinit();
    try test_socket.sendAttach(&pair.client, .{ .columns = 120, .rows = 40 });
    try server.beginHandshake(pair.incoming);
    durability.injectTestFailure(.partial_append);
    defer durability.injectTestFailure(.none);
    try std.testing.expectError(error.JournalAppendFailed, server.advanceHandshake());
    try std.testing.expect(!server.attached());
    try std.testing.expect(server.pending_attachment == null);
    try std.testing.expectEqual(original_size, server.size);
    try std.testing.expectEqual(original_cells, server.presentation.desired.cells.ptr);
    try std.testing.expectEqual(original_rect, pane.rect);
    try std.testing.expectEqual(original_pty_size, try terminalSize(pane.handle.?.fd()));
    try std.testing.expectEqual(original_sequence, server.session.journal.next_sequence);
    try std.testing.expectEqual(original_sequence - 1, (try durability.recoverEventSequence(paths.eventsPath().ptr)).sequence);
    try std.testing.expectEqual(@as(usize, 0), server.presentation.output.pending());
    var unused: [1]u8 = undefined;
    try std.testing.expectEqual(transport.Connection.Read.eof, try pair.client.read(&unused));
}

test "failed resize journal write rolls back prepared geometry" {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    var peer = try test_socket.attach(&server, server.size);
    defer peer.deinit();
    const original_cells = server.presentation.desired.cells.ptr;
    try std.testing.expectError(error.JournalAppendFailed, server.session.journal.enableDurability("/dev/null/events.log"));

    try std.testing.expectError(error.JournalNeedsRecovery, server.resize(.{ .columns = 120, .rows = 40 }));
    try std.testing.expect(server.attached());
    try std.testing.expectEqual(Size{ .columns = 80, .rows = 24 }, server.size);
    try std.testing.expectEqual(original_cells, server.presentation.desired.cells.ptr);
}

test "failed resize preparation retains attachment and geometry" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var server = try Server.initDetached(failing.allocator(), .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    var peer = try test_socket.attach(&server, server.size);
    defer peer.deinit();
    const original_cells = server.presentation.desired.cells.ptr;
    failing.fail_index = failing.alloc_index;

    try std.testing.expectError(error.OutOfMemory, server.resize(.{ .columns = 120, .rows = 40 }));
    try std.testing.expect(server.attached());
    try std.testing.expectEqual(Size{ .columns = 80, .rows = 24 }, server.size);
    try std.testing.expectEqual(original_cells, server.presentation.desired.cells.ptr);
}

test "detached server accepts its first client" {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();

    try std.testing.expect(!server.attached());
    var peer = try test_socket.attach(&server, .{ .columns = 120, .rows = 40 });
    defer peer.deinit();
    try std.testing.expect(server.attached());
    try std.testing.expect(server.presentation.full_redraw_pending);
    try std.testing.expectEqual(journal.Kind.resized, server.session.journal.events.items[1].kind);
    try std.testing.expectEqual(journal.Kind.client_attached, server.session.journal.events.items[2].kind);
    try std.testing.expectEqual(@as(u8, 2), server.session.journal.events.items[1].batch_count);
    try std.testing.expectEqual(@as(u8, 1), server.session.journal.events.items[2].batch_index);
}

test "same-size attach retains presentation storage and requests redraw" {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    const desired_cells = server.presentation.desired.cells.ptr;
    var peer = try test_socket.attach(&server, .{ .columns = 80, .rows = 24 });
    defer peer.deinit();

    try std.testing.expectEqual(desired_cells, server.presentation.desired.cells.ptr);
    try std.testing.expect(server.presentation.full_redraw_pending);
}

test "server accepts only one pending socket handshake" {
    var endpoint = try test_socket.Path.create();
    defer endpoint.deinit();
    const path = &endpoint.socket;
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

test "server rejects an excess same-user client without disturbing its attachment" {
    var endpoint = try test_socket.Path.create();
    defer endpoint.deinit();
    const path = &endpoint.socket;
    var listener = try transport.Listener.create(path);
    defer listener.deinit();
    var first = try transport.Connection.connect(path);
    defer first.deinit();
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    for (0..100) |_| if (try server.acceptPending(&listener)) break;
    try std.testing.expect(server.pending_attachment != null);

    var second = try transport.Connection.connect(path);
    defer second.deinit();
    _ = try server.acceptPending(&listener);
    var received: std.ArrayListUnmanaged(u8) = .empty;
    defer received.deinit(std.testing.allocator);
    var rejection: ?protocol.Decoded = null;
    for (0..100) |_| {
        _ = second.readInto(&received, std.testing.allocator) catch break;
        rejection = try protocol.decode(&received);
        if (rejection != null) break;
    }
    try std.testing.expectEqual(protocol.Tag.rejected, (rejection orelse return error.TestExpectedRejection).tag);
    try std.testing.expect(server.pending_attachment != null);

    // The poll loop pauses listener acceptance while a handshake is active so
    // concurrent peers wait in the kernel listen backlog rather than racing.
    const poll_set = try server.buildPollSet(&listener);
    try std.testing.expect(poll_set.listener == null);
    try std.testing.expect(poll_set.pending != null);
}

test "server expires an incomplete pending handshake" {
    var endpoint = try test_socket.Path.create();
    defer endpoint.deinit();
    const path = &endpoint.socket;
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
    var endpoint = try test_socket.Path.create();
    defer endpoint.deinit();
    const path = &endpoint.socket;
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
    try std.testing.expectEqual(@as(usize, 2), try client.write(bytes.items[0..2]));
    try std.testing.expect(!try server.advanceHandshake());
    try protocol.encodeBytes(.input, "coalesced", &bytes, std.testing.allocator);
    try std.testing.expectEqual(bytes.items.len - 2, try client.write(bytes.items[2..]));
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
    try std.testing.expect(server.activeFrameReady());
    const input = (try server.advanceSocket()).?;
    try std.testing.expectEqualStrings("coalesced", input);
    server.consumeSocketInput(input);
}

test "server dispatches framed socket resize and detach" {
    var endpoint = try test_socket.Path.create();
    defer endpoint.deinit();
    const path = &endpoint.socket;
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
    // Both grid and pixel-only resizes must work with a full output queue.
    try server.presentation.output.bytes.resize(std.testing.allocator, output_queue.max_pending_bytes);
    for ([_]Size{
        .{ .columns = 100, .rows = 30 },
        .{ .columns = 100, .rows = 30, .cell_width = 9, .cell_height = 18 },
    }) |size| {
        bytes.clearRetainingCapacity();
        try protocol.encodeFixed(protocol.Resize, .resize, protocol.Resize.fromSize(size), &bytes, std.testing.allocator);
        _ = try client.write(bytes.items);
        for (0..100) |_| {
            _ = try server.advanceSocket();
            if (std.meta.eql(server.size, size)) break;
        }
        try std.testing.expectEqual(size, server.size);
        try std.testing.expectEqual(output_queue.max_pending_bytes, server.presentation.output.pending());
    }
    bytes.clearRetainingCapacity();
    try protocol.encodeBytes(.detach, "", &bytes, std.testing.allocator);
    _ = try client.write(bytes.items);
    for (0..100) |_| {
        _ = try server.advanceSocket();
        if (!server.attached()) break;
    }
    try std.testing.expect(!server.attached());
}

test "buffered socket work is immediate and survives EOF after a maximum frame" {
    const allocator = std.testing.allocator;
    var endpoint = try test_socket.Path.create();
    defer endpoint.deinit();
    const path = &endpoint.socket;
    var listener = try transport.Listener.create(path);
    defer listener.deinit();
    var client: ?transport.Connection = try transport.Connection.connect(path);
    defer if (client) |*value| value.deinit();
    var server = try Server.initDetached(allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    try server.attachSocket(listener.accept() orelse return error.TestExpectedConnection, server.size);

    const payload = &@as([protocol.max_payload_bytes]u8, @splat('x'));
    try protocol.encodeBytes(.input, payload, &server.active_received, allocator);
    server.active_received.items.len -= 1;
    server.presentation.frame_dirty = false;
    try std.testing.expect(!server.activeFrameReady());
    try std.testing.expect(server.pollTimeout() > 0);

    var tail: std.ArrayListUnmanaged(u8) = .empty;
    defer tail.deinit(allocator);
    try tail.append(allocator, 'x');
    try protocol.encodeBytes(.input, "second", &tail, allocator);
    try protocol.encodeBytes(.input, "third", &tail, allocator);
    try std.testing.expectEqual(tail.items.len, try client.?.write(tail.items));
    client.?.deinit();
    client = null;

    const first = (try server.advanceSocket()).?;
    try std.testing.expectEqualSlices(u8, payload, first);
    server.consumeSocketInput(first);
    try std.testing.expectEqual(@as(c_int, 0), server.pollTimeout());
    const second = (try server.advanceSocket()).?;
    try std.testing.expectEqualStrings("second", second);
    server.consumeSocketInput(second);
    const third = (try server.advanceSocket()).?;
    try std.testing.expectEqualStrings("third", third);
    server.consumeSocketInput(third);
    try std.testing.expect((try server.advanceSocket()) == null);
    try std.testing.expect(!server.attached());
}

test "active socket EOF detaches without deleting session state" {
    var endpoint = try test_socket.Path.create();
    defer endpoint.deinit();
    const path = &endpoint.socket;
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
    try std.testing.expect(!server.attached());
    try std.testing.expectEqual(@as(usize, 1), server.session.openCount());
}

test "server dispatches a framed delete request" {
    var endpoint = try test_socket.Path.create();
    defer endpoint.deinit();
    const path = &endpoint.socket;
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
    var endpoint = try test_socket.Path.create();
    defer endpoint.deinit();
    const path = &endpoint.socket;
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
    try std.testing.expect(server.socket_client.?.fd() >= 0);
    try std.testing.expect(server.socket_client.?.fd() != client.fd());
    try server.detach();
    try std.testing.expect(server.socket_client == null);
}

test "server retains session state while replacing its sole attachment" {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    _ = try server.session.createWindow("main");
    var former = try test_socket.attach(&server, .{ .columns = 90, .rows = 30 });
    defer former.deinit();
    server.presentation.output.clear();
    try server.queueProtocol(.output, "stale");
    try server.presentation.render_bytes.appendSlice(server.allocator, "old frame");
    const retained_size = server.size;
    const original_fd = server.socket_client.?.fd();
    var challenger = try test_socket.Pair.open();
    defer challenger.client.deinit();
    try test_socket.sendAttach(&challenger.client, .{ .columns = 120, .rows = 40 });
    try server.beginHandshake(challenger.incoming);
    try std.testing.expectError(error.SessionAlreadyAttached, server.advanceHandshake());
    try std.testing.expectEqual(retained_size, server.size);
    try std.testing.expectEqual(original_fd, server.socket_client.?.fd());
    const queued = (try protocol.decode(&server.presentation.output.bytes)).?;
    try std.testing.expectEqualStrings("stale", queued.payload);

    try server.detach();
    try std.testing.expect(!server.attached());
    try std.testing.expectEqual(retained_size, server.size);
    try std.testing.expectEqual(@as(usize, 0), server.presentation.output.pending());
    try std.testing.expect(!server.presentation.transactionPending());
    var peer = try test_socket.attach(&server, .{ .columns = 120, .rows = 40 });
    defer peer.deinit();
    try std.testing.expectEqual(@as(usize, 1), server.session.openCount());
    try std.testing.expect(server.presentation.full_redraw_pending);
    const first = (try protocol.decode(&server.presentation.output.bytes)).?;
    try std.testing.expectEqual(protocol.Tag.accepted, first.tag);
    try std.testing.expectEqual(@as(usize, protocol.Header.bytes_len), server.presentation.output.pending());
    try std.testing.expectEqual(@as(u16, 120), server.size.columns);
    try std.testing.expectEqual(@as(u16, 40), server.size.rows);
}

test "diagnostics count tolerated failures and retain the latest error" {
    var diagnostics = Diagnostics{};
    try std.testing.expect(!diagnostics.any());
    diagnostics.handshake.record(error.First);
    diagnostics.handshake.record(error.Second);
    try std.testing.expect(diagnostics.any());
    try std.testing.expectEqual(@as(u32, 2), diagnostics.handshake.count);
    try std.testing.expectEqual(error.Second, diagnostics.handshake.last_error.?);
    try std.testing.expectEqual(@as(u32, 0), diagnostics.pane_input.count);
}

/// Input-dispatch tests drive `handleInput` directly with a real shell pane.
/// No poll loop runs, so the peer can close after the attach handshake.
fn testInputServer(shell: [*:0]const u8) !Server {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    errdefer server.deinit();
    var peer = try test_socket.attach(&server, server.size);
    defer peer.deinit();
    const window_id = try createWindow(&server.session, shell, null, server.size, "main", null);
    try server.session.selectWindow(window_id);
    try server.relayout();
    return server;
}

fn testSplit(server: *Server, shell: [*:0]const u8, direction: layout.SplitDirection, cwd: ?[*:0]const u8) !void {
    _ = try server.executeIntent(.{ .split = .{ .target = server.focusedTarget().?, .direction = direction, .shell = .{ .path = shell, .command = null }, .cwd = cwd } });
}

fn testControl(server: *Server, operation: protocol.Control.Operation, window: u16, pane: u32, payload: []const u8) !void {
    _ = try testControlReply(server, operation, window, pane, payload, null);
}

fn testControlReply(server: *Server, operation: protocol.Control.Operation, window: u16, pane: u32, payload: []const u8, retry: ?@import("request_receipt.zig").Request) !protocol.ControlResult {
    server.launch_shell = "/bin/sh";
    var control: PendingControl = .{ .connection = undefined };
    defer control.output.deinit(server.allocator);
    try server.handleControl(&control, .{
        .version_ = protocol.Control.version,
        .operation = @backingInt(operation),
        .direction = 0,
        .window_id = window,
        .pane_id = pane,
    }, payload, retry);
    const message = (try protocol.decode(&control.output.bytes)) orelse return error.TestExpectedControlReply;
    try std.testing.expectEqual(protocol.Tag.control_result, message.tag);
    try std.testing.expectEqual(@sizeOf(protocol.ControlResult), message.payload.len);
    return std.mem.bytesAsValue(protocol.ControlResult, message.payload[0..@sizeOf(protocol.ControlResult)]).*;
}

fn testStartCopy(server: *Server) !pane_mod.Handle {
    const window = server.session.active();
    const handle = window.panes.get(window.focused_pane.?).?.handle.?;
    const text = "search term";
    c.ghostty_terminal_vt_write(@ptrCast(handle.terminal()), text.ptr, text.len);
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = "/bin/sh", .command = null };
    var effects: Server.InputEffects = .{};
    try server.handleInput(&context, &[_]u8{ config.prefix, '[' } ++ "/term\rVg", &effects);
    try std.testing.expectEqual(handle.live_ref, server.ui.mode.copy.owner);
    try std.testing.expect(server.ui.mode.copy.anchor != null and server.ui.mode.copy.search != null);
    try std.testing.expect(handle.hasSelection());
    return handle;
}

fn expectCopyCleared(ui: *const UiState) !void {
    try std.testing.expect(ui.mode == .normal);
}

test "committed control focus clears copy mode but targeted send does not" {
    var server = try testInputServer("/bin/sh");
    defer server.deinit();
    const first = server.session.active_window;
    const second = try createWindow(&server.session, "/bin/sh", null, server.size, "other", null);
    try server.session.selectWindow(first);
    const handle = try testStartCopy(&server);
    // Relayout would rewrite the retained viewport for the background window.
    server.session.windows[second].?.viewport.width = 0;
    server.presentation.frame_dirty = false;
    server.presentation.full_redraw_pending = false;

    try testControl(&server, .pane_send_keys, second, 0, "x");
    try std.testing.expectEqual(@as(u16, 0), server.session.windows[second].?.viewport.width);
    try std.testing.expect(!server.presentation.frame_dirty and !server.presentation.full_redraw_pending);
    try std.testing.expectEqual(handle.live_ref, server.ui.mode.copy.owner);
    try std.testing.expect(server.ui.mode.copy.anchor != null and server.ui.mode.copy.search != null);

    try testControl(&server, .pane_focus, second, 0, "");
    try expectCopyCleared(&server.ui);
    try std.testing.expect(!handle.hasSelection());
    try testControl(&server, .pane_focus, first, 0, "");
    try expectCopyCleared(&server.ui);
}

test "background pane intents use explicit targets and retry without reselection" {
    const no_pane = std.math.maxInt(layout.PaneId);
    var server = try testInputServer("/bin/sh");
    defer server.deinit();
    const main = server.session.active_window;
    const background = try createWindow(&server.session, "/bin/sh", null, server.size, "other", null);
    try server.session.selectWindow(main);
    const window = &server.session.windows[background].?;
    const start = server.session.journal.events.items.len;

    try testControl(&server, .split, background, no_pane, "");
    try std.testing.expectEqual(@as(?layout.PaneId, 1), window.focused_pane);
    const width = window.panes.get(0).?.rect.width;
    const grow_right = &.{ @backingInt(protocol.Control.ResizeDirection.right), 3, 0 };
    const resize_retry = @import("request_receipt.zig").Request{ .id = @splat(1), .base_sequence = server.session.journal.next_sequence };
    const resize = try testControlReply(&server, .pane_resize, background, 0, grow_right, resize_retry);
    try std.testing.expectEqual(background, resize.window_id);
    try std.testing.expectEqual(@as(layout.PaneId, 0), resize.pane_id);
    try std.testing.expect(window.panes.get(0).?.rect.width > width);
    try testControl(&server, .pane_send_keys, background, 0, "echo test\n");
    try testControl(&server, .window_rename, background, no_pane, "renamed");
    try std.testing.expectEqualStrings("renamed", window.nameSlice());
    try std.testing.expectEqualStrings("main", server.session.active().nameSlice());
    try std.testing.expectEqual(@as(?layout.PaneId, 1), window.focused_pane);

    const close_retry = @import("request_receipt.zig").Request{ .id = @splat(2), .base_sequence = server.session.journal.next_sequence };
    server.session.journal.limit_reached = true;
    try std.testing.expectError(error.JournalLimitReached, testControlReply(&server, .pane_close, background, no_pane, "", close_retry));
    try std.testing.expectEqual(@as(?layout.PaneId, 1), window.focused_pane);
    try std.testing.expectEqual(main, server.session.active_window);
    try std.testing.expectEqual(close_retry.base_sequence, server.session.journal.next_sequence);
    try std.testing.expectEqual(null, server.session.journal.pending_receipt);
    server.session.journal.limit_reached = false;

    try testControl(&server, .split, background, 0, "");
    try std.testing.expectEqual(@as(?layout.PaneId, 2), window.focused_pane);
    const legacy_close = try testControlReply(&server, .pane_close, background, 0, "", null);
    try std.testing.expectEqual(main, legacy_close.window_id);
    try std.testing.expectEqual(@as(layout.PaneId, 0), legacy_close.pane_id);
    try testControl(&server, .pane_close, background, 1, "");
    const closed = try testControlReply(&server, .pane_close, background, no_pane, "", close_retry);
    try std.testing.expectEqual(background, closed.window_id);
    try std.testing.expectEqual(no_pane, closed.pane_id);
    try std.testing.expectEqual(null, server.session.windows[background]);
    try std.testing.expectEqual(main, server.session.active_window);

    const events = server.session.journal.events.items[start..];
    const kinds = [_]journal.Kind{ .pane_split, .pane_resized, .window_renamed, .pane_split, .pane_closed, .pane_closed, .pane_closed, .window_closed };
    try std.testing.expectEqual(kinds.len, events.len);
    for (events, kinds) |event, kind| {
        try std.testing.expectEqual(kind, event.kind);
        try std.testing.expectEqual(@as(?session_mod.WindowId, background), event.target.window);
    }
    try std.testing.expectEqual(@as(?layout.PaneId, 0), events[1].target.pane);
    try std.testing.expectEqual(@as(?layout.PaneId, 0), events[3].split_source);
    const sequence = server.session.journal.next_sequence;
    try std.testing.expectEqualDeep(closed, try testControlReply(&server, .pane_close, background, no_pane, "", close_retry));
    try std.testing.expectEqualDeep(resize, try testControlReply(&server, .pane_resize, background, 0, grow_right, resize_retry));
    try std.testing.expectEqual(sequence, server.session.journal.next_sequence);
}

test "shell splits that cannot fit leave the layout and journal unchanged" {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 2 });
    defer server.deinit();
    const id = try server.session.createWindow("main");
    try server.relayout();
    const window = server.session.active();
    const sequence = server.session.journal.next_sequence;
    const next_pane = window.tree.next_pane_id;
    const config: config_mod.Config = .{};
    const context = Server.InputContext{ .config = &config, .shell = "/bin/sh", .command = null };
    var effects: Server.InputEffects = .{};
    try server.handleInput(&context, &.{ config.prefix, config.binding(.split_vertical).keys[0] }, &effects);
    try std.testing.expect(!effects.layout_changed);
    try std.testing.expect(effects.redraw and server.ui.notification_len != 0);

    server.launch_shell = "/bin/sh";
    var control: PendingControl = .{ .connection = undefined };
    defer control.output.deinit(server.allocator);
    const request: protocol.Control = .{
        .version_ = protocol.Control.version,
        .operation = @backingInt(protocol.Control.Operation.split),
        .direction = @backingInt(protocol.Control.Direction.vertical),
        .window_id = id,
        .pane_id = 0,
    };
    const retry = @import("request_receipt.zig").Request{ .id = @splat(1), .base_sequence = sequence };
    try std.testing.expectError(error.InvalidResize, server.handleControl(&control, request, "", retry));
    try std.testing.expectEqual(sequence, server.session.journal.next_sequence);
    try std.testing.expectEqual(null, server.session.journal.pending_receipt);
    try std.testing.expectEqual(@as(usize, 0), server.session.journal.requests.count);
    try std.testing.expectEqual(@as(usize, 1), window.paneCount());
    try std.testing.expectEqual(@as(?layout.PaneId, 0), window.focused_pane);
    try std.testing.expectEqual(next_pane, window.tree.next_pane_id);
    try server.relayout();

    // The same request can succeed once the terminal grows.
    try server.transitionGeometry(.{ .columns = 80, .rows = 24 }, .resize);
    try server.handleControl(&control, request, "", retry);
    try std.testing.expectEqual(@as(usize, 2), window.paneCount());
}

test "interactive focus and repeat resize commit the resolved pane" {
    var server = try testInputServer("/bin/sh");
    defer server.deinit();
    try testSplit(&server, "/bin/sh", .horizontal, null);
    try server.relayout();
    const window = server.session.active();
    const config: config_mod.Config = .{};
    const context = Server.InputContext{ .config = &config, .shell = "/bin/sh", .command = null };
    const focus_left = config.binding(.focus_left).keys[0];
    const resize_right = config.binding(.resize_right).keys[0];
    var effects: Server.InputEffects = .{};
    const start = server.session.journal.events.items.len;
    try server.handleInput(&context, &.{ config.prefix, focus_left, config.prefix, resize_right, resize_right }, &effects);
    try std.testing.expect(effects.layout_changed);
    try std.testing.expectEqual(@as(?layout.PaneId, 0), window.focused_pane);
    const events = server.session.journal.events.items[start..];
    const kinds = [_]journal.Kind{ .pane_focused, .pane_resized, .pane_resized };
    try std.testing.expectEqual(kinds.len, events.len);
    for (events, kinds) |event, kind| {
        try std.testing.expectEqual(kind, event.kind);
        try std.testing.expectEqual(@as(?layout.PaneId, 0), event.target.pane);
    }

    // Without a separator on this axis, control rejects the resize while
    // interactive input consumes it and still arms repeat.
    const resize_up = config.binding(.resize_up).keys[0];
    const sequence = server.session.journal.next_sequence;
    try std.testing.expectError(error.InvalidResize, testControl(&server, .pane_resize, server.session.active_window, 0, &.{ @backingInt(protocol.Control.ResizeDirection.up), 1, 0 }));
    effects = .{};
    try server.handleInput(&context, &.{ config.prefix, resize_up, resize_up }, &effects);
    try std.testing.expectEqual(sequence, server.session.journal.next_sequence);
    try std.testing.expect(!effects.layout_changed);
    try std.testing.expect(server.ui.repeat != null);
}

test "control closures release copy state only after successful commit" {
    for ([_]protocol.Control.Operation{ .pane_close, .window_close, .session_delete }) |operation| {
        var server = try testInputServer("/bin/sh");
        defer server.deinit();
        const id = server.session.active_window;
        const window = server.session.active();
        _ = try window.splitFocused(.horizontal);
        window.focused_pane = 0;
        try server.relayout();
        const handle = try testStartCopy(&server);
        if (operation != .session_delete) {
            server.session.journal.limit_reached = true;
            try std.testing.expectError(error.JournalLimitReached, testControl(&server, operation, id, 0, ""));
            try std.testing.expectEqual(handle.live_ref, server.ui.mode.copy.owner);
            try std.testing.expect(server.ui.mode.copy.anchor != null and server.ui.mode.copy.search != null);
            server.session.journal.limit_reached = false;
        }
        try testControl(&server, operation, id, 0, "");
        try expectCopyCleared(&server.ui);
    }
}

test "copy state is released at detach and at ordinary or retained process exit" {
    {
        var server = try testInputServer("/bin/sh");
        defer server.deinit();
        const handle = try testStartCopy(&server);
        try server.detach();
        try expectCopyCleared(&server.ui);
        try std.testing.expect(!handle.hasSelection());
    }
    for ([_]enum { close, journal_full, retained }{ .close, .journal_full, .retained }) |exit_path| {
        var server = try testInputServer("/bin/true");
        defer server.deinit();
        const pane = server.session.active().panes.getPtr(0).?;
        if (exit_path == .retained) pane.run = .{};
        _ = try testStartCopy(&server);
        if (exit_path == .journal_full) server.session.journal.limit_reached = true;
        var effects: Server.InputEffects = .{};
        for (0..1_000) |_| {
            try server.reapExitedPanes(monotonicMilliseconds(), &effects);
            if (server.ui.mode != .copy) break;
            _ = c.usleep(1_000);
        }
        try expectCopyCleared(&server.ui);
        try std.testing.expectEqual(@as(usize, if (exit_path == .close) 0 else 1), server.session.openCount());
        if (exit_path != .close) try std.testing.expect(!pane.handle.?.hasSelection());
    }
}

test "ordinary input pressure rejects a whole run and still handles subsequent commands" {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    var peer = try test_socket.attach(&server, server.size);
    defer peer.deinit();
    _ = try server.session.createWindow("main");
    const pane = server.session.active().panes.getPtr(0).?;
    pane.handle = try pane_mod.Handle.spawn("/bin/sh", 80, 24);
    const accepted = &@as([window_mod.Pane.max_input_bytes - 1]u8, @splat('x'));
    try pane.queueInput(accepted);
    const sequence = server.session.journal.next_sequence;
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = "/bin/sh", .command = null };
    var effects: Server.InputEffects = .{};
    try server.handleInput(&context, &.{ 'a', 'b', config.prefix, config.binding(.session_details).keys[0] }, &effects);
    try std.testing.expectEqualStrings(accepted, pane.handle.?.input.pending());
    try std.testing.expectEqual(sequence, server.session.journal.next_sequence);
    try std.testing.expect(server.ui.mode == .details);
    try std.testing.expect(effects.redraw);
    try std.testing.expectEqualStrings("Pane input queue full; input discarded", server.ui.notification_buffer[0..server.ui.notification_len]);

    try server.handleInput(&context, "qz", &effects);
    const pending = pane.handle.?.input.pending();
    if (pending.len != 0) try std.testing.expectEqual(@as(u8, 'z'), pending[pending.len - 1]);
    try std.testing.expectEqual(sequence, server.session.journal.next_sequence);
}

test "interactive input is allowed, but rename is rejected at journal capacity" {
    var server = try testInputServer("/bin/sh");
    defer server.deinit();
    server.session.journal.limit_reached = true;
    const sequence = server.session.journal.next_sequence;
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = "/bin/sh", .command = null };
    var effects: Server.InputEffects = .{};
    const handle = server.session.active().panes.get(0).?.handle.?;
    try server.handleInput(&context, "ordinary-input-at-capacity", &effects);
    try expectPaneOutput(handle, "ordinary-input-at-capacity");
    try std.testing.expect(!effects.redraw);
    try std.testing.expectEqual(null, server.ui.notification_until_ms);
    try testControl(&server, .pane_send_keys, server.session.active_window, 0, "\x15send-keys-at-capacity");
    try expectPaneOutput(handle, "send-keys-at-capacity");

    try server.handleInput(&context, &.{ config.prefix, config.binding(.rename_window).keys[0], 'x', config.binding(.rename_accept).keys[0] }, &effects);
    try std.testing.expect(server.ui.mode == .normal);
    try std.testing.expect(!effects.layout_changed);
    try std.testing.expectEqualStrings("main", server.session.active().nameSlice());
    try std.testing.expect(std.mem.startsWith(u8, server.ui.notification_buffer[0..server.ui.notification_len], "Session history full"));
    try std.testing.expectEqual(sequence, server.session.journal.next_sequence);
}

test "copy mode pauses PTY output, including in-place redraws, until exit" {
    var server = try testInputServer("/bin/sh");
    defer server.deinit();
    var endpoint = try test_socket.Path.create();
    defer endpoint.deinit();
    var listener = try transport.Listener.create(&endpoint.socket);
    defer listener.deinit();
    const config: config_mod.Config = .{};
    const context = Server.InputContext{ .config = &config, .shell = "/bin/sh", .command = null };
    const handle = server.session.active().panes.get(0).?.handle.?;
    const text = "\x1b[H\x1b[2Jtop of view";
    c.ghostty_terminal_vt_write(@ptrCast(handle.terminal()), text.ptr, text.len);

    var effects: Server.InputEffects = .{};
    try server.handleInput(&context, &.{ config.prefix, config.binding(.scroll_mode).keys[0], config.binding(.scroll_history_bottom).keys[0] }, &effects);
    try std.testing.expect(server.ui.mode == .copy);
    _ = try server.buildPollSet(&listener);
    try std.testing.expectEqual(@as(usize, 0), server.poll.panes.items.len);

    // This write replaces visible cells without having to scroll any rows.
    const command = "printf '\\033[H\\033[2J%s%s\\n' yam- redraw\n";
    try std.testing.expectEqual(command.len, try handle.write(command));
    var pty = c.pollfd{ .fd = handle.fd(), .events = c.POLLIN, .revents = 0 };
    try std.testing.expectEqual(@as(c_int, 1), c.poll(&pty, 1, 1_000));
    try std.testing.expect((pty.revents & c.POLLIN) != 0);
    _ = server.poll.wait(0);
    try std.testing.expect(!server.drainPanes(1));
    try std.testing.expectEqual(@as(?u21, 't'), handle.codepoint(0, 0));

    try server.handleInput(&context, &.{config.binding(.scroll_cancel).keys[0]}, &effects);
    try std.testing.expect(server.ui.mode == .normal);
    _ = try server.buildPollSet(&listener);
    try std.testing.expectEqual(@as(usize, 1), server.poll.panes.items.len);
    var capture_buf: [4096]u8 = undefined;
    for (0..100) |_| {
        // The test attachment has closed, so wait for the PTY specifically.
        _ = c.poll(&pty, 1, 10);
        _ = server.poll.wait(0);
        _ = server.drainPanes(2);
        const capture = try handle.captureTail(24, &capture_buf);
        if (std.mem.indexOf(u8, capture.text, "yam-redraw") != null) break;
    } else return error.TestExpectedPaneOutput;
    try std.testing.expectEqual(@as(?u21, 'y'), handle.codepoint(0, 0));
}

test "linewise visual selection moves its endpoint to the line end" {
    const shell = "/bin/sh";
    var server = try testInputServer(shell.ptr);
    defer server.deinit();
    const config = config_mod.Config{};
    var effects = Server.InputEffects{};
    try server.handleInput(&.{ .config = &config, .shell = shell.ptr, .command = null }, &.{ config.prefix, '[' }, &effects);
    server.ui.mode.copy.cursor.x = 17;
    server.ui.mode.copy.cursor.y = 12;

    try server.handleCopyModeByte(&config, 'V', &effects);

    try std.testing.expectEqual(@as(u16, 79), server.ui.mode.copy.cursor.x);
    try std.testing.expectEqual(.line, server.ui.mode.copy.selection);
    try std.testing.expectEqual(pane_mod.Point{ .x = 0, .y = 12 }, server.ui.mode.copy.anchor.?.viewportPoint().?);
}

test "yanking complete lines in either direction exits copy mode" {
    const shell = "/bin/sh";
    var server = try testInputServer(shell.ptr);
    defer server.deinit();
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = shell.ptr, .command = null };
    const window = server.session.active();
    const handle = window.panes.get(window.focused_pane.?).?.handle.?;
    const text = "aaaa\r\nbbbb\r\ncccc";
    c.ghostty_terminal_vt_write(@ptrCast(handle.terminal()), text.ptr, text.len);

    for ([_]u16{ 2, 1 }, [_]u8{ 'k', 'j' }) |row, motion| {
        server.session.paste_history.deinit(server.allocator);
        var effects = Server.InputEffects{};
        try server.handleInput(&context, &.{ config.prefix, '[', 'y' }, &effects);
        try std.testing.expect(server.ui.mode == .copy);
        try std.testing.expectEqualStrings("", server.session.paste_history.latest());
        server.ui.mode.copy.cursor.y = row;

        try server.handleInput(&context, &.{ 'V', motion }, &effects);
        effects.redraw = false;
        try server.handleInput(&context, "y", &effects);
        try std.testing.expectEqualStrings("bbbb\ncccc\n", server.session.paste_history.latest());
        try std.testing.expect(server.ui.mode != .copy);
        try std.testing.expect(!handle.hasSelection());
        try std.testing.expect(effects.redraw);
    }
}

test "paste picker sends the selected entry without reordering or journaling it" {
    const shell = "/bin/sh";
    var server = try testInputServer(shell.ptr);
    defer server.deinit();
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = shell.ptr, .command = null };
    const window = server.session.active();
    const pane = window.panes.getPtr(window.focused_pane.?).?;
    const handle = pane.handle.?;
    const terminal = handle.terminal();
    c.ghostty_terminal_vt_write(@ptrCast(terminal), bracketed_paste.enable.ptr, bracketed_paste.enable.len);
    _ = try server.session.paste_history.push(server.allocator, "older-picker-entry");
    _ = try server.session.paste_history.push(server.allocator, "newest");

    var effects: Server.InputEffects = .{};
    const before = server.session.journal.next_sequence;
    try server.handleInput(&context, &.{ config.prefix, '=', 0x0e, 0x1b }, &effects);
    try std.testing.expect(server.ui.mode == .normal);
    try std.testing.expectEqual(before, server.session.journal.next_sequence);
    try server.handleInput(&context, &.{ config.prefix, '=', 0x0e, '\r' }, &effects);
    try std.testing.expect(server.ui.mode == .normal);
    try expectPaneOutput(handle, "older-picker-entry");
    try std.testing.expectEqual(before, server.session.journal.next_sequence);
    try std.testing.expectEqualStrings("newest", server.session.paste_history.latest());
}

test "layout picker previews without mutation and commits an arrangement that survives replay" {
    const shell = "/bin/sh";
    var server = try testInputServer(shell.ptr);
    defer server.deinit();
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = shell.ptr, .command = null };
    var effects: Server.InputEffects = .{};
    try server.handleInput(&context, &.{ config.prefix, 'v' }, &effects);
    const window = server.session.active();
    const focus = window.focused_pane;
    const original_handle = window.panes.get(focus.?).?.handle.?.fd();
    const before = server.session.journal.events.items.len;
    const previous = window.tree.root.?;

    effects = .{};
    try server.handleInput(&context, &.{ config.prefix, ' ', 0x10 }, &effects);
    var labels: [max_pane_labels]@import("compositor.zig").PaneLabel = undefined;
    const selected = server.ui.mode.picker.layouts;
    const preview = (try presentation_mod.layoutPreview(&server.session, server.size, server.ui.sidebar_width, layout.Preset.all[selected], &labels)).?;
    try std.testing.expectEqual(@as(usize, 2), preview.len);
    try std.testing.expectEqual(preview[0].rect.y, preview[1].rect.y);
    try std.testing.expect(preview[0].rect.x < preview[1].rect.x);
    try std.testing.expect(preview[0].rect.width > preview[1].rect.width);
    try std.testing.expect(!effects.layout_changed);
    try std.testing.expectEqual(layout.SplitDirection.vertical, window.tree.nodes.items[previous].split.direction);
    try std.testing.expectEqual(before, server.session.journal.events.items.len);

    try server.handleInput(&context, "\r", &effects);
    try std.testing.expect(server.ui.mode == .normal);
    try std.testing.expect(effects.layout_changed);
    try std.testing.expectEqual(focus, window.focused_pane);
    try std.testing.expectEqual(original_handle, window.panes.get(focus.?).?.handle.?.fd());
    try std.testing.expectEqual(layout.SplitDirection.horizontal, window.tree.nodes.items[window.tree.root.?].split.direction);
    try std.testing.expectEqual(@as(u16, 618), window.tree.nodes.items[window.tree.root.?].split.first_per_mille);

    const codec = @import("journal_codec.zig");
    var bytes: [codec.max_transaction_bytes]u8 = undefined;
    const events = server.session.journal.events.items;
    const line = try codec.encodeTransaction(events[before..], &bytes);
    const decoded = try codec.decodeTransaction(line);
    var restored = session_mod.Session.initForRestore(std.testing.allocator);
    defer restored.deinit();
    const replay = @import("mux_replay.zig");
    try replay.apply(&restored, events[0..before]);
    try replay.apply(&restored, decoded.events[0..decoded.count]);
    const rebuilt = restored.active();
    try std.testing.expectEqual(focus, rebuilt.focused_pane);
    try std.testing.expectEqual(window.tree.next_pane_id, rebuilt.tree.next_pane_id);
    try std.testing.expectEqualSlices(layout.Node, window.tree.nodes.items, rebuilt.tree.nodes.items);
}

test "oversized paste is rejected without changing the yank buffer or queueing partial input" {
    const shell = "/bin/sh";
    var server = try testInputServer(shell.ptr);
    defer server.deinit();
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = shell.ptr, .command = null };
    const text = try std.testing.allocator.alloc(u8, window_mod.Pane.max_input_bytes + 1);
    defer std.testing.allocator.free(text);
    @memset(text, 'A');
    _ = try server.session.paste_history.push(server.allocator, text);

    var effects = Server.InputEffects{};
    try server.handleInput(&context, &.{ config.prefix, ']' }, &effects);
    try std.testing.expect(effects.redraw);
    try std.testing.expect(server.ui.notification_until_ms != null);
    try std.testing.expectEqualSlices(u8, text, server.session.paste_history.latest());
    const window = server.session.active();
    try std.testing.expect(!window.panes.get(window.focused_pane.?).?.inputPending());
}

test "terminal paste mirrors the pane mode and bypasses yam keybindings" {
    const shell = "/bin/sh";
    var server = try testInputServer(shell.ptr);
    defer server.deinit();
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = shell.ptr, .command = null };
    const options = Server.RenderOptions.fromConfig(&config, false);
    const window = server.session.active();
    const handle = window.panes.get(window.focused_pane.?).?.handle.?;
    const terminal = handle.terminal();
    c.ghostty_terminal_vt_write(@ptrCast(terminal), bracketed_paste.enable.ptr, bracketed_paste.enable.len);
    try server.render(options);
    try std.testing.expect(server.presentation.bracketed_paste_enabled);
    try std.testing.expect(std.mem.indexOf(u8, server.presentation.render_bytes.items, bracketed_paste.enable) != null);
    // Simulate draining the composed transaction before rendering again.
    server.presentation.render_bytes.clearRetainingCapacity();

    server.session.journal.limit_reached = true;
    const before = server.session.journal.next_sequence;
    var effects: Server.InputEffects = .{};
    try server.handleTerminalInput(&context, "\x1b[20", 1, &effects);
    try server.handleTerminalInput(&context, "0~paste-line-1\n\x01cpaste-line-2\x1b[2", 2, &effects);
    try std.testing.expectEqual(handle.live_ref, server.paste_target.?);
    try server.handleTerminalInput(&context, "01~", 3, &effects);
    try expectPaneOutput(handle, "paste-line-2");
    try std.testing.expectEqual(before, server.session.journal.next_sequence);
    try std.testing.expect(!effects.layout_changed);
    try std.testing.expect(!effects.redraw);

    try server.handleTerminalInput(&context, "\x1b[200~line 1\n", 4, &effects);
    c.ghostty_terminal_vt_write(@ptrCast(terminal), bracketed_paste.disable.ptr, bracketed_paste.disable.len);
    try server.render(options);
    try std.testing.expect(!server.presentation.bracketed_paste_enabled);
    try std.testing.expect(std.mem.indexOf(u8, server.presentation.render_bytes.items, bracketed_paste.disable) != null);
    try server.handleTerminalInput(&context, "line 2\n\x1b[201~", 5, &effects);
    try std.testing.expectEqual(before, server.session.journal.next_sequence);
    try std.testing.expect(effects.redraw);
}

test "Kitty probe and keys stay outside paste and use existing mux bindings" {
    var server = try testInputServer("/bin/sh");
    defer server.deinit();
    const handle = server.session.active().panes.get(0).?.handle.?;
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = "/bin/sh", .command = null };
    var effects: Server.InputEffects = .{};

    // Drain the normal attach output. The keyboard probe is a separate
    // transaction and doesn't enable the mode until it receives a reply.
    server.presentation.output.clear();
    server.appearance_probe = .{};
    server.presentation.keyboard = .{ .want_probe = .legacy };
    try server.presentation.queueOutputChunk(server.allocator, &server.appearance_probe, 1);
    const probe = (try protocol.decode(&server.presentation.output.bytes)).?;
    try std.testing.expectEqual(protocol.Tag.output, probe.tag);
    try std.testing.expectEqualStrings(kitty_keyboard.query, probe.payload);
    server.presentation.output.clear();

    c.ghostty_terminal_vt_write(@ptrCast(handle.terminal()), bracketed_paste.enable.ptr, bracketed_paste.enable.len);
    const text = "a\x1b[?0uz";
    const paste = try handle.encodePaste(server.allocator, text);
    defer server.allocator.free(paste);
    const expected_keys = "\t\t\r\r\x1b[105;5u\t\x1b[13;2u\r\x1b[97;5u";
    // Successful input normally drains the FIFO immediately. Capture the
    // actual PTY bytes instead of relying on input still being queued.
    var command_buf: [160]u8 = undefined;
    const command = try std.fmt.bufPrint(&command_buf, "stty raw -echo; printf 'yam-%s\\n' ready; dd bs=1 count={d} 2>/dev/null | od -An -v -tx1 | tr -d ' \\n' | fold -w 40; printf '\\n'\n", .{paste.len + expected_keys.len});
    try std.testing.expectEqual(command.len, try handle.write(command));
    try expectPaneOutput(handle, "yam-ready");
    try server.handleTerminalInput(&context, "\x1b[200~" ++ text ++ "\x1b[201~", 2, &effects);
    try std.testing.expect(server.presentation.keyboard == .awaiting_legacy);

    try server.handleTerminalInput(&context, "\x1b[?", 3, &effects);
    try std.testing.expect(server.presentation.keyboard == .awaiting_legacy);
    try server.handleTerminalInput(&context, "0u", 4, &effects);
    try server.presentation.queueOutputChunk(server.allocator, &server.appearance_probe, 4);
    const push = (try protocol.decode(&server.presentation.output.bytes)).?;
    try std.testing.expectEqual(protocol.Tag.kitty_keyboard, push.tag);
    try std.testing.expectEqualStrings("", push.payload);

    try server.handleTerminalInput(&context, "\x1b[105;5u\t\x1b[13;2u\r", 5, &effects);
    c.ghostty_terminal_vt_write(@ptrCast(handle.terminal()), kitty_keyboard.push.ptr, kitty_keyboard.push.len);
    try server.handleTerminalInput(&context, "\x1b[", 6, &effects);
    try server.handleTerminalInput(&context, "105;5u\t\x1b[13;2u\r", 7, &effects);
    try std.testing.expectEqual(@as(u8, 1), config.prefix);
    try server.handleTerminalInput(&context, "\x1b[97;5u\x1b[97;5u", 8, &effects);
    var hex: [2 * (32 + expected_keys.len)]u8 = undefined;
    const bytes = try std.fmt.bufPrint(&hex, "{x}{x}", .{ paste, expected_keys });
    try expectPaneOutput(handle, bytes[((bytes.len - 1) / 40 * 40)..]);
    var captured: [4096]u8 = undefined;
    const output = try handle.captureTail(24, &captured);
    var at: usize = 0;
    while (at < bytes.len) : (at += 40) {
        try std.testing.expect(std.mem.indexOf(u8, output.text, bytes[at..@min(at + 40, bytes.len)]) != null);
    }
    try server.handleTerminalInput(&context, "\x1b[97;5u?", 9, &effects);
    try std.testing.expect(server.ui.mode != .normal);
    try server.detach();
    try std.testing.expect(server.presentation.keyboard == .off);
}

test "DEC 1004 follows host and pane focus without leaking reports into keys" {
    var server = try testInputServer("/bin/sh");
    defer server.deinit();
    const first = server.session.active_window;
    const second = try createWindow(&server.session, "/bin/sh", null, server.size, "other", null);
    try server.session.selectWindow(first);
    const a = server.session.windows[first].?.panes.get(0).?.handle.?;
    const b = server.session.windows[second].?.panes.get(0).?.handle.?;
    const enable = "\x1b[?1004h";
    c.ghostty_terminal_vt_write(@ptrCast(a.terminal()), enable.ptr, enable.len);
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = "/bin/sh", .command = null };
    var effects: Server.InputEffects = .{};
    try server.handleTerminalInput(&context, "\x1b[", 1, &effects);
    try std.testing.expectEqualStrings("", a.input.pending());
    try server.handleTerminalInput(&context, "I\x1b[I", 2, &effects);
    try std.testing.expectEqualStrings("\x1b[I", a.input.pending());
    try testControl(&server, .pane_focus, second, 0, "");
    try std.testing.expectEqualStrings("\x1b[I\x1b[O", a.input.pending());
    try std.testing.expectEqualStrings("", b.input.pending());
    c.ghostty_terminal_vt_write(@ptrCast(b.terminal()), enable.ptr, enable.len);
    server.reconcileTerminalFocus();
    try std.testing.expectEqualStrings("\x1b[I", b.input.pending());
    try server.handleTerminalInput(&context, "\x1b[O", 3, &effects);
    try testControl(&server, .pane_focus, first, 0, "");
    try std.testing.expectEqualStrings("\x1b[I\x1b[O", b.input.pending());
    try std.testing.expectEqualStrings("\x1b[I\x1b[O", a.input.pending());
    try server.handleTerminalInput(&context, "\x1b[I", 4, &effects);
    try server.detach();
    try std.testing.expectEqualStrings("\x1b[I\x1b[O\x1b[I\x1b[O", a.input.pending());
}

test "DEC 1004 coalesces blocked focus changes and retries loss before gain" {
    var server = try testInputServer("/bin/sh");
    defer server.deinit();
    const first = server.session.active_window;
    const second = try createWindow(&server.session, "/bin/sh", null, server.size, "other", null);
    try server.session.selectWindow(first);
    const a = server.session.windows[first].?.panes.get(0).?.handle.?;
    const b = server.session.windows[second].?.panes.get(0).?.handle.?;
    const enable = "\x1b[?1004h";
    for ([_]pane_mod.Handle{ a, b }) |handle| c.ghostty_terminal_vt_write(@ptrCast(handle.terminal()), enable.ptr, enable.len);
    const padding = &@as([pane_mod.InputQueue.max_bytes]u8, @splat('x'));
    const fill = struct {
        fn run(handle: pane_mod.Handle, bytes: []const u8) !void {
            try handle.input.prepare(bytes.len);
            handle.input.appendPrepared(bytes);
        }
    }.run;

    try fill(a, padding);
    server.outer_focus = .focused;
    server.reconcileTerminalFocus();
    try std.testing.expectEqual(padding.len, a.input.pending().len);
    a.input.discard(); // Simulate POLLOUT draining the FIFO; no new focus event.
    server.reconcileTerminalFocus();
    try std.testing.expectEqualStrings("\x1b[I", a.input.pending());

    try fill(a, padding[3..]);
    try testControl(&server, .pane_focus, second, 0, "");
    try std.testing.expectEqualStrings("", b.input.pending()); // Loss has to queue first.
    try testControl(&server, .pane_focus, first, 0, "");
    a.input.discard();
    server.reconcileTerminalFocus();
    try std.testing.expectEqualStrings("", a.input.pending()); // The blocked round trip is a no-op.
    try std.testing.expectEqualStrings("", b.input.pending());

    try fill(a, padding);
    try fill(b, padding);
    try testControl(&server, .pane_focus, second, 0, "");
    a.input.discard();
    server.reconcileTerminalFocus();
    try std.testing.expectEqualStrings("\x1b[O", a.input.pending());
    try std.testing.expectEqual(padding.len, b.input.pending().len);
    b.input.discard();
    server.reconcileTerminalFocus();
    try std.testing.expectEqualStrings("\x1b[I", b.input.pending());
    try std.testing.expectEqualStrings("\x1b[O", a.input.pending()); // No duplicate loss.

    try fill(b, padding[3..]);
    try server.detach();
    b.input.discard();
    server.reconcileTerminalFocus();
    try std.testing.expectEqualStrings("\x1b[O", b.input.pending());
}

test "DEC 1004 stops retrying loss when the pane opts out or disappears" {
    var server = try testInputServer("/bin/sh");
    defer server.deinit();
    const first = server.session.active_window;
    const second = try createWindow(&server.session, "/bin/sh", null, server.size, "other", null);
    try server.session.selectWindow(first);
    const a = server.session.windows[first].?.panes.get(0).?.handle.?;
    const b = server.session.windows[second].?.panes.get(0).?.handle.?;
    const enable = "\x1b[?1004h";
    const disable = "\x1b[?1004l";
    for ([_]pane_mod.Handle{ a, b }) |handle| c.ghostty_terminal_vt_write(@ptrCast(handle.terminal()), enable.ptr, enable.len);
    const padding = &@as([pane_mod.InputQueue.max_bytes - 3]u8, @splat('x'));
    server.outer_focus = .focused;
    server.reconcileTerminalFocus();
    try a.input.prepare(padding.len);
    a.input.appendPrepared(padding);
    try testControl(&server, .pane_focus, second, 0, "");
    try std.testing.expectEqualStrings("", b.input.pending());
    c.ghostty_terminal_vt_write(@ptrCast(a.terminal()), disable.ptr, disable.len);
    server.reconcileTerminalFocus();
    try std.testing.expectEqualStrings("\x1b[I", b.input.pending());
    a.input.discard();
    server.reconcileTerminalFocus();
    try std.testing.expectEqualStrings("", a.input.pending());

    c.ghostty_terminal_vt_write(@ptrCast(a.terminal()), enable.ptr, enable.len);
    try testControl(&server, .pane_focus, first, 0, "");
    try std.testing.expectEqualStrings("\x1b[I", a.input.pending());
    try std.testing.expectEqualStrings("\x1b[I\x1b[O", b.input.pending());
    try a.input.prepare(padding.len);
    a.input.appendPrepared(padding);
    try testControl(&server, .pane_focus, second, 0, "");
    try server.session.closeWindow(first, null);
    server.reconcileTerminalFocus();
    try std.testing.expectEqualStrings("\x1b[I\x1b[O\x1b[I", b.input.pending());
}

test "native notifications require outer blur and keep a bounded, rate-limited pending slot" {
    const Step = struct {
        fn report(handle: pane_mod.Handle, bytes: []const u8) void {
            c.ghostty_terminal_vt_write(@ptrCast(handle.terminal()), bytes.ptr, bytes.len);
        }
    };
    var server = try testInputServer("/bin/sh");
    defer server.deinit();
    const handle = server.session.active().panes.get(0).?.handle.?;
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = "/bin/sh", .command = null };
    var effects: Server.InputEffects = .{};
    const note = "\x1b]777;notify;Build;Done\x07";
    Step.report(handle, note);
    try std.testing.expect(try server.drainPaneEffects(1, .{}));
    try std.testing.expect(server.presentation.pending_desktop_notification == null);

    try server.handleTerminalInput(&context, "\x1b[O", 2, &effects);
    Step.report(handle, note);
    try std.testing.expect(try server.drainPaneEffects(2, .{}));
    try std.testing.expect(server.presentation.pending_desktop_notification != null);
    try server.handleTerminalInput(&context, "\x1b[I", 3, &effects);
    try std.testing.expect(server.presentation.pending_desktop_notification == null);

    try server.handleTerminalInput(&context, "\x1b[O", 4, &effects);
    Step.report(handle, "\x1b]9;Stale\x07");
    _ = try server.drainPaneEffects(4, .{});
    Step.report(handle, note);
    _ = try server.drainPaneEffects(5, .{});
    server.presentation.output.clear();
    var probe: terminal_appearance.Probe = .{};
    try server.presentation.queueOutputChunk(server.allocator, &probe, 6);
    const output = (try protocol.decode(&server.presentation.output.bytes)).?;
    try std.testing.expectEqualStrings("\x1b]777;notify;Build;Done\x1b\\", output.payload);
    Step.report(handle, note);
    _ = try server.drainPaneEffects(7, .{});
    try std.testing.expect(server.presentation.pending_desktop_notification == null);
    Step.report(handle, note);
    _ = try server.drainPaneEffects(3006, .{});
    try std.testing.expect(server.presentation.pending_desktop_notification != null);
}

test "command completion uses native notifications only while attached with confirmed outer blur" {
    const Step = struct {
        fn complete(handle: pane_mod.Handle, start_ms: u64, duration_ms: u64, end: []const u8) void {
            const start = "\x1b]133;C;cmdline_url=secret%1B%5D%37%37%37%07\x07";
            c.yam_pane_write_output(handle.raw, start.ptr, start.len, start_ms);
            c.yam_pane_write_output(handle.raw, end.ptr, end.len, start_ms + duration_ms);
        }
    };
    var server = try testInputServer("/bin/sh");
    defer server.deinit();
    const active_id = server.session.active_window;
    const window_id = try createWindow(&server.session, "/bin/sh", null, server.size, "background", null);
    try server.session.selectWindow(active_id);
    const handle = server.session.windows[window_id].?.panes.get(0).?.handle.?;
    const failure = "\x1b]133;D;7;err=private\x07\x1b]133;A\x07";
    const unknown = "\x1b]133;D\x07";
    const success = "\x1b]133;D;0\x07";
    const config: config_mod.CommandNotification = .{ .min_duration_ms = 100, .failures_only = true };

    for ([_]struct {
        focus: ?terminal_appearance.Focus,
        settings: config_mod.CommandNotification,
        duration: u64,
        end: []const u8,
    }{
        .{ .focus = null, .settings = config, .duration = 100, .end = failure },
        .{ .focus = .focused, .settings = config, .duration = 100, .end = failure },
        .{ .focus = .unfocused, .settings = .{}, .duration = 100, .end = failure },
        .{ .focus = .unfocused, .settings = config, .duration = 99, .end = failure },
        .{ .focus = .unfocused, .settings = config, .duration = 100, .end = unknown },
        .{ .focus = .unfocused, .settings = config, .duration = 100, .end = success },
    }, 0..) |case, index| {
        const start_ms = @as(u64, index) * 200;
        server.outer_focus = case.focus;
        Step.complete(handle, start_ms, case.duration, case.end);
        try std.testing.expect(!try server.drainPaneEffects(start_ms + case.duration, case.settings));
        try std.testing.expect(server.presentation.pending_desktop_notification == null);
    }

    try server.detach();
    Step.complete(handle, 1200, 100, failure);
    _ = try server.drainPaneEffects(1300, config);
    var peer = try test_socket.attach(&server, server.size);
    defer peer.deinit();
    server.outer_focus = .unfocused;
    _ = try server.drainPaneEffects(1400, config);
    try std.testing.expect(server.presentation.pending_desktop_notification == null);

    Step.complete(handle, 1500, 100, failure);
    _ = try server.drainPaneEffects(1600, config);
    server.presentation.output.clear();
    var probe: terminal_appearance.Probe = .{};
    try server.presentation.queueOutputChunk(server.allocator, &probe, 1600);
    const output = (try protocol.decode(&server.presentation.output.bytes)).?;
    var expected: [96]u8 = undefined;
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "\x1b]777;notify;yam: Command finished;Window ID {d}, pane 0: 100 ms (exit 7)\x1b\\", .{window_id}), output.payload);

    Step.complete(handle, 1600, 100, failure);
    _ = try server.drainPaneEffects(1700, config);
    try std.testing.expect(server.presentation.pending_desktop_notification == null);
    Step.complete(handle, 4500, 100, unknown);
    _ = try server.drainPaneEffects(4600, .{ .min_duration_ms = 100 });
    const note = server.presentation.pending_desktop_notification.?;
    try std.testing.expect(std.mem.endsWith(u8, note.bodySlice(), "100 ms (exit status unknown)"));
}

test "an in-flight terminal paste is canceled on focus change even if focus returns" {
    var server = try testInputServer("/bin/sh");
    defer server.deinit();
    const first = server.session.active_window;
    const second = try createWindow(&server.session, "/bin/sh", null, server.size, "other", null);
    try server.session.selectWindow(first);
    const terminal = server.session.active().panes.get(0).?.handle.?.terminal();
    c.ghostty_terminal_vt_write(@ptrCast(terminal), bracketed_paste.enable.ptr, bracketed_paste.enable.len);
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = "/bin/sh", .command = null };
    var effects: Server.InputEffects = .{};
    try server.handleTerminalInput(&context, "\x1b[200~paste", 1, &effects);
    try std.testing.expectEqual(focusedRef(&server.session), server.paste_target);
    try testControl(&server, .pane_focus, second, 0, "");
    try std.testing.expect(server.paste_target == null);
    try testControl(&server, .pane_focus, first, 0, "");
    const before = server.session.journal.next_sequence;
    try server.handleTerminalInput(&context, "\x01c\x1b[201~", 2, &effects);
    try std.testing.expectEqual(before, server.session.journal.next_sequence);
    try std.testing.expectEqualStrings("Bracketed paste no longer available in this pane", server.ui.notification_buffer[0..server.ui.notification_len]);
    try std.testing.expect(!effects.layout_changed);

    try server.handleTerminalInput(&context, "\x1b[200~next paste", 3, &effects);
    try std.testing.expect(server.paste_target != null);
    try testControl(&server, .window_close, first, 0, "");
    try std.testing.expect(server.paste_target == null);
    try std.testing.expect(server.terminal_input.mode == .paste);
    try server.detach();
    try std.testing.expect(server.terminal_input.mode == .keys);
}

test "a stale paste target cannot route to a new terminal in the same slot" {
    var server = try testInputServer("/bin/sh");
    defer server.deinit();
    const id = server.session.active_window;
    const original = server.session.active().panes.get(0).?.handle.?;
    c.ghostty_terminal_vt_write(@ptrCast(original.terminal()), bracketed_paste.enable.ptr, bracketed_paste.enable.len);
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = "/bin/sh", .command = null };
    var effects: Server.InputEffects = .{};
    try server.handleTerminalInput(&context, "\x1b[200~stale", 1, &effects);
    try std.testing.expectEqual(original.live_ref, server.paste_target.?);
    // Bypass the normal cleanup hook to exercise validation at delivery.
    try server.session.closeWindow(id, null);
    try std.testing.expectEqual(id, try createWindow(&server.session, "/bin/sh", null, server.size, "replacement", null));
    const replacement = server.session.active().panes.get(0).?.handle.?;
    c.ghostty_terminal_vt_write(@ptrCast(replacement.terminal()), bracketed_paste.enable.ptr, bracketed_paste.enable.len);
    const before = server.session.journal.next_sequence;
    try server.handleTerminalInput(&context, "\x1b[201~", 2, &effects);
    try std.testing.expectEqual(before, server.session.journal.next_sequence);
    try std.testing.expectEqualStrings("Bracketed paste no longer available in this pane", server.ui.notification_buffer[0..server.ui.notification_len]);
    try std.testing.expect(server.paste_target == null);
}

test "resize preserves the last coherent pane cells during synchronized output" {
    var server = try testInputServer("/bin/sh");
    defer server.deinit();
    const pane = server.session.active().panes.getPtr(0).?;
    const handle = pane.handle.?;
    const config: config_mod.Config = .{};
    const full = Server.RenderOptions.fromConfig(&config, true);
    const terminal = handle.terminal();
    const before = "\x1b[HAB界";
    c.ghostty_terminal_vt_write(@ptrCast(terminal), before.ptr, before.len);
    try server.presentation.render(server.allocator, &server.session, server.size, full, .{}, 1);

    try std.testing.expect(try server.resize(.{ .columns = 3, .rows = 2 }));
    // Ghostty ends any existing hold on resize. A TUI can start a fresh
    // hold before the first frame at the new size reaches the attachment.
    const during = "\x1b[?2026h\x1b[HZ";
    c.ghostty_terminal_vt_write(@ptrCast(terminal), during.ptr, during.len);
    pane.updateRenderHold(2);
    try std.testing.expect(pane.renderDeferred(3));
    try server.presentation.render(server.allocator, &server.session, server.size, full, .{}, 3);
    const desired = &server.presentation.desired;
    try std.testing.expectEqualStrings("A", desired.grapheme(desired.cell(0, 0).*, 0));
    try std.testing.expectEqualStrings("B", desired.grapheme(desired.cell(1, 0).*, 0));
    try std.testing.expectEqualStrings("", desired.grapheme(desired.cell(2, 0).*, 0));

    const release = "\x1b[?2026l";
    c.ghostty_terminal_vt_write(@ptrCast(terminal), release.ptr, release.len);
    pane.updateRenderHold(4);
    try server.presentation.render(server.allocator, &server.session, server.size, Server.RenderOptions.fromConfig(&config, false), .{}, 4);
    try std.testing.expectEqualStrings("Z", desired.grapheme(desired.cell(0, 0).*, 0));
}

test "shrinking the terminal keeps copy mode cursor motions in bounds" {
    const shell = "/bin/sh";
    var server = try testInputServer(shell.ptr);
    defer server.deinit();
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = shell.ptr, .command = null };
    var effects = Server.InputEffects{};
    try server.handleInput(&context, &.{ config.prefix, '[', '$', 'G' }, &effects);
    try std.testing.expect(try server.resize(.{ .columns = 40, .rows = 10 }));

    try std.testing.expectEqual(@as(u16, 39), server.ui.mode.copy.cursor.x);
    try std.testing.expectEqual(@as(u16, 9), server.ui.mode.copy.cursor.y);
    try server.handleInput(&context, "jv", &effects);
    try std.testing.expectEqual(@as(u16, 9), server.ui.mode.copy.cursor.y);
    try std.testing.expect(server.ui.mode.copy.anchor.?.hasValue());
}

test "prefix snapshot command requests a checkpoint without changing the layout" {
    const shell = "/bin/sh";
    var server = try testInputServer(shell.ptr);
    defer server.deinit();
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = shell.ptr, .command = null };

    var effects = Server.InputEffects{};
    try server.handleInput(&context, &.{ config.prefix, 'S' }, &effects);
    try std.testing.expect(effects.snapshot_requested);
    try std.testing.expect(!effects.layout_changed);
    try std.testing.expect(!effects.redraw);
}

test "prefix commands open and dismiss modals and rename the window" {
    const shell = "/bin/sh";
    var server = try testInputServer(shell.ptr);
    defer server.deinit();
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = shell.ptr, .command = null };

    // Prefix then `?` opens session details; any bound key dismisses it.
    var effects = Server.InputEffects{};
    try server.handleInput(&context, &.{ config.prefix, '?' }, &effects);
    try std.testing.expect(server.ui.mode == .details);
    try std.testing.expect(effects.redraw);
    try std.testing.expect(!effects.layout_changed);
    effects = .{};
    try server.handleInput(&context, "q", &effects);
    try std.testing.expect(server.ui.mode == .normal);

    // Prefix then `,` starts a rename; typed bytes accumulate, enter commits
    // and marks the tree changed so the checkpoint records the new name.
    effects = .{};
    try server.handleInput(&context, &.{ config.prefix, ',' }, &effects);
    try std.testing.expect(server.ui.mode == .rename);
    try server.handleInput(&context, "work\r", &effects);
    try std.testing.expect(server.ui.mode == .normal);
    try std.testing.expect(effects.layout_changed);
    try std.testing.expectEqualStrings("work", server.session.active().nameSlice());

    // A bare prefix only arms the next byte.
    effects = .{};
    try server.handleInput(&context, &.{config.prefix}, &effects);
    try std.testing.expect(server.ui.mode == .prefix);
    try std.testing.expect(!effects.redraw);
}

test "active modes consume prefix bytes until dismissed in the same input batch" {
    var server = try testInputServer("/bin/sh");
    defer server.deinit();
    const config: config_mod.Config = .{};
    const context = Server.InputContext{ .config = &config, .shell = "/bin/sh", .command = null };
    var effects: Server.InputEffects = .{};
    try server.handleInput(&context, &.{ config.prefix, 'w', config.prefix, '?' }, &effects);
    try std.testing.expect(server.ui.mode == .picker);
    try std.testing.expectEqualStrings("?", server.ui.mode.picker.windows.query.items);

    try server.handleInput(&context, &.{ 0x1b, config.prefix, '[', '/', config.prefix, '?' }, &effects);
    try std.testing.expect(server.ui.mode == .copy);
    try std.testing.expectEqualStrings("?", server.ui.mode.copy.query().?);
    try std.testing.expect(server.ui.mode.copy.search_editing);

    try server.handleInput(&context, &.{ '\r', 'q', config.prefix, '?' }, &effects);
    try std.testing.expect(server.ui.mode == .details);
    try std.testing.expect(!server.session.active().panes.get(0).?.inputPending());
}

test "prefix split creates a pane with its own process and prefix close removes it" {
    const shell = "/bin/sh";
    var server = try testInputServer(shell.ptr);
    defer server.deinit();
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = shell.ptr, .command = null };

    var effects = Server.InputEffects{};
    try server.handleInput(&context, &.{ config.prefix, config.binding(.split_vertical).keys[0] }, &effects);
    try std.testing.expect(effects.layout_changed);
    const window = server.session.active();
    try std.testing.expectEqual(@as(usize, 2), window.paneCount());
    var panes = window.panes.iterator();
    while (panes.next()) |entry| try std.testing.expect(entry.value_ptr.handle != null);
    try std.testing.expectEqual(@as(u32, 0), server.diagnostics.spawn.count);

    effects = .{};
    try server.handleInput(&context, &.{ config.prefix, config.binding(.close_pane).keys[0] }, &effects);
    try std.testing.expect(effects.layout_changed);
    try std.testing.expectEqual(@as(usize, 1), window.paneCount());
}

fn waitForPaneCwd(handle: pane_mod.Handle, path: []const u8) !void {
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    for (0..1000) |_| {
        if (handle.processCwd(&buf)) |cwd| {
            if (std.mem.eql(u8, cwd, path)) return;
        }
        _ = c.usleep(1_000);
    }
    return error.PaneCwdTimeout;
}

test "prefix split inherits the focused shell cwd without an OSC report" {
    const os = @import("builtin").os.tag;
    if (os != .macos and os != .linux) return error.SkipZigTest;
    const shell = "/bin/sh";
    var server = try testInputServer(shell);
    defer server.deinit();
    const window = server.session.active();
    const source = window.panes.get(window.focused_pane.?).?.handle.?;
    const cd = "cd /dev\n";
    try std.testing.expectEqual(cd.len, try source.write(cd));
    try waitForPaneCwd(source, "/dev");

    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = shell, .command = null };
    var effects = Server.InputEffects{};
    try server.handleInput(&context, &.{ config.prefix, config.binding(.split_vertical).keys[0] }, &effects);
    try std.testing.expect(effects.layout_changed);
    try waitForPaneCwd(window.panes.get(window.focused_pane.?).?.handle.?, "/dev");

    try testSplit(&server, shell, .vertical, "/");
    try waitForPaneCwd(window.panes.get(window.focused_pane.?).?.handle.?, "/");
}

test "failed split leaves the tree unchanged and records a diagnostic" {
    const shell = "/bin/sh";
    var server = try testInputServer(shell.ptr);
    defer server.deinit();
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = shell.ptr, .command = null };

    // Without a focused pane there is nothing to split. The command is
    // tolerated: no tree change, no error escapes, and the failure is visible.
    const window = server.session.active();
    const focused = window.focused_pane;
    window.focused_pane = null;
    defer window.focused_pane = focused;
    var effects = Server.InputEffects{};
    try server.handleInput(&context, &.{ config.prefix, config.binding(.split_vertical).keys[0] }, &effects);
    try std.testing.expect(!effects.layout_changed);
    try std.testing.expectEqual(@as(usize, 1), window.paneCount());
    try std.testing.expectEqual(@as(u32, 1), server.diagnostics.spawn.count);
    try std.testing.expectEqual(error.NoFocusedPane, server.diagnostics.spawn.last_error.?);
}

fn expectPaneOutput(handle: pane_mod.Handle, text: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    for (0..1000) |_| {
        if (handle.drain(0) == .bytes) {
            const capture = try handle.captureTail(24, &buffer);
            if (std.mem.indexOf(u8, capture.text, text) != null) return;
        }
        _ = c.usleep(1_000);
    }
    return error.TestExpectedPaneOutput;
}

test "ordinary input reaches the focused pane without advancing the journal" {
    const shell = "/bin/sh";
    var server = try testInputServer(shell.ptr);
    defer server.deinit();
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = shell.ptr, .command = null };

    const before = server.session.journal.next_sequence;
    var effects = Server.InputEffects{};
    const handle = server.session.active().panes.get(0).?.handle.?;
    try server.handleInput(&context, "ordinary-input-with-room", &effects);
    try expectPaneOutput(handle, "ordinary-input-with-room");
    try std.testing.expectEqual(before, server.session.journal.next_sequence);
    try std.testing.expect(!effects.redraw);
    try std.testing.expect(!effects.layout_changed);
}

test "live pane resolution is independent of focus and rejects a reused window slot" {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    const focused = try server.session.createWindow("focused");
    const other = try server.session.createWindow("other");
    const id = "01a058a8-95d5-71eb-8b22-b41075c18284";
    const before = try pane_mod.Handle.spawnInSession("/bin/sh", null, null, 80, 24, id);
    try server.session.windows[other].?.attachHandle(0, before);
    const ref = before.live_ref;
    try std.testing.expectEqual(other, server.resolveLivePane(ref, .running).?.window);
    try std.testing.expectEqual(@as(u32, 0), server.resolveLivePane(ref, .running).?.pane);
    try std.testing.expectEqual(focused, server.session.active_window);

    try server.session.closePane(other, 0, false, server.beforePaneDestroy());
    const replacement = try server.session.createWindow("replacement");
    try std.testing.expectEqual(other, replacement);
    const after = try pane_mod.Handle.spawnInSession("/bin/sh", null, null, 80, 24, id);
    try server.session.windows[replacement].?.attachHandle(0, after);
    try std.testing.expectEqual(null, server.resolveLivePane(ref, .retained));
    try std.testing.expectEqual(replacement, server.resolveLivePane(after.live_ref, .running).?.window);
}

test "control session_delete does not wait for unread attachment presentation bytes" {
    const shell = "/bin/sh";
    var server = try testInputServer(shell.ptr);
    defer server.deinit();
    server.launch_shell = shell.ptr;
    try server.queueProtocol(.output, "unread-ansi-frame");
    try std.testing.expect(server.presentation.output.pending() != 0);

    var control = PendingControl{ .connection = undefined };
    defer {
        control.output.deinit(std.testing.allocator);
        control.response.deinit(std.testing.allocator);
    }
    const request = protocol.Control{
        .version_ = protocol.Control.version,
        .operation = @backingInt(protocol.Control.Operation.session_delete),
        .direction = 0,
    };
    try server.handleControl(&control, request, "", null);
    try std.testing.expect(server.delete_requested);
    try std.testing.expect(!server.delete_ack_on_attachment);
    try std.testing.expect(server.shouldStop());
    try std.testing.expect(control.output.pending() != 0);
}
