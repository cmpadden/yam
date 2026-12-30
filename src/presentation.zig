const std = @import("std");
const ansi = @import("ansi.zig");
const bracketed_paste = @import("bracketed_paste.zig");
const compositor = @import("compositor.zig");
const config_mod = @import("config.zig");
const copy_mode = @import("copy_mode.zig");
const frame = @import("frame.zig");
const Size = @import("geometry.zig").Size;
const kitty_output = @import("kitty_output.zig");
const kitty_keyboard = @import("kitty_keyboard.zig");
const layout = @import("layout.zig");
const modal = @import("modal.zig");
const output_queue = @import("output_queue.zig");
const pane_mod = @import("pane.zig");
const pane_label = @import("pane_label.zig");
const paste_history = @import("paste_history.zig");
const protocol = @import("protocol.zig");
const journal = @import("journal.zig");
const session_mod = @import("session.zig");
const terminal_appearance = @import("terminal_appearance.zig");
const text_fmt = @import("text_format.zig");
const window_mod = @import("window.zig");

const render_interval_ms: u64 = 8;
const desktop_notification_interval_ms = 3_000;
const max_pane_labels = pane_label.keys.len;
// Match Ghostty's idle lifetime so switching panes cannot revive an old bar.
const progress_lifetime_ms = 15_000;
const ProgressKey = struct { owner: pane_mod.LiveRef, revision: u64 };

