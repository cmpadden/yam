const std = @import("std");
const frame = @import("frame.zig");

const c = @import("c");

pub const CursorShape = enum { block, bar, underline, hollow_block };

pub const Cursor = struct {
    x: u16,
    y: u16,
    visible: bool,
    blinking: bool = false,
    shape: CursorShape = .block,
};

/// Persistent libghostty render state for one pane. Tracks dirty rows across
/// updates and extracts directly into a Zig `frame.Frame` in one pass with no
/// intermediate C cell copy or per-pane scratch arena.
pub const RenderCache = struct {
    state: c.GhosttyRenderState,
    iterator: c.GhosttyRenderStateRowIterator,
    cells: c.GhosttyRenderStateRowCells,
    images: c.GhosttyRenderStateImageIterator,
    defaults: LocalDefaults = .{},
    palette: ?LocalPalette = null,

    pub fn init() !RenderCache {
        var state: c.GhosttyRenderState = null;
        var iterator: c.GhosttyRenderStateRowIterator = null;
        var cells: c.GhosttyRenderStateRowCells = null;
        var images: c.GhosttyRenderStateImageIterator = null;
        errdefer {
            if (cells != null) c.ghostty_render_state_row_cells_free(cells);
            if (iterator != null) c.ghostty_render_state_row_iterator_free(iterator);
            if (state != null) c.ghostty_render_state_free(state);
        }
        if (c.ghostty_render_state_new(null, &state) != c.GHOSTTY_SUCCESS) return error.RenderCacheInitFailed;
        if (c.ghostty_render_state_row_iterator_new(null, &iterator) != c.GHOSTTY_SUCCESS) return error.RenderCacheInitFailed;
        if (c.ghostty_render_state_row_cells_new(null, &cells) != c.GHOSTTY_SUCCESS) return error.RenderCacheInitFailed;
        if (c.ghostty_render_state_image_iterator_new(null, &images) != c.GHOSTTY_SUCCESS) return error.RenderCacheInitFailed;
        return .{ .state = state, .iterator = iterator, .cells = cells, .images = images };
    }

    pub fn deinit(self: *RenderCache) void {
        c.ghostty_render_state_image_iterator_free(self.images);
        c.ghostty_render_state_row_cells_free(self.cells);
        c.ghostty_render_state_row_iterator_free(self.iterator);
        c.ghostty_render_state_free(self.state);
        self.* = undefined;
    }

    /// Force the next extraction to repopulate every visible row without
    /// reallocating the underlying render-state handles.
    pub fn markFullDirty(self: *const RenderCache) !void {
        var dirty: c.GhosttyRenderStateDirty = c.GHOSTTY_RENDER_STATE_DIRTY_FULL;
        if (c.ghostty_render_state_set(self.state, c.GHOSTTY_RENDER_STATE_OPT_DIRTY, &dirty) != c.GHOSTTY_SUCCESS) {
            return error.RenderStateDirtyFailed;
        }
    }

    /// Read viewport-synchronized cursor position, visibility, blinking, and
    /// visual style from the render state. Ensures the state has been updated
    /// at least once if queried before the first frame extraction.
    pub fn cursor(self: *const RenderCache, terminal: *anyopaque) ?Cursor {
        var cols: u16 = 0;
        if (c.ghostty_render_state_get(self.state, c.GHOSTTY_RENDER_STATE_DATA_COLS, &cols) != c.GHOSTTY_SUCCESS) return null;
        if (cols == 0) {
            if (c.ghostty_render_state_update(self.state, @ptrCast(terminal)) != c.GHOSTTY_SUCCESS) return null;
        }
        var raw = std.mem.zeroes(c.GhosttyRenderStateCursor);
        raw.size = @sizeOf(c.GhosttyRenderStateCursor);
        if (c.ghostty_render_state_get(self.state, c.GHOSTTY_RENDER_STATE_DATA_CURSOR, &raw) != c.GHOSTTY_SUCCESS) return null;
        const visible = raw.visible and raw.viewport_has_value;
        return .{
            .x = if (raw.viewport_has_value) raw.viewport_x else 0,
            .y = if (raw.viewport_has_value) raw.viewport_y else 0,
            .visible = visible,
            .blinking = raw.blinking,
            .shape = switch (raw.visual_style) {
                c.GHOSTTY_CURSOR_STYLE_BAR => .bar,
                c.GHOSTTY_CURSOR_STYLE_UNDERLINE => .underline,
                c.GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW => .hollow_block,
                else => .block,
            },
        };
    }
};

