//! Build the independent Baalloc module, owning tests and API reference.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const baalloc = b.addModule(
        "baalloc",
        .{ .root_source_file = b.path("src/baalloc.zig"), .target = target, .optimize = optimize },
    );

    const tests = b.addTest(.{ .root_module = baalloc, .use_llvm = true });
    b.step(
        "test",
        "Run the allocator, observation and recycling tests",
    ).dependOn(&b.addRunArtifact(tests).step);

    const check = b.step("check", "Compile the library tests and examples without executing them");
    check.dependOn(&tests.step);

    const examples = b.step("examples", "Run all allocation and ownership examples");
    const programs = [_]struct {
        name: []const u8,
        file: []const u8,
    }{
        .{ .name = "mixed-size", .file = "mixed_size.zig" },
        .{ .name = "mixed-cross-thread", .file = "mixed_cross_thread.zig" },
        .{ .name = "objects", .file = "objects.zig" },
        .{ .name = "blocks", .file = "blocks.zig" },
        .{ .name = "cross-thread", .file = "cross_thread.zig" },
    };
    for (programs) |program| {
        const executable = b.addExecutable(.{
            .name = b.fmt("baalloc-{s}", .{program.name}),
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("examples/{s}", .{program.file})),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "baalloc", .module = baalloc }},
            }),
            .use_llvm = true,
        });
        const run = b.addRunArtifact(executable);
        examples.dependOn(&run.step);
        b.step(
            b.fmt("example-{s}", .{program.name}),
            b.fmt("Run the {s} example", .{program.name}),
        ).dependOn(&run.step);
        check.dependOn(&executable.step);
    }

    const reference = b.addObject(.{ .name = "baalloc", .root_module = baalloc, .use_llvm = true });
    const install_reference = b.addInstallDirectory(.{
        .source_dir = reference.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    b.step("docs", "Generate the browsable API reference").dependOn(&install_reference.step);
}