/// Derived from the active window and attachment. At most one frame and one
/// clipboard transaction retain bytes while the bounded output queue drains.
pub const Presentation = struct {
    desired: frame.Frame,
    presented: frame.Frame,
    separators: std.ArrayListUnmanaged(layout.Separator) = .empty,
    /// One ANSI transaction retained while bounded output slices drain.
    render_bytes: ansi.Buffer = .empty,
    images: kitty_output.State = kitty_output.empty,
    /// Geometry of reusable slots. After resize, keep the IDs for deletion
    /// but do not assume the outer terminal left the placements intact.
    image_geometry: ?Size = null,
    render_start: usize = 0,
    /// OSC 52 is retained separately so its protocol chunks cannot interleave
    /// with a frame transaction in the outer terminal stream.
    clipboard_bytes: ansi.Buffer = .empty,
    clipboard_start: usize = 0,
    output: output_queue.Queue = .{},
    pending_desktop_notification: ?pane_mod.Notification = null,
    last_desktop_notification_ms: ?u64 = null,
    damage: frame.Damage,
    overlay_damage: frame.Damage,
    title: ?ansi.Title = null,
    /// Last paste mode queued for this attachment, derived from the focused pane.
    bracketed_paste_enabled: bool = false,
    keyboard: kitty_keyboard.Negotiation = .off,
    progress_queued: ?ProgressKey = null,
    frame_dirty: bool = false,
    /// Mux chrome can change even when every terminal cell stays clean.
    sidebar_dirty: bool = false,
    /// A structural layout change must not fall back to a damaged update when
    /// an earlier output transaction delays its presentation.
    full_redraw_pending: bool = false,
    last_render_ms: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, size: Size) !Presentation {
        const prepared = try prepareResize(allocator, size);
        return .{
            .desired = prepared.desired,
            .presented = prepared.presented,
            .damage = prepared.damage,
            .overlay_damage = prepared.overlay_damage,
        };
    }

    pub fn deinit(self: *Presentation, allocator: std.mem.Allocator) void {
        self.desired.deinit();
        self.presented.deinit();
        self.separators.deinit(allocator);
        self.render_bytes.deinit(allocator);
        self.clipboard_bytes.deinit(allocator);
        self.output.deinit(allocator);
        self.damage.deinit();
        self.overlay_damage.deinit();
        self.* = undefined;
    }

    pub const PreparedResize = struct {
        desired: frame.Frame,
        presented: frame.Frame,
        damage: frame.Damage,
        overlay_damage: frame.Damage,
        separators: std.ArrayListUnmanaged(layout.Separator) = .empty,

        pub fn deinit(self: *PreparedResize, allocator: std.mem.Allocator) void {
            self.desired.deinit();
            self.presented.deinit();
            self.damage.deinit();
            self.overlay_damage.deinit();
            self.separators.deinit(allocator);
            self.* = undefined;
        }
    };

    pub fn prepareResize(allocator: std.mem.Allocator, size: Size) !PreparedResize {
        var desired = try frame.Frame.init(allocator, size.columns, size.rows);
        errdefer desired.deinit();
        var presented = try frame.Frame.init(allocator, size.columns, size.rows);
        errdefer presented.deinit();
        var damage = try frame.Damage.init(allocator, size.rows);
        errdefer damage.deinit();
        return .{
            .desired = desired,
            .presented = presented,
            .damage = damage,
            .overlay_damage = try frame.Damage.init(allocator, size.rows),
        };
    }

    pub fn commitResize(self: *Presentation, allocator: std.mem.Allocator, prepared: *PreparedResize) void {
        self.desired.deinit();
        self.presented.deinit();
        self.damage.deinit();
        self.overlay_damage.deinit();
        self.separators.deinit(allocator);
        self.desired = prepared.desired;
        self.presented = prepared.presented;
        self.damage = prepared.damage;
        self.overlay_damage = prepared.overlay_damage;
        self.separators = prepared.separators;
        prepared.* = undefined;
        self.image_geometry = null;
        self.title = null;
        self.frame_dirty = true;
        self.full_redraw_pending = true;
    }

    pub fn resetAttachment(self: *Presentation) void {
        self.output.clear();
        self.render_bytes.clearRetainingCapacity();
        self.render_start = 0;
        self.images = kitty_output.empty;
        self.image_geometry = null;
        self.clipboard_bytes.clearRetainingCapacity();
        self.clipboard_start = 0;
        self.pending_desktop_notification = null;
        self.last_desktop_notification_ms = null;
        self.bracketed_paste_enabled = false;
        self.keyboard = .off;
        self.progress_queued = null;
        self.title = null;
        self.frame_dirty = false;
        self.full_redraw_pending = false;
        self.last_render_ms = 0;
    }

    /// Present immediately after idle. While a transaction drains, retain
    /// only semantic invalidations, not intermediate terminal bytes.
    pub fn due(self: *const Presentation, attached: bool, now_ms: u64) bool {
        return attached and self.frame_dirty and self.output.pending() == 0 and !self.transactionPending() and
            (self.last_render_ms == 0 or now_ms -| self.last_render_ms >= render_interval_ms);
    }

    pub fn pollDelay(self: *const Presentation, now_ms: u64) u64 {
        if (self.output.pending() != 0 or !self.frame_dirty) return 25;
        if (self.last_render_ms == 0) return 0;
        return render_interval_ms -| (now_ms -| self.last_render_ms);
    }

    pub fn invalidate(self: *Presentation, attached: bool, redraw: bool, paste_enabled: bool) void {
        self.frame_dirty = attached and (self.frame_dirty or redraw or self.bracketed_paste_enabled != paste_enabled);
    }

    pub fn markPresented(self: *Presentation, now_ms: u64) void {
        self.frame_dirty = false;
        self.last_render_ms = now_ms;
    }

    /// Frames are built before they enter the bounded client queue so control
    /// and output messages obey the same backpressure policy.
    pub fn queueProtocol(self: *Presentation, allocator: std.mem.Allocator, tag: protocol.Tag, payload: []const u8) !void {
        var message: std.ArrayListUnmanaged(u8) = .empty;
        defer message.deinit(allocator);
        try protocol.encodeBytes(tag, payload, &message, allocator);
        try self.output.appendBounded(allocator, message.items);
    }

    pub fn transactionPending(self: *const Presentation) bool {
        return self.clipboard_start < self.clipboard_bytes.items.len or self.render_start < self.render_bytes.items.len;
    }

    /// Drain each transaction completely before starting the next; slicing a
    /// Kitty APC or OSC 52 across writes is fine, splicing them is not.
    pub fn queueOutputChunk(self: *Presentation, allocator: std.mem.Allocator, probe: *terminal_appearance.Probe, now_ms: u64) !void {
        if (self.output.pending() != 0) return;
        if (self.render_start == 0 and self.clipboard_start == 0) {
            if (probe.queued) |request| {
                const bytes = if (request == .initial) terminal_appearance.subscribe ++ terminal_appearance.query_colors else terminal_appearance.query_colors;
                try self.queueProtocol(allocator, .output, bytes);
                probe.sent(now_ms);
                return;
            }
            switch (self.keyboard) {
                .want_probe => |delivery| {
                    if (delivery == .confirmed) {
                        try self.queueProtocol(allocator, .kitty_query, "");
                        self.keyboard = .query_queued;
                    } else {
                        try self.queueProtocol(allocator, .output, kitty_keyboard.query);
                        self.keyboard = .awaiting_legacy;
                    }
                    return;
                },
                .want_push => |delivery| {
                    try self.queueProtocol(allocator, .kitty_keyboard, "");
                    self.keyboard = if (delivery == .confirmed) .push_queued else .on;
                    return;
                },
                else => {},
            }
            if (self.pending_desktop_notification) |note| {
                var storage: [256]u8 = undefined;
                if (ansi.desktopNotification(note.titleSlice(), note.bodySlice(), &storage)) |payload| {
                    try self.queueProtocol(allocator, .output, payload);
                    self.last_desktop_notification_ms = now_ms;
                    self.pending_desktop_notification = null;
                    return;
                }
                self.pending_desktop_notification = null;
            }
        }
        const clipboard = self.render_start == 0 and self.clipboard_start < self.clipboard_bytes.items.len;
        const bytes = if (clipboard) &self.clipboard_bytes else &self.render_bytes;
        const start = if (clipboard) &self.clipboard_start else &self.render_start;
        if (start.* >= bytes.items.len) return;
        const end = @min(bytes.items.len, start.* + protocol.max_payload_bytes);
        try self.queueProtocol(allocator, .output, bytes.items[start.*..end]);
        start.* = end;
        if (end == bytes.items.len) {
            bytes.clearRetainingCapacity();
            start.* = 0;
        }
    }

    /// Project the latest focused report only at a transaction boundary. No
    /// progress bytes or intermediate updates accumulate behind blocked output.
    pub fn queueProgress(self: *Presentation, allocator: std.mem.Allocator, focused: ?pane_mod.Handle, now_ms: u64) !void {
        if (self.output.pending() != 0 or self.transactionPending()) return;
        const report = if (focused) |handle| (if (handle.fd() >= 0) handle.progressReport() else null) else null;
        if (report) |value| {
            if (now_ms -| value.reported_at_ms < progress_lifetime_ms) {
                const key: ProgressKey = .{ .owner = focused.?.live_ref, .revision = value.revision };
                if (std.meta.eql(self.progress_queued, @as(?ProgressKey, key))) return;
                var buffer: [16]u8 = undefined;
                const state = @backingInt(value.state);
                const bytes = if (value.progress) |percent|
                    try std.fmt.bufPrint(&buffer, "\x1b]9;4;{d};{d}\x1b\\", .{ state, percent })
                else
                    // Ghostty treats omitted .set as 0%, but an empty value as unknown.
                    try std.fmt.bufPrint(&buffer, "\x1b]9;4;{d}{s}\x1b\\", .{ state, if (value.state == .set) ";" else "" });
                try self.queueProtocol(allocator, .output, bytes);
                self.progress_queued = key;
                return;
            }
        }
        if (self.progress_queued == null) return;
        try self.queueProtocol(allocator, .output, ansi.clear_progress);
        self.progress_queued = null;
    }

    /// Keep one pending notification while a frame drains. Drop bursts after
    /// delivery instead of waking the user later with an old notification.
    pub fn stageDesktopNotification(self: *Presentation, note: pane_mod.Notification, now_ms: u64) void {
        if (self.last_desktop_notification_ms) |last| {
            if (now_ms -| last < desktop_notification_interval_ms) return;
        }
        self.pending_desktop_notification = note;
    }

    /// Prepare a terminal-local clipboard write from the canonical session
    /// paste buffer. Replacing a delayed request keeps only the newest yank.
    pub fn prepareClipboard(self: *Presentation, allocator: std.mem.Allocator, text: []const u8) !bool {
        // Once the first chunk has entered the socket queue, replacing its
        // backing buffer would splice two OSC sequences together. Preserve
        // that completed terminal effect; the session paste buffer still
        // immediately owns the newer yank.
        if (self.clipboard_start != 0) return false;
        var transaction: ansi.Buffer = .empty;
        errdefer transaction.deinit(allocator);
        try ansi.clipboard(allocator, text, &transaction);
        self.clipboard_bytes.deinit(allocator);
        self.clipboard_bytes = transaction;
        return true;
    }

    pub fn render(self: *Presentation, allocator: std.mem.Allocator, session: *session_mod.Session, size: Size, options: RenderOptions, ui_view: View, now_ms: u64) !void {
        const rename = options.rename;
        const full = options.full;
        var hints = HintBuffer{};
        var prefix: [10]u8 = undefined;
        var picker_render: PickerRender = .{};
        var scroll_status: ?compositor.ScrollStatus = null;
        if (options.copy != null) {
            const window = session.active();
            if (window.panes.get(window.focused_pane orelse return)) |pane| {
                if (pane.handle) |handle| {
                    if (handle.scrollbar()) |scrollbar| scroll_status = .{
                        .offset = scrollbar.offset,
                        .maximum = scrollbar.total -| scrollbar.visible_rows,
                    };
                }
            }
        }
        var label_items: [max_pane_labels]compositor.PaneLabel = undefined;
        const active_window = session.active();
        var terminal_memory_bytes: u64 = 0;
        var compressed_pages: u64 = 0;
        var pane_title_buf: [64]u8 = undefined;
        var pane_title: []const u8 = "";
        var status_buf: [192]u8 = undefined;
        var program_status_text: ?[]const u8 = null;
        if (options.session_details) {
            for (&session.windows) |*maybe_window| {
                if (maybe_window.*) |*window| {
                    var panes = window.panes.valueIterator();
                    while (panes.next()) |pane| {
                        if (pane.handle) |handle| {
                            if (handle.memoryUsage()) |mem| {
                                terminal_memory_bytes += mem.resident_bytes;
                                compressed_pages += mem.compressed_pages;
                            }
                        }
                    }
                }
            }
            if (active_window.focused_pane) |pane_id| {
                if (active_window.panes.get(pane_id)) |pane| {
                    if (pane.handle) |handle| {
                        pane_title = handle.title(&pane_title_buf);
                        const st = handle.programStatus();
                        if (st.active) {
                            program_status_text = formatProgramStatus(st, &status_buf);
                        }
                    }
                }
            }
        }
        const search_summary = if (options.copy) |copy|
            if (copy.state.search) |*search| search.summary() else pane_mod.SearchSummary{}
        else
            pane_mod.SearchSummary{};
        const modal_size: compositor.ModalSize = .{
            .width = compositor.modalWidth(options.config.modal_width.resolve(size.columns, config_mod.Config.min_modal_width), size.columns),
            .height = if (options.config.modal_height) |height| height.resolve(size.rows, config_mod.Config.min_modal_height) else null,
        };
        var overlay: ?compositor.Overlay = if (rename) |name|
            .{ .rename = name }
        else if (scroll_status) |status|
            .{ .scroll = .{
                .offset = status.offset,
                .maximum = status.maximum,
                .cursor = options.copy.?.cursor,
                .search_query = options.copy.?.state.query(),
                .search_editing = options.copy.?.state.search_editing,
                .search_matches = search_summary.total_matches,
                .search_selected = search_summary.selected_index,
                .bindings = try hints.format(options.config, .copy),
            } }
        else if (options.picker) |value|
            .{ .picker = try picker_render.view(session, size, ui_view.sidebar_width, value, modal_size, try hints.format(options.config, .picker)) }
        else if (options.session_details)
            .{ .session_details = .{
                .size = modal_size,
                .active_window = session.active_window,
                .active_name = active_window.nameSlice(),
                .window_count = session.openCount(),
                .pane_count = active_window.panes.count(),
                .terminal_memory_bytes = terminal_memory_bytes,
                .compressed_pages = compressed_pages,
                .pane_title = pane_title,
                .program_status = program_status_text,
                .bindings = try hints.format(options.config, .details),
                .prefix = try config_mod.formatKey(options.config.prefix, &prefix),
                .diagnostics = ui_view.diagnostics,
            } }
        else
            null;
        if (overlay == null and ui_view.labels != null) {
            const window = session.active();
            var label_count: usize = 0;
            for (ui_view.labels.?.slice()) |label| {
                const pane = window.panes.get(label.pane) orelse continue;
                const rect = window.visibleRect(label.pane, pane.rect) orelse continue;
                label_items[label_count] = .{ .key = label.key, .rect = rect, .focused = label.pane == window.focused_pane };
                label_count += 1;
            }
            const items = label_items[0..label_count];
            overlay = .{ .pane_labels = .{
                .items = items,
                .position = options.config.pane_label_position,
                .height = modal_size.height,
                .map = if (window.zoomed or label_count == window.paneCount())
                    pane_label.Map.init(items, modal_size.width, modal_size.height orelse size.rows)
                else
                    null,
            } };
        }
        if (overlay == null) {
            if (ui_view.notice) |notice| overlay = .{ .notice = notice };
        }
        self.damage.clear();
        self.damage.merge(&self.overlay_damage);
        self.overlay_damage.clear();
        const bounds = paneBounds(session, size, ui_view.sidebar_width, null);
        var sidebar_items: [session_mod.MaxWindows]compositor.SidebarItem = undefined;
        const sidebar: ?compositor.SidebarView = if (bounds.x == 0 or active_window.zoomed) null else view: {
            var count: usize = 0;
            while (session.orderedId(count)) |id| : (count += 1) {
                const window = &session.windows[id].?;
                sidebar_items[count] = .{
                    .values = .{
                        .window_index = id,
                        .window_name = window.nameSlice(),
                        .pane_count = @intCast(window.paneCount()),
                        .active_pane_id = window.focused_pane,
                    },
                    .selected = id == session.active_window,
                    .activity = window.activity(),
                };
            }
            break :view .{
                .rect = .{ .x = 0, .y = 0, .width = bounds.x, .height = bounds.height },
                .items = sidebar_items[0..count],
                .format = &options.config.sidebar_format,
                .last_snapshotted_at = ui_view.last_snapshotted_at,
            };
        };
        if (self.sidebar_dirty) {
            if (sidebar) |view| self.damage.markRange(view.rect.y, view.rect.height);
            self.sidebar_dirty = false;
        }
        try compositor.compose(session.active(), self.separators.items, options.separator_color, options.modal_theme, sidebar, overlay, &self.desired, &self.damage, &self.overlay_damage, full, now_ms);
        const previous_images = self.images;
        const same_geometry = std.meta.eql(self.image_geometry, @as(?Size, size));
        const scene = try compositor.composeImages(session.active(), size, &self.overlay_damage, if (same_geometry) &previous_images else &.{}, now_ms);
        const erase_screen = full and !scene.retainsPlacements();
        self.render_bytes.clearRetainingCapacity();
        self.render_start = 0;
        errdefer self.render_bytes.clearRetainingCapacity();
        // Wrap outer presentation transactions in DEC synchronized output
        // (mode 2026) so capable terminals commit cell diffs and cursor
        // updates atomically without flicker. Terminals that do not support
        // private mode 2026 safely ignore it.
        try self.render_bytes.appendSlice(allocator, "\x1b[?2026h");
        if (full) {
            try ansi.fullRedraw(allocator, &self.desired, &self.render_bytes, if (erase_screen) .clear_screen else .preserve_images);
        } else try ansi.presentDamaged(allocator, &self.presented, &self.desired, &self.damage, &self.render_bytes);
        const next_images = try kitty_output.append(allocator, &self.render_bytes, previous_images, &scene, size, erase_screen or !same_geometry);
        const name_bytes = @max(window_mod.NameMax, @sizeOf(@FieldType(journal.Event.Detail.Name, "bytes")));
        var title_text: [text_fmt.Format.maxExpandedBytes(name_bytes)]u8 = undefined;
        const title = ansi.Title.fromText(try options.config.terminal_title_format.expand(.{
            .window_index = session.active_window,
            .window_name = active_window.nameSlice(),
            .session_name = session.nameSlice(),
        }, &title_text));
        const unchanged_title = if (self.title) |previous| std.mem.eql(u8, previous.slice(), title.slice()) else false;
        if (!unchanged_title) {
            try title.append(allocator, &self.render_bytes);
        }
        if (rename) |name| {
            var sequence: [48]u8 = undefined;
            const bytes = try std.fmt.bufPrint(&sequence, "\x1b[2 q\x1b[?25h\x1b[{d};{d}H", .{
                self.desired.height,
                compositor.renameCursorX(name.len, self.desired.width) + 1,
            });
            try self.render_bytes.appendSlice(allocator, bytes);
        } else if (if (overlay) |value| value.hidesCursor() else false) {
            try self.render_bytes.appendSlice(allocator, "\x1b[?25l");
        } else try queueCursor(allocator, active_window, &self.render_bytes);
        const enable_paste = ui_view.enable_paste;
        if (enable_paste != self.bracketed_paste_enabled) {
            try self.render_bytes.appendSlice(allocator, if (enable_paste) bracketed_paste.enable else bracketed_paste.disable);
        }
        try self.render_bytes.appendSlice(allocator, "\x1b[?2026l");
        if (ui_view.bell) try self.render_bytes.append(allocator, 0x07);
        try self.presented.copyDamagedFrom(&self.desired, &self.damage);
        self.title = title;
        self.bracketed_paste_enabled = enable_paste;
        self.images = next_images;
        self.image_geometry = size;
    }
};

