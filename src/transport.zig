const std = @import("std");
const protocol = @import("protocol.zig");

const c = @cImport({
    @cDefine("_FORTIFY_SOURCE", "0");
    @cInclude("poll.h");
    @cInclude("transport_bridge.h");
    @cInclude("unistd.h");
});

pub fn processAlive(pid: c_int) bool {
    return c.yam_process_alive(pid);
}

/// Performs the complete same-UID registry probe. A bare successful connect
/// is insufficient: the daemon must accept an empty `.ping` and return an
/// empty `.accepted` frame before the bounded deadline.
pub fn reachable(path: [*:0]const u8) bool {
    var connection = Connection.connect(path) catch return false;
    defer connection.deinit();
    if (!connection.isSameUser()) return false;
    var ping: std.ArrayListUnmanaged(u8) = .empty;
    defer ping.deinit(std.heap.c_allocator);
    protocol.encodeBytes(.ping, "", &ping, std.heap.c_allocator) catch return false;
    connection.writeAll(ping.items, 250) catch return false;

    var received: std.ArrayListUnmanaged(u8) = .empty;
    defer received.deinit(std.heap.c_allocator);
    var poll_fd = [_]c.pollfd{.{ .fd = connection.fd(), .events = c.POLLIN, .revents = 0 }};
    if (c.poll(&poll_fd, 1, 250) <= 0) return false;
    _ = connection.readInto(&received, std.heap.c_allocator) catch return false;
    const message = (protocol.decode(&received) catch return false) orelse return false;
    return message.tag == .accepted and message.payload.len == 0;
}

pub fn runtimeRoot(buffer: []u8) ![:0]const u8 {
    if (buffer.len == 0 or !c.yam_runtime_root(buffer.ptr, buffer.len)) return error.RuntimeRootFailed;
    const length = std.mem.indexOfScalar(u8, buffer, 0) orelse return error.RuntimeRootFailed;
    return buffer[0..length :0];
}

/// Canonical UUIDv7 identifier. Its first 48 bits encode Unix milliseconds,
/// so the standard UUID text remains lexicographically time-sortable.
pub const SessionId = struct {
    pub const length = 36;
    bytes: [length]u8 = undefined,

    pub fn generate() !SessionId {
        var value: SessionId = undefined;
        var terminated: [length + 1]u8 = undefined;
        if (!c.yam_session_id_generate(&terminated, terminated.len)) return error.RandomFailed;
        @memcpy(&value.bytes, terminated[0..length]);
        return value;
    }

    pub fn parse(value: []const u8) !SessionId {
        if (!valid(value)) return error.InvalidSessionId;
        var id: SessionId = undefined;
        @memcpy(&id.bytes, value);
        return id;
    }

    pub fn valid(value: []const u8) bool {
        if (value.len != length) return false;
        const punctuation = [_]usize{ 8, 13, 18, 23 };
        for (punctuation) |index| if (value[index] != '-') return false;
        for (value, 0..) |byte, index| {
            if (std.mem.indexOfScalar(usize, &punctuation, index) == null and !std.ascii.isHex(byte)) return false;
        }
        return value[14] == '7' and (value[19] == '8' or value[19] == '9' or value[19] == 'a' or value[19] == 'b');
    }

    pub fn slice(self: *const SessionId) []const u8 {
        return &self.bytes;
    }
};

