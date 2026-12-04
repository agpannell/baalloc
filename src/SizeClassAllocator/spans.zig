//! Stable size-class descriptors and per-handle class inventory.

const std = @import("std");
const Demand = @import("../Demand.zig");
const PagePool = @import("../PagePool.zig");
const SizeClassAllocator = @import("../SizeClassAllocator.zig");
const classes = @import("classes.zig");
const fixtures = @import("fixtures.zig");
const page_supply = @import("arena.zig");
const slot_groups = @import("slot_groups.zig");
const span_returns = @import("span_returns.zig");

const SharedGroup = slot_groups.SharedGroup;
const SlotGroup = slot_groups.SlotGroup;
const SpanRelease = page_supply.SpanRelease;
const TestHeap = fixtures.TestHeap;
const TestPause = fixtures.TestPause;
const buffer_alignment = SizeClassAllocator.buffer_alignment;
const classFor = classes.classFor;
const class_count = classes.class_count;
const expectRecovered = fixtures.expectRecovered;
const expected_strides = classes.expected_strides;
const plan = SizeClassAllocator.plan;
const requiredBytes = SizeClassAllocator.requiredBytes;
const shared_overflow_pages = slot_groups.shared_overflow_pages;
const slot_group_class = slot_groups.slot_group_class;
const small_limit = SizeClassAllocator.small_limit;
const Class = classes.Class;
const Thread = SizeClassAllocator.Thread;
const Node = span_returns.Node;
const page_size = SizeClassAllocator.page_size;
const span_size = SizeClassAllocator.span_size;

pub const pages_per_span = span_size / page_size;
pub const SpanReturns = span_returns.Lanes(Thread, span_size, page_size);

// Backing for a few active small classes, when there is room for full spans. A short start fits at
// least two slots and preserves the full span's capacity if growth needs two extents.
pub const full_start_classes = 4;

/// Descriptors are initialized once at their final addresses and live until heap deinit. Keep
/// `returns` alive across all reuse: a producer may still be returning from a completed
/// publication. Capture owner/charge before publication and access no assignment fields after that
/// handoff.
pub const Span = struct {
    returns: SpanReturns = .{},
    state: State = .available,
    // Immutable from reservation through retirement; ignored while available.
    owner_handle: *Thread = undefined,
    class: Class = undefined,
    base: [*]align(page_size) u8 = undefined,
    // Live slots and pending returns each hold a pin. Reissue transfers the pin to the new client.
    // Recovery releases it when it integrates a return. A ready range pins all its slots, including
    // those available to claim, until the range is drained into the ordinary inventory.
    outstanding: usize = 0,
    head: ?*Node = null,
    // The owning handle guards the detached batch. An empty mask and a null list share zero
    // storage. The assignment's bitmap shift selects the representation.
    detached: extern union { list: ?*Node, bits: usize } = .{ .bits = 0 },
    detached_word: u8 = 0,
    // The eight 8 KiB slots use descriptor bits in place of payload links for local reuse.
    local_slots: u8 = 0,
    // Immutable while assigned. Zero selects the intrusive list.
    bitmap_shift: u8 = 0,
    // The owner can extend this range under both guards while existing slots remain pinned.
    page_count: std.atomic.Value(u8) = .init(0),
    // A retained span initializes its ordered reuse only once, under the handle guard.
    prepared_order: bool = false,
    // Claim these previously issued slots after consuming any newer returns.
    ordered_remaining: u8 = 0,

    next_slot: usize = 0,
    // Provider's descriptor free list while available; owner/class span list while assigned.
    next: ?*Span = null,

    pub const ordered_stride = 1024;
    pub const ordered_shift = std.math.log2_int(usize, ordered_stride);
    pub const ordered_prefix = 32;

    pub fn orderedSlot(ordinal: usize) usize {
        // Gray order changes just one address bit between consecutive slots in the prefix.
        return if (ordinal < ordered_prefix) ordinal ^ (ordinal >> 1) else ordinal;
    }

    pub const local_bitmap_stride = span_size / @bitSizeOf(u8);
    pub const local_bitmap_shift = @ctz(@as(usize, local_bitmap_stride));

    pub inline fn byteSize(self: *const Span) usize {
        return @as(usize, self.page_count.load(.monotonic)) * page_size;
    }

    pub inline fn canHoldReturnHint(self: *const Span) bool {
        return self.page_count.load(.monotonic) == pages_per_span;
    }

    pub fn bitmapWords(self: *const Span) usize {
        const capacity = self.byteSize() >> @intCast(self.bitmap_shift);
        return (capacity + span_returns.word_bits - 1) / span_returns.word_bits;
    }

    pub const State = enum {
        /// On the provider's descriptor free list, with no run or handle inventory claiming it. A
        /// non-owning hint into the stable return lanes can survive descriptor reuse.
        available,
        /// Belongs to one handle and class. An empty span can be linked or detached for reuse.
        assigned,
        /// Zero outstanding and all local references removed under the handle guard. The provider
        /// releases pages, map entries and descriptor together before returning to available.
        retiring,
    };
    // Assignment installs the descriptor and its run under the handle and provider guards.
    // Retirement detaches the empty span under its handle guard. It owns its run until the provider
    // recycles the descriptor. The span keeps its handle and class while assigned.
};

/// The owning handle guards the linked inventory. A sole empty span can leave the list and become
/// claimable by either the owner or a wide reservation.
pub const ClassInventory = struct {
    first: ?*Span = null,
    active: ?*Span = null,
    // A linked warm span has a plain pointer. The low bit marks a detached span.
    warm: std.atomic.Value(usize) = .init(0),

    pub const detached_bit: usize = 1;
    comptime {
        std.debug.assert(@alignOf(Span) > detached_bit);
    }

    pub inline fn isLinkedWarm(self: *const ClassInventory, span: *const Span) bool {
        return self.warm.load(.monotonic) == @intFromPtr(span);
    }

    pub fn linkedWarm(self: *const ClassInventory) ?*Span {
        const address = self.warm.load(.monotonic);
        return if (address == 0 or address & detached_bit != 0) null else @ptrFromInt(address);
    }

    pub fn detachedWarm(self: *const ClassInventory) ?*Span {
        const address = self.warm.load(.acquire);
        return if (address & detached_bit == 0) null else @ptrFromInt(address & ~detached_bit);
    }

    pub fn claimDetached(self: *ClassInventory, span: *Span) bool {
        return self.warm.cmpxchgStrong(
            @intFromPtr(span) | detached_bit,
            0,
            .acquire,
            .monotonic,
        ) == null;
    }

    pub fn warmSpan(self: *const ClassInventory) ?*Span {
        const address = self.warm.load(.monotonic) & ~detached_bit;
        return if (address == 0) null else @ptrFromInt(address);
    }
};

pub const ReturnHint = struct {
    // Writers hold the handle guard. Only the base can be read before taking that guard.
    span: ?*Span = null,
    base: std.atomic.Value(usize) = .init(0),

    pub inline fn remember(self: *ReturnHint, span: *Span) void {
        if (self.span == span) return;
        // Full spans use the fixed-range hint. Short spans use the page map until they grow.
        if (!span.canHoldReturnHint()) return;
        self.span = span;
        self.base.store(@intFromPtr(span.base), .monotonic);
    }

    pub inline fn forget(self: *ReturnHint, span: *Span) void {
        if (self.span != span) return;
        self.span = null;
        self.base.store(0, .monotonic);
    }
};

pub inline fn returnHintFor(self: *Thread, address: usize) *ReturnHint {
    return &self.recent_returns[(address / span_size) % self.recent_returns.len];
}

pub inline fn lock(self: *Thread) void {
    page_supply.lockInventory(&self.mutex);
}

// The handle guard holds this assignment stable. A prefix with one pending return lane can become
// the handle's group after every issued slot has returned.
pub fn takeForeignGroup(self: *Thread, span: *Span, inventory: *ClassInventory) ?[*]u8 {
    if (span.next_slot > SlotGroup.slots or self.slot_group.route.load(
        .monotonic,
    ) != 0) return null;
    const retained = self.extra_empty_counts[
        @backingInt(
            slot_group_class,
        )
    ] + @as(u8, @intFromBool(inventory.warm.load(.monotonic) != 0));
    if (retained >= cached_span_limit) return null;
    var pending_lanes: usize = 0;
    for (&span.returns.queues) |*lane| {
        if (lane.list.head.load(.monotonic) != null) pending_lanes += 1;
    }
    if (pending_lanes != 1) return null;
    collect(self, span);
    if (span.outstanding != 0 or !installGroup(self, span)) return null;
    self.recent_return.remember(span);
    return slot_groups.takeGroupSlot(self, true, true);
}

// Called only on a guarded scalar miss. Foreign publishers and recovery callers do not identify a
// scalar caller. Keep a ready group only after observing two allocating threads.
pub fn prepareSharedGroup(self: *Thread, span: *Span, inventory: *ClassInventory) bool {
    if (!SlotGroup.enabled) return false;
    const group = self.slot_group.shared_group;
    const route = self.slot_group.route.load(.monotonic);
    if (self.owner.demand != null or span.outstanding == 0 or SlotGroup.routeTag(
        route,
    ) != 0 or span.next_slot + SharedGroup.slots > span_size / SlotGroup.stride) return false;
    const caller = std.Thread.getCurrentId();
    const previous = group.previous_64_caller;
    group.previous_64_caller = caller;
    if (previous == null or previous.? == caller) return false;
    const base = @intFromPtr(span.base);
    const index = @backingInt(slot_group_class);
    const ordinary = self.extra_empty_counts[index] + @as(
        u8,
        @intFromBool(inventory.warm.load(.monotonic) != 0),
    );
    if (ordinary == cached_span_limit) return false;
    if (route != 0) {
        if (route -% base >= span_size) return false;
        _ = drainGroup(self);
    }
    const first = span.next_slot;
    span.next_slot += SharedGroup.slots;
    span.outstanding += SharedGroup.slots;
    const group_base = base + first * SlotGroup.stride;
    // Keep the older range pinned and give new calls the shared stripes.
    self.slot_group.route.store(group_base - SlotGroup.shared_route, .release);
    self.local_slot_cursor.store(SlotGroup.shared_cursor, .monotonic);
    for (&group.stripes, 0..) |*stripe, index_in_group| {
        stripe.publish(
            group_base + index_in_group * SharedGroup.slots_per_stripe * SlotGroup.stride,
        );
    }
    // Publish the selection after the return route and stripe bases are initialized.
    group.registration.store(SharedGroup.issueRegistration(), .release);
    return true;
}

// The original stripes stay assigned. The overflow uses their span's unissued tail when it fits, or
// owns an exact run of provider pages.
pub fn extendSharedGroup(self: *Thread) bool {
    const group = self.slot_group.shared_group;
    const route = self.slot_group.route.load(.monotonic);
    if (SlotGroup.routeTag(route) != SlotGroup.shared_route) return false;
    group.claimExtension(self.owner.shared_extensions);
    const extension = group.extension.load(.monotonic) orelse return false;
    const base = SlotGroup.addressOf(route);
    const span = spanForSharedAddress(self, base);
    const overflow = if (span.next_slot + SharedGroup.overflow_slots <= span_size / SlotGroup
        .stride)
    tail: {
        const address = @intFromPtr(span.base) + span.next_slot * SlotGroup.stride;
        span.next_slot += SharedGroup.overflow_slots;
        span.outstanding += SharedGroup.overflow_slots;
        break :tail address;
    } else reserveOverflowPages(self, extension) orelse return false;
    const tag: usize = if (extension.first_page != null) SlotGroup.leased_route else SlotGroup
        .span_extension_route;
    // Acquiring a stripe's cursor also acquires its return route and page provenance.
    extension.overflow_base.store(overflow, .monotonic);
    self.slot_group.route.store(base - tag, .release);
    TestPause.afterExpandRoute();
    for (&extension.stripes, 0..) |*stripe, index| {
        stripe.caller.store(0, .monotonic);
        stripe.publish(overflow + index * SharedGroup.slots_per_stripe * SlotGroup.stride);
    }
    const registration = group.registration.load(.monotonic);
    group.registration.store(registration | SharedGroup.expanded_bit, .release);
    return true;
}

