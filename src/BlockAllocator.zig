//! Individually reclaimable variable-size allocations in caller-owned fixed backing.
//!
//! Use this allocator for mixed-size objects that retire independently. Adjacent free blocks
//! coalesce. Allocation prefers a fit that leaves a smaller unused suffix and stops at the first
//! fit with a remainder too small to split. Allocation and stats can scan every free block while
//! holding the region's metadata lock. Resize or remap can shrink a block or grow it into the
//! immediately following hole without moving live bytes. Exhaustion never obtains more backing.
//!
//! `init(buffer)` borrows the bytes, discarding unaligned edges. Use one owner per backing region.
//! Move the unused owner to its final address before taking `allocator()`. Keep it and its backing
//! disjoint and in place during use. Allocator values may be copied and used across threads. Stop
//! callers and retire every allocation before `reset()` or ending the backing borrow. To observe
//! allocations, resizes and releases, set `demand` before use or between empty, quiescent phases.
//! Keep the observer alive through its last recorded operation. Allocation metadata and alignment
//! padding count toward the fixed reservation.
//!
//! ```zig
//! const std = @import("std");
//! const baalloc = @import("baalloc");
//!
//! fn use(buffer: []u8) !void {
//!     var storage = baalloc.BlockAllocator.init(buffer);
//!     const allocator = storage.allocator();
//!     const text = try allocator.dupe(u8, "retained text");
//!     defer allocator.free(text);
//!     const rows = try allocator.alloc(u32, 32);
//!     defer allocator.free(rows);
//! }
//! ```
//!
//! A region can serve successive initialization or exceptional-work phases. Reset it only after all
//! allocations and concurrent users retire; it rebuilds the free list in the same backing and keeps
//! any attached Demand observer's cumulative history. Give this helper an empty, quiescent region
//! and a readable source outside its backing. It returns a copied storage report after the copy has
//! been released.
//!
//! ```zig
//! const baalloc = @import("baalloc");
//!
//! pub fn copyThenReset(
//!     storage: *baalloc.BlockAllocator,
//!     source: []const u8,
//! ) !baalloc.BlockAllocator.Stats {
//!     const allocator = storage.allocator();
//!     const copy = try allocator.dupe(u8, source);
//!     allocator.free(copy);
//!     storage.reset();
//!     return storage.stats();
//! }
//! ```
//!
//! Keep the source readable through the copy. An allocation error returns without resetting the
//! region; failure still contributes a refusal if Demand is attached. Neither reset nor a
//! statistics read releases backing. Ending storage requires all users/allocations to finish, then
//! the caller can destroy an allocated owner and free its backing with their construction
//! allocators. BlockAllocator has no deinit and retains no allocator.
//!
//! `Stats.capacity` is aligned usable backing including metadata. `free_bytes` is the sum of holes;
//! `largest_free_block` is the largest hole before allocation headers/alignment. Several small
//! holes cannot satisfy one large request until adjoining releases coalesce them. Treat statistics
//! as a synchronized observation, not an admission or reservation: concurrent calls can change the
//! holes after the read. `allocator()` remains the authority on whether a particular size/alignment
//! fits. Returned Stats remain valid copies after reset or retirement.

const std = @import("std");
const BlockAllocator = @This();
const Demand = @import("Demand.zig");

const Block = struct {
    // Physical block extent, including this header, payload padding and any unsplittable suffix.
    size: usize,
    // Boundary tag for the preceding physical block; zero only at the region's beginning.
    previous_size: usize,
    // Zero marks a free block. Free-list order is independent of physical adjacency.
    requested: usize = 0,
    // These links are meaningful only while this block is free.
    previous_free: ?*Block = null,
    next_free: ?*Block = null,
};
const block_alignment = @alignOf(Block);
const minimum_block = std.mem.alignForward(
    usize,
    @sizeOf(Block) + @sizeOf(*Block) + 1,
    block_alignment,
);

