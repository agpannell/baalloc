//! Grouped allocation and release of independently owned slices.

const std = @import("std");
const Demand = @import("../Demand.zig");
const PagePool = @import("../PagePool.zig");
const SizeClassAllocator = @import("../SizeClassAllocator.zig");
const callbacks = @import("adapter.zig");
const classes = @import("classes.zig");
const direct_runs = @import("../direct_runs.zig");
const direct_storage = @import("direct.zig");
const fixtures = @import("fixtures.zig");
const page_supply = @import("arena.zig");
const slot_groups = @import("slot_groups.zig");
const span_returns = @import("span_returns.zig");
const span_storage = @import("spans.zig");

const BatchRequest = Thread.BatchRequest;
const DirectCache = direct_runs.DirectCache;
const Node = span_returns.Node;
const SharedGroup = slot_groups.SharedGroup;
const SlotGroup = slot_groups.SlotGroup;
const SpanReturns = span_storage.SpanReturns;
const TestHeap = fixtures.TestHeap;
const TestPause = fixtures.TestPause;
const Thread = SizeClassAllocator.Thread;
const allocate = callbacks.allocate;
const classFor = classes.classFor;
const expectRecovered = fixtures.expectRecovered;
const isGroupRequest = slot_groups.isGroupRequest;
const page_size = SizeClassAllocator.page_size;
const pages_per_span = span_storage.pages_per_span;
const slot_group_class = slot_groups.slot_group_class;
const small_limit = SizeClassAllocator.small_limit;
const span_size = SizeClassAllocator.span_size;

fn emptyPointer(request: BatchRequest) [*]u8 {
    return @ptrFromInt(request.alignment.backward(std.math.maxInt(usize)));
}

// Use scalar routing when each request needs observation or its shared-group policy.
pub fn allocBatch(
    self: *Thread,
    requests: []const BatchRequest,
    output: [][]u8,
) std.mem.Allocator.Error!void {
    std.debug.assert(requests.len == output.len);
    if (self.owner.demand != null or (SlotGroup.enabled and usesSharedSlots(self, requests))) {
        return allocScalarBatch(self, requests, output);
    }

    var filled: usize = 0;
    var grouped = false;
    while (filled < requests.len) {
        const end = filled + @min(batch_group_limit, requests.len - filled);
        const reserved = reserveDirectBatch(
            self,
            requests[filled..end],
            output[filled..end],
            &grouped,
        );
        if (reserved != 0) {
            filled += reserved;
            continue;
        }
        // Consecutive hits share their inventory's guard for at most one group. Misses relinquish
        // the guard before any peer recovery.
        var held: ?*std.atomic.Mutex = null;
        while (filled < end) : (filled += 1) {
            const request = requests[filled];
            if (request.length == 0) {
                output[filled] = emptyPointer(request)[0..0];
                continue;
            }
            const class = classFor(request.length, request.alignment);
            const mutex = if (class != null) &self.mutex else &self.direct.state.mutex;
            if (held != mutex) {
                if (held) |previous| previous.unlock();
                page_supply.lockInventory(mutex);
                held = mutex;
            }
            const hit = if (class) |small| block: {
                if (SlotGroup.enabled and small == slot_group_class) {
                    if (slot_groups.takeGroupSlot(self, false, true)) |bytes| break :block bytes;
                }
                break :block span_storage.takeActive(self, &self.classes[@backingInt(small)]);
            } else self.direct.cache.take(page_supply.pagesFor(request.length), request.alignment);
            if (hit) |pointer| {
                output[filled] = pointer[0..request.length];
                continue;
            }
            held = null;
            const result = if (class) |small| callbacks.allocateSmallAfterMiss(
                self,
                small,
                request.length,
                request.alignment,
            ) else callbacks.allocateDirectAfterMiss(
                self,
                page_supply.pagesFor(request.length),
                request.alignment,
            );
            const pointer = result orelse {
                @branchHint(.cold);
                if (!grouped) {
                    self.freeBatch(output[0..filled]);
                    return error.OutOfMemory;
                }
                return retryBatch(self, requests, output, filled);
            };
            output[filled] = pointer[0..request.length];
        }
        if (held) |mutex| mutex.unlock();
    }
}

fn allocScalarBatch(
    self: *Thread,
    requests: []const BatchRequest,
    output: [][]u8,
) std.mem.Allocator.Error!void {
    const adapter = self.allocator();
    var filled: usize = 0;
    errdefer self.freeBatch(output[0..filled]);
    for (requests, output) |request, *bytes| {
        const pointer = if (request.length == 0) emptyPointer(
            request,
        ) else adapter.rawAlloc(
            request.length,
            request.alignment,
            @returnAddress(),
        ) orelse return error.OutOfMemory;
        bytes.* = pointer[0..request.length];
        filled += 1;
    }
}

// Return speculative direct placements to common supply so their physical extents can coalesce
// before a single per-request retry. The output has yet to be exposed to the caller.
noinline fn retryBatch(
    self: *Thread,
    requests: []const BatchRequest,
    output: [][]u8,
    filled: usize,
) std.mem.Allocator.Error!void {
    const owner = self.owner;
    var runs: PagePool.DirectReturns = .{};
    for (output[0..filled]) |bytes| {
        if (bytes.len == 0) continue;
        switch (page_supply.locate(owner, bytes)) {
            .direct => |run| runs.prepend(run),
            else => callbacks.releaseStorage(owner, bytes, self, false, false),
        }
    }
    runs.publish(&owner.pool);
    return allocScalarBatch(self, requests, output);
}

// In heaps with shared oversized inventory, group eligible short requests so a batch return can
// restore a wider free extent. Individual slices still have exact page charges.
inline fn reserveDirectBatch(
    self: *Thread,
    requests: []const BatchRequest,
    output: [][]u8,
    grouped: *bool,
) usize {
    const max_pages = DirectCache.max_run_pages;
    const owner = self.owner;
    if (requests.len < 2 or !owner.shared_runs.hasOrderedOversizedSupply(
        owner.pool.pages.len,
    )) return 0;
    var counts: [batch_group_limit]u8 = undefined;
    var total: usize = 0;
    for (requests, counts[0..requests.len]) |request, *count| {
        const charge = page_supply.pagesFor(request.length);
        if (charge <= max_pages / 2 or charge > max_pages or request.alignment.toByteUnits() >
            page_size) return 0;
        count.* = @intCast(charge);
        total += charge;
    }
    // Hand the provider the longest leading group that fits its page budget.
    var length = requests.len;
    while (total > DirectCache.max_retained_pages) {
        length -= 1;
        total -= counts[length];
    }
    const placement = placeDirectBatch(
        self,
        counts[0..length],
        total,
        requests[0..length],
        output[0..length],
    ) orelse return 0;
    const extent = switch (placement) {
        .cached => return length,
        .two_holes => |holes| {
            writeTwoHoleBatch(
                self,
                holes,
                counts[0..length],
                requests[0..length],
                output[0..length],
            );
            grouped.* = true;
            return length;
        },
        .extent => |extent| extent,
    };
    grouped.* = true;
    const bytes = owner.data.ptr + extent.first_page * page_size;
    const widths = counts[0..extent.request_count];
    owner.pool.splitDirectBatch(extent.first_page, widths);
    writeBatchSlices(
        bytes,
        widths,
        requests[0..extent.request_count],
        output[0..extent.request_count],
    );
    return extent.request_count;
}

