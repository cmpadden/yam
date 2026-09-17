const std = @import("std");
const frame = @import("frame.zig");
const layout = @import("layout.zig");
const snapshot = @import("snapshot.zig");
const window_mod = @import("window.zig");

/// Compose the active window into a terminal-sized semantic frame. Inactive
/// windows are drained by the runtime but never enter this path.
pub fn compose(allocator: std.mem.Allocator, window: *window_mod.Window, separators: []const layout.Separator, separator_color: u8, rename: ?[]const u8, scroll: ?ScrollStatus, picker: ?PickerView, desired: *frame.Frame) !void {
    desired.clear();

    var iterator = window.panes.valueIterator();
    while (iterator.next()) |pane| {
        if (!pane.open) continue;
        const handle = pane.handle orelse continue;
        const rect = pane.rect;
        const pane_frame = try pane.ensureRenderFrame(rect.width, rect.height);
        _ = try snapshot.captureDirtyInto(allocator, handle.terminal(), handle.renderCache(), pane_frame);
        try desired.blit(.{ .x = rect.x, .y = rect.y, .width = rect.width, .height = rect.height }, pane_frame, .{ .x = 0, .y = 0, .width = rect.width, .height = rect.height });
    }

    const style = frame.Style{ .foreground = .{ .indexed = separator_color } };
    for (separators) |separator| {
        const glyph = if (separator.direction == .vertical) "─" else "│";
        for (separator.rect.y..separator.rect.bottom()) |y| {
            for (separator.rect.x..separator.rect.right()) |x| {
                try desired.set(x, y, glyph, .text, style);
            }
        }
    }

    if (rename) |name| {
        try composeRename(name, desired);
    } else if (scroll) |status| {
        try composeScroll(status, desired);
    } else if (picker) |view| {
        try composePicker(view, desired);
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

pub const PickerItem = struct { id: u16, name: []const u8, selected: bool };
pub const PickerView = struct { query: []const u8, items: []const PickerItem };

pub const ScrollStatus = struct { offset: u64, maximum: u64 };

pub fn composeScroll(status: ScrollStatus, desired: *frame.Frame) !void {
    if (desired.width == 0 or desired.height == 0) return;
    var buffer: [96]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, "scroll-mode  {d}/{d}  [C-u/C-d/j/k, q to exit]", .{ status.offset, status.maximum });
    const y = desired.height - 1;
    const prompt_style = frame.Style{ .inverse = true };
    for (0..desired.width) |x| desired.setBlank(x, y, prompt_style);
    for (text, 0..) |byte, x| {
        if (x >= desired.width) break;
        try desired.set(x, y, &.{byte}, .text, prompt_style);
    }
}

fn composePicker(view: PickerView, desired: *frame.Frame) !void {
    if (desired.width < 12 or desired.height < 5) return;
    const width = @min(desired.width - 4, @max(@as(usize, 30), desired.width * 7 / 10));
    const height = @min(desired.height - 2, @max(@as(usize, 4), view.items.len + 3));
    const x0 = (desired.width - width) / 2;
    const y0 = (desired.height - height) / 2;
    // Do not paint an opaque palette background: it conflicts with terminal
    // themes and can expose stale popup geometry during a resize. Text uses
    // the outer terminal's default foreground; only the border is subdued.
    const text_style = frame.Style{ .foreground = .{ .ansi = 15 } };
    const border_style = frame.Style{ .foreground = .{ .indexed = 244 } };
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
    try asciiAt(desired, x0 + 2, y0 + 1, x0 + width - 2, prompt, .{ .foreground = .{ .indexed = 14 } });
    for (view.items, 0..) |item, index| {
        if (index + 3 >= height) break;
        const y = y0 + 2 + index;
        const style = text_style;
        // `›` is one terminal cell but three UTF-8 bytes. Place it as one
        // grapheme instead of feeding its bytes through the ASCII writer.
        try textAt(desired, x0 + 2, y, if (item.selected) "›" else " ", if (item.selected) frame.Style{ .foreground = .{ .ansi = 14 } } else style);
        var line: [128]u8 = undefined;
        const value = try std.fmt.bufPrint(&line, "{d}  {s}", .{ item.id, item.name });
        try asciiAt(desired, x0 + 4, y, x0 + width - 2, value, style);
    }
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

    try std.testing.expectEqualStrings("preserved", desired.grapheme(desired.cell(0, 0).*));
    try std.testing.expect(desired.cell(0, 2).*.style.inverse);
    try std.testing.expectEqualStrings("s", desired.grapheme(desired.cell(0, 2).*));
}

test "picker leaves frames smaller than its minimum untouched" {
    var desired = try frame.Frame.init(std.testing.allocator, 11, 5);
    defer desired.deinit();
    try desired.set(0, 0, "x", .text, .{});
    try composePicker(.{ .query = "main", .items = &.{.{ .id = 1, .name = "main", .selected = true }} }, &desired);
    try std.testing.expectEqualStrings("x", desired.grapheme(desired.cell(0, 0).*));
    try std.testing.expectEqual(@as(usize, 1), desired.grapheme_bytes.items.len);
}
