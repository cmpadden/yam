const std = @import("std");
const ansi = @import("ansi.zig");
const checkpoint = @import("checkpoint.zig");
const compositor = @import("compositor.zig");
const frame = @import("frame.zig");
const journal_codec = @import("journal_codec.zig");
const layout = @import("layout.zig");
const mux_replay = @import("mux_replay.zig");
const output_queue = @import("output_queue.zig");
const protocol = @import("protocol.zig");
const session_mod = @import("session.zig");
const snapshot = @import("snapshot.zig");
const window_mod = @import("window.zig");

const c = @import("c");

/// Closed-loop outer reference terminal backed by `libghostty-vt`. Feeding
/// yam's emitted ANSI transactions into this emulator and comparing its
/// captured `frame.Frame` + cursor against yam's desired state verifies the
/// entire presentation pipeline end-to-end without brittle escape-string tests.
pub const OuterOracle = struct {
    allocator: std.mem.Allocator,
    width: u16,
    height: u16,
    terminal: c.GhosttyTerminal,
    cache: snapshot.RenderCache,
    observed: frame.Frame,
    render_held: bool = false,

    pub fn init(allocator: std.mem.Allocator, width: u16, height: u16) !OuterOracle {
        var terminal: c.GhosttyTerminal = null;
        if (c.ghostty_terminal_new(null, &terminal, width, height) != c.GHOSTTY_SUCCESS or terminal == null) {
            return error.OracleInitFailed;
        }
        errdefer c.ghostty_terminal_free(terminal);
        var cache = try snapshot.RenderCache.init();
        errdefer cache.deinit();
        const observed = try frame.Frame.init(allocator, width, height);
        return .{
            .allocator = allocator,
            .width = width,
            .height = height,
            .terminal = terminal,
            .cache = cache,
            .observed = observed,
        };
    }

    pub fn attachHoldCallback(self: *OuterOracle) void {
        _ = c.ghostty_terminal_set(self.terminal, c.GHOSTTY_TERMINAL_OPT_USERDATA, self);
        _ = c.ghostty_terminal_set(self.terminal, c.GHOSTTY_TERMINAL_OPT_RENDER_HOLD, @ptrCast(&onRenderHold));
    }

    fn onRenderHold(_: c.GhosttyTerminal, userdata: ?*anyopaque, held: bool) callconv(.c) void {
        if (userdata) |ptr| {
            const self: *OuterOracle = @ptrCast(@alignCast(ptr));
            self.render_held = held;
        }
    }

    pub fn deinit(self: *OuterOracle) void {
        self.observed.deinit();
        self.cache.deinit();
        c.ghostty_terminal_free(self.terminal);
        self.* = undefined;
    }

    pub fn feed(self: *OuterOracle, ansi_bytes: []const u8) !void {
        if (ansi_bytes.len != 0) {
            c.ghostty_terminal_vt_write(self.terminal, ansi_bytes.ptr, ansi_bytes.len);
        }
        _ = try snapshot.captureDirtyInto(@ptrCast(self.terminal), &self.cache, &self.observed, null, 0);
    }

    pub fn cursor(self: *const OuterOracle) ?snapshot.Cursor {
        return self.cache.cursor(@ptrCast(self.terminal));
    }

    pub fn assertMatchesFrame(self: *const OuterOracle, desired: *const frame.Frame) !void {
        try std.testing.expectEqual(desired.width, self.observed.width);
        try std.testing.expectEqual(desired.height, self.observed.height);
        for (0..desired.height) |y| {
            for (0..desired.width) |x| {
                const want = desired.cell(x, y).*;
                const got = self.observed.cell(x, y).*;
                try std.testing.expectEqual(want.kind, got.kind);
                if (want.kind == .text) {
                    const want_g = normalizeBlank(desired.grapheme(want, y));
                    const got_g = normalizeBlank(self.observed.grapheme(got, y));
                    if (!std.mem.eql(u8, want_g, got_g)) {
                        std.debug.print("oracle grapheme mismatch at ({d},{d}): want='{s}' ({any}) got='{s}' ({any})\n", .{
                            x, y, want_g, want_g, got_g, got_g,
                        });
                        return error.OracleGraphemeMismatch;
                    }
                }
                try std.testing.expectEqualStrings(desired.hyperlink(want, y), self.observed.hyperlink(got, y));
                if (!stylesEquivalent(want.style, got.style)) {
                    std.debug.print("oracle style mismatch at ({d},{d}): want={} got={}\n", .{ x, y, want.style, got.style });
                    return error.OracleStyleMismatch;
                }
            }
        }
    }
};

