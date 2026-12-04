//! Backing, placement and concurrency tests for the public fixed-object allocator.

const std = @import("std");
const builtin = @import("builtin");
const baalloc = @import("../baalloc.zig");
const FixedAllocator = baalloc.FixedAllocator;

test "x86_64 thread inventory stays within one 64-byte record" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const Thread = FixedAllocator(64, .{ .alignment = 16 }).Thread;
    // Equal size/alignment alone also accepts a 128-byte record. Pin the physical cost and the
    // compact guard/tail/donor placement that keeps independently used handles separated.
    try std.testing.expectEqual(64, @sizeOf(Thread));
    try std.testing.expectEqual(64, @alignOf(Thread));
    try std.testing.expectEqual(0, @offsetOf(Thread, "guard"));
    try std.testing.expectEqual(8, @offsetOf(Thread, "owner"));
    try std.testing.expectEqual(48, @offsetOf(Thread, "tail"));
    try std.testing.expectEqual(56, @offsetOf(Thread, "last_donor"));
}

test "pool alignment supports native-word guarded reservation arithmetic" {
    const allocator = std.testing.allocator;
    inline for (.{
        FixedAllocator(1, .{ .alignment = 1 }),
        FixedAllocator(24, .{ .alignment = 16 }),
        FixedAllocator(257, .{ .alignment = 256 }),
    }) |Objects| {
        const owner = try allocator.create(Objects);
        defer allocator.destroy(owner);
        const required = try Objects.requiredBytes(3, 5);
        // Inferred @max integers can be just wide enough for the alignment itself. Callers need
        // native-word arithmetic for both guard regions and backing.
        const guard_bytes = 2 * Objects.buffer_alignment;
        const backing = try allocator.alignedAlloc(
            u8,
            .fromByteUnits(Objects.buffer_alignment),
            required + guard_bytes,
        );
        defer allocator.free(backing);
        @memset(backing, 0x6d);
        try owner.init(backing[Objects.buffer_alignment..][0..required], 5);
        defer owner.deinit();
        var objects: [3]Objects.Object = undefined;
        for (&objects, 0..) |*object, index| {
            object.* = owner.thread(index).alloc() orelse return error.MissingObject;
            @memset(object.*, @intCast(index + 1));
        }
        try std.testing.expect(owner.thread(4).alloc() == null);
        for (objects, 0..) |object, index| {
            try std.testing.expect(std.mem.allEqual(u8, object, @intCast(index + 1)));
            owner.free(object);
        }
        try std.testing.expect(std.mem.allEqual(u8, backing[0..Objects.buffer_alignment], 0x6d));
        try std.testing.expect(std.mem.allEqual(
            u8,
            backing[Objects.buffer_alignment + required ..],
            0x6d,
        ));
    }
}

test "pool thread metadata fits one cache row" {
    const Objects = FixedAllocator(64, .{ .alignment = 16 });
    try std.testing.expectEqual(@alignOf(Objects.Thread), @sizeOf(Objects.Thread));
}

test "pool skips a locked empty victim before stealing an available cache" {
    const Objects = FixedAllocator(16, .{ .steal_batch_size = 4 });
    const bytes = try std.testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(Objects.buffer_alignment),
        try Objects.requiredBytes(1, 4),
    );
    defer std.testing.allocator.free(bytes);
    var pool: Objects = undefined;
    try pool.init(bytes, 4);
    defer pool.deinit();
    const object = pool.thread(0).alloc().?;
    pool.thread(2).free(object);
    const empty = pool.thread(1);
    empty.guard.lock();
    defer empty.guard.unlock();
    try std.testing.expectEqual(object, pool.thread(0).alloc().?);
    try std.testing.expect(pool.thread(0).alloc() == null);
    pool.thread(3).free(object);
    try std.testing.expectEqual(object, pool.thread(0).alloc().?);
    pool.thread(0).free(object);
}

test "pool reuses an available donor and recovers capacity after that donor empties" {
    const Objects = FixedAllocator(16, .{ .steal_batch_size = 1 });
    const bytes = try std.testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(Objects.buffer_alignment),
        try Objects.requiredBytes(3, 4),
    );
    defer std.testing.allocator.free(bytes);
    var pool: Objects = undefined;
    try pool.init(bytes, 4);
    defer pool.deinit();
    const local = pool.thread(0);
    const first = local.alloc().?;
    const second = local.alloc().?;
    const third = local.alloc().?;
    const donor = pool.thread(3);
    donor.free(first);
    donor.free(second);
    const borrowed = local.alloc().?;
    try std.testing.expectEqual(second, borrowed);
    donor.free(borrowed);
    pool.thread(1).free(third);

    // Both victims are available; the previous donor supplies this request first.
    const reused = local.alloc().?;
    try std.testing.expectEqual(second, reused);
    try std.testing.expectEqual(first, local.alloc().?);
    // The drained preferred cache must not strand the other victim's inventory.
    try std.testing.expectEqual(third, local.alloc().?);
    try std.testing.expect(local.alloc() == null);
    for ([_]Objects.Object{ first, second, third }) |object|
        pool.free(object);
}

