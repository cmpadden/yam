const std = @import("std");
const frame = @import("frame.zig");
const snapshot = @import("snapshot.zig");

const c = @import("c");

pub const Handle = struct {
    raw: *c.YamPane,

    pub fn spawn(shell: [*:0]const u8, columns: u16, rows: u16) !Handle {
        return spawnInSession(shell, null, null, columns, rows, null);
    }

    pub fn spawnInSession(shell: [*:0]const u8, command: ?[*:0]const u8, cwd: ?[*:0]const u8, columns: u16, rows: u16, session_id: ?[*:0]const u8) !Handle {
        return .{ .raw = c.yam_pane_create(shell, command, cwd, columns, rows, session_id) orelse return error.SpawnFailed };
    }

    pub fn deinit(self: *Handle) void {
        c.yam_pane_destroy(self.raw);
        self.* = undefined;
    }

    pub fn fd(self: Handle) std.posix.fd_t {
        return c.yam_pane_fd(self.raw);
    }

    pub fn pid(self: Handle) std.posix.pid_t {
        return c.yam_pane_pid(self.raw);
    }

    pub fn terminal(self: Handle) *anyopaque {
        return c.yam_pane_terminal(self.raw).?;
    }

    pub fn renderCache(self: Handle) *anyopaque {
        return c.yam_pane_render_cache(self.raw).?;
    }

    pub fn resize(self: Handle, columns: u16, rows: u16) !void {
        if (!c.yam_pane_resize(self.raw, columns, rows)) return error.ResizeFailed;
    }

    pub fn cursor(self: Handle) ?Cursor {
        var x: u16 = 0;
        var y: u16 = 0;
        var visible = false;
        if (!c.yam_pane_cursor(self.raw, &x, &y, &visible)) return null;
        return .{ .x = x, .y = y, .visible = visible };
    }

    pub fn scroll(self: Handle, rows: i64) u64 {
        return c.yam_pane_scroll(self.raw, rows);
    }

    pub fn codepoint(self: Handle, x: u16, y: u16) ?u21 {
        var value: u32 = 0;
        if (!c.yam_pane_codepoint(self.raw, x, y, &value) or value > std.math.maxInt(u21)) return null;
        return @intCast(value);
    }

    pub fn setSelection(self: Handle, anchor: Point, endpoint: Point, rectangle: bool) !void {
        if (!c.yam_pane_selection(self.raw, anchor.x, anchor.y, endpoint.x, endpoint.y, rectangle)) return error.SelectionFailed;
    }

    pub fn clearSelection(self: Handle) void {
        c.yam_pane_clear_selection(self.raw);
    }

    pub fn copySelection(self: Handle, allocator: std.mem.Allocator, linewise: bool) ![]u8 {
        var bytes: ?[*]u8 = null;
        var length: usize = 0;
        if (!c.yam_pane_selection_copy_alloc(self.raw, linewise, &bytes, &length)) return error.SelectionCopyFailed;
        defer if (bytes) |value| c.yam_pane_bytes_free(value, length);
        if (length == 0) return allocator.alloc(u8, 0);
        return allocator.dupe(u8, bytes.?[0..length]);
    }

    pub fn scrollBottom(self: Handle) void {
        c.yam_pane_scroll_bottom(self.raw);
    }

    pub fn scrollbar(self: Handle) ?Scrollbar {
        var total: u64 = 0;
        var offset: u64 = 0;
        var visible_rows: u64 = 0;
        if (!c.yam_pane_scrollbar(self.raw, &total, &offset, &visible_rows)) return null;
        return .{ .total = total, .offset = offset, .visible_rows = visible_rows };
    }

    /// Copies a complete CRC-protected libghostty terminal snapshot. It is a
    /// checkpoint primitive, not a PTY-output log: it captures terminal state
    /// including scrollback and unfinished VT parsing.
    pub fn snapshot(self: Handle, allocator: std.mem.Allocator) ![]u8 {
        var bytes: ?[*]u8 = null;
        var length: usize = 0;
        if (!c.yam_pane_snapshot_alloc(self.raw, &bytes, &length)) return error.SnapshotFailed;
        defer if (bytes) |value| c.yam_pane_snapshot_free(value, length);
        if (length == 0) return allocator.alloc(u8, 0);
        return allocator.dupe(u8, bytes.?[0..length]);
    }

    pub fn write(self: Handle, bytes: []const u8) !usize {
        const result = c.yam_pane_write(self.raw, bytes.ptr, bytes.len);
        if (result < 0) return error.WriteFailed;
        return @intCast(result);
    }

    /// Drain a single available chunk into libghostty. `would_block` means the
    /// caller has caught up and should return to its poll loop.
    pub fn drain(self: Handle) DrainResult {
        const result = c.yam_pane_drain(self.raw);
        if (result > 0) return .{ .bytes = @intCast(result) };
        if (result == 0) return .eof;
        if (result == -2) return .would_block;
        return .failed;
    }

    pub fn exited(self: Handle) bool {
        return c.yam_pane_exited(self.raw);
    }
};

