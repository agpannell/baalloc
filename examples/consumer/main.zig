//! Public API use from an independent package; no implementation fields are accessed.
const std = @import("std");
const baalloc = @import("baalloc");

test "size-class batches support adapter resize and recover all data" {
    const Heap = baalloc.SizeClassAllocator;
    const backing = try std.testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(Heap.buffer_alignment),
        try Heap.requiredBytes(256 * 1024, 2),
    );
    defer std.testing.allocator.free(backing);
    const layout = try Heap.plan(backing, 2);
    try std.testing.expect(layout.data_bytes >= 256 * 1024);
    baalloc.preTouchBacking(backing);
    var demand: baalloc.Demand = .{};
    var heap: Heap = undefined;
    try heap.init(backing, 2, &demand);
    defer heap.deinit();
    const handle = heap.thread(0);
    const allocator = handle.allocator();
    {
        const requests = [_]Heap.Thread.BatchRequest{
            .{ .length = 129, .alignment = .fromByteUnits(64) },
            .{ .length = 12289, .alignment = .fromByteUnits(16384) },
        };
        var allocations: [requests.len][]u8 = undefined;
        try handle.allocBatch(&requests, &allocations);
        var small: []align(64) u8 = @alignCast(allocations[0]);
        var direct: []align(16384) u8 = @alignCast(allocations[1]);
        defer handle.freeBatch(&.{ small, direct });
        @memset(small, 0x31);
        try std.testing.expect(allocator.resize(small, 65));
        small = small.ptr[0..65];
        try std.testing.expect(allocator.resize(small, 129));
        small = small.ptr[0..129];
        try std.testing.expect(std.mem.allEqual(u8, small[0..65], 0x31));

        @memset(direct, 0xa7);
        const original_charge = demand.read().live_charged_bytes;
        try std.testing.expect(allocator.resize(direct, 64));
        direct = direct.ptr[0..64];
        try std.testing.expect(allocator.resize(direct, 12289));
        direct = direct.ptr[0..12289];
        try std.testing.expect(std.mem.allEqual(u8, direct[0..64], 0xa7));
        const live = heap.snapshot();
        const totals = demand.read();
        try std.testing.expectEqual(2, totals.live_allocations);
        try std.testing.expectEqual(original_charge, totals.live_charged_bytes);
        try std.testing.expectEqual(
            totals.live_charged_bytes,
            live.live_small_charged_bytes + live.direct_charged_bytes,
        );
        try std.testing.expectEqual(1, live.live_small_allocations);
        try std.testing.expectEqual(1, live.direct_allocations);
        const direct_bytes = live.direct_charged_bytes + live.cached_direct_bytes;
        try std.testing.expectEqual(
            live.data_bytes,
            live.free_bytes + live.small_span_bytes + direct_bytes,
        );
    }
    heap.thread(0).flush();
    const recovered = heap.snapshot();
    try std.testing.expectEqual(layout.data_bytes, recovered.free_bytes);
    try std.testing.expectEqual(layout.data_bytes, recovered.largest_free_run);
    try std.testing.expectEqual(0, demand.read().live_allocations);
}

test "an unobserved direct batch has independent page-sized charges" {
    const Heap = baalloc.SizeClassAllocator;
    const backing = try std.testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(Heap.buffer_alignment),
        try Heap.requiredBytes(32 * 1024 * 1024, 4),
    );
    defer std.testing.allocator.free(backing);
    var heap: Heap = undefined;
    try heap.init(backing, 4, null);
    defer heap.deinit();
    const handle = heap.thread(0);
    const page = Heap.page_size;
    const requests = [_]Heap.Thread.BatchRequest{
        .{ .length = 9 * page - 1 },
        .{ .length = 14 * page },
        .{ .length = 16 * page },
    };
    {
        var slices: [requests.len][]u8 = undefined;
        try handle.allocBatch(&requests, &slices);
        var returned = false;
        defer {
            if (returned) handle.freeBatch(slices[1..]) else handle.freeBatch(&slices);
        }
        for (requests, slices) |request, bytes| {
            try std.testing.expectEqual(request.length, bytes.len);
            try std.testing.expectEqual(0, @intFromPtr(bytes.ptr) % page);
        }
        try std.testing.expectEqual(slices[0].ptr + 9 * page, slices[1].ptr);
        try std.testing.expectEqual(slices[1].ptr + 14 * page, slices[2].ptr);
        try std.testing.expectEqual(39 * page, heap.snapshot().direct_charged_bytes);

        @memset(slices[1], 0x9e);
        heap.free(slices[0]);
        returned = true;
        try std.testing.expectEqual(30 * page, heap.snapshot().direct_charged_bytes);
        try std.testing.expect(std.mem.allEqual(u8, slices[1], 0x9e));
    }
    handle.flush();
    const recovered = heap.snapshot();
    try std.testing.expectEqual(recovered.data_bytes, recovered.largest_free_run);
}

