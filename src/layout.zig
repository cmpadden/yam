const std = @import("std");

pub const PaneId = u32;
pub const NodeId = u32;
pub const max_nodes = 256;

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
pub const ResizeDirection = enum { left, right, up, down };

/// These tags and their transformations are part of journal replay. New
/// arrangements can add tags; existing tags must retain their meaning.
pub const Preset = enum {
    columns,
    rows,
    main_left,
    main_top,
    tiled,
    fibonacci,

    pub const all = std.enums.values(Preset);

    pub fn label(self: Preset) []const u8 {
        return switch (self) {
            .columns => "Even columns",
            .rows => "Even rows",
            .main_left => "Main left",
            .main_top => "Main top",
            .tiled => "Tiled",
            .fibonacci => "Fibonacci",
        };
    }

    pub fn arrange(self: Preset, source: *const Tree, allocator: std.mem.Allocator) !Tree {
        var ids: [(max_nodes + 1) / 2]PaneId = undefined;
        const panes = source.panesInLayoutOrder(&ids);
        if (panes.len < 2) return error.NotEnoughPanes;
        var result = Tree.init(allocator);
        errdefer result.deinit();
        result.next_pane_id = source.next_pane_id;
        try result.nodes.ensureTotalCapacityPrecise(allocator, panes.len * 2 - 1);
        result.root = switch (self) {
            .columns => strip(&result, panes, .horizontal),
            .rows => strip(&result, panes, .vertical),
            .main_left, .main_top => blk: {
                const direction: SplitDirection = if (self == .main_left) .horizontal else .vertical;
                const first = leaf(&result, panes[0]);
                const second = strip(&result, panes[1..], if (direction == .horizontal) .vertical else .horizontal);
                break :blk branch(&result, direction, 600, first, second);
            },
            .tiled => blk: {
                var width: usize = 1;
                while (width * width < panes.len) width += 1;
                const height = (panes.len + width - 1) / width;
                break :blk tiles(&result, panes, width, height);
            },
            .fibonacci => fibonacciDwindle(&result, panes, .horizontal),
        };
        return result;
    }

    fn leaf(tree: *Tree, id: PaneId) NodeId {
        tree.nodes.appendAssumeCapacity(.{ .pane = id });
        return @intCast(tree.nodes.items.len - 1);
    }

    fn branch(tree: *Tree, direction: SplitDirection, ratio: u16, first: NodeId, second: NodeId) NodeId {
        tree.nodes.appendAssumeCapacity(.{ .split = .{ .direction = direction, .first_per_mille = ratio, .first = first, .second = second } });
        return @intCast(tree.nodes.items.len - 1);
    }

    fn share(first: usize, total: usize) u16 {
        return @intCast((1000 * first + total / 2) / total);
    }

    fn strip(tree: *Tree, panes: []const PaneId, direction: SplitDirection) NodeId {
        if (panes.len == 1) return leaf(tree, panes[0]);
        const middle = panes.len / 2;
        const first = strip(tree, panes[0..middle], direction);
        const second = strip(tree, panes[middle..], direction);
        return branch(tree, direction, share(middle, panes.len), first, second);
    }

    /// Carve the next pane from the remaining space in alternating axes.
    /// Keeping the remainder second preserves pane order on repeated applies.
    fn fibonacciDwindle(tree: *Tree, panes: []const PaneId, direction: SplitDirection) NodeId {
        const first = leaf(tree, panes[0]);
        if (panes.len == 1) return first;
        const second = fibonacciDwindle(tree, panes[1..], if (direction == .horizontal) .vertical else .horizontal);
        return branch(tree, direction, 618, first, second);
    }

    fn tiles(tree: *Tree, panes: []const PaneId, width: usize, rows: usize) NodeId {
        if (rows == 1) return strip(tree, panes, .horizontal);
        const middle = rows / 2;
        const first = tiles(tree, panes[0 .. middle * width], width, middle);
        const second = tiles(tree, panes[middle * width ..], width, rows - middle);
        return branch(tree, .vertical, share(middle, rows), first, second);
    }
};

test "repeated split and close compacts historical nodes without reusing pane identities" {
    var tree = Tree.init(std.testing.allocator);
    defer tree.deinit();
    const first = try tree.createInitialPane();
    for (0..1024) |index| {
        const added = try tree.splitPane(first, .vertical);
        try std.testing.expectEqual(@as(PaneId, @intCast(index + 1)), added);
        try std.testing.expect(tree.removePane(added));
        try std.testing.expect(tree.nodes.items.len <= max_nodes);
    }
    var canonical = try tree.cloneLive(std.testing.allocator);
    defer canonical.deinit();
    try std.testing.expectEqual(@as(usize, 1), canonical.nodes.items.len);
    try std.testing.expectEqual(tree.next_pane_id, canonical.next_pane_id);
}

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

