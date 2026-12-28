const std = @import("std");
const agent_skills = @import("agent_skills.zig");
const attachment = @import("attachment.zig");
const build_options = @import("build_options");
const checkpoint = @import("checkpoint.zig");
const config_mod = @import("config.zig");
const client = @import("client.zig");
const daemon = @import("daemon.zig");
const durability = @import("durability.zig");
const registry = @import("registry.zig");
const protocol = @import("protocol.zig");
const transport = @import("transport.zig");
const table_mod = @import("table.zig");
const help = @import("help.zig");
const pane_mod = @import("pane.zig");
const pane_run = @import("pane_run.zig");
const delegation = @import("delegation.zig");

const c = @import("c");

pub fn main(init: std.process.Init) !void {
    run(init) catch |err| {
        std.debug.print("yam: {s}\n", .{errorMessage(err)});
        switch (err) {
            error.InvalidCommand, error.InvalidCharacter, error.Overflow => std.debug.print("Try 'yam --help' for usage.\n", .{}),
            else => {},
        }
        c._exit(1);
    };
}

fn run(init: std.process.Init) !void {
    try @import("png.zig").install();
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    const name = args.next() orelse return createSession(init, null);
    if (help.isHelp(name)) {
        if (args.next() != null) return error.InvalidCommand;
        return printHelp(init, null);
    }
    if (isVersionFlag(name)) {
        if (args.next() != null) return error.InvalidCommand;
        return printVersion();
    }
    const command = std.meta.stringToEnum(help.Command, name) orelse return unknownCommand(init, null, name);
    // Only inspect the group position. In particular, `pane split -h` is horizontal.
    var peek = args;
    const first = peek.next();
    if (first) |arg| {
        if (help.isHelp(arg) and peek.next() == null) return printHelp(init, command);
    } else if (command.isGroup()) return printHelp(init, command);

    dispatch(init, command, &args) catch |err| {
        if (err != error.UnknownSubcommand) return err;
        if (!command.isGroup()) return error.InvalidCommand;
        return unknownCommand(init, command, first.?);
    };
}

fn dispatch(init: std.process.Init, command: help.Command, args: *std.process.Args.Iterator) !void {
    switch (command) {
        .sessions => {
            const action = args.next() orelse return error.InvalidCommand;
            if (!std.mem.eql(u8, action, "list")) return error.UnknownSubcommand;
            if (args.next() != null) return error.InvalidCommand;
            return listSessions(reportMode(init));
        },
        .session => return sessionCommand(init, args),
        .attach => return attachCommand(init, args),
        .config => return configCommand(args),
        .skills => return skillsCommand(init, args),
        .events => return eventsCommand(args, reportMode(init)),
        .pane => return paneCommand(args, init.minimal.environ, null),
        .whoami => {
            if (!equal(args.next(), "--json") or args.next() != null) return error.InvalidCommand;
            return whoami(init.minimal.environ);
        },
        .window => return windowCommand(args, init.minimal.environ, null),
        .request => {
            const id_text = args.next() orelse return error.InvalidCommand;
            var id: [16]u8 = undefined;
            _ = std.fmt.hexToBytes(&id, id_text) catch return error.InvalidCommand;
            if (id_text.len != 32) return error.InvalidCommand;
            const base = try std.fmt.parseInt(u64, args.next() orelse return error.InvalidCommand, 10);
            const retry: @import("request_receipt.zig").Request = .{ .id = id, .base_sequence = base };
            const target = args.next() orelse return error.InvalidCommand;
            if (std.mem.eql(u8, target, "window")) return windowCommand(args, init.minimal.environ, retry);
            if (std.mem.eql(u8, target, "pane")) return paneCommand(args, init.minimal.environ, retry);
            return error.InvalidCommand;
        },
    }
}

fn reportMode(init: std.process.Init) table_mod.Mode {
    if (!(std.Io.File.stdout().isTty(init.io) catch false)) return .pipe;
    const env = init.minimal.environ;
    const term = std.process.Environ.getPosix(env, "TERM") orelse "";
    const no_color = std.process.Environ.getPosix(env, "NO_COLOR") orelse "";
    return if (std.mem.eql(u8, term, "dumb") or no_color.len != 0) .plain else .styled;
}

fn printHelp(init: std.process.Init, topic: ?help.Command) !void {
    var buffer: [2048]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    try help.render(&stdout.interface, topic, reportMode(init) == .styled);
    try stdout.interface.flush();
}

fn unknownCommand(init: std.process.Init, topic: ?help.Command, name: []const u8) !void {
    var buffer: [2048]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(init.io, &buffer);
    const out = &stderr.interface;
    if (topic) |command| {
        try out.print("yam: unknown subcommand \"{f}\" for \"yam {s}\"\n\n", .{ std.zig.fmtString(name), @tagName(command) });
    } else {
        try out.print("yam: unknown command \"{f}\"\n\n", .{std.zig.fmtString(name)});
    }
    try help.render(out, topic, false);
    try out.flush();
    c._exit(1);
}

fn printVersion() !void {
    try writeStdout("yam " ++ build_options.version ++ "\n");
}

fn isVersionFlag(argument: []const u8) bool {
    return std.mem.eql(u8, argument, "--version");
}

test "version flag is recognized" {
    try std.testing.expect(isVersionFlag("--version"));
    try std.testing.expect(!isVersionFlag("version"));
}