/// Borrowed aligned usable region; preserve its address/lifetime through every allocation/call.
buffer: []align(block_alignment) u8,
/// Free-list bookkeeping, maintained under mutex; use allocator/reset rather than editing.
free_head: ?*Block,
/// Metadata guard; initialize before sharing and keep the owner at its final address.
mutex: std.atomic.Mutex = .unlocked,
/// Current accounting; read through stats for a synchronized copied view.
live_allocations: usize = 0,
/// Current sum of requested live payload lengths; read through stats.
live_bytes: usize = 0,
/// Physical bytes occupied by live blocks, including headers and padding.
live_charged_bytes: usize = 0,
/// Optional caller-owned observations. Set before use or after stopping all callers and returning
/// every allocation. Keep the initialized observer disjoint from this owner and its backing, and at
/// a stable address through its last recorded operation.
demand: ?*Demand = null,

/// One synchronized view of occupied and reusable physical storage.
pub const Stats = struct {
    /// Aligned usable backing, including allocation metadata.
    capacity: usize,
    /// Currently live allocations.
    live_allocations: usize,
    /// Sum of live requested lengths.
    live_bytes: usize,
    /// Physical occupied blocks, including headers and padding.
    live_charged_bytes: usize,
    /// Sum of free block sizes; a request also needs metadata and alignment.
    free_bytes: usize,
    /// Largest contiguous free block, before request overhead.
    largest_free_block: usize,
};

/// Copies the current accounting and walks the free list under the region's metadata lock. Other
/// callers can change the free list between this read and the next allocation.
pub fn stats(self: *BlockAllocator) Stats {
    self.lock();
    defer self.mutex.unlock();
    var result: Stats = .{
        .capacity = self.buffer.len,
        .live_allocations = self.live_allocations,
        .live_bytes = self.live_bytes,
        .live_charged_bytes = self.live_charged_bytes,
        .free_bytes = 0,
        .largest_free_block = 0,
    };
    var cursor = self.free_head;
    while (cursor) |block| : (cursor = block.next_free) {
        result.free_bytes += block.size;
        result.largest_free_block = @max(result.largest_free_block, block.size);
    }
    return result;
}

/// Borrows backing through the last release, discarding unaligned edges. Regions too small for one
/// block have zero capacity and refuse allocation. Use this as the only owner of the backing. Move
/// it to its final address before taking `allocator()`. Copying an owner would give the copies
/// separate locks over the same block headers.
pub fn init(backing: []u8) BlockAllocator {
    const offset = std.mem.alignPointerOffset(backing.ptr, block_alignment) orelse backing.len;
    const remaining = backing.len - @min(offset, backing.len);
    const length = std.mem.alignBackward(usize, remaining, block_alignment);
    const buffer: []align(block_alignment) u8 = if (length < minimum_block) &.{} else @alignCast(
        backing[offset..][0..length],
    );
    var self: BlockAllocator = .{ .buffer = buffer, .free_head = null };
    self.initialize();
    return self;
}

/// Thread-safe adapter borrowing this address and its complete fixed backing. Copied adapters refer
/// to the same owner, not independent allocation regions. Requests include header/alignment costs;
/// exhaustion fails without obtaining additional backing.
pub fn allocator(self: *BlockAllocator) std.mem.Allocator {
    return .{
        .ptr = self,
        .vtable = &.{ .alloc = allocate, .resize = resize, .remap = remap, .free = release },
    };
}

/// Rebuilds the free list in the same backing. Stop all callers and return every allocation first.
/// Observations retain their lifetime totals. Existing allocator values can be reused once callers
/// resume.
pub fn reset(self: *BlockAllocator) void {
    self.lock();
    defer self.mutex.unlock();
    std.debug.assert(
        self.live_allocations == 0 and self.live_bytes == 0 and self.live_charged_bytes == 0,
    );
    self.initialize();
}

