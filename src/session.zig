const std = @import("std");
const journal = @import("journal.zig");
const layout = @import("layout.zig");
const paste_history = @import("paste_history.zig");
const window_mod = @import("window.zig");

pub const WindowId = u16;
pub const PaneId = window_mod.PaneId;

pub const MaxWindows = 16;

/// Release terminal-local state after the journal commits but before the pane is destroyed.
pub const BeforePaneDestroy = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque, *const window_mod.Pane) void,
};

/// A yam session owns an ordered list of windows and a binary split layout
/// tree per window. This mirrors the eventual runtime ownership model: a
/// session contains windows, each window contains panes.
pub const Session = struct {
    allocator: std.mem.Allocator,
    journal: journal.Log,
    name: ?journal.Event.Detail.Name = null,
    windows: [MaxWindows]?window_mod.Window = @splat(null),
    order: [MaxWindows]WindowId = undefined,
    order_len: usize = 0,
    active_window: WindowId = 0,
    paste_history: paste_history.History = .{},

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
        self.paste_history.deinit(self.allocator);
        self.journal.deinit();
        self.* = undefined;
    }

    pub fn active(self: *Session) *window_mod.Window {
        return &self.windows[self.active_window].?;
    }

    pub fn setName(self: *Session, name: []const u8) !void {
        if (name.len == 0 or name.len > 63 or !std.unicode.utf8ValidateSlice(name) or std.mem.indexOfAny(u8, name, "\r\n\t\x00") != null) return error.InvalidSessionName;
        const value = journal.Event.Detail.Name.fromSlice(name);
        try self.record(.session_named, .{}, .{ .window_name = value });
        self.name = value;
    }

    pub fn nameSlice(self: *const Session) []const u8 {
        const name = self.name orelse return "session";
        return self.name.?.bytes[0..name.length];
    }

    /// Records a canonical operation before its caller acknowledges it.
    /// Keeping this on Session prevents callers from inventing independent
    /// ordering domains around the server's single event loop.
    pub fn record(self: *Session, kind: journal.Kind, target: journal.Target, detail: journal.Event.Detail) !void {
        _ = try self.journal.append(kind, target, detail);
    }

    /// Resize a copied tree, commit its resulting proportions, then transfer
    /// ownership. Allocation, geometry validation and journaling cannot expose
    /// a partially changed live layout.
    pub fn resizePane(self: *Session, id: WindowId, pane: PaneId, direction: window_mod.Direction, bounds: layout.Rect, amount: u16) !bool {
        if (id >= self.windows.len or self.windows[id] == null) return error.WindowNotFound;
        const window = &self.windows[id].?;
        if (!window.panes.contains(pane)) return error.PaneNotFound;
        var candidate = try window.tree.cloneLive(self.allocator);
        errdefer candidate.deinit();
        const changed = candidate.resizePane(pane, switch (direction) {
            .left => .left,
            .right => .right,
            .up => .up,
            .down => .down,
        }, bounds, amount);
        if (!changed) {
            candidate.deinit();
            return false;
        }
        const geometry = try @import("mux_geometry.zig").capture(&candidate);
        _ = try self.journal.appendBatch(&.{.{ .kind = .pane_resized, .target = .{ .window = id, .pane = pane }, .geometry = geometry }});
        window.tree.deinit();
        window.tree = candidate;
        return true;
    }

    pub fn renameWindow(self: *Session, id: WindowId, name: []const u8) !void {
        if (id >= self.windows.len or self.windows[id] == null) return error.WindowNotFound;
        const window = &self.windows[id].?;
        const prepared = journal.Event.Detail.Name.fromSlice(name);
        try self.record(.window_renamed, .{ .window = id }, .{ .window_name = prepared });
        @memset(&window.name, 0);
        @memcpy(window.name[0..prepared.length], prepared.bytes[0..prepared.length]);
    }

    pub fn applyLayout(self: *Session, preset: layout.Preset, bounds: layout.Rect) !void {
        const window = self.active();
        var candidate = try preset.arrange(&window.tree, self.allocator);
        errdefer candidate.deinit();
        if (!candidate.fits(bounds)) return error.TerminalTooSmall;
        try self.record(.window_layout_changed, .{ .window = self.active_window }, .{ .layout_preset = preset });
        window.tree.deinit();
        window.tree = candidate;
        window.zoomed = false;
    }

    pub fn availableWindow(self: *const Session) !WindowId {
        for (self.windows, 0..) |maybe, index| if (maybe == null) return @intCast(index);
        return error.TooManyWindows;
    }

    /// Transfers the prepared window only after its facts commit. On failure,
    /// the caller still owns its tree, pane registry and any process handles.
    pub fn installWindow(self: *Session, id: WindowId, window: window_mod.Window, select: bool) !void {
        if (id >= self.windows.len or self.windows[id] != null or self.order_len == self.order.len) return error.InvalidWindow;
        if (window.paneCount() != 1 or window.focused_pane != 0 or window.tree.next_pane_id != 1) return error.InvalidWindow;
        if (window.delegation) |link| {
            if (link.parent_window >= self.windows.len or self.windows[link.parent_window] == null) return error.WindowNotFound;
        }
        const selected = select or self.order_len == 0;
        const facts = [_]journal.Log.Fact{
            .{ .kind = .window_created, .target = .{ .window = id }, .detail = .{ .window_name = .fromSlice(window.nameSlice()) } },
            .{ .kind = .window_selected, .target = .{ .window = id } },
        };
        _ = try self.journal.appendBatch(facts[0..if (selected) @as(usize, 2) else 1]);
        self.windows[id] = window;
        self.order[self.order_len] = id;
        self.order_len += 1;
        if (selected) self.active_window = id;
    }

    pub fn createWindow(self: *Session, name: []const u8) !WindowId {
        const id = try self.availableWindow();
        var window = window_mod.Window.init(self.allocator, name);
        errdefer window.deinit();
        _ = try window.createInitialPane();
        try self.installWindow(id, window, false);
        return id;
    }

    /// A pane's final closure also closes its window and selects a replacement
    /// in the same transaction. Process exit is an optional fact, not a second
    /// lifecycle path with different ordering.
    pub fn closePane(self: *Session, id: WindowId, pane: PaneId, process_exited: bool, before_destroy: ?BeforePaneDestroy) !void {
        if (id >= self.windows.len or self.windows[id] == null) return error.WindowNotFound;
        const window = &self.windows[id].?;
        if (!window.panes.contains(pane)) return error.PaneNotFound;
        var facts: [4]journal.Log.Fact = undefined;
        var count: usize = 0;
        if (process_exited) {
            facts[count] = .{ .kind = .pane_process_exited, .target = .{ .window = id, .pane = pane } };
            count += 1;
        }
        facts[count] = .{ .kind = .pane_closed, .target = .{ .window = id, .pane = pane } };
        count += 1;
        const closing_window = window.paneCount() == 1;
        const replacement = if (!closing_window and window.focused_pane == pane)
            window.tree.paneInSiblingSplit(pane)
        else
            null;
        const next = self.replacementWindow(id);
        if (closing_window) {
            facts[count] = .{ .kind = .window_closed, .target = .{ .window = id } };
            count += 1;
            if (next) |selected| {
                facts[count] = .{ .kind = .window_selected, .target = .{ .window = selected } };
                count += 1;
            }
        } else if (replacement) |focused| {
            // Record the choice so old close-only records keep their original focus on replay.
            facts[count] = .{ .kind = .pane_focused, .target = .{ .window = id, .pane = focused } };
            count += 1;
        }
        _ = try self.journal.appendBatch(facts[0..count]);
        if (closing_window) {
            self.removeWindow(id, next, before_destroy);
        } else {
            if (before_destroy) |hook| hook.run(hook.context, window.panes.getPtr(pane).?);
            std.debug.assert(window.removePane(pane));
            if (replacement) |focused| window.focused_pane = focused;
        }
    }

    pub fn delete(self: *Session, before_destroy: ?BeforePaneDestroy) !void {
        var facts: [MaxWindows + 1]journal.Log.Fact = undefined;
        for (self.order[0..self.order_len], 0..) |id, index| facts[index] = .{ .kind = .window_closed, .target = .{ .window = id } };
        facts[self.order_len] = .{ .kind = .session_deleted };
        _ = try self.journal.appendBatch(facts[0 .. self.order_len + 1]);
        while (self.order_len != 0) self.removeWindow(self.order[0], null, before_destroy);
    }

    fn replacementWindow(self: *const Session, id: WindowId) ?WindowId {
        const position = self.positionOf(id) orelse return null;
        return if (self.active_window == id and self.order_len > 1)
            self.order[if (position + 1 < self.order_len) position + 1 else position - 1]
        else
            null;
    }

    fn removeWindow(self: *Session, id: WindowId, next_active: ?WindowId, before_destroy: ?BeforePaneDestroy) void {
        const position = self.positionOf(id).?;
        const window = &self.windows[id].?;
        if (before_destroy) |hook| {
            var panes = window.panes.valueIterator();
            while (panes.next()) |pane| hook.run(hook.context, pane);
        }
        window.deinit();
        self.windows[id] = null;
        // Slots are reusable. Drop live links before this slot can name a new window.
        for (&self.windows) |*entry| {
            if (entry.*) |*child| {
                if (child.delegation) |*link| {
                    if (link.parent_window == id) child.delegation = null;
                }
            }
        }
        const remaining = self.order_len - position - 1;
        std.mem.copyForwards(WindowId, self.order[position .. position + remaining], self.order[position + 1 .. self.order_len]);
        self.order_len -= 1;
        if (next_active) |next| self.active_window = next;
    }

    pub fn closeWindow(self: *Session, id: WindowId, before_destroy: ?BeforePaneDestroy) !void {
        if (self.windows[id] == null) return;
        const next_active = self.replacementWindow(id);
        const facts = [_]journal.Log.Fact{
            .{ .kind = .window_closed, .target = .{ .window = id } },
            .{ .kind = .window_selected, .target = .{ .window = next_active } },
        };
        _ = try self.journal.appendBatch(facts[0..if (next_active != null) @as(usize, 2) else 1]);
        self.removeWindow(id, next_active, before_destroy);
    }

    /// Cross-window focus is a single durable choice, not a window selection
    /// followed by a separately fallible pane selection.
    pub fn focusPane(self: *Session, id: WindowId, pane: PaneId) !void {
        if (id >= self.windows.len or self.windows[id] == null) return error.WindowNotFound;
        const window = &self.windows[id].?;
        if (!window.panes.contains(pane)) return error.PaneNotFound;
        var facts: [2]journal.Log.Fact = undefined;
        var count: usize = 0;
        if (id != self.active_window) {
            facts[count] = .{ .kind = .window_selected, .target = .{ .window = id } };
            count += 1;
        }
        if (window.focused_pane != pane) {
            facts[count] = .{ .kind = .pane_focused, .target = .{ .window = id, .pane = pane } };
            count += 1;
        }
        if (count == 0) return;
        _ = try self.journal.appendBatch(facts[0..count]);
        self.active_window = id;
        window.focused_pane = pane;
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

test "failed closure and deletion preserve all live windows and panes" {
    var session = try Session.init(std.testing.allocator);
    defer session.deinit();
    const first = try session.createWindow("first");
    _ = try session.createWindow("second");
    try std.testing.expectError(error.JournalAppendFailed, session.journal.enableDurability("/nonexistent/yam/events.log"));
    const count = session.journal.events.items.len;
    try std.testing.expectError(error.JournalNeedsRecovery, session.closePane(first, 0, true, null));
    try std.testing.expectError(error.JournalNeedsRecovery, session.delete(null));
    try std.testing.expectEqual(@as(usize, 2), session.openCount());
    try std.testing.expectEqual(@as(usize, 1), session.active().paneCount());
    try std.testing.expectEqual(first, session.active_window);
    try std.testing.expectEqual(count, session.journal.events.items.len);
}

test "exiting the fourth split restores focus to its split partner" {
    var session = try Session.init(std.testing.allocator);
    defer session.deinit();
    const id = try session.createWindow("main");
    const window = session.active();
    _ = try window.splitFocused(.vertical);
    const partner = try window.splitFocused(.vertical);
    const fourth = try window.splitFocused(.vertical);
    try session.closePane(id, fourth, true, null);
    try std.testing.expectEqual(@as(usize, 3), window.paneCount());
    try std.testing.expectEqual(partner, window.focused_pane.?);
}

test "final pane exit commits closure and replacement selection together" {
    var session = try Session.init(std.testing.allocator);
    defer session.deinit();
    const first = try session.createWindow("first");
    const second = try session.createWindow("second");
    try session.closePane(first, 0, true, null);
    const facts = session.journal.events.items;
    const expected = [_]journal.Kind{ .pane_process_exited, .pane_closed, .window_closed, .window_selected };
    for (facts[facts.len - 4 ..], expected, 0..) |event, kind, index| {
        try std.testing.expectEqual(kind, event.kind);
        try std.testing.expectEqual(@as(u8, 4), event.batch_count);
        try std.testing.expectEqual(@as(u8, @intCast(index)), event.batch_index);
    }
    try std.testing.expectEqual(second, session.active_window);
    try std.testing.expect(session.windows[first] == null);
}

test "session deletion is one transaction without intermediate selection" {
    var session = try Session.init(std.testing.allocator);
    defer session.deinit();
    _ = try session.createWindow("first");
    _ = try session.createWindow("second");
    try session.delete(null);
    const facts = session.journal.events.items;
    try std.testing.expectEqual(@as(usize, 0), session.openCount());
    try std.testing.expectEqual(journal.Kind.session_deleted, facts[facts.len - 1].kind);
    for (facts[facts.len - 3 ..]) |event| try std.testing.expectEqual(@as(u8, 3), event.batch_count);
}

test "cross-window pane focus commits both choices together and rolls back on failure" {
    var session = try Session.init(std.testing.allocator);
    defer session.deinit();
    const first = try session.createWindow("first");
    const second = try session.createWindow("second");
    _ = try session.windows[second].?.splitFocused(.vertical);
    const before = session.journal.events.items.len;
    try session.focusPane(second, 0);
    const facts = session.journal.events.items[before..];
    try std.testing.expectEqual(@as(usize, 2), facts.len);
    try std.testing.expectEqual(@as(u8, 2), facts[0].batch_count);
    try std.testing.expectEqual(journal.Kind.window_selected, facts[0].kind);
    try std.testing.expectEqual(journal.Kind.pane_focused, facts[1].kind);
    try session.selectWindow(first);
    session.windows[second].?.focused_pane = 1;
    try std.testing.expectError(error.JournalAppendFailed, session.journal.enableDurability("/nonexistent/yam/events.log"));
    try std.testing.expectError(error.JournalNeedsRecovery, session.focusPane(second, 0));
    try std.testing.expectEqual(first, session.active_window);
    try std.testing.expectEqual(@as(u32, 1), session.windows[second].?.focused_pane.?);
}

test "layout picker rejects a layout that cannot fit without changing the live tree" {
    var session = try Session.init(std.testing.allocator);
    defer session.deinit();
    _ = try session.createWindow("work");
    _ = try session.active().splitFocused(.vertical);
    const count = session.journal.events.items.len;
    try std.testing.expectError(error.TerminalTooSmall, session.applyLayout(.columns, .{ .x = 0, .y = 0, .width = 2, .height = 24 }));
    try std.testing.expectEqual(count, session.journal.events.items.len);
    try std.testing.expectEqual(layout.SplitDirection.vertical, session.active().tree.nodes.items[session.active().tree.root.?].split.direction);
    try std.testing.expectError(error.JournalAppendFailed, session.journal.enableDurability("/nonexistent/yam/events.log"));
    try std.testing.expectError(error.JournalNeedsRecovery, session.applyLayout(.columns, .{ .x = 0, .y = 0, .width = 80, .height = 24 }));
    try std.testing.expectEqual(layout.SplitDirection.vertical, session.active().tree.nodes.items[session.active().tree.root.?].split.direction);
}

test "session preserves creation order when a window slot is reused" {
    var session = try Session.init(std.testing.allocator);
    defer session.deinit();
    const first = try session.createWindow("first");
    const middle = try session.createWindow("middle");
    const last = try session.createWindow("last");
    try session.closeWindow(middle, null);
    const replacement = try session.createWindow("replacement");
    try std.testing.expectEqual(first, session.orderedId(0).?);
    try std.testing.expectEqual(last, session.orderedId(1).?);
    try std.testing.expectEqual(replacement, session.orderedId(2).?);
}

test "failed resize commit leaves live geometry and focus unchanged" {
    var session = try Session.init(std.testing.allocator);
    defer session.deinit();
    _ = try session.createWindow("work");
    _ = try session.active().splitFocused(.vertical);
    const before = try @import("mux_geometry.zig").capture(&session.active().tree);
    const focus = session.active().focused_pane;
    try std.testing.expectError(error.JournalAppendFailed, session.journal.enableDurability("/nonexistent/yam/events.log"));
    try std.testing.expectError(error.JournalNeedsRecovery, session.resizePane(session.active_window, 0, .down, .{ .x = 0, .y = 0, .width = 80, .height = 24 }, 2));
    try std.testing.expectEqualDeep(before, try @import("mux_geometry.zig").capture(&session.active().tree));
    try std.testing.expectEqual(focus, session.active().focused_pane);
}

test "window lifecycle groups paired facts in atomic journal batches" {
    var session = try Session.init(std.testing.allocator);
    defer session.deinit();
    const first = try session.createWindow("first");
    try std.testing.expectEqual(@as(u8, 2), session.journal.events.items[1].batch_count);
    try std.testing.expectEqual(@as(u8, 1), session.journal.events.items[2].batch_index);
    const second = try session.createWindow("second");
    try session.closeWindow(first, null);
    const facts = session.journal.events.items;
    try std.testing.expectEqual(journal.Kind.window_closed, facts[facts.len - 2].kind);
    try std.testing.expectEqual(@as(u8, 2), facts[facts.len - 2].batch_count);
    try std.testing.expectEqual(journal.Kind.window_selected, facts[facts.len - 1].kind);
    try std.testing.expectEqual(@as(u8, 1), facts[facts.len - 1].batch_index);
    try std.testing.expectEqual(second, session.active_window);
}

test "failed window close batch leaves both windows installed" {
    var session = try Session.init(std.testing.allocator);
    defer session.deinit();
    const first = try session.createWindow("first");
    _ = try session.createWindow("second");
    try std.testing.expectError(error.JournalAppendFailed, session.journal.enableDurability("/nonexistent/yam/events.log"));
    const before = session.journal.events.items.len;
    try std.testing.expectError(error.JournalNeedsRecovery, session.closeWindow(first, null));
    try std.testing.expectEqual(@as(usize, 2), session.openCount());
    try std.testing.expectEqual(first, session.active_window);
    try std.testing.expectEqual(before, session.journal.events.items.len);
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
