const std = @import("std");

pub const capacity = 16;
pub const max_entry_bytes = 1024 * 1024;

/// Session-owned and never checkpointed. Index 0 is the latest paste buffer.
pub const History = struct {
    entries: [capacity][]const u8 = undefined,
    len: usize = 0,

    pub fn items(self: *const History) []const []const u8 {
        return self.entries[0..self.len];
    }

    pub fn latest(self: *const History) []const u8 {
        return if (self.len == 0) "" else self.entries[0];
    }

    pub fn deinit(self: *History, allocator: std.mem.Allocator) void {
        for (self.items()) |entry| allocator.free(entry);
        self.* = .{};
    }

    /// Allocate before evicting so a failed copy leaves the history untouched.
    pub fn push(self: *History, allocator: std.mem.Allocator, bytes: []const u8) !bool {
        if (bytes.len > max_entry_bytes) return error.PasteTooLarge;
        if (bytes.len == 0 or std.mem.eql(u8, self.latest(), bytes)) return false;
        const entry = try allocator.dupe(u8, bytes);
        if (self.len == capacity) {
            allocator.free(self.entries[capacity - 1]);
        } else {
            self.len += 1;
        }
        std.mem.copyBackwards([]const u8, self.entries[1..self.len], self.entries[0 .. self.len - 1]);
        self.entries[0] = entry;
        return true;
    }
};

pub const preview_bytes = 120;

/// The picker only ever sees a bounded single-line projection, not raw paste
/// content. Keep Unicode intact and make whitespace/control bytes visible.
pub fn preview(bytes: []const u8, out: *[preview_bytes]u8) []const u8 {
    var pos: usize = 0;
    var used: usize = 0;
    const ellipsis = "…";
    while (pos < bytes.len) {
        const len = std.unicode.utf8ByteSequenceLength(bytes[pos]) catch 0;
        const end = @min(bytes.len, pos + len);
        const cp = if (len != 0 and end - pos == len) std.unicode.utf8Decode(bytes[pos..end]) catch null else null;
        const text = if (cp) |value| switch (value) {
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            0...8, 11...12, 14...31, 127...159 => "?",
            else => bytes[pos..end],
        } else "?";
        if (used + text.len + ellipsis.len > out.len) break;
        @memcpy(out[used..][0..text.len], text);
        used += text.len;
        pos = if (cp == null) pos + 1 else end;
    }
    if (pos != bytes.len) {
        @memcpy(out[used..][0..ellipsis.len], ellipsis);
        used += ellipsis.len;
    }
    return out[0..used];
}

test "history bounds entries, keeps newest first and preserves history on rejected pushes" {
    const allocator = std.testing.allocator;
    var history: History = .{};
    defer history.deinit(allocator);
    try std.testing.expect(!try history.push(allocator, ""));
    for (0..capacity + 1) |i| {
        const bytes = [_]u8{@intCast(i)};
        try std.testing.expect(try history.push(allocator, &bytes));
        try std.testing.expect(!try history.push(allocator, &bytes));
    }
    try std.testing.expectEqual(capacity, history.items().len);
    try std.testing.expectEqualSlices(u8, &.{capacity}, history.latest());
    try std.testing.expectEqualSlices(u8, &.{1}, history.items()[capacity - 1]);
    const big = try allocator.alloc(u8, max_entry_bytes + 1);
    defer allocator.free(big);
    try std.testing.expectError(error.PasteTooLarge, history.push(allocator, big));
    try std.testing.expectEqualSlices(u8, &.{capacity}, history.latest());
}

test "paste previews escape control bytes and bound output without corrupting Unicode" {
    var out: [preview_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("界\\n\\t??[2J", preview("界\n\t\xff\x1b[2J", &out));
    var input: [preview_bytes * 3]u8 = undefined;
    for (0..preview_bytes) |i| @memcpy(input[i * 3 ..][0..3], "界");
    const clipped = preview(&input, &out);
    try std.testing.expect(std.unicode.utf8ValidateSlice(clipped));
    try std.testing.expect(std.mem.endsWith(u8, clipped, "…"));
}
