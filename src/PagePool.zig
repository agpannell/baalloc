//! Shared allocation-page metadata for caller-funded storage.
//!
//! An allocation page is an internal 4 KiB unit, independent of operating-system pages. The map
//! covers every data page. Every small-span page stores the span's stable descriptor address.
//! Direct and free runs store their extent in the first page. Their interior pages have no record.
//! The free list advertises pages available to any caller. A span's address need not be aligned to
//! its size, so provenance always follows this map.
//!
//! Free-list operations require a closed tail and either exclusive access or the provider mutex.
//! SizeClassAllocator closes the tail when it acquires this mutex. Short claims can use the
//! detached trailing extent independently by advancing its atomic cursor and writing their own map
//! heads. The same mutex protects SizeClassAllocator's free span descriptors so it can reserve or
//! release a span's descriptor and pages together.
//!
//! Caches guard the map entries of their own reserved direct runs until reuse or return. Contended
//! returns can publish those entries for the next reservation or flush. A handle may take the
//! provider guard while holding an inventory guard. The provider never takes a handle guard.

const std = @import("std");
const builtin = @import("builtin");
const return_stack = @import("return_stack.zig");
const test_sync = @import("test_sync.zig");
const PagePool = @This();

/// Bytes per internal allocation page, independent of the operating system's page size.
pub const page_size: usize = 4096;

/// Largest direct width served by the exact short-hole placement and short-run bins.
pub const max_short_direct_pages = 16;
/// Largest direct width eligible for ordinary large-run placement and reuse.
pub const max_cacheable_direct_pages = 256;
const min_grouped_direct_pages = 2 * (max_short_direct_pages / 2 + 1);
const batch_probe_extents = 32;

pub const absolute_index_enabled = @sizeOf(usize) == 8;
const closed_tail = std.math.maxInt(u32);

/// Address-ordered free-list head. Counts exact allocation pages, without power-of-two rounding.
pub const FreeRun = struct { page_count: usize, next: ?usize };

/// Direct provenance and its link while a cache or a pending return owns the run. A live run may
/// still contain its previous link, which the next cache insertion or return overwrites.
pub const DirectRun = struct { page_count: usize, address: usize, next: ?*@This() = null };

// The allocator gives each opaque token its concrete type at the page-map boundary. A span token is
// shared by every page in its span. An overflow token belongs to one page.
pub const SpanProvenance = opaque {};
pub const OverflowProvenance = opaque {};

/// One entry per data page. Live allocations keep their original provenance until release.
pub const Page = union(enum) {
    free_head: FreeRun,
    interior,
    /// The owning SizeClassAllocator's stable Span descriptor, shared by all pages in the span.
    small: *SpanProvenance,
    direct_head: DirectRun,
    /// The shared-slot extension's descriptor for this overflow page.
    small_overflow: *OverflowProvenance,
};

mutex: ProviderGuard = .{},
// A cacheable large reservation enables packing until the whole arena is free again.
large_direct_seen: bool = false,
// Immutable width of a handle's preferred range, or zero when placement is unrestricted.
preferred_pages: u16 = 0,
// When open, the trailing free extent is detached from the list. The atomic frontier owns it.
direct_tail: std.atomic.Value(u32) = .init(closed_tail),
pages: []Page,
// Wrapping address translation from an absolute data-page number to this map.
address_bias: if (absolute_index_enabled) usize else void = if (absolute_index_enabled) 0 else {},
free_head: ?usize = null,
free_index: FreeIndex = .{},
// Pending runs retain their map entries until the provider detaches them.
returned_direct: return_stack.Aligned(DirectRun, "next", return_stack.default_head_alignment) = .{},

const ProviderGuard = struct {
    // Contenders poll this line while the owner updates the free list and its index.
    state: std.atomic.Mutex align(std.atomic.cache_line) = .unlocked,

    pub inline fn tryLock(guard: *ProviderGuard) bool {
        return guard.state.tryLock();
    }

    pub inline fn unlock(guard: *ProviderGuard) void {
        guard.state.unlock();
    }

    pub inline fn waitWhileLocked(guard: *const ProviderGuard) void {
        while (@atomicLoad(std.atomic.Mutex, &guard.state, .monotonic) == .locked) {
            std.atomic.spinLoopHint();
        }
    }
};

// Divide the arena into 32 address buckets. Each occupied bucket stores its lowest free head so a
// predecessor search can skip earlier buckets. Bitsets flag buckets that may contain each short
// width. Recording a run sets its bit and a failed search clears stale bits.
const FreeIndex = struct {
    const bucket_count = 32;
    const search_limit = 24;
    const Mask = u32;
    const Bucket = std.math.Log2Int(Mask);
    const empty = std.math.maxInt(u16);

    shift: std.math.Log2Int(usize) = 0,
    active: bool = false,
    // Last head in a known prefix of holes smaller than two batch members. This hint is independent
    // of whether short-hole placement has activated the bucket index.
    batch_predecessor: u16 align(1) = empty,
    occupied: Mask = 0,
    heads: [bucket_count]u16 = @splat(empty),
    short_holes: [max_short_direct_pages]Mask = @splat(0),

    inline fn bucket(index: *const FreeIndex, first: usize) Bucket {
        return @intCast(first >> index.shift);
    }

    inline fn record(index: *FreeIndex, first: usize, pages: usize) void {
        const at = index.bucket(first);
        const bit = @as(Mask, 1) << at;
        if (first < index.heads[at]) {
            index.heads[at] = @intCast(first);
            index.occupied |= bit;
        }
        if (pages <= max_short_direct_pages) index.short_holes[pages - 1] |= bit;
    }

    inline fn remove(index: *FreeIndex, first: usize, next: ?usize) void {
        const at = index.bucket(first);
        if (index.heads[at] != first) return;
        if (next) |head| {
            if (index.bucket(head) == at) {
                index.heads[at] = @intCast(head);
                return;
            }
        }
        index.heads[at] = empty;
        index.occupied &= ~(@as(Mask, 1) << at);
    }

    fn startBefore(index: *const FreeIndex, first: usize) ?usize {
        if (first == 0) return null;
        const at = index.bucket(first - 1);
        if (index.heads[at] < first) return index.heads[at];
        const lower = index.occupied & ((@as(Mask, 1) << at) - 1);
        if (lower == 0) return null;
        return index.heads[bucket_count - 1 - @clz(lower)];
    }

    fn findExactShort(index: *FreeIndex, pool: *PagePool, pages: usize) ?*?usize {
        const hints = &index.short_holes[pages - 1];
        hints.* &= index.occupied;
        while (hints.* != 0) {
            const at: Bucket = @intCast(@ctz(hints.*));
            var previous: ?usize = null;
            var next: ?usize = index.heads[at];
            while (next) |first| {
                if (index.bucket(first) != at) break;
                const run = &pool.pages[first].free_head;
                if (run.page_count == pages) {
                    return pool.linkAfter(previous orelse pool.findPredecessor(null, first));
                }
                previous = first;
                next = run.next;
            }
            hints.* &= hints.* - 1;
        }
        return null;
    }
};

/// Whether a short-hole search has activated the index. This stays true after coalescing. The
/// provider guard is held.
pub fn freeIndexActive(self: *const PagePool) bool {
    return self.free_index.active;
}

/// Configure a fresh arena to activate the index once a short-hole search scans at least 24 heads.
pub fn prepareFreeIndex(self: *PagePool) void {
    std.debug.assert(self.pages.len > FreeIndex.bucket_count and self.pages.len <= FreeIndex.empty);
    std.debug.assert(self.free_head == 0 and self.pages[0].free_head.page_count == self.pages.len);
    self.free_index.shift = @intCast(
        @bitSizeOf(usize) - @clz((self.pages.len - 1) / FreeIndex.bucket_count),
    );
}

// The ordered list is complete under the provider guard. Build the index once after a long
// short-hole search shows that this arena is fragmented.
fn indexFreeRuns(self: *PagePool) void {
    std.debug.assert(!self.free_index.active and self.free_index.shift != 0);
    var next = self.free_head;
    while (next) |first| {
        const run = self.pages[first].free_head;
        self.free_index.record(first, run.page_count);
        next = run.next;
    }
    self.free_index.active = true;
}

/// Exclusively owned detached runs, linked in the order they will be published to the provider.
pub const DirectReturns = struct {
    first: ?*DirectRun = null,
    last: ?*DirectRun = null,

    /// Takes ownership of one detached direct run.
    pub fn prepend(self: *DirectReturns, run: *DirectRun) void {
        run.next = self.first;
        self.first = run;
        if (self.last == null) self.last = run;
    }

    /// Empty this batch and transfer its nodes to the provider's return stack.
    pub inline fn publish(self: *DirectReturns, pool: *PagePool) void {
        const first = self.first orelse return;
        const last = self.last.?;
        self.* = .{};
        pool.returned_direct.pushBatch(first, last);
    }
};

/// Integrates the returned runs while holding the provider mutex.
pub fn drainDirectReturns(self: *PagePool, base: usize) void {
    self.assertArenaBase(base);
    if (self.returned_direct.head.load(.acquire) == null) return;
    const head = self.returned_direct.detach() orelse return;
    if (self.free_index.shift != 0 and self.pages.len <= OrderedDirectReturns.max_data_pages) {
        // Use one sweep when the list would otherwise need several chunks.
        var next: ?*DirectRun = head;
        for (0..DirectReturnChunk.capacity) |_| next = (next orelse break).next;
        if (next != null) return self.drainOrderedReturns(base, head);
    }
    var batch: DirectReturnChunk = .{};
    batch.addList(self, base, head);
    batch.release(self, base);
}

noinline fn drainOrderedReturns(self: *PagePool, base: usize, head: *DirectRun) void {
    var batch: OrderedDirectReturns = .{};
    batch.prepare(self.pages.len);
    batch.addList(head, base);
    batch.release(self);
}

// Stage up to 32 detached direct runs under the provider guard. The runs share a starting point in
// the free list. Disjoint runs that fill their bounding interval return as one extent.
pub const DirectReturnChunk = struct {
    const capacity = 32;
    runs: [capacity]*DirectRun = undefined,
    len: usize = 0,

    pub fn addList(
        batch: *DirectReturnChunk,
        pool: *PagePool,
        base: usize,
        list: ?*DirectRun,
    ) void {
        var next = list;
        while (next) |run| {
            next = run.next;
            batch.runs[batch.len] = run;
            batch.len += 1;
            if (batch.len == batch.runs.len) batch.release(pool, base);
        }
    }

    pub fn release(batch: *DirectReturnChunk, pool: *PagePool, base: usize) void {
        const runs = batch.runs[0..batch.len];
        batch.len = 0;
        if (runs.len == 0) return;
        if (runs.len == 1) {
            const run = runs[0];
            return pool.release((run.address - base) / page_size, run.page_count);
        }
        var first = pool.pages.len;
        var end: usize = 0;
        var count: usize = 0;
        for (runs) |run| {
            const start = (run.address - base) / page_size;
            first = @min(first, start);
            end = @max(end, start + run.page_count);
            count += run.page_count;
        }
        // Detached runs are disjoint. If they cover the entire interval, publish that range once.
        if (end - first == count) {
            for (runs) |run| {
                const start = (run.address - base) / page_size;
                if (start != first) pool.pages[start] = .interior;
            }
            pool.pages[first].direct_head.page_count = count;
            return pool.release(first, count);
        }

        var cursor = pool.releaseCursor(first);
        for (runs) |run| {
            const start = (run.address - base) / page_size;
            cursor.release(pool, start, run.page_count);
        }
    }
};