pub const Cursor = struct { x: u16, y: u16, visible: bool };
pub const Point = struct { x: u16, y: u16 };
pub const Scrollbar = struct { total: u64, offset: u64, visible_rows: u64 };

test "updating a linewise selection retains its bottom row" {
    const shell = "/bin/sh";
    const command: [:0]const u8 = "printf 'top\\nmiddle\\nbottom\\n'";
    var handle = try Handle.spawnInSession(shell.ptr, command.ptr, null, 80, 24, null);
    defer handle.deinit();

    for (0..100) |_| {
        _ = handle.drain();
        _ = c.usleep(1_000);
    }

    try handle.setSelection(.{ .x = 0, .y = 0 }, .{ .x = 79, .y = 0 }, false);
    try handle.setSelection(.{ .x = 0, .y = 1 }, .{ .x = 79, .y = 1 }, false);
    try handle.setSelection(.{ .x = 0, .y = 2 }, .{ .x = 79, .y = 2 }, false);
    const copied = try handle.copySelection(std.testing.allocator, true);
    defer std.testing.allocator.free(copied);
    try std.testing.expectEqualStrings("top\nmiddle\nbottom\n", copied);
}

pub const DrainResult = union(enum) {
    bytes: usize,
    would_block,
    eof,
    failed,
};

test "pane child receives its yam session ID" {
    const shell = "/bin/sh";
    const session_id = "test-session-id";
    var handle = try Handle.spawnInSession(shell, null, null, 80, 24, session_id);
    defer handle.deinit();
    const command = "printf '<%s>\\n' \"$YAM_SESSION\"\n";
    try std.testing.expectEqual(command.len, try handle.write(command));

    for (0..100) |_| {
        _ = handle.drain();
        _ = c.usleep(1_000);
    }

    var pane_frame = try frame.Frame.init(std.testing.allocator, 80, 24);
    defer pane_frame.deinit();
    var scratch: snapshot.Scratch = .{};
    defer scratch.deinit(std.testing.allocator);
    _ = try snapshot.captureDirtyInto(handle.terminal(), handle.renderCache(), &pane_frame, &scratch, null, 0);

    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    for (pane_frame.cells, 0..) |cell, index| try text.appendSlice(std.testing.allocator, pane_frame.grapheme(cell, index / pane_frame.width));
    try std.testing.expect(std.mem.indexOf(u8, text.items, "<" ++ session_id ++ ">") != null);
}

test "pane runs a configured shell command" {
    const shell = "/bin/sh";
    const command: [:0]const u8 = "printf '<yam-command>'";
    var handle = try Handle.spawnInSession(shell, command.ptr, null, 80, 24, null);
    defer handle.deinit();
    var pane_frame = try frame.Frame.init(std.testing.allocator, 80, 24);
    defer pane_frame.deinit();
    var scratch: snapshot.Scratch = .{};
    defer scratch.deinit(std.testing.allocator);
    for (0..100) |_| {
        _ = handle.drain();
        _ = c.usleep(1_000);
    }
    _ = try snapshot.captureDirtyInto(handle.terminal(), handle.renderCache(), &pane_frame, &scratch, null, 0);
    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    for (pane_frame.cells, 0..) |cell, index| try text.appendSlice(std.testing.allocator, pane_frame.grapheme(cell, index / pane_frame.width));
    try std.testing.expect(std.mem.indexOf(u8, text.items, "<yam-command>") != null);
}

test "pane exit is reported once" {
    const shell = "/bin/sh";
    const command: [:0]const u8 = "exit 0";
    var handle = try Handle.spawnInSession(shell, command.ptr, null, 80, 24, null);
    defer handle.deinit();

    var observed = false;
    for (0..1_000) |_| {
        if (handle.exited()) {
            observed = true;
            break;
        }
        _ = c.usleep(1_000);
    }
    try std.testing.expect(observed);
    try std.testing.expect(!handle.exited());
}

test "pane snapshot is a complete Ghostty snapshot stream" {
    const shell = "/bin/sh";
    var handle = try Handle.spawn(shell, 80, 24);
    defer handle.deinit();
    const bytes = try handle.snapshot(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(bytes.len >= 10);
    try std.testing.expectEqualStrings("GHOSTSNP", bytes[0..8]);
}

test "pane configures bounded scrollback, continuation tracking, and retains render cache across resize" {
    var handle = try Handle.spawn("/bin/sh", 40, 12);
    defer handle.deinit();

    var max_bytes: usize = 0;
    var continuation_bytes: usize = 0;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_get(@ptrCast(handle.terminal()), c.GHOSTTY_TERMINAL_DATA_SCROLLBACK_MAX_BYTES, &max_bytes));
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_get(@ptrCast(handle.terminal()), c.GHOSTTY_TERMINAL_DATA_CONTINUATION_MAX_BYTES, &continuation_bytes));
    try std.testing.expect(max_bytes > 0 and max_bytes <= 16 * 1024 * 1024);
    try std.testing.expect(continuation_bytes > 0);

    const cache_before = handle.renderCache();
    try handle.resize(60, 16);
    try std.testing.expectEqual(cache_before, handle.renderCache());
}
