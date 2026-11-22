# Vendored lunasvg + plutovg

- lunasvg: https://github.com/sammycage/lunasvg, tag v3.5.0 (MIT, `LICENSE`)
- plutovg: https://github.com/sammycage/plutovg, commit 83c58df8103dc7dca423dfd824992af94d49bed6
  (the submodule lunasvg v3.5.0 pins; MIT, `plutovg/LICENSE`). Its rasterizer and stroker are derived from
  FreeType (FreeType License, `plutovg/source/FTL.TXT`); it bundles stb_truetype / stb_image (public domain).
- Contents: headers and sources only. mdview builds them itself (see `build.zig`).

SVG text uses system fonts: plutovg scans `C:\Windows\Fonts` the first time text is drawn (on mdview's image
thread), and lunasvg maps the generic families (sans-serif -> Arial, serif -> Times New Roman, monospace ->
Courier New).
