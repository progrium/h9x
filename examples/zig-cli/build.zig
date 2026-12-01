const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Railpack runs zig-out/bin/NAME, NAME being .name in build.zig.zon.
    const exe = b.addExecutable(.{
        .name = "wordfreq",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run wordfreq").dependOn(&run.step);

    const tests = b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module }));
    b.step("test", "Run the tests").dependOn(&tests.step);
}
