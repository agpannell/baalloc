//! Plan the exact backing regions used by a size-class heap.

const std = @import("std");
const Heap = @import("../SizeClassAllocator.zig");
const PagePool = @import("../PagePool.zig");
const slot_groups = @import("slot_groups.zig");
const spans = @import("spans.zig");

const Thread = Heap.Thread;
const Span = spans.Span;
const SlotGroup = slot_groups.SlotGroup;
const SharedGroup = slot_groups.SharedGroup;
const SpanReturns = spans.SpanReturns;
const Layout = Heap.Layout;
const LayoutError = Heap.LayoutError;
const page_size = Heap.page_size;
const span_size = Heap.span_size;
const buffer_alignment = Heap.buffer_alignment;
const pages_per_span = spans.pages_per_span;
const full_start_classes = spans.full_start_classes;

// Leave small reservations with padding-only metadata. Larger arenas can budget for the working set
// of a handle that uses many size classes at once.
const full_spans_per_handle_for_growth_budget = 6;
const growth_descriptors_per_handle = 16;

const BackingLayout = struct {
    layout: Layout,
    shared: if (SlotGroup.enabled) SharedRegions else void,

    const SharedRegions = struct {
        groups_offset: usize,
        extensions_offset: usize,
        extension_count: usize,
    };
};

pub fn planBacking(buffer: []const u8, thread_count: usize) LayoutError!BackingLayout {
    if (thread_count == 0) return error.InvalidThreadCount;
    const start = @intFromPtr(buffer.ptr);
    _ = std.math.add(usize, start, buffer.len) catch return error.SizeOverflow;
    const empty = try layoutFor(start, 0, thread_count);
    if (empty.layout.used_bytes > buffer.len) return error.BufferTooSmall;

    var low: usize = 0;
    var high = (buffer.len - empty.layout.used_bytes) / page_size;
    while (low < high) {
        const middle = low + (high - low) / 2 + 1;
        const candidate = layoutFor(start, middle, thread_count) catch {
            high = middle - 1;
            continue;
        };
        if (candidate.layout.used_bytes <= buffer.len) {
            low = middle;
        } else {
            high = middle - 1;
        }
    }
    return layoutFor(start, low, thread_count);
}

pub fn layoutFor(
    start: usize,
    page_count: usize,
    thread_count: usize,
) error{SizeOverflow}!BackingLayout {
    var cursor = start;
    const thread_offset = try place(
        &cursor,
        @alignOf(Thread),
        @sizeOf(Thread),
        thread_count,
    ) - start;
    // Keep shared groups beside their handles so ordinary handle records can stay compact.
    const groups_offset = if (SlotGroup.enabled) try place(
        &cursor,
        @alignOf(SharedGroup),
        @sizeOf(SharedGroup),
        thread_count,
    ) - start else 0;
    // Every assigned or retiring small span holds a complete disjoint run. Direct runs use map
    // heads, so they do not need a return stack or consume a small-span descriptor.
    const full_span_count = page_count / pages_per_span;
    const budget = if (full_span_count / thread_count >= full_spans_per_handle_for_growth_budget)
        @min(
            thread_count *| growth_descriptors_per_handle,
            page_count - full_span_count,
        )
    else
        0;
    const span_count = full_span_count + budget;
    const span_offset = try place(&cursor, @alignOf(Span), @sizeOf(Span), span_count) - start;
    const page_map_offset = try place(
        &cursor,
        @alignOf(PagePool.Page),
        @sizeOf(PagePool.Page),
        page_count,
    ) - start;
    const extension_count = if (SlotGroup.enabled) SharedGroup.Extension.countForHandles(
        thread_count,
    ) else 0;
    const extensions_offset = if (SlotGroup.enabled) try place(
        &cursor,
        @alignOf(SharedGroup.Extension),
        @sizeOf(SharedGroup.Extension),
        extension_count,
    ) - start else 0;
    const metadata_end = cursor - start;
    const data_offset = try place(&cursor, buffer_alignment, page_size, page_count) - start;
    const spare = if (page_count > full_start_classes * pages_per_span) @min(
        (data_offset - metadata_end) / @sizeOf(Span),
        page_count - span_count,
    ) else 0;
    // A descriptor's size is a multiple of both following region alignments. Extra descriptors
    // shift both regions by the same distance while staying inside the padding before the data.
    comptime {
        std.debug.assert(@sizeOf(Span) % @alignOf(PagePool.Page) == 0);
        std.debug.assert(@sizeOf(Span) % @alignOf(SharedGroup.Extension) == 0);
    }
    const added_bytes = spare * @sizeOf(Span);
    return .{
        .layout = .{
            .thread_offset = thread_offset,
            .thread_count = thread_count,
            .span_offset = span_offset,
            .span_count = span_count + spare,
            .page_map_offset = page_map_offset + added_bytes,
            .page_count = page_count,
            .data_offset = data_offset,
            .data_bytes = cursor - start - data_offset,
            .used_bytes = cursor - start,
        },
        .shared = if (SlotGroup.enabled) .{
            .groups_offset = groups_offset,
            .extensions_offset = extensions_offset + added_bytes,
            .extension_count = extension_count,
        } else {},
    };
}

