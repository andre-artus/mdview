# mdview principles: source first, warnings, fonts, project styling

`mdview` is built primarily for reading and authoring technical Markdown documents locally on Windows, where
fixing the source (the Markdown, the SVG, the formula, the stylesheet) is preferred over a viewer that
quietly papers over problems. This page states `mdview`'s own design policy and how it brings together its
sibling pure-Zig libraries (`vellum` for Markdown and `qwire` for SVG, LaTeX math, and CSS).

## 1. Pure Zig, fast, small, no web view

- **Native Windows only:** Zig + Win32 + Direct2D/DirectWrite + WIC, with zero C/C++ runtime (`libc`-free;
  Windows OS DLLs only) and no embedded browser or font blobs.
- **Speed never compromises correctness:** lazy layout and background decoding keep multi-megabyte documents
  and diagram-heavy books responsive without approximating or dropping document semantics.
- **Thin integration layer:** `mdview` owns the window, navigation, layout, and user experience; Markdown
  parsing lives in `vellum` (`../vellum`) and SVG/math/CSS live in `qwire` (`../qwire`).

## 2. Fall back to show something, and say so

- When something can't be shown as written, `mdview` falls back to a sensible equivalent (another font, the
  formula's source, an alt-text box, literal Markdown text) **so there's always something to read**.
- Every fallback or source error produces a **warning with the explicit cause and location** in the
  expandable warning bar. Never silently.
- Warnings name the origin and place: `diagram.svg:12:5: font substitution: 'Arial' has no glyph for U+2081; drawn with 'Segoe UI'`.
- No guessing at intent: an unknown LaTeX command isn't approximated, an unsupported SVG feature isn't faked,
  and an unknown CSS property isn't silently accepted.

### The warning bar

A unified problem list for the open document below the toolbar:

- **Collapsed:** single-line summary (`⚠ 3 warnings: 1 Markdown issue, 1 math issue, 1 font fallback`), or
  the full message directly when there is only one warning.
- **Expanded:** scrollable list; each row shows origin, line/column (when known), cause, fallback taken, and
  count; clicking a row jumps to its block when known.
- **Deduplicated and counted** (`×4`), so one repeated missing glyph or bad command doesn't flood the list.
- **Live:** recomputed on every load and live reload; disappears automatically once the source is fixed.

## 3. Fallback & warning behaviour

| Situation | Current behaviour | Policy |
|---|---|---|
| File isn't valid UTF-8 | Warning bar with first bad line; bad bytes shown as U+FFFD | ✓ the model |
| Malformed Markdown extension (unclosed front matter or LaTeX env, undefined footnote ref) | Rendered as literal text + `vellum` diagnostic in warning bar with line/col | ✓ |
| Broken link (missing local file, heading, `{#id}`, or HTML anchor) | Red and underlined, disabled on click, reason in hover pill | ✓ visible (could also list in warnings) |
| Task-checkbox toggle on read-only or externally modified file | Refuses unsafe write (reloads on external edit) + warning bar notice | ✓ |
| Missing or remote image | Alt text in a box | ✓ visible (could also list in warnings) |
| Formula `qwire` can't typeset | Source shown in red + warning bar with cause & click-to-jump | ✓ |
| Unsupported raw LaTeX environment, `tikzpicture` | Source shown / "not shown" placeholder | ✓ visible (could also add a warning) |
| SVG text missing a glyph in the requested font | Warning bar with file, line/col, font, glyph, substitute & click-to-jump | ✓ |
| Unsupported SVG feature or syntax error | Warning bar with file, line/col, diagnostic & click-to-jump | ✓ |
| Missing stylesheet, unknown CSS property, or unfound requested font | Falls back to built-in theme / default font + warning bar entry | ✓ |
| Body text character default `Segoe UI` lacks | DirectWrite's system fallback | ✓ normal Windows behaviour for default UI font; warn when a document-requested font is missing |
| Monospace font | First installed of JetBrains Mono, Fira Code, Cascadia Mono, Consolas (overridable via CSS) | ✓ preference list, not a fallback |
| Unknown front-matter keys | Ignored (often meant for Pandoc or static-site generators) | ✓ |
| Unknown Markdown construct | Shown as literal text (standard CommonMark behaviour) | ✓ |

## 4. Fonts: installed only

- `mdview` and `qwire` use **fonts installed in Windows** (system or per-user), never fonts embedded in the
  executable.
- A font the document asks for (via CSS `font-family` or front-matter `math-font`) that isn't installed falls
  back to the default for that role and emits a warning naming the missing font, so you can install it or fix
  the document.
- Recommended installed fonts and symbol coverage live in `../qwire/docs/fonts.md`.

## 5. Project and document styling

`mdview` reuses `qwire`'s CSS engine for document styling, keeping typography, colours, and SVG diagrams in
sync.

### Sources, lowest to highest precedence

1. **Built-in theme** (light and dark, following Windows unless overridden with `--light`/`--dark`).
2. **Project files:** nearest `mdview.css` and `macros.tex` walking up from the document's folder to the folder
   opened in the Files tab (both live-reloaded on change).
3. **Document front matter** (Pandoc-compatible keys):

```yaml
---
css: [../styles/textbook.css]   # one or more stylesheets, relative to the document
macros: [../extra-macros.tex]   # one or more LaTeX macro files, relative to the document
math-font: Latin Modern Math
header-includes: |              # LaTeX macros for formulas (overrides macros.tex)
  \newcommand{\R}{\mathbb{R}}
---
```

### Supported styling scope

- **Selectors:** Markdown elements (`body`, `h1`–`h6`, `p`, `a`, `strong`, `em`, `code`, `pre`, `blockquote`,
  `ul`, `ol`, `li`, `table`, `th`, `td`, `hr`, `img`, `math`), callouts (`.callout`, `.callout-note`, ...),
  and `:root` for custom properties.
- **Properties:** typography, colours, spacing, borders, and column `max-width`; unsupported properties are
  reported in the warning bar.
- **Theming & shared variables:** `light-dark()`, `@media (prefers-color-scheme: dark)`, and `:root` custom
  properties (`--*`), which are also forwarded to `qwire` SVG diagrams as host `var()` values.
- **Live reload:** watched stylesheets reload automatically alongside the document.
- **Non-goal:** full CSS box/flex/grid/float layout — `mdview` lays out Markdown itself; stylesheets adjust
  fonts, colours, and spacing.

## 6. Expectations on sibling libraries

- **`vellum` (`../vellum`):** strict CommonMark 0.31.2 + GFM conformance, opt-in extensions, $O(n)$ parsing,
  exact UTF-8 byte spans, and structured diagnostics surfaced into `mdview`'s warning bar.
- **`qwire` (`../qwire`):** spec-first SVG and TeX/OpenType `MATH` rendering onto Direct2D/DirectWrite using
  installed fonts, shared CSS cascade, and structured diagnostics with source locations for every fallback or
  unsupported feature.
