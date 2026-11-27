//! Document model: vellum push events flattened into a list of blocks with styled
//! UTF-16 text runs (ready for DirectWrite). Pure Zig, no Windows dependencies.

const std = @import("std");
const vellum = @import("vellum");
const Allocator = std.mem.Allocator;

pub const Style = packed struct(u16) {
    bold: bool = false,
    italic: bool = false,
    code: bool = false,
    strike: bool = false,
    underline: bool = false,
    link: bool = false,
    math: bool = false,
    image: bool = false,
    icon: bool = false, // decoration (e.g. the "leaves mdview" arrow), not document text
    display: bool = false, // with `math`: $$...$$ (display style)
    _pad: u6 = 0,

    fn eql(a: Style, b: Style) bool {
        return @as(u16, @bitCast(a)) == @as(u16, @bitCast(b));
    }
};

pub const no_link = std.math.maxInt(u32);

/// `start` is an absolute index into Doc.text.
pub const Run = struct { start: u32, len: u32, style: Style, link: u32 = no_link };
pub const Span = struct { start: u32 = 0, len: u32 = 0 };

pub const Marker = union(enum) {
    none,
    bullet: u8, // nesting depth (0-based) picks the glyph
    number: u32,
    task: bool, // checked?
};

pub const Kind = enum(u8) { paragraph, heading, code, math, hr, table, images, raw };

/// Raw LaTeX blocks (Pandoc-style raw_tex) that mdview can't typeset itself.
pub const RawKind = enum(u8) { none, tikz, other };

pub const Block = struct {
    kind: Kind,
    level: u8 = 0, // heading level 1..6
    depth: u8 = 0, // list nesting
    quote: u8 = 0, // blockquote nesting
    tight: bool = false, // inside a tight list item
    first_in_item: bool = false,
    marker: Marker = .none,
    text: Span = .{},
    runs: Span = .{},
    cells: Span = .{}, // tables
    images: Span = .{}, // image-only paragraphs
    raw: RawKind = .none, // for .raw blocks
    callout: u16 = 0, // innermost callout box this block is in (index + 1), 0 = none
    cols: u16 = 0,
};

pub const Align = enum(u8) { default, left, center, right };
pub const Cell = struct { text: Span, runs: Span, row: u32, col: u32, header: bool, alignment: Align };
pub const LinkKind = enum {
    anchor, // #heading in this document
    markdown, // local Markdown file: opens in mdview
    file, // other local file: opens in its default app
    external, // has a URL scheme: browser, mail app, ...
    footnote, // #fn-label (to the note) or #fnref-label (back to the reference)

    /// True when following the link takes you out of mdview.
    pub fn leaves(k: LinkKind) bool {
        return k == .file or k == .external;
    }
};

/// An image reference. Images in a paragraph on their own become an `.images` block;
/// elsewhere they stay as their "[alt]" text.
pub const Image = struct {
    src: []const u8,
    link: u32 = no_link, // enclosing link (clickable image), if any
    src_link: u32 = no_link, // the image's own link to its file
    alt: Span = .{}, // alt text (without the brackets)
    text: Span = .{}, // the whole "[alt]" placeholder in the text (replaced by the picture in text)
};

/// A callout box: a blockquote starting with "[!type] title" (GitHub alerts, Obsidian
/// callouts), or a LaTeX tcolorbox (converted to that form by the pre-pass).
pub const CalloutKind = enum(u8) {
    note,
    tip,
    important,
    warning,
    caution,
    box, // tcolorbox: colours from its options, title in a bar

    fn parse(name: []const u8) CalloutKind {
        const map = [_]struct { []const u8, CalloutKind }{
            .{ "tcolorbox", .box },  .{ "note", .note },       .{ "info", .note },        .{ "abstract", .note },
            .{ "summary", .note },   .{ "todo", .note },       .{ "example", .note },     .{ "quote", .note },
            .{ "tip", .tip },        .{ "hint", .tip },        .{ "success", .tip },      .{ "check", .tip },
            .{ "done", .tip },       .{ "important", .important }, .{ "warning", .warning }, .{ "attention", .warning },
            .{ "question", .warning }, .{ "help", .warning },  .{ "faq", .warning },      .{ "caution", .caution },
            .{ "danger", .caution }, .{ "error", .caution },   .{ "failure", .caution },  .{ "fail", .caution },
            .{ "bug", .caution },
        };
        for (map) |m| if (std.ascii.eqlIgnoreCase(name, m[0])) return m[1];
        return .note;
    }
};

pub const Callout = struct {
    kind: CalloutKind,
    title: Span = .{}, // may be empty (alerts then show their type, e.g. "Note")
    title_runs: Span = .{}, // styling of the title (bold, inline math, ...)
    quote: u8, // the blockquote level that forms the box
    depth: u8, // list nesting around the box
    back: []const u8 = "", // xcolor specs from tcolorbox options, e.g. "lightgray!25"
    frame: []const u8 = "",
};

/// A footnote: referenced as a superscript number link, its text in a section at the end.
pub const Footnote = struct {
    label: []const u8,
    ref_pos: u32 = no_link, // text position of the first reference
    block: u32 = no_link, // first block of the note in the footnote section
};

pub const Link = struct {
    target: []const u8,
    wiki: bool = false,
    autolink: bool = false, // bare URL: the text already shows the target
    kind: LinkKind = .anchor,
    broken: bool = false, // set by the app after checking the target exists
};

/// Classifies a link target from its text alone (no filesystem access).
pub fn classifyLink(target: []const u8, wiki: bool) LinkKind {
    if (std.mem.startsWith(u8, target, "#fn-") or std.mem.startsWith(u8, target, "#fnref-")) return .footnote;
    if (target.len == 0 or target[0] == '#') return .anchor;
    if (schemeOf(target) != null) return .external;
    const path = target[0 .. std.mem.indexOfAny(u8, target, "#?") orelse target.len];
    const ext = extOf(path);
    if (ext.len == 0) return if (wiki) .markdown else .file;
    return if (isMarkdownExt(ext)) .markdown else .file;
}

/// "https" from "https://...", null for relative paths and drive letters ("C:\...").
pub fn schemeOf(s: []const u8) ?[]const u8 {
    const colon = std.mem.indexOfScalar(u8, s, ':') orelse return null;
    if (colon < 2 or !std.ascii.isAlphabetic(s[0])) return null;
    for (s[0..colon]) |c| if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') return null;
    return s[0..colon];
}

fn extOf(path: []const u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return "";
    const slash = std.mem.lastIndexOfAny(u8, path, "/\\");
    if (slash) |sl| if (dot < sl) return "";
    return path[dot..];
}

pub const markdown_exts = [_][]const u8{ ".md", ".markdown", ".mdown", ".mkd", ".mkdn", ".mdwn", ".mdx", ".txt" };

pub fn isMarkdownExt(ext: []const u8) bool {
    for (markdown_exts) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    return false;
}

pub const Dialect = enum {
    commonmark,
    github,
    obsidian,

    pub fn extensions(d: Dialect) vellum.Extensions {
        return switch (d) {
            .commonmark => .commonmark,
            .github => .github_mdview,
            .obsidian => .obsidian,
        };
    }
    pub fn name(d: Dialect) []const u8 {
        return switch (d) {
            .commonmark => "CommonMark",
            .github => "GFM",
            .obsidian => "Obsidian",
        };
    }
    /// Cheap sniffing; GFM is the default.
    pub fn detect(src: []const u8) Dialect {
        if (std.mem.indexOf(u8, src, "[[")) |i| {
            if (std.mem.indexOfPos(u8, src, i, "]]") != null) return .obsidian;
        }
        return .github;
    }
};

/// Selected YAML front-matter keys (Pandoc conventions; unknown keys are ignored).
pub const FrontMatter = struct {
    math_font: ?[]const u8 = null,
    css: []const []const u8 = &.{},
    header_includes: []const u8 = "",
};

/// Diagnostic produced by `vellum` during Markdown parsing (e.g. unclosed front matter,
/// unclosed LaTeX environment, undefined footnote reference).
pub const MarkdownDiag = struct {
    line: u32,
    column: u32,
    message: []const u8,
};

