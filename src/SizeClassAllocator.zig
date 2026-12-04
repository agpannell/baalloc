//! Mixed-size allocation from a fixed, caller-owned arena. Each independent worker can use its own
//! handle. Sharing a handle is safe and may wait on a guard.
//!
//! Use `requiredBytes` to size aligned backing for a handle count and a data budget rounded to
//! Baalloc allocation pages. Use `plan` to find the largest layout that fits an existing slice
//! without changing its bytes. Initialize a separate root at its final address, then obtain typed
//! allocators through `thread(index).allocator()`. Keep the root and backing disjoint and stable
//! while borrowed. Handles live in backing. Copies of an adapter borrow the same handle.
//!
//! Small allocations use size-class spans assigned to handles, and their returns keep the original
//! span's ownership. Requests that need more space or alignment use page runs. Owner-level direct
//! frees go to the common page provider or the shared oversized slot. Resize retains the original
//! slot or run capacity. A growing remap can move the allocation into a suitable cached run.
//!
//! Allocation can refuse a request when suitable capacity is unavailable. Busy peers or racing
//! returns can cause transient refusal. Pass an optional initialized `Demand` to observe requested
//! and charged storage, and keep it stable and disjoint from the root and backing through deinit.
//!
//! Stop all allocator calls, including publishers, before reading `snapshot`. Live allocations may
//! remain. Before `deinit`, return them all as well. Keep initialized root and handle state at its
//! original address and let allocator operations manage its fields. Supports 32- and 64-bit pointer
//! targets.
//!
//! [Sizing](#baalloc.SizeClassAllocator.requiredBytes) ·
//! [Initialization](#baalloc.SizeClassAllocator.init) ·
//! [Handle operations](#baalloc.SizeClassAllocator.Thread) ·
//! [Storage report](#baalloc.SizeClassAllocator.snapshot)

const std = @import("std");
const Demand = @import("Demand.zig");
const PagePool = @import("PagePool.zig");
const ReservationQueue = @import("ReservationQueue.zig");
const adapter = @import("SizeClassAllocator/adapter.zig");
const backing_layout = @import("SizeClassAllocator/backing_layout.zig");
const batch = @import("SizeClassAllocator/batch.zig");
const classes = @import("SizeClassAllocator/classes.zig");
const direct_runs = @import("direct_runs.zig");
const direct_storage = @import("SizeClassAllocator/direct.zig");
const fixtures = @import("SizeClassAllocator/fixtures.zig");
const page_supply = @import("SizeClassAllocator/arena.zig");
const recovery = @import("SizeClassAllocator/recovery.zig");
const return_stack = @import("return_stack.zig");
const slot_groups = @import("SizeClassAllocator/slot_groups.zig");
const snapshot_storage = @import("SizeClassAllocator/snapshot.zig");
const span_returns = @import("SizeClassAllocator/span_returns.zig");
const span_storage = @import("SizeClassAllocator/spans.zig");
const storage_model = @import("SizeClassAllocator/storage_model.zig");
const test_sync = @import("test_sync.zig");

const BitmapReturnClasses = span_storage.BitmapReturnClasses;
const ClassInventory = span_storage.ClassInventory;
const DirectInventory = direct_storage.DirectInventory;
const RetiredSpanBatch = page_supply.RetiredSpanBatch;
const ReturnHint = span_storage.ReturnHint;
const SharedGroup = slot_groups.SharedGroup;
const SharedRuns = direct_runs.SharedRuns;
const SizeClassAllocator = @This();
const SlotGroup = slot_groups.SlotGroup;
const Span = span_storage.Span;
const TestHeap = fixtures.TestHeap;
const checkLiveModel = storage_model.checkLiveModel;
const class_count = classes.class_count;
const expectRecovered = fixtures.expectRecovered;

/// Baalloc's 4 KiB allocation unit, independent of the operating system's page size.
pub const page_size: usize = PagePool.page_size;

/// Maximum byte extent of a small-object span.
pub const span_size: usize = 65536;

/// Maximum length and alignment eligible for small-object classes. Larger requests use page runs.
pub const small_limit = classes.small_limit;

/// Backing alignment assumed by `requiredBytes`. `plan` and `init` also accept unaligned slices.
pub const buffer_alignment = classes.buffer_alignment;