pub const RenderOptions = struct {
    separator_color: u8,
    modal_theme: compositor.ModalTheme,
    /// Repaint every cell instead of only damaged rows.
    full: bool,
    rename: ?[]const u8 = null,
    copy: ?struct { state: *const copy_mode.State, cursor: ?compositor.CopyCursor } = null,
    picker: ?modal.PickerMode = null,
    session_details: bool = false,
    config: *const config_mod.Config,

    pub fn fromConfig(config: *const config_mod.Config, full: bool) RenderOptions {
        return .{
            .separator_color = config.pane_active_border,
            .config = config,
            .modal_theme = .{
                .foreground = config.modal_foreground,
                .background = config.modal_background,
                .border = config.modal_border,
                .accent = config.modal_accent,
            },
            .full = full,
        };
    }
};

/// Already-selected transient UI and attachment effects; the renderer never
/// mutates input state or reads the clock.
pub const View = struct {
    sidebar_width: ?u16 = null,
    last_snapshotted_at: i64 = 0,
    labels: ?*const modal.Labels = null,
    notice: ?[]const u8 = null,
    diagnostics: ?compositor.DiagnosticsView = null,
    enable_paste: bool = false,
    bell: bool = false,
};

const HintBuffer = struct {
    const picker = [_]config_mod.Action{ .picker_select, .picker_cancel, .picker_next, .picker_previous };
    const copy = [_]config_mod.Action{ .scroll_cancel, .scroll_select, .scroll_yank };
    const details = config_mod.Action.help_actions;
    const capacity = @max(picker.len, copy.len, details.len);
    names: [capacity][48]u8 = undefined, // Four aliases plus separators.
    hints: [capacity]compositor.BindingHint = undefined,

    fn format(self: *HintBuffer, config: *const config_mod.Config, mode: enum { picker, copy, details }) ![]const compositor.BindingHint {
        const actions: []const config_mod.Action = switch (mode) {
            .picker => &picker,
            .copy => &copy,
            .details => &details,
        };
        for (actions, 0..) |action, i| {
            const keys = if (mode == .details) try config.formatBinding(action, &self.names[i]) else try config.hintKey(action, &self.names[i]);
            self.hints[i] = .{ .keys = keys, .label = action.label() };
        }
        return self.hints[0..actions.len];
    }
};

