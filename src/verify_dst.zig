const std = @import("std");
const checkpoint = @import("checkpoint.zig");
const codec = @import("journal_codec.zig");
const layout = @import("layout.zig");
const mux_geometry = @import("mux_geometry.zig");
const mux_replay = @import("mux_replay.zig");
const output_queue = @import("output_queue.zig");
const protocol = @import("protocol.zig");
const receipts = @import("request_receipt.zig");
const session_mod = @import("session.zig");
const window_mod = @import("window.zig");

/// Simulated durable filesystem for deterministic crash-recovery testing.
/// Separates fsynced bytes from volatile page-cache bytes and models atomic
/// rename from `checkpoint.tmp` -> `checkpoint`.
pub const VirtualDisk = struct {
    allocator: std.mem.Allocator,
    events_synced: std.ArrayListUnmanaged(u8) = .empty,
    events_volatile: std.ArrayListUnmanaged(u8) = .empty,
    checkpoint_synced: ?[]u8 = null,
    checkpoint_tmp: ?[]u8 = null,

    pub const AppendFault = enum {
        none,
        /// Write a proper prefix of the JSONL line without trailing newline.
        torn_final_line,
        /// Buffer only in volatile memory; lost on crash.
        unflushed_before_sync,
        /// Commit fully to synced storage, but report uncertain outcome.
        uncertain_after_sync,
    };

    pub const CheckpointFault = enum {
        none,
        /// Crash after staging checkpoint.tmp, before atomic rename.
        crash_before_rename,
        /// Corrupt synced checkpoint bytes so recovery must fall back to log.
        corrupt_checkpoint,
    };

    pub fn init(allocator: std.mem.Allocator) VirtualDisk {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *VirtualDisk) void {
        self.events_synced.deinit(self.allocator);
        self.events_volatile.deinit(self.allocator);
        if (self.checkpoint_synced) |buf| self.allocator.free(buf);
        if (self.checkpoint_tmp) |buf| self.allocator.free(buf);
        self.* = undefined;
    }

    pub fn appendTransaction(self: *VirtualDisk, line: []const u8, fault: AppendFault, rng: std.Random) !void {
        switch (fault) {
            .none => {
                // Flush any prior buffered writes before syncing this mux tx.
                if (self.events_volatile.items.len != 0) {
                    try self.events_synced.appendSlice(self.allocator, self.events_volatile.items);
                    self.events_volatile.clearRetainingCapacity();
                }
                try self.events_synced.appendSlice(self.allocator, line);
            },
            .torn_final_line => {
                const cut = rng.intRangeAtMost(usize, 1, @max(1, line.len -| 2));
                try self.events_synced.appendSlice(self.allocator, line[0..cut]);
                return error.SimulatedCrash;
            },
            .unflushed_before_sync => {
                try self.events_volatile.appendSlice(self.allocator, line);
                return error.SimulatedCrash;
            },
            .uncertain_after_sync => {
                try self.events_synced.appendSlice(self.allocator, line);
                return error.UncertainWrite;
            },
        }
    }

    pub fn publishCheckpoint(self: *VirtualDisk, bytes: []const u8, fault: CheckpointFault, rng: std.Random) !void {
        if (self.checkpoint_tmp) |old| {
            self.allocator.free(old);
            self.checkpoint_tmp = null;
        }
        self.checkpoint_tmp = try self.allocator.dupe(u8, bytes);
        switch (fault) {
            .none => {
                if (self.checkpoint_synced) |old| self.allocator.free(old);
                self.checkpoint_synced = self.checkpoint_tmp;
                self.checkpoint_tmp = null;
            },
            .crash_before_rename => return error.SimulatedCrash,
            .corrupt_checkpoint => {
                if (self.checkpoint_synced) |old| self.allocator.free(old);
                const cut = rng.intRangeAtMost(usize, 1, @max(1, bytes.len / 2));
                const broken = try self.allocator.dupe(u8, bytes[0..cut]);
                broken[0] ^= 0xff;
                self.checkpoint_synced = broken;
                self.allocator.free(self.checkpoint_tmp.?);
                self.checkpoint_tmp = null;
            },
        }
    }

    /// Discard volatile page cache while preserving synced journal, synced
    /// checkpoint, and any orphaned `checkpoint.tmp`.
    pub fn crash(self: *VirtualDisk) void {
        self.events_volatile.clearRetainingCapacity();
    }
};

