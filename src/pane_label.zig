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
    const framed = pane.width >= 7 and pane.height >= 3;
    const width: usize = if (framed) 7 else 1;
    const height: usize = if (framed) 3 else 1;
    const dx = pane.width - width;
    const dy = pane.height - height;
    // Skip the margin if it would push a corner badge past the center.
    const inset_x = @min(dx / 2, 1);
    const inset_y = @min(dy / 2, 1);
    return .{
        .x = pane.x + switch (position) {
            .center => dx / 2,
            .@"top-left", .@"bottom-left" => inset_x,
            .@"top-right", .@"bottom-right" => dx - inset_x,
        },
        .y = pane.y + switch (position) {
            .center => dy / 2,
            .@"top-left", .@"top-right" => inset_y,
            .@"bottom-left", .@"bottom-right" => dy - inset_y,
        },
        .width = width,
        .height = height,
    };
}

test "keycap placement is relative to the pane, with a margin when it fits" {
    const pane: layout.Rect = .{ .x = 10, .y = 20, .width = 17, .height = 9 };
    const Case = struct { position: Position, x: usize, y: usize };
    for ([_]Case{
        .{ .position = .center, .x = 15, .y = 23 },
        .{ .position = .@"top-left", .x = 11, .y = 21 },
        .{ .position = .@"top-right", .x = 19, .y = 21 },
        .{ .position = .@"bottom-left", .x = 11, .y = 25 },
        .{ .position = .@"bottom-right", .x = 19, .y = 25 },
    }) |case| {
        const expected: frame.Rect = .{ .x = case.x, .y = case.y, .width = 7, .height = 3 };
        try std.testing.expectEqual(expected, badgeRect(pane, case.position).?);
    }
    const exact_fit: layout.Rect = .{ .x = 10, .y = 20, .width = 7, .height = 3 };
    const expected: frame.Rect = .{ .x = 10, .y = 20, .width = 7, .height = 3 };
    try std.testing.expectEqual(expected, badgeRect(exact_fit, .@"bottom-right").?);
}
