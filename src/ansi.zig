const std = @import("std");
const frame = @import("frame.zig");

pub const Buffer = std.ArrayListUnmanaged(u8);
pub const clear_progress = "\x1b]9;4;0\x1b\\";

/// Serialize changed frame spans while retaining terminal style state across
/// cursor-separated runs. Transactions begin and end with default style and
/// no active hyperlink.
pub fn present(allocator: std.mem.Allocator, previous: *const frame.Frame, next: *const frame.Frame, output: *Buffer) !void {
    return presentRows(allocator, previous, next, null, output);
}

/// Compare and serialize only damaged rows. Wide glyph ownership expands a
/// changed run to include an adjacent lead/tail pair, ensuring replacement of
/// a formerly wide glyph also writes its newly independent trailing cell.
pub fn presentDamaged(allocator: std.mem.Allocator, previous: *const frame.Frame, next: *const frame.Frame, damage: *const frame.Damage, output: *Buffer) !void {
    std.debug.assert(damage.rows.len == next.height);
    return presentRows(allocator, previous, next, damage, output);
}

fn presentRows(allocator: std.mem.Allocator, previous: *const frame.Frame, next: *const frame.Frame, damage: ?*const frame.Damage, output: *Buffer) !void {
    std.debug.assert(previous.width == next.width and previous.height == next.height);
    var pen: Pen = .{};
    for (0..next.height) |y| {
        if (damage) |value| if (value.rows[y] == 0) continue;
        var x: usize = 0;
        while (x < next.width) {
            if (previous.cellEql(next, previous.cell(x, y).*, next.cell(x, y).*, y)) {
                x += 1;
                continue;
            }
            var start = x;
            if (start > 0 and (previous.cell(start, y).kind == .wide_tail or next.cell(start, y).kind == .wide_tail)) start -= 1;
            x += 1;
            while (x < next.width and !previous.cellEql(next, previous.cell(x, y).*, next.cell(x, y).*, y)) : (x += 1) {}
            if (x < next.width and (previous.cell(x, y).kind == .wide_tail or next.cell(x, y).kind == .wide_tail)) x += 1;
            try cursor(allocator, output, start, y);
            var column = start;
            while (column < x) : (column += 1) {
                try pen.writeCell(allocator, output, next, column, y);
            }
        }
    }
    try pen.finish(allocator, output);
}

/// Append an OSC 52 write to the terminal's clipboard. The payload is base64
/// encoded, so selected terminal text cannot terminate or alter the sequence.
pub fn clipboard(allocator: std.mem.Allocator, text: []const u8, output: *Buffer) !void {
    try output.appendSlice(allocator, "\x1b]52;c;");
    const encoded_length = std.base64.standard.Encoder.calcSize(text.len);
    const start = output.items.len;
    try output.resize(allocator, start + encoded_length);
    _ = std.base64.standard.Encoder.encode(output.items[start..], text);
    try output.append(allocator, '\x07');
}

pub const Title = struct {
    bytes: [256]u8 = undefined,
    len: usize = 0,

    /// OSC payloads may not contain terminal controls, even when they come
    /// from a valid template. Copy whole printable UTF-8 codepoints only.
    pub fn fromText(text: []const u8) Title {
        var result: Title = .{};
        if (!std.unicode.utf8ValidateSlice(text)) return result;
        result.len = copyOscText(&result.bytes, text, false);
        return result;
    }

    pub fn slice(self: *const Title) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn append(self: *const Title, allocator: std.mem.Allocator, output: *Buffer) !void {
        try output.appendSlice(allocator, "\x1b]2;");
        try output.appendSlice(allocator, self.slice());
        try output.appendSlice(allocator, "\x1b\\");
    }
};

fn copyOscText(out: []u8, text: []const u8, field: bool) usize {
    var len: usize = 0;
    var pos: usize = 0;
    while (pos < text.len) {
        const count = std.unicode.utf8ByteSequenceLength(text[pos]) catch break;
        if (count > text.len - pos) break;
        const bytes = text[pos..][0..count];
        const cp = std.unicode.utf8Decode(bytes) catch break;
        pos += count;
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) continue;
        if (count > out.len - len) break;
        @memcpy(out[len..][0..count], if (field and cp == ';') " " else bytes);
        len += count;
    }
    return len;
}