test "pool skips a busy preferred donor and recovers it after the guard is released" {
    const Objects = FixedAllocator(16, .{ .steal_batch_size = 1 });
    const bytes = try std.testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(Objects.buffer_alignment),
        try Objects.requiredBytes(2, 4),
    );
    defer std.testing.allocator.free(bytes);
    var pool: Objects = undefined;
    try pool.init(bytes, 4);
    defer pool.deinit();
    const local = pool.thread(0);
    const first = local.alloc().?;
    const second = local.alloc().?;
    const donor = pool.thread(3);
    donor.free(first);
    try std.testing.expectEqual(first, local.alloc().?);
    donor.free(first);
    pool.thread(1).free(second);
    {
        donor.guard.lock();
        defer donor.guard.unlock();
        try std.testing.expectEqual(second, local.alloc().?);
        // The only remaining object is temporarily unavailable; no victim spin is needed.
        try std.testing.expect(local.alloc() == null);
    }
    try std.testing.expectEqual(first, local.alloc().?);
    try std.testing.expect(local.alloc() == null);
    pool.free(first);
    pool.free(second);
}

test "pool recovers all capacity by stealing from idle thread caches" {
    const Objects = FixedAllocator(24, .{ .alignment = 16, .steal_batch_size = 8 });
    const bytes = try std.testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(Objects.buffer_alignment),
        try Objects.requiredBytes(19, 4),
    );
    defer std.testing.allocator.free(bytes);
    var pool: Objects = undefined;
    try pool.init(bytes, 4);
    defer pool.deinit();
    try std.testing.expectEqual(19, pool.layout.capacity);
    var live: [19]Objects.Object = undefined;
    // Seed every slot's free list while leaving its unused range available to peers.
    for (0..4) |index| {
        const object = pool.thread(index).alloc().?;
        pool.thread(index).free(object);
    }
    for (&live, 0..) |*object, index| {
        object.* = pool.thread(0).alloc() orelse return error.MissingFreeObject;
        try std.testing.expectEqual(0, @intFromPtr(object.*) % Objects.object_alignment);
        for (live[0..index]) |preceding|
            try std.testing.expect(preceding != object.*);
        @memset(object.*, @intCast(index + 1));
    }
    for (0..4) |index|
        try std.testing.expect(pool.thread(index).alloc() == null);
    for (live, 0..) |object, index| {
        for (object) |byte|
            try std.testing.expectEqual(@as(u8, @intCast(index + 1)), byte);
        pool.thread(index % 4).free(object);
    }
    // Return ownership can change thread; cache inventory never permanently strands slots.
    for (&live, 0..) |*object, index| object.* = pool.thread(index % 4).alloc().?;
    try std.testing.expect(pool.thread(1).alloc() == null);
    for (live) |object|
        pool.free(object);
    for (&live) |*object| object.* = pool.thread(3).alloc().?;
    for (live) |object|
        pool.thread(2).free(object);
    pool.thread(2).flush();
    try std.testing.expect(pool.thread(2).head == null);
    for (&live) |*object| object.* = pool.thread(0).alloc().?;
    try std.testing.expect(pool.thread(0).alloc() == null);
    for (live) |object|
        pool.free(object);
}

test "pool retains large local returns and flushes them without needing peer guards" {
    const Objects = FixedAllocator(64, .{ .steal_batch_size = 3 });
    const bytes = try std.testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(Objects.buffer_alignment),
        try Objects.requiredBytes(257, 4),
    );
    defer std.testing.allocator.free(bytes);
    const live = try std.testing.allocator.alloc(Objects.Object, 257);
    defer std.testing.allocator.free(live);
    var pool: Objects = undefined;
    try pool.init(bytes, 4);
    defer pool.deinit();
    const local = pool.thread(0);
    for (live) |*object| object.* = local.alloc() orelse return error.MissingFreeObject;
    for (live) |object|
        local.free(object);
    // Ordinary local returns never publish, even far beyond the steal batch size.
    for (&pool.returned) |*returns|
        try std.testing.expect(returns.stack.head.load(.monotonic) == null);
    for (pool.threads[1..]) |*peer|
        peer.guard.lock();
    defer for (pool.threads[1..]) |*peer| peer.guard.unlock();
    for (0..2) |_| {
        for (live, 0..) |*object, index| {
            object.* = local.alloc() orelse return error.MissingLocalReturn;
            for (live[0..index]) |previous|
                try std.testing.expect(previous != object.*);
        }
        try std.testing.expect(local.alloc() == null);
        for (live) |object|
            local.free(object);
        local.flush();
        try std.testing.expect(local.head == null);
    }
}

