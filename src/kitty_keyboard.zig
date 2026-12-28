//! Attachment-local Kitty keyboard negotiation and the subset yam can re-encode.
const std = @import("std");
const c = @import("c");
const KeyEncoder = @import("vt_encode.zig").KeyEncoder;

pub const query = "\x1b[?u";
pub const push = std.fmt.comptimePrint("\x1b[>{d}u", .{c.GHOSTTY_KITTY_KEY_DISAMBIGUATE});
pub const pop = "\x1b[<1u";
const probe_timeout_ms = 3_000;

pub const Negotiation = union(enum) {
    off,
    want_probe: Delivery,
    query_queued,
    awaiting_legacy,
    awaiting: u64,
    want_push: Delivery,
    push_queued,
    on,

    pub const Delivery = enum { legacy, confirmed };
    pub const Input = enum { legacy, report, key };

    pub fn input(self: Negotiation) Input {
        return switch (self) {
            .awaiting, .awaiting_legacy => .report,
            .on => .key,
            else => .legacy,
        };
    }

    pub fn written(self: Negotiation, now_ms: u64) ?Negotiation {
        return switch (self) {
            .query_queued => .{ .awaiting = now_ms +| probe_timeout_ms },
            .push_queued => .on,
            else => null,
        };
    }

    /// One query owns one reply. Even after expiry, classify the reply as a
    /// report so it is consumed, but never activate the mode on a late reply.
    pub fn reported(self: Negotiation, now_ms: u64) Negotiation {
        return switch (self) {
            .awaiting => |until| if (now_ms < until) .{ .want_push = .confirmed } else .off,
            // Old clients cannot confirm writes. Keep one reply credit for
            // the attachment rather than timing out a possibly unwritten query.
            .awaiting_legacy => .{ .want_push = .legacy },
            else => unreachable,
        };
    }
};

pub const Candidate = union(enum) { partial, other, report, key: Key };

/// Called on candidates already framed by the outer report decoder. No C
/// decoder is available; accept only the press grammar we actually negotiate.
pub fn classify(bytes: []const u8, mode: Negotiation.Input) Candidate {
    if (mode == .legacy or !std.mem.startsWith(u8, bytes, "\x1b[")) return .other;
    var body = bytes[2..];
    if (body.len == 0) return .partial;
    if (mode == .report) {
        if (body[0] != '?') return .other;
        body = body[1..];
    }
    const complete = body.len != 0 and body[body.len - 1] == 'u';
    if (complete) body = body[0 .. body.len - 1];
    if (mode == .report) {
        if (!digits(body, 3)) return .other;
        if (!complete) return .partial;
        _ = std.fmt.parseInt(u8, body, 10) catch return .other;
        // A zero flag value is the normal reply when the terminal supports
        // the protocol but it hasn't been enabled yet.
        return .report;
    }
    const separator = std.mem.indexOfScalar(u8, body, ';');
    const code = body[0 .. separator orelse body.len];
    const modifier = if (separator) |i| body[i + 1 ..] else "1";
    if (!digits(code, 7) or !digits(modifier, 3)) return .other;
    if (!complete) return .partial;
    const key = Key.parse(code, modifier) orelse return .other;
    return .{ .key = key };
}