test "OSC 8 targets survive pane composition, redraw, and link-only updates" {
    const allocator = std.testing.allocator;
    var source = try OuterOracle.init(allocator, 8, 1);
    defer source.deinit();
    var outer = try OuterOracle.init(allocator, 10, 1);
    defer outer.deinit();
    var desired = try frame.Frame.init(allocator, 10, 1);
    defer desired.deinit();
    var next = try frame.Frame.init(allocator, 10, 1);
    defer next.deinit();
    var bytes: ansi.Buffer = .empty;
    defer bytes.deinit(allocator);

    const bounds: frame.Rect = .{ .x = 0, .y = 0, .width = 8, .height = 1 };
    const offset: frame.Rect = .{ .x = 1, .y = 0, .width = 8, .height = 1 };
    try source.feed("\x1b]8;id=docs;https://example.com/old\x1b\\A 界B\x1b]8;;\x1b\\!");
    try desired.blit(offset, &source.observed, bounds);
    try std.testing.expectEqualStrings("https://example.com/old", desired.hyperlink(desired.cell(1, 0).*, 0));
    try std.testing.expectEqualStrings("https://example.com/old", desired.hyperlink(desired.cell(2, 0).*, 0));
    try std.testing.expectEqualStrings("", desired.hyperlink(desired.cell(6, 0).*, 0));
    try ansi.fullRedraw(allocator, &desired, &bytes, .clear_screen);
    try outer.feed(bytes.items);
    try outer.assertMatchesFrame(&desired);

    // Only the target changes. The closing OSC 8 must be sent even though
    // the unchanged, unlinked cell following the label is not repainted.
    try source.feed("\x1b[1;1H\x1b]8;;https://example.com/new\x07A 界B\x1b]8;;\x07");
    try next.blit(offset, &source.observed, bounds);
    try std.testing.expectEqualStrings("https://example.com/new", next.hyperlink(next.cell(1, 0).*, 0));
    bytes.clearRetainingCapacity();
    var damage = try frame.Damage.init(allocator, 1);
    defer damage.deinit();
    damage.mark(0);
    try ansi.presentDamaged(allocator, &desired, &next, &damage, &bytes);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes.items, "\x1b]8;;https://example.com/new\x1b\\"));
    try std.testing.expect(std.mem.endsWith(u8, bytes.items, "\x1b]8;;\x1b\\"));
    try outer.feed(bytes.items);
    try outer.assertMatchesFrame(&next);

    // An overlay replacing a linked wide glyph must remove its link too.
    try desired.copyDamagedFrom(&next, &damage);
    try desired.set(4, 0, "x", .text, .{});
    bytes.clearRetainingCapacity();
    try ansi.presentDamaged(allocator, &next, &desired, &damage, &bytes);
    try outer.feed(bytes.items);
    try outer.assertMatchesFrame(&desired);
}

fn normalizeBlank(bytes: []const u8) []const u8 {
    if (bytes.len == 1 and bytes[0] == ' ') return "";
    return bytes;
}