noinline fn reserveOverflowPages(self: *Thread, extension: *SharedGroup.Extension) ?usize {
    const owner = self.owner;
    page_supply.lockProvider(owner);
    defer owner.pool.mutex.unlock();
    const first = page_supply.acquirePages(
        owner,
        shared_overflow_pages,
        .fromByteUnits(page_size),
        .{ .small_overflow = @ptrCast(slot_groups.overflowPage(extension, 0)) },
        .ordinary,
    ) orelse return null;
    // No stripe cursor is open yet. The provider lock covers the map setup.
    for (
        owner.pool.pages[first..][0..shared_overflow_pages],
        0..,
    ) |*entry, index| entry.small_overflow = @ptrCast(slot_groups.overflowPage(extension, index));
    extension.first_page = first;
    return @intFromPtr(owner.data.ptr) + first * page_size;
}

fn releaseOverflowPages(self: *Thread, extension: *SharedGroup.Extension, first: usize) void {
    const owner = self.owner;
    extension.first_page = null;
    page_supply.lockProvider(owner);
    defer owner.pool.mutex.unlock();
    owner.pool.release(first, shared_overflow_pages);
}

fn spanForSharedAddress(self: *Thread, address: usize) *Span {
    const pointer: [*]u8 = @ptrFromInt(address);
    return page_supply.locate(self.owner, pointer[0..SlotGroup.stride]).small;
}

fn releaseSharedPins(span: *Span, base: usize, count: usize) void {
    for (0..count) |slot| {
        const node: *Node = @ptrFromInt(base + slot * SlotGroup.stride);
        node.next = span.head;
        span.head = node;
    }
    span.outstanding -= count;
}

fn drainSharedGroup(self: *Thread) ?*Span {
    const group = self.slot_group.shared_group;
    const encoded = self.slot_group.route.load(.monotonic);
    const tag = SlotGroup.routeTag(encoded);
    if (tag == 0) return null;
    const base = SlotGroup.addressOf(encoded);
    const extension = if (tag != SlotGroup.shared_route) group.extension.load(.monotonic) else null;
    if (!group.takeForDrain(extension, SharedGroup.count(extension))) return null;
    group.registration.store(0, .monotonic);
    const parked = self.slot_group.localBase();
    self.slot_group.route.store(parked, .release);
    self.local_slot_cursor.store(if (parked == 0) SlotGroup.unavailable_cursor else 0, .monotonic);
    const span = spanForSharedAddress(self, base);
    releaseSharedPins(span, base, SharedGroup.slots);
    if (extension) |extra| {
        const start = extra.overflow_base.load(.monotonic);
        extra.overflow_base.store(0, .monotonic);
        if (extra.first_page) |first| {
            releaseOverflowPages(self, extra, first);
        } else {
            releaseSharedPins(span, start, SharedGroup.overflow_slots);
        }
    }
    return span;
}

// Closing a separate lease can return its pages while an original slot still has a client.
fn drainOverflowPages(self: *Thread) void {
    const route = self.slot_group.route.load(.monotonic);
    if (SlotGroup.routeTag(route) != SlotGroup.leased_route) return;
    const group = self.slot_group.shared_group;
    const extension = group.extension.load(.monotonic).?;
    const first = extension.first_page.?;
    if (!group.takeStripeRange(
        extension,
        SharedGroup.stripe_count,
        SharedGroup.extended_count,
    )) return;
    self.slot_group.route.store(SlotGroup.addressOf(route) - SlotGroup.shared_route, .release);
    group.registration.store(SharedGroup.issueRegistration(), .release);
    extension.overflow_base.store(0, .monotonic);
    releaseOverflowPages(self, extension, first);
}

fn installGroup(self: *Thread, span: *Span) bool {
    if (self.owner.demand != null or span.next_slot > SlotGroup.slots) return false;
    const group = &self.slot_group;
    std.debug.assert(group.route.load(.monotonic) == 0);
    for (
        &group.available,
    ) |*state| if (std.debug.runtime_safety) std.debug.assert(!state.load(.monotonic));
    span.next_slot = SlotGroup.slots;
    span.head = null;
    span.outstanding = SlotGroup.slots;
    slot_groups.publishGroup(self, @intFromPtr(span.base));
    return true;
}

fn drainGroup(self: *Thread) ?*Span {
    const group = &self.slot_group;
    const base = group.localBase();
    if (base == 0) return null;
    for (&group.available) |*state| if (!state.load(.monotonic)) return null;
    for (&group.available, 0..) |*state, slot| {
        if (state.swap(false, .acquire)) continue;
        // A racing allocation took this one. Return the slots already acquired.
        for (group.available[0..slot]) |*claimed|
            claimed.store(true, .release);
        return null;
    }
    if (group.route.load(.monotonic) == base) {
        self.local_slot_cursor.store(SlotGroup.unavailable_cursor, .monotonic);
        group.route.store(0, .monotonic);
    }
    group.local_base.store(0, .monotonic);
    const pointer: [*]u8 = @ptrFromInt(base);
    const span = page_supply.locate(self.owner, pointer[0..SlotGroup.stride]).small;
    for (0..SlotGroup.slots) |slot| {
        const node: *Node = @ptrCast(@alignCast(pointer + slot * SlotGroup.stride));
        node.next = span.head;
        span.head = node;
    }
    span.outstanding -= SlotGroup.slots;
    return span;
}

// The handle guard keeps assigned spans and their cache accounting stable.
pub inline fn takeActive(self: *Thread, inventory: *ClassInventory) ?[*]u8 {
    const span = inventory.active orelse return takeDetachedWarm(self, inventory);
    const bytes = take(self, span) orelse return null;
    if (inventory.isLinkedWarm(span)) inventory.warm.store(0, .monotonic);
    return bytes;
}

noinline fn takeDetachedWarm(self: *Thread, inventory: *ClassInventory) ?[*]u8 {
    const span = inventory.detachedWarm() orelse return null;
    if (!inventory.claimDetached(span)) return null;
    std.debug.assert(inventory.first == null and span.next == null and span.outstanding == 0);
    inventory.first = span;
    inventory.active = span;
    return take(self, span).?;
}

pub inline fn takeLocal(self: *Thread, class: Class) ?[*]u8 {
    if (SlotGroup.enabled and class == slot_group_class) {
        if (slot_groups.takeGroupSlot(self, true, true)) |bytes| return bytes;
        if (slot_groups.takeSharedGroup(self, true)) |bytes| return bytes;
    }
    const inventory = &self.classes[@backingInt(class)];
    return takeActive(self, inventory) orelse searchClass(self, inventory, class);
}

pub noinline fn searchClass(self: *Thread, inventory: *ClassInventory, class: Class) ?[*]u8 {
    var cursor = inventory.first;
    while (cursor) |span| : (cursor = span.next) {
        const was_extra = span.outstanding == 0 and !inventory.isLinkedWarm(span);
        const bytes = take(self, span) orelse takePublished(span) orelse continue;
        if (was_extra) {
            const count = &self.extra_empty_counts[@backingInt(class)];
            std.debug.assert(count.* != 0);
            count.* -= 1;
        }
        if (inventory.isLinkedWarm(span)) inventory.warm.store(0, .monotonic);
        inventory.active = span;
        return bytes;
    }
    return null;
}

// No requester/provider guard is held. A borrowed slot stays in this peer's span; its outstanding
// pin is incremented before releasing that owner's guard.
pub fn borrow(self: *Thread, class: Class) ?[*]u8 {
    var index = self.index;
    for (1..self.owner.threads.len) |_| {
        index = if (index + 1 == self.owner.threads.len) 0 else index + 1;
        const peer = &self.owner.threads[index];
        if (!peer.mutex.tryLock()) continue;
        const bytes = takeLocal(peer, class);
        peer.mutex.unlock();
        if (bytes) |result| return result;
    }
    return null;
}

// A detached node already pins this span. Reissuing it transfers the pin to the new client.
fn takePublished(span: *Span) ?[*]u8 {
    std.debug.assert(span.head == null and span.local_slots == 0 and span.detached.bits == 0);
    var cursor: usize = 0;
    if (span.bitmap_shift != 0) {
        const batch = span.returns.detachBitmap(&cursor, span.bitmapWords()) orelse return null;
        span.detached_word = @intCast(batch.index);
        span.detached.bits = batch.bits;
        return @ptrCast(takeBitmapSlot(span));
    }
    const node = span.returns.detachNext(&cursor) orelse return null;
    span.detached.list = node.next;
    return @ptrCast(node);
}

inline fn takeBitmapSlot(span: *Span) *Node {
    const bits = span.detached.bits;
    const slot = @as(usize, span.detached_word) * span_returns.word_bits + @ctz(bits);
    span.detached.bits = bits & (bits - 1);
    return @ptrCast(@alignCast(span.base + (slot << @intCast(span.bitmap_shift))));
}

fn collect(self: *Thread, span: *Span) void {
    std.debug.assert(span.state == .assigned and span.owner_handle == self);
    if (span.bitmap_shift != 0) return collectBitmap(span);
    var head = span.head;
    var count: usize = 0;
    var remaining = span.detached.list;
    var next_queue: usize = 0;
    while (true) {
        while (remaining) |node| {
            remaining = node.next;
            node.next = head;
            head = node;
            count += 1;
        }
        remaining = span.returns.detachNext(&next_queue) orelse break;
    }
    if (count == 0) return;
    span.detached.list = null;
    span.head = head;
    std.debug.assert(count <= span.outstanding);
    span.outstanding -= count;
}

fn collectBitmap(span: *Span) void {
    var count: usize = 0;
    var cursor: usize = 0;
    const valid_words = span.bitmapWords();
    while (true) {
        if (span.bitmap_shift == Span.local_bitmap_shift) {
            const slots: u8 = @intCast(span.detached.bits);
            std.debug.assert(span.local_slots & slots == 0);
            span.local_slots |= slots;
            span.detached.bits = 0;
            count += @popCount(slots);
        } else {
            while (span.detached.bits != 0) {
                const node = takeBitmapSlot(span);
                node.next = span.head;
                span.head = node;
                count += 1;
            }
        }
        const batch = span.returns.detachBitmap(&cursor, valid_words) orelse break;
        span.detached_word = @intCast(batch.index);
        span.detached.bits = batch.bits;
    }
    std.debug.assert(count <= span.outstanding);
    span.outstanding -= count;
}

// The caller updates the inventory when using a retained span or selecting a new active span.
pub inline fn take(self: *Thread, span: *Span) ?[*]u8 {
    std.debug.assert(span.state == .assigned and span.owner_handle == self);
    const bytes: [*]u8 = if (span.head) |node| block: {
        @branchHint(.likely);
        span.head = node.next;
        break :block @ptrCast(node);
    } else if (span.detached.bits != 0) {
        if (span.bitmap_shift != 0) return @ptrCast(takeBitmapSlot(span));
        const node = span.detached.list.?;
        span.detached.list = node.next;
        return @ptrCast(node);
    } else if (span.local_slots != 0) block: {
        const slot = @ctz(span.local_slots);
        span.local_slots &= span.local_slots - 1;
        break :block span.base + @as(usize, slot) * Span.local_bitmap_stride;
    } else if (span.ordered_remaining != 0) block: {
        const ordinal = span.next_slot - span.ordered_remaining;
        span.ordered_remaining -= 1;
        break :block span.base + Span.orderedSlot(ordinal) * Span.ordered_stride;
    } else block: {
        const stride = span.class.stride();
        if (span.next_slot == span.byteSize() / stride) return null;
        const next = span.base + span.next_slot * stride;
        span.next_slot += 1;
        break :block next;
    };
    span.outstanding += 1;
    return bytes;
}

// Enter with this handle's guard. The run and descriptor move together under the provider.
pub fn reserve(self: *Thread, class: Class) ?[*]u8 {
    return take(self, reserveSpan(self, class) orelse return null).?;
}

