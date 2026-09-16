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
                return @intCast(index);
            }
        }
        return error.TooManyWindows;
    }

    pub fn closeWindow(self: *Session, id: WindowId) void {
        if (self.windows[id]) |*window| window.deinit();
        self.windows[id] = null;
        if (self.active_window == id) self.nextWindow(1);
    }

    pub fn nextWindow(self: *Session, direction: i32) void {
        for (1..MaxWindows) |offset| {
            const candidate = @mod(
                @as(i32, self.active_window) + direction * @as(i32, @intCast(offset)),
                @as(i32, MaxWindows),
            );
            const id: WindowId = @intCast(candidate);
            if (self.windows[id] != null) {
                self.active_window = id;
                return;
            }
        }
    }

    pub fn openCount(self: *const Session) usize {
        var count: usize = 0;
        for (self.windows) |maybe_window| {
            if (maybe_window != null) count += 1;
        }
        return count;
    }
};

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