/// Caller-assigned allocation handle stored in backing. Obtain with `thread`; do not construct,
/// copy or edit its implementation fields. Keep the root and backing stable through all uses.
///
/// [Standard allocator](#baalloc.SizeClassAllocator.Thread.allocator) ·
/// [Allocate a batch](#baalloc.SizeClassAllocator.Thread.allocBatch) ·
/// [Release a batch](#baalloc.SizeClassAllocator.Thread.freeBatch) ·
/// [Flush cached storage](#baalloc.SizeClassAllocator.Thread.flush)
pub const Thread = struct {
    /// Implementation guard for small spans. Allocator operations manage its lifetime.
    mutex: std.atomic.Mutex align(64) = .unlocked,
    /// Borrowed initialized root; immutable until deinit.
    owner: *SizeClassAllocator,
    /// Immutable slot index in the root's handle array.
    index: usize,
    // The most recent span freed here can bypass the page map. Only the numeric base is read before
    // locking. Retirement clears the hint under the same guard.
    recent_return: ReturnHint = .{},
    /// Implementation span lists and active/warm pointers, protected by this handle's guard.
    classes: [class_count]ClassInventory = @splat(.{}),
    /// Implementation counts for empties other than each class's distinguished warm span, guarded
    /// by this handle. Ordinary active hits consult the warm pointer instead.
    extra_empty_counts: [class_count]u8 = @splat(0),
    direct: DirectInventory = .{},
    slot_group: SlotGroup = .{},
    local_slot_cursor: std.atomic.Value(u8) = .init(SlotGroup.unavailable_cursor),
    // Ordinary allocations keep their regular route until this handle publishes a bitmap word.
    has_published_words: std.atomic.Value(bool) = .init(false),
    // The last bitmap word published by this handle in each size class. The word and its lane
    // outlive span assignments. This hint holds no slot and needs no flush.
    published_words: [BitmapReturnClasses.count]std.atomic.Value(
        ?*span_returns.BitmapWord,
    ) = @splat(.init(null)),
    // A detached empty span still counts until a claimant retires it.
    assigned_classes: std.atomic.Value(u8) = .init(0),
    publish_empty_spans: bool = false,
    // Mixed-size frees can remember a span for each address region. These hints hold no slots.
    recent_returns: [32]ReturnHint = @splat(.{}),
    /// Standard allocator borrowing this handle, root and fixed backing. Allocation never obtains
    /// new backing. Resize succeeds in place within the original slot or run capacity. Remap can
    /// also move a growing allocation to a compatible cached direct run. It can prefer a larger run
    /// for future growth and charges the entire selected extent.
    pub fn allocator(self: *Thread) std.mem.Allocator {
        // A distinct lane for each handle keeps reuse near the producer.
        const handles = self.owner.threads.len;
        return .{
            .ptr = self,
            .vtable = if (self.owner.demand != null) &.{
                .alloc = adapter.allocateObserved,
                .resize = adapter.resizeObserved,
                .remap = adapter.remapObserved,
                .free = adapter.releaseObserved,
            } else if (handles > 1 and handles <= span_returns.lane_count) &.{
                .alloc = adapter.allocateRememberingReturns,
                .resize = adapter.resize,
                .remap = adapter.remap,
                .free = adapter.releaseTrackingReturns,
            } else &.{
                .alloc = adapter.allocate,
                .resize = adapter.resize,
                .remap = adapter.remap,
                .free = adapter.release,
            },
        };
    }

    /// Size and alignment of one allocation in `allocBatch`.
    pub const BatchRequest = struct { length: usize, alignment: std.mem.Alignment = .@"1" };

    /// Supply one entry in `output` per request and keep both lists in disjoint storage. Each
    /// output corresponds to its request index. Requests can share a page reservation. Zero-length
    /// requests return aligned empty slices. Failure releases every allocation made and leaves
    /// output entries unspecified. An attached Demand records attempts and cleanup.
    ///
    /// Release results with `freeBatch` or the heap's `free`. The output slice type carries byte
    /// alignment. Preserve the requested alignment when using the standard adapter to resize,
    /// remap, or free a result. For a comptime alignment, use `@alignCast` with an aligned slice
    /// type, such as `const aligned: []align(64) u8 = @alignCast(bytes);`.
    pub fn allocBatch(
        self: *Thread,
        requests: []const BatchRequest,
        output: [][]u8,
    ) std.mem.Allocator.Error!void {
        return batch.allocBatch(self, requests, output);
    }

    /// Releases exclusively owned allocations from this heap. List each allocation once, using its
    /// original base and latest requested byte length, including any sentinel. Keep the list in
    /// storage that survives all releases. Empty slices are ignored. For a typed sentinel slice,
    /// call `std.mem.absorbSentinel` before converting it with `std.mem.sliceAsBytes`.
    ///
    /// Foreign slots go to their original spans and may be published together. Consecutive short
    /// page runs can share a direct-cache guard. Adjacent short runs may return as one larger
    /// extent.
    pub fn freeBatch(self: *Thread, allocations: []const []u8) void {
        return batch.freeBatch(self, allocations);
    }

    /// Integrates detached and pending small returns. Releases empty spans to the common pool in
    /// bounded groups. Also integrates pending provider returns and releases cached runs from this
    /// handle and its shared group. Live spans keep their owner and class. Racing publishers may
    /// need a later flush. Stop and join callers before using this as a quiescent recovery
    /// boundary.
    pub fn flush(self: *Thread) void {
        span_storage.lock(self);
        span_storage.releaseEmptySpans(self, .flush);
        self.mutex.unlock();
        page_supply.lockInventory(&self.direct.state.mutex);
        defer self.direct.state.mutex.unlock();
        direct_storage.releaseCachedRuns(self, .flush);
        self.direct.state.grouped_return_contended.store(false, .monotonic);
    }
};

