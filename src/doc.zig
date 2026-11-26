//! Document model: md4c events flattened into a list of blocks with styled
//! UTF-16 text runs (ready for DirectWrite). No Windows dependencies.

const std = @import("std");
const md = @import("md4c.zig");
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

    pub fn flags(d: Dialect) c_uint {
        return switch (d) {
            .commonmark => 0,
            .github => md.DIALECT_GITHUB | md.FLAG_LATEXMATHSPANS,
            .obsidian => md.DIALECT_GITHUB | md.FLAG_LATEXMATHSPANS | md.FLAG_WIKILINKS,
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
    fn buildAnchors(self: *Doc) !void {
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

    const fm = try extractFrontMatter(doc.arena.allocator(), source);
    doc.meta = fm.meta;
    const fns = try extractFootnotes(doc.arena.allocator(), fm.body);
    // Labels point into `source`, which the caller may free once parsing is done.
    for (fns.notes) |n| try doc.footnotes.append(doc.arena.allocator(), .{ .label = try doc.arena.allocator().dupe(u8, n.label) });
    const src = try fenceRawLatex(doc.arena.allocator(), fns.body);
    // UTF-16 never needs more code units than UTF-8 has bytes.
    try doc.text.ensureTotalCapacity(doc.arena.allocator(), src.len + 64);

    var b: Builder = .{ .doc = doc, .gpa = doc.arena.allocator() };
    const parser: md.Parser = .{
        .flags = dialect.flags(),
        .enter_block = Builder.enterBlock,
        .leave_block = Builder.leaveBlock,
        .enter_span = Builder.enterSpan,
        .leave_span = Builder.leaveSpan,
        .text = Builder.onText,
    };
    const rc = md.md_parse(src.ptr, @intCast(src.len), &parser, &b);
    if (b.failed) return error.OutOfMemory;
    if (rc != 0) return error.ParseFailed;

    // Footnote section: a rule, then each note as a numbered list item.
    if (fns.notes.len > 0) {
        try b.closeImplicit();
        b.quote = 0;
        b.nlists = 0;
        b.pending = .none;
        b.open = .{ .kind = .hr, .text_start = b.textLen(), .run_start = @intCast(doc.runs.items.len) };
        try b.finish();
        for (fns.notes, 0..) |n, k| {
            doc.footnotes.items[k].block = @intCast(doc.blocks.items.len);
            const tight = std.mem.indexOf(u8, std.mem.trim(u8, n.content, " \t\n"), "\n\n") == null;
            b.lists[0] = .{ .ordered = true, .next = @intCast(k + 2), .tight = tight };
            b.nlists = 1;
            b.pending = .{ .number = @intCast(k + 1) };
            b.item_start = true;
            const note = try fenceRawLatex(doc.arena.allocator(), n.content);
            if (md.md_parse(note.ptr, @intCast(note.len), &parser, &b) != 0 or b.failed) return error.ParseFailed;
            try b.closeImplicit();
        }
        b.nlists = 0;
    }
    try doc.buildAnchors();
    return doc;
}

// ---------------------------------------------------------------- footnotes

const FootnoteSrc = struct { label: []const u8, content: []const u8 };

/// GFM/Pandoc footnotes (md4c has none): `[^label]: text` definitions (with indented or lazy
/// continuation lines) are cut out; `[^label]` references, and Pandoc's inline `^[text]`,
/// become superscript number links (`[²](#fn-label)`), numbered in order of first use. Notes
/// come back in that order, each ending with a link back to its reference.
fn extractFootnotes(a: Allocator, src: []const u8) !struct { body: []const u8, notes: []FootnoteSrc } {
    if (std.mem.indexOf(u8, src, "[^") == null and std.mem.indexOf(u8, src, "^[") == null)
        return .{ .body = src, .notes = &.{} };
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |l| try lines.append(a, std.mem.trimEnd(u8, l, "\r"));

    // Pass 1: definitions (outside code fences).
    var defs: std.ArrayList(FootnoteSrc) = .empty;
    const removed = try a.alloc(bool, lines.items.len);
    @memset(removed, false);
    var fence: ?[]const u8 = null;
    var i: usize = 0;
    while (i < lines.items.len) : (i += 1) {
        const t = lineContent(lines.items[i]);
        if (fence) |f| {
            if (std.mem.startsWith(u8, t, f) and std.mem.trim(u8, t[f.len..], " \t").len == 0) fence = null;
            continue;
        }
        if (fenceOpen(t)) |f| {
            fence = f;
            continue;
        }
        const def = footnoteDef(t) orelse continue;
        var content: std.ArrayList(u8) = .empty;
        try content.appendSlice(a, def.rest);
        removed[i] = true;
        var j = i + 1;
        var prev_blank = false;
        while (j < lines.items.len) : (j += 1) {
            const l = lines.items[j];
            const blank = std.mem.trim(u8, l, " \t").len == 0;
            if (blank) {
                // A blank line belongs to the note only if an indented line follows.
                var k = j + 1;
                while (k < lines.items.len and std.mem.trim(u8, lines.items[k], " \t").len == 0) k += 1;
                if (k >= lines.items.len or indentOf(lines.items[k]) < 4) break;
                try content.append(a, '\n');
                removed[j] = true;
                prev_blank = true;
                continue;
            }
            if (footnoteDef(lineContent(l)) != null) break;
            if (indentOf(l) >= 4) {
                try content.append(a, '\n');
                try content.appendSlice(a, l[4..]);
            } else if (!prev_blank) {
                try content.append(a, '\n'); // lazy continuation of the note's paragraph
                try content.appendSlice(a, l);
            } else break;
            removed[j] = true;
            prev_blank = false;
        }
        var dup = false;
        for (defs.items) |d| dup = dup or std.mem.eql(u8, d.label, def.label);
        if (!dup) try defs.append(a, .{ .label = def.label, .content = content.items });
        i = j - 1;
    }

    // Pass 2: references, numbered in order of first use.
    var notes: std.ArrayList(FootnoteSrc) = .empty;
    var body: std.ArrayList(u8) = .empty;
    try body.ensureTotalCapacity(a, src.len + 64);
    fence = null;
    var inline_count: usize = 0;
    for (lines.items, 0..) |line, li| {
        if (removed[li]) continue;
        const t = lineContent(line);
        if (fence) |f| {
            if (std.mem.startsWith(u8, t, f) and std.mem.trim(u8, t[f.len..], " \t").len == 0) fence = null;
            try body.appendSlice(a, line);
            try body.append(a, '\n');
            continue;
        }
        if (fenceOpen(t)) |f| {
            fence = f;
            try body.appendSlice(a, line);
            try body.append(a, '\n');
            continue;
        }
        var p: usize = 0;
        var ticks: usize = 0; // inside an inline code span when odd
        while (p < line.len) {
            const c = line[p];
            if (c == '`') ticks += 1;
            if (ticks % 2 == 0 and c == '[' and p + 1 < line.len and line[p + 1] == '^') {
                if (std.mem.indexOfScalarPos(u8, line, p + 2, ']')) |close| {
                    const label = line[p + 2 .. close];
                    const d = for (defs.items) |d| {
                        if (std.mem.eql(u8, d.label, label)) break d;
                    } else null;
                    if (d != null and label.len > 0) {
                        try appendRef(a, &body, &notes, d.?, label);
                        p = close + 1;
                        continue;
                    }
                }
            }
            if (ticks % 2 == 0 and c == '^' and p + 1 < line.len and line[p + 1] == '[') {
                if (matchBracket(line, p + 1)) |close| {
                    inline_count += 1;
                    const label = try std.fmt.allocPrint(a, "inline-{d}", .{inline_count});
                    try appendRef(a, &body, &notes, .{ .label = label, .content = line[p + 2 .. close] }, label);
                    p = close + 1;
                    continue;
                }
            }
            try body.append(a, c);
            p += 1;
        }
        try body.append(a, '\n');
    }

    // Each note ends with a link back to its reference.
    for (notes.items) |*n| {
        const trimmed = std.mem.trimEnd(u8, n.content, " \t\n");
        const nl = std.mem.lastIndexOfScalar(u8, trimmed, '\n');
        const last = trimmed[if (nl) |k| k + 1 else 0..];
        // After a code fence or indented code the link needs its own paragraph.
        const own = nl != null and (indentOf(last) >= 4 or fenceOpen(lineContent(last)) != null);
        n.content = try std.fmt.allocPrint(a, "{s}{s}[\u{21A9}](#fnref-{s})\n", .{ trimmed, if (own) "\n\n" else " ", n.label });
    }
    return .{ .body = body.items, .notes = notes.items };
}

fn appendRef(a: Allocator, body: *std.ArrayList(u8), notes: *std.ArrayList(FootnoteSrc), d: FootnoteSrc, label: []const u8) !void {
    var num: usize = 0;
    for (notes.items, 1..) |n, k| if (std.mem.eql(u8, n.label, label)) {
        num = k;
    };
    if (num == 0) {
        try notes.append(a, d);
        num = notes.items.len;
    }
    try body.append(a, '[');
    try appendSuperscript(a, body, num);
    try body.print(a, "](#fn-{s})", .{label});
}

fn appendSuperscript(a: Allocator, out: *std.ArrayList(u8), n: usize) !void {
    const sup = [_][]const u8{ "\u{2070}", "\u{00B9}", "\u{00B2}", "\u{00B3}", "\u{2074}", "\u{2075}", "\u{2076}", "\u{2077}", "\u{2078}", "\u{2079}" };
    var buf: [20]u8 = undefined;
    const digits = std.fmt.bufPrint(&buf, "{d}", .{n}) catch return;
    for (digits) |c| try out.appendSlice(a, sup[c - '0']);
}

/// `[^label]: rest` at the start of a line.
fn footnoteDef(t: []const u8) ?struct { label: []const u8, rest: []const u8 } {
    if (!std.mem.startsWith(u8, t, "[^")) return null;
    const close = std.mem.indexOfScalar(u8, t, ']') orelse return null;
    if (close + 1 >= t.len or t[close + 1] != ':' or close == 2) return null;
    const label = t[2..close];
    for (label) |c| if (c == ' ' or c == '\t') return null;
    return .{ .label = label, .rest = std.mem.trim(u8, t[close + 2 ..], " \t") };
}

fn indentOf(line: []const u8) usize {
    var n: usize = 0;
    for (line) |c| {
        if (c == ' ') n += 1 else if (c == '\t') n += 4 else break;
    }
    return n;
}

/// Index of the ']' matching the '[' at `open`.
fn matchBracket(line: []const u8, open: usize) ?usize {
    var depth: usize = 0;
    var k = open;
    while (k < line.len) : (k += 1) {
        switch (line[k]) {
            '[' => depth += 1,
            ']' => {
                depth -= 1;
                if (depth == 0) return k;
            },
            '\\' => k += 1,
            else => {},
        }
    }
    return null;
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

// ---------------------------------------------------------------- raw LaTeX (Pandoc's raw_tex)

const raw_fence = "~~~~~~";

/// Pandoc treats `\begin{env}...\end{env}` and lone commands like `\newpage` at the start of
/// a line (outside math) as raw LaTeX. md4c would make them paragraph text, with any `$...$`
/// inside them typeset as math. This pass wraps them in ```{=latex} fences (Pandoc's raw
/// attribute syntax), which the builder turns into .raw blocks. Nested TikZ pictures, which
/// can't be shown, collapse to a one-line note.
fn fenceRawLatex(a: Allocator, src: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, src, "\\") == null and std.mem.indexOf(u8, src, "$$") == null) return src;
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |l| try lines.append(a, l);

    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, src.len + 64);
    var fence: ?[]const u8 = null; // open code fence (``` or ~~~ run)
    var in_math = false; // inside a $$ ... $$ display spanning lines
    var changed = false;
    var i: usize = 0;
    while (i < lines.items.len) : (i += 1) {
        const line = lines.items[i];
        const t = lineContent(line);
        if (fence) |f| {
            if (std.mem.startsWith(u8, t, f) and std.mem.trim(u8, t[f.len..], " \t\r").len == 0) fence = null;
        } else if (fenceOpen(t)) |f| {
            fence = f;
        } else if (!in_math) {
            // A $$ that opens a line and closes on a later one: make it a math fence, so its
            // lines aren't read as Markdown (e.g. "+ 2.50 \\" in an array is not a list item).
            if (displayEnd(lines.items, i)) |j| {
                const indent = line[0 .. line.len - std.mem.trimStart(u8, line, " ").len];
                try out.appendSlice(a, indent);
                try out.appendSlice(a, raw_fence ++ "math\n");
                for (lines.items[i .. j + 1], i..) |l, k| {
                    var body = std.mem.trimEnd(u8, l, " \t\r");
                    if (k == i) body = std.mem.trimStart(u8, body, " ")[2..];
                    if (k == j) body = body[0 .. body.len - 2];
                    if (std.mem.trim(u8, body, " \t").len == 0) continue;
                    try out.appendSlice(a, body);
                    try out.append(a, '\n');
                }
                try out.appendSlice(a, indent);
                try out.appendSlice(a, raw_fence ++ "\n");
                i = j;
                changed = true;
                continue;
            }
            if (envName(t)) |name| if (findEnd(lines.items, i, name)) |j| {
                if (std.mem.eql(u8, name, "tcolorbox")) {
                    try appendTcolorbox(a, &out, lines.items[i .. j + 1]);
                } else {
                    try out.appendSlice(a, raw_fence ++ "{=latex}\n");
                    try appendCollapsingTikz(a, &out, lines.items[i .. j + 1]);
                    try out.appendSlice(a, raw_fence ++ "\n");
                }
                i = j;
                changed = true;
                continue;
            };
            if (isPageCommandLine(t)) {
                try out.appendSlice(a, raw_fence ++ "{=latex}\n");
                try out.appendSlice(a, t);
                try out.appendSlice(a, "\n" ++ raw_fence ++ "\n");
                changed = true;
                continue;
            }
        }
        if (fence == null and std.mem.count(u8, line, "$$") % 2 == 1) in_math = !in_math;
        try out.appendSlice(a, line);
        if (i + 1 < lines.items.len) try out.append(a, '\n');
    }
    return if (changed) out.items else src;
}

