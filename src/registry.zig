const std = @import("std");
const transport = @import("transport.zig");
const durability = @import("durability.zig");

const c = @import("c");

/// The versioned, line-oriented live-session record. It deliberately avoids a
/// JSON compatibility contract; unknown future fields may be ignored by a
/// reader after it validates the required v1 keys.
pub const Paths = struct {
    id: transport.SessionId,
    root: [512]u8 = undefined,
    root_len: usize,
    socket: [512]u8 = undefined,
    socket_len: usize,
    metadata: [512]u8 = undefined,
    metadata_len: usize,

    pub fn init(id: transport.SessionId) !Paths {
        var value: Paths = .{ .id = id, .root_len = 0, .socket_len = 0, .metadata_len = 0 };
        const root = try transport.runtimeRoot(&value.root);
        value.root_len = root.len;
        // A standard UUID fits Unix-domain socket path budgets while retaining
        // the full opaque session identity in the listener name.
        const socket = try std.fmt.bufPrint(&value.socket, "{s}/s-{s}.sock", .{ root, id.slice() });
        if (socket.len >= value.socket.len) return error.PathTooLong;
        value.socket[socket.len] = 0;
        value.socket_len = socket.len;
        const metadata = try transport.sessionPath(&value.metadata, root, id, "meta");
        value.metadata_len = metadata.len;
        return value;
    }

    pub fn socketPath(self: *const Paths) [:0]const u8 {
        return self.socket[0..self.socket_len :0];
    }

    pub fn metadataPath(self: *const Paths) [:0]const u8 {
        return self.metadata[0..self.metadata_len :0];
    }
};

pub fn currentPid() c_int {
    return c.getpid();
}

pub fn nowUnixSeconds() i64 {
    return c.time(null);
}

