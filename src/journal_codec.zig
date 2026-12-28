const std = @import("std");
pub const Geometry = @import("mux_geometry.zig").Geometry;
pub const Receipt = @import("request_receipt.zig").Receipt;

pub const max_record_bytes = 512;
pub const max_batch_events = 32;
pub const max_transaction_bytes = 32 * 1024;

pub const Batch = struct {
    events: [max_batch_events]Event = undefined,
    count: usize = 0,
    receipt: ?Receipt = null,
};
const JsonEvent = struct {
    monotonic_ns: i128,
    wall_seconds: i64,
    kind: Kind,
    window: ?u16,
    pane: ?u32,
    detail: []const u8,
    split_source: ?u32 = null,
    geometry: ?[]const u16 = null,
};
const Transaction = struct {
    schema: u16,
    first_sequence: u64,
    events: []const JsonEvent,
    receipt: ?Receipt = null,
};

/// Only new-write representation: one complete transaction per JSONL line.
pub fn encodeTransaction(events: []const Event, destination: []u8) ![]const u8 {
    return encodeCommit(events, null, destination);
}

pub fn encodeCommit(events: []const Event, receipt: ?Receipt, destination: []u8) ![]const u8 {
    if (receipt) |value| try @import("request_receipt.zig").validate(value);
    if (events.len == 0 or events.len > max_batch_events) return error.InvalidJournalBatch;
    var wire: [max_batch_events]JsonEvent = undefined;
    var details: [max_batch_events][128]u8 = undefined;
    var geometries: [max_batch_events]Geometry = undefined;
    for (events, 0..) |event, index| {
        if (event.schema != Event.schema_version) return error.UnsupportedJournalSchema;
        try validate(event);
        if (event.sequence != events[0].sequence + index or event.batch_index != index or event.batch_count != events.len) return error.InvalidJournal;
        if (event.geometry) |g| geometries[index] = g;
        wire[index] = .{ .monotonic_ns = event.monotonic_ns, .wall_seconds = event.wall_seconds, .kind = event.kind, .window = event.target.window, .pane = event.target.pane, .detail = try formatDetail(event.detail, &details[index]), .split_source = event.split_source, .geometry = if (event.geometry != null) geometries[index].ratios[0..geometries[index].count] else null };
    }
    var scratch: [max_transaction_bytes]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    const bytes = try std.json.Stringify.valueAlloc(fixed.allocator(), Transaction{ .schema = 3, .first_sequence = events[0].sequence, .events = wire[0..events.len], .receipt = receipt }, .{});
    if (bytes.len + 1 > destination.len or bytes.len + 1 > max_transaction_bytes) return error.NoSpaceLeft;
    @memcpy(destination[0..bytes.len], bytes);
    destination[bytes.len] = '\n';
    return destination[0 .. bytes.len + 1];
}

/// Legacy TSV is read-only compatibility. JSON allocations are constrained by
/// a fixed scratch arena; returned events own all of their data.
pub fn decodeTransaction(line: []const u8) !Batch {
    if (line.len == 0 or line.len > max_transaction_bytes or line[line.len - 1] != '\n') return error.InvalidJournal;
    var batch: Batch = .{};
    if (line[0] != '{') {
        batch.events[0] = try decode(line);
        batch.count = 1;
        return batch;
    }
    var scratch: [max_transaction_bytes * 8]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    const parsed = std.json.parseFromSlice(Transaction, fixed.allocator(), line, .{ .allocate = .alloc_always }) catch return error.InvalidJournal;
    defer parsed.deinit();
    const tx = parsed.value;
    if (tx.schema != 3) return error.UnsupportedJournalSchema;
    if (tx.events.len == 0 or tx.events.len > max_batch_events or tx.first_sequence == 0 or tx.events.len > std.math.maxInt(u64) - tx.first_sequence) return error.InvalidJournal;
    for (tx.events, 0..) |event, index| {
        batch.events[index] = .{ .sequence = tx.first_sequence + index, .monotonic_ns = event.monotonic_ns, .wall_seconds = event.wall_seconds, .kind = event.kind, .target = .{ .window = event.window, .pane = event.pane }, .detail = try parseDetail(event.detail), .batch_index = @intCast(index), .batch_count = @intCast(tx.events.len), .split_source = event.split_source };
        if (event.geometry) |ratios| {
            if (ratios.len == 0 or ratios.len > @import("mux_geometry.zig").max_nodes) return error.InvalidJournal;
            var geometry: Geometry = .{ .count = @intCast(ratios.len) };
            @memcpy(geometry.ratios[0..ratios.len], ratios);
            batch.events[index].geometry = geometry;
        }
        try validate(batch.events[index]);
    }
    batch.count = tx.events.len;
    if (tx.receipt) |value| {
        try @import("request_receipt.zig").validate(value);
        if (value.request.base_sequence > tx.first_sequence) return error.InvalidRequestReceipt;
    }
    batch.receipt = tx.receipt;
    return batch;
}

