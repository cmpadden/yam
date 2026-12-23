//! Clip modal labels at cell boundaries using the same Unicode tables as panes.
const std = @import("std");
const c = @import("c");
const frame = @import("frame.zig");

/// Modal fields are bounded (window names, pane titles, diagnostics). Picker
/// input is printable ASCII and is sliced to its visible suffix separately.
pub fn draw(target: *frame.Frame, start: usize, y: usize, end: usize, text: []const u8, style: frame.Style) !void {
    const limit = @min(target.width, end);
    if (start >= limit) return;
    var points: [256]u32 = undefined;
    var offsets: [points.len + 1]usize = undefined;
    var count: usize = 0;
    var pos: usize = 0;
    while (pos < text.len and count < points.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[pos]) catch break;
        if (pos + len > text.len) break;
        const cp = std.unicode.utf8Decode(text[pos..][0..len]) catch break;
        // Never forward terminal controls in a title, even as part of a cluster.
        if (cp < 32 or (cp >= 127 and cp <= 159)) break;
        offsets[count] = pos;
        points[count] = cp;
        count += 1;
        pos += len;
    }
    offsets[count] = pos;
    var x = start;
    var i: usize = 0;
    while (i < count and x < limit) {
        var width: u8 = 0;
        const n = c.ghostty_unicode_grapheme_width(points[i..].ptr, count - i, &width);
        const cluster = text[offsets[i]..offsets[i + n]];
        i += n;
        if (width == 0) continue;
        if (x + width > limit) break;
        try target.set(x, y, cluster, .text, style);
        if (width == 2) try target.set(x + 1, y, "", .wide_tail, style);
        x += width;
    }
}

test "modal text clips between clusters, never inside wide cells or escape sequences" {
    var target = try frame.Frame.init(std.testing.allocator, 5, 1);
    defer target.deinit();
    try draw(&target, 0, 0, 4, "e\u{301}界界", .{});
    try std.testing.expectEqualStrings("e\u{301}", target.grapheme(target.cell(0, 0).*, 0));
    try std.testing.expectEqualStrings("界", target.grapheme(target.cell(1, 0).*, 0));
    try std.testing.expectEqual(frame.CellKind.wide_tail, target.cell(2, 0).kind);
    try std.testing.expectEqualStrings("", target.grapheme(target.cell(3, 0).*, 0));
    try draw(&target, 3, 0, 5, "a\x1b[2J", .{});
    try std.testing.expectEqualStrings("", target.grapheme(target.cell(4, 0).*, 0));
}
