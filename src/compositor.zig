const std = @import("std");
const frame = @import("frame.zig");
const layout = @import("layout.zig");
const pane_label = @import("pane_label.zig");
const Activity = @import("pane.zig").Activity;
const text_fmt = @import("text_format.zig");
const snapshot_time = @import("snapshot_time.zig");
const window_mod = @import("window.zig");
const labelAt = @import("modal_text.zig").draw;
const graphics = @import("graphics.zig");
const Size = @import("geometry.zig").Size;

/// Incrementally compose the active window. `damage` initially contains rows
/// occupied by the previous overlay; terminal extraction adds pane rows. Base
/// content is restored for exactly those rows before the current overlay is
/// applied and recorded in `overlay_damage` for the next transaction.
pub fn compose(window: *window_mod.Window, separators: []const layout.Separator, separator_color: u8, modal_theme: ModalTheme, sidebar: ?SidebarView, overlay: ?Overlay, desired: *frame.Frame, damage: *frame.Damage, overlay_damage: *frame.Damage, full: bool, now_ms: u64) !void {
    var time_buffer: [32]u8 = undefined;
    const footer = if (sidebar) |view| view.snapshotFooter(&time_buffer) else null;
    if (full) damage.markAll() else if (sidebar) |view| view.markActivityDamage(desired, damage, footer != null);

    var iterator = window.panes.iterator();
    while (iterator.next()) |entry| {
        const pane = entry.value_ptr;
        if (!pane.open) continue;
        const rect = window.visibleRect(entry.key_ptr.*, pane.rect) orelse continue;
        const handle = if (pane.handle) |*handle| handle else continue;
        // Keep the last coherent cache until the hold clears or expires,
        // even if it is still sized for the previous pane rectangle.
        if (pane.renderDeferred(now_ms)) continue;
        const pane_frame = try pane.ensureRenderFrame(rect.width, rect.height);
        _ = try handle.captureFrame(pane_frame, damage, rect.y);
    }

    // Restore damaged rows from pane-local caches. This also removes any old
    // overlay before the current overlay is painted below.
    for (damage.rows, 0..) |dirty, y| {
        if (dirty == 0) continue;
        desired.clearRow(y);
        var panes = window.panes.iterator();
        while (panes.next()) |entry| {
            const pane = entry.value_ptr;
            if (!pane.open) continue;
            const rect = window.visibleRect(entry.key_ptr.*, pane.rect) orelse continue;
            if (y < rect.y or y >= rect.bottom()) continue;
            const pane_frame = &(pane.render_frame orelse continue);
            const row = y - rect.y;
            if (row >= pane_frame.height) continue;
            var width = @min(rect.width, pane_frame.width);
            // A shrinking pane can clip the tail of a wide glyph. Leave its
            // lead blank too, so the glyph cannot spill into the next pane.
            if (width != 0 and width < pane_frame.width and pane_frame.cell(width, row).kind == .wide_tail) width -= 1;
            const destination = frame.Rect{ .x = rect.x, .y = rect.y, .width = rect.width, .height = rect.height };
            try desired.blitRow(destination, pane_frame, .{ .x = 0, .y = 0, .width = width, .height = pane_frame.height }, row);
        }
    }

    const separator_style = frame.Style{ .foreground = .{ .indexed = separator_color } };
    for (if (window.zoomed) &.{} else separators) |separator| {
        const glyph = if (separator.direction == .vertical) "─" else "│";
        for (separator.rect.y..separator.rect.bottom()) |y| {
            if (damage.rows[y] == 0) continue;
            for (separator.rect.x..separator.rect.right()) |x| try desired.set(x, y, glyph, .text, separator_style);
        }
    }

    if (sidebar) |view| try drawWindowList(desired, view, modal_theme, separator_style, damage, footer);

    if (overlay) |value| {
        value.markDamage(desired, overlay_damage);
        damage.merge(overlay_damage);
        try value.compose(desired, modal_theme);
    }
}

/// Apply the same overlay ownership rows as the cell compositor. The first
/// implementation hides a whole intersecting image instead of punching holes.
pub fn composeImages(window: *window_mod.Window, geometry: Size, overlay: *const frame.Damage, previous: []const ?graphics.Placement, now_ms: u64) !graphics.Scene {
    var scene: graphics.Scene = .{};
    if (geometry.cell_width == 0 or geometry.cell_height == 0) return scene;
    // Reserve space for held placements first: the attachment owns the only
    // coherent pixels and we cannot recover them once the slot is erased.
    for ([_]bool{ true, false }) |held| {
        var panes = window.panes.iterator();
        while (panes.next()) |entry| {
            const pane = entry.value_ptr;
            if (!pane.open or pane.renderDeferred(now_ms) != held) continue;
            const rect = window.visibleRect(entry.key_ptr.*, pane.rect) orelse continue;
            const handle = &(pane.handle orelse continue);
            if (held) {
                for (previous) |old| if (old) |p| {
                    if (std.meta.eql(p.pane, handle.live_ref) and std.meta.eql(p.pane_rect, rect) and !p.overlapsOverlay(geometry, overlay)) scene.add(p, null);
                };
            } else {
                const cache = handle.renderCache();
                try graphics.collect(&scene, handle.terminal(), cache.state, cache.images, handle.live_ref, rect, geometry, overlay);
            }
        }
    }
    return scene;
}

const rename_label = "rename-window: ";

fn composeRename(name: []const u8, desired: *frame.Frame) !void {
    if (desired.width == 0 or desired.height == 0) return;
    const y = desired.height - 1;
    const prompt_style = frame.Style{ .inverse = true };
    for (0..desired.width) |x| desired.setBlank(x, y, prompt_style);
    var x: usize = 0;
    for (rename_label) |byte| {
        if (x >= desired.width) break;
        try desired.set(x, y, &.{byte}, .text, prompt_style);
        x += 1;
    }
    for (name) |byte| {
        if (x >= desired.width) break;
        try desired.set(x, y, &.{byte}, .text, prompt_style);
        x += 1;
    }
}

pub const ModalTheme = struct {
    foreground: frame.Color = .default,
    background: frame.Color = .default,
    border: frame.Color = .default,
    accent: frame.Color = .default,
};

const selection_chevron = "›";

const ActivityMark = struct {
    glyph: []const u8 = "",
    color: frame.Color = .default,

    fn fromActivity(activity: Activity) ActivityMark {
        return switch (activity) {
            .none => .{},
            .working => .{ .glyph = "~", .color = .{ .indexed = 4 } }, // Blue
            .done => .{ .glyph = "+", .color = .{ .indexed = 6 } }, // Cyan
            .failed => .{ .glyph = "x", .color = .{ .indexed = 1 } }, // Red
            .blocked => .{ .glyph = "!", .color = .{ .indexed = 3 } }, // Yellow
        };
    }

    fn draw(self: ActivityMark, target: *frame.Frame, x: usize, y: usize, row_style: frame.Style) !void {
        var style = row_style;
        if (self.glyph.len != 0) style.foreground = self.color;
        try textAt(target, x, y, self.glyph, style);
    }
};

