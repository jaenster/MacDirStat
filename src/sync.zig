//! Thin pthread wrappers.
//!
//! `std.Io.Mutex` and `std.Io.Condition` in 0.16 want an `Io` instance threaded
//! through every call. The scanner is already a plain libc-and-threads affair,
//! so it takes the primitives directly rather than adopting that machinery.

const std = @import("std");

pub const Mutex = struct {
    inner: std.c.pthread_mutex_t = .{},

    pub fn lock(self: *Mutex) void {
        std.debug.assert(std.c.pthread_mutex_lock(&self.inner) == .SUCCESS);
    }

    pub fn unlock(self: *Mutex) void {
        std.debug.assert(std.c.pthread_mutex_unlock(&self.inner) == .SUCCESS);
    }

    pub fn deinit(self: *Mutex) void {
        _ = std.c.pthread_mutex_destroy(&self.inner);
    }
};

pub const Condition = struct {
    inner: std.c.pthread_cond_t = .{},

    pub fn wait(self: *Condition, mutex: *Mutex) void {
        std.debug.assert(std.c.pthread_cond_wait(&self.inner, &mutex.inner) == .SUCCESS);
    }

    pub fn signal(self: *Condition) void {
        std.debug.assert(std.c.pthread_cond_signal(&self.inner) == .SUCCESS);
    }

    pub fn broadcast(self: *Condition) void {
        std.debug.assert(std.c.pthread_cond_broadcast(&self.inner) == .SUCCESS);
    }

    pub fn deinit(self: *Condition) void {
        _ = std.c.pthread_cond_destroy(&self.inner);
    }
};

test "mutex and condition hand off between threads" {
    const Shared = struct {
        mutex: Mutex = .{},
        cond: Condition = .{},
        counter: usize = 0,

        fn bump(self: *@This()) void {
            var i: usize = 0;
            while (i < 1000) : (i += 1) {
                self.mutex.lock();
                self.counter += 1;
                self.mutex.unlock();
            }
            self.cond.broadcast();
        }
    };

    var shared = Shared{};
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Shared.bump, .{&shared});
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(usize, 4000), shared.counter);
}
