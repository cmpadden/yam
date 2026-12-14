const std = @import("std");
const c = @import("c");

/// Encode focus gained (`CSI I`) or lost (`CSI O`) for DEC mode 1004.
pub fn encodeFocus(gained: bool, buf: []u8) ![]const u8 {
    var written: usize = 0;
    const event: c.GhosttyFocusEvent = if (gained) c.GHOSTTY_FOCUS_GAINED else c.GHOSTTY_FOCUS_LOST;
    if (c.ghostty_focus_encode(event, buf.ptr, buf.len, &written) != c.GHOSTTY_SUCCESS) return error.EncodeFailed;
    return buf[0..written];
}

/// Encode a terminal size report (`CSI 14/16/18/19 t` or mode 2048 in-band).
pub fn encodeSizeReport(style: c.GhosttySizeReportStyle, rows: u16, columns: u16, cell_width: u32, cell_height: u32, buf: []u8) ![]const u8 {
    const size = c.GhosttySizeReportSize{
        .rows = rows,
        .columns = columns,
        .cell_width = cell_width,
        .cell_height = cell_height,
    };
    var written: usize = 0;
    if (c.ghostty_size_report_encode(style, &size, buf.ptr, buf.len, &written) != c.GHOSTTY_SUCCESS) return error.EncodeFailed;
    return buf[0..written];
}

/// Encode a dark/light color scheme report (`CSI ? 997 ; 1|2 n`) for mode 2031.
pub fn encodeColorScheme(dark: bool, buf: []u8) ![]const u8 {
    var written: usize = 0;
    const scheme: c.GhosttyColorScheme = if (dark) c.GHOSTTY_COLOR_SCHEME_DARK else c.GHOSTTY_COLOR_SCHEME_LIGHT;
    if (c.ghostty_color_scheme_report_encode(scheme, buf.ptr, buf.len, &written) != c.GHOSTTY_SUCCESS) return error.EncodeFailed;
    return buf[0..written];
}

/// Terminal-synchronized keyboard encoder (legacy, modifyOtherKeys state 2,
/// Kitty keyboard protocol, and Win32 input mode 9001).
pub const KeyEncoder = struct {
    raw: c.GhosttyKeyEncoder,

    pub fn init() !KeyEncoder {
        var raw: c.GhosttyKeyEncoder = null;
        if (c.ghostty_key_encoder_new(null, &raw) != c.GHOSTTY_SUCCESS or raw == null) return error.EncoderInitFailed;
        return .{ .raw = raw };
    }

    pub fn deinit(self: *KeyEncoder) void {
        c.ghostty_key_encoder_free(self.raw);
        self.* = undefined;
    }

    pub fn syncFromTerminal(self: *KeyEncoder, terminal: *anyopaque) !void {
        if (c.ghostty_key_encoder_set_from_terminal(self.raw, @ptrCast(terminal)) != c.GHOSTTY_SUCCESS) return error.EncoderSyncFailed;
    }

    pub fn encode(self: *KeyEncoder, event: c.GhosttyKeyEvent, buf: []u8) ![]const u8 {
        var written: usize = 0;
        if (c.ghostty_key_encoder_encode(self.raw, event, buf.ptr, buf.len, &written) != c.GHOSTTY_SUCCESS) return error.EncodeFailed;
        return buf[0..written];
    }
};

/// Terminal-synchronized mouse encoder (X10, Normal, Button, Any, UTF-8, SGR,
/// URxvt, and SGR-Pixels modes, honoring XTSHIFTESCAPE shift capture).
pub const MouseEncoder = struct {
    raw: c.GhosttyMouseEncoder,

    pub fn init() !MouseEncoder {
        var raw: c.GhosttyMouseEncoder = null;
        if (c.ghostty_mouse_encoder_new(null, &raw) != c.GHOSTTY_SUCCESS or raw == null) return error.EncoderInitFailed;
        return .{ .raw = raw };
    }

    pub fn deinit(self: *MouseEncoder) void {
        c.ghostty_mouse_encoder_free(self.raw);
        self.* = undefined;
    }

    pub fn syncFromTerminal(self: *MouseEncoder, terminal: *anyopaque) !void {
        if (c.ghostty_mouse_encoder_set_from_terminal(self.raw, @ptrCast(terminal)) != c.GHOSTTY_SUCCESS) return error.EncoderSyncFailed;
    }

    pub fn encode(self: *MouseEncoder, event: c.GhosttyMouseEvent, buf: []u8) ![]const u8 {
        var written: usize = 0;
        if (c.ghostty_mouse_encoder_encode(self.raw, event, buf.ptr, buf.len, &written) != c.GHOSTTY_SUCCESS) return error.EncodeFailed;
        return buf[0..written];
    }
};

