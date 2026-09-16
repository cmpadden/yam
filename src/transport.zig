const std = @import("std");

const c = @cImport({
    @cInclude("transport_bridge.h");
    @cInclude("unistd.h");
});

pub const Listener = struct {
    raw: *c.YamListener,

    pub fn create(path: [*:0]const u8) !Listener {
        return .{ .raw = c.yam_listener_create(path) orelse return error.ListenFailed };
    }

    pub fn accept(self: *Listener) ?Connection {
        return .{ .raw = c.yam_listener_accept(self.raw) orelse return null };
    }

    pub fn fd(self: Listener) c_int {
        return c.yam_listener_fd(self.raw);
    }

    pub fn deinit(self: *Listener) void {
        c.yam_listener_destroy(self.raw);
        self.* = undefined;
    }
};

pub const Connection = struct {
    raw: *c.YamConnection,

    pub fn connect(path: [*:0]const u8) !Connection {
        return .{ .raw = c.yam_connection_connect(path) orelse return error.ConnectFailed };
    }

    pub fn fd(self: Connection) c_int {
        return c.yam_connection_fd(self.raw);
    }

    pub fn deinit(self: *Connection) void {
        c.yam_connection_destroy(self.raw);
        self.* = undefined;
    }
};

test "owner-only Unix listener accepts a nonblocking local connection" {
    const path = "/tmp/yam-transport-test.sock";
    var listener = try Listener.create(path);
    defer listener.deinit();
    var client = try Connection.connect(path);
    defer client.deinit();

    var accepted: ?Connection = null;
    for (0..100) |_| {
        if (listener.accept()) |connection| {
            accepted = connection;
            break;
        }
        _ = c.usleep(1_000);
    }
    var server = accepted orelse return error.TestExpectedConnection;
    defer server.deinit();
    try std.testing.expect(listener.fd() >= 0);
    try std.testing.expect(client.fd() >= 0);
    try std.testing.expect(server.fd() >= 0);
}
