const std = @import("std");
const kitty_keyboard = @import("kitty_keyboard.zig");

pub const subscribe = "\x1b[?2031h\x1b[?996n";
pub const unsubscribe = "\x1b[?2031l";
pub const focus_subscribe = "\x1b[?1004h";
pub const focus_unsubscribe = "\x1b[?1004l";
pub const Focus = enum { focused, unfocused };

pub const query_colors = "\x1b]10;?\x1b\\\x1b]11;?\x1b\\";

pub const Rgb = struct { r: u8, g: u8, b: u8 };
pub const Scheme = enum { dark, light };
pub const Appearance = struct {
    foreground: ?Rgb = null,
    background: ?Rgb = null,
    scheme: ?Scheme = null,
};

const Report = union(enum) { foreground: Rgb, background: Rgb, scheme: Scheme };

/// The outer TTY reports on the input stream. Recognize only the reports we
/// use, outside bracketed paste. An unrelated or incomplete key is replayed
/// verbatim; the buffer cannot grow beyond the longest supported RGB reply.
pub const Decoder = struct {
    bytes: [32]u8 = undefined,
    len: usize = 0,
    deadline: ?u64 = null,

    pub const Event = union(enum) {
        keys: []const u8,
        report: Report,
        focus: Focus,
        keyboard_report,
        key: struct { value: kitty_keyboard.Key, bytes: []const u8 },
    };
    const focus_in = "\x1b[I";
    const focus_out = "\x1b[O";
    const foreground = "\x1b]10;rgb:";
    const background = "\x1b]11;rgb:";
    const dark = "\x1b[?997;1n";
    const light = "\x1b[?997;2n";

    pub fn flush(self: *Decoder) []const u8 {
        const result = self.bytes[0..self.len];
        self.len = 0;
        self.deadline = null;
        return result;
    }

    pub fn next(self: *Decoder, input: *[]const u8, now_ms: u64, keyboard: kitty_keyboard.Negotiation.Input) ?Event {
        while (input.len != 0) {
            if (self.len == 0 and input.*[0] != 0x1b) {
                const len = std.mem.indexOfScalar(u8, input.*, 0x1b) orelse input.len;
                const keys = input.*[0..len];
                input.* = input.*[len..];
                return .{ .keys = keys };
            }
            const byte = input.*[0];
            // A new Escape can start a new candidate, except for OSC's ST.
            const current = self.bytes[0..self.len];
            const color = std.mem.startsWith(u8, current, foreground) or std.mem.startsWith(u8, current, background);
            if (self.len == self.bytes.len or (self.len != 0 and byte == 0x1b and !color)) {
                return .{ .keys = self.flush() };
            }
            input.* = input.*[1..];
            self.bytes[self.len] = byte;
            self.len += 1;
            const bytes = self.bytes[0..self.len];
            if (std.mem.eql(u8, bytes, dark) or std.mem.eql(u8, bytes, light)) {
                const scheme: Scheme = if (std.mem.eql(u8, bytes, dark)) .dark else .light;
                _ = self.flush();
                return .{ .report = .{ .scheme = scheme } };
            }
            if (std.mem.eql(u8, bytes, focus_in) or std.mem.eql(u8, bytes, focus_out)) {
                const focus: Focus = if (bytes[2] == 'I') .focused else .unfocused;
                _ = self.flush();
                return .{ .focus = focus };
            }
            if (color) {
                const body = bytes[foreground.len..];
                const bel = byte == 0x07;
                const st = std.mem.endsWith(u8, body, "\x1b\\");
                if (bel or st) {
                    if (parseRgb(body[0 .. body.len - @as(usize, if (bel) 1 else 2)])) |rgb| {
                        const is_fg = bytes[3] == '0';
                        _ = self.flush();
                        return .{ .report = if (is_fg) .{ .foreground = rgb } else .{ .background = rgb } };
                    }
                    return .{ .keys = self.flush() };
                }
                if (!std.ascii.isHex(byte) and byte != '/' and byte != 0x1b) return .{ .keys = self.flush() };
            } else switch (kitty_keyboard.classify(bytes, keyboard)) {
                .report => {
                    _ = self.flush();
                    return .keyboard_report;
                },
                .key => |key| {
                    return .{ .key = .{ .value = key, .bytes = self.flush() } };
                },
                .partial => {},
                .other => if (!std.mem.startsWith(u8, foreground, bytes) and !std.mem.startsWith(u8, background, bytes) and
                    !std.mem.startsWith(u8, dark, bytes) and !std.mem.startsWith(u8, light, bytes) and
                    !std.mem.startsWith(u8, focus_in, bytes) and !std.mem.startsWith(u8, focus_out, bytes)) return .{ .keys = self.flush() },
            }
            self.deadline = now_ms +| 30;
        }
        return null;
    }
};

fn parseRgb(text: []const u8) ?Rgb {
    var parts = std.mem.splitScalar(u8, text, '/');
    var channels: [3]u8 = undefined;
    for (&channels) |*channel| {
        const part = parts.next() orelse return null;
        if (part.len == 0 or part.len > 4) return null;
        for (part) |digit| if (!std.ascii.isHex(digit)) return null;
        const value = std.fmt.parseInt(u32, part, 16) catch return null;
        const max = (@as(u32, 1) << @as(u5, @intCast(4 * part.len))) - 1;
        channel.* = @intCast((value * 255 + max / 2) / max);
    }
    if (parts.next() != null) return null;
    return .{ .r = channels[0], .g = channels[1], .b = channels[2] };
}