/// Implementation page map and common run supply; only allocator operations may change it.
pool: PagePool,

/// Borrowed handle array inside backing. Obtain handles through `thread`.
threads: []Thread,
shared_extensions: if (SlotGroup.enabled) []SharedGroup.Extension else void,

/// Borrowed descriptor storage, stable until deinit even when individual spans are reused.
spans: []Span,

/// Borrowed payload arena; its contents belong to live clients or allocator inventory.
data: []align(buffer_alignment) u8,

/// Original supplied backing length, including every alignment loss and unused edge.
backing_bytes: usize,

/// Optional borrowed observer, fixed for this initialized generation. Do not edit after init.
demand: ?*Demand,

/// Implementation descriptor free list, protected by the provider mutex.
available_spans: ?*Span = null,

// The provider guard protects the number of handle/class inventories holding short spans.
compact_classes: usize = 0,

/// Reusable overflow from full direct-run caches.
shared_runs: SharedRuns,
large_reservations: ReservationQueue = .{},

// Explicit flushes publish detached spans when the provider is busy.
retired_spans: return_stack.Aligned(RetiredSpanBatch, "next", @alignOf(usize)) = .{},

/// Copied offsets for one backing slice and handle count. These describe storage, without borrowing
/// or initializing it. Metadata includes every handle/class index, descriptor and page-map entry.
pub const Layout = struct {
    /// First handle's byte offset from the supplied slice start, including leading alignment loss.
    thread_offset: usize,
    /// Number of caller-assigned handles.
    thread_count: usize,
    /// Small-span descriptor array's byte offset from the supplied slice start.
    span_offset: usize,
    /// Descriptor count, including available descriptors; not a count of live spans or objects.
    span_count: usize,
    /// Page-map array's byte offset from the supplied slice start.
    page_map_offset: usize,
    /// Number of allocation pages in the data arena.
    page_count: usize,
    /// Aligned data arena's byte offset from the supplied slice start.
    data_offset: usize,
    /// Data arena length in bytes, excluding metadata and padding.
    data_bytes: usize,
    /// End of data relative to the supplied slice; remaining bytes are trailing loss.
    used_bytes: usize,
};

/// A handle count must be positive, and every size/address calculation must fit usize.
pub const SizeError = error{ InvalidThreadCount, SizeOverflow };

/// Sizing refusals plus insufficient existing backing for metadata and alignment padding.
pub const LayoutError = SizeError || error{BufferTooSmall};

/// Layout and root/backing/observer overlap refusals, detected before initialization writes.
pub const InitError = LayoutError || error{ OverlappingOwner, OverlappingObserver };