test "pool flushes detached global chains without publishing allocated tail nodes" {
    const Objects = FixedAllocator(24, .{ .alignment = 16, .steal_batch_size = 3 });
    const bytes = try std.testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(Objects.buffer_alignment),
        try Objects.requiredBytes(17, 3),
    );
    defer std.testing.allocator.free(bytes);
    var pool: Objects = undefined;
    try pool.init(bytes, 3);
    defer pool.deinit();
    const local = pool.thread(0);
    var live: [17]Objects.Object = undefined;
    for (&live) |*object| object.* = local.alloc().?;
    for (live) |object|
        local.free(object);
    // Drain a known-tail list. The old tail is now privately owned and may be overwritten; an empty
    // list must never rely on its remembered pointer.
    for (&live) |*object| {
        object.* = local.alloc().?;
        @memset(object.*, 0xff);
    }
    local.flush();
    for (live) |object|
        pool.free(object);
    // Taking a global chain must forget the unrelated tail from the old list.
    const held = local.alloc().?;
    @memset(held, 0x7b);
    local.flush();
    for (live[0..16], 0..) |*object, index| {
        object.* = pool.thread(2).alloc() orelse return error.StrandedObject;
        try std.testing.expect(object.* != held);
        for (live[0..index]) |previous|
            try std.testing.expect(previous != object.*);
    }
    for (held) |byte|
        try std.testing.expectEqual(0x7b, byte);
    try std.testing.expect(local.alloc() == null);
    for (live[0..16]) |object|
        local.free(object);
    local.free(held);
    local.flush();
    for (&live, 0..) |*object, index| {
        object.* = pool.thread(1).alloc() orelse return error.StrandedObject;
        for (live[0..index]) |previous|
            try std.testing.expect(previous != object.*);
    }
    try std.testing.expect(local.alloc() == null);
    for (live) |object|
        pool.free(object);
}

test "pool skips busy unused ranges and recovers them after their guard is released" {
    const Objects = FixedAllocator(64, .{});
    const bytes = try std.testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(Objects.buffer_alignment),
        try Objects.requiredBytes(3, 4),
    );
    defer std.testing.allocator.free(bytes);
    var pool: Objects = undefined;
    try pool.init(bytes, 4);
    defer pool.deinit();
    const local = pool.thread(0);
    var live: [3]Objects.Object = undefined;
    live[0] = local.alloc().?;
    {
        pool.thread(1).guard.lock();
        defer pool.thread(1).guard.unlock();
        live[1] = local.alloc() orelse return error.MissingUnusedRange;
        try std.testing.expect(local.alloc() == null);
    }
    live[2] = local.alloc() orelse return error.StrandedUnusedRange;
    try std.testing.expect(local.alloc() == null);
    for (live, 0..) |object, index| {
        for (live[0..index]) |previous|
            try std.testing.expect(previous != object);
        pool.free(object);
    }
}

test "pool handles pointer-sized links for tiny objects and one-object steals" {
    const Objects = FixedAllocator(1, .{ .alignment = 1, .steal_batch_size = 1 });
    try std.testing.expectEqual(@sizeOf(usize), Objects.object_stride);
    const bytes = try std.testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(Objects.buffer_alignment),
        try Objects.requiredBytes(3, 5),
    );
    defer std.testing.allocator.free(bytes);
    var pool: Objects = undefined;
    try pool.init(bytes, 5);
    defer pool.deinit();
    const a = pool.thread(0).alloc().?;
    const b = pool.thread(1).alloc().?;
    const c = pool.thread(2).alloc().?;
    try std.testing.expect(pool.thread(3).alloc() == null);
    pool.thread(4).free(b);
    try std.testing.expectEqual(b, pool.thread(3).alloc().?);
    pool.free(a);
    pool.free(b);
    pool.free(c);
}

