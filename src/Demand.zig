//! Counts allocation demand so a caller can size bounded storage from observed lifetimes.
//!
//! Use this observer when a reservation needs evidence about request sizes, alignments and
//! simultaneous live storage. Providers report operations; Demand does not intercept an allocator
//! or allocate storage itself. Requested bytes are the user's payload length. Charged bytes are the
//! allocation extent reported by the provider. A block's extent includes its header and padding.
//! Size classes report slot or run capacity and leave arena-wide metadata outside the charge. Size
//! the complete backing reservation with the allocator's layout API.
//!
//! Initialize with `.{}` at a stable final address and pass it to participating storage owners
//! before operations start. It owns no backing, allocator or threads and has no deinit. Providers
//! report each successful allocation, release and in-place resize exactly once, including cleanup
//! on another thread. When a remap moves an allocation, it records the replacement allocation and
//! the old allocation's release. The request histograms include the replacement, and both
//! allocations count toward peak occupancy during the copy. An allocate-copy-free fallback reports
//! the same events. A refused allocation records demand without changing live storage. Cumulative
//! counters stop increasing at their maximum. Separate observers distinguish node, payload and
//! scratch demand.
//!
//! Size buckets have power-of-two limits. Index zero covers one byte, index one covers two, and
//! index n covers requests above 2^(n-1) through 2^n when that limit is representable. Index
//! `@bitSizeOf(usize)` covers requests above the greatest representable power of two. Alignment
//! buckets use the base-two exponent of the requested alignment. New allocations requiring zero
//! bytes bypass the provider. A resize of zero-sized elements leaves observations unchanged even if
//! it reaches a provider.
//!
//! Size requests count allocation attempts; size peaks also follow successful resizing between
//! buckets. Read totals with `read()` or individual buckets with `sizeRequests()`, `sizePeak()` and
//! `alignmentRequests()`. Each read is synchronized, but multiple reads are not one atomic
//! snapshot; quiesce providers for a complete report. Do not clear an observer while allocations
//! remain: their later releases still belong to it.
//!
//! SizeClassAllocator reports automatically when init receives an observer; BlockAllocator does so
//! when its `demand` field is set before use or between empty, quiescent phases. This example owner
//! keeps the observer beside storage at one final allocated address. The helper releases the label
//! before reading totals. An otherwise idle owner then has zero live allocations and retains its
//! peaks.
//!
//! ```zig
//! const std = @import("std");
//! const baalloc = @import("baalloc");
//! pub const ObservedBlocks = struct {
//!     storage: baalloc.BlockAllocator,
//!     demand: baalloc.Demand,
//! };
//!
//! pub fn createObservedBlocks(allocator: std.mem.Allocator, backing: []u8) !*ObservedBlocks {
//!     const owner = try allocator.create(ObservedBlocks);
//!     owner.* = .{ .storage = baalloc.BlockAllocator.init(backing), .demand = .{} };
//!     owner.storage.demand = &owner.demand;
//!     return owner;
//! }
//!
//! pub fn copyAndReleaseLabel(owner: *ObservedBlocks, label: []const u8) !baalloc.Demand.Totals {
//!     const allocator = owner.storage.allocator();
//!     const copy = try allocator.dupe(u8, label);
//!     allocator.free(copy);
//!     return owner.demand.read();
//! }
//! ```
//!
//! Reserve nonoverlapping backing during initialization and keep it alive through all
//! allocations/calls. After providers and live allocations retire, destroy the owner with its
//! construction allocator, then release backing with that backing's allocator. A failed label
//! allocation still contributes a refusal; the helper returns its error. Only participating
//! providers are observed. Direct FixedAllocator consumers can report their own object lifetimes
//! with allocated/freed; do not report again for an attached provider.
//!
//! For a manually reported three-byte allocation, bucket index 2 covers the request. Resizing it to
//! seventeen bytes moves live/peak occupancy to bucket 5 but adds no new allocation attempt:
//! sizeRequests(5) remains zero unless an allocation was tried there. Valid bucket indices are
//! below the exported counts; sizeRequests/sizePeak use a size-bucket index, while
//! alignmentRequests uses log2(alignment in bytes). Cumulative request/event counters saturate;
//! live totals require balanced reports within usize. Synchronization adds observation overhead, so
//! use this for capacity investigation separately from allocator timing. Peaks show observed
//! demand, not a guarantee for unobserved workloads or a fragmented provider's future allocation
//! success.

const std = @import("std");
const Demand = @This();

/// Number of size buckets, including requests above the highest power of two.
pub const size_bucket_count = @bitSizeOf(usize) + 1;
/// Number of representable power-of-two alignment buckets.
pub const alignment_bucket_count = @bitSizeOf(usize);

