//! Direct allocation, refill and release policy for the size-class allocator.

const std = @import("std");
const Demand = @import("../Demand.zig");
const PagePool = @import("../PagePool.zig");
const ReservationQueue = @import("../ReservationQueue.zig");
const SizeClassAllocator = @import("../SizeClassAllocator.zig");
const direct_runs = @import("../direct_runs.zig");
const fixtures = @import("fixtures.zig");
const page_supply = @import("arena.zig");
const span_storage = @import("spans.zig");
const storage_model = @import("storage_model.zig");

const DirectCache = direct_runs.DirectCache;
const SharedRuns = direct_runs.SharedRuns;
const TestHeap = fixtures.TestHeap;
const Thread = SizeClassAllocator.Thread;
const buffer_alignment = SizeClassAllocator.buffer_alignment;
const checkLiveModel = storage_model.checkLiveModel;
const expectRecovered = fixtures.expectRecovered;
const page_size = SizeClassAllocator.page_size;
const pages_per_span = span_storage.pages_per_span;
const small_limit = SizeClassAllocator.small_limit;
const span_size = SizeClassAllocator.span_size;

pub const DirectInventory = struct {
    // Keep the guard and policy bytes before the cache to leave room for placement history.
    state: State align(@alignOf(DirectCache)) = .{},
    cache: DirectCache = .{},
    // Initialization selects oversized hints when the heap has an oversized slot. Other heaps use
    // window starts, which are read and written only when range joins are enabled.
    large_placement: LargePlacement = .{ .window_starts = @splat(0) },

    const State = struct {
        mutex: std.atomic.Mutex = .unlocked,
        lease_pages: u8 = 0,
        // Record eligible misses that reach the provider. Three prior misses at the same width make
        // the next one refill-eligible. A changed miss width or a drained inventory resets the
        // count. Carving a short run permits a later join at the remembered start.
        refill: packed struct(u8) { pages: u5 = 0, misses: u2 = 0, carved: bool = false } = .{},
        // Use a common width once a provider miss moves from a full run to a smaller width and then
        // misses at another eligible smaller width.
        short_width: enum { exact, saw_full, varying } = .exact,
        // A busy cache sends later batch returns through scalar release until flush.
        grouped_return_contended: std.atomic.Value(bool) = .init(false),
    };

    const OversizedHint = extern struct {
        // One-based page index. Zero cannot name an address.
        start: u16 = 0,
        width: u16 = 0,
    };

    const LargePlacement = extern union { window_starts: [2]u16, oversized: [2]OversizedHint };

    // With range joins enabled, the cache and the window starts share one history order.
    pub fn recentWindowStart(self: *const DirectInventory, count: usize) ?usize {
        const index = self.cache.recentLargeSizeIndex(count) orelse return null;
        const start = self.large_placement.window_starts[index];
        return if (start == 0) null else start - 1;
    }
};

pub fn sharesDirectBudget(self: *const Thread) bool {
    const owner = self.owner;
    return self.direct.cache.separates_large_runs and owner.shared_runs.hasOrderedOversizedSupply(
        owner.pool.pages.len,
    );
}

// A direct run keeps its original extent when transferred under the donor's guard.
pub noinline fn borrowDirect(self: *Thread, count: usize, alignment: std.mem.Alignment) ?[*]u8 {
    var index = self.index;
    for (1..self.owner.threads.len) |_| {
        index = if (index + 1 == self.owner.threads.len) 0 else index + 1;
        const peer = &self.owner.threads[index];
        if (!peer.direct.state.mutex.tryLock()) continue;
        const cache = &peer.direct.cache;
        const bytes = if (count <= DirectCache.max_run_pages) cache.take(
            count,
            alignment,
        ) else cache.takeLarge(count, alignment);
        peer.direct.state.mutex.unlock();
        if (bytes) |result| return result;
    }
    return null;
}

// Enter with the direct guard held. Drain and claim under one provider guard so another requester
// cannot take the recovered pages between those operations.
pub fn reclaimDirect(self: *Thread, count: usize, alignment: std.mem.Alignment) ?[*]u8 {
    const owner = self.owner;
    const base = @intFromPtr(owner.data.ptr);
    const allocation = block: {
        page_supply.lockProvider(owner);
        defer owner.pool.mutex.unlock();
        self.direct.cache.drain(&owner.pool, base);
        const first = owner.pool.acquire(base, count, alignment, .direct) orelse break :block null;
        break :block owner.data.ptr + first * page_size;
    };
    self.direct.state.refill = .{};
    self.direct.state.short_width = .exact;
    if (self.direct.state.lease_pages != 0) largeLease(self).release();
    return allocation;
}

fn oversizedHint(self: *const Thread, count: usize, alignment: std.mem.Alignment) ?usize {
    std.debug.assert(self.owner.shared_runs.oversizedLimit() != 0);
    for (&self.direct.large_placement.oversized) |hint| {
        if (hint.start == 0 or count != hint.width) continue;
        const page = @as(usize, hint.start) - 1;
        const base = @intFromPtr(self.owner.data.ptr);
        return if (alignment.check(base + page * page_size)) page else null;
    }
    return null;
}

fn rememberOversized(self: *Thread, first: usize, count: usize) void {
    std.debug.assert(self.owner.shared_runs.oversizedLimit() != 0);
    const start = std.math.cast(u16, first + 1) orelse 0;
    const history = &self.direct.large_placement.oversized;
    // Keep the previous size when a different size takes the first entry.
    if (history[0].width != count) history[1] = history[0];
    history[0] = .{ .start = start, .width = @intCast(count) };
}

// Reuse runs under the handle's direct guard before acquiring the provider guard.
inline fn reuseDirectRuns(self: *Thread, count: usize, alignment: std.mem.Alignment) ?[*]u8 {
    const owner = self.owner;
    if (count > DirectCache.max_retained_pages) {
        if (count <= owner.shared_runs.oversizedLimit()) {
            const base = @intFromPtr(owner.data.ptr);
            const preferred = if (oversizedHint(
                self,
                count,
                alignment,
            )) |page| base + page * page_size else 0;
            if (owner.shared_runs.takeOversized(count, alignment, preferred)) |bytes| {
                rememberOversized(self, (@intFromPtr(bytes) - base) / page_size, count);
                return bytes;
            }
        }
    } else if (count > DirectCache.max_run_pages) {
        if (self.direct.cache.takeLarge(count, alignment)) |bytes| return bytes;
        const bytes = if (direct_runs.canCarvePreferredLargeRun(
            &owner.pool,
        )) owner.shared_runs.takeHomeLarge(
            self.index,
            count,
            alignment,
        ) else owner.shared_runs.takeLarge(self.index, count, alignment);
        if (bytes) |ptr| return ptr;
        if (direct_runs.canJoinPreferredLargeRuns(
            &owner.pool,
        ) and self.direct.state.refill.carved) {
            if (self.direct.recentWindowStart(count)) |start| {
                if (owner.shared_runs.takeJoinedWindow(
                    self.index,
                    &self.direct.cache,
                    &owner.pool,
                    @intFromPtr(owner.data.ptr),
                    count,
                    alignment,
                    owner.pool.preferredWindow(self.index).?,
                    start,
                )) |ptr| return ptr;
            }
        }
    }
    if (owner.threads.len > 1 and count <= DirectCache.max_run_pages) {
        const bytes = if (owner.pool.preferred_pages != 0) owner.shared_runs.takeHome(
            self.index,
            count,
            alignment,
        ) else owner.shared_runs.take(self.index, count, alignment);
        if (bytes) |ptr| return ptr;
        if (isShortPageAlignedRun(count, alignment)) {
            if (owner.pool.takeDirectTail(
                @intFromPtr(owner.data.ptr),
                count,
            )) |claimed| return claimed;
        }
        if (direct_runs.canCarvePreferredLargeRun(
            &owner.pool,
        ) and self.direct.state.refill.pages == count and self.direct.state.refill.misses >= 2 and
            alignment.toByteUnits() <= page_size)
        {
            const window = owner.pool.preferredWindow(self.index).?;
            const base = @intFromPtr(owner.data.ptr);
            const reshaped = owner.shared_runs.takeFromHomeLarge(
                self.index,
                &owner.pool,
                base,
                count,
                window,
            ) orelse self.direct.cache.takeShortFromLarge(
                &owner.pool,
                base,
                count,
                window,
                DirectCache.max_retained_pages,
            );
            if (reshaped) |ptr| {
                self.direct.state.refill.carved = true;
                return ptr;
            }
        }
    }
    return null;
}

// Enter with the handle's direct guard. The provider guard passes to a consuming reservation only
// on the adjacent refill or large-run route. Other routes release it here.
pub fn reserveDirect(self: *Thread, count: usize, alignment: std.mem.Alignment) ?[*]u8 {
    if (reuseDirectRuns(self, count, alignment)) |bytes| return bytes;
    const owner = self.owner;
    if (count > DirectCache.max_run_pages and owner.threads.len > 1) {
        if (!page_supply.tryLockProvider(owner)) return reserveQueued(self, count, alignment);
    } else {
        page_supply.lockProvider(owner);
    }
    // Make room for the new size before its eventual return can displace the large pair.
    if (count <= DirectCache.max_run_pages and self.direct.state.lease_pages != 0) {
        if (self.direct.cache.removeOtherSmall(count)) |run| {
            const first = (run.address - @intFromPtr(owner.data.ptr)) / page_size;
            owner.pool.release(first, run.page_count);
        }
    }
    if (owner.threads.len > 1 and !owner.pool.large_direct_seen and owner.pool.preferred_pages ==
        0)
    {
        const previous = self.direct.state.refill.pages;
        const refill = repeatedDirectMiss(self, count, alignment);
        if (previous > small_limit / page_size and isShortPageAlignedRun(
            count,
            alignment,
        ) and owner.pool.pages.len / owner.threads.len >= direct_tail_minimum_share) {
            const base = @intFromPtr(owner.data.ptr);
            owner.pool.drainDirectReturns(base);
            if (owner.pool.openDirectTail(base, count)) |bytes| {
                owner.pool.mutex.unlock();
                return bytes;
            }
        }
        if (reserveVariedShortRun(self, count, alignment, previous)) |first| {
            owner.pool.mutex.unlock();
            return owner.data.ptr + first * page_size;
        }
        if (self.direct.state.refill.misses >= 2 and count <= DirectCache.max_run_pages / 4 and
            alignment.toByteUnits() <= page_size)
        {
            if (reserveNearHandle(self, count, refill)) |bytes| {
                owner.pool.mutex.unlock();
                return bytes;
            }
        }
        if (refill) return refillAdjacentAndUnlockProvider(self, count, alignment);
    }
    if (count > DirectCache.max_run_pages) {
        return reserveLargeAndUnlockProvider(self, count, alignment);
    }
    defer owner.pool.mutex.unlock();
    const first = acquireShortDirectPages(self, count, alignment) orelse return null;
    return owner.data.ptr + first * page_size;
}

fn isShortPageAlignedRun(count: usize, alignment: std.mem.Alignment) bool {
    return count > small_limit / page_size and count <= DirectCache.max_run_pages and alignment
        .toByteUnits() <= page_size;
}

pub fn fitsFullShortRun(count: usize, alignment: std.mem.Alignment) bool {
    const full = DirectCache.max_run_pages;
    return count > full / 2 and count < full and alignment.toByteUnits() <= page_size;
}

