const std = @import("std");
const c = @import("c");

const template = "/tmp/yam-sock.XXXXXX";
const suffix = "/peer.sock";
const path_len = template.len + suffix.len;

/// Owns a private directory for one test endpoint. Close the listener first;
/// it owns the socket file.
pub const Path = struct {
    directory: [template.len:0]u8,
    socket: [path_len:0]u8,

    pub fn create() !Path {
        // Keep the prefix short instead of using potentially long TMPDIRs.
        // sun_path includes the terminator: 104 bytes on Darwin, 108 on Linux.
        comptime std.debug.assert(path_len < @sizeOf(@FieldType(std.c.sockaddr.un, "path")));
        var result: Path = .{ .directory = template.*, .socket = undefined };
        if (c.mkdtemp(&result.directory) == null) return error.TestSocketDirectoryFailed;
        @memcpy(result.socket[0..template.len], &result.directory);
        @memcpy(result.socket[template.len..path_len], suffix);
        result.socket[path_len] = 0;
        return result;
    }

    pub fn deinit(self: *Path) void {
        if (c.rmdir(&self.directory) != 0) @panic("could not remove test socket directory");
    }
};

test "test socket paths are distinct and cleaned up" {
    var first = try Path.create();
    defer first.deinit();
    var second = try Path.create();
    const distinct = !std.mem.eql(u8, &first.socket, &second.socket);
    second.deinit();
    try std.testing.expect(distinct);
    try std.testing.expectEqual(@as(c_int, -1), c.access(&second.directory, c.F_OK));
}
