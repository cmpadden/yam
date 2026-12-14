const std = @import("std");
const frame = @import("frame.zig");
const layout = @import("layout.zig");
const snapshot = @import("snapshot.zig");
const window_mod = @import("window.zig");

/// Incrementally compose the active window. `damage` initially contains rows
/// occupied by the previous overlay; terminal extraction adds pane rows. Base
/// content is restored for exactly those rows before the current overlay is
/// applied and recorded in `overlay_damage` for the next transaction.
pub fn compose(window: *window_mod.Window, separators: []const layout.Separator, separator_color: u8, modal_theme: ModalTheme, overlay: ?Overlay, desired: *frame.Frame, damage: *frame.Damage, overlay_damage: *frame.Damage, full: bool, now_ms: u64) !void {
    if (full) damage.markAll();

    var iterator = window.panes.valueIterator();
    while (iterator.next()) |pane| {
        if (!pane.open) continue;
        const handle = &(pane.handle orelse continue);
        const rect = pane.rect;
        const pane_frame = try pane.ensureRenderFrame(rect.width, rect.height);
        // Respect synchronized output (DEC mode 2026) within its bounded
        // deadline so TUIs do not tear mid-frame; keep the last coherent
        // `pane_frame` visible until the hold clears or expires.
        if (pane.renderDeferred(now_ms)) continue;
        _ = try snapshot.captureDirtyInto(handle.terminal(), handle.renderCache(), pane_frame, damage, rect.y);
    }

    // Restore damaged rows from pane-local caches. This also removes any old
    // overlay before the current overlay is painted below.
    for (damage.rows, 0..) |dirty, y| {
        if (dirty == 0) continue;
        desired.clearRow(y);
        var panes = window.panes.valueIterator();
        while (panes.next()) |pane| {
            if (!pane.open or y < pane.rect.y or y >= pane.rect.bottom()) continue;
            const pane_frame = &(pane.render_frame orelse continue);
            const destination = frame.Rect{ .x = pane.rect.x, .y = pane.rect.y, .width = pane.rect.width, .height = pane.rect.height };
            try desired.blitRow(destination, pane_frame, .{ .x = 0, .y = 0, .width = pane.rect.width, .height = pane.rect.height }, y - pane.rect.y);
        }
    }

    const separator_style = frame.Style{ .foreground = .{ .indexed = separator_color } };
    for (separators) |separator| {
        const glyph = if (separator.direction == .vertical) "─" else "│";
        for (separator.rect.y..separator.rect.bottom()) |y| {
            if (damage.rows[y] == 0) continue;
            for (separator.rect.x..separator.rect.right()) |x| try desired.set(x, y, glyph, .text, separator_style);
        }
    }

    if (overlay) |value| {
        value.markDamage(desired, overlay_damage);
        damage.merge(overlay_damage);
        try value.compose(desired, modal_theme);
    }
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

pub const PickerItem = struct { id: u16, name: []const u8, selected: bool };
pub const PickerView = struct { query: []const u8, items: []const PickerItem };
pub const PaneLabel = struct { key: u8, rect: layout.Rect, focused: bool };
pub const PaneLabelView = struct { items: []const PaneLabel };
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
            .pane_labels => |view| for (view.items) |label| if (label.rect.height != 0) damage.mark(label.rect.y + label.rect.height / 2),
        }
    }

    pub fn compose(self: Overlay, desired: *frame.Frame, modal_theme: ModalTheme) !void {
        switch (self) {
            .rename => |name| try composeRename(name, desired),
            .scroll => |status| try composeScroll(status, desired),
            .picker => |view| try composePicker(view, desired, modal_theme),
            .session_details => |view| try composeSessionDetails(view, desired, modal_theme),
            .notice => |text| try composeNotice(text, desired),
            .pane_labels => |view| try composePaneLabels(view, desired),
        }
    }

    pub fn hidesCursor(self: Overlay) bool {
        return switch (self) {
            .scroll, .pane_labels, .notice => true,
            .rename, .picker => false,
            .session_details => true,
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
    var buffer: [192]u8 = undefined;
    const text = if (status.search_editing)
        try std.fmt.bufPrint(&buffer, "/{s}  [{d} matches, Enter confirm, Esc cancel]", .{ status.search_query orelse "", status.search_matches })
    else if (status.search_query) |query|
        if (query.len != 0)
            if (status.search_selected) |idx|
                try std.fmt.bufPrint(&buffer, "copy-mode  {d}/{d}  /{s} ({d}/{d})  [n/N w o [] y q]", .{ status.offset, status.maximum, query, idx + 1, status.search_matches })
            else
                try std.fmt.bufPrint(&buffer, "copy-mode  {d}/{d}  /{s} ({d})  [n/N w o [] y q]", .{ status.offset, status.maximum, query, status.search_matches })
        else
            try std.fmt.bufPrint(&buffer, "copy-mode  {d}/{d}  [hjkl 0$ C-u/C-d g/G / w o [] y q]", .{ status.offset, status.maximum })
    else
        try std.fmt.bufPrint(&buffer, "copy-mode  {d}/{d}  [hjkl 0$ C-u/C-d g/G / w o [] y q]", .{ status.offset, status.maximum });
    const y = desired.height - 1;
    const prompt_style = frame.Style{ .inverse = true };
    for (0..desired.width) |x| desired.setBlank(x, y, prompt_style);
    for (text, 0..) |byte, x| {
        if (x >= desired.width) break;
        try desired.set(x, y, &.{byte}, .text, prompt_style);
    }
}

fn composePaneLabels(view: PaneLabelView, desired: *frame.Frame) !void {
    for (view.items) |label| {
        const length: usize = 3; // [0] and [a] are one terminal-cell keys.
        if (label.rect.width < length or label.rect.height == 0) continue;
        const x = label.rect.x + (label.rect.width - length) / 2;
        const y = label.rect.y + label.rect.height / 2;
        const style = if (label.focused) frame.Style{ .inverse = true } else frame.Style{ .bold = true };
        try desired.set(x, y, "[", .text, style);
        try desired.set(x + 1, y, &.{label.key}, .text, style);
        try desired.set(x + 2, y, "]", .text, style);
    }
}

fn pickerRect(view: PickerView, desired: *const frame.Frame) ?frame.Rect {
    if (desired.width < 12 or desired.height < 5) return null;
    const width = @min(desired.width - 4, @max(@as(usize, 30), desired.width * 7 / 10));
    const height = @min(desired.height - 2, @max(@as(usize, 4), view.items.len + 3));
    return .{ .x = (desired.width - width) / 2, .y = (desired.height - height) / 2, .width = width, .height = height };
}

fn sessionDetailsRect(_: SessionDetailsView, desired: *const frame.Frame) ?frame.Rect {
    if (desired.width < 20 or desired.height < 8) return null;
    const width = @min(desired.width - 4, @max(@as(usize, 44), desired.width * 3 / 5));
    const height = @min(desired.height - 2, @as(usize, 14));
    return .{ .x = (desired.width - width) / 2, .y = (desired.height - height) / 2, .width = width, .height = height };
}

fn composeSessionDetails(view: SessionDetailsView, desired: *frame.Frame, theme: ModalTheme) !void {
    const rect = sessionDetailsRect(view, desired) orelse return;
    paintModalSurface(rect, desired, theme);
    const text_style = frame.Style{ .foreground = theme.foreground, .background = theme.background };
    const border_style = frame.Style{ .foreground = theme.border, .background = theme.background, .dim = true };
    try textAt(desired, rect.x, rect.y, "┌", border_style);
    try textAt(desired, rect.x + rect.width - 1, rect.y, "┐", border_style);
    try textAt(desired, rect.x, rect.y + rect.height - 1, "└", border_style);
    try textAt(desired, rect.x + rect.width - 1, rect.y + rect.height - 1, "┘", border_style);
    for (rect.x + 1..rect.x + rect.width - 1) |x| {
        try textAt(desired, x, rect.y, "─", border_style);
        try textAt(desired, x, rect.y + rect.height - 1, "─", border_style);
    }
    for (rect.y + 1..rect.y + rect.height - 1) |y| {
        try textAt(desired, rect.x, y, "│", border_style);
        try textAt(desired, rect.x + rect.width - 1, y, "│", border_style);
    }

    var active: [128]u8 = undefined;
    var counts: [128]u8 = undefined;
    var memory_buf: [128]u8 = undefined;
    var pane_title_buf: [128]u8 = undefined;
    var status_buf: [192]u8 = undefined;
    var diagnostics: [160]u8 = undefined;
    const active_line = try std.fmt.bufPrint(&active, "Active window: {d}  {s}", .{ view.active_window, view.active_name });
    const count_line = try std.fmt.bufPrint(&counts, "Windows: {d}  Panes in active window: {d}", .{ view.window_count, view.pane_count });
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
    const Line = struct { text: []const u8, heading: bool = false };
    var lines: [16]Line = undefined;
    var line_count: usize = 0;
    for ([_]Line{
        .{ .text = "Session details", .heading = true },
        .{ .text = active_line },
        .{ .text = count_line },
    }) |line| {
        lines[line_count] = line;
        line_count += 1;
    }
    if (pane_title_line) |line| {
        lines[line_count] = .{ .text = line };
        line_count += 1;
    }
    if (status_line) |line| {
        lines[line_count] = .{ .text = line };
        line_count += 1;
    }
    if (memory_line) |line| {
        lines[line_count] = .{ .text = line };
        line_count += 1;
    }
    if (diagnostics_line) |line| {
        lines[line_count] = .{ .text = line };
        line_count += 1;
    }
    for ([_]Line{ .{ .text = "" }, .{ .text = "Bindings", .heading = true } }) |line| {
        lines[line_count] = line;
        line_count += 1;
    }
    var binding_lines: [6][96]u8 = undefined;
    for (view.bindings, 0..) |binding, index| {
        if (index == binding_lines.len) break;
        lines[line_count] = .{ .text = try std.fmt.bufPrint(&binding_lines[index], "{s}  {s}", .{ binding.keys, binding.label }) };
        line_count += 1;
    }
    for (lines[0..line_count], 0..) |line, index| {
        if (index + 1 >= rect.height - 1) break;
        try asciiAt(desired, rect.x + 2, rect.y + 1 + index, rect.x + rect.width - 2, line.text, if (line.heading) heading_style else text_style);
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
    paintModalSurface(rect, desired, theme);
    const width = rect.width;
    const height = rect.height;
    const x0 = rect.x;
    const y0 = rect.y;
    const text_style = frame.Style{ .foreground = theme.foreground, .background = theme.background };
    const border_style = frame.Style{ .foreground = theme.border, .background = theme.background, .dim = true };
    try textAt(desired, x0, y0, "┌", border_style);
    try textAt(desired, x0 + width - 1, y0, "┐", border_style);
    try textAt(desired, x0, y0 + height - 1, "└", border_style);
    try textAt(desired, x0 + width - 1, y0 + height - 1, "┘", border_style);
    for (x0 + 1..x0 + width - 1) |x| {
        try textAt(desired, x, y0, "─", border_style);
        try textAt(desired, x, y0 + height - 1, "─", border_style);
    }
    for (y0 + 1..y0 + height - 1) |y| {
        try textAt(desired, x0, y, "│", border_style);
        try textAt(desired, x0 + width - 1, y, "│", border_style);
    }
    var header: [128]u8 = undefined;
    const prompt = try std.fmt.bufPrint(&header, "window> {s}", .{view.query});
    try asciiAt(desired, x0 + 2, y0 + 1, x0 + width - 2, prompt, .{ .foreground = theme.accent, .background = theme.background, .bold = true });
    for (view.items, 0..) |item, index| {
        if (index + 3 >= height) break;
        const y = y0 + 2 + index;
        const style = text_style;
        // `›` is one terminal cell but three UTF-8 bytes. Place it as one
        // grapheme instead of feeding its bytes through the ASCII writer.
        try textAt(desired, x0 + 2, y, if (item.selected) "›" else " ", if (item.selected) frame.Style{ .foreground = theme.accent, .background = theme.background } else style);
        var line: [128]u8 = undefined;
        const value = try std.fmt.bufPrint(&line, "{d}  {s}", .{ item.id, item.name });
        try asciiAt(desired, x0 + 4, y, x0 + width - 2, value, style);
    }
}

fn paintModalSurface(rect: frame.Rect, desired: *frame.Frame, theme: ModalTheme) void {
    const style = frame.Style{ .background = theme.background };
    for (rect.y..rect.y + rect.height) |y| for (rect.x..rect.x + rect.width) |x| desired.setBlank(x, y, style);
}

fn textAt(desired: *frame.Frame, x: usize, y: usize, text: []const u8, style: frame.Style) !void {
    try desired.set(x, y, text, .text, style);
}
fn asciiAt(desired: *frame.Frame, x0: usize, y: usize, max_x: usize, text: []const u8, style: frame.Style) !void {
    for (text, 0..) |byte, index| {
        if (x0 + index >= max_x or x0 + index >= desired.width) break;
        try desired.set(x0 + index, y, &.{byte}, .text, style);
    }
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

    try compose(&window, separators.items, 238, .{}, null, &desired, &damage, &overlay_damage, false, 0);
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

test "pane labels are centered and mark their overlay row" {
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
    pane.render_frame = try frame.Frame.init(std.testing.allocator, 10, 5);
    var labels = [_]PaneLabel{.{ .key = '0', .rect = .{ .x = 0, .y = 0, .width = 10, .height = 5 }, .focused = true }};

    try compose(&window, &.{}, 238, .{}, .{ .pane_labels = .{ .items = &labels } }, &desired, &damage, &overlay_damage, true, 0);
    try std.testing.expectEqualStrings("[", desired.grapheme(desired.cell(3, 2).*, 2));
    try std.testing.expectEqualStrings("0", desired.grapheme(desired.cell(4, 2).*, 2));
    try std.testing.expect(desired.cell(4, 2).style.inverse);
    try std.testing.expectEqual(@as(u8, 1), overlay_damage.rows[2]);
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

test "picker leaves frames smaller than its minimum untouched" {
    var desired = try frame.Frame.init(std.testing.allocator, 11, 5);
    defer desired.deinit();
    try desired.set(0, 0, "x", .text, .{});
    try composePicker(.{ .query = "main", .items = &.{.{ .id = 1, .name = "main", .selected = true }} }, &desired, .{});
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
    const view = SessionDetailsView{ .active_window = 0, .active_name = "main", .window_count = 1, .pane_count = 1 };
    try std.testing.expect(view.diagnostics == null);
}