test "pool shares fresh storage without idle reservations at balanced capacity" {
    const Objects = FixedAllocator(64, .{ .steal_batch_size = 32 });
    const bytes = try std.testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(Objects.buffer_alignment),
        try Objects.requiredBytes(64, 4),
    );
    defer std.testing.allocator.free(bytes);
    const live = try std.testing.allocator.alloc(Objects.Object, 64);
    defer std.testing.allocator.free(live);
    var pool: Objects = undefined;
    try pool.init(bytes, 4);
    defer pool.deinit();
    var acquired: usize = 0;
    defer for (live[0..acquired]) |object| pool.free(object);
    for (0..4) |slot| {
        const local = pool.thread(slot);
        for (live[slot * 16 ..][0..16]) |*object| {
            object.* = local.alloc() orelse return error.MissingFreeObject;
            for (live[0..acquired]) |previous|
                try std.testing.expect(previous != object.*);
            acquired += 1;
        }
        // No early caller reserves unused objects while peers still need their share.
        try std.testing.expect(local.head == null);
    }
    try std.testing.expect(pool.thread(0).alloc() == null);
}

test "pool planning preserves leading and trailing padding around unaligned storage" {
    const Objects = FixedAllocator(65, .{ .alignment = 256 });
    const required = try Objects.requiredBytes(7, 3);
    const bytes = try std.testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(Objects.buffer_alignment),
        required + Objects.buffer_alignment + 7,
    );
    defer std.testing.allocator.free(bytes);
    @memset(bytes, 0xa5);
    const buffer = bytes[1 .. bytes.len - 2];
    const layout = try Objects.plan(buffer, 3);
    try std.testing.expect(layout.capacity >= 7);
    var pool: Objects = undefined;
    try pool.init(buffer, 3);
    defer pool.deinit();
    for (bytes[0 .. 1 + layout.thread_offset]) |byte|
        try std.testing.expectEqual(0xa5, byte);
    for (buffer[layout.used_bytes..]) |byte|
        try std.testing.expectEqual(0xa5, byte);
    const object = pool.thread(0).alloc().?;
    try std.testing.expectEqual(0, @intFromPtr(object) % 256);
    @memset(object, 0x7b);
    pool.free(object);
    try std.testing.expectEqual(0xa5, bytes[0]);
    try std.testing.expectEqual(0xa5, bytes[bytes.len - 1]);
    try std.testing.expectError(
        error.SizeOverflow,
        Objects.requiredBytes(std.math.maxInt(usize), 3),
    );
    try std.testing.expectError(error.InvalidThreadCount, Objects.requiredBytes(1, 0));
}

test "pool initialization refusal preserves live objects and both inventories and buffers" {
    const Objects = FixedAllocator(24, .{ .alignment = 16, .steal_batch_size = 3 });
    const required = try Objects.requiredBytes(7, 3);
    const backing = try std.testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(Objects.buffer_alignment),
        required,
    );
    defer std.testing.allocator.free(backing);
    const rejected = try std.testing.allocator.alloc(u8, required);
    defer std.testing.allocator.free(rejected);
    @memset(rejected, 0xb6);
    var pool: Objects = undefined;
    try pool.init(backing, 3);
    defer pool.deinit();

    var live: [7]Objects.Object = undefined;
    live[0] = pool.thread(0).alloc().?;
    live[1] = pool.thread(2).alloc().?;
    @memset(live[0], 0x4b);
    @memset(live[1], 0x92);
    const shared = pool.thread(0).alloc().?;
    const private = pool.thread(2).alloc().?;
    const shared_address = @intFromPtr(shared);
    const private_address = @intFromPtr(private);
    pool.thread(0).free(shared);
    pool.thread(0).flush();
    pool.thread(2).free(private);
    try std.testing.expectEqual(
        shared_address,
        @intFromPtr(pool.returned[0].stack.head.load(.monotonic)),
    );
    try std.testing.expectEqual(private_address, @intFromPtr(pool.thread(2).head));
    const saved = pool.layout;
    const refusals = [_]struct {
        length: usize,
        slots: usize,
        failure: Objects.InitError,
    }{
        .{ .length = rejected.len, .slots = 0, .failure = error.InvalidThreadCount },
        .{ .length = 1, .slots = 3, .failure = error.BufferTooSmall },
        .{ .length = rejected.len, .slots = std.math.maxInt(usize), .failure = error.SizeOverflow },
    };
    for (refusals) |refusal| {
        try std.testing.expectError(
            refusal.failure,
            pool.init(rejected[0..refusal.length], refusal.slots),
        );
        try std.testing.expectEqual(saved, pool.layout);
        try std.testing.expectEqual(
            shared_address,
            @intFromPtr(pool.returned[0].stack.head.load(.monotonic)),
        );
        try std.testing.expectEqual(private_address, @intFromPtr(pool.thread(2).head));
        for (rejected) |byte|
            try std.testing.expectEqual(0xb6, byte);
    }

    for (live[2..], 2..) |*object, index| {
        object.* = pool.thread(index % 3).alloc() orelse return error.MissingFreeObject;
        for (live[0..index]) |previous|
            try std.testing.expect(previous != object.*);
    }
    for (0..3) |index|
        try std.testing.expect(pool.thread(index).alloc() == null);
    for (live[0]) |byte|
        try std.testing.expectEqual(0x4b, byte);
    for (live[1]) |byte|
        try std.testing.expectEqual(0x92, byte);
    for (live) |object|
        pool.free(object);
}

