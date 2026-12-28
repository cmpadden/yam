const std = @import("std");
const frame = @import("frame.zig");
const snapshot_mod = @import("snapshot.zig");

const c = @import("c");

pub const CursorShape = snapshot_mod.CursorShape;
pub const Cursor = snapshot_mod.Cursor;
pub const Point = struct { x: u16, y: u16 };
pub const Scrollbar = struct { total: u64, offset: u64, visible_rows: u64 };

pub const CompressionResult = enum { unsupported, pending, complete };

pub const MemoryUsage = struct {
    resident_bytes: u64 = 0,
    compressed_pages: u64 = 0,
    compression_supported: bool = false,
};

pub const SearchSummary = struct {
    total_matches: usize = 0,
    selected_index: ?usize = null,
};

/// Window lists show the highest-priority activity from any of their panes.
pub const Activity = enum {
    none,
    working,
    done,
    failed,
    blocked,

    pub fn summarize(a: Activity, b: Activity) Activity {
        return @fromBackingInt(@intCast(@max(@backingInt(a), @backingInt(b))));
    }
};

pub const ProgramStatus = struct {
    pub const State = enum(u8) { idle = 0, working = 1, done = 2, blocked = 3, err = 4 };
    pub const Kind = enum(u8) { none = 0, permission = 1, question = 2, auth = 3 };

    active: bool = false,
    state: State = .idle,
    kind: Kind = .none,
    progress: i8 = -1,
    app: [64]u8 = @splat(0),
    app_len: usize = 0,
    message: [128]u8 = @splat(0),
    message_len: usize = 0,

    pub fn appSlice(self: *const ProgramStatus) []const u8 {
        return self.app[0..self.app_len];
    }

    pub fn messageSlice(self: *const ProgramStatus) []const u8 {
        return self.message[0..self.message_len];
    }

    pub fn activity(self: ProgramStatus) Activity {
        if (!self.active) return .none;
        return switch (self.state) {
            .idle => .none,
            .working => .working,
            .done => .done,
            .err => .failed,
            .blocked => .blocked,
        };
    }

    pub fn stateLabel(self: ProgramStatus) []const u8 {
        return switch (self.state) {
            .idle => "idle",
            .working => "working",
            .done => "done",
            .blocked => switch (self.kind) {
                .permission => "blocked:permission",
                .question => "blocked:question",
                .auth => "blocked:auth",
                .none => "blocked",
            },
            .err => "error",
        };
    }
};

pub const ProgressReport = struct {
    pub const State = enum(u8) { set = 1, err = 2, indeterminate = 3, pause = 4 };
    state: State,
    progress: ?u8,
    revision: u64,
    reported_at_ms: u64,
};

pub const CommandCompletion = struct {
    duration_ms: u64,
    exit_code: ?i32,
};

pub const Notification = struct {
    title: [64]u8 = @splat(0),
    title_len: usize = 0,
    body: [160]u8 = @splat(0),
    body_len: usize = 0,

    pub fn titleSlice(self: *const Notification) []const u8 {
        return self.title[0..self.title_len];
    }

    pub fn bodySlice(self: *const Notification) []const u8 {
        return self.body[0..self.body_len];
    }
};

/// Durable grid reference owned by copy mode. Tracks its cell through live PTY
/// output, scrolling, scrollback pruning, and resize without coordinate drift.
pub const TrackedRef = struct {
    raw: c.GhosttyTrackedGridRef,

    pub fn trackViewport(handle: Handle, point: Point) !TrackedRef {
        var gp = std.mem.zeroes(c.GhosttyPoint);
        gp.tag = c.GHOSTTY_POINT_TAG_VIEWPORT;
        gp.value.coordinate = .{ .x = point.x, .y = point.y };
        var raw: c.GhosttyTrackedGridRef = null;
        if (c.ghostty_terminal_grid_ref_track(@ptrCast(handle.terminal()), gp, &raw) != c.GHOSTTY_SUCCESS or raw == null) {
            return error.TrackedRefFailed;
        }
        return .{ .raw = raw };
    }

    pub fn deinit(self: *TrackedRef) void {
        c.ghostty_tracked_grid_ref_free(self.raw);
        self.* = undefined;
    }

    pub fn hasValue(self: TrackedRef) bool {
        return c.ghostty_tracked_grid_ref_has_value(self.raw);
    }

    pub fn viewportPoint(self: TrackedRef) ?Point {
        var coord = std.mem.zeroes(c.GhosttyPointCoordinate);
        if (c.ghostty_tracked_grid_ref_point(self.raw, c.GHOSTTY_POINT_TAG_VIEWPORT, &coord) != c.GHOSTTY_SUCCESS) return null;
        if (coord.x > std.math.maxInt(u16) or coord.y > std.math.maxInt(u16)) return null;
        return .{ .x = @intCast(coord.x), .y = @intCast(coord.y) };
    }

    pub fn setViewport(self: TrackedRef, handle: Handle, point: Point) !void {
        var gp = std.mem.zeroes(c.GhosttyPoint);
        gp.tag = c.GHOSTTY_POINT_TAG_VIEWPORT;
        gp.value.coordinate = .{ .x = point.x, .y = point.y };
        if (c.ghostty_tracked_grid_ref_set(self.raw, @ptrCast(handle.terminal()), gp) != c.GHOSTTY_SUCCESS) {
            return error.TrackedRefFailed;
        }
    }

    pub fn snapshotRef(self: TrackedRef) ?c.GhosttyGridRef {
        var ref = std.mem.zeroes(c.GhosttyGridRef);
        if (c.ghostty_tracked_grid_ref_snapshot(self.raw, &ref) != c.GHOSTTY_SUCCESS) return null;
        return ref;
    }
};

/// Incremental scrollback and active-screen search owned by copy mode.
pub const Search = struct {
    raw: c.GhosttySearch,

    pub fn init(handle: Handle) !Search {
        var raw: c.GhosttySearch = null;
        if (c.ghostty_search_new(null, &raw, @ptrCast(handle.terminal())) != c.GHOSTTY_SUCCESS or raw == null) {
            return error.SearchInitFailed;
        }
        var scroll_policy: c.GhosttySearchScroll = c.GHOSTTY_SEARCH_SCROLL_IF_NEEDED;
        _ = c.ghostty_search_set(raw, c.GHOSTTY_SEARCH_OPT_SELECT_SCROLL, &scroll_policy);
        return .{ .raw = raw };
    }

    pub fn deinit(self: *Search) void {
        c.ghostty_search_free(self.raw);
        self.* = undefined;
    }

    pub fn setNeedle(self: *Search, needle: []const u8) !void {
        if (needle.len == 0) {
            if (c.ghostty_search_set(self.raw, c.GHOSTTY_SEARCH_OPT_NEEDLE, null) != c.GHOSTTY_SUCCESS) return error.SearchFailed;
            return;
        }
        var str = c.GhosttyString{ .ptr = needle.ptr, .len = needle.len };
        if (c.ghostty_search_set(self.raw, c.GHOSTTY_SEARCH_OPT_NEEDLE, &str) != c.GHOSTTY_SUCCESS) return error.SearchFailed;
    }

    pub fn run(self: *Search) !void {
        if (c.ghostty_search_run(self.raw) != c.GHOSTTY_SUCCESS) return error.SearchFailed;
    }

    pub fn selectNext(self: *Search) !bool {
        const res = c.ghostty_search_select_next(self.raw);
        if (res == c.GHOSTTY_SUCCESS) return true;
        if (res == c.GHOSTTY_NO_VALUE) return false;
        return error.SearchFailed;
    }

    pub fn selectPrev(self: *Search) !bool {
        const res = c.ghostty_search_select_prev(self.raw);
        if (res == c.GHOSTTY_SUCCESS) return true;
        if (res == c.GHOSTTY_NO_VALUE) return false;
        return error.SearchFailed;
    }

    pub fn summary(self: *const Search) SearchSummary {
        var total: usize = 0;
        _ = c.ghostty_search_get(self.raw, c.GHOSTTY_SEARCH_DATA_TOTAL_MATCHES, &total);
        var selected: usize = 0;
        const has_selected = c.ghostty_search_get(self.raw, c.GHOSTTY_SEARCH_DATA_SELECTED_INDEX, &selected) == c.GHOSTTY_SUCCESS;
        return .{ .total_matches = total, .selected_index = if (has_selected) selected else null };
    }

    pub fn selectedMatch(self: *const Search) ?c.GhosttySelection {
        var sel = std.mem.zeroes(c.GhosttySelection);
        if (c.ghostty_search_get(self.raw, c.GHOSTTY_SEARCH_DATA_SELECTED_MATCH, &sel) != c.GHOSTTY_SUCCESS) return null;
        return sel;
    }
};