// Keep detached direct heads in a bitmap so they can return in address order. The provider guard
// protects the entries and the 128 MiB arena limit bounds the bitmap and its sweep.
pub const OrderedDirectReturns = struct {
    pub const max_data_pages = (128 * 1024 * 1024) / page_size;
    const word_bits = @bitSizeOf(usize);

    masks: [max_data_pages / word_bits]usize = undefined,
    word_count: usize = 0,
    first_page: usize = std.math.maxInt(usize),

    // Prepare one fresh bitmap for a nonempty arena within the supported page limit.
    pub fn prepare(self: *@This(), data_pages: usize) void {
        std.debug.assert(self.word_count == 0 and data_pages != 0 and data_pages <= max_data_pages);
        self.word_count = (data_pages - 1) / word_bits + 1;
        @memset(self.masks[0..self.word_count], 0);
    }

    pub fn addList(self: *@This(), list: ?*DirectRun, base: usize) void {
        var next = list;
        while (next) |run| : (next = run.next) {
            const start = (run.address - base) / page_size;
            self.first_page = @min(self.first_page, start);
            self.masks[start / word_bits] |= @as(usize, 1) << @intCast(start % word_bits);
        }
    }

    pub fn release(self: *const @This(), pool: *PagePool) void {
        std.debug.assert(self.first_page < pool.pages.len);
        var cursor = pool.releaseCursor(self.first_page);
        var first = self.first_page;
        var count: usize = 0;
        const first_word = self.first_page / word_bits;
        for (self.masks[first_word..self.word_count], first_word..) |mask, word| {
            var heads = mask;
            while (heads != 0) {
                const start = word * word_bits + @ctz(heads);
                heads &= heads - 1;
                const pages = pool.pages[start].direct_head.page_count;
                if (first + count == start) {
                    // Adjacent detached runs need one splice into the free list.
                    if (count != 0) pool.pages[start] = .interior;
                    count += pages;
                } else {
                    pool.pages[first].direct_head.page_count = count;
                    cursor.release(pool, first, count);
                    first = start;
                    count = pages;
                }
            }
        }
        pool.pages[first].direct_head.page_count = count;
        cursor.release(pool, first, count);
    }
};

/// Initializes the page map for an aligned data arena without writing to the payload. Pass this
/// same base address to reservation and return operations that translate page numbers.
pub fn init(pages: []Page, data_base: usize) PagePool {
    std.debug.assert(data_base % page_size == 0);
    @memset(pages, .interior);
    if (pages.len != 0) pages[0] = .{ .free_head = .{ .page_count = pages.len, .next = null } };
    return .{
        .pages = pages,
        .address_bias = if (absolute_index_enabled) @intFromPtr(
            pages.ptr,
        ) -% (data_base / page_size) *% @sizeOf(Page) else {},
        .free_head = if (pages.len == 0) null else 0,
    };
}

inline fn assertArenaBase(self: *PagePool, base: usize) void {
    std.debug.assert(base % page_size == 0);
    if (absolute_index_enabled) std.debug.assert(
        @intFromPtr(self.pageAtAddress(base)) == @intFromPtr(self.pages.ptr),
    );
}

/// On 64-bit targets, maps an address inside the bound data arena to its page entry. The caller
/// establishes arena membership before using this wrapping translation.
pub inline fn pageAtAddress(self: *PagePool, address: usize) *Page {
    const byte_offset = (address / page_size) *% @sizeOf(Page);
    return @ptrFromInt(self.address_bias +% byte_offset);
}

pub const Allocation = union(enum) {
    small: *SpanProvenance,
    direct,
    small_overflow: *OverflowProvenance,
};

pub fn directTailOpen(self: *const PagePool) bool {
    return self.direct_tail.load(.monotonic) != closed_tail;
}

/// Count the remaining unclaimed tail. Snapshot callers have stopped allocator operations.
pub fn directTailPages(self: *const PagePool) usize {
    const first = self.direct_tail.load(.monotonic);
    return if (first == closed_tail) 0 else self.pages.len - first;
}

/// With the provider guard held, detach the sole free extent if it ends at the arena limit and
/// leaves at least 64 pages after the claim. Record the first run before publishing the cursor. The
/// base is the bound arena address and count is between one and 16 pages.
pub fn openDirectTail(self: *PagePool, base: usize, count: usize) ?[*]u8 {
    std.debug.assert(!self.directTailOpen());
    std.debug.assert(count != 0 and count <= max_short_direct_pages);
    self.assertArenaBase(base);
    if (self.pages.len >= closed_tail) return null;
    const first = self.free_head orelse return null;
    const free = self.pages[first].free_head;
    if (free.next != null or free.page_count != self.pages.len - first or free.page_count < count +
        4 * max_short_direct_pages) return null;
    if (self.free_index.active) self.free_index.remove(first, null);
    self.free_index.batch_predecessor = FreeIndex.empty;
    self.free_head = null;
    const address = base + first * page_size;
    self.pages[first] = .{ .direct_head = .{ .address = address, .page_count = count } };
    self.direct_tail.store(@intCast(first + count), .release);
    return @ptrFromInt(address);
}

/// Claim one to 16 pages from the detached extent using the bound arena address. Claimants write
/// disjoint map entries and receive one page-aligned run each.
pub fn takeDirectTail(self: *PagePool, base: usize, count: usize) ?[*]u8 {
    std.debug.assert(count != 0 and count <= max_short_direct_pages);
    self.assertArenaBase(base);
    var first = self.direct_tail.load(.acquire);
    while (first != closed_tail and count <= self.pages.len - first) {
        const after: u32 = @intCast(@as(usize, first) + count);
        if (self.direct_tail.cmpxchgWeak(first, after, .acquire, .acquire)) |moved| {
            first = moved;
            continue;
        }
        if (comptime builtin.is_test) {
            if (TailClaimPause.current) |pause| pause.beforeHeadWrite();
        }
        const address = base + @as(usize, first) * page_size;
        self.pages[first] = .{ .direct_head = .{ .address = address, .page_count = count } };
        return @ptrFromInt(address);
    }
    return null;
}

/// Return the unclaimed suffix to the free list under the provider guard. The exchange stops new
/// tail claims. Earlier winners can still finish writing their disjoint heads below the suffix.
pub fn closeDirectTail(self: *PagePool) void {
    if (!self.directTailOpen()) return;
    const first = self.direct_tail.swap(closed_tail, .acq_rel);
    std.debug.assert(self.free_head == null and first != closed_tail);
    if (first == self.pages.len) return;
    self.pages[first] = .{ .free_head = .{ .page_count = self.pages.len - first, .next = null } };
    self.free_head = first;
    if (self.free_index.active) self.free_index.record(first, self.pages.len - first);
}

/// Reserves pages and records their allocation provenance. Cacheable large requests prefer exact
/// holes to first fit. After one succeeds, small direct requests fill small holes or use the high
/// end of the arena until it coalesces. The caller owns the pool or holds its mutex. The complete
/// arena range must fit usize. Refusal changes nothing, and alignment uses the actual address.
pub fn acquire(
    self: *PagePool,
    arena_address: usize,
    page_count: usize,
    alignment: std.mem.Alignment,
    allocation: Allocation,
) ?usize {
    if (page_count == 0 or page_count > self.pages.len) return null;
    std.debug.assert(arena_address % page_size == 0);
    const mask = @max(page_size, alignment.toByteUnits()) - 1;
    var link = &self.free_head;
    const small_direct = allocation == .direct and page_count <= max_short_direct_pages;
    const pack_small = small_direct and self.large_direct_seen;
    const prefer_exact = allocation == .direct and !small_direct and page_count <=
        max_cacheable_direct_pages;
    const no_small_hole = std.math.maxInt(usize);
    var preferred: ?*?usize = null;
    var smallest_hole: usize = no_small_hole;
    var preferred_first: usize = undefined;
    while (link.*) |head| {
        const run = self.pages[head].free_head;
        if (run.page_count >= page_count) {
            const address = arena_address + head * page_size;
            if (!pack_small or run.page_count <= max_short_direct_pages) {
                const rounded = std.math.add(usize, address, mask) catch break;
                const first = ((rounded & ~mask) - arena_address) / page_size;
                const prefix = first - head;
                const exact_hole = run.page_count == page_count;
                const prefer = if (pack_small) run.page_count < smallest_hole else preferred ==
                    null or exact_hole;
                if (prefix <= run.page_count and page_count <= run.page_count - prefix and prefer) {
                    preferred = link;
                    smallest_hole = run.page_count;
                    preferred_first = first;
                    if (exact_hole or (!pack_small and !prefer_exact)) break;
                }
            } else if (smallest_hole == no_small_hole) {
                // The list is address-ordered, so this replaces the previous high-end candidate.
                const aligned = (address + (run.page_count - page_count) * page_size) & ~mask;
                if (aligned >= address) {
                    preferred = link;
                    preferred_first = (aligned - arena_address) / page_size;
                }
            }
        }
        link = &self.pages[head].free_head.next;
    }
    const fitting = preferred orelse return null;
    if (prefer_exact) self.large_direct_seen = true;
    self.takePages(fitting, arena_address, preferred_first, page_count, allocation);
    return preferred_first;
}

/// Reserve an exact group-sized free extent or the start of the first larger one. All requests in
/// the group fit 9–16 allocation pages and at most page alignment. Hold the provider guard.
pub fn acquireDirectBatchExtent(self: *PagePool, base: usize, count: usize) ?usize {
    std.debug.assert(count >= min_grouped_direct_pages and count <= max_cacheable_direct_pages);
    std.debug.assert(self.pages.len <= OrderedDirectReturns.max_data_pages);
    self.assertArenaBase(base);
    var link = self.batchSearchLink();
    var fitting: ?*?usize = null;
    while (link.*) |first| {
        const run = &self.pages[first].free_head;
        if (run.page_count == count) {
            fitting = link;
            break;
        }
        if (run.page_count > count and fitting == null) fitting = link;
        link = &run.next;
    }
    const selected = fitting orelse return null;
    const first = selected.*.?;
    self.large_direct_seen = true;
    self.takePages(selected, base, first, count, .direct);
    return first;
}

// The provider owns the remembered free head until it removes the head or coalesces an earlier fit.
// Skip the known prefix, then remember any further short heads encountered.
fn batchSearchLink(self: *PagePool) *?usize {
    const index = &self.free_index;
    var last = index.batch_predecessor;
    const remembered = last != FreeIndex.empty;
    var link = if (remembered) self.linkAfter(last) else &self.free_head;
    var skipped: usize = 0;
    while (link.*) |first| {
        const run = &self.pages[first].free_head;
        if (run.page_count >= min_grouped_direct_pages) break;
        last = @intCast(first);
        skipped += 1;
        link = &run.next;
    }
    if (remembered or skipped >= FreeIndex.search_limit) index.batch_predecessor = last;
    return link;
}

inline fn forgetBatchPredecessor(self: *PagePool, first: usize) void {
    if (self.free_index.batch_predecessor == first) self.free_index.batch_predecessor = FreeIndex
        .empty;
}

inline fn noteBatchExtent(self: *PagePool, first: usize, count: usize) void {
    const index = &self.free_index;
    if (index.batch_predecessor != FreeIndex.empty and first <= index.batch_predecessor and count >=
        min_grouped_direct_pages) index.batch_predecessor = FreeIndex.empty;
}

/// Reserve one to 16 direct pages for a request whose alignment is at most one allocation page. An
/// exact hole supersedes a remembered first fit.
pub fn acquireShortHole(self: *PagePool, base: usize, page_count: usize) ?usize {
    std.debug.assert(page_count != 0 and page_count <= max_short_direct_pages);
    if (self.free_index.active) {
        if (self.free_index.findExactShort(self, page_count)) |link| {
            const first = link.*.?;
            self.takePages(link, base, first, page_count, .direct);
            return first;
        }
        var link = &self.free_head;
        while (link.*) |head| {
            const run = &self.pages[head].free_head;
            if (run.page_count >= page_count) {
                self.takePages(link, base, head, page_count, .direct);
                return head;
            }
            link = &run.next;
        }
        return null;
    }
    var link = &self.free_head;
    var chosen: ?*?usize = null;
    var searched: usize = 0;
    while (link.*) |head| {
        searched += 1;
        const run = &self.pages[head].free_head;
        if (run.page_count == page_count) {
            chosen = link;
            break;
        }
        if (chosen == null and run.page_count >= page_count) chosen = link;
        link = &run.next;
    }
    if (searched >= FreeIndex.search_limit and self.free_index.shift != 0) self.indexFreeRuns();
    const selected = chosen orelse return null;
    const first = selected.*.?;
    self.takePages(selected, base, first, page_count, .direct);
    return first;
}

