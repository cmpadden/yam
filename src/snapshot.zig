const std = @import("std");
const frame = @import("frame.zig");

const c = @cImport({
    @cInclude("vt_snapshot.h");
});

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
pub fn captureDirtyInto(terminal: *anyopaque, cache: *anyopaque, pane_frame: *frame.Frame, scratch: *Scratch) !bool {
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
        for (0..pane_frame.width) |x| {
            const source = scratch.cells.items[y * pane_frame.width + x];
            const start: usize = source.grapheme_offset;
            const end = start + source.grapheme_len;
            if (end > value.grapheme_len) return error.InvalidSnapshot;
            try pane_frame.set(x, y, scratch.graphemes.items[start..end], if (source.kind == c.YAM_CELL_WIDE_TAIL) .wide_tail else .text, .{
                .foreground = color(source.foreground),
                .background = color(source.background),
                .bold = source.bold,
                .dim = source.dim,
                .italic = source.italic,
                .underline = if (source.underline) .single else .none,
                .inverse = source.inverse,
                .invisible = source.invisible,
                .strikethrough = source.strikethrough,
            });
        }
    }
    // Incremental row replacement appends into the owned grapheme arena.
    // Compact periodically so a busy long-lived pane stays memory-bounded.
    if (pane_frame.grapheme_bytes.items.len > cell_count * 32) try pane_frame.compact();
    return changed;
}

fn color(value: c.YamColor) frame.Color {
    if (value.tag == c.YAM_COLOR_PALETTE) {
        if (value.palette < 16) return .{ .ansi = @intCast(value.palette) };
        return .{ .indexed = value.palette };
    }
    if (value.tag == c.YAM_COLOR_RGB) return .{ .rgb = .{ .r = value.r, .g = value.g, .b = value.b } };
    return .default;
}
