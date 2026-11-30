//! Bounded single-producer single-consumer queue, lock- and wait-free on both
//! ends. Several producers must serialize among themselves (see Engine.send).

const std = @import("std");

pub fn Ring(comptime T: type, comptime capacity: usize) type {
    comptime std.debug.assert(std.math.isPowerOfTwo(capacity));
    return struct {
        const Self = @This();

        items: [capacity]T = undefined,
        head: std.atomic.Value(usize) = .init(0), // next to read, owned by consumer
        tail: std.atomic.Value(usize) = .init(0), // next to write, owned by producer

        pub fn push(self: *Self, item: T) bool {
            const tail = self.tail.load(.monotonic);
            if (tail -% self.head.load(.acquire) == capacity) return false;
            self.items[tail & (capacity - 1)] = item;
            self.tail.store(tail +% 1, .release);
            return true;
        }

        pub fn pop(self: *Self) ?T {
            const head = self.head.load(.monotonic);
            if (head == self.tail.load(.acquire)) return null;
            const item = self.items[head & (capacity - 1)];
            self.head.store(head +% 1, .release);
            return item;
        }
    };
}

test "ring fills, drains and wraps" {
    var r: Ring(u32, 4) = .{};
    for (0..3) |round| {
        for (0..4) |i| try std.testing.expect(r.push(@intCast(round * 10 + i)));
        try std.testing.expect(!r.push(99));
        for (0..4) |i| try std.testing.expectEqual(@as(?u32, @intCast(round * 10 + i)), r.pop());
        try std.testing.expectEqual(@as(?u32, null), r.pop());
    }
}
