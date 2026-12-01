# mdview

A small, fast, pure-Zig native Markdown viewer for Windows: Zig + Win32 + Direct2D/DirectWrite,
with Markdown parsing by `vellum` (CommonMark 0.31.2 + GFM + opt-in extensions) and LaTeX math, SVG, and CSS by `qwire` (OpenType `MATH` + Direct2D/DirectWrite). No web view, no C/C++ runtime (`libc`-free — Windows OS DLLs only), no embedded fonts; about 1.15 MB in a `ReleaseSmall` build.

Design principles (source-first warnings, installed fonts, project styling): [docs/principles.md](docs/principles.md).

## Build

```powershell
zig build -Doptimize=ReleaseSmall      # zig-out\bin\mdview.exe
zig build -j1 test                     # parser, image, lightbox, math, style, warnings, path/filter, search, MRU, scrollbar, task, and view tests
zig build run -- samples\sample.md
.\scripts\update-release.ps1           # build into zig-out\test, update zig-out\release (even while it's open)
```

`update-release.ps1` renames a running `zig-out\release\bin\mdview.exe` aside and copies the new build in; the next
launch picks it up, and the old copy is deleted on a later run.

Requires Zig 0.17.1. Depends only on two pure-Zig sibling packages (see `build.zig.zon`): `vellum` (`../vellum`) and `qwire` (`../qwire`). No external downloads, no C/C++ toolchain, and no `libc`.

## Use

```powershell
mdview.exe file.md
mdview.exe folder          # browse a folder (no argument: the last folder opened)
mdview.exe --register      # add to Explorer's "Open with", and "Open in mdview" for folders (per user, no admin)
mdview.exe --unregister
mdview.exe --trace file.md # per-phase startup timings + paint time in the title bar
mdview.exe --software file.md # D2D's software rasterizer instead of the GPU
mdview.exe --light file.md # or --dark: ignore the Windows light/dark setting
mdview.exe --help          # or -h, /?: this list (in the console it was started from, else a message box)
```

| Key | Action |
|---|---|
| ↑ ↓ PgUp PgDn Space Home End, wheel | Scroll (when no caret or selection is active) |
| Ctrl + wheel, Ctrl +/−/0 | Zoom |
| Alt+← / Alt+→, Backspace, mouse back/forward | History |
| F5 | Reload (also automatic when the file changes on disk) |
| Ctrl+B, toolbar button | Sidebar: Contents, Files, or Search tab (remembered between runs) |
| Alt+↑ | Files: up a folder |
| Ctrl+P | Files: focus recursive type-to-filter box (`Up`/`Down`/`Enter`, `Esc` to clear) |
| Ctrl+Shift+F | Search: full-text search across the opened folder (`Up`/`Down`/`Enter` to jump to match) |
| Ctrl+R, toolbar button | Recent: toggle recent folders and files popover |
| Click on text, drag, double-click (word), triple-click (paragraph), Shift+click | Place caret / select text |
| F7 | Toggle persistent Caret Browsing |
| ← → ↑ ↓, Ctrl+← / →, Home / End, Ctrl+Home / End (+ Shift) | Move caret / extend selection |
| Ctrl+W / Ctrl+Shift+W | Expand / shrink selection (word → inline span → sentence or code line → block or table cell → container → section → document) |
| Click checkbox, Space / Enter (caret in task item) | Toggle GFM task-list checkbox in place on disk (`Enter` follows link if caret is on one) |
| Ctrl+Z, Ctrl+Y / Ctrl+Shift+Z | Undo / redo recent checkbox toggles |
| Ctrl+A, Ctrl+C | Select all, copy (plain text; tables tab-separated, formulas as LaTeX) |
| Ctrl+F, Enter / Shift+Enter, F3 / Shift+F3 | Find (all matches highlighted), next / previous |
| Ctrl+1 / 2 / 3 | CommonMark / GFM / Obsidian (wiki links) |
| Double-click block SVG | Open full-window vector SVG zoom lightbox (wheel or +/− zoom, drag or arrows pan, `0`/`Home` fit, `1` 100%, double-click fit/2.5×, `PgUp`/`PgDn`, `[`/`]`, or `←`/`→` step diagrams) |
| Esc | Close SVG lightbox, else recent popover, else find box, else warnings drawer, else clear selection, else dismiss caret, else close window |
| Ctrl+F4, Alt+F4 | Close |