const LocalDefaults = struct {
    fg: frame.Color = .default,
    bg: frame.Color = .default,

    fn query(terminal: c.GhosttyTerminal) LocalDefaults {
        return .{
            .fg = overrideColor(terminal, c.GHOSTTY_TERMINAL_DATA_COLOR_FOREGROUND, c.GHOSTTY_TERMINAL_DATA_COLOR_FOREGROUND_DEFAULT),
            .bg = overrideColor(terminal, c.GHOSTTY_TERMINAL_DATA_COLOR_BACKGROUND, c.GHOSTTY_TERMINAL_DATA_COLOR_BACKGROUND_DEFAULT),
        };
    }
};

fn rgbColor(rgb: c.GhosttyColorRgb) frame.Color {
    return .{ .rgb = .{ .r = rgb.r, .g = rgb.g, .b = rgb.b } };
}

fn overrideColor(terminal: c.GhosttyTerminal, current: c.GhosttyTerminalData, default: c.GhosttyTerminalData) frame.Color {
    var color: c.GhosttyColorRgb = undefined;
    if (c.ghostty_terminal_get(terminal, current, &color) != c.GHOSTTY_SUCCESS) return .default;
    var baseline: c.GhosttyColorRgb = undefined;
    if (c.ghostty_terminal_get(terminal, default, &baseline) == c.GHOSTTY_SUCCESS and std.meta.eql(color, baseline)) return .default;
    return rgbColor(color);
}

const LocalPalette = struct {
    const Colors = [256]c.GhosttyColorRgb;
    current: Colors,
    explicit: std.StaticBitSet(256),

    fn read(terminal: c.GhosttyTerminal, data: c.GhosttyTerminalData) !Colors {
        var colors: Colors = undefined;
        if (c.ghostty_terminal_get(terminal, data, &colors) != c.GHOSTTY_SUCCESS) return error.SnapshotFailed;
        return colors;
    }

    /// Ghostty exposes palette defaults and effective RGB but not the override
    /// mask. Setting defaults preserves explicit entries. Briefly vary every
    /// default, then restore it before rendering or processing more VT input.
    /// Entries that did not follow the change are explicit, even when their
    /// color equalled the original default. No pane output is forwarded.
    fn query(terminal: c.GhosttyTerminal) !LocalPalette {
        const current = try read(terminal, c.GHOSTTY_TERMINAL_DATA_COLOR_PALETTE);
        const baseline = try read(terminal, c.GHOSTTY_TERMINAL_DATA_COLOR_PALETTE_DEFAULT);
        var probe = baseline;
        for (&probe) |*rgb| rgb.r ^= 0xff;
        // A non-built-in probe owns palette storage once the setter succeeds.
        // Restoring reuses that storage or releases it; it won't allocate.
        var builtin: Colors = undefined;
        c.ghostty_color_palette_default(&builtin);
        if (std.meta.eql(probe, builtin)) probe[0].g ^= 0xff;
        if (c.ghostty_terminal_set(terminal, c.GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, &probe) != c.GHOSTTY_SUCCESS) return error.SnapshotFailed;
        const probed = read(terminal, c.GHOSTTY_TERMINAL_DATA_COLOR_PALETTE);
        if (c.ghostty_terminal_set(terminal, c.GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, &baseline) != c.GHOSTTY_SUCCESS) return error.SnapshotFailed;

        var explicit: std.StaticBitSet(256) = .empty;
        for (try probed, current, 0..) |after, before, index| {
            explicit.setValue(index, std.meta.eql(after, before));
        }
        return .{ .current = current, .explicit = explicit };
    }

    fn resolve(self: *const LocalPalette, color: frame.Color, default: frame.Color) frame.Color {
        const index: u8 = switch (color) {
            .default => return default,
            .rgb => return color,
            .ansi => |index| index,
            .indexed => |index| index,
        };
        return if (self.explicit.isSet(index)) rgbColor(self.current[index]) else color;
    }
};

