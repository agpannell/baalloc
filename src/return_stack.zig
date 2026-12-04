//! Shared intrusive return publication and aligned heads for embedded inventories.

const std = @import("std");
const baalloc = @import("baalloc.zig");

pub const default_head_alignment = 64;

// The containing allocation chooses the alignment for an embedded head.
pub fn Aligned(comptime T: type, comptime link: []const u8, comptime head_alignment: usize) type {
    if (@FieldType(T, link) != ?*T) @compileError("return-list link must have type ?*T");
    return struct {
        const Self = @This();

        head: std.atomic.Value(?*T) align(head_alignment) = .init(null),

        pub fn push(self: *Self, node: *T) void {
            self.pushBatch(node, node);
        }

        pub fn pushBatch(self: *Self, first: *T, last: *T) void {
            publish(T, link, &self.head, first, last, self.head.load(.monotonic));
        }

        pub fn detach(self: *Self) ?*T {
            return self.head.swap(null, .acquire);
        }
    };
}

// Publish an exclusively owned chain using only the previously observed head address.
pub fn publish(
    comptime T: type,
    comptime link: []const u8,
    head: *std.atomic.Value(?*T),
    first: *T,
    last: *T,
    observed: ?*T,
) void {
    var expected = observed;
    while (true) {
        // The old head may already be detached, poisoned or reused. Only write our private last
        // link and compare the observed address.
        @field(last, link) = expected;
        expected = head.cmpxchgWeak(expected, first, .release, .monotonic) orelse return;
    }
}

test "return stack publishers tolerate detached poisoned and recycled heads" {
    const Node = struct { next: ?*@This() = null, generation: usize = 0 };
    const Returns = baalloc.ReturnStack(Node, "next");
    const Fixture = struct {
        loaded: std.Io.Event = .unset,
        proceed: std.Io.Event = .unset,
        published: std.Io.Event = .unset,
        returns: *Returns,
        node: *Node,

        fn produce(self: *@This()) void {
            const observed = self.returns.head.load(.monotonic);
            self.loaded.set(std.testing.io);
            self.proceed.waitUncancelable(std.testing.io);
            publish(Node, "next", &self.returns.head, self.node, self.node, observed);
            self.published.set(std.testing.io);
        }
    };
    var returns: Returns = .{};
    var nodes: [3]Node = undefined;
    var fixture: Fixture = .{ .returns = &returns, .node = &nodes[1] };
    for (0..64) |generation| {
        fixture.loaded = .unset;
        fixture.proceed = .unset;
        fixture.published = .unset;
        for (&nodes) |*node| node.* = .{ .generation = generation * 2 + 1 };
        returns.push(&nodes[0]);
        const worker = try std.Thread.spawn(.{}, Fixture.produce, .{&fixture});
        fixture.loaded.waitUncancelable(std.testing.io);
        // Always release/join the producer even when a test assertion fails.
        defer {
            fixture.proceed.set(std.testing.io);
            worker.join();
        }
        const first = returns.detach() orelse return error.MissingInitialHead;
        try std.testing.expectEqual(&nodes[0], first);
        try std.testing.expect(first.next == null);
        @memset(std.mem.asBytes(first), 0xa5);
        first.* = .{ .generation = generation * 2 + 2 };
        returns.push(first);
        if (generation % 2 != 0) {
            const republished = returns.detach() orelse return error.MissingRepublishedHead;
            try std.testing.expectEqual(first, republished);
            @memset(std.mem.asBytes(first), 0xa5);
            returns.push(&nodes[2]);
        }
        fixture.proceed.set(std.testing.io);
        fixture.published.waitUncancelable(std.testing.io);
        const batch = returns.detach() orelse return error.MissingProducedBatch;
        try std.testing.expectEqual(&nodes[1], batch);
        const preceding = batch.next orelse return error.MissingPrecedingNode;
        try std.testing.expectEqual(if (generation % 2 == 0) &nodes[0] else &nodes[2], preceding);
        try std.testing.expectEqual(
            generation * 2 + (if (generation % 2 == 0) @as(usize, 2) else 1),
            preceding.generation,
        );
        try std.testing.expect(preceding.next == null);
    }
}

test "a publisher can compare a stale head after its detached page is released" {
    const Node = struct { next: ?*@This() = null, value: u64 = 0 };
    var returns: baalloc.ReturnStack(Node, "next") = .{};
    var observed: ?*Node = null;
    var incoming: Node = .{ .value = 73 };
    {
        // Pause a publisher after observing the head. Another consumer detaches and retires its
        // whole page before that publisher resumes; reading through observed is now invalid.
        const retired = try std.heap.page_allocator.create(Node);
        defer std.heap.page_allocator.destroy(retired);
        retired.* = .{};
        returns.push(retired);
        observed = returns.head.load(.monotonic);
        const detached = returns.detach() orelse return error.MissingRetiredNode;
        try std.testing.expectEqual(retired, detached);
    }
    publish(Node, "next", &returns.head, &incoming, &incoming, observed);
    const acquired = returns.detach() orelse return error.MissingPublishedNode;
    try std.testing.expectEqual(&incoming, acquired);
    try std.testing.expectEqual(73, acquired.value);
    try std.testing.expect(acquired.next == null);
    try std.testing.expect(returns.detach() == null);
}

