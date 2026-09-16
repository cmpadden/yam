const std = @import("std");
const frame = @import("frame.zig");

pub const Buffer = std.ArrayListUnmanaged(u8);

/// Serialize only changed frame spans. Each changed cell starts from a reset
/// style, prioritizing correctness; later optimization can coalesce adjacent
/// equal styles without changing frame ownership or diff semantics.
pub fn present(allocator: std.mem.Allocator, previous: *const frame.Frame, next: *const frame.Frame, output: *Buffer) !void {
    std.debug.assert(previous.width == next.width and previous.height == next.height);
    for (0..next.height) |y| {
        var x: usize = 0;
        while (x < next.width) {
            if (previous.cellEql(next, previous.cell(x, y).*, next.cell(x, y).*)) {
                x += 1;
                continue;
            }
            const start = x;
            while (x < next.width and !previous.cellEql(next, previous.cell(x, y).*, next.cell(x, y).*)) : (x += 1) {}
            try cursor(allocator, output, start, y);
            var column = start;
            var active_style: ?frame.Style = null;
            while (column < x) : (column += 1) {
                const cell = next.cell(column, y).*;
                if (cell.kind == .wide_tail) continue;
                if (active_style == null or !std.meta.eql(active_style.?, cell.style)) {
                    try output.appendSlice(allocator, "\x1b[0m");
                    try style(allocator, output, cell.style);
                    active_style = cell.style;
                }
                const grapheme = next.grapheme(cell);
                try output.appendSlice(allocator, if (grapheme.len == 0) " " else grapheme);
            }
        }
    }
    try output.appendSlice(allocator, "\x1b[0m");
}

pub fn fullRedraw(allocator: std.mem.Allocator, next: *const frame.Frame, output: *Buffer) !void {
    try output.appendSlice(allocator, "\x1b[2J");
    for (0..next.height) |y| {
        try cursor(allocator, output, 0, y);
        var active_style: ?frame.Style = null;
        for (0..next.width) |x| {
            const cell = next.cell(x, y).*;
            if (cell.kind == .wide_tail) continue;
            if (active_style == null or !std.meta.eql(active_style.?, cell.style)) {
                try output.appendSlice(allocator, "\x1b[0m");
                try style(allocator, output, cell.style);
                active_style = cell.style;
            }
            const grapheme = next.grapheme(cell);
            try output.appendSlice(allocator, if (grapheme.len == 0) " " else grapheme);
        }
    }
    try output.appendSlice(allocator, "\x1b[0m");
}

fn cursor(allocator: std.mem.Allocator, output: *Buffer, x: usize, y: usize) !void {
    try appendFmt(allocator, output, "\x1b[{d};{d}H", .{ y + 1, x + 1 });
}

fn style(allocator: std.mem.Allocator, output: *Buffer, value: frame.Style) !void {
    if (value.bold) try output.appendSlice(allocator, "\x1b[1m");
    if (value.dim) try output.appendSlice(allocator, "\x1b[2m");
    if (value.italic) try output.appendSlice(allocator, "\x1b[3m");
    if (value.underline != .none) try output.appendSlice(allocator, "\x1b[4m");
    if (value.inverse) try output.appendSlice(allocator, "\x1b[7m");
    if (value.invisible) try output.appendSlice(allocator, "\x1b[8m");
    if (value.strikethrough) try output.appendSlice(allocator, "\x1b[9m");
    try color(allocator, output, value.foreground, true);
    try color(allocator, output, value.background, false);
}

fn color(allocator: std.mem.Allocator, output: *Buffer, value: frame.Color, foreground: bool) !void {
    switch (value) {
        .default => {},
        .ansi => |index| {
            const base: u8 = if (foreground) 30 else 40;
            const bright: u8 = if (foreground) 90 else 100;
            const code = if (index < 8) base + @as(u8, index) else bright + @as(u8, index - 8);
            try appendFmt(allocator, output, "\x1b[{d}m", .{code});
        },
        .indexed => |index| try appendFmt(allocator, output, "\x1b[{d};5;{d}m", .{ if (foreground) @as(u8, 38) else @as(u8, 48), index }),
        .rgb => |rgb| try appendFmt(allocator, output, "\x1b[{d};2;{d};{d};{d}m", .{ if (foreground) @as(u8, 38) else @as(u8, 48), rgb.r, rgb.g, rgb.b }),
    }
}

fn appendFmt(allocator: std.mem.Allocator, output: *Buffer, comptime format: []const u8, args: anytype) !void {
    var temporary: [96]u8 = undefined;
    const result = try std.fmt.bufPrint(&temporary, format, args);
    try output.appendSlice(allocator, result);
}

test "style is emitted once for a contiguous changed run" {
    var previous = try frame.Frame.init(std.testing.allocator, 2, 1);
    defer previous.deinit();
    var next = try frame.Frame.init(std.testing.allocator, 2, 1);
    defer next.deinit();
    const value = frame.Style{ .foreground = .{ .indexed = 238 } };
    try next.set(0, 0, "a", .text, value);
    try next.set(1, 0, "b", .text, value);
    var output: Buffer = .empty;
    defer output.deinit(std.testing.allocator);
    try present(std.testing.allocator, &previous, &next, &output);
    try std.testing.expectEqualStrings("\x1b[1;1H\x1b[0m\x1b[38;5;238mab\x1b[0m", output.items);
}

test "diff emits only changed cell with semantic indexed color" {
    var previous = try frame.Frame.init(std.testing.allocator, 2, 1);
    defer previous.deinit();
    var next = try frame.Frame.init(std.testing.allocator, 2, 1);
    defer next.deinit();
    try next.set(1, 0, "x", .text, .{ .foreground = .{ .indexed = 238 } });
    var output: Buffer = .empty;
    defer output.deinit(std.testing.allocator);
    try present(std.testing.allocator, &previous, &next, &output);
    try std.testing.expectEqualStrings("\x1b[1;2H\x1b[0m\x1b[38;5;238mx\x1b[0m", output.items);
}
