const std = @import("std");
const attachment = @import("attachment.zig");
const client_mod = @import("client.zig");
const checkpoint = @import("checkpoint.zig");
const registry = @import("registry.zig");
const durability = @import("durability.zig");
const server_mod = @import("server.zig");
const transport = @import("transport.zig");

const c = @cImport({
    @cDefine("_FORTIFY_SOURCE", "0");
    @cInclude("unistd.h");
});

/// Owns the externally discoverable lifetime of one durable session server.
/// The listener socket is authoritative; metadata is only a discoverable hint
/// and is published atomically after the socket is listening.
pub const Daemon = struct {
    paths: registry.Paths,
    listener: transport.Listener,
    server: server_mod.Server,
    created_unix_seconds: i64,
    name: [63]u8 = [_]u8{0} ** 63,
    name_len: u8 = 0,
    durability_paths: durability.Paths,
    publish_pending: bool = false,
    last_publish_error: ?anyerror = null,

    pub const PersistenceHealth = struct { pending: bool, last_error: ?anyerror };

    pub fn create(allocator: std.mem.Allocator, size: attachment.Size) !Daemon {
        return createNamed(allocator, size, "session");
    }

    pub fn createNamed(allocator: std.mem.Allocator, size: attachment.Size, name: []const u8) !Daemon {
        return createWithId(allocator, size, try transport.SessionId.generate(), name);
    }

    pub fn createWithId(allocator: std.mem.Allocator, size: attachment.Size, id: transport.SessionId, name: []const u8) !Daemon {
        var value = try createUnpublished(allocator, size, id, name, false);
        errdefer value.deinit();
        try value.publish();
        return value;
    }

    fn createUnpublished(allocator: std.mem.Allocator, size: attachment.Size, id: transport.SessionId, name: []const u8, restoring: bool) !Daemon {
        const paths = try registry.Paths.init(id);
        var listener = try transport.Listener.create(paths.socketPath().ptr);
        errdefer listener.deinit();
        const durability_paths = try durability.Paths.init(id);
        var server = if (restoring)
            try server_mod.Server.initDetachedForRestore(allocator, size)
        else
            try server_mod.Server.initDetached(allocator, size);
        errdefer server.deinit();
        server.setSessionId(id);
        if (restoring)
            try server.session.journal.resumeDurability(durability_paths.eventsPath())
        else
            try server.session.journal.enableDurability(durability_paths.eventsPath());
        if (name.len == 0 or name.len > 63 or std.mem.indexOfAny(u8, name, "\n\r\t") != null) return error.InvalidSessionName;
        var value: Daemon = .{
            .paths = paths,
            .listener = listener,
            .server = server,
            .created_unix_seconds = registry.nowUnixSeconds(),
            .durability_paths = durability_paths,
        };
        @memcpy(value.name[0..name.len], name);
        value.name_len = @intCast(name.len);
        return value;
    }

    pub fn nameSlice(self: *const Daemon) []const u8 {
        return self.name[0..self.name_len];
    }

    /// Rehydrates only yam-owned metadata from a checkpoint. The server will
    /// spawn fresh shells for its restored panes when its loop starts.
    pub fn restore(allocator: std.mem.Allocator, size: attachment.Size, id: transport.SessionId) !Daemon {
        try registry.prepareRestore(id);
        const paths = try durability.Paths.init(id);
        const saved = try durability.readCheckpoint(paths.checkpointPath().ptr, allocator);
        defer allocator.free(saved);
        var value = try createUnpublished(allocator, size, id, "restored", true);
        errdefer value.deinit();
        const summary = try checkpoint.restoreBytes(saved, &value.server.session);
        @memcpy(value.name[0..summary.name_len], summary.name[0..summary.name_len]);
        value.name_len = summary.name_len;
        try value.publish();
        return value;
    }

    pub fn deinit(self: *Daemon) void {
        registry.remove(self.paths.metadataPath().ptr) catch {};
        self.listener.deinit();
        self.server.deinit();
        if (@import("builtin").is_test) durability.removeSession(self.durability_paths.eventsPath().ptr);
        self.* = undefined;
    }

    /// Runs the authoritative listener and mux loop together. A detached
    /// daemon still owns and drains its panes; socket client disconnects only
    /// remove the attachment.
    pub fn run(self: *Daemon, shell: [*:0]const u8) !void {
        return self.runUntil(shell, null);
    }

    /// An optional cancellation flag is used by integration tests so a failed
    /// assertion cannot leave a daemon thread running indefinitely.
    pub fn runUntil(self: *Daemon, shell: [*:0]const u8, stop_requested: ?*const std.atomic.Value(bool)) !void {
        self.server.observeLifecycle(self, publishLifecycle, retryPublicationLifecycle);
        try self.server.runWithListener(shell, .retain_session, &self.listener, stop_requested);
        // A normal delete or final-window shutdown has no live session to
        // retain. Crash paths do not execute this cleanup and leave only the
        // persistent diagnostic record; registry discovery never calls it.
        if (self.server.delete_requested or self.server.session.openCount() == 0) {
            registry.remove(self.paths.metadataPath().ptr) catch {};
            durability.removeSession(self.durability_paths.eventsPath().ptr);
        }
    }

    fn publishLifecycle(context: *anyopaque, _: *const server_mod.Server) bool {
        const self: *Daemon = @ptrCast(@alignCast(context));
        self.publish_pending = true;
        self.retryPublication();
        return !self.publish_pending;
    }

    fn retryPublicationLifecycle(context: *anyopaque, _: *const server_mod.Server) void {
        const self: *Daemon = @ptrCast(@alignCast(context));
        self.retryPublication();
    }

    pub fn persistenceHealth(self: *const Daemon) PersistenceHealth {
        return .{ .pending = self.publish_pending, .last_error = self.last_publish_error };
    }

    pub fn retryPublication(self: *Daemon) void {
        if (!self.publish_pending) return;
        self.publish() catch |err| {
            self.last_publish_error = err;
            return;
        };
        self.publish_pending = false;
        self.last_publish_error = null;
    }

    /// Advances listener-side lifecycle work. The later server tick will call
    /// this alongside PTY polling; keeping it on Daemon ensures discovery
    /// metadata changes only after authoritative socket state transitions.
    pub fn advanceListener(self: *Daemon, now_ms: u64) !void {
        const was_attached = self.server.attachment.attached();
        _ = try self.server.acceptPending(&self.listener);
        _ = self.server.expirePendingHandshake(now_ms);
        if (self.server.pending_attachment != null) _ = self.server.advanceHandshake() catch {};
        if (was_attached != self.server.attachment.attached()) try self.publish();
    }

    /// Advances an attached client's framed command stream. It is deliberately
    /// separate from listener acceptance so the eventual PTY poll tick can
    /// dispatch raw input payloads between both transport phases.
    pub fn advanceActive(self: *Daemon) !?[]const u8 {
        if (!self.server.attachment.attached() or self.server.socket_client == null) return null;
        const was_attached = self.server.attachment.attached();
        const input = try self.server.advanceSocket();
        if (was_attached != self.server.attachment.attached()) try self.publish();
        return input;
    }

    pub fn publish(self: *const Daemon) !void {
        try checkpoint.write(self.durability_paths.checkpointPath().ptr, &self.server.session, self.nameSlice());
        try registry.publish(self.paths.metadataPath().ptr, .{
            .id = self.paths.id,
            .pid = registry.currentPid(),
            .created_unix_seconds = self.created_unix_seconds,
            .window_count = self.server.session.openCount(),
            .attached = self.server.attachment.attached(),
            .name = self.name,
            .name_len = self.name_len,
        });
    }
};

