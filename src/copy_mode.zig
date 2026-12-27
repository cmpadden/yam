const std = @import("std");
const config = @import("config.zig");
const pane = @import("pane.zig");

const Bindings = [config.Action.count]config.Binding;
const Selection = enum { character, line, block };

/// Cursor, selection and search belong to one live terminal incarnation.
pub const State = struct {
    owner: pane.LiveRef,
    cursor: pane.Point,
    scroll_offset: u64,
    anchor: ?pane.TrackedRef = null,
    selection: Selection = .character,
    g_pending: bool = false,
    search: ?pane.Search = null,
    search_editing: bool = false,
    search_query: [128]u8 = @splat(0),
    search_len: usize = 0,

    pub fn enter(handle: pane.Handle, width: u16, height: u16) State {
        const cursor: pane.Point = if (handle.cursor()) |cursor| .{
            .x = @intCast(@min(cursor.x, width -| 1)),
            .y = @intCast(@min(cursor.y, height -| 1)),
        } else .{ .x = 0, .y = height -| 1 };
        handle.clearSelection();
        return .{
            .owner = handle.live_ref,
            .cursor = cursor,
            .scroll_offset = if (handle.scrollbar()) |scrollbar| scrollbar.offset else 0,
        };
    }

    pub fn clampCursor(self: *State, width: u16, height: u16) void {
        self.cursor.x = @min(self.cursor.x, width -| 1);
        self.cursor.y = @min(self.cursor.y, height -| 1);
    }

    pub fn query(self: *const State) ?[]const u8 {
        return if (self.search_editing or self.search_len != 0) self.search_query[0..self.search_len] else null;
    }

    pub fn deinit(self: *State) void {
        self.clearAnchor();
        self.clearSearch();
        self.* = undefined;
    }

    /// Reset the viewport only if the owner still resolves to a live handle.
    pub fn exit(self: *State, handle: ?pane.Handle) void {
        if (handle) |live| std.debug.assert(std.meta.eql(self.owner, live.live_ref));
        self.deinit();
        if (handle) |live| {
            live.clearSelection();
            live.scrollBottom();
        }
    }

    fn clearAnchor(self: *State) void {
        if (self.anchor) |*anchor| anchor.deinit();
        self.anchor = null;
        self.selection = .character;
    }

    fn clearSearch(self: *State) void {
        if (self.search) |*search| search.deinit();
        self.search = null;
        self.search_editing = false;
        self.search_len = 0;
    }
};

pub const Effect = union(enum) {
    stay,
    exit,
    /// The caller owns these bytes and commits the yank before exiting.
    yank: []u8,
};

fn matches(bindings: *const Bindings, action: config.Action, byte: u8) bool {
    return bindings[@backingInt(action)].matches(byte);
}