fn errorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidCommand, error.InvalidCharacter, error.Overflow => "invalid command or argument",
        error.InvalidSessionName => "invalid session name",
        error.ConfigAlreadyExists => "config file already exists",
        error.ConfigNotFound => "config file not found; use `yam config init`",
        error.SkillConflict => "different skill already exists; move it aside before installing",
        error.SkillHomeUnavailable => "skill installation requires an absolute HOME or CLAUDE_CONFIG_DIR",
        error.SessionNotFound => "session not found; use `yam sessions list`",
        error.AmbiguousSessionName => "session name is ambiguous; use its generated ID from `yam sessions list`",
        error.InvalidSessionId => "invalid internal session ID",
        error.MultipleSessions => "multiple live sessions; use `yam sessions list` then `yam session attach <id>`",
        error.SessionAlreadyLive => "session is already live; attach to it",
        error.JournalReplayUnsupported => "journal contains a mux operation without sufficient replay data; recovery refused",
        error.InvalidCheckpointWatermark => "checkpoint sequence is not a committed journal transaction boundary",
        error.InvalidMuxEvent => "journal contains an invalid mux state transition",
        error.SessionDeleted => "session was closed or deleted in its committed journal",
        error.SessionCleanupFailed => "session stopped but durable state cleanup failed; retained files require cleanup",
        error.CheckpointAheadOfJournal => "checkpoint references missing journal facts; recovery refused",
        error.UnsupportedJournalSchema => "journal schema is not supported by this yam version",
        error.InvalidJournal => "journal is corrupt or has invalid transaction framing",
        error.JournalLimitReached => "session history is full; start a new session or delete this one (history is never silently dropped)",
        error.JournalAlreadyExists => "retained history already exists; attach the session instead of creating over it",
        error.JournalHistoryUnavailable => "cannot persist a journal whose initial in-memory history was already pruned",
        error.TooManyNodes => "pane layout reached its bounded node limit",
        error.PaneIdentityExhausted => "pane identity space is exhausted; start a new session",
        error.RequestConflict => "request ID was already used with a different command or sequence witness",
        error.RequestExpired => "request receipt expired; retry refused to prevent duplicate mutations",
        error.RequestUnsupported => "durable requests support mux mutations only, not terminal input or read-only commands",
        error.InvalidRequestReceipt => "invalid durable request envelope or journal receipt",
        error.JournalNeedsRecovery => "journal write outcome is uncertain; restart the daemon before further mutations",
        error.NestedSession => "already inside a yam session; detach first or run this command in another terminal",
        error.NotATerminal => "this command requires a terminal",
        error.TerminalTooSmall => "terminal is too small for the pane layout",
        error.NoPaneContext => "no live yam pane identity in this environment",
        error.InvalidPaneContext => "inherited yam pane identity is invalid",
        error.InvalidPaneRef => "invalid live pane reference",
        error.InvalidRun => "invalid run; use an absolute executable and cwd, at most 128 arguments and 16 KiB, and a valid task name for window run",
        error.WaitTimedOut => "pane wait deadline elapsed; the command was not canceled",
        error.NotARun => "this pane was not launched with `yam pane run` or `yam window run`",
        error.RunNotSettled => "the run has not exited and drained; wait before reaping it",
        error.InvalidReport => std.fmt.comptimePrint("report must contain 1 to {d} bytes of UTF-8 text", .{delegation.Report.max_text_bytes}),
        error.NoLiveParent => "this window has no live launching pane to receive a report",
        error.RunExitUnavailable => "the launched command's exit status is unavailable",
        error.CaptureFailed => "could not capture pane text",
        error.RunOutputFailed => "the pane's PTY output could not be drained completely",
        error.StalePaneContext => "inherited yam pane no longer exists; select a target explicitly",
        error.ConnectFailed => "session is not reachable",
        error.ForeignSession => "refusing to connect to a session owned by another user",
        error.AttachRejected => "session rejected the attach request",
        error.HandshakeTimeout => "session did not respond to the attach request",
        error.FollowNotYetImplemented => "`yam events --follow` is not implemented yet",
        error.ControlOperationFailed => "control operation could not be completed",
        error.ControlRejected => "daemon rejected the control request",
        error.InvalidControl => "invalid daemon control request",
        error.WindowNotFound => "target window does not exist; run `yam window list`",
        error.PaneNotFound => "target pane does not exist; run `yam pane list`",
        error.InvalidResize => "pane cannot be resized in that direction",
        error.SpawnFailed => "could not start the requested pane process",
        error.ControlBackpressure => "daemon control transport is busy; retry the command",
        error.InvalidControlCommand => "invalid control command or arguments",
        error.ControlWindowNotFound => "target window does not exist; run `yam window list`",
        error.ControlPaneNotFound => "target pane does not exist; run `yam pane list`",
        error.ControlInvalidResize => "pane cannot be resized in that direction",
        error.ControlSpawnFailed => "could not start the requested pane process",
        error.ControlTimeout => "timed out waiting for the daemon control response",
        error.ControlResponseTooLarge => "daemon control response exceeded the size limit",
        error.TransportBackpressure => "daemon control transport is busy; retry the command",
        else => @errorName(err),
    };
}

const PaneContext = struct {
    session: transport.SessionId,
    pane: pane_mod.LiveRef,

    fn inherited(environ: std.process.Environ) !PaneContext {
        const session = std.process.Environ.getPosix(environ, "YAM_SESSION") orelse return error.NoPaneContext;
        const pane = std.process.Environ.getPosix(environ, "YAM_PANE") orelse return error.NoPaneContext;
        return explicit(session, pane) catch return error.InvalidPaneContext;
    }

    fn explicit(session: []const u8, pane: []const u8) !PaneContext {
        return .{ .session = try transport.SessionId.parse(session), .pane = try pane_mod.LiveRef.parse(pane) };
    }
};

fn whoami(environ: std.process.Environ) !void {
    const context = try PaneContext.inherited(environ);
    const paths = try registry.Paths.init(context.session);
    const request = protocol.Control{ .version_ = protocol.Control.version, .operation = @backingInt(protocol.Control.Operation.pane_resolve), .direction = 0 };
    const target = client.requestControl(paths.socketPath().ptr, request, &context.pane.bytes) catch |err| switch (err) {
        error.ControlPaneNotFound, error.ConnectFailed => return error.StalePaneContext,
        else => return err,
    };
    var bytes: [192]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    const address: pane_mod.Address = .{ .session_id = context.session.slice(), .window_id = target.window_id, .pane_id = target.pane_id, .pane_ref = &context.pane.bytes };
    try std.json.Stringify.value(address, .{}, &writer);
    try writer.writeByte('\n');
    try writeStdout(writer.buffered());
}

