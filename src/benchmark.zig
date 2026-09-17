const std = @import("std");
const ansi = @import("ansi.zig");
const attachment = @import("attachment.zig");
const daemon = @import("daemon.zig");
const frame = @import("frame.zig");
const journal = @import("journal.zig");
const layout = @import("layout.zig");
const protocol = @import("protocol.zig");
const transport = @import("transport.zig");

const c = @cImport({
    @cInclude("poll.h");
    @cInclude("time.h");
    @cInclude("unistd.h");
});

const hot_path_iterations: u64 = 100_000;
const lifecycle_iterations: u64 = 20;
const shell = "/bin/sh";

pub fn main() !void {
    std.debug.print("## Yam performance benchmarks\n\n", .{});
    std.debug.print("ReleaseFast · {d} hot-path / {d} lifecycle iterations · comparative results only (not a shared-CI latency SLO).\n\n", .{ hot_path_iterations, lifecycle_iterations });
    std.debug.print("| Benchmark | ns/op | ops/s |\n| --- | ---: | ---: |\n", .{});

    try benchmarkDaemonStartup();
    try benchmarkAttachHandshake();
    try benchmarkProtocol();
    try benchmarkJournal();
    try benchmarkRelayout();
    try benchmarkAnsiDiff();
}

/// Measures create-to-ready: registry/state setup, listener creation, initial
/// PTY/libghostty startup, and a successful authoritative ping response.
fn benchmarkDaemonStartup() !void {
    var total_ns: u64 = 0;
    for (0..lifecycle_iterations) |_| {
        // Construction creates the listener and publishes metadata, so it is
        // part of startup. Teardown is deliberately outside the timed region.
        const started = monotonicNanoseconds();
        var value = try daemon.Daemon.create(std.heap.page_allocator, .{ .columns = 80, .rows = 24 });
        const thread = try std.Thread.spawn(.{}, runDaemon, .{&value});
        try waitUntilReady(&value);
        total_ns += monotonicNanoseconds() - started;

        try deleteDaemon(&value);
        thread.join();
        value.deinit();
    }
    report("daemon startup to ready (teardown excluded)", lifecycle_iterations, total_ns);
}

/// Measures a client socket connect, framed attach, and daemon acknowledgement
/// after the daemon is already live. It deliberately excludes daemon startup.
fn benchmarkAttachHandshake() !void {
    var total_ns: u64 = 0;
    for (0..lifecycle_iterations) |_| {
        var value = try daemon.Daemon.create(std.heap.page_allocator, .{ .columns = 80, .rows = 24 });
        const thread = try std.Thread.spawn(.{}, runDaemon, .{&value});
        try waitUntilReady(&value);

        {
            const started = monotonicNanoseconds();
            var connection = try transport.Connection.connect(value.paths.socketPath().ptr);
            defer connection.deinit();
            try sendAttach(&connection);
            try awaitAccepted(&connection);
            total_ns += monotonicNanoseconds() - started;

            try sendDelete(&connection);
            try awaitAccepted(&connection);
        }
        thread.join();
        value.deinit();
    }
    report("daemon attach handshake", lifecycle_iterations, total_ns);
}

fn benchmarkProtocol() !void {
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(std.heap.page_allocator);
    const started = monotonicNanoseconds();
    for (0..hot_path_iterations) |_| {
        bytes.clearRetainingCapacity();
        try protocol.encodeFixed(protocol.Resize, .resize, .{ .columns_le = 120, .rows_le = 40 }, &bytes, std.heap.page_allocator);
        const decoded = (try protocol.decode(&bytes)).?;
        const resize = std.mem.bytesAsValue(protocol.Resize, decoded.payload).*;
        std.mem.doNotOptimizeAway(resize);
        protocol.consume(&bytes, decoded);
    }
    report("protocol resize encode/decode", hot_path_iterations, monotonicNanoseconds() - started);
}

fn benchmarkJournal() !void {
    var log = journal.Log.init(std.heap.page_allocator);
    defer log.deinit();
    try log.events.ensureTotalCapacity(std.heap.page_allocator, @intCast(hot_path_iterations));
    const started = monotonicNanoseconds();
    for (0..hot_path_iterations) |index| {
        const sequence = try log.append(.pane_input_accepted, .{ .window = 1, .pane = 2 }, .{ .bytes = index % 4096 });
        std.mem.doNotOptimizeAway(sequence);
    }
    report("journal in-memory append", hot_path_iterations, monotonicNanoseconds() - started);
}

