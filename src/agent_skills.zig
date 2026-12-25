//! Publish the same skill shipped in the repository, without installing hooks
//! or replacing an existing skill (even if another installer wins the race).
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;

pub const name = "yam";
pub const markdown = @embedFile("yam_agent_skill");
const filename = "SKILL.md";

pub const Target = enum {
    pi,
    codex,
    claude,

    pub fn platformDir(self: Target) []const u8 {
        return switch (self) {
            .pi, .codex => ".agents",
            .claude => ".claude",
        };
    }
};

pub const Mode = enum { install, preview };
pub const Result = enum { installed, unchanged, would_install, conflict };

pub const Destination = struct {
    root: []const u8,
    platform: ?[]const u8,

    pub fn path(self: Destination, allocator: std.mem.Allocator) ![]u8 {
        return Dir.path.join(allocator, &.{ self.root, self.platform orelse "", "skills", name, filename });
    }

    pub fn apply(self: Destination, io: Io, mode: Mode) !Result {
        const base = Dir.openDirAbsolute(io, self.root, .{}) catch |err| switch (err) {
            // A custom Claude config root can be new. HOME and the working
            // directory must already exist; never create them as a side effect.
            error.FileNotFound => if (self.platform == null) blk: {
                if (mode == .preview) return .would_install;
                try Dir.cwd().createDirPath(io, self.root);
                break :blk try Dir.openDirAbsolute(io, self.root, .{});
            } else return err,
            else => return err,
        };
        defer base.close(io);
        const platform = if (self.platform) |dir| (try subdir(io, base, dir, mode) orelse return .would_install) else base;
        defer if (self.platform != null) platform.close(io);
        const skills = try subdir(io, platform, "skills", mode) orelse return .would_install;
        defer skills.close(io);
        const skill = try subdir(io, skills, name, mode) orelse return .would_install;
        defer skill.close(io);
        return publish(io, skill, mode);
    }
};

fn subdir(io: Io, parent: Dir, component: []const u8, mode: Mode) !?Dir {
    // In particular, a project must not redirect installation through
    // symlinks in its platform or skill directories.
    const options: Dir.OpenOptions = .{ .follow_symlinks = false };
    return parent.openDir(io, component, options) catch |err| switch (err) {
        error.FileNotFound => blk: {
            if (mode == .preview) return null;
            parent.createDir(io, component, .default_dir) catch |create_err| switch (create_err) {
                error.PathAlreadyExists => {},
                else => return create_err,
            };
            break :blk try parent.openDir(io, component, options);
        },
        else => return err,
    };
}

fn existing(io: Io, dir: Dir) !?Result {
    const stat = dir.statFile(io, filename, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (stat.kind != .file or stat.size != markdown.len) return .conflict;
    const file = try dir.openFile(io, filename, .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return .conflict;
    var bytes: [markdown.len + 1]u8 = undefined;
    const count = try file.readPositionalAll(io, &bytes, 0);
    return if (std.mem.eql(u8, bytes[0..count], markdown)) .unchanged else .conflict;
}

fn publish(io: Io, dir: Dir, mode: Mode) !Result {
    if (try existing(io, dir)) |result| return result;
    if (mode == .preview) return .would_install;
    var pending = try dir.createFileAtomic(io, filename, .{});
    defer pending.deinit(io);
    try pending.file.writeStreamingAll(io, markdown);
    // Publish without replacement even if a second installer creates the
    // file after our initial read. No half-written skill is ever visible.
    pending.link(io) catch |err| switch (err) {
        error.PathAlreadyExists => return (try existing(io, dir)) orelse .conflict,
        else => return err,
    };
    return .installed;
}

test "skill preview makes no directories and installation is atomic and idempotent" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var root: [std.fs.max_path_bytes]u8 = undefined;
    const len = try temp.dir.realPath(io, &root);
    const dest: Destination = .{ .root = root[0..len], .platform = Target.pi.platformDir() };
    try std.testing.expect(std.mem.startsWith(u8, markdown, "---\nname: " ++ name ++ "\n"));
    try std.testing.expectEqual(.would_install, try dest.apply(io, .preview));
    try std.testing.expectError(error.FileNotFound, temp.dir.statFile(io, ".agents", .{}));
    try std.testing.expectEqual(.installed, try dest.apply(io, .install));
    try std.testing.expectEqual(.unchanged, try dest.apply(io, .install));
    const relative = ".agents/skills/" ++ name ++ "/" ++ filename;
    try temp.dir.writeFile(io, .{ .sub_path = relative, .data = "foreign" });
    try std.testing.expectEqual(.conflict, try dest.apply(io, .preview));
    try std.testing.expectEqual(.conflict, try dest.apply(io, .install));
    const kept = try temp.dir.readFileAlloc(io, relative, std.testing.allocator, .limited(32));
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("foreign", kept);
}

test "skill install does not follow redirecting project symlinks" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.createDir(io, "outside", .default_dir);
    try temp.dir.symLink(io, "outside", ".claude", .{ .is_directory = true });
    var root: [std.fs.max_path_bytes]u8 = undefined;
    const len = try temp.dir.realPath(io, &root);
    const dest: Destination = .{ .root = root[0..len], .platform = Target.claude.platformDir() };
    if (dest.apply(io, .install)) |result| {
        std.debug.print("unexpected install through a symlink: {t}\n", .{result});
        return error.TestUnexpectedResult;
    } else |err| switch (err) {
        error.SymLinkLoop, error.NotDir => {},
        else => return err,
    }
    try std.testing.expectError(error.FileNotFound, temp.dir.statFile(io, "outside/skills", .{}));
}