pub fn handleByte(state: *State, handle: pane.Handle, width: u16, height: u16, bindings: *const Bindings, byte: u8, allocator: std.mem.Allocator) !Effect {
    std.debug.assert(std.meta.eql(state.owner, handle.live_ref));

    if (state.search_editing) {
        if (byte == 0x1b or byte == '\r' or byte == '\n') {
            state.search_editing = false;
        } else if (byte == 0x7f or byte == 0x08) {
            if (state.search_len != 0) state.search_len -= 1;
            try updateCopySearch(state, handle);
        } else if (std.ascii.isPrint(byte) and state.search_len < state.search_query.len) {
            state.search_query[state.search_len] = byte;
            state.search_len += 1;
            try updateCopySearch(state, handle);
        }
        return .stay;
    }

    if (state.g_pending) {
        state.g_pending = false;
        if (matches(bindings, .scroll_word_end, byte)) {
            copyWordBackward(handle, state, width, height, true);
        } else {
            state.scroll_offset = handle.scrollTop();
            state.cursor.y = 0;
        }
    } else if (byte == '/') {
        state.clearAnchor();
        if (state.search == null) state.search = try pane.Search.init(handle);
        state.search_len = 0;
        state.search_editing = true;
        try updateCopySearch(state, handle);
    } else if (byte == 'n' or byte == 'N') {
        if (state.search) |*search| {
            const moved = if (byte == 'n') try search.selectNext() else try search.selectPrev();
            if (moved) {
                if (handle.scrollbar()) |sb| state.scroll_offset = sb.offset;
                if (search.selectedMatch()) |match| try handle.installSelection(match);
            }
        }
    } else if (byte == '[') {
        state.scroll_offset = handle.scrollPrompt(-1);
    } else if (byte == ']') {
        state.scroll_offset = handle.scrollPrompt(1);
    } else if (matches(bindings, .scroll_select, byte)) {
        if (state.anchor != null) {
            state.clearAnchor();
            handle.clearSelection();
        } else {
            handle.clearSelection();
            state.anchor = try pane.TrackedRef.trackViewport(handle, .{ .x = state.cursor.x, .y = state.cursor.y });
            state.selection = .character;
        }
    } else if (matches(bindings, .scroll_select_line, byte)) {
        if (state.anchor != null and state.selection == .line) {
            state.clearAnchor();
            handle.clearSelection();
        } else {
            handle.clearSelection();
            state.clearAnchor();
            state.anchor = try pane.TrackedRef.trackViewport(handle, .{ .x = 0, .y = state.cursor.y });
            // Keep the logical cursor aligned with the linewise endpoint.
            state.cursor.x = width -| 1;
            state.selection = .line;
        }
    } else if (matches(bindings, .scroll_select_rectangle, byte)) {
        if (state.anchor == null) state.anchor = try pane.TrackedRef.trackViewport(handle, .{ .x = state.cursor.x, .y = state.cursor.y });
        state.selection = .block;
    } else if (matches(bindings, .scroll_select_swap, byte)) {
        if (state.anchor) |anchor| {
            if (anchor.viewportPoint()) |old_anchor| {
                if (old_anchor.x < width and old_anchor.y < height) {
                    try anchor.setViewport(handle, .{ .x = state.cursor.x, .y = state.cursor.y });
                    state.cursor.x = old_anchor.x;
                    state.cursor.y = old_anchor.y;
                }
            }
        }
    } else if (matches(bindings, .scroll_yank, byte)) {
        if (handle.hasSelection()) {
            return .{ .yank = try handle.copySelection(allocator, state.selection == .line) };
        }
    } else if (matches(bindings, .scroll_clear_selection, byte)) {
        state.g_pending = false;
        state.clearAnchor();
        state.clearSearch();
        handle.clearSelection();
    } else if (matches(bindings, .scroll_half_up, byte) or matches(bindings, .scroll_page_up, byte)) {
        const amount: u16 = if (matches(bindings, .scroll_page_up, byte)) height else @intCast(@max(1, height / 2));
        copyScrollViewport(handle, state, -@as(i64, amount));
    } else if (matches(bindings, .scroll_half_down, byte) or matches(bindings, .scroll_page_down, byte)) {
        const amount: u16 = if (matches(bindings, .scroll_page_down, byte)) height else @intCast(@max(1, height / 2));
        copyScrollViewport(handle, state, amount);
    } else if (matches(bindings, .scroll_up, byte)) {
        copyMoveVertical(handle, state, height, -1);
    } else if (matches(bindings, .scroll_down, byte)) {
        copyMoveVertical(handle, state, height, 1);
    } else if (matches(bindings, .scroll_left, byte) and state.cursor.x > 0) {
        state.cursor.x -= 1;
    } else if (matches(bindings, .scroll_right, byte) and state.cursor.x + 1 < width) {
        state.cursor.x += 1;
    } else if (matches(bindings, .scroll_line_start, byte)) {
        state.cursor.x = 0;
    } else if (matches(bindings, .scroll_line_end, byte) and width != 0) {
        state.cursor.x = @intCast(width - 1);
    } else if (matches(bindings, .scroll_word_forward, byte)) {
        copyWordForward(handle, state, width, height);
    } else if (matches(bindings, .scroll_word_forward_full, byte)) {
        copyWordForwardFull(handle, state, width, height);
    } else if (matches(bindings, .scroll_word_backward, byte)) {
        copyWordBackward(handle, state, width, height, false);
    } else if (matches(bindings, .scroll_word_backward_full, byte)) {
        copyWordBackwardFull(handle, state, width, height);
    } else if (matches(bindings, .scroll_word_end, byte)) {
        copyWordEnd(handle, state, width, height);
    } else if (matches(bindings, .scroll_word_end_full, byte)) {
        copyWordEndFull(handle, state, width, height);
    } else if (matches(bindings, .scroll_history_top, byte)) {
        state.g_pending = true;
    } else if (matches(bindings, .scroll_history_bottom, byte)) {
        handle.scrollBottom();
        state.scroll_offset = 0;
        state.cursor.y = @intCast(height -| 1);
    } else if (matches(bindings, .scroll_cancel, byte)) {
        return .exit;
    }
    if (state.anchor) |anchor| {
        if (anchor.hasValue()) {
            switch (state.selection) {
                .line => try handle.setLineSelectionTracked(anchor, state.cursor.y, width -| 1),
                .character, .block => try handle.setSelectionTracked(anchor, .{
                    .x = state.cursor.x,
                    .y = state.cursor.y,
                }, state.selection == .block),
            }
        } else {
            state.clearAnchor();
            handle.clearSelection();
        }
    }
    return .stay;
}