const test_timeout_ns = 5 * std.time.ns_per_s;

fn monotonicNanoseconds() u64 {
    var value: std.c.timespec = undefined;
    std.debug.assert(std.c.clock_gettime(.MONOTONIC, &value) == 0);
    return @as(u64, @intCast(value.sec)) * std.time.ns_per_s + @as(u64, @intCast(value.nsec));
}

const TestDaemonThread = struct {
    daemon: *Daemon,
    stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,

    fn start(self: *TestDaemonThread, shell: [*:0]const u8) !void {
        self.thread = try std.Thread.spawn(.{}, runDaemonForTest, .{ self.daemon, shell, &self.stop_requested });
    }

    fn join(self: *TestDaemonThread) void {
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
    }

    fn stopAndJoin(self: *TestDaemonThread) void {
        self.stop_requested.store(true, .release);
        self.join();
    }
};

fn runDaemonForTest(daemon: *Daemon, shell: [*:0]const u8, stop_requested: *const std.atomic.Value(bool)) void {
    daemon.runUntil(shell, stop_requested) catch |err| std.debug.panic("daemon loop failed: {t}", .{err});
}

fn expectMetadata(daemon: *const Daemon, attached: bool, windows: usize) !void {
    const deadline = monotonicNanoseconds() + test_timeout_ns;
    while (monotonicNanoseconds() < deadline) {
        if (registry.read(daemon.paths.metadataPath().ptr)) |record| {
            if (record.attached == attached and record.window_count == windows) return;
        } else |_| {}
        _ = c.usleep(1_000);
    }
    return error.TestExpectedMetadata;
}

