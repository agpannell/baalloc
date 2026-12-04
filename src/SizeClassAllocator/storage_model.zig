//! Independent quiescent storage model used by allocator tests.

const std = @import("std");
const PagePool = @import("../PagePool.zig");
const SizeClassAllocator = @import("../SizeClassAllocator.zig");
const classes = @import("classes.zig");
const direct_runs = @import("../direct_runs.zig");
const direct_storage = @import("direct.zig");
const fixtures = @import("fixtures.zig");
const slot_groups = @import("slot_groups.zig");
const span_returns = @import("span_returns.zig");
const span_storage = @import("spans.zig");

const DirectCache = direct_runs.DirectCache;
const Node = span_returns.Node;
const SharedGroup = slot_groups.SharedGroup;
const SharedRuns = direct_runs.SharedRuns;
const SlotGroup = slot_groups.SlotGroup;
const Snapshot = SizeClassAllocator.Snapshot;
const Span = span_storage.Span;
const TestHeap = fixtures.TestHeap;
const Thread = SizeClassAllocator.Thread;
const cached_span_limit = span_storage.cached_span_limit;
const expectRecovered = fixtures.expectRecovered;
const expected_strides = classes.expected_strides;
const page_size = SizeClassAllocator.page_size;
const quantum = classes.quantum;
const span_size = SizeClassAllocator.span_size;

pub const TestLive = struct {
    memory: []u8,
    alignment: std.mem.Alignment,
    pattern: u8,
    capacity: usize,
    small: bool,
};

fn referenceStride(length: usize, alignment: usize) ?usize {
    for (expected_strides) |stride| {
        if (stride >= length and stride % alignment == 0) return stride;
    }
    return null;
}

fn testDescriptorIndex(owner: *SizeClassAllocator, span: *Span) !usize {
    const address = @intFromPtr(span);
    const start = @intFromPtr(owner.spans.ptr);
    try std.testing.expect(address >= start and address - start < owner.spans.len * @sizeOf(Span));
    try std.testing.expectEqual(0, (address - start) % @sizeOf(Span));
    return (address - start) / @sizeOf(Span);
}

fn markTestPages(occupied: []bool, first: usize, count: usize) !void {
    try std.testing.expect(first < occupied.len and count <= occupied.len - first);
    for (occupied[first..][0..count]) |*page| {
        try std.testing.expect(!page.*);
        page.* = true;
    }
}

fn markDirectRun(
    owner: *const SizeClassAllocator,
    occupied: []bool,
    run: *const PagePool.DirectRun,
    pages: usize,
) !void {
    const base = @intFromPtr(owner.data.ptr);
    try std.testing.expect(run.address >= base and run.address - base < owner.data.len);
    try std.testing.expectEqual(0, (run.address - base) % 4096);
    const first = (run.address - base) / 4096;
    try markTestPages(occupied, first, pages);
    try std.testing.expectEqual(run, &owner.pool.pages[first].direct_head);
    try std.testing.expectEqual(pages, run.page_count);
    for (owner.pool.pages[first + 1 ..][0 .. pages - 1]) |entry|
        try std.testing.expect(entry == .interior);
}

fn markDirectCache(
    owner: *const SizeClassAllocator,
    occupied: []bool,
    cache: *const DirectCache,
    page_budget: usize,
    large_limit: usize,
) !usize {
    var cached_pages: usize = 0;
    for (cache.heads, 1..) |head, pages| {
        var cursor = head;
        while (cursor) |run| : (cursor = run.next) {
            try markDirectRun(owner, occupied, run, pages);
            cached_pages += pages;
        }
    }
    var large_pages: usize = 0;
    var large_count: usize = 0;
    var large = cache.large;
    while (large) |run| : (large = run.next) {
        large_count += 1;
        try std.testing.expect(large_count <= 2);
        try std.testing.expect(run.page_count > DirectCache.max_run_pages);
        try std.testing.expect(run.page_count <= large_limit);
        try markDirectRun(owner, occupied, run, run.page_count);
        large_pages += run.page_count;
    }
    const separate_pages = if (cache.separates_large_runs) large_pages else 0;
    try std.testing.expect(separate_pages <= DirectCache.separate_large_budget);
    try std.testing.expectEqual(separate_pages, cache.separate_large_pages);
    cached_pages += large_pages;
    try std.testing.expect(cached_pages <= page_budget);
    try std.testing.expectEqual(cached_pages, cache.retained_pages);
    return cached_pages;
}

