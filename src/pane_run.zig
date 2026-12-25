//! Wire fields for an explicitly targeted direct PTY launch. The NUL-delimited
//! strings borrow the frame, including their terminators, for execve.
const std = @import("std");
const pane = @import("pane.zig");

pub const max_args = 128;
pub const max_bytes = 16 * 1024;
pub const Argv = [:null]const ?[*:0]const u8;

pub const Request = struct {
    beside: pane.LiveRef,
    cwd: ?[:0]const u8,
    args: [max_args:null]?[*:0]const u8 = @splat(null),
    len: usize = 0,

    pub fn argv(self: *const Request) Argv {
        return self.args[0..self.len :null];
    }

    pub fn decode(bytes: []const u8) !Request {
        if (bytes.len > max_bytes) return error.InvalidRun;
        var fields: Fields = .{ .rest = bytes };
        const ref = try fields.next();
        const cwd = try fields.next();
        if (cwd.len != 0 and cwd[0] != '/') return error.InvalidRun;
        var result: Request = .{ .beside = try pane.LiveRef.parse(ref), .cwd = if (cwd.len == 0) null else cwd };
        while (fields.rest.len != 0) {
            if (result.len == max_args) return error.InvalidRun;
            const arg = try fields.next();
            if (result.len == 0 and (arg.len == 0 or arg[0] != '/')) return error.InvalidRun;
            result.args[result.len] = arg.ptr;
            result.len += 1;
        }
        if (result.len == 0) return error.InvalidRun;
        return result;
    }
};

const Fields = struct {
    rest: []const u8,

    fn next(self: *Fields) ![:0]const u8 {
        const end = std.mem.indexOfScalar(u8, self.rest, 0) orelse return error.InvalidRun;
        const field = self.rest[0..end :0];
        self.rest = self.rest[end + 1 ..];
        return field;
    }
};

pub fn appendField(list: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, field: []const u8) !void {
    if (field.len >= max_bytes -| list.items.len or std.mem.indexOfScalar(u8, field, 0) != null) return error.InvalidRun;
    try list.ensureUnusedCapacity(allocator, field.len + 1);
    list.appendSliceAssumeCapacity(field);
    list.appendAssumeCapacity(0);
}

test "direct launch preserves empty, whitespace, and shell metacharacter arguments" {
    const ref = "01a058a8-95d5-71eb-8b22-b41075c18284\x00";
    const launch = try Request.decode(ref ++ "/tmp work\x00/bin/echo\x00\x00x y;*\x00");
    try std.testing.expectEqualStrings("/tmp work", launch.cwd.?);
    try std.testing.expectEqual(@as(usize, 3), launch.argv().len);
    try std.testing.expectEqualStrings("", std.mem.span(launch.argv()[1].?));
    try std.testing.expectEqualStrings("x y;*", std.mem.span(launch.argv()[2].?));
    try std.testing.expectError(error.InvalidRun, Request.decode(ref ++ "\x00echo\x00"));
    try std.testing.expectError(error.InvalidRun, Request.decode(ref ++ "\x00/bin/echo"));
    try std.testing.expectError(error.InvalidRun, Request.decode(ref ++ "relative\x00/bin/echo\x00"));
}
