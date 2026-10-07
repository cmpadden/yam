const std = @import("std");

pub const Request = extern struct {
    id: [16]u8,
    /// A caller records the journal's next sequence before its first attempt
    /// and reuses the identical envelope on retry. This is an expiry witness.
    base_sequence: u64,
};
pub const Outcome = struct { operation: u8, window_id: u16, pane_id: u32 };
pub const Receipt = struct {
    request: Request,
    digest: [32]u8,
    outcome: Outcome,
};

pub const max_receipts = 256;
pub const Cache = struct {
    entries: [max_receipts]Entry = undefined,
    count: usize = 0,
    next: usize = 0,
    floor: u64 = 1,
    const Entry = struct { receipt: Receipt, sequence: u64 };

    pub fn remember(self: *Cache, receipt: Receipt, sequence: u64) !void {
        if (receipt.request.base_sequence < self.floor or receipt.request.base_sequence > sequence) return error.InvalidRequestReceipt;
        if ((try self.lookup(receipt.request, receipt.digest)) != null) return error.InvalidRequestReceipt;
        if (self.count == max_receipts) self.floor = self.entries[self.next].sequence + 1;
        self.entries[self.next] = .{ .receipt = receipt, .sequence = sequence };
        self.next = (self.next + 1) % max_receipts;
        self.count = @min(self.count + 1, max_receipts);
    }

    pub fn lookup(self: *const Cache, request: Request, digest: [32]u8) !?Outcome {
        for (self.entries[0..self.count]) |entry| if (std.mem.eql(u8, &request.id, &entry.receipt.request.id)) {
            if (request.base_sequence != entry.receipt.request.base_sequence or !std.mem.eql(u8, &digest, &entry.receipt.digest)) return error.RequestConflict;
            return entry.receipt.outcome;
        };
        if (request.base_sequence < self.floor) return error.RequestExpired;
        return null;
    }
};

pub fn validate(receipt: Receipt) !void {
    if (receipt.request.base_sequence == 0 or std.mem.allEqual(u8, &receipt.request.id, 0)) return error.InvalidRequestReceipt;
    const operation = std.enums.fromInt(@import("control_operation.zig").Operation, receipt.outcome.operation) orelse return error.InvalidRequestReceipt;
    if (!operation.retrySupported()) return error.InvalidRequestReceipt;
}

test "receipt eviction rejects old witnesses rather than repeating expired requests" {
    var cache: Cache = .{};
    for (0..max_receipts + 1) |index| {
        var id = [_]u8{0} ** 16;
        std.mem.writeInt(u64, id[0..8], index + 1, .little);
        const receipt: Receipt = .{ .request = .{ .id = id, .base_sequence = index + 1 }, .digest = [_]u8{1} ** 32, .outcome = .{ .operation = 1, .window_id = 0, .pane_id = 1 } };
        try cache.remember(receipt, index + 1);
    }
    var old_id = [_]u8{0} ** 16;
    old_id[0] = 1;
    try std.testing.expectError(error.RequestExpired, cache.lookup(.{ .id = old_id, .base_sequence = 1 }, [_]u8{1} ** 32));
    old_id[0] = 2;
    try std.testing.expect((try cache.lookup(.{ .id = old_id, .base_sequence = 2 }, [_]u8{1} ** 32)) != null);
    try std.testing.expectError(error.RequestConflict, cache.lookup(.{ .id = old_id, .base_sequence = 2 }, [_]u8{2} ** 32));
}
