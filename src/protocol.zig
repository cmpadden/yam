const std = @import("std");
const Size = @import("geometry.zig").Size;

/// Wire protocol version for local yam daemon connections. Interactive
/// connections start with `.attach`; same-UID registry probes may instead send
/// an empty `.ping` and receive `.accepted` without mutating session state.
pub const version: u16 = 2;
pub const max_payload_bytes: usize = 64 * 1024;

pub const Tag = enum(u8) {
    attach = 1,
    input = 2,
    resize = 3,
    detach = 4,
    ping = 5,
    delete = 6,
    accepted = 7,
    rejected = 8,
    output = 9,
    control = 10,
    control_result = 11,
    control_end = 12,
    control_error = 13,
    control_retry = 14,
    // Opt-in variant of .attach (same payload). Only this variant can
    // receive the empty .kitty_keyboard command to push the outer mode.
    attach_kitty = 15,
    kitty_keyboard = 16,
    // Same Attach payload; opted-in clients acknowledge a fully written
    // .kitty_query or .kitty_keyboard with an empty .kitty_written frame.
    attach_kitty_confirmed = 17,
    kitty_query = 18,
    kitty_written = 19,
};

/// Each message has a fixed six-byte little-endian envelope. Length excludes
/// the envelope and is bounded before allocation or buffering.
pub const Header = struct {
    tag: Tag,
    reserved: u8 = 0,
    length_le: u32,

    pub const bytes_len = 6;

    pub fn init(tag: Tag, payload_len: usize) !Header {
        if (payload_len > max_payload_bytes) return error.MessageTooLarge;
        return .{ .tag = tag, .length_le = @intCast(payload_len) };
    }

    pub fn length(self: Header) usize {
        return self.length_le;
    }
};

pub const Attach = extern struct {
    protocol_version_le: u16,
    geometry: Resize,

    pub fn init(columns: u16, rows: u16) Attach {
        return fromSize(.{ .columns = columns, .rows = rows });
    }

    pub fn fromSize(size: Size) Attach {
        return .{ .protocol_version_le = version, .geometry = Resize.fromSize(size) };
    }

    pub fn valid(self: Attach) bool {
        return self.protocol_version_le == version and self.geometry.valid();
    }
};

pub const Resize = extern struct {
    columns_le: u16,
    rows_le: u16,
    cell_width_le: u16 = 0,
    cell_height_le: u16 = 0,

    pub fn fromSize(value: Size) Resize {
        return .{ .columns_le = value.columns, .rows_le = value.rows, .cell_width_le = value.cell_width, .cell_height_le = value.cell_height };
    }

    pub fn size(self: Resize) Size {
        return .{ .columns = self.columns_le, .rows = self.rows_le, .cell_width = self.cell_width_le, .cell_height = self.cell_height_le };
    }

    pub fn valid(self: Resize) bool {
        return self.columns_le >= 3 and self.rows_le != 0 and Size.validPixels(self.cell_width_le, self.cell_height_le);
    }
};

/// Local daemon-control requests are separate from terminal attachments: they
/// never consume the one presentation slot. The first operation is deliberately
/// small; later requests extend this closed vocabulary rather than accepting
/// synthetic prefix input as an API.
pub const Control = extern struct {
    pub const version: u8 = 1;
    pub const Operation = @import("control_operation.zig").Operation;
    pub const Direction = enum(u8) { horizontal = 0, vertical = 1 };
    pub const ResizeDirection = enum(u8) { left = 0, right = 1, up = 2, down = 3 };

    version_: u8,
    operation: u8,
    direction: u8,
    reserved: u8 = 0,
    /// 0xffff / 0xffffffff mean use the daemon's active target.
    window_id: u16 = std.math.maxInt(u16),
    pane_id: u32 = std.math.maxInt(u32),

    pub fn split(direction: Direction) Control {
        return .{ .version_ = Control.version, .operation = @backingInt(Operation.split), .direction = @backingInt(direction) };
    }

    pub fn directionValue(self: Control) ?Direction {
        return std.enums.fromInt(Direction, self.direction);
    }

    pub fn operationValue(self: Control) ?Operation {
        return std.enums.fromInt(Operation, self.operation);
    }

    pub fn valid(self: Control) bool {
        const operation = self.operationValue() orelse return false;
        return self.version_ == Control.version and self.reserved == 0 and (operation != .split or self.directionValue() != null);
    }
};