// With both guards held, learn whether near-size requests can reuse interchangeable runs. Keep the
// first change exact and place it at the opposite edge of free supply.
fn reserveVariedShortRun(
    self: *Thread,
    count: usize,
    alignment: std.mem.Alignment,
    previous: usize,
) ?usize {
    const owner = self.owner;
    const full = DirectCache.max_run_pages;
    if (alignment.toByteUnits() > page_size) {
        self.direct.state.short_width = .exact;
        return null;
    }
    if (count == full) {
        if (self.direct.state.short_width == .exact and span_storage.hasCompactStartBacking(
            owner,
        )) {
            self.direct.state.short_width = .saw_full;
        }
        if (self.direct.state.short_width == .varying) {
            const base = @intFromPtr(owner.data.ptr);
            owner.pool.drainDirectReturns(base);
            return self.direct.cache.recoverFullShortRun(&owner.pool, base);
        }
        return null;
    }
    if (self.direct.state.short_width == .exact) return null;
    if (count != previous and fitsFullShortRun(count, alignment)) {
        const base = @intFromPtr(owner.data.ptr);
        owner.pool.drainDirectReturns(base);
        if (self.direct.state.short_width == .saw_full and previous == full) {
            const arena: PagePool.Window = .{ .first = 0, .end = owner.pool.pages.len };
            return owner.pool.acquireInWindow(base, count, alignment, arena, .direct);
        }
        self.direct.state.short_width = .varying;
        if (owner.pool.acquire(base, full, alignment, .direct)) |first| return first;
    }
    self.direct.state.short_width = .exact;
    return null;
}

// Enter with both guards held. Check shared supply before returning the requester's short runs.
fn acquireShortDirectPages(self: *Thread, count: usize, alignment: std.mem.Alignment) ?usize {
    const owner = self.owner;
    if (acquireDirectWindow(self, count, alignment)) |first| return first;
    const use_holes = isShortPageAlignedRun(
        count,
        alignment,
    ) and owner.shared_runs.oversizedLimit() != 0;
    const first = if (use_holes) page_supply.acquirePages(
        owner,
        count,
        alignment,
        .direct,
        .short_hole,
    ) else page_supply.acquirePages(owner, count, alignment, .direct, .ordinary);
    if (first) |page| return page;
    if (self.direct.cache.retained_pages < count or self.direct.cache.large != null or self.direct
        .state.lease_pages != 0) return null;
    const base = @intFromPtr(owner.data.ptr);
    self.direct.cache.drain(&owner.pool, base);
    self.direct.state.refill = .{};
    self.direct.state.short_width = .exact;
    return if (use_holes) owner.pool.acquireShortHole(
        base,
        count,
    ) else owner.pool.acquire(base, count, alignment, .direct);
}

// Isolated requests leave their neighbors available for other sizes. Count provider misses because
// a request satisfied from inventory needs no more runs of that size.
fn repeatedDirectMiss(self: *Thread, count: usize, alignment: std.mem.Alignment) bool {
    if (count > DirectCache.max_run_pages or alignment.compare(.gt, .fromByteUnits(page_size))) {
        self.direct.state.refill = .{};
        return false;
    }
    if (count != self.direct.state.refill.pages) {
        self.direct.state.refill = .{ .pages = @intCast(count), .misses = 1 };
        return false;
    }
    if (self.direct.state.refill.misses == 3) return true;
    self.direct.state.refill.misses += 1;
    return false;
}

// Both guards are held. Look in a preferred range while leaving every free run shared.
noinline fn reserveNearHandle(self: *Thread, count: usize, refill: bool) ?[*]u8 {
    const ordinary_refill = DirectCache.max_run_pages;
    const owner = self.owner;
    const budget = DirectCache.max_retained_pages;
    const backed_pages_per_handle = owner.pool.pages.len / owner.threads.len;
    if (backed_pages_per_handle < budget + 2 * ordinary_refill) return null;
    const start = self.index * preferred_run_window_stride;
    const base = @intFromPtr(owner.data.ptr);
    owner.pool.drainDirectReturns(base);
    const extra_pages = if (refill) @min(
        directRefillPages(backed_pages_per_handle, count),
        budget -| self.direct.cache.retained_pages,
    ) else 0;
    const group = owner.pool.acquireRefillExtent(
        base,
        count,
        1 + extra_pages / count,
        .{ .first = start, .end = start + preferred_run_window_pages },
    ) orelse return null;
    for (1..group.run_count) |index| {
        const run = &owner.pool.pages[group.first_page + index * count].direct_head;
        const retained = self.direct.cache.put(run, count, budget);
        std.debug.assert(retained);
    }
    return owner.data.ptr + group.first_page * page_size;
}

// With range joins enabled, update the starts under the same direct guard as putLarge. An existing
// size in the second slot moves first. A new size also displaces the first slot.
fn rememberWindowStart(self: *Thread, run: *const PagePool.DirectRun, count: usize) void {
    const owner = self.owner;
    const window = owner.pool.preferredWindow(self.index).?;
    const first = (run.address - @intFromPtr(owner.data.ptr)) / page_size;
    if (self.direct.cache.recentLargeSizeIndex(count) != 0) {
        self.direct.large_placement.window_starts[1] = self.direct.large_placement.window_starts[0];
    }
    const start: u16 = if (window.contains(first, count)) @intCast(first - window.first + 1) else 0;
    self.direct.large_placement.window_starts[0] = start;
}

pub fn retainsDirectRun(self: *const Thread, run: *const PagePool.DirectRun) bool {
    const owner = self.owner;
    const window = owner.pool.preferredWindow(self.index) orelse return true;
    const first = (run.address - @intFromPtr(owner.data.ptr)) / page_size;
    return window.contains(first, run.page_count);
}

// Try the handle's free space and then its idle runs before using unrestricted supply. The handle's
// direct guard and the provider guard are held.
noinline fn acquireDirectWindow(self: *Thread, count: usize, alignment: std.mem.Alignment) ?usize {
    const owner = self.owner;
    if (count > DirectCache.max_retained_pages) return null;
    const window = owner.pool.preferredWindow(self.index) orelse return null;
    const base = @intFromPtr(owner.data.ptr);
    owner.pool.drainDirectReturns(base);
    const page = owner.pool.acquireInWindow(
        base,
        count,
        alignment,
        window,
        .direct,
    ) orelse owner.shared_runs.reclaimHomeWindow(
        self.index,
        &self.direct.cache,
        &owner.pool,
        base,
        count,
        alignment,
        window,
    ) orelse return null;
    if (count <= DirectCache.max_run_pages and repeatedDirectMiss(
        self,
        count,
        alignment,
    )) refillShortWindow(self, base, page, count, window);
    return page;
}

fn refillShortWindow(
    self: *Thread,
    base: usize,
    page: usize,
    count: usize,
    window: PagePool.Window,
) void {
    const cache = &self.direct.cache;
    const budget = DirectCache.max_retained_pages;
    const batch_pages = 4 * DirectCache.max_run_pages;
    const refill_pages = @min(batch_pages, budget -| cache.retained_pages);
    if (refill_pages < count or page < window.first + count) return;
    const pool = &self.owner.pool;
    const group = pool.acquireBeforeInWindow(
        base,
        page,
        count,
        refill_pages / count,
        window,
    ) orelse return;
    for (0..group.run_count) |offset| {
        const run = &pool.pages[group.first_page + offset * count].direct_head;
        const retained = cache.put(run, count, budget);
        std.debug.assert(retained);
    }
}

noinline fn reserveQueued(self: *Thread, count: usize, alignment: std.mem.Alignment) ?[*]u8 {
    var node: ReservationQueue.Node = .{};
    const queue = &self.owner.large_reservations;
    queue.enter(&node);
    defer queue.leave(&node);
    page_supply.lockProvider(self.owner);
    return reserveLargeAndUnlockProvider(self, count, alignment);
}

// Enter with both guards. Release the provider guard on success or failure.
pub fn reserveLargeAndUnlockProvider(
    self: *Thread,
    count: usize,
    alignment: std.mem.Alignment,
) ?[*]u8 {
    const owner = self.owner;
    defer owner.pool.mutex.unlock();
    const oversized = count > DirectCache.max_retained_pages and count <= owner.shared_runs
        .oversizedLimit();
    const first = if (oversized) acquireOversizedPages(
        self,
        count,
        alignment,
    ) orelse return null else acquireDirectWindow(
        self,
        count,
        alignment,
    ) orelse page_supply.acquirePages(
        owner,
        count,
        alignment,
        .direct,
        .ordinary,
    ) orelse return null;
    if (oversized) rememberOversized(self, first, count);
    return owner.data.ptr + first * page_size;
}

fn acquireOversizedPages(self: *Thread, count: usize, alignment: std.mem.Alignment) ?usize {
    const owner = self.owner;
    const base = @intFromPtr(owner.data.ptr);
    if (oversizedHint(self, count, alignment)) |first| {
        if (owner.pool.acquireExactDirect(base, first, count)) return first;
        if (owner.shared_runs.takeOversized(count, alignment, 0)) |bytes| {
            return (@intFromPtr(bytes) - base) / page_size;
        }
    }
    return page_supply.acquirePages(owner, count, alignment, .direct, .high_end);
}

// Both guards protect the ordinary reservation and the subsequent neighboring claims. Release the
// provider guard on success or failure.
fn refillAdjacentAndUnlockProvider(
    self: *Thread,
    count: usize,
    alignment: std.mem.Alignment,
) ?[*]u8 {
    const owner = self.owner;
    defer owner.pool.mutex.unlock();
    const first = acquireShortDirectPages(self, count, alignment) orelse return null;
    const budget = DirectCache.max_retained_pages;
    const base = @intFromPtr(owner.data.ptr);
    const backed_pages_per_handle = owner.pool.pages.len / owner.threads.len;
    var remaining = @min(
        directRefillPages(backed_pages_per_handle, count),
        budget -| self.direct.cache.retained_pages,
    );
    var next = first + count;
    while (remaining >= count) : (remaining -= count) {
        const run = owner.pool.acquireFollowingDirect(base, next, count) orelse break;
        const retained = self.direct.cache.put(run, count, budget);
        std.debug.assert(retained);
        next += count;
    }
    return owner.data.ptr + first * page_size;
}

// Allow room for live runs alongside each handle's cache before enlarging a small refill.
fn directRefillPages(backed_pages_per_handle: usize, run_pages: usize) usize {
    const ordinary_refill = DirectCache.max_run_pages;
    if (run_pages > ordinary_refill / 4) return ordinary_refill;
    const budget = DirectCache.max_retained_pages;
    return std.math.clamp(
        backed_pages_per_handle -| (2 * budget),
        ordinary_refill,
        2 * ordinary_refill,
    );
}

const CachedRunRelease = enum { drain, flush, publish };

// The direct guard is held. A flush also recovers its home group and pending runs.
pub fn releaseCachedRuns(self: *Thread, comptime mode: CachedRunRelease) void {
    self.direct.state.refill = .{};
    self.direct.state.short_width = .exact;
    const owner = self.owner;
    if (mode == .publish) {
        std.debug.assert(self.direct.state.lease_pages == 0);
        self.direct.cache.publishReturns(&owner.pool);
        return;
    }

    const group: ?*SharedRuns.Group = if (mode == .flush) owner.shared_runs.groupForHandle(
        self.index,
    ) else null;
    const shared = if (group) |cache| cache.hasRuns() else false;
    const returned = mode == .flush and owner.pool.returned_direct.head.load(.acquire) != null;
    if (self.direct.cache.retained_pages != 0 or shared or returned or (mode == .flush and owner
        .pool.directTailOpen()))
    {
        page_supply.lockProvider(owner);
        defer owner.pool.mutex.unlock();
        const base = @intFromPtr(owner.data.ptr);
        if (self.direct.cache.retained_pages != 0) self.direct.cache.drain(&owner.pool, base);
        if (shared) _ = group.?.drain(&owner.pool, base);
        if (mode == .flush) owner.pool.drainDirectReturns(base);
    }
    if (self.direct.state.lease_pages != 0) largeLease(self).release();
}

