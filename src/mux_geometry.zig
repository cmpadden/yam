const std = @import("std");
const layout = @import("layout.zig");

pub const max_nodes = layout.max_nodes;
/// Root-first, first-child-before-second-child split proportions. Traversal
/// order survives checkpoint node compaction; runtime node indices do not.
pub const Geometry = struct {
    ratios: [max_nodes]u16 = [_]u16{0} ** max_nodes,
    count: u16 = 0,
};

fn splitOrder(tree: *const layout.Tree, ids: *[max_nodes]layout.NodeId) !usize {
    // Live trees retain unreachable historical nodes after pane closure.
    // Validate only the rooted graph, with fixed storage and bounded work.
    var seen: [max_nodes]layout.NodeId = undefined;
    var stack: [max_nodes]layout.NodeId = undefined;
    stack[0] = tree.root orelse return error.InvalidMuxGeometry;
    var pending: usize = 1;
    var visited: usize = 0;
    var count: usize = 0;
    while (pending != 0) {
        pending -= 1;
        const id = stack[pending];
        if (visited == max_nodes or id >= tree.nodes.items.len) return error.InvalidMuxGeometry;
        for (seen[0..visited]) |previous| if (previous == id) return error.InvalidMuxGeometry;
        seen[visited] = id;
        visited += 1;
        switch (tree.nodes.items[id]) {
            .pane => {},
            .split => |split| {
                if (pending + 2 > stack.len or split.first_per_mille == 0 or split.first_per_mille >= 1000) return error.InvalidMuxGeometry;
                ids[count] = id;
                count += 1;
                stack[pending] = split.second;
                stack[pending + 1] = split.first;
                pending += 2;
            },
        }
    }
    return count;
}

pub fn capture(tree: *const layout.Tree) !Geometry {
    var ids: [max_nodes]layout.NodeId = undefined;
    const count = try splitOrder(tree, &ids);
    var geometry: Geometry = .{ .count = @intCast(count) };
    for (ids[0..count], 0..) |id, index| geometry.ratios[index] = tree.nodes.items[id].split.first_per_mille;
    return geometry;
}

/// Validate the entire projection before touching the destination tree.
pub fn apply(tree: *layout.Tree, geometry: Geometry) !void {
    if (geometry.count > max_nodes) return error.InvalidMuxGeometry;
    var ids: [max_nodes]layout.NodeId = undefined;
    const count = try splitOrder(tree, &ids);
    if (count != geometry.count) return error.InvalidMuxGeometry;
    for (geometry.ratios[0..count]) |ratio| if (ratio == 0 or ratio >= 1000) return error.InvalidMuxGeometry;
    for (ids[0..count], 0..) |id, index| tree.nodes.items[id].split.first_per_mille = geometry.ratios[index];
}

test "geometry uses traversal order and rejects partial invalid updates" {
    var tree = layout.Tree.init(std.testing.allocator);
    defer tree.deinit();
    const first = try tree.createInitialPane();
    _ = try tree.splitPane(first, .vertical);
    _ = try tree.splitPane(first, .horizontal);
    const before = try capture(&tree);
    var changed = before;
    changed.ratios[0] = 600;
    changed.ratios[1] = 0;
    try std.testing.expectError(error.InvalidMuxGeometry, apply(&tree, changed));
    try std.testing.expectEqualDeep(before, try capture(&tree));
    changed.ratios[1] = 400;
    try apply(&tree, changed);
    try std.testing.expectEqualDeep(changed, try capture(&tree));
}
