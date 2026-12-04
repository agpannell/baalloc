//! Publish objects from independent producer handles, then retire them through a consumer handle.
const std = @import("std");
const baalloc = @import("baalloc");

const Message = struct { next: ?*@This() = null, id: usize };
const Objects = baalloc.FixedAllocator(@sizeOf(Message), .{ .alignment = @alignOf(Message) });
const Returns = baalloc.ReturnStack(Message, "next");
const producer_count = 2;
const per_producer = 16;
const thread_count = producer_count + 1;
// The consumer starts with its own 16-slot share in addition to the two producer shares.
const capacity = per_producer * thread_count;

const Producer = struct {
    objects: *Objects,
    returns: *Returns,
    index: usize,
    produced: usize = 0,
    failure: ?std.mem.Allocator.Error = null,

    fn run(self: *Producer) void {
        const allocator = self.objects.thread(self.index).allocator();
        var first: ?*Message = null;
        var last: ?*Message = null;
        // Every successfully created message transfers, including a partial batch on refusal.
        defer if (first) |head| self.returns.pushBatch(head, last.?);
        while (self.produced < per_producer) : (self.produced += 1) {
            const message = allocator.create(Message) catch |err| {
                self.failure = err;
                return;
            };
            message.* = .{ .id = self.index * per_producer + self.produced };
            if (last) |tail| tail.next = message else first = message;
            last = message;
        }
    }
};

fn releaseBatch(allocator: std.mem.Allocator, batch: ?*Message) void {
    var cursor = batch;
    while (cursor) |message| {
        cursor = message.next;
        allocator.destroy(message);
    }
}

pub fn main() !void {
    const backing = try std.heap.page_allocator.alignedAlloc(
        u8,
        .fromByteUnits(Objects.buffer_alignment),
        try Objects.requiredBytes(capacity, thread_count),
    );
    defer std.heap.page_allocator.free(backing);
    var objects: Objects = undefined;
    try objects.init(backing, thread_count);
    defer objects.deinit();
    var returns: Returns = .{};
    const consumer = objects.thread(producer_count).allocator();
    defer releaseBatch(consumer, returns.detach());

    var producers: [producer_count]Producer = undefined;
    var workers: [producer_count]std.Thread = undefined;
    var started: usize = 0;
    {
        // Join every started producer before draining, even if a later spawn fails. An empty return
        // stack alone would not establish that all publishers had finished.
        defer for (workers[0..started]) |worker| worker.join();
        while (started < workers.len) : (started += 1) {
            producers[started] = .{ .objects = &objects, .returns = &returns, .index = started };
            workers[started] = try std.Thread.spawn(.{}, Producer.run, .{&producers[started]});
        }
    }

    for (producers) |producer| if (producer.failure) |err| return err;
    var batch = returns.detach();
    defer releaseBatch(consumer, batch);
    var seen: [producer_count * per_producer]bool = @splat(false);
    var received: usize = 0;
    while (batch) |message| {
        batch = message.next;
        defer consumer.destroy(message);
        if (message.id >= seen.len or seen[message.id]) return error.UnexpectedMessage;
        seen[message.id] = true;
        received += 1;
    }
    if (received != seen.len) return error.IncompleteBatch;

    // With producers joined and messages retired, one handle can recover the complete capacity.
    var recovered: [capacity]*Message = undefined;
    var acquired: usize = 0;
    defer for (recovered[0..acquired]) |message| consumer.destroy(message);
    while (acquired < recovered.len) : (acquired += 1) {
        recovered[acquired] = try consumer.create(Message);
    }
    std.debug.print(
        "cross-thread: {d} messages received, {d} slots recovered\n",
        .{ received, acquired },
    );
}