pub const Doc = struct {
    arena: std.heap.ArenaAllocator,
    meta: FrontMatter = .{},
    text: std.ArrayList(u16) = .empty,
    runs: std.ArrayList(Run) = .empty,
    blocks: std.ArrayList(Block) = .empty,
    cells: std.ArrayList(Cell) = .empty,
    links: std.ArrayList(Link) = .empty,
    images: std.ArrayList(Image) = .empty,
    callouts: std.ArrayList(Callout) = .empty,
    footnotes: std.ArrayList(Footnote) = .empty, // in number order (1, 2, ...)
    diagnostics: std.ArrayList(MarkdownDiag) = .empty,
    anchors: std.StringHashMapUnmanaged(u32) = .empty, // heading slug -> block (see findHeading)

    pub fn deinit(self: *Doc) void {
        var arena = self.arena; // Doc itself lives in the arena
        arena.deinit();
    }
    pub fn slice(self: *const Doc, s: Span) []const u16 {
        return self.text.items[s.start..][0..s.len];
    }
    pub fn runsOf(self: *const Doc, s: Span) []const Run {
        return self.runs.items[s.start..][0..s.len];
    }
    pub fn cellsOf(self: *const Doc, s: Span) []const Cell {
        return self.cells.items[s.start..][0..s.len];
    }
    pub fn imagesOf(self: *const Doc, s: Span) []const Image {
        return self.images.items[s.start..][0..s.len];
    }

    // --- text ranges (selection, copy, find). Positions are indexes into `text`; only text
    // that belongs to blocks and table cells counts (not callout header lines etc.).

    /// The block (or table cell) text span containing `pos`.
    pub fn spanAt(self: *const Doc, pos: u32) ?Span {
        for (self.blocks.items) |b| {
            if (b.kind == .table) {
                for (self.cellsOf(b.cells)) |c| if (pos >= c.text.start and pos <= c.text.start + c.text.len) return c.text;
            } else if (pos >= b.text.start and pos <= b.text.start + b.text.len) return b.text;
        }
        return null;
    }

    /// The word around `pos` (letters, digits, '_'), within its block.
    pub fn wordAt(self: *const Doc, pos: u32) Span {
        const span = self.spanAt(pos) orelse return .{ .start = pos };
        const t = self.text.items;
        var a = pos;
        var b = pos;
        while (a > span.start and isWordChar(t[a - 1])) a -= 1;
        while (b < span.start + span.len and isWordChar(t[b])) b += 1;
        if (a == b and b < span.start + span.len) b += 1; // not on a word: select one character
        return .{ .start = a, .len = b - a };
    }

    /// Plain text of [a, b) for the clipboard: blocks separated by line breaks, table cells by
    /// tabs, decorations (link arrows) left out. Inline formulas copy as their LaTeX source.
    pub fn copyText(self: *const Doc, gpa: Allocator, a: u32, b: u32, out: *std.ArrayList(u16)) !void {
        var first = true;
        for (self.blocks.items) |blk| {
            if (blk.kind == .table) {
                var row: ?u32 = null;
                for (self.cellsOf(blk.cells), 0..) |c, k| {
                    if (c.text.start + c.text.len < a or c.text.start >= b) {
                        // Keep column positions for cells that are skipped inside a selected row.
                        if (row != null and row.? == c.row and c.text.start < b) try out.append(gpa, '\t');
                        continue;
                    }
                    if (row) |r| {
                        try out.appendSlice(gpa, if (r == c.row) &.{'\t'} else &.{ '\r', '\n' });
                    } else if (!first) try out.appendSlice(gpa, &.{ '\r', '\n' });
                    row = c.row;
                    first = false;
                    try self.appendRange(gpa, c.text, c.runs, a, b, out);
                    _ = k;
                }
                continue;
            }
            if (blk.text.start + blk.text.len < a or blk.text.start >= b) continue;
            if (blk.text.len == 0 and blk.kind != .hr) continue;
            if (!first) try out.appendSlice(gpa, &.{ '\r', '\n' });
            first = false;
            try self.appendRange(gpa, blk.text, blk.runs, a, b, out);
        }
    }

    fn appendRange(self: *const Doc, gpa: Allocator, span: Span, runs: Span, a: u32, b: u32, out: *std.ArrayList(u16)) !void {
        const lo = @max(a, span.start);
        const hi = @min(b, span.start + span.len);
        var p = lo;
        while (p < hi) : (p += 1) {
            if (self.isIcon(runs, p)) continue;
            const c = self.text.items[p];
            if (c == 0x2028) try out.appendSlice(gpa, &.{ '\r', '\n' }) else try out.append(gpa, c);
        }
    }

    fn isIcon(self: *const Doc, runs: Span, pos: u32) bool {
        for (self.runsOf(runs)) |r| if (pos >= r.start and pos < r.start + r.len) return r.style.icon;
        return false;
    }

    /// All case-insensitive occurrences of `query` inside blocks and table cells, in order.
    pub fn findAll(self: *const Doc, gpa: Allocator, query: []const u16, out: *std.ArrayList(Span)) !void {
        out.clearRetainingCapacity();
        if (query.len == 0) return;
        for (self.blocks.items) |b| {
            if (b.kind == .table) {
                for (self.cellsOf(b.cells)) |c| try self.findIn(gpa, c.text, query, out);
            } else try self.findIn(gpa, b.text, query, out);
            if (out.items.len >= 10000) return;
        }
    }

    fn findIn(self: *const Doc, gpa: Allocator, span: Span, query: []const u16, out: *std.ArrayList(Span)) !void {
        if (span.len < query.len) return;
        const t = self.text.items[span.start..][0..span.len];
        var i: usize = 0;
        outer: while (i + query.len <= t.len) : (i += 1) {
            for (query, 0..) |q, k| if (fold(t[i + k]) != fold(q)) continue :outer;
            try out.append(gpa, .{ .start = span.start + @as(u32, @intCast(i)), .len = @intCast(query.len) });
            i += query.len - 1;
        }
    }

    /// Link index at an absolute text position within the given run span.
    pub fn linkAt(self: *const Doc, runs: Span, pos: u32) ?u32 {
        for (self.runsOf(runs)) |r| {
            if (pos >= r.start and pos < r.start + r.len) return if (r.link != no_link) r.link else null;
        }
        return null;
    }

    /// A block's text without decorations (the arrow after links that leave mdview) or image
    /// placeholders ("[alt]"), like a browser's text content: for heading slugs and the TOC.
    /// Truncated to `buf`.
    pub fn plainText(self: *const Doc, b: Block, buf: []u16) []const u16 {
        var n: usize = 0;
        for (self.runsOf(b.runs)) |r| {
            if (r.style.icon or r.style.image) continue;
            const part = self.text.items[r.start..][0..@min(r.len, buf.len - n)];
            @memcpy(buf[n..][0..part.len], part);
            n += part.len;
        }
        return buf[0..n];
    }

    /// Finds the heading whose GitHub-style slug equals `fragment` (UTF-8, may be percent-encoded).
    pub fn findHeading(self: *const Doc, fragment: []const u8) ?usize {
        var want_buf: [512]u8 = undefined;
        const want = percentDecode(fragment, &want_buf);
        var lower: [512]u8 = undefined;
        if (want.len > lower.len) return null;
        return self.anchors.get(std.ascii.lowerString(&lower, want)) orelse null;
    }

    /// Heading anchors, GitHub-style: the slug, with "-1", "-2", ... for repeats. Lowercase keys.
    /// Explicit HTML `id="..."` / `<a name="...">` anchors recorded during parsing take priority.
    fn buildAnchors(self: *Doc) !void {
        if (self.blocks.items.len == 0) {
            self.anchors.clearRetainingCapacity();
            return;
        }
        // Clamp any trailing HTML anchor placed after the last block.
        const max_block: u32 = @intCast(self.blocks.items.len - 1);
        var ait = self.anchors.valueIterator();
        while (ait.next()) |v| {
            if (v.* > max_block) v.* = max_block;
        }

        const a = self.arena.allocator();
        var seen: std.StringHashMapUnmanaged(u32) = .empty; // slug -> times seen
        defer seen.deinit(a);
        for (self.blocks.items, 0..) |b, i| {
            if (b.kind != .heading) continue;
            var tbuf: [512]u16 = undefined;
            var buf: [512]u8 = undefined;
            const slug = slugify(self.plainText(b, &tbuf), &buf);
            const key = try a.alloc(u8, slug.len);
            _ = std.ascii.lowerString(key, slug);
            const n = try seen.getOrPut(a, key);
            if (!n.found_existing) n.value_ptr.* = 0;
            const full = if (n.value_ptr.* == 0) key else try std.fmt.allocPrint(a, "{s}-{d}", .{ key, n.value_ptr.* });
            n.value_ptr.* += 1;
            const e = try self.anchors.getOrPut(a, full);
            if (!e.found_existing) e.value_ptr.* = @intCast(i);
        }
    }
};

fn percentDecode(s: []const u8, buf: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len and n < buf.len) : (n += 1) {
        if (s[i] == '%' and i + 2 < s.len) {
            if (std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16)) |v| {
                buf[n] = v;
                i += 3;
                continue;
            } else |_| {}
        }
        buf[n] = s[i];
        i += 1;
    }
    return buf[0..n];
}

/// GitHub-ish heading slug: lowercase, keep letters/digits/-/_, spaces become '-'.
pub fn slugify(text: []const u16, buf: []u8) []const u8 {
    var n: usize = 0;
    var it = std.unicode.Utf16LeIterator.init(text);
    while (it.nextCodepoint() catch null) |cp| {
        if (cp < 0x80) {
            const c: u8 = @intCast(cp);
            const out: ?u8 = if (std.ascii.isAlphanumeric(c)) std.ascii.toLower(c) else switch (c) {
                ' ' => '-',
                '-', '_' => c,
                else => null,
            };
            if (out) |o| {
                if (n >= buf.len) break;
                buf[n] = o;
                n += 1;
            }
        } else {
            var tmp: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(cp, &tmp) catch continue;
            if (n + len > buf.len) break;
            @memcpy(buf[n..][0..len], tmp[0..len]);
            n += len;
        }
    }
    return buf[0..n];
}

// ---------------------------------------------------------------- parsing

pub fn parse(gpa: Allocator, source: []const u8, dialect: Dialect) !*Doc {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const doc = try arena.allocator().create(Doc);
    doc.* = .{ .arena = arena };
    errdefer doc.deinit();

    // UTF-16 never needs more code units than UTF-8 has bytes.
    try doc.text.ensureTotalCapacity(doc.arena.allocator(), source.len + 64);

    var diag = vellum.Diagnostics.init(gpa);
    defer diag.deinit();

    var b: Builder = .{ .doc = doc, .gpa = doc.arena.allocator() };
    try vellum.parse(gpa, source, .{
        .extensions = dialect.extensions(),
        .diagnostics = &diag,
    }, &b);

    for (diag.items.items) |d| {
        try doc.diagnostics.append(doc.arena.allocator(), .{
            .line = d.line,
            .column = d.column,
            .message = try doc.arena.allocator().dupe(u8, d.message),
        });
    }

    try doc.buildAnchors();
    return doc;
}

fn appendSuperscript(a: Allocator, out: *std.ArrayList(u16), n: u32) !void {
    const sup = [_]u16{ 0x2070, 0x00B9, 0x00B2, 0x00B3, 0x2074, 0x2075, 0x2076, 0x2077, 0x2078, 0x2079 };
    var buf: [20]u8 = undefined;
    const digits = std.fmt.bufPrint(&buf, "{d}", .{n}) catch return;
    for (digits) |c| try out.append(a, sup[c - '0']);
}

fn isWordChar(c: u16) bool {
    if (c < 0x80) return std.ascii.isAlphanumeric(@intCast(c)) or c == '_';
    return c != 0x2028 and c != 0x00A0 and c != 0x202F and !(c >= 0x2000 and c <= 0x206F); // letters etc.
}

/// Simple case folding for find: ASCII and Latin-1 letters.
fn fold(c: u16) u16 {
    if (c >= 'A' and c <= 'Z') return c + 32;
    if (c >= 0xC0 and c <= 0xDE and c != 0xD7) return c + 32;
    return c;
}

fn isBlank(c: u16) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x2028;
}

