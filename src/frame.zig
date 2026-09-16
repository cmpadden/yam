const std = @import("std");

/// A color remains semantic until the ANSI backend writes it. Palette colors
/// must not be resolved through libghostty and flattened to RGB: the attached
/// outer terminal owns its palette/theme.
pub const Color = union(enum) {
    default,
    ansi: u4,
    indexed: u8,
    rgb: Rgb,

    pub const Rgb = struct { r: u8, g: u8, b: u8 };
};

pub const Underline = enum { none, single, double, curly, dotted, dashed };

pub const Style = struct {
    foreground: Color = .default,
    background: Color = .default,
    underline_color: Color = .default,
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: Underline = .none,
    inverse: bool = false,
    invisible: bool = false,
    strikethrough: bool = false,
};

pub const CellKind = enum {
    text,
    /// The trailing terminal column of a double-width glyph. It has no
    /// independently renderable grapheme; its leading cell owns the glyph.
    wide_tail,
};

/// An offset into a Frame-owned UTF-8 arena. An empty slice is a visually
/// blank cell, which may still be styled and must therefore remain a real
/// presentation cell.
pub const Grapheme = struct {
    offset: u32 = 0,
    len: u32 = 0,
};

pub const Cell = struct {
    grapheme: Grapheme = .{},
    kind: CellKind = .text,
    style: Style = .{},
};

pub const Rect = struct {
    x: usize,
    y: usize,
    width: usize,
    height: usize,
};

/// A terminal-sized desired/presented image. Every non-empty grapheme is
/// copied into this frame's own UTF-8 arena, so no cell borrows libghostty or
/// another frame's memory. The arena permits arbitrary combining sequences,
/// ZWJ emoji, and future OSC text without a fixed codepoint limit.
pub const Frame = struct {
    allocator: std.mem.Allocator,
    width: usize,
    height: usize,
    cells: []Cell,
    grapheme_bytes: std.ArrayListUnmanaged(u8) = .empty,

    pub fn init(allocator: std.mem.Allocator, width: usize, height: usize) !Frame {
        const cells = try allocator.alloc(Cell, width * height);
        @memset(cells, Cell{});
        return .{ .allocator = allocator, .width = width, .height = height, .cells = cells };
    }

    pub fn deinit(self: *Frame) void {
        self.allocator.free(self.cells);
        self.grapheme_bytes.deinit(self.allocator);
        self.* = undefined;
    }

    /// Reset presentation cells and reclaim all old grapheme storage. This is
    /// appropriate when rebuilding a complete desired frame; incremental
    /// composition should preserve unchanged cells and append only new text.
    pub fn clear(self: *Frame) void {
        @memset(self.cells, Cell{});
        self.grapheme_bytes.clearRetainingCapacity();
    }

    pub fn cell(self: *const Frame, x: usize, y: usize) *const Cell {
        std.debug.assert(x < self.width and y < self.height);
        return &self.cells[y * self.width + x];
    }

    pub fn grapheme(self: *const Frame, value: Cell) []const u8 {
        const start: usize = value.grapheme.offset;
        const end = start + value.grapheme.len;
        std.debug.assert(end <= self.grapheme_bytes.items.len);
        return self.grapheme_bytes.items[start..end];
    }

    /// Set a cell from a caller-owned UTF-8 grapheme. It is copied into this
    /// frame's arena and may be any byte length; callers validate UTF-8 at the
    /// libghostty extraction boundary.
    pub fn set(self: *Frame, x: usize, y: usize, grapheme_bytes: []const u8, kind: CellKind, style: Style) !void {
        std.debug.assert(x < self.width and y < self.height);
        if (grapheme_bytes.len > std.math.maxInt(u32) or self.grapheme_bytes.items.len > std.math.maxInt(u32)) {
            return error.GraphemeArenaTooLarge;
        }
        const offset: u32 = @intCast(self.grapheme_bytes.items.len);
        try self.grapheme_bytes.appendSlice(self.allocator, grapheme_bytes);
        self.cells[y * self.width + x] = .{
            .grapheme = .{ .offset = offset, .len = @intCast(grapheme_bytes.len) },
            .kind = kind,
            .style = style,
        };
    }

    /// Reclaim superseded incremental graphemes while preserving every current
    /// cell. This keeps long-lived dirty-row pane frames memory-bounded.
    pub fn compact(self: *Frame) !void {
        var bytes: std.ArrayListUnmanaged(u8) = .empty;
        errdefer bytes.deinit(self.allocator);
        for (self.cells) |*current| {
            const text = self.grapheme(current.*);
            if (bytes.items.len > std.math.maxInt(u32) or text.len > std.math.maxInt(u32)) return error.GraphemeArenaTooLarge;
            const offset: u32 = @intCast(bytes.items.len);
            try bytes.appendSlice(self.allocator, text);
            current.grapheme = .{ .offset = offset, .len = @intCast(text.len) };
        }
        self.grapheme_bytes.deinit(self.allocator);
        self.grapheme_bytes = bytes;
    }

    pub fn setBlank(self: *Frame, x: usize, y: usize, style: Style) void {
        std.debug.assert(x < self.width and y < self.height);
        self.cells[y * self.width + x] = .{ .style = style };
    }

    pub fn cellEql(self: *const Frame, other: *const Frame, a: Cell, b: Cell) bool {
        return a.kind == b.kind and std.meta.eql(a.style, b.style) and
            std.mem.eql(u8, self.grapheme(a), other.grapheme(b));
    }

    /// Copy pane-local source cells into the outer frame. Graphemes are copied
    /// into the destination arena; source frame offsets never leak across the
    /// composition boundary.
    pub fn blit(self: *Frame, destination: Rect, source: *const Frame, source_rect: Rect) !void {
        const rows = @min(destination.height, source_rect.height);
        const columns = @min(destination.width, source_rect.width);
        for (0..rows) |row| {
            if (destination.y + row >= self.height or source_rect.y + row >= source.height) break;
            for (0..columns) |column| {
                if (destination.x + column >= self.width or source_rect.x + column >= source.width) break;
                const source_cell = source.cell(source_rect.x + column, source_rect.y + row).*;
                try self.set(destination.x + column, destination.y + row, source.grapheme(source_cell), source_cell.kind, source_cell.style);
            }
        }
    }
};

