const std = @import("std");
const frame = @import("frame.zig");
const layout = @import("layout.zig");

const c = @import("c");

/// A configurable input binding. A binding may have up to four equivalent
/// keys, which lets defaults retain terminal-compatible aliases (such as CR
/// and LF) without making any of them implicit.
pub const Binding = struct {
    keys: [4]u8 = .{ 0, 0, 0, 0 },
    len: u8 = 0,

    pub fn init(comptime values: []const u8) Binding {
        if (values.len > 4) @compileError("a yam binding supports at most four keys");
        var binding = Binding{};
        for (values, 0..) |value, index| binding.keys[index] = value;
        binding.len = values.len;
        return binding;
    }

    pub fn matches(self: Binding, byte: u8) bool {
        for (self.keys[0..self.len]) |key| if (key == byte) return true;
        return false;
    }
};

pub const Action = enum(u8) {
    detach,
    new_window,
    next_window,
    previous_window,
    rename_window,
    picker,
    toggle_sidebar,
    session_details,
    session_snapshot,
    pane_labels,
    scroll_mode,
    paste,
    paste_history,
    layout_picker,
    split_vertical,
    split_horizontal,
    toggle_zoom,
    focus_next,
    focus_left,
    focus_down,
    focus_up,
    focus_right,
    close_pane,
    resize_left,
    resize_down,
    resize_up,
    resize_right,
    pane_label_cancel,
    picker_cancel,
    picker_select,
    picker_backspace,
    picker_next,
    picker_previous,
    rename_accept,
    rename_cancel,
    rename_backspace,
    scroll_half_up,
    scroll_half_down,
    scroll_page_up,
    scroll_page_down,
    scroll_up,
    scroll_down,
    scroll_left,
    scroll_right,
    scroll_line_start,
    scroll_line_end,
    scroll_word_forward,
    scroll_word_forward_full,
    scroll_word_backward,
    scroll_word_backward_full,
    scroll_word_end,
    scroll_word_end_full,
    scroll_history_top,
    scroll_history_bottom,
    scroll_select,
    scroll_select_line,
    scroll_select_rectangle,
    scroll_select_swap,
    scroll_clear_selection,
    scroll_yank,
    scroll_cancel,
    _count,

    pub const count: usize = @backingInt(Action._count);
    /// Actions displayed by the session-details modal. Their names and current
    /// bindings come from this registry, never a separately maintained help string.
    pub const help_actions = [_]Action{ .session_details, .picker, .toggle_sidebar, .pane_labels, .paste_history, .layout_picker, .toggle_zoom, .detach, .scroll_mode, .new_window, .session_snapshot };

    const config_names = [_][]const u8{
        "detach",
        "new-window",
        "next-window",
        "previous-window",
        "rename-window",
        "picker",
        "toggle-sidebar",
        "session-details",
        "session-snapshot",
        "pane-labels",
        "scroll-mode",
        "paste",
        "paste-history",
        "layout-picker",
        "split-vertical",
        "split-horizontal",
        "toggle-zoom",
        "focus-next",
        "focus-left",
        "focus-down",
        "focus-up",
        "focus-right",
        "close-pane",
        "resize-left",
        "resize-down",
        "resize-up",
        "resize-right",
        "pane-label-cancel",
        "picker-cancel",
        "picker-select",
        "picker-backspace",
        "picker-next",
        "picker-previous",
        "rename-accept",
        "rename-cancel",
        "rename-backspace",
        "scroll-half-up",
        "scroll-half-down",
        "scroll-page-up",
        "scroll-page-down",
        "scroll-up",
        "scroll-down",
        "scroll-left",
        "scroll-right",
        "scroll-line-start",
        "scroll-line-end",
        "scroll-word-forward",
        "scroll-word-forward-full",
        "scroll-word-backward",
        "scroll-word-backward-full",
        "scroll-word-end",
        "scroll-word-end-full",
        "scroll-history-top",
        "scroll-history-bottom",
        "scroll-select",
        "scroll-select-line",
        "scroll-select-rectangle",
        "scroll-select-swap",
        "scroll-clear-selection",
        "scroll-yank",
        "scroll-cancel",
    };

    pub fn configName(self: Action) []const u8 {
        return config_names[@backingInt(self)];
    }

    pub fn label(self: Action) []const u8 {
        return switch (self) {
            .session_details => "close help",
            .picker_select => "select",
            .picker_cancel => "close",
            .picker_next => "next",
            .picker_previous => "previous",
            .scroll_select => "select",
            .scroll_yank => "copy",
            .scroll_cancel => "exit",
            .session_snapshot => "save session snapshot",
            .picker => "window picker",
            .paste_history => "paste history",
            .layout_picker => "layout picker",
            .toggle_sidebar => "toggle window sidebar",
            .toggle_zoom => "toggle pane zoom",
            .pane_labels => "pane map",
            .detach => "detach",
            .scroll_mode => "copy mode",
            .new_window => "new window",
            else => self.configName(),
        };
    }

    pub fn defaultBinding(self: Action) Binding {
        return switch (self) {
            .detach => Binding.init(&.{'d'}),
            .new_window => Binding.init(&.{'c'}),
            .next_window => Binding.init(&.{'n'}),
            .previous_window => Binding.init(&.{'p'}),
            .rename_window => Binding.init(&.{','}),
            .picker => Binding.init(&.{'w'}),
            .toggle_sidebar => Binding.init(&.{'t'}),
            .session_details => Binding.init(&.{'?'}),
            .session_snapshot => Binding.init(&.{'S'}),
            .pane_labels => Binding.init(&.{'q'}),
            .scroll_mode => Binding.init(&.{'['}),
            .paste => Binding.init(&.{']'}),
            .paste_history => Binding.init(&.{'='}),
            .layout_picker => Binding.init(&.{' '}),
            .split_vertical => Binding.init(&.{'v'}),
            .split_horizontal => Binding.init(&.{'s'}),
            .toggle_zoom => Binding.init(&.{'z'}),
            .focus_next => Binding.init(&.{'o'}),
            .focus_left => Binding.init(&.{'h'}),
            .focus_down => Binding.init(&.{'j'}),
            .focus_up => Binding.init(&.{'k'}),
            .focus_right => Binding.init(&.{'l'}),
            .close_pane => Binding.init(&.{'x'}),
            .resize_left => Binding.init(&.{'H'}),
            .resize_down => Binding.init(&.{'J'}),
            .resize_up => Binding.init(&.{'K'}),
            .resize_right => Binding.init(&.{'L'}),
            .pane_label_cancel => Binding.init(&.{0x1b}),
            .picker_cancel => Binding.init(&.{ 'q', 0x1b, 0x07 }),
            .picker_select => Binding.init(&.{ '\r', '\n' }),
            .picker_backspace => Binding.init(&.{ 0x08, 0x7f }),
            .picker_next => Binding.init(&.{0x0e}),
            .picker_previous => Binding.init(&.{0x10}),
            .rename_accept => Binding.init(&.{ '\r', '\n' }),
            .rename_cancel => Binding.init(&.{ 0x1b, 0x03 }),
            .rename_backspace => Binding.init(&.{ 0x08, 0x7f }),
            .scroll_half_up => Binding.init(&.{0x15}),
            .scroll_half_down => Binding.init(&.{0x04}),
            .scroll_page_up => Binding.init(&.{0x02}),
            .scroll_page_down => Binding.init(&.{0x06}),
            .scroll_up => Binding.init(&.{'k'}),
            .scroll_down => Binding.init(&.{'j'}),
            .scroll_left => Binding.init(&.{'h'}),
            .scroll_right => Binding.init(&.{'l'}),
            .scroll_line_start => Binding.init(&.{'0'}),
            .scroll_line_end => Binding.init(&.{'$'}),
            .scroll_word_forward => Binding.init(&.{'w'}),
            .scroll_word_forward_full => Binding.init(&.{'W'}),
            .scroll_word_backward => Binding.init(&.{'b'}),
            .scroll_word_backward_full => Binding.init(&.{'B'}),
            .scroll_word_end => Binding.init(&.{'e'}),
            .scroll_word_end_full => Binding.init(&.{'E'}),
            .scroll_history_top => Binding.init(&.{'g'}),
            .scroll_history_bottom => Binding.init(&.{'G'}),
            .scroll_select => Binding.init(&.{ 'v', ' ' }),
            .scroll_select_line => Binding.init(&.{'V'}),
            .scroll_select_rectangle => Binding.init(&.{0x16}),
            .scroll_select_swap => Binding.init(&.{'o'}),
            .scroll_clear_selection => Binding.init(&.{0x1b}),
            .scroll_yank => Binding.init(&.{'y'}),
            .scroll_cancel => Binding.init(&.{'q'}),
            ._count => unreachable,
        };
    }

    pub fn fromConfigName(name: []const u8) ?Action {
        inline for (0..count) |index| {
            const action: Action = @fromBackingInt(@intCast(index));
            if (std.mem.eql(u8, name, action.configName())) return action;
        }
        return null;
    }
};