const PickerRender = struct {
    items: [@max(session_mod.MaxWindows, paste_history.capacity, layout.Preset.all.len)]compositor.PickerItem = undefined,
    paste_previews: [paste_history.capacity][paste_history.preview_bytes]u8 = undefined,
    layout_labels: [max_pane_labels]compositor.PaneLabel = undefined,

    fn view(self: *PickerRender, session: *session_mod.Session, geometry: Size, sidebar_width: ?u16, mode: modal.PickerMode, size: compositor.ModalSize, bindings: []const compositor.BindingHint) !compositor.PickerView {
        var result: compositor.PickerView = .{ .size = size, .bindings = bindings, .items = &.{} };
        switch (mode) {
            .windows => |picker| {
                result.query = picker.query.items;
                for (picker.matches[0..picker.match_count], 0..) |id, index| {
                    const window = if (session.windows[id]) |*window| window else continue;
                    self.items[result.items.len] = .{
                        .id = id,
                        .name = window.nameSlice(),
                        .selected = index == picker.selected,
                        .activity = window.activity(),
                        .parent_name = if (window.delegation) |*link| session.windows[link.parent_window].?.nameSlice() else null,
                    };
                    result.items = self.items[0 .. result.items.len + 1];
                }
            },
            .pastes => |selected| {
                const entries = session.paste_history.items();
                result.title = "Paste history";
                result.empty = "No saved pastes";
                for (entries, 0..) |entry, index| {
                    self.items[index] = .{ .name = paste_history.preview(entry, &self.paste_previews[index]), .selected = index == selected };
                }
                result.items = self.items[0..entries.len];
            },
            .layouts => |selected| {
                result.empty = "Split a pane to choose a layout";
                result.preview = &.{};
                if (session.active().paneCount() > 1) {
                    for (layout.Preset.all, 0..) |preset, index| {
                        self.items[index] = .{ .name = preset.label(), .selected = index == selected };
                    }
                    result.items = self.items[0..layout.Preset.all.len];
                    if (try layoutPreview(session, geometry, sidebar_width, layout.Preset.all[selected], &self.layout_labels)) |labels| {
                        result.preview = labels;
                    } else {
                        result.status = "Layout does not fit this terminal";
                    }
                }
            },
        }
        return result;
    }
};

