const std = @import("std");
const transport = @import("transport.zig");
const codec = @import("journal_codec.zig");

const c = @cImport({
    @cDefine("_FORTIFY_SOURCE", "0");
    @cInclude("errno.h");
    @cInclude("fcntl.h");
    @cInclude("transport_bridge.h");
    @cInclude("unistd.h");
});

pub const TestFailure = enum(c_int) {
    none = 0,
    partial_append = 1,
    append_sync = 2,
    append_directory_sync = 3,
    checkpoint_before_rename = 4,
    checkpoint_after_rename = 5,
    cleanup_after_checkpoint = 6,
};

pub fn injectTestFailure(stage: TestFailure) void {
    if (!@import("builtin").is_test) @compileError("storage fault injection is test-only");
    c.yam_test_state_failure(@intFromEnum(stage));
}

/// Persistent per-session locations beneath ~/.yam/sessions, separate from
/// the ephemeral XDG_RUNTIME_DIR socket/registry entries.
pub const Paths = struct {
    root: [512]u8 = undefined,
    root_len: usize = 0,
    session: [512]u8 = undefined,
    session_len: usize = 0,
    events: [512]u8 = undefined,
    events_len: usize = 0,
    checkpoint: [512]u8 = undefined,
    checkpoint_len: usize = 0,
    owner: [512]u8 = undefined,
    owner_len: usize = 0,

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
        value.owner_len = (try std.fmt.bufPrintZ(&value.owner, "{s}/owner.lock", .{value.session[0..value.session_len]})).len;
        return value;
    }

    pub fn eventsPath(self: *const Paths) [:0]const u8 {
        return self.events[0..self.events_len :0];
    }

    pub fn ownerPath(self: *const Paths) [:0]const u8 {
        return self.owner[0..self.owner_len :0];
    }

    pub fn checkpointPath(self: *const Paths) [:0]const u8 {
        return self.checkpoint[0..self.checkpoint_len :0];
    }
};

/// Appends one complete serialized transaction. Mux transactions request
/// file/directory sync before publication; input bookkeeping stays buffered.
pub const Owner = struct {
    fd: c_int,
    pub fn acquire(path: [*:0]const u8) !Owner {
        const fd = c.yam_state_lock_owner(path);
        if (fd == -2) return error.SessionAlreadyLive;
        if (fd < 0) return error.OwnerLockFailed;
        return .{ .fd = fd };
    }
    pub fn take(self: *Owner) Owner {
        const value = self.*;
        self.fd = -1;
        return value;
    }
    pub fn deinit(self: *Owner) void {
        if (self.fd >= 0) _ = c.close(self.fd);
        self.fd = -1;
    }
};

pub fn createJournal(path: [*:0]const u8) !void {
    const result = c.yam_state_create_journal(path);
    if (result == 2) return error.JournalAlreadyExists;
    if (result != 1) return error.JournalAppendFailed;
}

pub fn appendEvent(path: [*:0]const u8, bytes: []const u8, strict: bool) !void {
    return appendTransaction(path, bytes, strict, false);
}

/// History is retained up to a hard bound, never silently rotated away. A
/// reserved final-transaction budget permits orderly deletion at exhaustion.
pub fn appendTransaction(path: [*:0]const u8, bytes: []const u8, strict: bool, deleting: bool) !void {
    const limit: u64 = if (deleting) max_journal_bytes else max_journal_bytes - codec.max_transaction_bytes;
    const result = c.yam_state_append(path, bytes.ptr, bytes.len, strict, limit);
    if (result == 2) return error.JournalLimitReached;
    if (result != 1) return error.JournalAppendFailed;
}

/// Validates complete schemas and contiguous transaction framing without
/// loading the journal into memory or imposing the CLI's display-file limit.
pub fn lastEventSequence(path: [*:0]const u8) !u64 {
    return (try scanJournal(path, false, null)).sequence;
}

