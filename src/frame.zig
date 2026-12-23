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

/// An offset into a Frame-owned row text arena.
const TextSpan = struct {
    offset: u32 = 0,
    len: u32 = 0,
};

pub const Cell = struct {
    grapheme: TextSpan = .{},
    hyperlink: TextSpan = .{},
    kind: CellKind = .text,
    style: Style = .{},
};

pub const Rect = struct {
    x: usize,
    y: usize,
    width: usize,
    height: usize,
};

/// A terminal-sized desired/presented image. Graphemes and hyperlinks are
/// copied into this frame's own row arenas; no cell borrows libghostty or
/// another frame's memory.
pub const Frame = struct {
    allocator: std.mem.Allocator,
    width: usize,
    height: usize,
    cells: []Cell,
    /// Row-local grapheme and URI storage. The cell's row is already known
    /// during composition and serialization, so spans need no row index.
    grapheme_rows: []std.ArrayListUnmanaged(u8),

    pub fn init(allocator: std.mem.Allocator, width: usize, height: usize) !Frame {
        if (height > std.math.maxInt(u32)) return error.FrameTooTall;
        const cells = try allocator.alloc(Cell, width * height);
        errdefer allocator.free(cells);
        @memset(cells, Cell{});
        const grapheme_rows = try allocator.alloc(std.ArrayListUnmanaged(u8), height);
        @memset(grapheme_rows, .empty);
        return .{ .allocator = allocator, .width = width, .height = height, .cells = cells, .grapheme_rows = grapheme_rows };
    }

    pub fn deinit(self: *Frame) void {
        self.allocator.free(self.cells);
        for (self.grapheme_rows) |*row| row.deinit(self.allocator);
        self.allocator.free(self.grapheme_rows);
        self.* = undefined;
    }

    pub fn clear(self: *Frame) void {
        @memset(self.cells, Cell{});
        for (self.grapheme_rows) |*row| row.clearRetainingCapacity();
    }

    /// Replace one semantic row while retaining its storage capacity.
    pub fn clearRow(self: *Frame, y: usize) void {
        std.debug.assert(y < self.height);
        @memset(self.cells[y * self.width .. (y + 1) * self.width], Cell{});
        self.grapheme_rows[y].clearRetainingCapacity();
    }

    pub fn cell(self: *const Frame, x: usize, y: usize) *const Cell {
        std.debug.assert(x < self.width and y < self.height);
        return &self.cells[y * self.width + x];
    }

    pub fn grapheme(self: *const Frame, value: Cell, y: usize) []const u8 {
        return self.text(value.grapheme, y);
    }

    pub fn hyperlink(self: *const Frame, value: Cell, y: usize) []const u8 {
        return self.text(value.hyperlink, y);
    }

    fn text(self: *const Frame, span: TextSpan, y: usize) []const u8 {
        if (span.len == 0) return "";
        const start: usize = span.offset;
        const end = start + span.len;
        std.debug.assert(y < self.grapheme_rows.len and end <= self.grapheme_rows[y].items.len);
        return self.grapheme_rows[y].items[start..end];
    }

    /// Set a cell from a caller-owned UTF-8 grapheme. It is copied into this
    /// frame's arena and may be any byte length; callers validate UTF-8 at the
    /// libghostty extraction boundary. Maintains the wide-glyph pairing
    /// invariant so partial overwrites (such as overlays cutting across a wide
    /// glyph) never leave orphaned leads or orphaned tails.
    pub fn set(self: *Frame, x: usize, y: usize, grapheme_bytes: []const u8, kind: CellKind, style: Style) !void {
        return self.setWithHyperlink(x, y, grapheme_bytes, kind, style, "");
    }

    /// The caller supplies a URI already validated for OSC 8 output. Adjacent
    /// cells of a link share its arena entry instead of storing it per glyph.
    pub fn setWithHyperlink(self: *Frame, x: usize, y: usize, grapheme_bytes: []const u8, kind: CellKind, style: Style, uri: []const u8) !void {
        std.debug.assert(x < self.width and y < self.height);
        std.debug.assert(kind != .wide_tail or uri.len == 0);
        const row = &self.grapheme_rows[y];
        var link: TextSpan = .{};
        if (uri.len != 0 and x != 0) {
            const prev_x = if (self.cell(x - 1, y).kind == .wide_tail and x > 1) x - 2 else x - 1;
            const prev = self.cell(prev_x, y).*;
            if (std.mem.eql(u8, self.hyperlink(prev, y), uri)) link = prev.hyperlink;
        }
        const extra_uri = if (link.len == 0) uri else "";
        const extra = grapheme_bytes.len +| extra_uri.len;
        if (extra > std.math.maxInt(u32) - row.items.len) return error.GraphemeArenaTooLarge;
        try row.ensureUnusedCapacity(self.allocator, extra);
        const offset: u32 = @intCast(row.items.len);
        row.appendSliceAssumeCapacity(grapheme_bytes);
        if (extra_uri.len != 0) {
            link = .{ .offset = @intCast(row.items.len), .len = @intCast(extra_uri.len) };
            row.appendSliceAssumeCapacity(extra_uri);
        }
        self.clearWideNeighbors(x, y, kind);
        self.cells[y * self.width + x] = .{
            .grapheme = .{ .offset = offset, .len = @intCast(grapheme_bytes.len) },
            .hyperlink = link,
            .kind = kind,
            .style = style,
        };
    }

    pub fn setBlank(self: *Frame, x: usize, y: usize, style: Style) void {
        std.debug.assert(x < self.width and y < self.height);
        self.clearWideNeighbors(x, y, .text);
        self.cells[y * self.width + x] = .{ .style = style };
    }

    fn clearWideNeighbors(self: *Frame, x: usize, y: usize, incoming: CellKind) void {
        const row_base = y * self.width;
        if (incoming != .wide_tail and self.cells[row_base + x].kind == .wide_tail and x > 0) {
            self.cells[row_base + x - 1] = .{ .style = self.cells[row_base + x - 1].style };
        }
        if (x + 1 < self.width and self.cells[row_base + x + 1].kind == .wide_tail) {
            self.cells[row_base + x + 1] = .{ .style = self.cells[row_base + x + 1].style };
        }
    }

    pub fn cellEql(self: *const Frame, other: *const Frame, a: Cell, b: Cell, y: usize) bool {
        return a.kind == b.kind and std.meta.eql(a.style, b.style) and
            std.mem.eql(u8, self.grapheme(a, y), other.grapheme(b, y)) and
            std.mem.eql(u8, self.hyperlink(a, y), other.hyperlink(b, y));
    }

    /// Copy pane-local source cells into the outer frame, including the text
    /// and hyperlink bytes referenced by each cell.
    pub fn blit(self: *Frame, destination: Rect, source: *const Frame, source_rect: Rect) !void {
        const rows = @min(destination.height, source_rect.height);
        for (0..rows) |row| try self.blitRow(destination, source, source_rect, row);
    }

    pub fn copyDamagedFrom(self: *Frame, source: *const Frame, damage: *const Damage) !void {
        std.debug.assert(self.width == source.width and self.height == source.height and self.height == damage.rows.len);
        const bounds = Rect{ .x = 0, .y = 0, .width = self.width, .height = self.height };
        for (damage.rows, 0..) |dirty, y| {
            if (dirty == 0) continue;
            self.clearRow(y);
            try self.blitRow(bounds, source, bounds, y);
        }
    }

    pub fn blitRow(self: *Frame, destination: Rect, source: *const Frame, source_rect: Rect, row: usize) !void {
        if (row >= destination.height or row >= source_rect.height or destination.y + row >= self.height or source_rect.y + row >= source.height) return;
        const columns = @min(destination.width, source_rect.width);
        for (0..columns) |column| {
            if (destination.x + column >= self.width or source_rect.x + column >= source.width) break;
            const source_y = source_rect.y + row;
            const source_cell = source.cell(source_rect.x + column, source_y).*;
            try self.setWithHyperlink(destination.x + column, destination.y + row, source.grapheme(source_cell, source_y), source_cell.kind, source_cell.style, source.hyperlink(source_cell, source_y));
        }
    }
};