pub const Kind = enum {
    session_created,
    session_named,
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
    pane_input_accepted, // Historical bookkeeping; live input no longer emits this kind.
    pane_scrolled,
    pane_process_exited,
    session_deleted,
    request_recorded,
    window_layout_changed,
};

/// Mux facts affect recoverable workspace state. Presentation bookkeeping is
/// buffered; like historical input events, it does not affect mux replay.
pub fn changesMuxState(kind: Kind) bool {
    return switch (kind) {
        .session_created, .session_named, .session_deleted, .window_created, .window_closed, .window_selected, .window_renamed, .pane_split, .pane_closed, .pane_focused, .pane_resized, .pane_process_exited, .request_recorded, .window_layout_changed => true,
        .client_attached, .client_detached, .resized, .pane_input_accepted, .pane_scrolled => false,
    };
}

pub const Target = struct { window: ?u16 = null, pane: ?u32 = null };

pub const Event = struct {
    pub const schema_version: u16 = 3;
    sequence: u64,
    schema: u16 = schema_version,
    monotonic_ns: i128,
    wall_seconds: i64,
    kind: Kind,
    target: Target = .{},
    detail: Detail = .none,
    /// A batch is committed only when all its contiguous records exist.
    batch_index: u8 = 0,
    batch_count: u8 = 1,
    /// New split facts identify the leaf replaced by the split. Legacy facts
    /// omit this and cannot be safely replayed.
    split_source: ?u32 = null,

    geometry: ?Geometry = null,

    pub const Detail = union(enum) {
        none,
        resize: struct { columns: u16, rows: u16 },
        window_name: Name,
        split: SplitDirection,
        layout_preset: @import("layout.zig").Preset,
        scroll_offset: u64,
        bytes: usize,
        pub const SplitDirection = enum { horizontal, vertical };
        pub const Name = struct {
            bytes: [63]u8 = @splat(0),
            length: u8 = 0,
            pub fn fromSlice(value: []const u8) Name {
                var name: Name = .{};
                const length = @min(value.len, name.bytes.len);
                @memcpy(name.bytes[0..length], value[0..length]);
                name.length = @intCast(length);
                return name;
            }
        };
    };
};

pub fn formatDetail(detail: Event.Detail, destination: []u8) ![]const u8 {
    return switch (detail) {
        .none => "-",
        .resize => |v| std.fmt.bufPrint(destination, "resize:{d}x{d}", .{ v.columns, v.rows }),
        .window_name => |v| std.fmt.bufPrint(destination, "name:{s}", .{v.bytes[0..v.length]}),
        .split => |v| std.fmt.bufPrint(destination, "split:{s}", .{@tagName(v)}),
        .layout_preset => |v| std.fmt.bufPrint(destination, "layout:{s}", .{@tagName(v)}),
        .scroll_offset => |v| std.fmt.bufPrint(destination, "scroll:{d}", .{v}),
        .bytes => |v| std.fmt.bufPrint(destination, "bytes:{d}", .{v}),
    };
}

