const std = @import("std");
const transport = @import("transport.zig");

const c = @cImport({
    @cInclude("fcntl.h");
    @cInclude("transport_bridge.h");
    @cInclude("unistd.h");
});

/// Persistent per-session locations. Unlike registry.Paths these are beneath
/// XDG_STATE_HOME (with a private TMPDIR fallback), never XDG_RUNTIME_DIR.
pub const Paths = struct {
    root: [512]u8 = undefined,
    root_len: usize = 0,
    session: [512]u8 = undefined,
    session_len: usize = 0,
    events: [512]u8 = undefined,
    events_len: usize = 0,
    checkpoint: [512]u8 = undefined,
    checkpoint_len: usize = 0,

    pub fn init(id: transport.SessionId) !Paths {
        var value: Paths = .{};
        var terminated_id: [transport.SessionId.length + 1]u8 = undefined;
        @memcpy(terminated_id[0..transport.SessionId.length], id.slice());
        terminated_id[transport.SessionId.length] = 0;
        if (!c.yam_state_paths(&terminated_id, &value.root, value.root.len, &value.session, value.session.len, &value.events, value.events.len, &value.checkpoint, value.checkpoint.len)) return error.StatePathFailed;
        value.root_len = std.mem.indexOfScalar(u8, &value.root, 0) orelse return error.StatePathFailed;
        value.session_len = std.mem.indexOfScalar(u8, &value.session, 0) orelse return error.StatePathFailed;
        value.events_len = std.mem.indexOfScalar(u8, &value.events, 0) orelse return error.StatePathFailed;
        value.checkpoint_len = std.mem.indexOfScalar(u8, &value.checkpoint, 0) orelse return error.StatePathFailed;
        return value;
    }

    pub fn eventsPath(self: *const Paths) [:0]const u8 {
        return self.events[0..self.events_len :0];
    }

    pub fn checkpointPath(self: *const Paths) [:0]const u8 {
        return self.checkpoint[0..self.checkpoint_len :0];
    }
};

/// Appends exactly one complete serialized canonical event. `fsync` is opt-in
/// for the future strict-durability policy; normal interactive operation uses
/// the kernel's ordered append semantics.
pub fn appendEvent(path: [*:0]const u8, bytes: []const u8, strict: bool) !void {
    if (!c.yam_state_append(path, bytes.ptr, bytes.len, strict)) return error.JournalAppendFailed;
}

/// Removes one complete session event-state directory after normal delete or
/// last-window shutdown. The C boundary accepts only the configured Yam root.
pub fn removeSession(events_path: [*:0]const u8) void {
    _ = c.yam_state_remove_session(events_path);
}

pub fn readEvents(path: [*:0]const u8, destination: []u8) ![]const u8 {
    const fd = c.open(path, c.O_RDONLY);
    if (fd < 0) return error.JournalReadFailed;
    defer _ = c.close(fd);
    const count = c.read(fd, destination.ptr, destination.len);
    if (count < 0) return error.JournalReadFailed;
    if (@as(usize, @intCast(count)) == destination.len) return error.JournalTooLarge;
    return destination[0..@intCast(count)];
}

test "durability paths use a private state directory" {
    const paths = try Paths.init(.{ .bytes = "2026-08-31T16-30-38-549Z_01a058a8-95d5-71eb-8b22-b41075c18284".* });
    try std.testing.expect(std.mem.endsWith(u8, paths.eventsPath(), "/2026-08-31T16-30-38-549Z_01a058a8-95d5-71eb-8b22-b41075c18284/events.log"));
    try std.testing.expect(std.mem.endsWith(u8, paths.checkpointPath(), "/2026-08-31T16-30-38-549Z_01a058a8-95d5-71eb-8b22-b41075c18284/checkpoint"));
}