pub fn reserveSpan(self: *Thread, class: Class) ?*Span {
    const owner = self.owner;
    const inventory = &self.classes[@backingInt(class)];
    const is_new_class = inventory.first == null;
    const stride = class.stride();
    page_supply.lockProvider(owner);
    defer owner.pool.mutex.unlock();
    const starter = starter_pages[@backingInt(class)];
    const spare_descriptors = owner.spans.len - owner.data.len / span_size;
    // A short start can need one more descriptor to supply a full span's slots. Use the planner's
    // spare descriptors when the handle's working set warrants smaller starts or long free-list
    // searches show that small holes are easier to fill.
    const compact = is_new_class and starter != 0 and owner.compact_classes < spare_descriptors and
        (self.assigned_classes.load(
            .monotonic,
        ) >= full_start_classes or hasCompactStartBacking(owner) or owner.pool.freeIndexActive());
    var page_count: usize = if (compact) starter else pages_per_span;
    return block: {
        if (inventory.first) |prior| {
            const prior_pages = prior.page_count.load(.monotonic);
            if (prior.next == null and prior_pages < pages_per_span) {
                // Aim for a full span's worth of backing even if a neighbor blocks growth.
                page_count = pages_per_span - prior_pages;
                if (extendSpan(self, prior, page_count)) {
                    owner.compact_classes -= 1;
                    inventory.active = prior;
                    return prior;
                }
            }
        }
        const span = owner.available_spans orelse return null;
        // The page search can recycle spans into this list. Detach our descriptor before that
        // search, and restore it on refusal without disturbing any newly returned descriptors.
        owner.available_spans = span.next;
        const short = page_count < pages_per_span;
        const alignment = if (short) shortSpanAlignment(stride) else buffer_alignment;
        const alignment_units: std.mem.Alignment = .fromByteUnits(alignment);
        const allocation: PagePool.Allocation = .{ .small = @ptrCast(span) };
        // Keep an aligned start available without scattering padding between short extents.
        const first = acquireSmallWindow(
            self,
            page_count,
            alignment_units,
            allocation,
        ) orelse (if (short and alignment > page_size) page_supply.acquirePages(
            owner,
            page_count,
            alignment_units,
            allocation,
            .avoid_alignment_gap,
        ) else page_supply.acquirePages(
            owner,
            page_count,
            alignment_units,
            allocation,
            .ordinary,
        )) orelse {
            span.next = owner.available_spans;
            owner.available_spans = span;
            return null;
        };
        std.debug.assert(span.state == .available and span.outstanding == 0);
        std.debug.assert(span.detached.bits == 0 and span.returns.empty());
        span.owner_handle = self;
        span.class = class;
        span.page_count.store(@intCast(page_count), .monotonic);
        if (is_new_class) _ = self.assigned_classes.fetchAdd(1, .monotonic);
        owner.compact_classes += @intFromBool(compact);
        span.bitmap_shift = if (stride >= span_returns.min_bitmap_stride and std.math.isPowerOfTwo(
            stride,
        )) @ctz(stride) else 0;
        span.base = @alignCast(owner.data.ptr + first * page_size);
        span.returns.assign(.{
            .owner = self,
            .base = span.base,
            .bitmap_shift = span.bitmap_shift,
        });
        span.head = null;
        span.next_slot = 0;
        span.prepared_order = false;
        span.ordered_remaining = 0;
        span.next = inventory.first;
        inventory.first = span;
        inventory.active = span;
        span.state = .assigned;
        break :block span;
    };
}

// Both guards are held. Extending preserves the base, class and stable return lanes.
fn extendSpan(self: *Thread, span: *Span, extra_pages: usize) bool {
    const pages = span.page_count.load(.monotonic);
    const start = @intFromPtr(span.base);
    const base = @intFromPtr(self.owner.data.ptr);
    const after = (start - base) / page_size + pages;
    if (!self.owner.pool.extendSmall(base, after, extra_pages, @ptrCast(span))) return false;
    span.page_count.store(pages_per_span, .monotonic);
    return true;
}

fn acquireSmallWindow(
    self: *Thread,
    count: usize,
    alignment: std.mem.Alignment,
    allocation: PagePool.Allocation,
) ?usize {
    const owner = self.owner;
    const window = owner.pool.preferredWindow(self.index) orelse return null;
    return owner.pool.acquireInWindow(
        @intFromPtr(owner.data.ptr),
        count,
        alignment,
        window,
        allocation,
    );
}

pub const EmptySpans = struct {
    spans: [PagePool.SmallSpanBatch.capacity]*Span = undefined,
    len: usize = 0,
    compact_classes: usize = 0,

    pub fn items(self: *const EmptySpans) []const *Span {
        return self.spans[0..self.len];
    }

    fn append(
        self: *EmptySpans,
        owner: *SizeClassAllocator,
        span: *Span,
        compact: bool,
        comptime source: SpanRelease,
    ) void {
        self.compact_classes += @intFromBool(compact);
        self.spans[self.len] = span;
        self.len += 1;
        if (self.len != self.spans.len) return;
        page_supply.releaseRetiredSpans(owner, self.items(), self.compact_classes, source);
        self.* = .{};
    }
};

// Enter with the small-span guard held.
pub fn releaseEmptySpans(self: *Thread, comptime source: SpanRelease) void {
    var retired: EmptySpans = .{};
    detachEmptySpans(self, source, &retired);
    if (retired.len != 0) page_supply.releaseRetiredSpans(
        self.owner,
        retired.items(),
        retired.compact_classes,
        source,
    );
}

// Enter with the small-span guard held. Return each full batch to the provider under this guard and
// leave the last partial batch with the caller.
pub fn detachEmptySpans(self: *Thread, comptime source: SpanRelease, retired: *EmptySpans) void {
    const drained: ?*Span = if (SlotGroup.enabled) drainGroup(self) else null;
    const shared: ?*Span = if (SlotGroup.enabled) drainSharedGroup(self) else null;
    if (SlotGroup.enabled and shared == null) drainOverflowPages(self);
    for (&self.classes, &self.extra_empty_counts) |*inventory, *extra_count| {
        if (inventory.detachedWarm()) |span| {
            if (inventory.claimDetached(span)) {
                retired.append(self.owner, span, retireDetached(self, span), source);
            }
        }
        var link = &inventory.first;
        while (link.*) |span| {
            const was_cached = span.outstanding == 0 and span != drained and span != shared;
            if (span.outstanding != 0) collect(self, span);
            if (span.outstanding != 0) {
                link = &span.next;
                continue;
            }
            if (was_cached and !inventory.isLinkedWarm(span)) {
                std.debug.assert(extra_count.* != 0);
                extra_count.* -= 1;
            }
            retired.append(self.owner, span, unlinkRetiringSpan(self, inventory, link), source);
        }
    }
}

// A slot keeps its span assignment pinned until its owner integrates the return. Tracking can
// update a freeing handle's bitmap hint, so it requires a concrete caller.
pub inline fn releaseSlot(
    span: *Span,
    bytes: [*]const u8,
    caller: ?*Thread,
    comptime observed: bool,
    comptime track_returns: bool,
) void {
    const node: *Node = @ptrFromInt(@intFromPtr(bytes));
    const index = if (caller) |handle| handle.index else 0;
    const queue = span.returns.queueFor(index);
    const owner_handle = queue.route.owner;
    if (SlotGroup.enabled and queue.route.bitmap_shift == 0 and slot_groups.returnGroupSlot(
        owner_handle,
        @intFromPtr(node),
    )) return;
    if (caller != owner_handle) {
        if (queue.route.bitmap_shift != 0) {
            const slot = queue.route.slotOf(@intFromPtr(node));
            if (track_returns) {
                const handle = caller.?;
                const shift = queue.route.bitmap_shift;
                const group = shift - BitmapReturnClasses.shift;
                const word = &queue.pending[slot / span_returns.word_bits];
                const hint = &handle.published_words[group];
                if (hint.load(.monotonic) != word) {
                    hint.store(word, .monotonic);
                    if (!handle.has_published_words.load(
                        .monotonic,
                    )) handle.has_published_words.store(true, .monotonic);
                }
            }
            queue.publishSlot(slot);
        } else {
            queue.publishNode(node);
        }
        return;
    }
    const handle = caller.?;
    lock(handle);
    if (!observed) {
        handle.recent_return.remember(span);
        returnHintFor(handle, @intFromPtr(node)).remember(span);
    }
    releaseLocal(handle, span, node, .unlock);
}

const ReturnGuard = enum { keep_locked, unlock };

// Enter with the handle guard held. Scalar callers transfer it using .unlock.
pub inline fn releaseLocal(
    self: *Thread,
    span: *Span,
    node: *Node,
    comptime guard: ReturnGuard,
) void {
    const head = span.head;
    if (head == null and span.bitmap_shift == Span.local_bitmap_shift) return releaseLocalSlot(
        self,
        span,
        node,
        guard,
    );
    node.next = head;
    span.head = node;
    std.debug.assert(span.outstanding != 0);
    span.outstanding -= 1;
    if (span.outstanding == 0) return retainEmpty(self, span, guard);
    // The first returned slot makes this span a reuse candidate.
    if (head == null) self.classes[@backingInt(span.class)].active = span;
    if (guard == .unlock) self.mutex.unlock();
}

// The handle guard is held. A local burst can leave one older slot live. Use the unissued suffix so
// the older slot and the span's free list can stay in place.
pub fn prepareGroupTail(self: *Thread, span: *Span, inventory: *ClassInventory) ?[*]u8 {
    const first = span.next_slot;
    if (span.outstanding != 1 or first < SlotGroup.slots / 2 or first > 2 * SlotGroup.slots or self
        .owner.demand != null or self.has_published_words.load(
        .monotonic,
    ) or self.slot_group.route.load(.monotonic) != 0) {
        return null;
    }
    const index = @backingInt(slot_group_class);
    const ordinary = self.extra_empty_counts[index] + @as(
        u8,
        @intFromBool(inventory.warm.load(.monotonic) != 0),
    );
    if (ordinary == cached_span_limit) return null;
    span.next_slot += SlotGroup.slots;
    span.outstanding += SlotGroup.slots;
    slot_groups.publishGroup(self, @intFromPtr(span.base) + first * SlotGroup.stride);
    return slot_groups.takeGroupSlot(self, true, true);
}

// Return an 8 KiB slot without touching its payload.
noinline fn releaseLocalSlot(
    self: *Thread,
    span: *Span,
    node: *Node,
    comptime guard: ReturnGuard,
) void {
    const index: u3 = @intCast(
        (@intFromPtr(node) - @intFromPtr(span.base)) >> Span.local_bitmap_shift,
    );
    const bit = @as(u8, 1) << index;
    const first_return = span.local_slots == 0;
    std.debug.assert(span.local_slots & bit == 0 and span.outstanding != 0);
    span.local_slots |= bit;
    span.outstanding -= 1;
    if (span.outstanding == 0) return retainEmpty(self, span, guard);
    if (first_return) self.classes[@backingInt(span.class)].active = span;
    if (guard == .unlock) self.mutex.unlock();
}

// Enter with the handle guard held.
noinline fn retainEmpty(self: *Thread, span: *Span, comptime guard: ReturnGuard) void {
    defer if (guard == .unlock) self.mutex.unlock();
    const index = @backingInt(span.class);
    const inventory = &self.classes[index];
    if (SlotGroup.enabled and span.class == slot_group_class) {
        const route = self.slot_group.route.load(.monotonic);
        const installed = route != 0;
        const ordinary = self.extra_empty_counts[index] + @as(
            u8,
            @intFromBool(inventory.warm.load(.monotonic) != 0),
        );
        if (installed and ordinary + 1 >= cached_span_limit) return retire(self, span);
        if (!installed and ordinary < cached_span_limit and installGroup(self, span)) {
            inventory.active = span;
            return;
        }
    }
    if (inventory.warm.load(.monotonic) != 0) {
        const count = &self.extra_empty_counts[@backingInt(span.class)];
        if (count.* == cached_span_limit - 1) return retire(self, span);
        count.* += 1;
    }
    if (span.bitmap_shift == Span.ordered_shift and !span.prepared_order and span.next_slot >= Span
        .ordered_prefix)
    {
        @branchHint(.unlikely);
        prepareReturnedOrder(span);
    }
    if (self.publish_empty_spans and inventory.first == span and span.next == null and (!SlotGroup
        .enabled or span.class != slot_group_class))
    {
        inventory.first = null;
        inventory.active = null;
        if (span.canHoldReturnHint()) forgetFullSpanHints(self, span);
        inventory.warm.store(@intFromPtr(span) | ClassInventory.detached_bit, .release);
        return;
    }
    inventory.active = span;
    inventory.warm.store(@intFromPtr(span), .monotonic);
}