fn markSmallFreeSlot(slots: []bool, live: []const ?TestLive, slot: usize, address: usize) !void {
    try std.testing.expect(slot < slots.len and !slots[slot]);
    slots[slot] = true;
    for (live) |item| if (item) |allocation| {
        try std.testing.expect(address != @intFromPtr(allocation.memory.ptr));
    };
}

fn markBitmapSlots(
    slots: []bool,
    live: []const ?TestLive,
    base: usize,
    stride: usize,
    word: usize,
    bits: usize,
) !usize {
    var pending = bits;
    while (pending != 0) {
        const index = word * @bitSizeOf(usize) + @ctz(pending);
        try markSmallFreeSlot(slots, live, index, base + index * stride);
        pending &= pending - 1;
    }
    return @popCount(bits);
}

fn checkOverflowPages(
    owner: *const SizeClassAllocator,
    extension: *const SharedGroup.Extension,
    first: usize,
    occupied: []bool,
    live: []const ?TestLive,
    expected: *Snapshot,
) !void {
    const count = extension.stripes.len * SharedGroup.slots_per_stripe;
    const bytes = count * 64;
    const pages = (bytes + 4095) / 4096;
    const base = @intFromPtr(owner.data.ptr) + first * 4096;
    try std.testing.expectEqual(base, extension.overflow_base.load(.monotonic));
    try markTestPages(occupied, first, pages);
    for (owner.pool.pages[first..][0..pages], 0..) |entry, index|
        try std.testing.expectEqual(
            @as(*const PagePool.OverflowProvenance, @ptrCast(&extension.stripes[2 * index])),
            entry.small_overflow,
        );

    var clients: usize = 0;
    for (&extension.stripes, 0..) |*stripe, index| {
        for (&stripe.ready, 0..) |*ready, slot| {
            const address = base + (index * stripe.ready.len + slot) * 64;
            var found = false;
            for (live) |item| if (item) |allocation| {
                if (@intFromPtr(allocation.memory.ptr) == address) found = true;
            };
            try std.testing.expectEqual(!found, ready.load(.monotonic));
            clients += @intFromBool(found);
        }
    }
    expected.small_span_bytes += pages * 4096;
    if (clients != 0) {
        expected.live_span_bytes += pages * 4096;
    } else {
        expected.cached_span_bytes += pages * 4096;
    }
    expected.live_small_allocations += clients;
    expected.live_small_charged_bytes += clients * 64;
    expected.unused_slot_bytes += (count - clients) * 64;
    expected.span_tail_bytes += pages * 4096 - bytes;
}

