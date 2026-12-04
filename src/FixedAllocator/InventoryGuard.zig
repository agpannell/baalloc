//! Inventory guard and availability hint for a fixed allocator handle.

const std = @import("std");
const InventoryGuard = @This();

held: std.atomic.Value(bool) = .init(false),
// Skip empty victims without locking. Inventory remains guarded; this hint changes only at
// empty/nonempty transitions and needs no word alignment.
may_have_inventory: std.atomic.Value(bool) = .init(false),

pub fn tryLock(self: *InventoryGuard) bool {
    // A spurious weak failure could strand a quiescent cache; use strong for this probe.
    return self.held.cmpxchgStrong(false, true, .acquire, .monotonic) == null;
}

pub fn lock(self: *InventoryGuard) void {
    while (true) {
        if (self.held.cmpxchgWeak(false, true, .acquire, .monotonic) == null) {
            @branchHint(.likely);
            return;
        }
        while (self.held.load(.monotonic)) std.atomic.spinLoopHint();
    }
}

pub fn unlock(self: *InventoryGuard) void {
    self.held.store(false, .release);
}