fn largeLease(self: *Thread) SharedRuns.LargeLease {
    return .{
        .shared = &self.owner.shared_runs,
        .handle_index = self.index,
        .borrowed_pages = &self.direct.state.lease_pages,
    };
}

const direct_tail_minimum_share = 4 * DirectCache.max_retained_pages;

// Fit whole three- and four-page runs, with starts spaced in whole spans from the arena base.
const preferred_run_window_pages: usize = 108;

const preferred_run_window_stride = std.mem.alignForward(
    usize,
    preferred_run_window_pages,
    pages_per_span,
);

pub noinline fn releaseDirect(
    self: *SizeClassAllocator,
    run: *PagePool.DirectRun,
    caller: ?*Thread,
) void {
    const count = run.page_count;
    if (caller) |handle| {
        if (count <= DirectCache.max_run_pages and !retainsDirectRun(handle, run)) {
            if (!tryReturnShortHome(self, run, count)) deferDirectReturn(self, run, count);
            return;
        }
        if (count <= DirectCache.max_run_pages) {
            page_supply.lockInventory(&handle.direct.state.mutex);
            if (!handle.direct.cache.put(
                run,
                count,
                handle.direct.cache.localBudget(),
            )) return releaseOverflow(self, handle, run, count);
            handle.direct.state.mutex.unlock();
            return;
        } else if (count <= DirectCache.max_retained_pages) {
            return releaseLarge(self, handle, run, count);
        }
    }
    const returned = if (count > DirectCache.max_retained_pages) self.shared_runs.offerOversized(
        run,
    ) orelse return else run;
    releaseToPool(self, returned, returned.page_count);
}

// A foreign return can repopulate the address range's inventory without sharing the caller's guard.
// If that inventory is busy or full, publish the run for the next provider reservation.
noinline fn tryReturnShortHome(
    self: *SizeClassAllocator,
    run: *PagePool.DirectRun,
    count: usize,
) bool {
    const first = (run.address - @intFromPtr(self.data.ptr)) / page_size;
    const index = first / self.pool.preferred_pages;
    if (index >= self.threads.len) return false;
    const window = self.pool.preferredWindow(index).?;
    if (!window.contains(first, count)) return false;
    const home = &self.threads[index];
    if (!home.direct.state.mutex.tryLock()) return false;
    defer home.direct.state.mutex.unlock();
    const cache = &home.direct.cache;
    return cache.put(run, count, cache.localBudget());
}

pub noinline fn releaseLarge(
    self: *SizeClassAllocator,
    handle: *Thread,
    run: *PagePool.DirectRun,
    count: usize,
) void {
    page_supply.lockInventory(&handle.direct.state.mutex);

    if (direct_runs.canJoinPreferredLargeRuns(&self.pool)) rememberWindowStart(handle, run, count);
    switch (handle.direct.cache.putLarge(run, count)) {
        .retained => handle.direct.state.mutex.unlock(),
        .declined => {
            handle.direct.state.mutex.unlock();
            releaseToPool(self, run, count);
        },
        .over_budget => releaseLargeOverflow(self, handle, run, count),
    }
}

// Enter with the direct guard held. Rejected runs can publish to the provider return list.
noinline fn releaseLargeOverflow(
    self: *SizeClassAllocator,
    handle: *Thread,
    run: *PagePool.DirectRun,
    count: usize,
) void {
    if (handle.direct.cache.separates_large_runs) {
        handle.direct.state.mutex.unlock();
        return deferDirectReturn(self, run, count);
    }
    const retained = self.threads.len > 1 and handle.direct.cache.putLargeWithLease(
        run,
        count,
        largeLease(handle),
    ) or tryRetainLargeAtHome(self, handle, run, count);
    handle.direct.state.mutex.unlock();
    if (!retained) {
        if (self.shared_runs.offerLarge(
            handle.index,
            run,
        )) |unused| deferDirectReturn(self, unused, unused.page_count);
    }
}

// Let the home keep one returned extent from its own range if both inventories fit with at least
// one maximum-size short run's worth of pages to spare. The direct guard is held.
fn tryRetainLargeAtHome(
    self: *SizeClassAllocator,
    handle: *Thread,
    run: *PagePool.DirectRun,
    count: usize,
) bool {
    if (!direct_runs.canCarvePreferredLargeRun(&self.pool)) return false;
    const window = self.pool.preferredWindow(handle.index).?;
    const first = (run.address - @intFromPtr(self.data.ptr)) / page_size;
    if (!window.contains(first, count)) return false;
    const budget = window.end - window.first - DirectCache.max_run_pages;
    return self.shared_runs.offerHomeLarge(
        handle.index,
        run,
        budget -| handle.direct.cache.retained_pages,
    );
}

// Enter with the direct guard held. Return enough large runs to repay a loan before caching the
// incoming short run.
noinline fn releaseOverflow(
    self: *SizeClassAllocator,
    handle: *Thread,
    run: *PagePool.DirectRun,
    count: usize,
) void {
    const cache = &handle.direct.cache;
    // A dedicated home keeps its usual priority. Only a run that would spill to the provider can
    // take spare local capacity. Both inventory guards are released before entering the pool.
    const can_share_budget = sharesDirectBudget(handle);
    if (can_share_budget and count > DirectCache.max_run_pages / 2 and cache
        .recent_large_pages[0] == 0)
    {
        const retained = self.shared_runs.putHome(
            handle.index,
            run,
            count,
        ) or (cache.put(run, count, DirectCache.combined_budget));
        handle.direct.state.mutex.unlock();
        if (!retained) releaseToPool(self, run, count);
        return;
    }
    if (self.threads.len > 1 and !handle.direct.cache.separates_large_runs and handle.direct.cache
        .putSmallWithLease(
        run,
        count,
        largeLease(handle),
    )) {
        handle.direct.state.mutex.unlock();
        return;
    }
    const evicted = if (handle.direct.cache.separates_large_runs) null else handle.direct.cache
        .removeLastLarge();
    // A range-funded loan can keep more short runs alongside a pair.
    const second = if (evicted != null and handle.direct.cache.retained_pages + count > DirectCache
        .max_retained_pages and largeLease(
        handle,
    ).lendsWindowPages()) handle.direct.cache.removeLastLarge() else null;
    std.debug.assert(
        cache.retained_pages <= if (can_share_budget) DirectCache.combined_budget else cache
            .localBudget(),
    );
    const borrowed = handle.direct.state.lease_pages != 0;
    if (borrowed) largeLease(handle).release();
    const retained_local = evicted != null and handle.direct.cache.put(
        run,
        count,
        DirectCache.max_retained_pages,
    );
    handle.direct.state.mutex.unlock();
    if (second) |large| deferDirectReturn(self, large, large.page_count);
    if (evicted) |large| {
        if (borrowed) deferDirectReturn(
            self,
            large,
            large.page_count,
        ) else releaseToPool(self, large, large.page_count);
    }
    if (retained_local) return;
    if (self.threads.len > 1) {
        const retained = if (self.pool.preferred_pages != 0) self.shared_runs.putHome(
            handle.index,
            run,
            count,
        ) else self.shared_runs.put(handle.index, run, count);
        if (retained) return;
    }
    releaseToPool(self, run, count);
}

noinline fn deferDirectReturn(
    self: *SizeClassAllocator,
    run: *PagePool.DirectRun,
    count: usize,
) void {
    if (!page_supply.tryLockProvider(self)) {
        // The provider may coalesce or reallocate the run as soon as publication succeeds.
        self.pool.returned_direct.push(run);
        return;
    }
    defer self.pool.mutex.unlock();
    const base = @intFromPtr(self.data.ptr);
    self.pool.release((run.address - base) / page_size, count);
}

fn releaseToPool(self: *SizeClassAllocator, run: *PagePool.DirectRun, count: usize) void {
    page_supply.lockProvider(self);
    defer self.pool.mutex.unlock();
    const first = (run.address - @intFromPtr(self.data.ptr)) / page_size;
    self.pool.release(first, count);
}

test "varying short requests reuse whole runs and repeated misses return to exact sizes" {
    const heap = try TestHeap.create(2 * 5 * pages_per_span, 2);
    defer heap.destroy();
    const owner = heap.owner;
    const handle = owner.thread(0);
    const client = handle.allocator();
    const alignment: std.mem.Alignment = comptime .fromByteUnits(page_size);
    {
        var first_live = true;
        const first = try client.alignedAlloc(u8, alignment, span_size);
        defer if (first_live) client.free(first);
        const prior_address = @intFromPtr(first.ptr);
        const seed_size = 15 * page_size;
        const seed = try client.alignedAlloc(u8, alignment, seed_size);
        defer client.free(seed);
        try std.testing.expectEqual(seed_size, page_supply.locate(owner, seed).capacity());

        const short_size = 11 * page_size;
        const second = try client.alignedAlloc(u8, alignment, short_size);
        defer client.free(second);
        client.free(first);
        first_live = false;
        try std.testing.expectEqual(span_size, page_supply.locate(owner, second).capacity());
        @memset(second, 0xa5);

        var reused: [1][]u8 = undefined;
        try handle.allocBatch(&.{.{ .length = 14 * page_size, .alignment = alignment }}, &reused);
        defer handle.freeBatch(&reused);
        try std.testing.expectEqual(prior_address, @intFromPtr(reused[0].ptr));
        try std.testing.expectEqual(span_size, page_supply.locate(owner, reused[0]).capacity());

        const exact = try client.alignedAlloc(u8, alignment, short_size);
        defer client.free(exact);
        try std.testing.expectEqual(short_size, page_supply.locate(owner, exact).capacity());
        try std.testing.expect(std.mem.allEqual(u8, second, 0xa5));
    }
    try expectRecovered(owner);
}

test "short growth keeps its trailing free extent available to a large request" {
    const workers = 4;
    const heap = try TestHeap.create(workers * direct_tail_minimum_share, workers);
    defer heap.destroy();
    const owner = heap.owner;
    {
        const widths = [_]usize{ 9, 11, 16 };
        var live: [widths.len]?[]u8 = @splat(null);
        defer for (live) |slot| if (slot) |bytes| owner.free(bytes);
        var live_pages: usize = 0;
        for (&live, widths, 0..) |*slot, width, index| {
            const client = owner.thread(@intFromBool(index == 2)).allocator();
            const bytes = try client.alloc(u8, width * page_size);
            slot.* = bytes;
            try std.testing.expectEqual(owner.data.ptr + live_pages * page_size, bytes.ptr);
            @memset(bytes, @intCast(index + 1));
            live_pages += width;
        }

        try std.testing.expect(owner.pool.directTailOpen());
        const before = owner.snapshot();
        const remaining = owner.data.len - live_pages * page_size;
        try std.testing.expectEqual(remaining, before.free_bytes);
        try std.testing.expectEqual(remaining, before.largest_free_run);
        try std.testing.expectEqual(live_pages * page_size, before.direct_charged_bytes);

        const client = owner.thread(2).allocator();
        const rest = try client.alloc(u8, remaining);
        defer client.free(rest);
        try std.testing.expect(!owner.pool.directTailOpen());
        try std.testing.expectEqual(owner.data.ptr + live_pages * page_size, rest.ptr);
        for (live, 0..) |slot, index| {
            const stamp: u8 = @intCast(index + 1);
            try std.testing.expect(std.mem.allEqual(u8, slot.?, stamp));
        }
    }
    try expectRecovered(owner);
}

