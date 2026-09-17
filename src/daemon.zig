const std = @import("std");
const attachment = @import("attachment.zig");
const registry = @import("registry.zig");
const server_mod = @import("server.zig");
const transport = @import("transport.zig");

/// Owns the externally discoverable lifetime of one durable session server.
/// The listener socket is authoritative; metadata is only a discoverable hint
/// and is published atomically after the socket is listening.
pub const Daemon = struct {
    paths: registry.Paths,
    listener: transport.Listener,
    server: server_mod.Server,
    created_unix_seconds: i64,

    pub fn create(allocator: std.mem.Allocator, size: attachment.Size) !Daemon {
        const id = try transport.SessionId.generate();
        const paths = try registry.Paths.init(id);
        var listener = try transport.Listener.create(paths.socketPath().ptr);
        errdefer listener.deinit();
        var server = try server_mod.Server.initDetached(allocator, size);
        errdefer server.deinit();
        const value: Daemon = .{
            .paths = paths,
            .listener = listener,
            .server = server,
            .created_unix_seconds = registry.nowUnixSeconds(),
        };
        try value.publish();
        return value;
    }

    pub fn deinit(self: *Daemon) void {
        registry.remove(self.paths.metadataPath().ptr) catch {};
        self.listener.deinit();
        self.server.deinit();
        self.* = undefined;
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
        try registry.publish(self.paths.metadataPath().ptr, .{
            .id = self.paths.id,
            .pid = registry.currentPid(),
            .created_unix_seconds = self.created_unix_seconds,
            .window_count = self.server.session.openCount(),
            .attached = self.server.attachment.attached(),
        });
    }
};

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

test "daemon publishes listener-backed session metadata" {
    var daemon = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer daemon.deinit();
    try std.testing.expect(daemon.listener.fd() >= 0);
    try std.testing.expect(std.mem.endsWith(u8, daemon.paths.socketPath(), ".sock"));
    try std.testing.expect(std.mem.endsWith(u8, daemon.paths.metadataPath(), ".meta"));
}