/// Takes the first fitting extent at its start when it is already aligned. A fit that would leave a
/// leading alignment gap shifts the preference to an exact hole or the highest aligned start. The
/// caller holds the provider mutex and the arena range fits usize.
pub fn acquireAvoidingAlignmentGap(
    self: *PagePool,
    arena_address: usize,
    page_count: usize,
    alignment: std.mem.Alignment,
    allocation: Allocation,
) ?usize {
    return self.acquireAligned(
        arena_address,
        page_count,
        alignment,
        allocation,
        .prefer_extent_start,
    );
}

/// Use an exact aligned hole or take the highest aligned fit. Small runs can continue growing from
/// below without passing through a live large extent.
pub fn acquireHighAligned(
    self: *PagePool,
    arena_address: usize,
    page_count: usize,
    alignment: std.mem.Alignment,
    allocation: Allocation,
) ?usize {
    return self.acquireAligned(
        arena_address,
        page_count,
        alignment,
        allocation,
        .exact_or_high_end,
    );
}

const AlignedPlacement = enum { prefer_extent_start, exact_or_high_end };

fn acquireAligned(
    self: *PagePool,
    arena_address: usize,
    page_count: usize,
    alignment: std.mem.Alignment,
    allocation: Allocation,
    comptime placement: AlignedPlacement,
) ?usize {
    std.debug.assert(page_count != 0 and arena_address % page_size == 0);
    const mask = @max(page_size, alignment.toByteUnits()) - 1;
    var link = &self.free_head;
    var fitting: ?*?usize = null;
    var first: usize = undefined;
    while (link.*) |head| {
        const run = self.pages[head].free_head;
        if (run.page_count >= page_count) {
            const start = arena_address + head * page_size;
            if (placement == .prefer_extent_start and fitting == null and start & mask == 0) {
                fitting = link;
                first = head;
                break;
            }
            const aligned = (start + (run.page_count - page_count) * page_size) & ~mask;
            if (aligned >= start) {
                fitting = link;
                first = (aligned - arena_address) / page_size;
                if (run.page_count == page_count) break;
            }
        }
        link = &self.pages[head].free_head.next;
    }
    self.takePages(fitting orelse return null, arena_address, first, page_count, allocation);
    return first;
}

/// A half-open range of allocation-page indices.
pub const Window = struct {
    first: usize,
    end: usize,

    /// The starting page must be inside the window, even for a zero-page range.
    pub fn contains(self: Window, first: usize, pages: usize) bool {
        return first >= self.first and first < self.end and pages <= self.end - first;
    }

    /// Count allocation pages intersecting this window.
    pub fn overlap(self: Window, first: usize, count: usize) usize {
        return @min(self.end, first + count) -| @max(self.first, first);
    }
};

pub const ReservationWindow = struct { range: Window, missing: usize };

// A bounded hint leaves other possible fits to the broader recovery path.
const reservation_probe_extents = 32;

/// Under the provider guard, pick the largest of the first 32 free runs as an anchor. Try an
/// aligned window ending near the anchor's end and another beginning near its start. Require at
/// least half the pages free and at most `max_missing` missing pages. The first window wins ties.
pub noinline fn reservationWindow(
    self: *const PagePool,
    base: usize,
    count: usize,
    alignment: std.mem.Alignment,
    max_missing: usize,
) ?ReservationWindow {
    if (count > self.pages.len) return null;
    var free: [reservation_probe_extents]Window = undefined;
    var used: usize = 0;
    var anchor: Window = .{ .first = 0, .end = 0 };
    var next = self.free_head;
    for (&free) |*range| {
        const head = next orelse break;
        const run = self.pages[head].free_head;
        range.* = .{ .first = head, .end = head + run.page_count };
        if (run.page_count > anchor.end - anchor.first) anchor = range.*;
        next = run.next;
        used += 1;
    }
    if (anchor.end - anchor.first < count / 2) return null;

    const mask = @max(page_size, alignment.toByteUnits()) - 1;
    const address = (base + (anchor.end -| count) * page_size) & ~mask;
    const proposed = [_]?usize{
        if (address >= base) (address - base) / page_size else alignedPage(base, 0, mask),
        alignedPage(base, anchor.first, mask),
    };
    var best: ?ReservationWindow = null;
    var fewest = @min(count / 2, max_missing) + 1;
    for (proposed) |start| {
        const first = start orelse continue;
        if (first > self.pages.len - count) continue;
        const range: Window = .{ .first = first, .end = first + count };
        var available: usize = 0;
        for (free[0..used]) |run| {
            if (run.first >= range.end) break;
            available += range.overlap(run.first, run.end - run.first);
        }
        const missing = count - available;
        if (missing >= fewest) continue;
        fewest = missing;
        best = .{ .range = range, .missing = missing };
    }
    return best;
}

pub const ReservationGaps = struct {
    ranges: [4]Window = undefined,
    len: usize = 0,

    fn add(self: *ReservationGaps, first: usize, end: usize) void {
        if (self.len == self.ranges.len) return;
        self.ranges[self.len] = .{ .first = first, .end = end };
        self.len += 1;
    }

    pub fn coveredBy(self: *const ReservationGaps, first: usize, count: usize) bool {
        for (self.ranges[0..self.len]) |gap| {
            if (first <= gap.first and gap.end <= first + count) return true;
        }
        return false;
    }
};

/// Probe up to 32 free extents under the provider guard for up to four gaps that one span could
/// fill. The returned half-open ranges are hints. The caller resolves and rechecks their owners
/// after releasing the provider guard.
pub fn reservationGaps(
    self: *const PagePool,
    base: usize,
    count: usize,
    alignment: std.mem.Alignment,
    max_gap: usize,
) ReservationGaps {
    var gaps: ReservationGaps = .{};
    if (count > self.pages.len) return gaps;
    std.debug.assert(count > max_gap);
    const mask = @max(page_size, alignment.toByteUnits()) - 1;
    var next = self.free_head;
    for (0..reservation_probe_extents) |_| {
        const head = next orelse break;
        const run = self.pages[head].free_head;
        const end = head + run.page_count;
        next = run.next;
        if (alignedPage(base, head, mask)) |first| {
            if (first < end and count > end - first and count <= self.pages.len - first) {
                const needed_end = first + count;
                if (next) |right| {
                    if (right - end <= max_gap and needed_end > right and needed_end - right <= self
                        .pages[right].free_head.page_count)
                    {
                        gaps.add(end, right);
                    }
                }
                if (needed_end - end <= max_gap) gaps.add(end, needed_end);
            }
        }
        if (end >= count) {
            const address = (base + (end - count) * page_size) & ~mask;
            if (address >= base) {
                const first = (address - base) / page_size;
                if (first < head and head - first <= max_gap) gaps.add(first, head);
            }
        }
        if (gaps.len == gaps.ranges.len) break;
    }
    return gaps;
}

fn alignedPage(base: usize, first: usize, mask: usize) ?usize {
    const address = std.math.add(usize, base + first * page_size, mask) catch return null;
    return ((address & ~mask) - base) / page_size;
}

pub const ReservationPairs = struct {
    const Probe = struct { left: usize, right: usize };
    probes: [4]Probe = undefined,
    len: usize = 0,

    fn add(self: *ReservationPairs, left: usize, right: usize) void {
        if (left >= right or self.len == self.probes.len) return;
        for (self.items()) |probe| {
            if (probe.left == left and probe.right == right) return;
        }
        self.probes[self.len] = .{ .left = left, .right = right };
        self.len += 1;
    }

    pub fn items(self: *const ReservationPairs) []const Probe {
        return self.probes[0..self.len];
    }
};

/// Probe the first 32 free extents under the provider guard for up to four pairs of blockers. Each
/// probe contains one representative page per prospective span. The caller resolves the spans
/// through published inventories and rechecks their actual ranges before reclaiming them.
pub fn reservationPairs(
    self: *const PagePool,
    base: usize,
    count: usize,
    alignment: std.mem.Alignment,
    span_pages: usize,
) ReservationPairs {
    var result: ReservationPairs = .{};
    if (count > self.pages.len) return result;
    const budget = 2 * span_pages;
    std.debug.assert(count > budget);
    const mask = @max(page_size, alignment.toByteUnits()) - 1;
    var next = self.free_head;
    for (0..reservation_probe_extents) |_| {
        const head = next orelse break;
        const run = self.pages[head].free_head;
        const end = head + run.page_count;
        next = run.next;
        const lower = head -| span_pages;
        const upper = @min(self.pages.len, end + span_pages);

        // Two adjacent spans may extend an edge of a single free run.
        if (alignedPage(base, head, mask)) |first| {
            if (first < end and count <= self.pages.len - first) {
                const needed_end = first + count;
                if (needed_end > end and needed_end - end <= budget) result.add(
                    end,
                    needed_end - 1,
                );
            }
        }
        if (end >= count) {
            const address = (base + (end - count) * page_size) & ~mask;
            if (address >= base) {
                const first = (address - base) / page_size;
                if (first < head and head - first <= budget) result.add(first, head - 1);
            }
        }

        // Two spans may fill an interior gap, or one can fill an interior gap and the other can
        // bridge or extend the resulting run.
        if (next) |right| {
            const gap = right - end;
            if (gap <= budget) {
                const neighbor = self.pages[right].free_head;
                const right_end = right + neighbor.page_count;
                if (fitsAligned(base, head, right_end, count, mask)) result.add(end, right - 1);
                if (gap <= span_pages) {
                    if (head != 0 and fitsAligned(
                        base,
                        lower,
                        right_end,
                        count,
                        mask,
                    )) result.add(head - 1, end);
                    const extended = @min(self.pages.len, right_end + span_pages);
                    if (right_end < self.pages.len and fitsAligned(
                        base,
                        head,
                        extended,
                        count,
                        mask,
                    )) result.add(end, right_end);
                    if (neighbor.next) |last| {
                        if (last - right_end <= span_pages) {
                            const last_end = last + self.pages[last].free_head.page_count;
                            if (fitsAligned(
                                base,
                                head,
                                last_end,
                                count,
                                mask,
                            )) result.add(end, right_end);
                        }
                    }
                }
            }
        }
        if (head != 0 and end < self.pages.len and fitsAligned(
            base,
            lower,
            upper,
            count,
            mask,
        )) result.add(head - 1, end);
        if (result.len == result.probes.len) break;
    }
    return result;
}

fn fitsAligned(base: usize, first: usize, end: usize, count: usize, mask: usize) bool {
    const aligned = alignedPage(base, first, mask) orelse return false;
    return aligned < end and count <= end - aligned;
}

/// Verify the precise owned ranges and the free pages between them under the provider guard.
pub fn fitsAfterSpanPairReturn(
    self: *PagePool,
    base: usize,
    left: Window,
    right: Window,
    count: usize,
    alignment: std.mem.Alignment,
) bool {
    if (left.end > right.first) return false;
    const previous = self.findPredecessor(null, left.first);
    var first = left.first;
    if (previous) |head| {
        if (head + self.pages[head].free_head.page_count == first) first = head;
    }
    var following = self.linkAfter(previous).*;
    if (left.end != right.first) {
        if (following != left.end) return false;
        const middle = self.pages[left.end].free_head;
        if (left.end + middle.page_count != right.first) return false;
        following = middle.next;
    }
    var end = right.end;
    if (following == end) end += self.pages[end].free_head.page_count;
    return fitsAligned(base, first, end, count, @max(page_size, alignment.toByteUnits()) - 1);
}