/// If line `i` opens a display formula with `$$` (and nothing closes it on the same line),
/// the index of the line whose end closes it.
fn displayEnd(lines: []const []const u8, i: usize) ?usize {
    const first = std.mem.trim(u8, lines[i], " \t\r");
    if (!std.mem.startsWith(u8, first, "$$") or std.mem.count(u8, first, "$$") != 1) return null;
    var k = i + 1;
    while (k < lines.len) : (k += 1) {
        const l = std.mem.trim(u8, lines[k], " \t\r");
        if (l.len == 0) return null; // a blank line ends the paragraph: not a formula
        const n = std.mem.count(u8, l, "$$");
        if (n == 0) continue;
        return if (n == 1 and std.mem.endsWith(u8, l, "$$")) k else null;
    }
    return null;
}

/// Line without up to 3 leading spaces and a trailing CR.
fn lineContent(line: []const u8) []const u8 {
    var s = line;
    var n: usize = 0;
    while (n < 3 and s.len > 0 and s[0] == ' ') : (n += 1) s = s[1..];
    return std.mem.trimEnd(u8, s, "\r");
}

fn fenceOpen(t: []const u8) ?[]const u8 {
    for ([_]u8{ '`', '~' }) |ch| {
        var n: usize = 0;
        while (n < t.len and t[n] == ch) n += 1;
        if (n >= 3) return t[0..n];
    }
    return null;
}