pub const WriteStop = struct {
    consumed: usize,
    reached: u32,
    kind: c.GhosttyTerminalStringKind,
    end: c.GhosttyTerminalStringEnd,
};

/// Feed VT bytes into `terminal`, stopping immediately after the first byte
/// that reaches any requested `GhosttyTerminalBoundary` bitmask (APC/DCS/OSC
/// start/end or ground). Enables zero-second-parser sequence inspection and
/// passthrough using Ghostty's authoritative VT parser.
pub fn vtWriteUntil(terminal: *anyopaque, data: []const u8, boundaries: u32) !?WriteStop {
    var stop = std.mem.zeroes(c.GhosttyTerminalWriteStop);
    stop.size = @sizeOf(c.GhosttyTerminalWriteStop);
    const res = c.ghostty_terminal_vt_write_until(@ptrCast(terminal), if (data.len == 0) null else data.ptr, data.len, boundaries, &stop);
    if (res == c.GHOSTTY_NO_VALUE) return null;
    if (res != c.GHOSTTY_SUCCESS) return error.VtWriteFailed;
    return .{
        .consumed = stop.consumed,
        .reached = stop.reached,
        .kind = stop.kind,
        .end = stop.end,
    };
}

test "focus, size report, and color scheme encoders emit standard sequences" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b[I", try encodeFocus(true, &buf));
    try std.testing.expectEqualStrings("\x1b[O", try encodeFocus(false, &buf));
    try std.testing.expectEqualStrings("\x1b[8;24;80t", try encodeSizeReport(c.GHOSTTY_SIZE_REPORT_CSI_18_T, 24, 80, 0, 0, &buf));
    try std.testing.expectEqualStrings("\x1b[?997;1n", try encodeColorScheme(true, &buf));
    try std.testing.expectEqualStrings("\x1b[?997;2n", try encodeColorScheme(false, &buf));
}

test "key encoder syncs kitty keyboard flags and modifyOtherKeys state 2 from terminal" {
    var terminal: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &terminal, 80, 24));
    defer c.ghostty_terminal_free(terminal);

    const enable_kitty = "\x1b[>1u";
    c.ghostty_terminal_vt_write(terminal, enable_kitty.ptr, enable_kitty.len);

    var encoder = try KeyEncoder.init();
    defer encoder.deinit();
    try encoder.syncFromTerminal(@ptrCast(terminal));

    var event: c.GhosttyKeyEvent = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_key_event_new(null, &event));
    defer c.ghostty_key_event_free(event);
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_key_event_set_action(event, c.GHOSTTY_KEY_ACTION_PRESS));
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_key_event_set_key(event, c.GHOSTTY_KEY_C));
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_key_event_set_mods(event, c.GHOSTTY_MODS_CTRL));
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_key_event_set_unshifted_codepoint(event, 'c'));

    var buf: [64]u8 = undefined;
    const encoded = try encoder.encode(event, &buf);
    try std.testing.expectEqualStrings("\x1b[99;5u", encoded);

    // Also verify modifyOtherKeys state 2 query exposed in 1.1.0.
    const enable_mok2 = "\x1b[>4;2m";
    c.ghostty_terminal_vt_write(terminal, enable_mok2.ptr, enable_mok2.len);
    var mok2: bool = false;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_get(terminal, c.GHOSTTY_TERMINAL_DATA_MODIFY_OTHER_KEYS_STATE_2, &mok2));
    try std.testing.expect(mok2);
}

test "vtWriteUntil locates exact OSC string boundaries without a second parser" {
    var terminal: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &terminal, 80, 24));
    defer c.ghostty_terminal_free(terminal);

    const stream = "hello\x1b]2;pane-title\x1b\\world";
    const start = (try vtWriteUntil(@ptrCast(terminal), stream, c.GHOSTTY_TERMINAL_BOUNDARY_OSC_START)).?;
    try std.testing.expectEqual(@as(u32, c.GHOSTTY_TERMINAL_BOUNDARY_OSC_START), start.reached);
    try std.testing.expectEqual(@as(usize, 7), start.consumed);

    const end = (try vtWriteUntil(@ptrCast(terminal), stream[start.consumed..], c.GHOSTTY_TERMINAL_BOUNDARY_OSC_END)).?;
    try std.testing.expectEqual(@as(u32, c.GHOSTTY_TERMINAL_BOUNDARY_OSC_END), end.reached);
    try std.testing.expectEqual(@as(c.GhosttyTerminalStringEnd, c.GHOSTTY_TERMINAL_STRING_END_ST_ESC), end.end);
    try std.testing.expect(std.mem.startsWith(u8, stream[start.consumed .. start.consumed + end.consumed], "2;pane-title"));
}
