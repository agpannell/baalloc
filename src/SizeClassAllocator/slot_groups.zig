//! Ready slots shared by a handle's 64-byte local range or striped group.
//!
//! The caller owns span pins and page leases. A stripe owns the cursor and ready bits for its
//! assigned slots. Cursor acquisition keeps a claim and its assignment together, and each published
//! ready bit transfers one slot back to the group.

const std = @import("std");
const SizeClassAllocator = @import("../SizeClassAllocator.zig");
const callbacks = @import("adapter.zig");
const classes = @import("classes.zig");
const fixtures = @import("fixtures.zig");
const page_supply = @import("arena.zig");
const span_returns = @import("span_returns.zig");
const span_storage = @import("spans.zig");
const storage_model = @import("storage_model.zig");

const TestHeap = fixtures.TestHeap;
const TestLive = storage_model.TestLive;
const TestPause = fixtures.TestPause;
const Thread = SizeClassAllocator.Thread;
const allocate = callbacks.allocate;
const checkLiveModel = storage_model.checkLiveModel;
const classFor = classes.classFor;
const expectRecovered = fixtures.expectRecovered;
const page_size = SizeClassAllocator.page_size;
const pages_per_span = span_storage.pages_per_span;
const quantum = classes.quantum;
const requiredBytes = SizeClassAllocator.requiredBytes;
const small_limit = SizeClassAllocator.small_limit;
const span_size = SizeClassAllocator.span_size;

pub const slot_group_class = classes.classFor(SlotGroup.stride, .@"1").?;

// A pinned range of 64-byte slots in a full span. The cursor selects a slot or marks an inactive or
// shared range. The base and slot states fit together on one cache line.
pub const SlotGroup = extern struct {
    pub const stride = 64;
    pub const slots = 32;
    pub const unavailable_cursor = slots;
    pub const shared_cursor = slots + 1;
    pub const extent = slots * stride;
    pub const enabled = @sizeOf(usize) == 8;
    pub const route_mask = 3;
    pub const shared_route = 1;
    // The extension is backed by a provider lease or by slots in the original span.
    pub const leased_route = 2;
    pub const span_extension_route = 3;

    available: [slots]std.atomic.Value(bool) align(64) = @splat(.init(false)),
    // Subtract the route tag from the aligned base. A slot's address difference keeps the same
    // range and index, with the tag in its low bits.
    route: std.atomic.Value(usize) = .init(0),
    shared_group: if (enabled) *SharedGroup else [0]u8 = if (enabled) undefined else .{},
    local_base: if (enabled) std.atomic.Value(usize) else [0]u8 = if (enabled) .init(0) else .{},
    // A cached stripe pointer is valid for this initialization of the handle.
    identity: if (enabled) usize else [0]u8 = if (enabled) 0 else .{},

    pub inline fn routeTag(encoded: usize) usize {
        return (0 -% encoded) & route_mask;
    }

    pub inline fn addressOf(encoded: usize) usize {
        return encoded +% routeTag(encoded);
    }

    pub inline fn localBase(self: *const SlotGroup) usize {
        return if (enabled) self.local_base.load(.monotonic) else 0;
    }

    pub inline fn sharedBase(self: *const SlotGroup) usize {
        const encoded = self.route.load(.monotonic);
        return if (routeTag(encoded) != 0) addressOf(encoded) else 0;
    }
};

