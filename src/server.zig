const std = @import("std");
const attachment = @import("attachment.zig");
const ansi = @import("ansi.zig");
const bracketed_paste = @import("bracketed_paste.zig");
const compositor = @import("compositor.zig");
const config_mod = @import("config.zig");
const frame = @import("frame.zig");
const layout = @import("layout.zig");
const modal = @import("modal.zig");
const output_queue = @import("output_queue.zig");
const pane_mod = @import("pane.zig");
const pane_label = @import("pane_label.zig");
const paste_history = @import("paste_history.zig");
const protocol = @import("protocol.zig");
const session_mod = @import("session.zig");
const transport = @import("transport.zig");
const journal = @import("journal.zig");
const text_fmt = @import("text_format.zig");
const window_mod = @import("window.zig");

const terminal_appearance = @import("terminal_appearance.zig");
const c = @import("c");

const handshake_timeout_ms: u64 = 5_000;
const render_interval_ms: u64 = 8;
const snapshot_notice_timeout_ms: u64 = 2_000;
const repeat_time_ms: u64 = 500;
const kitty_output = @import("kitty_output.zig");
const max_pane_labels = pane_label.keys.len;

pub const PollTarget = struct { window: session_mod.WindowId, pane: layout.PaneId };
pub const CloseTarget = PollTarget;

/// Selects whether an in-process terminal disconnect tears down this server
/// or merely removes its attachment. Socket daemon clients always retain it.
pub const DisconnectPolicy = enum { stop_session, retain_session };

/// The durable side of the daemon/client boundary. A Server owns session state
/// and the currently attached client slot independently. No caller may own a
/// Session and attachment independently; terminal setup remains in runtime.
pub const Presentation = struct {
    desired: frame.Frame,
    presented: frame.Frame,
    separators: std.ArrayListUnmanaged(layout.Separator) = .empty,
    /// One ANSI transaction retained while bounded output slices drain.
    render_bytes: ansi.Buffer = .empty,
    images: kitty_output.State = kitty_output.empty,
    render_start: usize = 0,
    /// OSC 52 is retained separately so its protocol chunks cannot interleave
    /// with a frame transaction in the outer terminal stream.
    clipboard_bytes: ansi.Buffer = .empty,
    clipboard_start: usize = 0,
    output: output_queue.Queue = .{},
    damage: frame.Damage,
    overlay_damage: frame.Damage,
    title: ?ansi.Title = null,
    /// Last paste mode queued for this attachment, derived from the focused pane.
    bracketed_paste_enabled: bool = false,
    frame_dirty: bool = false,
    /// Mux chrome can change even when every terminal cell stays clean.
    sidebar_dirty: bool = false,
    /// A structural layout change must not fall back to a damaged update when
    /// an earlier output transaction delays its presentation.
    full_redraw_pending: bool = false,
    last_render_ms: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, size: attachment.Size) !Presentation {
        var desired = try frame.Frame.init(allocator, size.columns, size.rows);
        errdefer desired.deinit();
        var presented = try frame.Frame.init(allocator, size.columns, size.rows);
        errdefer presented.deinit();
        var damage = try frame.Damage.init(allocator, size.rows);
        errdefer damage.deinit();
        return .{
            .desired = desired,
            .presented = presented,
            .damage = damage,
            .overlay_damage = try frame.Damage.init(allocator, size.rows),
        };
    }

    pub fn deinit(self: *Presentation, allocator: std.mem.Allocator) void {
        self.desired.deinit();
        self.presented.deinit();
        self.separators.deinit(allocator);
        self.render_bytes.deinit(allocator);
        self.clipboard_bytes.deinit(allocator);
        self.output.deinit(allocator);
        self.damage.deinit();
        self.overlay_damage.deinit();
        self.* = undefined;
    }

    pub const PreparedResize = struct {
        desired: frame.Frame,
        presented: frame.Frame,
        damage: frame.Damage,
        overlay_damage: frame.Damage,
        separators: std.ArrayListUnmanaged(layout.Separator) = .empty,

        pub fn deinit(self: *PreparedResize, allocator: std.mem.Allocator) void {
            self.desired.deinit();
            self.presented.deinit();
            self.damage.deinit();
            self.overlay_damage.deinit();
            self.separators.deinit(allocator);
            self.* = undefined;
        }
    };

    pub fn prepareResize(allocator: std.mem.Allocator, size: attachment.Size) !PreparedResize {
        var desired = try frame.Frame.init(allocator, size.columns, size.rows);
        errdefer desired.deinit();
        var presented = try frame.Frame.init(allocator, size.columns, size.rows);
        errdefer presented.deinit();
        var damage = try frame.Damage.init(allocator, size.rows);
        errdefer damage.deinit();
        return .{
            .desired = desired,
            .presented = presented,
            .damage = damage,
            .overlay_damage = try frame.Damage.init(allocator, size.rows),
        };
    }

    pub fn commitResize(self: *Presentation, allocator: std.mem.Allocator, prepared: *PreparedResize) void {
        self.desired.deinit();
        self.presented.deinit();
        self.damage.deinit();
        self.overlay_damage.deinit();
        self.separators.deinit(allocator);
        self.desired = prepared.desired;
        self.presented = prepared.presented;
        self.damage = prepared.damage;
        self.overlay_damage = prepared.overlay_damage;
        self.separators = prepared.separators;
        prepared.* = undefined;
        self.title = null;
        self.frame_dirty = true;
        self.full_redraw_pending = true;
    }
};

/// Transient mux UI belongs to the session server, not a terminal client.
/// It survives a client replacement only where that is meaningful; a future
/// attach transport may explicitly reset modal interaction state.
pub const PaneLabel = struct { key: u8, pane: layout.PaneId };

pub const RepeatTable = enum { resize };

pub const RepeatState = struct {
    table: RepeatTable,
    deadline_ms: u64,
};

const CopySelection = enum { character, line, block };

