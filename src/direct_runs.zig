//! Direct-run inventories within one page-backed arena.
//!
//! A handle keeps exact-width short bins and a small number of larger extents. Shared groups fund
//! the home shards and optional spare slots. A cached extent retains its page-map head until a
//! cache takes the run for reuse or releases it to the provider.

const std = @import("std");
const PagePool = @import("PagePool.zig");
const Page = PagePool.Page;
const DirectRun = PagePool.DirectRun;
const DirectReturns = PagePool.DirectReturns;
const DirectReturnChunk = PagePool.DirectReturnChunk;
const OrderedDirectReturns = PagePool.OrderedDirectReturns;
const Window = PagePool.Window;
const page_size = PagePool.page_size;

// Limit the per-handle range so a cache can mark the whole window on the stack when reclaiming.
const max_preferred_window_pages = 3 * DirectCache.max_retained_pages;

/// The preferred range can fund a large run that the handle or its home can carve for short reuse.
pub fn canCarvePreferredLargeRun(pool: *const PagePool) bool {
    const minimum = DirectCache.separate_large_budget + 2 * DirectCache.max_run_pages;
    return pool.preferred_pages >= minimum;
}

/// The preferred range can fund joining cached runs across the handle and its home shard.
pub fn canJoinPreferredLargeRuns(pool: *const PagePool) bool {
    return pool.preferred_pages >= DirectCache.max_retained_pages + SharedRuns.funded_home_limit;
}