// A shared ready range starts with four arrays in its original span. Available metadata can add
// arrays when a guarded sweep cannot find a slot. Each caller prefers one array, and returns go to
// the array that supplied the slot.
pub const SharedGroup = struct {
    pub const stripe_count = 4;
    pub const paired_count = 12;
    pub const extended_count = 2 * paired_count;
    pub const slots_per_stripe = SlotGroup.slots;
    pub const slots = stripe_count * slots_per_stripe;
    pub const extent = slots * SlotGroup.stride;
    const max_slots = extended_count * slots_per_stripe;
    pub const expanded_bit = 1;
    pub const uncached_registration = std.math.maxInt(usize) - 1;
    pub const max_extent = max_slots * SlotGroup.stride;
    pub const overflow_slots = max_slots - slots;
    pub const overflow_extent = overflow_slots * SlotGroup.stride;

    pub const Stripe = struct {
        // Zero closes the stripe. Any other token identifies an aligned address and slot index.
        const slot_mask: usize = SlotGroup.stride - 1;
        ready: [slots_per_stripe]std.atomic.Value(bool) align(64) = @splat(.init(false)),
        cursor: std.atomic.Value(usize) = .init(0),
        caller: std.atomic.Value(usize) = .init(0),

        pub inline fn takeCursor(stripe: *Stripe) ?usize {
            const token = stripe.cursor.swap(0, .acquire);
            // Open cursors always contain a nonzero aligned slot address.
            return if (token < SlotGroup.stride) null else token;
        }

        pub inline fn putCursor(stripe: *Stripe, token: usize) void {
            stripe.cursor.store(token, .release);
        }

        pub fn publish(stripe: *Stripe, base: usize) void {
            std.debug.assert(base != 0 and base % SlotGroup.stride == 0);
            for (&stripe.ready) |*ready|
                ready.store(true, .release);
            stripe.putCursor(base);
        }

        inline fn takeReady(stripe: *Stripe, index: usize) bool {
            const ready = &stripe.ready[index];
            if (!ready.load(.acquire)) return false;
            ready.store(false, .monotonic);
            return true;
        }

        pub inline fn take(stripe: *Stripe, comptime sweep: bool) ?[*]u8 {
            const cursor = stripe.takeCursor() orelse return null;
            const address = cursor & ~slot_mask;
            const first = cursor & slot_mask;
            var next = cursor;
            defer stripe.putCursor(next);
            if (!sweep) {
                const step = SlotGroup.stride + 1;
                next = if (first + 1 == slots_per_stripe) cursor - first * step else cursor + step;
                if (!stripe.takeReady(first)) return null;
                return @ptrFromInt(address);
            }
            const base = address - first * SlotGroup.stride;
            for (0..slots_per_stripe) |step| {
                const slot = (first + step) % slots_per_stripe;
                if (!stripe.takeReady(slot)) continue;
                const following = (slot + 1) % slots_per_stripe;
                next = (base + following * SlotGroup.stride) | following;
                return @ptrFromInt(base + slot * SlotGroup.stride);
            }
            return null;
        }
    };

    pub inline fn wrapStripe(index: usize, active: usize) usize {
        return if (index >= active) index - active else index;
    }

    // The heap places one of these records in backing for each four configured handles.
    pub const Extension = struct {
        stripes: [extended_count - stripe_count]Stripe = @splat(.{}),
        claimed: std.atomic.Value(bool) = .init(false),
        // Read independently of the primary route so changing the primary assignment cannot make a
        // delayed reader mistake another address for a slot in this range.
        overflow_base: std.atomic.Value(usize) = .init(0),
        // The handle guard owns the lease. A live slot keeps its provenance and lease stable.
        first_page: ?usize = null,

        pub inline fn readyAt(extension: *Extension, slot: usize) *std.atomic.Value(bool) {
            return &extension.stripes[slot / slots_per_stripe].ready[slot % slots_per_stripe];
        }

        const handles_per_extension = 4;

        pub fn countForHandles(handles: usize) usize {
            return (handles - 1) / handles_per_extension + 1;
        }
    };

    stripes: [stripe_count]Stripe = @splat(.{}),
    extension: std.atomic.Value(?*Extension) = .init(null),
    // A nonzero registration describes the live arrays and identifies their cached selection.
    registration: std.atomic.Value(usize) = .init(0),
    // Identifies scalar callers on guarded misses. The handle guard protects this field.
    previous_64_caller: ?std.Thread.Id = null,

    pub inline fn publishReady(ready: *std.atomic.Value(bool)) void {
        if (std.debug.runtime_safety) std.debug.assert(!ready.load(.monotonic));
        ready.store(true, .release);
    }

    pub inline fn count(extension: ?*Extension) usize {
        return if (extension != null) extended_count else stripe_count;
    }

    pub inline fn stripeAt(group: *SharedGroup, extension: ?*Extension, index: usize) *Stripe {
        if (index < stripe_count) return &group.stripes[index];
        return &extension.?.stripes[index - stripe_count];
    }

    // Keep a registration distinct from all earlier backing assignments, including assignments
    // owned by a heap that reused this address. On exhaustion the range still supports scanning.
    pub fn issueRegistration() usize {
        var next = next_shared_registration.load(.monotonic);
        while (next < uncached_registration) {
            next = next_shared_registration.cmpxchgWeak(
                next,
                next + 2,
                .monotonic,
                .monotonic,
            ) orelse return next;
        }
        return uncached_registration;
    }

    pub noinline fn assignStripe(group: *SharedGroup, extension: ?*Extension, active: usize) usize {
        const id: usize = @intCast(std.Thread.getCurrentId());
        const caller = id +% 1;
        const spacing: usize = if (extension == null) 1 else 2;
        const preferred = if (active == stripe_count) id % stripe_count else id % paired_count;
        if (caller != 0) {
            for (0..active) |offset| {
                const index = wrapStripe(preferred + offset, active) * spacing;
                if (group.stripeAt(
                    extension,
                    index,
                ).caller.load(.monotonic) == caller) return index;
            }
            for (0..active) |offset| {
                const index = wrapStripe(preferred + offset, active) * spacing;
                const tag = &group.stripeAt(extension, index).caller;
                if (tag.load(
                    .monotonic,
                ) == 0 and tag.cmpxchgStrong(
                    0,
                    caller,
                    .monotonic,
                    .monotonic,
                ) == null) return index;
            }
        }
        return preferred * spacing;
    }

    // Enter with the handle guard held. Close every stripe before removing its pins. The cursor
    // keeps delayed claimants out until a new assignment publishes its base and flags.
    pub fn takeForDrain(group: *SharedGroup, extension: ?*Extension, active: usize) bool {
        return group.takeStripeRange(extension, 0, active);
    }

    // The handle guard keeps this stripe range assigned while its flags are withdrawn.
    pub fn takeStripeRange(
        group: *SharedGroup,
        extension: ?*Extension,
        first: usize,
        end: usize,
    ) bool {
        for (first..end) |index| {
            const stripe = group.stripeAt(extension, index);
            for (&stripe.ready) |*ready| if (!ready.load(.monotonic)) return false;
        }
        var cursors: [extended_count]usize = undefined;
        var acquired: usize = 0;
        var drained = false;
        defer if (!drained) {
            for (cursors[0..acquired], 0..) |cursor, index|
                group.stripeAt(extension, first + index).putCursor(cursor);
        };
        for (first..end) |index| {
            const stripe = group.stripeAt(extension, index);
            cursors[acquired] = stripe.takeCursor() orelse return false;
            acquired += 1;
            for (&stripe.ready) |*ready| if (!ready.load(.acquire)) return false;
        }
        for (first..end) |index| {
            const stripe = group.stripeAt(extension, index);
            for (&stripe.ready) |*ready|
                ready.store(false, .monotonic);
        }
        drained = true;
        return true;
    }

    pub fn claimExtension(group: *SharedGroup, extensions: []Extension) void {
        if (group.extension.load(.monotonic) != null) return;
        for (extensions) |*extension| {
            if (extension.claimed.load(
                .monotonic,
            ) or extension.claimed.swap(true, .acquire)) continue;
            // This group keeps the extension until heap deinitialization.
            group.extension.store(extension, .monotonic);
            return;
        }
    }
};

var next_shared_registration: std.atomic.Value(usize) = .init(2);

pub inline fn isGroupRequest(length: usize, alignment: std.mem.Alignment) bool {
    if (!SlotGroup.enabled or length > SlotGroup.stride) return false;
    const extent = (length -% 1) | (alignment.toByteUnits() - 1);
    return extent >= SlotGroup.stride - quantum and extent < SlotGroup.stride;
}

pub inline fn takeGroupSlot(self: *Thread, comptime sweep: bool, comptime guarded: bool) ?[*]u8 {
    const group = &self.slot_group;
    const start: usize = self.local_slot_cursor.load(.monotonic);
    if (start >= SlotGroup.slots) return null;
    const window = if (sweep) SlotGroup.slots else 1;
    for (0..window) |step| {
        const slot = (start + step) % SlotGroup.slots;
        const state = &group.available[slot];
        if (sweep and !state.load(.monotonic)) continue;
        if (!state.swap(false, .acquire)) continue;
        TestPause.afterLocalClaim();
        self.local_slot_cursor.store(@intCast((slot + 1) % SlotGroup.slots), .monotonic);
        // The claimed flag pins this range through shared activation.
        const base: [*]align(SlotGroup.stride) u8 = @ptrFromInt(group.localBase());
        return base + slot * SlotGroup.stride;
    }
    if (SlotGroup.routeTag(group.route.load(.monotonic)) != 0) {
        @branchHint(.unlikely);
        closePromotedCursor(self, guarded);
    }
    return null;
}

noinline fn closePromotedCursor(self: *Thread, comptime guarded: bool) void {
    if (!guarded) page_supply.lockInventory(&self.mutex);
    defer if (!guarded) self.mutex.unlock();
    if (SlotGroup.routeTag(
        self.slot_group.route.load(.monotonic),
    ) != 0) self.local_slot_cursor.store(SlotGroup.shared_cursor, .monotonic);
}

pub inline fn returnGroupSlot(self: *Thread, address: usize) bool {
    const group = &self.slot_group;
    const encoded = group.route.load(.monotonic);
    if (encoded == 0) return false;
    const offset = address -% encoded;
    const tag = offset & SlotGroup.route_mask;
    std.debug.assert(tag == SlotGroup.routeTag(encoded));
    if (tag != 0) {
        @branchHint(.unlikely);
        return returnSharedSlot(group, address, offset, tag);
    }
    return returnLocalGroupSlot(group, offset);
}

