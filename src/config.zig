const std = @import("std");
const frame = @import("frame.zig");
const layout = @import("layout.zig");

const c = @cImport({
    @cDefine("_FORTIFY_SOURCE", "0");
    @cInclude("errno.h");
    @cInclude("fcntl.h");
    @cInclude("stdio.h");
    @cInclude("stdlib.h");
    @cInclude("sys/stat.h");
    @cInclude("unistd.h");
});

/// A configurable input binding. A binding may have up to four equivalent
/// keys, which lets defaults retain terminal-compatible aliases (such as CR
/// and LF) without making any of them implicit.
pub const Binding = struct {
    keys: [4]u8 = .{ 0, 0, 0, 0 },
    len: u8 = 0,

    pub fn init(comptime values: []const u8) Binding {
        if (values.len > 4) @compileError("a Yam binding supports at most four keys");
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

pub const SpawnBinding = struct {
    key: Binding,
    direction: layout.SplitDirection,
    command: [Config.MaxLaunchText + 1]u8 = [_]u8{0} ** (Config.MaxLaunchText + 1),
    command_len: u8 = 0,
    cwd: [Config.MaxLaunchText + 1]u8 = [_]u8{0} ** (Config.MaxLaunchText + 1),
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

pub const Config = struct {
    pub const MaxLaunchText = 255;
    pub const MaxSpawnBindings = 16;

    prefix: u8 = 0x01,
    default_shell: [MaxLaunchText + 1]u8 = [_]u8{0} ** (MaxLaunchText + 1),
    default_shell_len: u8 = 0,
    default_command: [MaxLaunchText + 1]u8 = [_]u8{0} ** (MaxLaunchText + 1),
    default_command_len: u8 = 0,
    spawn_bindings: [MaxSpawnBindings]SpawnBinding = undefined,
    spawn_binding_len: u8 = 0,
    pane_border: u8 = 238,
    pane_active_border: u8 = 238,
    modal_foreground: frame.Color = .default,
    modal_background: frame.Color = .default,
    modal_border: frame.Color = .default,
    modal_accent: frame.Color = .default,

    detach: Binding = Binding.init(&.{'d'}),
    new_window: Binding = Binding.init(&.{'c'}),
    next_window: Binding = Binding.init(&.{'n'}),
    previous_window: Binding = Binding.init(&.{'p'}),
    rename_window: Binding = Binding.init(&.{','}),
    picker: Binding = Binding.init(&.{'w'}),
    session_details: Binding = Binding.init(&.{'?'}),
    pane_labels: Binding = Binding.init(&.{'q'}),
    scroll_mode: Binding = Binding.init(&.{'['}),
    paste: Binding = Binding.init(&.{']'}),
    split_vertical: Binding = Binding.init(&.{'v'}),
    split_horizontal: Binding = Binding.init(&.{'s'}),
    focus_next: Binding = Binding.init(&.{'o'}),
    focus_left: Binding = Binding.init(&.{'h'}),
    focus_down: Binding = Binding.init(&.{'j'}),
    focus_up: Binding = Binding.init(&.{'k'}),
    focus_right: Binding = Binding.init(&.{'l'}),
    close_pane: Binding = Binding.init(&.{'x'}),
    resize_left: Binding = Binding.init(&.{'H'}),
    resize_down: Binding = Binding.init(&.{'J'}),
    resize_up: Binding = Binding.init(&.{'K'}),
    resize_right: Binding = Binding.init(&.{'L'}),

    pane_label_cancel: Binding = Binding.init(&.{0x1b}),
    picker_cancel: Binding = Binding.init(&.{ 'q', 0x1b, 0x07 }),
    picker_select: Binding = Binding.init(&.{ '\r', '\n' }),
    picker_backspace: Binding = Binding.init(&.{ 0x7f, 0x08 }),
    picker_next: Binding = Binding.init(&.{0x0e}),
    picker_previous: Binding = Binding.init(&.{0x10}),
    rename_accept: Binding = Binding.init(&.{ '\r', '\n' }),
    rename_cancel: Binding = Binding.init(&.{ 0x1b, 0x03 }),
    rename_backspace: Binding = Binding.init(&.{ 0x7f, 0x08 }),
    scroll_half_up: Binding = Binding.init(&.{0x15}),
    scroll_half_down: Binding = Binding.init(&.{0x04}),
    scroll_up: Binding = Binding.init(&.{'k'}),
    scroll_down: Binding = Binding.init(&.{'j'}),
    scroll_left: Binding = Binding.init(&.{'h'}),
    scroll_right: Binding = Binding.init(&.{'l'}),
    scroll_line_start: Binding = Binding.init(&.{'0'}),
    scroll_line_end: Binding = Binding.init(&.{'$'}),
    scroll_history_top: Binding = Binding.init(&.{'g'}),
    scroll_history_bottom: Binding = Binding.init(&.{'G'}),
    scroll_select: Binding = Binding.init(&.{ 'v', ' ' }),
    scroll_select_line: Binding = Binding.init(&.{'V'}),
    scroll_select_rectangle: Binding = Binding.init(&.{0x16}),
    scroll_clear_selection: Binding = Binding.init(&.{0x1b}),
    scroll_yank: Binding = Binding.init(&.{'y'}),
    scroll_cancel: Binding = Binding.init(&.{'q'}),

    /// Falls back to the invoking process's SHELL when unset.
    pub fn shell(self: *const Config, fallback: [*:0]const u8) [*:0]const u8 {
        return if (self.default_shell_len == 0) fallback else self.default_shell[0..self.default_shell_len :0].ptr;
    }

    pub fn command(self: *const Config) ?[*:0]const u8 {
        return if (self.default_command_len == 0) null else self.default_command[0..self.default_command_len :0].ptr;
    }

    pub fn spawnBinding(self: *const Config, byte: u8) ?*const SpawnBinding {
        for (self.spawn_bindings[0..self.spawn_binding_len]) |*binding| if (binding.matches(byte)) return binding;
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
        if (home.len != 0) return std.fmt.bufPrintZ(buffer, "{s}/yam/config", .{home}) catch null;
    }
    if (c.getenv("HOME")) |raw| {
        const home = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
        if (home.len != 0) return std.fmt.bufPrintZ(buffer, "{s}/.config/yam/config", .{home}) catch null;
    }
    return null;
}

fn configBaseDirectory(buffer: []u8) ?[:0]const u8 {
    if (c.getenv("XDG_CONFIG_HOME")) |raw| {
        const home = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
        if (home.len != 0) return std.fmt.bufPrintZ(buffer, "{s}", .{home}) catch null;
    }
    if (c.getenv("HOME")) |raw| {
        const home = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
        if (home.len != 0) return std.fmt.bufPrintZ(buffer, "{s}/.config", .{home}) catch null;
    }
    return null;
}

fn configDirectory(buffer: []u8) ?[:0]const u8 {
    if (c.getenv("XDG_CONFIG_HOME")) |raw| {
        const home = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
        if (home.len != 0) return std.fmt.bufPrintZ(buffer, "{s}/yam", .{home}) catch null;
    }
    if (c.getenv("HOME")) |raw| {
        const home = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
        if (home.len != 0) return std.fmt.bufPrintZ(buffer, "{s}/.config/yam", .{home}) catch null;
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
    \\# Yam configuration
    \\prefix = ctrl-a
    \\# default-shell =
    \\# default-command =
    \\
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
    \\bind-session-details = ?
    \\bind-pane-labels = q
    \\bind-scroll-mode = [
    \\bind-paste = ]
    \\bind-split-vertical = v
    \\bind-split-horizontal = s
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
    \\bind-scroll-up = k
    \\bind-scroll-down = j
    \\bind-scroll-left = h
    \\bind-scroll-right = l
    \\bind-scroll-line-start = 0
    \\bind-scroll-line-end = $
    \\bind-scroll-history-top = g
    \\bind-scroll-history-bottom = G
    \\bind-scroll-select = v, space
    \\bind-scroll-select-line = V
    \\bind-scroll-select-rectangle = ctrl-v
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
    const binding = parseBinding(value) orelse return;
    inline for (.{
        .{ "detach", "detach" },                                 .{ "new-window", "new_window" },               .{ "next-window", "next_window" },               .{ "previous-window", "previous_window" },
        .{ "rename-window", "rename_window" },                   .{ "picker", "picker" },                       .{ "session-details", "session_details" },       .{ "pane-labels", "pane_labels" },
        .{ "scroll-mode", "scroll_mode" },                       .{ "paste", "paste" },                         .{ "split-vertical", "split_vertical" },         .{ "split-horizontal", "split_horizontal" },
        .{ "focus-next", "focus_next" },                         .{ "focus-left", "focus_left" },               .{ "focus-down", "focus_down" },                 .{ "focus-up", "focus_up" },
        .{ "focus-right", "focus_right" },                       .{ "close-pane", "close_pane" },               .{ "resize-left", "resize_left" },               .{ "resize-down", "resize_down" },
        .{ "resize-up", "resize_up" },                           .{ "resize-right", "resize_right" },           .{ "pane-label-cancel", "pane_label_cancel" },   .{ "picker-cancel", "picker_cancel" },
        .{ "picker-select", "picker_select" },                   .{ "picker-backspace", "picker_backspace" },   .{ "picker-next", "picker_next" },               .{ "picker-previous", "picker_previous" },
        .{ "rename-accept", "rename_accept" },                   .{ "rename-cancel", "rename_cancel" },         .{ "rename-backspace", "rename_backspace" },     .{ "scroll-half-up", "scroll_half_up" },
        .{ "scroll-half-down", "scroll_half_down" },             .{ "scroll-up", "scroll_up" },                 .{ "scroll-down", "scroll_down" },               .{ "scroll-left", "scroll_left" },
        .{ "scroll-right", "scroll_right" },                     .{ "scroll-line-start", "scroll_line_start" }, .{ "scroll-line-end", "scroll_line_end" },       .{ "scroll-history-top", "scroll_history_top" },
        .{ "scroll-history-bottom", "scroll_history_bottom" },   .{ "scroll-select", "scroll_select" },         .{ "scroll-select-line", "scroll_select_line" }, .{ "scroll-select-rectangle", "scroll_select_rectangle" },
        .{ "scroll-clear-selection", "scroll_clear_selection" }, .{ "scroll-yank", "scroll_yank" },             .{ "scroll-cancel", "scroll_cancel" },
    }) |entry| {
        if (std.mem.eql(u8, name, entry[0])) {
            @field(config, entry[1]) = binding;
            return;
        }
    }
}

fn parseBinding(value: []const u8) ?Binding {
    var binding = Binding{};
    var parts = std.mem.splitScalar(u8, value, ',');
    while (parts.next()) |raw_part| {
        const key = parseKey(std.mem.trim(u8, raw_part, " \t")) orelse return null;
        if (binding.len == binding.keys.len) return null;
        binding.keys[binding.len] = key;
        binding.len += 1;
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
    try std.testing.expect(config.new_window.matches('n'));
    try std.testing.expect(config.detach.matches('z'));
    try std.testing.expect(!config.detach.matches('d'));
    try std.testing.expect(config.picker_cancel.matches(0x1b));
    try std.testing.expect(config.picker_cancel.matches(0x03));
    try std.testing.expect(!config.picker_cancel.matches('q'));
    try std.testing.expect(config.session_details.matches('?'));
    try std.testing.expect(config.resize_right.matches('r'));
}

test "invalid bindings retain their defaults" {
    var config: Config = .{};
    parseLine(&config, "bind-detach = ctrl-1");
    parseLine(&config, "bind-detach = a,b,c,d,e");
    try std.testing.expect(config.detach.matches('d'));
}
