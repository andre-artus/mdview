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
    for ([_][]const u8{ "user32", "kernel32", "gdi32", "d2d1", "dwrite", "shell32", "advapi32", "dwmapi", "ole32", "shlwapi" }) |lib| {
        mod.linkSystemLibrary(lib, .{});
    }

    // MicroTeX (openmath branch) for LaTeX math: built from source with its C wrapper,
    // glyphs drawn from outlines stored in the font's .clm2 file (no font loading).
    // Vendored in third_party/microtex (see VERSION.md there).
    mod.link_libcpp = true;
    mod.addIncludePath(b.path("third_party/microtex/lib"));
    mod.addIncludePath(b.path("cpp")); // microtexconfig.h
    const mtx_flags = &[_][]const u8{
        "-std=c++20",
        "-DHAVE_CWRAPPER",
        "-DGLYPH_RENDER_TYPE=1", // path only
        "-D_HAS_STD_BYTE=1",
        "-fno-sanitize=undefined", // its byte buffer writes unaligned values on purpose
        "-Wno-everything",
    };
    mod.addCSourceFiles(.{ .root = b.path("third_party/microtex/lib"), .files = microtex_sources, .flags = mtx_flags });
    mod.addCSourceFiles(.{ .root = b.path("cpp"), .files = &.{"math_shim.cpp"}, .flags = mtx_flags });
    // lunasvg + plutovg for SVG images (vendored in third_party/lunasvg, see VERSION.md there).
    mod.addIncludePath(b.path("third_party/lunasvg/include"));
    mod.addIncludePath(b.path("third_party/lunasvg/plutovg/include"));
    mod.addCSourceFiles(.{
        .root = b.path("third_party/lunasvg/plutovg/source"),
        .files = &.{ "plutovg-blend.c", "plutovg-canvas.c", "plutovg-font.c", "plutovg-ft-math.c", "plutovg-ft-raster.c", "plutovg-ft-stroker.c", "plutovg-matrix.c", "plutovg-paint.c", "plutovg-path.c", "plutovg-rasterize.c", "plutovg-surface.c" },
        .flags = &.{ "-std=c11", "-DPLUTOVG_BUILD", "-DPLUTOVG_BUILD_STATIC", "-fno-sanitize=undefined", "-Wno-everything" },
    });
    const svg_flags = &[_][]const u8{ "-std=c++17", "-DLUNASVG_BUILD", "-DLUNASVG_BUILD_STATIC", "-DPLUTOVG_BUILD_STATIC", "-fno-sanitize=undefined", "-Wno-everything" };
    mod.addCSourceFiles(.{
        .root = b.path("third_party/lunasvg/source"),
        .files = &.{ "graphics.cpp", "lunasvg.cpp", "svgelement.cpp", "svggeometryelement.cpp", "svglayoutstate.cpp", "svgpaintelement.cpp", "svgparser.cpp", "svgproperty.cpp", "svgrenderstate.cpp", "svgtextelement.cpp" },
        .flags = svg_flags,
    });
    mod.addCSourceFiles(.{ .root = b.path("cpp"), .files = &.{"svg_shim.cpp"}, .flags = svg_flags });
    // The math font: Latin Modern Math metrics + glyph outlines (GUST Font License).
    mod.addAnonymousImport("math-font.clm2", .{ .root_source_file = b.path("third_party/microtex/lm-math/latinmodern-math.clm2") });
    // Icon and version info (res/mdview.ico comes from scripts/make-icon.ps1).
    mod.addWin32ResourceFile(.{ .file = b.path("res/mdview.rc") });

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
    const test_step = b.step("test", "Run parser and image tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    // Pure helpers in images.zig (SVG size parsing); its Windows externs are never referenced.
    const img_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/images.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    test_step.dependOn(&b.addRunArtifact(img_tests).step);
    // Path helpers in files.zig.
    const files_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/files.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    test_step.dependOn(&b.addRunArtifact(files_tests).step);
}

const microtex_sources = &[_][]const u8{
    "atom/atom.cpp",          "atom/atom_accent.cpp",   "atom/atom_basic.cpp",    "atom/atom_box.cpp",
    "atom/atom_char.cpp",     "atom/atom_delim.cpp",    "atom/atom_fence.cpp",    "atom/atom_font.cpp",
    "atom/atom_frac.cpp",     "atom/atom_matrix.cpp",   "atom/atom_misc.cpp",     "atom/atom_operator.cpp",
    "atom/atom_root.cpp",     "atom/atom_row.cpp",      "atom/atom_scripts.cpp",  "atom/atom_sideset.cpp",
    "atom/atom_space.cpp",    "atom/atom_stack.cpp",    "atom/atom_text.cpp",     "atom/atom_vrow.cpp",
    "atom/atom_zstack.cpp",   "atom/colors_def.cpp",    "box/box.cpp",            "box/box_factory.cpp",
    "box/box_group.cpp",      "box/box_single.cpp",     "core/debug_config.cpp",  "core/formula.cpp",
    "core/formula_def.cpp",   "core/glue.cpp",          "core/localized_num.cpp", "core/parser.cpp",
    "core/split.cpp",         "env/env.cpp",            "env/units.cpp",          "graphic/font_style.cpp",
    "graphic/graphic.cpp",    "graphic/graphic_basic.cpp", "macro/macro.cpp",     "macro/macro_accent.cpp",
    "macro/macro_colors.cpp", "macro/macro_def.cpp",    "macro/macro_delims.cpp", "macro/macro_fonts.cpp",
    "macro/macro_frac.cpp",   "macro/macro_misc.cpp",   "macro/macro_scripts.cpp", "macro/macro_space.cpp",
    "macro/macro_styles.cpp", "microtex.cpp",           "otf/clm.cpp",            "otf/fontsense.cpp",
    "otf/glyph.cpp",          "otf/otf.cpp",            "otf/path.cpp",           "render/builder.cpp",
    "render/render.cpp",      "unimath/font_src.cpp",   "unimath/math_type.cpp",  "unimath/uni_char.cpp",
    "unimath/uni_font.cpp",   "unimath/uni_symbol.cpp", "utils/string_utils.cpp", "utils/utf.cpp",
    "utils/utils.cpp",        "wrapper/byte_seq.cpp",   "wrapper/callback.cpp",   "wrapper/cwrapper.cpp",
    "wrapper/graphic_wrapper.cpp",
};