test "dedicated homes reuse a short wave while workers share a high large extent" {
    const workers = 4;
    const heap = try TestHeap.create(workers * 2048, workers);
    defer heap.destroy();
    const owner = heap.owner;
    const first = owner.thread(0).allocator();
    const peer = owner.thread(1).allocator();
    const large_size = 4 * 1024 * 1024;
    var large: ?[]u8 = try first.alloc(u8, large_size);
    defer if (large) |bytes| peer.free(bytes);
    const high = owner.data.ptr + owner.data.len - large_size;
    try std.testing.expectEqual(high, large.?.ptr);

    const region_size = DirectCache.max_run_pages * page_size;
    var wave: [40]?[]u8 = @splat(null);
    defer for (wave) |slot| if (slot) |bytes| first.free(bytes);
    for (&wave) |*slot| slot.* = try first.alloc(u8, region_size);
    large.?[large_size - 1] = 0xa5;
    for (&wave) |*slot| {
        first.free(slot.*.?);
        slot.* = null;
    }
    const retained = owner.snapshot();
    try std.testing.expect(retained.cached_direct_bytes >= wave.len * region_size);
    for (&wave) |*slot| slot.* = try first.alloc(u8, region_size);
    try std.testing.expectEqual(retained.free_bytes, owner.snapshot().free_bytes);
    try std.testing.expectEqual(@as(u8, 0xa5), large.?[large_size - 1]);

    first.free(large.?);
    large = null;
    large = try peer.alloc(u8, large_size);
    try std.testing.expectEqual(high, large.?.ptr);
    try std.testing.expectEqual(retained.free_bytes, owner.snapshot().free_bytes);
    peer.free(large.?);
    large = null;
    for (&wave) |*slot| {
        first.free(slot.*.?);
        slot.* = null;
    }
    try std.testing.expect(
        owner.snapshot().cached_direct_bytes >= large_size + wave.len * region_size,
    );
    {
        const all = try peer.alloc(u8, owner.data.len);
        defer peer.free(all);
        try std.testing.expectEqual(owner.data.ptr, all.ptr);
    }
    try expectRecovered(owner);
}

test "foreign direct returns preserve original charge and reuse a compatible aligned run" {
    const heap = try TestHeap.create(48, 2);
    defer heap.destroy();
    var demand: Demand = .{};
    heap.owner.deinit();
    try heap.owner.init(heap.backing, 2, &demand);
    const allocating = heap.owner.thread(0).allocator();
    const freeing = heap.owner.thread(1).allocator();
    const length = 9000;
    const alignment: std.mem.Alignment = .fromByteUnits(16384);
    var aligned: []u8 = (allocating.rawAlloc(
        length,
        alignment,
        0,
    ) orelse return error.OutOfMemory)[0..length];
    defer heap.owner.free(aligned);
    var ordinary = try allocating.alloc(u8, length);
    defer heap.owner.free(ordinary);
    try std.testing.expect(!alignment.check(@intFromPtr(ordinary.ptr)));
    const first = aligned.ptr;
    const second = ordinary.ptr;
    try std.testing.expect(allocating.rawResize(aligned, alignment, 64, 0));
    freeing.rawFree(aligned[0..64], alignment, 0);
    aligned = aligned[0..0];
    freeing.free(ordinary);
    ordinary = ordinary[0..0];
    const retained = heap.owner.snapshot();
    try std.testing.expectEqual(0, retained.direct_allocations);
    try std.testing.expectEqual(0, retained.direct_charged_bytes);
    try std.testing.expectEqual(6 * page_size, retained.cached_direct_bytes);
    try std.testing.expectEqual(0, demand.read().live_charged_bytes);
    try checkLiveModel(heap.owner, &.{});

    // The ordinary run is at the head of this exact-size list. The aligned lookup must skip it.
    aligned = (freeing.rawAlloc(length, alignment, 0) orelse return error.OutOfMemory)[0..length];
    try std.testing.expectEqual(first, aligned.ptr);
    ordinary = try freeing.alloc(u8, length);
    try std.testing.expectEqual(second, ordinary.ptr);
    try std.testing.expectEqual(6 * page_size, demand.read().live_charged_bytes);
}

test "direct caches stop at their byte budget and release contiguous capacity on pressure" {
    const heap = try TestHeap.create(272, 2);
    defer heap.destroy();
    const first = heap.owner.thread(0).allocator();
    const second = heap.owner.thread(1).allocator();
    var live: [87]?[]u8 = @splat(null);
    defer for (&live) |*entry| if (entry.*) |memory| heap.owner.free(memory);
    for (&live) |*entry| entry.* = try first.alloc(u8, 3 * page_size);
    for (&live, 0..) |*entry, index| {
        const allocator = if (index + 1 == live.len) second else first;
        allocator.free(entry.*.?);
        entry.* = null;
    }
    const retained = heap.owner.snapshot();
    try std.testing.expectEqual(0, retained.direct_allocations);
    try std.testing.expectEqual(87 * 3 * page_size, retained.cached_direct_bytes);
    try std.testing.expect(retained.largest_free_run < retained.data_bytes);
    try checkLiveModel(heap.owner, &.{});

    const whole = try second.alloc(u8, retained.data_bytes);
    heap.owner.free(whole);
    const recovered = heap.owner.snapshot();
    try std.testing.expectEqual(0, recovered.cached_direct_bytes);
    try std.testing.expectEqual(recovered.data_bytes, recovered.largest_free_run);
}

test "an isolated short direct run leaves contiguous backing for a large request" {
    const heap = try TestHeap.create(576, 2);
    defer heap.destroy();
    const allocator = heap.owner.thread(1).allocator();

    {
        const small = try allocator.alloc(u8, 3 * page_size);
        defer allocator.free(small);
        const large = try allocator.alloc(u8, heap.owner.data.len - small.len);
        defer allocator.free(large);
    }
    try expectRecovered(heap.owner);
}

test "repeated short direct runs prefer adjacent pages and fall back to other shared space" {
    const heap = try TestHeap.create(576, 2);
    defer heap.destroy();
    const first = heap.owner.thread(0).allocator();
    const second = heap.owner.thread(1).allocator();

    {
        const left = try first.alloc(u8, 3 * page_size);
        defer first.free(left);
        const data = @intFromPtr(heap.owner.data.ptr);
        try std.testing.expectEqual(data, @intFromPtr(left.ptr));
        @memset(left, 0x31);

        // The second handle's 108-page preference fits 36 runs. Its next run can immediately use
        // otherwise free pages at the start of the arena.
        var allocated: std.ArrayList([]u8) = .empty;
        defer {
            for (allocated.items) |memory|
                second.free(memory);
            allocated.deinit(std.testing.allocator);
        }
        var seen: [preferred_run_window_pages / 3]bool = @splat(false);
        try allocated.ensureTotalCapacity(std.testing.allocator, seen.len + 2);
        const preferred = data + preferred_run_window_stride * page_size;
        const initial = try second.alloc(u8, 3 * page_size);
        allocated.appendAssumeCapacity(initial);
        try std.testing.expect(@intFromPtr(initial.ptr) < preferred);

        for (0..seen.len) |_| {
            const memory = try second.alloc(u8, 3 * page_size);
            allocated.appendAssumeCapacity(memory);
            const address = @intFromPtr(memory.ptr);
            try std.testing.expect(
                address >= preferred and address - preferred < preferred_run_window_pages *
                    page_size,
            );
            const offset = address - preferred;
            try std.testing.expectEqual(0, offset % (3 * page_size));
            const index = offset / (3 * page_size);
            try std.testing.expect(!seen[index]);
            seen[index] = true;
            try std.testing.expectEqual(
                3,
                page_supply.locate(heap.owner, memory).direct.page_count,
            );
            @memset(memory, @as(u8, @intCast(index)));
        }
        const extra = try second.alloc(u8, 3 * page_size);
        allocated.appendAssumeCapacity(extra);
        try std.testing.expect(@intFromPtr(extra.ptr) < preferred);
        try std.testing.expectEqual(3, page_supply.locate(heap.owner, extra).direct.page_count);
        for (left) |byte|
            try std.testing.expectEqual(0x31, byte);
        for (allocated.items[1..][0..seen.len]) |memory| {
            const index = (@intFromPtr(memory.ptr) - preferred) / (3 * page_size);
            for (memory) |byte|
                try std.testing.expectEqual(@as(u8, @intCast(index)), byte);
        }
    }
    try expectRecovered(heap.owner);
}

test "repeated direct misses refill with exact runs and pressure recovers the unused runs" {
    const cases = [_]struct {
        pages: usize,
        run_pages: usize,
        neighbors: usize,
    }{
        .{ .pages = 64, .run_pages = 3, .neighbors = 5 },
        .{ .pages = 1072, .run_pages = 3, .neighbors = 8 },
        .{ .pages = 1280, .run_pages = 3, .neighbors = 10 },
        .{ .pages = 1280, .run_pages = 8, .neighbors = 2 },
    };
    for (cases) |case| {
        const heap = try TestHeap.create(case.pages, 2);
        defer heap.destroy();
        var demand: Demand = .{};
        heap.owner.deinit();
        try heap.owner.init(heap.backing, 2, &demand);
        const first = heap.owner.thread(0).allocator();
        const second = heap.owner.thread(1).allocator();
        const charge = case.run_pages * page_size;
        var live: [4]?[]u8 = @splat(null);
        defer for (live) |item| if (item) |bytes| heap.owner.free(bytes);
        for (live[0..3]) |*item| item.* = try first.alloc(u8, charge - 7);
        try std.testing.expectEqual(0, heap.owner.snapshot().cached_direct_bytes);
        live[3] = try first.alloc(u8, charge - 7);
        const before = heap.owner.snapshot();
        try std.testing.expectEqual(live.len, before.direct_allocations);
        try std.testing.expectEqual(live.len * charge, before.direct_charged_bytes);
        try std.testing.expectEqual(before.direct_charged_bytes, demand.read().live_charged_bytes);
        try std.testing.expectEqual(case.neighbors * charge, before.cached_direct_bytes);

        const wide = try second.alloc(u8, before.data_bytes - before.direct_charged_bytes);
        heap.owner.free(wide);
        try std.testing.expectEqual(0, heap.owner.snapshot().cached_direct_bytes);
        for (&live) |*item| {
            heap.owner.free(item.*.?);
            item.* = null;
        }
        try expectRecovered(heap.owner);
    }
}

test "a shared group supplies a sibling and an exhausted small-span request" {
    const heap = try TestHeap.create(272, 5);
    defer heap.destroy();
    const handle = heap.owner.thread(0);
    const giver = handle.allocator();
    const sibling = heap.owner.thread(4).allocator();
    const different_group = heap.owner.thread(1).allocator();
    var live: [17]?[]u8 = @splat(null);
    defer for (live) |item| if (item) |memory| heap.owner.free(memory);
    for (&live) |*item| item.* = try giver.alloc(u8, span_size);
    const spilled = live[live.len - 1].?.ptr;
    for (&live) |*item| {
        giver.free(item.*.?);
        item.* = null;
    }
    try std.testing.expectEqual(0, heap.owner.snapshot().free_bytes);
    try checkLiveModel(heap.owner, &.{});

    const reused = try sibling.alignedAlloc(u8, .fromByteUnits(buffer_alignment), span_size);
    const reused_address = reused.ptr;
    giver.free(reused);
    try std.testing.expectEqual(spilled, reused_address);

    const small = try different_group.alloc(u8, 64);
    defer different_group.free(small);
    // The common pool had no free pages. The small request drains the shared run before probing
    // other handles, so the original handle's sixteen runs still have their full local budget.
    try std.testing.expectEqual(spilled, small.ptr);
    try std.testing.expectEqual(256, handle.direct.cache.retained_pages);
    try std.testing.expectEqual(span_size, heap.owner.snapshot().small_span_bytes);
}