// Check current neighbors before returning a known occupied span and reserving under the same
// provider guard. The span owner keeps its page range assigned while the neighbors are checked.
pub fn fitsAfterSpanReturn(
    self: *PagePool,
    base: usize,
    span_first: usize,
    span_pages: usize,
    count: usize,
    alignment: std.mem.Alignment,
) bool {
    const previous = self.findPredecessor(null, span_first);
    var first = span_first;
    if (previous) |left| {
        if (left + self.pages[left].free_head.page_count == span_first) first = left;
    }
    var end = span_first + span_pages;
    if (self.linkAfter(previous).* == end) end += self.pages[end].free_head.page_count;
    return fitsAligned(base, first, end, count, @max(page_size, alignment.toByteUnits()) - 1);
}

pub fn preferredWindow(self: *const PagePool, index: usize) ?Window {
    if (self.preferred_pages == 0) return null;
    const first = index * @as(usize, self.preferred_pages);
    return .{ .first = first, .end = first + self.preferred_pages };
}

/// Reserve one exact address from the ordinary free list with the provider guard held.
pub fn acquireExactDirect(self: *PagePool, base: usize, first: usize, count: usize) bool {
    std.debug.assert(first < self.pages.len and count != 0);
    const previous = self.findPredecessor(null, first);
    var link = self.linkAfter(previous);
    if (link.* != first) {
        const head = previous orelse return false;
        const run = self.pages[head].free_head;
        if (count > run.page_count -| (first - head)) return false;
        link = self.linkAfter(self.findPredecessor(null, head));
    } else if (count > self.pages[first].free_head.page_count) return false;
    self.takePages(link, base, first, count, .direct);
    return true;
}

/// Reserve within the given range from the common free list. Start large direct runs at the low
/// end. Short runs and spans use the high end or an exact fit. A cacheable large reservation also
/// enables packing for subsequent short requests.
pub fn acquireInWindow(
    self: *PagePool,
    base: usize,
    count: usize,
    alignment: std.mem.Alignment,
    window: Window,
    allocation: Allocation,
) ?usize {
    const mask = @max(page_size, alignment.toByteUnits()) - 1;
    const large = allocation == .direct and count > max_short_direct_pages;
    var link = &self.free_head;
    var fitting: ?*?usize = null;
    var first: usize = undefined;
    while (link.*) |head| {
        if (head >= window.end) break;
        const free = self.pages[head].free_head;
        const start = @max(window.first, head);
        const end = @min(window.end, head + free.page_count);
        if (start < end and count <= end - start) {
            const address = base + start * page_size;
            const aligned = if (large) (std.math.add(
                usize,
                address,
                mask,
            ) catch break) & ~mask else (base + (end - count) * page_size) & ~mask;
            if (aligned >= address) {
                const selected = (aligned - base) / page_size;
                if (selected <= end - count) {
                    fitting = link;
                    first = selected;
                    if (large or end - start == count) break;
                }
            }
        }
        link = &self.pages[head].free_head.next;
    }
    self.takePages(fitting orelse return null, base, first, count, allocation);
    if (large and count <= max_cacheable_direct_pages) self.large_direct_seen = true;
    return first;
}

/// Consecutive direct runs of one width. Each run has its own head and remains individually owned.
pub const RefillExtent = struct { first_page: usize, run_count: usize };

/// Takes neighboring page-aligned direct runs inside a preferred range. Each run has separate
/// provenance and unallocated pages in the range remain available to every caller.
pub fn acquireRefillExtent(
    self: *PagePool,
    arena_address: usize,
    count: usize,
    max_runs: usize,
    window: Window,
) ?RefillExtent {
    std.debug.assert(count != 0 and max_runs != 0);
    std.debug.assert(
        !self.large_direct_seen and window.first < window.end and window.end <= self.pages.len,
    );
    var link = &self.free_head;
    while (link.*) |head| {
        if (head >= window.end) return null;
        const run = self.pages[head].free_head;
        const first = @max(head, window.first);
        const available = @min(head + run.page_count, window.end) -| first;
        const runs = @min(available / count, max_runs);
        if (runs != 0) {
            self.takeDirectGroup(link, arena_address, first, count, runs);
            return .{ .first_page = first, .run_count = runs };
        }
        link = &self.pages[head].free_head.next;
    }
    return null;
}

/// Reserve neighboring, same-size runs immediately below a short window allocation. The provider
/// guard keeps all page-map entries stable through the reservation.
pub fn acquireBeforeInWindow(
    self: *PagePool,
    base: usize,
    first: usize,
    count: usize,
    max_runs: usize,
    window: Window,
) ?RefillExtent {
    std.debug.assert(count != 0 and max_runs != 0 and window.contains(first, count));
    var link = &self.free_head;
    while (link.*) |head| {
        if (head >= first) break;
        const end = head + self.pages[head].free_head.page_count;
        if (end == first) {
            const runs = @min(max_runs, (first - @max(head, window.first)) / count);
            if (runs == 0) return null;
            const start = first - runs * count;
            self.takeDirectGroup(link, base, start, count, runs);
            return .{ .first_page = start, .run_count = runs };
        }
        link = &self.pages[head].free_head.next;
    }
    return null;
}

fn takeDirectGroup(
    self: *PagePool,
    link: *?usize,
    base: usize,
    first: usize,
    count: usize,
    runs: usize,
) void {
    self.takePages(link, base, first, count * runs, .direct);
    self.pages[first].direct_head.page_count = count;
    for (1..runs) |offset| {
        const next = first + offset * count;
        self.pages[next] = .{
            .direct_head = .{ .page_count = count, .address = base + next * page_size },
        };
    }
}

/// With the provider guard held, check if separate holes can serve a batch. Count only holes
/// smaller than two minimum requests, then match the widest requests first.
pub fn fitsSeparateShortHoles(self: *const PagePool, counts: []const u8) bool {
    const max_pages = max_short_direct_pages;
    const min_pages = max_pages / 2 + 1;
    var balance: [max_pages - min_pages + 1]isize = @splat(0);
    for (counts) |count| {
        std.debug.assert(count >= min_pages and count <= max_pages);
        balance[count - min_pages] -= 1;
    }
    var next = self.free_head;
    while (next) |head| {
        const run = self.pages[head].free_head;
        const pages = run.page_count;
        if (pages >= min_pages and pages < 2 * min_pages) {
            balance[@min(pages, max_pages) - min_pages] += 1;
        }
        next = run.next;
    }
    var spare: isize = 0;
    var index = balance.len;
    while (index != 0) {
        index -= 1;
        spare += balance[index];
        if (spare < 0) return false;
    }
    return true;
}

pub const TwoHoleBatch = struct {
    prefix_page: u16,
    suffix_page: u16,
    prefix_count: u8,

    comptime {
        std.debug.assert(OrderedDirectReturns.max_data_pages - 1 <= std.math.maxInt(u16));
    }
};

/// After a contiguous batch miss, look for two ordinary holes in the first 32 free runs. The
/// positive request widths sum to `total`. Hold the provider guard through both claims. The caller
/// owns both runs and splits them into individual allocations before exposing them.
pub noinline fn acquireTwoHoleBatch(
    self: *PagePool,
    base: usize,
    total: usize,
    counts: []const u8,
) ?TwoHoleBatch {
    std.debug.assert(self.pages.len <= OrderedDirectReturns.max_data_pages);
    std.debug.assert(
        counts.len >= 2 and counts.len <= total and total <= max_cacheable_direct_pages,
    );

    const Hole = struct { link: *?usize, pages: usize };
    var link = &self.free_head;
    var widest: Hole = .{ .link = link, .pages = 0 };
    var second = widest;
    for (0..batch_probe_extents) |_| {
        const first = link.* orelse break;
        const run = &self.pages[first].free_head;
        if (run.page_count > widest.pages) {
            second = widest;
            widest = .{ .link = link, .pages = run.page_count };
        } else if (run.page_count > second.pages) {
            second = .{ .link = link, .pages = run.page_count };
        }
        link = &run.next;
    }
    if (widest.pages >= total or widest.pages + second.pages < total) return null;

    // The widest two holes can fit any cut that fits two sampled holes. Keep the longest prefix
    // that fits with its suffix, in either order.
    var prefix = widest.link;
    var suffix = second.link;
    var pages: usize = 0;
    var prefix_pages: usize = undefined;
    var prefix_count: usize = 0;
    for (counts[0 .. counts.len - 1], 1..) |count, length| {
        pages += count;
        if (pages > widest.pages) break;
        const rest = total - pages;
        if (rest <= second.pages) {
            prefix = widest.link;
            suffix = second.link;
        } else if (pages <= second.pages and rest <= widest.pages) {
            prefix = second.link;
            suffix = widest.link;
        } else continue;
        prefix_pages = pages;
        prefix_count = length;
    }
    if (prefix_count == 0) return null;

    const prefix_page = prefix.*.?;
    const suffix_page = suffix.*.?;
    const suffix_pages = total - prefix_pages;
    // The later hole's link may live in the earlier hole. Claim the later one first.
    if (prefix_page < suffix_page) {
        self.takePages(suffix, base, suffix_page, suffix_pages, .direct);
        self.takePages(prefix, base, prefix_page, prefix_pages, .direct);
    } else {
        self.takePages(prefix, base, prefix_page, prefix_pages, .direct);
        self.takePages(suffix, base, suffix_page, suffix_pages, .direct);
    }
    if (counts.len > 2) self.large_direct_seen = true;
    return .{
        .prefix_page = @intCast(prefix_page),
        .suffix_page = @intCast(suffix_page),
        .prefix_count = @intCast(prefix_count),
    };
}

pub const BatchReservation = struct { first_page: usize, request_count: usize };

/// Reserve the longest fitting prefix of at least two positive page counts from the largest
/// ordinary free extent. Hold the provider guard and try to fit the entire batch before calling.
pub fn acquireDirectBatchPrefix(
    self: *PagePool,
    base: usize,
    counts: []const u8,
) ?BatchReservation {
    std.debug.assert(counts.len >= 2 and counts[0] != 0 and counts[1] != 0);
    const minimum = @as(usize, counts[0]) + counts[1];
    var link = &self.free_head;
    var fitting: ?*?usize = null;
    var available = minimum - 1;
    while (link.*) |first| {
        const run = &self.pages[first].free_head;
        if (run.page_count > available) {
            fitting = link;
            available = run.page_count;
        }
        link = &run.next;
    }
    const selected = fitting orelse return null;
    var charge: usize = 0;
    var requests: usize = 0;
    for (counts) |count| {
        std.debug.assert(count != 0);
        if (charge + count > available) break;
        charge += count;
        requests += 1;
    }
    const start = selected.*.?;
    self.large_direct_seen = true;
    self.takePages(selected, base, start, charge, .direct);
    return .{ .first_page = start, .request_count = requests };
}

/// Split one exclusively owned direct run into two or more independently owned runs. The positive
/// page counts must cover the original run exactly.
pub fn splitDirectBatch(self: *PagePool, first: usize, counts: []const u8) void {
    std.debug.assert(counts.len >= 2 and counts[0] != 0);
    const run = &self.pages[first].direct_head;
    std.debug.assert(counts[0] < run.page_count);
    const end = first + run.page_count;
    const base = run.address;
    run.page_count = counts[0];
    var next = first + counts[0];
    for (counts[1..]) |count| {
        std.debug.assert(next < end and count != 0 and count <= end - next);
        self.pages[next] = .{
            .direct_head = .{ .page_count = count, .address = base + (next - first) * page_size },
        };
        next += count;
    }
    std.debug.assert(next == end);
}

/// Join two or more whole adjacent live direct runs. The caller exclusively owns every run in the
/// interval and `count` is their total page count.
pub fn joinDirectBatch(self: *PagePool, first: usize, count: usize) void {
    const run = &self.pages[first].direct_head;
    std.debug.assert(count > run.page_count and count <= self.pages.len - first);
    const base = run.address;
    const end = first + count;
    var next = first + run.page_count;
    while (next < end) {
        const pages = self.pages[next].direct_head.page_count;
        std.debug.assert(pages != 0 and pages <= end - next);
        self.pages[next] = .interior;
        next += pages;
    }
    std.debug.assert(next == end);
    run.* = .{ .page_count = count, .address = base };
}