test "a foreign size-class adapter ends demand before queued storage is integrated" {
    const Heap = baalloc.SizeClassAllocator;
    const backing = try std.testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(Heap.buffer_alignment),
        try Heap.requiredBytes(128 * 1024, 2),
    );
    defer std.testing.allocator.free(backing);
    var demand: baalloc.Demand = .{};
    var heap: Heap = undefined;
    try heap.init(backing, 2, &demand);
    defer heap.deinit();
    const local = heap.thread(0).allocator();
    // A 101-byte allocation uses an ordinary small slot. A foreign free queues it on the span until
    // the owning handle integrates it.
    const bytes = try local.alloc(u8, 101);
    var owned = true;
    defer if (owned) local.free(bytes);
    @memset(bytes, 0x31);
    const Remote = struct {
        fn run(owner: *Heap, allocation: []u8, valid: *bool) void {
            valid.* = std.mem.allEqual(u8, allocation, 0x31);
            owner.thread(1).allocator().free(allocation);
        }
    };
    var valid = false;
    const worker = try std.Thread.spawn(.{}, Remote.run, .{ &heap, bytes, &valid });
    owned = false;
    worker.join();
    try std.testing.expect(valid);
    const pending = heap.snapshot();
    try std.testing.expectEqual(0, demand.read().live_allocations);
    try std.testing.expectEqual(0, pending.live_small_allocations);
    try std.testing.expectEqual(1, pending.pending_returns);
    try std.testing.expect(pending.pending_span_bytes != 0);
    heap.thread(0).flush();
    const recovered = heap.snapshot();
    try std.testing.expectEqual(0, recovered.pending_returns);
    try std.testing.expectEqual(recovered.data_bytes, recovered.free_bytes);
    try std.testing.expectEqual(recovered.data_bytes, recovered.largest_free_run);
}

test "fixed handles share one bounded reservation across a remote return" {
    const options: baalloc.FixedOptions = .{ .alignment = 16 };
    const Items = baalloc.FixedAllocator(64, options);
    const capacity = 9;
    const slots = 3;
    const byte_count = try Items.requiredBytes(capacity, slots);
    const backing = try std.testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(Items.buffer_alignment),
        byte_count,
    );
    defer std.testing.allocator.free(backing);
    try std.testing.expectEqual(capacity, (try Items.plan(backing, slots)).capacity);
    var items: Items = undefined;
    try items.init(backing, slots);
    defer items.deinit();
    const local = items.thread(0);
    const object = local.alloc() orelse return error.UnexpectedRefusal;
    var owned = true;
    defer if (owned) items.free(object);
    @memset(object, 0xa7);
    const Remote = struct {
        fn run(owner: *Items, bytes: Items.Object, valid: *bool) void {
            valid.* = std.mem.allEqual(u8, bytes, 0xa7);
            owner.free(bytes);
        }
    };
    var valid = false;
    const worker = try std.Thread.spawn(.{}, Remote.run, .{ &items, object, &valid });
    owned = false;
    worker.join();
    try std.testing.expect(valid);

    var live: [capacity]Items.Object = undefined;
    var acquired: usize = 0;
    defer for (live[0..acquired]) |bytes| items.free(bytes);
    while (acquired < live.len) : (acquired += 1) {
        const bytes = local.alloc() orelse return error.UnexpectedRefusal;
        // An alias is already covered by the earlier entry's cleanup.
        for (live[0..acquired]) |other| try std.testing.expect(bytes != other);
        live[acquired] = bytes;
    }
    try std.testing.expect(local.alloc() == null);
    for (live) |bytes|
        items.thread(2).free(bytes);
    acquired = 0;
    items.thread(2).flush();

    const allocator = items.thread(1).allocator();
    {
        const value = try allocator.create(u64);
        defer allocator.destroy(value);
        value.* = 42;
        try std.testing.expectEqual(42, value.*);
    }
    try std.testing.expectError(error.OutOfMemory, allocator.alloc(u8, 65));
    try std.testing.expectError(
        error.OutOfMemory,
        allocator.alignedAlloc(u8, .fromByteUnits(32), 1),
    );
}

test "mixed-size regions account, resize and coalesce independently live requests" {
    var backing: [8192]u8 align(64) = undefined;
    var region = baalloc.BlockAllocator.init(&backing);
    var demand: baalloc.Demand = .{};
    region.demand = &demand;
    const allocator = region.allocator();
    const capacity = region.stats().capacity;
    {
        var first = try allocator.alignedAlloc(u8, .fromByteUnits(64), 256);
        defer allocator.free(first);
        @memset(first, 17);
        {
            const second = try allocator.alloc(u8, 512);
            defer allocator.free(second);
            @memset(second, 29);
            try std.testing.expect(!allocator.resize(first, 4096));
            for (first) |byte|
                try std.testing.expectEqual(17, byte);
            for (second) |byte|
                try std.testing.expectEqual(29, byte);
        }
        try std.testing.expect(allocator.resize(first, 1024));
        first = first.ptr[0..1024];
        for (first[0..256]) |byte|
            try std.testing.expectEqual(17, byte);
    }
    const retired = region.stats();
    try std.testing.expectEqual(capacity, retired.free_bytes);
    try std.testing.expectEqual(capacity, retired.largest_free_block);
    const totals = demand.read();
    try std.testing.expectEqual(2, totals.allocations);
    try std.testing.expectEqual(2, totals.releases);
    try std.testing.expectEqual(0, totals.live_allocations);
    try std.testing.expect(totals.peak_charged_bytes > totals.peak_bytes);
    region.reset();
}

test "returned batches transfer ownership without selecting an allocator" {
    const Node = struct { next: ?*@This() = null, value: u32 };
    const Returns = baalloc.ReturnStack(Node, "next");
    var returns: Returns = .{};
    var nodes = [_]Node{ .{ .value = 7 }, .{ .value = 11 }, .{ .value = 19 } };
    nodes[0].next = &nodes[1];
    returns.pushBatch(&nodes[0], &nodes[1]);
    returns.push(&nodes[2]);
    var batch = returns.detach();
    var sum: u32 = 0;
    var count: usize = 0;
    while (batch) |node| {
        batch = node.next;
        sum += node.value;
        count += 1;
        node.* = .{ .value = 0 };
    }
    try std.testing.expectEqual(37, sum);
    try std.testing.expectEqual(3, count);
    try std.testing.expect(returns.detach() == null);
}