fn createSession(init: std.process.Init, name: ?[:0]const u8) !void {
    try requireAttachTerminal(init);
    const shell = std.process.Environ.getPosix(init.minimal.environ, "SHELL") orelse "/bin/sh";
    return createAndAttach(shell.ptr, name);
}

fn attachCommand(init: std.process.Init, args: anytype) !void {
    const target = args.next();
    if (args.next() != null) return error.InvalidCommand;
    try requireAttachTerminal(init);
    const query = target orelse return attachRecord(try resolveDefaultSession());
    const record = resolveSession(query) catch |err| {
        if (err != error.SessionNotFound) return err;
        const id = try resolveCheckpoint(query);
        const shell = std.process.Environ.getPosix(init.minimal.environ, "SHELL") orelse "/bin/sh";
        return recoverAndAttach(shell.ptr, id);
    };
    return attachRecord(record);
}

fn sessionCommand(init: std.process.Init, args: anytype) !void {
    const action = args.next() orelse return error.InvalidCommand;
    if (std.mem.eql(u8, action, "attach")) return attachCommand(init, args);
    if (std.mem.eql(u8, action, "create")) {
        const requested = args.next();
        if (args.next() != null) return error.InvalidCommand;
        return createSession(init, requested);
    }
    if (std.mem.eql(u8, action, "inspect") or std.mem.eql(u8, action, "detach")) {
        var session_name: ?[]const u8 = null;
        if (args.next()) |flag| {
            if (!std.mem.eql(u8, flag, "--session")) return error.InvalidCommand;
            session_name = args.next() orelse return error.InvalidCommand;
            if (args.next() != null) return error.InvalidCommand;
        }
        const record = if (session_name) |name| try resolveSession(name) else try resolveDefaultSession();
        const paths = try registry.Paths.init(record.id);
        if (std.mem.eql(u8, action, "inspect")) {
            const output = try client.requestInspect(paths.socketPath().ptr, std.heap.c_allocator);
            defer std.heap.c_allocator.free(output);
            return writeStdout(output);
        }
        const request = protocol.Control{ .version_ = protocol.Control.version, .operation = @backingInt(protocol.Control.Operation.session_detach), .direction = 0 };
        _ = try client.requestControl(paths.socketPath().ptr, request, "");
        return;
    }
    if (!std.mem.eql(u8, action, "delete")) return error.UnknownSubcommand;
    const text_id = args.next() orelse return error.InvalidCommand;
    if (args.next() != null) return error.InvalidCommand;
    const record = resolveSession(text_id) catch |err| {
        if (err != error.SessionNotFound) return err;
        // Offline deletion needs no recovery/replay (including full or corrupt
        // history), but must first prove the session has no live owner.
        const id = transport.SessionId.parse(text_id) catch try resolveCheckpoint(text_id);
        const retained = try durability.Paths.init(id);
        var owner = try durability.Owner.acquire(retained.ownerPath().ptr);
        defer owner.deinit();
        try registry.prepareRestore(id);
        try durability.removeSessionChecked(retained.eventsPath().ptr);
        return;
    };
    const paths = try registry.Paths.init(record.id);
    return client.requestDelete(paths.socketPath().ptr);
}

fn skillsCommand(init: std.process.Init, args: anytype) !void {
    const action = std.meta.stringToEnum(enum { list, show, install }, args.next() orelse return error.InvalidCommand) orelse return error.UnknownSubcommand;
    switch (action) {
        .list, .show => {
            if (args.next() != null) return error.InvalidCommand;
            return writeStdout(if (action == .list) agent_skills.name ++ "\n" else agent_skills.markdown);
        },
        .install => {
            const target = std.meta.stringToEnum(agent_skills.Target, args.next() orelse return error.InvalidCommand) orelse return error.InvalidCommand;
            var project = false;
            var mode: agent_skills.Mode = .install;
            while (args.next()) |arg| {
                if (std.mem.eql(u8, arg, "--project") and !project) {
                    project = true;
                } else if (std.mem.eql(u8, arg, "--dry-run") and mode == .install) {
                    mode = .preview;
                } else return error.InvalidCommand;
            }
            var cwd: [std.posix.PATH_MAX]u8 = undefined;
            const destination = try skillDestination(init, target, project, &cwd);
            const allocator = std.heap.c_allocator;
            const path = try destination.path(allocator);
            defer allocator.free(path);
            const result = try destination.apply(init.io, mode);
            try writeStdout(@tagName(result));
            try writeStdout(": ");
            try writeStdout(path);
            try writeStdout("\n");
            if (result == .conflict) return error.SkillConflict;
        },
    }
}

fn skillDestination(init: std.process.Init, target: agent_skills.Target, project: bool, cwd: []u8) !agent_skills.Destination {
    if (project) {
        const len = try std.Io.Dir.cwd().realPath(init.io, cwd);
        return .{ .root = cwd[0..len], .platform = target.platformDir() };
    }
    const env = init.minimal.environ;
    if (target == .claude) {
        if (std.process.Environ.getPosix(env, "CLAUDE_CONFIG_DIR")) |root| {
            if (root.len != 0) {
                if (!std.Io.Dir.path.isAbsolute(root)) return error.SkillHomeUnavailable;
                return .{ .root = root, .platform = null };
            }
        }
    }
    const home = std.process.Environ.getPosix(env, "HOME") orelse return error.SkillHomeUnavailable;
    if (!std.Io.Dir.path.isAbsolute(home)) return error.SkillHomeUnavailable;
    return .{ .root = home, .platform = target.platformDir() };
}

fn configCommand(args: anytype) !void {
    const action = std.meta.stringToEnum(enum { init, list }, args.next() orelse return error.InvalidCommand) orelse return error.UnknownSubcommand;
    if (args.next() != null) return error.InvalidCommand;
    switch (action) {
        .init => return config_mod.initialize(),
        .list => {
            var bytes: [64 * 1024]u8 = undefined;
            const content = try config_mod.readCurrent(&bytes);
            try writeStdout(content);
            if (content.len == 0 or content[content.len - 1] != '\n') try writeStdout("\n");
        },
    }
}

