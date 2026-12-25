const std = @import("std");
const frame = @import("frame.zig");
const layout = @import("layout.zig");

pub const Position = enum {
    center,
    @"top-left",
    @"top-right",
    @"bottom-left",
    @"bottom-right",
};

pub const default_position: Position = .center;

pub fn badgeRect(pane: layout.Rect, position: Position) ?frame.Rect {
    if (pane.width == 0 or pane.height == 0) return null;
    // Keep the key centered even when only one axis has room for padding.
    const width: usize = switch (pane.width) {
        1, 2 => 1,
        3, 4 => 3,
        else => 5,
    };
    const height: usize = if (pane.height >= 3) 3 else 1;
    const dx = pane.width - width;
    const dy = pane.height - height;
    return .{
        .x = pane.x + switch (position) {
            .center => dx / 2,
            .@"top-left", .@"bottom-left" => 0,
            .@"top-right", .@"bottom-right" => dx,
        },
        .y = pane.y + switch (position) {
            .center => dy / 2,
            .@"top-left", .@"top-right" => 0,
            .@"bottom-left", .@"bottom-right" => dy,
        },
        .width = width,
        .height = height,
    };
}

test "keycap placement is flush with the pane corners" {
    const pane: layout.Rect = .{ .x = 10, .y = 20, .width = 17, .height = 9 };
    const Case = struct { position: Position, x: usize, y: usize };
    for ([_]Case{
        .{ .position = .center, .x = 16, .y = 23 },
        .{ .position = .@"top-left", .x = 10, .y = 20 },
        .{ .position = .@"top-right", .x = 22, .y = 20 },
        .{ .position = .@"bottom-left", .x = 10, .y = 26 },
        .{ .position = .@"bottom-right", .x = 22, .y = 26 },
    }) |case| {
        const expected: frame.Rect = .{ .x = case.x, .y = case.y, .width = 5, .height = 3 };
        try std.testing.expectEqual(expected, badgeRect(pane, case.position).?);
    }
}

test "keycap padding shrinks independently on each axis" {
    const narrow: layout.Rect = .{ .x = 10, .y = 20, .width = 4, .height = 3 };
    const short: layout.Rect = .{ .x = 10, .y = 20, .width = 5, .height = 2 };
    const tiny: layout.Rect = .{ .x = 10, .y = 20, .width = 2, .height = 1 };
    try std.testing.expectEqual(frame.Rect{ .x = 10, .y = 20, .width = 3, .height = 3 }, badgeRect(narrow, default_position).?);
    try std.testing.expectEqual(frame.Rect{ .x = 10, .y = 20, .width = 5, .height = 1 }, badgeRect(short, default_position).?);
    try std.testing.expectEqual(frame.Rect{ .x = 10, .y = 20, .width = 1, .height = 1 }, badgeRect(tiny, default_position).?);
}