fn defaultBindings() [Action.count]Binding {
    var result: [Action.count]Binding = undefined;
    inline for (0..Action.count) |index| result[index] = (@as(Action, @fromBackingInt(@intCast(index)))).defaultBinding();
    return result;
}

pub const SpawnBinding = struct {
    key: Binding,
    direction: layout.SplitDirection,
    command: [Config.MaxLaunchText + 1]u8 = @splat(0),
    command_len: u8 = 0,
    cwd: [Config.MaxLaunchText + 1]u8 = @splat(0),
    cwd_len: u8 = 0,

    pub fn matches(self: *const SpawnBinding, byte: u8) bool {
        return self.key.matches(byte);
    }

    pub fn commandPtr(self: *const SpawnBinding) [*:0]const u8 {
        return self.command[0..self.command_len :0].ptr;
    }

    pub fn commandSlice(self: *const SpawnBinding) []const u8 {
        return self.command[0..self.command_len];
    }

    pub fn cwdPtr(self: *const SpawnBinding) ?[*:0]const u8 {
        return if (self.cwd_len == 0) null else self.cwd[0..self.cwd_len :0].ptr;
    }
};

const text_fmt = @import("text_format.zig");
const pane_label = @import("pane_label.zig");

pub const ModalDimension = union(enum) {
    cells: u16,
    percent: u8,

    const max_cells = 256;

    fn parse(value: []const u8, min_cells: u16) ?ModalDimension {
        if (std.mem.endsWith(u8, value, "%")) {
            const percent = std.fmt.parseInt(u8, value[0 .. value.len - 1], 10) catch return null;
            if (percent < 1 or percent > 100) return null;
            return .{ .percent = percent };
        }
        const cells = std.fmt.parseInt(u16, value, 10) catch return null;
        if (cells < min_cells or cells > max_cells) return null;
        return .{ .cells = cells };
    }

    pub fn resolve(self: ModalDimension, total: u16, min_cells: u16) usize {
        const requested = switch (self) {
            .cells => |cells| cells,
            .percent => |percent| @as(u32, total) * percent / 100,
        };
        return @min(total, @max(min_cells, requested));
    }
};

