const std = @import("std");
const transport = @import("transport.zig");

const c = @cImport({
    @cDefine("_FORTIFY_SOURCE", "0");
    @cInclude("errno.h");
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

/// Finds the durable journal tail without imposing the event replay command's
/// bounded display buffer on daemon recovery. The C boundary also validates
/// that every stored sequence is contiguous.
pub fn lastEventSequence(path: [*:0]const u8) !u64 {
    var sequence: u64 = 0;
    if (!c.yam_state_last_event_sequence(path, &sequence)) return error.InvalidJournal;
    return sequence;
}

/// Removes one complete session event-state directory after normal delete or
/// last-window shutdown. The C boundary accepts only the configured yam root.
pub fn removeSession(events_path: [*:0]const u8) void {
    _ = c.yam_state_remove_session(events_path);
}

pub fn listCheckpoints(allocator: std.mem.Allocator) ![]transport.SessionId {
    var root: [512]u8 = undefined;
    if (!c.yam_state_root(&root, root.len)) return error.StatePathFailed;
    var names: [4096]u8 = undefined;
    if (!c.yam_state_list_checkpoints(&root, &names, names.len)) return error.CheckpointListFailed;
    const length = std.mem.indexOfScalar(u8, &names, 0) orelse return error.CheckpointListFailed;
    var ids: std.ArrayListUnmanaged(transport.SessionId) = .empty;
    errdefer ids.deinit(allocator);
    var lines = std.mem.splitScalar(u8, names[0..length], '\n');
    while (lines.next()) |line| if (transport.SessionId.parse(line)) |id| try ids.append(allocator, id) else |_| {};
    return ids.toOwnedSlice(allocator);
}

pub fn writeCheckpoint(path: [*:0]const u8, bytes: []const u8) !void {
    if (!c.yam_state_write_checkpoint(path, bytes.ptr, bytes.len)) return error.CheckpointWriteFailed;
}

pub const max_checkpoint_bytes = 4 * 1024 * 1024;
pub const max_journal_bytes = 16 * 1024 * 1024;

pub fn readCheckpoint(path: [*:0]const u8, allocator: std.mem.Allocator) ![]u8 {
    return readFile(path, allocator, max_checkpoint_bytes, error.CheckpointReadFailed, error.CheckpointTooLarge);
}

pub fn readEvents(path: [*:0]const u8, allocator: std.mem.Allocator) ![]u8 {
    return readFile(path, allocator, max_journal_bytes, error.JournalReadFailed, error.JournalTooLarge);
}

fn readFile(path: [*:0]const u8, allocator: std.mem.Allocator, max_bytes: usize, comptime read_error: anyerror, comptime too_large_error: anyerror) ![]u8 {
    const fd = c.yam_state_open_readonly(path);
    if (fd < 0) return read_error;
    defer _ = c.close(fd);
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    errdefer bytes.deinit(allocator);
    var chunk: [8192]u8 = undefined;
    while (true) {
        const count = c.read(fd, &chunk, chunk.len);
        if (count < 0) {
            if (c.yam_errno_is_eintr()) continue;
            return read_error;
        }
        if (count == 0) break;
        const length: usize = @intCast(count);
        if (length > max_bytes -| bytes.items.len) return too_large_error;
        try bytes.appendSlice(allocator, chunk[0..length]);
    }
    return bytes.toOwnedSlice(allocator);
}

test "durable journal tail rejects duplicate sequences" {
    const paths = try Paths.init(try transport.SessionId.generate());
    defer removeSession(paths.eventsPath().ptr);
    try appendEvent(paths.eventsPath().ptr, "1\tevent\n1\tevent\n", false);
    try std.testing.expectError(error.InvalidJournal, lastEventSequence(paths.eventsPath().ptr));
}

test "durability paths use a private state directory" {
    const paths = try Paths.init(.{ .bytes = "01a058a8-95d5-71eb-8b22-b41075c18284".* });
    try std.testing.expect(std.mem.endsWith(u8, paths.eventsPath(), "/01a058a8-95d5-71eb-8b22-b41075c18284/events.log"));
    try std.testing.expect(std.mem.endsWith(u8, paths.checkpointPath(), "/01a058a8-95d5-71eb-8b22-b41075c18284/checkpoint"));
}
