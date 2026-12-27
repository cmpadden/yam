const std = @import("std");
const layout = @import("layout.zig");
const pane_bridge = @import("pane.zig");
const frame = @import("frame.zig");
const Size = @import("geometry.zig").Size;

pub const PaneId = layout.PaneId;

/// Maximum time a pane's synchronized-output hold (DEC mode 2026) may defer
/// extraction before yam renders anyway, preventing a wedged TUI from stalling
/// display updates indefinitely.
pub const render_hold_timeout_ms: u64 = 150;

/// Minimum idle duration before yam starts incremental scrollback compression
/// for a quiet pane.
pub const idle_compression_delay_ms: u64 = 2_000;

/// Migrating ownership means a Pane in Zig holds the process/PTY/terminal
/// handles that the C bridge (libghostty + forkpty) will attach. The model and
/// geometry are fully Zig; I/O is delegated to the C VT/PTY bridge.
pub const Pane = struct {
    handle: ?pane_bridge.Handle = null,
    /// Only a direct run has retained completion. The child and the PTY can
    /// end independently (e.g. descendants may still hold the slave open).
    run: ?Run = null,

    /// Cached pane-local semantic image. libghostty updates only dirty rows.
    render_frame: ?frame.Frame = null,
    /// A timed-out DEC synchronized-output hold cannot rearm until reset.
    render_hold: union(enum) { off, pending: u64, expired } = .off,
    /// Compression activity token last observed for idle scrollback compression.
    last_compression_activity: u64 = 0,
    last_activity_ms: u64 = 0,
    compression_complete: bool = false,
    /// Bytes accepted from outer-terminal input but not yet accepted by this
    /// nonblocking PTY. Keeping this ordered queue makes EAGAIN lossless.
    pending_input: std.ArrayListUnmanaged(u8) = .empty,
    input_start: usize = 0,
    applied_size: ?Size = null,
    open: bool = false,
    rect: layout.Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },

    pub const Run = struct {
        exit: ?pane_bridge.Handle.Exit = null,
        output: enum { open, eof, failed } = .open,

        pub fn settled(self: Run) bool {
            return self.exit != null and self.output != .open;
        }
    };

    pub fn deinit(self: *Pane) void {
        if (self.handle) |*handle| handle.deinit();
        if (self.render_frame) |*render_frame| render_frame.deinit();
        self.pending_input.deinit(std.heap.c_allocator);
        self.* = .{};
    }

    /// Synchronize render-hold timing with the pane's current mode 2026 state.
    pub fn updateRenderHold(self: *Pane, now_ms: u64) void {
        const held = if (self.handle) |handle| handle.renderHeld() else false;
        if (held) {
            if (self.render_hold == .off) self.render_hold = .{ .pending = now_ms +| render_hold_timeout_ms };
        } else self.render_hold = .off;
    }

    /// True while a synchronized-output hold is active and within its timeout.
    pub fn renderDeferred(self: *const Pane, now_ms: u64) bool {
        return now_ms < (self.renderHoldDeadline() orelse return false);
    }

    pub fn renderHoldDeadline(self: *const Pane) ?u64 {
        if (self.render_hold != .pending) return null;
        const handle = self.handle orelse return null;
        return if (handle.renderHeld()) self.render_hold.pending else null;
    }

    pub fn expireRenderHold(self: *Pane, now_ms: u64) bool {
        const deadline = self.renderHoldDeadline() orelse return false;
        if (now_ms < deadline) return false;
        self.render_hold = .expired;
        return true;
    }

    /// Perform at most one bounded incremental scrollback compression step
    /// once the pane has remained quiet past `idle_compression_delay_ms`.
    /// Returns true if compression work ran this turn.
    pub fn stepIdleCompression(self: *Pane, now_ms: u64) bool {
        const handle = self.handle orelse return false;
        const activity = handle.compressionActivity();
        if (activity != self.last_compression_activity or self.last_activity_ms == 0) {
            self.last_compression_activity = activity;
            self.last_activity_ms = now_ms;
            self.compression_complete = false;
            return false;
        }
        if (self.compression_complete) return false;
        if (now_ms -| self.last_activity_ms < idle_compression_delay_ms) return false;
        switch (handle.compressIncremental()) {
            .pending => return true,
            .complete, .unsupported => {
                self.compression_complete = true;
                return true;
            },
        }
    }

    pub fn resizeHandle(self: *Pane, size: Size) !void {
        if (std.meta.eql(self.applied_size, @as(?Size, size))) return;
        const handle = self.handle orelse return;
        // The bridge can fail after updating Ghostty, so rollback must reapply
        // the previous size even on failure.
        self.applied_size = size;
        try handle.resizePixels(size.columns, size.rows, size.cell_width, size.cell_height);
    }

    pub fn ensureRenderFrame(self: *Pane, columns: usize, rows: usize) !*frame.Frame {
        if (self.render_frame) |*render_frame| {
            if (render_frame.width == columns and render_frame.height == rows) return render_frame;
            render_frame.deinit();
            self.render_frame = null;
        }
        self.render_frame = try frame.Frame.init(std.heap.c_allocator, columns, rows);
        return &self.render_frame.?;
    }

    pub const max_input_bytes = 64 * 1024;

    pub fn prepareInput(self: *Pane, length: usize) !void {
        if (self.run) |run| if (run.exit != null or run.output != .open) return error.RunInputClosed;
        // A reaped shell can remain in the durable layout at journal capacity.
        if (self.handle) |handle| if (handle.fd() < 0) return error.RunInputClosed;
        const pending = self.pending_input.items.len - self.input_start;
        if (length > max_input_bytes -| pending) return error.PaneInputBackpressure;
        if (self.input_start != 0) {
            std.mem.copyForwards(u8, self.pending_input.items[0..pending], self.pending_input.items[self.input_start..]);
            self.pending_input.items.len = pending;
            self.input_start = 0;
        }
        if (self.pending_input.capacity < pending + length) try self.pending_input.ensureTotalCapacityPrecise(std.heap.c_allocator, pending + length);
    }

    pub fn queueInput(self: *Pane, bytes: []const u8) !void {
        try self.prepareInput(bytes.len);
        self.pending_input.appendSliceAssumeCapacity(bytes);
    }

    pub fn flushInput(self: *Pane) !bool {
        const handle = self.handle orelse return true;
        const remaining = self.pending_input.items[self.input_start..];
        if (remaining.len == 0) return true;
        const written = try handle.write(remaining);
        self.input_start += written;
        if (self.input_start == self.pending_input.items.len) {
            self.pending_input.clearRetainingCapacity();
            self.input_start = 0;
            return true;
        }
        if (self.input_start >= 4096) {
            const count = self.pending_input.items.len - self.input_start;
            std.mem.copyForwards(u8, self.pending_input.items[0..count], self.pending_input.items[self.input_start..]);
            self.pending_input.items.len = count;
            self.input_start = 0;
        }
        return false;
    }

    pub fn inputPending(self: *const Pane) bool {
        return self.input_start < self.pending_input.items.len;
    }

    pub fn discardInput(self: *Pane) void {
        self.pending_input.clearRetainingCapacity();
        self.input_start = 0;
    }
};