pub const CommandNotification = struct {
    /// A positive duration opts in; no separate enable flag is needed.
    min_duration_ms: u32 = 0,
    failures_only: bool = false,
};

pub const Config = struct {
    pub const MaxLaunchText = 255;
    pub const MaxSpawnBindings = 16;
    pub const default_sidebar_width: u16 = 28;
    pub const default_modal_width: u16 = 63;
    pub const default_modal_height: u16 = 13;
    pub const min_modal_width: u16 = 20;
    pub const min_modal_height: u16 = 8;
    pub const default_pane_resize_step: u16 = 5;

    prefix: u8 = 0x01,
    default_shell: [MaxLaunchText + 1]u8 = @splat(0),
    default_shell_len: u8 = 0,
    default_command: [MaxLaunchText + 1]u8 = @splat(0),
    default_command_len: u8 = 0,
    spawn_bindings: [MaxSpawnBindings]SpawnBinding = undefined,
    spawn_binding_len: u8 = 0,
    pane_border: u8 = 238,
    pane_active_border: u8 = 238,
    modal_width: ModalDimension = .{ .cells = default_modal_width },
    modal_height: ?ModalDimension = .{ .cells = default_modal_height },
    modal_foreground: frame.Color = .default,
    modal_background: frame.Color = .default,
    modal_border: frame.Color = .default,
    modal_accent: frame.Color = .default,
    sidebar_format: text_fmt.Format = text_fmt.default_sidebar,
    sidebar_width: u16 = default_sidebar_width,
    terminal_title_format: text_fmt.Format = text_fmt.default_title,
    pane_resize_step: u16 = default_pane_resize_step,
    pane_label_position: pane_label.Position = pane_label.default_position,
    command_notification: CommandNotification = .{},

    bindings: [Action.count]Binding = defaultBindings(),

    /// Falls back to the invoking process's SHELL when unset.
    pub fn shell(self: *const Config, fallback: [*:0]const u8) [*:0]const u8 {
        return if (self.default_shell_len == 0) fallback else self.default_shell[0..self.default_shell_len :0].ptr;
    }

    pub fn command(self: *const Config) ?[*:0]const u8 {
        return if (self.default_command_len == 0) null else self.default_command[0..self.default_command_len :0].ptr;
    }

    pub fn binding(self: *const Config, action: Action) Binding {
        return self.bindings[@backingInt(action)];
    }

    pub fn matches(self: *const Config, action: Action, byte: u8) bool {
        return self.binding(action).matches(byte);
    }

    /// Compact hints show one configured key; prefer Escape for closing the picker.
    pub fn hintKey(self: *const Config, action: Action, buffer: []u8) ![]const u8 {
        const selected = self.binding(action);
        if (selected.len == 0) return "-";
        const key = if (action == .picker_cancel and selected.matches(0x1b)) @as(u8, 0x1b) else selected.keys[0];
        return formatKey(key, buffer);
    }

    /// Formats all aliases as user-facing names, e.g. `enter, ctrl-j`.
    pub fn formatBinding(self: *const Config, action: Action, buffer: []u8) ![]const u8 {
        var writer = std.Io.Writer.fixed(buffer);
        const selected = self.binding(action);
        for (selected.keys[0..selected.len], 0..) |key, index| {
            if (index != 0) try writer.writeAll(", ");
            var name: [10]u8 = undefined;
            try writer.writeAll(try formatKey(key, &name));
        }
        return writer.buffered();
    }

    pub fn spawnBinding(self: *const Config, byte: u8) ?*const SpawnBinding {
        for (self.spawn_bindings[0..self.spawn_binding_len]) |*spawn| if (spawn.matches(byte)) return spawn;
        return null;
    }
};

pub fn load() Config {
    var config: Config = .{};
    var path_buffer: [4096]u8 = undefined;
    const path = configPath(&path_buffer) orelse return config;
    const file = c.fopen(path.ptr, "r") orelse return config;
    defer _ = c.fclose(file);
    var line_buffer: [512]u8 = undefined;
    while (c.fgets(&line_buffer, line_buffer.len, file) != null) {
        parseLine(&config, std.mem.sliceTo(&line_buffer, 0));
    }
    return config;
}

/// Creates the default configuration once. Existing user configuration is
/// never replaced.
pub fn initialize() !void {
    var base_buffer: [4096]u8 = undefined;
    const base = configBaseDirectory(&base_buffer) orelse return error.ConfigPathUnavailable;
    try ensureDirectory(base.ptr);
    var directory_buffer: [4096]u8 = undefined;
    const directory = configDirectory(&directory_buffer) orelse return error.ConfigPathUnavailable;
    try ensureDirectory(directory.ptr);
    var path_buffer: [4096]u8 = undefined;
    const path = configPath(&path_buffer) orelse return error.ConfigPathUnavailable;
    if (c.access(path.ptr, c.F_OK) == 0) return error.ConfigAlreadyExists;
    const fd = c.open(path.ptr, c.O_WRONLY | c.O_CREAT | c.O_EXCL, c.S_IRUSR | c.S_IWUSR);
    if (fd < 0) return error.ConfigCreateFailed;
    defer _ = c.close(fd);
    try writeAll(fd, DefaultFile);
}

