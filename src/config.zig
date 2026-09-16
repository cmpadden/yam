const std = @import("std");

const c = @cImport({
    @cInclude("stdio.h");
    @cInclude("stdlib.h");
});

pub const Config = struct {
    prefix: u8 = 0x01,
    pane_border: u8 = 238,
    pane_active_border: u8 = 238,
};

pub fn load() Config {
    var config: Config = .{};
    var path_buffer: [4096]u8 = undefined;
    const path = blk: {
        if (c.getenv("XDG_CONFIG_HOME")) |raw| {
            const home = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
            if (home.len != 0) break :blk std.fmt.bufPrintZ(&path_buffer, "{s}/yam/config", .{home}) catch return config;
        }
        if (c.getenv("HOME")) |raw| {
            const home = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
            if (home.len != 0) break :blk std.fmt.bufPrintZ(&path_buffer, "{s}/.config/yam/config", .{home}) catch return config;
        }
        return config;
    };
    const file = c.fopen(path.ptr, "r") orelse return config;
    defer _ = c.fclose(file);
    var line_buffer: [512]u8 = undefined;
    while (c.fgets(&line_buffer, line_buffer.len, file) != null) {
        parseLine(&config, std.mem.sliceTo(&line_buffer, 0));
    }
    return config;
}

pub fn parseLine(config: *Config, raw_line: []const u8) void {
    const uncommented = if (std.mem.indexOfScalar(u8, raw_line, '#')) |index| raw_line[0..index] else raw_line;
    const line = std.mem.trim(u8, uncommented, " \t\r\n");
    if (line.len == 0) return;
    const equals = std.mem.indexOfScalar(u8, line, '=') orelse return;
    const key = std.mem.trim(u8, line[0..equals], " \t");
    const value = std.mem.trim(u8, line[equals + 1 ..], " \t");
    if (std.mem.eql(u8, key, "prefix")) {
        if (value.len == 6 and std.mem.eql(u8, value[0..5], "ctrl-") and value[5] >= 'a' and value[5] <= 'z') {
            config.prefix = value[5] - 'a' + 1;
        }
    } else if (std.mem.eql(u8, key, "pane-border")) {
        config.pane_border = parseColor(value) orelse config.pane_border;
    } else if (std.mem.eql(u8, key, "pane-active-border")) {
        config.pane_active_border = parseColor(value) orelse config.pane_active_border;
    }
}

fn parseColor(value: []const u8) ?u8 {
    const digits = if (std.mem.startsWith(u8, value, "colour"))
        value[6..]
    else if (std.mem.startsWith(u8, value, "color"))
        value[5..]
    else
        return null;
    if (digits.len == 0) return null;
    return std.fmt.parseInt(u8, digits, 10) catch null;
}

test "configuration parser accepts prefix and indexed border colors" {
    var config: Config = .{};
    parseLine(&config, " prefix = ctrl-b # comment");
    parseLine(&config, "pane-border = colour42");
    parseLine(&config, "pane-active-border=color255");
    try std.testing.expectEqual(@as(u8, 0x02), config.prefix);
    try std.testing.expectEqual(@as(u8, 42), config.pane_border);
    try std.testing.expectEqual(@as(u8, 255), config.pane_active_border);
}