pub const RecoveredTail = struct {
    sequence: u64,
    truncated_bytes: u64,
    requests: @import("request_receipt.zig").Cache = .{},
};

/// Must run with exclusive daemon ownership before appending. A torn final
/// batch is uncommitted; complete corrupt records are never silently discarded.
pub fn recoverEventSequence(path: [*:0]const u8) !RecoveredTail {
    return scanJournal(path, true, null);
}

pub const Replay = struct {
    after: u64,
    context: *anyopaque,
    apply: *const fn (*anyopaque, []const codec.Event) anyerror!void,
};

/// Reuses recovery validation and delivers only whole committed transactions.
/// Callers restore into unpublished state and discard it if any callback fails.
pub fn replayEvents(path: [*:0]const u8, replay: Replay) !void {
    _ = try scanJournal(path, false, replay);
}

fn scanJournal(path: [*:0]const u8, repair: bool, replay: ?Replay) !RecoveredTail {
    const fd = if (repair) c.yam_state_open_recovery(path) else c.yam_state_open_readonly(path);
    if (fd < 0) return error.InvalidJournal;
    defer _ = c.close(fd);
    var file_size: u64 = 0;
    if (!c.yam_state_file_size(fd, &file_size)) return error.InvalidJournal;
    if (file_size > max_journal_bytes) return error.JournalTooLarge;
    var input: [4096]u8 = undefined;
    var line: [codec.max_transaction_bytes]u8 = undefined;
    var length: usize = 0;
    var offset: u64 = 0;
    var committed_offset: u64 = 0;
    var previous: u64 = 0;
    var committed_sequence: u64 = 0;
    var batch_count: u8 = 0;
    var batch_next: u8 = 0;
    var pending: [codec.max_batch_events]codec.Event = undefined;
    var watermark_found = replay == null or replay.?.after == 0;
    var requests: @import("request_receipt.zig").Cache = .{};
    while (true) {
        const count = c.read(fd, &input, input.len);
        if (count < 0) {
            if (c.yam_errno_is_eintr()) continue;
            return error.InvalidJournal;
        }
        if (count == 0) break;
        for (input[0..@intCast(count)]) |byte| {
            if (length == line.len) return error.InvalidJournal;
            line[length] = byte;
            length += 1;
            offset += 1;
            if (byte != '\n') continue;
            const transaction = try codec.decodeTransaction(line[0..length]);
            if (line[0] == '{' and batch_count != 0) return error.InvalidJournal;
            for (transaction.events[0..transaction.count]) |event| {
                if (previous == 0 and event.sequence != 1) return error.InvalidJournal;
                if (previous != 0 and (previous == std.math.maxInt(u64) or event.sequence != previous + 1)) return error.InvalidJournal;
                if (batch_count == 0) {
                    if (event.batch_index != 0) return error.InvalidJournal;
                    batch_count = event.batch_count;
                    batch_next = 0;
                }
                if (event.batch_count != batch_count or event.batch_index != batch_next) return error.InvalidJournal;
                pending[batch_next] = event;
                batch_next += 1;
                previous = event.sequence;
                if (batch_next == batch_count) {
                    committed_offset = offset;
                    committed_sequence = previous;
                    if (replay) |visitor| {
                        if (previous == visitor.after) watermark_found = true;
                        if (previous > visitor.after) {
                            if (!watermark_found) return error.InvalidCheckpointWatermark;
                            try visitor.apply(visitor.context, pending[0..batch_count]);
                        }
                    }
                    batch_count = 0;
                }
            }
            if (transaction.receipt) |receipt| try requests.remember(receipt, transaction.events[transaction.count - 1].sequence);
            length = 0;
        }
    }
    const discarded = offset - committed_offset;
    if (discarded != 0) {
        if (!repair or !c.yam_state_truncate_recovery(fd, committed_offset)) return error.InvalidJournal;
    }
    if (!repair and committed_sequence == 0) return error.InvalidJournal;
    if (!watermark_found) return error.InvalidCheckpointWatermark;
    return .{ .sequence = committed_sequence, .truncated_bytes = discarded, .requests = requests };
}