noinline fn placeDirectBatch(
    self: *Thread,
    counts: []const u8,
    total: usize,
    requests: []const BatchRequest,
    output: [][]u8,
) ?DirectBatchPlacement {
    const owner = self.owner;
    const base = @intFromPtr(owner.data.ptr);
    page_supply.lockInventory(&self.direct.state.mutex);
    defer self.direct.state.mutex.unlock();
    if (self.direct.cache.takeLarge(
        total,
        .fromByteUnits(page_size),
    )) |bytes| return .{
        .extent = .{
            .first_page = (@intFromPtr(bytes) - base) / page_size,
            .request_count = counts.len,
        },
    };
    if (self.direct.cache.retained_pages >= total and takeCachedDirectBatch(
        self,
        counts,
        total,
        requests,
        output,
    )) return .cached;
    page_supply.lockProvider(owner);
    defer owner.pool.mutex.unlock();
    owner.pool.drainDirectReturns(base);
    if (owner.pool.acquireDirectBatchExtent(base, total)) |page| {
        return .whole(page, counts.len);
    }
    return recoverBatchPlacement(owner, base, total, counts);
}

noinline fn writeTwoHoleBatch(
    self: *Thread,
    holes: PagePool.TwoHoleBatch,
    counts: []const u8,
    requests: []const BatchRequest,
    output: [][]u8,
) void {
    @branchHint(.cold);
    const owner = self.owner;
    const cut = holes.prefix_count;
    if (cut > 1) owner.pool.splitDirectBatch(holes.prefix_page, counts[0..cut]);
    if (counts.len - cut > 1) owner.pool.splitDirectBatch(holes.suffix_page, counts[cut..]);
    writeBatchSlices(
        owner.data.ptr + @as(usize, holes.prefix_page) * page_size,
        counts[0..cut],
        requests[0..cut],
        output[0..cut],
    );
    writeBatchSlices(
        owner.data.ptr + @as(usize, holes.suffix_page) * page_size,
        counts[cut..],
        requests[cut..],
        output[cut..],
    );
}

inline fn writeBatchSlices(
    bytes: [*]u8,
    widths: []const u8,
    requests: []const BatchRequest,
    output: [][]u8,
) void {
    var offset: usize = 0;
    for (requests, output, widths) |request, *slice, count| {
        slice.* = bytes[offset..][0..request.length];
        offset += @as(usize, count) * page_size;
    }
}

// Publish output slices only after taking all the runs from the guarded cache.
noinline fn takeCachedDirectBatch(
    self: *Thread,
    counts: []const u8,
    total: usize,
    requests: []const BatchRequest,
    output: [][]u8,
) bool {
    var storage: [batch_group_limit][*]u8 = undefined;
    const addresses = storage[0..counts.len];
    if (!self.direct.cache.takeExactShortBatch(counts, total, addresses)) return false;
    for (
        addresses,
        requests,
        output,
    ) |address, request, *bytes| bytes.* = address[0..request.length];
    return true;
}

// An available caller stripe serves a homogeneous batch with no span guard. If another caller is
// using the span inventory, the adapter can activate the shared range.
fn usesSharedSlots(self: *Thread, requests: []const BatchRequest) bool {
    var pending = requests;
    while (pending.len != 0 and pending[0].length == 0) pending = pending[1..];
    if (pending.len == 0 or !isGroupRequest(pending[0].length, pending[0].alignment)) return false;
    if (SlotGroup.routeTag(
        self.slot_group.route.load(.monotonic),
    ) == 0 and @atomicLoad(std.atomic.Mutex, &self.mutex, .monotonic) == .unlocked) {
        return false;
    }
    for (pending[1..]) |request| {
        if (request.length != 0 and !isGroupRequest(
            request.length,
            request.alignment,
        )) return false;
    }
    return true;
}

// Publish grouped returns when their provenance permits batching under one guard.
pub fn freeBatch(self: *Thread, allocations: []const []u8) void {
    if (self.owner.demand != null) {
        for (allocations) |bytes| if (bytes.len != 0) {
            callbacks.releaseStorage(self.owner, bytes, self, true, false);
        };
        return;
    }
    var remaining = allocations;
    while (remaining.len != 0) {
        const count = @min(batch_group_limit, remaining.len);
        releaseGroup(self, remaining[0..count]);
        remaining = remaining[count..];
    }
}

fn releaseGroup(self: *Thread, allocations: []const []u8) void {
    const ReturnWord = struct { queue: *SpanReturns.Lane, index: usize, mask: usize };
    // A pending word keeps its slots pinned until publication. Extra words use the ordinary
    // single-slot path so this scratch space stays bounded.
    var words: [4]ReturnWord = undefined;
    var word_count: usize = 0;
    var locked = false;
    var remaining = allocations;
    while (remaining.len != 0) {
        const bytes = remaining[0];
        remaining = remaining[1..];
        if (bytes.len == 0) continue;
        const address = @intFromPtr(bytes.ptr);
        const node: *Node = @ptrCast(@alignCast(bytes.ptr));
        if (SlotGroup.enabled and bytes.len <= SlotGroup.stride and slot_groups.returnGroupSlot(
            self,
            address,
        )) continue;
        if (locked) {
            const base = self.recent_return.base.load(.monotonic);
            if (base != 0 and address -% base < span_size) {
                const span = self.recent_return.span.?;
                std.debug.assert(page_supply.locate(self.owner, bytes).small == span);
                span_storage.releaseLocal(self, span, node, .keep_locked);
                continue;
            }
        }
        const storage = page_supply.locate(self.owner, bytes);
        switch (storage) {
            .small => |span| {
                if (SlotGroup.enabled and span.class == slot_group_class and slot_groups
                    .returnGroupSlot(
                    span.owner_handle,
                    address,
                )) continue;
                const queue = span.returns.queueFor(self.index);
                if (queue.route.owner == self) {
                    if (!locked) {
                        span_storage.lock(self);
                        locked = true;
                    }
                    self.recent_return.remember(span);
                    span_storage.releaseLocal(self, span, node, .keep_locked);
                    continue;
                }
                if (locked) {
                    self.mutex.unlock();
                    locked = false;
                }
                if (queue.route.bitmap_shift == 0) {
                    queue.publishNode(node);
                    continue;
                }
                const slot = queue.route.slotOf(address);
                const index = slot / span_returns.word_bits;
                const mask = @as(usize, 1) << @intCast(slot % span_returns.word_bits);
                for (words[0..word_count]) |*word| {
                    if (word.queue != queue or word.index != index) continue;
                    std.debug.assert(word.mask & mask == 0);
                    word.mask |= mask;
                    break;
                } else {
                    if (word_count == words.len) {
                        queue.publishBits(index, mask);
                    } else {
                        words[word_count] = .{ .queue = queue, .index = index, .mask = mask };
                        word_count += 1;
                    }
                }
            },
            .small_overflow => |ready| SharedGroup.publishReady(ready),
            .direct => |run| {
                if (locked) {
                    self.mutex.unlock();
                    locked = false;
                }
                if (remaining.len != 0 and remaining[0].len > small_limit and !self.direct.state
                    .grouped_return_contended.load(
                    .monotonic,
                )) {
                    remaining = releaseDirectGroup(self, run, remaining);
                } else direct_storage.releaseDirect(self.owner, run, self);
            },
        }
    }
    if (locked) self.mutex.unlock();
    for (words[0..word_count]) |word|
        word.queue.publishBits(word.index, word.mask);
}