/// Identifies one live PTY incarnation, not its reusable window/pane slot.
/// This is a routing hint, not a credential. Never snapshot or journal it.
pub const LiveRef = struct {
    const Uuid = @import("transport.zig").SessionId;
    pub const length = Uuid.length;
    bytes: [length:0]u8,

    fn fromUuid(id: Uuid) LiveRef {
        var ref: LiveRef = .{ .bytes = @splat(0) };
        @memcpy(&ref.bytes, id.slice());
        return ref;
    }

    fn generate() !LiveRef {
        return fromUuid(try Uuid.generate());
    }

    pub fn parse(text: []const u8) !LiveRef {
        return fromUuid(Uuid.parse(text) catch return error.InvalidPaneRef);
    }
};

/// JSON projection used by discovery and launch. The referenced bytes live
/// only until the synchronous response has been serialized.
pub const Address = struct {
    session_id: []const u8,
    window_id: u16,
    pane_id: u32,
    pane_ref: []const u8,
};

/// One ordered stream of user input and terminal replies for a live PTY.
/// The PTY, not layout/pane storage, owns the stable callback context.
pub const InputQueue = struct {
    bytes: std.ArrayListUnmanaged(u8) = .empty,
    start: usize = 0,
    reply_error: ?anyerror = null,

    pub const max_bytes = 64 * 1024;
    const allocator = std.heap.c_allocator;

    pub fn pending(self: *const InputQueue) []const u8 {
        return self.bytes.items[self.start..];
    }

    pub fn prepare(self: *InputQueue, length: usize) !void {
        const unread = self.pending();
        if (length > max_bytes - unread.len) return error.PaneInputBackpressure;
        if (self.start != 0) {
            std.mem.copyForwards(u8, self.bytes.items[0..unread.len], unread);
            self.bytes.items.len = unread.len;
            self.start = 0;
        }
        const required = unread.len + length;
        if (self.bytes.capacity < required) {
            const capacity = @min(max_bytes, @max(required, 2 * self.bytes.capacity));
            try self.bytes.ensureTotalCapacityPrecise(allocator, capacity);
        }
    }

    pub fn appendPrepared(self: *InputQueue, bytes: []const u8) void {
        self.bytes.appendSliceAssumeCapacity(bytes);
    }

    pub fn discard(self: *InputQueue) void {
        self.bytes.clearRetainingCapacity();
        self.start = 0;
    }

    fn onReply(context: ?*anyopaque, bytes: [*c]const u8, length: usize) callconv(.c) void {
        if (length == 0) return;
        const self: *InputQueue = @ptrCast(@alignCast(context.?));
        self.prepare(length) catch |err| {
            self.reply_error = err;
            return;
        };
        self.appendPrepared(bytes[0..length]);
    }
};

test "Ghostty replies share the bounded FIFO with pane input" {
    const handle = try Handle.spawn("/bin/sh", 80, 24);
    var owned = handle;
    defer owned.deinit();
    const queue = handle.input;
    try queue.prepare(3);
    queue.appendPrepared("one");
    const query = "\x1b[5n";
    c.ghostty_terminal_vt_write(@ptrCast(handle.terminal()), query.ptr, query.len);
    try queue.prepare(3);
    queue.appendPrepared("two");
    try std.testing.expectEqualStrings("one\x1b[0ntwo", queue.pending());

    const padding = &@as([InputQueue.max_bytes - 10]u8, @splat('x'));
    try queue.prepare(padding.len);
    queue.appendPrepared(padding);
    c.ghostty_terminal_vt_write(@ptrCast(handle.terminal()), query.ptr, query.len);
    try std.testing.expectEqual(error.PaneInputBackpressure, handle.takeReplyError().?);
    try std.testing.expect(handle.takeReplyError() == null);
    try std.testing.expectEqual(InputQueue.max_bytes, queue.pending().len);
    try std.testing.expectEqualSlices(u8, padding, queue.pending()[10..]);
    queue.start = InputQueue.max_bytes - 2;
    c.ghostty_terminal_vt_write(@ptrCast(handle.terminal()), query.ptr, query.len);
    try std.testing.expectEqualStrings("xx\x1b[0n", queue.pending());
}