/// Update a persistent pane-local frame from libghostty's dirty viewport rows
/// in a single pass. Clean panes return immediately after the dirty check.
pub fn captureDirtyInto(
    terminal: *anyopaque,
    cache: *RenderCache,
    pane_frame: *frame.Frame,
    damage: ?*frame.Damage,
    destination_y: usize,
) !bool {
    const allocator = pane_frame.allocator;
    if (pane_frame.width == 0 or pane_frame.height == 0) return false;
    if (pane_frame.width > std.math.maxInt(u16) or pane_frame.height > std.math.maxInt(u16)) return error.PaneTooLarge;
    const columns: u16 = @intCast(pane_frame.width);
    const rows: u16 = @intCast(pane_frame.height);

    if (c.ghostty_render_state_update(cache.state, @ptrCast(terminal)) != c.GHOSTTY_SUCCESS) return error.SnapshotFailed;

    const defaults = LocalDefaults.query(@ptrCast(terminal));
    // Unlike palette writes, OSC default-color writes do not dirty cells in
    // libghostty. Even blank cells need repainting when the background changes.
    if (!std.meta.eql(defaults, cache.defaults)) try cache.markFullDirty();
    var dirty_state: c.GhosttyRenderStateDirty = c.GHOSTTY_RENDER_STATE_DIRTY_FALSE;
    if (c.ghostty_render_state_get(cache.state, c.GHOSTTY_RENDER_STATE_DATA_DIRTY, &dirty_state) != c.GHOSTTY_SUCCESS) return error.SnapshotFailed;
    if (dirty_state == c.GHOSTTY_RENDER_STATE_DIRTY_FALSE) return false;
    // Ghostty marks palette operations as full damage, even if RGB is unchanged.
    // Ordinary row updates reuse the mask. Consume the probe's invalidation
    // immediately so it doesn't force another probe on the next capture.
    if (dirty_state == c.GHOSTTY_RENDER_STATE_DIRTY_FULL or cache.palette == null) {
        cache.palette = try LocalPalette.query(@ptrCast(terminal));
        if (c.ghostty_render_state_update(cache.state, @ptrCast(terminal)) != c.GHOSTTY_SUCCESS) return error.SnapshotFailed;
    }
    const palette = &cache.palette.?;

    var iterator = cache.iterator;
    if (c.ghostty_render_state_get(cache.state, c.GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, @ptrCast(&iterator)) != c.GHOSTTY_SUCCESS) return error.SnapshotFailed;

    var uri_buf: [max_hyperlink_bytes]u8 = undefined;
    var changed = false;
    var y: u16 = 0;
    while (c.ghostty_render_state_row_iterator_next_dirty(iterator, &y)) {
        if (y >= rows) continue;
        var row_cells = cache.cells;
        if (c.ghostty_render_state_row_get(iterator, c.GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, @ptrCast(&row_cells)) != c.GHOSTTY_SUCCESS) continue;

        var row_sel = std.mem.zeroes(c.GhosttyRenderStateRowSelection);
        row_sel.size = @sizeOf(c.GhosttyRenderStateRowSelection);
        const has_row_sel = c.ghostty_render_state_row_get(iterator, c.GHOSTTY_RENDER_STATE_ROW_DATA_SELECTION, &row_sel) == c.GHOSTTY_SUCCESS;

        changed = true;
        pane_frame.clearRow(y);
        if (damage) |dirty| dirty.mark(destination_y + y);

        var x: u16 = 0;
        while (x < columns and c.ghostty_render_state_row_cells_next(row_cells)) : (x += 1) {
            var raw: c.GhosttyCell = 0;
            _ = c.ghostty_render_state_row_cells_get(row_cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw);

            var wide: c.GhosttyCellWide = c.GHOSTTY_CELL_WIDE_NARROW;
            var content_tag: c.GhosttyCellContentTag = c.GHOSTTY_CELL_CONTENT_CODEPOINT;
            var has_text: bool = false;
            var has_styling: bool = false;
            _ = c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_WIDE, &wide);
            _ = c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_CONTENT_TAG, &content_tag);
            _ = c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_HAS_TEXT, &has_text);
            _ = c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_HAS_STYLING, &has_styling);

            const selected = has_row_sel and x >= row_sel.start_x and x <= row_sel.end_x;
            const kind: frame.CellKind = if (wide == c.GHOSTTY_CELL_WIDE_SPACER_TAIL) .wide_tail else .text;

            // Default blank cells are already cleared by `clearRow(y)`.
            if (!has_text and !has_styling and content_tag == c.GHOSTTY_CELL_CONTENT_CODEPOINT and kind == .text and !selected and defaults.bg == .default) {
                continue;
            }

            var cell_style: frame.Style = .{};
            if (has_styling) {
                var style = std.mem.zeroes(c.GhosttyStyle);
                _ = c.ghostty_render_state_row_cells_get(row_cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style);
                cell_style = styleFromGhostty(style, selected);
            } else if (selected) {
                cell_style.inverse = true;
            }

            if (content_tag == c.GHOSTTY_CELL_CONTENT_BG_COLOR_PALETTE) {
                var index: c.GhosttyColorPaletteIndex = 0;
                _ = c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_COLOR_PALETTE, &index);
                cell_style.background = paletteColor(index);
            } else if (content_tag == c.GHOSTTY_CELL_CONTENT_BG_COLOR_RGB) {
                var rgb = std.mem.zeroes(c.GhosttyColorRgb);
                _ = c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_COLOR_RGB, &rgb);
                cell_style.background = .{ .rgb = .{ .r = rgb.r, .g = rgb.g, .b = rgb.b } };
            }

            cell_style.foreground = palette.resolve(cell_style.foreground, defaults.fg);
            cell_style.background = palette.resolve(cell_style.background, defaults.bg);
            cell_style.underline_color = palette.resolve(cell_style.underline_color, .default);
            if (!has_text) {
                if (kind == .wide_tail) {
                    try pane_frame.set(x, y, "", .wide_tail, cell_style);
                } else {
                    pane_frame.setBlank(x, y, cell_style);
                }
                continue;
            }

            const uri = if (kind == .text) try cellHyperlink(@ptrCast(terminal), raw, x, y, &uri_buf) else "";
            var stack_buf: [64]u8 = undefined;
            var grapheme: c.GhosttyBuffer = .{ .ptr = &stack_buf, .cap = stack_buf.len, .len = 0 };
            const result = c.ghostty_render_state_row_cells_get(row_cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &grapheme);
            if (result == c.GHOSTTY_SUCCESS) {
                try pane_frame.setWithHyperlink(x, y, stack_buf[0..grapheme.len], kind, cell_style, uri);
            } else if (result == c.GHOSTTY_OUT_OF_SPACE) {
                const heap_buf = try allocator.alloc(u8, grapheme.len);
                defer allocator.free(heap_buf);
                var large: c.GhosttyBuffer = .{ .ptr = heap_buf.ptr, .cap = heap_buf.len, .len = 0 };
                if (c.ghostty_render_state_row_cells_get(row_cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &large) != c.GHOSTTY_SUCCESS) {
                    return error.SnapshotFailed;
                }
                try pane_frame.setWithHyperlink(x, y, heap_buf[0..large.len], kind, cell_style, uri);
            } else {
                return error.SnapshotFailed;
            }
        }
    }

    _ = c.ghostty_render_state_clean(cache.state);
    cache.defaults = defaults;
    return changed;
}

