//! Recover shared backing across handle inventories under allocation pressure.

const std = @import("std");
const PagePool = @import("../PagePool.zig");
const ReservationQueue = @import("../ReservationQueue.zig");
const SizeClassAllocator = @import("../SizeClassAllocator.zig");
const callbacks = @import("adapter.zig");
const classes = @import("classes.zig");
const direct_runs = @import("../direct_runs.zig");
const direct_storage = @import("direct.zig");
const fixtures = @import("fixtures.zig");
const page_supply = @import("arena.zig");
const span_storage = @import("spans.zig");
const storage_model = @import("storage_model.zig");

const Class = classes.Class;
const ClassInventory = span_storage.ClassInventory;
const DirectCache = direct_runs.DirectCache;
const EmptySpans = span_storage.EmptySpans;
const Span = span_storage.Span;
const TestHeap = fixtures.TestHeap;
const TestPause = fixtures.TestPause;
const Thread = SizeClassAllocator.Thread;
const allocate = callbacks.allocate;
const buffer_alignment = SizeClassAllocator.buffer_alignment;
const checkLiveModel = storage_model.checkLiveModel;
const classFor = classes.classFor;
const expectRecovered = fixtures.expectRecovered;
const page_size = SizeClassAllocator.page_size;
const pages_per_span = span_storage.pages_per_span;
const span_size = SizeClassAllocator.span_size;

pub noinline fn recoverAndAllocate(
    self: *Thread,
    class: ?Class,
    count: usize,
    alignment: std.mem.Alignment,
) ?[*]u8 {
    const passes: usize = if (class == null) 3 else 2;
    const claim_pages = if (class == null and count <= DirectCache.max_run_pages) count else 0;
    for (0..passes) |pass| {
        const sweep = recoverPeers(self, claim_pages, alignment, .all);
        TestPause.afterPeerSweep(pass);
        if (sweep.allocation) |bytes| return bytes;
        if (allocateAfterRecovery(self, class, count, alignment)) |bytes| return bytes;
        if (!sweep.skipped) break;
    }
    const owner = self.owner;
    if (count > DirectCache.max_run_pages or !owner.shared_runs.hasOrderedOversizedSupply(
        owner.pool.pages.len,
    )) return null;
    const base = @intFromPtr(owner.data.ptr);
    page_supply.lockProvider(owner);
    if (!owner.shared_runs.drainOversized(&owner.pool, base)) {
        owner.pool.mutex.unlock();
        return null;
    }
    if (class == null) {
        defer owner.pool.mutex.unlock();
        const first = owner.pool.acquire(base, count, alignment, .direct) orelse return null;
        return owner.data.ptr + first * page_size;
    }
    owner.pool.mutex.unlock();
    return allocateAfterRecovery(self, class, count, alignment);
}

// Enter with no handle guard. First try shared supply and detached spans under the provider guard.
// A linked empty span can cover a gap if its handle's guard is available and the fit still holds
// after taking the provider guard again.
pub noinline fn allocateWide(self: *Thread, count: usize, alignment: std.mem.Alignment) ?[*]u8 {
    const owner = self.owner;
    var recovery: WideRecovery = .{};
    if (reserveWidePages(self, count, alignment, &recovery, .shared_supply)) |bytes| return bytes;
    if (recovery.gaps.len != 0) {
        if (recoverWarmSpan(self, &recovery.gaps, count, alignment)) |bytes| return bytes;
    }
    // A near-fit window can use cached runs from that range. Collect them under one direct guard at
    // a time, then publish them together before retrying the provider.
    if (recovery.window) |candidate| {
        var returns: PagePool.DirectReturns = .{};
        const detached = detachWindowRuns(self, candidate.range, &returns);
        returns.publish(&owner.pool);
        if (detached != 0 and detached + 2 * pages_per_span >= candidate.missing) {
            if (reserveWideAfterReturns(self, count, alignment, &recovery)) |bytes| return bytes;
        }
    }

    // Sweep the peers once per inventory and repeat only if a guard was busy. Three passes cap the
    // retries. The work in a pass still depends on the handles, class inventories and free-extent
    // geometry. No peer guard stays held across a reservation retry.
    for (0..3) |pass| {
        const direct = recoverPeers(self, 0, alignment, .direct_runs);
        TestPause.afterPeerSweep(pass);
        const local_published = publishLocalRuns(self);
        if (direct.published or local_published or owner.pool.returned_direct.head.load(
            .acquire,
        ) != null) {
            if (reserveWideAfterReturns(self, count, alignment, &recovery)) |bytes| return bytes;
        }

        const spans = recoverPeers(self, 0, alignment, .small_spans);
        if (reserveAfterSmallRecovery(self, count, alignment)) |bytes| return bytes;
        if (!direct.skipped and !spans.skipped) break;
    }
    return null;
}

// Hold one cache guard at a time. The detached batch becomes common supply on publication.
noinline fn detachWindowRuns(
    self: *Thread,
    range: PagePool.Window,
    returns: *PagePool.DirectReturns,
) usize {
    const owner = self.owner;
    const base = @intFromPtr(owner.data.ptr);
    var pages: usize = 0;
    for (owner.threads) |*donor| {
        const inventory = &donor.direct;
        if (!inventory.state.mutex.tryLock()) continue;
        defer inventory.state.mutex.unlock();
        std.debug.assert(inventory.state.lease_pages == 0);
        const cache = &inventory.cache;
        const detached = cache.detachWindowReturns(base, range, returns);
        if (detached != 0 and cache.retained_pages == 0) {
            inventory.state.refill = .{};
            inventory.state.short_width = .exact;
        }
        pages += detached;
    }
    return pages;
}

fn publishLocalRuns(self: *Thread) bool {
    page_supply.lockInventory(&self.direct.state.mutex);
    defer self.direct.state.mutex.unlock();
    const published = self.direct.cache.retained_pages != 0;
    direct_storage.releaseCachedRuns(self, .publish);
    return published;
}

const WideRecovery = struct {
    gaps: PagePool.ReservationGaps = .{},
    window: ?PagePool.ReservationWindow = null,
};

const WideSupply = enum { shared_supply, direct_returns };

inline fn reserveWideAfterReturns(
    self: *Thread,
    count: usize,
    alignment: std.mem.Alignment,
    recovery: *WideRecovery,
) ?[*]u8 {
    if (reserveWidePages(self, count, alignment, recovery, .direct_returns)) |bytes| return bytes;
    if (recovery.gaps.len == 0) return null;
    return recoverWarmSpan(self, &recovery.gaps, count, alignment);
}

