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

test "daemon publishes listener-backed session metadata" {
    var daemon = try Daemon.create(std.testing.allocator, .{ .columns = 80, .rows = 24 });
    defer daemon.deinit();
    try std.testing.expect(daemon.listener.fd() >= 0);
    try std.testing.expect(std.mem.endsWith(u8, daemon.paths.socketPath(), ".sock"));
    try std.testing.expect(std.mem.endsWith(u8, daemon.paths.metadataPath(), ".meta"));
}
