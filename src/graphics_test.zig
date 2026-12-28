const std = @import("std");
const c = @import("c");
const Server = @import("server.zig").Server;
const config = @import("config.zig");
const layout = @import("layout.zig");
const pane = @import("pane.zig");
const frame = @import("frame.zig");
const graphics = @import("graphics.zig");
const snapshot = @import("snapshot.zig");
const Size = @import("geometry.zig").Size;
const test_socket = @import("test_socket.zig");
const protocol = @import("protocol.zig");

fn write(terminal: c.GhosttyTerminal, bytes: []const u8) void {
    c.ghostty_terminal_vt_write(terminal, bytes.ptr, bytes.len);
}

test "graphics geometry round-trips in attach and resize, rejecting partial pixel dimensions" {
    const size: Size = .{ .columns = 80, .rows = 24, .cell_width = 8, .cell_height = 16 };
    const attach = protocol.Attach.fromSize(size);
    try std.testing.expect(attach.valid());
    try std.testing.expectEqual(size, attach.geometry.size());
    var resize = protocol.Resize.fromSize(size);
    try std.testing.expect(resize.valid());
    try std.testing.expectEqual(size, resize.size());
    resize.cell_width_le = 0;
    try std.testing.expect(!resize.valid());
}

test "Kitty images round-trip across panes, clipping, zoom, overlays, window switches, and reattach" {
    try @import("png.zig").install();
    defer _ = c.ghostty_sys_set(c.GHOSTTY_SYS_OPT_DECODE_PNG, null);
    const alloc = std.testing.allocator;
    const size: Size = .{ .columns = 21, .rows = 8, .cell_width = 8, .cell_height = 16 };
    var server = try Server.initDetached(alloc, size);
    defer server.deinit();
    var peer = try test_socket.attach(&server, size);
    defer peer.deinit();
    const first = try server.session.createWindow("images");
    const second = try server.session.createWindow("empty");
    try server.session.selectWindow(first);
    const window = server.session.active();
    const left = window.focused_pane.?;
    const right = try window.splitFocused(.horizontal);
    for ([_]layout.PaneId{ left, right }) |id| try window.attachHandle(id, try pane.Handle.spawn("/bin/sh", 1, 1));
    try server.relayout();
    const l = window.panes.get(left).?;
    const r = window.panes.get(right).?;
    try std.testing.expect(l.rect.right() < r.rect.x);
    var winsize: c.winsize = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.ioctl(l.handle.?.fd(), c.TIOCGWINSZ, &winsize));
    try std.testing.expectEqual(l.rect.width * size.cell_width, winsize.ws_xpixel);
    try std.testing.expectEqual(l.rect.height * size.cell_height, winsize.ws_ypixel);

    // Both panes use source ID 9. Left: RGB scaled past its right divider.
    // Right: a green PNG on the last row, where the rename prompt overlays it.
    var buf: [192]u8 = undefined;
    write(@ptrCast(l.handle.?.terminal()), try std.fmt.bufPrint(&buf, "\x1b[1;{d}H\x1b_Ga=T,f=24,C=1,i=9,s=1,v=1,c=2,r=1;/wAA\x1b\\", .{l.rect.width}));
    write(@ptrCast(r.handle.?.terminal()), try std.fmt.bufPrint(&buf, "\x1b[{d};1H", .{size.rows}));
    write(@ptrCast(r.handle.?.terminal()), "\x1b_Ga=T,f=100,C=1,i=9,X=3,Y=5;iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNg+M/wHwAEAQH/cetH5QAAAABJRU5ErkJggg==\x1b\\");

    var outer = try Terminal.init(size);
    defer outer.deinit();
    const cfg: config.Config = .{};
    var options = Server.RenderOptions.fromConfig(&cfg, true);
    try server.render(options);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, server.presentation.render_bytes.items, "a=T,f=32"));
    outer.take(&server);
    var scene = try outer.images();
    try std.testing.expectEqual(@as(usize, 2), scene.len);
    for (scene.entries[0..scene.len]) |entry| {
        if (entry.placement.origin.y == 0) {
            try std.testing.expectEqual((l.rect.right() - 1) * size.cell_width, entry.placement.origin.x);
            try std.testing.expectEqual(@as(u32, size.cell_width), entry.placement.size.width);
            try std.testing.expectEqual([4]u8{ 255, 0, 0, 255 }, entry.pixels.?.sample(0, 0));
        } else {
            try std.testing.expectEqual(r.rect.x * size.cell_width + 3, entry.placement.origin.x);
            try std.testing.expectEqual((size.rows - 1) * size.cell_height + 5, entry.placement.origin.y);
            try std.testing.expectEqual([4]u8{ 0, 255, 0, 255 }, entry.pixels.?.sample(0, 0));
        }
    }

    const context = Server.InputContext{ .config = &cfg, .shell = "/bin/sh", .command = null };
    var effects: Server.InputEffects = .{};
    const zoom = &.{ cfg.prefix, 'z' };
    try server.handleInput(&context, zoom, &effects);
    try server.render(options);
    outer.take(&server);
    scene = try outer.images();
    try std.testing.expectEqual(@as(usize, 1), scene.len);
    try std.testing.expectEqual(@as(u32, 3), scene.entries[0].placement.origin.x);
    try server.handleInput(&context, zoom, &effects);
    try server.render(options);
    outer.take(&server);
    try std.testing.expectEqual(@as(usize, 2), (try outer.images()).len);

    options.full = false;
    try server.render(options);
    try std.testing.expect(std.mem.indexOf(u8, server.presentation.render_bytes.items, "\x1b_G") == null);
    outer.take(&server);

    options.rename = "renaming";
    try server.render(options);
    outer.take(&server);
    scene = try outer.images();
    try std.testing.expectEqual(@as(usize, 1), scene.len);
    try std.testing.expectEqual(@as(u32, 0), scene.entries[0].placement.origin.y);
    options.rename = null;
    try server.render(options);
    outer.take(&server);
    try std.testing.expectEqual(@as(usize, 2), (try outer.images()).len);

    // An image-only delete must render even if no text row changes.
    write(@ptrCast(r.handle.?.terminal()), "\x1b_Ga=d,d=I,i=9,q=2\x1b\\");
    try server.render(options);
    outer.take(&server);
    try std.testing.expectEqual(@as(usize, 1), (try outer.images()).len);

    options.full = true;
    try server.session.selectWindow(second);
    try server.relayout();
    try server.render(options);
    outer.take(&server);
    try std.testing.expectEqual(@as(usize, 0), (try outer.images()).len);
    try server.session.selectWindow(first);
    try server.relayout();
    try server.render(options);
    outer.take(&server);
    try std.testing.expectEqual(@as(usize, 1), (try outer.images()).len);

    // Terminal cleanup is client-side, including when the server goes away.
    try server.detach();
    write(outer.terminal, @import("kitty_output.zig").cleanup());
    try std.testing.expectEqual(@as(usize, 0), (try outer.images()).len);
    var replacement = try test_socket.attach(&server, size);
    defer replacement.deinit();
    try server.render(options);
    outer.take(&server);
    try std.testing.expectEqual(@as(usize, 1), (try outer.images()).len);

    try server.detach();
    var text_only = try test_socket.attach(&server, .{ .columns = size.columns, .rows = size.rows });
    defer text_only.deinit();
    try server.render(options);
    try std.testing.expect(std.mem.indexOf(u8, server.presentation.render_bytes.items, "\x1b_G") == null);
    var limit: u64 = undefined;
    try std.testing.expectEqual(c.GHOSTTY_SUCCESS, c.ghostty_terminal_get(@ptrCast(l.handle.?.terminal()), c.GHOSTTY_TERMINAL_DATA_KITTY_IMAGE_STORAGE_LIMIT, &limit));
    try std.testing.expectEqual(@as(u64, 0), limit);
}

