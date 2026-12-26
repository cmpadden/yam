const std = @import("std");
const frame = @import("frame.zig");
const layout = @import("layout.zig");

pub const keys = "0123456789abcdefghijklmnopqrstuvwxyz";
pub const Label = struct { key: u8, rect: layout.Rect, focused: bool };

pub const Position = enum {
    center,
    @"top-left",
    @"top-right",
    @"bottom-left",
    @"bottom-right",
};

pub const default_position: Position = .center;

pub fn badgeRect(pane: layout.Rect, position: Position) ?frame.Rect {
    if (pane.width == 0 or pane.height == 0) return null;
    // Keep the key centered even when only one axis has room for padding.
    const width: usize = switch (pane.width) {
        1, 2 => 1,
        3, 4 => 3,
        else => 5,
    };
    const height: usize = if (pane.height >= 3) 3 else 1;
    const dx = pane.width - width;
    const dy = pane.height - height;
    return .{
        .x = pane.x + switch (position) {
            .center => dx / 2,
            .@"top-left", .@"bottom-left" => 0,
            .@"top-right", .@"bottom-right" => dx,
        },
        .y = pane.y + switch (position) {
            .center => dy / 2,
            .@"top-left", .@"top-right" => 0,
            .@"bottom-left", .@"bottom-right" => dy,
        },
        .width = width,
        .height = height,
    };
}

/// Scale the real split positions onto a two-cell grid, so every room has
/// a center cell. Deviate from the nearest grid line only when necessary to
/// leave enough space for keys.
const Axis = struct {
    const step = 2;

    edges: [2 * keys.len]usize = undefined,
    positions: [2 * keys.len]usize = undefined,
    len: usize = 0,
    gap: usize,
    span: usize = 0,

    fn add(self: *Axis, edge: usize) void {
        const i = for (self.edges[0..self.len], 0..) |existing, index| {
            if (existing == edge) return;
            if (existing > edge) break index;
        } else self.len;
        @memmove(self.edges[i + 1 .. self.len + 1], self.edges[i..self.len]);
        self.edges[i] = edge;
        self.len += 1;
    }

    fn fit(self: *Axis, preferred: usize, available: usize) bool {
        const minimum = (self.len - 1) * self.gap;
        if (minimum > available) return false;
        const span = @max(minimum, @min(preferred, available));
        self.span = span - span % step;
        const source_span = self.edges[self.len - 1] - self.edges[0];
        self.positions[0] = 0;
        for (self.edges[1..self.len], 1..) |edge, i| {
            const scaled = (self.span / step) * (edge - self.edges[0]);
            const nearest = step * ((scaled + source_span / 2) / source_span);
            const lower = self.positions[i - 1] + self.gap;
            const upper = self.span - (self.len - 1 - i) * self.gap;
            self.positions[i] = std.math.clamp(nearest, lower, upper);
        }
        return true;
    }

    fn project(self: *const Axis, edge: usize) usize {
        const i = std.mem.indexOfScalar(usize, self.edges[0..self.len], edge).?;
        return self.positions[i];
    }
};

pub const Map = struct {
    // Bounds for the wireframe, excluding the panel and its padding.
    pub const max_width = 57;
    pub const max_height = 19;
    columns: Axis = .{ .gap = 4 },
    rows: Axis = .{ .gap = 2 },
    panel_width: usize,

    pub fn init(items: []const Label, width: usize, available_height: usize) ?Map {
        if (items.len == 0 or items.len > keys.len or width < 18 or available_height < 7) return null;
        var map: Map = .{ .panel_width = width };
        for (items) |item| {
            const rect = item.rect;
            if (rect.width == 0 or rect.height == 0) return null;
            // The separator belongs to both rooms on the map. The extra
            // cell makes the far edge coincide with the next pane's start.
            map.columns.add(rect.x);
            map.columns.add(@as(usize, rect.right()) + 1);
            map.rows.add(rect.y);
            map.rows.add(@as(usize, rect.bottom()) + 1);
        }
        const single = items.len == 1;
        if (!map.columns.fit(if (single) 16 else 36, @min(max_width - 1, width - 5))) return null;
        if (!map.rows.fit(if (single) 2 else 8, @min(max_height - 1, available_height - 5))) return null;
        return map;
    }

    pub fn panelHeight(self: *const Map) usize {
        return self.rows.span + 5;
    }

    /// Room bounds include the shared walls on all four sides.
    pub fn room(self: *const Map, rect: layout.Rect) frame.Rect {
        const left = self.columns.project(rect.x);
        const top = self.rows.project(rect.y);
        return .{
            .x = left,
            .y = top,
            .width = self.columns.project(@as(usize, rect.right()) + 1) - left + 1,
            .height = self.rows.project(@as(usize, rect.bottom()) + 1) - top + 1,
        };
    }
};