test "pool refuses backing that overlaps the owner before changing bytes" {
    const Objects = FixedAllocator(24, .{});
    const backing = try std.testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(@max(Objects.buffer_alignment, @alignOf(Objects))),
        @sizeOf(Objects) + try Objects.requiredBytes(1, 1),
    );
    defer std.testing.allocator.free(backing);
    @memset(backing, 0xb6);
    const pool: *Objects = @ptrCast(backing.ptr);
    try std.testing.expectError(error.OverlappingOwner, pool.init(backing, 1));
    for (backing) |byte|
        try std.testing.expectEqual(0xb6, byte);
}

test "pool accepts metadata-only backing with zero object capacity" {
    const Objects = FixedAllocator(16, .{});
    const bytes = try std.testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(Objects.buffer_alignment),
        try Objects.requiredBytes(0, 2),
    );
    defer std.testing.allocator.free(bytes);
    var pool: Objects = undefined;
    try pool.init(bytes, 2);
    defer pool.deinit();
    try std.testing.expectEqual(0, pool.layout.capacity);
    try std.testing.expect(pool.thread(0).alloc() == null);
    try std.testing.expectError(error.OutOfMemory, pool.thread(1).allocator().create(u8));
    pool.thread(0).flush();
}

fn checkBackingOffsets(comptime size: usize, comptime options: baalloc.FixedOptions) !void {
    const Objects = FixedAllocator(size, options);
    const owner = try std.testing.allocator.create(Objects);
    defer std.testing.allocator.destroy(owner);
    const padding = Objects.buffer_alignment - 1;
    for ([_]usize{ 1, 3, 9 }) |slots| {
        for ([_]usize{ 0, 1, 7 }) |capacity| {
            const required = try Objects.requiredBytes(capacity, slots);
            const backing = try std.testing.allocator.alignedAlloc(
                u8,
                .fromByteUnits(Objects.buffer_alignment),
                required + 2 * padding,
            );
            defer std.testing.allocator.free(backing);
            const live = try std.testing.allocator.alloc(
                Objects.Object,
                (required + padding) / Objects.object_stride,
            );
            defer std.testing.allocator.free(live);

            const exact = try Objects.plan(backing[0..required], slots);
            try std.testing.expectEqual(capacity, exact.capacity);
            try std.testing.expectError(
                error.BufferTooSmall,
                Objects.plan(backing[0 .. (try Objects.requiredBytes(0, slots)) - 1], slots),
            );
            // Check every address residue, including the worst possible leading padding. The
            // unaligned reservation promises at least the requested capacity; extra space may
            // become complete slots for smaller object strides.
            for (0..Objects.buffer_alignment) |offset| {
                @memset(backing, 0xa5);
                const buffer = backing[offset .. offset + required + padding];
                const layout = try Objects.plan(buffer, slots);
                try std.testing.expect(layout.capacity >= capacity);
                for (backing) |byte|
                    try std.testing.expectEqual(0xa5, byte);
                try owner.init(buffer, slots);
                defer owner.deinit();
                try std.testing.expectEqual(layout, owner.layout);

                for (0..slots) |index| {
                    if (owner.thread(index).alloc()) |object| owner.thread(index).free(object);
                }
                const objects = live[0..layout.capacity];
                for (objects, 0..) |*object, index| {
                    object.* = owner.thread(0).alloc() orelse return error.MissingFreeObject;
                    const address = @intFromPtr(object.*);
                    try std.testing.expectEqual(0, address % options.alignment);
                    try std.testing.expectEqual(0, address % @alignOf(usize));
                    try std.testing.expect(
                        address >= @intFromPtr(buffer.ptr) + layout.object_offset,
                    );
                    try std.testing.expect(address + size <= @intFromPtr(buffer.ptr) + buffer.len);
                    for (objects[0..index]) |previous|
                        try std.testing.expect(previous != object.*);
                    @memset(object.*, @intCast(index % 251 + 1));
                }
                for (0..slots) |index|
                    try std.testing.expect(owner.thread(index).alloc() == null);
                for (objects, 0..) |object, index| {
                    for (object) |byte|
                        try std.testing.expectEqual(@as(u8, @intCast(index % 251 + 1)), byte);
                    owner.thread(index % slots).free(object);
                }
                for (0..slots) |index|
                    owner.thread(index).flush();
                for (objects, 0..) |*object, index| {
                    object.* = owner.thread(
                        slots - 1,
                    ).alloc() orelse return error.MissingFreeObject;
                    for (objects[0..index]) |previous|
                        try std.testing.expect(previous != object.*);
                }
                try std.testing.expect(owner.thread(0).alloc() == null);
                for (objects) |object|
                    owner.free(object);

                for (backing[0 .. offset + layout.thread_offset]) |byte|
                    try std.testing.expectEqual(0xa5, byte);
                for (backing[offset + layout.used_bytes ..]) |byte|
                    try std.testing.expectEqual(0xa5, byte);
            }
        }
    }
}