/// Page runs retained under an inventory guard. Cached runs can be split or joined while the cache
/// owns their original page-map entries.
pub const DirectCache = struct {
    pub const max_run_pages = PagePool.max_short_direct_pages;
    pub const max_retained_pages = PagePool.max_cacheable_direct_pages;

    retained_pages: usize = 0,
    heads: [max_run_pages]?*DirectRun = @splat(null),
    // At most two large runs use the same inventory link as the smaller bins.
    large: ?*DirectRun = null,
    // Counts above the bin limit fit as excess pages. Zero marks an unused entry.
    recent_large_pages: [2]u8 = @splat(0),
    second_slot_wait: u8 = 0,
    // Larger runs have a distinct limit on heaps that can fund both inventories.
    separates_large_runs: bool = false,
    separate_large_pages: u16 = 0,

    pub const separate_large_budget = max_retained_pages + SharedRuns.max_lease_pages;
    pub const combined_budget = max_retained_pages + separate_large_budget;
    const retry_second_slot_after = 16;

    /// Find the history slot for the given large page count.
    pub fn recentLargeSizeIndex(self: *const DirectCache, count: usize) ?usize {
        std.debug.assert(count > max_run_pages);
        const excess = count - max_run_pages;
        if (excess == self.recent_large_pages[0]) return 0;
        if (excess == self.recent_large_pages[1]) return 1;
        return null;
    }

    pub fn takeLarge(self: *DirectCache, count: usize, alignment: std.mem.Alignment) ?[*]u8 {
        var link = &self.large;
        while (link.*) |run| {
            if (count == run.page_count and alignment.check(run.address)) {
                return self.takeLargeAt(link, run);
            }
            link = &run.next;
        }
        return null;
    }

    inline fn takeLargeAt(self: *DirectCache, link: *?*DirectRun, run: *DirectRun) [*]u8 {
        const next = run.next;
        link.* = next;
        if (next != null) run.next = null;
        self.retained_pages -= run.page_count;
        self.separate_large_pages -|= @intCast(run.page_count);
        return @ptrFromInt(run.address);
    }

    /// Detaches one run of a different size, taking from the largest eligible bin.
    pub fn removeOtherSmall(self: *DirectCache, count: usize) ?*DirectRun {
        var index = self.heads.len;
        while (index != 0) {
            index -= 1;
            if (index + 1 == count) continue;
            const run = self.heads[index] orelse continue;
            self.heads[index] = run.next;
            self.retained_pages -= run.page_count;
            return run;
        }
        return null;
    }

    /// Detach the last large run. Removing the second of a pair delays the next second-slot
    /// admission.
    pub fn removeLastLarge(self: *DirectCache) ?*DirectRun {
        const first = self.large orelse return null;
        const run = first.next orelse first;
        if (run == first) {
            self.large = null;
        } else {
            first.next = null;
            // Give small returns room before probing whether another large run still fits.
            self.second_slot_wait = retry_second_slot_after;
        }
        self.retained_pages -= run.page_count;
        self.separate_large_pages -|= @intCast(run.page_count);
        return run;
    }

    pub const LargeAdmission = enum { retained, declined, over_budget };

    pub fn putLarge(self: *DirectCache, run: *DirectRun, count: usize) LargeAdmission {
        std.debug.assert(count > max_run_pages and count <= max_retained_pages);
        std.debug.assert(count == run.page_count);
        const excess_pages: u8 = @intCast(count - max_run_pages);
        const previous = self.recent_large_pages;
        const repeated = excess_pages == previous[0] or excess_pages == previous[1];
        if (excess_pages != previous[0]) self.recent_large_pages = .{ excess_pages, previous[0] };

        if (!repeated) return .declined;
        const retained = self.retained_pages + count;
        if (self.separates_large_runs) {
            if (self.separate_large_pages + count > separate_large_budget or retained >
                combined_budget) return .over_budget;
            if (!self.appendLarge(run, retained)) return .declined;
            self.separate_large_pages += @intCast(count);
            return .retained;
        }
        if (retained > max_retained_pages) return .over_budget;
        return if (self.appendLarge(run, retained)) .retained else .declined;
    }

    /// Reconsider a repeated return that exceeded the combined local budget. The caller holds the
    /// direct guard. While a second-slot pause is active, qualifying returns advance the pause
    /// without attempting a second-slot loan.
    pub fn putLargeWithLease(
        self: *DirectCache,
        run: *DirectRun,
        count: usize,
        lease: SharedRuns.LargeLease,
    ) bool {
        const retained = self.retained_pages + count;
        std.debug.assert(!self.separates_large_runs and retained > max_retained_pages);
        const excess = retained - max_retained_pages;
        const first = self.large orelse {
            if (!lease.lendsWindowPages() or !lease.claimForCachedRuns(excess, count)) return false;
            return self.appendLarge(run, retained);
        };
        if (first.next != null) return false;
        // Ordinary loans must fit after evicting either large run.
        if (@min(
            first.page_count,
            count,
        ) < excess + max_run_pages and !lease.lendsWindowPages()) return false;
        const pair_pages = first.page_count + count;
        if (self.second_slot_wait == 0) {
            if (!lease.claimForCachedRuns(excess, pair_pages)) return false;
        } else if (!lease.shared.groupForHandle(lease.handle_index).lends_for_mixed_runs) {
            const limit: usize = if (pair_pages > max_retained_pages) SharedRuns
                .max_lease_pages else max_run_pages;
            if (excess > limit) return false;
        }
        return self.appendLarge(run, retained);
    }

    /// Reserve room for a short return alongside a large pair after the ordinary combined budget
    /// refused it. The caller holds the direct guard.
    pub fn putSmallWithLease(
        self: *DirectCache,
        run: *DirectRun,
        count: usize,
        lease: SharedRuns.LargeLease,
    ) bool {
        const first = self.large orelse return false;
        const second = first.next orelse return false;
        const retained = self.retained_pages + count;
        std.debug.assert(!self.separates_large_runs and retained > max_retained_pages);
        const excess = retained - max_retained_pages;
        const pair = first.page_count + second.page_count;
        if (retained - pair > max_retained_pages) return false;
        if (@min(
            first.page_count,
            second.page_count,
        ) < excess + max_run_pages and !lease.lendsWindowPages()) return false;
        if (!lease.claimForCachedRuns(excess, pair)) return false;
        return self.put(run, count, retained);
    }

    fn appendLarge(self: *DirectCache, run: *DirectRun, retained: usize) bool {
        std.debug.assert(run.next == null);
        if (self.large) |first| {
            if (first.next != null) return false;
            if (self.second_slot_wait != 0) {
                self.second_slot_wait -= 1;
                return false;
            }
            first.next = run;
        } else {
            self.large = run;
        }
        self.retained_pages = retained;
        return true;
    }

    pub fn take(self: *DirectCache, count: usize, alignment: std.mem.Alignment) ?[*]u8 {
        std.debug.assert(count != 0);
        if (count > max_run_pages) return null;
        const mask = alignment.toByteUnits() - 1;
        var link = &self.heads[count - 1];
        while (link.*) |node| {
            if (node.address & mask == 0) {
                link.* = node.next;
                self.retained_pages -= count;
                return @ptrFromInt(node.address);
            }
            link = &node.next;
        }
        return null;
    }

    /// With the direct guard held, take one exact run for each count in the upper half of the short
    /// bins. The caller supplies the total page count and one address slot per count. A miss leaves
    /// the cache unchanged. Only a successful call supplies usable addresses.
    pub inline fn takeExactShortBatch(
        self: *DirectCache,
        counts: []const u8,
        total: usize,
        addresses: [][*]u8,
    ) bool {
        const first_bin = max_run_pages / 2;
        std.debug.assert(self.retained_pages >= total);
        var heads = self.heads[first_bin..].*;
        for (counts, addresses) |count, *address| {
            std.debug.assert(count > first_bin and count <= max_run_pages);
            const head = &heads[count - first_bin - 1];
            const run = head.* orelse return false;
            head.* = run.next;
            address.* = @ptrFromInt(run.address);
        }
        self.heads[first_bin..].* = heads;
        self.retained_pages -= total;
        return true;
    }

    pub inline fn put(self: *DirectCache, run: *DirectRun, count: usize, page_budget: usize) bool {
        std.debug.assert(count != 0);
        std.debug.assert(count == run.page_count);
        if (count > max_run_pages) return false;
        const retained = self.retained_pages + count;
        if (retained > page_budget) return false;
        self.prepend(run, run, count, retained);
        return true;
    }

    pub inline fn localBudget(self: *const DirectCache) usize {
        return max_retained_pages + @as(usize, self.separate_large_pages);
    }

    /// With the direct guard held, retain the prefix of the list that fits the local budget and
    /// return its length. Every run has the same positive short width and links to its predecessor
    /// in the slice. The caller still owns the unretained suffix.
    pub inline fn putRunList(self: *DirectCache, runs: []const *DirectRun, pages: usize) usize {
        const room = self.localBudget() -| self.retained_pages;
        const total = pages * runs.len;
        const count = if (total <= room) runs.len else room / pages;
        if (count != 0) self.prepend(
            runs[count - 1],
            runs[0],
            pages,
            self.retained_pages + count * pages,
        );
        return count;
    }

    inline fn prepend(
        self: *DirectCache,
        first: *DirectRun,
        last: *DirectRun,
        pages: usize,
        retained: usize,
    ) void {
        const head = &self.heads[pages - 1];
        last.next = head.*;
        head.* = first;
        self.retained_pages = retained;
    }

    /// Probe the last cached large run. Carve its high end only if the whole run lies in the
    /// window. The cache guard owns its map entries. Bin or publish a short remainder.
    pub fn takeShortFromLarge(
        self: *DirectCache,
        pool: *PagePool,
        base: usize,
        count: usize,
        window: Window,
        budget: usize,
    ) ?[*]u8 {
        std.debug.assert(count != 0 and count <= max_run_pages and !self.separates_large_runs);
        const first = self.large orelse return null;
        const slot = if (first.next == null) &self.large else &first.next;
        const run = slot.*.?;
        const start = (run.address - base) / page_size;
        if (!window.contains(start, run.page_count)) return null;

        std.debug.assert(run.page_count > max_run_pages and run.next == null);
        const remaining = run.page_count - count;
        const address = run.address + remaining * page_size;
        pool.pages[start + remaining] = .{
            .direct_head = .{ .page_count = count, .address = address },
        };
        run.page_count = remaining;
        self.retained_pages -= count;

        if (remaining <= max_run_pages) {
            slot.* = null;
            self.retained_pages -= remaining;
            if (!self.put(run, remaining, budget)) pool.returned_direct.push(run);
        }
        return @ptrFromInt(address);
    }

    // Both caches own the pages they contribute. The free list cannot already contain any of these
    // pages. Search full run boundaries, then change only the selected map entries.
    fn joinCachedRuns(
        self: *DirectCache,
        other: ?*DirectCache,
        pool: *PagePool,
        base: usize,
        count: usize,
        alignment: std.mem.Alignment,
        window: Window,
        offset: usize,
    ) ?[*]u8 {
        if (self.retained_pages + (if (other) |cache| cache.retained_pages else 0) < count)
            return null;
        const first = window.first + offset;
        if (!window.contains(first, count)) return null;
        const address = base + first * page_size;
        if (!alignment.check(address)) return null;
        const range: Window = .{ .first = first, .end = first + count };
        const cached = self.pagesInWindow(
            base,
            range,
        ) + (if (other) |cache| cache.pagesInWindow(base, range) else 0);
        if (cached != count) return null;
        const removed = self.retireWindow(
            base,
            range,
            .join,
            pool,
        ) + (if (other) |cache| cache.retireWindow(base, range, .join, pool) else 0);
        std.debug.assert(removed == count);
        pool.pages[first] = .{ .direct_head = .{ .page_count = count, .address = address } };
        return @ptrFromInt(address);
    }

    // These extents are disjoint. If whole contained runs count to the range's length, they cover
    // the range exactly. Live pages, gaps and partly overlapping runs contribute nothing.
    fn pagesInWindow(self: *const DirectCache, base: usize, window: Window) usize {
        var count: usize = 0;
        for (self.heads) |head| count += pagesFromList(head, base, window);
        return count + pagesFromList(self.large, base, window);
    }

    fn pagesFromList(head: ?*DirectRun, base: usize, window: Window) usize {
        var count: usize = 0;
        var next = head;
        while (next) |run| : (next = run.next) {
            const first = (run.address - base) / page_size;
            if (window.contains(first, run.page_count)) count += run.page_count;
        }
        return count;
    }

    /// Try a maximum-size short run around the head of each near-size bin. The caller holds both
    /// guards. Each bounded window can recover an idle run together with adjacent pages.
    pub fn recoverFullShortRun(self: *DirectCache, pool: *PagePool, base: usize) ?usize {
        var width: usize = max_run_pages - 1;
        while (width > max_run_pages / 2) : (width -= 1) {
            const run = self.heads[width - 1] orelse continue;
            const start = (run.address - base) / page_size;
            const end = start + width;
            if (start + max_run_pages <= pool.pages.len) {
                const window: Window = .{ .first = start, .end = start + max_run_pages };
                if (self.reclaimWindow(
                    null,
                    pool,
                    base,
                    max_run_pages,
                    .fromByteUnits(page_size),
                    window,
                )) |first| return first;
            }
            if (end >= max_run_pages) {
                const window: Window = .{ .first = end - max_run_pages, .end = end };
                if (self.reclaimWindow(
                    null,
                    pool,
                    base,
                    max_run_pages,
                    .fromByteUnits(page_size),
                    window,
                )) |first| return first;
            }
        }
        return null;
    }

    /// Find an aligned fit using free pages and cached runs with the provider and cache guards
    /// held. Release whole runs that intersect that fit, then apply normal placement across the
    /// original window. Coalescing can make a different start available inside the window.
    fn reclaimWindow(
        self: *DirectCache,
        extra: ?*DirectCache,
        pool: *PagePool,
        base: usize,
        count: usize,
        alignment: std.mem.Alignment,
        window: Window,
    ) ?usize {
        var scratch: [max_preferred_window_pages]bool = undefined;
        const ready = scratch[0 .. window.end - window.first];
        @memset(ready, false);
        var head = pool.free_head;
        while (head) |start| {
            if (start >= window.end) break;
            const node = pool.pages[start].free_head;
            markWindow(ready, window.first, start, start + node.page_count);
            head = node.next;
        }
        for (self.heads) |list|
            markReadyList(list, ready, base, window.first);
        markReadyList(self.large, ready, base, window.first);
        if (extra) |shared| {
            for (shared.heads) |list|
                markReadyList(list, ready, base, window.first);
            markReadyList(shared.large, ready, base, window.first);
        }
        const step = @max(1, alignment.toByteUnits() / page_size);
        const offset = (0 -% (base / page_size + window.first)) & (step - 1);
        var cursor = offset;
        while (cursor <= ready.len and count <= ready.len - cursor) {
            if (std.mem.indexOfScalar(bool, ready[cursor..][0..count], false)) |index| {
                cursor += (index + step) & ~(step - 1);
            } else {
                const start = window.first + cursor;
                const range: Window = .{ .first = start, .end = start + count };
                _ = self.retireWindow(base, range, .release, pool);
                if (extra) |shared| _ = shared.retireWindow(base, range, .release, pool);
                return pool.acquireInWindow(base, count, alignment, window, .direct).?;
            }
        }
        return null;
    }

    fn markWindow(ready: []bool, first: usize, start: usize, end: usize) void {
        const from = @max(start, first);
        const limit = @min(end, first + ready.len);
        if (from < limit) @memset(ready[from - first .. limit - first], true);
    }

    fn markReadyList(head: ?*DirectRun, ready: []bool, base: usize, first: usize) void {
        var next = head;
        while (next) |run| : (next = run.next) {
            const page = (run.address - base) / page_size;
            markWindow(ready, first, page, page + run.page_count);
        }
    }

    const Retirement = enum {
        /// Give whole overlapping runs to the free list under the provider guard.
        release,
        /// Clear the heads of whole runs contained in the joining range.
        join,
        /// Transfer whole overlapping runs to the caller's return list.
        detach,

        fn Destination(comptime action: Retirement) type {
            return switch (action) {
                .release, .join => *PagePool,
                .detach => *DirectReturns,
            };
        }
    };

    // Every participating cache is held. Release and join count the full removed runs. Detach
    // counts only their overlap with range, which is the coverage the caller can use.
    fn retireWindow(
        self: *DirectCache,
        base: usize,
        range: Window,
        comptime action: Retirement,
        destination: action.Destination(),
    ) usize {
        var pages: usize = 0;
        for (&self.heads) |*head| {
            pages += self.retireOverlapping(head, base, range, false, action, destination);
        }
        pages += self.retireOverlapping(&self.large, base, range, true, action, destination);
        return pages;
    }

    fn retireOverlapping(
        self: *DirectCache,
        head: *?*DirectRun,
        base: usize,
        range: Window,
        comptime large: bool,
        comptime action: Retirement,
        destination: action.Destination(),
    ) usize {
        var link = head;
        var pages: usize = 0;
        while (link.*) |run| {
            const start = (run.address - base) / page_size;
            const count = run.page_count;
            if (start >= range.end or start + count <= range.first) {
                link = &run.next;
                continue;
            }
            link.* = run.next;
            self.retained_pages -= count;
            if (large) self.separate_large_pages -|= @intCast(count);
            switch (action) {
                .release => destination.release(start, count),
                .join => {
                    std.debug.assert(range.contains(start, count));
                    destination.pages[start] = .interior;
                },
                .detach => destination.prepend(run),
            }
            pages += if (action == .detach) range.overlap(start, count) else count;
        }
        return pages;
    }

    /// Detaches overlapping runs under the inventory guard and counts the pages inside range.
    pub fn detachWindowReturns(
        self: *DirectCache,
        base: usize,
        range: Window,
        returns: *DirectReturns,
    ) usize {
        if (self.retained_pages == 0) return 0;
        const pages = self.retireWindow(base, range, .detach, returns);
        if (self.retained_pages == 0) self.second_slot_wait = 0;
        return pages;
    }

    /// Publishes all retained runs under the inventory guard. The return stack owns each node after
    /// publication. The cache retains its recent large size history for later admission.
    pub fn publishReturns(self: *DirectCache, pool: *PagePool) void {
        if (self.retained_pages == 0) return;
        var first: ?*DirectRun = null;
        var last: ?*DirectRun = null;
        for (self.heads ++ [_]?*DirectRun{self.large}) |head| {
            const run = head orelse continue;
            var end = run;
            while (end.next) |next| end = next;
            end.next = first;
            first = run;
            if (last == null) last = end;
        }
        self.heads = @splat(null);
        self.large = null;
        self.retained_pages = 0;
        self.separate_large_pages = 0;
        self.second_slot_wait = 0;
        pool.returned_direct.pushBatch(first.?, last.?);
    }

    /// Moves every run back to the provider with both guards held. Keep the recent large size
    /// history for later admission.
    pub fn drain(self: *DirectCache, pool: *PagePool, base: usize) void {
        var batch: DirectReturnChunk = .{};
        for (&self.heads) |*head| {
            const list = head.*;
            head.* = null;
            batch.addList(pool, base, list);
        }
        const large = self.large;
        self.large = null;
        batch.addList(pool, base, large);
        batch.release(pool, base);
        self.retained_pages = 0;
        self.separate_large_pages = 0;
        self.second_slot_wait = 0;
    }

    pub fn runCount(self: *const DirectCache) usize {
        var count: usize = 0;
        var large = self.large;
        while (large) |run| : (large = run.next) count += 1;
        for (self.heads) |head| {
            var cursor = head;
            while (cursor) |node| : (cursor = node.next) count += 1;
        }
        return count;
    }
};

