const std = @import("std");
const copy_mode = @import("copy_mode.zig");
const layout = @import("layout.zig");
const pane_label = @import("pane_label.zig");
const session_mod = @import("session.zig");
const window_mod = @import("window.zig");

pub const PickerMode = union(enum) {
    windows: Picker,
    pastes: ?usize,
    layouts: usize,

    pub fn deinit(self: *PickerMode) void {
        if (self.* == .windows) self.windows.deinit();
    }
};

pub fn moveSelection(selected: usize, count: usize, delta: i32) usize {
    if (count == 0) return 0;
    return @intCast(@mod(@as(i32, @intCast(selected)) + delta, @as(i32, @intCast(count))));
}

pub const State = union(enum) {
    normal,
    prefix,
    rename: Text,
    copy: copy_mode.State,
    picker: PickerMode,
    labels: Labels,
    details,

    pub fn deinit(self: *State) void {
        switch (self.*) {
            .copy => |*copy| copy.deinit(),
            .picker => |*picker| picker.deinit(),
            else => {},
        }
        self.* = .normal;
    }
};

pub const Text = struct {
    bytes: [window_mod.NameMax]u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const Text) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Labels = struct {
    entries: [pane_label.keys.len]Entry = undefined,
    len: usize = 0,

    const Entry = struct { key: u8, pane: layout.PaneId };

    pub fn slice(self: *const Labels) []const Entry {
        return self.entries[0..self.len];
    }
};

pub const Picker = struct {
    allocator: std.mem.Allocator,
    query: std.ArrayListUnmanaged(u8) = .empty,
    matches: [session_mod.MaxWindows]session_mod.WindowId = undefined,
    match_count: usize = 0,
    selected: usize = 0,

    pub fn init(allocator: std.mem.Allocator, session: *const session_mod.Session) Picker {
        var value: Picker = .{ .allocator = allocator };
        value.refresh(session);
        return value;
    }

    pub fn deinit(self: *Picker) void {
        self.query.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn refresh(self: *Picker, session: *const session_mod.Session) void {
        const selected_id = self.selectedId();
        self.match_count = 0;
        for (0..session.order_len) |index| {
            const id = session.orderedId(index).?;
            const window = session.windows[id].?;
            if (!containsIgnoreCase(window.nameSlice(), self.query.items)) continue;
            self.matches[self.match_count] = id;
            self.match_count += 1;
        }
        self.selected = 0;
        if (selected_id) |id| {
            for (self.matches[0..self.match_count], 0..) |candidate, index| {
                if (candidate == id) {
                    self.selected = index;
                    break;
                }
            }
        } else {
            for (self.matches[0..self.match_count], 0..) |candidate, index| {
                if (candidate == session.active_window) {
                    self.selected = index;
                    break;
                }
            }
        }
    }

    pub fn append(self: *Picker, byte: u8, session: *const session_mod.Session) !void {
        try self.query.append(self.allocator, byte);
        self.refresh(session);
    }

    pub fn backspace(self: *Picker, session: *const session_mod.Session) void {
        if (self.query.items.len != 0) self.query.items.len -= 1;
        self.refresh(session);
    }

    pub fn move(self: *Picker, delta: i32) void {
        self.selected = moveSelection(self.selected, self.match_count, delta);
    }

    pub fn selectedId(self: *const Picker) ?session_mod.WindowId {
        if (self.selected >= self.match_count) return null;
        return self.matches[self.selected];
    }
};

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |start| {
        var match = true;
        for (needle, 0..) |byte, offset| {
            if (std.ascii.toLower(haystack[start + offset]) != std.ascii.toLower(byte)) {
                match = false;
                break;
            }
        }
        if (match) return true;
    }
    return false;
}

test "picker filters ordered windows and preserves selection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var session = try session_mod.Session.init(arena.allocator());
    defer session.deinit();
    _ = try session.createWindow("main");
    const server = try session.createWindow("server");
    var picker = Picker.init(arena.allocator(), &session);
    defer picker.deinit();
    try picker.append('s', &session);
    try std.testing.expectEqual(@as(usize, 1), picker.match_count);
    try std.testing.expectEqual(server, picker.selectedId().?);
}