// Link exclusively owned runs of the same size before taking the cache guard. A retained prefix
// enters its size bin in one update, in ordinary return order.
noinline fn releaseDirectGroup(
    self: *Thread,
    first: *PagePool.DirectRun,
    following: []const []u8,
) []const []u8 {
    const owner = self.owner;
    const pages = first.page_count;
    if (pages > DirectCache.max_run_pages or !direct_storage.retainsDirectRun(self, first)) {
        direct_storage.releaseDirect(owner, first, self);
        return following;
    }

    if (pages > DirectCache.max_run_pages / 2 and owner.shared_runs.hasOrderedOversizedSupply(
        owner.pool.pages.len,
    )) {
        if (releaseAdjacentDirectBatch(self, first, following)) |remaining| return remaining;
    }
    var runs: [batch_group_limit]*PagePool.DirectRun = undefined;
    runs[0] = first;
    var length: usize = 1;
    for (following) |bytes| {
        // Long live slices necessarily belong to direct runs. Shortened slices can start the next
        // group after their ordinary lookup.
        if (bytes.len <= small_limit) break;
        const next = page_supply.locate(owner, bytes).direct;
        if (next.page_count != pages or !direct_storage.retainsDirectRun(self, next)) break;
        next.next = runs[length - 1];
        runs[length] = next;
        length += 1;
    }
    if (length == 1) {
        direct_storage.releaseDirect(owner, first, self);
        return following;
    }

    const retained = block: {
        if (!self.direct.state.mutex.tryLock()) {
            self.direct.state.grouped_return_contended.store(true, .monotonic);
            break :block 0;
        }
        defer self.direct.state.mutex.unlock();
        break :block self.direct.cache.putRunList(runs[0..length], pages);
    };
    for (runs[retained..length]) |run|
        direct_storage.releaseDirect(owner, run, self);
    return following[length - 1 ..];
}

// The batch owns these live runs. Join only adjacent entries in return order so an independently
// live neighbor can never enter the returned extent.
noinline fn releaseAdjacentDirectBatch(
    self: *Thread,
    first: *PagePool.DirectRun,
    following: []const []u8,
) ?[]const []u8 {
    const owner = self.owner;
    var total = first.page_count;
    var joined: usize = 0;
    for (following) |bytes| {
        if (bytes.len <= small_limit or @intFromPtr(
            bytes.ptr,
        ) != first.address + total * page_size) break;
        const run = page_supply.locate(owner, bytes).direct;
        const count = run.page_count;
        if (count <= DirectCache.max_run_pages / 2 or count > DirectCache.max_run_pages or count >
            DirectCache.max_retained_pages - total) break;
        total += count;
        joined += 1;
    }
    if (joined == 0) return null;
    const start = (first.address - @intFromPtr(owner.data.ptr)) / page_size;
    owner.pool.joinDirectBatch(start, total);
    direct_storage.releaseLarge(owner, self, first, total);
    return following[joined..];
}

const batch_group_limit: usize = 32;

const DirectBatchPlacement = union(enum) {
    cached,
    extent: PagePool.BatchReservation,
    two_holes: PagePool.TwoHoleBatch,

    fn whole(first: usize, count: usize) DirectBatchPlacement {
        return .{ .extent = .{ .first_page = first, .request_count = count } };
    }
};

// The initial contiguous search missed. Keep the provider guard through any recovery and claim.
noinline fn recoverBatchPlacement(
    self: *SizeClassAllocator,
    base: usize,
    total: usize,
    counts: []const u8,
) ?DirectBatchPlacement {
    @branchHint(.cold);
    if (page_supply.drainRetiredSpans(self)) {
        if (self.pool.acquireDirectBatchExtent(base, total)) |first| {
            return .whole(first, counts.len);
        }
    }
    const oversized = self.shared_runs.hasOversizedRun();
    var keep_oversized = oversized and self.pool.fitsSeparateShortHoles(counts);
    if (!keep_oversized) {
        if (oversized) {
            if (self.pool.acquireTwoHoleBatch(base, total, counts)) |holes| {
                return .{ .two_holes = holes };
            }
        }
        const shared = self.shared_runs.drainBeforeOversized(&self.pool, base);
        const returned = self.pool.returned_direct.head.load(.acquire) != null;
        if (returned) self.pool.drainDirectReturns(base);
        if (shared or returned) {
            if (self.pool.acquireDirectBatchExtent(base, total)) |first| {
                return .whole(first, counts.len);
            }
            if (oversized) {
                keep_oversized = self.pool.fitsSeparateShortHoles(counts);
                if (!keep_oversized) {
                    if (self.pool.acquireTwoHoleBatch(base, total, counts)) |holes| {
                        return .{ .two_holes = holes };
                    }
                }
            }
        }
        // Ordinary inventory may have supplied the batch. Spill the oversized run only after
        // checking those new holes, including requests that can finish through scalar placement.
        if (oversized and !keep_oversized and self.shared_runs.drainOversized(&self.pool, base)) {
            if (self.pool.acquireDirectBatchExtent(base, total)) |first| {
                return .whole(first, counts.len);
            }
        }
    }
    const prefix = self.pool.acquireDirectBatchPrefix(base, counts) orelse return null;
    return .{ .extent = prefix };
}