test "return stack publishes whole chains without changing their internal links" {
    const Node = struct { next: ?*@This() = null };
    var returns: baalloc.ReturnStack(Node, "next") = .{};
    var nodes: [4]Node = .{ .{}, .{}, .{}, .{} };
    returns.push(&nodes[0]);
    nodes[1].next = &nodes[2];
    nodes[2].next = &nodes[3];
    returns.pushBatch(&nodes[1], &nodes[3]);
    var node = returns.detach();
    for ([_]usize{ 1, 2, 3, 0 }) |index| {
        const current = node orelse {
            std.debug.print("Return chain ended before node {d}\n", .{index});
            return error.MissingChainNode;
        };
        try std.testing.expectEqual(&nodes[index], current);
        node = current.next;
    }
    try std.testing.expect(node == null);
    try std.testing.expect(returns.detach() == null);
}

test "return stack concurrent consumers own disjoint batches and may overwrite nodes" {
    const producer_count = 4;
    const consumer_count = 2;
    const nodes_per_producer = 257;
    const stamp = 0x8d39a16c52e704bf;
    const Node = struct { next: ?*@This(), index: usize, value: u64 };
    const Fixture = struct {
        returns: baalloc.ReturnStack(Node, "next") = .{},
        nodes: []Node,
        seen: []std.atomic.Value(bool),
        producers: std.atomic.Value(usize) = .init(producer_count),
        failed: std.atomic.Value(bool) = .init(false),
        start: std.Io.Event = .unset,

        fn produce(self: *@This(), index: usize) void {
            self.start.waitUncancelable(std.testing.io);
            const owned = self.nodes[index * nodes_per_producer ..][0..nodes_per_producer];
            var offset: usize = 0;
            while (offset < owned.len) {
                const count = @min(if (offset % 2 == 0) @as(usize, 17) else 1, owned.len - offset);
                const batch = owned[offset..][0..count];
                for (batch, 0..) |*node, item| {
                    const identity = index * nodes_per_producer + offset + item;
                    node.* = .{
                        .next = if (item + 1 < count) &batch[item + 1] else null,
                        .index = identity,
                        .value = @as(u64, @intCast(identity)) ^ stamp,
                    };
                }
                self.returns.pushBatch(&batch[0], &batch[count - 1]);
                offset += count;
            }
            _ = self.producers.fetchSub(1, .release);
        }

        fn consume(self: *@This()) void {
            self.start.waitUncancelable(std.testing.io);
            while (!self.failed.load(.monotonic)) {
                // Observe completion before the final detach so a last publication cannot land
                // between an empty detach and the completion check.
                const done = self.producers.load(.acquire) == 0;
                var batch = self.returns.detach();
                if (batch == null) {
                    if (done) return;
                    std.atomic.spinLoopHint();
                    continue;
                }
                while (batch) |node| {
                    batch = node.next;
                    const index = node.index;
                    if (index >= self.seen.len or node.value != @as(
                        u64,
                        @intCast(index),
                    ) ^ stamp or self.seen[index].swap(true, .monotonic)) {
                        self.failed.store(true, .monotonic);
                        return;
                    }
                    // Detached backing belongs to this consumer, even while other publishers and
                    // consumers still operate on the same return list.
                    @memset(std.mem.asBytes(node), 0xa5);
                }
            }
        }
    };
    const nodes = try std.testing.allocator.alloc(Node, producer_count * nodes_per_producer);
    defer std.testing.allocator.free(nodes);
    const seen = try std.testing.allocator.alloc(std.atomic.Value(bool), nodes.len);
    defer std.testing.allocator.free(seen);
    const fixture = try std.testing.allocator.create(Fixture);
    defer std.testing.allocator.destroy(fixture);

    for (0..32) |_| {
        for (seen) |*value| value.* = .init(false);
        fixture.* = .{ .nodes = nodes, .seen = seen };
        var threads: [producer_count + consumer_count]std.Thread = undefined;
        var started: usize = 0;
        {
            defer {
                fixture.start.set(std.testing.io);
                for (threads[0..started]) |worker|
                    worker.join();
            }
            // Failed spawning must also release consumers waiting for absent producers.
            errdefer fixture.failed.store(true, .monotonic);
            for (threads[0..consumer_count]) |*worker| {
                worker.* = try std.Thread.spawn(.{}, Fixture.consume, .{fixture});
                started += 1;
            }
            for (threads[consumer_count..], 0..) |*worker, index| {
                worker.* = try std.Thread.spawn(.{}, Fixture.produce, .{ fixture, index });
                started += 1;
            }
        }
        try std.testing.expect(!fixture.failed.load(.monotonic));
        for (seen) |*value|
            try std.testing.expect(value.load(.monotonic));
        try std.testing.expect(fixture.returns.detach() == null);
    }
}