pub fn readCurrent(destination: []u8) ![]const u8 {
    var path_buffer: [4096]u8 = undefined;
    const path = configPath(&path_buffer) orelse return error.ConfigPathUnavailable;
    const fd = c.open(path.ptr, c.O_RDONLY);
    if (fd < 0) return error.ConfigNotFound;
    defer _ = c.close(fd);
    const count = c.read(fd, destination.ptr, destination.len);
    if (count < 0) return error.ConfigReadFailed;
    if (@as(usize, @intCast(count)) == destination.len) return error.ConfigTooLarge;
    return destination[0..@intCast(count)];
}

fn configPath(buffer: []u8) ?[:0]const u8 {
    if (c.getenv("XDG_CONFIG_HOME")) |raw| {
        const home = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
        if (home.len != 0) return std.fmt.bufPrintSentinel(buffer, "{s}/yam/config", .{home}, 0) catch null;
    }
    if (c.getenv("HOME")) |raw| {
        const home = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
        if (home.len != 0) return std.fmt.bufPrintSentinel(buffer, "{s}/.config/yam/config", .{home}, 0) catch null;
    }
    return null;
}

fn configBaseDirectory(buffer: []u8) ?[:0]const u8 {
    if (c.getenv("XDG_CONFIG_HOME")) |raw| {
        const home = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
        if (home.len != 0) return std.fmt.bufPrintSentinel(buffer, "{s}", .{home}, 0) catch null;
    }
    if (c.getenv("HOME")) |raw| {
        const home = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
        if (home.len != 0) return std.fmt.bufPrintSentinel(buffer, "{s}/.config", .{home}, 0) catch null;
    }
    return null;
}

fn configDirectory(buffer: []u8) ?[:0]const u8 {
    if (c.getenv("XDG_CONFIG_HOME")) |raw| {
        const home = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
        if (home.len != 0) return std.fmt.bufPrintSentinel(buffer, "{s}/yam", .{home}, 0) catch null;
    }
    if (c.getenv("HOME")) |raw| {
        const home = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
        if (home.len != 0) return std.fmt.bufPrintSentinel(buffer, "{s}/.config/yam", .{home}, 0) catch null;
    }
    return null;
}

fn ensureDirectory(path: [*:0]const u8) !void {
    if (c.access(path, c.F_OK) == 0) return;
    if (c.mkdir(path, c.S_IRWXU) != 0) return error.ConfigDirectoryCreateFailed;
}

fn writeAll(fd: c_int, bytes: []const u8) !void {
    var remaining = bytes;
    while (remaining.len != 0) {
        const count = c.write(fd, remaining.ptr, remaining.len);
        if (count <= 0) return error.ConfigWriteFailed;
        remaining = remaining[@intCast(count)..];
    }
}

pub const DefaultFile =
    \\# yam configuration
    \\prefix = ctrl-a
    \\# default-shell =
    \\# default-command =
    \\
    \\# Window sidebar text fields: window_index, window_name, pane_count, active_pane_id.
    \\sidebar-format =
++ " " ++ text_fmt.sidebar_source ++ std.fmt.comptimePrint(
    "\nsidebar-width = {d}\nmodal-width = {d}\nmodal-height = {d}\npane-resize-step = {d}\npane-label-position = {s}\nterminal-title-format = {s}\n\n",
    .{ Config.default_sidebar_width, Config.default_modal_width, Config.default_modal_height, Config.default_pane_resize_step, @tagName(pane_label.default_position), text_fmt.title_source },
) ++
    \\# Command completion desktop notifications (OSC 133); 0 disables.
++ std.fmt.comptimePrint(
    "\ncommand-notify-min-duration-ms = {d}\ncommand-notify-failures-only = {}\n\n",
    .{ (CommandNotification{}).min_duration_ms, (CommandNotification{}).failures_only },
) ++
    \\# Prefix bindings may create a split pane with a command. These entries are
    \\# repeatable; `cwd=` is optional and must be an absolute path.
    \\# bind-spawn-pane = d : vertical : ssh devbox
    \\
    \\# theme
    \\theme-pane-border = colour238
    \\theme-pane-active-border = colour238
    \\theme-modal-foreground = default
    \\theme-modal-background = default
    \\theme-modal-border = default
    \\theme-modal-accent = default
    \\
    \\# Prefix commands
    \\bind-detach = d
    \\bind-new-window = c
    \\bind-next-window = n
    \\bind-previous-window = p
    \\bind-rename-window = ,
    \\bind-picker = w
    \\bind-toggle-sidebar = t
    \\bind-session-details = ?
    \\bind-session-snapshot = S
    \\bind-pane-labels = q
    \\bind-scroll-mode = [
    \\bind-paste = ]
    \\bind-paste-history = =
    \\bind-layout-picker = space
    \\bind-split-vertical = v
    \\bind-split-horizontal = s
    \\bind-toggle-zoom = z
    \\bind-focus-next = o
    \\bind-focus-left = h
    \\bind-focus-down = j
    \\bind-focus-up = k
    \\bind-focus-right = l
    \\bind-close-pane = x
    \\bind-resize-left = H
    \\bind-resize-down = J
    \\bind-resize-up = K
    \\bind-resize-right = L
    \\
    \\# Modal bindings
    \\bind-pane-label-cancel = escape
    \\bind-picker-cancel = q, escape, ctrl-g
    \\bind-picker-select = enter
    \\bind-picker-backspace = backspace, delete
    \\bind-picker-next = ctrl-n
    \\bind-picker-previous = ctrl-p
    \\bind-rename-accept = enter
    \\bind-rename-cancel = escape, ctrl-c
    \\bind-rename-backspace = backspace, delete
    \\bind-scroll-half-up = ctrl-u
    \\bind-scroll-half-down = ctrl-d
    \\bind-scroll-page-up = ctrl-b
    \\bind-scroll-page-down = ctrl-f
    \\bind-scroll-up = k
    \\bind-scroll-down = j
    \\bind-scroll-left = h
    \\bind-scroll-right = l
    \\bind-scroll-line-start = 0
    \\bind-scroll-line-end = $
    \\bind-scroll-word-forward = w
    \\bind-scroll-word-forward-full = W
    \\bind-scroll-word-backward = b
    \\bind-scroll-word-backward-full = B
    \\bind-scroll-word-end = e
    \\bind-scroll-word-end-full = E
    \\bind-scroll-history-top = g
    \\bind-scroll-history-bottom = G
    \\bind-scroll-select = v, space
    \\bind-scroll-select-line = V
    \\bind-scroll-select-rectangle = ctrl-v
    \\bind-scroll-select-swap = o
    \\bind-scroll-clear-selection = escape
    \\bind-scroll-yank = y
    \\bind-scroll-cancel = q