fn unquoteYaml(a: Allocator, raw: []const u8) ![]const u8 {
    const t = std.mem.trim(u8, raw, " \t\r");
    if (t.len >= 2 and t[0] == '\'' and t[t.len - 1] == '\'') {
        // Single-quoted YAML: '' escapes a literal single quote.
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 1;
        const end = t.len - 1;
        while (i < end) : (i += 1) {
            if (t[i] == '\'' and i + 1 < end and t[i + 1] == '\'') i += 1;
            try out.append(a, t[i]);
        }
        return out.toOwnedSlice(a);
    }
    if (t.len >= 2 and t[0] == '"' and t[t.len - 1] == '"') {
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 1;
        const end = t.len - 1;
        while (i < end) : (i += 1) {
            if (t[i] == '\\' and i + 1 < end) {
                i += 1;
                const c: u8 = switch (t[i]) {
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    '"' => '"',
                    '\\' => '\\',
                    else => blk: {
                        try out.append(a, '\\');
                        break :blk t[i];
                    },
                };
                try out.append(a, c);
            } else try out.append(a, t[i]);
        }
        return out.toOwnedSlice(a);
    }
    // Strip trailing inline comment (` #...`) on unquoted scalars.
    var end = t.len;
    if (std.mem.indexOf(u8, t, " #")) |ci| end = ci;
    if (std.mem.indexOf(u8, t, "\t#")) |ci| end = @min(end, ci);
    return a.dupe(u8, std.mem.trimEnd(u8, t[0..end], " \t"));
}

fn lineIndent(line: []const u8) usize {
    var n: usize = 0;
    while (n < line.len and (line[n] == ' ' or line[n] == '\t')) n += 1;
    return n;
}

fn parseYamlFrontMatter(a: Allocator, yaml: []const u8) !FrontMatter {
    var meta: FrontMatter = .{};
    var css_list: std.ArrayList([]const u8) = .empty;
    var header_buf: std.ArrayList(u8) = .empty;

    var lines: std.ArrayList([]const u8) = .empty;
    var p: usize = 0;
    while (p < yaml.len) {
        const nl = std.mem.indexOfScalarPos(u8, yaml, p, '\n') orelse yaml.len;
        try lines.append(a, std.mem.trimEnd(u8, yaml[p..nl], "\r"));
        p = @min(nl + 1, yaml.len);
    }

    var i: usize = 0;
    while (i < lines.items.len) {
        const raw = lines.items[i];
        const trimmed = std.mem.trim(u8, raw, " \t");
        if (trimmed.len == 0 or trimmed[0] == '#' or lineIndent(raw) != 0) {
            i += 1;
            continue;
        }
        const colon = std.mem.indexOfScalar(u8, raw, ':') orelse {
            i += 1;
            continue;
        };
        const key = std.mem.trim(u8, raw[0..colon], " \t");
        const val = std.mem.trim(u8, raw[colon + 1 ..], " \t");
        i += 1;

        if (std.mem.eql(u8, key, "math-font")) {
            const v = try unquoteYaml(a, val);
            if (v.len > 0) meta.math_font = v;
        } else if (std.mem.eql(u8, key, "css")) {
            if (val.len >= 2 and val[0] == '[' and val[val.len - 1] == ']') {
                var it = std.mem.splitScalar(u8, val[1 .. val.len - 1], ',');
                while (it.next()) |item| {
                    const v = try unquoteYaml(a, item);
                    if (v.len > 0) try css_list.append(a, v);
                }
            } else if (val.len > 0) {
                const v = try unquoteYaml(a, val);
                if (v.len > 0) try css_list.append(a, v);
            } else {
                while (i < lines.items.len) : (i += 1) {
                    const sub = lines.items[i];
                    const st = std.mem.trim(u8, sub, " \t");
                    if (st.len == 0 or st[0] == '#') continue;
                    if (lineIndent(sub) == 0 and !std.mem.startsWith(u8, st, "- ")) break;
                    if (std.mem.startsWith(u8, st, "- ")) {
                        const v = try unquoteYaml(a, st[2..]);
                        if (v.len > 0) try css_list.append(a, v);
                    } else break;
                }
            }
        } else if (std.mem.eql(u8, key, "header-includes")) {
            const is_block = val.len > 0 and (val[0] == '|' or val[0] == '>');
            if (is_block) {
                var base_indent: ?usize = null;
                while (i < lines.items.len) : (i += 1) {
                    const sub = lines.items[i];
                    const st = std.mem.trim(u8, sub, " \t");
                    if (st.len == 0) {
                        if (header_buf.items.len > 0) try header_buf.append(a, '\n');
                        continue;
                    }
                    const ind = lineIndent(sub);
                    if (ind == 0) break;
                    if (base_indent == null) base_indent = ind;
                    const cut = @min(base_indent.?, ind);
                    if (header_buf.items.len > 0 and header_buf.items[header_buf.items.len - 1] != '\n')
                        try header_buf.append(a, '\n');
                    try header_buf.appendSlice(a, sub[cut..]);
                }
            } else if (val.len > 0) {
                const v = try unquoteYaml(a, val);
                if (v.len > 0) {
                    if (header_buf.items.len > 0) try header_buf.append(a, '\n');
                    try header_buf.appendSlice(a, v);
                }
            } else {
                // Block sequence (`- \newcommand{...}` or `- | ...`)
                while (i < lines.items.len) : (i += 1) {
                    const sub = lines.items[i];
                    const st = std.mem.trim(u8, sub, " \t");
                    if (st.len == 0 or st[0] == '#') continue;
                    if (lineIndent(sub) == 0 and !std.mem.startsWith(u8, st, "- ")) break;
                    if (std.mem.startsWith(u8, st, "- ")) {
                        const v = try unquoteYaml(a, st[2..]);
                        if (v.len > 0) {
                            if (header_buf.items.len > 0) try header_buf.append(a, '\n');
                            try header_buf.appendSlice(a, v);
                        }
                    } else break;
                }
            }
        }
    }

    if (css_list.items.len > 0) meta.css = try css_list.toOwnedSlice(a);
    if (header_buf.items.len > 0) meta.header_includes = try header_buf.toOwnedSlice(a);
    return meta;
}

const List = struct { ordered: bool, next: u32, tight: bool };

const Open = struct {
    kind: Kind,
    level: u8 = 0,
    raw: RawKind = .none,
    text_start: u32,
    run_start: u32,
    implicit: bool = false, // paragraph opened for bare text in a tight list item
    html: bool = false,
    img_start: u32 = 0,
    img_only: bool = true, // nothing but images (and whitespace) so far
};