fn sendMutation(path: [*:0]const u8, request: protocol.Control, payload: []const u8, retry: ?@import("request_receipt.zig").Request) !protocol.ControlResult {
    return if (retry) |value| client.requestControlRetry(path, request, payload, value) else client.requestControl(path, request, payload);
}

const CliTarget = struct {
    session: ?[]const u8 = null,
    window: ?u16 = null,
    pane: ?u32 = null,

    fn parseId(comptime T: type, text: []const u8) !T {
        const id = std.fmt.parseInt(T, text, 10) catch return error.InvalidCommand;
        if (id == std.math.maxInt(T)) return error.InvalidCommand;
        return id;
    }

    fn option(self: *CliTarget, value: []const u8, args: anytype, allow_pane: bool) !bool {
        if (std.mem.eql(u8, value, "--session")) {
            if (self.session != null) return error.InvalidCommand;
            self.session = args.next() orelse return error.InvalidCommand;
        } else if (std.mem.eql(u8, value, "--window")) {
            if (self.window != null) return error.InvalidCommand;
            self.window = try parseId(u16, args.next() orelse return error.InvalidCommand);
        } else if (allow_pane and std.mem.eql(u8, value, "--pane")) {
            if (self.pane != null) return error.InvalidCommand;
            self.pane = try parseId(u32, args.next() orelse return error.InvalidCommand);
        } else return false;
        return true;
    }
};

const TestArgs = struct {
    values: []const []const u8,
    index: usize = 0,

    fn next(self: *TestArgs) ?[]const u8 {
        if (self.index == self.values.len) return null;
        defer self.index += 1;
        return self.values[self.index];
    }
};

test "CLI targets reject reserved IDs and duplicate arguments" {
    for ([_][]const []const u8{
        &.{ "list", "--window", "65535" },
        &.{ "close", "--window", "65535" },
        &.{ "focus", "65535" },
        &.{ "list", "--window", "1", "--window", "2" },
    }) |values| {
        var args: TestArgs = .{ .values = values };
        try std.testing.expectError(error.InvalidCommand, windowCommand(&args, undefined, null));
    }
    for ([_][]const []const u8{
        &.{ "list", "--window", "65535" },
        &.{ "close", "4294967295" },
        &.{ "focus", "--pane", "4294967295" },
        &.{ "resize", "left", "--window", "65535" },
        &.{ "resize", "left", "5", "6" },
        &.{ "send-keys", "--pane", "4294967295" },
        &.{ "split", "-v", "--pane", "4294967295" },
        &.{ "close", "1", "--pane", "2" },
        &.{ "close", "--session" },
    }) |values| {
        var args: TestArgs = .{ .values = values };
        try std.testing.expectError(error.InvalidCommand, paneCommand(&args, undefined, null));
    }
    try std.testing.expectEqual(@as(u16, 65534), try CliTarget.parseId(u16, "65534"));
    try std.testing.expectEqual(@as(u32, 4294967294), try CliTarget.parseId(u32, "4294967294"));
}

fn windowCommand(args: anytype, environ: std.process.Environ, retry: ?@import("request_receipt.zig").Request) !void {
    const action = args.next() orelse return error.InvalidCommand;
    if (std.mem.eql(u8, action, "run")) {
        if (retry != null) return error.RequestUnsupported;
        const name = args.next() orelse return error.InvalidCommand;
        return launchRun(args, environ, name);
    }
    if (std.mem.eql(u8, action, "report") or std.mem.eql(u8, action, "reports")) {
        if (retry != null) return error.RequestUnsupported;
        return workerReports(args, environ, if (std.mem.eql(u8, action, "report")) .window_report else .window_reports);
    }
    const operation: protocol.Control.Operation = if (std.mem.eql(u8, action, "list")) .window_list else if (std.mem.eql(u8, action, "create")) .window_create else if (std.mem.eql(u8, action, "focus")) .window_select else if (std.mem.eql(u8, action, "rename")) .window_rename else if (std.mem.eql(u8, action, "close")) .window_close else return error.UnknownSubcommand;
    var argument: ?[]const u8 = null;
    var target: CliTarget = .{};
    while (args.next()) |value| {
        if (try target.option(value, args, false)) continue;
        if (argument == null) argument = value else return error.InvalidCommand;
    }
    const session_name = target.session;
    const target_window = target.window;
    var id_bytes: [2]u8 = undefined;
    if (operation == .window_create and target_window != null) return error.InvalidCommand;
    if (operation == .window_select and target_window != null) return error.InvalidCommand;
    const payload: []const u8 = switch (operation) {
        .window_create, .window_rename => argument orelse return error.InvalidCommand,
        .window_select => value: {
            const id = try CliTarget.parseId(u16, argument orelse return error.InvalidCommand);
            std.mem.writeInt(u16, &id_bytes, id, .little);
            break :value &id_bytes;
        },
        .window_close, .window_list => if (argument == null) "" else return error.InvalidCommand,
        else => unreachable,
    };
    const record = if (session_name) |name| try resolveSession(name) else try resolveDefaultSession();
    const paths = try registry.Paths.init(record.id);
    const request = protocol.Control{ .version_ = protocol.Control.version, .operation = @backingInt(operation), .direction = 0, .window_id = target_window orelse std.math.maxInt(u16) };
    if (operation == .window_list) {
        if (retry != null) return error.RequestUnsupported;
        if (argument != null) return error.InvalidCommand;
        const output = try client.requestWindowList(paths.socketPath().ptr, target_window, std.heap.c_allocator);
        defer std.heap.c_allocator.free(output);
        return writeStdout(output);
    }
    const result = try sendMutation(paths.socketPath().ptr, request, payload, retry);
    var bytes: [128]u8 = undefined;
    try writeStdout(try std.fmt.bufPrint(&bytes, "window_id={d}\npane_id={d}\n", .{ result.window_id, result.pane_id }));
}