fn reserveWidePages(
    self: *Thread,
    count: usize,
    alignment: std.mem.Alignment,
    recovery: *WideRecovery,
    comptime supply: WideSupply,
) ?[*]u8 {
    const owner = self.owner;
    var node: ReservationQueue.Node = .{};
    const acquisition = page_supply.lockLargeProvider(owner, &node);
    defer if (acquisition == .queued) owner.large_reservations.leave(&node);
    defer owner.pool.mutex.unlock();
    const base = @intFromPtr(owner.data.ptr);
    const first = switch (supply) {
        .shared_supply => page_supply.acquirePages(owner, count, alignment, .direct, .ordinary),
        .direct_returns => returned: {
            owner.pool.drainDirectReturns(base);
            break :returned owner.pool.acquire(base, count, alignment, .direct);
        },
    };
    if (first) |page| return owner.data.ptr + page * page_size;
    recovery.gaps = owner.pool.reservationGaps(base, count, alignment, pages_per_span);
    if (recovery.gaps.len != 0) {
        if (recoverDetachedWarm(self, &recovery.gaps, count, alignment)) |bytes| return bytes;
    }
    if (recoverDetachedPair(self, &recovery.gaps, count, alignment)) |bytes| return bytes;
    if (comptime supply == .shared_supply) {
        const Cache = DirectCache;
        // Leave room for at least one full short run per handle in the ordinary cache budget.
        const max_missing = owner.threads.len * (Cache.max_retained_pages - Cache.max_run_pages);
        recovery.window = owner.pool.reservationWindow(base, count, alignment, max_missing);
    }
    return null;
}

// The provider guard keeps each published span's address and page count stable. Only the claim
// winner can use the other descriptor fields.
noinline fn recoverDetachedPair(
    self: *Thread,
    gaps: *PagePool.ReservationGaps,
    count: usize,
    alignment: std.mem.Alignment,
) ?[*]u8 {
    const owner = self.owner;
    const base = @intFromPtr(owner.data.ptr);
    const probes = owner.pool.reservationPairs(base, count, alignment, pages_per_span);
    if (probes.len == 0) return null;

    const Claim = struct { inventory: *ClassInventory, span: *Span, range: PagePool.Window };
    const Pair = struct { left: ?Claim = null, right: ?Claim = null };
    var candidates: [probes.probes.len]Pair = @splat(.{});
    for (owner.threads) |*donor| {
        for (&donor.classes) |*inventory| {
            const span = inventory.detachedWarm() orelse continue;
            const first = (@intFromPtr(span.base) - base) / page_size;
            const end = first + span.page_count.load(.monotonic);
            const claim: Claim = .{
                .inventory = inventory,
                .span = span,
                .range = .{ .first = first, .end = end },
            };
            for (probes.items(), candidates[0..probes.len]) |probe, *candidate| {
                if (first <= probe.left and probe.left < end) candidate.left = claim;
                if (first <= probe.right and probe.right < end) candidate.right = claim;
            }
        }
    }

    for (candidates[0..probes.len]) |candidate| {
        const left = candidate.left orelse continue;
        const right = candidate.right orelse continue;
        if (left.span == right.span) continue;
        if (!owner.pool.fitsAfterSpanPairReturn(
            base,
            left.range,
            right.range,
            count,
            alignment,
        )) continue;
        if (!left.inventory.claimDetached(left.span)) continue;
        TestPause.beforeSecondDetachedClaim();
        const both = right.inventory.claimDetached(right.span);
        const spans = [_]*Span{ left.span, right.span };
        const retired = spans[0 .. 1 + @as(usize, @intFromBool(both))];
        var compact_classes: usize = 0;
        for (
            retired,
        ) |span| compact_classes += @intFromBool(span_storage.retireDetached(
            span.owner_handle,
            span,
        ));
        page_supply.returnRetiredSpans(owner, retired, compact_classes);
        if (owner.pool.acquire(
            base,
            count,
            alignment,
            .direct,
        )) |first| return owner.data.ptr + first * page_size;
        // The second span's owner won its claim. The first span is already common supply.
        std.debug.assert(!both);
        gaps.* = owner.pool.reservationGaps(base, count, alignment, pages_per_span);
        return null;
    }
    return null;
}

// The provider guard pins the immutable geometry of a published span. Claim it before accessing any
// state the ordinary owner could change after taking the same slot.
noinline fn recoverDetachedWarm(
    self: *Thread,
    gaps: *const PagePool.ReservationGaps,
    count: usize,
    alignment: std.mem.Alignment,
) ?[*]u8 {
    const owner = self.owner;
    const base = @intFromPtr(owner.data.ptr);
    var index = self.index;
    for (0..owner.threads.len) |_| {
        const donor = &owner.threads[index];
        index = if (index + 1 == owner.threads.len) 0 else index + 1;
        for (&donor.classes) |*inventory| {
            const span = inventory.detachedWarm() orelse continue;
            const first = (@intFromPtr(span.base) - base) / page_size;
            const pages = span.page_count.load(.monotonic);
            if (!gaps.coveredBy(first, pages)) continue;
            if (!owner.pool.fitsAfterSpanReturn(base, first, pages, count, alignment)) continue;
            if (!inventory.claimDetached(span)) continue;
            const compact = span_storage.retireDetached(donor, span);
            page_supply.returnRetiredSpans(owner, &.{span}, @intFromBool(compact));
            const result = owner.pool.acquire(base, count, alignment, .direct) orelse unreachable;
            return owner.data.ptr + result * page_size;
        }
    }
    return null;
}

// Gap hints describe only free-list geometry. Find an empty span under its handle guard, then check
// the fit again under the provider guard before taking anything from that inventory.
noinline fn recoverWarmSpan(
    self: *Thread,
    gaps: *const PagePool.ReservationGaps,
    count: usize,
    alignment: std.mem.Alignment,
) ?[*]u8 {
    const owner = self.owner;
    const base = @intFromPtr(owner.data.ptr);
    var index = self.index;
    for (0..owner.threads.len) |_| {
        const donor = &owner.threads[index];
        index = if (index + 1 == owner.threads.len) 0 else index + 1;
        if (!donor.mutex.tryLock()) continue;
        defer donor.mutex.unlock();

        for (&donor.classes) |*inventory| {
            const span = inventory.linkedWarm() orelse continue;
            if (span.outstanding != 0) continue;
            const first = (@intFromPtr(span.base) - base) / page_size;
            const pages = span.page_count.load(.monotonic);
            if (!gaps.coveredBy(first, pages)) continue;

            page_supply.lockProvider(owner);
            defer owner.pool.mutex.unlock();
            if (!owner.pool.fitsAfterSpanReturn(base, first, pages, count, alignment)) continue;
            const compact = span_storage.unlinkEmptySpan(donor, span);
            page_supply.returnRetiredSpans(owner, &.{span}, @intFromBool(compact));
            const result = owner.pool.acquire(base, count, alignment, .direct) orelse unreachable;
            return owner.data.ptr + result * page_size;
        }
    }
    return null;
}

