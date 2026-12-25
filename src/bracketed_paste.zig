const std = @import("std");

pub const enable = "\x1b[?2004h";
pub const disable = "\x1b[?2004l";
const start = "\x1b[200~";
const end = "\x1b[201~";
pub const frame_bytes = start.len + end.len;
const key_timeout_ms = 30;

/// One attachment's input stream. A paste can span reads and protocol frames;
/// it is either delivered in full or discarded through its closing marker.
pub const Decoder = struct {
    mode: enum { keys, paste, discard } = .keys,
    matched: usize = 0,
    forwarded: usize = 0,
    deadline: ?u64 = null,
    body: std.ArrayListUnmanaged(u8) = .empty,

    pub const Event = union(enum) {
        keys: []const u8,
        begin,
        paste: []const u8,
        discarded,
    };

    pub fn reset(self: *Decoder) void {
        var body = self.body;
        body.clearRetainingCapacity();
        self.* = .{ .body = body };
    }

    pub fn deinit(self: *Decoder, allocator: std.mem.Allocator) void {
        self.body.deinit(allocator);
    }

    pub fn expireKeys(self: *Decoder, now_ms: u64) ?[]const u8 {
        const deadline = self.deadline orelse return null;
        if (now_ms < deadline) return null;
        self.deadline = null;
        const keys = start[self.forwarded..self.matched];
        // Escape also stands alone. Release it, but keep recognizing a late
        // marker so its payload can never fall through as ordinary keys.
        self.forwarded = self.matched;
        return keys;
    }

    /// Returned slices are valid until the next call. Both delimiters start
    /// with ESC and have no internal ESC, so a failed match never backtracks.
    pub fn next(self: *Decoder, allocator: std.mem.Allocator, max_bytes: usize, input: *[]const u8, now_ms: u64) !?Event {
        while (input.len != 0) {
            const marker = if (self.mode == .keys) start else end;
            if (self.matched == 0 and input.*[0] != marker[0]) {
                const len = std.mem.indexOfScalar(u8, input.*, marker[0]) orelse input.len;
                const bytes = input.*[0..len];
                input.* = input.*[len..];
                if (self.mode == .keys) return .{ .keys = bytes };
                try self.append(allocator, max_bytes, bytes);
            } else if (input.*[0] == marker[self.matched]) {
                input.* = input.*[1..];
                self.matched += 1;
                if (self.matched == marker.len) {
                    const mode = self.mode;
                    const forwarded = self.forwarded;
                    self.resetMatch();
                    self.mode = .keys;
                    switch (mode) {
                        .keys => {
                            self.body.clearRetainingCapacity();
                            self.mode = if (forwarded == 0) .paste else .discard;
                            return .begin;
                        },
                        .paste => return .{ .paste = self.body.items },
                        .discard => return .discarded,
                    }
                }
                if (self.mode == .keys) self.deadline = now_ms + key_timeout_ms;
            } else {
                const bytes = marker[self.forwarded..self.matched];
                self.resetMatch();
                if (bytes.len == 0) continue;
                if (self.mode == .keys) return .{ .keys = bytes };
                try self.append(allocator, max_bytes, bytes);
            }
        }
        return null;
    }

    fn resetMatch(self: *Decoder) void {
        self.matched = 0;
        self.forwarded = 0;
        self.deadline = null;
    }

    fn append(self: *Decoder, allocator: std.mem.Allocator, max_bytes: usize, bytes: []const u8) !void {
        if (self.mode != .paste) return;
        if (bytes.len > max_bytes - self.body.items.len) {
            self.mode = .discard;
            self.body.clearRetainingCapacity();
        } else {
            try self.body.appendSlice(allocator, bytes);
        }
    }
};

test "paste delimiters can split across every byte without interpreting payload as keys" {
    var decoder: Decoder = .{};
    defer decoder.deinit(std.testing.allocator);
    const payload = "line one\n\x01c\x1b[20xline two";
    const stream = "a" ++ start ++ payload ++ end ++ "b";
    var begins: usize = 0;
    var pastes: usize = 0;
    var keys: std.ArrayListUnmanaged(u8) = .empty;
    defer keys.deinit(std.testing.allocator);
    for (stream, 0..) |_, i| {
        var bytes = stream[i .. i + 1];
        while (try decoder.next(std.testing.allocator, 64, &bytes, i)) |event| switch (event) {
            .keys => |key| try keys.appendSlice(std.testing.allocator, key),
            .begin => begins += 1,
            .paste => |text| {
                try std.testing.expectEqualStrings(payload, text);
                pastes += 1;
            },
            .discarded => return error.UnexpectedDiscard,
        };
    }
    try std.testing.expectEqual(@as(usize, 1), begins);
    try std.testing.expectEqual(@as(usize, 1), pastes);
    try std.testing.expectEqualStrings("ab", keys.items);
}

test "overlooked Escape keys are released but late and oversized pastes are discarded in full" {
    var decoder: Decoder = .{};
    defer decoder.deinit(std.testing.allocator);
    var bytes: []const u8 = start[0..1];
    try std.testing.expect(try decoder.next(std.testing.allocator, 4, &bytes, 0) == null);
    try std.testing.expectEqualStrings("\x1b", decoder.expireKeys(key_timeout_ms).?);
    bytes = start[1..] ++ "a\nb" ++ end ++ start ++ "12345\n\x01c" ++ end ++ "x";
    for (0..2) |_| {
        try std.testing.expect((try decoder.next(std.testing.allocator, 4, &bytes, 31)).? == .begin);
        try std.testing.expect((try decoder.next(std.testing.allocator, 4, &bytes, 31)).? == .discarded);
    }
    try std.testing.expectEqualStrings("x", (try decoder.next(std.testing.allocator, 4, &bytes, 31)).?.keys);
}