/// Builds `<runtime-root>/<session-id>.<suffix>` and NUL terminates it for
/// metadata and other non-socket transport C APIs.
pub fn sessionPath(buffer: []u8, root: []const u8, id: SessionId, suffix: []const u8) ![:0]const u8 {
    const path = try std.fmt.bufPrint(buffer, "{s}/{s}.{s}", .{ root, id.slice(), suffix });
    if (path.len >= buffer.len) return error.PathTooLong;
    buffer[path.len] = 0;
    return buffer[0..path.len :0];
}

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

    pub fn isSameUser(self: Connection) bool {
        return c.yam_connection_is_same_user(self.raw);
    }

    pub const Read = union(enum) { bytes: usize, eof, would_block };

    pub fn read(self: *Connection, bytes: []u8) !Read {
        const count = c.yam_connection_read(self.raw, bytes.ptr, bytes.len);
        if (count > 0) return .{ .bytes = @intCast(count) };
        if (count == 0) return .eof;
        if (count == -2) return .would_block;
        return error.ReadFailed;
    }

    /// A zero-length result means the stream would block. The caller retains
    /// and retries its suffix after POLLOUT, just like pane input/output.
    pub fn write(self: *Connection, bytes: []const u8) !usize {
        const count = c.yam_connection_write(self.raw, bytes.ptr, bytes.len);
        if (count < 0) return error.WriteFailed;
        return @intCast(count);
    }

    /// Completes one bounded control transaction. Callers that do not own an
    /// event loop (CLI commands and registry probes) cannot treat a partial
    /// nonblocking write as a failed protocol frame.
    pub fn writeAll(self: *Connection, bytes: []const u8, timeout_ms: c_int) !void {
        var remaining = bytes;
        while (remaining.len != 0) {
            const written = try self.write(remaining);
            if (written != 0) {
                remaining = remaining[written..];
                continue;
            }
            var poll_fd = [_]c.pollfd{.{ .fd = self.fd(), .events = c.POLLOUT, .revents = 0 }};
            if (c.poll(&poll_fd, 1, timeout_ms) <= 0) return error.WriteTimeout;
            if ((poll_fd[0].revents & (c.POLLERR | c.POLLHUP | c.POLLNVAL)) != 0) return error.WriteFailed;
        }
    }

    /// Restricts each bridge write for deterministic partial-write tests.
    pub fn setWriteLimitForTest(self: *Connection, limit: usize) void {
        c.yam_connection_set_write_limit(self.raw, limit);
    }

    /// Appends one currently readable chunk. `false` means the socket has no
    /// new bytes yet; EOF and permanent errors remain distinct so a server can
    /// detach only after a completed attachment has actually gone away.
    pub fn readInto(self: *Connection, destination: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator) !bool {
        var buffer: [4096]u8 = undefined;
        return switch (try self.read(&buffer)) {
            .bytes => |count| {
                try destination.appendSlice(allocator, buffer[0..count]);
                return true;
            },
            .would_block => false,
            .eof => error.PeerClosed,
        };
    }

    pub fn deinit(self: *Connection) void {
        c.yam_connection_destroy(self.raw);
        self.* = undefined;
    }
};

test "runtime root resolves beneath an owner-specific Yam directory" {
    var buffer: [108]u8 = undefined;
    const root = try runtimeRoot(&buffer);
    try std.testing.expect(std.mem.endsWith(u8, root, "/yam") or std.mem.indexOf(u8, root, "/yam-") != null);
}

test "process liveness distinguishes invalid PIDs from this process" {
    try std.testing.expect(!processAlive(0));
    try std.testing.expect(processAlive(c.getpid()));
}

test "session IDs are opaque, stable values with bounded runtime paths" {
    const id = try SessionId.generate();
    const other = try SessionId.generate();
    try std.testing.expect(!std.mem.eql(u8, id.slice(), other.slice()));
    try std.testing.expect(SessionId.valid(id.slice()));
    try std.testing.expectEqual(@as(usize, SessionId.length), id.slice().len);
    var path: [512]u8 = undefined;
    const socket = try sessionPath(&path, "/tmp/yam-501", id, "sock");
    try std.testing.expect(std.mem.endsWith(u8, socket, ".sock"));
    try std.testing.expect(std.mem.indexOfScalar(u8, socket, '/') != null);
}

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
    try std.testing.expect(client.isSameUser());
    try std.testing.expect(server.isSameUser());

    client.setWriteLimitForTest(1);
    try client.writeAll("yam", 100);
    var bytes: [8]u8 = undefined;
    var result: Connection.Read = .would_block;
    for (0..100) |_| {
        result = try server.read(&bytes);
        if (result != .would_block) break;
        _ = c.usleep(1_000);
    }
    switch (result) {
        .bytes => |count| {
            try std.testing.expectEqual(@as(usize, 3), count);
            try std.testing.expectEqualStrings("yam", bytes[0..count]);
        },
        else => return error.TestExpectedBytes,
    }
}