;

pub fn parseLine(config: *Config, raw_line: []const u8) void {
    const uncommented = if (commentStart(raw_line)) |index| raw_line[0..index] else raw_line;
    const line = std.mem.trim(u8, uncommented, " \t\r\n");
    if (line.len == 0) return;
    const equals = std.mem.indexOfScalar(u8, line, '=') orelse return;
    const key = std.mem.trim(u8, line[0..equals], " \t");
    const value = std.mem.trim(u8, line[equals + 1 ..], " \t");
    if (std.mem.eql(u8, key, "prefix")) {
        config.prefix = parseKey(value) orelse config.prefix;
    } else if (std.mem.eql(u8, key, "default-shell")) {
        setLaunchText(&config.default_shell, &config.default_shell_len, value);
    } else if (std.mem.eql(u8, key, "default-command")) {
        setLaunchText(&config.default_command, &config.default_command_len, value);
    } else if (std.mem.eql(u8, key, "sidebar-format")) {
        config.sidebar_format = text_fmt.Format.parse(value, .sidebar) orelse return;
    } else if (std.mem.eql(u8, key, "sidebar-width")) {
        const width = std.fmt.parseInt(u16, value, 10) catch return;
        if (width >= 4 and width <= 256) config.sidebar_width = width;
    } else if (std.mem.eql(u8, key, "modal-width")) {
        config.modal_width = ModalDimension.parse(value, Config.min_modal_width) orelse return;
    } else if (std.mem.eql(u8, key, "modal-height")) {
        config.modal_height = if (std.mem.eql(u8, value, "auto")) null else ModalDimension.parse(value, Config.min_modal_height) orelse return;
    } else if (std.mem.eql(u8, key, "pane-label-position")) {
        config.pane_label_position = std.meta.stringToEnum(pane_label.Position, value) orelse return;
    } else if (std.mem.eql(u8, key, "pane-resize-step")) {
        const step = std.fmt.parseInt(u16, value, 10) catch return;
        if (step >= 1 and step <= 256) config.pane_resize_step = step;
    } else if (std.mem.eql(u8, key, "terminal-title-format")) {
        config.terminal_title_format = text_fmt.Format.parse(value, .title) orelse return;
    } else if (std.mem.eql(u8, key, "command-notify-min-duration-ms")) {
        config.command_notification.min_duration_ms = std.fmt.parseInt(u32, value, 10) catch return;
    } else if (std.mem.eql(u8, key, "command-notify-failures-only")) {
        if (std.mem.eql(u8, value, "true")) config.command_notification.failures_only = true;
        if (std.mem.eql(u8, value, "false")) config.command_notification.failures_only = false;
    } else if (std.mem.eql(u8, key, "bind-spawn-pane")) {
        addSpawnBinding(config, value);
    } else if (std.mem.eql(u8, key, "theme-pane-border")) {
        config.pane_border = parseColor(value) orelse config.pane_border;
    } else if (std.mem.eql(u8, key, "theme-pane-active-border")) {
        config.pane_active_border = parseColor(value) orelse config.pane_active_border;
    } else if (std.mem.eql(u8, key, "theme-modal-foreground")) {
        config.modal_foreground = parseThemeColor(value) orelse config.modal_foreground;
    } else if (std.mem.eql(u8, key, "theme-modal-background")) {
        config.modal_background = parseThemeColor(value) orelse config.modal_background;
    } else if (std.mem.eql(u8, key, "theme-modal-border")) {
        config.modal_border = parseThemeColor(value) orelse config.modal_border;
    } else if (std.mem.eql(u8, key, "theme-modal-accent")) {
        config.modal_accent = parseThemeColor(value) orelse config.modal_accent;
    } else if (std.mem.startsWith(u8, key, "bind-")) {
        setBinding(config, key[5..], value);
    }
}

fn setLaunchText(destination: []u8, length: *u8, value: []const u8) void {
    if (value.len > Config.MaxLaunchText or std.mem.indexOfScalar(u8, value, 0) != null) return;
    @memset(destination, 0);
    @memcpy(destination[0..value.len], value);
    length.* = @intCast(value.len);
}