/// Production cleanup is fallible: remove and sync the checkpoint entry point
/// before its journal, then sync directory removal. Retrying is idempotent.
pub fn removeSessionChecked(events_path: [*:0]const u8) !void {
    if (!c.yam_state_remove_session(events_path)) return error.SessionCleanupFailed;
}

/// Best-effort test teardown only. Production uses the checked operation.
pub fn removeSession(events_path: [*:0]const u8) void {
    removeSessionChecked(events_path) catch {};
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

pub fn syncJournal(path: [*:0]const u8) !void {
    if (!c.yam_state_sync(path)) return error.JournalSyncFailed;
}

pub fn writeCheckpoint(path: [*:0]const u8, bytes: []const u8) !void {
    if (!c.yam_state_write_checkpoint(path, bytes.ptr, bytes.len)) return error.CheckpointWriteFailed;
}

pub const max_checkpoint_bytes = 4 * 1024 * 1024;
pub const max_journal_bytes = 16 * 1024 * 1024;

pub fn hasJournal(path: [*:0]const u8) bool {
    const fd = c.yam_state_open_readonly(path);
    if (fd < 0) return false;
    return c.close(fd) == 0;
}

pub fn checkpointMissing(path: [*:0]const u8) bool {
    return c.yam_state_missing(path);
}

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

test "checkpoint faults distinguish old state from uncertain replaced state" {
    const paths = try Paths.init(try transport.SessionId.generate());
    defer removeSession(paths.eventsPath().ptr);
    try writeCheckpoint(paths.checkpointPath().ptr, "old");
    injectTestFailure(.checkpoint_before_rename);
    defer injectTestFailure(.none);
    try std.testing.expectError(error.CheckpointWriteFailed, writeCheckpoint(paths.checkpointPath().ptr, "new"));
    const old = try readCheckpoint(paths.checkpointPath().ptr, std.testing.allocator);
    defer std.testing.allocator.free(old);
    try std.testing.expectEqualStrings("old", old);
    injectTestFailure(.checkpoint_after_rename);
    try std.testing.expectError(error.CheckpointWriteFailed, writeCheckpoint(paths.checkpointPath().ptr, "new"));
    const replaced = try readCheckpoint(paths.checkpointPath().ptr, std.testing.allocator);
    defer std.testing.allocator.free(replaced);
    try std.testing.expectEqualStrings("new", replaced);
    try writeCheckpoint(paths.checkpointPath().ptr, "retry");
}

test "partial cleanup durably removes restore entry point before journal and is retryable" {
    const paths = try Paths.init(try transport.SessionId.generate());
    defer removeSession(paths.eventsPath().ptr);
    try writeCheckpoint(paths.checkpointPath().ptr, "saved");
    const event = "1\t1\t0\t0\tsession_created\tnull\tnull\t-\n";
    try appendEvent(paths.eventsPath().ptr, event, true);
    injectTestFailure(.cleanup_after_checkpoint);
    defer injectTestFailure(.none);
    try std.testing.expectError(error.SessionCleanupFailed, removeSessionChecked(paths.eventsPath().ptr));
    try std.testing.expectError(error.CheckpointReadFailed, readCheckpoint(paths.checkpointPath().ptr, std.testing.allocator));
    const retained = try readEvents(paths.eventsPath().ptr, std.testing.allocator);
    defer std.testing.allocator.free(retained);
    try std.testing.expectEqualStrings(event, retained);
    try removeSessionChecked(paths.eventsPath().ptr);
    try removeSessionChecked(paths.eventsPath().ptr);
}

test "history capacity refuses writes without poisoning the deletion budget" {
    const paths = try Paths.init(try transport.SessionId.generate());
    defer removeSession(paths.eventsPath().ptr);
    try appendEvent(paths.eventsPath().ptr, "", false);
    const fd = c.yam_state_open_recovery(paths.eventsPath().ptr);
    try std.testing.expect(fd >= 0);
    defer _ = c.close(fd);
    try std.testing.expect(c.yam_state_truncate_recovery(fd, max_journal_bytes - codec.max_transaction_bytes));
    try std.testing.expectError(error.JournalLimitReached, appendEvent(paths.eventsPath().ptr, "x", true));
    try appendTransaction(paths.eventsPath().ptr, "delete\n", true, true);
    var size: u64 = 0;
    try std.testing.expect(c.yam_state_file_size(fd, &size));
    try std.testing.expectEqual(@as(u64, max_journal_bytes - codec.max_transaction_bytes + 7), size);
    try std.testing.expectError(error.JournalTooLarge, blk: {
        try std.testing.expect(c.yam_state_truncate_recovery(fd, max_journal_bytes + 1));
        break :blk recoverEventSequence(paths.eventsPath().ptr);
    });
}

test "invalid complete receipt history is rejected before any tail repair" {
    const paths = try Paths.init(try transport.SessionId.generate());
    defer removeSession(paths.eventsPath().ptr);
    const receipt: codec.Receipt = .{ .request = .{ .id = [_]u8{1} ** 16, .base_sequence = 1 }, .digest = [_]u8{2} ** 32, .outcome = .{ .operation = 1, .window_id = 0, .pane_id = 1 } };
    var buffer: [codec.max_transaction_bytes]u8 = undefined;
    for ([_]u64{ 1, 2 }) |sequence| {
        const event: codec.Event = .{ .sequence = sequence, .monotonic_ns = 0, .wall_seconds = 0, .kind = .request_recorded };
        try appendEvent(paths.eventsPath().ptr, try codec.encodeCommit(&.{event}, receipt, &buffer), false);
    }
    try appendEvent(paths.eventsPath().ptr, "{", false);
    const before = try readEvents(paths.eventsPath().ptr, std.testing.allocator);
    defer std.testing.allocator.free(before);
    try std.testing.expectError(error.InvalidRequestReceipt, recoverEventSequence(paths.eventsPath().ptr));
    const after = try readEvents(paths.eventsPath().ptr, std.testing.allocator);
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "durable journal tail rejects duplicate sequences" {
    const paths = try Paths.init(try transport.SessionId.generate());
    defer removeSession(paths.eventsPath().ptr);
    try appendEvent(paths.eventsPath().ptr, "1\t1\t0\t0\tsession_created\tnull\tnull\t-\n1\t1\t0\t0\tsession_created\tnull\tnull\t-\n", false);
    try std.testing.expectError(error.InvalidJournal, lastEventSequence(paths.eventsPath().ptr));
}

test "recovery discards every torn position of a bounded final record" {
    const paths = try Paths.init(try transport.SessionId.generate());
    defer removeSession(paths.eventsPath().ptr);
    const prefix = "1\t1\t0\t0\tsession_created\tnull\tnull\t-\n";
    const next = "2\t1\t0\t0\tclient_attached\tnull\tnull\t-\n";
    try appendEvent(paths.eventsPath().ptr, prefix, false);
    for (1..next.len) |length| {
        try appendEvent(paths.eventsPath().ptr, next[0..length], false);
        try std.testing.expectError(error.InvalidJournal, lastEventSequence(paths.eventsPath().ptr));
        const recovered = try recoverEventSequence(paths.eventsPath().ptr);
        try std.testing.expectEqual(@as(u64, 1), recovered.sequence);
        try std.testing.expectEqual(@as(u64, @intCast(length)), recovered.truncated_bytes);
        const bytes = try readEvents(paths.eventsPath().ptr, std.testing.allocator);
        defer std.testing.allocator.free(bytes);
        try std.testing.expectEqualStrings(prefix, bytes);
        const again = try recoverEventSequence(paths.eventsPath().ptr);
        try std.testing.expectEqual(@as(u64, 0), again.truncated_bytes);
    }
    try appendEvent(paths.eventsPath().ptr, next, false);
    try std.testing.expectEqual(@as(u64, 2), (try recoverEventSequence(paths.eventsPath().ptr)).sequence);
}

test "recovery preserves complete corrupt records" {
    const paths = try Paths.init(try transport.SessionId.generate());
    defer removeSession(paths.eventsPath().ptr);
    const corrupt = "1\t1\t0\t0\tsession_created\tnull\tnull\t-\n3\t1\t0\t0\tclient_attached\tnull\tnull\t-\n4\tpartial";
    try appendEvent(paths.eventsPath().ptr, corrupt, false);
    try std.testing.expectError(error.InvalidJournal, recoverEventSequence(paths.eventsPath().ptr));
    const bytes = try readEvents(paths.eventsPath().ptr, std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings(corrupt, bytes);
}

test "recovery discards every incomplete batch prefix including complete lines" {
    const prefix = "1\t1\t0\t0\tsession_created\tnull\tnull\t-\n";
    const batch = "2\t2\t0\t0\twindow_created\t0\tnull\tname:work\t0\t2\n" ++
        "3\t2\t0\t0\twindow_selected\t0\tnull\t-\t1\t2\n";
    const paths = try Paths.init(try transport.SessionId.generate());
    defer removeSession(paths.eventsPath().ptr);
    try appendEvent(paths.eventsPath().ptr, prefix, false);
    for (1..batch.len) |length| {
        try appendEvent(paths.eventsPath().ptr, batch[0..length], false);
        try std.testing.expectError(error.InvalidJournal, lastEventSequence(paths.eventsPath().ptr));
        const recovered = try recoverEventSequence(paths.eventsPath().ptr);
        try std.testing.expectEqual(@as(u64, 1), recovered.sequence);
        try std.testing.expectEqual(@as(u64, @intCast(length)), recovered.truncated_bytes);
        const bytes = try readEvents(paths.eventsPath().ptr, std.testing.allocator);
        defer std.testing.allocator.free(bytes);
        try std.testing.expectEqualStrings(prefix, bytes);
    }
    try appendEvent(paths.eventsPath().ptr, batch, false);
    try std.testing.expectEqual(@as(u64, 3), try lastEventSequence(paths.eventsPath().ptr));
}

test "JSONL recovery discards every torn transaction prefix after legacy data" {
    const paths = try Paths.init(try transport.SessionId.generate());
    defer removeSession(paths.eventsPath().ptr);
    const prefix = "1\t1\t0\t0\tsession_created\tnull\tnull\t-\n";
    const events = [_]codec.Event{
        .{ .sequence = 2, .monotonic_ns = 0, .wall_seconds = 0, .kind = .window_created, .target = .{ .window = 0 }, .detail = .{ .window_name = .fromSlice("work") }, .batch_count = 2 },
        .{ .sequence = 3, .monotonic_ns = 0, .wall_seconds = 0, .kind = .window_selected, .target = .{ .window = 0 }, .batch_index = 1, .batch_count = 2 },
    };
    var buffer: [codec.max_transaction_bytes]u8 = undefined;
    const tx = try codec.encodeTransaction(&events, &buffer);
    try appendEvent(paths.eventsPath().ptr, prefix, false);
    for (1..tx.len) |length| {
        try appendEvent(paths.eventsPath().ptr, tx[0..length], false);
        const recovered = try recoverEventSequence(paths.eventsPath().ptr);
        try std.testing.expectEqual(@as(u64, 1), recovered.sequence);
        try std.testing.expectEqual(@as(u64, @intCast(length)), recovered.truncated_bytes);
    }
    try appendEvent(paths.eventsPath().ptr, tx, false);
    try std.testing.expectEqual(@as(u64, 3), try lastEventSequence(paths.eventsPath().ptr));
}

test "replay rejects a watermark inside a transaction" {
    const paths = try Paths.init(try transport.SessionId.generate());
    defer removeSession(paths.eventsPath().ptr);
    const events = [_]codec.Event{
        .{ .sequence = 1, .monotonic_ns = 0, .wall_seconds = 0, .kind = .client_attached, .batch_count = 2 },
        .{ .sequence = 2, .monotonic_ns = 0, .wall_seconds = 0, .kind = .client_detached, .batch_index = 1, .batch_count = 2 },
    };
    var buffer: [codec.max_transaction_bytes]u8 = undefined;
    try appendEvent(paths.eventsPath().ptr, try codec.encodeTransaction(&events, &buffer), false);
    const Visitor = struct {
        fn apply(context: *anyopaque, _: []const codec.Event) !void {
            const called: *bool = @ptrCast(@alignCast(context));
            called.* = true;
        }
    };
    var called = false;
    try std.testing.expectError(error.InvalidCheckpointWatermark, replayEvents(paths.eventsPath().ptr, .{ .after = 1, .context = &called, .apply = Visitor.apply }));
    try std.testing.expect(!called);
}

test "recovery rejects complete invalid batch framing without truncation" {
    const invalid = [_][]const u8{
        "1\t2\t0\t0\tsession_created\tnull\tnull\t-\t1\t2\n",
        "1\t2\t0\t0\tsession_created\tnull\tnull\t-\t0\t2\n2\t2\t0\t0\tclient_attached\tnull\tnull\t-\t0\t1\n",
        "1\t2\t0\t0\tsession_created\tnull\tnull\t-\t0\t2\n2\t1\t0\t0\tclient_attached\tnull\tnull\t-\n",
        "1\t1\t0\t0\tsession_created\tnull\tnull\t-\n2\t1\t0\t0\tunknown\tnull\tnull\t-\n",
        "2\t1\t0\t0\tsession_created\tnull\tnull\t-\n",
    };
    for (invalid) |content| {
        const paths = try Paths.init(try transport.SessionId.generate());
        defer removeSession(paths.eventsPath().ptr);
        try appendEvent(paths.eventsPath().ptr, content, false);
        try std.testing.expectError(error.InvalidJournal, recoverEventSequence(paths.eventsPath().ptr));
        const bytes = try readEvents(paths.eventsPath().ptr, std.testing.allocator);
        defer std.testing.allocator.free(bytes);
        try std.testing.expectEqualStrings(content, bytes);
    }
}

test "recovery handles a torn first record without inventing an event" {
    const paths = try Paths.init(try transport.SessionId.generate());
    defer removeSession(paths.eventsPath().ptr);
    try appendEvent(paths.eventsPath().ptr, "1\tpartial", false);
    const recovered = try recoverEventSequence(paths.eventsPath().ptr);
    try std.testing.expectEqual(@as(u64, 0), recovered.sequence);
    try std.testing.expectEqual(@as(u64, 9), recovered.truncated_bytes);
    try std.testing.expectEqual(@as(u64, 0), (try recoverEventSequence(paths.eventsPath().ptr)).sequence);
}

test "recovery rejects oversized records without modifying them" {
    const paths = try Paths.init(try transport.SessionId.generate());
    defer removeSession(paths.eventsPath().ptr);
    const oversized = [_]u8{'x'} ** (codec.max_transaction_bytes + 1);
    try appendEvent(paths.eventsPath().ptr, &oversized, false);
    try std.testing.expectError(error.InvalidJournal, recoverEventSequence(paths.eventsPath().ptr));
    const bytes = try readEvents(paths.eventsPath().ptr, std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualSlices(u8, &oversized, bytes);
}

test "durability paths use a private state directory" {
    const paths = try Paths.init(.{ .bytes = "01a058a8-95d5-71eb-8b22-b41075c18284".* });
    try std.testing.expect(std.mem.endsWith(u8, paths.eventsPath(), "/01a058a8-95d5-71eb-8b22-b41075c18284/events.log"));
    try std.testing.expect(std.mem.endsWith(u8, paths.checkpointPath(), "/01a058a8-95d5-71eb-8b22-b41075c18284/checkpoint"));
}
