const std = @import("std");
const durability = @import("durability.zig");
const layout = @import("layout.zig");
const session_mod = @import("session.zig");
const window_mod = @import("window.zig");

const c = @cImport({
    @cDefine("_FORTIFY_SOURCE", "0");
    @cInclude("time.h");
});

const MaxNodes = 256;
const Header = "yam-checkpoint-v1";

const CanonicalTree = struct {
    order: [MaxNodes]layout.NodeId = undefined,
    mapping: std.AutoHashMapUnmanaged(layout.NodeId, layout.NodeId) = .empty,
    count: usize = 0,

    fn deinit(self: *CanonicalTree, allocator: std.mem.Allocator) void {
        self.mapping.deinit(allocator);
        self.* = undefined;
    }
};

/// Checkpoints omit historical nodes left behind by collapsed runtime trees.
/// The serialized graph is dense, rooted at zero, and can therefore require
/// every decoded node to be reachable without rejecting ordinary pane closes.
fn canonicalTree(tree: *const layout.Tree, allocator: std.mem.Allocator) !CanonicalTree {
    const root = tree.root orelse return error.InvalidSession;
    if (tree.nodes.items.len == 0 or @as(usize, root) >= tree.nodes.items.len) return error.InvalidSession;
    var result = CanonicalTree{};
    errdefer result.deinit(allocator);
    var stack: [MaxNodes]layout.NodeId = undefined;
    var stack_len: usize = 1;
    stack[0] = root;
    var maximum_pane: layout.PaneId = 0;
    var pane_count: usize = 0;
    while (stack_len != 0) {
        stack_len -= 1;
        const old_id = stack[stack_len];
        if (@as(usize, old_id) >= tree.nodes.items.len or result.mapping.contains(old_id) or result.count == MaxNodes) return error.InvalidSession;
        try result.mapping.put(allocator, old_id, @intCast(result.count));
        result.order[result.count] = old_id;
        result.count += 1;
        switch (tree.nodes.items[old_id]) {
            .pane => |pane| {
                for (result.order[0 .. result.count - 1]) |previous_id| switch (tree.nodes.items[previous_id]) {
                    .pane => |previous| if (previous == pane) return error.InvalidSession,
                    .split => {},
                };
                pane_count += 1;
                maximum_pane = @max(maximum_pane, pane);
            },
            .split => |split| {
                if (split.first_per_mille == 0 or split.first_per_mille >= 1000 or stack_len > MaxNodes - 2) return error.InvalidSession;
                stack[stack_len] = split.second;
                stack[stack_len + 1] = split.first;
                stack_len += 2;
            },
        }
    }
    if (pane_count == 0 or tree.next_pane_id <= maximum_pane) return error.InvalidSession;
    return result;
}

pub const Summary = struct {
    name: [63]u8 = [_]u8{0} ** 63,
    name_len: u8 = 0,
    windows: usize = 0,
    snapshotted_at: i64 = 0,

    pub fn nameSlice(self: *const Summary) []const u8 {
        return self.name[0..self.name_len];
    }
};

/// Persists only yam-owned mux metadata. Pane processes and terminal contents
/// are deliberately absent: recovery creates fresh interactive shells.
pub fn write(path: [*:0]const u8, session: *const session_mod.Session, name: []const u8) !void {
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(std.heap.c_allocator);
    try bytes.appendSlice(std.heap.c_allocator, Header ++ "\nname\t");
    try bytes.appendSlice(std.heap.c_allocator, name);
    try appendPrint(&bytes, "\nsnapshotted_at\t{d}\nactive\t", .{c.time(null)});
    try appendPrint(&bytes, "{d}\n", .{session.active_window});
    for (0..session.order_len) |position| {
        const id = session.order[position];
        const window = session.windows[id].?;
        const focused_pane = window.focused_pane orelse return error.InvalidSession;
        var canonical = try canonicalTree(&window.tree, std.heap.c_allocator);
        defer canonical.deinit(std.heap.c_allocator);
        try appendPrint(&bytes, "window\t{d}\t{d}\t{s}\nfocus\t{d}\t{d}\ntree\t{d}\t0\t{d}\t{d}\n", .{ position, id, window.nameSlice(), id, focused_pane, id, window.tree.next_pane_id, canonical.count });
        for (canonical.order[0..canonical.count], 0..) |old_id, node_id| switch (window.tree.nodes.items[old_id]) {
            .pane => |pane| try appendPrint(&bytes, "node\t{d}\t{d}\tp\t{d}\n", .{ id, node_id, pane }),
            .split => |split| try appendPrint(&bytes, "node\t{d}\t{d}\ts\t{s}\t{d}\t{d}\t{d}\n", .{ id, node_id, @tagName(split.direction), split.first_per_mille, canonical.mapping.get(split.first).?, canonical.mapping.get(split.second).? }),
        };
    }
    try durability.writeCheckpoint(path, bytes.items);
}