noinline fn allocateAfterRecovery(
    self: *Thread,
    class: ?Class,
    count: usize,
    alignment: std.mem.Alignment,
) ?[*]u8 {
    span_storage.lock(self);
    defer self.mutex.unlock();
    span_storage.releaseEmptySpans(self, .ordinary);
    page_supply.lockInventory(&self.direct.state.mutex);
    defer self.direct.state.mutex.unlock();
    // The requester tries again after reclaiming both of its inventories.
    direct_storage.releaseCachedRuns(self, .drain);
    if (class) |small| {
        if (span_storage.takeLocal(self, small)) |bytes| return bytes;
        if (span_storage.reserve(self, small)) |bytes| return bytes;
    }
    return direct_storage.reserveDirect(self, count, alignment);
}

noinline fn reserveAfterSmallRecovery(
    self: *Thread,
    count: usize,
    alignment: std.mem.Alignment,
) ?[*]u8 {
    span_storage.lock(self);
    defer self.mutex.unlock();
    var retired: EmptySpans = .{};
    span_storage.detachEmptySpans(self, .ordinary, &retired);

    page_supply.lockInventory(&self.direct.state.mutex);
    defer self.direct.state.mutex.unlock();
    direct_storage.releaseCachedRuns(self, .publish);

    const owner = self.owner;
    var node: ReservationQueue.Node = .{};
    const acquisition = page_supply.lockLargeProvider(owner, &node);
    defer if (acquisition == .queued) owner.large_reservations.leave(&node);

    // Join the final small-span return and reservation under the same provider guard.
    if (retired.len != 0) page_supply.returnRetiredSpans(
        owner,
        retired.items(),
        retired.compact_classes,
    );
    return direct_storage.reserveLargeAndUnlockProvider(self, count, alignment);
}

const Recovery = struct {
    skipped: bool = false,
    published: bool = false,
    allocation: ?[*]u8 = null,
};

const RecoveryInventory = enum { all, direct_runs, small_spans };

fn recoverPeers(
    self: *Thread,
    claim_pages: usize,
    alignment: std.mem.Alignment,
    comptime inventory: RecoveryInventory,
) Recovery {
    var result: Recovery = .{};
    var index = self.index;
    for (1..self.owner.threads.len) |_| {
        index = if (index + 1 == self.owner.threads.len) 0 else index + 1;
        const peer = &self.owner.threads[index];
        if (inventory != .small_spans) {
            if (peer.direct.state.mutex.tryLock()) {
                defer peer.direct.state.mutex.unlock();
                if (inventory == .direct_runs) {
                    if (peer.direct.cache.retained_pages != 0) result.published = true;
                    direct_storage.releaseCachedRuns(peer, .publish);
                } else if (claim_pages != 0 and peer.direct.cache.retained_pages != 0) {
                    const allocation = direct_storage.reclaimDirect(peer, claim_pages, alignment);
                    if (allocation) |bytes| {
                        result.allocation = bytes;
                        return result;
                    }
                } else {
                    direct_storage.releaseCachedRuns(peer, .drain);
                }
            } else result.skipped = true;
        }
        if (inventory != .direct_runs) {
            if (peer.mutex.tryLock()) {
                span_storage.releaseEmptySpans(peer, .ordinary);
                peer.mutex.unlock();
            } else result.skipped = true;
        }
    }
    return result;
}

test "short recovery uses ordinary pages before opening the oversized run" {
    const workers = 4;
    const heap = try TestHeap.create(workers * 2048, workers);
    defer heap.destroy();
    const owner = heap.owner;
    const source = owner.thread(0).allocator();
    const donor = owner.thread(1).allocator();
    const requester = owner.thread(2).allocator();
    const large_size = 4 * 1024 * 1024;
    const donor_size = 16 * page_size;
    {
        const large = try source.alloc(u8, large_size);
        const large_address = large.ptr;
        source.free(large);
        var spare: ?[]u8 = try donor.alloc(u8, donor_size);
        defer if (spare) |bytes| donor.free(bytes);
        const donor_address = spare.?.ptr;
        const held = try source.alloc(u8, owner.data.len - large_size - donor_size);
        defer source.free(held);
        donor.free(spare.?);
        spare = null;

        const short = try requester.alloc(u8, 12 * page_size);
        defer requester.free(short);
        try std.testing.expectEqual(donor_address, short.ptr);
        try std.testing.expectEqual(large_size, owner.snapshot().cached_direct_bytes);
        const remainder = try requester.alloc(u8, 4 * page_size);
        defer requester.free(remainder);
        try std.testing.expectEqual(donor_address + short.len, remainder.ptr);

        const last = try requester.alloc(u8, 12 * page_size);
        defer requester.free(last);
        try std.testing.expectEqual(large_address, last.ptr);
        try std.testing.expectEqual(0, owner.snapshot().cached_direct_bytes);
    }
    try expectRecovered(owner);
}

test "cached spans and pressure recovery serve later direct requests" {
    const heap = try TestHeap.create(32, 1);
    defer heap.destroy();
    const allocator = heap.owner.thread(0).allocator();
    {
        var objects: [65][]u8 = undefined;
        var filled: usize = 0;
        defer for (objects[0..filled]) |object| allocator.free(object);
        for (&objects) |*object| {
            object.* = try allocator.alloc(u8, 1024);
            filled += 1;
        }
    }
    const inventory = heap.owner.thread(0).classes[@backingInt(classFor(1024, .@"1").?)];
    try std.testing.expectEqual(
        2,
        span_storage.testRetainedEmptyCount(
            heap.owner.thread(0),
            @backingInt(classFor(1024, .@"1").?),
        ),
    );
    try std.testing.expectEqual(null, inventory.first.?.next.?.next);
    {
        const large = try allocator.alloc(u8, 32 * page_size);
        defer allocator.free(large);
        try std.testing.expect(page_supply.locate(heap.owner, large) == .direct);
    }
    {
        const half = try allocator.alloc(u8, 16 * page_size);
        defer allocator.free(half);
        @memset(half, 0x5a);
        const tiny = try allocator.alloc(u8, 3);
        allocator.free(tiny);
        const aligned = try allocator.alignedAlloc(u8, .fromByteUnits(32768), 31);
        defer allocator.free(aligned);
        try std.testing.expectEqual(0, @intFromPtr(aligned.ptr) % 32768);
        for (half) |byte|
            try std.testing.expectEqual(0x5a, byte);
    }
    try expectRecovered(heap.owner);
}