/// A successful control result carries stable yam identities. The CLI derives
/// its versioned line-oriented machine output from this one wire value.
pub const RetryControl = extern struct {
    control: Control,
    request: @import("request_receipt.zig").Request,
};

pub const ControlError = extern struct {
    pub const Code = enum(u8) {
        operation_failed = 1,
        invalid_command = 2,
        window_not_found = 3,
        pane_not_found = 4,
        invalid_resize = 5,
        spawn_failed = 6,
        request_conflict = 7,
        request_expired = 8,
        request_unsupported = 9,
        journal_full = 10,
        needs_recovery = 11,
        not_a_run = 12,
        capture_failed = 13,
        run_not_settled = 14,
        invalid_report = 15,
        no_live_parent = 16,
    };

    code: u8,
};

pub const ControlResult = extern struct {
    version_: u8 = Control.version,
    operation: u8,
    reserved: u16 = 0,
    window_id: u16,
    pane_id: u32,
};

fn headerBytes(header: Header) [Header.bytes_len]u8 {
    var bytes: [Header.bytes_len]u8 = undefined;
    bytes[0] = @backingInt(header.tag);
    bytes[1] = header.reserved;
    std.mem.writeInt(u32, bytes[2..6], header.length_le, .little);
    return bytes;
}

pub fn encodeFixed(comptime T: type, tag: Tag, value: T, destination: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator) !void {
    try encodeBytes(tag, std.mem.asBytes(&value), destination, allocator);
}

pub fn encodeBytes(tag: Tag, bytes: []const u8, destination: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator) !void {
    const header = headerBytes(try Header.init(tag, bytes.len));
    // Neither envelope nor payload is published until both fit.
    try destination.ensureUnusedCapacity(allocator, header.len + bytes.len);
    destination.appendSliceAssumeCapacity(&header);
    destination.appendSliceAssumeCapacity(bytes);
}

pub const Decoded = struct { tag: Tag, payload: []const u8 };

/// Peeks at one complete envelope. The payload remains borrowed until the
/// caller consumes the message or modifies the buffer.
pub fn decode(source: *const std.ArrayListUnmanaged(u8)) !?Decoded {
    if (source.items.len < Header.bytes_len) return null;
    const header = Header{
        .tag = std.enums.fromInt(Tag, source.items[0]) orelse return error.InvalidMessage,
        .reserved = source.items[1],
        .length_le = std.mem.readInt(u32, source.items[2..6], .little),
    };
    if (header.reserved != 0 or header.length() > max_payload_bytes) return error.InvalidMessage;
    const end = Header.bytes_len + header.length();
    if (source.items.len < end) return null;
    // Callers consume payload before calling decode again. This mirrors a
    // single-threaded server tick and avoids allocation for input/output.
    return .{ .tag = header.tag, .payload = source.items[Header.bytes_len..end] };
}

pub fn consume(source: *std.ArrayListUnmanaged(u8), message: Decoded) void {
    const count = Header.bytes_len + message.payload.len;
    std.mem.copyForwards(u8, source.items[0 .. source.items.len - count], source.items[count..]);
    source.items.len -= count;
}

