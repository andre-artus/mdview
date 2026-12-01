//! Floating in-document Find bar (Ctrl+F): layout, Direct2D rendering, and icon buttons
//! (Previous match, Next match, Close) using Segoe MDL2 Assets.

const std = @import("std");
const d2d = @import("d2d.zig");
const view = @import("view.zig");
const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const Button = enum { prev, next, close };

pub const width: f32 = 420;
pub const height: f32 = 40;
const btn_w: f32 = 28;
const btn_h: f32 = 28;
const btn_gap: f32 = 2;
const right_pad: f32 = 6;
const sep_gap: f32 = 6;

fn glyph(b: Button) []const u16 {
    return switch (b) {
        .prev => L("\u{E70E}"), // ChevronUp
        .next => L("\u{E70D}"), // ChevronDown
        .close => L("\u{E711}"), // ChromeClose
    };
}

pub const FindBar = struct {
    glyphs: [std.enums.values(Button).len]?*d2d.TextLayout = @splat(null),
    hover: ?Button = null,
    pressed: ?Button = null,

    pub fn init(fb: *FindBar, dw: *d2d.DWriteFactory) void {
        const f = dw.createTextFormat(L("Segoe MDL2 Assets"), d2d.FONT_WEIGHT_NORMAL, d2d.FONT_STYLE_NORMAL, 12) orelse return;
        defer d2d.release(f);
        f.setAlignment(d2d.TEXT_ALIGNMENT_CENTER);
        for (std.enums.values(Button), &fb.glyphs) |b, *g| g.* = dw.createTextLayout(glyph(b), f, btn_w);
    }

    /// Floating bar rectangle in client DIPs (top-right of the window, below chrome).
    pub fn barRect(client_w: f32, chrome_h: f32) d2d.RectF {
        const w_box = @min(width, @max(@as(f32, 240), client_w - 28));
        const right = @max(w_box + 8, client_w - 20);
        const top = chrome_h + 10;
        return .{ .left = right - w_box, .top = top, .right = right, .bottom = top + height };
    }

    pub fn buttonRect(r: d2d.RectF, b: Button) d2d.RectF {
        const close_left = r.right - right_pad - btn_w;
        const next_left = close_left - btn_gap - btn_w;
        const prev_left = next_left - btn_gap - btn_w;
        const left: f32 = switch (b) {
            .prev => prev_left,
            .next => next_left,
            .close => close_left,
        };
        const top = r.top + (height - btn_h) / 2;
        return .{ .left = left, .top = top, .right = left + btn_w, .bottom = top + btn_h };
    }

    pub fn sepX(r: d2d.RectF) f32 {
        return buttonRect(r, .prev).left - sep_gap;
    }

    pub fn countRect(r: d2d.RectF) d2d.RectF {
        const sx = sepX(r);
        return .{
            .left = @max(r.left + 116, sx - 92),
            .top = r.top,
            .right = sx - 8,
            .bottom = r.bottom,
        };
    }

    pub fn editRect(r: d2d.RectF) d2d.RectF {
        const cr = countRect(r);
        return .{
            .left = r.left + 8,
            .top = r.top,
            .right = @max(r.left + 80, cr.left - 6),
            .bottom = r.bottom,
        };
    }

    pub fn contains(r: d2d.RectF, x: f32, y: f32) bool {
        return x >= r.left and x < r.right and y >= r.top and y < r.bottom;
    }

    pub fn isEnabled(b: Button, has_matches: bool) bool {
        return switch (b) {
            .prev, .next => has_matches,
            .close => true,
        };
    }

    /// Enabled button under `(x, y)` in client DIPs, or null.
    pub fn hitButton(r: d2d.RectF, x: f32, y: f32, has_matches: bool) ?Button {
        for (std.enums.values(Button)) |b| {
            const br = buttonRect(r, b);
            if (x >= br.left and x < br.right and y >= br.top and y < br.bottom) {
                return if (isEnabled(b, has_matches)) b else null;
            }
        }
        return null;
    }

    pub fn paint(
        fb: *const FindBar,
        rt: *d2d.HwndRenderTarget,
        res: *const view.Res,
        pill_fmt: ?*d2d.TextFormat,
        r: d2d.RectF,
        query_len: usize,
        match_count: usize,
        match_current: ?usize,
    ) void {
        rt.fillRoundedRect(r, 6, res.brush(.code_bg));
        rt.drawRoundedRect(r, 6, res.brush(.rule), 1);

        // Match count (right-aligned before the divider)
        if (query_len > 0) if (pill_fmt) |f| {
            var buf: [64]u8 = undefined;
            const s = if (match_count == 0)
                "No results"
            else
                std.fmt.bufPrint(&buf, "{d} of {d}{s}", .{
                    (match_current orelse 0) + 1,
                    match_count,
                    if (match_count >= 10000) "+" else "",
                }) catch "";
            if (s.len > 0) {
                var wbuf: [64]u16 = undefined;
                for (s, 0..) |c, k| wbuf[k] = c;
                const cr = countRect(r);
                const cw = @max(10, cr.right - cr.left);
                if (res.dw.createTextLayout(wbuf[0..s.len], f, cw)) |lay| {
                    defer d2d.release(lay);
                    lay.setAlignment(d2d.TEXT_ALIGNMENT_TRAILING);
                    const m = lay.metrics();
                    rt.pushClip(cr);
                    rt.drawText(cr.left, r.top + (height - m.height) / 2, lay, res.brush(.muted));
                    rt.popClip();
                }
            }
        };

        // Subtle divider between count and buttons
        const sx = sepX(r);
        rt.fillRect(.{ .left = sx, .top = r.top + 8, .right = sx + 1, .bottom = r.bottom - 8 }, res.brush(.rule));

        // Previous, Next, Close icon buttons
        const has_matches = match_count > 0;
        for (std.enums.values(Button), fb.glyphs) |b, g| {
            const br = buttonRect(r, b);
            const on = isEnabled(b, has_matches);
            if (on and (fb.hover == b or fb.pressed == b)) {
                rt.fillRoundedRect(br, 4, res.brush(if (fb.pressed == b) .rule else .inline_bg));
            }
            const lay = g orelse continue;
            const m = lay.metrics();
            rt.drawText(br.left, br.top + (btn_h - m.height) / 2, lay, res.brush(if (on) .text else .rule));
        }
    }
};

