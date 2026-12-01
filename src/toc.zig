//! Table of contents: a left sidebar listing the document's headings.
//! Highlights the section at the top of the view; scrolls on its own if long.

const std = @import("std");
const d2d = @import("d2d.zig");
const theme = @import("theme.zig");
const dm = @import("doc.zig");
const view = @import("view.zig");
const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const width: f32 = 276;
const pad_x: f32 = 12;
const pad_top: f32 = 10;
const entry_pad_y: f32 = 4;
const indent: f32 = 14;
const font_size: f32 = 13.5;

const Entry = struct {
    block: u32, // index into doc.blocks
    level: u8,
    layout: ?*d2d.TextLayout = null, // made when the entry first comes into view
    y: f32, // relative to the top of the list
    h: f32, // one line until laid out
};

/// Height of a one-line entry (before its layout exists).
const line_h: f32 = font_size * 1.33 + 2 * entry_pad_y;

pub const Toc = struct {
    entries: std.ArrayList(Entry) = .empty,
    fmt: ?*d2d.TextFormat = null,
    empty: ?*d2d.TextLayout = null, // "No headings"
    height: f32 = 0, // total list height
    scroll: f32 = 0,
    hover: ?usize = null,
    current: ?usize = null,
    // After a jump to a heading, keep it highlighted until the view scrolls again
    // (near the end of a document the jump can't bring it to the top).
    pin: ?usize = null,
    pin_scroll: f32 = 0,
    min_level: u8 = 1,

    pub fn init(t: *Toc, dw: *d2d.DWriteFactory) void {
        t.fmt = dw.createTextFormat(theme.body_font, d2d.FONT_WEIGHT_NORMAL, d2d.FONT_STYLE_NORMAL, font_size);
        if (t.fmt) |f| t.empty = dw.createTextLayout(L("No headings"), f, width - 2 * pad_x);
    }

    fn release(t: *Toc) void {
        for (t.entries.items) |e| if (e.layout) |l| d2d.release(l);
        t.entries.clearRetainingCapacity();
    }

    /// Rebuilds the list for a (new or reloaded) document. Entry layouts are made as entries
    /// come into view (a long document can have many thousands of headings).
    pub fn build(t: *Toc, gpa: std.mem.Allocator, doc: *const dm.Doc) void {
        t.release();
        t.hover = null;
        t.current = null;
        t.pin = null;

        var min_level: u8 = 6;
        for (doc.blocks.items) |b| if (b.kind == .heading) {
            min_level = @min(min_level, b.level);
        };
        t.min_level = min_level;

        var y: f32 = pad_top;
        for (doc.blocks.items, 0..) |b, i| {
            if (b.kind != .heading) continue;
            t.entries.append(gpa, .{ .block = @intCast(i), .level = b.level - min_level, .y = y, .h = line_h }) catch break;
            y += line_h;
        }
        t.height = y + pad_top;
    }

    /// Lays out the entries in view (and a screen beyond); entries that wrap grow, moving
    /// the ones below. Keeps the first entry in view where it is.
    pub fn realize(t: *Toc, dw: *d2d.DWriteFactory, doc: *const dm.Doc, panel_h: f32) void {
        const f = t.fmt orelse return;
        var changed = false;
        const first = t.hit(1, 0) orelse t.firstFrom(t.scroll);
        const off = if (first < t.entries.items.len) t.entries.items[first].y - t.scroll else 0;
        var i = t.firstFrom(t.scroll - panel_h);
        while (i < t.entries.items.len) : (i += 1) {
            const e = &t.entries.items[i];
            if (e.y > t.scroll + 2 * panel_h) break;
            if (e.layout != null) continue;
            const b = doc.blocks.items[e.block];
            var buf: [512]u16 = undefined;
            const text = std.mem.trim(u16, doc.plainText(b, &buf), &.{ ' ', 0x2028 });
            const depth: f32 = @floatFromInt(e.level);
            const lay = dw.createTextLayout(text, f, @max(40, width - 2 * pad_x - depth * indent)) orelse continue;
            if (e.level == 0) lay.setWeight(d2d.FONT_WEIGHT_SEMIBOLD, .{ .start = 0, .length = @intCast(text.len) });
            e.layout = lay;
            const h = lay.metrics().height + 2 * entry_pad_y;
            if (h != e.h) {
                e.h = h;
                changed = true;
            }
        }
        if (!changed) return;
        var y: f32 = pad_top;
        for (t.entries.items) |*e| {
            e.y = y;
            y += e.h;
        }
        t.height = y + pad_top;
        if (first < t.entries.items.len) t.scroll = t.entries.items[first].y - off;
        t.clampScroll(panel_h);
    }

    /// First entry ending below list position `y`.
    fn firstFrom(t: *const Toc, y: f32) usize {
        var lo: usize = 0;
        var hi: usize = t.entries.items.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            const e = t.entries.items[mid];
            if (e.y + e.h <= y) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    pub fn clampScroll(t: *Toc, panel_h: f32) void {
        t.scroll = std.math.clamp(t.scroll, 0, @max(0, t.height - panel_h));
    }

    /// Entry under a point relative to the panel's top-left corner.
    pub fn hit(t: *const Toc, x: f32, y: f32) ?usize {
        if (x < 0 or x >= width) return null;
        const ly = y + t.scroll;
        const i = t.firstFrom(ly);
        if (i < t.entries.items.len and ly >= t.entries.items[i].y) return i;
        return null;
    }

    /// Pins the entry for a heading block that was just jumped to (no-op for other blocks).
    pub fn pinBlock(t: *Toc, block: u32, scroll: f32) void {
        for (t.entries.items, 0..) |e, i| if (e.block == block) {
            t.pin = i;
            t.pin_scroll = scroll;
            return;
        };
    }

    /// Updates the highlighted entry from the document scroll position; keeps it in view.
    /// Returns true if it changed.
    pub fn track(t: *Toc, v: *const view.View, doc_top: f32, scroll: f32, panel_h: f32) bool {
        if (t.pin != null and scroll != t.pin_scroll) t.pin = null;
        var cur: ?usize = t.pin;
        if (cur == null) {
            // Last entry whose heading starts at or above the top of the view.
            var lo: usize = 0;
            var hi: usize = t.entries.items.len;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const blk = t.entries.items[mid].block;
                if (blk < v.items.len and v.items[blk].y <= doc_top) lo = mid + 1 else hi = mid;
            }
            if (lo > 0) cur = lo - 1;
        }
        if (cur == null and t.entries.items.len > 0) cur = 0;
        if (cur == t.current) return false;
        t.current = cur;
        if (cur) |i| {
            const e = t.entries.items[i];
            if (e.y < t.scroll) t.scroll = e.y - pad_top;
            if (e.y + e.h > t.scroll + panel_h) t.scroll = e.y + e.h - panel_h + pad_top;
            t.clampScroll(panel_h);
        }
        return true;
    }

    pub fn paint(t: *const Toc, rt: *d2d.HwndRenderTarget, res: *const view.Res, top: f32, panel_h: f32) void {
        const panel: d2d.RectF = .{ .left = 0, .top = top, .right = width, .bottom = top + panel_h };
        rt.fillRect(panel, res.brush(.table_head));
        rt.fillRect(.{ .left = width - 1, .top = top, .right = width, .bottom = top + panel_h }, res.brush(.rule));
        if (t.entries.items.len == 0) {
            if (t.empty) |l| rt.drawText(pad_x, top + pad_top + entry_pad_y, l, res.brush(.muted));
            return;
        }
        rt.pushClip(.{ .left = 0, .top = top, .right = width - 1, .bottom = top + panel_h });
        defer rt.popClip();
        const first = t.firstFrom(t.scroll);
        for (t.entries.items[first..], first..) |e, i| {
            const y = top + e.y - t.scroll;
            if (y + e.h < top) continue;
            if (y > top + panel_h) break;
            const row: d2d.RectF = .{ .left = 4, .top = y, .right = width - 5, .bottom = y + e.h };
            const is_cur = t.current == i;
            if (is_cur or t.hover == i) rt.fillRoundedRect(row, 4, res.brush(.inline_bg));
            if (is_cur) rt.fillRoundedRect(.{ .left = 4, .top = y + 4, .right = 7, .bottom = y + e.h - 4 }, 1.5, res.brush(.link));
            const x = pad_x + @as(f32, @floatFromInt(e.level)) * indent;
            if (e.layout) |l| rt.drawText(x, y + entry_pad_y, l, res.brush(if (is_cur) .text else .muted));
        }
    }
};