pub const RecoveredState = struct {
    session: session_mod.Session,
    last_sequence: u64,
    used_checkpoint: bool,
    truncated_tail: bool,
    receipts_cache: receipts.Cache,

    pub fn deinit(self: *RecoveredState) void {
        self.session.deinit();
        self.* = undefined;
    }
};

/// Replays the entire synced journal from sequence 1, validating sequence
/// contiguity and discarding a torn final line if present.
pub fn recoverFromJournalOnly(allocator: std.mem.Allocator, disk: *VirtualDisk) !RecoveredState {
    var session = session_mod.Session.initForRestore(allocator);
    errdefer session.deinit();
    var cache: receipts.Cache = .{};
    var expected_seq: u64 = 1;
    var valid_len: usize = 0;
    var truncated_tail = false;

    var pos: usize = 0;
    const raw = disk.events_synced.items;
    while (pos < raw.len) {
        const nl = std.mem.indexOfScalarPos(u8, raw, pos, '\n');
        const end = if (nl) |n| n + 1 else raw.len;
        const line = raw[pos..end];
        if (line.len == 0) break;
        var batch = codec.decodeTransaction(line) catch |err| {
            // Only an incomplete/corrupt final record may be truncated.
            if (nl == null or end >= raw.len) {
                truncated_tail = true;
                break;
            }
            return err;
        };
        if (batch.count == 0 or batch.events[0].sequence != expected_seq) return error.NonContiguousJournal;
        for (batch.events[0..batch.count], 0..) |ev, idx| {
            if (ev.sequence != expected_seq + idx) return error.NonContiguousJournal;
        }
        try mux_replay.apply(&session, batch.events[0..batch.count]);
        expected_seq += batch.count;
        if (batch.receipt) |receipt| {
            try cache.remember(receipt, expected_seq - 1);
        }
        pos = end;
        valid_len = pos;
    }

    if (truncated_tail) {
        disk.events_synced.items.len = valid_len;
    }
    session.journal.next_sequence = expected_seq;
    session.journal.requests = cache;
    return .{
        .session = session,
        .last_sequence = expected_seq - 1,
        .used_checkpoint = false,
        .truncated_tail = truncated_tail,
        .receipts_cache = cache,
    };
}

/// Recovers from `checkpoint_synced` + journal tail when the checkpoint is
/// valid and lands on a committed transaction boundary, falling back cleanly
/// to full journal replay when the checkpoint is missing, corrupt, or invalid.
pub fn recoverWithCheckpoint(allocator: std.mem.Allocator, disk: *VirtualDisk) !RecoveredState {
    // First validate/truncate any torn final line and find exact committed
    // transaction boundaries.
    var full = try recoverFromJournalOnly(allocator, disk);
    errdefer full.deinit();

    const cp_bytes = disk.checkpoint_synced orelse return full;

    var candidate = session_mod.Session.initForRestore(allocator);
    errdefer candidate.deinit();
    const summary = checkpoint.restoreBytes(cp_bytes, &candidate) catch {
        candidate.deinit();
        return full;
    };
    const applied_seq = summary.applied_sequence orelse {
        candidate.deinit();
        return full;
    };
    if (applied_seq > full.last_sequence) {
        // Reject a checkpoint ahead of retained facts; full journal is authoritative.
        candidate.deinit();
        return full;
    }

    // Apply only transactions strictly after applied_seq and
    // verify the watermark fell on an exact committed transaction boundary.
    var watermark_matched = (applied_seq == 0);
    var pos: usize = 0;
    const raw = disk.events_synced.items;
    while (pos < raw.len) {
        const nl = std.mem.indexOfScalarPos(u8, raw, pos, '\n');
        const end = if (nl) |n| n + 1 else raw.len;
        const line = raw[pos..end];
        pos = end;
        if (line.len == 0) break;
        var batch = try codec.decodeTransaction(line);
        const batch_first = batch.events[0].sequence;
        const batch_last = batch.events[batch.count - 1].sequence;
        if (batch_last == applied_seq) {
            watermark_matched = true;
            continue;
        }
        if (batch_first > applied_seq) {
            if (!watermark_matched) {
                candidate.deinit();
                return full;
            }
            try mux_replay.apply(&candidate, batch.events[0..batch.count]);
        }
    }
    if (!watermark_matched) {
        candidate.deinit();
        return full;
    }

    candidate.journal.next_sequence = full.last_sequence + 1;
    candidate.journal.requests = full.receipts_cache;

    // Refinement check: checkpoint + tail MUST match full journal replay!
    try assertSessionsEquivalent(allocator, &full.session, &candidate);

    full.session.deinit();
    full.session = candidate;
    full.used_checkpoint = true;
    return full;
}