pub const SidebarItem = struct { values: text_fmt.Values, selected: bool, activity: Activity = .none };
pub const SidebarView = struct {
    rect: layout.Rect,
    items: []const SidebarItem,
    format: *const text_fmt.Format = &text_fmt.default_sidebar,
    last_snapshotted_at: i64 = 0,

    const footer_label = "Saved ";

    fn snapshotFooter(self: SidebarView, buffer: []u8) ?[]const u8 {
        // A one-row sidebar must still show the active window.
        if (self.rect.height < 2 or self.last_snapshotted_at <= 0) return null;
        const stamp = snapshot_time.format(self.last_snapshotted_at, buffer);
        const split = std.mem.indexOfScalar(u8, stamp, 'T') orelse return null;
        const available = self.rect.width - 2; // left margin and divider
        if (footer_label.len + stamp.len <= available) {
            buffer[split] = ' ';
            return stamp;
        }
        const time = stamp[split + 1 ..];
        return if (footer_label.len + time.len <= available) time else null;
    }

    fn listBottom(self: SidebarView, has_footer: bool) usize {
        return self.rect.bottom() - @intFromBool(has_footer);
    }

    fn firstVisible(self: SidebarView, has_footer: bool) usize {
        const list_height = self.listBottom(has_footer) - self.rect.y;
        for (self.items, 0..) |item, index| {
            if (item.selected) return index + 1 -| list_height;
        }
        return 0;
    }

    fn padding(self: SidebarView) usize {
        // Keep at least one label cell even at the minimum configured width.
        return @intFromBool(self.rect.width >= 7);
    }

    fn activityColumn(self: SidebarView) usize {
        return self.rect.right() - 2 - self.padding();
    }

    fn markActivityDamage(self: SidebarView, target: *const frame.Frame, damage: *frame.Damage, has_footer: bool) void {
        const x = self.activityColumn();
        // OSC reports need not damage any terminal cells. Compare against the
        // existing projection rather than retaining another activity cache.
        for (self.items[self.firstVisible(has_footer)..], self.rect.y..) |item, y| {
            if (y == self.listBottom(has_footer)) break;
            if (damage.rows[y] == 0 and !std.mem.eql(u8, ActivityMark.fromActivity(item.activity).glyph, target.grapheme(target.cell(x, y).*, y))) damage.mark(y);
        }
    }
};

fn drawWindowList(target: *frame.Frame, view: SidebarView, theme: ModalTheme, separator_style: frame.Style, damage: *const frame.Damage, footer: ?[]const u8) !void {
    const rect = view.rect;
    const start = view.firstVisible(footer != null);
    const edge = rect.right() - 1;
    const activity_x = view.activityColumn();
    const style = frame.Style{ .foreground = theme.foreground, .background = theme.background };
    const selection = frame.Style{ .foreground = theme.accent, .background = theme.background, .bold = true };
    for (rect.y..rect.bottom(), 0..) |y, row| {
        if (damage.rows[y] == 0) continue;
        const index = start + row;
        const item = if (index < view.items.len) view.items[index] else null;
        try target.set(edge, y, "│", .text, separator_style);
        for (rect.x..edge) |x| target.setBlank(x, y, style);
        if (y >= view.listBottom(footer != null)) {
            var dim = style;
            dim.dim = true;
            try labelAt(target, rect.x + 1, y, edge, SidebarView.footer_label, dim);
            try labelAt(target, rect.x + 1 + SidebarView.footer_label.len, y, edge, footer.?, dim);
        } else if (item) |entry| {
            if (entry.selected) try textAt(target, rect.x, y, selection_chevron, selection);
            try ActivityMark.fromActivity(entry.activity).draw(target, activity_x, y, style);
            // A window name is longer than any numeric field can be.
            // Expand before clipping so even Unicode spanning substitutions
            // is measured in grapheme clusters by the normal label renderer.
            var text: [text_fmt.Format.maxExpandedBytes(window_mod.NameMax)]u8 = undefined;
            try labelAt(target, rect.x + 1 + view.padding(), y, activity_x - view.padding(), try view.format.expand(entry.values, &text), style);
        }
    }
}

pub const PickerItem = struct {
    id: ?u16 = null,
    name: []const u8,
    selected: bool,
    activity: Activity = .none,
    parent_name: ?[]const u8 = null,
};
pub const ModalSize = struct { width: usize, height: ?usize = null };
pub const PickerView = struct {
    size: ModalSize,
    query: ?[]const u8 = null,
    title: []const u8 = "",
    status: ?[]const u8 = null,
    empty: []const u8 = "No matching windows",
    items: []const PickerItem,
    bindings: []const BindingHint = &.{},
    /// Null for pickers without a preview column; empty if no map is available.
    preview: ?[]const PaneLabel = null,
};
pub const PaneLabel = pane_label.Label;
pub const PaneLabelView = struct {
    items: []const PaneLabel,
    position: pane_label.Position = pane_label.default_position,
    map: ?pane_label.Map = null,
    height: ?usize = null,
};
/// Tolerated event-loop failures worth showing the user. Null when none have
/// occurred so the modal stays uncluttered in the common case.
pub const DiagnosticsView = struct {
    handshake_failures: u32,
    handshake_error: ?anyerror,
    pane_input_failures: u32,
    pane_input_error: ?anyerror,
    spawn_failures: u32 = 0,
    spawn_error: ?anyerror = null,
};

/// A user-visible binding provided by the input configuration. The compositor
/// only renders this data; it deliberately does not know about config actions.
pub const BindingHint = struct {
    keys: []const u8,
    label: []const u8,
};

pub const SessionDetailsView = struct {
    size: ModalSize,
    prefix: []const u8 = "",
    active_window: u16,
    active_name: []const u8,
    window_count: usize,
    pane_count: usize,
    terminal_memory_bytes: u64 = 0,
    compressed_pages: u64 = 0,
    pane_title: []const u8 = "",
    program_status: ?[]const u8 = null,
    bindings: []const BindingHint = &.{},
    diagnostics: ?DiagnosticsView = null,
};

pub const CopyCursor = struct { x: u16, y: u16 };

pub const ScrollStatus = struct {
    offset: u64,
    maximum: u64,
    /// Pane-local logical copy cursor. It is painted by yam, so it remains
    /// visible while the application's physical cursor is hidden.
    cursor: ?CopyCursor = null,
    search_query: ?[]const u8 = null,
    search_editing: bool = false,
    search_matches: usize = 0,
    search_selected: ?usize = null,
    bindings: []const BindingHint = &.{},
};