pub const BackendVersion = struct {
    bytes: [96]u8,
    len: u8,

    pub fn parse(value: []const u8) ?BackendVersion {
        var result: BackendVersion = .{ .bytes = @splat(0), .len = 0 };
        if (value.len == 0 or value.len > result.bytes.len) return null;
        // This metadata is also used as terminal text, never as escape output.
        for (value) |byte| if (!std.ascii.isPrint(byte)) return null;
        @memcpy(result.bytes[0..value.len], value);
        result.len = @intCast(value.len);
        return result;
    }

    pub fn slice(self: *const BackendVersion) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Record = struct {
    id: transport.SessionId,
    pid: c_int,
    created_unix_seconds: i64,
    window_count: usize,
    attached: bool,
    name: [63]u8 = @splat(0),
    name_len: u8 = 0,
    backend_version: ?BackendVersion = null,

    pub fn setName(self: *Record, value: []const u8) !void {
        if (value.len == 0 or value.len > self.name.len or std.mem.indexOfAny(u8, value, "\n\r\t") != null) return error.InvalidSessionName;
        @memcpy(self.name[0..value.len], value);
        self.name_len = @intCast(value.len);
    }

    pub fn nameSlice(self: *const Record) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn current(id: transport.SessionId, window_count: usize, attached: bool) Record {
        return .{
            .id = id,
            .pid = currentPid(),
            .created_unix_seconds = nowUnixSeconds(),
            .window_count = window_count,
            .attached = attached,
        };
    }

    pub fn format(self: Record, destination: []u8) ![]const u8 {
        const base = try std.fmt.bufPrint(destination, "version=1\nid={s}\nname={s}\npid={d}\ncreated_unix_seconds={d}\nwindow_count={d}\nattached={d}\n", .{ self.id.slice(), self.nameSlice(), self.pid, self.created_unix_seconds, self.window_count, @intFromBool(self.attached) });
        const backend = self.backend_version orelse return base;
        const field = try std.fmt.bufPrint(destination[base.len..], "backend_version={s}\n", .{backend.slice()});
        return destination[0 .. base.len + field.len];
    }
};

// Keep published records readable by v1 clients, which use a 512-byte buffer.
const record_capacity = 512;

pub fn publish(path: [*:0]const u8, record: Record) !void {
    var bytes: [record_capacity]u8 = undefined;
    const content = try record.format(bytes[0 .. bytes.len - 2]);
    bytes[content.len] = 0;
    if (!c.yam_registry_publish(path, &bytes)) return error.RegistryPublishFailed;
}

pub fn remove(path: [*:0]const u8) !void {
    if (!c.yam_registry_publish(path, null)) return error.RegistryRemoveFailed;
}

pub fn parse(bytes: []const u8) !Record {
    var version: ?u8 = null;
    var id: ?transport.SessionId = null;
    var pid: ?c_int = null;
    var created: ?i64 = null;
    var windows: ?usize = null;
    var attached: ?bool = null;
    var name: ?[]const u8 = null;
    var backend_version: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const equals = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidRegistry;
        const key = line[0..equals];
        const value = line[equals + 1 ..];
        if (std.mem.eql(u8, key, "version")) {
            if (version != null) return error.InvalidRegistry;
            version = std.fmt.parseInt(u8, value, 10) catch return error.InvalidRegistry;
        } else if (std.mem.eql(u8, key, "id")) {
            if (id != null or !transport.SessionId.valid(value)) return error.InvalidRegistry;
            var parsed: transport.SessionId = undefined;
            @memcpy(&parsed.bytes, value);
            id = parsed;
        } else if (std.mem.eql(u8, key, "name")) {
            if (name != null) return error.InvalidRegistry;
            name = value;
        } else if (std.mem.eql(u8, key, "pid")) {
            if (pid != null) return error.InvalidRegistry;
            pid = std.fmt.parseInt(c_int, value, 10) catch return error.InvalidRegistry;
        } else if (std.mem.eql(u8, key, "created_unix_seconds")) {
            if (created != null) return error.InvalidRegistry;
            created = std.fmt.parseInt(i64, value, 10) catch return error.InvalidRegistry;
        } else if (std.mem.eql(u8, key, "window_count")) {
            if (windows != null) return error.InvalidRegistry;
            windows = std.fmt.parseInt(usize, value, 10) catch return error.InvalidRegistry;
        } else if (std.mem.eql(u8, key, "attached")) {
            if (attached != null) return error.InvalidRegistry;
            attached = if (std.mem.eql(u8, value, "1")) true else if (std.mem.eql(u8, value, "0")) false else return error.InvalidRegistry;
        } else if (std.mem.eql(u8, key, "backend_version")) {
            if (backend_version != null) return error.InvalidRegistry;
            backend_version = value;
        }
    }
    if (version != 1 or id == null or name == null or pid == null or created == null or windows == null or attached == null) return error.InvalidRegistry;
    var record = Record{ .id = id.?, .pid = pid.?, .created_unix_seconds = created.?, .window_count = windows.?, .attached = attached.?, .backend_version = if (backend_version) |value| BackendVersion.parse(value) else null };
    try record.setName(name.?);
    return record;
}

pub fn read(path: [*:0]const u8) !Record {
    return (try readOptional(path)) orelse error.RegistryReadFailed;
}

fn readOptional(path: [*:0]const u8) !?Record {
    var bytes: [record_capacity]u8 = undefined;
    switch (c.yam_registry_read(path, &bytes, bytes.len)) {
        0 => return null,
        1 => {},
        else => return error.RegistryReadFailed,
    }
    const length = std.mem.indexOfScalar(u8, &bytes, 0) orelse return error.RegistryReadFailed;
    return try parse(bytes[0..length]);
}

/// Discovers syntactically valid metadata records. It deliberately does not
/// trust metadata as liveness proof: callers must ping the corresponding
/// socket and validate a failed record's PID before stale cleanup.
pub const Liveness = enum { live, indeterminate, stale };

/// The socket is authoritative. A record is stale only after its socket cannot
/// be connected and its recorded process is confirmed dead. A live/foreign
/// process with an unavailable socket remains indeterminate and is never
/// removed automatically.
pub fn liveness(paths: *const Paths, record: Record) Liveness {
    if (transport.reachable(paths.socketPath().ptr)) return .live;
    return if (transport.processAlive(record.pid)) .indeterminate else .stale;
}