/// Encode bounded text as a fresh OSC 777, never forwarding the pane's bytes
/// as controls. Only the title is delimiter-sensitive.
pub fn desktopNotification(title: []const u8, body: []const u8, out: *[256]u8) ?[]const u8 {
    const prefix = "\x1b]777;notify;";
    const suffix = "\x1b\\";
    @memcpy(out[0..prefix.len], prefix);
    var pos = prefix.len;
    const title_len = copyOscText(out[pos..][0..64], title, true);
    pos += title_len;
    out[pos] = ';';
    pos += 1;
    const body_len = copyOscText(out[pos..][0..160], body, false);
    if (title_len == 0 and body_len == 0) return null;
    pos += body_len;
    @memcpy(out[pos..][0..suffix.len], suffix);
    return out[0 .. pos + suffix.len];
}

test "native notification sanitizes controls and title separators" {
    var out: [256]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b]777;notify;Build result;done; ok界\x1b\\", desktopNotification("Build;result\x07", "done;\x1b ok界\u{009c}\xe7", &out).?);
    try std.testing.expect(desktopNotification("\x07", "\x1b", &out) == null);
}

test "OSC title strips controls and bounds output without splitting UTF-8" {
    const title = Title.fromText("work\x07\x1b\\\u{009C}界");
    var output: Buffer = .empty;
    defer output.deinit(std.testing.allocator);
    try title.append(std.testing.allocator, &output);
    try std.testing.expectEqualStrings("\x1b]2;work\\界\x1b\\", output.items);
    const prefix: [255]u8 = @splat('x');
    const clipped = Title.fromText(prefix ++ "界");
    try std.testing.expectEqualStrings(&prefix, clipped.slice());
    const invalid = Title.fromText("\xff");
    try std.testing.expectEqualStrings("", invalid.slice());
}

pub fn fullRedraw(allocator: std.mem.Allocator, next: *const frame.Frame, output: *Buffer, mode: enum { clear_screen, preserve_images }) !void {
    try output.appendSlice(allocator, "\x1b[0m");
    // ED 2 also clears Kitty placements on terminals such as Ghostty.
    if (mode == .clear_screen) try output.appendSlice(allocator, "\x1b[2J");
    var pen: Pen = .{};
    for (0..next.height) |y| {
        try cursor(allocator, output, 0, y);
        for (0..next.width) |x| try pen.writeCell(allocator, output, next, x, y);
    }
    try pen.finish(allocator, output);
}

const Pen = struct {
    active_style: frame.Style = .{},
    active_uri: []const u8 = "",

    const close_link = "\x1b]8;;\x1b\\";

    fn writeCell(self: *Pen, allocator: std.mem.Allocator, output: *Buffer, next: *const frame.Frame, x: usize, y: usize) !void {
        const cell = next.cell(x, y).*;
        if (cell.kind == .wide_tail) return;
        if (!std.meta.eql(self.active_style, cell.style)) {
            try output.appendSlice(allocator, "\x1b[0m");
            try style(allocator, output, cell.style);
            self.active_style = cell.style;
        }
        const uri = next.hyperlink(cell, y);
        if (!std.mem.eql(u8, self.active_uri, uri)) {
            if (self.active_uri.len != 0) try output.appendSlice(allocator, close_link);
            if (uri.len != 0) {
                try output.appendSlice(allocator, "\x1b]8;;");
                try output.appendSlice(allocator, uri);
                try output.appendSlice(allocator, "\x1b\\");
            }
            self.active_uri = uri;
        }
        const grapheme = next.grapheme(cell, y);
        try output.appendSlice(allocator, if (grapheme.len == 0) " " else grapheme);
    }

    fn finish(self: *const Pen, allocator: std.mem.Allocator, output: *Buffer) !void {
        if (self.active_uri.len != 0) try output.appendSlice(allocator, close_link);
        if (!std.meta.eql(self.active_style, frame.Style{})) try output.appendSlice(allocator, "\x1b[0m");
    }
};

pub fn cursor(allocator: std.mem.Allocator, output: *Buffer, x: usize, y: usize) !void {
    try appendFmt(allocator, output, "\x1b[{d};{d}H", .{ y + 1, x + 1 });
}