fn place(cursor: *usize, alignment: usize, size: usize, count: usize) error{SizeOverflow}!usize {
    const rounded = std.math.add(usize, cursor.*, alignment - 1) catch return error.SizeOverflow;
    const address = rounded & ~(alignment - 1);
    const bytes = std.math.mul(usize, size, count) catch return error.SizeOverflow;
    cursor.* = std.math.add(usize, address, bytes) catch return error.SizeOverflow;
    return address;
}

test "size-class metadata starts at its required alignment" {
    try std.testing.expectEqual(usize, @TypeOf(page_size));
    try std.testing.expectEqual(usize, @TypeOf(span_size));
    try std.testing.expectEqual(64, @alignOf(Thread));
    try std.testing.expectEqual(64, @alignOf(Span));
    try std.testing.expectEqual(64, @sizeOf(SpanReturns.Lane));
    try std.testing.expectEqual(0, @offsetOf(Thread, "mutex"));
    try std.testing.expectEqual(0, @offsetOf(Span, "returns"));
    try std.testing.expectEqual(16, pages_per_span);
}

// Carve real aligned regions with the SDK's independent allocator. A one-byte marker makes zero
// length regions consume alignment padding too. The ample scratch never contains initialized
// metadata: these allocator calls only move the independent cursor.
fn referenceRegion(arena: *std.heap.FixedBufferAllocator, comptime T: type, count: usize) !usize {
    const bytes = count * @sizeOf(T);
    const region = arena.allocator().rawAlloc(
        @max(bytes, 1),
        .of(T),
        @returnAddress(),
    ) orelse return error.OutOfMemory;
    const offset = @intFromPtr(region) - @intFromPtr(arena.buffer.ptr);
    arena.end_index = offset + bytes;
    return offset;
}

const ReferenceLayout = struct { layout: Layout, group_offset: ?usize, extension_offset: ?usize };

pub fn referenceLayout(buffer: []u8, thread_count: usize, page_count: usize) !ReferenceLayout {
    const ordinary = page_count / 16;
    const count = if (ordinary / thread_count >= 6) @min(
        ordinary + thread_count * 16,
        page_count,
    ) else ordinary;
    var result = try referenceLayoutWithDescriptors(buffer, thread_count, page_count, count);
    if (page_count < 65) return result;
    while (result.layout.span_count < page_count) {
        const next = referenceLayoutWithDescriptors(
            buffer,
            thread_count,
            page_count,
            result.layout.span_count + 1,
        ) catch break;
        if (next.layout.data_offset != result.layout.data_offset) break;
        result = next;
    }
    return result;
}

fn referenceLayoutWithDescriptors(
    buffer: []u8,
    thread_count: usize,
    page_count: usize,
    span_count: usize,
) !ReferenceLayout {
    var arena = std.heap.FixedBufferAllocator.init(buffer);
    const thread_offset = try referenceRegion(&arena, Thread, thread_count);
    const group_offset = if (SlotGroup.enabled) try referenceRegion(
        &arena,
        SharedGroup,
        thread_count,
    ) else null;
    const span_offset = try referenceRegion(&arena, Span, span_count);
    const page_map_offset = try referenceRegion(&arena, PagePool.Page, page_count);
    const extension_offset = if (SlotGroup.enabled) try referenceRegion(
        &arena,
        SharedGroup.Extension,
        (thread_count + 3) / 4,
    ) else null;
    const marker = arena.allocator().rawAlloc(
        1,
        .fromByteUnits(8192),
        @returnAddress(),
    ) orelse return error.OutOfMemory;
    const data_offset = @intFromPtr(marker) - @intFromPtr(buffer.ptr);
    return .{
        .layout = .{
            .thread_offset = thread_offset,
            .thread_count = thread_count,
            .span_offset = span_offset,
            .span_count = span_count,
            .page_map_offset = page_map_offset,
            .page_count = page_count,
            .data_offset = data_offset,
            .data_bytes = page_count * 4096,
            .used_bytes = data_offset + page_count * 4096,
        },
        .group_offset = group_offset,
        .extension_offset = extension_offset,
    };
}