fn stylesEquivalent(a: frame.Style, b: frame.Style) bool {
    if (!std.meta.eql(a.foreground, b.foreground)) return false;
    if (!std.meta.eql(a.background, b.background)) return false;
    if (a.bold != b.bold or a.dim != b.dim or a.italic != b.italic) return false;
    if (a.underline != b.underline) return false;
    if (a.underline != .none and !std.meta.eql(a.underline_color, b.underline_color)) return false;
    if (a.inverse != b.inverse or a.invisible != b.invisible or a.strikethrough != b.strikethrough) return false;
    return true;
}

fn randomColor(rng: std.Random) frame.Color {
    return switch (rng.intRangeAtMost(u8, 0, 5)) {
        0, 1 => .default,
        2 => .{ .ansi = rng.int(u4) },
        3 => .{ .indexed = rng.intRangeAtMost(u8, 16, 255) },
        else => .{ .rgb = .{ .r = rng.int(u8), .g = rng.int(u8), .b = rng.int(u8) } },
    };
}

fn randomStyle(rng: std.Random) frame.Style {
    const underline_variants = [_]frame.Underline{ .none, .none, .none, .single, .double, .curly, .dotted, .dashed };
    const ul = underline_variants[rng.uintLessThan(usize, underline_variants.len)];
    return .{
        .foreground = randomColor(rng),
        .background = randomColor(rng),
        .underline_color = if (ul == .none) .default else randomColor(rng),
        .bold = rng.boolean() and rng.boolean(),
        .dim = rng.boolean() and rng.boolean(),
        .italic = rng.boolean() and rng.boolean(),
        .underline = ul,
        .inverse = rng.boolean() and rng.boolean(),
        .invisible = rng.boolean() and rng.boolean() and rng.boolean(),
        .strikethrough = rng.boolean() and rng.boolean(),
    };
}

/// Mutate a random subset of cells on `desired` while maintaining valid
/// double-width lead/tail pairing and marking every touched row in `damage`.
fn mutateFrameRandomly(rng: std.Random, desired: *frame.Frame, damage: *frame.Damage) !void {
    const narrow_pool = [_][]const u8{ "", " ", "a", "Z", "0", "#", "e\xcc\x81", "›", "│", "─" };
    const wide_pool = [_][]const u8{ "界", "漢", "語", "🚀" };
    const edits = rng.intRangeAtMost(usize, 1, 14);
    for (0..edits) |_| {
        const y = rng.uintLessThan(usize, desired.height);
        const x = rng.uintLessThan(usize, desired.width);
        damage.mark(y);
        // If overwriting either half of an existing wide cell, clear its mate
        // first so desired remains a well-formed terminal grid.
        if (desired.cell(x, y).kind == .wide_tail and x > 0) {
            desired.setBlank(x - 1, y, .{});
        }
        if (x + 1 < desired.width and desired.cell(x + 1, y).kind == .wide_tail) {
            desired.setBlank(x + 1, y, .{});
        }

        const style = randomStyle(rng);
        const place_wide = rng.intRangeAtMost(u8, 0, 4) == 0 and x + 1 < desired.width;
        if (place_wide) {
            // Also clear any wide cell starting at x+1.
            if (x + 2 < desired.width and desired.cell(x + 2, y).kind == .wide_tail) {
                desired.setBlank(x + 2, y, .{});
            }
            const glyph = wide_pool[rng.uintLessThan(usize, wide_pool.len)];
            try desired.set(x, y, glyph, .text, style);
            try desired.set(x + 1, y, "", .wide_tail, style);
        } else {
            const glyph = narrow_pool[rng.uintLessThan(usize, narrow_pool.len)];
            if (glyph.len == 0) {
                desired.setBlank(x, y, style);
            } else {
                try desired.set(x, y, glyph, .text, style);
            }
        }
    }
}