test "findbar geometry is ordered without overlap and hitButton respects match state" {
    const r = FindBar.barRect(1000, 36);
    const er = FindBar.editRect(r);
    const cr = FindBar.countRect(r);
    const bp = FindBar.buttonRect(r, .prev);
    const bn = FindBar.buttonRect(r, .next);
    const bc = FindBar.buttonRect(r, .close);

    try std.testing.expect(er.left > r.left);
    try std.testing.expect(er.right < cr.left);
    try std.testing.expect(cr.right < FindBar.sepX(r));
    try std.testing.expect(FindBar.sepX(r) < bp.left);
    try std.testing.expect(bp.right < bn.left);
    try std.testing.expect(bn.right < bc.left);
    try std.testing.expect(bc.right < r.right);

    // Without matches, prev/next are disabled while close stays enabled.
    try std.testing.expectEqual(@as(?Button, null), FindBar.hitButton(r, bp.left + 4, bp.top + 4, false));
    try std.testing.expectEqual(@as(?Button, null), FindBar.hitButton(r, bn.left + 4, bn.top + 4, false));
    try std.testing.expectEqual(@as(?Button, .close), FindBar.hitButton(r, bc.left + 4, bc.top + 4, false));

    // With matches, all three buttons hit-test cleanly.
    try std.testing.expectEqual(@as(?Button, .prev), FindBar.hitButton(r, bp.left + 4, bp.top + 4, true));
    try std.testing.expectEqual(@as(?Button, .next), FindBar.hitButton(r, bn.left + 4, bn.top + 4, true));
    try std.testing.expectEqual(@as(?Button, .close), FindBar.hitButton(r, bc.left + 4, bc.top + 4, true));

    // Narrow viewport stays ordered without overlap.
    const narrow = FindBar.barRect(240, 36);
    const n_er = FindBar.editRect(narrow);
    const n_cr = FindBar.countRect(narrow);
    const n_bp = FindBar.buttonRect(narrow, .prev);
    try std.testing.expect(n_er.left > narrow.left);
    try std.testing.expect(n_er.right < n_cr.left);
    try std.testing.expect(n_cr.right < FindBar.sepX(narrow));
    try std.testing.expect(FindBar.sepX(narrow) < n_bp.left);
    try std.testing.expect(FindBar.contains(narrow, n_bp.left + 2, n_bp.top + 2));
    try std.testing.expect(!FindBar.contains(narrow, narrow.left - 1, narrow.top));
}