test "shared-group spill and reuse recover while a sibling flushes" {
    const Runner = struct {
        done: std.atomic.Value(bool) = .init(false),
        started: std.Io.Event = .unset,
        proceed: std.Io.Event = .unset,

        fn flush(self: *@This(), handle: *Thread) void {
            handle.flush();
            self.started.set(std.testing.io);
            self.proceed.waitUncancelable(std.testing.io);
            while (!self.done.load(.acquire)) {
                handle.flush();
                std.atomic.spinLoopHint();
            }
        }
    };
    const heap = try TestHeap.create(272, 5);
    defer heap.destroy();
    const allocator = heap.owner.thread(0).allocator();
    var live: [17]?[]u8 = @splat(null);
    defer for (live) |item| if (item) |memory| heap.owner.free(memory);
    for (&live) |*item| item.* = try allocator.alloc(u8, span_size);
    for (&live) |*item| {
        allocator.free(item.*.?);
        item.* = null;
    }

    var runner: Runner = .{};
    const worker = try std.Thread.spawn(.{}, Runner.flush, .{ &runner, heap.owner.thread(4) });
    {
        defer {
            runner.done.store(true, .release);
            runner.proceed.set(std.testing.io);
            worker.join();
        }
        runner.started.waitUncancelable(std.testing.io);
        // The flusher's home is empty. The whole group must drain the sibling's overflow.
        try std.testing.expectEqual(span_size, heap.owner.snapshot().free_bytes);
        runner.proceed.set(std.testing.io);
        for (0..128) |_| {
            for (&live) |*item| item.* = try allocator.alloc(u8, span_size);
            for (&live) |*item| {
                allocator.free(item.*.?);
                item.* = null;
            }
        }
    }
    try checkLiveModel(heap.owner, &.{});
    try expectRecovered(heap.owner);
}

test "large exact-run reuse preserves charge through foreign frees under both budgets" {
    try checkLargeRunCharge(1550, false);
    try checkLargeRunCharge(4050, true);
}

fn checkLargeRunCharge(data_pages: usize, separate: bool) !void {
    const heap = try TestHeap.create(data_pages, 2);
    defer heap.destroy();
    var demand: Demand = .{};
    heap.owner.deinit();
    try heap.owner.init(heap.backing, 2, &demand);
    const handle = heap.owner.thread(0);
    try std.testing.expectEqual(separate, handle.direct.cache.separates_large_runs);
    const giver = handle.allocator();
    const receiver = heap.owner.thread(1).allocator();
    const length: usize = 1024 * 1024;
    var prefix = try giver.alloc(u8, 3 * page_size);
    defer heap.owner.free(prefix);
    var live: [15]?[]u8 = @splat(null);
    defer for (live) |item| if (item) |memory| heap.owner.free(memory);
    const slots = live[0 .. (heap.owner.data.len - prefix.len) / length];
    for (slots) |*item| item.* = try giver.alloc(u8, length);
    try std.testing.expectError(error.OutOfMemory, giver.alloc(u8, length));
    // The first large return records the page count. The second can use the slot.
    const cached = live[1].?.ptr;
    for (slots) |*item| {
        receiver.free(item.*.?);
        item.* = null;
    }
    try std.testing.expectEqual(length, heap.owner.snapshot().cached_direct_bytes);

    const alignment: std.mem.Alignment = comptime .fromByteUnits(16384);
    try std.testing.expect(!alignment.check(@intFromPtr(cached)));
    const aligned = try receiver.alignedAlloc(u8, alignment, length);
    heap.owner.free(aligned);

    var original = try receiver.alloc(u8, length);
    defer heap.owner.free(original);
    try std.testing.expectEqual(cached, original.ptr);
    try std.testing.expect(receiver.resize(original, 32));
    original = original[0..32];
    const seed = try giver.alloc(u8, length);
    giver.free(seed);
    try std.testing.expectEqual(length + 3 * page_size, demand.read().live_charged_bytes);
    giver.free(original);
    original = original[0..0];
    try std.testing.expectEqual(length, heap.owner.snapshot().cached_direct_bytes);

    const small_run = try giver.alloc(u8, span_size);
    giver.free(small_run);
    const expected = span_size + if (separate) length else 0;
    try std.testing.expectEqual(expected / page_size, handle.direct.cache.retained_pages);
    try std.testing.expectEqual(expected, heap.owner.snapshot().cached_direct_bytes);

    heap.owner.free(prefix);
    prefix = prefix[0..0];
    try checkLiveModel(heap.owner, &.{});
    const whole = try receiver.alloc(u8, heap.owner.data.len);
    heap.owner.free(whole);
    try std.testing.expectEqual(0, demand.read().live_charged_bytes);
    try expectRecovered(heap.owner);
}

test "repeated large runs reuse both exact slots and respect absolute alignment" {
    const heap = try TestHeap.create(272, 2);
    defer heap.destroy();
    const giver = heap.owner.thread(0).allocator();
    const handle = heap.owner.thread(1);
    const receiver = handle.allocator();
    const length = 64 * page_size;
    const alignment: std.mem.Alignment = comptime .fromByteUnits(16384);
    var prefix = try giver.alloc(u8, 3 * page_size);
    defer heap.owner.free(prefix);
    var live: [4]?[]u8 = @splat(null);
    defer for (live) |item| if (item) |memory| heap.owner.free(memory);
    live[0] = try giver.alloc(u8, length);
    live[1] = try giver.alloc(u8, length);
    live[2] = try giver.alignedAlloc(u8, alignment, length);
    live[3] = try giver.alloc(u8, length);
    const unaligned_address = live[1].?.ptr;
    const aligned_address = live[2].?.ptr;
    try std.testing.expect(!alignment.check(@intFromPtr(unaligned_address)));

    for (&live) |*item| {
        receiver.free(item.*.?);
        item.* = null;
    }
    heap.owner.free(prefix);
    prefix = prefix[0..0];
    // The budget could hold three runs of this size, but both slots are occupied.
    try std.testing.expectEqual(2 * length, heap.owner.snapshot().cached_direct_bytes);
    try checkLiveModel(heap.owner, &.{});

    live[2] = try receiver.alignedAlloc(u8, alignment, length);
    try std.testing.expectEqual(aligned_address, live[2].?.ptr);
    live[1] = try receiver.alloc(u8, length);
    try std.testing.expectEqual(unaligned_address, live[1].?.ptr);
    try std.testing.expectEqual(0, heap.owner.snapshot().cached_direct_bytes);
    for (live[1..3]) |*item| {
        receiver.free(item.*.?);
        item.* = null;
    }
    try checkLiveModel(heap.owner, &.{});

    handle.flush();
    const flushed = heap.owner.snapshot();
    try std.testing.expectEqual(0, flushed.cached_direct_bytes);
    try std.testing.expectEqual(flushed.data_bytes, flushed.largest_free_run);
}

test "alternating large counts share the handle budget with smaller direct returns" {
    const heap = try TestHeap.create(560, 2);
    defer heap.destroy();
    const giver = heap.owner.thread(0).allocator();
    const handle = heap.owner.thread(1);
    const receiver = handle.allocator();
    const sizes = [_]usize{ 120, 136, 120, 136 };
    const retained = [_]usize{ 0, 0, 120, 256 };
    var live: [sizes.len]?[]u8 = @splat(null);
    defer for (live) |item| if (item) |memory| heap.owner.free(memory);
    for (&live, sizes) |*item, pages| item.* = try giver.alloc(u8, pages * page_size);
    const first = live[2].?.ptr;
    const second = live[3].?.ptr;
    for (&live, retained) |*item, pages| {
        receiver.free(item.*.?);
        item.* = null;
        try std.testing.expectEqual(pages * page_size, heap.owner.snapshot().cached_direct_bytes);
    }
    try checkLiveModel(heap.owner, &.{});

    live[2] = try receiver.alloc(u8, sizes[2] * page_size);
    live[3] = try receiver.alloc(u8, sizes[3] * page_size);
    try std.testing.expectEqual(first, live[2].?.ptr);
    try std.testing.expectEqual(second, live[3].?.ptr);
    for (live[2..]) |*item| {
        receiver.free(item.*.?);
        item.* = null;
    }

    const small_run = try giver.alloc(u8, span_size);
    receiver.free(small_run);
    try std.testing.expect(handle.direct.cache.heads[15] != null);
    try std.testing.expectEqual(16, handle.direct.state.lease_pages);
    try std.testing.expectEqual(3, handle.direct.cache.runCount());
    try std.testing.expectEqual(272 * page_size, heap.owner.snapshot().cached_direct_bytes);

    const another_small = try giver.alloc(u8, span_size);
    receiver.free(another_small);
    try std.testing.expectEqual(0, handle.direct.state.lease_pages);
    try std.testing.expectEqual(3, handle.direct.cache.runCount());
    try std.testing.expectEqual(152 * page_size, heap.owner.snapshot().cached_direct_bytes);
    try checkLiveModel(heap.owner, &.{});

    const whole = try giver.alloc(u8, heap.owner.data.len);
    heap.owner.free(whole);
    const recovered = heap.owner.snapshot();
    try std.testing.expectEqual(0, recovered.cached_direct_bytes);
    try std.testing.expectEqual(recovered.data_bytes, recovered.largest_free_run);
}

test "small-first returns borrow once across aliased homes" {
    const heap = try TestHeap.create(640, 13);
    defer heap.destroy();
    const owner = heap.owner;
    const sizes = [_]usize{ 3, 128, 128 };
    for ([_]usize{ 0, 12 }, [_]u8{ 3, 0 }) |index, borrowed| {
        const handle = owner.thread(index);
        const allocator = handle.allocator();
        var live: [sizes.len]?[]u8 = @splat(null);
        defer for (live) |item| if (item) |bytes| owner.free(bytes);
        for (0..3) |_| {
            for (&live, sizes) |*item, pages| item.* = try allocator.alloc(u8, pages * page_size);
            for (&live) |*item| {
                allocator.free(item.*.?);
                item.* = null;
            }
        }
        try std.testing.expectEqual(borrowed, handle.direct.state.lease_pages);
    }
    try std.testing.expectEqual(3, owner.thread(0).direct.cache.runCount());
    try std.testing.expectEqual(2, owner.thread(12).direct.cache.runCount());
    try checkLiveModel(owner, &.{});
    try expectRecovered(owner);
}

test "an over-budget large pair borrows a shard share and yields it on recovery" {
    for ([_]usize{ 104, 128, 144 }) |first_count|
        try checkLargePairLease(first_count);
}