fn addSpawnBinding(config: *Config, value: []const u8) void {
    if (config.spawn_binding_len == Config.MaxSpawnBindings) return;
    const first = std.mem.indexOfScalar(u8, value, ':') orelse return;
    const second_relative = std.mem.indexOfScalar(u8, value[first + 1 ..], ':') orelse return;
    const second = first + 1 + second_relative;
    const key = parseBinding(std.mem.trim(u8, value[0..first], " \t")) orelse return;
    const direction = std.meta.stringToEnum(layout.SplitDirection, std.mem.trim(u8, value[first + 1 .. second], " \t")) orelse return;
    var command = std.mem.trim(u8, value[second + 1 ..], " \t");
    var cwd: []const u8 = "";
    if (std.mem.startsWith(u8, command, "cwd=")) {
        const separator = std.mem.indexOfScalar(u8, command, ':') orelse return;
        cwd = std.mem.trim(u8, command[4..separator], " \t");
        command = std.mem.trim(u8, command[separator + 1 ..], " \t");
    }
    if (command.len == 0 or command.len > Config.MaxLaunchText or cwd.len > Config.MaxLaunchText) return;
    const index = config.spawn_binding_len;
    config.spawn_bindings[index] = .{ .key = key, .direction = direction };
    setLaunchText(&config.spawn_bindings[index].command, &config.spawn_bindings[index].command_len, command);
    setLaunchText(&config.spawn_bindings[index].cwd, &config.spawn_bindings[index].cwd_len, cwd);
    config.spawn_binding_len += 1;
}

fn commentStart(line: []const u8) ?usize {
    for (line, 0..) |byte, index| {
        if (byte != '#') continue;
        if (index == 0 or std.ascii.isWhitespace(line[index - 1])) {
            if (index + 1 == line.len or std.ascii.isWhitespace(line[index + 1])) return index;
        }
    }
    return null;
}

fn setBinding(config: *Config, name: []const u8, value: []const u8) void {
    const action = Action.fromConfigName(name) orelse return;
    config.bindings[@backingInt(action)] = parseBinding(value) orelse return;
}

/// Named keys return static strings; ordinary bytes are written by value,
/// never through a slice pointing at this function's stack parameter.
pub fn formatKey(key: u8, buffer: []u8) ![]const u8 {
    return switch (key) {
        0x08 => "backspace",
        '\t' => "tab",
        0x1b => "escape",
        0x7f => "delete",
        ' ' => "space",
        '\r' => "enter",
        1...7, 10...12, 14...26 => try std.fmt.bufPrint(buffer, "ctrl-{c}", .{key + 'a' - 1}),
        else => try std.fmt.bufPrint(buffer, "{c}", .{key}),
    };
}

fn parseBinding(value: []const u8) ?Binding {
    var binding = Binding{};
    var parts = std.mem.splitScalar(u8, value, ',');
    while (parts.next()) |raw_part| {
        const part = std.mem.trim(u8, raw_part, " \t");
        // A terminal may send either CR or LF for Enter. Keep the default's
        // aliases when users write the natural `enter` spelling in a binding.
        if (std.mem.eql(u8, part, "enter")) {
            for ([_]u8{ '\r', '\n' }) |key| {
                if (binding.len == binding.keys.len) return null;
                binding.keys[binding.len] = key;
                binding.len += 1;
            }
        } else {
            const key = parseKey(part) orelse return null;
            if (binding.len == binding.keys.len) return null;
            binding.keys[binding.len] = key;
            binding.len += 1;
        }
    }
    return if (binding.len == 0) null else binding;
}

fn parseKey(value: []const u8) ?u8 {
    if (value.len == 1) return value[0];
    if (value.len == 6 and std.mem.eql(u8, value[0..5], "ctrl-") and value[5] >= 'a' and value[5] <= 'z') return value[5] - 'a' + 1;
    if (std.mem.eql(u8, value, "escape")) return 0x1b;
    if (std.mem.eql(u8, value, "enter")) return '\r';
    if (std.mem.eql(u8, value, "backspace")) return 0x08;
    if (std.mem.eql(u8, value, "delete")) return 0x7f;
    if (std.mem.eql(u8, value, "space")) return ' ';
    if (std.mem.eql(u8, value, "tab")) return '\t';
    return null;
}

fn parseColor(value: []const u8) ?u8 {
    const digits = if (std.mem.startsWith(u8, value, "colour")) value[6..] else if (std.mem.startsWith(u8, value, "color")) value[5..] else return null;
    if (digits.len == 0) return null;
    return std.fmt.parseInt(u8, digits, 10) catch null;
}

fn parseThemeColor(value: []const u8) ?frame.Color {
    if (std.mem.eql(u8, value, "default")) return .default;
    if (parseColor(value)) |index| return if (index < 16) .{ .ansi = @intCast(index) } else .{ .indexed = index };
    if (value.len != 7 or value[0] != '#') return null;
    return .{ .rgb = .{
        .r = std.fmt.parseInt(u8, value[1..3], 16) catch return null,
        .g = std.fmt.parseInt(u8, value[3..5], 16) catch return null,
        .b = std.fmt.parseInt(u8, value[5..7], 16) catch return null,
    } };
}