pub fn layoutPreview(session: *session_mod.Session, size: Size, sidebar_width: ?u16, preset: layout.Preset, out: *[max_pane_labels]compositor.PaneLabel) !?[]const compositor.PaneLabel {
    const window = session.active();
    var tree = try preset.arrange(&window.tree, session.allocator);
    defer tree.deinit();
    const bounds = paneBounds(session, size, sidebar_width, &tree);
    if (!tree.fits(bounds)) return null;
    if (window.paneCount() > out.len) return out[0..0];
    var rects: std.AutoHashMapUnmanaged(layout.PaneId, layout.Rect) = .empty;
    defer rects.deinit(session.allocator);
    var separators: std.ArrayListUnmanaged(layout.Separator) = .empty;
    defer separators.deinit(session.allocator);
    try tree.assignRects(bounds, &rects, &separators);
    var ids: [max_pane_labels]layout.PaneId = undefined;
    const panes = tree.panesInLayoutOrder(&ids);
    for (panes, 0..) |id, i| out[i] = .{ .key = pane_label.keys[i], .rect = rects.get(id).?, .focused = window.focused_pane == id };
    return out[0..panes.len];
}

pub fn paneBounds(session: *const session_mod.Session, size: Size, sidebar_width: ?u16, candidate: ?*const layout.Tree) layout.Rect {
    const min_pane_width = 40;
    const full = layout.Rect{ .x = 0, .y = 0, .width = size.columns, .height = size.rows };
    const rail_width = sidebar_width orelse return full;
    if (rail_width > size.columns -| min_pane_width) return full;
    var reduced = full;
    reduced.x = rail_width;
    reduced.width -= rail_width;
    for (&session.windows, 0..) |*entry, id| {
        if (entry.*) |*window| {
            const tree = if (id == session.active_window) candidate orelse &window.tree else &window.tree;
            if (!tree.fits(reduced)) return full;
        }
    }
    return reduced;
}