test "closed-loop ANSI diff oracle holds across randomized wide, combining, styled, and blank mutations" {
    const allocator = std.testing.allocator;
    const width: u16 = 24;
    const height: u16 = 8;

    for (1..33) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const rng = prng.random();

        var oracle = try OuterOracle.init(allocator, width, height);
        defer oracle.deinit();
        var presented = try frame.Frame.init(allocator, width, height);
        defer presented.deinit();
        var desired = try frame.Frame.init(allocator, width, height);
        defer desired.deinit();
        var damage = try frame.Damage.init(allocator, height);
        defer damage.deinit();
        var bytes: ansi.Buffer = .empty;
        defer bytes.deinit(allocator);

        // Initial full redraw establishes baseline equivalence.
        try mutateFrameRandomly(rng, &desired, &damage);
        try ansi.fullRedraw(allocator, &desired, &bytes, .clear_screen);
        try oracle.feed(bytes.items);
        try oracle.assertMatchesFrame(&desired);
        damage.markAll();
        try presented.copyDamagedFrom(&desired, &damage);

        // 25 incremental damaged diffs per seed (800 verified frames total).
        for (0..25) |_| {
            damage.clear();
            try mutateFrameRandomly(rng, &desired, &damage);
            bytes.clearRetainingCapacity();
            try ansi.presentDamaged(allocator, &presented, &desired, &damage, &bytes);
            try oracle.feed(bytes.items);
            try oracle.assertMatchesFrame(&desired);
            try presented.copyDamagedFrom(&desired, &damage);
        }
    }
}