fn checkLargePairLease(first_count: usize) !void {
    const heap = try TestHeap.create(384, 12);
    defer heap.destroy();
    const handle = heap.owner.thread(0);
    const local = handle.allocator();
    const peer = heap.owner.thread(1).allocator();
    const counts = [_]usize{ first_count, 160 };
    const pair_pages = counts[0] + counts[1];
    const lease_pages = pair_pages - 256;
    var live: [counts.len]?[]u8 = @splat(null);
    defer for (live) |item| if (item) |memory| heap.owner.free(memory);
    var addresses: [counts.len][*]u8 = undefined;
    for (0..2) |_| {
        for (&live, counts, &addresses) |*item, count, *address| {
            item.* = try local.alloc(u8, count * page_size);
            address.* = item.*.?.ptr;
        }
        for (&live) |*item| {
            local.free(item.*.?);
            item.* = null;
        }
    }
    try std.testing.expectEqual(lease_pages, @as(usize, handle.direct.state.lease_pages));
    try std.testing.expectEqual(pair_pages * page_size, heap.owner.snapshot().cached_direct_bytes);
    try checkLiveModel(heap.owner, &.{});

    for (&live, counts, addresses) |*item, count, address| {
        item.* = try local.alloc(u8, count * page_size);
        try std.testing.expectEqual(address, item.*.?.ptr);
    }
    try std.testing.expectEqual(lease_pages, @as(usize, handle.direct.state.lease_pages));
    handle.flush();
    try std.testing.expectEqual(0, handle.direct.state.lease_pages);
    for (&live) |*item| {
        local.free(item.*.?);
        item.* = null;
    }
    try std.testing.expectEqual(lease_pages, @as(usize, handle.direct.state.lease_pages));

    const whole = try peer.alloc(u8, heap.owner.data.len);
    heap.owner.free(whole);
    try std.testing.expectEqual(0, handle.direct.state.lease_pages);
    const recovered = heap.owner.snapshot();
    try std.testing.expectEqual(0, recovered.cached_direct_bytes);
    try std.testing.expectEqual(recovered.data_bytes, recovered.largest_free_run);

    for (&live, counts) |*item, count| item.* = try local.alloc(u8, count * page_size);
    for (&live) |*item| {
        local.free(item.*.?);
        item.* = null;
    }
    try std.testing.expectEqual(lease_pages, @as(usize, handle.direct.state.lease_pages));
    const small_run = try peer.alloc(u8, span_size);
    local.free(small_run);
    try std.testing.expectEqual(lease_pages + 16, @as(usize, handle.direct.state.lease_pages));
    try std.testing.expectEqual(
        (pair_pages + 16) * page_size,
        heap.owner.snapshot().cached_direct_bytes,
    );
    try checkLiveModel(heap.owner, &.{});

    local.free(try peer.alloc(u8, span_size));
    try std.testing.expectEqual(0, handle.direct.state.lease_pages);
    try std.testing.expectEqual(
        first_count * page_size + 2 * span_size,
        heap.owner.snapshot().cached_direct_bytes,
    );
    try checkLiveModel(heap.owner, &.{});
    try expectRecovered(heap.owner);
}

test "small-first mixed returns extend the large pair loan and reuse every run" {
    const heap = try TestHeap.create(384, 12);
    defer heap.destroy();
    const owner = heap.owner;
    const handle = owner.thread(0);
    const allocator = handle.allocator();
    const counts = [_]usize{ 8, 8, 144, 160 };
    var live: [counts.len]?[]u8 = @splat(null);
    defer for (live) |item| if (item) |memory| owner.free(memory);
    var addresses: [counts.len][*]u8 = undefined;
    for (0..4) |round| {
        for (&live, counts) |*item, count| item.* = try allocator.alloc(u8, count * page_size);
        if (round >= 2) {
            for (live, addresses) |item, address|
                try std.testing.expectEqual(address, item.?.ptr);
        }
        for (&live, &addresses) |*item, *address| {
            address.* = item.*.?.ptr;
            allocator.free(item.*.?);
            item.* = null;
        }
        // The small bin returns its last insertion first.
        std.mem.swap([*]u8, &addresses[0], &addresses[1]);
        if (round != 0) {
            try std.testing.expectEqual(64, handle.direct.state.lease_pages);
            try std.testing.expectEqual(320, handle.direct.cache.retained_pages);
            try std.testing.expectEqual(
                21,
                owner.shared_runs.groupForHandle(0).shards[0].page_budget,
            );
        }
        try checkLiveModel(owner, &.{});
    }
    try expectRecovered(owner);
}

test "a dedicated shard lends room for both recurring large and short runs" {
    try checkMixedRunLease(2048, 4, 256);
    try checkMixedRunLease(3072, 8, 128);
    try checkMixedRunLease(4376, 12, 103);
    try checkMixedRunLease(5040, 12, 128);
}

fn checkMixedRunLease(backed_pages: usize, handles: usize, shard_budget: u16) !void {
    const heap = try TestHeap.create(backed_pages, handles);
    defer heap.destroy();
    const owner = heap.owner;
    const handle = owner.thread(0);
    const adapter = handle.allocator();
    const lengths = [_]usize{ 128, 128, 3, 5, 8, 3, 5, 8, 3, 5, 8, 3, 5, 8, 3, 5, 8, 3, 5, 8 };
    var live: [lengths.len]?[]u8 = @splat(null);
    defer for (live) |bytes| if (bytes) |memory| owner.free(memory);
    var previous: [lengths.len]usize = undefined;

    for (0..5) |round| {
        var addresses: [lengths.len]usize = undefined;
        for (&live, lengths, &addresses) |*slot, pages, *address| {
            slot.* = try adapter.alloc(u8, pages * page_size);
            address.* = @intFromPtr(slot.*.?.ptr);
        }
        std.mem.sort(usize, &addresses, {}, std.sort.asc(usize));
        if (round >= 2) try std.testing.expectEqual(previous, addresses);
        previous = addresses;

        for (0..live.len) |offset| {
            const index = if (round % 2 == 0) offset else live.len - 1 - offset;
            adapter.free(live[index].?);
            live[index] = null;
        }
        if (round >= 1) {
            try std.testing.expectEqual(96, handle.direct.state.lease_pages);
            try std.testing.expectEqual(352, handle.direct.cache.retained_pages);
            try std.testing.expectEqual(
                shard_budget - 96,
                owner.shared_runs.groupForHandle(0).shards[0].page_budget,
            );
        }
        try checkLiveModel(owner, &.{});
    }

    const peer = owner.thread(1).allocator();
    const whole = try peer.alloc(u8, owner.data.len);
    owner.free(whole);
    try std.testing.expectEqual(0, handle.direct.state.lease_pages);
    try std.testing.expectEqual(
        shard_budget,
        owner.shared_runs.groupForHandle(0).shards[0].page_budget,
    );
    try expectRecovered(owner);
}

test "a funded range keeps an idle short inventory until both large runs must yield" {
    const workers = 12;
    const heap = try TestHeap.create(512 * workers, workers);
    defer heap.destroy();
    const owner = heap.owner;
    const handle = owner.thread(0);
    const adapter = handle.allocator();
    var held: ?[]u8 = try adapter.alloc(u8, 16 * page_size);
    defer if (held) |memory| owner.free(memory);
    held.?[0] = 0x53;
    held.?[held.?.len - 1] = 0x8f;
    const short: [16]Thread.BatchRequest = block: {
        var requests: [16]Thread.BatchRequest = undefined;
        for (
            &requests,
            0..,
        ) |*request, i| request.* = .{
            .length = (if (i % 2 == 0) @as(usize, 8) else 16) * page_size,
        };
        break :block requests;
    };
    var runs: [short.len][]u8 = undefined;
    try handle.allocBatch(&short, &runs);
    handle.freeBatch(&runs);
    try std.testing.expectEqual(192, handle.direct.cache.retained_pages);

    const large: [2]Thread.BatchRequest = @splat(.{ .length = 128 * page_size });
    var pair: [large.len][]u8 = undefined;
    for (0..4) |_| {
        try handle.allocBatch(&large, &pair);
        handle.freeBatch(&pair);
    }
    try std.testing.expectEqual(448, handle.direct.cache.retained_pages);
    try std.testing.expectEqual(192, handle.direct.state.lease_pages);
    try std.testing.expect(handle.direct.cache.large.?.next != null);
    try std.testing.expectEqual(0x53, held.?[0]);
    try std.testing.expectEqual(0x8f, held.?[held.?.len - 1]);

    adapter.free(held.?);
    held = null;
    try std.testing.expectEqual(0, handle.direct.state.lease_pages);
    try std.testing.expectEqual(null, handle.direct.cache.large);
    try std.testing.expectEqual(208, handle.direct.cache.retained_pages);
    try checkLiveModel(owner, &.{});
    try expectRecovered(owner);
}

test "preferred ranges reuse backing as handles switch between short and large batches" {
    const handles = 12;
    const width = 366;
    const heap = try TestHeap.create(handles * width, handles);
    defer heap.destroy();
    const owner = heap.owner;
    const base = @intFromPtr(owner.data.ptr);

    var pins: [handles]?[]u8 = @splat(null);
    defer for (pins) |pin| if (pin) |bytes| owner.free(bytes);
    for (&pins, owner.threads, 0..) |*pin, *handle, index| {
        const bytes = try handle.allocator().alloc(u8, 64);
        bytes[0] = @intCast(index);
        pin.* = bytes;
    }

    const short: [36]Thread.BatchRequest = @splat(.{ .length = 8 * page_size });
    const large = [_]Thread.BatchRequest{
        .{ .length = 144 * page_size },
        .{ .length = 160 * page_size, .alignment = .fromByteUnits(8192) },
    };
    var rows: [handles][short.len][]u8 = undefined;
    var used: [handles]usize = @splat(0);
    defer for (owner.threads, &rows, used) |*handle, *row, count| handle.freeBatch(row[0..count]);
    for (0..9) |phase| {
        for (owner.threads, &rows, &used, 0..) |*handle, *row, *count, index| {
            const requests: []const Thread.BatchRequest = if ((phase + index / 4) % 3 == 0)
                &short
            else
                &large;
            try handle.allocBatch(requests, row[0..requests.len]);
            count.* = requests.len;
            // A handle can use this address range for either working set, even while its peers
            // retain theirs and each small span stays pinned.
            const low = base + index * width * page_size;
            const high = low + width * page_size;
            for (row[0..count.*], requests, 0..) |bytes, request, slot| {
                const address = @intFromPtr(bytes.ptr);
                try std.testing.expect(request.alignment.check(address));
                try std.testing.expect(address >= low and address + bytes.len <= high);
                bytes[0] = @intCast(index + 1);
                bytes[bytes.len - 1] = @intCast(slot + phase);
            }
        }
        for (owner.threads, &rows, &used, pins, 0..) |*handle, *row, *count, pin, index| {
            try std.testing.expectEqual(index, pin.?[0]);
            for (row[0..count.*], 0..) |bytes, slot| {
                try std.testing.expectEqual(index + 1, bytes[0]);
                try std.testing.expectEqual(slot + phase, bytes[bytes.len - 1]);
            }
            handle.freeBatch(row[0..count.*]);
            count.* = 0;
        }
    }
    for (&pins) |*pin| {
        owner.free(pin.*.?);
        pin.* = null;
    }
    try checkLiveModel(owner, &.{});
    const whole = try owner.thread(0).allocator().alloc(u8, owner.data.len);
    owner.free(whole);
    try expectRecovered(owner);
}