// Bound the bytes a pane can add per link. An oversized or non-printable
// target stays visible as plain text; never truncate or rewrite the target.
const max_hyperlink_bytes = 2048;

fn cellHyperlink(terminal: c.GhosttyTerminal, raw: c.GhosttyCell, x: u16, y: u16, buf: []u8) ![]const u8 {
    var linked: bool = false;
    if (c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_HAS_HYPERLINK, &linked) != c.GHOSTTY_SUCCESS) return error.SnapshotFailed;
    if (!linked) return "";

    var point = std.mem.zeroes(c.GhosttyPoint);
    point.tag = c.GHOSTTY_POINT_TAG_VIEWPORT;
    point.value.coordinate = .{ .x = x, .y = y };
    var ref: c.GhosttyGridRef = undefined;
    if (c.ghostty_terminal_grid_ref(terminal, point, &ref) != c.GHOSTTY_SUCCESS) return error.SnapshotFailed;
    var len: usize = 0;
    switch (c.ghostty_grid_ref_hyperlink_uri(&ref, buf.ptr, buf.len, &len)) {
        c.GHOSTTY_SUCCESS => return if (safeHyperlink(buf[0..len])) buf[0..len] else "",
        c.GHOSTTY_OUT_OF_SPACE => return "",
        else => return error.SnapshotFailed,
    }
}

