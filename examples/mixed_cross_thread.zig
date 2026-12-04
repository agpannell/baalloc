//! Prepare the arena and return small slots through a foreign handle and the heap owner.
const std = @import("std");
const baalloc = @import("baalloc");
const Heap = baalloc.SizeClassAllocator;

const Handoff = struct {
    heap: *Heap,
    handle_return: []u8,
    owner_return: []u8,
    payloads_match: bool = false,

    fn run(self: *Handoff) void {
        self.payloads_match = std.mem.allEqual(
            u8,
            self.handle_return,
            0x31,
        ) and std.mem.allEqual(u8, self.owner_return, 0xa7);
        self.heap.thread(1).allocator().free(self.handle_return);
        self.heap.free(self.owner_return);
    }
};

pub fn main() !void {
    const backing = try std.heap.page_allocator.alignedAlloc(
        u8,
        .fromByteUnits(Heap.buffer_alignment),
        try Heap.requiredBytes(256 * 1024, 2),
    );
    defer std.heap.page_allocator.free(backing);
    baalloc.preTouchBacking(backing);
    var demand: baalloc.Demand = .{};
    var heap: Heap = undefined;
    try heap.init(backing, 2, &demand);
    defer heap.deinit();
    const local = heap.thread(0).allocator();
    var handoff: Handoff = undefined;
    const worker = spawn: {
        const handle_return = try local.alloc(u8, 96);
        errdefer local.free(handle_return);
        const owner_return = try local.alloc(u8, 513);
        errdefer local.free(owner_return);
        @memset(handle_return, 0x31);
        @memset(owner_return, 0xa7);
        handoff = .{ .heap = &heap, .handle_return = handle_return, .owner_return = owner_return };

        // On success the worker owns both allocations. A spawn error uses this scope's cleanup.
        break :spawn try std.Thread.spawn(.{}, Handoff.run, .{&handoff});
    };
    worker.join();
    if (!handoff.payloads_match) return error.DamagedPayload;

    // Joining establishes snapshot quiescence. Pending returns show work the owner can integrate.
    const pending = heap.snapshot();
    if (pending.live_small_allocations != 0 or demand.read().live_allocations != 0)
        return error.UnexpectedAccounting;
    heap.thread(0).flush();
    const recovered = heap.snapshot();
    if (recovered.free_bytes != recovered.data_bytes or recovered.largest_free_run != recovered
        .data_bytes) return error.IncompleteRecovery;
    std.debug.print(
        "mixed cross-thread: {d} queued returns integrated, {d} data bytes recovered\n",
        .{ pending.pending_returns, recovered.free_bytes },
    );
}