/// Asserts exact structural equivalence between two sessions: session name,
/// active window, window ordering, window names, pane IDs, focused panes, and
/// canonical layout trees + ratios.
pub fn assertSessionsEquivalent(allocator: std.mem.Allocator, a: *const session_mod.Session, b: *const session_mod.Session) !void {
    try std.testing.expectEqualStrings(a.nameSlice(), b.nameSlice());
    try std.testing.expectEqual(a.order_len, b.order_len);
    try std.testing.expectEqual(a.active_window, b.active_window);
    for (0..a.order_len) |i| {
        const id = a.order[i];
        try std.testing.expectEqual(id, b.order[i]);
        const wa = a.windows[id] orelse return error.MissingWindowA;
        const wb = b.windows[id] orelse return error.MissingWindowB;
        try std.testing.expectEqualStrings(wa.nameSlice(), wb.nameSlice());
        try std.testing.expectEqual(wa.focused_pane, wb.focused_pane);
        try std.testing.expectEqual(wa.paneCount(), wb.paneCount());
        var ca = try wa.tree.cloneLive(allocator);
        defer ca.deinit();
        var cb = try wb.tree.cloneLive(allocator);
        defer cb.deinit();
        try std.testing.expectEqual(ca.next_pane_id, cb.next_pane_id);
        try std.testing.expectEqual(ca.nodes.items.len, cb.nodes.items.len);
        for (ca.nodes.items, cb.nodes.items) |na, nb| {
            try std.testing.expectEqual(na, nb);
        }
    }
}

/// Proves the Layout Partition Theorem for `tree` at `bounds`: whenever
/// `assignRects` succeeds, all pane rects (width >= 1, height >= 1) and
/// separator rects are pairwise disjoint and cover 100% of every cell in
/// `bounds` with zero overlaps and zero uncovered gaps.
pub fn assertLayoutPartitionsBounds(allocator: std.mem.Allocator, tree: *const layout.Tree, bounds: layout.Rect) !void {
    var rects: std.AutoHashMapUnmanaged(layout.PaneId, layout.Rect) = .empty;
    defer rects.deinit(allocator);
    var seps: std.ArrayListUnmanaged(layout.Separator) = .empty;
    defer seps.deinit(allocator);

    tree.assignRects(bounds, &rects, &seps) catch |err| switch (err) {
        error.TerminalTooSmall => return,
        else => return err,
    };

    const area = @as(usize, bounds.width) * @as(usize, bounds.height);
    const covered = try allocator.alloc(u8, area);
    defer allocator.free(covered);
    @memset(covered, 0);

    var it = rects.valueIterator();
    while (it.next()) |r| {
        try std.testing.expect(r.width >= 1 and r.height >= 1);
        try std.testing.expect(r.x >= bounds.x and r.y >= bounds.y);
        try std.testing.expect(r.right() <= bounds.right() and r.bottom() <= bounds.bottom());
        for (r.y..r.bottom()) |y| {
            for (r.x..r.right()) |x| {
                const idx = (y - bounds.y) * bounds.width + (x - bounds.x);
                if (covered[idx] != 0) return error.LayoutOverlap;
                covered[idx] = 1;
            }
        }
    }

    for (seps.items) |sep| {
        const r = sep.rect;
        try std.testing.expect(r.width >= 1 and r.height >= 1);
        try std.testing.expect(r.x >= bounds.x and r.y >= bounds.y);
        try std.testing.expect(r.right() <= bounds.right() and r.bottom() <= bounds.bottom());
        for (r.y..r.bottom()) |y| {
            for (r.x..r.right()) |x| {
                const idx = (y - bounds.y) * bounds.width + (x - bounds.x);
                if (covered[idx] != 0) return error.LayoutSeparatorOverlap;
                covered[idx] = 2;
            }
        }
    }

    for (covered) |cell| {
        if (cell == 0) return error.LayoutUncoveredGap;
    }
}

