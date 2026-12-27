const std = @import("std");
const c = @import("c");
const attachment = @import("attachment.zig");
const layout = @import("layout.zig");
const pane_mod = @import("pane.zig");
const session_mod = @import("session.zig");
const terminal_appearance = @import("terminal_appearance.zig");
const window_mod = @import("window.zig");

const Windows = @FieldType(session_mod.Session, "windows");
pub const Location = struct { window: session_mod.WindowId, pane: layout.PaneId };
const PollTarget = struct { location: Location, ref: pane_mod.LiveRef };
const read_events = c.POLLIN | c.POLLHUP | c.POLLERR | c.POLLNVAL;

pub const Failure = struct {
    count: u32 = 0,
    last_error: ?anyerror = null,

    pub fn record(self: *Failure, err: anyerror) void {
        self.count +|= 1;
        self.last_error = err;
    }

    pub fn merge(self: *Failure, other: Failure) void {
        if (other.last_error) |err| {
            self.count +|= other.count;
            self.last_error = err;
        }
    }
};

pub const DrainResult = struct {
    redraw: bool = false,
    paste_target_closed: bool = false,
    input_failures: Failure = .{},
};

pub const AttachmentPoll = struct { input: ?usize = null, output: ?usize = null };

/// A single poll snapshot. Non-pane descriptors come first; the suffix
/// maps readiness back to live pane identities, not just reusable fd numbers.
pub const Poll = struct {
    fds: std.ArrayListUnmanaged(c.pollfd) = .empty,
    panes: std.ArrayListUnmanaged(PollTarget) = .empty,

    pub fn deinit(self: *Poll, allocator: std.mem.Allocator) void {
        self.fds.deinit(allocator);
        self.panes.deinit(allocator);
    }

    pub fn reset(self: *Poll) void {
        self.fds.clearRetainingCapacity();
        self.panes.clearRetainingCapacity();
    }

    pub fn wait(self: *Poll, timeout_ms: c_int) c_int {
        return c.poll(self.fds.items.ptr, @intCast(self.fds.items.len), timeout_ms);
    }

    pub fn register(self: *Poll, allocator: std.mem.Allocator, fd: c_int, events: c_short) !usize {
        std.debug.assert(self.panes.items.len == 0);
        try self.fds.append(allocator, .{ .fd = fd, .events = events, .revents = 0 });
        return self.fds.items.len - 1;
    }

    pub fn registerPanes(self: *Poll, allocator: std.mem.Allocator, windows: *const Windows) !void {
        for (windows, 0..) |*slot, window_index| {
            const window = if (slot.*) |*window| window else continue;
            var iterator = window.panes.iterator();
            while (iterator.next()) |entry| {
                const handle = entry.value_ptr.handle orelse continue;
                const fd = handle.fd();
                if (fd < 0) continue;
                const events: c_short = @intCast(c.POLLIN | if (entry.value_ptr.inputPending()) c.POLLOUT else 0);
                try self.panes.ensureUnusedCapacity(allocator, 1);
                try self.fds.append(allocator, .{ .fd = fd, .events = events, .revents = 0 });
                self.panes.appendAssumeCapacity(.{
                    .location = .{ .window = @intCast(window_index), .pane = entry.key_ptr.* },
                    .ref = handle.live_ref,
                });
            }
        }
    }

    /// Registers each descriptor once. Socket attachments use one descriptor
    /// for both directions, preventing two entries from producing stale events
    /// after one side disconnects the shared attachment.
    pub fn registerAttachment(self: *Poll, allocator: std.mem.Allocator, client: attachment.Attachment, output_pending: bool) !AttachmentPoll {
        const shared_fd = client.input_fd == client.output_fd;
        const input_events: c_short = @intCast(c.POLLIN | if (shared_fd and output_pending) c.POLLOUT else 0);
        const input_index = try self.register(allocator, client.input_fd, input_events);
        if (!output_pending) return .{ .input = input_index };
        if (shared_fd) return .{ .input = input_index, .output = input_index };
        return .{ .input = input_index, .output = try self.register(allocator, client.output_fd, c.POLLOUT) };
    }

    /// Flushes pending pane input and drains ready PTY output under a shared
    /// byte budget. Redraw on active output or visible activity changes.
    pub fn drain(self: *const Poll, windows: *Windows, active_window: session_mod.WindowId, show_activity: bool, paste_target: ?pane_mod.LiveRef, now_ms: u64) DrainResult {
        var result: DrainResult = .{};
        // Avoid a busy pane monopolizing the event loop. Remaining PTY bytes
        // stay readable and are picked up by the next poll turn.
        var drain_budget: usize = 256 * 1024;
        for (self.fds.items[self.fds.items.len - self.panes.items.len ..], self.panes.items) |poll_fd, target| {
            if (poll_fd.revents == 0) continue;
            const window = if (windows[target.location.window]) |*window| window else continue;
            const pane = window.panes.getPtr(target.location.pane) orelse continue;
            const handle = pane.handle orelse continue;
            if (!std.meta.eql(handle.live_ref, target.ref) or handle.fd() != poll_fd.fd) continue;
            if ((poll_fd.revents & c.POLLOUT) != 0) _ = handle.flushInput() catch |err| {
                result.input_failures.record(err);
                handle.input.discard();
            };
            if (drain_budget == 0 or (poll_fd.revents & read_events) == 0) continue;
            // One bounded VT write per pane per poll turn gives stdin and
            // other panes a scheduling point even while a command floods us.
            const active = target.location.window == active_window;
            const previous = if (!result.redraw and !active and show_activity) handle.programStatus().activity() else null;
            const drained = handle.drain();
            switch (drained) {
                .bytes => |count| {
                    drain_budget -= @min(count, drain_budget);
                    pane.updateRenderHold(now_ms);
                    if (active or (previous != null and previous.? != handle.programStatus().activity())) result.redraw = true;
                },
                .eof, .failed => if (pane.run) |*execution| {
                    execution.output = if (drained == .eof) .eof else .failed;
                    retirePty(pane);
                    if (std.meta.eql(paste_target, @as(?pane_mod.LiveRef, handle.live_ref))) result.paste_target_closed = true;
                    if (active or (previous != null and previous.? != handle.programStatus().activity())) result.redraw = true;
                },
                .would_block => {},
            }
        }
        return result;
    }
};