test "pool aligned reservations are exact and padded backing recovers capacity at every offset" {
    try checkBackingOffsets(1, .{ .alignment = 1, .steal_batch_size = 1 });
    try checkBackingOffsets(13, .{ .alignment = 16, .steal_batch_size = 3 });
    try checkBackingOffsets(65, .{ .alignment = 256 });
    try checkBackingOffsets(128, .{ .alignment = 64, .steal_batch_size = 8 });
}

test "pool Allocator distinguishes zero bytes from sentinel storage and releases zero resizes" {
    const Objects = FixedAllocator(1, .{ .alignment = 1, .steal_batch_size = 1 });
    const backing = try std.testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(Objects.buffer_alignment),
        try Objects.requiredBytes(1, 2),
    );
    defer std.testing.allocator.free(backing);
    var pool: Objects = undefined;
    try pool.init(backing, 2);
    defer pool.deinit();
    const allocator = pool.thread(0).allocator();

    const empty = try allocator.alignedAlloc(u8, .fromByteUnits(256), 0);
    try std.testing.expectEqual(0, @intFromPtr(empty.ptr) % 256);
    allocator.free(empty);
    const no_bytes = try allocator.create(void);
    allocator.destroy(no_bytes);
    var empty_elements = try allocator.alloc(struct {}, 3);
    try std.testing.expect(allocator.resize(empty_elements, 5));
    empty_elements.len = 5;
    const remapped_empty = allocator.remap(empty_elements, 7) orelse return error.ExpectedRemap;
    try std.testing.expectEqual(7, remapped_empty.len);
    allocator.free(remapped_empty);
    try std.testing.expectError(error.OutOfMemory, allocator.allocSentinel(u8, 1, 0x5a));
    const sentinel = try allocator.allocSentinel(u8, 0, 0x5a);
    try std.testing.expectEqual(0, sentinel.len);
    try std.testing.expectEqual(0x5a, sentinel.ptr[0]);
    try std.testing.expectError(error.OutOfMemory, allocator.alloc(u8, 1));
    pool.thread(1).allocator().free(sentinel);

    const first = try allocator.alloc(u8, 1);
    first[0] = 0x42;
    try std.testing.expect(allocator.resize(first, 0));
    const second = try allocator.alloc(u8, 1);
    const remapped = allocator.remap(second, 0).?;
    try std.testing.expectEqual(0, remapped.len);
    allocator.free(remapped);
    const recovered = pool.thread(1).alloc() orelse return error.MissingFreeObject;
    try std.testing.expect(pool.thread(0).alloc() == null);
    pool.free(recovered);
}