const Builder = struct {
    doc: *Doc,
    gpa: Allocator,

    quote: u8 = 0,
    lists: [32]List = undefined,
    nlists: u8 = 0,
    pending: Marker = .none,
    item_start: bool = false,

    open: ?Open = null,
    run_floor: u32 = 0,
    ignore_block: bool = false,

    // tables
    in_cell: bool = false,
    cell_text: u32 = 0,
    cell_align: Align = .default,
    table_cells: u32 = 0,
    table_cols: u16 = 0,
    row: u32 = 0,
    col: u32 = 0,

    // callouts
    quote_callout: [32]u16 = @splat(0),
    in_callout_title: bool = false,
    title_text: u32 = 0,
    title_callout: u16 = 0,

    // footnotes
    footnotes_started: bool = false,
    fn_start_block: usize = 0,

    // inline style state
    bold: u16 = 0,
    italic: u16 = 0,
    code: u16 = 0,
    strike: u16 = 0,
    underline: u16 = 0,
    math: u16 = 0,
    image: u16 = 0,
    icon: u16 = 0,
    display: u16 = 0,
    link: u32 = no_link,
    link_stack: [16]u32 = undefined,
    nlink: u8 = 0,
    cur_img: u32 = no_link,
    split_display: bool = false,

    // HTML tag stripping state
    in_tag: bool = false,

    fn style(b: *const Builder) Style {
        return .{
            .bold = b.bold > 0,
            .italic = b.italic > 0,
            .code = b.code > 0,
            .strike = b.strike > 0,
            .underline = b.underline > 0,
            .link = b.link != no_link,
            .math = b.math > 0,
            .image = b.image > 0,
            .icon = b.icon > 0,
            .display = b.display > 0,
        };
    }

    fn textLen(b: *const Builder) u32 {
        return @intCast(b.doc.text.items.len);
    }

    fn innermostCallout(b: *const Builder) u16 {
        var q: usize = @min(b.quote, b.quote_callout.len - 1);
        while (q > 0) : (q -= 1) if (b.quote_callout[q] != 0) return b.quote_callout[q];
        return 0;
    }

    // --- vellum push-event callbacks

    pub fn enterBlock(b: *Builder, block: vellum.Block, _: vellum.SourceSpan) !void {
        switch (block) {
            .document, .table_head, .table_body, .front_matter => {},
            else => try b.closeImplicit(),
        }
        switch (block) {
            .document, .table_head, .table_body => {},
            .front_matter => |fm| {
                if (fm.kind == .yaml) {
                    b.doc.meta = try parseYamlFrontMatter(b.gpa, fm.raw);
                }
            },
            .block_quote => {
                b.quote +|= 1;
                if (b.quote < b.quote_callout.len) b.quote_callout[b.quote] = 0;
            },
            .callout => |c| {
                b.quote +|= 1;
                var co: Callout = .{
                    .kind = CalloutKind.parse(c.kind_name),
                    .quote = b.quote,
                    .depth = @intCast(@min(b.nlists, 255)),
                };
                if (c.attrs.len > 0) {
                    var parts = std.mem.splitScalar(u8, c.attrs, '|');
                    while (parts.next()) |opt| {
                        const eq = std.mem.indexOfScalar(u8, opt, '=') orelse continue;
                        const v = try b.gpa.dupe(u8, opt[eq + 1 ..]);
                        if (std.mem.eql(u8, opt[0..eq], "colback")) co.back = v;
                        if (std.mem.eql(u8, opt[0..eq], "colframe")) co.frame = v;
                    }
                }
                try b.doc.callouts.append(b.gpa, co);
                const id: u16 = @intCast(b.doc.callouts.items.len);
                if (b.quote < b.quote_callout.len) b.quote_callout[b.quote] = id;
            },
            .callout_title => {
                b.in_callout_title = true;
                b.title_callout = b.innermostCallout();
                b.title_text = b.textLen();
                b.run_floor = @intCast(b.doc.runs.items.len);
            },
            .list => |l| {
                if (b.nlists < b.lists.len) {
                    b.lists[b.nlists] = .{
                        .ordered = l.kind == .ordered,
                        .next = l.start,
                        .tight = l.tight,
                    };
                }
                b.nlists +|= 1;
            },
            .list_item => |li| {
                b.item_start = true;
                if (li.is_task) {
                    b.pending = .{ .task = li.checked };
                } else if (b.nlists > 0 and b.nlists <= b.lists.len) {
                    const l = &b.lists[b.nlists - 1];
                    if (l.ordered) {
                        b.pending = .{ .number = l.next };
                        l.next += 1;
                    } else b.pending = .{ .bullet = b.nlists - 1 };
                }
            },
            .thematic_break => {
                b.open = .{ .kind = .hr, .text_start = b.textLen(), .run_start = @intCast(b.doc.runs.items.len) };
                try b.finish();
            },
            .heading => |h| b.begin(.heading, @intCast(@min(h.level, 6))),
            .code_block => |cb| {
                const kind: Kind = if (std.ascii.eqlIgnoreCase(cb.lang, "math"))
                    .math
                else if (std.mem.eql(u8, cb.lang, "{=latex}"))
                    .raw
                else
                    .code;
                b.begin(kind, 0);
            },
            .math_block => b.begin(.math, 0),
            .raw_latex => |rl| switch (rl.kind) {
                .page_break => b.ignore_block = true,
                .math_env => b.begin(.math, 0),
                .tikz => {
                    b.begin(.raw, 0);
                    b.open.?.raw = .tikz;
                },
                .tcolorbox, .other => {
                    b.begin(.raw, 0);
                    b.open.?.raw = .other;
                },
            },
            .html_block => {
                b.begin(.paragraph, 0);
                b.open.?.html = true;
                b.in_tag = false;
            },
            .paragraph => b.begin(.paragraph, 0),
            .table => |t| {
                b.table_cells = @intCast(b.doc.cells.items.len);
                b.table_cols = @intCast(@min(t.alignments.len, 1024));
                b.row = 0;
            },
            .table_row => b.col = 0,
            .table_cell => |cell| {
                b.in_cell = true;
                b.cell_text = b.textLen();
                b.run_floor = @intCast(b.doc.runs.items.len);
                b.cell_align = switch (cell.alignment) {
                    .left => .left,
                    .center => .center,
                    .right => .right,
                    .default => .default,
                };
            },
            .footnote_def => |fd| {
                if (!b.footnotes_started) {
                    b.footnotes_started = true;
                    b.quote = 0;
                    b.nlists = 0;
                    b.pending = .none;
                    b.open = .{ .kind = .hr, .text_start = b.textLen(), .run_start = @intCast(b.doc.runs.items.len) };
                    try b.finish();
                }
                const slot = try b.ensureFootnote(fd.index, fd.label);
                slot.block = @intCast(b.doc.blocks.items.len);
                b.fn_start_block = b.doc.blocks.items.len;
                b.lists[0] = .{ .ordered = true, .next = fd.index + 1, .tight = false };
                b.nlists = 1;
                b.pending = .{ .number = fd.index };
                b.item_start = true;
            },
        }
    }

    pub fn leaveBlock(b: *Builder, block: vellum.Block, _: vellum.SourceSpan) !void {
        switch (block) {
            .document, .front_matter, .thematic_break, .table_head, .table_body => {},
            .block_quote, .callout => {
                try b.closeImplicit();
                if (b.quote < b.quote_callout.len) b.quote_callout[b.quote] = 0;
                b.quote -|= 1;
            },
            .callout_title => {
                if (b.title_callout != 0) {
                    const co = &b.doc.callouts.items[b.title_callout - 1];
                    co.title = .{ .start = b.title_text, .len = b.textLen() - b.title_text };
                    co.title_runs = .{ .start = b.run_floor, .len = @as(u32, @intCast(b.doc.runs.items.len)) - b.run_floor };
                }
                b.in_callout_title = false;
                b.title_callout = 0;
            },
            .list => {
                try b.closeImplicit();
                b.nlists -|= 1;
            },
            .list_item => {
                try b.closeImplicit();
                if (b.pending != .none) { // empty item: still show its marker
                    b.begin(.paragraph, 0);
                    try b.finish();
                }
            },
            .heading, .code_block, .math_block, .html_block, .paragraph => try b.finish(),
            .raw_latex => {
                if (b.ignore_block) {
                    b.ignore_block = false;
                } else {
                    try b.finish();
                }
            },
            .table_cell => |cell| {
                const runs_start = b.run_floor;
                try b.doc.cells.append(b.gpa, .{
                    .text = .{ .start = b.cell_text, .len = b.textLen() - b.cell_text },
                    .runs = .{ .start = runs_start, .len = @as(u32, @intCast(b.doc.runs.items.len)) - runs_start },
                    .row = b.row,
                    .col = b.col,
                    .header = cell.header,
                    .alignment = b.cell_align,
                });
                b.in_cell = false;
                b.col += 1;
            },
            .table_row => b.row += 1,
            .table => {
                const n: u32 = @as(u32, @intCast(b.doc.cells.items.len)) - b.table_cells;
                var blk = b.newBlock(.table);
                blk.cells = .{ .start = b.table_cells, .len = n };
                blk.cols = b.table_cols;
                try b.doc.blocks.append(b.gpa, blk);
            },
            .footnote_def => |fd| {
                try b.closeImplicit();
                // Append clickable backref arrow (`↩` -> `#fnref-label`) to the last paragraph of the note.
                const target = try std.fmt.allocPrint(b.gpa, "#fnref-{s}", .{fd.label});
                const blocks = b.doc.blocks.items;
                if (blocks.len > b.fn_start_block and blocks[blocks.len - 1].kind == .paragraph and
                    blocks[blocks.len - 1].text.start + blocks[blocks.len - 1].text.len == b.textLen() and
                    blocks[blocks.len - 1].runs.start + blocks[blocks.len - 1].runs.len == b.doc.runs.items.len)
                {
                    const last = &b.doc.blocks.items[blocks.len - 1];
                    b.run_floor = last.runs.start;
                    try b.appendUnits(&.{' '});
                    try b.pushLink(target, false, false);
                    try b.appendUnits(&.{0x21A9});
                    b.popLink();
                    last.text.len = b.textLen() - last.text.start;
                    last.runs.len = @as(u32, @intCast(b.doc.runs.items.len)) - last.runs.start;
                } else {
                    b.begin(.paragraph, 0);
                    try b.pushLink(target, false, false);
                    try b.appendUnits(&.{0x21A9});
                    b.popLink();
                    try b.finish();
                }
                b.nlists = 0;
            },
        }
    }

    fn ensureFootnote(b: *Builder, index: u32, label: []const u8) !*Footnote {
        while (b.doc.footnotes.items.len < index) {
            try b.doc.footnotes.append(b.gpa, .{ .label = "" });
        }
        const f = &b.doc.footnotes.items[index - 1];
        if (f.label.len == 0) f.label = try b.gpa.dupe(u8, label);
        return f;
    }

    /// Ends the open paragraph before a display formula: kept if it has visible text,
    /// otherwise dropped (its list marker, if any, moves on to the formula).
    fn endParagraphPart(b: *Builder) !void {
        const o = b.open orelse return;
        for (b.doc.text.items[o.text_start..]) |c| if (!isBlank(c)) return b.finish();
        b.doc.text.items.len = o.text_start;
        b.doc.runs.items.len = o.run_start;
        b.open = null;
    }

    fn begin(b: *Builder, kind: Kind, level: u8) void {
        b.open = .{
            .kind = kind,
            .level = level,
            .text_start = b.textLen(),
            .run_start = @intCast(b.doc.runs.items.len),
            .img_start = @intCast(b.doc.images.items.len),
        };
        b.run_floor = b.open.?.run_start;
    }

    fn closeImplicit(b: *Builder) !void {
        if (b.open) |o| if (o.implicit) try b.finish();
    }

    fn newBlock(b: *Builder, kind: Kind) Block {
        const tight = b.nlists > 0 and b.nlists <= b.lists.len and b.lists[b.nlists - 1].tight;
        const blk: Block = .{
            .kind = kind,
            .depth = @intCast(@min(b.nlists, 255)),
            .quote = b.quote,
            .tight = tight,
            .first_in_item = b.item_start,
            .marker = b.pending,
            .callout = b.innermostCallout(),
        };
        b.pending = .none;
        b.item_start = false;
        return blk;
    }

    fn finish(b: *Builder) !void {
        const o = b.open orelse return;
        b.open = null;
        const doc_text = &b.doc.text;
        if (o.kind == .code or o.kind == .math or o.kind == .raw) {
            while (doc_text.items.len > o.text_start and doc_text.items[doc_text.items.len - 1] == '\n') doc_text.items.len -= 1;
        }
        var text_start = o.text_start;
        if (o.kind == .paragraph and !o.html) {
            // Trim surrounding whitespace (left over when display math was split out).
            while (doc_text.items.len > text_start and isBlank(doc_text.items[doc_text.items.len - 1])) doc_text.items.len -= 1;
            if (doc_text.items.len == text_start and b.pending == .none) {
                b.doc.runs.items.len = o.run_start; // nothing left: no block
                return;
            }
            while (text_start < doc_text.items.len and isBlank(doc_text.items[text_start])) text_start += 1;
            for (b.doc.runs.items[o.run_start..]) |*r| {
                if (r.start + r.len <= text_start) {
                    r.len = 0;
                } else if (r.start < text_start) {
                    r.len -= text_start - r.start;
                    r.start = text_start;
                }
            }
        }
        if (o.html) {
            var visible = false;
            for (doc_text.items[o.text_start..]) |c| {
                if (c != ' ' and c != 0x2028 and c != '\n') visible = true;
            }
            if (!visible) {
                doc_text.items.len = o.text_start;
                b.doc.runs.items.len = o.run_start;
                return;
            }
        }
        // Runs may extend past trimmed text; clamp them.
        const end: u32 = @intCast(doc_text.items.len);
        for (b.doc.runs.items[o.run_start..]) |*r| {
            if (r.start >= end) r.len = 0 else if (r.start + r.len > end) r.len = end - r.start;
        }
        const nimg: u32 = @as(u32, @intCast(b.doc.images.items.len)) - o.img_start;
        const images_only = o.kind == .paragraph and !o.html and nimg > 0 and o.img_only;
        var blk = b.newBlock(if (images_only) .images else o.kind);
        if (images_only) blk.images = .{ .start = o.img_start, .len = nimg };
        blk.raw = o.raw;
        blk.level = o.level;
        blk.text = .{ .start = text_start, .len = end - text_start };
        blk.runs = .{ .start = o.run_start, .len = @as(u32, @intCast(b.doc.runs.items.len)) - o.run_start };
        try b.doc.blocks.append(b.gpa, blk);
    }

    // --- span events

    fn pushLink(b: *Builder, target: []const u8, wiki: bool, autolink: bool) !void {
        if (b.nlink < b.link_stack.len) b.link_stack[b.nlink] = b.link;
        b.nlink +|= 1;
        b.link = @intCast(b.doc.links.items.len);
        try b.doc.links.append(b.gpa, .{
            .target = try b.gpa.dupe(u8, target),
            .wiki = wiki,
            .autolink = autolink,
            .kind = classifyLink(target, wiki),
        });
    }
    fn popLink(b: *Builder) void {
        b.nlink -|= 1;
        b.link = if (b.nlink < b.link_stack.len) b.link_stack[b.nlink] else no_link;
    }

    pub fn enterSpan(b: *Builder, span: vellum.Span, _: vellum.SourceSpan) !void {
        if (b.ignore_block) return;
        switch (span) {
            .emphasis => b.italic += 1,
            .strong => b.bold += 1,
            .code => b.code += 1,
            .strikethrough => b.strike += 1,
            .math_inline => b.math += 1,
            .math_display => {
                // Like Pandoc/GitHub: $$...$$ is a display formula on its own line, even when
                // it shares a paragraph with text. Split the paragraph around it.
                if (b.open) |o| if (o.kind == .paragraph and !o.html) {
                    try b.endParagraphPart();
                    b.begin(.math, 0);
                    b.split_display = true;
                };
                b.math += 1;
                b.display += 1;
            },
            .link => |l| try b.pushLink(l.href, false, l.autolink),
            .wikilink => |wl| try b.pushLink(wl.target, true, false),
            .footnote_ref => |fr| {
                if (b.open == null and !b.in_cell and !b.in_callout_title) {
                    b.begin(.paragraph, 0);
                    b.open.?.implicit = true;
                }
                const slot = try b.ensureFootnote(fr.index, fr.label);
                if (slot.ref_pos == no_link) slot.ref_pos = b.textLen();
                const target = try std.fmt.allocPrint(b.gpa, "#fn-{s}", .{fr.label});
                try b.pushLink(target, false, false);
                var sup_units: std.ArrayList(u16) = .empty;
                defer sup_units.deinit(b.gpa);
                try appendSuperscript(b.gpa, &sup_units, fr.index);
                try b.appendUnits(sup_units.items);
                b.popLink();
            },
            .image => |im| {
                if (b.open == null and !b.in_cell and !b.in_callout_title) {
                    b.begin(.paragraph, 0);
                    b.open.?.implicit = true;
                }
                const outer = b.link;
                try b.pushLink(im.src, false, false);
                const src_link = b.link;
                // In a link ([![badge](b.svg)](url)), the picture's text belongs to that link.
                if (outer != no_link) b.link = outer;
                b.image += 1;
                const start = b.textLen();
                try b.appendStyled("[");
                b.cur_img = @intCast(b.doc.images.items.len);
                try b.doc.images.append(b.gpa, .{
                    .src = b.doc.links.items[src_link].target,
                    .link = outer,
                    .src_link = src_link,
                    .alt = .{ .start = b.textLen() },
                    .text = .{ .start = start },
                });
            },
        }
    }

    pub fn leaveSpan(b: *Builder, span: vellum.Span, _: vellum.SourceSpan) !void {
        if (b.ignore_block) return;
        switch (span) {
            .emphasis => b.italic -|= 1,
            .strong => b.bold -|= 1,
            .code => b.code -|= 1,
            .strikethrough => b.strike -|= 1,
            .math_inline => b.math -|= 1,
            .math_display => {
                b.math -|= 1;
                b.display -|= 1;
                if (b.split_display) {
                    b.split_display = false;
                    try b.finish();
                }
            },
            .link, .wikilink => {
                if (b.link != no_link) {
                    const l = b.doc.links.items[b.link];
                    if (l.kind.leaves() and !l.autolink) {
                        b.icon += 1;
                        try b.appendUnits(&.{ 0x202F, 0x2197 }); // narrow no-break space, NE arrow
                        b.icon -= 1;
                    }
                }
                b.popLink();
            },
            .footnote_ref => {},
            .image => {
                const cur = b.cur_img;
                if (cur != no_link) {
                    const img = &b.doc.images.items[cur];
                    img.alt.len = b.textLen() - img.alt.start;
                    b.cur_img = no_link;
                }
                try b.appendStyled("]");
                if (cur != no_link) {
                    const img = &b.doc.images.items[cur];
                    img.text.len = b.textLen() - img.text.start;
                }
                b.image -|= 1;
                b.popLink();
            },
        }
    }

    // --- text events

    pub fn text(b: *Builder, kind: vellum.TextKind, s: []const u8, _: vellum.SourceSpan) !void {
        if (b.ignore_block) return;
        if (b.open == null and !b.in_cell and !b.in_callout_title) {
            b.begin(.paragraph, 0);
            b.open.?.implicit = true;
        }
        const in_code_block = if (b.open) |o| o.kind == .code or o.kind == .math or o.kind == .raw else false;
        switch (kind) {
            .normal, .code, .math, .entity => try b.appendStyled(s),
            .hard_break => try b.appendUnits(&.{if (in_code_block) '\n' else 0x2028}),
            .soft_break => try b.appendUnits(&.{' '}),
            .html => if (b.open != null and b.open.?.html) try b.appendHtmlBlock(s) else try b.appendInlineHtml(s),
        }
    }

    fn appendStyled(b: *Builder, s: []const u8) !void {
        const start = b.textLen();
        try b.doc.text.ensureUnusedCapacity(b.gpa, s.len);
        appendUtf8AssumeCapacity(&b.doc.text, s);
        try b.addRun(start, b.textLen() - start);
    }

    fn appendUnits(b: *Builder, units: []const u16) !void {
        const start = b.textLen();
        try b.doc.text.appendSlice(b.gpa, units);
        try b.addRun(start, @intCast(units.len));
    }

    fn addRun(b: *Builder, start: u32, len: u32) !void {
        if (len == 0) return;
        if (b.image == 0 and b.icon == 0) if (b.open) |*o| if (o.img_only) {
            for (b.doc.text.items[start..][0..len]) |c| {
                if (!isBlank(c)) {
                    o.img_only = false;
                    break;
                }
            }
        };
        const st = b.style();
        const runs = &b.doc.runs;
        if (runs.items.len > b.run_floor) {
            const last = &runs.items[runs.items.len - 1];
            if (last.style.eql(st) and last.link == b.link and last.start + last.len == start) {
                last.len += len;
                return;
            }
        }
        try runs.append(b.gpa, .{ .start = start, .len = len, .style = st, .link = b.link });
    }

    fn appendEntity(b: *Builder, s: []const u8) !void {
        var ebuf: [8]u8 = undefined;
        if (vellum.entities.decode(s, &ebuf)) |dec| {
            try b.appendStyled(dec.text);
        } else {
            try b.appendStyled(s);
        }
    }

    fn appendInlineHtml(b: *Builder, s: []const u8) !void {
        try b.registerHtmlTagAnchor(s);
        if (isTag(s, "br")) try b.appendUnits(&.{0x2028});
    }

    /// Registers an explicit HTML anchor (`id="..."`, or `name="..."` on `<a>`) pointing at
    /// the current/upcoming block index.
    fn registerHtmlTagAnchor(b: *Builder, tag: []const u8) !void {
        if (tag.len < 6 or tag[0] != '<' or tag[1] == '/' or tag[1] == '!' or tag[1] == '?') return;
        const is_a = isTag(tag, "a");
        const val = extractHtmlAttr(tag, "id") orelse (if (is_a) extractHtmlAttr(tag, "name") else null) orelse return;
        if (val.len == 0 or val.len > 512) return;
        const key = try b.gpa.alloc(u8, val.len);
        _ = std.ascii.lowerString(key, val);
        const e = try b.doc.anchors.getOrPut(b.gpa, key);
        if (!e.found_existing) e.value_ptr.* = @intCast(b.doc.blocks.items.len);
    }

    /// Strips tags from raw HTML blocks, keeping visible text and turning
    /// <br> and closing block tags into line breaks.
    fn appendHtmlBlock(b: *Builder, s: []const u8) !void {
        var i: usize = 0;
        while (i < s.len) {
            const c = s[i];
            if (b.in_tag) {
                if (c == '>') b.in_tag = false;
                i += 1;
                continue;
            }
            if (c == '<') {
                const rest = s[i..];
                const tag_end = std.mem.indexOfScalar(u8, rest, '>') orelse rest.len;
                try b.registerHtmlTagAnchor(rest[0..@min(tag_end + 1, rest.len)]);
                if (isTag(rest, "br") or isTag(rest, "/p") or isTag(rest, "/div") or isTag(rest, "/li") or
                    isTag(rest, "/tr") or isTag(rest, "/summary") or (rest.len > 3 and rest[1] == '/' and (rest[2] == 'h' or rest[2] == 'H') and std.ascii.isDigit(rest[3])))
                {
                    try b.lineBreak();
                }
                b.in_tag = true;
                i += 1;
                continue;
            }
            const end = std.mem.indexOfScalarPos(u8, s, i, '<') orelse s.len;
            var j = i;
            while (j < end) : (j += 1) {
                const ch = s[j];
                if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r') {
                    const items = b.doc.text.items;
                    const block_start = b.open.?.text_start;
                    if (items.len > block_start and items[items.len - 1] != ' ' and items[items.len - 1] != 0x2028)
                        try b.appendUnits(&.{' '});
                } else if (ch == '&') {
                    const semi = std.mem.indexOfScalarPos(u8, s[0..end], j, ';') orelse {
                        try b.appendStyled(s[j .. j + 1]);
                        continue;
                    };
                    try b.appendEntity(s[j .. semi + 1]);
                    j = semi;
                } else {
                    var k = j;
                    while (k < end and s[k] != ' ' and s[k] != '\t' and s[k] != '\n' and s[k] != '\r' and s[k] != '&') k += 1;
                    try b.appendStyled(s[j..k]);
                    j = k - 1;
                }
            }
            i = end;
        }
    }

    fn lineBreak(b: *Builder) !void {
        const items = b.doc.text.items;
        const block_start = b.open.?.text_start;
        if (items.len > block_start and items[items.len - 1] != 0x2028) {
            if (items[items.len - 1] == ' ') b.doc.text.items.len -= 1;
            try b.appendUnits(&.{0x2028});
        }
    }
};