pub const Exit = struct {
    handle: pane_mod.Handle,
    kind: union(enum) { retained, close: Location },
};

pub const Exits = struct {
    exits: std.ArrayListUnmanaged(Exit) = .empty,

    pub fn deinit(self: *Exits, allocator: std.mem.Allocator) void {
        self.exits.deinit(allocator);
    }

    /// Ordinary shells close on exit. Direct runs retain the terminal and
    /// waitpid result independently of the remaining PTY output.
    pub fn observe(self: *Exits, allocator: std.mem.Allocator, windows: *Windows) ![]const Exit {
        self.exits.clearRetainingCapacity();
        // Reserve before consuming any waitpid result. One report per pane
        // at most, with the same bounds as the live window trees.
        var count: usize = 0;
        for (windows) |*slot| if (slot.*) |*window| {
            count += window.panes.count();
        };
        try self.exits.ensureTotalCapacity(allocator, count);
        for (windows, 0..) |*maybe_window, window_index| {
            if (maybe_window.*) |*window| {
                var iterator = window.panes.iterator();
                while (iterator.next()) |entry| {
                    const pane = entry.value_ptr;
                    const handle = pane.handle orelse continue;
                    if (pane.run) |*execution| {
                        // Hold the exited leader's PID while workers still
                        // own the slave. Closing the pane can then signal
                        // the original group, never a recycled numeric PID.
                        if (execution.exit == null) {
                            execution.exit = handle.observeExit() orelse continue;
                            handle.input.discard();
                            self.exits.appendAssumeCapacity(.{ .handle = handle, .kind = .retained });
                        }
                        // Some systems revoke the slave at leader exit even
                        // when another group member has it open. End the group
                        // before reaping the leader, including on that path.
                        if (execution.output != .open and handle.pid() > 0) handle.finishObserved();
                    } else if (handle.reap() != null) {
                        self.exits.appendAssumeCapacity(.{ .handle = handle, .kind = .{ .close = .{ .window = @intCast(window_index), .pane = entry.key_ptr.* } } });
                    }
                }
            }
        }
        return self.exits.items;
    }
};

