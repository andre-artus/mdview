const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu },
    });
    const optimize = b.standardOptimizeOption(.{});
    const vellum = b.dependency("vellum", .{ .target = target, .optimize = optimize });
    const qwire = b.dependency("qwire", .{ .target = target, .optimize = optimize });

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("vellum", vellum.module("vellum"));
    mod.addImport("qmath", qwire.module("math"));
    mod.addImport("qsvg", qwire.module("svg"));
    mod.addImport("qdraw", qwire.module("draw"));
    mod.addImport("qdiag", qwire.module("diag"));
    mod.addImport("qcss", qwire.module("css"));
    mod.addImport("qwin", qwire.module("win"));
    for ([_][]const u8{ "user32", "kernel32", "gdi32", "d2d1", "dwrite", "shell32", "advapi32", "dwmapi", "ole32", "shlwapi" }) |lib| {
        mod.linkSystemLibrary(lib, .{});
    }

    // Icon and version info (res/mdview.ico comes from scripts/make-icon.ps1).
    mod.addWin32ResourceFile(.{ .file = b.path("res/mdview.rc") });

    const exe = b.addExecutable(.{
        .name = "mdview",
        .root_module = mod,
        .win32_manifest = b.path("src/mdview.manifest"),
    });
    exe.subsystem = .windows;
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
    });
    test_mod.addImport("vellum", vellum.module("vellum"));
    test_mod.addAnonymousImport("handbook.md", .{ .root_source_file = b.path("samples/handbook.md") });
    const tests = b.addTest(.{ .root_module = test_mod });
    const test_step = b.step("test", "Run parser and image tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    // SVG size parsing and vector playback tests in images.zig.
    const img_mod = b.createModule(.{
        .root_source_file = b.path("src/images.zig"),
        .target = target,
        .optimize = optimize,
    });
    img_mod.addImport("qsvg", qwire.module("svg"));
    img_mod.addImport("qdraw", qwire.module("draw"));
    img_mod.addImport("qdiag", qwire.module("diag"));
    img_mod.addImport("qcss", qwire.module("css"));
    img_mod.addImport("qwin", qwire.module("win"));
    img_mod.addAnonymousImport("sample_mdview.css", .{ .root_source_file = b.path("samples/project/mdview.css") });
    img_mod.addAnonymousImport("sample_extra.css", .{ .root_source_file = b.path("samples/project/extra.css") });
    for ([_][]const u8{ "user32", "kernel32", "ole32", "d2d1", "dwrite" }) |lib| img_mod.linkSystemLibrary(lib, .{});
    const img_tests = b.addTest(.{ .root_module = img_mod });
    test_step.dependOn(&b.addRunArtifact(img_tests).step);

    // LaTeX math typesetting + HwndRenderTarget Direct2D integration tests.
    const math_mod = b.createModule(.{
        .root_source_file = b.path("src/math.zig"),
        .target = target,
        .optimize = optimize,
    });
    math_mod.addImport("qmath", qwire.module("math"));
    math_mod.addImport("qdraw", qwire.module("draw"));
    math_mod.addImport("qdiag", qwire.module("diag"));
    math_mod.addImport("qwin", qwire.module("win"));
    math_mod.addAnonymousImport("sample_macros.tex", .{ .root_source_file = b.path("samples/project/macros.tex") });
    math_mod.addAnonymousImport("sample_extra_macros.tex", .{ .root_source_file = b.path("samples/project/extra-macros.tex") });
    for ([_][]const u8{ "user32", "kernel32", "d2d1", "dwrite" }) |lib| math_mod.linkSystemLibrary(lib, .{});
    const math_tests = b.addTest(.{ .root_module = math_mod });
    test_step.dependOn(&b.addRunArtifact(math_tests).step);

    // Warnings grouping and formatting tests.
    const warn_mod = b.createModule(.{
        .root_source_file = b.path("src/warnings.zig"),
        .target = target,
        .optimize = optimize,
    });
    warn_mod.addImport("qdiag", qwire.module("diag"));
    const warn_tests = b.addTest(.{ .root_module = warn_mod });
    test_step.dependOn(&b.addRunArtifact(warn_tests).step);

    // Document CSS styling tests.
    const style_mod = b.createModule(.{
        .root_source_file = b.path("src/style.zig"),
        .target = target,
        .optimize = optimize,
    });
    style_mod.addImport("qcss", qwire.module("css"));
    style_mod.addImport("qdiag", qwire.module("diag"));
    style_mod.addAnonymousImport("sample_mdview.css", .{ .root_source_file = b.path("samples/project/mdview.css") });
    style_mod.addAnonymousImport("sample_extra.css", .{ .root_source_file = b.path("samples/project/extra.css") });
    const style_tests = b.addTest(.{ .root_module = style_mod });
    test_step.dependOn(&b.addRunArtifact(style_tests).step);

    // Path and filter matching helpers in files.zig.
    const files_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/files.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(files_tests).step);

    // Full-text folder search and snippet engine tests in search.zig.
    const search_mod = b.createModule(.{
        .root_source_file = b.path("src/search.zig"),
        .target = target,
        .optimize = optimize,
    });
    for ([_][]const u8{ "user32", "kernel32", "d2d1", "dwrite" }) |lib| search_mod.linkSystemLibrary(lib, .{});
    const search_tests = b.addTest(.{ .root_module = search_mod });
    test_step.dependOn(&b.addRunArtifact(search_tests).step);

    // MRU deduplication, serialization, and path display tests in mru.zig.
    const mru_mod = b.createModule(.{
        .root_source_file = b.path("src/mru.zig"),
        .target = target,
        .optimize = optimize,
    });
    for ([_][]const u8{ "user32", "kernel32", "advapi32", "d2d1", "dwrite" }) |lib| mru_mod.linkSystemLibrary(lib, .{});
    const mru_tests = b.addTest(.{ .root_module = mru_mod });
    test_step.dependOn(&b.addRunArtifact(mru_tests).step);

    // Toolbar layout and hit-testing tests in toolbar.zig.
    const tb_mod = b.createModule(.{
        .root_source_file = b.path("src/toolbar.zig"),
        .target = target,
        .optimize = optimize,
    });
    const tb_tests = b.addTest(.{ .root_module = tb_mod });
    test_step.dependOn(&b.addRunArtifact(tb_tests).step);

    // Floating Find bar layout and icon button hit-testing tests in findbar.zig.
    const fb_mod = b.createModule(.{
        .root_source_file = b.path("src/findbar.zig"),
        .target = target,
        .optimize = optimize,
    });
    const fb_tests = b.addTest(.{ .root_module = fb_mod });
    test_step.dependOn(&b.addRunArtifact(fb_tests).step);

    // Task checkbox single-byte persistence and undo history tests.
    const tasks_mod = b.createModule(.{
        .root_source_file = b.path("src/tasks.zig"),
        .target = target,
        .optimize = optimize,
    });
    for ([_][]const u8{"kernel32"}) |lib| tasks_mod.linkSystemLibrary(lib, .{});
    const tasks_tests = b.addTest(.{ .root_module = tasks_mod });
    test_step.dependOn(&b.addRunArtifact(tasks_tests).step);

    // Custom vertical scrollbar geometry, hit-testing, and drag mapping.
    const sb_mod = b.createModule(.{
        .root_source_file = b.path("src/scrollbar.zig"),
        .target = target,
        .optimize = optimize,
    });
    for ([_][]const u8{ "user32", "d2d1" }) |lib| sb_mod.linkSystemLibrary(lib, .{});
    const scrollbar_tests = b.addTest(.{ .root_module = sb_mod });
    test_step.dependOn(&b.addRunArtifact(scrollbar_tests).step);

    // View layout, caret hit-testing, line navigation, and Direct2D caret painting tests.
    const view_mod = b.createModule(.{
        .root_source_file = b.path("src/view.zig"),
        .target = target,
        .optimize = optimize,
    });
    view_mod.addImport("vellum", vellum.module("vellum"));
    view_mod.addAnonymousImport("handbook.md", .{ .root_source_file = b.path("samples/handbook.md") });
    view_mod.addAnonymousImport("sample_mdview.css", .{ .root_source_file = b.path("samples/project/mdview.css") });
    view_mod.addAnonymousImport("sample_extra.css", .{ .root_source_file = b.path("samples/project/extra.css") });
    view_mod.addAnonymousImport("sample_macros.tex", .{ .root_source_file = b.path("samples/project/macros.tex") });
    view_mod.addAnonymousImport("sample_extra_macros.tex", .{ .root_source_file = b.path("samples/project/extra-macros.tex") });
    view_mod.addImport("qmath", qwire.module("math"));
    view_mod.addImport("qsvg", qwire.module("svg"));
    view_mod.addImport("qdraw", qwire.module("draw"));
    view_mod.addImport("qdiag", qwire.module("diag"));
    view_mod.addImport("qcss", qwire.module("css"));
    view_mod.addImport("qwin", qwire.module("win"));
    for ([_][]const u8{ "user32", "kernel32", "d2d1", "dwrite", "ole32" }) |lib| view_mod.linkSystemLibrary(lib, .{});
    const view_tests = b.addTest(.{ .root_module = view_mod });
    test_step.dependOn(&b.addRunArtifact(view_tests).step);

    // SVG lightbox zoom/pan math, stepping, hit-testing, and Direct2D rendering tests.
    const lb_mod = b.createModule(.{
        .root_source_file = b.path("src/lightbox.zig"),
        .target = target,
        .optimize = optimize,
    });
    lb_mod.addImport("vellum", vellum.module("vellum"));
    lb_mod.addAnonymousImport("handbook.md", .{ .root_source_file = b.path("samples/handbook.md") });
    lb_mod.addAnonymousImport("sample_mdview.css", .{ .root_source_file = b.path("samples/project/mdview.css") });
    lb_mod.addAnonymousImport("sample_extra.css", .{ .root_source_file = b.path("samples/project/extra.css") });
    lb_mod.addAnonymousImport("sample_macros.tex", .{ .root_source_file = b.path("samples/project/macros.tex") });
    lb_mod.addAnonymousImport("sample_extra_macros.tex", .{ .root_source_file = b.path("samples/project/extra-macros.tex") });
    lb_mod.addImport("qmath", qwire.module("math"));
    lb_mod.addImport("qsvg", qwire.module("svg"));
    lb_mod.addImport("qdraw", qwire.module("draw"));
    lb_mod.addImport("qdiag", qwire.module("diag"));
    lb_mod.addImport("qcss", qwire.module("css"));
    lb_mod.addImport("qwin", qwire.module("win"));
    for ([_][]const u8{ "user32", "kernel32", "d2d1", "dwrite", "ole32" }) |lib| lb_mod.linkSystemLibrary(lib, .{});
    const lb_tests = b.addTest(.{ .root_module = lb_mod });
    test_step.dependOn(&b.addRunArtifact(lb_tests).step);
}