fn isTag(s: []const u8, name: []const u8) bool {
    if (s.len < name.len + 2 or s[0] != '<') return false;
    if (!std.ascii.eqlIgnoreCase(s[1 .. 1 + name.len], name)) return false;
    const next = s[1 + name.len];
    return !std.ascii.isAlphanumeric(next);
}

/// Extracts an HTML attribute value (`attr="val"`, `attr='val'`, or `attr=val`) from an opening tag.
fn extractHtmlAttr(tag: []const u8, attr: []const u8) ?[]const u8 {
    if (tag.len < 3 or tag[0] != '<') return null;
    // Skip tag name.
    var i: usize = 1;
    while (i < tag.len and (std.ascii.isAlphanumeric(tag[i]) or tag[i] == '-')) i += 1;
    while (i < tag.len) {
        while (i < tag.len and (tag[i] == ' ' or tag[i] == '\t' or tag[i] == '\n' or tag[i] == '\r')) i += 1;
        if (i >= tag.len or tag[i] == '>' or tag[i] == '/') return null;
        const name_start = i;
        while (i < tag.len and (std.ascii.isAlphanumeric(tag[i]) or tag[i] == '-' or tag[i] == '_' or tag[i] == ':')) i += 1;
        const name = tag[name_start..i];
        while (i < tag.len and (tag[i] == ' ' or tag[i] == '\t')) i += 1;
        if (i < tag.len and tag[i] == '=') {
            i += 1;
            while (i < tag.len and (tag[i] == ' ' or tag[i] == '\t')) i += 1;
            if (i >= tag.len) return null;
            var val: []const u8 = "";
            if (tag[i] == '"' or tag[i] == '\'') {
                const q = tag[i];
                i += 1;
                const vstart = i;
                while (i < tag.len and tag[i] != q) i += 1;
                val = tag[vstart..i];
                if (i < tag.len) i += 1;
            } else {
                const vstart = i;
                while (i < tag.len and tag[i] != ' ' and tag[i] != '\t' and tag[i] != '\n' and tag[i] != '\r' and tag[i] != '>' and tag[i] != '/') i += 1;
                val = tag[vstart..i];
            }
            if (std.ascii.eqlIgnoreCase(name, attr)) return val;
        } else if (i == name_start) {
            i += 1;
        }
    }
    return null;
}

