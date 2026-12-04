//! Backing and controlled scheduling for size-class allocator tests.

const std = @import("std");
const builtin = @import("builtin");
const SizeClassAllocator = @import("../SizeClassAllocator.zig");
const test_sync = @import("../test_sync.zig");
const span_returns = @import("span_returns.zig");
const span_storage = @import("spans.zig");

const SpanReturns = span_storage.SpanReturns;
const buffer_alignment = SizeClassAllocator.buffer_alignment;
const page_size = SizeClassAllocator.page_size;

pub const TestPause = struct {
    const Point = enum {
        before_publish,
        after_detach,
        after_publish,
        after_peer_sweep,
        after_expand_route,
        after_local_claim,
        after_retirement_publication,
        before_second_detached_claim,
    };

    point: Point,
    queue: ?*SpanReturns.Lane = null,
    pass: usize = 0,
    armed: std.atomic.Value(bool) = .init(true),
    reached: std.Io.Event = .unset,
    proceed: std.Io.Event = .unset,
    watchdog: test_sync.Watchdog = undefined,
    var current: ?*TestPause = null;

    pub fn waitUntilReached(pause: *TestPause) !void {
        try test_sync.waitFor(&pause.reached, @tagName(pause.point));
        if (pause.armed.load(.monotonic)) {
            std.debug.print(
                "Worker exited before allocator test milestone {s}\n",
                .{@tagName(pause.point)},
            );
            return error.MissingTestMilestone;
        }
    }

    // Install the process-wide hook before starting allocator workers. Keep the pause at a stable
    // address and clear it only after all workers join.
    pub fn install(pause: *TestPause) !void {
        std.debug.assert(current == null);
        pause.watchdog = .{ .name = @tagName(pause.point) };
        try pause.watchdog.start();
        current = pause;
        SpanReturns.test_hook = onReturnEvent;
    }

    pub fn clear() void {
        const pause = current.?;
        SpanReturns.test_hook = null;
        current = null;
        pause.watchdog.finish();
    }

    pub fn onReturnEvent(event: span_returns.TestEvent, queue: *SpanReturns.Lane) void {
        const pause = current orelse return;
        const point: Point = switch (event) {
            .before_publish => .before_publish,
            .after_publish => .after_publish,
            .after_detach => .after_detach,
        };
        if (pause.point == point and pause.queue == queue) pause.wait();
    }

    pub inline fn afterPeerSweep(pass: usize) void {
        if (comptime builtin.is_test) {
            const pause = current orelse return;
            if (pause.point != .after_peer_sweep or pause.pass != pass) return;
            pause.wait();
        }
    }

    pub inline fn afterExpandRoute() void {
        if (comptime builtin.is_test) {
            const pause = current orelse return;
            if (pause.point == .after_expand_route) pause.wait();
        }
    }

    pub inline fn afterLocalClaim() void {
        if (comptime builtin.is_test) {
            const pause = current orelse return;
            if (pause.point == .after_local_claim) pause.wait();
        }
    }

    pub inline fn afterRetirementPublication() void {
        if (comptime builtin.is_test) {
            const pause = current orelse return;
            if (pause.point == .after_retirement_publication) pause.wait();
        }
    }

    pub inline fn beforeSecondDetachedClaim() void {
        if (comptime builtin.is_test) {
            const pause = current orelse return;
            if (pause.point == .before_second_detached_claim) pause.wait();
        }
    }

    pub fn wait(pause: *TestPause) void {
        if (!pause.armed.swap(false, .monotonic)) return;
        pause.reached.set(std.testing.io);
        pause.proceed.waitUncancelable(std.testing.io);
    }
};

pub const TestHeap = struct {
    owner: *SizeClassAllocator,
    backing: []align(buffer_alignment) u8,

    pub fn create(page_count: usize, thread_count: usize) !TestHeap {
        const owner = try std.testing.allocator.create(SizeClassAllocator);
        errdefer std.testing.allocator.destroy(owner);
        const backing = try std.testing.allocator.alignedAlloc(
            u8,
            .fromByteUnits(buffer_alignment),
            try SizeClassAllocator.requiredBytes(page_count * page_size, thread_count),
        );
        errdefer std.testing.allocator.free(backing);
        try owner.init(backing, thread_count, null);
        return .{ .owner = owner, .backing = backing };
    }

    pub fn destroy(self: TestHeap) void {
        self.owner.deinit();
        self.releaseBacking();
    }

    // Use after a failed invariant makes allocator metadata unsafe to traverse. All workers have
    // already joined, and the fixture still owns both backing reservations.
    pub fn releaseBacking(self: TestHeap) void {
        std.testing.allocator.free(self.backing);
        std.testing.allocator.destroy(self.owner);
    }
};

pub fn expectRecovered(owner: *SizeClassAllocator) !void {
    for (owner.threads) |*handle| {
        handle.flush();
        for (handle.classes, handle.extra_empty_counts) |inventory, count| {
            try std.testing.expectEqual(null, inventory.first);
            try std.testing.expectEqual(null, inventory.active);
            try std.testing.expectEqual(null, inventory.warmSpan());
            try std.testing.expectEqual(0, count);
        }
    }
    if (owner.pool.pages.len == 0) {
        try std.testing.expectEqual(null, owner.pool.free_head);
    } else {
        try std.testing.expectEqual(0, owner.pool.free_head);
        try std.testing.expectEqual(.free_head, std.meta.activeTag(owner.pool.pages[0]));
        try std.testing.expectEqual(owner.pool.pages.len, owner.pool.pages[0].free_head.page_count);
        try std.testing.expectEqual(null, owner.pool.pages[0].free_head.next);
    }
    var count: usize = 0;
    var cursor = owner.available_spans;
    while (cursor) |span| : (cursor = span.next) {
        try std.testing.expectEqual(.available, span.state);
        try std.testing.expectEqual(0, span.detached.bits);
        try std.testing.expect(span.returns.empty());
        count += 1;
        try std.testing.expect(count <= owner.spans.len);
    }
    try std.testing.expectEqual(owner.spans.len, count);
}