fn style(allocator: std.mem.Allocator, output: *Buffer, value: frame.Style) !void {
    if (value.bold) try output.appendSlice(allocator, "\x1b[1m");
    if (value.dim) try output.appendSlice(allocator, "\x1b[2m");
    if (value.italic) try output.appendSlice(allocator, "\x1b[3m");
    switch (value.underline) {
        .none => {},
        .single => try output.appendSlice(allocator, "\x1b[4m"),
        .double => try output.appendSlice(allocator, "\x1b[4:2m"),
        .curly => try output.appendSlice(allocator, "\x1b[4:3m"),
        .dotted => try output.appendSlice(allocator, "\x1b[4:4m"),
        .dashed => try output.appendSlice(allocator, "\x1b[4:5m"),
    }
    if (value.inverse) try output.appendSlice(allocator, "\x1b[7m");
    if (value.invisible) try output.appendSlice(allocator, "\x1b[8m");
    if (value.strikethrough) try output.appendSlice(allocator, "\x1b[9m");
    try color(allocator, output, value.foreground, 38);
    try color(allocator, output, value.background, 48);
    if (value.underline != .none) try color(allocator, output, value.underline_color, 58);
}

fn color(allocator: std.mem.Allocator, output: *Buffer, value: frame.Color, extended_code: u8) !void {
    switch (value) {
        .default => {},
        .ansi => |index| {
            if (extended_code == 58) {
                try appendFmt(allocator, output, "\x1b[58;5;{d}m", .{index});
            } else {
                const base: u8 = if (extended_code == 38) 30 else 40;
                const bright: u8 = if (extended_code == 38) 90 else 100;
                const code = if (index < 8) base + @as(u8, index) else bright + @as(u8, index - 8);
                try appendFmt(allocator, output, "\x1b[{d}m", .{code});
            }
        },
        .indexed => |index| try appendFmt(allocator, output, "\x1b[{d};5;{d}m", .{ extended_code, index }),
        .rgb => |rgb| try appendFmt(allocator, output, "\x1b[{d};2;{d};{d};{d}m", .{ extended_code, rgb.r, rgb.g, rgb.b }),
    }
}

fn appendFmt(allocator: std.mem.Allocator, output: *Buffer, comptime format: []const u8, args: anytype) !void {
    var temporary: [96]u8 = undefined;
    const result = try std.fmt.bufPrint(&temporary, format, args);
    try output.appendSlice(allocator, result);
}

test "clipboard emits an OSC 52 sequence" {
    var output: Buffer = .empty;
    defer output.deinit(std.testing.allocator);

    try clipboard(std.testing.allocator, "hello", &output);

    try std.testing.expectEqualStrings("\x1b]52;c;aGVsbG8=\x07", output.items);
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

test "damaged diff ignores changes outside marked rows" {
    var previous = try frame.Frame.init(std.testing.allocator, 2, 2);
    defer previous.deinit();
    var next = try frame.Frame.init(std.testing.allocator, 2, 2);
    defer next.deinit();
    try next.set(0, 1, "x", .text, .{});
    var damage = try frame.Damage.init(std.testing.allocator, 2);
    defer damage.deinit();
    damage.mark(0);
    var output: Buffer = .empty;
    defer output.deinit(std.testing.allocator);

    try presentDamaged(std.testing.allocator, &previous, &next, &damage, &output);
    try std.testing.expectEqual(@as(usize, 0), output.items.len);
}

test "replacing a wide glyph emits its newly independent tail" {
    var previous = try frame.Frame.init(std.testing.allocator, 2, 1);
    defer previous.deinit();
    var next = try frame.Frame.init(std.testing.allocator, 2, 1);
    defer next.deinit();
    try previous.set(0, 0, "界", .text, .{});
    try previous.set(1, 0, "", .wide_tail, .{});
    try next.set(0, 0, "x", .text, .{});
    var output: Buffer = .empty;
    defer output.deinit(std.testing.allocator);

    try present(std.testing.allocator, &previous, &next, &output);
    try std.testing.expectEqualStrings("\x1b[1;1Hx ", output.items);
}

test "diff preserves styled underline variants and color" {
    var previous = try frame.Frame.init(std.testing.allocator, 1, 1);
    defer previous.deinit();
    var next = try frame.Frame.init(std.testing.allocator, 1, 1);
    defer next.deinit();
    try next.set(0, 0, "x", .text, .{ .underline = .curly, .underline_color = .{ .indexed = 14 } });
    var output: Buffer = .empty;
    defer output.deinit(std.testing.allocator);

    try present(std.testing.allocator, &previous, &next, &output);
    try std.testing.expectEqualStrings("\x1b[1;1H\x1b[0m\x1b[4:3m\x1b[58;5;14mx\x1b[0m", output.items);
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
