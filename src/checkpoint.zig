const std = @import("std");
const durability = @import("durability.zig");
const layout = @import("layout.zig");
const session_mod = @import("session.zig");
const window_mod = @import("window.zig");

const c = @import("c");

const MaxNodes = layout.max_nodes;
const LegacyHeader = "yam-checkpoint-v1";
const V2Header = "yam-checkpoint-v2";
const Header = "yam-checkpoint-v3";

pub const Summary = struct {
    name: [63]u8 = @splat(0),
    name_len: u8 = 0,
    windows: usize = 0,
    snapshotted_at: i64 = 0,
    /// null means a legacy checkpoint with no journal linkage.
    applied_sequence: ?u64 = null,

    pub fn nameSlice(self: *const Summary) []const u8 {
        return self.name[0..self.name_len];
    }
};

/// Serializes yam-owned mux metadata into a caller-owned buffer without
/// touching the filesystem or ambient clock.
pub fn encode(allocator: std.mem.Allocator, session: *const session_mod.Session, snapshotted_at: i64) ![]u8 {
    return encodeVersion(allocator, session, snapshotted_at, false);
}

fn encodeVersion(allocator: std.mem.Allocator, session: *const session_mod.Session, snapshotted_at: i64, legacy: bool) ![]u8 {
    if (session.name == null) return error.InvalidSessionName;
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    errdefer bytes.deinit(allocator);
    try bytes.appendSlice(allocator, if (legacy) LegacyHeader ++ "\nname\t" else Header ++ "\nname\t");
    try bytes.appendSlice(allocator, session.nameSlice());
    try appendPrintAlloc(allocator, &bytes, "\nsnapshotted_at\t{d}\n", .{snapshotted_at});
    if (!legacy) try appendPrintAlloc(allocator, &bytes, "applied_sequence\t{d}\n", .{session.journal.next_sequence - 1});
    try bytes.appendSlice(allocator, "active\t");
    try appendPrintAlloc(allocator, &bytes, "{d}\n", .{session.active_window});
    for (0..session.order_len) |position| {
        const id = session.order[position];
        const window = session.windows[id].?;
        const focused_pane = window.focused_pane orelse return error.InvalidSession;
        var canonical = try window.tree.cloneLive(allocator);
        defer canonical.deinit();
        try appendPrintAlloc(allocator, &bytes, "window\t{d}\t{d}\t{s}\nfocus\t{d}\t{d}\ntree\t{d}\t0\t{d}\t{d}\n", .{ position, id, window.nameSlice(), id, focused_pane, id, canonical.next_pane_id, canonical.nodes.items.len });
        for (canonical.nodes.items, 0..) |node, node_id| switch (node) {
            .pane => |pane| try appendPrintAlloc(allocator, &bytes, "node\t{d}\t{d}\tp\t{d}\n", .{ id, node_id, pane }),
            .split => |split| try appendPrintAlloc(allocator, &bytes, "node\t{d}\t{d}\ts\t{s}\t{d}\t{d}\t{d}\n", .{ id, node_id, @tagName(split.direction), split.first_per_mille, split.first, split.second }),
        };
    }
    if (!legacy) try appendPrintAlloc(allocator, &bytes, "end\t{d}\n", .{session.order_len});
    return bytes.toOwnedSlice(allocator);
}

/// Persists only yam-owned mux metadata. Pane processes and terminal contents
/// are deliberately absent: recovery creates fresh interactive shells.
pub fn write(path: [*:0]const u8, session: *const session_mod.Session) !void {
    _ = try writeVersion(path, session, false);
}

/// Returns the exact timestamp persisted in the checkpoint, on success.
pub fn writeVersion(path: [*:0]const u8, session: *const session_mod.Session, legacy: bool) !i64 {
    const snapshotted_at = c.time(null);
    const bytes = try encodeVersion(std.heap.c_allocator, session, snapshotted_at, legacy);
    defer std.heap.c_allocator.free(bytes);
    try durability.writeCheckpoint(path, bytes);
    return snapshotted_at;
}

