//! Bounded allocation and object recycling in caller-owned storage.
//!
//! Reserve backing during setup. Use SizeClassAllocator for mixed-size requests and assign a handle
//! to each worker. Choose FixedAllocator for a pool of one object size or BlockAllocator for a
//! mixed-size region with one metadata lock.
//!
//! Keep the initialized owner and backing at stable, disjoint addresses until callers and clients
//! retire. Distinct handles distribute contention. Copying a standard allocator value continues to
//! borrow the same owner and handle.
//!
//! Attach Demand when sizing a reservation from observed allocation lifetimes. ReturnStack
//! transfers ownership of linked objects between callers. Pre-touch writable unused backing during
//! loading to write each intersecting operating-system page while setting up the heap.

const std = @import("std");
const builtin = @import("builtin");
const InventoryGuard = @import("FixedAllocator/InventoryGuard.zig");
const return_stack = @import("return_stack.zig");

pub const SizeClassAllocator = @import("SizeClassAllocator.zig");
pub const BlockAllocator = @import("BlockAllocator.zig");
pub const Demand = @import("Demand.zig");

/// Compile-time object layout and free-list transfer policy.
pub const FixedOptions = struct {
    /// Power-of-two minimum alignment. Pointer alignment is always provided too.
    alignment: usize = @alignOf(usize),
    /// Positive maximum free-object batch stolen from a peer. Local returns stay cached without
    /// this limit. Unused-range stealing transfers half the range, rounded up.
    steal_batch_size: usize = 32,
};

