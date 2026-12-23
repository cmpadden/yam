const std = @import("std");

pub const Size = struct {
    columns: u16,
    rows: u16,
    // A zero pair means no outer image presentation. Do not guess a font size.
    cell_width: u16 = 0,
    cell_height: u16 = 0,

    pub fn validPixels(width: u16, height: u16) bool {
        return (width == 0 and height == 0) or (width > 0 and height > 0 and width <= 256 and height <= 256);
    }
};

pub const GraphicsMode = union(enum) {
    disabled,
    tty_pixels,
    explicit: struct { width: u16, height: u16 },

    pub fn detect(override: ?[]const u8, term: []const u8, program: []const u8) GraphicsMode {
        const eql = std.mem.eql;
        if (override) |value| {
            if (eql(u8, value, "1")) return .tty_pixels;
            const split = std.mem.indexOfScalar(u8, value, 'x') orelse return .disabled;
            const width = std.fmt.parseInt(u16, value[0..split], 10) catch return .disabled;
            const height = std.fmt.parseInt(u16, value[split + 1 ..], 10) catch return .disabled;
            if (width == 0 or !Size.validPixels(width, height)) return .disabled;
            return .{ .explicit = .{ .width = width, .height = height } };
        }
        // Do not let TERM_PROGRAM alone override a different TERM from an
        // intervening mux. Ghostty also uses xterm-256color as a fallback.
        if (eql(u8, term, "xterm-kitty") or eql(u8, term, "xterm-ghostty") or
            (eql(u8, term, "xterm-256color") and eql(u8, program, "ghostty"))) return .tty_pixels;
        return .disabled;
    }

    pub fn apply(self: GraphicsMode, size: Size, width: u16, height: u16) Size {
        const pixels = switch (self) {
            .disabled => return size,
            .tty_pixels => .{ width / size.columns, height / size.rows },
            .explicit => |cells| .{ cells.width, cells.height },
        };
        if (pixels[0] == 0 or !Size.validPixels(pixels[0], pixels[1])) return size;
        return .{ .columns = size.columns, .rows = size.rows, .cell_width = pixels[0], .cell_height = pixels[1] };
    }
};

test "graphics auto-detection is conservative and overrides take precedence" {
    try std.testing.expect(GraphicsMode.detect(null, "xterm-kitty", "") == .tty_pixels);
    try std.testing.expect(GraphicsMode.detect(null, "xterm-ghostty", "") == .tty_pixels);
    try std.testing.expect(GraphicsMode.detect(null, "xterm-256color", "ghostty") == .tty_pixels);
    try std.testing.expect(GraphicsMode.detect(null, "xterm-256color", "") == .disabled);
    try std.testing.expect(GraphicsMode.detect(null, "tmux-256color", "ghostty") == .disabled);
    try std.testing.expect(GraphicsMode.detect(null, "screen-256color", "ghostty") == .disabled);
    try std.testing.expect(GraphicsMode.detect("0", "xterm-kitty", "") == .disabled);
    try std.testing.expect(GraphicsMode.detect("1", "xterm-256color", "") == .tty_pixels);
    try std.testing.expect(GraphicsMode.detect("9x0", "xterm-kitty", "") == .disabled);
}

test "graphics geometry requires two known cell dimensions" {
    const size: Size = .{ .columns = 80, .rows = 24 };
    const mode = GraphicsMode.detect(null, "xterm-kitty", "");
    try std.testing.expectEqual(size, mode.apply(size, 800, 0));
    const automatic = mode.apply(size, 800, 480);
    try std.testing.expectEqual(@as(u16, 10), automatic.cell_width);
    try std.testing.expectEqual(@as(u16, 20), automatic.cell_height);
    const manual = GraphicsMode.detect("9x18", "", "").apply(size, 0, 0);
    try std.testing.expectEqual(@as(u16, 9), manual.cell_width);
    try std.testing.expectEqual(@as(u16, 18), manual.cell_height);
}