/// Row-oriented presentation damage. Terminal extraction is row-oriented too,
/// and a byte per row keeps merging and iteration cheaper than general region
/// normalization while supporting exact overlay restoration.
pub const Damage = struct {
    allocator: std.mem.Allocator,
    rows: []u8,

    pub fn init(allocator: std.mem.Allocator, height: usize) !Damage {
        const rows = try allocator.alloc(u8, height);
        @memset(rows, 0);
        return .{ .allocator = allocator, .rows = rows };
    }

    pub fn deinit(self: *Damage) void {
        self.allocator.free(self.rows);
        self.* = undefined;
    }

    pub fn clear(self: *Damage) void {
        @memset(self.rows, 0);
    }

    pub fn mark(self: *Damage, y: usize) void {
        if (y < self.rows.len) self.rows[y] = 1;
    }

    pub fn markRange(self: *Damage, y: usize, height: usize) void {
        const end = @min(self.rows.len, y +| height);
        if (y < end) @memset(self.rows[y..end], 1);
    }

    pub fn markAll(self: *Damage) void {
        @memset(self.rows, 1);
    }

    pub fn merge(self: *Damage, other: *const Damage) void {
        std.debug.assert(self.rows.len == other.rows.len);
        for (self.rows, other.rows) |*destination, source| destination.* |= source;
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
            if (previous.cellEql(next, previous.cell(x, y).*, next.cell(x, y).*, y)) {
                x += 1;
                continue;
            }
            const start = x;
            x += 1;
            while (x < max_x and !previous.cellEql(next, previous.cell(x, y).*, next.cell(x, y).*, y)) : (x += 1) {}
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

    try std.testing.expectEqualStrings(grapheme, outer.grapheme(outer.cell(2, 0).*, 0));
    try std.testing.expectEqual(Color{ .indexed = 238 }, outer.cell(2, 0).style.foreground);
}

test "clearing one row preserves other row graphemes" {
    var value = try Frame.init(std.testing.allocator, 2, 2);
    defer value.deinit();
    try value.set(0, 0, "top", .text, .{});
    try value.set(0, 1, "bottom", .text, .{});
    value.clearRow(0);

    try std.testing.expectEqualStrings("", value.grapheme(value.cell(0, 0).*, 0));
    try std.testing.expectEqualStrings("bottom", value.grapheme(value.cell(0, 1).*, 1));
    try std.testing.expectEqual(@as(usize, 0), value.grapheme_rows[0].items.len);
}

test "copying damage replaces only marked rows" {
    var source = try Frame.init(std.testing.allocator, 1, 2);
    defer source.deinit();
    var destination = try Frame.init(std.testing.allocator, 1, 2);
    defer destination.deinit();
    try source.set(0, 0, "new-top", .text, .{});
    try source.set(0, 1, "new-bottom", .text, .{});
    try destination.set(0, 0, "old-top", .text, .{});
    try destination.set(0, 1, "old-bottom", .text, .{});
    var damage = try Damage.init(std.testing.allocator, 2);
    defer damage.deinit();
    damage.mark(1);

    try destination.copyDamagedFrom(&source, &damage);
    try std.testing.expectEqualStrings("old-top", destination.grapheme(destination.cell(0, 0).*, 0));
    try std.testing.expectEqualStrings("new-bottom", destination.grapheme(destination.cell(0, 1).*, 1));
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