/// Journal capacity can prevent removing an exited shell's pane. Its
/// terminal stays available, but its PTY can no longer service I/O.
pub fn retirePty(pane: *window_mod.Pane) void {
    pane.render_hold = .off;
    pane.handle.?.closePty();
}

/// Run at most one bounded incremental scrollback compression step across
/// quiet panes on an idle poll turn.
pub fn stepIdleCompression(windows: *Windows, now_ms: u64) void {
    for (windows) |*maybe_window| {
        if (maybe_window.*) |*window| {
            var panes = window.panes.valueIterator();
            while (panes.next()) |pane| {
                if (pane.stepIdleCompression(now_ms)) return;
            }
        }
    }
}

pub fn expireRenderHolds(window: ?*window_mod.Window, now_ms: u64) bool {
    const active = window orelse return false;
    var expired = false;
    var panes = active.panes.valueIterator();
    while (panes.next()) |pane| {
        if (pane.expireRenderHold(now_ms)) expired = true;
    }
    return expired;
}

pub fn renderHoldDeadline(window: ?*const window_mod.Window) ?u64 {
    const active = window orelse return null;
    var soonest: ?u64 = null;
    var panes = active.panes.valueIterator();
    while (panes.next()) |pane| {
        if (pane.renderHoldDeadline()) |deadline| soonest = @min(soonest orelse deadline, deadline);
    }
    return soonest;
}

test "readiness for a replaced pane does not flush input through a reused fd" {
    const allocator = std.testing.allocator;
    var windows: Windows = @splat(null);
    windows[0] = window_mod.Window.init(allocator, "main");
    const window = &windows[0].?;
    defer window.deinit();
    const id = try window.createInitialPane();
    const pane = window.panes.getPtr(id).?;
    pane.handle = try pane_mod.Handle.spawn("/bin/sh", 8, 2);

    var poll: Poll = .{};
    defer poll.deinit(allocator);
    _ = try poll.register(allocator, 42, c.POLLIN);
    try poll.registerPanes(allocator, &windows);
    pane.handle.?.deinit();
    pane.handle = null;
    pane.handle = try pane_mod.Handle.spawn("/bin/sh", 8, 2);
    try pane.queueInput("queued");
    // Simulate the replacement reusing the fd reported by the snapshot.
    poll.fds.items[1].fd = pane.handle.?.fd();
    poll.fds.items[1].revents = c.POLLOUT;
    _ = poll.drain(&windows, 0, false, null, 1);
    try std.testing.expectEqualStrings("queued", pane.handle.?.input.pending());
}

pub fn spawnMissingPanes(windows: *Windows, shell: [*:0]const u8, session_id: ?[*:0]const u8, appearance: terminal_appearance.Appearance) !void {
    for (windows) |*maybe_window| if (maybe_window.*) |*window| {
        var iterator = window.panes.iterator();
        while (iterator.next()) |entry| {
            if (entry.value_ptr.handle != null) continue;
            // Even a configured default command may have external effects.
            // Recovery starts shells only; commands are for new panes.
            const handle = try pane_mod.Handle.spawnInSession(shell, null, null, 1, 1, session_id);
            handle.setAppearance(appearance);
            entry.value_ptr.handle = handle;
        }
    };
}