inline fn returnParkedSlot(group: *SlotGroup, address: usize) bool {
    const base = group.localBase();
    return base != 0 and returnLocalGroupSlot(group, address -% base);
}

inline fn returnLocalGroupSlot(group: *SlotGroup, offset: usize) bool {
    if (offset >= SlotGroup.extent) return false;
    std.debug.assert(offset % SlotGroup.stride == 0);
    const state = &group.available[offset / SlotGroup.stride];
    if (std.debug.runtime_safety) std.debug.assert(!state.load(.monotonic));
    state.store(true, .release);
    return true;
}

pub inline fn takePreferredShared(self: *Thread) ?[*]u8 {
    if (self.slot_group.identity != shared_selection.identity) return null;
    // A matching backing identity was installed with a real stripe.
    const first = shared_selection.stripe.?;
    if (first.take(false)) |bytes| return bytes;
    const second = shared_selection.spill orelse return null;
    const bytes = second.take(false) orelse return null;
    shared_selection.stripe = second;
    shared_selection.spill = first;
    return bytes;
}

pub noinline fn takeSharedGroup(self: *Thread, comptime sweep: bool) ?[*]u8 {
    if (!SlotGroup.enabled) return null;
    const group = self.slot_group.shared_group;
    const registration = group.registration.load(.acquire);
    if (registration == 0) return null;
    const extension = if (registration & SharedGroup.expanded_bit != 0) group.extension.load(
        .monotonic,
    ).? else null;
    const count = SharedGroup.count(extension);
    const preferred_count: usize = if (extension == null) SharedGroup.stripe_count else SharedGroup
        .paired_count;
    const preferred = if (shared_selection.registration == registration) shared_selection
        .index else block: {
        const index = group.assignStripe(extension, preferred_count);
        if (registration & ~@as(
            usize,
            SharedGroup.expanded_bit,
        ) != SharedGroup.uncached_registration and self.slot_group.identity != SharedGroup
            .uncached_registration)
        {
            shared_selection = .{
                .identity = self.slot_group.identity,
                .registration = registration,
                .stripe = group.stripeAt(extension, index),
                .spill = if (extension == null) null else group.stripeAt(extension, index + 1),
                .index = index,
            };
        }
        break :block index;
    };
    const secondary = if (extension == null) count else preferred + 1;
    // A busy or occupied head does not exhaust an expanded pair. Use its returned slots before
    // transferring ownership of a neighboring line.
    if (extension != null) {
        if (group.stripeAt(extension, preferred).take(true)) |bytes| return bytes;
        if (group.stripeAt(extension, secondary).take(true)) |bytes| return bytes;
    } else if (group.stripes[preferred].take(sweep)) |bytes| {
        return bytes;
    }
    for (1..count) |offset| {
        const index = SharedGroup.wrapStripe(preferred + offset, count);
        if (index == secondary) continue;
        if (group.stripeAt(extension, index).take(sweep)) |bytes| return bytes;
    }
    return null;
}

inline fn returnSharedSlot(group: *SlotGroup, address: usize, offset: usize, tag: usize) bool {
    if (!SlotGroup.enabled) return false;
    if (offset >= SharedGroup.extent) {
        if (tag <= SlotGroup.shared_route) return returnParkedSlot(group, address);
        return returnOverflowSlot(group, address);
    }
    std.debug.assert(offset % SlotGroup.stride == tag);
    const slot = offset / SlotGroup.stride;
    const stripe = &group.shared_group.stripes[slot / SharedGroup.slots_per_stripe];
    const ready = &stripe.ready[slot % SharedGroup.slots_per_stripe];
    SharedGroup.publishReady(ready);
    return true;
}

inline fn returnOverflowSlot(group: *SlotGroup, address: usize) bool {
    // The expanded route publishes the extension and backing together. An unrelated live slot can
    // reach this probe while the route changes.
    const encoded = group.route.load(.acquire);
    const tag = SlotGroup.routeTag(encoded);
    if (tag <= SlotGroup.shared_route) return returnParkedSlot(group, address);
    const extension = group.shared_group.extension.load(.monotonic).?;
    const base = extension.overflow_base.load(.monotonic);
    const offset = address -% base;
    if (offset >= SharedGroup.overflow_extent or base == 0) {
        return returnParkedSlot(group, address);
    }
    std.debug.assert(offset % SlotGroup.stride == 0);
    const slot = offset / SlotGroup.stride;
    SharedGroup.publishReady(extension.readyAt(slot));
    return true;
}

pub fn publishGroup(self: *Thread, base: usize) void {
    const group = &self.slot_group;
    // Establish the route before exposing slots to a claimant.
    group.local_base.store(base, .monotonic);
    group.route.store(base, .monotonic);
    for (&group.available) |*state|
        state.store(true, .release);
    self.local_slot_cursor.store(0, .monotonic);
}

const stripes_per_overflow_page = @divExact(
    page_size,
    SharedGroup.slots_per_stripe * SlotGroup.stride,
);

pub const OverflowPage = [stripes_per_overflow_page]SharedGroup.Stripe;

pub const shared_overflow_pages = @divExact(SharedGroup.overflow_extent, page_size);

pub fn overflowPage(extension: *SharedGroup.Extension, index: usize) *OverflowPage {
    return extension.stripes[index * stripes_per_overflow_page ..][0..stripes_per_overflow_page];
}

threadlocal var shared_selection: struct {
    identity: usize = 0,
    registration: usize = 0,
    stripe: ?*SharedGroup.Stripe = null,
    spill: ?*SharedGroup.Stripe = null,
    index: usize = 0,
} = .{};

test "64-byte slot group routing agrees with class selection" {
    for (0..@bitSizeOf(usize)) |exponent| {
        const alignment: std.mem.Alignment = .fromByteUnits(@as(usize, 1) << @intCast(exponent));
        for (0..small_limit + 2) |length|
            try std.testing.expectEqual(
                SlotGroup.enabled and classFor(length, alignment) == slot_group_class,
                isGroupRequest(length, alignment),
            );
    }
}

test "returning a group through different handles still permits full recovery" {
    if (!SlotGroup.enabled) return error.SkipZigTest;
    const heap = try TestHeap.create(pages_per_span, 2);
    defer heap.destroy();
    const origin = heap.owner.thread(0);
    const allocator = origin.allocator();
    const size = SlotGroup.stride;
    allocator.free(try allocator.alloc(u8, size));
    const base = origin.slot_group.localBase();
    try std.testing.expect(base != 0);
    const first = try allocator.alloc(u8, size);
    const second = try allocator.alloc(u8, size);
    origin.flush();
    try std.testing.expectEqual(base, origin.slot_group.localBase());
    try std.testing.expectEqual(2, heap.owner.snapshot().live_small_allocations);
    heap.owner.free(first);
    heap.owner.thread(1).allocator().free(second);
    try expectRecovered(heap.owner);
    try std.testing.expectEqual(0, origin.slot_group.localBase());
}

