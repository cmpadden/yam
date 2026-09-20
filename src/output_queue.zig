const std = @import("std");
const protocol = @import("protocol.zig");

const c = @cImport({
    @cDefine("_FORTIFY_SOURCE", "0");
    @cInclude("pane_bridge.h");
});

/// One complete presentation transaction is the most a client may hold. A
/// slow client is detached rather than allowing it to grow daemon memory.
/// A socket queue contains one complete framed protocol message, including
/// its envelope. Larger presentations are streamed as consecutive output
/// frames by Server rather than requiring one oversized allocation.
pub const max_pending_bytes: usize = protocol.Header.bytes_len + protocol.max_payload_bytes;

/// Ordered, bounded bytes waiting for the outer terminal. Rendering may append
/// only complete ANSI transactions; flushing never blocks PTY I/O or input.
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

    /// Appends ordinary terminal output. The in-process terminal client keeps
    /// the legacy queue semantics; socket transport opts into its own bound.
    pub fn append(self: *Queue, allocator: std.mem.Allocator, value: []const u8) !void {
        try self.bytes.appendSlice(allocator, value);
    }

    /// Appends one socket-facing transaction within the daemon memory bound.
    pub fn appendBounded(self: *Queue, allocator: std.mem.Allocator, value: []const u8) !void {
        if (value.len > max_pending_bytes -| self.pending()) return error.Backpressure;
        try self.bytes.appendSlice(allocator, value);
    }

    /// Returns false when the file descriptor would block. A true result means
    /// all currently queued bytes were accepted by the kernel.
    pub fn flush(self: *Queue, allocator: std.mem.Allocator, fd: c_int) !bool {
        while (self.start < self.bytes.items.len) {
            const written = c.yam_fd_write_nonblocking(fd, self.bytes.items[self.start..].ptr, self.pending());
            if (written < 0) return error.OutputWriteFailed;
            if (written == 0) return false;
            self.start += @intCast(written);
        }
        self.bytes.clearRetainingCapacity();
        self.start = 0;
        _ = allocator;
        return true;
    }
};

test "queue rejects a transaction that exceeds its bounded capacity" {
    var queue = Queue{};
    defer queue.deinit(std.testing.allocator);
    try std.testing.expectError(error.Backpressure, queue.appendBounded(std.testing.allocator, &([_]u8{0} ** (max_pending_bytes + 1))));
}

test "queue retains a partial write suffix" {
    var queue = Queue{};
    defer queue.deinit(std.testing.allocator);
    try queue.append(std.testing.allocator, "abc");
    queue.start = 1;
    try std.testing.expectEqual(@as(usize, 2), queue.pending());
}
