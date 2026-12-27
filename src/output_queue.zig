const std = @import("std");
const protocol = @import("protocol.zig");
const transport = @import("transport.zig");

const c = @import("c");

/// Space for a protocol-sized slice and its optional socket envelope. The
/// server streams larger presentations in order without growing this queue.
pub const max_pending_bytes: usize = protocol.Header.bytes_len + protocol.max_payload_bytes;

/// Ordered bytes waiting for the outer terminal. Flushing never blocks PTY
/// I/O or input.
pub const Queue = struct {
    bytes: std.ArrayListUnmanaged(u8) = .empty,
    start: usize = 0,

    pub fn deinit(self: *Queue, allocator: std.mem.Allocator) void {
        self.bytes.deinit(allocator);
        self.* = undefined;
    }

    pub fn pending(self: *const Queue) usize {
        return self.bytes.items.len - self.start;
    }

    /// Appends ordinary terminal output.
    pub fn append(self: *Queue, allocator: std.mem.Allocator, value: []const u8) !void {
        try self.bytes.appendSlice(allocator, value);
    }

    /// Append an output slice within the transport memory bound.
    pub fn appendBounded(self: *Queue, allocator: std.mem.Allocator, value: []const u8) !void {
        if (value.len > max_pending_bytes -| self.pending()) return error.Backpressure;
        try self.bytes.appendSlice(allocator, value);
    }

    pub const Sink = union(enum) { terminal: c_int, socket: *transport.Connection };

    /// Returns false when the file descriptor would block. A true result means
    /// all currently queued bytes were accepted by the kernel.
    pub fn flush(self: *Queue, sink: Sink) !bool {
        while (self.start < self.bytes.items.len) {
            const bytes = self.bytes.items[self.start..];
            const written: usize = switch (sink) {
                .terminal => |fd| written: {
                    const count = c.yam_fd_write_nonblocking(fd, bytes.ptr, bytes.len);
                    if (count < 0) return error.OutputWriteFailed;
                    break :written @intCast(count);
                },
                .socket => |connection| try connection.write(bytes),
            };
            if (written == 0) return false;
            self.start += written;
        }
        self.bytes.clearRetainingCapacity();
        self.start = 0;
        return true;
    }
};

test "queue rejects a transaction that exceeds its bounded capacity" {
    var queue = Queue{};
    defer queue.deinit(std.testing.allocator);
    try std.testing.expectError(error.Backpressure, queue.appendBounded(std.testing.allocator, &@as([max_pending_bytes + 1]u8, @splat(0))));
}

test "queue retains a partial write suffix" {
    var queue = Queue{};
    defer queue.deinit(std.testing.allocator);
    try queue.append(std.testing.allocator, "abc");
    queue.start = 1;
    try std.testing.expectEqual(@as(usize, 2), queue.pending());
}