// Reconstruct live extents from the client ledger and reserved extents from local inventories.
// Capacity comes from the literal class profile or original page-rounded request. The map and
// maximal free intervals must agree with these independently accounted extents.
pub fn checkLiveModel(owner: *SizeClassAllocator, live: []const ?TestLive) !void {
    var compact_classes: usize = 0;
    var expected: Snapshot = .{
        .root_bytes = @sizeOf(SizeClassAllocator),
        .backing_bytes = owner.backing_bytes,
        .metadata_bytes = owner.backing_bytes - owner.data.len,
        .data_bytes = owner.data.len,
    };
    const occupied = try std.testing.allocator.alloc(bool, owner.pool.pages.len);
    defer std.testing.allocator.free(occupied);
    @memset(occupied, false);
    const seen = try std.testing.allocator.alloc(bool, owner.spans.len);
    defer std.testing.allocator.free(seen);
    @memset(seen, false);
    const base = @intFromPtr(owner.data.ptr);
    for (live, 0..) |item, index| if (item) |allocation| {
        const address = @intFromPtr(allocation.memory.ptr);
        try std.testing.expect(address >= base and address - base < owner.data.len);
        try std.testing.expect(allocation.capacity <= owner.data.len - (address - base));
        try std.testing.expect(allocation.memory.len <= allocation.capacity);
        try std.testing.expectEqual(0, address % allocation.alignment.toByteUnits());
        for (allocation.memory) |byte|
            try std.testing.expectEqual(allocation.pattern, byte);
        for (live[0..index]) |other| if (other) |previous| {
            const other_address = @intFromPtr(previous.memory.ptr);
            try std.testing.expect(
                address + allocation.capacity <= other_address or other_address + previous
                    .capacity <= address,
            );
        };
        const page = (address - base) / 4096;
        if (allocation.small) {
            switch (owner.pool.pages[page]) {
                .small => |descriptor| {
                    const span: *Span = @ptrCast(@alignCast(descriptor));
                    _ = try testDescriptorIndex(owner, span);
                    try std.testing.expectEqual(.assigned, span.state);
                    try std.testing.expectEqual(allocation.capacity, span.class.stride());
                    const offset = address - @intFromPtr(span.base);
                    try std.testing.expect(
                        offset / allocation.capacity < 65536 / allocation.capacity,
                    );
                    try std.testing.expectEqual(0, offset % allocation.capacity);
                },
                .small_overflow => |descriptor| {
                    if (!SlotGroup.enabled) return error.TestExpectedEqual;
                    try std.testing.expectEqual(64, allocation.capacity);
                    try std.testing.expectEqual(0, (address - base) % 64);
                    for (owner.shared_extensions) |*extension| {
                        const first = extension.first_page orelse continue;
                        const relative_page = page -% first;
                        if (relative_page >= 10) continue;
                        try std.testing.expectEqual(
                            @as(
                                *const PagePool.OverflowProvenance,
                                @ptrCast(&extension.stripes[2 * relative_page]),
                            ),
                            descriptor,
                        );
                        break;
                    } else return error.TestExpectedEqual;
                },
                else => return error.TestExpectedEqual,
            }
        } else {
            expected.direct_allocations += 1;
            expected.direct_charged_bytes += allocation.capacity;
            try std.testing.expectEqual(0, (address - base) % 4096);
            const pages = allocation.capacity / 4096;
            try markTestPages(occupied, page, pages);
            const run = owner.pool.pages[page].direct_head;
            try std.testing.expectEqual(pages, run.page_count);
            try std.testing.expectEqual(address, run.address);
            for (owner.pool.pages[page + 1 ..][0 .. pages - 1]) |entry|
                try std.testing.expect(entry == .interior);
        }
    };

    var pending_direct = owner.pool.returned_direct.head.load(.acquire);
    while (pending_direct) |run| : (pending_direct = run.next) {
        try markDirectRun(owner, occupied, run, run.page_count);
        expected.pending_direct_bytes += run.page_count * page_size;
    }

    var debited_pages: usize = 0;
    for (&owner.shared_runs.groups, 0..) |*group, group_index| {
        const oversized_budget = if (group_index == 0) owner.shared_runs.oversizedLimit() else 0;
        const spare_budget = @max(SharedRuns.shared_large_pages, oversized_budget);
        for (&group.shards, 0..) |*shard, index| {
            const budget: usize = if (index < group.shard_count) group.page_budget else if (index <
                group.configuredShardCount()) spare_budget else 0;
            try std.testing.expect(shard.page_budget <= budget);
            const debit = budget - shard.page_budget;
            if (!group.lends_for_mixed_runs) {
                try std.testing.expect(debit <= SharedRuns.max_lease_pages);
            }
            const minimum = if (group.lends_for_mixed_runs) group.mixedLoanReserve() else SharedRuns
                .min_shard_pages;
            if (debit != 0) try std.testing.expect(shard.page_budget >= minimum);
            debited_pages += debit;
            const large_limit = if (index == group.shard_count and oversized_budget != 0)
                oversized_budget
            else
                DirectCache.max_retained_pages;
            var retention_budget: usize = shard.page_budget;
            if (index < group.shard_count and shard.cache.retained_pages > retention_budget) {
                // Only one large run can borrow the home handle's preferred range. Short bins still
                // have to fit the ordinary allowance, and the range reserves a short run.
                const handle_index = index * owner.shared_runs.groups.len + group_index;
                try std.testing.expect(handle_index < owner.threads.len);
                try std.testing.expect(direct_runs.canCarvePreferredLargeRun(&owner.pool));
                const range = owner.pool.preferredWindow(
                    handle_index,
                ) orelse return error.MissingPreferredRange;
                const run = shard.cache.large orelse return error.MissingRangeFundedRun;
                try std.testing.expectEqual(null, run.next);
                try std.testing.expect(run.address >= base);
                try std.testing.expect(range.contains(
                    (run.address - base) / page_size,
                    run.page_count,
                ));
                try std.testing.expect(
                    shard.cache.retained_pages -| run.page_count <= retention_budget,
                );
                retention_budget = range.end - range.first - DirectCache.max_run_pages;
            }
            const pages = try markDirectCache(
                owner,
                occupied,
                &shard.cache,
                retention_budget,
                large_limit,
            );
            try std.testing.expectEqual(pages != 0, shard.hasRuns());
            expected.cached_direct_bytes += pages * 4096;
        }
    }
    if (SlotGroup.enabled) {
        for (owner.shared_extensions) |*extension| {
            var assignments: usize = 0;
            for (owner.threads) |*handle| {
                assignments += @intFromBool(
                    handle.slot_group.shared_group.extension.load(.monotonic) == extension,
                );
            }
            try std.testing.expectEqual(
                @intFromBool(extension.claimed.load(.monotonic)),
                assignments,
            );
        }
    }
    for (owner.threads) |*handle| {
        const encoded = handle.slot_group.route.load(.monotonic);
        const tag = SlotGroup.routeTag(encoded);
        const local_base = handle.slot_group.localBase();
        const shared_base = handle.slot_group.sharedBase();
        const extension: ?*SharedGroup.Extension = if (SlotGroup.enabled and tag > SlotGroup
            .shared_route) handle.slot_group.shared_group.extension.load(
            .monotonic,
        ) else null;
        const overflow_base = if (extension) |extra| extra.overflow_base.load(.monotonic) else 0;
        var range_seen = [_]bool{ local_base == 0, shared_base == 0, overflow_base == 0 };
        if (SlotGroup.enabled) {
            if (extension) |extra| {
                if (extra.first_page) |first| {
                    try checkOverflowPages(owner, extra, first, occupied, live, &expected);
                    range_seen[2] = true;
                }
            }
        }
        if (local_base == 0) {
            for (&handle.slot_group.available) |*state|
                try std.testing.expect(!state.load(.monotonic));
        }
        const borrowed: usize = handle.direct.state.lease_pages;
        const home = owner.shared_runs.groupForHandle(handle.index);
        if (!home.lends_for_mixed_runs) {
            try std.testing.expect(borrowed <= SharedRuns.max_lease_pages);
        }
        try std.testing.expect(borrowed <= debited_pages);
        debited_pages -= borrowed;
        const budget = if (direct_storage.sharesDirectBudget(
            handle,
        )) DirectCache.combined_budget else handle.direct.cache.localBudget() + borrowed;
        expected.cached_direct_bytes += (try markDirectCache(
            owner,
            occupied,
            &handle.direct.cache,
            budget,
            DirectCache.max_retained_pages,
        )) * 4096;
        var active_classes: usize = 0;
        for (handle.classes, 0..) |inventory, class_index| {
            const detached = inventory.detachedWarm();
            if (detached) |span| {
                try std.testing.expect(inventory.first == null and inventory.active == null);
                try std.testing.expect(span.next == null);
            }
            active_classes += @intFromBool(inventory.first != null or detached != null);
            var compact = false;
            var active_seen = inventory.active == null;
            var warm_seen = inventory.warmSpan() == null;
            var empty_count: usize = 0;
            var cursor = inventory.first orelse detached;
            while (cursor) |span| : (cursor = span.next) {
                const descriptor = try testDescriptorIndex(owner, span);
                try std.testing.expect(!seen[descriptor]);
                seen[descriptor] = true;
                try std.testing.expectEqual(.assigned, span.state);
                try std.testing.expectEqual(handle, span.owner_handle);
                for (&span.returns.queues) |*lane| {
                    try std.testing.expectEqual(handle, lane.route.owner);
                    try std.testing.expectEqual(span.base, lane.route.base);
                    try std.testing.expectEqual(span.bitmap_shift, lane.route.bitmap_shift);
                }
                try std.testing.expectEqual(class_index, @as(usize, @backingInt(span.class)));
                const base_address = @intFromPtr(span.base);
                const stride = expected_strides[class_index];
                const slot_alignment = stride & (0 -% stride);
                try std.testing.expectEqual(0, base_address % 4096);
                try std.testing.expectEqual(0, base_address % slot_alignment);
                const first_page = (@intFromPtr(span.base) - base) / 4096;
                const pages: usize = span.page_count.load(.monotonic);
                const span_bytes = pages * 4096;
                if (span_bytes != 65536) {
                    compact = true;
                    try std.testing.expect(stride != 64);
                    try std.testing.expectEqual(0, span_bytes % @max(4096, slot_alignment));
                    try std.testing.expect(span_bytes >= 4096 and span_bytes <= 61440);
                    try std.testing.expectEqual(
                        65536 / stride,
                        span_bytes / stride + (65536 - span_bytes) / stride,
                    );
                }
                try markTestPages(occupied, first_page, pages);
                for (
                    owner.pool.pages[first_page..][0..pages],
                ) |page| try std.testing.expectEqual(
                    @as(*PagePool.SpanProvenance, @ptrCast(span)),
                    page.small,
                );
                if (inventory.active == span) {
                    active_seen = true;
                    if (span.outstanding == 0) try std.testing.expectEqual(
                        span,
                        inventory.warmSpan(),
                    );
                }
                if (inventory.warmSpan() == span) {
                    warm_seen = true;
                    try std.testing.expectEqual(0, span.outstanding);
                }
                const span_begin = @intFromPtr(span.base);
                const capacity = span_bytes / stride;
                var clients: usize = 0;
                for (live) |item| if (item) |allocation| {
                    const address = @intFromPtr(allocation.memory.ptr);
                    if (allocation.small and address >= span_begin and address - span_begin <
                        span_bytes) clients += 1;
                };
                if (span.outstanding == 0) empty_count += 1;
                try std.testing.expect(span.next_slot <= capacity);
                var free_slots: [span_size / quantum]bool = @splat(false);
                var counts: [2]usize = @splat(0);
                // Pending nodes stay pinned and must occupy different slots from live objects and
                // integrated local inventory.
                var heads: [2 + span_returns.lane_count]?*Node = undefined;
                heads[0] = span.head;
                heads[1] = if (span.bitmap_shift == 0) span.detached.list else null;
                for (&span.returns.queues, heads[2..]) |*queue, *head| {
                    head.* = queue.list.head.load(.acquire);
                }
                for (heads, 0..) |first, index| {
                    const count = &counts[@intFromBool(index != 0)];
                    var node = first;
                    while (node) |returned| : (node = returned.next) {
                        const address = @intFromPtr(returned);
                        try std.testing.expect(
                            address >= span_begin and address - span_begin < span_bytes,
                        );
                        const offset = address - span_begin;
                        try std.testing.expectEqual(0, offset % stride);
                        try markSmallFreeSlot(
                            free_slots[0..span.next_slot],
                            live,
                            offset / stride,
                            address,
                        );
                        count.* += 1;
                    }
                }
                if (span.ordered_remaining != 0) {
                    try std.testing.expectEqual(@as(usize, Span.ordered_stride), stride);
                    try std.testing.expect(
                        span.prepared_order and span.ordered_remaining <= span.next_slot,
                    );
                    for (span.next_slot - span.ordered_remaining..span.next_slot) |ordinal| {
                        const slot = Span.orderedSlot(ordinal);
                        try markSmallFreeSlot(
                            free_slots[0..span.next_slot],
                            live,
                            slot,
                            span_begin + slot * stride,
                        );
                    }
                    counts[0] += span.ordered_remaining;
                }
                if (stride == 8192) {
                    try std.testing.expectEqual(null, span.head);
                } else try std.testing.expectEqual(0, span.local_slots);
                counts[0] += try markBitmapSlots(
                    free_slots[0..span.next_slot],
                    live,
                    span_begin,
                    stride,
                    0,
                    span.local_slots,
                );
                if (span.bitmap_shift != 0) {
                    try std.testing.expectEqual(
                        stride,
                        @as(usize, 1) << @intCast(span.bitmap_shift),
                    );
                    counts[1] += try markBitmapSlots(
                        free_slots[0..span.next_slot],
                        live,
                        span_begin,
                        stride,
                        span.detached_word,
                        span.detached.bits,
                    );
                }
                for (&span.returns.queues) |*queue| {
                    for (&queue.pending, 0..) |*word, index| {
                        const bits = word.load(.acquire);
                        if (span.bitmap_shift == 0) try std.testing.expectEqual(0, bits);
                        counts[1] += try markBitmapSlots(
                            free_slots[0..span.next_slot],
                            live,
                            span_begin,
                            stride,
                            index,
                            bits,
                        );
                    }
                }
                var group_ready: usize = 0;
                for (
                    [_]usize{ local_base, shared_base, overflow_base },
                    &range_seen,
                    0..,
                ) |range_base, *seen_range, range_index| {
                    if (range_base == 0 or range_base -% span_begin >= span_bytes) continue;
                    const local = range_index == 0;
                    const extra = range_index == 2;
                    try std.testing.expect(!seen_range.*);
                    seen_range.* = true;
                    if (extra or (local and shared_base != 0)) try std.testing.expect(
                        shared_base -% span_begin < span_bytes,
                    );
                    try std.testing.expectEqual(@as(usize, SlotGroup.stride), stride);
                    const first_slot = (range_base - span_begin) / stride;
                    const range_slots: usize = if (extra) SharedGroup
                        .overflow_slots else if (!local) SharedGroup.slots else SlotGroup.slots;
                    try std.testing.expect(span.next_slot >= first_slot + range_slots);
                    for (0..range_slots) |group_slot| {
                        const slot = first_slot + group_slot;
                        const address = span_begin + slot * stride;
                        const ready = if (SlotGroup.enabled and !local) ready: {
                            const index = group_slot / SharedGroup.slots_per_stripe;
                            const shared = handle.slot_group.shared_group;
                            const stripe = if (extra) &extension.?.stripes[index] else &shared
                                .stripes[index];
                            break :ready stripe.ready[group_slot % SharedGroup.slots_per_stripe]
                                .load(
                                .monotonic,
                            );
                        } else handle.slot_group.available[group_slot].load(.monotonic);
                        if (ready) {
                            try markSmallFreeSlot(
                                free_slots[0..span.next_slot],
                                live,
                                slot,
                                address,
                            );
                            group_ready += 1;
                        } else {
                            var client_found = false;
                            for (live) |item| if (item) |entry| {
                                if (@intFromPtr(entry.memory.ptr) == address) client_found = true;
                            };
                            try std.testing.expect(client_found);
                        }
                    }
                }
                counts[0] += group_ready;
                try std.testing.expectEqual(clients + counts[1] + group_ready, span.outstanding);
                expected.small_span_bytes += span_bytes;
                expected.live_small_allocations += clients;
                expected.live_small_charged_bytes += clients * stride;
                expected.pending_returns += counts[1];
                expected.pending_return_bytes += counts[1] * stride;
                expected.unused_slot_bytes += (counts[0] + capacity - span.next_slot) * stride;
                expected.span_tail_bytes += span_bytes % stride;
                if (clients != 0) {
                    expected.live_span_bytes += span_bytes;
                } else if (counts[1] != 0) {
                    expected.pending_span_bytes += span_bytes;
                } else {
                    expected.cached_span_bytes += span_bytes;
                }
                try std.testing.expectEqual(
                    capacity,
                    clients + counts[0] + counts[1] + capacity - span.next_slot,
                );
            }
            compact_classes += @intFromBool(compact);
            try std.testing.expect(active_seen and warm_seen and empty_count <= cached_span_limit);
            try std.testing.expectEqual(
                empty_count,
                span_storage.testRetainedEmptyCount(handle, class_index),
            );
            const group_count = @intFromBool(
                (local_base != 0 or shared_base != 0) and expected_strides[class_index] == 64,
            );
            try std.testing.expect(empty_count + group_count <= cached_span_limit);
            if (inventory.warmSpan() == null) try std.testing.expect(
                empty_count < cached_span_limit,
            );
        }
        try std.testing.expectEqual(active_classes, handle.assigned_classes.load(.monotonic));
        for (range_seen) |seen_range|
            try std.testing.expect(seen_range);
    }
    try std.testing.expectEqual(compact_classes, owner.compact_classes);
    try std.testing.expect(compact_classes <= owner.spans.len - owner.data.len / 65536);
    try std.testing.expectEqual(0, debited_pages);
    var available = owner.available_spans;
    while (available) |span| : (available = span.next) {
        const index = try testDescriptorIndex(owner, span);
        try std.testing.expect(!seen[index]);
        seen[index] = true;
        try std.testing.expectEqual(.available, span.state);
        try std.testing.expectEqual(0, span.outstanding);
        try std.testing.expectEqual(0, span.next_slot);
        try std.testing.expectEqual(null, span.head);
        try std.testing.expectEqual(0, span.local_slots);
        try std.testing.expectEqual(0, span.detached.bits);
        try std.testing.expect(span.returns.empty());
    }
    for (seen) |visited|
        try std.testing.expect(visited);

    const tail_open = owner.pool.directTailOpen();
    var detached_pages: usize = 0;
    var next = owner.pool.free_head;
    var page: usize = 0;
    while (page < occupied.len) {
        if (occupied[page]) {
            page += 1;
            continue;
        }
        const first = page;
        while (page < occupied.len and !occupied[page]) : (page += 1) {}
        expected.free_bytes += (page - first) * 4096;
        expected.largest_free_run = @max(expected.largest_free_run, (page - first) * 4096);
        var interior = first;
        if (tail_open) {
            try std.testing.expectEqual(occupied.len, page);
            detached_pages = page - first;
        } else {
            try std.testing.expectEqual(@as(?usize, first), next);
            try std.testing.expectEqual(.free_head, std.meta.activeTag(owner.pool.pages[first]));
            try std.testing.expectEqual(page - first, owner.pool.pages[first].free_head.page_count);
            next = owner.pool.pages[first].free_head.next;
            interior += 1;
        }
        for (owner.pool.pages[interior..page]) |entry|
            try std.testing.expect(entry == .interior);
    }
    try std.testing.expectEqual(null, next);
    try std.testing.expectEqual(detached_pages, owner.pool.directTailPages());
    try std.testing.expectEqualDeep(expected, owner.snapshot());
}