// An empty span owns all previously issued slots. Retain their order as ordinals.
noinline fn prepareReturnedOrder(span: *Span) void {
    std.debug.assert(span.outstanding == 0 and span.returns.empty() and span.detached.bits == 0);
    span.head = null;
    span.ordered_remaining = @intCast(span.next_slot);
    span.prepared_order = true;
}

noinline fn retire(self: *Thread, span: *Span) void {
    const last_short = unlinkEmptySpan(self, span);
    page_supply.releaseRetiredSpans(self.owner, &.{span}, @intFromBool(last_short), .ordinary);
}

pub fn unlinkEmptySpan(self: *Thread, span: *Span) bool {
    const inventory = &self.classes[@backingInt(span.class)];
    var link = &inventory.first;
    while (link.* != span) link = &link.*.?.next;
    return unlinkRetiringSpan(self, inventory, link);
}

// The caller claimed the detached span. Its owner has already removed every local reference.
pub fn retireDetached(self: *Thread, span: *Span) bool {
    std.debug.assert(span.outstanding == 0 and span.state == .assigned);
    std.debug.assert(span.next == null and span.detached.bits == 0 and span.returns.empty());
    _ = self.assigned_classes.fetchSub(1, .monotonic);
    span.state = .retiring;
    return span.page_count.load(.monotonic) < pages_per_span;
}

// The caller holds the small-span guard and has accounted for the empty cache entry. Count the
// budget change when the last short span leaves its class.
fn unlinkRetiringSpan(self: *Thread, inventory: *ClassInventory, link: *?*Span) bool {
    const span = link.*.?;
    std.debug.assert(span.outstanding == 0 and span.state == .assigned);
    std.debug.assert(span.detached.bits == 0 and span.returns.empty());
    link.* = span.next;
    if (inventory.first == null) _ = self.assigned_classes.fetchSub(1, .monotonic);
    if (inventory.active == span) inventory.active = null;
    if (inventory.isLinkedWarm(span)) inventory.warm.store(0, .monotonic);
    const full = span.canHoldReturnHint();
    if (full) forgetFullSpanHints(self, span);
    span.next = null;
    span.state = .retiring;
    return !full and !hasShortSpan(inventory.first);
}

// The class guard holds the list stable while the provider adjusts its descriptor budget.
fn hasShortSpan(first: ?*Span) bool {
    var cursor = first;
    while (cursor) |span| : (cursor = span.next) {
        if (span.page_count.load(.monotonic) < pages_per_span) return true;
    }
    return false;
}

fn forgetFullSpanHints(self: *Thread, span: *Span) void {
    self.recent_return.forget(span);
    // A full span can cross two hint regions even when its base is buffer aligned.
    const base = @intFromPtr(span.base);
    returnHintFor(self, base).forget(span);
    returnHintFor(self, base + span_size - 1).forget(span);
}

const cached_bytes_per_class: usize = 262144;

pub const cached_span_limit: usize = cached_bytes_per_class / span_size;

// Pick the smallest aligned starter with room for two slots and an exact combined slot count if the
// rest of its original 64 KiB has to come from a second extent.
const starter_pages: [class_count]u8 = block: {
    var values: [class_count]u8 = @splat(0);
    for (classes.strides, &values) |stride, *pages| {
        // The ready ranges in SlotGroup rely on their class using full spans.
        if (stride == SlotGroup.stride) continue;
        const alignment = shortSpanAlignment(stride);
        var bytes = std.mem.alignForward(usize, 2 * stride, alignment);
        while (bytes <= span_size / 2) : (bytes += alignment) {
            if (bytes / stride + (span_size - bytes) / stride != span_size / stride) continue;
            pages.* = @intCast(bytes / page_size);
            break;
        }
    }
    break :block values;
};

fn shortSpanAlignment(stride: usize) usize {
    // Every slot starts at a multiple of the stride's largest power-of-two divisor.
    const slot_alignment = @as(usize, 1) << @intCast(@ctz(stride));
    return @max(page_size, slot_alignment);
}

// Every power-of-two stride from the bitmap minimum through small_limit ends one octave.
pub const BitmapReturnClasses = struct {
    pub const shift = std.math.log2_int(usize, span_returns.min_bitmap_stride);
    pub const count = std.math.log2_int(usize, small_limit / span_returns.min_bitmap_stride) + 1;
    pub const step = 4;
    pub const first = @backingInt(classFor(span_returns.min_bitmap_stride, .@"1").?);
    pub const mask = bits: {
        var result: u64 = 0;
        for (0..count) |group| result |= @as(u64, 1) << @intCast(first + group * step);
        break :bits result;
    };
};

pub fn hasCompactStartBacking(self: *const SizeClassAllocator) bool {
    const pages_per_handle = self.pool.pages.len / self.threads.len;
    const full_start_pages = full_start_classes * pages_per_span;
    return pages_per_handle >= full_start_pages and pages_per_handle < 2 * full_start_pages;
}

test "bitmap return selection matches the literal size classes" {
    const bitmap_strides = [_]usize{ 256, 512, 1024, 2048, 4096, 8192 };
    try std.testing.expectEqual(bitmap_strides.len, BitmapReturnClasses.count);
    for (expected_strides, 0..) |stride, index| {
        const group = std.mem.indexOfScalar(usize, &bitmap_strides, stride);
        const selected = (BitmapReturnClasses.mask >> @intCast(index)) & 1 != 0;
        try std.testing.expectEqual(group != null, selected);
        if (group) |position| {
            try std.testing.expectEqual(
                index,
                BitmapReturnClasses.first + position * BitmapReturnClasses.step,
            );
            try std.testing.expectEqual(
                stride,
                @as(usize, span_returns.min_bitmap_stride) << @intCast(position),
            );
        }
    }
}

test "compact starts leave pages for replacements beside live objects" {
    const workers = 4;
    const heap = try TestHeap.create(workers * 6 * pages_per_span, workers);
    defer heap.destroy();
    {
        const sizes = [_]usize{ 1152, 120 };
        var pins: [workers][sizes.len]?[]u8 = @splat(@splat(null));
        var regions: [workers][5]?[]u8 = @splat(@splat(null));
        defer for (pins, regions, 0..) |small, large, index| {
            const client = heap.owner.thread(index).allocator();
            for (small) |slot| if (slot) |bytes| client.free(bytes);
            for (large) |slot| if (slot) |bytes| client.free(bytes);
        };
        for (&pins, 0..) |*small, index| {
            const client = heap.owner.thread(index).allocator();
            for (small, sizes) |*slot, length| {
                const bytes = try client.alloc(u8, length);
                slot.* = bytes;
                @memset(bytes, @intCast(index + 1));
            }
        }
        // Four retained regions stay live while every worker prepares its replacement.
        for (0..5) |phase| {
            for (&regions, 0..) |*large, index| {
                const bytes = try heap.owner.thread(index).allocator().alloc(u8, span_size);
                large[phase] = bytes;
                @memset(bytes, @intCast(phase * workers + index + 1));
            }
        }
        for (pins, regions, 0..) |small, large, index| {
            for (small) |slot|
                try std.testing.expect(std.mem.allEqual(u8, slot.?, @intCast(index + 1)));
            for (large, 0..) |slot, phase| {
                const stamp: u8 = @intCast(phase * workers + index + 1);
                try std.testing.expect(std.mem.allEqual(u8, slot.?, stamp));
            }
        }
    }
    try expectRecovered(heap.owner);
}

test "local 8 KiB slot bits absorb remote returns while other slots stay live" {
    const heap = try TestHeap.create(16, 2);
    defer heap.destroy();
    const handle = heap.owner.thread(0);
    const local = handle.allocator();
    const remote = heap.owner.thread(1).allocator();
    const requests: [8]Thread.BatchRequest = @splat(.{ .length = 8192 });
    var allocations: [requests.len][]u8 = undefined;
    try handle.allocBatch(&requests, &allocations);
    for (allocations, 0..) |bytes, i|
        @memset(bytes, @intCast(i));
    const span = page_supply.locate(heap.owner, allocations[2]).small;
    const recycled = [_]usize{ 0, 1, 4 };
    const addresses = [_]usize{
        @intFromPtr(allocations[0].ptr),
        @intFromPtr(allocations[1].ptr),
        @intFromPtr(allocations[4].ptr),
    };
    local.free(allocations[0]);
    remote.free(allocations[1]);
    remote.free(allocations[4]);
    try std.testing.expectEqual(1, span.local_slots);
    try std.testing.expectEqual(2, heap.owner.snapshot().pending_returns);
    handle.flush();
    try std.testing.expectEqual(0, heap.owner.snapshot().pending_returns);
    try std.testing.expectEqual(3, @popCount(span.local_slots));
    var reused: [recycled.len][]u8 = undefined;
    try handle.allocBatch(requests[0..reused.len], &reused);
    for (recycled, addresses, reused) |i, address, bytes| {
        try std.testing.expectEqual(address, @intFromPtr(bytes.ptr));
        allocations[i] = bytes;
        @memset(bytes, @intCast(i));
    }
    for (allocations, 0..) |bytes, i| {
        try std.testing.expect(std.mem.allEqual(u8, bytes, @intCast(i)));
        local.free(bytes);
    }
    try expectRecovered(heap.owner);
}

test "recent local return cannot follow pages reassigned to another allocation" {
    const heap = try TestHeap.create(pages_per_span, 2);
    defer heap.destroy();
    const first = heap.owner.thread(0);
    const second = heap.owner.thread(1);
    const allocator = first.allocator();
    const peer = second.allocator();

    const small = try allocator.alloc(u8, 64);
    const address = @intFromPtr(small.ptr);
    allocator.free(small);
    try std.testing.expectEqual(address, first.recent_return.base.load(.monotonic));
    first.flush();

    const direct = try allocator.alloc(u8, span_size);
    try std.testing.expectEqual(address, @intFromPtr(direct.ptr));
    allocator.free(direct);
    first.flush();

    const foreign = try peer.alloc(u8, 128);
    try std.testing.expectEqual(address, @intFromPtr(foreign.ptr));
    allocator.free(foreign);
    try std.testing.expectEqual(1, heap.owner.snapshot().pending_returns);
    try expectRecovered(heap.owner);
}

test "retirement clears both address regions of a cached return span" {
    const heap = try TestHeap.create(4 * pages_per_span, 1);
    defer heap.destroy();
    const handle = heap.owner.thread(0);
    const allocator = handle.allocator();

    // Keep the first small span's base 16 KiB into a 64 KiB address region.
    const offset = (16 * 1024 -% @intFromPtr(heap.owner.data.ptr)) % span_size;
    const padding = try allocator.alloc(
        u8,
        if (offset <= small_limit) offset + span_size else offset,
    );
    var slots: [span_size / small_limit][]u8 = undefined;
    for (&slots) |*slot| slot.* = try allocator.alloc(u8, small_limit);
    const other = try allocator.alloc(u8, 96);
    const base = @intFromPtr(slots[0].ptr);
    const last = slots[slots.len - 1];
    const first_hint = returnHintFor(handle, base);
    const last_hint = returnHintFor(handle, @intFromPtr(last.ptr));
    try std.testing.expect(first_hint != last_hint);

    allocator.free(slots[0]);
    allocator.free(other);
    allocator.free(last);
    try std.testing.expectEqual(base, first_hint.base.load(.monotonic));
    try std.testing.expectEqual(base, last_hint.base.load(.monotonic));
    for (slots[1 .. slots.len - 1]) |slot|
        allocator.free(slot);
    allocator.free(padding);
    try expectRecovered(heap.owner);
    try std.testing.expectEqual(0, first_hint.base.load(.monotonic));
    try std.testing.expectEqual(0, last_hint.base.load(.monotonic));
}

// Decode the metadata representation for literal transition assertions. The independent live model
// below separately walks every assigned span rather than deriving its expectation here.
pub fn testRetainedEmptyCount(handle: *const Thread, class_index: usize) usize {
    return @as(
        usize,
        handle.extra_empty_counts[class_index],
    ) + @intFromBool(handle.classes[class_index].warmSpan() != null);
}

