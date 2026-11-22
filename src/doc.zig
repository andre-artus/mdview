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

pub const Kind = enum(u8) { paragraph, heading, code, math, hr, table, images };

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
    cols: u16 = 0,
};

pub const Align = enum(u8) { default, left, center, right };
pub const Cell = struct { text: Span, runs: Span, row: u32, col: u32, header: bool, alignment: Align };
pub const LinkKind = enum {
    anchor, // #heading in this document
    markdown, // local Markdown file: opens in mdview
    file, // other local file: opens in its default app
    external, // has a URL scheme: browser, mail app, ...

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

pub const Doc = struct {
    arena: std.heap.ArenaAllocator,
    text: std.ArrayList(u16) = .empty,
    runs: std.ArrayList(Run) = .empty,
    blocks: std.ArrayList(Block) = .empty,
    cells: std.ArrayList(Cell) = .empty,
    links: std.ArrayList(Link) = .empty,
    images: std.ArrayList(Image) = .empty,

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

    /// Link index at an absolute text position within the given run span.
    pub fn linkAt(self: *const Doc, runs: Span, pos: u32) ?u32 {
        for (self.runsOf(runs)) |r| {
            if (pos >= r.start and pos < r.start + r.len) return if (r.link != no_link) r.link else null;
        }
        return null;
    }

    /// A block's text without decorations (e.g. the arrow after links that leave mdview),
    /// for heading slugs and the TOC. Truncated to `buf`.
    pub fn plainText(self: *const Doc, b: Block, buf: []u16) []const u16 {
        var n: usize = 0;
        for (self.runsOf(b.runs)) |r| {
            if (r.style.icon) continue;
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

        // Slug hashes of the headings seen so far, to number duplicates ("x", "x-1", "x-2", ...).
        var nh: usize = 0;
        for (self.blocks.items) |b| nh += @intFromBool(b.kind == .heading);
        var stack: [256]u64 = undefined;
        const hashes = if (nh <= stack.len) stack[0..nh] else std.heap.page_allocator.alloc(u64, nh) catch return null;
        defer if (nh > stack.len) std.heap.page_allocator.free(hashes);
        var k: usize = 0;

        for (self.blocks.items, 0..) |b, i| {
            if (b.kind != .heading) continue;
            var tbuf: [512]u16 = undefined;
            var buf: [512]u8 = undefined;
            const s = slugify(self.plainText(b, &tbuf), &buf);
            const h = std.hash.Wyhash.hash(0, s);
            var dup: usize = 0;
            for (hashes[0..k]) |ph| dup += @intFromBool(ph == h);
            hashes[k] = h;
            k += 1;
            if (dup == 0) {
                if (std.ascii.eqlIgnoreCase(s, want)) return i;
            } else {
                var full: [540]u8 = undefined;
                const f = std.fmt.bufPrint(&full, "{s}-{d}", .{ s, dup }) catch continue;
                if (std.ascii.eqlIgnoreCase(f, want)) return i;
            }
        }
        return null;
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

    const src = stripFrontMatter(source);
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
    return doc;
}

fn stripFrontMatter(src: []const u8) []const u8 {
    var s = src;
    if (std.mem.startsWith(u8, s, "\xEF\xBB\xBF")) s = s[3..];
    for ([_][]const u8{ "---", "+++" }) |fence| {
        if (!std.mem.startsWith(u8, s, fence)) continue;
        const first_nl = std.mem.indexOfScalar(u8, s, '\n') orelse return s;
        if (std.mem.trimEnd(u8, s[0..first_nl], " \t\r").len != 3) return s;
        var pos = first_nl + 1;
        while (pos < s.len) {
            const nl = std.mem.indexOfScalarPos(u8, s, pos, '\n') orelse s.len;
            const line = std.mem.trimEnd(u8, s[pos..nl], " \t\r");
            if (std.mem.eql(u8, line, fence) or (fence[0] == '-' and std.mem.eql(u8, line, "..."))) {
                return s[@min(nl + 1, s.len)..];
            }
            pos = nl + 1;
        }
    }
    return s;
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
    math_only: bool = true, // nothing but display math (and whitespace) so far
    ndisplay: u32 = 0, // $$...$$ spans in this block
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
            .quote => b.quote +|= 1,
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
                b.begin(if (std.ascii.eqlIgnoreCase(lang, "math")) .math else .code, 0);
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
        };
        b.pending = .none;
        b.item_start = false;
        return blk;
    }

    fn finish(b: *Builder) !void {
        const o = b.open orelse return;
        b.open = null;
        const text = &b.doc.text;
        if (o.kind == .code or o.kind == .math) {
            while (text.items.len > o.text_start and text.items[text.items.len - 1] == '\n') text.items.len -= 1;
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
        // A paragraph that is just one $$...$$ is a display-math block (like a ```math fence).
        const math_only = o.kind == .paragraph and !o.html and o.ndisplay == 1 and o.math_only;
        var blk = b.newBlock(if (images_only) .images else if (math_only) .math else o.kind);
        if (images_only) blk.images = .{ .start = o.img_start, .len = nimg };
        blk.level = o.level;
        blk.text = .{ .start = o.text_start, .len = end - o.text_start };
        blk.runs = .{ .start = o.run_start, .len = @as(u32, @intCast(b.doc.runs.items.len)) - o.run_start };
        try b.doc.blocks.append(b.gpa, blk);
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
                b.math += 1;
                b.display += 1;
                if (b.open) |*o| o.ndisplay += 1;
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
                b.image += 1;
                try b.appendStyled("[");
                b.cur_img = @intCast(b.doc.images.items.len);
                try b.doc.images.append(b.gpa, .{
                    .src = b.doc.links.items[b.link].target,
                    .link = outer,
                    .src_link = b.link,
                    .alt = .{ .start = b.textLen() },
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
                if (b.cur_img != no_link) {
                    const img = &b.doc.images.items[b.cur_img];
                    img.alt.len = b.textLen() - img.alt.start;
                    b.cur_img = no_link;
                }
                try b.appendStyled("]");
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
            .softbr => try b.appendUnits(&.{' '}),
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
        // Visible text outside images / display math (decorations aside) means the paragraph
        // isn't image-only / math-only.
        if (b.icon == 0) if (b.open) |*o| {
            const outside_img = b.image == 0 and o.img_only;
            const outside_math = !(b.math > 0 and b.display > 0) and o.math_only;
            if (outside_img or outside_math) for (b.doc.text.items[start..][0..len]) |c| {
                if (c != ' ' and c != 0x09 and c != 0x2028) {
                    if (outside_img) o.img_only = false;
                    if (outside_math) o.math_only = false;
                    break;
                }
            };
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

test "math: inline spans, display spans and display-only paragraphs" {
    const src = "Euler: $e^{i\\pi}+1=0$ and $$x^2$$ inline.\n\n$$\\int_0^1 x\\,dx$$\n\n```math\n\\sum_k k\n```\n";
    const d = try parse(std.testing.allocator, src, .github);
    defer d.deinit();
    const blocks = d.blocks.items;
    try std.testing.expectEqual(@as(usize, 3), blocks.len);
    try std.testing.expectEqual(Kind.paragraph, blocks[0].kind);
    var inline_math: usize = 0;
    var display_math: usize = 0;
    for (d.runsOf(blocks[0].runs)) |r| {
        if (r.style.math and !r.style.display) inline_math += 1;
        if (r.style.math and r.style.display) display_math += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), inline_math);
    try std.testing.expectEqual(@as(usize, 1), display_math);
    try std.testing.expectEqual(Kind.math, blocks[1].kind);
    try std.testing.expectEqual(Kind.math, blocks[2].kind);
}