pub const Discovery = struct {
    record: Record,
    liveness: Liveness,
};

/// Caller holds the owner lock. Missing metadata can mean the previous owner
/// died before publishing it; a live endpoint or unreadable record still
/// prevents cleanup.
pub fn prepareRestore(id: transport.SessionId) !void {
    const paths = try Paths.init(id);
    const record = try readOptional(paths.metadataPath().ptr);
    if (record) |value| {
        if (!std.mem.eql(u8, value.id.slice(), id.slice())) return error.InvalidRegistry;
        if (liveness(&paths, value) != .stale) return error.SessionAlreadyLive;
    }
    try transport.removeStaleSocket(paths.socketPath().ptr);
    if (record != null) try remove(paths.metadataPath().ptr);
}

/// Reads every trusted metadata file under the runtime root, probes the
/// authoritative socket, and removes only records whose socket is unavailable
/// and whose recorded process is confirmed dead. A live-but-unreachable PID is
/// intentionally returned as indeterminate for callers to surface later.
pub fn discover(allocator: std.mem.Allocator) ![]Discovery {
    var root_buffer: [108]u8 = undefined;
    const root = try transport.runtimeRoot(&root_buffer);
    const records = try list(allocator, root.ptr);
    defer allocator.free(records);
    var results: std.ArrayListUnmanaged(Discovery) = .empty;
    errdefer results.deinit(allocator);
    for (records) |record| {
        const paths = Paths.init(record.id) catch continue;
        const state = liveness(&paths, record);
        if (state == .stale) {
            const state_paths = durability.Paths.init(record.id) catch continue;
            var owner = durability.Owner.acquire(state_paths.ownerPath().ptr) catch |err| {
                if (err == error.SessionAlreadyLive) {
                    const current = read(paths.metadataPath().ptr) catch continue;
                    if (std.mem.eql(u8, current.id.slice(), record.id.slice()))
                        try results.append(allocator, .{ .record = current, .liveness = .indeterminate });
                }
                continue;
            };
            defer owner.deinit();
            // The initial snapshot may have been replaced while we probed it.
            const current = read(paths.metadataPath().ptr) catch continue;
            if (!std.mem.eql(u8, current.id.slice(), record.id.slice())) continue;
            const current_state = liveness(&paths, current);
            if (current_state == .stale) {
                transport.removeStaleSocket(paths.socketPath().ptr) catch {
                    try results.append(allocator, .{ .record = current, .liveness = .indeterminate });
                    continue;
                };
                remove(paths.metadataPath().ptr) catch continue;
            } else {
                try results.append(allocator, .{ .record = current, .liveness = current_state });
            }
            continue;
        }
        try results.append(allocator, .{ .record = record, .liveness = state });
    }
    return results.toOwnedSlice(allocator);
}

pub fn list(allocator: std.mem.Allocator, root: [*:0]const u8) ![]Record {
    var names: [4096]u8 = undefined;
    if (!c.yam_registry_list(root, &names, names.len)) return error.RegistryListFailed;
    const length = std.mem.indexOfScalar(u8, &names, 0) orelse return error.RegistryListFailed;
    var records: std.ArrayListUnmanaged(Record) = .empty;
    errdefer records.deinit(allocator);
    var lines = std.mem.splitScalar(u8, names[0..length], '\n');
    while (lines.next()) |name| {
        if (name.len == 0) continue;
        var path: [512]u8 = undefined;
        const full = std.fmt.bufPrint(&path, "{s}/{s}", .{ std.mem.span(root), name }) catch continue;
        if (full.len >= path.len) continue;
        path[full.len] = 0;
        const record = read(path[0..full.len :0].ptr) catch continue;
        try records.append(allocator, record);
    }
    return records.toOwnedSlice(allocator);
}

