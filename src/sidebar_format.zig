const std = @import("std");

pub const default_source = "#{window_index} #{window_name}";
pub const default = Format.parse(default_source) orelse unreachable;

pub const Values = struct {
    window_index: u16,
    window_name: []const u8,
    pane_count: u16,
    active_pane_id: ?u32,
};

const Field = enum { window_index, window_name, pane_count, active_pane_id };

pub const Format = struct {
    pub const max_source_bytes = 128;
    pub const max_fields = 12;

    const Substitution = struct { start: u8, end: u8, field: Field };
    source: [max_source_bytes]u8 = @splat(0),
    source_len: u8 = 0,
    substitutions: [max_fields]Substitution = undefined,
    field_count: u8 = 0,

    /// Keep literal spans in the original bytes. Validate once when loading
    /// config so rendering only walks the recorded substitutions.
    pub fn parse(source: []const u8) ?Format {
        if (source.len == 0 or source.len > max_source_bytes) return null;
        const utf8 = std.unicode.Utf8View.init(source) catch return null;
        var chars = utf8.iterator();
        while (chars.nextCodepoint()) |cp| {
            if (cp < 32 or (cp >= 127 and cp <= 159)) return null;
        }
        var result: Format = .{};
        @memcpy(result.source[0..source.len], source);
        result.source_len = @intCast(source.len);
        var cursor: usize = 0;
        while (std.mem.indexOf(u8, source[cursor..], "#{")) |relative| {
            const start = cursor + relative;
            const name_start = start + 2;
            const close = name_start + (std.mem.indexOfScalar(u8, source[name_start..], '}') orelse return null);
            const field = std.meta.stringToEnum(Field, source[name_start..close]) orelse return null;
            if (result.field_count == max_fields) return null;
            cursor = close + 1;
            result.substitutions[result.field_count] = .{ .start = @intCast(start), .end = @intCast(cursor), .field = field };
            result.field_count += 1;
        }
        return result;
    }

    pub fn expand(self: *const Format, values: Values, buffer: []u8) ![]const u8 {
        var writer = std.Io.Writer.fixed(buffer);
        var cursor: usize = 0;
        for (self.substitutions[0..self.field_count]) |part| {
            try writer.writeAll(self.source[cursor..part.start]);
            switch (part.field) {
                .window_index => try writer.print("{d}", .{values.window_index}),
                .window_name => try writer.writeAll(values.window_name),
                .pane_count => try writer.print("{d}", .{values.pane_count}),
                .active_pane_id => if (values.active_pane_id) |id| try writer.print("{d}", .{id}) else try writer.writeAll("-"),
            }
            cursor = part.end;
        }
        try writer.writeAll(self.source[cursor..self.source_len]);
        return writer.buffered();
    }
};

test "sidebar substitutions expand in order and do not interpret window names" {
    const format = Format.parse("◦ #{window_name} [#{pane_count}] p#{active_pane_id} (#{window_index})") orelse unreachable;
    var buffer: [128]u8 = undefined;
    var values: Values = .{ .window_index = 3, .window_name = "#{pane_count}", .pane_count = 2, .active_pane_id = 17 };
    try std.testing.expectEqualStrings("◦ #{pane_count} [2] p17 (3)", try format.expand(values, &buffer));
    values.active_pane_id = null;
    try std.testing.expectEqualStrings("◦ #{pane_count} [2] p- (3)", try format.expand(values, &buffer));
    try std.testing.expectEqualStrings("3 #{pane_count}", try default.expand(values, &buffer));
}

test "sidebar format rejects invalid fields, controls, and oversized source" {
    for ([_][]const u8{ "", "#{unknown}", "#{window_name", "a\x1b[31m", "a\u{0085}", "\xff" }) |source| {
        try std.testing.expect(Format.parse(source) == null);
    }
    const oversized: [Format.max_source_bytes + 1]u8 = @splat('a');
    try std.testing.expect(Format.parse(&oversized) == null);
}
