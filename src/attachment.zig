const std = @import("std");

const c = @import("c");

const geometry = @import("geometry.zig");
pub const Size = geometry.Size;
pub const GraphicsMode = geometry.GraphicsMode;

pub fn graphicsMode() GraphicsMode {
    return GraphicsMode.detect(environment("YAM_KITTY_GRAPHICS"), environment("TERM") orelse "", environment("TERM_PROGRAM") orelse "");
}

pub fn kittyKeyboard() bool {
    return std.mem.eql(u8, environment("YAM_KITTY_KEYS") orelse "", "1");
}

fn environment(name: [*:0]const u8) ?[]const u8 {
    return if (c.getenv(name)) |value| std.mem.span(value) else null;
}

pub fn terminalSize(fd: c_int, graphics: GraphicsMode) !Size {
    var value: c.winsize = undefined;
    if (c.ioctl(fd, c.TIOCGWINSZ, &value) == -1 or value.ws_col < 3 or value.ws_row < 1) return error.InvalidTerminalSize;
    const size: Size = .{ .columns = value.ws_col, .rows = value.ws_row };
    return graphics.apply(size, value.ws_xpixel, value.ws_ypixel);
}
