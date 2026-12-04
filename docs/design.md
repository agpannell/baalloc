# Storage, inventory and ownership

Baalloc serves allocation lifetimes from a reservation chosen by the caller.
Objects can be released independently and reused without obtaining new backing.
This makes exhaustion an application decision: size a reservation, divide work
among owners, defer work or handle an allocation error. No allocator falls
back to a heap when its reservation cannot serve a request.

The concurrent design keeps inventory near its callers and divides shared
traffic. `SizeClassAllocator` supplies it for mixed-size requests, with reusable
page supply. `FixedAllocator` specializes it for one compile-time object size.
`BlockAllocator` supplies a separate mixed-size region with one metadata lock.
Choose the owner whose allocation and synchronization contracts fit the work.

- [Mixed-size allocator](#mixed-size-per-thread-inventory) ·
  [Backing and resize](#backing-sizing-and-resize) ·
  [Foreign returns](#small-slots-and-foreign-returns) · [Batches](#batches)
- [Fixed-object allocator](#fixed-object-per-thread-inventory) ·
  [Fixed backing](#reserving-fixed-backing)
- [Block allocator](#mixed-size-blocks) ·
  [Storage reports](#physical-storage-and-logical-demand) ·
  [Demand](#optional-demand-observations)

## Mixed-size per-thread inventory

`SizeClassAllocator` combines per-thread size classes with one bounded page supply.
Small objects with compatible size and alignment share a span of up to 64 KiB.
Each span belongs to one class and one handle. Its slots have the class's stride.
A handle already serving several classes can give a new class a smaller span.
A new class can also start small when each handle has at least four and
fewer than eight full spans' worth of data backing, or after the provider's
history of fragmentation activates its free-run index. These routes require
spare descriptors. The 64-byte class starts with full spans. Short starts
leave pages available for requests that need contiguous runs.
When a short span fills, the allocator can extend it into adjacent free pages
or supply the remaining slots in a separate span. Existing objects keep their
addresses and return routes.

Short spans use the largest alignment supported by their class, with a 4 KiB
page as the minimum. A class compatible with 8 KiB alignment still starts on an
8 KiB boundary. An 8 KiB-aligned short span can use the start of an already
aligned free extent. When that placement would leave a gap, the allocator uses
an exact aligned hole or the highest aligned position that fits in the shared
pool. A shared 64-byte slot group can separately lease 40 KiB of provider
pages for an overflow range.
Length and alignment through 8 KiB select the smallest compatible class. Larger or
over-aligned requests use direct runs of 4 KiB allocation pages. These are
internal units, independent of operating-system page size. The allocator does not
acquire or release operating-system pages during ordinary operation.

Initialize the owner at its final address with `init(backing, thread_count, demand)`.
The handle count must be positive. `thread(index).allocator()` returns the standard
allocator borrowing that handle, owner and backing. Assign independent callers
distinct handles. Sharing a handle is safe and can contend for either guard. A handle
is application-assigned storage state, without automatic language-TLS registration.
Do not construct/copy initialized owners or handles, or edit their implementation
fields. Copying a standard adapter borrows the same handle.

### Backing, sizing and resize

The backing owner can call `preTouchBacking` during loading, before initializing
an allocator or giving workers access to the arena. The call stores a zero byte
in each operating-system page intersecting the supplied slice. Give it
exclusive access to writable, unused backing. The host page size governs these
writes. Baalloc's 4 KiB allocation pages govern its internal layout.

`requiredBytes(data_byte_budget, thread_count)` adds real handle, descriptor and
page-map metadata plus padding to page-rounded data. It assumes backing aligned
to `buffer_alignment` and excludes the separate root. Descriptor headroom lets
short spans grow even when another allocation occupies the adjacent pages. The
planner uses available padding and budgets additional descriptors in larger
reservations. Even with no data pages, the layout needs handle metadata and
alignment padding. Class rounding, retained spans, caches and fragmentation
affect how much payload fits.

The 64-bit layout reserves a shared slot-group record per handle and an
extension record per four handles rounded up. These records are included
when Demand is attached. On x86-64 the base record is 320 bytes, the
extension is 1,344 bytes and each handle is 1,792 bytes, before alignment
padding. The 32-bit layout omits the two shared record arrays.

`plan(existing_bytes, thread_count)` finds the maximal data-page layout for the
actual address and length. Its offsets are bytes from the supplied slice start;
counts describe typed handles, descriptors and pages. Leading/trailing alignment
losses are included. Planning and initialization refusals preserve the bytes;
successful initialization writes metadata while leaving payload untouched. Root,
backing and an attached initialized Demand must be disjoint and stay stable until
every allocation and caller retires. An observer remains fixed through deinit.

Every page assigned to small slots identifies its span or shared range. A direct
run records its extent at the allocation base. On 64-bit targets the page map
finds a record from the address's page number and a bias set when backing is
bound. `resize` and `remap` keep the address and physical charge when the new
length fits the current slot or run.
`resize` refuses larger requests without changing the allocation. For growth
above 8 KiB, `remap` can move into
an aligned run already cached by the calling handle. It looks for the smallest
compatible run larger than the page-rounded request, up to twice that size and
at most 64 KiB. If none fits, it looks for an exact page count. The allocation
takes the selected run's full charge and can use that capacity for later growth
in place. A move counts as an allocation and release in Demand.

If `remap` cannot reuse a suitable run, standard `realloc` can allocate and
copy within the heap. A refusal preserves the old allocation. Free the base
and length from the latest successful allocation, resize or remap. Include
sentinel storage when present. Empty physical storage is ignored.

### Small slots and foreign returns

Each handle has a guard for its small-span inventory and a separate guard for
cached direct runs, refill history and borrowed shard budget. Small allocations
and direct-run reuse can proceed under different guards on the same handle.

With two to four handles and no observer, scalar allocation for a bitmap class
first tries a slot from the freeing handle's most recently published return word
for that class. It claims the slot from the original span without taking a handle
guard. The allocation keeps the original span's owner and charge.

On 64-bit targets, an unobserved handle can keep the first 32 slots of a
64-byte span ready for reuse when the span becomes empty and all its issued
slots fit in that prefix. The group uses one
atomic state per slot. Claiming a ready slot and publishing its return can
proceed without a handle guard. Both paths keep the slot's original span pinned.
When allocations resume after a local burst leaves one older slot live, the
handle can form the group from unissued slots within that span.

On 64-bit targets, an unobserved handle can reserve four groups of 32 unissued
slots when a second distinct scalar caller reaches its guarded 64-byte path. Each
group, or stripe, has its own ready states and allocation cursor. Each caller
prefers one stripe. A return publishes to the stripe that supplied the slot.
The cursor advances past an occupied slot so the next claim can try a different
one. A guarded miss can scan ready slots for local allocation or peer borrowing.

If that scan finds no ready slot, the handle can add twenty stripes of 32 slots.
It uses the original span's unissued tail when the full range fits there, or
takes ten pages from the provider. The heap reserves one extension record per
four configured handles, rounding up. A handle keeps an acquired record for the
heap's lifetime. After extension, callers prefer pairs of adjacent stripes and
use separate pairs when available. They try both cursors and search the pair for
ready slots before probing other stripes. A successful claim from the cached
second stripe makes it the next first choice. When overflow uses provider pages,
each page holds one of those pairs. Returns publish to the original slot,
including after an in-place shrink.

The first eligible foreign bitmap return selects a handoff policy for the
tracked handle until the heap is retired. It can prepare a compact slot
group from the active 64-byte span when the issued slots fit in the prefix
and one return lane is pending. The owner collects those returns under its
guard and installs the group when the span is empty. The handoff path
bypasses fresh shared-stripe and ordinary tail admission.

Small allocation then uses its handle's matching span inventory and attempts
new shared backing. A miss probes matching inventory in peers and recovers fully
empty spans across classes and idle handles before retrying supply. If supply
still fails after a sweep skipped a busy peer, recovery can repeat. Small requests
make at most two recovery passes and direct requests make at most three. A pass
tries the needed peer guards independently without waiting or holding a
requester guard.
Borrowed slots keep the span's original owner. Occupied spans
stay in place. If a complete small span cannot be obtained, a small request
may use a direct page run if it fits.

After a shared-supply miss, a direct request through 64 KiB can coalesce short
runs from its own handle before probing peers. The provider guard covers both
coalescing and reservation. This path requires enough cached pages and a
short-run cache with its ordinary budget.

Peer probes first look for an aligned run with the same page count. A successful
transfer keeps the run's original extent and leaves the donor's other inventory
available. The requester releases its own guard and the provider guard before
probing.
During recovery for a direct request through 64 KiB, an acquired peer direct
guard allows the requester to drain the peer's cached runs and reserve from the
combined free pages under one acquisition of the provider guard. If the pages
still do not fit, the sweep continues.

A handle can remember the addresses of its two most recent distinct
oversized page counts. When a repeated request can use its previous
aligned address, the handle checks the oversized slot and then looks for
the exact extent in the provider's free list. If the extent is unavailable,
the handle can take another fitting run from the oversized slot or reserve
from the usual page supply.

In heaps with an oversized slot and at most 128 MiB of data backing, requests
above the slot's allowance first try the shared page supply. On a miss, a
bounded free-list search looks for a gap that one cached small span would fill.
The provider can claim a detached empty span and reserve the extent under one
acquisition of its guard, even while the original handle serves other classes.
After a detached-span miss, the provider can also find two detached spans
that complete one aligned extent. It identifies potential blockers from the
free list, checks each span's actual range, then claims them in address order.
If a local allocation claims the second span first, the provider returns the
first to common supply and retries. A linked warm span still needs its handle
guard and a fresh fit check under the provider guard.

When the span search falls short, the provider can suggest an aligned
extent with substantial free coverage. It tries selective recovery when the
remaining gap leaves room to preserve short-run cache capacity. The requester
visits the direct caches one at a time, detaches overlapping runs and publishes
them together. A preliminary page-count comparison includes the detached
pages and up to two small spans. If that count can cover the missing pages,
the provider coalesces the returns and checks the actual fit against the current
free list. Cached runs outside the suggested extent stay available for reuse.

If the selected returns fall short, the requester can publish the remaining
cached direct runs and retry after coalescing. Recovery can then sweep the small
spans and return the requester's final partial batch under the same provider
guard as the reservation.

Return paths differ from FixedAllocator:

- A returned slot in a 64-byte group becomes ready when the caller publishes
  its individual state. The original owner retains the group.
- Other returns through the original owning handle use its guard. For scalar
  returns, the handle remembers recent local spans by address to avoid repeating
  page-map lookups. It checks the span under its guard before returning the slot.
- For slots outside a group, a foreign handle or
  `owner.free(memory)` publishes to one of four return lanes in the original
  span. The owner accepts a typed slice or pointer to an array. Each lane has
  its own cache line.
  Each lane stores the span's owner, base and bitmap shift for the current
  assignment. Foreign frees select by freeing handle index. Owner-level frees
  use the first lane. Power-of-two strides from 256 bytes through 8 KiB publish a
  pending slot bit. Other strides publish a node to an intrusive list. The
  guard protects owner-side reuse. Publication relinquishes access to the
  allocation. Save any needed links or values before freeing.

### Direct runs and shared caches

#### Local retention and home shards

A handle normally keeps exact-size bins through 64 KiB and up to two larger
runs within a 1 MiB budget. A local overflow can enter one of four shared
groups. An ordinary group divides 1 MiB among up to three shards, each with
its own guard. A handle's first choice is its home shard. A 13th handle
shares an existing home. Funded groups and dedicated homes can have larger
allowances. With preferred page ranges, short overflow goes only to the
home. Foreign short runs can use their range owner's inventory when its
guard and capacity are available. Otherwise the run returns to common supply.

An arena with enough backing for separate inventories and all shared groups
usually gives each handle 1 MiB for short runs and 1.25 MiB for up to two
recurring large runs. Each large run can be up to 1 MiB. On an arena with
address-ordered recovery and a shared oversized slot, short runs of 9–16 pages
can use spare local capacity after the home fills. This can draw on the
combined 2.25 MiB budget until the handle records an eligible large return.
Flush and recovery return both inventories.

#### Refills and width changes

With at least 1.125 MiB of data backing per handle, two provider misses at one
width can place requests through 16 KiB with alignment up to 4 KiB in a nearby
range of free pages. The range starts at a whole-span offset in the data
arena. Unused pages remain available to all handles, and a range miss falls
through to the ordinary free list. Further misses at the same width can refill
the exact-size bin with neighboring runs. The usual 64 KiB refill limit grows
to 128 KiB for runs up to 16 KiB with enough backing per handle. Refills outside
the nearby range leave at least 64 KiB free in the same extent.

The mixed-size preferred-range policy takes precedence when active. Repeat
misses at a short page-aligned width can cache neighboring runs in one
reservation. The refill takes up to 256 KiB immediately below the selected
run, within the ordinary local budget. The resulting runs return independently.

In a multi-handle heap with 256 KiB to under 512 KiB of data per handle, a
64 KiB provider miss can start a width history. The first change from 16
pages to an eligible smaller width places an exact request at the high end
of a free extent. Eligible requests use nine to fifteen pages with alignment
up to 4 KiB. A later provider miss at another eligible smaller width can
switch to common 64 KiB runs. A request checks its exact bin before using a
full-width run. A full-width miss can combine an idle near-size run with
adjacent pages before searching common supply. Repeated provider misses at
one smaller width, a refused optional full run, or a flush can restore exact
placement. Whole-run reuse retains the charge and resize capacity.

#### Large runs and loans

A larger return can fill a slot when its page count matches one of the two
most recent distinct eligible large returns. A large pair can borrow a
shortfall from unused home-shard budget when the handle combines its local
budgets. The ordinary loan is up to 256 KiB and initially leaves at least
128 KiB in the home. The pair can extend the loan by up to 64 KiB for short
runs. If the pair itself needed the loan, that extension can use up to
64 KiB of the reserve while the total stays within 256 KiB. The shard lends
to one handle at a time.

A preferred range can fund a larger home allowance, leaving room for a small
span and a short direct run. The handle can use that allowance for its first
recurring large run as well as a pair. A loan backed by a preferred range
keeps a floor of 32 pages in the home. A funded three-home group can lend up
to 96 pages while keeping at least six pages of its larger home allowance.
A short return that repays an extended loan can release both large runs.
When a smaller request reaches the provider with a loan active, the handle
makes room for the new width by releasing a run from its largest mismatched
bin. The loan lasts until flush, pressure recovery or a return that exceeds
the allowance. Evicting the second large run delays the next admission to that
slot for a bounded number of returns.

#### Shared overflow and provider contention

Reuse checks the run's address against the requested alignment. An over-budget
large return can enter one spare slot per funded group, if configured. This
slot holds one recurring run up to 768 KiB. A larger return can displace its
existing extent. A reservation checks for an exact size and compatible
alignment in its group before going to the provider. Recovery and group
flush can reclaim the spare. Most direct frees through the heap owner return
to the provider. Eligible oversized runs can enter the single heap-wide slot.

When the provider is busy, a freeing handle can publish a rejected or evicted
run for coalescing during reservations or flushes. On a placement miss, the
provider can reclaim shared caches and newly published returns before retrying.
A contended large reservation joins a queue and polls its own node until its
turn to try the provider mutex. The caller releases that mutex before advancing
the queue. An unqueued caller can still acquire the same mutex first.

### Reclaiming empty spans

Published returns still pin their original span. The freeing handle can remember
a bitmap word without holding any slots. The owner can still detach a batch
under its guard and reissue its slots one at a time. Each reissued slot transfers
its pin to the new client.
Recovery moves pending slots to local inventory and releases their pins.
The 8 KiB class records local free slots in the span descriptor. Other classes
link local free slots in their payload storage.
A span can retire once its pins and local references are gone. The queues stay
initialized across descriptor reuse because a producer can still be returning
from a completed publication. The producer accesses no old assignment or
returned slot after publication.

Each handle and class can retain up to four empty spans, totaling at most 256 KiB.
The distinguished warm pointer keeps ordinary local operations short. Cold
counts track other empties. In heaps with the wide recovery path, the sole
span of an ordinary class can leave its linked inventory on the last local
return. The original handle and the provider compete for the same claimable
slot. A handle that wins restores the span for reuse. A provider that wins
returns its pages and descriptor to common supply. A shared 64-byte handle
can also retain a separate overflow range. Total backing bounds all
inventory. Live spans remain class-pinned even when only one small object
remains. A different class can reclaim empty spans under pressure.

`handle.flush()` transfers wholly returned 64-byte groups to the original
span's ordinary inventory. It can also release a separate overflow range while
slots in the original range remain live. A racing claim can defer either
operation. Flush collects pending returns and gives the common pool bounded
groups of empty spans. If the provider guard is busy, a handle can publish its
detached batch so a caller with the guard can coalesce the pages and reserve a
fitting run. Flush also returns cached direct runs from the handle and
all shards in its assigned shared group and integrates pending direct returns
into the common pool. Live spans keep their owner and class.

A flush gathers the batch's page ranges before taking the provider guard.
If the spans cover one interval, the provider coalesces it as one range.
A scattered batch starts from the free-list position before its lowest
address. Returns in address order advance from the last merged extent.
A return at a lower address resumes from the batch's starting position.

Racing publishers may require another flush. Busy peers, racing returns and
fragmented free space can cause transient refusal.

### Common page placement

The provider keeps free extents in address order and coalesces adjacent
runs. Direct requests above 64 KiB through 1 MiB prefer an aligned extent of exactly the requested size,
then the first aligned fit. Once one succeeds, direct requests through
64 KiB prefer the smallest aligned hole of at most 64 KiB, then the highest
aligned fit in a larger extent. A contiguous reservation for several short
requests can also select this policy. Packing leaves lower extents available for
larger requests. When the full arena coalesces, ordinary placement of short
direct runs returns to first fit. Small spans ordinarily use the first aligned fit.

In heaps with two to four handles and at least 8 MiB of data backing per
handle, each handle's shared home can retain a wave of direct runs above
32 KiB through 64 KiB. Its allowance is half the backing share, capped at
8 MiB. The heap can also retain one shared run above 1 MiB, up to one eighth
of the data backing and at most 8 MiB. Any handle can reuse an aligned
exact-size match. A fresh request eligible for that slot uses an aligned
exact-size hole or the highest aligned fit. This leaves lower addresses
available for small allocations and short growth. Requests outside that
large-run allowance use the first aligned fit. Pressure or a flush can
return the retained runs to the common pool. When data backing is at most
128 MiB, pressure returns the detached shared inventory in address order,
walking the free list once while coalescing adjacent runs. Direct requests
above 8 KiB through 64 KiB with alignment up to 4 KiB prefer an exact free
run before splitting a wider extent. During short-request recovery,
ordinary inventories and empty spans surrender pages first. If the
request remains unsatisfied, recovery can release the idle oversized run.

With at least 4 MiB of data backing per handle in a multi-handle heap,
repeated short direct misses can use a single trailing free extent until a
cacheable large reservation or contiguous batch enables packing.
Eligible requests are above 8 KiB through 64 KiB, with alignment up to
4 KiB. Each claim advances the extent's atomic cursor and records the
exact requested page count. The live runs remain packed at the low edge
of the extent. A caller taking the provider guard returns the unclaimed
suffix to the free list before reserving or coalescing pages. The suffix
contributes to free bytes and the largest free run in a quiescent snapshot.

When each handle has a distinct home shard, at least one group is full
and the backing funds a large working set per handle, a heap with combined
budgets gives each handle a preferred part of the arena. Fresh reservations
place small spans and short direct runs at the high end of that range and
large direct runs at the low end. In a range of at least 1.375 MiB, a
large return that exceeds the local allowance can stay in its home shard
if the run belongs to that range and the two inventories have at least
64 KiB to spare after retaining it. The shard can keep one such run. A matching
request can reuse it whole. Repeated short requests can take pages from
the high end of a cached large run in the range, checking the home
shard and then the handle's own inventory. Each cache changes the run
under its own guard.

After carving a cached large run into short runs, a range of at least
1.5 MiB can serve a recurring large request by joining adjacent whole
runs held by the handle and its home shard. Both caches keep ownership
of their pages through the join, so the request can skip the common
provider. The request uses the latest placement for that size when
it is in the preferred range and whole cached runs cover the interval.

When a direct request cannot fit in its preferred range, the allocator can
coalesce pages from its own cached runs and home shard with adjacent free
pages. It returns whole cached runs that intersect a fitting extent, then
uses ordinary placement within the window. The released pages can enable
a different start there. A miss falls back to the whole arena. Free pages
in every range remain available to any caller.

Recovery that needs both of a handle's inventories acquires its small-span
guard before its direct guard. Either handle guard can precede the provider
or a shared-cache guard. The provider takes a shared-cache guard to detach its
retained runs. A shard operation releases its guard before using the provider
or trying another shard. Each guard can make callers wait.
The provider guard occupies its own cache line. Waiters poll that line while
the owner updates the free list and its index.
Contention depends on handle assignment and request lifetimes.

### Batches

Use `allocBatch` when several requests are known together. For example,
a worker can request three streaming buffers from an initialized
`baalloc.SizeClassAllocator` and retire them together.

```zig
const page = baalloc.SizeClassAllocator.page_size;
const requests = [_]baalloc.SizeClassAllocator.Thread.BatchRequest{
    .{ .length = 9 * page },
    .{ .length = 12 * page },
    .{ .length = 16 * page },
};
var slices: [requests.len][]u8 = undefined;
try handle.allocBatch(&requests, &slices);
defer handle.freeBatch(&slices);
```

Supply an output entry per request in storage disjoint from the request list.
Each output corresponds to its request index. Each slice is independently owned
and can be resized or released on its own. Restore the requested alignment in
the slice type before using the standard allocator's resize or remap. For a
typed sentinel slice, convert the latest length including the sentinel to bytes
with `std.mem.absorbSentinel` and `std.mem.sliceAsBytes`. Keep the free list
outside the allocations being released.

A heap with a shared oversized slot and up to 128 MiB of data backing can
group short direct requests. The allocator considers up to 32 requests at
a time. If all use 9–16 pages and alignment up to a page, it tries the
longest prefix of at least two requests that fits in 256 pages, then
continues with the remainder. Grouped placement gives each member its exact
page charge. An individual placement can reuse a wider existing run.

A group first tries an exact-size combined run from the handle's cache.
A complete match in the handle's short-run bins can supply each request
independently. Otherwise, the provider looks for a contiguous run. On a
miss with an idle oversized run, it checks whether separate ordinary
holes of up to 17 pages can fit every member. It can also serve the
group from two ordinary holes. It checks the two widest holes among the
first 32 free runs and reserves both under one guard if a split between
requests fits. The provider also reclaims ordinary shared runs and checks
these fits again before releasing the oversized run. If grouped placement
prevents a remaining request
from fitting, the batch returns its private runs to common supply before
trying individual placement once.

A batch whose nonempty requests all use the 64-byte class can take slots
from the caller's shared stripe on 64-bit targets. Other warm requests
can share a guard across consecutive hits. Misses can follow the same
refill and peer recovery as scalar allocations.

An attached Demand observer routes each request through the observed
adapter. Placement and admission can differ from an unobserved batch.
A failed batch releases the allocations it made and leaves its outputs
unspecified. The calls may affect inventory, and Demand includes attempted
requests, releases and any intermediate peak.

`freeBatch` can hold one guard across nearby local returns or publish
several foreign bits to the same span return word. Consecutive adjacent
short runs can coalesce into one extent. For runs of equal width the
caller can link them and retain a fitting prefix with one bin update.
A busy cache uses scalar return paths until the handle is flushed.
Observed releases follow ordinary adapter accounting. Distinct handles
distribute the contention of overlapping scalar and batch calls.

### Physical storage and logical demand

The [mixed-size example](../examples/mixed_size.zig) attaches Demand to report
requested and originally charged slot/run bytes. Charges stay constant through
in-place shrink/regrowth. Logical release is reported before local reuse, page
release or remote publication. Passing null selects plain adapter callbacks
without observation reports or locks. Observe separately from ordinary timing.

`snapshot()` walks retained storage without changing it. Stop all allocator calls
and join publishers first; live client allocations may remain. This is a quiescent
caller contract, not a synchronized global snapshot or admission guarantee.
`flush()` and an empty return queue do not establish that callers have stopped.

| Snapshot quantities | Meaning |
| --- | --- |
| Root/backing/metadata/data | Root is separate; backing = metadata plus data. Metadata includes maps, descriptors, handles, padding and unused edges. |
| Free bytes/largest run | Common provider extents and any unclaimed trailing extent, before request-specific alignment. |
| Live/pending/cached span bytes | Assigned spans and short overflow ranges containing clients, only pending returns, or no outstanding slots. These partition the assigned small storage. |
| Live small charge/pending charge/unused slots/tails | A second partition of assigned small storage. Pending returns keep their original spans pinned. |
| Direct charge/count | Original complete runs still owned by clients, including small requests using direct fallback. |
| Cached direct bytes | Runs held in handle and shared caches, available for reuse or return to the common provider. |
| Pending direct bytes | Returned runs awaiting coalescing in the common provider. |

The data arena comprises provider free bytes, assigned small ranges, live direct
charge and cached and pending direct bytes. Assigned small ranges already include
their slot charges.
Requested bytes and peaks belong to Demand, which can aggregate several
providers. Process RSS is measured separately. All allocator calls must stop
and all allocations must return before `deinit`. It flushes retained storage, ends
borrows and frees no backing. The [mixed cross-thread example](../examples/mixed_cross_thread.zig)
distinguishes ended logical lifetimes from queued slots before quiescent recovery.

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

Pass an initialized stable `Demand` to `SizeClassAllocator.init`, or set a
block region's `demand` before use or between phases with every caller
stopped and every allocation returned. It records requests, refusals,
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