pub fn summary(path: [*:0]const u8) !Summary {
    const content = try durability.readCheckpoint(path, std.heap.c_allocator);
    defer std.heap.c_allocator.free(content);
    var lines = std.mem.splitScalar(u8, content, '\n');
    if (!std.mem.eql(u8, lines.next() orelse return error.InvalidCheckpoint, Header)) return error.InvalidCheckpoint;
    const name = try field(lines.next() orelse return error.InvalidCheckpoint, "name", 1);
    if (name.len == 0 or name.len > 63) return error.InvalidCheckpoint;
    var value = Summary{};
    @memcpy(value.name[0..name.len], name);
    value.name_len = @intCast(name.len);
    value.snapshotted_at = try parseInt(i64, try field(lines.next() orelse return error.InvalidCheckpoint, "snapshotted_at", 1));
    while (lines.next()) |candidate| {
        if (std.mem.startsWith(u8, candidate, "window\t")) value.windows += 1;
    }
    return value;
}

pub fn restore(path: [*:0]const u8, session: *session_mod.Session) !Summary {
    const content = try durability.readCheckpoint(path, session.allocator);
    defer session.allocator.free(content);
    return restoreBytes(content, session);
}

pub fn restoreBytes(content: []const u8, session: *session_mod.Session) !Summary {
    var value = try decode(content, session.allocator);
    errdefer deinitDecoded(&value, session.allocator);
    if (session.openCount() != 0) return error.SessionNotEmpty;
    for (value.windows[0..value.count]) |*entry| {
        session.windows[entry.id] = entry.window;
        entry.window = undefined;
        session.order[entry.position] = entry.id;
    }
    session.order_len = value.count;
    session.active_window = value.active;
    return value.summary;
}

const DecodedWindow = struct {
    id: session_mod.WindowId,
    position: usize,
    window: window_mod.Window,
};
const Decoded = struct {
    summary: Summary = .{},
    active: session_mod.WindowId = 0,
    windows: [session_mod.MaxWindows]DecodedWindow = undefined,
    count: usize = 0,
};

fn deinitDecoded(value: *Decoded, allocator: std.mem.Allocator) void {
    for (value.windows[0..value.count]) |*entry| entry.window.deinit();
    _ = allocator;
}

