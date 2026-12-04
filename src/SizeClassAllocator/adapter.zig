//! Standard allocator callbacks and scalar allocation and release routing.

const std = @import("std");
const Demand = @import("../Demand.zig");
const SizeClassAllocator = @import("../SizeClassAllocator.zig");
const classes = @import("classes.zig");
const direct_runs = @import("../direct_runs.zig");
const direct_storage = @import("direct.zig");
const fixtures = @import("fixtures.zig");
const page_supply = @import("arena.zig");
const pressure = @import("recovery.zig");
const slot_groups = @import("slot_groups.zig");
const span_storage = @import("spans.zig");

const BitmapReturnClasses = span_storage.BitmapReturnClasses;
const Class = classes.Class;
const DirectCache = direct_runs.DirectCache;
const ReturnHint = span_storage.ReturnHint;
const SharedGroup = slot_groups.SharedGroup;
const SlotGroup = slot_groups.SlotGroup;
const SpanReturns = span_storage.SpanReturns;
const TestHeap = fixtures.TestHeap;
const Thread = SizeClassAllocator.Thread;
const classFor = classes.classFor;
const expectRecovered = fixtures.expectRecovered;
const fitsFullShortRun = direct_storage.fitsFullShortRun;
const isGroupRequest = slot_groups.isGroupRequest;
const page_size = SizeClassAllocator.page_size;
const pages_per_span = span_storage.pages_per_span;
const slot_group_class = slot_groups.slot_group_class;
const small_limit = SizeClassAllocator.small_limit;
const span_size = SizeClassAllocator.span_size;

pub fn allocate(
    context: *anyopaque,
    length: usize,
    alignment: std.mem.Alignment,
    _: usize,
) align(32) ?[*]u8 {
    const self: *Thread = @ptrCast(@alignCast(context));
    std.debug.assert(length != 0);
    if (isGroupRequest(length, alignment)) {
        if (slot_groups.takeGroupSlot(self, false, false)) |bytes| return bytes;
        return allocate64AfterLocalMiss(self, false);
    }
    if (SlotGroup.enabled) return allocateWithoutGroup(context, length, alignment);
    return allocateGuarded(self, length, alignment, classFor(length, alignment));
}

noinline fn allocateWithoutGroup(
    context: *anyopaque,
    length: usize,
    alignment: std.mem.Alignment,
) ?[*]u8 {
    const self: *Thread = @ptrCast(@alignCast(context));
    return allocateGuarded(self, length, alignment, classFor(length, alignment));
}

pub fn allocateRememberingReturns(
    context: *anyopaque,
    length: usize,
    alignment: std.mem.Alignment,
    _: usize,
) align(32) ?[*]u8 {
    const self: *Thread = @ptrCast(@alignCast(context));
    std.debug.assert(length != 0);
    if (isGroupRequest(length, alignment)) {
        if (slot_groups.takeGroupSlot(self, false, false)) |bytes| return bytes;
        return allocate64AfterLocalMiss(self, true);
    }
    if (self.has_published_words.load(
        .monotonic,
    )) return allocateReusingReturns(context, length, alignment);
    if (SlotGroup.enabled) return allocateWithoutGroup(context, length, alignment);
    return allocateGuarded(self, length, alignment, classFor(length, alignment));
}

noinline fn allocateReusingReturns(
    context: *anyopaque,
    length: usize,
    alignment: std.mem.Alignment,
) align(32) ?[*]u8 {
    const self: *Thread = @ptrCast(@alignCast(context));
    std.debug.assert(length != 0);
    const class = classFor(length, alignment);
    if (class) |small| {
        // The last class of each octave has a power-of-two stride.
        const index = @backingInt(small);
        if ((BitmapReturnClasses.mask >> @intCast(index)) & 1 != 0) {
            return allocateFromReturnLane(context, length, alignment, index);
        }
    }
    return allocateGuarded(self, length, alignment, class);
}

noinline fn allocateFromReturnLane(
    context: *anyopaque,
    length: usize,
    alignment: std.mem.Alignment,
    index: usize,
) align(32) ?[*]u8 {
    const self: *Thread = @ptrCast(@alignCast(context));
    const class: Class = @fromBackingInt(@intCast(index));
    const group = (index - BitmapReturnClasses.first) / BitmapReturnClasses.step;
    if (self.published_words[group].load(.monotonic)) |word| {
        const shift = group + BitmapReturnClasses.shift;
        if (SpanReturns.claim(word, shift)) |bytes| return bytes;
    }
    return allocateGuarded(self, length, alignment, class);
}