/// Legacy codec, retained for compatibility tests only. Version 1 has eight
/// fields; version 2 adds batch index and count. Names
/// cannot contain framing bytes. No terminal input or output is serialized.
pub fn encode(event: Event, destination: []u8) ![]const u8 {
    if (event.schema != 1 and event.schema != 2) return error.UnsupportedJournalSchema;
    try validate(event);
    var detail: [128]u8 = undefined;
    const text = try formatDetail(event.detail, &detail);
    if (event.schema == 1) return std.fmt.bufPrint(destination, "{d}\t{d}\t{d}\t{d}\t{s}\t{?}\t{?}\t{s}\n", .{ event.sequence, event.schema, event.monotonic_ns, event.wall_seconds, @tagName(event.kind), event.target.window, event.target.pane, text });
    return std.fmt.bufPrint(destination, "{d}\t{d}\t{d}\t{d}\t{s}\t{?}\t{?}\t{s}\t{d}\t{d}\n", .{ event.sequence, event.schema, event.monotonic_ns, event.wall_seconds, @tagName(event.kind), event.target.window, event.target.pane, text, event.batch_index, event.batch_count });
}

pub fn decode(line: []const u8) !Event {
    if (line.len == 0 or line.len > max_record_bytes or line[line.len - 1] != '\n') return error.InvalidJournal;
    var fields = std.mem.splitScalar(u8, line[0 .. line.len - 1], '\t');
    const sequence = try integer(u64, fields.next() orelse return error.InvalidJournal);
    const schema = try integer(u16, fields.next() orelse return error.InvalidJournal);
    if (schema != 1 and schema != 2) return error.UnsupportedJournalSchema;
    var event = Event{
        .sequence = sequence,
        .schema = schema,
        .monotonic_ns = try integer(i128, fields.next() orelse return error.InvalidJournal),
        .wall_seconds = try integer(i64, fields.next() orelse return error.InvalidJournal),
        .kind = std.meta.stringToEnum(Kind, fields.next() orelse return error.InvalidJournal) orelse return error.InvalidJournal,
        .target = .{
            .window = try optional(u16, fields.next() orelse return error.InvalidJournal),
            .pane = try optional(u32, fields.next() orelse return error.InvalidJournal),
        },
        .detail = try parseDetail(fields.next() orelse return error.InvalidJournal),
    };
    if (schema == 2) {
        event.batch_index = try integer(u8, fields.next() orelse return error.InvalidJournal);
        event.batch_count = try integer(u8, fields.next() orelse return error.InvalidJournal);
    }
    if (fields.next() != null) return error.InvalidJournal;
    try validate(event);
    return event;
}

fn integer(comptime T: type, text: []const u8) !T {
    return std.fmt.parseInt(T, text, 10) catch error.InvalidJournal;
}
fn optional(comptime T: type, text: []const u8) !?T {
    return if (std.mem.eql(u8, text, "null")) null else try integer(T, text);
}
fn parseDetail(text: []const u8) !Event.Detail {
    if (std.mem.eql(u8, text, "-")) return .none;
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return error.InvalidJournal;
    const tag = text[0..colon];
    const value = text[colon + 1 ..];
    if (std.mem.eql(u8, tag, "name")) {
        if (value.len == 0 or value.len > 63 or !std.unicode.utf8ValidateSlice(value) or std.mem.indexOfAny(u8, value, "\r\n\t\x00") != null) return error.InvalidJournal;
        return .{ .window_name = .fromSlice(value) };
    }
    if (std.mem.eql(u8, tag, "split")) return .{ .split = std.meta.stringToEnum(Event.Detail.SplitDirection, value) orelse return error.InvalidJournal };
    if (std.mem.eql(u8, tag, "layout")) return .{ .layout_preset = std.meta.stringToEnum(@import("layout.zig").Preset, value) orelse return error.InvalidJournal };
    if (std.mem.eql(u8, tag, "scroll")) return .{ .scroll_offset = try integer(u64, value) };
    if (std.mem.eql(u8, tag, "bytes")) return .{ .bytes = try integer(usize, value) };
    if (std.mem.eql(u8, tag, "resize")) {
        const x = std.mem.indexOfScalar(u8, value, 'x') orelse return error.InvalidJournal;
        return .{ .resize = .{ .columns = try integer(u16, value[0..x]), .rows = try integer(u16, value[x + 1 ..]) } };
    }
    return error.InvalidJournal;
}
const TargetShape = enum { session, window, pane };
fn targetShape(kind: Kind) TargetShape {
    return switch (kind) {
        .session_created, .session_named, .session_deleted, .request_recorded, .client_attached, .client_detached, .resized => .session,
        .window_created, .window_closed, .window_selected, .window_renamed, .window_layout_changed => .window,
        .pane_split, .pane_closed, .pane_focused, .pane_resized, .pane_input_accepted, .pane_scrolled, .pane_process_exited => .pane,
    };
}

