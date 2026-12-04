//! Count quiescent ownership of the allocator's backing.

const std = @import("std");
const Demand = @import("../Demand.zig");
const Heap = @import("../SizeClassAllocator.zig");
const fixtures = @import("fixtures.zig");
const slot_groups = @import("slot_groups.zig");

const TestHeap = fixtures.TestHeap;
const expectRecovered = fixtures.expectRecovered;
const SlotGroup = slot_groups.SlotGroup;
const SharedGroup = slot_groups.SharedGroup;
const Snapshot = Heap.Snapshot;
const page_size = Heap.page_size;
const span_size = Heap.span_size;

pub fn capture(self: *const Heap) Snapshot {
    var result: Snapshot = .{
        .root_bytes = @sizeOf(Heap),
        .backing_bytes = self.backing_bytes,
        .metadata_bytes = self.backing_bytes - self.data.len,
        .data_bytes = self.data.len,
    };
    result.free_bytes = self.pool.directTailPages() * page_size;
    result.largest_free_run = result.free_bytes;
    var cursor = self.pool.free_head;
    while (cursor) |first| {
        const run = self.pool.pages[first].free_head;
        const bytes = run.page_count * page_size;
        result.free_bytes += bytes;
        result.largest_free_run = @max(result.largest_free_run, bytes);
        cursor = run.next;
    }
    for (self.pool.pages) |page| switch (page) {
        .direct_head => |run| {
            result.direct_allocations += 1;
            result.direct_charged_bytes += run.page_count * page_size;
        },
        else => {},
    };
    if (SlotGroup.enabled) {
        for (self.shared_extensions) |*extension| {
            if (extension.first_page == null) continue;
            var available: usize = 0;
            for (&extension.stripes) |*stripe| {
                for (&stripe.ready) |*slot| available += @intFromBool(slot.load(.monotonic));
            }
            const live = SharedGroup.overflow_slots - available;
            if (live == 0) {
                result.cached_span_bytes += SharedGroup.overflow_extent;
            } else {
                result.live_span_bytes += SharedGroup.overflow_extent;
            }
            result.small_span_bytes += SharedGroup.overflow_extent;
            result.live_small_allocations += live;
            result.live_small_charged_bytes += live * SlotGroup.stride;
            result.unused_slot_bytes += available * SlotGroup.stride;
        }
    }
    for (self.threads) |*handle| {
        result.direct_allocations -= handle.direct.cache.runCount();
        result.cached_direct_bytes += handle.direct.cache.retained_pages * page_size;
    }
    for (&self.shared_runs.groups) |*group| {
        for (group.shards[0..group.configuredShardCount()]) |*shard| {
            result.direct_allocations -= shard.cache.runCount();
            result.cached_direct_bytes += shard.cache.retained_pages * page_size;
        }
    }
    var returned = self.pool.returned_direct.head.load(.acquire);
    while (returned) |run| : (returned = run.next) {
        result.direct_allocations -= 1;
        result.pending_direct_bytes += run.page_count * page_size;
    }
    result.direct_charged_bytes -= result.cached_direct_bytes + result.pending_direct_bytes;
    for (self.spans) |*span| {
        if (span.state == .available) continue;
        std.debug.assert(span.state == .assigned);
        var pending: usize = if (span.bitmap_shift != 0) @popCount(span.detached.bits) else 0;
        if (span.bitmap_shift == 0) {
            var detached = span.detached.list;
            while (detached) |item| : (detached = item.next) pending += 1;
        }
        for (&span.returns.queues) |*queue| {
            var node = queue.list.head.load(.acquire);
            while (node) |item| : (node = item.next) pending += 1;
            for (&queue.pending) |*word| pending += @popCount(word.load(.acquire));
        }
        var outstanding = span.outstanding;
        if (SlotGroup.enabled and span.class == slot_groups.slot_group_class) {
            // The 64-byte ready ranges always use full spans, so membership uses a 64 KiB interval.
            const group = &span.owner_handle.slot_group;
            const route = group.route.load(.monotonic);
            const tag = SlotGroup.routeTag(route);
            const span_base = @intFromPtr(span.base);
            const local_base = group.localBase();
            if (local_base != 0 and local_base -% span_base < span_size) {
                for (&group.available) |*state| outstanding -= @intFromBool(state.load(.monotonic));
            }
            const shared_base = if (tag == 0) 0 else SlotGroup.addressOf(route);
            if (shared_base != 0 and shared_base -% span_base < span_size) {
                for (&group.shared_group.stripes) |*stripe| {
                    for (
                        &stripe.ready,
                    ) |*ready| outstanding -= @intFromBool(ready.load(.monotonic));
                }
            }
            if (tag != 0 and tag != SlotGroup.shared_route) {
                const extension = group.shared_group.extension.load(.monotonic).?;
                const extra = extension.overflow_base.load(.monotonic);
                if (extension.first_page == null and extra -% span_base < span_size) {
                    for (&extension.stripes) |*stripe| {
                        for (
                            &stripe.ready,
                        ) |*ready| outstanding -= @intFromBool(ready.load(.monotonic));
                    }
                }
            }
        }
        std.debug.assert(pending <= outstanding);
        const live = outstanding - pending;
        const stride = span.class.stride();
        const bytes = span.byteSize();
        result.small_span_bytes += bytes;
        if (live != 0) {
            result.live_span_bytes += bytes;
        } else if (pending != 0) {
            result.pending_span_bytes += bytes;
        } else {
            result.cached_span_bytes += bytes;
        }
        result.live_small_allocations += live;
        result.live_small_charged_bytes += live * stride;
        result.pending_returns += pending;
        result.pending_return_bytes += pending * stride;
        result.unused_slot_bytes += (bytes / stride - outstanding) * stride;
        result.span_tail_bytes += bytes % stride;
    }
    return result;
}