fn initialize(self: *BlockAllocator) void {
    self.free_head = null;
    if (self.buffer.len < minimum_block) return;
    const first: *Block = @ptrCast(self.buffer.ptr);
    first.* = .{ .size = self.buffer.len, .previous_size = 0 };
    self.free_head = first;
}

fn lock(self: *BlockAllocator) void {
    while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
}

fn following(self: *const BlockAllocator, block: *Block) ?*Block {
    const address = @intFromPtr(block) + block.size;
    return if (address == @intFromPtr(
        self.buffer.ptr,
    ) + self.buffer.len) null else @ptrFromInt(address);
}

fn removeFree(self: *BlockAllocator, block: *Block) void {
    if (block.previous_free) |previous| previous.next_free = block.next_free else self.free_head =
        block.next_free;
    if (block.next_free) |next| next.previous_free = block.previous_free;
    block.previous_free = null;
    block.next_free = null;
}

fn insertFree(self: *BlockAllocator, block: *Block) void {
    block.requested = 0;
    block.previous_free = null;
    block.next_free = self.free_head;
    if (self.free_head) |head| head.previous_free = block;
    self.free_head = block;
}

fn coalesce(self: *BlockAllocator, value: *Block) *Block {
    var block = value;
    if (self.following(block)) |next| if (next.requested == 0) {
        self.removeFree(next);
        block.size += next.size;
    };
    if (block.previous_size != 0) {
        const previous: *Block = @ptrFromInt(@intFromPtr(block) - block.previous_size);
        if (previous.requested == 0) {
            self.removeFree(previous);
            previous.size += block.size;
            block = previous;
        }
    }
    if (self.following(block)) |next| next.previous_size = block.size;
    return block;
}

fn split(self: *BlockAllocator, block: *Block, size: usize) void {
    if (block.size - size < minimum_block) return;
    const tail: *Block = @ptrFromInt(@intFromPtr(block) + size);
    tail.* = .{ .size = block.size - size, .previous_size = size };
    block.size = size;
    self.insertFree(self.coalesce(tail));
}

fn allocationBlock(self: *BlockAllocator, bytes: []u8) *Block {
    std.debug.assert(@intFromPtr(bytes.ptr) >= @intFromPtr(self.buffer.ptr) + @sizeOf(Block));
    std.debug.assert(
        @intFromPtr(bytes.ptr) + bytes.len <= @intFromPtr(self.buffer.ptr) + self.buffer.len,
    );
    const slot: **Block = @ptrFromInt(@intFromPtr(bytes.ptr) - @sizeOf(*Block));
    const block = slot.*;
    std.debug.assert(block.requested == bytes.len);
    return block;
}

// Minimum physical extent covering the payload end. A suffix too small to split stays charged to
// the allocation, so the installed block can be larger than this minimum.
fn requiredBlockSize(block: *const Block, payload_end: usize) ?usize {
    const length = std.math.sub(usize, payload_end, @intFromPtr(block)) catch return null;
    const padded = std.math.add(usize, length, block_alignment - 1) catch return null;
    return std.mem.alignBackward(usize, padded, block_alignment);
}

const Placement = struct { block: *Block, payload_address: usize, needed_bytes: usize };

// Search and installation share the caller's metadata lock. Prefer the smallest remaining suffix,
// retaining the first candidate on a tie. An unsplittable suffix ends the search immediately. Keep
// selection and installation in the same optimization unit.
inline fn findPlacement(
    self: *BlockAllocator,
    length: usize,
    alignment: std.mem.Alignment,
) ?Placement {
    var cursor = self.free_head;
    var selected: ?*Block = null;
    var payload_address: usize = 0;
    var needed_bytes: usize = 0;
    while (cursor) |block| : (cursor = block.next_free) {
        const start = @intFromPtr(block) + @sizeOf(Block) + @sizeOf(*Block);
        const boundary = @max(alignment.toByteUnits(), @alignOf(*Block));
        const padded = std.math.add(usize, start, boundary - 1) catch continue;
        const address = std.mem.alignBackward(usize, padded, boundary);
        const end = std.math.add(usize, address, length) catch continue;
        const size = requiredBlockSize(block, end) orelse continue;
        if (size > block.size) continue;
        if (selected == null or block.size - size < selected.?.size - needed_bytes) {
            selected = block;
            payload_address = address;
            needed_bytes = size;
            if (block.size - size < minimum_block) break;
        }
    }
    return .{
        .block = selected orelse return null,
        .payload_address = payload_address,
        .needed_bytes = needed_bytes,
    };
}