test "direct pressure reuses an aligned peer run and preserves its other cache" {
    const heap = try TestHeap.create(256, 2);
    defer heap.destroy();
    const owner = heap.owner;
    const donor = owner.thread(0).allocator();
    const receiver = owner.thread(1).allocator();
    const exact_size = 64 * page_size;
    const other_size = 8 * page_size;

    const alignment: std.mem.Alignment = comptime .fromByteUnits(buffer_alignment);
    donor.free(try donor.alignedAlloc(u8, alignment, exact_size));
    const exact = try donor.alignedAlloc(u8, alignment, exact_size);
    const expected = @intFromPtr(exact.ptr);
    donor.free(exact);
    donor.free(try donor.alloc(u8, other_size));

    {
        const blocker = try receiver.alloc(u8, owner.data.len - exact_size - other_size);
        defer owner.free(blocker);
        try std.testing.expectEqual(0, owner.snapshot().free_bytes);
        @memset(blocker, 0x62);

        const bytes = try receiver.alignedAlloc(u8, alignment, exact_size);
        defer owner.free(bytes);
        @memset(bytes, 0xb4);
        try std.testing.expectEqual(expected, @intFromPtr(bytes.ptr));
        try std.testing.expectEqual(other_size, owner.snapshot().cached_direct_bytes);
        try checkLiveModel(
            owner,
            &.{
                .{
                    .memory = blocker,
                    .alignment = .of(u8),
                    .pattern = 0x62,
                    .capacity = blocker.len,
                    .small = false,
                },
                .{
                    .memory = bytes,
                    .alignment = alignment,
                    .pattern = 0xb4,
                    .capacity = bytes.len,
                    .small = false,
                },
            },
        );
    }
    try expectRecovered(owner);
}

test "a busy small-span guard leaves its direct inventory available to peers" {
    const heap = try TestHeap.create(3, 2);
    defer heap.destroy();
    const donor = heap.owner.thread(0);
    const requester = heap.owner.thread(1).allocator();
    const adapter = donor.allocator();
    const length = 3 * page_size;
    const original = try adapter.alloc(u8, length);
    const address = @intFromPtr(original.ptr);
    adapter.free(original);

    span_storage.lock(donor);
    const claimed = requester.rawAlloc(length, .@"1", 0);
    donor.mutex.unlock();
    const bytes = claimed orelse return error.MissingPeerInventory;
    try std.testing.expectEqual(address, @intFromPtr(bytes));
    requester.rawFree(bytes[0..length], .@"1", 0);
    try expectRecovered(heap.owner);
}

test "a request can claim pages while the span return publisher is parked" {
    const heap = try TestHeap.create(3 * pages_per_span, 2);
    defer heap.destroy();
    const donor = heap.owner.thread(1);
    const local = donor.allocator();
    const requester = heap.owner.thread(0).allocator();
    const live, const first_address = block: {
        const first = try local.alloc(u8, 256);
        errdefer local.free(first);
        const second = try local.alloc(u8, 512);
        errdefer local.free(second);
        const live = try local.alloc(u8, 1024);
        const address = @intFromPtr(first.ptr);
        requester.free(first);
        local.free(second);
        break :block .{ live, address };
    };
    var live_slice = live;
    defer local.free(live_slice);
    @memset(live, 0x59);
    {
        var pause: TestPause = .{ .point = .after_retirement_publication };
        try pause.install();
        defer TestPause.clear();
        page_supply.lockProvider(heap.owner);
        const worker = std.Thread.spawn(.{}, Thread.flush, .{donor}) catch |err| {
            heap.owner.pool.mutex.unlock();
            return err;
        };
        defer {
            pause.proceed.set(std.testing.io);
            worker.join();
        }
        const reached = pause.waitUntilReached();
        heap.owner.pool.mutex.unlock();
        try reached;

        const claimed = try requester.alloc(u8, 2 * span_size);
        defer requester.free(claimed);
        try std.testing.expectEqual(first_address, @intFromPtr(claimed.ptr));
        @memset(claimed, 0xb1);
        try std.testing.expect(std.mem.allEqual(u8, live, 0x59));
    }
    local.free(live);
    live_slice = live[0..0];
    try expectRecovered(heap.owner);
}

test "direct pressure revisits a peer that was busy in the first recovery pass" {
    const heap = try TestHeap.create(32, 3);
    defer heap.destroy();
    const requester = heap.owner.thread(0).allocator();
    const busy = heap.owner.thread(1);
    const donor = busy.allocator();
    const collector = heap.owner.thread(2).allocator();
    const run_length = 16 * page_size;
    const run = try donor.alloc(u8, run_length);
    const expected_address = @intFromPtr(run.ptr);
    donor.free(run);
    {
        const live = try collector.alloc(u8, 64);
        defer collector.free(live);
        @memset(live, 0x6b);
        const pending = try collector.alloc(u8, 64);
        const span = page_supply.locate(heap.owner, pending).small;
        heap.owner.free(pending);

        // The requester skips the busy donor, then pauses while integrating a later peer. That peer
        // stays live, so only revisiting the donor can recover enough pages.
        var pause: TestPause = .{ .point = .after_detach, .queue = span.returns.queueFor(0) };
        try pause.install();
        defer TestPause.clear();
        const Request = struct {
            allocator: std.mem.Allocator,
            reached: *std.Io.Event,
            result: ?[*]u8 = null,

            fn allocate(self: *@This()) void {
                defer self.reached.set(std.testing.io);
                self.result = self.allocator.rawAlloc(run_length, .@"1", 0);
            }
        };
        var request: Request = .{ .allocator = requester, .reached = &pause.reached };
        page_supply.lockInventory(&busy.direct.state.mutex);
        const worker = std.Thread.spawn(.{}, Request.allocate, .{&request}) catch |err| {
            busy.direct.state.mutex.unlock();
            return err;
        };
        const reached = pause.waitUntilReached();
        busy.direct.state.mutex.unlock();
        pause.proceed.set(std.testing.io);
        worker.join();

        defer if (request.result) |bytes| requester.rawFree(bytes[0..run_length], .@"1", 0);
        try reached;
        const result = request.result orelse return error.MissingRecoveredRun;
        try std.testing.expectEqual(expected_address, @intFromPtr(result));
        for (live) |byte|
            try std.testing.expectEqual(0x6b, byte);
    }
    try expectRecovered(heap.owner);
}