test "a synchronized output deadline is consumed once until the mode is reset" {
    const c = @import("c");
    var pane: Pane = .{ .handle = try pane_bridge.Handle.spawn("/bin/sh", 80, 24) };
    defer pane.deinit();
    const term: c.GhosttyTerminal = @ptrCast(pane.handle.?.terminal());
    const enable = "\x1b[?2026h";
    const disable = "\x1b[?2026l";
    c.ghostty_terminal_vt_write(term, enable.ptr, enable.len);
    pane.updateRenderHold(10);
    const deadline = 10 + render_hold_timeout_ms;
    try std.testing.expectEqual(deadline, pane.renderHoldDeadline().?);
    try std.testing.expect(pane.renderDeferred(deadline - 1));
    try std.testing.expect(pane.expireRenderHold(deadline));
    try std.testing.expect(!pane.expireRenderHold(deadline + 1));
    pane.updateRenderHold(deadline + 1);
    try std.testing.expectEqual(null, pane.renderHoldDeadline());
    c.ghostty_terminal_vt_write(term, disable.ptr, disable.len);
    pane.updateRenderHold(deadline + 2);
    c.ghostty_terminal_vt_write(term, enable.ptr, enable.len);
    pane.updateRenderHold(deadline + 3);
    try std.testing.expectEqual(deadline + 3 + render_hold_timeout_ms, pane.renderHoldDeadline().?);
}