/// Extends an assigned small span under the provider guard. The page before `first` has the same
/// stable span token as the extension.
pub fn extendSmall(
    self: *PagePool,
    arena_address: usize,
    first: usize,
    count: usize,
    descriptor: *SpanProvenance,
) bool {
    std.debug.assert(count != 0 and first != 0);
    std.debug.assert(self.pages[first - 1].small == descriptor);
    const prior = self.findPredecessor(null, first);
    const link = self.linkAfter(prior);
    if (link.* != first or self.pages[first].free_head.page_count < count) return false;
    self.takePages(link, arena_address, first, count, .{ .small = descriptor });
    return true;
}

fn takePages(
    self: *PagePool,
    link: *?usize,
    arena_address: usize,
    first: usize,
    page_count: usize,
    allocation: Allocation,
) void {
    self.assertArenaBase(arena_address);
    const head = link.*.?;
    const run = self.pages[head].free_head;
    const prefix = first - head;
    const after = first + page_count;
    const suffix = run.page_count - prefix - page_count;
    const next: ?usize = if (suffix == 0) run.next else after;
    if (self.free_index.active) {
        if (prefix == 0) {
            self.free_index.remove(head, run.next);
        } else {
            self.free_index.record(head, prefix);
        }
        if (suffix != 0) self.free_index.record(after, suffix);
    }
    if (suffix != 0) self.pages[after] = .{
        .free_head = .{ .page_count = suffix, .next = run.next },
    };
    if (prefix != 0) {
        self.pages[head] = .{ .free_head = .{ .page_count = prefix, .next = next } };
        link.* = head;
    } else {
        self.forgetBatchPredecessor(head);
        link.* = next;
    }
    switch (allocation) {
        .small => |descriptor| @memset(self.pages[first..after], .{ .small = descriptor }),
        .small_overflow => |descriptor| @memset(
            self.pages[first..after],
            .{ .small_overflow = descriptor },
        ),
        .direct => {
            self.pages[first] = .{
                .direct_head = .{
                    .page_count = page_count,
                    .address = arena_address + first * page_size,
                },
            };
        },
    }
}

/// Reserves the next exact run from the first free extent after a direct allocation. Keep one
/// ordinary direct-run extent available and preserve mixed-size placement.
pub fn acquireFollowingDirect(
    self: *PagePool,
    arena_address: usize,
    first: usize,
    count: usize,
) ?*DirectRun {
    if (self.large_direct_seen or self.free_head != first or self.pages[first].free_head
        .page_count < count + max_short_direct_pages) return null;
    const selected = self.acquire(arena_address, count, .fromByteUnits(page_size), .direct).?;
    std.debug.assert(selected == first);
    return &self.pages[selected].direct_head;
}

/// Releases one complete allocated run under exclusive ownership or the provider mutex. Adjacent
/// free runs coalesce. Work touches the newly released map entries and absorbed heads, without
/// rewriting pages that were already free. Caller also retires any small descriptor in this lock.
pub fn release(self: *PagePool, first: usize, page_count: usize) void {
    _ = self.coalesce(self.findPredecessor(null, first), first, page_count);
}

/// Page ranges of detached small spans, prepared by their handle before taking the provider guard.
pub const SmallSpanBatch = struct {
    pub const capacity = 8;
    const Range = struct { first: usize, count: usize };

    ranges: [capacity]Range = undefined,
    len: usize = 0,
    first: usize = std.math.maxInt(usize),
    end: usize = 0,
    count: usize = 0,

    /// Add one of at most eight nonempty, disjoint page ranges with no live small allocations.
    pub fn add(batch: *SmallSpanBatch, first: usize, count: usize) void {
        batch.ranges[batch.len] = .{ .first = first, .count = count };
        batch.len += 1;
        batch.first = @min(batch.first, first);
        batch.end = @max(batch.end, first + count);
        batch.count += count;
    }

    /// Release at least two spans with the provider guard held. The ranges can arrive in any order.
    /// Disjoint spans that fill their bounding interval can return as one extent.
    pub fn release(batch: *const SmallSpanBatch, pool: *PagePool) void {
        std.debug.assert(batch.len > 1);
        if (batch.end - batch.first == batch.count) return pool.release(batch.first, batch.count);

        var cursor = pool.releaseCursor(batch.first);
        for (batch.ranges[0..batch.len]) |range|
            cursor.release(pool, range.first, range.count);
    }
};

// Coalescing can extend the predecessor of the lowest returned page. No range in the batch can
// consume that head, so a return out of order can restart from it.
const ReleaseCursor = struct {
    batch_predecessor: ?usize,
    last_merged: ?usize,

    fn release(cursor: *ReleaseCursor, pool: *PagePool, first: usize, count: usize) void {
        if (cursor.last_merged) |head| {
            if (head >= first) cursor.last_merged = cursor.batch_predecessor;
        }
        const before = pool.findPredecessor(cursor.last_merged, first);
        cursor.last_merged = pool.coalesce(before, first, count);
    }
};

/// Begin returning a batch under one provider guard. Pass the lowest page in the batch.
fn releaseCursor(self: *const PagePool, first: usize) ReleaseCursor {
    const previous = self.findPredecessor(null, first);
    return .{ .batch_predecessor = previous, .last_merged = previous };
}

fn linkAfter(self: *PagePool, head: ?usize) *?usize {
    return if (head) |page| &self.pages[page].free_head.next else &self.free_head;
}

fn findPredecessor(self: *const PagePool, from: ?usize, first: usize) ?usize {
    var previous = from;
    if (self.free_index.active) {
        if (self.free_index.startBefore(first)) |head| {
            if (previous == null or previous.? < head) previous = head;
        }
    }
    var next = if (previous) |head| self.pages[head].free_head.next else self.free_head;
    while (next) |head| {
        if (head >= first) break;
        previous = head;
        next = self.pages[head].free_head.next;
    }
    return previous;
}

// Release at an already located free-list position and return the merged head.
fn coalesce(self: *PagePool, previous: ?usize, first: usize, page_count: usize) usize {
    std.debug.assert(
        page_count != 0 and first < self.pages.len and page_count <= self.pages.len - first,
    );
    std.debug.assert(switch (self.pages[first]) {
        .small, .small_overflow => true,
        .direct_head => |*run| run.page_count == page_count,
        else => false,
    });
    const link = self.linkAfter(previous);
    var next = link.*;
    const end = first + page_count;
    if (next) |head| std.debug.assert(end <= head);
    if (previous) |head| std.debug.assert(head + self.pages[head].free_head.page_count <= first);
    // Small ranges record provenance on their interior pages.
    if (self.pages[first] != .direct_head) @memset(self.pages[first + 1 .. end], .interior);
    var count = page_count;
    if (next) |head| {
        if (end == head) {
            const following = self.pages[head].free_head;
            count += following.page_count;
            next = following.next;
            if (self.free_index.active) self.free_index.remove(head, next);
            self.forgetBatchPredecessor(head);
            self.pages[head] = .interior;
        }
    }
    if (previous) |head| {
        const before = self.pages[head].free_head.page_count;
        if (head + before == first) {
            count += before;
            self.pages[first] = .interior;
            self.pages[head] = .{ .free_head = .{ .page_count = count, .next = next } };
            if (self.free_index.active) self.free_index.record(head, count);
            self.noteBatchExtent(head, count);
            if (count == self.pages.len) self.large_direct_seen = false;
            return head;
        }
    }
    if (count == self.pages.len) self.large_direct_seen = false;
    self.pages[first] = .{ .free_head = .{ .page_count = count, .next = next } };
    if (self.free_index.active) self.free_index.record(first, count);
    self.noteBatchExtent(first, count);
    link.* = first;
    return first;
}

test "the direct batch predecessor preserves exact fit and notices earlier coalescing" {
    try checkBatchPredecessor(false);
    try checkBatchPredecessor(true);
}

fn checkBatchPredecessor(indexed: bool) !void {
    const base = 0x10000;
    const page_count = 1024;
    const alignment: std.mem.Alignment = .fromByteUnits(page_size);
    var pages: [2][page_count]Page = undefined;
    var pools = [_]PagePool{ init(&pages[0], base), init(&pages[1], base) };
    for (&pools) |*pool| {
        pool.prepareFreeIndex();
        _ = pool.openDirectTail(base, 1).?;
        for (1..page_count) |_| _ = pool.takeDirectTail(base, 1).?;
        pool.closeDirectTail();
        for (0..64) |hole|
            pool.release(hole * 3, 1);
        for (256..320) |page|
            pool.release(page, 1);
        for (384..424) |page|
            pool.release(page, 1);
        for (448..460) |page|
            pool.release(page, 1);
        for (768..960) |page|
            pool.release(page, 1);
    }
    const reference = &pools[0];
    const candidate = &pools[1];
    if (indexed) {
        const activating_claim = candidate.acquireShortHole(
            base,
            9,
        ) orelse return error.MissingShortHole;
        candidate.release(activating_claim, 9);
    }
    try std.testing.expectEqual(indexed, candidate.freeIndexActive());
    try std.testing.expectEqual(
        reference.acquire(base, 40, alignment, .direct),
        candidate.acquireDirectBatchExtent(base, 40),
    );
    try std.testing.expectEqual(40, candidate.pages[384].direct_head.page_count);
    try std.testing.expectEqual(189, candidate.free_index.batch_predecessor);
    try std.testing.expectEqual(
        reference.acquire(base, 50, alignment, .direct),
        candidate.acquireDirectBatchExtent(base, 50),
    );
    try std.testing.expectEqual(50, candidate.pages[256].direct_head.page_count);

    for (&pools) |*pool|
        try std.testing.expect(pool.acquireExactDirect(base, 189, 1));
    try std.testing.expectEqual(FreeIndex.empty, candidate.free_index.batch_predecessor);
    try std.testing.expectEqual(
        reference.acquire(base, 40, alignment, .direct),
        candidate.acquireDirectBatchExtent(base, 40),
    );
    try std.testing.expectEqual(40, candidate.pages[768].direct_head.page_count);
    try std.testing.expectEqual(448, candidate.free_index.batch_predecessor);

    for (&pools) |*pool|
        pool.release(447, 1);
    try std.testing.expectEqual(FreeIndex.empty, candidate.free_index.batch_predecessor);
    try std.testing.expectEqual(
        reference.acquire(base, 256, alignment, .direct),
        candidate.acquireDirectBatchExtent(base, 256),
    );
    try std.testing.expectEqual(447, candidate.free_index.batch_predecessor);

    for (&pools) |*pool| {
        for (1..40) |page| {
            if (page % 3 != 0) pool.release(page, 1);
        }
    }
    try std.testing.expectEqual(FreeIndex.empty, candidate.free_index.batch_predecessor);
    try std.testing.expectEqual(
        reference.acquire(base, 40, alignment, .direct),
        candidate.acquireDirectBatchExtent(base, 40),
    );
    try std.testing.expectEqual(40, candidate.pages[0].direct_head.page_count);
    try std.testing.expectEqual(indexed, candidate.freeIndexActive());
}