pub const Handle = struct {
    raw: *c.YamPane,
    render_cache: snapshot_mod.RenderCache,
    live_ref: LiveRef,
    input: *InputQueue,

    pub fn spawn(shell: [*:0]const u8, columns: u16, rows: u16) !Handle {
        return spawnInSession(shell, null, null, columns, rows, null);
    }

    pub fn spawnInSession(shell: [*:0]const u8, command: ?[*:0]const u8, cwd: ?[*:0]const u8, columns: u16, rows: u16, session_id: ?[*:0]const u8) !Handle {
        return spawnWith(.{ .shell = .{ .path = shell, .command = command } }, cwd, columns, rows, session_id);
    }

    pub const Launch = union(enum) {
        shell: struct { path: [*:0]const u8, command: ?[*:0]const u8 },
        argv: [:null]const ?[*:0]const u8,
    };

    pub fn spawnWith(launch: Launch, cwd: ?[*:0]const u8, columns: u16, rows: u16, session_id: ?[*:0]const u8) !Handle {
        const live_ref = try LiveRef.generate();
        const ref_ptr: ?[*:0]const u8 = if (session_id != null) &live_ref.bytes else null;
        const raw = switch (launch) {
            .shell => |shell| c.yam_pane_create(shell.path, shell.command, cwd, columns, rows, session_id, ref_ptr, null),
            .argv => |argv| c.yam_pane_create(null, null, cwd, columns, rows, session_id, ref_ptr, @ptrCast(argv.ptr)),
        } orelse return error.SpawnFailed;
        errdefer c.yam_pane_destroy(raw);
        const input = try InputQueue.allocator.create(InputQueue);
        errdefer InputQueue.allocator.destroy(input);
        input.* = .{};
        const cache = try snapshot_mod.RenderCache.init();
        c.yam_pane_set_reply_sink(raw, InputQueue.onReply, input);
        return .{ .raw = raw, .render_cache = cache, .live_ref = live_ref, .input = input };
    }

    pub fn start(self: Handle) !void {
        if (!c.yam_pane_start(self.raw, true)) return error.SpawnFailed;
    }

    pub fn cancelStart(self: Handle) void {
        _ = c.yam_pane_start(self.raw, false);
    }

    pub fn closePty(self: Handle) void {
        c.yam_pane_close_pty(self.raw);
        self.input.discard();
    }

    pub fn deinit(self: *Handle) void {
        self.render_cache.deinit();
        c.yam_pane_destroy(self.raw);
        self.input.bytes.deinit(InputQueue.allocator);
        InputQueue.allocator.destroy(self.input);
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

    pub fn renderCache(self: *const Handle) *const snapshot_mod.RenderCache {
        return &self.render_cache;
    }

    pub fn captureFrame(self: *Handle, output: *frame.Frame, damage: ?*frame.Damage, destination_y: usize) !bool {
        return snapshot_mod.captureDirtyInto(self.terminal(), &self.render_cache, output, damage, destination_y);
    }

    /// True while the running program has DEC synchronized output (mode 2026)
    /// enabled via `GHOSTTY_TERMINAL_OPT_RENDER_HOLD`.
    pub fn renderHeld(self: Handle) bool {
        return c.yam_pane_render_held(self.raw);
    }

    pub fn takeBell(self: Handle) bool {
        return c.yam_pane_take_bell(self.raw);
    }

    pub fn takeNotification(self: Handle) ?Notification {
        var raw = std.mem.zeroes(c.YamNotification);
        if (!c.yam_pane_take_notification(self.raw, &raw)) return null;
        var out: Notification = .{};
        out.title_len = @min(raw.title_len, out.title.len);
        @memcpy(out.title[0..out.title_len], @as([*]const u8, @ptrCast(&raw.title))[0..out.title_len]);
        out.body_len = @min(raw.body_len, out.body.len);
        @memcpy(out.body[0..out.body_len], @as([*]const u8, @ptrCast(&raw.body))[0..out.body_len]);
        return out;
    }

    pub fn takeCommandCompletion(self: Handle) ?CommandCompletion {
        var raw: c.YamCommandCompletion = undefined;
        if (!c.yam_pane_take_command_completion(self.raw, &raw)) return null;
        return .{
            .duration_ms = raw.duration_ms,
            .exit_code = if (raw.has_exit_code) raw.exit_code else null,
        };
    }

    pub fn takeClipboard(self: Handle, buf: []u8) ?[]const u8 {
        var len: usize = 0;
        if (!c.yam_pane_take_clipboard(self.raw, buf.ptr, buf.len, &len)) return null;
        return buf[0..len];
    }

    pub fn programStatus(self: Handle) ProgramStatus {
        var raw = std.mem.zeroes(c.YamProgramStatus);
        c.yam_pane_program_status(self.raw, &raw);
        if (!raw.active) return .{};
        var out: ProgramStatus = .{
            .active = true,
            .state = std.enums.fromInt(ProgramStatus.State, raw.state) orelse .idle,
            .kind = std.enums.fromInt(ProgramStatus.Kind, raw.kind) orelse .none,
            .progress = raw.progress,
            .app_len = @min(raw.app_len, 64),
            .message_len = @min(raw.message_len, 128),
        };
        @memcpy(out.app[0..out.app_len], @as([*]const u8, @ptrCast(&raw.app))[0..out.app_len]);
        @memcpy(out.message[0..out.message_len], @as([*]const u8, @ptrCast(&raw.message))[0..out.message_len]);
        return out;
    }

    pub fn progressReport(self: Handle) ?ProgressReport {
        var raw = std.mem.zeroes(c.YamProgressReport);
        c.yam_pane_progress_report(self.raw, &raw);
        return .{
            .state = std.enums.fromInt(ProgressReport.State, raw.state) orelse return null,
            .progress = if (raw.progress >= 0) @intCast(raw.progress) else null,
            .revision = raw.revision,
            .reported_at_ms = raw.reported_at_ms,
        };
    }

    /// Copy the pane's current OSC 0/2 title into `buf`.
    pub fn title(self: Handle, buf: []u8) []const u8 {
        var raw = std.mem.zeroes(c.GhosttyString);
        if (c.ghostty_terminal_get(@ptrCast(self.terminal()), c.GHOSTTY_TERMINAL_DATA_TITLE, &raw) != c.GHOSTTY_SUCCESS or raw.len == 0 or raw.ptr == null) {
            return "";
        }
        const n = @min(raw.len, buf.len);
        @memcpy(buf[0..n], raw.ptr[0..n]);
        return buf[0..n];
    }

    pub fn processCwd(self: Handle, buf: []u8) ?[:0]const u8 {
        const len = c.yam_pane_process_cwd(self.raw, buf.ptr, buf.len);
        return if (len == 0) null else buf[0..len :0];
    }

    /// Decode the pane's current OSC 7/9/1337 working directory into a
    /// null-terminated filesystem path suitable for spawning new panes.
    pub fn pwd(self: Handle, buf: []u8) ?[:0]const u8 {
        var raw = std.mem.zeroes(c.GhosttyString);
        if (c.ghostty_terminal_get(@ptrCast(self.terminal()), c.GHOSTTY_TERMINAL_DATA_PWD, &raw) != c.GHOSTTY_SUCCESS or raw.len == 0 or raw.ptr == null) {
            return null;
        }
        return decodePwdPath(raw.ptr[0..raw.len], buf);
    }

    pub fn resize(self: Handle, columns: u16, rows: u16) !void {
        return self.resizePixels(columns, rows, 0, 0);
    }

    pub fn resizePixels(self: Handle, columns: u16, rows: u16, cell_width: u16, cell_height: u16) !void {
        if (!c.yam_pane_resize(self.raw, columns, rows, cell_width, cell_height)) return error.ResizeFailed;
        try self.render_cache.markFullDirty();
    }

    pub fn cursor(self: Handle) ?Cursor {
        return self.render_cache.cursor(self.terminal());
    }

    pub fn scrollOffset(self: Handle) u64 {
        return if (self.scrollbar()) |sb| sb.offset else 0;
    }

    pub fn scroll(self: Handle, rows: isize) u64 {
        var behavior = std.mem.zeroes(c.GhosttyTerminalScrollViewport);
        behavior.tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA;
        behavior.value.delta = rows;
        _ = c.ghostty_terminal_scroll_viewport(@ptrCast(self.terminal()), behavior);
        return if (self.scrollbar()) |sb| sb.offset else 0;
    }

    pub fn scrollTop(self: Handle) u64 {
        var behavior = std.mem.zeroes(c.GhosttyTerminalScrollViewport);
        behavior.tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_TOP;
        _ = c.ghostty_terminal_scroll_viewport(@ptrCast(self.terminal()), behavior);
        return if (self.scrollbar()) |sb| sb.offset else 0;
    }

    pub fn scrollBottom(self: Handle) void {
        var behavior = std.mem.zeroes(c.GhosttyTerminalScrollViewport);
        behavior.tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM;
        _ = c.ghostty_terminal_scroll_viewport(@ptrCast(self.terminal()), behavior);
    }

    /// Jump across semantic shell prompts (OSC 133). Negative moves backward
    /// toward older prompts; positive moves forward.
    pub fn scrollPrompt(self: Handle, delta: isize) u64 {
        var behavior = std.mem.zeroes(c.GhosttyTerminalScrollViewport);
        behavior.tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA_PROMPT;
        behavior.value.delta_prompt = delta;
        _ = c.ghostty_terminal_scroll_viewport(@ptrCast(self.terminal()), behavior);
        return if (self.scrollbar()) |sb| sb.offset else 0;
    }

    pub fn codepoint(self: Handle, x: u16, y: u16) ?u21 {
        var ref = self.viewportGridRef(.{ .x = x, .y = y }) catch return null;
        var cell: c.GhosttyCell = 0;
        if (c.ghostty_grid_ref_cell(&ref, &cell) != c.GHOSTTY_SUCCESS) return null;
        var value: u32 = 0;
        if (c.ghostty_cell_get(cell, c.GHOSTTY_CELL_DATA_CODEPOINT, &value) != c.GHOSTTY_SUCCESS or value > std.math.maxInt(u21)) return null;
        return @intCast(value);
    }

    /// Install a selection anchored at a durable tracked reference and ending
    /// at the given viewport coordinate.
    pub fn setSelectionTracked(self: Handle, anchor: TrackedRef, endpoint: Point, rectangle: bool) !void {
        try self.installSelection(.{
            .start = anchor.snapshotRef() orelse return error.SelectionFailed,
            .end = try self.viewportGridRef(endpoint),
            .rectangle = rectangle,
        });
    }

    /// Select complete rows regardless of which end the cursor is on. Resolve
    /// both rows in screen coordinates so the anchor can be offscreen.
    pub fn setLineSelectionTracked(self: Handle, anchor: TrackedRef, viewport_row: u16, last_column: u16) !void {
        var coord = std.mem.zeroes(c.GhosttyPointCoordinate);
        if (c.ghostty_tracked_grid_ref_point(anchor.raw, c.GHOSTTY_POINT_TAG_SCREEN, &coord) != c.GHOSTTY_SUCCESS) return error.SelectionFailed;
        const viewport = self.scrollbar() orelse return error.SelectionFailed;
        const cursor_row = std.math.cast(u32, viewport.offset + viewport_row) orelse return error.SelectionFailed;
        try self.installSelection(.{
            .start = try self.gridRef(c.GHOSTTY_POINT_TAG_SCREEN, .{ .x = 0, .y = @min(coord.y, cursor_row) }),
            .end = try self.gridRef(c.GHOSTTY_POINT_TAG_SCREEN, .{ .x = last_column, .y = @max(coord.y, cursor_row) }),
            .rectangle = false,
        });
    }

    pub fn installSelection(self: Handle, selection: c.GhosttySelection) !void {
        const term: c.GhosttyTerminal = @ptrCast(self.terminal());
        if (c.ghostty_terminal_set(term, c.GHOSTTY_TERMINAL_OPT_SELECTION, &selection) != c.GHOSTTY_SUCCESS) return error.SelectionFailed;
    }

    pub fn selectWord(self: Handle, point: Point) !bool {
        const term: c.GhosttyTerminal = @ptrCast(self.terminal());
        var ref = try self.viewportGridRef(point);
        var opts = std.mem.zeroes(c.GhosttyTerminalSelectWordOptions);
        opts.size = @sizeOf(c.GhosttyTerminalSelectWordOptions);
        opts.ref = ref;
        var sel = std.mem.zeroes(c.GhosttySelection);
        const res = c.ghostty_terminal_select_word(term, &opts, &sel);
        if (res == c.GHOSTTY_NO_VALUE) return false;
        if (res != c.GHOSTTY_SUCCESS) return error.SelectionFailed;
        try self.installSelection(sel);
        _ = &ref;
        return true;
    }

    pub fn selectLine(self: Handle, point: Point) !bool {
        const term: c.GhosttyTerminal = @ptrCast(self.terminal());
        const ref = try self.viewportGridRef(point);
        var opts = std.mem.zeroes(c.GhosttyTerminalSelectLineOptions);
        opts.size = @sizeOf(c.GhosttyTerminalSelectLineOptions);
        opts.ref = ref;
        var sel = std.mem.zeroes(c.GhosttySelection);
        const res = c.ghostty_terminal_select_line(term, &opts, &sel);
        if (res == c.GHOSTTY_NO_VALUE) return false;
        if (res != c.GHOSTTY_SUCCESS) return error.SelectionFailed;
        try self.installSelection(sel);
        return true;
    }

    /// Select the entire command output block containing `point` (OSC 133).
    pub fn selectOutput(self: Handle, point: Point) !bool {
        const term: c.GhosttyTerminal = @ptrCast(self.terminal());
        const ref = try self.viewportGridRef(point);
        var sel = std.mem.zeroes(c.GhosttySelection);
        const res = c.ghostty_terminal_select_output(term, &ref, &sel);
        if (res == c.GHOSTTY_NO_VALUE) return false;
        if (res != c.GHOSTTY_SUCCESS) return error.SelectionFailed;
        try self.installSelection(sel);
        return true;
    }

    pub fn selectAll(self: Handle) !bool {
        const term: c.GhosttyTerminal = @ptrCast(self.terminal());
        var sel = std.mem.zeroes(c.GhosttySelection);
        const res = c.ghostty_terminal_select_all(term, &sel);
        if (res == c.GHOSTTY_NO_VALUE) return false;
        if (res != c.GHOSTTY_SUCCESS) return error.SelectionFailed;
        try self.installSelection(sel);
        return true;
    }

    pub fn hasSelection(self: Handle) bool {
        const term: c.GhosttyTerminal = @ptrCast(self.terminal());
        var sel = std.mem.zeroes(c.GhosttySelection);
        return c.ghostty_terminal_get(term, c.GHOSTTY_TERMINAL_DATA_SELECTION, &sel) == c.GHOSTTY_SUCCESS;
    }

    pub fn clearSelection(self: Handle) void {
        _ = c.ghostty_terminal_set(@ptrCast(self.terminal()), c.GHOSTTY_TERMINAL_OPT_SELECTION, null);
    }

    pub fn copySelection(self: Handle, allocator: std.mem.Allocator, linewise: bool) ![]u8 {
        const term: c.GhosttyTerminal = @ptrCast(self.terminal());
        var selection = std.mem.zeroes(c.GhosttySelection);
        if (c.ghostty_terminal_get(term, c.GHOSTTY_TERMINAL_DATA_SELECTION, &selection) != c.GHOSTTY_SUCCESS) {
            return error.SelectionCopyFailed;
        }
        const formatter = try plainFormatter(term, &selection);
        defer c.ghostty_formatter_free(formatter);
        var bytes: ?[*]u8 = null;
        var length: usize = 0;
        if (c.ghostty_formatter_format_alloc(formatter, null, @ptrCast(&bytes), &length) != c.GHOSTTY_SUCCESS) {
            return error.SelectionCopyFailed;
        }
        defer if (bytes) |value| c.ghostty_free(null, value, length);
        const append_newline = linewise and (length == 0 or bytes.?[length - 1] != '\n');
        const out_len = length + @intFromBool(append_newline);
        const out = try allocator.alloc(u8, out_len);
        if (length != 0) @memcpy(out[0..length], bytes.?[0..length]);
        if (append_newline) out[length] = '\n';
        return out;
    }

    pub const max_capture_rows = 200;
    pub const max_capture_bytes = 32 * 1024;
    pub const Capture = struct { text: []const u8, truncated: bool };

    /// Plain text from the newest retained rows, independent of the UI's
    /// viewport and selection. Stop at the primary cursor row to avoid
    /// returning an empty tail of unused screen rows for a short command.
    pub fn captureTail(self: Handle, rows: u16, buf: []u8) !Capture {
        if (rows == 0 or rows > max_capture_rows or buf.len > max_capture_bytes) return error.CaptureFailed;
        const term: c.GhosttyTerminal = @ptrCast(self.terminal());
        const scroll_info = self.scrollbar() orelse return error.CaptureFailed;
        if (scroll_info.total == 0) return .{ .text = "", .truncated = false };
        var cols: u16 = 0;
        var cursor_y: u16 = undefined;
        var screen: c.GhosttyTerminalScreen = undefined;
        if (c.ghostty_terminal_get(term, c.GHOSTTY_TERMINAL_DATA_COLS, &cols) != c.GHOSTTY_SUCCESS or cols == 0 or
            c.ghostty_terminal_get(term, c.GHOSTTY_TERMINAL_DATA_CURSOR_Y, &cursor_y) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_get(term, c.GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen) != c.GHOSTTY_SUCCESS) return error.CaptureFailed;
        const last = if (screen == c.GHOSTTY_TERMINAL_SCREEN_PRIMARY)
            @min(scroll_info.total -| scroll_info.visible_rows + cursor_y, scroll_info.total - 1)
        else
            scroll_info.total - 1;
        // Also bound work when a very wide terminal contains only blanks.
        const first = last + 1 -| @min(rows, @as(u32, 64 * 1024) / cols);
        var selection: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
        const first_point = c.GhosttyPoint{ .tag = c.GHOSTTY_POINT_TAG_SCREEN, .value = .{ .coordinate = .{ .x = 0, .y = @intCast(first) } } };
        const last_point = c.GhosttyPoint{ .tag = c.GHOSTTY_POINT_TAG_SCREEN, .value = .{ .coordinate = .{ .x = cols - 1, .y = @intCast(last) } } };
        if (c.ghostty_terminal_grid_ref(term, first_point, &selection.start) != c.GHOSTTY_SUCCESS or
            c.ghostty_terminal_grid_ref(term, last_point, &selection.end) != c.GHOSTTY_SUCCESS) return error.CaptureFailed;
        const formatter = plainFormatter(term, &selection) catch return error.CaptureFailed;
        defer c.ghostty_formatter_free(formatter);
        var sink: CaptureSink = .{ .buffer = buf };
        if (c.ghostty_formatter_format(formatter, .{ .write = CaptureSink.write, .userdata = &sink }) != c.GHOSTTY_SUCCESS) return error.CaptureFailed;
        return .{ .text = std.mem.trimEnd(u8, sink.finish(), "\n"), .truncated = first != 0 or sink.truncated };
    }

    pub fn scrollbar(self: Handle) ?Scrollbar {
        var raw = std.mem.zeroes(c.GhosttyTerminalScrollbar);
        if (c.ghostty_terminal_get(@ptrCast(self.terminal()), c.GHOSTTY_TERMINAL_DATA_SCROLLBAR, &raw) != c.GHOSTTY_SUCCESS) return null;
        return .{ .total = raw.total, .offset = raw.offset, .visible_rows = raw.len };
    }

    pub fn compressionActivity(self: Handle) u64 {
        var token: u64 = 0;
        _ = c.ghostty_terminal_compression_activity(@ptrCast(self.terminal()), &token);
        return token;
    }

    /// Perform one bounded incremental scrollback compression step suitable
    /// for an idle event-loop tick.
    pub fn compressIncremental(self: Handle) CompressionResult {
        var out: c.GhosttyTerminalCompressionResult = c.GHOSTTY_TERMINAL_COMPRESSION_RESULT_UNSUPPORTED;
        if (c.ghostty_terminal_compress(@ptrCast(self.terminal()), c.GHOSTTY_TERMINAL_COMPRESSION_MODE_INCREMENTAL, &out) != c.GHOSTTY_SUCCESS) {
            return .unsupported;
        }
        return switch (out) {
            c.GHOSTTY_TERMINAL_COMPRESSION_RESULT_PENDING => .pending,
            c.GHOSTTY_TERMINAL_COMPRESSION_RESULT_COMPLETE => .complete,
            else => .unsupported,
        };
    }

    pub fn memoryUsage(self: Handle) ?MemoryUsage {
        var raw = std.mem.zeroes(c.GhosttyTerminalMemoryUsage);
        raw.size = @sizeOf(c.GhosttyTerminalMemoryUsage);
        if (c.ghostty_terminal_get(@ptrCast(self.terminal()), c.GHOSTTY_TERMINAL_DATA_MEMORY_USAGE, &raw) != c.GHOSTTY_SUCCESS) return null;
        return .{
            .resident_bytes = raw.primary_resident_bytes + raw.alternate_resident_bytes,
            .compressed_pages = raw.primary_compressed_pages + raw.alternate_compressed_pages,
            .compression_supported = raw.compression_supported,
        };
    }

    pub fn setAppearance(self: Handle, appearance: @import("terminal_appearance.zig").Appearance) void {
        const terminal_handle: c.GhosttyTerminal = @ptrCast(self.terminal());
        const fg: ?c.GhosttyColorRgb = if (appearance.foreground) |rgb| .{ .r = rgb.r, .g = rgb.g, .b = rgb.b } else null;
        const bg: ?c.GhosttyColorRgb = if (appearance.background) |rgb| .{ .r = rgb.r, .g = rgb.g, .b = rgb.b } else null;
        _ = c.ghostty_terminal_set(terminal_handle, c.GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, if (fg) |*rgb| rgb else null);
        _ = c.ghostty_terminal_set(terminal_handle, c.GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, if (bg) |*rgb| rgb else null);
        c.yam_pane_set_outer_scheme(self.raw, appearance.scheme != null, appearance.scheme == .dark);
    }

    pub fn colorSchemeReport(self: Handle, buffer: []u8) !?[]const u8 {
        var mode = c.GhosttyTerminalModeConfig{ .mode = c.GHOSTTY_MODE_REPORT_COLOR_SCHEME, .value = false };
        _ = c.ghostty_terminal_get(@ptrCast(self.terminal()), c.GHOSTTY_TERMINAL_DATA_MODE, &mode);
        var dark: bool = undefined;
        if (!mode.value or !c.yam_pane_color_scheme(self.raw, &dark)) return null;
        return try @import("vt_encode.zig").encodeColorScheme(dark, buffer);
    }

    pub fn bracketedPaste(self: Handle) bool {
        var mode = c.GhosttyTerminalModeConfig{ .mode = c.GHOSTTY_MODE_BRACKETED_PASTE, .value = false };
        _ = c.ghostty_terminal_get(@ptrCast(self.terminal()), c.GHOSTTY_TERMINAL_DATA_MODE, &mode);
        return mode.value;
    }

    pub fn reportsFocus(self: Handle) bool {
        var mode = c.GhosttyTerminalModeConfig{ .mode = c.GHOSTTY_MODE_FOCUS_EVENT, .value = false };
        _ = c.ghostty_terminal_get(@ptrCast(self.terminal()), c.GHOSTTY_TERMINAL_DATA_MODE, &mode);
        return mode.value;
    }

    /// Encode paste text according to this pane's active bracketed paste mode
    /// (DEC mode 2004), sanitizing unsafe control bytes and translating
    /// newlines when unbracketed. The caller queues the returned bytes through
    /// yam's nonblocking PTY writer.
    pub fn encodePaste(self: Handle, allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
        return encodePasteBytes(allocator, bytes, self.bracketedPaste());
    }

    pub fn pasteIsSafe(bytes: []const u8) bool {
        if (bytes.len == 0) return true;
        return c.ghostty_paste_is_safe(@ptrCast(bytes.ptr), bytes.len);
    }

    /// Copies a complete CRC-protected libghostty terminal snapshot. It is a
    /// checkpoint primitive, not a PTY-output log: it captures terminal state
    /// including scrollback and unfinished VT parsing.
    pub fn snapshot(self: Handle, allocator: std.mem.Allocator) ![]u8 {
        var bytes: ?[*]u8 = null;
        var length: usize = 0;
        if (c.ghostty_snapshot_encode_alloc(@ptrCast(self.terminal()), null, @ptrCast(&bytes), &length) != c.GHOSTTY_SUCCESS) {
            return error.SnapshotFailed;
        }
        defer if (bytes) |value| c.ghostty_free(null, value, length);
        if (length == 0) return allocator.alloc(u8, 0);
        return allocator.dupe(u8, bytes.?[0..length]);
    }

    pub fn write(self: Handle, bytes: []const u8) !usize {
        const result = c.yam_pane_write(self.raw, bytes.ptr, bytes.len);
        if (result < 0) return error.WriteFailed;
        return @intCast(result);
    }

    pub fn flushInput(self: Handle) !bool {
        const unread = self.input.pending();
        if (unread.len == 0) return true;
        self.input.start += try self.write(unread);
        if (self.input.pending().len != 0) return false;
        self.input.discard();
        return true;
    }

    pub fn takeReplyError(self: Handle) ?anyerror {
        const err = self.input.reply_error;
        self.input.reply_error = null;
        return err;
    }

    /// Drain a single available chunk into libghostty. `would_block` means the
    /// caller has caught up and should return to its poll loop.
    pub fn drain(self: Handle, now_ms: u64) DrainResult {
        const result = c.yam_pane_drain(self.raw, now_ms);
        if (result > 0) return .{ .bytes = @intCast(result) };
        if (result == 0) return .eof;
        if (result == -2) return .would_block;
        return .failed;
    }

    pub fn exited(self: Handle) bool {
        return self.reap() != null;
    }

    pub const Exit = union(enum) { exited: u8, signaled: u32, unavailable };

    pub fn reap(self: Handle) ?Exit {
        var result: c.YamProcessExit = undefined;
        if (!c.yam_pane_reap(self.raw, &result)) return null;
        return decodeExit(result);
    }

    pub fn observeExit(self: Handle) ?Exit {
        var result: c.YamProcessExit = undefined;
        if (!c.yam_pane_observe_exit(self.raw, &result)) return null;
        return decodeExit(result);
    }

    pub fn finishObserved(self: Handle) void {
        c.yam_pane_finish_observed(self.raw);
    }

    fn decodeExit(result: c.YamProcessExit) Exit {
        if (result.code >= 0) return .{ .exited = @intCast(result.code) };
        if (result.signal > 0) return .{ .signaled = @intCast(result.signal) };
        return .unavailable;
    }

    fn viewportGridRef(self: Handle, point: Point) !c.GhosttyGridRef {
        return self.gridRef(c.GHOSTTY_POINT_TAG_VIEWPORT, .{ .x = point.x, .y = point.y });
    }

    fn gridRef(self: Handle, tag: c.GhosttyPointTag, coord: c.GhosttyPointCoordinate) !c.GhosttyGridRef {
        var gp = std.mem.zeroes(c.GhosttyPoint);
        gp.tag = tag;
        gp.value.coordinate = coord;
        var ref = std.mem.zeroes(c.GhosttyGridRef);
        if (c.ghostty_terminal_grid_ref(@ptrCast(self.terminal()), gp, &ref) != c.GHOSTTY_SUCCESS) {
            return error.SelectionFailed;
        }
        return ref;
    }
};

pub fn encodePasteBytes(allocator: std.mem.Allocator, bytes: []const u8, bracketed: bool) ![]u8 {
    if (bytes.len == 0) return allocator.alloc(u8, 0);
    // `ghostty_paste_encode` sanitizes unsafe control bytes in place on `data`.
    const scratch = try allocator.dupe(u8, bytes);
    defer allocator.free(scratch);
    var needed: usize = 0;
    const probe = c.ghostty_paste_encode(@ptrCast(scratch.ptr), scratch.len, bracketed, null, 0, &needed);
    if (probe != c.GHOSTTY_OUT_OF_SPACE and probe != c.GHOSTTY_SUCCESS) return error.PasteEncodeFailed;
    const out = try allocator.alloc(u8, needed);
    errdefer allocator.free(out);
    var written: usize = 0;
    if (c.ghostty_paste_encode(@ptrCast(scratch.ptr), scratch.len, bracketed, out.ptr, out.len, &written) != c.GHOSTTY_SUCCESS) {
        return error.PasteEncodeFailed;
    }
    if (written == out.len) return out;
    return allocator.realloc(out, written);
}

pub fn decodePwdPath(raw: []const u8, buf: []u8) ?[:0]const u8 {
    if (raw.len == 0 or buf.len < 2) return null;
    var path = raw;
    if (std.mem.startsWith(u8, raw, "file://")) {
        const after_scheme = raw["file://".len..];
        const slash = std.mem.indexOfScalar(u8, after_scheme, '/') orelse return null;
        path = after_scheme[slash..];
    }
    if (path.len == 0 or path[0] != '/') return null;
    var out_len: usize = 0;
    var i: usize = 0;
    while (i < path.len) {
        if (out_len + 1 >= buf.len) return null;
        if (path[i] == '%' and i + 2 < path.len) {
            const hi = std.fmt.charToDigit(path[i + 1], 16) catch null;
            const lo = std.fmt.charToDigit(path[i + 2], 16) catch null;
            if (hi != null and lo != null) {
                const decoded = (hi.? << 4) | lo.?;
                if (decoded == 0) return null;
                buf[out_len] = decoded;
                out_len += 1;
                i += 3;
                continue;
            }
        }
        if (path[i] == 0) return null;
        buf[out_len] = path[i];
        out_len += 1;
        i += 1;
    }
    buf[out_len] = 0;
    return buf[0..out_len :0];
}

test "linewise selection includes both complete rows across the viewport boundary" {
    const shell = "/bin/sh";
    var handle = try Handle.spawn(shell.ptr, 80, 3);
    defer handle.deinit();
    const text = "top\r\nsecond\r\nthird\r\nfourth\r\nbottom";
    c.ghostty_terminal_vt_write(@ptrCast(handle.terminal()), text.ptr, text.len);

    var bottom = try TrackedRef.trackViewport(handle, .{ .x = 0, .y = 2 });
    defer bottom.deinit();
    _ = handle.scrollTop();
    var top = try TrackedRef.trackViewport(handle, .{ .x = 0, .y = 0 });
    defer top.deinit();
    try handle.setLineSelectionTracked(bottom, 0, 79);
    const upward = try handle.copySelection(std.testing.allocator, true);
    defer std.testing.allocator.free(upward);
    try std.testing.expectEqualStrings("top\nsecond\nthird\nfourth\nbottom\n", upward);

    handle.scrollBottom();
    try handle.setLineSelectionTracked(top, 2, 79);
    const downward = try handle.copySelection(std.testing.allocator, true);
    defer std.testing.allocator.free(downward);
    try std.testing.expectEqualStrings(upward, downward);
}

pub const DrainResult = union(enum) {
    bytes: usize,
    would_block,
    eof,
    failed,
};

fn plainFormatter(term: c.GhosttyTerminal, selection: *const c.GhosttySelection) !c.GhosttyFormatter {
    var formatter: c.GhosttyFormatter = null;
    if (c.ghostty_formatter_terminal_new(null, &formatter, term) != c.GHOSTTY_SUCCESS or formatter == null) return error.SelectionCopyFailed;
    errdefer c.ghostty_formatter_free(formatter);
    const emit: c.GhosttyFormatterFormat = c.GHOSTTY_FORMATTER_FORMAT_PLAIN;
    const enabled = true;
    if (c.ghostty_formatter_set(formatter, c.GHOSTTY_FORMATTER_OPT_EMIT, &emit) != c.GHOSTTY_SUCCESS or
        c.ghostty_formatter_set(formatter, c.GHOSTTY_FORMATTER_OPT_UNWRAP, &enabled) != c.GHOSTTY_SUCCESS or
        c.ghostty_formatter_set(formatter, c.GHOSTTY_FORMATTER_OPT_TRIM, &enabled) != c.GHOSTTY_SUCCESS or
        c.ghostty_formatter_set(formatter, c.GHOSTTY_FORMATTER_OPT_SELECTION, selection) != c.GHOSTTY_SUCCESS) return error.SelectionCopyFailed;
    return formatter;
}

const CaptureSink = struct {
    buffer: []u8,
    len: usize = 0,
    next: usize = 0,
    truncated: bool = false,

    fn write(userdata: ?*anyopaque, bytes: [*c]const u8, length: usize) callconv(.c) bool {
        const self: *CaptureSink = @ptrCast(@alignCast(userdata.?));
        const cap = self.buffer.len;
        self.truncated = self.truncated or length > cap - self.len;
        // Visit the bounded selection, retaining a rolling byte tail. Early
        // formatter termination would keep the oldest text and lose the result.
        if (length >= cap) {
            @memcpy(self.buffer, bytes[length - cap .. length]);
            self.next = 0;
            self.len = cap;
            return true;
        }
        const prefix = @min(length, cap - self.next);
        @memcpy(self.buffer[self.next..][0..prefix], bytes[0..prefix]);
        @memcpy(self.buffer[0 .. length - prefix], bytes[prefix..length]);
        self.next = (self.next + length) % cap;
        self.len = @min(cap, self.len + length);
        return true;
    }

    fn finish(self: *CaptureSink) []const u8 {
        if (self.truncated) std.mem.rotate(u8, self.buffer, self.next);
        const text = self.buffer[0..self.len];
        if (!self.truncated) return text;
        var first: usize = 0;
        while (first < text.len and text[first] & 0xc0 == 0x80) first += 1;
        return text[first..];
    }
};

test "plain pane capture is bounded and does not replace the user's selection or viewport" {
    var handle = try Handle.spawn("/bin/sh", 16, 3);
    defer handle.deinit();
    const term: c.GhosttyTerminal = @ptrCast(handle.terminal());
    const text = "early\r\nsecond\r\nthird\r\na界z";
    c.ghostty_terminal_vt_write(term, text.ptr, text.len);
    _ = handle.scrollTop();
    try std.testing.expect(try handle.selectLine(.{ .x = 0, .y = 0 }));
    const original = try handle.copySelection(std.testing.allocator, false);
    defer std.testing.allocator.free(original);
    const offset = handle.scrollbar().?.offset;
    var buffer: [16]u8 = undefined;
    const tail = try handle.captureTail(2, &buffer);
    try std.testing.expectEqualStrings("third\na界z", tail.text);
    try std.testing.expect(tail.truncated);
    const limited = try handle.captureTail(1, buffer[0..3]);
    try std.testing.expectEqualStrings("z", limited.text);
    try std.testing.expect(limited.truncated);
    const retained = try handle.copySelection(std.testing.allocator, false);
    defer std.testing.allocator.free(retained);
    try std.testing.expectEqualStrings(original, retained);
    try std.testing.expectEqual(offset, handle.scrollbar().?.offset);
}

test "pane child receives its yam session ID and live reference" {
    const shell = "/bin/sh";
    const session_id = "test-session-id";
    var handle = try Handle.spawnInSession(shell, null, null, 80, 24, session_id);
    defer handle.deinit();
    const command = "printf '<%s>\\n' \"$YAM_SESSION\" \"$YAM_PANE\"\n";
    try std.testing.expectEqual(command.len, try handle.write(command));

    for (0..100) |_| {
        _ = handle.drain(0);
        _ = c.usleep(1_000);
    }

    var pane_frame = try frame.Frame.init(std.testing.allocator, 80, 24);
    defer pane_frame.deinit();
    _ = try handle.captureFrame(&pane_frame, null, 0);

    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    for (pane_frame.cells, 0..) |cell, index| try text.appendSlice(std.testing.allocator, pane_frame.grapheme(cell, index / pane_frame.width));
    try std.testing.expect(std.mem.indexOf(u8, text.items, "<" ++ session_id ++ ">") != null);
    var expected: [LiveRef.Uuid.length + 2]u8 = undefined;
    const tag = try std.fmt.bufPrint(&expected, "<{s}>", .{&handle.live_ref.bytes});
    try std.testing.expect(std.mem.indexOf(u8, text.items, tag) != null);
}

test "direct pane commands wait for release and report the actual exit" {
    const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", "test \"$#\" = 2 && test -z \"$1\" && test \"$2\" = 'a b;*' && exit 7; exit 9", "fixture", "", "a b;*" };
    var canceled = try Handle.spawnWith(.{ .argv = &argv }, null, 80, 24, null);
    defer canceled.deinit();
    canceled.cancelStart();
    var started = try Handle.spawnWith(.{ .argv = &argv }, null, 80, 24, null);
    defer started.deinit();
    try std.testing.expectEqual(null, started.reap());
    try started.start();
    const cases = [_]struct { handle: Handle, code: u8 }{
        .{ .handle = canceled, .code = 126 },
        .{ .handle = started, .code = 7 },
    };
    for (cases) |case| {
        const result = for (0..200) |_| {
            if (case.handle.reap()) |exit| break exit;
            _ = c.usleep(5_000);
        } else return error.TestChildDidNotExit;
        try std.testing.expectEqual(Handle.Exit{ .exited = case.code }, result);
        try std.testing.expectEqual(null, case.handle.reap());
    }
}