fn allocate(context: *anyopaque, length: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    std.debug.assert(length > 0);
    const self: *BlockAllocator = @ptrCast(@alignCast(context));
    self.lock();
    defer self.mutex.unlock();
    const placement = self.findPlacement(length, alignment) orelse {
        if (self.demand) |demand| demand.refused(length, alignment);
        return null;
    };
    const block = placement.block;
    self.removeFree(block);
    block.requested = length;
    self.split(block, placement.needed_bytes);
    const slot: **Block = @ptrFromInt(placement.payload_address - @sizeOf(*Block));
    slot.* = block;
    self.live_allocations += 1;
    self.live_bytes += length;
    self.live_charged_bytes += block.size;
    if (self.demand) |demand| demand.allocated(length, alignment, block.size);
    return @ptrFromInt(placement.payload_address);
}

fn resize(context: *anyopaque, bytes: []u8, _: std.mem.Alignment, length: usize, _: usize) bool {
    // Zig can resize a nonempty slice of zero-sized elements without a physical block.
    if (length == 0) {
        @branchHint(.unlikely);
        return bytes.len == 0;
    }
    const self: *BlockAllocator = @ptrCast(@alignCast(context));
    self.lock();
    defer self.mutex.unlock();
    const block = self.allocationBlock(bytes);
    const previous_charge = block.size;
    const end = std.math.add(usize, @intFromPtr(bytes.ptr), length) catch return false;
    const size = requiredBlockSize(block, end) orelse return false;
    if (size > block.size) {
        const next = self.following(block) orelse return false;
        if (next.requested != 0 or size > block.size + next.size) return false;
        self.removeFree(next);
        block.size += next.size;
        if (self.following(block)) |following_block| following_block.previous_size = block.size;
    }
    block.requested = length;
    self.split(block, size);
    self.live_bytes = self.live_bytes - bytes.len + length;
    self.live_charged_bytes = self.live_charged_bytes - previous_charge + block.size;
    if (self.demand) |demand| demand.resized(bytes.len, length, previous_charge, block.size);
    return true;
}

fn remap(
    context: *anyopaque,
    bytes: []u8,
    alignment: std.mem.Alignment,
    length: usize,
    address: usize,
) ?[*]u8 {
    return if (resize(context, bytes, alignment, length, address)) bytes.ptr else null;
}

fn release(context: *anyopaque, bytes: []u8, _: std.mem.Alignment, _: usize) void {
    const self: *BlockAllocator = @ptrCast(@alignCast(context));
    self.lock();
    defer self.mutex.unlock();
    const block = self.allocationBlock(bytes);
    self.live_allocations -= 1;
    self.live_bytes -= bytes.len;
    self.live_charged_bytes -= block.size;
    if (self.demand) |demand| demand.freed(bytes.len, block.size);
    self.insertFree(self.coalesce(block));
}