test "indexed free runs keep their placement through fragmentation and tail claims" {
    const base = 0x12000;
    const page_count = 1024;
    var map: [2][page_count]Page = undefined;
    var pools = [_]PagePool{ init(&map[0], base), init(&map[1], base) };
    pools[1].prepareFreeIndex();

    const openings = 2 * FreeIndex.search_limit;
    for (&pools) |*pool| {
        try std.testing.expectEqual(base, @intFromPtr(pool.openDirectTail(base, 1).?));
        for (1..openings) |page|
            try std.testing.expectEqual(
                base + page * page_size,
                @intFromPtr(pool.takeDirectTail(base, 1).?),
            );
        pool.closeDirectTail();
        for (0..openings / 2) |index|
            pool.release(2 * index, 1);
        const first = pool.acquireShortHole(base, 2).?;
        try std.testing.expectEqual(openings, first);
        pool.release(first, 2);
        for (0..openings / 2) |index|
            pool.release(2 * index + 1, 1);

        // The index now also follows a detached and restored tail.
        try std.testing.expectEqual(base, @intFromPtr(pool.openDirectTail(base, 7).?));
        try std.testing.expectEqual(
            base + 7 * page_size,
            @intFromPtr(pool.takeDirectTail(base, 11).?),
        );
        pool.closeDirectTail();
        pool.release(7, 11);
        pool.release(0, 7);
    }
    try std.testing.expect(!pools[0].freeIndexActive());
    try std.testing.expect(pools[1].freeIndexActive());

    var state = std.Random.DefaultPrng.init(0x8567ea0a);
    const random = state.random();
    var used: [page_count]bool = @splat(false);
    var live: [128]?TestRun = @splat(null);
    var descriptors: [live.len]u8 = undefined;
    for (0..4096) |operation| {
        const slot = random.uintLessThan(usize, live.len);
        if (live[slot]) |run| {
            for (&pools) |*pool|
                pool.release(run.first, run.count);
            @memset(used[run.first..][0..run.count], false);
            live[slot] = null;
        } else {
            const count = random.uintLessThan(usize, max_short_direct_pages) + 1;
            const alignment = std.mem.Alignment.fromByteUnits(
                page_size << random.uintLessThan(std.math.Log2Int(usize), 4),
            );
            const small: Allocation = .{ .small = @ptrCast(&descriptors[slot]) };
            const allocation: Allocation = if (operation % 4 == 3) small else .direct;
            var locations: [2]?usize = undefined;
            for (&pools, &locations) |*pool, *first| {
                first.* = switch (operation % 4) {
                    0, 1 => pool.acquireShortHole(base, count),
                    2 => pool.acquireHighAligned(base, count, alignment, .direct),
                    3 => pool.acquire(base, count, alignment, allocation),
                    else => unreachable,
                };
            }
            try std.testing.expectEqual(locations[0], locations[1]);
            if (locations[1]) |first| {
                @memset(used[first..][0..count], true);
                live[slot] = .{ .first = first, .count = count, .allocation = allocation };
            }
        }
        if (operation % 64 == 0) try checkMap(&pools[1], base, &used, &live);
    }
    for (&live) |*slot| {
        if (slot.*) |run| {
            for (&pools) |*pool|
                pool.release(run.first, run.count);
            @memset(used[run.first..][0..run.count], false);
            slot.* = null;
        }
    }
    try checkMap(&pools[1], base, &used, &live);
}

test "competing tail claims and closure leave disjoint runs and one free suffix" {
    const base = 0x12000;
    const Claimant = struct {
        pool: *PagePool,
        start: *std.Io.Event,
        close: *std.Io.Event,
        first_claim: std.Io.Event = .unset,
        counts: [2]usize,
        claimed: [2]?[*]u8 = undefined,

        fn run(self: *@This()) void {
            self.start.waitUncancelable(std.testing.io);
            self.claimed[0] = self.pool.takeDirectTail(base, self.counts[0]);
            self.first_claim.set(std.testing.io);
            self.close.waitUncancelable(std.testing.io);
            self.claimed[1] = self.pool.takeDirectTail(base, self.counts[1]);
        }
    };

    var watchdog: test_sync.Watchdog = .{ .name = "competing direct tail claims" };
    try watchdog.start();
    defer watchdog.finish();
    var pages: [128]Page = undefined;
    var pool = init(&pages, base);
    try std.testing.expect(pool.mutex.tryLock());
    defer pool.mutex.unlock();
    const head = pool.openDirectTail(base, 3) orelse return error.MissingTail;
    try std.testing.expectEqual(base, @intFromPtr(head));

    var start: std.Io.Event = .unset;
    var close: std.Io.Event = .unset;
    var claimants = [_]Claimant{
        .{ .pool = &pool, .start = &start, .close = &close, .counts = .{ 5, 11 } },
        .{ .pool = &pool, .start = &start, .close = &close, .counts = .{ 7, 13 } },
    };
    var threads: [claimants.len]std.Thread = undefined;
    var started: usize = 0;
    defer {
        start.set(std.testing.io);
        close.set(std.testing.io);
        for (threads[0..started]) |thread|
            thread.join();
    }
    for (&claimants, &threads) |*claimant, *thread| {
        thread.* = try std.Thread.spawn(.{}, Claimant.run, .{claimant});
        started += 1;
    }

    start.set(std.testing.io);
    for (&claimants) |*claimant|
        try test_sync.waitFor(&claimant.first_claim, "first direct tail claim");
    close.set(std.testing.io);
    pool.closeDirectTail();
    for (threads) |thread|
        thread.join();
    started = 0;

    try std.testing.expectEqual(null, pool.takeDirectTail(base, 1));
    var live: [1 + 2 * claimants.len]?TestRun = @splat(null);
    live[0] = .{ .first = 0, .count = 3, .allocation = .direct };
    var used: [pages.len]bool = @splat(false);
    @memset(used[0..3], true);
    var next: usize = 1;
    var charged: usize = 3;
    for (claimants) |claimant| {
        try std.testing.expect(claimant.claimed[0] != null);
        for (claimant.claimed, claimant.counts) |attempt, count| {
            const result = attempt orelse continue;
            const first = (@intFromPtr(result) - base) / page_size;
            const range = used[first..][0..count];
            try std.testing.expect(std.mem.allEqual(bool, range, false));
            @memset(range, true);
            live[next] = .{ .first = first, .count = count, .allocation = .direct };
            next += 1;
            charged += count;
        }
    }
    try std.testing.expectEqual(charged, pool.free_head);
    try checkMap(&pool, base, &used, &live);
}

const TailClaimPause = struct {
    threadlocal var current: ?*TailClaimPause = null;

    const count = 7;
    pool: *PagePool,
    base: usize,
    advanced: std.Io.Event = .unset,
    write: std.Io.Event = .unset,
    memory: ?[*]u8 = null,

    fn beforeHeadWrite(self: *TailClaimPause) void {
        self.advanced.set(std.testing.io);
        self.write.waitUncancelable(std.testing.io);
    }

    fn claim(self: *TailClaimPause) void {
        current = self;
        defer current = null;
        self.memory = self.pool.takeDirectTail(self.base, count);
    }
};

test "a successful tail claim can write its head after the suffix closes" {
    const base = 0x12000;
    const first_count = 3;
    const suffix = first_count + TailClaimPause.count;
    var pages: [128]Page = undefined;
    var pool = init(&pages, base);
    try std.testing.expect(pool.mutex.tryLock());
    defer pool.mutex.unlock();
    _ = pool.openDirectTail(base, first_count) orelse return error.MissingTail;

    var watchdog: test_sync.Watchdog = .{ .name = "late direct tail head" };
    try watchdog.start();
    defer watchdog.finish();
    var pause: TailClaimPause = .{ .pool = &pool, .base = base };
    {
        const worker = try std.Thread.spawn(.{}, TailClaimPause.claim, .{&pause});
        defer worker.join();
        defer pause.write.set(std.testing.io);
        try test_sync.waitFor(&pause.advanced, "tail cursor advanced before the head write");
        try std.testing.expectEqual(.interior, std.meta.activeTag(pages[first_count]));
        pool.closeDirectTail();
        try std.testing.expectEqual(suffix, pool.free_head);
        try std.testing.expectEqual(null, pool.takeDirectTail(base, 1));
    }
    const first_address: [*]u8 = @ptrFromInt(base + first_count * page_size);
    try std.testing.expectEqual(first_address, pause.memory);
    try std.testing.expectEqual(TailClaimPause.count, pages[first_count].direct_head.page_count);
    try std.testing.expectEqual(pages.len - suffix, pages[suffix].free_head.page_count);
}

test "short placement fills an exact hole before splitting a wider one" {
    var pages: [64]Page = undefined;
    const base = 0x100000;
    var pool = init(&pages, base);
    const aligned: std.mem.Alignment = .fromByteUnits(page_size);
    const wide = pool.acquire(base, 16, aligned, .direct).?;
    _ = pool.acquire(base, 1, aligned, .direct).?;
    const exact = pool.acquire(base, 12, aligned, .direct).?;
    _ = pool.acquire(base, 1, aligned, .direct).?;
    pool.release(wide, 16);
    pool.release(exact, 12);
    try std.testing.expectEqual(exact, pool.acquireShortHole(base, 12));
    try std.testing.expectEqual(wide, pool.acquire(base, 16, aligned, .direct));
}

test "a small-span batch can return ranges out of order" {
    var pages: [24]Page = undefined;
    const base = 0x100000;
    var pool = init(&pages, base);
    var descriptor: u8 = 0;
    const small: Allocation = .{ .small = @ptrCast(&descriptor) };
    const prefix = pool.acquire(base, 2, .@"1", small).?;
    const early = pool.acquire(base, 3, .@"1", small).?;
    const gap = pool.acquire(base, 4, .@"1", small).?;
    const middle = pool.acquire(base, 8, .@"1", small).?;
    const last = pool.acquire(base, 4, .@"1", small).?;
    const fence = pool.acquire(base, 3, .@"1", small).?;
    pool.release(prefix, 2);
    pool.release(gap, 4);

    var batch: SmallSpanBatch = .{};
    batch.add(last, 4);
    batch.add(middle, 8);
    batch.add(early, 3);
    batch.release(&pool);

    try std.testing.expectEqual(@as(?usize, prefix), pool.free_head);
    try std.testing.expectEqual(21, pool.pages[prefix].free_head.page_count);
    try std.testing.expectEqual(null, pool.pages[prefix].free_head.next);
    try std.testing.expect(pool.pages[last] == .interior);
    try std.testing.expect(pool.pages[gap] == .interior);
    try std.testing.expect(pool.pages[fence] == .small);
}

test "an adjacent small-span batch clears every old assignment at once" {
    var pages: [24]Page = undefined;
    const base = 0x100000;
    var pool = init(&pages, base);
    var descriptor: u8 = 0;
    const small: Allocation = .{ .small = @ptrCast(&descriptor) };
    const first = pool.acquire(base, 5, .@"1", small).?;
    const second = pool.acquire(base, 7, .@"1", small).?;
    const fence = pool.acquire(base, 4, .@"1", small).?;
    var batch: SmallSpanBatch = .{};
    batch.add(second, 7);
    batch.add(first, 5);
    batch.release(&pool);

    try std.testing.expectEqual(@as(?usize, first), pool.free_head);
    try std.testing.expectEqual(12, pool.pages[first].free_head.page_count);
    for (pool.pages[first + 1 .. fence]) |entry|
        try std.testing.expect(entry == .interior);
    try std.testing.expect(pool.pages[fence] == .small);
    try std.testing.expectEqual(@as(?usize, fence + 4), pool.pages[first].free_head.next);
}

const TestRun = struct { first: usize, count: usize, allocation: Allocation };

fn referenceFit(
    used: []const bool,
    base: usize,
    count: usize,
    alignment: usize,
    allocation: Allocation,
    large_direct_seen: bool,
) ?usize {
    const short_run_limit = 16;
    const cacheable_run_limit = 256;
    if (count == 0 or count > used.len) return null;
    var first_fit: ?usize = null;
    var last_fit: ?usize = null;
    var smallest_fit: ?usize = null;
    var smallest_extent: usize = short_run_limit + 1;
    for (0..used.len - count + 1) |first| {
        if ((base + first * 4096) % alignment != 0) continue;
        for (used[first..][0..count]) |occupied| {
            if (occupied) break;
        } else {
            const short = count <= short_run_limit;
            if (allocation != .direct or count > cacheable_run_limit or (short and
                !large_direct_seen)) return first;
            if (first_fit == null) first_fit = first;
            last_fit = first;
            var low = first;
            var high = first + count;
            while (low != 0 and !used[low - 1]) : (low -= 1) {}
            while (high != used.len and !used[high]) : (high += 1) {}
            const extent = high - low;
            if (!short and extent == count) return first;
            if (extent < smallest_extent) {
                smallest_extent = extent;
                smallest_fit = first;
            }
        }
    }
    return if (count <= short_run_limit) smallest_fit orelse last_fit else first_fit;
}

