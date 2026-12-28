const std = @import("std");

pub const Command = enum {
    attach,
    sessions,
    session,
    window,
    pane,
    whoami,
    skills,
    config,
    events,
    request,

    pub fn isGroup(command: Command) bool {
        return switch (command) {
            .sessions, .session, .window, .pane, .skills, .config => true,
            .attach, .whoami, .events, .request => false,
        };
    }

    const Guide = struct { summary: []const u8, usage: []const u8 };

    fn guide(command: Command) Guide {
        return switch (command) {
            .attach => .{ .summary = "Attach to a live or saved session", .usage =
            \\[name-or-id]
            \\
            \\Without a name, attach to the only live session.
            },
            .sessions => .{ .summary = "List live and saved sessions", .usage = "list" },
            .session => .{ .summary = "Create, inspect, detach or delete a session", .usage =
            \\create [name]                 Create and attach
            \\attach [name-or-id]           Alias for yam attach
            \\inspect [--session <name-or-id>]
            \\detach [--session <name-or-id>]
            \\delete <name-or-id>
            },
            .window => .{ .summary = "Run commands or manage windows", .usage =
            \\list [--window <id>]
            \\create <name>                 Create and focus
            \\run <name> [--session <id> --from <ref>] [--cwd <dir>] -- /absolute/program [args...]
            \\report <result|blocked> <text>  Report to the pane that launched this window
            \\reports                         Read this pane's worker reports as JSON
            \\focus <id>
            \\rename <name> [--window <id>]
            \\close [--window <id>]
            \\
            \\Run links a new window to the source pane's window without changing focus.
            \\Run returns a JSON pane address. Use pane wait and pane capture with it.
            \\Report and reports use the calling pane; no input is sent to either terminal.
            \\List, create, focus, rename and close accept --session <name-or-id>.
            },
            .pane => .{ .summary = "Run commands or manage panes", .usage =
            \\list
            \\split -v|-h [--pane <id>] [--cwd <dir>] [-- <command>]
            \\run [-v|-h] [--session <id> --beside <ref>] [--cwd <dir>] -- /absolute/program [args...]
            \\wait <ref> [--session <id>] [--timeout-ms <1..300000>]
            \\capture <ref> [--session <id>] [--lines <1..200>]
            \\reap <ref> [--session <id>]         Close a completed run pane
            \\focus <id>
            \\close [<id>]
            \\resize <direction> [amount] [--pane <id>]
            \\send-keys [--pane <id>] < bytes
            \\
            \\Run, wait and capture return JSON and use live pane references.
            \\Run targets the inherited pane unless both --session and --beside are given.
            \\Wait, capture and reap use the inherited session ID unless --session is given.
            \\Other pane commands accept --session <name-or-id> and --window <id>.
            \\Split: -v, --vertical or -h, --horizontal. Resize: left, right, up, down.
            },
            .whoami => .{ .summary = "Identify the pane this process inherited", .usage = "--json" },
            .skills => .{ .summary = "List, show or install the bundled agent skill", .usage =
            \\list
            \\show
            \\install pi|codex|claude [--project] [--dry-run]
            \\
            \\Install in your home directory, or in the current directory with --project.
            \\Existing files are not replaced. No hooks or settings are installed.
            },
            .config => .{ .summary = "Create or print the configuration file", .usage =
            \\init                          Create the default config file
            \\list                          Print the current config file
            },
            .events => .{ .summary = "Replay retained session events", .usage = "[--since <sequence>] <name-or-id>" },
            .request => .{ .summary = "Retry a window or pane mutation safely", .usage =
            \\<32-hex-id> <base-sequence> window|pane ...
            \\
            \\Use the same ID and sequence when retrying. Reads and send-keys are excluded.
            },
        };
    }
};

pub fn isHelp(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h");
}

pub fn render(out: *std.Io.Writer, topic: ?Command, styled: bool) !void {
    const bold = if (styled) "\x1b[1m" else "";
    const reset = if (styled) "\x1b[0m" else "";
    if (topic) |command| {
        const guide = command.guide();
        try out.print("{s}yam {s}{s}  {s}\n\n", .{ bold, @tagName(command), reset, guide.summary });
        var lines = std.mem.splitScalar(u8, guide.usage, '\n');
        var examples = true;
        while (lines.next()) |line| {
            if (line.len == 0) examples = false;
            if (examples) try out.print("  yam {s} ", .{@tagName(command)});
            try out.print("{s}\n", .{line});
        }
        return;
    }
    try out.print("{s}yam{s} — yet another multiplexer\n\n", .{ bold, reset });
    try out.writeAll(
        \\  yam                  Start a new session
        \\  yam sessions list    Find a session
        \\  yam attach work      Resume a session named work
        \\
        \\
    );
    try out.print("{s}Commands{s}\n", .{ bold, reset });
    inline for (std.meta.tags(Command)) |command| {
        try out.print("  {s:<12} {s}\n", .{ @tagName(command), command.guide().summary });
    }
    try out.print("\n{s}Options{s}\n  -h, --help   Show help\n  --version    Show the version\n\nRun 'yam <command> --help' for usage and flags.\n", .{ bold, reset });
}

test "every command is discoverable and has plain usage" {
    var buffer: [2048]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    try render(&out, null, false);
    inline for (std.meta.tags(Command)) |command| {
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), command.guide().summary) != null);
        var page: [1024]u8 = undefined;
        var writer = std.Io.Writer.fixed(&page);
        try render(&writer, command, false);
        try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "  yam " ++ @tagName(command) ++ " ") != null);
        try std.testing.expect(std.mem.indexOfScalar(u8, writer.buffered(), 27) == null);
    }
}