test "span reuse retains queue identity away from span-size alignment" {
    const required = try requiredBytes(32 * page_size, 1);
    const bytes = try std.testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(buffer_alignment),
        required + span_size,
    );
    defer std.testing.allocator.free(bytes);
    var offset: usize = 0;
    while ((@intFromPtr(
        bytes.ptr,
    ) + offset + (try plan(bytes[offset..][0..required], 1)).data_offset) % span_size == 0) {
        offset += buffer_alignment;
    }
    var owner: SizeClassAllocator = undefined;
    try owner.init(bytes[offset..][0..required], 1, null);
    defer owner.deinit();
    try std.testing.expect(@intFromPtr(owner.data.ptr) % span_size != 0);
    const allocator = owner.thread(0).allocator();
    const first = try allocator.alloc(u8, 17);
    const descriptor = page_supply.locate(&owner, first).small;
    const queue = &descriptor.returns;
    const address = @intFromPtr(first.ptr);
    allocator.free(first);
    owner.thread(0).flush();
    try std.testing.expectEqual(.available, descriptor.state);
    for (owner.thread(0).classes) |inventory| {
        try std.testing.expectEqual(null, inventory.first);
        try std.testing.expectEqual(null, inventory.active);
        try std.testing.expectEqual(null, inventory.warmSpan());
    }
    for (owner.thread(0).extra_empty_counts) |count|
        try std.testing.expectEqual(0, count);
    const second = try allocator.alignedAlloc(u8, .fromByteUnits(8192), 8000);
    try std.testing.expectEqual(descriptor, page_supply.locate(&owner, second).small);
    try std.testing.expectEqual(queue, &descriptor.returns);
    try std.testing.expectEqual(address, @intFromPtr(second.ptr));
    try std.testing.expectEqual(8192, descriptor.class.stride());
    allocator.free(second);
    try expectRecovered(&owner);
}

test "failed span reservation preserves descriptors and independent heaps stay bounded" {
    const heap = try TestHeap.create(17, 1);
    defer heap.destroy();
    const other = try TestHeap.create(16, 1);
    defer other.destroy();
    const allocator = heap.owner.thread(0).allocator();
    const keeper = try other.owner.thread(0).allocator().alloc(u8, 71);
    @memset(keeper, 0x6f);
    defer other.owner.free(keeper);
    const large = try allocator.alloc(u8, 8193);
    @memset(large, 0x31);
    const available = heap.owner.available_spans;
    const small = try allocator.alloc(u8, 17);
    try std.testing.expect(page_supply.locate(heap.owner, small) == .direct);
    try std.testing.expectEqual(available, heap.owner.available_spans);
    try std.testing.expectEqual(.available, available.?.state);
    try std.testing.expectEqual(null, allocator.rawAlloc(std.math.maxInt(usize), .@"1", 0));
    const high: std.mem.Alignment = .fromByteUnits(@as(usize, 1) << (@bitSizeOf(usize) - 1));
    try std.testing.expectEqual(null, allocator.rawAlloc(1, high, 0));
    for (large) |byte|
        try std.testing.expectEqual(0x31, byte);
    for (keeper) |byte|
        try std.testing.expectEqual(0x6f, byte);
    allocator.free(small);
    allocator.free(large);
    const assigned = try allocator.alloc(u8, 17);
    try std.testing.expectEqual(available, page_supply.locate(heap.owner, assigned).small);
    allocator.free(assigned);
    try expectRecovered(heap.owner);
    for (keeper) |byte|
        try std.testing.expectEqual(0x6f, byte);
}

test "live small spans remain pinned while empty classes are recovered" {
    const heap = try TestHeap.create(32, 1);
    defer heap.destroy();
    const allocator = heap.owner.thread(0).allocator();
    const pinned = try allocator.alloc(u8, 71);
    @memset(pinned, 0x52);
    const obsolete = try allocator.alloc(u8, 1000);
    try std.testing.expectError(error.OutOfMemory, allocator.alloc(u8, 8193));
    allocator.free(obsolete);
    const direct = try allocator.alloc(u8, 16 * page_size);
    for (pinned) |byte|
        try std.testing.expectEqual(0x52, byte);
    allocator.free(direct);
    allocator.free(pinned);
    try expectRecovered(heap.owner);
}

const TestFree = struct {
    owner: *SizeClassAllocator,
    memory: []u8,
    caller: ?*Thread = null,
    finished: std.Io.Event = .unset,

    fn run(self: *@This()) void {
        if (self.caller) |handle| {
            handle.allocator().rawFree(self.memory, .@"1", 0);
        } else self.owner.free(self.memory);
        self.finished.set(std.testing.io);
    }

    fn spawn(self: *@This()) !std.Thread {
        return std.Thread.spawn(.{}, run, .{self}) catch |err| {
            // No producer started. Use the original local path so cleanup cannot enter the
            // publication pause that this fixture has already armed.
            const span = page_supply.locate(self.owner, self.memory).small;
            span.owner_handle.allocator().free(self.memory);
            return err;
        };
    }
};

test "an unpublished remote return pins its original span" {
    for ([_]usize{ 64, 256 }) |length|
        try checkUnpublishedReturn(length);
}

fn checkUnpublishedReturn(length: usize) !void {
    const heap = try TestHeap.create(16, 2);
    defer heap.destroy();
    const memory = try heap.owner.thread(0).allocator().alloc(u8, length);
    const span = page_supply.locate(heap.owner, memory).small;
    var pause: TestPause = .{ .point = .before_publish, .queue = span.returns.queueFor(0) };
    pause.install() catch |err| {
        heap.owner.thread(0).allocator().free(memory);
        return err;
    };
    defer TestPause.clear();
    var producer: TestFree = .{ .owner = heap.owner, .memory = memory };
    const worker = try producer.spawn();
    defer {
        pause.proceed.set(std.testing.io);
        worker.join();
    }
    try pause.waitUntilReached();
    heap.owner.thread(0).flush();
    try std.testing.expectEqual(1, span.outstanding);
    try std.testing.expect(span.returns.empty());
    try std.testing.expectEqual(.assigned, span.state);
    try std.testing.expectError(
        error.OutOfMemory,
        heap.owner.thread(1).allocator().alloc(u8, 1024),
    );
    try std.testing.expectEqual(0, span.owner_handle.index);
    try std.testing.expectEqual(length, span.class.stride());
    pause.proceed.set(std.testing.io);
    producer.finished.waitUncancelable(std.testing.io);
    try expectRecovered(heap.owner);
}

test "detached returns retain their pins until owner integration" {
    for ([_]usize{ 64, 256 }) |length| {
        try checkDetachedReturns(length, false);
        try checkDetachedReturns(length, true);
    }
}

test "allocation reissues detached returns and flush recovers the remainder" {
    const heap = try TestHeap.create(16, 2);
    defer heap.destroy();
    const handle = heap.owner.thread(0);
    const allocator = handle.allocator();
    const foreign = heap.owner.thread(1).allocator();
    const length = 512;
    var original: [span_size / length]?[]u8 = @splat(null);
    defer for (original) |slot| if (slot) |bytes| allocator.free(bytes);
    for (&original) |*slot| slot.* = try allocator.alloc(u8, length);
    const held_count = original.len - 1;
    for (original[0..held_count]) |*slot| {
        foreign.free(slot.*.?);
        slot.* = null;
    }

    var reused: [3 * original.len / 4]?[]u8 = @splat(null);
    defer for (reused) |slot| if (slot) |bytes| allocator.free(bytes);
    reused[0] = try allocator.alloc(u8, length);
    const first = heap.owner.snapshot();
    try std.testing.expectEqual(2, first.live_small_allocations);
    try std.testing.expectEqual(held_count - 1, first.pending_returns);
    try std.testing.expectEqual(0, first.unused_slot_bytes);

    for (reused[1..]) |*slot| slot.* = try allocator.alloc(u8, length);
    try std.testing.expectEqual(held_count - reused.len, heap.owner.snapshot().pending_returns);
    @memset(reused[0].?, 0xa5);
    heap.owner.free(original[held_count].?);
    original[held_count] = null;
    handle.flush();
    const drained = heap.owner.snapshot();
    try std.testing.expectEqual(0, drained.pending_returns);
    try std.testing.expectEqual(reused.len, drained.live_small_allocations);
    try std.testing.expectEqual(0, drained.free_bytes);
    for (reused[0].?) |byte|
        try std.testing.expectEqual(0xa5, byte);

    for (&reused) |*slot| {
        allocator.free(slot.*.?);
        slot.* = null;
    }
    try expectRecovered(heap.owner);
}

fn checkDetachedReturns(length: usize, publish_to_scanned_queue: bool) !void {
    const heap = try TestHeap.create(16, 2);
    defer heap.destroy();
    const allocator = heap.owner.thread(0).allocator();
    var objects: [4]?[]u8 = @splat(null);
    defer for (objects) |slot| if (slot) |bytes| allocator.free(bytes);
    for (&objects) |*object| object.* = try allocator.alloc(u8, length);
    const span = page_supply.locate(heap.owner, objects[0].?).small;
    const detached_index: usize = if (publish_to_scanned_queue) 1 else 0;
    const pending_index: usize = if (publish_to_scanned_queue) 0 else 1;
    for (objects[0..3]) |*object| {
        if (detached_index == 0) heap.owner.free(
            object.*.?,
        ) else heap.owner.thread(1).allocator().free(object.*.?);
        object.* = null;
    }
    try std.testing.expectEqual(4, span.outstanding);
    var pause: TestPause = .{
        .point = .after_detach,
        .queue = span.returns.queueFor(detached_index),
    };
    try pause.install();
    defer TestPause.clear();
    const Collector = struct {
        handle: *Thread,
        finished: std.Io.Event = .unset,

        fn run(self: *@This()) void {
            self.handle.flush();
            self.finished.set(std.testing.io);
        }
    };
    var collector: Collector = .{ .handle = heap.owner.thread(0) };
    const worker = try std.Thread.spawn(.{}, Collector.run, .{&collector});
    defer {
        pause.proceed.set(std.testing.io);
        worker.join();
    }
    try pause.waitUntilReached();
    // The event handshake leaves no concurrent writer while these fields are inspected. Guard
    // contention alone explains pressure refusal; this count assertion independently checks pins.
    try std.testing.expect(span.returns.empty());
    try std.testing.expectEqual(4, span.outstanding);
    try std.testing.expectEqual(
        0,
        testRetainedEmptyCount(heap.owner.thread(0), @backingInt(span.class)),
    );
    try std.testing.expectEqual(.assigned, span.state);
    try std.testing.expectError(
        error.OutOfMemory,
        heap.owner.thread(1).allocator().alloc(u8, 1024),
    );
    // A different freeing handle publishes while the first batch is detached.
    if (pending_index == 0) heap.owner.free(
        objects[3].?,
    ) else heap.owner.thread(1).allocator().free(objects[3].?);
    objects[3] = null;
    try std.testing.expect(span.returns.queueFor(pending_index).hasPending());
    try std.testing.expectEqual(4, span.outstanding);
    pause.proceed.set(std.testing.io);
    collector.finished.waitUncancelable(std.testing.io);
    if (publish_to_scanned_queue) {
        try std.testing.expectEqual(1, span.outstanding);
        try std.testing.expectEqual(.assigned, span.state);
        try std.testing.expect(span.returns.queueFor(0).hasPending());
    } else {
        try std.testing.expectEqual(0, span.outstanding);
        try std.testing.expectEqual(.available, span.state);
        try std.testing.expect(span.returns.empty());
    }
    try expectRecovered(heap.owner);
}

test "a published return allows reclassification before its producer returns" {
    for ([_]usize{ 64, 256 }) |length|
        try checkPublishedReturnReclassification(length);
}