test "pane runs a configured shell command" {
    const shell = "/bin/sh";
    const command: [:0]const u8 = "printf '<yam-command>\\033]9;4;4;42\\007'";
    var handle = try Handle.spawnInSession(shell, command.ptr, null, 80, 24, null);
    defer handle.deinit();
    var pane_frame = try frame.Frame.init(std.testing.allocator, 80, 24);
    defer pane_frame.deinit();
    for (0..100) |_| {
        _ = handle.drain(1234);
        _ = c.usleep(1_000);
    }
    const progress = handle.progressReport().?;
    try std.testing.expectEqual(@as(u64, 1234), progress.reported_at_ms);
    try std.testing.expectEqual(ProgressReport.State.pause, progress.state);
    try std.testing.expectEqual(@as(?u8, 42), progress.progress);
    _ = try handle.captureFrame(&pane_frame, null, 0);
    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    for (pane_frame.cells, 0..) |cell, index| try text.appendSlice(std.testing.allocator, pane_frame.grapheme(cell, index / pane_frame.width));
    try std.testing.expect(std.mem.indexOf(u8, text.items, "<yam-command>") != null);
}

test "pane exit is reported once" {
    const shell = "/bin/sh";
    const command: [:0]const u8 = "exit 0";
    var handle = try Handle.spawnInSession(shell, command.ptr, null, 80, 24, null);
    defer handle.deinit();

    var observed = false;
    for (0..1_000) |_| {
        if (handle.exited()) {
            observed = true;
            break;
        }
        _ = c.usleep(1_000);
    }
    try std.testing.expect(observed);
    try std.testing.expect(!handle.exited());
}