Caret & selection: clicking directly on text places a temporary caret (dismissed on `Esc`, ~8 s idle, or when scrolled out of view with the mouse wheel); clicking a blank margin focuses the window without placing a caret. `F7` toggles persistent Caret Browsing starting from the first visible text block. `Ctrl+W` expands the selection structurally from the active selection, caret, or text under the mouse pointer, and `Ctrl+Shift+W` shrinks back along the exact expansion history.

Checkable task lists: GFM `- [ ]` / `- [x]` checkboxes are drawn as crisp Direct2D vector checkboxes with hover feedback and a hand cursor. Clicking a checkbox (or pressing `Space`, or `Enter` when not on a link, while a caret is inside a task item) patches only the single `' '` / `'x'` / `'X'` byte in place on disk using `vellum`'s exact UTF-8 byte offset — preserving formatting, UTF-8 BOM, and CRLF/LF line endings without scroll jumps. Before writing, `mdview` checks the file size, timestamp, and `[ ]`/`[x]` bytes on disk: external modifications reload cleanly with a warning bar notice, read-only/locked write failures are reported in the warning bar, and `Ctrl+Z` / `Ctrl+Y` (`Ctrl+Shift+Z`) undo or redo recent toggles per document.

Links: `#anchors` scroll to headings (GitHub slugs), native `{#id}` anchor attributes (heading trailing `{#id}`, bracketed spans `[text]{#id}`, inline `{#id}`, and standalone `{#id}` lines in GFM/Obsidian modes), and explicit HTML anchors (`<a id="..."></a>`, `<a id="..."/>`, `<a name="...">`, or `id="..."` on HTML tags, including inline inside tables). Relative `.md` links open in place (and scroll to any `#fragment`). Other local files
open with their default app, and you're asked first for programs and scripts. http(s) and mailto links open in the browser.

- Links that stay in mdview (anchors, local Markdown) are blue.
- Links that leave mdview (web, mail, other local files) are teal with a trailing ↗. Bare URLs skip the arrow.
- Broken links (missing local file, heading, or anchor, checked on every load/reload) are red and underlined, and do nothing when clicked.
- Hovering any link shows its target in a pill at the bottom-left.

Images: a paragraph containing only images (local files: PNG, JPEG, GIF, BMP, TIFF and whatever else Windows can decode,
plus SVG)
shows them at natural size, scaled down to fit and laid out side by side. Phone photos are rotated per their EXIF tag.
Sizes are read when the document loads; raster pixels are decoded on a background thread (downscaled to at most 2048 px)
and kept across live reloads. SVGs are parsed once into `qwire`'s `Document` and built into a vector `Drawing` on the
background thread, then played directly onto the window's Direct2D device context via a cached `ID2D1CommandList`
(with a device-local offscreen bitmap cache for filter-intensive or unusually complex SVGs) — staying razor-sharp at
every zoom and DPI with no re-rasterization on zoom, clean device-loss recovery, and live reload when SVG files change.
Theme and `:root` CSS variable changes rebuild SVGs from the cached `Document` without re-parsing XML: text with system
fonts, CSS stylesheets, `prefers-color-scheme` and `currentColor`, filters, masks, patterns, markers, and `paint-order`.
Missing and remote images show their alt text in a box. Images inside text (icons, badges, in table cells
and headings) sit on the baseline at their natural size; a picture inside a link follows that link. Double-clicking any
block-level SVG opens a full-window vector lightbox to zoom (cursor-anchored wheel, `+`/`−`, double-click toggle
fit/2.5×, `0`/`Home` fit, `1` 100%), pan (drag or arrow keys), and step through all block SVGs in the document
(`PgUp`/`PgDn`, `[`/`]`, `←`/`→`, or on-screen buttons).