pub fn summary(path: [*:0]const u8) !Summary {
    const content = try durability.readCheckpoint(path, std.heap.c_allocator);
    defer std.heap.c_allocator.free(content);
    var value = try decode(content, std.heap.c_allocator);
    defer deinitDecoded(&value, std.heap.c_allocator);
    return value.summary;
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
    if (value.count == 0) return error.InvalidCheckpoint;
    for (value.windows[0..value.count]) |*entry| {
        session.windows[entry.id] = entry.window;
        entry.window = undefined;
        session.order[entry.position] = entry.id;
    }
    session.order_len = value.count;
    session.active_window = value.active;
    session.name = .fromSlice(value.summary.nameSlice());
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
    const v3 = std.mem.startsWith(u8, content, Header ++ "\n");
    var lines = std.mem.splitScalar(u8, content, '\n');
    var result = Decoded{ .summary = try decodeHeader(&lines) };
    errdefer deinitDecoded(&result, allocator);
    result.active = try parseInt(session_mod.WindowId, try field(lines.next() orelse return error.InvalidCheckpoint, "active", 1));
    var seen_window_ids: [session_mod.MaxWindows]bool = @splat(false);
    var end_buffer: [32]u8 = undefined;
    var ended = false;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (v3 and std.mem.startsWith(u8, line, "end\t")) {
            if (ended or !std.mem.eql(u8, line, try std.fmt.bufPrint(&end_buffer, "end\t{d}", .{result.count}))) return error.InvalidCheckpoint;
            ended = true;
            continue;
        }
        if (ended or !std.mem.startsWith(u8, line, "window\t")) return error.InvalidCheckpoint;
        if (result.count == session_mod.MaxWindows) return error.InvalidCheckpoint;
        const position = try parseInt(usize, try field(line, "window", 1));
        const id = try parseInt(session_mod.WindowId, try field(line, "window", 2));
        const window_name = try field(line, "window", 3);
        if (position != result.count or id >= session_mod.MaxWindows or seen_window_ids[id] or window_name.len == 0 or window_name.len >= window_mod.NameMax or !std.unicode.utf8ValidateSlice(window_name) or std.mem.indexOfAny(u8, window_name, "\r\n\x00") != null) return error.InvalidCheckpoint;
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
    if ((v3 and (!ended or !std.mem.endsWith(u8, content, "\n"))) or result.active >= session_mod.MaxWindows) return error.InvalidCheckpoint;
    // Creation publishes metadata before the first shell starts. Only a
    // terminated v3 projection proves this is an intentionally empty summary;
    // restoreBytes still requires a live window or falls back to replay.
    if (v3 and result.count == 0 and result.active == 0) return result;
    var active_found = false;
    for (result.windows[0..result.count]) |entry| {
        if (entry.id == result.active) active_found = true;
    }
    if (!active_found) return error.InvalidCheckpoint;
    result.summary.windows = result.count;
    return result;
}