test "pane snapshot is a complete Ghostty snapshot stream" {
    const shell = "/bin/sh";
    var handle = try Handle.spawn(shell, 80, 24);
    defer handle.deinit();
    const bytes = try handle.snapshot(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(bytes.len >= 10);
    try std.testing.expectEqualStrings("GHOSTSNP", bytes[0..8]);
}

test "pane configures bounded scrollback, continuation tracking, and retains render cache across resize" {
    var handle = try Handle.spawn("/bin/sh", 40, 12);
    defer handle.deinit();

    var max_bytes: usize = 0;
    var continuation_bytes: usize = 0;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_get(@ptrCast(handle.terminal()), c.GHOSTTY_TERMINAL_DATA_SCROLLBACK_MAX_BYTES, &max_bytes));
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_get(@ptrCast(handle.terminal()), c.GHOSTTY_TERMINAL_DATA_CONTINUATION_MAX_BYTES, &continuation_bytes));
    try std.testing.expect(max_bytes > 0 and max_bytes <= 16 * 1024 * 1024);
    try std.testing.expect(continuation_bytes > 0);

    const state_before = handle.render_cache.state;
    try handle.resize(60, 16);
    try std.testing.expectEqual(state_before, handle.render_cache.state);
}

test "paste encoder honors bracketed mode and strips unsafe control bytes" {
    const bracketed = try encodePasteBytes(std.testing.allocator, "hello\x1b[201~world", true);
    defer std.testing.allocator.free(bracketed);
    try std.testing.expect(std.mem.startsWith(u8, bracketed, "\x1b[200~"));
    try std.testing.expect(std.mem.endsWith(u8, bracketed, "\x1b[201~"));
    try std.testing.expect(std.mem.indexOf(u8, bracketed[6 .. bracketed.len - 6], "\x1b[201~") == null);

    const unbracketed = try encodePasteBytes(std.testing.allocator, "a\nb", false);
    defer std.testing.allocator.free(unbracketed);
    try std.testing.expectEqualStrings("a\rb", unbracketed);

    try std.testing.expect(Handle.pasteIsSafe("hello world"));
    try std.testing.expect(!Handle.pasteIsSafe("rm -rf /\n"));
}