fn digits(bytes: []const u8, max: usize) bool {
    if (bytes.len > max) return false;
    for (bytes) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

pub const Key = struct {
    code: u8,
    mods: c.GhosttyMods,

    fn parse(code: []const u8, modifier: []const u8) ?Key {
        const cp = std.fmt.parseInt(u8, code, 10) catch return null;
        const mods = (std.fmt.parseInt(u9, modifier, 10) catch return null);
        if (mods == 0 or mods > 256) return null;
        const bits = mods - 1;
        if (bits & 0x38 != 0) return null; // Super, Hyper and Meta aren't projected.
        if (cp != 9 and cp != 13 and cp != 27 and cp != 127 and !(cp >= 32 and cp <= 126)) return null;
        // An unshifted punctuation code alone does not describe the shifted
        // character on the user's layout. Leave this input unchanged.
        if (bits & 1 != 0 and cp > 32 and cp < 127 and !std.ascii.isAlphabetic(cp)) return null;
        return .{ .code = cp, .mods = (if (bits & 1 != 0) @as(c.GhosttyMods, c.GHOSTTY_MODS_SHIFT) else 0) |
            (if (bits & 2 != 0) @as(c.GhosttyMods, c.GHOSTTY_MODS_ALT) else 0) |
            (if (bits & 4 != 0) @as(c.GhosttyMods, c.GHOSTTY_MODS_CTRL) else 0) |
            (if (bits & 64 != 0) @as(c.GhosttyMods, c.GHOSTTY_MODS_CAPS_LOCK) else 0) |
            (if (bits & 128 != 0) @as(c.GhosttyMods, c.GHOSTTY_MODS_NUM_LOCK) else 0) };
    }
};

// The C key event borrows its text until the next assignment or destruction.
const ascii = ascii: {
    var chars: [95]u8 = undefined;
    for (&chars, 32..) |*char, i| char.* = @intCast(i);
    break :ascii chars;
};

pub const Codec = struct {
    legacy: KeyEncoder,
    pane: KeyEncoder,
    event: c.GhosttyKeyEvent,

    pub fn init() !Codec {
        var legacy = try KeyEncoder.init();
        errdefer legacy.deinit();
        const alt_prefix = true;
        const option_as_alt: c.GhosttyOptionAsAlt = c.GHOSTTY_OPTION_AS_ALT_TRUE;
        if (c.ghostty_key_encoder_set(legacy.raw, c.GHOSTTY_KEY_ENCODER_OPT_ALT_ESC_PREFIX, &alt_prefix) != c.GHOSTTY_SUCCESS or
            c.ghostty_key_encoder_set(legacy.raw, c.GHOSTTY_KEY_ENCODER_OPT_MACOS_OPTION_AS_ALT, &option_as_alt) != c.GHOSTTY_SUCCESS) return error.EncoderInitFailed;
        var pane = try KeyEncoder.init();
        errdefer pane.deinit();
        var event: c.GhosttyKeyEvent = null;
        if (c.ghostty_key_event_new(null, &event) != c.GHOSTTY_SUCCESS) return error.EncoderInitFailed;
        return .{ .legacy = legacy, .pane = pane, .event = event };
    }

    pub fn deinit(self: *Codec) void {
        self.legacy.deinit();
        self.pane.deinit();
        c.ghostty_key_event_free(self.event);
        self.* = undefined;
    }

    pub fn encode(self: *Codec, key: Key, terminal: ?*anyopaque, buf: []u8) ![]const u8 {
        var flags: c.GhosttyKittyKeyFlags = 0;
        if (terminal) |handle| {
            if (c.ghostty_terminal_get(@ptrCast(handle), c.GHOSTTY_TERMINAL_DATA_KITTY_KEYBOARD_FLAGS, &flags) != c.GHOSTTY_SUCCESS) return error.EncoderSyncFailed;
        }
        const enhanced = flags & c.GHOSTTY_KITTY_KEY_DISAMBIGUATE != 0;
        var mods = key.mods;
        // A regular shell gets Return, not a modifyOtherKeys sequence for
        // Shift+Return. The enhanced path keeps that distinction.
        if (!enhanced and key.code == '\r' and mods & (c.GHOSTTY_MODS_SHIFT | c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_ALT) == c.GHOSTTY_MODS_SHIFT) mods &= ~@as(c.GhosttyMods, c.GHOSTTY_MODS_SHIFT);
        const code = std.ascii.toLower(key.code);
        // Ghostty's legacy encoder intentionally uses fixterms CSI-u for
        // these ambiguous controls. Yam's legacy input and bindings expect
        // their conventional single-byte aliases instead.
        if (!enhanced and mods & (c.GHOSTTY_MODS_CTRL | c.GHOSTTY_MODS_SHIFT) == c.GHOSTTY_MODS_CTRL) {
            const alias: ?u8 = switch (code) {
                'i' => '\t',
                'm' => '\r',
                '[' => 0x1b,
                else => null,
            };
            if (alias) |byte| {
                const alt = mods & c.GHOSTTY_MODS_ALT != 0;
                const len: usize = if (alt) 2 else 1;
                if (buf.len < len) return error.EncodeFailed;
                if (alt) buf[0] = 0x1b;
                buf[len - 1] = byte;
                return buf[0..len];
            }
        }
        const logical: c.GhosttyKey = switch (code) {
            // The C key enum lists A through Z in order.
            'a'...'z' => @intCast(c.GHOSTTY_KEY_A + @as(c_int, code - 'a')),
            9 => c.GHOSTTY_KEY_TAB,
            13 => c.GHOSTTY_KEY_ENTER,
            27 => c.GHOSTTY_KEY_ESCAPE,
            127 => c.GHOSTTY_KEY_BACKSPACE,
            else => c.GHOSTTY_KEY_UNIDENTIFIED,
        };
        const uppercase = (mods & c.GHOSTTY_MODS_SHIFT != 0) != (mods & c.GHOSTTY_MODS_CAPS_LOCK != 0);
        const char = if (uppercase) std.ascii.toUpper(code) else code;
        const text: c.GhosttyString = if (char >= 32 and char < 127)
            .{ .ptr = &ascii[char - 32], .len = 1 }
        else
            .{ .ptr = null, .len = 0 };
        if (c.ghostty_key_event_set_action(self.event, c.GHOSTTY_KEY_ACTION_PRESS) != c.GHOSTTY_SUCCESS or
            c.ghostty_key_event_set_key(self.event, logical) != c.GHOSTTY_SUCCESS or
            c.ghostty_key_event_set_mods(self.event, mods) != c.GHOSTTY_SUCCESS or
            c.ghostty_key_event_set_unshifted_codepoint(self.event, code) != c.GHOSTTY_SUCCESS or
            c.ghostty_key_event_set_utf8(self.event, text) != c.GHOSTTY_SUCCESS) return error.EncodeFailed;
        if (enhanced) {
            try self.pane.syncFromTerminal(terminal.?);
            return self.pane.encode(self.event, buf);
        }
        return self.legacy.encode(self.event, buf);
    }
};

test "key codec follows focused pane flags, falling back to legacy controls" {
    var terminal: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &terminal, 80, 24));
    defer c.ghostty_terminal_free(terminal);
    var codec = try Codec.init();
    defer codec.deinit();
    var buf: [64]u8 = undefined;
    const ctrl_i = classify("\x1b[105;5u", .key).key;
    const shift_enter = classify("\x1b[13;2u", .key).key;
    try std.testing.expectEqualStrings("\t", try codec.encode(ctrl_i, @ptrCast(terminal), &buf));
    try std.testing.expectEqualStrings("\r", try codec.encode(shift_enter, @ptrCast(terminal), &buf));
    try std.testing.expectEqualStrings("\x01", try codec.encode(classify("\x1b[97;5u", .key).key, null, &buf));
    try std.testing.expectEqualStrings("\r", try codec.encode(classify("\x1b[109;5u", .key).key, null, &buf));
    try std.testing.expectEqualStrings("\x1b", try codec.encode(classify("\x1b[91;5u", .key).key, null, &buf));
    try std.testing.expectEqualStrings("\x1b", try codec.encode(classify("\x1b[27u", .key).key, null, &buf));
    c.ghostty_terminal_vt_write(terminal, push.ptr, push.len);
    try std.testing.expectEqualStrings("\x1b[105;5u", try codec.encode(ctrl_i, @ptrCast(terminal), &buf));
    try std.testing.expectEqualStrings("\t", try codec.encode(classify("\x1b[9u", .key).key, @ptrCast(terminal), &buf));
    try std.testing.expectEqualStrings("\x1b[13;2u", try codec.encode(shift_enter, @ptrCast(terminal), &buf));
    c.ghostty_terminal_vt_write(terminal, pop.ptr, pop.len);
    try std.testing.expectEqualStrings("\t", try codec.encode(ctrl_i, @ptrCast(terminal), &buf));
}
