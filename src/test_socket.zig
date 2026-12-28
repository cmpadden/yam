const std = @import("std");
const protocol = @import("protocol.zig");
const transport = @import("transport.zig");
const Size = @import("geometry.zig").Size;

pub const Path = @import("test_socket_path.zig").Path;

pub const Pair = struct {
    client: transport.Connection,
    incoming: transport.Connection,

    pub fn open() !Pair {
        var endpoint = try Path.create();
        defer endpoint.deinit();
        var listener = try transport.Listener.create(&endpoint.socket);
        defer listener.deinit();
        var client = try transport.Connection.connect(&endpoint.socket);
        errdefer client.deinit();
        try transport.waitReady(listener.fd(), @import("c").POLLIN, transport.monotonicMilliseconds() + 1000);
        return .{ .client = client, .incoming = listener.accept() orelse return error.TestExpectedConnection };
    }
};

pub fn sendAttach(client: *transport.Connection, size: Size) !void {
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    try protocol.encodeFixed(protocol.Attach, .attach, protocol.Attach.fromSize(size), &bytes, std.testing.allocator);
    try std.testing.expectEqual(bytes.items.len, try client.write(bytes.items));
}

pub fn attach(server: anytype, size: Size) !transport.Connection {
    var pair = try Pair.open();
    errdefer pair.client.deinit();
    {
        errdefer pair.incoming.deinit();
        try sendAttach(&pair.client, size);
        try server.beginHandshake(pair.incoming);
    }
    try std.testing.expect(try server.advanceHandshake());
    return pair.client;
}
