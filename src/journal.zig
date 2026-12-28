const std = @import("std");
const durability = @import("durability.zig");
const codec = @import("journal_codec.zig");
pub const Kind = codec.Kind;
pub const Target = codec.Target;
pub const Event = codec.Event;
const formatDetail = codec.formatDetail;
pub const max_retained_events = 512;
const receipts = @import("request_receipt.zig");
const c = @import("c");

/// The session server is the sole writer. The codec owns the event vocabulary
/// and both versions of its wire representation; storage owns only file I/O.
pub const Log = struct {
    allocator: std.mem.Allocator,
    events: std.ArrayListUnmanaged(Event) = .empty,
    head: usize = 0,
    next_sequence: u64 = 1,
    durable_events_path: [512]u8 = undefined,
    durable_events_path_len: ?usize = null,
    /// Derived from successful writes: a strict append also syncs all prior bytes.
    needs_sync: bool = false,
    /// A failed filesystem append has an uncertain outcome. Do not reuse its
    /// sequence in this process; reopening validates/repairs the on-disk tail.
    append_failed: bool = false,
    /// The first capacity rejection closes ordinary appends for this process.
    /// Unlike an uncertain write, it leaves the deletion reserve usable.
    limit_reached: bool = false,
    recovered_tail_bytes: u64 = 0,
    requests: receipts.Cache = .{},
    pending_receipt: ?receipts.Receipt = null,

    pub fn init(allocator: std.mem.Allocator) Log {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Log) void {
        self.events.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn enableDurability(self: *Log, path: [:0]const u8) !void {
        if (self.durable_events_path_len != null) return error.JournalAlreadyInitialized;
        if (self.earliestSequence() != 1) return error.JournalHistoryUnavailable;
        try self.setDurablePath(path);
        durability.createJournal(path.ptr) catch |err| {
            self.append_failed = true;
            return err;
        };
        var start: usize = 0;
        while (start < self.events.items.len) {
            const count = self.events.items[start].batch_count;
            if (count == 0 or count > self.events.items.len - start) return error.InvalidJournal;
            var buffer: [codec.max_transaction_bytes]u8 = undefined;
            const line = try codec.encodeTransaction(self.events.items[start .. start + count], &buffer);
            var strict = false;
            for (self.events.items[start .. start + count]) |event| strict = strict or codec.changesMuxState(event.kind);
            durability.appendEvent(path.ptr, line, strict) catch |err| {
                self.append_failed = true;
                return err;
            };
            self.needs_sync = !strict;
            start += count;
        }
    }

    /// Continues an existing append-only journal without replaying it into
    /// memory. Restored sessions retain only new-process events in memory, but
    /// their first new event follows the validated durable tail.
    pub fn resumeDurability(self: *Log, path: [:0]const u8) !void {
        if (self.events.items.len != 0 or self.durable_events_path_len != null) return error.JournalAlreadyInitialized;
        const recovered = try durability.recoverEventSequence(path.ptr);
        if (recovered.sequence == std.math.maxInt(u64)) return error.JournalSequenceExhausted;
        try self.setDurablePath(path);
        self.next_sequence = recovered.sequence + 1;
        // A validated tail may still contain the previous writer's unsynced bytes.
        self.needs_sync = true;
        self.recovered_tail_bytes = recovered.truncated_bytes;
        self.requests = recovered.requests;
    }

    fn setDurablePath(self: *Log, path: [:0]const u8) !void {
        if (path.len >= self.durable_events_path.len) return error.JournalPathTooLong;
        @memcpy(self.durable_events_path[0..path.len], path);
        self.durable_events_path[path.len] = 0;
        self.durable_events_path_len = path.len;
    }

    /// A checkpoint watermark must never outrun flushed facts, including
    /// buffered input/attachment bookkeeping. An uncertain writer is fenced.
    pub fn flush(self: *Log) !void {
        if (self.append_failed) return error.JournalNeedsRecovery;
        if (!self.needs_sync) return;
        durability.syncJournal(self.durable_events_path[0..self.durable_events_path_len.? :0].ptr) catch |err| {
            self.append_failed = true;
            return err;
        };
        self.needs_sync = false;
    }

    pub fn beginRequest(self: *Log, receipt: receipts.Receipt) !void {
        if (self.append_failed) return error.JournalNeedsRecovery;
        if (self.pending_receipt != null) return error.RequestAlreadyPending;
        try receipts.validate(receipt);
        if (receipt.request.base_sequence > self.next_sequence) return error.InvalidRequestReceipt;
        if (try self.requests.lookup(receipt.request, receipt.digest) != null) return error.RequestAlreadyCommitted;
        self.pending_receipt = receipt;
    }

    pub fn finishRequest(self: *Log) !void {
        if (self.pending_receipt != null) _ = try self.append(.request_recorded, .{}, .none);
    }

    pub const Fact = struct { kind: Kind, target: Target = .{}, detail: Event.Detail = .none, split_source: ?u32 = null, geometry: ?codec.Geometry = null };

    pub fn append(self: *Log, kind: Kind, target: Target, detail: Event.Detail) !u64 {
        return self.appendBatch(&.{.{ .kind = kind, .target = target, .detail = detail }});
    }

    pub fn checkAppendAllowed(self: *const Log, deleting: bool) !void {
        if (self.append_failed) return error.JournalNeedsRecovery;
        if (self.limit_reached and !deleting) return error.JournalLimitReached;
    }

    /// One bounded transaction, prepared entirely before I/O. A torn batch is
    /// discarded on reopen, including any complete records in that batch.
    pub fn appendBatch(self: *Log, facts: []const Fact) !u64 {
        if (facts.len == 0 or facts.len > codec.max_batch_events) return error.InvalidJournalBatch;
        const deleting = facts[facts.len - 1].kind == .session_deleted;
        try self.checkAppendAllowed(deleting);
        if (facts.len > std.math.maxInt(u64) - self.next_sequence) return error.JournalSequenceExhausted;
        // Leave room for a second retention window, amortizing compaction while
        // keeping replay contiguous and allocation bounded. Reserve before I/O;
        // pruning and compaction happen only after a successful commit.
        const storage_limit = 2 * max_retained_events;
        const needed = @min(self.events.items.len + facts.len, storage_limit);
        if (self.events.capacity < needed) {
            const capacity = @min(storage_limit, @max(needed, @max(16, self.events.capacity * 2)));
            try self.events.ensureTotalCapacityPrecise(self.allocator, capacity);
        }
        var events: [codec.max_batch_events]Event = undefined;
        var bytes: [codec.max_transaction_bytes]u8 = undefined;
        const now = monotonicNanoseconds();
        const wall = c.time(null);
        var strict = false;
        for (facts, 0..) |fact, index| {
            strict = strict or codec.changesMuxState(fact.kind);
            events[index] = .{ .sequence = self.next_sequence + index, .monotonic_ns = now, .wall_seconds = wall, .kind = fact.kind, .target = fact.target, .detail = fact.detail, .batch_index = @intCast(index), .batch_count = @intCast(facts.len), .split_source = fact.split_source, .geometry = fact.geometry };
        }
        const receipt = self.pending_receipt;
        const line = try codec.encodeCommit(events[0..facts.len], receipt, &bytes);
        strict = strict or receipt != null;
        if (self.durable_events_path_len) |length| {
            durability.appendTransaction(self.durable_events_path[0..length :0].ptr, line, strict, deleting) catch |err| {
                switch (err) {
                    error.JournalLimitReached => self.limit_reached = true,
                    else => self.append_failed = true,
                }
                return err;
            };
            self.needs_sync = !strict;
        }
        const first = self.next_sequence;
        while (self.events.items.len - self.head + facts.len > max_retained_events) self.head += self.events.items[self.head].batch_count;
        if (self.events.items.len + facts.len > storage_limit) {
            const retained = self.events.items[self.head..];
            std.mem.copyForwards(Event, self.events.items[0..retained.len], retained);
            self.events.items.len = retained.len;
            self.head = 0;
        }
        self.events.appendSliceAssumeCapacity(events[0..facts.len]);
        self.next_sequence += facts.len;
        if (receipt) |value| {
            // Validation before I/O makes this bounded cache update infallible.
            self.requests.remember(value, self.next_sequence - 1) catch unreachable;
            self.pending_receipt = null;
        }
        return first;
    }

    /// The first sequence currently retained. A file-backed journal may
    /// compact old records after checkpointing; callers use this value to
    /// reject an unavailable `events --since` prefix rather than silently
    /// skipping it.
    pub fn earliestSequence(self: *const Log) u64 {
        return if (self.events.items.len == self.head) self.next_sequence else self.events.items[self.head].sequence;
    }

    /// Returns every retained event at or after `sequence`. The returned view
    /// remains valid until the next append/reallocation. The socket server will
    /// capture this view and register a subscriber in the same event-loop turn
    /// to make replay-then-follow race-free.
    pub fn eventsSince(self: *const Log, sequence: u64) []const Event {
        if (sequence <= self.earliestSequence()) return self.events.items[self.head..];
        if (sequence >= self.next_sequence) return &.{};
        return self.events.items[self.head + @as(usize, @intCast(sequence - self.earliestSequence())) ..];
    }
};

fn monotonicNanoseconds() i128 {
    var value: c.timespec = undefined;
    if (c.clock_gettime(c.CLOCK_MONOTONIC, &value) != 0) return 0;
    return @as(i128, value.tv_sec) * std.time.ns_per_s + @as(i128, value.tv_nsec);
}

test "journal preserves append order and operation detail" {
    var log = Log.init(std.testing.allocator);
    defer log.deinit();

    try std.testing.expectEqual(@as(u64, 1), try log.append(.session_created, .{}, .none));
    try std.testing.expectEqual(@as(u64, 2), try log.append(.resized, .{}, .{ .resize = .{ .columns = 120, .rows = 40 } }));
    try std.testing.expectEqual(@as(usize, 2), log.events.items.len);
    try std.testing.expectEqual(Kind.resized, log.events.items[1].kind);
    try std.testing.expectEqual(Event.schema_version, log.events.items[1].schema);
    try std.testing.expect(log.events.items[1].monotonic_ns >= log.events.items[0].monotonic_ns);
    try std.testing.expectEqual(@as(u16, 120), log.events.items[1].detail.resize.columns);
    try std.testing.expectEqual(@as(u64, 1), log.earliestSequence());
    try std.testing.expectEqual(@as(usize, 1), log.eventsSince(2).len);
    try std.testing.expectEqual(@as(usize, 0), log.eventsSince(3).len);
}

test "journal replay includes its lower bound and excludes its next sequence" {
    var log = Log.init(std.testing.allocator);
    defer log.deinit();
    _ = try log.append(.session_created, .{}, .none);
    _ = try log.append(.window_created, .{ .window = 1 }, .{ .window_name = .fromSlice("main") });
    _ = try log.append(.pane_input_accepted, .{ .window = 1, .pane = 2 }, .{ .bytes = 42 });

    const all = log.eventsSince(0);
    try std.testing.expectEqual(@as(usize, 3), all.len);
    const replay = log.eventsSince(2);
    try std.testing.expectEqual(@as(usize, 2), replay.len);
    try std.testing.expectEqual(@as(u64, 2), replay[0].sequence);
    try std.testing.expectEqual(@as(u64, 3), replay[1].sequence);
    try std.testing.expectEqual(@as(usize, 0), log.eventsSince(4).len);
}

test "durable journal tail matches the last appended sequence" {
    const transport = @import("transport.zig");
    const paths = try durability.Paths.init(try transport.SessionId.generate());
    defer durability.removeSession(paths.eventsPath().ptr);

    var log = Log.init(std.testing.allocator);
    defer log.deinit();
    try log.enableDurability(paths.eventsPath());
    _ = try log.append(.session_created, .{}, .none);
    _ = try log.append(.window_created, .{ .window = 1 }, .{ .window_name = .fromSlice("main") });
    const last = try log.append(.pane_input_accepted, .{ .window = 1, .pane = 2 }, .{ .bytes = 42 });

    // The streaming recovery scanner consumes the same codec as the writer.
    try std.testing.expectEqual(last, try durability.lastEventSequence(paths.eventsPath().ptr));

    var resumed = Log.init(std.testing.allocator);
    defer resumed.deinit();
    try resumed.resumeDurability(paths.eventsPath());
    try std.testing.expectEqual(last + 1, resumed.next_sequence);
}

test "strict appends cover earlier buffered facts but recovery syncs an unknown tail" {
    const transport = @import("transport.zig");
    const paths = try durability.Paths.init(try transport.SessionId.generate());
    defer durability.removeSession(paths.eventsPath().ptr);

    var original = Log.init(std.testing.allocator);
    defer original.deinit();
    try original.enableDurability(paths.eventsPath());
    _ = try original.append(.session_created, .{}, .none);
    _ = try original.append(.client_attached, .{}, .none);
    _ = try original.append(.session_named, .{}, .{ .window_name = .fromSlice("startup") });

    var resumed = Log.init(std.testing.allocator);
    defer resumed.deinit();
    try resumed.resumeDurability(paths.eventsPath());
    durability.injectTestFailure(.append_sync);
    defer durability.injectTestFailure(.none);
    try original.flush(); // Already synced by the strict append.
    try std.testing.expectError(error.JournalSyncFailed, resumed.flush());
    _ = try original.append(.client_detached, .{}, .none);
    durability.injectTestFailure(.append_sync);
    try std.testing.expectError(error.JournalSyncFailed, original.flush());
}

test "allocation failure cannot leave an unpublished filesystem event" {
    const transport = @import("transport.zig");
    const paths = try durability.Paths.init(try transport.SessionId.generate());
    defer durability.removeSession(paths.eventsPath().ptr);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var log = Log.init(failing.allocator());
    defer log.deinit();
    try log.enableDurability(paths.eventsPath());
    try std.testing.expectError(error.OutOfMemory, log.append(.session_created, .{}, .none));
    const bytes = try durability.readEvents(paths.eventsPath().ptr, std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqual(@as(usize, 0), bytes.len);
    try std.testing.expectEqual(@as(u64, 1), log.next_sequence);
    try std.testing.expect(!log.append_failed);
}

test "failed filesystem append fences subsequent sequence reuse" {
    var log = Log.init(std.testing.allocator);
    defer log.deinit();
    try std.testing.expectError(error.JournalAppendFailed, log.enableDurability("/nonexistent/yam/events.log"));
    try std.testing.expectError(error.JournalNeedsRecovery, log.append(.session_created, .{}, .none));
    try std.testing.expectError(error.JournalNeedsRecovery, log.append(.session_created, .{}, .none));
    try std.testing.expectEqual(@as(u64, 1), log.next_sequence);
    try std.testing.expectEqual(@as(usize, 0), log.events.items.len);
}

test "journal resume reports repaired bytes and reuses only the torn sequence" {
    const transport = @import("transport.zig");
    const paths = try durability.Paths.init(try transport.SessionId.generate());
    defer durability.removeSession(paths.eventsPath().ptr);
    try durability.appendEvent(paths.eventsPath().ptr, "1\t1\t0\t0\tsession_created\tnull\tnull\t-\n2\tpartial", false);
    var log = Log.init(std.testing.allocator);
    defer log.deinit();
    try log.resumeDurability(paths.eventsPath());
    try std.testing.expectEqual(@as(u64, 9), log.recovered_tail_bytes);
    try std.testing.expectEqual(@as(u64, 2), try log.append(.client_attached, .{}, .none));
    try std.testing.expectEqual(@as(u64, 2), try durability.lastEventSequence(paths.eventsPath().ptr));
}

test "journal sequence exhaustion does not write or publish" {
    var log = Log.init(std.testing.allocator);
    defer log.deinit();
    log.next_sequence = std.math.maxInt(u64);
    try std.testing.expectError(error.JournalSequenceExhausted, log.append(.resized, .{}, .none));
    try std.testing.expectEqual(@as(usize, 0), log.events.items.len);
}

test "batch validation fails before writing or publishing any facts" {
    const transport = @import("transport.zig");
    const paths = try durability.Paths.init(try transport.SessionId.generate());
    defer durability.removeSession(paths.eventsPath().ptr);
    var log = Log.init(std.testing.allocator);
    defer log.deinit();
    try log.enableDurability(paths.eventsPath());
    _ = try log.append(.session_created, .{}, .none);
    try std.testing.expectError(error.InvalidJournal, log.appendBatch(&.{
        .{ .kind = .window_created, .target = .{ .window = 0 }, .detail = .{ .window_name = .fromSlice("work") } },
        .{ .kind = .resized },
    }));
    try std.testing.expectEqual(@as(u64, 2), log.next_sequence);
    try std.testing.expectEqual(@as(usize, 1), log.events.items.len);
    try std.testing.expectEqual(@as(u64, 1), try durability.lastEventSequence(paths.eventsPath().ptr));
    try std.testing.expect(!log.append_failed);
}

test "batch append publishes all facts and resumes at the committed boundary" {
    const transport = @import("transport.zig");
    const paths = try durability.Paths.init(try transport.SessionId.generate());
    defer durability.removeSession(paths.eventsPath().ptr);
    var log = Log.init(std.testing.allocator);
    defer log.deinit();
    try log.enableDurability(paths.eventsPath());
    try std.testing.expectEqual(@as(u64, 1), try log.appendBatch(&.{
        .{ .kind = .window_created, .target = .{ .window = 0 }, .detail = .{ .window_name = .fromSlice("work") } },
        .{ .kind = .window_selected, .target = .{ .window = 0 } },
    }));
    try std.testing.expectEqual(@as(u8, 2), log.events.items[0].batch_count);
    try std.testing.expectEqual(@as(u8, 1), log.events.items[1].batch_index);
    var resumed = Log.init(std.testing.allocator);
    defer resumed.deinit();
    try resumed.resumeDurability(paths.eventsPath());
    try std.testing.expectEqual(@as(u64, 3), resumed.next_sequence);
}

test "storage faults fence publication and reopen resolves uncertain outcomes" {
    const transport = @import("transport.zig");
    for ([_]durability.TestFailure{ .partial_append, .append_sync, .append_directory_sync }) |failure| {
        const paths = try durability.Paths.init(try transport.SessionId.generate());
        defer durability.removeSession(paths.eventsPath().ptr);
        var log = Log.init(std.testing.allocator);
        defer log.deinit();
        try log.enableDurability(paths.eventsPath());
        _ = try log.append(.session_created, .{}, .none);
        durability.injectTestFailure(failure);
        defer durability.injectTestFailure(.none);
        try std.testing.expectError(error.JournalAppendFailed, log.append(.window_created, .{ .window = 0 }, .{ .window_name = .fromSlice("work") }));
        try std.testing.expectEqual(@as(usize, 1), log.events.items.len);
        try std.testing.expectEqual(@as(u64, 2), log.next_sequence);
        try std.testing.expectError(error.JournalNeedsRecovery, log.append(.client_attached, .{}, .none));
        var resumed = Log.init(std.testing.allocator);
        defer resumed.deinit();
        try resumed.resumeDurability(paths.eventsPath());
        if (failure == .partial_append) {
            try std.testing.expectEqual(@as(u64, 2), resumed.next_sequence);
            try std.testing.expectEqual(@as(u64, 7), resumed.recovered_tail_bytes);
        } else {
            // Sync errors cannot prove absence: the complete transaction exists
            // and recovery must not reuse its identities or sequence.
            try std.testing.expectEqual(@as(u64, 3), resumed.next_sequence);
            try std.testing.expectEqual(@as(u64, 0), resumed.recovered_tail_bytes);
        }
    }
}

test "in-memory retention prunes whole batches and remains bounded" {
    var log = Log.init(std.testing.allocator);
    defer log.deinit();
    for (0..max_retained_events) |_| _ = try log.appendBatch(&.{ .{ .kind = .client_attached }, .{ .kind = .client_detached } });
    try std.testing.expect(log.eventsSince(0).len <= max_retained_events);
    try std.testing.expect(log.events.capacity <= 2 * max_retained_events);
    try std.testing.expectEqual(@as(u8, 0), log.eventsSince(0)[0].batch_index);
    try std.testing.expectEqual(@as(usize, 0), log.eventsSince(log.next_sequence).len);
    try std.testing.expectEqual(log.earliestSequence(), log.eventsSince(log.earliestSequence())[0].sequence);
}

test "retention keeps contiguous replay across mixed batches and compactions" {
    var log = Log.init(std.testing.allocator);
    defer log.deinit();
    var facts: [codec.max_batch_events]Log.Fact = @splat(.{ .kind = .client_attached });
    var expected_earliest: u64 = 1;
    var batches: [max_retained_events]usize = undefined;
    var first: usize = 0;
    var last: usize = 0;
    var retained: usize = 0;
    for (0..3000) |iteration| {
        const count = 1 + (iteration * 7 % codec.max_batch_events);
        while (retained + count > max_retained_events) {
            const removed = batches[first % batches.len];
            first += 1;
            retained -= removed;
            expected_earliest += removed;
        }
        batches[last % batches.len] = count;
        last += 1;
        retained += count;
        _ = try log.appendBatch(facts[0..count]);
        const view = log.eventsSince(0);
        try std.testing.expectEqual(retained, view.len);
        try std.testing.expectEqual(expected_earliest, log.earliestSequence());
        try std.testing.expectEqual(@as(u8, 0), view[0].batch_index);
        for (view, 0..) |event, index| try std.testing.expectEqual(expected_earliest + index, event.sequence);
        const middle = retained / 2;
        try std.testing.expectEqualSlices(Event, view[middle..], log.eventsSince(expected_earliest + middle));
        try std.testing.expectEqual(@as(usize, 0), log.eventsSince(log.next_sequence).len);
        try std.testing.expect(log.events.items.len <= 2 * max_retained_events);
        try std.testing.expect(log.events.capacity <= 2 * max_retained_events);
    }
}

test "durable receipt cache reconstructs conflicts and expiry from retained history" {
    const transport = @import("transport.zig");
    const paths = try durability.Paths.init(try transport.SessionId.generate());
    defer durability.removeSession(paths.eventsPath().ptr);
    var log = Log.init(std.testing.allocator);
    defer log.deinit();
    try log.enableDurability(paths.eventsPath());
    for (0..receipts.max_receipts + 1) |index| {
        var id: [16]u8 = @splat(0);
        std.mem.writeInt(u64, id[0..8], index + 1, .little);
        try log.beginRequest(.{ .request = .{ .id = id, .base_sequence = log.next_sequence }, .digest = @splat(1), .outcome = .{ .operation = 1, .window_id = 0, .pane_id = 1 } });
        try log.finishRequest();
    }
    var resumed = Log.init(std.testing.allocator);
    defer resumed.deinit();
    try resumed.resumeDurability(paths.eventsPath());
    try std.testing.expectEqual(log.requests.floor, resumed.requests.floor);
    var old: [16]u8 = @splat(0);
    old[0] = 1;
    try std.testing.expectError(error.RequestExpired, resumed.requests.lookup(.{ .id = old, .base_sequence = 1 }, @splat(1)));
    old[0] = 2;
    try std.testing.expect((try resumed.requests.lookup(.{ .id = old, .base_sequence = 2 }, @splat(1))) != null);
    try std.testing.expectError(error.RequestConflict, resumed.requests.lookup(.{ .id = old, .base_sequence = 2 }, @splat(2)));
}

test "new writers never overwrite retained history or checkpoint uncertain writes" {
    const paths = try durability.Paths.init(try @import("transport.zig").SessionId.generate());
    defer durability.removeSession(paths.eventsPath().ptr);
    var original = Log.init(std.testing.allocator);
    defer original.deinit();
    try original.enableDurability(paths.eventsPath());
    _ = try original.append(.session_created, .{}, .none);
    var duplicate = Log.init(std.testing.allocator);
    defer duplicate.deinit();
    try std.testing.expectError(error.JournalAlreadyExists, duplicate.enableDurability(paths.eventsPath()));
    try std.testing.expectEqual(@as(u64, 1), try durability.lastEventSequence(paths.eventsPath().ptr));
    try std.testing.expectError(error.JournalNeedsRecovery, duplicate.flush());
}

test "journal detail formatting is bounded and preserves each event shape" {
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("-", try formatDetail(.none, &buffer));
    try std.testing.expectEqualStrings("resize:80x24", try formatDetail(.{ .resize = .{ .columns = 80, .rows = 24 } }, &buffer));
    try std.testing.expectEqualStrings("name:window", try formatDetail(.{ .window_name = .fromSlice("window") }, &buffer));
    try std.testing.expectEqualStrings("split:vertical", try formatDetail(.{ .split = .vertical }, &buffer));
    try std.testing.expectEqualStrings("scroll:12", try formatDetail(.{ .scroll_offset = 12 }, &buffer));
    try std.testing.expectEqualStrings("bytes:42", try formatDetail(.{ .bytes = 42 }, &buffer));
}