test "block selection keeps near-fit order and charges the unsplittable suffix" {
    const word = @sizeOf(usize);
    for ([_]usize{ 3 * word, 4 * word }) |newer_length| {
        var backing: [4096]u8 align(64) = undefined;
        var storage = BlockAllocator.init(&backing);
        var demand: Demand = .{};
        storage.demand = &demand;
        const allocator_value = storage.allocator();
        var live: [5]?[]u8 = @splat(null);
        defer for (live) |bytes| if (bytes) |value| allocator_value.free(value);

        live[0] = try allocator_value.alloc(u8, 3 * word);
        live[1] = try allocator_value.alloc(u8, word);
        const before_newer = storage.stats().live_charged_bytes;
        live[2] = try allocator_value.alloc(u8, newer_length);
        const newer_charge = storage.stats().live_charged_bytes - before_newer;
        live[3] = try allocator_value.alloc(u8, word);
        @memset(live[1].?, 0x39);
        @memset(live[3].?, 0xa7);
        const newer_address = live[2].?.ptr;
        allocator_value.free(live[0].?);
        live[0] = null;
        allocator_value.free(live[2].?);
        live[2] = null;

        // Live guards isolate two holes. The newer hole leads the free list. Both leave a suffix
        // too small to reuse, so ties and a slightly closer older fit both keep the newer hole.
        const before_reuse = storage.stats().live_charged_bytes;
        live[4] = try allocator_value.alloc(u8, 2 * word);
        try std.testing.expectEqual(newer_address, live[4].?.ptr);
        const occupied = storage.stats().live_charged_bytes;
        try std.testing.expectEqual(newer_charge, occupied - before_reuse);
        try std.testing.expectEqual(occupied, demand.read().live_charged_bytes);
        try std.testing.expect(std.mem.allEqual(u8, live[1].?, 0x39));
        try std.testing.expect(std.mem.allEqual(u8, live[3].?, 0xa7));
        for (&live) |*bytes| if (bytes.*) |value| {
            allocator_value.free(value);
            bytes.* = null;
        };
        const retired = storage.stats();
        try std.testing.expectEqual(retired.capacity, retired.largest_free_block);
        try std.testing.expectEqual(0, retired.live_allocations);
    }
}

test "fixed block allocator reports zero capacity when aligned backing cannot hold one allocation" {
    const backing = try std.testing.allocator.alignedAlloc(u8, .fromByteUnits(64), 64);
    defer std.testing.allocator.free(backing);
    const demand = try std.testing.allocator.create(Demand);
    defer std.testing.allocator.destroy(demand);

    // Two words cannot hold the block header, pointer slot and a positive request. Vary both raw
    // length and its discarded alignment edges independently.
    for (0..@sizeOf(usize)) |offset| {
        for (0..2 * @sizeOf(usize) + 1) |length| {
            demand.* = .{};
            var storage = BlockAllocator.init(backing[offset..][0..length]);
            storage.demand = demand;
            const empty: Stats = .{
                .capacity = 0,
                .live_allocations = 0,
                .live_bytes = 0,
                .live_charged_bytes = 0,
                .free_bytes = 0,
                .largest_free_block = 0,
            };
            try std.testing.expectEqualDeep(empty, storage.stats());
            try std.testing.expectError(error.OutOfMemory, storage.allocator().alloc(u8, 1));
            storage.reset();
            try std.testing.expectEqualDeep(empty, storage.stats());
            try std.testing.expectError(error.OutOfMemory, storage.allocator().alloc(u8, 1));
            const observed = demand.read();
            try std.testing.expectEqual(2, observed.failures);
            try std.testing.expectEqual(0, observed.allocations);
            try std.testing.expectEqual(0, observed.live_bytes);
            try std.testing.expectEqual(0, observed.live_charged_bytes);
        }
    }

    var storage = BlockAllocator.init(backing);
    const bytes = try storage.allocator().alloc(u8, 1);
    try std.testing.expectEqual(64, storage.stats().capacity);
    storage.allocator().free(bytes);
    const retired = storage.stats();
    try std.testing.expectEqual(64, retired.capacity);
    try std.testing.expectEqual(64, retired.free_bytes);
    try std.testing.expectEqual(64, retired.largest_free_block);
    try std.testing.expectEqual(0, retired.live_charged_bytes);
}