fn checkPublishedReturnReclassification(length: usize) !void {
    for ([_]bool{ false, true }) |observed| for ([_]bool{ false, true }) |foreign_handle| {
        const heap = try TestHeap.create(16, 3);
        defer heap.destroy();
        var demand: Demand = .{};
        heap.owner.deinit();
        try heap.owner.init(heap.backing, 3, if (observed) &demand else null);
        const memory = try heap.owner.thread(0).allocator().alloc(u8, length);
        const span = page_supply.locate(heap.owner, memory).small;
        const span_base = span.base;
        var pause: TestPause = .{
            .point = .after_publish,
            .queue = span.returns.queueFor(if (foreign_handle) 2 else 0),
        };
        pause.install() catch |err| {
            heap.owner.thread(0).allocator().free(memory);
            return err;
        };
        defer TestPause.clear();
        var producer: TestFree = .{
            .owner = heap.owner,
            .memory = memory,
            .caller = if (foreign_handle) heap.owner.thread(2) else null,
        };
        const worker = try producer.spawn();
        defer {
            pause.proceed.set(std.testing.io);
            worker.join();
        }
        try pause.waitUntilReached();
        if (observed) try std.testing.expectEqual(0, demand.read().live_allocations);
        heap.owner.thread(0).flush();
        try std.testing.expectEqual(.available, span.state);
        const allocator = heap.owner.thread(1).allocator();
        const replacement = try allocator.alloc(u8, 8192);
        defer allocator.free(replacement);
        @memset(replacement, 0xa7);
        try std.testing.expectEqual(span, page_supply.locate(heap.owner, replacement).small);
        try std.testing.expectEqual(span_base, span.base);
        try std.testing.expectEqual(1, span.owner_handle.index);
        try std.testing.expectEqual(8192, span.class.stride());
        try std.testing.expectEqual(1, span.outstanding);
        if (observed) {
            const totals = demand.read();
            try std.testing.expectEqual(1, totals.live_allocations);
            try std.testing.expectEqual(1, totals.peak_allocations);
            try std.testing.expectEqual(8192, totals.peak_charged_bytes);
            try std.testing.expectEqual(8192, totals.peak_bytes);
        }
        pause.proceed.set(std.testing.io);
        producer.finished.waitUncancelable(std.testing.io);
        try std.testing.expectEqual(1, span.outstanding);
        try std.testing.expectEqual(1, span.owner_handle.index);
        try std.testing.expectEqual(8192, span.class.stride());
        for (replacement) |byte|
            try std.testing.expectEqual(0xa7, byte);
    };
}

test "peer borrowing skips a busy handle and preserves span ownership" {
    const heap = try TestHeap.create(32, 3);
    defer heap.destroy();
    const first = try heap.owner.thread(0).allocator().alloc(u8, 8192);
    const second = try heap.owner.thread(1).allocator().alloc(u8, 8192);
    defer heap.owner.free(first);
    defer heap.owner.free(second);
    const donor = page_supply.locate(heap.owner, second).small;
    lock(heap.owner.thread(0));
    const pointer = heap.owner.thread(2).allocator().rawAlloc(8192, .@"1", 0);
    heap.owner.thread(0).mutex.unlock();
    const borrowed = pointer orelse return error.MissingPeerInventory;
    defer heap.owner.thread(2).allocator().rawFree(borrowed[0..8192], .@"1", 0);
    try std.testing.expectEqual(donor, page_supply.locate(heap.owner, borrowed[0..8192]).small);
    try std.testing.expectEqual(1, donor.owner_handle.index);
    for (heap.owner.thread(2).classes) |inventory| {
        try std.testing.expectEqual(null, inventory.first);
        try std.testing.expectEqual(null, inventory.active);
        try std.testing.expectEqual(null, inventory.warmSpan());
    }
    for (heap.owner.thread(2).extra_empty_counts) |count|
        try std.testing.expectEqual(0, count);
}

test "busy peer refusal is transient and remote free does not need its guard" {
    const heap = try TestHeap.create(16, 2);
    defer heap.destroy();
    const allocator = heap.owner.thread(0).allocator();
    var objects: [8]?[]u8 = @splat(null);
    defer for (objects) |object| if (object) |memory| allocator.free(memory);
    for (&objects) |*object| object.* = try allocator.alloc(u8, 8192);
    const freed = objects[0].?;
    const span = page_supply.locate(heap.owner, freed).small;
    allocator.free(freed);
    objects[0] = null;
    const requester = heap.owner.thread(1).allocator();
    lock(heap.owner.thread(0));
    const busy = requester.rawAlloc(8192, .@"1", 0);
    heap.owner.thread(0).mutex.unlock();
    if (busy) |pointer| requester.rawFree(pointer[0..8192], .@"1", 0);
    try std.testing.expectEqual(null, busy);
    const borrowed = try requester.alloc(u8, 8192);
    try std.testing.expectEqual(freed.ptr, borrowed.ptr);
    try std.testing.expectEqual(0, span.owner_handle.index);
    // A foreign free publishes even while that owner guard is held.
    lock(heap.owner.thread(0));
    requester.free(borrowed);
    heap.owner.thread(0).mutex.unlock();
    for (&objects) |*object| if (object.*) |memory| {
        allocator.free(memory);
        object.* = null;
    };
    try std.testing.expectEqual(1, span.outstanding);
    try std.testing.expect(!span.returns.empty());
    try expectRecovered(heap.owner);
}

test "same-span return fan-in races flush without losing retirement pins" {
    try checkConcurrentReturns(64, 97);
    try checkConcurrentReturns(256, 31);
}

fn checkConcurrentReturns(comptime length: usize, comptime per_producer: usize) !void {
    const producer_count = 8;
    const total = producer_count * per_producer;
    const Fixture = struct {
        owner: *SizeClassAllocator,
        objects: []const []u8,
        returned: []std.atomic.Value(bool),
        remaining: std.atomic.Value(usize) = .init(producer_count),
        failed: std.atomic.Value(bool) = .init(false),
        start: std.Io.Event = .unset,

        fn produce(self: *@This(), index: usize) void {
            defer _ = self.remaining.fetchSub(1, .release);
            self.start.waitUncancelable(std.testing.io);
            const first = index * per_producer;
            for (first..first + per_producer) |item| {
                const memory = self.objects[item];
                const pattern: u8 = @truncate(item * 13 + 7);
                for (memory) |byte| if (byte != pattern) self.failed.store(true, .monotonic);
                if (index == 0) {
                    self.owner.free(memory);
                } else self.owner.thread(index).allocator().free(memory);
                self.returned[item].store(true, .release);
            }
        }

        fn collect(self: *@This()) void {
            self.start.waitUncancelable(std.testing.io);
            while (true) {
                // Observe completion before the final flush, so the last publication cannot land
                // between an empty collection and a completion check.
                const done = self.remaining.load(.acquire) == 0;
                self.owner.thread(0).flush();
                if (done) return;
                std.atomic.spinLoopHint();
            }
        }
    };
    const heap = try TestHeap.create(16, producer_count);
    defer heap.destroy();
    var objects: [total][]u8 = undefined;
    var returned: [total]std.atomic.Value(bool) = undefined;
    var initialized: usize = 0;
    defer for (
        objects[0..initialized],
        returned[0..initialized],
    ) |memory, *done| if (!done.load(.acquire)) heap.owner.free(memory);
    const allocator = heap.owner.thread(0).allocator();
    for (&objects, &returned, 0..) |*memory, *done, index| {
        memory.* = try allocator.alloc(u8, length);
        @memset(memory.*, @as(u8, @truncate(index * 13 + 7)));
        done.* = .init(false);
        initialized += 1;
    }
    const span = page_supply.locate(heap.owner, objects[0]).small;
    try std.testing.expectEqual(total, span.outstanding);
    var fixture: Fixture = .{ .owner = heap.owner, .objects = &objects, .returned = &returned };
    var workers: [producer_count]std.Thread = undefined;
    var started: usize = 0;
    {
        defer {
            fixture.start.set(std.testing.io);
            for (workers[0..started]) |worker|
                worker.join();
        }
        for (&workers, 0..) |*worker, index| {
            worker.* = try std.Thread.spawn(.{}, Fixture.produce, .{ &fixture, index });
            started += 1;
        }
        const collector = try std.Thread.spawn(.{}, Fixture.collect, .{&fixture});
        fixture.start.set(std.testing.io);
        collector.join();
    }
    try std.testing.expect(!fixture.failed.load(.monotonic));
    for (&returned) |*done|
        try std.testing.expect(done.load(.acquire));
    try std.testing.expectEqual(0, span.outstanding);
    try std.testing.expectEqual(.available, span.state);
    try expectRecovered(heap.owner);
}

test "bounded cached empties survive reuse and flush preserves a live span" {
    const heap = try TestHeap.create(80, 1);
    defer heap.destroy();
    const allocator = heap.owner.thread(0).allocator();
    const class_index = @backingInt(classFor(8192, .@"1").?);
    const handle = heap.owner.thread(0);
    var live: [40]?[]u8 = @splat(null);
    defer for (live) |item| if (item) |bytes| allocator.free(bytes);
    for (&live) |*item| item.* = try allocator.alloc(u8, 8192);
    for (&live) |*item| {
        allocator.free(item.*.?);
        item.* = null;
    }
    // Forty 8 KiB slots fill five 64 KiB spans. Cache at most 256 KiB of these empties.
    try std.testing.expectEqual(4, testRetainedEmptyCount(heap.owner.thread(0), class_index));
    try std.testing.expectEqual(262144, heap.owner.snapshot().cached_span_bytes);
    try std.testing.expectEqual(65536, heap.owner.snapshot().free_bytes);
    try std.testing.expectEqual(3, handle.extra_empty_counts[class_index]);
    {
        const first = try allocator.alloc(u8, 8192);
        defer allocator.free(first);
        try std.testing.expectEqual(null, handle.classes[class_index].warmSpan());
        try std.testing.expectEqual(3, handle.extra_empty_counts[class_index]);
        try std.testing.expectEqual(3, testRetainedEmptyCount(handle, class_index));
    }
    // Restoring the distinguished empty leaves the three additional empties untouched.
    try std.testing.expectEqual(3, handle.extra_empty_counts[class_index]);
    try std.testing.expectEqual(4, testRetainedEmptyCount(handle, class_index));
    for (0..3) |_| {
        for (live[0..32], 0..) |*item, index| {
            item.* = try allocator.alloc(u8, 8192);
            try std.testing.expectEqual(
                4 - (index + 8) / 8,
                testRetainedEmptyCount(heap.owner.thread(0), class_index),
            );
        }
        for (live[0..32], 0..) |*item, index| {
            allocator.free(item.*.?);
            item.* = null;
            try std.testing.expectEqual(
                (index + 1) / 8,
                testRetainedEmptyCount(heap.owner.thread(0), class_index),
            );
        }
    }
    for (&live) |*item| item.* = try allocator.alloc(u8, 8192);
    for (live[0..32]) |*item| {
        allocator.free(item.*.?);
        item.* = null;
    }
    try std.testing.expectEqual(4, testRetainedEmptyCount(heap.owner.thread(0), class_index));
    heap.owner.thread(0).flush();
    try std.testing.expectEqual(0, testRetainedEmptyCount(heap.owner.thread(0), class_index));
    try std.testing.expectEqual(65536, heap.owner.snapshot().live_span_bytes);
    try std.testing.expectEqual(0, heap.owner.snapshot().cached_span_bytes);
    for (live[32..]) |*item| {
        allocator.free(item.*.?);
        item.* = null;
    }
    {
        const whole = try allocator.alloc(u8, 80 * page_size);
        defer allocator.free(whole);
        try std.testing.expectEqual(0, testRetainedEmptyCount(heap.owner.thread(0), class_index));
    }
    try expectRecovered(heap.owner);
}

test "peer borrowing consumes its owner's cached empty and queued returns stay pinned" {
    const heap = try TestHeap.create(16, 2);
    defer heap.destroy();
    const original = heap.owner.thread(0).allocator();
    const requester = heap.owner.thread(1).allocator();
    const memory = try original.alloc(u8, 8192);
    const span = page_supply.locate(heap.owner, memory).small;
    const class_index = @backingInt(span.class);
    original.free(memory);
    try std.testing.expectEqual(1, testRetainedEmptyCount(heap.owner.thread(0), class_index));
    {
        const borrowed = try requester.alloc(u8, 8192);
        defer requester.free(borrowed);
        try std.testing.expectEqual(memory.ptr, borrowed.ptr);
        try std.testing.expectEqual(0, span.owner_handle.index);
        try std.testing.expectEqual(0, testRetainedEmptyCount(heap.owner.thread(0), class_index));
        try std.testing.expectEqual(0, testRetainedEmptyCount(heap.owner.thread(1), class_index));
    }
    try std.testing.expectEqual(0, testRetainedEmptyCount(heap.owner.thread(0), class_index));
    try std.testing.expectEqual(1, heap.owner.snapshot().pending_returns);
    heap.owner.thread(0).flush();
    try std.testing.expectEqual(0, testRetainedEmptyCount(heap.owner.thread(0), class_index));
    try expectRecovered(heap.owner);
}