test "direct pressure revisits a peer that was busy through two recovery passes" {
    const heap = try TestHeap.create(32, 2);
    defer heap.destroy();
    const requester = heap.owner.thread(0).allocator();
    const busy = heap.owner.thread(1);
    const donor = busy.allocator();
    const run_length = 16 * page_size;
    const cached = try donor.alloc(u8, run_length);
    const expected_address = @intFromPtr(cached.ptr);
    donor.free(cached);
    {
        const live = try requester.alloc(u8, run_length);
        defer requester.free(live);
        @memset(live, 0x6b);

        // The live run occupies the rest of the arena. Unlock the donor after the second sweep
        // skips it so that only the final retry can reclaim its run.
        var pause: TestPause = .{ .point = .after_peer_sweep, .pass = 1 };
        try pause.install();
        defer TestPause.clear();
        const Request = struct {
            allocator: std.mem.Allocator,
            reached: *std.Io.Event,
            result: ?[*]u8 = null,

            fn allocate(self: *@This()) void {
                defer self.reached.set(std.testing.io);
                self.result = self.allocator.rawAlloc(run_length, .@"1", 0);
            }
        };
        var request: Request = .{ .allocator = requester, .reached = &pause.reached };
        page_supply.lockInventory(&busy.direct.state.mutex);
        const worker = std.Thread.spawn(.{}, Request.allocate, .{&request}) catch |err| {
            busy.direct.state.mutex.unlock();
            return err;
        };
        const reached = pause.waitUntilReached();
        busy.direct.state.mutex.unlock();
        pause.proceed.set(std.testing.io);
        worker.join();

        defer if (request.result) |bytes| requester.rawFree(bytes[0..run_length], .@"1", 0);
        try reached;
        const result = request.result orelse return error.MissingRecoveredRun;
        try std.testing.expectEqual(expected_address, @intFromPtr(result));
        for (live) |byte|
            try std.testing.expectEqual(0x6b, byte);
    }
    try expectRecovered(heap.owner);
}

test "wide recovery publishes peer runs and revisits a busy donor" {
    const heap = try TestHeap.create(8192, 4);
    defer heap.destroy();
    const owner = heap.owner;
    const requester = owner.thread(0).allocator();
    {
        const anchor = try requester.alloc(u8, 64 * page_size);
        defer requester.free(anchor);
        @memset(anchor, 0x5c);

        const short = 15 * page_size;
        var cached: [4][17][]u8 = undefined;
        for (&cached, 0..) |*lane, index| {
            const allocator = owner.thread(index).allocator();
            for (lane) |*buffer| buffer.* = try allocator.alloc(u8, short);
        }
        for (&cached, 0..) |*lane, index| {
            const handle = owner.thread(index);
            for (lane) |buffer|
                handle.allocator().free(buffer);
            try std.testing.expectEqual(17 * 15, handle.direct.cache.retained_pages);
        }

        var pause: TestPause = .{ .point = .after_peer_sweep };
        try pause.install();
        defer TestPause.clear();
        const Request = struct {
            allocator: std.mem.Allocator,
            len: usize,
            result: ?[*]u8 = null,

            fn run(request: *@This()) void {
                request.result = request.allocator.rawAlloc(request.len, .@"1", 0);
            }
        };
        var request: Request = .{ .allocator = requester, .len = owner.data.len - anchor.len };
        const busy = owner.thread(3);
        page_supply.lockInventory(&busy.direct.state.mutex);
        const worker = std.Thread.spawn(.{}, Request.run, .{&request}) catch |err| {
            busy.direct.state.mutex.unlock();
            return err;
        };
        var joined = false;
        defer {
            if (!joined) worker.join();
            if (request.result) |bytes| requester.rawFree(bytes[0..request.len], .@"1", 0);
        }
        {
            defer {
                busy.direct.state.mutex.unlock();
                pause.proceed.set(std.testing.io);
            }
            try pause.waitUntilReached();
            var queued = owner.pool.returned_direct.head.load(.acquire);
            var count: usize = 0;
            while (queued) |run| : (queued = run.next) count += 1;
            try std.testing.expectEqual(2 * cached[0].len, count);
            try std.testing.expectEqual(17 * 15, busy.direct.cache.retained_pages);

            // Another caller can integrate the published runs while their collector is parked.
            const rival = try owner.thread(2).allocator().alloc(u8, 32 * page_size);
            defer owner.free(rival);
            try std.testing.expectEqual(null, owner.pool.returned_direct.head.load(.acquire));
        }
        worker.join();
        joined = true;
        try std.testing.expectEqual(
            @intFromPtr(anchor.ptr) + anchor.len,
            @intFromPtr(request.result orelse return error.MissingRecoveredRun),
        );
        try std.testing.expectEqual(0, busy.direct.cache.retained_pages);
        try std.testing.expect(std.mem.allEqual(u8, anchor, 0x5c));
    }
    try expectRecovered(owner);
}

test "wide recovery retains warm caches outside the requested extent" {
    const Case = enum { direct, mixed, outside_run };
    for (std.enums.values(Case)) |layout_case| {
        const span_in_corridor = layout_case != .direct;
        const heap = try TestHeap.create(8192, 4);
        defer heap.destroy();
        const owner = heap.owner;
        const requester = owner.thread(0).allocator();
        const donor = owner.thread(1);
        const client = donor.allocator();
        const wide_bytes = 4096 * page_size;
        {
            var low: ?[]u8 = try requester.alloc(u8, 2048 * page_size);
            defer if (low) |bytes| requester.free(bytes);
            const fence = try requester.alloc(u8, 32 * page_size);
            defer requester.free(fence);
            fence[0] = 0x31;
            const corridor = try requester.alloc(u8, wide_bytes);
            const start = @intFromPtr(corridor.ptr);
            var corridor_live = true;
            defer if (corridor_live) requester.free(corridor);
            const upper = try requester.alloc(
                u8,
                owner.data.len - low.?.len - fence.len - wide_bytes,
            );
            defer requester.free(upper);
            var held_short: ?[]u8 = null;
            defer if (held_short) |bytes| client.free(bytes);
            if (layout_case == .outside_run) {
                const low_len = low.?.len;
                requester.free(low.?);
                low = null;
                held_short = try client.alloc(u8, 15 * page_size);
                low = try requester.alloc(u8, low_len - held_short.?.len);
            }
            requester.free(corridor);
            corridor_live = false;
            try std.testing.expectEqual(start + wide_bytes, @intFromPtr(upper.ptr));
            upper[upper.len - 1] = 0x72;

            if (held_short == null) held_short = try client.alloc(u8, 15 * page_size);
            const short = held_short.?;
            const short_start = @intFromPtr(short.ptr);
            if (!span_in_corridor) {
                requester.free(low.?);
                low = null;
            }
            const small_length = 3584;
            const small = try client.alloc(u8, small_length);
            const small_start = @intFromPtr(small.ptr);
            client.free(small);
            client.free(short);
            held_short = null;
            if (low) |bytes| {
                requester.free(bytes);
                low = null;
            }
            try std.testing.expectEqual(
                layout_case != .outside_run,
                short_start >= start and short_start + short.len <= start + wide_bytes,
            );
            try std.testing.expectEqual(
                span_in_corridor,
                small_start >= start and small_start < start + wide_bytes,
            );
            try std.testing.expectEqual(15, donor.direct.cache.retained_pages);
            const class = classFor(small_length, .@"1").?;
            const inventory = &donor.classes[@backingInt(class)];
            const warm = inventory.warmSpan() orelse return error.MissingWarmSpan;

            const neighbor = owner.thread(2);
            const neighbor_length = 1152;
            const neighbor_client = neighbor.allocator();
            const other = try neighbor_client.alloc(u8, neighbor_length);
            const other_address = @intFromPtr(other.ptr);
            neighbor_client.free(other);
            try std.testing.expect(other_address < start);
            const neighbor_class = classFor(neighbor_length, .@"1").?;
            const neighbor_inventory = &neighbor.classes[@backingInt(neighbor_class)];
            const kept = neighbor_inventory.warmSpan() orelse return error.MissingWarmSpan;

            const recovered = try requester.alloc(u8, wide_bytes);
            defer requester.free(recovered);
            try std.testing.expectEqual(start, @intFromPtr(recovered.ptr));
            try std.testing.expectEqual(if (span_in_corridor) null else warm, inventory.warmSpan());
            try std.testing.expect(neighbor_inventory.warmSpan() == kept);
            try std.testing.expectEqual(
                @as(usize, if (layout_case == .outside_run) 15 else 0),
                donor.direct.cache.retained_pages,
            );
            try std.testing.expectEqual(0x31, fence[0]);
            try std.testing.expectEqual(0x72, upper[upper.len - 1]);
        }
        try expectRecovered(owner);
    }
}

