const std = @import("std");
const client = @import("client.zig");
const daemon = @import("daemon.zig");
const durability = @import("durability.zig");
const registry = @import("registry.zig");
const transport = @import("transport.zig");

const c = @cImport({
    @cInclude("fcntl.h");
    @cInclude("unistd.h");
});

pub fn main(init: std.process.Init) !void {
    run(init) catch |err| {
        std.debug.print("yam: {s}\n", .{errorMessage(err)});
        if (err == error.InvalidCommand) printHelp();
        c._exit(1);
    };
}

fn run(init: std.process.Init) !void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    const command = args.next();
    if (command == null) return bare(init);
    if (std.mem.eql(u8, command.?, "--help") or std.mem.eql(u8, command.?, "-h")) {
        if (args.next() != null) return error.InvalidCommand;
        return printHelp();
    }
    if (std.mem.eql(u8, command.?, "sessions") and equal(args.next(), "list") and args.next() == null) return listSessions();
    if (std.mem.eql(u8, command.?, "session")) return sessionCommand(init, &args);
    if (std.mem.eql(u8, command.?, "events")) return eventsCommand(&args);
    return error.InvalidCommand;
}

fn printHelp() void {
    std.debug.print(
        \\yam — yet another multiplexer
        \\
        \\Usage:
        \\  yam                                           Create or attach a session
        \\  yam sessions list                             List live sessions
        \\  yam session create [name]                     Create and attach a named session
        \\  yam session attach <name-or-id>               Attach a live session
        \\  yam session delete <name-or-id>               Delete a live session
        \\  yam events [--since <sequence>] <name-or-id>  Replay retained session events
        \\
        \\Options:
        \\  -h, --help                                    Show this help
    ,
        .{},
    );
    std.debug.print("\n", .{});
}

fn errorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidCommand => "invalid command",
        error.InvalidSessionName => "invalid session name",
        error.SessionNotFound => "session not found; use `yam sessions list`",
        error.AmbiguousSessionName => "session name is ambiguous; use its generated ID from `yam sessions list`",
        error.InvalidSessionId => "invalid internal session ID",
        error.MultipleSessions => "multiple live sessions; use `yam sessions list` then `yam session attach <id>`",
        error.NotATerminal => "this command requires a terminal",
        error.ConnectFailed => "session is not reachable",
        error.ForeignSession => "refusing to connect to a session owned by another user",
        error.AttachRejected => "session rejected the attach request",
        error.HandshakeTimeout => "session did not respond to the attach request",
        error.FollowNotYetImplemented => "`yam events --follow` is not implemented yet",
        else => @errorName(err),
    };
}

fn bare(init: std.process.Init) !void {
    try requireTerminal(init);
    const records = try liveRecords();
    defer std.heap.c_allocator.free(records);
    if (records.len == 1) return attachRecord(records[0]);
    if (records.len > 1) return error.MultipleSessions;
    const shell = std.process.Environ.getPosix(init.minimal.environ, "SHELL") orelse "/bin/sh";
    try createAndAttach(shell.ptr, null);
}

fn sessionCommand(init: std.process.Init, args: anytype) !void {
    const action = args.next() orelse return error.InvalidCommand;
    if (std.mem.eql(u8, action, "create")) {
        try requireTerminal(init);
        const requested = args.next();
        if (args.next() != null) return error.InvalidCommand;
        const shell = std.process.Environ.getPosix(init.minimal.environ, "SHELL") orelse "/bin/sh";
        return createAndAttach(shell.ptr, requested);
    }
    const text_id = args.next() orelse return error.InvalidCommand;
    if (args.next() != null) return error.InvalidCommand;
    const record = try resolveSession(text_id);
    const paths = try registry.Paths.init(record.id);
    if (std.mem.eql(u8, action, "attach")) {
        try requireTerminal(init);
        return client.run(paths.socketPath().ptr);
    }
    if (std.mem.eql(u8, action, "delete")) return client.requestDelete(paths.socketPath().ptr);
    return error.InvalidCommand;
}

