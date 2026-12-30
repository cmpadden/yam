const std = @import("std");
const Size = @import("geometry.zig").Size;
const client_mod = @import("client.zig");
const checkpoint = @import("checkpoint.zig");
const registry = @import("registry.zig");
const durability = @import("durability.zig");
const server_mod = @import("server.zig");
const transport = @import("transport.zig");

const c = @import("c");

/// Owns the externally discoverable lifetime of one durable session server.
/// The listener socket is authoritative; metadata is only a discoverable hint
/// and is published atomically after the socket is listening.
pub const Daemon = struct {
    paths: registry.Paths,
    listener: transport.Listener,
    server: server_mod.Server,
    created_unix_seconds: i64,
    durability_paths: durability.Paths,
    owner: durability.Owner,
    publish_pending: server_mod.Publication = .{},
    last_publish_error: ?anyerror = null,
    // A v1 snapshot has no proven journal boundary and must not acquire one.
    legacy_checkpoint: bool = false,

    pub const PersistenceHealth = struct { pending: bool, last_error: ?anyerror };

    pub fn create(allocator: std.mem.Allocator, size: Size) !Daemon {
        return createNamed(allocator, size, "session");
    }

    pub fn createNamed(allocator: std.mem.Allocator, size: Size, name: []const u8) !Daemon {
        var value = try prepareNew(allocator, size, name);
        errdefer value.deinit();
        try value.publish();
        return value;
    }

    /// The launching client already knows the socket path. Let the daemon
    /// publish once it has installed the initial window, rather than writing
    /// an empty checkpoint and advertising the foreground process's PID.
    pub fn prepareNew(allocator: std.mem.Allocator, size: Size, name: []const u8) !Daemon {
        return createUnpublished(allocator, size, try transport.SessionId.generate(), name, false, null);
    }

    fn createUnpublished(allocator: std.mem.Allocator, size: Size, id: transport.SessionId, name: []const u8, restoring: bool, owned: ?durability.Owner) !Daemon {
        var owner = owned;
        errdefer if (owner) |*value| value.deinit();
        if (name.len == 0 or name.len > 63 or !std.unicode.utf8ValidateSlice(name) or std.mem.indexOfAny(u8, name, "\n\r\t\x00") != null) return error.InvalidSessionName;
        const paths = try registry.Paths.init(id);
        const durability_paths = try durability.Paths.init(id);
        if (owner == null) owner = try durability.Owner.acquire(durability_paths.ownerPath().ptr);
        var listener = try transport.Listener.create(paths.socketPath().ptr);
        errdefer listener.deinit();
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
        if (!restoring) try server.session.setName(name);
        return .{
            .paths = paths,
            .listener = listener,
            .server = server,
            .created_unix_seconds = registry.nowUnixSeconds(),
            .durability_paths = durability_paths,
            .owner = owner.?,
        };
    }

    pub fn nameSlice(self: *const Daemon) []const u8 {
        return self.server.session.nameSlice();
    }

    /// Rehydrates only yam-owned metadata from a checkpoint. The server will
    /// spawn fresh shells for its restored panes when its loop starts.
    pub fn restore(allocator: std.mem.Allocator, size: Size, id: transport.SessionId) !Daemon {
        const paths = try durability.Paths.init(id);
        var owner = try durability.Owner.acquire(paths.ownerPath().ptr);
        defer owner.deinit();
        try registry.prepareRestore(id);
        const saved: ?[]u8 = durability.readCheckpoint(paths.checkpointPath().ptr, allocator) catch |err| if (err == error.CheckpointTooLarge or (err == error.CheckpointReadFailed and durability.checkpointMissing(paths.checkpointPath().ptr))) null else return err;
        defer if (saved) |bytes| allocator.free(bytes);
        var value = try createUnpublished(allocator, size, id, "restored", true, owner.take());
        // A failed restore must preserve persistent evidence, including in
        // tests where ordinary daemon teardown removes test state.
        errdefer {
            value.listener.deinit();
            value.server.deinit();
            value.owner.deinit();
        }
        const summary: ?checkpoint.Summary = if (saved) |bytes| checkpoint.restoreBytes(bytes, &value.server.session) catch |err| if (err == error.InvalidCheckpoint) null else return err else null;
        if (summary) |projection| {
            // Legacy checkpoints lack a trustworthy replay boundary.
            value.legacy_checkpoint = projection.applied_sequence == null;
            if (projection.applied_sequence) |applied| {
                const tail = value.server.session.journal.next_sequence - 1;
                if (applied > tail) return error.CheckpointAheadOfJournal;
                try durability.replayEvents(paths.eventsPath().ptr, .{ .after = applied, .context = &value.server.session, .apply = @import("mux_replay.zig").apply });
            }
        } else {
            // New history is canonical; checkpoints are optional projections.
            try durability.replayEvents(paths.eventsPath().ptr, .{ .after = 0, .context = &value.server.session, .apply = @import("mux_replay.zig").apply });
            if (value.server.session.name == null) return error.JournalReplayUnsupported;
        }
        if (value.server.session.openCount() == 0) return error.SessionDeleted;
        // Reject before publication or spawning fresh shells for these panes.
        try value.server.validateRetainedLayout();
        try value.publish();
        return value;
    }

    pub fn deinit(self: *Daemon) void {
        registry.remove(self.paths.metadataPath().ptr) catch {};
        self.listener.deinit();
        self.server.deinit();
        self.owner.deinit();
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
        try self.server.run(shell, &self.listener, stop_requested);
        // A normal delete or final-window shutdown has no live session to
        // retain. Crash paths do not execute this cleanup and leave only the
        // persistent diagnostic record; registry discovery never calls it.
        if (self.server.delete_requested or self.server.session.openCount() == 0) {
            registry.remove(self.paths.metadataPath().ptr) catch {};
            try durability.removeSessionChecked(self.durability_paths.eventsPath().ptr);
        }
    }

    fn publishLifecycle(context: *anyopaque, requested: server_mod.Publication) bool {
        const self: *Daemon = @ptrCast(@alignCast(context));
        self.publish_pending.checkpoint = self.publish_pending.checkpoint or requested.checkpoint;
        self.publish_pending.registry = self.publish_pending.registry or requested.registry;
        self.retryPublication();
        return !(requested.checkpoint and self.publish_pending.checkpoint) and
            !(requested.registry and self.publish_pending.registry);
    }

    fn retryPublicationLifecycle(context: *anyopaque) void {
        const self: *Daemon = @ptrCast(@alignCast(context));
        self.retryPublication();
    }

    pub fn persistenceHealth(self: *const Daemon) PersistenceHealth {
        return .{ .pending = self.publish_pending.checkpoint or self.publish_pending.registry, .last_error = self.last_publish_error };
    }

    pub fn retryPublication(self: *Daemon) void {
        var failure: ?anyerror = null;
        if (self.publish_pending.checkpoint) {
            if (self.writeCheckpoint()) |_| {
                self.publish_pending.checkpoint = false;
            } else |err| failure = err;
        }
        // Discovery describes live state, not checkpoint health. Neither a
        // failed snapshot nor a failed registry write should replay successful work.
        if (self.publish_pending.registry) {
            if (self.publishRegistry()) |_| {
                self.publish_pending.registry = false;
            } else |err| failure = err;
        }
        self.last_publish_error = failure;
    }

    // Step the transport without running the poll loop in lifecycle tests.
    fn advanceListener(self: *Daemon, now_ms: u64) !void {
        const was_attached = self.server.attached();
        _ = try self.server.acceptPending(&self.listener);
        _ = self.server.expirePendingHandshake(now_ms);
        if (self.server.pending_attachment != null) _ = self.server.advanceHandshake() catch {};
        if (was_attached != self.server.attached()) try self.publishRegistry();
    }

    fn advanceActive(self: *Daemon) !?[]const u8 {
        if (!self.server.attached()) return null;
        const input = try self.server.advanceSocket();
        if (!self.server.attached()) try self.publishRegistry();
        return input;
    }

    pub fn publish(self: *Daemon) !void {
        try self.writeCheckpoint();
        try self.publishRegistry();
    }

    fn writeCheckpoint(self: *Daemon) !void {
        try self.server.session.journal.flush();
        const saved_at = try checkpoint.writeVersion(self.durability_paths.checkpointPath().ptr, &self.server.session, self.legacy_checkpoint);
        self.server.noteCheckpoint(saved_at);
    }

    fn publishRegistry(self: *Daemon) !void {
        try registry.publish(self.paths.metadataPath().ptr, .{
            .id = self.paths.id,
            .pid = registry.currentPid(),
            .created_unix_seconds = self.created_unix_seconds,
            .window_count = self.server.session.openCount(),
            .attached = self.server.attached(),
            .name = self.server.session.name.?.bytes,
            .name_len = self.server.session.name.?.length,
            .backend_version = registry.BackendVersion.parse(@import("build_options").version),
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
    // Session deletion includes durable filesystem cleanup and may take longer
    // on slower CI disks than ordinary in-process poll-loop expectations.
    const deadline = monotonicNanoseconds() + 15 * std.time.ns_per_s;
    while (monotonicNanoseconds() < deadline) {
        if (registry.read(daemon.paths.metadataPath().ptr)) |_| {
            _ = c.usleep(1_000);
        } else |_| return;
    }
    return error.TestExpectedRuntimeRemoval;
}

test "new CLI session publishes only after its first window is installed" {
    const size: Size = .{ .columns = 120, .rows = 36 };
    var value = try Daemon.prepareNew(std.testing.allocator, size, "startup");
    defer value.deinit();
    try std.testing.expectError(error.RegistryReadFailed, registry.read(value.paths.metadataPath().ptr));
    try std.testing.expect(durability.checkpointMissing(value.durability_paths.checkpointPath().ptr));
    try std.testing.expect(durability.hasJournal(value.durability_paths.eventsPath().ptr));

    var runner: TestDaemonThread = .{ .daemon = &value };
    try runner.start("/bin/sh");
    defer runner.stopAndJoin();
    try expectMetadata(&value, false, 1);
    const saved = try checkpoint.summary(value.durability_paths.checkpointPath().ptr);
    try std.testing.expectEqualStrings("startup", saved.nameSlice());
}

test "durable owner lock protects live history even without registry metadata" {
    var daemon = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer daemon.deinit();
    _ = try daemon.server.session.createWindow("main");
    try daemon.publish();
    try registry.remove(daemon.paths.metadataPath().ptr);
    try std.testing.expectError(error.SessionAlreadyLive, Daemon.restore(std.testing.allocator, .{ .columns = 80, .rows = 24 }, daemon.paths.id));
    try std.testing.expectEqual(@as(usize, 1), daemon.server.session.openCount());
    try std.testing.expect(durability.hasJournal(daemon.durability_paths.eventsPath().ptr));
}

test "restore reclaims an unpublished orphan socket but preserves live sockets and unreadable metadata" {
    const size: Size = .{ .columns = 80, .rows = 24 };
    var original = try Daemon.create(std.testing.allocator, size);
    const paths = original.paths;
    defer durability.removeSession(original.durability_paths.eventsPath().ptr);
    _ = try original.server.session.createWindow("main");
    try original.publish();
    try registry.remove(paths.metadataPath().ptr);
    original.listener.deinit();
    original.server.deinit();
    original.owner.deinit();

    // Model the socket left after bind/listen and before metadata publication.
    // Closing a plain Unix socket leaves its filesystem entry intact.
    defer _ = c.unlink(paths.socketPath().ptr);
    const address = try std.Io.net.UnixAddress.init(paths.socketPath());
    {
        var listener = try address.listen(std.testing.io, .{ .kernel_backlog = 1 });
        defer listener.deinit(std.testing.io);
        // A full listen queue must not be mistaken for a missing endpoint.
        var peers: [4]transport.Connection = undefined;
        var count: usize = 0;
        defer for (peers[0..count]) |*peer| peer.deinit();
        while (count < peers.len) : (count += 1) {
            peers[count] = transport.Connection.connectNonblocking(paths.socketPath().ptr) catch break;
        }
        try std.testing.expect(count > 0 and count < peers.len);
        try std.testing.expectError(error.StaleSocketRemoveFailed, Daemon.restore(std.testing.allocator, size, paths.id));
        try std.testing.expectEqual(@as(c_int, 0), c.access(paths.socketPath().ptr, c.F_OK));
    }

    // An empty metadata file is unreadable, not absent.
    {
        const fd = c.open(paths.metadataPath().ptr, c.O_WRONLY | c.O_CREAT | c.O_EXCL, @as(c_int, 0o600));
        try std.testing.expect(fd >= 0);
        _ = c.close(fd);
        defer registry.remove(paths.metadataPath().ptr) catch {};
        try std.testing.expectError(error.RegistryReadFailed, Daemon.restore(std.testing.allocator, size, paths.id));
        try std.testing.expectEqual(@as(c_int, 0), c.access(paths.metadataPath().ptr, c.F_OK));
        try std.testing.expectEqual(@as(c_int, 0), c.access(paths.socketPath().ptr, c.F_OK));
    }

    var restored = try Daemon.restore(std.testing.allocator, size, paths.id);
    defer restored.deinit();
    try std.testing.expectEqual(@as(usize, 1), restored.server.session.openCount());
    _ = try registry.read(paths.metadataPath().ptr);
}

test "checkpoint failure leaves only checkpoint work pending" {
    var daemon = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer daemon.deinit();
    _ = try daemon.server.session.createWindow("main");
    const path = daemon.durability_paths.checkpointPath().ptr;
    const before = try checkpoint.summary(path);
    try std.testing.expectEqual(before.snapshotted_at, daemon.server.last_snapshotted_at);
    durability.injectTestFailure(.checkpoint_before_rename);
    defer durability.injectTestFailure(.none);
    try std.testing.expect(!Daemon.publishLifecycle(&daemon, .{ .checkpoint = true, .registry = true }));
    try std.testing.expect(daemon.persistenceHealth().pending);
    try std.testing.expectEqual(error.CheckpointWriteFailed, daemon.persistenceHealth().last_error.?);
    try std.testing.expectEqual(before.applied_sequence, (try checkpoint.summary(path)).applied_sequence);
    try std.testing.expectEqual(before.snapshotted_at, daemon.server.last_snapshotted_at);
    try std.testing.expectEqual(@as(usize, 1), (try registry.read(daemon.paths.metadataPath().ptr)).window_count);

    // Retrying a failed checkpoint must not repeat the successful registry write.
    try registry.remove(daemon.paths.metadataPath().ptr);
    daemon.retryPublication();
    try std.testing.expect(!daemon.persistenceHealth().pending);
    try std.testing.expect(daemon.persistenceHealth().last_error == null);
    const saved = try checkpoint.summary(path);
    try std.testing.expectEqual(daemon.server.session.journal.next_sequence - 1, saved.applied_sequence.?);
    try std.testing.expectEqual(saved.snapshotted_at, daemon.server.last_snapshotted_at);
    try std.testing.expectError(error.RegistryReadFailed, registry.read(daemon.paths.metadataPath().ptr));
}

test "attachment changes publish discovery without advancing the checkpoint" {
    const size: Size = .{ .columns = 80, .rows = 24 };
    var daemon = try Daemon.create(std.testing.allocator, size);
    defer daemon.deinit();
    daemon.server.observeLifecycle(&daemon, Daemon.publishLifecycle, Daemon.retryPublicationLifecycle);
    const path = daemon.durability_paths.checkpointPath().ptr;
    const before = (try checkpoint.summary(path)).applied_sequence;
    var peer = try transport.Connection.connect(daemon.paths.socketPath().ptr);
    defer peer.deinit();
    try @import("test_socket.zig").sendAttach(&peer, size);
    try std.testing.expect(try daemon.server.acceptPending(&daemon.listener));
    try std.testing.expect(try daemon.server.advanceHandshake());
    try std.testing.expect((try registry.read(daemon.paths.metadataPath().ptr)).attached);
    try std.testing.expectEqual(before, (try checkpoint.summary(path)).applied_sequence);
    try daemon.server.detach();
    try std.testing.expect(!(try registry.read(daemon.paths.metadataPath().ptr)).attached);
    try std.testing.expectEqual(before, (try checkpoint.summary(path)).applied_sequence);
}

test "checkpoint publication never outruns a failed journal flush" {
    var daemon = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer daemon.deinit();
    _ = try daemon.server.session.createWindow("main");
    try daemon.publish();
    const before = try durability.readCheckpoint(daemon.durability_paths.checkpointPath().ptr, std.testing.allocator);
    defer std.testing.allocator.free(before);
    try daemon.server.session.record(.client_attached, .{}, .none);
    durability.injectTestFailure(.append_sync);
    defer durability.injectTestFailure(.none);
    try std.testing.expectError(error.JournalSyncFailed, daemon.publish());
    try std.testing.expectError(error.JournalNeedsRecovery, daemon.publish());
    const after = try durability.readCheckpoint(daemon.durability_paths.checkpointPath().ptr, std.testing.allocator);
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "daemon persists canonical events before exposing its server" {
    var daemon = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer daemon.deinit();
    const initial = try durability.readEvents(daemon.durability_paths.eventsPath().ptr, std.testing.allocator);
    defer std.testing.allocator.free(initial);
    try std.testing.expect(std.mem.indexOf(u8, initial, "\"kind\":\"session_created\"") != null);

    try daemon.server.session.record(.resized, .{}, .{ .resize = .{ .columns = 120, .rows = 40 } });
    const updated = try durability.readEvents(daemon.durability_paths.eventsPath().ptr, std.testing.allocator);
    defer std.testing.allocator.free(updated);
    try std.testing.expect(std.mem.indexOf(u8, updated, "\"kind\":\"resized\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, updated, "\"detail\":\"resize:120x40\"") != null);
}

test "daemon restore repairs a torn journal suffix before new appends" {
    var original = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    const id = original.paths.id;
    _ = try original.server.session.createWindow("main");
    try original.publish();
    const next_sequence = original.server.session.journal.next_sequence;
    var torn_buffer: [64]u8 = undefined;
    const torn = try std.fmt.bufPrint(&torn_buffer, "{d}\tpartial", .{next_sequence});
    try durability.appendEvent(original.durability_paths.eventsPath().ptr, torn, false);
    try registry.remove(original.paths.metadataPath().ptr);
    original.listener.deinit();
    original.server.deinit();
    original.owner.deinit();
    original = undefined;

    var restored = try Daemon.restore(std.testing.allocator, .{ .columns = 80, .rows = 24 }, id);
    defer restored.deinit();
    try std.testing.expectEqual(@as(u64, @intCast(torn.len)), restored.server.session.journal.recovered_tail_bytes);
    try std.testing.expectEqual(next_sequence, try restored.server.session.journal.append(.client_attached, .{}, .none));
    try std.testing.expectEqual(next_sequence, try durability.lastEventSequence(restored.durability_paths.eventsPath().ptr));
    try std.testing.expectEqual(@as(usize, 1), restored.server.session.openCount());
}

test "restore replays committed window facts after a stale checkpoint" {
    var original = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    const id = original.paths.id;
    _ = try original.server.session.createWindow("main");
    try original.publish();
    const saved = try durability.readCheckpoint(original.durability_paths.checkpointPath().ptr, std.testing.allocator);
    defer std.testing.allocator.free(saved);
    try original.server.session.record(.window_renamed, .{ .window = 0 }, .{ .window_name = .fromSlice("new-name") });
    try registry.remove(original.paths.metadataPath().ptr);
    original.listener.deinit();
    original.server.deinit();
    original.owner.deinit();
    original = undefined;
    const paths = try durability.Paths.init(id);
    defer durability.removeSession(paths.eventsPath().ptr);
    var restored = try Daemon.restore(std.testing.allocator, .{ .columns = 80, .rows = 24 }, id);
    defer restored.deinit();
    try std.testing.expectEqualStrings("new-name", restored.server.session.active().nameSlice());
    const before = try checkpointSummarySequence(saved);
    const after = (try checkpoint.summary(paths.checkpointPath().ptr)).applied_sequence.?;
    try std.testing.expect(after > before);
}

test "legacy checkpoint is not promoted to an unverified watermark" {
    var original = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    const id = original.paths.id;
    _ = try original.server.session.createWindow("first");
    try original.publish();
    const paths = original.durability_paths;
    try durability.writeCheckpoint(paths.checkpointPath().ptr, "yam-checkpoint-v1\nname\tsession\nsnapshotted_at\t0\nactive\t0\nwindow\t0\t0\tfirst\nfocus\t0\t0\ntree\t0\t0\t1\t1\nnode\t0\t0\tp\t0\n");
    try registry.remove(original.paths.metadataPath().ptr);
    original.listener.deinit();
    original.server.deinit();
    original.owner.deinit();
    var restored = try Daemon.restore(std.testing.allocator, .{ .columns = 80, .rows = 24 }, id);
    defer restored.deinit();
    try std.testing.expect((try checkpoint.summary(paths.checkpointPath().ptr)).applied_sequence == null);
}

test "restore rebuilds a checkpoint truncated at a window boundary" {
    var original = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    const id = original.paths.id;
    _ = try original.server.session.createWindow("first");
    _ = try original.server.session.createWindow("second");
    try original.publish();
    const paths = original.durability_paths;
    const bytes = try durability.readCheckpoint(paths.checkpointPath().ptr, std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    const boundary = std.mem.indexOf(u8, bytes, "window\t1\t") orelse return error.TestUnexpectedResult;
    try durability.writeCheckpoint(paths.checkpointPath().ptr, bytes[0..boundary]);
    try registry.remove(original.paths.metadataPath().ptr);
    original.listener.deinit();
    original.server.deinit();
    original.owner.deinit();
    var restored = try Daemon.restore(std.testing.allocator, .{ .columns = 80, .rows = 24 }, id);
    defer restored.deinit();
    try std.testing.expectEqual(@as(usize, 2), restored.server.session.openCount());
}

test "restore replays a new split without spawning or replaying input" {
    var original = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    const id = original.paths.id;
    _ = try original.server.session.createWindow("main");
    try original.publish();
    _ = try original.server.session.journal.appendBatch(&.{.{ .kind = .pane_split, .target = .{ .window = 0, .pane = 1 }, .detail = .{ .split = .vertical }, .split_source = 0 }});
    try original.server.session.record(.pane_input_accepted, .{ .window = 0, .pane = 1 }, .{ .bytes = 42 });
    try registry.remove(original.paths.metadataPath().ptr);
    original.listener.deinit();
    original.server.deinit();
    original.owner.deinit();
    original = undefined;
    var restored = try Daemon.restore(std.testing.allocator, .{ .columns = 80, .rows = 24 }, id);
    defer restored.deinit();
    try std.testing.expectEqual(@as(usize, 2), restored.server.session.active().paneCount());
    var panes = restored.server.session.active().panes.valueIterator();
    while (panes.next()) |pane| {
        try std.testing.expect(pane.handle == null);
        try std.testing.expect(!pane.inputPending());
    }
    try std.testing.expectEqual(@as(usize, 0), restored.server.session.journal.events.items.len);
}

test "restore replays a pane closure and its sibling focus after node compaction" {
    var original = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    const id = original.paths.id;
    _ = try original.server.session.createWindow("main");
    const window = original.server.session.active();
    _ = try window.splitFocused(.horizontal);
    window.focused_pane = 0;
    const partner = try window.splitFocused(.vertical);
    window.focused_pane = 0;
    try original.publish();
    try original.server.session.closePane(0, 0, false, null);
    try std.testing.expectEqual(partner, window.focused_pane.?);
    try registry.remove(original.paths.metadataPath().ptr);
    original.listener.deinit();
    original.server.deinit();
    original.owner.deinit();
    original = undefined;
    var restored = try Daemon.restore(std.testing.allocator, .{ .columns = 80, .rows = 24 }, id);
    defer restored.deinit();
    try std.testing.expectEqual(partner, restored.server.session.active().focused_pane.?);
}

test "restore replays final pane exit and replacement window atomically" {
    var original = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    const id = original.paths.id;
    const first = try original.server.session.createWindow("first");
    const second = try original.server.session.createWindow("second");
    try original.publish();
    try original.server.session.closePane(first, 0, true, null);
    try registry.remove(original.paths.metadataPath().ptr);
    original.listener.deinit();
    original.server.deinit();
    original.owner.deinit();
    original = undefined;
    var restored = try Daemon.restore(std.testing.allocator, .{ .columns = 80, .rows = 24 }, id);
    defer restored.deinit();
    try std.testing.expectEqual(@as(usize, 1), restored.server.session.openCount());
    try std.testing.expectEqual(second, restored.server.session.active_window);
    try std.testing.expectEqualStrings("second", restored.server.session.active().nameSlice());
}

test "resize replay preserves geometry across checkpoint node compaction" {
    const geometry_mod = @import("mux_geometry.zig");
    var original = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    const id = original.paths.id;
    const window_id = try original.server.session.createWindow("main");
    const window = &original.server.session.windows[window_id].?;
    const removed = try window.splitFocused(.vertical);
    try std.testing.expect(window.removePane(removed));
    _ = try window.splitFocused(.vertical);
    try original.publish();
    const runtime_nodes = window.tree.nodes.items.len;
    try std.testing.expect(try original.server.session.resizePane(window_id, 0, .down, .{ .x = 0, .y = 0, .width = 80, .height = 24 }, 2));
    const expected = try geometry_mod.capture(&window.tree);
    try registry.remove(original.paths.metadataPath().ptr);
    original.listener.deinit();
    original.server.deinit();
    original.owner.deinit();
    original = undefined;
    var restored = try Daemon.restore(std.testing.allocator, .{ .columns = 80, .rows = 24 }, id);
    defer restored.deinit();
    try std.testing.expect(restored.server.session.active().tree.nodes.items.len < runtime_nodes);
    try std.testing.expectEqualDeep(expected, try geometry_mod.capture(&restored.server.session.active().tree));
}

test "unsupported legacy split replay preserves checkpoint evidence" {
    var original = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    const id = original.paths.id;
    _ = try original.server.session.createWindow("main");
    try original.publish();
    const saved = try durability.readCheckpoint(original.durability_paths.checkpointPath().ptr, std.testing.allocator);
    defer std.testing.allocator.free(saved);
    try original.server.session.record(.pane_split, .{ .window = 0, .pane = 1 }, .{ .split = .vertical });
    try registry.remove(original.paths.metadataPath().ptr);
    original.listener.deinit();
    original.server.deinit();
    original.owner.deinit();
    original = undefined;
    const paths = try durability.Paths.init(id);
    defer durability.removeSession(paths.eventsPath().ptr);
    try std.testing.expectError(error.JournalReplayUnsupported, Daemon.restore(std.testing.allocator, .{ .columns = 80, .rows = 24 }, id));
    const after = try durability.readCheckpoint(paths.checkpointPath().ptr, std.testing.allocator);
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(saved, after);
}

fn checkpointSummarySequence(bytes: []const u8) !u64 {
    var session = @import("session.zig").Session.initForRestore(std.testing.allocator);
    defer session.deinit();
    return (try checkpoint.restoreBytes(bytes, &session)).applied_sequence.?;
}

test "restore refuses a checkpoint ahead of the journal" {
    var original = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    const id = original.paths.id;
    _ = try original.server.session.createWindow("main");
    const tail = original.server.session.journal.next_sequence;
    // Model a persisted checkpoint whose journal record was lost.
    original.server.session.journal.next_sequence += 1;
    try original.publish();
    original.server.session.journal.next_sequence = tail;
    try registry.remove(original.paths.metadataPath().ptr);
    original.listener.deinit();
    original.server.deinit();
    original.owner.deinit();
    original = undefined;
    const paths = try durability.Paths.init(id);
    defer durability.removeSession(paths.eventsPath().ptr);
    try std.testing.expectError(error.CheckpointAheadOfJournal, Daemon.restore(std.testing.allocator, .{ .columns = 80, .rows = 24 }, id));
    try std.testing.expect((try checkpoint.summary(paths.checkpointPath().ptr)).applied_sequence != null);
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
    original.owner.deinit();
    original = undefined;

    var restored = try Daemon.restore(std.testing.allocator, .{ .columns = 80, .rows = 24 }, id);
    defer restored.deinit();
    try std.testing.expectEqual(next_sequence, restored.server.session.journal.next_sequence);
    try std.testing.expectEqual(@as(usize, 0), restored.server.session.journal.events.items.len);
    try std.testing.expectEqual(next_sequence, try restored.server.session.journal.append(.resized, .{}, .{ .resize = .{ .columns = 120, .rows = 40 } }));

    const events = try durability.readEvents(restored.durability_paths.eventsPath().ptr, std.testing.allocator);
    defer std.testing.allocator.free(events);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, events, "\"kind\":\"session_created\""));
    var prefix: [32]u8 = undefined;
    const sequence_prefix = try std.fmt.bufPrint(&prefix, "\"first_sequence\":{d},", .{next_sequence});
    var matching_lines: usize = 0;
    var lines = std.mem.splitScalar(u8, events, '\n');
    while (lines.next()) |line| if (std.mem.indexOf(u8, line, sequence_prefix) != null) {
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
        if (daemon.server.attached()) break;
    }
    try std.testing.expect(daemon.server.attached());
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
        if (daemon.server.attached()) break;
    }
    hello.clearRetainingCapacity();
    try protocol.encodeBytes(.detach, "", &hello, std.testing.allocator);
    _ = try client.write(hello.items);
    for (0..100) |_| {
        _ = try daemon.advanceActive();
        if (!daemon.server.attached()) break;
    }
    try std.testing.expect(!daemon.server.attached());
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
        if (daemon.server.attached()) break;
    }
    try std.testing.expect(daemon.server.attached());
    try std.testing.expectEqual(@as(usize, 1), daemon.server.session.openCount());

    hello.clearRetainingCapacity();
    try protocol.encodeBytes(.detach, "", &hello, std.testing.allocator);
    _ = try first.write(hello.items);
    for (0..100) |_| {
        _ = try daemon.advanceActive();
        if (!daemon.server.attached()) break;
    }
    try std.testing.expect(!daemon.server.attached());

    var second = try transport.Connection.connect(daemon.paths.socketPath().ptr);
    defer second.deinit();
    hello.clearRetainingCapacity();
    try protocol.encodeFixed(protocol.Attach, .attach, protocol.Attach.init(120, 40), &hello, std.testing.allocator);
    _ = try second.write(hello.items);
    for (0..100) |_| {
        try daemon.advanceListener(0);
        if (daemon.server.attached()) break;
    }
    try std.testing.expect(daemon.server.attached());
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
    try std.testing.expect(std.mem.indexOf(u8, events, "\"kind\":\"pane_split\",\"window\":0,\"pane\":1,\"detail\":\"split:vertical\"") != null);
}

test "closing the final pane acknowledges before stopping the daemon" {
    const protocol = @import("protocol.zig");
    var daemon = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer daemon.deinit();
    const shell = "/bin/sh";
    var runner = TestDaemonThread{ .daemon = &daemon };
    try runner.start(shell.ptr);
    defer runner.stopAndJoin();
    const request = protocol.Control{ .version_ = protocol.Control.version, .operation = @backingInt(protocol.Control.Operation.pane_close), .direction = 0 };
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
        .operation = @backingInt(protocol.Control.Operation.split),
        .direction = @backingInt(protocol.Control.Direction.vertical),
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

test "control send leaves the journal unchanged and receipt-only focus does not publish projections" {
    const protocol = @import("protocol.zig");
    var daemon = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer daemon.deinit();
    const target = try daemon.server.session.createWindow("main");
    try daemon.publish();
    const path = daemon.durability_paths.checkpointPath().ptr;
    const before = (try checkpoint.summary(path)).applied_sequence.?;
    const retry: @import("request_receipt.zig").Request = .{ .id = @splat(1), .base_sequence = before + 1 };
    const fd = c.yam_state_open_readonly(daemon.durability_paths.eventsPath().ptr);
    try std.testing.expect(fd >= 0);
    defer _ = c.close(fd);
    var journal_bytes_before: u64 = 0;
    try std.testing.expect(c.yam_state_file_size(fd, &journal_bytes_before));
    try registry.remove(daemon.paths.metadataPath().ptr);
    var runner = TestDaemonThread{ .daemon = &daemon };
    try runner.start("/bin/sh");
    defer runner.stopAndJoin();

    var request: protocol.Control = .{ .version_ = protocol.Control.version, .operation = @backingInt(protocol.Control.Operation.pane_send_keys), .direction = 0, .window_id = target, .pane_id = 0 };
    const sent = try client_mod.requestControl(daemon.paths.socketPath().ptr, request, "x");
    try std.testing.expectEqual(target, sent.window_id);
    try std.testing.expectEqual(@as(u32, 0), sent.pane_id);
    try std.testing.expectError(error.RequestUnsupported, client_mod.requestControlRetry(daemon.paths.socketPath().ptr, request, "x", retry));
    var journal_bytes_after: u64 = 0;
    try std.testing.expect(c.yam_state_file_size(fd, &journal_bytes_after));
    try std.testing.expectEqual(journal_bytes_before, journal_bytes_after);
    try std.testing.expectEqual(before, (try checkpoint.summary(path)).applied_sequence.?);
    try std.testing.expectError(error.RegistryReadFailed, registry.read(daemon.paths.metadataPath().ptr));

    request.operation = @backingInt(protocol.Control.Operation.pane_focus);
    const first = try client_mod.requestControlRetry(daemon.paths.socketPath().ptr, request, "", retry);
    const second = try client_mod.requestControlRetry(daemon.paths.socketPath().ptr, request, "", retry);
    try std.testing.expectEqualDeep(first, second);
    try std.testing.expectEqual(before, (try checkpoint.summary(path)).applied_sequence.?);
    try std.testing.expectError(error.RegistryReadFailed, registry.read(daemon.paths.metadataPath().ptr));

    request.operation = @backingInt(protocol.Control.Operation.window_rename);
    _ = try client_mod.requestControl(daemon.paths.socketPath().ptr, request, "renamed");
    try std.testing.expectEqual(before + 2, (try checkpoint.summary(path)).applied_sequence.?);
    try std.testing.expectError(error.RegistryReadFailed, registry.read(daemon.paths.metadataPath().ptr));

    request.operation = @backingInt(protocol.Control.Operation.window_create);
    _ = try client_mod.requestControl(daemon.paths.socketPath().ptr, request, "second");
    runner.stopAndJoin();
    try std.testing.expectEqual(@as(usize, 2), (try registry.read(daemon.paths.metadataPath().ptr)).window_count);
    const facts = daemon.server.session.journal.eventsSince(before + 1);
    try std.testing.expectEqual(.request_recorded, facts[0].kind);
    try std.testing.expectEqual(.window_renamed, facts[1].kind);
}

test "durable control retry returns its original outcome before and after restart" {
    const protocol = @import("protocol.zig");
    var original = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    const id = original.paths.id;
    _ = try original.server.session.createWindow("main");
    try original.publish();
    var original_owned = true;
    defer if (original_owned) original.deinit();
    const request = protocol.Control.split(.vertical);
    const retry: @import("request_receipt.zig").Request = .{ .id = @splat(1), .base_sequence = original.server.session.journal.next_sequence };
    var runner = TestDaemonThread{ .daemon = &original };
    try runner.start("/bin/sh");
    defer runner.stopAndJoin();
    const first = try client_mod.requestControlRetry(original.paths.socketPath().ptr, request, "", retry);
    const second = try client_mod.requestControlRetry(original.paths.socketPath().ptr, request, "", retry);
    try std.testing.expectEqualDeep(first, second);
    try std.testing.expectError(error.RequestConflict, client_mod.requestControlRetry(original.paths.socketPath().ptr, request, "different", retry));
    runner.stopAndJoin();
    try std.testing.expectEqual(@as(usize, 2), original.server.session.active().paneCount());
    original_owned = false;
    try registry.remove(original.paths.metadataPath().ptr);
    original.listener.deinit();
    original.server.deinit();
    original.owner.deinit();
    original = undefined;
    var restored = try Daemon.restore(std.testing.allocator, .{ .columns = 80, .rows = 24 }, id);
    defer restored.deinit();
    var restarted = TestDaemonThread{ .daemon = &restored };
    try restarted.start("/bin/sh");
    defer restarted.stopAndJoin();
    const third = try client_mod.requestControlRetry(restored.paths.socketPath().ptr, request, "", retry);
    try std.testing.expectEqualDeep(first, third);
    restarted.stopAndJoin();
    try std.testing.expectEqual(@as(usize, 2), restored.server.session.active().paneCount());
    try std.testing.expectEqual(@as(usize, 0), restored.server.session.journal.events.items.len);
}

test "targeted final-pane close does not select another background window" {
    const protocol = @import("protocol.zig");
    var daemon = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer daemon.deinit();
    const active = try daemon.server.session.createWindow("active");
    const target = try daemon.server.session.createWindow("target");
    _ = try daemon.server.session.createWindow("other");
    const before = daemon.server.session.journal.events.items.len;
    var runner = TestDaemonThread{ .daemon = &daemon };
    try runner.start("/bin/sh");
    defer runner.stopAndJoin();
    const request = protocol.Control{ .version_ = protocol.Control.version, .operation = @backingInt(protocol.Control.Operation.pane_close), .direction = 0, .window_id = target, .pane_id = 0 };
    _ = try client_mod.requestControl(daemon.paths.socketPath().ptr, request, "");
    runner.stopAndJoin();
    try std.testing.expectEqual(active, daemon.server.session.active_window);
    try std.testing.expect(daemon.server.session.windows[target] == null);
    const facts = daemon.server.session.journal.events.items[before..];
    try std.testing.expectEqual(@as(usize, 2), facts.len);
    try std.testing.expectEqual(@as(u8, 2), facts[0].batch_count);
    for (facts) |event| try std.testing.expect(event.kind != .window_selected);
}

test "cross-window control focus validates before selecting and commits one batch" {
    const protocol = @import("protocol.zig");
    var daemon = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer daemon.deinit();
    const active = try daemon.server.session.createWindow("active");
    const target = try daemon.server.session.createWindow("target");
    _ = try daemon.server.session.windows[target].?.splitFocused(.vertical);
    const before = daemon.server.session.journal.events.items.len;
    var runner = TestDaemonThread{ .daemon = &daemon };
    try runner.start("/bin/sh");
    defer runner.stopAndJoin();
    const request = protocol.Control{ .version_ = protocol.Control.version, .operation = @backingInt(protocol.Control.Operation.pane_focus), .direction = 0, .window_id = target, .pane_id = 0 };
    try std.testing.expectError(error.InvalidControlCommand, client_mod.requestControl(daemon.paths.socketPath().ptr, request, "invalid"));
    const listing = try client_mod.requestInspect(daemon.paths.socketPath().ptr, std.testing.allocator);
    defer std.testing.allocator.free(listing);
    try std.testing.expect(std.mem.indexOf(u8, listing, "active_window=0\n") != null);
    _ = try client_mod.requestControl(daemon.paths.socketPath().ptr, request, "");
    runner.stopAndJoin();
    try std.testing.expectEqual(@as(u16, 0), active);
    try std.testing.expectEqual(target, daemon.server.session.active_window);
    const facts = daemon.server.session.journal.events.items[before..];
    try std.testing.expectEqual(@as(usize, 2), facts.len);
    try std.testing.expectEqual(@as(u8, 2), facts[0].batch_count);
    try std.testing.expectEqual(@as(u8, 1), facts[1].batch_index);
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
    var received: std.ArrayListUnmanaged(u8) = .empty;
    defer received.deinit(std.testing.allocator);
    const deadline = transport.monotonicMilliseconds() + 5_000;
    const accepted = try second.waitFrame(&received, std.testing.allocator, deadline);
    try std.testing.expectEqual(protocol.Tag.accepted, accepted.tag);
    protocol.consume(&received, accepted);
    const probe = try second.waitFrame(&received, std.testing.allocator, deadline);
    try std.testing.expectEqual(protocol.Tag.output, probe.tag);
    try std.testing.expectEqualStrings(@import("terminal_appearance.zig").subscribe ++ @import("terminal_appearance.zig").query_colors, probe.payload);
    protocol.consume(&received, probe);
    const redraw = try second.waitFrame(&received, std.testing.allocator, deadline);
    try std.testing.expectEqual(protocol.Tag.output, redraw.tag);
    try std.testing.expect(std.mem.indexOf(u8, redraw.payload, "\x1b[2J") != null);
    try expectMetadata(&daemon, true, 1);

    // Window creation is a server-owned layout mutation; its metadata must be
    // refreshed from the daemon lifecycle observer, not from the client.
    message.clearRetainingCapacity();
    try protocol.encodeBytes(.input, "\x01c", &message, std.testing.allocator);
    try std.testing.expectEqual(message.items.len, try second.write(message.items));
    try expectMetadata(&daemon, true, 2);

    try client_mod.requestDelete(daemon.paths.socketPath().ptr);
    try expectRuntimeRemoved(&daemon);
    runner.join();
    try std.testing.expectError(error.RegistryReadFailed, registry.read(daemon.paths.metadataPath().ptr));
    try std.testing.expectError(error.JournalReadFailed, durability.readEvents(daemon.durability_paths.eventsPath().ptr, std.testing.allocator));
}

test "full history retains the last exited pane and still allows live deletion" {
    var daemon = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer daemon.deinit();
    const shell = "/bin/sh";
    const window = try daemon.server.session.createWindow("main");
    var handle = try @import("pane.zig").Handle.spawnInSession(shell, "exit 0", null, 80, 24, null);
    daemon.server.session.windows[window].?.attachHandle(0, handle) catch |err| {
        handle.deinit();
        return err;
    };
    const sequence = daemon.server.session.journal.next_sequence;
    const fd = c.yam_state_open_recovery(daemon.durability_paths.eventsPath().ptr);
    try std.testing.expect(fd >= 0);
    defer _ = c.close(fd);
    // Only the append size guard is exercised here, not recovery of this
    // deliberately sparse fixture.
    const ordinary_limit = durability.max_journal_bytes - @import("journal_codec.zig").max_transaction_bytes;
    try std.testing.expect(c.yam_state_truncate_recovery(fd, ordinary_limit));

    var runner = TestDaemonThread{ .daemon = &daemon };
    try runner.start(shell);
    defer runner.stopAndJoin();
    const socket = daemon.paths.socketPath().ptr;
    const deadline = monotonicNanoseconds() + test_timeout_ns;
    while (true) {
        const inspect = try client_mod.requestInspect(socket, std.testing.allocator);
        defer std.testing.allocator.free(inspect);
        if (std.mem.indexOf(u8, inspect, "journal_full=1\n") != null) {
            try std.testing.expect(std.mem.indexOf(u8, inspect, "journal_needs_recovery=0\n") != null);
            break;
        }
        if (monotonicNanoseconds() >= deadline) return error.TestExpectedJournalFull;
        _ = c.usleep(1_000);
    }

    const protocol = @import("protocol.zig");
    var client = try transport.Connection.connect(socket);
    defer client.deinit();
    var message: std.ArrayListUnmanaged(u8) = .empty;
    defer message.deinit(std.testing.allocator);
    try protocol.encodeFixed(protocol.Attach, .attach, protocol.Attach.init(100, 30), &message, std.testing.allocator);
    try std.testing.expectEqual(message.items.len, try client.write(message.items));
    try expectAccepted(&client);
    try expectMetadata(&daemon, true, 1);

    message.clearRetainingCapacity();
    // Input to the closed PTY, prefix split, and prefix detach in one frame.
    try protocol.encodeBytes(.input, "unused\x01v\x01d", &message, std.testing.allocator);
    try std.testing.expectEqual(message.items.len, try client.write(message.items));
    try expectMetadata(&daemon, false, 1);
    try std.testing.expectError(error.JournalLimitReached, client_mod.requestSplit(socket, .vertical));
    var size: u64 = 0;
    try std.testing.expect(c.yam_state_file_size(fd, &size));
    try std.testing.expectEqual(@as(u64, ordinary_limit), size);

    try client_mod.requestDelete(socket);
    try expectRuntimeRemoved(&daemon);
    runner.join();
    try std.testing.expect(daemon.server.delete_requested);
    try std.testing.expectEqual(sequence + 2, daemon.server.session.journal.next_sequence);
    try std.testing.expect(c.yam_state_file_size(fd, &size));
    try std.testing.expect(size > ordinary_limit and size <= durability.max_journal_bytes);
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
