//! Common page reservations, descriptor retirement and allocation provenance.

const std = @import("std");
const builtin = @import("builtin");
const PagePool = @import("../PagePool.zig");
const ReservationQueue = @import("../ReservationQueue.zig");
const SizeClassAllocator = @import("../SizeClassAllocator.zig");
const direct_runs = @import("../direct_runs.zig");
const fixtures = @import("fixtures.zig");
const slot_groups = @import("slot_groups.zig");
const span_storage = @import("spans.zig");

const DirectCache = direct_runs.DirectCache;
const OverflowPage = slot_groups.OverflowPage;
const SharedGroup = slot_groups.SharedGroup;
const SlotGroup = slot_groups.SlotGroup;
const Span = span_storage.Span;
const TestPause = fixtures.TestPause;
const buffer_alignment = SizeClassAllocator.buffer_alignment;
const page_size = SizeClassAllocator.page_size;

pub fn lockInventory(mutex: *std.atomic.Mutex) void {
    const pauses = switch (builtin.target.cpu.arch) {
        .x86, .x86_64 => 12,
        else => 1,
    };
    while (!mutex.tryLock()) {
        // Give the current caller time to finish before another locked operation.
        inline for (0..pauses) |_| std.atomic.spinLoopHint();
    }
}

const PagePlacement = enum { ordinary, avoid_alignment_gap, high_end, short_hole };

// Enter with the provider mutex held. Reclaim shared caches before refusing a request.
pub fn acquirePages(
    self: *SizeClassAllocator,
    count: usize,
    alignment: std.mem.Alignment,
    allocation: PagePool.Allocation,
    comptime placement: PagePlacement,
) ?usize {
    const acquire = switch (placement) {
        .ordinary => PagePool.acquire,
        .avoid_alignment_gap => PagePool.acquireAvoidingAlignmentGap,
        .high_end => PagePool.acquireHighAligned,
        .short_hole => acquireShortDirectHole,
    };
    const base = @intFromPtr(self.data.ptr);
    self.pool.drainDirectReturns(base);
    if (acquire(&self.pool, base, count, alignment, allocation)) |first| return first;
    if (drainRetiredSpans(self)) {
        if (acquire(&self.pool, base, count, alignment, allocation)) |first| return first;
    }
    // Short requests recover the ordinary supply before releasing the oversized run.
    const keep_large = count <= DirectCache.max_run_pages and self.shared_runs
        .hasOrderedOversizedSupply(
        self.pool.pages.len,
    );
    const shared = if (keep_large) self.shared_runs.drainBeforeOversized(
        &self.pool,
        base,
    ) else self.shared_runs.drain(&self.pool, base);
    const returned = self.pool.returned_direct.head.load(.acquire) != null;
    if (returned) self.pool.drainDirectReturns(base);
    if (shared or returned) return acquire(&self.pool, base, count, alignment, allocation);
    return null;
}

// The recovery loop dispatches placements through a uniform signature. Short-hole routing only
// admits direct requests already aligned to an allocation page.
inline fn acquireShortDirectHole(
    pool: *PagePool,
    base: usize,
    count: usize,
    alignment: std.mem.Alignment,
    allocation: PagePool.Allocation,
) ?usize {
    std.debug.assert(alignment.toByteUnits() <= page_size and allocation == .direct);
    return pool.acquireShortHole(base, count);
}

pub const RetiredSpanBatch = struct {
    next: ?*RetiredSpanBatch = null,
    spans: []const *Span,
    compact_classes: usize,
    pages: PagePool.SmallSpanBatch = undefined,
};

pub const SpanRelease = enum { ordinary, flush };

// Enter with the handle guard held. A contended flush makes its detached work available.
pub noinline fn releaseRetiredSpans(
    self: *SizeClassAllocator,
    spans: []const *Span,
    compact_classes: usize,
    comptime source: SpanRelease,
) void {
    if (source == .ordinary) {
        lockProvider(self);
        defer self.pool.mutex.unlock();
        return returnRetiredSpans(self, spans, compact_classes);
    }

    var batch: RetiredSpanBatch = .{ .spans = spans, .compact_classes = compact_classes };
    if (spans.len > 1) {
        batch.pages = .{};
        const base = @intFromPtr(self.data.ptr);
        for (spans) |span| {
            std.debug.assert(span.state == .retiring and span.outstanding == 0);
            const first = (@intFromPtr(span.base) - base) / page_size;
            batch.pages.add(first, span.page_count.load(.monotonic));
        }
    }
    if (tryLockProvider(self)) {
        defer self.pool.mutex.unlock();
        return returnFlushBatch(self, &batch);
    }

    self.retired_spans.push(&batch);
    TestPause.afterRetirementPublication();
    // The provider finishes detached batches before releasing its guard. Drain the current list
    // before returning so nobody can retain a borrow of this stack frame.
    lockProvider(self);
    defer self.pool.mutex.unlock();
    _ = drainRetiredSpans(self);
}

