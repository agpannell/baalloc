//! Milestones and bounded cleanup for allocator concurrency tests.

const std = @import("std");

pub fn waitFor(event: *std.Io.Event, milestone: []const u8) !void {
    const io = std.testing.io;
    const deadline = std.Io.Clock.Timestamp.fromNow(
        io,
        .{ .raw = .fromSeconds(15), .clock = .awake },
    );
    event.waitTimeout(io, .{ .deadline = deadline }) catch |err| {
        std.debug.print("Waiting for test milestone {s}: {s}\n", .{ milestone, @errorName(err) });
        return err;
    };
}

/// Keep fixture state alive through every join. A worker stuck inside the allocator cannot be
/// safely detached, so expiration ends the test process and names the fixture.
pub const Watchdog = struct {
    name: []const u8,
    done: std.Io.Event = .unset,
    worker: std.Thread = undefined,

    pub fn start(self: *Watchdog) !void {
        self.worker = try std.Thread.spawn(.{}, run, .{self});
    }

    pub fn finish(self: *Watchdog) void {
        self.done.set(std.testing.io);
        self.worker.join();
    }

    fn run(self: *Watchdog) void {
        const io = std.testing.io;
        const deadline = std.Io.Clock.Timestamp.fromNow(
            io,
            .{ .raw = .fromSeconds(30), .clock = .awake },
        );
        self.done.waitTimeout(io, .{ .deadline = deadline }) catch |err| {
            std.debug.print("Test {s} did not finish: {s}\n", .{ self.name, @errorName(err) });
            std.process.abort();
        };
    }
};
