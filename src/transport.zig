const std = @import("std");
const protocol = @import("protocol.zig");

const c = @import("c");

pub fn processAlive(pid: c_int) bool {
    return c.yam_process_alive(pid);
}

/// Removes a filesystem socket only after its registry owner has been proven
/// dead. Listener creation itself never replaces an existing path.
pub fn removeStaleSocket(path: [*:0]const u8) !void {
    if (!c.yam_socket_remove_stale(path)) return error.StaleSocketRemoveFailed;
}

/// Performs the complete same-UID registry probe. A bare successful connect
/// is insufficient: the daemon must accept an empty `.ping` and return an
/// empty `.accepted` frame before the bounded deadline.
pub fn reachable(path: [*:0]const u8) bool {
    const deadline = monotonicMilliseconds() + 250;
    var connection = Connection.connectNonblocking(path) catch return false;
    defer connection.deinit();
    if (!connection.isSameUser()) return false;
    var ping: std.ArrayListUnmanaged(u8) = .empty;
    defer ping.deinit(std.heap.c_allocator);
    protocol.encodeBytes(.ping, "", &ping, std.heap.c_allocator) catch return false;
    var sent: usize = 0;
    while (sent < ping.items.len) {
        waitReady(connection.fd(), c.POLLOUT, deadline) catch return false;
        sent += connection.write(ping.items[sent..]) catch return false;
    }

    var received: std.ArrayListUnmanaged(u8) = .empty;
    defer received.deinit(std.heap.c_allocator);
    const message = connection.waitFrame(&received, std.heap.c_allocator, deadline) catch return false;
    return message.tag == .accepted and message.payload.len == 0;
}

pub fn monotonicMilliseconds() u64 {
    var value: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &value) != 0) return 0;
    return @as(u64, @intCast(value.sec)) * 1000 + @as(u64, @intCast(value.nsec)) / 1_000_000;
}

pub const read_poll_events = c.POLLIN | c.POLLHUP | c.POLLERR | c.POLLNVAL;

/// Read readiness includes HUP/ERR: read the remaining stream before EOF.
pub fn waitReady(fd: c_int, events: c_short, deadline: u64) !void {
    var poll_fd = [_]c.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
    while (true) {
        const remaining = deadline -| monotonicMilliseconds();
        if (remaining == 0) return error.PollTimeout;
        const result = c.poll(&poll_fd, 1, @intCast(@min(remaining, std.math.maxInt(c_int))));
        if (result < 0 and c.yam_errno_is_eintr()) continue;
        if (result < 0 or (poll_fd[0].revents & c.POLLNVAL) != 0) return error.SocketPollFailed;
        if (result == 0) return error.PollTimeout;
        if (events == c.POLLIN or (poll_fd[0].revents & events) != 0) return;
        return error.PeerClosed;
    }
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

/// Bounded framed output for a nonblocking connection. It retains an
/// unwritten suffix until the owner observes POLLOUT, so framing callers never
/// mistake a legal partial write for a transport failure.
pub const FrameQueue = struct {
    bytes: std.ArrayListUnmanaged(u8) = .empty,
    start: usize = 0,

    pub const max_pending_bytes = protocol.Header.bytes_len + protocol.max_payload_bytes;

    pub fn deinit(self: *FrameQueue, allocator: std.mem.Allocator) void {
        self.bytes.deinit(allocator);
        self.* = undefined;
    }

    pub fn pending(self: *const FrameQueue) usize {
        return self.bytes.items.len - self.start;
    }

    pub fn enqueue(self: *FrameQueue, allocator: std.mem.Allocator, tag: protocol.Tag, payload: []const u8) !void {
        if (payload.len > protocol.max_payload_bytes) return error.MessageTooLarge;
        const frame_bytes = protocol.Header.bytes_len + payload.len;
        if (frame_bytes > max_pending_bytes -| self.pending()) return error.TransportBackpressure;
        if (self.start != 0) {
            std.mem.copyForwards(u8, self.bytes.items[0..self.pending()], self.bytes.items[self.start..]);
            self.bytes.items.len = self.pending();
            self.start = 0;
        }
        try protocol.encodeBytes(tag, payload, &self.bytes, allocator);
    }

    /// Returns false when the stream would block and POLLOUT is required.
    pub fn flush(self: *FrameQueue, connection: *Connection, allocator: std.mem.Allocator) !bool {
        if (self.pending() == 0) return true;
        const written = try connection.write(self.bytes.items[self.start..]);
        self.start += written;
        if (self.start != self.bytes.items.len) return false;
        self.bytes.clearRetainingCapacity();
        self.start = 0;
        _ = allocator;
        return true;
    }
};

pub const Connection = struct {
    raw: *c.YamConnection,

    pub fn connect(path: [*:0]const u8) !Connection {
        return connectAt(path, false);
    }

    pub fn connectNonblocking(path: [*:0]const u8) !Connection {
        return connectAt(path, true);
    }

    fn connectAt(path: [*:0]const u8, nonblocking_connect: bool) !Connection {
        var busy = false;
        const raw = c.yam_connection_connect(path, nonblocking_connect, &busy) orelse return if (busy) error.ConnectBusy else error.ConnectFailed;
        return .{ .raw = raw };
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

    /// Decode before reading, so EOF cannot hide a complete buffered frame.
    /// The incomplete prefix is smaller than one maximum frame; the sole
    /// read can add at most one chunk, including a following frame's suffix.
    pub fn nextFrame(self: *Connection, buffered: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator) !?protocol.Decoded {
        if (try protocol.decode(buffered)) |message| return message;
        if (!try self.readInto(buffered, allocator)) return null;
        return protocol.decode(buffered);
    }

    pub fn waitFrame(self: *Connection, buffered: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, deadline: u64) !protocol.Decoded {
        while (true) {
            if (try protocol.decode(buffered)) |message| return message;
            try waitReady(self.fd(), c.POLLIN, deadline);
            _ = try self.readInto(buffered, allocator);
        }
    }

    pub fn deinit(self: *Connection) void {
        c.yam_connection_destroy(self.raw);
        self.* = undefined;
    }
};

test "a full Unix listen queue is retryable for a nonblocking control client" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const id = try SessionId.generate();
    var path_buffer: [96]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "/tmp/yam-backlog-{s}.sock", .{id.slice()}, 0);
    var listener = try Listener.create(path.ptr);
    defer listener.deinit();
    var peers: [32]Connection = undefined;
    var count: usize = 0;
    defer for (peers[0..count]) |*peer| peer.deinit();
    while (count < peers.len) : (count += 1) {
        peers[count] = Connection.connectNonblocking(path.ptr) catch |err| switch (err) {
            error.ConnectBusy => return,
            else => return err,
        };
    }
    return error.TestListenQueueDidNotFill;
}