pub const SimulationStats = struct {
    steps: usize = 0,
    commits: usize = 0,
    checkpoints: usize = 0,
    crashes: usize = 0,
    receipt_retries: usize = 0,
    layout_checks: usize = 0,
};

const TrackedReceipt = struct {
    request: receipts.Request,
    digest: [32]u8,
    outcome: receipts.Outcome,
    commit_seq: u64,
};

/// Run one complete deterministic simulation for `seed` over `steps` random
/// adversarial transitions, verifying durability, checkpoint refinement,
/// layout partitioning, and idempotent receipt semantics at every step.
pub fn runSeed(allocator: std.mem.Allocator, seed: u64, steps: usize) !SimulationStats {
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    var stats: SimulationStats = .{};

    var disk = VirtualDisk.init(allocator);
    defer disk.deinit();

    // Live session + initial durable commit (session_created + session_named + window_created + window_selected).
    var live = session_mod.Session.initForRestore(allocator);
    defer live.deinit();

    var next_seq: u64 = 1;
    var clock_sec: i64 = 1_700_000_000;
    var next_req_id: u64 = 1;
    var known_receipts: std.ArrayListUnmanaged(TrackedReceipt) = .empty;
    defer known_receipts.deinit(allocator);

    var tx_buf: [codec.max_transaction_bytes]u8 = undefined;
    {
        var init_events = [_]codec.Event{
            .{ .sequence = next_seq, .monotonic_ns = 1, .wall_seconds = clock_sec, .kind = .session_created },
            .{ .sequence = next_seq + 1, .monotonic_ns = 2, .wall_seconds = clock_sec, .kind = .session_named, .detail = .{ .window_name = makeName("sim") } },
            .{ .sequence = next_seq + 2, .monotonic_ns = 3, .wall_seconds = clock_sec, .kind = .window_created, .target = .{ .window = 0 }, .detail = .{ .window_name = makeName("main") } },
            .{ .sequence = next_seq + 3, .monotonic_ns = 4, .wall_seconds = clock_sec, .kind = .window_selected, .target = .{ .window = 0 } },
        };
        for (&init_events, 0..) |*ev, idx| {
            ev.batch_index = @intCast(idx);
            ev.batch_count = init_events.len;
        }
        const line = try codec.encodeCommit(&init_events, null, &tx_buf);
        try disk.appendTransaction(line, .none, rng);
        try mux_replay.apply(&live, &init_events);
        next_seq += init_events.len;
        live.journal.next_sequence = next_seq;
        stats.commits += 1;
    }

    const test_bounds = [_]layout.Rect{
        .{ .x = 0, .y = 0, .width = 80, .height = 24 },
        .{ .x = 0, .y = 0, .width = 121, .height = 37 },
        .{ .x = 0, .y = 0, .width = 33, .height = 11 },
    };

    for (0..steps) |step| {
        stats.steps += 1;
        clock_sec += 1;
        const action = rng.intRangeAtMost(u8, 0, 11);

        switch (action) {
            // 0, 1: Create window (optionally carrying a retry receipt).
            0, 1 => {
                if (live.openCount() < session_mod.MaxWindows) {
                    const id = try live.availableWindow();
                    var name_buf: [24]u8 = undefined;
                    const wname = try std.fmt.bufPrint(&name_buf, "w{d}-{d}", .{ id, step });
                    var events = [_]codec.Event{
                        .{ .sequence = next_seq, .monotonic_ns = @intCast(step), .wall_seconds = clock_sec, .kind = .window_created, .target = .{ .window = id }, .detail = .{ .window_name = makeName(wname) }, .batch_index = 0, .batch_count = 2 },
                        .{ .sequence = next_seq + 1, .monotonic_ns = @intCast(step), .wall_seconds = clock_sec, .kind = .window_selected, .target = .{ .window = id }, .batch_index = 1, .batch_count = 2 },
                    };
                    var maybe_receipt: ?receipts.Receipt = null;
                    if (rng.boolean()) {
                        var rid: [16]u8 = @splat(0);
                        std.mem.writeInt(u64, rid[0..8], next_req_id, .little);
                        next_req_id += 1;
                        var digest: [32]u8 = @splat(0);
                        std.mem.writeInt(u64, digest[0..8], seed ^ step, .little);
                        maybe_receipt = .{
                            .request = .{ .id = rid, .base_sequence = next_seq - 1 },
                            .digest = digest,
                            .outcome = .{ .operation = 2, .window_id = id, .pane_id = 0 },
                        };
                    }
                    const fault = pickAppendFault(rng);
                    const line = try codec.encodeCommit(&events, maybe_receipt, &tx_buf);
                    if (disk.appendTransaction(line, fault, rng)) |_| {
                        try mux_replay.apply(&live, &events);
                        next_seq += events.len;
                        live.journal.next_sequence = next_seq;
                        if (maybe_receipt) |r| {
                            try live.journal.requests.remember(r, next_seq - 1);
                            try known_receipts.append(allocator, .{ .request = r.request, .digest = r.digest, .outcome = r.outcome, .commit_seq = next_seq - 1 });
                        }
                        stats.commits += 1;
                    } else |_| {
                        // Simulated crash or uncertain write: fence and recover!
                        disk.crash();
                        const recovered = try recoverWithCheckpoint(allocator, &disk);
                        live.deinit();
                        live = recovered.session;
                        next_seq = recovered.last_sequence + 1;
                        if (fault == .uncertain_after_sync) {
                            if (maybe_receipt) |r| {
                                try known_receipts.append(allocator, .{ .request = r.request, .digest = r.digest, .outcome = r.outcome, .commit_seq = next_seq - 1 });
                            }
                        }
                        stats.crashes += 1;
                    }
                }
            },
            // 2, 3: Split focused pane in active window.
            2, 3 => {
                const wid = live.active_window;
                const w = &(live.windows[wid].?);
                if (w.paneCount() < 12 and w.tree.nodes.items.len + 2 < layout.max_nodes) {
                    const source = w.focused_pane.?;
                    const new_pane = w.tree.next_pane_id;
                    const dir: @FieldType(codec.Event.Detail, "split") = if (rng.boolean()) .vertical else .horizontal;
                    var events = [_]codec.Event{
                        .{
                            .sequence = next_seq,
                            .monotonic_ns = @intCast(step),
                            .wall_seconds = clock_sec,
                            .kind = .pane_split,
                            .target = .{ .window = wid, .pane = new_pane },
                            .detail = .{ .split = dir },
                            .split_source = source,
                        },
                    };
                    const line = try codec.encodeCommit(&events, null, &tx_buf);
                    try disk.appendTransaction(line, .none, rng);
                    try mux_replay.apply(&live, &events);
                    next_seq += 1;
                    live.journal.next_sequence = next_seq;
                    stats.commits += 1;
                }
            },
            // 4: Resize focused pane and commit captured geometry.
            4 => {
                const wid = live.active_window;
                const w = &(live.windows[wid].?);
                const pid = w.focused_pane.?;
                const dirs = [_]layout.ResizeDirection{ .left, .right, .up, .down };
                const dir = dirs[rng.uintLessThan(usize, dirs.len)];
                var candidate = try w.tree.cloneLive(allocator);
                defer candidate.deinit();
                if (candidate.resizePane(pid, dir, test_bounds[0], rng.intRangeAtMost(u16, 1, 10))) {
                    const geom = try mux_geometry.capture(&candidate);
                    var events = [_]codec.Event{
                        .{
                            .sequence = next_seq,
                            .monotonic_ns = @intCast(step),
                            .wall_seconds = clock_sec,
                            .kind = .pane_resized,
                            .target = .{ .window = wid, .pane = pid },
                            .geometry = geom,
                        },
                    };
                    const line = try codec.encodeCommit(&events, null, &tx_buf);
                    try disk.appendTransaction(line, .none, rng);
                    try mux_replay.apply(&live, &events);
                    next_seq += 1;
                    live.journal.next_sequence = next_seq;
                    stats.commits += 1;
                }
            },
            // 5: Focus another pane in active window.
            5 => {
                const wid = live.active_window;
                const w = &(live.windows[wid].?);
                if (w.paneCount() > 1) {
                    var target_pane: layout.PaneId = w.focused_pane.?;
                    var it = w.panes.keyIterator();
                    const pick = rng.uintLessThan(usize, w.paneCount());
                    var idx: usize = 0;
                    while (it.next()) |k| : (idx += 1) {
                        if (idx == pick) {
                            target_pane = k.*;
                            break;
                        }
                    }
                    if (target_pane != w.focused_pane.?) {
                        var events = [_]codec.Event{
                            .{ .sequence = next_seq, .monotonic_ns = @intCast(step), .wall_seconds = clock_sec, .kind = .pane_focused, .target = .{ .window = wid, .pane = target_pane } },
                        };
                        const line = try codec.encodeCommit(&events, null, &tx_buf);
                        try disk.appendTransaction(line, .none, rng);
                        try mux_replay.apply(&live, &events);
                        next_seq += 1;
                        live.journal.next_sequence = next_seq;
                        stats.commits += 1;
                    }
                }
            },
            // 6: Close a pane (or close window if >1 window).
            6 => {
                const wid = live.active_window;
                const w = &(live.windows[wid].?);
                if (w.paneCount() > 1) {
                    const target_pane = w.focused_pane.?;
                    var events = [_]codec.Event{
                        .{ .sequence = next_seq, .monotonic_ns = @intCast(step), .wall_seconds = clock_sec, .kind = .pane_closed, .target = .{ .window = wid, .pane = target_pane } },
                    };
                    const line = try codec.encodeCommit(&events, null, &tx_buf);
                    try disk.appendTransaction(line, .none, rng);
                    try mux_replay.apply(&live, &events);
                    next_seq += 1;
                    live.journal.next_sequence = next_seq;
                    stats.commits += 1;
                } else if (live.openCount() > 1) {
                    const next_wid = if (live.order[0] == wid) live.order[1] else live.order[0];
                    var events = [_]codec.Event{
                        .{ .sequence = next_seq, .monotonic_ns = @intCast(step), .wall_seconds = clock_sec, .kind = .window_closed, .target = .{ .window = wid }, .batch_index = 0, .batch_count = 2 },
                        .{ .sequence = next_seq + 1, .monotonic_ns = @intCast(step), .wall_seconds = clock_sec, .kind = .window_selected, .target = .{ .window = next_wid }, .batch_index = 1, .batch_count = 2 },
                    };
                    const line = try codec.encodeCommit(&events, null, &tx_buf);
                    try disk.appendTransaction(line, .none, rng);
                    try mux_replay.apply(&live, &events);
                    next_seq += 2;
                    live.journal.next_sequence = next_seq;
                    stats.commits += 1;
                }
            },
            // 7: Select another window or rename active window.
            7 => {
                if (live.openCount() > 1 and rng.boolean()) {
                    const idx = rng.uintLessThan(usize, live.order_len);
                    const target_wid = live.order[idx];
                    if (target_wid != live.active_window) {
                        var events = [_]codec.Event{
                            .{ .sequence = next_seq, .monotonic_ns = @intCast(step), .wall_seconds = clock_sec, .kind = .window_selected, .target = .{ .window = target_wid } },
                        };
                        const line = try codec.encodeCommit(&events, null, &tx_buf);
                        try disk.appendTransaction(line, .none, rng);
                        try mux_replay.apply(&live, &events);
                        next_seq += 1;
                        live.journal.next_sequence = next_seq;
                        stats.commits += 1;
                    }
                } else {
                    var nbuf: [24]u8 = undefined;
                    const new_name = try std.fmt.bufPrint(&nbuf, "ren-{d}", .{step});
                    var events = [_]codec.Event{
                        .{ .sequence = next_seq, .monotonic_ns = @intCast(step), .wall_seconds = clock_sec, .kind = .window_renamed, .target = .{ .window = live.active_window }, .detail = .{ .window_name = makeName(new_name) } },
                    };
                    const line = try codec.encodeCommit(&events, null, &tx_buf);
                    try disk.appendTransaction(line, .none, rng);
                    try mux_replay.apply(&live, &events);
                    next_seq += 1;
                    live.journal.next_sequence = next_seq;
                    stats.commits += 1;
                }
            },
            // 8, 9: Publish checkpoint (with random clean / crash-before-rename / corrupt fault).
            8, 9 => {
                const cp_bytes = try checkpoint.encode(allocator, &live, clock_sec);
                defer allocator.free(cp_bytes);
                const cfault: VirtualDisk.CheckpointFault = switch (rng.intRangeAtMost(u8, 0, 5)) {
                    0 => .crash_before_rename,
                    1 => .corrupt_checkpoint,
                    else => .none,
                };
                disk.publishCheckpoint(cp_bytes, cfault, rng) catch {
                    disk.crash();
                    const recovered = try recoverWithCheckpoint(allocator, &disk);
                    try assertSessionsEquivalent(allocator, &live, &recovered.session);
                    live.deinit();
                    live = recovered.session;
                    next_seq = recovered.last_sequence + 1;
                    stats.crashes += 1;
                };
                stats.checkpoints += 1;
            },
            // 10: Adversarial retry / conflict / expiry verification on retained receipts.
            10 => {
                if (known_receipts.items.len != 0) {
                    const pick = known_receipts.items[rng.uintLessThan(usize, known_receipts.items.len)];
                    if (pick.commit_seq < live.journal.requests.floor) {
                        try std.testing.expectError(error.RequestExpired, live.journal.requests.lookup(pick.request, pick.digest));
                    } else {
                        const found = (try live.journal.requests.lookup(pick.request, pick.digest)) orelse return error.MissingRetainedReceipt;
                        try std.testing.expectEqual(pick.outcome, found);
                        var bad_digest = pick.digest;
                        bad_digest[0] ^= 0xff;
                        try std.testing.expectError(error.RequestConflict, live.journal.requests.lookup(pick.request, bad_digest));
                    }
                    stats.receipt_retries += 1;
                }
            },
            // 11: Sudden SIGKILL crash + full vs checkpoint+tail recovery refinement check.
            else => {
                disk.crash();
                const recovered = try recoverWithCheckpoint(allocator, &disk);
                try assertSessionsEquivalent(allocator, &live, &recovered.session);
                live.deinit();
                live = recovered.session;
                next_seq = recovered.last_sequence + 1;
                stats.crashes += 1;
            },
        }

        // Invariant: Layout Partition Theorem holds for every open window across
        // all test terminal dimensions.
        for (0..live.order_len) |i| {
            const wid = live.order[i];
            const w = &(live.windows[wid].?);
            for (test_bounds) |b| {
                try assertLayoutPartitionsBounds(allocator, &w.tree, b);
                stats.layout_checks += 1;
            }
        }
    }

    // Final end-of-seed crash + checkpoint refinement check.
    disk.crash();
    var final_recovered = try recoverWithCheckpoint(allocator, &disk);
    defer final_recovered.deinit();
    try assertSessionsEquivalent(allocator, &live, &final_recovered.session);
    return stats;
}