/// "tcolorbox" from a line starting with "\begin{tcolorbox}...".
fn envName(t: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, t, "\\begin{")) return null;
    const close = std.mem.indexOfScalarPos(u8, t, 7, '}') orelse return null;
    const name = t[7..close];
    if (name.len == 0) return null;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '*') return null;
    return name;
}

/// Index of the line holding the matching \end{name} (nesting of the same name counted).
fn findEnd(lines: []const []const u8, start: usize, name: []const u8) ?usize {
    var depth: usize = 0;
    var begin_buf: [80]u8 = undefined;
    var end_buf: [80]u8 = undefined;
    const begin_tag = std.fmt.bufPrint(&begin_buf, "\\begin{{{s}}}", .{name}) catch return null;
    const end_tag = std.fmt.bufPrint(&end_buf, "\\end{{{s}}}", .{name}) catch return null;
    for (lines[start..], start..) |l, k| {
        depth += std.mem.count(u8, l, begin_tag);
        const ends = std.mem.count(u8, l, end_tag);
        if (ends >= depth) return k;
        depth -= ends;
    }
    return null;
}

fn appendCollapsingTikz(a: Allocator, out: *std.ArrayList(u8), lines: []const []const u8) !void {
    var in_tikz: usize = 0;
    for (lines, 0..) |l, k| {
        const inner = k > 0 and k + 1 < lines.len; // the outer \begin/\end lines stay
        if (inner and in_tikz == 0 and std.mem.indexOf(u8, l, "\\begin{tikzpicture}") != null) {
            try out.appendSlice(a, "[TikZ drawing not shown]\n");
            in_tikz = 1;
            if (std.mem.indexOf(u8, l, "\\end{tikzpicture}") != null) in_tikz = 0;
            continue;
        }
        if (in_tikz > 0) {
            if (std.mem.indexOf(u8, l, "\\end{tikzpicture}") != null) in_tikz = 0;
            continue;
        }
        try out.appendSlice(a, std.mem.trimEnd(u8, l, "\r"));
        try out.append(a, '\n');
    }
}