// Enter with the provider guard held.
pub noinline fn drainRetiredSpans(self: *SizeClassAllocator) bool {
    if (self.retired_spans.head.load(.acquire) == null) return false;
    var next = self.retired_spans.detach();
    while (next) |batch| {
        next = batch.next;
        returnFlushBatch(self, batch);
    }
    return true;
}

// Enter with the provider guard held to release the pages, recycle descriptors and repay the
// compact-class budget together.
pub fn returnRetiredSpans(
    self: *SizeClassAllocator,
    spans: []const *Span,
    compact_classes: usize,
) void {
    const base = @intFromPtr(self.data.ptr);
    for (spans) |span| {
        std.debug.assert(span.state == .retiring and span.outstanding == 0);
        const first = (@intFromPtr(span.base) - base) / page_size;
        self.pool.release(first, span.page_count.load(.monotonic));
        recycleRetiredSpan(self, span);
    }
    self.compact_classes -= compact_classes;
}

fn returnFlushBatch(self: *SizeClassAllocator, batch: *const RetiredSpanBatch) void {
    if (batch.spans.len == 1) return returnRetiredSpans(self, batch.spans, batch.compact_classes);
    batch.pages.release(&self.pool);
    for (batch.spans) |span|
        recycleRetiredSpan(self, span);
    self.compact_classes -= batch.compact_classes;
}

inline fn recycleRetiredSpan(self: *SizeClassAllocator, span: *Span) void {
    // Preserve the initialized return queues when the assignment changes.
    span.state = .available;
    span.head = null;
    span.local_slots = 0;
    span.next_slot = 0;
    span.prepared_order = false;
    span.ordered_remaining = 0;
    span.next = self.available_spans;
    self.available_spans = span;
}

pub inline fn tryLockProvider(self: *SizeClassAllocator) bool {
    if (!self.pool.mutex.tryLock()) return false;
    self.pool.closeDirectTail();
    return true;
}

pub const ProviderAcquisition = enum { direct, queued };

// Return with the provider mutex held. A queued caller must leave the queue after unlocking.
pub fn lockLargeProvider(
    self: *SizeClassAllocator,
    node: *ReservationQueue.Node,
) ProviderAcquisition {
    if (tryLockProvider(self)) return .direct;
    self.large_reservations.enter(node);
    lockProvider(self);
    return .queued;
}

pub fn lockProvider(self: *SizeClassAllocator) void {
    while (!tryLockProvider(self)) self.pool.mutex.waitWhileLocked();
}

const Storage = union(enum) {
    small: *Span,
    direct: *PagePool.DirectRun,
    small_overflow: *std.atomic.Value(bool),

    pub fn capacity(self: Storage) usize {
        return switch (self) {
            .small => |span| span.class.stride(),
            .small_overflow => SlotGroup.stride,
            .direct => |run| run.page_count * page_size,
        };
    }
};

pub fn locate(self: *SizeClassAllocator, memory: []const u8) Storage {
    const address = @intFromPtr(memory.ptr);
    const base = @intFromPtr(self.data.ptr);
    std.debug.assert(memory.len != 0 and address >= base and address - base < self.data.len);
    const offset = address - base;
    const entry = if (PagePool.absolute_index_enabled) self.pool.pageAtAddress(
        address,
    ) else &self.pool.pages[offset / page_size];
    const storage: Storage = switch (entry.*) {
        .small => |descriptor| block: {
            const span: *Span = @ptrCast(@alignCast(descriptor));
            std.debug.assert(span.state == .assigned);
            const span_offset = @intFromPtr(span.base) - base;
            std.debug.assert(offset >= span_offset and offset - span_offset < span.byteSize());
            std.debug.assert((offset - span_offset) % span.class.stride() == 0);
            break :block .{ .small = span };
        },
        .small_overflow => |descriptor| block: {
            comptime std.debug.assert(buffer_alignment % page_size == 0);
            const stripes: *OverflowPage = @ptrCast(@alignCast(descriptor));
            const relative = address % page_size;
            std.debug.assert(relative % SlotGroup.stride == 0);
            const slot = relative / SlotGroup.stride;
            break :block .{
                .small_overflow = &stripes[slot / SharedGroup.slots_per_stripe].ready[
                    slot %
                        SharedGroup.slots_per_stripe
                ],
            };
        },
        .direct_head => |*run| block: {
            std.debug.assert(run.address == address);
            break :block .{ .direct = run };
        },
        else => unreachable,
    };
    std.debug.assert(memory.len <= storage.capacity());
    return storage;
}

pub fn pagesFor(length: usize) usize {
    return length / page_size + @intFromBool(length % page_size != 0);
}