/// Requested/charged storage and cumulative activity from observed providers.
pub const Totals = struct {
    /// Successful nonempty allocations, including reused backing and replacements during a move.
    allocations: u64 = 0,
    /// Complete allocation releases, including the original storage released after a move.
    releases: u64 = 0,
    /// Refused nonempty allocation attempts.
    failures: u64 = 0,
    /// Successful in-place resize/remap operations.
    resizes: u64 = 0,
    /// Allocations whose final release has not yet occurred.
    live_allocations: usize = 0,
    /// Current sum of requested lengths.
    live_bytes: usize = 0,
    /// Current actual occupied bytes, including provider overhead.
    live_charged_bytes: usize = 0,
    /// Maximum simultaneous observed allocation count.
    peak_allocations: usize = 0,
    /// Maximum simultaneous requested bytes.
    peak_bytes: usize = 0,
    /// Maximum simultaneous occupied bytes.
    peak_charged_bytes: usize = 0,
};

/// Synchronizes reporting/reads; initialize once and access observations through methods.
mutex: std.atomic.Mutex = .unlocked,
/// Scalar bookkeeping; use read for a synchronized copied snapshot.
totals: Totals = .{},
/// Allocation-attempt counters by ceiling log2(requested bytes); use sizeRequests.
sizes: [size_bucket_count]u64 = @splat(0),
/// Current live occupancy by size bucket, maintained by balanced provider reports.
live_sizes: [size_bucket_count]usize = @splat(0),
/// Maximum simultaneous occupancy within each size bucket; use sizePeak.
peak_sizes: [size_bucket_count]usize = @splat(0),
/// Allocation-attempt counters by alignment exponent; use alignmentRequests.
alignments: [alignment_bucket_count]u64 = @splat(0),

/// Record one successful allocation and one size/alignment attempt. Supply the positive requested
/// length and the allocation extent reported by the provider. The charge is at least the length.
/// Report each allocation once.
pub fn allocated(self: *Demand, length: usize, alignment: std.mem.Alignment, charged: usize) void {
    std.debug.assert(charged >= length);
    self.lock();
    defer self.mutex.unlock();
    self.recordRequest(length, alignment);
    self.addLiveSize(length);
    self.totals.allocations +|= 1;
    self.totals.live_allocations += 1;
    self.totals.live_bytes += length;
    self.totals.live_charged_bytes += charged;
    self.updatePeaks();
}

/// Records a refused allocation; it consumes no live bytes or objects. length must be nonzero;
/// counts one attempted size/alignment without a live allocation.
pub fn refused(self: *Demand, length: usize, alignment: std.mem.Alignment) void {
    self.lock();
    defer self.mutex.unlock();
    self.recordRequest(length, alignment);
    self.totals.failures +|= 1;
}

/// Records final release using the last successful length and occupied size. Report once for an
/// observed live allocation, including any successful resize updates. No allocation identity is
/// tracked; duplicate or mismatched reports violate the contract.
pub fn freed(self: *Demand, length: usize, charged: usize) void {
    self.lock();
    defer self.mutex.unlock();
    std.debug.assert(
        self.totals.live_allocations > 0 and self.totals.live_bytes >= length and self.totals
            .live_charged_bytes >= charged,
    );
    self.totals.releases +|= 1;
    self.removeLiveSize(length);
    self.totals.live_allocations -= 1;
    self.totals.live_bytes -= length;
    self.totals.live_charged_bytes -= charged;
}

/// Records a successful in-place size change; allocation count is unchanged. Both lengths must be
/// nonzero; old values match the last observed state and new_charge is at least new_length. Moves
/// live bucket occupancy/peaks, without a size/alignment allocation-attempt count. A failed resize
/// contributes no successful resize report.
pub fn resized(
    self: *Demand,
    old_length: usize,
    new_length: usize,
    old_charge: usize,
    new_charge: usize,
) void {
    self.lock();
    defer self.mutex.unlock();
    std.debug.assert(
        self.totals.live_allocations > 0 and self.totals.live_bytes >= old_length and self.totals
            .live_charged_bytes >= old_charge,
    );
    std.debug.assert(new_charge >= new_length);
    self.removeLiveSize(old_length);
    self.addLiveSize(new_length);
    self.totals.resizes +|= 1;
    self.totals.live_bytes = self.totals.live_bytes - old_length + new_length;
    self.totals.live_charged_bytes = self.totals.live_charged_bytes - old_charge + new_charge;
    self.updatePeaks();
}