/// Borrows backing and places all metadata at its final addresses. The root/backing must not
/// overlap. Initialize an unused or quiescent deinitialized owner; every refusal preserves owner
/// and backing bytes. All validation completes before the first write. Payload remains untouched.
/// An observer must be initialized, stable and disjoint from the root and backing. Keep the same
/// observer (or null) until deinit, including through outstanding returns and copied adapters.
pub fn init(
    self: *SizeClassAllocator,
    buffer: []u8,
    thread_count: usize,
    demand: ?*Demand,
) InitError!void {
    const planned = try backing_layout.planBacking(buffer, thread_count);
    const layout = planned.layout;
    const start = @intFromPtr(buffer.ptr);
    const owner_start = @intFromPtr(self);
    const owner_end = std.math.add(
        usize,
        owner_start,
        @sizeOf(SizeClassAllocator),
    ) catch return error.SizeOverflow;
    if (start < owner_end and owner_start < start + buffer.len) return error.OverlappingOwner;
    if (demand) |observer| {
        const observer_start = @intFromPtr(observer);
        const observer_end = std.math.add(
            usize,
            observer_start,
            @sizeOf(Demand),
        ) catch return error.SizeOverflow;
        if ((start < observer_end and observer_start < start + buffer.len) or (owner_start <
            observer_end and observer_start < owner_end)) return error.OverlappingObserver;
    }
    const handles: [*]Thread = @ptrCast(@alignCast(buffer.ptr + layout.thread_offset));
    const descriptors: [*]Span = @ptrCast(@alignCast(buffer.ptr + layout.span_offset));
    const pages: [*]PagePool.Page = @ptrCast(@alignCast(buffer.ptr + layout.page_map_offset));
    const extensions: [*]SharedGroup.Extension = if (SlotGroup.enabled) @ptrCast(@alignCast(
        buffer.ptr + planned.shared.extensions_offset,
    )) else undefined;
    const shared = SharedRuns.configure(thread_count, layout.page_count);
    self.* = .{
        .pool = PagePool.init(pages[0..layout.page_count], start + layout.data_offset),
        .threads = handles[0..thread_count],
        .shared_extensions = if (SlotGroup.enabled) extensions[0..planned.shared
            .extension_count] else {},
        .spans = descriptors[0..layout.span_count],
        .data = @alignCast(buffer[layout.data_offset..][0..layout.data_bytes]),
        .backing_bytes = buffer.len,
        .demand = demand,
        .available_spans = if (layout.span_count == 0) null else &descriptors[0],
        .shared_runs = shared.inventory,
    };
    if (shared.prepare_short_hole_index) self.pool.prepareFreeIndex();
    if (SlotGroup.enabled) @memset(self.shared_extensions, .{});
    const groups: [*]SharedGroup = if (SlotGroup.enabled) @ptrCast(@alignCast(
        buffer.ptr + planned.shared.groups_offset,
    )) else undefined;
    self.pool.preferred_pages = shared.preferred_pages;
    const has_oversized = self.shared_runs.oversizedLimit() != 0;
    std.debug.assert(!has_oversized or self.pool.preferred_pages == 0);
    for (self.threads, 0..) |*handle, index| {
        handle.* = .{
            .owner = self,
            .index = index,
            .publish_empty_spans = shared.detach_empty_spans,
        };
        if (has_oversized) handle.direct.large_placement = .{ .oversized = @splat(.{}) };
        handle.direct.cache.separates_large_runs = shared.separate_large_runs;
        if (SlotGroup.enabled) {
            groups[index] = .{};
            handle.slot_group.shared_group = &groups[index];
            handle.slot_group.identity = SharedGroup.issueRegistration();
        }
    }
    for (
        self.spans,
        0..,
    ) |*span, index| span.* = .{
        .next = if (index + 1 < self.spans.len) &self.spans[index + 1] else null,
    };
}

/// Releases metadata/backing borrows. Return all allocations and stop every caller first. Flushes
/// retained storage and invalidates handles/adapters. No memory is returned to another allocator.
pub fn deinit(self: *SizeClassAllocator) void {
    for (self.threads) |*handle|
        handle.flush();
    std.debug.assert(self.retired_spans.head.load(.monotonic) == null);
    if (self.pool.pages.len == 0) {
        std.debug.assert(self.pool.free_head == null);
    } else {
        std.debug.assert(self.pool.free_head == 0);
        std.debug.assert(self.pool.pages[0].free_head.page_count == self.pool.pages.len);
        std.debug.assert(self.pool.pages[0].free_head.next == null);
    }
    self.* = undefined;
}