fn expectAccepted(connection: *transport.Connection) !void {
    const protocol = @import("protocol.zig");
    var received: std.ArrayListUnmanaged(u8) = .empty;
    defer received.deinit(std.testing.allocator);
    const deadline = monotonicNanoseconds() + test_timeout_ns;
    while (monotonicNanoseconds() < deadline) {
        _ = connection.readInto(&received, std.testing.allocator) catch return error.TestPeerClosed;
        if (try protocol.decode(&received)) |message| {
            if (message.tag == .accepted and message.payload.len == 0) return;
            protocol.consume(&received, message);
        }
        _ = c.usleep(1_000);
    }
    return error.TestExpectedAccepted;
}

fn expectRuntimeRemoved(daemon: *const Daemon) !void {
    const deadline = monotonicNanoseconds() + test_timeout_ns;
    while (monotonicNanoseconds() < deadline) {
        if (registry.read(daemon.paths.metadataPath().ptr)) |_| {
            _ = c.usleep(1_000);
        } else |_| return;
    }
    return error.TestExpectedRuntimeRemoval;
}

test "pending persistence publication is observable and retryable" {
    var daemon = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer daemon.deinit();
    daemon.publish_pending = true;
    daemon.last_publish_error = error.CheckpointWriteFailed;
    try std.testing.expect(daemon.persistenceHealth().pending);
    try std.testing.expectEqual(error.CheckpointWriteFailed, daemon.persistenceHealth().last_error.?);
    daemon.retryPublication();
    try std.testing.expect(!daemon.persistenceHealth().pending);
    try std.testing.expect(daemon.persistenceHealth().last_error == null);
}

test "daemon persists canonical events before exposing its server" {
    var daemon = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer daemon.deinit();
    const initial = try durability.readEvents(daemon.durability_paths.eventsPath().ptr, std.testing.allocator);
    defer std.testing.allocator.free(initial);
    try std.testing.expect(std.mem.indexOf(u8, initial, "\tsession_created\t") != null);

    try daemon.server.session.record(.resized, .{}, .{ .resize = .{ .columns = 120, .rows = 40 } });
    const updated = try durability.readEvents(daemon.durability_paths.eventsPath().ptr, std.testing.allocator);
    defer std.testing.allocator.free(updated);
    try std.testing.expect(std.mem.indexOf(u8, updated, "\tresized\t") != null);
    try std.testing.expect(std.mem.indexOf(u8, updated, "\tresize:120x40\n") != null);
}

test "restored daemon continues its durable journal sequence" {
    var original = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    const id = original.paths.id;
    _ = try original.server.session.createWindow("main");
    try original.publish();
    const next_sequence = original.server.session.journal.next_sequence;

    // Model a crashed daemon while preserving its durable state for recovery.
    try registry.remove(original.paths.metadataPath().ptr);
    original.listener.deinit();
    original.server.deinit();
    original = undefined;

    var restored = try Daemon.restore(std.testing.allocator, .{ .columns = 80, .rows = 24 }, id);
    defer restored.deinit();
    try std.testing.expectEqual(next_sequence, restored.server.session.journal.next_sequence);
    try std.testing.expectEqual(@as(usize, 0), restored.server.session.journal.events.items.len);
    try std.testing.expectEqual(next_sequence, try restored.server.session.journal.append(.resized, .{}, .{ .resize = .{ .columns = 120, .rows = 40 } }));

    const events = try durability.readEvents(restored.durability_paths.eventsPath().ptr, std.testing.allocator);
    defer std.testing.allocator.free(events);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, events, "\tsession_created\t"));
    var prefix: [32]u8 = undefined;
    const sequence_prefix = try std.fmt.bufPrint(&prefix, "{d}\t", .{next_sequence});
    var matching_lines: usize = 0;
    var lines = std.mem.splitScalar(u8, events, '\n');
    while (lines.next()) |line| if (std.mem.startsWith(u8, line, sequence_prefix)) {
        matching_lines += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), matching_lines);
}