fn safeHyperlink(uri: []const u8) bool {
    // Treat the URI as data, not as a raw terminal sequence. Reject C0, DEL,
    // and C1 (including ST) while allowing printable UTF-8 and URI delimiters.
    const view = std.unicode.Utf8View.init(uri) catch return false;
    var iter = view.iterator();
    while (iter.nextCodepoint()) |cp| {
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return false;
    }
    return true;
}

fn styleFromGhostty(style: c.GhosttyStyle, selected: bool) frame.Style {
    const flags = style.flags;
    const inverse = (flags & c.GHOSTTY_STYLE_FLAG_INVERSE) != 0;
    const underline_bits: c_int = @intCast((flags & c.GHOSTTY_STYLE_UNDERLINE_MASK) >> c.GHOSTTY_STYLE_UNDERLINE_SHIFT);
    return .{
        .foreground = colorFromStyle(style.fg_color),
        .background = colorFromStyle(style.bg_color),
        .underline_color = colorFromStyle(style.underline_color),
        .bold = (flags & c.GHOSTTY_STYLE_FLAG_BOLD) != 0,
        .dim = (flags & c.GHOSTTY_STYLE_FLAG_FAINT) != 0,
        .italic = (flags & c.GHOSTTY_STYLE_FLAG_ITALIC) != 0,
        .underline = switch (underline_bits) {
            c.GHOSTTY_SGR_UNDERLINE_SINGLE => .single,
            c.GHOSTTY_SGR_UNDERLINE_DOUBLE => .double,
            c.GHOSTTY_SGR_UNDERLINE_CURLY => .curly,
            c.GHOSTTY_SGR_UNDERLINE_DOTTED => .dotted,
            c.GHOSTTY_SGR_UNDERLINE_DASHED => .dashed,
            else => .none,
        },
        .inverse = inverse != selected,
        .invisible = (flags & c.GHOSTTY_STYLE_FLAG_INVISIBLE) != 0,
        .strikethrough = (flags & c.GHOSTTY_STYLE_FLAG_STRIKETHROUGH) != 0,
    };
}

fn colorFromStyle(value: c.GhosttyStyleColor) frame.Color {
    return switch (value.tag) {
        c.GHOSTTY_STYLE_COLOR_PALETTE => paletteColor(value.value.palette),
        c.GHOSTTY_STYLE_COLOR_RGB => .{ .rgb = .{ .r = value.value.rgb.r, .g = value.value.rgb.g, .b = value.value.rgb.b } },
        else => .default,
    };
}

fn paletteColor(index: u8) frame.Color {
    if (index < 16) return .{ .ansi = @intCast(index) };
    return .{ .indexed = index };
}

test "OSC 8 URI validation rejects terminal controls without rejecting UTF-8" {
    try std.testing.expect(safeHyperlink("https://example.com/界?x=a;b"));
    try std.testing.expect(!safeHyperlink("https://example.com/\x1b\\"));
    try std.testing.expect(!safeHyperlink("https://example.com/\x07"));
    try std.testing.expect(!safeHyperlink("https://example.com/\u{009c}"));
    try std.testing.expect(!safeHyperlink("https://example.com/\xff"));
}

