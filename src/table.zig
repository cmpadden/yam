const std = @import("std");

pub const Alignment = enum { left, right };
pub const MaxColumns = 8;

/// A small ASCII table formatter for Yam's human-facing reports. It measures
/// byte width deliberately: current report fields are ASCII IDs, timestamps,
/// and event names. Add terminal-cell-width handling before using arbitrary
/// Unicode values here.
pub const Table = struct {
    allocator: std.mem.Allocator,
    columns: usize,
    alignments: [MaxColumns]Alignment = [_]Alignment{.left} ** MaxColumns,
    widths: [MaxColumns]usize = [_]usize{0} ** MaxColumns,
    cells: std.ArrayListUnmanaged(Cell) = .empty,
    storage: std.ArrayListUnmanaged(u8) = .empty,

    const Cell = struct { start: usize, len: usize };

    pub fn init(allocator: std.mem.Allocator, headers: []const []const u8, alignments: []const Alignment) !Table {
        if (headers.len == 0 or headers.len > MaxColumns or alignments.len != headers.len) return error.InvalidTableShape;
        var value = Table{ .allocator = allocator, .columns = headers.len };
        @memcpy(value.alignments[0..alignments.len], alignments);
        errdefer value.deinit();
        try value.addRow(headers);
        return value;
    }

    pub fn deinit(self: *Table) void {
        self.cells.deinit(self.allocator);
        self.storage.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn addRow(self: *Table, values: []const []const u8) !void {
        if (values.len != self.columns) return error.InvalidTableShape;
        for (values, 0..) |value, column| {
            const start = self.storage.items.len;
            try self.storage.appendSlice(self.allocator, value);
            try self.cells.append(self.allocator, .{ .start = start, .len = value.len });
            self.widths[column] = @max(self.widths[column], value.len);
        }
    }

    pub fn write(self: *const Table, output: *std.ArrayListUnmanaged(u8)) !void {
        const rows = self.cells.items.len / self.columns;
        for (0..rows) |row| {
            for (0..self.columns) |column| {
                if (column != 0) try output.appendSlice(self.allocator, "  ");
                const cell = self.cells.items[row * self.columns + column];
                const value = self.storage.items[cell.start..][0..cell.len];
                const padding = self.widths[column] - value.len;
                if (self.alignments[column] == .right) try appendSpaces(output, self.allocator, padding);
                try output.appendSlice(self.allocator, value);
                if (self.alignments[column] == .left) try appendSpaces(output, self.allocator, padding);
            }
            try output.append(self.allocator, '\n');
        }
    }
};

fn appendSpaces(output: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, count: usize) !void {
    for (0..count) |_| try output.append(allocator, ' ');
}

test "table aligns numeric and textual columns" {
    var table = try Table.init(std.testing.allocator, &.{ "ID", "WINDOWS" }, &.{ .left, .right });
    defer table.deinit();
    try table.addRow(&.{ "short", "12" });
    try table.addRow(&.{ "longer-id", "1" });
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    try table.write(&bytes);
    try std.testing.expectEqualStrings("ID         WINDOWS\nshort           12\nlonger-id        1\n", bytes.items);
}
