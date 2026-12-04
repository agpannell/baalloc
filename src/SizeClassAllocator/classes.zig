//! Geometry and selection for small allocation classes.

const std = @import("std");

pub const small_limit: usize = 8192;
// Backing alignment supports the alignment of every small class, including the largest one.
pub const buffer_alignment: usize = small_limit;
pub const quantum: usize = @sizeOf(usize);
const quantum_log2: usize = std.math.log2_int(usize, quantum);
pub const class_count: usize = 4 * (std.math.log2_int(usize, small_limit) - quantum_log2 - 1);

comptime {
    if (quantum != 4 and quantum != 8) @compileError("size classes require 32- or 64-bit pointers");
    if (!std.math.isPowerOfTwo(small_limit)) @compileError("small_limit must be a power of two");
}

pub const strides: [class_count]usize = block: {
    var values: [class_count]usize = undefined;
    for (&values, 0..) |*stride, index| {
        if (index < 4) {
            stride.* = quantum * (index + 1);
        } else {
            const step = quantum << @intCast((index - 4) / 4);
            stride.* = step * (5 + (index - 4) % 4);
        }
    }
    break :block values;
};

pub const Class = enum(u8) {
    _,

    pub fn stride(self: Class) usize {
        return strides[@backingInt(self)];
    }
};

/// Zero-byte requests are handled by the standard wrapper. Null otherwise means direct-run routing.
pub fn classFor(length: usize, alignment: std.mem.Alignment) ?Class {
    // The alignment sets low bits in the last byte of the rounded extent. A zero request wraps past
    // the small limit. Any nonzero request or alignment above the limit does too.
    const last_byte = (length -% 1) | (alignment.toByteUnits() - 1);
    if (last_byte >= small_limit) return null;
    if (last_byte < 4 * quantum) return @fromBackingInt(@intCast(last_byte / quantum));

    // The last byte selects the lower octave at a boundary. Four class steps cover each octave.
    const shift = std.math.log2_int(usize, last_byte) - 2;
    const index = 4 * (shift - quantum_log2) + (last_byte >> @intCast(shift));
    return @fromBackingInt(@intCast(index));
}

// Literal tables are an independent oracle for generation and arithmetic lookup on both ABIs.
pub const expected_strides: []const usize = if (quantum == 8) &.{
    8,    16,   24,   32,   40,  48,  56,  64,   80,   96,   112,  128,  160,  192,  224,  256,
    320,  384,  448,  512,  640, 768, 896, 1024, 1280, 1536, 1792, 2048, 2560, 3072, 3584, 4096,
    5120, 6144, 7168, 8192,
} else &.{
    4,    8,    12,   16,   20,   24,   28,   32,   40,  48,  56,  64,   80,   96,   112,  128,
    160,  192,  224,  256,  320,  384,  448,  512,  640, 768, 896, 1024, 1280, 1536, 1792, 2048,
    2560, 3072, 3584, 4096, 5120, 6144, 7168, 8192,
};

test "size classes match literal 32- and 64-bit profiles" {
    try std.testing.expectEqualSlices(usize, expected_strides, &strides);
    try std.testing.expectEqual(usize, @TypeOf(small_limit));
    try std.testing.expectEqual(usize, @TypeOf(buffer_alignment));
}

test "class lookup matches the smallest compatible literal stride" {
    for (0..@bitSizeOf(usize)) |exponent| {
        const alignment = @as(usize, 1) << @intCast(exponent);
        for (0..small_limit + 2) |length| {
            var expected: ?usize = null;
            if (length != 0) for (expected_strides, 0..) |stride, index| {
                if (stride >= length and stride % alignment == 0) {
                    expected = index;
                    break;
                }
            };
            const actual = classFor(length, .fromByteUnits(alignment));
            const actual_index: ?usize = if (actual) |class| @backingInt(class) else null;
            try std.testing.expectEqual(expected, actual_index);
            if (actual) |class| {
                try std.testing.expect(class.stride() >= length);
                try std.testing.expectEqual(0, class.stride() % alignment);
            }
        }
    }
    try std.testing.expectEqual(null, classFor(std.math.maxInt(usize), .@"1"));
}