test "daemon promotes a listener client and refreshes attached metadata" {
    var daemon = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer daemon.deinit();
    var client = try transport.Connection.connect(daemon.paths.socketPath().ptr);
    defer client.deinit();
    var hello: std.ArrayListUnmanaged(u8) = .empty;
    defer hello.deinit(std.testing.allocator);
    const protocol = @import("protocol.zig");
    try protocol.encodeFixed(protocol.Attach, .attach, protocol.Attach.init(80, 24), &hello, std.testing.allocator);
    _ = try client.write(hello.items);
    for (0..100) |_| {
        try daemon.advanceListener(0);
        if (daemon.server.attachment.attached()) break;
    }
    try std.testing.expect(daemon.server.attachment.attached());
}

test "daemon refreshes attached state after socket detach" {
    var daemon = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer daemon.deinit();
    var client = try transport.Connection.connect(daemon.paths.socketPath().ptr);
    defer client.deinit();
    var hello: std.ArrayListUnmanaged(u8) = .empty;
    defer hello.deinit(std.testing.allocator);
    const protocol = @import("protocol.zig");
    try protocol.encodeFixed(protocol.Attach, .attach, protocol.Attach.init(80, 24), &hello, std.testing.allocator);
    _ = try client.write(hello.items);
    for (0..100) |_| {
        try daemon.advanceListener(0);
        if (daemon.server.attachment.attached()) break;
    }
    hello.clearRetainingCapacity();
    try protocol.encodeBytes(.detach, "", &hello, std.testing.allocator);
    _ = try client.write(hello.items);
    for (0..100) |_| {
        _ = try daemon.advanceActive();
        if (!daemon.server.attachment.attached()) break;
    }
    try std.testing.expect(!daemon.server.attachment.attached());
}

test "daemon socket client can detach and reattach the retained session" {
    var daemon = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer daemon.deinit();
    _ = try daemon.server.session.createWindow("main");

    var first = try transport.Connection.connect(daemon.paths.socketPath().ptr);
    defer first.deinit();
    var hello: std.ArrayListUnmanaged(u8) = .empty;
    defer hello.deinit(std.testing.allocator);
    const protocol = @import("protocol.zig");
    try protocol.encodeFixed(protocol.Attach, .attach, protocol.Attach.init(80, 24), &hello, std.testing.allocator);
    _ = try first.write(hello.items);
    for (0..100) |_| {
        try daemon.advanceListener(0);
        if (daemon.server.attachment.attached()) break;
    }
    try std.testing.expect(daemon.server.attachment.attached());
    try std.testing.expectEqual(@as(usize, 1), daemon.server.session.openCount());

    hello.clearRetainingCapacity();
    try protocol.encodeBytes(.detach, "", &hello, std.testing.allocator);
    _ = try first.write(hello.items);
    for (0..100) |_| {
        _ = try daemon.advanceActive();
        if (!daemon.server.attachment.attached()) break;
    }
    try std.testing.expect(!daemon.server.attachment.attached());

    var second = try transport.Connection.connect(daemon.paths.socketPath().ptr);
    defer second.deinit();
    hello.clearRetainingCapacity();
    try protocol.encodeFixed(protocol.Attach, .attach, protocol.Attach.init(120, 40), &hello, std.testing.allocator);
    _ = try second.write(hello.items);
    for (0..100) |_| {
        try daemon.advanceListener(0);
        if (daemon.server.attachment.attached()) break;
    }
    try std.testing.expect(daemon.server.attachment.attached());
    try std.testing.expectEqual(@as(usize, 1), daemon.server.session.openCount());
    try std.testing.expectEqual(@as(u16, 120), daemon.server.size.columns);
}

