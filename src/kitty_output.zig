//! Encode our own Kitty placements on the attachment's alternate screen.
//! Slot IDs belong to Yam, not to applications running in the panes.
const std = @import("std");
const graphics = @import("graphics.zig");
const Size = @import("geometry.zig").Size;
const ansi = @import("ansi.zig");

pub const State = [graphics.max_placements]?graphics.Placement;
pub const empty: State = @splat(null);
const base_id: u32 = 0x59414D00;

fn deletion(slot: usize, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "\x1b_Ga=d,d=I,i={d},q=2\x1b\\", .{base_id + slot}) catch unreachable;
}

/// Connection loss can cut an APC or a multipart upload in half. End the
/// sequence, then remove only Yam's IDs before leaving the alternate screen.
pub fn cleanup() []const u8 {
    @setEvalBranchQuota(40000);
    return comptime blk: {
        var buffer: [2048]u8 = undefined;
        var len: usize = 0;
        for (0..graphics.max_placements) |slot| {
            var buf: [64]u8 = undefined;
            const command = deletion(slot, &buf);
            @memcpy(buffer[len..][0..command.len], command);
            len += command.len;
        }
        break :blk "\x1b\\" ++ buffer[0..len].*;
    };
}

/// Return a new cache only after encoding succeeds. Deletions precede reuse of
/// slots, and image upload never alters the mux's final cursor position.
pub fn append(allocator: std.mem.Allocator, output: *ansi.Buffer, previous: State, scene: *const graphics.Scene, geometry: Size, reset: bool) !State {
    var next = empty;
    var additions: [graphics.max_placements]usize = undefined;
    var count: usize = 0;
    for (scene.entries[0..scene.len], 0..) |entry, i| {
        for (previous, 0..) |old, slot| {
            if (reset or next[slot] != null) continue;
            if (old) |p| if (std.meta.eql(p, entry.placement)) {
                next[slot] = p;
                break;
            };
        } else if (entry.pixels != null) {
            additions[count] = i;
            count += 1;
        }
    }

    for (previous, next, 0..) |old, new, slot| {
        if (old == null or new != null) continue;
        var buf: [64]u8 = undefined;
        try output.appendSlice(allocator, deletion(slot, &buf));
    }
    var slot: usize = 0;
    for (additions[0..count]) |index| {
        while (next[slot] != null) slot += 1;
        const entry = scene.entries[index];
        try upload(allocator, output, slot, entry.placement, entry.pixels.?, geometry);
        next[slot] = entry.placement;
    }
    return next;
}

fn upload(allocator: std.mem.Allocator, output: *ansi.Buffer, slot: usize, p: graphics.Placement, pixels: graphics.Pixels, geometry: Size) !void {
    const cell_width = geometry.cell_width;
    const cell_height = geometry.cell_height;
    try ansi.cursor(allocator, output, p.origin.x / cell_width, p.origin.y / cell_height);
    var raw: [3072]u8 = undefined;
    var encoded: [4096]u8 = undefined;
    var command: [192]u8 = undefined;
    const area = p.area();
    var start: usize = 0;
    while (start < area) {
        const end = @min(area, start + raw.len / 4);
        for (start..end, 0..) |i, n| {
            const x = i % p.size.width + p.skip.x;
            const y = i / p.size.width + p.skip.y;
            const sx: u32 = @intCast(p.source.origin.x + @as(u64, x) * p.source.size.width / p.scaled.width);
            const sy: u32 = @intCast(p.source.origin.y + @as(u64, y) * p.source.size.height / p.scaled.height);
            raw[n * 4 ..][0..4].* = pixels.sample(sx, sy);
        }
        const more: u1 = @intFromBool(end != area);
        const header = if (start == 0)
            try std.fmt.bufPrint(&command, "\x1b_Ga=T,f=32,q=2,C=1,i={d},s={d},v={d},X={d},Y={d},z={d},m={d};", .{
                base_id + slot, p.size.width, p.size.height, p.origin.x % cell_width, p.origin.y % cell_height, p.z, more,
            })
        else
            try std.fmt.bufPrint(&command, "\x1b_Gm={d};", .{more});
        try output.appendSlice(allocator, header);
        try output.appendSlice(allocator, std.base64.standard.Encoder.encode(&encoded, raw[0 .. (end - start) * 4]));
        try output.appendSlice(allocator, "\x1b\\");
        start = end;
    }
}