test "short direct recovery coalesces the requester's cache before sweeping peers" {
    const heap = try TestHeap.create(21, 2);
    defer heap.destroy();
    const requester = heap.owner.thread(0).allocator();
    const donor = heap.owner.thread(1).allocator();
    const short = 3 * page_size;

    const first = try requester.alloc(u8, short);
    const second = requester.alloc(u8, short) catch |err| {
        requester.free(first);
        return err;
    };
    const address = @intFromPtr(first.ptr);
    const adjacent = @intFromPtr(second.ptr) == address + short;
    const peer_run = donor.alloc(u8, short) catch |err| {
        requester.free(first);
        requester.free(second);
        return err;
    };
    const peer_address = @intFromPtr(peer_run.ptr);
    requester.free(first);
    requester.free(second);
    donor.free(peer_run);
    try std.testing.expect(adjacent);

    {
        const live = try donor.alloc(u8, 12 * page_size);
        defer donor.free(live);
        @memset(live, 0x8e);
        try std.testing.expectEqual(0, heap.owner.snapshot().free_bytes);

        const recovered = try requester.alloc(u8, 2 * short);
        defer requester.free(recovered);
        try std.testing.expectEqual(address, @intFromPtr(recovered.ptr));
        try std.testing.expectEqual(3, heap.owner.thread(1).direct.cache.retained_pages);
        try std.testing.expect(std.mem.allEqual(u8, live, 0x8e));

        const reused = try donor.alloc(u8, short);
        defer donor.free(reused);
        try std.testing.expectEqual(peer_address, @intFromPtr(reused.ptr));
    }
    try expectRecovered(heap.owner);
}

test "short direct recovery claims coalesced peer pages before releasing the provider" {
    const heap = try TestHeap.create(18, 3);
    defer heap.destroy();
    const requester = heap.owner.thread(0).allocator();
    const donor = heap.owner.thread(1).allocator();
    const rival = heap.owner.thread(2).allocator();
    const cached_length = 3 * page_size;
    const length = 2 * cached_length;

    const first = try donor.alloc(u8, cached_length);
    const second = donor.alloc(u8, cached_length) catch |err| {
        donor.free(first);
        return err;
    };
    const address = @intFromPtr(first.ptr);
    const adjacent = @intFromPtr(second.ptr) == address + cached_length;
    donor.free(first);
    donor.free(second);
    try std.testing.expect(adjacent);

    const live = try requester.alloc(u8, 12 * page_size);
    defer requester.free(live);
    @memset(live, 0xa9);

    var pause: TestPause = .{ .point = .after_peer_sweep };
    try pause.install();
    defer TestPause.clear();
    const Request = struct {
        allocator: std.mem.Allocator,
        reached: *std.Io.Event,
        result: ?[*]u8 = null,

        fn allocate(self: *@This()) void {
            defer self.reached.set(std.testing.io);
            self.result = self.allocator.rawAlloc(length, .@"1", 0);
        }
    };
    var request: Request = .{ .allocator = requester, .reached = &pause.reached };
    const worker = try std.Thread.spawn(.{}, Request.allocate, .{&request});
    const reached = pause.waitUntilReached();
    const contested = if (reached) |_| rival.rawAlloc(length, .@"1", 0) else |_| null;
    pause.proceed.set(std.testing.io);
    worker.join();

    defer if (contested) |pointer| rival.rawFree(pointer[0..length], .@"1", 0);
    defer if (request.result) |pointer| requester.rawFree(pointer[0..length], .@"1", 0);
    try reached;
    const claimed = request.result orelse return error.MissingRecoveredRun;
    try std.testing.expectEqual(null, contested);
    try std.testing.expectEqual(address, @intFromPtr(claimed));
    try std.testing.expect(std.mem.allEqual(u8, live, 0xa9));
}

test "a small reservation preserves the descriptors recycled during its page search" {
    const heap = try TestHeap.create(2 * pages_per_span, 2);
    defer heap.destroy();
    const owner = heap.owner;
    const donor = owner.thread(0);
    const requester = owner.thread(1).allocator();
    {
        var old = try donor.allocator().alloc(u8, 1024);
        defer donor.allocator().free(old);
        const retired = page_supply.locate(owner, old).small;
        const held = try requester.alloc(u8, span_size);
        defer requester.free(held);
        try std.testing.expectEqual(0, owner.snapshot().free_bytes);
        owner.free(old);
        old = old[0..0];

        const chosen = owner.available_spans orelse return error.MissingDescriptor;
        var pause: TestPause = .{ .point = .after_retirement_publication };
        try pause.install();
        defer TestPause.clear();
        page_supply.lockProvider(owner);
        const flusher = std.Thread.spawn(.{}, Thread.flush, .{donor}) catch |err| {
            owner.pool.mutex.unlock();
            return err;
        };
        defer flusher.join();
        defer pause.proceed.set(std.testing.io);
        const reached = pause.waitUntilReached();
        owner.pool.mutex.unlock();
        try reached;

        const memory = try requester.alloc(u8, 2048);
        defer requester.free(memory);
        try std.testing.expectEqual(chosen, page_supply.locate(owner, memory).small);
        try std.testing.expectEqual(retired, owner.available_spans);
    }
    try expectRecovered(owner);
}