fn updateCopySearch(state: *State, handle: pane.Handle) !void {
    const search = if (state.search) |*search| search else return;
    const query = state.search_query[0..state.search_len];
    try search.setNeedle(query);
    if (query.len == 0) {
        handle.clearSelection();
        return;
    }
    try search.run();
    if (try search.selectNext()) {
        if (handle.scrollbar()) |sb| state.scroll_offset = sb.offset;
        if (search.selectedMatch()) |match| try handle.installSelection(match);
    } else {
        handle.clearSelection();
    }
}

/// Page bindings scroll the viewport even when the logical cursor is not
/// at an edge. Cursor motions (`j`/`k`) use `copyMoveVertical` instead.
fn copyScrollViewport(handle: pane.Handle, state: *State, rows: i64) void {
    if (rows != 0) state.scroll_offset = handle.scroll(@intCast(rows));
}

fn copyMoveVertical(handle: pane.Handle, state: *State, height: u16, rows: i64) void {
    if (height == 0 or rows == 0) return;
    if (rows < 0) {
        const amount: u16 = @intCast(@min(-rows, @as(i64, std.math.maxInt(u16))));
        if (amount > state.cursor.y) {
            state.scroll_offset = handle.scroll(-@as(isize, amount - state.cursor.y));
            state.cursor.y = 0;
        } else state.cursor.y -= amount;
    } else {
        const amount: u16 = @intCast(@min(rows, @as(i64, std.math.maxInt(u16))));
        const bottom = height - 1;
        if (amount > bottom - state.cursor.y) {
            state.scroll_offset = handle.scroll(@intCast(amount - (bottom - state.cursor.y)));
            state.cursor.y = bottom;
        } else state.cursor.y += amount;
    }
}

fn copyStep(handle: pane.Handle, state: *State, width: u16, height: u16, forward: bool) bool {
    if (width == 0 or height == 0) return false;
    if (forward) {
        if (state.cursor.x + 1 < width) state.cursor.x += 1 else {
            // A hard line break is whitespace to a Vim word motion, just
            // like a soft wrap. Cross it rather than trapping `w` and `e`
            // at the right edge of ordinary command output.
            const offset = state.scroll_offset;
            copyMoveVertical(handle, state, height, 1);
            if (state.scroll_offset == offset and state.cursor.y == height - 1) return false;
            state.cursor.x = 0;
        }
    } else if (state.cursor.x > 0) state.cursor.x -= 1 else {
        const offset = state.scroll_offset;
        copyMoveVertical(handle, state, height, -1);
        if (state.scroll_offset == offset and state.cursor.y == 0) return false;
        state.cursor.x = width - 1;
    }
    return true;
}