test "registry paths bind one opaque ID to socket and metadata names" {
    const paths = try Paths.init(.{ .bytes = "01a058a8-95d5-71eb-8b22-b41075c18284".* });
    try std.testing.expect(std.mem.endsWith(u8, paths.socketPath(), "/s-01a058a8-95d5-71eb-8b22-b41075c18284.sock"));
    try std.testing.expect(std.mem.endsWith(u8, paths.metadataPath(), "/01a058a8-95d5-71eb-8b22-b41075c18284.meta"));
}

test "registry publish read and removal round-trip" {
    const paths = try Paths.init(.{ .bytes = "01a058a8-95d5-71eb-8b22-b41075c18284".* });
    // The deterministic test ID is safe because the record is always removed;
    // remove a stale interrupted-test artifact before publishing.
    remove(paths.metadataPath().ptr) catch {};
    defer remove(paths.metadataPath().ptr) catch {};
    var record = Record{ .id = paths.id, .pid = 42, .created_unix_seconds = 1_700_000_000, .window_count = 2, .attached = true, .name = [_]u8{ 't', 'e', 's', 't' } ++ @as([59]u8, @splat(0)), .name_len = 4 };
    var bytes: [record_capacity]u8 = undefined;
    try std.testing.expect((try parse(try record.format(&bytes))).backend_version == null);
    try std.testing.expect(BackendVersion.parse("1.2\x1b[2J") == null);
    const version = "dev+0123456789ab";
    record.backend_version = BackendVersion.parse(version).?;
    try publish(paths.metadataPath().ptr, record);
    const loaded = try read(paths.metadataPath().ptr);
    try std.testing.expectEqual(record.pid, loaded.pid);
    try std.testing.expectEqual(record.window_count, loaded.window_count);
    try std.testing.expect(loaded.attached);
    try std.testing.expectEqualStrings(version, loaded.backend_version.?.slice());
    try remove(paths.metadataPath().ptr);
    try std.testing.expectError(error.RegistryReadFailed, read(paths.metadataPath().ptr));
}

test "registry liveness requires failed socket and dead PID before stale" {
    const paths = try Paths.init(.{ .bytes = "01a058a8-95d5-71eb-8b22-b41075c18284".* });
    const dead = Record{ .id = paths.id, .pid = 0, .created_unix_seconds = 1, .window_count = 0, .attached = false, .name = [_]u8{ 't', 'e', 's', 't' } ++ @as([59]u8, @splat(0)), .name_len = 4 };
    try std.testing.expectEqual(Liveness.stale, liveness(&paths, dead));
    const current = Record{ .id = paths.id, .pid = currentPid(), .created_unix_seconds = 1, .window_count = 0, .attached = false, .name = [_]u8{ 't', 'e', 's', 't' } ++ @as([59]u8, @splat(0)), .name_len = 4 };
    try std.testing.expectEqual(Liveness.indeterminate, liveness(&paths, current));
}

test "registry list discovers a published valid metadata record" {
    const paths = try Paths.init(.{ .bytes = "01a058a8-95d5-71eb-8b22-b41075c18284".* });
    remove(paths.metadataPath().ptr) catch {};
    defer remove(paths.metadataPath().ptr) catch {};
    try publish(paths.metadataPath().ptr, .{ .id = paths.id, .pid = 42, .created_unix_seconds = 1, .window_count = 1, .attached = false, .name = [_]u8{ 't', 'e', 's', 't' } ++ @as([59]u8, @splat(0)), .name_len = 4 });
    const records = try list(std.testing.allocator, paths.root[0..paths.root_len :0].ptr);
    defer std.testing.allocator.free(records);
    var found = false;
    for (records) |record| {
        if (std.mem.eql(u8, record.id.slice(), paths.id.slice())) found = true;
    }
    try std.testing.expect(found);
}