fn eventsCommand(args: anytype) !void {
    var since: u64 = 1;
    var id_text: ?[:0]const u8 = null;
    while (args.next()) |argument| {
        if (std.mem.eql(u8, argument, "--since")) {
            const sequence = args.next() orelse return error.InvalidCommand;
            since = try std.fmt.parseInt(u64, sequence, 10);
        } else if (std.mem.eql(u8, argument, "--follow")) {
            return error.FollowNotYetImplemented;
        } else if (id_text == null) {
            id_text = argument;
        } else return error.InvalidCommand;
    }
    const record = try resolveSession(id_text orelse return error.InvalidCommand);
    const paths = try durability.Paths.init(record.id);
    var bytes: [64 * 1024]u8 = undefined;
    const events = try durability.readEvents(paths.eventsPath().ptr, &bytes);
    var lines = std.mem.splitScalar(u8, events, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const sequence_end = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        const sequence = std.fmt.parseInt(u64, line[0..sequence_end], 10) catch continue;
        if (sequence >= since) std.debug.print("{s}\n", .{line});
    }
}

fn equal(actual: ?[:0]const u8, expected: []const u8) bool {
    return actual != null and std.mem.eql(u8, actual.?, expected);
}

fn resolveSession(query: []const u8) !registry.Record {
    const records = try liveRecords();
    defer std.heap.c_allocator.free(records);
    var match: ?registry.Record = null;
    for (records) |record| if (std.mem.eql(u8, query, record.nameSlice()) or std.mem.eql(u8, query, record.id.slice())) {
        if (match != null) return error.AmbiguousSessionName;
        match = record;
    };
    return match orelse error.SessionNotFound;
}

fn liveRecords() ![]registry.Record {
    const discovered = try registry.discover(std.heap.c_allocator);
    defer std.heap.c_allocator.free(discovered);
    var records: std.ArrayListUnmanaged(registry.Record) = .empty;
    errdefer records.deinit(std.heap.c_allocator);
    for (discovered) |entry| if (entry.liveness == .live) try records.append(std.heap.c_allocator, entry.record);
    return records.toOwnedSlice(std.heap.c_allocator);
}

fn listSessions() !void {
    const records = try liveRecords();
    defer std.heap.c_allocator.free(records);
    for (records) |record| std.debug.print("{s}\t{s}\t{d}\t{s}\n", .{ record.nameSlice(), record.id.slice(), record.window_count, if (record.attached) "attached" else "detached" });
}

fn attachRecord(record: registry.Record) !void {
    const paths = try registry.Paths.init(record.id);
    try client.run(paths.socketPath().ptr);
}

fn requireTerminal(init: std.process.Init) !void {
    if (!try std.Io.File.stdin().isTty(init.io)) return error.NotATerminal;
}

fn createAndAttach(shell: [*:0]const u8, requested_id: ?[:0]const u8) !void {
    var value = if (requested_id) |name| try daemon.Daemon.createNamed(std.heap.c_allocator, .{ .columns = 80, .rows = 24 }, name) else try daemon.Daemon.create(std.heap.c_allocator, .{ .columns = 80, .rows = 24 });
    const pid = c.fork();
    if (pid < 0) {
        value.deinit();
        return error.DaemonForkFailed;
    }
    if (pid == 0) {
        _ = c.setsid();
        const null_fd = c.open("/dev/null", c.O_RDWR);
        if (null_fd >= 0) {
            _ = c.dup2(null_fd, 0);
            _ = c.dup2(null_fd, 1);
            _ = c.dup2(null_fd, 2);
            if (null_fd > 2) _ = c.close(null_fd);
        }
        value.run(shell) catch {};
        value.deinit();
        c._exit(0);
    }
    try client.run(value.paths.socketPath().ptr);
}
