# Vendored MicroTeX

- Upstream: https://github.com/NanoMichael/MicroTeX, branch `openmath`
- Commit: 086f4eb740270b28bd0c61a0a359aea9300d61ae
- Contents: `lib/` (C++ sources and headers only), `LICENSE` (MIT), and the Latin Modern Math
  metrics with glyph outlines `lm-math/latinmodern-math.clm2` (GUST Font License, see `lm-math/README`).

Vendored rather than fetched because the upstream `build.zig` targets an older Zig and is compiled
whenever the package is listed as a dependency. mdview builds the sources itself (see `build.zig`).