inline fn allocateGuarded(
    self: *Thread,
    length: usize,
    alignment: std.mem.Alignment,
    class: ?Class,
) ?[*]u8 {
    const small = class orelse return allocateDirect(self, page_supply.pagesFor(length), alignment);
    span_storage.lock(self);
    if (span_storage.takeActive(self, &self.classes[@backingInt(small)])) |result| {
        self.mutex.unlock();
        return result;
    }
    return allocateSmallAfterMiss(self, small, length, alignment);
}

noinline fn allocate64AfterLocalMiss(self: *Thread, comptime track_returns: bool) ?[*]u8 {
    if (slot_groups.takePreferredShared(self)) |bytes| return bytes;
    if (track_returns and self.has_published_words.load(
        .monotonic,
    )) return allocate64AfterPreferredMiss(self, true);
    return allocate64AfterPreferredMiss(self, false);
}

noinline fn allocate64AfterPreferredMiss(self: *Thread, comptime reuse_foreign: bool) ?[*]u8 {
    if (slot_groups.takeSharedGroup(self, false)) |bytes| return bytes;
    span_storage.lock(self);
    if (SlotGroup.routeTag(self.slot_group.route.load(.monotonic)) != 0) {
        if (slot_groups.takeSharedGroup(self, true)) |bytes| {
            self.mutex.unlock();
            return bytes;
        }
        if (span_storage.extendSharedGroup(self)) {
            if (slot_groups.takeSharedGroup(self, false)) |bytes| {
                self.mutex.unlock();
                return bytes;
            }
        }
    }
    const index = @backingInt(slot_group_class);
    const inventory = &self.classes[index];
    const returned = if (inventory.active) |span| block: {
        if (reuse_foreign) break :block span_storage.takeForeignGroup(self, span, inventory);
        if (span_storage.prepareSharedGroup(
            self,
            span,
            inventory,
        )) break :block slot_groups.takeSharedGroup(self, false);
        break :block span_storage.prepareGroupTail(self, span, inventory);
    } else null;
    if (returned orelse span_storage.takeActive(self, inventory)) |bytes| {
        self.mutex.unlock();
        return bytes;
    }
    // A fallback direct page already fits every length and alignment in this class.
    return allocateSmallAfterMiss(
        self,
        slot_group_class,
        SlotGroup.stride,
        .fromByteUnits(SlotGroup.stride),
    );
}

// Enter with the small-span guard held. Release it before borrowing or recovering peers.
pub noinline fn allocateSmallAfterMiss(
    self: *Thread,
    class: Class,
    length: usize,
    alignment: std.mem.Alignment,
) ?[*]u8 {
    const first = block: {
        if (SlotGroup.enabled and class == slot_group_class) {
            if (slot_groups.takeGroupSlot(self, true, true)) |bytes| break :block bytes;
            if (slot_groups.takeSharedGroup(self, true)) |bytes| break :block bytes;
        }
        break :block span_storage.searchClass(
            self,
            &self.classes[@backingInt(class)],
            class,
        ) orelse span_storage.reserve(self, class);
    };
    self.mutex.unlock();
    if (first) |bytes| return bytes;
    if (span_storage.borrow(self, class)) |bytes| return bytes;
    return pressure.recoverAndAllocate(self, class, page_supply.pagesFor(length), alignment);
}

inline fn allocateDirect(self: *Thread, count: usize, alignment: std.mem.Alignment) ?[*]u8 {
    page_supply.lockInventory(&self.direct.state.mutex);
    if (self.direct.cache.take(count, alignment)) |bytes| {
        self.direct.state.mutex.unlock();
        return bytes;
    }
    return allocateDirectAfterMiss(self, count, alignment);
}

