//! Document warnings collected from UTF-8 validation and qwire (math + SVG diagnostics).
//!
//! Pure Zig with no Windows dependencies so grouping, deduplication, and formatting can be
//! unit-tested directly.

const std = @import("std");
const qdiag = @import("qdiag");

pub const Source = enum { utf8, markdown, math, svg, file };

pub const Entry = struct {
    source: Source,
    kind: qdiag.Kind,
    /// Short origin name, e.g. "UTF-8", "math", or "diagram.svg".
    origin: []const u8,
    location: qdiag.Location = .unknown,
    message: []const u8,
    fallback: []const u8 = "",
    /// Document block index to jump to when clicked, if known.
    block: ?u32 = null,
    count: u32 = 1,
};

pub const max_unique = 500;

pub const List = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    items: std.ArrayList(Entry) = .empty,
    total: u32 = 0,
    dropped: u32 = 0,

    pub fn init(gpa: std.mem.Allocator) List {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(self: *List) void {
        self.items.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn clear(self: *List) void {
        self.items.clearRetainingCapacity();
        _ = self.arena.reset(.retain_capacity);
        self.total = 0;
        self.dropped = 0;
    }

    pub fn isEmpty(self: *const List) bool {
        return self.items.items.len == 0;
    }

    /// Adds a warning, deduplicating identical (source, kind, origin, message, fallback)
    /// entries so one missing glyph or repeated bad command doesn't flood the list.
    pub fn add(self: *List, e: Entry) void {
        for (self.items.items) |*cur| {
            if (cur.source == e.source and cur.kind == e.kind and
                std.mem.eql(u8, cur.origin, e.origin) and
                std.mem.eql(u8, cur.message, e.message) and
                std.mem.eql(u8, cur.fallback, e.fallback))
            {
                cur.count +|= e.count;
                if (cur.block == null) cur.block = e.block;
                self.total +|= e.count;
                return;
            }
        }
        if (self.items.items.len >= max_unique) {
            self.dropped +|= e.count;
            self.total +|= e.count;
            return;
        }
        const a = self.arena.allocator();
        const origin = a.dupe(u8, e.origin) catch {
            self.dropped +|= e.count;
            return;
        };
        const message = a.dupe(u8, e.message) catch {
            self.dropped +|= e.count;
            return;
        };
        const fallback = if (e.fallback.len > 0) (a.dupe(u8, e.fallback) catch "") else "";
        self.items.append(self.gpa, .{
            .source = e.source,
            .kind = e.kind,
            .origin = origin,
            .location = e.location,
            .message = message,
            .fallback = fallback,
            .block = e.block,
            .count = e.count,
        }) catch {
            self.dropped +|= e.count;
            return;
        };
        self.total +|= e.count;
    }

    /// Fingerprint of the current warning list so callers can skip rebuilding UI layouts
    /// when nothing changed.
    pub fn signature(self: *const List) u64 {
        var h = std.hash.Wyhash.init(self.total ^ (@as(u64, self.dropped) << 32));
        for (self.items.items) |e| {
            h.update(&.{ @intFromEnum(e.source), @intFromEnum(e.kind) });
            h.update(e.origin);
            h.update(e.message);
            h.update(e.fallback);
            h.update(std.mem.asBytes(&e.count));
        }
        return h.final();
    }

    /// Formats one warning row as UTF-8.
    pub fn formatEntry(e: Entry, buf: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        formatEntryTo(&w, e) catch {};
        return w.buffered();
    }

    /// Formats the single-line summary shown in the collapsed warning bar.
    pub fn formatSummary(self: *const List, buf: []u8) []const u8 {
        if (self.items.items.len == 0) return "";
        var w: std.Io.Writer = .fixed(buf);
        if (self.items.items.len == 1 and self.dropped == 0) {
            w.writeAll("\u{26A0}  ") catch {};
            formatEntryTo(&w, self.items.items[0]) catch {};
            return w.buffered();
        }
        var n_utf8: u32 = 0;
        var n_md: u32 = 0;
        var n_math: u32 = 0;
        var n_font: u32 = 0;
        var n_svg: u32 = 0;
        var n_file: u32 = 0;
        for (self.items.items) |e| {
            if (e.source == .utf8) {
                n_utf8 += e.count;
            } else if (e.source == .file) {
                n_file += e.count;
            } else if (e.source == .markdown) {
                n_md += e.count;
            } else if (e.kind == .font_substitution or e.kind == .missing_font) {
                n_font += e.count;
            } else if (e.source == .math) {
                n_math += e.count;
            } else {
                n_svg += e.count;
            }
        }
        w.print("\u{26A0}  {d} warning{s}: ", .{ self.total, if (self.total == 1) "" else "s" }) catch {};
        var first = true;
        appendCat(&w, &first, n_utf8, "UTF-8 error", "UTF-8 errors");
        appendCat(&w, &first, n_file, "file issue", "file issues");
        appendCat(&w, &first, n_md, "Markdown issue", "Markdown issues");
        appendCat(&w, &first, n_math, "math issue", "math issues");
        appendCat(&w, &first, n_font, "font fallback", "font fallbacks");
        appendCat(&w, &first, n_svg, "SVG issue", "SVG issues");
        if (self.dropped > 0) appendCat(&w, &first, self.dropped, "more", "more");
        return w.buffered();
    }
};

fn appendCat(w: *std.Io.Writer, first: *bool, n: u32, singular: []const u8, plural: []const u8) void {
    if (n == 0) return;
    if (!first.*) w.writeAll(", ") catch {};
    first.* = false;
    w.print("{d} {s}", .{ n, if (n == 1) singular else plural }) catch {};
}

fn formatEntryTo(w: *std.Io.Writer, e: Entry) !void {
    if (e.source == .utf8 or e.source == .file) {
        try w.writeAll(e.message);
        return;
    }
    try w.writeAll(e.origin);
    if (e.location.line != 0) {
        try w.print(":{d}:{d}", .{ e.location.line, e.location.column });
    }
    try w.print(": {s}: {s}", .{ e.kind.label(), e.message });
    if (e.fallback.len > 0) try w.print("; {s}", .{e.fallback});
    if (e.count > 1) try w.print(" (\u{00D7}{d})", .{e.count});
}

test "deduplicates identical warnings and summarizes by category" {
    var list: List = .init(std.testing.allocator);
    defer list.deinit();

    list.add(.{
        .source = .svg,
        .kind = .font_substitution,
        .origin = "diagram.svg",
        .location = .{ .line = 12, .column = 5 },
        .message = "'Arial' has no glyph for U+2081",
        .fallback = "drawn with 'Segoe UI'",
        .block = 4,
    });
    list.add(.{
        .source = .svg,
        .kind = .font_substitution,
        .origin = "diagram.svg",
        .location = .{ .line = 18, .column = 2 },
        .message = "'Arial' has no glyph for U+2081",
        .fallback = "drawn with 'Segoe UI'",
        .block = 9,
    });
    list.add(.{
        .source = .math,
        .kind = .unsupported,
        .origin = "math",
        .message = "unknown or unsupported command '\\matrx'",
        .block = 7,
    });

    try std.testing.expectEqual(@as(usize, 2), list.items.items.len);
    try std.testing.expectEqual(@as(u32, 3), list.total);
    try std.testing.expectEqual(@as(u32, 2), list.items.items[0].count);
    try std.testing.expectEqual(@as(?u32, 4), list.items.items[0].block);

    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "\u{26A0}  3 warnings: 1 math issue, 2 font fallbacks",
        list.formatSummary(&buf),
    );
    try std.testing.expectEqualStrings(
        "diagram.svg:12:5: font substitution: 'Arial' has no glyph for U+2081; drawn with 'Segoe UI' (\u{00D7}2)",
        List.formatEntry(list.items.items[0], &buf),
    );
}

test "single warning shows full message directly in summary" {
    var list: List = .init(std.testing.allocator);
    defer list.deinit();
    list.add(.{
        .source = .math,
        .kind = .syntax,
        .origin = "math",
        .message = "unexpected '}'",
        .block = 2,
    });
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("\u{26A0}  math: syntax: unexpected '}'", list.formatSummary(&buf));
}

test "file warning formats message directly" {
    var list: List = .init(std.testing.allocator);
    defer list.deinit();
    list.add(.{
        .source = .file,
        .kind = .unsupported,
        .origin = "file",
        .message = "Cannot save checkbox: file is read-only.",
    });
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("\u{26A0}  Cannot save checkbox: file is read-only.", list.formatSummary(&buf));
}
