//! Borrow a mixed-size region and observe its live storage without a fallback allocator.
const std = @import("std");
const baalloc = @import("baalloc");

pub fn main() !void {
    var backing: [4096]u8 align(64) = undefined;
    var region = baalloc.BlockAllocator.init(&backing);
    var demand: baalloc.Demand = .{};
    region.demand = &demand;
    const allocator = region.allocator();
    {
        const label = try allocator.dupe(u8, "bounded scratch");
        defer allocator.free(label);
        const values = try allocator.alloc(u32, 128);
        defer allocator.free(values);
        for (values, 0..) |*value, index| value.* = @intCast(index);
        if (!std.mem.eql(u8, label, "bounded scratch") or values[127] != 127) {
            return error.UnexpectedPayload;
        }
    }
    const retired = region.stats();
    if (retired.live_allocations != 0 or retired.largest_free_block != retired.capacity) {
        return error.IncompleteRecovery;
    }
    const observed = demand.read();
    std.debug.print(
        "blocks: {d} allocations, {d} peak charged bytes, {d} bytes recovered\n",
        .{ observed.allocations, observed.peak_charged_bytes, retired.free_bytes },
    );
}