test "failed frame encoding leaves existing bytes intact" {
    var storage: [Header.bytes_len + 1]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    const allocator = fixed.allocator();
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(allocator);
    try bytes.ensureTotalCapacityPrecise(allocator, storage.len);
    bytes.appendAssumeCapacity('x');
    try std.testing.expectError(error.OutOfMemory, encodeBytes(.input, "payload", &bytes, allocator));
    try std.testing.expectEqualStrings("x", bytes.items);
    try std.testing.expectError(error.OutOfMemory, encodeFixed(Attach, .attach, Attach.init(80, 24), &bytes, allocator));
    try std.testing.expectEqualStrings("x", bytes.items);
}

test "control request and result are fixed, versioned envelopes" {
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    try encodeFixed(Control, .control, Control.split(.vertical), &bytes, std.testing.allocator);
    const request = (try decode(&bytes)).?;
    try std.testing.expectEqual(Tag.control, request.tag);
    try std.testing.expect(std.mem.bytesAsValue(Control, request.payload).*.valid());
    consume(&bytes, request);

    const result = ControlResult{ .operation = @backingInt(Control.Operation.split), .window_id = 2, .pane_id = 9 };
    try encodeFixed(ControlResult, .control_result, result, &bytes, std.testing.allocator);
    const response = (try decode(&bytes)).?;
    try std.testing.expectEqual(Tag.control_result, response.tag);
    const decoded = std.mem.bytesAsValue(ControlResult, response.payload).*;
    try std.testing.expectEqual(@as(u16, 2), decoded.window_id);
    try std.testing.expectEqual(@as(u32, 9), decoded.pane_id);
}

test "protocol retains partial envelope and decodes attach" {
    try std.testing.expectEqual(@as(usize, 6), Header.bytes_len);
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    try encodeFixed(Attach, .attach, Attach.init(120, 40), &bytes, std.testing.allocator);
    const full_len = bytes.items.len;
    bytes.items.len = Header.bytes_len - 1;
    try std.testing.expect((try decode(&bytes)) == null);
    bytes.items.len = full_len;
    const message = (try decode(&bytes)).?;
    try std.testing.expectEqual(Tag.attach, message.tag);
    const attach = std.mem.bytesAsValue(Attach, message.payload).*;
    try std.testing.expect(attach.valid());
    consume(&bytes, message);
    try std.testing.expectEqual(@as(usize, 0), bytes.items.len);
}

test "protocol rejects oversized, reserved, and unknown envelopes" {
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    try std.testing.expectError(error.MessageTooLarge, encodeBytes(.input, &@as([max_payload_bytes + 1]u8, @splat(0)), &bytes, std.testing.allocator));
    const invalid = Header{ .tag = .ping, .reserved = 1, .length_le = 0 };
    try bytes.appendSlice(std.testing.allocator, &headerBytes(invalid));
    try std.testing.expectError(error.InvalidMessage, decode(&bytes));
    bytes.clearRetainingCapacity();
    try bytes.appendSlice(std.testing.allocator, &.{ 255, 0, 0, 0, 0, 0 });
    try std.testing.expectError(error.InvalidMessage, decode(&bytes));
}

test "protocol consumes one message at a time from a coalesced stream" {
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    try encodeBytes(.ping, "", &bytes, std.testing.allocator);
    try encodeFixed(Resize, .resize, .{ .columns_le = 120, .rows_le = 40 }, &bytes, std.testing.allocator);

    const ping = (try decode(&bytes)).?;
    try std.testing.expectEqual(Tag.ping, ping.tag);
    try std.testing.expectEqual(@as(usize, 0), ping.payload.len);
    consume(&bytes, ping);

    const resize_message = (try decode(&bytes)).?;
    try std.testing.expectEqual(Tag.resize, resize_message.tag);
    const resize = std.mem.bytesAsValue(Resize, resize_message.payload).*;
    try std.testing.expect(resize.valid());
    try std.testing.expectEqual(@as(u16, 120), resize.columns_le);
    consume(&bytes, resize_message);
    try std.testing.expectEqual(@as(usize, 0), bytes.items.len);
}