test "a contiguous short batch affects the next scalar trailing extent" {
    const workers = 4;
    const requests = [_]Thread.BatchRequest{
        .{ .length = 9 * page_size },
        .{ .length = 11 * page_size },
    };
    for ([_]bool{ false, true }) |grouped| {
        const heap = try TestHeap.create(workers * 2048, workers);
        defer heap.destroy();
        const owner = heap.owner;
        const handle = owner.thread(0);
        {
            var output: [requests.len][]u8 = undefined;
            if (grouped) {
                try handle.allocBatch(&requests, &output);
            } else {
                const adapter = handle.allocator();
                output[0] = try adapter.alloc(u8, requests[0].length);
                errdefer owner.free(output[0]);
                output[1] = try adapter.alloc(u8, requests[1].length);
            }
            defer handle.freeBatch(&output);

            const peer = owner.thread(1).allocator();
            const probe = try peer.alloc(u8, 16 * page_size);
            defer owner.free(probe);
            try std.testing.expectEqual(36 * page_size, owner.snapshot().direct_charged_bytes);
            try std.testing.expectEqual(grouped, owner.pool.large_direct_seen);
            try std.testing.expectEqual(!grouped, owner.pool.directTailOpen());
        }
        try expectRecovered(owner);
        try std.testing.expect(!owner.pool.large_direct_seen);
        try std.testing.expect(!owner.pool.directTailOpen());
    }
}

test "long direct batches group before each contiguous page budget boundary" {
    const cases = [_]struct {
        width: usize,
        count: usize,
    }{ .{ .width = 9, .count = 32 }, .{ .width = 16, .count = 33 } };
    for (cases) |case| {
        const width = case.width;
        const heap = try TestHeap.create(4 * 2048, 4);
        defer heap.destroy();
        const owner = heap.owner;
        const handle = owner.thread(0);
        const alignment: std.mem.Alignment = .fromByteUnits(page_size);
        const request: Thread.BatchRequest = .{
            .length = width * page_size - 1,
            .alignment = alignment,
        };
        const storage: [33]Thread.BatchRequest = @splat(request);
        const requests = storage[0..case.count];
        var slices: [storage.len][]u8 = undefined;
        const output = slices[0..case.count];
        try std.testing.expect(!owner.pool.large_direct_seen);
        {
            try handle.allocBatch(requests, output);
            defer handle.freeBatch(output);
            try std.testing.expect(owner.pool.large_direct_seen);
            const capacity = owner.snapshot();
            try std.testing.expectEqual(requests.len, capacity.direct_allocations);
            try std.testing.expectEqual(
                width * page_size * requests.len,
                capacity.direct_charged_bytes,
            );
            for (output, 0..) |bytes, index| {
                try std.testing.expectEqual(request.length, bytes.len);
                try std.testing.expect(alignment.check(@intFromPtr(bytes.ptr)));
                @memset(bytes, @intCast(index + 1));
            }
            for (output, 0..) |bytes, index|
                try std.testing.expect(std.mem.allEqual(u8, bytes, @intCast(index + 1)));
        }
        try expectRecovered(owner);
        try std.testing.expect(!owner.pool.large_direct_seen);
    }
}

test "long direct batches admit separate short holes around live fences" {
    const heap = try TestHeap.create(4 * 2048, 4);
    defer heap.destroy();
    const owner = heap.owner;
    const allocator_value = owner.thread(0).allocator();
    const handle = owner.thread(1);
    const width = 9 * page_size;
    const fence_width = 17 * page_size;
    const request: Thread.BatchRequest = .{ .length = width };
    const requests: [32]Thread.BatchRequest = @splat(request);
    {
        var regions: [requests.len]?[]u8 = @splat(null);
        var fences: [requests.len]?[]u8 = @splat(null);
        defer for (regions) |region| if (region) |bytes| owner.free(bytes);
        defer for (fences) |fence| if (fence) |bytes| owner.free(bytes);
        for (&regions, &fences, 0..) |*region, *fence, index| {
            region.* = try allocator_value.alloc(u8, width);
            fence.* = try allocator_value.alloc(u8, fence_width);
            @memset(fence.*.?, @intCast(index + 1));
        }
        const tail = try allocator_value.alloc(
            u8,
            owner.data.len - requests.len * (width + fence_width),
        );
        defer owner.free(tail);
        var addresses: [requests.len][*]u8 = undefined;
        for (&regions, &addresses) |*region, *address| {
            address.* = region.*.?.ptr;
            owner.free(region.*.?);
            region.* = null;
        }
        try std.testing.expectEqual(width, owner.snapshot().largest_free_run);

        var output: [requests.len][]u8 = undefined;
        try handle.allocBatch(&requests, &output);
        defer handle.freeBatch(&output);
        var seen: [requests.len]bool = @splat(false);
        for (output) |bytes| {
            try std.testing.expectEqual(width, bytes.len);
            const index = std.mem.findScalar(
                [*]u8,
                &addresses,
                bytes.ptr,
            ) orelse return error.UnexpectedAddress;
            try std.testing.expect(!seen[index]);
            seen[index] = true;
            @memset(bytes, 0xa3);
        }
        try std.testing.expectEqual(0, owner.snapshot().free_bytes);
        for (fences, 0..) |fence, index|
            try std.testing.expect(std.mem.allEqual(u8, fence.?, @intCast(index + 1)));
    }
    try expectRecovered(owner);
}

test "direct batches replay a fully warm sequence without taking common supply" {
    const heap = try TestHeap.create(4 * 2048, 4);
    defer heap.destroy();
    const owner = heap.owner;
    const handle = owner.thread(0);
    const adapter = handle.allocator();
    const pages = [_]usize{ 9, 13, 9, 16 };
    const alignment: std.mem.Alignment = .fromByteUnits(page_size);
    var requests: [pages.len]Thread.BatchRequest = undefined;
    for (pages, &requests) |count, *request| {
        request.* = .{ .length = count * page_size - 1, .alignment = alignment };
    }
    {
        var regions: [requests.len]?[]u8 = @splat(null);
        var fences: [requests.len]?[]u8 = @splat(null);
        defer for (regions) |region| if (region) |bytes| owner.free(bytes);
        defer for (fences) |fence| if (fence) |bytes| owner.free(bytes);
        for (requests, &regions, &fences, 0..) |request, *region, *fence, index| {
            const ptr = adapter.rawAlloc(
                request.length,
                alignment,
                @returnAddress(),
            ) orelse return error.OutOfMemory;
            region.* = ptr[0..request.length];
            fence.* = try adapter.alloc(u8, 17 * page_size);
            @memset(fence.*.?, @intCast(index + 1));
        }
        var addresses: [requests.len][*]u8 = undefined;
        for (&regions, &addresses) |*region, *address| {
            address.* = region.*.?.ptr;
            adapter.rawFree(region.*.?, alignment, @returnAddress());
            region.* = null;
        }
        const before = owner.snapshot();
        try std.testing.expectEqual(47 * page_size, before.cached_direct_bytes);
        var output: [requests.len][]u8 = undefined;
        try handle.allocBatch(&requests, &output);
        defer handle.freeBatch(&output);
        const after = owner.snapshot();
        try std.testing.expectEqual(before.free_bytes, after.free_bytes);
        try std.testing.expectEqual(0, after.cached_direct_bytes);
        const order = [_]usize{ 2, 1, 0, 3 };
        for (output, requests, order) |bytes, request, prior| {
            try std.testing.expectEqual(addresses[prior], bytes.ptr);
            try std.testing.expectEqual(request.length, bytes.len);
            try std.testing.expect(alignment.check(@intFromPtr(bytes.ptr)));
            @memset(bytes, 0xb4);
        }
        for (fences, 0..) |fence, index|
            try std.testing.expect(std.mem.allEqual(u8, fence.?, @intCast(index + 1)));
    }
    try expectRecovered(owner);
}

