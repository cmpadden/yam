const std = @import("std");
const dst = @import("verify_dst.zig");

/// Standalone deterministic simulator CLI (`zig build verify -- --seeds 500 --steps 120`).
pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.c_allocator;
    var seeds: u64 = 250;
    var start_seed: u64 = 1;
    var steps: usize = 120;

    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--seeds")) {
            const val = args.next() orelse return error.MissingArgument;
            seeds = try std.fmt.parseInt(u64, val, 10);
        } else if (std.mem.eql(u8, arg, "--seed")) {
            const val = args.next() orelse return error.MissingArgument;
            start_seed = try std.fmt.parseInt(u64, val, 10);
            seeds = 1;
        } else if (std.mem.eql(u8, arg, "--steps")) {
            const val = args.next() orelse return error.MissingArgument;
            steps = try std.fmt.parseInt(usize, val, 10);
        }
    }

    var total: dst.SimulationStats = .{};
    for (0..seeds) |offset| {
        const seed = start_seed + offset;
        const stats = dst.runSeed(allocator, seed, steps) catch |err| {
            std.debug.print("DST FAILURE on seed={d}: {t}\n", .{ seed, err });
            return err;
        };
        dst.runTransportSeed(allocator, seed, 64) catch |err| {
            std.debug.print("DST TRANSPORT FAILURE on seed={d}: {t}\n", .{ seed, err });
            return err;
        };
        total.steps += stats.steps;
        total.commits += stats.commits;
        total.checkpoints += stats.checkpoints;
        total.crashes += stats.crashes;
        total.receipt_retries += stats.receipt_retries;
        total.layout_checks += stats.layout_checks;
    }

    std.debug.print(
        "DST passed: {d} seeds (start={d}), {d} steps, {d} commits, {d} checkpoints, {d} simulated crashes, {d} receipt checks, {d} layout partition proofs\n",
        .{ seeds, start_seed, total.steps, total.commits, total.checkpoints, total.crashes, total.receipt_retries, total.layout_checks },
    );
}
