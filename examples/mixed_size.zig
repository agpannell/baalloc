//! Observe mixed-size batches, then reserve a group of short direct runs.
const std = @import("std");
const baalloc = @import("baalloc");
const Heap = baalloc.SizeClassAllocator;

pub fn main() !void {
    const backing = try std.heap.page_allocator.alignedAlloc(
        u8,
        .fromByteUnits(Heap.buffer_alignment),
        try Heap.requiredBytes(32 * 1024 * 1024, 4),
    );
    defer std.heap.page_allocator.free(backing);
    try runObservedBatch(backing);
    try runDirectBatch(backing);
}

fn runObservedBatch(backing: []u8) !void {
    var demand: baalloc.Demand = .{};
    var heap: Heap = undefined;
    try heap.init(backing, 4, &demand);
    defer heap.deinit();
    const handle = heap.thread(0);
    const local = handle.allocator();

    {
        const requests = [_]Heap.Thread.BatchRequest{
            .{ .length = 513, .alignment = .fromByteUnits(64) },
            .{ .length = 12289, .alignment = .fromByteUnits(16384) },
        };
        var allocations: [requests.len][]u8 = undefined;
        try handle.allocBatch(&requests, &allocations);
        // Restore the request alignment in the slice type used by the standard adapter.
        var bytes: []align(64) u8 = @alignCast(allocations[0]);
        const direct = allocations[1];
        defer handle.freeBatch(&.{ bytes, direct });
        @memset(bytes, 0x31);
        @memset(direct, 0xa7);
        if (!local.resize(bytes, 128)) return error.UnexpectedResizeRefusal;
        bytes = bytes.ptr[0..128];
        if (!local.resize(bytes, 513)) return error.UnexpectedResizeRefusal;
        bytes = bytes.ptr[0..513];
        if (!std.mem.allEqual(u8, bytes[0..128], 0x31)) return error.DamagedPayload;
        if (!std.mem.allEqual(u8, direct, 0xa7)) return error.DamagedPayload;

        // No calls are concurrent here. A snapshot may include live clients.
        const storage = heap.snapshot();
        const totals = demand.read();
        if (totals.live_allocations != 2 or storage.direct_allocations != 1 or storage
            .live_small_allocations != 1) return error.UnexpectedAccounting;
        std.debug.print(
            "mixed-size: {d} requested, {d} charged, {d} bytes in live small spans\n",
            .{ totals.live_bytes, totals.live_charged_bytes, storage.live_span_bytes },
        );
    }

    // A local return can remain cached. Flush releases empty spans to the common supply.
    handle.flush();
    const recovered = heap.snapshot();
    if (recovered.free_bytes != recovered.data_bytes or recovered.largest_free_run != recovered
        .data_bytes or demand.read().live_allocations != 0) return error.IncompleteRecovery;
    std.debug.print("mixed-size: {d} data bytes recovered\n", .{recovered.free_bytes});
}

fn runDirectBatch(backing: []u8) !void {
    // Four handles and a 32 MiB arena fund the shared slot for an oversized run. With no Demand
    // observer, page-aligned runs of 9–16 pages can use grouped placement in this arena.
    var heap: Heap = undefined;
    try heap.init(backing, 4, null);
    defer heap.deinit();
    const handle = heap.thread(0);
    const page = Heap.page_size;
    const requests = [_]Heap.Thread.BatchRequest{
        .{ .length = 9 * page },
        .{ .length = 12 * page },
        .{ .length = 16 * page },
    };
    {
        var slices: [requests.len][]u8 = undefined;
        try handle.allocBatch(&requests, &slices);
        defer handle.freeBatch(&slices);
        const live = heap.snapshot();
        if (live.direct_allocations != slices.len or live.direct_charged_bytes != 37 * page)
            return error.UnexpectedAccounting;
        std.debug.print(
            "direct batch: {d} independent runs in {d} allocation pages\n",
            .{ live.direct_allocations, live.direct_charged_bytes / page },
        );
    }
    handle.flush();
    const recovered = heap.snapshot();
    if (recovered.largest_free_run != recovered.data_bytes) return error.IncompleteRecovery;
}