/// A handle uses a home shard in one of four groups. Each group divides its ordinary 256-page
/// budget among up to three homes. Handles beyond the first 12 share those homes. Backing can fund
/// additional capacity for a home or a spare large slot. Recovery takes the provider guard before
/// taking a shard guard. Each operation takes at most one shard guard at a time.
pub const SharedRuns = struct {
    const group_count = 4;
    const max_members = 3;
    pub const max_lease_pages = DirectCache.max_retained_pages / 4;
    pub const min_shard_pages = DirectCache.max_run_pages;
    const ordinary_shard_pages = 2 * min_shard_pages;
    const funded_home_limit = DirectCache.max_retained_pages / 2;
    const funded_mixed_loan = funded_home_limit - ordinary_shard_pages;
    const min_funded_home_reserve = (min_shard_pages + max_members - 1) / max_members;
    pub const shared_large_pages = 3 * DirectCache.max_retained_pages / 4;
    const dedicated_growth_pages = 8 * DirectCache.max_retained_pages;

    groups: [group_count]Group = @splat(.{}),

    /// The setup result keeps funding and placement decisions together until the owner installs the
    /// caches, provider range, and guard-local limits.
    pub const Setup = struct {
        inventory: SharedRuns,
        preferred_pages: u16,
        separate_large_runs: bool,
        prepare_short_hole_index: bool,
        detach_empty_spans: bool,
    };

    pub fn configure(handle_count: usize, data_pages: usize) Setup {
        std.debug.assert(handle_count != 0);
        const active_shards: usize = @min(handle_count, group_count * max_members);
        const active_groups: usize = @min(active_shards, group_count);
        // Each handle must have its own home, and backing must cover the local and group allowances
        // before this policy lets a handle hold more of its home budget locally.
        const room_for_mixed_runs = handle_count == active_shards and data_pages / DirectCache
            .max_retained_pages >= handle_count + active_groups;
        // Fund extra quota in full groups from spare backing and leave one short run's worth of
        // pages per group outside the cache budgets.
        const full_group_homes = (active_shards -| ((max_members - 1) * active_groups)) *
            max_members;
        const cache_pages = (active_shards + active_groups) * DirectCache.max_retained_pages;
        const supply_reserve = active_groups * min_shard_pages;
        const pages_after_group_allowances = data_pages -| active_groups * DirectCache
            .max_retained_pages;
        const separate_large = handle_count > 1 and pages_after_group_allowances / handle_count >=
            DirectCache.combined_budget;
        const can_fund_homes = full_group_homes != 0 and room_for_mixed_runs and !separate_large;
        const extra_home_pages = if (can_fund_homes) (data_pages -| (cache_pages +
            supply_reserve)) / full_group_homes else 0;
        // Fund the usual caches and leave a short run available per group before offering a spare
        // large slot. The spare takes storage from an otherwise inactive shard.
        const pages_per_group = DirectCache.max_retained_pages + shared_large_pages +
            min_shard_pages;
        const local_pages = data_pages -| @as(usize, active_groups) * pages_per_group;
        const offer_group_large = handle_count > group_count and handle_count <= group_count *
            (max_members - 1) and !separate_large and local_pages / handle_count >= DirectCache
            .max_retained_pages;
        const preferred = preferredPages(handle_count, data_pages, separate_large);
        // A preferred range can fund a larger home while leaving a small span and a short direct
        // extent available to the provider.
        const provider_reserve = 2 * min_shard_pages;
        const window_quota = @min(
            DirectCache.max_retained_pages,
            @as(usize, preferred) -| (DirectCache.max_retained_pages + provider_reserve),
        );
        const funded_quota = if (window_quota >= funded_home_limit + min_shard_pages)
            window_quota
        else
            0;
        const growth_budget = dedicatedGrowthBudget(handle_count, data_pages);
        var result: SharedRuns = .{};
        for (result.groups[0..active_groups], 0..) |*group, index| {
            const members = 1 + (active_shards - 1 - index) / group_count;
            group.shard_count = @intCast(members);
            const ordinary = DirectCache.max_retained_pages / members;
            const budget = if (members == max_members) @min(
                funded_home_limit,
                ordinary + extra_home_pages,
            ) else ordinary;
            group.page_budget = @intCast(@max(budget, funded_quota, growth_budget));
            group.lends_for_mixed_runs = room_for_mixed_runs;
            group.lends_window_pages = funded_quota > budget;
            for (group.shards[0..members]) |*shard| shard.page_budget = group.page_budget;
            if (offer_group_large) {
                group.spare = .group_large;
                group.shards[members].page_budget = shared_large_pages;
            } else if (index == 0 and growth_budget != 0) {
                group.spare = .heap_oversized;
                const oversized_budget = @min(growth_budget, data_pages / 8);
                std.debug.assert(oversized_budget > DirectCache.max_retained_pages);
                group.shards[members].page_budget = @intCast(oversized_budget);
            }
        }
        const ordered_oversized = result.hasOrderedOversizedSupply(data_pages);
        return .{
            .inventory = result,
            .preferred_pages = preferred,
            .separate_large_runs = separate_large,
            // The same supply profile funds these policies. The provider owns indexing and the
            // allocator owns whether a last return can detach its empty descriptor.
            .prepare_short_hole_index = ordered_oversized,
            .detach_empty_spans = ordered_oversized,
        };
    }

    // A dedicated home can absorb a short growth wave while the arena still funds live data.
    fn dedicatedGrowthBudget(handle_count: usize, data_pages: usize) usize {
        if (handle_count <= 1 or handle_count > group_count) return 0;
        const share = data_pages / handle_count;
        if (share < dedicated_growth_pages) return 0;
        return @min(dedicated_growth_pages, share / 2);
    }

    fn preferredPages(handle_count: usize, data_pages: usize, separate: bool) u16 {
        // With a full group, several distinct homes contend for space to retain large and short
        // runs. Give each a placement preference when its share can fit a large working set.
        if (separate or handle_count <= group_count * (max_members - 1) or handle_count >
            group_count * max_members) return 0;
        const pages = data_pages / handle_count;
        if (pages < DirectCache.separate_large_budget or pages > max_preferred_window_pages)
            return 0;
        return @intCast(pages);
    }

    const Shard = struct {
        cache: DirectCache = .{},
        mutex: std.atomic.Mutex = .unlocked,
        nonempty: std.atomic.Value(bool) = .init(false),
        page_budget: u16 = 0,
        // Keep live fields in different shards at least one cache line apart.
        _: [std.atomic.cache_line]u8 = undefined,

        fn lock(self: *Shard) void {
            while (!self.mutex.tryLock()) {
                while (@atomicLoad(std.atomic.Mutex, &self.mutex, .monotonic) == .locked) {
                    std.atomic.spinLoopHint();
                }
            }
        }

        /// A fast hint. A racing publisher or consumer can change the answer.
        pub fn hasRuns(self: *const Shard) bool {
            return self.nonempty.load(.acquire);
        }

        fn take(self: *Shard, count: usize, alignment: std.mem.Alignment) ?[*]u8 {
            if (!self.hasRuns()) return null;
            self.lock();
            defer self.mutex.unlock();
            const result = self.cache.take(count, alignment) orelse return null;
            if (self.cache.retained_pages == 0) self.nonempty.store(false, .release);
            return result;
        }

        fn put(self: *Shard, run: *DirectRun, count: usize) bool {
            self.lock();
            defer self.mutex.unlock();
            const was_empty = self.cache.retained_pages == 0;
            // An expanded budget admits runs of nine to 16 pages. Runs of one to eight pages still
            // use the ordinary cap, which bounds the number of runs to retire under pressure.
            const budget = if (count > DirectCache.max_run_pages / 2) self.page_budget else @min(
                self.page_budget,
                DirectCache.max_retained_pages,
            );
            if (!self.cache.put(run, count, budget)) return false;
            if (was_empty) self.nonempty.store(true, .release);
            return true;
        }

        fn takeLarge(self: *Shard, count: usize, alignment: std.mem.Alignment) ?[*]u8 {
            if (!self.hasRuns() or !self.mutex.tryLock()) return null;
            defer self.mutex.unlock();
            const bytes = self.cache.takeLarge(count, alignment) orelse return null;
            if (self.cache.retained_pages == 0) self.nonempty.store(false, .release);
            return bytes;
        }

        // The spare slot owns one extent and has an immutable budget. Keep the larger of the two
        // extents since the provider would have more work to reconstruct it after a return.
        fn offerSpareExtent(self: *Shard, run: *DirectRun) ?*DirectRun {
            if (run.page_count > self.page_budget or !self.mutex.tryLock()) return run;
            defer self.mutex.unlock();
            const cached = self.cache.large;
            std.debug.assert(
                self.cache.retained_pages == if (cached) |prior| prior.page_count else 0,
            );
            if (cached) |prior| {
                std.debug.assert(prior.next == null);
                if (prior.page_count >= run.page_count) return run;
            }
            std.debug.assert(run.next == null);
            self.cache.large = run;
            self.cache.retained_pages = run.page_count;
            self.nonempty.store(true, .release);
            return cached;
        }

        /// Enter with the provider mutex held. Concurrent publishers may leave later work.
        pub fn drain(self: *Shard, pool: *PagePool, base: usize) bool {
            var detached = self.detach() orelse return false;
            detached.drain(pool, base);
            return true;
        }

        fn detach(self: *Shard) ?DirectCache {
            if (!self.hasRuns()) return null;
            self.lock();
            defer self.mutex.unlock();
            if (self.cache.retained_pages == 0) return null;
            const detached = self.cache;
            self.cache = .{};
            self.nonempty.store(false, .release);
            return detached;
        }
    };

    /// An active loan lowers the home shard's page budget by the number of pages borrowed. Only one
    /// handle can hold that shard's debit. The direct guard protects the handle's count and the
    /// home shard guard protects its budget. Repayment restores the budget and zeros the count.
    pub const LargeLease = struct {
        shared: *SharedRuns,
        handle_index: usize,
        borrowed_pages: *u8,

        pub fn lendsWindowPages(self: LargeLease) bool {
            return self.shared.groupForHandle(self.handle_index).lends_window_pages;
        }

        // One large run or a pair can use the large-run allowance. Mixed and preferred-range loans
        // can fund additional short runs, subject to the home shard keeping its own reserve.
        fn claimForCachedRuns(self: LargeLease, needed: usize, large_pages: usize) bool {
            const large_shortage = large_pages -| DirectCache.max_retained_pages;
            std.debug.assert(needed >= large_shortage);
            const group = self.shared.groupForHandle(self.handle_index);
            if (large_shortage > max_lease_pages or large_shortage + ordinary_shard_pages > group
                .page_budget) return false;

            var minimum = group.mixedLoanReserve();
            if (!group.lends_for_mixed_runs) {
                if (needed > max_lease_pages or needed - large_shortage > DirectCache.max_run_pages)
                    return false;
                if (large_shortage != 0 and needed > large_shortage) minimum = min_shard_pages;
            }
            const held = self.borrowed_pages.*;
            if (needed <= held) return true;
            if (needed + minimum > group.page_budget) return false;
            const remaining: u16 = group.page_budget - @as(u16, @intCast(needed));
            const shard = &group.shards[homeIndex(self.handle_index)];
            if (!shard.mutex.tryLock()) return false;
            defer shard.mutex.unlock();
            if (shard.page_budget + held != group.page_budget or shard.cache.retained_pages >
                remaining) return false;
            shard.page_budget = remaining;
            self.borrowed_pages.* = @intCast(needed);
            return true;
        }

        /// Restore an outstanding loan after freeing its extra inventory. The direct guard is held.
        pub noinline fn release(self: LargeLease) void {
            const held = self.borrowed_pages.*;
            std.debug.assert(held != 0);
            const group = self.shared.groupForHandle(self.handle_index);
            const shard = &group.shards[homeIndex(self.handle_index)];
            shard.lock();
            defer shard.mutex.unlock();
            std.debug.assert(shard.page_budget + held == group.page_budget);
            shard.page_budget = group.page_budget;
            self.borrowed_pages.* = 0;
        }
    };

    const Spare = enum(u8) { none, group_large, heap_oversized };

    pub const Group = struct {
        shards: [max_members]Shard = @splat(.{}),
        shard_count: u8 = 0,
        page_budget: u16 = 0,
        // A dedicated home can lend more of its existing budget when the arena has room for each
        // handle's local cache and home shard.
        lends_for_mixed_runs: bool = false,
        // The preferred range funds a larger home. It can keep more old runs during a switch.
        lends_window_pages: bool = false,
        // A spare occupies the first unused shard. Its immutable budget pays for one extent and its
        // role determines which callers can use that extent.
        spare: Spare = .none,

        /// Home reserve in pages for a mixed-run loan. Ordinary and preferred-range homes reserve
        /// 32 pages. A funded full group can lend up to 96 pages while keeping at least its share
        /// of one short run.
        pub fn mixedLoanReserve(self: *const Group) usize {
            if (self.lends_window_pages) return ordinary_shard_pages;
            if (self.shard_count == max_members and self.page_budget >= funded_mixed_loan +
                min_funded_home_reserve) return self.page_budget - funded_mixed_loan;
            return ordinary_shard_pages;
        }

        /// Number of configured home and spare positions in `shards`.
        pub fn configuredShardCount(self: *const Group) usize {
            return @as(usize, self.shard_count) + @intFromBool(self.spare != .none);
        }

        fn take(self: *Group, home: usize, count: usize, alignment: std.mem.Alignment) ?[*]u8 {
            if (self.shards[home].take(count, alignment)) |bytes| return bytes;
            for (self.shards[0..self.shard_count], 0..) |*shard, index| {
                if (index == home) continue;
                if (shard.take(count, alignment)) |bytes| return bytes;
            }
            return null;
        }

        fn put(self: *Group, home: usize, run: *DirectRun, count: usize) bool {
            if (self.shards[home].put(run, count)) return true;
            for (self.shards[0..self.shard_count], 0..) |*shard, index| {
                if (index == home) continue;
                if (shard.put(run, count)) return true;
            }
            return false;
        }

        pub fn hasRuns(self: *const Group) bool {
            for (self.shards[0..self.configuredShardCount()]) |*shard| {
                if (shard.hasRuns()) return true;
            }
            return false;
        }

        /// Enters with the provider mutex held and detaches one member at a time.
        pub fn drain(self: *Group, pool: *PagePool, base: usize) bool {
            var released = false;
            for (self.shards[0..self.configuredShardCount()]) |*shard| {
                if (shard.drain(pool, base)) released = true;
            }
            return released;
        }
    };

    fn homeIndex(index: usize) usize {
        return (index / group_count) % max_members;
    }

    pub fn groupForHandle(self: *SharedRuns, index: usize) *Group {
        return &self.groups[index % group_count];
    }

    fn homeShard(self: *SharedRuns, index: usize) *Shard {
        return &self.groupForHandle(index).shards[homeIndex(index)];
    }

    pub fn takeHome(
        self: *SharedRuns,
        index: usize,
        count: usize,
        alignment: std.mem.Alignment,
    ) ?[*]u8 {
        return self.homeShard(index).take(count, alignment);
    }

    pub fn putHome(self: *SharedRuns, index: usize, run: *DirectRun, count: usize) bool {
        return self.homeShard(index).put(run, count);
    }

    pub fn takeHomeLarge(
        self: *SharedRuns,
        index: usize,
        count: usize,
        alignment: std.mem.Alignment,
    ) ?[*]u8 {
        return self.homeShard(index).takeLarge(count, alignment);
    }

    // Leave this exact, already-returned extent available for its next request or window
    // reclamation. The caller's direct guard protects the remaining range budget.
    pub fn offerHomeLarge(self: *SharedRuns, index: usize, run: *DirectRun, budget: usize) bool {
        const shard = self.homeShard(index);
        if (!shard.mutex.tryLock()) return false;
        defer shard.mutex.unlock();
        if (shard.cache.large != null or shard.cache.retained_pages + run.page_count > budget)
            return false;
        std.debug.assert(run.next == null);
        shard.cache.large = run;
        shard.cache.retained_pages += run.page_count;
        shard.nonempty.store(true, .release);
        return true;
    }

    pub fn takeFromHomeLarge(
        self: *SharedRuns,
        index: usize,
        pool: *PagePool,
        base: usize,
        count: usize,
        window: Window,
    ) ?[*]u8 {
        const shard = self.homeShard(index);
        if (!shard.hasRuns() or !shard.mutex.tryLock()) return null;
        defer shard.mutex.unlock();
        const cache = &shard.cache;
        const bytes = cache.takeShortFromLarge(pool, base, count, window, shard.page_budget);
        if (cache.retained_pages == 0) shard.nonempty.store(false, .release);
        return bytes;
    }

    // The requester holds its direct guard. A busy home is skipped, since the provider may need to
    // drain it. The selected pages remain reserved throughout the merge.
    pub noinline fn takeJoinedWindow(
        self: *SharedRuns,
        index: usize,
        local: *DirectCache,
        pool: *PagePool,
        base: usize,
        count: usize,
        alignment: std.mem.Alignment,
        window: Window,
        offset: usize,
    ) ?[*]u8 {
        const shard = self.homeShard(index);
        if (!shard.hasRuns() or !shard.mutex.tryLock()) return local.joinCachedRuns(
            null,
            pool,
            base,
            count,
            alignment,
            window,
            offset,
        );
        defer shard.mutex.unlock();
        const bytes = local.joinCachedRuns(
            &shard.cache,
            pool,
            base,
            count,
            alignment,
            window,
            offset,
        ) orelse return null;
        if (shard.cache.retained_pages == 0) shard.nonempty.store(false, .release);
        return bytes;
    }

    pub fn reclaimHomeWindow(
        self: *SharedRuns,
        index: usize,
        local: *DirectCache,
        pool: *PagePool,
        base: usize,
        count: usize,
        alignment: std.mem.Alignment,
        window: Window,
    ) ?usize {
        const shard = self.homeShard(index);
        if (!shard.hasRuns() or !shard.mutex.tryLock()) {
            if (local.retained_pages == 0) return null;
            return local.reclaimWindow(null, pool, base, count, alignment, window);
        }
        defer shard.mutex.unlock();
        const page = local.reclaimWindow(&shard.cache, pool, base, count, alignment, window);
        if (shard.cache.retained_pages == 0) shard.nonempty.store(false, .release);
        return page;
    }

    pub fn take(
        self: *SharedRuns,
        index: usize,
        count: usize,
        alignment: std.mem.Alignment,
    ) ?[*]u8 {
        if (count > DirectCache.max_run_pages) return null;
        const home = homeIndex(index);
        return self.groupForHandle(index).take(home, count, alignment);
    }

    pub fn put(self: *SharedRuns, index: usize, run: *DirectRun, count: usize) bool {
        const home = homeIndex(index);
        return self.groupForHandle(index).put(home, run, count);
    }

    pub fn takeLarge(
        self: *SharedRuns,
        index: usize,
        count: usize,
        alignment: std.mem.Alignment,
    ) ?[*]u8 {
        const group = self.groupForHandle(index);
        if (group.spare != .group_large or count > shared_large_pages) return null;
        return group.shards[group.shard_count].takeLarge(count, alignment);
    }

    /// Returns any run the caller still needs to return to the provider.
    pub fn offerLarge(self: *SharedRuns, index: usize, run: *DirectRun) ?*DirectRun {
        const group = self.groupForHandle(index);
        if (group.spare != .group_large) return run;
        return group.shards[group.shard_count].offerSpareExtent(run);
    }

    /// Page limit of the heap-wide slot for one oversized run, or zero if the slot is unavailable.
    pub fn oversizedLimit(self: *const SharedRuns) usize {
        const group = &self.groups[0];
        if (group.spare != .heap_oversized) return 0;
        return group.shards[group.shard_count].page_budget;
    }

    /// Reuse a run with matching size and alignment. Zero permits any address. A supplied nonzero
    /// address must match the extent's base.
    pub fn takeOversized(
        self: *SharedRuns,
        count: usize,
        alignment: std.mem.Alignment,
        required_address: usize,
    ) ?[*]u8 {
        std.debug.assert(count != 0);
        const group = &self.groups[0];
        if (group.spare != .heap_oversized) return null;
        const shard = &group.shards[group.shard_count];
        if (count > shard.page_budget or !shard.hasRuns() or !shard.mutex.tryLock()) return null;
        defer shard.mutex.unlock();
        const cache = &shard.cache;
        const head = cache.large orelse return null;
        if (head.page_count != count) return null;
        if (required_address != 0 and head.address != required_address) return null;
        if (!alignment.check(head.address)) return null;
        const bytes = cache.takeLargeAt(&cache.large, head);
        if (cache.retained_pages == 0) shard.nonempty.store(false, .release);
        return bytes;
    }

    /// Returns an unused extent for ordinary coalescing.
    pub fn offerOversized(self: *SharedRuns, run: *DirectRun) ?*DirectRun {
        std.debug.assert(run.page_count != 0);
        const group = &self.groups[0];
        if (group.spare != .heap_oversized) return run;
        return group.shards[group.shard_count].offerSpareExtent(run);
    }

    noinline fn drainInAddressOrder(
        self: *SharedRuns,
        pool: *PagePool,
        base: usize,
        comptime protect: bool,
    ) bool {
        var batch: OrderedDirectReturns = .{};
        for (&self.groups) |*group| {
            const count = if (protect) group.shard_count else group.configuredShardCount();
            for (group.shards[0..count]) |*shard| {
                const cache = shard.detach() orelse continue;
                if (batch.word_count == 0) batch.prepare(pool.pages.len);
                for (cache.heads) |head|
                    batch.addList(head, base);
                batch.addList(cache.large, base);
            }
        }
        if (batch.word_count == 0) return false;
        batch.release(pool);
        return true;
    }

    /// This supply has a heap-wide oversized slot and fits the address-ordered return bitmap. Its
    /// ordinary stock can be drained separately from the oversized extent.
    pub fn hasOrderedOversizedSupply(self: *const SharedRuns, data_pages: usize) bool {
        return self.groups[0].spare == .heap_oversized and data_pages <= OrderedDirectReturns
            .max_data_pages;
    }

    /// Return the ordinary shared caches so a short request can retry before using that slot.
    pub fn drainBeforeOversized(self: *SharedRuns, pool: *PagePool, base: usize) bool {
        std.debug.assert(self.hasOrderedOversizedSupply(pool.pages.len));
        return self.drainInAddressOrder(pool, base, true);
    }

    // A publisher can change this occupancy between the probe and the drain.
    pub fn hasOversizedRun(self: *const SharedRuns) bool {
        if (self.oversizedLimit() == 0) return false;
        const group = &self.groups[0];
        return group.shards[group.shard_count].nonempty.load(.monotonic);
    }

    pub fn drainOversized(self: *SharedRuns, pool: *PagePool, base: usize) bool {
        std.debug.assert(self.oversizedLimit() != 0);
        const group = &self.groups[0];
        return group.shards[group.shard_count].drain(pool, base);
    }

    pub fn drain(self: *SharedRuns, pool: *PagePool, base: usize) bool {
        if (self.hasOrderedOversizedSupply(pool.pages.len)) {
            return self.drainInAddressOrder(pool, base, false);
        }
        var released = false;
        for (&self.groups) |*group| {
            if (group.drain(pool, base)) released = true;
        }
        return released;
    }
};