test "pool Allocator supports in-place resize and remap and preserves refused requests" {
    const Objects = FixedAllocator(64, .{ .alignment = 32 });
    const bytes = try std.testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(Objects.buffer_alignment),
        try Objects.requiredBytes(2, 2),
    );
    defer std.testing.allocator.free(bytes);
    var pool: Objects = undefined;
    try pool.init(bytes, 2);
    defer pool.deinit();
    const allocator = pool.thread(0).allocator();
    try std.testing.expectError(error.OutOfMemory, allocator.alloc(u8, 65));
    try std.testing.expectError(
        error.OutOfMemory,
        allocator.alignedAlloc(u8, .fromByteUnits(64), 1),
    );
    const empty = try allocator.alloc(u8, 0);
    allocator.free(empty);
    var value = try allocator.alignedAlloc(u8, .fromByteUnits(32), 7);
    @memset(value, 0x6c);
    const address = value.ptr;
    try std.testing.expect(allocator.resize(value, 48));
    value.len = 48;
    value = allocator.remap(value, 64).?;
    try std.testing.expectEqual(address, value.ptr);
    try std.testing.expect(!allocator.resize(value, 65));
    try std.testing.expect(allocator.remap(value, 65) == null);
    try std.testing.expectError(error.OutOfMemory, allocator.realloc(value, 65));
    for (value[0..7]) |byte|
        try std.testing.expectEqual(0x6c, byte);
    const other = pool.thread(1).alloc().?;
    try std.testing.expectError(error.OutOfMemory, allocator.create(u8));
    pool.thread(1).allocator().free(value);
    const replacement = try allocator.create(u64);
    replacement.* = 42;
    allocator.destroy(replacement);
    pool.free(other);
}

fn checkConcurrent(
    comptime mode: enum { distinct, shared, cross_handle, global },
    comptime steal_batch_size: usize,
) !void {
    const Objects = FixedAllocator(32, .{ .steal_batch_size = steal_batch_size });
    const worker_count = 4;
    const Fixture = struct {
        const Self = @This();
        owner: Objects,
        seen: []std.atomic.Value(bool),
        failed: std.atomic.Value(bool) = .init(false),
        start: std.Io.Event = .unset,
        allocations: [worker_count]usize = @splat(0),

        fn release(self: *Self, local: *Objects.Thread, object: Objects.Object, global: bool) void {
            const index = (@intFromPtr(
                object,
            ) - @intFromPtr(self.owner.objects.ptr)) / Objects.object_stride;
            if (!self.seen[index].swap(false, .acq_rel)) self.failed.store(true, .monotonic);
            if (global) self.owner.free(object) else local.free(object);
        }

        fn run(self: *Self, slot: usize) void {
            self.start.waitUncancelable(std.testing.io);
            const local = self.owner.thread(if (mode == .shared) 0 else slot);
            const destination = if (mode == .cross_handle) self.owner.thread(
                (slot + 1) % self.owner.threads.len,
            ) else local;
            const allocator = local.allocator();
            var retained: [7]Objects.Object = undefined;
            var count: usize = 0;
            var allocations: usize = 0;
            for (0..20000) |iteration| {
                if (self.failed.load(.monotonic)) break;
                const object: ?Objects.Object = if (iteration % 2 == 0) local
                    .alloc() else if (allocator.create(
                    [32]u8,
                )) |value| @alignCast(value) else |_| null;
                if (object) |value| {
                    const index = (@intFromPtr(
                        value,
                    ) - @intFromPtr(self.owner.objects.ptr)) / Objects.object_stride;
                    if (self.seen[index].swap(true, .acq_rel)) {
                        self.failed.store(true, .monotonic);
                        break;
                    }
                    @memset(value, @intCast(slot + 1));
                    retained[count] = value;
                    count += 1;
                    allocations += 1;
                }
                if (count == retained.len or object == null or iteration % 3 == 0) {
                    if (count == 0) continue;
                    count -= 1;
                    const value = retained[count];
                    for (value) |byte| if (byte != slot + 1) {
                        self.failed.store(true, .monotonic);
                    };
                    self.release(destination, value, mode == .global or iteration % 5 == 0);
                }
            }
            for (retained[0..count]) |value|
                self.release(destination, value, mode == .global);
            local.flush();
            self.allocations[slot] = allocations;
        }
    };
    const capacity = 23;
    const bytes = try std.testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(Objects.buffer_alignment),
        try Objects.requiredBytes(capacity, worker_count),
    );
    defer std.testing.allocator.free(bytes);
    const fixture = try std.testing.allocator.create(Fixture);
    defer std.testing.allocator.destroy(fixture);
    const seen = try std.testing.allocator.alloc(std.atomic.Value(bool), capacity);
    defer std.testing.allocator.free(seen);
    for (seen) |*value| value.* = .init(false);
    fixture.* = .{ .owner = undefined, .seen = seen };
    try fixture.owner.init(bytes, worker_count);
    defer fixture.owner.deinit();
    var threads: [worker_count]std.Thread = undefined;
    var started: usize = 0;
    {
        defer {
            fixture.start.set(std.testing.io);
            for (threads[0..started]) |worker|
                worker.join();
        }
        for (&threads, 0..) |*worker, index| {
            worker.* = try std.Thread.spawn(.{}, Fixture.run, .{ fixture, index });
            started += 1;
        }
    }
    try std.testing.expect(!fixture.failed.load(.monotonic));
    for (fixture.allocations, 0..) |count, worker| {
        if (count != 0) continue;
        std.debug.print("Fixed allocator worker {d} made no allocations\n", .{worker});
        return error.WorkerMadeNoProgress;
    }
    for (seen) |*value|
        try std.testing.expect(!value.load(.monotonic));
    var objects: [capacity]Objects.Object = undefined;
    for (&objects, 0..) |*object, index| {
        object.* = fixture.owner.thread(0).alloc() orelse return error.MissingFreeObject;
        for (objects[0..index]) |previous|
            try std.testing.expect(previous != object.*);
    }
    try std.testing.expect(fixture.owner.thread(0).alloc() == null);
    for (objects) |object|
        fixture.owner.free(object);
}

