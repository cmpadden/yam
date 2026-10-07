//! Subprocess fixture for scripts/durable-crash.py. Uses production storage
//! paths, with crash-boundary hooks compiled into this executable only.
const std = @import("std");
const daemon_mod = @import("daemon.zig");
const transport = @import("transport.zig");
const geometry_mod = @import("mux_geometry.zig");
const receipts = @import("request_receipt.zig");
const c = @cImport({
    @cInclude("unistd.h");
    @cInclude("transport_bridge.h");
});

fn ready(id: transport.SessionId) !void {
    var buffer: [128]u8 = undefined;
    const line = try std.fmt.bufPrint(&buffer, "READY {s}\n", .{id.slice()});
    if (c.write(1, line.ptr, line.len) != line.len) return error.WriteFailed;
}

pub fn main(init: std.process.Init) !void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    const mode = args.next() orelse return error.InvalidCommand;
    if (std.mem.eql(u8, mode, "live") or std.mem.eql(u8, mode, "live-restore")) {
        const restoring = std.mem.eql(u8, mode, "live-restore");
        var daemon = if (restoring)
            try daemon_mod.Daemon.restore(std.heap.c_allocator, .{ .columns = 80, .rows = 24 }, try transport.SessionId.parse(args.next() orelse return error.InvalidCommand))
        else
            try daemon_mod.Daemon.createNamed(std.heap.c_allocator, .{ .columns = 80, .rows = 24 }, "crash-test");
        defer daemon.deinit();
        if (!restoring) {
            _ = try daemon.server.session.createWindow("main");
            try daemon.publish();
        }
        try ready(daemon.paths.id);
        try daemon.run("/bin/sh");
        return;
    }
    if (std.mem.eql(u8, mode, "write")) {
        const scenario = args.next() orelse "published";
        var daemon = try daemon_mod.Daemon.createNamed(std.heap.c_allocator, .{ .columns = 80, .rows = 24 }, "crash-test");
        // Intentionally no defer: the parent kills this process without cleanup.
        _ = try daemon.server.session.createWindow("checkpoint-window");
        try daemon.publish();
        const interrupted = std.mem.eql(u8, scenario, "partial") or std.mem.eql(u8, scenario, "committed") or std.mem.startsWith(u8, scenario, "checkpoint-");
        if (interrupted) try ready(daemon.paths.id);
        if (std.mem.eql(u8, scenario, "partial")) c.yam_test_state_failure(7);
        if (std.mem.eql(u8, scenario, "committed")) c.yam_test_state_failure(8);
        if (std.mem.eql(u8, scenario, "checkpoint-before")) c.yam_test_state_failure(9);
        if (std.mem.eql(u8, scenario, "checkpoint-after")) c.yam_test_state_failure(10);
        const base = daemon.server.session.journal.next_sequence;
        try daemon.server.session.journal.beginRequest(.{ .request = .{ .id = [_]u8{1} ** 16, .base_sequence = base }, .digest = [_]u8{2} ** 32, .outcome = .{ .operation = 2, .window_id = 1, .pane_id = 0 } });
        const late = try daemon.server.session.createWindow("journal-window");
        const window = &daemon.server.session.windows[late].?;
        const pane = try window.splitFocused(.vertical);
        _ = try daemon.server.session.journal.appendBatch(&.{.{ .kind = .pane_split, .target = .{ .window = late, .pane = pane }, .detail = .{ .split = .vertical }, .split_source = 0 }});
        try daemon.server.session.focusPane(late, 0);
        if (!try daemon.server.session.resizePane(0, .down, .{ .x = 0, .y = 0, .width = 80, .height = 24 }, 2)) return error.TestExpectedResize;
        if (std.mem.startsWith(u8, scenario, "checkpoint-")) try daemon.publish();
        if (!interrupted) try ready(daemon.paths.id);
        while (true) _ = c.pause();
    }
    if (!std.mem.eql(u8, mode, "restore")) return error.InvalidCommand;
    const id = try transport.SessionId.parse(args.next() orelse return error.InvalidCommand);
    const scenario = args.next() orelse "published";
    var restored = try daemon_mod.Daemon.restore(std.heap.c_allocator, .{ .columns = 80, .rows = 24 }, id);
    defer restored.deinit();
    if (std.mem.eql(u8, scenario, "partial")) {
        if (restored.server.session.openCount() != 1 or restored.server.session.active_window != 0 or restored.server.session.journal.requests.count != 0) return error.TestWrongPartialOutcome;
    } else if (std.mem.eql(u8, scenario, "committed")) {
        if (restored.server.session.openCount() != 2 or restored.server.session.active_window != 0 or restored.server.session.windows[1].?.paneCount() != 1) return error.TestWrongCommitOutcome;
    } else {
        if (restored.server.session.openCount() != 2 or restored.server.session.active_window != 1) return error.TestWrongWindows;
        const window = restored.server.session.active();
        if (!std.mem.eql(u8, window.nameSlice(), "journal-window") or window.paneCount() != 2 or window.focused_pane != 0) return error.TestWrongPanes;
        const geometry = try geometry_mod.capture(&window.tree);
        if (geometry.count != 1 or geometry.ratios[0] <= 500) return error.TestWrongGeometry;
    }
    if (!std.mem.eql(u8, scenario, "partial")) {
        const outcome = try restored.server.session.journal.requests.lookup(receipts.Request{ .id = [_]u8{1} ** 16, .base_sequence = 5 }, [_]u8{2} ** 32);
        if (outcome == null or outcome.?.window_id != 1) return error.TestMissingReceipt;
    }
    for (&restored.server.session.windows) |*maybe| if (maybe.*) |*window| {
        var panes = window.panes.valueIterator();
        while (panes.next()) |pane| if (pane.handle != null or pane.inputPending()) return error.TestReplayedEffects;
    };
    if (!std.mem.eql(u8, restored.nameSlice(), "crash-test")) return error.TestWrongSessionName;
    if (restored.server.session.journal.events.items.len != 0) return error.TestInventedEvents;
    if (c.write(1, "RESTORED\n", 9) != 9) return error.WriteFailed;
}