/// Allocates fixed-size objects from caller-owned bytes using caller-assigned thread slots.
///
/// Use `FixedAllocator(size, options)` for bounded, individually reusable objects.
/// `init(buffer, thread_count)` places cache-line-separated thread records and object storage in
/// the caller's buffer. The caller manages the threads. Use one owner per buffer. The handles refer
/// to that owner by address. Keep the owner and backing in place until all calls finish and all
/// objects have been returned. `deinit` ends the backing borrow.
/// `requiredBytes(capacity, thread_count)` sizes an exact reservation aligned to
/// `buffer_alignment`. `plan(buffer, thread_count)` instead reports usable capacity and padding for
/// existing bytes without changing them. A zero-capacity pool still needs metadata and padding to
/// the first aligned object address. Every initialization refusal preserves the owner and supplied
/// bytes.
///
/// Each thread normally uses its own `thread(index)` handle. Its direct `alloc`/`free` and its
/// `std.mem.Allocator` share the same cache. An uncontended shard lock protects this short local
/// path. Initialization divides unused object storage evenly among the slots. Allocation pops a
/// local free list or advances that slot's bump pointer; freeing retains the object locally, with
/// no shared refill or cache-spill traffic. An exhausted slot checks global returns, then steals
/// free objects or a rounded-up half of a peer's unused range. All capacity remains recoverable
/// when callers are quiescent. Stealers skip empty peers using an atomic availability hint. A
/// stealer tries the guard of a peer with possible inventory and checks the exact inventory after
/// acquiring it. A successful donor is tried first on the next steal. On a miss, the scan starts at
/// the next slot after the requester and wraps around, which may revisit the preferred donor. Local
/// hits skip this search. Skipping busy peers prevents lock-order deadlock during simultaneous
/// steals. A caller sharing a local handle can wait for that handle's guard.
///
/// Objects may be freed through any handle of the same pool. Sharing a handle is safe but
/// introduces contention; assignment and thread lifetimes remain the application's responsibility.
/// `pool.free` publishes a cross-thread return without using a thread cache. Shared returns use one
/// head with one slot, two with two slots and four with three or more, reducing producer contention
/// without enlarging thread records. `thread.flush` optionally publishes an idle slot's free list
/// through that shared inventory. Local returns and stolen batches have a cached tail, so
/// publication is constant-time. A chain acquired from global returns has no known tail and is
/// walked outside the guard. Unused ranges remain stealable. An exhausted slot checks every active
/// return head. Concurrent exhaustion is an observation across inventories, not one atomic
/// snapshot; an allocation can fail while a racing free or another allocation is in progress,
/// including when the remaining free objects are protected by a busy victim guard.
///
/// The Allocator adapter accepts lengths up to `size` and alignments up to the pool's effective
/// alignment; every nonempty request consumes one whole slot. Resize/remap within that bound
/// succeeds in place. Larger/overaligned requests fail without heap fallback. Freeing requires the
/// allocation's base address exactly once, after its final use. Free-list links overwrite only
/// freed objects. Small objects therefore occupy at least one pointer, and slot stride includes
/// alignment rounding. An allocation requiring zero bytes bypasses the pool. A resize that keeps
/// the byte length at zero also uses no slot. A sentinel adds one element to the requested storage,
/// so an empty sentinel slice of nonzero-sized elements still consumes a slot. Resizing or
/// remapping a live allocation to zero elements releases its slot through Zig's standard interface.
///
/// ```zig
/// const std = @import("std");
/// const baalloc = @import("baalloc");
/// const Item = struct { value: u64, next: ?*@This() };
/// const Items = baalloc.FixedAllocator(@sizeOf(Item), .{ .alignment = @alignOf(Item) });
///
/// fn use(buffer: []u8, thread_count: usize) !void {
///     var items: Items = undefined;
///     try items.init(buffer, thread_count);
///     defer items.deinit(); // All callers and objects finish before this boundary.
///     const local = items.thread(0); // Give other callers distinct indices.
///     const allocator = local.allocator();
///     const item = try allocator.create(Item);
///     defer allocator.destroy(item);
///     item.* = .{ .value = 42, .next = null };
///     const bytes = local.alloc() orelse return error.OutOfMemory;
///     defer local.free(bytes);
///     bytes[0] = 7;
/// }
/// ```
///
/// Choose `requiredBytes` when the desired simultaneous object count is known. Choose `plan` when
/// the application already has a byte region and needs to know how much fits. The plan includes
/// thread metadata and alignment padding, rather than treating every byte as payload. Its offsets
/// describe a future layout; planning writes nothing and reserves no objects. Use the same complete
/// buffer and thread count when initializing.
///
/// This helper obtains one exact aligned reservation during initialization and constructs the pool
/// directly at its final address. Both allocations belong to the supplied allocator. Reserve the
/// owner before its backing so cleanup releases them in reverse construction order.
///
/// ```zig
/// const std = @import("std");
/// const baalloc = @import("baalloc");
/// pub const Item = struct { value: u64 };
/// pub const Items = baalloc.FixedAllocator(@sizeOf(Item), .{ .alignment = @alignOf(Item) });
/// pub const ReservedItems = struct {
///     storage: Items,
///     backing: []align(Items.buffer_alignment) u8,
/// };
///
/// pub fn createReservedItems(
///     allocator: std.mem.Allocator,
///     capacity: usize,
///     thread_count: usize,
/// ) !*ReservedItems {
///     const byte_count = try Items.requiredBytes(capacity, thread_count);
///     const owner = try allocator.create(ReservedItems);
///     errdefer allocator.destroy(owner);
///     const backing = try allocator.alignedAlloc(
///         u8,
///         .fromByteUnits(Items.buffer_alignment),
///         byte_count,
///     );
///     errdefer allocator.free(backing);
///     owner.backing = backing;
///     try owner.storage.init(backing, thread_count);
///     return owner;
/// }
///
/// pub fn usableItemCapacity(backing: []u8, thread_count: usize) !usize {
///     return (try Items.plan(backing, thread_count)).capacity;
/// }
///
/// pub fn destroyReservedItems(allocator: std.mem.Allocator, owner: *ReservedItems) void {
///     owner.storage.deinit();
///     allocator.free(owner.backing);
///     allocator.destroy(owner);
/// }
/// ```
///
/// After creation, `owner.storage.thread(index).allocator()` supplies an object allocator; every
/// index is below the configured thread count. Return every object and stop all users before
/// `destroyReservedItems`, using the same construction allocator. `deinit` alone ends the pool
/// borrow and frees neither owner nor backing. A zero-capacity reservation still owns thread
/// metadata and refuses object allocation. More thread slots are useful only when callers need
/// them; the pool never creates corresponding operating-system threads. Unaligned existing backing
/// can lose leading bytes, and a copied plan does not keep the buffer alive. Complete reservation
/// size and object payload size are separate quantities.
pub fn FixedAllocator(comptime size: usize, comptime options: FixedOptions) type {
    if (size == 0) @compileError("pool object size must be positive");
    if (options.alignment == 0 or !std.math.isPowerOfTwo(
        options.alignment,
    )) @compileError("pool object alignment must be a power of two");
    if (options.steal_batch_size == 0) @compileError("pool steal batch size must be positive");

    return struct {
        const Self = @This();
        const Node = struct { next: ?*@This() };
        const safety = builtin.mode == .debug or builtin.mode == .safe;
        // x86_64 uses compact 64-byte records. The compiler's larger estimate also covers
        // adjacent-line prefetching; widening each record increases metadata and burst cost. Other
        // targets use its cache-line estimate, which may exceed 64 bytes.
        const cache_alignment = if (builtin.cpu.arch == .x86_64) 64 else @max(
            64,
            std.atomic.cache_line,
        );
        const Returns = struct { stack: ReturnStack(Node, "next") align(cache_alignment) = .{} };

        /// Maximum bytes served by one allocation.
        pub const object_size = size;
        /// Alignment actually provided by every object.
        pub const object_alignment: usize = @max(options.alignment, @alignOf(Node));
        /// Bytes occupied by each reusable slot, including link and alignment padding.
        pub const object_stride: usize = (std.math.add(
            usize,
            @max(size, @sizeOf(Node)),
            object_alignment - 1,
        ) catch @compileError(
            "pool object stride overflows usize",
        )) & ~@as(usize, object_alignment - 1);
        /// Backing alignment required for `requiredBytes` to be an exact reservation.
        pub const buffer_alignment: usize = @max(cache_alignment, object_alignment);
        /// One complete object's borrowed storage.
        pub const Object = *align(object_alignment) [size]u8;

        /// Copied layout of the supplied buffer, including metadata and object slots.
        /// Leading/trailing padding stays unused. Offsets borrow no buffer and do not reserve
        /// objects; initialize with the same still-live region to realize this layout.
        pub const Layout = struct {
            /// Number of caller-assigned thread slots.
            thread_count: usize,
            /// Maximum simultaneously allocated objects after accounting for metadata.
            capacity: usize,
            /// Byte offset of the first thread record in the supplied buffer.
            thread_offset: usize,
            /// Byte offset of the first object slot in the supplied buffer.
            object_offset: usize,
            /// End of the metadata/object region, relative to the supplied buffer.
            used_bytes: usize,
        };

        /// The handle count must be positive and size calculations must fit usize.
        pub const SizeError = error{ InvalidThreadCount, SizeOverflow };
        /// Sizing refusals plus insufficient backing for metadata and alignment padding.
        pub const LayoutError = SizeError || error{BufferTooSmall};
        /// Layout or owner overlap refusals, detected before any setup writes.
        pub const InitError = LayoutError || error{OverlappingOwner};

        /// Cache-line-separated allocation handle. Obtain it with `thread`; do not edit, copy or
        /// construct its implementation fields. Any caller may use a handle, though distinct slots
        /// avoid contention. Objects belong to the common pool.
        pub const Thread = struct {
            // Group the availability byte with the guard. Zig may reorder separate fields by
            // alignment, putting a standalone byte after the pointer fields and doubling an x86_64
            // slot even when it is declared beside the guard.
            guard: InventoryGuard align(cache_alignment) = .{},
            owner: *Self,
            index: usize,
            head: ?*Node = null,
            // Address bounds of this handle's unused object range. Its free list is separate.
            unused_begin: usize,
            unused_end: usize,
            // Cached terminal node when known. A nonempty list with no cached tail came from a
            // detached global chain; flush discovers its tail before publication. Empty lists
            // ignore this pointer, which may now refer to an allocated object.
            tail: ?*Node = null,
            // Last successful donor, protected by our guard. This is a search hint; the victim's
            // guard acquires its inventory. Local hits never touch it.
            last_donor: usize,

            /// Allocates one complete object, or observes no available inventory. The borrowed
            /// bytes are uninitialized. Local hits need only this slot's lock. Busy stealing
            /// victims are skipped; a concurrent failure can require retry.
            pub fn alloc(self: *Thread) ?Object {
                self.guard.lock();
                if (self.head) |first| {
                    @branchHint(.likely);
                    self.head = first.next;
                    if (self.head == null and self.unused_begin == self.unused_end) {
                        self.guard.may_have_inventory.store(false, .monotonic);
                    }
                    self.guard.unlock();
                    // Allocated bytes are uninitialized; there is no need to clear the old link
                    // once this node is privately owned.
                    return @ptrCast(@alignCast(first));
                }
                if (self.unused_begin != self.unused_end) {
                    @branchHint(.likely);
                    const address = self.unused_begin;
                    self.unused_begin += object_stride;
                    if (self.unused_begin == self.unused_end) {
                        self.guard.may_have_inventory.store(false, .monotonic);
                    }
                    self.guard.unlock();
                    return @ptrFromInt(address);
                }
                return self.allocSlow();
            }

            // Enter with our local guard held and no local inventory. Global returns use an atomic
            // detach; peer guards are only tried, never waited for while holding our own guard. No
            // handoff can race a shared handle.
            noinline fn allocSlow(self: *Thread) ?Object {
                defer self.guard.unlock();
                std.debug.assert(self.head == null and self.unused_begin == self.unused_end);
                const owner = self.owner;
                var shard = self.index & owner.return_mask;
                for (0..owner.return_mask + 1) |_| {
                    const returned = &owner.returned[shard].stack;
                    if (returned.head.load(.monotonic) != null) {
                        if (returned.detach()) |first| {
                            self.head = first.next;
                            self.tail = null;
                            if (self.head != null) {
                                self.guard.may_have_inventory.store(true, .monotonic);
                            }
                            return @ptrCast(@alignCast(first));
                        }
                    }
                    shard = (shard + 1) & owner.return_mask;
                }
                const donor = self.last_donor;
                if (donor != self.index) {
                    if (self.stealFrom(&owner.threads[donor])) |object| return object;
                }
                // Contiguous scans avoid a division per victim. The local slot is already locked
                // and empty, so omit it from the search.
                inline for (.{
                    owner.threads[self.index + 1 ..],
                    owner.threads[0..self.index],
                }) |victims| {
                    for (victims) |*victim| {
                        if (self.stealFrom(victim)) |object| {
                            self.last_donor = victim.index;
                            return object;
                        }
                    }
                }
                return null;
            }

            /// Returns an object allocated by any handle of this pool, after its last use. Retains
            /// it in this slot's free list, without shared publication or a cache cap.
            pub fn free(self: *Thread, object: Object) void {
                const node = self.owner.asNode(object);
                self.guard.lock();
                node.next = self.head;
                if (self.head == null) {
                    self.tail = node;
                    if (self.unused_begin == self.unused_end) {
                        self.guard.may_have_inventory.store(true, .monotonic);
                    }
                }
                self.head = node;
                self.guard.unlock();
            }

            /// Publishes this slot's free list globally. Local returns and stolen batches have a
            /// known tail, making this constant-time. A detached global chain with an unknown tail
            /// is walked outside the guard. Optional when going idle: free lists and unused ranges
            /// are also recoverable by stealing.
            pub fn flush(self: *Thread) void {
                self.guard.lock();
                const first = self.head orelse {
                    self.guard.unlock();
                    return;
                };
                const tail = self.tail;
                self.head = null;
                if (self.unused_begin == self.unused_end) {
                    self.guard.may_have_inventory.store(false, .monotonic);
                }
                self.guard.unlock();
                const last = tail orelse blk: {
                    var node = first;
                    while (node.next) |next| node = next;
                    break :blk node;
                };
                self.returns().pushBatch(first, last);
            }

            fn returns(self: *Thread) *ReturnStack(Node, "next") {
                return &self.owner.returned[self.index & self.owner.return_mask].stack;
            }

            fn stealFrom(self: *Thread, victim: *Thread) ?Object {
                // This is only an empty hint. Recheck exact inventory under guard; a concurrent
                // free after the probe may need another allocation attempt.
                if (!victim.guard.may_have_inventory.load(.monotonic)) return null;
                if (!victim.guard.tryLock()) return null;
                defer victim.guard.unlock();
                if (victim.head) |first| {
                    var last = first;
                    var remaining = options.steal_batch_size - 1;
                    while (remaining != 0) : (remaining -= 1) last = last.next orelse break;
                    victim.head = last.next;
                    last.next = null;
                    if (victim.head == null and victim.unused_begin == victim.unused_end) {
                        victim.guard.may_have_inventory.store(false, .monotonic);
                    }
                    self.head = first.next;
                    self.tail = last;
                    if (self.head != null) {
                        self.guard.may_have_inventory.store(true, .monotonic);
                    }
                    return @ptrCast(@alignCast(first));
                }
                const available = (victim.unused_end - victim.unused_begin) / object_stride;
                if (available == 0) return null;
                // A contiguous half-range needs no intrusive links or object writes. The victim
                // keeps the remaining slots, if any.
                const count = available / 2 + available % 2;
                const address = victim.unused_begin;
                self.unused_begin = address + object_stride;
                self.unused_end = address + count * object_stride;
                victim.unused_begin = self.unused_end;
                if (victim.unused_begin == victim.unused_end) {
                    victim.guard.may_have_inventory.store(false, .monotonic);
                }
                if (self.unused_begin != self.unused_end) {
                    self.guard.may_have_inventory.store(true, .monotonic);
                }
                return @ptrFromInt(address);
            }

            /// Returns a standard allocator using this handle's local cache and stealing. Nonempty
            /// requests consume one slot; length/alignment refusals preserve it. The handle, pool
            /// and backing must outlive all allocator calls and objects.
            pub fn allocator(self: *Thread) std.mem.Allocator {
                return .{
                    .ptr = self,
                    .vtable = &.{
                        .alloc = rawAlloc,
                        .resize = rawResize,
                        .remap = rawRemap,
                        .free = rawFree,
                    },
                };
            }

            fn rawAlloc(
                context: *anyopaque,
                len: usize,
                alignment: std.mem.Alignment,
                _: usize,
            ) ?[*]u8 {
                if (len > size or alignment.toByteUnits() > object_alignment) return null;
                const self: *Thread = @ptrCast(@alignCast(context));
                return @ptrCast(self.alloc() orelse return null);
            }

            fn rawResize(
                context: *anyopaque,
                memory: []u8,
                alignment: std.mem.Alignment,
                new_len: usize,
                _: usize,
            ) bool {
                const self: *Thread = @ptrCast(@alignCast(context));
                // Zig can resize a nonempty slice of zero-sized elements without a backing slot.
                if (safety and memory.len != 0) {
                    std.debug.assert(
                        memory.len <= size and alignment.toByteUnits() <= object_alignment,
                    );
                    _ = self.owner.asNode(@ptrCast(@alignCast(memory.ptr)));
                }
                return new_len <= size;
            }

            fn rawRemap(
                context: *anyopaque,
                memory: []u8,
                alignment: std.mem.Alignment,
                new_len: usize,
                ret_addr: usize,
            ) ?[*]u8 {
                if (!rawResize(context, memory, alignment, new_len, ret_addr)) return null;
                return memory.ptr;
            }

            fn rawFree(
                context: *anyopaque,
                memory: []u8,
                alignment: std.mem.Alignment,
                _: usize,
            ) void {
                const self: *Thread = @ptrCast(@alignCast(context));
                std.debug.assert(
                    memory.len <= size and alignment.toByteUnits() <= object_alignment,
                );
                self.free(@ptrCast(@alignCast(memory.ptr)));
            }
        };

        layout: Layout,
        threads: []Thread,
        objects: []align(object_alignment) u8,
        return_mask: usize,
        // Bounded owner metadata; no extra bytes are taken from object backing.
        returned: [4]Returns = @splat(.{}),

        /// Computes an exact reservation for a `buffer_alignment`-aligned buffer. Unaligned backing
        /// may require up to `buffer_alignment - 1` extra bytes. Zero capacity still reserves
        /// metadata and padding to the object alignment. Counts the complete backing, not only
        /// payload bytes; creates no storage/threads.
        pub fn requiredBytes(capacity: usize, thread_count: usize) SizeError!usize {
            if (thread_count == 0) return error.InvalidThreadCount;
            const metadata = std.math.mul(
                usize,
                @sizeOf(Thread),
                thread_count,
            ) catch return error.SizeOverflow;
            const object_offset = try aligned(metadata, object_alignment);
            const bytes = std.math.mul(
                usize,
                object_stride,
                capacity,
            ) catch return error.SizeOverflow;
            return std.math.add(usize, object_offset, bytes) catch return error.SizeOverflow;
        }

        /// Validates the actual buffer address/length without writing or acquiring memory. Zero
        /// capacity is valid once metadata and padding to the object alignment fit. Returns copied
        /// offsets/capacity for this exact address/length/thread count. Do not apply a plan to a
        /// different slice; init computes its own actual layout.
        pub fn plan(buffer: []u8, thread_count: usize) LayoutError!Layout {
            if (thread_count == 0) return error.InvalidThreadCount;
            const start = @intFromPtr(buffer.ptr);
            const end = std.math.add(usize, start, buffer.len) catch return error.SizeOverflow;
            const thread_start = try aligned(start, @alignOf(Thread));
            const metadata = std.math.mul(
                usize,
                @sizeOf(Thread),
                thread_count,
            ) catch return error.SizeOverflow;
            const thread_end = std.math.add(
                usize,
                thread_start,
                metadata,
            ) catch return error.SizeOverflow;
            const object_start = try aligned(thread_end, object_alignment);
            if (object_start > end) return error.BufferTooSmall;
            const capacity = (end - object_start) / object_stride;
            return .{
                .thread_count = thread_count,
                .capacity = capacity,
                .thread_offset = thread_start - start,
                .object_offset = object_start - start,
                .used_bytes = object_start - start + capacity * object_stride,
            };
        }

        /// Constructs the owner at its final address and borrows the buffer. Thread records and
        /// evenly divided unused ranges live in the buffer. Its only owner is `self`, and its bytes
        /// must be disjoint from that owner. Copying an initialized owner leaves handle references
        /// pointing to the original. Failure preserves both the owner and buffer. Before
        /// reinitializing, stop every previous caller and return every allocation.
        pub fn init(self: *Self, buffer: []u8, thread_count: usize) InitError!void {
            const layout = try plan(buffer, thread_count);
            const start = @intFromPtr(buffer.ptr);
            const owner_start = @intFromPtr(self);
            const owner_end = std.math.add(
                usize,
                owner_start,
                @sizeOf(Self),
            ) catch return error.SizeOverflow;
            if (start < owner_end and owner_start < start + buffer.len)
                return error.OverlappingOwner;
            const records: [*]Thread = @ptrCast(@alignCast(buffer.ptr + layout.thread_offset));
            self.* = .{
                .layout = layout,
                .threads = records[0..thread_count],
                .objects = @alignCast(buffer[layout.object_offset..layout.used_bytes]),
                .return_mask = if (thread_count >= 3) 3 else thread_count - 1,
            };
            const share = layout.capacity / thread_count;
            const extra = layout.capacity % thread_count;
            var address = @intFromPtr(self.objects.ptr);
            for (self.threads, 0..) |*record, index| {
                const count = share + @intFromBool(index < extra);
                const end = address + count * object_stride;
                record.* = .{
                    .owner = self,
                    .index = index,
                    .unused_begin = address,
                    .unused_end = end,
                    .guard = .{ .may_have_inventory = .init(count != 0) },
                    .last_donor = index,
                };
                address = end;
            }
        }

        /// Ends the backing borrow. Stop callers and return every allocation before calling.
        pub fn deinit(self: *Self) void {
            self.* = undefined;
        }

        /// Gets a retained handle; `index` must be less than the configured thread count. Assign
        /// distinct indices to concurrent callers to keep common operations local.
        pub fn thread(self: *Self, index: usize) *Thread {
            return &self.threads[index];
        }

        /// Publishes a valid object from any OS thread without using a thread cache. The caller
        /// must retire all uses before returning it, and never access it afterward.
        pub fn free(self: *Self, object: Object) void {
            const node = self.asNode(object);
            // Removing the stride's power-of-two factor leaves an odd step between slots,
            // distributing consecutive slots over all heads. Single-head pools skip routing; others
            // need no division/base load.
            const shard = if (self.return_mask == 0) 0 else (@intFromPtr(
                object,
            ) >> @intCast(@ctz(object_stride))) & self.return_mask;
            self.returned[shard].stack.push(node);
        }

        fn asNode(self: *Self, object: Object) *Node {
            if (safety) {
                const address = @intFromPtr(object);
                const start = @intFromPtr(self.objects.ptr);
                std.debug.assert(address >= start and address - start < self.objects.len);
                std.debug.assert((address - start) % object_stride == 0);
            }
            return @ptrCast(object);
        }

        fn aligned(value: usize, alignment: usize) error{SizeOverflow}!usize {
            const sum = std.math.add(usize, value, alignment - 1) catch return error.SizeOverflow;
            return sum & ~(alignment - 1);
        }
    };
}

