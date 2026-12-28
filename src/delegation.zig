//! Live delegation provenance and the bounded report slot of a worker window.
const std = @import("std");
const LiveRef = @import("pane.zig").LiveRef;

pub const Delegation = struct {
    parent_window: u16,
    parent_pane: LiveRef,
    // A newer report replaces the previous one (e.g. a result after a question).
    latest: ?Report = null,
};

pub const Report = struct {
    pub const max_text_bytes = 2048;
    pub const Kind = enum(u8) { result = 1, blocked = 2 };

    kind: Kind,
    len: u16,
    bytes: [max_text_bytes]u8,

    pub fn text(self: *const Report) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Submission = struct {
    const prefix = LiveRef.length + 1;
    pub const max_bytes = prefix + Report.max_text_bytes;

    worker: LiveRef,
    report: Report,

    pub fn encode(worker: LiveRef, kind: Report.Kind, text: []const u8, out: *[max_bytes]u8) ![]const u8 {
        try validate(text);
        @memcpy(out[0..LiveRef.length], &worker.bytes);
        out[LiveRef.length] = @backingInt(kind);
        @memcpy(out[prefix..][0..text.len], text);
        return out[0 .. prefix + text.len];
    }

    pub fn decode(bytes: []const u8) !Submission {
        if (bytes.len < prefix) return error.InvalidReport;
        const text = bytes[prefix..];
        try validate(text);
        const worker = LiveRef.parse(bytes[0..LiveRef.length]) catch return error.InvalidReport;
        const kind = std.enums.fromInt(Report.Kind, bytes[LiveRef.length]) orelse return error.InvalidReport;
        var result: Submission = .{ .worker = worker, .report = .{ .kind = kind, .len = @intCast(text.len), .bytes = undefined } };
        @memcpy(result.report.bytes[0..text.len], text);
        return result;
    }

    fn validate(text: []const u8) !void {
        if (text.len == 0 or text.len > Report.max_text_bytes or !std.unicode.utf8ValidateSlice(text)) return error.InvalidReport;
    }
};

test "report submission preserves literal text and bounds" {
    const ref = try LiveRef.parse("01a058a8-95d5-71eb-8b22-b41075c18284");
    var buf: [Submission.max_bytes]u8 = undefined;
    const msg = "Line one\nLine two: $PWD; *";
    const decoded = try Submission.decode(try Submission.encode(ref, .blocked, msg, &buf));
    try std.testing.expectEqual(ref, decoded.worker);
    try std.testing.expectEqual(.blocked, decoded.report.kind);
    try std.testing.expectEqualStrings(msg, decoded.report.text());
    buf[LiveRef.length] = 0;
    try std.testing.expectError(error.InvalidReport, Submission.decode(buf[0 .. Submission.prefix + msg.len]));
    try std.testing.expectError(error.InvalidReport, Submission.encode(ref, .result, "", &buf));
    try std.testing.expectError(error.InvalidReport, Submission.decode(&@as([Submission.max_bytes + 1]u8, @splat('x'))));
}
