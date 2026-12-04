//! Intrusive queue for contended large reservations on the shared page-provider mutex.
//!
//! Waiting callers spin on their own nodes and enter in queue order. A caller that skips the queue
//! can still take the provider guard first. Each entrant provides a fresh node at a stable address
//! through one matching `leave` call, after releasing the provider guard. The queue and any linked
//! node must stay alive until their entrants leave.

const std = @import("std");
const builtin = @import("builtin");
const test_sync = @import("test_sync.zig");
const ReservationQueue = @This();

tail: std.atomic.Value(?*Node) = .init(null),

pub const Node = struct {
    next: std.atomic.Value(?*@This()) align(std.atomic.cache_line) = .init(null),
    waiting: std.atomic.Value(bool) = .init(true),
};

pub fn enter(self: *ReservationQueue, node: *Node) void {
    const previous = self.tail.swap(node, .acq_rel) orelse return;
    if (comptime builtin.is_test) {
        if (LateLink.current) |handoff| handoff.delayPublication();
    }
    previous.next.store(node, .release);
    while (node.waiting.load(.acquire)) std.atomic.spinLoopHint();
}

pub fn leave(self: *ReservationQueue, node: *Node) void {
    var next = node.next.load(.acquire);
    if (next == null) {
        // A successor exchanged tail. Wait for its link if it has yet to publish it.
        if (self.tail.cmpxchgStrong(node, null, .release, .monotonic) == null) return;
        while (next == null) {
            if (comptime builtin.is_test) {
                if (LateLink.current) |handoff| handoff.waiting_for_link.set(std.testing.io);
            }
            std.atomic.spinLoopHint();
            next = node.next.load(.acquire);
        }
    }
    next.?.waiting.store(false, .release);
}

// Only the two staged test threads install a hook, for the lifetime of their calls.
const LateLink = struct {
    threadlocal var current: ?*LateLink = null;

    tail_exchanged: std.Io.Event = .unset,
    publish_successor: std.Io.Event = .unset,
    waiting_for_link: std.Io.Event = .unset,
    entered: std.Io.Event = .unset,
    left: std.Io.Event = .unset,

    fn delayPublication(self: *LateLink) void {
        self.tail_exchanged.set(std.testing.io);
        self.publish_successor.waitUncancelable(std.testing.io);
    }

    fn enter(self: *LateLink, queue: *ReservationQueue, node: *Node) void {
        current = self;
        defer current = null;
        queue.enter(node);
        self.entered.set(std.testing.io);
        queue.leave(node);
    }

    fn leave(self: *LateLink, queue: *ReservationQueue, node: *Node) void {
        current = self;
        defer current = null;
        queue.leave(node);
        self.left.set(std.testing.io);
    }
};

test "a departing reservation waits for a successor that has exchanged tail without linking" {
    var watchdog: test_sync.Watchdog = .{ .name = "late successor link" };
    try watchdog.start();
    defer watchdog.finish();

    var queue: ReservationQueue = .{};
    var first: Node = .{};
    var second: Node = .{};
    var handoff: LateLink = .{};
    {
        var entering: ?std.Thread = null;
        var leaving: ?std.Thread = null;
        queue.enter(&first);
        defer {
            handoff.publish_successor.set(std.testing.io);
            if (leaving) |thread| thread.join() else queue.leave(&first);
            if (entering) |thread| thread.join();
        }

        entering = try std.Thread.spawn(.{}, LateLink.enter, .{ &handoff, &queue, &second });
        try test_sync.waitFor(&handoff.tail_exchanged, "successor tail exchange");
        try std.testing.expectEqual(@as(?*Node, &second), queue.tail.load(.acquire));
        try std.testing.expectEqual(null, first.next.load(.acquire));

        leaving = try std.Thread.spawn(.{}, LateLink.leave, .{ &handoff, &queue, &first });
        try test_sync.waitFor(&handoff.waiting_for_link, "predecessor lost the tail reset");
        try std.testing.expectEqual(null, first.next.load(.acquire));
        try std.testing.expect(second.waiting.load(.acquire));
        try std.testing.expect(!handoff.left.isSet());
        try std.testing.expect(!handoff.entered.isSet());
    }
    try std.testing.expect(handoff.left.isSet());
    try std.testing.expect(handoff.entered.isSet());
    try std.testing.expectEqual(null, queue.tail.load(.monotonic));
}

test "reservation waiters enter in queue order and release their stack nodes" {
    var watchdog: test_sync.Watchdog = .{ .name = "FIFO handoff" };
    try watchdog.start();
    defer watchdog.finish();
    const Waiter = struct {
        queue: *ReservationQueue,
        completed: *std.atomic.Value(usize),
        order: usize = undefined,

        fn run(self: *@This()) void {
            var node: ReservationQueue.Node = .{};
            self.queue.enter(&node);
            self.order = self.completed.fetchAdd(1, .monotonic);
            self.queue.leave(&node);
        }
    };
    var queue: ReservationQueue = .{};
    var first: ReservationQueue.Node = .{};
    var completed: std.atomic.Value(usize) = .init(0);
    var waiters: [2]Waiter = @splat(.{ .queue = &queue, .completed = &completed });
    var threads: [waiters.len]std.Thread = undefined;
    var started: usize = 0;
    var held = true;
    queue.enter(&first);
    defer {
        if (held) queue.leave(&first);
        for (threads[0..started]) |thread|
            thread.join();
    }
    var predecessor = &first;
    for (&waiters, &threads) |*waiter, *thread| {
        thread.* = try std.Thread.spawn(.{}, Waiter.run, .{waiter});
        started += 1;
        predecessor = while (true) {
            if (predecessor.next.load(.acquire)) |next| break next;
            std.atomic.spinLoopHint();
        };
    }
    try std.testing.expectEqual(0, completed.load(.monotonic));
    queue.leave(&first);
    held = false;
    for (threads) |thread|
        thread.join();
    started = 0;
    for (waiters, 0..) |waiter, index|
        try std.testing.expectEqual(index, waiter.order);
    try std.testing.expectEqual(null, queue.tail.load(.monotonic));
}