fn benchmarkRelayout() !void {
    var tree = layout.Tree.init(std.heap.page_allocator);
    defer tree.deinit();
    var pane = try tree.createInitialPane();
    for (0..7) |index| pane = try tree.splitPane(pane, if (index % 2 == 0) .vertical else .horizontal);

    var rects: std.AutoHashMapUnmanaged(layout.PaneId, layout.Rect) = .empty;
    defer rects.deinit(std.heap.page_allocator);
    var separators: std.ArrayListUnmanaged(layout.Separator) = .empty;
    defer separators.deinit(std.heap.page_allocator);
    const started = monotonicNanoseconds();
    for (0..hot_path_iterations) |_| {
        try tree.assignRects(.{ .x = 0, .y = 0, .width = 120, .height = 40 }, &rects, &separators);
        std.mem.doNotOptimizeAway(rects.count());
    }
    report("8-pane layout relayout", hot_path_iterations, monotonicNanoseconds() - started);
}

fn benchmarkAnsiDiff() !void {
    var previous = try frame.Frame.init(std.heap.page_allocator, 120, 40);
    defer previous.deinit();
    var next = try frame.Frame.init(std.heap.page_allocator, 120, 40);
    defer next.deinit();
    try next.set(60, 20, "x", .text, .{ .foreground = .{ .indexed = 14 } });
    var output: ansi.Buffer = .empty;
    defer output.deinit(std.heap.page_allocator);

    const started = monotonicNanoseconds();
    for (0..hot_path_iterations) |_| {
        output.clearRetainingCapacity();
        try ansi.present(std.heap.page_allocator, &previous, &next, &output);
        std.mem.doNotOptimizeAway(output.items.len);
    }
    report("120x40 ANSI single-cell diff", hot_path_iterations, monotonicNanoseconds() - started);
}

fn runDaemon(value: *daemon.Daemon) void {
    value.run(shell.ptr) catch |err| std.debug.panic("benchmark daemon failed: {t}", .{err});
}

/// Uses the ordinary authenticated socket command to stop a benchmark daemon.
/// Callers invoke this only after their timed region has completed.
fn deleteDaemon(value: *const daemon.Daemon) !void {
    var connection = try transport.Connection.connect(value.paths.socketPath().ptr);
    defer connection.deinit();
    try sendAttach(&connection);
    try awaitAccepted(&connection);
    try sendDelete(&connection);
    try awaitAccepted(&connection);
}

fn waitUntilReady(value: *const daemon.Daemon) !void {
    for (0..100) |_| {
        if (transport.reachable(value.paths.socketPath().ptr)) return;
        _ = c.usleep(1_000);
    }
    return error.BenchmarkDaemonNotReady;
}

fn sendAttach(connection: *transport.Connection) !void {
    var message: std.ArrayListUnmanaged(u8) = .empty;
    defer message.deinit(std.heap.page_allocator);
    try protocol.encodeFixed(protocol.Attach, .attach, protocol.Attach.init(80, 24), &message, std.heap.page_allocator);
    if (try connection.write(message.items) != message.items.len) return error.BenchmarkBackpressure;
}

fn sendDelete(connection: *transport.Connection) !void {
    var message: std.ArrayListUnmanaged(u8) = .empty;
    defer message.deinit(std.heap.page_allocator);
    try protocol.encodeBytes(.delete, "", &message, std.heap.page_allocator);
    if (try connection.write(message.items) != message.items.len) return error.BenchmarkBackpressure;
}

fn awaitAccepted(connection: *transport.Connection) !void {
    var received: std.ArrayListUnmanaged(u8) = .empty;
    defer received.deinit(std.heap.page_allocator);
    for (0..100) |_| {
        var fds = [_]c.pollfd{.{ .fd = connection.fd(), .events = c.POLLIN, .revents = 0 }};
        if (c.poll(&fds, 1, 50) <= 0) continue;
        _ = try connection.readInto(&received, std.heap.page_allocator);
        while (try protocol.decode(&received)) |message| {
            const accepted = message.tag == .accepted and message.payload.len == 0;
            protocol.consume(&received, message);
            if (accepted) return;
        }
    }
    return error.BenchmarkAttachTimedOut;
}

fn monotonicNanoseconds() u64 {
    var value: c.timespec = undefined;
    std.debug.assert(c.clock_gettime(c.CLOCK_MONOTONIC, &value) == 0);
    return @as(u64, @intCast(value.tv_sec)) * std.time.ns_per_s + @as(u64, @intCast(value.tv_nsec));
}

fn report(name: []const u8, operations: u64, elapsed_ns: u64) void {
    const ns_per_operation = @as(f64, @floatFromInt(elapsed_ns)) / @as(f64, @floatFromInt(operations));
    const operations_per_second = @as(f64, @floatFromInt(operations)) * @as(f64, @floatFromInt(std.time.ns_per_s)) / @as(f64, @floatFromInt(elapsed_ns));
    std.debug.print("| {s} | {d:.1} | {d:.0} |\n", .{ name, ns_per_operation, operations_per_second });
}
