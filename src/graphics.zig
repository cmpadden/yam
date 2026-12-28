//! Project Ghostty's pane-local image placements into a bounded pixel plane.
//! Pixels are borrowed for one render transaction; Ghostty owns the originals.
const std = @import("std");
const c = @import("c");
const frame = @import("frame.zig");
const layout = @import("layout.zig");
const LiveRef = @import("pane.zig").LiveRef;
const Size = @import("geometry.zig").Size;

pub const max_placements = 32;
pub const max_pixels = 1024 * 1024 / 4;

pub const Point = struct { x: u32, y: u32 };
pub const Extent = struct { width: u32, height: u32 };
pub const Source = struct { origin: Point, size: Extent };

pub const Placement = struct {
    generation: u64,
    pane: LiveRef,
    pane_rect: layout.Rect,
    origin: Point,
    size: Extent,
    /// Crop in the scaled destination, and the source it maps to.
    skip: Point,
    scaled: Extent,
    source: Source,
    z: i32,

    pub fn area(self: Placement) usize {
        return @as(usize, self.size.width) * self.size.height;
    }

    pub fn overlapsOverlay(self: Placement, geometry: Size, overlay: *const frame.Damage) bool {
        const start = self.origin.y / geometry.cell_height;
        const end = std.math.divCeil(u32, self.origin.y + self.size.height, geometry.cell_height) catch unreachable;
        for (overlay.rows[start..end]) |row| if (row != 0) return true;
        return false;
    }
};

pub const Pixels = struct {
    extent: Extent,
    bytes: []const u8,
    channels: u8,

    pub fn sample(self: Pixels, x: u32, y: u32) [4]u8 {
        const i = (@as(usize, y) * self.extent.width + x) * self.channels;
        return switch (self.channels) {
            1 => .{ self.bytes[i], self.bytes[i], self.bytes[i], 255 },
            2 => .{ self.bytes[i], self.bytes[i], self.bytes[i], self.bytes[i + 1] },
            3 => .{ self.bytes[i], self.bytes[i + 1], self.bytes[i + 2], 255 },
            4 => self.bytes[i..][0..4].*,
            else => unreachable,
        };
    }
};

pub const Scene = struct {
    pub const Entry = struct { placement: Placement, pixels: ?Pixels };
    entries: [max_placements]Entry = undefined,
    len: usize = 0,
    area: usize = 0,

    pub fn add(self: *Scene, placement: Placement, pixels: ?Pixels) void {
        const area = placement.area();
        if (self.len == max_placements or area > max_pixels - self.area) return;
        self.entries[self.len] = .{ .placement = placement, .pixels = pixels };
        self.len += 1;
        self.area += area;
    }

    pub fn retainsPlacements(self: *const Scene) bool {
        for (self.entries[0..self.len]) |entry| if (entry.pixels == null) return true;
        return false;
    }
};

const Local = struct {
    generation: u64 = 0,
    image_id: u32 = 0,
    col: i32 = 0,
    row: i32 = 0,
    x_offset: u32 = 0,
    y_offset: u32 = 0,
    scaled: Extent = .{ .width = 0, .height = 0 },
    source: Source = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 0, .height = 0 } },
    z: i32 = 0,

    fn project(self: Local, pane: LiveRef, rect: layout.Rect, size: Size) ?Placement {
        if (self.scaled.width == 0 or self.scaled.height == 0 or self.source.size.width == 0 or self.source.size.height == 0) return null;
        const pw: i64 = @as(i64, rect.width) * size.cell_width;
        const ph: i64 = @as(i64, rect.height) * size.cell_height;
        const x: i64 = @as(i64, self.col) * size.cell_width + self.x_offset;
        const y: i64 = @as(i64, self.row) * size.cell_height + self.y_offset;
        const left = @max(0, x);
        const top = @max(0, y);
        const right = @min(x + self.scaled.width, pw);
        const bottom = @min(y + self.scaled.height, ph);
        if (left >= right or top >= bottom) return null;
        return .{
            .generation = self.generation,
            .pane = pane,
            .pane_rect = rect,
            .origin = .{ .x = @intCast(@as(i64, rect.x) * size.cell_width + left), .y = @intCast(@as(i64, rect.y) * size.cell_height + top) },
            .size = .{ .width = @intCast(right - left), .height = @intCast(bottom - top) },
            .skip = .{ .x = @intCast(left - x), .y = @intCast(top - y) },
            .scaled = self.scaled,
            .source = self.source,
            .z = self.z,
        };
    }
};