test "pane input queues have a hard bound and preserve accepted byte order" {
    var pane: Pane = .{};
    defer pane.deinit();
    try pane.queueInput(&@as([Pane.max_input_bytes]u8, @splat('x')));
    try std.testing.expectError(error.PaneInputBackpressure, pane.queueInput("y"));
    try std.testing.expectEqual(@as(usize, Pane.max_input_bytes), pane.pending_input.items.len);
    pane.input_start = Pane.max_input_bytes - 1;
    try pane.queueInput("y");
    try std.testing.expectEqualStrings("xy", pane.pending_input.items);
}

pub const NameMax = 64;

pub const Window = struct {
    allocator: std.mem.Allocator,
    name: [NameMax]u8 = @splat(0),
    tree: layout.Tree,
    panes: std.AutoHashMapUnmanaged(PaneId, Pane) = .empty,
    focused_pane: ?PaneId = null,
    // Live view only. The tree and pane rects retain their split geometry so
    // navigation and unzoom use the same layout, even after a terminal resize.
    zoomed: bool = false,
    viewport: layout.Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    open: bool = false,

    pub fn init(allocator: std.mem.Allocator, name: []const u8) Window {
        var window: Window = .{
            .allocator = allocator,
            .tree = layout.Tree.init(allocator),
        };
        const count = @min(name.len, NameMax - 1);
        @memcpy(window.name[0..count], name[0..count]);
        window.name[count] = 0;
        return window;
    }

    pub fn deinit(self: *Window) void {
        var iterator = self.panes.valueIterator();
        while (iterator.next()) |pane| pane.deinit();
        self.tree.deinit();
        self.panes.deinit(self.allocator);
        self.* = undefined;
    }

    /// Add the first full-screen pane. Returns its id.
    pub fn createInitialPane(self: *Window) !PaneId {
        const pane_id = try self.tree.createInitialPane();
        try self.panes.put(self.allocator, pane_id, .{ .open = true });
        self.focused_pane = pane_id;
        self.open = true;
        return pane_id;
    }

    /// Split the focused pane (or any pane) in half. Returns the new pane id.
    pub fn splitFocused(self: *Window, direction: layout.SplitDirection) !PaneId {
        const target = self.focused_pane orelse return error.NoFocusedPane;
        const new_pane = try self.tree.splitPane(target, direction);
        try self.panes.put(self.allocator, new_pane, .{ .open = true });
        self.focused_pane = new_pane;
        self.zoomed = false;
        return new_pane;
    }

    pub fn activity(self: *const Window) pane_bridge.Activity {
        var result: pane_bridge.Activity = .none;
        var panes = self.panes.valueIterator();
        while (panes.next()) |pane| {
            const handle = pane.handle orelse continue;
            result = result.summarize(handle.programStatus().activity());
            if (result == .blocked) break;
        }
        return result;
    }

    pub fn attachHandle(self: *Window, pane: PaneId, handle: pane_bridge.Handle) !void {
        const entry = self.panes.getPtr(pane) orelse return error.PaneNotFound;
        if (entry.handle != null) return error.HandleAlreadyAttached;
        entry.handle = handle;
    }

    pub fn removePane(self: *Window, pane: PaneId) bool {
        if (!self.tree.removePane(pane)) return false;
        if (self.panes.getPtr(pane)) |entry| entry.deinit();
        _ = self.panes.remove(pane);
        if (self.focused_pane == pane or self.paneCount() <= 1) self.zoomed = false;
        if (self.focused_pane == pane) {
            // Re-derive a focused pane from the (possibly collapsed) tree.
            self.focused_pane = self.firstPaneId();
            self.open = self.focused_pane != null;
        }
        return true;
    }

    /// Recompute every pane rectangle and the mux separators for `bounds`,
    /// storing rects on the panes. Returns the separator rectangles so the
    /// renderer can draw them.
    pub fn computeRects(self: *Window, bounds: layout.Rect, separators: *std.ArrayListUnmanaged(layout.Separator)) !void {
        var rects: std.AutoHashMapUnmanaged(PaneId, layout.Rect) = .empty;
        defer rects.deinit(self.allocator);
        try self.tree.assignRects(bounds, &rects, separators);
        var it = rects.iterator();
        while (it.next()) |entry| {
            if (self.panes.getPtr(entry.key_ptr.*)) |pane| pane.rect = entry.value_ptr.*;
            // A pane ID may have been removed but still owned by tree; ignore.
        }
    }

    pub fn visibleRect(self: *const Window, id: PaneId, split_rect: layout.Rect) ?layout.Rect {
        if (!self.zoomed) return split_rect;
        return if (id == self.focused_pane) self.viewport else null;
    }

    pub fn focusedRect(self: *const Window) ?layout.Rect {
        const id = self.focused_pane orelse return null;
        const pane = self.panes.getPtr(id) orelse return null;
        return self.visibleRect(id, pane.rect);
    }

    pub fn paneCount(self: *const Window) usize {
        return self.panes.count();
    }

    pub fn focusNext(self: *Window) void {
        const current = self.focused_pane orelse return;
        var candidate: ?PaneId = null;
        var wrapped: ?PaneId = null;
        var iterator = self.panes.keyIterator();
        while (iterator.next()) |pane| {
            if (wrapped == null or pane.* < wrapped.?) wrapped = pane.*;
            if (pane.* > current and (candidate == null or pane.* < candidate.?)) candidate = pane.*;
        }
        self.focused_pane = candidate orelse wrapped;
    }

    /// Grow the focused pane toward `direction` by `amount` cells. The tree
    /// chooses the nearest ancestor separator bordering that direction.
    pub fn resizeFocused(self: *Window, direction: Direction, bounds: layout.Rect, amount: u16) bool {
        const pane = self.focused_pane orelse return false;
        return self.tree.resizePane(pane, switch (direction) {
            .left => .left,
            .right => .right,
            .up => .up,
            .down => .down,
        }, bounds, amount);
    }

    pub fn focusDirection(self: *Window, direction: Direction) void {
        const current_id = self.focused_pane orelse return;
        const current = (self.panes.get(current_id) orelse return).rect;
        var best: ?PaneId = null;
        var best_overlap = false;
        var best_distance: u32 = std.math.maxInt(u32);
        var best_offset: u32 = std.math.maxInt(u32);
        var iterator = self.panes.iterator();
        while (iterator.next()) |entry| {
            if (entry.key_ptr.* == current_id or !entry.value_ptr.open) continue;
            const candidate = entry.value_ptr.rect;
            const valid = switch (direction) {
                .left => candidate.right() <= current.x,
                .right => candidate.x >= current.right(),
                .up => candidate.bottom() <= current.y,
                .down => candidate.y >= current.bottom(),
            };
            if (!valid) continue;
            const horizontal = direction == .left or direction == .right;
            const overlap = if (horizontal)
                rangesOverlap(current.y, current.bottom(), candidate.y, candidate.bottom())
            else
                rangesOverlap(current.x, current.right(), candidate.x, candidate.right());
            const distance: u32 = switch (direction) {
                .left => current.x - candidate.right(),
                .right => candidate.x - current.right(),
                .up => current.y - candidate.bottom(),
                .down => candidate.y - current.bottom(),
            };
            const offset = if (horizontal)
                centerDistance(current.y, current.height, candidate.y, candidate.height)
            else
                centerDistance(current.x, current.width, candidate.x, candidate.width);
            if (best == null or (overlap and !best_overlap) or
                (overlap == best_overlap and (distance < best_distance or
                    (distance == best_distance and (offset < best_offset or
                        (offset == best_offset and entry.key_ptr.* < best.?))))))
            {
                best = entry.key_ptr.*;
                best_overlap = overlap;
                best_distance = distance;
                best_offset = offset;
            }
        }
        if (best) |pane| self.focused_pane = pane;
    }

    pub fn nameSlice(self: *const Window) []const u8 {
        return self.name[0..(std.mem.indexOfScalar(u8, &self.name, 0) orelse NameMax)];
    }

    fn firstPaneId(self: *const Window) ?PaneId {
        // Selection cannot depend on runtime node indices: checkpoints compact
        // the tree, so replay must derive the same replacement from pane IDs.
        var first: ?PaneId = null;
        var panes = self.panes.keyIterator();
        while (panes.next()) |pane| if (first == null or pane.* < first.?) {
            first = pane.*;
        };
        return first;
    }
};