fn decodeHeader(lines: *std.mem.SplitIterator(u8, .scalar)) !Summary {
    const header = lines.next() orelse return error.InvalidCheckpoint;
    const legacy = std.mem.eql(u8, header, LegacyHeader);
    if (!legacy and !std.mem.eql(u8, header, V2Header) and !std.mem.eql(u8, header, Header)) return error.InvalidCheckpoint;
    const name = try field(lines.next() orelse return error.InvalidCheckpoint, "name", 1);
    if (name.len == 0 or name.len > 63 or !std.unicode.utf8ValidateSlice(name) or std.mem.indexOfAny(u8, name, "\r\n\x00") != null) return error.InvalidCheckpoint;
    var result: Summary = .{};
    @memcpy(result.name[0..name.len], name);
    result.name_len = @intCast(name.len);
    result.snapshotted_at = try parseInt(i64, try field(lines.next() orelse return error.InvalidCheckpoint, "snapshotted_at", 1));
    if (!legacy) result.applied_sequence = try parseInt(u64, try field(lines.next() orelse return error.InvalidCheckpoint, "applied_sequence", 1));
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

fn appendPrintAlloc(allocator: std.mem.Allocator, bytes: *std.ArrayListUnmanaged(u8), comptime format: []const u8, arguments: anytype) !void {
    var buffer: [512]u8 = undefined;
    try bytes.appendSlice(allocator, try std.fmt.bufPrint(&buffer, format, arguments));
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

test "version three requires a complete matching terminator" {
    const prefix = Header ++ "\nname\tprototype\nsnapshotted_at\t0\napplied_sequence\t1\nactive\t0\n";
    const window = "window\t0\t0\twork\nfocus\t0\t0\ntree\t0\t0\t1\t1\nnode\t0\t0\tp\t0\n";
    try expectInvalidCheckpoint(prefix ++ window);
    try expectInvalidCheckpoint(prefix ++ window ++ "end\t2\n");
    try expectInvalidCheckpoint(prefix ++ window ++ "end\t1");
    var value = try decode(prefix ++ window ++ "end\t1\n", std.testing.allocator);
    defer deinitDecoded(&value, std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), value.count);
}

test "checkpoint rejects malformed tree graphs and duplicate windows" {
    const prefix = LegacyHeader ++ "\nname\tprototype\nsnapshotted_at\t0\nactive\t0\n";
    try expectInvalidCheckpoint(prefix ++ "window\t0\t0\tcycle\nfocus\t0\t0\ntree\t0\t0\t1\t2\nnode\t0\t0\ts\tvertical\t500\t1\t0\nnode\t0\t1\tp\t0\n");
    try expectInvalidCheckpoint(prefix ++ "window\t0\t0\tshared\nfocus\t0\t0\ntree\t0\t0\t1\t2\nnode\t0\t0\ts\tvertical\t500\t1\t1\nnode\t0\t1\tp\t0\n");
    try expectInvalidCheckpoint(prefix ++ "window\t0\t0\tunreachable\nfocus\t0\t0\ntree\t0\t0\t2\t2\nnode\t0\t0\tp\t0\nnode\t0\t1\tp\t1\n");
    try expectInvalidCheckpoint(prefix ++ "window\t0\t0\tcollision\nfocus\t0\t0\ntree\t0\t0\t0\t1\nnode\t0\t0\tp\t0\n");
    try expectInvalidCheckpoint(prefix ++ "window\t0\t0\tfirst\nfocus\t0\t0\ntree\t0\t0\t1\t1\nnode\t0\t0\tp\t0\nwindow\t1\t0\tduplicate\nfocus\t0\t0\ntree\t0\t0\t1\t1\nnode\t0\t0\tp\t0\n");
}

test "version two checkpoints require a valid sequence watermark" {
    const body = "active\t0\nwindow\t0\t0\twork\nfocus\t0\t0\ntree\t0\t0\t1\t1\nnode\t0\t0\tp\t0\n";
    const prefix = V2Header ++ "\nname\tprototype\nsnapshotted_at\t0\n";
    try expectInvalidCheckpoint(prefix ++ body);
    try expectInvalidCheckpoint(prefix ++ "applied_sequence\t-1\n" ++ body);
    var value = try decode(prefix ++ "applied_sequence\t42\n" ++ body, std.testing.allocator);
    defer deinitDecoded(&value, std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 42), value.summary.applied_sequence.?);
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
    try source.setName("saved-workspace");
    try write(paths.checkpointPath().ptr, &source);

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
    try source.setName("saved-workspace");
    try write(paths.checkpointPath().ptr, &source);
    const saved = try summary(paths.checkpointPath().ptr);
    try std.testing.expectEqualStrings("saved-workspace", saved.nameSlice());
    try std.testing.expect(saved.snapshotted_at > 0);
    try std.testing.expectEqual(source.journal.next_sequence - 1, saved.applied_sequence.?);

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
    try bytes.appendSlice(std.testing.allocator, LegacyHeader ++ "\nname\tprototype\nsnapshotted_at\t0\nactive\t0\nwindow\t0\t0\twork\nfocus\t0\t1\ntree\t0\t0\t3\t5\nnode\t0\t0\ts\tvertical\t500\t1\t2\nnode\t0\t1\tp\t0\nnode\t0\t2\ts\thorizontal\t500\t3\t4\nnode\t0\t3\tp\t1\nnode\t0\t4\tp\t2\n");
    var decoded = try decode(bytes.items, std.testing.allocator);
    defer deinitDecoded(&decoded, std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), decoded.summary.windows);
    try std.testing.expect(decoded.summary.applied_sequence == null);
    try std.testing.expectEqual(@as(usize, 3), decoded.windows[0].window.paneCount());
    try std.testing.expectEqual(@as(layout.PaneId, 1), decoded.windows[0].window.focused_pane.?);
}