/// A window-local binary split tree. Pane identities survive compaction;
/// node indices are internal to a tree value and must never escape it.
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

    /// Bounded canonical copy of the rooted graph. Historical unreachable
    /// nodes are discarded; all validation/allocation precedes publication.
    pub fn cloneLive(self: *const Tree, allocator: std.mem.Allocator) !Tree {
        var result = Tree.init(allocator);
        errdefer result.deinit();
        result.next_pane_id = self.next_pane_id;
        const root = self.root orelse return result;
        var order: [max_nodes]NodeId = undefined;
        var stack: [max_nodes]NodeId = undefined;
        var count: usize = 0;
        var pending: usize = 1;
        stack[0] = root;
        while (pending != 0) {
            pending -= 1;
            const id = stack[pending];
            if (count == max_nodes or id >= self.nodes.items.len) return error.InvalidTree;
            for (order[0..count]) |seen| if (seen == id) return error.InvalidTree;
            order[count] = id;
            count += 1;
            switch (self.nodes.items[id]) {
                .pane => {},
                .split => |split| {
                    if (pending + 2 > stack.len) return error.InvalidTree;
                    stack[pending] = split.second;
                    stack[pending + 1] = split.first;
                    pending += 2;
                },
            }
        }
        try result.nodes.ensureTotalCapacityPrecise(allocator, count);
        for (order[0..count]) |id| {
            var node = self.nodes.items[id];
            if (node == .split) {
                node.split.first = remapNode(order[0..count], node.split.first).?;
                node.split.second = remapNode(order[0..count], node.split.second).?;
            }
            result.nodes.appendAssumeCapacity(node);
        }
        result.root = 0;
        var validation = try result.validate(allocator);
        validation.deinit(allocator);
        return result;
    }

    fn remapNode(order: []const NodeId, old: NodeId) ?NodeId {
        for (order, 0..) |id, index| if (id == old) return @intCast(index);
        return null;
    }

    /// Split the leaf containing `target` in half. The existing pane remains
    /// first; `new_pane` is second, matching expected tmux split placement.
    pub fn splitPane(self: *Tree, target: PaneId, direction: SplitDirection) !PaneId {
        if (self.next_pane_id == std.math.maxInt(PaneId)) return error.PaneIdentityExhausted;
        if (self.nodes.items.len + 2 > max_nodes) {
            var compact = try self.cloneLive(self.allocator);
            errdefer compact.deinit();
            if (compact.nodes.items.len + 2 > max_nodes) return error.TooManyNodes;
            const pane = try compact.splitPane(target, direction);
            self.deinit();
            self.* = compact;
            return pane;
        }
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

    /// First pane in layout order from the sibling branch that expands when
    /// `pane` is removed. A lone pane has no sibling.
    pub fn paneInSiblingSplit(self: *const Tree, pane: PaneId) ?PaneId {
        const sibling = self.findSibling(self.root orelse return null, pane, null) orelse return null;
        var first: [1]PaneId = undefined;
        _ = self.collectPanes(sibling, &first);
        return first[0];
    }

    fn findSibling(self: *const Tree, node: NodeId, pane: PaneId, sibling: ?NodeId) ?NodeId {
        return switch (self.nodes.items[node]) {
            .pane => |id| if (id == pane) sibling else null,
            .split => |split| self.findSibling(split.first, pane, split.second) orelse
                self.findSibling(split.second, pane, split.first),
        };
    }

    /// Fill the output with live panes in split order: left before right and
    /// top before bottom at each split. Stops when the output is full.
    pub fn panesInLayoutOrder(self: *const Tree, out: []PaneId) []PaneId {
        const root = self.root orelse return out[0..0];
        return out[0..self.collectPanes(root, out)];
    }

    fn collectPanes(self: *const Tree, node: NodeId, out: []PaneId) usize {
        if (out.len == 0) return 0;
        switch (self.nodes.items[node]) {
            .pane => |pane| {
                out[0] = pane;
                return 1;
            },
            .split => |split| {
                const count = self.collectPanes(split.first, out);
                return count + self.collectPanes(split.second, out[count..]);
            },
        }
    }

    pub fn assignRects(self: *const Tree, bounds: Rect, pane_rects: *std.AutoHashMapUnmanaged(PaneId, Rect), separators: *std.ArrayListUnmanaged(Separator)) !void {
        pane_rects.clearRetainingCapacity();
        separators.clearRetainingCapacity();
        if (self.root) |root| try self.assignNode(root, bounds, pane_rects, separators);
    }

    /// Move the closest split boundary bordering `pane` by `amount` cells.
    /// A direction grows the focused pane toward that edge, matching tmux's
    /// resize-pane semantics. Returns false when no matching boundary exists.
    pub fn resizePane(self: *Tree, pane: PaneId, direction: ResizeDirection, bounds: Rect, amount: u16) bool {
        const root = self.root orelse return false;
        return self.resizeNode(root, pane, direction, bounds, @max(amount, 1)) == .resized;
    }

    pub const Validation = struct {
        pane_ids: []PaneId,

        pub fn deinit(self: *Validation, allocator: std.mem.Allocator) void {
            allocator.free(self.pane_ids);
            self.* = undefined;
        }
    };

    /// Validates a serialized tree iteratively so malformed cycles cannot
    /// recurse into the process stack. Every node must have exactly one path
    /// from the root and every pane ID must remain below next_pane_id.
    pub fn validate(self: *const Tree, allocator: std.mem.Allocator) !Validation {
        const root = self.root orelse return error.InvalidTree;
        if (self.nodes.items.len == 0 or @as(usize, root) >= self.nodes.items.len) return error.InvalidTree;
        const visited = try allocator.alloc(bool, self.nodes.items.len);
        defer allocator.free(visited);
        @memset(visited, false);
        var stack: std.ArrayListUnmanaged(NodeId) = .empty;
        defer stack.deinit(allocator);
        try stack.append(allocator, root);
        var panes: std.ArrayListUnmanaged(PaneId) = .empty;
        errdefer panes.deinit(allocator);
        var seen_panes: std.AutoHashMapUnmanaged(PaneId, void) = .empty;
        defer seen_panes.deinit(allocator);

        var visited_count: usize = 0;
        var maximum_pane: PaneId = 0;
        while (stack.pop()) |node_id| {
            if (@as(usize, node_id) >= self.nodes.items.len or visited[node_id]) return error.InvalidTree;
            visited[node_id] = true;
            visited_count += 1;
            switch (self.nodes.items[node_id]) {
                .pane => |pane| {
                    if (seen_panes.contains(pane)) return error.InvalidTree;
                    try seen_panes.put(allocator, pane, {});
                    try panes.append(allocator, pane);
                    maximum_pane = @max(maximum_pane, pane);
                },
                .split => |split| {
                    if (split.first_per_mille == 0 or split.first_per_mille >= 1000) return error.InvalidTree;
                    try stack.append(allocator, split.second);
                    try stack.append(allocator, split.first);
                },
            }
        }
        if (visited_count != self.nodes.items.len or panes.items.len == 0 or self.next_pane_id <= maximum_pane) return error.InvalidTree;
        return .{ .pane_ids = try panes.toOwnedSlice(allocator) };
    }

    fn allocatePane(self: *Tree) PaneId {
        const pane = self.next_pane_id;
        self.next_pane_id += 1;
        return pane;
    }

    fn append(self: *Tree, node: Node) !NodeId {
        if (self.nodes.items.len >= max_nodes) return error.TooManyNodes;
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

    const ResizeResult = enum { not_found, found, resized };

    fn resizeNode(self: *Tree, node_id: NodeId, pane: PaneId, direction: ResizeDirection, rect: Rect, amount: u16) ResizeResult {
        const node = self.nodes.items[node_id];
        switch (node) {
            .pane => |candidate| return if (candidate == pane) .found else .not_found,
            .split => |split| {
                const parts = partition(rect, split.direction, split.first_per_mille) orelse return .found;
                const first_size = if (split.direction == .vertical) parts.first.height else parts.first.width;
                const available = first_size + if (split.direction == .vertical) parts.second.height else parts.second.width;

                const first_result = self.resizeNode(split.first, pane, direction, parts.first, amount);
                const in_first = first_result != .not_found;
                const result = if (in_first) first_result else self.resizeNode(split.second, pane, direction, parts.second, amount);
                if (result != .found) return result;

                // Directions move the nearest applicable separator, like
                // tmux's resize-pane. A pane can therefore grow or shrink:
                // moving a separator down/right enlarges its first side,
                // while moving it up/left enlarges its second side.
                const moves_forward = switch (direction) {
                    .down => split.direction == .vertical,
                    .right => split.direction == .horizontal,
                    .up, .left => false,
                };
                const moves_backward = switch (direction) {
                    .up => split.direction == .vertical,
                    .left => split.direction == .horizontal,
                    .down, .right => false,
                };
                if (!moves_forward and !moves_backward) return .found;
                const resized_first = if (moves_forward)
                    @min(available - 1, first_size +| amount)
                else
                    first_size -| @min(amount, first_size - 1);
                if (resized_first == first_size) return .found;
                // `assignNode` floors the ratio calculation. Use a ceiling
                // here so the next layout produces the requested cell size,
                // rather than losing one cell to ratio rounding.
                self.nodes.items[node_id].split.first_per_mille = @intCast((@as(u32, resized_first) * 1000 + available - 1) / available);
                return .resized;
            },
        }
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
                    // A nested removal may leave a reduced first subtree. Only
                    // collapse this split when that subtree is actually empty.
                    if (first.node) |survivor| {
                        self.nodes.items[id].split.first = survivor;
                        return .{ .node = id, .removed = true };
                    }
                    return .{ .node = split.second, .removed = true };
                }
                const second = self.removeFrom(split.second, pane) orelse return null;
                if (second.removed) {
                    // As above, retain this split when its reduced second
                    // subtree still exists rather than promoting it past this
                    // ancestor.
                    if (second.node) |survivor| {
                        self.nodes.items[id].split.second = survivor;
                        return .{ .node = id, .removed = true };
                    }
                    return .{ .node = split.first, .removed = true };
                }
                return .{ .node = id, .removed = false };
            },
        }
    }

    pub fn fits(self: *const Tree, rect: Rect) bool {
        if (rect.width == 0 or rect.height == 0) return false;
        return if (self.root) |root| self.nodeFits(root, rect) else true;
    }

    fn nodeFits(self: *const Tree, node_id: NodeId, rect: Rect) bool {
        return switch (self.nodes.items[node_id]) {
            .pane => true,
            .split => |split| fits: {
                const parts = partition(rect, split.direction, split.first_per_mille) orelse break :fits false;
                break :fits self.nodeFits(split.first, parts.first) and self.nodeFits(split.second, parts.second);
            },
        };
    }

    const Partition = struct { first: Rect, second: Rect, separator: Rect };

    fn partition(rect: Rect, direction: SplitDirection, first_per_mille: u16) ?Partition {
        const total = if (direction == .vertical) rect.height else rect.width;
        if (total < 3) return null;
        const available = total - 1; // mux-owned separator row/column
        const first_size: u16 = @max(1, @min(available - 1, @as(u16, @intCast((@as(u32, available) * first_per_mille) / 1000))));
        const second_size = available - first_size;
        var parts = Partition{ .first = rect, .second = rect, .separator = .{ .x = rect.x, .y = rect.y, .width = 1, .height = 1 } };
        if (direction == .vertical) {
            parts.first.height = first_size;
            parts.second.y += first_size + 1;
            parts.second.height = second_size;
            parts.separator.y += first_size;
            parts.separator.width = rect.width;
        } else {
            parts.first.width = first_size;
            parts.second.x += first_size + 1;
            parts.second.width = second_size;
            parts.separator.x += first_size;
            parts.separator.height = rect.height;
        }
        return parts;
    }

    fn assignNode(self: *const Tree, node_id: NodeId, rect: Rect, pane_rects: *std.AutoHashMapUnmanaged(PaneId, Rect), separators: *std.ArrayListUnmanaged(Separator)) !void {
        switch (self.nodes.items[node_id]) {
            .pane => |pane| try pane_rects.put(self.allocator, pane, rect),
            .split => |split| {
                const parts = partition(rect, split.direction, split.first_per_mille) orelse return error.TerminalTooSmall;
                try separators.append(self.allocator, .{ .rect = parts.separator, .direction = split.direction });
                try self.assignNode(split.first, parts.first, pane_rects, separators);
                try self.assignNode(split.second, parts.second, pane_rects, separators);
            },
        }
    }
};