fn copyWordClass(handle: pane.Handle, state: *const State, full: bool) u2 {
    const codepoint = handle.codepoint(state.cursor.x, state.cursor.y) orelse return 0;
    if (codepoint == ' ' or codepoint == 0) return 0;
    if (full) return 1;
    if (codepoint <= 0x7f and (std.ascii.isAlphanumeric(@intCast(codepoint)) or codepoint == '_')) return 2;
    return 1;
}

fn copyWordForward(handle: pane.Handle, state: *State, width: u16, height: u16) void {
    copyWordForwardClass(handle, state, width, height, false);
}

fn copyWordForwardFull(handle: pane.Handle, state: *State, width: u16, height: u16) void {
    copyWordForwardClass(handle, state, width, height, true);
}

fn copyWordForwardClass(handle: pane.Handle, state: *State, width: u16, height: u16, full: bool) void {
    var class = copyWordClass(handle, state, full);
    while (copyStep(handle, state, width, height, true)) {
        const next = copyWordClass(handle, state, full);
        if (class == 0 and next != 0) break;
        if (class != 0 and next != class) {
            if (next != 0) break;
            class = next;
        } else class = next;
    }
}

fn copyWordEnd(handle: pane.Handle, state: *State, width: u16, height: u16) void {
    copyWordEndClass(handle, state, width, height, false);
}

fn copyWordEndFull(handle: pane.Handle, state: *State, width: u16, height: u16) void {
    copyWordEndClass(handle, state, width, height, true);
}

fn copyWordEndClass(handle: pane.Handle, state: *State, width: u16, height: u16, full: bool) void {
    var class = copyWordClass(handle, state, full);
    // At a word end, advance past the boundary before finding the next
    // end. Otherwise repeated `e` would keep restoring this same cell.
    if (class != 0 and copyStep(handle, state, width, height, true)) {
        class = copyWordClass(handle, state, full);
    }
    if (class == 0) while (copyStep(handle, state, width, height, true)) {
        class = copyWordClass(handle, state, full);
        if (class != 0) break;
    };
    while (copyStep(handle, state, width, height, true)) {
        const next = copyWordClass(handle, state, full);
        if (next != class) {
            _ = copyStep(handle, state, width, height, false);
            break;
        }
    }
}

fn copyWordBackward(handle: pane.Handle, state: *State, width: u16, height: u16, end: bool) void {
    copyWordBackwardClass(handle, state, width, height, end, false);
}

fn copyWordBackwardFull(handle: pane.Handle, state: *State, width: u16, height: u16) void {
    copyWordBackwardClass(handle, state, width, height, false, true);
}

fn copyWordBackwardClass(handle: pane.Handle, state: *State, width: u16, height: u16, end: bool, full: bool) void {
    var class = copyWordClass(handle, state, full);
    while (copyStep(handle, state, width, height, false)) {
        const previous = copyWordClass(handle, state, full);
        if (previous != 0 and (class == 0 or previous != class)) {
            if (end) {
                _ = copyStep(handle, state, width, height, true);
            }
            break;
        }
        class = previous;
    }
}

const test_config: config.Config = .{};

fn writeTestTerminal(handle: pane.Handle, text: []const u8) void {
    const c = @import("c");
    c.ghostty_terminal_vt_write(@ptrCast(handle.terminal()), text.ptr, text.len);
}

fn testPane(text: []const u8) !pane.Handle {
    const handle = try pane.Handle.spawnInSession("/bin/sh", ":", null, 80, 24, null);
    writeTestTerminal(handle, text);
    return handle;
}

fn testKey(state: *State, handle: pane.Handle, byte: u8) !Effect {
    return handleByte(state, handle, 80, 24, &test_config.bindings, byte, std.testing.allocator);
}

fn testMove(state: *State, handle: pane.Handle, action: config.Action) !void {
    try std.testing.expect(try testKey(state, handle, test_config.binding(action).keys[0]) == .stay);
}