fn workerReports(args: anytype, environ: std.process.Environ, operation: protocol.Control.Operation) !void {
    const context = try PaneContext.inherited(environ);
    const paths = try registry.Paths.init(context.session);
    const request: protocol.Control = .{ .version_ = protocol.Control.version, .operation = @backingInt(operation), .direction = 0 };
    if (operation == .window_report) {
        const kind = std.meta.stringToEnum(delegation.Report.Kind, args.next() orelse return error.InvalidCommand) orelse return error.InvalidCommand;
        const text = args.next() orelse return error.InvalidCommand;
        if (args.next() != null) return error.InvalidCommand;
        var buf: [delegation.Submission.max_bytes]u8 = undefined;
        const payload = try delegation.Submission.encode(context.pane, kind, text, &buf);
        _ = try client.requestControl(paths.socketPath().ptr, request, payload);
    } else {
        if (args.next() != null) return error.InvalidCommand;
        const output = try client.requestText(paths.socketPath().ptr, request, &context.pane.bytes, std.heap.c_allocator);
        defer std.heap.c_allocator.free(output);
        try writeStdout(output);
    }
}

fn launchRun(args: anytype, environ: std.process.Environ, window_name: ?[]const u8) !void {
    var session: ?[]const u8 = null;
    var source: ?[]const u8 = null;
    var cwd: ?[]const u8 = null;
    var direction: ?protocol.Control.Direction = null;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--")) break;
        if (std.mem.eql(u8, arg, "--session") and session == null) {
            session = args.next() orelse return error.InvalidCommand;
        } else if (std.mem.eql(u8, arg, if (window_name == null) "--beside" else "--from") and source == null) {
            source = args.next() orelse return error.InvalidCommand;
        } else if (std.mem.eql(u8, arg, "--cwd") and cwd == null) {
            cwd = args.next() orelse return error.InvalidCommand;
            if (cwd.?.len == 0) return error.InvalidRun;
        } else if (window_name == null and direction == null and (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "-h"))) {
            direction = if (arg[1] == 'v') .vertical else .horizontal;
        } else return error.InvalidCommand;
    }
    const executable = args.next() orelse return error.InvalidRun;
    const context = if (session) |id| try PaneContext.explicit(id, source orelse return error.InvalidCommand) else if (source == null) try PaneContext.inherited(environ) else return error.InvalidCommand;
    const allocator = std.heap.c_allocator;
    var payload: std.ArrayListUnmanaged(u8) = .empty;
    defer payload.deinit(allocator);
    try pane_run.appendField(&payload, allocator, &context.pane.bytes);
    if (window_name) |name| try pane_run.appendField(&payload, allocator, name);
    try pane_run.appendField(&payload, allocator, cwd orelse "");
    try pane_run.appendField(&payload, allocator, executable);
    while (args.next()) |arg| try pane_run.appendField(&payload, allocator, arg);
    _ = try pane_run.Request.decode(payload.items, if (window_name == null) .split else .window);
    const paths = try registry.Paths.init(context.session);
    const request = protocol.Control{
        .version_ = protocol.Control.version,
        .operation = @backingInt(if (window_name == null) protocol.Control.Operation.pane_run else .window_run),
        .direction = if (window_name == null) @backingInt(direction orelse .vertical) else 0,
    };
    const output = client.requestText(paths.socketPath().ptr, request, payload.items, allocator) catch |err| switch (err) {
        error.ControlPaneNotFound, error.ConnectFailed => return error.StalePaneContext,
        else => return err,
    };
    defer allocator.free(output);
    try writeStdout(output);
}

const RunPaneAction = enum { wait, capture, reap };

fn runPaneAction(args: anytype, environ: std.process.Environ, operation: RunPaneAction) !void {
    const ref = try pane_mod.LiveRef.parse(args.next() orelse return error.InvalidCommand);
    var session: ?[]const u8 = null;
    var timeout: ?u64 = null;
    var lines: ?u16 = null;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--session") and session == null) {
            session = args.next() orelse return error.InvalidCommand;
        } else if (operation == .wait and std.mem.eql(u8, arg, "--timeout-ms") and timeout == null) {
            timeout = try std.fmt.parseUnsigned(u64, args.next() orelse return error.InvalidCommand, 10);
            if (timeout.? == 0 or timeout.? > 300_000) return error.InvalidCommand;
        } else if (operation == .capture and std.mem.eql(u8, arg, "--lines") and lines == null) {
            lines = try std.fmt.parseUnsigned(u16, args.next() orelse return error.InvalidCommand, 10);
            if (lines.? == 0 or lines.? > pane_mod.Handle.max_capture_rows) return error.InvalidCommand;
        } else return error.InvalidCommand;
    }
    const id = try transport.SessionId.parse(session orelse std.process.Environ.getPosix(environ, "YAM_SESSION") orelse return error.NoPaneContext);
    const paths = try registry.Paths.init(id);
    const request = protocol.Control{ .version_ = protocol.Control.version, .operation = @backingInt(switch (operation) {
        .wait => protocol.Control.Operation.pane_run_status,
        .capture => protocol.Control.Operation.pane_capture,
        .reap => protocol.Control.Operation.pane_reap,
    }), .direction = 0 };
    if (operation == .wait) return waitPane(paths.socketPath().ptr, request, ref, timeout orelse 30_000);
    if (operation == .reap) {
        _ = try client.requestControl(paths.socketPath().ptr, request, &ref.bytes);
        return;
    }
    const capture: pane_run.CaptureRequest = .{ .ref = ref, .lines = lines orelse pane_mod.Handle.max_capture_rows };
    const output = try client.requestText(paths.socketPath().ptr, request, &capture.encode(), std.heap.c_allocator);
    defer std.heap.c_allocator.free(output);
    try writeStdout(output);
}