test "snapshot preserves styled underline variants and underline color" {
    var terminal: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &terminal, 16, 2));
    defer c.ghostty_terminal_free(terminal);
    var cache = try RenderCache.init();
    defer cache.deinit();

    const vt = "\x1b[4:3;58:5:14mA\x1b[4:2;58:2:1:2:3mB\x1b[0m";
    c.ghostty_terminal_vt_write(terminal, vt.ptr, vt.len);

    var pane_frame = try frame.Frame.init(std.testing.allocator, 16, 2);
    defer pane_frame.deinit();

    try std.testing.expect(try captureDirtyInto(@ptrCast(terminal), &cache, &pane_frame, null, 0));
    try std.testing.expectEqual(frame.Underline.curly, pane_frame.cell(0, 0).style.underline);
    try std.testing.expectEqual(frame.Color{ .ansi = 14 }, pane_frame.cell(0, 0).style.underline_color);
    try std.testing.expectEqual(frame.Underline.double, pane_frame.cell(1, 0).style.underline);
    try std.testing.expectEqual(frame.Color{ .rgb = .{ .r = 1, .g = 2, .b = 3 } }, pane_frame.cell(1, 0).style.underline_color);
    // Clean second pass returns false with no work.
    try std.testing.expect(!try captureDirtyInto(@ptrCast(terminal), &cache, &pane_frame, null, 0));
}

test "pane-local OSC colors repaint existing and blank cells without flattening the rest of the palette" {
    var terminal: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &terminal, 8, 2));
    defer c.ghostty_terminal_free(terminal);
    var cache = try RenderCache.init();
    defer cache.deinit();
    var output = try frame.Frame.init(std.testing.allocator, 8, 2);
    defer output.deinit();
    var damage = try frame.Damage.init(std.testing.allocator, 2);
    defer damage.deinit();

    const content = "A\x1b[31mB\x1b[32mC\x1b[0m";
    c.ghostty_terminal_vt_write(terminal, content.ptr, content.len);
    _ = try captureDirtyInto(@ptrCast(terminal), &cache, &output, &damage, 0);
    damage.clear();
    const colors = "\x1b]10;#112233\x07\x1b]11;#445566\x07";
    c.ghostty_terminal_vt_write(terminal, colors.ptr, colors.len);
    try std.testing.expect(try captureDirtyInto(@ptrCast(terminal), &cache, &output, &damage, 0));
    try std.testing.expect(damage.rows[1] != 0);
    try std.testing.expectEqual(frame.Color{ .rgb = .{ .r = 0x11, .g = 0x22, .b = 0x33 } }, output.cell(0, 0).style.foreground);
    try std.testing.expectEqual(frame.Color{ .rgb = .{ .r = 0x44, .g = 0x55, .b = 0x66 } }, output.cell(7, 1).style.background);
    const palette = "\x1b]4;1;#778899\x07";
    c.ghostty_terminal_vt_write(terminal, palette.ptr, palette.len);
    try std.testing.expect(try captureDirtyInto(@ptrCast(terminal), &cache, &output, null, 0));
    try std.testing.expectEqual(frame.Color{ .rgb = .{ .r = 0x77, .g = 0x88, .b = 0x99 } }, output.cell(1, 0).style.foreground);
    try std.testing.expectEqual(frame.Color{ .ansi = 2 }, output.cell(2, 0).style.foreground);
    const reset = "\x1b]110\x07\x1b]111\x07\x1b]104;1\x07";
    c.ghostty_terminal_vt_write(terminal, reset.ptr, reset.len);
    try std.testing.expect(try captureDirtyInto(@ptrCast(terminal), &cache, &output, null, 0));
    try std.testing.expect(output.cell(7, 1).style.background == .default);
    try std.testing.expect(output.cell(0, 0).style.foreground == .default);
    try std.testing.expectEqual(frame.Color{ .ansi = 1 }, output.cell(1, 0).style.foreground);
}