fn encodeUtf16(cp: u21, buf: *[2]u16) []const u16 {
    if (cp < 0x10000) {
        buf[0] = @intCast(cp);
        return buf[0..1];
    }
    const v = cp - 0x10000;
    buf[0] = @intCast(0xD800 + (v >> 10));
    buf[1] = @intCast(0xDC00 + (v & 0x3FF));
    return buf[0..2];
}

/// Lenient UTF-8 -> UTF-16; invalid sequences become U+FFFD. Needs `s.len` spare capacity.
fn appendUtf8AssumeCapacity(out: *std.ArrayList(u16), s: []const u8) void {
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c < 0x80) {
            out.appendAssumeCapacity(c);
            i += 1;
            continue;
        }
        var cp: u21 = 0xFFFD;
        var n: usize = 1;
        const cont = struct {
            fn f(x: u8) bool {
                return x & 0xC0 == 0x80;
            }
        }.f;
        if (c >= 0xC2 and c < 0xE0 and i + 1 < s.len and cont(s[i + 1])) {
            cp = (@as(u21, c & 0x1F) << 6) | (s[i + 1] & 0x3F);
            n = 2;
        } else if (c >= 0xE0 and c < 0xF0 and i + 2 < s.len and cont(s[i + 1]) and cont(s[i + 2])) {
            const v = (@as(u21, c & 0x0F) << 12) | (@as(u21, s[i + 1] & 0x3F) << 6) | (s[i + 2] & 0x3F);
            if (v >= 0x800 and !(v >= 0xD800 and v <= 0xDFFF)) cp = v;
            n = 3;
        } else if (c >= 0xF0 and c < 0xF5 and i + 3 < s.len and cont(s[i + 1]) and cont(s[i + 2]) and cont(s[i + 3])) {
            const v = (@as(u21, c & 0x07) << 18) | (@as(u21, s[i + 1] & 0x3F) << 12) | (@as(u21, s[i + 2] & 0x3F) << 6) | (s[i + 3] & 0x3F);
            if (v >= 0x10000 and v <= 0x10FFFF) cp = v;
            n = 4;
        }
        var buf: [2]u16 = undefined;
        out.appendSliceAssumeCapacity(encodeUtf16(cp, &buf));
        i += n;
    }
}

// ---------------------------------------------------------------- tests

fn expectText(d: *const Doc, i: usize, want: []const u8) !void {
    const got = d.slice(d.blocks.items[i].text);
    var buf: [256]u8 = undefined;
    var n: usize = 0;
    for (got) |u| {
        buf[n] = if (u < 0x80) @intCast(u) else '?';
        n += 1;
    }
    try std.testing.expectEqualStrings(want, buf[0..n]);
}

test "blocks, lists and styles" {
    const src =
        \\---
        \\title: x
        \\---
        \\# Hello *world*
        \\
        \\Some **bold** and `code` &amp; [link](other.md#sec).
        \\
        \\- one
        \\- two
        \\  1. nested
        \\
        \\```zig
        \\const x = 1;
        \\```
        \\
        \\| a | b |
        \\|---|:-:|
        \\| 1 | 2 |
    ;
    const d = try parse(std.testing.allocator, src, .github);
    defer d.deinit();
    const blocks = d.blocks.items;
    try std.testing.expectEqual(@as(usize, 7), blocks.len);
    try std.testing.expectEqual(Kind.heading, blocks[0].kind);
    try expectText(d, 0, "Hello world");
    try expectText(d, 1, "Some bold and code & link.");
    try std.testing.expectEqual(@as(usize, 1), d.links.items.len);
    try std.testing.expectEqualStrings("other.md#sec", d.links.items[0].target);
    try std.testing.expect(blocks[2].marker == .bullet);
    try expectText(d, 2, "one");
    try std.testing.expect(blocks[4].marker == .number);
    try std.testing.expectEqual(@as(u8, 2), blocks[4].depth);
    try std.testing.expectEqual(Kind.code, blocks[5].kind);
    try expectText(d, 5, "const x = 1;");
    try std.testing.expectEqual(Kind.table, blocks[6].kind);
    try std.testing.expectEqual(@as(u32, 4), blocks[6].cells.len);
    try std.testing.expectEqual(Align.center, d.cells.items[1].alignment);
}

test "heading slugs" {
    const d = try parse(std.testing.allocator, "# Getting Started!\n\n## Getting Started\n", .github);
    defer d.deinit();
    try std.testing.expectEqual(@as(?usize, 0), d.findHeading("getting-started"));
    try std.testing.expectEqual(@as(?usize, 1), d.findHeading("getting-started-1"));
}

test "HTML anchors (<a id>, <a name>, and inline in tables)" {
    const src =
        \\<a id="perpendicular"></a>
        \\> **Definition — perpendicular lines.**
        \\
        \\<a id="plane"></a>
        \\We work in a plane.
        \\
        \\<a name="angle-types"></a>
        \\
        \\| Name | Symbol |
        \\| --- | --- |
        \\| <a id="alpha"></a>Alpha | α |
        \\
        \\See [perpendicular](#perpendicular) and [alpha](#alpha).
        \\
    ;
    const d = try parse(std.testing.allocator, src, .github);
    defer d.deinit();
    try std.testing.expectEqual(@as(?usize, 0), d.findHeading("perpendicular"));
    try std.testing.expectEqual(@as(?usize, 1), d.findHeading("plane"));
    try std.testing.expectEqual(@as(?usize, 2), d.findHeading("angle-types"));
    try std.testing.expectEqual(@as(?usize, 2), d.findHeading("alpha"));
    try std.testing.expectEqual(Kind.table, d.blocks.items[2].kind);
}

test "html blocks keep visible text" {
    const d = try parse(std.testing.allocator, "<p align=\"center\">\n  <b>Hi</b> there<br>\n</p>\n\n<!-- hidden -->\n", .github);
    defer d.deinit();
    try std.testing.expectEqual(@as(usize, 1), d.blocks.items.len);
}

// ---------------------------------------------------------------- encoding check

/// Where a file stops being valid UTF-8, for the "not UTF-8" warning.
pub const Utf8Error = struct { offset: usize, line: usize };

/// Returns the first invalid UTF-8 position (with its 1-based line), or null if valid.
pub fn checkUtf8(s: []const u8) ?Utf8Error {
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] < 0x80) {
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch break;
        if (i + n > s.len) break;
        _ = std.unicode.utf8Decode(s[i..][0..n]) catch break;
        i += n;
    } else return null;
    return .{ .offset = i, .line = std.mem.count(u8, s[0..i], "\n") + 1 };
}

test "non-ASCII text survives in list items and paragraphs" {
    const src = "Meanwhile, preheat the oven to 180\u{00B0}C\n\n7. Bake at 180\u{00B0}C for 10-12 minutes\n";
    const d = try parse(std.testing.allocator, src, .github);
    defer d.deinit();
    try std.testing.expectEqual(@as(usize, 2), d.blocks.items.len);
    for (d.blocks.items) |b| {
        try std.testing.expect(std.mem.indexOfScalar(u16, d.slice(b.text), 0xB0) != null);
    }
}

test "utf-8 check finds the first bad byte" {
    try std.testing.expectEqual(@as(?Utf8Error, null), checkUtf8("plain\n180\u{00B0}C \u{1F600}\n"));
    // Windows-1252 degree sign (single byte 0xB0) on line 3.
    const bad = checkUtf8("# Title\n\n7. Bake at 180\xB0C\n").?;
    try std.testing.expectEqual(@as(usize, 3), bad.line);
    try std.testing.expectEqual(@as(usize, 23), bad.offset);
    // Truncated sequence at end of file.
    try std.testing.expectEqual(@as(usize, 1), checkUtf8("ab\xC2").?.line);
}