test "reservation sizing funds real typed metadata and page-rounded data" {
    const buffer = try std.testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(buffer_alignment),
        2 * 1024 * 1024,
    );
    defer std.testing.allocator.free(buffer);
    @memset(buffer, 0xa5);
    for ([_]usize{ 1, 2, 3, 12 }) |thread_count| {
        for ([_]usize{
            0,   1,   15,  16,  17, 31, 32, 33, 63, 64, 65, 127, 128, 129, 191, 192, 193, 255, 256,
            257, 383, 384, 385,
        }) |page_count| {
            const expected = (try referenceLayout(buffer, thread_count, page_count)).layout;
            const required = try Heap.requiredBytes(page_count * 4096, thread_count);
            try std.testing.expectEqual(expected.used_bytes, required);
            try std.testing.expectEqualDeep(
                expected,
                try Heap.plan(buffer[0..required], thread_count),
            );
            if (page_count == 0) {
                try std.testing.expectError(
                    error.BufferTooSmall,
                    Heap.plan(buffer[0 .. required - 1], thread_count),
                );
            } else {
                try std.testing.expect(
                    (try Heap.plan(
                        buffer[0 .. required - 1],
                        thread_count,
                    )).page_count < page_count,
                );
                try std.testing.expectEqual(
                    required,
                    try Heap.requiredBytes(page_count * 4096 - 1, thread_count),
                );
            }
        }
    }
    try std.testing.expectEqual(try Heap.requiredBytes(4096, 1), try Heap.requiredBytes(1, 1));
    for (buffer) |byte|
        try std.testing.expectEqual(0xa5, byte);
}

test "existing backing plans match brute force across metadata and alignment boundaries" {
    const buffer = try std.testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(buffer_alignment),
        2 * 1024 * 1024,
    );
    defer std.testing.allocator.free(buffer);
    @memset(buffer, 0xb6);
    for ([_]usize{ 0, 1, 7, 63, 64, 65, 4095, 4096, 4097, 8191 }) |offset| {
        const backing = buffer[offset..];
        for ([_]usize{ 1, 2, 3, 12 }) |thread_count| {
            for ([_]usize{
                0,   1,   15,  16,  17,  31, 32, 33, 63, 64, 65, 127, 128, 129, 191, 192, 193, 255,
                256, 257, 383, 384, 385,
            }) |boundary| {
                const reference = try referenceLayout(backing, thread_count, boundary);
                const threshold = reference.layout.used_bytes;
                for ([_]usize{ threshold - 1, threshold, threshold + 1 }) |length| {
                    var expected: ?ReferenceLayout = null;
                    for (0..length / 4096 + 1) |page_count| {
                        const candidate = try referenceLayout(backing, thread_count, page_count);
                        if (candidate.layout.used_bytes <= length) expected = candidate;
                    }
                    if (expected) |layout| {
                        const actual = try planBacking(backing[0..length], thread_count);
                        try std.testing.expectEqualDeep(layout.layout, actual.layout);
                        if (SlotGroup.enabled) {
                            try std.testing.expectEqual(
                                layout.group_offset.?,
                                actual.shared.groups_offset,
                            );
                            try std.testing.expectEqual(
                                layout.extension_offset.?,
                                actual.shared.extensions_offset,
                            );
                        }
                        try checkRegions(backing[0..length], actual);
                    } else {
                        try std.testing.expectError(
                            error.BufferTooSmall,
                            Heap.plan(backing[0..length], thread_count),
                        );
                    }
                }
            }
        }
    }
    for (buffer) |byte|
        try std.testing.expectEqual(0xb6, byte);
}

