# Vendored lunasvg + plutovg

- lunasvg: https://github.com/sammycage/lunasvg, tag v3.5.0 (MIT, `LICENSE`)
- plutovg: https://github.com/sammycage/plutovg, commit 83c58df8103dc7dca423dfd824992af94d49bed6
  (the submodule lunasvg v3.5.0 pins; MIT, `plutovg/LICENSE`). Its rasterizer and stroker are derived from
  FreeType (FreeType License, `plutovg/source/FTL.TXT`); it bundles stb_truetype / stb_image (public domain).
- Contents: headers and sources only. mdview builds them itself (see `build.zig`).

SVG text uses system fonts: plutovg scans `C:\Windows\Fonts` the first time text is drawn (on mdview's image
thread), and lunasvg maps the generic families (sans-serif -> Arial, serif -> Times New Roman, monospace ->
Courier New).

Local changes (mdview): per-character font fallback for SVG text. A character the chosen font has no glyph for
is drawn with the first of Segoe UI, Segoe UI Symbol, Cambria Math, ... that has one (`faceFor` in
`source/graphics.cpp`), using `plutovg_font_face_has_glyph`, added to `plutovg-font.c` / `plutovg.h`.

`paint-order` (attribute and CSS, inherited) for shapes and text, so a stroke can be painted under the fill
(text halos): parsed in `svglayoutstate.cpp`, painted in `svggeometryelement.cpp` and `svgtextelement.cpp`.
