# Baalloc

Baalloc is a bounded allocator library for Zig designed for low, consistent
allocation latency in games and other workloads with tight time budgets.
A game can reserve backing memory during loading so allocations during a
frame draw from that reservation.

The per-thread allocators use handles assigned by the application so each
worker can reuse local storage. Independent return queues distribute
cross-thread frees to reduce contention. A request fails when the available
storage cannot serve it.

| API | Choose it for |
| --- | --- |
| [`baalloc.SizeClassAllocator`](src/SizeClassAllocator.zig) | Mixed-size allocations distributed across worker handles |
| [`baalloc.FixedAllocator(size, options)`](src/baalloc.zig) | A pool of one object size, with alignment and peer-transfer policy in `baalloc.FixedOptions` |
| [`baalloc.BlockAllocator`](src/BlockAllocator.zig) | Variable-size allocations under a single region lock, with independently freed blocks |
| [`baalloc.Demand`](src/Demand.zig) | Observing request sizes, alignments and simultaneous live storage to size a reservation |
| [`baalloc.ReturnStack(T, link)`](src/baalloc.zig) | Transferring owned batches through a link field in each object |
| [`baalloc.preTouchBacking`](src/baalloc.zig) | Writing to fresh backing pages during setup |

## Run an example

Use **Zig 0.17.1**. Baalloc's example and test builds select LLVM.
Baalloc has no external dependencies.

```sh
zig build example-mixed-size -Doptimize=safe
```

The example resizes a batch result and reports requested and occupied bytes.
It then reserves a group of short direct runs in an unobserved arena.
[Mixed-size example](examples/mixed_size.zig)

## Add Baalloc to an application

Place a Baalloc checkout alongside your application and add it to the
dependencies in the application's `build.zig.zon`.

```zig
.dependencies = .{
    .baalloc = .{ .path = "../baalloc" },
},
```

For an archived revision, `zig fetch --save=baalloc path/to/baalloc.tar.gz`
records the archive and its content hash in the manifest.

Import Baalloc's named module into your application's root `*std.Build.Module`
in `build.zig`. The application artifact selects the backend for its imported
modules.

```zig
const dependency = b.dependency("baalloc", .{ .target = target, .optimize = optimize });
application.addImport("baalloc", dependency.module("baalloc"));
```

The separate consumer package includes its manifest, module setup and public
API tests. Run `zig build test -Doptimize=safe --seed=0` from that directory.
[Consumer package](examples/consumer/)

## Reserve backing during setup

An allocator used at setup reserves the backing. Each Baalloc handle then
serves requests within that backing. This program retires the allocation
before deinitializing the heap and releasing the backing.

```zig
const std = @import("std");
const baalloc = @import("baalloc");

pub fn main() !void {
    const Heap = baalloc.SizeClassAllocator;
    const backing_allocator = std.heap.page_allocator;
    const byte_count = try Heap.requiredBytes(256 * 1024, 4);
    const backing = try backing_allocator.alignedAlloc(
        u8,
        .fromByteUnits(Heap.buffer_alignment),
        byte_count,
    );
    defer backing_allocator.free(backing);

    var heap: Heap = undefined;
    try heap.init(backing, 4, null);
    defer heap.deinit();

    const local = heap.thread(0).allocator();
    const values = try local.alloc(u64, 40);
    defer local.free(values);
    @memset(values, 42);
}
```

Here 256 KiB budgets the data arena. Class rounding, retained spans and
fragmentation affect how much payload fits. `requiredBytes` also counts
metadata and padding. The root owner is separate. Use `plan` to inspect how
an existing slice will be laid out before passing it to `init`.

To prepare fresh writable backing during loading, call
`baalloc.preTouchBacking(backing)` before initializing the heap. It stores
a zero byte in every operating-system page the slice intersects. This can
bring forward first-write page faults. Later residency is managed by the OS.
[Pre-touch and cross-thread return example](examples/mixed_cross_thread.zig)

## Ownership and concurrency

Keep one owner per reservation. Keep backing, owners, handles and any attached
observer at stable addresses during use. The backing and owner occupy disjoint
storage. Return each allocation once after its final use. Stop all callers
and return every allocation before deinitializing a heap or resetting a block
region. The caller can then reuse or release the backing.

Assign distinct handles to concurrent callers to distribute contention.
Sharing a handle is safe and can make callers wait for a guard. Handles
are application choices, with no automatic thread-local registration.
A busy donor or a concurrent return can make an allocation transiently fail.

A small foreign return goes to its original span. The owner integrates
returns for reuse, and empty spans can supply other classes or direct
page runs. `SizeClassAllocator.snapshot()` requires all allocator calls
and publishers to stop. Live allocations can remain while taking that
snapshot. A handle's `flush()` releases its unused spans and direct runs,
its shared group's cached runs, and pending common returns. Flush each handle
to recover unused inventory across the heap. Establish quiescence separately
before inspecting storage.

Use `allocBatch` for a known list of byte lengths and alignments. Supply one
output entry per request and keep the two lists in distinct live storage.
On failure the call releases every allocation it made. The allocator's
placement and cache state can change before refusal. Every successful
result can be resized or released independently. Pass the owned byte slices
to `freeBatch`, including sentinel bytes when present.
[Batch usage and placement](docs/design.md#batches)

`ReturnStack` transfers an entire chain to a consumer. The publisher gives
up access on publication and the nodes stay alive until detached. An empty
detach can occur while other publishers are still active. Keep the stack
alive until calls stop and every retained chain is drained.
[Cross-thread return stack example](examples/cross_thread.zig)

## Examples

| Example | Demonstrates | Run |
| --- | --- | --- |
| [Mixed-size](examples/mixed_size.zig) | Observed batch and resize, then grouped short direct runs | `zig build example-mixed-size` |
| [Mixed cross-thread](examples/mixed_cross_thread.zig) | Arena preparation and small-slot returns through two entry points | `zig build example-mixed-cross-thread` |
| [Objects](examples/objects.zig) | Fixed-size direct calls and a typed adapter | `zig build example-objects` |
| [Blocks](examples/blocks.zig) | Observed region allocation and coalescing | `zig build example-blocks` |
| [Cross-thread](examples/cross_thread.zig) | Batch transfer through a ReturnStack and full capacity recovery | `zig build example-cross-thread` |

## Reference and checks

```sh
zig build test examples docs -Doptimize=safe --seed=0 --summary all
python3 -m http.server --bind 127.0.0.1 8000 --directory zig-out/docs
```

Open the generated reference at [localhost](http://127.0.0.1:8000/).
For copyable usage on a narrow screen, see the
[batch example](docs/design.md#batches) and the
[storage report example](examples/mixed_size.zig).

CI runs native x86-64 Linux in Debug, ReleaseSafe and ReleaseFast. It runs
32-bit Linux and emulated AArch64 Linux in ReleaseSafe, compiles the
ReleaseSafe Windows suite, and runs native ThreadSanitizer tests.
`zig build check` compiles library tests and examples without running them.

Wrap authored Zig to 100 columns. Verify compiler formatting with
`zig fmt --check build.zig build.zig.zon src examples`.

CI pins the compiler and checks an independently fetched archive. Run
`python3 .github/scripts/check_package.py` from a checkout to repeat the
package check for `HEAD`. An explicit Git revision must use the same
package file list as the checker's checkout.

## License

[MIT](LICENSE).
