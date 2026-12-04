//! Public API use from an independent package; no implementation fields are accessed.
const std = @import("std");
const baalloc = @import("baalloc");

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