test "pane tracks synchronized output render hold state" {
    var handle = try Handle.spawn("/bin/sh", 40, 12);
    defer handle.deinit();
    try std.testing.expect(!handle.renderHeld());
    const start = "\x1b[?2026h";
    c.ghostty_terminal_vt_write(@ptrCast(handle.terminal()), start.ptr, start.len);
    try std.testing.expect(handle.renderHeld());
    const stop = "\x1b[?2026l";
    c.ghostty_terminal_vt_write(@ptrCast(handle.terminal()), stop.ptr, stop.len);
    try std.testing.expect(!handle.renderHeld());
}

test "tracked ref survives scrollback movement and selection helpers format cleanly" {
    var handle = try Handle.spawn("/bin/sh", 40, 4);
    defer handle.deinit();
    const text = "alpha beta gamma\r\nsecond line\r\nthird\r\nfourth\r\nfifth";
    c.ghostty_terminal_vt_write(@ptrCast(handle.terminal()), text.ptr, text.len);

    _ = handle.scrollTop();
    var anchor = try TrackedRef.trackViewport(handle, .{ .x = 0, .y = 0 });
    defer anchor.deinit();
    try std.testing.expect(anchor.hasValue());
    try std.testing.expectEqual(Point{ .x = 0, .y = 0 }, anchor.viewportPoint().?);

    // Selecting a word extracts exact plain text.
    try std.testing.expect(try handle.selectWord(.{ .x = 7, .y = 0 }));
    const word = try handle.copySelection(std.testing.allocator, false);
    defer std.testing.allocator.free(word);
    try std.testing.expectEqualStrings("beta", word);

    // Tracked anchor still builds a valid multi-row selection after scrolling down.
    handle.scrollBottom();
    try std.testing.expect(anchor.hasValue());
    try handle.setSelectionTracked(anchor, .{ .x = 4, .y = 3 }, false);
    const span = try handle.copySelection(std.testing.allocator, false);
    defer std.testing.allocator.free(span);
    try std.testing.expect(std.mem.startsWith(u8, span, "alpha beta gamma"));
    try std.testing.expect(std.mem.endsWith(u8, span, "fifth"));
}