test "visual word motions advance through successive words" {
    var handle = try testPane("one two three");
    defer handle.deinit();

    var state = State.enter(handle, 80, 24);
    defer state.deinit();
    state.cursor = .{ .x = 0, .y = 0 };
    try testMove(&state, handle, .scroll_select);
    try testMove(&state, handle, .scroll_word_end);
    try std.testing.expect(handle.hasSelection());
    try std.testing.expectEqual(@as(u16, 2), state.cursor.x);
    try testMove(&state, handle, .scroll_word_end);
    try std.testing.expect(handle.hasSelection());
    try std.testing.expectEqual(@as(u16, 6), state.cursor.x);
    try testMove(&state, handle, .scroll_word_end);
    try std.testing.expect(handle.hasSelection());
    try std.testing.expectEqual(@as(u16, 12), state.cursor.x);

    state.cursor.x = 0;
    handle.clearSelection();
    try testMove(&state, handle, .scroll_word_forward);
    try std.testing.expect(handle.hasSelection());
    try std.testing.expectEqual(@as(u16, 4), state.cursor.x);
    try testMove(&state, handle, .scroll_word_forward);
    try std.testing.expect(handle.hasSelection());
    try std.testing.expectEqual(@as(u16, 8), state.cursor.x);
}

test "full word end includes punctuation" {
    var handle = try testPane("one.two three");
    defer handle.deinit();

    var state = State.enter(handle, 80, 24);
    defer state.deinit();
    state.cursor = .{ .x = 0, .y = 0 };
    try testMove(&state, handle, .scroll_word_end);
    try std.testing.expectEqual(@as(u16, 2), state.cursor.x);

    state.cursor.x = 0;
    try testMove(&state, handle, .scroll_word_forward);
    try std.testing.expectEqual(@as(u16, 3), state.cursor.x);

    state.cursor.x = 0;
    try testMove(&state, handle, .scroll_word_forward_full);
    try std.testing.expectEqual(@as(u16, 8), state.cursor.x);

    state.cursor.x = 0;
    try testMove(&state, handle, .scroll_word_end_full);
    try std.testing.expectEqual(@as(u16, 6), state.cursor.x);

    state.cursor.x = 6;
    try testMove(&state, handle, .scroll_word_backward_full);
    try std.testing.expectEqual(@as(u16, 0), state.cursor.x);
}

test "copy half-page scroll changes the viewport regardless of cursor position" {
    var handle = try testPane("");
    defer handle.deinit();
    for (0..50) |_| writeTestTerminal(handle, "line\r\n");

    handle.scrollBottom();
    const before = handle.scrollbar().?.offset;
    var state = State.enter(handle, 80, 24);
    defer state.deinit();
    state.cursor.y = 12;
    try testMove(&state, handle, .scroll_half_up);
    try std.testing.expectEqual(@as(u16, 12), state.cursor.y);
    try std.testing.expect(state.scroll_offset < before);
}

test "word motions cross hard terminal line breaks" {
    var handle = try testPane("one\r\ntwo");
    defer handle.deinit();

    var state = State.enter(handle, 80, 24);
    defer state.deinit();
    state.cursor = .{ .x = 0, .y = 0 };
    try testMove(&state, handle, .scroll_word_end);
    try std.testing.expectEqual(@as(u16, 2), state.cursor.x);
    try testMove(&state, handle, .scroll_word_forward);
    try std.testing.expectEqual(@as(u16, 0), state.cursor.x);
    try std.testing.expectEqual(@as(u16, 1), state.cursor.y);
}

test "copy mode returns yank and exit effects without discarding selection" {
    var handle = try testPane("first line");
    defer handle.deinit();
    var state = State.enter(handle, 80, 24);
    state.cursor.y = 0;
    {
        errdefer state.deinit();
        try testMove(&state, handle, .scroll_yank);
        try testMove(&state, handle, .scroll_select_line);
        const result = try testKey(&state, handle, test_config.binding(.scroll_yank).keys[0]);
        try std.testing.expect(result == .yank);
        defer std.testing.allocator.free(result.yank);
        try std.testing.expectEqualStrings("first line\n", result.yank);
        try std.testing.expect(handle.hasSelection());
        try std.testing.expect(try testKey(&state, handle, test_config.binding(.scroll_cancel).keys[0]) == .exit);
        state.exit(handle);
    }
    try std.testing.expect(!handle.hasSelection());
}