test "Fibonacci layout alternates golden-ratio splits in the remaining space" {
    var source = Tree.init(std.testing.allocator);
    defer source.deinit();
    const first = try source.createInitialPane();
    for (0..3) |_| _ = try source.splitPane(first, .vertical);
    var candidate = try Preset.fibonacci.arrange(&source, std.testing.allocator);
    defer candidate.deinit();

    var node = candidate.root.?;
    for ([_]SplitDirection{ .horizontal, .vertical, .horizontal }) |direction| {
        const split = candidate.nodes.items[node].split;
        try std.testing.expectEqual(direction, split.direction);
        try std.testing.expectEqual(@as(u16, 618), split.first_per_mille);
        try std.testing.expect(candidate.nodes.items[split.first] == .pane);
        node = split.second;
    }
    try std.testing.expect(candidate.nodes.items[node] == .pane);
}

test "layout presets preserve live pane order and the next identity after closure" {
    var source = Tree.init(std.testing.allocator);
    defer source.deinit();
    const first = try source.createInitialPane();
    const closed = try source.splitPane(first, .vertical);
    for (0..5) |_| _ = try source.splitPane(first, .horizontal);
    try std.testing.expect(source.removePane(closed));
    var ids: [6]PaneId = undefined;
    const expected = source.panesInLayoutOrder(&ids);
    try std.testing.expectEqual(@as(usize, 6), expected.len);
    for (Preset.all) |preset| {
        var candidate = try preset.arrange(&source, std.testing.allocator);
        defer candidate.deinit();
        var validation = try candidate.validate(std.testing.allocator);
        defer validation.deinit(std.testing.allocator);
        var result: [6]PaneId = undefined;
        try std.testing.expectEqualSlices(PaneId, expected, candidate.panesInLayoutOrder(&result));
        try std.testing.expectEqual(source.next_pane_id, candidate.next_pane_id);
        try std.testing.expect(candidate.fits(.{ .x = 0, .y = 0, .width = 80, .height = 24 }));
        try std.testing.expect(!candidate.fits(.{ .x = 0, .y = 0, .width = 1, .height = 1 }));
    }
}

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