/// Every mux overlay supplies the same small contract: identify the rows it
/// owns for restoration, paint itself after base panes, and state whether it
/// owns physical-cursor policy. Variants retain their own layout/rendering;
/// this intentionally is not a generic widget or panel hierarchy.
pub const Overlay = union(enum) {
    rename: []const u8,
    scroll: ScrollStatus,
    picker: PickerView,
    session_details: SessionDetailsView,
    notice: []const u8,
    pane_labels: PaneLabelView,

    pub fn markDamage(self: Overlay, desired: *const frame.Frame, damage: *frame.Damage) void {
        switch (self) {
            .rename => if (desired.height != 0) damage.mark(desired.height - 1),
            .scroll => |status| {
                if (desired.height != 0) damage.mark(desired.height - 1);
                if (status.cursor) |cursor| if (cursor.y < desired.height) damage.mark(cursor.y);
            },
            .picker => |view| if (pickerRect(view, desired)) |rect| damage.markRange(rect.y, rect.height),
            .session_details => |view| if (sessionDetailsRect(view, desired)) |rect| damage.markRange(rect.y, rect.height),
            .notice => if (desired.height != 0) damage.mark(desired.height - 1),
            .pane_labels => |view| {
                if (view.map) |map| {
                    const rect = centeredModal(desired, map.panel_width, view.height orelse map.panelHeight());
                    damage.markRange(rect.y, rect.height);
                } else for (view.items) |label| {
                    if (pane_label.badgeRect(label.rect, view.position)) |rect| damage.markRange(rect.y, rect.height);
                }
            },
        }
    }

    pub fn compose(self: Overlay, desired: *frame.Frame, modal_theme: ModalTheme) !void {
        switch (self) {
            .rename => |name| try composeRename(name, desired),
            .scroll => |status| try composeScroll(status, desired),
            .picker => |view| try composePicker(view, desired, modal_theme),
            .session_details => |view| try composeSessionDetails(view, desired, modal_theme),
            .notice => |text| try composeNotice(text, desired),
            .pane_labels => |view| try composePaneLabels(view, desired, modal_theme),
        }
    }

    pub fn hidesCursor(self: Overlay) bool {
        return switch (self) {
            .scroll, .pane_labels, .notice => true,
            .rename => false,
            .picker, .session_details => true,
        };
    }
};

fn composeNotice(text: []const u8, desired: *frame.Frame) !void {
    if (desired.width == 0 or desired.height == 0) return;
    const y = desired.height - 1;
    const style = frame.Style{ .inverse = true };
    for (0..desired.width) |x| desired.setBlank(x, y, style);
    for (text, 0..) |byte, x| {
        if (x >= desired.width) break;
        try desired.set(x, y, &.{byte}, .text, style);
    }
}

pub fn composeScroll(status: ScrollStatus, desired: *frame.Frame) !void {
    if (desired.width == 0 or desired.height == 0) return;
    if (status.cursor) |cursor| {
        if (cursor.x < desired.width and cursor.y < desired.height) {
            const cell = desired.cells[cursor.y * desired.width + cursor.x];
            var style = cell.style;
            style.inverse = !style.inverse;
            desired.cells[cursor.y * desired.width + cursor.x].style = style;
            if (cell.kind == .wide_tail and cursor.x > 0) {
                const leading = &desired.cells[cursor.y * desired.width + cursor.x - 1];
                leading.style.inverse = !leading.style.inverse;
            }
        }
    }
    var buffer: [256]u8 = undefined;
    const query = status.search_query orelse "";
    const text = if (status.search_editing)
        try std.fmt.bufPrint(&buffer, "/{s}  {d} matches  Enter finish  Esc close", .{ query, status.search_matches })
    else if (query.len == 0)
        try std.fmt.bufPrint(&buffer, "copy  {d}/{d}  / search", .{ status.offset, status.maximum })
    else if (status.search_selected) |idx|
        try std.fmt.bufPrint(&buffer, "copy  {d}/{d}  /{s} ({d}/{d})  n/N match", .{ status.offset, status.maximum, query, idx + 1, status.search_matches })
    else
        try std.fmt.bufPrint(&buffer, "copy  {d}/{d}  /{s} ({d})  n/N match", .{ status.offset, status.maximum, query, status.search_matches });
    const y = desired.height - 1;
    const prompt_style = frame.Style{ .inverse = true };
    for (0..desired.width) |x| desired.setBlank(x, y, prompt_style);
    for (text, 0..) |byte, x| {
        if (x >= desired.width) break;
        try desired.set(x, y, &.{byte}, .text, prompt_style);
    }
    if (!status.search_editing) try hintRow(desired, text.len + 2, y, desired.width, status.bindings, prompt_style);
}

fn hintRow(desired: *frame.Frame, start: usize, y: usize, end: usize, bindings: []const BindingHint, style: frame.Style) !void {
    var key_style = style;
    key_style.bold = true;
    var x = start;
    for (bindings) |hint| {
        if (x + hint.keys.len + 1 + hint.label.len > end) break;
        try labelAt(desired, x, y, end, hint.keys, key_style);
        x += hint.keys.len + 1;
        try labelAt(desired, x, y, end, hint.label, style);
        x += hint.label.len + 2;
    }
}

fn composePaneLabels(view: PaneLabelView, desired: *frame.Frame, theme: ModalTheme) !void {
    if (view.map) |map| return composePaneMap(view, map, desired, theme);
    const surface = frame.Style{ .foreground = theme.foreground, .background = theme.background, .inverse = true };
    for (view.items) |label| {
        const rect = pane_label.badgeRect(label.rect, view.position) orelse continue;
        for (rect.y..rect.y + rect.height) |y| for (rect.x..rect.x + rect.width) |x| desired.setBlank(x, y, surface);
        var key_style = surface;
        key_style.bold = label.focused;
        try desired.set(rect.x + rect.width / 2, rect.y + rect.height / 2, &.{label.key}, .text, key_style);
    }
}

fn composePaneMap(view: PaneLabelView, map: pane_label.Map, desired: *frame.Frame, theme: ModalTheme) !void {
    const rect = centeredModal(desired, map.panel_width, view.height orelse map.panelHeight());
    try panel(rect, null, desired, theme);
    try drawPaneMap(view.items, map, rect, desired, theme);
}