/// `\begin{tcolorbox}[title=T, colback=C, colframe=F] ... \tcblower ... \end{tcolorbox}`
/// becomes a callout blockquote: `> [!tcolorbox|colback=C|colframe=F] T`, the body as
/// Markdown, `\tcblower` as a divider, and nested TikZ as a raw (placeholder) block.
fn appendTcolorbox(a: Allocator, out: *std.ArrayList(u8), lines: []const []const u8) !void {
    const first = lineContent(lines[0]);
    var rest = first["\\begin{tcolorbox}".len..];
    var title: []const u8 = "";
    var back: []const u8 = "";
    var frame: []const u8 = "";
    if (rest.len > 0 and rest[0] == '[') {
        const close = std.mem.indexOfScalar(u8, rest, ']') orelse rest.len - 1;
        var opts = OptionIterator{ .s = rest[1..close] };
        while (opts.next()) |kv| {
            if (std.mem.eql(u8, kv.key, "title")) title = kv.value;
            if (std.mem.eql(u8, kv.key, "colback")) back = kv.value;
            if (std.mem.eql(u8, kv.key, "colframe")) frame = kv.value;
        }
        rest = rest[@min(close + 1, rest.len)..];
    }
    try out.appendSlice(a, "\n> [!tcolorbox");
    if (back.len > 0) try out.print(a, "|colback={s}", .{back});
    if (frame.len > 0) try out.print(a, "|colframe={s}", .{frame});
    try out.print(a, "] {s}\n>\n", .{title});

    var body: std.ArrayList([]const u8) = .empty;
    if (std.mem.trim(u8, rest, " \t\r").len > 0) try body.append(a, rest);
    for (lines[1 .. lines.len - 1]) |l| try body.append(a, l);
    const last = lineContent(lines[lines.len - 1]);
    const before_end = last[0 .. std.mem.indexOf(u8, last, "\\end{tcolorbox}") orelse 0];
    if (std.mem.trim(u8, before_end, " \t\r").len > 0) try body.append(a, before_end);

    var k: usize = 0;
    while (k < body.items.len) : (k += 1) {
        const l = std.mem.trim(u8, body.items[k], " \t\r");
        if (std.mem.startsWith(u8, l, "\\tcblower")) {
            try out.appendSlice(a, ">\n> ---\n>\n");
        } else if (std.mem.indexOf(u8, l, "\\begin{tikzpicture}") != null) {
            while (k < body.items.len and std.mem.indexOf(u8, body.items[k], "\\end{tikzpicture}") == null) k += 1;
            try out.appendSlice(a, ">\n> " ++ raw_fence ++ "{=latex}\n> \\begin{tikzpicture}\n> \\end{tikzpicture}\n> " ++ raw_fence ++ "\n>\n");
        } else {
            try out.print(a, "> {s}\n", .{l});
        }
    }
    try out.appendSlice(a, "\n");
}

/// key=value pairs of a LaTeX option list, split at top-level commas; braces around a
/// value are removed.
const OptionIterator = struct {
    s: []const u8,
    pos: usize = 0,

    fn next(it: *OptionIterator) ?struct { key: []const u8, value: []const u8 } {
        while (it.pos < it.s.len) {
            var depth: usize = 0;
            const start = it.pos;
            while (it.pos < it.s.len) : (it.pos += 1) {
                switch (it.s[it.pos]) {
                    '{' => depth += 1,
                    '}' => depth -|= 1,
                    ',' => if (depth == 0) break,
                    else => {},
                }
            }
            const item = std.mem.trim(u8, it.s[start..it.pos], " \t");
            it.pos += 1;
            const eq = std.mem.indexOfScalar(u8, item, '=') orelse continue;
            var v = std.mem.trim(u8, item[eq + 1 ..], " \t");
            if (v.len >= 2 and v[0] == '{' and v[v.len - 1] == '}') v = v[1 .. v.len - 1];
            return .{ .key = std.mem.trim(u8, item[0..eq], " \t"), .value = v };
        }
        return null;
    }
};

const page_commands = [_][]const u8{ "newpage", "clearpage", "cleardoublepage", "pagebreak" };

fn isPageCommandLine(t: []const u8) bool {
    const s = std.mem.trimEnd(u8, t, " \t");
    if (s.len < 2 or s[0] != '\\') return false;
    for (page_commands) |c| {
        if (std.mem.startsWith(u8, s[1..], c)) {
            const rest = s[1 + c.len ..];
            if (rest.len == 0 or rest[0] == '[') return true;
        }
    }
    return false;
}

/// Name of the environment a raw block starts with (UTF-16 text), if any.
fn rawEnvName(t: []const u16) ?[]const u8 {
    const S = struct {
        var buf: [64]u8 = undefined;
    };
    const prefix = "\\begin{";
    if (t.len < prefix.len) return null;
    for (prefix, 0..) |c, k| if (t[k] != c) return null;
    var n: usize = 0;
    var k: usize = prefix.len;
    while (k < t.len and t[k] != '}' and n < S.buf.len) : (k += 1) {
        if (t[k] > 0x7f) return null;
        S.buf[n] = @intCast(t[k]);
        n += 1;
    }
    return S.buf[0..n];
}

