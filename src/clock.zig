//! Monotonic timing. `std.time.Timer` is gone in 0.16, and the replacement
//! lives behind an `Io` instance this program has no other use for.

const std = @import("std");

pub fn nanos() u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub const Timer = struct {
    start_ns: u64,

    pub fn start() Timer {
        return .{ .start_ns = nanos() };
    }

    pub fn read(self: Timer) u64 {
        return nanos() -| self.start_ns;
    }

    pub fn millis(self: Timer) f64 {
        return @as(f64, @floatFromInt(self.read())) / 1e6;
    }
};

test "timer advances" {
    const a = nanos();
    try std.testing.expect(a > 0);
    var spin: u64 = 0;
    while (spin < 100_000) : (spin += 1) std.mem.doNotOptimizeAway(spin);
    try std.testing.expect(nanos() >= a);
}