test "reissued returns preserve another span's retained cache count" {
    for ([_]bool{ false, true }) |reuse_returns| {
        const heap = try TestHeap.create(32, 1);
        defer heap.destroy();
        const allocator = heap.owner.thread(0).allocator();
        const class = @backingInt(classFor(8192, .@"1").?);
        var live: [16]?[]u8 = @splat(null);
        defer for (live) |item| if (item) |bytes| allocator.free(bytes);
        for (&live) |*item| item.* = try allocator.alloc(u8, 8192);
        const second = page_supply.locate(heap.owner, live[8].?).small;
        for (live[0..8]) |*item| {
            allocator.free(item.*.?);
            item.* = null;
        }
        try std.testing.expectEqual(1, testRetainedEmptyCount(heap.owner.thread(0), class));
        // Make the full second span active while preserving the first cached span.
        allocator.free(live[8].?);
        live[8] = null;
        live[8] = try allocator.alloc(u8, 8192);
        try std.testing.expectEqual(second, page_supply.locate(heap.owner, live[8].?).small);
        for (live[8..]) |*item| {
            heap.owner.free(item.*.?);
            item.* = null;
        }
        try std.testing.expectEqual(1, testRetainedEmptyCount(heap.owner.thread(0), class));
        try std.testing.expectEqual(8, heap.owner.snapshot().pending_returns);
        if (reuse_returns) {
            for (live[8..]) |*item| {
                item.* = try allocator.alloc(u8, 8192);
                try std.testing.expectEqual(second, page_supply.locate(heap.owner, item.*.?).small);
                try std.testing.expectEqual(1, testRetainedEmptyCount(heap.owner.thread(0), class));
            }
            try std.testing.expectEqual(0, heap.owner.snapshot().pending_returns);
            for (live[8..]) |*item| {
                allocator.free(item.*.?);
                item.* = null;
            }
            try std.testing.expectEqual(2, testRetainedEmptyCount(heap.owner.thread(0), class));
        }
        heap.owner.thread(0).flush();
        try std.testing.expectEqual(0, testRetainedEmptyCount(heap.owner.thread(0), class));
        try expectRecovered(heap.owner);
    }
}

const BitmapClaimant = struct {
    threadlocal var current: ?*BitmapClaimant = null;
    const size = SizeClassAllocator.small_limit;

    allocator: std.mem.Allocator,
    word: *span_returns.BitmapWord,
    read_bits: usize = 0,
    read: std.Io.Event = .unset,
    resume_claim: std.Io.Event = .unset,
    finished: std.Io.Event = .unset,
    result: ?[]u8 = null,

    fn pauseBeforeClaim(word: *span_returns.BitmapWord, bits: usize) void {
        const self = current orelse return;
        if (word != self.word or self.read_bits != 0) return;
        self.read_bits = bits;
        self.read.set(std.testing.io);
        self.resume_claim.waitUncancelable(std.testing.io);
    }

    fn allocate(self: *BitmapClaimant) void {
        current = self;
        defer current = null;
        self.result = self.allocator.alloc(u8, size) catch null;
        self.finished.set(std.testing.io);
    }
};

test "two foreign claimants race the same bitmap word during owner collection" {
    const test_sync = @import("../test_sync.zig");
    const heap = try TestHeap.create(pages_per_span, 2);
    defer heap.destroy();
    const origin = heap.owner.thread(0);
    const allocator = origin.allocator();
    const producer = heap.owner.thread(1).allocator();
    {
        var live: [span_size / BitmapClaimant.size]?[]u8 = @splat(null);
        defer for (live) |slot| if (slot) |bytes| allocator.free(bytes);
        for (&live) |*slot| slot.* = try allocator.alloc(u8, BitmapClaimant.size);
        const span = page_supply.locate(heap.owner, live[0].?).small;
        const lane = span.returns.queueFor(1);
        const word = &lane.pending[0];
        const returned = [2]usize{ @intFromPtr(live[0].?.ptr), @intFromPtr(live[1].?.ptr) };
        for (live[0..2]) |*slot| {
            producer.free(slot.*.?);
            slot.* = null;
        }
        const bits = word.load(.acquire);
        try std.testing.expectEqual(2, @popCount(bits));

        var first: BitmapClaimant = .{ .allocator = producer, .word = word };
        var second: BitmapClaimant = .{ .allocator = producer, .word = word };
        defer if (first.result) |bytes| producer.free(bytes);
        defer if (second.result) |bytes| producer.free(bytes);
        var collection_pause: TestPause = .{ .point = .after_detach, .queue = lane };
        try collection_pause.install();
        defer TestPause.clear();
        SpanReturns.test_claim_hook = BitmapClaimant.pauseBeforeClaim;
        defer SpanReturns.test_claim_hook = null;
        {
            const first_worker = try std.Thread.spawn(.{}, BitmapClaimant.allocate, .{&first});
            defer first_worker.join();
            defer first.resume_claim.set(std.testing.io);
            const second_worker = try std.Thread.spawn(.{}, BitmapClaimant.allocate, .{&second});
            defer second_worker.join();
            defer second.resume_claim.set(std.testing.io);
            try test_sync.waitFor(&first.read, "first claimant reads published bits");
            try test_sync.waitFor(&second.read, "second claimant reads the same bits");
            try std.testing.expectEqual(bits, first.read_bits);
            try std.testing.expectEqual(bits, second.read_bits);
            first.resume_claim.set(std.testing.io);
            try test_sync.waitFor(&first.finished, "first claimant wins the bit");
            try std.testing.expect(first.result != null);

            const collector = try std.Thread.spawn(.{}, Thread.flush, .{origin});
            defer collector.join();
            defer collection_pause.proceed.set(std.testing.io);
            try collection_pause.waitUntilReached();
            try std.testing.expectEqual(0, word.load(.acquire));
            second.resume_claim.set(std.testing.io);
            try test_sync.waitFor(&second.finished, "second claimant loses during collection");
            try std.testing.expectEqual(null, second.result);
        }
        const collected = try allocator.alloc(u8, BitmapClaimant.size);
        defer allocator.free(collected);
        const winner = @intFromPtr(first.result.?.ptr);
        const other = @intFromPtr(collected.ptr);
        try std.testing.expect(
            (winner == returned[0] and other == returned[1]) or (winner == returned[1] and other ==
                returned[0]),
        );
        try std.testing.expectEqual(live.len, heap.owner.snapshot().live_small_allocations);
    }
    try expectRecovered(heap.owner);
}

test "a producer reuses its published bitmap slot while the span owner is busy" {
    const heap = try TestHeap.create(pages_per_span, 2);
    defer heap.destroy();
    const origin = heap.owner.thread(0);
    const producer = heap.owner.thread(1).allocator();

    // Use a return beyond the first bitmap word.
    const size = span_returns.min_bitmap_stride;
    const allocator = origin.allocator();
    var occupied: [span_returns.word_bits][]u8 = undefined;
    var occupied_count: usize = 0;
    defer for (occupied[0..occupied_count]) |entry| allocator.free(entry);
    for (&occupied) |*entry| {
        entry.* = try allocator.alloc(u8, size);
        occupied_count += 1;
    }
    const returned = allocator.rawAlloc(size, .@"1", 0) orelse return error.OutOfMemory;
    @memset(returned[0..size], 0x5c);
    producer.rawFree(returned[0..size], .@"1", 0);

    {
        lock(origin);
        defer origin.mutex.unlock();
        const reused = producer.rawAlloc(size, .@"1", 0) orelse return error.OutOfMemory;
        defer producer.rawFree(reused[0..size], .@"1", 0);
        try std.testing.expectEqual(returned, reused);
        try std.testing.expect(std.mem.allEqual(u8, reused[0..size], 0x5c));
    }
    try std.testing.expectEqual(1, heap.owner.snapshot().pending_returns);

    for (occupied[0..occupied_count]) |entry|
        allocator.free(entry);
    occupied_count = 0;
    try expectRecovered(heap.owner);
}

test "a lane hint can outlive a span reassigned to another size class" {
    const heap = try TestHeap.create(pages_per_span, 2);
    defer heap.destroy();
    const origin = heap.owner.thread(0);
    const allocator = origin.allocator();
    const producer = heap.owner.thread(1).allocator();

    const original = try allocator.alloc(u8, small_limit);
    const descriptor = page_supply.locate(heap.owner, original).small;
    producer.free(original);
    origin.flush();

    var small = try allocator.alloc(u8, span_returns.min_bitmap_stride);
    defer allocator.free(small);
    var live = try allocator.alloc(u8, span_returns.min_bitmap_stride);
    defer allocator.free(live);
    try std.testing.expectEqual(descriptor, page_supply.locate(heap.owner, small).small);
    producer.free(small);
    small = small[0..0];
    {
        lock(origin);
        defer origin.mutex.unlock();
        try std.testing.expectError(error.OutOfMemory, producer.alloc(u8, small_limit));
        try std.testing.expectEqual(1, heap.owner.snapshot().pending_returns);
        const reused = try producer.alloc(u8, span_returns.min_bitmap_stride);
        defer producer.free(reused);
        try std.testing.expectEqual(small.ptr, reused.ptr);
    }
    allocator.free(live);
    live = live[0..0];
    try expectRecovered(heap.owner);
}

test "warm KiB ordering preserves live data and every slot in the span" {
    const heap = try TestHeap.create(pages_per_span, 1);
    defer heap.destroy();
    const allocator = heap.owner.thread(0).allocator();
    const stride = 1024;
    const prefix = 32;
    var live: [span_size / stride]?[]u8 = @splat(null);
    defer for (live) |entry| if (entry) |bytes| allocator.free(bytes);

    for (live[0..prefix]) |*entry| entry.* = try allocator.alloc(u8, stride);
    const span = page_supply.locate(heap.owner, live[0].?).small;
    const base = @intFromPtr(span.base);
    const last = live[prefix - 1].?;
    try std.testing.expectEqual(0, span.ordered_remaining);
    @memset(last, 0xa7);
    for (live[0 .. prefix - 1]) |*entry| {
        allocator.free(entry.*.?);
        entry.* = null;
    }
    try std.testing.expect(!span.prepared_order);
    try std.testing.expect(std.mem.allEqual(u8, last, 0xa7));
    allocator.free(last);
    live[prefix - 1] = null;
    try std.testing.expect(span.prepared_order);

    for (&live, 0..) |*entry, index| {
        const bytes = try allocator.alloc(u8, stride);
        entry.* = bytes;
        const slot = Span.orderedSlot(index);
        try std.testing.expectEqual(base + slot * stride, @intFromPtr(bytes.ptr));
        @memset(bytes, @intCast(index));
    }
    for (&live, 0..) |*entry, index| {
        const bytes = entry.*.?;
        try std.testing.expect(std.mem.allEqual(u8, bytes, @intCast(index)));
        allocator.free(bytes);
        entry.* = null;
    }
    try std.testing.expectEqual(0, span.ordered_remaining);
    const newest = try allocator.alloc(u8, stride);
    live[0] = newest;
    const newest_slot = Span.orderedSlot(live.len - 1);
    try std.testing.expectEqual(base + newest_slot * stride, @intFromPtr(newest.ptr));
    allocator.free(newest);
    live[0] = null;
    try expectRecovered(heap.owner);
    try std.testing.expect(!span.prepared_order);
}