test "link classification" {
    try std.testing.expectEqual(LinkKind.anchor, classifyLink("#tables", false));
    try std.testing.expectEqual(LinkKind.markdown, classifyLink("other.md#sec", false));
    try std.testing.expectEqual(LinkKind.markdown, classifyLink("../Notes/Plan.MARKDOWN", false));
    try std.testing.expectEqual(LinkKind.markdown, classifyLink("Some Page", true));
    try std.testing.expectEqual(LinkKind.file, classifyLink("photo.jpg", false));
    try std.testing.expectEqual(LinkKind.file, classifyLink("LICENSE", false));
    try std.testing.expectEqual(LinkKind.file, classifyLink("v1.2/readme", false));
    try std.testing.expectEqual(LinkKind.external, classifyLink("https://example.com/a.md", false));
    try std.testing.expectEqual(LinkKind.external, classifyLink("mailto:me@example.com", false));
    try std.testing.expectEqual(LinkKind.file, classifyLink("C:\\docs\\x.pdf", false));
}

test "links that leave mdview get a trailing arrow, bare URLs don't" {
    const d = try parse(std.testing.allocator, "[web](https://x.org) [doc](a.md) [pdf](b.pdf) https://y.org\n", .github);
    defer d.deinit();
    const t = d.slice(d.blocks.items[0].text);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u16, t, &.{0x2197}));
    // The arrow is part of the link and flagged as decoration.
    var icons: usize = 0;
    for (d.runsOf(d.blocks.items[0].runs)) |r| {
        if (r.style.icon) {
            icons += 1;
            try std.testing.expect(r.link != no_link);
            try std.testing.expect(d.links.items[r.link].kind.leaves());
        }
    }
    try std.testing.expectEqual(@as(usize, 2), icons);
}

test "heading slugs ignore the arrow after links that leave mdview" {
    const d = try parse(std.testing.allocator, "## P\u{00E3}o de queijo ([about](https://example.org))\n\n## Method\n\n## Method\n", .github);
    defer d.deinit();
    try std.testing.expectEqual(@as(?usize, 0), d.findHeading("p\u{00E3}o-de-queijo-about"));
    try std.testing.expectEqual(@as(?usize, 0), d.findHeading("p%C3%A3o-de-queijo-about"));
    try std.testing.expectEqual(@as(?usize, 2), d.findHeading("method-1"));
}

test "handbook sample: 140 headings, every anchor resolves except the deliberate one" {
    const d = try parse(std.testing.allocator, @embedFile("handbook.md"), .github);
    defer d.deinit();
    var headings: usize = 0;
    for (d.blocks.items) |b| headings += @intFromBool(b.kind == .heading);
    try std.testing.expectEqual(@as(usize, 140), headings);
    var anchors: usize = 0;
    for (d.links.items) |l| {
        if (l.kind != .anchor) continue;
        anchors += 1;
        const found = d.findHeading(l.target[1..]) != null;
        try std.testing.expectEqual(!std.mem.eql(u8, l.target, "#no-such-recipe"), found);
    }
    try std.testing.expectEqual(@as(usize, 9), anchors);
}

test "image-only paragraphs become image blocks" {
    const src =
        \\![cake](pictures/cake.jpg)
        \\
        \\![one](a.png) ![two](b.png)
        \\
        \\[![thumb](t.png)](https://example.org/full)
        \\
        \\Text with ![inline](i.png) image.
        \\
    ;
    const d = try parse(std.testing.allocator, src, .github);
    defer d.deinit();
    const blocks = d.blocks.items;
    try std.testing.expectEqual(@as(usize, 4), blocks.len);
    try std.testing.expectEqual(Kind.images, blocks[0].kind);
    try std.testing.expectEqual(@as(u32, 1), blocks[0].images.len);
    const cake = d.imagesOf(blocks[0].images)[0];
    try std.testing.expectEqualStrings("pictures/cake.jpg", cake.src);
    try std.testing.expectEqual(no_link, cake.link);
    try std.testing.expectEqual(@as(usize, 4), d.slice(cake.alt).len); // "cake"
    try std.testing.expectEqual(Kind.images, blocks[1].kind);
    try std.testing.expectEqual(@as(u32, 2), blocks[1].images.len);
    // Clickable image: still an image block (the link's arrow doesn't count as text).
    try std.testing.expectEqual(Kind.images, blocks[2].kind);
    const thumb = d.imagesOf(blocks[2].images)[0];
    try std.testing.expectEqualStrings("https://example.org/full", d.links.items[thumb.link].target);
    // Inline image among text stays a paragraph.
    try std.testing.expectEqual(Kind.paragraph, blocks[3].kind);
}

test "math: inline spans stay in the text, display spans and fences become blocks" {
    const src = "Euler: $e^{i\\pi}+1=0$ and $$x^2$$ inline.\n\n$$\\int_0^1 x\\,dx$$\n\n```math\n\\sum_k k\n```\n";
    const d = try parse(std.testing.allocator, src, .github);
    defer d.deinit();
    const blocks = d.blocks.items;
    // "Euler: ... and" / x^2 / "inline." / integral / sum
    try std.testing.expectEqual(@as(usize, 5), blocks.len);
    try std.testing.expectEqual(Kind.paragraph, blocks[0].kind);
    var inline_math: usize = 0;
    for (d.runsOf(blocks[0].runs)) |r| {
        if (r.style.math and !r.style.display) inline_math += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), inline_math);
    try std.testing.expectEqual(Kind.math, blocks[1].kind);
    try expectText(d, 2, "inline.");
    try std.testing.expectEqual(Kind.math, blocks[3].kind);
    try std.testing.expectEqual(Kind.math, blocks[4].kind);
}


test "display math gets its own block, also inside list items" {
    const src =
        \\**Law:**
        \\$$a + b = b + a$$
        \\Example: $5 + 3 = 3 + 5$
        \\
        \\1. First
        \\   $$
        \\   x = 1
        \\   $$
        \\   More text.
        \\
        \\$$\int_0^1 x\,dx$$
        \\
    ;
    const d = try parse(std.testing.allocator, src, .github);
    defer d.deinit();
    const b = d.blocks.items;
    try std.testing.expectEqual(@as(usize, 7), b.len);
    try std.testing.expectEqual(Kind.paragraph, b[0].kind);
    try expectText(d, 0, "Law:");
    try std.testing.expectEqual(Kind.math, b[1].kind);
    try std.testing.expectEqual(Kind.paragraph, b[2].kind);
    try std.testing.expect(std.mem.startsWith(u16, d.slice(b[2].text), &.{ 'E', 'x' }));
    try std.testing.expect(b[3].marker == .number);
    try expectText(d, 3, "First");
    try std.testing.expectEqual(Kind.math, b[4].kind);
    try std.testing.expectEqual(@as(u8, 1), b[4].depth);
    try std.testing.expectEqual(Kind.paragraph, b[5].kind);
    try expectText(d, 5, "More text.");
    try std.testing.expectEqual(Kind.math, b[6].kind);
}

test "raw LaTeX: page commands vanish, environments become raw blocks" {
    const src =
        \\Before
        \\
        \\\newpage
        \\
        \\\begin{tcolorbox}[title=Note, colback=lightgray!25]
        \\Keep decimals.
        \\\begin{tikzpicture}
        \\  \node at (0,0) {$1.20$};
        \\\end{tikzpicture}
        \\\end{tcolorbox}
        \\
        \\\begin{tikzpicture}
        \\  \draw (0,0) -- (1,1);
        \\\end{tikzpicture}
        \\
        \\$$
        \\\begin{array}{r}
        \\1.25 \\
        \\\end{array}
        \\$$
        \\
        \\```
        \\\begin{verbatim}
        \\\end{verbatim}
        \\```
        \\
        \\\begin{align}
        \\a &= b
        \\\end{align}
        \\
    ;
    const d = try parse(std.testing.allocator, src, .github);
    defer d.deinit();
    const b = d.blocks.items;
    try std.testing.expectEqual(@as(usize, 7), b.len);
    try std.testing.expectEqual(Kind.paragraph, b[0].kind); // "Before"; \newpage dropped
    // The tcolorbox is a callout box; its TikZ picture (and the $...$ in it) a placeholder.
    try std.testing.expectEqual(@as(usize, 1), d.callouts.items.len);
    try expectText(d, 1, "Keep decimals.");
    try std.testing.expectEqual(@as(u16, 1), b[1].callout);
    try std.testing.expectEqual(Kind.raw, b[2].kind);
    try std.testing.expectEqual(RawKind.tikz, b[2].raw);
    try std.testing.expectEqual(@as(u16, 1), b[2].callout);
    try std.testing.expectEqual(Kind.raw, b[3].kind); // a top-level TikZ picture
    try std.testing.expectEqual(RawKind.tikz, b[3].raw);
    try std.testing.expectEqual(@as(u16, 0), b[3].callout);
    try std.testing.expectEqual(Kind.math, b[4].kind); // \begin{array} inside $$ untouched
    try std.testing.expectEqual(Kind.code, b[5].kind); // code fences untouched
    try std.testing.expectEqual(Kind.math, b[6].kind); // math environment -> display math
}