pub const Span = struct { y: usize, x: usize, width: usize };

/// Invoke `emit` for each contiguous changed cell run inside `dirty`. Frame
/// ownership is part of equality because grapheme offsets are frame-local.
pub fn changedSpans(previous: *const Frame, next: *const Frame, dirty: Rect, context: anytype, comptime emit: fn (@TypeOf(context), Span) void) void {
    std.debug.assert(previous.width == next.width and previous.height == next.height);
    const max_y = @min(next.height, dirty.y + dirty.height);
    const max_x = @min(next.width, dirty.x + dirty.width);
    for (dirty.y..max_y) |y| {
        var x = dirty.x;
        while (x < max_x) {
            if (previous.cellEql(next, previous.cell(x, y).*, next.cell(x, y).*)) {
                x += 1;
                continue;
            }
            const start = x;
            x += 1;
            while (x < max_x and !previous.cellEql(next, previous.cell(x, y).*, next.cell(x, y).*)) : (x += 1) {}
            emit(context, .{ .x = start, .y = y, .width = x - start });
        }
    }
}

test "arbitrary UTF-8 grapheme survives composition" {
    var pane = try Frame.init(std.testing.allocator, 2, 1);
    defer pane.deinit();
    var outer = try Frame.init(std.testing.allocator, 5, 1);
    defer outer.deinit();

    const grapheme = "👩‍💻";
    try pane.set(0, 0, grapheme, .text, .{ .foreground = .{ .indexed = 238 } });
    try outer.blit(.{ .x = 2, .y = 0, .width = 2, .height = 1 }, &pane, .{ .x = 0, .y = 0, .width = 2, .height = 1 });

    try std.testing.expectEqualStrings(grapheme, outer.grapheme(outer.cell(2, 0).*));
    try std.testing.expectEqual(Color{ .indexed = 238 }, outer.cell(2, 0).style.foreground);
}

test "styled blank is a changed cell" {
    var previous = try Frame.init(std.testing.allocator, 3, 1);
    defer previous.deinit();
    var next = try Frame.init(std.testing.allocator, 3, 1);
    defer next.deinit();
    next.setBlank(1, 0, .{ .background = .{ .indexed = 236 } });

    const Counter = struct { count: usize = 0, span: ?Span = null };
    var counter = Counter{};
    changedSpans(&previous, &next, .{ .x = 0, .y = 0, .width = 3, .height = 1 }, &counter, struct {
        fn emit(value: *Counter, span: Span) void {
            value.count += 1;
            value.span = span;
        }
    }.emit);

    try std.testing.expectEqual(@as(usize, 1), counter.count);
    try std.testing.expectEqual(Span{ .x = 1, .y = 0, .width = 1 }, counter.span.?);
}

test "equal graphemes in separate frame arenas do not diff" {
    var previous = try Frame.init(std.testing.allocator, 1, 1);
    defer previous.deinit();
    var next = try Frame.init(std.testing.allocator, 1, 1);
    defer next.deinit();
    try previous.set(0, 0, "e\xcc\x81", .text, .{});
    try next.set(0, 0, "e\xcc\x81", .text, .{});

    const Counter = struct { count: usize = 0 };
    var counter = Counter{};
    changedSpans(&previous, &next, .{ .x = 0, .y = 0, .width = 1, .height = 1 }, &counter, struct {
        fn emit(value: *Counter, _: Span) void {
            value.count += 1;
        }
    }.emit);
    try std.testing.expectEqual(@as(usize, 0), counter.count);
}