test "fragmented small growth fills a short hole and retains full span capacity" {
    const heap = try TestHeap.create(4096, 2);
    defer heap.destroy();
    const handle = heap.owner.thread(0);
    const local = handle.allocator();
    const foreign = heap.owner.thread(1).allocator();
    const stride = 1024;
    var holes: [32][]u8 = undefined;
    var fences: [holes.len][]u8 = undefined;
    for (&holes, &fences) |*hole, *fence| {
        hole.* = try local.alloc(u8, 3 * page_size);
        fence.* = try local.alloc(u8, 3 * page_size);
        fence.*[0] = 0x4d;
    }
    for (holes) |hole|
        local.free(hole);
    handle.flush();
    var direct: ?[]u8 = try local.alloc(u8, 15 * page_size);
    defer if (direct) |bytes| local.free(bytes);
    try std.testing.expect(heap.owner.pool.freeIndexActive());

    var slots: [span_size / stride]?[]u8 = @splat(null);
    defer for (slots) |slot| if (slot) |bytes| local.free(bytes);
    for (&slots, 0..) |*slot, index| {
        const bytes = try local.alloc(u8, stride);
        slot.* = bytes;
        @memset(bytes, @intCast(index));
    }
    const starter = page_supply.locate(heap.owner, slots[0].?).small;
    try std.testing.expectEqual(1, starter.page_count.load(.monotonic));
    try std.testing.expectEqual(@intFromPtr(heap.owner.data.ptr), @intFromPtr(starter.base));
    try std.testing.expectEqual(span_size, heap.owner.snapshot().small_span_bytes);
    for (&slots, 0..) |*slot, index| {
        const bytes = slot.*.?;
        try std.testing.expect(std.mem.allEqual(u8, bytes, @intCast(index)));
        foreign.free(bytes);
        slot.* = null;
    }
    for (fences) |fence| {
        try std.testing.expectEqual(@as(u8, 0x4d), fence[0]);
        local.free(fence);
    }
    local.free(direct.?);
    direct = null;
    try expectRecovered(heap.owner);
    try std.testing.expectEqual(0, heap.owner.compact_classes);
}

test "adjacent compact classes keep exact return ranges and recover" {
    const heap = try TestHeap.create(6 * pages_per_span, 2);
    defer heap.destroy();
    const handle = heap.owner.thread(0);
    const local = handle.allocator();
    var anchors: [4][]u8 = undefined;
    for (&anchors, [_]usize{ 32, 80, 160, 320 }) |*item, length| {
        item.* = try local.alloc(u8, length);
        item.*[0] = 7;
    }
    const first = try local.alloc(u8, 1024);
    const wide = try local.alignedAlloc(u8, .fromByteUnits(buffer_alignment), 8192);
    const second = try local.alloc(u8, 2048);
    const third = try local.alloc(u8, 2048);
    const first_span = page_supply.locate(heap.owner, first).small;
    const second_span = page_supply.locate(heap.owner, second).small;
    try std.testing.expectEqual(1, first_span.page_count.load(.monotonic));
    try std.testing.expectEqual(1, second_span.page_count.load(.monotonic));
    try std.testing.expectEqual(
        @intFromPtr(heap.owner.data.ptr) + heap.owner.data.len - 2 * buffer_alignment,
        @intFromPtr(wide.ptr),
    );
    try std.testing.expectEqual(@intFromPtr(first.ptr) + page_size, @intFromPtr(second.ptr));
    const live = heap.owner.snapshot();
    try std.testing.expectEqual(
        4 * span_size + 2 * page_size + 2 * buffer_alignment,
        live.live_span_bytes,
    );

    // The two ordinary short spans stay adjacent when the wide span uses the opposite edge.
    local.free(first);
    local.free(second);
    local.free(wide);
    heap.owner.thread(1).allocator().free(third);
    const pending = heap.owner.snapshot();
    try std.testing.expectEqual(page_size, pending.pending_span_bytes);
    try std.testing.expectEqual(2048, pending.pending_return_bytes);
    handle.flush();
    for (anchors) |item| {
        try std.testing.expectEqual(7, item[0]);
        local.free(item);
    }
    handle.flush();
    const recovered = heap.owner.snapshot();
    try std.testing.expectEqual(recovered.data_bytes, recovered.largest_free_run);
    try std.testing.expectEqual(0, handle.assigned_classes.load(.monotonic));
}

test "edge placement preserves the full slot count of the 8 KiB class" {
    const heap = try TestHeap.create(5 * pages_per_span + 2, 2);
    defer heap.destroy();
    const handle = heap.owner.thread(0);
    const local = handle.allocator();
    var anchors: [4]?[]u8 = @splat(null);
    defer for (anchors) |slot| if (slot) |bytes| local.free(bytes);
    for (
        &anchors,
        [_]usize{ 32, 80, 160, 320 },
    ) |*item, length| item.* = try local.alloc(u8, length);
    var before = try local.alloc(u8, 256);
    defer local.free(before);
    before[0] = 79;

    const alignment = comptime std.mem.Alignment.fromByteUnits(buffer_alignment);
    var held: [span_size / buffer_alignment]?[]align(buffer_alignment) u8 = @splat(null);
    defer for (held) |slot| if (slot) |bytes| local.free(bytes);
    for (&held, 0..) |*item, index| {
        item.* = try local.alignedAlloc(u8, alignment, buffer_alignment);
        @memset(item.*.?, @intCast(index));
    }
    try std.testing.expectError(
        error.OutOfMemory,
        local.alignedAlloc(u8, alignment, buffer_alignment),
    );
    const starter = page_supply.locate(heap.owner, held[0].?).small;
    const complement = page_supply.locate(heap.owner, held[2].?).small;
    try std.testing.expectEqual(2 * buffer_alignment, starter.byteSize());
    try std.testing.expect(starter != complement);
    try std.testing.expectEqual(span_size, starter.byteSize() + complement.byteSize());
    for (held, 0..) |item, index|
        try std.testing.expect(std.mem.allEqual(u8, item.?, @intCast(index)));

    const peer = heap.owner.thread(1).allocator();
    peer.free(held[1].?);
    held[1] = null;
    peer.free(held[held.len - 1].?);
    held[held.len - 1] = null;
    try std.testing.expectEqual(2 * buffer_alignment, heap.owner.snapshot().pending_return_bytes);
    local.free(held[0].?);
    held[0] = null;
    for (held[2 .. held.len - 1]) |*item| {
        local.free(item.*.?);
        item.* = null;
    }
    try std.testing.expectEqual(79, before[0]);
    local.free(before);
    before = before[0..0];
    for (&anchors) |*item| {
        local.free(item.*.?);
        item.* = null;
    }
    handle.flush();
    const recovered = heap.owner.snapshot();
    try std.testing.expectEqual(recovered.data_bytes, recovered.largest_free_run);
}

test "an exhausted compact span grows in place and accepts foreign returns" {
    const heap = try TestHeap.create(5 * pages_per_span + 1, 2);
    defer heap.destroy();
    const handle = heap.owner.thread(0);
    const local = handle.allocator();
    var anchors: [4]?[]u8 = @splat(null);
    defer for (anchors) |slot| if (slot) |bytes| local.free(bytes);
    for (
        &anchors,
        [_]usize{ 32, 80, 160, 320 },
    ) |*item, length| item.* = try local.alloc(u8, length);
    var before = try local.alloc(u8, 256);
    defer local.free(before);
    before[0] = 7;
    var held: [64]?[]u8 = @splat(null);
    defer for (held) |slot| if (slot) |bytes| local.free(bytes);
    for (held[0..4], 0..) |*item, index| {
        item.* = try local.alloc(u8, 1024);
        @memset(item.*.?, @intCast(index));
    }
    const span = page_supply.locate(heap.owner, held[0].?).small;
    try std.testing.expectEqual(1, span.page_count.load(.monotonic));
    try std.testing.expectEqual(page_size, @intFromPtr(span.base) % buffer_alignment);
    for (held[4..], 4..) |*item, index| {
        item.* = try local.alloc(u8, 1024);
        try std.testing.expectEqual(span, page_supply.locate(heap.owner, item.*.?).small);
        @memset(item.*.?, @intCast(index));
    }
    try std.testing.expectEqual(pages_per_span, span.page_count.load(.monotonic));
    try std.testing.expectError(error.OutOfMemory, local.alloc(u8, 1024));
    for (held, 0..) |item, index|
        try std.testing.expect(std.mem.allEqual(u8, item.?, @intCast(index)));
    const peer = heap.owner.thread(1).allocator();
    peer.free(held[0].?);
    held[0] = null;
    peer.free(held[63].?);
    held[63] = null;
    const waiting = heap.owner.snapshot();
    try std.testing.expectEqual(2048, waiting.pending_return_bytes);
    for (held[1..63]) |*item| {
        local.free(item.*.?);
        item.* = null;
    }
    try std.testing.expectEqual(7, before[0]);
    local.free(before);
    before = before[0..0];
    for (&anchors) |*item| {
        local.free(item.*.?);
        item.* = null;
    }
    handle.flush();
    const recovered = heap.owner.snapshot();
    try std.testing.expectEqual(recovered.data_bytes, recovered.largest_free_run);
}

test "an empty-span sweep crosses batches and preserves a live compact class" {
    const heap = try TestHeap.create(20 * pages_per_span, 2);
    defer heap.destroy();
    const handle = heap.owner.thread(0);
    const local = handle.allocator();
    const peer = heap.owner.thread(1).allocator();
    const sizes = [_]usize{ 32, 80, 160, 320, 640, 1024, 2048, 3072, 4096, 5120, 6144, 8192 };
    const survivor_index = 6;
    var held: [sizes.len][]u8 = undefined;
    for (&held, sizes, 0..) |*item, size, index| {
        item.* = try local.alloc(u8, size);
        @memset(item.*, @intCast(index + 1));
    }
    const survivor = held[survivor_index];
    const span = page_supply.locate(heap.owner, survivor).small;
    try std.testing.expect(span.byteSize() < span_size);
    for (held, 0..) |item, index| {
        if (index == survivor_index) continue;
        try std.testing.expect(std.mem.allEqual(u8, item, @intCast(index + 1)));
        if (index % 2 == 0) peer.free(item) else local.free(item);
    }
    try std.testing.expect(heap.owner.snapshot().pending_return_bytes != 0);
    handle.flush();
    const remaining = heap.owner.snapshot();
    try std.testing.expectEqual(1, handle.assigned_classes.load(.monotonic));
    try std.testing.expectEqual(1, heap.owner.compact_classes);
    try std.testing.expectEqual(0, remaining.cached_span_bytes);
    try std.testing.expectEqual(0, remaining.pending_return_bytes);
    try std.testing.expectEqual(span.byteSize(), remaining.live_span_bytes);
    try std.testing.expect(std.mem.allEqual(u8, survivor, survivor_index + 1));
    local.free(survivor);
    handle.flush();
    const recovered = heap.owner.snapshot();
    try std.testing.expectEqual(0, heap.owner.compact_classes);
    try std.testing.expectEqual(recovered.data_bytes, recovered.largest_free_run);
}

test "blocked growth obtains a complementary span and collects the final bitmap word" {
    const heap = try TestHeap.create(6 * pages_per_span, 2);
    defer heap.destroy();
    const handle = heap.owner.thread(0);
    const client = handle.allocator();
    var anchors: [4][]u8 = undefined;
    for (
        &anchors,
        [_]usize{ 32, 80, 160, 320 },
    ) |*slot, length| slot.* = try client.alloc(u8, length);
    var held: [span_size / 256][]u8 = undefined;
    held[0] = try client.alloc(u8, 256);
    const blocker = try client.alloc(u8, 2048);
    blocker[0] = 77;
    for (held[1..]) |*slot| slot.* = try client.alloc(u8, 256);
    const first = page_supply.locate(heap.owner, held[0]).small;
    const second = page_supply.locate(heap.owner, held[held.len - 1]).small;
    try std.testing.expect(first != second);
    try std.testing.expectEqual(span_size, first.byteSize() + second.byteSize());
    try std.testing.expectEqual(1, first.page_count.load(.monotonic));
    try std.testing.expectEqual(pages_per_span - 1, second.page_count.load(.monotonic));
    const last = held[held.len - 1];
    const peer = heap.owner.thread(1).allocator();
    peer.free(last);
    try std.testing.expectEqual(256, heap.owner.snapshot().pending_return_bytes);
    const reused = try client.alloc(u8, 256);
    try std.testing.expectEqual(last.ptr, reused.ptr);
    for (held) |slot|
        client.free(slot);
    try std.testing.expectEqual(77, blocker[0]);
    client.free(blocker);
    for (anchors) |slot|
        client.free(slot);
    handle.flush();
    const recovered = heap.owner.snapshot();
    try std.testing.expectEqual(recovered.data_bytes, recovered.largest_free_run);
}