test "layout funds extension and descriptor transitions at their actual addresses" {
    const buffer = try std.testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(buffer_alignment),
        8 * 1024 * 1024,
    );
    defer std.testing.allocator.free(buffer);
    if (SlotGroup.enabled) try std.testing.expectEqual(1344, @sizeOf(SharedGroup.Extension));
    const cases = [_]struct {
        handles: usize,
        pages: usize,
    }{
        .{ .handles = 4, .pages = 33 },
        .{ .handles = 5, .pages = 33 },
        .{ .handles = 12, .pages = 1151 },
        .{ .handles = 12, .pages = 1152 },
        .{ .handles = 12, .pages = 1153 },
    };
    for ([_]usize{ 0, 1, 8191 }) |offset| {
        const buffer_at_offset = buffer[offset..];
        const start = @intFromPtr(buffer_at_offset.ptr);
        for (cases) |case| {
            const expected = try referenceLayout(buffer_at_offset, case.handles, case.pages);
            const backing = buffer_at_offset[0..expected.layout.used_bytes];
            try std.testing.expectEqualDeep(expected.layout, try Heap.plan(backing, case.handles));
            const short = try Heap.plan(backing[0 .. backing.len - 1], case.handles);
            try std.testing.expect(short.page_count < case.pages);
            if (offset == 0) {
                try std.testing.expectEqual(
                    backing.len,
                    try Heap.requiredBytes(case.pages * 4096, case.handles),
                );
            }

            var owner: Heap = undefined;
            try owner.init(backing, case.handles, null);
            defer owner.deinit();
            try std.testing.expectEqual(expected.layout.span_count, owner.spans.len);
            if (SlotGroup.enabled) {
                try std.testing.expectEqual((case.handles + 3) / 4, owner.shared_extensions.len);
                try std.testing.expectEqual(
                    expected.extension_offset.?,
                    @intFromPtr(owner.shared_extensions.ptr) - start,
                );
                const groups_start = start + expected.group_offset.?;
                for (owner.threads, 0..) |handle, index|
                    try std.testing.expectEqual(
                        groups_start + index * @sizeOf(SharedGroup),
                        @intFromPtr(handle.slot_group.shared_group),
                    );
            }
        }
    }
}

fn checkRegions(buffer: []const u8, planned: BackingLayout) !void {
    const layout = planned.layout;
    const starts = [_]usize{
        layout.thread_offset,
        if (SlotGroup.enabled) planned.shared.groups_offset else layout.span_offset,
        layout.span_offset,
        layout.page_map_offset,
        if (SlotGroup.enabled) planned.shared.extensions_offset else layout.data_offset,
        layout.data_offset,
    };
    const lengths = [_]usize{
        @sizeOf(Thread) * layout.thread_count,
        if (SlotGroup.enabled) @sizeOf(SharedGroup) * layout.thread_count else 0,
        @sizeOf(Span) * layout.span_count,
        @sizeOf(PagePool.Page) * layout.page_count,
        if (SlotGroup.enabled) @sizeOf(
            SharedGroup.Extension,
        ) * planned.shared.extension_count else 0,
        layout.data_bytes,
    };
    const alignments = [_]usize{
        @alignOf(Thread),
        if (SlotGroup.enabled) @alignOf(SharedGroup) else 1,
        @alignOf(Span),
        @alignOf(PagePool.Page),
        if (SlotGroup.enabled) @alignOf(SharedGroup.Extension) else 1,
        8192,
    };
    for (starts, lengths, alignments, 0..) |start, length, alignment, index| {
        try std.testing.expectEqual(0, (@intFromPtr(buffer.ptr) + start) % alignment);
        try std.testing.expect(start + length <= buffer.len);
        if (index != 0) try std.testing.expect(starts[index - 1] + lengths[index - 1] <= start);
    }
    try std.testing.expectEqual(layout.data_offset + layout.data_bytes, layout.used_bytes);
}

test "layout refusals cover invalid counts arithmetic and address limits without writes" {
    var buffer: [16384]u8 align(buffer_alignment) = @splat(0xc7);
    const maximum = std.math.maxInt(usize);
    try std.testing.expectError(error.InvalidThreadCount, Heap.requiredBytes(0, 0));
    try std.testing.expectError(error.InvalidThreadCount, Heap.plan(&buffer, 0));
    try std.testing.expectError(error.SizeOverflow, Heap.requiredBytes(0, maximum));
    try std.testing.expectError(error.SizeOverflow, Heap.requiredBytes(maximum, 1));
    try std.testing.expectError(error.SizeOverflow, Heap.requiredBytes(maximum - 4095, 1));
    try std.testing.expectError(error.SizeOverflow, Heap.plan(&buffer, maximum));
    try std.testing.expectError(error.BufferTooSmall, Heap.plan(buffer[0..0], 1));
    try std.testing.expectError(error.BufferTooSmall, Heap.plan(buffer[0..1], 1));
    const invalid_range = @as([*]u8, @ptrFromInt(maximum - 63))[0..64];
    try std.testing.expectError(error.SizeOverflow, Heap.plan(invalid_range, 1));
    const invalid_alignment = @as([*]u8, @ptrFromInt(maximum - 1))[0..0];
    try std.testing.expectError(error.SizeOverflow, Heap.plan(invalid_alignment, 1));
    for (buffer) |byte|
        try std.testing.expectEqual(0xc7, byte);
}

// The hook body and its state are absent from ordinary builds. Install before starting callers and
// clear only after joining them; changing current while callers run would itself be a race.