test "registry discovery removes only a confirmed stale record" {
    const paths = try Paths.init(.{ .bytes = "01a058a8-95d5-71eb-8b22-b41075c18284".* });
    remove(paths.metadataPath().ptr) catch {};
    defer remove(paths.metadataPath().ptr) catch {};
    try publish(paths.metadataPath().ptr, .{ .id = paths.id, .pid = 0, .created_unix_seconds = 1, .window_count = 0, .attached = false, .name = [_]u8{ 't', 'e', 's', 't' } ++ @as([59]u8, @splat(0)), .name_len = 4 });
    const records = try discover(std.testing.allocator);
    defer std.testing.allocator.free(records);
    try std.testing.expectError(error.RegistryReadFailed, read(paths.metadataPath().ptr));
}

test "discovery cannot remove stale metadata while the owner lock is held" {
    const id = try transport.SessionId.generate();
    const paths = try Paths.init(id);
    const state_paths = try durability.Paths.init(id);
    defer durability.removeSession(state_paths.eventsPath().ptr);
    defer remove(paths.metadataPath().ptr) catch {};
    var owner = try durability.Owner.acquire(state_paths.ownerPath().ptr);
    defer owner.deinit();
    var record = Record.current(id, 0, false);
    record.pid = 0;
    try record.setName("stale");
    try publish(paths.metadataPath().ptr, record);
    const first = try discover(std.testing.allocator);
    std.testing.allocator.free(first);
    _ = try read(paths.metadataPath().ptr);
    owner.deinit();
    const second = try discover(std.testing.allocator);
    std.testing.allocator.free(second);
    try std.testing.expectError(error.RegistryReadFailed, read(paths.metadataPath().ptr));
}

test "registry discovery preserves an indeterminate record" {
    const paths = try Paths.init(.{ .bytes = "01a058a8-95d5-71eb-8b22-b41075c18284".* });
    remove(paths.metadataPath().ptr) catch {};
    defer remove(paths.metadataPath().ptr) catch {};
    try publish(paths.metadataPath().ptr, .{ .id = paths.id, .pid = currentPid(), .created_unix_seconds = 1, .window_count = 0, .attached = false, .name = [_]u8{ 't', 'e', 's', 't' } ++ @as([59]u8, @splat(0)), .name_len = 4 });
    const records = try discover(std.testing.allocator);
    defer std.testing.allocator.free(records);
    try std.testing.expect((try read(paths.metadataPath().ptr)).pid == currentPid());
    for (records) |entry| {
        if (std.mem.eql(u8, entry.record.id.slice(), paths.id.slice())) {
            try std.testing.expectEqual(Liveness.indeterminate, entry.liveness);
            return;
        }
    }
    return error.TestExpectedIndeterminateRecord;
}

test "registry parser rejects missing and duplicate required fields" {
    try std.testing.expectError(error.InvalidRegistry, parse("version=1\nid=01a058a8-95d5-71eb-8b22-b41075c18284\n"));
    try std.testing.expectError(error.InvalidRegistry, parse("version=1\nversion=1\nid=01a058a8-95d5-71eb-8b22-b41075c18284\nname=test\npid=42\ncreated_unix_seconds=1\nwindow_count=1\nattached=0\n"));
}

test "registry records are small versioned line-oriented metadata" {
    const id = transport.SessionId{ .bytes = "01a058a8-95d5-71eb-8b22-b41075c18284".* };
    const record = Record{ .id = id, .pid = 42, .created_unix_seconds = 1_700_000_000, .window_count = 2, .attached = true, .name = [_]u8{ 't', 'e', 's', 't' } ++ @as([59]u8, @splat(0)), .name_len = 4 };
    var bytes: [256]u8 = undefined;
    const rendered = try record.format(&bytes);
    try std.testing.expectEqualStrings(
        "version=1\nid=01a058a8-95d5-71eb-8b22-b41075c18284\nname=test\npid=42\ncreated_unix_seconds=1700000000\nwindow_count=2\nattached=1\n",
        rendered,
    );
    const parsed = try parse(rendered);
    try std.testing.expectEqual(record.pid, parsed.pid);
    try std.testing.expect(parsed.attached);
}