test "pool concurrent callers steal and return without duplicate live objects" {
    try checkConcurrent(.distinct, 8);
}

test "pool serializes concurrent callers of one shared allocator handle" {
    try checkConcurrent(.shared, 8);
}

test "pool cross-handle returns preserve live objects with single-object steals" {
    try checkConcurrent(.cross_handle, 1);
}

test "pool cross-handle returns preserve live objects with odd-sized steals" {
    try checkConcurrent(.cross_handle, 3);
}

test "pool cross-handle returns preserve live objects when steal batches exceed capacity" {
    try checkConcurrent(.cross_handle, 32);
}

test "pool reuses a slot returned through another thread's handle" {
    const Objects = FixedAllocator(32, .{});
    const backing = try std.testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(Objects.buffer_alignment),
        try Objects.requiredBytes(1, 2),
    );
    defer std.testing.allocator.free(backing);
    var pool: Objects = undefined;
    try pool.init(backing, 2);
    defer pool.deinit();

    const Handoff = struct {
        source: *Objects.Thread,
        ready: std.Io.Event = .unset,
        released: std.Io.Event = .unset,
        object: ?Objects.Object = null,
        replacement: ?Objects.Object = null,

        fn run(self: *@This()) void {
            self.object = self.source.alloc();
            if (self.object) |object| @memset(object, 0x3c);
            self.ready.set(std.testing.io);
            self.released.waitUncancelable(std.testing.io);
            self.replacement = self.source.alloc();
        }
    };
    var handoff: Handoff = .{ .source = pool.thread(0) };
    const returned_address = transfer: {
        const producer = try std.Thread.spawn(.{}, Handoff.run, .{&handoff});
        defer {
            handoff.released.set(std.testing.io);
            producer.join();
        }
        handoff.ready.waitUncancelable(std.testing.io);
        const object = handoff.object orelse return error.MissingFreeObject;
        for (object) |byte| try std.testing.expectEqual(0x3c, byte);
        const address = @intFromPtr(object);
        pool.thread(1).free(object);
        break :transfer address;
    };
    const replacement = handoff.replacement orelse return error.MissingFreeObject;
    defer pool.free(replacement);
    try std.testing.expectEqual(returned_address, @intFromPtr(replacement));
}

test "pool concurrent global returns preserve every slot across return heads" {
    try checkConcurrent(.global, 3);
}

test "pool recovers global returns with non-power-of-two thread counts" {
    const Objects = FixedAllocator(24, .{ .steal_batch_size = 1 });
    for ([_]usize{ 1, 2, 3, 5, 9 }) |thread_count| {
        const bytes = try std.testing.allocator.alignedAlloc(
            u8,
            .fromByteUnits(Objects.buffer_alignment),
            try Objects.requiredBytes(17, thread_count),
        );
        defer std.testing.allocator.free(bytes);
        var pool: Objects = undefined;
        try pool.init(bytes, thread_count);
        defer pool.deinit();
        var live: [17]Objects.Object = undefined;
        for (&live, 0..) |*object, index| object.* = pool.thread(index % thread_count).alloc().?;
        try std.testing.expect(pool.thread(0).alloc() == null);
        for (live) |object|
            pool.free(object);
        if (thread_count >= 3) {
            // An odd stride must spread single returns across every active head, including the
            // fourth head of a pool with only three thread slots.
            for (&pool.returned) |*returns|
                try std.testing.expect(returns.stack.head.load(.monotonic) != null);
        }
        for (&live, 0..) |*object, index| {
            object.* = pool.thread(0).alloc() orelse return error.MissingGlobalReturn;
            for (live[0..index]) |previous|
                try std.testing.expect(previous != object.*);
        }
        try std.testing.expect(pool.thread(0).alloc() == null);
        for (live) |object|
            pool.free(object);
    }
}