fn decode(content: []const u8, allocator: std.mem.Allocator) !Decoded {
    var lines = std.mem.splitScalar(u8, content, '\n');
    if (!std.mem.eql(u8, lines.next() orelse return error.InvalidCheckpoint, Header)) return error.InvalidCheckpoint;
    var result = Decoded{};
    errdefer deinitDecoded(&result, allocator);
    const name_line = lines.next() orelse return error.InvalidCheckpoint;
    const name = try field(name_line, "name", 1);
    if (name.len == 0 or name.len > result.summary.name.len) return error.InvalidCheckpoint;
    @memcpy(result.summary.name[0..name.len], name);
    result.summary.name_len = @intCast(name.len);
    result.summary.snapshotted_at = try parseInt(i64, try field(lines.next() orelse return error.InvalidCheckpoint, "snapshotted_at", 1));
    result.active = try parseInt(session_mod.WindowId, try field(lines.next() orelse return error.InvalidCheckpoint, "active", 1));
    var seen_window_ids = [_]bool{false} ** session_mod.MaxWindows;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (!std.mem.startsWith(u8, line, "window\t")) return error.InvalidCheckpoint;
        if (result.count == session_mod.MaxWindows) return error.InvalidCheckpoint;
        const position = try parseInt(usize, try field(line, "window", 1));
        const id = try parseInt(session_mod.WindowId, try field(line, "window", 2));
        const window_name = try field(line, "window", 3);
        if (position != result.count or id >= session_mod.MaxWindows or seen_window_ids[id] or window_name.len == 0 or window_name.len >= window_mod.NameMax) return error.InvalidCheckpoint;
        seen_window_ids[id] = true;
        var window = window_mod.Window.init(allocator, window_name);
        errdefer window.deinit();
        const focus_line = lines.next() orelse return error.InvalidCheckpoint;
        if (try parseInt(session_mod.WindowId, try field(focus_line, "focus", 1)) != id) return error.InvalidCheckpoint;
        const focus = try parseInt(layout.PaneId, try field(focus_line, "focus", 2));
        const tree_line = lines.next() orelse return error.InvalidCheckpoint;
        if (try parseInt(session_mod.WindowId, try field(tree_line, "tree", 1)) != id) return error.InvalidCheckpoint;
        const root_text = try field(tree_line, "tree", 2);
        const next_pane = try parseInt(layout.PaneId, try field(tree_line, "tree", 3));
        const node_count = try parseInt(usize, try field(tree_line, "tree", 4));
        if (node_count == 0 or node_count > MaxNodes) return error.InvalidCheckpoint;
        window.tree.root = if (std.mem.eql(u8, root_text, "null")) null else try parseInt(layout.NodeId, root_text);
        window.tree.next_pane_id = next_pane;
        try window.tree.nodes.ensureTotalCapacity(allocator, node_count);
        for (0..node_count) |node_id| {
            const node_line = lines.next() orelse return error.InvalidCheckpoint;
            if (try parseInt(session_mod.WindowId, try field(node_line, "node", 1)) != id or try parseInt(usize, try field(node_line, "node", 2)) != node_id) return error.InvalidCheckpoint;
            const tag = try field(node_line, "node", 3);
            if (std.mem.eql(u8, tag, "p")) {
                try window.tree.nodes.append(allocator, .{ .pane = try parseInt(layout.PaneId, try field(node_line, "node", 4)) });
            } else if (std.mem.eql(u8, tag, "s")) {
                const direction = std.meta.stringToEnum(layout.SplitDirection, try field(node_line, "node", 4)) orelse return error.InvalidCheckpoint;
                try window.tree.nodes.append(allocator, .{ .split = .{ .direction = direction, .first_per_mille = try parseInt(u16, try field(node_line, "node", 5)), .first = try parseInt(layout.NodeId, try field(node_line, "node", 6)), .second = try parseInt(layout.NodeId, try field(node_line, "node", 7)) } });
            } else return error.InvalidCheckpoint;
        }
        try populatePanes(&window, focus);
        result.windows[result.count] = .{ .id = id, .position = position, .window = window };
        result.count += 1;
    }
    if (result.count == 0 or result.active >= session_mod.MaxWindows) return error.InvalidCheckpoint;
    var active_found = false;
    for (result.windows[0..result.count]) |entry| {
        if (entry.id == result.active) active_found = true;
    }
    if (!active_found) return error.InvalidCheckpoint;
    result.summary.windows = result.count;
    return result;
}

fn populatePanes(window: *window_mod.Window, focus: layout.PaneId) !void {
    var validation = window.tree.validate(window.allocator) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidCheckpoint,
    };
    defer validation.deinit(window.allocator);
    var focus_found = false;
    for (validation.pane_ids) |pane| {
        try window.panes.put(window.allocator, pane, .{ .open = true });
        if (pane == focus) focus_found = true;
    }
    if (!focus_found) return error.InvalidCheckpoint;
    window.focused_pane = focus;
    window.open = true;
}

fn appendPrint(bytes: *std.ArrayListUnmanaged(u8), comptime format: []const u8, arguments: anytype) !void {
    var buffer: [512]u8 = undefined;
    try bytes.appendSlice(std.heap.c_allocator, try std.fmt.bufPrint(&buffer, format, arguments));
}

fn field(line: []const u8, expected: []const u8, index: usize) ![]const u8 {
    var fields = std.mem.splitScalar(u8, line, '\t');
    if (!std.mem.eql(u8, fields.next() orelse return error.InvalidCheckpoint, expected)) return error.InvalidCheckpoint;
    var value: ?[]const u8 = null;
    var current: usize = 1;
    while (fields.next()) |candidate| : (current += 1) {
        if (current == index) value = candidate;
    }
    return value orelse error.InvalidCheckpoint;
}

fn parseInt(comptime T: type, value: []const u8) !T {
    return std.fmt.parseInt(T, value, 10) catch error.InvalidCheckpoint;
}

fn expectInvalidCheckpoint(content: []const u8) !void {
    try std.testing.expectError(error.InvalidCheckpoint, decode(content, std.testing.allocator));
}