test "a handoff handle forms a 64-byte group from a single pending lane" {
    if (!SlotGroup.enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |multiple_lanes| {
        const heap = try TestHeap.create(2 * pages_per_span, 3);
        defer heap.destroy();
        const origin = heap.owner.thread(0);
        const allocator = origin.allocator();
        const first_receiver = heap.owner.thread(1).allocator();
        const other_receiver = heap.owner.thread(2).allocator();

        var issued: [2]?[]u8 = @splat(null);
        defer for (issued) |entry| if (entry) |bytes| allocator.free(bytes);
        for (&issued) |*entry| entry.* = try allocator.alloc(u8, SlotGroup.stride);
        const first = issued[0].?.ptr;
        const span = page_supply.locate(heap.owner, issued[0].?).small;
        try std.testing.expectEqual(0, origin.slot_group.localBase());

        // A foreign bitmap return places the origin on the handoff allocation path.
        const marker = try first_receiver.alloc(u8, span_returns.min_bitmap_stride);
        allocator.free(marker);
        first_receiver.free(issued[0].?);
        issued[0] = null;
        const second_receiver = if (multiple_lanes) other_receiver else first_receiver;
        second_receiver.free(issued[1].?);
        issued[1] = null;

        const recycled = try allocator.alloc(u8, SlotGroup.stride);
        const group_base = origin.slot_group.localBase();
        first_receiver.free(recycled);
        if (multiple_lanes) {
            try std.testing.expectEqual(0, group_base);
        } else {
            try std.testing.expectEqual(@intFromPtr(span.base), group_base);
            try std.testing.expectEqual(first, recycled.ptr);
        }
        try expectRecovered(heap.owner);
    }
}

test "a ready group can reuse the unissued tail while an older slot stays live" {
    if (!SlotGroup.enabled) return error.SkipZigTest;
    const heap = try TestHeap.create(pages_per_span, 1);
    defer heap.destroy();
    const handle = heap.owner.thread(0);
    const allocator = handle.allocator();
    const old = try allocator.alloc(u8, SlotGroup.stride);
    @memset(old, 0x5a);
    const span = page_supply.locate(heap.owner, old).small;
    var burst: [SlotGroup.slots][]u8 = undefined;
    for (&burst) |*slot| slot.* = try allocator.alloc(u8, SlotGroup.stride);
    for (burst) |slot|
        allocator.free(slot);
    try std.testing.expectEqual(1, span.outstanding);

    const reused = try allocator.alloc(u8, SlotGroup.stride);
    const group_base = @intFromPtr(span.base) + (1 + burst.len) * SlotGroup.stride;
    try std.testing.expectEqual(group_base, @intFromPtr(reused.ptr));
    try std.testing.expectEqual(group_base, handle.slot_group.localBase());
    allocator.free(reused);
    handle.flush();
    try std.testing.expectEqual(0, handle.slot_group.localBase());
    try std.testing.expectEqual(1, span.outstanding);
    try std.testing.expect(std.mem.allEqual(u8, old, 0x5a));
    allocator.free(old);
    try expectRecovered(heap.owner);
}

test "shared ready slots preserve live allocations through flush and foreign free" {
    if (!SlotGroup.enabled) return error.SkipZigTest;
    const fixture = try TestHeap.create(2 * pages_per_span, 2);
    defer fixture.destroy();
    const handle = fixture.owner.thread(0);
    const allocator = handle.allocator();
    const first = try allocator.alloc(u8, 64);
    const second = try allocator.alloc(u8, 64);
    @memset(first, 0xa1);
    @memset(second, 0xb2);

    const Caller = struct {
        fn allocate(adapter: std.mem.Allocator, out: *?[]u8) void {
            const slot = adapter.alloc(u8, 64) catch return;
            @memset(slot, 0xc3);
            out.* = slot;
        }
    };
    var result: ?[]u8 = null;
    const worker = try std.Thread.spawn(.{}, Caller.allocate, .{ allocator, &result });
    worker.join();
    const third = result orelse return error.OutOfMemory;
    const base = handle.slot_group.sharedBase();
    try std.testing.expect(base != 0);
    try std.testing.expect(@intFromPtr(third.ptr) -% base < SharedGroup.max_extent);
    try std.testing.expectEqual(3, fixture.owner.snapshot().live_small_allocations);
    try std.testing.expectEqual(192, fixture.owner.snapshot().live_small_charged_bytes);

    handle.flush();
    try std.testing.expectEqual(base, handle.slot_group.sharedBase());
    try std.testing.expect(std.mem.allEqual(u8, third, 0xc3));
    try std.testing.expect(allocator.resize(third, 16));
    fixture.owner.thread(1).allocator().free(third[0..16]);
    try std.testing.expectEqual(0, fixture.owner.snapshot().pending_returns);
    try std.testing.expectEqual(128, fixture.owner.snapshot().live_small_charged_bytes);
    handle.flush();
    try std.testing.expectEqual(0, handle.slot_group.sharedBase());
    try std.testing.expect(std.mem.allEqual(u8, first, 0xa1));
    try std.testing.expect(std.mem.allEqual(u8, second, 0xb2));
    allocator.free(first);
    allocator.free(second);
    try expectRecovered(fixture.owner);
}

test "shared stripes can open while older local slots remain live" {
    if (!SlotGroup.enabled) return error.SkipZigTest;
    const heap = try TestHeap.create(2 * pages_per_span, 2);
    defer heap.destroy();
    const handle = heap.owner.thread(0);
    const allocator = handle.allocator();
    var older = try allocator.alloc(u8, SlotGroup.stride);
    defer allocator.free(older);
    {
        var burst: [SlotGroup.slots][]u8 = undefined;
        var filled: usize = 0;
        defer for (burst[0..filled]) |slot| allocator.free(slot);
        for (&burst) |*slot| {
            slot.* = try allocator.alloc(u8, SlotGroup.stride);
            filled += 1;
        }
    }
    var local = try allocator.alloc(u8, SlotGroup.stride);
    defer allocator.free(local);
    var second_local = try allocator.alloc(u8, SlotGroup.stride);
    defer allocator.free(second_local);
    @memset(local, 0x5a);
    @memset(second_local, 0xb2);
    const local_base = handle.slot_group.localBase();
    try std.testing.expect(local_base != 0);

    const Claim = struct {
        fn run(adapter: std.mem.Allocator, result: *?[]u8) void {
            result.* = adapter.alloc(u8, SlotGroup.stride) catch null;
        }

        fn promote(target: *Thread) bool {
            span_storage.lock(target);
            defer target.mutex.unlock();
            const inventory = &target.classes[@backingInt(slot_group_class)];
            target.slot_group.shared_group.previous_64_caller = std.Thread.getCurrentId() ^ 1;
            return span_storage.prepareSharedGroup(target, inventory.active.?, inventory);
        }
    };
    var pause: TestPause = .{ .point = .after_local_claim };
    try pause.install();
    defer TestPause.clear();
    var result: ?[]u8 = null;
    defer if (result) |bytes| allocator.free(bytes);
    var shared = block: {
        const caller = try std.Thread.spawn(.{}, Claim.run, .{ allocator, &result });
        defer caller.join();
        defer pause.proceed.set(std.testing.io);
        try pause.waitUntilReached();
        try std.testing.expect(Claim.promote(handle));
        break :block try allocator.alloc(u8, SlotGroup.stride);
    };
    defer allocator.free(shared);
    const claimed_local = result orelse return error.OutOfMemory;
    try std.testing.expect(@intFromPtr(claimed_local.ptr) -% local_base < SlotGroup.extent);
    const shared_base = handle.slot_group.sharedBase();
    try std.testing.expect(shared_base != 0);
    try std.testing.expect(@intFromPtr(shared.ptr) -% shared_base < SharedGroup.extent);
    try std.testing.expectEqual(local_base, handle.slot_group.localBase());
    try std.testing.expectEqual(5, heap.owner.snapshot().live_small_allocations);

    // The delayed claim advanced the old cursor. Exhaust the rest of that range and check that the
    // next allocation closes the cursor and uses the shared stripes.
    {
        var remaining_local: [SlotGroup.slots - 3][]u8 = undefined;
        var filled: usize = 0;
        defer for (remaining_local[0..filled]) |slot| allocator.free(slot);
        for (&remaining_local) |*slot| {
            slot.* = try allocator.alloc(u8, SlotGroup.stride);
            filled += 1;
            try std.testing.expect(@intFromPtr(slot.ptr) -% local_base < SlotGroup.extent);
        }
        const next_shared = try allocator.alloc(u8, SlotGroup.stride);
        defer allocator.free(next_shared);
        try std.testing.expect(@intFromPtr(next_shared.ptr) -% shared_base < SharedGroup.extent);
        try std.testing.expectEqual(
            SlotGroup.shared_cursor,
            handle.local_slot_cursor.load(.monotonic),
        );
    }

    try std.testing.expect(std.mem.allEqual(u8, local, 0x5a));
    heap.owner.thread(1).allocator().free(local);
    local = local[0..0];
    allocator.free(claimed_local);
    result = null;
    allocator.free(shared);
    shared = shared[0..0];
    handle.flush();
    try std.testing.expectEqual(local_base, handle.slot_group.localBase());
    try std.testing.expectEqual(0, handle.slot_group.sharedBase());
    try std.testing.expectEqual(2, heap.owner.snapshot().live_small_allocations);
    try std.testing.expect(std.mem.allEqual(u8, second_local, 0xb2));

    try std.testing.expect(Claim.promote(handle));
    {
        const replacement = try allocator.alloc(u8, SlotGroup.stride);
        defer allocator.free(replacement);
        const reopened = handle.slot_group.sharedBase();
        try std.testing.expect(@intFromPtr(replacement.ptr) -% reopened < SharedGroup.extent);
        handle.freeBatch(&.{second_local});
        second_local = second_local[0..0];
        handle.flush();
        try std.testing.expectEqual(reopened, handle.slot_group.sharedBase());
        try std.testing.expectEqual(0, handle.slot_group.localBase());
        try std.testing.expectEqual(2, heap.owner.snapshot().live_small_allocations);
        allocator.free(older);
        older = older[0..0];
    }
    try expectRecovered(heap.owner);
}

test "a peer can borrow a ready shared slot from a full span" {
    if (!SlotGroup.enabled) return error.SkipZigTest;
    const fixture = try TestHeap.create(pages_per_span, 2);
    defer fixture.destroy();
    const handle = fixture.owner.thread(0);
    const allocator = handle.allocator();
    const peer = fixture.owner.thread(1).allocator();
    var slots: [span_size / 64][]u8 = undefined;
    var filled: usize = 0;
    defer for (slots[0..filled]) |slot| allocator.free(slot);
    for (slots[0..2]) |*slot| {
        slot.* = try allocator.alloc(u8, 64);
        filled += 1;
    }
    const Caller = struct {
        fn allocate(adapter: std.mem.Allocator, out: *?[]u8) void {
            out.* = adapter.alloc(u8, 64) catch null;
        }
    };
    var result: ?[]u8 = null;
    const worker = try std.Thread.spawn(.{}, Caller.allocate, .{ allocator, &result });
    worker.join();
    slots[2] = result orelse return error.OutOfMemory;
    filled += 1;
    const base = handle.slot_group.sharedBase();
    try std.testing.expect(base != 0);
    try std.testing.expect(@intFromPtr(slots[2].ptr) -% base < SharedGroup.max_extent);
    for (slots[3..]) |*slot| {
        slot.* = try allocator.alloc(u8, 64);
        filled += 1;
    }
    try std.testing.expectError(error.OutOfMemory, peer.alloc(u8, 64));
    const recycled = @intFromPtr(slots[2].ptr);
    allocator.free(slots[2]);
    slots[2] = slots[2][0..0];
    slots[2] = try peer.alloc(u8, 64);
    try std.testing.expectEqual(recycled, @intFromPtr(slots[2].ptr));
    for (slots) |slot|
        allocator.free(slot);
    filled = 0;
    try expectRecovered(fixture.owner);
}

test "shared handles compete for one extension and both recover their original spans" {
    if (!SlotGroup.enabled) return error.SkipZigTest;
    const heap = try TestHeap.create(2 * pages_per_span, 2);
    defer heap.destroy();
    const first = heap.owner.thread(0);
    const second = heap.owner.thread(1);
    var locals: [2][2]?[]u8 = @splat(@splat(null));
    defer for (locals) |pair| {
        for (pair) |slot| if (slot) |bytes| heap.owner.free(bytes);
    };
    for ([_]*Thread{ first, second }, &locals) |handle, *pair| {
        for (pair) |*slot| slot.* = try handle.allocator().alloc(u8, 64);
    }
    const count = SharedGroup.slots + 1;
    const Worker = struct {
        fn alloc(handle: *Thread, gate: *std.atomic.Value(bool), output: *[count]?[]u8) void {
            while (!gate.load(.acquire)) std.atomic.spinLoopHint();
            const allocator = handle.allocator();
            for (output) |*slot| slot.* = allocator.alloc(u8, 64) catch return;
        }
    };
    var start: std.atomic.Value(bool) = .init(false);
    var claimed: [2][count]?[]u8 = @splat(@splat(null));
    defer for (claimed) |group| {
        for (group) |slot| if (slot) |bytes| heap.owner.free(bytes);
    };
    const a = try std.Thread.spawn(.{}, Worker.alloc, .{ first, &start, &claimed[0] });
    const b = std.Thread.spawn(.{}, Worker.alloc, .{ second, &start, &claimed[1] }) catch |err| {
        start.store(true, .release);
        a.join();
        return err;
    };
    start.store(true, .release);
    a.join();
    b.join();
    const one = first.slot_group.shared_group.extension.load(.monotonic);
    const two = second.slot_group.shared_group.extension.load(.monotonic);
    try std.testing.expect((one == null) != (two == null));
    try std.testing.expectEqual(4 + 2 * count, heap.owner.snapshot().live_small_allocations);
    for ([_]*Thread{ first, second }, &claimed, &locals) |handle, *new_slots, *pair| {
        try std.testing.expect(handle.slot_group.sharedBase() != 0);
        const allocator = handle.allocator();
        for (new_slots) |*slot| {
            allocator.free(slot.* orelse return error.OutOfMemory);
            slot.* = null;
        }
        for (pair) |*slot| {
            allocator.free(slot.*.?);
            slot.* = null;
        }
    }
    try expectRecovered(heap.owner);
}

test "cached shared stripes expire when backing is initialized again" {
    if (!SlotGroup.enabled) return error.SkipZigTest;
    const heap = try TestHeap.create(8 * pages_per_span, 2);
    defer std.testing.allocator.destroy(heap.owner);
    defer std.testing.allocator.free(heap.backing);
    const previous = shared_selection;
    defer shared_selection = previous;

    const Setup = struct {
        fn prepare(handle: *Thread) ![]u8 {
            const allocator = handle.allocator();
            const bytes = try allocator.alloc(u8, SlotGroup.stride);
            errdefer allocator.free(bytes);
            const inventory = &handle.classes[@backingInt(slot_group_class)];
            span_storage.lock(handle);
            defer handle.mutex.unlock();
            handle.slot_group.shared_group.previous_64_caller = std.Thread.getCurrentId() ^ 1;
            try std.testing.expect(span_storage.prepareSharedGroup(
                handle,
                inventory.active.?,
                inventory,
            ));
            try std.testing.expect(span_storage.extendSharedGroup(handle));
            return bytes;
        }
    };

    const group_address, const cached_stripe = old: {
        defer heap.owner.deinit();
        const handle = heap.owner.thread(0);
        const first = try Setup.prepare(handle);
        defer handle.allocator().free(first);
        const group = handle.slot_group.shared_group;
        const index = SharedGroup.stripe_count;
        const stripe = group.stripeAt(group.extension.load(.monotonic), index);
        shared_selection = .{
            .identity = handle.slot_group.identity,
            .stripe = stripe,
            .index = index,
        };
        const allocation = try handle.allocator().alloc(u8, SlotGroup.stride);
        defer handle.allocator().free(allocation);
        try std.testing.expectEqual(
            handle.slot_group.sharedBase() + index * SharedGroup.slots_per_stripe * SlotGroup
                .stride,
            @intFromPtr(allocation.ptr),
        );
        break :old .{ @intFromPtr(group), @intFromPtr(stripe) };
    };

    const shorter = try requiredBytes(2 * pages_per_span * page_size, 2);
    try heap.owner.init(heap.backing[0..shorter], 2, null);
    defer heap.owner.deinit();
    const handle = heap.owner.thread(0);
    const first = try Setup.prepare(handle);
    defer handle.allocator().free(first);
    const group = handle.slot_group.shared_group;
    const extension = group.extension.load(.monotonic);
    try std.testing.expectEqual(group_address, @intFromPtr(group));
    try std.testing.expect(cached_stripe != @intFromPtr(&extension.?.stripes[0]));
    try std.testing.expect(takePreferredShared(handle) == null);

    const allocation = try handle.allocator().alloc(u8, SlotGroup.stride);
    defer handle.allocator().free(allocation);
    try std.testing.expectEqual(handle.slot_group.identity, shared_selection.identity);
    try std.testing.expectEqual(
        group.stripeAt(extension, shared_selection.index),
        shared_selection.stripe.?,
    );
}

test "an expanded stripe issues and reclaims its full width" {
    if (!SlotGroup.enabled) return error.SkipZigTest;
    comptime std.debug.assert(@sizeOf(SharedGroup.Stripe) == 64);
    const fixture = try TestHeap.create(2 * pages_per_span, 2);
    defer fixture.destroy();
    const handle = fixture.owner.thread(0);
    const allocator = handle.allocator();
    var first = try allocator.alloc(u8, SlotGroup.stride);
    defer allocator.free(first);
    @memset(first, 0x2a);
    {
        const inventory = &handle.classes[@backingInt(slot_group_class)];
        span_storage.lock(handle);
        defer handle.mutex.unlock();
        handle.slot_group.shared_group.previous_64_caller = std.Thread.getCurrentId() ^ 1;
        try std.testing.expect(span_storage.prepareSharedGroup(
            handle,
            inventory.active.?,
            inventory,
        ));
        try std.testing.expect(span_storage.extendSharedGroup(handle));
    }
    const shared = handle.slot_group.shared_group;
    const extension = shared.extension.load(.monotonic) orelse return error.MissingExtension;
    const index = SharedGroup.extended_count - 1;
    const stripe = shared.stripeAt(extension, index);
    const base = handle.slot_group.sharedBase();
    const stripe_base = base + index * SharedGroup.slots_per_stripe * SlotGroup.stride;
    var slots: [SharedGroup.slots_per_stripe]?[]u8 = @splat(null);
    defer for (slots) |slot| if (slot) |bytes| allocator.free(bytes);
    for (&slots, 0..) |*slot, i| {
        const pointer = stripe.take(false) orelse return error.OutOfMemory;
        slot.* = pointer[0..SlotGroup.stride];
        try std.testing.expectEqual(stripe_base + i * SlotGroup.stride, @intFromPtr(pointer));
        @memset(slot.*.?, @intCast(i));
    }
    try std.testing.expect(stripe.take(true) == null);
    handle.flush();
    try std.testing.expectEqual(base, handle.slot_group.sharedBase());
    const foreign = fixture.owner.thread(1).allocator();
    for (&slots, 0..) |*slot, i| {
        const bytes = slot.*.?;
        try std.testing.expect(std.mem.allEqual(u8, bytes, @intCast(i)));
        try std.testing.expect(allocator.resize(bytes, 23));
        foreign.free(bytes[0..23]);
        slot.* = null;
    }
    handle.flush();
    try std.testing.expectEqual(0, handle.slot_group.sharedBase());
    try std.testing.expect(std.mem.allEqual(u8, first, 0x2a));
    allocator.free(first);
    first = first[0..0];
    try expectRecovered(fixture.owner);
}

// Force either an ordinary gap in the first span or a page-backed overflow run.
fn checkOverflowAssignment(comptime needs_pages: bool, comptime enough_pages: bool) !void {
    if (!SlotGroup.enabled) return error.SkipZigTest;
    const spill_pages = if (enough_pages) shared_overflow_pages else shared_overflow_pages - 1;
    const fixture = try TestHeap.create(pages_per_span + spill_pages, 2);
    defer fixture.destroy();
    const owner = fixture.owner;
    const handle = owner.thread(0);
    const foreign = owner.thread(1);
    const allocator = handle.allocator();
    const group = handle.slot_group.shared_group;
    const capacity = span_size / SlotGroup.stride;
    const prefix = if (needs_pages) capacity - SharedGroup.slots - 2 else 3;
    var live: [prefix + 6]?TestLive = @splat(null);
    defer for (live) |slot| if (slot) |entry| owner.free(entry.memory);
    const span, const expanded = setup: {
        span_storage.lock(handle);
        defer handle.mutex.unlock();
        const inventory = &handle.classes[@backingInt(slot_group_class)];
        const original = span_storage.reserveSpan(
            handle,
            slot_group_class,
        ) orelse return error.OutOfMemory;
        for (live[0..prefix], 0..) |*entry, index| {
            const bytes = (span_storage.take(
                handle,
                original,
            ) orelse return error.OutOfMemory)[0..64];
            entry.* = testLive64(bytes, @truncate(index));
        }
        group.previous_64_caller = std.Thread.getCurrentId() ^ 1;
        try std.testing.expect(span_storage.prepareSharedGroup(handle, original, inventory));
        const ordinary = (span_storage.take(
            handle,
            original,
        ) orelse return error.OutOfMemory)[0..64];
        live[prefix] = testLive64(ordinary, 0x45);
        const primary = (group.stripes[0].take(false) orelse return error.OutOfMemory)[0..64];
        live[prefix + 1] = testLive64(primary, 0x23);
        break :setup .{ original, span_storage.extendSharedGroup(handle) };
    };
    try std.testing.expectEqual(!needs_pages or enough_pages, expanded);
    const base = handle.slot_group.sharedBase();
    const extension = group.extension.load(.monotonic) orelse return error.MissingExtension;
    if (expanded) {
        try std.testing.expectEqual(needs_pages, extension.first_page != null);
        try std.testing.expectEqual(
            if (needs_pages) SlotGroup.leased_route else SlotGroup.span_extension_route,
            SlotGroup.routeTag(handle.slot_group.route.load(.monotonic)),
        );
        const spill_base = extension.overflow_base.load(.monotonic);
        for (live[prefix + 2 ..], 0..) |*entry, index| {
            const bytes = (extension.stripes[0].take(false) orelse return error.OutOfMemory)[0..64];
            entry.* = testLive64(bytes, @intCast(0x92 + index));
            try std.testing.expectEqual(spill_base + index * 64, @intFromPtr(bytes.ptr));
        }
    } else {
        try std.testing.expectEqual(null, extension.first_page);
        try std.testing.expectEqual(@as(usize, 0), extension.overflow_base.load(.monotonic));
        for (&extension.stripes) |*stripe|
            try std.testing.expectEqual(@as(usize, 0), stripe.cursor.load(.monotonic));
    }
    try checkLiveModel(owner, &live);
    handle.flush();
    try std.testing.expectEqual(base, handle.slot_group.sharedBase());
    try checkLiveModel(owner, &live);

    if (expanded) {
        const spill_base = extension.overflow_base.load(.monotonic);
        const spill_bytes = if (needs_pages) SharedGroup.overflow_extent else 0;
        try std.testing.expectEqual(span_size + spill_bytes, owner.snapshot().small_span_bytes);
        var short = live[prefix + 2].?.memory;
        try std.testing.expect(foreign.allocator().resize(short, 23));
        short = short[0..23];
        try std.testing.expect(std.mem.allEqual(u8, short, 0x92));
        foreign.allocator().free(short);
        owner.free(live[prefix + 3].?.memory);
        foreign.freeBatch(&.{ live[prefix + 4].?.memory, live[prefix + 5].?.memory });
        @memset(live[prefix + 2 ..], null);
        try checkLiveModel(owner, &live);

        {
            const last = &extension.stripes[extension.stripes.len - 1];
            const held = last.takeCursor() orelse return error.MissingStripeCursor;
            defer last.putCursor(held);
            handle.flush();
            try std.testing.expectEqual(base, handle.slot_group.sharedBase());
            try std.testing.expectEqual(spill_base, extension.overflow_base.load(.monotonic));
            try std.testing.expect(extension.stripes[0].cursor.load(.monotonic) != 0);
        }
        handle.flush();
        try checkLiveModel(owner, &live);
        if (needs_pages) {
            try std.testing.expectEqual(span_size, owner.snapshot().small_span_bytes);
            try std.testing.expectEqual(base, handle.slot_group.sharedBase());
            try std.testing.expectEqual(null, extension.first_page);
            try std.testing.expectEqual(
                @as(usize, 0),
                extension.stripes[0].cursor.load(.monotonic),
            );
            // The only free run is the old lease. Its direct provenance must replace every page.
            const direct = try foreign.allocator().alloc(u8, spill_bytes);
            live[prefix + 2] = .{
                .memory = direct,
                .alignment = .@"1",
                .pattern = 0x35,
                .capacity = spill_bytes,
                .small = false,
            };
            try std.testing.expectEqual(spill_base, @intFromPtr(direct.ptr));
            @memset(direct, 0x35);
            try checkLiveModel(owner, &live);
            owner.free(direct);
            live[prefix + 2] = null;
            {
                span_storage.lock(handle);
                defer handle.mutex.unlock();
                try std.testing.expect(span_storage.extendSharedGroup(handle));
            }
            {
                const reused = (extension.stripes[0].take(
                    false,
                ) orelse return error.OutOfMemory)[0..64];
                defer allocator.free(reused);
                try std.testing.expectEqual(spill_base, @intFromPtr(reused.ptr));
                @memset(reused, 0x56);
            }
            try checkLiveModel(owner, &live);
        } else {
            try std.testing.expectEqual(spill_base, extension.overflow_base.load(.monotonic));
        }
    }

    foreign.allocator().free(live[prefix + 1].?.memory);
    live[prefix + 1] = null;
    handle.flush();
    try std.testing.expectEqual(@as(usize, 0), handle.slot_group.sharedBase());
    try std.testing.expectEqual(prefix + 1, span.outstanding);
    try checkLiveModel(owner, &live);
    for (live[0 .. prefix + 1]) |*entry| {
        allocator.free(entry.*.?.memory);
        entry.* = null;
    }
    try expectRecovered(owner);
}

fn testLive64(bytes: []u8, pattern: u8) TestLive {
    @memset(bytes, pattern);
    return .{
        .memory = bytes,
        .alignment = .@"16",
        .pattern = pattern,
        .capacity = 64,
        .small = true,
    };
}

test "shared overflow uses the original span beyond an intervening ordinary slot" {
    try checkOverflowAssignment(false, true);
}

test "shared overflow leases exact pages and recovers them while the original range stays live" {
    try checkOverflowAssignment(true, true);
}

test "a refused overflow page lease leaves the original range live and recoverable" {
    try checkOverflowAssignment(true, false);
}

test "an older return overlaps publication of an overflow route" {
    if (!SlotGroup.enabled) return error.SkipZigTest;
    const fixture = try TestHeap.create(pages_per_span + shared_overflow_pages, 2);
    defer fixture.destroy();
    const owner = fixture.owner;
    const handle = owner.thread(0);
    const peer = owner.thread(1).allocator();
    const allocator = handle.allocator();
    const limit = span_size / SlotGroup.stride - SharedGroup.slots - 1;
    var ordinary: [limit][]u8 = undefined;
    var filled: usize = 0;
    defer for (ordinary[0..filled]) |item| allocator.free(item);
    {
        span_storage.lock(handle);
        defer handle.mutex.unlock();
        const group = handle.slot_group.shared_group;
        const inventory = &handle.classes[@backingInt(slot_group_class)];
        const span = span_storage.reserveSpan(
            handle,
            slot_group_class,
        ) orelse return error.OutOfMemory;
        for (&ordinary) |*slot| {
            slot.* = (span_storage.take(
                handle,
                span,
            ) orelse return error.OutOfMemory)[0..SlotGroup.stride];
            filled += 1;
        }
        group.previous_64_caller = std.Thread.getCurrentId() ^ 1;
        try std.testing.expect(span_storage.prepareSharedGroup(handle, span, inventory));
    }
    @memset(ordinary[0], 0x6d);
    const Expansion = struct {
        handle: *Thread,
        expanded: bool = false,

        fn run(self: *@This()) void {
            span_storage.lock(self.handle);
            defer self.handle.mutex.unlock();
            self.expanded = span_storage.extendSharedGroup(self.handle);
        }
    };
    var expansion: Expansion = .{ .handle = handle };
    var pause: TestPause = .{ .point = .after_expand_route };
    try pause.install();
    defer TestPause.clear();
    {
        const worker = try std.Thread.spawn(.{}, Expansion.run, .{&expansion});
        defer worker.join();
        defer pause.proceed.set(std.testing.io);
        try pause.waitUntilReached();
        const route = handle.slot_group.route.load(.acquire);
        try std.testing.expectEqual(SlotGroup.leased_route, SlotGroup.routeTag(route));
        const extension = handle.slot_group.shared_group.extension.load(.monotonic).?;
        try std.testing.expect(extension.first_page != null);
        try std.testing.expectEqual(@as(usize, 0), extension.stripes[0].cursor.load(.monotonic));
        try std.testing.expect(std.mem.allEqual(u8, ordinary[0], 0x6d));
        peer.free(ordinary[0]);
        ordinary[0] = ordinary[0][0..0];
    }
    try std.testing.expect(expansion.expanded);
    const extension = handle.slot_group.shared_group.extension.load(.monotonic).?;
    {
        var slot: []u8 = (extension.stripes[0].take(
            false,
        ) orelse return error.OutOfMemory)[0..SlotGroup.stride];
        defer peer.free(slot);
        try std.testing.expect(page_supply.locate(owner, slot) == .small_overflow);
        @memset(slot, 0xac);
        try std.testing.expect(allocator.resize(slot, 23));
        slot = slot[0..23];
    }
    for (ordinary[1..]) |item|
        allocator.free(item);
    filled = 0;
    try expectRecovered(owner);
}

test "an expanded 64-byte group accepts an unrelated non-64-byte free" {
    if (!SlotGroup.enabled) return error.SkipZigTest;
    const heap = try TestHeap.create(3 * pages_per_span, 2);
    defer heap.destroy();
    const handle = heap.owner.thread(0);
    const allocator = handle.allocator();
    const first = try allocator.alloc(u8, 80);
    const unaligned = try allocator.alloc(u8, 80);
    const active = try allocator.alloc(u8, 64);
    @memset(first, 0x27);
    @memset(unaligned, 0x95);
    @memset(active, 0x39);
    {
        span_storage.lock(handle);
        defer handle.mutex.unlock();
        const group = handle.slot_group.shared_group;
        const inventory = &handle.classes[@backingInt(slot_group_class)];
        group.previous_64_caller = std.Thread.getCurrentId() ^ 1;
        try std.testing.expect(span_storage.prepareSharedGroup(
            handle,
            inventory.active.?,
            inventory,
        ));
        try std.testing.expect(span_storage.extendSharedGroup(handle));
    }
    const address = @intFromPtr(unaligned.ptr);
    try std.testing.expect(address % 64 != 0);
    const storage = page_supply.locate(heap.owner, unaligned);
    try std.testing.expect(storage == .small and storage.small.bitmap_shift == 0);
    try std.testing.expect(allocator.resize(unaligned, 23));
    heap.owner.free(unaligned[0..23]);
    try std.testing.expect(std.mem.allEqual(u8, first, 0x27));
    try std.testing.expect(std.mem.allEqual(u8, active, 0x39));
    heap.owner.free(first);
    heap.owner.free(active);
    try expectRecovered(heap.owner);
}

test "an expanded caller skips two occupied heads before borrowing" {
    if (!SlotGroup.enabled) return error.SkipZigTest;
    const heap = try TestHeap.create(2 * pages_per_span, 2);
    defer heap.destroy();
    const handle = heap.owner.thread(0);
    const allocator = handle.allocator();
    const first = try allocator.alloc(u8, 64);
    @memset(first, 0x3b);
    const shared = handle.slot_group.shared_group;
    {
        span_storage.lock(handle);
        defer handle.mutex.unlock();
        const inventory = &handle.classes[@backingInt(slot_group_class)];
        shared.previous_64_caller = std.Thread.getCurrentId() ^ 1;
        try std.testing.expect(span_storage.prepareSharedGroup(
            handle,
            inventory.active.?,
            inventory,
        ));
        try std.testing.expect(span_storage.extendSharedGroup(handle));
    }
    const extension = shared.extension.load(.monotonic).?;
    const primary = &shared.stripes[0];
    const spill = shared.stripeAt(extension, 1);
    const primary_start = primary.cursor.load(.monotonic);
    const spill_start = spill.cursor.load(.monotonic);
    var held: [4][]u8 = undefined;
    for (&held, 0..) |*slot, index| {
        const stripe = if (index < 2) primary else spill;
        slot.* = (stripe.take(false) orelse return error.OutOfMemory)[0..64];
        @memset(slot.*, @intCast(0x70 + index));
    }
    primary.putCursor(primary_start);
    spill.putCursor(spill_start);
    const saved = shared_selection;
    defer shared_selection = saved;
    shared_selection = .{
        .identity = handle.slot_group.identity,
        .registration = shared.registration.load(.acquire),
        .stripe = primary,
        .spill = spill,
        .index = 0,
    };
    const slot = try allocator.alloc(u8, 64);
    try std.testing.expectEqual(primary_start + 2 * 64, @intFromPtr(slot.ptr));
    const peer = heap.owner.thread(1).allocator();
    peer.free(slot);
    for (held, 0..) |item, index| {
        try std.testing.expect(std.mem.allEqual(u8, item, @intCast(0x70 + index)));
        peer.free(item);
    }
    try std.testing.expect(std.mem.allEqual(u8, first, 0x3b));
    allocator.free(first);
    try expectRecovered(heap.owner);
}
