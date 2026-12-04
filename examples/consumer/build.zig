//! Exercise Baalloc through its named module from a separate package.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const dependency = b.dependency("baalloc", .{ .target = target, .optimize = optimize });
    const consumer = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "baalloc", .module = dependency.module("baalloc") }},
    });
    const tests = b.addTest(.{ .root_module = consumer, .use_llvm = true });
    b.step(
        "test",
        "Check public allocation and recycling contracts",
    ).dependOn(&b.addRunArtifact(tests).step);
    b.step("check", "Compile the consumer without executing it").dependOn(&tests.step);
}