fn waitPane(path: [*:0]const u8, request: protocol.Control, ref: pane_mod.LiveRef, timeout_ms: u64) !void {
    const Run = @import("window.zig").Pane.Run;
    const allocator = std.heap.c_allocator;
    const deadline = client.monotonicMilliseconds() + timeout_ms;
    var status: ?Run = null;
    // Poll with short, read-only requests instead of monopolizing the
    // daemon's single control-reply slot for the duration of a command.
    while (client.monotonicMilliseconds() < deadline) {
        const reply: ?[]u8 = client.requestTextUntil(path, request, &ref.bytes, deadline, allocator) catch |err| switch (err) {
            error.ControlTimeout => break,
            error.ConnectBusy => null,
            else => return err,
        };
        if (reply) |bytes| {
            defer allocator.free(bytes);
            const parsed = try std.json.parseFromSlice(Run, allocator, bytes, .{});
            defer parsed.deinit();
            status = parsed.value;
            if (status.?.settled()) break;
        }
        const delay = @min(@as(u64, 100), deadline -| client.monotonicMilliseconds());
        if (delay > 0) _ = c.usleep(@as(c_uint, delay) * 1_000);
    }
    const timed_out = if (status) |value| !value.settled() else true;
    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try std.json.Stringify.value(.{ .timed_out = timed_out, .status = status }, .{}, &writer);
    try writer.writeByte('\n');
    try writeStdout(writer.buffered());
    if (timed_out) return error.WaitTimedOut;
    if (status.?.exit.? == .unavailable) return error.RunExitUnavailable;
    if (status.?.output == .failed) return error.RunOutputFailed;
}

fn paneCommand(args: anytype, environ: std.process.Environ, retry: ?@import("request_receipt.zig").Request) !void {
    const action = args.next() orelse return error.InvalidCommand;
    if (std.mem.eql(u8, action, "run")) {
        if (retry != null) return error.RequestUnsupported;
        return launchRun(args, environ, null);
    }
    if (std.meta.stringToEnum(RunPaneAction, action)) |operation| {
        if (retry != null) return error.RequestUnsupported;
        return runPaneAction(args, environ, operation);
    }
    if (std.mem.eql(u8, action, "list")) {
        if (retry != null) return error.RequestUnsupported;
        var target: CliTarget = .{};
        while (args.next()) |value| {
            if (!try target.option(value, args, false)) return error.InvalidCommand;
        }
        const record = if (target.session) |name| try resolveSession(name) else try resolveDefaultSession();
        const paths = try registry.Paths.init(record.id);
        const output = try client.requestPaneList(paths.socketPath().ptr, target.window, std.heap.c_allocator);
        defer std.heap.c_allocator.free(output);
        return writeStdout(output);
    }
    if (std.mem.eql(u8, action, "close") or std.mem.eql(u8, action, "focus")) {
        var target: CliTarget = .{};
        while (args.next()) |value| {
            if (try target.option(value, args, true)) continue;
            if (target.pane != null) return error.InvalidCommand;
            target.pane = try CliTarget.parseId(u32, value);
        }
        if (std.mem.eql(u8, action, "focus") and target.pane == null) return error.InvalidCommand;
        const record = if (target.session) |name| try resolveSession(name) else try resolveDefaultSession();
        const paths = try registry.Paths.init(record.id);
        const request = protocol.Control{ .version_ = protocol.Control.version, .operation = @backingInt(if (std.mem.eql(u8, action, "focus")) protocol.Control.Operation.pane_focus else .pane_close), .direction = 0, .window_id = target.window orelse std.math.maxInt(u16), .pane_id = target.pane orelse std.math.maxInt(u32) };
        _ = try sendMutation(paths.socketPath().ptr, request, "", retry);
        return;
    }
    if (std.mem.eql(u8, action, "resize")) {
        const direction_text = args.next() orelse return error.InvalidCommand;
        const direction: protocol.Control.ResizeDirection = if (std.mem.eql(u8, direction_text, "left")) .left else if (std.mem.eql(u8, direction_text, "right")) .right else if (std.mem.eql(u8, direction_text, "up")) .up else if (std.mem.eql(u8, direction_text, "down")) .down else return error.InvalidCommand;
        var amount: ?u16 = null;
        var target: CliTarget = .{};
        while (args.next()) |value| {
            if (try target.option(value, args, true)) continue;
            if (amount != null) return error.InvalidCommand;
            amount = std.fmt.parseInt(u16, value, 10) catch return error.InvalidCommand;
        }
        if (amount != null and amount.? == 0) return error.InvalidCommand;
        var payload: [3]u8 = undefined;
        payload[0] = @backingInt(direction);
        std.mem.writeInt(u16, payload[1..3], amount orelse 5, .little);
        const record = if (target.session) |name| try resolveSession(name) else try resolveDefaultSession();
        const paths = try registry.Paths.init(record.id);
        const request = protocol.Control{ .version_ = protocol.Control.version, .operation = @backingInt(protocol.Control.Operation.pane_resize), .direction = 0, .window_id = target.window orelse std.math.maxInt(u16), .pane_id = target.pane orelse std.math.maxInt(u32) };
        _ = try sendMutation(paths.socketPath().ptr, request, &payload, retry);
        return;
    }
    if (std.mem.eql(u8, action, "send-keys")) {
        if (retry != null) return error.RequestUnsupported;
        var target: CliTarget = .{};
        while (args.next()) |value| {
            if (!try target.option(value, args, true)) return error.InvalidCommand;
        }
        const input = try readStdin(std.heap.c_allocator, protocol.max_payload_bytes - @sizeOf(protocol.Control));
        defer std.heap.c_allocator.free(input);
        if (input.len == 0) return error.InvalidCommand;
        const record = if (target.session) |name| try resolveSession(name) else try resolveDefaultSession();
        const paths = try registry.Paths.init(record.id);
        const request = protocol.Control{ .version_ = protocol.Control.version, .operation = @backingInt(protocol.Control.Operation.pane_send_keys), .direction = 0, .window_id = target.window orelse std.math.maxInt(u16), .pane_id = target.pane orelse std.math.maxInt(u32) };
        _ = try client.requestControl(paths.socketPath().ptr, request, input);
        return;
    }
    if (!std.mem.eql(u8, action, "split")) return error.UnknownSubcommand;
    var direction: ?protocol.Control.Direction = null;
    var target: CliTarget = .{};
    var cwd: ?[]const u8 = null;
    var command_mode = false;
    var command_bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer command_bytes.deinit(std.heap.page_allocator);
    while (args.next()) |argument| {
        if (command_mode) {
            if (command_bytes.items.len != 0) try command_bytes.append(std.heap.page_allocator, ' ');
            try command_bytes.appendSlice(std.heap.page_allocator, argument);
        } else if (std.mem.eql(u8, argument, "--")) {
            command_mode = true;
        } else if (std.mem.eql(u8, argument, "-v") or std.mem.eql(u8, argument, "--vertical")) {
            if (direction != null) return error.InvalidCommand;
            direction = .vertical;
        } else if (std.mem.eql(u8, argument, "-h") or std.mem.eql(u8, argument, "--horizontal")) {
            if (direction != null) return error.InvalidCommand;
            direction = .horizontal;
        } else if (try target.option(argument, args, true)) {
            continue;
        } else if (std.mem.eql(u8, argument, "--cwd")) {
            if (cwd != null) return error.InvalidCommand;
            cwd = args.next() orelse return error.InvalidCommand;
        } else return error.InvalidCommand;
    }
    if (command_bytes.items.len > config_mod.Config.MaxLaunchText or (cwd != null and cwd.?.len > config_mod.Config.MaxLaunchText)) return error.InvalidCommand;
    const record = if (target.session) |name| try resolveSession(name) else try resolveDefaultSession();
    const paths = try registry.Paths.init(record.id);
    const request = protocol.Control{ .version_ = protocol.Control.version, .operation = @backingInt(protocol.Control.Operation.split), .direction = @backingInt(direction orelse return error.InvalidCommand), .window_id = target.window orelse std.math.maxInt(u16), .pane_id = target.pane orelse std.math.maxInt(u32) };
    var payload: std.ArrayListUnmanaged(u8) = .empty;
    defer payload.deinit(std.heap.page_allocator);
    try payload.appendSlice(std.heap.page_allocator, command_bytes.items);
    try payload.append(std.heap.page_allocator, 0);
    try payload.appendSlice(std.heap.page_allocator, cwd orelse "");
    const result = sendMutation(paths.socketPath().ptr, request, payload.items, retry) catch |err| switch (err) {
        error.ControlInvalidResize => return error.TerminalTooSmall,
        else => return err,
    };
    var bytes: [128]u8 = undefined;
    const output = try std.fmt.bufPrint(&bytes, "window_id={d}\npane_id={d}\n", .{ result.window_id, result.pane_id });
    try writeStdout(output);
}