fn pickAppendFault(rng: std.Random) VirtualDisk.AppendFault {
    return switch (rng.intRangeAtMost(u8, 0, 9)) {
        0 => .torn_final_line,
        1 => .unflushed_before_sync,
        2 => .uncertain_after_sync,
        else => .none,
    };
}

fn makeName(text: []const u8) @FieldType(codec.Event.Detail, "window_name") {
    var name: @FieldType(codec.Event.Detail, "window_name") = .{ .length = @intCast(@min(text.len, 63)) };
    @memcpy(name.bytes[0..name.length], text[0..name.length]);
    return name;
}

/// Deterministic short-write / EAGAIN transport simulator over `protocol` +
/// `output_queue.Queue`: proves exact FIFO delivery, framing boundaries, and
/// hard `max_pending_bytes` bounding under arbitrary 1..N byte partial writes.
pub fn runTransportSeed(allocator: std.mem.Allocator, seed: u64, messages: usize) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();

    var queue = output_queue.Queue{};
    defer queue.deinit(allocator);
    var expected_stream: std.ArrayListUnmanaged(u8) = .empty;
    defer expected_stream.deinit(allocator);
    var received_stream: std.ArrayListUnmanaged(u8) = .empty;
    defer received_stream.deinit(allocator);
    var scratch: std.ArrayListUnmanaged(u8) = .empty;
    defer scratch.deinit(allocator);

    for (0..messages) |i| {
        const len = rng.intRangeAtMost(usize, 0, 512);
        const payload = try allocator.alloc(u8, len);
        defer allocator.free(payload);
        rng.bytes(payload);

        scratch.clearRetainingCapacity();
        try protocol.encodeBytes(.output, payload, &scratch, allocator);

        if (queue.pending() + scratch.items.len <= output_queue.max_pending_bytes) {
            try queue.appendBounded(allocator, scratch.items);
            try expected_stream.appendSlice(allocator, payload);
        } else {
            try std.testing.expectError(error.Backpressure, queue.appendBounded(allocator, scratch.items));
        }

        // Simulate 0 (EAGAIN) .. random short writes draining the queue.
        const drain_turns = rng.intRangeAtMost(usize, 1, 4);
        for (0..drain_turns) |_| {
            if (queue.pending() == 0) break;
            if (rng.intRangeAtMost(u8, 0, 3) == 0) continue; // EAGAIN
            const chunk = @min(queue.pending(), rng.intRangeAtMost(usize, 1, 137));
            const slice = queue.bytes.items[queue.start .. queue.start + chunk];
            try received_stream.appendSlice(allocator, slice);
            queue.start += chunk;
            if (queue.start == queue.bytes.items.len) {
                queue.bytes.clearRetainingCapacity();
                queue.start = 0;
            }
        }
        _ = i;
    }

    // Flush remaining queued bytes.
    if (queue.pending() != 0) {
        try received_stream.appendSlice(allocator, queue.bytes.items[queue.start..]);
        queue.bytes.clearRetainingCapacity();
        queue.start = 0;
    }

    // Decode every framed message and prove byte-for-byte FIFO equivalence.
    var decoded_payload: std.ArrayListUnmanaged(u8) = .empty;
    defer decoded_payload.deinit(allocator);
    while (try protocol.decode(&received_stream)) |msg| {
        try std.testing.expectEqual(protocol.Tag.output, msg.tag);
        try decoded_payload.appendSlice(allocator, msg.payload);
        protocol.consume(&received_stream, msg);
    }
    try std.testing.expectEqual(@as(usize, 0), received_stream.items.len);
    try std.testing.expectEqualSlices(u8, expected_stream.items, decoded_payload.items);
}