/// Stable caller-assigned handle; index must be below the initialized handle count.
pub fn thread(self: *SizeClassAllocator, index: usize) *Thread {
    return &self.threads[index];
}

/// Storage ownership and occupancy after allocator calls and publishers have stopped. The three
/// span categories partition `small_span_bytes` by client and pending-return occupancy. Slot
/// charges count slot capacity, while `span_tail_bytes` accounts for unusable bytes in each span. A
/// free byte count describes the provider's inventory before alignment or fit checks. Requested
/// lengths and peaks belong to the optional Demand observer, which may cover other providers too.
/// Its requested/charged difference also includes capacity retained after shrink.
pub const Snapshot = struct {
    /// Separate root size, excluded from backing_bytes.
    root_bytes: usize,
    /// Complete original backing length, including metadata, payload arena and unused edges.
    backing_bytes: usize,
    /// All backing outside data, including metadata, alignment padding and unused edges.
    metadata_bytes: usize,
    /// Payload arena extent: free_bytes + small_span_bytes + direct_charged_bytes +
    /// cached_direct_bytes + pending_direct_bytes.
    data_bytes: usize,
    /// Data bytes held by the common page provider, including its unclaimed direct-run tail.
    free_bytes: usize = 0,
    /// Largest contiguous provider run before a request's alignment constraints.
    largest_free_run: usize = 0,
    /// Assigned small ranges: live_span_bytes + pending_span_bytes + cached_span_bytes.
    small_span_bytes: usize = 0,
    /// Assigned ranges containing at least one client allocation, possibly with queued returns too.
    live_span_bytes: usize = 0,
    /// Assigned ranges with no client allocations but at least one unintegrated return.
    pending_span_bytes: usize = 0,
    /// Assigned ranges with neither client allocations nor pending returns. A handle can reuse its
    /// slots, or recovery can release the range to the common provider.
    cached_span_bytes: usize = 0,
    /// Small slots still owned by clients; excludes pending returns and direct allocations.
    live_small_allocations: usize = 0,
    /// Original class strides charged to live small allocations, including capacity after shrink.
    live_small_charged_bytes: usize = 0,
    /// Small-slot returns awaiting owner integration, including detached batch remainders.
    pending_returns: usize = 0,
    /// Class strides occupied by pending_returns, still pinning their original spans.
    pending_return_bytes: usize = 0,
    /// Available or never-used slots inside assigned small ranges.
    unused_slot_bytes: usize = 0,
    /// Assigned bytes outside the usable slots of their range.
    span_tail_bytes: usize = 0,
    /// Live direct page runs, including small requests served by the direct fallback.
    direct_allocations: usize = 0,
    /// Complete original page-run extents, retained through shrink and in-place regrowth.
    direct_charged_bytes: usize = 0,
    /// Direct runs ready for reuse in handle and shared inventories. Flush or pressure can return
    /// this storage to the coalescing pool.
    cached_direct_bytes: usize = 0,
    /// Returned direct runs awaiting integration into the common page pool.
    pending_direct_bytes: usize = 0,
};

/// Reports current storage from metadata and pending returns. Stop all allocator calls and join
/// publishers first. Live allocations may remain while this read runs. The report leaves inventory
/// and payloads intact and uses no locks or per-call counters.
pub fn snapshot(self: *const SizeClassAllocator) Snapshot {
    return snapshot_storage.capture(self);
}

/// Frees a typed slice or pointer to an array allocated by this heap. Supply the original base and
/// the length from the latest allocation, resize or remap, including sentinel storage. Empty
/// physical storage is ignored. The caller must own the allocation exclusively. Small frees publish
/// to their original range.
pub fn free(self: *SizeClassAllocator, memory: anytype) void {
    const bytes: []u8 = @ptrCast(@constCast(std.mem.absorbSentinel(memory)));
    if (bytes.len == 0) return;
    @memset(bytes, undefined);
    if (self.demand != null) adapter.releaseStorage(
        self,
        bytes,
        null,
        true,
        false,
    ) else adapter.releaseStorage(self, bytes, null, false, false);
}

