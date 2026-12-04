# Storage, inventory and ownership

Baalloc serves allocation lifetimes from a reservation chosen by the caller.
Objects can be released independently and reused without obtaining new backing.
This makes exhaustion an application decision: size a reservation, divide work
among owners, defer work or handle an allocation error. No allocator falls
back to a heap when its reservation cannot serve a request.

The concurrent design keeps inventory near its callers and divides shared
traffic. `FixedAllocator` supplies this design for one compile-time object size.
`BlockAllocator` supplies a separate mixed-size region with one metadata lock.
Choose the owner whose allocation and synchronization contracts fit the work.

- [Fixed-object allocator](#fixed-object-per-thread-inventory) ·
  [Fixed backing](#reserving-fixed-backing)
- [Block allocator](#mixed-size-blocks) ·
  [Demand](#optional-demand-observations)

## Fixed-object per-thread inventory

`FixedAllocator(size, options)` creates a concrete allocator type. Initialize
its owner with backing and a positive thread-slot count, then assign each
concurrent caller a distinct `thread(index)` handle. A handle is storage state
assigned by the application; it is not an operating-system thread or automatic
language-TLS registration. Several callers may share one handle safely, but
then they share its lock as well.

Initialization divides the unused object range evenly among the handles. A
handle holds both a free list of returned objects and an unused address range.
Its allocation proceeds through these sources:

1. Pop a local free object or advance the unused range. A short guard protects
   this handle's inventory. A local free stays in that inventory without a
   cache-size cap or an automatic spill to shared storage.
2. If local storage is exhausted, acquire a chain from the owner's shared
   return heads. Every active head is checked.
3. If no shared return is acquired, try peer inventory. Steal a bounded free-list
   batch or half of a peer's remaining unused range. Skip a busy peer instead of
   waiting for its guard.

Peer availability is an advisory atomic hint, checked before attempting a
guard. An acquired guard protects the exact inventory check and transfer. The
last successful donor is tried first on the next steal. After a miss the search
starts at the next handle after the requester and can revisit the preferred donor.
Local hits bypass this search.

Distinct handles put ordinary local operations under different guards. Shared
returns divide publisher traffic among one head with one slot, two with two
slots, or four with three or more slots. Peer transfer attempts never wait for
a second guard, preventing a cycle between callers that steal simultaneously.
The local guard can wait, so FixedAllocator is not a lock-free allocator.
Actual contention depends on handle assignment and the workload.

### Returning and publishing inventory

Return an object through any handle of the same owner, or through `owner.free`.
A handle's `free` retains the object locally. `owner.free` publishes it to shared
returns without borrowing a handle. It is useful when cleanup happens on a
thread without an assigned handle.

`handle.flush()` publishes that handle's free list for other handles to acquire;
it does not discard or return backing. Unused ranges remain available to peer
stealing. Locally returned and stolen lists cache their terminal node, allowing
constant-time publication. A detached shared chain has no cached tail; flush
finds it outside the handle guard before publishing.

Refusal is an observation across inventories. A peer can be busy, or a free and
allocation can race with the search, so refusal does not prove that every object
is live. Give independent callers distinct handles and handle allocation failure
according to the application's work policy. Once all callers are quiescent, the
complete free capacity remains recoverable through one handle.

### Reserving fixed backing

`Objects.requiredBytes(capacity, thread_count)` includes thread records,
alignment padding and object slots for the selected type. Allocate at least that
many bytes aligned to `Objects.buffer_alignment`. The small allocator owner is
separate; its own bytes are not included in that reservation.

`Objects.plan(existing_bytes, thread_count)` reports the usable capacity,
metadata/object offsets and used extent of existing backing without changing
it. Unaligned backing can lose leading bytes. Planning does not reserve or keep
the bytes alive. `init` borrows the supplied bytes; every initialization refusal
leaves both owner and backing unchanged. Invalid slot counts, insufficient
metadata space and overflowing sizes have distinct initialization errors.

The fixed type exposes three different object quantities:

| Value | Meaning |
| --- | --- |
| `object_size` | Maximum nonempty requested length |
| `object_alignment` | Effective allocation alignment, at least pointer alignment |
| `object_stride` | Backing occupied by each slot, including minimum link space and alignment rounding |

Even a small object needs room for a free-list link after release. A zero-object
reservation still needs thread metadata and padding; it refuses object
allocation. For a fixed requested capacity, more thread slots require more
backing. Use the sizing API instead of repeating its layout arithmetic.

Keep the fixed owner at its final address before `init`, and keep the owner,
nonoverlapping backing and thread records there until all operations and object
uses finish. A standard adapter borrows its handle; copying the adapter does not
create an independent owner. Return all objects and stop users before `deinit`,
then release backing using the allocator that originally obtained it.

### Direct calls and the fixed adapter

`handle.alloc()` returns an optional `Objects.Object`, a pointer to one aligned
object-sized byte array. `handle.free(object)` releases that allocation.
`handle.allocator()` exposes the same inventory through `std.mem.Allocator`,
including typed `create`/`destroy`, slices and in-place resize/remap.

Every nonempty adapter allocation consumes one slot. Its length must fit
`object_size`, and its alignment must fit `object_alignment`. A supported resize
or remap keeps the same address; an unsupported request is refused without
changing the old allocation. Respect the standard allocator's slice-length
contract after a successful resize. A free needs the allocation's base address
exactly once, after its final use.

A zero-byte allocation consumes no slot. A typed resize of a nonempty
slice of zero-sized elements can still call the provider with zero bytes.
A sentinel adds an element to a slice's storage, so even an empty sentinel slice
can need a slot. Standard resize/remap to zero releases the old allocation.
The [objects example](../examples/objects.zig) uses direct and typed calls on one
handle; they do not create separate capacities.

## Mixed-size blocks

`BlockAllocator.init(bytes)` borrows a fixed region and discards unaligned edges.
Place the returned owner at its final address before taking `allocator()`. A
region too small for one block has zero capacity and refuses nonempty requests.

Each live allocation occupies a block with metadata, alignment padding and
payload. The free list searches for a close fit, retaining the first candidate
on a tie and stopping when a remaining suffix is too small to reuse. Larger
suffixes split into free blocks. Physical boundary tags let adjacent released
blocks coalesce. Resize/remap can shrink or consume an immediately following
free block without moving the payload. Fragmented free bytes cannot satisfy a
request until a sufficiently large contiguous hole exists.

All metadata operations use one lock, including `stats()`. Sharing this owner is
thread-safe, with that serialization cost. `Stats.capacity` includes usable
backing metadata; `free_bytes` and `largest_free_block` describe whole free
blocks before allocation headers and alignment. A statistics read reserves
nothing and can become stale before another allocation.

Requested bytes count payload; charged bytes count actual occupied block extent.
A suffix too small to split remains charged to the live allocation. These live
counters exclude free inventory and do not measure retained reservation or RSS.
After all callers and allocations retire, `reset()` rebuilds the free region
without releasing backing. BlockAllocator has no `deinit`; ending its borrow
and releasing its backing belong to the caller.

## Optional demand observations

Set a block region's `demand` before use or between phases with every caller
stopped and every allocation returned. The observer records requests, refusals,
live storage and peaks. The observer owns no backing.
Its synchronization adds cost, so observe capacity requirements separately from
ordinary allocator timing. The [blocks example](../examples/blocks.zig) reads a
copied report after allocations retire.

Demand can also receive explicit provider reports. Report each allocation,
release and resize exactly once, using the provider's actual charged bytes; a
direct FixedAllocator caller can report `object_stride` as its charge. Do not
manually report an operation already observed by an attached provider. Keep the
observer alive through every participating allocation's final release.

Size buckets count allocation attempts; their live peaks also follow successful
resizes between buckets. Cumulative event counters saturate rather than wrap.
Each read is synchronized, but several bucket reads do not form one atomic
snapshot; quiesce providers when a complete report is required. An observed
charged-byte peak neither includes unused reservation nor guarantees future
success for an unseen workload or fragmented region.

## Independent batch ownership transfer

`ReturnStack(T, link)` transfers objects that already contain a nullable `*T`
link field. That intrusive link avoids allocating a separate queue node. A
producer owns a node or an acyclic chain, publishes it, then stops accessing it.
`detach()` atomically takes the entire current chain and gives the consumer
exclusive ownership. Several consumers can acquire disjoint chains.

New batches precede old batches, while links within a published batch retain
their order. There is no FIFO or event-order promise. An empty detach describes
one instant; it is not evidence that producers have finished. Establish producer
completion separately, for example by joining them before the final drain.

Nodes stay alive while published. A detached consumer may reuse or free its
nodes after its own uses finish, even while other callers continue publishing.
Publishers compare a previously observed head address without reading its node.
Save each next link before reusing or freeing a detached node. Keep the stack
owner alive until calls stop and all retained batches are drained.

The [cross-thread example](../examples/cross_thread.zig) gives each producer its
own fixed handle, publishes batches through ReturnStack, joins all started
workers and retires their messages through a consumer handle. Allocator storage
and batch publication remain separate owners with separate contracts.
