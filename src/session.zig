const std = @import("std");
const window_mod = @import("window.zig");

pub const WindowId = u16;
pub const PaneId = window_mod.PaneId;

pub const MaxWindows = 16;

/// A Yam session owns an ordered list of windows and a binary split layout
/// tree per window. This mirrors the eventual runtime ownership model: a
/// session contains windows, each window contains panes.
pub const Session = struct {
    allocator: std.mem.Allocator,
    windows: [MaxWindows]?window_mod.Window = [_]?window_mod.Window{null} ** MaxWindows,
    order: [MaxWindows]WindowId = undefined,
    order_len: usize = 0,
    active_window: WindowId = 0,

    pub fn init(allocator: std.mem.Allocator) Session {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Session) void {
        for (&self.windows) |*maybe| {
            if (maybe.*) |*window| window.deinit();
        }
        self.* = undefined;
    }

    pub fn active(self: *Session) *window_mod.Window {
        return &self.windows[self.active_window].?;
    }

    pub fn createWindow(self: *Session, name: []const u8) !WindowId {
        var window = window_mod.Window.init(self.allocator, name);
        errdefer window.deinit();
        _ = try window.createInitialPane();
        for (self.windows, 0..) |maybe, index| {
            if (maybe == null) {
                self.windows[index] = window;
                const id: WindowId = @intCast(index);
                self.order[self.order_len] = id;
                self.order_len += 1;
                return id;
            }
        }
        return error.TooManyWindows;
    }

    pub fn closeWindow(self: *Session, id: WindowId) void {
        if (self.windows[id]) |*window| window.deinit();
        self.windows[id] = null;
        const position = self.positionOf(id) orelse return;
        const remaining = self.order_len - position - 1;
        std.mem.copyForwards(WindowId, self.order[position .. position + remaining], self.order[position + 1 .. self.order_len]);
        self.order_len -= 1;
        if (self.order_len != 0 and self.active_window == id) self.active_window = self.order[@min(position, self.order_len - 1)];
    }

    pub fn nextWindow(self: *Session, direction: i32) void {
        if (self.order_len < 2) return;
        const current = self.positionOf(self.active_window) orelse return;
        const next = @mod(@as(i32, @intCast(current)) + direction, @as(i32, @intCast(self.order_len)));
        self.active_window = self.order[@intCast(next)];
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

test "session preserves creation order when a window slot is reused" {
    var session = Session.init(std.testing.allocator);
    defer session.deinit();
    const first = try session.createWindow("first");
    const middle = try session.createWindow("middle");
    const last = try session.createWindow("last");
    session.closeWindow(middle);
    const replacement = try session.createWindow("replacement");
    try std.testing.expectEqual(first, session.orderedId(0).?);
    try std.testing.expectEqual(last, session.orderedId(1).?);
    try std.testing.expectEqual(replacement, session.orderedId(2).?);
}

test "session creates and activates windows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var session = Session.init(arena.allocator());
    defer session.deinit();

    const primary = try session.createWindow("main");
    try std.testing.expectEqual(@as(usize, 0), primary);
    const second = try session.createWindow("server");
    try std.testing.expectEqual(@as(usize, 1), second);
    try std.testing.expectEqual(@as(usize, 2), session.openCount());

    session.nextWindow(1);
    try std.testing.expectEqual(@as(WindowId, 1), session.active_window);
    try std.testing.expectEqualStrings("server", session.active().nameSlice());
}