/// Complete backing size for a data-byte budget rounded up to Baalloc allocation pages. Assumes
/// backing aligned to `buffer_alignment` and excludes the separate `@sizeOf(SizeClassAllocator)`
/// root. Zero data still needs handle metadata and padding to the aligned data address. Refuses
/// zero handles and overflow.
pub fn requiredBytes(data_byte_budget: usize, thread_count: usize) SizeError!usize {
    if (thread_count == 0) return error.InvalidThreadCount;
    return (try backing_layout.layoutFor(
        0,
        page_supply.pagesFor(data_byte_budget),
        thread_count,
    )).layout.used_bytes;
}

/// Maximal data-page layout for this exact address, length and positive handle count. Counts
/// leading and metadata padding, including padding to data even with zero pages. Refusals and
/// successful plans preserve all bytes. An overflowing address range or metadata size returns
/// SizeOverflow.
pub fn plan(buffer: []const u8, thread_count: usize) LayoutError!Layout {
    return (try backing_layout.planBacking(buffer, thread_count)).layout;
}

test {
    _ = PagePool;
    _ = ReservationQueue;
    _ = classes;
    _ = backing_layout;
    _ = snapshot_storage;
    _ = span_storage;
    _ = slot_groups;
    _ = page_supply;
    _ = direct_storage;
    _ = recovery;
    _ = adapter;
    _ = batch;
    _ = storage_model;
}

test "initialization preserves payload and alignment losses in existing backing" {
    for ([_]usize{ 0, 1, 15, 16, 17 }) |page_count| {
        for ([_]usize{ 1, 3 }) |thread_count| {
            const required = try requiredBytes(page_count * page_size, thread_count);
            const bytes = try std.testing.allocator.alignedAlloc(
                u8,
                .fromByteUnits(buffer_alignment),
                required + 2 * buffer_alignment,
            );
            defer std.testing.allocator.free(bytes);
            for ([_]usize{ 0, 1, 63, 4095, 8191 }) |offset| {
                @memset(bytes, 0xd9);
                const backing = bytes[offset..][0 .. required + buffer_alignment - 1];
                const layout = try plan(backing, thread_count);
                var owner: SizeClassAllocator = undefined;
                try owner.init(backing, thread_count, null);
                const initial = owner.snapshot();
                try std.testing.expectEqual(backing.len, initial.backing_bytes);
                try std.testing.expectEqual(
                    backing.len - layout.data_bytes,
                    initial.metadata_bytes,
                );
                try std.testing.expectEqual(layout.data_bytes, initial.free_bytes);
                try std.testing.expectEqual(layout.page_count, owner.pool.pages.len);
                for (owner.threads, 0..) |handle, index| {
                    try std.testing.expectEqual(&owner, handle.owner);
                    try std.testing.expectEqual(index, handle.index);
                }
                const regions = try backing_layout.referenceLayout(
                    backing,
                    thread_count,
                    layout.page_count,
                );
                const starts = [_]usize{
                    layout.thread_offset,
                    regions.group_offset orelse 0,
                    layout.span_offset,
                    layout.page_map_offset,
                    regions.extension_offset orelse 0,
                };
                const sizes = [_]usize{
                    layout.thread_count * @sizeOf(Thread),
                    if (SlotGroup.enabled) layout.thread_count * @sizeOf(SharedGroup) else 0,
                    layout.span_count * @sizeOf(Span),
                    layout.page_count * @sizeOf(PagePool.Page),
                    if (SlotGroup.enabled) ((thread_count + 3) / 4) * @sizeOf(
                        SharedGroup.Extension,
                    ) else 0,
                };
                for (bytes, 0..) |byte, index| {
                    var metadata = false;
                    for (starts, sizes) |start, size| {
                        if (index >= offset + start and index - offset - start < size) metadata =
                            true;
                    }
                    if (!metadata) try std.testing.expectEqual(0xd9, byte);
                }
                try expectRecovered(&owner);
                owner.deinit();
            }
        }
    }
}