test "closed-loop multi-pane compositor oracle verifies inner VT panes, separators, and overlays" {
    const allocator = std.testing.allocator;
    const width: u16 = 41;
    const height: u16 = 12;

    var window = window_mod.Window.init(allocator, "oracle");
    defer window.deinit();
    const left_id = try window.createInitialPane();
    const right_id = try window.splitFocused(.horizontal);
    var separators: std.ArrayListUnmanaged(layout.Separator) = .empty;
    defer separators.deinit(allocator);
    try window.computeRects(.{ .x = 0, .y = 0, .width = width, .height = height }, &separators);

    const left_rect = window.panes.get(left_id).?.rect;
    const right_rect = window.panes.get(right_id).?.rect;

    // Two live inner libghostty-vt terminals (no forkpty required).
    var left_term: c.GhosttyTerminal = null;
    var right_term: c.GhosttyTerminal = null;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &left_term, left_rect.width, left_rect.height));
    defer c.ghostty_terminal_free(left_term);
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_new(null, &right_term, right_rect.width, right_rect.height));
    defer c.ghostty_terminal_free(right_term);
    var left_cache = try snapshot.RenderCache.init();
    defer left_cache.deinit();
    var right_cache = try snapshot.RenderCache.init();
    defer right_cache.deinit();

    var oracle = try OuterOracle.init(allocator, width, height);
    defer oracle.deinit();
    var desired = try frame.Frame.init(allocator, width, height);
    defer desired.deinit();
    var presented = try frame.Frame.init(allocator, width, height);
    defer presented.deinit();
    var damage = try frame.Damage.init(allocator, height);
    defer damage.deinit();
    var overlay_damage = try frame.Damage.init(allocator, height);
    defer overlay_damage.deinit();
    var bytes: ansi.Buffer = .empty;
    defer bytes.deinit(allocator);

    const left_streams = [_][]const u8{
        "\x1b[1;38;5;196mLEFT\x1b[0m \x1b[4:3;58:5:14mcurly\x1b[0m\r\n界漢 ok",
        "\x1b[2;1H\x1b[48;2;10;20;30m   \x1b[0mwide->narrow\r\n\r\n\r\n\r\n\r\n界界界界界界界界",
        "\x1b[1;1H\x1b[7minverse\x1b[0m\x1b[K",
        "\r\nscroll1\r\nscroll2\r\nscroll3",
    };
    const right_streams = [_][]const u8{
        "\x1b[3;38;2;100;200;50mRIGHT\x1b[0m\r\ne\xcc\x81 combining",
        "\x1b[1;1H\x1b[4:2mDOUBLE\x1b[0m 界",
        "\x1b[2;1H\x1b[9mstrike\x1b[0m\x1b[K",
        "\x1b[2J\x1b[1;1Hcleared",
    };
    const labels = [_]compositor.PaneLabel{
        .{ .key = '0', .rect = left_rect, .focused = true },
        .{ .key = '1', .rect = right_rect, .focused = false },
    };
    const map = @import("pane_label.zig").Map.init(&labels, compositor.modalWidth(49, width), height).?;
    const overlays = [_]?compositor.Overlay{
        null,
        .{ .notice = "Build finished" },
        .{ .pane_labels = .{ .items = &labels, .map = map } },
        .{ .scroll = .{ .offset = 2, .maximum = 10, .cursor = .{ .x = 3, .y = 1 }, .search_query = "ok", .search_matches = 1, .search_selected = 0 } },
        null,
    };

    for (0..overlays.len) |step| {
        if (step < left_streams.len) {
            c.ghostty_terminal_vt_write(left_term, left_streams[step].ptr, left_streams[step].len);
            c.ghostty_terminal_vt_write(right_term, right_streams[step].ptr, right_streams[step].len);
        }

        damage.clear();
        damage.merge(&overlay_damage);
        overlay_damage.clear();
        const full = step == 0;
        if (full) damage.markAll();

        const lp = window.panes.getPtr(left_id).?;
        const rp = window.panes.getPtr(right_id).?;
        const lf = try lp.ensureRenderFrame(left_rect.width, left_rect.height);
        const rf = try rp.ensureRenderFrame(right_rect.width, right_rect.height);
        _ = try snapshot.captureDirtyInto(@ptrCast(left_term), &left_cache, lf, &damage, left_rect.y);
        _ = try snapshot.captureDirtyInto(@ptrCast(right_term), &right_cache, rf, &damage, right_rect.y);

        // Compose base panes + separators + overlay through production compositor.
        try compositor.compose(&window, separators.items, 238, .{}, null, overlays[step], &desired, &damage, &overlay_damage, full, 0);

        bytes.clearRetainingCapacity();
        if (full) {
            try ansi.fullRedraw(allocator, &desired, &bytes, .clear_screen);
        } else {
            try ansi.presentDamaged(allocator, &presented, &desired, &damage, &bytes);
        }
        try oracle.feed(bytes.items);
        try oracle.assertMatchesFrame(&desired);
        try presented.copyDamagedFrom(&desired, &damage);
    }
}

test "closed-loop cursor and synchronized-output oracle verifies DECSCUSR and mode 2026 pairing" {
    const allocator = std.testing.allocator;
    var oracle = try OuterOracle.init(allocator, 20, 5);
    defer oracle.deinit();
    oracle.attachHoldCallback();

    const cases = [_]struct { seq: []const u8, x: u16, y: u16, visible: bool, blinking: bool, shape: snapshot.CursorShape }{
        .{ .seq = "\x1b[?2026h\x1b[5 q\x1b[?25h\x1b[3;7H\x1b[?2026l", .x = 6, .y = 2, .visible = true, .blinking = true, .shape = .bar },
        .{ .seq = "\x1b[?2026h\x1b[4 q\x1b[?25h\x1b[1;1H\x1b[?2026l", .x = 0, .y = 0, .visible = true, .blinking = false, .shape = .underline },
        .{ .seq = "\x1b[?2026h\x1b[2 q\x1b[?25l\x1b[?2026l", .x = 0, .y = 0, .visible = false, .blinking = false, .shape = .block },
    };

    for (cases) |tc| {
        try oracle.feed(tc.seq);
        try std.testing.expect(!oracle.render_held);
        const cur = oracle.cursor().?;
        try std.testing.expectEqual(tc.visible, cur.visible);
        if (tc.visible) {
            try std.testing.expectEqual(tc.x, cur.x);
            try std.testing.expectEqual(tc.y, cur.y);
            try std.testing.expectEqual(tc.blinking, cur.blinking);
            try std.testing.expectEqual(tc.shape, cur.shape);
        }
    }
}