// Enter with the direct guard held. Release it before borrowing or recovering peers.
pub noinline fn allocateDirectAfterMiss(
    self: *Thread,
    count: usize,
    alignment: std.mem.Alignment,
) ?[*]u8 {
    const owner = self.owner;
    if (count > owner.pool.pages.len) {
        @branchHint(.cold);
        self.direct.state.mutex.unlock();
        return null;
    }
    const shared = &owner.shared_runs;
    if (count > DirectCache.max_retained_pages and count > shared.oversizedLimit() and shared
        .hasOrderedOversizedSupply(
        owner.pool.pages.len,
    )) {
        self.direct.state.mutex.unlock();
        return pressure.allocateWide(self, count, alignment);
    }
    const full = if (self.direct.state.short_width == .varying and fitsFullShortRun(
        count,
        alignment,
    )) self.direct.cache.take(DirectCache.max_run_pages, alignment) else null;
    const first = full orelse direct_storage.reserveDirect(self, count, alignment);
    self.direct.state.mutex.unlock();
    if (first) |bytes| return bytes;
    if (count <= DirectCache.max_retained_pages) {
        if (direct_storage.borrowDirect(self, count, alignment)) |bytes| return bytes;
    }
    return pressure.recoverAndAllocate(self, null, count, alignment);
}

pub fn resize(
    context: *anyopaque,
    memory: []u8,
    _: std.mem.Alignment,
    new_length: usize,
    _: usize,
) bool {
    const self: *Thread = @ptrCast(@alignCast(context));
    return resizeInPlace(self, memory, new_length, false);
}

inline fn resizeInPlace(
    self: *Thread,
    memory: []const u8,
    new_length: usize,
    comptime observed: bool,
) bool {
    // A nonempty slice of zero-sized elements can reach the raw resize callback.
    if (memory.len == 0) return new_length == 0;
    std.debug.assert(new_length != 0);
    // The valid input slice already fits the physical allocation.
    if (!observed and new_length <= memory.len) {
        std.debug.assert(memory.len <= page_supply.locate(self.owner, memory).capacity());
        return true;
    }
    const charge = page_supply.locate(self.owner, memory).capacity();
    if (new_length > charge) return false;
    if (observed) self.owner.demand.?.resized(memory.len, new_length, charge, charge);
    return true;
}

pub fn remap(
    context: *anyopaque,
    memory: []u8,
    alignment: std.mem.Alignment,
    new_length: usize,
    _: usize,
) ?[*]u8 {
    const self: *Thread = @ptrCast(@alignCast(context));
    return remapAllocation(self, memory, alignment, new_length, false);
}

inline fn remapAllocation(
    self: *Thread,
    memory: []u8,
    alignment: std.mem.Alignment,
    new_length: usize,
    comptime observed: bool,
) ?[*]u8 {
    if (resizeInPlace(self, memory, new_length, observed)) return memory.ptr;
    if (memory.len == 0 or new_length <= small_limit) return null;
    return moveToCachedCapacity(self, memory, alignment, new_length, observed);
}

// Prefer a larger cached run for later growth. An exact cached run still avoids another allocator
// call. Preserve the selected run's full physical charge.
noinline fn moveToCachedCapacity(
    self: *Thread,
    memory: []u8,
    alignment: std.mem.Alignment,
    new_length: usize,
    comptime observed: bool,
) ?[*]u8 {
    const count = page_supply.pagesFor(new_length);
    const max_pages = DirectCache.max_run_pages;
    if (count > max_pages or !self.direct.state.mutex.tryLock()) return null;
    const replacement = block: {
        defer self.direct.state.mutex.unlock();
        const largest = @min(count * 2, max_pages);
        for (count + 1..largest + 1) |candidate| {
            if (self.direct.cache.take(
                candidate,
                alignment,
            )) |bytes| break :block bytes[0 .. candidate * page_size];
        }
        const exact = self.direct.cache.take(count, alignment) orelse return null;
        break :block exact[0 .. count * page_size];
    };
    if (observed) self.owner.demand.?.allocated(new_length, alignment, replacement.len);
    @memcpy(replacement[0..memory.len], memory);
    releaseStorage(self.owner, memory, self, observed, false);
    return replacement.ptr;
}

pub fn release(context: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
    releaseUsing(context, memory, false);
}

pub fn releaseTrackingReturns(
    context: *anyopaque,
    memory: []u8,
    _: std.mem.Alignment,
    _: usize,
) void {
    releaseUsing(context, memory, true);
}