fn drawPaneMap(items: []const PaneLabel, map: pane_label.Map, rect: frame.Rect, desired: *frame.Frame, theme: ModalTheme) !void {
    const normal: frame.Style = .{ .foreground = theme.foreground, .background = theme.background };
    const accent: frame.Style = .{ .foreground = theme.accent, .background = theme.background, .bold = true };
    const wall: frame.Style = .{ .foreground = theme.border, .background = theme.background };
    const origin_x = rect.x + (rect.width - map.columns.span - 1) / 2;
    const origin_y = rect.y + (rect.height - map.rows.span - 1) / 2;

    // Combine directions contributed by every room before choosing glyphs,
    // so the same shared wall can end in a corner, tee, or crossing.
    const north = 1;
    const east = 2;
    const south = 4;
    const west = 8;
    const glyphs = [16][]const u8{ "", "│", "─", "└", "│", "│", "┌", "├", "─", "┘", "─", "┴", "┐", "┤", "┬", "┼" };
    var wires = std.mem.zeroes([pane_label.Map.max_height][pane_label.Map.max_width]u4);
    for (items) |item| {
        const room = map.room(item.rect);
        const right = room.x + room.width - 1;
        const bottom = room.y + room.height - 1;
        for (room.x..right) |x| {
            wires[room.y][x] |= east;
            wires[room.y][x + 1] |= west;
            wires[bottom][x] |= east;
            wires[bottom][x + 1] |= west;
        }
        for (room.y..bottom) |y| {
            wires[y][room.x] |= south;
            wires[y + 1][room.x] |= north;
            wires[y][right] |= south;
            wires[y + 1][right] |= north;
        }
        const x = origin_x + room.x + room.width / 2;
        const y = origin_y + room.y + room.height / 2;
        if (item.focused) {
            try labelAt(desired, x - 1, y, x + 2, &.{ '[', item.key, ']' }, accent);
        } else {
            try textAt(desired, x, y, &.{item.key}, normal);
        }
    }
    for (wires[0 .. map.rows.span + 1], 0..) |row, y| {
        for (row[0 .. map.columns.span + 1], 0..) |mask, x| {
            if (mask != 0) try textAt(desired, origin_x + x, origin_y + y, glyphs[mask], wall);
        }
    }
}

pub fn modalWidth(preferred: usize, columns: usize) usize {
    return @min(preferred, columns -| 2);
}

fn centeredModal(desired: *const frame.Frame, width: usize, height: usize) frame.Rect {
    return .{ .x = (desired.width - width) / 2, .y = (desired.height - height) / 2, .width = width, .height = height };
}

const picker_list_width = 18;
const picker_preview_offset = 2 + picker_list_width + 2;

fn pickerPreviewWidth(view: PickerView) ?usize {
    const width = view.size.width -| (picker_preview_offset + 2);
    return if (view.preview != null and width >= 18) width else null;
}

fn pickerRect(view: PickerView, desired: *const frame.Frame) ?frame.Rect {
    if (view.size.width < 10 or desired.height < 5) return null;
    const preview_rows: usize = if (pickerPreviewWidth(view) != null and view.items.len != 0) 9 else 0;
    const header_rows: usize = if (view.query != null or view.title.len != 0) 1 else 0;
    const height = view.size.height orelse @min(desired.height, @max(1, view.items.len, preview_rows) + 3 + header_rows);
    return centeredModal(desired, view.size.width, height);
}

fn sessionDetailsExtraRows(view: SessionDetailsView) usize {
    var rows: usize = 0;
    if (view.pane_title.len != 0) rows += 1;
    if (view.program_status != null) rows += 1;
    if (view.terminal_memory_bytes != 0) rows += 1;
    if (view.diagnostics != null) rows += 1;
    return if (rows == 0) 0 else rows + 1; // Separate the metadata from the bindings.
}

fn sessionDetailsRect(view: SessionDetailsView, desired: *const frame.Frame) ?frame.Rect {
    if (view.size.width < 18 or desired.height < 8) return null;
    if (view.size.height) |height| return centeredModal(desired, view.size.width, height);
    // Padding on both ends, title, window, counts, spacer, bindings heading.
    const rows = 7 + view.bindings.len + sessionDetailsExtraRows(view);
    return centeredModal(desired, view.size.width, @min(desired.height, rows));
}

fn panel(rect: frame.Rect, title: ?[]const u8, desired: *frame.Frame, theme: ModalTheme) !void {
    const surface: frame.Style = .{ .background = theme.background };
    for (rect.y..rect.y + rect.height) |y| for (rect.x..rect.x + rect.width) |x| desired.setBlank(x, y, surface);
    const corner: frame.Style = .{ .foreground = theme.border, .background = theme.background, .dim = true };
    const right = rect.x + rect.width - 1;
    const bottom = rect.y + rect.height - 1;
    try textAt(desired, rect.x, rect.y, "┌", corner);
    try textAt(desired, right, rect.y, "┐", corner);
    try textAt(desired, rect.x, bottom, "└", corner);
    try textAt(desired, right, bottom, "┘", corner);
    if (title) |text| try labelAt(desired, rect.x + 2, rect.y + 1, right - 1, text, .{ .foreground = theme.accent, .background = theme.background, .bold = true });
}

fn composeSessionDetails(view: SessionDetailsView, desired: *frame.Frame, theme: ModalTheme) !void {
    const rect = sessionDetailsRect(view, desired) orelse return;
    try panel(rect, "Session details", desired, theme);
    const text_style = frame.Style{ .foreground = theme.foreground, .background = theme.background };
    var active: [128]u8 = undefined;
    var counts: [128]u8 = undefined;
    var memory_buf: [128]u8 = undefined;
    var pane_title_buf: [128]u8 = undefined;
    var status_buf: [208]u8 = undefined;
    var diagnostics: [256]u8 = undefined;
    const active_line = try std.fmt.bufPrint(&active, "Window {d}  {s}", .{ view.active_window, view.active_name });
    const count_line = try std.fmt.bufPrint(&counts, "Windows: {d}    Panes in window: {d}", .{ view.window_count, view.pane_count });
    const pane_title_line: ?[]const u8 = if (view.pane_title.len != 0) try std.fmt.bufPrint(&pane_title_buf, "Pane: {s}", .{view.pane_title}) else null;
    const status_line: ?[]const u8 = if (view.program_status) |status| try std.fmt.bufPrint(&status_buf, "Status: {s}", .{status}) else null;
    const memory_line: ?[]const u8 = if (view.terminal_memory_bytes != 0)
        if (view.compressed_pages != 0)
            try std.fmt.bufPrint(&memory_buf, "Terminal memory: {d} KiB ({d} compressed pages)", .{ (view.terminal_memory_bytes + 1023) / 1024, view.compressed_pages })
        else
            try std.fmt.bufPrint(&memory_buf, "Terminal memory: {d} KiB", .{(view.terminal_memory_bytes + 1023) / 1024})
    else
        null;
    const diagnostics_line: ?[]const u8 = if (view.diagnostics) |value| try formatDiagnostics(value, &diagnostics) else null;
    const heading_style = frame.Style{ .foreground = theme.accent, .background = theme.background, .bold = true };
    const x = rect.x + 2;
    const end = rect.x + rect.width - 2;
    const bottom = rect.y + rect.height - 1;
    var y = rect.y + 2;
    const extra = sessionDetailsExtraRows(view);
    const paired = bottom - y < view.bindings.len + 2 + extra and end - x >= 52;
    const rows = if (paired) (view.bindings.len + 1) / 2 else view.bindings.len;
    const reserved = rows + 1 + extra;
    if (bottom - y > reserved) {
        try labelAt(desired, x, y, end, active_line, text_style);
        y += 1;
    }
    if (bottom - y > reserved) {
        try labelAt(desired, x, y, end, count_line, text_style);
        y += 1;
    }
    if (bottom - y > reserved) y += 1;
    var header: [48]u8 = undefined;
    const title = try std.fmt.bufPrint(&header, "Bindings   prefix: {s}", .{view.prefix});
    try labelAt(desired, x, y, end, title, heading_style);
    y += 1;
    var key_width: usize = 0;
    for (view.bindings) |binding| key_width = @max(key_width, binding.keys.len);
    const column_width = if (paired) (end - x) / 2 else end - x;
    key_width = @min(key_width, column_width / 2);
    for (view.bindings, 0..) |binding, i| {
        const row = y + i % rows;
        if (row >= bottom) break;
        const left = x + i / rows * column_width;
        try labelAt(desired, left, row, left + key_width, binding.keys, heading_style);
        try labelAt(desired, left + key_width + 2, row, left + column_width, binding.label, text_style);
    }
    y = @min(y + rows, bottom);
    if (extra != 0 and bottom - y > 1) y += 1;
    for ([_]?[]const u8{ memory_line, diagnostics_line, pane_title_line, status_line }) |maybe_line| {
        if (y == bottom) break;
        const line = maybe_line orelse continue;
        try labelAt(desired, x, y, end, line, text_style);
        y += 1;
    }
}