test "initialization refusals preserve an existing heap and supplied bytes" {
    const heap = try TestHeap.create(32, 2);
    defer heap.destroy();
    const allocator = heap.owner.thread(0).allocator();
    const live = try allocator.alloc(u8, 100);
    @memset(live, 0x39);
    defer allocator.free(live);
    const owner_before = heap.owner.*;
    const span = page_supply.locate(heap.owner, live).small;
    const outstanding = span.outstanding;
    var rejected: [32768]u8 align(buffer_alignment) = @splat(0xa6);
    try std.testing.expectError(error.InvalidThreadCount, heap.owner.init(&rejected, 0, null));
    try std.testing.expectError(
        error.SizeOverflow,
        heap.owner.init(&rejected, std.math.maxInt(usize), null),
    );
    try std.testing.expectError(error.BufferTooSmall, heap.owner.init(rejected[0..1], 2, null));
    const invalid = @as([*]u8, @ptrFromInt(std.math.maxInt(usize) - 63))[0..64];
    try std.testing.expectError(error.SizeOverflow, heap.owner.init(invalid, 1, null));
    try std.testing.expectError(
        error.OverlappingObserver,
        heap.owner.init(&rejected, 1, @ptrCast(&rejected)),
    );
    try std.testing.expectError(
        error.OverlappingObserver,
        heap.owner.init(&rejected, 1, @ptrCast(heap.owner)),
    );
    try std.testing.expectEqual(owner_before, heap.owner.*);
    try std.testing.expectEqual(outstanding, span.outstanding);
    for (rejected) |byte|
        try std.testing.expectEqual(0xa6, byte);
    for (live) |byte|
        try std.testing.expectEqual(0x39, byte);
    const overlapping: *SizeClassAllocator = @ptrCast(&rejected);
    try std.testing.expectError(error.OverlappingOwner, overlapping.init(&rejected, 1, null));
    for (rejected) |byte|
        try std.testing.expectEqual(0xa6, byte);
}

test "metadata-only heaps and owner free follow zero typed and sentinel storage" {
    const empty = try TestHeap.create(0, 1);
    defer empty.destroy();
    const empty_allocator = empty.owner.thread(0).allocator();
    const zero = try empty_allocator.alloc(u8, 0);
    empty.owner.free(zero);
    var no_storage = try empty_allocator.alloc(struct {}, 7);
    try std.testing.expect(empty_allocator.resize(no_storage, 9));
    no_storage = no_storage.ptr[0..9];
    const remapped = empty_allocator.remap(no_storage, 11).?;
    try std.testing.expectEqual(11, remapped.len);
    empty.owner.free(remapped);
    try std.testing.expectError(error.OutOfMemory, empty_allocator.alloc(u8, 1));
    try std.testing.expectError(error.OutOfMemory, empty_allocator.allocSentinel(u16, 0, 0));

    const heap = try TestHeap.create(32, 2);
    defer heap.destroy();
    const allocator = heap.owner.thread(0).allocator();
    const sentinel = try allocator.allocSentinel(u16, 0, 0x5a);
    try std.testing.expectEqual(
        1,
        page_supply.locate(
            heap.owner,
            std.mem.sliceAsBytes(std.mem.absorbSentinel(sentinel)),
        ).small.outstanding,
    );
    heap.owner.free(sentinel);
    const words = try allocator.alloc(u32, 3);
    heap.owner.free(@as([]const u32, words));
    const array = try allocator.create([4]u64);
    heap.owner.free(array);
    const foreign = try allocator.alloc(u8, 83);
    heap.owner.thread(1).allocator().free(foreign);
    const resized_zero = try allocator.alloc(u8, 7);
    try std.testing.expect(allocator.resize(resized_zero, 0));
    try expectRecovered(heap.owner);
}