test "observations separate logical clients, pending returns, warm spans and direct charge" {
    const heap = try TestHeap.create(64, 2);
    defer heap.destroy();
    var demand: Demand = .{};
    heap.owner.deinit();
    try heap.owner.init(heap.backing, 2, &demand);
    const allocator = heap.owner.thread(0).allocator();
    const aligned = try allocator.alignedAlloc(u8, .fromByteUnits(32), 37);
    var large = try allocator.alloc(u8, 5000);
    const direct = try allocator.alloc(u8, 12289);
    const live = heap.owner.snapshot();
    try std.testing.expectEqual(2 * span_size, live.live_span_bytes);
    try std.testing.expectEqual(2, live.live_small_allocations);
    try std.testing.expectEqual(64 + 5120, live.live_small_charged_bytes);
    try std.testing.expectEqual(4 * page_size, live.direct_charged_bytes);
    try std.testing.expectEqual(1, live.direct_allocations);
    try std.testing.expectEqual(37 + 5000 + 12289, demand.read().live_bytes);
    try std.testing.expect(allocator.resize(large, 17));
    large = large[0..17];
    try std.testing.expectEqual(64 + 5120 + 4 * page_size, demand.read().live_charged_bytes);
    heap.owner.free(aligned);
    allocator.free(large);
    const waiting = heap.owner.snapshot();
    try std.testing.expectEqual(0, waiting.live_small_allocations);
    try std.testing.expectEqual(1, waiting.pending_returns);
    try std.testing.expectEqual(64, waiting.pending_return_bytes);
    try std.testing.expectEqual(span_size, waiting.pending_span_bytes);
    try std.testing.expectEqual(span_size, waiting.cached_span_bytes);
    try std.testing.expectEqual(0, waiting.live_span_bytes);
    try std.testing.expectEqual(12289, demand.read().live_bytes);
    try std.testing.expectEqual(4 * page_size, demand.read().live_charged_bytes);
    const direct_bytes = waiting.direct_charged_bytes + waiting.cached_direct_bytes;
    try std.testing.expectEqual(
        waiting.data_bytes,
        waiting.free_bytes + waiting.small_span_bytes + direct_bytes,
    );
    try std.testing.expectEqual(
        waiting.small_span_bytes,
        waiting.live_small_charged_bytes + waiting.pending_return_bytes + waiting
            .unused_slot_bytes + waiting.span_tail_bytes,
    );
    try std.testing.expectEqual(heap.backing.len, waiting.metadata_bytes + waiting.data_bytes);
    heap.owner.free(direct);
    try expectRecovered(heap.owner);
    const recovered = heap.owner.snapshot();
    try std.testing.expectEqual(recovered.data_bytes, recovered.free_bytes);
    try std.testing.expectEqual(recovered.data_bytes, recovered.largest_free_run);
    try std.testing.expectEqual(0, recovered.small_span_bytes);
    try std.testing.expectEqual(0, recovered.direct_allocations);
    const totals = demand.read();
    try std.testing.expectEqual(0, totals.live_bytes);
    try std.testing.expectEqual(0, totals.live_charged_bytes);
    try std.testing.expectEqual(totals.allocations, totals.releases);
    try std.testing.expectEqual(1, totals.resizes);
}