/// Returns synchronized scalar totals without copying the histogram arrays. The returned value
/// survives later reports or observer retirement. Separate histogram calls can observe later
/// states; stop providers when a coherent full report is needed.
pub fn read(self: *Demand) Totals {
    self.lock();
    defer self.mutex.unlock();
    return self.totals;
}

/// Returns successful plus refused request count for a size bucket. index must be less than
/// size_bucket_count; resize alone does not add a request.
pub fn sizeRequests(self: *Demand, index: usize) u64 {
    std.debug.assert(index < size_bucket_count);
    self.lock();
    defer self.mutex.unlock();
    return self.sizes[index];
}

/// Maximum simultaneous live requests in this size bucket, including resize. Peaks in different
/// buckets need not occur together; summing them is a bound. index must be less than
/// size_bucket_count; the result is an object count, not bytes.
pub fn sizePeak(self: *Demand, index: usize) usize {
    std.debug.assert(index < size_bucket_count);
    self.lock();
    defer self.mutex.unlock();
    return self.peak_sizes[index];
}

/// Returns successful plus refused request count for an alignment exponent. index must be less than
/// alignment_bucket_count; e.g. 16-byte alignment uses index 4.
pub fn alignmentRequests(self: *Demand, index: usize) u64 {
    std.debug.assert(index < alignment_bucket_count);
    self.lock();
    defer self.mutex.unlock();
    return self.alignments[index];
}

fn lock(self: *Demand) void {
    while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
}

fn recordRequest(self: *Demand, length: usize, alignment: std.mem.Alignment) void {
    std.debug.assert(length > 0);
    const index = std.math.log2_int_ceil(usize, length);
    self.sizes[index] +|= 1;
    self.alignments[@backingInt(alignment)] +|= 1;
}

fn updatePeaks(self: *Demand) void {
    self.totals.peak_allocations = @max(self.totals.peak_allocations, self.totals.live_allocations);
    self.totals.peak_bytes = @max(self.totals.peak_bytes, self.totals.live_bytes);
    self.totals.peak_charged_bytes = @max(
        self.totals.peak_charged_bytes,
        self.totals.live_charged_bytes,
    );
}

fn addLiveSize(self: *Demand, length: usize) void {
    const index = std.math.log2_int_ceil(usize, length);
    self.live_sizes[index] += 1;
    self.peak_sizes[index] = @max(self.peak_sizes[index], self.live_sizes[index]);
}

fn removeLiveSize(self: *Demand, length: usize) void {
    const index = std.math.log2_int_ceil(usize, length);
    std.debug.assert(self.live_sizes[index] > 0);
    self.live_sizes[index] -= 1;
}

test "demand preserves requested/charged peaks and refusal through resize and retirement" {
    const observer = try std.testing.allocator.create(Demand);
    defer std.testing.allocator.destroy(observer);
    observer.* = .{};
    observer.allocated(3, .fromByteUnits(16), 32);
    observer.allocated(8, .fromByteUnits(8), 64);
    observer.refused(9, .fromByteUnits(16));
    observer.resized(3, 17, 32, 48);
    observer.freed(8, 64);
    observer.freed(17, 48);
    const totals = observer.read();
    try std.testing.expectEqual(1, observer.sizePeak(2));
    try std.testing.expectEqual(1, observer.sizePeak(3));
    try std.testing.expectEqual(1, observer.sizePeak(5));
    try std.testing.expectEqual(2, totals.allocations);
    try std.testing.expectEqual(2, totals.releases);
    try std.testing.expectEqual(1, totals.failures);
    try std.testing.expectEqual(1, totals.resizes);
    try std.testing.expectEqual(2, totals.peak_allocations);
    try std.testing.expectEqual(25, totals.peak_bytes);
    try std.testing.expectEqual(112, totals.peak_charged_bytes);
    try std.testing.expectEqual(0, totals.live_allocations);
    try std.testing.expectEqual(0, totals.live_bytes);
    try std.testing.expectEqual(0, totals.live_charged_bytes);
    try std.testing.expectEqual(1, observer.sizeRequests(2));
    try std.testing.expectEqual(1, observer.sizeRequests(3));
    try std.testing.expectEqual(1, observer.sizeRequests(4));
    try std.testing.expectEqual(2, observer.alignmentRequests(4));
}

test "demand records a refused maximum size in the terminal bucket" {
    var observer: Demand = .{};
    observer.refused(std.math.maxInt(usize), .@"1");
    const terminal = size_bucket_count - 1;
    try std.testing.expectEqual(1, observer.sizeRequests(terminal));
    try std.testing.expectEqual(0, observer.sizeRequests(terminal - 1));
    try std.testing.expectEqual(0, observer.sizePeak(terminal));
    try std.testing.expectEqual(1, observer.read().failures);
}