test "DEC 2026 full redraw retains compatible placements until release" {
    const size: Size = .{ .columns = 10, .rows = 4, .cell_width = 8, .cell_height = 16 };
    var server = try Server.initDetached(std.testing.allocator, size);
    defer server.deinit();
    var peer = try test_socket.attach(&server, size);
    defer peer.deinit();
    _ = try server.session.createWindow("hold");
    const window = server.session.active();
    const id = window.focused_pane.?;
    try window.attachHandle(id, try pane.Handle.spawn("/bin/sh", 1, 1));
    try server.relayout();
    const p = window.panes.getPtr(id).?;
    const app: c.GhosttyTerminal = @ptrCast(p.handle.?.terminal());
    var outer = try Terminal.init(size);
    defer outer.deinit();
    const cfg: config.Config = .{};
    var options = Server.RenderOptions.fromConfig(&cfg, true);

    // The red image is on the rename prompt's row. The green image is not.
    write(app, "\x1b[4;1HA\x1b_Ga=T,f=24,C=1,i=1,s=1,v=1;/wAA\x1b\\" ++
        "\x1b[1;1H\x1b_Ga=T,f=24,C=1,i=2,s=1,v=1;AP8A\x1b\\");
    try server.presentation.render(server.allocator, &server.session, size, options, .{}, 1);
    outer.take(&server);
    try std.testing.expectEqual(@as(usize, 2), (try outer.images()).len);

    // Ghostty no longer owns the old pixels; Yam must leave the outer
    // placements alone rather than uploading from the terminal mid-hold.
    write(app, "\x1b[?2026h\x1b[4;1HB\x1b_Ga=d,d=I,i=1,q=2\x1b\\" ++
        "\x1b[1;1H\x1b_Ga=T,f=24,C=1,i=2,s=1,v=1;AAD/\x1b\\");
    p.updateRenderHold(2);
    try server.presentation.render(server.allocator, &server.session, size, options, .{}, 3);
    outer.take(&server);
    var scene = try outer.images();
    try std.testing.expectEqual(@as(usize, 2), scene.len);
    try std.testing.expectEqualStrings("A", outer.desired.grapheme(outer.desired.cell(0, 3).*, 3));
    for (scene.entries[0..scene.len]) |entry| {
        const expected: [4]u8 = if (entry.placement.origin.y == 0) .{ 0, 255, 0, 255 } else .{ 255, 0, 0, 255 };
        try std.testing.expectEqual(expected, entry.pixels.?.sample(0, 0));
    }

    options.rename = "rename";
    try server.presentation.render(server.allocator, &server.session, size, options, .{}, 4);
    outer.take(&server);
    scene = try outer.images();
    try std.testing.expectEqual(@as(usize, 1), scene.len);
    try std.testing.expectEqual([4]u8{ 0, 255, 0, 255 }, scene.entries[0].pixels.?.sample(0, 0));

    options.rename = null;
    write(app, "\x1b[?2026l");
    p.updateRenderHold(5);
    options.full = false;
    try server.presentation.render(server.allocator, &server.session, size, options, .{}, 5);
    outer.take(&server);
    scene = try outer.images();
    try std.testing.expectEqual(@as(usize, 1), scene.len);
    try std.testing.expectEqual([4]u8{ 0, 0, 255, 255 }, scene.entries[0].pixels.?.sample(0, 0));
    try std.testing.expectEqualStrings("B", outer.desired.grapheme(outer.desired.cell(0, 3).*, 3));

    // An actual cell-pixel resize invalidates the previous placement, even
    // though the same pane is held again with the same cell rectangle.
    var resized = size;
    resized.cell_width = 10;
    try std.testing.expect(try server.resize(resized));
    write(app, "\x1b[?2026h");
    p.updateRenderHold(6);
    options.full = true;
    try server.presentation.render(server.allocator, &server.session, resized, options, .{}, 7);
    outer.take(&server);
    try std.testing.expectEqual(@as(usize, 0), (try outer.images()).len);

    // Re-establish a placement, then switch to a held pane with the same
    // numeric pane ID and rectangle. Only the original PTY owns the pixels.
    write(app, "\x1b[?2026l");
    p.updateRenderHold(8);
    try server.presentation.render(server.allocator, &server.session, resized, options, .{}, 8);
    outer.take(&server);
    try std.testing.expectEqual(@as(usize, 1), (try outer.images()).len);
    const next = try server.session.createWindow("another hold");
    try server.session.selectWindow(next);
    const replacement = server.session.active();
    try std.testing.expectEqual(id, replacement.focused_pane.?);
    try replacement.attachHandle(id, try pane.Handle.spawn("/bin/sh", 1, 1));
    try server.relayout();
    const next_pane = replacement.panes.getPtr(id).?;
    try std.testing.expectEqual(p.rect, next_pane.rect);
    write(@ptrCast(next_pane.handle.?.terminal()), "\x1b[?2026h");
    next_pane.updateRenderHold(9);
    try server.presentation.render(server.allocator, &server.session, resized, options, .{}, 10);
    outer.take(&server);
    try std.testing.expectEqual(@as(usize, 0), (try outer.images()).len);
}