// Model a moving remap from the quiescent inventory before it changes.
fn testCachedGrowth(handle: *const Thread, allocation: TestLive, length: usize) ?TestLive {
    if (length <= 8192) return null;
    const rounded = std.mem.alignForward(usize, length, 4096);
    var exact: ?TestLive = null;
    for (handle.direct.cache.heads, 1..) |head, pages| {
        const capacity = pages * 4096;
        if (capacity < rounded or capacity > 2 * rounded) continue;
        var cursor = head;
        while (cursor) |run| : (cursor = run.next) {
            if (run.address % allocation.alignment.toByteUnits() != 0) continue;
            const pointer: [*]u8 = @ptrFromInt(run.address);
            const replacement: TestLive = .{
                .memory = pointer[0..length],
                .alignment = allocation.alignment,
                .pattern = allocation.pattern,
                .capacity = capacity,
                .small = false,
            };
            if (capacity > rounded) return replacement;
            exact = replacement;
            break;
        }
    }
    return exact;
}

test "mixed allocation and resize preserve an independent live-storage ledger" {
    const heap = try TestHeap.create(192, 3);
    defer heap.destroy();
    var live: [48]?TestLive = @splat(null);
    defer for (&live) |*item| if (item.*) |allocation| {
        heap.owner.free(allocation.memory);
        item.* = null;
    };
    var random_state = std.Random.DefaultPrng.init(0x51b272e9);
    const random = random_state.random();
    for (0..1800) |operation| {
        const handle = heap.owner.thread(random.uintLessThan(usize, 3));
        const allocator = handle.allocator();
        const index = random.uintLessThan(usize, live.len);
        if (live[index]) |*allocation| {
            if (operation % 3 == 0) {
                if (operation % 2 == 0) {
                    heap.owner.free(allocation.memory);
                } else {
                    allocator.rawFree(allocation.memory, allocation.alignment, 0);
                }
                live[index] = null;
            } else {
                const length = random.uintLessThan(usize, allocation.capacity + 4097) + 1;
                const previous = allocation.*;
                const allow_move = operation % 2 != 0;
                const expected: ?TestLive = if (length <= previous.capacity) block: {
                    var item = previous;
                    item.memory = previous.memory.ptr[0..length];
                    break :block item;
                } else if (allow_move) testCachedGrowth(handle, previous, length) else null;
                const pointer: ?[*]u8 = if (allow_move) allocator.rawRemap(
                    previous.memory,
                    previous.alignment,
                    length,
                    0,
                ) else if (allocator.rawResize(
                    previous.memory,
                    previous.alignment,
                    length,
                    0,
                )) previous.memory.ptr else null;
                if (pointer) |bytes| allocation.memory = bytes[0..length];
                try std.testing.expectEqual(
                    if (expected) |item| item.memory.ptr else null,
                    pointer,
                );
                if (expected) |item| {
                    allocation.* = item;
                    for (allocation.memory[0..@min(length, previous.memory.len)]) |byte|
                        try std.testing.expectEqual(allocation.pattern, byte);
                    @memset(allocation.memory, allocation.pattern);
                }
            }
        } else {
            const bound: usize = switch (operation % 4) {
                0 => 64,
                1 => 1024,
                2 => 8192,
                else => 32768,
            };
            const length = random.uintLessThan(usize, bound) + 1;
            const alignment: std.mem.Alignment = .fromByteUnits(
                @as(usize, 1) << @intCast(random.uintLessThan(usize, 18)),
            );
            if (allocator.rawAlloc(length, alignment, 0)) |pointer| {
                const page = (@intFromPtr(pointer) - @intFromPtr(heap.owner.data.ptr)) / 4096;
                const entry = heap.owner.pool.pages[page];
                const small = entry == .small or entry == .small_overflow;
                const capacity = if (small) referenceStride(
                    length,
                    alignment.toByteUnits(),
                ).? else (length + 4095) / 4096 * 4096;
                const pattern: u8 = @truncate(operation + 1);
                @memset(pointer[0..length], pattern);
                live[index] = .{
                    .memory = pointer[0..length],
                    .alignment = alignment,
                    .pattern = pattern,
                    .capacity = capacity,
                    .small = small,
                };
            }
        }
        if (operation % 47 == 0) heap.owner.thread(operation % 3).flush();
        try checkLiveModel(heap.owner, &live);
    }
    for (&live) |*item| if (item.*) |allocation| {
        heap.owner.free(allocation.memory);
        item.* = null;
    };
    try checkLiveModel(heap.owner, &live);
    try expectRecovered(heap.owner);
    try checkLiveModel(heap.owner, &live);
}

