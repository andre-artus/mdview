//! Thin toolbar drawn with Direct2D: contents toggle, back, forward, recent.
//! Icons come from Segoe MDL2 Assets, which ships with Windows 10.

const std = @import("std");
const d2d = @import("d2d.zig");
const view = @import("view.zig");
const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const Button = enum { toc, back, forward, recent };
pub const Enabled = std.enums.EnumArray(Button, bool);

pub const height: f32 = 36;
const btn_w: f32 = 36;
const btn_h: f32 = 28;
const gap: f32 = 2;
const x0: f32 = 6;
const group_gap: f32 = 10; // between button groups

fn glyph(b: Button) []const u16 {
    return switch (b) {
        .toc => L("\u{E8FD}"), // BulletedList
        .back => L("\u{E72B}"),
        .forward => L("\u{E72A}"),
        .recent => L("\u{E81C}"), // History
    };
}

pub const Toolbar = struct {
    glyphs: [std.enums.values(Button).len]?*d2d.TextLayout = @splat(null),
    hover: ?Button = null,
    pressed: ?Button = null,

    /// Glyph layouts don't reference brushes, so they live for the whole run.
    pub fn init(tb: *Toolbar, dw: *d2d.DWriteFactory) void {
        const f = dw.createTextFormat(L("Segoe MDL2 Assets"), d2d.FONT_WEIGHT_NORMAL, d2d.FONT_STYLE_NORMAL, 14) orelse return;
        defer d2d.release(f);
        f.setAlignment(d2d.TEXT_ALIGNMENT_CENTER);
        for (std.enums.values(Button), &tb.glyphs) |b, *g| g.* = dw.createTextLayout(glyph(b), f, btn_w);
    }

    pub fn rect(b: Button) d2d.RectF {
        const i: f32 = @floatFromInt(@intFromEnum(b));
        const groups: f32 = switch (b) {
            .toc => 0,
            .back, .forward => group_gap,
            .recent => 2 * group_gap,
        };
        const left = x0 + i * (btn_w + gap) + groups;
        const top = (height - btn_h) / 2;
        return .{ .left = left, .top = top, .right = left + btn_w, .bottom = top + btn_h };
    }

    /// Button under a client-space point (DIPs), if it is enabled.
    pub fn hit(x: f32, y: f32, enabled: Enabled) ?Button {
        for (std.enums.values(Button)) |b| {
            const r = rect(b);
            if (x >= r.left and x < r.right and y >= r.top and y < r.bottom) return if (enabled.get(b)) b else null;
        }
        return null;
    }

    /// `active`: toggle buttons that are currently on (drawn highlighted).
    pub fn paint(tb: *const Toolbar, rt: *d2d.HwndRenderTarget, res: *const view.Res, width: f32, enabled: Enabled, active: Enabled) void {
        rt.fillRect(.{ .left = 0, .top = 0, .right = width, .bottom = height }, res.brush(.table_head));
        rt.fillRect(.{ .left = 0, .top = height - 1, .right = width, .bottom = height }, res.brush(.rule));
        for (std.enums.values(Button), tb.glyphs) |b, g| {
            const r = rect(b);
            const on = enabled.get(b);
            const lit = tb.hover == b or active.get(b);
            const strong = tb.pressed == b or (tb.hover == b and active.get(b));
            if (on and lit) rt.fillRoundedRect(r, 4, res.brush(if (strong) .rule else .inline_bg));
            const lay = g orelse continue;
            const m = lay.metrics();
            rt.drawText(r.left, r.top + (btn_h - m.height) / 2, lay, res.brush(if (on) .text else .rule));
        }
    }
};

test "toolbar rects are ordered without overlap and hit respects enabled state" {
    const r_toc = Toolbar.rect(.toc);
    const r_back = Toolbar.rect(.back);
    const r_fwd = Toolbar.rect(.forward);
    const r_rec = Toolbar.rect(.recent);
    try std.testing.expect(r_toc.right < r_back.left);
    try std.testing.expect(r_back.right < r_fwd.left);
    try std.testing.expect(r_fwd.right < r_rec.left);

    const en = Enabled.init(.{ .toc = true, .back = false, .forward = true, .recent = true });
    try std.testing.expectEqual(@as(?Button, .toc), Toolbar.hit(r_toc.left + 4, r_toc.top + 4, en));
    try std.testing.expectEqual(@as(?Button, null), Toolbar.hit(r_back.left + 4, r_back.top + 4, en));
    try std.testing.expectEqual(@as(?Button, .recent), Toolbar.hit(r_rec.left + 4, r_rec.top + 4, en));
}