test "foreign short runs return to their range cache or defer when it is busy" {
    const heap = try TestHeap.create(12 * 366, 12);
    defer heap.destroy();
    const owner = heap.owner;
    const donor = owner.thread(0);
    const donor_allocator = donor.allocator();
    const receiver = owner.thread(1);
    const receiver_allocator = receiver.allocator();
    const size = 8 * page_size;
    var live: [4]?[]u8 = @splat(null);
    defer for (live) |item| if (item) |bytes| owner.free(bytes);

    const first = try donor_allocator.alloc(u8, size);
    receiver_allocator.free(first);
    try std.testing.expectEqual(8, donor.direct.cache.retained_pages);
    try std.testing.expectEqual(0, receiver.direct.cache.retained_pages);
    live[0] = try donor_allocator.alloc(u8, size);
    try std.testing.expectEqual(first.ptr, live[0].?.ptr);
    for (live[1..3]) |*item| item.* = try donor_allocator.alloc(u8, size);
    live[3] = try receiver_allocator.alloc(u8, size);

    {
        page_supply.lockProvider(owner);
        defer owner.pool.mutex.unlock();
        page_supply.lockInventory(&donor.direct.state.mutex);
        defer donor.direct.state.mutex.unlock();
        receiver_allocator.free(live[0].?);
        live[0] = null;
        receiver.freeBatch(&.{ live[3].?, live[1].?, live[2].? });
        @memset(&live, null);
    }
    const retained = owner.snapshot();
    try std.testing.expectEqual(3 * size, retained.pending_direct_bytes);
    try std.testing.expectEqual(size, retained.cached_direct_bytes);
    try checkLiveModel(owner, &.{});
    live[0] = try donor_allocator.alloc(u8, size);
    try std.testing.expectEqual(first.ptr, live[0].?.ptr);
    try std.testing.expectEqual(0, owner.snapshot().pending_direct_bytes);
    owner.free(live[0].?);
    live[0] = null;

    try expectRecovered(owner);
}

test "separate run budgets keep both working sets through alternating batches" {
    const heap = try TestHeap.create(5632, 8);
    defer heap.destroy();
    const owner = heap.owner;
    const handle = owner.thread(0);
    try std.testing.expect(handle.direct.cache.separates_large_runs);

    const short_requests: [36]Thread.BatchRequest = @splat(.{
        .length = 8 * page_size,
        .alignment = .@"64",
    });
    const large_requests = [_]Thread.BatchRequest{
        .{ .length = 144 * page_size, .alignment = .@"64" },
        .{ .length = 160 * page_size, .alignment = .@"64" },
    };
    var previous_short: [short_requests.len]usize = undefined;
    var previous_large: [large_requests.len][*]u8 = undefined;
    for (0..5) |round| {
        {
            var short: [short_requests.len][]u8 = undefined;
            try handle.allocBatch(&short_requests, &short);
            defer handle.freeBatch(&short);
            var addresses: [short_requests.len]usize = undefined;
            for (short, &addresses) |bytes, *address| address.* = @intFromPtr(bytes.ptr);
            std.mem.sort(usize, &addresses, {}, std.sort.asc(usize));
            if (round >= 2) try std.testing.expectEqual(previous_short, addresses);
            previous_short = addresses;
        }
        {
            var large: [large_requests.len][]u8 = undefined;
            try handle.allocBatch(&large_requests, &large);
            defer handle.freeBatch(&large);
            for (large, &previous_large) |bytes, *address| {
                if (round >= 2) try std.testing.expectEqual(address.*, bytes.ptr);
                address.* = bytes.ptr;
            }
        }
        if (round >= 1) {
            try std.testing.expectEqual(304, handle.direct.cache.separate_large_pages);
            try std.testing.expectEqual(560, handle.direct.cache.retained_pages);
            try std.testing.expectEqual(0, handle.direct.state.lease_pages);
            const home = owner.shared_runs.groupForHandle(0);
            try std.testing.expectEqual(32, home.shards[0].cache.retained_pages);
        }
        try checkLiveModel(owner, &.{});
    }

    const peer = owner.thread(1).allocator();
    const whole = try peer.alloc(u8, owner.data.len);
    owner.free(whole);
    try std.testing.expectEqual(0, handle.direct.cache.separate_large_pages);
    try expectRecovered(owner);
}

test "a group peer reuses a large overflow while short runs stay local" {
    const heap = try TestHeap.create(4028, 8);
    defer heap.destroy();
    const owner = heap.owner;
    const source = owner.thread(0);
    const receiver = owner.thread(4);
    const allocator = source.allocator();
    var short: [16]?[]u8 = @splat(null);
    defer for (short) |slot| if (slot) |memory| owner.free(memory);
    for (&short) |*slot| slot.* = try allocator.alloc(u8, 16 * page_size);
    for (&short) |*slot| {
        allocator.free(slot.*.?);
        slot.* = null;
    }
    try std.testing.expectEqual(256, source.direct.cache.retained_pages);

    const lengths = [_]usize{ 144 * page_size, 160 * page_size };
    for (lengths) |length| {
        for (0..2) |_|
            allocator.free(try allocator.alloc(u8, length));
    }
    const group = owner.shared_runs.groupForHandle(0);
    try std.testing.expectEqual(.group_large, group.spare);
    const cached = group.shards[group.shard_count].cache.large orelse return error.MissingSharedRun;
    const expected = cached.address;
    try std.testing.expectEqual(160, cached.page_count);
    try std.testing.expectEqual(256, source.direct.cache.retained_pages);
    try checkLiveModel(owner, &.{});

    const reused = try receiver.allocator().alloc(u8, lengths[1]);
    try std.testing.expectEqual(expected, @intFromPtr(reused.ptr));
    allocator.free(reused);
    try std.testing.expect(group.shards[group.shard_count].hasRuns());
    const whole = try owner.thread(1).allocator().alloc(u8, owner.data.len);
    owner.free(whole);
    try expectRecovered(owner);
}

test "a leased large pair stays cached when smaller direct sizes change" {
    for ([_][4]usize{ .{ 144, 160, 5, 11 }, .{ 5, 11, 144, 160 } }) |changed| {
        const heap = try TestHeap.create(384, 12);
        defer heap.destroy();
        const owner = heap.owner;
        const handle = owner.thread(0);
        const allocator = handle.allocator();
        const warm = [_]usize{ 144, 160, 8, 8 };
        var live: [warm.len]?[]u8 = @splat(null);
        defer for (live) |item| if (item) |memory| owner.free(memory);
        var large_addresses: [2][*]u8 = undefined;
        for (0..2) |_| {
            for (&live, warm) |*item, count| item.* = try allocator.alloc(u8, count * page_size);
            large_addresses = .{ live[0].?.ptr, live[1].?.ptr };
            for (&live) |*item| {
                allocator.free(item.*.?);
                item.* = null;
            }
        }
        try std.testing.expectEqual(64, handle.direct.state.lease_pages);
        try std.testing.expectEqual(320, handle.direct.cache.retained_pages);

        for (&live, changed) |*item, count| item.* = try allocator.alloc(u8, count * page_size);
        try std.testing.expectEqual(null, handle.direct.cache.heads[7]);
        for (&live, changed) |*item, count| {
            const memory = item.*.?;
            if (count == 144) try std.testing.expectEqual(large_addresses[0], memory.ptr);
            if (count == 160) try std.testing.expectEqual(large_addresses[1], memory.ptr);
            allocator.free(memory);
            item.* = null;
        }
        try std.testing.expectEqual(64, handle.direct.state.lease_pages);
        try std.testing.expectEqual(21, owner.shared_runs.groupForHandle(0).shards[0].page_budget);
        try std.testing.expectEqual(320, handle.direct.cache.retained_pages);
        try checkLiveModel(owner, &.{});
        try expectRecovered(owner);
        try std.testing.expectEqual(0, handle.direct.state.lease_pages);
        try std.testing.expectEqual(85, owner.shared_runs.groupForHandle(0).shards[0].page_budget);
    }
}

test "preferred ranges join whole cached runs while the provider is busy" {
    const handles = 12;
    const short_pages = 8;
    const large_pages = 3 * short_pages;
    const target_alignment: std.mem.Alignment = comptime .fromByteUnits(page_size);
    for ([_][2]usize{ .{ 400, 0 }, .{ 480, 32 } }) |config| {
        const width, const first = config;
        const heap = try TestHeap.create(width * handles, handles);
        defer heap.destroy();
        const owner = heap.owner;
        const handle = owner.thread(0);
        const allocator = handle.allocator();
        const base = @intFromPtr(owner.data.ptr);

        // Seed adjacent idle runs in both inventories and a live pin between them and a spare.
        for (0..3) |index| {
            const page = first + index * short_pages;
            const placed = owner.pool.acquireInWindow(
                base,
                short_pages,
                target_alignment,
                .{ .first = page, .end = page + short_pages },
                .direct,
            ).?;
            try std.testing.expectEqual(page, placed);
            const run = &owner.pool.pages[placed].direct_head;
            const retained = if (index == 1) owner.shared_runs.putHome(
                0,
                run,
                short_pages,
            ) else handle.direct.cache.put(run, short_pages, DirectCache.max_retained_pages);
            try std.testing.expect(retained);
        }
        const pinned_page = first + large_pages;
        _ = owner.pool.acquireInWindow(
            base,
            short_pages,
            target_alignment,
            .{ .first = pinned_page, .end = pinned_page + short_pages },
            .direct,
        ).?;
        const pin = owner.data[pinned_page * page_size ..][0 .. short_pages * page_size];
        @memset(pin, 0xa7);

        const spare_page = pinned_page + short_pages;
        _ = owner.pool.acquireInWindow(
            base,
            short_pages,
            target_alignment,
            .{ .first = spare_page, .end = spare_page + short_pages },
            .direct,
        ).?;
        try std.testing.expect(owner.shared_runs.putHome(
            0,
            &owner.pool.pages[spare_page].direct_head,
            short_pages,
        ));
        handle.direct.state.refill = .{ .pages = short_pages, .misses = 2, .carved = true };
        handle.direct.cache.recent_large_pages[0] = large_pages - DirectCache.max_run_pages;
        handle.direct.large_placement.window_starts[0] = @intCast(first + 1);

        const large = block: {
            try std.testing.expect(owner.pool.mutex.tryLock());
            defer owner.pool.mutex.unlock();
            {
                page_supply.lockInventory(&handle.direct.state.mutex);
                defer handle.direct.state.mutex.unlock();
                try std.testing.expectEqual(
                    null,
                    owner.shared_runs.takeJoinedWindow(
                        0,
                        &handle.direct.cache,
                        &owner.pool,
                        base,
                        large_pages + short_pages,
                        target_alignment,
                        owner.pool.preferredWindow(0).?,
                        first,
                    ),
                );
            }
            break :block try allocator.alignedAlloc(u8, target_alignment, large_pages * page_size);
        };
        try std.testing.expectEqual(base + first * page_size, @intFromPtr(large.ptr));
        @memset(large, 0x35);
        for (pin) |byte|
            try std.testing.expectEqual(0xa7, byte);
        try std.testing.expectEqual(short_pages * page_size, owner.snapshot().cached_direct_bytes);
        const spare = try allocator.alloc(u8, short_pages * page_size);
        try std.testing.expectEqual(base + spare_page * page_size, @intFromPtr(spare.ptr));
        allocator.free(spare);
        allocator.free(large);
        owner.free(pin);
        try expectRecovered(owner);
    }
}