test "the storage ledger accounts for the detached direct suffix" {
    const heap = try TestHeap.create(80, 1);
    defer heap.destroy();
    const owner = heap.owner;
    const base = @intFromPtr(owner.data.ptr);
    {
        const pointer = opening: {
            try std.testing.expect(owner.pool.mutex.tryLock());
            defer owner.pool.mutex.unlock();
            break :opening owner.pool.openDirectTail(base, 9) orelse return error.MissingTail;
        };
        const memory = pointer[0 .. 9 * page_size];
        defer owner.free(memory);
        @memset(memory, 0x31);
        try std.testing.expectEqual(71 * page_size, owner.snapshot().free_bytes);
        try checkLiveModel(
            owner,
            &.{
                .{
                    .memory = memory,
                    .alignment = .fromByteUnits(page_size),
                    .pattern = 0x31,
                    .capacity = memory.len,
                    .small = false,
                },
            },
        );
    }
    try expectRecovered(owner);
    try checkLiveModel(owner, &.{});
}

test "the storage ledger includes a preferred home run above its ordinary budget" {
    const heap = try TestHeap.create(12 * 400, 12);
    defer heap.destroy();
    const owner = heap.owner;
    const allocator = owner.thread(0).allocator();
    var short: [13]?[]u8 = @splat(null);
    defer for (short) |slot| if (slot) |bytes| allocator.free(bytes);
    for (&short) |*slot| slot.* = try allocator.alloc(u8, 16 * page_size);
    for (&short) |*slot| {
        allocator.free(slot.*.?);
        slot.* = null;
    }
    const large_len = 140 * page_size;
    allocator.free(try allocator.alloc(u8, large_len));
    const large = try allocator.alloc(u8, large_len);
    const large_address = @intFromPtr(large.ptr);
    allocator.free(large);

    const home = &owner.shared_runs.groupForHandle(0).shards[0];
    try std.testing.expectEqual(140, home.cache.retained_pages);
    try std.testing.expect(home.cache.retained_pages > home.page_budget);
    try checkLiveModel(owner, &.{});
    {
        const reused = try allocator.alloc(u8, large_len);
        defer allocator.free(reused);
        try std.testing.expectEqual(large_address, @intFromPtr(reused.ptr));
    }
    try expectRecovered(owner);
}