/// An atomic intrusive return list. `T` must have a `?*T` field named by `link`. Copying an
/// initialized list duplicates ownership of the published nodes.
///
/// Use ReturnStack when objects already contain a link field and must be returned for reuse, such
/// as pooled objects retired on another thread. "Intrusive" means that link lives inside the object
/// rather than in separately allocated queue storage. A producer owns a node or linked chain,
/// publishes it, then stops accessing it. Detach atomically removes the current chain and transfers
/// it to the consumer; no producer retains a borrow of those nodes. Consumers may reuse detached
/// nodes immediately.
///
/// This is a stack of publication batches: a new chain precedes older chains, while its internal
/// order is preserved. It has no FIFO/event-order promise, capacity counter or per-node removal.
/// Concurrent consumers detach disjoint batches and must each manage their own chain. The list
/// creates no threads, owns no storage and has no deinit. Keep the owner alive until all calls stop
/// and its retained batches are drained. Nodes stay alive while published. After detaching, a
/// consumer can reuse or free its nodes once their own uses finish, even while other callers use
/// the owner.
///
/// Publishers compare an observed head address but never read through it, so recycled head
/// addresses are safe. Publication releases earlier node writes; detach acquires them. A consumer
/// traversing a batch must save each link before reusing that node's bytes.
///
/// ```zig
/// const baalloc = @import("baalloc");
/// pub const Node = struct { next: ?*@This() = null, value: u64 = 0 };
/// pub const Returns = baalloc.ReturnStack(Node, "next");
///
/// pub fn returnPair(returns: *Returns, first: *Node, last: *Node) void {
///     first.next = last;
///     returns.pushBatch(first, last);
/// }
///
/// pub fn takeReturned(returns: *Returns) ?*Node {
///     const batch = returns.detach();
///     var current = batch;
///     while (current) |node| : (current = node.next) node.value = 0;
///     return batch;
/// }
/// ```
///
/// Initialize Returns with `.{}` at its final address. The pair helper requires two distinct,
/// exclusively owned nodes, each outside any published/detached chain another caller is using. Once
/// returned, their storage stays alive and inaccessible to the producer until detached.
/// `takeReturned` resets values and hands the linked chain to its caller for reuse or destruction.
/// Publishing an already published node or a cyclic chain violates ownership.
pub fn ReturnStack(comptime T: type, comptime link: []const u8) type {
    if (@FieldType(T, link) != ?*T) @compileError("return-list link must have type ?*T");
    return struct {
        const Self = @This();

        /// Atomic publication head; use push/pushBatch/detach rather than editing directly.
        head: std.atomic.Value(?*T) align(return_stack.default_head_alignment) = .init(null),

        /// Transfers one exclusively owned node to the list. Do not access it afterward.
        pub fn push(self: *Self, node: *T) void {
            self.pushBatch(node, node);
        }

        /// Transfers a nonempty, exclusively owned chain ending at `last`. Only the last node's
        /// link changes; earlier links must form that exact chain. The chain must be acyclic with
        /// every node unique and alive. first and last can be the same for one node. The previous
        /// last link is overwritten; no node in the chain may be read or changed until a consumer
        /// detaches its batch.
        pub fn pushBatch(self: *Self, first: *T, last: *T) void {
            return_stack.publish(T, link, &self.head, first, last, self.head.load(.monotonic));
        }

        /// Acquires and removes the complete current chain, or returns null. The caller exclusively
        /// owns the detached nodes and may reuse their bytes. Save each next link before
        /// reuse/free. A null result describes this instant; producers can publish more afterward.
        /// Returns the whole chain, not one node.
        pub fn detach(self: *Self) ?*T {
            return self.head.swap(null, .acquire);
        }
    };
}