inline fn releaseUsing(context: *anyopaque, memory: []u8, comptime track_returns: bool) void {
    const self: *Thread = @ptrCast(@alignCast(context));
    const address = @intFromPtr(memory.ptr);
    if (releaseThroughHint(self, &self.recent_return, memory, address)) return;
    if (releaseThroughHint(
        self,
        span_storage.returnHintFor(self, address),
        memory,
        address,
    )) return;
    releaseStorage(self.owner, memory, self, false, track_returns);
}

inline fn releaseThroughHint(self: *Thread, hint: *ReturnHint, memory: []u8, address: usize) bool {
    const base = hint.base.load(.monotonic);
    if (base == 0 or address -% base >= span_size) return false;
    if (SlotGroup.enabled and memory.len <= SlotGroup.stride and slot_groups.returnGroupSlot(
        self,
        address,
    )) return true;
    span_storage.lock(self);
    // Revalidate the numeric base under the guard before dereferencing the hint.
    if (hint.base.load(.monotonic) != base) {
        self.mutex.unlock();
        return false;
    }
    const span = hint.span.?;
    std.debug.assert(page_supply.locate(self.owner, memory).small == span);
    span_storage.releaseLocal(self, span, @ptrFromInt(address), .unlock);
    return true;
}

pub fn allocateObserved(
    context: *anyopaque,
    length: usize,
    alignment: std.mem.Alignment,
    ret_addr: usize,
) ?[*]u8 {
    const self: *Thread = @ptrCast(@alignCast(context));
    const bytes = allocate(context, length, alignment, ret_addr) orelse {
        self.owner.demand.?.refused(length, alignment);
        return null;
    };
    self.owner.demand.?.allocated(
        length,
        alignment,
        page_supply.locate(self.owner, bytes[0..length]).capacity(),
    );
    return bytes;
}

pub fn resizeObserved(
    context: *anyopaque,
    memory: []u8,
    _: std.mem.Alignment,
    new_length: usize,
    _: usize,
) bool {
    const self: *Thread = @ptrCast(@alignCast(context));
    return resizeInPlace(self, memory, new_length, true);
}

pub fn remapObserved(
    context: *anyopaque,
    memory: []u8,
    alignment: std.mem.Alignment,
    new_length: usize,
    _: usize,
) ?[*]u8 {
    const self: *Thread = @ptrCast(@alignCast(context));
    return remapAllocation(self, memory, alignment, new_length, true);
}

pub fn releaseObserved(context: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
    const self: *Thread = @ptrCast(@alignCast(context));
    releaseStorage(self.owner, memory, self, true, false);
}

// Thread callers belong to this heap. The stable span owner identifies local returns. Owner-level
// frees always publish to the span and disable return tracking. Tracking records a bitmap hint on
// the caller's handle, so it requires a concrete caller.
pub noinline fn releaseStorage(
    self: *SizeClassAllocator,
    memory: []const u8,
    caller: ?*Thread,
    comptime observed: bool,
    comptime track_returns: bool,
) void {
    const storage = page_supply.locate(self, memory);
    // End the logical lifetime before publication or local/provider reuse. In particular, do not
    // consult provenance after publishing a returned node: its descriptor may already be reused.
    if (observed) self.demand.?.freed(memory.len, storage.capacity());
    switch (storage) {
        .small => |span| span_storage.releaseSlot(
            span,
            memory.ptr,
            caller,
            observed,
            track_returns,
        ),
        .small_overflow => |ready| SharedGroup.publishReady(ready),
        .direct => |run| direct_storage.releaseDirect(self, run, caller),
    }
}