test "pressure recovers queued and warm spans across idle owner classes" {
    const heap = try TestHeap.create(32, 3);
    defer heap.destroy();
    const queued = try heap.owner.thread(0).allocator().alloc(u8, 64);
    heap.owner.free(queued);
    const warm = try heap.owner.thread(1).allocator().alloc(u8, 1024);
    heap.owner.thread(1).allocator().free(warm);
    const requester = heap.owner.thread(2).allocator();
    span_storage.lock(heap.owner.thread(0));
    const busy = requester.rawAlloc(32 * page_size, .@"1", 0);
    heap.owner.thread(0).mutex.unlock();
    if (busy) |pointer| requester.rawFree(pointer[0 .. 32 * page_size], .@"1", 0);
    try std.testing.expectEqual(null, busy);
    const whole = try requester.alloc(u8, 32 * page_size);
    try std.testing.expectEqual(heap.owner.data.ptr, whole.ptr);
    for (heap.owner.spans) |span|
        try std.testing.expectEqual(.available, span.state);
    requester.free(whole);
    try expectRecovered(heap.owner);
}

test "one flush retires every queued span without following recycled descriptor links" {
    const heap = try TestHeap.create(32, 2);
    defer heap.destroy();
    const allocator = heap.owner.thread(0).allocator();
    var objects: [16][]u8 = undefined;
    for (&objects) |*memory| memory.* = try allocator.alloc(u8, 8192);
    for (objects) |memory|
        heap.owner.free(memory);
    for (heap.owner.spans) |span|
        try std.testing.expectEqual(8, span.outstanding);
    heap.owner.thread(0).flush();
    try std.testing.expectEqual(0, heap.owner.pool.free_head);
    try std.testing.expectEqual(32, heap.owner.pool.pages[0].free_head.page_count);
    for (heap.owner.spans) |span|
        try std.testing.expectEqual(.available, span.state);
    for (heap.owner.thread(0).classes) |inventory| {
        try std.testing.expectEqual(null, inventory.first);
        try std.testing.expectEqual(null, inventory.active);
        try std.testing.expectEqual(null, inventory.warmSpan());
    }
    for (heap.owner.thread(0).extra_empty_counts) |count|
        try std.testing.expectEqual(0, count);
    const replacement = try heap.owner.thread(1).allocator().alloc(u8, 64);
    heap.owner.thread(1).allocator().free(replacement);
    try expectRecovered(heap.owner);
}

test "wide reservation claims an empty span while the owner guard is held" {
    const heap = try TestHeap.create(8192, 4);
    defer heap.destroy();
    const owner = heap.owner;
    const requester = owner.thread(0).allocator();
    const donor = owner.thread(1);
    const client = donor.allocator();
    const wide_bytes = 4096 * page_size;
    {
        const low = try requester.alloc(u8, 2048 * page_size);
        var low_live = true;
        defer if (low_live) requester.free(low);
        const fence = try requester.alloc(u8, 32 * page_size);
        defer requester.free(fence);
        const corridor = try requester.alloc(u8, wide_bytes);
        var corridor_live = true;
        defer if (corridor_live) requester.free(corridor);
        const start = @intFromPtr(corridor.ptr);
        const upper = try requester.alloc(u8, owner.data.len - low.len - fence.len - wide_bytes);
        defer requester.free(upper);
        requester.free(corridor);
        corridor_live = false;

        const small = try client.alloc(u8, 3584);
        const address = @intFromPtr(small.ptr);
        client.free(small);
        try std.testing.expect(start <= address and address < start + wide_bytes);
        requester.free(low);
        low_live = false;

        const neighbor = try client.alloc(u8, 1152);
        defer client.free(neighbor);
        neighbor[0] = 0x5d;
        const allocation = block: {
            try std.testing.expect(donor.mutex.tryLock());
            defer donor.mutex.unlock();
            break :block try requester.alloc(u8, wide_bytes);
        };
        defer requester.free(allocation);
        try std.testing.expectEqual(start, @intFromPtr(allocation.ptr));
        try std.testing.expectEqual(0x5d, neighbor[0]);
    }
    try expectRecovered(owner);
}

test "local reuse wins a published compact span against a stale provider hint" {
    const heap = try TestHeap.create(8192, 4);
    defer heap.destroy();
    const owner = heap.owner;
    const handle = owner.thread(1);
    const client = handle.allocator();
    {
        const starters = [_]usize{ 80, 96, 112, 128 };
        var live: [starters.len][]u8 = undefined;
        var filled: usize = 0;
        defer for (live[0..filled]) |bytes| client.free(bytes);
        for (starters, &live) |length, *slot| {
            slot.* = try client.alloc(u8, length);
            filled += 1;
        }
        const length = 1024;
        const allocation = try client.alloc(u8, length);
        const address = @intFromPtr(allocation.ptr);
        client.free(allocation);
        const index = @backingInt(classFor(length, .@"1").?);
        const inventory = &handle.classes[index];
        const reused = block: {
            page_supply.lockProvider(owner);
            defer owner.pool.mutex.unlock();
            const candidate = inventory.detachedWarm() orelse return error.MissingDetachedSpan;
            try std.testing.expect(candidate.page_count.load(.monotonic) < pages_per_span);
            const bytes = try client.alloc(u8, length);
            errdefer client.free(bytes);
            try std.testing.expect(!inventory.claimDetached(candidate));
            try std.testing.expectEqual(1, owner.compact_classes);
            break :block bytes;
        };
        defer client.free(reused);
        try std.testing.expectEqual(address, @intFromPtr(reused.ptr));
    }
    try expectRecovered(owner);
    try std.testing.expectEqual(0, owner.compact_classes);
}

test "wide reservation claims two detached spans while both owner guards are held" {
    try testDetachedSpanPair(false);
}

test "wide reservation preserves a live second span when its owner claims it first" {
    try testDetachedSpanPair(true);
}