test "map preserves shared walls and gives a tiny room space for its key" {
    const labels = [_]Label{
        .{ .key = '0', .rect = .{ .x = 7, .y = 0, .width = 70, .height = 11 }, .focused = true },
        .{ .key = '1', .rect = .{ .x = 78, .y = 0, .width = 1, .height = 2 }, .focused = false },
        .{ .key = '2', .rect = .{ .x = 78, .y = 3, .width = 1, .height = 8 }, .focused = false },
    };
    const map = Map.init(&labels, 80, 24).?;
    const left = map.room(labels[0].rect);
    const top = map.room(labels[1].rect);
    const bottom = map.room(labels[2].rect);
    try std.testing.expectEqual(left.x + left.width - 1, top.x);
    try std.testing.expectEqual(top.x, bottom.x);
    try std.testing.expectEqual(top.y + top.height - 1, bottom.y);
    try std.testing.expectEqual(left.height, bottom.y + bottom.height);
    try std.testing.expect(top.width >= 5 and top.height >= 3);
    try std.testing.expect(left.width > top.width);
    try std.testing.expect(Map.init(&labels, 80, 8) == null);
}

test "nested halves retain their one-half, one-quarter, one-quarter proportions" {
    const labels = [_]Label{
        .{ .key = '0', .rect = .{ .x = 0, .y = 0, .width = 39, .height = 55 }, .focused = false },
        .{ .key = '1', .rect = .{ .x = 40, .y = 0, .width = 39, .height = 27 }, .focused = false },
        .{ .key = '2', .rect = .{ .x = 40, .y = 28, .width = 39, .height = 13 }, .focused = false },
        .{ .key = '3', .rect = .{ .x = 40, .y = 42, .width = 39, .height = 13 }, .focused = true },
    };
    const map = Map.init(&labels, 100, 56).?;
    const left = map.room(labels[0].rect);
    try std.testing.expectEqual(map.columns.span / 2, left.width - 1);
    try std.testing.expectEqual(map.rows.span / 2, map.room(labels[1].rect).height - 1);
    try std.testing.expectEqual(map.rows.span / 4, map.room(labels[2].rect).height - 1);
    try std.testing.expectEqual(map.rows.span / 4, map.room(labels[3].rect).height - 1);
}

test "uneven pane rooms always have a single center cell" {
    const labels = [_]Label{
        .{ .key = '0', .rect = .{ .x = 0, .y = 0, .width = 37, .height = 23 }, .focused = false },
        .{ .key = '1', .rect = .{ .x = 38, .y = 0, .width = 42, .height = 5 }, .focused = false },
        .{ .key = '2', .rect = .{ .x = 38, .y = 6, .width = 42, .height = 7 }, .focused = false },
        .{ .key = '3', .rect = .{ .x = 38, .y = 14, .width = 42, .height = 9 }, .focused = true },
    };
    for (36..45) |width| for (11..16) |height| {
        const map = Map.init(&labels, width, height).?;
        for (labels) |label| {
            const room = map.room(label.rect);
            try std.testing.expectEqual(@as(usize, 1), room.width % 2);
            try std.testing.expectEqual(@as(usize, 1), room.height % 2);
        }
    };
}

test "keycap placement is flush with the pane corners" {
    const pane: layout.Rect = .{ .x = 10, .y = 20, .width = 17, .height = 9 };
    const Case = struct { position: Position, x: usize, y: usize };
    for ([_]Case{
        .{ .position = .center, .x = 16, .y = 23 },
        .{ .position = .@"top-left", .x = 10, .y = 20 },
        .{ .position = .@"top-right", .x = 22, .y = 20 },
        .{ .position = .@"bottom-left", .x = 10, .y = 26 },
        .{ .position = .@"bottom-right", .x = 22, .y = 26 },
    }) |case| {
        const expected: frame.Rect = .{ .x = case.x, .y = case.y, .width = 5, .height = 3 };
        try std.testing.expectEqual(expected, badgeRect(pane, case.position).?);
    }
}

test "keycap padding shrinks independently on each axis" {
    const narrow: layout.Rect = .{ .x = 10, .y = 20, .width = 4, .height = 3 };
    const short: layout.Rect = .{ .x = 10, .y = 20, .width = 5, .height = 2 };
    const tiny: layout.Rect = .{ .x = 10, .y = 20, .width = 2, .height = 1 };
    try std.testing.expectEqual(frame.Rect{ .x = 10, .y = 20, .width = 3, .height = 3 }, badgeRect(narrow, default_position).?);
    try std.testing.expectEqual(frame.Rect{ .x = 10, .y = 20, .width = 5, .height = 1 }, badgeRect(short, default_position).?);
    try std.testing.expectEqual(frame.Rect{ .x = 10, .y = 20, .width = 1, .height = 1 }, badgeRect(tiny, default_position).?);
}
