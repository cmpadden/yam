const std = @import("std");

const c = @cImport({
    @cInclude("pane_bridge.h");
});

pub const Handle = struct {
    raw: *c.YamPane,

    pub fn spawn(shell: [*:0]const u8, columns: u16, rows: u16) !Handle {
        return .{ .raw = c.yam_pane_create(shell, columns, rows) orelse return error.SpawnFailed };
    }

    pub fn deinit(self: *Handle) void {
        c.yam_pane_destroy(self.raw);
        self.* = undefined;
    }

    pub fn fd(self: Handle) std.posix.fd_t {
        return c.yam_pane_fd(self.raw);
    }

    pub fn pid(self: Handle) std.posix.pid_t {
        return c.yam_pane_pid(self.raw);
    }

    pub fn terminal(self: Handle) *anyopaque {
        return c.yam_pane_terminal(self.raw).?;
    }

    pub fn renderCache(self: Handle) *anyopaque {
        return c.yam_pane_render_cache(self.raw).?;
    }

    pub fn resize(self: Handle, columns: u16, rows: u16) !void {
        if (!c.yam_pane_resize(self.raw, columns, rows)) return error.ResizeFailed;
    }

    pub fn cursor(self: Handle) ?Cursor {
        var x: u16 = 0;
        var y: u16 = 0;
        var visible = false;
        if (!c.yam_pane_cursor(self.raw, &x, &y, &visible)) return null;
        return .{ .x = x, .y = y, .visible = visible };
    }

    pub fn scroll(self: Handle, rows: i64) u64 {
        return c.yam_pane_scroll(self.raw, rows);
    }

    pub fn scrollBottom(self: Handle) void {
        c.yam_pane_scroll_bottom(self.raw);
    }

    pub fn scrollbar(self: Handle) ?Scrollbar {
        var total: u64 = 0;
        var offset: u64 = 0;
        var visible_rows: u64 = 0;
        if (!c.yam_pane_scrollbar(self.raw, &total, &offset, &visible_rows)) return null;
        return .{ .total = total, .offset = offset, .visible_rows = visible_rows };
    }

    pub fn write(self: Handle, bytes: []const u8) !usize {
        const result = c.yam_pane_write(self.raw, bytes.ptr, bytes.len);
        if (result < 0) return error.WriteFailed;
        return @intCast(result);
    }

    /// Drain a single available chunk into libghostty. `would_block` means the
    /// caller has caught up and should return to its poll loop.
    pub fn drain(self: Handle) DrainResult {
        const result = c.yam_pane_drain(self.raw);
        if (result > 0) return .{ .bytes = @intCast(result) };
        if (result == 0) return .eof;
        if (result == -2) return .would_block;
        return .failed;
    }

    pub fn exited(self: Handle) bool {
        return c.yam_pane_exited(self.raw);
    }
};

pub const Cursor = struct { x: u16, y: u16, visible: bool };
pub const Scrollbar = struct { total: u64, offset: u64, visible_rows: u64 };

pub const DrainResult = union(enum) {
    bytes: usize,
    would_block,
    eof,
    failed,
};
