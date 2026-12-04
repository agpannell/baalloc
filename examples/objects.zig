//! Reserve fixed-size objects once, then use direct calls and the standard adapter together.
const std = @import("std");
const baalloc = @import("baalloc");

const Item = struct { id: u64 };
const options: baalloc.FixedOptions = .{ .alignment = @alignOf(Item) };
const Objects = baalloc.FixedAllocator(@sizeOf(Item), options);

pub fn main() !void {
    const capacity = 16;
    const backing = try std.heap.page_allocator.alignedAlloc(
        u8,
        .fromByteUnits(Objects.buffer_alignment),
        try Objects.requiredBytes(capacity, 1),
    );
    defer std.heap.page_allocator.free(backing);
    var objects: Objects = undefined;
    try objects.init(backing, 1);
    defer objects.deinit();

    const local = objects.thread(0);
    const bytes = local.alloc() orelse return error.OutOfMemory;
    @memset(bytes, 0);
    local.free(bytes);

    const allocator = local.allocator();
    var items: [8]*Item = undefined;
    var acquired: usize = 0;
    defer for (items[0..acquired]) |item| allocator.destroy(item);
    while (acquired < items.len) : (acquired += 1) {
        const item = try allocator.create(Item);
        item.* = .{ .id = acquired };
        items[acquired] = item;
    }
    var total: u64 = 0;
    for (items) |item| total += item.id;
    if (total != 28) return error.UnexpectedPayload;
    std.debug.print("objects: {d} items in a {d}-slot reservation\n", .{ items.len, capacity });
}