test "small and direct resize preserve original capacity and reject growth unchanged" {
    const heap = try TestHeap.create(64, 1);
    defer heap.destroy();
    const allocator = heap.owner.thread(0).allocator();
    {
        var small = try allocator.alloc(u8, 5000);
        defer heap.owner.free(small);
        const base = small.ptr;
        const descriptor = page_supply.locate(heap.owner, small).small;
        try std.testing.expectEqual(5120, descriptor.class.stride());
        try std.testing.expect(allocator.resize(small, 17));
        small = small.ptr[0..17];
        try std.testing.expectEqual(descriptor, page_supply.locate(heap.owner, small).small);
        small = allocator.remap(small, 5120) orelse return error.ExpectedInPlaceGrowth;
        try std.testing.expectEqual(base, small.ptr);
        @memset(small, 0x4b);
        if (allocator.resize(small, 5121)) {
            small = small.ptr[0..5121];
            return error.UnexpectedResize;
        }
        if (allocator.remap(small, 8193)) |moved| {
            small = moved;
            return error.UnexpectedRemap;
        }
        try std.testing.expect(std.mem.allEqual(u8, small, 0x4b));
        try std.testing.expect(allocator.resize(small, 17));
        small = small.ptr[0..17];
    }
    {
        var direct = try allocator.alignedAlloc(u8, .fromByteUnits(32768), 9000);
        defer heap.owner.free(direct);
        const base = direct.ptr;
        const run = page_supply.locate(heap.owner, direct).direct;
        try std.testing.expectEqual(3, run.page_count);
        try std.testing.expect(allocator.resize(direct, 13));
        direct = direct.ptr[0..13];
        try std.testing.expectEqual(run, page_supply.locate(heap.owner, direct).direct);
        direct = allocator.remap(direct, 12288) orelse return error.ExpectedInPlaceGrowth;
        try std.testing.expectEqual(base, direct.ptr);
        @memset(direct, 0x7c);
        if (allocator.resize(direct, 12289)) {
            direct = direct.ptr[0..12289];
            return error.UnexpectedResize;
        }
        if (allocator.remap(direct, 16384)) |moved| {
            direct = moved;
            return error.UnexpectedRemap;
        }
        try std.testing.expect(std.mem.allEqual(u8, direct, 0x7c));
        try std.testing.expect(allocator.resize(direct, 13));
        direct = direct.ptr[0..13];
    }
    try expectRecovered(heap.owner);
}

test "remap reuses a larger cached run and charges its capacity" {
    const heap = try TestHeap.create(64, 2);
    defer heap.destroy();
    var demand: Demand = .{};
    heap.owner.deinit();
    try heap.owner.init(heap.backing, 2, &demand);
    const first = heap.owner.thread(0).allocator();
    const second = heap.owner.thread(1).allocator();
    const alignment: std.mem.Alignment = comptime .fromByteUnits(64);
    const capacity = 6 * page_size;
    const cached_length = 5 * page_size + 1;
    const growing_length = 4 * page_size;
    const original_bucket = 13;
    const growing_bucket = 14;
    const cached_bucket = 15;
    const alignment_bucket = 6;

    const cached = try second.alignedAlloc(u8, alignment, cached_length);
    const cached_address = @intFromPtr(cached.ptr);
    second.free(cached);
    var memory = try first.alignedAlloc(u8, alignment, small_limit);
    defer second.free(memory);
    for (memory, 0..) |*byte, index| byte.* = @truncate(index * 7 + 11);

    const before = heap.owner.snapshot();
    const before_totals = demand.read();
    try std.testing.expectEqual(1, before_totals.peak_allocations);
    try std.testing.expectEqual(cached_length, before_totals.peak_bytes);
    try std.testing.expectEqual(capacity, before_totals.peak_charged_bytes);
    try std.testing.expectEqual(0, demand.sizeRequests(growing_bucket));
    if (second.resize(memory, growing_length)) {
        memory = memory.ptr[0..growing_length];
        return error.UnexpectedResize;
    }

    memory = second.remap(memory, growing_length) orelse return error.ExpectedCachedRun;
    try std.testing.expectEqual(cached_address, @intFromPtr(memory.ptr));
    const after = heap.owner.snapshot();
    try std.testing.expectEqual(1, after.direct_allocations);
    try std.testing.expectEqual(capacity, after.direct_charged_bytes);
    try std.testing.expectEqual(0, after.cached_direct_bytes);
    try std.testing.expectEqual(before.free_bytes, after.free_bytes);
    const totals = demand.read();
    try std.testing.expectEqual(1, totals.live_allocations);
    try std.testing.expectEqual(memory.len, totals.live_bytes);
    try std.testing.expectEqual(capacity, totals.live_charged_bytes);
    try std.testing.expectEqual(3, totals.allocations);
    try std.testing.expectEqual(2, totals.releases);
    try std.testing.expectEqual(0, totals.resizes);
    try std.testing.expectEqual(2, totals.peak_allocations);
    try std.testing.expectEqual(small_limit + growing_length, totals.peak_bytes);
    try std.testing.expectEqual(small_limit + capacity, totals.peak_charged_bytes);
    try std.testing.expectEqual(1, demand.sizeRequests(original_bucket));
    try std.testing.expectEqual(1, demand.sizeRequests(growing_bucket));
    try std.testing.expectEqual(1, demand.sizeRequests(cached_bucket));
    try std.testing.expectEqual(3, demand.alignmentRequests(alignment_bucket));

    memory = second.remap(memory, capacity) orelse return error.ExpectedInPlaceGrowth;
    try std.testing.expectEqual(cached_address, @intFromPtr(memory.ptr));
    try std.testing.expectEqual(1, demand.read().resizes);
    try std.testing.expectEqual(1, demand.sizeRequests(cached_bucket));
    try std.testing.expectEqual(3, demand.alignmentRequests(alignment_bucket));
    for (memory[0..small_limit], 0..) |byte, index|
        try std.testing.expectEqual(@as(u8, @truncate(index * 7 + 11)), byte);
    second.free(memory);
    memory = memory[0..0];
    try std.testing.expectEqual(0, demand.read().live_charged_bytes);
    try expectRecovered(heap.owner);
}