/// Stores a zero byte in each operating-system page intersecting `backing`. Call during setup with
/// exclusive access to writable, unused storage. The slice may be unaligned. An empty slice returns
/// immediately. The operating system manages later residency.
pub fn preTouchBacking(backing: []u8) void {
    if (backing.len == 0) return;
    const page_size = std.heap.pageSize();
    const first: *volatile u8 = &backing[0];
    first.* = 0;
    var offset = page_size - @intFromPtr(backing.ptr) % page_size;
    while (offset < backing.len) : (offset +|= page_size) {
        const byte: *volatile u8 = &backing[offset];
        byte.* = 0;
    }
}

test "pre-touch writes one byte in each intersected page and preserves other bytes" {
    const page_size = std.heap.pageSize();
    const storage = try std.testing.allocator.alloc(u8, 3 * page_size);
    defer std.testing.allocator.free(storage);
    const boundary = page_size - @intFromPtr(storage.ptr) % page_size;
    const next_boundary = boundary + page_size;
    const cases = [_]struct {
        start: usize,
        end: usize,
        touched: []const usize,
    }{
        .{ .start = 0, .end = 0, .touched = &.{} },
        .{ .start = boundary, .end = next_boundary, .touched = &.{boundary} },
        .{ .start = boundary + 1, .end = next_boundary, .touched = &.{boundary + 1} },
        .{
            .start = boundary - 1,
            .end = next_boundary + 1,
            .touched = &.{ boundary - 1, boundary, next_boundary },
        },
    };
    for (cases) |case| {
        @memset(storage, 0xa5);
        preTouchBacking(storage[case.start..case.end]);
        for (storage, 0..) |byte, index| {
            const touched = std.mem.findScalar(usize, case.touched, index) != null;
            const expected: u8 = if (touched) 0 else 0xa5;
            try std.testing.expectEqual(expected, byte);
        }
    }
}

test {
    _ = SizeClassAllocator;
    _ = @import("FixedAllocator/tests.zig");
    _ = BlockAllocator;
    _ = Demand;
    _ = return_stack;
}
