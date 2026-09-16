const std = @import("std");

pub const PaneId = u32;
pub const NodeId = u32;

pub const Rect = struct {
    x: u16,
    y: u16,
    width: u16,
    height: u16,

    pub fn right(self: Rect) u16 {
        return self.x + self.width;
    }

    pub fn bottom(self: Rect) u16 {
        return self.y + self.height;
    }
};

/// `vertical` creates top/bottom children and a horizontal separator. This
/// follows tmux's `split-window -v` terminology. `horizontal` is left/right.
pub const SplitDirection = enum { vertical, horizontal };

pub const Node = union(enum) {
    pane: PaneId,
    split: struct {
        direction: SplitDirection,
        /// First child share, in thousandths. This avoids float drift while
        /// leaving room for interactive resize later. Initial splits are 500.
        first_per_mille: u16 = 500,
        first: NodeId,
        second: NodeId,
    },
};

pub const Separator = struct {
    rect: Rect,
    direction: SplitDirection,
};

/// A window-local binary split tree. Nodes are stable by index: nodes are
/// never compacted while live, so PTY/input/render state may retain NodeId.
pub const Tree = struct {
    allocator: std.mem.Allocator,
    nodes: std.ArrayListUnmanaged(Node) = .empty,
    root: ?NodeId = null,
    next_pane_id: PaneId = 0,

    pub fn init(allocator: std.mem.Allocator) Tree {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Tree) void {
        self.nodes.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn createInitialPane(self: *Tree) !PaneId {
        std.debug.assert(self.root == null);
        const pane = self.allocatePane();
        self.root = try self.append(.{ .pane = pane });
        return pane;
    }

    /// Split the leaf containing `target` in half. The existing pane remains
    /// first; `new_pane` is second, matching expected tmux split placement.
    pub fn splitPane(self: *Tree, target: PaneId, direction: SplitDirection) !PaneId {
        const leaf = self.findPane(target) orelse return error.PaneNotFound;
        const new_pane = self.allocatePane();
        const old_leaf = try self.append(.{ .pane = target });
        const new_leaf = try self.append(.{ .pane = new_pane });
        self.nodes.items[leaf] = .{ .split = .{
            .direction = direction,
            .first = old_leaf,
            .second = new_leaf,
        } };
        return new_pane;
    }

    /// Remove `pane` and collapse each parent split containing the resulting
    /// empty branch. Returns false only if the pane did not exist. When the
    /// final pane is removed, root becomes null.
    pub fn removePane(self: *Tree, pane: PaneId) bool {
        const result = self.removeFrom(self.root, pane) orelse return false;
        self.root = result.node;
        return result.removed;
    }

    pub fn assignRects(self: *const Tree, bounds: Rect, pane_rects: *std.AutoHashMapUnmanaged(PaneId, Rect), separators: *std.ArrayListUnmanaged(Separator)) !void {
        pane_rects.clearRetainingCapacity();
        separators.clearRetainingCapacity();
        if (self.root) |root| try self.assignNode(root, bounds, pane_rects, separators);
    }

    fn allocatePane(self: *Tree) PaneId {
        const pane = self.next_pane_id;
        self.next_pane_id += 1;
        return pane;
    }

    fn append(self: *Tree, node: Node) !NodeId {
        if (self.nodes.items.len > std.math.maxInt(NodeId)) return error.TooManyNodes;
        try self.nodes.append(self.allocator, node);
        return @intCast(self.nodes.items.len - 1);
    }

    fn findPane(self: *const Tree, pane: PaneId) ?NodeId {
        return self.findPaneFrom(self.root, pane);
    }

    fn findPaneFrom(self: *const Tree, maybe_node: ?NodeId, pane: PaneId) ?NodeId {
        const node_id = maybe_node orelse return null;
        return switch (self.nodes.items[node_id]) {
            .pane => |candidate| if (candidate == pane) node_id else null,
            .split => |split| self.findPaneFrom(split.first, pane) orelse self.findPaneFrom(split.second, pane),
        };
    }

    const Removal = struct { node: ?NodeId, removed: bool };

    fn removeFrom(self: *Tree, node_id: ?NodeId, pane: PaneId) ?Removal {
        const id = node_id orelse return .{ .node = null, .removed = false };
        switch (self.nodes.items[id]) {
            .pane => |candidate| return if (candidate == pane)
                .{ .node = null, .removed = true }
            else
                .{ .node = id, .removed = false },
            .split => |split| {
                const first = self.removeFrom(split.first, pane) orelse return null;
                if (first.removed) {
                    if (first.node) |survivor| self.nodes.items[id].split.first = survivor;
                    return .{ .node = first.node orelse split.second, .removed = true };
                }
                const second = self.removeFrom(split.second, pane) orelse return null;
                if (second.removed) {
                    if (second.node) |survivor| self.nodes.items[id].split.second = survivor;
                    return .{ .node = second.node orelse split.first, .removed = true };
                }
                return .{ .node = id, .removed = false };
            },
        }
    }

    fn assignNode(self: *const Tree, node_id: NodeId, rect: Rect, pane_rects: *std.AutoHashMapUnmanaged(PaneId, Rect), separators: *std.ArrayListUnmanaged(Separator)) !void {
        switch (self.nodes.items[node_id]) {
            .pane => |pane| try pane_rects.put(self.allocator, pane, rect),
            .split => |split| {
                const total = if (split.direction == .vertical) rect.height else rect.width;
                if (total < 3) return error.TerminalTooSmall;
                const available = total - 1; // mux-owned separator row/column
                const first_size: u16 = @max(1, @min(available - 1, @as(u16, @intCast((@as(u32, available) * split.first_per_mille) / 1000))));
                const second_size = available - first_size;
                var first = rect;
                var second = rect;
                var separator = Rect{ .x = rect.x, .y = rect.y, .width = 1, .height = 1 };
                if (split.direction == .vertical) {
                    first.height = first_size;
                    second.y += first_size + 1;
                    second.height = second_size;
                    separator.y += first_size;
                    separator.width = rect.width;
                } else {
                    first.width = first_size;
                    second.x += first_size + 1;
                    second.width = second_size;
                    separator.x += first_size;
                    separator.height = rect.height;
                }
                try separators.append(self.allocator, .{ .rect = separator, .direction = split.direction });
                try self.assignNode(split.first, first, pane_rects, separators);
                try self.assignNode(split.second, second, pane_rects, separators);
            },
        }
    }
};

test "nested splits divide only the focused leaf" {
    var tree = Tree.init(std.testing.allocator);
    defer tree.deinit();
    const zero = try tree.createInitialPane();
    const one = try tree.splitPane(zero, .vertical);
    const two = try tree.splitPane(one, .horizontal);

    var rects: std.AutoHashMapUnmanaged(PaneId, Rect) = .empty;
    defer rects.deinit(std.testing.allocator);
    var separators: std.ArrayListUnmanaged(Separator) = .empty;
    defer separators.deinit(std.testing.allocator);
    try tree.assignRects(.{ .x = 0, .y = 0, .width = 81, .height = 25 }, &rects, &separators);

    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .width = 81, .height = 12 }, rects.get(zero).?);
    try std.testing.expectEqual(Rect{ .x = 0, .y = 13, .width = 40, .height = 12 }, rects.get(one).?);
    try std.testing.expectEqual(Rect{ .x = 41, .y = 13, .width = 40, .height = 12 }, rects.get(two).?);
    try std.testing.expectEqual(@as(usize, 2), separators.items.len);
}

test "removing a pane promotes its sibling subtree" {
    var tree = Tree.init(std.testing.allocator);
    defer tree.deinit();
    const zero = try tree.createInitialPane();
    const one = try tree.splitPane(zero, .vertical);
    const two = try tree.splitPane(one, .horizontal);
    try std.testing.expect(tree.removePane(zero));

    var rects: std.AutoHashMapUnmanaged(PaneId, Rect) = .empty;
    defer rects.deinit(std.testing.allocator);
    var separators: std.ArrayListUnmanaged(Separator) = .empty;
    defer separators.deinit(std.testing.allocator);
    try tree.assignRects(.{ .x = 0, .y = 0, .width = 80, .height = 24 }, &rects, &separators);

    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .width = 39, .height = 24 }, rects.get(one).?);
    try std.testing.expectEqual(Rect{ .x = 40, .y = 0, .width = 40, .height = 24 }, rects.get(two).?);
    try std.testing.expectEqual(@as(usize, 1), separators.items.len);
}