test "checkpoint rejects malformed tree graphs and duplicate windows" {
    const prefix = Header ++ "\nname\tprototype\nsnapshotted_at\t0\nactive\t0\n";
    try expectInvalidCheckpoint(prefix ++ "window\t0\t0\tcycle\nfocus\t0\t0\ntree\t0\t0\t1\t2\nnode\t0\t0\ts\tvertical\t500\t1\t0\nnode\t0\t1\tp\t0\n");
    try expectInvalidCheckpoint(prefix ++ "window\t0\t0\tshared\nfocus\t0\t0\ntree\t0\t0\t1\t2\nnode\t0\t0\ts\tvertical\t500\t1\t1\nnode\t0\t1\tp\t0\n");
    try expectInvalidCheckpoint(prefix ++ "window\t0\t0\tunreachable\nfocus\t0\t0\ntree\t0\t0\t2\t2\nnode\t0\t0\tp\t0\nnode\t0\t1\tp\t1\n");
    try expectInvalidCheckpoint(prefix ++ "window\t0\t0\tcollision\nfocus\t0\t0\ntree\t0\t0\t0\t1\nnode\t0\t0\tp\t0\n");
    try expectInvalidCheckpoint(prefix ++ "window\t0\t0\tfirst\nfocus\t0\t0\ntree\t0\t0\t1\t1\nnode\t0\t0\tp\t0\nwindow\t1\t0\tduplicate\nfocus\t0\t0\ntree\t0\t0\t1\t1\nnode\t0\t0\tp\t0\n");
}

test "checkpoint compacts historical nodes after pane removal" {
    const id = try @import("transport.zig").SessionId.generate();
    const paths = try durability.Paths.init(id);
    defer durability.removeSession(paths.eventsPath().ptr);
    var source = try session_mod.Session.init(std.testing.allocator);
    defer source.deinit();
    const window_id = try source.createWindow("workspace");
    const source_window = &source.windows[window_id].?;
    const removed = try source_window.splitFocused(.vertical);
    try std.testing.expect(source_window.removePane(removed));
    try write(paths.checkpointPath().ptr, &source, "saved-workspace");

    var restored = try session_mod.Session.init(std.testing.allocator);
    defer restored.deinit();
    _ = try restore(paths.checkpointPath().ptr, &restored);
    try std.testing.expectEqual(@as(usize, 1), restored.active().paneCount());
    try std.testing.expectEqual(@as(usize, 1), restored.active().tree.nodes.items.len);
}

test "checkpoint write and restore round-trip mux metadata" {
    const id = try @import("transport.zig").SessionId.parse("01a058a8-95d5-71eb-8b22-b41075c18284");
    const paths = try durability.Paths.init(id);
    defer durability.removeSession(paths.eventsPath().ptr);
    var source = try session_mod.Session.init(std.testing.allocator);
    defer source.deinit();
    const window_id = try source.createWindow("workspace");
    const source_window = &source.windows[window_id].?;
    const second = try source_window.splitFocused(.vertical);
    source_window.focused_pane = second;
    try write(paths.checkpointPath().ptr, &source, "saved-workspace");
    const saved = try summary(paths.checkpointPath().ptr);
    try std.testing.expectEqualStrings("saved-workspace", saved.nameSlice());
    try std.testing.expect(saved.snapshotted_at > 0);

    var restored = try session_mod.Session.init(std.testing.allocator);
    defer restored.deinit();
    _ = try restore(paths.checkpointPath().ptr, &restored);
    try std.testing.expectEqual(@as(usize, 1), restored.openCount());
    try std.testing.expectEqual(@as(usize, 2), restored.active().paneCount());
    try std.testing.expectEqual(second, restored.active().focused_pane.?);
}

test "checkpoint preserves a nested mux layout" {
    var session = try session_mod.Session.init(std.testing.allocator);
    defer session.deinit();
    const id = try session.createWindow("work");
    const window = &session.windows[id].?;
    const second = try window.splitFocused(.vertical);
    _ = try window.splitFocused(.horizontal);
    window.focused_pane = second;
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    // Exercise the decoder independently of filesystem durability.
    try bytes.appendSlice(std.testing.allocator, Header ++ "\nname\tprototype\nsnapshotted_at\t0\nactive\t0\nwindow\t0\t0\twork\nfocus\t0\t1\ntree\t0\t0\t3\t5\nnode\t0\t0\ts\tvertical\t500\t1\t2\nnode\t0\t1\tp\t0\nnode\t0\t2\ts\thorizontal\t500\t3\t4\nnode\t0\t3\tp\t1\nnode\t0\t4\tp\t2\n");
    var decoded = try decode(bytes.items, std.testing.allocator);
    defer deinitDecoded(&decoded, std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), decoded.summary.windows);
    try std.testing.expectEqual(@as(usize, 3), decoded.windows[0].window.paneCount());
    try std.testing.expectEqual(@as(layout.PaneId, 1), decoded.windows[0].window.focused_pane.?);
}