test "incremental search finds scrollback matches and prompt navigation jumps OSC 133 marks" {
    var handle = try Handle.spawn("/bin/sh", 40, 3);
    defer handle.deinit();
    const vt =
        "\x1b]133;A\x07$ first\r\n" ++
        "\x1b]133;C\x07needle-one\r\n" ++
        "\x1b]133;D;0\x07" ++
        "\x1b]133;A\x07$ second\r\n" ++
        "\x1b]133;C\x07other\r\n" ++
        "needle-two\r\n" ++
        "\x1b]133;D;0\x07" ++
        "\x1b]133;A\x07$ third";
    c.ghostty_terminal_vt_write(@ptrCast(handle.terminal()), vt.ptr, vt.len);

    var search = try Search.init(handle);
    defer search.deinit();
    try search.setNeedle("NEEDLE");
    try search.run();
    try std.testing.expectEqual(@as(usize, 2), search.summary().total_matches);
    try std.testing.expect(try search.selectNext());
    try std.testing.expect(search.selectedMatch() != null);

    // OSC 133 prompt navigation scrolls backward to an earlier prompt.
    handle.scrollBottom();
    const bottom = handle.scrollbar().?.offset;
    const prev_offset = handle.scrollPrompt(-1);
    try std.testing.expect(prev_offset < bottom);

    // Memory usage reports resident bytes and incremental compression runs cleanly.
    const mem = handle.memoryUsage().?;
    try std.testing.expect(mem.resident_bytes > 0);
    _ = handle.compressionActivity();
    _ = handle.compressIncremental();
}

