const std = @import("std");
const durability = @import("durability.zig");
const c = @cImport({
    @cDefine("_FORTIFY_SOURCE", "0");
    @cInclude("time.h");
});

/// A monotonically ordered record of Yam-domain operations. The session server
/// is its sole writer; clients never mutate session state directly.
///
/// This first implementation is deliberately in-memory. It establishes the
/// canonical event vocabulary and makes state-transition tests inspectable.
/// The daemon vertical slice will provide the file-backed implementation and
/// append an event before acknowledging its corresponding command.
pub const Kind = enum {
    session_created,
    client_attached,
    client_detached,
    resized,
    window_created,
    window_closed,
    window_selected,
    window_renamed,
    pane_split,
    pane_closed,
    pane_focused,
    pane_resized,
    pane_input_accepted,
    pane_scrolled,
    pane_process_exited,
    session_deleted,
};

pub const Target = struct {
    window: ?u16 = null,
    pane: ?u32 = null,
};

/// Durable journal wire format, one record per line:
///
///     <sequence>\t<schema>\t<monotonic_ns>\t<wall_seconds>\t<kind>\t<window>\t<pane>\t<detail>\n
///
/// Two parsers depend on this layout and must change together:
///   - `Log.appendDurable` writes it (Zig).
///   - `yam_state_last_event_sequence` in transport_bridge.c reads only the
///     leading `<sequence>\t` prefix to recover the tail on daemon restore.
/// `test "durable journal tail matches the last appended sequence"` guards the
/// round trip.
pub const record_format = "{d}\t{d}\t{d}\t{d}\t{s}\t{?}\t{?}\t{s}\n";

pub const Event = struct {
    pub const schema_version: u16 = 1;

    sequence: u64,
    schema: u16 = schema_version,
    /// The pair makes ordering/debugging useful across process lifetime and
    /// correlatable with external logs without using wall time for ordering.
    monotonic_ns: i128,
    wall_seconds: i64,
    kind: Kind,
    target: Target = .{},
    /// An operation may carry compact, non-sensitive data (for example a
    /// resize's columns/rows or accepted input byte count). Terminal input
    /// itself is intentionally not retained: it commonly includes secrets.
    detail: Detail = .none,

    pub const Detail = union(enum) {
        none,
        resize: struct { columns: u16, rows: u16 },
        window_name: Name,
        split: SplitDirection,
        scroll_offset: u64,
        bytes: usize,

        pub const Name = struct {
            bytes: [63]u8 = [_]u8{0} ** 63,
            length: u8 = 0,

            pub fn fromSlice(value: []const u8) Name {
                var name: Name = .{};
                const length = @min(value.len, name.bytes.len);
                @memcpy(name.bytes[0..length], value[0..length]);
                name.length = @intCast(length);
                return name;
            }
        };

        pub const SplitDirection = enum { horizontal, vertical };
    };
};

pub const Log = struct {
    allocator: std.mem.Allocator,
    events: std.ArrayListUnmanaged(Event) = .empty,
    next_sequence: u64 = 1,
    durable_events_path: [512]u8 = undefined,
    durable_events_path_len: ?usize = null,

    pub fn init(allocator: std.mem.Allocator) Log {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Log) void {
        self.events.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn enableDurability(self: *Log, path: [:0]const u8) !void {
        try self.setDurablePath(path);
        for (self.events.items) |event| try self.appendDurable(event);
    }

    /// Continues an existing append-only journal without replaying it into
    /// memory. Restored sessions retain only new-process events in memory, but
    /// their first new event follows the validated durable tail.
    pub fn resumeDurability(self: *Log, path: [:0]const u8) !void {
        if (self.events.items.len != 0 or self.durable_events_path_len != null) return error.JournalAlreadyInitialized;
        const last_sequence = try durability.lastEventSequence(path.ptr);
        if (last_sequence == std.math.maxInt(u64)) return error.JournalSequenceExhausted;
        try self.setDurablePath(path);
        self.next_sequence = last_sequence + 1;
    }

    fn setDurablePath(self: *Log, path: [:0]const u8) !void {
        if (path.len >= self.durable_events_path.len) return error.JournalPathTooLong;
        @memcpy(self.durable_events_path[0..path.len], path);
        self.durable_events_path[path.len] = 0;
        self.durable_events_path_len = path.len;
    }

    fn appendDurable(self: *const Log, event: Event) !void {
        const length = self.durable_events_path_len orelse return;
        const path = self.durable_events_path[0..length :0];
        var detail: [128]u8 = undefined;
        const detail_text = try formatDetail(event.detail, &detail);
        var bytes: [512]u8 = undefined;
        const line = try std.fmt.bufPrint(&bytes, record_format, .{ event.sequence, event.schema, event.monotonic_ns, event.wall_seconds, @tagName(event.kind), event.target.window, event.target.pane, detail_text });
        try durability.appendEvent(path.ptr, line, false);
    }

    /// Appends exactly one event and returns its assigned sequence number.
    /// Sequence zero is reserved as an invalid/unrecorded value.
    pub fn append(self: *Log, kind: Kind, target: Target, detail: Event.Detail) !u64 {
        const sequence = self.next_sequence;
        const event = Event{
            .sequence = sequence,
            .monotonic_ns = monotonicNanoseconds(),
            .wall_seconds = c.time(null),
            .kind = kind,
            .target = target,
            .detail = detail,
        };
        // The durable record precedes the in-memory publication and any
        // caller acknowledgement, preserving one canonical mutation order.
        try self.appendDurable(event);
        try self.events.append(self.allocator, event);
        self.next_sequence += 1;
        return sequence;
    }

    /// The first sequence currently retained. A file-backed journal may
    /// compact old records after checkpointing; callers use this value to
    /// reject an unavailable `events --since` prefix rather than silently
    /// skipping it.
    pub fn earliestSequence(self: *const Log) u64 {
        return if (self.events.items.len == 0) self.next_sequence else self.events.items[0].sequence;
    }

    /// Returns every retained event at or after `sequence`. The returned view
    /// remains valid until the next append/reallocation. The socket server will
    /// capture this view and register a subscriber in the same event-loop turn
    /// to make replay-then-follow race-free.
    pub fn eventsSince(self: *const Log, sequence: u64) []const Event {
        if (sequence <= self.earliestSequence()) return self.events.items;
        if (sequence >= self.next_sequence) return &.{};
        return self.events.items[@intCast(sequence - self.earliestSequence())..];
    }
};

fn formatDetail(detail: Event.Detail, destination: []u8) ![]const u8 {
    return switch (detail) {
        .none => "-",
        .resize => |value| std.fmt.bufPrint(destination, "resize:{d}x{d}", .{ value.columns, value.rows }),
        .window_name => |value| std.fmt.bufPrint(destination, "name:{s}", .{value.bytes[0..value.length]}),
        .split => |value| std.fmt.bufPrint(destination, "split:{s}", .{@tagName(value)}),
        .scroll_offset => |value| std.fmt.bufPrint(destination, "scroll:{d}", .{value}),
        .bytes => |value| std.fmt.bufPrint(destination, "bytes:{d}", .{value}),
    };
}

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

    // The C tail parser must agree with the Zig writer about `record_format`.
    try std.testing.expectEqual(last, try durability.lastEventSequence(paths.eventsPath().ptr));

    var resumed = Log.init(std.testing.allocator);
    defer resumed.deinit();
    try resumed.resumeDurability(paths.eventsPath());
    try std.testing.expectEqual(last + 1, resumed.next_sequence);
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