fn checkMap(pool: *const PagePool, base: usize, used: []const bool, live: []const ?TestRun) !void {
    var next = pool.free_head;
    var page: usize = 0;
    while (page < used.len) {
        if (used[page]) {
            page += 1;
            continue;
        }
        const first = page;
        while (page < used.len and !used[page]) : (page += 1) {}
        try std.testing.expectEqual(@as(?usize, first), next);
        try std.testing.expectEqual(page - first, pool.pages[first].free_head.page_count);
        next = pool.pages[first].free_head.next;
        for (pool.pages[first + 1 .. page]) |entry|
            try std.testing.expect(entry == .interior);
    }
    try std.testing.expectEqual(null, next);
    for (live) |item| if (item) |run| {
        for (run.first..run.first + run.count) |index| switch (run.allocation) {
            .small => |descriptor| try std.testing.expectEqual(descriptor, pool.pages[index].small),
            .small_overflow => |descriptor| try std.testing.expectEqual(
                descriptor,
                pool.pages[index].small_overflow,
            ),
            .direct => if (index == run.first) {
                const head = pool.pages[index].direct_head;
                try std.testing.expectEqual(run.count, head.page_count);
                try std.testing.expectEqual(base + index * page_size, head.address);
            } else {
                try std.testing.expect(pool.pages[index] == .interior);
            },
        };
    };
}

test "page placement and free intervals match a bitmap oracle" {
    // Page-aligned and 8 KiB-aligned, but not aligned to 64 KiB or several requested alignments.
    const base = 0x12000;
    var pages: [80]Page = undefined;
    var pool = init(&pages, base);
    var used: [80]bool = @splat(false);
    var live: [64]?TestRun = @splat(null);
    var descriptors: [64]u8 = undefined;
    var large_direct_seen = false;
    var random_state = std.Random.DefaultPrng.init(0x19b4d372);
    const random = random_state.random();
    for (0..3000) |operation| {
        const slot = random.uintLessThan(usize, live.len);
        if (live[slot]) |run| {
            pool.release(run.first, run.count);
            @memset(used[run.first..][0..run.count], false);
            live[slot] = null;
            if (std.mem.indexOfScalar(bool, &used, true) == null) large_direct_seen = false;
        } else {
            const count = random.uintLessThan(usize, 23) + 1;
            const alignment = @as(usize, 4096) << @intCast(random.uintLessThan(usize, 7));
            const allocation: Allocation = if (operation % 2 == 0) .direct else .{
                .small = @ptrCast(&descriptors[slot]),
            };
            const expected = referenceFit(
                &used,
                base,
                count,
                alignment,
                allocation,
                large_direct_seen,
            );
            const saved = pages;
            const actual = pool.acquire(base, count, .fromByteUnits(alignment), allocation);
            try std.testing.expectEqual(expected, actual);
            if (actual) |first| {
                @memset(used[first..][0..count], true);
                live[slot] = .{ .first = first, .count = count, .allocation = allocation };
                if (allocation == .direct and count > 16) large_direct_seen = true;
            } else try std.testing.expectEqualDeep(saved, pages);
        }
        try std.testing.expectEqual(large_direct_seen, pool.large_direct_seen);
        try checkMap(&pool, base, &used, &live);
    }
    for (&live) |*item| if (item.*) |run| {
        pool.release(run.first, run.count);
        @memset(used[run.first..][0..run.count], false);
        item.* = null;
        try checkMap(&pool, base, &used, &live);
    };
    try std.testing.expectEqual(80, pages[0].free_head.page_count);
}

test "only cacheable large runs prefer an exact hole to an earlier fit" {
    const base = 0x12000;
    var pages: [640]Page = undefined;
    var descriptor: u8 = 0;
    const small: Allocation = .{ .small = @ptrCast(&descriptor) };
    for ([_]usize{ 255, 256, 257 }) |count| {
        var pool = init(&pages, base);
        try std.testing.expectEqual(0, pool.acquire(base, pages.len, .@"1", small));
        pool.release(0, 300);
        pool.release(320, count);
        var used: [pages.len]bool = @splat(true);
        @memset(used[0..300], false);
        @memset(used[320..][0..count], false);
        const expected = referenceFit(&used, base, count, page_size, .direct, false);
        try std.testing.expectEqual(expected, pool.acquire(base, count, .@"1", .direct));
        try std.testing.expectEqual(count <= 256, pool.large_direct_seen);
    }
}

test "published returns match individual coalescing at the ordered drain boundaries" {
    const cases = [_]struct {
        runs: usize,
        pages: usize,
        active: bool,
    }{
        .{ .runs = 32, .pages = 128, .active = false },
        .{ .runs = 33, .pages = 128, .active = false },
        .{ .runs = 33, .pages = 128, .active = true },
        .{ .runs = 33, .pages = OrderedDirectReturns.max_data_pages, .active = true },
        .{ .runs = 33, .pages = OrderedDirectReturns.max_data_pages + 1, .active = true },
    };
    const base = 0x100000;
    for (cases) |case| {
        const actual_pages = try std.testing.allocator.alloc(Page, case.pages);
        defer std.testing.allocator.free(actual_pages);
        const expected_pages = try std.testing.allocator.alloc(Page, case.pages);
        defer std.testing.allocator.free(expected_pages);
        var actual = init(actual_pages, base);
        var individual = init(expected_pages, base);
        actual.prepareFreeIndex();
        if (case.active) actual.indexFreeRuns();

        // Leave every other separator free. The final run occupies the arena's last page.
        const first = case.pages - 2 * case.runs;
        for (0..case.runs) |index| {
            const run = first + 2 * index + 1;
            try std.testing.expect(actual.acquireExactDirect(base, run, 1));
            try std.testing.expect(individual.acquireExactDirect(base, run, 1));
            if (index % 2 == 0) {
                try std.testing.expect(actual.acquireExactDirect(base, run - 1, 1));
                try std.testing.expect(individual.acquireExactDirect(base, run - 1, 1));
            }
        }
        for (0..case.runs) |order| {
            const run = first + 2 * (17 * order % case.runs) + 1;
            actual.returned_direct.push(&actual.pages[run].direct_head);
            individual.release(run, 1);
        }

        actual.drainDirectReturns(base);
        try std.testing.expectEqualDeep(expected_pages, actual_pages);
        try std.testing.expectEqual(individual.free_head, actual.free_head);
        try std.testing.expectEqual(case.active, actual.freeIndexActive());
    }
}

test "page splitting uses absolute alignment and refusals preserve metadata" {
    var pages: [40]Page = undefined;
    const base = 0x12000;
    var pool = init(&pages, base);
    const alignment: std.mem.Alignment = .fromByteUnits(32768);
    const large = pool.acquire(base, 17, .@"1", .direct).?;
    try std.testing.expectEqual(0, large);
    const first = pool.acquire(base, 3, alignment, .direct).?;
    try std.testing.expectEqual(30, first);
    try std.testing.expectEqual(13, pages[17].free_head.page_count);
    try std.testing.expectEqual(33, pages[17].free_head.next);
    try std.testing.expectEqual(7, pages[33].free_head.page_count);
    var descriptor: u8 = undefined;
    const prefix = pool.acquire(base, 6, .@"1", .{ .small = @ptrCast(&descriptor) }).?;
    try std.testing.expectEqual(17, prefix);
    const saved = pages;
    try std.testing.expectEqual(null, pool.acquire(base, 12, .@"1", .direct));
    try std.testing.expectEqual(null, pool.acquire(base, std.math.maxInt(usize), .@"1", .direct));
    const high: std.mem.Alignment = .fromByteUnits(@as(usize, 1) << (@bitSizeOf(usize) - 1));
    try std.testing.expectEqual(null, pool.acquire(base, 1, high, .direct));
    try std.testing.expectEqualDeep(saved, pages);
    pool.release(first, 3);
    pool.release(prefix, 6);
    pool.release(large, 17);
    try std.testing.expectEqual(40, pages[0].free_head.page_count);
    try std.testing.expectEqual(null, pages[0].free_head.next);
    const after_recovery = pool.acquire(base, 3, alignment, .direct).?;
    try std.testing.expectEqual(6, after_recovery);
    pool.release(after_recovery, 3);

    var empty = init(pages[0..0], base);
    try std.testing.expectEqual(null, empty.free_head);
    try std.testing.expectEqual(null, empty.acquire(base, 1, .@"1", .direct));
    try std.testing.expectEqual(null, pool.acquire(base, 0, .@"1", .direct));
    var last_page: [1]Page = undefined;
    const last_base = std.math.maxInt(usize) - 8191;
    var last = init(&last_page, last_base);
    const last_saved = last_page;
    // This complete one-page arena fits usize, but rounding its base to 16 KiB overflows.
    try std.testing.expectEqual(null, last.acquire(last_base, 1, .fromByteUnits(16384), .direct));
    try std.testing.expectEqualDeep(last_saved, last_page);
}

test "wide reservation gaps find aligned edges and reject a changed fit" {
    const base = 0x30000;
    const alignment: std.mem.Alignment = .fromByteUnits(16 * page_size);
    const start = 16;
    const count = 48;
    const span_pages = 4;
    for ([_]usize{ start, 32, start + count - span_pages }) |span_first| {
        var pages: [80]Page = undefined;
        var pool = PagePool.init(&pages, base);
        var descriptor: u8 = 0;
        const small: Allocation = .{ .small = @ptrCast(&descriptor) };
        try std.testing.expectEqual(@as(?usize, 0), pool.acquire(base, start, .@"1", small));
        try std.testing.expectEqual(
            @as(?usize, start + count),
            pool.acquireHighAligned(base, 16, .@"1", small),
        );
        const left = span_first - start;
        if (left != 0) try std.testing.expectEqual(
            @as(?usize, start),
            pool.acquire(base, left, .@"1", small),
        );
        try std.testing.expectEqual(
            @as(?usize, span_first),
            pool.acquire(base, span_pages, .@"1", small),
        );
        if (left != 0) pool.release(start, left);

        try std.testing.expectEqual(null, pool.acquire(base, count, alignment, .direct));
        const gaps = pool.reservationGaps(base, count, alignment, 16);
        try std.testing.expect(gaps.coveredBy(span_first, span_pages));
        try std.testing.expect(pool.fitsAfterSpanReturn(
            base,
            span_first,
            span_pages,
            count,
            alignment,
        ));
        const other = pool.acquireHighAligned(base, 1, .@"1", small).?;
        try std.testing.expect(!pool.fitsAfterSpanReturn(
            base,
            span_first,
            span_pages,
            count,
            alignment,
        ));
        pool.release(other, 1);
        pool.release(span_first, span_pages);
        try std.testing.expectEqual(
            @as(?usize, start),
            pool.acquire(base, count, alignment, .direct),
        );
    }
}