test "daemon control split works while detached and returns the created pane" {
    var daemon = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer daemon.deinit();
    const shell = "/bin/sh";
    var runner = TestDaemonThread{ .daemon = &daemon };
    try runner.start(shell.ptr);
    defer runner.stopAndJoin();
    const result = try client_mod.requestSplit(daemon.paths.socketPath().ptr, .vertical);
    try std.testing.expectEqual(@as(u16, 0), result.window_id);
    try std.testing.expectEqual(@as(u32, 1), result.pane_id);
    try std.testing.expectEqual(@as(usize, 2), daemon.server.session.active().paneCount());
    const events = try durability.readEvents(daemon.durability_paths.eventsPath().ptr, std.testing.allocator);
    defer std.testing.allocator.free(events);
    try std.testing.expect(std.mem.indexOf(u8, events, "\tpane_split\t0\t1\tsplit:vertical\n") != null);
}

test "closing the final pane acknowledges before stopping the daemon" {
    const protocol = @import("protocol.zig");
    var daemon = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer daemon.deinit();
    const shell = "/bin/sh";
    var runner = TestDaemonThread{ .daemon = &daemon };
    try runner.start(shell.ptr);
    defer runner.stopAndJoin();
    const request = protocol.Control{ .version_ = protocol.Control.version, .operation = @intFromEnum(protocol.Control.Operation.pane_close), .direction = 0 };
    const result = try client_mod.requestControl(daemon.paths.socketPath().ptr, request, "");
    try std.testing.expectEqual(std.math.maxInt(u32), result.pane_id);
    runner.join();
    try std.testing.expectEqual(@as(usize, 0), daemon.server.session.openCount());
    try std.testing.expectError(error.RegistryReadFailed, registry.read(daemon.paths.metadataPath().ptr));
}

test "control pane target is window-scoped and preserves active window" {
    const protocol = @import("protocol.zig");
    var daemon = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer daemon.deinit();
    _ = try daemon.server.session.createWindow("main");
    _ = try daemon.server.session.createWindow("other");
    const shell = "/bin/sh";
    var runner = TestDaemonThread{ .daemon = &daemon };
    try runner.start(shell.ptr);
    defer runner.stopAndJoin();

    const request = protocol.Control{
        .version_ = protocol.Control.version,
        .operation = @intFromEnum(protocol.Control.Operation.split),
        .direction = @intFromEnum(protocol.Control.Direction.vertical),
        .window_id = 1,
        .pane_id = 0,
    };
    const result = try client_mod.requestControl(daemon.paths.socketPath().ptr, request, "\x00");
    try std.testing.expectEqual(@as(u16, 1), result.window_id);
    try std.testing.expectEqual(@as(u32, 1), result.pane_id);
    try std.testing.expectEqual(@as(u16, 0), daemon.server.session.active_window);
    try std.testing.expectEqual(@as(usize, 2), daemon.server.session.windows[1].?.paneCount());

    var missing = request;
    missing.pane_id = 99;
    try std.testing.expectError(error.ControlPaneNotFound, client_mod.requestControl(daemon.paths.socketPath().ptr, missing, "\x00"));
}

test "control list response uses explicit end frame and pane-only records" {
    var daemon = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer daemon.deinit();
    _ = try daemon.server.session.createWindow("other");
    const shell = "/bin/sh";
    var runner = TestDaemonThread{ .daemon = &daemon };
    try runner.start(shell.ptr);
    defer runner.stopAndJoin();
    const output = try client_mod.requestPaneList(daemon.paths.socketPath().ptr, 0, std.testing.allocator);
    defer std.testing.allocator.free(output);
    try std.testing.expectEqualStrings("pane_id=0\twindow_id=0\tfocused=1\n", output);
}