test "incomplete warm batches preserve local runs before trying common supply" {
    const heap = try TestHeap.create(4 * 2048, 4);
    defer heap.destroy();
    const owner = heap.owner;
    const handle = owner.thread(0);
    const adapter = handle.allocator();
    const nine = try adapter.alloc(u8, 9 * page_size);
    var nine_live = true;
    defer if (nine_live) owner.free(nine);
    const sixteen = try adapter.alloc(u8, 16 * page_size);
    var sixteen_live = true;
    defer if (sixteen_live) owner.free(sixteen);
    adapter.free(nine);
    nine_live = false;
    adapter.free(sixteen);
    sixteen_live = false;
    const before = owner.snapshot();
    try std.testing.expectEqual(25 * page_size, before.cached_direct_bytes);

    const requests = [_]Thread.BatchRequest{
        .{ .length = 9 * page_size },
        .{ .length = 13 * page_size },
    };
    {
        var marker = [2]u8{ 1, 2 };
        var output = [requests.len][]u8{ marker[0..1], marker[1..2] };
        {
            page_supply.lockInventory(&handle.direct.state.mutex);
            defer handle.direct.state.mutex.unlock();
            try std.testing.expect(!takeCachedDirectBatch(
                handle,
                &.{ 9, 13 },
                22,
                &requests,
                &output,
            ));
        }
        try std.testing.expectEqual(marker[0..1].ptr, output[0].ptr);
        try std.testing.expectEqual(marker[1..2].ptr, output[1].ptr);
        try std.testing.expectEqual(1, output[0].len);
        try std.testing.expectEqual(1, output[1].len);

        try handle.allocBatch(&requests, &output);
        defer handle.freeBatch(&output);
        const after = owner.snapshot();
        try std.testing.expectEqual(before.cached_direct_bytes, after.cached_direct_bytes);
        try std.testing.expectEqual(before.free_bytes - 22 * page_size, after.free_bytes);
        const reused = try adapter.alloc(u8, 9 * page_size);
        defer owner.free(reused);
        try std.testing.expectEqual(nine.ptr, reused.ptr);
    }
    try expectRecovered(owner);
}

test "adjacent direct batch members keep independent capacity and return together" {
    const heap = try TestHeap.create(4 * 2048, 4);
    defer heap.destroy();
    const owner = heap.owner;
    const handle = owner.thread(0);
    const peer = owner.thread(1);
    const widths = [_]usize{ 9, 12, 16 };
    const alignment: std.mem.Alignment = .fromByteUnits(page_size);
    var slices: [widths.len][]u8 = undefined;
    var requests: [widths.len]Thread.BatchRequest = undefined;
    for (
        &requests,
        widths,
    ) |*request, width| request.* = .{ .length = width * page_size - 1, .alignment = alignment };
    try handle.allocBatch(&requests, &slices);
    var released: usize = 0;
    defer for (slices[released..]) |bytes| owner.free(bytes);

    var offset: usize = 0;
    for (slices, widths, 0..) |bytes, width, index| {
        try std.testing.expectEqual(slices[0].ptr + offset, bytes.ptr);
        try std.testing.expectEqual(width * page_size, page_supply.locate(owner, bytes).capacity());
        try std.testing.expect(alignment.check(@intFromPtr(bytes.ptr)));
        @memset(bytes, @intCast(index + 1));
        offset += width * page_size;
    }
    const first = (@intFromPtr(slices[0].ptr) - @intFromPtr(owner.data.ptr)) / page_size;
    peer.freeBatch(slices[0..2]);
    released = 2;
    try std.testing.expectEqual(
        widths[0] + widths[1],
        owner.pool.pages[first].free_head.page_count,
    );
    try std.testing.expect(owner.pool.pages[first + widths[0]] == .interior);
    try std.testing.expect(std.mem.allEqual(u8, slices[2], 3));
    try std.testing.expectEqual(@as(usize, 1), owner.snapshot().direct_allocations);
    owner.free(slices[2]);
    released = 3;
    try expectRecovered(owner);
}

test "direct batches fall back to separate holes when the combined extent cannot fit" {
    const heap = try TestHeap.create(4 * 2048, 4);
    defer heap.destroy();
    const owner = heap.owner;
    const handle = owner.thread(0);
    const client = handle.allocator();
    const left_len = 9 * page_size;
    const between_len = 17 * page_size;
    const right_len = 12 * page_size;
    {
        const left = try client.alloc(u8, left_len);
        var left_live = true;
        defer if (left_live) owner.free(left);
        const between = try client.alloc(u8, between_len);
        defer owner.free(between);
        const right = try client.alloc(u8, right_len);
        var right_live = true;
        defer if (right_live) owner.free(right);
        const tail = try client.alloc(u8, owner.data.len - left_len - between_len - right_len);
        defer owner.free(tail);

        @memset(between, 0xa5);
        owner.free(left);
        left_live = false;
        owner.free(right);
        right_live = false;
        try std.testing.expectEqual(right_len, owner.snapshot().largest_free_run);

        var slices: [2][]u8 = undefined;
        try handle.allocBatch(&.{ .{ .length = left_len }, .{ .length = right_len } }, &slices);
        defer handle.freeBatch(&slices);
        try std.testing.expectEqual(left.ptr, slices[0].ptr);
        try std.testing.expectEqual(right.ptr, slices[1].ptr);
        try std.testing.expect(std.mem.allEqual(u8, between, 0xa5));
    }
    try expectRecovered(owner);
}

test "a direct batch can split a fitting prefix and satisfy the remaining requests" {
    const heap = try TestHeap.create(4 * 2048, 4);
    defer heap.destroy();
    const owner = heap.owner;
    const handle = owner.thread(0);
    const client = handle.allocator();
    const widths = [_]usize{ 9, 17, 21, 17, 13 };
    {
        var live: [widths.len]?[]u8 = @splat(null);
        defer for (live) |region| if (region) |bytes| owner.free(bytes);

        var claimed: usize = 0;
        for (&live, widths) |*region, width| {
            region.* = try client.alloc(u8, width * page_size);
            claimed += width * page_size;
        }
        const tail = try client.alloc(u8, owner.data.len - claimed);
        defer owner.free(tail);

        const prefix_address = live[2].?.ptr;
        const final_address = live[4].?.ptr;
        for ([_]usize{ 0, 2, 4 }) |index| {
            owner.free(live[index].?);
            live[index] = null;
        }
        try std.testing.expectEqual(21 * page_size, owner.snapshot().largest_free_run);

        var slices: [3][]u8 = undefined;
        try handle.allocBatch(
            &.{
                .{ .length = 9 * page_size },
                .{ .length = 12 * page_size },
                .{ .length = 13 * page_size },
            },
            &slices,
        );
        defer handle.freeBatch(&slices);
        try std.testing.expectEqual(prefix_address, slices[0].ptr);
        try std.testing.expectEqual(prefix_address + 9 * page_size, slices[1].ptr);
        try std.testing.expectEqual(final_address, slices[2].ptr);
    }
    try expectRecovered(owner);
}