pub fn copyCursor(window: *const window_mod.Window, cursor: pane_mod.Point) ?compositor.CopyCursor {
    const rect = window.focusedRect() orelse return null;
    if (cursor.x >= rect.width or cursor.y >= rect.height) return null;
    return .{ .x = @intCast(rect.x + cursor.x), .y = @intCast(rect.y + cursor.y) };
}

test "presentation coalesces dirty frames until both cadence and output allow rendering" {
    const allocator = std.testing.allocator;
    var presentation = try Presentation.init(allocator, .{ .columns = 8, .rows = 2 });
    defer presentation.deinit(allocator);
    presentation.invalidate(true, true, false);
    try std.testing.expect(presentation.due(true, 1));
    presentation.markPresented(10);
    presentation.invalidate(true, true, false);
    try std.testing.expect(!presentation.due(true, 17));
    try std.testing.expectEqual(@as(u64, 1), presentation.pollDelay(17));
    try std.testing.expect(presentation.due(true, 18));

    try presentation.render_bytes.appendSlice(allocator, "frame");
    try std.testing.expect(!presentation.due(true, 18));
    var probe: terminal_appearance.Probe = .{};
    try presentation.queueOutputChunk(allocator, &probe, 18);
    try std.testing.expect(!presentation.transactionPending());
    try std.testing.expect(!presentation.due(true, 18));
    presentation.output.bytes.clearRetainingCapacity();
    try std.testing.expect(presentation.due(true, 18));
    presentation.invalidate(false, true, false);
    try std.testing.expect(!presentation.frame_dirty);
}