fn eventsCommand(args: anytype, mode: table_mod.Mode) !void {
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
    const query = id_text orelse return error.InvalidCommand;
    const id = if (resolveSession(query)) |record| record.id else |err| if (err == error.SessionNotFound) try resolveCheckpoint(query) else return err;
    const paths = try durability.Paths.init(id);
    const events = try durability.readEvents(paths.eventsPath().ptr, std.heap.c_allocator);
    defer std.heap.c_allocator.free(events);
    var table = try table_mod.Table.init(std.heap.c_allocator, &.{ "SEQUENCE", "TIME", "EVENT", "WINDOW", "PANE", "DETAIL" }, &.{ .right, .left, .left, .right, .right, .left });
    defer table.deinit();
    var lines = std.mem.splitScalar(u8, events, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const codec = @import("journal_codec.zig");
        var terminated: [codec.max_transaction_bytes]u8 = undefined;
        if (line.len + 1 > terminated.len) return error.InvalidJournal;
        @memcpy(terminated[0..line.len], line);
        terminated[line.len] = '\n';
        const tx = try codec.decodeTransaction(terminated[0 .. line.len + 1]);
        for (tx.events[0..tx.count]) |event| {
            if (event.sequence < since) continue;
            var sequence: [32]u8 = undefined;
            var timestamp: [32]u8 = undefined;
            var window: [16]u8 = undefined;
            var pane: [16]u8 = undefined;
            var detail: [128]u8 = undefined;
            try table.addRow(&.{ try std.fmt.bufPrint(&sequence, "{d}", .{event.sequence}), formatSnapshotTime(event.wall_seconds, &timestamp), @tagName(event.kind), try std.fmt.bufPrint(&window, "{?}", .{event.target.window}), try std.fmt.bufPrint(&pane, "{?}", .{event.target.pane}), try codec.formatDetail(event.detail, &detail) });
        }
    }
    try writeTable(&table, mode);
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

fn resolveDefaultSession() !registry.Record {
    const records = try liveRecords();
    defer std.heap.c_allocator.free(records);
    if (records.len == 1) return records[0];
    if (records.len == 0) return error.SessionNotFound;
    return error.MultipleSessions;
}

fn liveRecords() ![]registry.Record {
    const discovered = try registry.discover(std.heap.c_allocator);
    defer std.heap.c_allocator.free(discovered);
    var records: std.ArrayListUnmanaged(registry.Record) = .empty;
    errdefer records.deinit(std.heap.c_allocator);
    for (discovered) |entry| if (entry.liveness == .live) try records.append(std.heap.c_allocator, entry.record);
    return records.toOwnedSlice(std.heap.c_allocator);
}

fn listSessions(mode: table_mod.Mode) !void {
    var table = try table_mod.Table.init(std.heap.c_allocator, &.{ "ID", "WINDOWS", "STATE", "SNAPSHOTTED AT" }, &.{ .left, .right, .left, .left });
    defer table.deinit();
    table.accent_column = 2; // STATE
    const records = try liveRecords();
    defer std.heap.c_allocator.free(records);
    for (records) |record| {
        const paths = durability.Paths.init(record.id) catch continue;
        const saved = checkpoint.summary(paths.checkpointPath().ptr) catch null;
        var timestamp: [32]u8 = undefined;
        var windows: [20]u8 = undefined;
        try table.addRow(&.{ record.id.slice(), try std.fmt.bufPrint(&windows, "{d}", .{record.window_count}), if (record.attached) "attached" else "detached", formatSnapshotTime(if (saved) |value| value.snapshotted_at else 0, &timestamp) });
    }
    const ids = try durability.listCheckpoints(std.heap.c_allocator);
    defer std.heap.c_allocator.free(ids);
    for (ids) |id| {
        var live = false;
        for (records) |record| {
            if (std.mem.eql(u8, record.id.slice(), id.slice())) live = true;
        }
        if (live) continue;
        const paths = durability.Paths.init(id) catch continue;
        const saved = checkpoint.summary(paths.checkpointPath().ptr) catch continue;
        var timestamp: [32]u8 = undefined;
        var windows: [20]u8 = undefined;
        try table.addRow(&.{ id.slice(), try std.fmt.bufPrint(&windows, "{d}", .{saved.windows}), "snapshotted", formatSnapshotTime(saved.snapshotted_at, &timestamp) });
    }
    if (mode != .pipe and table.cells.items.len == table.columns) return writeStdout("No sessions yet. Run 'yam' to start one.\n");
    try writeTable(&table, mode);
}

fn writeTable(table: *const table_mod.Table, mode: table_mod.Mode) !void {
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(std.heap.c_allocator);
    try table.write(&bytes, mode);
    try writeStdout(bytes.items);
}

fn readStdin(allocator: std.mem.Allocator, limit: usize) ![]u8 {
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    errdefer bytes.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const count = c.read(0, &chunk, @min(chunk.len, limit + 1 -| bytes.items.len));
        if (count < 0) return error.StdinReadFailed;
        if (count == 0) break;
        try bytes.appendSlice(allocator, chunk[0..@intCast(count)]);
        if (bytes.items.len > limit) return error.InputTooLarge;
    }
    return bytes.toOwnedSlice(allocator);
}