fn testDetachedSpanPair(comptime race: bool) !void {
    const heap = try TestHeap.create(8192, 4);
    defer heap.destroy();
    const owner = heap.owner;
    const requesting_handle = owner.thread(0);
    const requester = requesting_handle.allocator();
    const left_owner = owner.thread(1);
    const right_owner = owner.thread(2);
    const left_client = left_owner.allocator();
    const right_client = right_owner.allocator();
    const wide_bytes = 4096 * page_size;
    {
        const low = try requester.alloc(u8, 2048 * page_size);
        var low_live = true;
        defer if (low_live) requester.free(low);
        const fence = try requester.alloc(u8, 32 * page_size);
        defer requester.free(fence);
        const corridor = try requester.alloc(u8, wide_bytes);
        var corridor_live = true;
        defer if (corridor_live) requester.free(corridor);
        const start = @intFromPtr(corridor.ptr);
        const upper = try requester.alloc(u8, owner.data.len - low.len - fence.len - wide_bytes);
        defer requester.free(upper);
        requester.free(corridor);
        corridor_live = false;

        const left = try left_client.alloc(u8, 3584);
        var left_live = true;
        defer if (left_live) left_client.free(left);
        const middle = try requester.alloc(u8, 128 * page_size);
        var middle_live = true;
        defer if (middle_live) requester.free(middle);
        const right = try right_client.alloc(u8, 320);
        var right_live = true;
        defer if (right_live) right_client.free(right);
        const left_span = page_supply.locate(owner, left).small;
        const right_span = page_supply.locate(owner, right).small;
        const right_address = @intFromPtr(right.ptr);
        try std.testing.expectEqual(start, @intFromPtr(left_span.base));
        try std.testing.expectEqual(
            @intFromPtr(left_span.base) + left_span.byteSize(),
            @intFromPtr(middle.ptr),
        );
        try std.testing.expectEqual(
            @intFromPtr(middle.ptr) + middle.len,
            @intFromPtr(right_span.base),
        );
        const left_cache = &left_owner.classes[@backingInt(left_span.class)];
        const right_cache = &right_owner.classes[@backingInt(right_span.class)];
        left_client.free(left);
        left_live = false;
        right_client.free(right);
        right_live = false;
        owner.free(middle);
        middle_live = false;
        owner.free(low);
        low_live = false;

        const neighbor = try left_client.alloc(u8, 1152);
        defer left_client.free(neighbor);
        neighbor[0] = 0x5d;
        if (race) {
            const Worker = struct {
                thread: *Thread,
                pointer: ?[*]u8 = null,

                fn reserve(self: *@This()) void {
                    var recovery: WideRecovery = .{};
                    self.pointer = reserveWidePages(
                        self.thread,
                        4096,
                        .@"1",
                        &recovery,
                        .shared_supply,
                    );
                }
            };
            var pause: TestPause = .{ .point = .before_second_detached_claim };
            var worker: Worker = .{ .thread = requesting_handle };
            try pause.install();
            defer TestPause.clear();
            const reserving = try std.Thread.spawn(.{}, Worker.reserve, .{&worker});
            var joined = false;
            defer {
                if (!joined) {
                    pause.proceed.set(std.testing.io);
                    reserving.join();
                }
                if (worker.pointer) |pointer| requester.free(pointer[0..wide_bytes]);
            }
            try pause.waitUntilReached();
            const reused = try right_client.alloc(u8, 320);
            reused[0] = 0x26;
            pause.proceed.set(std.testing.io);
            reserving.join();
            joined = true;
            defer right_client.free(reused);
            if (worker.pointer != null) return error.ClaimedLiveSpan;
            try std.testing.expectEqual(right_address, @intFromPtr(reused.ptr));
            try std.testing.expectEqual(0x26, reused[0]);
            try std.testing.expectEqual(@as(?*Span, null), right_cache.warmSpan());
            try std.testing.expectEqual(.available, left_span.state);
        } else {
            const reserved = block: {
                try std.testing.expect(left_owner.mutex.tryLock());
                defer left_owner.mutex.unlock();
                try std.testing.expect(right_owner.mutex.tryLock());
                defer right_owner.mutex.unlock();
                break :block try requester.alloc(u8, wide_bytes);
            };
            defer requester.free(reserved);
            try std.testing.expectEqual(start, @intFromPtr(reserved.ptr));
            try std.testing.expectEqual(@as(?*Span, null), right_cache.warmSpan());
        }
        try std.testing.expectEqual(@as(?*Span, null), left_cache.warmSpan());
        try std.testing.expectEqual(0x5d, neighbor[0]);
    }
    try expectRecovered(owner);
}

test "wide recovery preserves direct runs outside two blocking spans" {
    const heap = try TestHeap.create(8192, 4);
    defer heap.destroy();
    const owner = heap.owner;
    const requester = owner.thread(0).allocator();
    const donors = [_]*Thread{ owner.thread(1), owner.thread(2) };
    const wide_size = 4096 * page_size;
    const low_size = 2048 * page_size;
    const short_size = 15 * page_size;
    {
        const low = try requester.alloc(u8, low_size);
        const fence = try requester.alloc(u8, 32 * page_size);
        defer requester.free(fence);
        fence[0] = 0x62;
        const corridor = try requester.alloc(u8, wide_size);
        const first = @intFromPtr(corridor.ptr);
        const upper = try requester.alloc(u8, owner.data.len - low.len - fence.len - corridor.len);
        defer requester.free(upper);
        requester.free(low);

        var outside: [2][]u8 = undefined;
        var outside_addresses: [2]usize = undefined;
        for (donors, &outside, &outside_addresses) |donor, *slot, *address| {
            slot.* = try donor.allocator().alloc(u8, short_size);
            address.* = @intFromPtr(slot.ptr);
            try std.testing.expect(address.* < @intFromPtr(fence.ptr));
        }
        const low_remainder = try requester.alloc(u8, low_size - outside.len * short_size);
        requester.free(corridor);

        const left = try donors[0].allocator().alloc(u8, 3584);
        try std.testing.expectEqual(first, @intFromPtr(left.ptr));
        const gap = try requester.alloc(u8, 128 * page_size);
        const right = try donors[1].allocator().alloc(u8, 320);
        try std.testing.expect(@intFromPtr(right.ptr) >= @intFromPtr(gap.ptr) + gap.len);
        var inside: [2][]u8 = undefined;
        for (donors, &inside) |donor, *slot| {
            slot.* = try donor.allocator().alloc(u8, short_size);
            const address = @intFromPtr(slot.ptr);
            try std.testing.expect(address > first and address + slot.len <= first + wide_size);
        }
        for (donors, outside, inside) |donor, outside_run, inside_run| {
            const allocator = donor.allocator();
            allocator.free(outside_run);
            allocator.free(inside_run);
            try std.testing.expectEqual(30, donor.direct.cache.retained_pages);
        }
        donors[0].allocator().free(left);
        donors[1].allocator().free(right);
        owner.free(gap);
        owner.free(low_remainder);

        const result = try requester.alloc(u8, wide_size);
        defer requester.free(result);
        try std.testing.expectEqual(first, @intFromPtr(result.ptr));
        for (donors, outside_addresses) |donor, address| {
            try std.testing.expectEqual(15, donor.direct.cache.retained_pages);
            const allocator = donor.allocator();
            const reused = try allocator.alloc(u8, short_size);
            defer allocator.free(reused);
            try std.testing.expectEqual(address, @intFromPtr(reused.ptr));
        }
        try std.testing.expectEqual(0x62, fence[0]);
    }
    try expectRecovered(owner);
}