test "remap leaves the allocation and cache intact when alignment prevents reuse" {
    const heap = try TestHeap.create(64, 2);
    defer heap.destroy();
    const first = heap.owner.thread(0).allocator();
    const second = heap.owner.thread(1).allocator();
    const alignment: std.mem.Alignment = comptime .fromByteUnits(32768);
    var memory = try first.alignedAlloc(u8, alignment, 2 * page_size);
    defer second.free(memory);
    @memset(memory, 0xa6);
    const cached = try second.alloc(u8, 6 * page_size);
    try std.testing.expect(!alignment.check(@intFromPtr(cached.ptr)));
    second.free(cached);

    const before = heap.owner.snapshot();
    try std.testing.expectEqual(null, second.remap(memory, 3 * page_size));
    try std.testing.expectEqualDeep(before, heap.owner.snapshot());
    try std.testing.expect(std.mem.allEqual(u8, memory, 0xa6));
    second.free(memory);
    memory = memory[0..0];
    try expectRecovered(heap.owner);
}

test "remap uses an exact cached run when no larger run fits" {
    for ([_]usize{ 3, DirectCache.max_run_pages }) |count| {
        const heap = try TestHeap.create(pages_per_span + count, 1);
        defer heap.destroy();
        var demand: Demand = .{};
        heap.owner.deinit();
        try heap.owner.init(heap.backing, 1, &demand);
        const allocator = heap.owner.thread(0).allocator();
        const alignment: std.mem.Alignment = .@"64";
        const capacity = count * page_size;
        const length = capacity - 1;

        {
            var memory = try allocator.alignedAlloc(u8, alignment, small_limit);
            defer allocator.free(memory);
            @memset(memory, 0xa6);
            const cached = try allocator.alignedAlloc(u8, alignment, capacity);
            const address = @intFromPtr(cached.ptr);
            allocator.free(cached);
            try std.testing.expectEqual(0, heap.owner.snapshot().free_bytes);

            memory = allocator.remap(memory, length) orelse return error.ExpectedExactRun;
            try std.testing.expectEqual(address, @intFromPtr(memory.ptr));
            try std.testing.expect(std.mem.allEqual(u8, memory[0..small_limit], 0xa6));
            const after = heap.owner.snapshot();
            try std.testing.expectEqual(capacity, after.direct_charged_bytes);
            try std.testing.expectEqual(0, after.cached_direct_bytes);
            try std.testing.expectEqual(1, demand.read().live_allocations);
            try std.testing.expectEqual(capacity, demand.read().live_charged_bytes);
        }
        try expectRecovered(heap.owner);
    }
}

test "small requests may use direct pages and realloc failure retains original storage" {
    const heap = try TestHeap.create(3, 1);
    defer heap.destroy();
    const allocator = heap.owner.thread(0).allocator();
    var first = try allocator.alloc(u8, 17);
    try std.testing.expect(page_supply.locate(heap.owner, first) == .direct);
    try std.testing.expectEqual(0, heap.owner.spans.len);
    try std.testing.expect(allocator.rawResize(first, .@"1", 3000, 0));
    first = first.ptr[0..3000];
    @memset(first, 0x8d);
    const neighbor = try allocator.alloc(u8, 4096);
    @memset(neighbor, 0x2e);
    const moved = try allocator.realloc(first, 4000);
    try std.testing.expectEqual(first.ptr, moved.ptr);
    first = moved;
    @memset(first, 0x8d);
    try std.testing.expectError(error.OutOfMemory, allocator.realloc(first, 8192));
    for (first) |byte|
        try std.testing.expectEqual(0x8d, byte);
    for (neighbor) |byte|
        try std.testing.expectEqual(0x2e, byte);
    allocator.free(neighbor);
    const larger = try allocator.realloc(first, 8192);
    try std.testing.expect(larger.ptr != first.ptr);
    for (larger[0..4000]) |byte|
        try std.testing.expectEqual(0x8d, byte);
    allocator.free(larger);
    try expectRecovered(heap.owner);
}

