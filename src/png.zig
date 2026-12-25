//! libghostty-vt delegates PNG decoding to its host. Reuse Ghostty's Wuffs
//! decoder with bounded scratch memory and return Ghostty-owned RGBA bytes.
const std = @import("std");
const c = @import("c");
const wuffs = @import("wuffs");

pub fn install() !void {
    if (c.ghostty_sys_set(c.GHOSTTY_SYS_OPT_DECODE_PNG, @ptrCast(&decode)) != c.GHOSTTY_SUCCESS) return error.PngSetupFailed;
}

fn decode(_: ?*anyopaque, allocator: [*c]const c.GhosttyAllocator, data: [*c]const u8, len: usize, out: [*c]c.GhosttySysImage) callconv(.c) bool {
    const heap = std.heap.c_allocator;
    const scratch = heap.alloc(u8, 2 * 1024 * 1024) catch return false;
    defer heap.free(scratch);
    var fixed = std.heap.FixedBufferAllocator.init(scratch);
    const image = wuffs.png.decode(fixed.allocator(), data[0..len]) catch return false;
    const destination = c.ghostty_alloc(allocator, image.data.len) orelse return false;
    @memcpy(destination[0..image.data.len], image.data);
    out.* = .{ .width = image.width, .height = image.height, .data = destination, .data_len = image.data.len };
    return true;
}