test "a preferred home reuses and reshapes a large return while the provider is busy" {
    const handles = 12;
    const width = 400;
    const heap = try TestHeap.create(width * handles, handles);
    defer heap.destroy();
    const owner = heap.owner;
    const handle = owner.thread(0);
    const allocator = handle.allocator();

    const short_pages = DirectCache.max_run_pages;
    const short_length = short_pages * page_size;
    const local_runs = 13;
    const large_pages = 100;
    const large_length = large_pages * page_size;
    const home = &owner.shared_runs.groupForHandle(0).shards[0];
    var short: [local_runs + large_pages / short_pages]?[]u8 = @splat(null);
    defer for (short) |item| if (item) |bytes| allocator.free(bytes);
    for (short[0..local_runs]) |*item| item.* = try allocator.alloc(u8, short_length);
    for (short[0..local_runs]) |*item| {
        allocator.free(item.*.?);
        item.* = null;
    }

    allocator.free(try allocator.alloc(u8, large_length));
    const large = try allocator.alloc(u8, large_length);
    const address = @intFromPtr(large.ptr);

    {
        try std.testing.expect(owner.pool.mutex.tryLock());
        defer owner.pool.mutex.unlock();
        allocator.free(large);
        const before = owner.snapshot();
        try std.testing.expectEqual(
            (local_runs * short_pages + large_pages) * page_size,
            before.cached_direct_bytes,
        );
        try std.testing.expectEqual(0, before.pending_direct_bytes);
        try std.testing.expectEqual(large_pages, home.cache.retained_pages);

        const reused = try allocator.alloc(u8, large_length);
        allocator.free(reused);
        try std.testing.expectEqual(address, @intFromPtr(reused.ptr));
        try std.testing.expectEqual(large_pages, home.cache.retained_pages);
        try std.testing.expectEqual(short_pages, handle.direct.state.refill.pages);
        try std.testing.expect(handle.direct.state.refill.misses >= 2);

        for (&short, 0..) |*item, index| {
            const bytes = try allocator.alloc(u8, short_length);
            item.* = bytes;
            if (index >= local_runs) {
                const remaining = large_pages - (index - local_runs + 1) * short_pages;
                try std.testing.expectEqual(
                    address + remaining * page_size,
                    @intFromPtr(bytes.ptr),
                );
            }
            bytes[0] = @intCast(index);
            bytes[bytes.len - 1] = @intCast(index + 1);
        }
    }

    const remainder = large_pages % short_pages;
    try std.testing.expectEqual(null, home.cache.large);
    try std.testing.expectEqual(remainder, home.cache.retained_pages);
    {
        const tail = try allocator.alloc(u8, remainder * page_size);
        defer allocator.free(tail);
        try std.testing.expectEqual(address, @intFromPtr(tail.ptr));
        try std.testing.expectEqual(0, home.cache.retained_pages);
    }
    for (&short, 0..) |*item, index| {
        const bytes = item.*.?;
        try std.testing.expectEqual(index, bytes[0]);
        try std.testing.expectEqual(index + 1, bytes[bytes.len - 1]);
        allocator.free(bytes);
        item.* = null;
    }
    try expectRecovered(owner);
}

test "a preferred handle reshapes its local large return while the provider is busy" {
    const heap = try TestHeap.create(400 * 12, 12);
    defer heap.destroy();
    const owner = heap.owner;
    const handle = owner.thread(0);
    const allocator = handle.allocator();
    const short_pages = DirectCache.max_run_pages;
    const short_length = short_pages * page_size;
    const large_pages = 100;
    const large_length = large_pages * page_size;

    var short: [9]?[]u8 = @splat(null);
    defer for (short) |item| if (item) |bytes| allocator.free(bytes);
    for (short[0..8]) |*item| item.* = try allocator.alloc(u8, short_length);
    for (short[0..8]) |*item| {
        allocator.free(item.*.?);
        item.* = null;
    }

    allocator.free(try allocator.alloc(u8, large_length));
    const large = try allocator.alloc(u8, large_length);
    const address = @intFromPtr(large.ptr);
    allocator.free(large);
    try std.testing.expectEqual(large_pages, handle.direct.cache.large.?.page_count);
    try std.testing.expectEqual(short_pages, handle.direct.state.refill.pages);
    try std.testing.expect(handle.direct.state.refill.misses >= 2);

    {
        try std.testing.expect(owner.pool.mutex.tryLock());
        defer owner.pool.mutex.unlock();
        for (&short) |*item| item.* = try allocator.alloc(u8, short_length);
    }
    const remaining = large_pages - short_pages;
    try std.testing.expectEqual(address + remaining * page_size, @intFromPtr(short[8].?.ptr));
    try std.testing.expectEqual(remaining, handle.direct.cache.large.?.page_count);
    try std.testing.expectEqual(remaining * page_size, owner.snapshot().cached_direct_bytes);
    for (&short) |*item| {
        allocator.free(item.*.?);
        item.* = null;
    }
    const whole = try owner.thread(1).allocator().alloc(u8, owner.data.len);
    owner.free(whole);
    try expectRecovered(owner);
}

test "contended large returns clear the live charge and recover under allocation or flush" {
    const heap = try TestHeap.create(256, 2);
    defer heap.destroy();
    const owner = heap.owner;
    const allocator = owner.thread(0).allocator();
    const length = 100 * page_size;

    for ([_]bool{ false, true }) |flush| {
        const memory = try allocator.alloc(u8, length);
        const run = page_supply.locate(owner, memory).direct;
        if (!owner.pool.mutex.tryLock()) unreachable;
        deferDirectReturn(owner, run, run.page_count);
        owner.pool.mutex.unlock();
        const pending = owner.snapshot();
        try std.testing.expectEqual(0, pending.direct_allocations);
        try std.testing.expectEqual(0, pending.direct_charged_bytes);
        try std.testing.expectEqual(length, pending.pending_direct_bytes);
        try checkLiveModel(owner, &.{});

        if (flush) {
            owner.thread(1).flush();
        } else {
            const whole = try allocator.alloc(u8, owner.data.len);
            owner.free(whole);
        }
        try std.testing.expectEqual(0, owner.snapshot().pending_direct_bytes);
        try expectRecovered(owner);
    }
}

test "short overflow shares the local allowance and leaves compatible large runs reusable" {
    const heap = try TestHeap.create(4096, 2);
    defer heap.destroy();
    const owner = heap.owner;
    const handle = owner.thread(0);
    const allocator = handle.allocator();
    const cache = &handle.direct.cache;
    const combined = DirectCache.combined_budget;
    const group = owner.shared_runs.groupForHandle(handle.index);
    const short_pages = DirectCache.max_run_pages;
    const short_size = short_pages * page_size;
    const larger_size = 128 * page_size;
    var larger: [3][]u8 = undefined;
    for (&larger) |*item| item.* = try allocator.alloc(u8, larger_size);

    const home_pages = group.page_budget;
    const short = try std.testing.allocator.alloc([]u8, (combined + home_pages) / short_pages);
    defer std.testing.allocator.free(short);
    for (short) |*item| item.* = try allocator.alloc(u8, short_size);
    for (short) |item|
        allocator.free(item);
    try std.testing.expectEqual(combined, cache.retained_pages);

    // A recurring larger run cannot exceed the combined cap. It can publish while busy.
    allocator.free(larger[0]);
    {
        try std.testing.expect(page_supply.tryLockProvider(owner));
        defer owner.pool.mutex.unlock();
        allocator.free(larger[1]);
    }
    try std.testing.expectEqual(larger_size, owner.snapshot().pending_direct_bytes);
    try std.testing.expectEqual(combined, cache.retained_pages);
    try std.testing.expectEqual(null, cache.large);

    // Use some short inventory, then return a larger run into the newly available space.
    var short_live: [larger_size / short_size][]u8 = undefined;
    for (&short_live) |*item| item.* = try allocator.alloc(u8, short_size);
    const expected = @intFromPtr(larger[2].ptr);
    allocator.free(larger[2]);
    const reused = try allocator.alloc(u8, larger_size);
    try std.testing.expectEqual(expected, @intFromPtr(reused.ptr));
    allocator.free(reused);
    for (short_live) |item|
        allocator.free(item);

    // A larger return ends further short borrowing even when combined capacity remains.
    const next_short = try allocator.alloc(u8, short_size);
    const retained = cache.retained_pages;
    allocator.free(next_short);
    try std.testing.expectEqual(retained, cache.retained_pages);
    try checkLiveModel(owner, &.{});
    try expectRecovered(owner);
}

test "large returns rejected by a full short cache queue when the provider is busy" {
    const heap = try TestHeap.create(768, 2);
    defer heap.destroy();
    const owner = heap.owner;
    const handle = owner.thread(0);
    const allocator = handle.allocator();
    const short_cache = DirectCache.max_retained_pages * page_size;
    const short_length = DirectCache.max_run_pages * page_size;
    const requests: [short_cache / short_length]Thread.BatchRequest = @splat(.{
        .length = short_length,
        .alignment = .@"1",
    });
    var short: [requests.len][]u8 = undefined;
    const length = 100 * page_size;

    for ([_]bool{ false, true }) |flush| {
        try handle.allocBatch(&requests, &short);
        handle.freeBatch(&short);
        try std.testing.expectEqual(short_cache, handle.direct.cache.retained_pages * page_size);
        const cached = owner.snapshot().cached_direct_bytes;
        allocator.free(try allocator.alloc(u8, length));
        const memory = try allocator.alloc(u8, length);
        {
            try std.testing.expect(owner.pool.mutex.tryLock());
            defer owner.pool.mutex.unlock();
            allocator.free(memory);
        }
        const snapshot_after_return = owner.snapshot();
        try std.testing.expectEqual(cached, snapshot_after_return.cached_direct_bytes);
        try std.testing.expectEqual(length, snapshot_after_return.pending_direct_bytes);
        try std.testing.expectEqual(0, snapshot_after_return.direct_allocations);
        try checkLiveModel(owner, &.{});

        if (flush) {
            handle.flush();
        } else {
            const whole = try owner.thread(1).allocator().alloc(u8, owner.data.len);
            owner.free(whole);
        }
        try expectRecovered(owner);
    }
}

test "alternating oversized sizes recover their own free extent before borrowing a peer cache" {
    const heap = try TestHeap.create(8192, 4);
    defer heap.destroy();
    const owner = heap.owner;
    const worker = owner.thread(0).allocator();
    const peer = owner.thread(1).allocator();
    const byte_count = 640 * page_size;
    const alignment: std.mem.Alignment = .fromByteUnits(16 * page_size);
    {
        const first = worker.rawAlloc(byte_count, alignment, 0).?;
        const second = peer.rawAlloc(byte_count, alignment, 0).?;

        // The same handle records a different size while the first allocation is still live.
        const alternate_size = 384 * page_size;
        const alternate = worker.rawAlloc(alternate_size, alignment, 0).?[0..alternate_size];
        defer worker.rawFree(alternate, alignment, 0);
        alternate[0] = 0x54;
        alternate[alternate.len - 1] = 0x26;
        peer.rawFree(second[0..byte_count], alignment, 0);
        worker.rawFree(first[0..byte_count], alignment, 0);
        try std.testing.expectEqual(byte_count, owner.snapshot().cached_direct_bytes);

        const reused = worker.rawAlloc(byte_count, alignment, 0).?;
        const memory = reused[0..byte_count];
        defer worker.rawFree(memory, alignment, 0);
        try std.testing.expectEqual(first, reused);
        try std.testing.expectEqual(byte_count, owner.snapshot().cached_direct_bytes);
        memory[0] = 0x41;
        memory[memory.len - 1] = 0x63;

        // The remembered extent is live on the next request from the same handle.
        const borrowed = worker.rawAlloc(byte_count, alignment, 0).?;
        defer worker.rawFree(borrowed[0..byte_count], alignment, 0);
        try std.testing.expectEqual(second, borrowed);
        try std.testing.expectEqual(0x41, memory[0]);
        try std.testing.expectEqual(0x63, memory[memory.len - 1]);
        try std.testing.expectEqual(0x54, alternate[0]);
        try std.testing.expectEqual(0x26, alternate[alternate.len - 1]);
    }
    try expectRecovered(owner);
}