test "reachable decodes fragmented replies and bounds a stalled peer" {
    const id = try SessionId.generate();
    var path_buffer: [96]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "/tmp/yam-probe-{s}.sock", .{id.slice()}, 0);
    var listener = try Listener.create(path.ptr);
    defer listener.deinit();
    const Peer = struct {
        fn run(server: *Listener, reply: bool) void {
            waitReady(server.fd(), c.POLLIN, monotonicMilliseconds() + 1000) catch return;
            var peer = server.accept() orelse return;
            defer peer.deinit();
            if (!reply) {
                _ = c.usleep(400_000);
                return;
            }
            var frame: std.ArrayListUnmanaged(u8) = .empty;
            defer frame.deinit(std.heap.c_allocator);
            protocol.encodeBytes(.accepted, "", &frame, std.heap.c_allocator) catch return;
            for (frame.items) |*byte| {
                _ = peer.write(byte[0..1]) catch return;
                _ = c.usleep(10_000);
            }
        }
    };
    const first = try std.Thread.spawn(.{}, Peer.run, .{ &listener, true });
    const ok = reachable(path.ptr);
    first.join();
    try std.testing.expect(ok);
    const second = try std.Thread.spawn(.{}, Peer.run, .{ &listener, false });
    const start = monotonicMilliseconds();
    const stalled = reachable(path.ptr);
    const elapsed = monotonicMilliseconds() - start;
    second.join();
    try std.testing.expect(!stalled);
    try std.testing.expect(elapsed < 350);
}

test "runtime root resolves beneath an owner-specific yam directory" {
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
    removeStaleSocket(path) catch {};
    var listener = try Listener.create(path);
    defer listener.deinit();
    var client = try Connection.connect(path);
    defer client.deinit();
    try std.testing.expectError(error.ListenFailed, Listener.create(path));
    var second_client = try Connection.connect(path);
    defer second_client.deinit();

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
    for ([_]c_int{ listener.fd(), client.fd(), server.fd() }) |fd| {
        const flags = c.fcntl(fd, c.F_GETFD);
        try std.testing.expect(flags >= 0 and (flags & c.FD_CLOEXEC) != 0);
    }
    try std.testing.expect(client.isSameUser());
    try std.testing.expect(server.isSameUser());

    var outgoing = FrameQueue{};
    defer outgoing.deinit(std.testing.allocator);
    try outgoing.enqueue(std.testing.allocator, .input, "yam");
    while (!(try outgoing.flush(&client, std.testing.allocator))) {
        var writable = [_]c.pollfd{.{ .fd = client.fd(), .events = c.POLLOUT, .revents = 0 }};
        try std.testing.expect(c.poll(&writable, 1, 100) > 0);
    }
    var bytes: [16]u8 = undefined;
    var result: Connection.Read = .would_block;
    for (0..100) |_| {
        result = try server.read(&bytes);
        if (result != .would_block) break;
        _ = c.usleep(1_000);
    }
    switch (result) {
        .bytes => |count| {
            var received: std.ArrayListUnmanaged(u8) = .empty;
            defer received.deinit(std.testing.allocator);
            try received.appendSlice(std.testing.allocator, bytes[0..count]);
            const message = (try protocol.decode(&received)).?;
            try std.testing.expectEqual(protocol.Tag.input, message.tag);
            try std.testing.expectEqualStrings("yam", message.payload);
        },
        else => return error.TestExpectedBytes,
    }
}