test "cached and queued batches match individual releases through fragmented backing" {
    var batch_pages: [320]Page = undefined;
    var scalar_pages: [320]Page = undefined;
    const base = 0x100000;
    var batch = PagePool.init(&batch_pages, base);
    var scalar = PagePool.init(&scalar_pages, base);
    const Extent = struct { first: usize, pages: usize };
    var extents: [120]Extent = undefined;
    for (&extents, 0..) |*extent, index| {
        const count = 1 + (index / 3) % 3;
        const first = batch.acquire(base, count, .@"1", .direct).?;
        try std.testing.expectEqual(first, scalar.acquire(base, count, .@"1", .direct).?);
        extent.* = .{ .first = first, .pages = count };
    }
    for (extents, 0..) |extent, index| {
        if (index % 3 != 0) continue;
        batch.release(extent.first, extent.pages);
        scalar.release(extent.first, extent.pages);
    }

    var cache: DirectCache = .{};
    for (0..extents.len) |order| {
        const index = 17 * order % extents.len;
        if (index % 3 != 1) continue;
        const extent = extents[index];
        const run = &batch.pages[extent.first].direct_head;
        try std.testing.expect(cache.put(run, extent.pages, DirectCache.max_retained_pages));
        scalar.release(extent.first, extent.pages);
    }
    cache.drain(&batch, base);
    try std.testing.expectEqual(0, cache.retained_pages);
    try std.testing.expectEqualDeep(scalar_pages, batch_pages);
    try std.testing.expectEqual(scalar.free_head, batch.free_head);

    for (0..extents.len) |order| {
        const index = 17 * order % extents.len;
        if (index % 3 != 2) continue;
        const extent = extents[index];
        batch.returned_direct.push(&batch.pages[extent.first].direct_head);
        scalar.release(extent.first, extent.pages);
    }
    batch.drainDirectReturns(base);
    try std.testing.expectEqualDeep(scalar_pages, batch_pages);
    try std.testing.expectEqual(scalar.free_head, batch.free_head);
    try std.testing.expectEqual(0, batch.free_head.?);
    try std.testing.expectEqual(batch.pages.len, batch.pages[0].free_head.page_count);
}

