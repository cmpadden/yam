const std = @import("std");
const output_queue = @import("output_queue.zig");

const c = @import("c");

const geometry = @import("geometry.zig");
pub const Size = geometry.Size;
pub const GraphicsMode = geometry.GraphicsMode;

pub fn graphicsMode() GraphicsMode {
    return GraphicsMode.detect(environment("YAM_KITTY_GRAPHICS"), environment("TERM") orelse "", environment("TERM_PROGRAM") orelse "");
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

/// One terminal client's transport and geometry. The session daemon owns at
/// most one at a time; a reattach replaces it without recreating the Session
/// or any pane.
pub const Attachment = struct {
    input_fd: c_int,
    output_fd: c_int,
    resize_fd: c_int,
    size: Size,
    // Local TTY policy only; socket clients send the resolved dimensions.
    graphics_mode: GraphicsMode = .disabled,
};

/// Server-owned state for the one permitted terminal client. This type does
/// not own or close descriptors: the in-process wrapper owns stdio and the
/// socket listener will own accepted sockets. It owns only the presentation
/// transition needed to safely replace one attachment with another.
pub const Slot = struct {
    value: ?Attachment,
    redraw_on_attach: bool = false,

    pub fn init(attachment: Attachment) Slot {
        return .{ .value = attachment };
    }

    pub fn attached(self: *const Slot) bool {
        return self.value != null;
    }

    /// A new client has no knowledge of the former client's ANSI diff state.
    /// Its first presentation must consequently be a complete redraw.
    pub fn attach(self: *Slot, attachment: Attachment, output: *output_queue.Queue) void {
        self.value = attachment;
        self.redraw_on_attach = true;
        output.bytes.clearRetainingCapacity();
        output.start = 0;
    }

    /// Do not let a disconnected outer terminal retain output. PTYs and
    /// libghostty state live outside this slot and therefore continue.
    pub fn detach(self: *Slot, output: *output_queue.Queue) void {
        self.value = null;
        self.redraw_on_attach = false;
        output.bytes.clearRetainingCapacity();
        output.start = 0;
    }

    pub fn takeRedraw(self: *Slot) bool {
        const redraw = self.redraw_on_attach;
        self.redraw_on_attach = false;
        return redraw;
    }
};

test "replacement drops stale output and requests exactly one full redraw" {
    var output = output_queue.Queue{};
    defer output.deinit(std.testing.allocator);
    try output.append(std.testing.allocator, "stale");
    var slot = Slot.init(.{ .input_fd = 1, .output_fd = 2, .resize_fd = 1, .size = .{ .columns = 80, .rows = 24 } });

    slot.detach(&output);
    try std.testing.expect(!slot.attached());
    try std.testing.expectEqual(@as(usize, 0), output.pending());

    slot.attach(.{ .input_fd = 3, .output_fd = 4, .resize_fd = 3, .size = .{ .columns = 120, .rows = 40 } }, &output);
    try std.testing.expect(slot.attached());
    try std.testing.expect(slot.takeRedraw());
    try std.testing.expect(!slot.takeRedraw());
    try std.testing.expectEqual(@as(c_int, 4), slot.value.?.output_fd);
}