fn validate(event: Event) !void {
    if (event.schema != 1 and event.schema != 2 and event.schema != Event.schema_version) return error.UnsupportedJournalSchema;
    if (event.sequence == 0 or event.batch_count == 0 or event.batch_count > max_batch_events or event.batch_index >= event.batch_count) return error.InvalidJournal;
    if (event.schema == 1 and (event.batch_count != 1 or event.batch_index != 0)) return error.InvalidJournal;
    switch (targetShape(event.kind)) {
        .session => if (event.target.window != null or event.target.pane != null) return error.InvalidJournal,
        .window => if (event.target.window == null or event.target.pane != null) return error.InvalidJournal,
        .pane => if (event.target.window == null or event.target.pane == null) return error.InvalidJournal,
    }
    if (event.kind == .window_layout_changed and event.schema < 3) return error.InvalidJournal;
    if (event.split_source != null and event.kind != .pane_split) return error.InvalidJournal;
    if (event.geometry) |g| {
        if (event.kind != .pane_resized or g.count == 0 or g.count > g.ratios.len) return error.InvalidJournal;
        for (g.ratios[0..g.count]) |ratio| if (ratio == 0 or ratio >= 1000) return error.InvalidJournal;
    }
    const detail_tag = std.meta.activeTag(event.detail);
    const expected: std.meta.Tag(Event.Detail) = switch (event.kind) {
        .resized => .resize,
        .session_named, .window_created, .window_renamed => .window_name,
        .pane_split => .split,
        .window_layout_changed => .layout_preset,
        .pane_input_accepted => .bytes,
        .pane_scrolled => .scroll_offset,
        else => .none,
    };
    if (detail_tag != expected) return error.InvalidJournal;
    switch (event.detail) {
        .window_name => |v| if (v.length == 0 or v.length > v.bytes.len or !std.unicode.utf8ValidateSlice(v.bytes[0..v.length]) or std.mem.indexOfAny(u8, v.bytes[0..v.length], "\r\n\t\x00") != null) return error.InvalidJournal,
        .resize => |v| if (v.columns == 0 or v.rows == 0) return error.InvalidJournal,
        else => {},
    }
}

test "JSONL transactions round trip quoted names and contain one physical line" {
    const events = [_]Event{
        .{ .sequence = 1, .monotonic_ns = 3, .wall_seconds = 4, .kind = .window_created, .target = .{ .window = 0 }, .detail = .{ .window_name = .fromSlice("say \"hi\" \\ work") }, .batch_count = 2 },
        .{ .sequence = 2, .monotonic_ns = 3, .wall_seconds = 4, .kind = .window_selected, .target = .{ .window = 0 }, .batch_index = 1, .batch_count = 2 },
    };
    var buffer: [max_transaction_bytes]u8 = undefined;
    const line = try encodeTransaction(&events, &buffer);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "\n"));
    try std.testing.expect(line[0] == '{');
    const decoded = try decodeTransaction(line);
    try std.testing.expectEqualDeep(events[0], decoded.events[0]);
    try std.testing.expectEqualDeep(events[1], decoded.events[1]);
}