test "contiguous cached runs coalesce without clearing adjacent live run heads" {
    var pages: [16]Page = undefined;
    const base = 0x100000;
    var pool = PagePool.init(&pages, base);
    const before = pool.acquire(base, 2, .@"1", .direct).?;
    const first = pool.acquire(base, 4, .@"1", .direct).?;
    const second = pool.acquire(base, 1, .@"1", .direct).?;
    const after = pool.acquire(base, 2, .@"1", .direct).?;
    var cache: DirectCache = .{};
    try std.testing.expect(cache.put(&pages[first].direct_head, 4, 16));
    try std.testing.expect(cache.put(&pages[second].direct_head, 1, 16));
    cache.drain(&pool, base);
    try std.testing.expectEqual(first, pool.free_head.?);
    try std.testing.expectEqual(5, pages[first].free_head.page_count);
    try std.testing.expectEqual(.interior, std.meta.activeTag(pages[second]));
    try std.testing.expectEqual(2, pages[before].direct_head.page_count);
    try std.testing.expectEqual(2, pages[after].direct_head.page_count);
    pool.release(before, 2);
    pool.release(after, 2);
    try std.testing.expectEqual(pages.len, pages[0].free_head.page_count);
}

test "a full short request combines an idle run with adjacent free pages" {
    var pages: [20]Page = undefined;
    const base: usize = 16 * page_size;
    var pool = PagePool.init(&pages, base);
    const alignment: std.mem.Alignment = .fromByteUnits(page_size);
    const prefix = pool.acquire(base, 4, alignment, .direct).?;
    const seed = pool.acquireInWindow(
        base,
        15,
        alignment,
        .{ .first = 0, .end = pages.len },
        .direct,
    ).?;
    var cache: DirectCache = .{};
    try std.testing.expect(cache.put(&pages[seed].direct_head, 15, DirectCache.max_run_pages));

    const combined = cache.recoverFullShortRun(&pool, base).?;
    try std.testing.expectEqual(4, combined);
    try std.testing.expectEqual(16, pages[combined].direct_head.page_count);
    try std.testing.expectEqual(0, cache.retained_pages);
    try std.testing.expectEqual(null, pool.free_head);
    pool.release(combined, 16);
    pool.release(prefix, 4);
    try std.testing.expectEqual(pages.len, pages[0].free_head.page_count);
}