/// One compact line, e.g. `Failures: handshake 2 (error.HandshakeTimeout), pane input 1 (error.WouldBlock)`.
/// Categories with zero failures are omitted.
fn formatDiagnostics(view: DiagnosticsView, buffer: []u8) ![]const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    try writer.writeAll("Failures:");
    var first = true;
    const entries = [_]struct { label: []const u8, count: u32, err: ?anyerror }{
        .{ .label = "handshake", .count = view.handshake_failures, .err = view.handshake_error },
        .{ .label = "pane input", .count = view.pane_input_failures, .err = view.pane_input_error },
        .{ .label = "spawn", .count = view.spawn_failures, .err = view.spawn_error },
    };
    for (entries) |entry| {
        if (entry.count == 0) continue;
        try writer.writeAll(if (first) " " else ", ");
        first = false;
        try writer.print("{s} {d}", .{ entry.label, entry.count });
        if (entry.err) |err| try writer.print(" ({s})", .{@errorName(err)});
    }
    return writer.buffered();
}

fn composePicker(view: PickerView, desired: *frame.Frame, theme: ModalTheme) !void {
    const rect = pickerRect(view, desired) orelse return;
    try panel(rect, null, desired, theme);
    const x = rect.x + 2;
    const end = rect.x + rect.width - 2;
    const normal = frame.Style{ .foreground = theme.foreground, .background = theme.background };
    const accent = frame.Style{ .foreground = theme.accent, .background = theme.background, .bold = true };
    const query_y = rect.y + 1;
    const first_item_y = query_y + @intFromBool(view.query != null or view.title.len != 0);
    const hints_y = rect.y + rect.height - 2;
    if (view.query) |text| {
        try textAt(desired, x, query_y, ">", accent);
        const query = text[text.len -| (end - x - 3)..];
        try labelAt(desired, x + 2, query_y, end, query, normal);
        desired.setBlank(x + 2 + query.len, query_y, .{ .inverse = true, .foreground = theme.accent, .background = theme.background });
    } else if (view.title.len != 0) {
        try labelAt(desired, x, query_y, end, view.title, accent);
    }
    if (view.status) |status| {
        try labelAt(desired, x, hints_y, end, status, accent);
    } else {
        try hintRow(desired, x, hints_y, end, view.bindings, normal);
    }
    if (view.items.len == 0) return labelAt(desired, x, first_item_y, end, view.empty, normal);

    const visible = hints_y - first_item_y;
    const preview_width = pickerPreviewWidth(view);
    const list_end = if (preview_width != null) x + picker_list_width else end;
    if (preview_width) |width| {
        const labels = view.preview.?;
        // Map's height includes four rows of padding that the outer picker owns.
        if (pane_label.Map.init(labels, width, visible + 4)) |map| {
            try drawPaneMap(labels, map, .{ .x = rect.x + picker_preview_offset, .y = first_item_y, .width = width, .height = visible }, desired, theme);
        }
    }
    const selected = for (view.items, 0..) |item, i| {
        if (item.selected) break i;
    } else 0;
    const first = @min(selected -| (visible / 2), view.items.len -| visible);
    for (view.items[first..][0..@min(view.items.len, visible)], 0..) |item, index| {
        const y = first_item_y + index;
        if (item.id) |id| {
            if (item.selected) try textAt(desired, x, y, selection_chevron, accent);
            try ActivityMark.fromActivity(item.activity).draw(desired, list_end - 1, y, normal);
            var line: [2 * window_mod.NameMax + 12]u8 = undefined;
            const value = if (item.parent_name) |parent|
                try std.fmt.bufPrint(&line, "{d}  {s} ← {s}", .{ id, item.name, parent })
            else
                try std.fmt.bufPrint(&line, "{d}  {s}", .{ id, item.name });
            try labelAt(desired, x + 2, y, list_end - 2, value, normal);
        } else {
            var style = normal;
            if (item.selected) {
                style.inverse = true;
                style.bold = true;
                for (x..list_end) |column| desired.setBlank(column, y, style);
                try textAt(desired, x, y, selection_chevron, style);
            }
            try labelAt(desired, x + 2, y, list_end, item.name, style);
        }
    }
}

fn textAt(desired: *frame.Frame, x: usize, y: usize, text: []const u8, style: frame.Style) !void {
    try desired.set(x, y, text, .text, style);
}

pub fn renameCursorX(name_length: usize, width: usize) usize {
    if (width == 0) return 0;
    return @min(rename_label.len + name_length, width - 1);
}

test "incremental composition restores rows occupied by a removed overlay" {
    var window = window_mod.Window.init(std.testing.allocator, "main");
    defer window.deinit();
    const pane_id = try window.createInitialPane();
    var separators: std.ArrayListUnmanaged(layout.Separator) = .empty;
    defer separators.deinit(std.testing.allocator);
    try window.computeRects(.{ .x = 0, .y = 0, .width = 20, .height = 5 }, &separators);
    const pane = window.panes.getPtr(pane_id).?;
    pane.render_frame = try frame.Frame.init(std.testing.allocator, 20, 5);
    try pane.render_frame.?.set(0, 4, "base", .text, .{});

    var desired = try frame.Frame.init(std.testing.allocator, 20, 5);
    defer desired.deinit();
    try desired.set(0, 4, "overlay", .text, .{ .inverse = true });
    var damage = try frame.Damage.init(std.testing.allocator, 5);
    defer damage.deinit();
    damage.mark(4);
    var overlay_damage = try frame.Damage.init(std.testing.allocator, 5);
    defer overlay_damage.deinit();

    try compose(&window, separators.items, 238, .{}, null, null, &desired, &damage, &overlay_damage, false, 0);
    try std.testing.expectEqualStrings("base", desired.grapheme(desired.cell(0, 4).*, 4));
    try std.testing.expect(!desired.cell(0, 4).style.inverse);
}

