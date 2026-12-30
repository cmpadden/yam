const c = @import("c");

pub fn format(seconds: i64, buffer: []u8) []const u8 {
    if (seconds <= 0) return "-";
    var utc: c.tm = undefined;
    const value: c.time_t = @intCast(seconds);
    if (c.gmtime_r(&value, &utc) == null) return "-";
    const length = c.strftime(buffer.ptr, buffer.len, "%Y-%m-%dT%H:%M:%SZ", &utc);
    return if (length == 0) "-" else buffer[0..length];
}