test "a direct batch retries ordinary placement when its contiguous prefix exhausts a hole" {
    const heap = try TestHeap.create(4 * 2048, 4);
    defer heap.destroy();
    const owner = heap.owner;
    const source = owner.thread(0).allocator();
    const requester = owner.thread(1);
    const widths = [_]usize{ 9, 17, 14, 17, 34 };
    {
        var live: [widths.len]?[]u8 = @splat(null);
        defer for (live) |region| if (region) |bytes| owner.free(bytes);
        var addresses: [widths.len][*]u8 = undefined;
        var occupied: usize = 0;
        for (&live, &addresses, widths) |*region, *address, width| {
            region.* = try source.alloc(u8, width * page_size);
            address.* = region.*.?.ptr;
            occupied += width * page_size;
        }
        const tail = try source.alloc(u8, owner.data.len - occupied);
        defer owner.free(tail);

        @memset(live[1].?, 0xa5);
        @memset(live[3].?, 0x6b);
        for ([_]usize{ 0, 2, 4 }) |index| {
            owner.free(live[index].?);
            live[index] = null;
        }
        try std.testing.expectEqual(34 * page_size, owner.snapshot().largest_free_run);

        var slices: [4][]u8 = undefined;
        try requester.allocBatch(
            &.{
                .{ .length = 9 * page_size },
                .{ .length = 14 * page_size },
                .{ .length = 16 * page_size },
                .{ .length = 16 * page_size },
            },
            &slices,
        );
        defer requester.freeBatch(&slices);
        try std.testing.expectEqual(addresses[0], slices[0].ptr);
        try std.testing.expectEqual(addresses[2], slices[1].ptr);
        try std.testing.expectEqual(addresses[4], slices[2].ptr);
        try std.testing.expectEqual(addresses[4] + slices[2].len, slices[3].ptr);
        try std.testing.expect(std.mem.allEqual(u8, live[1].?, 0xa5));
        try std.testing.expect(std.mem.allEqual(u8, live[3].?, 0x6b));
    }
    try expectRecovered(owner);
}

test "a short batch recovers ordinary shared supply before releasing the oversized run" {
    const heap = try TestHeap.create(8192, 4);
    defer heap.destroy();
    const owner = heap.owner;
    const source = owner.thread(0).allocator();
    const requester = owner.thread(1);
    const large_bytes = 4 * 1024 * 1024;
    const short_bytes = 12 * page_size;

    {
        const oversized = try source.alloc(u8, large_bytes);
        const oversized_address = @intFromPtr(oversized.ptr);
        source.free(oversized);
        const fence = try source.alloc(u8, 17 * page_size);
        defer owner.free(fence);
        var live: [23]?[]u8 = @splat(null);
        defer for (live) |entry| if (entry) |memory| owner.free(memory);
        for (&live) |*entry| entry.* = try source.alloc(u8, short_bytes);
        const held = try source.alloc(
            u8,
            owner.data.len - large_bytes - fence.len - live.len * short_bytes,
        );
        defer owner.free(held);
        const shared_start = live[21].?.ptr;
        try std.testing.expectEqual(shared_start + short_bytes, live[22].?.ptr);
        for (&live) |*entry| {
            source.free(entry.*.?);
            entry.* = null;
        }
        const before = owner.snapshot();
        try std.testing.expectEqual(0, before.free_bytes);
        try std.testing.expectEqual(
            large_bytes + live.len * short_bytes,
            before.cached_direct_bytes,
        );

        const request: BatchRequest = .{ .length = short_bytes };
        var output: [2][]u8 = undefined;
        try requester.allocBatch(&.{ request, request }, &output);
        defer requester.freeBatch(&output);
        try std.testing.expectEqual(shared_start, output[0].ptr);
        try std.testing.expectEqual(shared_start + short_bytes, output[1].ptr);

        const after = owner.snapshot();
        try std.testing.expectEqual(0, after.free_bytes);
        try std.testing.expectEqual(large_bytes + 21 * short_bytes, after.cached_direct_bytes);
        const reused = try requester.allocator().alloc(u8, large_bytes);
        defer owner.free(reused);
        try std.testing.expectEqual(oversized_address, @intFromPtr(reused.ptr));
    }
    try expectRecovered(owner);
}

test "short batches use separate ordinary holes before opening the oversized run" {
    const heap = try TestHeap.create(4 * 2048, 4);
    defer heap.destroy();
    const owner = heap.owner;
    const source = owner.thread(0).allocator();
    const requester = owner.thread(2);
    const large_size = 4 * 1024 * 1024;
    const hole_size = 16 * page_size;
    const fence_size = 17 * page_size;
    {
        source.free(try source.alloc(u8, large_size));
        var left: ?[]u8 = try source.alloc(u8, hole_size);
        defer if (left) |bytes| owner.free(bytes);
        const fence = try source.alloc(u8, fence_size);
        defer owner.free(fence);
        var right: ?[]u8 = try source.alloc(u8, hole_size);
        defer if (right) |bytes| owner.free(bytes);
        const held = try source.alloc(u8, owner.data.len - large_size - 2 * hole_size - fence_size);
        defer owner.free(held);

        const left_address = left.?.ptr;
        const right_address = right.?.ptr;
        owner.free(left.?);
        left = null;
        owner.free(right.?);
        right = null;
        try std.testing.expectEqual(hole_size, owner.snapshot().largest_free_run);
        try std.testing.expectEqual(large_size, owner.snapshot().cached_direct_bytes);

        const request: Thread.BatchRequest = .{ .length = 12 * page_size };
        var slices: [2][]u8 = undefined;
        try requester.allocBatch(&.{ request, request }, &slices);
        defer requester.freeBatch(&slices);
        try std.testing.expectEqual(left_address, slices[0].ptr);
        try std.testing.expectEqual(right_address, slices[1].ptr);
        try std.testing.expectEqual(large_size, owner.snapshot().cached_direct_bytes);
    }
    try expectRecovered(owner);
}