test "two ordinary holes admit a batch in either address order" {
    const cases = [_]struct {
        widths: [2]usize,
        counts: []const u8,
        prefix: usize,
        prefix_pages: usize,
        prefix_count: usize,
    }{
        .{
            .widths = .{ 29, 17 },
            .counts = &.{ 9, 15, 16 },
            .prefix = 0,
            .prefix_pages = 24,
            .prefix_count = 2,
        },
        .{
            .widths = .{ 17, 29 },
            .counts = &.{ 9, 15, 16 },
            .prefix = 1,
            .prefix_pages = 24,
            .prefix_count = 2,
        },
        .{
            .widths = .{ 23, 31 },
            .counts = &.{ 11, 12, 16, 15 },
            .prefix = 0,
            .prefix_pages = 23,
            .prefix_count = 2,
        },
        .{
            .widths = .{ 21, 22 },
            .counts = &.{ 16, 16 },
            .prefix = 1,
            .prefix_pages = 16,
            .prefix_count = 1,
        },
    };
    const base = 0x100000;
    const fence_pages = 17;
    for (cases) |case| {
        var pages: [96]Page = undefined;
        var pool = init(&pages, base);
        const starts = [2]usize{ 0, case.widths[0] + fence_pages };
        const tail = starts[1] + case.widths[1];
        try std.testing.expect(pool.acquireExactDirect(base, case.widths[0], fence_pages));
        try std.testing.expect(pool.acquireExactDirect(base, tail, pages.len - tail));
        var total: usize = 0;
        for (case.counts) |count| total += count;

        const holes = pool.acquireTwoHoleBatch(base, total, case.counts).?;
        const prefix = starts[case.prefix];
        const suffix = starts[1 - case.prefix];
        const suffix_pages = total - case.prefix_pages;
        try std.testing.expectEqual(prefix, holes.prefix_page);
        try std.testing.expectEqual(suffix, holes.suffix_page);
        try std.testing.expectEqual(case.prefix_count, holes.prefix_count);
        try std.testing.expectEqual(case.prefix_pages, pool.pages[prefix].direct_head.page_count);
        try std.testing.expectEqual(suffix_pages, pool.pages[suffix].direct_head.page_count);
        try std.testing.expectEqual(fence_pages, pool.pages[case.widths[0]].direct_head.page_count);
        try std.testing.expectEqual(pages.len - tail, pool.pages[tail].direct_head.page_count);

        pool.release(prefix, case.prefix_pages);
        pool.release(suffix, suffix_pages);
        pool.release(case.widths[0], fence_pages);
        pool.release(tail, pages.len - tail);
        try std.testing.expectEqual(pages.len, pool.pages[0].free_head.page_count);
        try std.testing.expect(!pool.large_direct_seen);
    }
}

test "a two-hole batch samples the final in-bound extent and skips the next" {
    const base = 0x12000;
    const widths = [_]u8{ 10, 12, 14 };
    for ([_]usize{ batch_probe_extents, batch_probe_extents + 1 }) |position| {
        var pages: [192]Page = undefined;
        var pool = init(&pages, base);
        _ = pool.openDirectTail(base, 1) orelse return error.MissingTail;
        for (1..pages.len) |_| {
            _ = pool.takeDirectTail(base, 1) orelse return error.MissingTailClaim;
        }
        pool.closeDirectTail();
        for (0..22) |page|
            pool.release(page, 1);
        for (0..position - 2) |index|
            pool.release(32 + index * 2, 1);
        const second = 32 + (position - 2) * 2;
        for (second..second + 14) |page|
            pool.release(page, 1);

        const found = pool.acquireTwoHoleBatch(base, 36, &widths);
        if (position == batch_probe_extents) {
            const placement = found orelse return error.MissedLastSample;
            try std.testing.expectEqual(0, placement.prefix_page);
            try std.testing.expectEqual(second, placement.suffix_page);
            try std.testing.expectEqual(2, placement.prefix_count);
        } else {
            try std.testing.expectEqual(null, found);
            try std.testing.expectEqual(22, pages[0].free_head.page_count);
            try std.testing.expectEqual(14, pages[second].free_head.page_count);
        }
    }
}

test "an unmatched two-hole batch leaves ordinary extents available" {
    const base = 0x100000;
    var pages: [96]Page = undefined;
    var pool = init(&pages, base);
    try std.testing.expect(pool.acquireExactDirect(base, 22, 17));
    try std.testing.expect(pool.acquireExactDirect(base, 61, 35));
    const before = pages;
    try std.testing.expectEqual(null, pool.acquireTwoHoleBatch(base, 41, &.{ 9, 16, 16 }));
    try std.testing.expectEqual(0, pool.free_head.?);
    try std.testing.expectEqualDeep(before, pages);
    try std.testing.expect(!pool.large_direct_seen);
}

test "window refill reserves individually returnable runs beside the first claim" {
    var pages: [128]Page = undefined;
    const base = 0x100000;
    var pool = init(&pages, base);
    const window: Window = .{ .first = 24, .end = 72 };
    const count = 8;
    const first = pool.acquireInWindow(base, count, .@"1", window, .direct).?;
    try std.testing.expectEqual(64, first);
    const group = pool.acquireBeforeInWindow(base, first, count, 8, window).?;
    try std.testing.expectEqual(24, group.first_page);
    try std.testing.expectEqual(5, group.run_count);
    try std.testing.expectEqual(24, pages[0].free_head.page_count);
    try std.testing.expectEqual(56, pages[72].free_head.page_count);
    for (0..group.run_count) |index| {
        const page = group.first_page + index * count;
        try std.testing.expectEqual(count, pages[page].direct_head.page_count);
        try std.testing.expectEqual(base + page * page_size, pages[page].direct_head.address);
        pool.release(page, count);
    }
    pool.release(first, count);
    try std.testing.expectEqual(pages.len, pages[0].free_head.page_count);
    try std.testing.expectEqual(null, pages[0].free_head.next);
}

test "coalescing into a preceding range restores small direct first fit" {
    var pages: [40]Page = undefined;
    const base = page_size;
    var pool = init(&pages, base);
    const first = pool.acquire(base, 1, .@"1", .direct).?;
    const second = pool.acquire(base, 17, .@"1", .direct).?;
    try std.testing.expectEqual(0, first);
    try std.testing.expectEqual(1, second);
    pool.release(first, 1);
    pool.release(second, 17);
    try std.testing.expectEqual(40, pages[0].free_head.page_count);
    try std.testing.expectEqual(0, pool.acquire(base, 2, .@"1", .direct));
}

test "absolute lookup follows the bound arena across page boundaries" {
    if (!absolute_index_enabled) return error.SkipZigTest;
    const high = std.math.maxInt(usize) - (7 * page_size - 1);
    var pages: [4]Page = undefined;
    for ([_]usize{ 0x1000_0000, high }) |base| {
        var pool = init(&pages, base);
        for (&pages, 0..) |*entry, index| {
            const start = base + index * page_size;
            try std.testing.expectEqual(entry, pool.pageAtAddress(start));
            try std.testing.expectEqual(entry, pool.pageAtAddress(start + page_size - 1));
        }
    }
}

test "wide reservation pairs identify adjacent and separated aligned blockers" {
    const base = 0x30000;
    const start = 16;
    const count = 48;
    const alignment: std.mem.Alignment = .fromByteUnits(16 * page_size);
    const cases = [_][2]Window{
        .{ .{ .first = 0, .end = 2 }, .{ .first = 2, .end = 4 } },
        .{ .{ .first = 40, .end = 44 }, .{ .first = 44, .end = 48 } },
        .{ .{ .first = 20, .end = 24 }, .{ .first = 24, .end = 28 } },
        .{ .{ .first = 0, .end = 4 }, .{ .first = 44, .end = 48 } },
        .{ .{ .first = 0, .end = 4 }, .{ .first = 20, .end = 24 } },
        .{ .{ .first = 12, .end = 16 }, .{ .first = 44, .end = 48 } },
        .{ .{ .first = 12, .end = 16 }, .{ .first = 28, .end = 32 } },
    };
    for (cases) |ranges| {
        var pages: [80]Page = undefined;
        var pool = init(&pages, base);
        var descriptor: u8 = 0;
        try std.testing.expectEqual(
            0,
            pool.acquire(base, pages.len, .@"1", .{ .small = @ptrCast(&descriptor) }),
        );
        var spans: [2]Window = undefined;
        var cursor: usize = start;
        for (ranges, &spans) |range, *span| {
            span.* = .{ .first = start + range.first, .end = start + range.end };
            if (cursor < span.first) pool.release(cursor, span.first - cursor);
            cursor = span.end;
        }
        if (cursor < start + count) pool.release(cursor, start + count - cursor);

        const pairs = pool.reservationPairs(base, count, alignment, 4);
        for (pairs.items()) |probe| {
            if (spans[0].contains(probe.left, 1) and spans[1].contains(probe.right, 1)) break;
        } else return error.MissingReservationPair;

        try std.testing.expect(pool.fitsAfterSpanPairReturn(
            base,
            spans[0],
            spans[1],
            count,
            alignment,
        ));
        const taken = pool.acquire(base, 1, .@"1", .direct).?;
        try std.testing.expect(!pool.fitsAfterSpanPairReturn(
            base,
            spans[0],
            spans[1],
            count,
            alignment,
        ));
        pool.release(taken, 1);
        for (spans) |span|
            pool.release(span.first, span.end - span.first);
        try std.testing.expectEqual(start, pool.acquire(base, count, alignment, .direct));
    }
}

test "wide return window includes the best aligned free coverage" {
    const base = 0x30000;
    var pages: [128]Page = undefined;
    var pool = init(&pages, base);
    var descriptor: u8 = 0;
    try std.testing.expectEqual(
        0,
        pool.acquire(base, pages.len, .@"1", .{ .small = @ptrCast(&descriptor) }),
    );
    pool.release(22, 8);
    pool.release(35, 45);
    pool.release(96, 25);
    const alignment: std.mem.Alignment = .fromByteUnits(16 * page_size);
    const choice = pool.reservationWindow(base, 64, alignment, 11).?;
    try std.testing.expectEqual(Window{ .first = 16, .end = 80 }, choice.range);
    try std.testing.expectEqual(11, choice.missing);
    try std.testing.expectEqual(null, pool.reservationWindow(base, 64, alignment, 10));
    try std.testing.expectEqual(null, pool.reservationWindow(base, 96, alignment, 48));
    try std.testing.expectEqual(null, pool.reservationWindow(base, 129, alignment, 64));
}

test "wide return window keeps the first anchor and first aligned fit on ties" {
    const base = 0x30000;
    const alignment: std.mem.Alignment = .fromByteUnits(8 * page_size);
    var pages: [112]Page = undefined;
    var pool = init(&pages, base);
    var descriptor: u8 = 0;
    try std.testing.expectEqual(
        0,
        pool.acquire(base, pages.len, .@"1", .{ .small = @ptrCast(&descriptor) }),
    );
    pool.release(16, 24);
    pool.release(64, 24);

    const choice = pool.reservationWindow(base, 32, alignment, 8) orelse return error.MissingWindow;
    try std.testing.expectEqual(Window{ .first = 8, .end = 40 }, choice.range);
    try std.testing.expectEqual(8, choice.missing);
    try std.testing.expectEqual(null, pool.reservationWindow(base, 32, alignment, 7));
}

test "wide return window ignores extents beyond its scan bound" {
    const base = 0x30000;
    var pages: [112]Page = undefined;
    var descriptor: u8 = 0;
    for ([_]usize{ 31, 32 }) |earlier| {
        var pool = init(&pages, base);
        try std.testing.expectEqual(
            0,
            pool.acquire(base, pages.len, .@"1", .{ .small = @ptrCast(&descriptor) }),
        );
        for (0..earlier) |index|
            pool.release(index * 2, 1);
        pool.release(80, 24);

        const choice = pool.reservationWindow(base, 32, .@"1", 8);
        if (earlier == 31) {
            try std.testing.expectEqual(Window{ .first = 72, .end = 104 }, choice.?.range);
            try std.testing.expectEqual(8, choice.?.missing);
        } else try std.testing.expectEqual(null, choice);
    }
}

test "an exact direct claim splits a free run and leaves an occupied address live" {
    const base = 0x40000;
    var pages: [64]Page = undefined;
    var pool = init(&pages, base);
    try std.testing.expect(pool.acquireExactDirect(base, 16, 8));
    try std.testing.expect(!pool.acquireExactDirect(base, 16, 8));
    try std.testing.expect(!pool.acquireExactDirect(base, 12, 8));
    try std.testing.expect(pool.acquireExactDirect(base, 24, 16));
    try std.testing.expectEqual(8, pool.pages[16].direct_head.page_count);
    try std.testing.expectEqual(16, pool.pages[24].direct_head.page_count);
    pool.release(16, 8);
    pool.release(24, 16);
    try std.testing.expectEqual(0, pool.acquire(base, pages.len, .@"1", .direct));
    try std.testing.expectEqual(null, pool.free_head);
}