test "overlay contract reports damage and cursor policy" {
    var desired = try frame.Frame.init(std.testing.allocator, 32, 5);
    defer desired.deinit();
    var damage = try frame.Damage.init(std.testing.allocator, 5);
    defer damage.deinit();
    const notice = Overlay{ .notice = "Session snapshot saved" };
    notice.markDamage(&desired, &damage);
    try std.testing.expectEqual(@as(u8, 1), damage.rows[4]);
    try std.testing.expect(notice.hidesCursor());

    damage.clear();
    const scroll = Overlay{ .scroll = .{ .offset = 1, .maximum = 2 } };
    scroll.markDamage(&desired, &damage);
    try std.testing.expectEqual(@as(u8, 1), damage.rows[4]);
    try std.testing.expect(scroll.hidesCursor());

    damage.clear();
    const rename = Overlay{ .rename = "main" };
    rename.markDamage(&desired, &damage);
    try std.testing.expectEqual(@as(u8, 1), damage.rows[4]);
    try std.testing.expect(!rename.hidesCursor());
}

test "top right pane keycaps invert the whole tile and restore three rows" {
    var desired = try frame.Frame.init(std.testing.allocator, 10, 5);
    defer desired.deinit();
    var damage = try frame.Damage.init(std.testing.allocator, 5);
    defer damage.deinit();
    var overlay_damage = try frame.Damage.init(std.testing.allocator, 5);
    defer overlay_damage.deinit();
    var window = window_mod.Window.init(std.testing.allocator, "main");
    defer window.deinit();
    const pane_id = try window.createInitialPane();
    const pane = window.panes.getPtr(pane_id).?;
    pane.rect = .{ .x = 0, .y = 0, .width = 10, .height = 5 };
    pane.render_frame = try frame.Frame.init(std.testing.allocator, 10, 5);
    for (0..4) |y| for (4..10) |x| try pane.render_frame.?.set(x, y, "x", .text, .{});
    const labels = [_]PaneLabel{.{ .key = '0', .rect = pane.rect, .focused = true }};
    const theme: ModalTheme = .{ .foreground = .{ .indexed = 7 }, .background = .{ .indexed = 0 } };

    try compose(&window, &.{}, 238, theme, null, .{ .pane_labels = .{ .items = &labels, .position = .@"top-right" } }, &desired, &damage, &overlay_damage, true, 0);
    for (0..3) |y| for (5..10) |x| {
        const cell = desired.cell(x, y).*;
        const is_key = x == 7 and y == 1;
        try std.testing.expectEqualStrings(if (is_key) "0" else "", desired.grapheme(cell, y));
        try std.testing.expectEqual(frame.Style{
            .foreground = theme.foreground,
            .background = theme.background,
            .inverse = true,
            .bold = is_key,
        }, cell.style);
    };
    try std.testing.expectEqualStrings("x", desired.grapheme(desired.cell(4, 0).*, 0));
    try std.testing.expectEqualStrings("x", desired.grapheme(desired.cell(9, 3).*, 3));
    try std.testing.expectEqualSlices(u8, &.{ 1, 1, 1, 0, 0 }, overlay_damage.rows);

    damage.clear();
    damage.merge(&overlay_damage);
    overlay_damage.clear();
    try compose(&window, &.{}, 238, .{}, null, null, &desired, &damage, &overlay_damage, false, 0);
    for (0..3) |y| for (5..10) |x| {
        try std.testing.expectEqualStrings("x", desired.grapheme(desired.cell(x, y).*, y));
        try std.testing.expect(!desired.cell(x, y).style.inverse);
    };
}

test "short pane keycaps keep horizontal padding and mark only one row" {
    var desired = try frame.Frame.init(std.testing.allocator, 10, 5);
    defer desired.deinit();
    var damage = try frame.Damage.init(std.testing.allocator, 5);
    defer damage.deinit();
    const items = [_]PaneLabel{
        .{ .key = 'a', .rect = .{ .x = 5, .y = 3, .width = 5, .height = 2 }, .focused = false },
        .{ .key = 'b', .rect = .{ .x = 0, .y = 0, .width = 0, .height = 1 }, .focused = false },
    };
    const overlay = Overlay{ .pane_labels = .{ .items = &items, .position = .@"bottom-right" } };
    overlay.markDamage(&desired, &damage);
    try overlay.compose(&desired, .{});
    try std.testing.expectEqualStrings("a", desired.grapheme(desired.cell(7, 4).*, 4));
    for (5..10) |x| try std.testing.expect(desired.cell(x, 4).style.inverse);
    try std.testing.expect(!desired.cell(7, 4).style.bold);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 1 }, damage.rows);
}

test "rename cursor stays within the terminal width" {
    try std.testing.expectEqual(@as(usize, 0), renameCursorX(4, 0));
    try std.testing.expectEqual(@as(usize, 0), renameCursorX(4, 1));
    try std.testing.expectEqual(rename_label.len + 4, renameCursorX(4, 80));
    try std.testing.expectEqual(@as(usize, 9), renameCursorX(99, 10));
}

test "scroll overlay replaces only the bottom row" {
    var desired = try frame.Frame.init(std.testing.allocator, 32, 3);
    defer desired.deinit();
    try desired.set(0, 0, "preserved", .text, .{});
    try composeScroll(.{ .offset = 3, .maximum = 12 }, &desired);

    try std.testing.expectEqualStrings("preserved", desired.grapheme(desired.cell(0, 0).*, 0));
    try std.testing.expect(desired.cell(0, 2).*.style.inverse);
    try std.testing.expectEqualStrings("c", desired.grapheme(desired.cell(0, 2).*, 2));
}