test "shared groups use sibling capacity in order and drain their cached extents" {
    const cases = [_]struct {
        handles: usize,
        handle: usize,
        members: usize,
        pages: usize,
    }{
        .{ .handles = 4, .handle = 0, .members = 1, .pages = 256 },
        .{ .handles = 5, .handle = 4, .members = 2, .pages = 128 },
        .{ .handles = 12, .handle = 8, .members = 3, .pages = 85 },
        .{ .handles = 13, .handle = 12, .members = 3, .pages = 85 },
    };
    const base = page_size;
    var pages: [258]Page = undefined;
    for (cases) |case| {
        const capacity = case.members * case.pages;
        var pool = PagePool.init(pages[0 .. capacity + 2], base);
        var shared = SharedRuns.configure(case.handles, 0).inventory;
        const group = shared.groupForHandle(case.handle);
        try std.testing.expectEqual(case.members, @as(usize, group.shard_count));
        try std.testing.expectEqual(case.pages, @as(usize, group.page_budget));
        for (0..capacity + 1) |index| {
            const first = pool.acquire(base, 1, .@"1", .direct).?;
            const retained = shared.put(case.handle, &pages[first].direct_head, 1);
            try std.testing.expectEqual(index < capacity, retained);
            if (!retained) pool.release(first, 1);
        }
        for (group.shards[0..group.shard_count]) |*shard|
            try std.testing.expectEqual(case.pages, shard.cache.retained_pages);

        if (case.members > 1) {
            for (0..case.pages + 1) |index| {
                const address = @intFromPtr(shared.take(case.handle, 1, .@"1").?);
                const first = (address - base) / page_size;
                try std.testing.expectEqual(index < case.pages, first < case.pages);
                pool.release(first, 1);
            }
        }

        const other = pool.acquire(base, 1, .@"1", .direct).?;
        try std.testing.expect(shared.put(1, &pages[other].direct_head, 1));
        try std.testing.expect(pool.mutex.tryLock());
        defer pool.mutex.unlock();
        try std.testing.expect(group.drain(&pool, base));
        try std.testing.expect(!group.hasRuns());
        try std.testing.expect(shared.groupForHandle(1).hasRuns());
        try std.testing.expect(shared.drain(&pool, base));
        try std.testing.expectEqual(@as(?usize, 0), pool.free_head);
        try std.testing.expectEqual(pool.pages.len, pool.pages[0].free_head.page_count);
        try std.testing.expectEqual(null, pool.pages[0].free_head.next);
    }
}