test "FailingAllocator proves OOM safety and zero leaks across layout, frame, protocol, and replay" {
    // 1. Layout tree split, clone, and rect assignment.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var tree = layout.Tree.init(allocator);
            defer tree.deinit();
            const p0 = try tree.createInitialPane();
            const p1 = try tree.splitPane(p0, .vertical);
            _ = try tree.splitPane(p1, .horizontal);
            var cloned = try tree.cloneLive(allocator);
            defer cloned.deinit();
            var rects: std.AutoHashMapUnmanaged(layout.PaneId, layout.Rect) = .empty;
            defer rects.deinit(allocator);
            var seps: std.ArrayListUnmanaged(layout.Separator) = .empty;
            defer seps.deinit(allocator);
            try cloned.assignRects(.{ .x = 0, .y = 0, .width = 80, .height = 24 }, &rects, &seps);
        }
    }.run, .{});

    // 2. Frame blit + ANSI damaged diff serialization.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var prev = try frame.Frame.init(allocator, 8, 3);
            defer prev.deinit();
            var next = try frame.Frame.init(allocator, 8, 3);
            defer next.deinit();
            var damage = try frame.Damage.init(allocator, 3);
            defer damage.deinit();
            try next.set(0, 0, "界", .text, .{ .foreground = .{ .indexed = 14 }, .underline = .curly, .underline_color = .{ .ansi = 9 } });
            try next.set(1, 0, "", .wide_tail, .{});
            try next.set(2, 1, "👩‍💻", .text, .{ .bold = true });
            damage.mark(0);
            damage.mark(1);
            var out: ansi.Buffer = .empty;
            defer out.deinit(allocator);
            try ansi.presentDamaged(allocator, &prev, &next, &damage, &out);
            try prev.copyDamagedFrom(&next, &damage);
        }
    }.run, .{});

    // 3. Protocol framing and bounded output queue.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var wire: std.ArrayListUnmanaged(u8) = .empty;
            defer wire.deinit(allocator);
            try protocol.encodeBytes(.output, "hello world", &wire, allocator);
            const msg = (try protocol.decode(&wire)).?;
            var q = output_queue.Queue{};
            defer q.deinit(allocator);
            try q.appendBounded(allocator, msg.payload);
            protocol.consume(&wire, msg);
        }
    }.run, .{});

    // 4. Checkpoint encode/decode + journal replay candidate isolation.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var session = try session_mod.Session.init(allocator);
            defer session.deinit();
            try session.setName("oom-test");
            const w0 = try session.createWindow("work");
            _ = try session.windows[w0].?.splitFocused(.vertical);
            const encoded = try checkpoint.encode(allocator, &session, 1_700_000_000);
            defer allocator.free(encoded);
            var restored = try session_mod.Session.init(allocator);
            defer restored.deinit();
            _ = try checkpoint.restoreBytes(encoded, &restored);
            var name_detail = journal_codec.Event.Detail{ .window_name = .{ .length = 7 } };
            @memcpy(name_detail.window_name.bytes[0..7], "renamed");
            const events = [_]journal_codec.Event{
                .{ .sequence = 10, .monotonic_ns = 0, .wall_seconds = 1, .kind = .window_renamed, .target = .{ .window = w0 }, .detail = name_detail },
            };
            var line_buf: [journal_codec.max_transaction_bytes]u8 = undefined;
            const line = try journal_codec.encodeTransaction(&events, &line_buf);
            var tx = try journal_codec.decodeTransaction(line);
            try mux_replay.apply(&restored, tx.events[0..tx.count]);
        }
    }.run, .{});
}
