const std = @import("std");

pub const Size = struct {
    columns: u16,
    rows: u16,
    // A zero pair means no outer image presentation. Do not guess a font size.
    cell_width: u16 = 0,
    cell_height: u16 = 0,

    pub fn withGraphics(self: Size, mode: []const u8, width: u16, height: u16) Size {
        const pixels = if (std.mem.eql(u8, mode, "1")) .{ width / self.columns, height / self.rows } else blk: {
            const split = std.mem.indexOfScalar(u8, mode, 'x') orelse return self;
            break :blk .{
                std.fmt.parseInt(u16, mode[0..split], 10) catch return self,
                std.fmt.parseInt(u16, mode[split + 1 ..], 10) catch return self,
            };
        };
        if (!validPixels(pixels[0], pixels[1]) or pixels[0] == 0) return self;
        return .{ .columns = self.columns, .rows = self.rows, .cell_width = pixels[0], .cell_height = pixels[1] };
    }

    pub fn validPixels(width: u16, height: u16) bool {
        return (width == 0 and height == 0) or (width > 0 and height > 0 and width <= 256 and height <= 256);
    }
};

test "graphics geometry requires opt-in and two known cell dimensions" {
    const size: Size = .{ .columns = 80, .rows = 24 };
    try std.testing.expectEqual(size, size.withGraphics("0", 800, 480));
    try std.testing.expectEqual(size, size.withGraphics("1", 800, 0));
    const automatic = size.withGraphics("1", 800, 480);
    try std.testing.expectEqual(@as(u16, 10), automatic.cell_width);
    try std.testing.expectEqual(@as(u16, 20), automatic.cell_height);
    const manual = size.withGraphics("9x18", 0, 0);
    try std.testing.expectEqual(@as(u16, 9), manual.cell_width);
    try std.testing.expectEqual(@as(u16, 18), manual.cell_height);
}