test "shared recovery combines adjacent returns and keeps the oversized run reserved" {
    const base = 0x300000;
    const pages = try std.testing.allocator.alloc(Page, 4096);
    defer std.testing.allocator.free(pages);
    var pool = PagePool.init(pages, base);
    pool.prepareFreeIndex();
    // Activate the index with a long short-hole search, then restore a single free extent.
    for (0..48) |_| _ = pool.acquire(base, 1, .@"1", .direct).?;
    for (0..24) |index|
        pool.release(2 * index, 1);
    const seed = pool.acquireShortHole(base, 2).?;
    for (0..24) |index|
        pool.release(2 * index + 1, 1);
    pool.release(seed, 2);
    try std.testing.expect(pool.freeIndexActive());

    var shared = SharedRuns.configure(2, pages.len).inventory;
    const alignment: std.mem.Alignment = .fromByteUnits(page_size);
    const windows = [_]Window{
        .{ .first = 56, .end = 68 },
        .{ .first = 68, .end = 80 },
        .{ .first = 96, .end = 112 },
        .{ .first = 112, .end = 123 },
    };
    for (windows, 0..) |window, index| {
        const count = window.end - window.first;
        const first = pool.acquireInWindow(base, count, alignment, window, .direct).?;
        try std.testing.expect(shared.putHome(index % 2, &pages[first].direct_head, count));
    }

    const fence: Window = .{ .first = 80, .end = 96 };
    const fence_first = pool.acquireInWindow(base, 16, alignment, fence, .direct).?;
    const oversized: Window = .{ .first = 512, .end = 896 };
    const large_pages = oversized.end - oversized.first;
    const large = pool.acquireInWindow(base, large_pages, alignment, oversized, .direct).?;
    try std.testing.expectEqual(null, shared.offerOversized(&pages[large].direct_head));

    try std.testing.expect(shared.drainBeforeOversized(&pool, base));
    try std.testing.expect(!shared.drainBeforeOversized(&pool, base));
    try std.testing.expectEqual(@as(?usize, 0), pool.free_head);
    try std.testing.expectEqual(80, pages[0].free_head.page_count);
    try std.testing.expectEqual(@as(?usize, 96), pages[0].free_head.next);
    try std.testing.expectEqual(416, pages[96].free_head.page_count);
    try std.testing.expectEqual(@as(?usize, 896), pages[96].free_head.next);
    try std.testing.expectEqual(16, pages[fence_first].direct_head.page_count);
    try std.testing.expect(pages[68] == .interior and pages[112] == .interior);
    try std.testing.expectEqual(
        base + large * page_size,
        @intFromPtr(shared.takeOversized(large_pages, alignment, 0).?),
    );

    pool.release(fence_first, 16);
    pool.release(large, large_pages);
    try std.testing.expectEqual(@as(?usize, 0), pool.free_head);
    try std.testing.expectEqual(pages.len, pages[0].free_head.page_count);
    try std.testing.expectEqual(null, pages[0].free_head.next);
}

test "large-run admission remembers two distinct returned page counts" {
    var cache: DirectCache = .{};
    var first: DirectRun = .{ .page_count = 17, .address = page_size };
    var second: DirectRun = .{ .page_count = 18, .address = 18 * page_size };
    var third: DirectRun = .{ .page_count = 19, .address = 36 * page_size };
    try std.testing.expect(cache.putLarge(&first, first.page_count) != .retained);
    try std.testing.expect(cache.putLarge(&second, second.page_count) != .retained);
    try std.testing.expect(cache.putLarge(&second, second.page_count) == .retained);
    // Repeating the second count leaves the first one in the history.
    try std.testing.expect(cache.putLarge(&first, first.page_count) == .retained);
    try std.testing.expectEqual(&first, cache.removeLastLarge());
    try std.testing.expectEqual(&second, cache.removeLastLarge());
    try std.testing.expectEqual(0, cache.retained_pages);
    // The distinct third count displaces the older second count.
    try std.testing.expect(cache.putLarge(&third, third.page_count) != .retained);
    try std.testing.expect(cache.putLarge(&second, second.page_count) != .retained);
    try std.testing.expect(cache.putLarge(&third, third.page_count) == .retained);
    try std.testing.expectEqual(19, cache.retained_pages);
}