test "window sidebar keeps the active row visible and clips to its own rectangle" {
    var target = try frame.Frame.init(std.testing.allocator, 18, 2);
    defer target.deinit();
    var damage = try frame.Damage.init(std.testing.allocator, target.height);
    defer damage.deinit();
    damage.markAll();
    try target.set(11, 1, "x", .text, .{});
    const items: []const SidebarItem = &.{
        .{ .values = .{ .window_index = 0, .window_name = "main", .pane_count = 1, .active_pane_id = 0 }, .selected = false },
        .{ .values = .{ .window_index = 5, .window_name = "logs", .pane_count = 1, .active_pane_id = 0 }, .selected = false },
        .{ .values = .{ .window_index = 9, .window_name = "foo界", .pane_count = 1, .active_pane_id = 0 }, .selected = true, .activity = .failed },
    };
    try drawWindowList(&target, .{
        .rect = .{ .x = 0, .y = 0, .width = 11, .height = 2 },
        .items = items,
    }, .{}, .{}, &damage, null);
    try std.testing.expectEqualStrings("5", target.grapheme(target.cell(2, 0).*, 0));
    try std.testing.expectEqualStrings("›", target.grapheme(target.cell(0, 1).*, 1));
    try std.testing.expectEqualStrings("9", target.grapheme(target.cell(2, 1).*, 1));
    try std.testing.expect(!target.cell(2, 1).style.inverse);
    try std.testing.expectEqualStrings("", target.grapheme(target.cell(7, 1).*, 1));
    try std.testing.expectEqualStrings("x", target.grapheme(target.cell(8, 1).*, 1));
    try std.testing.expectEqual(frame.Color{ .indexed = 1 }, target.cell(8, 1).style.foreground);
    try std.testing.expectEqualStrings("", target.grapheme(target.cell(9, 1).*, 1));
    try std.testing.expectEqualStrings("│", target.grapheme(target.cell(10, 1).*, 1));
    try std.testing.expectEqualStrings("x", target.grapheme(target.cell(11, 1).*, 1));

    // A footer takes one list row, without scrolling the active window out.
    var view: SidebarView = .{ .rect = .{ .x = 0, .y = 0, .width = 17, .height = 2 }, .items = items, .last_snapshotted_at = 1_700_000_000 };
    var buffer: [32]u8 = undefined;
    try drawWindowList(&target, view, .{}, .{}, &damage, view.snapshotFooter(&buffer));
    try std.testing.expectEqualStrings("›", target.grapheme(target.cell(0, 0).*, 0));
    for ("Saved 22:13:20Z", 1..) |byte, x| {
        try std.testing.expectEqualStrings(&.{byte}, target.grapheme(target.cell(x, 1).*, 1));
    }
    try std.testing.expectEqualStrings("│", target.grapheme(target.cell(16, 1).*, 1));
    view.rect.height = 1;
    try std.testing.expect(view.snapshotFooter(&buffer) == null);

    // At minimum width the gaps disappear, not the label or status.
    try drawWindowList(&target, .{ .rect = .{ .x = 0, .y = 0, .width = 4, .height = 2 }, .items = items }, .{}, .{}, &damage, null);
    for ([_][]const u8{ "›", "9", "x", "│" }, 0..) |glyph, x| {
        try std.testing.expectEqualStrings(glyph, target.grapheme(target.cell(x, 1).*, 1));
    }
}

test "modals share the same padded footprint marked by dim corners" {
    const labels = [_]PaneLabel{.{ .key = '0', .rect = .{ .x = 0, .y = 0, .width = 80, .height = 24 }, .focused = true }};
    for ([_]usize{ 80, 36 }, [_]usize{ 43, 34 }) |columns, expected_width| {
        var target = try frame.Frame.init(std.testing.allocator, columns, 24);
        defer target.deinit();
        var damage = try frame.Damage.init(std.testing.allocator, target.height);
        defer damage.deinit();
        const height = 14;
        const size: ModalSize = .{ .width = modalWidth(43, columns), .height = height };
        const map = pane_label.Map.init(&labels, size.width, height).?;
        const overlays = [_]Overlay{
            .{ .pane_labels = .{ .items = &labels, .map = map, .height = size.height } },
            .{ .picker = .{ .size = size, .items = &.{}, .query = "" } },
            .{ .session_details = .{ .size = size, .active_window = 0, .active_name = "main", .window_count = 1, .pane_count = 1 } },
        };
        for (overlays) |overlay| {
            damage.clear();
            overlay.markDamage(&target, &damage);
            const background: frame.Color = .{ .indexed = 235 };
            try overlay.compose(&target, .{ .background = background });
            const y = (target.height - height) / 2;
            const bottom = y + height - 1;
            try std.testing.expectEqual(y, std.mem.indexOfScalar(u8, damage.rows, 1).?);
            try std.testing.expectEqual(@as(u8, 1), damage.rows[bottom]);
            try std.testing.expectEqual(@as(u8, 0), damage.rows[bottom + 1]);
            const left = (columns - expected_width) / 2;
            const right = left + expected_width - 1;
            for ([_]usize{ y, bottom }, [_][]const u8{ "┌", "└" }, [_][]const u8{ "┐", "┘" }) |row, left_mark, right_mark| {
                for (left..right + 1) |x| try std.testing.expectEqual(background, target.cell(x, row).style.background);
                for ([_]usize{ left, right }, [_][]const u8{ left_mark, right_mark }) |x, mark| {
                    const cell = target.cell(x, row).*;
                    try std.testing.expectEqualStrings(mark, target.grapheme(cell, row));
                    try std.testing.expect(cell.style.dim);
                }
                for (left + 1..right) |x| try std.testing.expectEqualStrings("", target.grapheme(target.cell(x, row).*, row));
                try std.testing.expectEqual(frame.Color.default, target.cell(left - 1, row).style.background);
                try std.testing.expectEqual(frame.Color.default, target.cell(right + 1, row).style.background);
            }
            for (y + 1..bottom) |row| {
                for ([_]usize{ left, left + 1, right - 1, right }) |x| try std.testing.expectEqualStrings("", target.grapheme(target.cell(x, row).*, row));
            }
            if (overlay == .pane_labels) {
                const map_x = left + (expected_width - map.columns.span - 1) / 2;
                const map_y = y + (height - map.rows.span - 1) / 2;
                try std.testing.expectEqualStrings("┌", target.grapheme(target.cell(map_x, map_y).*, map_y));
            } else {
                try std.testing.expectEqualStrings(if (overlay == .picker) ">" else "S", target.grapheme(target.cell(left + 2, y + 1).*, y + 1));
            }
        }
    }
}