test "the minimum usable block accepts one byte after discarding alignment edges" {
    var backing: [minimum_block + block_alignment]u8 align(block_alignment) = undefined;
    for ([_]usize{ 0, 1 }) |offset| {
        const padding = if (offset == 0) 0 else block_alignment - offset;
        const limit = padding + minimum_block;
        var below = BlockAllocator.init(backing[offset..][0 .. limit - 1]);
        try std.testing.expectEqual(0, below.stats().capacity);
        try std.testing.expectError(error.OutOfMemory, below.allocator().alloc(u8, 1));

        var exact = BlockAllocator.init(backing[offset..][0..limit]);
        const client = exact.allocator();
        try std.testing.expectEqual(minimum_block, exact.stats().capacity);
        {
            const memory = try client.alloc(u8, 1);
            defer client.free(memory);
            try std.testing.expectEqual(0, exact.stats().free_bytes);
            try std.testing.expectError(error.OutOfMemory, client.alloc(u8, 1));
        }
        try std.testing.expectEqual(minimum_block, exact.stats().largest_free_block);
    }
}

test "blocks reclaim arbitrary releases, alignment padding and in-place reservations" {
    const backing = try std.testing.allocator.alloc(u8, 1024 * 1024 + 3);
    defer std.testing.allocator.free(backing);
    var storage = BlockAllocator.init(backing[1..]);
    const allocator_value = storage.allocator();
    var first = try allocator_value.alignedAlloc(u8, .fromByteUnits(4096), 100_000);
    const second = try allocator_value.alloc(u8, 200_000);
    const third = try allocator_value.alloc(u8, 300_000);
    @memset(first, 17);
    @memset(third, 39);
    try std.testing.expectError(error.OutOfMemory, allocator_value.alloc(u8, 600_000));
    try std.testing.expect(!allocator_value.resize(first, 350_000));
    allocator_value.free(second);
    const original = first.ptr;
    first = try allocator_value.realloc(first, 250_000);
    try std.testing.expectEqual(original, first.ptr);
    for (first[0..100_000]) |byte|
        try std.testing.expectEqual(17, byte);
    first = try allocator_value.realloc(first, 2000);
    try std.testing.expectEqual(original, first.ptr);
    const reclaimed = try allocator_value.alloc(u8, 200_000);
    allocator_value.free(first);
    allocator_value.free(third);
    allocator_value.free(reclaimed);
    try std.testing.expectEqual(0, storage.live_allocations);
    try std.testing.expectEqual(0, storage.live_bytes);
    const complete = try allocator_value.alloc(u8, 1_000_000);
    allocator_value.free(complete);
    storage.reset();
    var empty = BlockAllocator.init(backing[0..0]);
    try std.testing.expectError(error.OutOfMemory, empty.allocator().alloc(u8, 1));
}

test "blocks support concurrent allocation and owner releases without fallback" {
    const backing = try std.testing.allocator.alloc(u8, 2 * 1024 * 1024);
    defer std.testing.allocator.free(backing);
    var storage = BlockAllocator.init(backing);
    const demand = try std.testing.allocator.create(Demand);
    defer std.testing.allocator.destroy(demand);
    demand.* = .{};
    storage.demand = demand;
    const State = struct {
        const State = @This();
        storage: *BlockAllocator,
        failure: std.atomic.Value(bool) = .init(false),

        fn run(self: *State) void {
            const allocator_value = self.storage.allocator();
            for (0..2000) |iteration| {
                const first = allocator_value.alignedAlloc(u8, .fromByteUnits(64), 4096) catch {
                    self.failure.store(true, .release);
                    return;
                };
                const second = allocator_value.alloc(u8, 8192) catch {
                    allocator_value.free(first);
                    self.failure.store(true, .release);
                    return;
                };
                const pattern: u8 = @truncate(iteration);
                @memset(first, pattern);
                @memset(second, ~pattern);
                if (!std.mem.allEqual(
                    u8,
                    first,
                    pattern,
                ) or !std.mem.allEqual(u8, second, ~pattern)) {
                    self.failure.store(true, .release);
                }
                allocator_value.free(first);
                allocator_value.free(second);
            }
        }
    };
    var state: State = .{ .storage = &storage };
    {
        const allocator_value = storage.allocator();
        const retained = try allocator_value.alloc(u8, 4096);
        defer allocator_value.free(retained);
        @memset(retained, 0xbc);
        {
            const worker = try std.Thread.spawn(.{}, State.run, .{&state});
            defer worker.join();
            State.run(&state);
        }
        try std.testing.expect(std.mem.allEqual(u8, retained, 0xbc));
    }
    try std.testing.expect(!state.failure.load(.acquire));
    try std.testing.expectEqual(0, storage.live_allocations);
    try std.testing.expectEqual(0, storage.live_bytes);
    const observed = demand.read();
    try std.testing.expectEqual(8001, observed.allocations);
    try std.testing.expectEqual(observed.allocations, observed.releases);
    try std.testing.expectEqual(0, observed.live_allocations);
    try std.testing.expect(observed.peak_charged_bytes > observed.peak_bytes);
    storage.reset();
}