pub fn collect(scene: *Scene, terminal: *anyopaque, state: c.GhosttyRenderState, images: c.GhosttyRenderStateImageIterator, pane: LiveRef, rect: layout.Rect, geometry: Size, overlay: *const frame.Damage) !void {
    var iterator = images;
    if (c.ghostty_render_state_get(state, c.GHOSTTY_RENDER_STATE_DATA_IMAGE_ITERATOR, @ptrCast(&iterator)) != c.GHOSTTY_SUCCESS) return error.ImageSnapshotFailed;
    var storage: c.GhosttyKittyGraphics = null;
    if (c.ghostty_terminal_get(@ptrCast(terminal), c.GHOSTTY_TERMINAL_DATA_KITTY_GRAPHICS, @ptrCast(&storage)) != c.GHOSTTY_SUCCESS) return error.ImageSnapshotFailed;
    // Bound traversal as well as output. Offscreen entries are already filtered
    // by Ghostty; an application can still create many overlapping placements.
    var examined: usize = 0;
    while (examined < max_placements * 4 and scene.len < max_placements and c.ghostty_render_state_image_iterator_next(iterator)) : (examined += 1) {
        var loc: Local = .{};
        const keys = [_]c.GhosttyRenderStateImageData{
            c.GHOSTTY_RENDER_STATE_IMAGE_DATA_IMAGE_ID,      c.GHOSTTY_RENDER_STATE_IMAGE_DATA_IMAGE_GENERATION,
            c.GHOSTTY_RENDER_STATE_IMAGE_DATA_VIEWPORT_COL,  c.GHOSTTY_RENDER_STATE_IMAGE_DATA_VIEWPORT_ROW,
            c.GHOSTTY_RENDER_STATE_IMAGE_DATA_CELL_OFFSET_X, c.GHOSTTY_RENDER_STATE_IMAGE_DATA_CELL_OFFSET_Y,
            c.GHOSTTY_RENDER_STATE_IMAGE_DATA_PIXEL_WIDTH,   c.GHOSTTY_RENDER_STATE_IMAGE_DATA_PIXEL_HEIGHT,
            c.GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_X,      c.GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_Y,
            c.GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_WIDTH,  c.GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_HEIGHT,
            c.GHOSTTY_RENDER_STATE_IMAGE_DATA_Z,
        };
        var values = [_]?*anyopaque{
            &loc.image_id,        &loc.generation,      &loc.col,               &loc.row,
            &loc.x_offset,        &loc.y_offset,        &loc.scaled.width,      &loc.scaled.height,
            &loc.source.origin.x, &loc.source.origin.y, &loc.source.size.width, &loc.source.size.height,
            &loc.z,
        };
        if (c.ghostty_render_state_image_get_multi(iterator, keys.len, &keys, &values, null) != c.GHOSTTY_SUCCESS) return error.ImageSnapshotFailed;
        const p = loc.project(pane, rect, geometry) orelse continue;
        if (p.overlapsOverlay(geometry, overlay) or p.area() > max_pixels - scene.area) continue;
        const pixels = readPixels(storage, loc.image_id, loc.source) orelse continue;
        scene.add(p, pixels);
    }
}

fn readPixels(storage: c.GhosttyKittyGraphics, id: u32, source: Source) ?Pixels {
    const image = c.ghostty_kitty_graphics_image(storage, id) orelse return null;
    var width: u32 = 0;
    var height: u32 = 0;
    var format: c.GhosttyKittyImageFormat = undefined;
    var pixels: c.GhosttyString = undefined;
    const keys = [_]c.GhosttyKittyGraphicsImageData{
        c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_WIDTH,  c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_HEIGHT,
        c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_FORMAT, c.GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_PIXELS,
    };
    var values = [_]?*anyopaque{ &width, &height, &format, &pixels };
    if (c.ghostty_kitty_graphics_image_get_multi(image, keys.len, &keys, &values, null) != c.GHOSTTY_SUCCESS) return null;
    const channels: u8 = switch (format) {
        c.GHOSTTY_KITTY_IMAGE_FORMAT_RGB => 3,
        c.GHOSTTY_KITTY_IMAGE_FORMAT_RGBA => 4,
        c.GHOSTTY_KITTY_IMAGE_FORMAT_GRAY => 1,
        c.GHOSTTY_KITTY_IMAGE_FORMAT_GRAY_ALPHA => 2,
        else => return null,
    };
    if (@as(u128, width) * height * channels != pixels.len or pixels.len == 0) return null;
    if (source.origin.x >= width or source.origin.y >= height or source.size.width > width - source.origin.x or source.size.height > height - source.origin.y) return null;
    return .{ .extent = .{ .width = width, .height = height }, .bytes = pixels.ptr[0..pixels.len], .channels = channels };
}

test "projection clips source and destination at all pane edges" {
    const loc: Local = .{
        .col = -1,
        .row = -1,
        .x_offset = 2,
        .scaled = .{ .width = 30, .height = 60 },
        .source = .{ .origin = .{ .x = 1, .y = 2 }, .size = .{ .width = 3, .height = 6 } },
    };
    const p = loc.project(.{ .bytes = @splat(0) }, .{ .x = 7, .y = 4, .width = 2, .height = 2 }, .{ .columns = 80, .rows = 24, .cell_width = 8, .cell_height = 16 }).?;
    try std.testing.expectEqual(Point{ .x = 56, .y = 64 }, p.origin);
    try std.testing.expectEqual(Point{ .x = 6, .y = 16 }, p.skip);
    try std.testing.expectEqual(Extent{ .width = 16, .height = 32 }, p.size);
    try std.testing.expectEqual(loc.source, p.source);
}