test "JSONL resize geometry round trips and rejects invalid proportions" {
    var event: Event = .{ .sequence = 1, .monotonic_ns = 0, .wall_seconds = 0, .kind = .pane_resized, .target = .{ .window = 0, .pane = 0 }, .geometry = .{ .count = 2 } };
    event.geometry.?.ratios[0] = 600;
    event.geometry.?.ratios[1] = 400;
    var buffer: [max_transaction_bytes]u8 = undefined;
    const tx = try decodeTransaction(try encodeTransaction(&.{event}, &buffer));
    try std.testing.expectEqualDeep(event, tx.events[0]);
    event.geometry.?.ratios[1] = 1000;
    try std.testing.expectError(error.InvalidJournal, encodeTransaction(&.{event}, &buffer));
}

test "JSONL rejects empty unknown duplicate and malformed transaction fields" {
    const invalid = [_][]const u8{
        "{\"schema\":3,\"first_sequence\":1,\"events\":[]}\n",
        "{\"schema\":3,\"schema\":3,\"first_sequence\":1,\"events\":[]}\n",
        "{\"schema\":3,\"first_sequence\":1,\"events\":[],\"unknown\":1}\n",
        "{\"schema\":3,\"first_sequence\":1,\"events\":[{}]}\n",
        "{\"schema\":3,\"first_sequence\":1,\"events\":[]} trailing\n",
    };
    for (invalid) |line| try std.testing.expectError(error.InvalidJournal, decodeTransaction(line));
    try std.testing.expectError(error.UnsupportedJournalSchema, decodeTransaction("{\"schema\":4,\"first_sequence\":1,\"events\":[]}\n"));
}

test "legacy codec round trips historical event kinds in both schema versions" {
    var buffer: [max_record_bytes]u8 = undefined;
    for (std.meta.tags(Kind)) |kind| {
        if (kind == .window_layout_changed) continue;
        const detail: Event.Detail = switch (kind) {
            .resized => .{ .resize = .{ .columns = 80, .rows = 24 } },
            .session_named, .window_created, .window_renamed => .{ .window_name = .fromSlice("work") },
            .pane_split => .{ .split = .vertical },
            .pane_input_accepted => .{ .bytes = 42 },
            .pane_scrolled => .{ .scroll_offset = 3 },
            else => .none,
        };
        const target: Target = switch (targetShape(kind)) {
            .session => .{},
            .window => .{ .window = 0 },
            .pane => .{ .window = 0, .pane = 1 },
        };
        for ([_]u16{ 1, 2 }) |schema| {
            const original = Event{ .sequence = 1, .schema = schema, .monotonic_ns = 12, .wall_seconds = -2, .kind = kind, .target = target, .detail = detail };
            try std.testing.expectEqualDeep(original, try decode(try encode(original, &buffer)));
        }
    }
}

test "codec rejects unsupported schemas malformed fields and wrong details" {
    try std.testing.expectError(error.UnsupportedJournalSchema, decode("1\t3\t0\t0\tsession_created\tnull\tnull\t-\n"));
    const invalid = [_][]const u8{
        "0\t1\t0\t0\tsession_created\tnull\tnull\t-\n",
        "1\t1\t0\t0\tunknown\tnull\tnull\t-\n",
        "1\t1\t0\t0\tresized\tnull\tnull\t-\n",
        "1\t1\t0\t0\tresized\tnull\tnull\tresize:0x24\n",
        "1\t1\t0\t0\tsession_created\tnull\tnull\t-\textra\n",
        "1\t2\t0\t0\tsession_created\tnull\tnull\t-\t0\t33\n",
        "1\t2\t0\t0\tsession_created\tnull\tnull\t-\t2\t2\n",
        "1\t2\t0\t0\tsession_created\tnull\tnull\t-\n",
    };
    for (invalid) |line| try std.testing.expectError(error.InvalidJournal, decode(line));
}
