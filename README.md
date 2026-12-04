# Baalloc

Baalloc is a bounded allocator library for Zig. A game runtime can reserve
memory during loading and give each worker its own handle. A fixed-size pool
keeps inventory near each worker and distributes shared returns across several
heads. A coalescing region serves independently released mixed-size requests.
Each reservation caps the memory available to its allocator.

| API | Choose it for |
| --- | --- |
| [`baalloc.FixedAllocator(size, options)`](src/baalloc.zig) | A pool of one object size, with alignment and peer-transfer policy in `baalloc.FixedOptions` |
| [`baalloc.BlockAllocator`](src/BlockAllocator.zig) | Variable-size allocations under a single region lock, with independently freed blocks |
| [`baalloc.Demand`](src/Demand.zig) | Observing request sizes, alignments and simultaneous live storage to size a reservation |
| [`baalloc.ReturnStack(T, link)`](src/baalloc.zig) | Transferring owned batches through a link field in each object |
| [`baalloc.preTouchBacking`](src/baalloc.zig) | Writing to fresh backing pages during setup |

## Run an example

Use **Zig 0.17.1**. Baalloc's example and test builds select LLVM.
Baalloc has no external dependencies.

```sh
zig build example-objects -Doptimize=safe
```

The example uses direct object calls and typed allocations on the same handle.
[Objects example](examples/objects.zig)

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

An allocator used at setup reserves the backing. The pool then serves requests
within that backing. This program returns its object before deinitializing the
pool and releasing the backing.

```zig
const std = @import("std");
const baalloc = @import("baalloc");

pub fn main() !void {
    const Objects = baalloc.FixedAllocator(64, .{ .alignment = 16 });
    const backing_allocator = std.heap.page_allocator;
    const byte_count = try Objects.requiredBytes(128, 4);
    const backing = try backing_allocator.alignedAlloc(
        u8,
        .fromByteUnits(Objects.buffer_alignment),
        byte_count,
    );
    defer backing_allocator.free(backing);
    baalloc.preTouchBacking(backing);

    var objects: Objects = undefined;
    try objects.init(backing, 4);
    defer objects.deinit();

    const local = objects.thread(0).allocator();
    const value = try local.create(u64);
    defer local.destroy(value);
    value.* = 42;
}
```

The reservation has 128 slots across four handles. `requiredBytes` also counts
metadata and padding. The owner is separate. Use `plan` to inspect an existing
slice before initialization.

`preTouchBacking` stores a zero byte in every operating-system page the slice
intersects. This can bring forward first-write page faults. Later residency is
managed by the OS.

## Ownership and concurrency

Keep one owner per reservation. Keep backing, owners, handles and any attached
observer at stable addresses during use. The backing and owner occupy disjoint
storage. Return each allocation once after its final use. Stop all callers
and return every allocation before deinitializing a pool or resetting a block
region. The caller can then reuse or release the backing.

Assign distinct handles to concurrent callers to distribute contention.
Sharing a handle is safe and can make callers wait for a guard. Handles
are application choices, with no automatic thread-local registration.
A busy donor or a concurrent return can make an allocation transiently fail.

An exhausted handle can recover objects from the shared return heads or
steal inventory from a peer whose guard is available.
[Storage and ownership guide](docs/design.md)

`ReturnStack` transfers an entire chain to a consumer. The publisher gives
up access on publication and the nodes stay alive until detached. An empty
detach can occur while other publishers are still active. Keep the stack
alive until calls stop and every retained chain is drained.
[Cross-thread return stack example](examples/cross_thread.zig)

## Examples

| Example | Demonstrates | Run |
| --- | --- | --- |
| [Objects](examples/objects.zig) | Fixed-size direct calls and a typed adapter | `zig build example-objects` |
| [Blocks](examples/blocks.zig) | Observed region allocation and coalescing | `zig build example-blocks` |
| [Cross-thread](examples/cross_thread.zig) | Batch transfer through a ReturnStack and full capacity recovery | `zig build example-cross-thread` |

## Reference and checks

```sh
zig build test examples docs -Doptimize=safe --seed=0 --summary all
python3 -m http.server --bind 127.0.0.1 8000 --directory zig-out/docs
```

Open the generated reference at [localhost](http://127.0.0.1:8000/).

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