test "decodePwdPath handles file URIs with percent encoding and bare paths" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("/Users/colton/my project", decodePwdPath("file://localhost/Users/colton/my%20project", &buf).?);
    try std.testing.expectEqualStrings("/tmp/work", decodePwdPath("/tmp/work", &buf).?);
    try std.testing.expect(decodePwdPath("relative/path", &buf) == null);
    try std.testing.expect(decodePwdPath("", &buf) == null);
}

test "pane status keeps the root report and clears transient activity at the primary prompt" {
    var handle = try Handle.spawn("/bin/sh", 80, 24);
    defer handle.deinit();
    const terminal: c.GhosttyTerminal = @ptrCast(handle.terminal());
    const effects = struct {
        fn write(term: c.GhosttyTerminal, seq: []const u8) void {
            c.ghostty_terminal_vt_write(term, seq.ptr, seq.len);
        }
    };
    effects.write(terminal, "\x1b]7501;state=blocked:kind=permission:app=pi\x07" ++
        "\x1b]7501;state=working:id=worker\x07\x1b]7501;state=clear:id=worker\x07" ++
        "\x1b]133;A;k=r\x07");
    try std.testing.expectEqual(ProgramStatus.State.blocked, handle.programStatus().state);
    effects.write(terminal, "\x1b]133;A\x07");
    try std.testing.expect(!handle.programStatus().active);

    for ([_]struct { wire: []const u8, state: ProgramStatus.State }{
        .{ .wire = "done", .state = .done }, .{ .wire = "error", .state = .err },
    }) |entry| {
        effects.write(terminal, "\x1b]7501;state=");
        effects.write(terminal, entry.wire);
        effects.write(terminal, "\x07\x1b]133;A\x07");
        try std.testing.expect(handle.programStatus().active);
        try std.testing.expectEqual(entry.state, handle.programStatus().state);
        effects.write(terminal, "\x1b]7501;state=clear\x07");
        try std.testing.expect(!handle.programStatus().active);
    }
    effects.write(terminal, "\x1b]7501;state=working\x07\x1bc");
    try std.testing.expect(!handle.programStatus().active);
}

test "pane pairs live OSC 133 command marks without retaining shell text" {
    const Step = struct {
        fn write(handle: Handle, bytes: []const u8, now_ms: u64) void {
            c.yam_pane_write_output(handle.raw, bytes.ptr, bytes.len, now_ms);
        }
    };
    var left = try Handle.spawn("/bin/sh", 80, 24);
    defer left.deinit();
    var right = try Handle.spawn("/bin/sh", 80, 24);
    defer right.deinit();
    const start = "\x1b]133;C\x07";
    const end = "\x1b]133;D;7\x1b\\";
    const prompt = "\x1b]133;A\x07";

    Step.write(left, "\x1b]133;", 0);
    Step.write(left, "C;cmdline_url=secret%1B%07\x07", 10);
    Step.write(right, end, 25);
    try std.testing.expect(right.takeCommandCompletion() == null);
    Step.write(right, start, 30);
    Step.write(left, "\x1b]133;A;k=r\x07", 40);
    Step.write(left, end ++ prompt ++ start ++ "\x1b]133;D;0\x07", 60);
    try std.testing.expectEqual(CommandCompletion{ .duration_ms = 50, .exit_code = 7 }, left.takeCommandCompletion().?);
    Step.write(left, end, 61);
    try std.testing.expect(left.takeCommandCompletion() == null);
    try std.testing.expect(left.takeNotification() == null);
    Step.write(right, "\x1b]133;D\x07", 80);
    try std.testing.expectEqual(CommandCompletion{ .duration_ms = 50, .exit_code = null }, right.takeCommandCompletion().?);

    Step.write(left, start ++ prompt, 90);
    Step.write(left, end, 100);
    try std.testing.expect(left.takeCommandCompletion() == null);
    Step.write(left, start ++ "\x1bc", 110);
    Step.write(left, end, 120);
    try std.testing.expect(left.takeCommandCompletion() == null);
    Step.write(left, start, 130);
    Step.write(left, end ++ "\x1bc", 140);
    try std.testing.expect(left.takeCommandCompletion() == null);

    c.ghostty_terminal_vt_write(@ptrCast(left.terminal()), start.ptr, start.len);
    Step.write(left, end, 160);
    try std.testing.expect(left.takeCommandCompletion() == null);
    Step.write(left, start, 170);
    c.ghostty_terminal_vt_write(@ptrCast(left.terminal()), end.ptr, end.len);
    try std.testing.expect(left.takeCommandCompletion() == null);
    Step.write(left, end, 180);
    try std.testing.expectEqual(CommandCompletion{ .duration_ms = 10, .exit_code = 7 }, left.takeCommandCompletion().?);
}

test "pane captures title, pwd, bell, notification, program status, progress, and OSC 52 clipboard" {
    var handle = try Handle.spawn("/bin/sh", 80, 24);
    defer handle.deinit();

    const seqs =
        "\x1b]2;editor-pane\x1b\\" ++
        "\x1b]7;file://host/tmp/yam%20cwd\x1b\\" ++
        "\x07" ++
        "\x1b]777;notify;Build;Finished cleanly\x1b\\" ++
        "\x1b]9;4;1;75\x1b\\" ++
        "\x1b]7501;state=blocked:kind=permission:app=pi:msg=QXBwbHk/\x1b\\" ++
        "\x1b]52;c;aGVsbG8=\x1b\\";
    c.ghostty_terminal_vt_write(@ptrCast(handle.terminal()), seqs.ptr, seqs.len);

    var title_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("editor-pane", handle.title(&title_buf));

    var pwd_buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("/tmp/yam cwd", handle.pwd(&pwd_buf).?);

    try std.testing.expect(handle.takeBell());
    try std.testing.expect(!handle.takeBell());

    const note = handle.takeNotification().?;
    try std.testing.expectEqualStrings("Build", note.titleSlice());
    try std.testing.expectEqualStrings("Finished cleanly", note.bodySlice());
    try std.testing.expect(handle.takeNotification() == null);

    const progress = handle.progressReport().?;
    try std.testing.expectEqual(ProgressReport.State.set, progress.state);
    try std.testing.expectEqual(@as(?u8, 75), progress.progress);

    const status = handle.programStatus();
    try std.testing.expect(status.active);
    try std.testing.expectEqual(ProgramStatus.State.blocked, status.state);
    try std.testing.expectEqual(ProgramStatus.Kind.permission, status.kind);
    try std.testing.expectEqualStrings("pi", status.appSlice());
    try std.testing.expectEqualStrings("Apply?", status.messageSlice());

    var clip_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("hello", handle.takeClipboard(&clip_buf).?);
    try std.testing.expect(handle.takeClipboard(&clip_buf) == null);
}
