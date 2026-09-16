const std = @import("std");
const transport = @import("transport.zig");

const c = @cImport({
    @cInclude("transport_bridge.h");
    @cInclude("time.h");
    @cInclude("unistd.h");
});

/// The versioned, line-oriented live-session record. It deliberately avoids a
/// JSON compatibility contract; unknown future fields may be ignored by a
/// reader after it validates the required v1 keys.
pub const Record = struct {
    id: transport.SessionId,
    pid: c_int,
    created_unix_seconds: i64,
    window_count: usize,
    attached: bool,

    pub fn current(id: transport.SessionId, window_count: usize, attached: bool) Record {
        return .{
            .id = id,
            .pid = c.getpid(),
            .created_unix_seconds = c.time(null),
            .window_count = window_count,
            .attached = attached,
        };
    }

    pub fn format(self: Record, destination: []u8) ![]const u8 {
        return std.fmt.bufPrint(destination, "version=1\nid={s}\npid={d}\ncreated_unix_seconds={d}\nwindow_count={d}\nattached={d}\n", .{ self.id.slice(), self.pid, self.created_unix_seconds, self.window_count, @intFromBool(self.attached) });
    }
};

pub fn publish(path: [*:0]const u8, record: Record) !void {
    var bytes: [256]u8 = undefined;
    const content = try record.format(&bytes);
    var terminated: [257]u8 = undefined;
    @memcpy(terminated[0..content.len], content);
    terminated[content.len] = 0;
    if (!c.yam_registry_publish(path, &terminated)) return error.RegistryPublishFailed;
}

pub fn remove(path: [*:0]const u8) !void {
    if (!c.yam_registry_publish(path, null)) return error.RegistryRemoveFailed;
}

test "registry records are small versioned line-oriented metadata" {
    const id = transport.SessionId{ .bytes = "moss-7f4c91".* };
    const record = Record{ .id = id, .pid = 42, .created_unix_seconds = 1_700_000_000, .window_count = 2, .attached = true };
    var bytes: [256]u8 = undefined;
    const rendered = try record.format(&bytes);
    try std.testing.expectEqualStrings(
        "version=1\nid=moss-7f4c91\npid=42\ncreated_unix_seconds=1700000000\nwindow_count=2\nattached=1\n",
        rendered,
    );
}