test "seventeen-page holes can protect an idle oversized run during a batch" {
    const heap = try TestHeap.create(4 * 2048, 4);
    defer heap.destroy();
    const owner = heap.owner;
    const source = owner.thread(0).allocator();
    const requester = owner.thread(2);
    const large_size = 4 * 1024 * 1024;
    const left_size = 12 * page_size;
    const right_size = 17 * page_size;
    const fence_size = 17 * page_size;
    {
        source.free(try source.alloc(u8, large_size));
        var left: ?[]u8 = try source.alloc(u8, left_size);
        defer if (left) |bytes| owner.free(bytes);
        const fence = try source.alloc(u8, fence_size);
        defer owner.free(fence);
        var right: ?[]u8 = try source.alloc(u8, right_size);
        defer if (right) |bytes| owner.free(bytes);
        const used = large_size + left_size + fence_size + right_size;
        const held = try source.alloc(u8, owner.data.len - used);
        defer owner.free(held);
        const left_address = left.?.ptr;
        const right_address = @intFromPtr(right.?.ptr);
        owner.free(left.?);
        owner.free(right.?);
        left = null;
        right = null;
        const before = owner.snapshot();
        try std.testing.expectEqual(left_size + right_size, before.free_bytes);
        try std.testing.expectEqual(right_size, before.largest_free_run);
        try std.testing.expectEqual(large_size, before.cached_direct_bytes);

        const requests = [_]Thread.BatchRequest{
            .{ .length = left_size },
            .{ .length = 16 * page_size },
        };
        var output: [requests.len][]u8 = undefined;
        try requester.allocBatch(&requests, &output);
        defer requester.freeBatch(&output);
        try std.testing.expectEqual(left_address, output[0].ptr);
        const second = @intFromPtr(output[1].ptr);
        try std.testing.expect(second >= right_address);
        try std.testing.expect(second + output[1].len <= right_address + right_size);
        try std.testing.expectEqual(large_size, owner.snapshot().cached_direct_bytes);
    }
    try expectRecovered(owner);
}

test "a wider-hole batch keeps the oversized run only when both groups fit" {
    for ([_][2]usize{ .{ 29, 18 }, .{ 22, 22 } }) |widths| {
        const heap = try TestHeap.create(4 * 2048, 4);
        defer heap.destroy();
        const owner = heap.owner;
        const source = owner.thread(0).allocator();
        const requester = owner.thread(2);
        const large_size = 4 * 1024 * 1024;
        const fence_size = 17 * page_size;
        const left_size = widths[0] * page_size;
        const right_size = widths[1] * page_size;
        {
            const oversized = try source.alloc(u8, large_size);
            source.free(oversized);
            var left: ?[]u8 = try source.alloc(u8, left_size);
            defer if (left) |bytes| owner.free(bytes);
            const fence = try source.alloc(u8, fence_size);
            defer owner.free(fence);
            var right: ?[]u8 = try source.alloc(u8, right_size);
            defer if (right) |bytes| owner.free(bytes);
            const used = large_size + left_size + right_size + fence_size;
            const held = try source.alloc(u8, owner.data.len - used);
            defer owner.free(held);
            @memset(fence, 0xa5);
            const left_ptr = left.?.ptr;
            const right_ptr = right.?.ptr;
            owner.free(left.?);
            owner.free(right.?);
            left = null;
            right = null;
            const before = owner.snapshot();
            try std.testing.expectEqual(left_size + right_size, before.free_bytes);
            try std.testing.expectEqual(left_size, before.largest_free_run);
            try std.testing.expectEqual(large_size, before.cached_direct_bytes);

            const counts = [_]usize{ 9, 16, 16 };
            var requests: [counts.len]Thread.BatchRequest = undefined;
            for (
                &requests,
                counts,
            ) |*request, count| request.* = .{
                .length = count * page_size - 1,
                .alignment = .fromByteUnits(page_size),
            };
            var output: [counts.len][]u8 = undefined;
            try requester.allocBatch(&requests, &output);
            defer requester.freeBatch(&output);
            if (widths[0] == 29) {
                try std.testing.expectEqual(left_ptr, output[0].ptr);
                try std.testing.expectEqual(left_ptr + counts[0] * page_size, output[1].ptr);
                try std.testing.expectEqual(right_ptr, output[2].ptr);
                try std.testing.expectEqual(large_size, owner.snapshot().cached_direct_bytes);
                const reclaimed = try source.alloc(u8, large_size);
                defer source.free(reclaimed);
                try std.testing.expectEqual(oversized.ptr, reclaimed.ptr);
            } else {
                try std.testing.expectEqual(oversized.ptr, output[0].ptr);
                try std.testing.expectEqual(0, owner.snapshot().cached_direct_bytes);
            }
            for (output, requests, counts) |bytes, request, count| {
                try std.testing.expectEqual(request.length, bytes.len);
                try std.testing.expect(request.alignment.check(@intFromPtr(bytes.ptr)));
                try std.testing.expectEqual(
                    count * page_size,
                    page_supply.locate(owner, bytes).capacity(),
                );
                @memset(bytes, 0x6b);
            }
            try std.testing.expect(std.mem.allEqual(u8, fence, 0xa5));
        }
        try expectRecovered(owner);
    }
}

test "allocation batches return mixed, aligned slices through ordinary release paths" {
    const heap = try TestHeap.create(80, 2);
    defer heap.destroy();
    const local = heap.owner.thread(0);
    const remote = heap.owner.thread(1).allocator();
    var requests: [36]Thread.BatchRequest = @splat(.{ .length = 64, .alignment = .@"16" });
    requests[33] = .{ .length = 0, .alignment = .fromByteUnits(32768) };
    requests[34] = .{ .length = 513, .alignment = .fromByteUnits(128) };
    requests[35] = .{ .length = 12289, .alignment = .fromByteUnits(16384) };
    var output: [requests.len][]u8 = undefined;
    try local.allocBatch(&.{}, &.{});
    try local.allocBatch(&requests, &output);
    for (requests, output, 0..) |request, bytes, index| {
        try std.testing.expectEqual(request.length, bytes.len);
        try std.testing.expectEqual(0, @intFromPtr(bytes.ptr) % request.alignment.toByteUnits());
        @memset(bytes, @intCast(index));
    }
    for (output, 0..) |bytes, index|
        try std.testing.expect(std.mem.allEqual(u8, bytes, @intCast(index)));
    for (requests, output, 0..) |request, bytes, index| {
        if (bytes.len == 0 or index % 2 == 0) {
            heap.owner.free(bytes);
        } else remote.rawFree(bytes, request.alignment, 0);
    }
    try expectRecovered(heap.owner);
}