fn formatProgramStatus(status: pane_mod.ProgramStatus, buf: []u8) ?[]const u8 {
    var writer = std.Io.Writer.fixed(buf);
    writer.writeAll(status.stateLabel()) catch return null;
    if (status.app_len != 0) writer.print(" ({s})", .{status.appSlice()}) catch return null;
    if (status.progress >= 0) writer.print(" {d}%", .{status.progress}) catch return null;
    if (status.message_len != 0) writer.print(": {s}", .{status.messageSlice()}) catch return null;
    return writer.buffered();
}

fn decscusrCode(cursor: pane_mod.Cursor) u8 {
    return switch (cursor.shape) {
        .block, .hollow_block => if (cursor.blinking) 1 else 2,
        .underline => if (cursor.blinking) 3 else 4,
        .bar => if (cursor.blinking) 5 else 6,
    };
}

fn queueCursor(allocator: std.mem.Allocator, window: *const window_mod.Window, output: *ansi.Buffer) !void {
    const pane = window.panes.get(window.focused_pane orelse return) orelse return;
    const handle = pane.handle orelse return;
    const cursor = handle.cursor() orelse return;
    const rect = window.focusedRect() orelse return;
    if (!cursor.visible or rect.width == 0 or rect.height == 0) {
        try output.appendSlice(allocator, "\x1b[?25l");
        return;
    }
    const x = rect.x + @min(cursor.x, rect.width - 1);
    const y = rect.y + @min(cursor.y, rect.height - 1);
    var sequence: [64]u8 = undefined;
    const bytes = try std.fmt.bufPrint(&sequence, "\x1b[{d} q\x1b[?25h\x1b[{d};{d}H", .{ decscusrCode(cursor), y + 1, x + 1 });
    try output.appendSlice(allocator, bytes);
}
