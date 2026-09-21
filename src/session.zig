const std = @import("std");
const journal = @import("journal.zig");
const window_mod = @import("window.zig");

pub const WindowId = u16;
pub const PaneId = window_mod.PaneId;

pub const MaxWindows = 16;
pub const MaxPasteBytes = 1024 * 1024;

/// A yam session owns an ordered list of windows and a binary split layout
/// tree per window. This mirrors the eventual runtime ownership model: a
/// session contains windows, each window contains panes.
pub const Session = struct {
    allocator: std.mem.Allocator,
    journal: journal.Log,
    windows: [MaxWindows]?window_mod.Window = [_]?window_mod.Window{null} ** MaxWindows,
    order: [MaxWindows]WindowId = undefined,
    order_len: usize = 0,
    active_window: WindowId = 0,
    /// Most recently yanked copy-mode selection. Kept session-owned so a
    /// later paste command can target whichever pane is then focused.
    paste_buffer: std.ArrayListUnmanaged(u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) !Session {
        var value = initForRestore(allocator);
        errdefer value.journal.deinit();
        _ = try value.journal.append(.session_created, .{}, .none);
        return value;
    }

    /// Checkpoint restoration must not invent a second session-created event;
    /// its journal is attached to the existing durable sequence separately.
    pub fn initForRestore(allocator: std.mem.Allocator) Session {
        return .{ .allocator = allocator, .journal = journal.Log.init(allocator) };
    }

    pub fn deinit(self: *Session) void {
        for (&self.windows) |*maybe| {
            if (maybe.*) |*window| window.deinit();
        }
        self.paste_buffer.deinit(self.allocator);
        self.journal.deinit();
        self.* = undefined;
    }

    pub fn active(self: *Session) *window_mod.Window {
        return &self.windows[self.active_window].?;
    }

    /// Records a canonical operation before its caller acknowledges it.
    /// Keeping this on Session prevents callers from inventing independent
    /// ordering domains around the server's single event loop.
    pub fn record(self: *Session, kind: journal.Kind, target: journal.Target, detail: journal.Event.Detail) !void {
        _ = try self.journal.append(kind, target, detail);
    }

    pub fn replacePasteBuffer(self: *Session, bytes: []const u8) !void {
        if (bytes.len > MaxPasteBytes) return error.PasteTooLarge;
        try self.paste_buffer.resize(self.allocator, bytes.len);
        @memcpy(self.paste_buffer.items, bytes);
    }

    pub fn createWindow(self: *Session, name: []const u8) !WindowId {
        var window = window_mod.Window.init(self.allocator, name);
        errdefer window.deinit();
        _ = try window.createInitialPane();
        for (self.windows, 0..) |maybe, index| {
            if (maybe == null) {
                const id: WindowId = @intCast(index);
                const first_window = self.order_len == 0;
                _ = try self.journal.append(.window_created, .{ .window = id }, .{ .window_name = .fromSlice(name) });
                if (first_window) _ = try self.journal.append(.window_selected, .{ .window = id }, .none);
                self.windows[index] = window;
                self.order[self.order_len] = id;
                self.order_len += 1;
                if (first_window) self.active_window = id;
                return id;
            }
        }
        return error.TooManyWindows;
    }

    pub fn closeWindow(self: *Session, id: WindowId) !void {
        if (self.windows[id] == null) return;
        const position = self.positionOf(id) orelse return;
        const next_active: ?WindowId = if (self.active_window == id and self.order_len > 1)
            self.order[if (position + 1 < self.order_len) position + 1 else position - 1]
        else
            null;
        _ = try self.journal.append(.window_closed, .{ .window = id }, .none);
        if (next_active) |next| _ = try self.journal.append(.window_selected, .{ .window = next }, .none);
        if (self.windows[id]) |*window| window.deinit();
        self.windows[id] = null;
        const remaining = self.order_len - position - 1;
        std.mem.copyForwards(WindowId, self.order[position .. position + remaining], self.order[position + 1 .. self.order_len]);
        self.order_len -= 1;
        if (next_active) |next| self.active_window = next;
    }

    pub fn selectWindow(self: *Session, id: WindowId) !void {
        if (self.windows[id] == null or self.active_window == id) return;
        _ = try self.journal.append(.window_selected, .{ .window = id }, .none);
        self.active_window = id;
    }

    pub fn nextWindow(self: *Session, direction: i32) !void {
        if (self.order_len < 2) return;
        const current = self.positionOf(self.active_window) orelse return;
        const next = @mod(@as(i32, @intCast(current)) + direction, @as(i32, @intCast(self.order_len)));
        try self.selectWindow(self.order[@intCast(next)]);
    }

    pub fn orderedId(self: *const Session, index: usize) ?WindowId {
        if (index >= self.order_len) return null;
        return self.order[index];
    }

    fn positionOf(self: *const Session, id: WindowId) ?usize {
        for (self.order[0..self.order_len], 0..) |candidate, index| if (candidate == id) return index;
        return null;
    }

    pub fn openCount(self: *const Session) usize {
        var count: usize = 0;
        for (self.windows) |maybe_window| {
            if (maybe_window != null) count += 1;
        }
        return count;
    }
};

test "session paste buffer replaces contents and enforces its limit" {
    var session = try Session.init(std.testing.allocator);
    defer session.deinit();
    try session.replacePasteBuffer("first");
    try session.replacePasteBuffer("second");
    try std.testing.expectEqualStrings("second", session.paste_buffer.items);
    var oversized: [MaxPasteBytes + 1]u8 = undefined;
    try std.testing.expectError(error.PasteTooLarge, session.replacePasteBuffer(&oversized));
}

test "session preserves creation order when a window slot is reused" {
    var session = try Session.init(std.testing.allocator);
    defer session.deinit();
    const first = try session.createWindow("first");
    const middle = try session.createWindow("middle");
    const last = try session.createWindow("last");
    try session.closeWindow(middle);
    const replacement = try session.createWindow("replacement");
    try std.testing.expectEqual(first, session.orderedId(0).?);
    try std.testing.expectEqual(last, session.orderedId(1).?);
    try std.testing.expectEqual(replacement, session.orderedId(2).?);
}

test "session creates and activates windows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var session = try Session.init(arena.allocator());
    defer session.deinit();

    const primary = try session.createWindow("main");
    try std.testing.expectEqual(@as(usize, 0), primary);
    const second = try session.createWindow("server");
    try std.testing.expectEqual(@as(usize, 1), second);
    try std.testing.expectEqual(@as(usize, 2), session.openCount());

    try session.nextWindow(1);
    try std.testing.expectEqual(@as(WindowId, 1), session.active_window);
    try std.testing.expectEqualStrings("server", session.active().nameSlice());
    try std.testing.expectEqual(journal.Kind.window_created, session.journal.events.items[3].kind);
    try std.testing.expectEqualStrings("server", session.journal.events.items[3].detail.window_name.bytes[0..session.journal.events.items[3].detail.window_name.length]);
    try std.testing.expectEqual(journal.Kind.window_selected, session.journal.events.items[4].kind);
    try std.testing.expectEqual(@as(?WindowId, 1), session.journal.events.items[4].target.window);
}