test "64 byte batches reuse caller stripes on a shared handle" {
    if (!SlotGroup.enabled) return error.SkipZigTest;
    const heap = try TestHeap.create(2 * pages_per_span, 2);
    defer heap.destroy();
    const handle = heap.owner.thread(0);
    const remote = heap.owner.thread(1);
    const adapter = handle.allocator();
    const Worker = struct {
        fn allocate(allocator: std.mem.Allocator, output: *?[]u8) void {
            output.* = allocator.alloc(u8, 64) catch null;
        }
    };

    {
        const first = try adapter.alloc(u8, 64);
        defer adapter.free(first);
        const second = try adapter.alloc(u8, 64);
        defer adapter.free(second);
        @memset(first, 0xa1);
        @memset(second, 0xb2);

        var seed: ?[]u8 = null;
        const worker = try std.Thread.spawn(.{}, Worker.allocate, .{ adapter, &seed });
        worker.join();
        const shared = seed orelse return error.OutOfMemory;
        defer adapter.free(shared);
        @memset(shared, 0xc3);
        const base = handle.slot_group.sharedBase();
        try std.testing.expect(base != 0);

        var requests: [48]Thread.BatchRequest = @splat(.{ .length = 64, .alignment = .@"16" });
        requests[1] = .{ .length = 40, .alignment = .@"64" };
        requests[20] = .{ .length = 0, .alignment = .fromByteUnits(4096) };
        var output: [requests.len][]u8 = undefined;
        try handle.allocBatch(&requests, &output);
        defer remote.freeBatch(&output);
        for (output, 0..) |bytes, index| {
            if (bytes.len != 0) {
                try std.testing.expect(@intFromPtr(bytes.ptr) -% base < SharedGroup.extent);
                @memset(bytes, @intCast(index + 1));
            }
        }

        handle.flush();
        try std.testing.expectEqual(base, handle.slot_group.sharedBase());
        try std.testing.expect(std.mem.allEqual(u8, first, 0xa1));
        try std.testing.expect(std.mem.allEqual(u8, second, 0xb2));
        try std.testing.expect(std.mem.allEqual(u8, shared, 0xc3));
        for (requests, output, 0..) |request, bytes, index| {
            try std.testing.expectEqual(request.length, bytes.len);
            try std.testing.expect(request.alignment.check(@intFromPtr(bytes.ptr)));
            try std.testing.expect(std.mem.allEqual(u8, bytes, @intCast(index + 1)));
        }
    }
    try expectRecovered(heap.owner);
}

test "failed allocation batches recover all backing and report transient demand" {
    for ([_]bool{ false, true }) |observed| {
        const heap = try TestHeap.create(80, 2);
        defer heap.destroy();
        var demand: Demand = .{};
        if (observed) {
            heap.owner.deinit();
            try heap.owner.init(heap.backing, 2, &demand);
        }
        var requests: [37]Thread.BatchRequest = @splat(.{ .length = 64 });
        requests[33] = .{ .length = 0, .alignment = .@"16" };
        requests[34] = .{ .length = 12289, .alignment = .fromByteUnits(16384) };
        requests[35] = .{ .length = heap.owner.data.len + 1 };
        requests[36] = .{ .length = 8192 };
        var output: [requests.len][]u8 = undefined;
        const local = heap.owner.thread(0);
        try std.testing.expectError(error.OutOfMemory, local.allocBatch(&requests, &output));
        const totals = demand.read();
        try std.testing.expectEqual(0, totals.live_allocations);
        try std.testing.expectEqual(if (observed) @as(u64, 34) else 0, totals.allocations);
        try std.testing.expectEqual(totals.allocations, totals.releases);
        try std.testing.expectEqual(if (observed) @as(u64, 1) else 0, totals.failures);
        try expectRecovered(heap.owner);
        const entire_arena = try local.allocator().alloc(u8, heap.owner.data.len);
        heap.owner.free(entire_arena);
        try expectRecovered(heap.owner);
    }
}

test "free batches mix local slots, foreign words, and direct allocations" {
    const heap = try TestHeap.create(144, 2);
    defer heap.destroy();
    const sender = heap.owner.thread(0);
    const receiver = heap.owner.thread(1);
    const sizes = [_]Thread.BatchRequest{
        .{ .length = 64 },
        .{ .length = 256 },
        .{ .length = 512 },
        .{ .length = 1024 },
        .{ .length = 2048 },
        .{ .length = 4096 },
        .{ .length = 8192 },
    };
    var foreign: [sizes.len][]u8 = undefined;
    try sender.allocBatch(&sizes, &foreign);
    const local_requests: [33]Thread.BatchRequest = @splat(.{ .length = 64 });
    var allocations: [local_requests.len + sizes.len + 2][]u8 = undefined;
    try receiver.allocBatch(&local_requests, allocations[0..local_requests.len]);
    @memcpy(allocations[local_requests.len..][0..sizes.len], &foreign);
    allocations[allocations.len - 2] = &.{};
    allocations[allocations.len - 1] = try sender.allocator().alloc(u8, 12289);

    receiver.freeBatch(&allocations);
    const pending = heap.owner.snapshot();
    try std.testing.expectEqual(0, pending.live_small_allocations);
    try std.testing.expectEqual(sizes.len, pending.pending_returns);
    try std.testing.expectEqual(0, pending.direct_allocations);
    try expectRecovered(heap.owner);
}

test "direct return batches resume after cache overflow and non-direct slices" {
    const heap = try TestHeap.create(404, 2);
    defer heap.destroy();
    const sender = heap.owner.thread(0);
    const receiver = heap.owner.thread(1);
    var requests: [30]Thread.BatchRequest = @splat(.{ .length = 12 * page_size });
    requests[3] = .{ .length = 0 };
    requests[7] = .{ .length = 1024 };
    requests[13] = .{ .length = 20 * page_size };
    var slices: [requests.len][]u8 = undefined;
    try sender.allocBatch(&requests, &slices);
    try std.testing.expectEqual(28, heap.owner.snapshot().direct_allocations);

    // A shortened return still has the original page count. The next full run can share its guard,
    // even when the returned lengths differ.
    try std.testing.expect(sender.allocator().rawResize(slices[0], .@"1", 7, 0));
    slices[0] = slices[0][0..7];
    receiver.freeBatch(&slices);
    const remaining = heap.owner.snapshot();
    try std.testing.expectEqual(0, remaining.direct_allocations);
    try std.testing.expectEqual(1, remaining.pending_returns);
    try expectRecovered(heap.owner);
}

test "a foreign release batch transfers a complete bitmap word at publication" {
    const heap = try TestHeap.create(16, 2);
    defer heap.destroy();
    const sender = heap.owner.thread(0);
    const receiver = heap.owner.thread(1);
    const requests: [8]Thread.BatchRequest = @splat(.{ .length = 8192 });
    var allocations: [requests.len][]u8 = undefined;
    try sender.allocBatch(&requests, &allocations);
    var transferred = false;
    defer if (!transferred) sender.freeBatch(&allocations);
    const span = page_supply.locate(heap.owner, allocations[0]).small;
    const queue = span.returns.queueFor(receiver.index);
    var pause: TestPause = .{ .point = .after_publish, .queue = queue };
    try pause.install();
    defer TestPause.clear();
    {
        const publisher = try std.Thread.spawn(.{}, Thread.freeBatch, .{ receiver, &allocations });
        transferred = true;
        defer {
            pause.proceed.set(std.testing.io);
            publisher.join();
        }
        try pause.waitUntilReached();
        try std.testing.expectEqual(requests.len, @popCount(queue.pending[0].load(.acquire)));
        var reused: [requests.len][]u8 = undefined;
        try sender.allocBatch(&requests, &reused);
        sender.freeBatch(&reused);
    }
    try expectRecovered(heap.owner);
}