test "small eviction delays the next second-slot admission" {
    var cache: DirectCache = .{};
    var first: DirectRun = .{ .page_count = 128, .address = page_size };
    var second: DirectRun = .{ .page_count = 128, .address = 129 * page_size };
    try std.testing.expect(cache.putLarge(&first, first.page_count) != .retained);
    try std.testing.expect(cache.putLarge(&first, first.page_count) == .retained);
    try std.testing.expect(cache.putLarge(&second, second.page_count) == .retained);
    try std.testing.expectEqual(&second, cache.removeLastLarge().?);
    for (0..DirectCache.retry_second_slot_after) |_| {
        try std.testing.expect(cache.putLarge(&second, second.page_count) != .retained);
        try std.testing.expectEqual(128, cache.retained_pages);
    }
    try std.testing.expect(cache.putLarge(&second, second.page_count) == .retained);
    try std.testing.expectEqual(256, cache.retained_pages);
}

test "a large lease grows in idle home budget and survives draining the shard" {
    const base = page_size;
    const local_pages = DirectCache.max_retained_pages;
    var pages: [64]Page = undefined;
    var pool = PagePool.init(&pages, base);
    var shared = SharedRuns.configure(13, 0).inventory;
    var borrowed: u8 = 0;
    var alias_borrowed: u8 = 0;
    const lease: SharedRuns.LargeLease = .{
        .shared = &shared,
        .handle_index = 0,
        .borrowed_pages = &borrowed,
    };
    const alias: SharedRuns.LargeLease = .{
        .shared = &shared,
        .handle_index = 12,
        .borrowed_pages = &alias_borrowed,
    };
    const group = shared.groupForHandle(0);
    for (0..7) |_| {
        const first = pool.acquire(base, 8, .@"1", .direct).?;
        try std.testing.expect(shared.put(0, &pages[first].direct_head, 8));
    }
    try std.testing.expect(!lease.claimForCachedRuns(32, local_pages + 32));
    const reused = shared.take(0, 8, .@"1").?;
    pool.release((@intFromPtr(reused) - base) / page_size, 8);
    try std.testing.expect(lease.claimForCachedRuns(32, local_pages + 32));
    try std.testing.expect(!lease.claimForCachedRuns(48, local_pages + 48));
    try std.testing.expectEqual(32, borrowed);
    const first = pool.acquire(base, 8, .@"1", .direct).?;
    try std.testing.expect(shared.put(0, &pages[first].direct_head, 8));
    try std.testing.expectEqual(48, group.shards[0].cache.retained_pages);
    try std.testing.expectEqual(8, group.shards[1].cache.retained_pages);
    {
        try std.testing.expect(pool.mutex.tryLock());
        defer pool.mutex.unlock();
        try std.testing.expect(shared.drain(&pool, base));
    }
    try std.testing.expectEqual(32, borrowed);
    try std.testing.expect(lease.claimForCachedRuns(48, local_pages + 48));
    try std.testing.expect(!lease.claimForCachedRuns(54, local_pages + 54));
    try std.testing.expect(lease.claimForCachedRuns(32, local_pages + 32));
    try std.testing.expectEqual(48, borrowed);
    try std.testing.expectEqual(37, group.shards[0].page_budget);
    try std.testing.expect(lease.claimForCachedRuns(64, local_pages + 48));
    try std.testing.expect(!lease.claimForCachedRuns(54, local_pages + 54));
    try std.testing.expect(!lease.claimForCachedRuns(64, local_pages + 47));
    try std.testing.expect(lease.claimForCachedRuns(48, local_pages + 48));
    try std.testing.expectEqual(64, borrowed);
    try std.testing.expectEqual(21, group.shards[0].page_budget);
    try std.testing.expect(!alias.claimForCachedRuns(16, local_pages + 16));
    lease.release();
    try std.testing.expectEqual(85, group.shards[0].page_budget);
    try std.testing.expect(alias.claimForCachedRuns(48, local_pages + 48));
    alias.release();
    try std.testing.expectEqual(0, borrowed);
    try std.testing.expectEqual(0, alias_borrowed);
    try std.testing.expectEqual(@as(?usize, 0), pool.free_head);
    try std.testing.expectEqual(pages.len, pages[0].free_head.page_count);
    try std.testing.expectEqual(null, pages[0].free_head.next);
}

test "spare backing funds distinct homes in full groups" {
    const configurations = [_]struct {
        handles: usize,
        pages: usize,
        home: usize,
    }{
        .{ .handles = 9, .pages = 3488, .home = 117 },
        .{ .handles = 12, .pages = 4160, .home = 85 },
        .{ .handles = 12, .pages = 4376, .home = 103 },
        .{ .handles = 12, .pages = 5040, .home = 128 },
        .{ .handles = 13, .pages = 5040, .home = 85 },
        .{ .handles = 12, .pages = 8192, .home = 85 },
    };
    for (configurations) |config| {
        var shared = SharedRuns.configure(config.handles, config.pages).inventory;
        var budget = config.handles * DirectCache.max_retained_pages;
        for (&shared.groups) |*group| {
            const home = if (group.shard_count == 3) config.home else 128;
            try std.testing.expectEqual(home, group.page_budget);
            budget += home * group.shard_count;
        }
        try std.testing.expect(budget + 4 * DirectCache.max_run_pages <= config.pages);
    }
}

test "an underpopulated home group keeps its remaining quota and recovers the exact debit" {
    const cases = [_]struct {
        handles: usize,
        budget: u16,
    }{ .{ .handles = 2, .budget = 256 }, .{ .handles = 5, .budget = 128 } };
    for (cases) |case| {
        var shared = SharedRuns.configure(case.handles, 0).inventory;
        var borrowed: u8 = 0;
        const lease: SharedRuns.LargeLease = .{
            .shared = &shared,
            .handle_index = 0,
            .borrowed_pages = &borrowed,
        };
        const shard = &shared.groupForHandle(0).shards[0];
        try std.testing.expect(lease.claimForCachedRuns(64, DirectCache.max_retained_pages + 64));
        try std.testing.expectEqual(64, borrowed);
        try std.testing.expectEqual(case.budget - 64, shard.page_budget);
        lease.release();
        try std.testing.expectEqual(case.budget, shard.page_budget);
        try std.testing.expectEqual(0, borrowed);
    }
}

test "window publication returns intersecting runs and keeps disjoint inventory" {
    const base = 0x30000;
    var pages: [96]Page = undefined;
    var pool = PagePool.init(&pages, base);
    var cache: DirectCache = .{ .separates_large_runs = true };
    const ranges = [_]Window{
        .{ .first = 2, .end = 6 },
        .{ .first = 6, .end = 11 },
        .{ .first = 11, .end = 13 },
        .{ .first = 13, .end = 34 },
        .{ .first = 34, .end = 42 },
    };
    for (ranges) |range| {
        const count = range.end - range.first;
        const first = pool.acquireInWindow(base, count, .@"1", range, .direct).?;
        const run = &pool.pages[first].direct_head;
        if (count > DirectCache.max_run_pages) {
            try std.testing.expectEqual(.declined, cache.putLarge(run, count));
            try std.testing.expectEqual(.retained, cache.putLarge(run, count));
        } else try std.testing.expect(cache.put(run, count, DirectCache.max_retained_pages));
    }
    const selected: Window = .{ .first = 9, .end = 34 };
    var returns: DirectReturns = .{};
    try std.testing.expectEqual(25, cache.detachWindowReturns(base, selected, &returns));
    try std.testing.expectEqual(12, cache.retained_pages);
    try std.testing.expectEqual(0, cache.separate_large_pages);
    try std.testing.expectEqual(null, pool.acquireInWindow(base, 25, .@"1", selected, .direct));
    returns.publish(&pool);
    try std.testing.expectEqual(null, returns.first);
    try std.testing.expectEqual(null, returns.last);
    returns.publish(&pool);
    pool.drainDirectReturns(base);
    try std.testing.expectEqual(9, pool.acquireInWindow(base, 25, .@"1", selected, .direct));
    try std.testing.expectEqual(base + 2 * page_size, @intFromPtr(cache.take(4, .@"1").?));
    try std.testing.expectEqual(base + 34 * page_size, @intFromPtr(cache.take(8, .@"1").?));
}
