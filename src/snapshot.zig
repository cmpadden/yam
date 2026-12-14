const std = @import("std");
const frame = @import("frame.zig");

const c = @import("c");

/// Reusable extraction storage owned by a pane. Snapshotting is on the render
/// hot path, so allocating three buffers for every pane on every frame creates
/// avoidable allocator traffic even when only one terminal row is dirty.
pub const Scratch = struct {
    cells: std.ArrayListUnmanaged(c.YamCell) = .empty,
    graphemes: std.ArrayListUnmanaged(u8) = .empty,
    dirty_rows: std.ArrayListUnmanaged(u8) = .empty,

    pub fn deinit(self: *Scratch, allocator: std.mem.Allocator) void {
        self.cells.deinit(allocator);
        self.graphemes.deinit(allocator);
        self.dirty_rows.deinit(allocator);
        self.* = .{};
    }
};

/// Update a persistent pane-local frame from libghostty's dirty viewport rows.
/// The C cache owns the stateful libghostty render objects; all graphemes are
/// copied into the pane frame before the bridge buffers are reused.
pub fn captureDirtyInto(terminal: *anyopaque, cache: *anyopaque, pane_frame: *frame.Frame, scratch: *Scratch, damage: ?*frame.Damage, destination_y: usize) !bool {
    const allocator = pane_frame.allocator;
    if (pane_frame.width == 0 or pane_frame.height == 0) return false;
    if (pane_frame.width > std.math.maxInt(u16) or pane_frame.height > std.math.maxInt(u16)) return error.PaneTooLarge;
    const columns: u16 = @intCast(pane_frame.width);
    const rows: u16 = @intCast(pane_frame.height);
    const cell_count = pane_frame.width * pane_frame.height;
    const byte_count = c.yam_vt_snapshot_dirty_grapheme_bytes(@ptrCast(cache), terminal, columns, rows);
    if (byte_count == std.math.maxInt(usize)) return error.SnapshotFailed;

    try scratch.cells.resize(allocator, cell_count);
    try scratch.graphemes.resize(allocator, byte_count);
    try scratch.dirty_rows.resize(allocator, pane_frame.height);
    var value: c.YamVtSnapshot = .{
        .cells = scratch.cells.items.ptr,
        .cell_capacity = scratch.cells.items.len,
        .grapheme_bytes = if (scratch.graphemes.items.len == 0) null else scratch.graphemes.items.ptr,
        .grapheme_capacity = scratch.graphemes.items.len,
        .grapheme_len = 0,
        .dirty_rows = scratch.dirty_rows.items.ptr,
        .dirty_rows_capacity = scratch.dirty_rows.items.len,
    };
    if (!c.yam_vt_snapshot_dirty(@ptrCast(cache), columns, rows, &value)) return error.SnapshotFailed;

    var changed = false;
    for (0..pane_frame.height) |y| {
        if (scratch.dirty_rows.items[y] == 0) continue;
        changed = true;
        pane_frame.clearRow(y);
        if (damage) |dirty| dirty.mark(destination_y + y);
        for (0..pane_frame.width) |x| {
            const source = scratch.cells.items[y * pane_frame.width + x];
            const start: usize = source.grapheme_offset;
            const end = start + source.grapheme_len;
            if (end > value.grapheme_len) return error.InvalidSnapshot;
            try pane_frame.set(x, y, scratch.graphemes.items[start..end], if (source.kind == c.YAM_CELL_WIDE_TAIL) .wide_tail else .text, .{
                .foreground = color(source.foreground),
                .background = color(source.background),
                .underline_color = color(source.underline_color),
                .bold = source.bold,
                .dim = source.dim,
                .italic = source.italic,
                .underline = underline(source.underline),
                .invisible = source.invisible,
                .strikethrough = source.strikethrough,
                .inverse = source.inverse != source.selected,
            });
        }
    }
    return changed;
}

fn underline(value: c.YamUnderline) frame.Underline {
    return switch (value) {
        c.YAM_UNDERLINE_SINGLE => .single,
        c.YAM_UNDERLINE_DOUBLE => .double,
        c.YAM_UNDERLINE_CURLY => .curly,
        c.YAM_UNDERLINE_DOTTED => .dotted,
        c.YAM_UNDERLINE_DASHED => .dashed,
        else => .none,
    };
}

fn color(value: c.YamColor) frame.Color {
    if (value.tag == c.YAM_COLOR_PALETTE) {
        if (value.palette < 16) return .{ .ansi = @intCast(value.palette) };
        return .{ .indexed = value.palette };
    }
    if (value.tag == c.YAM_COLOR_RGB) return .{ .rgb = .{ .r = value.r, .g = value.g, .b = value.b } };
    return .default;
}

test "snapshot preserves styled underline variants and underline color" {
    var terminal: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &terminal, 16, 2));
    defer c.ghostty_terminal_free(terminal);
    const cache = c.yam_vt_render_cache_new() orelse return error.CacheInitFailed;
    defer c.yam_vt_render_cache_free(cache);

    const vt = "\x1b[4:3;58:5:14mA\x1b[4:2;58:2:1:2:3mB\x1b[0m";
    c.ghostty_terminal_vt_write(terminal, vt.ptr, vt.len);

    var pane_frame = try frame.Frame.init(std.testing.allocator, 16, 2);
    defer pane_frame.deinit();
    var scratch: Scratch = .{};
    defer scratch.deinit(std.testing.allocator);

    try std.testing.expect(try captureDirtyInto(@ptrCast(terminal), @ptrCast(cache), &pane_frame, &scratch, null, 0));
    try std.testing.expectEqual(frame.Underline.curly, pane_frame.cell(0, 0).style.underline);
    try std.testing.expectEqual(frame.Color{ .ansi = 14 }, pane_frame.cell(0, 0).style.underline_color);
    try std.testing.expectEqual(frame.Underline.double, pane_frame.cell(1, 0).style.underline);
    try std.testing.expectEqual(frame.Color{ .rgb = .{ .r = 1, .g = 2, .b = 3 } }, pane_frame.cell(1, 0).style.underline_color);
}
