const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const root_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    root_mod.addAnonymousImport("prompts/coder.md", .{
        .root_source_file = b.path("prompts/coder.md"),
    });
    root_mod.addAnonymousImport("prompts/planner.md", .{
        .root_source_file = b.path("prompts/planner.md"),
    });
    root_mod.addAnonymousImport("prompts/explorer.md", .{
        .root_source_file = b.path("prompts/explorer.md"),
    });

    const exe = b.addExecutable(.{
        .name = "tinyagent-zig",
        .root_module = root_mod,
    });

    b.installArtifact(exe);
}
