const std = @import("std");
const frame = @import("frame.zig");

const c = @cImport({
    @cInclude("vt_snapshot.h");
});

/// Copy one libghostty terminal's visible semantic cells into an outer frame.
/// No libghostty-owned pointers survive this function.
pub fn captureInto(allocator: std.mem.Allocator, terminal: *anyopaque, destination: frame.Rect, outer: *frame.Frame) !void {
    if (destination.width == 0 or destination.height == 0) return;
    if (destination.width > std.math.maxInt(u16) or destination.height > std.math.maxInt(u16)) return error.PaneTooLarge;
    const columns: u16 = @intCast(destination.width);
    const rows: u16 = @intCast(destination.height);
    const cell_count = destination.width * destination.height;
    const byte_count = c.yam_vt_snapshot_grapheme_bytes(terminal, columns, rows);
    if (byte_count == std.math.maxInt(usize)) return error.SnapshotFailed;

    const cells = try allocator.alloc(c.YamCell, cell_count);
    defer allocator.free(cells);
    const graphemes = try allocator.alloc(u8, byte_count);
    defer allocator.free(graphemes);

    var value: c.YamVtSnapshot = .{
        .cells = cells.ptr,
        .cell_capacity = cells.len,
        .grapheme_bytes = if (graphemes.len == 0) null else graphemes.ptr,
        .grapheme_capacity = graphemes.len,
        .grapheme_len = 0,
    };
    if (!c.yam_vt_snapshot(terminal, columns, rows, &value)) return error.SnapshotFailed;

    for (0..destination.height) |y| {
        for (0..destination.width) |x| {
            const source = cells[y * destination.width + x];
            const start: usize = source.grapheme_offset;
            const end = start + source.grapheme_len;
            if (end > value.grapheme_len) return error.InvalidSnapshot;
            try outer.set(
                destination.x + x,
                destination.y + y,
                graphemes[start..end],
                if (source.kind == c.YAM_CELL_WIDE_TAIL) .wide_tail else .text,
                .{
                    .foreground = color(source.foreground),
                    .background = color(source.background),
                    .bold = source.bold,
                    .dim = source.dim,
                    .italic = source.italic,
                    .underline = if (source.underline) .single else .none,
                    .inverse = source.inverse,
                    .invisible = source.invisible,
                    .strikethrough = source.strikethrough,
                },
            );
        }
    }
}

fn color(value: c.YamColor) frame.Color {
    if (value.tag == c.YAM_COLOR_PALETTE) {
        if (value.palette < 16) return .{ .ansi = @intCast(value.palette) };
        return .{ .indexed = value.palette };
    }
    if (value.tag == c.YAM_COLOR_RGB) return .{ .rgb = .{ .r = value.r, .g = value.g, .b = value.b } };
    return .default;
}