/// One attachment's in-flight probe, distinct from the defaults already in
/// use. A change report starts a fresh sample; don't wake pane apps until the
/// colors have been installed or the terminal's reply window has expired.
pub const Probe = struct {
    queued: ?enum { initial, refresh } = null,
    sample: Appearance = .{},
    deadline: ?u64 = null,
    dirty: bool = false,

    pub fn sent(self: *Probe, now_ms: u64) void {
        self.sample.foreground = null;
        self.sample.background = null;
        self.queued = null;
        self.deadline = now_ms +| 100;
        self.dirty = true;
    }

    pub fn receive(self: *Probe, report: Report) void {
        switch (report) {
            .scheme => |scheme| {
                if (self.sample.scheme == scheme) return;
                if (self.queued == null and (self.sample.scheme != null or self.deadline == null)) {
                    self.sample = .{ .scheme = scheme };
                    self.queued = .refresh;
                    self.deadline = null;
                } else self.sample.scheme = scheme;
            },
            .foreground => |rgb| self.sample.foreground = rgb,
            .background => |rgb| self.sample.background = rgb,
        }
        self.dirty = true;
    }

    pub fn take(self: *Probe, now_ms: u64) ?Appearance {
        if (!self.dirty or self.queued != null) return null;
        if (self.deadline) |deadline| {
            if (now_ms < deadline and (self.sample.foreground == null or self.sample.background == null)) return null;
        }
        self.deadline = null;
        self.dirty = false;
        return self.sample;
    }
};

test "Kitty negotiation gates parsing and replays unknown or incomplete input" {
    const queued: kitty_keyboard.Negotiation = .query_queued;
    try std.testing.expectEqual(kitty_keyboard.Negotiation.Input.legacy, queued.input());
    // The daemon may have queued the query long before its write confirmation.
    const negotiation = queued.written(5000).?;
    var decoder: Decoder = .{};
    var input: []const u8 = "\x1b[?0u";
    try std.testing.expect(decoder.next(&input, 5001, negotiation.input()).? == .keyboard_report);
    try std.testing.expect(negotiation.reported(5001) == .want_push);
    // A late response is still consumed, but no longer proves support.
    input = "\x1b[?0u";
    try std.testing.expect(decoder.next(&input, 8000, negotiation.input()).? == .keyboard_report);
    try std.testing.expect(negotiation.reported(8000) == .off);
    var ordinary: std.ArrayList(u8) = .empty;
    defer ordinary.deinit(std.testing.allocator);
    input = "\x1b[105:73;5u\x1b[105;";
    while (decoder.next(&input, 4001, .key)) |event| {
        try ordinary.appendSlice(std.testing.allocator, event.keys);
    }
    try std.testing.expectEqualStrings("\x1b[105:73;5u", ordinary.items);
    try std.testing.expectEqual(@as(?u64, 4031), decoder.deadline);
    try std.testing.expectEqualStrings("\x1b[105;", decoder.flush());
}

test "decode split OSC and CSI reports, leaving keys intact" {
    var decoder: Decoder = .{};
    const input = "x\x1b[A\x1b[I\x1b]11;rgb:ffff/80/0\x1b\\\x1b[?997;2n\x1b[Oy";
    var focus: [2]Focus = undefined;
    var focus_count: usize = 0;
    var keys: std.ArrayList(u8) = .empty;
    defer keys.deinit(std.testing.allocator);
    var probe: Probe = .{ .queued = .initial };
    probe.sent(0);
    for (input, 0..) |_, at| {
        var bytes: []const u8 = input[at..][0..1];
        while (decoder.next(&bytes, at, .legacy)) |event| switch (event) {
            .key, .keyboard_report => return error.UnexpectedKeyboardEvent,
            .keys => |part| try keys.appendSlice(std.testing.allocator, part),
            .report => |report| probe.receive(report),
            .focus => |value| {
                focus[focus_count] = value;
                focus_count += 1;
            },
        };
    }
    try std.testing.expectEqualSlices(Focus, &.{ .focused, .unfocused }, focus[0..focus_count]);
    try std.testing.expectEqualStrings("x\x1b[Ay", keys.items);
    try std.testing.expect(probe.take(99) == null);
    const light = probe.take(100).?;
    try std.testing.expectEqual(Scheme.light, light.scheme.?);
    try std.testing.expectEqual(Rgb{ .r = 255, .g = 128, .b = 0 }, light.background.?);
    probe.receive(.{ .scheme = .dark });
    try std.testing.expect(probe.take(110) == null);
    probe.sent(110);
    probe.receive(.{ .background = .{ .r = 0, .g = 0, .b = 0 } });
    probe.receive(.{ .foreground = .{ .r = 255, .g = 255, .b = 255 } });
    try std.testing.expectEqual(Scheme.dark, probe.take(111).?.scheme.?);
}