test "blocks recover sentinel, resize, alignment and fragmented refusal in the same backing" {
    const backing = try std.testing.allocator.alloc(u8, 4096 + 9);
    defer std.testing.allocator.free(backing);
    const demand = try std.testing.allocator.create(Demand);
    defer std.testing.allocator.destroy(demand);
    demand.* = .{};
    var storage = BlockAllocator.init(backing[1..]);
    storage.demand = demand;
    const allocator_value = storage.allocator();
    const full = storage.stats();
    const empty = try allocator_value.alloc(u8, 0);
    allocator_value.free(empty);
    try std.testing.expectEqual(0, demand.read().allocations);
    const sentinel = try allocator_value.allocSentinel(u8, 0, 0);
    try std.testing.expectEqual(1, demand.read().allocations);
    var first = try allocator_value.alignedAlloc(u8, .fromByteUnits(256), 256);
    const middle = try allocator_value.alloc(u8, 512);
    const last = try allocator_value.alloc(u8, 512);
    @memset(first, 7);
    @memset(last, 9);
    try std.testing.expect(!allocator_value.resize(first, 1024));
    try std.testing.expectError(error.OutOfMemory, allocator_value.realloc(first, 8192));
    try std.testing.expectError(
        error.OutOfMemory,
        allocator_value.alloc(u8, std.math.maxInt(usize)),
    );
    allocator_value.free(middle);
    try std.testing.expect(allocator_value.resize(first, 600));
    first = first.ptr[0..600];
    for (first[0..256]) |byte|
        try std.testing.expectEqual(7, byte);
    const remapped = allocator_value.remap(first, 64) orelse return error.UnexpectedRemapRefusal;
    try std.testing.expectEqual(first.ptr, remapped.ptr);
    for (remapped) |byte|
        try std.testing.expectEqual(7, byte);
    for (last) |byte|
        try std.testing.expectEqual(9, byte);
    allocator_value.free(last);
    allocator_value.free(sentinel);
    allocator_value.free(remapped);
    const retired = storage.stats();
    try std.testing.expectEqual(full.free_bytes, retired.free_bytes);
    try std.testing.expectEqual(full.largest_free_block, retired.largest_free_block);
    try std.testing.expectEqual(0, retired.live_charged_bytes);
    try std.testing.expectEqual(0, demand.read().live_allocations);
    try std.testing.expectEqual(2, demand.read().failures);
    const complete = try allocator_value.alloc(u8, 3900);
    allocator_value.free(complete);
    storage.reset();
}