test "picker follows selection, clips long queries and shows configured hints" {
    var target = try frame.Frame.init(std.testing.allocator, 40, 6);
    defer target.deinit();
    var items: [10]PickerItem = @splat(.{ .id = 2, .name = "build", .selected = false });
    const query: [512]u8 = @splat('x');
    items[8].activity = .working;
    items[9].selected = true;
    items[9].activity = .blocked;
    const view = PickerView{ .size = .{ .width = modalWidth(63, target.width) }, .items = &items, .query = &query, .bindings = &.{.{ .keys = "z", .label = "select" }} };
    const theme: ModalTheme = .{ .foreground = .{ .indexed = 7 }, .background = .{ .indexed = 0 }, .accent = .{ .indexed = 5 } };
    try composePicker(view, &target, theme);
    try std.testing.expectEqualStrings("›", target.grapheme(target.cell(3, 3).*, 3));
    try std.testing.expectEqual(theme.accent, target.cell(3, 3).style.foreground);
    try std.testing.expectEqualStrings("", target.grapheme(target.cell(4, 3).*, 3));
    try std.testing.expectEqualStrings("2", target.grapheme(target.cell(5, 3).*, 3));
    try std.testing.expectEqualStrings("~", target.grapheme(target.cell(36, 2).*, 2));
    try std.testing.expectEqual(frame.Color{ .indexed = 4 }, target.cell(36, 2).style.foreground);
    try std.testing.expectEqualStrings("!", target.grapheme(target.cell(36, 3).*, 3));
    try std.testing.expectEqual(frame.Color{ .indexed = 3 }, target.cell(36, 3).style.foreground);
    try std.testing.expectEqualDeep(target.cell(5, 2).style, target.cell(5, 3).style);
    for (2..38) |x| {
        try std.testing.expect(!target.cell(x, 3).style.inverse);
        try std.testing.expectEqual(theme.background, target.cell(x, 3).style.background);
    }
    try std.testing.expectEqualStrings("z", target.grapheme(target.cell(3, 4).*, 4));
    try std.testing.expect(target.cell(3, 4).style.bold);
    try std.testing.expect((Overlay{ .picker = view }).hidesCursor());
    try composePicker(.{ .size = view.size, .query = "xyz", .items = &.{} }, &target, .{});
    try std.testing.expectEqualStrings(">", target.grapheme(target.cell(3, 1).*, 1));
    try std.testing.expectEqualStrings("N", target.grapheme(target.cell(3, 2).*, 2));
}

test "session details keep the last binding above diagnostics, even on short screens" {
    var bindings: [7]BindingHint = @splat(.{ .keys = "a", .label = "action" });
    bindings[6] = .{ .keys = "Z", .label = "snapshot" };
    const view = SessionDetailsView{ .size = .{ .width = 63 }, .active_window = 0, .active_name = "main", .window_count = 1, .pane_count = 1, .prefix = "ctrl-b", .bindings = &bindings, .terminal_memory_bytes = 1024, .pane_title = "editor", .program_status = "running" };
    for ([_]usize{ 8, 11, 24 }) |height| {
        var target = try frame.Frame.init(std.testing.allocator, 80, height);
        defer target.deinit();
        try composeSessionDetails(view, &target, .{});
        var keys: usize = 0;
        for (target.cells, 0..) |cell, i| {
            if (cell.style.bold and std.mem.eql(u8, target.grapheme(cell, i / target.width), "Z")) keys += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), keys);
    }
}

test "session details leave a blank row between bindings and terminal memory" {
    var target = try frame.Frame.init(std.testing.allocator, 80, 24);
    defer target.deinit();
    const bindings: [9]BindingHint = @splat(.{ .keys = "Z", .label = "action" });
    const view: SessionDetailsView = .{
        .size = .{ .width = 63, .height = 13 },
        .active_window = 0,
        .active_name = "main",
        .window_count = 1,
        .pane_count = 1,
        .bindings = &bindings,
        .terminal_memory_bytes = 1024,
    };
    try composeSessionDetails(view, &target, .{});
    var last_binding_row: usize = 0;
    for (target.cells, 0..) |cell, i| {
        const row = i / target.width;
        if (cell.style.bold and std.mem.eql(u8, target.grapheme(cell, row), "Z")) last_binding_row = row;
    }
    try std.testing.expect(last_binding_row != 0);
    const gap = last_binding_row + 1;
    for (0..target.width) |x| {
        try std.testing.expectEqualStrings("", target.grapheme(target.cell(x, gap).*, gap));
    }
    const x = (target.width - view.size.width) / 2 + 2;
    const memory = gap + 1;
    for ("Terminal memory", 0..) |byte, i| {
        try std.testing.expectEqualStrings(&.{byte}, target.grapheme(target.cell(x + i, memory).*, memory));
    }
}

test "layout picker keeps every preset on the left and the preview to its right" {
    var target = try frame.Frame.init(std.testing.allocator, 65, 13);
    defer target.deinit();
    const labels = [_]PaneLabel{
        .{ .key = '0', .rect = .{ .x = 0, .y = 0, .width = 39, .height = 24 }, .focused = false },
        .{ .key = '1', .rect = .{ .x = 40, .y = 0, .width = 40, .height = 24 }, .focused = true },
    };
    var items: [layout.Preset.all.len]PickerItem = undefined;
    for (layout.Preset.all, 0..) |preset, i| items[i] = .{ .name = preset.label(), .selected = i == items.len - 1 };
    var view: PickerView = .{
        .size = .{ .width = 63, .height = 13 },
        .items = &items,
        .bindings = &.{.{ .keys = "enter", .label = "select" }},
        .preview = &labels,
    };
    for ([_]usize{ 63, 35 }) |width| {
        view.size.width = width;
        try composePicker(view, &target, .{});
        const x = (target.width - width) / 2 + 2;
        try std.testing.expectEqualStrings("E", target.grapheme(target.cell(x + 2, 1).*, 1));
        const last = 1 + items.len - 1;
        try std.testing.expectEqualStrings("›", target.grapheme(target.cell(x, last).*, last));
        try std.testing.expectEqualStrings("e", target.grapheme(target.cell(x, 11).*, 11));
        var focused_key = false;
        for (1..11) |y| for (x..x + width - 4) |col| {
            const cell = target.cell(col, y).*;
            if (cell.style.bold and std.mem.eql(u8, "1", target.grapheme(cell, y))) {
                try std.testing.expect(col >= x + picker_list_width + 2);
                focused_key = true;
            }
        };
        try std.testing.expectEqual(width == 63, focused_key);
    }
}

test "picker leaves frames smaller than its minimum untouched" {
    var desired = try frame.Frame.init(std.testing.allocator, 11, 5);
    defer desired.deinit();
    try desired.set(0, 0, "x", .text, .{});
    try composePicker(.{ .size = .{ .width = modalWidth(63, desired.width) }, .query = "main", .items = &.{.{ .id = 1, .name = "main", .selected = true }} }, &desired, .{});
    try std.testing.expectEqualStrings("x", desired.grapheme(desired.cell(0, 0).*, 0));
    try std.testing.expectEqual(@as(usize, 1), desired.grapheme_rows[0].items.len);
}

test "session details omit diagnostics until a failure is recorded" {
    var buffer: [160]u8 = undefined;
    try std.testing.expectEqualStrings(
        "Failures: handshake 2 (HandshakeTimeout)",
        try formatDiagnostics(.{ .handshake_failures = 2, .handshake_error = error.HandshakeTimeout, .pane_input_failures = 0, .pane_input_error = null }, &buffer),
    );
    try std.testing.expectEqualStrings(
        "Failures: handshake 1 (Refused), pane input 3 (WouldBlock)",
        try formatDiagnostics(.{ .handshake_failures = 1, .handshake_error = error.Refused, .pane_input_failures = 3, .pane_input_error = error.WouldBlock }, &buffer),
    );
    const view = SessionDetailsView{ .size = .{ .width = 63 }, .active_window = 0, .active_name = "main", .window_count = 1, .pane_count = 1 };
    try std.testing.expect(view.diagnostics == null);
}