Math: `$...$` inline (sits in the text; lines with tall formulas grow), `$$...$$` on its own line and ```` ```math ````
blocks are centred display formulas. Rendered by `qwire` with Cambria Math (OpenType `MATH`) directly onto Direct2D/DirectWrite. Formulas `qwire` can't parse show their source in red. Supports standard LaTeX/AMS math, `\color`/`\textcolor`/`\definecolor`, matrices, `\begin{cases}`, `\begin{align}`, `\begin{CD}`, and more.

Pandoc-style Markdown: like Pandoc, `$$...$$` is always a display formula on its own line (also right after a line of
text, or inside list items), and a `$$` block spread over several lines is never read as Markdown. Raw LaTeX outside
math becomes a block of its own: `\newpage`/`\clearpage`/`\pagebreak` disappear, math environments (`align`, ...)
are typeset, `tikzpicture` shows a "not shown" note, `tcolorbox` becomes a callout box (title, `colback`/`colframe`,
`\tcblower` divider), and other environments show their source.

Callouts: GitHub alerts (`> [!NOTE]`, `[!TIP]`, `[!IMPORTANT]`, `[!WARNING]`, `[!CAUTION]`) and Obsidian callouts
(`> [!example] Custom title`, any type) are drawn as boxes; titles keep their formatting and inline math.

Wide content: code blocks don't wrap, and tables keep their columns readable (up to about 10 em before
wrapping). Code, tables and display formulas wider than the column scroll sideways: with a touchpad's horizontal
swipe, Shift + mouse wheel, or the thin bar along the block's bottom edge (drag it, or click either side of the
thumb to page). Find scrolls a match into view sideways too.

Folders: `mdview <folder>`, a dropped folder, or "Open in mdview" on a folder in Explorer opens it in the sidebar's
Files tab, along with its `README.md` (or `index.md`) if it has one. The tab shows one folder at a time: an Up button
and the path from the opened folder, a live recursive type-to-filter box (`Ctrl+P`), then subfolders, then Markdown files,
in Explorer's order (hidden and dot entries skipped), updating as files come and go. Typing in the filter box searches all
indexed Markdown files under the opened folder root with filename/path ranking and subfolder hints (`Up`/`Down`/`Enter` to open, `Esc` to clear). Going up past the opened folder opens its parent. A single file shows its own folder. Wiki links that aren't next to the document are found by name anywhere under the opened folder (like an Obsidian vault).

Folder search & Recent items: the **Search** sidebar tab (`Ctrl+Shift+F`, pre-filled from a short single-line selection) runs an asynchronous, cancellable full-text search across all Markdown files under the opened folder, grouping matches by file with compact 1-line highlighted snippets; clicking a result (or `Up`/`Down` + `Enter`) opens the file and jumps directly to the matched occurrence. Recently opened folders and Markdown files (up to 12 each) are remembered in `HKCU\Software\mdview` and accessible anytime from the **Recent** toolbar button (`Ctrl+R`) or the welcome screen when `mdview` starts without an open file or folder. Started without arguments, mdview reopens the last folder if still present, or shows Recent Folders and Recent Files.

Footnotes (parsed natively by `vellum`): references (`text[^1]`, `[^note]`, Pandoc's inline
`^[text]`) become small superscript numbers, numbered in order of first use. Definitions (`[^note]: text`, with
indented continuation paragraphs, lists and code) are collected at the end, after a rule, as a numbered list.
Hovering a number previews the note; clicking jumps to it, and its ↩ jumps back. Undefined references stay as text and are reported in the warning bar.

Warnings & styling: UTF-8 errors, `vellum` Markdown diagnostics (unclosed front matter or LaTeX environments, undefined footnote references), `qwire` math/SVG diagnostics (syntax errors, unsupported commands/features, font
substitutions), and stylesheet/macro errors appear in a collapsible warning bar below the toolbar; clicking an item jumps to
its block, and **Copy** / **Copy all** buttons (or right-clicking a warning, or pressing `Ctrl+C` while hovering/expanded with no text selected) copy the diagnostic message(s) with full file path(s) to the clipboard. Project-wide `mdview.css` and `macros.tex` files are discovered automatically by walking up from the document's folder to the opened folder root and live-reloaded on change. YAML front matter layers on top with Pandoc's `math-font`, `macros` (relative `.tex` macro files), `header-includes` (LaTeX `\newcommand` / `\renewcommand` / `\DeclareMathOperator`
macros), and `css` (relative stylesheet paths).
Stylesheets support `@media (prefers-color-scheme)`, `light-dark()`, and `:root` custom properties (`--*`) which are
also forwarded to SVG diagrams as host `var()` values. See `samples/project/` (`mdview samples\project`) for a complete example of `mdview.css`, `macros.tex`, layered front matter, and themed SVGs.

## Layout

| File | What |
|---|---|
| `src/main.zig` | Window, message loop, scrolling, file loading, links, history, live reload |
| `src/doc.zig` | `vellum` push events → flat blocks with styled UTF-16 runs, anchors, YAML front matter (no Windows deps, has tests) |
| `src/view.zig` | Block layout with DirectWrite, painting with Direct2D, hit-testing |
| `src/images.zig`, `src/wic.zig` | Image cache, background WIC decoding & `qwire` SVG parse/build, direct D2D vector SVG playback, EXIF orientation |
| `src/lightbox.zig` | Full-window Direct2D SVG vector zoom lightbox (cursor-anchored zoom, pan, diagram stepping) |
| `src/math.zig` | LaTeX math: `qwire` glue, formula cache, inline objects |
| `src/style.zig` | Document/project CSS styling (`mdview.css`, front-matter `css:`) via `qwire` CSS |
| `src/warnings.zig` | Deduplicated document warnings (UTF-8, Markdown, math, SVG, CSS) |
| `src/callout.zig` | Callout boxes: colours (incl. xcolor expressions), drawing |
| `src/toc.zig` | Contents tab: headings, current-section highlight |
| `src/files.zig` | Files tab: folder listing, navigation, live updates, recursive type-to-filter; wiki-link index |
| `src/search.zig` | Search tab: asynchronous full-text folder search, 1-line snippets, and match jumping |
| `src/mru.zig` | Recent folders and files: MRU persistence in `HKCU`, Direct2D popover, and welcome list |
| `src/toolbar.zig` | Back/forward/recent toolbar drawn with Direct2D (Segoe MDL2 icons) |
| `src/findbar.zig` | Floating `Ctrl+F` find bar with match counter and Previous/Next/Close icon buttons (Segoe MDL2 icons) |
| `src/scrollbar.zig` | Custom Direct2D vertical scrollbar (geometry, hit-testing, painting) |
| `src/tasks.zig` | Safe single-byte task checkbox persistence and per-document undo/redo |
| `src/theme.zig` | Colours (light/dark follows Windows) and typography |
| `src/d2d.zig`, `src/win32.zig` | Hand-written Win32/Direct2D/DirectWrite bindings: only what's used |
| `src/shell.zig` | `--register` / `--unregister` |
| `res/mdview.rc`, `res/mdview.ico` | Icon and version info; `scripts/make-icon.ps1` draws the icon |

## Notes

- Dependencies & licences: pure Zig — sibling packages `vellum` (MIT) and `qwire` (MIT), plus Windows system DLLs only (no `libc` / UCRT).

- **GPU rendering by default.** Creating a GPU device loads the graphics driver: on the dev machine the first
  frame appears after about 370 ms, against about 120 ms with `--software` (D2D's software rasterizer, which
  paints a full 1900×1050 frame in about 3–4 ms). Both feel immediate in use.
- **Large files are laid out lazily.** Creating DirectWrite layouts costs about 1 ms per KB of text, and they
  use a lot of memory, so documents over about 30k characters start from estimated block heights. Only what's on
  screen gets laid out; the rest is measured in the background when idle, keeping the view steady while the
  scrollbar settles. Layouts far from the view are released. An 11 MB file opens in under a second (parsing is
  most of that) and uses about 200 MB, instead of 11 s and 3 GB. The table of contents works the same way.
- The remaining startup time is mostly Windows itself (the process loader and `ShowWindow`, plus graphics
  driver initialization in GPU mode); the vertical scrollbar is drawn directly with Direct2D rather than
  relying on the themed Win32 system scrollbar (`WS_VSCROLL` / `Common-Controls` v6).