test "configuration parser accepts appearance, prefix, and bindings" {
    var config: Config = .{};
    parseLine(&config, " prefix = ctrl-b # comment");
    parseLine(&config, "theme-pane-border = colour42");
    parseLine(&config, "theme-pane-active-border=color255");
    parseLine(&config, "theme-modal-background = #102030");
    parseLine(&config, "default-shell = /bin/zsh");
    parseLine(&config, "default-command = ssh devbox");
    parseLine(&config, "bind-spawn-pane = d : vertical : ssh devbox");
    parseLine(&config, "bind-spawn-pane = p : horizontal : cwd=/tmp : ssh production.example");
    parseLine(&config, "bind-new-window = n");
    parseLine(&config, "bind-detach = z");
    parseLine(&config, "bind-picker-cancel = escape, ctrl-c");
    parseLine(&config, "bind-session-details = ?");
    parseLine(&config, "bind-session-snapshot = X");
    parseLine(&config, "bind-resize-right = r");
    try std.testing.expectEqual(@as(u8, 0x02), config.prefix);
    try std.testing.expectEqual(@as(u8, 42), config.pane_border);
    try std.testing.expectEqual(@as(u8, 255), config.pane_active_border);
    try std.testing.expectEqualStrings("/bin/zsh", config.default_shell[0..config.default_shell_len]);
    try std.testing.expectEqualStrings("ssh devbox", config.default_command[0..config.default_command_len]);
    try std.testing.expect(config.spawnBinding('d') != null);
    try std.testing.expectEqual(layout.SplitDirection.horizontal, config.spawnBinding('p').?.direction);
    try std.testing.expectEqualStrings("ssh devbox", config.spawnBinding('d').?.commandSlice());
    try std.testing.expectEqualStrings("/tmp", config.spawnBinding('p').?.cwd[0..config.spawnBinding('p').?.cwd_len]);
    try std.testing.expectEqual(frame.Color{ .rgb = .{ .r = 0x10, .g = 0x20, .b = 0x30 } }, config.modal_background);
    try std.testing.expect(config.matches(.new_window, 'n'));
    try std.testing.expect(config.matches(.detach, 'z'));
    try std.testing.expect(!config.matches(.detach, 'd'));
    try std.testing.expect(config.matches(.picker_cancel, 0x1b));
    try std.testing.expect(config.matches(.picker_cancel, 0x03));
    try std.testing.expect(!config.matches(.picker_cancel, 'q'));
    try std.testing.expect(config.matches(.session_details, '?'));
    try std.testing.expect(config.matches(.session_snapshot, 'X'));
    try std.testing.expect(config.matches(.resize_right, 'r'));
}

test "invalid bindings retain their defaults" {
    var config: Config = .{};
    parseLine(&config, "bind-detach = ctrl-1");
    parseLine(&config, "bind-detach = a,b,c,d,e");
    try std.testing.expect(config.matches(.detach, 'd'));
}

test "compact hints use configured keys and named aliases" {
    var config = Config{};
    var buffer: [10]u8 = undefined;
    try std.testing.expectEqualStrings("enter", try config.hintKey(.picker_select, &buffer));
    try std.testing.expectEqualStrings("escape", try config.hintKey(.picker_cancel, &buffer));
    parseLine(&config, "bind-picker-cancel = ctrl-x, q");
    try std.testing.expectEqualStrings("ctrl-x", try config.hintKey(.picker_cancel, &buffer));
}

test "action registry owns config names, defaults, and help bindings" {
    var configured: Config = .{};
    parseLine(&configured, "bind-new-window = ctrl-n, N");
    parseLine(&configured, "bind-picker = P");

    try std.testing.expectEqual(Action.new_window, Action.fromConfigName("new-window").?);
    try std.testing.expectEqual(Action.scroll_select_rectangle, Action.fromConfigName("scroll-select-rectangle").?);
    try std.testing.expect(Action.fromConfigName("not-an-action") == null);
    try std.testing.expectEqualStrings("new window", Action.new_window.label());
    try std.testing.expectEqualStrings("copy mode", Action.scroll_mode.label());

    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("ctrl-n, N", try configured.formatBinding(.new_window, &buffer));
    try std.testing.expectEqualStrings("P", try configured.formatBinding(.picker, &buffer));
    try std.testing.expect(std.mem.indexOfScalar(Action, &Action.help_actions, .toggle_sidebar) != null);

    // There is no hand-maintained string-to-field table: every enum member is
    // accepted by the parser through its registry-owned config name.
    inline for (0..Action.count) |index| {
        const action: Action = @fromBackingInt(@intCast(index));
        const line = try std.fmt.bufPrint(&buffer, "bind-{s} = Z", .{action.configName()});
        parseLine(&configured, line);
        try std.testing.expect(configured.matches(action, 'Z'));
        try std.testing.expect(std.mem.indexOf(u8, DefaultFile, try std.fmt.bufPrint(&buffer, "bind-{s}", .{action.configName()})) != null);
    }
}

test "resize step and title format keep the last valid config values" {
    var config: Config = .{};
    parseLine(&config, "pane-resize-step = 9");
    parseLine(&config, "pane-resize-step = 0");
    parseLine(&config, "pane-resize-step = 257");
    parseLine(&config, "terminal-title-format = #{session_name} / #{window_name}");
    parseLine(&config, "terminal-title-format = #{active_pane_id}");
    var buf: [64]u8 = undefined;
    const values: text_fmt.Values = .{ .window_index = 1, .window_name = "logs", .session_name = "work" };
    try std.testing.expectEqual(@as(u16, 9), config.pane_resize_step);
    try std.testing.expectEqualStrings("work / logs", try config.terminal_title_format.expand(values, &buf));

    var lines = std.mem.splitScalar(u8, DefaultFile, '\n');
    while (lines.next()) |line| parseLine(&config, line);
    try std.testing.expectEqual(Config.default_pane_resize_step, config.pane_resize_step);
    try std.testing.expectEqualStrings("yam: logs", try config.terminal_title_format.expand(values, &buf));
}