fn isMathEnv(name: []const u8) bool {
    const envs = [_][]const u8{ "equation", "align", "gather", "multline", "eqnarray", "displaymath", "math", "flalign", "alignat" };
    const base = std.mem.trimEnd(u8, name, "*");
    for (envs) |e| if (std.mem.eql(u8, base, e)) return true;
    return false;
}

fn isPageCommand(t: []const u16) bool {
    var buf: [32]u8 = undefined;
    var n: usize = 0;
    for (t) |c| {
        if (n == buf.len or c > 0x7f) return false;
        buf[n] = @intCast(c);
        n += 1;
    }
    return isPageCommandLine(buf[0..n]);
}

fn extractFrontMatter(a: Allocator, src: []const u8) !struct { body: []const u8, meta: FrontMatter } {
    var s = src;
    if (std.mem.startsWith(u8, s, "\xEF\xBB\xBF")) s = s[3..];
    for ([_][]const u8{ "---", "+++" }) |fence| {
        if (!std.mem.startsWith(u8, s, fence)) continue;
        const first_nl = std.mem.indexOfScalar(u8, s, '\n') orelse return .{ .body = s, .meta = .{} };
        if (std.mem.trimEnd(u8, s[0..first_nl], " \t\r").len != 3) return .{ .body = s, .meta = .{} };
        const fm_start = first_nl + 1;
        var pos = fm_start;
        while (pos < s.len) {
            const nl = std.mem.indexOfScalarPos(u8, s, pos, '\n') orelse s.len;
            const line = std.mem.trimEnd(u8, s[pos..nl], " \t\r");
            if (std.mem.eql(u8, line, fence) or (fence[0] == '-' and std.mem.eql(u8, line, "..."))) {
                const body = s[@min(nl + 1, s.len)..];
                const meta = if (fence[0] == '-') try parseYamlFrontMatter(a, s[fm_start..pos]) else FrontMatter{};
                return .{ .body = body, .meta = meta };
            }
            pos = nl + 1;
        }
    }
    return .{ .body = s, .meta = .{} };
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
    text_start: u32,
    run_start: u32,
    implicit: bool = false, // paragraph opened for bare text in a tight list item
    html: bool = false,
    img_start: u32 = 0,
    img_only: bool = true, // nothing but images (and whitespace) so far
    first_break: u32 = std.math.maxInt(u32), // text position of the first line break
};