test "live daemon poll loop accepts, detaches, and reattaches socket clients" {
    var daemon = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer daemon.deinit();
    const shell = "/bin/sh";
    var runner = TestDaemonThread{ .daemon = &daemon };
    try runner.start(shell.ptr);
    defer runner.stopAndJoin();
    try std.testing.expect(transport.reachable(daemon.paths.socketPath().ptr));

    var first = try transport.Connection.connect(daemon.paths.socketPath().ptr);
    defer first.deinit();
    var message: std.ArrayListUnmanaged(u8) = .empty;
    defer message.deinit(std.testing.allocator);
    const protocol = @import("protocol.zig");
    try protocol.encodeFixed(protocol.Attach, .attach, protocol.Attach.init(80, 24), &message, std.testing.allocator);
    try std.testing.expectEqual(message.items.len, try first.write(message.items));
    try expectAccepted(&first);
    try expectMetadata(&daemon, true, 1);
    try std.testing.expect(transport.reachable(daemon.paths.socketPath().ptr));

    message.clearRetainingCapacity();
    try protocol.encodeBytes(.detach, "", &message, std.testing.allocator);
    try std.testing.expectEqual(message.items.len, try first.write(message.items));
    try expectMetadata(&daemon, false, 1);

    var second = try transport.Connection.connect(daemon.paths.socketPath().ptr);
    defer second.deinit();
    message.clearRetainingCapacity();
    try protocol.encodeFixed(protocol.Attach, .attach, protocol.Attach.init(120, 40), &message, std.testing.allocator);
    try std.testing.expectEqual(message.items.len, try second.write(message.items));
    try expectAccepted(&second);
    try expectMetadata(&daemon, true, 1);

    // Window creation is a server-owned layout mutation; its metadata must be
    // refreshed from the daemon lifecycle observer, not from the client.
    message.clearRetainingCapacity();
    try protocol.encodeBytes(.input, "\x01c", &message, std.testing.allocator);
    try std.testing.expectEqual(message.items.len, try second.write(message.items));
    try expectMetadata(&daemon, true, 2);

    message.clearRetainingCapacity();
    try protocol.encodeBytes(.delete, "", &message, std.testing.allocator);
    try std.testing.expectEqual(message.items.len, try second.write(message.items));
    try expectRuntimeRemoved(&daemon);
    runner.join();
    try std.testing.expectError(error.RegistryReadFailed, registry.read(daemon.paths.metadataPath().ptr));
    try std.testing.expectError(error.JournalReadFailed, durability.readEvents(daemon.durability_paths.eventsPath().ptr, std.testing.allocator));
}

test "last window shutdown removes runtime and event state" {
    var daemon = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer daemon.deinit();
    const shell = "/bin/sh";
    var runner = TestDaemonThread{ .daemon = &daemon };
    try runner.start(shell.ptr);
    defer runner.stopAndJoin();
    var client = try transport.Connection.connect(daemon.paths.socketPath().ptr);
    defer client.deinit();
    var message: std.ArrayListUnmanaged(u8) = .empty;
    defer message.deinit(std.testing.allocator);
    const protocol = @import("protocol.zig");
    try protocol.encodeFixed(protocol.Attach, .attach, protocol.Attach.init(80, 24), &message, std.testing.allocator);
    _ = try client.write(message.items);
    try expectAccepted(&client);
    message.clearRetainingCapacity();
    // Ctrl-a x removes the only pane, which closes its last window and ends
    // the daemon without an explicit delete request.
    try protocol.encodeBytes(.input, "\x01x", &message, std.testing.allocator);
    _ = try client.write(message.items);
    try expectRuntimeRemoved(&daemon);
    runner.join();
    try std.testing.expectError(error.RegistryReadFailed, registry.read(daemon.paths.metadataPath().ptr));
    try std.testing.expectError(error.JournalReadFailed, durability.readEvents(daemon.durability_paths.eventsPath().ptr, std.testing.allocator));
}

test "restore refuses to replace a live session listener" {
    var daemon = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer daemon.deinit();

    try std.testing.expectError(error.SessionAlreadyLive, Daemon.restore(std.testing.allocator, .{ .columns = 80, .rows = 24 }, daemon.paths.id));
    var client = try transport.Connection.connect(daemon.paths.socketPath().ptr);
    defer client.deinit();
    try std.testing.expect((try registry.read(daemon.paths.metadataPath().ptr)).pid == registry.currentPid());
}

test "daemon publishes listener-backed session metadata" {
    var daemon = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer daemon.deinit();
    try std.testing.expect(daemon.listener.fd() >= 0);
    try std.testing.expect(std.mem.endsWith(u8, daemon.paths.socketPath(), ".sock"));
    try std.testing.expect(std.mem.endsWith(u8, daemon.paths.metadataPath(), ".meta"));
}