test "sidebar width accepts a bounded column count and preserves valid settings" {
    var config: Config = .{};
    try std.testing.expectEqual(Config.default_sidebar_width, config.sidebar_width);
    parseLine(&config, "sidebar-width = 34");
    for ([_][]const u8{ "sidebar-width = 0", "sidebar-width = 3", "sidebar-width = 257", "sidebar-width = 65536", "sidebar-width = wide" }) |line| {
        parseLine(&config, line);
        try std.testing.expectEqual(@as(u16, 34), config.sidebar_width);
    }
    var lines = std.mem.splitScalar(u8, DefaultFile, '\n');
    while (lines.next()) |line| parseLine(&config, line);
    try std.testing.expectEqual(Config.default_sidebar_width, config.sidebar_width);
}

test "modal dimensions accept cells or percentages; height can be automatic" {
    var config: Config = .{};
    parseLine(&config, "modal-width = 55");
    parseLine(&config, "modal-height = 12");
    for ([_][]const u8{ "modal-width = 19", "modal-width = 257", "modal-width = wide", "modal-width = 101%", "modal-height = 7", "modal-height = 0%" }) |line| {
        parseLine(&config, line);
        try std.testing.expectEqual(ModalDimension{ .cells = 55 }, config.modal_width);
        try std.testing.expectEqual(ModalDimension{ .cells = 12 }, config.modal_height.?);
    }
    parseLine(&config, "modal-width = 60%");
    parseLine(&config, "modal-height = 50%");
    try std.testing.expectEqual(@as(usize, 48), config.modal_width.resolve(80, Config.min_modal_width));
    try std.testing.expectEqual(@as(usize, 20), config.modal_height.?.resolve(40, Config.min_modal_height));
    try std.testing.expectEqual(@as(usize, 8), config.modal_height.?.resolve(12, Config.min_modal_height));
    try std.testing.expectEqual(@as(usize, 6), config.modal_height.?.resolve(6, Config.min_modal_height));
    parseLine(&config, "modal-height = auto");
    try std.testing.expect(config.modal_height == null);
    var lines = std.mem.splitScalar(u8, DefaultFile, '\n');
    while (lines.next()) |line| parseLine(&config, line);
    try std.testing.expectEqual(ModalDimension{ .cells = Config.default_modal_width }, config.modal_width);
    try std.testing.expectEqual(ModalDimension{ .cells = Config.default_modal_height }, config.modal_height.?);
}

test "pane label position accepts corners and defaults to center" {
    var config: Config = .{};
    try std.testing.expectEqual(.center, config.pane_label_position);
    const cases = .{
        .{ "center", .center },
        .{ "top-left", .@"top-left" },
        .{ "top-right", .@"top-right" },
        .{ "bottom-left", .@"bottom-left" },
        .{ "bottom-right", .@"bottom-right" },
    };
    inline for (cases) |case| {
        parseLine(&config, "pane-label-position = " ++ case[0]);
        parseLine(&config, "pane-label-position = invalid");
        try std.testing.expectEqual(@as(pane_label.Position, case[1]), config.pane_label_position);
    }
    var lines = std.mem.splitScalar(u8, DefaultFile, '\n');
    while (lines.next()) |line| parseLine(&config, line);
    try std.testing.expectEqual(.center, config.pane_label_position);
}

test "sidebar format config preserves the last valid setting" {
    var config: Config = .{};
    const values: text_fmt.Values = .{ .window_index = 3, .window_name = "logs", .pane_count = 2, .active_pane_id = 5 };
    var buf: [64]u8 = undefined;
    parseLine(&config, "sidebar-format = #{window_name} [#{pane_count}]  # pane count");
    parseLine(&config, "sidebar-format = #{typo}");
    try std.testing.expectEqualStrings("logs [2]", try config.sidebar_format.expand(values, &buf));

    var lines = std.mem.splitScalar(u8, DefaultFile, '\n');
    while (lines.next()) |line| parseLine(&config, line);
    try std.testing.expectEqualStrings("3 logs", try config.sidebar_format.expand(values, &buf));
}

test "command notifications opt in with a positive minimum duration" {
    var config: Config = .{};
    try std.testing.expectEqual(CommandNotification{}, config.command_notification);
    parseLine(&config, "command-notify-min-duration-ms = 5000");
    parseLine(&config, "command-notify-failures-only = true");
    parseLine(&config, "command-notify-min-duration-ms = -1");
    parseLine(&config, "command-notify-failures-only = maybe");
    try std.testing.expectEqual(CommandNotification{ .min_duration_ms = 5000, .failures_only = true }, config.command_notification);

    var lines = std.mem.splitScalar(u8, DefaultFile, '\n');
    while (lines.next()) |line| parseLine(&config, line);
    try std.testing.expectEqual(CommandNotification{}, config.command_notification);
}

test "default config file agrees with the action registry" {
    var parsed: Config = .{};
    var lines = std.mem.splitScalar(u8, DefaultFile, '\n');
    while (lines.next()) |line| parseLine(&parsed, line);
    inline for (0..Action.count) |index| {
        const action: Action = @fromBackingInt(@intCast(index));
        try std.testing.expectEqualDeep(action.defaultBinding(), parsed.binding(action));
    }
}