const Terminal = struct {
    terminal: c.GhosttyTerminal,
    cache: snapshot.RenderCache,
    desired: frame.Frame,
    overlay: frame.Damage,
    size: Size,

    fn init(size: Size) !Terminal {
        var terminal: c.GhosttyTerminal = null;
        if (c.ghostty_terminal_new(null, &terminal, size.columns, size.rows) != c.GHOSTTY_SUCCESS) return error.TerminalInitFailed;
        errdefer c.ghostty_terminal_free(terminal);
        if (c.ghostty_terminal_resize(terminal, size.columns, size.rows, size.cell_width, size.cell_height) != c.GHOSTTY_SUCCESS) return error.TerminalResizeFailed;
        var cache = try snapshot.RenderCache.init();
        errdefer cache.deinit();
        var desired = try frame.Frame.init(std.testing.allocator, size.columns, size.rows);
        errdefer desired.deinit();
        return .{ .terminal = terminal, .cache = cache, .desired = desired, .overlay = try frame.Damage.init(std.testing.allocator, size.rows), .size = size };
    }

    fn deinit(self: *Terminal) void {
        c.ghostty_terminal_free(self.terminal);
        self.cache.deinit();
        self.desired.deinit();
        self.overlay.deinit();
    }

    fn take(self: *Terminal, server: *Server) void {
        write(self.terminal, server.presentation.render_bytes.items);
        server.presentation.render_bytes.clearRetainingCapacity();
    }

    fn images(self: *Terminal) !graphics.Scene {
        _ = try snapshot.captureDirtyInto(@ptrCast(self.terminal.?), &self.cache, &self.desired, null, 0);
        var scene: graphics.Scene = .{};
        try graphics.collect(&scene, @ptrCast(self.terminal.?), self.cache.state, self.cache.images, .{ .bytes = @splat(0) }, .{ .x = 0, .y = 0, .width = self.size.columns, .height = self.size.rows }, self.size, &self.overlay);
        return scene;
    }
};