test "one shared handle, pairs of callers and distinct handles survive allocation and flush" {
    const worker_count = 8;
    const iterations = 400;
    const Fixture = struct {
        owner: *SizeClassAllocator,
        start: std.Io.Event = .unset,
        failed: std.atomic.Value(bool) = .init(false),
        remaining: std.atomic.Value(usize) = .init(worker_count),
        completed: std.atomic.Value(usize) = .init(0),
        witness: std.atomic.Mutex = .unlocked,
        live: [worker_count]?[]u8 = @splat(null),

        fn lockWitness(self: *@This()) void {
            while (!self.witness.tryLock()) std.atomic.spinLoopHint();
        }

        fn record(self: *@This(), index: usize, memory: []u8, alignment: std.mem.Alignment) bool {
            self.lockWitness();
            defer self.witness.unlock();
            const address = @intFromPtr(memory.ptr);
            const base = @intFromPtr(self.owner.data.ptr);
            if (address < base or address - base > self.owner.data.len or memory.len > self.owner
                .data.len - (address - base) or !alignment.check(
                address,
            )) {
                std.debug.print(
                    "Worker {d} received {d} bytes at 0x{x} outside its arena or alignment\n",
                    .{ index, memory.len, address },
                );
                self.failed.store(true, .release);
                return false;
            }
            for (self.live) |item| if (item) |other| {
                const previous = @intFromPtr(other.ptr);
                if (address < previous + other.len and previous < address + memory.len) {
                    std.debug.print(
                        "Worker {d} received [0x{x}, 0x{x}) overlapping [0x{x}, 0x{x})\n",
                        .{ index, address, address + memory.len, previous, previous + other.len },
                    );
                    self.failed.store(true, .release);
                    return false;
                }
            };
            self.live[index] = memory;
            return true;
        }

        fn run(self: *@This(), index: usize) void {
            defer _ = self.remaining.fetchSub(1, .release);
            self.start.waitUncancelable(std.testing.io);
            const handle = self.owner.thread(index % self.owner.threads.len);
            const allocator = handle.allocator();
            for (0..iterations) |operation| {
                if (self.failed.load(.monotonic)) return;
                const length: usize = switch ((operation + index) % 4) {
                    0 => 64,
                    1 => 509,
                    2 => 2048,
                    else => 12001,
                };
                const alignment: std.mem.Alignment = .fromByteUnits(
                    if (operation % 7 == 0) 32768 else 64,
                );
                var pointer: ?[*]u8 = null;
                for (0..1000) |_| {
                    pointer = allocator.rawAlloc(length, alignment, 0);
                    if (pointer != null or self.failed.load(.monotonic)) break;
                    std.atomic.spinLoopHint();
                }
                const memory = (pointer orelse {
                    self.failed.store(true, .monotonic);
                    return;
                })[0..length];
                if (!self.record(index, memory, alignment)) return;
                const pattern: u8 = @truncate(index * 31 + operation + 1);
                @memset(memory, pattern);
                for (0..3) |_| {
                    for (memory) |byte| if (byte != pattern) self.failed.store(true, .monotonic);
                    std.atomic.spinLoopHint();
                }
                self.lockWitness();
                if (self.failed.load(.acquire)) {
                    self.witness.unlock();
                    return;
                }
                // Serialize frees in this fixture so registration can distinguish a reuse from an
                // overlap. Allocation and flush still run concurrently with these frees.
                if (operation % 2 == 0) {
                    self.owner.free(memory);
                } else allocator.rawFree(memory, alignment, 0);
                self.live[index] = null;
                self.witness.unlock();
                _ = self.completed.fetchAdd(1, .monotonic);
            }
        }

        fn flush(self: *@This()) void {
            self.start.waitUncancelable(std.testing.io);
            while (true) {
                if (self.failed.load(.acquire)) return;
                const done = self.remaining.load(.acquire) == 0;
                for (self.owner.threads) |*handle|
                    handle.flush();
                if (done) return;
                std.atomic.spinLoopHint();
            }
        }
    };
    for ([_]usize{ 1, 4, worker_count }) |handles| {
        const heap = try TestHeap.create(256, handles);
        var checked = false;
        defer if (checked) heap.destroy() else heap.releaseBacking();
        var watchdog: test_sync.Watchdog = .{ .name = "mixed allocations and flush" };
        try watchdog.start();
        defer watchdog.finish();
        var fixture: Fixture = .{ .owner = heap.owner };
        var workers: [worker_count]std.Thread = undefined;
        var started: usize = 0;
        {
            defer {
                fixture.start.set(std.testing.io);
                for (workers[0..started]) |worker|
                    worker.join();
            }
            errdefer fixture.failed.store(true, .monotonic);
            for (&workers, 0..) |*worker, index| {
                worker.* = try std.Thread.spawn(.{}, Fixture.run, .{ &fixture, index });
                started += 1;
            }
            const flusher = try std.Thread.spawn(.{}, Fixture.flush, .{&fixture});
            fixture.start.set(std.testing.io);
            flusher.join();
        }
        try std.testing.expect(!fixture.failed.load(.monotonic));
        try std.testing.expectEqual(worker_count * iterations, fixture.completed.load(.monotonic));
        for (fixture.live) |memory|
            try std.testing.expectEqual(null, memory);
        try expectRecovered(heap.owner);
        try checkLiveModel(heap.owner, &.{});
        checked = true;
    }
}