test "callouts: GitHub alerts, Obsidian callouts, tcolorbox" {
    const src =
        \\> [!NOTE]
        \\> Useful information.
        \\
        \\> [!tip]- Custom *title*
        \\> Body text.
        \\>
        \\> - a list item
        \\
        \\> Just a quote.
        \\
        \\\begin{tcolorbox}[title=shift decimal to the right,colback=lightgray!25, colframe=darkgray, width=\textwidth]
        \\Upper part.
        \\\tcblower
        \\Lower part.
        \\\end{tcolorbox}
        \\After.
        \\
    ;
    const d = try parse(std.testing.allocator, src, .github);
    defer d.deinit();
    const b = d.blocks.items;
    const c = d.callouts.items;
    try std.testing.expectEqual(@as(usize, 3), c.len);
    try std.testing.expectEqual(CalloutKind.note, c[0].kind);
    try std.testing.expectEqual(@as(u32, 0), c[0].title.len);
    try std.testing.expectEqual(CalloutKind.tip, c[1].kind);
    try std.testing.expectEqual(@as(u32, 12), c[1].title.len); // "Custom title" (emphasis kept as text)
    try std.testing.expectEqual(CalloutKind.box, c[2].kind);
    try std.testing.expectEqualStrings("lightgray!25", c[2].back);
    try std.testing.expectEqualStrings("darkgray", c[2].frame);
    try std.testing.expectEqual(@as(u32, 26), c[2].title.len); // "shift decimal to the right"

    // NOTE body / tip body / list item / plain quote / upper / divider / lower / After
    try std.testing.expectEqual(@as(usize, 8), b.len);
    try expectText(d, 0, "Useful information.");
    try std.testing.expectEqual(@as(u16, 1), b[0].callout);
    try expectText(d, 1, "Body text.");
    try std.testing.expectEqual(@as(u16, 2), b[1].callout);
    try std.testing.expectEqual(@as(u16, 2), b[2].callout); // list inside the callout
    try std.testing.expectEqual(@as(u16, 0), b[3].callout); // an ordinary quote isn't a callout
    try std.testing.expectEqual(@as(u16, 3), b[4].callout);
    try std.testing.expectEqual(Kind.hr, b[5].kind); // \tcblower
    try std.testing.expectEqual(@as(u16, 3), b[6].callout);
    try expectText(d, 7, "After.");
    try std.testing.expectEqual(@as(u16, 0), b[7].callout);
}


test "multi-line $$ blocks are never read as Markdown (array rows starting with + or -)" {
    const src =
        \\**Example:**
        \\$$
        \\\begin{array}{r}
        \\  1.25 \\
        \\+ 2.50 \\
        \\\hline
        \\  3.75 \\
        \\\end{array}
        \\$$
        \\
        \\1. Divide:
        \\   $$
        \\   48 \times 18 = 864
        \\   $$
        \\2. Next
        \\
    ;
    const d = try parse(std.testing.allocator, src, .github);
    defer d.deinit();
    const b = d.blocks.items;
    try std.testing.expectEqual(@as(usize, 5), b.len);
    try expectText(d, 0, "Example:");
    try std.testing.expectEqual(Kind.math, b[1].kind);
    // The whole array is one formula, "+ 2.50" included.
    const f = d.slice(b[1].text);
    try std.testing.expect(std.mem.indexOf(u16, f, &.{ '+', ' ', '2', '.', '5', '0' }) != null);
    try std.testing.expect(std.mem.indexOf(u16, f, &.{ 'e', 'n', 'd', '{', 'a' }) != null);
    try std.testing.expect(b[2].marker == .number);
    try std.testing.expectEqual(Kind.math, b[3].kind);
    try std.testing.expectEqual(@as(u8, 1), b[3].depth); // stays inside the list item
    try std.testing.expect(b[4].marker == .number);
}


test "selection helpers: words, copy text, find" {
    const src =
        \\# Title
        \\
        \\Hello [web](https://x.org) world, and $x^2$ too.
        \\
        \\| a | b |
        \\|---|---|
        \\| 1 | 2 |
        \\
    ;
    const d = try parse(std.testing.allocator, src, .github);
    defer d.deinit();
    const para = d.blocks.items[1].text;

    // Double-click on "world" selects the word.
    const w = d.wordAt(para.start + 13);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("world"), d.text.items[w.start..][0..w.len]);

    // Copy everything: link arrow left out, blocks on separate lines, cells tab-separated.
    var out: std.ArrayList(u16) = .empty;
    defer out.deinit(std.testing.allocator);
    try d.copyText(std.testing.allocator, 0, @intCast(d.text.items.len), &out);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("Title\r\nHello web world, and x^2 too.\r\na\tb\r\n1\t2"), out.items);

    // Find is case-insensitive and stays inside blocks/cells.
    var hits: std.ArrayList(Span) = .empty;
    defer hits.deinit(std.testing.allocator);
    try d.findAll(std.testing.allocator, std.unicode.utf8ToUtf16LeStringLiteral("O"), &hits);
    try std.testing.expectEqual(@as(usize, 4), hits.items.len); // hellO, wOrld, tOO (two)
}


test "inline images: placeholder spans, clickable images use the outer link" {
    const d = try parse(std.testing.allocator, "Build ![ok](ok.svg) and [![badge](b.svg)](https://x.org) done.\n", .github);
    defer d.deinit();
    const imgs = d.images.items;
    try std.testing.expectEqual(@as(usize, 2), imgs.len);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("[ok]"), d.slice(imgs[0].text));
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("[badge]"), d.slice(imgs[1].text));
    // The badge's text links to the page, not to the picture file.
    const para = d.blocks.items[0];
    const link = d.linkAt(para.runs, imgs[1].text.start + 2).?;
    try std.testing.expectEqualStrings("https://x.org", d.links.items[link].target);
    try std.testing.expectEqualStrings("b.svg", d.links.items[imgs[1].src_link].target);
}


test "footnotes: numbered references, notes collected at the end" {
    const src =
        \\Euler[^e] and Gauss[^g], Euler again[^e], an inline note^[Just this.] and an unknown[^x].
        \\
        \\[^g]: Carl Friedrich Gauss.
        \\[^e]: Leonhard Euler,
        \\lazy continuation.
        \\
        \\    A second paragraph.
        \\
        \\After the definitions.
        \\
        \\```
        \\[^e] in code stays
        \\```
        \\
    ;
    const d = try parse(std.testing.allocator, src, .github);
    defer d.deinit();
    const fns = d.footnotes.items;
    try std.testing.expectEqual(@as(usize, 3), fns.len);
    try std.testing.expectEqualStrings("e", fns[0].label); // first used, so number 1
    try std.testing.expectEqualStrings("g", fns[1].label);
    try std.testing.expectEqualStrings("inline-1", fns[2].label);
    for (fns) |f| {
        try std.testing.expect(f.ref_pos != no_link);
        try std.testing.expect(f.block != no_link);
    }
    // Body: "Euler¹ and Gauss², Euler again¹, an inline note³ and an unknown[^x]."
    const body = d.slice(d.blocks.items[0].text);
    try std.testing.expect(std.mem.indexOf(u16, body, std.unicode.utf8ToUtf16LeStringLiteral("Euler\u{00B9} and Gauss\u{00B2}")) != null);
    try std.testing.expect(std.mem.indexOf(u16, body, std.unicode.utf8ToUtf16LeStringLiteral("note\u{00B3}")) != null);
    try std.testing.expect(std.mem.indexOf(u16, body, std.unicode.utf8ToUtf16LeStringLiteral("[^x]")) != null);
    try expectText(d, 1, "After the definitions.");
    try std.testing.expectEqual(Kind.code, d.blocks.items[2].kind);
    // Section: rule, then note 1 (two paragraphs), note 2, note 3; each numbered.
    try std.testing.expectEqual(Kind.hr, d.blocks.items[3].kind);
    const n1 = d.blocks.items[fns[0].block];
    try std.testing.expect(n1.marker == .number and n1.marker.number == 1);
    try std.testing.expect(std.mem.startsWith(u16, d.slice(n1.text), std.unicode.utf8ToUtf16LeStringLiteral("Leonhard Euler, lazy continuation.")));
    const n2 = d.blocks.items[fns[1].block];
    try std.testing.expect(n2.marker == .number and n2.marker.number == 2);
    try std.testing.expectEqual(fns[0].block + 2, fns[1].block); // note 1 has two paragraphs
    try std.testing.expectEqual(@as(usize, 8), d.blocks.items.len); // 3 body + hr + 2 + 1 + 1
    try expectText(d, fns[2].block, "Just this. ?"); // ? stands for the non-ASCII ↩
    const n3 = d.blocks.items[fns[2].block];
    const back = d.linkAt(n3.runs, n3.text.start + 11) orelse return error.TestExpectedLink;
    try std.testing.expectEqualStrings("#fnref-inline-1", d.links.items[back].target);
    try std.testing.expectEqual(LinkKind.footnote, d.links.items[back].kind);
}

test "footnotes: labels outlive the source buffer" {
    const gpa = std.testing.allocator;
    const src = try gpa.dupe(u8, "Text[^label].\n\n[^label]: Note.\n");
    const d = try parse(gpa, src, .github);
    defer d.deinit();
    @memset(src, 'x');
    gpa.free(src);
    try std.testing.expectEqualStrings("label", d.footnotes.items[0].label);
}

test "YAML front matter extracts math-font, css, and header-includes" {
    const src =
        \\---
        \\title: Geometry Notes
        \\math-font: Latin Modern Math
        \\css: [../styles/textbook.css, "extra.css"]
        \\header-includes: |
        \\  \newcommand{\R}{\mathbb{R}}
        \\  \DeclareMathOperator{\Tr}{Tr}
        \\---
        \\# Heading
        \\
        \\Body $\R$.
    ;
    const d = try parse(std.testing.allocator, src, .github);
    defer d.deinit();
    try std.testing.expectEqualStrings("Latin Modern Math", d.meta.math_font.?);
    try std.testing.expectEqual(@as(usize, 2), d.meta.css.len);
    try std.testing.expectEqualStrings("../styles/textbook.css", d.meta.css[0]);
    try std.testing.expectEqualStrings("extra.css", d.meta.css[1]);
    try std.testing.expectEqualStrings("\\newcommand{\\R}{\\mathbb{R}}\n\\DeclareMathOperator{\\Tr}{Tr}", d.meta.header_includes);
    try std.testing.expectEqual(@as(usize, 2), d.blocks.items.len);

    const src2 =
        \\---
        \\css:
        \\  - a.css
        \\  - 'b.css'
        \\header-includes:
        \\  - '\newcommand{\N}{\mathbb{N}}'
        \\  - '\newcommand{\Z}{\mathbb{Z}}'
        \\---
        \\Hello
    ;
    const d2 = try parse(std.testing.allocator, src2, .github);
    defer d2.deinit();
    try std.testing.expectEqual(@as(usize, 2), d2.meta.css.len);
    try std.testing.expectEqualStrings("a.css", d2.meta.css[0]);
    try std.testing.expectEqualStrings("b.css", d2.meta.css[1]);
    try std.testing.expectEqualStrings("\\newcommand{\\N}{\\mathbb{N}}\n\\newcommand{\\Z}{\\mathbb{Z}}", d2.meta.header_includes);
}
