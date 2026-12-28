const std = @import("std");
const codec = @import("journal_codec.zig");
const session_mod = @import("session.zig");
const window_mod = @import("window.zig");

/// Recovery has no terminal/process effects and never appends new events. The
/// session is unpublished; on failure its owner discards the entire candidate.
pub fn apply(context: *anyopaque, events: []const codec.Event) !void {
    const session: *session_mod.Session = @ptrCast(@alignCast(context));
    for (events) |event| switch (event.kind) {
        .window_created => {
            const id = event.target.window orelse return error.InvalidMuxEvent;
            if (id >= session.windows.len or session.windows[id] != null or session.order_len == session.order.len) return error.InvalidMuxEvent;
            const name = event.detail.window_name;
            var window = window_mod.Window.init(session.allocator, name.bytes[0..name.length]);
            errdefer window.deinit();
            _ = try window.createInitialPane();
            session.windows[id] = window;
            session.order[session.order_len] = id;
            session.order_len += 1;
        },
        .window_closed => {
            const id = event.target.window orelse return error.InvalidMuxEvent;
            _ = try windowFor(session, id);
            var position: usize = 0;
            while (position < session.order_len and session.order[position] != id) : (position += 1) {}
            if (position == session.order_len) return error.InvalidMuxEvent;
            session.windows[id].?.deinit();
            session.windows[id] = null;
            std.mem.copyForwards(session_mod.WindowId, session.order[position .. session.order_len - 1], session.order[position + 1 .. session.order_len]);
            session.order_len -= 1;
        },
        .window_selected => {
            const id = event.target.window orelse return error.InvalidMuxEvent;
            _ = try windowFor(session, id);
            session.active_window = id;
        },
        .window_renamed => {
            const window = try windowFor(session, event.target.window orelse return error.InvalidMuxEvent);
            const name = event.detail.window_name;
            @memset(&window.name, 0);
            @memcpy(window.name[0..name.length], name.bytes[0..name.length]);
        },
        .window_layout_changed => {
            const window = try windowFor(session, event.target.window orelse return error.InvalidMuxEvent);
            const candidate = try event.detail.layout_preset.arrange(&window.tree, session.allocator);
            window.tree.deinit();
            window.tree = candidate;
            window.zoomed = false;
        },
        .pane_focused => {
            const window = try windowFor(session, event.target.window orelse return error.InvalidMuxEvent);
            const pane = event.target.pane orelse return error.InvalidMuxEvent;
            if (!window.panes.contains(pane)) return error.InvalidMuxEvent;
            window.focused_pane = pane;
        },
        .pane_closed => {
            const window = try windowFor(session, event.target.window orelse return error.InvalidMuxEvent);
            const pane = event.target.pane orelse return error.InvalidMuxEvent;
            // Historical closure picked replacement focus by runtime node
            // index, which a checkpoint cannot preserve after compaction.
            if (event.schema < 3 and window.focused_pane == pane and window.paneCount() > 1) return error.JournalReplayUnsupported;
            if (!window.removePane(pane)) return error.InvalidMuxEvent;
        },
        .pane_split => {
            const window = try windowFor(session, event.target.window orelse return error.InvalidMuxEvent);
            const source = event.split_source orelse return error.JournalReplayUnsupported;
            const result = event.target.pane orelse return error.InvalidMuxEvent;
            if (!window.panes.contains(source) or window.tree.next_pane_id != result) return error.InvalidMuxEvent;
            window.focused_pane = source;
            const pane = try window.splitFocused(if (event.detail.split == .vertical) .vertical else .horizontal);
            if (pane != result) return error.InvalidMuxEvent;
        },
        .pane_resized => {
            const geometry = event.geometry orelse return error.JournalReplayUnsupported;
            const window = try windowFor(session, event.target.window orelse return error.InvalidMuxEvent);
            const pane = event.target.pane orelse return error.InvalidMuxEvent;
            if (!window.panes.contains(pane)) return error.InvalidMuxEvent;
            try @import("mux_geometry.zig").apply(&window.tree, geometry);
        },
        .session_deleted => return error.SessionDeleted,
        .session_created => {
            if (event.sequence != 1 or session.openCount() != 0) return error.InvalidMuxEvent;
        },
        .session_named => {
            session.name = event.detail.window_name;
        },
        .client_attached, .client_detached, .resized, .pane_input_accepted, .pane_scrolled, .pane_process_exited, .request_recorded => {},
    };
    if (session.openCount() != 0) {
        if (session.active_window >= session.windows.len or session.windows[session.active_window] == null) return error.InvalidMuxEvent;
        for (session.windows) |maybe| if (maybe) |window| {
            const focus = window.focused_pane orelse return error.InvalidMuxEvent;
            if (!window.panes.contains(focus)) return error.InvalidMuxEvent;
        };
    }
}

fn windowFor(session: *session_mod.Session, id: u16) !*window_mod.Window {
    if (id >= session.windows.len or session.windows[id] == null) return error.InvalidMuxEvent;
    return &session.windows[id].?;
}

test "legacy focused-pane closure never guesses replacement focus" {
    var session = try session_mod.Session.init(std.testing.allocator);
    defer session.deinit();
    _ = try session.createWindow("work");
    const pane = try session.active().splitFocused(.vertical);
    const event: codec.Event = .{ .sequence = 4, .schema = 2, .monotonic_ns = 0, .wall_seconds = 0, .kind = .pane_closed, .target = .{ .window = 0, .pane = pane } };
    try std.testing.expectError(error.JournalReplayUnsupported, apply(&session, &.{event}));
    try std.testing.expectEqual(@as(usize, 2), session.active().paneCount());
    try std.testing.expectEqual(pane, session.active().focused_pane.?);
}

test "schema 3 close-only records preserve lowest-ID replacement focus" {
    var session = try session_mod.Session.init(std.testing.allocator);
    defer session.deinit();
    const id = try session.createWindow("main");
    const window = session.active();
    _ = try window.splitFocused(.vertical);
    const closed = try window.splitFocused(.vertical);
    const event: codec.Event = .{ .sequence = 4, .monotonic_ns = 0, .wall_seconds = 0, .kind = .pane_closed, .target = .{ .window = id, .pane = closed } };
    try apply(&session, &.{event});
    try std.testing.expectEqual(@as(u32, 0), window.focused_pane.?);
}

test "window replay installs exact identities without generating events" {
    var session = session_mod.Session.initForRestore(std.testing.allocator);
    defer session.deinit();
    const events = [_]codec.Event{
        .{ .sequence = 1, .monotonic_ns = 0, .wall_seconds = 0, .kind = .window_created, .target = .{ .window = 3 }, .detail = .{ .window_name = .fromSlice("work") } },
        .{ .sequence = 2, .monotonic_ns = 0, .wall_seconds = 0, .kind = .window_selected, .target = .{ .window = 3 } },
    };
    try apply(&session, &events);
    try std.testing.expectEqual(@as(u16, 3), session.active_window);
    try std.testing.expectEqualStrings("work", session.active().nameSlice());
    try std.testing.expectEqual(@as(usize, 0), session.journal.events.items.len);
}