test "deterministic simulator verifies durability, checkpoint refinement, receipts, and layout across 20 seeds" {
    for (1..21) |seed| {
        _ = try runSeed(std.testing.allocator, seed, 60);
    }
}

test "deterministic simulator rejects checkpoint ahead of journal and falls back to full replay" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(42);
    const rng = prng.random();
    var disk = VirtualDisk.init(allocator);
    defer disk.deinit();

    var live = session_mod.Session.initForRestore(allocator);
    defer live.deinit();
    var tx_buf: [codec.max_transaction_bytes]u8 = undefined;
    var init_events = [_]codec.Event{
        .{ .sequence = 1, .monotonic_ns = 1, .wall_seconds = 1, .kind = .session_created, .batch_index = 0, .batch_count = 4 },
        .{ .sequence = 2, .monotonic_ns = 2, .wall_seconds = 1, .kind = .session_named, .detail = .{ .window_name = makeName("sim") }, .batch_index = 1, .batch_count = 4 },
        .{ .sequence = 3, .monotonic_ns = 3, .wall_seconds = 1, .kind = .window_created, .target = .{ .window = 0 }, .detail = .{ .window_name = makeName("main") }, .batch_index = 2, .batch_count = 4 },
        .{ .sequence = 4, .monotonic_ns = 4, .wall_seconds = 1, .kind = .window_selected, .target = .{ .window = 0 }, .batch_index = 3, .batch_count = 4 },
    };
    const line = try codec.encodeCommit(&init_events, null, &tx_buf);
    try disk.appendTransaction(line, .none, rng);
    try mux_replay.apply(&live, &init_events);
    // Fabricate a checkpoint watermark ahead of the retained journal (seq 99).
    live.journal.next_sequence = 100;
    const ahead = try checkpoint.encode(allocator, &live, 1);
    defer allocator.free(ahead);
    try disk.publishCheckpoint(ahead, .none, rng);

    var recovered = try recoverWithCheckpoint(allocator, &disk);
    defer recovered.deinit();
    try std.testing.expect(!recovered.used_checkpoint);
    try std.testing.expectEqual(@as(u64, 4), recovered.last_sequence);
}

test "deterministic transport simulator verifies FIFO byte integrity under short writes and EAGAIN" {
    for (1..33) |seed| {
        try runTransportSeed(std.testing.allocator, seed, 64);
    }
}