test "explicit OSC 4 color equal to the baseline stays distinct from inheritance" {
    var terminal: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &terminal, 8, 2));
    defer c.ghostty_terminal_free(terminal);
    var cache = try RenderCache.init();
    defer cache.deinit();
    var output = try frame.Frame.init(std.testing.allocator, 8, 2);
    defer output.deinit();

    const baseline = try LocalPalette.read(terminal, c.GHOSTTY_TERMINAL_DATA_COLOR_PALETTE_DEFAULT);
    const red = baseline[1];
    const text = "\x1b[31mA\x1b[32mB";
    c.ghostty_terminal_vt_write(terminal, text.ptr, text.len);
    try std.testing.expect(try captureDirtyInto(@ptrCast(terminal), &cache, &output, null, 0));
    try std.testing.expectEqual(frame.Color{ .ansi = 1 }, output.cell(0, 0).style.foreground);

    var buffer: [64]u8 = undefined;
    const set = try std.fmt.bufPrint(&buffer, "\x1b]4;1;#{x:0>2}{x:0>2}{x:0>2}\x07", .{ red.r, red.g, red.b });
    c.ghostty_terminal_vt_write(terminal, set.ptr, set.len);
    try std.testing.expect(try captureDirtyInto(@ptrCast(terminal), &cache, &output, null, 0));
    try std.testing.expectEqual(rgbColor(red), output.cell(0, 0).style.foreground);
    try std.testing.expectEqual(frame.Color{ .ansi = 2 }, output.cell(1, 0).style.foreground);
    try std.testing.expectEqualDeep(baseline, try LocalPalette.read(terminal, c.GHOSTTY_TERMINAL_DATA_COLOR_PALETTE_DEFAULT));
    try std.testing.expectEqualDeep(baseline, try LocalPalette.read(terminal, c.GHOSTTY_TERMINAL_DATA_COLOR_PALETTE));
    try std.testing.expect(!try captureDirtyInto(@ptrCast(terminal), &cache, &output, null, 0));

    const reset = "\x1b]104;1\x07";
    c.ghostty_terminal_vt_write(terminal, reset.ptr, reset.len);
    try std.testing.expect(try captureDirtyInto(@ptrCast(terminal), &cache, &output, null, 0));
    try std.testing.expectEqual(frame.Color{ .ansi = 1 }, output.cell(0, 0).style.foreground);
}

test "render cache exposes viewport cursor shape, blinking, and scroll visibility" {
    var terminal: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &terminal, 16, 3));
    defer c.ghostty_terminal_free(terminal);
    var cache = try RenderCache.init();
    defer cache.deinit();

    const vt = "\x1b[5 q\x1b]8;;https://example.com/first\x1b\\line1\x1b]8;;\x1b\\\r\nline2\r\nline3\r\nline4\r\nline5";
    c.ghostty_terminal_vt_write(terminal, vt.ptr, vt.len);

    var pane_frame = try frame.Frame.init(std.testing.allocator, 16, 3);
    defer pane_frame.deinit();
    _ = try captureDirtyInto(@ptrCast(terminal), &cache, &pane_frame, null, 0);

    const active = cache.cursor(@ptrCast(terminal)).?;
    try std.testing.expect(active.visible);
    try std.testing.expect(active.blinking);
    try std.testing.expectEqual(CursorShape.bar, active.shape);
    try std.testing.expectEqualStrings("", pane_frame.hyperlink(pane_frame.cell(0, 0).*, 0));

    // Scrolling up moves the active cursor out of the viewport and brings
    // the first line's link back into view.
    var top = std.mem.zeroes(c.GhosttyTerminalScrollViewport);
    top.tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_TOP;
    _ = c.ghostty_terminal_scroll_viewport(terminal, top);
    _ = try captureDirtyInto(@ptrCast(terminal), &cache, &pane_frame, null, 0);
    const scrolled = cache.cursor(@ptrCast(terminal)).?;
    try std.testing.expect(!scrolled.visible);
    try std.testing.expectEqualStrings("https://example.com/first", pane_frame.hyperlink(pane_frame.cell(0, 0).*, 0));
}
