const std = @import("std");
const ansi = @import("ansi.zig");
const attachment = @import("attachment.zig");
const client = @import("client.zig");
const daemon = @import("daemon.zig");
const frame = @import("frame.zig");
const journal = @import("journal.zig");
const layout = @import("layout.zig");
const protocol = @import("protocol.zig");
const transport = @import("transport.zig");

const c = @import("c");

const hot_path_iterations: u64 = 100_000;
const render_iterations: u64 = 20_000;
const lifecycle_iterations: u64 = 20;
const shell = "/bin/sh";

pub fn main() !void {
    std.debug.print("## yam performance benchmarks\n\n", .{});
    std.debug.print("ReleaseFast · {d} hot-path / {d} render-pipeline / {d} lifecycle iterations · comparative results only (not a shared-CI latency SLO).\n\n", .{ hot_path_iterations, render_iterations, lifecycle_iterations });
    std.debug.print("| Benchmark | ns/op | ops/s |\n| --- | ---: | ---: |\n", .{});

    try benchmarkDaemonStartup();
    try benchmarkAttachHandshake();
    try benchmarkProtocol();
    try benchmarkJournal();
    try benchmarkRelayout();
    try benchmarkAnsiDiff();
    try benchmarkAnsiDirtyRow();
    try benchmarkIncrementalRender();
    try benchmarkControlLatency();
}

/// Measures create-to-ready: registry/state setup, listener creation, initial
/// PTY/libghostty startup, and a successful authoritative ping response.
fn benchmarkDaemonStartup() !void {
    var total_ns: u64 = 0;
    for (0..lifecycle_iterations) |_| {
        // Include listener and durable state setup, as the CLI does. The
        // daemon publishes discovery when its initial window is installed.
        const started = monotonicNanoseconds();
        var value = try daemon.Daemon.prepareNew(std.heap.page_allocator, .{ .columns = 80, .rows = 24 }, "session");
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

/// Both control requests include connection setup and acknowledgement. Send-keys
/// queues live PTY input; rename commits to the journal and publishes a
/// checkpoint. Samples are sequential on one warm daemon, not a shared-CI SLO.
fn benchmarkControlLatency() !void {
    const samples = 100;
    var value = try daemon.Daemon.create(std.heap.page_allocator, .{ .columns = 80, .rows = 24 });
    const thread = try std.Thread.spawn(.{}, runDaemon, .{&value});
    try waitUntilReady(&value);
    var send_times: [samples]u64 = undefined;
    var rename_times: [samples]u64 = undefined;
    var request: protocol.Control = .{ .version_ = protocol.Control.version, .operation = @backingInt(protocol.Control.Operation.pane_send_keys), .direction = 0 };
    for (0..samples) |i| {
        const started = monotonicNanoseconds();
        _ = try client.requestControl(value.paths.socketPath().ptr, request, "x");
        send_times[i] = monotonicNanoseconds() - started;
    }
    request.operation = @backingInt(protocol.Control.Operation.window_rename);
    for (0..samples) |i| {
        const started = monotonicNanoseconds();
        _ = try client.requestControl(value.paths.socketPath().ptr, request, if (i % 2 == 0) "bench-a" else "bench-b");
        rename_times[i] = monotonicNanoseconds() - started;
    }
    try deleteDaemon(&value);
    thread.join();
    value.deinit();
    // Keep these out of the ns/op + ops/s table parsed by compare-benchmarks.py.
    std.debug.print("\nEnd-to-end control latency (100 sequential requests):\n", .{});
    reportPercentiles("send-keys (live PTY, no journal or checkpoint)", &send_times);
    reportPercentiles("window rename (journal and checkpoint)", &rename_times);
}

fn reportPercentiles(name: []const u8, times: []u64) void {
    std.mem.sort(u64, times, {}, std.sort.asc(u64));
    // Nearest-rank percentiles, with one-based ranks.
    std.debug.print("- {s}: p50 {d} ns, p95 {d} ns\n", .{ name, times[(times.len * 50 + 99) / 100 - 1], times[(times.len * 95 + 99) / 100 - 1] });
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
    // Scroll bookkeeping is non-strict; this in-memory benchmark does no file I/O.
    const started = monotonicNanoseconds();
    for (0..hot_path_iterations) |index| {
        const sequence = try log.append(.pane_scrolled, .{ .window = 1, .pane = 2 }, .{ .scroll_offset = index % 4096 });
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

fn benchmarkAnsiDirtyRow() !void {
    var previous = try frame.Frame.init(std.heap.page_allocator, 120, 40);
    defer previous.deinit();
    var next = try frame.Frame.init(std.heap.page_allocator, 120, 40);
    defer next.deinit();
    try next.set(60, 20, "x", .text, .{ .foreground = .{ .indexed = 14 } });
    var damage = try frame.Damage.init(std.heap.page_allocator, 40);
    defer damage.deinit();
    damage.mark(20);
    var output: ansi.Buffer = .empty;
    defer output.deinit(std.heap.page_allocator);

    const started = monotonicNanoseconds();
    for (0..hot_path_iterations) |_| {
        output.clearRetainingCapacity();
        try ansi.presentDamaged(std.heap.page_allocator, &previous, &next, &damage, &output);
        std.mem.doNotOptimizeAway(output.items.len);
    }
    report("120x40 ANSI single-cell dirty row", hot_path_iterations, monotonicNanoseconds() - started);
}

/// Measures the incremental semantic path after extraction: replace one pane
/// row, compose it into the desired frame, diff that row, and commit it to the
/// presented frame. Alternating content prevents an unchanged fast path.
fn benchmarkIncrementalRender() !void {
    const bounds = frame.Rect{ .x = 0, .y = 0, .width = 120, .height = 40 };
    var pane = try frame.Frame.init(std.heap.page_allocator, 120, 40);
    defer pane.deinit();
    var desired = try frame.Frame.init(std.heap.page_allocator, 120, 40);
    defer desired.deinit();
    var presented = try frame.Frame.init(std.heap.page_allocator, 120, 40);
    defer presented.deinit();
    var damage = try frame.Damage.init(std.heap.page_allocator, 40);
    defer damage.deinit();
    damage.mark(20);
    var output: ansi.Buffer = .empty;
    defer output.deinit(std.heap.page_allocator);

    const started = monotonicNanoseconds();
    for (0..render_iterations) |index| {
        pane.clearRow(20);
        try pane.set(60, 20, if (index % 2 == 0) "x" else "y", .text, .{ .foreground = .{ .indexed = 14 } });
        desired.clearRow(20);
        try desired.blitRow(bounds, &pane, bounds, 20);
        output.clearRetainingCapacity();
        try ansi.presentDamaged(std.heap.page_allocator, &presented, &desired, &damage, &output);
        try presented.copyDamagedFrom(&desired, &damage);
        std.mem.doNotOptimizeAway(output.items.len);
    }
    report("120x40 incremental row compose/present", render_iterations, monotonicNanoseconds() - started);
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