test "an impossible direct request keeps reusable runs and records one refusal" {
    for ([_]usize{ 64, 8192 }) |pages| {
        var demand: Demand = .{};
        const fixture = try TestHeap.create(pages, 4);
        defer fixture.destroy();
        const owner = fixture.owner;
        owner.deinit();
        try owner.init(fixture.backing, 4, &demand);
        const adapter = owner.thread(0).allocator();

        const short = try adapter.alloc(u8, 12 * page_size);
        adapter.free(short);
        const large_bytes: usize = if (pages == 8192) 4 * 1024 * 1024 else 0;
        if (large_bytes != 0) adapter.free(try adapter.alloc(u8, large_bytes));

        const before = owner.snapshot();
        try std.testing.expectEqual(large_bytes + 12 * page_size, before.cached_direct_bytes);
        const failures = demand.read().failures;
        try std.testing.expectError(error.OutOfMemory, adapter.alloc(u8, before.data_bytes + 1));
        try std.testing.expectEqualDeep(before, owner.snapshot());
        try std.testing.expectEqual(failures + 1, demand.read().failures);
        try expectRecovered(owner);
    }
}

test "observed adapter uses direct provenance through realloc and physical zero cases" {
    const heap = try TestHeap.create(15, 2);
    defer heap.destroy();
    var demand: Demand = .{};
    heap.owner.deinit();
    try heap.owner.init(heap.backing, 2, &demand);
    const allocator = heap.owner.thread(0).allocator();
    const zero = try allocator.alloc(struct {}, 7);
    try std.testing.expect(allocator.resize(zero, 5));
    allocator.free(zero);
    try std.testing.expectEqual(0, demand.read().allocations);
    const sentinel = try allocator.allocSentinel(u8, 0, 0x73);
    try std.testing.expectEqual(1, demand.read().live_bytes);
    try std.testing.expectEqual(page_size, demand.read().live_charged_bytes);
    heap.owner.free(sentinel);
    const batch_sentinel = try allocator.allocSentinel(u16, 0, 0x5a);
    const physical_bytes = std.mem.sliceAsBytes(std.mem.absorbSentinel(batch_sentinel));
    heap.owner.thread(1).freeBatch(&.{physical_bytes});
    try std.testing.expectEqual(@sizeOf(u16), physical_bytes.len);
    try std.testing.expectEqual(0, demand.read().live_bytes);
    var bytes = try allocator.alloc(u8, 13);
    @memset(bytes, 0x51);
    try std.testing.expect(allocator.resize(bytes, 7));
    bytes = bytes[0..7];
    const moved = try allocator.realloc(bytes, 8193);
    const expected: [7]u8 = @splat(0x51);
    try std.testing.expectEqualSlices(u8, &expected, moved[0..7]);
    try std.testing.expectEqual(3 * page_size, demand.read().live_charged_bytes);
    try std.testing.expectEqual(8193, demand.read().live_bytes);
    try std.testing.expectEqual(null, allocator.rawRemap(moved, .@"1", 65536, 0));
    const before = demand.read();
    try std.testing.expectError(error.OutOfMemory, allocator.realloc(moved, 65536));
    const refused = demand.read();
    try std.testing.expectEqual(before.live_bytes, refused.live_bytes);
    try std.testing.expectEqual(before.live_charged_bytes, refused.live_charged_bytes);
    try std.testing.expectEqual(before.failures + 1, refused.failures);
    heap.owner.thread(1).allocator().free(moved);
    try expectRecovered(heap.owner);
    try std.testing.expectEqual(0, demand.read().live_allocations);
    try std.testing.expectEqual(0, demand.read().live_charged_bytes);
}
