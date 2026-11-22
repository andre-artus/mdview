const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu },
    });
    const optimize = b.standardOptimizeOption(.{});
    const md4c = b.dependency("md4c", .{});

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true, // md4c needs malloc & friends
    });
    mod.addCSourceFiles(.{
        .root = md4c.path("src"),
        .files = &.{ "md4c.c", "entity.c" },
        .flags = &.{ "-std=c99", "-DMD4C_USE_UTF8" },
    });
    for ([_][]const u8{ "user32", "kernel32", "d2d1", "dwrite", "shell32", "advapi32", "dwmapi", "ole32" }) |lib| {
        mod.linkSystemLibrary(lib, .{});
    }

    const exe = b.addExecutable(.{
        .name = "mdview",
        .root_module = mod,
        .win32_manifest = b.path("src/mdview.manifest"),
    });
    exe.subsystem = .windows;
    exe.mingw_unicode_entry_point = true;
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run mdview").dependOn(&run_cmd.step);

    // Parser tests: doc.zig has no Windows dependencies.
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/doc.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.addCSourceFiles(.{
        .root = md4c.path("src"),
        .files = &.{ "md4c.c", "entity.c" },
        .flags = &.{ "-std=c99", "-DMD4C_USE_UTF8" },
    });
    test_mod.addAnonymousImport("handbook.md", .{ .root_source_file = b.path("samples/handbook.md") });
    const tests = b.addTest(.{ .root_module = test_mod });
    b.step("test", "Run parser tests").dependOn(&b.addRunArtifact(tests).step);
}