pub const Direction = enum { left, right, up, down };

fn rangesOverlap(a_start: u16, a_end: u16, b_start: u16, b_end: u16) bool {
    return a_start < b_end and b_start < a_end;
}

fn centerDistance(a_start: u16, a_size: u16, b_start: u16, b_size: u16) u32 {
    const a_center = @as(u32, a_start) * 2 + a_size;
    const b_center = @as(u32, b_start) * 2 + b_size;
    return if (a_center > b_center) a_center - b_center else b_center - a_center;
}

test "window splits and reassigns focused pane" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var window = Window.init(allocator, "main");
    defer window.deinit();
    const zero = try window.createInitialPane();
    try std.testing.expectEqual(zero, window.focused_pane.?);

    const one = try window.splitFocused(.vertical);
    try std.testing.expect(one != zero);
    try std.testing.expectEqual(one, window.focused_pane.?);
    try std.testing.expectEqual(@as(usize, 2), window.paneCount());
}

test "directional focus follows nested geometry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var window = Window.init(allocator, "main");
    defer window.deinit();
    const top = try window.createInitialPane();
    const lower_left = try window.splitFocused(.vertical);
    const lower_right = try window.splitFocused(.horizontal);
    var separators: std.ArrayListUnmanaged(layout.Separator) = .empty;
    defer separators.deinit(allocator);
    try window.computeRects(.{ .x = 0, .y = 0, .width = 81, .height = 25 }, &separators);

    window.focused_pane = top;
    window.focusDirection(.down);
    try std.testing.expectEqual(lower_left, window.focused_pane.?);
    window.focusDirection(.right);
    try std.testing.expectEqual(lower_right, window.focused_pane.?);
    window.focusDirection(.up);
    try std.testing.expectEqual(top, window.focused_pane.?);
}

test "removing the focused pane collapses the tree" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var window = Window.init(allocator, "main");
    defer window.deinit();
    _ = try window.createInitialPane();
    _ = try window.splitFocused(.horizontal);
    const remove = window.focused_pane.?;
    try std.testing.expect(window.removePane(remove));
    try std.testing.expectEqual(@as(usize, 1), window.paneCount());
    try std.testing.expect(window.focused_pane != null);
}