test "a generated short direct batch trace agrees with the storage ledger" {
    const heap = try TestHeap.create(8192, 4);
    defer heap.destroy();
    const owner = heap.owner;
    var generator = std.Random.DefaultPrng.init(0x175a290b);
    const random = generator.random();
    for (0..32) |cycle| {
        const handle = owner.thread(cycle % 4);
        var requests: [4]Thread.BatchRequest = undefined;
        for (&requests) |*request| {
            const pages = 9 + random.uintLessThan(usize, 8);
            request.* = .{ .length = pages * page_size - cycle };
        }
        var output: [requests.len][]u8 = undefined;
        try handle.allocBatch(&requests, &output);
        defer handle.freeBatch(&output);
        var live: [requests.len]?TestLive = undefined;
        for (&live, output, 0..) |*item, memory, index| {
            const pattern: u8 = @intCast(1 + cycle * requests.len + index);
            @memset(memory, pattern);
            item.* = .{
                .memory = memory,
                .alignment = .fromByteUnits(page_size),
                .pattern = pattern,
                .capacity = std.mem.alignForward(usize, requests[index].length, page_size),
                .small = false,
            };
        }
        try checkLiveModel(owner, &live);
    }
    try checkLiveModel(owner, &.{});
    try expectRecovered(owner);
}