test "block adapters resize zero-sized elements without charging backing or recording demand" {
    var backing: [1024]u8 align(64) = undefined;
    var storage = BlockAllocator.init(&backing);
    const allocator_value = storage.allocator();
    var demand: Demand = .{};
    const unused = storage.stats();
    for ([_]?*Demand{ null, &demand }) |observer| {
        storage.demand = observer;
        var elements = try allocator_value.alloc(struct {}, 3);
        try std.testing.expect(allocator_value.resize(elements, 5));
        elements.len = 5;
        const remapped = allocator_value.remap(elements, 7) orelse return error.ExpectedRemap;
        try std.testing.expectEqual(7, remapped.len);
        allocator_value.free(remapped);
        try std.testing.expectEqualDeep(unused, storage.stats());
    }
    try std.testing.expectEqualDeep(Demand.Totals{}, demand.read());
}

test "block demand can change between retired phases using an existing adapter" {
    var backing: [1024]u8 align(64) = undefined;
    var storage = BlockAllocator.init(&backing);
    const allocator_value = storage.allocator();
    var first: Demand = .{};
    var second: Demand = .{};
    storage.demand = &first;
    allocator_value.free(try allocator_value.alloc(u8, 17));
    storage.reset();
    const recorded = first.read();
    try std.testing.expectEqual(1, recorded.allocations);
    try std.testing.expectEqual(1, recorded.releases);
    try std.testing.expectEqual(0, recorded.live_allocations);
    try std.testing.expectEqual(17, recorded.peak_bytes);

    storage.demand = &second;
    allocator_value.free(try allocator_value.alloc(u8, 31));
    const current = second.read();
    try std.testing.expectEqual(1, current.allocations);
    try std.testing.expectEqual(1, current.releases);
    try std.testing.expectEqual(0, current.live_allocations);
    try std.testing.expectEqual(31, current.peak_bytes);
    try std.testing.expectEqualDeep(recorded, first.read());
}

test "blocks preserve independent live bytes through fragmented resize and release" {
    const backing = try std.testing.allocator.alloc(u8, 128 * 1024);
    defer std.testing.allocator.free(backing);
    var storage = BlockAllocator.init(backing);
    const allocator_value = storage.allocator();
    const Entry = struct { bytes: []u8, marker: u8 };
    var slots: [64]?Entry = @splat(null);
    defer for (&slots) |*slot| if (slot.*) |entry| allocator_value.free(entry.bytes);
    var sequence: u64 = 0x851b61a742e06391;
    for (0..4000) |iteration| {
        sequence = sequence *% 6364136223846793005 +% 1442695040888963407;
        const index: usize = @intCast((sequence >> 32) % slots.len);
        if (slots[index]) |entry| {
            for (entry.bytes) |byte|
                try std.testing.expectEqual(entry.marker, byte);
            if (iteration % 3 == 0) {
                const length: usize = @intCast(1 + sequence % 4096);
                const old_length = entry.bytes.len;
                const resized = allocator_value.realloc(entry.bytes, length) catch {
                    // A refused realloc leaves the complete original region live.
                    for (entry.bytes) |byte| try std.testing.expectEqual(entry.marker, byte);
                    continue;
                };
                slots[index] = .{ .bytes = resized, .marker = entry.marker };
                for (resized[0..@min(old_length, resized.len)]) |byte|
                    try std.testing.expectEqual(entry.marker, byte);
                @memset(resized, entry.marker);
            } else {
                allocator_value.free(entry.bytes);
                slots[index] = null;
            }
        } else {
            const length: usize = @intCast(1 + sequence % 4096);
            const bytes = allocator_value.alloc(u8, length) catch continue;
            const marker: u8 = @truncate(iteration);
            @memset(bytes, marker);
            slots[index] = .{ .bytes = bytes, .marker = marker };
        }
    }
    for (&slots) |*slot| if (slot.*) |entry| {
        for (entry.bytes) |byte|
            try std.testing.expectEqual(entry.marker, byte);
        allocator_value.free(entry.bytes);
        slot.* = null;
    };
    try std.testing.expectEqual(0, storage.live_bytes);
    try std.testing.expectEqual(0, storage.live_allocations);
    const complete = try allocator_value.alloc(u8, 120 * 1024);
    allocator_value.free(complete);
}