fn writeStdout(bytes: []const u8) !void {
    var remaining = bytes;
    while (remaining.len != 0) {
        const count = c.write(1, remaining.ptr, remaining.len);
        if (count <= 0) return error.StdoutWriteFailed;
        remaining = remaining[@intCast(count)..];
    }
}

fn formatSnapshotTime(seconds: i64, buffer: []u8) []const u8 {
    if (seconds <= 0) return "-";
    var utc: c.tm = undefined;
    const value: c.time_t = @intCast(seconds);
    if (c.gmtime_r(&value, &utc) == null) return "-";
    const length = c.strftime(buffer.ptr, buffer.len, "%Y-%m-%dT%H:%M:%SZ", &utc);
    return if (length == 0) "-" else buffer[0..length];
}

fn resolveCheckpoint(query: []const u8) !transport.SessionId {
    if (transport.SessionId.parse(query)) |id| {
        const paths = try durability.Paths.init(id);
        if (durability.hasJournal(paths.eventsPath().ptr)) return id;
    } else |_| {}
    const ids = try durability.listCheckpoints(std.heap.c_allocator);
    defer std.heap.c_allocator.free(ids);
    var match: ?transport.SessionId = null;
    for (ids) |id| {
        const paths = durability.Paths.init(id) catch continue;
        const saved = checkpoint.summary(paths.checkpointPath().ptr) catch continue;
        if (!std.mem.eql(u8, query, id.slice()) and !std.mem.eql(u8, query, saved.nameSlice())) continue;
        if (match != null) return error.AmbiguousSessionName;
        match = id;
    }
    return match orelse error.SessionNotFound;
}

fn attachRecord(record: registry.Record) !void {
    const paths = try registry.Paths.init(record.id);
    var buffer: [160]u8 = undefined;
    try client.run(paths.socketPath().ptr, attachVersionWarning(record.backend_version, build_options.version, &buffer));
}

fn attachVersionWarning(backend_version: ?registry.BackendVersion, client_version: []const u8, buffer: []u8) ?[]const u8 {
    const backend = backend_version orelse return "yam: backend version unknown (older session?)";
    if (std.mem.eql(u8, backend.slice(), client_version)) return null;
    return std.fmt.bufPrint(buffer, "yam: backend version differs ({s})", .{backend.slice()}) catch "yam: backend and client versions differ";
}

test "attach warns for a different or unreported backend build" {
    var buffer: [160]u8 = undefined;
    const backend = registry.BackendVersion.parse("dev+old").?;
    try std.testing.expect(attachVersionWarning(backend, "dev+old", &buffer) == null);
    try std.testing.expectEqualStrings("yam: backend version differs (dev+old)", attachVersionWarning(backend, "dev+new", &buffer).?);
    try std.testing.expectEqualStrings("yam: backend version unknown (older session?)", attachVersionWarning(null, "dev+new", &buffer).?);
}

fn requireAttachTerminal(init: std.process.Init) !void {
    if (std.process.Environ.getPosix(init.minimal.environ, "YAM_SESSION")) |session| {
        if (session.len != 0) return error.NestedSession;
    }
    if (!try std.Io.File.stdin().isTty(init.io)) return error.NotATerminal;
}

fn recoverAndAttach(shell: [*:0]const u8, id: transport.SessionId) !void {
    const size = try attachment.terminalSize(c.STDIN_FILENO, attachment.graphicsMode());
    var value = try daemon.Daemon.restore(std.heap.c_allocator, size, id);
    try forkAndAttach(&value, shell);
}

fn createAndAttach(shell: [*:0]const u8, name: ?[:0]const u8) !void {
    const size = try attachment.terminalSize(c.STDIN_FILENO, attachment.graphicsMode());
    var value = try daemon.Daemon.prepareNew(std.heap.c_allocator, size, name orelse "session");
    try forkAndAttach(&value, shell);
}

fn forkAndAttach(value: *daemon.Daemon, shell: [*:0]const u8) !void {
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
    try client.run(value.paths.socketPath().ptr, null);
}
