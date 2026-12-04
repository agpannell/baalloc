//! Return lanes carry small-slot ownership from producers to the owning span.
//!
//! Each live or returned slot pins its assignment until the span integrates or reissues it. The
//! allocator binds a stable route before issuing slots. A published node or bit carries the pin, so
//! the producer can no longer inspect the slot or its assignment after publication.

const std = @import("std");
const builtin = @import("builtin");
const return_stack = @import("../return_stack.zig");

pub const Node = struct { next: ?*@This() };
const Returns = return_stack.Aligned(Node, "next", @alignOf(?*Node));

pub const min_bitmap_stride = 256;
pub const word_bits = @bitSizeOf(usize);
pub const BitmapWord = std.atomic.Value(usize);
pub const lane_count = 4;

pub const TestEvent = enum { before_publish, after_publish, after_detach };

/// A fixed set of return lanes, with a typed owner reference in each assignment route.
pub fn Lanes(
    comptime Owner: type,
    comptime span_bytes: usize,
    comptime page_alignment: usize,
) type {
    return struct {
        const SpanReturns = @This();
        const words_per_lane = span_bytes / min_bitmap_stride / word_bits;

        // Allocator tests install the hook before starting producers and clear it after joining.
        // Ordinary builds never touch this state.
        pub var test_hook: ?*const fn (TestEvent, *Lane) void = null;
        pub var test_claim_hook: ?*const fn (*BitmapWord, usize) void = null;

        inline fn testEvent(event: TestEvent, lane: *Lane) void {
            if (comptime builtin.is_test) {
                if (test_hook) |notify| notify(event, lane);
            }
        }

        pub const Route = struct {
            owner: *Owner,
            base: [*]align(page_alignment) u8,
            bitmap_shift: u8,

            pub inline fn slotOf(self: Route, address: usize) usize {
                return (address - @intFromPtr(self.base)) >> @intCast(self.bitmap_shift);
            }
        };

        pub const Lane = struct {
            list: Returns align(64) = .{},
            pending: [words_per_lane]BitmapWord = @splat(.init(0)),
            // Immutable for this assignment. A producer can route a return using its lane even
            // while the owner updates its own span inventory.
            route: Route = undefined,

            pub fn hasPending(self: *const Lane) bool {
                if (self.list.head.load(.monotonic) != null) return true;
                for (&self.pending) |*word| if (word.load(.monotonic) != 0) return true;
                return false;
            }

            pub inline fn publishNode(self: *Lane, node: *Node) void {
                testEvent(.before_publish, self);
                self.list.push(node);
                // Publication can let the owner retire the assignment. Keep only the lane address.
                testEvent(.after_publish, self);
            }

            pub fn publishSlot(self: *Lane, slot: usize) void {
                const mask = @as(usize, 1) << @intCast(slot % word_bits);
                self.publishBits(slot / word_bits, mask);
            }

            pub fn publishBits(self: *Lane, word: usize, mask: usize) void {
                // Transfer the slots and all preceding client writes to an acquiring consumer.
                testEvent(.before_publish, self);
                const previous = self.pending[word].fetchOr(mask, .release);
                std.debug.assert(previous & mask == 0);
                testEvent(.after_publish, self);
            }
        };

        comptime {
            // claim recovers the lane base by rounding down a remembered word address.
            const pending_end = @offsetOf(Lane, "pending") + @sizeOf(@FieldType(Lane, "pending"));
            std.debug.assert(pending_end <= @alignOf(Lane));
        }

        pub inline fn claim(word: *BitmapWord, shift: usize) ?[*]u8 {
            const address = @intFromPtr(word);
            const lane_address = std.mem.alignBackward(usize, address, @alignOf(Lane));
            const lane: *Lane = @ptrFromInt(lane_address);
            const index = (address - lane_address - @offsetOf(
                Lane,
                "pending",
            )) / @sizeOf(BitmapWord);

            const bits = word.load(.monotonic);
            if (bits == 0) return null;
            if (comptime builtin.is_test) {
                if (test_claim_hook) |notify| notify(word, bits);
            }
            const slot = @ctz(bits);
            if (word.bitReset(@intCast(slot), .acquire) == 0) return null;

            // A claimed slot pins the current assignment. A word remembered from an earlier
            // assignment may hold returns for a different bitmap class.
            const route = lane.route;
            if (route.bitmap_shift != shift) {
                lane.publishBits(index, @as(usize, 1) << @intCast(slot));
                return null;
            }
            const offset = (index * word_bits + slot) << @intCast(shift);
            return route.base + offset;
        }

        const Word = struct { index: usize, bits: usize };

        // The freeing handle selects one cache-line-separated lane.
        queues: [lane_count]Lane = @splat(.{}),

        /// Rebind empty lanes while no live slot or detached return can use the old assignment.
        pub inline fn assign(self: *SpanReturns, route: Route) void {
            for (&self.queues) |*lane| lane.route = route;
        }

        pub fn queueFor(self: *SpanReturns, handle_index: usize) *Lane {
            return &self.queues[handle_index % self.queues.len];
        }

        pub fn empty(self: *const SpanReturns) bool {
            for (&self.queues) |*queue| if (queue.hasPending()) return false;
            return true;
        }

        // The owner consumes each queue at most once during a recovery pass.
        pub fn detachNext(self: *SpanReturns, next_queue: *usize) ?*Node {
            while (next_queue.* < self.queues.len) {
                const queue = &self.queues[next_queue.*];
                next_queue.* += 1;
                if (queue.list.head.load(.monotonic) == null) continue;
                const batch = queue.list.detach() orelse continue;
                testEvent(.after_detach, queue);
                return batch;
            }
            return null;
        }

        // Advance to the first valid word in the next lane after exhausting this lane.
        pub fn detachBitmap(self: *SpanReturns, next: *usize, valid_words: usize) ?Word {
            while (next.* < self.queues.len * words_per_lane) {
                const queue = &self.queues[next.* / words_per_lane];
                const index = next.* % words_per_lane;
                next.* += if (index + 1 == valid_words) words_per_lane - index else 1;
                const word = &queue.pending[index];
                if (word.load(.monotonic) == 0) continue;
                const bits = word.swap(0, .acquire);
                if (bits == 0) continue;
                testEvent(.after_detach, queue);
                return .{ .index = index, .bits = bits };
            }
            return null;
        }
    };
}