const Builder = struct {
    doc: *Doc,
    gpa: Allocator,
    failed: bool = false,

    quote: u8 = 0,
    lists: [32]List = undefined,
    nlists: u8 = 0,
    pending: Marker = .none,
    item_start: bool = false,

    open: ?Open = null,
    run_floor: u32 = 0,

    // tables
    in_cell: bool = false,
    cell_text: u32 = 0,
    cell_align: Align = .default,
    table_cells: u32 = 0,
    table_cols: u16 = 0,
    row: u32 = 0,
    col: u32 = 0,
    in_head: bool = false,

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
    split_display: bool = false, // a $$...$$ span was split out of its paragraph
    quote_callout: [32]u16 = @splat(0), // callout (index + 1) formed by each quote level
    check_callout: u8 = 0, // quote level whose first paragraph may be a "[!type]" header

    // HTML tag stripping state
    in_tag: bool = false,

    fn self(ud: ?*anyopaque) *Builder {
        return @ptrCast(@alignCast(ud.?));
    }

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

    // --- block events

    fn enterBlock(t: md.BLOCK, detail: ?*anyopaque, ud: ?*anyopaque) callconv(.c) c_int {
        const b = self(ud);
        b.enterBlockImpl(t, detail) catch {
            b.failed = true;
            return 1;
        };
        return 0;
    }
    fn leaveBlock(t: md.BLOCK, detail: ?*anyopaque, ud: ?*anyopaque) callconv(.c) c_int {
        _ = detail;
        const b = self(ud);
        b.leaveBlockImpl(t) catch {
            b.failed = true;
            return 1;
        };
        return 0;
    }

    fn enterBlockImpl(b: *Builder, t: md.BLOCK, detail: ?*anyopaque) !void {
        switch (t) {
            .doc, .thead, .tbody => {},
            else => try b.closeImplicit(),
        }
        switch (t) {
            .quote => {
                b.quote +|= 1;
                if (b.quote < b.quote_callout.len) b.quote_callout[b.quote] = 0;
                b.check_callout = b.quote;
            },
            .ul, .ol => {
                if (b.nlists < b.lists.len) {
                    b.lists[b.nlists] = if (t == .ul) blk: {
                        const d: *const md.UlDetail = @ptrCast(@alignCast(detail.?));
                        break :blk .{ .ordered = false, .next = 0, .tight = d.is_tight != 0 };
                    } else blk: {
                        const d: *const md.OlDetail = @ptrCast(@alignCast(detail.?));
                        break :blk .{ .ordered = true, .next = d.start, .tight = d.is_tight != 0 };
                    };
                }
                b.nlists +|= 1;
            },
            .li => {
                const d: *const md.LiDetail = @ptrCast(@alignCast(detail.?));
                b.item_start = true;
                if (d.is_task != 0) {
                    b.pending = .{ .task = d.task_mark != ' ' };
                } else if (b.nlists > 0 and b.nlists <= b.lists.len) {
                    const l = &b.lists[b.nlists - 1];
                    if (l.ordered) {
                        b.pending = .{ .number = l.next };
                        l.next += 1;
                    } else b.pending = .{ .bullet = b.nlists - 1 };
                }
            },
            .hr => {
                const start = b.textLen();
                b.open = .{ .kind = .hr, .text_start = start, .run_start = @intCast(b.doc.runs.items.len) };
                try b.finish();
            },
            .h => {
                const d: *const md.HDetail = @ptrCast(@alignCast(detail.?));
                b.begin(.heading, @intCast(@min(d.level, 6)));
            },
            .code => {
                const d: *const md.CodeDetail = @ptrCast(@alignCast(detail.?));
                const lang = d.lang.slice();
                const kind: Kind = if (std.ascii.eqlIgnoreCase(lang, "math")) .math else if (std.mem.eql(u8, lang, "{=latex}")) .raw else .code;
                b.begin(kind, 0);
            },
            .html => {
                b.begin(.paragraph, 0);
                b.open.?.html = true;
                b.in_tag = false;
            },
            .p => b.begin(.paragraph, 0),
            .table => {
                const d: *const md.TableDetail = @ptrCast(@alignCast(detail.?));
                b.table_cells = @intCast(b.doc.cells.items.len);
                b.table_cols = @intCast(@min(d.col_count, 1024));
                b.row = 0;
            },
            .thead => b.in_head = true,
            .tbody => b.in_head = false,
            .tr => b.col = 0,
            .th, .td => {
                const d: *const md.TdDetail = @ptrCast(@alignCast(detail.?));
                b.in_cell = true;
                b.cell_text = b.textLen();
                b.run_floor = @intCast(b.doc.runs.items.len);
                b.cell_align = switch (d.alignment) {
                    .left => .left,
                    .center => .center,
                    .right => .right,
                    else => .default,
                };
            },
            else => {},
        }
    }

    fn leaveBlockImpl(b: *Builder, t: md.BLOCK) !void {
        switch (t) {
            .quote => {
                try b.closeImplicit();
                if (b.quote < b.quote_callout.len) b.quote_callout[b.quote] = 0;
                b.quote -|= 1;
            },
            .ul, .ol => {
                try b.closeImplicit();
                b.nlists -|= 1;
            },
            .li => {
                try b.closeImplicit();
                if (b.pending != .none) { // empty item: still show its marker
                    b.begin(.paragraph, 0);
                    try b.finish();
                }
            },
            .h, .code, .html, .p => try b.finish(),
            .th, .td => {
                const runs_start = b.run_floor;
                try b.doc.cells.append(b.gpa, .{
                    .text = .{ .start = b.cell_text, .len = b.textLen() - b.cell_text },
                    .runs = .{ .start = runs_start, .len = @as(u32, @intCast(b.doc.runs.items.len)) - runs_start },
                    .row = b.row,
                    .col = b.col,
                    .header = t == .th,
                    .alignment = b.cell_align,
                });
                b.in_cell = false;
                b.col += 1;
            },
            .tr => b.row += 1,
            .thead => b.in_head = false,
            .table => {
                const n: u32 = @as(u32, @intCast(b.doc.cells.items.len)) - b.table_cells;
                var blk = b.newBlock(.table);
                blk.cells = .{ .start = b.table_cells, .len = n };
                blk.cols = b.table_cols;
                try b.doc.blocks.append(b.gpa, blk);
            },
            else => {},
        }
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

    fn innermostCallout(b: *const Builder) u16 {
        var q: usize = @min(b.quote, b.quote_callout.len - 1);
        while (q > 0) : (q -= 1) if (b.quote_callout[q] != 0) return b.quote_callout[q];
        return 0;
    }

    /// If `t` (a paragraph's text) starts with "[!type|opts] title", registers a callout for
    /// the current quote level and returns where the paragraph's own text starts after the
    /// header line.
    fn calloutHeader(b: *Builder, t: []const u16, abs_start: u32, first_break: u32) !?u32 {
        if (t.len < 4 or t[0] != '[' or t[1] != '!') return null;
        const close = std.mem.indexOfScalar(u16, t, ']') orelse return null;
        const line_end: usize = if (first_break >= abs_start and first_break - abs_start < t.len) first_break - abs_start else t.len;
        if (close > line_end or close < 3) return null;
        var head: [256]u8 = undefined;
        if (close - 2 > head.len) return null;
        for (t[2..close], 0..) |c, k| {
            if (c > 0x7f) return null;
            head[k] = @intCast(c);
        }
        var parts = std.mem.splitScalar(u8, head[0 .. close - 2], '|');
        const name = parts.first();
        if (name.len == 0) return null;
        for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return null;
        var co: Callout = .{
            .kind = CalloutKind.parse(name),
            .quote = b.quote,
            .depth = @intCast(@min(b.nlists, 255)),
        };
        while (parts.next()) |opt| {
            const eq = std.mem.indexOfScalar(u8, opt, '=') orelse continue;
            const v = try b.gpa.dupe(u8, opt[eq + 1 ..]);
            if (std.mem.eql(u8, opt[0..eq], "colback")) co.back = v;
            if (std.mem.eql(u8, opt[0..eq], "colframe")) co.frame = v;
        }
        // Title: rest of the header line (Obsidian's +/- fold marker dropped).
        var ts = close + 1;
        if (ts < line_end and (t[ts] == '+' or t[ts] == '-')) ts += 1;
        while (ts < line_end and isBlank(t[ts])) ts += 1;
        var te = line_end;
        while (te > ts and isBlank(t[te - 1])) te -= 1;
        co.title = .{ .start = abs_start + @as(u32, @intCast(ts)), .len = @intCast(te - ts) };
        try b.doc.callouts.append(b.gpa, co);
        if (b.quote < b.quote_callout.len) b.quote_callout[b.quote] = @intCast(b.doc.callouts.items.len);
        return abs_start + @as(u32, @intCast(@min(line_end + 1, t.len)));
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
        if (b.check_callout == b.quote) b.check_callout = 0;
        b.pending = .none;
        b.item_start = false;
        return blk;
    }

    fn finish(b: *Builder) !void {
        const o = b.open orelse return;
        b.open = null;
        const text = &b.doc.text;
        if (o.kind == .code or o.kind == .math or o.kind == .raw) {
            while (text.items.len > o.text_start and text.items[text.items.len - 1] == '\n') text.items.len -= 1;
        }
        var text_start = o.text_start;
        var kind = o.kind;
        var raw: RawKind = .none;
        if (o.kind == .paragraph and !o.html) {
            // Trim surrounding whitespace (left over when display math was split out).
            while (text.items.len > text_start and isBlank(text.items[text.items.len - 1])) text.items.len -= 1;
            if (text.items.len == text_start and b.pending == .none) {
                b.doc.runs.items.len = o.run_start; // nothing left: no block
                return;
            }
            while (text_start < text.items.len and isBlank(text.items[text_start])) text_start += 1;
            for (b.doc.runs.items[o.run_start..]) |*r| {
                if (r.start + r.len <= text_start) {
                    r.len = 0;
                } else if (r.start < text_start) {
                    r.len -= text_start - r.start;
                    r.start = text_start;
                }
            }
        }
        var title_runs: [32]Run = undefined;
        var title_n: usize = 0;
        var title_of: u16 = 0; // callout whose title runs are copied after this block's runs
        if (o.kind == .paragraph and !o.html and b.check_callout != 0 and b.check_callout == b.quote) {
            b.check_callout = 0;
            if (try b.calloutHeader(text.items[text_start..], text_start, o.first_break)) |body| {
                // Keep the title's styling (it may hold emphasis or inline math).
                title_of = @intCast(b.doc.callouts.items.len);
                const ts = b.doc.callouts.items[title_of - 1].title;
                for (b.doc.runs.items[o.run_start..]) |r| {
                    const a0 = @max(r.start, ts.start);
                    const a1 = @min(r.start + r.len, ts.start + ts.len);
                    if (a1 > a0 and title_n < title_runs.len) {
                        title_runs[title_n] = r;
                        title_runs[title_n].start = a0;
                        title_runs[title_n].len = a1 - a0;
                        title_n += 1;
                    }
                }
                // The header line is the box's title, not text: keep only what follows it.
                var s2 = body;
                while (s2 < text.items.len and isBlank(text.items[s2])) s2 += 1;
                if (s2 >= text.items.len) {
                    b.doc.runs.items.len = o.run_start;
                    try b.addTitleRuns(title_of, title_runs[0..title_n]);
                    return;
                }
                text_start = s2;
                for (b.doc.runs.items[o.run_start..]) |*r| {
                    if (r.start + r.len <= text_start) {
                        r.len = 0;
                    } else if (r.start < text_start) {
                        r.len -= text_start - r.start;
                        r.start = text_start;
                    }
                }
            }
        }
        if (o.kind == .raw) {
            const t = text.items[text_start..];
            if (rawEnvName(t)) |name| {
                if (isMathEnv(name)) kind = .math else raw = if (std.mem.eql(u8, name, "tikzpicture")) .tikz else .other;
            } else if (isPageCommand(t)) {
                text.items.len = o.text_start; // \newpage and friends mean nothing on screen
                b.doc.runs.items.len = o.run_start;
                return;
            } else raw = .other;
        }
        if (o.html) {
            // Drop HTML blocks that had no visible text (comments, lone tags).
            var visible = false;
            for (text.items[o.text_start..]) |c| {
                if (c != ' ' and c != 0x2028 and c != '\n') visible = true;
            }
            if (!visible) {
                text.items.len = o.text_start;
                b.doc.runs.items.len = o.run_start;
                return;
            }
        }
        // Runs may extend past trimmed text; clamp them.
        const end: u32 = @intCast(text.items.len);
        for (b.doc.runs.items[o.run_start..]) |*r| {
            if (r.start >= end) r.len = 0 else if (r.start + r.len > end) r.len = end - r.start;
        }
        const nimg: u32 = @as(u32, @intCast(b.doc.images.items.len)) - o.img_start;
        const images_only = o.kind == .paragraph and !o.html and nimg > 0 and o.img_only;
        var blk = b.newBlock(if (images_only) .images else kind);
        if (images_only) blk.images = .{ .start = o.img_start, .len = nimg };
        blk.raw = raw;
        blk.level = o.level;
        blk.text = .{ .start = text_start, .len = end - text_start };
        blk.runs = .{ .start = o.run_start, .len = @as(u32, @intCast(b.doc.runs.items.len)) - o.run_start };
        try b.doc.blocks.append(b.gpa, blk);
        if (title_of != 0) try b.addTitleRuns(title_of, title_runs[0..title_n]);
    }

    /// Stores a callout title's runs after the current block's runs (so block spans stay intact).
    fn addTitleRuns(b: *Builder, id: u16, runs: []const Run) !void {
        const start: u32 = @intCast(b.doc.runs.items.len);
        try b.doc.runs.appendSlice(b.gpa, runs);
        b.doc.callouts.items[id - 1].title_runs = .{ .start = start, .len = @intCast(runs.len) };
    }

    // --- span events

    fn enterSpan(t: md.SPAN, detail: ?*anyopaque, ud: ?*anyopaque) callconv(.c) c_int {
        const b = self(ud);
        b.enterSpanImpl(t, detail) catch {
            b.failed = true;
            return 1;
        };
        return 0;
    }
    fn leaveSpan(t: md.SPAN, detail: ?*anyopaque, ud: ?*anyopaque) callconv(.c) c_int {
        _ = detail;
        const b = self(ud);
        b.leaveSpanImpl(t) catch {
            b.failed = true;
            return 1;
        };
        return 0;
    }

    fn pushLink(b: *Builder, target: []const u8, wiki: bool, autolink: bool) !void {
        if (std.mem.startsWith(u8, target, "#fn-")) {
            for (b.doc.footnotes.items) |*f| if (f.ref_pos == no_link and std.mem.eql(u8, f.label, target[4..])) {
                f.ref_pos = b.textLen();
            };
        }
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

    fn enterSpanImpl(b: *Builder, t: md.SPAN, detail: ?*anyopaque) !void {
        switch (t) {
            .em => b.italic += 1,
            .strong => b.bold += 1,
            .code => b.code += 1,
            .del => b.strike += 1,
            .u => b.underline += 1,
            .latexmath => b.math += 1,
            .latexmath_display => {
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
            .a => {
                const d: *const md.ADetail = @ptrCast(@alignCast(detail.?));
                try b.pushLink(d.href.slice(), false, d.is_autolink != 0);
            },
            .wikilink => {
                const d: *const md.WikilinkDetail = @ptrCast(@alignCast(detail.?));
                try b.pushLink(d.target.slice(), true, false);
            },
            .img => {
                const d: *const md.ImgDetail = @ptrCast(@alignCast(detail.?));
                const outer = b.link;
                try b.pushLink(d.src.slice(), false, false);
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
            else => {},
        }
    }

    fn leaveSpanImpl(b: *Builder, t: md.SPAN) !void {
        switch (t) {
            .em => b.italic -|= 1,
            .strong => b.bold -|= 1,
            .code => b.code -|= 1,
            .del => b.strike -|= 1,
            .u => b.underline -|= 1,
            .latexmath => b.math -|= 1,
            .latexmath_display => {
                b.math -|= 1;
                b.display -|= 1;
                if (b.split_display) {
                    b.split_display = false;
                    try b.finish(); // text after the formula starts a new (implicit) paragraph
                }
            },
            .a, .wikilink => {
                // Mark links that leave mdview with a trailing arrow (part of the link,
                // so it is clickable). Bare URLs already show where they go.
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
            .img => {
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
            else => {},
        }
    }

    // --- text events

    fn onText(t: md.TEXT, ptr: [*]const u8, size: c_uint, ud: ?*anyopaque) callconv(.c) c_int {
        const b = self(ud);
        b.textImpl(t, ptr[0..size]) catch {
            b.failed = true;
            return 1;
        };
        return 0;
    }

    fn textImpl(b: *Builder, t: md.TEXT, s: []const u8) !void {
        if (b.open == null and !b.in_cell) {
            b.begin(.paragraph, 0);
            b.open.?.implicit = true;
        }
        const in_code_block = if (b.open) |o| o.kind == .code or o.kind == .math else false;
        switch (t) {
            .normal, .code, .latexmath => try b.appendStyled(s),
            .nullchar => try b.appendUnits(&.{0xFFFD}),
            .br => try b.appendUnits(&.{if (in_code_block) '\n' else 0x2028}),
            .softbr => {
                if (b.open) |*o| if (o.first_break == std.math.maxInt(u32)) {
                    o.first_break = b.textLen();
                };
                try b.appendUnits(&.{' '});
            },
            .entity => try b.appendEntity(s),
            .html => if (b.open != null and b.open.?.html) try b.appendHtmlBlock(s) else try b.appendInlineHtml(s),
            else => try b.appendStyled(s),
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

    fn appendCodepoint(b: *Builder, cp: u21) !void {
        var buf: [2]u16 = undefined;
        try b.appendUnits(encodeUtf16(cp, &buf));
    }

    fn addRun(b: *Builder, start: u32, len: u32) !void {
        if (len == 0) return;
        // Visible text outside images (decorations aside) means this isn't an image-only paragraph.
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
        if (s.len >= 4 and s[1] == '#') {
            const hex = s[2] == 'x' or s[2] == 'X';
            const digits = s[(if (hex) @as(usize, 3) else 2) .. s.len - 1];
            const v = std.fmt.parseInt(u32, digits, if (hex) 16 else 10) catch 0xFFFD;
            const ok = v != 0 and v <= 0x10FFFF and !(v >= 0xD800 and v <= 0xDFFF);
            return b.appendCodepoint(if (ok) @intCast(v) else 0xFFFD);
        }
        if (md.entity_lookup(s.ptr, s.len)) |e| {
            try b.appendCodepoint(@intCast(e.codepoints[0]));
            if (e.codepoints[1] != 0) try b.appendCodepoint(@intCast(e.codepoints[1]));
            return;
        }
        try b.appendStyled(s);
    }

    fn appendInlineHtml(b: *Builder, s: []const u8) !void {
        if (isTag(s, "br")) try b.appendUnits(&.{0x2028});
        // Other inline tags (<kbd>, <sub>, ...) are dropped; their content arrives as normal text.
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
                if (isTag(rest, "br") or isTag(rest, "/p") or isTag(rest, "/div") or isTag(rest, "/li") or
                    isTag(rest, "/tr") or isTag(rest, "/summary") or (rest.len > 3 and rest[1] == '/' and (rest[2] == 'h' or rest[2] == 'H') and std.ascii.isDigit(rest[3])))
                {
                    try b.lineBreak();
                }
                b.in_tag = true;
                i += 1;
                continue;
            }
            // Visible text up to the next tag, with whitespace collapsed.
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