pub const UiState = struct {
    prefix_pending: bool = false,
    repeat: ?RepeatState = null,
    pane_labels: [max_pane_labels]PaneLabel = undefined,
    pane_label_count: usize = 0,
    renaming: bool = false,
    /// Cursor, selection and search belong to this terminal incarnation.
    copy_owner: ?pane_mod.LiveRef = null,
    scroll_offset: u64 = 0,
    copy_cursor_x: u16 = 0,
    copy_cursor_y: u16 = 0,
    copy_anchor: ?pane_mod.TrackedRef = null,
    copy_selection: CopySelection = .character,
    copy_g_pending: bool = false,
    copy_search: ?pane_mod.Search = null,
    copy_search_editing: bool = false,
    copy_search_query: [128]u8 = @splat(0),
    copy_search_len: usize = 0,
    rename_buffer: [window_mod.NameMax]u8 = undefined,
    rename_length: usize = 0,
    picker: ?modal.PickerMode = null,
    session_details: bool = false,
    /// Retain the requested width even when the current layout hides the rail.
    sidebar_width: ?u16 = null,
    snapshot_notice_saved: bool = false,
    snapshot_notice_until_ms: ?u64 = null,
    notification_buffer: [228]u8 = @splat(0),
    notification_len: usize = 0,
    notification_until_ms: ?u64 = null,
    pending_bell: bool = false,

    pub fn deinit(self: *UiState) void {
        if (self.picker) |*value| value.deinit();
        self.clearCopyMode();
        self.* = undefined;
    }

    pub fn clearCopyAnchor(self: *UiState) void {
        if (self.copy_anchor) |*anchor| anchor.deinit();
        self.copy_anchor = null;
        self.copy_selection = .character;
    }

    fn clampCopyCursor(self: *UiState, rect: layout.Rect) void {
        self.copy_cursor_x = @min(self.copy_cursor_x, rect.width -| 1);
        self.copy_cursor_y = @min(self.copy_cursor_y, rect.height -| 1);
    }

    pub fn clearCopySearch(self: *UiState) void {
        if (self.copy_search) |*search| search.deinit();
        self.copy_search = null;
        self.copy_search_editing = false;
        self.copy_search_len = 0;
    }

    pub fn clearCopyMode(self: *UiState) void {
        self.clearCopyAnchor();
        self.clearCopySearch();
        self.copy_g_pending = false;
        self.copy_owner = null;
        self.scroll_offset = 0;
        self.copy_cursor_x = 0;
        self.copy_cursor_y = 0;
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
        return self.pane_label_count != 0;
    }

    pub fn clearLabels(self: *UiState) void {
        self.pane_label_count = 0;
    }

    pub fn labelPane(self: *const UiState, key: u8) ?layout.PaneId {
        for (self.pane_labels[0..self.pane_label_count]) |label| if (label.key == key) return label.pane;
        return null;
    }

    fn closePicker(self: *UiState) void {
        if (self.picker) |*value| value.deinit();
        self.picker = null;
    }

    pub fn resetForAttach(self: *UiState) void {
        self.closePicker();
        self.session_details = false;
        self.snapshot_notice_until_ms = null;
        self.notification_len = 0;
        self.notification_until_ms = null;
        self.pending_bell = false;
        self.prefix_pending = false;
        self.clearRepeat();
        self.clearLabels();
        self.renaming = false;
        self.rename_length = 0;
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
/// session. A daemon has no stderr and an in-process server's stderr is the
/// user's terminal, so instead of logging, the loop records the most recent
/// failure here and surfaces it in the session-details modal.
pub const Diagnostics = struct {
    pub const Failure = struct {
        count: u32 = 0,
        last_error: ?anyerror = null,

        fn record(self: *Failure, err: anyerror) void {
            self.count +|= 1;
            self.last_error = err;
        }
    };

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
    attachment: attachment.Slot,
    diagnostics: Diagnostics = .{},
    /// A socket attachment owns its accepted connection here. Stdio clients
    /// leave this null because their descriptors are owned by the wrapper.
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
    presentation: Presentation,
    terminal_input: bracketed_paste.Decoder = .{},
    appearance_input: terminal_appearance.Decoder = .{},
    appearance_probe: terminal_appearance.Probe = .{},
    // Keep the last applied defaults while detached, until the next client
    // has had a chance to report its own colors. This is never journaled.
    appearance: terminal_appearance.Appearance = .{},
    paste_target: ?pane_mod.LiveRef = null,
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
    /// Stable durable identity exported to every pane process as YAM_SESSION.
    /// In-process sessions leave this null and explicitly clear any inherited
    /// value in the child.
    session_id: ?[transport.SessionId.length + 1]u8 = null,
    /// Launch defaults are initialized for the daemon run and reused by
    /// control requests, so a script observes the same spawn policy as a
    /// prefix binding.
    launch_shell: ?[*:0]const u8 = null,
    launch_command: ?[*:0]const u8 = null,

    pub fn init(allocator: std.mem.Allocator, initial_attachment: attachment.Attachment) !Server {
        var value = try initDetached(allocator, initial_attachment.size);
        value.attachment = attachment.Slot.init(initial_attachment);
        return value;
    }

    /// A daemon is allowed to start before its first terminal client connects.
    /// It still needs a nonzero retained geometry to create the initial PTY;
    /// the first attach replaces it and forces a complete redraw.
    pub fn initDetached(allocator: std.mem.Allocator, size: attachment.Size) !Server {
        return initDetachedWithSession(allocator, size, try session_mod.Session.init(allocator));
    }

    pub fn initDetachedForRestore(allocator: std.mem.Allocator, size: attachment.Size) !Server {
        return initDetachedWithSession(allocator, size, session_mod.Session.initForRestore(allocator));
    }

    fn initDetachedWithSession(allocator: std.mem.Allocator, size: attachment.Size, session: session_mod.Session) !Server {
        var owned_session = session;
        errdefer owned_session.deinit();
        if (size.columns < 3 or size.rows == 0) return error.InvalidTerminalSize;
        return .{
            .allocator = allocator,
            .session = owned_session,
            .attachment = .{ .value = null },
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
        self.poll_fds.deinit(self.allocator);
        self.poll_targets.deinit(self.allocator);
        self.active_received.deinit(self.allocator);
        self.closed_panes.deinit(self.allocator);
        self.terminal_input.deinit(self.allocator);
        self.presentation.deinit(self.allocator);
        self.session.deinit();
        self.* = undefined;
    }

    /// Replaces the sole client while retaining all session-owned PTYs, panes,
    /// layouts, and libghostty state. The caller applies the new geometry and
    /// uses `takeRedraw` before presenting any ANSI bytes.
    pub fn attach(self: *Server, client: attachment.Attachment) !void {
        if (self.attachment.attached()) return error.SessionAlreadyAttached;
        const size_changed = !std.meta.eql(client.size, self.size);
        if (size_changed) _ = try self.transitionGeometry(client.size);
        try self.recordClientEvent(.client_attached, .{}, .none);
        self.attachment.attach(client, &self.presentation.output);
        self.presentation.render_bytes.clearRetainingCapacity();
        self.presentation.render_start = 0;
        self.presentation.images = kitty_output.empty;
        self.presentation.clipboard_bytes.clearRetainingCapacity();
        self.presentation.clipboard_start = 0;
        self.cancelCopyMode();
        self.ui.resetForAttach();
        if (!size_changed) {
            // The retained frames and pane geometry already have this size.
            // Attachment requests a full redraw independently, so rebuilding
            // all frame/row storage here only adds handshake latency.
            self.presentation.title = null;
            self.presentation.frame_dirty = true;
        }
        _ = self.notifyLifecycle(.{ .registry = true });
    }

    pub fn detach(self: *Server) !void {
        if (!self.attachment.attached()) return;
        try self.setSidebar(null);
        self.cancelCopyMode();
        if (self.socket_client) |*client| client.deinit();
        self.socket_client = null;
        self.active_received.clearRetainingCapacity();
        self.attachment.detach(&self.presentation.output);
        self.terminal_input.reset();
        self.appearance_input = .{};
        self.appearance_probe = .{};
        self.paste_target = null;
        self.presentation.bracketed_paste_enabled = false;
        self.presentation.render_bytes.clearRetainingCapacity();
        self.presentation.render_start = 0;
        self.presentation.images = kitty_output.empty;
        self.presentation.clipboard_bytes.clearRetainingCapacity();
        self.presentation.clipboard_start = 0;
        // Discovery follows the actual attachment even if bookkeeping fails.
        defer _ = self.notifyLifecycle(.{ .registry = true });
        try self.recordClientEvent(.client_detached, .{}, .none);
    }

    /// Client/presentation bookkeeping is not replayed. At capacity the
    /// transport and view still work; accepted pane input is not exempt.
    fn recordClientEvent(self: *Server, kind: journal.Kind, target: journal.Target, detail: journal.Event.Detail) !void {
        std.debug.assert(kind == .client_attached or kind == .client_detached or kind == .resized or kind == .pane_scrolled);
        self.session.record(kind, target, detail) catch |err| switch (err) {
            error.JournalLimitReached => {}, // Observable through journal_full.
            else => return err,
        };
    }

    /// Installs a daemon-owned observer after Daemon has reached its stable
    /// address. In-process runtime callers leave it unset.
    pub fn observeLifecycle(self: *Server, context: *anyopaque, callback: *const fn (*anyopaque, Publication) bool, retry_callback: *const fn (*anyopaque) void) void {
        self.lifecycle_context = context;
        self.lifecycle_callback = callback;
        self.lifecycle_retry_callback = retry_callback;
    }

    fn notifyLifecycle(self: *const Server, publication: Publication) bool {
        const context = self.lifecycle_context orelse return false;
        const callback = self.lifecycle_callback orelse return false;
        return callback(context, publication);
    }

    /// Applies the transport policy at a client boundary. A daemon preserves
    /// session/PTY state on disconnect; the legacy in-process wrapper stops
    /// only its own loop after the detach event has been recorded.
    pub fn clientDisconnected(self: *Server, retain_session: bool) !void {
        if (retain_session) {
            try self.detach();
        } else {
            self.cancelCopyMode();
            self.paste_target = null;
            if (self.attachment.attached()) try self.recordClientEvent(.client_detached, .{}, .none);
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
        self.appearance_probe.queued = .initial;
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

    /// Takes ownership of one prospective connection. The listener must not
    /// call this while a client is attached or another handshake is pending.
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
        if (message.tag != .ping and message.tag != .control and message.tag != .control_retry and (message.tag != .attach or message.payload.len != @sizeOf(protocol.Attach) or !std.mem.bytesAsValue(protocol.Attach, message.payload).*.valid())) {
            reject(&owned.connection, self.allocator);
            owned.connection.deinit();
            return error.InvalidAttach;
        }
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
        try self.attachHandshake(owned.connection, message);
        protocol.consume(&owned.received, message);
        std.mem.swap(std.ArrayListUnmanaged(u8), &owned.received, &self.active_received);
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

    /// Validates the mandatory first message and consumes the connection on
    /// every path. A failed accepted reply detaches the just-promoted client,
    /// avoiding an active socket whose acknowledgement was never queued.
    pub fn attachHandshake(self: *Server, connection: transport.Connection, message: protocol.Decoded) !void {
        var owned = connection;
        if (message.tag != .attach or message.payload.len != @sizeOf(protocol.Attach)) {
            owned.deinit();
            return error.InvalidAttach;
        }
        const hello = std.mem.bytesAsValue(protocol.Attach, message.payload).*;
        if (!hello.valid()) {
            owned.deinit();
            return error.IncompatibleProtocol;
        }
        try self.attachSocket(owned, hello.geometry.size());
        self.queueAccepted() catch |err| {
            try self.detach();
            return err;
        };
    }

    /// Reads a prospective client's first envelope without transferring socket
    /// ownership. The listener retains it until this returns a complete,
    /// validated attach message, which prevents partial handshakes from
    /// becoming live session attachments.
    pub fn readAttach(self: *Server, connection: *transport.Connection, buffered: *std.ArrayListUnmanaged(u8)) !bool {
        _ = self;
        const message = try connection.nextFrame(buffered, std.heap.c_allocator) orelse return false;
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
        const client = if (self.socket_client) |*value| value else return error.NoSocketClient;
        const message = client.nextFrame(&self.active_received, self.allocator) catch {
            // A client crash, EOF, or malformed frame detaches the client,
            // never the daemon-owned session/PTYs.
            try self.detach();
            return null;
        } orelse return null;
        switch (message.tag) {
            .input => return message.payload,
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
    fn resolveLivePane(self: *const Server, ref: pane_mod.LiveRef, scope: enum { running, retained }) ?PollTarget {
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
        if (operation == .pane_run) {
            if (retry != null) return error.RequestUnsupported;
            return self.launchPaneRun(control, request, payload);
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
                try reply.appendSlice(self.allocator, try std.fmt.bufPrint(&bytes, "session_id={s}\nwindows={d}\nactive_window={d}\nattached={d}\njournal_recovered_tail_bytes={d}\njournal_needs_recovery={d}\njournal_full={d}\njournal_next_sequence={d}\nrequest_sequence_floor={d}\njournal_max_bytes={d}\n", .{ self.sessionIdSlice(), self.session.openCount(), self.session.active_window, @intFromBool(self.attachment.attached()), self.session.journal.recovered_tail_bytes, @intFromBool(self.session.journal.append_failed), @intFromBool(self.session.journal.limit_reached), self.session.journal.next_sequence, self.session.journal.requests.floor, @import("durability.zig").max_journal_bytes }));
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
                    try reply.appendSlice(self.allocator, try std.fmt.bufPrint(&line, "window_id={d}\tname={s}\tpanes={d}\tfocused={d}\n", .{ id, window.nameSlice(), window.paneCount(), @intFromBool(id == self.session.active_window) }));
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
        const targeted_window = if (request.window_id == std.math.maxInt(u16)) self.session.active_window else request.window_id;
        if (targeted_window >= self.session.windows.len or self.session.windows[targeted_window] == null) return error.WindowNotFound;
        const original_active_window = self.session.active_window;
        const original_window_count = self.session.order_len;
        if (operation == .pane_focus and (request.pane_id == std.math.maxInt(u32) or !self.session.windows[targeted_window].?.panes.contains(request.pane_id))) return error.PaneNotFound;
        const original_target_focus = self.session.windows[targeted_window].?.focused_pane;
        var routing_uncommitted = true;
        errdefer if (routing_uncommitted) {
            self.session.active_window = original_active_window;
            if (self.session.windows[targeted_window]) |*window| window.focused_pane = original_target_focus;
        };
        if (operation != .pane_focus and operation != .window_select and operation != .window_create and operation != .window_close and operation != .session_detach and operation != .window_list and operation != .pane_list and operation != .session_inspect) {
            self.session.active_window = targeted_window;
        }
        const target_window = self.session.active();
        if (request.pane_id != std.math.maxInt(u32) and (operation == .split or operation == .pane_send_keys or operation == .pane_resize)) {
            if (!target_window.panes.contains(request.pane_id)) return error.PaneNotFound;
            target_window.focused_pane = request.pane_id;
        }
        var split_command_buffer: [config_mod.Config.MaxLaunchText + 1]u8 = @splat(0);
        var split_cwd_buffer: [config_mod.Config.MaxLaunchText + 1]u8 = @splat(0);
        const intent: Intent = switch (operation) {
            .split => value: {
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
                break :value .{ .split = .{ .direction = direction, .command = command, .cwd = cwd } };
            },
            .window_create => if (payload.len == 0 or payload.len >= window_mod.NameMax) return error.InvalidControl else .{ .window_create = payload },
            .window_select => value: {
                if (payload.len != 2) return error.InvalidControl;
                const id = std.mem.readInt(u16, payload[0..2], .little);
                if (id >= self.session.windows.len or self.session.windows[id] == null) return error.WindowNotFound;
                break :value .{ .window_select = id };
            },
            .window_rename => if (payload.len == 0 or payload.len >= window_mod.NameMax) return error.InvalidControl else .{ .window_rename = payload },
            .window_close => if (payload.len != 0) return error.InvalidControl else .{ .window_close = targeted_window },
            .pane_send_keys => if (payload.len == 0) return error.InvalidControl else .{ .pane_send_keys = payload },
            .pane_focus => if (payload.len != 0 or request.pane_id == std.math.maxInt(u32)) return error.InvalidControl else .{ .pane_focus = request.pane_id },
            .pane_resize => value: {
                if (payload.len != 3) return error.InvalidControl;
                const direction = std.enums.fromInt(protocol.Control.ResizeDirection, payload[0]) orelse return error.InvalidControl;
                const amount = std.mem.readInt(u16, payload[1..3], .little);
                if (amount == 0) return error.InvalidControl;
                break :value .{ .pane_resize = .{ .direction = switch (direction) {
                    .left => .left,
                    .right => .right,
                    .up => .up,
                    .down => .down,
                }, .amount = amount, .pane = if (request.pane_id == std.math.maxInt(u32)) null else request.pane_id } };
            },
            .pane_close => if (payload.len != 0) return error.InvalidControl else .{ .pane_close = if (request.pane_id == std.math.maxInt(u32)) target_window.focused_pane orelse return error.PaneNotFound else request.pane_id },
            .session_detach => if (payload.len != 0) return error.InvalidControl else .session_detach,
            .window_list, .pane_list, .session_inspect, .session_delete, .pane_resolve, .pane_run, .pane_run_status, .pane_capture => unreachable,
        };
        const retry_outcome = if (retry != null) try self.retryOutcome(request, intent, targeted_window) else null;
        if (retry) |key| try self.session.journal.beginRequest(.{ .request = key, .digest = digest.?, .outcome = retry_outcome.? });
        defer self.session.journal.pending_receipt = null;
        const result_value = result: {
            if (operation == .pane_focus) {
                const switched = targeted_window != original_active_window;
                const changed = switched or original_target_focus != request.pane_id;
                try self.session.focusPane(targeted_window, request.pane_id);
                break :result IntentResult{
                    .window_id = targeted_window,
                    .pane_id = request.pane_id,
                    .effects = if (!changed) .{} else if (switched or self.session.active().zoomed) .layout_and_labels else .redraw_and_labels,
                };
            }
            if (operation == .pane_close) {
                // Restore the real selection before deciding which window
                // replaces a closed one. Routing isn't a durable selection.
                self.session.active_window = original_active_window;
                const pane = intent.pane_close;
                try self.session.closePane(targeted_window, pane, false, self.beforePaneDestroy());
                break :result self.intentResult(.layout_and_labels);
            }
            break :result self.executeIntent(shell, self.launch_command, intent) catch |err| {
                self.session.active_window = original_active_window;
                if (self.session.windows[targeted_window]) |*window| window.focused_pane = original_target_focus;
                return err;
            };
        };
        if (operation != .window_select and operation != .window_create and operation != .pane_focus and self.session.windows[original_active_window] != null) self.session.active_window = original_active_window;
        if ((operation == .pane_send_keys or operation == .pane_resize) and self.session.windows[targeted_window] != null) self.session.windows[targeted_window].?.focused_pane = original_target_focus;
        routing_uncommitted = false;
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
            if (self.attachment.attached()) {
                self.presentation.frame_dirty = true;
                if (effects.view == .layout) {
                    self.presentation.full_redraw_pending = true;
                } else {
                    self.presentation.sidebar_dirty = self.ui.sidebar_width != null;
                }
            }
        }
        const result = protocol.ControlResult{ .operation = request.operation, .window_id = if (retry_outcome) |value| value.window_id else result_value.window_id, .pane_id = if (retry_outcome) |value| value.pane_id else result_value.pane_id };
        try output.enqueue(self.allocator, .control_result, std.mem.asBytes(&result));
        if (self.session.order_len == 0) self.stop();
    }

    fn launchPaneRun(self: *Server, control: *PendingControl, request: protocol.Control, payload: []const u8) !void {
        if (request.window_id != std.math.maxInt(u16) or request.pane_id != std.math.maxInt(u32)) return error.InvalidControl;
        const direction: layout.SplitDirection = switch (request.directionValue() orelse return error.InvalidControl) {
            .horizontal => .horizontal,
            .vertical => .vertical,
        };
        const launch = @import("pane_run.zig").Request.decode(payload) catch return error.InvalidControl;
        const source = self.resolveLivePane(launch.beside, .running) orelse return error.PaneNotFound;
        if (self.sessionId() == null) return error.InvalidControl;
        const pane = try self.splitPaneWithLaunch(source.window, source.pane, direction, .{ .direct = .{ .argv = launch.argv(), .control = control } }, if (launch.cwd) |cwd| cwd.ptr else null);
        const handle = self.session.windows[source.window].?.panes.get(pane).?.handle.?;
        self.ui.clearLabels();
        self.presentation.frame_dirty = self.attachment.attached();
        self.presentation.full_redraw_pending = self.attachment.attached();
        _ = self.notifyLifecycle(.{ .checkpoint = true });
        // Once committed, the returned reference is useful even if the child
        // died before release. Its actual waitpid outcome remains observable.
        handle.start() catch |err| self.diagnostics.spawn.record(err);
    }

    fn inspectPaneRef(self: *Server, control: *PendingControl, request: protocol.Control, operation: protocol.Control.Operation, payload: []const u8) !void {
        if (request.window_id != std.math.maxInt(u16) or request.pane_id != std.math.maxInt(u32) or request.direction != 0) return error.InvalidControl;
        const capture = if (operation == .pane_capture) try @import("pane_run.zig").CaptureRequest.decode(payload) else null;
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
        var timeout_ms: u64 = if (self.presentation.output.pending() != 0 or !self.presentation.frame_dirty) 25 else render_interval_ms -| (now_ms -| self.last_render_ms);
        if (self.ui.snapshot_notice_until_ms) |until_ms| timeout_ms = @min(timeout_ms, until_ms -| now_ms);
        if (self.ui.notification_until_ms) |until_ms| timeout_ms = @min(timeout_ms, until_ms -| now_ms);
        if (self.ui.repeat) |value| timeout_ms = @min(timeout_ms, value.deadline_ms -| now_ms);
        if (self.terminal_input.deadline) |deadline| timeout_ms = @min(timeout_ms, deadline -| now_ms);
        if (self.appearance_input.deadline) |deadline| timeout_ms = @min(timeout_ms, deadline -| now_ms);
        if (self.appearance_probe.deadline) |deadline| timeout_ms = @min(timeout_ms, deadline -| now_ms);
        if (self.session.windows[self.session.active_window]) |*window| {
            var panes = window.panes.valueIterator();
            while (panes.next()) |pane| {
                if (pane.renderHoldDeadline()) |deadline| timeout_ms = @min(timeout_ms, deadline -| now_ms);
            }
        }
        return @intCast(timeout_ms);
    }

    fn activeFrameReady(self: *const Server) bool {
        if (self.socket_client == null) return false;
        // Malformed buffered headers are also work: reject them promptly.
        return (protocol.decode(&self.active_received) catch return true) != null;
    }

    pub fn expireRenderHolds(self: *Server, now_ms: u64) bool {
        if (self.session.openCount() == 0) return false;
        var expired = false;
        var panes = self.session.active().panes.valueIterator();
        while (panes.next()) |pane| {
            if (pane.expireRenderHold(now_ms)) expired = true;
        }
        return expired;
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
        var index: usize = 0;
        for (pane_label.keys) |key| {
            if (index == panes.len) break;
            if (closesPaneMap(config, key)) continue;
            const id = panes[index];
            index += 1;
            if (window.zoomed and id != window.focused_pane) continue;
            self.ui.pane_labels[self.ui.pane_label_count] = .{ .key = key, .pane = id };
            self.ui.pane_label_count += 1;
        }
    }

    pub fn presentationDue(self: *const Server) bool {
        const now_ms = monotonicMilliseconds();
        return self.attachment.attached() and self.presentation.frame_dirty and
            self.presentation.output.pending() == 0 and !self.presentationPending() and
            (self.last_render_ms == 0 or now_ms -| self.last_render_ms >= render_interval_ms);
    }

    pub fn markPresentedNow(self: *Server) void {
        self.presentation.frame_dirty = false;
        self.last_render_ms = monotonicMilliseconds();
    }

    fn queueAccepted(self: *Server) !void {
        try self.queueProtocol(.accepted, "");
    }

    /// Frames are built before they enter the bounded client queue so control
    /// and output messages obey the same backpressure policy.
    fn queueProtocol(self: *Server, tag: protocol.Tag, payload: []const u8) !void {
        var message: std.ArrayListUnmanaged(u8) = .empty;
        defer message.deinit(self.allocator);
        try protocol.encodeBytes(tag, payload, &message, self.allocator);
        try self.presentation.output.appendBounded(self.allocator, message.items);
    }

    fn presentationPending(self: *const Server) bool {
        return self.presentation.clipboard_start < self.presentation.clipboard_bytes.items.len or self.presentation.render_start < self.presentation.render_bytes.items.len;
    }

    /// Drain each transaction completely before starting the next; slicing a
    /// Kitty APC or OSC 52 across writes is fine, splicing them is not.
    fn queueOutputChunk(self: *Server) !void {
        if (self.presentation.output.pending() != 0) return;
        if (self.presentation.render_start == 0 and self.presentation.clipboard_start == 0) {
            if (self.appearance_probe.queued) |probe| {
                const bytes = if (probe == .initial) terminal_appearance.subscribe ++ terminal_appearance.query_colors else terminal_appearance.query_colors;
                try self.queueProtocol(.output, bytes);
                self.appearance_probe.sent(monotonicMilliseconds());
                return;
            }
        }
        const clipboard = self.presentation.render_start == 0 and self.presentation.clipboard_start < self.presentation.clipboard_bytes.items.len;
        const bytes = if (clipboard) &self.presentation.clipboard_bytes else &self.presentation.render_bytes;
        const start = if (clipboard) &self.presentation.clipboard_start else &self.presentation.render_start;
        if (start.* >= bytes.items.len) return;
        const end = @min(bytes.items.len, start.* + protocol.max_payload_bytes);
        const slice = bytes.items[start.*..end];
        if (self.socket_client != null) try self.queueProtocol(.output, slice) else try self.presentation.output.appendBounded(self.allocator, slice);
        start.* = end;
        if (end == bytes.items.len) {
            bytes.clearRetainingCapacity();
            start.* = 0;
        }
    }

    /// Prepare a terminal-local clipboard write from the canonical session
    /// paste buffer. Replacing a delayed request keeps only the newest yank.
    fn queueClipboard(self: *Server, text: []const u8) !void {
        // Once the first chunk has entered the socket queue, replacing its
        // backing buffer would splice two OSC sequences together. Preserve
        // that completed terminal effect; the session paste buffer still
        // immediately owns the newer yank.
        if (self.presentation.clipboard_start != 0) return;
        var transaction: ansi.Buffer = .empty;
        errdefer transaction.deinit(self.allocator);
        try ansi.clipboard(self.allocator, text, &transaction);
        self.presentation.clipboard_bytes.deinit(self.allocator);
        self.presentation.clipboard_bytes = transaction;
        transaction = .empty;
        self.presentation.clipboard_start = 0;
        try self.queueOutputChunk();
    }

    pub fn consumeSocketInput(self: *Server, input: []const u8) void {
        const message = protocol.Decoded{ .tag = .input, .payload = input };
        protocol.consume(&self.active_received, message);
    }

    /// Applies an attached client's current geometry. Socket resize messages
    /// and the in-process SIGWINCH polling path share this state transition.
    /// Returns whether a layout/render invalidation was required.
    pub fn resize(self: *Server, size: attachment.Size) !bool {
        if (std.meta.eql(size, self.size)) return false;
        _ = try self.transitionGeometry(size);
        self.ui.clearRepeat();
        self.ui.clearLabels();
        return true;
    }

    pub fn resetPollSet(self: *Server) void {
        self.poll_fds.clearRetainingCapacity();
        self.poll_targets.clearRetainingCapacity();
    }

    const AttachmentPoll = struct { input: ?usize = null, output: ?usize = null };

    /// Registers each descriptor once. Socket attachments use one descriptor
    /// for both directions, preventing two entries from producing stale events
    /// after one side disconnects the shared attachment.
    fn registerAttachmentPoll(self: *Server) !AttachmentPoll {
        const client = self.attachment.value orelse return .{};
        const output_pending = self.presentation.output.pending() != 0;
        const shared_fd = client.input_fd == client.output_fd;
        const input_events: c_short = @intCast(c.POLLIN | if (shared_fd and output_pending) c.POLLOUT else 0);
        try self.poll_fds.append(self.allocator, .{ .fd = client.input_fd, .events = input_events, .revents = 0 });
        try self.poll_targets.append(self.allocator, null);
        const input_index = self.poll_fds.items.len - 1;
        if (!output_pending) return .{ .input = input_index };
        if (shared_fd) return .{ .input = input_index, .output = input_index };

        try self.poll_fds.append(self.allocator, .{ .fd = client.output_fd, .events = c.POLLOUT, .revents = 0 });
        errdefer _ = self.poll_fds.pop();
        try self.poll_targets.append(self.allocator, null);
        return .{ .input = input_index, .output = self.poll_fds.items.len - 1 };
    }

    pub fn resetClosedPanes(self: *Server) void {
        self.closed_panes.clearRetainingCapacity();
    }

    /// Prepares PTY/layout changes, durably records them, then atomically
    /// publishes retained geometry and presentation storage.
    fn transitionGeometry(self: *Server, size: attachment.Size) !bool {
        var prepared: ?Presentation.PreparedResize = try self.prepareResize(size);
        defer if (prepared) |*value| value.deinit(self.allocator);
        if (size.columns != self.size.columns or size.rows != self.size.rows) {
            self.recordClientEvent(.resized, .{}, .{ .resize = .{ .columns = size.columns, .rows = size.rows } }) catch |err| {
                try self.rollbackRelayout();
                return err;
            };
        }
        self.presentation.commitResize(self.allocator, &prepared.?);
        prepared = null;
        self.size = size;
        self.clampCopyCursorToFocusedPane();
        return true;
    }

    fn prepareResize(self: *Server, size: attachment.Size) !Presentation.PreparedResize {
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
    fn paneBoundsAt(self: *const Server, size: attachment.Size, sidebar_width: ?u16) layout.Rect {
        return self.paneBoundsWithLayout(size, sidebar_width, null);
    }

    fn paneBoundsWithLayout(self: *const Server, size: attachment.Size, sidebar_width: ?u16, candidate: ?*const layout.Tree) layout.Rect {
        const min_pane_width = 40;
        const full = layout.Rect{ .x = 0, .y = 0, .width = size.columns, .height = size.rows };
        const rail_width = sidebar_width orelse return full;
        if (rail_width > size.columns -| min_pane_width) return full;
        var reduced = full;
        reduced.x = rail_width;
        reduced.width -= rail_width;
        for (&self.session.windows, 0..) |*entry, id| {
            if (entry.*) |*window| {
                const tree = if (id == self.session.active_window) candidate orelse &window.tree else &window.tree;
                if (!tree.fits(reduced)) return full;
            }
        }
        return reduced;
    }

    fn paneBounds(self: *const Server) layout.Rect {
        return self.paneBoundsAt(self.size, self.ui.sidebar_width);
    }

    fn prepareRelayout(self: *Server, bounds: layout.Rect, size: attachment.Size, separators: *std.ArrayListUnmanaged(layout.Separator)) !void {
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
        if (self.ui.copy_owner == null or self.session.openCount() == 0) return;
        const rect = self.session.active().focusedRect() orelse return;
        self.ui.clampCopyCursor(rect);
    }

    fn relayoutAt(self: *Server, bounds: layout.Rect, size: attachment.Size, active_separators: *std.ArrayListUnmanaged(layout.Separator)) !void {
        for (&self.session.windows, 0..) |*maybe_window, index| {
            if (maybe_window.*) |*window| {
                var scratch: std.ArrayListUnmanaged(layout.Separator) = .empty;
                defer scratch.deinit(self.allocator);
                const separators = if (index == self.session.active_window) active_separators else &scratch;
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
        }
    }

    /// Builds one complete client presentation from durable session state.
    /// Callers use this for the first attach and after geometry changes.
    /// Everything one presentation transaction needs beyond the session tree.
    /// Overlay fields default to "no overlay"; `fromUi` derives them from the
    /// live modal state.
    pub const RenderOptions = struct {
        separator_color: u8,
        modal_theme: compositor.ModalTheme,
        /// Repaint every cell instead of only damaged rows.
        full: bool,
        rename: ?[]const u8 = null,
        scrolling: bool = false,
        scroll_offset: u64 = 0,
        copy_cursor: ?compositor.CopyCursor = null,
        picker: ?modal.PickerMode = null,
        session_details: bool = false,
        config: *const config_mod.Config,

        pub fn fromConfig(config: *const config_mod.Config, full: bool) RenderOptions {
            return .{
                .separator_color = config.pane_active_border,
                .config = config,
                .modal_theme = .{
                    .foreground = config.modal_foreground,
                    .background = config.modal_background,
                    .border = config.modal_border,
                    .accent = config.modal_accent,
                },
                .full = full,
            };
        }

        pub fn fromUi(config: *const config_mod.Config, session: *session_mod.Session, ui: *const UiState, full: bool) RenderOptions {
            var options = fromConfig(config, full);
            options.rename = if (ui.renaming) ui.rename_buffer[0..ui.rename_length] else null;
            options.scrolling = ui.copy_owner != null and std.meta.eql(ui.copy_owner, focusedRef(session));
            if (options.scrolling) {
                options.scroll_offset = ui.scroll_offset;
                options.copy_cursor = copyCursor(session, ui);
            }
            options.picker = ui.picker;
            options.session_details = ui.session_details;
            return options;
        }
    };

    const HintBuffer = struct {
        const picker = [_]config_mod.Action{ .picker_select, .picker_cancel, .picker_next, .picker_previous };
        const copy = [_]config_mod.Action{ .scroll_cancel, .scroll_select, .scroll_yank };
        const details = config_mod.Action.help_actions;
        const capacity = @max(picker.len, copy.len, details.len);
        names: [capacity][48]u8 = undefined, // Four aliases plus separators.
        hints: [capacity]compositor.BindingHint = undefined,

        fn format(self: *HintBuffer, config: *const config_mod.Config, mode: enum { picker, copy, details }) ![]const compositor.BindingHint {
            const actions: []const config_mod.Action = switch (mode) {
                .picker => &picker,
                .copy => &copy,
                .details => &details,
            };
            for (actions, 0..) |action, i| {
                const keys = if (mode == .details) try config.formatBinding(action, &self.names[i]) else try config.hintKey(action, &self.names[i]);
                self.hints[i] = .{ .keys = keys, .label = action.label() };
            }
            return self.hints[0..actions.len];
        }
    };

    const PickerRender = struct {
        items: [@max(session_mod.MaxWindows, paste_history.capacity, layout.Preset.all.len)]compositor.PickerItem = undefined,
        paste_previews: [paste_history.capacity][paste_history.preview_bytes]u8 = undefined,
        layout_labels: [max_pane_labels]compositor.PaneLabel = undefined,

        fn view(self: *PickerRender, server: *Server, mode: modal.PickerMode, size: compositor.ModalSize, bindings: []const compositor.BindingHint) !compositor.PickerView {
            var result: compositor.PickerView = .{ .size = size, .bindings = bindings, .items = &.{} };
            switch (mode) {
                .windows => |picker| {
                    result.query = picker.query.items;
                    for (picker.matches[0..picker.match_count], 0..) |id, index| {
                        const window = if (server.session.windows[id]) |*window| window else continue;
                        self.items[result.items.len] = .{ .id = id, .name = window.nameSlice(), .selected = index == picker.selected, .activity = window.activity() };
                        result.items = self.items[0 .. result.items.len + 1];
                    }
                },
                .pastes => |selected| {
                    const entries = server.session.paste_history.items();
                    result.title = "Paste history";
                    result.empty = "No saved pastes";
                    for (entries, 0..) |entry, index| {
                        self.items[index] = .{ .name = paste_history.preview(entry, &self.paste_previews[index]), .selected = index == selected };
                    }
                    result.items = self.items[0..entries.len];
                },
                .layouts => |selected| {
                    result.empty = "Split a pane to choose a layout";
                    result.preview = &.{};
                    if (server.session.active().paneCount() > 1) {
                        for (layout.Preset.all, 0..) |preset, index| {
                            self.items[index] = .{ .name = preset.label(), .selected = index == selected };
                        }
                        result.items = self.items[0..layout.Preset.all.len];
                        if (try server.layoutPreview(layout.Preset.all[selected], &self.layout_labels)) |labels| {
                            result.preview = labels;
                        } else {
                            result.status = "Layout does not fit this terminal";
                        }
                    }
                },
            }
            return result;
        }
    };

    fn layoutPreview(self: *Server, preset: layout.Preset, out: *[max_pane_labels]compositor.PaneLabel) !?[]const compositor.PaneLabel {
        const window = self.session.active();
        var tree = try preset.arrange(&window.tree, self.allocator);
        defer tree.deinit();
        const bounds = self.paneBoundsWithLayout(self.size, self.ui.sidebar_width, &tree);
        if (!tree.fits(bounds)) return null;
        if (window.paneCount() > out.len) return out[0..0];
        var rects: std.AutoHashMapUnmanaged(layout.PaneId, layout.Rect) = .empty;
        defer rects.deinit(self.allocator);
        var separators: std.ArrayListUnmanaged(layout.Separator) = .empty;
        defer separators.deinit(self.allocator);
        try tree.assignRects(bounds, &rects, &separators);
        var ids: [max_pane_labels]layout.PaneId = undefined;
        const panes = tree.panesInLayoutOrder(&ids);
        for (panes, 0..) |id, i| out[i] = .{ .key = pane_label.keys[i], .rect = rects.get(id).?, .focused = window.focused_pane == id };
        return out[0..panes.len];
    }

    pub fn render(self: *Server, options: RenderOptions) !void {
        const rename = options.rename;
        const full = options.full;
        var hints = HintBuffer{};
        var prefix: [10]u8 = undefined;
        var picker_render: PickerRender = .{};
        var scroll_status: ?compositor.ScrollStatus = null;
        if (options.scrolling) {
            const window = self.session.active();
            if (window.panes.get(window.focused_pane orelse return)) |pane| {
                if (pane.handle) |handle| {
                    if (handle.scrollbar()) |scrollbar| scroll_status = .{
                        .offset = options.scroll_offset,
                        .maximum = scrollbar.total -| scrollbar.visible_rows,
                    };
                }
            }
        }
        var label_items: [max_pane_labels]compositor.PaneLabel = undefined;
        const active_window = self.session.active();
        var terminal_memory_bytes: u64 = 0;
        var compressed_pages: u64 = 0;
        var pane_title_buf: [64]u8 = undefined;
        var pane_title: []const u8 = "";
        var status_buf: [192]u8 = undefined;
        var program_status_text: ?[]const u8 = null;
        if (options.session_details) {
            for (&self.session.windows) |*maybe_window| {
                if (maybe_window.*) |*window| {
                    var panes = window.panes.valueIterator();
                    while (panes.next()) |pane| {
                        if (pane.handle) |handle| {
                            if (handle.memoryUsage()) |mem| {
                                terminal_memory_bytes += mem.resident_bytes;
                                compressed_pages += mem.compressed_pages;
                            }
                        }
                    }
                }
            }
            if (active_window.focused_pane) |pane_id| {
                if (active_window.panes.get(pane_id)) |pane| {
                    if (pane.handle) |handle| {
                        pane_title = handle.title(&pane_title_buf);
                        const st = handle.programStatus();
                        if (st.active) {
                            program_status_text = formatProgramStatus(st, &status_buf);
                        }
                    }
                }
            }
        }
        const search_summary: pane_mod.SearchSummary = if (scroll_status != null and self.ui.copy_search != null) self.ui.copy_search.?.summary() else .{};
        const modal_size: compositor.ModalSize = .{
            .width = compositor.modalWidth(options.config.modal_width.resolve(self.size.columns, config_mod.Config.min_modal_width), self.size.columns),
            .height = if (options.config.modal_height) |height| height.resolve(self.size.rows, config_mod.Config.min_modal_height) else null,
        };
        var overlay: ?compositor.Overlay = if (rename) |name|
            .{ .rename = name }
        else if (scroll_status) |status|
            .{ .scroll = .{
                .offset = status.offset,
                .maximum = status.maximum,
                .cursor = options.copy_cursor,
                .search_query = if (self.ui.copy_search_editing or self.ui.copy_search_len != 0) self.ui.copy_search_query[0..self.ui.copy_search_len] else null,
                .search_editing = self.ui.copy_search_editing,
                .search_matches = search_summary.total_matches,
                .search_selected = search_summary.selected_index,
                .bindings = try hints.format(options.config, .copy),
            } }
        else if (options.picker) |value|
            .{ .picker = try picker_render.view(self, value, modal_size, try hints.format(options.config, .picker)) }
        else if (options.session_details)
            .{ .session_details = .{
                .size = modal_size,
                .active_window = self.session.active_window,
                .active_name = active_window.nameSlice(),
                .window_count = self.session.openCount(),
                .pane_count = active_window.panes.count(),
                .terminal_memory_bytes = terminal_memory_bytes,
                .compressed_pages = compressed_pages,
                .pane_title = pane_title,
                .program_status = program_status_text,
                .bindings = try hints.format(options.config, .details),
                .prefix = try config_mod.formatKey(options.config.prefix, &prefix),
                .diagnostics = if (self.diagnostics.any()) .{
                    .handshake_failures = self.diagnostics.handshake.count,
                    .handshake_error = self.diagnostics.handshake.last_error,
                    .pane_input_failures = self.diagnostics.pane_input.count,
                    .pane_input_error = self.diagnostics.pane_input.last_error,
                    .spawn_failures = self.diagnostics.spawn.count,
                    .spawn_error = self.diagnostics.spawn.last_error,
                } else null,
            } }
        else
            null;
        if (overlay == null and self.ui.labelsActive()) {
            const window = self.session.active();
            var label_count: usize = 0;
            for (self.ui.pane_labels[0..self.ui.pane_label_count]) |label| {
                const pane = window.panes.get(label.pane) orelse continue;
                const rect = window.visibleRect(label.pane, pane.rect) orelse continue;
                label_items[label_count] = .{ .key = label.key, .rect = rect, .focused = label.pane == window.focused_pane };
                label_count += 1;
            }
            const items = label_items[0..label_count];
            overlay = .{ .pane_labels = .{
                .items = items,
                .position = options.config.pane_label_position,
                .height = modal_size.height,
                .map = if (window.zoomed or label_count == window.paneCount())
                    pane_label.Map.init(items, modal_size.width, modal_size.height orelse self.size.rows)
                else
                    null,
            } };
        }
        if (overlay == null and self.ui.snapshot_notice_until_ms != null) {
            overlay = .{ .notice = if (self.ui.snapshot_notice_saved) "Session snapshot saved" else "Session snapshot failed" };
        }
        if (overlay == null and self.ui.notification_until_ms != null and self.ui.notification_len != 0) {
            overlay = .{ .notice = self.ui.notification_buffer[0..self.ui.notification_len] };
        }
        self.presentation.damage.clear();
        self.presentation.damage.merge(&self.presentation.overlay_damage);
        self.presentation.overlay_damage.clear();
        const bounds = self.paneBounds();
        var sidebar_items: [session_mod.MaxWindows]compositor.SidebarItem = undefined;
        const sidebar: ?compositor.SidebarView = if (bounds.x == 0 or active_window.zoomed) null else view: {
            var count: usize = 0;
            while (self.session.orderedId(count)) |id| : (count += 1) {
                const window = &self.session.windows[id].?;
                sidebar_items[count] = .{
                    .values = .{
                        .window_index = id,
                        .window_name = window.nameSlice(),
                        .pane_count = @intCast(window.paneCount()),
                        .active_pane_id = window.focused_pane,
                    },
                    .selected = id == self.session.active_window,
                    .activity = window.activity(),
                };
            }
            break :view .{
                .rect = .{ .x = 0, .y = 0, .width = bounds.x, .height = bounds.height },
                .items = sidebar_items[0..count],
                .format = &options.config.sidebar_format,
            };
        };
        const now_ms = monotonicMilliseconds();
        if (self.presentation.sidebar_dirty) {
            if (sidebar) |view| self.presentation.damage.markRange(view.rect.y, view.rect.height);
            self.presentation.sidebar_dirty = false;
        }
        try compositor.compose(self.session.active(), self.presentation.separators.items, options.separator_color, options.modal_theme, sidebar, overlay, &self.presentation.desired, &self.presentation.damage, &self.presentation.overlay_damage, full, now_ms);
        const previous_images = self.presentation.images;
        const scene = try compositor.composeImages(self.session.active(), self.size, &self.presentation.overlay_damage, if (full) &.{} else &previous_images, now_ms);
        self.presentation.render_bytes.clearRetainingCapacity();
        self.presentation.render_start = 0;
        // Wrap outer presentation transactions in DEC synchronized output
        // (mode 2026) so capable terminals commit cell diffs and cursor
        // updates atomically without flicker. Terminals that do not support
        // private mode 2026 safely ignore it.
        try self.presentation.render_bytes.appendSlice(self.allocator, "\x1b[?2026h");
        if (full) try ansi.fullRedraw(self.allocator, &self.presentation.desired, &self.presentation.render_bytes) else try ansi.presentDamaged(self.allocator, &self.presentation.presented, &self.presentation.desired, &self.presentation.damage, &self.presentation.render_bytes);
        const next_images = try kitty_output.append(self.allocator, &self.presentation.render_bytes, previous_images, &scene, self.size, full);
        const name_bytes = @max(window_mod.NameMax, @sizeOf(@FieldType(journal.Event.Detail.Name, "bytes")));
        var title_text: [text_fmt.Format.maxExpandedBytes(name_bytes)]u8 = undefined;
        const title = ansi.Title.fromText(try options.config.terminal_title_format.expand(.{
            .window_index = self.session.active_window,
            .window_name = active_window.nameSlice(),
            .session_name = self.session.nameSlice(),
        }, &title_text));
        const unchanged_title = if (self.presentation.title) |previous| std.mem.eql(u8, previous.slice(), title.slice()) else false;
        if (!unchanged_title) {
            try title.append(self.allocator, &self.presentation.render_bytes);
            self.presentation.title = title;
        }
        if (rename) |name| {
            var sequence: [48]u8 = undefined;
            const bytes = try std.fmt.bufPrint(&sequence, "\x1b[2 q\x1b[?25h\x1b[{d};{d}H", .{
                self.presentation.desired.height,
                compositor.renameCursorX(name.len, self.presentation.desired.width) + 1,
            });
            try self.presentation.render_bytes.appendSlice(self.allocator, bytes);
        } else if (if (overlay) |value| value.hidesCursor() else false) {
            try self.presentation.render_bytes.appendSlice(self.allocator, "\x1b[?25l");
        } else try queueCursor(self.allocator, &self.session, &self.presentation.render_bytes);
        const enable_paste = self.bracketedPasteTarget(monotonicMilliseconds()) != null;
        if (enable_paste != self.presentation.bracketed_paste_enabled) {
            try self.presentation.render_bytes.appendSlice(self.allocator, if (enable_paste) bracketed_paste.enable else bracketed_paste.disable);
        }
        try self.presentation.render_bytes.appendSlice(self.allocator, "\x1b[?2026l");
        if (self.ui.pending_bell) {
            try self.presentation.render_bytes.append(self.allocator, 0x07);
            self.ui.pending_bell = false;
        }
        try self.queueOutputChunk();
        self.presentation.bracketed_paste_enabled = enable_paste;
        try self.presentation.presented.copyDamagedFrom(&self.presentation.desired, &self.presentation.damage);
        self.presentation.images = next_images;
    }

    /// Runs all live mux work for an in-process attachment. Terminal setup and
    /// restoration are deliberately outside this loop in runtime.
    pub fn run(self: *Server, shell: [*:0]const u8, disconnect_policy: DisconnectPolicy) !void {
        return self.runWithListener(shell, disconnect_policy, null, null);
    }

    /// Runs live mux work while polling a Unix listener, pending handshake,
    /// active client, and every pane PTY in one poll set. This is also the
    /// daemon entry point; a null listener retains the in-process client mode.
    pub fn runWithListener(self: *Server, shell: [*:0]const u8, disconnect_policy: DisconnectPolicy, listener: ?*transport.Listener, stop_requested: ?*const std.atomic.Value(bool)) !void {
        const config = config_mod.load();
        const context = InputContext{
            .config = &config,
            .shell = config.shell(shell),
            .command = config.command(),
            .disconnect_policy = disconnect_policy,
        };
        self.launch_shell = context.shell;
        self.launch_command = context.command;
        defer {
            self.launch_shell = null;
            self.launch_command = null;
        }
        const session = &self.session;
        const attachment_slot = &self.attachment;
        if (session.openCount() == 0) {
            const first_window = try createWindow(session, context.shell, context.command, self.size, "main", self.sessionId());
            try session.selectWindow(first_window);
            _ = self.notifyLifecycle(.{ .checkpoint = true, .registry = true });
        }
        // A recovered checkpoint restores yam's tree and panes, but never the
        // former processes. Give each restored pane a fresh shell before it
        // enters the ordinary PTY poll loop.
        try self.spawnMissingPanes(context.shell);
        try self.relayout();
        if (attachment_slot.attached()) {
            try self.recordClientEvent(.client_attached, .{}, .none);
            try self.render(RenderOptions.fromConfig(&config, true));
            self.presentation.frame_dirty = false;
            self.last_render_ms = 0;
        }

        // A delete response is the sole terminal acknowledgement that must
        // outlive deletion itself; keep polling until the requester's bounded
        // reply has been accepted by its socket kernel buffer.
        while ((stop_requested == null or !stop_requested.?.load(.acquire)) and (!self.shouldStop() or (self.delete_ack_on_attachment and self.presentation.output.pending() != 0) or self.pending_control != null)) {
            const poll_set = try self.buildPollSet(listener);
            const poll_fds = &self.poll_fds;

            const poll_result = c.poll(@ptrCast(poll_fds.items.ptr), @intCast(poll_fds.items.len), self.pollTimeout());
            if (poll_result < 0) continue;
            if (self.lifecycle_context) |ctx| if (self.lifecycle_retry_callback) |callback| callback(ctx);
            const now_ms = monotonicMilliseconds();
            if (poll_result == 0 and !self.activeFrameReady() and self.presentation.output.pending() == 0) self.stepIdleCompression(now_ms);
            self.expireRepeat(now_ms);
            var effects = InputEffects{ .redraw = self.expireSnapshotNotice(now_ms) or self.expireNotification(now_ms) };
            if (self.expireRenderHolds(now_ms)) effects.redraw = true;

            self.serviceListener(listener, poll_set);
            const original_window_count = session.order_len;
            // Observe ready pane mode changes before routing a framed paste.
            if (self.drainPanes(now_ms)) effects.redraw = true;

            if (poll_set.attachment.input) |input_index| {
                // One frame per turn bounds socket work under load. A
                // complete suffix schedules a fresh nonblocking poll so
                // listener, PTY and presentation work still get a turn.
                const input_ready = (poll_fds.items[input_index].revents & transport.read_poll_events) != 0 or
                    self.activeFrameReady();
                if (input_ready) {
                    var raw_input: [4096]u8 = undefined;
                    var socket_input: ?[]const u8 = null;
                    const input: []const u8 = if (self.socket_client != null) input: {
                        socket_input = try self.advanceSocket();
                        break :input socket_input orelse &.{};
                    } else input: {
                        const client = attachment_slot.value orelse break :input &.{};
                        const count = c.read(client.input_fd, &raw_input, raw_input.len);
                        if (count <= 0) {
                            try self.clientDisconnected(disconnect_policy == .retain_session);
                            if (self.shouldStop()) break;
                            continue;
                        }
                        break :input raw_input[0..@intCast(count)];
                    };
                    try self.handleTerminalInput(&context, input, now_ms, &effects);
                    // Prefix detach clears the active receive buffer as part
                    // of closing the socket, so only consume a still-live
                    // input envelope.
                    if (socket_input) |bytes| if (self.socket_client != null) self.consumeSocketInput(bytes);
                }
            }

            if (self.terminal_input.expireKeys(now_ms)) |keys| {
                try self.handleInput(&context, self.appearance_input.flush(), &effects);
                if (attachment_slot.attached()) try self.handleInput(&context, keys, &effects);
            }
            if (self.appearance_input.deadline) |deadline| {
                if (now_ms >= deadline) try self.handleInput(&context, self.appearance_input.flush(), &effects);
            }
            if (self.appearance_probe.take(now_ms)) |appearance| self.applyAppearance(appearance);

            // Input can detach the client, so output readiness from the same
            // poll snapshot is handled afterward and only for a still-current
            // attachment. A socket uses one combined poll entry for both.
            if (poll_set.attachment.output) |index| {
                if (attachment_slot.value) |client| {
                    const events = poll_fds.items[index].revents;
                    if ((events & (c.POLLHUP | c.POLLERR | c.POLLNVAL)) != 0) {
                        // For a socket, the input path owns EOF. Keep later
                        // frames readable even when this poll reports HUP.
                        if (self.socket_client == null) try self.clientDisconnected(disconnect_policy == .retain_session);
                    } else if ((events & c.POLLOUT) != 0) {
                        const sink: output_queue.Queue.Sink = if (self.socket_client) |*socket| .{ .socket = socket } else .{ .terminal = client.output_fd };
                        _ = self.presentation.output.flush(sink) catch {
                            try self.clientDisconnected(disconnect_policy == .retain_session);
                        };
                    }
                }
            }

            if (try self.drainPaneEffects(now_ms)) effects.redraw = true;
            try self.reapExitedPanes(now_ms, &effects);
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

            // Socket dimensions are authoritative attach/resize frame data.
            // A Unix socket is not a TTY, so querying it would fail and must
            // never overwrite the retained client geometry with the daemon's
            // initial fallback size.
            const new_size = if (attachment_slot.value) |client|
                if (self.socket_client == null) attachment.terminalSize(client.resize_fd, client.graphics_mode) catch self.size else self.size
            else
                self.size;
            const geometry_resized = try self.resize(new_size);
            if (geometry_resized) effects.layout_changed = true;
            // A resize prepares the current tree at its new geometry before
            // committing. Other tree mutations still require an ordinary
            // relayout before composing this presentation transaction.
            if (effects.layout_changed) {
                if (!geometry_resized) try self.relayout();
                effects.redraw = true;
                self.presentation.full_redraw_pending = true;
            }
            // A detached daemon keeps draining PTYs but has no outer terminal to
            // present to. Discard presentation dirtiness so it cannot turn into a
            // render-interval busy loop or a stale output queue.
            const paste_mode_changed = self.presentation.bracketed_paste_enabled != (self.bracketedPasteTarget(now_ms) != null);
            self.presentation.frame_dirty = attachment_slot.attached() and (self.presentation.frame_dirty or effects.redraw or paste_mode_changed);
            // Each completed output slice makes room for one more before
            // considering a newer semantic presentation.
            try self.queueOutputChunk();

            // Present immediately after idle, then coalesce continuous changes into
            // at most one complete transaction per interval. This is a rate ceiling
            // under load, not a fixed-rate renderer.
            // The terminal stream is ordered and cannot retract bytes already
            // accepted by the kernel. Keep only one complete transaction in
            // flight; while it drains, retain the newest semantic frame instead
            // of queueing stale intermediate scroll states.
            if (session.openCount() != 0 and self.presentationDue()) {
                const full = self.presentation.full_redraw_pending or attachment_slot.takeRedraw();
                self.render(RenderOptions.fromUi(&config, session, &self.ui, full)) catch |err| switch (err) {
                    error.Backpressure, error.MessageTooLarge => try self.detach(),
                    else => return err,
                };
                self.presentation.full_redraw_pending = false;
                self.markPresentedNow();
            }
        }
        // A client detach is distinct from deletion. The current in-process
        // wrapper still tears down its in-memory state after returning, but it
        // must not forge a deletion event; the daemon will retain it. Explicit
        // deletion and last-window shutdown emit this event.
        if (session.openCount() == 0 and !self.delete_requested) try session.record(.session_deleted, .{}, .none);
    }

    /// Poll-set indices for one loop turn. Pane PTY entries carry a
    /// `PollTarget`; the listener, pending handshake, and client carry null.
    const PollSet = struct {
        listener: ?usize,
        pending: ?usize,
        control: ?usize,
        attachment: AttachmentPoll,
    };

    fn buildPollSet(self: *Server, listener: ?*transport.Listener) !PollSet {
        const allocator = self.allocator;
        self.resetPollSet();
        const poll_fds = &self.poll_fds;
        const targets = &self.poll_targets;
        // Do not accept another connection while a handshake or control reply
        // is in flight: let concurrent peers wait in the kernel listen backlog
        // for a fraction of a millisecond instead of rejecting with ControlBusy.
        const listener_index: ?usize = if (self.pending_attachment == null and self.pending_control == null)
            if (listener) |value| index: {
                try poll_fds.append(allocator, .{ .fd = value.fd(), .events = c.POLLIN, .revents = 0 });
                try targets.append(allocator, null);
                break :index poll_fds.items.len - 1;
            } else null
        else
            null;
        const pending_index: ?usize = if (self.pending_attachment) |pending| index: {
            try poll_fds.append(allocator, .{ .fd = pending.connection.fd(), .events = c.POLLIN, .revents = 0 });
            try targets.append(allocator, null);
            break :index poll_fds.items.len - 1;
        } else null;
        const control_index: ?usize = if (self.pending_control) |pending| index: {
            try poll_fds.append(allocator, .{ .fd = pending.connection.fd(), .events = c.POLLOUT, .revents = 0 });
            try targets.append(allocator, null);
            break :index poll_fds.items.len - 1;
        } else null;
        const attachment_poll = try self.registerAttachmentPoll();
        for (&self.session.windows, 0..) |*maybe_window, window_index| {
            if (maybe_window.*) |*window| {
                var iterator = window.panes.iterator();
                while (iterator.next()) |entry| {
                    const handle = entry.value_ptr.handle orelse continue;
                    if (handle.fd() < 0) continue;
                    const events: c_short = @intCast(c.POLLIN | if (entry.value_ptr.inputPending()) c.POLLOUT else 0);
                    try poll_fds.append(allocator, .{ .fd = handle.fd(), .events = events, .revents = 0 });
                    try targets.append(allocator, .{ .window = @intCast(window_index), .pane = entry.key_ptr.* });
                }
            }
        }
        return .{ .listener = listener_index, .pending = pending_index, .control = control_index, .attachment = attachment_poll };
    }

    /// Accepts a new candidate, advances an in-progress handshake, and expires
    /// a stalled one. Failures are tolerated and recorded in diagnostics.
    fn serviceListener(self: *Server, listener: ?*transport.Listener, poll_set: PollSet) void {
        const poll_fds = self.poll_fds.items;
        if (poll_set.listener) |index| {
            if ((poll_fds[index].revents & c.POLLIN) != 0) {
                _ = self.acceptPending(listener.?) catch |err| self.diagnostics.handshake.record(err);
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

    /// Flushes pending pane input and drains ready PTY output under a shared
    /// byte budget. Redraw on active output or visible activity changes.
    fn drainPanes(self: *Server, now_ms: u64) bool {
        var redraw = false;
        const window_picker_open = if (self.ui.picker) |picker| picker == .windows else false;
        const show_activity = self.attachment.attached() and (window_picker_open or
            (self.session.openCount() != 0 and self.ui.sidebar_width != null and
                !self.session.active().zoomed and self.paneBounds().x != 0));
        // Avoid a busy pane monopolizing the event loop. Remaining PTY bytes
        // stay readable and are picked up by the next poll turn.
        var drain_budget: usize = 256 * 1024;
        for (self.poll_fds.items, self.poll_targets.items) |poll_fd, maybe_target| {
            if (poll_fd.revents == 0) continue;
            const target: PollTarget = maybe_target orelse continue;
            const window = &(self.session.windows[target.window] orelse continue);
            const pane = window.panes.getPtr(target.pane) orelse continue;
            const handle = pane.handle orelse continue;
            if (handle.fd() != poll_fd.fd) continue;
            if ((poll_fd.revents & c.POLLOUT) != 0) _ = handle.flushInput() catch |err| {
                self.diagnostics.pane_input.record(err);
                handle.input.discard();
            };
            if (drain_budget == 0 or (poll_fd.revents & transport.read_poll_events) == 0) continue;
            // One bounded VT write per pane per poll turn gives stdin and
            // other panes a scheduling point even while a command floods us.
            const active = target.window == self.session.active_window;
            const previous = if (!redraw and !active and show_activity) handle.programStatus().activity() else null;
            const drained = handle.drain();
            switch (drained) {
                .bytes => |count| {
                    drain_budget -= @min(count, drain_budget);
                    pane.updateRenderHold(now_ms);
                    if (active or (previous != null and previous.? != handle.programStatus().activity())) redraw = true;
                },
                .eof, .failed => if (pane.run) |*execution| {
                    execution.output = if (drained == .eof) .eof else .failed;
                    pane.render_hold = .off;
                    handle.closePty();
                    if (std.meta.eql(self.paste_target, @as(?pane_mod.LiveRef, handle.live_ref))) self.paste_target = null;
                    if (active or (previous != null and previous.? != handle.programStatus().activity())) redraw = true;
                },
                .would_block => {},
            }
        }
        return redraw;
    }

    /// Consume edge-triggered pane effects captured by libghostty callbacks
    /// (BEL, desktop notifications, and OSC 52/5522 clipboard writes).
    fn drainPaneEffects(self: *Server, now_ms: u64) !bool {
        var redraw = false;
        var clip_buf: [64 * 1024]u8 = undefined;
        for (&self.session.windows) |*maybe_window| {
            if (maybe_window.*) |*window| {
                var panes = window.panes.valueIterator();
                while (panes.next()) |pane| {
                    const handle = pane.handle orelse continue;
                    if (handle.takeReplyError()) |err| self.diagnostics.pane_input.record(err);
                    if (handle.takeBell()) {
                        self.ui.pending_bell = true;
                        redraw = true;
                    }
                    if (handle.takeNotification()) |note| {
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
                            if (self.ui.picker) |*picker| if (picker.* == .pastes) {
                                // Preserve selection as new entries arrive; never
                                // substitute a different paste if it was evicted.
                                if (had_entries) if (picker.pastes) |index| {
                                    picker.pastes = if (index + 1 < history.len) index + 1 else null;
                                };
                                redraw = true;
                            };
                        }
                    }
                }
            }
        }
        return redraw;
    }

    /// Run at most one bounded incremental scrollback compression step across
    /// quiet panes on an idle poll turn.
    fn stepIdleCompression(self: *Server, now_ms: u64) void {
        for (&self.session.windows) |*maybe_window| {
            if (maybe_window.*) |*window| {
                var panes = window.panes.valueIterator();
                while (panes.next()) |pane| {
                    if (pane.stepIdleCompression(now_ms)) return;
                }
            }
        }
    }

    /// Ordinary shells close on exit. Direct runs retain the terminal and
    /// waitpid result independently of the remaining PTY output.
    fn reapExitedPanes(self: *Server, now_ms: u64, effects: *InputEffects) !void {
        const session = &self.session;
        self.resetClosedPanes();
        const closed = &self.closed_panes;
        for (&session.windows, 0..) |*maybe_window, window_index| {
            if (maybe_window.*) |*window| {
                var iterator = window.panes.iterator();
                while (iterator.next()) |entry| {
                    const pane = entry.value_ptr;
                    const handle = pane.handle orelse continue;
                    if (pane.run) |*execution| {
                        // Hold the exited leader's PID while workers still
                        // own the slave. Closing the pane can then signal
                        // the original group, never a recycled numeric PID.
                        if (execution.exit == null) {
                            execution.exit = handle.observeExit() orelse continue;
                            handle.input.discard();
                            _ = self.invalidatePaneInput(handle);
                            effects.redraw = true;
                        }
                        // Some systems revoke the slave at leader exit even
                        // when another group member has it open. End the group
                        // before reaping the leader, including on that path.
                        if (execution.output != .open and handle.pid() > 0) handle.finishObserved();
                    } else if (handle.reap() != null) {
                        if (self.invalidatePaneInput(handle)) effects.redraw = true;
                        try closed.append(self.allocator, .{ .window = @intCast(window_index), .pane = entry.key_ptr.* });
                    }
                }
            }
        }
        for (closed.items) |target| {
            const window = &session.windows[target.window].?;
            session.closePane(target.window, target.pane, true, self.beforePaneDestroy()) catch |err| switch (err) {
                error.JournalLimitReached => {
                    // The process is already gone. Keep its terminal and the
                    // committed layout, but release the PTY and stop polling
                    // or accepting input for this pane. Only delete can use
                    // the remaining journal reserve.
                    const pane = window.panes.getPtr(target.pane).?;
                    pane.render_hold = .off;
                    pane.handle.?.closePty();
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
    /// per `runWithListener`, never per byte or per frame.
    pub const InputContext = struct {
        config: *const config_mod.Config,
        shell: [*:0]const u8,
        command: ?[*:0]const u8,
        disconnect_policy: DisconnectPolicy,
    };

    /// What the loop must do after a batch of input. Handlers only ever set
    /// flags; the loop decides when to relayout and present.
    pub const InputEffects = struct {
        redraw: bool = false,
        layout_changed: bool = false,
        snapshot_requested: bool = false,
    };

    /// A validated session mutation independent of its caller. Prefix input
    /// and local control frames both resolve into this closed vocabulary;
    /// terminal presentation is a consequence, never part of the command.
    const Intent = union(enum) {
        split: struct { direction: layout.SplitDirection, command: ?[*:0]const u8 = null, cwd: ?[*:0]const u8 = null },
        window_create: []const u8,
        window_select: session_mod.WindowId,
        window_rename: []const u8,
        window_close: session_mod.WindowId,
        pane_send_keys: []const u8,
        pane_focus: layout.PaneId,
        pane_close: layout.PaneId,
        pane_resize: struct { direction: window_mod.Direction, amount: u16, pane: ?layout.PaneId = null },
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

    const IntentResult = struct { window_id: session_mod.WindowId, pane_id: layout.PaneId, effects: MutationEffects };

    /// Retry replies name the affected target, not incidental post-command
    /// selection. Closures return the closed window and a no-pane sentinel.
    fn retryOutcome(self: *Server, request: protocol.Control, intent: Intent, target: u16) !@import("request_receipt.zig").Outcome {
        var window = target;
        const pane: u32 = switch (intent) {
            .split => self.session.windows[target].?.tree.next_pane_id,
            .window_create => value: {
                window = try self.session.availableWindow();
                break :value 0;
            },
            .window_select => |id| value: {
                window = id;
                break :value self.session.windows[id].?.focused_pane orelse return error.PaneNotFound;
            },
            .pane_focus => |id| id,
            .pane_resize => |change| change.pane orelse self.session.windows[target].?.focused_pane orelse return error.PaneNotFound,
            .pane_close, .window_close => std.math.maxInt(u32),
            .window_rename => self.session.windows[target].?.focused_pane orelse return error.PaneNotFound,
            else => return error.RequestUnsupported,
        };
        return .{ .operation = request.operation, .window_id = window, .pane_id = pane };
    }

    fn executeIntent(self: *Server, shell: [*:0]const u8, command: ?[*:0]const u8, intent: Intent) !IntentResult {
        const effects: MutationEffects = switch (intent) {
            .split => |split| changed: {
                if (!try self.splitFocusedPaneWithLaunch(shell, split.direction, split.command orelse command, split.cwd)) return error.ControlFailed;
                break :changed .layout_and_labels;
            },
            .window_create => |name| changed: {
                const bounds = self.paneBounds();
                const id = try createWindow(&self.session, shell, command, .{ .columns = bounds.width, .rows = bounds.height }, name, self.sessionId());
                var panes = self.session.windows[id].?.panes.valueIterator();
                while (panes.next()) |pane| if (pane.handle) |handle| handle.setAppearance(self.appearance);
                break :changed .layout;
            },
            .window_select => |id| changed: {
                const previous = self.session.active_window;
                try self.session.selectWindow(id);
                break :changed if (previous != self.session.active_window) .layout else .{};
            },
            .window_rename => |name| changed: {
                try setWindowName(&self.session, name);
                break :changed .redraw;
            },
            .window_close => |id| changed: {
                try self.session.closeWindow(id, self.beforePaneDestroy());
                break :changed .layout_and_labels;
            },
            .pane_send_keys => |bytes| input: {
                try writeFocused(&self.session, bytes);
                // The PTY poll path will dirty the frame if output arrives.
                break :input .{};
            },
            .pane_focus => |pane_id| changed: {
                const window = self.session.active();
                if (!window.panes.contains(pane_id)) return error.PaneNotFound;
                if (window.focused_pane != pane_id) {
                    try self.session.record(.pane_focused, .{ .window = self.session.active_window, .pane = pane_id }, .none);
                    window.focused_pane = pane_id;
                    break :changed if (window.zoomed) .layout_and_labels else .redraw_and_labels;
                }
                break :changed .{};
            },
            .pane_resize => |change| changed: {
                const window = self.session.active();
                const pane = change.pane orelse window.focused_pane orelse return error.PaneNotFound;
                if (!try self.session.resizePane(pane, change.direction, self.paneBounds(), change.amount)) return error.InvalidResize;
                break :changed .layout;
            },
            .pane_close => |pane_id| changed: {
                try self.session.closePane(self.session.active_window, pane_id, false, self.beforePaneDestroy());
                break :changed .layout_and_labels;
            },
            .session_detach => detached: {
                try self.detach(); // Publishes the attachment change itself.
                break :detached .{};
            },
        };
        return self.intentResult(effects);
    }

    fn intentResult(self: *const Server, effects: MutationEffects) IntentResult {
        return .{
            .window_id = self.session.active_window,
            .pane_id = if (self.session.windows[self.session.active_window]) |window| window.focused_pane orelse std.math.maxInt(layout.PaneId) else std.math.maxInt(layout.PaneId),
            .effects = effects,
        };
    }

    fn cancelCopyMode(self: *Server) void {
        const owner = self.ui.copy_owner orelse return;
        if (self.resolveLivePane(owner, .retained)) |target| {
            exitCopyMode(&self.ui, self.session.windows[target.window].?.panes.get(target.pane).?.handle.?);
        } else {
            self.ui.clearCopyMode();
        }
    }

    /// Check committed focus only: control request routing can temporarily
    /// select another pane without changing the attached client's focus.
    fn reconcileInputFocus(self: *Server) bool {
        if (self.ui.copy_owner == null and self.paste_target == null) return false;
        const focused = focusedRef(&self.session);
        // Keep decoding through the closing marker even after canceling the
        // destination. The old paste body must never become ordinary keys.
        if (self.paste_target != null and !std.meta.eql(self.paste_target, focused)) self.paste_target = null;
        if (self.ui.copy_owner == null or std.meta.eql(self.ui.copy_owner, focused)) return false;
        self.cancelCopyMode();
        return true;
    }

    fn invalidatePaneInput(self: *Server, handle: pane_mod.Handle) bool {
        const ref: ?pane_mod.LiveRef = handle.live_ref;
        if (std.meta.eql(self.paste_target, ref)) self.paste_target = null;
        if (!std.meta.eql(self.ui.copy_owner, ref)) return false;
        exitCopyMode(&self.ui, handle);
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
        if (ui.copy_owner != null or ui.renaming or ui.picker != null or ui.session_details or
            ui.labelsActive() or ui.prefix_pending or ui.repeatActive(now_ms)) return null;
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
                    if (self.shouldStop() or !self.attachment.attached()) break;
                    self.paste_target = self.bracketedPasteTarget(now_ms);
                    self.ui.prefix_pending = false;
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
            if (self.shouldStop() or !self.attachment.attached()) break;
        }
    }

    fn handleTerminalKeys(self: *Server, context: *const InputContext, keys: []const u8, now_ms: u64, effects: *InputEffects) !void {
        if (self.socket_client == null) return self.handleInput(context, keys, effects);
        var input = keys;
        while (self.appearance_input.next(&input, now_ms)) |event| {
            switch (event) {
                .keys => |ordinary| try self.handleInput(context, ordinary, effects),
                .report => |report| self.appearance_probe.receive(report),
            }
            if (self.shouldStop() or !self.attachment.attached()) break;
        }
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
        const window = self.session.active();
        const pane = window.panes.get(window.focused_pane orelse return) orelse return;
        const handle = pane.handle orelse return;
        const encoded = try handle.encodePaste(self.allocator, text);
        defer self.allocator.free(encoded);
        writeFocused(&self.session, encoded) catch |err| switch (err) {
            // Don't send a partial paste or terminate the session for a full queue.
            error.PaneInputBackpressure => self.showNotice("Paste exceeds available pane input space", now_ms, effects),
            else => try self.reportInteractiveFailure(err, now_ms, effects),
        };
    }

    fn writeInteractive(self: *Server, bytes: []const u8, now_ms: u64, effects: *InputEffects) !void {
        writeFocused(&self.session, bytes) catch |err| switch (err) {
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
            if (self.ui.labelsActive()) {
                self.handleLabelByte(config, byte, effects) catch |err| try self.reportInteractiveFailure(err, now_ms, effects);
            } else if (self.ui.picker != null) {
                self.handlePickerByte(config, byte, now_ms, effects) catch |err| try self.reportInteractiveFailure(err, now_ms, effects);
            } else if (self.ui.session_details) {
                self.handleSessionDetailsByte(config, byte, effects);
            } else if (self.ui.renaming) {
                self.handleRenameByte(config, byte, effects) catch |err| try self.reportInteractiveFailure(err, now_ms, effects);
            } else if (self.ui.copy_owner != null) {
                try self.handleCopyModeByte(config, byte, effects);
            } else if (self.handleRepeatByte(config, byte, now_ms, effects) catch |err| consumed: {
                try self.reportInteractiveFailure(err, now_ms, effects);
                break :consumed true;
            }) {
                // Consumed by an active repeat table.
            } else if (!self.ui.prefix_pending) {
                if (byte == config.prefix) {
                    self.ui.prefix_pending = true;
                } else {
                    // Forward the longest ordinary run as one PTY write and
                    // one accepted-input event. A paste must not become
                    // thousands of writes, file opens, clock reads, and
                    // journal entries.
                    const start = byte_index - 1;
                    byte_index = ordinaryInputEnd(input, byte_index, config.prefix);
                    try self.writeInteractive(input[start..byte_index], now_ms, effects);
                }
            } else {
                self.ui.prefix_pending = false;
                self.handlePrefixCommand(context, byte, now_ms, effects) catch |err| try self.reportInteractiveFailure(err, now_ms, effects);
                if (self.shouldStop() or !self.attachment.attached()) break;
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
            const window = session.active();
            if (window.panes.contains(pane_id)) {
                const previous = window.focused_pane;
                if (previous != pane_id) try session.record(.pane_focused, .{ .window = session.active_window, .pane = pane_id }, .none);
                window.focused_pane = pane_id;
            }
        }
        effects.redraw = true;
    }

    fn handlePickerByte(self: *Server, config: *const config_mod.Config, byte: u8, now_ms: u64, effects: *InputEffects) !void {
        const session = &self.session;
        const picker = &self.ui.picker.?;
        const delta: i32 = if (config.matches(.picker_next, byte)) 1 else if (config.matches(.picker_previous, byte)) -1 else 0;
        effects.redraw = true;
        if (config.matches(.picker_cancel, byte)) {
            self.ui.closePicker();
        } else if (config.matches(.picker_select, byte)) {
            switch (picker.*) {
                .windows => |*windows| {
                    windows.refresh(session);
                    if (windows.selectedId()) |id| {
                        self.ui.closePicker();
                        try session.selectWindow(id);
                        effects.layout_changed = true;
                    }
                },
                .pastes => |selected| {
                    const index = selected orelse return;
                    const entries = session.paste_history.items();
                    if (index >= entries.len) return;
                    self.ui.closePicker();
                    try self.pasteFocused(entries[index], now_ms, effects);
                },
                .layouts => |index| {
                    if (session.active().paneCount() < 2) return;
                    const bounds = self.paneBoundsAt(self.size, null);
                    self.ui.closePicker();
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
        if (byte == config.prefix or config.matches(.session_details, byte) or config.matches(.picker_cancel, byte)) self.ui.session_details = false;
        effects.redraw = true;
    }

    fn handleRenameByte(self: *Server, config: *const config_mod.Config, byte: u8, effects: *InputEffects) !void {
        const ui = &self.ui;
        if (config.matches(.rename_accept, byte)) {
            // Dismiss the modal so a rejected commit's notice can be shown.
            ui.renaming = false;
            try setWindowName(&self.session, ui.rename_buffer[0..ui.rename_length]);
            // A checkpoint records window names as mux metadata.
            effects.layout_changed = true;
        } else if (config.matches(.rename_cancel, byte)) {
            ui.renaming = false;
        } else if (config.matches(.rename_backspace, byte) and ui.rename_length > 0) {
            ui.rename_length -= 1;
        } else if (isPrintable(byte) and ui.rename_length < ui.rename_buffer.len - 1) {
            ui.rename_buffer[ui.rename_length] = byte;
            ui.rename_length += 1;
        }
        effects.redraw = true;
    }

    /// Copy mode owns a logical cursor inside the focused pane's viewport,
    /// durable tracked selection anchors, OSC 133 prompt jumps, and
    /// incremental scrollback search.
    fn handleCopyModeByte(self: *Server, config: *const config_mod.Config, byte: u8, effects: *InputEffects) !void {
        const session = &self.session;
        const ui = &self.ui;
        const window = session.active();
        const pane = window.panes.get(window.focused_pane orelse return) orelse return;
        const handle = pane.handle orelse return;
        const previous_offset = ui.scroll_offset;
        const rect = window.focusedRect() orelse return;
        const height = rect.height;
        const width = rect.width;

        if (ui.copy_search_editing) {
            if (byte == 0x1b or byte == '\r' or byte == '\n') {
                ui.copy_search_editing = false;
            } else if (byte == 0x7f or byte == 0x08) {
                if (ui.copy_search_len != 0) ui.copy_search_len -= 1;
                try updateCopySearch(ui, handle);
            } else if (isPrintable(byte) and ui.copy_search_len < ui.copy_search_query.len) {
                ui.copy_search_query[ui.copy_search_len] = byte;
                ui.copy_search_len += 1;
                try updateCopySearch(ui, handle);
            }
            if (ui.scroll_offset != previous_offset) try self.recordClientEvent(.pane_scrolled, .{ .window = session.active_window, .pane = window.focused_pane }, .{ .scroll_offset = ui.scroll_offset });
            effects.redraw = true;
            return;
        }

        if (ui.copy_g_pending) {
            ui.copy_g_pending = false;
            if (config.matches(.scroll_word_end, byte)) {
                copyWordBackward(handle, ui, width, height, true);
            } else {
                ui.scroll_offset = handle.scrollTop();
                ui.copy_cursor_y = 0;
            }
        } else if (byte == '/') {
            ui.clearCopyAnchor();
            if (ui.copy_search == null) ui.copy_search = try pane_mod.Search.init(handle);
            ui.copy_search_len = 0;
            ui.copy_search_editing = true;
            try updateCopySearch(ui, handle);
        } else if (byte == 'n' or byte == 'N') {
            if (ui.copy_search) |*search| {
                const moved = if (byte == 'n') try search.selectNext() else try search.selectPrev();
                if (moved) {
                    if (handle.scrollbar()) |sb| ui.scroll_offset = sb.offset;
                    if (search.selectedMatch()) |match| try handle.installSelection(match);
                }
            }
        } else if (byte == '[') {
            ui.scroll_offset = handle.scrollPrompt(-1);
        } else if (byte == ']') {
            ui.scroll_offset = handle.scrollPrompt(1);
        } else if (config.matches(.scroll_select, byte)) {
            if (ui.copy_anchor != null) {
                ui.clearCopyAnchor();
                handle.clearSelection();
            } else {
                handle.clearSelection();
                ui.copy_anchor = try pane_mod.TrackedRef.trackViewport(handle, .{ .x = ui.copy_cursor_x, .y = ui.copy_cursor_y });
                ui.copy_selection = .character;
            }
        } else if (config.matches(.scroll_select_line, byte)) {
            if (ui.copy_anchor != null and ui.copy_selection == .line) {
                ui.clearCopyAnchor();
                handle.clearSelection();
            } else {
                handle.clearSelection();
                ui.clearCopyAnchor();
                ui.copy_anchor = try pane_mod.TrackedRef.trackViewport(handle, .{ .x = 0, .y = ui.copy_cursor_y });
                // Keep the logical cursor aligned with the linewise endpoint.
                ui.copy_cursor_x = width -| 1;
                ui.copy_selection = .line;
            }
        } else if (config.matches(.scroll_select_rectangle, byte)) {
            if (ui.copy_anchor == null) ui.copy_anchor = try pane_mod.TrackedRef.trackViewport(handle, .{ .x = ui.copy_cursor_x, .y = ui.copy_cursor_y });
            ui.copy_selection = .block;
        } else if (config.matches(.scroll_select_swap, byte)) {
            if (ui.copy_anchor) |anchor| {
                if (anchor.viewportPoint()) |old_anchor| {
                    if (old_anchor.x < width and old_anchor.y < height) {
                        try anchor.setViewport(handle, .{ .x = ui.copy_cursor_x, .y = ui.copy_cursor_y });
                        ui.copy_cursor_x = old_anchor.x;
                        ui.copy_cursor_y = old_anchor.y;
                    }
                }
            }
        } else if (config.matches(.scroll_yank, byte)) {
            if (handle.hasSelection()) {
                const copied = try handle.copySelection(self.allocator, ui.copy_selection == .line);
                defer self.allocator.free(copied);
                _ = try session.paste_history.push(self.allocator, copied);
                try self.queueClipboard(copied);
                exitCopyMode(ui, handle);
            }
        } else if (config.matches(.scroll_clear_selection, byte)) {
            ui.copy_g_pending = false;
            ui.clearCopyAnchor();
            ui.clearCopySearch();
            handle.clearSelection();
        } else if (config.matches(.scroll_half_up, byte) or config.matches(.scroll_page_up, byte)) {
            const amount: u16 = if (config.matches(.scroll_page_up, byte)) height else @intCast(@max(1, height / 2));
            copyScrollViewport(handle, ui, -@as(i64, amount));
        } else if (config.matches(.scroll_half_down, byte) or config.matches(.scroll_page_down, byte)) {
            const amount: u16 = if (config.matches(.scroll_page_down, byte)) height else @intCast(@max(1, height / 2));
            copyScrollViewport(handle, ui, amount);
        } else if (config.matches(.scroll_up, byte)) {
            copyMoveVertical(handle, ui, height, -1);
        } else if (config.matches(.scroll_down, byte)) {
            copyMoveVertical(handle, ui, height, 1);
        } else if (config.matches(.scroll_left, byte) and ui.copy_cursor_x > 0) {
            ui.copy_cursor_x -= 1;
        } else if (config.matches(.scroll_right, byte) and ui.copy_cursor_x + 1 < width) {
            ui.copy_cursor_x += 1;
        } else if (config.matches(.scroll_line_start, byte)) {
            ui.copy_cursor_x = 0;
        } else if (config.matches(.scroll_line_end, byte) and width != 0) {
            ui.copy_cursor_x = @intCast(width - 1);
        } else if (config.matches(.scroll_word_forward, byte)) {
            copyWordForward(handle, ui, width, height);
        } else if (config.matches(.scroll_word_forward_full, byte)) {
            copyWordForwardFull(handle, ui, width, height);
        } else if (config.matches(.scroll_word_backward, byte)) {
            copyWordBackward(handle, ui, width, height, false);
        } else if (config.matches(.scroll_word_backward_full, byte)) {
            copyWordBackwardFull(handle, ui, width, height);
        } else if (config.matches(.scroll_word_end, byte)) {
            copyWordEnd(handle, ui, width, height);
        } else if (config.matches(.scroll_word_end_full, byte)) {
            copyWordEndFull(handle, ui, width, height);
        } else if (config.matches(.scroll_history_top, byte)) {
            ui.copy_g_pending = true;
        } else if (config.matches(.scroll_history_bottom, byte)) {
            handle.scrollBottom();
            ui.scroll_offset = 0;
            ui.copy_cursor_y = @intCast(height -| 1);
        } else if (config.matches(.scroll_cancel, byte)) {
            exitCopyMode(ui, handle);
        }
        if (ui.copy_anchor) |anchor| {
            if (anchor.hasValue()) {
                switch (ui.copy_selection) {
                    .line => try handle.setLineSelectionTracked(anchor, ui.copy_cursor_y, width -| 1),
                    .character, .block => try handle.setSelectionTracked(anchor, .{
                        .x = ui.copy_cursor_x,
                        .y = ui.copy_cursor_y,
                    }, ui.copy_selection == .block),
                }
            } else {
                ui.clearCopyAnchor();
                handle.clearSelection();
            }
        }
        if (ui.scroll_offset != previous_offset) try self.recordClientEvent(.pane_scrolled, .{ .window = session.active_window, .pane = window.focused_pane }, .{ .scroll_offset = ui.scroll_offset });
        effects.redraw = true;
    }

    fn exitCopyMode(ui: *UiState, handle: pane_mod.Handle) void {
        ui.clearCopyMode();
        handle.clearSelection();
        handle.scrollBottom();
    }

    fn updateCopySearch(ui: *UiState, handle: pane_mod.Handle) !void {
        const search = &(ui.copy_search orelse return);
        const query = ui.copy_search_query[0..ui.copy_search_len];
        try search.setNeedle(query);
        if (query.len == 0) {
            handle.clearSelection();
            return;
        }
        try search.run();
        if (try search.selectNext()) {
            if (handle.scrollbar()) |sb| ui.scroll_offset = sb.offset;
            if (search.selectedMatch()) |match| try handle.installSelection(match);
        } else {
            handle.clearSelection();
        }
    }

    /// Page bindings scroll the viewport even when the logical cursor is not
    /// at an edge. Cursor motions (`j`/`k`) use `copyMoveVertical` instead.
    fn copyScrollViewport(handle: pane_mod.Handle, ui: *UiState, rows: i64) void {
        if (rows != 0) ui.scroll_offset = handle.scroll(@intCast(rows));
    }

    fn copyMoveVertical(handle: pane_mod.Handle, ui: *UiState, height: u16, rows: i64) void {
        if (height == 0 or rows == 0) return;
        if (rows < 0) {
            const amount: u16 = @intCast(@min(-rows, @as(i64, std.math.maxInt(u16))));
            if (amount > ui.copy_cursor_y) {
                ui.scroll_offset = handle.scroll(-@as(isize, amount - ui.copy_cursor_y));
                ui.copy_cursor_y = 0;
            } else ui.copy_cursor_y -= amount;
        } else {
            const amount: u16 = @intCast(@min(rows, @as(i64, std.math.maxInt(u16))));
            const bottom = height - 1;
            if (amount > bottom - ui.copy_cursor_y) {
                ui.scroll_offset = handle.scroll(@intCast(amount - (bottom - ui.copy_cursor_y)));
                ui.copy_cursor_y = bottom;
            } else ui.copy_cursor_y += amount;
        }
    }

    fn copyStep(handle: pane_mod.Handle, ui: *UiState, width: u16, height: u16, forward: bool) bool {
        if (width == 0 or height == 0) return false;
        if (forward) {
            if (ui.copy_cursor_x + 1 < width) ui.copy_cursor_x += 1 else {
                // A hard line break is whitespace to a Vim word motion, just
                // like a soft wrap. Cross it rather than trapping `w` and `e`
                // at the right edge of ordinary command output.
                const offset = ui.scroll_offset;
                copyMoveVertical(handle, ui, height, 1);
                if (ui.scroll_offset == offset and ui.copy_cursor_y == height - 1) return false;
                ui.copy_cursor_x = 0;
            }
        } else if (ui.copy_cursor_x > 0) ui.copy_cursor_x -= 1 else {
            const offset = ui.scroll_offset;
            copyMoveVertical(handle, ui, height, -1);
            if (ui.scroll_offset == offset and ui.copy_cursor_y == 0) return false;
            ui.copy_cursor_x = width - 1;
        }
        return true;
    }

    fn copyWordClass(handle: pane_mod.Handle, ui: *const UiState, full: bool) u2 {
        const codepoint = handle.codepoint(ui.copy_cursor_x, ui.copy_cursor_y) orelse return 0;
        if (codepoint == ' ' or codepoint == 0) return 0;
        if (full) return 1;
        if (codepoint <= 0x7f and (std.ascii.isAlphanumeric(@intCast(codepoint)) or codepoint == '_')) return 2;
        return 1;
    }

    fn copyWordForward(handle: pane_mod.Handle, ui: *UiState, width: u16, height: u16) void {
        copyWordForwardClass(handle, ui, width, height, false);
    }

    fn copyWordForwardFull(handle: pane_mod.Handle, ui: *UiState, width: u16, height: u16) void {
        copyWordForwardClass(handle, ui, width, height, true);
    }

    fn copyWordForwardClass(handle: pane_mod.Handle, ui: *UiState, width: u16, height: u16, full: bool) void {
        var class = copyWordClass(handle, ui, full);
        while (copyStep(handle, ui, width, height, true)) {
            const next = copyWordClass(handle, ui, full);
            if (class == 0 and next != 0) break;
            if (class != 0 and next != class) {
                if (next != 0) break;
                class = next;
            } else class = next;
        }
    }

    fn copyWordEnd(handle: pane_mod.Handle, ui: *UiState, width: u16, height: u16) void {
        copyWordEndClass(handle, ui, width, height, false);
    }

    fn copyWordEndFull(handle: pane_mod.Handle, ui: *UiState, width: u16, height: u16) void {
        copyWordEndClass(handle, ui, width, height, true);
    }

    fn copyWordEndClass(handle: pane_mod.Handle, ui: *UiState, width: u16, height: u16, full: bool) void {
        var class = copyWordClass(handle, ui, full);
        // At a word end, advance past the boundary before finding the next
        // end. Otherwise repeated `e` would keep restoring this same cell.
        if (class != 0 and copyStep(handle, ui, width, height, true)) {
            class = copyWordClass(handle, ui, full);
        }
        if (class == 0) while (copyStep(handle, ui, width, height, true)) {
            class = copyWordClass(handle, ui, full);
            if (class != 0) break;
        };
        while (copyStep(handle, ui, width, height, true)) {
            const next = copyWordClass(handle, ui, full);
            if (next != class) {
                _ = copyStep(handle, ui, width, height, false);
                break;
            }
        }
    }

    fn copyWordBackward(handle: pane_mod.Handle, ui: *UiState, width: u16, height: u16, end: bool) void {
        copyWordBackwardClass(handle, ui, width, height, end, false);
    }

    fn copyWordBackwardFull(handle: pane_mod.Handle, ui: *UiState, width: u16, height: u16) void {
        copyWordBackwardClass(handle, ui, width, height, false, true);
    }

    fn copyWordBackwardClass(handle: pane_mod.Handle, ui: *UiState, width: u16, height: u16, end: bool, full: bool) void {
        var class = copyWordClass(handle, ui, full);
        while (copyStep(handle, ui, width, height, false)) {
            const previous = copyWordClass(handle, ui, full);
            if (previous != 0 and (class == 0 or previous != class)) {
                if (end) {
                    _ = copyStep(handle, ui, width, height, true);
                }
                break;
            }
            class = previous;
        }
    }

    /// A repeat table lets the key that follows a prefix command be pressed
    /// again without the prefix. Returns true when the byte was consumed.
    fn handleRepeatByte(self: *Server, config: *const config_mod.Config, byte: u8, now_ms: u64, effects: *InputEffects) !bool {
        if (!self.ui.repeatActive(now_ms)) return false;
        if (self.ui.repeat.?.table == .resize and resizeDirection(config, byte) != null) {
            if (try resizeFocusedPane(&self.session, self.paneBounds(), config, byte)) effects.layout_changed = true;
            self.ui.refreshRepeat(now_ms);
            return true;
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
            try self.clientDisconnected(context.disconnect_policy == .retain_session);
        } else if (config.matches(.new_window, byte)) {
            var name: [32]u8 = undefined;
            const value = try std.fmt.bufPrint(&name, "window-{d}", .{session.openCount()});
            _ = self.executeIntent(context.shell, context.command, .{ .window_create = value }) catch |err| {
                if (err == error.JournalLimitReached) return err;
                self.diagnostics.spawn.record(err);
                return;
            };
            effects.layout_changed = true;
        } else if (config.matches(.next_window, byte)) {
            try session.nextWindow(1);
            effects.layout_changed = true;
        } else if (config.matches(.previous_window, byte)) {
            try session.nextWindow(-1);
            effects.layout_changed = true;
        } else if (config.matches(.rename_window, byte)) {
            ui.renaming = true;
            ui.rename_length = 0;
            effects.redraw = true;
        } else if (config.matches(.picker, byte)) {
            ui.picker = .{ .windows = modal.Picker.init(self.allocator, session) };
            effects.redraw = true;
        } else if (config.matches(.paste_history, byte)) {
            ui.picker = .{ .pastes = 0 };
            effects.redraw = true;
        } else if (config.matches(.layout_picker, byte)) {
            ui.picker = .{ .layouts = 0 };
            effects.redraw = true;
        } else if (config.matches(.toggle_sidebar, byte)) {
            try self.setSidebar(if (ui.sidebar_width == null) config.sidebar_width else null);
        } else if (config.matches(.toggle_zoom, byte)) {
            try self.togglePaneZoom();
        } else if (config.matches(.session_details, byte)) {
            ui.session_details = true;
            effects.redraw = true;
        } else if (config.matches(.session_snapshot, byte)) {
            effects.snapshot_requested = true;
        } else if (config.matches(.pane_labels, byte)) {
            self.activatePaneLabels(config);
            effects.redraw = ui.pane_label_count != 0;
        } else if (config.matches(.scroll_mode, byte)) {
            const window = session.active();
            const pane = window.panes.get(window.focused_pane orelse return) orelse return;
            const handle = pane.handle orelse return;
            const rect = window.focusedRect() orelse return;
            ui.clearCopyMode();
            ui.scroll_offset = if (handle.scrollbar()) |scrollbar| scrollbar.offset else 0;
            if (handle.cursor()) |cursor| {
                ui.copy_cursor_x = @intCast(@min(cursor.x, rect.width -| 1));
                ui.copy_cursor_y = @intCast(@min(cursor.y, rect.height -| 1));
            } else {
                ui.copy_cursor_x = 0;
                ui.copy_cursor_y = @intCast(rect.height -| 1);
            }
            handle.clearSelection();
            ui.copy_owner = handle.live_ref;
            effects.redraw = true;
        } else if (config.matches(.paste, byte)) {
            const latest = session.paste_history.latest();
            if (latest.len != 0) try self.pasteFocused(latest, now_ms, effects);
        } else if (config.spawnBinding(byte)) |binding| {
            if (try self.splitFocusedPane(context, binding.direction, binding.commandPtr(), binding.cwdPtr())) effects.layout_changed = true;
        } else if (config.matches(.split_vertical, byte) or config.matches(.split_horizontal, byte)) {
            const direction: layout.SplitDirection = if (config.matches(.split_vertical, byte)) .vertical else .horizontal;
            _ = self.executeIntent(context.shell, context.command, .{ .split = .{ .direction = direction } }) catch |err| switch (err) {
                error.ControlFailed => return,
                error.JournalLimitReached => return err,
                else => {
                    self.diagnostics.spawn.record(err);
                    return;
                },
            };
            effects.layout_changed = true;
        } else if (config.matches(.focus_next, byte)) {
            const window = session.active();
            const previous = window.focused_pane;
            window.focusNext();
            try self.recordFocusChange(previous, effects);
            effects.redraw = true;
        } else if (config.matches(.focus_left, byte) or config.matches(.focus_down, byte) or config.matches(.focus_up, byte) or config.matches(.focus_right, byte)) {
            const window = session.active();
            const previous = window.focused_pane;
            const direction: window_mod.Direction = if (config.matches(.focus_left, byte)) .left else if (config.matches(.focus_down, byte)) .down else if (config.matches(.focus_up, byte)) .up else .right;
            window.focusDirection(direction);
            try self.recordFocusChange(previous, effects);
            effects.redraw = true;
        } else if (resizeDirection(config, byte) != null) {
            if (try resizeFocusedPane(session, self.paneBounds(), config, byte)) effects.layout_changed = true;
            ui.startRepeat(.resize, now_ms);
        } else if (config.matches(.close_pane, byte)) {
            const window = session.active();
            if (window.focused_pane) |pane| {
                try session.closePane(session.active_window, pane, false, self.beforePaneDestroy());
            }
            effects.layout_changed = true;
        }
    }

    fn recordFocusChange(self: *Server, previous: ?layout.PaneId, effects: *InputEffects) !void {
        const session = &self.session;
        const window = session.active();
        const pane = window.focused_pane orelse return;
        if (pane == previous) return;
        // Directional navigation prepared its choice in the focus slot. Put
        // back the old value before the fallible commit, then publish it.
        window.focused_pane = previous;
        try session.record(.pane_focused, .{ .window = session.active_window, .pane = pane }, .none);
        window.focused_pane = pane;
        effects.layout_changed = true;
    }

    /// Splits the focused pane and gives the new pane its own process. A
    /// failed spawn or attach rolls the split back and is tolerated: the
    /// session keeps running and the failure is recorded in diagnostics.
    /// Returns true when the tree changed.
    fn splitFocusedPane(self: *Server, context: *const InputContext, direction: layout.SplitDirection, command: ?[*:0]const u8, cwd: ?[*:0]const u8) !bool {
        return self.splitFocusedPaneWithLaunch(context.shell, direction, command, cwd);
    }

    fn splitFocusedPaneWithLaunch(self: *Server, shell: [*:0]const u8, direction: layout.SplitDirection, command: ?[*:0]const u8, cwd: ?[*:0]const u8) !bool {
        const window = self.session.active();
        const split_source = window.focused_pane orelse {
            self.diagnostics.spawn.record(error.NoFocusedPane);
            return false;
        };
        _ = self.splitPaneWithLaunch(self.session.active_window, split_source, direction, .{ .shell = .{ .path = shell, .command = command } }, cwd) catch |err| switch (err) {
            error.SpawnFailed, error.RandomFailed, error.RenderCacheInitFailed => {
                self.diagnostics.spawn.record(err);
                return false;
            },
            else => return err,
        };
        return true;
    }

    const SplitLaunch = union(enum) {
        shell: @FieldType(pane_mod.Handle.Launch, "shell"),
        direct: struct { argv: @FieldType(pane_mod.Handle.Launch, "argv"), control: *PendingControl },
    };

    fn splitPaneWithLaunch(self: *Server, window_id: u16, split_source: layout.PaneId, direction: layout.SplitDirection, launch: SplitLaunch, cwd: ?[*:0]const u8) !layout.PaneId {
        const session = &self.session;
        try session.journal.checkAppendAllowed(false);
        const window = &session.windows[window_id].?;
        const focus = window.focused_pane orelse return error.PaneNotFound;
        var candidate = try window.tree.cloneLive(session.allocator);
        defer candidate.deinit();
        const pane = try candidate.splitPane(split_source, direction);
        _ = try @import("mux_geometry.zig").capture(&candidate);
        const direct = launch == .direct;
        if (direct and !candidate.fits(self.paneBoundsAt(self.size, null))) return error.InvalidResize;
        // Reserve the pane registry before committing; installation afterwards
        // performs no allocation. Candidate IDs never leak into the live tree.
        try window.panes.ensureUnusedCapacity(session.allocator, 1);
        var inherited_cwd_buf: [std.posix.PATH_MAX]u8 = undefined;
        const effective_cwd: ?[*:0]const u8 = cwd orelse inherited: {
            const source_pane = window.panes.get(split_source) orelse break :inherited null;
            const source_handle = source_pane.handle orelse break :inherited null;
            // Shell integration is optional, and its last report can be stale.
            if (source_handle.processCwd(&inherited_cwd_buf)) |path| {
                if (c.access(path.ptr, c.X_OK) == 0) break :inherited path.ptr;
            }
            const reported = source_handle.pwd(&inherited_cwd_buf) orelse break :inherited null;
            break :inherited if (c.access(reported.ptr, c.X_OK) == 0) reported.ptr else null;
        };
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
        const ref = handle.live_ref;
        const address: pane_mod.Address = .{ .session_id = self.sessionIdSlice(), .window_id = window_id, .pane_id = pane, .pane_ref = &ref.bytes };
        try self.controlJson(control, address);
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

    fn spawnMissingPanes(self: *Server, shell: [*:0]const u8) !void {
        for (&self.session.windows) |*maybe_window| if (maybe_window.*) |*window| {
            var iterator = window.panes.iterator();
            while (iterator.next()) |entry| {
                if (entry.value_ptr.handle != null) continue;
                // Even a configured default command may have external effects.
                // Recovery starts shells only; commands are for new panes.
                const handle = try pane_mod.Handle.spawnInSession(shell, null, null, 1, 1, self.sessionId());
                handle.setAppearance(self.appearance);
                entry.value_ptr.handle = handle;
            }
        };
    }
};

fn createWindow(session: *session_mod.Session, shell: [*:0]const u8, command: ?[*:0]const u8, size: attachment.Size, name: []const u8, session_id: ?[*:0]const u8) !session_mod.WindowId {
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
        error.CaptureFailed => .capture_failed,
        error.InvalidResize => .invalid_resize,
        error.SpawnFailed, error.RandomFailed, error.RenderCacheInitFailed, error.ControlFailed => .spawn_failed,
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

fn focusedRef(session: *const session_mod.Session) ?pane_mod.LiveRef {
    const window = &(session.windows[session.active_window] orelse return null);
    const pane = window.panes.get(window.focused_pane orelse return null) orelse return null;
    return (pane.handle orelse return null).live_ref;
}

fn copyCursor(session: *session_mod.Session, ui: *const UiState) ?compositor.CopyCursor {
    const rect = session.active().focusedRect() orelse return null;
    if (ui.copy_cursor_x >= rect.width or ui.copy_cursor_y >= rect.height) return null;
    return .{ .x = @intCast(rect.x + ui.copy_cursor_x), .y = @intCast(rect.y + ui.copy_cursor_y) };
}

fn resizeDirection(config: *const config_mod.Config, byte: u8) ?window_mod.Direction {
    if (config.matches(.resize_left, byte)) return .left;
    if (config.matches(.resize_down, byte)) return .down;
    if (config.matches(.resize_up, byte)) return .up;
    if (config.matches(.resize_right, byte)) return .right;
    return null;
}

fn resizeFocusedPane(session: *session_mod.Session, bounds: layout.Rect, config: *const config_mod.Config, key: u8) !bool {
    const direction = resizeDirection(config, key) orelse return false;
    const window = session.active();
    const pane = window.focused_pane orelse return false;
    return session.resizePane(pane, direction, bounds, config.pane_resize_step);
}

fn isPrintable(byte: u8) bool {
    return byte >= 0x20 and byte < 0x7f;
}

fn ordinaryInputEnd(input: []const u8, start: usize, prefix: u8) usize {
    return std.mem.indexOfScalarPos(u8, input, start, prefix) orelse input.len;
}

fn writeFocused(session: *session_mod.Session, bytes: []const u8) !void {
    const window = session.active();
    const pane_id = window.focused_pane orelse return;
    const pane = window.panes.getPtr(pane_id) orelse return;
    const input = try pane.prepareInput(bytes.len);
    try session.record(.pane_input_accepted, .{ .window = session.active_window, .pane = pane_id }, .{ .bytes = bytes.len });
    input.appendPrepared(bytes);
    // A failed write cannot make progress on a later POLLOUT. Its caller
    // reports the error; discard the undeliverable remainder here.
    _ = pane.handle.?.flushInput() catch |err| {
        input.discard();
        return err;
    };
}

fn setWindowName(session: *session_mod.Session, name: []const u8) !void {
    const window = session.active();
    const prepared = journal.Event.Detail.Name.fromSlice(name);
    try session.record(.window_renamed, .{ .window = session.active_window }, .{ .window_name = prepared });
    @memset(&window.name, 0);
    @memcpy(window.name[0..prepared.length], prepared.bytes[0..prepared.length]);
}

fn terminalSize(fd: c_int) !attachment.Size {
    return attachment.terminalSize(fd, .disabled);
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

fn formatProgramStatus(status: pane_mod.ProgramStatus, buf: []u8) ?[]const u8 {
    var writer = std.Io.Writer.fixed(buf);
    writer.writeAll(status.stateLabel()) catch return null;
    if (status.app_len != 0) writer.print(" ({s})", .{status.appSlice()}) catch return null;
    if (status.progress >= 0) writer.print(" {d}%", .{status.progress}) catch return null;
    if (status.message_len != 0) writer.print(": {s}", .{status.messageSlice()}) catch return null;
    return writer.buffered();
}

fn decscusrCode(cursor: pane_mod.Cursor) u8 {
    return switch (cursor.shape) {
        .block, .hollow_block => if (cursor.blinking) 1 else 2,
        .underline => if (cursor.blinking) 3 else 4,
        .bar => if (cursor.blinking) 5 else 6,
    };
}

fn queueCursor(allocator: std.mem.Allocator, session: *session_mod.Session, output: *ansi.Buffer) !void {
    const window = session.active();
    const pane = window.panes.get(window.focused_pane orelse return) orelse return;
    const handle = pane.handle orelse return;
    const cursor = handle.cursor() orelse return;
    const rect = window.focusedRect() orelse return;
    if (!cursor.visible or rect.width == 0 or rect.height == 0) {
        try output.appendSlice(allocator, "\x1b[?25l");
        return;
    }
    const x = rect.x + @min(cursor.x, rect.width - 1);
    const y = rect.y + @min(cursor.y, rect.height - 1);
    var sequence: [64]u8 = undefined;
    const bytes = try std.fmt.bufPrint(&sequence, "\x1b[{d} q\x1b[?25h\x1b[{d};{d}H", .{ decscusrCode(cursor), y + 1, x + 1 });
    try output.appendSlice(allocator, bytes);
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
    const context = Server.InputContext{ .config = &config, .shell = "/bin/sh", .command = null, .disconnect_policy = .retain_session };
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
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, server.presentation.output.bytes.items, "\x1b]2;work:0 logs\x1b\\"));
    server.presentation.output.bytes.clearRetainingCapacity();
    try server.render(options);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, server.presentation.output.bytes.items, "\x1b]2;"));
    server.presentation.output.bytes.clearRetainingCapacity();

    try setWindowName(&server.session, "build");
    try server.render(options);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, server.presentation.output.bytes.items, "\x1b]2;work:0 build\x1b\\"));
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
    try std.testing.expectEqual(@as(usize, 2), server.ui.pane_label_count);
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

test "attachment polling deduplicates a shared socket descriptor" {
    var server = try Server.init(std.testing.allocator, .{
        .input_fd = 42,
        .output_fd = 42,
        .resize_fd = 42,
        .size = .{ .columns = 80, .rows = 24 },
    });
    defer server.deinit();
    try server.presentation.output.append(std.testing.allocator, "pending");

    server.resetPollSet();
    const indices = try server.registerAttachmentPoll();
    try std.testing.expectEqual(indices.input, indices.output);
    try std.testing.expectEqual(@as(usize, 1), server.poll_fds.items.len);
    try std.testing.expect((server.poll_fds.items[indices.input.?].events & c.POLLIN) != 0);
    try std.testing.expect((server.poll_fds.items[indices.input.?].events & c.POLLOUT) != 0);

    server.attachment.value.?.output_fd = 43;
    server.resetPollSet();
    const split_indices = try server.registerAttachmentPoll();
    try std.testing.expect(split_indices.input != split_indices.output);
    try std.testing.expectEqual(@as(usize, 2), server.poll_fds.items.len);
}

test "socket presentation streams large output without interleaving clipboard or color probes" {
    const path = "/tmp/yam-server-output-chunk-test.sock";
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

test "server relayout applies split geometry to both pane PTYs" {
    const shell = "/bin/sh";
    var server = try Server.init(std.testing.allocator, .{
        .input_fd = 0,
        .output_fd = 1,
        .resize_fd = 0,
        .size = .{ .columns = 80, .rows = 24 },
    });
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
    const context = Server.InputContext{ .config = &config, .shell = shell, .command = null, .disconnect_policy = .retain_session };
    const toggle = &.{ config.prefix, 'z' };
    var effects: Server.InputEffects = .{};
    const window = server.session.active();
    try server.handleInput(&context, toggle, &effects);
    try std.testing.expect(!window.zoomed);

    try std.testing.expect(try server.splitFocusedPaneWithLaunch(shell, .horizontal, null, null));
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
    try std.testing.expect(try server.splitFocusedPaneWithLaunch(shell, .horizontal, null, null));
    try server.relayout();
    var config: config_mod.Config = .{};
    config_mod.parseLine(&config, "sidebar-width = 34");
    const context = Server.InputContext{ .config = &config, .shell = shell, .command = null, .disconnect_policy = .retain_session };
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
    try std.testing.expectEqualStrings("│", target.grapheme(target.cell(reduced.x - 1, 0).*, 0));
    try std.testing.expectEqualStrings("0", target.grapheme(target.cell(1, 0).*, 0));
    try std.testing.expect(target.cell(1, 0).style.inverse);
    try std.testing.expect(!target.cell(1, 1).style.inverse);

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
        for (text, 1..) |byte, x| try std.testing.expectEqualStrings(&.{byte}, target.grapheme(target.cell(x, y).*, y));
    }
    try std.testing.expect(target.cell(1, 0).style.inverse);
    try std.testing.expect(!target.cell(1, 1).style.inverse);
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
    for ("renamed", 1..) |byte, x| try std.testing.expectEqualStrings(&.{byte}, target.grapheme(target.cell(x, 0).*, 0));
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
        try std.testing.expectEqualStrings(case.glyph, target.grapheme(target.cell(0, 1).*, 1));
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
    failing.fail_index = failing.alloc_index;

    try std.testing.expectError(error.OutOfMemory, server.attach(.{
        .input_fd = 3,
        .output_fd = 4,
        .resize_fd = 3,
        .size = .{ .columns = 120, .rows = 40 },
    }));
    try std.testing.expect(!server.attachment.attached());
    try std.testing.expectEqual(attachment.Size{ .columns = 80, .rows = 24 }, server.size);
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
    try std.testing.expectError(error.JournalNeedsRecovery, server.splitFocusedPaneWithLaunch("/bin/sh", .vertical, null, null));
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

test "failed input bookkeeping does not enqueue terminal bytes for later delivery" {
    var session = try session_mod.Session.init(std.testing.allocator);
    defer session.deinit();
    _ = try createWindow(&session, "/bin/sh", null, .{ .columns = 80, .rows = 24 }, "work", null);
    try std.testing.expectError(error.JournalAppendFailed, session.journal.enableDurability("/nonexistent/yam/events.log"));
    try std.testing.expectError(error.JournalNeedsRecovery, writeFocused(&session, "must not be delivered"));
    try std.testing.expect(!session.active().panes.get(0).?.inputPending());
}

test "failed rename commit preserves the prior window name" {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    _ = try server.session.createWindow("before");
    try std.testing.expectError(error.JournalAppendFailed, server.session.journal.enableDurability("/nonexistent/yam/events.log"));
    try std.testing.expectError(error.JournalNeedsRecovery, setWindowName(&server.session, "after"));
    try std.testing.expectEqualStrings("before", server.session.active().nameSlice());
}

test "failed attach journal write does not install the client" {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    try std.testing.expectError(error.JournalAppendFailed, server.session.journal.enableDurability("/dev/null/events.log"));

    try std.testing.expectError(error.JournalNeedsRecovery, server.attach(.{
        .input_fd = 3,
        .output_fd = 4,
        .resize_fd = 3,
        .size = .{ .columns = 80, .rows = 24 },
    }));
    try std.testing.expect(!server.attachment.attached());
}

test "failed resize journal write rolls back prepared geometry" {
    var server = try Server.init(std.testing.allocator, .{
        .input_fd = 1,
        .output_fd = 2,
        .resize_fd = 1,
        .size = .{ .columns = 80, .rows = 24 },
    });
    defer server.deinit();
    const original_cells = server.presentation.desired.cells.ptr;
    try std.testing.expectError(error.JournalAppendFailed, server.session.journal.enableDurability("/dev/null/events.log"));

    try std.testing.expectError(error.JournalNeedsRecovery, server.resize(.{ .columns = 120, .rows = 40 }));
    try std.testing.expect(server.attachment.attached());
    try std.testing.expectEqual(attachment.Size{ .columns = 80, .rows = 24 }, server.size);
    try std.testing.expectEqual(original_cells, server.presentation.desired.cells.ptr);
}

test "failed resize preparation retains attachment and geometry" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var server = try Server.init(failing.allocator(), .{
        .input_fd = 1,
        .output_fd = 2,
        .resize_fd = 1,
        .size = .{ .columns = 80, .rows = 24 },
    });
    defer server.deinit();
    const original_cells = server.presentation.desired.cells.ptr;
    failing.fail_index = failing.alloc_index;

    try std.testing.expectError(error.OutOfMemory, server.resize(.{ .columns = 120, .rows = 40 }));
    try std.testing.expect(server.attachment.attached());
    try std.testing.expectEqual(attachment.Size{ .columns = 80, .rows = 24 }, server.size);
    try std.testing.expectEqual(original_cells, server.presentation.desired.cells.ptr);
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

test "same-size attach retains presentation storage and requests redraw" {
    var server = try Server.initDetached(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer server.deinit();
    const desired_cells = server.presentation.desired.cells.ptr;
    try server.attach(.{
        .input_fd = 3,
        .output_fd = 4,
        .resize_fd = 3,
        .size = .{ .columns = 80, .rows = 24 },
    });

    try std.testing.expectEqual(desired_cells, server.presentation.desired.cells.ptr);
    try std.testing.expect(server.attachment.takeRedraw());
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

test "server rejects an excess same-user client without disturbing its attachment" {
    const path = "/tmp/yam-server-rejected-test.sock";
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

test "socket attachment retains handshake dimensions without a TTY query" {
    const path = "/tmp/yam-server-socket-size-test.sock";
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
    try server.attachSocket(incoming orelse return error.TestExpectedConnection, .{ .columns = 160, .rows = 48 });
    // This is the same distinction made in runWithListener: socket geometry
    // is retained because its descriptor has no TIOCGWINSZ state.
    const new_size = if (server.socket_client == null) terminalSize(server.attachment.value.?.resize_fd) catch server.size else server.size;
    _ = try server.resize(new_size);
    try std.testing.expectEqual(@as(u16, 160), server.size.columns);
    try std.testing.expectEqual(@as(u16, 48), server.size.rows);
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
    // Both grid and pixel-only resizes must work with a full output queue.
    try server.presentation.output.bytes.resize(std.testing.allocator, output_queue.max_pending_bytes);
    for ([_]attachment.Size{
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
        if (!server.attachment.attached()) break;
    }
    try std.testing.expect(!server.attachment.attached());
}

test "buffered socket work is immediate and survives EOF after a maximum frame" {
    const allocator = std.testing.allocator;
    const path = "/tmp/yam-server-max-frame-test.sock";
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

/// Input-dispatch tests drive `handleInput` directly with a real shell pane,
/// but no attached terminal and no poll loop.
fn testInputServer(shell: [*:0]const u8) !Server {
    var server = try Server.init(std.testing.allocator, .{
        .input_fd = 0,
        .output_fd = 1,
        .resize_fd = 0,
        .size = .{ .columns = 80, .rows = 24 },
    });
    errdefer server.deinit();
    const window_id = try createWindow(&server.session, shell, null, server.size, "main", null);
    try server.session.selectWindow(window_id);
    try server.relayout();
    return server;
}

fn testControl(server: *Server, operation: protocol.Control.Operation, window: u16, pane: u32, payload: []const u8) !void {
    server.launch_shell = "/bin/sh";
    var control: PendingControl = .{ .connection = undefined };
    defer control.output.deinit(server.allocator);
    try server.handleControl(&control, .{
        .version_ = protocol.Control.version,
        .operation = @backingInt(operation),
        .direction = 0,
        .window_id = window,
        .pane_id = pane,
    }, payload, null);
}

fn testStartCopy(server: *Server) !pane_mod.Handle {
    const window = server.session.active();
    const handle = window.panes.get(window.focused_pane.?).?.handle.?;
    const text = "search term";
    c.ghostty_terminal_vt_write(@ptrCast(handle.terminal()), text.ptr, text.len);
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = "/bin/sh", .command = null, .disconnect_policy = .retain_session };
    var effects: Server.InputEffects = .{};
    try server.handleInput(&context, &[_]u8{ config.prefix, '[' } ++ "/term\rVg", &effects);
    try std.testing.expectEqual(handle.live_ref, server.ui.copy_owner.?);
    try std.testing.expect(server.ui.copy_anchor != null and server.ui.copy_search != null);
    try std.testing.expect(handle.hasSelection());
    return handle;
}

fn expectCopyCleared(ui: *const UiState) !void {
    try std.testing.expect(ui.copy_owner == null and ui.copy_anchor == null and ui.copy_search == null);
    try std.testing.expect(!ui.copy_g_pending and !ui.copy_search_editing);
    try std.testing.expectEqual(@as(usize, 0), ui.copy_search_len);
    try std.testing.expectEqual(@as(u64, 0), ui.scroll_offset);
}

test "committed control focus clears copy mode but temporary routing does not" {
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
    try std.testing.expectEqual(handle.live_ref, server.ui.copy_owner.?);
    try std.testing.expect(server.ui.copy_anchor != null and server.ui.copy_search != null);

    try testControl(&server, .pane_focus, second, 0, "");
    try expectCopyCleared(&server.ui);
    try std.testing.expect(!handle.hasSelection());
    try testControl(&server, .pane_focus, first, 0, "");
    try expectCopyCleared(&server.ui);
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
            try std.testing.expectEqual(handle.live_ref, server.ui.copy_owner.?);
            try std.testing.expect(server.ui.copy_anchor != null and server.ui.copy_search != null);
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
            if (server.ui.copy_owner == null) break;
            _ = c.usleep(1_000);
        }
        try expectCopyCleared(&server.ui);
        try std.testing.expectEqual(@as(usize, if (exit_path == .close) 0 else 1), server.session.openCount());
        if (exit_path != .close) try std.testing.expect(!pane.handle.?.hasSelection());
    }
}

test "ordinary input pressure rejects a whole run and still handles subsequent commands" {
    var server = try Server.init(std.testing.allocator, .{
        .input_fd = 0,
        .output_fd = 1,
        .resize_fd = 0,
        .size = .{ .columns = 80, .rows = 24 },
    });
    defer server.deinit();
    _ = try server.session.createWindow("main");
    const pane = server.session.active().panes.getPtr(0).?;
    pane.handle = try pane_mod.Handle.spawn("/bin/sh", 80, 24);
    const accepted = &@as([window_mod.Pane.max_input_bytes - 1]u8, @splat('x'));
    try pane.queueInput(accepted);
    const sequence = server.session.journal.next_sequence;
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = "/bin/sh", .command = null, .disconnect_policy = .retain_session };
    var effects: Server.InputEffects = .{};
    try server.handleInput(&context, &.{ 'a', 'b', config.prefix, config.binding(.session_details).keys[0] }, &effects);
    try std.testing.expectEqualStrings(accepted, pane.handle.?.input.pending());
    try std.testing.expectEqual(sequence, server.session.journal.next_sequence);
    try std.testing.expect(server.ui.session_details);
    try std.testing.expect(effects.redraw);
    try std.testing.expectEqualStrings("Pane input queue full; input discarded", server.ui.notification_buffer[0..server.ui.notification_len]);

    try server.handleInput(&context, "qz", &effects);
    const pending = pane.handle.?.input.pending();
    if (pending.len != 0) try std.testing.expectEqual(@as(u8, 'z'), pending[pending.len - 1]);
    try std.testing.expectEqual(sequence + 1, server.session.journal.next_sequence);
}

test "interactive input and rename are rejected without publication at journal capacity" {
    var server = try testInputServer("/bin/sh");
    defer server.deinit();
    server.session.journal.limit_reached = true;
    const sequence = server.session.journal.next_sequence;
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = "/bin/sh", .command = null, .disconnect_policy = .retain_session };
    var effects: Server.InputEffects = .{};
    try server.handleInput(&context, "rejected", &effects);
    try std.testing.expect(!server.session.active().panes.get(0).?.inputPending());
    try std.testing.expect(effects.redraw);
    try std.testing.expect(std.mem.startsWith(u8, server.ui.notification_buffer[0..server.ui.notification_len], "Session history full"));

    try server.handleInput(&context, &.{ config.prefix, config.binding(.rename_window).keys[0], 'x', config.binding(.rename_accept).keys[0] }, &effects);
    try std.testing.expect(!server.ui.renaming);
    try std.testing.expect(!effects.layout_changed);
    try std.testing.expectEqualStrings("main", server.session.active().nameSlice());
    try std.testing.expectEqual(sequence, server.session.journal.next_sequence);
}

test "linewise visual selection moves its endpoint to the line end" {
    const shell = "/bin/sh";
    var server = try testInputServer(shell.ptr);
    defer server.deinit();
    const config = config_mod.Config{};
    var effects = Server.InputEffects{};
    server.ui.copy_owner = focusedRef(&server.session);
    server.ui.copy_cursor_x = 17;
    server.ui.copy_cursor_y = 12;

    try server.handleCopyModeByte(&config, 'V', &effects);

    try std.testing.expectEqual(@as(u16, 79), server.ui.copy_cursor_x);
    try std.testing.expectEqual(CopySelection.line, server.ui.copy_selection);
    try std.testing.expectEqual(pane_mod.Point{ .x = 0, .y = 12 }, server.ui.copy_anchor.?.viewportPoint().?);
}

test "yanking complete lines in either direction exits copy mode" {
    const shell = "/bin/sh";
    var server = try testInputServer(shell.ptr);
    defer server.deinit();
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = shell.ptr, .command = null, .disconnect_policy = .retain_session };
    const window = server.session.active();
    const handle = window.panes.get(window.focused_pane.?).?.handle.?;
    const text = "aaaa\r\nbbbb\r\ncccc";
    c.ghostty_terminal_vt_write(@ptrCast(handle.terminal()), text.ptr, text.len);

    for ([_]u16{ 2, 1 }, [_]u8{ 'k', 'j' }) |row, motion| {
        server.session.paste_history.deinit(server.allocator);
        var effects = Server.InputEffects{};
        try server.handleInput(&context, &.{ config.prefix, '[', 'y' }, &effects);
        try std.testing.expect(server.ui.copy_owner != null);
        try std.testing.expectEqualStrings("", server.session.paste_history.latest());
        server.ui.copy_cursor_y = row;

        try server.handleInput(&context, &.{ 'V', motion }, &effects);
        effects.redraw = false;
        try server.handleInput(&context, "y", &effects);
        try std.testing.expectEqualStrings("bbbb\ncccc\n", server.session.paste_history.latest());
        try std.testing.expect(server.ui.copy_owner == null);
        try std.testing.expect(!handle.hasSelection());
        try std.testing.expect(effects.redraw);
    }
}

test "paste picker pastes the selected entry with bracketed framing without reordering history" {
    const shell = "/bin/sh";
    var server = try testInputServer(shell.ptr);
    defer server.deinit();
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = shell.ptr, .command = null, .disconnect_policy = .retain_session };
    const window = server.session.active();
    const pane = window.panes.getPtr(window.focused_pane.?).?;
    const terminal = pane.handle.?.terminal();
    c.ghostty_terminal_vt_write(@ptrCast(terminal), bracketed_paste.enable.ptr, bracketed_paste.enable.len);
    _ = try server.session.paste_history.push(server.allocator, "old");
    _ = try server.session.paste_history.push(server.allocator, "newest");

    var effects: Server.InputEffects = .{};
    const before = server.session.journal.events.items.len;
    try server.handleInput(&context, &.{ config.prefix, '=', 0x0e, 0x1b }, &effects);
    try std.testing.expect(server.ui.picker == null);
    try std.testing.expectEqual(before, server.session.journal.events.items.len);
    try server.handleInput(&context, &.{ config.prefix, '=', 0x0e, '\r' }, &effects);
    try std.testing.expect(server.ui.picker == null);
    const events = server.session.journal.events.items[before..];
    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqual(journal.Kind.pane_input_accepted, events[0].kind);
    try std.testing.expectEqual("old".len + bracketed_paste.frame_bytes, events[0].detail.bytes);
    try std.testing.expectEqualStrings("newest", server.session.paste_history.latest());
}

test "layout picker previews without mutation and commits an arrangement that survives replay" {
    const shell = "/bin/sh";
    var server = try testInputServer(shell.ptr);
    defer server.deinit();
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = shell.ptr, .command = null, .disconnect_policy = .retain_session };
    var effects: Server.InputEffects = .{};
    try server.handleInput(&context, &.{ config.prefix, 'v' }, &effects);
    const window = server.session.active();
    const focus = window.focused_pane;
    const original_handle = window.panes.get(focus.?).?.handle.?.fd();
    const before = server.session.journal.events.items.len;
    const previous = window.tree.root.?;

    effects = .{};
    try server.handleInput(&context, &.{ config.prefix, ' ', 0x10 }, &effects);
    var panel: Server.PickerRender = .{};
    const view = try panel.view(&server, server.ui.picker.?, .{ .width = 63 }, &.{});
    const preview = view.preview.?;
    try std.testing.expectEqual(@as(usize, 2), preview.len);
    try std.testing.expectEqual(preview[0].rect.y, preview[1].rect.y);
    try std.testing.expect(preview[0].rect.x < preview[1].rect.x);
    try std.testing.expect(preview[0].rect.width > preview[1].rect.width);
    try std.testing.expect(!effects.layout_changed);
    try std.testing.expectEqual(layout.SplitDirection.vertical, window.tree.nodes.items[previous].split.direction);
    try std.testing.expectEqual(before, server.session.journal.events.items.len);

    try server.handleInput(&context, "\r", &effects);
    try std.testing.expect(server.ui.picker == null);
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
    const context = Server.InputContext{ .config = &config, .shell = shell.ptr, .command = null, .disconnect_policy = .retain_session };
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
    const context = Server.InputContext{ .config = &config, .shell = shell.ptr, .command = null, .disconnect_policy = .retain_session };
    const options = Server.RenderOptions.fromConfig(&config, false);
    const window = server.session.active();
    const handle = window.panes.get(window.focused_pane.?).?.handle.?;
    const terminal = handle.terminal();
    c.ghostty_terminal_vt_write(@ptrCast(terminal), bracketed_paste.enable.ptr, bracketed_paste.enable.len);
    try server.render(options);
    try std.testing.expect(server.presentation.bracketed_paste_enabled);
    try std.testing.expect(std.mem.indexOf(u8, server.presentation.output.bytes.items, bracketed_paste.enable) != null);
    // The event loop drains the previous presentation before starting another.
    try std.testing.expect(!server.presentationPending());
    server.presentation.output.bytes.clearRetainingCapacity();

    const before = server.session.journal.events.items.len;
    var effects: Server.InputEffects = .{};
    try server.handleTerminalInput(&context, "\x1b[20", 1, &effects);
    try server.handleTerminalInput(&context, "0~line 1\n\x01cline 2\x1b[2", 2, &effects);
    try std.testing.expectEqual(before, server.session.journal.events.items.len);
    try server.handleTerminalInput(&context, "01~", 3, &effects);
    const events = server.session.journal.events.items[before..];
    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqual(journal.Kind.pane_input_accepted, events[0].kind);
    try std.testing.expectEqual("line 1\n\x01cline 2".len + bracketed_paste.frame_bytes, events[0].detail.bytes);
    try std.testing.expect(!effects.layout_changed);

    try server.handleTerminalInput(&context, "\x1b[200~line 1\n", 4, &effects);
    c.ghostty_terminal_vt_write(@ptrCast(terminal), bracketed_paste.disable.ptr, bracketed_paste.disable.len);
    try server.render(options);
    try std.testing.expect(!server.presentation.bracketed_paste_enabled);
    try std.testing.expect(std.mem.indexOf(u8, server.presentation.output.bytes.items, bracketed_paste.disable) != null);
    try server.handleTerminalInput(&context, "line 2\n\x1b[201~", 5, &effects);
    try std.testing.expectEqual(before + 1, server.session.journal.events.items.len);
    try std.testing.expect(effects.redraw);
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
    const context = Server.InputContext{ .config = &config, .shell = "/bin/sh", .command = null, .disconnect_policy = .retain_session };
    var effects: Server.InputEffects = .{};
    try server.handleTerminalInput(&context, "\x1b[200~paste", 1, &effects);
    try std.testing.expectEqual(focusedRef(&server.session), server.paste_target);
    try testControl(&server, .pane_focus, second, 0, "");
    try std.testing.expect(server.paste_target == null);
    try testControl(&server, .pane_focus, first, 0, "");
    const before = server.session.journal.next_sequence;
    try server.handleTerminalInput(&context, "\x01c\x1b[201~", 2, &effects);
    try std.testing.expectEqual(before, server.session.journal.next_sequence);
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
    const context = Server.InputContext{ .config = &config, .shell = "/bin/sh", .command = null, .disconnect_policy = .retain_session };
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
    try std.testing.expect(server.paste_target == null);
}

test "shrinking the terminal keeps copy mode cursor motions in bounds" {
    const shell = "/bin/sh";
    var server = try testInputServer(shell.ptr);
    defer server.deinit();
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = shell.ptr, .command = null, .disconnect_policy = .retain_session };
    var effects = Server.InputEffects{};
    try server.handleInput(&context, &.{ config.prefix, '[', '$', 'G' }, &effects);
    try std.testing.expect(try server.resize(.{ .columns = 40, .rows = 10 }));

    try std.testing.expectEqual(@as(u16, 39), server.ui.copy_cursor_x);
    try std.testing.expectEqual(@as(u16, 9), server.ui.copy_cursor_y);
    try server.handleInput(&context, "jv", &effects);
    try std.testing.expectEqual(@as(u16, 9), server.ui.copy_cursor_y);
    try std.testing.expect(server.ui.copy_anchor.?.hasValue());
}

test "visual word motions advance through successive words" {
    const shell = "/bin/sh";
    const command: [:0]const u8 = "printf 'one two three'";
    var handle = try pane_mod.Handle.spawnInSession(shell, command.ptr, null, 80, 24, null);
    defer handle.deinit();
    for (0..100) |_| {
        _ = handle.drain();
        _ = c.usleep(1_000);
    }

    var ui = UiState{};
    defer ui.deinit();
    ui.copy_anchor = try pane_mod.TrackedRef.trackViewport(handle, .{ .x = 0, .y = 0 });
    Server.copyWordEnd(handle, &ui, 80, 24);
    try handle.setSelectionTracked(ui.copy_anchor.?, .{ .x = ui.copy_cursor_x, .y = ui.copy_cursor_y }, false);
    try std.testing.expectEqual(@as(u16, 2), ui.copy_cursor_x);
    Server.copyWordEnd(handle, &ui, 80, 24);
    try handle.setSelectionTracked(ui.copy_anchor.?, .{ .x = ui.copy_cursor_x, .y = ui.copy_cursor_y }, false);
    try std.testing.expectEqual(@as(u16, 6), ui.copy_cursor_x);
    Server.copyWordEnd(handle, &ui, 80, 24);
    try handle.setSelectionTracked(ui.copy_anchor.?, .{ .x = ui.copy_cursor_x, .y = ui.copy_cursor_y }, false);
    try std.testing.expectEqual(@as(u16, 12), ui.copy_cursor_x);

    ui.copy_cursor_x = 0;
    handle.clearSelection();
    Server.copyWordForward(handle, &ui, 80, 24);
    try handle.setSelectionTracked(ui.copy_anchor.?, .{ .x = ui.copy_cursor_x, .y = ui.copy_cursor_y }, false);
    try std.testing.expectEqual(@as(u16, 4), ui.copy_cursor_x);
    Server.copyWordForward(handle, &ui, 80, 24);
    try handle.setSelectionTracked(ui.copy_anchor.?, .{ .x = ui.copy_cursor_x, .y = ui.copy_cursor_y }, false);
    try std.testing.expectEqual(@as(u16, 8), ui.copy_cursor_x);
}

test "full word end includes punctuation" {
    const shell = "/bin/sh";
    const command: [:0]const u8 = "printf 'one.two three'";
    var handle = try pane_mod.Handle.spawnInSession(shell, command.ptr, null, 80, 24, null);
    defer handle.deinit();
    for (0..100) |_| {
        _ = handle.drain();
        _ = c.usleep(1_000);
    }

    var ui = UiState{};
    Server.copyWordEnd(handle, &ui, 80, 24);
    try std.testing.expectEqual(@as(u16, 2), ui.copy_cursor_x);

    ui.copy_cursor_x = 0;
    Server.copyWordForward(handle, &ui, 80, 24);
    try std.testing.expectEqual(@as(u16, 3), ui.copy_cursor_x);

    ui.copy_cursor_x = 0;
    Server.copyWordForwardFull(handle, &ui, 80, 24);
    try std.testing.expectEqual(@as(u16, 8), ui.copy_cursor_x);

    ui.copy_cursor_x = 0;
    Server.copyWordEndFull(handle, &ui, 80, 24);
    try std.testing.expectEqual(@as(u16, 6), ui.copy_cursor_x);

    ui.copy_cursor_x = 6;
    Server.copyWordBackwardFull(handle, &ui, 80, 24);
    try std.testing.expectEqual(@as(u16, 0), ui.copy_cursor_x);
}

test "copy half-page scroll changes the viewport regardless of cursor position" {
    const shell = "/bin/sh";
    const command: [:0]const u8 = "i=1; while [ $i -le 50 ]; do echo $i; i=$((i + 1)); done";
    var handle = try pane_mod.Handle.spawnInSession(shell, command.ptr, null, 80, 24, null);
    defer handle.deinit();
    for (0..100) |_| {
        _ = handle.drain();
        _ = c.usleep(1_000);
    }

    handle.scrollBottom();
    const before = handle.scrollbar().?.offset;
    var ui = UiState{ .copy_cursor_y = 12 };
    Server.copyScrollViewport(handle, &ui, -12);
    try std.testing.expect(ui.scroll_offset < before);
}

test "word motions cross hard terminal line breaks" {
    const shell = "/bin/sh";
    const command: [:0]const u8 = "printf 'one\\ntwo'";
    var handle = try pane_mod.Handle.spawnInSession(shell, command.ptr, null, 80, 24, null);
    defer handle.deinit();
    for (0..100) |_| {
        _ = handle.drain();
        _ = c.usleep(1_000);
    }

    var ui = UiState{};
    Server.copyWordEnd(handle, &ui, 80, 24);
    try std.testing.expectEqual(@as(u16, 2), ui.copy_cursor_x);
    Server.copyWordForward(handle, &ui, 80, 24);
    try std.testing.expectEqual(@as(u16, 0), ui.copy_cursor_x);
    try std.testing.expectEqual(@as(u16, 1), ui.copy_cursor_y);
}

test "prefix snapshot command requests a checkpoint without changing the layout" {
    const shell = "/bin/sh";
    var server = try testInputServer(shell.ptr);
    defer server.deinit();
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = shell.ptr, .command = null, .disconnect_policy = .retain_session };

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
    const context = Server.InputContext{ .config = &config, .shell = shell.ptr, .command = null, .disconnect_policy = .retain_session };

    // Prefix then `?` opens session details; any bound key dismisses it.
    var effects = Server.InputEffects{};
    try server.handleInput(&context, &.{ config.prefix, '?' }, &effects);
    try std.testing.expect(server.ui.session_details);
    try std.testing.expect(effects.redraw);
    try std.testing.expect(!effects.layout_changed);
    effects = .{};
    try server.handleInput(&context, "q", &effects);
    try std.testing.expect(!server.ui.session_details);

    // Prefix then `,` starts a rename; typed bytes accumulate, enter commits
    // and marks the tree changed so the checkpoint records the new name.
    effects = .{};
    try server.handleInput(&context, &.{ config.prefix, ',' }, &effects);
    try std.testing.expect(server.ui.renaming);
    try server.handleInput(&context, "work\r", &effects);
    try std.testing.expect(!server.ui.renaming);
    try std.testing.expect(effects.layout_changed);
    try std.testing.expectEqualStrings("work", server.session.active().nameSlice());

    // A bare prefix only arms the next byte.
    effects = .{};
    try server.handleInput(&context, &.{config.prefix}, &effects);
    try std.testing.expect(server.ui.prefix_pending);
    try std.testing.expect(!effects.redraw);
}

test "prefix split creates a pane with its own process and prefix close removes it" {
    const shell = "/bin/sh";
    var server = try testInputServer(shell.ptr);
    defer server.deinit();
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = shell.ptr, .command = null, .disconnect_policy = .retain_session };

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
    const context = Server.InputContext{ .config = &config, .shell = shell, .command = null, .disconnect_policy = .retain_session };
    var effects = Server.InputEffects{};
    try server.handleInput(&context, &.{ config.prefix, config.binding(.split_vertical).keys[0] }, &effects);
    try std.testing.expect(effects.layout_changed);
    try waitForPaneCwd(window.panes.get(window.focused_pane.?).?.handle.?, "/dev");

    try std.testing.expect(try server.splitFocusedPaneWithLaunch(shell, .vertical, null, "/"));
    try waitForPaneCwd(window.panes.get(window.focused_pane.?).?.handle.?, "/");
}

test "failed split leaves the tree unchanged and records a diagnostic" {
    const shell = "/bin/sh";
    var server = try testInputServer(shell.ptr);
    defer server.deinit();
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = shell.ptr, .command = null, .disconnect_policy = .retain_session };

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

test "ordinary input reaches the focused pane as one batch and records one event" {
    const shell = "/bin/sh";
    var server = try testInputServer(shell.ptr);
    defer server.deinit();
    const config = config_mod.Config{};
    const context = Server.InputContext{ .config = &config, .shell = shell.ptr, .command = null, .disconnect_policy = .retain_session };

    const before = server.session.journal.events.items.len;
    var effects = Server.InputEffects{};
    try server.handleInput(&context, "echo hi", &effects);
    const events = server.session.journal.events.items[before..];
    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqual(journal.Kind.pane_input_accepted, events[0].kind);
    try std.testing.expectEqual(@as(usize, 7), events[0].detail.bytes);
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
    try server.presentation.output.append(std.testing.allocator, "unread-ansi-frame");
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