test "directional resize moves the nearest shared separator" {
    var tree = Tree.init(std.testing.allocator);
    defer tree.deinit();
    const top = try tree.createInitialPane();
    const bottom = try tree.splitPane(top, .vertical);
    const bounds = Rect{ .x = 0, .y = 0, .width = 80, .height = 24 };
    var rects: std.AutoHashMapUnmanaged(PaneId, Rect) = .empty;
    defer rects.deinit(std.testing.allocator);
    var separators: std.ArrayListUnmanaged(Separator) = .empty;
    defer separators.deinit(std.testing.allocator);

    try std.testing.expect(tree.resizePane(top, .down, bounds, 5));
    try tree.assignRects(bounds, &rects, &separators);
    try std.testing.expectEqual(@as(u16, 16), rects.get(top).?.height);
    try std.testing.expectEqual(@as(u16, 7), rects.get(bottom).?.height);

    // The top pane can shrink as well: moving its lower separator upward
    // grows the bottom pane.
    try std.testing.expect(tree.resizePane(top, .up, bounds, 5));
    try tree.assignRects(bounds, &rects, &separators);
    try std.testing.expectEqual(@as(u16, 11), rects.get(top).?.height);
    try std.testing.expectEqual(@as(u16, 12), rects.get(bottom).?.height);

    // Conversely, moving that same separator downward from the lower pane
    // shrinks the focused pane.
    try std.testing.expect(tree.resizePane(bottom, .down, bounds, 5));
    try tree.assignRects(bounds, &rects, &separators);
    try std.testing.expectEqual(@as(u16, 16), rects.get(top).?.height);
    try std.testing.expectEqual(@as(u16, 7), rects.get(bottom).?.height);
}

test "removing a nested pane retains ancestor siblings" {
    var tree = Tree.init(std.testing.allocator);
    defer tree.deinit();
    const left = try tree.createInitialPane();
    const right_top = try tree.splitPane(left, .horizontal);
    const right_bottom = try tree.splitPane(right_top, .vertical);
    try std.testing.expect(tree.removePane(right_bottom));

    var rects: std.AutoHashMapUnmanaged(PaneId, Rect) = .empty;
    defer rects.deinit(std.testing.allocator);
    var separators: std.ArrayListUnmanaged(Separator) = .empty;
    defer separators.deinit(std.testing.allocator);
    try tree.assignRects(.{ .x = 0, .y = 0, .width = 80, .height = 24 }, &rects, &separators);

    try std.testing.expectEqual(@as(usize, 2), rects.count());
    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .width = 39, .height = 24 }, rects.get(left).?);
    try std.testing.expectEqual(Rect{ .x = 40, .y = 0, .width = 40, .height = 24 }, rects.get(right_top).?);
    try std.testing.expectEqual(@as(usize, 1), separators.items.len);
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
